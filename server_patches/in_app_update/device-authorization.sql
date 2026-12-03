CREATE TABLE IF NOT EXISTS app_device_auth_challenges (
  nonce BINARY(32) PRIMARY KEY,
  device_id BIGINT UNSIGNED NOT NULL,
  challenge_json JSON NOT NULL,
  public_key_json JSON NOT NULL,
  expires_at BIGINT UNSIGNED NOT NULL,
  KEY ix_auth_challenge_expiry (expires_at),
  FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS app_device_auth_bindings (
  device_id BIGINT UNSIGNED NOT NULL,
  team_id VARBINARY(128) NOT NULL,
  bundle_id VARBINARY(128) NOT NULL,
  channel ENUM('production', 'beta', 'owner') NOT NULL,
  key_id BINARY(32) NOT NULL,
  bound_at BIGINT UNSIGNED NOT NULL,
  PRIMARY KEY (device_id, team_id, bundle_id, channel),
  FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS app_device_auth_confirmations (
  id BINARY(32) PRIMARY KEY,
  device_id BIGINT UNSIGNED NOT NULL,
  team_id VARBINARY(128) NOT NULL,
  bundle_id VARBINARY(128) NOT NULL,
  channel ENUM('production', 'beta', 'owner') NOT NULL,
  key_id BINARY(32) NOT NULL,
  evidence ENUM('website', 'migration') NOT NULL,
  expires_at BIGINT UNSIGNED NOT NULL,
  KEY ix_auth_confirmation_expiry (expires_at),
  FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE
) ENGINE=InnoDB;
