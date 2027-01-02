import { z } from "zod";
import { type OwnerRequest, type Route, notFoundBody, notFoundInit, readBody } from "../api";
import { Status, apiInit } from "../http";
import { TokenBytes, bearer, randomToken, recordId, sha256Hex } from "../tokens";
import { passesSetup } from "./check";

const empty = z.strictObject({});

const hostsPath = /^\/api\/processing\/hosts$/;

const revokePath = /^\/api\/processing\/hosts\/([^/]+)\/revoke$/;

async function authorize({ env, request }: OwnerRequest): Promise<Response> {
  const body = await readBody(request, empty);
  if (body instanceof Response) return body;
  const id = randomToken(TokenBytes.record);
  const token = randomToken(TokenBytes.secret);
  await env.DB.prepare("INSERT INTO subscription_hosts (id, token_hash, created_at) VALUES (?1, ?2, ?3)").bind(id, await sha256Hex(token), new Date().toISOString()).run();
  return Response.json({ id, token }, apiInit(Status.created));
}

const hostInfo = z.strictObject({ id: recordId, createdAt: z.iso.datetime() });

async function listHosts({ env }: OwnerRequest): Promise<Response> {
  const rows = await env.DB.prepare("SELECT id, created_at AS createdAt FROM subscription_hosts ORDER BY created_at, id").all();
  return Response.json({ hosts: z.array(hostInfo).parse(rows.results) }, apiInit());
}

async function revoke({ env, request, params: [id] }: OwnerRequest): Promise<Response> {
  if (!recordId.safeParse(id).success) return Response.json(notFoundBody, notFoundInit);
  const body = await readBody(request, empty);
  if (body instanceof Response) return body;
  const [removed] = await env.DB.batch([
    env.DB.prepare("DELETE FROM subscription_hosts WHERE id = ?1").bind(id),
    env.DB.prepare(
      `UPDATE processing_jobs SET state = 'pending_mcp', lease_host = NULL, lease_hash = NULL, lease_until = NULL, updated_at = ?2
       WHERE state = 'leased_mcp' AND lease_host = ?1`,
    ).bind(id, new Date().toISOString()),
  ]);
  if (!removed?.meta.changes) return Response.json(notFoundBody, notFoundInit);
  return Response.json({ id, revoked: true }, apiInit());
}

export const hostRoutes: Route[] = [
  { method: "GET", path: hostsPath, handle: listHosts },
  { method: "POST", path: hostsPath, handle: authorize },
  { method: "POST", path: revokePath, handle: revoke },
];

export async function hostOf(request: Request, db: D1Database): Promise<string | undefined> {
  const token = bearer.safeParse(request.headers.get("authorization"));
  if (!token.success) return undefined;
  const row = await db.prepare("SELECT id FROM subscription_hosts WHERE token_hash = ?1").bind(await sha256Hex(token.data)).first();
  return row === null ? undefined : z.object({ id: recordId }).parse(row).id;
}

export const subscriptionModel = z.enum(["gpt-6.3-astra", "gemini-4-carbon-medium"]);

export type SubscriptionModel = z.infer<typeof subscriptionModel>;

export function capability(model: SubscriptionModel): "codex" | "gemini" {
  return model === "gpt-6.3-astra" ? "codex" : "gemini";
}

export const setupAnswer = z.strictObject({ model: subscriptionModel, speech: z.string().max(4000), image: z.string().max(4000) });

export async function checkHost(db: D1Database, host: string, answer: z.infer<typeof setupAnswer>): Promise<boolean> {
  const passed = passesSetup(answer.speech, answer.image);
  const updated = await db.prepare(`UPDATE subscription_hosts SET ${capability(answer.model)} = ?2 WHERE id = ?1`).bind(host, passed ? 1 : 0).run();
  return passed && updated.meta.changes === 1;
}
