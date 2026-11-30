#!/usr/bin/env bash
# shellcheck shell=bash
#
# Shared helpers for the EmailTheCode installer, agent installer, and config
# editor. This file is sourced; it must not perform any installation work on
# its own.
#
# Design rules:
#   - Never print secrets (API keys, private keys, SMTP passwords).
#   - Every filesystem write honours ROOT_DIR (empty/"." means the real root).
#   - Staging (--root <dir>) never calls apt, systemctl, useradd, chown, or
#     certbot. It only writes files below the staging root.
#   - JSON output goes to stdout; human logs go to stderr.

ETC_VERSION="${ETC_VERSION:-0.3.0}"
ETC_MARKER="EmailTheCode managed"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RESET=$'\033[0m'
  C_DIM=$'\033[2m'
  C_RED=$'\033[31m'
  C_GREEN=$'\033[32m'
  C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'
  C_BOLD=$'\033[1m'
else
  C_RESET='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_BOLD=''
fi

log()  { printf '%s\n' "$*" >&2; }
info() { log "${C_BLUE}[info]${C_RESET} $*"; }
ok()   { log "${C_GREEN}[ ok ]${C_RESET} $*"; }
warn() { log "${C_YELLOW}[warn]${C_RESET} $*"; }
err()  { log "${C_RED}[fail]${C_RESET} $*"; }
step() { log ""; log "${C_BOLD}==>${C_RESET} $*"; }
debug(){ [ "${ETC_VERBOSE:-0}" = "1" ] && log "${C_DIM}[debug] $*${C_RESET}" || true; }

die() {
  local code="${2:-4}"
  err "$1"
  exit "$code"
}

usage_error() {
  err "$1"
  exit 2
}

# ---------------------------------------------------------------------------
# JSON helpers (pure bash; no jq/python dependency)
# ---------------------------------------------------------------------------

json_escape() {
  local s="${1-}"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  # Drop remaining ASCII control characters.
  s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037' 2>/dev/null || printf '%s' "$s")
  printf '%s' "$s"
}

json_str() { printf '"%s"' "$(json_escape "${1-}")"; }

json_bool() {
  case "${1-}" in
    1|true|yes|on) printf 'true' ;;
    *) printf 'false' ;;
  esac
}

json_array() {
  local out='' item
  for item in "$@"; do
    out+="$(json_str "$item"),"
  done
  printf '[%s]' "${out%,}"
}

json_raw_array() {
  # Arguments are already-encoded JSON values.
  local out='' item
  for item in "$@"; do out+="${item},"; done
  printf '[%s]' "${out%,}"
}

# ---------------------------------------------------------------------------
# Basic validation
# ---------------------------------------------------------------------------

