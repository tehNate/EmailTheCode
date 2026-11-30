'use strict';

const { spawnSync } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

const PACKAGE_DIR = path.join(__dirname, '..');
const DEPLOY_DIR = path.join(PACKAGE_DIR, 'deploy');
const TMP_BASE = '/tmp/opencode';

function makeRoot(label = 'etc-test') {
  fs.mkdirSync(TMP_BASE, { recursive: true });
  return fs.mkdtempSync(path.join(TMP_BASE, label + '-'));
}

function runScript(script, args = [], options = {}) {
  const result = spawnSync('bash', [path.join(DEPLOY_DIR, script), ...args], {
    cwd: PACKAGE_DIR,
    encoding: 'utf8',
    timeout: options.timeout || 120000,
    env: {
      ...process.env,
      NO_COLOR: '1',
      TMPDIR: TMP_BASE,
      ...(options.env || {}),
    },
  });
  return {
    status: result.status,
    signal: result.signal,
    stdout: result.stdout || '',
    stderr: result.stderr || '',
  };
}

function parseJsonOutput(result) {
  try {
    return JSON.parse(result.stdout);
  } catch (err) {
    throw new Error('invalid JSON output: ' + err.message + '\nstdout:\n' + result.stdout + '\nstderr:\n' + result.stderr);
  }
}

function modeOf(file) {
  return fs.statSync(file).mode & 0o777;
}

function readEnv(file) {
  const out = {};
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    if (!line || line.startsWith('#') || !line.includes('=')) continue;
    const idx = line.indexOf('=');
    let value = line.slice(idx + 1);
    if (value.length >= 2 && ((value.startsWith('"') && value.endsWith('"')) || (value.startsWith("'") && value.endsWith("'")))) {
      value = value.slice(1, -1);
    }
    out[line.slice(0, idx)] = value;
  }
  return out;
}

function privateKeyBits(file) {
  const key = crypto.createPrivateKey(fs.readFileSync(file));
  return key.asymmetricKeyDetails && key.asymmetricKeyDetails.modulusLength;
}

function hashFile(file) {
  return crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex');
}

const BASE_APPLY_ARGS = [
  '--apply', '--json', '--yes',
  '--domain', 'example.com',
  '--mail-host', 'mail.example.com',
  '--ip', '203.0.113.10',
  '--test-recipient', 'test@example.net',
  '--dns-provider', 'Cloudflare',
  '--ptr-provider', 'Hetzner Cloud',
  '--nginx',
];

function applyStaging(root, extra = []) {
  return runScript('agent-install.sh', [
    ...BASE_APPLY_ARGS,
    '--root', root,
    ...extra,
  ]);
}

module.exports = {
  PACKAGE_DIR,
  DEPLOY_DIR,
  TMP_BASE,
  makeRoot,
  runScript,
  parseJsonOutput,
  modeOf,
  readEnv,
  privateKeyBits,
  hashFile,
  applyStaging,
};
