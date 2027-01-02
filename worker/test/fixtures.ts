import { applyD1Migrations } from "cloudflare:test";
import { env, exports } from "cloudflare:workers";
import { expect, vi } from "vitest";
import { z } from "zod";
import { Status } from "../src/http";
import { S3StandIn, md5Base64 } from "./s3-stand-in";

// Its SHA-256 is OWNER_TOKEN_SHA256 in vitest.config.ts.
export const ownerToken = "lucid-test-owner-token-00000000000000000000";

export async function resetStorage(): Promise<void> {
  await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
  await env.DB.batch(
    ["subscription_hosts", "processing_results", "processing_jobs", "processing_spend", "processing_settings", "revision_files", "uploads", "grants", "revisions", "captures"].map((table) => env.DB.prepare(`DELETE FROM ${table}`)),
  );
  const listed = await env.MEDIA.list();
  if (listed.objects.length > 0) await env.MEDIA.delete(listed.objects.map((o) => o.key));
}

export const mp4 = { httpMetadata: { contentType: "video/mp4" } };

// Routes every fetch the Worker and the test client make to R2's S3 endpoint to a fresh stand-in.
export function useS3StandIn(pageSize?: number): S3StandIn {
  const standIn = new S3StandIn(pageSize);
  vi.spyOn(globalThis, "fetch").mockImplementation(standIn.fetch);
  return standIn;
}

const serverError = 500;

type OwnerCall = { body?: unknown; token?: string | null; method?: string };

// An owner API call: POST when it has a body, GET otherwise, with the owner token unless told.
export async function owner(path: string, { body, token = ownerToken, method }: OwnerCall = {}): Promise<Response> {
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (token !== null) headers.authorization = `Bearer ${token}`;
  const response = await exports.default.fetch(
    new Request(`https://lucid.test${path}`, {
      method: method ?? (body === undefined ? "GET" : "POST"),
      headers,
      body: body === undefined ? undefined : JSON.stringify(body),
    }),
  );
  expect(response.status).toBeLessThan(serverError);
  return response;
}

export const MiB = 1024 * 1024;

export const startedUpload = z.object({ id: z.string(), objectKey: z.string(), partCount: z.number(), partSize: z.number() });

const targets = z.object({ parts: z.array(z.object({ number: z.number(), url: z.string(), method: z.literal("PUT"), headers: z.record(z.string(), z.string()) })) });

export const storedParts = z.object({ parts: z.array(z.object({ number: z.number(), size: z.number(), md5: z.string().nullable() })) });

export type Part = { number: number; bytes: Uint8Array; md5: string };

// The file cut into the parts the Mac uploads, each with its MD5.
export async function partsOf(bytes: Uint8Array, partSize: number): Promise<Part[]> {
  const count = Math.max(1, Math.ceil(bytes.byteLength / partSize));
  return Promise.all(
    Array.from({ length: count }, async (_, i) => {
      const slice = bytes.subarray(i * partSize, Math.min((i + 1) * partSize, bytes.byteLength));
      return { number: i + 1, bytes: slice, md5: await md5Base64(slice) };
    }),
  );
}

export async function createCapture(title = "Capture"): Promise<string> {
  const response = await owner("/api/captures", { body: { title } });
  expect(response.status).toBe(Status.created);
  return z.object({ id: z.string() }).parse(await response.json()).id;
}

const minPartSize = 5 * MiB;

type UploadStart = { file: string; size: number; partSize?: number };

export async function startUpload(captureId: string, revision: number, { file, size, partSize = minPartSize }: UploadStart) {
  const response = await owner(`/api/captures/${captureId}/revisions/${revision}/uploads`, { body: { file, size, partSize } });
  expect(response.status, await response.clone().text()).toBe(Status.created);
  return startedUpload.parse(await response.json());
}

// PUTs each part straight to its signed target, as the Mac does; `body` replaces the bytes sent.
type Sending = { body?: (part: Part) => Uint8Array };

export async function sendParts(uploadId: string, parts: Part[], { body }: Sending = {}): Promise<number[]> {
  if (parts.length === 0) return [];
  const response = await owner(`/api/uploads/${uploadId}/parts`, { body: { parts: parts.map(({ number, md5 }) => ({ number, md5 })) } });
  expect(response.status, await response.clone().text()).toBe(Status.ok);
  const signed = targets.parse(await response.json()).parts;
  const statuses: number[] = [];
  for (const [i, target] of signed.entries()) {
    const part = parts[i];
    if (part === undefined) throw new Error("A target for a part not asked for");
    const sent = await fetch(target.url, { method: target.method, headers: target.headers, body: body ? body(part) : part.bytes });
    statuses.push(sent.status);
  }
  return statuses;
}

export async function listStored(uploadId: string) {
  const response = await owner(`/api/uploads/${uploadId}`);
  expect(response.status).toBe(Status.ok);
  return storedParts.parse(await response.json()).parts;
}

export function completeUpload(uploadId: string, parts: Pick<Part, "number" | "md5">[]): Promise<Response> {
  return owner(`/api/uploads/${uploadId}/complete`, { body: { parts: parts.map(({ number, md5 }) => ({ number, md5 })) } });
}

// Uploads one whole file of a revision without interruption.
type FileUpload = { file: string; bytes: Uint8Array; partSize?: number };

export async function uploadFile(captureId: string, revision: number, { file, bytes, partSize = minPartSize }: FileUpload) {
  const upload = await startUpload(captureId, revision, { file, size: bytes.byteLength, partSize });
  const parts = await partsOf(bytes, partSize);
  expect(await sendParts(upload.id, parts)).toEqual(parts.map(() => Status.ok));
  const completed = await completeUpload(upload.id, parts);
  expect(completed.status, await completed.clone().text()).toBe(Status.ok);
  return upload;
}

type Expected = { status: number };

// Completes the revision, expecting the given status, and returns the answer's body.
export async function completeRevision(captureId: string, revision: number, { status }: Expected): Promise<unknown> {
  const response = await owner(`/api/captures/${captureId}/revisions/${revision}/complete`, { body: {} });
  expect(response.status, await response.clone().text()).toBe(status);
  return response.json();
}