trim() {
  local s="${1-}"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

lower() { printf '%s' "${1-}" | tr '[:upper:]' '[:lower:]'; }

valid_domain() {
  local d
  d=$(lower "$(trim "${1-}")")
  d=${d%.}
  [ -n "$d" ] && [ ${#d} -le 253 ] || return 1
  [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

valid_hostname() { valid_domain "${1-}"; }

valid_email() {
  local e
  e=$(trim "${1-}")
  [ ${#e} -le 254 ] || return 1
  [[ "$e" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]
}

valid_ipv4() {
  local ip="${1-}" octet
  [[ "$ip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  local IFS='.'
  # shellcheck disable=SC2206
  local parts=($ip)
  for octet in "${parts[@]}"; do
    [ "$octet" -ge 0 ] 2>/dev/null && [ "$octet" -le 255 ] || return 1
  done
  return 0
}

valid_ipv6() {
  local ip="${1-}"
  [ -n "$ip" ] || return 1
  if command -v node >/dev/null 2>&1; then
    node -e 'process.exit(require("net").isIPv6(process.argv[1])?0:1)' "$ip" >/dev/null 2>&1 && return 0
  fi
  # Conservative fallback: hex digits, colons, optional embedded IPv4.
  [[ "$ip" == *:* ]] || return 1
  [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
  [ "$(printf '%s' "$ip" | tr -cd ':' | wc -c)" -le 8 ]
}

valid_selector() {
  [[ "${1-}" =~ ^[A-Za-z0-9]([A-Za-z0-9_-]{0,62})$ ]]
}

valid_port() {
  local p="${1-}"
  [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
  [ "$p" -ge 1 ] && [ "$p" -le 65535 ]
}

valid_dmarc_policy() {
  case "$(lower "${1-}")" in
    none|quarantine|reject) return 0 ;;
    *) return 1 ;;
  esac
}

valid_spf_record() {
  local s="${1-}"
  [[ "$s" == v=spf1* ]] || return 1
  [ ${#s} -le 512 ] || return 1
  [[ "$s" != *$'\n'* ]]
}

valid_domain_list() {
  local value="${1-}" item
  [ -n "$value" ] || return 1
  local IFS=','
  # shellcheck disable=SC2206
  local items=($value)
  for item in "${items[@]}"; do
    item=$(trim "$item")
    valid_domain "$item" || return 1
  done
}

# ---------------------------------------------------------------------------
# Files, paths, and environment files
# ---------------------------------------------------------------------------

abspath() {
  local p="${1-}"
  [ -n "$p" ] || return 1
  if command -v realpath >/dev/null 2>&1; then
    realpath -m -- "$p"
  else
    (cd "$(dirname "$p")" 2>/dev/null && printf '%s/%s\n' "$PWD" "$(basename "$p")") || printf '%s\n' "$p"
  fi
}

# Prefix an absolute system path with the staging root (if any).
root_path() {
  local p="${1-}"
  if [ -z "${ROOT_DIR:-}" ] || [ "$ROOT_DIR" = "/" ]; then
    printf '%s' "$p"
  else
    printf '%s%s' "${ROOT_DIR%/}" "$p"
  fi
}

is_staging() {
  [ -n "${ROOT_DIR:-}" ] && [ "$ROOT_DIR" != "/" ]
}

ensure_dir() {
  local path="${1-}" mode="${2:-0755}"
  mkdir -p "$path"
  chmod "$mode" "$path" 2>/dev/null || true
}

write_file() {
  # write_file <path> <mode> <content>
  local path="${1-}" mode="${2:-0644}" content="${3-}"
  ensure_dir "$(dirname "$path")" 0755
  local tmp="${path}.tmp.$$"
  ( umask 077; printf '%s' "$content" > "$tmp" )
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$path"
}

write_file_from_stdin() {
  local path="${1-}" mode="${2:-0644}"
  ensure_dir "$(dirname "$path")" 0755
  local tmp="${path}.tmp.$$"
  ( umask 077; cat > "$tmp" )
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$path"
}

backup_path() {
  # backup_path <path> <backup-dir> [label]
  local src="${1-}" dir="${2-}" label="${3:-}"
  [ -e "$src" ] || return 0
  ensure_dir "$dir" 0700
  local base
  base="$(basename "$src")"
  if [ -n "$label" ]; then base="${label}-${base}"; fi
  local dest="$dir/$base"
  if [ -d "$src" ]; then
    cp -a "$src" "$dest"
  else
    cp -a "$src" "$dest"
  fi
  printf '%s' "$dest"
}

chown_if_real() {
  local user="${1-}" group="${2-}" path="${3-}"
  if is_staging; then return 0; fi
  id -u "$user" >/dev/null 2>&1 || return 0
  chown "$user:$group" "$path" 2>/dev/null || warn "could not chown $path to $user:$group"
}

render_template() {
  # render_template <template> <destination> [KEY VALUE ...]
  local src="${1-}" dest="${2-}"
  shift 2 || true
  [ -f "$src" ] || { err "template not found: $src"; return 1; }
  ensure_dir "$(dirname "$dest")" 0755
  local tmp="${dest}.tmp.$$"
  cp "$src" "$tmp"
  local key val esc
  while [ $# -ge 2 ]; do
    key="$1"
    val="$2"
    shift 2
    esc=$(printf '%s' "$val" | sed -e 's/[\\&|]/\\&/g')
    sed -i "s|@@${key}@@|${esc}|g" "$tmp"
  done
  if grep -q '@@[A-Z0-9_]*@@' "$tmp" 2>/dev/null; then
    err "unrendered placeholder in $dest"
    rm -f "$tmp"
    return 1
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$dest"
}

# Read one KEY=VALUE from an env file without evaluating it.
read_env_value() {
  local file="${1-}" want="${2-}" line key val
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    line=${line#export }
    key=${line%%=*}
    [ "$key" = "$want" ] || continue
    val=${line#*=}
    if [ ${#val} -ge 2 ]; then
      case "$val" in
        \"*\") val=${val:1:${#val}-2} ;;
        \'*\') val=${val:1:${#val}-2} ;;
      esac
    fi
    # Undo the simple double-quote escaping we emit.
    val=${val//\\\"/\"}
    val=${val//\\\\/\\}
    printf '%s' "$val"
    return 0
  done < "$file"
  return 0
}

env_quote() {
  local v="${1-}"
  case "$v" in
    ''|*[[:space:]\;\'\"\\\$\`]*)
      v=${v//\\/\\\\}
      v=${v//\"/\\\"}
      printf '"%s"' "$v"
      ;;
    *) printf '%s' "$v" ;;
  esac
}

load_existing_config() {
  # Load an existing installation as prompt defaults. Flags override this.
  local env_file dns_file
  env_file=$(root_path /etc/emailthecode/emailthecode.env)
  dns_file=$(root_path /etc/emailthecode/dns.env)

  EXISTING_API_KEY="$(read_env_value "$env_file" EMAILTHECODE_API_KEY)"
  if [ -n "$EXISTING_API_KEY" ]; then PREEXISTING_INSTALL=1; fi

  local v
  v=$(read_env_value "$dns_file" EMAILTHECODE_DOMAIN);           if [ -n "$v" ]; then MAIL_DOMAIN="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_MAIL_HOST);        if [ -n "$v" ]; then MAIL_HOST="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_PUBLIC_IP);        if [ -n "$v" ]; then PUBLIC_IPV4="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_IPV6);             if [ -n "$v" ]; then PUBLIC_IPV6="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_DKIM_SELECTOR);    if [ -n "$v" ]; then DKIM_SELECTOR="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_DMARC_POLICY);     if [ -n "$v" ]; then DMARC_POLICY="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_DMARC_RUA);        if [ -n "$v" ]; then DMARC_RUA="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_SPF_INCLUDE);      if [ -n "$v" ]; then SPF_INCLUDE="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_SPF_OVERRIDE);     if [ "$v" = "true" ]; then SPF_OVERRIDE=1; else SPF_OVERRIDE=0; fi
  if [ "$SPF_OVERRIDE" = "1" ]; then
    v=$(read_env_value "$dns_file" EMAILTHECODE_SPF);            if [ -n "$v" ]; then SPF_RECORD="$v"; fi
  fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_PROVIDER);         if [ -n "$v" ]; then DNS_PROVIDER="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_PROVIDER_STEPS);   if [ -n "$v" ]; then DNS_PROVIDER_STEPS="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_PTR_PROVIDER);     if [ -n "$v" ]; then PTR_PROVIDER="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_TEST_HOST);        if [ -n "$v" ]; then TEST_HOST="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_TEST_RECIPIENT);   if [ -n "$v" ]; then TEST_RECIPIENT="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_EXTRA_A);          if [ -n "$v" ]; then EXTRA_A="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_BRAND);            if [ -n "$v" ]; then BRAND="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_API_HOST);         if [ -n "$v" ]; then API_HOST="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_NGINX);            if [ -n "$v" ]; then ENABLE_NGINX="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_TLS);              if [ -n "$v" ]; then ENABLE_TLS="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_CERTBOT_EMAIL);    if [ -n "$v" ]; then CERTBOT_EMAIL="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_NODE_MAJOR);       if [ -n "$v" ]; then NODE_MAJOR="$v"; fi
  v=$(read_env_value "$dns_file" EMAILTHECODE_NOTES);            if [ -n "$v" ]; then NOTES="$v"; fi
  v=$(read_env_value "$env_file" EMAILTHECODE_PORT);             if [ -n "$v" ]; then API_PORT="$v"; fi
  v=$(read_env_value "$env_file" EMAILTHECODE_ALLOWED_FROM_DOMAINS); if [ -n "$v" ]; then ALLOWED_FROM_DOMAINS="$v"; fi
}

# ---------------------------------------------------------------------------
# Configuration defaults and normalisation
# ---------------------------------------------------------------------------

reset_config_defaults() {
  MAIL_DOMAIN="${MAIL_DOMAIN:-}"
  MAIL_HOST="${MAIL_HOST:-}"
  PUBLIC_IPV4="${PUBLIC_IPV4:-}"
  PUBLIC_IPV6="${PUBLIC_IPV6:-}"
  DKIM_SELECTOR="${DKIM_SELECTOR:-mail}"
  DMARC_POLICY="${DMARC_POLICY:-none}"
  DMARC_RUA="${DMARC_RUA:-}"
  SPF_INCLUDE="${SPF_INCLUDE:-}"
  SPF_RECORD="${SPF_RECORD:-}"
  SPF_OVERRIDE="${SPF_OVERRIDE:-0}"
  DNS_PROVIDER="${DNS_PROVIDER:-Other}"
  DNS_PROVIDER_STEPS="${DNS_PROVIDER_STEPS:-}"
  PTR_PROVIDER="${PTR_PROVIDER:-Other}"
  TEST_HOST="${TEST_HOST:-}"
  TEST_RECIPIENT="${TEST_RECIPIENT:-}"
  API_HOST="${API_HOST:-}"
  API_PORT="${API_PORT:-3100}"
  ALLOWED_FROM_DOMAINS="${ALLOWED_FROM_DOMAINS:-}"
  ENABLE_NGINX="${ENABLE_NGINX:-yes}"
  ENABLE_TLS="${ENABLE_TLS:-yes}"
  CERTBOT_EMAIL="${CERTBOT_EMAIL:-}"
  EXTRA_A="${EXTRA_A:-}"
  BRAND="${BRAND:-EmailTheCode}"
  NOTES="${NOTES:-}"
  NODE_MAJOR="${NODE_MAJOR:-22}"
  EXISTING_API_KEY="${EXISTING_API_KEY:-}"
  PREEXISTING_INSTALL="${PREEXISTING_INSTALL:-0}"
  FORCE=0
  SKIP_APT=0
  SKIP_NPM=0
  SKIP_VERIFY=0
  SKIP_TEST=0
  NO_START=0
  PLAN=0
  JSON_OUTPUT=0
  ASSUME_YES=0
  RESTART="${RESTART:-0}"
  VERIFY="${VERIFY:-1}"
  ROTATE_API_KEY=0
  REGEN_DKIM=0
  DNS_CHECK="${DNS_CHECK:-auto}"
  ROOT_DIR="${ROOT_DIR:-/}"
}

normalize_config() {
  MAIL_DOMAIN=$(lower "$(trim "$MAIL_DOMAIN")")
  MAIL_DOMAIN=${MAIL_DOMAIN%.}
  MAIL_HOST=$(lower "$(trim "$MAIL_HOST")")
  MAIL_HOST=${MAIL_HOST%.}
  PUBLIC_IPV4=$(trim "$PUBLIC_IPV4")
  PUBLIC_IPV6=$(trim "$PUBLIC_IPV6")
  DKIM_SELECTOR=$(trim "$DKIM_SELECTOR")
  DMARC_POLICY=$(lower "$(trim "$DMARC_POLICY")")
  DMARC_RUA=$(trim "$DMARC_RUA")
  SPF_INCLUDE=$(trim "$SPF_INCLUDE")
  SPF_RECORD=$(trim "$SPF_RECORD")
  DNS_PROVIDER=$(trim "$DNS_PROVIDER")
  DNS_PROVIDER_STEPS=$(trim "$DNS_PROVIDER_STEPS")
  PTR_PROVIDER=$(trim "$PTR_PROVIDER")
  TEST_HOST=$(lower "$(trim "$TEST_HOST")")
  TEST_RECIPIENT=$(trim "$TEST_RECIPIENT")
  API_HOST=$(lower "$(trim "$API_HOST")")
  API_PORT=$(trim "$API_PORT")
  ALLOWED_FROM_DOMAINS=$(trim "$ALLOWED_FROM_DOMAINS")
  CERTBOT_EMAIL=$(trim "$CERTBOT_EMAIL")
  EXTRA_A=$(trim "$EXTRA_A")
  BRAND=$(trim "$BRAND")
  NOTES=$(trim "$NOTES")
  case "$(lower "$ENABLE_NGINX")" in
    no|false|0|off) ENABLE_NGINX=no ;;
    *) ENABLE_NGINX=yes ;;
  esac
  case "$(lower "$ENABLE_TLS")" in
    no|false|0|off) ENABLE_TLS=no ;;
    *) ENABLE_TLS=yes ;;
  esac
}

derive_defaults() {
  if [ -z "$MAIL_HOST" ] && [ -n "$MAIL_DOMAIN" ]; then MAIL_HOST="mail.$MAIL_DOMAIN"; fi
  if [ -z "$API_HOST" ] && [ -n "$MAIL_DOMAIN" ]; then API_HOST="api.$MAIL_DOMAIN"; fi
  if [ -z "$TEST_HOST" ]; then TEST_HOST="$MAIL_HOST"; fi
  if [ -z "$DMARC_RUA" ] && [ -n "$MAIL_DOMAIN" ]; then
    DMARC_RUA="mailto:dmarc@$MAIL_DOMAIN"
  fi
  if [ -z "$ALLOWED_FROM_DOMAINS" ] && [ -n "$MAIL_DOMAIN" ]; then
    ALLOWED_FROM_DOMAINS="$MAIL_DOMAIN"
  fi
  if [ -z "$CERTBOT_EMAIL" ] && [ -n "$MAIL_DOMAIN" ]; then
    CERTBOT_EMAIL="admin@$MAIL_DOMAIN"
  fi
  if [ -z "$DNS_PROVIDER_STEPS" ] && [ -n "$DNS_PROVIDER" ]; then
    DNS_PROVIDER_STEPS=$(provider_steps "$DNS_PROVIDER" "$MAIL_DOMAIN")
  fi
}

missing_fields() {
  local missing=()
  [ -n "$MAIL_DOMAIN" ] || missing+=(domain)
  [ -n "$MAIL_HOST" ] || missing+=(mail_host)
  [ -n "$PUBLIC_IPV4" ] || missing+=(public_ipv4)
  [ -n "$TEST_RECIPIENT" ] || missing+=(test_recipient)
  printf '%s\n' "${missing[@]}"
}

validate_config() {
  local errors=()
  valid_domain "$MAIL_DOMAIN" || errors+=("domain is not a valid DNS name: $MAIL_DOMAIN")
  valid_hostname "$MAIL_HOST" || errors+=("mail_host is not a valid DNS name: $MAIL_HOST")
  valid_ipv4 "$PUBLIC_IPV4" || errors+=("public_ipv4 is not a valid IPv4 address: $PUBLIC_IPV4")
  if [ -n "$PUBLIC_IPV6" ]; then
    valid_ipv6 "$PUBLIC_IPV6" || errors+=("ipv6 is not a valid IPv6 address: $PUBLIC_IPV6")
  fi
  valid_email "$TEST_RECIPIENT" || errors+=("test_recipient is not a valid email address: $TEST_RECIPIENT")
  valid_selector "$DKIM_SELECTOR" || errors+=("dkim_selector is invalid: $DKIM_SELECTOR")
  valid_dmarc_policy "$DMARC_POLICY" || errors+=("dmarc_policy must be none, quarantine, or reject")
  valid_hostname "$TEST_HOST" || errors+=("test_host is not a valid DNS name: $TEST_HOST")
  valid_hostname "$API_HOST" || errors+=("api_host is not a valid DNS name: $API_HOST")
  valid_port "$API_PORT" || errors+=("api_port is not a valid port: $API_PORT")
  valid_domain_list "$ALLOWED_FROM_DOMAINS" || errors+=("allowed_from_domains must be a comma-separated list of domains")
  if [ -n "$SPF_INCLUDE" ]; then
    local item
    local IFS=','
    # shellcheck disable=SC2206
    local items=($SPF_INCLUDE)
    for item in "${items[@]}"; do
      item=$(trim "$item")
      case "$item" in
        include:*) item=${item#include:} ;;
      esac
      valid_domain "$item" || errors+=("spf_include contains an invalid domain: $item")
    done
  fi
  if [ ${#errors[@]} -gt 0 ]; then
    printf '%s\n' "${errors[@]}"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# DNS / SPF / DMARC values and provider walkthrough
# ---------------------------------------------------------------------------

spf_value() {
  if [ -n "$SPF_RECORD" ]; then
    printf '%s' "$SPF_RECORD"
    return 0
  fi
  local out="v=spf1"
  if [ -n "$PUBLIC_IPV4" ]; then out+=" ip4:$PUBLIC_IPV4"; fi
  if [ -n "$PUBLIC_IPV6" ]; then out+=" ip6:$PUBLIC_IPV6"; fi
  if [ -n "$SPF_INCLUDE" ]; then
    local item
    local IFS=','
    # shellcheck disable=SC2206
    local items=($SPF_INCLUDE)
    for item in "${items[@]}"; do
      item=$(trim "$item")
      [ -n "$item" ] || continue
      case "$item" in
        include:*) out+=" $item" ;;
        *) out+=" include:$item" ;;
      esac
    done
  fi
  printf '%s ~all' "$out"
}

dmarc_value() {
  local out="v=DMARC1; p=$DMARC_POLICY;"
  if [ -n "$DMARC_RUA" ]; then
    case "$DMARC_RUA" in
      mailto:*) out+=" rua=$DMARC_RUA;" ;;
      *) out+=" rua=mailto:$DMARC_RUA;" ;;
    esac
  fi
  out+=" adkim=r; aspf=r;"
  printf '%s' "$out"
}

provider_steps() {
  local provider domain
  provider=$(lower "${1-}")
  domain="${2:-your-domain}"
  case "$provider" in
    namecheap)
      printf 'Domain List → %s → Manage → Advanced DNS → Add New Record' "$domain"
      ;;
    cloudflare)
      printf 'Select %s → DNS → Records → Add record (set the mail host to DNS only / grey cloud)' "$domain"
      ;;
    hetzner|hetzner-cloud|hetzner-dns)
      printf 'DNS Console → %s → Add/Edit record (dns.hetzner.com)' "$domain"
      ;;
    ionos|1and1)
      printf 'Domains & SSL → %s → DNS → Add record' "$domain"
      ;;
    digitalocean|digital-ocean)
      printf 'Networking → Domains → %s → Add record' "$domain"
      ;;
    route53|aws)
      printf 'Route 53 → Hosted zones → %s → Create record' "$domain"
      ;;
    google|google-cloud-dns)
      printf 'Cloud DNS → Zones → %s → Add record set' "$domain"
      ;;
    *)
      printf "Your DNS provider's control panel → DNS zone for %s → Add record" "$domain"
      ;;
  esac
}

