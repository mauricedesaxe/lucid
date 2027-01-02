import { z } from "zod";
import { publicAnnotations } from "./annotations";
import { type OwnerRequest, type Route, findCapture, notFoundBody, notFoundInit, readBody, revisionNumber } from "./api";
import { Status, apiInit } from "./http";
import { type ListedPart, MultipartStore, S3Error, type UploadRef, md5Base64, md5OfEtag, partTargetSeconds, s3Config } from "./s3";
import { TokenBytes, randomToken, recordId } from "./tokens";

// Resumable uploads of a capture revision's files, straight from the owner's Mac into R2
// (spec section 4.1). The Worker starts each multipart upload, hands out signed targets for its
// parts, lists the parts R2 already holds so an interrupted upload resumes where it stopped, and
// completes it only when every part R2 holds has the size and MD5 the Mac declared. A revision
// whose rendition is uploaded is then completed (revisions.ts), approved and shared like any other.

const mebibyte = 1024 * 1024;

export const UploadLimits = {
  // R2: every part but the last is the same size, from 5 MiB to 5 GiB.
  minPartSize: 5 * mebibyte,
  maxPartSize: 5 * 1024 * mebibyte,
  // R2 allows 10,000 parts, but listing and completing read every part, and on Workers Free a
  // request gets 10 ms of CPU: measured on Cloudflare, 100 parts took 5 ms and 400 took 16 ms.
  maxParts: 100,
  // The Worker reads annotations.json whole to check it holds only public fields.
  maxAnnotationsSize: mebibyte,
  // Signing a target costs CPU too: 100 in one call took 11 to 48 ms on Cloudflare.
  targetsPerCall: 10,
  // An upload not completed by then is expired here and aborted in R2 by the bucket's lifecycle
  // rule (worker/r2-lifecycle.json), which uses the same age.
  maxAgeDays: 7,
} as const;

const dayMs = 24 * 60 * 60 * 1000;

const msPerSecond = 1000;

export const revisionFile = z.enum(["rendition", "audio", "keyframes", "annotations"]);

export type RevisionFile = z.infer<typeof revisionFile>;

// Each file of a revision has a fixed name and type; the client names only which file it sends.
export const revisionFiles: Record<RevisionFile, { name: string; contentType: string }> = {
  rendition: { name: "rendition.mp4", contentType: "video/mp4" },
  audio: { name: "audio.m4a", contentType: "audio/mp4" },
  keyframes: { name: "keyframes.webp", contentType: "image/webp" },
  annotations: { name: "annotations.json", contentType: "application/json" },
};

type RevisionRef = { captureId: string; revision: number };

type FileRef = RevisionRef & { file: RevisionFile };

export function objectKey({ captureId, revision, file }: FileRef): string {
  return `captures/${captureId}/r${revision}/${revisionFiles[file].name}`;
}

type PartPlan = { size: number; partSize: number };

export function partCount({ size, partSize }: PartPlan): number {
  return Math.max(1, Math.ceil(size / partSize));
}

// The size part `number` must have: partSize, except a shorter last part.
export function partLength({ size, partSize }: PartPlan, number: number): number {
  return Math.min(partSize, size - (number - 1) * partSize);
}

// The part size an upload gets when the client names none: the smallest whole number of MiB, at
// least R2's smallest part, that fits the file in maxParts parts.
export function defaultPartSize(size: number): number {
  return Math.max(UploadLimits.minPartSize, Math.ceil(size / UploadLimits.maxParts / mebibyte) * mebibyte);
}

const startUpload = z
  .strictObject({
    file: revisionFile,
    size: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
    partSize: z.number().int().min(UploadLimits.minPartSize).max(UploadLimits.maxPartSize).optional(),
  })
  .transform(({ partSize, ...rest }) => ({ ...rest, partSize: partSize ?? defaultPartSize(rest.size) }))
  .refine((plan) => partCount(plan) <= UploadLimits.maxParts && plan.partSize <= UploadLimits.maxPartSize, {
    message: `size needs more than ${UploadLimits.maxParts} parts of at most ${UploadLimits.maxPartSize} bytes; use larger parts`,
    path: ["partSize"],
  })
  .refine(({ file, size }) => file !== "annotations" || size <= UploadLimits.maxAnnotationsSize, {
    message: `annotations.json is at most ${UploadLimits.maxAnnotationsSize} bytes`,
    path: ["size"],
  });

const declaredPart = z.strictObject({ number: z.number().int().positive(), md5: md5Base64 });

type DeclaredPart = z.infer<typeof declaredPart>;

function partList(max: number) {
  return z
    .array(declaredPart)
    .min(1)
    .max(max)
    .refine((parts) => new Set(parts.map((p) => p.number)).size === parts.length, { message: "Each part number once" });
}

