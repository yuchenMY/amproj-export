'use strict';

const { createDeviceAuthorizationFlow } = require('./device-authorization-flow');
const { p256PublicKey } = require('./device-authorization');

// authenticate must verify the current installation or persisted key binding using
// server records. An update token or client-supplied team/device fields are insufficient.
function registerDeviceAuthorization(app, { store, issuer, rolloutAt, authenticate, now }) {
  if (!Number.isSafeInteger(rolloutAt) || rolloutAt <= 0 || typeof authenticate !== 'function' ||
      issuer?.type !== 'private' || issuer.asymmetricKeyDetails?.namedCurve !== 'prime256v1') {
    throw new TypeError('Device authorization requires a trusted installation adapter and an issuer key');
  }
  const flow = createDeviceAuthorizationFlow({ store, issuer, rolloutAt, now });
  const base = '/api/device-authorization';
  const status = { challenge: 200, authorized: 200, confirm: 409, denied: 403, invalid_proof: 401 };
  const reply = (res, result) => res.status(status[result.state]).json(result);
  app.use(base, (_req, res, next) => { res.set('Cache-Control', 'no-store'); next(); });

  app.post(`${base}/challenge`, async (req, res) => {
    const context = await authenticate(req, null);
    if (!context) return reply(res, { state: 'denied' });
    const publicJwk = req.body?.publicKey;
    try {
      p256PublicKey(publicJwk);
    } catch (_) {
      return res.status(400).json({ state: 'invalid_key' });
    }
    return reply(res, await flow.begin(await store.context(context), publicJwk));
  });

  app.post(`${base}/complete`, async (req, res) => {
    const { nonce, signature } = req.body || {};
    const admitted = await authenticate(req, null);
    if (!admitted) return reply(res, { state: 'denied' });
    return reply(res, await flow.complete(nonce, signature, async (tx) => {
      const context = await authenticate(req, tx.executor);
      return context ? tx.context(context) : { device: null };
    }));
  });
}

module.exports = { registerDeviceAuthorization };
