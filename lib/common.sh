#!/usr/bin/env bash
# Shared helpers for install-panel.sh and install-node.sh. Sourced, never executed directly.
# shellcheck shell=bash

# bash 5.2 gives '&' a special meaning in ${var//pattern/replacement}; template values (passwords...)
# must be inserted literally.
shopt -u patsub_replacement 2>/dev/null || true

MOROK_REPO="${MOROK_REPO:-anaconduit-dev/morok}"
MOROK_DEPLOY_REPO="${MOROK_DEPLOY_REPO:-anaconduit-dev/morok-deploy}"

# ---------------------------------------------------------------------------------------------
# output

if [[ -t 2 ]]; then
  C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_BLD=$'\e[1m' C_OFF=$'\e[0m'
else
  C_RED='' C_GRN='' C_YEL='' C_BLD='' C_OFF=''
fi
info() { printf '%s==>%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
step() { printf '\n%s%s%s\n' "$C_BLD" "$*" "$C_OFF" >&2; }
warn() { printf '%sWARNING:%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die() {
  printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2
  exit 1
}

# ---------------------------------------------------------------------------------------------
# pure helpers (unit-tested in tests/test-lib.sh)

# render_template <file> KEY VALUE [KEY VALUE...]
# Replaces @KEY@ with VALUE and prints the result. Single pass, so a value that itself looks like a
# placeholder is inserted as is. Dies when the template uses a placeholder that was not given.
render_template() {
  local file=$1
  shift
  local rest out='' key pre
  local -A vals=()
  rest=$(<"$file") || die "cannot read template $file"
  while (($#)); do
    [[ $# -ge 2 ]] || die "render_template: odd number of arguments"
    vals[$1]=$2
    shift 2
  done
  while [[ $rest =~ @([A-Z][A-Z0-9_]*)@ ]]; do
    key=${BASH_REMATCH[1]}
    [[ -n ${vals[$key]+set} ]] || die "template $file uses @${key}@ but no value was given"
    pre=${rest%%"@$key@"*}
    out+=$pre${vals[$key]}
    rest=${rest#*"@$key@"}
  done
  printf '%s\n' "$out$rest"
}

# urlencode <string>: percent-encodes everything except RFC 3986 unreserved characters.
urlencode() {
  local LC_ALL=C
  local s=$1 out='' c i
  for ((i = 0; i < ${#s}; i++)); do
    c=${s:i:1}
    case $c in
      [a-zA-Z0-9.~_-]) out+=$c ;;
      *) out+=$(printf '%%%02X' "'$c") ;;
    esac
  done
  printf '%s' "$out"
}

# valid_domain <name>: lower-case FQDN, at least two labels, no trailing dot.
valid_domain() {
  local d=$1
  ((${#d} <= 253)) || return 1
  [[ $d =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$ ]]
}

valid_email() { [[ $1 =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; }

# semver_cmp <a> <b>: prints -1, 0 or 1. Accepts X.Y.Z and X.Y.Z-rc.N with an optional leading "v";
# a release candidate sorts before the final release of the same number.
semver_cmp() {
  local re='^v?([0-9]+)\.([0-9]+)\.([0-9]+)(-rc\.([0-9]+))?$'
  local -a a b
  [[ $1 =~ $re ]] || die "bad version: $1"
  a=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]:--1}")
  [[ $2 =~ $re ]] || die "bad version: $2"
  b=("${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[5]:--1}")
  local i x y
  for i in 0 1 2; do
    x=$((10#${a[i]})) y=$((10#${b[i]}))
    ((x < y)) && { echo -1; return; }
    ((x > y)) && { echo 1; return; }
  done
  # the 4th field is the rc number, -1 meaning "final release" which must rank highest
  x=${a[3]} y=${b[3]}
  [[ $x == -1 ]] && x=2147483647
  [[ $y == -1 ]] && y=2147483647
  ((x < y)) && { echo -1; return; }
  ((x > y)) && { echo 1; return; }
  echo 0
}
semver_ge() { [[ $(semver_cmp "$1" "$2") != -1 ]]; }

# random_password <length>: [A-Za-z0-9]
random_password() {
  local n=${1:-24} s=''
  while ((${#s} < n)); do
    s+=$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')
  done
  printf '%s' "${s:0:n}"
}

# random_path: 18 characters [a-z0-9] (about 93 bits)
random_path() {
  local s=''
  while ((${#s} < 18)); do
    s+=$(openssl rand -base64 48 | tr -dc 'a-z0-9')
  done
  printf '%s' "${s:0:18}"
}

# nginx_http2_mode <"nginx version: nginx/1.22.1" or "1.22.1">: "directive" (>= 1.25.1) or "param"
nginx_http2_mode() {
  local v
  v=$(grep -oE '[0-9]+\.[0-9]+\.[0-9]+' <<<"$1" | head -n1) || true
  [[ -n $v ]] || die "cannot read the nginx version from: $1"
  if semver_ge "$v" 1.25.1; then echo directive; else echo param; fi
}

# parse_ssh_ports: reads `sshd -T` output on stdin, prints one port per line (22 if none found)
parse_ssh_ports() {
  local ports
  ports=$(awk '$1 == "port" && $2 ~ /^[0-9]+$/ {print $2}' | sort -un)
  printf '%s\n' "${ports:-22}"
}

# env_get <KEY> <file>: value of KEY= in an env file, without surrounding single quotes
env_get() {
  local line
  line=$(grep -m1 "^$1=" "$2" 2>/dev/null) || return 0
  line=${line#*=}
  line=${line#\'}
  line=${line%\'}
  printf '%s' "$line"
}

# releases_json_to_tsv <component: morok-panel|morok-node> <arch>
# stdin: GitHub "list releases" JSON. stdout: tag <TAB> prerelease(true|false) <TAB> date, newest first,
# only releases that carry the archive for this component and architecture.
releases_json_to_tsv() {
  local prefix=$1_ suffix=_linux_$2.tar.gz
  jq -r --arg prefix "$prefix" --arg suffix "$suffix" '
    .[] | select(.draft == false)
        | select(any(.assets[]?; (.name | startswith($prefix)) and (.name | endswith($suffix))))
        | [.tag_name, (.prerelease | tostring), ((.published_at // "")[0:10])]
        | @tsv'
}

# filter_min_version <min> : stdin TSV (tag ...) -> only tags >= min, stable ones and rc ones alike
filter_min_version() {
  local min=$1 line tag
  while IFS= read -r line; do
    tag=${line%%$'\t'*}
    [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-rc\.[0-9]+)?$ ]] || continue
    if semver_ge "$tag" "$min"; then printf '%s\n' "$line"; fi
  done
}

# ---------------------------------------------------------------------------------------------
# interaction (reads from the terminal so it also works for `curl ... | sudo bash`)

MOROK_TTY="${MOROK_TTY:-/dev/tty}"
ASSUME_YES="${ASSUME_YES:-0}"

have_tty() { [[ -r $MOROK_TTY && -w $MOROK_TTY ]] && (: <"$MOROK_TTY") 2>/dev/null; }

# ask <varname> <prompt> [default] [validator-function] [error text]
# Keeps a value that is already set (flag or environment). Non-interactive runs fail when nothing is set.
ask() {
  local var=$1 prompt=$2 default=${3:-} validator=${4:-} errtext=${5:-"invalid value"} reply
  if [[ -n ${!var:-} ]]; then
    if [[ -n $validator ]] && ! "$validator" "${!var}"; then die "$var: $errtext"; fi
    return 0
  fi
  if [[ $ASSUME_YES == 1 ]] || ! have_tty; then
    [[ -n $default ]] || die "$var is required (pass it as an option; no terminal to ask on)"
    printf -v "$var" '%s' "$default"
    return 0
  fi
  while :; do
    if [[ -n $default ]]; then
      printf '%s [%s]: ' "$prompt" "$default" >"$MOROK_TTY"
    else
      printf '%s: ' "$prompt" >"$MOROK_TTY"
    fi
    IFS= read -r reply <"$MOROK_TTY" || die "no input"
    reply=${reply:-$default}
    if [[ -z $reply ]]; then
      printf '  a value is required\n' >"$MOROK_TTY"
      continue
    fi
    if [[ -n $validator ]] && ! "$validator" "$reply"; then
      printf '  %s\n' "$errtext" >"$MOROK_TTY"
      continue
    fi
    printf -v "$var" '%s' "$reply"
    return 0
  done
}

# ask_secret <varname> <prompt> <min length> [generate-on-empty: 1]
ask_secret() {
  local var=$1 prompt=$2 min=$3 generate=${4:-0} a b
  if [[ -n ${!var:-} ]]; then
    local cur=${!var}
    ((${#cur} >= min)) || die "$var must be at least $min characters"
    return 0
  fi
  if [[ $ASSUME_YES == 1 ]] || ! have_tty; then
    if [[ $generate == 1 ]]; then printf -v "$var" '%s' "$(random_password 24)"; return 0; fi
    die "$var is required (pass it as an option or environment variable; no terminal to ask on)"
  fi
  while :; do
    if [[ $generate == 1 ]]; then
      printf '%s (at least %s characters, Enter = generate): ' "$prompt" "$min" >"$MOROK_TTY"
    else
      printf '%s (at least %s characters): ' "$prompt" "$min" >"$MOROK_TTY"
    fi
    IFS= read -rs a <"$MOROK_TTY" || die "no input"
    printf '\n' >"$MOROK_TTY"
    if [[ -z $a && $generate == 1 ]]; then
      printf -v "$var" '%s' "$(random_password 24)"
      return 0
    fi
    if ((${#a} < min)); then
      printf '  too short\n' >"$MOROK_TTY"
      continue
    fi
    printf 'Repeat: ' >"$MOROK_TTY"
    IFS= read -rs b <"$MOROK_TTY" || die "no input"
    printf '\n' >"$MOROK_TTY"
    if [[ $a != "$b" ]]; then
      printf '  the values differ\n' >"$MOROK_TTY"
      continue
    fi
    printf -v "$var" '%s' "$a"
    return 0
  done
}

# confirm <question> [default y|n]: returns 0 for yes
confirm() {
  local q=$1 def=${2:-n} reply
  if [[ $ASSUME_YES == 1 ]]; then return 0; fi
  have_tty || return 1
  printf '%s [%s]: ' "$q" "$([[ $def == y ]] && echo 'Y/n' || echo 'y/N')" >"$MOROK_TTY"
  IFS= read -r reply <"$MOROK_TTY" || return 1
  reply=${reply:-$def}
  [[ $reply =~ ^[Yy] ]]
}

# ---------------------------------------------------------------------------------------------
# system

require_root() { [[ $EUID -eq 0 ]] || die "run as root (sudo)"; }

detect_os() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found: unsupported system"
  local out
  # In a subshell: os-release defines VERSION, NAME, ... which must not leak into our variables.
  out=$(. /etc/os-release; printf '%s %s' "${ID:-}" "${VERSION_ID:-}")
  OS_ID=${out%% *} OS_VERSION=${out#* }
  case "$OS_ID:$OS_VERSION" in
    debian:12 | debian:13 | ubuntu:22.04 | ubuntu:24.04) ;;
    *)
      if [[ ${MOROK_FORCE_OS:-0} == 1 ]]; then
        warn "unsupported system $OS_ID $OS_VERSION, continuing because MOROK_FORCE_OS=1"
      else
        die "unsupported system: $OS_ID $OS_VERSION (supported: Debian 12/13, Ubuntu 22.04/24.04; override with MOROK_FORCE_OS=1)"
      fi
      ;;
  esac
}

detect_arch() {
  local a
  a=$(dpkg --print-architecture 2>/dev/null) || die "dpkg not found: not a Debian-based system"
  case $a in
    amd64 | arm64) ARCH=$a ;;
    *) die "unsupported CPU architecture: $a (amd64 and arm64 are built)" ;;
  esac
}

APT_UPDATED=0
apt_install_missing() {
  local -a missing=()
  local p
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q '^install ok installed$' || missing+=("$p")
  done
  ((${#missing[@]})) || return 0
  info "installing packages: ${missing[*]}"
  if ((APT_UPDATED == 0)); then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq
    APT_UPDATED=1
  fi
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}" >/dev/null
}

# port_listeners <port>: "process" names listening on that TCP port (empty when free)
port_listeners() {
  local port=$1 out rc=0
  out=$(ss -H -ltnp "sport = :$port" 2>&1) || rc=$?
  if ((rc != 0)); then
    printf '%s\n' "$out" >&2
    return "$rc"
  fi
  printf '%s\n' "$out" \
    | awk 'match($0, /users:\(\("([^"]+)"/, m) { print m[1] }' \
    | sort -u
}

public_ipv4() {
  local url ip
  for url in https://api.ipify.org https://ifconfig.me/ip https://ipv4.icanhazip.com; do
    ip=$(curl -4 -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]') || continue
    [[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "$ip"; return 0; }
  done
  return 1
}

resolve_v4() { getent ahostsv4 "$1" 2>/dev/null | awk '{print $1}' | sort -u; }
resolve_v6() { getent ahostsv6 "$1" 2>/dev/null | awk '{print $1}' | sort -u; }

ipv6_enabled() {
  [[ -e /proc/net/if_inet6 ]] && [[ "$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo 1)" != 1 ]]
}

# wait_for_url <url> <seconds>
wait_for_url() {
  local url=$1 secs=$2 i
  for ((i = 0; i < secs; i++)); do
    curl -fsS --max-time 2 -o /dev/null "$url" 2>/dev/null && return 0
    sleep 1
  done
  return 1
}
