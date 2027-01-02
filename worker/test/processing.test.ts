import { introspectWorkflow } from "cloudflare:test";
import { env } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, test } from "vitest";
import { z } from "zod";
import { completeRevision, createCapture, owner, resetStorage, uploadFile } from "./fixtures";
import { type GeminiStandIn, describedFrames, spokenTranscript, summarised, useStandIns } from "./gemini-stand-in";

// Route A against the Worker's real D1, R2 and Workflow bindings, with the model endpoint and R2's
// S3 endpoint answered by stand-ins. The live run calls the real Gemini API.

const apiKey = "test-model-api-key-kept-sealed";

const flashLite = { inputUsdPerMTok: 0.3, outputUsdPerMTok: 2.5 };

const encoder = new TextEncoder();

// Distinct bytes per file, so a test can tell which file reached the endpoint.
const media = {
  rendition: encoder.encode("RENDITION-BYTES-never-sent-to-the-model"),
  audio: encoder.encode("AUDIO-M4A-BYTES"),
  keyframes: encoder.encode("KEYFRAMES-WEBP-BYTES"),
};

const annotations = {
  marks: [
    {
      box: { height: 0.07, width: 0.12, x: 0.045, y: 0.295 },
      color: { alpha: 1, blue: 0.188, green: 0.231, red: 1 },
      end: 20,
      id: "0B6E2A4C-0000-4000-8000-000000000004",
      kind: "text",
      lineWidth: 0.006,
      start: 16,
      text: "Export CSV is still grey",
    },
    {
      box: { height: 0.06, width: 0.3, x: 0.11, y: 0.23 },
      color: { alpha: 1, blue: 0.118, green: 0.11, red: 0.11 },
      id: "0B6E2A4C-0000-4000-8000-000000000005",
      kind: "mask",
      lineWidth: 0.006,
      mask: "solid",
      start: 0,
    },
  ],
  schema: "lucid.annotations",
  version: 1,
  video: { height: 720, name: "recording.mp4", width: 1280 },
};

const sheet = { columns: 2, tileWidth: 320, tileHeight: 180, times: [4.5, 17.2] };

const processing = z.object({
  state: z.string(),
  reason: z.string().nullable(),
  results: z.record(z.string(), z.unknown()),
});

let gemini: GeminiStandIn;

beforeEach(async () => {
  gemini = useStandIns().gemini;
  await resetStorage();
});

let introspector: Awaited<ReturnType<typeof introspectWorkflow>> | undefined;

afterEach(async () => {
  await introspector?.dispose();
  introspector = undefined;
});

const setupPath = "/api/processing/setup";

const setup = { model: "gemini-3.5-flash-lite", apiKey, prices: flashLite };

// A capture whose revision 1 holds every file, completed with the keyframe sheet's layout.
async function uploadedCapture(revision = 1, captureId?: string): Promise<string> {
  const id = captureId ?? (await createCapture());
  await uploadFile(id, revision, { file: "rendition", bytes: media.rendition });
  await uploadFile(id, revision, { file: "audio", bytes: media.audio });
  await uploadFile(id, revision, { file: "keyframes", bytes: media.keyframes });
  await uploadFile(id, revision, { file: "annotations", bytes: encoder.encode(JSON.stringify(annotations)) });
  return id;
}

async function complete(captureId: string, revision = 1): Promise<unknown> {
  const response = await owner(`/api/captures/${captureId}/revisions/${revision}/complete`, { body: { keyframes: sheet } });
  expect(response.status, await response.clone().text()).toBe(201);
  return response.json();
}

// Waits for every run started since the introspector was made to end, then reads the job.
async function settled(captureId: string, revision = 1) {
  for (const instance of (await introspector?.get()) ?? []) {
    await instance.waitForStatus("complete").catch(() => undefined);
  }
  const response = await owner(`/api/captures/${captureId}/revisions/${revision}/processing`);
  expect(response.status).toBe(200);
  return processing.parse(await response.json());
}

async function watchRuns(): Promise<void> {
  introspector = await introspectWorkflow(env.PROCESSING);
  await introspector.modifyAll(async (m) => {
    await m.disableRetryDelays();
  });
}

