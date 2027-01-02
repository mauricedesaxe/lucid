import { z } from "zod";
import { type OwnerRequest, type Route, findCapture, notFoundBody, notFoundInit, readBody, revisionNumber } from "../api";
import { Status, apiInit } from "../http";
import { checkModel } from "./check";
import { EndpointError } from "./gemini";
import { type Job, type ProcessingRoute, type RevisionRef, type RunParams, deleteJobStatements, failStart, findJob, openJob, restartJob, resultsOf } from "./jobs";
import { type KeyframeSheet, resultSchemas } from "./results";
import { canSeal, defaultEndpoint, loadSettings, modelId, saveSettings, setCap, storedSettings, usd } from "./settings";
import { costMicros, defaultDailyCapMicros, microsPerUsd, record, spentToday } from "./spend";

// The owner API for Route A: set up the processing model (decision 11's test calls), set the daily
// cap, read a revision's processing state and results, start a stopped job again, and delete a
// revision with its results.

const setupPath = /^\/api\/processing\/setup$/;

const settingsPath = /^\/api\/processing$/;

const capPath = /^\/api\/processing\/cap$/;

const processingPath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/processing$/;

const processPath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/process$/;

const deletePath = /^\/api\/captures\/([^/]+)\/revisions\/([^/]+)\/delete$/;

const maxUsd = 1000;

const httpsOnly = /^https$/;

const usdAmount = z.number().min(0).max(maxUsd);

const setupBody = z.strictObject({
  endpoint: z.url({ protocol: httpsOnly }).default(defaultEndpoint),
  model: modelId,
  apiKey: z.string().min(1).max(1024),
  prices: z.strictObject({ inputUsdPerMTok: usdAmount, outputUsdPerMTok: usdAmount }),
  dailyCapUsd: usdAmount.default(defaultDailyCapMicros / microsPerUsd),
});

const capBody = z.strictObject({ dailyCapUsd: usdAmount });

function micros(amount: number): number {
  return Math.round(amount * microsPerUsd);
}

async function setup({ request, env }: OwnerRequest): Promise<Response> {
  if (!(await canSeal(env))) return Response.json({ error: "Processing is not set up on this Worker: PROCESSING_SEAL_KEY is missing" }, apiInit(Status.unavailable));
  const body = await readBody(request, setupBody);
  if (body instanceof Response) return body;
  const endpoint = { base: body.endpoint, model: body.model, apiKey: body.apiKey };
  let result;
  try {
    result = await checkModel(endpoint);
  } catch (error) {
    // A refusal of both calls is about the key or model given here; an offline endpoint is not.
    if (error instanceof EndpointError) return Response.json({ error: error.message }, apiInit(error.kind === "refused" ? Status.unprocessable : Status.badGateway));
    throw error;
  }
  const spent = result.usage.reduce((sum, usage) => sum + costMicros(body.prices, usage), 0);
  await record(env.DB, spent);
  const checks = result.checks.map(({ capability, passed, answer }) => ({ capability, passed, answer }));
  const failed = checks.filter((check) => !check.passed).map((check) => check.capability);
  if (failed.length > 0) {
    const error = `The model cannot do ${failed.join(" or ")}: Lucid needs a model that both transcribes speech and describes pictures (decision 11)`;
    return Response.json({ error, checks }, apiInit(Status.unprocessable));
  }
  const checkedAt = new Date().toISOString();
  await saveSettings(env, { endpoint, prices: body.prices, capMicros: micros(body.dailyCapUsd), checkedAt });
  return Response.json({ endpoint: body.endpoint, model: body.model, prices: body.prices, dailyCapUsd: body.dailyCapUsd, checkedAt, checks }, apiInit());
}

async function show({ env }: OwnerRequest): Promise<Response> {
  const settings = await storedSettings(env);
  const spent = await spentToday(env.DB);
  const spend = { day: spent.day, spentUsd: usd(spent.micros) };
  if (settings === undefined) return Response.json({ configured: false, today: spend }, apiInit());
  const { endpoint, prices, capMicros, checkedAt } = settings;
  return Response.json({ configured: true, endpoint: endpoint.base, model: endpoint.model, prices, dailyCapUsd: usd(capMicros), checkedAt, today: spend }, apiInit());
}

async function cap({ request, env }: OwnerRequest): Promise<Response> {
  const body = await readBody(request, capBody);
  if (body instanceof Response) return body;
  if (!(await setCap(env, micros(body.dailyCapUsd)))) return Response.json({ error: "Set up processing first" }, apiInit(Status.conflict));
  return Response.json({ dailyCapUsd: body.dailyCapUsd }, apiInit());
}

// Creates the run's Workflow instance; one that cannot be created leaves the job failed.
export async function startRun(env: Cloudflare.Env, params: RunParams): Promise<void> {
  try {
    await env.PROCESSING.create({ id: params.runId, params });
  } catch (error) {
    await failStart(env, { ...params, reason: `The Workflow could not start: ${String(error)}` });
  }
}

type Completed = { keyframes?: KeyframeSheet; route: ProcessingRoute };