const uploadState = z.enum(["open", "completed", "aborted", "expired", "refused"]);

const uploadRow = z.object({
  id: z.string(),
  capture_id: z.string(),
  revision: z.number().int(),
  file: revisionFile,
  object_key: z.string(),
  r2_upload_id: z.string(),
  size: z.number().int(),
  part_size: z.number().int(),
  state: uploadState,
  created_at: z.string(),
  finished_at: z.string().nullable(),
});

type Upload = z.infer<typeof uploadRow>;

const uploadsPath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/uploads$/;

const uploadPath = /^\/api\/uploads\/([^/]+)$/;

const partsPath = /^\/api\/uploads\/([^/]+)\/parts$/;

const completePath = /^\/api\/uploads\/([^/]+)\/complete$/;

const abortPath = /^\/api\/uploads\/([^/]+)\/abort$/;

export const uploadRoutes: Route[] = [
  { method: "POST", path: uploadsPath, handle: start },
  { method: "GET", path: uploadPath, handle: show },
  { method: "POST", path: partsPath, handle: targets },
  { method: "POST", path: completePath, handle: complete },
  { method: "POST", path: abortPath, handle: abort },
];

const notConfiguredBody = { error: "Uploads are not set up on this Worker" };

export function staleBefore(): string {
  return new Date(Date.now() - UploadLimits.maxAgeDays * dayMs).toISOString();
}

function store(env: Cloudflare.Env): MultipartStore | undefined {
  const settings = s3Config(env);
  return settings === undefined ? undefined : new MultipartStore(settings);
}

function ref(upload: Upload): UploadRef {
  return { key: upload.object_key, uploadId: upload.r2_upload_id };
}

function plan(upload: Upload): PartPlan {
  return { size: upload.size, partSize: upload.part_size };
}

function shown(upload: Upload) {
  return {
    id: upload.id,
    captureId: upload.capture_id,
    revision: upload.revision,
    file: upload.file,
    objectKey: upload.object_key,
    size: upload.size,
    partSize: upload.part_size,
    partCount: partCount(plan(upload)),
    state: upload.state,
    createdAt: upload.created_at,
    expiresAt: new Date(Date.parse(upload.created_at) + UploadLimits.maxAgeDays * dayMs).toISOString(),
  };
}

type Ending = { upload: Upload; state: z.infer<typeof uploadState> };

async function finish(env: Cloudflare.Env, { upload, state }: Ending): Promise<void> {
  await env.DB.prepare("UPDATE uploads SET state = ?2, finished_at = ?3 WHERE id = ?1 AND state = 'open'")
    .bind(upload.id, state, new Date().toISOString())
    .run();
}

// Why this file of the revision cannot start uploading, or undefined when it can.
async function startRefusal(env: Cloudflare.Env, { captureId, revision, file }: FileRef): Promise<Response | undefined> {
  const completed = await env.DB.prepare("SELECT 1 FROM revisions WHERE capture_id = ?1 AND number = ?2").bind(captureId, revision).first();
  if (completed !== null) return Response.json({ error: "That revision is complete; upload to a new revision" }, apiInit(Status.conflict));
  const recorded = await env.DB.prepare("SELECT 1 FROM revision_files WHERE capture_id = ?1 AND revision = ?2 AND file = ?3")
    .bind(captureId, revision, file)
    .first();
  if (recorded !== null) return Response.json({ error: "That file of the revision is already uploaded" }, apiInit(Status.conflict));
  await env.DB.prepare(
    `UPDATE uploads SET state = 'expired', finished_at = ?5
     WHERE capture_id = ?1 AND revision = ?2 AND file = ?3 AND state = 'open' AND created_at < ?4`,
  )
    .bind(captureId, revision, file, staleBefore(), new Date().toISOString())
    .run();
  const open = await env.DB.prepare("SELECT id FROM uploads WHERE capture_id = ?1 AND revision = ?2 AND file = ?3 AND state = 'open'")
    .bind(captureId, revision, file)
    .first();
  if (open === null) return undefined;
  const uploadId = z.object({ id: z.string() }).parse(open).id;
  return Response.json({ error: "That file already has an open upload; resume it", uploadId }, apiInit(Status.conflict));
}

