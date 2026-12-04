'use strict';

const crypto = require('node:crypto');

const encodedID = /^[A-Za-z0-9_-]{43}$/;
const unsignedID = /^[1-9][0-9]{0,19}$/;

function readID(value) {
  if (typeof value !== 'string' || !encodedID.test(value)) return null;
  const bytes = Buffer.from(value, 'base64url');
  return bytes.toString('base64url') === value ? bytes : null;
}

function json(value) {
  return typeof value === 'string' ? JSON.parse(value) : value;
}

function scope(deviceId, identity) {
  return [deviceId, identity.teamId, identity.bundleId, identity.channel];
}

function createDeviceAuthorizationStore(db, now = () => Math.floor(Date.now() / 1000)) {
  function use(executor, lock) {
    const forUpdate = lock ? ' FOR UPDATE' : '';

    async function context({ deviceId, identity, confirmationId, ownerTesting }) {
      if (typeof deviceId !== 'string' || !unsignedID.test(deviceId) || !identity) return { device: null };
      const row = await executor.prepare(`SELECT CAST(id AS CHAR) id, allowed, beta_access,
        owner_testing, FLOOR(UNIX_TIMESTAMP(created_at)) registered_at FROM devices WHERE id = ?${forUpdate}`).get(deviceId);
      if (!row) return { device: null };
      const device = { id: row.id, allowed: Number(row.allowed) === 1, betaAllowed: Number(row.beta_access) === 1,
        ownerTesting: ownerTesting === true || Number(row.owner_testing) === 1, registeredAt: Number(row.registered_at) };
      if (!device.allowed) return { device, identity };
      const bindings = await executor.prepare(`SELECT key_id FROM app_device_auth_bindings
        WHERE device_id = ? AND team_id = ? AND bundle_id = ? AND channel = ?${forUpdate}`).get(...scope(device.id, identity));
      const retainedBinding = bindings && { deviceId, app: identity, keyId: bindings.key_id.toString('base64url') };
      const id = readID(confirmationId);
      const confirmation = id && await executor.prepare(`SELECT key_id, evidence FROM app_device_auth_confirmations
        WHERE id = ? AND device_id = ? AND team_id = ? AND bundle_id = ? AND channel = ? AND expires_at > ?${forUpdate}`)
        .get(id, ...scope(device.id, identity), now());
      const proof = confirmation && { id: confirmationId, deviceId, app: identity, keyId: confirmation.key_id.toString('base64url') };
      return { device, identity, retainedBinding,
        websiteConfirmation: confirmation?.evidence === 'website' ? proof : null,
        migrationProof: confirmation?.evidence === 'migration' ? proof : null };
    }

    return {
      executor,
      context,
      async getChallenge(nonce) {
        const id = readID(nonce);
        if (!id) return null;
        const row = await executor.prepare(`SELECT challenge_json, public_key_json
          FROM app_device_auth_challenges WHERE nonce = ?${forUpdate}`).get(id);
        return row && { challenge: json(row.challenge_json), publicJwk: json(row.public_key_json) };
      },
      async consumeChallenge(nonce, seconds) {
        const result = await executor.prepare('DELETE FROM app_device_auth_challenges WHERE nonce = ? AND expires_at > ?')
          .run(readID(nonce), seconds);
        return result.changes === 1;
      },
      async bindDevice({ device, identity, keyId, websiteConfirmation, migrationProof }) {
        const proof = [websiteConfirmation, migrationProof].find(item => item?.keyId === keyId);
        if (!proof) return false;
        const id = readID(proof.id);
        const key = readID(keyId);
        if (!id || !key) return false;
        const time = now();
        const result = await executor.prepare(`DELETE FROM app_device_auth_confirmations WHERE id = ?
          AND device_id = ? AND team_id = ? AND bundle_id = ? AND channel = ? AND key_id = ? AND expires_at > ?`)
          .run(id, ...scope(device.id, identity), key, time);
        if (result.changes !== 1) return false;
        await executor.prepare(`INSERT INTO app_device_auth_bindings (device_id, team_id, bundle_id, channel, key_id, bound_at)
          VALUES (?, ?, ?, ?, ?, ?) ON DUPLICATE KEY UPDATE key_id = ?, bound_at = ?`)
          .run(...scope(device.id, identity), key, time, key, time);
        return true;
      },
      async saveTrustedConfirmation({ deviceId, identity, keyId, evidence }) {
        const key = readID(keyId);
        if (!key || !['website', 'migration'].includes(evidence) || typeof deviceId !== 'string' || !unsignedID.test(deviceId)) {
          throw new TypeError('Invalid device confirmation context');
        }
        const id = crypto.randomBytes(32);
        await executor.prepare(`INSERT INTO app_device_auth_confirmations
          (id, device_id, team_id, bundle_id, channel, key_id, evidence, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`)
          .run(id, ...scope(deviceId, identity), key, evidence, now() + 300);
        return id.toString('base64url');
      },
      async findBindingByKey({ deviceId, identity, keyId }) {
        const key = readID(keyId);
        if (!key || typeof deviceId !== 'string' || !unsignedID.test(deviceId) || !identity) return null;
        return executor.prepare(`SELECT key_id, bound_at FROM app_device_auth_bindings
          WHERE device_id = ? AND team_id = ? AND bundle_id = ? AND channel = ? AND key_id = ?${forUpdate}`)
          .get(...scope(deviceId, identity), key);
      },
      async claimMigration({ jobId, deviceId, identity, profileSha256Hex, keyId }) {
        const key = readID(keyId);
        if (!key || !Number.isSafeInteger(jobId) || jobId <= 0 || typeof deviceId !== 'string' || !unsignedID.test(deviceId)) return { ok: false, reason: 'invalid' };
        if (typeof profileSha256Hex !== 'string' || !/^[a-f0-9]{64}$/i.test(profileSha256Hex)) return { ok: false, reason: 'invalid' };
        const profileBytes = Buffer.from(profileSha256Hex.toLowerCase(), 'hex');
        const row = await executor.prepare(`SELECT job_id, CAST(device_id AS CHAR) device_id, team_id, bundle_id, channel, profile_sha256, key_id, claimed_at, expires_at
          FROM app_device_auth_migrations WHERE job_id = ?${forUpdate}`).get(jobId);
        const time = now();
        if (!row || Number(row.expires_at) <= time) return { ok: false, reason: 'expired' };
        if (row.device_id !== deviceId || String(row.team_id) !== identity.teamId ||
            String(row.bundle_id) !== identity.bundleId || String(row.channel) !== identity.channel) {
          return { ok: false, reason: 'mismatch' };
        }
        const storedProfile = Buffer.isBuffer(row.profile_sha256) ? row.profile_sha256 : Buffer.from(row.profile_sha256 || '');
        if (storedProfile.length !== 32 || !crypto.timingSafeEqual(storedProfile, profileBytes)) {
          return { ok: false, reason: 'profile_mismatch' };
        }
        const existingBinding = await executor.prepare(`SELECT key_id FROM app_device_auth_bindings
          WHERE device_id = ? AND team_id = ? AND bundle_id = ? AND channel = ?${forUpdate}`).get(...scope(deviceId, identity));
        if (existingBinding) {
          const boundKeyId = existingBinding.key_id.toString('base64url');
          if (boundKeyId === keyId) return { ok: true, alreadyBound: true };
          return { ok: false, reason: 'already_bound_other_key' };
        }
        if (row.claimed_at !== null && row.claimed_at !== undefined) {
          // Allow the exact same device key to retry if network dropped between migrate and complete.
          const claimedKeyId = row.key_id ? row.key_id.toString('base64url') : '';
          if (claimedKeyId !== keyId) return { ok: false, reason: 'already_claimed' };
          return { ok: true, alreadyBound: false };
        }
        const updated = await executor.prepare(`UPDATE app_device_auth_migrations SET key_id = ?, claimed_at = ?
          WHERE job_id = ? AND claimed_at IS NULL`).run(key, time, jobId);
        if (updated.changes !== 1) return { ok: false, reason: 'already_claimed' };
        return { ok: true, alreadyBound: false };
      },
      async revokeDevice(deviceId) {
        if (typeof deviceId !== 'string' || !unsignedID.test(deviceId)) return;
        await executor.prepare('DELETE FROM app_device_auth_bindings WHERE device_id = ?').run(deviceId);
        await executor.prepare('DELETE FROM app_device_auth_challenges WHERE device_id = ?').run(deviceId);
        await executor.prepare('DELETE FROM app_device_auth_confirmations WHERE device_id = ?').run(deviceId);
        await executor.prepare('DELETE FROM app_device_auth_sessions WHERE device_id = ?').run(deviceId);
      },
    };
  }

  return {
    context: use(db, false).context,
    transaction: callback => db.transaction(tx => callback(use(tx, true))),
    async saveChallenge(challenge, publicJwk) {
      await db.prepare(`INSERT INTO app_device_auth_challenges
        (nonce, device_id, challenge_json, public_key_json, expires_at) VALUES (?, ?, ?, ?, ?)`)
        .run(readID(challenge.nonce), challenge.deviceId, JSON.stringify(challenge), JSON.stringify(publicJwk), challenge.expiresAt);
    },
    async saveMigrationTicket({ jobId, deviceId, identity, profileSha256Hex, ttlSeconds = 30 * 86400 }) {
      if (!Number.isSafeInteger(jobId) || jobId <= 0 || typeof deviceId !== 'string' || !unsignedID.test(deviceId) ||
          !['production', 'beta'].includes(identity?.channel) || !/^[a-f0-9]{64}$/i.test(String(profileSha256Hex || ''))) {
        throw new TypeError('Invalid migration ticket context');
      }
      const expiresAt = now() + ttlSeconds;
      await db.prepare(`INSERT INTO app_device_auth_migrations
        (job_id, device_id, team_id, bundle_id, channel, profile_sha256, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?)
        ON DUPLICATE KEY UPDATE profile_sha256 = VALUES(profile_sha256), expires_at = VALUES(expires_at)`)
        .run(jobId, ...scope(deviceId, identity), Buffer.from(profileSha256Hex.toLowerCase(), 'hex'), expiresAt);
      return expiresAt;
    },
    // Call only after server-side verification of registration or migration evidence for this key.
    async saveTrustedConfirmation(params) {
      return use(db, false).saveTrustedConfirmation(params);
    },
    async createConfirmationSession({ identity, keyId, publicJwk, ttlSeconds = 600 }) {
      const key = readID(keyId);
      if (!key || !identity) throw new TypeError('Invalid confirmation session context');
      const token = crypto.randomBytes(24).toString('hex');
      const tokenHash = crypto.createHash('sha256').update(token).digest();
      const expiresAt = now() + ttlSeconds;
      await db.prepare(`INSERT INTO app_device_auth_sessions
        (token_hash, team_id, bundle_id, channel, key_id, public_key_json, status, expires_at)
        VALUES (?, ?, ?, ?, ?, ?, 'pending', ?)`)
        .run(tokenHash, identity.teamId, identity.bundleId, identity.channel, key, JSON.stringify(publicJwk), expiresAt);
      return { token, expiresAt };
    },
    async getConfirmationSession(token) {
      if (typeof token !== 'string' || !/^[a-f0-9]{48}$/.test(token)) return null;
      const tokenHash = crypto.createHash('sha256').update(token).digest();
      const row = await db.prepare(`SELECT team_id, bundle_id, channel, key_id, public_key_json,
        CAST(device_id AS CHAR) device_id, resolved_channel, confirmation_id, status, error_message, expires_at
        FROM app_device_auth_sessions WHERE token_hash = ?`).get(tokenHash);
      if (!row || Number(row.expires_at) <= now()) return null;
      return {
        teamId: String(row.team_id),
        bundleId: String(row.bundle_id),
        channel: String(row.channel),
        keyId: row.key_id.toString('base64url'),
        publicJwk: json(row.public_key_json),
        deviceId: row.device_id || null,
        resolvedChannel: row.resolved_channel ? String(row.resolved_channel) : null,
        confirmationId: row.confirmation_id ? row.confirmation_id.toString('base64url') : null,
        status: String(row.status),
        errorMessage: row.error_message || null,
        expiresAt: Number(row.expires_at),
      };
    },
    async markSessionConfirmed({ token, deviceId, resolvedChannel, confirmationId, udidRequestHash }) {
      const tokenHash = crypto.createHash('sha256').update(token).digest();
      const confId = readID(confirmationId);
      const udidHashBytes = udidRequestHash ? Buffer.from(udidRequestHash, 'hex') : null;
      const result = await db.prepare(`UPDATE app_device_auth_sessions
        SET status = 'confirmed', device_id = ?, resolved_channel = ?, confirmation_id = ?, udid_request_hash = ?, error_message = NULL
        WHERE token_hash = ? AND status = 'pending' AND expires_at > ?`)
        .run(deviceId, resolvedChannel, confId, udidHashBytes, tokenHash, now());
      return result.changes === 1;
    },
    async markSessionDenied({ token, errorMessage }) {
      const tokenHash = crypto.createHash('sha256').update(token).digest();
      await db.prepare(`UPDATE app_device_auth_sessions SET status = 'denied', error_message = ?
        WHERE token_hash = ? AND status = 'pending'`).run(String(errorMessage || '设备无权限').slice(0, 255), tokenHash);
    },
    async revokeDevice(deviceId) {
      return db.transaction(tx => use(tx, true).revokeDevice(String(deviceId)));
    },
    async purgeExpired() {
      const time = now();
      await db.prepare('DELETE FROM app_device_auth_challenges WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
      await db.prepare('DELETE FROM app_device_auth_confirmations WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
      await db.prepare('DELETE FROM app_device_auth_migrations WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
      await db.prepare('DELETE FROM app_device_auth_sessions WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
    },
  };
}

module.exports = { createDeviceAuthorizationStore };
