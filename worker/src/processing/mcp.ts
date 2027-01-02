import { z } from "zod";
import { Status, apiHeaders, apiInit } from "../http";
import { subscriptionSamples } from "./check";
import { checkHost, hostOf, setupAnswer } from "./hosts";
import { claimArgs, claimJob, leaseMinutes, listPending, readArgs, readInput, stopArgs, stopJob, submitArgs, submitResults } from "./leases";

// Stateless Streamable HTTP, JSON responses only. A host credential is never a job credential.
const versions = ["2025-11-25", "2025-06-18", "2025-03-26"] as const;

const protocol = z.enum(versions);

const id = z.union([z.string(), z.number().int()]);

const message = z.object({ jsonrpc: z.literal("2.0"), id: id.optional(), method: z.string(), params: z.unknown().optional() });

const initialize = z.object({ protocolVersion: z.string(), capabilities: z.object({}), clientInfo: z.object({ name: z.string(), version: z.string() }) });

const toolCall = z.object({ name: z.string(), arguments: z.unknown().default({}) });

const empty = z.strictObject({});

const accepted = 202;

const forbidden = 403;

const errors = {
  parse: { code: -32700, message: "Expected JSON" },
  request: { code: -32600, message: "Invalid JSON-RPC message" },
  method: { code: -32601, message: "Method not found" },
  params: { code: -32602, message: "Invalid method parameters" },
  internal: { code: -32603, message: "Processing unavailable" },
};

type Context = { env: Cloudflare.Env; host: string };

type Tool<T extends z.ZodType> = {
  description: string;
  schema: T;
  run: (context: Context, args: z.infer<T>) => Promise<object | undefined>;
};

function tool<T extends z.ZodType>(name: string, { description, schema, run }: Tool<T>) {
  return {
    name,
    description,
    schema,
    async invoke(context: Context, args: unknown) {
      const checked = schema.safeParse(args);
      if (!checked.success) return failure("Invalid tool arguments or result format.");
      const result = await run(context, checked.data);
      if (result === undefined) return failure("Check the host, model, job lease and revision. No change was made.");
      return { structuredContent: result, content: [{ type: "text", text: JSON.stringify(result) }] };
    },
  };
}

function failure(text: string) {
  return { isError: true, content: [{ type: "text", text }] };
}

const tools = [
  tool("setup_samples", {
    description: "Get the setup audio (M4A) and picture (PNG), base64 encoded.",
    schema: empty,
    run: async () => subscriptionSamples(),
  }),
  tool("check_model", {
    description: "Check this model's verbatim setup speech and image description before claiming.",
    schema: setupAnswer,
    run: async ({ env, host }, args) => await checkHost(env.DB, host, args) ? { passed: true } : undefined,
  }),
  tool("list_pending", {
    description: "List up to 50 pending_mcp jobs, including expired leases, oldest first.",
    schema: empty,
    run: ({ env }) => listPending(env.DB),
  }),
  tool("claim_job", {
    description: `Lease one pending job for ${leaseMinutes} minutes. Keep its jobToken private.`,
    schema: claimArgs,
    run: ({ env, host }, args) => claimJob(env.DB, host, args),
  }),
  tool("read_input", {
    description: "Read public marks and sheet layout (context), or a base64 audio or keyframes chunk from byte offset.",
    schema: readArgs,
    run: ({ env, host }, args) => readInput(env, host, args),
  }),
  tool("submit_results", {
    description: "Store all three validated results for the leased revision together.",
    schema: submitArgs,
    run: ({ env, host }, args) => submitResults(env.DB, host, args),
  }),
  tool("stop_job", {
    description: "Report a processing failure and release the lease for owner retry.",
    schema: stopArgs,
    run: ({ env, host }, args) => stopJob(env.DB, host, args),
  }),
];

function error(id: string | number | null, kind: keyof typeof errors) {
  const status = kind === "parse" || kind === "request" ? Status.badRequest : Status.ok;
  return Response.json({ jsonrpc: "2.0", id, error: errors[kind] }, apiInit(status));
}

async function dispatch(context: Context, rpc: z.infer<typeof message>): Promise<Response> {
  const { id, method, params } = rpc;
  if (id === undefined) return new Response(null, apiInit(accepted));
  const reply = (result: object) => Response.json({ jsonrpc: "2.0", id, result }, apiInit());
  switch (method) {
    case "initialize": {
      const init = initialize.safeParse(params);
      if (!init.success) return error(id, "params");
      const version = protocol.safeParse(init.data.protocolVersion);
      return reply({ protocolVersion: version.success ? version.data : versions[0], capabilities: { tools: {} }, serverInfo: { name: "lucid", version: "1" } });
    }
    case "ping":
      return reply({});
    case "tools/list":
      return reply({ tools: tools.map(({ name, description, schema }) => ({ name, description, inputSchema: z.toJSONSchema(schema, { io: "input" }) })) });
    case "tools/call": {
      const call = toolCall.safeParse(params);
      const chosen = call.success && tools.find((t) => t.name === call.data.name);
      if (!chosen || !call.success) return error(id, "params");
      return reply(await chosen.invoke(context, call.data.arguments));
    }
    default:
      return error(id, "method");
  }
}

export async function serveMcp(request: Request, env: Cloudflare.Env): Promise<Response> {
  const origin = request.headers.get("origin");
  if (origin !== null && origin !== new URL(request.url).origin) return new Response(null, apiInit(forbidden));
  if (request.method !== "POST") return new Response(null, { status: Status.methodNotAllowed, headers: { ...apiHeaders, allow: "POST" } });
  const host = await hostOf(request, env.DB);
  if (!host) return new Response(null, { status: Status.unauthorized, headers: { ...apiHeaders, "www-authenticate": "Bearer" } });
  const version = request.headers.get("mcp-protocol-version");
  if (version && !protocol.safeParse(version).success) return new Response(null, apiInit(Status.badRequest));
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return error(null, "parse");
  }
  const rpc = message.safeParse(body);
  if (!rpc.success) return error(null, "request");
  try {
    return await dispatch({ env, host }, rpc.data);
  } catch {
    return error(rpc.data.id ?? null, "internal");
  }
}
