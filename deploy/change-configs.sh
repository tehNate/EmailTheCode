#!/usr/bin/env bash
# shellcheck shell=bash
#
# Edit an existing EmailTheCode installation.
#
# Interactive: run without flags on a TTY for a menu.
# Automation:   pass any config flags with --json (never prompts), optionally
#               --plan, --restart, --no-verify, --rotate-api-key, --regen-dkim.
#
# This script rewrites the environment/config, regenerates the DNS walkthrough,
# and can restart and verify. Secrets are preserved unless --rotate-api-key is
# given; values are never printed.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC_DIR=$(cd "$SCRIPT_DIR/.." && pwd)
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/install-core.sh
. "$SCRIPT_DIR/lib/install-core.sh"

ETC_VERSION=$(node -p 'require("'"$SRC_DIR"'/package.json").version' 2>/dev/null || printf '0.3.0')
export ETC_VERSION

CHANGED=()
FLAGS_SEEN=0
MENU=0
PLAN=0
VERIFY=1
RESTART=0
ROTATE_API_KEY=0
REGEN_DKIM=0
ORIG_MAIL_DOMAIN=''
ORIG_MAIL_HOST=''
ORIG_PUBLIC_IPV4=''
ORIG_PUBLIC_IPV6=''
ORIG_DKIM_SELECTOR=''
ORIG_DMARC_POLICY=''
ORIG_DMARC_RUA=''
ORIG_SPF_INCLUDE=''
ORIG_TEST_HOST=''
ORIG_TEST_RECIPIENT=''
ORIG_API_HOST=''
ORIG_API_PORT=''
ORIG_ALLOWED_FROM_DOMAINS=''
ORIG_ENABLE_NGINX=''
ORIG_ENABLE_TLS=''
ORIG_CERTBOT_EMAIL=''
ORIG_DNS_PROVIDER=''
ORIG_PTR_PROVIDER=''
ORIG_SPF_RECORD=''
ORIG_EXTRA_A=''
ORIG_BRAND=''
ORIG_NODE_MAJOR=''

