'use strict';

const assert = require('node:assert/strict');
const crypto = require('node:crypto');
const test = require('node:test');
const auth = require('./device-authorization');
const { createDeviceAuthorizationFlow } = require('./device-authorization-flow');

const deviceKeys = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
const otherKeys = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
const issuer = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
const keyId = auth.keyID(deviceKeys.publicKey);
const identity = { teamId: 'TEAME12345', bundleId: 'com.ayakameow.am', channel: 'production' };
const device = { id: 'device-17', allowed: true, registeredAt: 1100 };
const ctx = { device, identity, provenKeyId: keyId, rolloutAt: 1500 };
const binding = { deviceId: device.id, app: identity, keyId };

test('registered devices can migrate silently only with verified proof for their key', () => {
  assert.equal(auth.activationDecision(ctx), 'confirm');
  assert.equal(auth.activationDecision({ ...ctx, migrationProof: binding }), 'activate');
  assert.equal(auth.activationDecision({ ...ctx, migrationProof: binding, provenKeyId: auth.keyID(otherKeys.publicKey) }), 'confirm');
  assert.equal(auth.activationDecision({ ...ctx, migrationProof: binding, device: { ...device, registeredAt: 1500 } }), 'confirm');
});

test('a newly confirmed device is prompted once, including after a key or app identity change', () => {
  const context = { ...ctx, device: { ...device, registeredAt: 1600 } };
  assert.equal(auth.activationDecision(context), 'confirm');
  assert.equal(auth.activationDecision({ ...context, websiteConfirmation: binding }), 'activate');
  assert.equal(auth.activationDecision({ ...context, retainedBinding: binding }), 'renew');
  assert.equal(auth.activationDecision({ ...context, retainedBinding: binding, identity: { ...identity, teamId: 'NEWTEAM000' } }), 'confirm');
  assert.equal(auth.activationDecision({ ...context, retainedBinding: binding, provenKeyId: undefined }), 'confirm');
});

test('revocation, beta access and owner testing are enforced even if a binding exists', () => {
  assert.equal(auth.activationDecision({ ...ctx, retainedBinding: binding, device: { ...device, allowed: false } }), 'denied');
  assert.equal(auth.activationDecision({ ...ctx, identity: { ...identity, channel: 'beta' } }), 'denied');
  const owner = { ...identity, channel: 'owner' };
  assert.equal(auth.activationDecision({ ...ctx, identity: owner }), 'denied');
  const ownerDevice = { ...device, ownerTesting: true };
  const ownerBinding = { ...binding, app: owner };
  assert.equal(auth.activationDecision({ ...ctx, identity: owner, device: ownerDevice, migrationProof: ownerBinding }), 'confirm');
  assert.equal(auth.activationDecision({ ...ctx, identity: owner, device: ownerDevice, websiteConfirmation: ownerBinding }), 'activate');
});

test('copied, expired, or replayed proof cannot bind a second device', async () => {
  const challenge = auth.newChallenge({ deviceId: device.id, identity, keyId, purpose: 'activate' }, 2000);
  const signature = crypto.sign('sha256', auth.challengeBytes(challenge), deviceKeys.privateKey).toString('base64url');
  const publicKey = auth.p256PublicKey(deviceKeys.publicKey.export({ format: 'jwk' }));
  const unused = new Set([challenge.nonce]);
  const consume = async (nonce) => unused.delete(nonce);
  const request = { challenge, publicKey, signature, consume };
  assert.equal(await auth.verifyDeviceProof({ ...request, publicKey: otherKeys.publicKey }, 2010), false);
  assert.equal(await auth.verifyDeviceProof({ ...request, challenge: { ...challenge, deviceId: 'copy' } }, 2010), false);
  assert.equal(await auth.verifyDeviceProof(request, 2120), false);
  assert.equal(await auth.verifyDeviceProof(request, 2010), true);
  assert.equal(await auth.verifyDeviceProof(request, 2010), false);
});

test('the signed offline lease expires after 24 hours and is scoped to device, key and host', () => {
  const token = auth.issueLease({ device, identity, keyId, privateKey: issuer.privateKey }, 2000);
  const ctx = { token, deviceId: device.id, identity, keyId, publicKey: issuer.publicKey };
  assert.equal(auth.verifyLease(ctx, 2000).deviceId, device.id);
  assert.equal(auth.verifyLease(ctx, 88400), null);
  assert.equal(auth.verifyLease({ ...ctx, keyId: auth.keyID(otherKeys.publicKey) }, 2010), null);
  assert.equal(auth.verifyLease({ ...ctx, identity: { ...identity, bundleId: 'example.other' } }, 2010), null);
  assert.equal(auth.verifyLease({ ...ctx, publicKey: otherKeys.publicKey }, 2010), null);
  assert.equal(auth.verifyLease({ ...ctx, token: token.replace(/(\.[^.])[^.]/, '$1_') }, 2010), null);
  assert.throws(() => auth.issueLease({ device: { ...device, allowed: false }, identity, keyId, privateKey: issuer.privateKey }, 2000));
});

test('authorization flow refuses copied proof, rechecks revocation, and only then issues a lease', async () => {
  const challenges = new Map();
  let currentDevice = device;
  let retainedBinding;
  let migrationProof = binding;
  const current = () => ({ ...ctx, device: currentDevice, retainedBinding, migrationProof });
  const store = {
    async saveChallenge(challenge, publicJwk) { challenges.set(challenge.nonce, { challenge, publicJwk }); },
    async transaction(fn) {
      return fn({ getChallenge: async (nonce) => challenges.get(nonce),
        consumeChallenge: async (nonce) => challenges.delete(nonce),
        bindDevice: async ({ device, identity, keyId }) => {
          if (!migrationProof) return false;
          retainedBinding = { deviceId: device.id, app: identity, keyId };
          migrationProof = undefined;
          return true;
        } });
    }
  };
  const flow = createDeviceAuthorizationFlow({ store, issuer: issuer.privateKey, rolloutAt: 1500, now: () => 2000 });
  const jwk = deviceKeys.publicKey.export({ format: 'jwk' });
  const wrongJwk = otherKeys.publicKey.export({ format: 'jwk' });
  assert.deepEqual(await flow.begin(current(), wrongJwk), { state: 'confirm' });
  const start = await flow.begin(current(), jwk);
  assert.equal(start.state, 'challenge');
  const { nonce } = start.challenge;
  const sign = (key) => crypto.sign('sha256', auth.challengeBytes(start.challenge), key).toString('base64url');
  assert.deepEqual(await flow.complete(nonce, sign(otherKeys.privateKey), current), { state: 'invalid_proof' });
  currentDevice = { ...device, allowed: false };
  assert.deepEqual(await flow.complete(nonce, sign(deviceKeys.privateKey), current), { state: 'denied' });
  currentDevice = device;
  const result = await flow.complete(nonce, sign(deviceKeys.privateKey), current);
  assert.equal(result.state, 'authorized');
  assert.equal(auth.verifyLease({ token: result.lease, keyId, identity, deviceId: device.id, publicKey: issuer.publicKey }, 2001).keyId, keyId);
  assert.deepEqual(await flow.complete(nonce, sign(deviceKeys.privateKey), current), { state: 'invalid_proof' });
  const renewal = await flow.begin(current(), jwk);
  assert.equal(renewal.challenge.purpose, 'renew');
});
