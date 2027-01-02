import { env } from "cloudflare:workers";
import { Status } from "../src/http";

// A stand-in for R2's S3 endpoint with the multipart behaviour the Worker relies on, as R2's
// documentation and the live run show it: UploadPart refuses x-amz-checksum-* headers and checks a
// signed Content-MD5, a part's ETag is its MD5, uploading a part number again replaces it, parts
// are listed a page at a time, and completion needs every listed part's etag and equal-sized parts
// of at least 5 MiB but the last, then writes the object into the same bucket the Worker's R2
// binding reads. Signatures are not verified here; the live run against R2 does that.

export const s3Host = "00000000000000000000000000000000.r2.cloudflarestorage.com";

const minPartSize = 5 * 1024 * 1024;

type StoredPart = { bytes: Uint8Array; etag: string };

type Upload = { key: string; contentType: string; parts: Map<number, StoredPart> };

export type PartPut = { uploadId: string; number: number; stored: boolean };

const prolog = '<?xml version="1.0" encoding="UTF-8"?>';

const xmlHeaders = { "content-type": "application/xml" };

const noContent = 204;

const forbidden = 403;

const notImplemented = 501;

const defaultPageSize = 3;

// The status R2 answers each error code the stand-in uses with.
const errorStatus = {
  AccessDenied: forbidden,
  BadDigest: Status.badRequest,
  EntityTooSmall: Status.badRequest,
  InvalidPart: Status.badRequest,
  InvalidPartOrder: Status.badRequest,
  InvalidRequest: Status.badRequest,
  MethodNotAllowed: Status.methodNotAllowed,
  NoSuchBucket: Status.notFound,
  NoSuchUpload: Status.notFound,
  NotImplemented: notImplemented,
} as const;

type ErrorCode = keyof typeof errorStatus;

type PartAt = { uploadId: string; upload: Upload; url: URL };

export async function sha256Base64(bytes: Uint8Array): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return btoa(String.fromCharCode(...digest));
}

const hex = { radix: 16, digitsPerByte: 2 } as const;

// A part's MD5 as hex, as R2 lists it for the part's ETag.
async function md5Hex(bytes: Uint8Array): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("MD5", bytes));
  return [...digest].map((b) => b.toString(hex.radix).padStart(hex.digitsPerByte, "0")).join("");
}

// A part's MD5 as Content-MD5 carries it.
export async function md5Base64(bytes: Uint8Array): Promise<string> {
  const digest = new Uint8Array(await crypto.subtle.digest("MD5", bytes));
  return btoa(String.fromCharCode(...digest));
}

// The text of every <name> element, in order; the Worker's XML is flat and has no attributes.
function tag(body: string, name: string): string[] {
  return body
    .split(`<${name}>`)
    .slice(1)
    .map((rest) => rest.split(`</${name}>`)[0] ?? "");
}

export class S3StandIn {
  readonly uploads = new Map<string, Upload>();
  readonly puts: PartPut[] = [];
  // Every error code answered, in order.
  readonly refusals: ErrorCode[] = [];
  private nextId = 1;

  constructor(readonly pageSize = defaultPageSize) {}

