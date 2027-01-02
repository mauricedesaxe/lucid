import { cloudflareTest, readD1Migrations } from "@cloudflare/vitest-plugin";
import { defineConfig } from "vitest/config";

// SHA-256 of the test owner token in test/fixtures.ts.
const testOwnerTokenHash = "0d4b119cd33d9d601d23e45c6d66b855313570744936dee03a7521fab900d424";

// The shared CI runner runs this suite many times slower than a laptop; a state of
// the bounded access check needs more than vitest's 5 s default there.
const testTimeoutMs = 30_000;

export default defineConfig(async () => ({
  plugins: [
    cloudflareTest({
      wrangler: { configPath: "./wrangler.jsonc" },
      miniflare: {
        bindings: {
          OWNER_TOKEN_SHA256: testOwnerTokenHash,
          TEST_MIGRATIONS: await readD1Migrations("./migrations"),
        },
      },
    }),
  ],
  test: { testTimeout: testTimeoutMs },
}));
