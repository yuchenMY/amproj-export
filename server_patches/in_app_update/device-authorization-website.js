'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const {
  activationDecision,
  p256PublicKey,
  keyID,
  newChallenge,
} = require('./device-authorization');
const { registerDeviceAuthorization } = require('./device-authorization-routes');
const { createDeviceAuthorizationStore } = require('./device-authorization-store');

const MIGRATION_TTL_SECONDS = 30 * 86400;
const HEX_64 = /^[a-f0-9]{64}$/i;
const HEX_48 = /^[a-f0-9]{48}$/;
const B64_43 = /^[A-Za-z0-9_-]{43}$/;
const UNSIGNED_ID = /^[1-9][0-9]{0,19}$/;
const ID_PATTERN = /^[A-Za-z0-9._:-]{1,128}$/;

function createRateLimiter({ maxRequests, windowMs, now = () => Date.now() }) {
  const buckets = new Map();
  return function allow(key) {
    const t = now();
    const bucketKey = String(key || 'unknown');
    let entry = buckets.get(bucketKey);
    if (!entry || t >= entry.resetAt) {
      entry = { count: 0, resetAt: t + windowMs };
      buckets.set(bucketKey, entry);
    }
    entry.count += 1;
    if (buckets.size > 4096) {
      for (const [k, v] of buckets.entries()) {
        if (t >= v.resetAt) buckets.delete(k);
      }
    }
    return entry.count <= maxRequests;
  };
}

function migrationTicketStore(secret) {
  if (!secret || String(secret).length < 16) {
    throw new TypeError('Migration ticket store requires an encryption key');
  }
  const mac = (value) => crypto.createHmac('sha256', secret)
    .update(`am-device-migration-v1\0${value}`)
    .digest('base64url');

  return {
    issue({ jobId, deviceId, teamId, bundleId, channel, profileSha256, exp }) {
      const payload = Buffer.from(JSON.stringify({
        v: 1,
        jobId: Number(jobId),
        deviceId: String(deviceId),
        teamId: String(teamId),
        bundleId: String(bundleId),
        channel: String(channel),
        profileSha256: String(profileSha256).toLowerCase(),
        exp: Number(exp),
      })).toString('base64url');
      return `${payload}.${mac(payload)}`;
    },
    verify(ticket, nowSeconds = Math.floor(Date.now() / 1000)) {
      if (typeof ticket !== 'string' || ticket.length > 2048 || !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]{43}$/.test(ticket)) {
        return null;
      }
      const [payload, sig] = ticket.split('.');
      const expected = mac(payload);
      if (sig.length !== expected.length || !crypto.timingSafeEqual(Buffer.from(sig), Buffer.from(expected))) {
        return null;
      }
      try {
        const data = JSON.parse(Buffer.from(payload, 'base64url').toString('utf8'));
        if (data.v !== 1 || !Number.isSafeInteger(data.jobId) || data.jobId <= 0) return null;
        if (typeof data.deviceId !== 'string' || !UNSIGNED_ID.test(data.deviceId)) return null;
        if (typeof data.teamId !== 'string' || !ID_PATTERN.test(data.teamId)) return null;
        if (typeof data.bundleId !== 'string' || !ID_PATTERN.test(data.bundleId)) return null;
        if (!['production', 'beta'].includes(data.channel)) return null;
        if (typeof data.profileSha256 !== 'string' || !HEX_64.test(data.profileSha256)) return null;
        if (!Number.isSafeInteger(data.exp) || data.exp <= nowSeconds) return null;
        return data;
      } catch (_) {
        return null;
      }
    },
  };
}

function publicKeyUncompressedPointHex(privateOrPublicKey) {
  const pub = privateOrPublicKey.type === 'private'
    ? crypto.createPublicKey(privateOrPublicKey)
    : privateOrPublicKey;
  const jwk = pub.export({ format: 'jwk' });
  const x = Buffer.from(jwk.x, 'base64url');
  const y = Buffer.from(jwk.y, 'base64url');
  if (x.length !== 32 || y.length !== 32) throw new Error('Invalid P-256 public key coordinates');
  return Buffer.concat([Buffer.from([0x04]), x, y]).toString('hex');
}

