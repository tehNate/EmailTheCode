# Install EmailTheCode (Ubuntu / Debian)

EmailTheCode 0.3.0 ships a one-command installer for a **send-only local
Postfix + OpenDKIM** host. It does not configure an SMTP relay, does not change
MX records, and does not touch an inbound mail provider.

```bash
# From a checkout or an installed package:
sudo bash deploy/install.sh
```

The installer is interactive and prompts for every missing value. To preview
everything first:

```bash
bash deploy/install.sh --plan
```

To run the exact same engine non-interactively (for an AI agent or CI):

```bash
sudo bash deploy/agent-install.sh --apply --json \
  --domain example.com \
  --ip 203.0.113.10 \
  --test-recipient you@example.net
```

The DNS walkthrough is written to `/etc/emailthecode/dnsupdate.html` and
`/etc/emailthecode/dnsupdate.txt`. It is public DNS data only — no keys.

## What it installs

| Piece | Detail |
|---|---|
| Node.js | Existing Node 18+ is kept. If missing, NodeSource installs the requested major (default 22). A Node under `/root/.nvm` is not used by the service. |
| System user | `emailthecode` (system user, no login shell) |
| Application | `/opt/emailthecode` (package files and production dependencies) |
| Secrets | `/etc/emailthecode/emailthecode.env`, mode `600`, owner `root:emailthecode` |
| DNS/setup settings | `/etc/emailthecode/dns.env`, mode `640` (no secrets) |
| Log | `/var/log/emailthecode/emailthecode.jsonl` (metadata only) |
| systemd | `/etc/systemd/system/emailthecode.service`, hardened, `emailthecode` user |
| Postfix | Send-only: `inet_interfaces = loopback-only`, `mydestination = localhost`, no relayhost |
| OpenDKIM | 2048-bit key, signing on `127.0.0.1:12301`, Postfix milters wired to it |
| nginx (optional) | Reverse proxy for the API host, optional certbot TLS |
| DNS page | `/etc/emailthecode/dnsupdate.html` and `.txt` |
| Report | `/etc/emailthecode/install-report.json` (no secrets) |

The API listens on `127.0.0.1:3100` by default and sends through the local
Postfix on `127.0.0.1:25`. This is loopback-only local delivery, not an external
relay.

## Requirements

- Ubuntu 22.04/24.04 or Debian 12 (other Debian-family hosts need `--force`).
- root access (`sudo`).
- A sending domain that you control at a DNS provider.
- A public IPv4 for the host. IPv6 is optional.
- Outbound TCP 25 allowed by the provider firewall. Many VPS providers block it
  by default; ask them to unblock it for a mail server.
- A test mailbox you can read (Gmail, Proton, etc.). Do **not** use an address
  at the send-only domain as the test recipient unless you also run inbound
  mail for it.
- DNS access to add A/AAAA, TXT (SPF/DKIM/DMARC), and PTR/reverse DNS.

Use a dedicated host or a host where you can safely take over Postfix. The
installer refuses to overwrite a non-EmailTheCode Postfix/OpenDKIM/nginx
configuration unless you pass `--force`, and it backs up files under
`/etc/emailthecode/backups/`.

## Interactive walkthrough

Running `sudo bash deploy/install.sh` prompts for:

1. Sending domain (for example `example.com`).
2. Mail hostname (default `mail.example.com`). This becomes Postfix
   `myhostname`, the HELO name, the A/AAAA target, and the PTR target.
3. Public IPv4 (auto-detected when possible).
4. Optional public IPv6.
5. DNS provider: Namecheap, Cloudflare, Hetzner, IONOS, or Other. The provider
   navigation path is shown and stored for the DNS page.
6. PTR/hosting provider (where the IP lives).
7. DKIM selector (default `mail`).
8. DMARC policy (start with `none`) and report address
   (`mailto:dmarc@example.com` by default).
9. Extra SPF includes (normally empty for a local-only sender).
10. **Email test host** (defaults to the mail host) and **test recipient**.
11. API hostname (default `api.example.com`) and port (default `3100`).
12. Allowed `From` domains (default the sending domain).
13. nginx reverse proxy (default yes) and TLS via certbot (default yes).
14. Let's Encrypt account email and DNS page brand.

Every value can be changed later with:

```bash
sudo emailthecode config
# or
sudo bash deploy/change-configs.sh
```

## Non-interactive flags