// Completion starts a configured Route A Workflow or leaves a Route B job for a host to claim.
export async function processCompleted(env: Cloudflare.Env, ref: RevisionRef, { keyframes, route }: Completed): Promise<Job> {
  const configured = route === "a" && (await loadSettings(env)) !== undefined;
  const job = await openJob(env, ref, { keyframes, configured, route });
  if (job.state === "queued") await startRun(env, { ...ref, runId: job.runId });
  return (await findJob(env, ref)) ?? job;
}

function shownJob(job: Job) {
  return { route: job.route, state: job.state, reason: job.reason, updatedAt: job.updatedAt };
}

type RevisionPath = { captureId: string; rawRevision: string };

async function revisionRef(env: Cloudflare.Env, { captureId, rawRevision }: RevisionPath): Promise<RevisionRef | undefined> {
  const capture = await findCapture(env, captureId);
  const revision = revisionNumber.safeParse(rawRevision);
  if (!capture || !revision.success) return undefined;
  const completed = await env.DB.prepare("SELECT 1 FROM revisions WHERE capture_id = ?1 AND number = ?2").bind(captureId, revision.data).first();
  return completed === null ? undefined : { captureId, revision: revision.data };
}

async function showProcessing({ env, params: [captureId = "", rawRevision = ""] }: OwnerRequest): Promise<Response> {
  const ref = await revisionRef(env, { captureId, rawRevision });
  const job = ref === undefined ? undefined : await findJob(env, ref);
  if (ref === undefined || job === undefined) return Response.json(notFoundBody, notFoundInit);
  const results = Object.fromEntries(
    (await resultsOf(env, ref)).map((r) => [r.operation, { ...resultSchemas[r.operation].parse(JSON.parse(r.result)), model: r.model, costUsd: usd(r.cost_micros), createdAt: r.created_at }]),
  );
  return Response.json({ captureId, revision: ref.revision, ...shownJob(job), results }, apiInit());
}

async function restart({ env, params: [captureId = "", rawRevision = ""] }: OwnerRequest): Promise<Response> {
  const ref = await revisionRef(env, { captureId, rawRevision });
  if (ref === undefined) return Response.json(notFoundBody, notFoundInit);
  if ((await findJob(env, ref))?.route !== "b" && (await loadSettings(env)) === undefined) return Response.json({ error: "Set up processing first" }, apiInit(Status.conflict));
  const runId = await restartJob(env, ref);
  const job = await findJob(env, ref);
  if (runId === undefined || job === undefined) {
    return Response.json({ error: `Only a stopped job, or one superseded by a revision since deleted, starts again; this one is ${job?.state ?? "missing"}` }, apiInit(Status.conflict));
  }
  if (job.route === "a") await startRun(env, { ...ref, runId });
  const started = (await findJob(env, ref)) ?? job;
  return Response.json({ captureId, revision: ref.revision, ...shownJob(started) }, apiInit(Status.created));
}

const objectKeyRow = z.object({ object_key: z.string() });

// Deletes a completed revision that guests are not shown: its files in R2, its rows, and its
// processing results, leaving the job a tombstone that refuses any result still on its way.
async function deleteRevision({ env, params: [captureId = "", rawRevision = ""] }: OwnerRequest): Promise<Response> {
  const ref = await revisionRef(env, { captureId, rawRevision });
  const capture = await findCapture(env, captureId);
  if (ref === undefined || capture === undefined) return Response.json(notFoundBody, notFoundInit);
  if (capture.approved_revision === ref.revision) {
    return Response.json({ error: "Guests see this revision; approve another before deleting it" }, apiInit(Status.conflict));
  }
  const rows = await env.DB.prepare("SELECT object_key FROM revision_files WHERE capture_id = ?1 AND revision = ?2").bind(captureId, ref.revision).all();
  const keys = z.array(objectKeyRow).parse(rows.results).map((row) => row.object_key);
  const [deleted] = await env.DB.batch([
    env.DB.prepare(
      `DELETE FROM revisions WHERE capture_id = ?1 AND number = ?2
       AND NOT EXISTS (SELECT 1 FROM captures WHERE id = ?1 AND approved_revision = ?2)`,
    ).bind(captureId, ref.revision),
    env.DB.prepare(
      `DELETE FROM revision_files WHERE capture_id = ?1 AND revision = ?2
       AND NOT EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number = ?2)`,
    ).bind(captureId, ref.revision),
    ...deleteJobStatements(env, ref),
  ]);
  if (deleted?.meta.changes === 0) return Response.json({ error: "Guests see this revision; approve another before deleting it" }, apiInit(Status.conflict));
  if (keys.length > 0) await env.MEDIA.delete(keys);
  return Response.json({ captureId, revision: ref.revision, deleted: true }, apiInit());
}

export const processingRoutes: Route[] = [
  { method: "POST", path: setupPath, handle: setup },
  { method: "GET", path: settingsPath, handle: show },
  { method: "POST", path: capPath, handle: cap },
  { method: "GET", path: processingPath, handle: showProcessing },
  { method: "POST", path: processPath, handle: restart },
  { method: "POST", path: deletePath, handle: deleteRevision },
];
