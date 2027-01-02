import { env, exports } from "cloudflare:workers";
import { describe, expect, test } from "vitest";
import { z } from "zod";
import { type RevisionRef, acceptResult, beginRun, findJob, finishRun, openJob, restartJob, stopRun } from "../src/processing/jobs";
import { ownerToken, resetStorage } from "./fixtures";

// Rule (brief; spec section 4.2, "Retries are keyed by revision and operation; superseded or
// deleted results are rejected"): each revision and operation keeps at most one accepted result,
// and it is never stale. A result is kept only when it comes from the revision's current run while
// that run is running, the revision is neither superseded by a newer completed revision nor
// deleted, and no result is kept yet; deleting a revision removes its result.
//
// Bounded check: every sequence of up to `depth` events over two revisions of one capture and one
// operation, where an event is
//   complete r   the revision completes and its job opens (superseding older unfinished jobs)
//   begin r      the current run starts
//   stop r       the current run stops short (offline, failed, over cap)
//   retry r      the owner starts a stopped job again: a new run
//   finish r     the current run ends done
//   delete r     the owner deletes the revision
//   result r now | old   a result arrives from the current run, or late from the run before it,
//                as many times as it is sent (a step retried after its write)
// run against the real D1 code, with the stored results compared after every event to the ones
// the model below derives from the rule alone. Events the model says cannot happen are skipped,
// except results, which may arrive at any time once a run exists.

const depth = 6;

const revisions = [1, 2] as const;

type Revision = (typeof revisions)[number];

type Kind = "complete" | "begin" | "stop" | "retry" | "finish" | "delete" | "now" | "old";

type Event = { kind: Kind; revision: Revision };

type RunStatus = "queued" | "running" | "stopped" | "done" | "superseded" | "deleted";

type ModelRevision = { completed: boolean; runs: string[]; status: RunStatus; kept: string | null };

type Model = Record<Revision, ModelRevision>;

const kinds: Kind[] = ["complete", "begin", "stop", "retry", "finish", "delete", "now", "old"];

const events: Event[] = kinds.flatMap((kind) => revisions.map((revision) => ({ kind, revision })));

function freshModel(): Model {
  return { 1: { completed: false, runs: [], status: "deleted", kept: null }, 2: { completed: false, runs: [], status: "deleted", kept: null } };
}

function copy(model: Model): Model {
  return { 1: { ...model[1], runs: [...model[1].runs] }, 2: { ...model[2], runs: [...model[2].runs] } };
}

// Whether the event can happen in this state; a result can arrive whenever a run has existed.
function possible(model: Model, { kind, revision }: Event): boolean {
  const r = model[revision];
  switch (kind) {
    case "complete":
      return !r.completed;
    case "begin":
      return r.completed && r.status === "queued";
    case "stop":
      return r.status === "running";
    case "retry":
      // A superseded job starts again once no newer revision remains.
      return r.status === "stopped" || (r.status === "superseded" && !revisions.some((other) => other > revision && model[other].completed));
    case "finish":
      return r.status === "running" && r.kept !== null;
    case "delete":
      return r.completed;
    case "now":
      return r.runs.length > 0;
    case "old":
      return r.runs.length > 1;
  }
}

const unfinished: RunStatus[] = ["queued", "running", "stopped"];

// An event with the id the real code gave the run it started, if any.
type Applied = Event & { newRun?: string | undefined };

// The rule, applied to the model.
function apply(model: Model, { kind, revision, newRun }: Applied): Model {
  const next = copy(model);
  const r = next[revision];
  const current = r.runs.at(-1);
  switch (kind) {
    case "complete": {
      for (const other of revisions) {
        if (other < revision && next[other].completed && unfinished.includes(next[other].status)) next[other].status = "superseded";
      }
      const newer = revisions.some((other) => other > revision && next[other].completed);
      r.completed = true;
      r.runs.push(newRun ?? "");
      r.status = newer ? "superseded" : "queued";
      r.kept = null;
      break;
    }
    case "begin":
      r.status = "running";
      break;
    case "stop":
      r.status = "stopped";
      break;
    case "retry":
      r.runs.push(newRun ?? "");
      r.status = "queued";
      break;
    case "finish":
      r.status = "done";
      break;
    case "delete":
      r.completed = false;
      r.status = "deleted";
      r.kept = null;
      break;
    case "now":
      if (r.status === "running" && r.kept === null) r.kept = current ?? null;
      break;
    case "old":
      // A run that is no longer current never has a result kept.
      break;
  }
  return next;
}

let captures = 0;

async function newCapture(): Promise<string> {
  const id = `boundedprocessing${String(captures++).padStart(5, "0")}`;
  await env.DB.prepare("INSERT INTO captures (id, title, description, approved_revision, created_at) VALUES (?1, 'T', '', NULL, 'now')").bind(id).run();
  return id;
}

async function currentRun(ref: RevisionRef): Promise<string> {
  return (await findJob(env, ref))?.runId ?? "";
}