| Flag | Meaning |
|---|---|
| `--domain <name>` | Sending domain |
| `--mail-host <name>` | Mail hostname (default `mail.<domain>`) |
| `--ip <address>` | Public IPv4 |
| `--ipv6 <address>` | Optional public IPv6 |
| `--dns-provider <name>` | Namecheap, Cloudflare, Hetzner, IONOS, or Other |
| `--dns-provider-steps <text>` | Override the provider navigation text |
| `--ptr-provider <name>` | Hosting provider for reverse DNS |
| `--dkim-selector <name>` | DKIM selector (default `mail`) |
| `--dmarc-policy <policy>` | `none`, `quarantine`, or `reject` |
| `--dmarc-rua <address>` | DMARC report address |
| `--spf-include <domains>` | Extra SPF includes, comma-separated |
| `--spf <record>` | Full SPF record override (advanced) |
| `--test-host <name>` | Host used by verification (default mail host) |
| `--test-recipient <email>` | Mailbox that receives the test message |
| `--api-host <name>` | API hostname for nginx (default `api.<domain>`) |
| `--api-port <port>` | API port (default `3100`) |
| `--allowed-from-domains <list>` | Comma-separated sender domains |
| `--nginx` / `--no-nginx` | Enable/disable nginx |
| `--tls` / `--no-tls` | Enable/disable certbot TLS |
| `--certbot-email <email>` | Let's Encrypt account email |
| `--extra-a <host=ip,...>` | Extra A records on the DNS page |
| `--notes <a\|b\|c>` | Extra notes on the DNS page |
| `--brand <name>` | DNS page brand |
| `--node-major <18\|20\|22>` | Node.js major version to install |
| `--root <dir>` | Stage every file below `<dir>`; no apt/systemctl/chown |
| `--plan`, `--dry-run` | Show the plan; write nothing |
| `--json` | Machine-readable output; never prompts |
| `--yes` | Accept defaults; never prompts |
| `--force` | Take over existing Postfix/OpenDKIM/nginx configuration |
| `--skip-apt` | Do not install packages |
| `--skip-npm` | Do not run `npm install` |
| `--skip-verify` | Skip post-install verification |
| `--skip-test` | Do not send the test email |
| `--no-start` | Configure services but do not start them |
| `--no-dns-check` / `--dns-check` | Skip/force live DNS lookups |

## DNS records (the part that makes mail deliverable)

The generated page contains the exact copy/paste values. The rules:

1. **A/AAAA for the mail host.** `mail.example.com` must point at the public
   IPv4, and at the IPv6 if you supplied one. The A record is required before a
   PTR can be useful.
2. **SPF at the apex — exactly one record.** The installer generates
   `v=spf1 ip4:<ip> [ip6:<ipv6>] [include:...] ~all`. If an SPF record already
   exists, edit it; do not add a second TXT record with `v=spf1`.
3. **DKIM at `<selector>._domainkey`.** Publish the value from
   `/etc/opendkim/keys/<domain>/<selector>.txt` as one TXT record. Do not add
   line breaks.
4. **DMARC at `_dmarc`.** Start with `p=none` and a `rua` mailbox, review
   reports, then move to `quarantine` and `reject`.
5. **PTR/reverse DNS at the hosting provider.** Set
   `<public-ip> -> mail.example.com`. This is not a DNS-provider record.

**Do not change MX records.** This host is send-only. If you use a separate
inbound provider, leave its MX records alone. Do not add MX for the mail host.

Provider-specific navigation is generated into the page. Examples:

- **Namecheap:** Domain List → domain → Manage → Advanced DNS → Add New Record.
- **Cloudflare:** DNS → Records → Add record. Set the mail host to **DNS only**
  (grey cloud); the orange-cloud proxy does not forward SMTP.
- **Hetzner:** DNS Console → domain → Add/Edit record. PTR is set on the
  server/network page, not in the DNS zone.
- **IONOS:** Domains & SSL → domain → DNS → Add record. PTR is in the
  server/cloud panel.

DNS can take minutes to hours. The installer does not fail if records are not
visible yet; it reports them and you can re-run verification later.

### Verify the records

```bash
dig +short A mail.example.com
dig +short AAAA mail.example.com
dig +short TXT example.com
dig +short TXT mail._domainkey.example.com
dig +short TXT _dmarc.example.com
dig +short -x 203.0.113.10
sudo opendkim-testkey -d example.com -s mail -vvv
```

`opendkim-testkey` checks the public DNS record against the local key. Until the
DKIM TXT record is live it will fail; that is expected.

## Verification and the test email

The installer runs:

- `emailthecode doctor` against the local SMTP and DNS.
- A local OpenDKIM signing test (`opendkim-testmsg` when available).
- Service health (`systemctl is-active` and `GET /health`).
- Postfix config checks (loopback-only, no relay, milter 12301).
- DNS checks (A/AAAA, one SPF, DKIM, DMARC, PTR, no MX on the mail host).
- A real test message to the configured test recipient (unless `--skip-test`),
  sent through the API → local Postfix → OpenDKIM.

