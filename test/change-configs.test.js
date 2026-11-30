'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {
  makeRoot,
  runScript,
  parseJsonOutput,
  readEnv,
  applyStaging,
} = require('../test-support/deploy-helpers');

const APPLY_EXTRA = ['--dkim-selector', 'mail', '--test-host', 'mail.example.com'];

test('change-configs updates settings, preserves the API key, and regenerates the DNS page', () => {
  const root = makeRoot('et-config');
  try {
    const applied = applyStaging(root, APPLY_EXTRA);
    assert.equal(applied.status, 0, applied.stderr);
    const envFile = path.join(root, 'etc/emailthecode/emailthecode.env');
    const dnsEnv = path.join(root, 'etc/emailthecode/dns.env');
    const page = path.join(root, 'etc/emailthecode/dnsupdate.html');
    const apiKey = readEnv(envFile).EMAILTHECODE_API_KEY;

    const result = runScript('change-configs.sh', [
      '--json', '--yes', '--no-verify',
      '--root', root,
      '--dmarc-policy', 'quarantine',
      '--dmarc-rua', 'mailto:reports@example.com',
      '--test-recipient', 'new-test@example.net',
      '--test-host', 'mail.example.com',
    ]);
    assert.equal(result.status, 0, result.stderr + '\n' + result.stdout);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'ok');
    assert.equal(report.mode, 'config');
    assert.ok(report.changed.some((item) => item.startsWith('dmarc_policy:')));
    assert.ok(report.changed.some((item) => item.startsWith('test_recipient:')));

    assert.equal(readEnv(envFile).EMAILTHECODE_API_KEY, apiKey);
    const dns = readEnv(dnsEnv);
    assert.equal(dns.EMAILTHECODE_DMARC_POLICY, 'quarantine');
    assert.match(dns.EMAILTHECODE_DMARC, /p=quarantine/);
    assert.match(dns.EMAILTHECODE_DMARC, /rua=mailto:reports@example\.com/);
    assert.equal(dns.EMAILTHECODE_TEST_RECIPIENT, 'new-test@example.net');
    assert.match(fs.readFileSync(page, 'utf8'), /p=quarantine/);
    assert.equal(result.stdout.includes(apiKey), false);
    assert.equal(fs.readFileSync(page, 'utf8').includes(apiKey), false);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('change-configs --rotate-api-key changes the secret without printing it', () => {
  const root = makeRoot('et-rotate');
  try {
    const applied = applyStaging(root, APPLY_EXTRA);
    assert.equal(applied.status, 0, applied.stderr);
    const envFile = path.join(root, 'etc/emailthecode/emailthecode.env');
    const before = readEnv(envFile).EMAILTHECODE_API_KEY;
    const result = runScript('change-configs.sh', [
      '--json', '--yes', '--no-verify',
      '--root', root,
      '--rotate-api-key',
    ]);
    assert.equal(result.status, 0, result.stderr);
    const after = readEnv(envFile).EMAILTHECODE_API_KEY;
    assert.notEqual(after, before);
    assert.match(after, /^[0-9a-f]{64}$/);
    assert.equal(result.stdout.includes(before), false);
    assert.equal(result.stdout.includes(after), false);
    assert.equal(fs.readFileSync(path.join(root, 'etc/emailthecode/install-report.json'), 'utf8').includes(after), false);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('change-configs --plan writes nothing', () => {
  const root = makeRoot('et-config-plan');
  try {
    const applied = applyStaging(root, APPLY_EXTRA);
    assert.equal(applied.status, 0, applied.stderr);
    const dnsEnv = path.join(root, 'etc/emailthecode/dns.env');
    const before = fs.readFileSync(dnsEnv, 'utf8');
    const result = runScript('change-configs.sh', [
      '--json', '--plan', '--yes',
      '--root', root,
      '--domain', 'other.example',
      '--mail-host', 'mail.other.example',
      '--api-host', 'api.other.example',
      '--test-recipient', 'test@example.net',
    ]);
    assert.equal(result.status, 0, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'ok');
    assert.equal(report.mode, 'plan');
    assert.ok(report.changed.some((item) => item.startsWith('domain:')));
    assert.equal(fs.readFileSync(dnsEnv, 'utf8'), before);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('change-configs refuses to edit a missing installation', () => {
  const root = makeRoot('et-config-missing');
  try {
    const result = runScript('change-configs.sh', [
      '--json', '--yes', '--root', root,
      '--test-recipient', 'test@example.net',
    ]);
    assert.equal(result.status, 3, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'preflight_failed');
    assert.match(report.errors.join(' '), /no installation found/);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
