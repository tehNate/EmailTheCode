#!/usr/bin/env bash
# shellcheck shell=bash
#
# Installation engine shared by install.sh, agent-install.sh, and
# change-configs.sh. It expects common.sh to be sourced first and the
# configuration globals to be populated.
#
# It never prints secret values. All writes honour ROOT_DIR.

# ---------------------------------------------------------------------------
# Paths and state
# ---------------------------------------------------------------------------

core_init_paths() {
  TARGET_APP_DIR="/opt/emailthecode"
  TARGET_ENV_DIR="/etc/emailthecode"
  TARGET_LOG_DIR="/var/log/emailthecode"
  TARGET_UNIT="/etc/systemd/system/emailthecode.service"
  TARGET_NGINX_AVAIL="/etc/nginx/sites-available/emailthecode.conf"
  TARGET_NGINX_ENABLED="/etc/nginx/sites-enabled/emailthecode.conf"
  TARGET_POSTFIX_DIR="/etc/postfix"
  TARGET_POSTFIX_MAIN="/etc/postfix/main.cf"
  TARGET_OPENDKIM_CONF="/etc/opendkim.conf"
  TARGET_OPENDKIM_DIR="/etc/opendkim"

  APP_DIR=$(root_path "$TARGET_APP_DIR")
  ENV_DIR=$(root_path "$TARGET_ENV_DIR")
  LOG_DIR=$(root_path "$TARGET_LOG_DIR")
  UNIT_FILE=$(root_path "$TARGET_UNIT")
  NGINX_AVAIL=$(root_path "$TARGET_NGINX_AVAIL")
  NGINX_ENABLED=$(root_path "$TARGET_NGINX_ENABLED")
  POSTFIX_DIR=$(root_path "$TARGET_POSTFIX_DIR")
  POSTFIX_MAIN=$(root_path "$TARGET_POSTFIX_MAIN")
  OPENDKIM_CONF=$(root_path "$TARGET_OPENDKIM_CONF")
  OPENDKIM_DIR=$(root_path "$TARGET_OPENDKIM_DIR")

  ENV_FILE="$ENV_DIR/emailthecode.env"
  DNS_ENV="$ENV_DIR/dns.env"
  REPORT_FILE="$ENV_DIR/install-report.json"
  DNS_PAGE="$ENV_DIR/dnsupdate.html"
  DNS_TEXT="$ENV_DIR/dnsupdate.txt"
  BACKUP_DIR="$ENV_DIR/backups/$(date -u +%Y%m%dT%H%M%SZ)"
  KEY_DIR="$OPENDKIM_DIR/keys/$MAIL_DOMAIN"
  KEY_PRIVATE="$KEY_DIR/$DKIM_SELECTOR.private"
  KEY_TXT="$KEY_DIR/$DKIM_SELECTOR.txt"

  NODE_BIN="${NODE_BIN:-$(command -v node 2>/dev/null || printf '/usr/bin/node')}"
  TARGET_NODE_BIN="${TARGET_NODE_BIN:-$(pick_system_node 2>/dev/null || printf '/usr/bin/node')}"
  APP_SRC_DIR="${APP_SRC_DIR:-${SRC_DIR:-$(pwd)}}"

  CHECKS=()
  WARNINGS=()
  ERRORS=()
  ACTIONS=()
  CHANGED=()
  NEXT_STEPS=()
  TLS_APPLIED=0
  SERVICE_STARTED=0
  PF_BACKED_UP=0
  ODKIM_BACKED_UP=0
  ENV_BACKED_UP=0
  NGINX_BACKED_UP=0
}

add_check() {
  # add_check <name> <pass|fail|skip> <detail> <critical:0|1>
  CHECKS+=("${1}|${2}|${3}|${4:-0}")
}

add_warning() { WARNINGS+=("$1"); warn "$1"; }
add_error() { ERRORS+=("$1"); err "$1"; }
add_action() { ACTIONS+=("$1"); }
add_next() { NEXT_STEPS+=("$1"); }

display_path() { root_path "$1"; }

# ---------------------------------------------------------------------------
# Detection
# ---------------------------------------------------------------------------

core_detect_preexisting() {
  PREEXISTING_POSTFIX=0
  PREEXISTING_OPENDKIM=0
  PREEXISTING_NGINX=0
  PREEXISTING_SERVICE=0

  if [ -f "$POSTFIX_MAIN" ]; then
    PREEXISTING_POSTFIX=1
  fi

  if [ -f "$OPENDKIM_CONF" ] && ! grep -q "$ETC_MARKER" "$OPENDKIM_CONF" 2>/dev/null; then
    PREEXISTING_OPENDKIM=1
  fi

  if [ -f "$NGINX_AVAIL" ] && ! grep -q "$ETC_MARKER" "$NGINX_AVAIL" 2>/dev/null; then
    PREEXISTING_NGINX=1
  fi

  if [ -f "$ENV_FILE" ]; then
    PREEXISTING_SERVICE=1
  fi

  # On a real host, an installed package counts as pre-existing even if the
  # config file was removed by an administrator.
  if ! is_staging; then
    if command_exists postfix; then PREEXISTING_POSTFIX=1; fi
    if command_exists opendkim && [ ! -f "$OPENDKIM_CONF" ]; then PREEXISTING_OPENDKIM=1; fi
  fi
}

# ---------------------------------------------------------------------------
# Node, user, application files
# ---------------------------------------------------------------------------

core_install_node() {
  local system_node=''
  if system_node=$(pick_system_node); then
    NODE_BIN="$system_node"
    TARGET_NODE_BIN="$system_node"
    return 0
  fi
  if is_staging; then
    TARGET_NODE_BIN="/usr/bin/node"
    NODE_BIN=$(command -v node 2>/dev/null || printf '/usr/bin/node')
    if ! node_ok; then
      add_warning "Node.js 18+ is not installed on this staging host; Node was not installed."
    fi
    return 0
  fi
  if [ "${SKIP_APT:-0}" = "1" ]; then
    add_error "Node.js 18+ is required but missing, and --skip-apt was set."
    return 1
  fi
  command_exists curl || apt_install curl ca-certificates || return 1
  info "installing Node.js ${NODE_MAJOR}.x via NodeSource"
  local setup
  setup=$(mktemp /tmp/nodesource-setup.XXXXXX)
  if ! curl -fsSL "https://deb.nodesource.com/setup_${NODE_MAJOR}.x" -o "$setup"; then
    rm -f "$setup"
    add_error "could not download the NodeSource setup script"
    return 1
  fi
  if ! bash "$setup" >/dev/null 2>&1; then
    rm -f "$setup"
    add_error "NodeSource setup failed"
    return 1
  fi
  rm -f "$setup"
  apt_install nodejs || return 1
  if ! system_node=$(pick_system_node); then
    add_error "Node.js installation did not produce a system Node 18+ binary under /usr/bin or /usr/local/bin"
    return 1
  fi
  NODE_BIN="$system_node"
  TARGET_NODE_BIN="$system_node"
  add_action "Installed Node.js $(node --version)"
  return 0
}

core_create_user() {
  if is_staging; then
    debug "staging: not creating the emailthecode system user"
    return 0
  fi
  if id -u emailthecode >/dev/null 2>&1; then
    return 0
  fi
  create_system_user emailthecode "$TARGET_APP_DIR"
  add_action "Created system user emailthecode"
}

core_install_app() {
  local src="$APP_SRC_DIR"
  if [ ! -f "$src/package.json" ]; then
    add_error "package source not found at $src"
    return 1
  fi
  if [ "$(abspath "$src")" = "$(abspath "$APP_DIR")" ]; then
    debug "application source and destination are the same; skipping copy"
  else
    ensure_dir "$APP_DIR" 0755
    local d
    for d in src bin types docs deploy; do
      if [ -d "$src/$d" ]; then
        rm -rf "${APP_DIR:?}/$d"
        cp -a "$src/$d" "$APP_DIR/$d"
      fi
    done
    local f
    for f in package.json package-lock.json README.md LICENSE CHANGELOG.md .env.example; do
      if [ -f "$src/$f" ]; then cp -a "$src/$f" "$APP_DIR/$f"; fi
    done
    add_action "Installed application files in $TARGET_APP_DIR"
  fi

  if is_staging; then
    if [ "${WITH_NPM:-0}" = "1" ]; then
      core_npm_install || return 1
    else
      debug "staging: skipping npm install (use --with-npm to enable)"
    fi
  else
    core_npm_install || return 1
    chown -R root:root "$APP_DIR" 2>/dev/null || true
    chmod -R go-w "$APP_DIR" 2>/dev/null || true
  fi
  return 0
}

core_npm_install() {
  if ! command_exists npm; then
    add_warning "npm is not available; the app was copied without node_modules"
    return 0
  fi
  info "installing production Node.js dependencies"
  if [ -f "$APP_DIR/package-lock.json" ]; then
    if ( cd "$APP_DIR" && npm ci --omit=dev --no-audit --no-fund >/dev/null 2>&1 ); then
      return 0
    fi
  fi
  if ( cd "$APP_DIR" && npm install --omit=dev --no-audit --no-fund >/dev/null 2>&1 ); then
    return 0
  fi
  add_error "npm install failed in $TARGET_APP_DIR"
  return 1
}

core_ensure_log_dir() {
  ensure_dir "$LOG_DIR" 0750
  chown_if_real emailthecode emailthecode "$LOG_DIR"
}

# ---------------------------------------------------------------------------
# Environment files
# ---------------------------------------------------------------------------

