export const Status = {
  ok: 200,
  created: 201,
  partialContent: 206,
  badRequest: 400,
  unauthorized: 401,
  notFound: 404,
  methodNotAllowed: 405,
  conflict: 409,
  rangeNotSatisfiable: 416,
} as const;

// Granted pages and media must never sit in a shared cache, or a revoked link would keep playing.
export const noStore = "private, no-store";

export const apiHeaders = { "cache-control": "no-store" };
