import { z } from "zod";
import { TokenBytes, randomToken, secretToken, sha256Hex } from "../tokens";
import { base64 } from "./base64";
import { capability, subscriptionModel } from "./hosts";
import { checkImages, imagesAnswer, isProblem, keyframeSheet, markLines, summaryResult, transcriptResult } from "./results";

const jobId = z.string().min(1).max(100);

const lease = z.strictObject({ jobId, jobToken: secretToken });

// Budget for two media runs and fallback setup (six minutes each), downloads and submission.
export const leaseMinutes = 30;

const leaseSeconds = leaseMinutes * 60;

const chunkBytes = 128 * 1024;

const current = `route = 'b' AND EXISTS (SELECT 1 FROM revisions r WHERE r.capture_id = processing_jobs.capture_id AND r.number = processing_jobs.revision)
  AND NOT EXISTS (SELECT 1 FROM revisions r WHERE r.capture_id = processing_jobs.capture_id AND r.number > processing_jobs.revision)`;

const claimable = `${current} AND (state = 'pending_mcp' OR (state = 'leased_mcp' AND lease_until <= unixepoch()))`;

const holding = `${current} AND run_id = ?1 AND state = 'leased_mcp' AND lease_host = ?2 AND lease_hash = ?3 AND lease_until > unixepoch()
  AND EXISTS (SELECT 1 FROM subscription_hosts WHERE id = ?2)`;

const jobRow = z.object({ capture_id: z.string(), revision: z.number().int(), keyframes: z.string().nullable() });

const fileRow = z.object({ object_key: z.string(), size: z.number().int().positive(), etag: z.string() });

const input = z.enum(["audio", "keyframes", "context"]);

const reasons = {
  offline: "The subscription is unreachable. Retry after reconnecting.",
  unsupported: "No supported tool could read both audio and images. Check the Mac setup.",
  silent: "The tool returned no answer. Check the CLI and retry.",
  failed: "The subscription command or its answer failed. Check the tool and retry.",
};

export const claimArgs = z.strictObject({ jobId, model: subscriptionModel });

export const readArgs = lease.extend({ input, offset: z.number().int().nonnegative().default(0) });

export const stopArgs = lease.extend({ state: z.enum(["offline", "unsupported", "silent", "failed"]) });

export const submitArgs = lease.extend({ model: subscriptionModel, transcript: transcriptResult, images: imagesAnswer, summary: summaryResult });

type Lease = z.infer<typeof lease>;

export async function listPending(db: D1Database) {
  const rows = await db.prepare(`SELECT run_id AS jobId FROM processing_jobs WHERE ${claimable} ORDER BY created_at, run_id LIMIT 50`).all();
  return { jobs: z.array(z.object({ jobId })).parse(rows.results) };
}

export async function claimJob(db: D1Database, host: string, args: z.infer<typeof claimArgs>) {
  const jobToken = randomToken(TokenBytes.secret);
  const row = await db.prepare(
    `UPDATE processing_jobs SET state = 'leased_mcp', lease_host = ?2, lease_hash = ?3, lease_until = unixepoch() + ${leaseSeconds}, updated_at = ?4
     WHERE run_id = ?1 AND ${claimable} AND EXISTS (SELECT 1 FROM subscription_hosts WHERE id = ?2 AND ${capability(args.model)} = 1)
     RETURNING lease_until`,
  ).bind(args.jobId, host, await sha256Hex(jobToken), new Date().toISOString()).first();
  if (row === null) return undefined;
  return { jobId: args.jobId, jobToken, expiresAt: z.object({ lease_until: z.number().int() }).parse(row).lease_until };
}

async function held(db: D1Database, host: string, args: Lease) {
  const row = await db.prepare(`SELECT capture_id, revision, keyframes FROM processing_jobs WHERE ${holding}`)
    .bind(args.jobId, host, await sha256Hex(args.jobToken)).first();
  if (row === null) return undefined;
  const job = jobRow.parse(row);
  const sheet = job.keyframes === null ? undefined : keyframeSheet.parse(JSON.parse(job.keyframes));
  return { captureId: job.capture_id, revision: job.revision, sheet };
}

export async function readInput(env: Cloudflare.Env, host: string, args: z.infer<typeof readArgs>) {
  const job = await held(env.DB, host, args);
  if (!job) return undefined;
  const file = args.input === "context" ? "annotations" : args.input;
  const row = await env.DB.prepare("SELECT object_key, size, etag FROM revision_files WHERE capture_id = ?1 AND revision = ?2 AND file = ?3")
    .bind(job.captureId, job.revision, file).first();
  const info = row === null ? undefined : fileRow.parse(row);
  let content;
  if (args.input === "context") {
    const object = info && await env.MEDIA.get(info.object_key);
    if (info && object?.etag !== info.etag) return undefined;
    content = { sheet: job.sheet, marks: markLines(await object?.text()) };
  } else if (info === undefined) {
    content = { size: 0, data: "" };
  } else {
    if (args.offset >= info.size) return undefined;
    const range = { offset: args.offset, length: Math.min(chunkBytes, info.size - args.offset) };
    const object = await env.MEDIA.get(info.object_key, { range });
    if (!object || object.etag !== info.etag) return undefined;
    content = { size: info.size, data: base64(await object.arrayBuffer()) };
  }
  // The R2 read may outlive this lease, its host authorization or the revision itself.
  return (await held(env.DB, host, args)) && content;
}

const release = "lease_host = NULL, lease_hash = NULL, lease_until = NULL";

export async function stopJob(db: D1Database, host: string, args: z.infer<typeof stopArgs>) {
  const row = await db.prepare(`UPDATE processing_jobs SET state = ?4, reason = ?5, updated_at = ?6, ${release} WHERE ${holding} RETURNING state`)
    .bind(args.jobId, host, await sha256Hex(args.jobToken), args.state, reasons[args.state], new Date().toISOString()).first();
  return row === null ? undefined : { state: args.state };
}

export async function submitResults(db: D1Database, host: string, args: z.infer<typeof submitArgs>) {
  const job = await held(db, host, args);
  if (!job) return undefined;
  const images = checkImages(JSON.stringify(args.images), job.sheet);
  if (isProblem(images)) return undefined;
  const results = JSON.stringify({ transcript: args.transcript, images, summary: args.summary });
  const now = new Date().toISOString();
  // All three results share a single lease check and database clock tick. The batch cannot
  // expose partial results, even if the lease would expire between its two statements.
  const [inserted] = await db.batch([
    db.prepare(
      `INSERT INTO processing_results (capture_id, revision, operation, run_id, result, model, cost_micros, created_at)
       SELECT capture_id, revision, part.key, run_id, part.value, ?5, 0, ?6 FROM processing_jobs, json_each(?4) AS part
       WHERE ${holding} AND EXISTS (SELECT 1 FROM subscription_hosts WHERE id = ?2 AND ${capability(args.model)} = 1)`,
    ).bind(args.jobId, host, await sha256Hex(args.jobToken), results, args.model, now),
    db.prepare(
      `UPDATE processing_jobs SET state = 'done', reason = ?2, updated_at = ?3, ${release}
       WHERE run_id = ?1 AND state = 'leased_mcp' AND EXISTS (SELECT 1 FROM processing_results WHERE run_id = ?1)`,
    ).bind(args.jobId, args.transcript.segments.length ? null : "Silent recording: no speech detected", now),
  ]);
  return inserted?.meta.changes ? { state: "done" } : undefined;
}
