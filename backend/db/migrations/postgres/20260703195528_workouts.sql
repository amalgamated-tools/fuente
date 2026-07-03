-- migrate:up
CREATE TABLE workouts (
  id BIGSERIAL PRIMARY KEY,
  activity_type BIGINT NOT NULL,
  duration DOUBLE PRECISION,
  total_energy_burned DOUBLE PRECISION,
  total_distance DOUBLE PRECISION,
  total_flights_climbed DOUBLE PRECISION,
  total_swimming_stroke_count DOUBLE PRECISION
);

-- migrate:down
DROP TABLE IF EXISTS workouts;