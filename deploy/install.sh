#!/usr/bin/env bash
# shellcheck shell=bash
#
# EmailTheCode one-command installer for Ubuntu/Debian.
#
# Local Postfix + OpenDKIM only. No SMTP relay mode. Safe to re-run: the API
# key and DKIM key are preserved, and managed configuration blocks are updated
# in place.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/install-core.sh
. "$SCRIPT_DIR/lib/install-core.sh"

ETC_VERSION=$(node -p 'require("'"$SRC_DIR"'/package.json").version' 2>/dev/null || printf '0.3.0')
export ETC_VERSION

install_usage() {
  cat <<'EOF'
EmailTheCode installer (Ubuntu/Debian, local Postfix + OpenDKIM)

Usage:
  sudo bash deploy/install.sh [options]
  bash deploy/install.sh --root /tmp/opencode/etc-staging --plan --json [options]

This installer configures a send-only local Postfix, OpenDKIM signing on
127.0.0.1:12301, the EmailTheCode API as a hardened systemd service, and
optionally an nginx TLS reverse proxy. It never configures an SMTP relay.

Required:
  --domain <name>              Sending domain (for example example.com)
  --ip <address>               Public IPv4 of this mail host
  --test-recipient <email>     Mailbox that receives the verification message

Common options:
  --mail-host <name>           Mail hostname (default mail.<domain>)
  --ipv6 <address>             Optional public IPv6
  --dns-provider <name>        Namecheap, Cloudflare, Hetzner, IONOS, or Other
  --dns-provider-steps <text>  Override the provider navigation text
  --ptr-provider <name>        Hosting provider for reverse DNS
  --dkim-selector <name>       DKIM selector (default mail)
  --dmarc-policy <policy>      none (default), quarantine, or reject
  --dmarc-rua <address>        DMARC report address (default dmarc@<domain>)
  --spf-include <domains>      Extra SPF include domains, comma-separated
  --spf <record>               Full SPF record override (advanced)
  --test-host <name>           Host used for tests (default mail host)
  --api-host <name>            API hostname for nginx (default api.<domain>)
  --api-port <port>            API port (default 3100)
  --allowed-from-domains <l>   Comma-separated sender domains (default domain)
  --nginx / --no-nginx         Enable the nginx reverse proxy (default yes)
  --tls / --no-tls             Request a certbot certificate (default yes)
  --certbot-email <email>      Let's Encrypt account email
  --extra-a <host=ip,...>      Extra A records on the DNS page
  --notes <a|b|c>              Extra notes for the DNS page
  --brand <name>               DNS page brand (default EmailTheCode)
  --node-major <18|20|22>      Node.js major version to install (default 22)

Safety and automation:
  --root <dir>                 Stage all files below <dir> (no apt/systemctl)
  --plan, --dry-run            Show what would change; write nothing
  --json                       Machine-readable output; never prompts
  --yes                        Accept defaults; never prompts
  --force                      Take over existing Postfix/OpenDKIM/nginx config
  --skip-apt                   Do not install packages (host must be prepared)
  --skip-npm                   Do not run npm install
  --with-npm                   Run npm install even in staging
  --skip-verify                Skip post-install verification
  --skip-test                  Do not send the test email
  --no-start                   Configure services but do not start them
  --no-dns-check               Skip live DNS lookups during verification
  --dns-check                  Force live DNS lookups
  --verbose                    More diagnostic output
  -h, --help                   Show this help

Interactive mode prompts for every missing value. In --json mode it never
prompts: it returns {"status":"needs_input","missing":[...]} and exit code 2.

Exit codes: 0 ok, 2 needs input, 3 preflight failed, 4 apply failed.

The DNS walkthrough is written to /etc/emailthecode/dnsupdate.html.
EOF
}

default_domain_from_hostname() {
  local fqdn='' first rest
  fqdn=$(hostname -f 2>/dev/null || true)
  case "$fqdn" in
    ''|localhost|localhost.localdomain|*.*.*) ;;
    *.*) printf '%s' "$fqdn"; return 0 ;;
  esac
  case "$fqdn" in
    *.*.*)
      first=${fqdn%%.*}
      rest=${fqdn#*.}
      case "$first" in
        mail|smtp|mx|email|api) printf '%s' "$rest" ;;
      esac
      ;;
  esac
}

