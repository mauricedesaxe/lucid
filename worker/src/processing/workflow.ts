import { WorkflowEntrypoint, type WorkflowEvent, type WorkflowStep, type WorkflowStepConfig } from "cloudflare:workers";
import { z } from "zod";
import { type RunParams, beginRun, finishRun, stopRun } from "./jobs";
import { type StepOutcome, offlinePrefix, runOperation } from "./operations";
import { operations } from "./results";

// Route A (spec section 4.2): one Workflow instance per run of a revision's job. Each operation is
// its own step, so a retry after an offline endpoint repeats only the operation that failed, and a
// finished operation's result is kept across runs.

const runParams = z.object({ captureId: z.string().min(1), revision: z.number().int().positive(), runId: z.string().min(1) });

const operationStep: WorkflowStepConfig = { retries: { limit: 3, delay: "30 seconds", backoff: "exponential" }, timeout: "15 minutes" };

export type RunOutcome = "done" | "stale" | "failed" | "offline" | "over_cap" | "unconfigured";

export class ProcessingWorkflow extends WorkflowEntrypoint<Cloudflare.Env, RunParams> {
  override async run(event: WorkflowEvent<RunParams>, step: WorkflowStep): Promise<RunOutcome> {
    const params = runParams.parse(event.payload);
    if (!(await step.do("begin", () => beginRun(this.env, params)))) return "stale";
    for (const operation of operations) {
      let outcome: StepOutcome;
      try {
        outcome = await step.do(operation, operationStep, () => runOperation(this.env, { ...params, operation }));
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error);
        const state = message.startsWith(offlinePrefix) ? "offline" : "failed";
        await step.do(`stop after ${operation}`, () => stopRun(this.env, params, { state, reason: message.replace(offlinePrefix, "") }));
        return state;
      }
      if (outcome.kind === "stale") return "stale";
      if (outcome.kind === "stop") {
        const { state, reason } = outcome;
        await step.do(`stop after ${operation}`, () => stopRun(this.env, params, { state, reason }));
        return state;
      }
    }
    return (await step.do("finish", () => finishRun(this.env, params))) ? "done" : "stale";
  }
}
