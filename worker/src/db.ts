import { z } from "zod";

// Every row read from D1 goes through one of these schemas.

export const captureRow = z.object({
  id: z.string(),
  title: z.string(),
  description: z.string(),
  approved_revision: z.number().int().nullable(),
  created_at: z.string(),
});

export const revisionRow = z.object({
  number: z.number().int(),
  object_key: z.string(),
  content_type: z.string(),
  size: z.number().int().nonnegative(),
  etag: z.string(),
  created_at: z.string(),
});

export const grantRow = z.object({
  id: z.string(),
  capture_id: z.string(),
  created_at: z.string(),
  revoked_at: z.string().nullable(),
});

// What a guest may see through a grant: the capture's approved revision.
export const sharedRevision = z.object({
  title: z.string(),
  description: z.string(),
  object_key: z.string(),
  content_type: z.string(),
  size: z.number().int().nonnegative(),
  etag: z.string(),
});

export type SharedRevision = z.infer<typeof sharedRevision>;

// One query, so the grant, the approval and the revision are read together.
export async function findSharedRevision(db: D1Database, tokenHash: string): Promise<SharedRevision | undefined> {
  const row = await db
    .prepare(
      `SELECT c.title, c.description, r.object_key, r.content_type, r.size, r.etag
       FROM grants g
       JOIN captures c ON c.id = g.capture_id
       JOIN revisions r ON r.capture_id = c.id AND r.number = c.approved_revision
       WHERE g.token_hash = ?1 AND g.revoked_at IS NULL`,
    )
    .bind(tokenHash)
    .first();
  return row === null ? undefined : sharedRevision.parse(row);
}
