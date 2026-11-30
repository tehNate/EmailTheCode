# Changelog

## 0.3.1

- Installer verification now runs `opendkim-testkey` and reports a missing DKIM
  TXT record as an advisory (the record cannot exist until DNS is published).
- Hardened interactive config edits and staging cleanup.
- No API or mail-delivery behavior change; local Postfix + OpenDKIM only.

## 0.3.0

- One-command Ubuntu/Debian installer (`deploy/install.sh`) for a send-only
  **local Postfix + OpenDKIM** host. No SMTP relay mode.
- `deploy/agent-install.sh`: non-interactive `--plan`, `--apply`, `--verify`,
  `--uninstall`, `--json`, `--root`, and `--yes` with exit codes 0/2/3/4 and
  `install-report.json`. JSON mode never prompts; missing values return
  `{"status":"needs_input","missing":[...]}`.
- `deploy/change-configs.sh` (and `emailthecode config`): menu or flag-driven
  editor for every installer setting, with backups, DNS page regeneration,
  optional restart, verification, API-key rotation, and DKIM regeneration.
- Shared `deploy/lib/common.sh` and `deploy/lib/install-core.sh`: validation,
  JSON escaping, safe env-file writes, provider walkthroughs, Postfix/OpenDKIM
  conflict detection, backups, staging, and verification.
- Local Postfix send-only settings (`inet_interfaces = loopback-only`,
  `mydestination = localhost`, no relayhost, no MX changes), OpenDKIM 2048-bit
  key on `127.0.0.1:12301`, Postfix milters wired to it.
- Hardened systemd unit, optional nginx reverse proxy + certbot TLS,
  `/etc/emailthecode/emailthecode.env` mode 600, and `dns.env` for DNS/setup.
- Guided DNS walkthrough: A/AAAA, exactly one SPF at the apex, DKIM, DMARC,
  PTR at the hosting provider, provider steps for Namecheap, Cloudflare,
  Hetzner, IONOS, and Other; copy/paste HTML and text; `dig`,
  `opendkim-testkey`, `emailthecode doctor`, and test-email verification.
- Configurable email test host and test recipient in both the installer and
  the agent installer; editable later with `change-configs.sh`.
- CLI aliases: `emailthecode install`, `emailthecode agent-install`, and
  `emailthecode config`.
- DNS setup page now includes an AAAA row for the mail host when IPv6 is set.
- Docs: `docs/INSTALL.md`, `docs/AGENT_INSTALL.md`, updated README/SETUP/
  POSTFIX-OPENDKIM, and a ready-to-paste agent prompt.
- Tests: plan/needs-input/exit-code coverage, staged install, idempotent
  re-run, config changes, secret-absence checks, shell syntax, and templates.

## 0.2.0

- New `setup-page` renderer: self-contained DNS instruction page (copy buttons,
  copy-all, `.txt` download, verification commands).
- New `emailthecode setup` command. Auto-detects the domain, mail host, public
  IP, DKIM selector/key, SPF includes, and DMARC; supports provider-specific
  navigation notes, PTR guidance, extra A records, and IPv6.
- New `GET /setup` route: serves the same page from environment configuration;
  `?format=txt` returns the raw records. Public DNS data only, no secrets.
- Setup environment variables: `EMAILTHECODE_DOMAIN`, `_MAIL_HOST`,
  `_PUBLIC_IP`, `_IPV6`, `_DKIM_KEY[_FILE]`, `_SPF[_INCLUDE|_NOTE]`,
  `_DMARC[_NOTE]`, `_EXTRA_A`, `_PROVIDER[_STEPS]`, `_PTR_HOST/_PROVIDER`,
  `_PTR_SKIPPED`, `_SEND_ONLY`, `_SETUP_NOTE/_NOTES`, `_BRAND`.
- Tests cover the renderer, config parsing, and the public `/setup` route.

## 0.1.0

- Initial public package.
- `EmailTheCode` client with `emails.send` and `Resend` compatibility alias.
- SMTP relay and local sendmail delivery.
- Resend-shaped HTTP API: `POST /emails`, `GET /emails/:id`, `GET /emails`,
  `GET /health`.
- Bearer-token auth, allowed sender domains, in-memory rate limit, JSONL
  metadata log.
- `emailthecode serve`, `emailthecode send`, and `emailthecode doctor`.
- DNS/Postfix/OpenDKIM documentation.
