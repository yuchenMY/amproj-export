'use strict';

const crypto = require('node:crypto');

const LEASE_SECONDS = 24 * 60 * 60;
const CHALLENGE_SECONDS = 120;
const ID = /^[A-Za-z0-9._:-]{1,128}$/;
const KEY_ID = /^[A-Za-z0-9_-]{43}$/;
const B64 = /^[A-Za-z0-9_-]+$/;

function matches(value, pattern) {
  return typeof value === 'string' && pattern.test(value);
}

function appIdentity(value) {
  return value && matches(value.teamId, ID) && matches(value.bundleId, ID) &&
    ['production', 'beta', 'owner'].includes(value.channel);
}

function sameApp(left, right) {
  return appIdentity(left) && appIdentity(right) &&
    left.teamId === right.teamId && left.bundleId === right.bundleId && left.channel === right.channel;
}

function allowed(device, identity) {
  return device?.allowed === true && appIdentity(identity) &&
    (identity.channel !== 'beta' || device.betaAllowed === true) &&
    (identity.channel !== 'owner' || device.ownerTesting === true);
}

// Both verified contexts must come from server-side records, never request JSON.
function activationDecision({ device, identity, provenKeyId, retainedBinding, websiteConfirmation, migrationProof, rolloutAt }) {
  if (!allowed(device, identity)) return 'denied';
  if (!matches(provenKeyId, KEY_ID)) return 'confirm';
  const confirmedHere = (proof) => proof?.deviceId === device.id && proof.keyId === provenKeyId && sameApp(proof.app, identity);
  if (confirmedHere(retainedBinding)) return 'renew';
  if (confirmedHere(websiteConfirmation)) return 'activate';
  if (identity.channel !== 'owner' && Number.isFinite(device.registeredAt) && Number.isFinite(rolloutAt) &&
      device.registeredAt < rolloutAt && confirmedHere(migrationProof)) return 'activate';
  return 'confirm';
}

function p256PublicKey(jwk) {
  if (!jwk || jwk.kty !== 'EC' || jwk.crv !== 'P-256' || !matches(jwk.x, KEY_ID) || !matches(jwk.y, KEY_ID) || 'd' in jwk) {
    throw new TypeError('Expected a P-256 public key');
  }
  return crypto.createPublicKey({ format: 'jwk', key: { kty: 'EC', crv: 'P-256', x: jwk.x, y: jwk.y } });
}

function keyID(key) {
  return crypto.createHash('sha256').update(key.export({ type: 'spki', format: 'der' })).digest('base64url');
}

function newChallenge({ deviceId, identity, keyId, purpose }, now = Math.floor(Date.now() / 1000)) {
  if (!matches(deviceId, ID) || !appIdentity(identity) || !matches(keyId, KEY_ID) || !['activate', 'renew'].includes(purpose)) {
    throw new TypeError('Invalid device challenge context');
  }
  return { nonce: crypto.randomBytes(32).toString('base64url'), purpose, deviceId,
    teamId: identity.teamId, bundleId: identity.bundleId, channel: identity.channel, keyId, expiresAt: now + CHALLENGE_SECONDS };
}

function challengeBytes(challenge) {
  return Buffer.from(['meow-device-proof-v1', challenge.purpose, challenge.nonce, challenge.deviceId,
    challenge.teamId, challenge.bundleId, challenge.channel, challenge.keyId, String(challenge.expiresAt)].join('\n'), 'utf8');
}

// The caller supplies a stored challenge and atomically consumes it only after signature verification.
async function verifyDeviceProof({ challenge, publicKey, signature, consume }, now = Math.floor(Date.now() / 1000)) {
  if (!challenge || !Number.isSafeInteger(challenge.expiresAt) || challenge.expiresAt <= now ||
      challenge.expiresAt > now + CHALLENGE_SECONDS || typeof signature !== 'string' ||
      signature.length > 112 || !B64.test(signature)) return false;
  if (keyID(publicKey) !== challenge.keyId ||
      !crypto.verify('sha256', challengeBytes(challenge), publicKey, Buffer.from(signature, 'base64url'))) return false;
  return (await consume(challenge.nonce, now)) === true;
}

function issueLease({ device, identity, keyId, privateKey }, now = Math.floor(Date.now() / 1000)) {
  if (!allowed(device, identity) || !matches(device.id, ID) || !matches(keyId, KEY_ID) || !Number.isSafeInteger(now) ||
      privateKey?.asymmetricKeyType !== 'ec' || privateKey.asymmetricKeyDetails?.namedCurve !== 'prime256v1') {
    throw new TypeError('Invalid device lease context');
  }
  const claims = { v: 1, aud: 'cat-am-ios', deviceId: device.id, teamId: identity.teamId,
    bundleId: identity.bundleId, channel: identity.channel, keyId, issuedAt: now, expiresAt: now + LEASE_SECONDS };
  const payload = Buffer.from(JSON.stringify(claims)).toString('base64url');
  const message = `meow-device-lease-v1.${payload}`;
  return `${message}.${crypto.sign('sha256', Buffer.from(message), privateKey).toString('base64url')}`;
}

function verifyLease({ token, deviceId, identity, keyId, publicKey }, now = Math.floor(Date.now() / 1000)) {
  if (typeof token !== 'string' || token.length > 2048 || !appIdentity(identity) ||
      !matches(deviceId, ID) || !matches(keyId, KEY_ID) || publicKey?.asymmetricKeyType !== 'ec' ||
      publicKey.asymmetricKeyDetails?.namedCurve !== 'prime256v1') return null;
  const [prefix, payload, signature, extra] = token.split('.');
  if (extra !== undefined || prefix !== 'meow-device-lease-v1' || !payload || !signature ||
      !B64.test(payload) || !B64.test(signature)) return null;
  if (!crypto.verify('sha256', Buffer.from(`${prefix}.${payload}`), publicKey, Buffer.from(signature, 'base64url'))) return null;
  try {
    const claims = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
    return claims.v === 1 && claims.aud === 'cat-am-ios' && claims.deviceId === deviceId &&
      claims.keyId === keyId && sameApp(claims, identity) && Number.isSafeInteger(claims.issuedAt) &&
      Number.isSafeInteger(claims.expiresAt) && claims.issuedAt <= now && claims.expiresAt > now &&
      claims.expiresAt - claims.issuedAt === LEASE_SECONDS ? claims : null;
  } catch (_) {
    return null;
  }
}

module.exports = { activationDecision, p256PublicKey, keyID, newChallenge, challengeBytes, verifyDeviceProof, issueLease, verifyLease };
