-- migrate:up
CREATE TABLE source_revisions (
  id BIGSERIAL PRIMARY KEY,
  name TEXT,
  bundle_identifier TEXT,
  version TEXT,
  operating_system_version TEXT,
  UNIQUE (name, bundle_identifier, version, operating_system_version)
);

-- migrate:down
DROP TABLE IF EXISTS source_revisions;