#!/usr/bin/env bash
# Morok panel installer (Debian 12/13, Ubuntu 22.04/24.04; amd64, arm64).
#
#   curl -fsSL https://raw.githubusercontent.com/anaconduit-dev/morok-deploy/main/install-panel.sh | sudo bash
#   sudo ./install-panel.sh [install|upgrade|status|uninstall] [options]      (see --help)
#
# Installs nginx (public 443 routed by SNI), PostgreSQL, Certbot and the panel from a GitHub release.
# Safe to run again: with an existing installation it only upgrades the panel.
set -Eeuo pipefail

MOROK_DEPLOY_REF="${MOROK_DEPLOY_REF:-main}"

# ---- fetch the rest of this repository when started through `curl | bash` --------------------
SELF="${BASH_SOURCE[0]:-}"
ROOT=''
if [[ -n $SELF && -f $SELF ]]; then ROOT="$(cd "$(dirname "$SELF")" && pwd)"; fi
if [[ -z $ROOT || ! -f $ROOT/lib/common.sh ]]; then
  [[ ${MOROK_BOOTSTRAPPED:-0} != 1 ]] || { echo "ERROR: cannot find lib/common.sh next to the installer" >&2; exit 1; }
  [[ $EUID -eq 0 ]] || { echo "ERROR: run as root (sudo)" >&2; exit 1; }
  command -v curl >/dev/null || { apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null; }
  tmp="$(mktemp -d)"
  echo "==> downloading morok-deploy (${MOROK_DEPLOY_REF})" >&2
  curl -fsSL "https://codeload.github.com/anaconduit-dev/morok-deploy/tar.gz/${MOROK_DEPLOY_REF}" | tar -xz -C "$tmp" --strip-components=1
  MOROK_BOOTSTRAPPED=1 exec bash "$tmp/install-panel.sh" "$@"
fi
# shellcheck source=lib/common.sh
source "$ROOT/lib/common.sh"

# ---- constants ---------------------------------------------------------------------------------
MIN_PANEL_VERSION="0.1.0-rc.2" # first release with ADMIN_PATH support
PANEL_USER=morok-panel
DB_NAME=morok_panel
DB_USER=morok_panel
OPT=/opt/morok-panel
CONF_DIR=/etc/morok-panel
ENV_FILE=$CONF_DIR/panel.env
STATE_FILE=$CONF_DIR/install.state
DECOY_DIR=/var/www/morok-decoy
ACME_DIR=/var/www/morok-acme
LIB_DIR=/usr/local/lib/morok
BACKUP_DIR=/var/backups/morok-panel
HTTP_PORT=8080
GRPC_PORT=7444
NGX_HTTP=/etc/nginx/conf.d/morok-http.conf
NGX_PANEL=/etc/nginx/conf.d/morok-panel.conf
NGX_STREAM=/etc/nginx/modules-enabled/99-morok-stream.conf
LOG=/var/log/morok-install.log

usage() {
  cat <<'EOF'
Usage: install-panel.sh [install|upgrade|status|uninstall] [options]

  --admin-domain D       domain of the admin UI (gets a Let's Encrypt certificate)
  --grpc-domain D        domain the nodes connect to (gRPC, mTLS with the panel's own CA)
  --email E              e-mail for Let's Encrypt
  --admin-user U         first administrator (default: admin)
  --admin-password P     (or MOROK_ADMIN_PASSWORD) at least 12 characters
  --db-password P        (or MOROK_DB_PASSWORD) password of the PostgreSQL role; generated when empty
  --database-url URL     use an existing PostgreSQL instead of installing one (no backup timer)
  --version TAG          release to install, e.g. v0.1.0 or "latest" (asked interactively otherwise)
  --decoy N              decoy site template 1-3 (default: random)
  --staging              use the Let's Encrypt staging CA (test certificates)
  --skip-dns-check       do not check that the domains point to this server
  --skip-firewall        do not touch ufw
  --yes                  never ask; fail when a required value is missing
  --purge                with `uninstall`: also delete the database, secrets, backups and certificates
  -h, --help

Environment: MOROK_DEPLOY_REF (branch/tag of morok-deploy to use), MOROK_REPO (release source),
GITHUB_TOKEN (raises the GitHub API rate limit), MOROK_FORCE_OS=1.
EOF
}

# ---- options -----------------------------------------------------------------------------------
CMD=install
ADMIN_DOMAIN='' GRPC_DOMAIN='' LE_EMAIL='' ADMIN_USER='' VERSION='' DECOY=''
ADMIN_PASSWORD="${MOROK_ADMIN_PASSWORD:-}" DB_PASSWORD="${MOROK_DB_PASSWORD:-}" DATABASE_URL=''
STAGING=0 SKIP_DNS_CHECK=0 SKIP_FIREWALL=0 PURGE=0 RESUME_JWT='' RESUME_KEY='' 
while (($#)); do
  case $1 in
    install | upgrade | status | uninstall) CMD=$1 ;;
    --admin-domain | --grpc-domain | --email | --admin-user | --admin-password | --db-password | --database-url | --version | --decoy)
      (($# >= 2)) || die "$1 needs a value"
      case $1 in
        --admin-domain) ADMIN_DOMAIN=${2,,} ;;
        --grpc-domain) GRPC_DOMAIN=${2,,} ;;
        --email) LE_EMAIL=$2 ;;
        --admin-user) ADMIN_USER=$2 ;;
        --admin-password) ADMIN_PASSWORD=$2 ;;
        --db-password) DB_PASSWORD=$2 ;;
        --database-url) DATABASE_URL=$2 ;;
        --version) VERSION=$2 ;;
        --decoy) DECOY=$2 ;;
      esac
      shift
      ;;
    --staging) STAGING=1 ;;
    --skip-dns-check) SKIP_DNS_CHECK=1 ;;
    --skip-firewall) SKIP_FIREWALL=1 ;;
    --yes | -y) ASSUME_YES=1 ;;
    --purge) PURGE=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
  shift