config_usage() {
  cat <<'EOF'
EmailTheCode configuration editor

Usage:
  sudo bash deploy/change-configs.sh                 # interactive menu
  sudo bash deploy/change-configs.sh --json [flags]  # non-interactive edit
  bash deploy/change-configs.sh --root /tmp/opencode/etc-staging --plan --json

Config flags (same meanings as install.sh):
  --domain <name>              --mail-host <name>
  --ip <address>               --ipv6 <address>
  --dns-provider <name>        --dns-provider-steps <text>
  --ptr-provider <name>        --dkim-selector <name>
  --dmarc-policy <policy>      --dmarc-rua <address>
  --spf-include <domains>      --spf <record>
  --test-host <name>           --test-recipient <email>
  --api-host <name>            --api-port <port>
  --allowed-from-domains <l>   --nginx / --no-nginx
  --tls / --no-tls             --certbot-email <email>
  --extra-a <host=ip,...>      --notes <a|b|c>
  --brand <name>               --node-major <18|20|22>

Actions:
  --menu                       Force the interactive menu
  --rotate-api-key             Generate a new API key (old key stops working)
  --regen-dkim                 Generate a new DKIM key (publish the new TXT!)
  --restart / --no-restart     Restart services after saving (default no)
  --verify / --no-verify       Run verification after saving (default yes)
  --skip-test                  Do not send the verification email
  --no-dns-check / --dns-check Control live DNS lookups
  --plan                       Show the changes; write nothing
  --json                       JSON output; never prompts
  --yes                        Non-interactive; accept current values
  --root <dir>                 Staging root (no apt/systemctl/chown)
  --force                      Take over conflicting Postfix/OpenDKIM/nginx
  --verbose                    More diagnostics
  -h, --help                   This help

The DNS walkthrough is regenerated at /etc/emailthecode/dnsupdate.html.
Exit codes: 0 ok, 2 needs input, 3 preflight failed, 4 apply failed.
EOF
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

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --domain) MAIL_DOMAIN="${2:?--domain requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --mail-host) MAIL_HOST="${2:?--mail-host requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --ip|--public-ip) PUBLIC_IPV4="${2:?--ip requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --ipv6) PUBLIC_IPV6="${2:?--ipv6 requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --dns-provider) DNS_PROVIDER="${2:?--dns-provider requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --dns-provider-steps) DNS_PROVIDER_STEPS="${2:?--dns-provider-steps requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --ptr-provider) PTR_PROVIDER="${2:?--ptr-provider requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --dkim-selector) DKIM_SELECTOR="${2:?--dkim-selector requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --dmarc-policy) DMARC_POLICY="${2:?--dmarc-policy requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --dmarc-rua) DMARC_RUA="${2:?--dmarc-rua requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --spf-include) SPF_INCLUDE="${2:?--spf-include requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --spf) SPF_RECORD="${2:?--spf requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --test-host) TEST_HOST="${2:?--test-host requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --test-recipient) TEST_RECIPIENT="${2:?--test-recipient requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --api-host) API_HOST="${2:?--api-host requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --api-port) API_PORT="${2:?--api-port requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --allowed-from-domains) ALLOWED_FROM_DOMAINS="${2:?--allowed-from-domains requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --nginx) ENABLE_NGINX=yes; FLAGS_SEEN=1; shift ;;
      --no-nginx) ENABLE_NGINX=no; FLAGS_SEEN=1; shift ;;
      --tls) ENABLE_TLS=yes; FLAGS_SEEN=1; shift ;;
      --no-tls) ENABLE_TLS=no; FLAGS_SEEN=1; shift ;;
      --certbot-email) CERTBOT_EMAIL="${2:?--certbot-email requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --extra-a) EXTRA_A="${2:?--extra-a requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --notes) NOTES="${2:?--notes requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --brand) BRAND="${2:?--brand requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --node-major) NODE_MAJOR="${2:?--node-major requires a value}"; FLAGS_SEEN=1; shift 2 ;;
      --rotate-api-key) ROTATE_API_KEY=1; FLAGS_SEEN=1; shift ;;
      --regen-dkim|--regenerate-dkim-key) REGEN_DKIM=1; FLAGS_SEEN=1; shift ;;
      --restart) RESTART=1; shift ;;
      --no-restart) RESTART=0; shift ;;
      --verify) VERIFY=1; shift ;;
      --no-verify) VERIFY=0; shift ;;
      --skip-test) SKIP_TEST=1; shift ;;
      --no-dns-check) DNS_CHECK=no; shift ;;
      --dns-check) DNS_CHECK=yes; shift ;;
      --menu) MENU=1; shift ;;
      --plan|--dry-run) PLAN=1; shift ;;
      --json) JSON_OUTPUT=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      --root) ROOT_DIR="${2:?--root requires a value}"; shift 2 ;;
      --force) FORCE=1; shift ;;
      --verbose|-v) ETC_VERBOSE=1; shift ;;
      --version) printf '%s\n' "$ETC_VERSION"; exit 0 ;;
      -h|--help) config_usage; exit 0 ;;
      *) usage_error "unknown option: $1 (see --help)" ;;
    esac
  done
}

capture_original() {
  ORIG_MAIL_DOMAIN="$MAIL_DOMAIN"
  ORIG_MAIL_HOST="$MAIL_HOST"
  ORIG_PUBLIC_IPV4="$PUBLIC_IPV4"
  ORIG_PUBLIC_IPV6="$PUBLIC_IPV6"
  ORIG_DKIM_SELECTOR="$DKIM_SELECTOR"
  ORIG_DMARC_POLICY="$DMARC_POLICY"
  ORIG_DMARC_RUA="$DMARC_RUA"
  ORIG_SPF_INCLUDE="$SPF_INCLUDE"
  ORIG_TEST_HOST="$TEST_HOST"
  ORIG_TEST_RECIPIENT="$TEST_RECIPIENT"
  ORIG_API_HOST="$API_HOST"
  ORIG_API_PORT="$API_PORT"
  ORIG_ALLOWED_FROM_DOMAINS="$ALLOWED_FROM_DOMAINS"
  ORIG_ENABLE_NGINX="$ENABLE_NGINX"
  ORIG_ENABLE_TLS="$ENABLE_TLS"
  ORIG_CERTBOT_EMAIL="$CERTBOT_EMAIL"
  ORIG_DNS_PROVIDER="$DNS_PROVIDER"
  ORIG_PTR_PROVIDER="$PTR_PROVIDER"
  ORIG_SPF_RECORD="$SPF_RECORD"
  ORIG_EXTRA_A="$EXTRA_A"
  ORIG_BRAND="$BRAND"
  ORIG_NODE_MAJOR="$NODE_MAJOR"
}

