# Agent installation guide

`deploy/agent-install.sh` is the non-interactive companion to
`deploy/install.sh`. It installs the same thing: **local Postfix + OpenDKIM
only**. There is no SMTP-relay mode in the installer.

Use it from an AI agent, a provisioning script, or CI. It never prompts in
`--json` mode and never prints secret values.

## Ready-to-paste agent prompt

Replace the placeholder values before sending this to an agent.

```text
You are installing EmailTheCode 0.3.1 on an Ubuntu/Debian host.

Use the repository's agent installer. Do not configure an SMTP relay and do not
change MX records. The target is local Postfix + OpenDKIM only.

Run this first (plan mode writes nothing):

  bash deploy/agent-install.sh --plan --json \
    --root /tmp/opencode/emailthecode-stage \
    --domain example.com \
    --mail-host mail.example.com \
    --ip 203.0.113.10 \
    --test-host mail.example.com \
    --test-recipient you@example.net \
    --dns-provider Cloudflare \
    --ptr-provider "Hetzner Cloud" \
    --nginx --tls

Read the JSON. If status is "needs_input" (exit 2), fill every field in
"missing" and run the plan again. If status is "preflight_failed" (exit 3), read
"errors" and fix them; use --force only if the host is dedicated to this
installation. Do not invent values.

When the plan is clean, run the same command with --apply instead of --plan.
Keep --json. Never print the API key, private keys, or env-file contents.
Capture the JSON report as the source of truth.

Then run:

  bash deploy/agent-install.sh --verify --json --root /tmp/opencode/emailthecode-stage

The installation is complete only when the apply/verify report status is "ok"
and the critical checks pass. DNS checks may stay failed until the user adds the
records; report that clearly and tell the user to open the DNS page path from
paths.dns_page. Do not claim DKIM/SPF/DMARC pass until --verify says so.

Do not push, publish, or deploy anything outside the host. Do not remove
Postfix/OpenDKIM unless the task explicitly asks for it. If a command exits 4,
read paths.report (install-report.json) and report the failed checks and errors.
```

## Modes

| Mode | What it does | Exit codes |
|---|---|---|
| `--plan` (default) | Validate configuration and print planned actions. No writes. | 0 / 2 / 3 |
| `--apply` | Install or upgrade. Writes `install-report.json`. | 0 / 2 / 3 / 4 |
| `--verify` | Checks service, Postfix, OpenDKIM, DKIM signing, DNS, API, test email. Writes a verify report. | 0 / 2 / 3 / 4 |
| `--uninstall` | Stops/removes EmailTheCode; leaves Postfix and OpenDKIM. | 0 / 2 / 3 |

`--plan` is the default when no mode is given.

## Exact configuration fields

These are the fields in the JSON report's `config` object and the matching CLI
flags.

| JSON field | CLI flag | Required | Default | Validation |
|---|---|---|---|---|
| `domain` | `--domain` | yes | — | DNS name |
| `mail_host` | `--mail-host` | yes (derived) | `mail.<domain>` | DNS name |
| `public_ipv4` | `--ip` | yes | — | IPv4 |
| `ipv6` | `--ipv6` | no | empty | IPv6 |
| `dkim_selector` | `--dkim-selector` | no | `mail` | DNS label (`A-Za-z0-9_-`, max 63) |
| `dmarc_policy` | `--dmarc-policy` | no | `none` | `none`, `quarantine`, `reject` |
| `dmarc_rua` | `--dmarc-rua` | no | `mailto:dmarc@<domain>` | mailto or address |
| `spf` | `--spf` | no | generated | one SPF record, max 512 chars |
| `dns_provider` | `--dns-provider` | no | `Other` | Namecheap, Cloudflare, Hetzner, IONOS, Other |
| `ptr_provider` | `--ptr-provider` | no | `Other` | free text |
| `test_host` | `--test-host` | no | `mail_host` | DNS name |
| `test_recipient` | `--test-recipient` | **yes** | — | email address |
| `api_host` | `--api-host` | no | `api.<domain>` | DNS name |
| `api_port` | `--api-port` | no | `3100` | 1–65535 |
| `allowed_from_domains` | `--allowed-from-domains` | no | `<domain>` | comma-separated domains |
| `nginx` | `--nginx` / `--no-nginx` | no | true | boolean |
| `tls` | `--tls` / `--no-tls` | no | true | boolean |
| `brand` | `--brand` | no | `EmailTheCode` | free text |
| `node_major` | `--node-major` | no | `22` | 18, 20, or 22 |

