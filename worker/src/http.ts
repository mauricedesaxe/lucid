export const Status = {
  ok: 200,
  created: 201,
  partialContent: 206,
  badRequest: 400,
  unauthorized: 401,
  notFound: 404,
  methodNotAllowed: 405,
  conflict: 409,
  gone: 410,
  rangeNotSatisfiable: 416,
  unprocessable: 422,
  badGateway: 502,
  unavailable: 503,
} as const;

// Granted pages and media must never sit in a shared cache, or a revoked link would keep playing.
export const noStore = "private, no-store";

export const apiHeaders = { "cache-control": "no-store" };

// The init of every owner API answer: its status, never cached.
export function apiInit(status: number = Status.ok): ResponseInit {
  return { status, headers: apiHeaders };
}