// The real code for each event; answers the id of a run it started.
async function perform(captureId: string, model: Model, { kind, revision }: Event): Promise<string | undefined> {
  const ref = { captureId, revision };
  const runs = model[revision].runs;
  const run = { ...ref, runId: runs.at(-1) ?? "" };
  switch (kind) {
    case "complete":
      // As completeRevision does: the revision row, then its job.
      await env.DB.prepare("INSERT INTO revisions VALUES (?1, ?2, 'key', 'video/mp4', 1, 'etag', 'now')").bind(captureId, revision).run();
      await openJob(env, ref, { keyframes: undefined, configured: true });
      return currentRun(ref);
    case "begin":
      await beginRun(env, run);
      return undefined;
    case "stop":
      await stopRun(env, run, { state: "offline", reason: "The endpoint is unreachable" });
      return undefined;
    case "retry":
      return restartJob(env, ref);
    case "finish":
      // With one operation in the bound, the job counts as complete once its one result is kept.
      await env.DB.batch([
        env.DB.prepare("INSERT OR IGNORE INTO processing_results SELECT capture_id, revision, 'images', run_id, '{}', 'm', 0, 'now' FROM processing_results WHERE capture_id = ?1 AND revision = ?2").bind(captureId, revision),
        env.DB.prepare("INSERT OR IGNORE INTO processing_results SELECT capture_id, revision, 'summary', run_id, '{}', 'm', 0, 'now' FROM processing_results WHERE capture_id = ?1 AND revision = ?2").bind(captureId, revision),
      ]);
      await finishRun(env, run);
      return undefined;
    case "delete": {
      const response = await exports.default.fetch(
        new Request(`https://lucid.test/api/captures/${captureId}/revisions/${revision}/delete`, {
          method: "POST",
          headers: { authorization: `Bearer ${ownerToken}`, "content-type": "application/json" },
          body: "{}",
        }),
      );
      expect(response.status).toBe(200);
      return undefined;
    }
    case "now":
    case "old": {
      const runId = kind === "now" ? runs.at(-1) : runs.at(-2);
      await acceptResult(env, { ...ref, runId: runId ?? "" }, { operation: "transcript", result: { runId }, model: "m", costMicros: 0 });
      return undefined;
    }
  }
}

const keptRow = z.object({ revision: z.number(), run_id: z.string() });

async function kept(captureId: string): Promise<Record<number, string | null>> {
  const rows = await env.DB.prepare("SELECT revision, run_id FROM processing_results WHERE capture_id = ?1 AND operation = 'transcript'").bind(captureId).all();
  const found: Record<number, string | null> = { 1: null, 2: null };
  for (const row of z.array(keptRow).parse(rows.results)) found[row.revision] = row.run_id;
  return found;
}

// Every sequence of possible events of exactly `depth` events, or shorter when none is possible;
// its prefixes are checked on the way.
function sequences(): Event[][] {
  const found: Event[][] = [];
  const walk = (model: Model, path: Event[]) => {
    if (path.length === depth) return found.push(path);
    const next = events.filter((event) => possible(model, event));
    if (next.length === 0) return found.push(path);
    for (const event of next) walk(apply(model, { ...event, newRun: `run${path.length}` }), [...path, event]);
  };
  walk(freshModel(), []);
  return found;
}

async function check(path: Event[]): Promise<void> {
  const captureId = await newCapture();
  let model = freshModel();
  for (const [i, event] of path.entries()) {
    const newRun = await perform(captureId, model, event);
    model = apply(model, { ...event, newRun });
    const label = path.slice(0, i + 1).map((e) => `${e.kind} ${e.revision}`).join(", ");
    expect(await kept(captureId), label).toEqual({ 1: model[1].kept, 2: model[2].kept });
  }
}

describe("one result per revision and operation, every ordering up to the bound", () => {
  const all = sequences();
  // Sequences heavy in D1 writes run many times slower on the CI runner's disk than on a laptop, so
  // each group gets its own timeout, well above the slowest group seen there (about 30 s).
  const groupSize = 60;
  const groupTimeoutMs = 120_000;
  const groups = Array.from({ length: Math.ceil(all.length / groupSize) }, (_, i) => all.slice(i * groupSize, (i + 1) * groupSize));

  test("the bound covers retries, supersedes, deletes and late results", async () => {
    await resetStorage();
    expect(all.length).toBeGreaterThan(1000);
    const covered = (kinds: Kind[]) => all.some((path) => kinds.every((kind) => path.some((e) => e.kind === kind)));
    expect(covered(["retry", "old"])).toBe(true);
    expect(covered(["delete", "now"])).toBe(true);
    expect(all.some((path) => path.some((e) => e.kind === "complete" && e.revision === 2) && path.some((e) => e.kind === "now" && e.revision === 1))).toBe(true);
  });

  for (const [i, group] of groups.entries()) {
    test(`keeps exactly the results the rule allows: sequences ${i * groupSize + 1} to ${i * groupSize + group.length} of ${all.length}`, async () => {
      for (const path of group) await check(path);
    }, groupTimeoutMs);
  }
});
