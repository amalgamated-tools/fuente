-- migrate:up
CREATE TABLE workout_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  workout_id INTEGER NOT NULL REFERENCES workouts(id) ON DELETE CASCADE,
  type INTEGER NOT NULL,
  start_date TEXT,
  end_date TEXT,
  CHECK (
    end_date IS NULL OR start_date IS NULL OR end_date >= start_date
  )
);

CREATE INDEX idx_workout_events_workout_id
  ON workout_events(workout_id);

-- migrate:down
DROP TABLE IF EXISTS workout_events;