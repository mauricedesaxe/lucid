import { env } from "cloudflare:workers";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { z } from "zod";
import { Status } from "../src/http";
import { openJob, resultsOf } from "../src/processing/jobs";
import { createCapture, owner, resetStorage, uploadFile, useS3StandIn } from "./fixtures";

const model = "gpt-6.3-astra";

const result = {
  model,
  transcript: { language: "en", segments: [{ start: 1, end: 2, text: "It's still grey." }] },
  images: { frames: [{ tile: 1, description: "A disabled button", visibleText: "Export CSV" }] },
  summary: { summary: "Export is unavailable.", highlights: [{ start: 1, text: "Grey button" }] },
};

const hostSchema = z.object({ id: z.string(), token: z.string() });

type Host = z.infer<typeof hostSchema>;

const rpc = z.object({ id: z.literal(1), jsonrpc: z.literal("2.0"), result: z.object({ isError: z.boolean().optional(), structuredContent: z.unknown().optional() }) });

const leaseSchema = z.object({ jobId: z.string(), jobToken: z.string() });

const jobs = z.object({ jobs: z.array(z.object({ jobId: z.string() })) });

type ToolRequest = { name: string; args?: object };

async function call(host: Host, { name, args = {} }: ToolRequest) {
  const body = { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } };
  const response = await owner("/mcp", { body, token: host.token });
  expect(response.status).toBe(Status.ok);
  return rpc.parse(await response.json()).result;
}

async function authorize(checked = true) {
  const response = await owner("/api/processing/hosts", { body: {} });
  expect(response.status).toBe(Status.created);
  const host = hostSchema.parse(await response.json());
  if (checked) expect((await call(host, { name: "check_model", args: { model, speech: "The Eagle has landed", image: "Orchid 58" } })).isError).not.toBe(true);
  return host;
}

function path(capture: string, revision = 1) {
  return `/api/captures/${capture}/revisions/${revision}`;
}

async function upload(capture: string, revision = 1) {
  for (const file of ["rendition", "audio", "keyframes"]) {
    await uploadFile(capture, revision, { file, bytes: new TextEncoder().encode(`${file}-${revision}`) });
  }
  const body = { route: "b", keyframes: { columns: 1, tileWidth: 32, tileHeight: 32, times: [1.5] } };
  const response = await owner(`${path(capture, revision)}/complete`, { body });
  expect(await response.json()).toMatchObject({ processing: { state: "pending_mcp" } });
}

async function pending(host: Host) {
  const response = await call(host, { name: "list_pending" });
  expect(response.isError).not.toBe(true);
  return jobs.parse(response.structuredContent).jobs;
}

async function claim(host: Host) {
  const [job] = await pending(host);
  return leaseSchema.parse((await call(host, { name: "claim_job", args: { ...job, model } })).structuredContent);
}

