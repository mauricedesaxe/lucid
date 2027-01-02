import { env, exports } from "cloudflare:workers";
import { beforeEach, describe, expect, test, vi } from "vitest";
import { z } from "zod";
import lifecycle from "../r2-lifecycle.json";
import worker from "../src/index";
import { UploadLimits } from "../src/uploads";
import {
  MiB,
  completeRevision,
  completeUpload,
  createCapture,
  listStored,
  owner,
  ownerToken,
  partsOf,
  resetStorage,
  sendParts,
  startUpload,
  uploadFile,
  useS3StandIn,
} from "./fixtures";
import { type S3StandIn, sha256Base64 } from "./s3-stand-in";

let standIn: S3StandIn;

beforeEach(async () => {
  standIn = useS3StandIn(1);
  await resetStorage();
});

function bytesOf(length: number, seed = 1): Uint8Array {
  const bytes = new Uint8Array(length);
  for (let i = 0; i < length; i++) bytes[i] = (i * 31 + seed) % 251;
  return bytes;
}

// Large byte arrays are compared by hash: a failed deep comparison would print megabytes.
async function hashOf(bytes: ArrayBuffer | Uint8Array | undefined): Promise<string> {
  return sha256Base64(new Uint8Array(bytes ?? new ArrayBuffer(0)));
}

const publicMarks = {
  marks: [
    {
      box: { height: 0.06, width: 0.3, x: 0.11, y: 0.23 },
      color: { alpha: 1, blue: 0.118, green: 0.11, red: 0.11 },
      id: "5D1E3B7A-0000-4000-8000-000000000001",
      kind: "mask",
      lineWidth: 0.006,
      mask: "solid",
      source: { height: 588, width: 900, x: 310, y: 180 },
      start: 0,
    },
    {
      box: { height: 0.08, width: 0.2, x: 0.05, y: 0.3 },
      color: { alpha: 1, blue: 0.188, green: 0.231, red: 1 },
      end: 6.2,
      id: "5D1E3B7A-0000-4000-8000-000000000002",
      kind: "ink",
      lineWidth: 0.006,
      points: [
        { x: 0.05, y: 0.38 },
        { x: 0.15, y: 0.3 },
      ],
      start: 2.75,
    },
  ],
  schema: "lucid.annotations",
  version: 1,
  video: { height: 1176, name: "recording.mp4", width: 1800 },
};

const encoder = new TextEncoder();