compute_changed() {
  CHANGED=()
  if [ "$ORIG_MAIL_DOMAIN" != "$MAIL_DOMAIN" ]; then CHANGED+=("domain: $ORIG_MAIL_DOMAIN -> $MAIL_DOMAIN"); fi
  if [ "$ORIG_MAIL_HOST" != "$MAIL_HOST" ]; then CHANGED+=("mail_host: $ORIG_MAIL_HOST -> $MAIL_HOST"); fi
  if [ "$ORIG_PUBLIC_IPV4" != "$PUBLIC_IPV4" ]; then CHANGED+=("public_ipv4: $ORIG_PUBLIC_IPV4 -> $PUBLIC_IPV4"); fi
  if [ "$ORIG_PUBLIC_IPV6" != "$PUBLIC_IPV6" ]; then CHANGED+=("ipv6: $ORIG_PUBLIC_IPV6 -> $PUBLIC_IPV6"); fi
  if [ "$ORIG_DKIM_SELECTOR" != "$DKIM_SELECTOR" ]; then CHANGED+=("dkim_selector: $ORIG_DKIM_SELECTOR -> $DKIM_SELECTOR"); fi
  if [ "$ORIG_DMARC_POLICY" != "$DMARC_POLICY" ]; then CHANGED+=("dmarc_policy: $ORIG_DMARC_POLICY -> $DMARC_POLICY"); fi
  if [ "$ORIG_DMARC_RUA" != "$DMARC_RUA" ]; then CHANGED+=("dmarc_rua: $ORIG_DMARC_RUA -> $DMARC_RUA"); fi
  if [ "$ORIG_SPF_INCLUDE" != "$SPF_INCLUDE" ]; then CHANGED+=("spf_include: $ORIG_SPF_INCLUDE -> $SPF_INCLUDE"); fi
  if [ "$ORIG_TEST_HOST" != "$TEST_HOST" ]; then CHANGED+=("test_host: $ORIG_TEST_HOST -> $TEST_HOST"); fi
  if [ "$ORIG_TEST_RECIPIENT" != "$TEST_RECIPIENT" ]; then CHANGED+=("test_recipient: $ORIG_TEST_RECIPIENT -> $TEST_RECIPIENT"); fi
  if [ "$ORIG_API_HOST" != "$API_HOST" ]; then CHANGED+=("api_host: $ORIG_API_HOST -> $API_HOST"); fi
  if [ "$ORIG_API_PORT" != "$API_PORT" ]; then CHANGED+=("api_port: $ORIG_API_PORT -> $API_PORT"); fi
  if [ "$ORIG_ALLOWED_FROM_DOMAINS" != "$ALLOWED_FROM_DOMAINS" ]; then CHANGED+=("allowed_from_domains: $ORIG_ALLOWED_FROM_DOMAINS -> $ALLOWED_FROM_DOMAINS"); fi
  if [ "$ORIG_ENABLE_NGINX" != "$ENABLE_NGINX" ]; then CHANGED+=("nginx: $ORIG_ENABLE_NGINX -> $ENABLE_NGINX"); fi
  if [ "$ORIG_ENABLE_TLS" != "$ENABLE_TLS" ]; then CHANGED+=("tls: $ORIG_ENABLE_TLS -> $ENABLE_TLS"); fi
  if [ "$ORIG_CERTBOT_EMAIL" != "$CERTBOT_EMAIL" ]; then CHANGED+=("certbot_email: $ORIG_CERTBOT_EMAIL -> $CERTBOT_EMAIL"); fi
  if [ "$ORIG_DNS_PROVIDER" != "$DNS_PROVIDER" ]; then CHANGED+=("dns_provider: $ORIG_DNS_PROVIDER -> $DNS_PROVIDER"); fi
  if [ "$ORIG_PTR_PROVIDER" != "$PTR_PROVIDER" ]; then CHANGED+=("ptr_provider: $ORIG_PTR_PROVIDER -> $PTR_PROVIDER"); fi
  if [ "$ORIG_SPF_RECORD" != "$SPF_RECORD" ]; then CHANGED+=("spf_record: changed"); fi
  if [ "$ORIG_EXTRA_A" != "$EXTRA_A" ]; then CHANGED+=("extra_a: $ORIG_EXTRA_A -> $EXTRA_A"); fi
  if [ "$ORIG_BRAND" != "$BRAND" ]; then CHANGED+=("brand: $ORIG_BRAND -> $BRAND"); fi
  if [ "$ORIG_NODE_MAJOR" != "$NODE_MAJOR" ]; then CHANGED+=("node_major: $ORIG_NODE_MAJOR -> $NODE_MAJOR"); fi
  if [ "$ROTATE_API_KEY" = "1" ]; then CHANGED+=("api_key: rotated (value not shown)"); fi
  if [ "$REGEN_DKIM" = "1" ]; then CHANGED+=("dkim_key: regenerated (publish the new DNS TXT record)"); fi
}