Additional flags:

- `--spf-include <domains>` — comma-separated extra SPF includes.
- `--dns-provider-steps <text>` — override the provider navigation text.
- `--certbot-email <email>` — Let's Encrypt account email (default
  `admin@<domain>`).
- `--extra-a <host=ip,...>` — extra A records on the DNS page.
- `--notes <a|b|c>` — extra notes on the DNS page.

Automation flags:

- `--json` — JSON only; never prompts.
- `--yes` — accept defaults; never prompts.
- `--root <dir>` — stage all files below `<dir>`; no apt, systemctl, useradd,
  chown, nginx, certbot, or DNS. This is the required mode for CI.
- `--force` — take over existing Postfix/OpenDKIM/nginx configuration.
- `--skip-apt`, `--skip-npm`, `--with-npm`, `--skip-verify`, `--skip-test`,
  `--no-start`, `--no-dns-check`, `--dns-check`, `--verbose`.

## Exit codes

| Code | Meaning | Agent action |
|---|---|---|
| `0` | OK | Continue; on apply/verify, read `checks`. |
| `2` | Needs input / usage error | Fill `missing` and re-run; do not prompt a user in JSON mode. |
| `3` | Preflight failed | Read `errors`; fix OS/root/conflicts/invalid values. Use `--force` only for a dedicated host. |
| `4` | Apply or verify failed | Read `paths.report` (`install-report.json`) and `checks`/`errors`. |

## Plan output

```json
{
  "status": "ok",
  "mode": "plan",
  "exit_code": 0,
  "version": "0.3.1",
  "root": "/tmp/opencode/emailthecode-stage/",
  "staging": true,
  "config": {
    "domain": "example.com",
    "mail_host": "mail.example.com",
    "public_ipv4": "203.0.113.10",
    "ipv6": "",
    "dkim_selector": "mail",
    "dmarc_policy": "none",
    "dmarc_rua": "mailto:dmarc@example.com",
    "spf": "v=spf1 ip4:203.0.113.10 ~all",
    "dns_provider": "Cloudflare",
    "ptr_provider": "Hetzner Cloud",
    "test_host": "mail.example.com",
    "test_recipient": "you@example.net",
    "api_host": "api.example.com",
    "api_port": "3100",
    "allowed_from_domains": "example.com",
    "nginx": true,
    "tls": true,
    "brand": "EmailTheCode",
    "node_major": "22"
  },
  "paths": {
    "app_dir": "/tmp/opencode/emailthecode-stage/opt/emailthecode",
    "env_file": "/tmp/opencode/emailthecode-stage/etc/emailthecode/emailthecode.env",
    "dns_env": "/tmp/opencode/emailthecode-stage/etc/emailthecode/dns.env",
    "systemd_unit": "/tmp/opencode/emailthecode-stage/etc/systemd/system/emailthecode.service",
    "nginx_conf": "/tmp/opencode/emailthecode-stage/etc/nginx/sites-available/emailthecode.conf",
    "postfix_main": "/tmp/opencode/emailthecode-stage/etc/postfix/main.cf",
    "opendkim_conf": "/tmp/opencode/emailthecode-stage/etc/opendkim.conf",
    "dkim_key_dir": "/tmp/opencode/emailthecode-stage/etc/opendkim/keys/example.com",
    "dns_page": "/tmp/opencode/emailthecode-stage/etc/emailthecode/dnsupdate.html",
    "report": "/tmp/opencode/emailthecode-stage/etc/emailthecode/install-report.json",
    "log_dir": "/tmp/opencode/emailthecode-stage/var/log/emailthecode"
  },
  "preexisting": {
    "postfix": false,
    "opendkim": false,
    "nginx": false,
    "install": false
  },
  "actions": [
    "Install application files in /opt/emailthecode",
    "Write /etc/emailthecode/emailthecode.env (mode 600) and dns.env",
    "Generate a 2048-bit DKIM key for mail._domainkey.example.com",
    "Write /etc/opendkim.conf and KeyTable/SigningTable/trusted.hosts",
    "Apply send-only Postfix settings (loopback-only, no relay, milter 12301)",
    "Install and start /etc/systemd/system/emailthecode.service",
    "Configure nginx reverse proxy for api.example.com -> 127.0.0.1:3100",
    "Request a TLS certificate with certbot for api.example.com (if DNS is ready)",
    "Generate the DNS walkthrough at /etc/emailthecode/dnsupdate.html",
    "Run service, Postfix, OpenDKIM, DKIM, and DNS verification"
  ],
  "changed": [],
  "checks": [],
  "warnings": [],
  "errors": [],
  "missing": [],
  "next_steps": []
}
```