done

require_root
umask 022
mkdir -p "$(dirname "$LOG")"
exec 3>&1                      # original stdout: the final summary goes there, never into the log
exec > >(tee -a "$LOG") 2>&1
trap 'rc=$?; printf "%sERROR:%s step failed (exit %s) at line %s: %s\n" "$C_RED" "$C_OFF" "$rc" "$LINENO" "$BASH_COMMAND" >&2' ERR

# =================================================================================================
# status / uninstall
# =================================================================================================
cmd_status() {
  [[ -f $ENV_FILE ]] || die "the panel is not installed (no $ENV_FILE)"
  local path domain cert
  path=$(env_get ADMIN_PATH "$ENV_FILE")
  domain=$(env_get SUB_BASE_URL "$ENV_FILE"); domain=${domain#https://}
  printf 'version:        %s\n' "$(basename "$(readlink -f $OPT/current)" 2>/dev/null || echo '?')"
  local u
  for u in morok-panel nginx postgresql certbot.timer morok-panel-backup.timer; do
    printf '%-26s %s\n' "$u:" "$(systemctl is-active "$u" 2>/dev/null || true)"
  done
  cert=/etc/letsencrypt/live/$domain/fullchain.pem
  if [[ -f $cert ]]; then
    printf 'certificate:    %s\n' "$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null || echo 'unreadable')"
  fi
  printf 'health:         %s\n' "$(curl -fsS --max-time 3 "http://127.0.0.1:$HTTP_PORT/$path/healthz" 2>&1 || echo FAILED)"
  printf 'last backup:    %s\n' "$(ls -1t $BACKUP_DIR/*.dump 2>/dev/null | head -n1 || true)"
  printf 'admin UI:       https://%s/%s/\n' "$domain" "$path"
}

cmd_uninstall() {
  [[ -f $ENV_FILE ]] || warn "no $ENV_FILE: removing whatever is left"
  local domain
  domain=$(env_get SUB_BASE_URL "$ENV_FILE" 2>/dev/null); domain=${domain#https://}
  if ((PURGE)); then
    confirm "Delete the panel DATABASE, secrets, backups and certificates too? This cannot be undone." n || die "aborted"
  else
    confirm "Stop and remove the panel program, services and nginx configuration (data is kept)?" n || die "aborted"
  fi
  systemctl disable --now morok-panel morok-panel-backup.timer 2>/dev/null || true
  rm -f /etc/systemd/system/morok-panel.service /etc/systemd/system/morok-panel-backup.service \
    /etc/systemd/system/morok-panel-backup.timer /etc/letsencrypt/renewal-hooks/deploy/morok-reload-nginx.sh \
    "$NGX_HTTP" "$NGX_PANEL" "$NGX_STREAM"
  rm -rf "$OPT" "$LIB_DIR"
  systemctl daemon-reload
  nginx -t 2>/dev/null && systemctl reload nginx 2>/dev/null || true
  if ((PURGE)); then
    if command -v psql >/dev/null && systemctl is-active -q postgresql; then
      runuser -u postgres -- psql -X -q -c "DROP DATABASE IF EXISTS $DB_NAME" -c "DROP ROLE IF EXISTS $DB_USER" || true
    fi
    [[ -n $domain ]] && certbot delete --non-interactive --cert-name "$domain" 2>/dev/null || true
    rm -rf "$CONF_DIR" "$BACKUP_DIR" "$DECOY_DIR" "$ACME_DIR"
    userdel "$PANEL_USER" 2>/dev/null || true
  fi
  info "removed. nginx, PostgreSQL, certbot and ufw rules were left in place."
}

case $CMD in
  status) cmd_status; exit 0 ;;
  uninstall) cmd_uninstall; exit 0 ;;
