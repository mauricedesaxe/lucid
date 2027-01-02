import { env } from "cloudflare:workers";
import * as fc from "fast-check";
import { describe, expect, test, vi } from "vitest";
import { z } from "zod";
import {
  MiB,
  type Part,
  completeUpload,
  createCapture,
  listStored,
  owner,
  partsOf,
  resetStorage,
  sendParts,
  startUpload,
  useS3StandIn,
} from "./fixtures";
import { sha256Base64 } from "./s3-stand-in";

// Rule (brief, spec section 4.1 "direct resumable multipart uploads"): however an upload of a
// capture's file is interrupted and resumed, the completed object reads back byte for byte what
// the Mac wrote.
//
// Property test, fixed seed. Each case is shaped like a real 4K60 export: a duration of 3 s to
// 30 min at 30 to 150 Mbit/s, uploaded in parts of 8 to 128 MiB, interrupted at a point anywhere in
// the file. The byte-level run keeps that export's last-part fraction and interruption point but
// uses R2's smallest part (5 MiB) and at most three parts, so a case fits in the test runtime's
// memory; the full-size run checks the same export's real part plan through the Worker without
// bytes. A bounded check does not apply: sizes and interruption points are too many to run every one.

const seed = 20270102;
// 200 plans of up to hundreds of presigned parts each: about 10 s here, over 30 s on a CI runner.
const realPlanTimeoutMs = 120_000;

const realPartSizes = [8, 16, 32, 64, 128].map((n) => n * MiB);

const minPart = 5 * MiB;

const maxScaledParts = 3;

// What interrupts the upload: the connection drops in the middle of the part holding `cutAt`
// (R2 gets a short body and keeps nothing of that part), the Mac quits after storing every part but
// before completing, or the Mac quits and on resume sends again parts R2 already holds.
const interruption = fc.constantFrom("connection-cut", "quit-before-complete", "resend-stored");

const export4k60 = fc.record({
  seconds: fc.integer({ min: 3, max: 1800 }),
  megabitsPerSecond: fc.integer({ min: 30, max: 150 }),
  partSize: fc.constantFrom(...realPartSizes),
  cutAt: fc.double({ min: 0, max: 1, noNaN: true }),
  interruption,
  interruptions: fc.integer({ min: 1, max: 2 }),
  fill: fc.integer({ min: 1, max: 0xffffffff }),
});

type Export = typeof export4k60 extends fc.Arbitrary<infer T> ? T : never;

function realSize(shape: Export): number {
  return Math.round((shape.seconds * shape.megabitsPerSecond * 1_000_000) / 8);
}

// The export's shape at R2's smallest part: the same last-part fraction, at most three parts.
function scaledSize(shape: Export): number {
  const size = realSize(shape);
  const count = Math.ceil(size / shape.partSize);
  const remainder = size % shape.partSize;
  const last = remainder === 0 ? minPart : Math.max(1, Math.round((remainder / shape.partSize) * minPart));
  return (Math.min(count, maxScaledParts) - 1) * minPart + last;
}

// Pseudo-random bytes from the case's own seed (xorshift32).
function fileBytes(length: number, fill: number): Uint8Array {
  const bytes = new Uint8Array(length);
  let x = fill;
  for (let i = 0; i < length; i++) {
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    bytes[i] = x & 0xff;
  }
  return bytes;
}

// Sends parts as far as the interruption lets it; what R2 holds afterwards is whatever arrived whole.
type Interruption = { parts: Part[]; shape: Export; size: number };

// Where the connection is cut: the byte offset and the part holding it.
type Cut = { cut: number; cutPart: number };

function cutOf(shape: Export, size: number): Cut {
  const cut = Math.min(Math.floor(shape.cutAt * size), size - 1);
  return { cut, cutPart: Math.floor(cut / minPart) + 1 };
}

// The parts an interruption leaves unsent, worked out from its shape alone: a cut connection loses
// the cut part and all after it, a quit before completing loses none, and a resend of stored parts
// still lacks every part after the cut part.
function leftUnsent({ parts, shape, size }: Interruption): number[] {
  const { cutPart } = cutOf(shape, size);
  if (shape.interruption === "quit-before-complete") return [];
  const firstUnsent = shape.interruption === "connection-cut" ? cutPart : cutPart + 1;
  return parts.filter((p) => p.number >= firstUnsent).map((p) => p.number);
}