provider_notes() {
  # Returns pipe-separated notes for the setup page.
  local provider mail_host ip domain
  provider=$(lower "${1-}")
  mail_host="${2:-mail.example.com}"
  ip="${3:-203.0.113.10}"
  domain="${4:-example.com}"
  local notes=()
  notes+=("Keep exactly one SPF TXT record at the apex (@); edit the existing one instead of adding a second.")
  notes+=("Do not change MX records: this server is send-only. Leave any inbound provider MX records alone.")
  notes+=("The PTR/reverse-DNS record is set at your hosting provider, not your DNS provider: $ip → $mail_host.")
  notes+=("DNS changes can take minutes to hours to propagate. Re-run verification later if a check is not green yet.")
  case "$provider" in
    cloudflare)
      notes+=("Cloudflare: set $mail_host to DNS only (grey cloud). The orange-cloud proxy does not forward SMTP.")
      notes+=("Cloudflare may show a long DKIM TXT value in multiple chunks; paste the full p= value as one record.")
      ;;
    namecheap)
      notes+=("Namecheap: use a TXT Record for DKIM and DMARC; do not use the 'TXT (SPF)' shortcut for DKIM.")
      notes+=("Namecheap sometimes appends the domain automatically. Enter only the host part (for example mail or _dmarc).")
      ;;
    hetzner|hetzner-cloud|hetzner-dns)
      notes+=("Hetzner DNS: add the mail host as an A record, then set the reverse DNS for $ip in the server/network panel.")
      notes+=("Hetzner Cloud PTR is configured on the server's networking page, not in the DNS zone.")
      ;;
    ionos|1and1)
      notes+=("IONOS: paste the full DKIM TXT value into one field; the UI may wrap it visually but must not split it into two records.")
      notes+=("IONOS PTR is configured in the server/cloud panel, not under Domains & SSL.")
      ;;
    *)
      notes+=("If your provider asks for a host/name, use the relative name shown on this page (for example mail or _dmarc).")
      ;;
  esac
  local IFS='|'
  printf '%s' "${notes[*]}"
}

