-- Resumable multipart uploads of a capture revision's files straight into R2
-- (spec section 4.1), and the files each revision holds once uploaded.

CREATE TABLE uploads (
  id TEXT PRIMARY KEY,
  capture_id TEXT NOT NULL REFERENCES captures (id),
  revision INTEGER NOT NULL,
  -- Which of the revision's files: rendition, audio, keyframes or annotations.
  file TEXT NOT NULL,
  -- Derived from the capture, revision and file; never a name the client sent.
  object_key TEXT NOT NULL,
  -- R2's own id for the multipart upload.
  r2_upload_id TEXT NOT NULL,
  size INTEGER NOT NULL,
  part_size INTEGER NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('open', 'completed', 'aborted', 'expired', 'refused')),
  created_at TEXT NOT NULL,
  finished_at TEXT
);

-- At most one open upload of each file of a revision.
CREATE UNIQUE INDEX one_open_upload ON uploads (capture_id, revision, file) WHERE state = 'open';

CREATE TABLE revision_files (
  capture_id TEXT NOT NULL REFERENCES captures (id),
  revision INTEGER NOT NULL,
  file TEXT NOT NULL,
  object_key TEXT NOT NULL,
  content_type TEXT NOT NULL,
  size INTEGER NOT NULL,
  -- R2's etag when the upload completed.
  etag TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (capture_id, revision, file)
);
