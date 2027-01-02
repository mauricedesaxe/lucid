import { z } from "zod";
import { type OwnerRequest, type Route, findCapture, notFoundBody, notFoundInit, readBody, revisionNumber } from "./api";
import { grantRow, revisionRow } from "./db";
import { Status, apiHeaders, apiInit } from "./http";
import { TokenBytes, randomToken, recordId, secretToken, sha256Hex } from "./tokens";
import { jobsOf } from "./processing/jobs";
import { processingRoutes } from "./processing/routes";
import { revisionFilesOf, revisionRoutes } from "./revisions";
import { uploadRoutes } from "./uploads";

// The owner API: add captures, upload their revisions (uploads.ts), approve the one guests see,
// and create or revoke share grants. Every route needs the owner token.

const ownerHashPattern = /^[0-9a-f]{64}$/;

const bearerPattern = /^Bearer \S+$/;

const capturesPath = /^\/api\/captures$/;

const capturePath = /^\/api\/captures\/([^/]+)$/;

const approvePath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/approve$/;

const grantsPath = /^\/api\/captures\/([^/]+)\/grants$/;

const revokePath = /^\/api\/grants\/([^/]+)\/revoke$/;

const ownerHash = z.string().regex(ownerHashPattern);

const bearer = z
  .string()
  .regex(bearerPattern)
  .transform((value) => value.slice("Bearer ".length))
  .pipe(secretToken);

const createCapture = z.object({
  title: z.string().trim().min(1).max(200),
  description: z.string().trim().max(2000).default(""),
});

const routes: Route[] = [
  { method: "POST", path: capturesPath, handle: addCapture },
  { method: "GET", path: capturePath, handle: showCapture },
  ...uploadRoutes,
  ...revisionRoutes,
  ...processingRoutes,
  { method: "POST", path: approvePath, handle: approveRevision },
  { method: "POST", path: grantsPath, handle: createGrant },
  { method: "POST", path: revokePath, handle: revokeGrant },
];

async function isOwner(request: Request, env: Cloudflare.Env): Promise<boolean> {
  const expected = ownerHash.safeParse(env.OWNER_TOKEN_SHA256);
  const presented = bearer.safeParse(request.headers.get("authorization"));
  if (!expected.success || !presented.success) return false;
  const encoder = new TextEncoder();
  const actual = encoder.encode(await sha256Hex(presented.data));
  return crypto.subtle.timingSafeEqual(actual, encoder.encode(expected.data));
}

export async function serveOwner(request: Request, env: Cloudflare.Env): Promise<Response> {
  if (!(await isOwner(request, env))) return Response.json({ error: "Owner token required" }, { status: Status.unauthorized, headers: { ...apiHeaders, "www-authenticate": "Bearer" } });
  const { pathname } = new URL(request.url);
  for (const route of routes) {
    const match = route.path.exec(pathname);
    if (match === null) continue;
    if (request.method !== route.method) {
      return new Response("Method not allowed", { status: Status.methodNotAllowed, headers: { allow: route.method } });
    }
    return route.handle({ request, env, params: match.slice(1) });
  }
  return Response.json(notFoundBody, notFoundInit);
}

async function addCapture({ request, env }: OwnerRequest): Promise<Response> {
  const body = await readBody(request, createCapture);
  if (body instanceof Response) return body;
  const id = randomToken(TokenBytes.record);
  const createdAt = new Date().toISOString();
  await env.DB.prepare(
    "INSERT INTO captures (id, title, description, approved_revision, created_at) VALUES (?1, ?2, ?3, NULL, ?4)",
  )
    .bind(id, body.title, body.description, createdAt)
    .run();
  return Response.json({ id, title: body.title, description: body.description, createdAt }, apiInit(Status.created));
}