async function interrupted(uploadId: string, { parts, shape, size }: Interruption): Promise<void> {
  const { cut, cutPart } = cutOf(shape, size);
  if (shape.interruption === "connection-cut") {
    await sendParts(uploadId, parts.filter((p) => p.number < cutPart));
    const part = parts.find((p) => p.number === cutPart);
    if (part !== undefined) {
      const arrived = cut - (cutPart - 1) * minPart;
      const statuses = await sendParts(uploadId, [part], { body: (p) => p.bytes.subarray(0, arrived) });
      expect(statuses).toEqual([400]);
    }
  } else {
    await sendParts(uploadId, parts.filter((p) => shape.interruption === "quit-before-complete" || p.number <= cutPart));
  }
}

describe("a resumed upload reads back what was written", () => {
  test("byte for byte, for 4K60-shaped exports and interruption points", async () => {
    await fc.assert(
      fc.asyncProperty(export4k60, async (shape) => {
        vi.restoreAllMocks();
        const standIn = useS3StandIn(2);
        await resetStorage();
        const bytes = fileBytes(scaledSize(shape), shape.fill);
        const captureId = await createCapture();
        const upload = await startUpload(captureId, 1, { file: "rendition", size: bytes.byteLength, partSize: minPart });
        const parts = await partsOf(bytes, minPart);
        for (let i = 0; i < shape.interruptions; i++) await interrupted(upload.id, { parts, shape, size: bytes.byteLength });

        // A resuming Mac knows only the upload's id: it asks R2 which parts it holds and sends the rest.
        const stored = await listStored(upload.id);
        const held = new Map(stored.map((p) => [p.number, p.md5]));
        const missing = parts.filter((p) => held.get(p.number) !== p.md5);
        expect(missing.map((p) => p.number)).toEqual(leftUnsent({ parts, shape, size: bytes.byteLength }));
        const putsBefore = standIn.puts.length;
        await sendParts(upload.id, missing);
        expect(standIn.puts.slice(putsBefore).map((p) => p.number)).toEqual(missing.map((p) => p.number));
        const completed = await completeUpload(upload.id, parts);
        expect(completed.status, await completed.clone().text()).toBe(200);

        const object = await env.MEDIA.get(upload.objectKey);
        const readBack = new Uint8Array((await object?.arrayBuffer()) ?? new ArrayBuffer(0));
        expect(readBack.byteLength).toBe(bytes.byteLength);
        expect(await sha256Base64(readBack)).toBe(await sha256Base64(bytes));
        expect(readBack.findIndex((b, i) => b !== bytes[i])).toBe(-1);
      }),
      { seed, numRuns: 12 },
    );
  });

  // The Worker's part plan for the real export: every byte of the file in exactly one part, every
  // part but the last partSize long, as R2 needs to complete it.
  test("with the real export's part plan, every byte in exactly one part", async () => {
    vi.restoreAllMocks();
    useS3StandIn();
    await resetStorage();
    const captureId = await createCapture();
    const target = z.object({ parts: z.array(z.object({ number: z.number(), size: z.number() })) });
    let revision = 0;
    await fc.assert(
      fc.asyncProperty(export4k60, async (shape) => {
        const size = realSize(shape);
        revision += 1;
        const upload = await startUpload(captureId, revision, { file: "rendition", size, partSize: shape.partSize });
        const count = Math.ceil(size / shape.partSize);
        expect(upload.partCount).toBe(count);
        const md5 = `${"A".repeat(22)}==`;
        const sizes: number[] = [];
        for (let first = 1; first <= count; first += 100) {
          const numbers = Array.from({ length: Math.min(100, count - first + 1) }, (_, i) => first + i);
          const response = await owner(`/api/uploads/${upload.id}/parts`, { body: { parts: numbers.map((number) => ({ number, md5 })) } });
          sizes.push(...target.parse(await response.json()).parts.map((p) => p.size));
        }
        expect(sizes.reduce((a, b) => a + b, 0)).toBe(size);
        expect(sizes.slice(0, -1).every((s) => s === shape.partSize)).toBe(true);
        expect(sizes.at(-1)).toBeGreaterThan(0);
        expect(sizes.at(-1)).toBeLessThanOrEqual(shape.partSize);
      }),
      { seed, numRuns: 200 },
    );
  }, realPlanTimeoutMs);
});