core_ensure_api_key() {
  if [ -n "${EXISTING_API_KEY:-}" ]; then
    API_KEY="$EXISTING_API_KEY"
  else
    API_KEY=$(generate_api_key)
  fi
  [ -n "$API_KEY" ] || { add_error "could not generate an API key"; return 1; }
  return 0
}

core_compute_values() {
  SPF_VALUE=$(spf_value)
  DMARC_VALUE=$(dmarc_value)
  if [ -z "${DNS_PROVIDER_STEPS:-}" ]; then
    DNS_PROVIDER_STEPS=$(provider_steps "$DNS_PROVIDER" "$MAIL_DOMAIN")
  fi
  local base
  base=$(provider_notes "$DNS_PROVIDER" "$MAIL_HOST" "$PUBLIC_IPV4" "$MAIL_DOMAIN")
  case "${NOTES:-}" in
    "")
      NOTES="$base"
      ;;
    "$base"|"$base|"*)
      # Already includes the provider notes (for example on an idempotent re-run).
      ;;
    *)
      NOTES="$base|$NOTES"
      ;;
  esac
}

core_write_env_files() {
  core_ensure_api_key || return 1

  local env_content dns_content
  env_content="# Managed by EmailTheCode ${ETC_VERSION} — do not edit secrets by hand.
# Use \`emailthecode config\` (deploy/change-configs.sh) to change settings.
# Mode 600. The API key is generated once and preserved on upgrades.
EMAILTHECODE_API_KEY=${API_KEY}
EMAILTHECODE_HOST=127.0.0.1
EMAILTHECODE_PORT=${API_PORT}
EMAILTHECODE_LOG_FILE=${TARGET_LOG_DIR}/emailthecode.jsonl
EMAILTHECODE_ALLOWED_FROM_DOMAINS=$(env_quote "$ALLOWED_FROM_DOMAINS")
EMAILTHECODE_RATE_LIMIT=120
# Local Postfix only: loopback SMTP, no external relay, no credentials.
EMAILTHECODE_SMTP_HOST=127.0.0.1
EMAILTHECODE_SMTP_PORT=25
EMAILTHECODE_DOMAIN=$(env_quote "$MAIL_DOMAIN")
EMAILTHECODE_DKIM_SELECTOR=$(env_quote "$DKIM_SELECTOR")
NODE_ENV=production
"

  dns_content="# EmailTheCode DNS/setup settings (no secrets). Managed by ${ETC_VERSION}.
# These values feed \`emailthecode setup\` and the public GET /setup page.
EMAILTHECODE_DOMAIN=$(env_quote "$MAIL_DOMAIN")
EMAILTHECODE_MAIL_HOST=$(env_quote "$MAIL_HOST")
EMAILTHECODE_PUBLIC_IP=$(env_quote "$PUBLIC_IPV4")
EMAILTHECODE_IPV6=$(env_quote "$PUBLIC_IPV6")
EMAILTHECODE_DKIM_SELECTOR=$(env_quote "$DKIM_SELECTOR")
EMAILTHECODE_DKIM_KEY_FILE=$(env_quote "$TARGET_OPENDKIM_DIR/keys/$MAIL_DOMAIN/$DKIM_SELECTOR.txt")
EMAILTHECODE_SPF=$(env_quote "$SPF_VALUE")
EMAILTHECODE_SPF_INCLUDE=$(env_quote "$SPF_INCLUDE")
EMAILTHECODE_SPF_OVERRIDE=$(if [ -n "$SPF_RECORD" ]; then printf true; else printf false; fi)
EMAILTHECODE_DMARC=$(env_quote "$DMARC_VALUE")
EMAILTHECODE_DMARC_POLICY=$(env_quote "$DMARC_POLICY")
EMAILTHECODE_DMARC_RUA=$(env_quote "$DMARC_RUA")
EMAILTHECODE_PROVIDER=$(env_quote "$DNS_PROVIDER")
EMAILTHECODE_PROVIDER_STEPS=$(env_quote "$DNS_PROVIDER_STEPS")
EMAILTHECODE_PTR_HOST=$(env_quote "$MAIL_HOST")
EMAILTHECODE_PTR_PROVIDER=$(env_quote "$PTR_PROVIDER")
EMAILTHECODE_TEST_HOST=$(env_quote "$TEST_HOST")
EMAILTHECODE_TEST_RECIPIENT=$(env_quote "$TEST_RECIPIENT")
EMAILTHECODE_API_HOST=$(env_quote "$API_HOST")
EMAILTHECODE_NGINX=$(env_quote "$ENABLE_NGINX")
EMAILTHECODE_TLS=$(env_quote "$ENABLE_TLS")
EMAILTHECODE_CERTBOT_EMAIL=$(env_quote "$CERTBOT_EMAIL")
EMAILTHECODE_NODE_MAJOR=$(env_quote "$NODE_MAJOR")
EMAILTHECODE_EXTRA_A=$(env_quote "$EXTRA_A")
EMAILTHECODE_BRAND=$(env_quote "$BRAND")
EMAILTHECODE_NOTES=$(env_quote "$NOTES")
EMAILTHECODE_SEND_ONLY=true
"

  write_file "$ENV_FILE" 0600 "$env_content"
  write_file "$DNS_ENV" 0640 "$dns_content"
  chown_if_real root emailthecode "$ENV_FILE"
  chown_if_real root emailthecode "$DNS_ENV"
  add_action "Wrote $TARGET_ENV_DIR/emailthecode.env (mode 600) and dns.env"
  return 0
}

# ---------------------------------------------------------------------------
# DKIM
# ---------------------------------------------------------------------------

core_dkim_txt_from_private() {
  local key="$1"
  [ -f "$key" ] || return 1
  command_exists openssl || return 1
  local pub
  pub=$(openssl rsa -in "$key" -pubout -outform DER 2>/dev/null | base64 | tr -d '\n')
  [ -n "$pub" ] || return 1
  printf '%s._domainkey\tIN\tTXT\t( "v=DKIM1; h=sha256; k=rsa; " "p=%s" )  ; ----- DKIM key %s for %s\n' \
    "$DKIM_SELECTOR" "$pub" "$DKIM_SELECTOR" "$MAIL_DOMAIN"
}

core_generate_dkim_key() {
  ensure_dir "$KEY_DIR" 0750
  local regenerated=0

  if [ -s "$KEY_PRIVATE" ]; then
    if [ "${FORCE:-0}" = "1" ] || [ "${REGEN_DKIM:-0}" = "1" ]; then
      local backup
      backup=$(backup_path "$KEY_PRIVATE" "$BACKUP_DIR" dkim)
      debug "backed up old DKIM key to $backup"
      rm -f "$KEY_PRIVATE" "$KEY_TXT"
      regenerated=1
    else
      debug "keeping existing DKIM key $TARGET_OPENDKIM_DIR/keys/$MAIL_DOMAIN/$DKIM_SELECTOR.private"
      if [ ! -s "$KEY_TXT" ]; then
        core_dkim_txt_from_private "$KEY_PRIVATE" > "$KEY_TXT" || {
          add_error "existing DKIM private key is present but the public TXT value could not be derived"
          return 1
        }
        add_warning "regenerated the public DKIM TXT file from the existing private key"
      fi
      chmod 0600 "$KEY_PRIVATE" 2>/dev/null || true
      chmod 0644 "$KEY_TXT" 2>/dev/null || true
      chown_if_real opendkim opendkim "$KEY_DIR" 2>/dev/null || true
      chown_if_real opendkim opendkim "$KEY_PRIVATE" 2>/dev/null || true
      return 0
    fi
  else
    regenerated=1
  fi

  if [ "$regenerated" = "1" ]; then
    local generated=0
    if command_exists opendkim-genkey; then
      local out
      out=$(mktemp "${TMPDIR:-/tmp}/opendkim-genkey.XXXXXX")
      if opendkim-genkey -b 2048 -d "$MAIL_DOMAIN" -s "$DKIM_SELECTOR" -D "$KEY_DIR" >"$out" 2>&1; then
        generated=1
      else
        debug "opendkim-genkey failed: $(tr '\n' ' ' < "$out")"
      fi
      rm -f "$out"
    fi
    if [ "$generated" = "0" ]; then
      if ! command_exists openssl; then
        add_error "neither opendkim-genkey nor openssl is available to generate a DKIM key"
        return 1
      fi
      info "generating a 2048-bit DKIM key with openssl"
      openssl genrsa -out "$KEY_PRIVATE" 2048 >/dev/null 2>&1 || {
        add_error "openssl could not generate the DKIM key"
        return 1
      }
      core_dkim_txt_from_private "$KEY_PRIVATE" > "$KEY_TXT" || {
        add_error "could not derive the DKIM public key"
        return 1
      }
    fi
    chmod 0600 "$KEY_PRIVATE" 2>/dev/null || true
    chmod 0644 "$KEY_TXT" 2>/dev/null || true
    chown_if_real opendkim opendkim "$KEY_DIR" 2>/dev/null || true
    chown_if_real opendkim opendkim "$KEY_PRIVATE" 2>/dev/null || true
    add_action "Generated a 2048-bit DKIM key for $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN"
  fi

  [ -s "$KEY_PRIVATE" ] || { add_error "DKIM private key was not created at $TARGET_OPENDKIM_DIR/keys/$MAIL_DOMAIN/$DKIM_SELECTOR.private"; return 1; }
  [ -s "$KEY_TXT" ] || { add_error "DKIM public TXT file was not created"; return 1; }
  grep -q 'p=' "$KEY_TXT" || { add_error "DKIM public TXT file does not contain p="; return 1; }
  return 0
}

