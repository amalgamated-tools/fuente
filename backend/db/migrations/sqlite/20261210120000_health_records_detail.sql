-- migrate:up
ALTER TABLE health_records ADD COLUMN detail TEXT;

-- migrate:down
ALTER TABLE health_records DROP COLUMN detail;
