-- migrate:up
CREATE TABLE health_records (
  id BIGSERIAL PRIMARY KEY,


  type TEXT NOT NULL,
  value DOUBLE PRECISION,
  unit TEXT,

  timestamp TIMESTAMPTZ,
  uuid TEXT NOT NULL UNIQUE,

  start_date TIMESTAMPTZ,
  end_date TIMESTAMPTZ,

  source_revision_id BIGINT REFERENCES source_revisions(id),
  device_id BIGINT REFERENCES devices(id),

  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,

  count BIGINT,

  workout_id BIGINT REFERENCES workouts(id),

  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),

  CHECK (
    end_date IS NULL OR start_date IS NULL OR end_date >= start_date
  )
);

CREATE INDEX idx_health_records_type
  ON health_records(type);

CREATE INDEX idx_health_records_start_date
  ON health_records(start_date);

CREATE INDEX idx_health_records_end_date
  ON health_records(end_date);

CREATE INDEX idx_health_records_timestamp
  ON health_records(timestamp);

CREATE INDEX idx_health_records_metadata_gin
  ON health_records USING GIN (metadata);

-- migrate:down
DROP TABLE IF EXISTS health_records;