# ---------------------------------------------------------------------------
# Postfix
# ---------------------------------------------------------------------------

pf_get() {
  local key="${1-}" value=''
  [ -f "$POSTFIX_MAIN" ] || return 1
  # Read the raw value from main.cf. Do not call `postconf -h` here: it can
  # perform a DNS lookup for hostname values (a 2-second timeout on a host
  # whose mail name does not resolve yet).
  value=$(awk -v k="$key" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      sub(/^[^=]*=[[:space:]]*/, "", $0)
      print
      exit
    }
  ' "$POSTFIX_MAIN")
  if [ -n "$value" ]; then printf '%s' "$value"; return 0; fi
  # An empty assignment (for example `relayhost =`) is a valid, intentional
  # value. Report success only if the key exists at all.
  if awk -v k="$key" '$0 ~ "^[[:space:]]*" k "[[:space:]]*=" { found=1 } END { exit(found ? 0 : 1) }' "$POSTFIX_MAIN"; then
    printf ''
    return 0
  fi
  return 1
}

pf_set() {
  local key="${1-}" value="${2-}"
  if command_exists postconf; then
    postconf -c "$POSTFIX_DIR" -e "${key}=${value}" >/dev/null 2>&1 || return 1
  else
    local tmp="${POSTFIX_MAIN}.tmp.$$"
    awk -v k="$key" -v v="$value" '
      BEGIN { done = 0 }
      $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { print k " = " v; done = 1; next }
      { print }
      END { if (!done) print k " = " v }
    ' "$POSTFIX_MAIN" > "$tmp"
    mv -f "$tmp" "$POSTFIX_MAIN"
  fi
  local check
  check=$(pf_get "$key")
  [ "$check" = "$value" ] || {
    add_error "Postfix did not accept $key=$value (got: $check)"
    return 1
  }
}

core_postfix_backup() {
  if [ "$PF_BACKED_UP" = "1" ]; then return 0; fi
  if [ -f "$POSTFIX_MAIN" ]; then
    backup_path "$POSTFIX_MAIN" "$BACKUP_DIR" postfix >/dev/null
    add_action "Backed up $TARGET_POSTFIX_MAIN"
  fi
  PF_BACKED_UP=1
}

pf_collect_conflicts() {
  # Sets PF_CONFLICTS array. Only runs when main.cf exists.
  PF_CONFLICTS=()
  [ -f "$POSTFIX_MAIN" ] || return 0
  local ii md rh sm nsm
  ii=$(pf_get inet_interfaces)
  md=$(pf_get mydestination)
  rh=$(pf_get relayhost)
  sm=$(pf_get smtpd_milters)
  nsm=$(pf_get non_smtpd_milters)

  case "$ii" in
    loopback-only|loopback|127.0.0.1|localhost) ;;
    *) PF_CONFLICTS+=("inet_interfaces is '$ii' (send-only requires loopback-only)") ;;
  esac

  if [ -n "$rh" ]; then
    PF_CONFLICTS+=("relayhost is set to '$rh' (the installer is local-Postfix only)")
  fi

  local milters="$sm $nsm"
  if [ -n "$(trim "$milters")" ]; then
    case "$milters" in
      *12301*) ;;
      *) PF_CONFLICTS+=("existing Postfix milters are configured ($milters); refusing to replace them") ;;
    esac
  fi

  if [ -n "$md" ]; then
    local entry allowed
    local IFS=','
    for entry in $md; do
      entry=$(trim "$entry")
      allowed=0
      case "$entry" in
        localhost|localhost.localdomain|localhost.*|127.0.0.1|'[::1]'|"$MAIL_HOST"|"$MAIL_DOMAIN") allowed=1 ;;
        *) allowed=1; case "$entry" in *.*) allowed=0 ;; esac ;;
      esac
      if [ "$allowed" = "0" ]; then
        PF_CONFLICTS+=("mydestination contains '$entry' (send-only uses localhost only)")
      fi
    done
    unset IFS
  fi
}