prompt_provider() {
  local choice default_steps
  prompt_choice choice "DNS provider" "Other" "Namecheap" "Cloudflare" "Hetzner" "IONOS" "Other"
  DNS_PROVIDER="$choice"
  if [ "$(lower "$DNS_PROVIDER")" = "other" ]; then
    prompt_value DNS_PROVIDER "DNS provider name (shown on the DNS page)" "Other"
  fi
  default_steps=$(provider_steps "$DNS_PROVIDER" "$MAIL_DOMAIN")
  prompt_value DNS_PROVIDER_STEPS "Provider navigation path" "$default_steps"
}

prompt_ptr_provider() {
  local choice
  prompt_choice choice "PTR / hosting provider (where the IP lives)" "Other" \
    "Hetzner Cloud" "IONOS" "DigitalOcean" "AWS EC2" "Other"
  PTR_PROVIDER="$choice"
  if [ "$(lower "$PTR_PROVIDER")" = "other" ]; then
    prompt_value PTR_PROVIDER "PTR provider name" "Other"
  fi
}

interactive_wizard() {
  local default_domain
  default_domain=$(default_domain_from_hostname)
  step "EmailTheCode installer"
  info "Local Postfix + OpenDKIM only. No SMTP relay will be configured."
  info "Press Enter to accept a default. Every setting can be changed later with: emailthecode config"

  prompt_value MAIL_DOMAIN "Sending domain (example.com)" "$default_domain" yes
  derive_defaults
  prompt_value MAIL_HOST "Mail hostname (SMTP/HELO/PTR)" "mail.$MAIL_DOMAIN" yes
  prompt_value PUBLIC_IPV4 "Public IPv4 of this host" "$(detect_public_ipv4)" yes
  prompt_value PUBLIC_IPV6 "Optional public IPv6 (blank to skip)" "$(detect_public_ipv6)"

  prompt_provider
  prompt_ptr_provider

  prompt_value DKIM_SELECTOR "DKIM selector" "mail" yes
  prompt_choice DMARC_POLICY "DMARC policy (start with none)" "none" "none" "quarantine" "reject"
  prompt_value DMARC_RUA "DMARC report address" "mailto:dmarc@$MAIL_DOMAIN"
  prompt_value SPF_INCLUDE "Extra SPF include domains (comma-separated, blank for none)" ""

  step "Verification target"
  prompt_value TEST_HOST "Email test host (usually the mail host)" "$MAIL_HOST" yes
  prompt_value TEST_RECIPIENT "Test recipient mailbox (you@example.net)" "" yes

  step "API and web"
  prompt_value API_HOST "API hostname for nginx" "api.$MAIL_DOMAIN" yes
  prompt_value API_PORT "API port" "3100" yes
  prompt_value ALLOWED_FROM_DOMAINS "Allowed From domains (comma-separated)" "$MAIL_DOMAIN" yes
  prompt_yesno ENABLE_NGINX "Install the nginx reverse proxy?" "yes"
  if [ "$ENABLE_NGINX" = "yes" ]; then
    prompt_yesno ENABLE_TLS "Request a Let's Encrypt TLS certificate with certbot?" "yes"
    if [ "$ENABLE_TLS" = "yes" ]; then
      prompt_value CERTBOT_EMAIL "Let's Encrypt account email" "admin@$MAIL_DOMAIN" yes
    fi
  fi
  prompt_value BRAND "DNS page brand" "EmailTheCode"
  prompt_value NODE_MAJOR "Node.js major version (18, 20, 22)" "22"
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain) MAIL_DOMAIN="${2:?--domain requires a value}"; shift 2 ;;
      --mail-host) MAIL_HOST="${2:?--mail-host requires a value}"; shift 2 ;;
      --ip|--public-ip) PUBLIC_IPV4="${2:?--ip requires a value}"; shift 2 ;;
      --ipv6) PUBLIC_IPV6="${2:?--ipv6 requires a value}"; shift 2 ;;
      --dns-provider) DNS_PROVIDER="${2:?--dns-provider requires a value}"; shift 2 ;;
      --dns-provider-steps) DNS_PROVIDER_STEPS="${2:?--dns-provider-steps requires a value}"; shift 2 ;;
      --ptr-provider) PTR_PROVIDER="${2:?--ptr-provider requires a value}"; shift 2 ;;
      --dkim-selector) DKIM_SELECTOR="${2:?--dkim-selector requires a value}"; shift 2 ;;
      --dmarc-policy) DMARC_POLICY="${2:?--dmarc-policy requires a value}"; shift 2 ;;
      --dmarc-rua) DMARC_RUA="${2:?--dmarc-rua requires a value}"; shift 2 ;;
      --spf-include) SPF_INCLUDE="${2:?--spf-include requires a value}"; shift 2 ;;
      --spf) SPF_RECORD="${2:?--spf requires a value}"; shift 2 ;;
      --test-host) TEST_HOST="${2:?--test-host requires a value}"; shift 2 ;;
      --test-recipient) TEST_RECIPIENT="${2:?--test-recipient requires a value}"; shift 2 ;;
      --api-host) API_HOST="${2:?--api-host requires a value}"; shift 2 ;;
      --api-port) API_PORT="${2:?--api-port requires a value}"; shift 2 ;;
      --allowed-from-domains) ALLOWED_FROM_DOMAINS="${2:?--allowed-from-domains requires a value}"; shift 2 ;;
      --nginx) ENABLE_NGINX=yes; shift ;;
      --no-nginx) ENABLE_NGINX=no; shift ;;
      --tls) ENABLE_TLS=yes; shift ;;
      --no-tls) ENABLE_TLS=no; shift ;;
      --certbot-email) CERTBOT_EMAIL="${2:?--certbot-email requires a value}"; shift 2 ;;
      --extra-a) EXTRA_A="${2:?--extra-a requires a value}"; shift 2 ;;
      --notes) NOTES="${2:?--notes requires a value}"; shift 2 ;;
      --brand) BRAND="${2:?--brand requires a value}"; shift 2 ;;
      --node-major) NODE_MAJOR="${2:?--node-major requires a value}"; shift 2 ;;
      --root) ROOT_DIR="${2:?--root requires a value}"; shift 2 ;;
      --plan|--dry-run) PLAN=1; shift ;;
      --json) JSON_OUTPUT=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      --force) FORCE=1; shift ;;
      --skip-apt) SKIP_APT=1; shift ;;
      --skip-npm) SKIP_NPM=1; shift ;;
      --with-npm) WITH_NPM=1; shift ;;
      --skip-verify) SKIP_VERIFY=1; shift ;;
      --skip-test) SKIP_TEST=1; shift ;;
      --no-start) NO_START=1; shift ;;
      --no-dns-check) DNS_CHECK=no; shift ;;
      --dns-check) DNS_CHECK=yes; shift ;;
      --verbose|-v) ETC_VERBOSE=1; shift ;;
      --version) printf '%s\n' "$ETC_VERSION"; exit 0 ;;
      -h|--help) install_usage; exit 0 ;;
      *) usage_error "unknown option: $1 (see --help)" ;;
    esac
  done
}