describe("setting up the processing model", () => {
  test("keeps a model that passes both test calls, with a $1.00 daily cap by default", async () => {
    const response = await owner(setupPath, { body: setup });
    expect(response.status, await response.clone().text()).toBe(200);
    expect(await response.json()).toMatchObject({ model: "gemini-3.5-flash-lite", dailyCapUsd: 1, checks: [{ capability: "speech", passed: true }, { capability: "image", passed: true }] });
    const kinds = gemini.generateCalls().map((c) => gemini.kindOf(c.parts));
    expect(kinds.sort()).toEqual(["image-check", "speech-check"]);
    expect(gemini.calls.every((c) => c.apiKey === apiKey)).toBe(true);
    const shown = await (await owner("/api/processing")).json();
    expect(shown).toMatchObject({ configured: true, model: "gemini-3.5-flash-lite", dailyCapUsd: 1, endpoint: "https://generativelanguage.googleapis.com" });
    expect(JSON.stringify(shown)).not.toContain(apiKey);
    const row = await env.DB.prepare("SELECT * FROM processing_settings").first();
    expect(JSON.stringify(row)).not.toContain(apiKey);
  });

  test("refuses a model that cannot transcribe speech, as decision 11 requires, and keeps the one set up before", async () => {
    expect((await owner(setupPath, { body: setup })).status).toBe(200);
    gemini.answer = (kind) =>
      kind === "speech-check" ? { status: 400, body: { error: { message: "Audio input modality is not enabled for this model" } } } : { text: JSON.stringify({ answer: "ORCHID 58 next to an orange circle" }) };
    const refused = await owner(setupPath, { body: { ...setup, model: "gemma-3-27b-it" } });
    expect(refused.status).toBe(422);
    expect(await refused.json()).toMatchObject({ checks: [{ capability: "speech", passed: false }, { capability: "image", passed: true }] });
    expect(await (await owner("/api/processing")).json()).toMatchObject({ model: "gemini-3.5-flash-lite" });
  });

  test("answers the endpoint's own refusal when it refuses both test calls, as for a wrong key", async () => {
    gemini.answer = () => ({ status: 400, body: { error: { message: "API key not valid. Please pass a valid API key." } } });
    const refused = await owner(setupPath, { body: setup });
    expect(refused.status).toBe(422);
    const body = z.object({ error: z.string(), checks: z.unknown().optional() }).parse(await refused.json());
    expect(body.error).toContain("API key not valid");
    expect(body.checks).toBeUndefined();
    expect(await (await owner("/api/processing")).json()).toMatchObject({ configured: false });
  });

  test("refuses a model whose answers show it did not hear or see the test media", async () => {
    gemini.answer = (kind) => ({ text: JSON.stringify({ answer: kind === "speech-check" ? "I cannot listen to audio." : "A picture of a dog." }) });
    const refused = await owner(setupPath, { body: setup });
    expect(refused.status).toBe(422);
    expect(await refused.json()).toMatchObject({ checks: [{ capability: "speech", passed: false }, { capability: "image", passed: false }] });
    expect(await (await owner("/api/processing")).json()).toMatchObject({ configured: false });
  });
});