core_postfix_conflicts_or_die() {
  pf_collect_conflicts
  if [ ${#PF_CONFLICTS[@]} -gt 0 ]; then
    local c
    for c in "${PF_CONFLICTS[@]}"; do add_error "Postfix conflict: $c"; done
    if [ "${FORCE:-0}" != "1" ]; then
      add_error "Refusing to change an existing Postfix configuration without --force. Back up and re-run with --force if this host is dedicated to EmailTheCode."
      return 1
    fi
    add_warning "--force: taking over the existing Postfix configuration (backup saved under $TARGET_ENV_DIR/backups)"
  fi
  return 0
}

core_postfix_base() {
  if [ -f "$POSTFIX_MAIN" ]; then return 0; fi
  if is_staging; then
    ensure_dir "$POSTFIX_DIR" 0755
    write_file "$POSTFIX_MAIN" 0644 "# Minimal Postfix main.cf created by the EmailTheCode staging installer.
compatibility_level = 3.6
myhostname = $MAIL_HOST
mydomain = $MAIL_DOMAIN
myorigin = \$myhostname
inet_interfaces = loopback-only
mydestination = localhost
mynetworks = 127.0.0.0/8 [::1]/128
"
    return 0
  fi
  if command_exists postfix && [ -f "$POSTFIX_MAIN" ]; then return 0; fi
  if [ "${SKIP_APT:-0}" = "1" ]; then
    add_error "Postfix is not installed and --skip-apt was set"
    return 1
  fi
  if command_exists debconf-set-selections; then
    printf 'postfix postfix/main_mailer_type select Local only\n' | debconf-set-selections || true
    printf 'postfix postfix/mailname string %s\n' "$MAIL_HOST" | debconf-set-selections || true
  fi
  apt_install postfix mailutils || return 1
  [ -f "$POSTFIX_MAIN" ] || { add_error "Postfix installation did not create $TARGET_POSTFIX_MAIN"; return 1; }
  return 0
}

core_apply_postfix() {
  core_postfix_base || return 1
  core_postfix_conflicts_or_die || return 1
  core_postfix_backup

  if [ "${FORCE:-0}" = "1" ]; then
    # A forced takeover of a relay setup becomes local-only.
    pf_set relayhost '' || return 1
  fi

  local key value
  while IFS='=' read -r key value; do
    [ -n "$key" ] || continue
    pf_set "$key" "$value" || return 1
  done <<EOF
myhostname=$MAIL_HOST
mydomain=$MAIL_DOMAIN
myorigin=$MAIL_HOST
inet_interfaces=loopback-only
mydestination=localhost
mynetworks=127.0.0.0/8 [::1]/128
smtpd_milters=inet:127.0.0.1:12301
non_smtpd_milters=inet:127.0.0.1:12301
milter_default_action=accept
milter_protocol=6
smtp_tls_security_level=may
smtp_tls_CApath=/etc/ssl/certs
EOF

  if ! is_staging && command_exists postfix; then
    postfix check >/dev/null 2>&1 || add_warning "postfix check reported a problem; review /var/log/mail.log"
    systemctl_real enable postfix || true
    if [ "${ETC_SKIP_SERVICE_RESTART:-0}" != "1" ]; then
      systemctl_real restart postfix || { add_error "could not restart Postfix"; return 1; }
    fi
  fi
  add_action "Applied send-only Postfix settings (loopback-only, no relay, milters on 12301)"
  return 0
}

# ---------------------------------------------------------------------------
# OpenDKIM
# ---------------------------------------------------------------------------

core_install_opendkim_packages() {
  if is_staging; then return 0; fi
  if command_exists opendkim && command_exists opendkim-genkey; then return 0; fi
  if [ "${SKIP_APT:-0}" = "1" ]; then
    add_error "OpenDKIM/opendkim-tools are missing and --skip-apt was set"
    return 1
  fi
  apt_install opendkim opendkim-tools || return 1
  command_exists opendkim || { add_error "opendkim was not installed"; return 1; }
  return 0
}

core_opendkim_conflicts() {
  ODKIM_CONFLICTS=()
  if [ -f "$OPENDKIM_CONF" ] && ! grep -q "$ETC_MARKER" "$OPENDKIM_CONF" 2>/dev/null; then
    if [ "$PREEXISTING_OPENDKIM" = "1" ]; then
      ODKIM_CONFLICTS+=("$TARGET_OPENDKIM_CONF already exists and is not managed by EmailTheCode")
    fi
  fi
}

core_apply_opendkim() {
  core_install_opendkim_packages || return 1
  core_opendkim_conflicts
  if [ ${#ODKIM_CONFLICTS[@]} -gt 0 ]; then
    local c
    for c in "${ODKIM_CONFLICTS[@]}"; do add_error "OpenDKIM conflict: $c"; done
    if [ "${FORCE:-0}" != "1" ]; then
      add_error "Refusing to replace an existing OpenDKIM configuration without --force."
      return 1
    fi
    add_warning "--force: replacing the existing OpenDKIM configuration (backup saved under $TARGET_ENV_DIR/backups)"
  fi

  if [ "$ODKIM_BACKED_UP" = "0" ] && [ -f "$OPENDKIM_CONF" ]; then
    backup_path "$OPENDKIM_CONF" "$BACKUP_DIR" opendkim >/dev/null
    add_action "Backed up $TARGET_OPENDKIM_CONF"
    ODKIM_BACKED_UP=1
  fi

  render_template "$APP_SRC_DIR/deploy/opendkim/opendkim.conf" "$OPENDKIM_CONF" \
    OPENDKIM_DIR "$TARGET_OPENDKIM_DIR" || return 1
  render_template "$APP_SRC_DIR/deploy/opendkim/key.table" "$OPENDKIM_DIR/key.table" \
    DKIM_SELECTOR "$DKIM_SELECTOR" MAIL_DOMAIN "$MAIL_DOMAIN" KEY_DIR "$TARGET_OPENDKIM_DIR/keys/$MAIL_DOMAIN" || return 1
  render_template "$APP_SRC_DIR/deploy/opendkim/signing.table" "$OPENDKIM_DIR/signing.table" \
    MAIL_DOMAIN "$MAIL_DOMAIN" DKIM_SELECTOR "$DKIM_SELECTOR" || return 1
  render_template "$APP_SRC_DIR/deploy/opendkim/trusted.hosts" "$OPENDKIM_DIR/trusted.hosts" \
    MAIL_HOST "$MAIL_HOST" || return 1

  chmod 0644 "$OPENDKIM_CONF" "$OPENDKIM_DIR/key.table" "$OPENDKIM_DIR/signing.table" "$OPENDKIM_DIR/trusted.hosts" 2>/dev/null || true
  chown_if_real opendkim opendkim "$OPENDKIM_DIR/key.table" 2>/dev/null || true
  chown_if_real opendkim opendkim "$OPENDKIM_DIR/signing.table" 2>/dev/null || true
  chown_if_real opendkim opendkim "$OPENDKIM_DIR/trusted.hosts" 2>/dev/null || true

  if ! is_staging; then
    systemctl_real enable opendkim || true
    if [ "${ETC_SKIP_SERVICE_RESTART:-0}" != "1" ]; then
      systemctl_real restart opendkim || { add_error "could not restart OpenDKIM"; return 1; }
    fi
  fi
  add_action "Configured OpenDKIM on inet:127.0.0.1:12301 for $MAIL_DOMAIN ($DKIM_SELECTOR)"
  return 0
}

# ---------------------------------------------------------------------------
# systemd unit
# ---------------------------------------------------------------------------

core_install_unit() {
  render_template "$APP_SRC_DIR/deploy/systemd/emailthecode.service" "$UNIT_FILE" \
    APP_DIR "$TARGET_APP_DIR" \
    ENV_DIR "$TARGET_ENV_DIR" \
    LOG_DIR "$TARGET_LOG_DIR" \
    USER "emailthecode" \
    GROUP "emailthecode" \
    NODE_BIN "$TARGET_NODE_BIN" || return 1
  chmod 0644 "$UNIT_FILE" 2>/dev/null || true
  if ! is_staging; then
    systemctl_real daemon-reload || true
  fi
  add_action "Installed systemd unit $TARGET_UNIT"
  return 0
}

# ---------------------------------------------------------------------------
# nginx / TLS
# ---------------------------------------------------------------------------

core_install_nginx() {
  if [ "$ENABLE_NGINX" != "yes" ]; then
    add_warning "nginx reverse proxy disabled; the API is bound to 127.0.0.1:${API_PORT}. Use an SSH tunnel or set up a proxy yourself."
    return 0
  fi

  if [ -f "$NGINX_AVAIL" ] && ! grep -q "$ETC_MARKER" "$NGINX_AVAIL" 2>/dev/null; then
    add_error "nginx config conflict: $TARGET_NGINX_AVAIL exists and is not managed by EmailTheCode"
    if [ "${FORCE:-0}" != "1" ]; then
      add_error "Refusing to replace the existing nginx site without --force."
      return 1
    fi
    add_warning "--force: replacing the existing nginx site (backup saved under $TARGET_ENV_DIR/backups)"
  fi

  if ! is_staging && [ ! -f "$NGINX_ENABLED" ]; then
    if [ "${SKIP_APT:-0}" != "1" ] && ! command_exists nginx; then
      apt_install nginx || return 1
    fi
    if [ "$ENABLE_TLS" = "yes" ] && [ "${SKIP_APT:-0}" != "1" ] && ! command_exists certbot; then
      apt_install certbot python3-certbot-nginx || add_warning "could not install certbot; TLS was skipped"
    fi
  fi

  if [ -f "$NGINX_AVAIL" ] && [ "$NGINX_BACKED_UP" = "0" ]; then
    backup_path "$NGINX_AVAIL" "$BACKUP_DIR" nginx >/dev/null
    add_action "Backed up $TARGET_NGINX_AVAIL"
    NGINX_BACKED_UP=1
  fi

  render_template "$APP_SRC_DIR/deploy/nginx/emailthecode.conf" "$NGINX_AVAIL" \
    API_HOST "$API_HOST" API_PORT "$API_PORT" || return 1
  ensure_dir "$(dirname "$NGINX_ENABLED")" 0755
  ln -sfn "../sites-available/emailthecode.conf" "$NGINX_ENABLED"

  if ! is_staging && command_exists nginx; then
    if ! nginx -t >/dev/null 2>&1; then
      add_error "nginx -t failed; the previous configuration was backed up in $TARGET_ENV_DIR/backups"
      return 1
    fi
    systemctl_real enable nginx || true
    if [ "${ETC_SKIP_SERVICE_RESTART:-0}" != "1" ]; then
      systemctl_real reload nginx || systemctl_real restart nginx || add_warning "could not reload nginx"
    fi
  fi
  add_action "Configured nginx reverse proxy for $API_HOST -> 127.0.0.1:$API_PORT"

  if [ "$ENABLE_TLS" = "yes" ]; then
    if is_staging; then
      add_warning "staging: certbot was not run. After DNS points $API_HOST at this host, run: certbot --nginx -d $API_HOST"
    elif [ "${SKIP_APT:-0}" = "1" ]; then
      add_warning "TLS requested but --skip-apt was set; run certbot manually after DNS is ready"
    elif ! command_exists certbot; then
      add_warning "TLS requested but certbot is not installed; run: apt-get install certbot python3-certbot-nginx"
    else
      local resolved
      resolved=$(dig_a "$API_HOST")
      if [ -z "$resolved" ]; then
        add_warning "TLS: $API_HOST does not resolve yet; skipped certbot. Re-run after DNS is live: certbot --nginx -d $API_HOST"
      elif [ "$resolved" != "$PUBLIC_IPV4" ]; then
        add_warning "TLS: $API_HOST resolves to $resolved, not $PUBLIC_IPV4; skipped certbot to avoid a failed challenge"
      else
        if certbot --nginx --non-interactive --agree-tos --redirect -m "$CERTBOT_EMAIL" -d "$API_HOST" >/dev/null 2>&1; then
          TLS_APPLIED=1
          add_action "Requested and installed a TLS certificate for $API_HOST"
        else
          add_warning "certbot could not obtain a certificate for $API_HOST; HTTP still works. Check DNS and re-run certbot."
        fi
      fi
    fi
  fi
  return 0
}

# ---------------------------------------------------------------------------
# DNS page
# ---------------------------------------------------------------------------

core_generate_dns_page() {
  local cli="$APP_DIR/bin/emailthecode.js"
  if [ ! -f "$cli" ]; then
    add_warning "DNS page not generated: $TARGET_APP_DIR/bin/emailthecode.js is missing"
    return 0
  fi
  if ! command_exists "$NODE_BIN"; then
    add_warning "DNS page not generated: Node.js is missing"
    return 0
  fi
  ensure_dir "$ENV_DIR" 0755

  local -a args=(
    setup
    --domain "$MAIL_DOMAIN"
    --mail-host "$MAIL_HOST"
    --ip "$PUBLIC_IPV4"
    --dkim-selector "$DKIM_SELECTOR"
    --dkim-key-file "$KEY_TXT"
    --spf "$SPF_VALUE"
    --dmarc "$DMARC_VALUE"
    --provider "$DNS_PROVIDER"
    --provider-steps "$DNS_PROVIDER_STEPS"
    --ptr-provider "$PTR_PROVIDER"
    --ptr-host "$MAIL_HOST"
    --brand "$BRAND"
    --notes "$NOTES"
    --out "$DNS_PAGE"
  )
  if [ -n "$PUBLIC_IPV6" ]; then args+=(--ipv6 "$PUBLIC_IPV6"); fi
  if [ -n "$EXTRA_A" ]; then args+=(--extra-a "$EXTRA_A"); fi

  if ! "$NODE_BIN" "$cli" "${args[@]}" >/dev/null 2>"$DNS_PAGE.err"; then
    add_warning "could not generate the DNS instruction page: $(tr '\n' ' ' < "$DNS_PAGE.err" | head -c 300)"
    rm -f "$DNS_PAGE.err"
    return 0
  fi
  rm -f "$DNS_PAGE.err"

  local -a txt_args=("${args[@]}")
  # Replace the trailing --out with the text output path.
  local i
  for i in "${!txt_args[@]}"; do
    if [ "${txt_args[$i]}" = "--out" ]; then txt_args[$((i + 1))]="$DNS_TEXT"; fi
  done
  txt_args+=(--format txt)
  "$NODE_BIN" "$cli" "${txt_args[@]}" >/dev/null 2>&1 || true

  chmod 0644 "$DNS_PAGE" "$DNS_TEXT" 2>/dev/null || true
  add_action "Generated the DNS walkthrough at $TARGET_ENV_DIR/dnsupdate.html"
  return 0
}

# ---------------------------------------------------------------------------
# Services
# ---------------------------------------------------------------------------

core_start_services() {
  if [ "${NO_START:-0}" = "1" ]; then
    add_warning "--no-start: services were configured but not started"
    return 0
  fi
  if is_staging; then
    debug "staging: not starting services"
    return 0
  fi
  systemctl_real daemon-reload || true
  systemctl_real enable --now opendkim || add_warning "could not enable/start OpenDKIM"
  systemctl_real enable --now postfix || add_warning "could not enable/start Postfix"
  systemctl_real enable emailthecode || add_warning "could not enable EmailTheCode"
  systemctl_real restart emailthecode || { add_error "could not start EmailTheCode"; return 1; }
  SERVICE_STARTED=1
  add_action "Started and enabled opendkim, postfix, and emailthecode"
  return 0
}

# ---------------------------------------------------------------------------
# Verification
# ---------------------------------------------------------------------------

file_mode() {
  local path="${1-}"
  [ -e "$path" ] || { printf ''; return 0; }
  stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null || printf ''
}

core_check_env() {
  if [ ! -f "$ENV_FILE" ]; then
    add_check "env_file" fail "$TARGET_ENV_DIR/emailthecode.env is missing" 1
    return
  fi
  local mode smtp key
  mode=$(file_mode "$ENV_FILE")
  smtp=$(read_env_value "$ENV_FILE" EMAILTHECODE_SMTP_HOST)
  key=$(read_env_value "$ENV_FILE" EMAILTHECODE_API_KEY)
  if [ "$mode" != "600" ]; then
    add_check "env_permissions" fail "emailthecode.env mode is $mode (expected 600)" 1
  else
    add_check "env_permissions" pass "emailthecode.env is mode 600" 1
  fi
  if [ -n "$key" ]; then
    add_check "api_key" pass "API key is present (value not shown)" 1
  else
    add_check "api_key" fail "API key is missing" 1
  fi
  if [ "$smtp" = "127.0.0.1" ] || [ "$smtp" = "localhost" ] || [ -z "$smtp" ]; then
    add_check "local_postfix" pass "delivery uses local Postfix (loopback only)" 1
  else
    add_check "local_postfix" fail "EMAILTHECODE_SMTP_HOST is not loopback: $smtp" 1
  fi
}

core_check_unit() {
  if [ ! -f "$UNIT_FILE" ]; then
    add_check "systemd_unit" fail "$TARGET_UNIT is missing" 1
    return
  fi
  if grep -q 'ExecStart=.*bin/emailthecode.js serve' "$UNIT_FILE" && grep -q 'User=emailthecode' "$UNIT_FILE"; then
    add_check "systemd_unit" pass "hardened unit present with emailthecode user" 1
  else
    add_check "systemd_unit" fail "unit file is missing ExecStart/User" 1
  fi
  if is_staging; then
    add_check "service_active" skip "staging mode: systemd was not started" 0
  elif [ "${NO_START:-0}" = "1" ]; then
    add_check "service_active" skip "service start skipped (--no-start)" 0
  elif service_active emailthecode; then
    add_check "service_active" pass "emailthecode.service is active" 1
  else
    add_check "service_active" fail "emailthecode.service is not active" 1
  fi
}

core_check_postfix() {
  local ii md milter relay
  ii=$(pf_get inet_interfaces)
  md=$(pf_get mydestination)
  milter="$(pf_get smtpd_milters) $(pf_get non_smtpd_milters)"
  relay=$(pf_get relayhost)
  if [ "$ii" = "loopback-only" ] || [ "$ii" = "loopback" ]; then
    add_check "postfix_loopback" pass "inet_interfaces=$ii" 1
  else
    add_check "postfix_loopback" fail "inet_interfaces is '$ii'" 1
  fi
  case "$milter" in
    *12301*) add_check "postfix_milter" pass "milters point at 127.0.0.1:12301" 1 ;;
    *) add_check "postfix_milter" fail "milters do not include 127.0.0.1:12301" 1 ;;
  esac
  if [ -z "$relay" ] || [ "$relay" = " " ]; then
    add_check "postfix_relay" pass "no relayhost configured" 1
  else
    add_check "postfix_relay" fail "relayhost is configured: $relay" 1
  fi
  add_check "postfix_mydestination" pass "mydestination=$md" 0
  if is_staging; then
    add_check "postfix_active" skip "staging mode: postfix was not restarted" 0
  elif service_active postfix; then
    add_check "postfix_active" pass "postfix.service is active" 1
  else
    add_check "postfix_active" fail "postfix.service is not active" 1
  fi
}

core_check_opendkim() {
  if [ ! -f "$OPENDKIM_CONF" ]; then
    add_check "opendkim_config" fail "$TARGET_OPENDKIM_CONF is missing" 1
    return
  fi
  if grep -q "$ETC_MARKER" "$OPENDKIM_CONF" && grep -q 'Socket inet:12301@localhost' "$OPENDKIM_CONF"; then
    add_check "opendkim_config" pass "managed OpenDKIM config listens on 12301" 1
  else
    add_check "opendkim_config" fail "OpenDKIM config is not the managed 12301 configuration" 1
  fi
  if [ -s "$KEY_PRIVATE" ] && [ -s "$KEY_TXT" ]; then
    local kmode
    kmode=$(file_mode "$KEY_PRIVATE")
    if [ "$kmode" = "600" ]; then
      add_check "dkim_key" pass "2048-bit DKIM key present (mode 600, value not shown)" 1
    else
      add_check "dkim_key" fail "DKIM private key mode is $kmode (expected 600)" 1
    fi
  else
    add_check "dkim_key" fail "DKIM key files are missing" 1
  fi

  if command_exists opendkim-testmsg && [ -s "$KEY_PRIVATE" ]; then
    local tmp msg out
    tmp=$(mktemp -d "${TMPDIR:-/tmp}/emailthecode-dkim.XXXXXX")
    msg="$tmp/msg.eml"
    out="$tmp/signed.eml"
    cat > "$msg" <<EOF
From: Test <noreply@$MAIL_DOMAIN>
To: $TEST_RECIPIENT
Subject: EmailTheCode DKIM self-test
Date: $(date -u +"%a, %d %b %Y %H:%M:%S +0000")
Message-ID: <self-test@$MAIL_DOMAIN>
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8

This is a local DKIM signing test. It is not delivered.
EOF
    if opendkim-testmsg -d "$MAIL_DOMAIN" -s "$DKIM_SELECTOR" -k "$KEY_PRIVATE" -t "$tmp" < "$msg" > "$out" 2>"$tmp/err"; then
      if grep -q '^DKIM-Signature:' "$out"; then
        add_check "dkim_signing" pass "local signing test produced a DKIM-Signature" 1
      else
        add_check "dkim_signing" fail "opendkim-testmsg did not produce a DKIM-Signature" 1
      fi
    else
      add_check "dkim_signing" fail "opendkim-testmsg failed: $(tr '\n' ' ' < "$tmp/err" | head -c 200)" 1
    fi
    rm -rf "$tmp"
  else
    add_check "dkim_signing" skip "opendkim-testmsg is not available" 0
  fi

  if is_staging; then
    add_check "opendkim_testkey" skip "staging mode: DNS key check skipped" 0
  elif command_exists opendkim-testkey; then
    local tk
    if tk=$(opendkim-testkey -d "$MAIL_DOMAIN" -s "$DKIM_SELECTOR" -x "$OPENDKIM_CONF" 2>&1); then
      add_check "opendkim_testkey" pass "opendkim-testkey verified the published DNS key" 0
    else
      add_check "opendkim_testkey" fail "opendkim-testkey: $(printf '%s' "$tk" | tr '\n' ' ' | head -c 220)" 0
    fi
  else
    add_check "opendkim_testkey" skip "opendkim-testkey is not available" 0
  fi

  if is_staging; then
    add_check "opendkim_active" skip "staging mode: opendkim was not restarted" 0
  elif service_active opendkim; then
    add_check "opendkim_active" pass "opendkim.service is active" 1
  else
    add_check "opendkim_active" fail "opendkim.service is not active" 1
  fi
}

core_dns_enabled() {
  case "${DNS_CHECK:-auto}" in
    no|false|0) return 1 ;;
    yes|true|1) return 0 ;;
    auto) is_staging && return 1 || return 0 ;;
    *) is_staging && return 1 || return 0 ;;
  esac
}