async function start({ request, env, params: [captureId = "", rawRevision = ""] }: OwnerRequest): Promise<Response> {
  const multipart = store(env);
  if (multipart === undefined) return Response.json(notConfiguredBody, apiInit(Status.unavailable));
  const capture = await findCapture(env, captureId);
  const revision = revisionNumber.safeParse(rawRevision);
  if (!capture || !revision.success) return Response.json(notFoundBody, notFoundInit);
  const body = await readBody(request, startUpload);
  if (body instanceof Response) return body;
  const target: FileRef = { captureId, revision: revision.data, file: body.file };
  const refusal = await startRefusal(env, target);
  if (refusal !== undefined) return refusal;
  const key = objectKey(target);
  // Taken before R2 starts the upload, so an object R2 dates from the upload's start is not older.
  const startedAt = new Date().toISOString();
  let uploadId: string;
  try {
    uploadId = await multipart.create(key, revisionFiles[body.file].contentType);
  } catch (error) {
    if (error instanceof S3Error) return Response.json({ error: `R2 refused the request (${error.code})` }, apiInit(Status.badGateway));
    throw error;
  }
  const upload: Upload = {
    id: randomToken(TokenBytes.record),
    capture_id: captureId,
    revision: revision.data,
    file: body.file,
    object_key: key,
    r2_upload_id: uploadId,
    size: body.size,
    part_size: body.partSize,
    state: "open",
    created_at: startedAt,
    finished_at: null,
  };
  // Another start for the same file may have won the race for the one open upload.
  const inserted = await env.DB.prepare(
    `INSERT INTO uploads (id, capture_id, revision, file, object_key, r2_upload_id, size, part_size, state, created_at)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, 'open', ?9) ON CONFLICT DO NOTHING`,
  )
    .bind(upload.id, captureId, upload.revision, upload.file, key, uploadId, upload.size, upload.part_size, upload.created_at)
    .run();
  if (inserted.meta.changes === 0) {
    await multipart.abort(ref(upload));
    return Response.json({ error: "That file already has an open upload; resume it" }, apiInit(Status.conflict));
  }
  return Response.json(shown(upload), apiInit(Status.created));
}

type OpenUpload = { upload: Upload; multipart: MultipartStore };

// The open, unexpired upload the path names, or the answer to give instead.
async function openUpload(env: Cloudflare.Env, id: string): Promise<OpenUpload | Response> {
  const multipart = store(env);
  if (multipart === undefined) return Response.json(notConfiguredBody, apiInit(Status.unavailable));
  if (!recordId.safeParse(id).success) return Response.json(notFoundBody, notFoundInit);
  const row = await env.DB.prepare("SELECT * FROM uploads WHERE id = ?1").bind(id).first();
  if (row === null) return Response.json(notFoundBody, notFoundInit);
  const upload = uploadRow.parse(row);
  if (upload.state === "open" && upload.created_at < staleBefore()) {
    await finish(env, { upload, state: "expired" });
    upload.state = "expired";
  }
  if (upload.state !== "open") return Response.json({ error: `The upload is ${upload.state}`, upload: shown(upload) }, apiInit(Status.gone));
  return { upload, multipart };
}

// The parts R2 holds. An upload R2 no longer knows was either completed in R2 by a request that
// died before D1 recorded it, and is recorded now, or ended by the lifecycle rule or an abort.
async function listStored({ upload, multipart }: OpenUpload, env: Cloudflare.Env): Promise<ListedPart[] | Response> {
  try {
    return await multipart.listParts(ref(upload));
  } catch (error) {
    if (!(error instanceof S3Error)) throw error;
    if (error.code !== "NoSuchUpload") return Response.json({ error: `R2 refused the request (${error.code})` }, apiInit(Status.badGateway));
    const object = await env.MEDIA.head(upload.object_key);
    if (object !== null && object.size === upload.size && object.uploaded.getTime() >= Date.parse(upload.created_at)) return record(env, upload);
    await finish(env, { upload, state: "expired" });
    return Response.json({ error: "R2 no longer holds this upload; start it again" }, apiInit(Status.gone));
  }
}

