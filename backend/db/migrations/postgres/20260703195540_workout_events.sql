-- migrate:up
CREATE TABLE workout_events (
  id BIGSERIAL PRIMARY KEY,
  workout_id BIGINT NOT NULL REFERENCES workouts(id) ON DELETE CASCADE,
  type BIGINT NOT NULL,
  start_date TIMESTAMPTZ,
  end_date TIMESTAMPTZ,
  CHECK (
    end_date IS NULL OR start_date IS NULL OR end_date >= start_date
  )
);
CREATE INDEX idx_workout_events_workout_id
  ON workout_events(workout_id);

-- migrate:down
DROP TABLE IF EXISTS workout_events;