print_config_human() {
  log ""
  log "${C_BOLD}Current EmailTheCode configuration${C_RESET}"
  log "   1) domain:               $MAIL_DOMAIN"
  log "   2) mail host:            $MAIL_HOST"
  log "   3) public IPv4:          $PUBLIC_IPV4"
  log "   4) IPv6:                 ${PUBLIC_IPV6:-(none)}"
  log "   5) DNS provider:         $DNS_PROVIDER"
  log "   6) DNS provider steps:   $DNS_PROVIDER_STEPS"
  log "   7) PTR provider:         $PTR_PROVIDER"
  log "   8) DKIM selector:        $DKIM_SELECTOR"
  log "   9) DMARC policy:         $DMARC_POLICY"
  log "  10) DMARC rua:            $DMARC_RUA"
  log "  11) SPF includes:         ${SPF_INCLUDE:-(none)}"
  log "  12) test host:            $TEST_HOST"
  log "  13) test recipient:       $TEST_RECIPIENT"
  log "  14) API host:             $API_HOST"
  log "  15) API port:             $API_PORT"
  log "  16) allowed From domains: $ALLOWED_FROM_DOMAINS"
  log "  17) nginx:                $ENABLE_NGINX"
  log "  18) TLS:                  $ENABLE_TLS"
  log "  19) certbot email:        $CERTBOT_EMAIL"
  log "  20) rotate API key"
  log "  21) regenerate DKIM key"
  log "  22) save, apply, and exit"
  log "  23) verify without changes"
  log "  0) quit without saving"
  log ""
}

edit_value() {
  local var="$1" label="$2" answer
  local current="${!var-}"
  printf '%s [%s]: ' "$label" "$current" >&2
  IFS= read -r answer || answer=''
  answer=$(trim "$answer")
  if [ -n "$answer" ]; then printf -v "$var" '%s' "$answer"; fi
}

edit_choice() {
  local var="$1" label="$2"; shift 2
  local -a opts=("$@")
  local answer i
  local current="${!var-}"
  printf '%s\n' "$label" >&2
  i=1
  local opt
  for opt in "${opts[@]}"; do printf '  %d) %s\n' "$i" "$opt" >&2; i=$((i + 1)); done
  printf 'Choice [%s]: ' "$current" >&2
  IFS= read -r answer || answer=''
  answer=$(trim "$answer")
  if [ -z "$answer" ]; then return 0; fi
  if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#opts[@]}" ]; then
    printf -v "$var" '%s' "${opts[$((answer - 1))]}"
  else
    printf -v "$var" '%s' "$answer"
  fi
}

