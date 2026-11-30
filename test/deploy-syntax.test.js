'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const path = require('node:path');

const DEPLOY = path.join(__dirname, '..', 'deploy');
const SCRIPTS = [
  'install.sh',
  'agent-install.sh',
  'change-configs.sh',
  'lib/common.sh',
  'lib/install-core.sh',
];

test('all deploy shell scripts pass bash -n', () => {
  for (const script of SCRIPTS) {
    const result = spawnSync('bash', ['-n', path.join(DEPLOY, script)], { encoding: 'utf8' });
    assert.equal(result.status, 0, script + ': ' + result.stderr);
  }
});

test('deploy templates contain the expected placeholders', () => {
  const fs = require('node:fs');
  const expectations = [
    ['systemd/emailthecode.service', /@@NODE_BIN@@/, /@@APP_DIR@@/],
    ['nginx/emailthecode.conf', /@@API_HOST@@/, /@@API_PORT@@/],
    ['postfix/send-only.cf', /@@MAIL_HOST@@/, /inet_interfaces = loopback-only/],
    ['opendkim/opendkim.conf', /@@OPENDKIM_DIR@@/, /inet:12301@localhost/],
  ];
  for (const [file, ...patterns] of expectations) {
    const text = fs.readFileSync(path.join(DEPLOY, file), 'utf8');
    for (const pattern of patterns) assert.match(text, pattern);
  }
});