core_check_dns() {
  if ! core_dns_enabled; then
    add_check "dns_checks" skip "DNS checks disabled (staging or --no-dns-check)" 0
    return
  fi
  if ! have_dig; then
    add_check "dns_checks" skip "dig is not installed" 0
    return
  fi

  local a txt ptr
  a=$(dig_a "$MAIL_HOST")
  if [ "$a" = "$PUBLIC_IPV4" ]; then
    add_check "dns_a" pass "$MAIL_HOST A -> $a" 0
  elif [ -z "$a" ]; then
    add_check "dns_a" fail "$MAIL_HOST has no A record yet" 0
  else
    add_check "dns_a" fail "$MAIL_HOST A is $a (expected $PUBLIC_IPV4)" 0
  fi

  if [ -n "$PUBLIC_IPV6" ]; then
    local aaaa
    aaaa=$(dig_aaaa "$MAIL_HOST")
    if [ "$aaaa" = "$PUBLIC_IPV6" ]; then
      add_check "dns_aaaa" pass "$MAIL_HOST AAAA -> $aaaa" 0
    else
      add_check "dns_aaaa" fail "$MAIL_HOST AAAA is '${aaaa:-missing}' (expected $PUBLIC_IPV6)" 0
    fi
  fi

  txt=$(dig_txt "$MAIL_DOMAIN")
  if printf '%s' "$txt" | grep -q 'v=spf1'; then
    if printf '%s' "$txt" | grep -q "ip4:${PUBLIC_IPV4}"; then
      add_check "dns_spf" pass "SPF present and authorizes $PUBLIC_IPV4" 0
    else
      add_check "dns_spf" fail "SPF is present but does not authorize $PUBLIC_IPV4" 0
    fi
    local count
    count=$(count_spf_records "$MAIL_DOMAIN")
    if [ "${count:-0}" -gt 1 ]; then
      add_check "dns_spf_count" fail "found $count SPF records at the apex; keep exactly one" 0
    else
      add_check "dns_spf_count" pass "one SPF record at the apex" 0
    fi
  else
    add_check "dns_spf" fail "no SPF TXT record at $MAIL_DOMAIN yet" 0
  fi

  txt=$(dig_txt "$DKIM_SELECTOR._domainkey.$MAIL_DOMAIN")
  if printf '%s' "$txt" | grep -q 'p='; then
    add_check "dns_dkim" pass "DKIM TXT exists at $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN" 0
  else
    add_check "dns_dkim" fail "DKIM TXT is missing at $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN" 0
  fi

  txt=$(dig_txt "_dmarc.$MAIL_DOMAIN")
  if printf '%s' "$txt" | grep -q 'v=DMARC1'; then
    add_check "dns_dmarc" pass "DMARC TXT present at _dmarc.$MAIL_DOMAIN" 0
  else
    add_check "dns_dmarc" fail "DMARC TXT is missing at _dmarc.$MAIL_DOMAIN" 0
  fi

  ptr=$(dig_ptr "$PUBLIC_IPV4")
  if [ "$(lower "$ptr")" = "$(lower "$MAIL_HOST")" ]; then
    add_check "dns_ptr" pass "PTR for $PUBLIC_IPV4 -> $ptr" 0
  elif [ -z "$ptr" ]; then
    add_check "dns_ptr" fail "no PTR for $PUBLIC_IPV4 yet (set it at your hosting provider)" 0
  else
    add_check "dns_ptr" fail "PTR for $PUBLIC_IPV4 is $ptr (expected $MAIL_HOST)" 0
  fi

  local mx
  mx=$(dig +short +time=2 +tries=1 MX "$MAIL_HOST" 2>/dev/null | tr '\n' ' ' | sed 's/[[:space:]]*$//')
  if [ -z "$mx" ]; then
    add_check "dns_mx" pass "no MX for the send-only mail host" 0
  else
    add_check "dns_mx" fail "MX exists for $MAIL_HOST ($mx); a send-only host should not advertise MX" 0
  fi
}