ptr_steps() {
  local provider mail_host ip
  provider="${1:-your hosting provider}"
  mail_host="${2:-mail.example.com}"
  ip="${3:-203.0.113.10}"
  printf 'At %s, set reverse DNS (PTR) for %s to %s. PTR is configured where the IP lives, not at the DNS provider.' "$provider" "$ip" "$mail_host"
}

# ---------------------------------------------------------------------------
# Network / platform detection
# ---------------------------------------------------------------------------

detect_public_ipv4() {
  local ip=''
  if command -v curl >/dev/null 2>&1; then
    ip=$(curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)
    valid_ipv4 "$ip" || ip=''
  fi
  if [ -z "$ip" ] && command -v ip >/dev/null 2>&1; then
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
    valid_ipv4 "$ip" || ip=''
  fi
  printf '%s' "$ip"
}

detect_public_ipv6() {
  local ip=''
  if command -v curl >/dev/null 2>&1; then
    ip=$(curl -6 -fsS --max-time 4 https://api64.ipify.org 2>/dev/null || true)
    valid_ipv6 "$ip" || ip=''
  fi
  printf '%s' "$ip"
}

os_id() {
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    ( . /etc/os-release 2>/dev/null; printf '%s' "${ID:-unknown}" )
  else
    printf 'unknown'
  fi
}

os_is_debian_family() {
  local id
  id=$(os_id)
  case "$id" in
    ubuntu|debian|linuxmint|pop|raspbian) return 0 ;;
    *) return 1 ;;
  esac
}

