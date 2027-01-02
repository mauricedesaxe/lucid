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
          // R2's S3 API, answered in tests by test/s3-stand-in.ts.
          R2_ACCOUNT_ID: "00000000000000000000000000000000",
          R2_ACCESS_KEY_ID: "test-access-key",
          R2_SECRET_ACCESS_KEY: "test-secret-key",
          // 32 bytes, base64: seals the model endpoint's API key (src/processing/settings.ts).
          PROCESSING_SEAL_KEY: "bHVjaWQtdGVzdC1zZWFsLWtleS0wMDAwMDAwMDAwMDA=",
          TEST_MIGRATIONS: await readD1Migrations("./migrations"),
        },
      },
    }),
  ],
  test: { testTimeout: testTimeoutMs },
}));