edit_yesno() {
  local var="$1" label="$2" answer
  local current="${!var-}"
  printf '%s (yes/no) [%s]: ' "$label" "$current" >&2
  IFS= read -r answer || answer=''
  answer=$(lower "$(trim "$answer")")
  case "$answer" in
    y|yes) printf -v "$var" '%s' yes ;;
    n|no) printf -v "$var" '%s' no ;;
    *) : ;;
  esac
}

interactive_menu() {
  local choice
  while true; do
    print_config_human
    printf 'Select a setting (0-23): ' >&2
    IFS= read -r choice || choice=''
    choice=$(trim "$choice")
    case "$choice" in
      1) edit_value MAIL_DOMAIN "Sending domain" ;;
      2) edit_value MAIL_HOST "Mail hostname" ;;
      3) edit_value PUBLIC_IPV4 "Public IPv4" ;;
      4) edit_value PUBLIC_IPV6 "Public IPv6 (blank to remove)" ;;
      5) edit_choice DNS_PROVIDER "DNS provider" Namecheap Cloudflare Hetzner IONOS Other ;;
      6) edit_value DNS_PROVIDER_STEPS "Provider navigation path" ;;
      7) edit_choice PTR_PROVIDER "PTR/hosting provider" "Hetzner Cloud" IONOS DigitalOcean "AWS EC2" Other ;;
      8) edit_value DKIM_SELECTOR "DKIM selector (a new selector generates a new key)" ;;
      9) edit_choice DMARC_POLICY "DMARC policy" none quarantine reject ;;
      10) edit_value DMARC_RUA "DMARC report address" ;;
      11) edit_value SPF_INCLUDE "Extra SPF include domains (comma-separated)" ;;
      12) edit_value TEST_HOST "Email test host" ;;
      13) edit_value TEST_RECIPIENT "Test recipient" ;;
      14) edit_value API_HOST "API hostname" ;;
      15) edit_value API_PORT "API port" ;;
      16) edit_value ALLOWED_FROM_DOMAINS "Allowed From domains" ;;
      17) edit_yesno ENABLE_NGINX "Enable nginx" ;;
      18) edit_yesno ENABLE_TLS "Enable TLS" ;;
      19) edit_value CERTBOT_EMAIL "Let's Encrypt account email" ;;
      20)
        printf 'Rotate the API key? The old key will stop working. Type ROTATE: ' >&2
        local answer; IFS= read -r answer || answer=''
        if [ "$answer" = "ROTATE" ]; then ROTATE_API_KEY=1; log "API key will be rotated on save."; fi
        ;;
      21)
        printf 'Regenerate the DKIM key? The DNS TXT record must be updated. Type REGEN: ' >&2
        local answer2; IFS= read -r answer2 || answer2=''
        if [ "$answer2" = "REGEN" ]; then REGEN_DKIM=1; log "DKIM key will be regenerated on save."; fi
        ;;
      22) return 0 ;;
      23)
        set +e
        core_verify_mode
        set -e
        if [ "$JSON_OUTPUT" != "1" ]; then
          local entry name status detail critical
          for entry in "${CHECKS[@]}"; do
            IFS='|' read -r name status detail critical <<< "$entry"
            printf '%-4s %-22s %s\n' "$(printf '%s' "$status" | tr '[:lower:]' '[:upper:]')" "$name" "$detail" >&2
          done
        fi
        ;;
      0) exit 0 ;;
      *) warn "unknown choice: $choice" ;;
    esac
    # Keep derived values in sync after edits.
    normalize_config
    derive_defaults
    core_compute_values
  done
}

