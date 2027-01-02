CREATE TABLE subscription_hosts (
  id TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL,
  codex INTEGER NOT NULL DEFAULT 0,
  gemini INTEGER NOT NULL DEFAULT 0
);

-- Replace the state constraint, preserving existing Route A runs, results and tombstones.
CREATE TABLE processing_jobs_next (
  capture_id TEXT NOT NULL REFERENCES captures (id),
  revision INTEGER NOT NULL,
  run_id TEXT NOT NULL UNIQUE,
  state TEXT NOT NULL CHECK (state IN ('queued', 'running', 'done', 'failed', 'offline', 'over_cap', 'unconfigured',
    'superseded', 'deleted', 'pending_mcp', 'leased_mcp', 'silent', 'unsupported')),
  reason TEXT,
  keyframes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  route TEXT NOT NULL DEFAULT 'a' CHECK (route IN ('a', 'b')),
  lease_host TEXT,
  lease_hash TEXT,
  lease_until INTEGER,
  PRIMARY KEY (capture_id, revision)
);
INSERT INTO processing_jobs_next (capture_id, revision, run_id, state, reason, keyframes, created_at, updated_at)
  SELECT capture_id, revision, run_id, state, reason, keyframes, created_at, updated_at FROM processing_jobs;
DROP TABLE IF EXISTS processing_jobs;
ALTER TABLE processing_jobs_next RENAME TO processing_jobs;
CREATE INDEX subscription_queue ON processing_jobs (route, state, created_at);