esac

# =================================================================================================
# install / upgrade
# =================================================================================================
UPGRADE=0 RESUME=0
if [[ -f $ENV_FILE ]]; then
  if [[ -f $STATE_FILE ]] && grep -q '^INSTALL_COMPLETE=1' "$STATE_FILE"; then
    UPGRADE=1
    info "an installation exists ($ENV_FILE): only the panel will be upgraded; configuration and secrets are kept"
  else
    RESUME=1
    info "a previous installation did not finish: starting again, its secrets are reused"
  fi
fi
((UPGRADE)) || [[ $CMD != upgrade ]] || die "nothing to upgrade: no finished installation found (run install)"

preflight() {
  step "Checking the system"
  detect_os
  detect_arch
  [[ -d /run/systemd/system ]] || die "systemd is not running on this machine"
  apt_install_missing curl ca-certificates openssl jq
  info "$OS_ID $OS_VERSION, $ARCH"
}

load_existing() {
  ADMIN_PATH=$(env_get ADMIN_PATH "$ENV_FILE")
  GRPC_DOMAIN=$(env_get PUBLIC_GRPC_HOST "$ENV_FILE")
  ADMIN_DOMAIN=$(env_get SUB_BASE_URL "$ENV_FILE"); ADMIN_DOMAIN=${ADMIN_DOMAIN#https://}
  [[ -n $ADMIN_PATH && -n $GRPC_DOMAIN && -n $ADMIN_DOMAIN ]] || die "$ENV_FILE is incomplete (ADMIN_PATH / PUBLIC_GRPC_HOST / SUB_BASE_URL)"
  DECOY=$(env_get DECOY "$STATE_FILE")
  [[ $(env_get DATABASE_URL "$ENV_FILE") == *"@127.0.0.1:"* ]] && LOCAL_DB=1 || LOCAL_DB=0
}

collect_inputs() {
  step "Configuration"
  LOCAL_DB=1
  [[ -n $DATABASE_URL ]] && LOCAL_DB=0
  ask ADMIN_DOMAIN "Domain of the admin panel (A record -> this server)" '' valid_domain "enter a lower-case domain such as panel.example.com"
  ask GRPC_DOMAIN "Domain for the node connections (gRPC; A record -> this server, must differ)" '' valid_domain "enter a lower-case domain such as grpc.example.com"
  [[ $ADMIN_DOMAIN != "$GRPC_DOMAIN" ]] || die "the admin domain and the gRPC domain must be different"
  ask LE_EMAIL "E-mail for Let's Encrypt (expiry notices)" '' valid_email "enter a valid e-mail address"
  ask ADMIN_USER "Administrator login" admin
  [[ $ADMIN_USER =~ ^[A-Za-z0-9._-]{1,64}$ ]] || die "the administrator login may contain only letters, digits and . _ -"
  ask_secret ADMIN_PASSWORD "Administrator password" 12
  if ((LOCAL_DB)); then ask_secret DB_PASSWORD "Password for the PostgreSQL user $DB_USER" 12 1; fi
  if [[ -n $DECOY ]]; then [[ $DECOY =~ ^[1-3]$ ]] || die "--decoy must be 1, 2 or 3"; else DECOY=$(((RANDOM % 3) + 1)); fi
  if ((RESUME)); then
    # Keep what the panel may already have used (the database holds data encrypted with this key).
    RESUME_JWT=$(env_get JWT_SECRET "$ENV_FILE")
    RESUME_KEY=$(env_get APP_MASTER_KEY "$ENV_FILE")
    ADMIN_PATH=$(env_get ADMIN_PATH "$ENV_FILE")
    [[ $ADMIN_PATH =~ ^[A-Za-z0-9_-]{8,64}$ ]] || ADMIN_PATH=$(random_path)
  else
    ADMIN_PATH=$(random_path)
  fi
}

dns_check() {
  ((SKIP_DNS_CHECK)) && return 0
  step "Checking DNS"
  local ip d ips bad=0
  ip=$(public_ipv4) || { warn "cannot determine this server's public IPv4 address; skipping the DNS check"; return 0; }
  for d in "$ADMIN_DOMAIN" "$GRPC_DOMAIN"; do
    ips=$(resolve_v4 "$d")
    if [[ -z $ips ]]; then
      warn "$d has no A record"; bad=1
    elif ! grep -qx "$ip" <<<"$ips"; then
      warn "$d points to $(tr '\n' ' ' <<<"$ips")but this server is $ip"; bad=1
    else
      info "$d -> $ip"
    fi
    if [[ -n $(resolve_v6 "$d") ]] && ! ipv6_enabled; then
      warn "$d has an AAAA record but IPv6 is not usable here; Let's Encrypt may try IPv6 first and fail"
    fi
  done
  if ((bad)); then
    ((ASSUME_YES)) && die "the DNS records do not point to this server (use --skip-dns-check to ignore)"
    confirm "DNS does not point to this server (yet). Continue anyway?" n || die "fix the DNS records and run the installer again"
  fi
}

install_packages() {
  step "Installing system packages"
  # Another web server on 80/443 would block nginx and certificate issuance.
  if ! dpkg-query -W -f='${Status}' nginx 2>/dev/null | grep -q '^install ok installed$'; then
    local p who
    for p in 80 443; do
      local raw rc=0
      raw=$(port_listeners "$p") || rc=$?
      ((rc == 0)) || die "failed to inspect listeners on port $p (exit $rc)"
      who=$(printf '%s' "$raw" | tr '\n' ' ')
      [[ -z $who ]] || die "port $p is already used by: $who. Stop it (or use another server) and run again"
    done
  fi
  local -a pkgs=(nginx libnginx-mod-stream certbot)
  ((SKIP_FIREWALL)) || pkgs+=(ufw)
  ((LOCAL_DB)) && pkgs+=(postgresql)
  apt_install_missing "${pkgs[@]}"
  [[ -f /etc/nginx/modules-enabled/50-mod-stream.conf ]] || die "the nginx stream module is missing (package libnginx-mod-stream)"
  grep -q 'modules-enabled' /etc/nginx/nginx.conf || die "/etc/nginx/nginx.conf does not include modules-enabled/*.conf"
  systemctl enable --now nginx >/dev/null 2>&1 || true
  if ((LOCAL_DB)); then
    systemctl enable --now postgresql >/dev/null
    local i
    for i in {1..30}; do runuser -u postgres -- pg_isready -q && break; sleep 1; done
    runuser -u postgres -- pg_isready -q || die "PostgreSQL does not accept connections"
  fi
}

setup_firewall() {
  ((SKIP_FIREWALL)) && { warn "firewall left untouched (--skip-firewall)"; return 0; }
  step "Firewall (ufw)"
  local -a ports
  mapfile -t ports < <({
    sshd -T 2>/dev/null | awk '$1 == "port" {print "port " $2}'
    ss -H -ltnp 2>/dev/null | awk '/"sshd"/ {n = split($4, a, ":"); print "port " a[n]}'
  } | parse_ssh_ports)
  if ! ufw status 2>/dev/null | grep -q '^Status: active'; then
    confirm "Enable the firewall now (open: SSH ${ports[*]}, 80, 443; everything else incoming is blocked)?" y \
      || { warn "firewall left untouched"; return 0; }
  fi
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  local p
  for p in "${ports[@]}"; do ufw allow "$p/tcp" >/dev/null; done
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw --force enable >/dev/null
  info "open ports: ${ports[*]} (ssh), 80, 443"
}

ensure_user_and_dirs() {
  step "System user and directories"
  getent group "$PANEL_USER" >/dev/null || groupadd --system "$PANEL_USER"
  id -u "$PANEL_USER" >/dev/null 2>&1 || useradd --system --gid "$PANEL_USER" --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$PANEL_USER"
  install -d -m 0755 "$OPT" "$OPT/releases" "$LIB_DIR" "$ACME_DIR" "$DECOY_DIR"
  install -d -m 0750 -o root -g "$PANEL_USER" "$CONF_DIR"
}

# ---- release download ----------------------------------------------------------------------------
choose_version() {
  step "Panel version"
  local -a auth=()
  [[ -n ${GITHUB_TOKEN:-} ]] && auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
  if [[ -n $VERSION && $VERSION != latest ]]; then
    TAG=v${VERSION#v}
    [[ $TAG =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]] || die "bad version: $VERSION"
    semver_ge "$TAG" "$MIN_PANEL_VERSION" || die "$TAG is older than $MIN_PANEL_VERSION, which first supports this installer"
    info "using $TAG"
    return 0
  fi
  local json tsv
  json=$(curl -fsSL --retry 3 --max-time 30 -H 'Accept: application/vnd.github+json' "${auth[@]}" \
    "https://api.github.com/repos/$MOROK_REPO/releases?per_page=50") \
    || die "cannot list the releases of $MOROK_REPO (GitHub API rate limit? set GITHUB_TOKEN, or pass --version)"
  tsv=$(releases_json_to_tsv morok-panel "$ARCH" <<<"$json" | filter_min_version "$MIN_PANEL_VERSION")
  tsv=$(sed -n '1,15p' <<<"$tsv") # (not `head`: it would kill the pipeline above with SIGPIPE)
  [[ -n $tsv ]] || die "no release >= $MIN_PANEL_VERSION with a $ARCH panel archive found in $MOROK_REPO"

  local -a tags=() kinds=() dates=()
  local default=1 i=0 t k d
  while IFS=$'\t' read -r t k d; do
    tags+=("$t") kinds+=("$k") dates+=("$d")
  done <<<"$tsv"
  for i in "${!tags[@]}"; do
    if [[ ${kinds[i]} == false ]]; then default=$((i + 1)); break; fi
  done
  if [[ $ASSUME_YES == 1 ]] || ! have_tty; then
    TAG=${tags[default - 1]}
    info "using $TAG (latest)"
    return 0
  fi
  {
    printf 'Available releases:\n'
    for i in "${!tags[@]}"; do
      printf '  %2d) %-16s %-12s %s%s\n' $((i + 1)) "${tags[i]}" "$([[ ${kinds[i]} == true ]] && echo pre-release || echo stable)" "${dates[i]}" \
        "$([[ $((i + 1)) == "$default" ]] && echo '   <- latest')"
    done
  } >"$MOROK_TTY"
  local choice
  while :; do
    printf 'Choose a release [%s]: ' "$default" >"$MOROK_TTY"
    IFS= read -r choice <"$MOROK_TTY" || die "no input"
    choice=${choice:-$default}
    if [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#tags[@]})); then TAG=${tags[choice - 1]}; break; fi
    printf '  enter a number from the list\n' >"$MOROK_TTY"
  done
  info "using $TAG"
}

download_release() {
  step "Downloading $TAG"
  local name="morok-panel_${TAG}_linux_${ARCH}" base="https://github.com/$MOROK_REPO/releases/download/$TAG" work line
  work=$(mktemp -d)
  curl -fL --retry 3 --max-time 300 -o "$work/$name.tar.gz" "$base/$name.tar.gz" || die "download failed: $base/$name.tar.gz"
  curl -fsSL --retry 3 --max-time 60 -o "$work/SHA256SUMS" "$base/SHA256SUMS" || die "download failed: $base/SHA256SUMS"
  line=$(grep -E "[ *]${name//./\\.}\.tar\.gz\$" "$work/SHA256SUMS") || die "$name.tar.gz is not listed in SHA256SUMS"
  (cd "$work" && printf '%s\n' "$line" | sha256sum -c - >/dev/null) || die "CHECKSUM MISMATCH for $name.tar.gz: refusing to install it"
  info "checksum OK"
  tar -xzf "$work/$name.tar.gz" -C "$work"
  [[ -f $work/$name/morok-panel ]] || die "the archive does not contain $name/morok-panel"
  install -d -m 0755 "$OPT/releases/$TAG"
  install -m 0755 "$work/$name/morok-panel" "$OPT/releases/$TAG/morok-panel"
  NEW_BIN=$OPT/releases/$TAG/morok-panel
  rm -rf "$work"
}

activate_release() { # atomic switch of the `current` symlink
  ln -sfn "$OPT/releases/$1" "$OPT/current.tmp"
  mv -T "$OPT/current.tmp" "$OPT/current"
}

prune_releases() { # keep the 3 newest releases (and the active one)
  local keep active
  active=$(basename "$(readlink -f "$OPT/current")")
  keep=$(ls -1t "$OPT/releases" | sed -n '1,3p')
  local d
  for d in "$OPT"/releases/*; do
    d=$(basename "$d")
    [[ $d == "$active" ]] || grep -qx "$d" <<<"$keep" || rm -rf "${OPT:?}/releases/$d"
  done
}

# ---- database and configuration ---------------------------------------------------------------
sql() { runuser -u postgres -- psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }

setup_database() {
  ((LOCAL_DB)) || { info "using the external database from --database-url"; return 0; }
  step "PostgreSQL role and database"
  local pw=${DB_PASSWORD//\'/\'\'}
  if [[ $(sql -c "SELECT 1 FROM pg_roles WHERE rolname = '$DB_USER'") == 1 ]]; then
    printf "ALTER ROLE %s WITH LOGIN PASSWORD '%s';\n" "$DB_USER" "$pw" | sql
    info "role $DB_USER exists: password updated"
  else
    printf "CREATE ROLE %s LOGIN PASSWORD '%s';\n" "$DB_USER" "$pw" | sql
    info "role $DB_USER created"
  fi
  if [[ $(sql -c "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'") != 1 ]]; then
    sql -c "CREATE DATABASE $DB_NAME OWNER $DB_USER"
    info "database $DB_NAME created"
  else
    info "database $DB_NAME exists"
  fi
  PGPASSWORD=$DB_PASSWORD psql -X -q -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -c 'SELECT 1' >/dev/null \
    || die "cannot log in to PostgreSQL as $DB_USER over TCP (pg_hba.conf?)"
  DATABASE_URL="postgres://$DB_USER:$(urlencode "$DB_PASSWORD")@127.0.0.1:5432/$DB_NAME"
}

write_env() {
  step "Writing $ENV_FILE"
  local jwt key hash tmp
  jwt=${RESUME_JWT:-$("$NEW_BIN" generate-secret)}
  key=${RESUME_KEY:-$("$NEW_BIN" generate-secret)}
  hash=$(printf '%s\n' "$ADMIN_PASSWORD" | "$NEW_BIN" hash-password)
  tmp=$(mktemp)
  render_template "$ROOT/env/panel.env.tpl" \
    DATABASE_URL "$DATABASE_URL" GRPC_PORT "$GRPC_PORT" GRPC_DOMAIN "$GRPC_DOMAIN" \
    JWT_SECRET "$jwt" APP_MASTER_KEY "$key" ADMIN_USER "$ADMIN_USER" ADMIN_PASSWORD_HASH "$hash" \
    ADMIN_PATH "$ADMIN_PATH" ADMIN_DOMAIN "$ADMIN_DOMAIN" >"$tmp"
  install -m 0640 -o root -g "$PANEL_USER" "$tmp" "$ENV_FILE"
  rm -f "$tmp"
  printf 'DECOY=%s\nINSTALLED_AT=%s\n' "$DECOY" "$(date -u +%FT%TZ)" >"$STATE_FILE"
  chmod 0600 "$STATE_FILE"
  APP_MASTER_KEY_SHOWN=$key
}

# ---- decoy site, nginx, certificates ----------------------------------------------------------
install_decoy() {
  step "Decoy site (template $DECOY)"
  local f
  for f in index.html 404.html robots.txt; do
    render_template "$ROOT/decoy/$DECOY/$f" DOMAIN "$ADMIN_DOMAIN" YEAR "$(date +%Y)" >"$DECOY_DIR/$f"
    chmod 0644 "$DECOY_DIR/$f"
  done
}

NGX_BACKUP=''
nginx_vars() {
  NGX_IPV6=''
  ipv6_enabled || NGX_IPV6='# '
  if [[ $(nginx_http2_mode "$(nginx -v 2>&1)") == directive ]]; then
    NGX_H2_PARAM='' NGX_H2_DIRECTIVE='http2 on;'
  else
    NGX_H2_PARAM=' http2' NGX_H2_DIRECTIVE=''
  fi
}

nginx_backup() {
  NGX_BACKUP=$(mktemp -d)
  local f
  for f in "$NGX_HTTP" "$NGX_PANEL" "$NGX_STREAM"; do [[ -f $f ]] && cp -a "$f" "$NGX_BACKUP/"; done
  return 0
}

nginx_restore_and_die() {
  warn "nginx rejected the new configuration; restoring the previous files"
  local f
  for f in "$NGX_HTTP" "$NGX_PANEL" "$NGX_STREAM"; do
    if [[ -f $NGX_BACKUP/$(basename "$f") ]]; then cp -a "$NGX_BACKUP/$(basename "$f")" "$f"; else rm -f "$f"; fi
  done
  nginx -t >/dev/null 2>&1 || true
  die "nginx -t failed (details above)"
}

nginx_reload() {
  nginx -t || nginx_restore_and_die
  systemctl reload nginx 2>/dev/null || systemctl restart nginx
}

render_to() { # render_to <template> <dest> KEY VALUE...
  local tpl=$1 dest=$2 tmp
  shift 2
  tmp=$(mktemp)
  render_template "$tpl" "$@" >"$tmp"
  install -m 0644 "$tmp" "$dest"
  rm -f "$tmp"
}

nginx_http_only() {
  step "nginx on port 80 (certificate challenge + redirect)"
  nginx_vars
  nginx_backup
  rm -f /etc/nginx/sites-enabled/default
  # No stream/vhost files yet when no certificate exists: they reference it.
  if [[ ! -s /etc/letsencrypt/live/$ADMIN_DOMAIN/fullchain.pem ]]; then rm -f "$NGX_PANEL" "$NGX_STREAM"; fi
  render_to "$ROOT/nginx/common/http-80.conf.tpl" "$NGX_HTTP" DOMAINS "$ADMIN_DOMAIN" IPV6 "$NGX_IPV6"
  nginx_reload
}

obtain_certificate() {
  step "TLS certificate for $ADMIN_DOMAIN"
  if [[ -s /etc/letsencrypt/live/$ADMIN_DOMAIN/fullchain.pem ]]; then
    info "a certificate already exists; certbot renews it automatically"
  else
    ask LE_EMAIL "E-mail for Let's Encrypt" '' valid_email "enter a valid e-mail address"
    local -a extra=()
    ((STAGING)) && { extra+=(--staging); warn "using the Let's Encrypt STAGING CA: the certificate will not be trusted by browsers"; }
    certbot certonly --webroot -w "$ACME_DIR" -d "$ADMIN_DOMAIN" --email "$LE_EMAIL" \
      --agree-tos --no-eff-email --non-interactive --keep-until-expiring "${extra[@]}" \
      || die "certbot failed. Check that $ADMIN_DOMAIN resolves to this server, that port 80 is reachable from the internet (provider firewall!) and that no CDN proxy is in front of it. Let's Encrypt allows 5 failed attempts per hour."
  fi
  install -d -m 0755 /etc/letsencrypt/renewal-hooks/deploy
  install -m 0755 "$ROOT/scripts/certbot-deploy-hook.sh" /etc/letsencrypt/renewal-hooks/deploy/morok-reload-nginx.sh
  systemctl enable --now certbot.timer >/dev/null 2>&1 || warn "certbot.timer not found: make sure 'certbot renew' runs regularly"
}

nginx_full() {
  step "nginx: admin vhost and SNI routing on 443"
  nginx_vars
  nginx_backup
  render_to "$ROOT/nginx/panel/admin-vhost.conf.tpl" "$NGX_PANEL" \
    ADMIN_DOMAIN "$ADMIN_DOMAIN" HTTP2_PARAM "$NGX_H2_PARAM" HTTP2_DIRECTIVE "$NGX_H2_DIRECTIVE"
  render_to "$ROOT/nginx/panel/stream.conf.tpl" "$NGX_STREAM" \
    ADMIN_DOMAIN "$ADMIN_DOMAIN" GRPC_DOMAIN "$GRPC_DOMAIN" GRPC_PORT "$GRPC_PORT" IPV6 "$NGX_IPV6"
  nginx_reload
}

# ---- services ----------------------------------------------------------------------------------
install_units() {
  step "systemd units and backup job"
  install -m 0644 "$ROOT/systemd/morok-panel.service" /etc/systemd/system/morok-panel.service
  if ((LOCAL_DB)); then
    install -d -m 0700 -o postgres -g postgres "$BACKUP_DIR"
    install -m 0755 "$ROOT/scripts/morok-panel-backup.sh" "$LIB_DIR/morok-panel-backup.sh"
    install -m 0644 "$ROOT/systemd/morok-panel-backup.service" /etc/systemd/system/morok-panel-backup.service
    install -m 0644 "$ROOT/systemd/morok-panel-backup.timer" /etc/systemd/system/morok-panel-backup.timer
  fi
  systemctl daemon-reload
  if ((LOCAL_DB)); then systemctl enable --now morok-panel-backup.timer >/dev/null; fi
}

health_url() { printf 'http://127.0.0.1:%s/%s/healthz' "$HTTP_PORT" "$ADMIN_PATH"; }

start_panel() {
  step "Starting the panel"
  systemctl enable morok-panel >/dev/null 2>&1
  systemctl restart morok-panel
  if ! wait_for_url "$(health_url)" 45; then
    journalctl -u morok-panel -n 40 --no-pager >&2 || true
    return 1
  fi
  info "the panel is up"
}

upgrade_panel() {
  local prev prev_tag
  prev=$(readlink -f "$OPT/current" 2>/dev/null || true)
  prev_tag=$(basename "${prev:-none}")
  if [[ $prev_tag == "$TAG" ]]; then info "already running $TAG"; fi
  if ((LOCAL_DB)) && [[ -x $LIB_DIR/morok-panel-backup.sh ]]; then
    info "backing up the database before the upgrade"
    systemctl start morok-panel-backup.service || warn "the pre-upgrade backup failed"
  fi
  activate_release "$TAG"
  if ! start_panel; then
    warn "the new version does not start"
    if [[ -n $prev && -d $prev ]]; then
      warn "rolling back to $prev_tag"
      activate_release "$prev_tag"
      start_panel || true
    fi
    die "upgrade to $TAG failed; the database backup is in $BACKUP_DIR"
  fi
  prune_releases
}

# ---- verification and summary -----------------------------------------------------------------
final_checks() {
  step "Checking the result"
  local code body subj
  chk() { if [[ $2 == ok ]]; then info "ok: $1"; else warn "FAILED: $1"; fi; }
  code=$(curl -sk --max-time 10 --resolve "$ADMIN_DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$ADMIN_DOMAIN/$ADMIN_PATH/healthz" || true)
  chk "https://$ADMIN_DOMAIN/<secret>/healthz -> $code" "$([[ $code == 200 ]] && echo ok || echo no)"
  body=$(curl -sk --max-time 10 --resolve "$ADMIN_DOMAIN:443:127.0.0.1" "https://$ADMIN_DOMAIN/" || true)
  chk "the site root shows the decoy page" "$([[ $body == *"$ADMIN_DOMAIN"* && $body != *"Morok"* && $body != *"Xray"* ]] && echo ok || echo no)"
  code=$(curl -sk --max-time 10 --resolve "$ADMIN_DOMAIN:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://$ADMIN_DOMAIN/login" || true)
  chk "a guessed path (/login) -> $code (expected 404 from the decoy)" "$([[ $code == 404 ]] && echo ok || echo no)"
  subj=$(echo | openssl s_client -connect 127.0.0.1:443 -servername "$GRPC_DOMAIN" 2>/dev/null | openssl x509 -noout -ext subjectAltName 2>/dev/null || true)
  chk "gRPC domain reaches the panel's own certificate" "$([[ $subj == *"$GRPC_DOMAIN"* ]] && echo ok || echo no)"
  unset -f chk
}

print_summary() {
  sleep 1 # let the logging tee drain, so the summary is the last thing on the screen
  {
    printf '\n%s================ Morok panel installed ================%s\n' "$C_BLD" "$C_OFF"
    printf 'Version:            %s\n' "$TAG"
    printf 'Admin UI:           https://%s/%s/\n' "$ADMIN_DOMAIN" "$ADMIN_PATH"
    printf '                    (keep the path secret: every other URL shows the decoy site)\n'
    if ((!UPGRADE)) && [[ -n ${ADMIN_PASSWORD:-} ]]; then
      printf 'Administrator:      %s\n' "$ADMIN_USER"
      printf 'Password:           %s\n' "$ADMIN_PASSWORD"
    else
      printf 'Administrator:      unchanged (set during the first installation)\n'
    fi
    printf 'Node connections:   %s:443 (gRPC, routed by SNI)\n' "$GRPC_DOMAIN"
    printf 'Subscription links: https://%s/<path>/<token>  (the path is changeable under Settings)\n' "$ADMIN_DOMAIN"
    if ((!UPGRADE && LOCAL_DB)) && [[ -n ${DB_PASSWORD:-} ]]; then
      printf '\nDatabase:           %s on 127.0.0.1:5432, user %s\n' "$DB_NAME" "$DB_USER"
      printf 'Database password:  %s\n' "$DB_PASSWORD"
    fi
    if [[ -n ${APP_MASTER_KEY_SHOWN:-} ]]; then
      printf '\nAPP_MASTER_KEY:     %s\n' "$APP_MASTER_KEY_SHOWN"
      printf '  Store a copy somewhere safe. Without it the database (CA, node keys) cannot be decrypted,\n'
      printf '  and it is NOT included in the database backups.\n'
    fi
    printf '\nConfiguration:      %s (secrets, mode 0640)\n' "$ENV_FILE"
    ((LOCAL_DB)) && printf 'Backups:            %s (daily, newest 7 kept)\n' "$BACKUP_DIR"
    printf 'Logs:               journalctl -u morok-panel -f    install log: %s\n' "$LOG"
    printf 'Status / upgrade:   sudo bash install-panel.sh status | install-panel.sh --version <tag>\n'
    printf '\nNext: open the admin UI, add a node (the page shows its install command), see the node installer.\n'
    ((STAGING)) && printf '%sNOTE: staging certificate: browsers will warn until you re-run without --staging.%s\n' "$C_YEL" "$C_OFF"
    printf '=========================================================\n'
  } >&3
}

# =================================================================================================
main() {
  preflight
  if ((UPGRADE)); then
    load_existing
    install_packages
    choose_version
    download_release
    nginx_http_only
    obtain_certificate
    nginx_full
    install_units
    upgrade_panel
    final_checks
  else
    collect_inputs
    dns_check
    install_packages
    setup_firewall
    ensure_user_and_dirs
    choose_version
    download_release
    setup_database
    write_env
    install_decoy
    nginx_http_only
    obtain_certificate
    install_units
    activate_release "$TAG"
    start_panel || die "the panel did not become healthy; see the log above (journalctl -u morok-panel)"
    nginx_full
    final_checks
    printf 'INSTALL_COMPLETE=1\n' >>"$STATE_FILE"
  fi
  print_summary
}
main