describe("starting an upload", () => {
  test("derives every object key from the capture and revision, never from the client", async () => {
    const captureId = await createCapture();
    const names = { rendition: "rendition.mp4", audio: "audio.m4a", keyframes: "keyframes.webp", annotations: "annotations.json" };
    for (const [file, name] of Object.entries(names)) {
      const upload = await startUpload(captureId, 3, { file, size: 100 });
      expect(upload.objectKey).toBe(`captures/${captureId}/r3/${name}`);
    }
    for (const body of [
      { file: "rendition", size: 100, partSize: 5 * MiB, name: "evil.mp4" },
      { file: "rendition", size: 100, partSize: 5 * MiB, objectKey: "captures/x/evil.mp4" },
      { file: "../rendition", size: 100, partSize: 5 * MiB },
      { file: "export.mp4", size: 100, partSize: 5 * MiB },
    ]) {
      expect((await owner(`/api/captures/${captureId}/revisions/4/uploads`, { body })).status).toBe(400);
    }
  });

  test.each([
    ["a part under 5 MiB", { file: "rendition", size: 20 * MiB, partSize: 5 * MiB - 1 }],
    ["a part over 5 GiB", { file: "rendition", size: 20 * MiB, partSize: 5 * 1024 * MiB + 1 }],
    ["more than 100 parts", { file: "rendition", size: 5 * MiB * 100 + 1, partSize: 5 * MiB }],
    ["a file too large for 100 parts of 5 GiB", { file: "rendition", size: 500 * 1024 * MiB + 1 }],
    ["an empty file", { file: "audio", size: 0, partSize: 5 * MiB }],
    ["annotations over 1 MiB", { file: "annotations", size: MiB + 1, partSize: 5 * MiB }],
  ])("refuses %s", async (_, body) => {
    const captureId = await createCapture();
    expect((await owner(`/api/captures/${captureId}/revisions/1/uploads`, { body })).status).toBe(400);
  });

  test("keeps one open upload per file, and names it", async () => {
    const captureId = await createCapture();
    const first = await startUpload(captureId, 1, { file: "rendition", size: 100 });
    const again = await owner(`/api/captures/${captureId}/revisions/1/uploads`, { body: { file: "rendition", size: 100, partSize: 5 * MiB } });
    expect(again.status).toBe(409);
    expect(z.object({ uploadId: z.string() }).parse(await again.json()).uploadId).toBe(first.id);
  });

  test("answers 404 for an unknown capture and 503 when R2's S3 settings are missing", async () => {
    const body = { file: "rendition", size: 100, partSize: 5 * MiB };
    expect((await owner("/api/captures/AAAAAAAAAAAAAAAAAAAAAA/revisions/1/uploads", { body })).status).toBe(404);
    const captureId = await createCapture();
    const request: Request<unknown, IncomingRequestCfProperties> = new Request(`https://lucid.test/api/captures/${captureId}/revisions/1/uploads`, {
      method: "POST",
      headers: { authorization: `Bearer ${ownerToken}` },
      body: JSON.stringify(body),
    });
    expect((await worker.fetch(request, { ...env, R2_SECRET_ACCESS_KEY: undefined })).status).toBe(503);
  });

  test("signs at most 10 part targets a call", async () => {
    const captureId = await createCapture();
    const upload = await startUpload(captureId, 1, { file: "rendition", size: 20 * 5 * MiB });
    const md5 = `${"A".repeat(22)}==`;
    const ask = (count: number) =>
      owner(`/api/uploads/${upload.id}/parts`, { body: { parts: Array.from({ length: count }, (_, i) => ({ number: i + 1, md5 })) } });
    expect((await ask(10)).status).toBe(200);
    expect((await ask(11)).status).toBe(400);
  });
});