`paths` are always the files for the selected root. With `--root`, the same
production paths are reported under that root (for example
`/tmp/.../etc/emailthecode/emailthecode.env`).

## Needs-input output

```json
{
  "status": "needs_input",
  "mode": "plan",
  "exit_code": 2,
  "missing": ["test_recipient"],
  "config": { "...": "..." },
  "paths": { "...": "..." }
}
```

Nothing is written. Re-run with the missing flags.

## Apply

```bash
sudo bash deploy/agent-install.sh --apply --json \
  --domain example.com \
  --mail-host mail.example.com \
  --ip 203.0.113.10 \
  --test-recipient you@example.net \
  --dns-provider Cloudflare \
  --ptr-provider "Hetzner Cloud" \
  --nginx --tls
```

The report is written to `/etc/emailthecode/install-report.json`. It contains:

- `status`: `ok`, `ok_with_warnings`, `preflight_failed`, or `error`.
- `checks`: objects with `name`, `status` (`pass`/`fail`/`skip`), `detail`, and
  `critical`.
- `warnings`, `errors`, `actions`, `preexisting`, `paths`, `config`,
  `next_steps`.
- No API key, private key, or SMTP password.

A successful apply can still have failed DNS checks; DNS may not be published
yet. Critical checks are service/env/Postfix/OpenDKIM/DKIM signing. DNS checks
are advisory in apply mode and strict in `--verify`.

## Verify

```bash
sudo bash deploy/agent-install.sh --verify --json
```

Exit 4 if any check fails. Checks include:

- `env_permissions` (mode 600), `api_key` present (value never shown),
  `local_postfix` (loopback).
- `systemd_unit`, `service_active`.
- `postfix_loopback`, `postfix_milter` (12301), `postfix_relay` empty.
- `opendkim_config`, `opendkim_testkey` (published DNS key), `dkim_key`,
  `dkim_signing`, `opendkim_active`.
- `nginx`, `nginx_config_test`.
- `api_health`, `doctor`.
- `dns_a`, `dns_aaaa`, `dns_spf`, `dns_spf_count`, `dns_dkim`, `dns_dmarc`,
  `dns_ptr`, `dns_mx`.
- `test_email` (unless `--skip-test`).

Use `--no-dns-check` for offline verification, or `--skip-test` to avoid sending
mail.

## Change settings

```bash
sudo bash deploy/change-configs.sh --json --yes \
  --test-recipient new@example.net \
  --dmarc-policy quarantine \
  --restart
```

The API key is preserved unless `--rotate-api-key` is passed. The DKIM key is
preserved unless the domain/selector changed or `--regen-dkim` is passed. The
DNS page is regenerated. `--plan` shows the diff without writing.

## Uninstall

```bash
sudo bash deploy/agent-install.sh --uninstall --json
```

Removes the EmailTheCode service, application, environment (including the API
key and DNS page), and the managed nginx site. Postfix, OpenDKIM, their
configuration, and DKIM keys are intentionally retained. The report is written
to `/tmp/emailthecode-uninstall-report.json` (or the staging root equivalent).

## Safety rules for agents

1. Never configure an SMTP relay. The installer is local Postfix + OpenDKIM.
2. Do not change MX records. This is a send-only host.
3. Keep exactly one SPF record at the apex.
4. PTR is configured at the hosting provider, not the DNS provider.
5. Never print `EMAILTHECODE_API_KEY`, `*.private`, or env-file contents.
6. Do not use `--force` on a host with an existing mail server unless the user
   explicitly confirms the takeover.
7. Use `--root` for dry runs and CI. `--plan` writes nothing.
8. Treat exit 2 as "ask for these fields", not "retry blindly".
9. Do not claim DKIM/SPF/DMARC pass until `--verify` reports pass.
10. DNS can take time; report pending records instead of changing unrelated DNS.
