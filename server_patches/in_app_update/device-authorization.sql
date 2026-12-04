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

CREATE TABLE IF NOT EXISTS app_device_auth_migrations (
  job_id BIGINT UNSIGNED PRIMARY KEY,
  device_id BIGINT UNSIGNED NOT NULL,
  team_id VARBINARY(128) NOT NULL,
  bundle_id VARBINARY(128) NOT NULL,
  channel ENUM('production', 'beta') NOT NULL,
  profile_sha256 BINARY(32) NOT NULL,
  key_id BINARY(32) NULL,
  claimed_at BIGINT UNSIGNED NULL,
  expires_at BIGINT UNSIGNED NOT NULL,
  KEY ix_auth_migration_expiry (expires_at),
  FOREIGN KEY (device_id) REFERENCES devices(id) ON DELETE CASCADE
) ENGINE=InnoDB;

CREATE TABLE IF NOT EXISTS app_device_auth_sessions (
  token_hash BINARY(32) PRIMARY KEY,
  team_id VARBINARY(128) NOT NULL,
  bundle_id VARBINARY(128) NOT NULL,
  channel ENUM('production', 'beta', 'owner') NOT NULL,
  key_id BINARY(32) NOT NULL,
  public_key_json JSON NOT NULL,
  udid_request_hash BINARY(32) NULL,
  device_id BIGINT UNSIGNED NULL,
  resolved_channel ENUM('production', 'beta', 'owner') NULL,
  confirmation_id BINARY(32) NULL,
  status ENUM('pending', 'confirmed', 'consumed', 'denied') NOT NULL DEFAULT 'pending',
  error_message VARCHAR(255) NULL,
  expires_at BIGINT UNSIGNED NOT NULL,
  KEY ix_auth_session_expiry (expires_at)
) ENGINE=InnoDB;

-- Run once on existing devices table if owner_testing column is absent:
-- ALTER TABLE devices ADD COLUMN owner_testing TINYINT(1) NOT NULL DEFAULT 0 AFTER beta_access;