describe("processing a completed revision", () => {
  test("sends only the audio, the keyframes and the marks' public text, and keeps a validated, time-coded result", async () => {
    expect((await owner(setupPath, { body: setup })).status).toBe(200);
    gemini.calls.length = 0;
    await watchRuns();
    const captureId = await uploadedCapture();
    expect(await complete(captureId)).toMatchObject({ processing: { state: "queued" } });
    const job = await settled(captureId);
    expect(job.state, job.reason ?? "").toBe("done");
    expect(job.results).toMatchObject({
      transcript: { ...spokenTranscript, model: "gemini-3.5-flash-lite" },
      images: { frames: describedFrames.frames.map((f, i) => ({ ...f, time: sheet.times[i] })) },
      summary: summarised,
    });
    // Exactly two files left the Worker: the audio and the keyframes, each deleted after its call.
    const sent = [...gemini.files.values()].map((f) => ({ name: f.displayName, mime: f.mimeType, bytes: new TextDecoder().decode(f.bytes), deleted: f.deleted }));
    expect(sent).toEqual([
      { name: "audio.m4a", mime: "audio/mp4", bytes: "AUDIO-M4A-BYTES", deleted: true },
      { name: "keyframes.webp", mime: "image/webp", bytes: "KEYFRAMES-WEBP-BYTES", deleted: true },
    ]);
    const everything = gemini.bodies.map((b) => new TextDecoder().decode(b)).join("\n");
    expect(everything).not.toContain("RENDITION-BYTES");
    expect(everything).not.toContain(`captures/${captureId}`);
    const prompts = gemini.generateCalls().flatMap((c) => c.parts.flatMap((p) => (p.text === undefined ? [] : [p.text])));
    expect(prompts.filter((p) => p.includes("[00:16-00:20] text: Export CSV is still grey"))).toHaveLength(2);
    expect(prompts.some((p) => p.includes("mask"))).toBe(false);
    expect(prompts.some((p) => p.includes("[00:17] It's still grey."))).toBe(true);
  });

  test("a revision completed before processing is set up reads unconfigured and starts once asked", async () => {
    const captureId = await uploadedCapture();
    expect(await complete(captureId)).toMatchObject({ processing: { state: "unconfigured" } });
    expect((await owner(`/api/captures/${captureId}/revisions/1/process`, { body: {} })).status).toBe(409);
    expect((await owner(setupPath, { body: setup })).status).toBe(200);
    await watchRuns();
    expect((await owner(`/api/captures/${captureId}/revisions/1/process`, { body: {} })).status).toBe(201);
    expect((await settled(captureId)).state).toBe("done");
  });

  test("stops before any call past the daily cap and reads over_cap; with a higher cap it finishes", async () => {
    expect((await owner(setupPath, { body: { ...setup, dailyCapUsd: 0.0001 } })).status).toBe(200);
    gemini.calls.length = 0;
    await watchRuns();
    const captureId = await uploadedCapture();
    await complete(captureId);
    const job = await settled(captureId);
    expect(job.state).toBe("over_cap");
    expect(job.reason).toContain("$0.0001 daily cap");
    expect(gemini.generateCalls()).toHaveLength(0);
    expect((await owner("/api/processing/cap", { body: { dailyCapUsd: 1 } })).status).toBe(200);
    expect((await owner(`/api/captures/${captureId}/revisions/1/process`, { body: {} })).status).toBe(201);
    expect((await settled(captureId)).state).toBe("done");
    const spent = z.object({ today: z.object({ spentUsd: z.number() }) }).parse(await (await owner("/api/processing")).json());
    expect(spent.today.spentUsd).toBeGreaterThan(0);
    expect(spent.today.spentUsd).toBeLessThan(1);
  });

  test("an endpoint that stays unreachable reads offline; one that answers an invalid result reads failed", async () => {
    expect((await owner(setupPath, { body: setup })).status).toBe(200);
    await watchRuns();
    gemini.answer = () => ({ status: 503, body: { error: { message: "The model is overloaded" } } });
    const offline = await uploadedCapture();
    await complete(offline);
    const unreachable = await settled(offline);
    expect([unreachable.state, unreachable.reason]).toEqual(["offline", expect.stringContaining("503")]);

    gemini.answer = (kind) => (kind === "transcript" ? { text: JSON.stringify({ language: "en", segments: [{ start: 9, end: 2, text: "backwards" }] }) } : { text: "{}" });
    const invalid = await uploadedCapture(1, await createCapture("Invalid"));
    await complete(invalid);
    const failed = await settled(invalid);
    expect([failed.state, failed.reason]).toEqual(["failed", expect.stringContaining("ends before it starts")]);
    expect(failed.results).toEqual({});
  });

  test("a newer revision supersedes an unfinished job, and deleting a revision deletes its results", async () => {
    expect((await owner(setupPath, { body: { ...setup, dailyCapUsd: 0.0001 } })).status).toBe(200);
    await watchRuns();
    const captureId = await uploadedCapture(1);
    await complete(captureId, 1);
    expect((await settled(captureId, 1)).state).toBe("over_cap");
    await uploadedCapture(2, captureId);
    expect((await owner("/api/processing/cap", { body: { dailyCapUsd: 1 } })).status).toBe(200);
    await complete(captureId, 2);
    expect((await settled(captureId, 1)).state).toBe("superseded");
    expect((await owner(`/api/captures/${captureId}/revisions/1/process`, { body: {} })).status).toBe(409);
    const newer = await settled(captureId, 2);
    expect(newer.state).toBe("done");

    expect((await owner(`/api/captures/${captureId}/revisions/2/approve`, { body: {} })).status).toBe(200);
    expect((await owner(`/api/captures/${captureId}/revisions/2/delete`, { body: {} })).status).toBe(409);
    expect((await owner(`/api/captures/${captureId}/revisions/1/approve`, { body: {} })).status).toBe(200);
    expect((await owner(`/api/captures/${captureId}/revisions/2/delete`, { body: {} })).status).toBe(200);
    expect((await owner(`/api/captures/${captureId}/revisions/2/processing`)).status).toBe(404);
    const left = await env.DB.prepare("SELECT COUNT(*) AS n FROM processing_results WHERE capture_id = ?1 AND revision = 2").bind(captureId).first();
    expect(left).toEqual({ n: 0 });
    expect((await env.MEDIA.list({ prefix: `captures/${captureId}/r2/` })).objects).toHaveLength(0);
    expect((await env.MEDIA.list({ prefix: `captures/${captureId}/r1/` })).objects).toHaveLength(4);

    // With the newer revision gone, the superseded revision guests see can be processed again.
    expect((await owner(`/api/captures/${captureId}/revisions/1/process`, { body: {} })).status).toBe(201);
    expect((await settled(captureId, 1)).state).toBe("done");
  });

  test("completing a revision checks the keyframe layout it is given", async () => {
    const captureId = await uploadedCapture();
    const bad = await owner(`/api/captures/${captureId}/revisions/1/complete`, { body: { keyframes: { ...sheet, times: [5, 2] } } });
    expect(bad.status).toBe(400);
    await completeRevision(captureId, 1, { status: 201 });
  });
});