Re-run at any time:

```bash
sudo emailthecode agent-install --verify --json
```

In the received message, check the headers for:

```text
spf=pass
dkim=pass
dmarc=pass
```

The first message can take a few minutes if DNS was just published. Check the
spam folder too. A new IP has no reputation; start with low volume.

## Upgrades and idempotent re-runs

Re-run the installer or `agent-install --apply` to upgrade:

- The API key is preserved (unless `change-configs --rotate-api-key`).
- The DKIM private key and public TXT value are preserved unless the selector or
  domain changed, or `--regen-dkim` / `--force` was used.
- Postfix/OpenDKIM/nginx managed files are updated in place.
- A timestamped backup is written under `/etc/emailthecode/backups/`.

If the host already has a non-EmailTheCode Postfix, OpenDKIM, or nginx
configuration, the installer stops with exit 3. Review the reported conflict and
use `--force` only on a host dedicated to this installation.

## Change settings later

```bash
sudo emailthecode config
```

The menu edits the domain, mail/API hosts, IPs, provider walkthrough, DKIM
selector, DMARC, SPF includes, test host/recipient, allowed From domains,
nginx/TLS, and more. Saving:

- backs up the environment/config,
- rewrites `emailthecode.env` and `dns.env`,
- regenerates the DNS page,
- restarts only when you choose to,
- runs verification.

Non-interactive:

```bash
sudo emailthecode config --json --yes \
  --dmarc-policy quarantine \
  --test-recipient you@example.net \
  --restart
```

Rotate the API key (the old key stops working):

```bash
sudo emailthecode config --rotate-api-key --restart
```

Regenerate DKIM (you must publish the new TXT record before old signatures
expire; keep the old selector until DNS propagates if you need overlap):

```bash
sudo emailthecode config --regen-dkim --restart
```

## Staging and CI

`--root` is a complete no-touch staging mode. It does not call apt, systemctl,
useradd, chown, nginx, certbot, or DNS. All files are written below the root:

```bash
sudo bash deploy/agent-install.sh --apply --json --yes \
  --root /tmp/opencode/emailthecode-stage \
  --domain example.com \
  --ip 203.0.113.10 \
  --test-recipient test@example.net
```

This is what the repository tests use. `--plan` writes nothing at all.

## Uninstall

```bash
sudo emailthecode agent-install --uninstall
```

This stops/disables `emailthecode`, removes the unit, application, environment
(including secrets), nginx site if it is EmailTheCode-managed, and leaves
Postfix and OpenDKIM installed and configured. They are shared mail services;
remove their configuration manually if the host is being retired.

## Exit codes

| Code | Meaning |
|---|---|
| `0` | Success (including a plan, or a verify with no failures) |
| `2` | Missing input / usage error |
| `3` | Preflight failed (unsupported OS, non-root, conflicting config, invalid values) |
| `4` | Apply or verification failed |

## Troubleshooting

**`Connection refused` / `Network is unreachable` on port 25.** Your VPS
provider blocks outbound SMTP. Ask them to unblock port 25 for this host.

**`opendkim-testkey` says "Revoked key" or fails.** The DKIM TXT record is not
live yet, or the selector/domain does not match. Check
`dig +short TXT <selector>._domainkey.<domain>` and the values in dns.env.

**`postfix check` complains.** Review `/var/log/mail.log` and `postconf -n`.
The installer only manages the send-only keys; other Postfix settings are left
alone.

**Mail lands in spam.** Confirm PTR matches the mail host, SPF has exactly one
record and includes the sending IP, DKIM verifies, and DMARC is present. A new
IP needs warm-up; send low volume and monitor.

**nginx/certbot failed.** The HTTP proxy still works. Point DNS at the host,
then run `certbot --nginx -d api.example.com`. The installer skips certbot when
the API host does not resolve to the configured public IPv4, to avoid failed
challenges.

**I need to see the exact settings.** `sudo cat /etc/emailthecode/dns.env` is
safe (no secrets). `sudo cat /etc/emailthecode/emailthecode.env` contains the API
key — do not paste it into a ticket or chat.

## Security notes

- `emailthecode.env` is mode `600`; the API key is generated once and never
  printed by the installer or included in reports/pages.
- The API binds to `127.0.0.1`. Use nginx + TLS for remote access; do not expose
  port 3100 directly.
- Postfix is loopback-only. There is no open relay and no public SMTP listener.
- The DKIM private key is mode `600`, owned by `opendkim`.
- The service runs as `emailthecode` with systemd sandboxing
  (`ProtectSystem=strict`, `PrivateTmp`, no capabilities, read-only home).
- The JSONL log stores metadata only, not bodies.
