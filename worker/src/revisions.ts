import { z } from "zod";
import { type OwnerRequest, type Route, findCapture, notFoundBody, notFoundInit, readBody, revisionNumber } from "./api";
import { Status, apiInit } from "./http";
import { processingRoute } from "./processing/jobs";
import { processCompleted } from "./processing/routes";
import { keyframeSheet } from "./processing/results";
import { revisionFile, staleBefore } from "./uploads";

// A revision's uploaded files, and completing the revision once they are all in R2.

type RevisionRef = { captureId: string; revision: number };

const completeRevisionPath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/complete$/;

// The keyframe sheet's layout is optional; with it, image descriptions carry each keyframe's time.
const completeBody = z.strictObject({ route: processingRoute.default("a"), keyframes: keyframeSheet.optional() });

const fileRow = z.object({
  revision: z.number().int(),
  file: revisionFile,
  object_key: z.string(),
  content_type: z.string(),
  size: z.number().int(),
  etag: z.string(),
  created_at: z.string(),
});

export type FileRow = z.infer<typeof fileRow>;

export async function revisionFilesOf(env: Cloudflare.Env, captureId: string): Promise<FileRow[]> {
  const rows = await env.DB.prepare(
    "SELECT revision, file, object_key, content_type, size, etag, created_at FROM revision_files WHERE capture_id = ?1 ORDER BY revision, file",
  )
    .bind(captureId)
    .all();
  return z.array(fileRow).parse(rows.results);
}

// Why the revision cannot be completed yet, or its rendition when it can.
async function renditionOf(env: Cloudflare.Env, { captureId, revision }: RevisionRef): Promise<FileRow | Response> {
  const uploading = await env.DB.prepare(
    "SELECT file FROM uploads WHERE capture_id = ?1 AND revision = ?2 AND state = 'open' AND created_at >= ?3 ORDER BY file",
  )
    .bind(captureId, revision, staleBefore())
    .all();
  const files = z.array(z.object({ file: revisionFile })).parse(uploading.results).map((f) => f.file);
  if (files.length > 0) return Response.json({ error: "Some files of the revision are still uploading", files }, apiInit(Status.conflict));
  const recorded = await revisionFilesOf(env, captureId);
  const rendition = recorded.find((f) => f.revision === revision && f.file === "rendition");
  if (rendition === undefined) return Response.json({ error: "Upload the revision's rendition first" }, apiInit(Status.conflict));
  const object = await env.MEDIA.head(rendition.object_key);
  if (object === null || object.etag !== rendition.etag) {
    return Response.json({ error: "The rendition in R2 is no longer the one uploaded" }, apiInit(Status.conflict));
  }
  return rendition;
}

// Makes the uploaded revision one the owner can approve and share: its rendition becomes the
// revision's video, and its processing starts. Refused while any of its files is still
// uploading.
async function completeRevision({ request, env, params: [captureId = "", rawRevision = ""] }: OwnerRequest): Promise<Response> {
  const capture = await findCapture(env, captureId);
  const revision = revisionNumber.safeParse(rawRevision);
  if (!capture || !revision.success) return Response.json(notFoundBody, notFoundInit);
  const body = await readBody(request, completeBody);
  if (body instanceof Response) return body;
  const rendition = await renditionOf(env, { captureId, revision: revision.data });
  if (rendition instanceof Response) return rendition;
  const now = new Date().toISOString();
  const inserted = await env.DB.prepare(
    `INSERT INTO revisions (capture_id, number, object_key, content_type, size, etag, created_at)
     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT DO NOTHING`,
  )
    .bind(captureId, revision.data, rendition.object_key, rendition.content_type, rendition.size, rendition.etag, now)
    .run();
  if (inserted.meta.changes === 0) return Response.json({ error: "That revision is already complete" }, apiInit(Status.conflict));
  const files = (await revisionFilesOf(env, captureId))
    .filter((f) => f.revision === revision.data)
    .map((f) => ({ file: f.file, objectKey: f.object_key, contentType: f.content_type, size: f.size }));
  const job = await processCompleted(env, { captureId, revision: revision.data }, body);
  const processing = { state: job.state, reason: job.reason };
  return Response.json({ captureId, number: revision.data, createdAt: now, files, processing }, apiInit(Status.created));
}

export const revisionRoutes: Route[] = [{ method: "POST", path: completeRevisionPath, handle: completeRevision }];