plan_human() {
  local item action
  log "Configuration change plan (no changes made)"
  log ""
  if [ ${#CHANGED[@]} -eq 0 ]; then
    log "  No settings differ from the current installation."
  else
    log "  Changes:"
    for item in "${CHANGED[@]}"; do log "    - $item"; done
  fi
  log ""
  log "  Actions:"
  for action in "${ACTIONS[@]}"; do log "    - $action"; done
  log ""
  log "  DNS page would be regenerated at $DNS_PAGE"
}

main() {
  reset_config_defaults
  preparse_root "$@"
  if [ -n "${ROOT_DIR:-}" ] && [ "$ROOT_DIR" != "/" ]; then ROOT_DIR=$(abspath "$ROOT_DIR"); fi
  load_existing_config
  capture_original
  parse_args "$@"
  normalize_config
  derive_defaults
  core_compute_values
  core_init_paths
  core_detect_preexisting
  MISSING_FIELDS=()

  if [ ! -f "$ENV_FILE" ]; then
    add_error "no installation found at $TARGET_ENV_DIR/emailthecode.env; run install.sh first"
    if [ "$JSON_OUTPUT" = "1" ]; then
      render_report_json "preflight_failed" "config" 3
    else
      err "$ERRORS"
    fi
    exit 3
  fi

  if [ "$MENU" = "1" ] || { [ "$FLAGS_SEEN" = "0" ] && is_interactive && [ "$PLAN" = "0" ] && [ "$JSON_OUTPUT" != "1" ] && [ "$ASSUME_YES" != "1" ] && [ "$ROTATE_API_KEY" = "0" ] && [ "$REGEN_DKIM" = "0" ]; }; then
    interactive_menu
    normalize_config
    derive_defaults
    core_compute_values
    core_init_paths
  fi

  # change-configs is not a package installer; require an existing host setup.
  SKIP_APT=1

  normalize_config
  derive_defaults
  core_compute_values
  core_init_paths
  compute_changed

  if [ "$PLAN" = "1" ]; then
    core_plan_actions
    ACTIONS=("Rewrite $TARGET_ENV_DIR/emailthecode.env and dns.env" "Regenerate OpenDKIM tables and Postfix send-only settings" "Regenerate $TARGET_ENV_DIR/dnsupdate.html")
    if [ "$REGEN_DKIM" = "1" ] || [ "$ORIG_DKIM_SELECTOR" != "$DKIM_SELECTOR" ] || [ "$ORIG_MAIL_DOMAIN" != "$MAIL_DOMAIN" ]; then
      ACTIONS+=("Generate a new DKIM key for $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN")
    fi
    if [ "$JSON_OUTPUT" = "1" ]; then
      MISSING_FIELDS=()
      render_report_json "ok" "plan" 0
    else
      plan_human
    fi
    exit 0
  fi

  if [ ${#CHANGED[@]} -eq 0 ]; then
    if [ "$JSON_OUTPUT" = "1" ]; then
      MISSING_FIELDS=()
      CHECKS=()
      add_check "no_changes" pass "configuration already matches the requested values" 0
      VERIFY_CRITICAL_FAILS=0
      VERIFY_FAILS=0
      core_write_report "ok" "config" 0
      cat "$REPORT_FILE"
    else
      ok "No changes to apply."
    fi
    exit 0
  fi

  if is_interactive && [ "$ASSUME_YES" != "1" ] && [ "$JSON_OUTPUT" != "1" ]; then
    prompt_yesno RESTART "Restart services now?" "no"
    prompt_yesno VERIFY "Run verification now?" "yes"
  fi

  # Keep derived values in sync with edited fields.
  normalize_config
  derive_defaults
  core_compute_values

  if ! validation=$(validate_config); then
    if [ "$JSON_OUTPUT" = "1" ]; then
      while IFS= read -r line; do
        if [ -n "$line" ]; then add_error "$line"; fi
      done <<< "$validation"
      MISSING_FIELDS=()
      core_write_report "preflight_failed" "config" 3
      cat "$REPORT_FILE"
    else
      printf '%s\n' "$validation" >&2
    fi
    exit 3
  fi

  set +e
  core_apply_config_changes
  code=$?
  set -e
  if [ "$JSON_OUTPUT" != "1" ]; then
    if [ "$code" = "0" ]; then
      ok "Configuration saved. DNS walkthrough: $DNS_PAGE"
      if [ ${#CHANGED[@]} -gt 0 ]; then
        local item
        for item in "${CHANGED[@]}"; do log "  - $item"; done
      fi
      if [ "$RESTART" = "1" ]; then log "Services were restarted."; else log "Services were not restarted (use --restart or restart them manually)."; fi
    else
      err "configuration update failed with exit $code"
    fi
  fi
  exit "$code"
}

main "$@"
