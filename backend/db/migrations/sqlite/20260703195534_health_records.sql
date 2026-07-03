-- migrate:up
CREATE TABLE health_records (
  id INTEGER PRIMARY KEY AUTOINCREMENT,

  type TEXT NOT NULL,
  value REAL,
  unit TEXT,

  timestamp TEXT,
  uuid TEXT NOT NULL UNIQUE,

  start_date TEXT,
  end_date TEXT,

  source_revision_id INTEGER REFERENCES source_revisions(id),
  device_id INTEGER REFERENCES devices(id),

  metadata TEXT NOT NULL DEFAULT '{}',

  count INTEGER,

  workout_id INTEGER REFERENCES workouts(id),

  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,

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


-- migrate:down
DROP TABLE IF EXISTS health_records;