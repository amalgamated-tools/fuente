-- migrate:up
CREATE INDEX IF NOT EXISTS idx_health_records_workout_id
  ON health_records(workout_id);

-- migrate:down
DROP INDEX IF EXISTS idx_health_records_workout_id;