async function showCapture({ env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  const capture = await findCapture(env, id);
  if (!capture) return Response.json(notFoundBody, notFoundInit);
  const [revisions, grants] = await env.DB.batch([
    env.DB.prepare(
      "SELECT number, object_key, content_type, size, etag, created_at FROM revisions WHERE capture_id = ?1 ORDER BY number",
    ).bind(id),
    env.DB.prepare(
      "SELECT id, capture_id, created_at, revoked_at FROM grants WHERE capture_id = ?1 ORDER BY created_at",
    ).bind(id),
  ]);
  const shownRevisions = z.array(revisionRow).parse(revisions?.results ?? []);
  const shownGrants = z.array(grantRow).parse(grants?.results ?? []);
  const files = await revisionFilesOf(env, id);
  const jobs = await jobsOf(env, id);
  const filesOf = (revision: number) =>
    files.filter((f) => f.revision === revision).map((f) => ({ file: f.file, objectKey: f.object_key, contentType: f.content_type, size: f.size }));
  const completed = new Set(shownRevisions.map((r) => r.number));
  return Response.json({
      id: capture.id,
      title: capture.title,
      description: capture.description,
      approvedRevision: capture.approved_revision,
      createdAt: capture.created_at,
      revisions: shownRevisions.map((r) => ({
        number: r.number,
        objectKey: r.object_key,
        contentType: r.content_type,
        size: r.size,
        createdAt: r.created_at,
        files: filesOf(r.number),
        processing: jobs.get(r.number) ?? null,
      })),
      // Files already uploaded for revisions not yet completed.
      uploading: [...new Set(files.map((f) => f.revision))]
        .filter((revision) => !completed.has(revision))
        .map((revision) => ({ number: revision, files: filesOf(revision) })),
      grants: shownGrants.map((g) => ({ id: g.id, createdAt: g.created_at, revokedAt: g.revoked_at })),
  }, apiInit());
}

async function approveRevision({ env, params: [captureId = "", rawNumber = ""] }: OwnerRequest): Promise<Response> {
  const number = revisionNumber.safeParse(rawNumber);
  if (!recordId.safeParse(captureId).success || !number.success) return Response.json(notFoundBody, notFoundInit);
  const result = await env.DB.prepare(
    `UPDATE captures SET approved_revision = ?2
     WHERE id = ?1 AND EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number = ?2)`,
  )
    .bind(captureId, number.data)
    .run();
  if (result.meta.changes === 0) return Response.json(notFoundBody, notFoundInit);
  return Response.json({ captureId, approvedRevision: number.data }, apiInit());
}

async function createGrant({ request, env, params: [captureId = ""] }: OwnerRequest): Promise<Response> {
  const capture = await findCapture(env, captureId);
  if (!capture) return Response.json(notFoundBody, notFoundInit);
  const id = randomToken(TokenBytes.record);
  const token = randomToken(TokenBytes.secret);
  const createdAt = new Date().toISOString();
  await env.DB.prepare(
    "INSERT INTO grants (id, token_hash, capture_id, created_at, revoked_at) VALUES (?1, ?2, ?3, ?4, NULL)",
  )
    .bind(id, await sha256Hex(token), captureId, createdAt)
    .run();
  // The link is returned once and never stored.
  const url = new URL(`/s/${token}`, request.url).toString();
  return Response.json({ id, captureId, url, createdAt }, apiInit(Status.created));
}

async function revokeGrant({ env, params: [id = ""] }: OwnerRequest): Promise<Response> {
  if (!recordId.safeParse(id).success) return Response.json(notFoundBody, notFoundInit);
  const row = await env.DB.prepare(
    "UPDATE grants SET revoked_at = COALESCE(revoked_at, ?2) WHERE id = ?1 RETURNING id, capture_id, created_at, revoked_at",
  )
    .bind(id, new Date().toISOString())
    .first();
  if (row === null) return Response.json(notFoundBody, notFoundInit);
  const grant = grantRow.parse(row);
  return Response.json({ id: grant.id, captureId: grant.capture_id, createdAt: grant.created_at, revokedAt: grant.revoked_at }, apiInit());
}
