import { notFoundPage, playerPage } from "./pages";
import { resolveRange } from "./range";
import { findShare } from "./shares";

const Status = {
  ok: 200,
  partialContent: 206,
  notFound: 404,
  methodNotAllowed: 405,
  rangeNotSatisfiable: 416,
} as const;

const htmlHeaders = {
  "content-type": "text/html; charset=utf-8",
  "content-security-policy": "default-src 'none'; media-src 'self'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
};

const sharePath = /^\/s\/([^/]+)$/;
const videoPath = /^\/s\/([^/]+)\/video\.mp4$/;

export default {
  async fetch(request): Promise<Response> {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method not allowed", { status: Status.methodNotAllowed, headers: { allow: "GET, HEAD" } });
    }
    const { pathname } = new URL(request.url);

    if (pathname === "/health") {
      return Response.json({ status: "ok" }, { headers: { "cache-control": "no-store" } });
    }

    return serveShare(request, pathname) ?? new Response(notFoundPage, { status: Status.notFound, headers: htmlHeaders });
  },
} satisfies ExportedHandler;

// The player page or the video of a known share, or undefined for anything else.
function serveShare(request: Request, pathname: string): Response | undefined {
  const pageId = sharePath.exec(pathname)?.[1];
  const pageShare = pageId === undefined ? undefined : findShare(pageId);
  if (pageId !== undefined && pageShare) return new Response(playerPage(pageId, pageShare), { headers: htmlHeaders });

  const videoId = videoPath.exec(pathname)?.[1];
  const videoShare = videoId === undefined ? undefined : findShare(videoId);
  return videoShare ? serveVideo(request, videoShare.video) : undefined;
}

function serveVideo(request: Request, video: ArrayBuffer): Response {
  const size = video.byteLength;
  const headers = new Headers({
    "content-type": "video/mp4",
    "accept-ranges": "bytes",
    "cache-control": "public, max-age=3600",
    "x-content-type-options": "nosniff",
  });
  const range = resolveRange(request.headers.get("range"), size);
  if (range.kind === "unsatisfiable") {
    headers.set("content-range", `bytes */${size}`);
    return new Response(null, { status: Status.rangeNotSatisfiable, headers });
  }
  const lastByte = size - 1;
  const { start, end } = range.kind === "partial" ? range.range : { start: 0, end: lastByte };
  const length = end - start + 1;
  headers.set("content-length", String(length));
  if (range.kind === "partial") headers.set("content-range", `bytes ${start}-${end}/${size}`);
  const body = request.method === "HEAD" ? null : video.slice(start, start + length);
  return new Response(body, { status: range.kind === "partial" ? Status.partialContent : Status.ok, headers });
}
