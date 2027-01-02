-- Thin share-link state (spec section 4.1): which captures exist, the revisions
-- of each one's rendition in R2, and the revocable grants that share them.
-- Search and the library itself live in Minerva, never here.

CREATE TABLE captures (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  description TEXT NOT NULL,
  -- The revision guests see; NULL until the owner approves one.
  approved_revision INTEGER,
  created_at TEXT NOT NULL
);

CREATE TABLE revisions (
  capture_id TEXT NOT NULL REFERENCES captures (id),
  number INTEGER NOT NULL,
  object_key TEXT NOT NULL,
  content_type TEXT NOT NULL,
  size INTEGER NOT NULL,
  -- R2's etag when the revision was registered: a replaced object is never served.
  etag TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (capture_id, number)
);

CREATE TABLE grants (
  id TEXT PRIMARY KEY,
  -- SHA-256 of the secret in the link; the link itself is never stored.
  token_hash TEXT NOT NULL UNIQUE,
  capture_id TEXT NOT NULL REFERENCES captures (id),
  created_at TEXT NOT NULL,
  revoked_at TEXT
);

CREATE INDEX grants_by_capture ON grants (capture_id);
