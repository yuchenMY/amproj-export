'use strict';

const { activationDecision, keyID, p256PublicKey, newChallenge, verifyDeviceProof, issueLease } = require('./device-authorization');

// The website/signing adapter derives this context from authenticated server records.
// It must recheck the device and signing job inside the completion transaction.
function createDeviceAuthorizationFlow({ store, issuer, rolloutAt, now = () => Math.floor(Date.now() / 1000) }) {
  async function begin(context, publicJwk) {
    const key = p256PublicKey(publicJwk);
    const keyId = keyID(key);
    const decision = activationDecision({ ...context, provenKeyId: keyId, rolloutAt });
    if (decision === 'denied' || decision === 'confirm') return { state: decision };
    const challenge = newChallenge({ deviceId: context.device.id, identity: context.identity, keyId, purpose: decision }, now());
    await store.saveChallenge(challenge, key.export({ format: 'jwk' }));
    return { state: 'challenge', challenge };
  }

  async function complete(nonce, signature, loadContext) {
    if (typeof nonce !== 'string' || !/^[A-Za-z0-9_-]{43}$/.test(nonce)) return { state: 'invalid_proof' };
    return store.transaction(async (tx) => {
      const record = await tx.getChallenge(nonce);
      if (!record) return { state: 'invalid_proof' };
      const { challenge } = record;
      const context = await loadContext(tx);
      const { device, identity } = context;
      if (device?.id !== challenge.deviceId || identity?.teamId !== challenge.teamId ||
          identity?.bundleId !== challenge.bundleId || identity?.channel !== challenge.channel) {
        return { state: 'invalid_proof' };
      }
      const decision = activationDecision({ ...context, provenKeyId: challenge.keyId, rolloutAt });
      if (decision === 'denied' || decision === 'confirm') return { state: decision };
      // A concurrent identical activation may become a renewal. A revoked binding cannot reactivate
      // on a renewal challenge, even if the browser still has an earlier registration context.
      if (challenge.purpose === 'renew' && decision !== 'renew') return { state: 'confirm' };
      const clock = now();
      const verified = await verifyDeviceProof({ challenge, publicKey: p256PublicKey(record.publicJwk), signature,
        consume: (unusedNonce, time) => tx.consumeChallenge(unusedNonce, time) }, clock);
      if (!verified) return { state: 'invalid_proof' };
      if (decision === 'activate') {
        // Persist the proven key and consume the trusted, one-time website or migration proof together.
        const activated = await tx.bindDevice({ device, identity, keyId: challenge.keyId,
          websiteConfirmation: context.websiteConfirmation, migrationProof: context.migrationProof });
        if (!activated) return { state: 'confirm' };
      }
      return { state: 'authorized', lease: issueLease({ device, identity, keyId: challenge.keyId, privateKey: issuer }, clock) };
    });
  }

  return { begin, complete };
}

module.exports = { createDeviceAuthorizationFlow };