function loadOrCreateIssuerKey({ pemEnv, keyFilePath }) {
  if (pemEnv && String(pemEnv).trim()) {
    const normalized = String(pemEnv).replace(/\\n/g, '\n');
    const privateKey = crypto.createPrivateKey(normalized);
    return { privateKey, publicPointHex: publicKeyUncompressedPointHex(privateKey) };
  }
  if (!keyFilePath) {
    throw new Error('Either DEVICE_AUTH_ISSUER_PRIVATE_KEY or keyFilePath is required');
  }
  if (fs.existsSync(keyFilePath)) {
    const privateKey = crypto.createPrivateKey(fs.readFileSync(keyFilePath, 'utf8'));
    return { privateKey, publicPointHex: publicKeyUncompressedPointHex(privateKey) };
  }
  fs.mkdirSync(path.dirname(keyFilePath), { recursive: true, mode: 0o700 });
  const { privateKey } = crypto.generateKeyPairSync('ec', { namedCurve: 'prime256v1' });
  const pem = privateKey.export({ type: 'pkcs8', format: 'pem' });
  fs.writeFileSync(keyFilePath, pem, { mode: 0o600 });
  return { privateKey, publicPointHex: publicKeyUncompressedPointHex(privateKey) };
}

async function prepareDeviceAuthForSignJob({ db, config, job, targetBundleId, profileBuffer, rolloutAt, now = () => Math.floor(Date.now() / 1000) }) {
  const channel = job.channel === 'stable' ? 'production' : String(job.channel || 'production');
  const teamId = String(job.profile_team_id || '');
  const deviceId = String(job.device_id || '');
  if (!UNSIGNED_ID.test(deviceId) || !ID_PATTERN.test(teamId) || !['production', 'beta'].includes(channel)) {
    return null;
  }
  const metadata = {
    deviceId,
    channel,
    bundleId: String(targetBundleId),
    teamId,
  };
  if (!profileBuffer || !Buffer.isBuffer(profileBuffer) || !profileBuffer.length) {
    return metadata;
  }
  const row = await db.prepare('SELECT allowed, beta_access, FLOOR(UNIX_TIMESTAMP(created_at)) AS registered_at FROM devices WHERE id = ?').get(deviceId);
  if (!row || Number(row.allowed) !== 1) return metadata;
  if (channel === 'beta' && Number(row.beta_access) !== 1) return metadata;
  const registeredAt = Number(row.registered_at);
  if (!Number.isFinite(registeredAt) || !Number.isFinite(rolloutAt) || registeredAt >= rolloutAt) {
    // New device registered at/after rollout must complete one-time website confirmation.
    return metadata;
  }
  const profileSha256 = crypto.createHash('sha256').update(profileBuffer).digest('hex');
  const store = createDeviceAuthorizationStore(db, now);
  const exp = await store.saveMigrationTicket({
    jobId: Number(job.id),
    deviceId,
    identity: { teamId, bundleId: String(targetBundleId), channel },
    profileSha256Hex: profileSha256,
    ttlSeconds: MIGRATION_TTL_SECONDS,
  });
  const tickets = migrationTicketStore(config.encryptionKey);
  metadata.migrationTicket = tickets.issue({
    jobId: Number(job.id),
    deviceId,
    teamId,
    bundleId: String(targetBundleId),
    channel,
    profileSha256,
    exp,
  });
  return metadata;
}

