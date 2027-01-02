declare namespace Cloudflare {
  interface Env {
    DB: D1Database;
    MEDIA: R2Bucket;
    // Hex SHA-256 of the owner token, set as a Worker secret. Unset refuses every owner request.
    OWNER_TOKEN_SHA256?: string;
    // R2's S3 API, for the multipart uploads the binding cannot sign. The bucket is a var in
    // wrangler.jsonc; the account id and key pair are Worker secrets. Any unset refuses uploads.
    R2_BUCKET?: string;
    R2_ACCOUNT_ID?: string;
    R2_ACCESS_KEY_ID?: string;
    R2_SECRET_ACCESS_KEY?: string;
    // Route A: one Workflow instance per completed revision.
    PROCESSING: Workflow<import("./processing/jobs").RunParams>;
    // Base64 of 32 random bytes, set as a Worker secret: the AES-GCM key that seals the model
    // endpoint's API key in D1. Unset refuses processing setup.
    PROCESSING_SEAL_KEY?: string;
  }
}
