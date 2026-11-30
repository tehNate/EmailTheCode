'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {
  PACKAGE_DIR,
  makeRoot,
  runScript,
  parseJsonOutput,
} = require('../test-support/deploy-helpers');

const pkg = require('../package.json');

test('agent-install --plan --json returns a complete plan without writing', () => {
  const root = makeRoot('et-plan');
  try {
    const result = runScript('agent-install.sh', [
      '--plan', '--json',
      '--root', root,
      '--domain', 'example.com',
      '--mail-host', 'mail.example.com',
      '--ip', '203.0.113.10',
      '--ipv6', '2001:db8::25',
      '--dkim-selector', 'mail',
      '--dns-provider', 'Cloudflare',
      '--ptr-provider', 'Hetzner Cloud',
      '--test-host', 'mail.example.com',
      '--test-recipient', 'test@example.net',
      '--api-host', 'api.example.com',
      '--api-port', '3100',
      '--allowed-from-domains', 'example.com',
      '--nginx', '--tls',
    ]);
    assert.equal(result.status, 0, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'ok');
    assert.equal(report.mode, 'plan');
    assert.equal(report.exit_code, 0);
    assert.equal(report.version, pkg.version);
    assert.equal(report.config.domain, 'example.com');
    assert.equal(report.config.mail_host, 'mail.example.com');
    assert.equal(report.config.test_recipient, 'test@example.net');
    assert.match(report.config.spf, /^v=spf1 ip4:203\.0\.113\.10 ip6:2001:db8::25/);
    assert.equal(report.paths.env_file, path.join(root, 'etc/emailthecode/emailthecode.env'));
    assert.ok(Array.isArray(report.actions));
    assert.ok(report.actions.some((action) => /DKIM key/.test(action)));
    assert.deepEqual(report.missing, []);
    assert.equal(fs.existsSync(path.join(root, 'etc/emailthecode/emailthecode.env')), false);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('agent-install --plan --json returns needs_input and exit 2 when required values are missing', () => {
  const root = makeRoot('et-missing');
  try {
    const result = runScript('agent-install.sh', [
      '--plan', '--json',
      '--root', root,
      '--domain', 'example.com',
      '--ip', '203.0.113.10',
      // test-recipient deliberately missing
    ]);
    assert.equal(result.status, 2, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'needs_input');
    assert.equal(report.mode, 'plan');
    assert.deepEqual(report.missing, ['test_recipient']);
    assert.equal(report.paths.env_file, path.join(root, 'etc/emailthecode/emailthecode.env'));
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('agent-install --json never prompts and needs input on --apply without a TTY', () => {
  const root = makeRoot('et-apply-missing');
  try {
    const result = runScript('agent-install.sh', [
      '--apply', '--json', '--yes',
      '--root', root,
      '--domain', 'example.com',
      '--ip', '203.0.113.10',
    ]);
    assert.equal(result.status, 2, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'needs_input');
    assert.deepEqual(report.missing, ['test_recipient']);
    assert.equal(fs.existsSync(path.join(root, 'etc/emailthecode')), false);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('agent-install --plan rejects invalid configuration with exit 3', () => {
  const root = makeRoot('et-invalid');
  try {
    const result = runScript('agent-install.sh', [
      '--plan', '--json',
      '--root', root,
      '--domain', 'not a domain',
      '--ip', '999.1.1.1',
      '--test-recipient', 'not-an-email',
    ]);
    assert.equal(result.status, 3, result.stderr);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'preflight_failed');
    assert.ok(report.errors.length >= 3);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('install.sh --help exits 0 and documents the required flags', () => {
  const result = runScript('install.sh', ['--help']);
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /--test-recipient/);
  assert.match(result.stdout, /local Postfix \+ OpenDKIM/);
});

test('emailthecode CLI exposes install, agent-install, and config aliases', () => {
  const result = runScript('install.sh', ['--help']);
  assert.equal(result.status, 0);
  const { spawnSync } = require('node:child_process');
  const cli = spawnSync(process.execPath, [path.join(PACKAGE_DIR, 'bin/emailthecode.js'), 'install', '--help'], {
    encoding: 'utf8',
    env: { ...process.env, NO_COLOR: '1' },
  });
  assert.equal(cli.status, 0, cli.stderr);
  assert.match(cli.stdout, /EmailTheCode installer/);
});
