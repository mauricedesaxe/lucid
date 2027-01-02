-- Route A processing (spec section 4.2): the owner's model endpoint, the day's spend against its
-- cap, one job per completed revision and the validated result of each operation. The derived
-- text itself goes to Minerva later; these rows are the job state and its latest results.

CREATE TABLE processing_settings (
  -- One row: this Worker's single owner has one processing model.
  id INTEGER PRIMARY KEY CHECK (id = 1),
  endpoint TEXT NOT NULL,
  model TEXT NOT NULL,
  -- The endpoint's API key, sealed with AES-GCM under the PROCESSING_SEAL_KEY Worker secret.
  sealed_key TEXT NOT NULL,
  -- USD per million tokens, used to count each call against the daily cap.
  input_usd_per_mtok REAL NOT NULL,
  output_usd_per_mtok REAL NOT NULL,
  daily_cap_micros INTEGER NOT NULL,
  -- When the model passed the speech and image test calls (decision 11).
  checked_at TEXT NOT NULL
);

CREATE TABLE processing_spend (
  -- UTC date, YYYY-MM-DD.
  day TEXT PRIMARY KEY,
  -- Millionths of a USD reserved or spent that day.
  micros INTEGER NOT NULL
);

CREATE TABLE processing_jobs (
  capture_id TEXT NOT NULL REFERENCES captures (id),
  revision INTEGER NOT NULL,
  -- The current run; a retry replaces it, and results from any other run are refused.
  run_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('queued', 'running', 'done', 'failed', 'offline', 'over_cap', 'unconfigured', 'superseded', 'deleted')),
  reason TEXT,
  -- The keyframe sheet's layout and times, as the Mac sent them when completing the revision.
  keyframes TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  PRIMARY KEY (capture_id, revision)
);

CREATE TABLE processing_results (
  capture_id TEXT NOT NULL REFERENCES captures (id),
  revision INTEGER NOT NULL,
  operation TEXT NOT NULL CHECK (operation IN ('transcript', 'images', 'summary')),
  -- The run that produced it; only the job's current run, while live, may add one.
  run_id TEXT NOT NULL,
  -- The validated result as JSON.
  result TEXT NOT NULL,
  model TEXT NOT NULL,
  cost_micros INTEGER NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (capture_id, revision, operation)
);
