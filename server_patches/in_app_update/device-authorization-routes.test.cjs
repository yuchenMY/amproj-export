'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const { once } = require('node:events');
const test = require('node:test');
const express = require('express');
const { registerDeviceAuthorization } = require('./device-authorization-routes');
const { challengeBytes, keyID, verifyLease } = require('./device-authorization');

test('HTTP authorization requires verified context and a fresh signature by the confirmed key', async (t) => {
  const keys = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const other = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const issuer = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const identity = { teamId: 'TEAME12345', bundleId: 'com.ayakameow.am', channel: 'production' };
  const device = { id: '23', allowed: true, registeredAt: 1600 };
  const keyId = keyID(keys.publicKey);
  const records = new Map();
  let confirmed = false;
  let locked = false;
  let binding;
  const context = () => ({ device, identity, retainedBinding: binding,
    websiteConfirmation: confirmed && { deviceId: device.id, app: identity, keyId } });
  const store = {
    context,
    async saveChallenge(challenge, publicJwk) { records.set(challenge.nonce, { challenge, publicJwk }); },
    async transaction(callback) {
      return callback({ executor: {}, context, getChallenge: async nonce => records.get(nonce),
        consumeChallenge: async nonce => records.delete(nonce),
        bindDevice: async ({ keyId }) => {
          assert.equal(locked, true);
          if (!confirmed) return false;
          confirmed = false;
          binding = { deviceId: device.id, app: identity, keyId };
          return true;
        } });
    },
  };
  const app = express();
  app.use(express.json({ limit: '8kb' }));
  registerDeviceAuthorization(app, { store, issuer: issuer.privateKey, rolloutAt: 1500, now: () => 2000,
    authenticate: async (req, executor) => {
      if (req.get('authorization') !== 'Bearer fixture-only') return null;
      if (executor) locked = true;
      return { deviceId: device.id, identity };
    } });
  const server = app.listen(0, '127.0.0.1');
  t.after(() => new Promise(resolve => server.close(resolve)));
  await once(server, 'listening');
  const url = `http://127.0.0.1:${server.address().port}/api/device-authorization`;
  async function post(path, payload, authenticated = true) {
    const headers = { 'Content-Type': 'application/json' };
    if (authenticated) headers.Authorization = 'Bearer fixture-only';
    const response = await fetch(`${url}/${path}`, { method: 'POST', headers, body: JSON.stringify(payload) });
    assert.equal(response.headers.get('cache-control'), 'no-store');
    return [response.status, await response.json()];
  }
  const request = { publicKey: keys.publicKey.export({ format: 'jwk' }), device_id: '999', teamId: 'UNTRUSTED' };
  assert.deepEqual(await post('challenge', request, false), [403, { state: 'denied' }]);
  assert.deepEqual(await post('challenge', {}), [400, { state: 'invalid_key' }]);
  assert.deepEqual(await post('challenge', request), [409, { state: 'confirm' }]);
  confirmed = true;
  assert.deepEqual(await post('challenge', { publicKey: other.publicKey.export({ format: 'jwk' }) }), [409, { state: 'confirm' }]);
  const [code, { challenge }] = await post('challenge', request);
  assert.equal(code, 200);
  assert.equal(challenge.deviceId, device.id);
  assert.equal(challenge.teamId, identity.teamId);
  const sign = privateKey => crypto.sign('sha256', challengeBytes(challenge), privateKey).toString('base64url');
  assert.deepEqual(await post('complete', { nonce: challenge.nonce, signature: sign(other.privateKey) }), [401, { state: 'invalid_proof' }]);
  const response = { nonce: challenge.nonce, signature: sign(keys.privateKey) };
  const attempts = await Promise.all([post('complete', response), post('complete', response)]);
  assert.deepEqual(attempts.map(([status]) => status).sort(), [200, 401]);
  const lease = attempts.find(([status]) => status === 200)[1].lease;
  assert.ok(verifyLease({ token: lease, keyId, identity, deviceId: device.id, publicKey: issuer.publicKey }, 2000));
  assert.equal((await post('challenge', request))[1].challenge.purpose, 'renew');
});
