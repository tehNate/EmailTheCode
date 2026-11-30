#!/usr/bin/env bash
# shellcheck shell=bash
#
# Non-interactive companion to install.sh for AI agents and automation.
#
# Modes:
#   --plan       Show what would change (default). Writes nothing.
#   --apply      Install/upgrade. Writes <root>/etc/emailthecode/install-report.json.
#   --verify     Re-check the service, Postfix, OpenDKIM, DKIM, and DNS.
#   --uninstall  Remove the EmailTheCode service/app/env (Postfix/OpenDKIM stay).
#
# --json never prompts. Missing values produce:
#   {"status":"needs_input","missing":[...]}  with exit code 2.
#
# Exit codes: 0 ok, 2 needs input, 3 preflight failed, 4 apply/verify failed.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/install-core.sh
. "$SCRIPT_DIR/lib/install-core.sh"

ETC_VERSION=$(node -p 'require("'"$SRC_DIR"'/package.json").version' 2>/dev/null || printf '0.3.0')
export ETC_VERSION

MODE="plan"

agent_usage() {
  cat <<'EOF'
EmailTheCode agent installer (non-interactive, JSON-friendly)

Usage:
  deploy/agent-install.sh --plan  [config flags] [--json]
  deploy/agent-install.sh --apply [config flags] [--json] [--yes]
  deploy/agent-install.sh --verify [config flags] [--json]
  deploy/agent-install.sh --uninstall [--json] [--root <dir>]

Modes:
  --plan        Default. Validate and print the planned actions; no writes.
  --apply       Install or upgrade (local Postfix + OpenDKIM only).
  --verify      Re-check service, Postfix, OpenDKIM, DKIM signing, DNS records.
  --uninstall   Stop/remove EmailTheCode; Postfix and OpenDKIM are retained.

Required configuration for --plan/--apply (missing values -> exit 2):
  domain               Sending domain, for example example.com
  mail_host            Mail hostname; default mail.<domain>
  public_ipv4          Public IPv4 address of this host
  test_recipient       Mailbox that receives the test message

Config flags:
  --domain <name>              Sending domain
  --mail-host <name>           Mail hostname
  --ip <address>               Public IPv4
  --ipv6 <address>             Optional public IPv6
  --dns-provider <name>        Namecheap, Cloudflare, Hetzner, IONOS, or Other
  --dns-provider-steps <text>  Provider navigation text
  --ptr-provider <name>        Hosting provider for reverse DNS
  --dkim-selector <name>       DKIM selector (default mail)
  --dmarc-policy <policy>      none, quarantine, or reject
  --dmarc-rua <address>        DMARC report address
  --spf-include <domains>      Extra SPF includes, comma-separated
  --spf <record>               Full SPF record override
  --test-host <name>           Host used for verification (default mail host)
  --test-recipient <email>     Test recipient
  --api-host <name>            API hostname (default api.<domain>)
  --api-port <port>            API port (default 3100)
  --allowed-from-domains <l>   Comma-separated sender domains
  --nginx / --no-nginx         nginx reverse proxy (default yes)
  --tls / --no-tls             certbot TLS (default yes)
  --certbot-email <email>      Let's Encrypt account email
  --extra-a <host=ip,...>      Extra A records
  --notes <a|b|c>              Extra DNS page notes
  --brand <name>               DNS page brand
  --node-major <18|20|22>      Node.js major version (default 22)

Automation:
  --json                       JSON only; never prompts
  --yes                        Accept defaults; never prompts
  --root <dir>                 Stage all files below <dir> (no apt/systemctl/chown)
  --force                      Take over existing Postfix/OpenDKIM/nginx config
  --skip-apt                   Do not install packages
  --skip-npm                   Do not run npm install
  --with-npm                   Run npm install even in staging
  --skip-verify                Skip verification after apply
  --skip-test                  Do not send the test email
  --no-start                   Configure but do not start EmailTheCode
  --no-dns-check / --dns-check Control live DNS lookups
  --verbose                    More diagnostics
  -h, --help                   Show this help

Interactive TTY (without --json/--yes) prompts for missing values. In --json
mode, a missing value returns exactly:
  {"status":"needs_input","missing":["test_recipient"],...}
with exit code 2.

Exit codes: 0 ok, 2 needs input, 3 preflight failed, 4 apply/verify failed.
EOF
}

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --plan) MODE=plan; PLAN=1; shift ;;
      --apply) MODE=apply; PLAN=0; shift ;;
      --verify) MODE=verify; PLAN=0; shift ;;
      --uninstall) MODE=uninstall; PLAN=0; shift ;;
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
      -h|--help) agent_usage; exit 0 ;;
      *) usage_error "unknown option: $1 (see --help)" ;;
    esac
  done
}

preparse_root() {
  local arg
  while [ $# -gt 0 ]; do
    case "$1" in
      --root) ROOT_DIR="${2:-}"; shift 2 || shift ;;
      *) shift ;;
    esac
  done
}

