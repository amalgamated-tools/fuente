-- migrate:up
ALTER TABLE health_records ADD COLUMN IF NOT EXISTS detail JSONB;

-- migrate:down
ALTER TABLE health_records DROP COLUMN IF EXISTS detail;