function escapeHtml(text) {
  return String(text || '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

function renderAuthorizationPage({ sessionToken, bundleId, channel, initialUdidRequest }) {
  const safeToken = escapeHtml(sessionToken);
  const safeUdid = escapeHtml(initialUdidRequest || '');
  const appLabel = channel === 'beta' ? '猫鹤 AM (Beta)' : '猫鹤 AM';
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>${appLabel} · 设备确认</title>
<style>
:root{--ink:#242637;--muted:#747b78;--accent:#0b7c73;--accent-soft:#edf7f3;--line:#e7eeea;--bg:#f5f8f7;--danger:#c93b4b;--danger-bg:#fff3f5}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font-family:-apple-system,BlinkMacSystemFont,"PingFang SC","Helvetica Neue",sans-serif;-webkit-font-smoothing:antialiased}
.wrap{max-width:440px;margin:0 auto;padding:24px 18px 40px}
.brand{display:flex;align-items:center;gap:10px;font-weight:700;font-size:15px;margin-bottom:22px}
.brand-dot{width:30px;height:30px;border-radius:9px;background:linear-gradient(135deg,#39c5bb,#66ccff);display:grid;place-items:center;color:#fff;font-size:14px;font-weight:800}
.card{background:#fff;border:1px solid var(--line);border-radius:22px;padding:26px 22px 22px;box-shadow:0 12px 34px rgba(17,45,39,.05)}
.icon{width:50px;height:50px;border-radius:16px;background:var(--accent-soft);color:var(--accent);display:grid;place-items:center}
h1{font-size:23px;line-height:1.3;margin:18px 0 10px;letter-spacing:-.3px}
.desc{font-size:14px;line-height:1.75;color:var(--muted);margin:0}
.info{margin:22px 0;border-top:1px solid var(--line);border-bottom:1px solid var(--line);padding:6px 0}
.row{display:flex;justify-content:space-between;align-items:center;font-size:13px;padding:10px 0;gap:12px}
.row span{color:#8c9390;flex-shrink:0}.row strong{font-weight:600;text-align:right;word-break:break-all}
.ok{color:var(--accent)}.err-box{display:none;margin:16px 0 0;padding:12px 14px;border-radius:12px;background:var(--danger-bg);color:var(--danger);font-size:13px;line-height:1.6}
.btn{width:100%;height:48px;border:0;border-radius:13px;background:var(--accent);color:#fff;font-size:15px;font-weight:600;cursor:pointer;display:flex;align-items:center;justify-content:center;gap:8px;margin-top:8px}
.btn:disabled{opacity:.55;cursor:default}
.btn-sub{width:100%;height:44px;border:1px solid var(--line);border-radius:12px;background:#fff;color:var(--ink);font-size:14px;font-weight:600;cursor:pointer;margin-top:10px}
.foot{font-size:12px;line-height:1.7;color:#8e9791;text-align:center;margin:16px 0 0}
.done{display:none;text-align:center;padding:12px 0 4px}
.done-mark{width:56px;height:56px;border-radius:50%;background:var(--accent-soft);color:var(--accent);display:grid;place-items:center;margin:0 auto 16px;font-size:26px;font-weight:700}
</style>
</head>
<body>
<main class="wrap">
  <div class="brand"><div class="brand-dot">猫</div><span>${appLabel} · 设备授权</span></div>
  <section class="card" id="main-card">
    <div id="step-verify">
      <div class="icon">
        <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M12 3l8 3v6c0 4-5 8-8 9-3-1-8-5-8-9V6z"/><path d="m8.5 11.5 2.5 2.5 4.5-5"/></svg>
      </div>
      <h1 id="title">确认这台设备</h1>
      <p class="desc" id="desc">正在检查这台设备的网站登记状态…</p>
      <div class="info">
        <div class="row"><span>设备型号</span><strong id="v-model">待识别</strong></div>
        <div class="row"><span>登记状态</span><strong id="v-status">检测中…</strong></div>
        <div class="row"><span>授权应用</span><strong>${appLabel}</strong></div>
      </div>
      <button class="btn" id="btn-primary" disabled>正在检查…</button>
      <button class="btn-sub" id="btn-reverify" style="display:none">重新识别设备 UDID</button>
      <div class="err-box" id="err-box"></div>
      <p class="foot">此次确认仅核验设备授权，不会修改或清空本机工程。</p>
    </div>
    <div class="done" id="step-done">
      <div class="done-mark">✓</div>
      <h1>设备已确认</h1>
      <p class="desc">授权已完成，正在返回猫鹤 AM。<br>如果没有自动返回，请点击左上角关闭此页。</p>
    </div>
  </section>
</main>
<script>
(function(){
  const sessionToken = ${JSON.stringify(safeToken)};
  const initialUdid = ${JSON.stringify(safeUdid)};
  const storageKey = 'meow_install_udid_request';
  const titleEl = document.getElementById('title');
  const descEl = document.getElementById('desc');
  const modelEl = document.getElementById('v-model');
  const statusEl = document.getElementById('v-status');
  const btnPrimary = document.getElementById('btn-primary');
  const btnReverify = document.getElementById('btn-reverify');
  const errBox = document.getElementById('err-box');
  let activeUdidToken = initialUdid || localStorage.getItem(storageKey) || '';
  let readyToConfirm = false;

  function showErr(msg){ errBox.textContent = msg || ''; errBox.style.display = msg ? 'block' : 'none'; }
  function notifyApp(payload){
    try { window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.amDeviceAuth && window.webkit.messageHandlers.amDeviceAuth.postMessage(payload); } catch(_){}
  }

  async function inspectRegistration(){
    showErr('');
    if (!activeUdidToken || !/^[a-f0-9]{48}$/.test(activeUdidToken)) {
      modelEl.textContent = '尚未识别';
      statusEl.textContent = '需要验证本机 UDID';
      statusEl.className = '';
      descEl.textContent = '请先安装一次描述文件验证本机 UDID，完成后回到本页点确认即可。';
      btnPrimary.textContent = '验证本机设备';
      btnPrimary.disabled = false;
      readyToConfirm = false;
      return;
    }
    try {
      const res = await fetch('/api/udid/status/' + encodeURIComponent(activeUdidToken), { cache: 'no-store' });
      const data = await res.json();
      if (!res.ok || !data || !data.ok || data.status !== 'completed') {
        modelEl.textContent = '等待识别';
        statusEl.textContent = '未完成 UDID 识别';
        statusEl.className = '';
        descEl.textContent = '请完成描述文件安装以识别本机设备；如刚安装完，请稍等片刻或重试。';
        btnPrimary.textContent = '验证本机设备';
        btnPrimary.disabled = false;
        readyToConfirm = false;
        return;
      }
      localStorage.setItem(storageKey, activeUdidToken);
      modelEl.textContent = data.deviceModel || 'iOS 设备';
      if (data.device && data.device.allowed) {
        statusEl.textContent = '已登记 · 已授权';
        statusEl.className = 'ok';
        descEl.textContent = '已找到网站登记的设备。点击下方确认，返回 App 即可继续使用。';
        btnPrimary.textContent = '确认并返回 App';
        btnPrimary.disabled = false;
        btnReverify.style.display = 'block';
        readyToConfirm = true;
      } else {
        statusEl.textContent = '未开通授权';
        statusEl.className = '';
        descEl.textContent = '这台设备尚未在网站开通安装授权，请先前往官网获取授权或联系管理员。';
        btnPrimary.textContent = '重新检查状态';
        btnPrimary.disabled = false;
        btnReverify.style.display = 'block';
        readyToConfirm = false;
      }
    } catch (e) {
      showErr('网络异常，暂时无法读取设备登记状态，请重试。');
      btnPrimary.textContent = '重试';
      btnPrimary.disabled = false;
    }
  }

  async function startUdidVerification(){
    showErr('');
    btnPrimary.disabled = true;
    btnPrimary.textContent = '正在准备设备识别…';
    try {
      const res = await fetch('/api/udid/start', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ remark: 'App设备授权确认' })
      });
      const data = await res.json();
      if (!res.ok || !data || !data.ok || !data.token || !data.mobileconfigUrl) {
        throw new Error((data && data.error) || '创建识别请求失败');
      }
      activeUdidToken = data.token;
      localStorage.setItem(storageKey, data.token);
      btnPrimary.textContent = '打开设备识别描述文件…';
      window.location.href = data.mobileconfigUrl;
      setTimeout(() => {
        btnPrimary.disabled = false;
        btnPrimary.textContent = '我已安装描述文件，继续确认';
      }, 1800);
    } catch (e) {
      showErr(e.message || '无法发起设备识别，请稍后重试。');
      btnPrimary.disabled = false;
      btnPrimary.textContent = '验证本机设备';
    }
  }

  async function submitConfirmation(){
    showErr('');
    btnPrimary.disabled = true;
    btnPrimary.textContent = '正在确认设备…';
    try {
      const res = await fetch('/api/device-authorization/session/' + encodeURIComponent(sessionToken) + '/confirm', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ websiteSession: activeUdidToken })
      });
      const data = await res.json();
      if (!res.ok || !data || !data.ok) {
        throw new Error((data && data.error) || '设备确认未通过');
      }
      document.getElementById('step-verify').style.display = 'none';
      document.getElementById('step-done').style.display = 'block';
      notifyApp({ status: 'confirmed', deviceId: data.deviceId, channel: data.channel, confirmationId: data.confirmationId });
    } catch (e) {
      showErr(e.message || '设备确认失败，请重试。');
      btnPrimary.disabled = false;
      btnPrimary.textContent = '重试确认';
    }
  }

  btnPrimary.addEventListener('click', () => {
    if (readyToConfirm) submitConfirmation();
    else if (activeUdidToken && btnPrimary.textContent.includes('已安装')) inspectRegistration();
    else if (activeUdidToken && btnPrimary.textContent.includes('重新检查')) inspectRegistration();
    else startUdidVerification();
  });
  btnReverify.addEventListener('click', () => {
    activeUdidToken = '';
    readyToConfirm = false;
    startUdidVerification();
  });
  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && !readyToConfirm && activeUdidToken) inspectRegistration();
  });
  inspectRegistration();
})();
</script>
</body>
</html>`;
}

function registerWebsiteDeviceAuthorization(app, services) {
  const {
    db,
    config,
    issuerPrivateKey,
    rolloutAt,
    hashToken,
    publicBase,
    audit,
    requireAdmin,
    requireCsrf,
    now = () => Math.floor(Date.now() / 1000),
  } = services;

  const store = createDeviceAuthorizationStore(db, now);
  const tickets = migrationTicketStore(config.encryptionKey);
  const challengeLimiter = createRateLimiter({ maxRequests: 60, windowMs: 60 * 1000 });
  const sessionLimiter = createRateLimiter({ maxRequests: 20, windowMs: 60 * 1000 });
  const fail = (res, status, error, extra = {}) => res.status(status).json({ ok: false, error, ...extra });

  async function deviceAllowsTeam(executor, device, teamId) {
    if (!teamId || !ID_PATTERN.test(teamId)) return false;
    // Check device's directly assigned profile, device's assigned certificate, or any user-owned profile for this device.
    const assigned = await executor.prepare(`SELECT p.team_id AS profile_team, c.team_id AS cert_team
      FROM devices d
      LEFT JOIN provisioning_profiles p ON p.id = d.profile_id
      LEFT JOIN signing_certificates c ON c.id = d.certificate_id
      WHERE d.id = ?`).get(device.id);
    if (assigned && (String(assigned.profile_team || '') === teamId || String(assigned.cert_team || '') === teamId)) {
      return true;
    }
    // Also check active certificates/profiles owned by or provisioned for this device (e.g., recently replaced cert).
    const recentJob = await executor.prepare(`SELECT p.team_id
      FROM sign_jobs j
      JOIN provisioning_profiles p ON p.id = j.profile_id
      WHERE j.device_id = ? AND j.status = 'succeeded' AND p.team_id = ?
      ORDER BY j.id DESC LIMIT 1`).get(device.id, teamId);
    return Boolean(recentJob);
  }

  // Trusted installation adapter for /api/device-authorization/challenge and /complete.
  async function authenticate(req, executor) {
    const body = req.body || {};
    const deviceId = typeof body.deviceId === 'string' ? body.deviceId : '';
    const teamId = typeof body.teamId === 'string' ? body.teamId : '';
    const bundleId = typeof body.bundleId === 'string' ? body.bundleId : '';
    const rawChannel = typeof body.channel === 'string' ? body.channel : '';
    const channel = rawChannel === 'stable' ? 'production' : rawChannel;
    const confirmationId = typeof body.confirmationId === 'string' ? body.confirmationId : null;
    if (!UNSIGNED_ID.test(deviceId) || !ID_PATTERN.test(teamId) || !ID_PATTERN.test(bundleId) ||
        !['production', 'beta', 'owner'].includes(channel)) {
      return null;
    }
    const identity = { teamId, bundleId, channel };
    const exec = executor || db;
    // Verify the device actually exists and either has a matching confirmation record
    // or an existing bound key for renewal. Unverified callers cannot obtain a challenge.
    const deviceRow = await exec.prepare('SELECT id, allowed, beta_access, owner_testing FROM devices WHERE id = ?').get(deviceId);
    if (!deviceRow) return null;
    const ownerTesting = Number(deviceRow.owner_testing) === 1;
    if (channel === 'owner' && !ownerTesting) return null;
    if (channel !== 'owner') {
      const teamOk = await deviceAllowsTeam(exec, deviceRow, teamId);
      if (!teamOk) return null;
    }
    return { deviceId, identity, confirmationId, ownerTesting };
  }

  // Rate limit middleware on device-authorization API
  app.use('/api/device-authorization', (req, res, next) => {
    res.set('Cache-Control', 'no-store');
    const ip = req.ip || req.socket?.remoteAddress || 'unknown';
    const limiter = req.path.startsWith('/session') ? sessionLimiter : challengeLimiter;
    if (!limiter(ip)) return res.status(429).json({ state: 'rate_limited', error: '请求过于频繁，请稍后再试' });
    next();
  });

  // Register core /challenge and /complete endpoints
  registerDeviceAuthorization(app, {
    store,
    issuer: issuerPrivateKey,
    rolloutAt,
    authenticate,
    now,
  });

  // 1. Silent migration endpoint for pre-rollout registered devices
  app.post('/api/device-authorization/migrate', async (req, res) => {
    const { migrationTicket, profileSha256, publicKey } = req.body || {};
    let parsedKey;
    try {
      parsedKey = p256PublicKey(publicKey);
    } catch (_) {
      return res.status(400).json({ state: 'invalid_key' });
    }
    const clock = now();
    const ticket = tickets.verify(migrationTicket, clock);
    if (!ticket) return res.status(409).json({ state: 'confirm', reason: 'invalid_ticket' });
    if (typeof profileSha256 !== 'string' || !HEX_64.test(profileSha256) ||
        profileSha256.toLowerCase() !== ticket.profileSha256) {
      return res.status(409).json({ state: 'confirm', reason: 'profile_mismatch' });
    }
    const keyId = keyID(parsedKey);
    const identity = { teamId: ticket.teamId, bundleId: ticket.bundleId, channel: ticket.channel };
    const outcome = await store.transaction(async (tx) => {
      const ctx = await tx.context({ deviceId: ticket.deviceId, identity });
      if (!ctx.device || !ctx.device.allowed || (identity.channel === 'beta' && !ctx.device.betaAllowed)) {
        return { state: 'denied' };
      }
      if (!Number.isFinite(ctx.device.registeredAt) || ctx.device.registeredAt >= rolloutAt) {
        return { state: 'confirm', reason: 'not_pre_rollout' };
      }
      const claim = await tx.claimMigration({
        jobId: ticket.jobId,
        deviceId: ticket.deviceId,
        identity,
        profileSha256Hex: profileSha256,
        keyId,
      });
      if (!claim.ok) return { state: 'confirm', reason: claim.reason };
      let confirmationId = null;
      let purpose = 'renew';
      if (!claim.alreadyBound) {
        confirmationId = await tx.saveTrustedConfirmation({
          deviceId: ticket.deviceId,
          identity,
          keyId,
          evidence: 'migration',
        });
        purpose = 'activate';
      }
      const decision = activationDecision({
        ...ctx,
        provenKeyId: keyId,
        migrationProof: confirmationId ? { id: confirmationId, deviceId: ticket.deviceId, app: identity, keyId } : null,
        rolloutAt,
      });
      if (decision === 'denied' || decision === 'confirm') return { state: decision };
      const challenge = newChallenge({ deviceId: ticket.deviceId, identity, keyId, purpose: decision }, clock);
      return { state: 'challenge', challenge, confirmationId, deviceId: ticket.deviceId, channel: identity.channel, purpose };
    });

    if (outcome.state === 'challenge') {
      await store.saveChallenge(outcome.challenge, parsedKey.export({ format: 'jwk' }));
      if (typeof audit === 'function') {
        await audit('device-auth', outcome.deviceId, 'silent_migration_challenge', {
          jobId: ticket.jobId,
          channel: identity.channel,
          teamId: identity.teamId,
        }).catch(() => {});
      }
      return res.status(200).json({
        state: 'challenge',
        challenge: outcome.challenge,
        confirmationId: outcome.confirmationId,
        deviceId: outcome.deviceId,
        channel: outcome.channel,
      });
    }
    return res.status(outcome.state === 'denied' ? 403 : 409).json(outcome);
  });

  // 2. Create interactive website confirmation session (for new devices / new cert / owner LCSign)
  app.post('/api/device-authorization/session', async (req, res) => {
    const body = req.body || {};
    const teamId = typeof body.teamId === 'string' ? body.teamId : '';
    const bundleId = typeof body.bundleId === 'string' ? body.bundleId : '';
    const rawChannel = typeof body.channel === 'string' ? body.channel : '';
    const channel = rawChannel === 'stable' ? 'production' : rawChannel;
    if (!ID_PATTERN.test(teamId) || !ID_PATTERN.test(bundleId) || !['production', 'beta', 'owner'].includes(channel)) {
      return fail(res, 400, '无效的应用身份参数');
    }
    let parsedKey;
    try {
      parsedKey = p256PublicKey(body.publicKey);
    } catch (_) {
      return fail(res, 400, '无效的设备公钥');
    }
    const keyId = keyID(parsedKey);
    const { token, expiresAt } = await store.createConfirmationSession({
      identity: { teamId, bundleId, channel },
      keyId,
      publicJwk: parsedKey.export({ format: 'jwk' }),
      ttlSeconds: 600,
    });
    const baseUrl = typeof publicBase === 'function' ? publicBase(req) : 'https://am.ayakameow.cn';
    return res.status(200).json({
      ok: true,
      sessionToken: token,
      expiresAt,
      confirmUrl: `${baseUrl}/authorize-device/${token}`,
    });
  });

  // 3. Render website confirmation page
  app.get('/authorize-device/:token', async (req, res) => {
    const token = String(req.params.token || '');
    const session = await store.getConfirmationSession(token);
    res.set('Cache-Control', 'no-store');
    if (!session) {
      return res.status(404).type('text/html; charset=utf-8').send(
        '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">' +
        '<body style="font-family:-apple-system,sans-serif;padding:40px 24px;text-align:center;color:#242637">' +
        '<h2>确认链接已失效</h2><p style="color:#747b78">请关闭此页面，返回猫鹤 AM 重新发起设备确认。</p></body>'
      );
    }
    const udidParam = HEX_48.test(String(req.query.udid_request || '')) ? String(req.query.udid_request) : '';
    return res.status(200).type('text/html; charset=utf-8').send(renderAuthorizationPage({
      sessionToken: token,
      bundleId: session.bundleId,
      channel: session.channel,
      initialUdidRequest: udidParam,
    }));
  });

  // 4. Confirm session from website using verified UDID session
  app.post('/api/device-authorization/session/:token/confirm', async (req, res) => {
    const token = String(req.params.token || '');
    const session = await store.getConfirmationSession(token);
    if (!session || session.status !== 'pending') {
      return fail(res, 410, '本次确认会话已过期，请返回 App 重新发起');
    }
    const websiteSession = String(req.body?.websiteSession || '');
    if (!HEX_48.test(websiteSession)) {
      return fail(res, 401, '请先完成设备 UDID 识别');
    }
    const udidHashHex = hashToken(websiteSession);
    const requestRow = await db.prepare('SELECT * FROM udid_requests WHERE token_hash = ?').get(udidHashHex);
    if (!requestRow || requestRow.status !== 'completed' || !requestRow.udid) {
      return fail(res, 401, '请先完成设备 UDID 识别');
    }
    const device = await db.prepare('SELECT * FROM devices WHERE udid = ?').get(requestRow.udid);
    if (!device || Number(device.allowed) !== 1) {
      await store.markSessionDenied({ token, errorMessage: '设备尚未开通安装授权' });
      return fail(res, 403, '该设备尚未开通安装授权，请联系管理员');
    }
    const ownerTesting = Number(device.owner_testing) === 1;
    let resolvedChannel = session.channel;
    const teamMatchesWebsite = await deviceAllowsTeam(db, device, session.teamId);
    if (session.channel === 'owner') {
      if (!ownerTesting) {
        await store.markSessionDenied({ token, errorMessage: '此设备未开启开发者测试授权' });
        return fail(res, 403, '此设备未开启开发者测试授权');
      }
      resolvedChannel = 'owner';
    } else if (teamMatchesWebsite) {
      if (session.channel === 'beta' && Number(device.beta_access) !== 1) {
        await store.markSessionDenied({ token, errorMessage: '此设备未开通 Beta 测试资格' });
        return fail(res, 403, '此设备未开通 Beta 测试资格');
      }
      resolvedChannel = session.channel;
    } else if (ownerTesting) {
      // Developer testing with personal LCSign certificate on an explicitly authorized owner test device.
      resolvedChannel = 'owner';
    } else {
      await store.markSessionDenied({ token, errorMessage: '安装包签名证书与网站登记不一致' });
      return fail(res, 403, '当前安装包签名证书与网站登记不一致，请从官方网站重新安装');
    }

    const identity = { teamId: session.teamId, bundleId: session.bundleId, channel: resolvedChannel };
    const confirmationId = await store.saveTrustedConfirmation({
      deviceId: String(device.id),
      identity,
      keyId: session.keyId,
      evidence: 'website',
    });
    const marked = await store.markSessionConfirmed({
      token,
      deviceId: String(device.id),
      resolvedChannel,
      confirmationId,
      udidRequestHash: udidHashHex,
    });
    if (!marked) {
      return fail(res, 409, '本次确认已被处理或已过期，请返回 App 重试');
    }
    if (typeof audit === 'function') {
      await audit('device-auth', String(device.id), 'website_session_confirmed', {
        channel: resolvedChannel,
        teamId: session.teamId,
        bundleId: session.bundleId,
      }).catch(() => {});
    }
    return res.status(200).json({
      ok: true,
      status: 'confirmed',
      deviceId: String(device.id),
      channel: resolvedChannel,
      confirmationId,
    });
  });

  // 5. Poll confirmation session status from App
  app.get('/api/device-authorization/session/:token/status', async (req, res) => {
    const token = String(req.params.token || '');
    const session = await store.getConfirmationSession(token);
    if (!session) return res.status(404).json({ ok: false, status: 'expired' });
    return res.status(200).json({
      ok: true,
      status: session.status,
      deviceId: session.deviceId,
      channel: session.resolvedChannel || session.channel,
      confirmationId: session.status === 'confirmed' ? session.confirmationId : null,
      error: session.errorMessage || null,
    });
  });

  // 6. Optional admin management routes (toggle owner_testing, revoke device bindings)
  if (typeof requireAdmin === 'function' && typeof requireCsrf === 'function') {
    app.post('/api/admin/devices/:id/owner-testing', requireAdmin, requireCsrf, async (req, res) => {
      const id = String(req.params.id || '');
      if (!UNSIGNED_ID.test(id)) return fail(res, 400, '无效设备 ID');
      const enabled = req.body?.enabled === true || req.body?.enabled === 1 || req.body?.enabled === '1';
      const result = await db.prepare('UPDATE devices SET owner_testing = ? WHERE id = ?').run(enabled ? 1 : 0, id);
      if (!result.changes) return fail(res, 404, '设备不存在');
      if (!enabled) {
        await db.prepare("DELETE FROM app_device_auth_bindings WHERE device_id = ? AND channel = 'owner'").run(id);
      }
      if (typeof audit === 'function') {
        await audit('admin', req.admin?.admin_id || 'admin', 'device_owner_testing_updated', { deviceId: id, enabled }).catch(() => {});
      }
      return res.json({ ok: true, deviceId: id, ownerTesting: enabled });
    });

    app.post('/api/admin/devices/:id/revoke-auth', requireAdmin, requireCsrf, async (req, res) => {
      const id = String(req.params.id || '');
      if (!UNSIGNED_ID.test(id)) return fail(res, 400, '无效设备 ID');
      const disableDevice = req.body?.disableDevice === true;
      await store.revokeDevice(id);
      if (disableDevice) {
        await db.prepare('UPDATE devices SET allowed = 0 WHERE id = ?').run(id);
      }
      if (typeof audit === 'function') {
        await audit('admin', req.admin?.admin_id || 'admin', 'device_auth_revoked', { deviceId: id, disableDevice }).catch(() => {});
      }
      return res.json({ ok: true, deviceId: id, revoked: true, disabled: disableDevice });
    });
  }

  return { store, purgeExpired: () => store.purgeExpired() };
}

module.exports = {
  migrationTicketStore,
  publicKeyUncompressedPointHex,
  loadOrCreateIssuerKey,
  prepareDeviceAuthForSignJob,
  renderAuthorizationPage,
  registerWebsiteDeviceAuthorization,
};