  // Global fetch, as the Worker and the test's client call it.
  readonly fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    if (url.host !== s3Host) throw new Error(`Unexpected fetch to ${url.host}`);
    const [, bucket = "", ...rest] = url.pathname.split("/");
    if (bucket !== env.R2_BUCKET) return this.refuse("NoSuchBucket");
    const key = decodeURIComponent(rest.join("/"));
    const signed = url.searchParams.has("X-Amz-Signature") || (request.headers.get("authorization") ?? "").startsWith("AWS4-HMAC-SHA256 ");
    if (!signed) return this.refuse("AccessDenied");
    const uploadId = url.searchParams.get("uploadId");
    if (request.method === "POST" && url.searchParams.has("uploads")) return this.create(key, request);
    if (uploadId === null) return this.refuse("InvalidRequest");
    const upload = this.uploads.get(uploadId);
    if (upload === undefined || upload.key !== key) return this.refuse("NoSuchUpload");
    if (request.method === "PUT") return this.uploadPart(request, { uploadId, upload, url });
    if (request.method === "GET") return this.listParts(upload, url);
    if (request.method === "POST") return this.complete(uploadId, upload, request);
    if (request.method === "DELETE") {
      this.uploads.delete(uploadId);
      return new Response(null, { status: noContent });
    }
    return this.refuse("MethodNotAllowed");
  };

  // An S3 error answer, recorded.
  private refuse(code: ErrorCode): Response {
    this.refusals.push(code);
    return new Response(`${prolog}<Error><Code>${code}</Code><Message>${code}</Message></Error>`, { status: errorStatus[code], headers: xmlHeaders });
  }

  private create(key: string, request: Request): Response {
    // R2 implements no checksum algorithm header here.
    if (request.headers.has("x-amz-checksum-algorithm")) return this.refuse("NotImplemented");
    const id = `upload-${this.nextId++}`;
    this.uploads.set(id, { key, contentType: request.headers.get("content-type") ?? "", parts: new Map() });
    return new Response(`${prolog}<InitiateMultipartUploadResult><Key>${key}</Key><UploadId>${id}</UploadId></InitiateMultipartUploadResult>`, { headers: xmlHeaders });
  }

  private async uploadPart(request: Request, { uploadId, upload, url }: PartAt): Promise<Response> {
    const number = Number(url.searchParams.get("partNumber"));
    const signedHeaders = (url.searchParams.get("X-Amz-SignedHeaders") ?? "").split(";");
    // R2's UploadPart implements no x-amz-checksum-* header; it checks Content-MD5.
    if ([...request.headers.keys()].some((name) => name.startsWith("x-amz-checksum-"))) return this.refuse("NotImplemented");
    const declared = request.headers.get("content-md5");
    if (!signedHeaders.includes("content-md5") || declared === null) return this.refuse("InvalidRequest");
    const bytes = new Uint8Array(await request.arrayBuffer());
    if ((await md5Base64(bytes)) !== declared) {
      this.puts.push({ uploadId, number, stored: false });
      return this.refuse("BadDigest");
    }
    const etag = await md5Hex(bytes);
    upload.parts.set(number, { bytes, etag });
    this.puts.push({ uploadId, number, stored: true });
    return new Response(null, { headers: { etag: `"${etag}"` } });
  }

  private listParts(upload: Upload, url: URL): Response {
    const marker = Number(url.searchParams.get("part-number-marker") ?? "0");
    const numbers = [...upload.parts.keys()].sort((a, b) => a - b).filter((n) => n > marker);
    const page = numbers.slice(0, this.pageSize);
    const truncated = numbers.length > page.length;
    const parts = page
      .map((n) => {
        const part = upload.parts.get(n);
        return `<Part><PartNumber>${n}</PartNumber><ETag>"${part?.etag}"</ETag><Size>${part?.bytes.byteLength}</Size></Part>`;
      })
      .join("");
    const next = truncated ? `<NextPartNumberMarker>${page.at(-1)}</NextPartNumberMarker>` : "";
    return new Response(`${prolog}<ListPartsResult><IsTruncated>${truncated}</IsTruncated>${next}${parts}</ListPartsResult>`, { headers: xmlHeaders });
  }

  private async complete(uploadId: string, upload: Upload, request: Request): Promise<Response> {
    const listed = tag(await request.text(), "Part").map((part) => ({
      number: Number(tag(part, "PartNumber")[0]),
      etag: (tag(part, "ETag")[0] ?? "").replaceAll('"', ""),
    }));
    const chosen: Uint8Array[] = [];
    for (const [i, part] of listed.entries()) {
      const stored = upload.parts.get(part.number);
      if (stored === undefined || stored.etag !== part.etag) return this.refuse("InvalidPart");
      if (i > 0 && part.number <= (listed[i - 1]?.number ?? 0)) return this.refuse("InvalidPartOrder");
      chosen.push(stored.bytes);
    }
    const first = chosen[0]?.byteLength ?? 0;
    const unequal = chosen.slice(0, -1).some((b) => b.byteLength !== first || b.byteLength < minPartSize);
    if (chosen.length === 0 || unequal || (chosen.at(-1)?.byteLength ?? 0) > first) return this.refuse("EntityTooSmall");
    const whole = new Uint8Array(chosen.reduce((n, b) => n + b.byteLength, 0));
    let offset = 0;
    for (const bytes of chosen) {
      whole.set(bytes, offset);
      offset += bytes.byteLength;
    }
    await env.MEDIA.put(upload.key, whole, { httpMetadata: { contentType: upload.contentType } });
    this.uploads.delete(uploadId);
    return new Response(`${prolog}<CompleteMultipartUploadResult><Key>${upload.key}</Key></CompleteMultipartUploadResult>`, { headers: xmlHeaders });
  }
}