print_missing_human() {
  err "missing required configuration:"
  local item
  for item in "${MISSING_FIELDS[@]}"; do log "  - $item"; done
  log ""
  log "Provide these with flags or run interactively. Examples:"
  log "  --domain example.com --ip 203.0.113.10 --test-recipient you@example.net"
}

print_plan_human() {
  local action
  log ""
  log "${C_BOLD}EmailTheCode install plan${C_RESET}"
  log "  domain:      $MAIL_DOMAIN"
  log "  mail host:   $MAIL_HOST"
  log "  public IPv4: $PUBLIC_IPV4"
  if [ -n "$PUBLIC_IPV6" ]; then log "  IPv6:        $PUBLIC_IPV6"; fi
  log "  DKIM:        $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN"
  log "  SPF:         $SPF_VALUE"
  log "  DMARC:       $DMARC_VALUE"
  log "  DNS provider: $DNS_PROVIDER"
  log "  PTR provider: $PTR_PROVIDER"
  log "  test host:   $TEST_HOST"
  log "  test target: $TEST_RECIPIENT"
  log "  API:         $API_HOST -> 127.0.0.1:$API_PORT (nginx: $ENABLE_NGINX, TLS: $ENABLE_TLS)"
  log ""
  for action in "${ACTIONS[@]}"; do log "  - $action"; done
  log ""
  log "No changes were made (plan mode)."
}

