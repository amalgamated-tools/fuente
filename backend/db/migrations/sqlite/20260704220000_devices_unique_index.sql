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

-- Repoint health_records at the surviving device row for each normalized
-- group before deleting duplicates, so the FK on device_id is never violated.
UPDATE health_records
SET device_id = (
  SELECT MIN(d2.id)
  FROM devices d2, devices d
  WHERE d.id = health_records.device_id
    AND d2.name = d.name
    AND d2.manufacturer = d.manufacturer
    AND d2.model = d.model
    AND d2.hardware_version = d.hardware_version
    AND d2.firmware_version = d.firmware_version
    AND d2.software_version = d.software_version
    AND d2.local_identifier = d.local_identifier
    AND d2.udi_device_identifier = d.udi_device_identifier
)
WHERE device_id IS NOT NULL;

DELETE FROM devices
WHERE id NOT IN (
  SELECT MIN(id) FROM devices
  GROUP BY name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier
);

CREATE UNIQUE INDEX idx_devices_unique
  ON devices(name, manufacturer, model, hardware_version, firmware_version, software_version, local_identifier, udi_device_identifier);

-- migrate:down
DROP INDEX IF EXISTS idx_devices_unique;
