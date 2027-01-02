import { applyD1Migrations } from "cloudflare:test";
import { env } from "cloudflare:workers";

// Its SHA-256 is OWNER_TOKEN_SHA256 in vitest.config.ts.
export const ownerToken = "lucid-test-owner-token-00000000000000000000";

export async function resetStorage(): Promise<void> {
  await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
  await env.DB.batch([env.DB.prepare("DELETE FROM grants"), env.DB.prepare("DELETE FROM revisions"), env.DB.prepare("DELETE FROM captures")]);
  const listed = await env.MEDIA.list();
  if (listed.objects.length > 0) await env.MEDIA.delete(listed.objects.map((o) => o.key));
}

export const mp4 = { httpMetadata: { contentType: "video/mp4" } };
