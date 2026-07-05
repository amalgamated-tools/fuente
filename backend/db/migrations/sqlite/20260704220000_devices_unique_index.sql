-- migrate:up
CREATE UNIQUE INDEX idx_devices_unique
  ON devices(name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier);

-- migrate:down
DROP INDEX IF EXISTS idx_devices_unique;
