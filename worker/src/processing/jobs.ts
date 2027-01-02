import { z } from "zod";
import { TokenBytes, randomToken } from "../tokens";
import { type KeyframeSheet, type Operation, keyframeSheet, operations } from "./results";

// One processing job per completed revision, and the rule that keeps its results right: a result
// is stored only while its run is the job's current run and the job is running, and only the first
// result of each revision and operation is kept. A retry starts a new run, so a late answer from an
// earlier run is refused; a newer revision supersedes an unfinished job and deleting a revision
// deletes its results and leaves a tombstone, so neither can gain a result afterwards. Every check
// is part of the same D1 statement as the write it guards.

export type RevisionRef = { captureId: string; revision: number };

export type RunParams = RevisionRef & { runId: string };

export const jobStates = ["queued", "running", "done", "failed", "offline", "over_cap", "unconfigured", "superseded", "deleted"] as const;

export const jobState = z.enum(jobStates);

export type JobState = z.infer<typeof jobState>;

// A job in one of these stopped before finishing and can be started again.
export const restartable: readonly JobState[] = ["failed", "offline", "over_cap", "unconfigured"];

const unfinished: readonly JobState[] = ["queued", "running", ...restartable];

// How a run stops short of done.
export type StopState = "failed" | "offline" | "over_cap" | "unconfigured";

const jobRow = z.object({
  capture_id: z.string(),
  revision: z.number().int(),
  run_id: z.string(),
  state: jobState,
  reason: z.string().nullable(),
  keyframes: z.string().nullable(),
  created_at: z.string(),
  updated_at: z.string(),
});

export type Job = { runId: string; state: JobState; reason: string | null; keyframes: KeyframeSheet | undefined; updatedAt: string };

const resultRow = z.object({ operation: z.enum(operations), run_id: z.string(), result: z.string(), model: z.string(), cost_micros: z.number().int(), created_at: z.string() });

export type StoredResult = z.infer<typeof resultRow>;

export type Acceptance = "accepted" | "already" | "refused";

// The states as SQL string literals, for IN (...); they are fixed names, never input.
const unfinishedSql = unfinished.map((state) => `'${state}'`).join(", ");

const restartableSql = restartable.map((state) => `'${state}'`).join(", ");

// A reason longer than this is cut, so an endpoint's error page cannot fill the row.
const maxReasonChars = 1000;

export type ResultRef = RevisionRef & { operation: Operation };

export type Stop = { state: StopState; reason: string };

export type FailedStart = RunParams & { reason: string };

// Workflow instance ids take letters, digits, - and _, and must not start with -.
export function newRunId({ captureId, revision }: RevisionRef): string {
  return `r${revision}-${captureId}-${randomToken(TokenBytes.record)}`;
}

function keyframesOf(value: string | null): KeyframeSheet | undefined {
  if (value === null) return undefined;
  const parsed = keyframeSheet.safeParse(JSON.parse(value));
  return parsed.success ? parsed.data : undefined;
}

export async function findJob(env: Cloudflare.Env, { captureId, revision }: RevisionRef): Promise<Job | undefined> {
  const row = await env.DB.prepare("SELECT * FROM processing_jobs WHERE capture_id = ?1 AND revision = ?2").bind(captureId, revision).first();
  if (row === null) return undefined;
  const job = jobRow.parse(row);
  return { runId: job.run_id, state: job.state, reason: job.reason, keyframes: keyframesOf(job.keyframes), updatedAt: job.updated_at };
}

export async function jobsOf(env: Cloudflare.Env, captureId: string): Promise<Map<number, JobState>> {
  const rows = await env.DB.prepare("SELECT * FROM processing_jobs WHERE capture_id = ?1").bind(captureId).all();
  return new Map(z.array(jobRow).parse(rows.results).map((row) => [row.revision, row.state]));
}

type Opening = { keyframes: KeyframeSheet | undefined; configured: boolean };