print_human_summary() {
  local code="$1" entry name status detail critical
  log ""
  if [ "$code" = "0" ]; then
    ok "EmailTheCode installation finished."
  else
    err "EmailTheCode installation finished with problems (exit $code)."
  fi
  log ""
  log "  DNS walkthrough: $DNS_PAGE"
  log "  Settings:        $DNS_ENV"
  log "  Report:          $REPORT_FILE"
  log "  Test recipient:  $TEST_RECIPIENT"
  log ""
  log "  Next:"
  local step
  for step in "${NEXT_STEPS[@]}"; do log "    - $step"; done
  log ""
  log "  Verification:"
  for entry in "${CHECKS[@]}"; do
    IFS='|' read -r name status detail critical <<< "$entry"
    case "$status" in
      pass) printf '    %s %-22s %s\n' "${C_GREEN}PASS${C_RESET}" "$name" "$detail" >&2 ;;
      fail) printf '    %s %-22s %s\n' "${C_RED}FAIL${C_RESET}" "$name" "$detail" >&2 ;;
      *)    printf '    %s %-22s %s\n' "${C_DIM}SKIP${C_RESET}" "$name" "$detail" >&2 ;;
    esac
  done
  if [ ${#WARNINGS[@]} -gt 0 ]; then
    log ""
    log "  Warnings:"
    local w
    for w in "${WARNINGS[@]}"; do log "    - $w"; done
  fi
  log ""
  log "  Re-run verification any time:"
  log "    emailthecode agent-install --verify --json"
}

preparse_root() {
  local arg
  while [ $# -gt 0 ]; do
    case "$1" in
      --root)
        ROOT_DIR="${2:-}"
        shift 2 || shift
        ;;
      *) shift ;;
    esac
  done
}

main() {
  reset_config_defaults
  preparse_root "$@"
  if [ -n "${ROOT_DIR:-}" ] && [ "$ROOT_DIR" != "/" ]; then
    ROOT_DIR=$(abspath "$ROOT_DIR")
  fi
  # Existing settings become defaults on an upgrade; explicit flags win.
  load_existing_config
  parse_args "$@"
  normalize_config
  derive_defaults
  core_init_paths

  if [ "$PLAN" != "1" ] && [ "$JSON_OUTPUT" != "1" ] && [ "$ASSUME_YES" != "1" ] && is_interactive; then
    interactive_wizard
  fi

  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting
  core_init_paths

  if ! core_missing_or_preflight; then
    local mode="apply"
    if [ "$PLAN" = "1" ]; then mode="plan"; fi
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "needs_input" "$mode" 2
    else
      print_missing_human
    fi
    exit 2
  fi

  if [ "$PLAN" = "1" ]; then
    core_plan_actions
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "ok" "plan" 0
    else
      print_plan_human
    fi
    exit 0
  fi

  if ! validation=$(validate_config); then
    if [ "$JSON_OUTPUT" = "1" ]; then
      while IFS= read -r line; do
        if [ -n "$line" ]; then add_error "$line"; fi
      done <<< "$validation"
      core_plan_actions
      render_report_json "preflight_failed" "apply" 3
    else
      err "configuration is invalid:"
      printf '%s\n' "$validation" >&2
    fi
    exit 3
  fi

  set +e
  core_apply
  code=$?
  set -e
  if [ "$JSON_OUTPUT" != "1" ]; then
    print_human_summary "$code"
  fi
  exit "$code"
}

main "$@"
