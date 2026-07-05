-- migrate:up
UPDATE devices SET
  name = COALESCE(name, ''),
  manufacturer = COALESCE(manufacturer, ''),
  model = COALESCE(model, ''),
  hardware_version = COALESCE(hardware_version, ''),
  firmware_version = COALESCE(firmware_version, ''),
  software_version = COALESCE(software_version, ''),
  local_identifier = COALESCE(local_identifier, ''),
  udi_device_identifier = COALESCE(udi_device_identifier, '');

CREATE UNIQUE INDEX idx_devices_unique
  ON devices(name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier);

-- migrate:down
DROP INDEX IF EXISTS idx_devices_unique;