// The upload and the parts R2 already holds, so an interrupted upload sends only the rest.
async function show({ env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  const open = await openUpload(env, id);
  if (open instanceof Response) return open;
  const stored = await listStored(open, env);
  if (stored instanceof Response) return stored;
  const parts = stored.map((p) => ({ number: p.number, size: p.size, md5: md5OfEtag(p.etag) ?? null }));
  return Response.json({ ...shown(open.upload), parts }, apiInit());
}

async function targets({ request, env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  const open = await openUpload(env, id);
  if (open instanceof Response) return open;
  const { upload, multipart } = open;
  const count = partCount(plan(upload));
  const body = await readBody(
    request,
    z.strictObject({
      parts: partList(UploadLimits.targetsPerCall).refine((parts) => parts.every((p) => p.number <= count), {
        message: `Part numbers run from 1 to ${count}`,
      }),
    }),
  );
  if (body instanceof Response) return body;
  const expiresAt = new Date(Date.now() + partTargetSeconds * msPerSecond).toISOString();
  const signed = await Promise.all(body.parts.map((part) => multipart.partTarget(ref(upload), part)));
  const parts = signed.map((target) => ({ ...target, size: partLength(plan(upload), target.number), expiresAt }));
  return Response.json({ parts }, apiInit());
}

type Mismatch = { number: number; problem: "missing" | "size" | "md5" };

type PartLists = { declared: DeclaredPart[]; stored: ListedPart[] };

function mismatches(upload: Upload, { declared, stored }: PartLists): Mismatch[] {
  const byNumber = new Map(stored.map((p) => [p.number, p]));
  const found: Mismatch[] = [];
  for (const part of declared) {
    const held = byNumber.get(part.number);
    if (held === undefined) found.push({ number: part.number, problem: "missing" });
    else if (held.size !== partLength(plan(upload), part.number)) found.push({ number: part.number, problem: "size" });
    else if (md5OfEtag(held.etag) !== part.md5) found.push({ number: part.number, problem: "md5" });
  }
  return found;
}

async function complete({ request, env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  const open = await openUpload(env, id);
  if (open instanceof Response) return open;
  const { upload, multipart } = open;
  const count = partCount(plan(upload));
  const body = await readBody(
    request,
    z.strictObject({
      parts: partList(UploadLimits.maxParts).refine((parts) => parts.length === count && parts.every((p, i) => p.number === i + 1), {
        message: `List every part, 1 to ${count}, in order`,
      }),
    }),
  );
  if (body instanceof Response) return body;
  const stored = await listStored(open, env);
  if (stored instanceof Response) return stored;
  const wrong = mismatches(upload, { declared: body.parts, stored });
  if (wrong.length > 0) {
    return Response.json({ error: "Some parts are missing or differ; upload them again", parts: wrong }, apiInit(Status.conflict));
  }
  const etags = new Map(stored.map((p) => [p.number, p.etag]));
  try {
    await multipart.complete(
      ref(upload),
      body.parts.map((p) => ({ ...p, etag: etags.get(p.number) ?? "" })),
    );
  } catch (error) {
    if (!(error instanceof S3Error)) throw error;
    return Response.json({ error: `R2 refused to complete the upload (${error.code})` }, apiInit(Status.conflict));
  }
  return record(env, upload);
}

// The completed object as R2 holds it, checked before D1 records it as the revision's file.
async function record(env: Cloudflare.Env, upload: Upload): Promise<Response> {
  const object = upload.file === "annotations" ? await env.MEDIA.get(upload.object_key) : await env.MEDIA.head(upload.object_key);
  if (object === null || object.size !== upload.size) {
    if (object !== null) await env.MEDIA.delete(upload.object_key);
    await finish(env, { upload, state: "refused" });
    return Response.json({ error: "The completed object is not the size the upload declared" }, apiInit(Status.conflict));
  }
  if (upload.file === "annotations" && !(await isPublicAnnotations(object))) {
    await env.MEDIA.delete(upload.object_key);
    await finish(env, { upload, state: "refused" });
    const error = "annotations.json must hold only public fields (docs/annotations.md), never a private note";
    return Response.json({ error }, apiInit(Status.unprocessable));
  }
  const now = new Date().toISOString();
  const { contentType } = revisionFiles[upload.file];
  await env.DB.batch([
    env.DB.prepare(
      `INSERT INTO revision_files (capture_id, revision, file, object_key, content_type, size, etag, created_at)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)`,
    ).bind(upload.capture_id, upload.revision, upload.file, upload.object_key, contentType, object.size, object.etag, now),
    env.DB.prepare("UPDATE uploads SET state = 'completed', finished_at = ?2 WHERE id = ?1").bind(upload.id, now),
  ]);
  return Response.json({ ...shown({ ...upload, state: "completed" }), etag: object.etag }, apiInit());
}

async function isPublicAnnotations(object: R2Object | R2ObjectBody): Promise<boolean> {
  if (!("text" in object)) return false;
  try {
    return publicAnnotations.safeParse(JSON.parse(await object.text())).success;
  } catch {
    return false;
  }
}

async function abort({ env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  const open = await openUpload(env, id);
  if (open instanceof Response) return open;
  const { upload, multipart } = open;
  try {
    await multipart.abort(ref(upload));
  } catch (error) {
    if (!(error instanceof S3Error)) throw error;
    return Response.json({ error: `R2 refused the request (${error.code})` }, apiInit(Status.badGateway));
  }
  await finish(env, { upload, state: "aborted" });
  return Response.json(shown({ ...upload, state: "aborted" }), apiInit());
}
