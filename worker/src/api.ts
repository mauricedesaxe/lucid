import { z } from "zod";
import { captureRow } from "./db";
import { Status, apiInit } from "./http";
import { recordId } from "./tokens";

// What every owner API route shares: its request, its not-found answer and body validation.

export type OwnerRequest = { request: Request; env: Cloudflare.Env; params: string[] };

export type Route = { method: "GET" | "POST"; path: RegExp; handle: (owner: OwnerRequest) => Promise<Response> };

export const notFoundBody = { error: "Not found" };

export const notFoundInit = apiInit(Status.notFound);

export async function readBody<T extends z.ZodType>(request: Request, schema: T): Promise<z.infer<T> | Response> {
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return Response.json({ error: "The body must be JSON" }, apiInit(Status.badRequest));
  }
  const parsed = await schema.safeParseAsync(body);
  if (parsed.success) return parsed.data;
  return Response.json({ error: z.prettifyError(parsed.error) }, apiInit(Status.badRequest));
}

export const revisionNumber = z.coerce.number().int().positive().max(Number.MAX_SAFE_INTEGER);

export async function findCapture(env: Cloudflare.Env, id: string) {
  if (!recordId.safeParse(id).success) return undefined;
  const row = await env.DB.prepare("SELECT * FROM captures WHERE id = ?1").bind(id).first();
  return row === null ? undefined : captureRow.parse(row);
}
