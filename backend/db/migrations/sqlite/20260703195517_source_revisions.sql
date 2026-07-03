-- migrate:up
CREATE TABLE source_revisions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL DEFAULT '',
  bundle_identifier TEXT NOT NULL DEFAULT '',
  version TEXT NOT NULL DEFAULT '',
  operating_system_version TEXT NOT NULL DEFAULT '',
  UNIQUE (name, bundle_identifier, version, operating_system_version)
);

-- migrate:down
DROP TABLE IF EXISTS source_revisions;