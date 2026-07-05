-- migrate:up
UPDATE devices SET
  name = COALESCE(name, ''),
  manufacturer = COALESCE(manufacturer, ''),
  model = COALESCE(model, ''),
  hardware_version = COALESCE(hardware_version, ''),
  firmware_version = COALESCE(firmware_version, ''),
  software_version = COALESCE(software_version, ''),
  local_identifier = COALESCE(local_identifier, ''),
  udi_device_identifier = COALESCE(udi_device_identifier, '')
WHERE name IS NULL
   OR manufacturer IS NULL
   OR model IS NULL
   OR hardware_version IS NULL
   OR firmware_version IS NULL
   OR software_version IS NULL
   OR local_identifier IS NULL
   OR udi_device_identifier IS NULL;

DELETE FROM devices
WHERE id NOT IN (
  SELECT MIN(id) FROM devices
  GROUP BY name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier
);

CREATE UNIQUE INDEX idx_devices_unique
  ON devices(name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier);

-- migrate:down
DROP INDEX IF EXISTS idx_devices_unique;
