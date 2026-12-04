'use strict';

const fs = require('node:fs');
const path = require('node:path');

function replaceOnce(source, before, after) {
  if (source.split(before).length !== 2) {
    throw new Error(`Device-auth integration anchor changed or already applied: ${before.slice(0, 80)}`);
  }
  return source.replace(before, after);
}

const SCHEMA_HELPER = `
async function ensureDeviceAuthSchema(db) {
  const statements = fs.readFileSync(path.join(__dirname, 'device-authorization.sql'), 'utf8')
    .split(/;\\s*(?:\\n|$)/)
    .map((s) => s.replace(/^--.*$/gm, '').trim())
    .filter(Boolean);
  for (const sql of statements) {
    await db.prepare(sql).run();
  }
  try {
    await db.prepare('ALTER TABLE devices ADD COLUMN owner_testing TINYINT(1) NOT NULL DEFAULT 0 AFTER beta_access').run();
  } catch (error) {
    if (error.code !== 'ER_DUP_FIELDNAME' && !String(error.message || '').includes('Duplicate column')) throw error;
  }
}
`;

function integrateDeviceAuth(serverSource, signerSource) {
  let server = serverSource.replace(/\r\n/g, '\n');
  let signer = signerSource.replace(/\r\n/g, '\n');

  server = replaceOnce(
    server,
    "const { registerAppUpdates, recoverSigningJobs, appUpdateJobIsCurrent } = require('./in-app-update');",
    "const { registerAppUpdates, recoverSigningJobs, appUpdateJobIsCurrent } = require('./in-app-update');\n" +
      "const { loadOrCreateIssuerKey, registerWebsiteDeviceAuthorization } = require('./device-authorization-website');" +
      SCHEMA_HELPER
  );

  server = replaceOnce(
    server,
    'registerAppUpdates(app, { db, config, qualification, effectiveBundleId, signer, hashToken, publicBase, audit });',
    'registerAppUpdates(app, { db, config, qualification, effectiveBundleId, signer, hashToken, publicBase, audit });\n' +
      'const deviceAuthIssuer = loadOrCreateIssuerKey({\n' +
      '  pemEnv: process.env.DEVICE_AUTH_ISSUER_PRIVATE_KEY,\n' +
      "  keyFilePath: path.join(privateDir, 'device-auth-issuer.pem'),\n" +
      '});\n' +
      'const deviceAuthRolloutAt = Number(process.env.DEVICE_AUTH_ROLLOUT_AT) || Math.floor(Date.now() / 1000);\n' +
      'const deviceAuthRuntime = registerWebsiteDeviceAuthorization(app, {\n' +
      '  db,\n' +
      '  config,\n' +
      '  issuerPrivateKey: deviceAuthIssuer.privateKey,\n' +
      '  rolloutAt: deviceAuthRolloutAt,\n' +
      '  hashToken,\n' +
      '  publicBase,\n' +
      '  audit,\n' +
      '  requireAdmin,\n' +
      '  requireCsrf,\n' +
      '});'
  );

  server = replaceOnce(
    server,
    '  const initialized = await initDb();\n  await recoverSigningJobs(db, signer);',
    '  const initialized = await initDb();\n' +
      '  await ensureDeviceAuthSchema(db);\n' +
      '  await recoverSigningJobs(db, signer);\n' +
      '  setInterval(() => { deviceAuthRuntime.purgeExpired().catch(() => {}); }, 15 * 60 * 1000).unref();'
  );

  signer = replaceOnce(
    signer,
    "const { prepareUpdateIpa, ipaMetadata } = require('./in-app-update');",
    "const { prepareUpdateIpa, ipaMetadata } = require('./in-app-update');\n" +
      "const { prepareDeviceAuthForSignJob } = require('./device-authorization-website');"
  );

  signer = replaceOnce(
    signer,
    '      fs.writeFileSync(profilePath, decryptBuffer(job.profile_ciphertext), { mode: 0o600 });\n' +
      '      await db.prepare(\'UPDATE sign_jobs SET status = ?, started_at = ?, output_path = ? WHERE id = ?\').run(\'running\', nowIso(), outputPath, job.id);\n' +
      '      const prepared = await prepareUpdateIpa({ inputPath, workDir, job, config, targetBundleId });',
    '      const profileBuffer = decryptBuffer(job.profile_ciphertext);\n' +
      '      fs.writeFileSync(profilePath, profileBuffer, { mode: 0o600 });\n' +
      '      await db.prepare(\'UPDATE sign_jobs SET status = ?, started_at = ?, output_path = ? WHERE id = ?\').run(\'running\', nowIso(), outputPath, job.id);\n' +
      '      const deviceAuthRolloutAt = Number(process.env.DEVICE_AUTH_ROLLOUT_AT) || Math.floor(Date.now() / 1000);\n' +
      '      const deviceAuth = await prepareDeviceAuthForSignJob({ db, config, job, targetBundleId, profileBuffer, rolloutAt: deviceAuthRolloutAt });\n' +
      '      const prepared = await prepareUpdateIpa({ inputPath, workDir, job, config, targetBundleId, deviceAuth });'
  );

  signer = replaceOnce(
    signer,
    '          if (info.AMAppUpdate?.token !== prepared.token) throw new Error("Update authorization missing from signed IPA");',
    '          if (info.AMAppUpdate?.token !== prepared.token) throw new Error("Update authorization missing from signed IPA");\n' +
      '          if (prepared.deviceAuth?.migrationTicket && info.AMDeviceAuth?.migrationTicket !== prepared.deviceAuth.migrationTicket) {\n' +
      '            throw new Error("Device authorization metadata missing from signed IPA");\n' +
      '          }'
  );

  return { server, signer };
}

if (require.main === module) {
  const [source, destination] = process.argv.slice(2);
  if (!source || !destination || path.resolve(source) === path.resolve(destination)) {
    throw new Error('Usage: node integrate-device-auth.cjs SOURCE_SRC_DIRECTORY STAGING_DIRECTORY');
  }
  const serverPath = fs.existsSync(path.join(source, 'src/server.js'))
    ? path.join(source, 'src/server.js')
    : path.join(source, 'server.js');
  const signerPath = fs.existsSync(path.join(source, 'src/signer.js'))
    ? path.join(source, 'src/signer.js')
    : path.join(source, 'signer.js');
  const result = integrateDeviceAuth(fs.readFileSync(serverPath, 'utf8'), fs.readFileSync(signerPath, 'utf8'));
  fs.mkdirSync(destination, { recursive: true });
  fs.writeFileSync(path.join(destination, 'server.js'), result.server);
  fs.writeFileSync(path.join(destination, 'signer.js'), result.signer);
  for (const file of [
    'in-app-update.js',
    'device-authorization.js',
    'device-authorization-flow.js',
    'device-authorization-routes.js',
    'device-authorization-store.js',
    'device-authorization-website.js',
    'device-authorization.sql',
  ]) {
    fs.copyFileSync(path.join(__dirname, file), path.join(destination, file));
  }
  console.log('DEVICE_AUTH_INTEGRATION_STAGED');
}

module.exports = { integrateDeviceAuth };
