import { type SharedRevision, findSharedRevision } from "./db";
import { Status, noStore } from "./http";
import { notFoundPage, playerPage } from "./pages";
import { type RangeResult, resolveRange } from "./range";
import { secretToken, sha256Hex } from "./tokens";

const htmlHeaders = {
  "content-type": "text/html; charset=utf-8",
  "cache-control": noStore,
  "content-security-policy": "default-src 'none'; media-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

export const notFoundInit: ResponseInit = { status: Status.notFound, headers: htmlHeaders };

const sharePath = /^\/s\/([^/]+)$/;

const videoPath = /^\/s\/([^/]+)\/video\.mp4$/;

// Every guest request reads the grant again, so a revoke stops the next one.
async function lookUp(env: Cloudflare.Env, token: string): Promise<SharedRevision | undefined> {
  const parsed = secretToken.safeParse(token);
  if (!parsed.success) return undefined;
  return findSharedRevision(env.DB, await sha256Hex(parsed.data));
}

// The object in R2 is still the one registered for the revision, not a replacement.
function isRegistered(shared: SharedRevision, object: R2Object | null): object is R2Object {
  return object !== null && object.etag === shared.etag && object.size === shared.size;
}

function hasBody(object: R2Object): object is R2ObjectBody {
  return "body" in object;
}

// The player page or the video of a live grant, or the not-found page for anything else.
export async function serveShare(request: Request, env: Cloudflare.Env): Promise<Response> {
  const { pathname } = new URL(request.url);
  const pageToken = sharePath.exec(pathname)?.[1];
  if (pageToken !== undefined) {
    const shared = await lookUp(env, pageToken);
    const playable = shared !== undefined && isRegistered(shared, await env.MEDIA.head(shared.object_key));
    return playable ? new Response(playerPage(pageToken, shared), { headers: htmlHeaders }) : new Response(notFoundPage, notFoundInit);
  }
  const videoToken = videoPath.exec(pathname)?.[1];
  const shared = videoToken === undefined ? undefined : await lookUp(env, videoToken);
  return shared ? serveVideo(request, env, shared) : new Response(notFoundPage, notFoundInit);
}

// A range asked against another revision's bytes gets the whole current file (RFC 9110, 13.1.5).
function requestedRange(request: Request, shared: SharedRevision): RangeResult {
  const ifRange = request.headers.get("if-range");
  const range = ifRange === null || ifRange === `"${shared.etag}"` ? request.headers.get("range") : null;
  return resolveRange(range, shared.size);
}

type Read = { shared: SharedRevision; range: RangeResult };

// Only the bytes registered for the approved revision are read; a replaced object is not.
async function readObject(request: Request, env: Cloudflare.Env, { shared, range }: Read): Promise<R2Object | null> {
  if (request.method === "HEAD" || range.kind === "unsatisfiable") return env.MEDIA.head(shared.object_key);
  const part = range.kind === "partial" ? { range: { offset: range.range.start, length: range.range.end - range.range.start + 1 } } : {};
  return env.MEDIA.get(shared.object_key, { onlyIf: { etagMatches: shared.etag }, ...part });
}

async function serveVideo(request: Request, env: Cloudflare.Env, shared: SharedRevision): Promise<Response> {
  const { size } = shared;
  const range = requestedRange(request, shared);
  // The object is checked before any answer, a 416 included, so a refused read never says more.
  const object = await readObject(request, env, { shared, range });
  if (!isRegistered(shared, object)) return new Response(notFoundPage, notFoundInit);
  const headers = new Headers({
    "content-type": shared.content_type,
    "accept-ranges": "bytes",
    "cache-control": noStore,
    etag: `"${shared.etag}"`,
    "x-content-type-options": "nosniff",
  });
  if (range.kind === "unsatisfiable") {
    headers.set("content-range", `bytes */${size}`);
    return new Response(null, { status: Status.rangeNotSatisfiable, headers });
  }
  const body = hasBody(object) ? object.body : null;
  if (request.method !== "HEAD" && body === null) return new Response(notFoundPage, notFoundInit);
  const { start, end } = range.kind === "partial" ? range.range : { start: 0, end: size - 1 };
  headers.set("content-length", String(end - start + 1));
  if (range.kind === "partial") headers.set("content-range", `bytes ${start}-${end}/${size}`);
  return new Response(body, { status: range.kind === "partial" ? Status.partialContent : Status.ok, headers });
}