core_check_nginx() {
  if [ "$ENABLE_NGINX" != "yes" ]; then
    add_check "nginx" skip "nginx disabled" 0
    return
  fi
  if [ ! -f "$NGINX_AVAIL" ]; then
    add_check "nginx" fail "$TARGET_NGINX_AVAIL is missing" 0
    return
  fi
  if grep -q 'proxy_pass http://127.0.0.1:' "$NGINX_AVAIL"; then
    add_check "nginx" pass "reverse proxy present for $API_HOST" 0
  else
    add_check "nginx" fail "nginx site does not contain a loopback proxy_pass" 0
  fi
  if ! is_staging && command_exists nginx; then
    if nginx -t >/dev/null 2>&1; then
      add_check "nginx_config_test" pass "nginx -t succeeded" 0
    else
      add_check "nginx_config_test" fail "nginx -t failed" 0
    fi
  else
    add_check "nginx_config_test" skip "staging or nginx not installed" 0
  fi
}

core_check_api() {
  if is_staging; then
    add_check "api_health" skip "staging mode: API was not started" 0
    return
  fi
  if [ "${NO_START:-0}" = "1" ]; then
    add_check "api_health" skip "API start skipped (--no-start)" 0
    return
  fi
  local out
  if out=$(curl -fsS --max-time 5 "http://127.0.0.1:${API_PORT}/health" 2>/dev/null) && printf '%s' "$out" | grep -q '"status":"ok"'; then
    add_check "api_health" pass "GET /health returned ok" 1
  else
    add_check "api_health" fail "GET /health did not return ok" 1
  fi
}

core_send_test_email() {
  local key payload tmp response
  key=$(read_env_value "$ENV_FILE" EMAILTHECODE_API_KEY)
  [ -n "$key" ] || { add_check "test_email" fail "API key is missing" 0; return; }
  if [ "${SKIP_TEST:-0}" = "1" ]; then
    add_check "test_email" skip "test email skipped (--skip-test)" 0
    return
  fi
  if is_staging; then
    add_check "test_email" skip "staging mode: no real email was sent" 0
    return
  fi
  payload=$(printf '{"from":%s,"to":%s,"subject":%s,"text":%s}' \
    "$(json_str "EmailTheCode <noreply@$MAIL_DOMAIN>")" \
    "$(json_str "$TEST_RECIPIENT")" \
    "$(json_str "EmailTheCode test from $MAIL_HOST")" \
    "$(json_str "This is a test message from your EmailTheCode installation on $MAIL_HOST.")")
  tmp=$(mktemp "${TMPDIR:-/tmp}/emailthecode-test.XXXXXX")
  printf '%s' "$payload" > "$tmp"
  if response=$(printf 'header = "Authorization: Bearer %s"\n' "$key" | \
      curl -fsS --max-time 25 --config - \
        -H 'Content-Type: application/json' \
        --data-binary "@$tmp" \
        "http://127.0.0.1:${API_PORT}/emails" 2>/dev/null); then
    if printf '%s' "$response" | grep -q '"id"'; then
      add_check "test_email" pass "test email queued for $TEST_RECIPIENT" 0
    else
      add_check "test_email" fail "API accepted the request but returned no id" 0
    fi
  else
    add_check "test_email" fail "could not queue the test email through the API" 0
  fi
  rm -f "$tmp"
}

core_check_doctor() {
  if is_staging; then
    add_check "doctor" skip "staging mode: doctor was not run" 0
    return
  fi
  if [ "${NO_START:-0}" = "1" ]; then
    add_check "doctor" skip "doctor skipped (--no-start)" 0
    return
  fi
  local cli="$APP_DIR/bin/emailthecode.js" out
  if [ ! -f "$cli" ]; then
    add_check "doctor" fail "application CLI is missing" 0
    return
  fi
  out=$(EMAILTHECODE_SMTP_HOST=127.0.0.1 EMAILTHECODE_SMTP_PORT=25 \
    "$NODE_BIN" "$cli" doctor --domain "$MAIL_DOMAIN" --selector "$DKIM_SELECTOR" 2>&1 || true)
  if printf '%s' "$out" | grep -q 'SMTP verify: OK'; then
    add_check "doctor" pass "emailthecode doctor: SMTP verify OK" 0
  else
    add_check "doctor" fail "emailthecode doctor did not verify local SMTP" 0
  fi
}

core_verify() {
  CHECKS=()
  core_check_env
  core_check_unit
  core_check_postfix
  core_check_opendkim
  core_check_nginx
  core_check_api
  core_check_doctor
  core_check_dns
  core_send_test_email
}

core_verify_counts() {
  VERIFY_CRITICAL_FAILS=0
  VERIFY_FAILS=0
  local entry name status detail critical
  for entry in "${CHECKS[@]}"; do
    IFS='|' read -r name status detail critical <<< "$entry"
    if [ "$status" = "fail" ]; then
      VERIFY_FAILS=$((VERIFY_FAILS + 1))
      if [ "$critical" = "1" ]; then VERIFY_CRITICAL_FAILS=$((VERIFY_CRITICAL_FAILS + 1)); fi
    fi
  done
}

# ---------------------------------------------------------------------------
# Reports
# ---------------------------------------------------------------------------

config_json() {
  printf '{"domain":%s,"mail_host":%s,"public_ipv4":%s,"ipv6":%s,"dkim_selector":%s,"dmarc_policy":%s,"dmarc_rua":%s,"spf":%s,"dns_provider":%s,"ptr_provider":%s,"test_host":%s,"test_recipient":%s,"api_host":%s,"api_port":%s,"allowed_from_domains":%s,"nginx":%s,"tls":%s,"brand":%s,"node_major":%s}' \
    "$(json_str "$MAIL_DOMAIN")" \
    "$(json_str "$MAIL_HOST")" \
    "$(json_str "$PUBLIC_IPV4")" \
    "$(json_str "$PUBLIC_IPV6")" \
    "$(json_str "$DKIM_SELECTOR")" \
    "$(json_str "$DMARC_POLICY")" \
    "$(json_str "$DMARC_RUA")" \
    "$(json_str "$SPF_VALUE")" \
    "$(json_str "$DNS_PROVIDER")" \
    "$(json_str "$PTR_PROVIDER")" \
    "$(json_str "$TEST_HOST")" \
    "$(json_str "$TEST_RECIPIENT")" \
    "$(json_str "$API_HOST")" \
    "$(json_str "$API_PORT")" \
    "$(json_str "$ALLOWED_FROM_DOMAINS")" \
    "$(json_bool "$ENABLE_NGINX")" \
    "$(json_bool "$ENABLE_TLS")" \
    "$(json_str "$BRAND")" \
    "$(json_str "$NODE_MAJOR")"
}

