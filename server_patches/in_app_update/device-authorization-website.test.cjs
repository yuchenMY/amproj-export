'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { once } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const express = require('express');
const { challengeBytes, keyID, verifyLease } = require('./device-authorization');
const {
  prepareDeviceAuthForSignJob,
  registerWebsiteDeviceAuthorization,
} = require('./device-authorization-website');
const { integrateDeviceAuth } = require('./integrate-device-auth.cjs');

function sha256Hex(value) {
  return crypto.createHash('sha256').update(value).digest('hex');
}

function createFakeDb() {
  const devices = new Map();
  const udidRequests = new Map();
  const signJobs = new Map();
  const profiles = new Map();
  const certs = new Map();
  const bindings = new Map();
  const challenges = new Map();
  const confirmations = new Map();
  const migrations = new Map();
  const sessions = new Map();

  function bindingKey(deviceId, teamId, bundleId, channel) {
    return `${deviceId}|${teamId}|${bundleId}|${channel}`;
  }

  function prepare(sql) {
    const normalized = sql.replace(/\s+/g, ' ').trim();
    return {
      async get(...params) {
        if (normalized.startsWith('SELECT allowed, beta_access, FLOOR(UNIX_TIMESTAMP(created_at)) AS registered_at FROM devices WHERE id = ?')) {
          const d = devices.get(String(params[0]));
          return d ? { allowed: d.allowed, beta_access: d.beta_access, registered_at: d.registered_at } : undefined;
        }
        if (normalized.startsWith('SELECT CAST(id AS CHAR) id, allowed, beta_access, owner_testing, FLOOR(UNIX_TIMESTAMP(created_at)) registered_at FROM devices WHERE id = ?')) {
          const d = devices.get(String(params[0]));
          return d ? { id: String(d.id), allowed: d.allowed, beta_access: d.beta_access, owner_testing: d.owner_testing || 0, registered_at: d.registered_at } : undefined;
        }
        if (normalized.startsWith('SELECT id, allowed, beta_access, owner_testing FROM devices WHERE id = ?')) {
          const d = devices.get(String(params[0]));
          return d ? { id: d.id, allowed: d.allowed, beta_access: d.beta_access, owner_testing: d.owner_testing || 0 } : undefined;
        }
        if (normalized.startsWith('SELECT * FROM devices WHERE udid = ?')) {
          for (const d of devices.values()) if (d.udid === params[0]) return d;
          return undefined;
        }
        if (normalized.startsWith('SELECT * FROM udid_requests WHERE token_hash = ?')) {
          return udidRequests.get(params[0]);
        }
        if (normalized.startsWith('SELECT p.team_id AS profile_team, c.team_id AS cert_team FROM devices d')) {
          const d = devices.get(String(params[0]));
          if (!d) return undefined;
          const p = profiles.get(d.profile_id);
          const c = certs.get(d.certificate_id);
          return { profile_team: p?.team_id || null, cert_team: c?.team_id || null };
        }
        if (normalized.startsWith('SELECT p.team_id FROM sign_jobs j')) {
          const [deviceId, teamId] = params;
          for (const j of signJobs.values()) {
            const p = profiles.get(j.profile_id);
            if (String(j.device_id) === String(deviceId) && j.status === 'succeeded' && p?.team_id === teamId) {
              return { team_id: p.team_id };
            }
          }
          return undefined;
        }
        if (normalized.startsWith('SELECT key_id FROM app_device_auth_bindings WHERE device_id = ?')) {
          const b = bindings.get(bindingKey(...params.slice(0, 4)));
          return b ? { key_id: b.key_id } : undefined;
        }
        if (normalized.startsWith('SELECT key_id, evidence FROM app_device_auth_confirmations WHERE id = ?')) {
          const [idBuf, deviceId, teamId, bundleId, channel, now] = params;
          const c = confirmations.get(idBuf.toString('hex'));
          if (!c || c.device_id !== String(deviceId) || c.team_id !== teamId || c.bundle_id !== bundleId || c.channel !== channel || c.expires_at <= now) return undefined;
          return { key_id: c.key_id, evidence: c.evidence };
        }
        if (normalized.startsWith('SELECT challenge_json, public_key_json FROM app_device_auth_challenges WHERE nonce = ?')) {
          return challenges.get(params[0].toString('hex'));
        }
        if (normalized.startsWith('SELECT job_id, CAST(device_id AS CHAR) device_id, team_id, bundle_id, channel, profile_sha256, key_id, claimed_at, expires_at FROM app_device_auth_migrations WHERE job_id = ?')) {
          return migrations.get(Number(params[0]));
        }
        if (normalized.startsWith('SELECT team_id, bundle_id, channel, key_id, public_key_json, CAST(device_id AS CHAR) device_id, resolved_channel, confirmation_id, status, error_message, expires_at FROM app_device_auth_sessions WHERE token_hash = ?')) {
          return sessions.get(params[0].toString('hex'));
        }
        throw new Error(`Unhandled GET SQL: ${normalized}`);
      },
      async run(...params) {
        if (normalized.startsWith('INSERT INTO app_device_auth_challenges')) {
          const [nonce, deviceId, challengeJson, publicKeyJson, expiresAt] = params;
          challenges.set(nonce.toString('hex'), { device_id: String(deviceId), challenge_json: challengeJson, public_key_json: publicKeyJson, expires_at: expiresAt });
          return { changes: 1 };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_challenges WHERE nonce = ? AND expires_at > ?')) {
          const [nonce, now] = params;
          const key = nonce.toString('hex');
          const row = challenges.get(key);
          if (!row || row.expires_at <= now) return { changes: 0 };
          challenges.delete(key);
          return { changes: 1 };
        }
        if (normalized.startsWith('INSERT INTO app_device_auth_confirmations')) {
          const [id, deviceId, teamId, bundleId, channel, keyId, evidence, expiresAt] = params;
          confirmations.set(id.toString('hex'), { id, device_id: String(deviceId), team_id: teamId, bundle_id: bundleId, channel, key_id: keyId, evidence, expires_at: expiresAt });
          return { changes: 1 };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_confirmations WHERE id = ?')) {
          const [id, deviceId, teamId, bundleId, channel, keyId, now] = params;
          const hex = id.toString('hex');
          const c = confirmations.get(hex);
          if (!c || c.device_id !== String(deviceId) || c.team_id !== teamId || c.bundle_id !== bundleId ||
              c.channel !== channel || !c.key_id.equals(keyId) || c.expires_at <= now) return { changes: 0 };
          confirmations.delete(hex);
          return { changes: 1 };
        }
        if (normalized.startsWith('INSERT INTO app_device_auth_bindings')) {
          const [deviceId, teamId, bundleId, channel, keyId, boundAt] = params;
          bindings.set(bindingKey(deviceId, teamId, bundleId, channel), { device_id: String(deviceId), team_id: teamId, bundle_id: bundleId, channel, key_id: keyId, bound_at: boundAt });
          return { changes: 1 };
        }
        if (normalized.startsWith('INSERT INTO app_device_auth_migrations')) {
          const [jobId, deviceId, teamId, bundleId, channel, profileSha256, expiresAt] = params;
          migrations.set(Number(jobId), { job_id: Number(jobId), device_id: String(deviceId), team_id: teamId, bundle_id: bundleId, channel, profile_sha256: profileSha256, key_id: null, claimed_at: null, expires_at: expiresAt });
          return { changes: 1 };
        }
        if (normalized.startsWith('UPDATE app_device_auth_migrations SET key_id = ?, claimed_at = ? WHERE job_id = ? AND claimed_at IS NULL')) {
          const [keyId, claimedAt, jobId] = params;
          const row = migrations.get(Number(jobId));
          if (!row || row.claimed_at !== null) return { changes: 0 };
          row.key_id = keyId;
          row.claimed_at = claimedAt;
          return { changes: 1 };
        }
        if (normalized.startsWith('INSERT INTO app_device_auth_sessions')) {
          const [tokenHash, teamId, bundleId, channel, keyId, publicKeyJson, expiresAt] = params;
          sessions.set(tokenHash.toString('hex'), {
            team_id: teamId, bundle_id: bundleId, channel, key_id: keyId, public_key_json: publicKeyJson,
            device_id: null, resolved_channel: null, confirmation_id: null, udid_request_hash: null,
            status: 'pending', error_message: null, expires_at: expiresAt,
          });
          return { changes: 1 };
        }
        if (normalized.startsWith("UPDATE app_device_auth_sessions SET status = 'confirmed'")) {
          const [deviceId, resolvedChannel, confId, udidHash, tokenHash, now] = params;
          const row = sessions.get(tokenHash.toString('hex'));
          if (!row || row.status !== 'pending' || row.expires_at <= now) return { changes: 0 };
          row.status = 'confirmed';
          row.device_id = String(deviceId);
          row.resolved_channel = resolvedChannel;
          row.confirmation_id = confId;
          row.udid_request_hash = udidHash;
          row.error_message = null;
          return { changes: 1 };
        }
        if (normalized.startsWith("UPDATE app_device_auth_sessions SET status = 'denied'")) {
          const [errorMessage, tokenHash] = params;
          const row = sessions.get(tokenHash.toString('hex'));
          if (row && row.status === 'pending') { row.status = 'denied'; row.error_message = errorMessage; }
          return { changes: 1 };
        }
        if (normalized.startsWith('UPDATE devices SET owner_testing = ? WHERE id = ?')) {
          const [val, id] = params;
          const d = devices.get(String(id));
          if (!d) return { changes: 0 };
          d.owner_testing = val;
          return { changes: 1 };
        }
        if (normalized.startsWith('UPDATE devices SET allowed = 0 WHERE id = ?')) {
          const d = devices.get(String(params[0]));
          if (!d) return { changes: 0 };
          d.allowed = 0;
          return { changes: 1 };
        }
        if (normalized.startsWith("DELETE FROM app_device_auth_bindings WHERE device_id = ? AND channel = 'owner'")) {
          let changes = 0;
          for (const [k, v] of bindings.entries()) if (v.device_id === String(params[0]) && v.channel === 'owner') { bindings.delete(k); changes++; }
          return { changes };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_bindings WHERE device_id = ?')) {
          for (const [k, v] of bindings.entries()) if (v.device_id === String(params[0])) bindings.delete(k);
          return { changes: 1 };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_challenges WHERE device_id = ?')) {
          for (const [k, v] of challenges.entries()) if (v.device_id === String(params[0])) challenges.delete(k);
          return { changes: 1 };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_confirmations WHERE device_id = ?')) {
          for (const [k, v] of confirmations.entries()) if (v.device_id === String(params[0])) confirmations.delete(k);
          return { changes: 1 };
        }
        if (normalized.startsWith('DELETE FROM app_device_auth_sessions WHERE device_id = ?')) {
          for (const [k, v] of sessions.entries()) if (v.device_id === String(params[0])) sessions.delete(k);
          return { changes: 1 };
        }
        throw new Error(`Unhandled RUN SQL: ${normalized}`);
      },
    };
  }

  return {
    devices, udidRequests, signJobs, profiles, certs, bindings, migrations, sessions,
    prepare,
    async transaction(cb) { return cb({ prepare }); },
  };
}