describe("resuming an upload", () => {
  test("lists the parts R2 holds, across pages, so only the rest is sent", async () => {
    const captureId = await createCapture();
    const bytes = bytesOf(3 * 5 * MiB - 7);
    const upload = await startUpload(captureId, 1, { file: "rendition", size: bytes.byteLength });
    const parts = await partsOf(bytes, upload.partSize);
    expect(upload.partCount).toBe(3);
    await sendParts(upload.id, [parts[0], parts[2]].flatMap((p) => (p ? [p] : [])));
    const stored = await listStored(upload.id);
    expect(stored.map((p) => [p.number, p.size, p.md5])).toEqual([
      [1, 5 * MiB, parts[0]?.md5],
      [3, 5 * MiB - 7, parts[2]?.md5],
    ]);
    await sendParts(upload.id, parts.filter((p) => !stored.some((s) => s.number === p.number)));
    expect((await completeUpload(upload.id, parts)).status).toBe(200);
    const object = await env.MEDIA.get(upload.objectKey);
    expect(await hashOf(await object?.arrayBuffer())).toBe(await hashOf(bytes));
    expect(object?.httpMetadata?.contentType).toBe("video/mp4");
  });

  test("a part whose bytes differ from its checksum is refused by R2 and not stored", async () => {
    const captureId = await createCapture();
    const bytes = bytesOf(100);
    const upload = await startUpload(captureId, 1, { file: "audio", size: bytes.byteLength });
    const parts = await partsOf(bytes, upload.partSize);
    expect(await sendParts(upload.id, parts, { body: (p) => p.bytes.map((b) => b ^ 1) })).toEqual([400]);
    expect(await listStored(upload.id)).toEqual([]);
  });

  test("completion with a wrong checksum or a missing part is refused and the upload stays open", async () => {
    const captureId = await createCapture();
    const bytes = bytesOf(2 * 5 * MiB);
    const upload = await startUpload(captureId, 1, { file: "rendition", size: bytes.byteLength });
    const parts = await partsOf(bytes, upload.partSize);
    await sendParts(upload.id, parts.slice(0, 1));
    const missing = await completeUpload(upload.id, parts);
    expect(missing.status).toBe(409);
    expect(await missing.json()).toMatchObject({ parts: [{ number: 2, problem: "missing" }] });
    await sendParts(upload.id, parts.slice(1));
    const wrong = await completeUpload(upload.id, [parts[0] ?? { number: 1, md5: "" }, { number: 2, md5: parts[0]?.md5 ?? "" }]);
    expect(wrong.status).toBe(409);
    expect(await wrong.json()).toMatchObject({ parts: [{ number: 2, problem: "md5" }] });
    expect((await completeUpload(upload.id, parts.slice(0, 1))).status).toBe(400);
    expect((await completeUpload(upload.id, parts)).status).toBe(200);
    expect((await completeUpload(upload.id, parts)).status).toBe(410);
  });

  test("abort ends the upload in R2 and in D1", async () => {
    const captureId = await createCapture();
    const upload = await startUpload(captureId, 1, { file: "audio", size: 100 });
    expect((await owner(`/api/uploads/${upload.id}/abort`, { body: {} })).status).toBe(200);
    expect(standIn.uploads.size).toBe(0);
    expect((await owner(`/api/uploads/${upload.id}`)).status).toBe(410);
    expect((await owner(`/api/uploads/${upload.id}/parts`, { body: { parts: [{ number: 1, md5: `${"A".repeat(22)}==` }] } })).status).toBe(410);
    await startUpload(captureId, 1, { file: "audio", size: 100 });
  });

  test("an upload older than the bucket's lifecycle age is expired and can be started again", async () => {
    const captureId = await createCapture();
    const upload = await startUpload(captureId, 1, { file: "audio", size: 100 });
    const old = new Date(Date.now() - (UploadLimits.maxAgeDays * 24 + 1) * 3600 * 1000).toISOString();
    await env.DB.prepare("UPDATE uploads SET created_at = ?2 WHERE id = ?1").bind(upload.id, old).run();
    const expired = await owner(`/api/uploads/${upload.id}`);
    expect(expired.status).toBe(410);
    expect(await expired.json()).toMatchObject({ upload: { state: "expired" } });
    await startUpload(captureId, 1, { file: "audio", size: 100 });
  });

  test("an upload R2 no longer holds answers 410", async () => {
    const captureId = await createCapture();
    const upload = await startUpload(captureId, 1, { file: "audio", size: 100 });
    standIn.uploads.clear();
    expect((await owner(`/api/uploads/${upload.id}`)).status).toBe(410);
  });

  test("a completion cut off after R2 joined the parts is recorded when retried", async () => {
    const captureId = await createCapture();
    const bytes = bytesOf(5 * MiB + 10, 7);
    const upload = await startUpload(captureId, 1, { file: "rendition", size: bytes.byteLength });
    const parts = await partsOf(bytes, upload.partSize);
    await sendParts(upload.id, parts);
    // R2 joins the parts, then the request dies before D1 records the file.
    const batch = vi.spyOn(env.DB, "batch").mockRejectedValueOnce(new Error("D1 unavailable"));
    const request = new Request(`https://lucid.test/api/uploads/${upload.id}/complete`, {
      method: "POST",
      headers: { authorization: `Bearer ${ownerToken}`, "content-type": "application/json" },
      body: JSON.stringify({ parts: parts.map(({ number, md5 }) => ({ number, md5 })) }),
    });
    expect(await exports.default.fetch(request).then((r) => r.status, () => 500)).toBe(500);
    batch.mockRestore();
    expect(standIn.uploads.size).toBe(0);

    const retried = await completeUpload(upload.id, parts);
    expect(retried.status, await retried.clone().text()).toBe(200);
    expect(await retried.json()).toMatchObject({ state: "completed" });
    const recorded = await env.DB.prepare("SELECT size FROM revision_files WHERE capture_id = ?1 AND file = 'rendition'").bind(captureId).first();
    expect(recorded).toEqual({ size: bytes.byteLength });
  });

  test("the lifecycle rule aborts uploads at the same age the Worker expires them", () => {
    const rule = lifecycle.rules.find((r) => r.abortMultipartUploadsTransition !== undefined);
    expect(rule?.enabled).toBe(true);
    expect(rule?.conditions).toEqual({});
    expect(rule?.abortMultipartUploadsTransition.condition).toEqual({ type: "Age", maxAge: UploadLimits.maxAgeDays * 24 * 3600 });
  });
});