// Opens the job of a revision that just completed, and supersedes every older revision's
// unfinished job. A revision completed after a newer one is superseded from the start. Answers the
// run to start when the job is queued.
export async function openJob(env: Cloudflare.Env, ref: RevisionRef, { keyframes, configured }: Opening): Promise<Job> {
  const { captureId, revision } = ref;
  const runId = newRunId(ref);
  const at = new Date().toISOString();
  const [, , row] = await env.DB.batch([
    env.DB.prepare(
      `UPDATE processing_jobs SET state = 'superseded', reason = 'A newer revision was completed', updated_at = ?3
       WHERE capture_id = ?1 AND revision < ?2 AND state IN (${unfinishedSql})`,
    ).bind(captureId, revision, at),
    env.DB.prepare(
      `INSERT INTO processing_jobs (capture_id, revision, run_id, state, reason, keyframes, created_at, updated_at)
       VALUES (?1, ?2, ?3,
         CASE WHEN EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number > ?2) THEN 'superseded'
              WHEN ?4 THEN 'queued' ELSE 'unconfigured' END,
         CASE WHEN EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number > ?2) THEN 'A newer revision was completed'
              WHEN ?4 THEN NULL ELSE 'Processing is not set up' END,
         ?5, ?6, ?6)
       ON CONFLICT (capture_id, revision) DO UPDATE SET run_id = excluded.run_id, state = excluded.state, reason = excluded.reason,
         keyframes = excluded.keyframes, created_at = excluded.created_at, updated_at = excluded.updated_at`,
    ).bind(captureId, revision, runId, configured ? 1 : 0, keyframes === undefined ? null : JSON.stringify(keyframes), at),
    env.DB.prepare("SELECT * FROM processing_jobs WHERE capture_id = ?1 AND revision = ?2").bind(captureId, revision),
  ]);
  const job = jobRow.parse(row?.results[0]);
  return { runId: job.run_id, state: job.state, reason: job.reason, keyframes, updatedAt: job.updated_at };
}

// Starts a stopped job again under a new run, or a superseded one once no newer revision remains
// (the one that superseded it was deleted). Results it already has are kept, so the new run
// calls the model only for the operations still missing.
export async function restartJob(env: Cloudflare.Env, ref: RevisionRef): Promise<string | undefined> {
  const runId = newRunId(ref);
  const row = await env.DB.prepare(
    `UPDATE processing_jobs SET run_id = ?3, state = 'queued', reason = NULL, updated_at = ?4
     WHERE capture_id = ?1 AND revision = ?2
       AND (state IN (${restartableSql})
         OR (state = 'superseded' AND NOT EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number > ?2)))
     RETURNING run_id`,
  )
    .bind(ref.captureId, ref.revision, runId, new Date().toISOString())
    .first();
  return row === null ? undefined : runId;
}

// The run takes the job from queued to running; a repeated call by the same run is a no-op.
export async function beginRun(env: Cloudflare.Env, { captureId, revision, runId }: RunParams): Promise<boolean> {
  const row = await env.DB.prepare(
    `UPDATE processing_jobs SET state = 'running', updated_at = ?4
     WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?3 AND state IN ('queued', 'running') RETURNING state`,
  )
    .bind(captureId, revision, runId, new Date().toISOString())
    .first();
  return row !== null;
}

export async function isCurrent(env: Cloudflare.Env, { captureId, revision, runId }: RunParams): Promise<boolean> {
  const row = await env.DB.prepare("SELECT 1 FROM processing_jobs WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?3 AND state = 'running'")
    .bind(captureId, revision, runId)
    .first();
  return row !== null;
}

export async function resultOf(env: Cloudflare.Env, { captureId, revision, operation }: ResultRef): Promise<StoredResult | undefined> {
  const row = await env.DB.prepare("SELECT * FROM processing_results WHERE capture_id = ?1 AND revision = ?2 AND operation = ?3")
    .bind(captureId, revision, operation)
    .first();
  return row === null ? undefined : resultRow.parse(row);
}

export async function resultsOf(env: Cloudflare.Env, { captureId, revision }: RevisionRef): Promise<StoredResult[]> {
  const rows = await env.DB.prepare("SELECT * FROM processing_results WHERE capture_id = ?1 AND revision = ?2 ORDER BY operation")
    .bind(captureId, revision)
    .all();
  return z.array(resultRow).parse(rows.results);
}