is_root() { [ "$(id -u)" -eq 0 ]; }

command_exists() { command -v "$1" >/dev/null 2>&1; }

systemd_present() {
  command_exists systemctl && [ -d /run/systemd/system ]
}

node_major() {
  command_exists node || { printf '0'; return; }
  node -p 'process.versions.node.split(".")[0]' 2>/dev/null || printf '0'
}

node_ok() { [ "$(node_major)" -ge 18 ] 2>/dev/null; }

# Find a Node binary that is safe to use from a systemd unit. A Node installed
# under /root/.nvm is not usable with ProtectHome=true, so prefer a system path.
pick_system_node() {
  local candidate resolved major
  for candidate in /usr/bin/node /usr/local/bin/node /usr/bin/nodejs; do
    [ -x "$candidate" ] || continue
    resolved=$(readlink -f "$candidate" 2>/dev/null || printf '%s' "$candidate")
    case "$resolved" in
      /root/*|/home/*) continue ;;
    esac
    major=$("$candidate" -p 'process.versions.node.split(".")[0]' 2>/dev/null || printf '0')
    if [ "$major" -ge 18 ] 2>/dev/null; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

port_in_use() {
  local port="${1-}"
  valid_port "$port" || return 1
  if command_exists ss; then
    ss -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
  elif command_exists netstat; then
    netstat -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
  else
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Interactive prompts
# ---------------------------------------------------------------------------

is_interactive() {
  [ "${JSON_OUTPUT:-0}" != "1" ] && [ "${ASSUME_YES:-0}" != "1" ] && [ -t 0 ]
}

prompt_value() {
  # prompt_value <variable-name> <label> <default> [required]
  local var="$1" label="$2" default="${3-}" required="${4:-no}" answer
  local current="${!var-}"
  if [ -n "$current" ]; then
    return 0
  fi
  if ! is_interactive; then
    if [ -n "$default" ]; then
      printf -v "$var" '%s' "$default"
      return 0
    fi
    if [ "$required" = "yes" ]; then return 1; fi
    return 0
  fi
  local shown="$default"
  if [ -z "$shown" ]; then shown="(empty)"; fi
  printf '%s [%s]: ' "$label" "$shown" >&2
  IFS= read -r answer || answer=''
  answer=$(trim "$answer")
  if [ -z "$answer" ]; then answer="$default"; fi
  printf -v "$var" '%s' "$answer"
}

prompt_yesno() {
  # prompt_yesno <variable-name> <label> <yes|no>
  local var="$1" label="$2" default="${3:-yes}" answer
  local current="${!var-}"
  if [ -n "$current" ]; then return 0; fi
  if ! is_interactive; then printf -v "$var" '%s' "$default"; return 0; fi
  printf '%s [%s]: ' "$label" "$default" >&2
  IFS= read -r answer || answer=''
  answer=$(lower "$(trim "$answer")")
  if [ -z "$answer" ]; then answer="$default"; fi
  case "$answer" in
    y|yes|true|1|on) printf -v "$var" '%s' yes ;;
    *) printf -v "$var" '%s' no ;;
  esac
}

prompt_choice() {
  # prompt_choice <variable-name> <label> <default> <option...>
  local var="$1" label="$2" default="$3"; shift 3
  local -a options=("$@")
  local current="${!var-}"
  if [ -n "$current" ]; then return 0; fi
  if ! is_interactive; then printf -v "$var" '%s' "$default"; return 0; fi
  printf '\n%s\n' "$label" >&2
  local i=1 option
  for option in "${options[@]}"; do
    printf '  %d) %s\n' "$i" "$option" >&2
    i=$((i + 1))
  done
  printf 'Choice [%s]: ' "$default" >&2
  local answer
  IFS= read -r answer || answer=''
  answer=$(trim "$answer")
  if [ -z "$answer" ]; then answer="$default"; fi
  if [[ "$answer" =~ ^[0-9]+$ ]] && [ "$answer" -ge 1 ] && [ "$answer" -le "${#options[@]}" ]; then
    printf -v "$var" '%s' "${options[$((answer - 1))]}"
  else
    printf -v "$var" '%s' "$answer"
  fi
}

# ---------------------------------------------------------------------------
# Commands with staging/plan awareness
# ---------------------------------------------------------------------------

run_cmd() {
  # run_cmd <description> <command...>
  local desc="$1"; shift
  if [ "${PLAN:-0}" = "1" ]; then
    info "would: $desc"
    return 0
  fi
  debug "$desc"
  "$@"
}

apt_install() {
  if [ "${SKIP_APT:-0}" = "1" ]; then
    warn "skipping apt install (--skip-apt): $*"
    return 0
  fi
  if is_staging; then
    info "staging: would install packages: $*"
    return 0
  fi
  is_root || die "installing packages requires root (use sudo or --root for staging)" 3
  DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed" 3
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" || die "apt-get install failed: $*" 3
}

systemctl_real() {
  if is_staging; then
    info "staging: would run: systemctl $*"
    return 0
  fi
  if ! systemd_present; then
    warn "systemd is not available; skipped: systemctl $*"
    return 0
  fi
  systemctl "$@"
}

service_active() {
  if is_staging; then return 0; fi
  systemd_present || return 0
  systemctl is-active --quiet "$1" 2>/dev/null
}

create_system_user() {
  local user="${1:-emailthecode}" home="${2:-/opt/emailthecode}"
  if is_staging; then return 0; fi
  if id -u "$user" >/dev/null 2>&1; then return 0; fi
  useradd --system --home-dir "$home" --shell /usr/sbin/nologin --user-group "$user" \
    || die "could not create system user $user" 3
}

generate_api_key() {
  if command_exists openssl; then
    openssl rand -hex 32
  else
    od -An -N32 -tx1 /dev/urandom | tr -d ' \n'
  fi
}

# ---------------------------------------------------------------------------
# DNS lookups (advisory; never fatal by themselves)
# ---------------------------------------------------------------------------

have_dig() { command_exists dig; }

dig_txt() {
  have_dig || return 1
  dig +short +time=2 +tries=1 TXT "$1" 2>/dev/null | tr -d '"' | tr '\n' ' ' | sed 's/[[:space:]]*$//'
}

dig_a() {
  have_dig || return 1
  dig +short +time=2 +tries=1 A "$1" 2>/dev/null | awk 'NF {print; exit}'
}

dig_aaaa() {
  have_dig || return 1
  dig +short +time=2 +tries=1 AAAA "$1" 2>/dev/null | awk 'NF {print; exit}'
}

dig_ptr() {
  have_dig || return 1
  dig +short +time=2 +tries=1 -x "$1" 2>/dev/null | awk 'NF {print; exit}' | sed 's/\.$//'
}

count_spf_records() {
  have_dig || { printf '0'; return; }
  dig +short +time=2 +tries=1 TXT "$1" 2>/dev/null | tr -d '"' | grep -c '^v=spf1' || true
}