describe("subscription processing through MCP", () => {
  beforeEach(async () => {
    await resetStorage();
    useS3StandIn();
  });
  afterEach(() => { vi.restoreAllMocks(); });

  test("requires a separate host grant and both setup answers; revoke immediately prevents reads and frees the job", async () => {
    expect((await owner("/mcp", { body: {} })).status).toBe(Status.unauthorized);
    const host = await authorize(false);
    const listed = await owner("/api/processing/hosts");
    const directory = z.strictObject({ hosts: z.array(z.strictObject({ id: z.string(), createdAt: z.iso.datetime() })) });
    expect(directory.parse(await listed.json()).hosts.map((h) => h.id)).toEqual([host.id]);
    expect((await owner("/api/processing/hosts", { token: host.token })).status).toBe(Status.unauthorized);
    expect((await owner("/api/captures", { body: { title: "no" }, token: host.token })).status).toBe(Status.unauthorized);
    const initialized = await owner("/mcp", { token: host.token, body: { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "host", version: "1" } } } });
    expect(await initialized.json()).toMatchObject({ result: { capabilities: { tools: {} } } });
    const list = await owner("/mcp", { token: host.token, body: { jsonrpc: "2.0", id: 2, method: "tools/list" } });
    expect(await list.json()).toMatchObject({ result: { tools: expect.arrayContaining([expect.objectContaining({ name: "submit_results" })]) } });
    await upload(await createCapture());
    const [job] = await pending(host);
    for (const answer of [{ image: "Orchid 58", speech: "" }, { image: "", speech: "Eagle landed" }]) {
      expect((await call(host, { name: "check_model", args: { model, ...answer } })).isError).toBe(true);
      expect((await call(host, { name: "claim_job", args: { ...job, model } })).isError).toBe(true);
    }
    const other = await authorize();
    const lease = await claim(other);
    await owner(`/api/processing/hosts/${other.id}/revoke`, { body: {} });
    expect(directory.parse(await (await owner("/api/processing/hosts")).json()).hosts.map((h) => h.id)).toEqual([host.id]);
    expect((await owner("/mcp", { body: {}, token: other.token })).status).toBe(Status.unauthorized);
    expect((await call(host, { name: "read_input", args: { ...lease, input: "audio" } })).isError).toBe(true);
    expect(await pending(host)).toEqual([job]);
  });

  test("one live claim; reclaim at expiry invalidates the first lease and only valid answers persist", async () => {
    const capture = await createCapture();
    await upload(capture);
    const hosts = await Promise.all([authorize(), authorize()]);
    const [job] = await pending(hosts[0]);
    const replies = await Promise.all(hosts.map((host) => call(host, { name: "claim_job", args: { ...job, model } })));
    expect(replies.filter((r) => r.isError)).toHaveLength(1);
    const winner = replies[0]?.isError ? 1 : 0;
    const first = leaseSchema.parse(replies[winner]?.structuredContent);
    const holder = hosts[winner];
    const next = hosts[winner === 0 ? 1 : 0];
    expect(await pending(next)).toEqual([]);
    expect((await call(holder, { name: "claim_job", args: { ...job, model } })).isError).toBe(true);
    expect((await call(next, { name: "read_input", args: { ...first, input: "audio" } })).isError).toBe(true);
    expect((await call(holder, { name: "read_input", args: { ...first, input: "audio" } })).structuredContent).toMatchObject({ data: btoa("audio-1") });
    expect((await call(holder, { name: "read_input", args: { ...first, input: "rendition" } })).isError).toBe(true);
    await env.DB.prepare("UPDATE processing_jobs SET lease_until = unixepoch() WHERE run_id = ?1").bind(first.jobId).run();
    expect(await (await owner(`${path(capture)}/processing`)).json()).toMatchObject({ state: "pending_mcp" });
    expect((await call(holder, { name: "submit_results", args: { ...first, ...result } })).isError).toBe(true);
    const second = await claim(next);
    expect(second.jobToken).not.toBe(first.jobToken);
    expect((await call(holder, { name: "read_input", args: { ...first, input: "audio" } })).isError).toBe(true);
    expect((await call(next, { name: "submit_results", args: { ...first, ...result } })).isError).toBe(true);
    const bad = { ...second, ...result, transcript: { language: "en", segments: [{ start: 2, end: 1, text: "bad" }] } };
    expect((await call(next, { name: "submit_results", args: bad })).isError).toBe(true);
    expect((await call(next, { name: "submit_results", args: { ...second, ...result, images: { frames: [{ ...result.images.frames[0], tile: 2 }] } } })).isError).toBe(true);
    expect(z.object({ results: z.strictObject({}) }).safeParse(await (await owner(`${path(capture)}/processing`)).json()).success).toBe(true);
    expect((await call(next, { name: "submit_results", args: { ...second, ...result } })).isError).not.toBe(true);
    expect((await call(next, { name: "submit_results", args: { ...second, ...result } })).isError).toBe(true);
    expect(await (await owner(`${path(capture)}/processing`)).json()).toMatchObject({
      state: "done", route: "b", results: { transcript: result.transcript, images: { frames: [{ time: 1.5 }], model }, summary: result.summary },
    });
  });

  test("tokens cannot cross jobs or outlive supersession, deletion or a retry", async () => {
    const host = await authorize();
    const capture = await createCapture();
    await upload(capture);
    const old = await claim(host);
    await upload(capture, 2);
    const current = await claim(host);
    for (const lease of [old, { ...current, jobToken: old.jobToken }]) {
      expect((await call(host, { name: "read_input", args: { ...lease, input: "audio" } })).isError).toBe(true);
      expect((await call(host, { name: "submit_results", args: { ...lease, ...result } })).isError).toBe(true);
    }
    await owner(`${path(capture, 2)}/delete`, { body: {} });
    expect((await call(host, { name: "read_input", args: { ...current, input: "audio" } })).isError).toBe(true);
    expect((await call(host, { name: "submit_results", args: { ...current, ...result } })).isError).toBe(true);
    expect((await owner(`${path(capture)}/process`, { body: {} })).status).toBe(Status.created);
    const retry = await claim(host);
    expect((await call(host, { name: "submit_results", args: { ...old, ...result } })).isError).toBe(true);
    expect((await call(host, { name: "stop_job", args: { ...retry, state: "silent" } })).isError).not.toBe(true);
    expect(await (await owner(`${path(capture)}/processing`)).json()).toMatchObject({ state: "silent" });
  });
});