export type Outcome = { operation: Operation; result: unknown; model: string; costMicros: number };

// Stores the result only while its run is current and running and no result is kept yet for the
// revision and operation. "already" means this run's own result is kept, as when a step is retried
// after its write; "refused" means the result is stale and was dropped.
export async function acceptResult(env: Cloudflare.Env, params: RunParams, { operation, result, model, costMicros }: Outcome): Promise<Acceptance> {
  const { captureId, revision, runId } = params;
  const inserted = await env.DB.prepare(
    `INSERT INTO processing_results (capture_id, revision, operation, run_id, result, model, cost_micros, created_at)
     SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8
     WHERE EXISTS (SELECT 1 FROM processing_jobs WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?4 AND state = 'running')
     ON CONFLICT DO NOTHING`,
  )
    .bind(captureId, revision, operation, runId, JSON.stringify(result), model, costMicros, new Date().toISOString())
    .run();
  if (inserted.meta.changes > 0) return "accepted";
  const kept = await resultOf(env, { ...params, operation });
  return kept?.run_id === runId ? "already" : "refused";
}

export async function stopRun(env: Cloudflare.Env, { captureId, revision, runId }: RunParams, { state, reason }: Stop): Promise<boolean> {
  const result = await env.DB.prepare(
    `UPDATE processing_jobs SET state = ?4, reason = ?5, updated_at = ?6
     WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?3 AND state = 'running'`,
  )
    .bind(captureId, revision, runId, state, reason.slice(0, maxReasonChars), new Date().toISOString())
    .run();
  return result.meta.changes > 0;
}

// Done only when every operation's result is kept.
export async function finishRun(env: Cloudflare.Env, { captureId, revision, runId }: RunParams): Promise<boolean> {
  const result = await env.DB.prepare(
    `UPDATE processing_jobs SET state = 'done', reason = NULL, updated_at = ?4
     WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?3 AND state = 'running'
       AND (SELECT COUNT(*) FROM processing_results WHERE capture_id = ?1 AND revision = ?2) = ${operations.length}`,
  )
    .bind(captureId, revision, runId, new Date().toISOString())
    .run();
  return result.meta.changes > 0;
}

// The statements that delete a revision's results and leave its job a tombstone, so no run can
// store a result for it afterwards. They run in the same batch as, and after, the statement that
// deletes the revision, and do nothing while the revision is still there.
export function deleteJobStatements(env: Cloudflare.Env, ref: RevisionRef): D1PreparedStatement[] {
  const { captureId, revision } = ref;
  const gone = "NOT EXISTS (SELECT 1 FROM revisions WHERE capture_id = ?1 AND number = ?2)";
  return [
    env.DB.prepare(`DELETE FROM processing_results WHERE capture_id = ?1 AND revision = ?2 AND ${gone}`).bind(captureId, revision),
    env.DB.prepare(
      `INSERT INTO processing_jobs (capture_id, revision, run_id, state, reason, keyframes, created_at, updated_at)
       SELECT ?1, ?2, ?3, 'deleted', 'The revision was deleted', NULL, ?4, ?4 WHERE ${gone}
       ON CONFLICT (capture_id, revision) DO UPDATE SET run_id = excluded.run_id, state = 'deleted', reason = excluded.reason,
         keyframes = NULL, updated_at = excluded.updated_at`,
    ).bind(captureId, revision, newRunId(ref), new Date().toISOString()),
  ];
}

// A run whose Workflow instance could not be created never began; its job reads failed.
export async function failStart(env: Cloudflare.Env, { captureId, revision, runId, reason }: FailedStart): Promise<void> {
  await env.DB.prepare(
    `UPDATE processing_jobs SET state = 'failed', reason = ?4, updated_at = ?5
     WHERE capture_id = ?1 AND revision = ?2 AND run_id = ?3 AND state = 'queued'`,
  )
    .bind(captureId, revision, runId, reason.slice(0, maxReasonChars), new Date().toISOString())
    .run();
}