paths_json() {
  printf '{"app_dir":%s,"env_file":%s,"dns_env":%s,"systemd_unit":%s,"nginx_conf":%s,"postfix_main":%s,"opendkim_conf":%s,"dkim_key_dir":%s,"dns_page":%s,"report":%s,"log_dir":%s}' \
    "$(json_str "$APP_DIR")" \
    "$(json_str "$ENV_FILE")" \
    "$(json_str "$DNS_ENV")" \
    "$(json_str "$UNIT_FILE")" \
    "$(json_str "$NGINX_AVAIL")" \
    "$(json_str "$POSTFIX_MAIN")" \
    "$(json_str "$OPENDKIM_CONF")" \
    "$(json_str "$KEY_DIR")" \
    "$(json_str "$DNS_PAGE")" \
    "$(json_str "$REPORT_FILE")" \
    "$(json_str "$LOG_DIR")"
}

checks_json() {
  local out=() entry name status detail critical
  for entry in "${CHECKS[@]}"; do
    IFS='|' read -r name status detail critical <<< "$entry"
    out+=("$(printf '{"name":%s,"status":%s,"detail":%s,"critical":%s}' \
      "$(json_str "$name")" "$(json_str "$status")" "$(json_str "$detail")" "$(json_bool "$critical")")")
  done
  json_raw_array "${out[@]}"
}

render_report_json() {
  local status="$1" mode="$2" exit_code="${3:-0}"
  local checks warnings errors actions missing next_steps changed
  checks=$(checks_json)
  warnings=$(json_array "${WARNINGS[@]}")
  errors=$(json_array "${ERRORS[@]}")
  actions=$(json_array "${ACTIONS[@]}")
  changed=$(json_array "${CHANGED[@]}")
  next_steps=$(json_array "${NEXT_STEPS[@]}")
  missing=$(json_array "${MISSING_FIELDS[@]}")
  printf '{\n'
  printf '  "status": %s,\n' "$(json_str "$status")"
  printf '  "mode": %s,\n' "$(json_str "$mode")"
  printf '  "exit_code": %s,\n' "$exit_code"
  printf '  "version": %s,\n' "$(json_str "$ETC_VERSION")"
  printf '  "root": %s,\n' "$(json_str "$(root_path /)")"
  printf '  "staging": %s,\n' "$(json_bool "$(is_staging && printf 1 || printf 0)")"
  printf '  "config": %s,\n' "$(config_json)"
  printf '  "paths": %s,\n' "$(paths_json)"
  printf '  "preexisting": {"postfix": %s, "opendkim": %s, "nginx": %s, "install": %s},\n' \
    "$(json_bool "$PREEXISTING_POSTFIX")" \
    "$(json_bool "$PREEXISTING_OPENDKIM")" \
    "$(json_bool "$PREEXISTING_NGINX")" \
    "$(json_bool "$PREEXISTING_INSTALL")"
  printf '  "actions": %s,\n' "$actions"
  printf '  "changed": %s,\n' "$changed"
  printf '  "checks": %s,\n' "$checks"
  printf '  "warnings": %s,\n' "$warnings"
  printf '  "errors": %s,\n' "$errors"
  printf '  "missing": %s,\n' "$missing"
  printf '  "next_steps": %s\n' "$next_steps"
  printf '}\n'
}

core_write_report() {
  local status="$1" mode="$2" exit_code="${3:-0}"
  ensure_dir "$ENV_DIR" 0755
  render_report_json "$status" "$mode" "$exit_code" > "$REPORT_FILE.tmp.$$"
  mv -f "$REPORT_FILE.tmp.$$" "$REPORT_FILE"
  chmod 0640 "$REPORT_FILE" 2>/dev/null || true
  chown_if_real root emailthecode "$REPORT_FILE" 2>/dev/null || true
}

core_fail_apply() {
  local code="$1" status="error"
  [ "$code" = "3" ] && status="preflight_failed"
  core_write_report "$status" "apply" "$code" || true
  if [ "${JSON_OUTPUT:-0}" = "1" ] && [ -f "$REPORT_FILE" ]; then cat "$REPORT_FILE"; fi
  return "$code"
}

# ---------------------------------------------------------------------------
# Planning / apply / verify / uninstall
# ---------------------------------------------------------------------------

core_plan_actions() {
  ACTIONS=()
  if ! node_ok; then add_action "Install Node.js ${NODE_MAJOR}.x (NodeSource)"; fi
  if ! id -u emailthecode >/dev/null 2>&1 && ! is_staging; then add_action "Create system user emailthecode"; fi
  add_action "Install application files in $TARGET_APP_DIR"
  add_action "Write $TARGET_ENV_DIR/emailthecode.env (mode 600) and dns.env"
  if [ -s "$KEY_PRIVATE" ] && [ "${FORCE:-0}" != "1" ]; then
    add_action "Reuse the existing DKIM key for $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN"
  else
    add_action "Generate a 2048-bit DKIM key for $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN"
  fi
  add_action "Write $TARGET_OPENDKIM_CONF and KeyTable/SigningTable/trusted.hosts"
  add_action "Apply send-only Postfix settings (loopback-only, no relay, milter 12301)"
  add_action "Install and start $TARGET_UNIT"
  if [ "$ENABLE_NGINX" = "yes" ]; then
    add_action "Configure nginx reverse proxy for $API_HOST -> 127.0.0.1:$API_PORT"
    if [ "$ENABLE_TLS" = "yes" ]; then add_action "Request a TLS certificate with certbot for $API_HOST (if DNS is ready)"; fi
  fi
  add_action "Generate the DNS walkthrough at $TARGET_ENV_DIR/dnsupdate.html"
  add_action "Run service, Postfix, OpenDKIM, DKIM, and DNS verification"
}

