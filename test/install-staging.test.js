'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {
  makeRoot,
  runScript,
  parseJsonOutput,
  modeOf,
  readEnv,
  privateKeyBits,
  hashFile,
  applyStaging,
} = require('../test-support/deploy-helpers');

const APPLY_EXTRA = [
  '--ipv6', '2001:db8::25',
  '--dkim-selector', 'mail',
  '--test-host', 'mail.example.com',
];

test('staging apply generates a complete local Postfix + OpenDKIM installation', () => {
  const root = makeRoot('et-stage');
  try {
    const result = applyStaging(root, APPLY_EXTRA);
    assert.equal(result.status, 0, result.stderr + '\n' + result.stdout);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'ok');
    assert.equal(report.mode, 'apply');
    assert.equal(report.config.domain, 'example.com');
    assert.equal(report.config.dkim_selector, 'mail');
    assert.equal(report.config.test_recipient, 'test@example.net');
    assert.equal(report.preexisting.install, false);

    const envFile = path.join(root, 'etc/emailthecode/emailthecode.env');
    const dnsEnv = path.join(root, 'etc/emailthecode/dns.env');
    const unit = path.join(root, 'etc/systemd/system/emailthecode.service');
    const nginx = path.join(root, 'etc/nginx/sites-available/emailthecode.conf');
    const nginxLink = path.join(root, 'etc/nginx/sites-enabled/emailthecode.conf');
    const postfix = path.join(root, 'etc/postfix/main.cf');
    const opendkimConf = path.join(root, 'etc/opendkim.conf');
    const keyDir = path.join(root, 'etc/opendkim/keys/example.com');
    const privateKey = path.join(keyDir, 'mail.private');
    const publicKey = path.join(keyDir, 'mail.txt');
    const dnsPage = path.join(root, 'etc/emailthecode/dnsupdate.html');
    const reportFile = path.join(root, 'etc/emailthecode/install-report.json');

    for (const file of [envFile, dnsEnv, unit, nginx, nginxLink, postfix, opendkimConf, privateKey, publicKey, dnsPage, reportFile]) {
      assert.ok(fs.existsSync(file), 'missing ' + file);
    }

    assert.equal(modeOf(envFile), 0o600);
    assert.equal(modeOf(dnsEnv), 0o640);
    assert.equal(modeOf(privateKey), 0o600);

    const env = readEnv(envFile);
    assert.match(env.EMAILTHECODE_API_KEY, /^[0-9a-f]{64}$/);
    assert.equal(env.EMAILTHECODE_SMTP_HOST, '127.0.0.1');
    assert.equal(env.EMAILTHECODE_SMTP_PORT, '25');
    assert.equal(env.EMAILTHECODE_PORT, '3100');
    assert.equal(env.EMAILTHECODE_ALLOWED_FROM_DOMAINS, 'example.com');

    const dns = readEnv(dnsEnv);
    assert.equal(dns.EMAILTHECODE_DOMAIN, 'example.com');
    assert.equal(dns.EMAILTHECODE_MAIL_HOST, 'mail.example.com');
    assert.equal(dns.EMAILTHECODE_PUBLIC_IP, '203.0.113.10');
    assert.equal(dns.EMAILTHECODE_IPV6, '2001:db8::25');
    assert.equal(dns.EMAILTHECODE_TEST_HOST, 'mail.example.com');
    assert.equal(dns.EMAILTHECODE_TEST_RECIPIENT, 'test@example.net');
    assert.equal(dns.EMAILTHECODE_NGINX, 'yes');
    assert.equal(dns.EMAILTHECODE_TLS, 'yes');
    assert.match(dns.EMAILTHECODE_SPF, /ip4:203\.0\.113\.10/);
    assert.match(dns.EMAILTHECODE_SPF, /ip6:2001:db8::25/);
    assert.match(dns.EMAILTHECODE_DMARC, /v=DMARC1; p=none/);

    const unitText = fs.readFileSync(unit, 'utf8');
    assert.match(unitText, /^User=emailthecode$/m);
    assert.match(unitText, /^Group=emailthecode$/m);
    assert.match(unitText, /^EnvironmentFile=\/etc\/emailthecode\/emailthecode\.env$/m);
    assert.match(unitText, /^ExecStart=\S+ .*\/bin\/emailthecode\.js serve$/m);
    assert.doesNotMatch(unitText, /\/root\/\.nvm/);
    assert.match(unitText, /^ReadWritePaths=\/var\/log\/emailthecode$/m);
    assert.match(unitText, /^NoNewPrivileges=true$/m);
    assert.match(unitText, /^ProtectSystem=strict$/m);

    const nginxText = fs.readFileSync(nginx, 'utf8');
    assert.match(nginxText, /EmailTheCode managed/);
    assert.match(nginxText, /server_name api\.example\.com;/);
    assert.match(nginxText, /proxy_pass http:\/\/127\.0\.0\.1:3100;/);
    assert.equal(fs.readlinkSync(nginxLink), '../sites-available/emailthecode.conf');

    const postfixText = fs.readFileSync(postfix, 'utf8');
    assert.match(postfixText, /^inet_interfaces = loopback-only$/m);
    assert.match(postfixText, /^mydestination = localhost$/m);
    assert.match(postfixText, /^smtpd_milters = inet:127\.0\.0\.1:12301$/m);
    assert.match(postfixText, /^non_smtpd_milters = inet:127\.0\.0\.1:12301$/m);
    assert.doesNotMatch(postfixText, /relayhost\s*=\s*\S/);
    assert.equal((postfixText.match(/^inet_interfaces\s*=/gm) || []).length, 1);

    const odkimText = fs.readFileSync(opendkimConf, 'utf8');
    assert.match(odkimText, /EmailTheCode managed/);
    assert.match(odkimText, /^Socket inet:12301@localhost$/m);
    assert.match(odkimText, /^KeyTable refile:\/etc\/opendkim\/key\.table$/m);
    assert.match(odkimText, /^SigningTable refile:\/etc\/opendkim\/signing\.table$/m);
    assert.match(odkimText, /^InternalHosts refile:\/etc\/opendkim\/trusted\.hosts$/m);

    const keyTable = fs.readFileSync(path.join(root, 'etc/opendkim/key.table'), 'utf8');
    assert.match(keyTable, /^mail example\.com:mail:\/etc\/opendkim\/keys\/example\.com\/mail\.private$/m);
    const signingTable = fs.readFileSync(path.join(root, 'etc/opendkim/signing.table'), 'utf8');
    assert.match(signingTable, /^\*example\.com mail$/m);
    const trusted = fs.readFileSync(path.join(root, 'etc/opendkim/trusted.hosts'), 'utf8');
    assert.match(trusted, /^127\.0\.0\.1$/m);
    assert.match(trusted, /^mail\.example\.com$/m);

    assert.equal(privateKeyBits(privateKey), 2048);
    const publicText = fs.readFileSync(publicKey, 'utf8');
    assert.match(publicText, /v=DKIM1/);
    assert.match(publicText, /p=/);

    const page = fs.readFileSync(dnsPage, 'utf8');
    assert.match(page, /mail\._domainkey/);
    assert.match(page, /_dmarc/);
    assert.match(page, /AAAA/);
    assert.match(page, /2001:db8::25/);
    assert.match(page, /203\.0\.113\.10/);
    assert.match(page, /Cloudflare/);
    assert.match(page, /Hetzner Cloud/);
    assert.match(page, /Do not change MX/);
    assert.match(page, /exactly one SPF/i);
    assert.match(page, /PTR\/reverse-DNS/);
    assert.doesNotMatch(page, /BEGIN PRIVATE KEY/);

    const reportText = fs.readFileSync(reportFile, 'utf8');
    assert.doesNotMatch(reportText, new RegExp(env.EMAILTHECODE_API_KEY));
    assert.doesNotMatch(reportText, /BEGIN PRIVATE KEY/);
    const stored = JSON.parse(reportText);
    assert.equal(stored.status, 'ok');
    assert.equal(stored.paths.dns_page, dnsPage);

    assert.equal(result.stdout.includes(env.EMAILTHECODE_API_KEY), false);
    assert.equal(result.stderr.includes(env.EMAILTHECODE_API_KEY), false);
    assert.equal(page.includes(env.EMAILTHECODE_API_KEY), false);

    const checks = Object.fromEntries(report.checks.map((check) => [check.name, check.status]));
    assert.equal(checks.env_permissions, 'pass');
    assert.equal(checks.dkim_key, 'pass');
    assert.equal(checks.dkim_signing, 'pass');
    assert.equal(checks.opendkim_testkey, 'skip');
    assert.equal(checks.postfix_loopback, 'pass');
    assert.equal(checks.opendkim_config, 'pass');
    assert.equal(checks.service_active, 'skip');
    assert.equal(checks.test_email, 'skip');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('a second apply is idempotent and preserves secrets and the DKIM key', () => {
  const root = makeRoot('et-idempotent');
  try {
    const first = applyStaging(root, APPLY_EXTRA);
    assert.equal(first.status, 0, first.stderr);
    const firstReport = parseJsonOutput(first);
    assert.equal(firstReport.status, 'ok');

    const envFile = path.join(root, 'etc/emailthecode/emailthecode.env');
    const privateKey = path.join(root, 'etc/opendkim/keys/example.com/mail.private');
    const apiKey = readEnv(envFile).EMAILTHECODE_API_KEY;
    const keyHash = hashFile(privateKey);
    const keyMode = modeOf(privateKey);

    const second = applyStaging(root, APPLY_EXTRA);
    assert.equal(second.status, 0, second.stderr + '\n' + second.stdout);
    const secondReport = parseJsonOutput(second);
    assert.equal(secondReport.status, 'ok');
    assert.equal(secondReport.preexisting.install, true);
    assert.equal(secondReport.preexisting.postfix, true);
    assert.equal(secondReport.preexisting.opendkim, false);
    assert.equal(readEnv(envFile).EMAILTHECODE_API_KEY, apiKey);
    assert.equal(hashFile(privateKey), keyHash);
    assert.equal(modeOf(privateKey), keyMode);
    assert.equal(second.stdout.includes(apiKey), false);

    const postfixText = fs.readFileSync(path.join(root, 'etc/postfix/main.cf'), 'utf8');
    assert.equal((postfixText.match(/^inet_interfaces\s*=/gm) || []).length, 1);
    assert.equal((postfixText.match(/^smtpd_milters\s*=/gm) || []).length, 1);
    const odkimText = fs.readFileSync(path.join(root, 'etc/opendkim.conf'), 'utf8');
    assert.equal((odkimText.match(/^Socket /gm) || []).length, 1);
    assert.equal((odkimText.match(/^KeyTable /gm) || []).length, 1);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('staging verify returns a pass/fail report without network access', () => {
  const root = makeRoot('et-verify');
  try {
    const applied = applyStaging(root, APPLY_EXTRA);
    assert.equal(applied.status, 0, applied.stderr);
    const result = runScript('agent-install.sh', ['--verify', '--json', '--root', root]);
    assert.equal(result.status, 0, result.stderr + '\n' + result.stdout);
    const report = parseJsonOutput(result);
    assert.equal(report.status, 'ok');
    assert.equal(report.mode, 'verify');
    assert.ok(report.checks.some((check) => check.name === 'dkim_signing' && check.status === 'pass'));
    assert.ok(report.checks.some((check) => check.name === 'dns_checks' && check.status === 'skip'));
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