agent_prompt_missing() {
  # Only called in an interactive TTY without --json/--yes.
  if [ -z "$MAIL_DOMAIN" ]; then
    prompt_value MAIL_DOMAIN "Sending domain (example.com)" "" yes
  fi
  derive_defaults
  if [ -z "$MAIL_HOST" ]; then
    prompt_value MAIL_HOST "Mail hostname" "mail.$MAIL_DOMAIN" yes
  fi
  if [ -z "$PUBLIC_IPV4" ]; then
    prompt_value PUBLIC_IPV4 "Public IPv4" "$(detect_public_ipv4)" yes
  fi
  if [ -z "$TEST_RECIPIENT" ]; then
    prompt_value TEST_RECIPIENT "Test recipient mailbox" "" yes
  fi
  derive_defaults
  if [ -z "$TEST_HOST" ]; then
    prompt_value TEST_HOST "Email test host" "$MAIL_HOST" yes
  fi
  if [ -z "$API_HOST" ]; then
    prompt_value API_HOST "API hostname" "api.$MAIL_DOMAIN" yes
  fi
  if [ -z "$API_PORT" ]; then
    prompt_value API_PORT "API port" "3100" yes
  fi
  if [ -z "$ALLOWED_FROM_DOMAINS" ]; then
    prompt_value ALLOWED_FROM_DOMAINS "Allowed From domains" "$MAIL_DOMAIN" yes
  fi
  if [ -z "$DNS_PROVIDER_STEPS" ]; then
    prompt_value DNS_PROVIDER_STEPS "DNS provider navigation path" "$(provider_steps "$DNS_PROVIDER" "$MAIL_DOMAIN")"
  fi
  if [ -z "$PTR_PROVIDER" ]; then
    prompt_value PTR_PROVIDER "PTR/hosting provider" "Other"
  fi
}

agent_plan_human() {
  local action
  log "EmailTheCode agent install plan"
  log "  domain:      $MAIL_DOMAIN"
  log "  mail host:   $MAIL_HOST"
  log "  public IPv4: $PUBLIC_IPV4"
  log "  test target: $TEST_RECIPIENT"
  log "  API:         $API_HOST -> 127.0.0.1:$API_PORT"
  log ""
  for action in "${ACTIONS[@]}"; do log "  - $action"; done
  log ""
  log "No changes were made."
}

agent_verify_human() {
  local entry name status detail critical
  for entry in "${CHECKS[@]}"; do
    IFS='|' read -r name status detail critical <<< "$entry"
    case "$status" in
      pass) printf 'PASS %-22s %s\n' "$name" "$detail" ;;
      fail) printf 'FAIL %-22s %s\n' "$name" "$detail" ;;
      *)    printf 'SKIP %-22s %s\n' "$name" "$detail" ;;
    esac
  done
  log ""
  if [ "${VERIFY_FAILS:-0}" -gt 0 ]; then
    err "$VERIFY_FAILS check(s) failed ($VERIFY_CRITICAL_FAILS critical)"
  else
    ok "all checks passed"
  fi
}

main() {
  reset_config_defaults
  preparse_root "$@"
  if [ -n "${ROOT_DIR:-}" ] && [ "$ROOT_DIR" != "/" ]; then
    ROOT_DIR=$(abspath "$ROOT_DIR")
  fi
  load_existing_config
  parse_args "$@"
  normalize_config
  derive_defaults
  core_init_paths
  core_detect_preexisting

  if [ "$MODE" = "uninstall" ]; then
    if ! is_staging && ! is_root; then
      usage_error "uninstall requires root (or --root <dir> for staging)"
    fi
    core_uninstall
    exit 0
  fi

  if [ "$MODE" != "verify" ] && is_interactive; then
    agent_prompt_missing
    normalize_config
    derive_defaults
    core_compute_values
    core_init_paths
    core_detect_preexisting
  fi

  normalize_config
  derive_defaults
  core_compute_values
  core_init_paths
  core_detect_preexisting

  if [ "$MODE" = "verify" ] && [ ! -f "$ENV_FILE" ]; then
    add_error "no installation found at $TARGET_ENV_DIR/emailthecode.env"
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "preflight_failed" "verify" 3
    fi
    exit 3
  fi

  if ! core_missing_or_preflight; then
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "needs_input" "$MODE" 2
    else
      err "missing required configuration:"
      local item
      for item in "${MISSING_FIELDS[@]}"; do log "  - $item"; done
      log "No prompt was shown (--json/--yes/non-interactive). Pass the flags above."
    fi
    exit 2
  fi

  if [ "$MODE" = "verify" ]; then
    set +e
    core_verify_mode
    code=$?
    set -e
    if [ "$JSON_OUTPUT" != "1" ]; then agent_verify_human; fi
    exit "$code"
  fi

  if [ "$MODE" = "plan" ]; then
    if ! validation=$(validate_config); then
      while IFS= read -r line; do
        if [ -n "$line" ]; then add_error "$line"; fi
      done <<< "$validation"
      if [ "$JSON_OUTPUT" = "1" ]; then
        render_report_json "preflight_failed" "plan" 3
      else
        printf '%s\n' "$validation" >&2
      fi
      exit 3
    fi
    core_plan_actions
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "ok" "plan" 0
    else
      agent_plan_human
    fi
    exit 0
  fi

  if ! validation=$(validate_config); then
    while IFS= read -r line; do
      if [ -n "$line" ]; then add_error "$line"; fi
    done <<< "$validation"
    if [ "$JSON_OUTPUT" = "1" ]; then
      core_plan_actions
      render_report_json "preflight_failed" "apply" 3
    else
      printf '%s\n' "$validation" >&2
    fi
    exit 3
  fi

  set +e
  core_apply
  code=$?
  set -e
  if [ "$JSON_OUTPUT" != "1" ]; then
    if [ "$code" = "0" ]; then
      ok "EmailTheCode is installed. DNS walkthrough: $DNS_PAGE"
    else
      err "installation failed with exit $code"
    fi
  fi
  exit "$code"
}

main "$@"
