import { z } from "zod";
import { revisionFile } from "../uploads";
import { type Endpoint, EndpointError, type Part, type UploadedFile, countTokens, deleteFile, generate, uploadFile } from "./gemini";
import { type Outcome, type ResultRef, type RunParams, type StopState, acceptResult, findJob, isCurrent, resultOf } from "./jobs";
import {
  type Images,
  type Operation,
  type Transcript,
  answerSchemas,
  checkImages,
  imagesResult,
  isProblem,
  markLines,
  maxOutputTokens,
  parsed,
  prompts,
  summaryResult,
  transcriptResult,
} from "./results";
import { type Settings, loadSettings, usd } from "./settings";
import { costMicros, reserve, settle, spentToday } from "./spend";

// One operation of a run: it sends the model only what the operation needs - audio.m4a for the
// transcript, keyframes.webp and the marks' public text for the image descriptions, and the text
// results for the summary - and stores the validated answer. The rendition and the rest of the
// revision never leave the Worker.

export type StepOutcome = { kind: "kept" } | { kind: "stale" } | { kind: "stop"; state: StopState; reason: string };

// Thrown so the Workflow retries the step; after the last retry the job reads offline.
export const offlinePrefix = "offline: ";

const fileRow = z.object({ file: revisionFile, object_key: z.string(), content_type: z.string(), size: z.number().int() });

type RevisionFileRow = z.infer<typeof fileRow>;

type Media = { file: RevisionFileRow; displayName: string };

type Call<T> = { settings: Settings; operation: Operation; media: Media[]; prompt: string; check: (answer: string) => T | { problem: string } };

// One operation of one run, as the Workflow names its step.
export type Step = RunParams & { operation: Operation };

const shownUsdDigits = 4;

function dollars(micros: number): string {
  return `$${usd(micros).toFixed(shownUsdDigits)}`;
}

async function filesOf(env: Cloudflare.Env, { captureId, revision }: RunParams): Promise<Map<string, RevisionFileRow>> {
  const rows = await env.DB.prepare("SELECT file, object_key, content_type, size FROM revision_files WHERE capture_id = ?1 AND revision = ?2")
    .bind(captureId, revision)
    .all();
  return new Map(z.array(fileRow).parse(rows.results).map((row) => [row.file, row]));
}

async function annotationsText(env: Cloudflare.Env, file: RevisionFileRow | undefined): Promise<string | undefined> {
  if (file === undefined) return undefined;
  const object = await env.MEDIA.get(file.object_key);
  return object === null ? undefined : object.text();
}

function stop(state: StopState, reason: string): StepOutcome {
  return { kind: "stop", state, reason };
}

async function keep(env: Cloudflare.Env, params: RunParams, outcome: Outcome): Promise<StepOutcome> {
  return (await acceptResult(env, params, outcome)) === "refused" ? { kind: "stale" } : { kind: "kept" };
}

async function upload(env: Cloudflare.Env, endpoint: Endpoint, { file, displayName }: Media): Promise<UploadedFile | undefined> {
  const object = await env.MEDIA.get(file.object_key);
  if (object === null) return undefined;
  return uploadFile(endpoint, { body: object.body, size: object.size, mimeType: file.content_type, displayName });
}