test('pre-rollout old device migrates silently, blocks copied IPA/different key, and silently renews', async (t) => {
  const db = createFakeDb();
  const issuer = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const oldDeviceKey = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const pirateDeviceKey = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const profileBytes = Buffer.from('APPLE-SIGNED-MOBILEPROVISION-FOR-OLD-USER-101');
  const profileSha256 = sha256Hex(profileBytes);

  db.profiles.set(1, { id: 1, team_id: 'TEAMOLD001' });
  db.certs.set(1, { id: 1, team_id: 'TEAMOLD001' });
  db.devices.set('101', { id: '101', udid: '00008110-OLDUSER', allowed: 1, beta_access: 0, owner_testing: 0, registered_at: 1000, profile_id: 1, certificate_id: 1 });
  const config = { encryptionKey: 'super-secret-website-signing-key-2026' };
  const rolloutAt = 2000;
  let currentTime = 2500;

  // 1. Sign job injects migrationTicket ONLY for pre-rollout device
  const authMeta = await prepareDeviceAuthForSignJob({
    db, config,
    job: { id: 501, device_id: 101, channel: 'production', profile_team_id: 'TEAMOLD001' },
    targetBundleId: 'com.ayakameow.am',
    profileBuffer: profileBytes,
    rolloutAt,
    now: () => currentTime,
  });
  assert.ok(authMeta.migrationTicket, 'pre-rollout old device receives a migration ticket');

  const app = express();
  app.use(express.json());
  registerWebsiteDeviceAuthorization(app, {
    db, config, issuerPrivateKey: issuer.privateKey, rolloutAt,
    hashToken: sha256Hex, publicBase: () => 'https://am.ayakameow.cn',
    requireAdmin: (req, _res, next) => { req.admin = { admin_id: 1 }; next(); },
    requireCsrf: (_req, _res, next) => next(),
    now: () => currentTime,
  });
  const server = app.listen(0, '127.0.0.1');
  t.after(() => new Promise((r) => server.close(r)));
  await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;

  async function post(p, body) {
    const res = await fetch(`${base}${p}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    return [res.status, await res.json()];
  }

  // 2. Pirate re-signs IPA with different profile -> profileSha256 mismatch -> rejected!
  const [mismatchStatus, mismatchBody] = await post('/api/device-authorization/migrate', {
    migrationTicket: authMeta.migrationTicket,
    profileSha256: sha256Hex('PIRATE-PROFILE'),
    publicKey: pirateDeviceKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(mismatchStatus, 409);
  assert.equal(mismatchBody.reason, 'profile_mismatch');

  // 3. Legitimate old device silently migrates (zero popup!)
  const [migStatus, migBody] = await post('/api/device-authorization/migrate', {
    migrationTicket: authMeta.migrationTicket,
    profileSha256,
    publicKey: oldDeviceKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(migStatus, 200);
  assert.equal(migBody.state, 'challenge');
  assert.ok(migBody.confirmationId);

  const sig = crypto.sign('sha256', challengeBytes(migBody.challenge), oldDeviceKey.privateKey).toString('base64url');
  const [compStatus, compBody] = await post('/api/device-authorization/complete', {
    nonce: migBody.challenge.nonce,
    signature: sig,
    deviceId: '101',
    teamId: 'TEAMOLD001',
    bundleId: 'com.ayakameow.am',
    channel: 'production',
    confirmationId: migBody.confirmationId,
  });
  assert.equal(compStatus, 200);
  assert.equal(compBody.state, 'authorized');
  const leaseClaims = verifyLease({
    token: compBody.lease,
    deviceId: '101',
    identity: { teamId: 'TEAMOLD001', bundleId: 'com.ayakameow.am', channel: 'production' },
    keyId: keyID(oldDeviceKey.publicKey),
    publicKey: issuer.publicKey,
  }, currentTime);
  assert.ok(leaseClaims);

  // 4. Pirate steals same IPA & profileSha256 after real user activated -> blocked (already bound to real user's key!)
  const [replayStatus, replayBody] = await post('/api/device-authorization/migrate', {
    migrationTicket: authMeta.migrationTicket,
    profileSha256,
    publicKey: pirateDeviceKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(replayStatus, 409);
  assert.equal(replayBody.reason, 'already_bound_other_key');

  // 5. Real user silently renews 12 hours later without popup
  currentTime += 12 * 3600;
  const [renStatus, renBody] = await post('/api/device-authorization/challenge', {
    deviceId: '101', teamId: 'TEAMOLD001', bundleId: 'com.ayakameow.am', channel: 'production',
    publicKey: oldDeviceKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(renStatus, 200);
  assert.equal(renBody.challenge.purpose, 'renew');
  const renSig = crypto.sign('sha256', challengeBytes(renBody.challenge), oldDeviceKey.privateKey).toString('base64url');
  const [renCompStatus, renCompBody] = await post('/api/device-authorization/complete', {
    nonce: renBody.challenge.nonce, signature: renSig,
    deviceId: '101', teamId: 'TEAMOLD001', bundleId: 'com.ayakameow.am', channel: 'production',
  });
  assert.equal(renCompStatus, 200);
  assert.equal(renCompBody.state, 'authorized');

  // 6. Admin revokes device -> next renewal is denied
  const [revStatus] = await post('/api/admin/devices/101/revoke-auth', { disableDevice: true });
  assert.equal(revStatus, 200);
  const [afterRevStatus, afterRevBody] = await post('/api/device-authorization/challenge', {
    deviceId: '101', teamId: 'TEAMOLD001', bundleId: 'com.ayakameow.am', channel: 'production',
    publicKey: oldDeviceKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(afterRevStatus, 403);
  assert.equal(afterRevBody.state, 'denied');
});

test('new device requires website confirmation, rejects foreign cert re-sign, allows owner LCSign testing', async (t) => {
  const db = createFakeDb();
  const issuer = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const newUserKey = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const ownerKey = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const config = { encryptionKey: 'super-secret-website-signing-key-2026' };
  const rolloutAt = 2000;
  const now = () => 3000;

  db.profiles.set(2, { id: 2, team_id: 'TEAMNEW002' });
  db.certs.set(2, { id: 2, team_id: 'TEAMNEW002' });
  db.devices.set('202', { id: '202', udid: '00008110-NEWUSER', allowed: 1, beta_access: 0, owner_testing: 0, registered_at: 2500, profile_id: 2, certificate_id: 2 });
  db.devices.set('303', { id: '303', udid: '00008110-OWNER', allowed: 1, beta_access: 1, owner_testing: 1, registered_at: 1000, profile_id: 2, certificate_id: 2 });

  const newUserUdidToken = 'a'.repeat(48);
  const ownerUdidToken = 'b'.repeat(48);
  db.udidRequests.set(sha256Hex(newUserUdidToken), { status: 'completed', udid: '00008110-NEWUSER' });
  db.udidRequests.set(sha256Hex(ownerUdidToken), { status: 'completed', udid: '00008110-OWNER' });

  // New device does NOT receive a migrationTicket at sign time!
  const newMeta = await prepareDeviceAuthForSignJob({
    db, config,
    job: { id: 502, device_id: 202, channel: 'production', profile_team_id: 'TEAMNEW002' },
    targetBundleId: 'com.ayakameow.am',
    profileBuffer: Buffer.from('PROFILE-202'),
    rolloutAt,
    now,
  });
  assert.equal(newMeta.migrationTicket, undefined);

  const app = express();
  app.use(express.json());
  registerWebsiteDeviceAuthorization(app, {
    db, config, issuerPrivateKey: issuer.privateKey, rolloutAt,
    hashToken: sha256Hex, publicBase: () => 'https://am.ayakameow.cn',
    now,
  });
  const server = app.listen(0, '127.0.0.1');
  t.after(() => new Promise((r) => server.close(r)));
  await once(server, 'listening');
  const base = `http://127.0.0.1:${server.address().port}`;

  async function post(p, body) {
    const res = await fetch(`${base}${p}`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    return [res.status, await res.json()];
  }

  // Case 1: New user with foreign cert (copied dylib / third-party sign) -> rejected at confirm!
  const [badSessStatus, badSess] = await post('/api/device-authorization/session', {
    teamId: 'FOREIGN999', bundleId: 'com.ayakameow.am', channel: 'production',
    publicKey: newUserKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(badSessStatus, 200);
  const [badConfirmStatus, badConfirmBody] = await post(`/api/device-authorization/session/${badSess.sessionToken}/confirm`, {
    websiteSession: newUserUdidToken,
  });
  assert.equal(badConfirmStatus, 403);
  assert.match(badConfirmBody.error, /签名证书/);

  // Case 2: New user with genuine website TeamID -> confirms once -> receives 24h Lease!
  const [okSessStatus, okSess] = await post('/api/device-authorization/session', {
    teamId: 'TEAMNEW002', bundleId: 'com.ayakameow.am', channel: 'production',
    publicKey: newUserKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(okSessStatus, 200);
  const pageRes = await fetch(`${base}/authorize-device/${okSess.sessionToken}`);
  assert.equal(pageRes.status, 200);
  assert.match(await pageRes.text(), /确认这台设备/);

  const [okConfirmStatus, okConfirmBody] = await post(`/api/device-authorization/session/${okSess.sessionToken}/confirm`, {
    websiteSession: newUserUdidToken,
  });
  assert.equal(okConfirmStatus, 200);
  assert.equal(okConfirmBody.channel, 'production');

  const [chalStatus, chalBody] = await post('/api/device-authorization/challenge', {
    deviceId: okConfirmBody.deviceId, teamId: 'TEAMNEW002', bundleId: 'com.ayakameow.am',
    channel: okConfirmBody.channel, confirmationId: okConfirmBody.confirmationId,
    publicKey: newUserKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(chalStatus, 200);
  const sig = crypto.sign('sha256', challengeBytes(chalBody.challenge), newUserKey.privateKey).toString('base64url');
  const [doneStatus, doneBody] = await post('/api/device-authorization/complete', {
    nonce: chalBody.challenge.nonce, signature: sig,
    deviceId: okConfirmBody.deviceId, teamId: 'TEAMNEW002', bundleId: 'com.ayakameow.am',
    channel: okConfirmBody.channel, confirmationId: okConfirmBody.confirmationId,
  });
  assert.equal(doneStatus, 200);
  assert.ok(verifyLease({
    token: doneBody.lease, deviceId: '202',
    identity: { teamId: 'TEAMNEW002', bundleId: 'com.ayakameow.am', channel: 'production' },
    keyId: keyID(newUserKey.publicKey), publicKey: issuer.publicKey,
  }, 3000));

  // Case 3: Owner using personal LCSign cert (different TeamID) with owner_testing=1 -> elevated to channel='owner' & authorized!
  const [ownerSessStatus, ownerSess] = await post('/api/device-authorization/session', {
    teamId: 'LCSIGN8888', bundleId: 'com.ayakameow.am', channel: 'production',
    publicKey: ownerKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(ownerSessStatus, 200);
  const [ownerConfirmStatus, ownerConfirmBody] = await post(`/api/device-authorization/session/${ownerSess.sessionToken}/confirm`, {
    websiteSession: ownerUdidToken,
  });
  assert.equal(ownerConfirmStatus, 200);
  assert.equal(ownerConfirmBody.channel, 'owner');

  const [oChalStatus, oChalBody] = await post('/api/device-authorization/challenge', {
    deviceId: ownerConfirmBody.deviceId, teamId: 'LCSIGN8888', bundleId: 'com.ayakameow.am',
    channel: 'owner', confirmationId: ownerConfirmBody.confirmationId,
    publicKey: ownerKey.publicKey.export({ format: 'jwk' }),
  });
  assert.equal(oChalStatus, 200);
  const oSig = crypto.sign('sha256', challengeBytes(oChalBody.challenge), ownerKey.privateKey).toString('base64url');
  const [oDoneStatus, oDoneBody] = await post('/api/device-authorization/complete', {
    nonce: oChalBody.challenge.nonce, signature: oSig,
    deviceId: ownerConfirmBody.deviceId, teamId: 'LCSIGN8888', bundleId: 'com.ayakameow.am',
    channel: 'owner', confirmationId: ownerConfirmBody.confirmationId,
  });
  assert.equal(oDoneStatus, 200);
  assert.ok(verifyLease({
    token: oDoneBody.lease, deviceId: '303',
    identity: { teamId: 'LCSIGN8888', bundleId: 'com.ayakameow.am', channel: 'owner' },
    keyId: keyID(ownerKey.publicKey), publicKey: issuer.publicKey,
  }, 3000));
});

test('integrate-device-auth cleanly patches staged live server.js and signer.js once', () => {
  const liveServer = path.resolve(__dirname, '../../../artifacts/in_app_update_20261126/library-staged/server.js');
  const liveSigner = path.resolve(__dirname, '../../../artifacts/in_app_update_20261126/staged/signer.js');
  if (!fs.existsSync(liveServer) || !fs.existsSync(liveSigner)) return;
  const result = integrateDeviceAuth(fs.readFileSync(liveServer, 'utf8'), fs.readFileSync(liveSigner, 'utf8'));
  assert.match(result.server, /registerWebsiteDeviceAuthorization/);
  assert.match(result.server, /ensureDeviceAuthSchema/);
  assert.match(result.signer, /prepareDeviceAuthForSignJob/);
  assert.throws(() => integrateDeviceAuth(result.server, result.signer), /anchor changed or already applied/);
});