// One claim attempt per host, a disruption and a submission of the first token issued,
// in every order. A surviving holder then finishes. Compare the public tool responses
// and the real D1 results to the holder and result implied by the order alone.
type Disruption = "expire" | "revoke" | "supersede" | "delete";

type Event = "A" | "B" | "submit" | Disruption;

function orders(events: Event[]): Event[][] {
  if (!events.length) return [[]];
  return events.flatMap((first) => orders(events.filter((e) => e !== first)).map((tail) => [first, ...tail]));
}

async function open(captureId: string, revision: number) {
  await env.DB.prepare("INSERT INTO revisions VALUES (?1, ?2, 'key', 'video/mp4', 1, 'etag', 'now')").bind(captureId, revision).run();
  return openJob(env, { captureId, revision }, { route: "b", configured: false, keyframes: undefined });
}

type Held = { host: Host; token: z.infer<typeof leaseSchema> };

type Scenario = { captureId: string; jobId: string; hosts: { A: Host; B: Host }; label: string };

class LeaseOrder {
  first?: Held;
  holder?: Held;
  current = true;
  revoked = false;
  stored = false;

  constructor(readonly scenario: Scenario) {}

  async claim(who: "A" | "B") {
    if (who === "A" && this.revoked) return;
    const { hosts, jobId, label } = this.scenario;
    const host = hosts[who];
    const claim = await call(host, { name: "claim_job", args: { jobId, model } });
    const available = this.current && !this.stored && !this.holder;
    expect(!claim.isError, label).toBe(available);
    if (available) {
      this.holder = { host, token: leaseSchema.parse(claim.structuredContent) };
      this.first ??= this.holder;
    }
  }

  async submit(lease: Held) {
    const { hosts, label } = this.scenario;
    const args = { ...lease.token, ...result };
    if (this.revoked && lease.host === hosts.A) {
      const params = { name: "submit_results", arguments: args };
      const body = { jsonrpc: "2.0", id: 1, method: "tools/call", params };
      expect((await owner("/mcp", { body, token: lease.host.token })).status, label).toBe(Status.unauthorized);
      return;
    }
    const reply = await call(lease.host, { name: "submit_results", args });
    expect(!reply.isError, label).toBe(this.holder === lease);
    if (this.holder === lease) {
      this.stored = true;
      this.holder = undefined;
    }
  }

  async disrupt(event: Disruption) {
    const { captureId, jobId, hosts } = this.scenario;
    switch (event) {
      case "expire":
        await env.DB.prepare("UPDATE processing_jobs SET lease_until = unixepoch() WHERE run_id = ?1").bind(jobId).run();
        break;
      case "revoke":
        await owner(`/api/processing/hosts/${hosts.A.id}/revoke`, { body: {} });
        this.revoked = true;
        if (this.holder?.host !== hosts.A) return;
        break;
      case "supersede":
        await open(captureId, 2);
        this.current = false;
        break;
      case "delete":
        await owner(`${path(captureId)}/delete`, { body: {} });
        this.current = false;
        this.stored = false;
        break;
    }
    this.holder = undefined;
  }
}

async function checkOrder(events: Event[]) {
  const captureId = await createCapture();
  const ref = { captureId, revision: 1 };
  const { runId: jobId } = await open(captureId, 1);
  const hosts = { A: await authorize(), B: await authorize() };
  const label = events.join(" → ");
  const order = new LeaseOrder({ captureId, jobId, hosts, label });
  for (const event of events) {
    if (event === "A" || event === "B") await order.claim(event);
    else if (event !== "submit") await order.disrupt(event);
    else if (order.first) await order.submit(order.first);
    expect(await resultsOf(env, ref), label).toHaveLength(order.stored ? 3 : 0);
  }
  if (order.holder) await order.submit(order.holder);
  expect(await resultsOf(env, ref), label).toHaveLength(order.stored ? 3 : 0);
}

for (const disruption of ["expire", "revoke", "supersede", "delete"] as const) {
  test(`D1 lease orders: two claims, ${disruption} and a possibly late result`, async () => {
    await resetStorage();
    for (const events of orders(["A", "B", disruption, "submit"])) await checkOrder(events);
  }, 120_000);
}
