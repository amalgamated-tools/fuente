-- migrate:up
CREATE TABLE workouts (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  activity_type INTEGER NOT NULL,
  duration REAL,
  total_energy_burned REAL,
  total_distance REAL,
  total_flights_climbed REAL,
  total_swimming_stroke_count REAL
);

-- migrate:down
DROP TABLE IF EXISTS workouts;