// Uploads the media, reserves the call's most possible cost, calls the model, settles the cost to
// what it used, checks the answer and stores it. Uploaded files are deleted whatever happens.
async function callModel<T>(env: Cloudflare.Env, params: RunParams, call: Call<T>): Promise<StepOutcome> {
  const { endpoint, prices, capMicros } = call.settings;
  const uploaded: UploadedFile[] = [];
  try {
    for (const media of call.media) {
      const file = await upload(env, endpoint, media);
      if (file === undefined) return stop("failed", `${media.displayName} is missing from R2`);
      uploaded.push(file);
    }
    const parts: Part[] = [...uploaded.map((f) => ({ file_data: { mime_type: f.mimeType, file_uri: f.uri } })), { text: call.prompt }];
    const inputTokens = await countTokens(endpoint, parts);
    const most = costMicros(prices, { inputTokens, outputTokens: maxOutputTokens[call.operation] });
    const reservation = await reserve(env.DB, { micros: most, capMicros });
    if (reservation === undefined) {
      const spent = await spentToday(env.DB);
      return stop("over_cap", `The ${call.operation} call could cost up to ${dollars(most)}, and today's spend of ${dollars(spent.micros)} would pass the ${dollars(capMicros)} daily cap`);
    }
    // The job may have been superseded or deleted while the media uploaded.
    if (!(await isCurrent(env, params))) {
      await settle(env.DB, { reservation, actualMicros: 0 });
      return { kind: "stale" };
    }
    let generated;
    try {
      generated = await generate(endpoint, { parts, schema: answerSchemas[call.operation], maxOutputTokens: maxOutputTokens[call.operation] });
    } catch (error) {
      await settle(env.DB, { reservation, actualMicros: 0 });
      throw error;
    }
    const cost = costMicros(prices, generated.usage);
    await settle(env.DB, { reservation, actualMicros: cost });
    const result = call.check(generated.text);
    if (isProblem(result)) return stop("failed", result.problem);
    return keep(env, params, { operation: call.operation, result, model: endpoint.model, costMicros: cost });
  } finally {
    await Promise.all(uploaded.map((file) => deleteFile(endpoint, file.name)));
  }
}

// The stored result's JSON, for the caller's schema to read.
async function storedResult(env: Cloudflare.Env, ref: ResultRef): Promise<unknown> {
  const kept = await resultOf(env, ref);
  return kept === undefined ? undefined : JSON.parse(kept.result);
}

async function run(env: Cloudflare.Env, step: Step): Promise<StepOutcome> {
  const { operation, ...params } = step;
  if ((await resultOf(env, step)) !== undefined) return { kind: "kept" };
  if (!(await isCurrent(env, params))) return { kind: "stale" };
  const settings = await loadSettings(env);
  if (settings === undefined) return stop("unconfigured", "Processing is not set up, or its sealed key no longer opens");
  const files = await filesOf(env, params);
  const marks = markLines(await annotationsText(env, files.get("annotations")));
  const none = { operation, model: settings.endpoint.model, costMicros: 0 };
  switch (operation) {
    case "transcript": {
      const audio = files.get("audio");
      if (audio === undefined) return keep(env, params, { ...none, result: { language: "und", segments: [] } satisfies Transcript });
      return callModel(env, params, {
        settings,
        operation,
        media: [{ file: audio, displayName: "audio.m4a" }],
        prompt: prompts.transcript,
        check: (answer) => parsed(transcriptResult, answer),
      });
    }
    case "images": {
      const keyframes = files.get("keyframes");
      if (keyframes === undefined) return keep(env, params, { ...none, result: { frames: [] } satisfies Images });
      const sheet = (await findJob(env, params))?.keyframes;
      return callModel(env, params, {
        settings,
        operation,
        media: [{ file: keyframes, displayName: "keyframes.webp" }],
        prompt: prompts.images(sheet, marks),
        check: (answer) => checkImages(answer, sheet),
      });
    }
    case "summary": {
      const transcript = transcriptResult.parse(await storedResult(env, { ...params, operation: "transcript" }));
      const images = imagesResult.parse(await storedResult(env, { ...params, operation: "images" }));
      return callModel(env, params, {
        settings,
        operation,
        media: [],
        prompt: prompts.summary({ transcript, images, marks }),
        check: (answer) => parsed(summaryResult, answer),
      });
    }
  }
}

// An endpoint that is offline throws, so the Workflow retries; one that refused stops the job failed.
export async function runOperation(env: Cloudflare.Env, step: Step): Promise<StepOutcome> {
  try {
    return await run(env, step);
  } catch (error) {
    if (!(error instanceof EndpointError)) throw error;
    if (error.kind === "refused") return stop("failed", error.message);
    throw new Error(`${offlinePrefix}${error.message}`, { cause: error });
  }
}