core_preflight() {
  PREFLIGHT_OK=1
  ERRORS=()
  WARNINGS=()
  PF_CONFLICTS=()
  ODKIM_CONFLICTS=()
  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting

  if ! is_staging; then
    if ! is_root; then add_error "run as root (sudo) or use --root <dir> for staging"; fi
    if ! systemd_present; then add_error "systemd is required (this host does not expose /run/systemd/system)"; fi
    if ! command_exists apt-get; then add_error "apt-get is required"; fi
    if ! os_is_debian_family; then
      if [ "${FORCE:-0}" = "1" ]; then
        add_warning "this is not a Debian/Ubuntu host; continuing because --force was set"
      else
        add_error "unsupported OS '$(os_id)'; this installer supports Ubuntu/Debian (use --force to try anyway)"
      fi
    fi
    if ! node_ok && [ "${SKIP_APT:-0}" = "1" ]; then
      add_error "Node.js 18+ is required and --skip-apt prevents installing it"
    fi
    if port_in_use 12301 && ! { [ -f "$OPENDKIM_CONF" ] && grep -q "$ETC_MARKER" "$OPENDKIM_CONF" 2>/dev/null; }; then
      add_error "TCP port 12301 is already in use by another process"
    fi
    if port_in_use "$API_PORT" && ! { [ -f "$UNIT_FILE" ] && grep -q 'emailthecode' "$UNIT_FILE" 2>/dev/null; }; then
      add_error "TCP port $API_PORT is already in use by another process"
    fi
  else
    if [ ! -d "$ROOT_DIR" ]; then add_error "staging root does not exist: $ROOT_DIR"; fi
    if [ ! -w "$ROOT_DIR" ]; then add_error "staging root is not writable: $ROOT_DIR"; fi
  fi

  local validation
  if ! validation=$(validate_config); then
    while IFS= read -r line; do
      if [ -n "$line" ]; then add_error "$line"; fi
    done <<< "$validation"
  fi

  if [ -f "$POSTFIX_MAIN" ]; then
    pf_collect_conflicts
    local c
    for c in "${PF_CONFLICTS[@]}"; do
      if [ "${FORCE:-0}" = "1" ]; then
        add_warning "Postfix will be reconfigured: $c"
      else
        add_error "Postfix conflict: $c (use --force to take over)"
      fi
    done
  fi

  core_opendkim_conflicts
  if [ ${#ODKIM_CONFLICTS[@]} -gt 0 ]; then
    local c
    for c in "${ODKIM_CONFLICTS[@]}"; do
      if [ "${FORCE:-0}" = "1" ]; then
        add_warning "OpenDKIM will be replaced: $c"
      else
        add_error "OpenDKIM conflict: $c (use --force to take over)"
      fi
    done
  fi

  if [ -f "$NGINX_AVAIL" ] && ! grep -q "$ETC_MARKER" "$NGINX_AVAIL" 2>/dev/null && [ "$ENABLE_NGINX" = "yes" ]; then
    if [ "${FORCE:-0}" = "1" ]; then
      add_warning "nginx site will be replaced: $TARGET_NGINX_AVAIL"
    else
      add_error "nginx conflict: $TARGET_NGINX_AVAIL exists and is not managed (use --force to take over)"
    fi
  fi

  if [ ${#ERRORS[@]} -gt 0 ]; then
    PREFLIGHT_OK=0
    return 1
  fi
  return 0
}

core_missing_or_preflight() {
  # Sets MISSING_FIELDS and returns 0 when complete; caller decides exit code.
  MISSING_FIELDS=()
  local line
  normalize_config
  derive_defaults
  core_compute_values
  while IFS= read -r line; do
    if [ -n "$line" ]; then MISSING_FIELDS+=("$line"); fi
  done < <(missing_fields)
  if [ ${#MISSING_FIELDS[@]} -gt 0 ]; then
    return 1
  fi
  return 0
}

core_apply() {
  PLAN=0
  core_init_paths
  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting

  if ! core_preflight; then
    core_fail_apply 3
    return 3
  fi
  if ! core_install_node; then core_fail_apply 4; return 4; fi
  if ! core_create_user; then core_fail_apply 4; return 4; fi
  if ! core_install_app; then core_fail_apply 4; return 4; fi
  core_ensure_log_dir
  if ! core_write_env_files; then core_fail_apply 4; return 4; fi
  if ! core_generate_dkim_key; then core_fail_apply 4; return 4; fi
  if ! core_apply_postfix; then core_fail_apply 4; return 4; fi
  if ! core_apply_opendkim; then core_fail_apply 4; return 4; fi
  if ! core_install_unit; then core_fail_apply 4; return 4; fi
  if ! core_install_nginx; then core_fail_apply 4; return 4; fi
  core_generate_dns_page
  if ! core_start_services; then core_fail_apply 4; return 4; fi

  if [ "${SKIP_VERIFY:-0}" = "1" ]; then
    CHECKS=()
    add_check "verification" skip "verification skipped (--skip-verify)" 0
    VERIFY_CRITICAL_FAILS=0
    VERIFY_FAILS=0
  else
    core_verify
    core_verify_counts
  fi

  add_next "Add the DNS records from $TARGET_ENV_DIR/dnsupdate.html at $DNS_PROVIDER."
  add_next "Set the PTR for $PUBLIC_IPV4 to $MAIL_HOST at $PTR_PROVIDER."
  add_next "Keep exactly one SPF record at $MAIL_DOMAIN and do not change MX on this send-only host."
  add_next "Send a test message to $TEST_RECIPIENT and check for spf=pass, dkim=pass, dmarc=pass."
  add_next "Re-run: emailthecode agent-install --verify --json"

  local status="ok" code=0
  if [ "$VERIFY_CRITICAL_FAILS" -gt 0 ]; then
    status="error"
    code=4
  elif [ "$VERIFY_FAILS" -gt 0 ]; then
    status="ok_with_warnings"
  fi
  core_write_report "$status" "apply" "$code"
  if [ "${JSON_OUTPUT:-0}" = "1" ]; then
    cat "$REPORT_FILE"
  fi
  return "$code"
}

core_restart_services() {
  if is_staging; then
    debug "staging: would restart opendkim, postfix, emailthecode"
    return 0
  fi
  systemctl_real restart opendkim || add_warning "could not restart OpenDKIM"
  systemctl_real restart postfix || add_warning "could not restart Postfix"
  systemctl_real restart emailthecode || { add_error "could not restart EmailTheCode"; return 1; }
  if [ "$ENABLE_NGINX" = "yes" ] && command_exists nginx; then
    systemctl_real reload nginx || add_warning "could not reload nginx"
  fi
  add_action "Restarted opendkim, postfix, and emailthecode"
  return 0
}

core_apply_config_changes() {
  local -a kept_changed=("${CHANGED[@]}")
  core_init_paths
  CHANGED=("${kept_changed[@]}")
  MISSING_FIELDS=()
  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting

  if ! is_staging && ! is_root; then
    add_error "changing configuration requires root (or --root <dir> for staging)"
    core_write_report "preflight_failed" "config" 3 || true
    if [ "${JSON_OUTPUT:-0}" = "1" ] && [ -f "$REPORT_FILE" ]; then cat "$REPORT_FILE"; fi
    return 3
  fi
  if [ ! -f "$ENV_FILE" ]; then
    add_error "no installation found at $TARGET_ENV_DIR/emailthecode.env; run install.sh first"
    core_write_report "preflight_failed" "config" 3 || true
    if [ "${JSON_OUTPUT:-0}" = "1" ] && [ -f "$REPORT_FILE" ]; then cat "$REPORT_FILE"; fi
    return 3
  fi
  if [ ! -f "$APP_DIR/bin/emailthecode.js" ]; then
    add_error "application is missing at $TARGET_APP_DIR; run install.sh first"
    core_write_report "preflight_failed" "config" 3 || true
    if [ "${JSON_OUTPUT:-0}" = "1" ] && [ -f "$REPORT_FILE" ]; then cat "$REPORT_FILE"; fi
    return 3
  fi

  local validation
  if ! validation=$(validate_config); then
    while IFS= read -r line; do
      if [ -n "$line" ]; then add_error "$line"; fi
    done <<< "$validation"
    core_write_report "preflight_failed" "config" 3 || true
    if [ "${JSON_OUTPUT:-0}" = "1" ] && [ -f "$REPORT_FILE" ]; then cat "$REPORT_FILE"; fi
    return 3
  fi

  # Back up the current environment before rewriting it.
  local backup
  backup=$(backup_path "$ENV_FILE" "$BACKUP_DIR" config)
  if [ -n "$backup" ]; then add_action "Backed up emailthecode.env to $TARGET_ENV_DIR/backups"; fi
  backup=$(backup_path "$DNS_ENV" "$BACKUP_DIR" config)
  if [ -n "$backup" ]; then add_action "Backed up dns.env to $TARGET_ENV_DIR/backups"; fi

  if [ "${ROTATE_API_KEY:-0}" = "1" ]; then
    EXISTING_API_KEY=""
    add_action "Rotated the API key (value not shown)"
  fi
  if [ "${REGEN_DKIM:-0}" = "1" ]; then
    add_action "Regenerating the DKIM key for $DKIM_SELECTOR._domainkey.$MAIL_DOMAIN (update the DNS record)"
  fi

  core_ensure_log_dir
  core_write_env_files || { core_write_report "error" "config" 4 || true; return 4; }
  core_generate_dkim_key || { core_write_report "error" "config" 4 || true; return 4; }

  ETC_SKIP_SERVICE_RESTART=1
  core_apply_postfix || { core_write_report "error" "config" 4 || true; return 4; }
  core_apply_opendkim || { core_write_report "error" "config" 4 || true; return 4; }
  core_install_unit || { core_write_report "error" "config" 4 || true; return 4; }
  core_install_nginx || { core_write_report "error" "config" 4 || true; return 4; }
  core_generate_dns_page
  unset ETC_SKIP_SERVICE_RESTART

  if [ "${RESTART:-0}" = "1" ]; then
    core_restart_services || { core_write_report "error" "config" 4 || true; return 4; }
  fi

  if [ "${VERIFY:-1}" = "1" ]; then
    core_verify
    core_verify_counts
  else
    CHECKS=()
    add_check "verification" skip "verification skipped (--no-verify)" 0
    VERIFY_CRITICAL_FAILS=0
    VERIFY_FAILS=0
  fi

  local status="ok" code=0
  if [ "$VERIFY_CRITICAL_FAILS" -gt 0 ]; then
    status="error"
    code=4
  elif [ "$VERIFY_FAILS" -gt 0 ]; then
    status="ok_with_warnings"
  fi
  MISSING_FIELDS=()
  core_write_report "$status" "config" "$code"
  if [ "${JSON_OUTPUT:-0}" = "1" ]; then cat "$REPORT_FILE"; fi
  return "$code"
}

core_verify_mode() {
  core_init_paths
  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting
  MISSING_FIELDS=()
  core_verify
  core_verify_counts
  local status="ok" code=0
  if [ "$VERIFY_FAILS" -gt 0 ]; then
    status="verify_failed"
    code=4
  fi
  core_write_report "$status" "verify" "$code"
  if [ "${JSON_OUTPUT:-0}" = "1" ]; then cat "$REPORT_FILE"; fi
  return "$code"
}

core_uninstall() {
  core_init_paths
  normalize_config
  derive_defaults
  core_compute_values
  core_detect_preexisting
  local removed=()
  if ! is_staging; then
    systemctl_real stop emailthecode || true
    systemctl_real disable emailthecode || true
  fi
  if [ -f "$UNIT_FILE" ]; then rm -f "$UNIT_FILE"; removed+=("$TARGET_UNIT"); fi
  if [ -L "$NGINX_ENABLED" ] || [ -f "$NGINX_ENABLED" ]; then
    if [ -f "$NGINX_AVAIL" ] && grep -q "$ETC_MARKER" "$NGINX_AVAIL" 2>/dev/null; then
      rm -f "$NGINX_ENABLED" "$NGINX_AVAIL"
      removed+=("$TARGET_NGINX_ENABLED" "$TARGET_NGINX_AVAIL")
    fi
  fi
  if [ -d "$APP_DIR" ]; then rm -rf "$APP_DIR"; removed+=("$TARGET_APP_DIR"); fi
  if [ -d "$ENV_DIR" ]; then rm -rf "$ENV_DIR"; removed+=("$TARGET_ENV_DIR"); fi
  if ! is_staging; then
    systemctl_real daemon-reload || true
    if command_exists nginx; then systemctl_real reload nginx || true; fi
  fi

  CHECKS=()
  add_check "service_removed" pass "EmailTheCode service and application files were removed" 1
  add_check "postfix_retained" skip "Postfix configuration was left in place (shared mail service)" 0
  add_check "opendkim_retained" skip "OpenDKIM configuration and DKIM keys were left in place" 0
  add_warning "Postfix and OpenDKIM were intentionally left installed. Remove their configuration manually if this host is being retired."
  MISSING_FIELDS=()
  local fallback
  fallback=$(root_path /tmp/emailthecode-uninstall-report.json)
  ensure_dir "$(dirname "$fallback")" 0755
  render_report_json "uninstalled" "uninstall" 0 > "$fallback"
  chmod 0640 "$fallback" 2>/dev/null || true
  if [ "${JSON_OUTPUT:-0}" = "1" ]; then cat "$fallback"; fi
  return 0
}
