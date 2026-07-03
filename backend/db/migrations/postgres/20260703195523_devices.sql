-- migrate:up
CREATE TABLE devices (
  id BIGSERIAL PRIMARY KEY,
  name TEXT,
  manufacturer TEXT,
  model TEXT,
  hardware_version TEXT,
  firmware_version TEXT,
  software_version TEXT,
  local_identifier TEXT,
  udi_device_identifier TEXT
);

-- migrate:down
DROP TABLE IF EXISTS devices;