declare namespace Cloudflare {
  interface Env {
    DB: D1Database;
    MEDIA: R2Bucket;
    // Hex SHA-256 of the owner token, set as a Worker secret. Unset refuses every owner request.
    OWNER_TOKEN_SHA256?: string;
  }
}
