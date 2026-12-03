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
        FLOOR(UNIX_TIMESTAMP(created_at)) registered_at FROM devices WHERE id = ?${forUpdate}`).get(deviceId);
      if (!row) return { device: null };
      const device = { id: row.id, allowed: Number(row.allowed) === 1, betaAllowed: Number(row.beta_access) === 1,
        ownerTesting: ownerTesting === true, registeredAt: Number(row.registered_at) };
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
    // Call only after server-side verification of registration or migration evidence for this key.
    async saveTrustedConfirmation({ deviceId, identity, keyId, evidence }) {
      const key = readID(keyId);
      if (!key || !['website', 'migration'].includes(evidence) || typeof deviceId !== 'string' || !unsignedID.test(deviceId)) {
        throw new TypeError('Invalid device confirmation context');
      }
      const id = crypto.randomBytes(32);
      await db.prepare(`INSERT INTO app_device_auth_confirmations
        (id, device_id, team_id, bundle_id, channel, key_id, evidence, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`)
        .run(id, ...scope(deviceId, identity), key, evidence, now() + 300);
      return id.toString('base64url');
    },
    async purgeExpired() {
      const time = now();
      await db.prepare('DELETE FROM app_device_auth_challenges WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
      await db.prepare('DELETE FROM app_device_auth_confirmations WHERE expires_at <= ? ORDER BY expires_at LIMIT 1000').run(time);
    },
  };
}

module.exports = { createDeviceAuthorizationStore };