const completedRevision = z.object({ number: z.number(), files: z.array(z.object({ file: z.string(), objectKey: z.string() })) });

describe("completing a revision", () => {
  test("records its files and shares the rendition through a grant", async () => {
    const captureId = await createCapture();
    const video = bytesOf(5 * MiB + 10, 3);
    await uploadFile(captureId, 1, { file: "rendition", bytes: video });
    await uploadFile(captureId, 1, { file: "audio", bytes: bytesOf(2000, 4) });
    await uploadFile(captureId, 1, { file: "keyframes", bytes: bytesOf(3000, 5) });
    const pending = await startUpload(captureId, 1, { file: "annotations", size: encoder.encode(JSON.stringify(publicMarks)).byteLength });
    expect(await completeRevision(captureId, 1, { status: 409 })).toMatchObject({ files: ["annotations"] });
    const parts = await partsOf(encoder.encode(JSON.stringify(publicMarks)), pending.partSize);
    await sendParts(pending.id, parts);
    expect((await completeUpload(pending.id, parts)).status).toBe(200);

    const revision = completedRevision.parse(await completeRevision(captureId, 1, { status: 201 }));
    expect(revision.files.map((f) => f.file)).toEqual(["annotations", "audio", "keyframes", "rendition"]);
    await completeRevision(captureId, 1, { status: 409 });
    expect((await owner(`/api/captures/${captureId}/revisions/1/uploads`, { body: { file: "audio", size: 10, partSize: 5 * MiB } })).status).toBe(409);

    expect((await owner(`/api/captures/${captureId}/revisions/1/approve`, { body: {} })).status).toBe(200);
    const grant = z.object({ url: z.string() }).parse(await (await owner(`/api/captures/${captureId}/grants`, { body: {} })).json());
    const played = await exports.default.fetch(new Request(`${grant.url}/video.mp4`));
    expect(played.status).toBe(200);
    expect(await hashOf(await played.arrayBuffer())).toBe(await hashOf(video));
  });

  test("needs the rendition", async () => {
    const captureId = await createCapture();
    await uploadFile(captureId, 1, { file: "audio", bytes: bytesOf(10) });
    await completeRevision(captureId, 1, { status: 409 });
  });

  test("refuses annotations holding a private note, and keeps nothing of them", async () => {
    const captureId = await createCapture();
    const [first, ...rest] = publicMarks.marks;
    const privateMarks = { ...publicMarks, marks: [{ ...first, note: "Customer email" }, ...rest] };
    const bytes = encoder.encode(JSON.stringify(privateMarks));
    const upload = await startUpload(captureId, 1, { file: "annotations", size: bytes.byteLength });
    const parts = await partsOf(bytes, upload.partSize);
    await sendParts(upload.id, parts);
    expect((await completeUpload(upload.id, parts)).status).toBe(422);
    expect(await env.MEDIA.head(upload.objectKey)).toBeNull();
    const rows = await env.DB.prepare("SELECT COUNT(*) AS n FROM revision_files").first("n");
    expect(rows).toBe(0);
  });
});
