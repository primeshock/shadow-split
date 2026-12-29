#!/usr/bin/env bash
# =============================================================================
# Shadow Split installer + runtime management layer
#
# Everything below is derived from the repository source at the pinned commit
# (src/config.rs, src/bin/client.rs, src/bin/server.rs, src/raw_socket.rs,
# src/socks5.rs, Cargo.toml):
#
#   binaries      : target/release/client , target/release/server
#   CLI           : --config <path> , --log-level <lvl>   (clap)
#   config        : TOML, flat keys, schema = struct Config in src/config.rs
#   capabilities  : CAP_NET_RAW only (SOCK_RAW sockets); SOCKS5 binds
#                   127.0.0.1:<socks5_port> (client only), no privileged port
#   logging       : env_logger (RUST_LOG honoured, default "info")
#
# Also installs: shadow-split-monitor (metrics + log sampler), an optional web panel
# (monitor, create/edit tunnels, tests) and `shadowsplitctl` (see: shadowsplit help).
#
# Usage:
#   sudo ./install.sh                       interactive
#   sudo ./install.sh --role client|server
#   sudo SHADOW_NONINTERACTIVE=1 SHADOW_REAL_IP=... ./install.sh --role server
#
# Environment overrides:
#   SHADOW_REF           git ref/commit to build (default: pinned commit below)
#   SHADOW_REPO_URL      git remote
#   SHADOW_SRC_DIR       build from an existing local checkout instead of cloning
#   SHADOW_<FIELD>       preset any prompt value (REAL_IP, SPOOFED_IP, ...)
# =============================================================================
set -Eeuo pipefail
umask 077

readonly SVC_USER=shadow-split
readonly ETC_DIR=${SHADOW_ETC_DIR:-/etc/shadow-split}
readonly CONF=$ETC_DIR/config.toml
readonly PSK_FILE=$ETC_DIR/psk
readonly ROLE_FILE=$ETC_DIR/role
readonly BUILD_INFO=$ETC_DIR/build-info
readonly STATE_DIR=${SHADOW_STATE_DIR:-/var/lib/shadow-split}
readonly SRC_DIR=$STATE_DIR/src
readonly UNIT_DIR=${SHADOW_UNIT_DIR:-/etc/systemd/system}
readonly BIN_DIR=/usr/local/bin
readonly SHADOWCTL=$BIN_DIR/shadowsplitctl
readonly SHADOWTUN=$BIN_DIR/shadowsplit
readonly LIB_DIR=${SHADOW_LIB_DIR:-/usr/local/lib/shadow-split}
readonly PANEL_PY=$LIB_DIR/shadow-panel.py
readonly PANEL_JSON=$ETC_DIR/panel.json
readonly TUNNELS_DIR=$ETC_DIR/tunnels
readonly DEFAULT_ICMP_ID=21331   # 0x5353 - identical default on client and server (differs from the original product's)
readonly DEFAULT_DATA_PORT=51921
readonly DEFAULT_REF=master
readonly MIN_RUSTC=1.85.0
# Human-readable release of the panel/CLI/installer (the UI and tooling that
# live inside THIS install.sh, independent of the Rust core commit). Bump it
# on every change to install.sh so operators can see whether an update applied.
# Must match PANEL_VERSION in the embedded Python panel below.
readonly SHADOW_RELEASE=1.2.2

REPO_URL=${SHADOW_REPO_URL:-https://github.com/primeshock/shadow-split.git}
REPO_REF=${SHADOW_REF:-$DEFAULT_REF}
NONINTERACTIVE=${SHADOW_NONINTERACTIVE:-0}
ROLE=${SHADOW_ROLE:-}
TTY_IN=/dev/stdin
BUILD_REF=unknown
NEW_KEY=0
PSK=
PANEL_ENABLE=1
PANEL_KEEP=0
PANEL_TLS=0
PANEL_PW_SHOWN=
PANEL_CHANGED=0
PY3=(python3 "$PANEL_PY")

# ---------------------------------------------------------------- messaging --
if [[ -t 2 ]]; then c_r=$'\e[31m'; c_g=$'\e[32m'; c_y=$'\e[33m'; c_b=$'\e[36m'; c_0=$'\e[0m'
else c_r=; c_g=; c_y=; c_b=; c_0=; fi
info() { printf '%s[*]%s %s\n' "$c_b" "$c_0" "$*" >&2; }
ok()   { printf '%s[+]%s %s\n' "$c_g" "$c_0" "$*" >&2; }
warn() { printf '%s[!]%s %s\n' "$c_y" "$c_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$c_r" "$c_0" "$*" >&2; exit 1; }
trap 'die "failed at line $LINENO (exit $?)"' ERR

# --------------------------------------------------------------- validators --
v_ipv4() {
  local o
  [[ ${1-} =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for o in "${BASH_REMATCH[@]:1}"; do (( 10#$o <= 255 )) || return 1; done
}
v_ipv4_list() { # comma separated, empty allowed
  local item
  [[ -z ${1// /} ]] && return 0
  local IFS=,
  for item in $1; do item=${item// /}; [[ -z $item ]] && continue; v_ipv4 "$item" || return 1; done
}
v_port()       { [[ ${1-} =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
v_socks_port() { [[ ${1-} =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1024 && 10#$1 <= 65535 )); }
v_u16() {
  if [[ ${1-} =~ ^0[xX][0-9a-fA-F]{1,4}$ ]]; then return 0; fi
  [[ ${1-} =~ ^[0-9]{1,5}$ ]] && (( 10#$1 <= 65535 ))
}
v_tunnels() { [[ ${1-} =~ ^[0-9]{1,3}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 256 )); }
v_mtu()     { [[ ${1-} =~ ^[0-9]{3,4}$ ]] && (( 10#$1 >= 512 && 10#$1 <= 1400 )); }
v_cwnd() {
  [[ ${1-} =~ ^[0-9]{1,4}(\.[0-9]+)?$ ]] || return 1
  awk -v v="$1" 'BEGIN{exit !(v+0 >= 1 && v+0 <= 1000)}'
}
v_iface() {
  [[ ${1-} == auto ]] && return 0
  [[ ${1-} =~ ^[A-Za-z0-9_.:@-]{1,15}$ ]]
}
v_psk() { [[ ${1-} =~ ^[0-9a-fA-F]{32,}$ ]]; }
v_transport() { [[ ${1-} == spoof || ${1-} == tcp ]]; }

norm_u16()  { if [[ $1 =~ ^0[xX] ]]; then printf '%d' "$1"; else printf '%d' "$((10#$1))"; fi; }
norm_float(){ if [[ $1 == *.* ]]; then printf '%s' "$1"; else printf '%s.0' "$((10#$1))"; fi; }
norm_list() { # "a, b,a" -> "a,b"
  local item out="" seen=","
  local IFS=,
  for item in $1; do
    item=${item// /}; [[ -z $item ]] && continue
    [[ $seen == *",$item,"* ]] && continue
    seen+="$item,"; out+="${out:+,}$item"
  done
  printf '%s' "$out"
}
to_toml_list() { # csv -> ["a", "b"]
  local item out="" first=1
  local IFS=,
  for item in $1; do
    [[ -z $item ]] && continue
    if (( first )); then out="\"$item\""; first=0; else out+=", \"$item\""; fi
  done
  printf '[%s]' "$out"
}

# ------------------------------------------------------------------- prompts --
# ask VAR "Label" "default" validator "hint"
# A SHADOW_<VAR> environment variable presets the answer.
ask() {
  local var=$1 label=$2 def=${3-} validator=$4 hint=${5-} preset="SHADOW_${1^^}" val prompt
  if [[ -n ${!preset-} ]]; then
    val=${!preset}
    "$validator" "$val" || die "Invalid $preset='$val' ${hint:+($hint)}"
    printf -v "$var" '%s' "$val"; return 0
  fi
  if [[ $NONINTERACTIVE == 1 ]]; then
    "$validator" "$def" || die "Missing or invalid value: set $preset ${hint:+($hint)}"
    printf -v "$var" '%s' "$def"; return 0
  fi
  while :; do
    if [[ -n $def ]]; then prompt="$label [$def]: "; else prompt="$label: "; fi
    printf '%s' "$prompt" >&2
    IFS= read -r val <"$TTY_IN" || die "input closed"
    val=${val#"${val%%[![:space:]]*}"}; val=${val%"${val##*[![:space:]]}"}
    [[ -z $val ]] && val=$def
    if "$validator" "$val"; then printf -v "$var" '%s' "$val"; return 0; fi
    warn "Invalid value.${hint:+ $hint}"
  done
}

ask_yn() { # ask_yn "Question" default(y|n) -> returns 0 for yes
  local q=$1 def=${2:-y} ans hint="[Y/n]"
  [[ $def == n ]] && hint="[y/N]"
  [[ $NONINTERACTIVE == 1 ]] && { [[ $def == y ]]; return; }
  while :; do
    printf '%s %s ' "$q" "$hint" >&2
    IFS= read -r ans <"$TTY_IN" || die "input closed"
    ans=${ans,,}; [[ -z $ans ]] && ans=$def
    case $ans in y|yes) return 0;; n|no) return 1;; esac
  done
}

# ------------------------------------------------------------ network helpers --
detect_ip() { # source address of the default route
  ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1
}
detect_iface() { # interface that owns $1
  ip -4 -o addr show 2>/dev/null | awk -v ip="$1" '{split($4,a,"/"); if (a[1]==ip) {print $2; exit}}'
}
iface_exists() { ip link show dev "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------ existing config --
cfg_get() { # raw scalar value of key from the installed config
  [[ -r $CONF ]] || return 0
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | head -n1 \
    | sed 's/[[:space:]]*#.*$//; s/^"//; s/"$//'
}
cfg_get_list() { cfg_get "$1" | tr -d '[]" '; }

# --------------------------------------------------------------- key handling --
gen_psk() { # 256 bits from the kernel CSPRNG, hex encoded (config.rs: "hex string")
  local k
  k=$(head -c 32 /dev/urandom | od -An -vtx1 | tr -d ' \n')
  [[ ${#k} -eq 64 ]] || die "could not read 32 random bytes from /dev/urandom"
  printf '%s' "$k"
}
key_fingerprint() { printf '%s' "$1" | sha256sum | cut -c1-8; }

read_secret() { # read_secret VAR "Label"
  local var=$1 label=$2 a
  if [[ -n ${SHADOW_PRE_SHARED_KEY-} ]]; then
    v_psk "$SHADOW_PRE_SHARED_KEY" || die "SHADOW_PRE_SHARED_KEY must be hex, >= 32 chars"
    printf -v "$var" '%s' "$SHADOW_PRE_SHARED_KEY"; return 0
  fi
  [[ $NONINTERACTIVE == 1 ]] && die "set SHADOW_PRE_SHARED_KEY (hex, >= 32 chars)"
  while :; do
    printf '%s: ' "$label" >&2
    IFS= read -rs a <"$TTY_IN" || die "input closed"; printf '\n' >&2
    a=${a//[[:space:]]/}
    if v_psk "$a"; then printf -v "$var" '%s' "$a"; return 0; fi
    warn "Key must be a hex string of at least 32 characters (as printed by the client)."
  done
}

# ------------------------------------------------------------------ steps ----
parse_args() {
  while (( $# )); do
    case $1 in
      --role) ROLE=${2-}; shift 2 || die "--role needs a value";;
      --role=*) ROLE=${1#*=}; shift;;
      --non-interactive|-y) NONINTERACTIVE=1; shift;;
      --uninstall) UNINSTALL_REQ=1; shift;;
      --dry-run) UNINSTALL_ARGS+=(--dry-run); shift;;
      --keep-config) UNINSTALL_ARGS+=(--keep-config); shift;;
      -h|--help) sed -n '2,32p' "${BASH_SOURCE[0]:-$0}" 2>/dev/null | sed 's/^# \{0,1\}//'; exit 0;;
      *) die "unknown argument: $1";;
    esac
  done
  case ${ROLE,,} in ""|client|server) ROLE=${ROLE,,};; *) die "role must be client or server";; esac
}

require_root() {
  if [[ $EUID -ne 0 ]]; then
    command -v sudo >/dev/null && exec sudo -E -- "${BASH_SOURCE[0]:-$0}" "$@"
    die "run as root"
  fi
}
require_env() {
  [[ -d /run/systemd/system ]] || die "systemd is required (not running as PID 1 here)"
  [[ $(uname -s) == Linux ]] || die "Linux only (raw sockets)"
  case $(uname -m) in x86_64|aarch64|arm64) :;; *) warn "untested architecture: $(uname -m)";; esac
  if command -v flock >/dev/null; then
    mkdir -p /run/lock; exec 9>/run/lock/shadow-split-install.lock
    flock -n 9 || die "another installer instance is running"
  fi
}
setup_tty() {
  if [[ $NONINTERACTIVE == 1 ]]; then return 0; fi
  if [[ -t 0 ]]; then TTY_IN=/dev/stdin
  elif { : </dev/tty; } 2>/dev/null; then TTY_IN=/dev/tty
  else die "no terminal available; use SHADOW_NONINTERACTIVE=1 with SHADOW_* variables"; fi
}

# --- the other product (read-only): never modified, never migrated -----------------------------
foreign_etc() { echo "${SHADOW_FOREIGN_ETC:-/etc/shadow-spoof}"; }   # upstream-compat: the original product's config dir
foreign_nums() { # numbers the other product uses for KEY (config + tunnels; "panel" = its panel.json port)
  local o f v; o=$(foreign_etc)
  if [[ $1 == panel ]]; then
    [[ -r $o/panel.json ]] && sed -n 's/.*"port": *\([0-9][0-9]*\).*/\1/p' "$o/panel.json"
    return 0
  fi
  for f in "$o/config.toml" "$o"/tunnels/*.toml; do
    [[ -r $f ]] || continue
    for v in $(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([0-9a-fA-Fx]\{1,\}\).*/\1/p" "$f"); do echo $(( v )); done
  done
  return 0
}
free_port() { # first port >= $1 that the other product does not use and nothing listens on
  local p=$1 used; used=" $(foreign_nums "$2" | tr '\n' ' ') "
  while [[ $used == *" $p "* ]] || { command -v ss >/dev/null 2>&1 && ss -H -lntu "( sport = :$p )" 2>/dev/null | grep -q .; }; do p=$((p+1)); done
  echo "$p"
}
foreign_check() { # refuse a value the other product already uses
  local v n; v=$2
  for n in $(foreign_nums "$1"); do
    [[ $n == "$v" ]] && die "$1 $v is already used by another install (Shadow Spoof in $(foreign_etc)); pick a different value"   # upstream-compat
  done
  return 0
}
report_other_product() {
  local o ver=""; o=$(foreign_etc)
  [[ -d $o ]] || return 0
  [[ -r $o/build-info ]] && ver=$(sed -n 's/^panel_version=//p' "$o/build-info" | head -1)
  info "Found Shadow Spoof${ver:+ v$ver} in $o (not modified)"   # upstream-compat
}

choose_role() {
  local existing=""
  [[ -f $ROLE_FILE ]] && existing=$(<"$ROLE_FILE")
  if [[ -z $ROLE ]]; then
    if [[ $NONINTERACTIVE == 1 ]]; then ROLE=$existing; [[ -n $ROLE ]] || die "--role is required"
    else
      local sel def=""
      [[ $existing == client ]] && def=1; [[ $existing == server ]] && def=2
      printf '\nShadow Split installer\n  1) Client\n  2) Server\n' >&2
      while :; do
        printf 'Select role%s: ' "${def:+ [$def]}" >&2
        IFS= read -r sel <"$TTY_IN" || die "input closed"; sel=${sel:-$def}
        case $sel in 1) ROLE=client; break;; 2) ROLE=server; break;; esac
      done
    fi
  fi
  if [[ -n $existing && $existing != "$ROLE" ]]; then
    die "this host is already installed as '$existing'. Remove it first:
      systemctl disable --now shadow-split-$existing.service shadow-split-watchdog.timer
      rm -rf $ETC_DIR   (and the unit files in $UNIT_DIR)"
  fi
  info "Role: $ROLE"
}

install_deps() {
  local need=(git curl cc make ip sha256sum od python3)
  local missing=() c
  for c in "${need[@]}"; do command -v "$c" >/dev/null || missing+=("$c"); done
  (( ${#missing[@]} == 0 )) && { info "Build/runtime dependencies present"; return 0; }
  info "Installing dependencies (missing: ${missing[*]})"
  if   command -v apt-get >/dev/null; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends build-essential git curl ca-certificates iproute2 util-linux coreutils python3 openssl
  elif command -v dnf >/dev/null; then
    dnf install -y gcc make git curl ca-certificates iproute util-linux coreutils python3 openssl
  elif command -v yum >/dev/null; then
    yum install -y gcc make git curl ca-certificates iproute util-linux coreutils python3 openssl
  elif command -v pacman >/dev/null; then
    pacman -Sy --needed --noconfirm base-devel git curl ca-certificates iproute2 util-linux python openssl
  elif command -v zypper >/dev/null; then
    zypper --non-interactive install -y gcc make git curl ca-certificates iproute2 util-linux python3 openssl
  else die "unsupported package manager; install: ${missing[*]}"; fi
}

ensure_user() {
  if ! id -u "$SVC_USER" >/dev/null 2>&1; then
    local nologin; nologin=$(command -v nologin || echo /usr/sbin/nologin)
    useradd --system --no-create-home --home-dir /nonexistent --shell "$nologin" "$SVC_USER"
    ok "Created system user $SVC_USER"
  fi
  install -d -m 0750 -o root -g "$SVC_USER" "$ETC_DIR"
  install -d -m 0755 -o root -g root "$STATE_DIR"
  install -d -m 0750 -o root -g "$SVC_USER" "$TUNNELS_DIR"
  install -d -m 0750 -o "$SVC_USER" -g "$SVC_USER" "$STATE_DIR/monitor"
  # After a migration the files carry the old group; re-apply ownership so the
  # new service user can read them.
  chown -R root:"$SVC_USER" "$ETC_DIR" 2>/dev/null || true
  [[ -f $PSK_FILE ]] && chown root:root "$PSK_FILE" 2>/dev/null || true
  chmod 0640 "$ETC_DIR"/config.toml 2>/dev/null || true
  [[ -f $PSK_FILE ]] && chmod 0600 "$PSK_FILE" 2>/dev/null || true
}

ver_ge() { [[ $(printf '%s\n%s\n' "$2" "$1" | sort -V | sed -n '1p') == "$2" ]]; } # $1 >= $2

ensure_toolchain() {
  if command -v cargo >/dev/null && command -v rustc >/dev/null; then
    local v; v=$(rustc --version | awk '{print $2}')
    if ver_ge "${v%%-*}" "$MIN_RUSTC"; then info "Using system Rust $v"; return 0; fi
    info "System Rust $v is older than $MIN_RUSTC; using a private rustup toolchain"
  fi
  export RUSTUP_HOME=$STATE_DIR/rustup CARGO_HOME=$STATE_DIR/cargo
  mkdir -p "$STATE_DIR/tmp"
  export TMPDIR=$STATE_DIR/tmp
  export RUSTUP_CONCURRENT_DOWNLOADS=1 RUSTUP_IO_THREADS=1 RUSTUP_UNPACK_RAM=33554432 RUSTUP_MAX_RETRIES=5
  if [[ -x $CARGO_HOME/bin/cargo && -x $CARGO_HOME/bin/rustc ]]; then
    local pv_out="" pv=""
    pv_out=$("$CARGO_HOME/bin/rustc" --version 2>&1 || true)
    if [[ $pv_out == rustc\ * ]]; then pv=$(awk '{print $2}' <<<"$pv_out"); fi
    if [[ -n $pv ]] && ver_ge "${pv%%-*}" "$MIN_RUSTC"; then
      info "Using private Rust $pv"
      export PATH=$CARGO_HOME/bin:$PATH
      return 0
    fi
    info "Host resources: $(free -m 2>/dev/null | awk '/^Mem:/{printf "RAM %s/%sMB avail", $7, $2}' || echo 'RAM ?'), disk $(df -h "$STATE_DIR" 2>/dev/null | awk 'NR==2{print $4" free"}' || echo '?')"
    info "Private Rust ${pv:-unknown} is older than $MIN_RUSTC (${pv_out%%$'\n'*}); updating rustup toolchain"
    if command -v timeout >/dev/null 2>&1; then
      timeout 600 "$CARGO_HOME/bin/rustup" update stable --no-self-update >&2 \
        || warn "rustup update did not finish; continuing with existing toolchain"
    else
      "$CARGO_HOME/bin/rustup" update stable --no-self-update >&2 \
        || warn "rustup update did not finish; continuing with existing toolchain"
    fi
  else
    info "Host resources: $(free -m 2>/dev/null | awk '/^Mem:/{printf "RAM %s/%sMB avail", $7, $2}' || echo 'RAM ?'), disk $(df -h "$STATE_DIR" 2>/dev/null | awk 'NR==2{print $4" free"}' || echo '?')"
    info "Installing private Rust toolchain (rustup)"
    local tmp; tmp=$(mktemp)
    if ! curl --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 180 -fsSL https://sh.rustup.rs -o "$tmp"; then
      rm -f "$tmp"; warn "failed to download rustup installer"; return 1
    fi
    if ! sh "$tmp" -y --profile minimal --default-toolchain stable --no-modify-path >&2; then
      rm -f "$tmp"; warn "rustup installer failed"; return 1
    fi
    rm -f "$tmp"
  fi
  export PATH=$CARGO_HOME/bin:$PATH
  "$CARGO_HOME/bin/rustc" --version >/dev/null 2>&1 || { warn "rustc is not runnable after toolchain setup"; return 1; }
}

gh_token() { # personal access token for a PRIVATE repo: SHADOW_GIT_TOKEN, else the file the panel / an earlier run saved
  if [[ -n ${SHADOW_GIT_TOKEN-} ]]; then printf '%s' "$SHADOW_GIT_TOKEN"; return 0; fi
  [[ -s $ETC_DIR/update.token ]] && tr -d '\r\n ' <"$ETC_DIR/update.token"
  return 0
}

persist_gh_token() { # remember a token given through the environment (0600) so the panel's Update button works later
  [[ -n ${SHADOW_GIT_TOKEN-} ]] || return 0
  if [[ ! $SHADOW_GIT_TOKEN =~ ^[A-Za-z0-9_-]{20,255}$ ]]; then warn "SHADOW_GIT_TOKEN does not look like a GitHub token - not saved"; return 0; fi
  mkdir -p "$ETC_DIR"
  ( umask 077; printf '%s\n' "$SHADOW_GIT_TOKEN" >"$ETC_DIR/update.token" )
  chmod 0600 "$ETC_DIR/update.token"
  return 0
}

git_auth() { # git with the token as a github.com-scoped header, passed through the environment (never in argv or .git/config)
  local t b; t=$(gh_token)
  if [[ -n $t ]]; then
    b=$(printf 'x-access-token:%s' "$t" | base64 | tr -d '\n')
    GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.https://github.com/.extraheader GIT_CONFIG_VALUE_0="Authorization: Basic $b" git "$@"
  else
    git "$@"
  fi
}

fetch_source() {
  # Prefer a Rust core bundled next to this installer (e.g. ./core) unless the
  # operator pointed SHADOW_SRC_DIR somewhere else or asked for a specific ref.
  REPO_ROOT=""
  if [[ -z ${SHADOW_SRC_DIR-} && -z ${SHADOW_REF-} && -n ${BASH_SOURCE[0]-} ]]; then
    local here; here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    if [[ -f $here/core/Cargo.toml ]]; then
      SHADOW_SRC_DIR=$here/core
      REPO_ROOT=$here
      info "Using bundled source at $SHADOW_SRC_DIR"
    fi
  fi
  persist_gh_token
  if [[ -n ${SHADOW_SRC_DIR-} ]]; then
    [[ -f $SHADOW_SRC_DIR/Cargo.toml ]] || die "SHADOW_SRC_DIR has no Cargo.toml"
    SRC=$SHADOW_SRC_DIR; BUILD_REF="local:$(cd "$SRC" && git rev-parse HEAD 2>/dev/null || echo unversioned)"
    [[ -z $REPO_ROOT && -d $SRC/../bridge ]] && REPO_ROOT=$(cd -- "$SRC/.." && pwd)
    return 0
  fi
  SRC=$SRC_DIR
  if [[ -d $SRC/.git ]]; then
    git -C "$SRC" remote set-url origin "$REPO_URL"
    git_auth -C "$SRC" fetch --quiet --tags origin
  else
    rm -rf "$SRC"; git_auth clone --quiet "$REPO_URL" "$SRC" || die "git clone failed. A private repository needs a GitHub token: SHADOW_GIT_TOKEN=... or the panel's Settings > Update"
  fi
  # Prefer the freshly fetched remote branch: a plain `checkout master` would use
  # the STALE local branch from the first install, so updates rebuilt old code.
  { git -C "$SRC" checkout --quiet --detach "origin/$REPO_REF" 2>/dev/null \
      || git -C "$SRC" checkout --quiet --detach "$REPO_REF"; } \
    || die "cannot check out '$REPO_REF' (set SHADOW_REF to a valid commit)"
  BUILD_REF=$(git -C "$SRC" rev-parse HEAD)
  if [[ $REPO_REF =~ ^[0-9a-f]{40}$ && $BUILD_REF != "$REPO_REF" ]]; then die "commit mismatch"; fi
  [[ $REPO_REF =~ ^[0-9a-f]{40}$ ]] || warn "building unpinned ref '$REPO_REF' -> $BUILD_REF"
  REPO_ROOT=$SRC
  # This repo keeps the Rust core in a core/ subdirectory; build from there.
  if [[ ! -f $SRC/Cargo.toml && -f $SRC/core/Cargo.toml ]]; then SRC=$SRC/core; fi
  ok "Source at $BUILD_REF"
}

install_bridge_components() {
  local root=${REPO_ROOT:-}
  [[ -z $root && -n ${BASH_SOURCE[0]-} ]] && root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  if [[ -n $root && -d $root/bridge ]]; then
    install -d -m 0755 -o root -g root "$LIB_DIR/bridge"
    cp -f "$root"/bridge/*.py "$LIB_DIR/bridge/"
    chmod 0644 "$LIB_DIR"/bridge/*.py
    ok "Installed integrated ShadowBridge Python module in $LIB_DIR/bridge"
  fi
  # Build Go shadow-split-socksd if Go & socksd/ are available (CGO_ENABLED=0 static binary).
  if [[ -n $root && -f $root/socksd/go.mod ]]; then
    if command -v go >/dev/null 2>&1; then
      info "Building integrated bridge SOCKS5 daemon (shadow-split-socksd)"
      if ( cd "$root/socksd" && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$BIN_DIR/shadow-split-socksd.new" . ); then
        chmod 0755 "$BIN_DIR/shadow-split-socksd.new"
        chown root:root "$BIN_DIR/shadow-split-socksd.new"
        mv -f "$BIN_DIR/shadow-split-socksd.new" "$BIN_DIR/shadow-split-socksd"
        ok "Installed $BIN_DIR/shadow-split-socksd"
      else
        rm -f "$BIN_DIR/shadow-split-socksd.new"
        warn "Could not build shadow-split-socksd (integrated bridge SOCKS5 requires Go >= 1.19)"
      fi
    else
      warn "Go compiler not found; install golang-go and re-run to build shadow-split-socksd for integrated bridges"
    fi
  fi
  # Ensure tmpfiles.d creates /run/shadow-split/bridge with proper group ownership for socksd.
  if [[ -d /etc/tmpfiles.d ]]; then
    cat >/etc/tmpfiles.d/shadow-split.conf <<TMPF
d /run/shadow-split 0755 root $SVC_USER -
d /run/shadow-split/bridge 0775 root $SVC_USER -
TMPF
    chmod 0644 /etc/tmpfiles.d/shadow-split.conf
    command -v systemd-tmpfiles >/dev/null 2>&1 && systemd-tmpfiles --create /etc/tmpfiles.d/shadow-split.conf 2>/dev/null || true
  fi
  # Ensure /run/netns and /etc/netns exist on the host mount namespace.
  mkdir -p -m 0755 /run/netns /etc/netns 2>/dev/null || true
  # Install bridge systemd unit templates via the bridge Python package.
  if [[ -f $LIB_DIR/bridge/units.py ]]; then
    PYTHONPATH="$LIB_DIR" SHADOW_ETC_DIR="$ETC_DIR" SHADOW_RUN_DIR="/run/shadow-split" \
      SHADOW_STATE_DIR="$STATE_DIR" SHADOW_UNIT_DIR="$UNIT_DIR" SHADOW_BIN_DIR="$BIN_DIR" \
      SHADOW_LIB_DIR="$LIB_DIR" SHADOW_SVC_USER="$SVC_USER" \
      python3 -c "import bridge.units as u; u.install_templates()" 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    # Restart any active bridge VPN & Load Balancer units so updated unit templates and
    # the freshly compiled shadow-split-socksd binary take effect immediately.
    local bu
    for bu in $(systemctl list-units --plain --no-legend --state=active,activating,failed 'shadow-split-bridge@*.service' 2>/dev/null | awk '{print $1}'); do
      systemctl reset-failed "$bu" 2>/dev/null || true
      systemctl restart "$bu" 2>/dev/null || true
    done
    for bu in $(systemctl list-units --plain --no-legend --state=active,activating,failed 'shadow-split-bridge-socks@*.service' 2>/dev/null | awk '{print $1}'); do
      systemctl reset-failed "$bu" 2>/dev/null || true
      systemctl restart "$bu" 2>/dev/null || true
    done
    if systemctl is-active --quiet shadow-split-bridge-front.service 2>/dev/null; then
      systemctl restart shadow-split-bridge-front.service 2>/dev/null || true
    fi
  fi
}

build_and_install() {
  [[ -n ${SRC-} && -f $SRC/Cargo.toml ]] || fetch_source
  if ! ensure_toolchain; then
    BUILD_FAILED=1
    warn "Rust toolchain setup FAILED - keeping the current core binaries. The panel, CLI and UI are still being updated."
    return 0
  fi
  export CARGO_TARGET_DIR=$STATE_DIR/target
  if [[ -r /proc/meminfo ]]; then
    local mem_kb=""
    mem_kb=$(awk '/^MemAvailable:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)
    [[ -n $mem_kb ]] || mem_kb=$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)
    if [[ $mem_kb =~ ^[0-9]+$ ]] && (( mem_kb < 1572864 )); then
      [[ -z ${CARGO_BUILD_JOBS-} ]] && export CARGO_BUILD_JOBS=1
      [[ -z ${CARGO_PROFILE_RELEASE_LTO-} ]] && export CARGO_PROFILE_RELEASE_LTO=off
      [[ -z ${CARGO_PROFILE_RELEASE_CODEGEN_UNITS-} ]] && export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=4
      info "Low available RAM ($((mem_kb / 1024)) MB); limiting cargo to 1 job, LTO=off, codegen-units=4"
    fi
  fi
  local cargo_flags=(--release --bins)
  if ( cd "$SRC" && cargo metadata --offline --format-version=1 >/dev/null 2>&1 ); then
    cargo_flags+=(--offline)
    info "Building offline (cargo build ${cargo_flags[*]}) - this can take a few minutes"
  else
    info "Building (cargo build ${cargo_flags[*]}) - this can take a few minutes"
  fi
  # A core build failure must NOT block the panel/CLI/UI update (they are pure
  # Python/bash and need no compiler). On failure we keep the current binaries,
  # let the rest of the install proceed, and report it at the very end with a
  # non-zero exit so the panel's Update tab shows it clearly.
  local build_cmd=(cargo build "${cargo_flags[@]}")
  if command -v timeout >/dev/null 2>&1; then build_cmd=(timeout 1800 "${build_cmd[@]}"); fi
  if ! ( cd "$SRC" && "${build_cmd[@]}" ); then
    BUILD_FAILED=1
    warn "Rust core build FAILED - keeping the current binaries. The panel, CLI and UI are still being updated; fix the error above and run 'shadowsplit update' again to rebuild the core."
    return 0
  fi
  local b src dst changed=0
  for b in client server; do
    src=$CARGO_TARGET_DIR/release/$b; dst=$BIN_DIR/shadow-split-$b
    if [[ ! -x $src ]]; then
      BUILD_FAILED=1
      warn "build did not produce $src - keeping the current binaries"
      return 0
    fi
    if ! cmp -s "$src" "$dst" 2>/dev/null; then
      install -m 0755 -o root -g root "$src" "$dst.new" && mv -f "$dst.new" "$dst"; changed=1
    fi
  done
  BINARY_CHANGED=$changed
  printf 'commit=%s\nbuilt=%s\nrole=%s\npanel_version=%s\n' "$BUILD_REF" "$(date -u +%FT%TZ)" "$ROLE" "$SHADOW_RELEASE" >"$BUILD_INFO"
  chmod 0644 "$BUILD_INFO"
  ok "Installed $BIN_DIR/shadow-split-{client,server}"
}

# ---------------------------------------------------------- configuration ----
collect_config() {
  local o_real o_sp o_pool o_peer o_peersp o_peerpool o_port o_icmp o_socks o_tun o_mtu o_cwnd o_tp
  o_tp=$(cfg_get transport)
  o_real=$(cfg_get real_ip);        o_sp=$(cfg_get spoofed_ip)
  o_pool=$(cfg_get_list spoofed_ip_pool)
  o_peer=$(cfg_get peer_real_ip);   o_peersp=$(cfg_get peer_spoofed_ip)
  o_peerpool=$(cfg_get_list allowed_peers)
  o_port=$(cfg_get data_port)
  o_icmp=$(cfg_get icmp_id);        o_socks=$(cfg_get socks5_port)
  o_tun=$(cfg_get tunnel_count);    o_mtu=$(cfg_get mtu); o_cwnd=$(cfg_get initial_cwnd)

  local who peer
  if [[ $ROLE == client ]]; then who=client; peer=server; else who=server; peer=client; fi

  ask transport "Transport (spoof|tcp)" "${o_tp:-spoof}" v_transport "spoof = UDP data + ICMP control (forged source); tcp = standard non-spoofed TCP"

  local real_default=${o_real:-$(detect_ip)}
  ask real_ip        "Real $who IP"                    "$real_default" v_ipv4 "IPv4 address, e.g. 203.0.113.10"
  ask peer_real_ip   "Real peer $peer IP"              "$o_peer"       v_ipv4 "IPv4 address"

  if [[ $transport == tcp ]]; then
    # tcp mode: no raw sockets, no spoofed addresses. Fill the spoof-only
    # fields with inert defaults so the written config still parses.
    spoofed_ip=0.0.0.0; peer_spoofed_ip=0.0.0.0; spoofed_pool=""; peer_pool=""
    iface=""; icmp_id=0
    info "tcp transport: spoofed IPs / ICMP id / interface are not used and are left blank"
  else
    {
      echo
      echo "Field semantics (src/config.rs):"
      echo "  - spoofed IP      : source address this node forges on every outgoing packet"
      echo "  - peer spoofed IP : source address the $peer forges (must match its own setting)"
      echo "  - spoofed pool    : one address is picked at random each time the service starts"
      echo "  - peer pool       : extra $peer source addresses to accept (written to allowed_peers);"
      echo "                      list EVERY pool address the $peer may use, or packets from it are dropped"
      echo
    } >&2
    ask spoofed_ip     "Spoofed $who IP"                 "$o_sp"         v_ipv4 "IPv4 address"
    ask spoofed_pool   "Spoofed IP pool (comma-separated, optional)" "$o_pool" v_ipv4_list "comma-separated IPv4 list"
    ask peer_spoofed_ip "Spoofed peer $peer IP"          "$o_peersp"     v_ipv4 "IPv4 address"
    ask peer_pool      "Peer $peer spoofed IP pool (comma-separated, optional)" "$o_peerpool" v_ipv4_list "comma-separated IPv4 list"
    ask iface          "Interface"                       "auto" v_iface "interface name, or 'auto' to detect from the real IP"
    ask icmp_id        "ICMP ID (0-65535 or 0x....)"     "${o_icmp:-$DEFAULT_ICMP_ID}" v_u16 "must match the $peer (default $DEFAULT_ICMP_ID = 0x5353 on both sides)"
  fi
  ask data_port      "Data port"                       "${o_port:-$DEFAULT_DATA_PORT}" v_port "1-65535 (must match the $peer)"
  if [[ $ROLE == client ]]; then
    ask socks5_port  "SOCKS5 port"                     "${o_socks:-$(free_port 1080 socks5_port)}" v_socks_port "1024-65535 (binds 127.0.0.1)"
  fi
  foreign_check data_port "$((10#$data_port))"
  [[ $ROLE == client ]] && foreign_check socks5_port "$((10#$socks5_port))"
  foreign_check icmp_id "$((${icmp_id:-0}))"
  ask tunnel_count   "Tunnel count"                    "${o_tun:-4}"   v_tunnels "1-256"
  ask mtu            "MTU"                             "${o_mtu:-1380}" v_mtu "512-1400"
  ask initial_cwnd   "Initial CWND"                    "${o_cwnd:-10}" v_cwnd "number of packets, 1-1000"

  # Interface: derive from the real IP; fall back to asking. (spoof mode only)
  if [[ $transport == tcp ]]; then
    :
  elif [[ $iface == auto ]]; then
    iface=$(detect_iface "$real_ip" || true)
    if [[ -n $iface ]]; then ok "Interface for $real_ip: $iface"
    else
      warn "No local interface carries $real_ip (NAT / floating IP?). Available:"
      ip -o link show | awk -F': ' '{print "    " $2}' >&2
      local manual=""
      if [[ $NONINTERACTIVE == 1 ]]; then die "interface detection failed; set SHADOW_IFACE"; fi
      while :; do
        printf 'Interface name: ' >&2; IFS= read -r manual <"$TTY_IN" || die "input closed"
        [[ -n $manual ]] && iface_exists "${manual%%@*}" && { iface=${manual%%@*}; break; }
        warn "interface not found"
      done
    fi
  elif ! iface_exists "$iface"; then
    warn "interface '$iface' does not exist on this host"
  fi

  spoofed_pool=$(norm_list "$spoofed_pool"); peer_pool=$(norm_list "$peer_pool")
  if [[ -n $spoofed_pool && ",$spoofed_pool," != *",$spoofed_ip,"* ]]; then
    warn "spoofed_ip is not in the pool: when a pool is set, ONLY pool addresses are used (src/config.rs pick_spoofed_ip)"
  fi
  icmp_id=$(norm_u16 "$icmp_id"); initial_cwnd=$(norm_float "$initial_cwnd")
}

handle_psk() {
  local existing=""
  [[ -r $PSK_FILE ]] && existing=$(<"$PSK_FILE")
  if [[ -n ${SHADOW_PRE_SHARED_KEY-} && ${SHADOW_PRE_SHARED_KEY-} != "$existing" ]]; then existing=""; fi
  if [[ -n $existing ]] && v_psk "$existing"; then
    if [[ $NONINTERACTIVE == 1 ]]; then
      if [[ -n ${SHADOW_PRE_SHARED_KEY-} && $SHADOW_PRE_SHARED_KEY != "$existing" ]]; then existing=""; fi
    elif ask_yn "Keep the existing pre-shared key?" y; then :; else existing=""; fi
  else existing=""; fi

  if [[ -n $existing ]]; then PSK=$existing; NEW_KEY=0; return 0; fi

  if [[ $ROLE == client ]]; then
    PSK=${SHADOW_PRE_SHARED_KEY:-$(gen_psk)}
    v_psk "$PSK" || die "invalid pre-shared key"
    NEW_KEY=1
  else
    echo >&2; info "Paste the pre-shared key generated by the client (input is hidden)."
    read_secret PSK "Pre-shared key"
    NEW_KEY=0
    ok "Key accepted (fingerprint $(key_fingerprint "$PSK") - compare with the client's)"
  fi
}

write_config() {
  local tmp b
  tmp=$(mktemp "$ETC_DIR/.config.XXXXXX")
  {
    echo "# Managed by the Shadow Split installer ($(date -u +%FT%TZ)) - role: $ROLE"
    echo "# Schema: src/config.rs @ $BUILD_REF"
    printf 'transport = "%s"\n'        "${transport:-spoof}"
    printf 'real_ip = "%s"\n'          "$real_ip"
    printf 'peer_real_ip = "%s"\n'     "$peer_real_ip"
    printf 'spoofed_ip = "%s"\n'       "$spoofed_ip"
    printf 'peer_spoofed_ip = "%s"\n'  "$peer_spoofed_ip"
    printf 'spoofed_ip_pool = %s\n'    "$(to_toml_list "$spoofed_pool")"
    printf 'data_port = %s\n'          "$((10#$data_port))"
    printf 'icmp_id = %s\n'            "$icmp_id"
    printf 'pre_shared_key = "%s"\n'   "$PSK"
    printf 'allowed_peers = %s\n'      "$(to_toml_list "$peer_pool")"
    printf 'tunnel_count = %s\n'       "$((10#$tunnel_count))"
    printf 'mtu = %s\n'                "$((10#$mtu))"
    printf 'initial_cwnd = %s\n'       "$initial_cwnd"
    printf 'interface = "%s"\n'        "$iface"
    if [[ $ROLE == client ]]; then printf 'socks5_port = %s\n' "$((10#$socks5_port))"; fi
  } >"$tmp"
  if [[ -f $CONF ]]; then
    b="$CONF.bak.$(date +%s)"; install -m 0600 -o root -g root "$CONF" "$b"
    # keep the three newest backups
    ls -1t "$CONF".bak.* 2>/dev/null | tail -n +4 | xargs -r rm -f
  fi
  chown "root:$SVC_USER" "$tmp"; chmod 0640 "$tmp"; mv -f "$tmp" "$CONF"

  local ptmp; ptmp=$(mktemp "$ETC_DIR/.psk.XXXXXX")
  printf '%s\n' "$PSK" >"$ptmp"; chown root:root "$ptmp"; chmod 0600 "$ptmp"; mv -f "$ptmp" "$PSK_FILE"
  printf '%s\n' "$ROLE" >"$ROLE_FILE"; chmod 0644 "$ROLE_FILE"
  ok "Wrote $CONF (0640 root:$SVC_USER) and $PSK_FILE (0600 root)"
}

configure() {
  RECONFIGURED=0
  if [[ -f $CONF ]]; then
    info "Existing configuration found at $CONF"
    local keep=1
    if [[ $NONINTERACTIVE == 1 ]]; then [[ ${SHADOW_RECONFIGURE:-0} == 1 ]] && keep=0
    elif ! ask_yn "Keep it (no prompts)?" y; then keep=0; fi
    if (( keep )); then
      if [[ ! -s $PSK_FILE ]]; then
        local k; k=$(cfg_get pre_shared_key); [[ -n $k ]] || die "config has no pre_shared_key"
        printf '%s\n' "$k" >"$PSK_FILE"; chmod 0600 "$PSK_FILE"
      fi
      printf '%s\n' "$ROLE" >"$ROLE_FILE"; chmod 0644 "$ROLE_FILE"
      return 0
    fi
  fi
  link_prefill
  collect_config
  handle_psk
  write_config
  RECONFIGURED=1
}

# ------------------------------------------------------------------ systemd --
emit_unit() { # emit_unit <description> <config path> <syslog identifier> <instance name or %i>
  cat <<UNIT
[Unit]
Description=$1
Documentation=https://github.com/primeshock/shadow-split
Wants=network-online.target
After=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
ExecStart=$BIN_DIR/shadow-split-$ROLE --config $2
# Crash recovery. (Periodic restarts are handled separately by shadow-split-watchdog.timer.)
Restart=on-failure
RestartSec=5
SyslogIdentifier=$3
StandardOutput=journal
StandardError=journal
LimitNOFILE=65536

# The core writes its live statistics (handshake liveness, per-tunnel byte
# counters, retransmit/RTT) to this file every 10 s, so the panel's monitor no
# longer depends on parsing journald - a setup where journald is not readable
# by the monitor user used to leave one side blank. /run/shadow-split is shared
# with the monitor unit (same user); Preserve keeps it when a unit restarts.
Environment=SHADOW_STATS_FILE=/run/shadow-split/core-$4.json
RuntimeDirectory=shadow-split
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=yes

# Privileges: SOCK_RAW for the spoof transport (src/raw_socket.rs), and
# NET_BIND_SERVICE so the tcp transport can bind a low data_port (e.g. 443).
CapabilityBoundingSet=CAP_NET_RAW CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_RAW CAP_NET_BIND_SERVICE
NoNewPrivileges=yes

# Sandboxing
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RemoveIPC=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallErrorNumber=EPERM
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
}

write_service_unit() {
  local unit=$UNIT_DIR/shadow-split-$ROLE.service tmpl=$UNIT_DIR/shadow-split-$ROLE@.service
  emit_unit "Shadow Split $ROLE" "$CONF" "shadow-split-$ROLE" main >"$unit.new"
  # Template used by tunnels created from the panel / shadowsplitctl: shadow-split-<role>@<name>.service
  emit_unit "Shadow Split $ROLE tunnel %i" "$TUNNELS_DIR/%i.toml" "shadow-split-$ROLE-%i" %i >"$tmpl.new"
  chmod 0644 "$unit.new" "$tmpl.new"
  # A changed unit only takes effect after a restart; remember it so
  # start_service restarts the services even when the binary is unchanged.
  cmp -s "$unit.new" "$unit" 2>/dev/null || UNIT_CHANGED=1
  cmp -s "$tmpl.new" "$tmpl" 2>/dev/null || UNIT_CHANGED=1
  mv -f "$unit.new" "$unit"; mv -f "$tmpl.new" "$tmpl"

  local rs=${SHADOW_RESTART_SEC:-5} d
  [[ $rs =~ ^[0-9]+$ ]] && (( rs >= 1 && rs <= 3600 )) || die "SHADOW_RESTART_SEC must be 1-3600"
  for d in "shadow-split-$ROLE.service.d" "shadow-split-$ROLE@.service.d"; do
    install -d -m 0755 "$UNIT_DIR/$d"
    if [[ ! -f $UNIT_DIR/$d/10-restart.conf ]]; then
      printf '[Service]\nRestartSec=%s\n' "$rs" >"$UNIT_DIR/$d/10-restart.conf"; chmod 0644 "$UNIT_DIR/$d/10-restart.conf"
    fi
  done
}

install_shadowsplitctl() {
  cat >"$SHADOWCTL.new" <<'SHADOWCTL_EOF'
#!/usr/bin/env bash
# shadowsplit - runtime management for Shadow Split (installed by install.sh)
set -Eeuo pipefail
umask 077

ETC=${SHADOW_ETC_DIR:-/etc/shadow-split}
CONF=$ETC/config.toml
PSK_FILE=$ETC/psk
ROLE_FILE=$ETC/role
BUILD_INFO=$ETC/build-info
UNIT_DIR=${SHADOW_UNIT_DIR:-/etc/systemd/system}
STATE=${SHADOW_STATE_DIR:-/var/lib/shadow-split}
SVC_USER=shadow-split
LIB=${SHADOW_LIB_DIR:-/usr/local/lib/shadow-split}
BIN=${SHADOW_BIN_DIR:-/usr/local/bin}
RUNDIR=${SHADOW_RUN_DIR:-/run/shadow-split}
BACKUP_DIR=${SHADOW_BACKUP_DIR:-/root}
LOCKFILE=/run/lock/shadow-split-install.lock
PYSCRIPT=$LIB/shadow-panel.py

die() { printf 'shadowsplitctl: %s\n' "$*" >&2; exit 1; }

usage() {
cat <<EOF
Usage: shadowsplit [-t NAME] <command>

  status                 services, watchdog, panel and (redacted) configuration
  tunnels                list tunnels on this host
  start | stop | restart all tunnels (or one with -t NAME)
  logs [journalctl args] e.g.  shadowsplit logs -f
  monitor                live dashboard (CPU/RAM/connections/traffic/events)
  monitor logs [LEVEL]   live colourised logs (LEVEL: debug|info|warn|error)
  test [--host H --port P --secs N]
                         end-to-end tunnel test: handshake, real data, packet capture
  check                  validate the configuration with the binary (--check-config); exit 1 if rejected
  diagnose [--link L]    full tunnel-path doctor; pass the peer's setup link for a two-sided check
  mtu                    path-MTU probe to the peer; recommends a tunnel mtu (Linux)
  update                 update to the latest release (rebuild), keeping your configuration
  backup [--prune] [FILE]  write a .tar.gz of /etc/shadow-split (keeps only the newest copies; --prune cleans old ones)
  restore <FILE>         restore config/keys from a backup, then restart (backs up current first)
  uninstall [--dry-run] [--keep-config] [-y]
                         remove ONLY Shadow Split (lists everything first; the other product is verified untouched)
  config                 print the configuration (pre_shared_key redacted)
  config edit            edit in \$EDITOR; validated, applied with automatic rollback
  set key=value ...      change fields, e.g.  shadowsplit set icmp_id=17185 mtu=1300
  token                  print the pre-shared key
  link                   print the setup link for the other side
  watchdog <off|30m|1h|6h|12h|24h>   periodic restart via systemd timer
  restart-sec <1-3600>   crash-recovery delay (RestartSec)
  socks-port <PORT>      (client) change the local SOCKS5 port
  panel [info|passwd|port N|bind IP|tls on|off|enable|disable|start|stop|restart]
EOF
}

# ---- argument parsing: -t NAME may appear anywhere ----
TARGET=""
ARGS=()
while (( $# )); do
  case $1 in
    -t|--tunnel) TARGET=${2-}; [[ -n $TARGET ]] || die "-t needs a name"; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"
[[ $# -eq 0 || $1 == help || $1 == -h || $1 == --help ]] && { usage; exit 0; }

if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null && exec sudo -- "$0" ${TARGET:+-t "$TARGET"} "$@"
  die "must run as root"
fi

SYSTEMCTL=$(command -v systemctl 2>/dev/null || echo systemctl)
PY=(python3 "$PYSCRIPT")

_sha_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi
}
other_snapshot() { # read-only proof that the other product is untouched: config hash + unit states   (upstream-compat: Shadow Spoof)
  local o=${SHADOW_FOREIGN_ETC:-/etc/shadow-spoof} h=- u s st="" f   # upstream-compat
  if [[ -d $o ]]; then
    h=$( (cd "$o" && find . -type f -readable 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do printf '%s ' "$f"; _sha_stdin <"$f" 2>/dev/null || true; done | _sha_stdin | cut -c1-16) 2>/dev/null || echo "-")
  fi
  while read -r u _ _ s _; do [[ -n $u ]] && st+=" $u:$s"; done < <($SYSTEMCTL list-units --all --no-legend --plain 'shadow-spoof-*' 2>/dev/null || true)   # upstream-compat
  echo "  other product (Shadow Spoof): config hash ${h:--} | units:${st:- none}"   # upstream-compat
}
cmd_uninstall() { # [-y] [--dry-run] [--keep-config]: removes ONLY Shadow Split's own, explicitly listed files
  local yes=0 dry=0 keep=0 a u d p ns
  for a in "$@"; do
    case $a in -y|--yes) yes=1 ;; --dry-run) dry=1 ;; --keep-config) keep=1 ;; *) echo "unknown option: $a" >&2; return 2 ;; esac
  done
  local units=() dropins=() paths=() running=() wants=() netns=()
  local unit_names=(
    shadow-split-client.service shadow-split-server.service
    shadow-split-client@.service shadow-split-server@.service
    shadow-split-watchdog.service shadow-split-watchdog.timer
    shadow-split-monitor.service shadow-split-panel.service
    shadow-split-update.service
    shadow-split-bridge@.service
    shadow-split-bridge-socks@.socket shadow-split-bridge-socks@.service
    shadow-split-bridge-front.socket shadow-split-bridge-front.service
  )
  for u in "${unit_names[@]}"; do
    [[ -e $UNIT_DIR/$u ]] && units+=("$u")
  done
  # Match BOTH template drop-ins AND per-instance drop-ins (e.g. shadow-split-client@foo.service.d, bridge drop-ins).
  shopt -s nullglob
  for d in "$UNIT_DIR"/shadow-split-*.service.d "$UNIT_DIR"/shadow-split-*.socket.d; do
    [[ -d $d ]] && dropins+=("$d")
  done
  for p in "$UNIT_DIR"/multi-user.target.wants/shadow-split-* "$UNIT_DIR"/sockets.target.wants/shadow-split-* "$UNIT_DIR"/timers.target.wants/shadow-split-*; do
    [[ -L $p || -e $p ]] && wants+=("$p")
  done
  shopt -u nullglob
  # Collect active, failed, AND enabled-but-inactive templated instances.
  local seen_running=" "
  while read -r u _; do
    if [[ ( $u == shadow-split-*@*.service || $u == shadow-split-*@*.socket ) && $seen_running != *" $u "* ]]; then
      running+=("$u"); seen_running+="$u "
    fi
  done < <(
    $SYSTEMCTL list-units --all --no-legend --plain 'shadow-split-*@*' 2>/dev/null || true
    $SYSTEMCTL list-unit-files --no-legend --plain 'shadow-split-*@*' 2>/dev/null || true
    for p in ${wants[@]+"${wants[@]}"}; do basename "$p"; done
  )
  # Collect any integrated bridge namespaces (ssb-*).
  if command -v ip >/dev/null 2>&1; then
    while read -r ns _; do
      ns=${ns%% *}
      [[ $ns == ssb-* ]] && netns+=("$ns")
    done < <(ip netns list 2>/dev/null || true)
  fi
  local netns_etc=${SHADOW_NETNS_ETC:-/etc/netns}
  shopt -s nullglob
  for p in "$BIN/shadow-split-client" "$BIN/shadow-split-server" "$BIN/shadow-split-socksd" \
           "$BIN/shadowsplit" "$BIN/shadowsplitctl" "$LIB" "$RUNDIR" "$LOCKFILE" \
           "${SHADOW_TMPFILES:-/etc/tmpfiles.d/shadow-split.conf}" "$netns_etc"/ssb-*; do
    [[ -e $p || -L $p ]] && paths+=("$p")
  done
  shopt -u nullglob
  if (( ! keep )); then
    for p in "$ETC" "$STATE"; do [[ -e $p ]] && paths+=("$p"); done
  fi
  echo "Shadow Split uninstall. Will stop, disable and delete the units:"
  if (( ${#units[@]} + ${#running[@]} > 0 )); then
    printf '  %s\n' ${units[@]+"${units[@]}"} ${running[@]+"${running[@]}"}
  else
    echo "  (none found)"
  fi
  if (( ${#netns[@]} > 0 )); then
    echo "and remove integrated bridge namespaces:"
    printf '  %s\n' "${netns[@]}"
  fi
  echo "and delete these paths:"
  if (( ${#dropins[@]} + ${#wants[@]} + ${#paths[@]} > 0 )); then
    printf '  %s\n' ${dropins[@]+"${dropins[@]}"} ${wants[@]+"${wants[@]}"} ${paths[@]+"${paths[@]}"}
  else
    echo "  (none found)"
  fi
  (( keep )) && echo "(keeping $ETC and $STATE)"
  echo "Not touched: apt packages, system Rust/Go toolchains, journald data, sysctl values, and every other product."
  local before; before=$(other_snapshot)
  echo "$before"
  (( dry )) && { echo "(dry run: nothing was changed)"; return 0; }
  if (( ! yes )); then
    printf 'Type YES to confirm: ' >&2
    local c=""
    if [[ -t 0 ]]; then
      IFS= read -r c || true
    elif [[ -t 1 ]] && { : </dev/tty; } 2>/dev/null; then
      IFS= read -r c </dev/tty 2>/dev/null || true
    else
      IFS= read -r c 2>/dev/null || true
    fi
    [[ $c == YES ]] || { echo "aborted" >&2; return 1; }
  fi
  for u in ${running[@]+"${running[@]}"} ${units[@]+"${units[@]}"}; do
    $SYSTEMCTL disable --now "$u" >/dev/null 2>&1 || true
  done
  for u in ${units[@]+"${units[@]}"}; do rm -f "$UNIT_DIR/$u"; done
  for p in ${dropins[@]+"${dropins[@]}"} ${wants[@]+"${wants[@]}"}; do rm -rf "$p"; done
  for ns in ${netns[@]+"${netns[@]}"}; do ip netns del "$ns" >/dev/null 2>&1 || true; done
  $SYSTEMCTL daemon-reload >/dev/null 2>&1 || true
  $SYSTEMCTL reset-failed 'shadow-split-*' >/dev/null 2>&1 || true
  # Remove paths (deleting own CLI scripts last so bash finishes cleanly).
  local self_paths=()
  for p in ${paths[@]+"${paths[@]}"}; do
    if [[ $p == "$BIN/shadowsplit" || $p == "$BIN/shadowsplitctl" ]]; then
      self_paths+=("$p")
    else
      rm -rf "$p"
    fi
  done
  for p in ${self_paths[@]+"${self_paths[@]}"}; do rm -f "$p"; done
  echo "Shadow Split removed. (the 'shadow-split' system user was left in place)"
  local after; after=$(other_snapshot)
  echo "$after"
  if [[ $before == "$after" ]]; then echo "The other product is untouched."; else echo "NOTE: the other product's state differs from before - check it (it was not modified by this uninstall)."; fi
  return 0
}

# Allow uninstall even if /etc/shadow-split/role is missing (broken or partial installs).
if [[ $1 == uninstall ]]; then
  shift
  cmd_uninstall "$@"
  exit $?
fi

[[ -r $ROLE_FILE ]] || die "Shadow Split is not installed (missing $ROLE_FILE)"
ROLE=$(<"$ROLE_FILE")

inst_names() { echo main; local f; for f in "$ETC"/tunnels/*.toml; do [[ -e $f ]] && basename "$f" .toml; done; return 0; }
unit_of() { if [[ $1 == main ]]; then echo "shadow-split-$ROLE.service"; else echo "shadow-split-$ROLE@$1.service"; fi; }
conf_of() { if [[ $1 == main ]]; then echo "$CONF"; else echo "$ETC/tunnels/$1.toml"; fi; }
check_target() { [[ -z $TARGET ]] && return 0; inst_names | grep -Fxq -- "$TARGET" || die "no such tunnel '$TARGET' (have: $(inst_names | tr '\n' ' '))"; }
one() { check_target; echo "${TARGET:-main}"; }          # single target, default main
targets() { check_target; if [[ -n $TARGET ]]; then echo "$TARGET"; else inst_names; fi; }

cfg_get() { sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$(conf_of "$1")" | head -n1 | sed 's/[[:space:]]*#.*$//; s/^"//; s/"$//'; }
redacted() { sed -E 's/^([[:space:]]*pre_shared_key[[:space:]]*=[[:space:]]*).*/\1"********"/' "$(conf_of "$1")"; }
listening() { ss -H -ltn "sport = :$1" 2>/dev/null | awk '{print $4}' | grep -qx "127.0.0.1:$1"; }
wait_listen() { local i; for ((i = 0; i < 30; i++)); do listening "$1" && return 0; sleep 0.5; done; return 1; }
need_py() { [[ -f $PYSCRIPT ]] || die "panel/monitor tools are not installed (re-run install.sh)"; command -v python3 >/dev/null || die "python3 is required"; }

status_one() {
  local n=$1 u active enabled since nrest pid
  u=$(unit_of "$n")
  active=$($SYSTEMCTL is-active "$u" 2>/dev/null || true)
  enabled=$($SYSTEMCTL is-enabled "$u" 2>/dev/null || true)
  since=$($SYSTEMCTL show "$u" -p ActiveEnterTimestamp --value 2>/dev/null || true)
  nrest=$($SYSTEMCTL show "$u" -p NRestarts --value 2>/dev/null || true)
  pid=$($SYSTEMCTL show "$u" -p MainPID --value 2>/dev/null || true)
  printf '\n== %s (%s)\n' "$n" "$ROLE"
  printf 'Service   : %s (%s, enabled: %s)\n' "$u" "${active:-?}" "${enabled:-?}"
  printf 'Since     : %s\nMain PID  : %s   Auto-restarts: %s\n' "${since:--}" "${pid:-0}" "${nrest:-0}"
  if [[ $ROLE == client && $active == active ]]; then
    local p; p=$(cfg_get "$n" socks5_port)
    if listening "$p"; then printf 'SOCKS5    : 127.0.0.1:%s (listening)\n' "$p"
    else printf 'SOCKS5    : 127.0.0.1:%s (NOT listening)\n' "$p"; fi
  fi
  redacted "$n" | grep -vE '^[[:space:]]*(#|$)' | sed 's/^/  /'
  [[ $active == active ]]
}

cmd_status() {
  local n rc=0
  for n in $(targets); do status_one "$n" || rc=1; done
  local wd=off; [[ -r $ETC/watchdog ]] && wd=$(<"$ETC/watchdog")
  printf '\nWatchdog  : %s' "$wd"
  if [[ $wd != off ]]; then
    local nxt; nxt=$($SYSTEMCTL list-timers shadow-split-watchdog.timer --no-legend 2>/dev/null | awk '{print $1" "$2" "$3" "$4}')
    [[ -n $nxt ]] && printf '   (next: %s)' "$nxt"
  fi
  printf '\n'
  local x
  for x in monitor panel; do
    $SYSTEMCTL cat "shadow-split-$x.service" >/dev/null 2>&1 && printf '%-10s: %s\n' "${x^}" "$($SYSTEMCTL is-active "shadow-split-$x.service" 2>/dev/null || true)"
  done
  [[ -r $BUILD_INFO ]] && printf 'Build     : %s\n' "$(sed -n 's/^commit=//p' "$BUILD_INFO")"
  return $rc
}

cmd_tunnels() {
  local n u
  printf '%-14s %-8s %-10s %s\n' NAME ROLE STATE ENDPOINTS
  for n in $(inst_names); do
    u=$(unit_of "$n")
    printf '%-14s %-8s %-10s %s -> %s  udp/%s icmp/%s%s\n' "$n" "$ROLE" "$($SYSTEMCTL is-active "$u" 2>/dev/null || true)" \
      "$(cfg_get "$n" real_ip)" "$(cfg_get "$n" peer_real_ip)" "$(cfg_get "$n" data_port)" "$(cfg_get "$n" icmp_id)" \
      "$([[ $ROLE == client ]] && echo "  socks/$(cfg_get "$n" socks5_port)")"
  done
}

cmd_logs() {
  if [[ -n $TARGET ]]; then check_target; exec journalctl -u "$(unit_of "$TARGET")" -n 200 --no-pager "$@"; fi
  exec journalctl -u "shadow-split-$ROLE.service" -u "shadow-split-$ROLE@*.service" -n 200 --no-pager "$@"
}

cmd_token() { local n; n=$(one); if [[ $n == main && -r $PSK_FILE ]]; then cat "$PSK_FILE"; else cfg_get "$n" pre_shared_key; fi; }

write_watchdog_service() {
  cat >"$UNIT_DIR/shadow-split-watchdog.service" <<UNIT
[Unit]
Description=Shadow Split periodic restart (watchdog)
Documentation=man:shadowsplitctl(8)

[Service]
Type=oneshot
# try-restart: does nothing for tunnels the operator deliberately stopped.
ExecStart=$SYSTEMCTL try-restart shadow-split-$ROLE.service
ExecStart=-$SYSTEMCTL try-restart shadow-split-$ROLE@*.service
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
UNIT
  chmod 0644 "$UNIT_DIR/shadow-split-watchdog.service"
}

cmd_watchdog() {
  local v=${1-} spec
  if [[ -z $v ]]; then [[ -r $ETC/watchdog ]] && cat "$ETC/watchdog" || echo off; return 0; fi
  case $v in
    off) spec= ;;
    30m) spec=30min ;;
    1h|6h|12h|24h) spec=$v ;;
    *) die "invalid watchdog value '$v' (use: off 30m 1h 6h 12h 24h)" ;;
  esac
  write_watchdog_service
  if [[ -z $spec ]]; then
    $SYSTEMCTL disable --now shadow-split-watchdog.timer >/dev/null 2>&1 || true
    rm -f "$UNIT_DIR/shadow-split-watchdog.timer"
    $SYSTEMCTL daemon-reload
    echo off >"$ETC/watchdog"; chmod 0644 "$ETC/watchdog"
    echo "Watchdog disabled (crash recovery via Restart=on-failure is unaffected)."
    return 0
  fi
  cat >"$UNIT_DIR/shadow-split-watchdog.timer" <<UNIT
[Unit]
Description=Shadow Split periodic restart timer ($v)
Documentation=man:shadowsplitctl(8)

[Timer]
OnBootSec=$spec
OnUnitActiveSec=$spec
AccuracySec=10s
Unit=shadow-split-watchdog.service

[Install]
WantedBy=timers.target
UNIT
  chmod 0644 "$UNIT_DIR/shadow-split-watchdog.timer"
  $SYSTEMCTL daemon-reload
  $SYSTEMCTL enable shadow-split-watchdog.timer >/dev/null 2>&1
  $SYSTEMCTL restart shadow-split-watchdog.timer
  echo "$v" >"$ETC/watchdog"; chmod 0644 "$ETC/watchdog"
  echo "Watchdog set to every $v."
  $SYSTEMCTL list-timers shadow-split-watchdog.timer --no-legend 2>/dev/null | sed 's/^/  /' || true
}

cmd_restart_sec() {
  local n=${1-} d
  [[ $n =~ ^[0-9]+$ ]] && (( n >= 1 && n <= 3600 )) || die "restart-sec must be an integer 1-3600"
  for d in "shadow-split-$ROLE.service.d" "shadow-split-$ROLE@.service.d"; do
    mkdir -p "$UNIT_DIR/$d"
    printf '[Service]\nRestartSec=%s\n' "$n" >"$UNIT_DIR/$d/10-restart.conf"; chmod 0644 "$UNIT_DIR/$d/10-restart.conf"
  done
  $SYSTEMCTL daemon-reload
  echo "RestartSec=$n (applies to the next automatic restart)."
}

cmd_socks_port() {
  [[ $ROLE == client ]] || die "socks-port is only available on the client"
  local name port=${1-} cf unit cur
  name=$(one); cf=$(conf_of "$name"); unit=$(unit_of "$name")
  [[ $port =~ ^[0-9]{1,5}$ ]] || die "port must be a number"
  port=$((10#$port))
  (( port >= 1024 && port <= 65535 )) || die "port must be 1024-65535 (the service has no CAP_NET_BIND_SERVICE)"
  cur=$(cfg_get "$name" socks5_port)
  if [[ $cur == "$port" ]]; then
    echo "SOCKS5 port is already $port."
    listening "$port" && echo "Confirmed: 127.0.0.1:$port is listening."
    return 0
  fi
  if ss -H -ltn "sport = :$port" 2>/dev/null | grep -q .; then die "port $port is already in use"; fi
  local bak tmp
  bak=$(mktemp "$ETC/.config.bak.XXXXXX"); cp -p "$cf" "$bak"
  tmp=$(mktemp "$ETC/.config.XXXXXX")
  awk -v p="$port" '
    /^[[:space:]]*socks5_port[[:space:]]*=/ { print "socks5_port = " p; done=1; next }
    { print }
    END { if (!done) print "socks5_port = " p }' "$cf" >"$tmp"
  chown --reference="$cf" "$tmp"; chmod --reference="$cf" "$tmp"
  mv -f "$tmp" "$cf"
  [[ $(cfg_get "$name" socks5_port) == "$port" ]] || { mv -f "$bak" "$cf"; die "config update failed; reverted"; }
  $SYSTEMCTL restart "$unit"
  if wait_listen "$port"; then
    rm -f "$bak"
    echo "SOCKS5 port changed: $cur -> $port"
    echo "Confirmed: 127.0.0.1:$port is listening."
  else
    mv -f "$bak" "$cf"; $SYSTEMCTL restart "$unit" || true
    die "service did not start listening on $port; reverted to $cur. See: shadowsplit logs"
  fi
}

ensure_cert() {
  command -v openssl >/dev/null || die "openssl is required to create a TLS certificate"
  if [[ -f $ETC/panel.crt && -f $ETC/panel.key ]]; then
    openssl x509 -in "$ETC/panel.crt" -noout -text 2>/dev/null | grep -q "Subject Alternative Name" && return 0
  fi
  local san="IP:127.0.0.1" ip
  for ip in $(hostname -I 2>/dev/null); do [[ $ip =~ ^[0-9.]+$ ]] && san+=",IP:$ip"; done
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=shadow-split" -addext "subjectAltName=$san" -keyout "$ETC/panel.key" -out "$ETC/panel.crt" >/dev/null 2>&1 \
  || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=shadow-split" -keyout "$ETC/panel.key" -out "$ETC/panel.crt" >/dev/null 2>&1
  chmod 0600 "$ETC/panel.key"; chmod 0644 "$ETC/panel.crt"
}

cmd_panel() {
  need_py
  local sub=${1-info}
  case $sub in
    info)
      printf 'URL    : %s\nService: %s\n' "$("${PY[@]}" admin info)" "$($SYSTEMCTL is-active shadow-split-panel.service 2>/dev/null || true)" ;;
    passwd)
      local pw; pw=$("${PY[@]}" admin passwd-random)
      printf 'New panel password (shown once): %s\n' "$pw" ;;
    passwd-set)
      local a b
      read -rsp "New password (10+ chars): " a; echo; read -rsp "Repeat: " b; echo
      [[ $a == "$b" ]] || die "passwords differ"
      printf '%s\n' "$a" | "${PY[@]}" admin passwd && echo "Password updated." ;;
    port)  "${PY[@]}" admin set port "${2-}"; $SYSTEMCTL restart shadow-split-panel.service; cmd_panel info ;;
    bind)  "${PY[@]}" admin set bind "${2-}"; $SYSTEMCTL restart shadow-split-panel.service; cmd_panel info ;;
    tls)
      case ${2-} in
        on)  ensure_cert; "${PY[@]}" admin set tls 1 ;;
        off) "${PY[@]}" admin set tls 0 ;;
        *)   die "usage: shadowsplit panel tls on|off" ;;
      esac
      $SYSTEMCTL restart shadow-split-panel.service; cmd_panel info ;;
    start|stop|restart) $SYSTEMCTL "$sub" shadow-split-panel.service && echo "panel $sub" ;;
    enable)  $SYSTEMCTL enable --now shadow-split-panel.service && echo "panel enabled (autostart on)" ;;
    disable) $SYSTEMCTL disable --now shadow-split-panel.service && echo "panel disabled (stopped, autostart off)" ;;
    *) die "usage: shadowsplit panel [info|passwd|passwd-set|port N|bind IP|tls on|off|enable|disable|start|stop|restart]" ;;
  esac
}

cmd_check() { # validate each target's config with the binary's --check-config
  local bin=/usr/local/bin/shadow-split-$ROLE n c out rc fail=0
  [[ -x $bin ]] || die "binary $bin not found (re-run install.sh)"
  for n in $(targets); do
    c=$(conf_of "$n")
    out=$("$bin" --config "$c" --check-config 2>&1) && rc=0 || rc=$?
    if (( rc == 0 )); then
      printf '[+] %s: config accepted (%s)\n' "$n" "$c"
      printf '%s\n' "$out" | grep -i 'WARN' | sed 's/^/    /' || true
    else
      printf '[x] %s: config rejected (%s)\n' "$n" "$c" >&2
      printf '%s\n' "$out" | sed 's/^/    /' >&2
      fail=1
    fi
  done
  return $fail
}

backup_conf() { # $ETC/backup.conf (written by the panel): local=1|0 (keep copies on this server), keep=N (newest N, 1-50)
  BK_LOCAL=1; BK_KEEP=3
  local f=$ETC/backup.conf k v
  [[ -r $f ]] || return 0
  while IFS='=' read -r k v; do
    case $k in
      local) [[ $v == 0 ]] && BK_LOCAL=0 ;;
      keep)  [[ $v =~ ^[0-9]+$ ]] && (( v >= 1 && v <= 50 )) && BK_KEEP=$v ;;
    esac
  done <"$f"
  return 0
}

backup_prune() { # delete our old copies in $BACKUP_DIR: keep the newest BK_KEEP (all of them when local copies are off)
  local keep=$BK_KEEP n=0 f
  (( BK_LOCAL )) || keep=0
  while IFS= read -r f; do
    [[ -n $f ]] && rm -f -- "$f" && n=$((n+1))
  done < <(ls -1t -- "$BACKUP_DIR"/shadow-split-backup-*.tar.gz 2>/dev/null | tail -n +$((keep+1)))
  echo "removed $n old backup(s) from $BACKUP_DIR (keeping $keep)"
}

cmd_backup() { # [--prune] [FILE]: tar.gz of the config dir. Without FILE it goes to $BACKUP_DIR and only the newest N copies stay.
  backup_conf
  if [[ ${1-} == --prune ]]; then backup_prune; return 0; fi
  local out=${1-} auto=0
  if [[ -z $out ]]; then
    (( BK_LOCAL )) || die "local backups are off (panel: Settings > General > Backups). Download one in the panel, let the Telegram bot send it, or name a file: shadowsplit backup FILE"
    out=$BACKUP_DIR/shadow-split-backup-$(date +%F-%H%M%S).tar.gz; auto=1
  fi
  [[ -d $ETC ]] || die "nothing to back up ($ETC missing)"
  tar czf "$out" -C "$(dirname "$ETC")" "$(basename "$ETC")" || die "backup failed"
  chmod 0600 "$out" 2>/dev/null || true
  (( auto )) && backup_prune >&2
  echo "$out"
}

auto_backup() { # the safety copy before update / restore; skipped when local copies are off
  backup_conf
  if (( BK_LOCAL )); then
    local o; o=$(cmd_backup) && echo "$1: $o" >&2
  else
    echo "local backups are off: no automatic backup was made" >&2
  fi
  return 0
}

curl_gh() { # curl with the saved GitHub token (private repo), sent through stdin so it never shows in a command line
  local f=$ETC/update.token
  if [[ -s $f ]]; then
    printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\r\n ' <"$f")" | curl -K - "$@"
  else
    curl "$@"
  fi
}

cmd_update() { # rebuild + reinstall from the latest release, keeping the config
  local url=${SHADOW_INSTALL_URL:-https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh}
  if [[ ${1-} != -y ]]; then
    printf 'Update rebuilds the binary and reinstalls the panel/CLI, keeping %s. Continue? [y/N] ' "$ETC" >&2
    local a=""; read -r a </dev/tty 2>/dev/null || true
    case ${a,,} in y|yes) ;; *) echo "aborted" >&2; return 1 ;; esac
  fi
  command -v curl >/dev/null || die "curl is required"
  auto_backup "Backing up first"
  curl_gh -fsSL "$url" | SHADOW_NONINTERACTIVE=1 SHADOW_RECONFIGURE=0 SHADOW_ROLE="$ROLE" bash
}

cmd_restore() { # restore /etc/shadow-split from a backup tar.gz, then restart
  local f=${1-}
  [[ -f $f ]] || die "backup file not found: '$f'"
  tar tzf "$f" >/dev/null 2>&1 || die "not a valid .tar.gz: $f"
  auto_backup "Current config saved first"
  local tmp; tmp=$(mktemp -d)
  tar xzf "$f" -C "$tmp" || { rm -rf "$tmp"; die "extract failed"; }
  local src=""
  if [[ -d $tmp/$(basename "$ETC") ]]; then
    src="$tmp/$(basename "$ETC")"
  elif [[ -f $tmp/config.toml || -f $tmp/role || -f $tmp/panel.json ]]; then
    # Support panel/Telegram backups whose files live at tarball root.
    src="$tmp"
  else
    local cand; cand=$(find "$tmp" -maxdepth 1 -type d ! -path "$tmp" | head -n1)
    if [[ -n $cand && ( -f $cand/config.toml || -f $cand/role || -f $cand/panel.json ) ]]; then
      src="$cand"
    fi
  fi
  [[ -n $src && -d $src ]] || { rm -rf "$tmp"; die "backup does not contain a valid Shadow Split configuration"; }
  local staged="$ETC.restore.$$"
  rm -rf "$staged"
  mkdir -p "$staged"
  cp -a "$src"/. "$staged"/ || { rm -rf "$staged" "$tmp"; die "could not stage restored config"; }
  rm -rf "$ETC"
  mv "$staged" "$ETC"
  rm -rf "$tmp"
  chown -R root:"$SVC_USER" "$ETC" 2>/dev/null || true
  for pf in "$PSK_FILE" "$ETC/panel.json" "$ETC/panel.key" "$ETC/update.token" "$ETC/telegram.token" "$ETC/sessions.json" "$ETC/bridges.json"; do
    [[ -f $pf ]] && chown root:root "$pf" 2>/dev/null && chmod 0600 "$pf" 2>/dev/null || true
  done
  $SYSTEMCTL daemon-reload 2>/dev/null || true
  local n; for n in $(inst_names); do $SYSTEMCTL try-restart "$(unit_of "$n")" 2>/dev/null || true; done
  $SYSTEMCTL try-restart shadow-split-monitor.service shadow-split-panel.service 2>/dev/null || true
  echo "restored $ETC from $f"
}

cmd=$1; shift
check_target
case $cmd in
  status)      cmd_status ;;
  check)       cmd_check ;;
  diagnose)    need_py; exec "${PY[@]}" diagnose ${TARGET:+-t "$TARGET"} "$@" ;;
  mtu)         need_py; exec "${PY[@]}" mtu ${TARGET:+-t "$TARGET"} "$@" ;;
  update)      cmd_update "${1-}" ;;
  backup)      cmd_backup "${1-}" ;;
  restore)     cmd_restore "${1-}" ;;
  uninstall)   cmd_uninstall "$@" ;;
  tunnels)     cmd_tunnels ;;
  start|stop|restart)
               for n in $(targets); do $SYSTEMCTL "$cmd" "$(unit_of "$n")"; done; echo "$cmd: $(targets | tr '\n' ' ')" ;;
  logs)        cmd_logs "$@" ;;
  monitor)     need_py
               if [[ ${1-} == logs ]]; then exec "${PY[@]}" log-view "${2-info}"; else exec "${PY[@]}" monitor-view; fi ;;
  test)        need_py; exec "${PY[@]}" test ${TARGET:+-t "$TARGET"} "$@" ;;
  config)      if [[ ${1-} == edit ]]; then need_py; exec "${PY[@]}" cfg ${TARGET:+-t "$TARGET"} edit; else redacted "$(one)"; fi ;;
  set)         need_py; exec "${PY[@]}" cfg ${TARGET:+-t "$TARGET"} set "$@" ;;
  token)       cmd_token ;;
  link)        need_py; exec "${PY[@]}" link make "$(one)" ;;
  watchdog)    cmd_watchdog "${1-}" ;;
  restart-sec) cmd_restart_sec "${1-}" ;;
  socks-port)  cmd_socks_port "${1-}" ;;
  panel)       cmd_panel "$@" ;;
  *)           usage >&2; exit 2 ;;
esac
SHADOWCTL_EOF
  chmod 0755 "$SHADOWCTL.new"; chown root:root "$SHADOWCTL.new"; mv -f "$SHADOWCTL.new" "$SHADOWCTL"
  ok "Installed $SHADOWCTL"
}

install_shadowsplit() {
  cat >"$SHADOWTUN.new" <<'SHADOWTUN_EOF'
#!/usr/bin/env bash
# shadowsplit - the single Shadow Split command: interactive menu, or a
# pass-through to the scriptable backend (installed by install.sh).
#
#   shadowsplit              open the interactive menu
#   shadowsplit <command>    run a backend command, e.g. shadowsplit status
set -Euo pipefail

ETC=${SHADOW_ETC_DIR:-/etc/shadow-split}
ROLE_FILE=$ETC/role
TUNNELS=$ETC/tunnels
CTL=${SHADOW_CTL:-/usr/local/bin/shadowsplitctl}
VERSION=1.2.1

# Pass-through: `shadowsplit <anything>` runs the backend so every command lives
# under one name (status, check, diagnose, update, backup, restore, ...).
if [[ $# -gt 0 ]]; then exec "$CTL" "$@"; fi

if [[ $EUID -ne 0 ]]; then
  command -v sudo >/dev/null && exec sudo -- "$0" "$@"
  echo "shadowsplit: must run as root" >&2; exit 1
fi
[[ -r $ROLE_FILE ]] || { echo "shadowsplit: not installed (missing $ROLE_FILE)"; exit 1; }
ROLE=$(<"$ROLE_FILE")

if [[ -t 0 ]]; then TTY=/dev/stdin; elif { : </dev/tty; } 2>/dev/null; then TTY=/dev/tty
else echo "shadowsplit needs a terminal; run 'shadowsplit <command>' for scripting" >&2; exit 1; fi

c_r=$'\e[38;5;39m'; c_c=$'\e[38;5;45m'; c_b=$'\e[1m'; c_g=$'\e[32m'; c_y=$'\e[33m'; c_d=$'\e[2m'; c_0=$'\e[0m'
[[ -t 1 ]] || { c_r=; c_c=; c_b=; c_g=; c_y=; c_d=; c_0=; }

ask()   { local p=$1 v=""; printf '%s' "$p" >&2; read -r v <"$TTY" || true; printf '%s' "$v"; }
pause() { printf '\n%sEnter to continue%s ' "$c_d" "$c_0" >&2; read -r _ <"$TTY" || true; }
item()  { printf '  %s%2s)%s %s%-15s%s %s%s%s\n' "$c_c" "$1" "$c_0" "$c_b" "$2" "$c_0" "$c_d" "${3:-}" "$c_0"; }
names() { echo main; local f; for f in "$TUNNELS"/*.toml; do [[ -e $f ]] && basename "$f" .toml; done; return 0; }
active(){ systemctl is-active "shadow-split-$ROLE${1:+@$1}.service" 2>/dev/null || true; }
unit_of(){ [[ $1 == main ]] && echo "shadow-split-$ROLE.service" || echo "shadow-split-$ROLE@$1.service"; }
cfgval(){ "$CTL" -t "$1" config 2>/dev/null | sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" | head -n1 | tr -d '"'; }
panel_url() { command -v python3 >/dev/null && python3 /usr/local/lib/shadow-split/shadow-panel.py admin info 2>/dev/null || true; }

banner() {
  local hi=$'\e[38;5;39m' lo=$'\e[38;5;24m' z=$'\e[0m'
  local cols; cols=$(tput cols 2>/dev/null || echo "${COLUMNS:-80}")
  if (( cols >= 84 )); then
    # ANSI-Shadow "SHADOW TUN": solid blocks in bright blue, the ╔╗╚╝║═ shadow
    # edges in a dim blue for depth. The art is pre-tagged with ASCII tokens
    # (@H@ block, @S@ shadow, @Z@ reset) so colouring is a locale-safe ASCII
    # substitution - a UTF-8 character class in sed would split the multibyte
    # blocks in a C locale. No colour (not a TTY): the tokens are just removed.
    local sub
    if [[ -t 1 ]]; then sub="s/@H@/${hi}/g; s/@S@/${lo}/g; s/@Z@/${z}/g"
    else sub="s/@[HSZ]@//g"; fi
    sed "$sub" <<'ART'
 @H@███████@Z@@S@╗@Z@@H@██@Z@@S@╗@Z@  @H@██@Z@@S@╗@Z@ @H@█████@Z@@S@╗@Z@ @H@██████@Z@@S@╗@Z@  @H@██████@Z@@S@╗@Z@ @H@██@Z@@S@╗@Z@    @H@██@Z@@S@╗@Z@   @H@████████@Z@@S@╗@Z@@H@██@Z@@S@╗@Z@   @H@██@Z@@S@╗@Z@@H@███@Z@@S@╗@Z@   @H@██@Z@@S@╗@Z@
 @H@██@Z@@S@╔════╝@Z@@H@██@Z@@S@║@Z@  @H@██@Z@@S@║@Z@@H@██@Z@@S@╔══@Z@@H@██@Z@@S@╗@Z@@H@██@Z@@S@╔══@Z@@H@██@Z@@S@╗@Z@@H@██@Z@@S@╔═══@Z@@H@██@Z@@S@╗@Z@@H@██@Z@@S@║@Z@    @H@██@Z@@S@║@Z@   @S@╚══@Z@@H@██@Z@@S@╔══╝@Z@@H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@@H@████@Z@@S@╗@Z@  @H@██@Z@@S@║@Z@
 @H@███████@Z@@S@╗@Z@@H@███████@Z@@S@║@Z@@H@███████@Z@@S@║@Z@@H@██@Z@@S@║@Z@  @H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@ @H@█@Z@@S@╗@Z@ @H@██@Z@@S@║@Z@      @H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@@H@██@Z@@S@╔@Z@@H@██@Z@@S@╗@Z@ @H@██@Z@@S@║@Z@
 @S@╚════@Z@@H@██@Z@@S@║@Z@@H@██@Z@@S@╔══@Z@@H@██@Z@@S@║@Z@@H@██@Z@@S@╔══@Z@@H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@  @H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@@H@███@Z@@S@╗@Z@@H@██@Z@@S@║@Z@      @H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@   @H@██@Z@@S@║@Z@@H@██@Z@@S@║╚@Z@@H@██@Z@@S@╗@Z@@H@██@Z@@S@║@Z@
 @H@███████@Z@@S@║@Z@@H@██@Z@@S@║@Z@  @H@██@Z@@S@║@Z@@H@██@Z@@S@║@Z@  @H@██@Z@@S@║@Z@@H@██████@Z@@S@╔╝╚@Z@@H@██████@Z@@S@╔╝╚@Z@@H@███@Z@@S@╔@Z@@H@███@Z@@S@╔╝@Z@      @H@██@Z@@S@║@Z@   @S@╚@Z@@H@██████@Z@@S@╔╝@Z@@H@██@Z@@S@║@Z@ @S@╚@Z@@H@████@Z@@S@║@Z@
 @S@╚══════╝╚═╝@Z@  @S@╚═╝╚═╝@Z@  @S@╚═╝╚═════╝@Z@  @S@╚═════╝@Z@  @S@╚══╝╚══╝@Z@       @S@╚═╝@Z@    @S@╚═════╝@Z@ @S@╚═╝@Z@  @S@╚═══╝@Z@
ART
  else
    printf '%s  SHADOW SPLIT%s\n' "$c_b$c_r" "$c_0"
  fi
  printf '   %sShadow Split%s  %sv%s%s   role: %s%s%s\n' "$c_b" "$c_0" "$c_r" "$VERSION" "$c_0" "$c_g" "$ROLE" "$c_0"
  printf '   %sGitHub: https://github.com/primeshock/shadow-split%s\n' "$c_d" "$c_0"
  local url; url=$(panel_url); [[ -n $url ]] && printf '   %spanel : %s%s\n' "$c_d" "$url" "$c_0"
  printf '  %s%s%s\n\n' "$c_d" "────────────────────────────────────────────────────────────────────────────────" "$c_0"
}

state_tag() { local s=$1 col=$c_y; [[ $s == active ]] && col=$c_g; [[ $s == failed ]] && col=$c_r; printf '%s%s%s' "$col" "${s:-unknown}" "$c_0"; }

edit_fields() { # edit_fields <tunnel>
  local t=$1
  while :; do
    clear 2>/dev/null || true
    printf '%sEdit config%s — %s%s%s\n\n' "$c_b" "$c_0" "$c_c" "$t" "$c_0"
    local fields=(transport "${FIELDS_COMMON[@]}"); [[ $ROLE == client ]] && fields+=(socks5_port)
    local cur i=1
    for f in "${fields[@]}"; do
      cur=$(cfgval "$t" "$f")
      printf '  %s%2d)%s %-16s %s%s%s\n' "$c_c" "$i" "$c_0" "$f" "$c_d" "$cur" "$c_0"; ((i++))
    done
    printf '   %s0)%s back\n' "$c_c" "$c_0"
    local sel; sel=$(ask "pick a field to edit: ")
    [[ $sel == 0 || -z $sel ]] && return 0
    [[ $sel =~ ^[0-9]+$ ]] || continue
    local idx=$((sel-1))
    [[ $idx -ge 0 && $idx -lt ${#fields[@]} ]] || continue
    local key=${fields[$idx]} val
    val=$(ask "new value for $key: ")
    [[ -z $val ]] && { echo "unchanged"; pause; continue; }
    if "$CTL" -t "$t" set "$key=$val"; then printf '%ssaved%s\n' "$c_g" "$c_0"; else printf '%srejected (see message above)%s\n' "$c_y" "$c_0"; fi
    pause
  done
}

FIELDS_COMMON=(real_ip peer_real_ip spoofed_ip peer_spoofed_ip spoofed_ip_pool allowed_peers \
               data_port icmp_id mtu initial_cwnd max_retries rto_min_ms interface pre_shared_key)

tunnel_menu() { # tunnel_menu <tunnel>
  local t=$1
  while :; do
    clear 2>/dev/null || true
    local st tp; st=$(active "$([[ $t == main ]] || echo "$t")"); tp=$(cfgval "$t" transport); tp=${tp:-spoof}
    printf '%sTunnel: %s%s\n' "$c_r" "$t" "$c_0"
    printf '   %s/%s  %s\n\n' "$ROLE" "$tp" "$(state_tag "$st")"
    printf '%sAction%s\n\n' "$c_r" "$c_0"
    item 1 Edit        "ports, transport, settings"
    item 2 Start
    item 3 Stop
    item 4 Restart
    item 5 "Live Log"  "Ctrl+C to return"
    item 6 "Setup Link" "builds the other end"
    item 7 "MTU test"  "recommend a tunnel mtu"
    item 8 Delete      "remove permanently"
    printf '\nEnter your choice (%s0 to go back%s): ' "$c_c" "$c_0"
    local ch; read -r ch <"$TTY" || true
    case "$ch" in
      1) edit_fields "$t" ;;
      2) "$CTL" -t "$t" start || true; pause ;;
      3) "$CTL" -t "$t" stop || true; pause ;;
      4) "$CTL" -t "$t" restart || true; pause ;;
      5) ( "$CTL" -t "$t" logs -f ) || true ;;
      6) echo "pre-shared key:"; "$CTL" -t "$t" token; echo; echo "setup link for the other end:"; "$CTL" -t "$t" link; pause ;;
      7) "$CTL" -t "$t" mtu || true; pause ;;
      8) if [[ $t == main ]]; then echo "the main tunnel cannot be deleted here"; pause
         elif [[ "$(ask "type the name '$t' to confirm delete: ")" == "$t" ]]; then
           systemctl disable --now "$(unit_of "$t")" 2>/dev/null; rm -f "$TUNNELS/$t.toml"; systemctl reset-failed "$(unit_of "$t")" 2>/dev/null
           printf '%sdeleted%s\n' "$c_g" "$c_0"; pause; return 0
         fi ;;
      0|"") return 0 ;;
    esac
  done
}

manage_tunnels() {
  while :; do
    clear 2>/dev/null || true
    printf '%sTunnels%s\n\n' "$c_r" "$c_0"
    local list=() i=1 n st tp
    while read -r n; do
      [[ -z $n ]] && continue
      st=$(active "$([[ $n == main ]] || echo "$n")"); tp=$(cfgval "$n" transport); tp=${tp:-spoof}
      printf '  %s%2d)%s %s%-16s%s %s%-6s%s %s\n' "$c_c" "$i" "$c_0" "$c_b" "$n" "$c_0" "$c_d" "$tp" "$c_0" "$(state_tag "$st")"
      list+=("$n"); ((i++))
    done < <(names)
    printf '   %s0)%s back\n' "$c_c" "$c_0"
    local sel; sel=$(ask "pick a tunnel: ")
    [[ $sel == 0 || -z $sel ]] && return 0
    [[ $sel =~ ^[0-9]+$ ]] || continue
    local idx=$((sel-1))
    [[ $idx -ge 0 && $idx -lt ${#list[@]} ]] && tunnel_menu "${list[$idx]}"
  done
}

panel_menu() {
  while :; do
    clear 2>/dev/null || true
    printf '%sWeb Panel%s   %s%s%s\n\n' "$c_r" "$c_0" "$c_d" "$(panel_url)" "$c_0"
    item 1 "Info / URL"
    item 2 "Reset password"
    item 3 "Watchdog"       "off 30m 1h 6h 12h 24h"
    item 4 "Bind address"
    item 5 "Port"
    item 6 "TLS on/off"
    item 7 "Start"
    item 8 "Stop"
    item 9 "Restart"
    printf '\nEnter your choice (%s0 to go back%s): ' "$c_c" "$c_0"
    local ch; read -r ch <"$TTY" || true
    case "$ch" in
      1) "$CTL" panel info; pause ;;
      2) "$CTL" panel passwd; pause ;;
      3) "$CTL" watchdog "$(ask 'watchdog: ')" || true; pause ;;
      4) "$CTL" panel bind "$(ask 'bind IP (e.g. 0.0.0.0): ')" || true; pause ;;
      5) "$CTL" panel port "$(ask 'port: ')" || true; pause ;;
      6) "$CTL" panel tls "$(ask 'tls on|off: ')" || true; pause ;;
      7) "$CTL" panel start || true; pause ;;
      8) "$CTL" panel stop || true; pause ;;
      9) "$CTL" panel restart || true; pause ;;
      0|"") return 0 ;;
    esac
  done
}

backup_menu() {
  clear 2>/dev/null || true
  printf '%sBackup & Restore%s\n\n' "$c_r" "$c_0"
  item 1 "Backup now"   "write a .tar.gz of all settings"
  item 2 "Restore"      "from a backup file"
  printf '\nEnter your choice (%s0 to go back%s): ' "$c_c" "$c_0"
  local ch; read -r ch <"$TTY" || true
  case "$ch" in
    1) echo "backup written to: $("$CTL" backup)"; pause ;;
    2) local f; f=$(ask "path to backup .tar.gz: "); [[ -n $f ]] && { "$CTL" restore "$f" || true; }; pause ;;
  esac
}

main_menu() {
  while :; do
    clear 2>/dev/null || true
    banner
    item 1 "Manage"        "tunnels, status, edit, start/stop, delete"
    item 2 "Connection Test" "diagnose the whole tunnel path"
    item 3 "Web Panel"     "link, login code, port"
    item 4 "Health & Logs" "service health and live logs"
    item 5 "Setup Link"    "build / import the other end"
    item 6 "Backup"        "backup & restore all settings"
    item 7 "Update"        "rebuild, keep config, auto-rollback"
    item 8 "Uninstall"     "remove everything"
    item 0 "Exit"
    printf '\nSelect an option: '
    local ch; read -r ch <"$TTY" || true
    case "$ch" in
      1) manage_tunnels ;;
      2) "$CTL" diagnose || true; local l; l=$(ask "paste the peer's shadowsplit:// link for a 2-sided check (or Enter to skip): "); [[ -n $l ]] && { "$CTL" diagnose --link "$l" || true; }; pause ;;
      3) panel_menu ;;
      4) "$CTL" status || true; echo; "$CTL" check || true; echo; if [[ "$(ask 'follow live logs? [y/N] ')" =~ ^[Yy] ]]; then ( "$CTL" logs -f ) || true; fi ;;
      5) echo "pre-shared key:"; "$CTL" token; echo; echo "setup link for the OTHER end (paste it there):"; "$CTL" link; echo; printf '%sto import a link into THIS node, use the web panel: Tunnels -> Import link%s\n' "$c_d" "$c_0"; pause ;;
      6) backup_menu ;;
      7) "$CTL" update || true; pause ;;
      8) if [[ "$(ask 'really uninstall everything? type YES: ')" == YES ]]; then
           local rc=0
           "$CTL" uninstall -y || rc=$?
           if (( rc == 0 )); then pause; exit 0; fi            # everything is gone: leave the menu
           echo "uninstall failed (exit $rc): run 'shadowsplit uninstall --dry-run' to see what it would remove, or send the output above" >&2
         else echo "cancelled"; fi; pause ;;
      0|q|"") clear 2>/dev/null || true; exit 0 ;;
    esac
  done
}

main_menu
SHADOWTUN_EOF
  chmod 0755 "$SHADOWTUN.new"; chown root:root "$SHADOWTUN.new"; mv -f "$SHADOWTUN.new" "$SHADOWTUN"
  ok "Installed $SHADOWTUN"
}

install_panel_files() {
  install -d -m 0755 -o root -g root "$LIB_DIR"
  cat >"$PANEL_PY.new" <<'SHADOW_PANEL_PY_EOF'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Shadow Split web panel, monitor and CLI helpers (Python standard library only).

  shadow-panel.py panel          web panel (runs as root, hardened by systemd)
  shadow-panel.py monitor        metrics + log sampler (runs as the shadow-split user)
  shadow-panel.py monitor-view   live terminal dashboard           (shadowsplit monitor)
  shadow-panel.py log-view [lvl] colourised live log follow        (shadowsplit monitor logs)
  shadow-panel.py admin ...      panel.json maintenance            (shadowsplit panel ...)

Facts about the upstream binary this relies on (from its source):
  * one config file + one process = one "tunnel instance"; role is client OR server
  * it exposes no API or metrics, so everything here is derived from systemd,
    /proc, `ss` and journald (env_logger lines such as "tunnel 3 established")
  * the SOCKS5 reply is sent after the SYN/SYN-ACK handshake with the server, so a
    SOCKS CONNECT measures the real tunnel round trip
  * pre_shared_key authenticates every packet (HMAC-SHA256); both sides must
    share the identical key, or authentication fails and packets are dropped
  * interface is bound to the raw sockets (SO_BINDTODEVICE)
"""
import argparse
import base64
import fcntl
import glob
import grp
import gzip
import hashlib
import html as _html
import hmac
import io
import ipaddress
import json
import os
import pwd
import re
import secrets
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from collections import defaultdict, deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse
import urllib.request
import urllib.error

# --------------------------------------------------------------------- paths --
ETC = os.environ.get("SHADOW_ETC_DIR", "/etc/shadow-split")
STATE = os.environ.get("SHADOW_STATE_DIR", "/var/lib/shadow-split")
RUN = os.environ.get("SHADOW_RUN_DIR", "/run/shadow-split")
UNIT_DIR = os.environ.get("SHADOW_UNIT_DIR", "/etc/systemd/system")
SYSTEMCTL = os.environ.get("SHADOW_SYSTEMCTL", "systemctl")
JOURNALCTL = os.environ.get("SHADOW_JOURNALCTL", "journalctl")
SS = os.environ.get("SHADOW_SS", "ss")
IPCMD = os.environ.get("SHADOW_IP", "ip")
CTL = os.environ.get("SHADOW_CTL", "/usr/local/bin/shadowsplitctl")
CORE_BIN_DIR = os.environ.get("SHADOW_BIN_DIR", "/usr/local/bin")
LIB_DIR = os.environ.get("SHADOW_LIB_DIR", "/usr/local/lib/shadow-split")
SVC_USER = "shadow-split"
# Running release of THIS panel code. Must match SHADOW_RELEASE in the bash
# installer above; both are bumped together on every install.sh change. This is
# the version actually executing now (not what build-info last recorded), so the
# Update tab can show whether a restart picked up new panel code.
PANEL_VERSION = "1.2.2"

# Ensure the integrated `bridge/` package is importable whether installed in
# /usr/local/lib/shadow-split or loaded from a repo checkout / test sandbox.
for _cand_lib in (
    LIB_DIR,
    os.path.dirname(os.path.abspath(__file__)),
    os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
):
    if _cand_lib and os.path.isdir(os.path.join(_cand_lib, "bridge")) and _cand_lib not in sys.path:
        sys.path.insert(0, _cand_lib)

CONF_MAIN = os.path.join(ETC, "config.toml")
TUNNELS = os.path.join(ETC, "tunnels")
ROLE_FILE = os.path.join(ETC, "role")
PSK_FILE = os.path.join(ETC, "psk")
BUILD_INFO = os.path.join(ETC, "build-info")
WATCHDOG_FILE = os.path.join(ETC, "watchdog")
PANEL_JSON = os.path.join(ETC, "panel.json")
STATE_JSON = os.path.join(RUN, "state.json")
EVENTS_FILE = os.path.join(STATE, "monitor", "events.jsonl")
CURSOR_FILE = os.path.join(STATE, "monitor", "journal.cursor")
EVENTS_CLEAR_FILE = os.path.join(RUN, "events_clear")
TRAFFIC_FILE = os.path.join(STATE, "monitor", "traffic.json")


def core_stats_path(name):
    """Where the core writes its live statistics for instance `name`
    (SHADOW_STATS_FILE in the unit); read by the monitor instead of journald."""
    return os.path.join(RUN, "core-%s.json" % name)

SAMPLE_SEC = 5
HIST_LEN = 360
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,23}$")
HEX_RE = re.compile(r"^[0-9a-fA-F]{32,}$")


# --------------------------------------------------------------------- utils --
def run(cmd, timeout=15, inp=None):
    try:
        p = subprocess.run(cmd, input=inp, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout, p.stderr
    except FileNotFoundError:
        return 127, "", "command not found: %s" % cmd[0]
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"


def read_text(path, default=""):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return f.read()
    except OSError:
        return default


def atomic_write(path, data, mode=0o600, group=None, owner="root"):
    d = os.path.dirname(path)
    os.makedirs(d, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".tmp-", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(data)
        os.chmod(tmp, mode)
        try:
            uid = pwd.getpwnam(owner).pw_uid if owner else -1
            gid = grp.getgrnam(group).gr_gid if group else -1
            os.chown(tmp, uid, gid)
        except (KeyError, PermissionError):
            pass
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def gen_key():
    return secrets.token_hex(32)  # OS CSPRNG, 256 bit


def fingerprint(key):
    return hashlib.sha256(key.encode()).hexdigest()[:8]


def get_role():
    r = read_text(ROLE_FILE).strip()
    return r if r in ("client", "server") else None


# ---------------------------------------------------------------------- toml --
def parse_toml(text):
    """Flat key = value parser sufficient for Shadow Split's config (src/config.rs)."""
    d = {}
    for line in text.splitlines():
        s = line.strip()
        if not s or s.startswith("#") or s.startswith("["):
            continue
        if "=" not in s:
            continue
        k, v = s.split("=", 1)
        k, v = k.strip(), v.strip()
        if v.startswith("["):
            d[k] = re.findall(r'"([^"]*)"', v)
        elif v.startswith('"'):
            m = re.match(r'"([^"]*)"', v)
            d[k] = m.group(1) if m else v.strip('"')
        else:
            v = re.sub(r"\s*#.*$", "", v)
            try:
                if v.lower().startswith("0x"):
                    d[k] = int(v, 16)
                elif "." in v:
                    d[k] = float(v)
                else:
                    d[k] = int(v)
            except ValueError:
                d[k] = v
    return d


def toml_list(items):
    return "[" + ", ".join('"%s"' % i for i in items) + "]"


UPLINK_PORT = 8443
UPLINK_PROXY = "127.0.0.1:10808"


def _truthy(v):
    return v is True or str(v).strip().lower() in ("1", "true", "yes", "on")


def render_config(role, c, note):
    lines = [
        "# Managed by the Shadow Split panel/installer - role: %s" % role,
        "# %s" % note,
        'transport = "%s"' % c.get("transport", "spoof"),
        'real_ip = "%s"' % c["real_ip"],
        'peer_real_ip = "%s"' % c["peer_real_ip"],
        'spoofed_ip = "%s"' % c["spoofed_ip"],
        'peer_spoofed_ip = "%s"' % c["peer_spoofed_ip"],
        "spoofed_ip_pool = %s" % toml_list(c["spoofed_ip_pool"]),
        "data_port = %d" % c["data_port"],
        "icmp_id = %d" % c["icmp_id"],
        'pre_shared_key = "%s"' % c["pre_shared_key"],
        "allowed_peers = %s" % toml_list(c["allowed_peers"]),
        "tunnel_count = %d" % c["tunnel_count"],
        "mtu = %d" % c["mtu"],
        "initial_cwnd = %s" % ("%.1f" % c["initial_cwnd"]),
        "max_retries = %d" % c["max_retries"],
        "rto_min_ms = %d" % c["rto_min_ms"],
        'auto_restart = "%s"' % c.get("auto_restart", "on-failure"),
        "restart_sec = %d" % (c.get("restart_sec") or 5),
        'interface = "%s"' % c["interface"],
    ]
    if c.get("reorder_tolerance_ms"):
        # written only when set, so configs for cores without the knob stay unchanged
        lines.append("reorder_tolerance_ms = %d" % c["reorder_tolerance_ms"])
    if c.get("loss_decrease_pct") and c["loss_decrease_pct"] != 50:
        lines.append("loss_decrease_pct = %d" % c["loss_decrease_pct"])     # only when changed: older cores never see it
    if c.get("periodic_restart_h"):
        lines.append("periodic_restart_h = %d" % c["periodic_restart_h"])
    # Split uplink keys are written only when used or customised, so a direct-mode
    # config stays byte-identical to the original panel's.
    if role == "client" and (c.get("uplink_mode") == "split" or c.get("uplink_port", UPLINK_PORT) != UPLINK_PORT
                             or c.get("uplink_proxy", UPLINK_PROXY) != UPLINK_PROXY or c.get("uplink_proxy_user")):
        lines += ['uplink_mode = "%s"' % c.get("uplink_mode", "direct"), "uplink_port = %d" % c.get("uplink_port", UPLINK_PORT),
                  'uplink_proxy = "%s"' % c.get("uplink_proxy", UPLINK_PROXY), "uplink_conns = %d" % c.get("uplink_conns", 2)]
        if c.get("uplink_ack_every", 1) != 1:
            lines.append("uplink_ack_every = %d" % c["uplink_ack_every"])
        if c.get("uplink_proxy_user"):
            lines += ['uplink_proxy_user = "%s"' % c["uplink_proxy_user"], 'uplink_proxy_pass = "%s"' % c.get("uplink_proxy_pass", "")]
    if role == "server" and (_truthy(c.get("uplink_listen")) or c.get("uplink_port", UPLINK_PORT) != UPLINK_PORT):
        lines += ["uplink_listen = %s" % ("true" if _truthy(c.get("uplink_listen")) else "false"),
                  "uplink_port = %d" % c.get("uplink_port", UPLINK_PORT)]
    # Reverse SOCKS5 (foreign -> Iran): written only when used, so other configs stay byte-identical.
    if role == "server" and c.get("reverse_socks_listen"):
        lines.append('reverse_socks_listen = "%s"' % c["reverse_socks_listen"])
        if c.get("reverse_socks_user"):
            lines += ['reverse_socks_user = "%s"' % c["reverse_socks_user"], 'reverse_socks_pass = "%s"' % c.get("reverse_socks_pass", "")]
        if _truthy(c.get("reverse_socks_public")):
            lines.append("reverse_socks_public = true")
    if role == "client" and c.get("reverse_allow"):
        lines.append("reverse_allow = %s" % toml_list(c["reverse_allow"]))
    if role == "client":
        lines.append("socks5_port = %d" % c["socks5_port"])
    return "\n".join(lines) + "\n"


# ----------------------------------------------------------------- instances --
class Inst(object):
    def __init__(self, name, role, path):
        self.name, self.role, self.path = name, role, path
        self.unit = ("shadow-split-%s.service" % role) if name == "main" else ("shadow-split-%s@%s.service" % (role, name))

    def cfg(self):
        return parse_toml(read_text(self.path))


def instances():
    r = get_role()
    out = []
    if not r:
        return out
    if os.path.exists(CONF_MAIN):
        out.append(Inst("main", r, CONF_MAIN))
    for p in sorted(glob.glob(os.path.join(TUNNELS, "*.toml"))):
        name = os.path.basename(p)[:-5]
        if NAME_RE.match(name) and name != "main":
            out.append(Inst(name, r, p))
    return out


def find_inst(name):
    for i in instances():
        if i.name == name:
            return i
    return None


def redact(cfg):
    c = dict(cfg)
    key = c.pop("pre_shared_key", "")
    c["has_proxy_pass"] = bool(c.pop("uplink_proxy_pass", ""))
    c["has_reverse_pass"] = bool(c.pop("reverse_socks_pass", ""))
    c["has_key"] = bool(key)
    c["key_fp"] = fingerprint(key) if key else ""
    return c


# --------------------------------------------------------------- validation --
def v_ip(s):
    try:
        ipaddress.IPv4Address(str(s).strip())
        return True
    except Exception:
        return False


def as_ip_list(v):
    if v is None:
        return [], None
    items = v if isinstance(v, list) else str(v).split(",")
    out = []
    for it in items:
        it = str(it).strip()
        if not it:
            continue
        if not v_ip(it):
            return None, "invalid IPv4 address: %s" % it
        if it not in out:
            out.append(it)
    return out, None


def as_int(v, lo, hi):
    try:
        if isinstance(v, str) and v.strip().lower().startswith("0x"):
            n = int(v.strip(), 16)
        else:
            n = int(str(v).strip())
    except (ValueError, TypeError):
        return None
    return n if lo <= n <= hi else None


def detect_ip():
    rc, out, _ = run([IPCMD, "-4", "route", "get", "1.1.1.1"])
    m = re.search(r" src (\d+\.\d+\.\d+\.\d+)", out or "")
    return m.group(1) if m else ""


def detect_iface(ip):
    rc, out, _ = run([IPCMD, "-4", "-o", "addr", "show"])
    for line in (out or "").splitlines():
        p = line.split()
        if len(p) >= 4 and p[3].split("/")[0] == ip:
            return p[1]
    return ""


def list_ifaces():
    rc, out, _ = run([IPCMD, "-o", "link", "show"])
    names = []
    for line in (out or "").splitlines():
        m = re.match(r"\d+:\s+([^:@\s]+)", line)
        if m and m.group(1) != "lo":
            names.append(m.group(1))
    return names


def port_listening(port, local_only=False):
    rc, out, _ = run([SS, "-H", "-ltn", "( sport = :%d )" % port])
    if not out.strip():
        return False
    if local_only:
        return any(l.split()[3:4] == ["127.0.0.1:%d" % port] for l in out.splitlines() if len(l.split()) >= 4)
    return True


def validate(role, data, self_name, current=None):
    """Validate/normalise tunnel fields. Returns (clean, errors)."""
    cur = current or {}
    errs = {}
    c = {}

    def pick(k, default=None):
        v = data.get(k)
        if v is None or (isinstance(v, str) and v.strip() == ""):
            return cur.get(k, default)
        return v

    tp = str(pick("transport", "spoof")).strip().lower()
    if tp not in ("spoof", "tcp"):
        errs["transport"] = 'must be "spoof" or "tcp"'
        tp = "spoof"
    c["transport"] = tp

    # spoofed addresses are required only in spoof mode
    req_ips = ["real_ip", "peer_real_ip"] + (["spoofed_ip", "peer_spoofed_ip"] if tp == "spoof" else [])
    for k in req_ips:
        v = pick(k)
        if v is None or not v_ip(v):
            errs[k] = "valid IPv4 address required"
        else:
            c[k] = str(v).strip()
    if tp == "tcp":
        for k in ("spoofed_ip", "peer_spoofed_ip"):
            v = pick(k)
            c[k] = str(v).strip() if (v and v_ip(v)) else "0.0.0.0"

    pool, e = as_ip_list(data["spoofed_ip_pool"] if "spoofed_ip_pool" in data else cur.get("spoofed_ip_pool", []))
    if e:
        errs["spoofed_ip_pool"] = e
    c["spoofed_ip_pool"] = pool or []
    peers, e = as_ip_list(data["allowed_peers"] if "allowed_peers" in data else cur.get("allowed_peers", []))
    if e:
        errs["allowed_peers"] = e
    c["allowed_peers"] = peers or []

    n = as_int(pick("data_port"), 1, 65535)
    if n is None:
        errs["data_port"] = "1-65535"
    c["data_port"] = n
    n = as_int(pick("icmp_id", 0 if tp == "tcp" else None), 0, 65535)
    if n is None:
        errs["icmp_id"] = "0-65535 (decimal or 0x...)"
    c["icmp_id"] = n
    n = as_int(pick("tunnel_count", 4), 1, 256)
    if n is None:
        errs["tunnel_count"] = "1-256"
    c["tunnel_count"] = n
    n = as_int(pick("mtu", 1380), 512, 1400)
    if n is None:
        errs["mtu"] = "512-1400"
    c["mtu"] = n
    try:
        w = float(pick("initial_cwnd", 10.0))
        if not (1 <= w <= 1000):
            raise ValueError
        c["initial_cwnd"] = w
    except (ValueError, TypeError):
        errs["initial_cwnd"] = "1-1000"
        c["initial_cwnd"] = None
    n = as_int(pick("max_retries", 8), 1, 100)
    if n is None:
        errs["max_retries"] = "1-100"
    c["max_retries"] = n
    n = as_int(pick("rto_min_ms", 200), 10, 60000)
    if n is None:
        errs["rto_min_ms"] = "10-60000"
    c["rto_min_ms"] = n
    n = as_int(pick("reorder_tolerance_ms", 0), 0, 1000)
    if n is None:
        errs["reorder_tolerance_ms"] = "0-1000"
    c["reorder_tolerance_ms"] = n
    n = as_int(pick("loss_decrease_pct", 50), 50, 90)
    if n is None:
        errs["loss_decrease_pct"] = "50-90"
    c["loss_decrease_pct"] = n or 50
    ar = str(pick("auto_restart", "on-failure")).strip().lower()
    if ar not in ("no", "on-failure", "always"):
        errs["auto_restart"] = "no, on-failure or always"
        ar = "on-failure"
    c["auto_restart"] = ar
    n = as_int(pick("restart_sec", 5), 1, 3600)
    if n is None:
        errs["restart_sec"] = "1-3600"
    c["restart_sec"] = n
    n = as_int(pick("periodic_restart_h", 0) or 0, 0, 720)
    if n is None:
        errs["periodic_restart_h"] = "0-720 (hours, 0 = off)"
    c["periodic_restart_h"] = n or 0

    if role == "client":
        n = as_int(pick("socks5_port", 1080), 1024, 65535)
        if n is None:
            errs["socks5_port"] = "1024-65535 (binds 127.0.0.1)"
        c["socks5_port"] = n

    if tp == "tcp":
        raw_if = str(pick("interface", "")).strip()
        if raw_if and not re.match(r"^[A-Za-z0-9_.:-]{1,15}$", raw_if):
            errs["interface"] = "interface name must be 1-15 safe characters"
        c["interface"] = raw_if if not errs.get("interface") else ""
    else:
        iface = str(pick("interface", "auto")).strip() or "auto"
        if not re.match(r"^[A-Za-z0-9_.:-]{1,15}$", iface):
            errs["interface"] = "interface name or 'auto'"
        elif iface == "auto":
            if "real_ip" in c:
                iface = detect_iface(c["real_ip"])
                if not iface:
                    errs["interface"] = "auto-detect failed (no local interface carries %s); choose one" % c["real_ip"]
        c["interface"] = iface

    # --- split uplink: spoofed downlink + authenticated TCP uplink (via a SOCKS5 proxy) ---
    um = str(pick("uplink_mode", "direct")).strip().lower() if role == "client" else "direct"
    if um not in ("direct", "split"):
        errs["uplink_mode"] = 'must be "direct" or "split"'
        um = "direct"
    if um == "split" and tp != "spoof":
        errs["uplink_mode"] = "the split uplink needs the spoof transport"
    c["uplink_mode"] = um
    c["uplink_listen"] = _truthy(pick("uplink_listen", False)) if role == "server" else False
    n = as_int(pick("uplink_port", UPLINK_PORT), 1, 65535)
    if n is None:
        errs["uplink_port"] = "1-65535"
    c["uplink_port"] = n or UPLINK_PORT
    # an empty proxy is meaningful (plain TCP), so look at the raw value, not pick()
    px = data.get("uplink_proxy")
    px = str(cur.get("uplink_proxy", UPLINK_PROXY) if px is None else px).strip()
    px = re.sub(r"^(?:socks5h?|http)://", "", px, flags=re.I)
    pport = px.rsplit(":", 1)[1] if ":" in px else ""
    if um == "split":
        if px and not (re.match(r"^[A-Za-z0-9._-]{1,253}:\d{1,5}$", px) and 1 <= int(pport) <= 65535):
            errs["uplink_proxy"] = "host:port (e.g. 127.0.0.1:10808), or empty for a plain TCP uplink"
    elif px and not (re.match(r"^[A-Za-z0-9._-]{1,253}:\d{1,5}$", px) and 1 <= int(pport) <= 65535):
        px = ""
    c["uplink_proxy"] = px
    pu = data.get("uplink_proxy_user")
    pu = str(cur.get("uplink_proxy_user", "") if pu is None else pu).strip()
    pw = data.get("uplink_proxy_pass")
    clear_pw = _truthy(data.get("clear_proxy_pass"))
    if clear_pw:
        pw = ""
    else:
        pw = str(cur.get("uplink_proxy_pass", "")) if (pw is None or pw == "") else str(pw)
    if not pu:
        pw = ""
    if len(pu.encode("utf-8")) > 255 or len(pw.encode("utf-8")) > 255 or re.search(r'["\\\x00-\x1f\x7f]', pu + pw):
        errs["uplink_proxy_user"] = "at most 255 bytes, no quotes, backslashes or control characters"
    c["uplink_proxy_user"], c["uplink_proxy_pass"] = pu, pw
    n = as_int(pick("uplink_conns", 2), 1, 4)
    if n is None:
        errs["uplink_conns"] = "1-4"
    c["uplink_conns"] = n or 2
    n = as_int(pick("uplink_ack_every", 1), 1, 8)
    if n is None:
        errs["uplink_ack_every"] = "1-8"
    c["uplink_ack_every"] = n or 1
    if um == "split" and px and "uplink_proxy" not in errs and role == "client" and c.get("socks5_port"):
        ph = px.rsplit(":", 1)[0].lower()
        if int(pport) == c["socks5_port"] and ph in ("127.0.0.1", "localhost", "0.0.0.0", str(c.get("real_ip", ""))):
            errs["uplink_proxy"] = "this is the tunnel's own SOCKS5 port - the uplink would loop through itself"

    # --- reverse SOCKS5 (foreign -> Iran): a local SOCKS5 on the server side whose connections are dialed from the
    # Iran side, which only dials what its allowlist names.  Off unless filled in. ---
    if role == "server":
        rl = data.get("reverse_socks_listen")
        rl = str(cur.get("reverse_socks_listen", "") if rl is None else rl).strip()
        ru = data.get("reverse_socks_user")
        ru = str(cur.get("reverse_socks_user", "") if ru is None else ru).strip()
        rp = data.get("reverse_socks_pass")
        rp = str(cur.get("reverse_socks_pass", "")) if (rp is None or rp == "") else str(rp)
        if not ru:
            rp = ""
        rpub = _truthy(data["reverse_socks_public"]) if "reverse_socks_public" in data and data["reverse_socks_public"] not in (None, "") else _truthy(cur.get("reverse_socks_public", False))
        if len(ru.encode("utf-8")) > 255 or len(rp.encode("utf-8")) > 255 or re.search(r'["\\\x00-\x1f\x7f]', ru + rp):
            errs["reverse_socks_user"] = "at most 255 bytes, no quotes, backslashes or control characters"
        if rl:
            m = re.match(r"^(?:(\d{1,3}(?:\.\d{1,3}){3})|\[(::1)\]):(\d{1,5})$", rl)
            if not m or not 1 <= int(m.group(3)) <= 65535 or (m.group(1) and any(int(o) > 255 for o in m.group(1).split("."))):
                errs["reverse_socks_listen"] = "host:port of a local address, e.g. 127.0.0.1:1081"
            else:
                loop = bool(m.group(2)) or m.group(1).startswith("127.")
                if not loop and not rpub:
                    errs["reverse_socks_listen"] = "not a loopback address: enable 'allow a non-local address' and set a user / password"
                elif not loop and (not ru or not rp):
                    errs["reverse_socks_listen"] = "a proxy that is not on loopback needs both a user and password"
                lp = int(m.group(3))
                was = cur.get("reverse_socks_listen") == rl
                if not errs and not was and port_listening(lp):
                    errs["reverse_socks_listen"] = "TCP port %d is already in use" % lp
            if tp != "spoof":
                errs["reverse_socks_listen"] = "the reverse SOCKS5 needs the spoof transport"
        c["reverse_socks_listen"], c["reverse_socks_user"], c["reverse_socks_pass"], c["reverse_socks_public"] = rl, ru, rp, rpub
    if role == "client":
        ra = data["reverse_allow"] if "reverse_allow" in data and data["reverse_allow"] is not None else cur.get("reverse_allow", [])
        items = [x.strip() for x in re.split(r"[,\n]+", ra) if x.strip()] if isinstance(ra, str) else [str(x).strip() for x in (ra or []) if str(x).strip()]
        def _ra_ok(x):    # host:port, or a wildcard: "*", "*:port", "host:*"
            if x == "*":
                return True
            m = re.match(r"^(\*|[A-Za-z0-9._-]{1,253}):(\d{1,5}|\*)$", x)
            return bool(m) and (m.group(2) == "*" or 1 <= int(m.group(2)) <= 65535)
        bad = [x for x in items if not _ra_ok(x)]
        if bad:
            errs["reverse_allow"] = "host:port entries (comma or line separated), e.g. 127.0.0.1:8000, or * for every public destination - not: %s" % bad[0][:40]
        if items and tp != "spoof":
            errs["reverse_allow"] = "the reverse SOCKS5 needs the spoof transport"
        c["reverse_allow"] = list(dict.fromkeys(items))

    key = data.get("pre_shared_key")
    if key is None or str(key).strip() == "":
        key = cur.get("pre_shared_key") or gen_key()
    key = str(key).strip()
    if not HEX_RE.match(key):
        errs["pre_shared_key"] = "hex string, at least 32 characters"
    c["pre_shared_key"] = key

    if c.get("spoofed_ip_pool") and c.get("spoofed_ip") and c["spoofed_ip"] not in c["spoofed_ip_pool"]:
        c["_warn"] = ["spoofed IP is not in the pool: when a pool is set only pool addresses are used"]

    if not errs:
        fu = foreign_used()
        for k in ("data_port", "icmp_id", "socks5_port"):
            if k == "icmp_id" and (tp == "tcp" or c.get("icmp_id") == 0):
                continue
            if c.get(k) in fu[k] and c.get(k) != (cur or {}).get(k) and not (k == "socks5_port" and role != "client"):
                errs[k] = "%s %s is already used by another install (Shadow Spoof); pick a different one" % (k, c[k])   # upstream-compat
        if role == "server" and c.get("uplink_listen") and c.get("uplink_port") in fu["uplink_port"] and c.get("uplink_port") != (cur or {}).get("uplink_port"):
            errs["uplink_port"] = "uplink_port %s is already used by another install" % c["uplink_port"]
        for o in instances():
            if o.name == self_name:
                continue
            oc = o.cfg()
            same_icmp = (tp != "tcp" and oc.get("transport", "spoof") != "tcp" and c.get("icmp_id") and oc.get("icmp_id") == c["icmp_id"])
            if oc.get("peer_real_ip") == c["peer_real_ip"] and (
                    oc.get("data_port") == c["data_port"] or same_icmp):
                errs["data_port"] = "tunnel '%s' already uses this peer with the same data port or ICMP ID" % o.name
            if role == "client" and oc.get("socks5_port") == c["socks5_port"]:
                errs["socks5_port"] = "SOCKS5 port already used by tunnel '%s'" % o.name
            if role == "server" and c.get("uplink_listen") and _truthy(oc.get("uplink_listen")) and oc.get("uplink_port", UPLINK_PORT) == c["uplink_port"]:
                errs["uplink_port"] = "tunnel '%s' already listens for uplinks on this port" % o.name
        if role == "client" and "socks5_port" not in errs:
            same = cur.get("socks5_port") == c["socks5_port"]
            if not same and port_listening(c["socks5_port"]):
                errs["socks5_port"] = "port %d is already in use" % c["socks5_port"]
        if role == "server" and c.get("uplink_listen") and "uplink_port" not in errs:
            was = _truthy(cur.get("uplink_listen")) and cur.get("uplink_port", UPLINK_PORT) == c["uplink_port"]
            if not was and port_listening(c["uplink_port"]):
                errs["uplink_port"] = "TCP port %d is already in use" % c["uplink_port"]
    return c, errs


def peer_view(role, cfg):
    """Fields the opposite role needs to talk to this config (used for setup links)."""
    d = _peer_view(role, cfg)
    d["uplink_port"] = cfg.get("uplink_port", UPLINK_PORT)
    if role == "client" and cfg.get("uplink_mode") == "split":
        d["uplink_listen"] = True      # the server must accept the uplink; a direct client never turns it off
    return d


def _peer_view(role, cfg):
    allowed = cfg.get("allowed_peers", [])
    opp_pool = ([cfg["peer_spoofed_ip"]] + [a for a in allowed if a != cfg["peer_spoofed_ip"]]) if allowed else []
    return {
        "role": "server" if role == "client" else "client",
        "transport": cfg.get("transport", "spoof"),
        "real_ip": cfg["peer_real_ip"], "peer_real_ip": cfg["real_ip"],
        "spoofed_ip": cfg["peer_spoofed_ip"], "peer_spoofed_ip": cfg["spoofed_ip"],
        "spoofed_ip_pool": opp_pool, "allowed_peers": cfg.get("spoofed_ip_pool", []),
        "data_port": cfg["data_port"], "icmp_id": cfg["icmp_id"],
        "tunnel_count": cfg.get("tunnel_count", 4), "mtu": cfg.get("mtu", 1380),
        "initial_cwnd": cfg.get("initial_cwnd", 10.0), "pre_shared_key": cfg["pre_shared_key"],
    }


def make_link(name, role, cfg, extra=None):
    d = peer_view(role, cfg)
    d["v"] = 1
    d["name"] = name
    if extra:
        d.update(extra)
    raw = json.dumps(d, separators=(",", ":")).encode()
    return "shadowsplit://" + base64.urlsafe_b64encode(raw).decode().rstrip("=")


def parse_link(link):
    s = link.strip()
    for scheme in ("shadowsplit://",):
        if s.startswith(scheme):
            b = s[len(scheme):]
            break
    else:
        raise ValueError("not a shadowsplit:// link")
    b += "=" * (-len(b) % 4)
    d = json.loads(base64.urlsafe_b64decode(b.encode()))
    if d.get("v") != 1 or d.get("role") not in ("client", "server"):
        raise ValueError("unsupported link")
    return d


# ------------------------------------------------------------------- systemd --
PROPS = "Id,ActiveState,SubState,MainPID,NRestarts,ActiveEnterTimestampMonotonic,Result"


def systemd_show(units):
    if not units:
        return {}
    rc, out, _ = run([SYSTEMCTL, "show", "-p", PROPS] + list(units))
    res = {}
    for block in out.strip().split("\n\n"):
        d = {}
        for line in block.splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                d[k] = v
        if d.get("Id"):
            res[d["Id"]] = d
    return res


def uptime_sec():
    try:
        return float(read_text("/proc/uptime").split()[0])
    except (IndexError, ValueError):
        return 0.0


def unit_status(inst, props):
    p = props.get(inst.unit, {})
    active = p.get("ActiveState", "unknown")
    mono = int(p.get("ActiveEnterTimestampMonotonic", "0") or 0)
    since = max(0, uptime_sec() - mono / 1e6) if active == "active" and mono else 0
    return {
        "active": active, "sub": p.get("SubState", ""), "pid": int(p.get("MainPID", "0") or 0),
        "restarts": int(p.get("NRestarts", "0") or 0), "uptime": int(since), "result": p.get("Result", ""),
    }


def ctl(*args):
    return run([SYSTEMCTL] + list(args), timeout=40)


# ------------------------------------------------------------------ log parse --
LEVEL_RE = re.compile(r"\b(ERROR|WARN|INFO|DEBUG|TRACE)\b")
KINDS = [
    ("stats", re.compile(r"\bstats: tunnels=")),
    ("reload", re.compile(r"\breload: ")),
    ("connect", re.compile(r"SOCKS5 CONNECT")),
    ("forward", re.compile(r"forwarding to")),
    ("established", re.compile(r"tunnel \d+ established")),
    ("accepted", re.compile(r"tunnel \d+ accepted")),
    ("opened", re.compile(r"tunnel \d+ opened")),
    ("closed", re.compile(r"tunnel \d+ closed")),
    ("cc_timeout", re.compile(r"CC: timeout")),
    ("dup_acks", re.compile(r"dup-ACKs")),
    ("arq_drop", re.compile(r"exceeded max retries")),
    ("raw_error", re.compile(r"raw-send error|recvfrom")),
    ("session_error", re.compile(r"session error|handle_incoming|tick:")),
    ("start", re.compile(r"Shadow Split (client|server) starting")),
    ("listening", re.compile(r"SOCKS5 proxy listening")),
]
LEVEL_ORDER = {"TRACE": 0, "DEBUG": 1, "INFO": 2, "WARN": 3, "ERROR": 4}


def classify(msg, prio=6):
    m = LEVEL_RE.search(msg or "")
    if m:
        lvl = m.group(1)
    else:
        lvl = "ERROR" if prio <= 3 else ("WARN" if prio == 4 else "INFO")
    kind = ""
    for k, rx in KINDS:
        if rx.search(msg or ""):
            kind = k
            break
    return lvl, kind


def journal_entry(line):
    try:
        j = json.loads(line)
    except ValueError:
        return None
    msg = j.get("MESSAGE", "")
    if isinstance(msg, list):
        msg = bytes(msg).decode("utf-8", "replace")
    try:
        ts = int(j.get("__REALTIME_TIMESTAMP", "0")) / 1e6
    except ValueError:
        ts = 0
    try:
        prio = int(j.get("PRIORITY", 6))
    except ValueError:
        prio = 6
    unit = j.get("_SYSTEMD_UNIT", "")
    return ts, msg, prio, unit


def journal_cursor(line):
    """The journal position (__CURSOR) of one `-o json` line, or ''."""
    try:
        return str(json.loads(line).get("__CURSOR", "") or "")
    except (ValueError, AttributeError):
        return ""


def unit_to_name(unit):
    m = re.match(r"^shadow-split-(?:client|server)(?:@(.+))?\.service$", unit or "")
    if not m:
        return None
    return m.group(1) or "main"


def read_logs(inst, n=300, level=None, query=None, since=None):
    n = max(1, min(int(n), 2000))
    args = [JOURNALCTL, "-u", inst.unit, "-n", str(n), "--no-pager", "-q", "-o", "json"]
    if since:
        args += ["--since", "@%d" % int(since)]
    rc, out, err = run(args, timeout=20)
    rows = []
    minlvl = LEVEL_ORDER.get((level or "").upper(), 0) if level else 0
    q = (query or "").lower()
    for line in out.splitlines():
        e = journal_entry(line)
        if not e:
            continue
        ts, msg, prio, _ = e
        lvl, _k = classify(msg, prio)
        if LEVEL_ORDER[lvl] < minlvl:
            continue
        if q and q not in msg.lower():
            continue
        rows.append({"ts": ts, "level": lvl, "msg": msg})
    return rows


# -------------------------------------------------------------------- monitor --
def _hist():
    return {k: deque(maxlen=HIST_LEN) for k in ("cpu", "rss", "conns", "rx", "tx", "warn", "err", "retx", "srtt")}


STATS_RE = re.compile(r"\bstats: (tunnels=.*)$")


def parse_stats_line(msg):
    """Parse a core `stats:` line into numbers; None if it isn't one.  The
    retransmission rate is a loss proxy: real loss and spurious retransmits
    (RTO tighter than the path's jitter) both raise it."""
    m = STATS_RE.search(msg or "")
    if not m:
        return None
    d = {}
    for part in m.group(1).split():
        k, _, v = part.partition("=")
        if not k or not v:
            continue
        if v == "-":
            d[k] = None
            continue
        try:
            d[k] = float(v) if "." in v else int(v)
        except ValueError:
            d[k] = v   # non-numeric fields (e.g. transport=spoof) stay as strings
    for k in ("tunnels", "sent", "retx_timeout", "retx_nack", "gave_up", "rto_min_ms", "max_retries"):
        if not isinstance(d.get(k), (int, float)):
            return None
    return finish_stats(d)


def finish_stats(d):
    """Add the derived retransmit fields to a parsed stats dict."""
    retx = (d.get("retx_timeout") or 0) + (d.get("retx_nack") or 0)
    d["retx"] = retx
    d["retx_pct"] = round(100.0 * retx / d["sent"], 2) if d.get("sent") else None
    return d


def read_core_file(name, now=None):
    """The core's own stats file for `name`, as the same dict parse_stats_line
    returns, or None if missing / unreadable / older than 60 s. Using a file the
    core writes removes the dependency on journald being readable by the monitor
    user (the reason one side of the panel used to stay blank)."""
    try:
        with open(core_stats_path(name), "r", encoding="utf-8") as f:
            d = json.loads(f.read())
    except (OSError, ValueError):
        return None
    if not isinstance(d, dict) or not isinstance(d.get("ts"), (int, float)):
        return None
    now = now or time.time()
    if now - d["ts"] > 60 or d["ts"] - now > 300:
        return None
    for k in ("tunnels", "sent", "retx_timeout", "retx_nack", "gave_up", "rto_min_ms", "max_retries"):
        if not isinstance(d.get(k), (int, float)):
            return None
    d["src"] = "file"
    return finish_stats(d)


# ------------------------------------------------------------ history store --
# The monitor keeps one line per minute (JSONL) for 7 days under STATE/monitor: per-tunnel
# RTT, retransmits, abandoned packets, payload bytes, sessions and whether the tunnel was up,
# plus whole-system CPU / memory / network.  The file is capped and pruned, survives restarts
# and ignores corrupt lines.  The panel reads it to draw the History page, the availability
# bar, uptime percentages and the list of incidents.
HISTORY_FILE = os.path.join(STATE, "monitor", "history.jsonl")
HISTORY_DAYS = 7
HISTORY_MAX_BYTES = 10_000_000


def _minute(ts):
    return int(ts // 60) * 60


class HistoryStore(object):
    """Accumulates samples into the current minute and appends one JSON line per finished minute."""

    def __init__(self, path=None, days=HISTORY_DAYS, max_bytes=HISTORY_MAX_BYTES):
        self.path = path or HISTORY_FILE
        self.days, self.max_bytes = days, max_bytes
        self.cur = None            # the minute being filled
        self.acc = {}              # tunnel -> accumulator
        self.sysacc = {}
        self.last_prune = 0.0

    def _roll(self, ts):
        m = _minute(ts)
        if self.cur is None:
            self.cur = m
        elif m > self.cur:
            self.flush()
            self.cur = m
        elif m < self.cur:
            return self.cur
        return m

    def add_gauge(self, name, ts, svc, est, conns, cpu, rss, restarts, handshake_fresh):
        """State sampled every cycle.  'up' = the unit runs AND the peer is actually reachable."""
        self._roll(ts)
        a = self.acc.setdefault(name, {})
        a["n"] = a.get("n", 0) + 1
        a["svc"] = a.get("svc", 0) + (1 if svc else 0)
        a["up"] = a.get("up", 0) + (1 if (svc and (est > 0 or handshake_fresh)) else 0)
        a["est"] = max(a.get("est", 0), est)
        a["conn"] = max(a.get("conn", 0), conns)
        a["cpu"] = a.get("cpu", 0.0) + (cpu or 0)
        a["rss"] = max(a.get("rss", 0), rss or 0)
        a["rst"] = restarts

    def add_counters(self, name, ts, d):
        """One core stats sample (each is ingested once): counters for the minute it belongs to."""
        self._roll(ts)
        a = self.acc.setdefault(name, {})
        a["sent"] = a.get("sent", 0) + int(d.get("sent") or 0)
        a["retx"] = a.get("retx", 0) + int(d.get("retx") or 0)
        a["gu"] = a.get("gu", 0) + int(d.get("gave_up") or 0)
        a["tx"] = a.get("tx", 0) + int(d.get("bytes_tx") or 0)
        a["rx"] = a.get("rx", 0) + int(d.get("bytes_rx") or 0)
        if isinstance(d.get("srtt_ms"), (int, float)):
            a["rtt_s"] = a.get("rtt_s", 0.0) + d["srtt_ms"]
            a["rtt_n"] = a.get("rtt_n", 0) + 1

    def add_system(self, ts, cpu, mem, load, rx, tx):
        self._roll(ts)
        s = self.sysacc
        s["n"] = s.get("n", 0) + 1
        for k, v in (("cpu", cpu), ("mem", mem), ("load", load), ("rx", rx), ("tx", tx)):
            s[k] = s.get(k, 0.0) + (v or 0)

    def tick(self, now):
        """Call every cycle: closes the minute when it is over, prunes now and then."""
        self._roll(now)
        if now - self.last_prune > 21600:
            self.last_prune = now
            self.prune(now)

    def flush(self):
        if self.cur is None or (not self.acc and not self.sysacc):
            self.acc, self.sysacc = {}, {}
            return
        tun = {}
        for name, a in self.acc.items():
            n = max(1, a.get("n", 0))
            row = {"n": a.get("n", 0), "up": a.get("up", 0), "svc": a.get("svc", 0), "est": a.get("est", 0),
                   "conn": a.get("conn", 0), "cpu": round(a.get("cpu", 0.0) / n, 1), "rss": a.get("rss", 0), "rst": a.get("rst", 0),
                   "sent": a.get("sent", 0), "retx": a.get("retx", 0), "gu": a.get("gu", 0), "tx": a.get("tx", 0), "rx": a.get("rx", 0)}
            if a.get("rtt_n"):
                row["rtt"] = round(a["rtt_s"] / a["rtt_n"], 1)
            tun[name] = row
        sysrow = {}
        if self.sysacc.get("n"):
            n = self.sysacc["n"]
            sysrow = {k: round(self.sysacc.get(k, 0.0) / n, 2) for k in ("cpu", "mem", "load", "rx", "tx")}
        line = json.dumps({"t": self.cur, "tun": tun, "sys": sysrow}, separators=(",", ":")) + "\n"
        self.acc, self.sysacc = {}, {}
        try:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            with open(self.path, "a", encoding="utf-8") as f:
                f.write(line)
        except OSError as e:
            sys.stderr.write("history not written: %s\n" % e)

    def prune(self, now):
        """Drop rows older than `days` and, if the file is still too big, the oldest ones."""
        lines = _history_lines(self.path)
        if not lines:
            return
        cut = now - self.days * 86400
        keep = []
        for ln in lines:
            try:
                if json.loads(ln).get("t", 0) >= cut:
                    keep.append(ln)
            except ValueError:
                continue                       # a corrupt line is dropped
        while keep and sum(len(x) + 1 for x in keep) > self.max_bytes:
            del keep[:max(1, len(keep) // 10)]
        if len(keep) != len(lines):
            try:
                atomic_write(self.path, "".join(x + "\n" for x in keep), 0o640, SVC_USER, None)
            except OSError as e:
                sys.stderr.write("history not pruned: %s\n" % e)


_HIST_CACHE = {"key": None, "ino": None, "size": 0, "rows": []}
_HIST_LOCK = threading.Lock()


def _history_lines(path):
    """The file's lines; undecodable bytes (a damaged file) never raise."""
    try:
        with open(path, "rb") as f:
            return f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return []


def history_load(path=None, now=None, days=HISTORY_DAYS):
    """Rows of the last `days` days, oldest first; corrupt lines are skipped.
    Uses incremental tail reads when lines are appended to avoid re-parsing the full file."""
    path = path or HISTORY_FILE
    now = now or time.time()
    try:
        st = os.stat(path)
    except OSError:
        return []
    key = (path, st.st_ino, st.st_mtime_ns, st.st_size)
    with _HIST_LOCK:
        if _HIST_CACHE.get("key") != key:
            # Fast path: file grew in-place (normal 1-minute monitor append).
            if (_HIST_CACHE.get("key") is not None and _HIST_CACHE["key"][0] == path
                    and _HIST_CACHE.get("ino") == st.st_ino and st.st_size > _HIST_CACHE.get("size", 0) > 0):
                try:
                    with open(path, "rb") as f:
                        f.seek(_HIST_CACHE["size"])
                        tail = f.read().decode("utf-8", "replace").splitlines()
                    rows = _HIST_CACHE["rows"]
                    for ln in tail:
                        try:
                            r = json.loads(ln)
                        except ValueError:
                            continue
                        if isinstance(r, dict) and isinstance(r.get("t"), (int, float)) and isinstance(r.get("tun"), dict):
                            rows.append(r)
                    # Trim rows older than retention window so RAM stays bounded.
                    keep_cut = now - (HISTORY_DAYS + 1) * 86400
                    if rows and rows[0]["t"] < keep_cut:
                        rows[:] = [r for r in rows if r["t"] >= keep_cut]
                    _HIST_CACHE.update(key=key, ino=st.st_ino, size=st.st_size)
                except OSError:
                    _HIST_CACHE["key"] = None
            if _HIST_CACHE.get("key") != key:
                rows = []
                for ln in _history_lines(path):
                    try:
                        r = json.loads(ln)
                    except ValueError:
                        continue
                    if isinstance(r, dict) and isinstance(r.get("t"), (int, float)) and isinstance(r.get("tun"), dict):
                        rows.append(r)
                rows.sort(key=lambda r: r["t"])
                _HIST_CACHE.update(key=key, ino=st.st_ino, size=st.st_size, rows=rows)
        cut = now - days * 86400
        return [r for r in _HIST_CACHE["rows"] if r["t"] >= cut]


def _is_up(row):
    return row.get("n", 0) > 0 and row.get("up", 0) / float(row["n"]) >= 0.5


def history_uptime(rows, name, since, now):
    """-> (uptime %, coverage %).  Only minutes the monitor actually recorded count; coverage says
    how much of the window that was (a monitor that was off leaves gaps, not downtime)."""
    mins = [r["tun"][name] for r in rows if r["t"] >= since and name in r["tun"]]
    span = max(60, now - since)
    if not mins:
        return None, 0.0
    up = sum(1 for m in mins if _is_up(m))
    return round(100.0 * up / len(mins), 2), round(min(100.0, 100.0 * len(mins) * 60 / span), 1)


def history_incidents(rows, name, since, now, min_minutes=2, gap_minutes=2):
    """Periods during which the tunnel was down (>= min_minutes), newest first, each with a probable cause."""
    series = [(r["t"], r["tun"][name]) for r in rows if r["t"] >= since and name in r["tun"]]
    out, cur = [], None
    for t, m in series:
        down = not _is_up(m)
        if down:
            if cur and t - cur["last"] <= (gap_minutes + 1) * 60:
                cur["last"] = t
                cur["rows"].append(m)
            else:
                if cur:
                    out.append(cur)
                cur = {"start": t, "last": t, "rows": [m], "before": [x for tt, x in series if t - 240 <= tt < t]}
        elif cur:
            out.append(cur)
            cur = None
    if cur:
        out.append(cur)
    res = []
    for c in out:
        mins = len(c["rows"])
        if mins < min_minutes:
            continue
        end = c["last"] + 60
        ongoing = now - end <= 150 and (series[-1][0] == c["last"])
        res.append({"start": c["start"], "end": None if ongoing else end,
                    "duration": int((now if ongoing else end) - c["start"]), "ongoing": ongoing,
                    "cause": history_cause(c["rows"], c["before"])})
    return list(reversed(res))


def history_cause(rows, before):
    """A short, honest guess from what was recorded around the outage."""
    svc = sum(r.get("svc", 0) for r in rows) / float(max(1, sum(r.get("n", 0) for r in rows)))
    if svc < 0.5:
        rst0 = (before[-1].get("rst") if before else None)
        rst1 = rows[-1].get("rst", 0)
        return "restarted" if (rst0 is not None and rst1 > rst0) else "service_stopped"
    sent = sum(r.get("sent", 0) for r in before)
    retx = sum(r.get("retx", 0) for r in before)
    if sent >= 200 and 100.0 * retx / sent >= 20:
        return "heavy_loss"
    if sum(r.get("est", 0) for r in rows) == 0:
        return "no_handshake"
    return "no_peer_packets"


def history_series(rows, name, since, now, points=180):
    """Downsample to <= `points` buckets: avg RTT, retransmit %, throughput (B/s), sessions, up share."""
    span = max(60, now - since)
    step = max(60, int(span / points) // 60 * 60 or 60)
    out = {"t": [], "rtt": [], "retx": [], "tx": [], "rx": [], "conns": [], "up": []}
    buckets = {}
    for r in rows:
        if r["t"] < since or name not in r["tun"]:
            continue
        b = since + int((r["t"] - since) // step) * step
        buckets.setdefault(b, []).append(r["tun"][name])
    for b in sorted(buckets):
        ms = buckets[b]
        rtts = [m["rtt"] for m in ms if isinstance(m.get("rtt"), (int, float))]
        sent, retx = sum(m.get("sent", 0) for m in ms), sum(m.get("retx", 0) for m in ms)
        secs = max(60, len(ms) * 60)
        out["t"].append(b)
        out["rtt"].append(round(sum(rtts) / len(rtts), 1) if rtts else None)
        out["retx"].append(round(100.0 * retx / sent, 2) if sent else None)
        out["tx"].append(round(sum(m.get("tx", 0) for m in ms) / float(secs), 1))
        out["rx"].append(round(sum(m.get("rx", 0) for m in ms) / float(secs), 1))
        out["conns"].append(max(m.get("conn", 0) for m in ms))
        out["up"].append(round(sum(1 for m in ms if _is_up(m)) / float(len(ms)), 2))
    return step, out


def history_bar(rows, name, since, now, segments=96):
    """Availability bar: per segment 'up' / 'down' / 'part' / 'none' (no data)."""
    seg = max(60.0, (now - since) / segments)
    res = []
    for i in range(segments):
        a, b = since + i * seg, since + (i + 1) * seg
        ms = [r["tun"][name] for r in rows if a <= r["t"] < b and name in r["tun"]]
        if not ms:
            res.append("none")
            continue
        ups = sum(1 for m in ms if _is_up(m))
        res.append("up" if ups == len(ms) else "down" if ups == 0 else "part")
    return res


HISTORY_RANGES = {"1h": 3600, "6h": 6 * 3600, "12h": 12 * 3600, "24h": 86400, "72h": 3 * 86400, "7d": 7 * 86400}


def api_history(req):
    q = getattr(req, "query", {}) or {}
    names = [i.name for i in instances()]
    name = str((q.get("name") or [""])[0]) or (names[0] if names else "")
    rng = str((q.get("range") or ["24h"])[0])
    if rng not in HISTORY_RANGES:
        raise ApiError(400, "range must be one of: 1h, 6h, 12h, 24h, 72h, 7d")
    now = time.time()
    rows = history_load(now=now)
    since = now - HISTORY_RANGES[rng]
    step, series = history_series(rows, name, since, now)
    u24, c24 = history_uptime(rows, name, now - 86400, now)
    u7, c7 = history_uptime(rows, name, now - 7 * 86400, now)
    system = {"t": [], "cpu": [], "mem": [], "rx": [], "tx": []}
    for r in rows:
        if r["t"] >= since and r.get("sys"):
            system["t"].append(r["t"])
            for k in ("cpu", "mem", "rx", "tx"):
                system[k].append(r["sys"].get(k))
    return {"name": name, "names": names, "range": rng, "step": step, "series": series, "system": system,
            "bar": history_bar(rows, name, since, now), "bar_from": since, "bar_to": now,
            "uptime": {"24h": u24, "24h_coverage": c24, "7d": u7, "7d_coverage": c7},
            "incidents": history_incidents(rows, name, now - 7 * 86400, now)[:50], "now": now}


class Monitor(object):
    def __init__(self):
        self.hist = {}
        self.sys_hist = {"cpu": deque(maxlen=HIST_LEN), "mem": deque(maxlen=HIST_LEN), "load": deque(maxlen=HIST_LEN)}
        self.prev_cpu = {}
        self.prev_sys = None
        self.prev_net = {}
        self.prev_state = {}
        self.window = deque()
        self.totals = defaultdict(lambda: defaultdict(int))
        self.last_est = {}
        self.last_twoway = {}
        self.syn_stalled = {}
        self.throttle = {}
        self.suppressed = defaultdict(int)
        self.iface_cache = {}
        self.listen_alerted = set()
        self.listen_miss = defaultdict(int)
        self.events = deque(maxlen=200)
        self.throttle_win = {}
        self.clear_seen = 0.0
        self.arq = {}
        self.jhealth = {}
        self.last_log = {}
        self.last_sample = {}    # name -> ts of the last stats sample ingested
        self.file_seen = {}      # name -> time a fresh core stats file was last read
        self.prev_tot = {}       # name -> (ts, tot_tx, tot_rx) from the core file
        self.rate = {}           # name -> {"tx": B/s, "rx": B/s} of the latest sample
        self.life = {}           # name -> {"tx": bytes, "rx": bytes}, persisted
        self.life_saved = 0.0
        self.history = HistoryStore()
        try:
            for k, v in (json.loads(read_text(TRAFFIC_FILE) or "{}") or {}).items():
                if isinstance(v, dict):
                    self.life[k] = {"tx": int(v.get("tx", 0)), "rx": int(v.get("rx", 0))}
        except (ValueError, TypeError):
            self.life = {}
        self.net_hist = {"rx": deque(maxlen=HIST_LEN), "tx": deque(maxlen=HIST_LEN)}
        self.arq_samples = defaultdict(lambda: deque(maxlen=90))
        self.clk = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
        os.makedirs(os.path.dirname(EVENTS_FILE), exist_ok=True)
        for line in read_text(EVENTS_FILE).splitlines()[-200:]:
            try:
                self.events.append(json.loads(line))
            except ValueError:
                pass

    # -- events
    def event(self, inst, level, msg, key=None):
        """Record an event. `key`, when given, dedupes repeats: a burst within
        the current window is collapsed into one line with a "+N similar"
        suffix. A chronically-repeating key (the same failure firing over and
        over, e.g. a downstream connect that keeps failing) backs its window
        off up to 10 minutes instead of resurfacing every 30s forever; a key
        that goes quiet for a full window resets back to the 30s baseline."""
        now = time.time()
        if key:
            last = self.throttle.get(key, 0)
            win = self.throttle_win.get(key, 30)
            if now - last < win:
                self.suppressed[key] += 1
                return
            self.throttle[key] = now
            extra = self.suppressed.pop(key, 0)
            if extra:
                win_txt = "%dm" % round(win / 60) if win >= 60 else "%ds" % int(win)
                msg += " (+%d similar in the last %s)" % (extra, win_txt)
                self.throttle_win[key] = min(win * 4, 600)
            else:
                self.throttle_win[key] = 30
        ev = {"ts": now, "inst": inst, "level": level, "msg": msg}
        self.events.append(ev)
        try:
            if os.path.exists(EVENTS_FILE) and os.path.getsize(EVENTS_FILE) > 1_000_000:
                keep = read_text(EVENTS_FILE).splitlines()[-300:]
                atomic_write(EVENTS_FILE, "\n".join(keep) + "\n", 0o640, SVC_USER, None)
            with open(EVENTS_FILE, "a", encoding="utf-8") as f:
                f.write(json.dumps(ev) + "\n")
        except OSError:
            pass

    # -- system metrics
    def sys_metrics(self):
        s = {}
        try:
            parts = [int(x) for x in read_text("/proc/stat").splitlines()[0].split()[1:9]]
            idle, total = parts[3] + parts[4], sum(parts)
            if self.prev_sys:
                di, dt = idle - self.prev_sys[0], total - self.prev_sys[1]
                s["cpu"] = round(100.0 * (1 - di / dt), 1) if dt > 0 else 0.0
            else:
                s["cpu"] = 0.0
            self.prev_sys = (idle, total)
        except (ValueError, IndexError):
            s["cpu"] = 0.0
        mem = {}
        for line in read_text("/proc/meminfo").splitlines():
            k, _, v = line.partition(":")
            mem[k] = int(v.split()[0]) * 1024 if v.split() else 0
        tot = mem.get("MemTotal", 0)
        s["mem_total"], s["mem_used"] = tot, max(0, tot - mem.get("MemAvailable", 0))
        try:
            st = os.statvfs("/")
            s["disk_total"], s["disk_used"] = st.f_blocks * st.f_frsize, (st.f_blocks - st.f_bfree) * st.f_frsize
        except OSError:
            s["disk_total"] = s["disk_used"] = 0
        try:
            s["load"] = [float(x) for x in read_text("/proc/loadavg").split()[:3]]
        except ValueError:
            s["load"] = []
        if len(s["load"]) != 3:
            # unreadable / short file: report zeros rather than crash the cycle
            # (a missing load value must never stop every other metric)
            try:
                s["load"] = list(os.getloadavg())
            except (OSError, AttributeError):
                s["load"] = [0.0, 0.0, 0.0]
        s["uptime"] = int(uptime_sec())
        s["cores"] = os.cpu_count() or 1
        return s

    def primary_iface(self, insts):
        """The network interface for the whole-server Network box: the first
        tunnel's interface if configured, else the one that carries the most
        traffic (excluding loopback and container bridges)."""
        for inst in insts:
            try:
                cfg = inst.cfg()
            except Exception:
                continue
            i = cfg.get("interface", "")
            if i and i != "auto":
                return i
            i = self.iface_cache.get(inst.name) or detect_iface(cfg.get("real_ip", "")) or ""
            if i:
                self.iface_cache[inst.name] = i
                return i
        best, best_b = "", -1
        for line in read_text("/proc/net/dev").splitlines()[2:]:
            nm, _, rest = line.partition(":")
            nm = nm.strip()
            if not rest or nm == "lo" or nm.startswith(("docker", "br-", "veth", "virbr")):
                continue
            f = rest.split()
            try:
                b = int(f[0]) + int(f[8])
            except (ValueError, IndexError):
                continue
            if b > best_b:
                best, best_b = nm, b
        return best

    def net_rate(self, iface):
        """Returns (rx_rate, tx_rate, rx_total, tx_total) for `iface`. The totals
        are the kernel's lifetime (since-boot) byte counters for that interface;
        if several tunnels share one interface, these totals are the interface's,
        not an individual tunnel's."""
        rx = tx = None
        for line in read_text("/proc/net/dev").splitlines():
            if line.strip().startswith(iface + ":"):
                f = line.split(":", 1)[1].split()
                rx, tx = int(f[0]), int(f[8])
        if rx is None:
            return 0, 0, 0, 0
        now = time.time()
        prev = self.prev_net.get(iface)
        self.prev_net[iface] = (rx, tx, now)
        if not prev or now - prev[2] <= 0:
            return 0, 0, rx, tx
        dt = now - prev[2]
        return max(0, int((rx - prev[0]) / dt)), max(0, int((tx - prev[1]) / dt)), rx, tx

    def proc_metrics(self, pid):
        if pid <= 0:
            return 0.0, 0
        try:
            f = read_text("/proc/%d/stat" % pid).rsplit(")", 1)[1].split()
            ticks = int(f[11]) + int(f[12])
        except (IndexError, ValueError):
            return 0.0, 0
        now = time.time()
        prev = self.prev_cpu.get(pid)
        self.prev_cpu[pid] = (ticks, now)
        cpu = 0.0
        if prev and now > prev[1]:
            cpu = round(100.0 * (ticks - prev[0]) / self.clk / (now - prev[1]), 1)
        m = re.search(r"VmRSS:\s+(\d+)", read_text("/proc/%d/status" % pid))
        return cpu, (int(m.group(1)) * 1024 if m else 0)

    def conns(self, inst, cfg, pid):
        if inst.role == "client":
            p = cfg.get("socks5_port")
            if not p:
                return 0
            rc, out, _ = run([SS, "-H", "-tn", "state", "established", "( sport = :%d )" % p])
            return len([l for l in out.splitlines() if l.strip()])
        if pid <= 0:
            return 0
        rc, out, _ = run([SS, "-H", "-tnp", "state", "established"])
        n = len([l for l in out.splitlines() if "pid=%d," % pid in l])
        if n == 0:
            n = max(n, self._conns_via_fd(pid))
        return n

    @staticmethod
    def _conns_via_fd(pid):
        """Fallback used when `ss`'s pid= annotation misses a process (seen on some
        iproute2/kernel combinations): cross-reference the process's open socket fds
        against /proc/net/tcp's own established (state 01) entries."""
        try:
            fds = os.listdir("/proc/%d/fd" % pid)
        except OSError:
            return 0
        inodes = set()
        for fd in fds:
            try:
                tgt = os.readlink("/proc/%d/fd/%s" % (pid, fd))
            except OSError:
                continue
            if tgt.startswith("socket:["):
                inodes.add(tgt[8:-1])
        if not inodes:
            return 0
        n = 0
        for line in read_text("/proc/net/tcp").splitlines()[1:]:
            f = line.split()
            if len(f) > 9 and f[3] == "01" and f[9] in inodes:
                n += 1
        return n

    # -- journal
    def _drop_cursor(self):
        try:
            os.unlink(CURSOR_FILE)
        except OSError:
            pass

    def _load_cursor(self):
        c = read_text(CURSOR_FILE).strip()
        # a journal cursor is "s=...;i=...;b=...;m=...;t=...;x=..." - one line, no spaces
        return c if c and "\n" not in c and " " not in c and len(c) < 512 else ""

    def read_journal(self, role):
        """Read new core log lines since the last call.

        The position is tracked by US, not by journalctl's --cursor-file: that
        option cannot be combined with --since on some systemd versions
        ("Please specify only one of --since=, --cursor=, --cursor-file=, and
        --after-cursor="), and the first read always needs --since. On those
        servers journalctl failed on every single call, no cursor was ever
        created, and the monitor read NOTHING - the real reason one whole side
        of the panel stayed blank. Now: the first read (or a re-sync) uses
        --since alone; every later read uses --after-cursor=<last entry's
        __CURSOR>; the two are never mixed.

        Self-healing: a cursor journalctl can no longer seek to (rotated /
        vacuumed) makes it exit non-zero, and if no lines at all arrive for ~2
        minutes (the core logs at least once a minute) we start over from the
        last 2 minutes. The outcome is kept in self.jhealth so the panel can
        show WHY data is missing instead of guessing."""
        base = [JOURNALCTL, "--no-pager", "-o", "json",
                "-u", "shadow-split-%s.service" % role, "-u", "shadow-split-%s@*.service" % role]
        now = time.time()
        got0 = self.jhealth.get("lines_at", 0)
        cursor = self._load_cursor()
        fresh = not cursor or bool(got0 and now - got0 > 120)
        if fresh:
            self._drop_cursor()
            args = base + ["--since", "-2min"]
        else:
            args = base + ["--after-cursor=%s" % cursor]
        rc, out, err = run(args, timeout=25)
        if rc != 0 and not fresh:
            # Cursor errored (rotated/vacuumed away): start over right now. A
            # merely-empty read is normal between stats lines and is handled by
            # the 2-minute no-lines re-sync above, not here.
            self._drop_cursor()
            rc, out, err = run(base + ["--since", "-2min"], timeout=25)
        errline = next((l.strip() for l in (err or "").splitlines() if l.strip()), "")
        nlines = 0
        last_cursor = ""
        self.jhealth.update(rc=rc, error=errline[:300] if (rc != 0 or "permission" in errline.lower()) else "",
                            at=now)
        self.jhealth.setdefault("lines_at", now)
        if rc != 0:
            out = ""
        for line in out.splitlines():
            cur = journal_cursor(line)
            if cur:
                last_cursor = cur
            e = journal_entry(line)
            if not e:
                continue
            ts, msg, prio, unit = e
            name = unit_to_name(unit)
            if not name:
                continue
            nlines += 1
            self.last_log[name] = max(self.last_log.get(name, 0), ts or now)
            lvl, kind = classify(msg, prio)
            if kind == "stats":
                # Older cores only log the line; newer ones also write the stats
                # file, which is preferred (so a journal line is ignored while a
                # fresh file exists, never counted twice).
                d = parse_stats_line(msg)
                if d and now - self.file_seen.get(name, 0) > 90:
                    d["src"] = "journal"
                    self.ingest_stats(name, d, ts or now)
                continue
            self.window.append((ts or now, name, lvl, kind))
            if kind:
                self.totals[name][kind] += 1
            if kind in ("established", "accepted", "forward"):
                self.last_est[name] = ts or now
            if kind in ("established", "forward"):
                self.last_twoway[name] = ts or now
                self.syn_stalled[name] = False
            if lvl in ("WARN", "ERROR"):
                self.event(name, "error" if lvl == "ERROR" else "warn", msg.strip()[:300], key=(name, kind or msg[:40]))
            elif kind in ("start", "listening"):
                self.event(name, "info", msg.strip()[:200])
        self.jhealth["lines"] = nlines
        if nlines:
            self.jhealth["lines_at"] = now
        if last_cursor:
            try:
                atomic_write(CURSOR_FILE, last_cursor + "\n", 0o640, SVC_USER, None)
            except OSError as ex:
                self.jhealth["error"] = "cannot save the journal position: %s" % ex
        cutoff = now - 300
        while self.window and self.window[0][0] < cutoff:
            self.window.popleft()

    # -- one cycle
    def ingest_stats(self, name, d, ts):
        """Single entry point for one stats sample (from the core's stats file
        or, for older cores, from a journal `stats:` line). Samples are
        de-duplicated by timestamp so re-reading the same one every 5 s cycle
        can never double-count; per-tunnel traffic comes ONLY from the core's
        own byte counters (never the shared interface counter), and the
        handshake clock refreshes only on bytes/packets actually RECEIVED from
        the peer."""
        if ts <= self.last_sample.get(name, 0):
            return False
        self.last_sample[name] = ts
        d["ts"] = ts
        self.arq[name] = d
        self.arq_samples[name].append(d)
        try:
            self.history.add_counters(name, ts, d)
        except Exception as e:
            sys.stderr.write('history counters: %r\n' % (e,))
        if (d.get("rx_pkts") or 0) > 0 or (d.get("bytes_rx") or 0) > 0:
            self.last_est[name] = ts
        # Genuine two-way proof: inbound payload bytes, RTT samples, or an active
        # established session carrying outbound payload. A one-way inbound SYN/FIN
        # from the server (rx_pkts > 0 with bytes_rx=0, rtt_samples=0, established=0)
        # must NOT make a disconnected tunnel look healthy.
        if ((d.get("bytes_rx") or 0) > 0 or (d.get("rtt_samples") or 0) > 0
                or ((d.get("established") or 0) > 0 and (d.get("bytes_tx") or 0) > 0)):
            self.last_twoway[name] = ts
            self.syn_stalled[name] = False
        elif ((d.get("tunnels") or 0) > 0 and (d.get("established") or 0) == 0
              and (d.get("bytes_rx") or 0) == 0 and (d.get("rtt_samples") or 0) == 0):
            self.syn_stalled[name] = True
        iv = d.get("interval_s") or SAMPLE_SEC
        life = self.life.setdefault(name, {"tx": 0, "rx": 0})
        if isinstance(d.get("tot_tx"), (int, float)) and isinstance(d.get("tot_rx"), (int, float)):
            prev = self.prev_tot.get(name)
            if prev and d["tot_tx"] >= prev[1] and d["tot_rx"] >= prev[2]:
                dtx, drx = d["tot_tx"] - prev[1], d["tot_rx"] - prev[2]
                dt = max(ts - prev[0], 0.001)
            else:
                # first sample, or the core restarted (counters went back to 0)
                dtx, drx, dt = d["tot_tx"], d["tot_rx"], iv
            self.prev_tot[name] = (ts, d["tot_tx"], d["tot_rx"])
            if prev is None:
                # Adopting a long-running core for the first time: its totals
                # predate us, so do not credit them to the lifetime counter.
                dtx = drx = 0
                dtx_rate, drx_rate = d.get("bytes_tx") or 0, d.get("bytes_rx") or 0
                dt = iv
            else:
                dtx_rate, drx_rate = dtx, drx
            life["tx"] += int(dtx)
            life["rx"] += int(drx)
            self.rate[name] = {"tx": int(dtx_rate / dt), "rx": int(drx_rate / dt)}
        elif isinstance(d.get("bytes_tx"), (int, float)):
            life["tx"] += int(d["bytes_tx"])
            life["rx"] += int(d.get("bytes_rx") or 0)
            self.rate[name] = {"tx": int(d["bytes_tx"] / iv), "rx": int((d.get("bytes_rx") or 0) / iv)}
        return True

    def ingest_core_files(self, insts):
        now = time.time()
        for inst in insts:
            d = read_core_file(inst.name, now)
            if d:
                self.file_seen[inst.name] = now
                self.ingest_stats(inst.name, d, d["ts"])

    def save_life(self, force=False):
        now = time.time()
        if not force and now - self.life_saved < 60:
            return
        self.life_saved = now
        try:
            atomic_write(TRAFFIC_FILE, json.dumps(self.life), 0o640, SVC_USER, None)
        except OSError:
            pass

    def _fresh_arq(self, name):
        """Latest core stats for `name`, or None once they are >75s old (the
        core reports every 10s while busy and at least once a minute)."""
        d = self.arq.get(name)
        if not d or time.time() - d.get("ts", 0) > 75:
            return None
        return d

    def check_clear_request(self):
        """The panel (a separate process) asks for Recent Events to be wiped
        by touching EVENTS_CLEAR_FILE; pick that up here since only this
        process owns the in-memory event/throttle state."""
        try:
            mtime = os.path.getmtime(EVENTS_CLEAR_FILE)
        except OSError:
            return
        if mtime <= self.clear_seen:
            return
        self.clear_seen = mtime
        self.events.clear()
        self.throttle.clear()
        self.throttle_win.clear()
        self.suppressed.clear()
        try:
            atomic_write(EVENTS_FILE, "", 0o640, SVC_USER, None)
        except OSError:
            pass
        self.event("-", "info", "events cleared")

    def cycle(self):
        role = get_role()
        if not role:
            return
        self.check_clear_request()
        insts = instances()
        props = systemd_show([i.unit for i in insts])
        self.ingest_core_files(insts)
        self.read_journal(role)
        win = defaultdict(lambda: defaultdict(int))
        for ts, name, lvl, kind in self.window:
            win[name][lvl] += 1
            if kind:
                win[name]["k_" + kind] += 1

        sysm = self.sys_metrics()
        self.sys_hist["cpu"].append(sysm["cpu"])
        self.sys_hist["mem"].append(round(100.0 * sysm["mem_used"] / sysm["mem_total"], 1) if sysm["mem_total"] else 0)
        self.sys_hist["load"].append(sysm["load"][0])
        # Whole-server network (one interface, sampled once per cycle) - the
        # Overview's "Network" box. Per-tunnel numbers never come from here.
        nif = self.primary_iface(insts)
        if nif:
            nrx, ntx, nrx_t, ntx_t = self.net_rate(nif)
            sysm["net"] = {"iface": nif, "rx": nrx, "tx": ntx, "rx_total": nrx_t, "tx_total": ntx_t}
            self.net_hist["rx"].append(nrx)
            self.net_hist["tx"].append(ntx)
        out = {}
        for inst in insts:
            cfg = inst.cfg()
            st = unit_status(inst, props)
            cpu, rss = self.proc_metrics(st["pid"])
            fa0 = self._fresh_arq(inst.name)
            # Connections = live tunnel SESSIONS reported by the core (symmetric
            # on both ends, no /proc access needed). The old count of local
            # sockets on the SOCKS port kept showing a number while the tunnel
            # was down (apps stacking up waiting for a handshake), which is the
            # "tunnel not connected but connections show" confusion; that
            # figure is still reported, separately, as socks_conns.
            socks_conns = self.conns(inst, cfg, st["pid"]) if inst.role == "client" else None
            if fa0 and isinstance(fa0.get("established"), (int, float)):
                n_conn = int(fa0["established"])
            else:
                n_conn = 0 if (st["active"] == "active" and inst.role == "client") else (socks_conns or 0)
                if inst.role != "client":
                    n_conn = self.conns(inst, cfg, st["pid"])
            iface = cfg.get("interface", "")
            if iface in ("", "auto") or not iface:
                iface = self.iface_cache.get(inst.name) or detect_iface(cfg.get("real_ip", "")) or ""
                self.iface_cache[inst.name] = iface
            # Per-tunnel traffic is the core's own payload byte counters ONLY.
            # The interface counter is shared by everything on the machine (on
            # the client it counts the users' side AND the tunnel side, which is
            # why it looked 1:1 and why a brand-new tunnel showed the whole
            # server's numbers). With no core data the tunnel shows 0 here, and
            # the UI says so; the whole-server numbers live in sysm["net"].
            rt = self.rate.get(inst.name) if fa0 else None
            tx, rx = (rt["tx"], rt["rx"]) if rt else (0, 0)
            life = self.life.get(inst.name, {"tx": 0, "rx": 0})
            rx_tot, tx_tot = life["rx"], life["tx"]
            listening = None
            if inst.role == "client" and cfg.get("socks5_port"):
                listening = port_listening(cfg["socks5_port"], True)
            w = win[inst.name]
            out[inst.name] = dict(st, unit=inst.unit, role=inst.role, cpu=cpu, rss=rss, conns=n_conn, iface=iface,
                                  rx=rx, tx=tx, net_totals={"rx": rx_tot, "tx": tx_tot}, listening=listening,
                                  log5={"info": w["INFO"], "warn": w["WARN"], "error": w["ERROR"]},
                                  totals=dict(self.totals[inst.name]), last_established=self.last_est.get(inst.name, 0),
                                  last_twoway=self.last_twoway.get(inst.name, 0),
                                  syn_stalled=bool(self.syn_stalled.get(inst.name, False)) and st["uptime"] > 12,
                                  last_log=self.last_log.get(inst.name, 0), arq=fa0, socks_conns=socks_conns,
                                  traffic_src=("core-" + str(fa0.get("src"))) if fa0 else "none")
            try:
                tw_ts = self.last_twoway.get(inst.name, 0)
                hs_fresh = bool(tw_ts) and time.time() - tw_ts < 90
                self.history.add_gauge(inst.name, time.time(), st["active"] == "active", int((fa0 or {}).get("established") or 0),
                                       n_conn, cpu, rss, st["restarts"], hs_fresh)
            except Exception as e:
                sys.stderr.write('history gauge: %r\n' % (e,))
            h = self.hist.setdefault(inst.name, _hist())
            fa = out[inst.name]["arq"] or {}
            for k, v in (("retx", fa.get("retx_pct")), ("srtt", fa.get("srtt_ms"))):
                h[k].append(v)
            for k, v in (("cpu", cpu), ("rss", rss), ("conns", n_conn), ("rx", rx), ("tx", tx),
                         ("warn", w["WARN"]), ("err", w["ERROR"])):
                h[k].append(v)

            prev = self.prev_state.get(inst.name)
            if prev:
                if (st.get("pid") and prev.get("pid") and st["pid"] != prev["pid"]) or st.get("uptime", 0) < prev.get("uptime", 0):
                    # Service restarted: clear stale handshake/stall flags from before the restart.
                    self.syn_stalled[inst.name] = False
                    self.last_twoway[inst.name] = 0
                    self.listen_miss.pop(inst.name, None)
                    self.listen_alerted.discard(inst.name)
                if prev["active"] != st["active"]:
                    lvl = "error" if st["active"] == "failed" else "info"
                    self.event(inst.name, lvl, "service %s -> %s%s" % (prev["active"], st["active"],
                               (" (%s)" % st["result"]) if st["result"] not in ("", "success") else ""))
                if st["restarts"] > prev["restarts"]:
                    self.event(inst.name, "warn", "automatic restart after failure (#%d)" % st["restarts"])
            self.prev_state[inst.name] = st
            if listening is False and st["active"] == "active" and st["uptime"] > 15:
                self.listen_miss[inst.name] += 1
                if self.listen_miss[inst.name] >= 2 and inst.name not in self.listen_alerted:
                    self.listen_alerted.add(inst.name)
                    self.event(inst.name, "error", "service is active but SOCKS5 port %s is not listening" % cfg.get("socks5_port"))
            else:
                self.listen_miss.pop(inst.name, None)
                self.listen_alerted.discard(inst.name)
        try:
            nets = sysm.get("net") or {}
            self.history.add_system(time.time(), sysm.get("cpu"), (100.0 * sysm["mem_used"] / sysm["mem_total"]) if sysm.get("mem_total") else 0,
                                    (sysm.get("load") or [0])[0], nets.get("rx"), nets.get("tx"))
            self.history.tick(time.time())
        except Exception as e:
            sys.stderr.write('history system: %r\n' % (e,))
        for gone in set(self.hist) - set(i.name for i in insts):
            self.hist.pop(gone, None)
            self.prev_state.pop(gone, None)

        state = {
            "ts": time.time(), "role": role, "step": SAMPLE_SEC, "system": sysm, "instances": out,
            "history": {n: {k: list(v) for k, v in h.items()} for n, h in self.hist.items()},
            "arq_samples": {n: list(v) for n, v in self.arq_samples.items()},
            "sys_history": {k: list(v) for k, v in self.sys_hist.items()},
            "events": list(self.events)[-60:],
            "journal": dict(self.jhealth),
            "net_history": {k: list(v) for k, v in self.net_hist.items()},
        }
        self.save_life()
        os.makedirs(RUN, exist_ok=True)
        atomic_write(STATE_JSON, json.dumps(state), 0o644, None, None)


def cmd_monitor():
    mon = Monitor()
    mon.event("-", "info", "monitor started")
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *a: stop.set())
    signal.signal(signal.SIGINT, lambda *a: stop.set())
    while not stop.is_set():
        t0 = time.time()
        try:
            mon.cycle()
        except Exception as e:  # never die: the watchdog-independent monitor must keep sampling
            sys.stderr.write("monitor cycle error: %r\n" % (e,))
        stop.wait(max(0.5, SAMPLE_SEC - (time.time() - t0)))


def load_state():
    try:
        return json.loads(read_text(STATE_JSON))
    except ValueError:
        return None


# ---------------------------------------------------------------- panel auth --
def hash_pw(password, salt=None, iters=200000):
    salt = salt or secrets.token_hex(16)
    h = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), iters).hex()
    return {"salt": salt, "iter": iters, "hash": h}


def check_pw(password, rec):
    try:
        h = hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(rec["salt"]), int(rec["iter"])).hex()
    except (KeyError, ValueError):
        return False
    return hmac.compare_digest(h, rec.get("hash", ""))


PANEL_LOCK = threading.RLock()
_PANEL_CACHE = {"key": None, "data": None}


def load_panel():
    with PANEL_LOCK:
        try:
            st = os.stat(PANEL_JSON)
            key = (PANEL_JSON, st.st_ino, st.st_mtime_ns, st.st_size)
            if _PANEL_CACHE["key"] == key and _PANEL_CACHE["data"] is not None:
                return dict(_PANEL_CACHE["data"])
            d = json.loads(read_text(PANEL_JSON))
            if not isinstance(d, dict):
                d = {}
            _PANEL_CACHE.update(key=key, data=d)
            return dict(d)
        except (OSError, ValueError):
            _PANEL_CACHE.update(key=None, data=None)
            return {}


def save_panel(cfg):
    with PANEL_LOCK:
        atomic_write(PANEL_JSON, json.dumps(cfg, indent=2) + "\n", 0o600)
        _PANEL_CACHE.update(key=None, data=None)


SESSIONS = {}
SESS_LOCK = threading.Lock()
FAILS = {}
FAILS_LOCK = threading.Lock()
SESS_FILE = os.path.join(ETC, "sessions.json")


def _skey(tok):
    return hashlib.sha256((tok or "").encode()).hexdigest()


def _load_sessions():
    """Reload sessions after a restart (e.g. an update) so users stay signed in."""
    try:
        data = json.loads(read_text(SESS_FILE))
    except Exception:
        return
    now = time.time()
    if isinstance(data, dict):
        for k, v in data.items():
            if isinstance(v, dict) and v.get("exp", 0) > now and "csrf" in v:
                v.setdefault("idle", now + 43200)
                v["idle"] = max(v["idle"], now + 3600)
                SESSIONS[k] = v


def _save_sessions():
    try:
        atomic_write(SESS_FILE, json.dumps(SESSIONS), 0o600)
    except Exception as e:
        sys.stderr.write("could not persist sessions: %s\n" % e)


def new_session(ip, remember=False):
    tok, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(24)
    with SESS_LOCK:
        now = time.time()
        for k in [k for k, v in SESSIONS.items() if v["exp"] < now]:
            del SESSIONS[k]
        ttl, idle_ttl = (30 * 86400, 30 * 86400) if remember else (86400, 43200)
        SESSIONS[_skey(tok)] = {"csrf": csrf, "exp": now + ttl, "idle": now + idle_ttl, "idle_ttl": idle_ttl, "ip": ip}
        _save_sessions()
    return tok, csrf


def get_session(tok):
    with SESS_LOCK:
        k = _skey(tok)
        s = SESSIONS.get(k)
        now = time.time()
        if not s or s["exp"] < now or s["idle"] < now:
            SESSIONS.pop(k, None)
            return None
        s["idle"] = now + s.get("idle_ttl", 43200)
        return s


def locked_out(ip):
    f = FAILS.get(ip)
    return bool(f and f[0] >= 5 and time.time() - f[1] < 300)


def note_fail(ip):
    f = FAILS.get(ip)
    if not f or time.time() - f[1] > 300:
        FAILS[ip] = [1, time.time()]
    else:
        f[0] += 1
        f[1] = time.time()


# ------------------------------------------------------------------ API calls --
class ApiError(Exception):
    def __init__(self, status, msg, extra=None):
        Exception.__init__(self, msg)
        self.status, self.msg, self.extra = status, msg, extra or {}


def _inst_or_404(name):
    inst = find_inst(name)
    if not inst:
        raise ApiError(404, "no such tunnel")
    return inst


def read_uplink_stats(inst):
    """The split-uplink counters the core writes next to its stats file (None when
    absent or older than 60 s).  Numbers only - nothing secret is ever in there."""
    base = core_stats_path(inst.name)[:-5]
    path = base + (".uplink.json" if inst.role == "client" else ".uplink-server.json")
    try:
        age = time.time() - os.path.getmtime(path)
        with open(path, "r", encoding="utf-8") as f:
            d = json.loads(f.read())
    except (OSError, ValueError):
        return None
    if age > 60 or not isinstance(d, dict):
        return None
    return {k: v for k, v in d.items() if isinstance(v, (int, float)) and not isinstance(v, bool)}


USAGE_FILE = os.path.join(ETC, "uplink-usage.json")
USAGE_LOCK = threading.Lock()


def uplink_usage_tick(now=None):
    """Add the bytes each split client sent through its proxy to a running total (survives core
    restarts: the core's counter restarts from 0, so a lower value means a restart) and to
    today's bucket.  Counts our frames only - TCP / proxy protocol overhead is not included."""
    now = now or time.time()
    day = time.strftime("%Y-%m-%d", time.localtime(now))
    with USAGE_LOCK:
        try:
            data = json.loads(read_text(USAGE_FILE) or "{}")
        except ValueError:
            data = {}
        changed = False
        for inst in instances():
            if inst.role != "client" or inst.cfg().get("uplink_mode") != "split":
                continue
            u = read_uplink_stats(inst)
            if not u or u.get("uplink_bytes_proxy") is None:
                continue
            cur = int(u["uplink_bytes_proxy"])
            created = inst.name not in data
            e = data.setdefault(inst.name, {"total": 0, "last": 0, "days": {}, "since": day})
            prev_last = e["last"]
            delta = cur - prev_last if cur >= prev_last else cur
            e["last"] = cur
            if delta > 0:
                e["total"] += delta
                e["days"][day] = e["days"].get(day, 0) + delta
                changed = True
            if created or cur != prev_last:
                changed = True
            old_days = sorted(e["days"])[:-62]
            for d in old_days:
                e["days"].pop(d)
                changed = True
        if changed:
            atomic_write(USAGE_FILE, json.dumps(data), 0o600)


def uplink_usage(name, now=None):
    now = now or time.time()
    try:
        e = json.loads(read_text(USAGE_FILE) or "{}").get(name) or {}
    except ValueError:
        e = {}
    day = time.strftime("%Y-%m-%d", time.localtime(now))
    days = e.get("days") or {}
    return {"usage_total": int(e.get("total", 0)), "usage_today": int(days.get(day, 0)),
            "usage_month": sum(v for k, v in days.items() if k[:7] == day[:7])}


def _tunnel_bridge_view(src_name, props=None, st=None, bound_tunnels=None):
    """Live bridge-like descriptor for another local client tunnel used as a SOCKS5 uplink."""
    src = find_inst(src_name)
    if not src or src.role != "client":
        return {"name": "__tunnel:" + src_name, "kind": "tunnel", "tunnel": src_name,
                "endpoint": "Tunnel: %s (missing)" % src_name, "proxy": "", "port": 0,
                "state": "error", "verified": False, "error": "source tunnel not found",
                "bound_tunnels": list(bound_tunnels or [])}
    scfg = src.cfg()
    sp = int(scfg.get("socks5_port") or 0)
    proxy = ("127.0.0.1:%d" % sp) if sp else ""
    s_unit = unit_status(src, props if props is not None else systemd_show([src.unit]))
    listening = bool(sp and port_listening(sp, True))
    sm = ((st or {}).get("instances") or {}).get(src_name, {})
    tw = sm.get("last_twoway", 0) or sm.get("last_established", 0)
    stalled = bool(sm.get("syn_stalled"))
    if s_unit["active"] != "active":
        state = "stopped" if s_unit["active"] == "inactive" else "down"
    elif not listening or stalled:
        state = "down"
    elif tw and time.time() - tw < 120:
        state = "healthy"
    else:
        state = "healthy" if listening else "connecting"
    return {
        "name": "__tunnel:" + src_name,
        "kind": "tunnel",
        "tunnel": src_name,
        "endpoint": "Tunnel: %s (%s)" % (src_name, proxy or "no SOCKS5"),
        "bind": "127.0.0.1",
        "port": sp,
        "proxy": proxy,
        "state": state,
        "verified": bool(s_unit["active"] == "active" and listening and not stalled),
        "socks_ok": listening,
        "ms": round((sm.get("arq") or {}).get("srtt_ms")) if isinstance((sm.get("arq") or {}).get("srtt_ms"), (int, float)) else None,
        "bound_tunnels": list(bound_tunnels or []),
    }


_UP24_CACHE = {"at": 0.0, "vals": {}}
_OV_CACHE = {"at": 0.0, "data": None}
_OV_LOCK = threading.Lock()


def _invalidate_overview():
    with _OV_LOCK:
        _OV_CACHE["at"] = 0.0
        _OV_CACHE["data"] = None


def _uptime24_map(insts, now):
    if now - _UP24_CACHE["at"] < 60 and _UP24_CACHE["vals"]:
        return _UP24_CACHE["vals"]
    vals = {}
    try:
        rows = history_load(now=now, days=1)
        for i in insts:
            vals[i.name] = history_uptime(rows, i.name, now - 86400, now)
    except Exception:
        vals = {}
    _UP24_CACHE.update(at=now, vals=vals)
    return vals


def describe(inst, props, st, up24_map=None):
    cfg = inst.cfg()
    s = unit_status(inst, props)
    m = (st or {}).get("instances", {}).get(inst.name, {})
    d = {"name": inst.name, "unit": inst.unit, "role": inst.role, "config": redact(cfg)}
    if cfg.get("uplink_mode") == "split" or _truthy(cfg.get("uplink_listen")):
        d["uplink"] = read_uplink_stats(inst) or {}
        if inst.role == "client":
            d["uplink"].update(uplink_usage(inst.name))
    if inst.role == "client" and cfg.get("uplink_mode") == "split":
        bm = _bridge_mgr()
        bname = bm.tunnel_bridge(inst.name) if bm is not None else None
        if bname and bname.startswith("__tunnel:"):
            d["bridge"] = _tunnel_bridge_view(bname[9:], props, st, [inst.name])
        elif bname and bm is not None:
            try:
                d["bridge"] = bm.bridge_view(bname)
            except Exception:
                d["bridge"] = {"name": bname, "state": "error", "error": "bridge configuration missing"}
    d.update(s)
    for k in ("cpu", "rss", "conns", "iface", "rx", "tx", "net_totals", "listening", "log5", "totals", "last_established",
              "last_twoway", "syn_stalled", "arq", "last_log", "traffic_src", "socks_conns"):
        if k in m:
            d[k] = m[k]
    d["history"] = ((st or {}).get("history", {}) or {}).get(inst.name, {})
    if up24_map is not None:
        d["uptime24"], d["uptime24_cov"] = up24_map.get(inst.name, (None, None))
    else:
        try:
            now = time.time()
            d["uptime24"], d["uptime24_cov"] = history_uptime(history_load(now=now, days=1), inst.name, now - 86400, now)
        except Exception:
            d["uptime24"] = d["uptime24_cov"] = None
    return d


def api_events_clear(req):
    """Recent Events lives in the monitor process's memory, not the panel's,
    so ask it to wipe its state by touching a marker file it polls each
    cycle (see Monitor.check_clear_request); also patch the last-written
    state snapshot so the panel shows an empty list immediately instead of
    waiting up to SAMPLE_SEC for the monitor to notice."""
    os.makedirs(RUN, exist_ok=True)
    with open(EVENTS_CLEAR_FILE, "w") as f:
        f.write(str(time.time()))
    st = load_state()
    if st is not None:
        st["events"] = []
        try:
            atomic_write(STATE_JSON, json.dumps(st), 0o644, None, None)
        except OSError:
            pass
    return {"ok": True}


def api_overview(req):
    now = time.time()
    force = str((getattr(req, "query", None) or {}).get("fresh", ["0"])[0]) == "1"
    with _OV_LOCK:
        if not force and _OV_CACHE["data"] is not None and now - _OV_CACHE["at"] < 2.0:
            out = dict(_OV_CACHE["data"])
            out["now"] = now
            return out
    st = load_state()
    insts = instances()
    props = systemd_show([i.unit for i in insts])
    fresh = bool(st) and now - st.get("ts", 0) < SAMPLE_SEC * 4
    wd = read_text(WATCHDOG_FILE).strip() or "off"
    bm = _bridge_mgr()
    bridges = bm.list_bridges() if bm is not None else []
    bridge_lb = bm.get_lb() if bm is not None else None
    bridge_summary = bm.summary(bridges=bridges) if bm is not None else {}
    up24 = _uptime24_map(insts, now)
    tmeta = tmeta_all()
    res = {
        "role": get_role(), "monitor_up": fresh,
        "system": (st or {}).get("system", {}), "sys_history": (st or {}).get("sys_history", {}),
        "tunnels": [dict(describe(i, props, st if fresh else None, up24), tmeta=tmeta.get(i.name)) for i in insts],
        "bridges": bridges,
        "bridge_lb": bridge_lb,
        "bridge_summary": bridge_summary,
        "events": ((st or {}).get("events") or [])[-30:], "watchdog": wd,
        "journal": (st or {}).get("journal") or {},
        "net_history": (st or {}).get("net_history") or {},
        "step": SAMPLE_SEC, "now": now,
    }
    with _OV_LOCK:
        _OV_CACHE.update(at=now, data=res)
    return res


def foreign_used():
    """Read-only look at the OTHER product's configs (never written, never restarted): the
    data ports, ICMP ids, SOCKS ports and panel port it already uses on this host."""
    out = {"data_port": set(), "icmp_id": set(), "socks5_port": set(), "uplink_port": set(), "panel": set()}
    for etc in [x for x in os.environ.get("SHADOW_FOREIGN_ETC", "/etc/shadow-spoof").split(":") if x]:   # upstream-compat
        files = [os.path.join(etc, "config.toml")] + sorted(glob.glob(os.path.join(etc, "tunnels", "*.toml")))
        for f in files:
            c = parse_toml(read_text(f)) if os.path.exists(f) else {}
            for k in ("data_port", "icmp_id", "socks5_port", "uplink_port"):
                try:
                    if c.get(k) is not None:
                        out[k].add(int(c[k]))
                except (TypeError, ValueError):
                    pass
        try:
            out["panel"].add(int(json.loads(read_text(os.path.join(etc, "panel.json")) or "{}").get("port")))
        except (TypeError, ValueError):
            pass
    return out


def _health_foreign(add, insts):
    """Warn about a port / ICMP id this install shares with another product on the host."""
    fu = foreign_used()
    if not any(fu.values()):
        return
    add("ok", "Another install (Shadow Spoof) is present and is not modified by this one")   # upstream-compat
    for i in insts:
        try:
            c = i.cfg()
        except Exception:
            continue
        for k, label in (("data_port", "data port"), ("icmp_id", "ICMP id"), ("socks5_port", "SOCKS5 port")):
            try:
                v = int(c.get(k))
            except (TypeError, ValueError):
                continue
            if v in fu[k]:
                add("fail", "[%s] %s %d collides with another install" % (i.name, label, v),
                    "both products' raw receivers see the same packets; pick a different %s on both ends" % label)


def suggest_tunnel_defaults():
    """Random, non-colliding data_port / icmp_id / socks5_port for a NEW tunnel,
    so two tunnels on one host never clash (which otherwise shows up as a
    confusing 'already uses this peer with the same data port' error or a
    silent SOCKS bind conflict). The operator can still change any of them."""
    insts = instances()
    fu = foreign_used()
    used_dp = set(fu["data_port"])
    used_icmp = set(fu["icmp_id"])
    used_socks = set(fu["socks5_port"])
    for i in insts:
        try:
            c = i.cfg()
        except Exception:
            continue
        if c.get("data_port"):
            used_dp.add(int(c["data_port"]))
        if c.get("icmp_id") is not None:
            used_icmp.add(int(c["icmp_id"]))
        if c.get("socks5_port"):
            used_socks.add(int(c["socks5_port"]))

    def pick_port(used):
        # Ephemeral-ish high range, away from common service ports.
        for _ in range(200):
            p = secrets.randbelow(45001) + 20000   # 20000-65000
            if p not in used and not port_listening(p):
                return p
        p = secrets.randbelow(45001) + 20000
        return p

    dp = pick_port(used_dp)
    sk = pick_port(used_socks | {dp})
    icmp = secrets.randbelow(65535) + 1
    for _ in range(200):
        if icmp not in used_icmp:
            break
        icmp = secrets.randbelow(65535) + 1
    return dp, icmp, sk


def api_meta(req):
    info = {}
    for line in read_text(BUILD_INFO).splitlines():
        k, _, v = line.partition("=")
        info[k] = v
    info["running_panel_version"] = PANEL_VERSION
    info["ui_build"] = ui_version()
    dp, icmp, sk = suggest_tunnel_defaults()
    return {"role": get_role(), "detect_ip": detect_ip(), "ifaces": list_ifaces(), "build": info,
            "tls": bool(load_panel().get("tls")), "defaults": {"transport": "spoof", "data_port": dp, "tunnel_count": 4, "mtu": 1380,
                                                              "initial_cwnd": 10, "socks5_port": sk,
                                                              "max_retries": 8, "rto_min_ms": 200, "reorder_tolerance_ms": 0, "loss_decrease_pct": 50, "auto_restart": "on-failure", "restart_sec": 5, "periodic_restart_h": 0,
                                                              "uplink_mode": "direct", "uplink_port": UPLINK_PORT, "uplink_proxy": UPLINK_PROXY,
                                                              "uplink_conns": 2, "uplink_ack_every": 1,
                                                              "icmp_id": icmp}}


def api_keygen(req):
    return {"key": gen_key()}


def _write_inst(inst, role, clean, note):
    atomic_write(inst.path, render_config(role, clean, note), 0o640, SVC_USER)
    if inst.name == "main":
        atomic_write(PSK_FILE, clean["pre_shared_key"] + "\n", 0o600)


def api_create(req):
    role = get_role()
    if not role:
        raise ApiError(409, "not installed")
    d = req.json
    name = str(d.get("name", "")).strip().lower()
    if not NAME_RE.match(name) or name == "main":
        raise ApiError(400, "invalid name", {"errors": {"name": "a-z 0-9 and '-', max 24 chars, not 'main'"}})
    if os.path.exists(os.path.join(TUNNELS, name + ".toml")):
        raise ApiError(409, "a tunnel with this name already exists", {"errors": {"name": "already exists"}})
    if not os.path.exists(os.path.join(UNIT_DIR, "shadow-split-%s@.service" % role)):
        raise ApiError(409, "template unit missing - re-run install.sh to upgrade")
    clean, errs = validate(role, d, name)
    if errs:
        raise ApiError(400, "validation failed", {"errors": errs})
    warn = clean.pop("_warn", [])
    if (clean.get("uplink_mode") == "split" or clean.get("uplink_listen")) and not _uplink_core_ok(role):
        raise ApiError(409, "the installed core does not support the split uplink; run Update first")
    if (clean.get("reverse_socks_listen") or clean.get("reverse_allow")) and not _core_cap_ok(role, "reverse-socks"):
        raise ApiError(409, "the installed core does not support the reverse SOCKS5; run Update first")
    inst = Inst(name, role, os.path.join(TUNNELS, name + ".toml"))
    os.makedirs(TUNNELS, exist_ok=True)
    _write_inst(inst, role, clean, "created from the panel %s" % time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()))
    ok_cfg, detail = check_config_file(role, inst.path)
    if not ok_cfg:
        try:
            os.unlink(inst.path)
        except OSError:
            pass
        raise ApiError(400, "the configuration parser rejected the new tunnel", {"detail": detail[:500]})
    _apply_autorestart(inst, clean)
    rc, out, err = ctl("enable", "--now", inst.unit)
    time.sleep(1.5)
    st = unit_status(inst, systemd_show([inst.unit]))
    cfg = inst.cfg()
    return {"ok": True, "name": name, "active": st["active"], "warnings": warn,
            "note": (err or out).strip()[:300] if rc else "", "key": cfg["pre_shared_key"],
            "fp": fingerprint(cfg["pre_shared_key"]), "link": share_link(req, inst, cfg)}


def check_config_file(role, path):
    """Validate a config file with the role binary's own parser (--check-config).

    Returns (ok, detail).  ok is True when the parser accepts the file, and also
    when the installed binary predates --check-config (so we never block on an
    older build).  This catches drift between the panel validator and the Rust
    parser before the service is (re)started."""
    binp = os.path.join(CORE_BIN_DIR, "shadow-split-%s" % role)
    if not os.access(binp, os.X_OK):
        return True, ""
    rc, out, err = run([binp, "--config", path, "--check-config"], timeout=10)
    detail = ((out or "") + (err or "")).strip()
    if rc == 0:
        return True, detail
    if rc == 2 and "check-config" in detail:   # older binary without the flag
        return True, ""
    return False, detail


def _apply_autorestart(inst, c):
    """Per-tunnel systemd Restart=/RestartSec= drop-in from the config fields."""
    mode, sec = c.get("auto_restart"), c.get("restart_sec")
    if not mode or not sec:
        return
    try:
        d = os.path.join(UNIT_DIR, inst.unit + ".d")
        os.makedirs(d, exist_ok=True)
        hrs = int(c.get("periodic_restart_h") or 0)
        if hrs and mode == "no":
            mode = "on-failure"            # a periodic restart needs systemd to bring it back
        atomic_write(os.path.join(d, "20-autorestart.conf"),
                     "[Service]\nRestart=%s\nRestartSec=%d\nRuntimeMaxSec=%s\n" % (mode, int(sec), "%dh" % hrs if hrs else "infinity"), 0o644)
        ctl("daemon-reload")
    except OSError as e:
        sys.stderr.write("auto-restart drop-in failed for %s: %s\n" % (inst.name, e))


def apply_edit(inst, data, note="edited"):
    """Validate + write + restart with automatic rollback. Returns (active, warnings)."""
    cur = inst.cfg()
    clean, errs = validate(inst.role, data, inst.name, cur)
    if errs:
        raise ApiError(400, "validation failed", {"errors": errs})
    warn = clean.pop("_warn", [])
    if (clean.get("uplink_mode") == "split" or clean.get("uplink_listen")) and not _uplink_core_ok(inst.role):
        raise ApiError(409, "the installed core does not support the split uplink; run Update first")
    if (clean.get("reverse_socks_listen") or clean.get("reverse_allow")) and not _core_cap_ok(inst.role, "reverse-socks"):
        raise ApiError(409, "the installed core does not support the reverse SOCKS5; run Update first")
    old_conf, old_psk = read_text(inst.path), read_text(PSK_FILE)
    _write_inst(inst, inst.role, clean, "%s %s" % (note, time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
    # Gate on the binary's own parser before touching the running service, so a
    # config the parser rejects is reverted without a failed restart cycle.
    ok_cfg, detail = check_config_file(inst.role, inst.path)
    if not ok_cfg:
        atomic_write(inst.path, old_conf, 0o640, SVC_USER)
        if inst.name == "main" and old_psk:
            atomic_write(PSK_FILE, old_psk, 0o600)
        raise ApiError(400, "the configuration parser rejected the new settings; reverted",
                       {"detail": detail[:500]})
    _apply_autorestart(inst, clean)
    if inst.role == "client" and clean.get("uplink_mode") != "split":
        try:
            os.unlink(core_stats_path(inst.name)[:-5] + ".uplink.json")
        except OSError:
            pass
    was_active = unit_status(inst, systemd_show([inst.unit]))["active"] == "active"
    ctl("try-restart", inst.unit)
    time.sleep(2.0)
    st = unit_status(inst, systemd_show([inst.unit]))
    if was_active and st["active"] != "active":
        atomic_write(inst.path, old_conf, 0o640, SVC_USER)
        if inst.name == "main" and old_psk:
            atomic_write(PSK_FILE, old_psk, 0o600)
        ctl("restart", inst.unit)
        raise ApiError(409, "service did not come back with the new settings; reverted")
    return st["active"], warn


def api_edit(req, name):
    inst = _inst_or_404(name)
    d = req.json if isinstance(req.json, dict) else {}
    active, warn = apply_edit(inst, d, "edited from the panel")
    # If operator switched off split mode, explicitly unlinked bridge, or pointed uplink_proxy elsewhere, cleanly unbind bridge.
    bm = _bridge_mgr()
    if bm is not None and inst.role == "client":
        bname = bm.tunnel_bridge(name)
        if bname:
            cfg = inst.cfg()
            try:
                if bname.startswith("__tunnel:"):
                    bproxy = _tunnel_bridge_view(bname[9:]).get("proxy")
                else:
                    bproxy = bm.bridge_view(bname).get("proxy")
            except Exception:
                bproxy = None
            if _truthy(d.get("unbind_bridge")) or cfg.get("uplink_mode") != "split" or (bproxy and cfg.get("uplink_proxy") != bproxy):
                bm.unbind_tunnel(name)
    _invalidate_overview()
    return {"ok": True, "warnings": warn, "active": active, "peer": _maybe_push_peer(inst)}


def api_action(req, name, action):
    inst = _inst_or_404(name)
    if action not in ("start", "stop", "restart"):
        raise ApiError(404, "unknown action")
    rc, out, err = ctl(action, inst.unit)
    if rc:
        raise ApiError(500, (err or out or "systemctl failed").strip()[:300])
    time.sleep(1.0)
    return {"ok": True, "active": unit_status(inst, systemd_show([inst.unit]))["active"]}


def api_delete(req, name):
    if name == "main":
        raise ApiError(400, "the main tunnel cannot be deleted from the panel")
    inst = _inst_or_404(name)
    ctl("disable", "--now", inst.unit)
    try:
        os.unlink(inst.path)
    except OSError:
        pass
    ctl("reset-failed", inst.unit)
    bm = _bridge_mgr()
    if bm is not None:
        bm.unbind_tunnel(name)
    return {"ok": True}


def api_secret(req, name):
    pw = str(req.json.get("password", ""))
    if not check_pw(pw, load_panel().get("pw", {})):
        raise ApiError(403, "wrong password")
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    return {"key": cfg.get("pre_shared_key", ""), "fp": fingerprint(cfg.get("pre_shared_key", "")),
            "link": share_link(req, inst, cfg), "peer": peer_view(inst.role, cfg)}


def api_link_parse(req):
    try:
        d = parse_link(str(req.json.get("link", "")))
    except Exception as e:
        raise ApiError(400, "invalid link: %s" % e)
    role = get_role()
    if d["role"] != role:
        raise ApiError(400, "this link is meant for a %s host, but this host is a %s" % (d["role"], role))
    for k in ("role", "v", "sync"):
        d.pop(k, None)
    return {"fields": d}


def api_logs(req, name):
    inst = _inst_or_404(name)
    q = req.query
    rows = read_logs(inst, q.get("n", ["300"])[0], q.get("level", [None])[0], q.get("q", [None])[0],
                     q.get("since", [None])[0])
    return {"rows": rows}


def api_tunnel_ping(req, name):
    """Reachability of the other end: ICMP RTT, TCP connect time (tcp transport,
    client side) and - when panels are paired - the peer panel round trip."""
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    peer = cfg.get("peer_real_ip")
    out = {"peer": peer, "ping_ms": None, "tcp_ms": None, "peer_panel": None}
    if peer and v_ip(peer):
        rc, o, _ = run(["ping", "-c", "1", "-W", "1", peer], timeout=4)
        m = re.search(r"time[=<]\s*([\d.]+)\s*ms", o or "")
        if rc == 0 and m:
            out["ping_ms"] = round(float(m.group(1)), 1)
        if str(cfg.get("transport", "spoof")).lower() == "tcp" and inst.role == "client" and cfg.get("data_port"):
            t0 = time.time()
            try:
                socket.create_connection((peer, int(cfg["data_port"])), timeout=2).close()
                out["tcp_ms"] = round((time.time() - t0) * 1000, 1)
            except OSError:
                pass
    pc = peer_map().get(name)
    if pc:
        t0 = time.time()
        try:
            _peer_request("GET", "/api/sync/overview", timeout=3, peer=pc)
            out["peer_panel"] = {"ok": True, "ms": round((time.time() - t0) * 1000), "via": peer_last_route(peer_id(pc["peer_url"]))}
        except ApiError as e:
            ago = _pull_ago([name])
            if ago is not None and ago < 45 and not getattr(e, "auth_failed", False):
                out["peer_panel"] = {"ok": True, "pulled": True, "pull_ago": ago, "ms": None, "via": "pull"}   # it cannot be reached from here, but it is pulling from us
            else:
                out["peer_panel"] = {"ok": False, "error": e.msg}
    return out


def api_tunnel_link(req, name):
    # The setup link embeds the pre-shared key; it is returned to the already
    # authenticated session without a second password prompt (convenience for
    # copying links / MTU setup).
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    return {"link": share_link(req, inst, cfg), "fp": fingerprint(cfg.get("pre_shared_key", ""))}


MAGIC = b"\xca\xfe\x5f\x00"


def sniff(cfg, seconds, stop=None):
    """Passively count Shadow Split packets arriving at this host (raw sockets, needs root)."""
    import select
    allowed = set([cfg.get("peer_real_ip"), cfg.get("peer_spoofed_ip")] + list(cfg.get("allowed_peers") or []))
    icmp_id, port = cfg.get("icmp_id"), cfg.get("data_port")
    res = {"icmp": defaultdict(int), "udp": defaultdict(int), "blocked": defaultdict(int), "other_id": defaultdict(int)}
    try:
        socks = [socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP),
                 socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_UDP)]
    except (PermissionError, OSError) as e:
        return {"error": "cannot open raw sockets (%s)" % e}
    deadline = time.time() + seconds
    try:
        while time.time() < deadline and not (stop and stop.is_set()):
            r, _, _ = select.select(socks, [], [], 0.4)
            for s in r:
                data, addr = s.recvfrom(65535)
                src = addr[0]
                if len(data) < 28:
                    continue
                ihl = (data[0] & 0x0F) * 4
                l4 = data[ihl:]
                if data[9] == 1 and len(l4) >= 8 and l4[0] in (0, 8):
                    pid, payload, bucket = struct.unpack("!H", l4[4:6])[0], l4[8:], "icmp"
                    right = pid == icmp_id
                elif data[9] == 17 and len(l4) >= 8:
                    payload, bucket = l4[8:], "udp"
                    pid = None
                    right = struct.unpack("!H", l4[2:4])[0] == port
                else:
                    continue
                if payload[:4] != MAGIC:
                    continue  # unrelated traffic
                if not right:
                    if src in allowed and pid is not None:
                        res["other_id"][pid] += 1
                elif src in allowed:
                    res[bucket][src] += 1
                else:
                    res["blocked"][src] += 1
    finally:
        for s in socks:
            s.close()
    return {k: dict(v) for k, v in res.items()}


def sniff_steps(cfg, sn, peer_word):
    steps = []
    if "error" in sn:
        return [{"ok": None, "title": "Packet capture", "detail": sn["error"]}]
    ok_icmp, ok_udp = sum(sn["icmp"].values()), sum(sn["udp"].values())
    if ok_icmp + ok_udp:
        steps.append({"ok": True, "title": "Packets from the %s reach this host" % peer_word,
                      "detail": "ICMP %d, UDP %d (from %s)" % (ok_icmp, ok_udp, ", ".join(sorted(set(sn["icmp"]) | set(sn["udp"]))))})
    else:
        steps.append({"ok": False, "title": "No packets from the %s reached this host" % peer_word,
                      "detail": "Check: peer service running, firewall allows UDP/%s + ICMP echo, rp_filter, and that the "
                                "peer's spoofed/real IPs match this config." % cfg.get("data_port")})
    for src, n in sn["blocked"].items():
        steps.append({"ok": False, "title": "Shadow Split packets from %s are being dropped" % src,
                      "detail": "%d packets with the right port/ID arrived from %s, which is not in the allowed list. "
                                "Add it to 'peer spoofed IP pool' (allowed_peers) or fix peer_spoofed_ip." % (n, src)})
    for pid, n in sn["other_id"].items():
        steps.append({"ok": False, "title": "ICMP ID mismatch",
                      "detail": "the peer sends Shadow Split packets with ICMP ID %d (%d seen) but this config expects %s" % (pid, n, cfg.get("icmp_id"))})
    return steps


def recv_n(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            break
        buf += chunk
    return buf


def socks_probe(sport, host, port, http):
    t0 = time.time()
    s = socket.create_connection(("127.0.0.1", sport), timeout=4)
    s.settimeout(25)
    s.sendall(b"\x05\x01\x00")
    if recv_n(s, 2) != b"\x05\x00":
        raise IOError("SOCKS5 negotiation failed")
    hb = host.encode()
    s.sendall(b"\x05\x01\x00\x03" + bytes([len(hb)]) + hb + struct.pack(">H", port))
    rep = recv_n(s, 10)
    hs_ms = (time.time() - t0) * 1000
    if len(rep) < 2 or rep[1] != 0:
        s.close()
        raise IOError("tunnel handshake failed (SOCKS reply %s) - the server did not answer the SYN" % (rep[1] if len(rep) > 1 else "none"))
    if not http:
        s.close()
        return hs_ms, None
    sock = s
    if port == 443:
        sock = ssl.create_default_context().wrap_socket(s, server_hostname=host)
    sock.sendall(("GET / HTTP/1.1\r\nHost: %s\r\nUser-Agent: shadow-split-test\r\nConnection: close\r\n\r\n" % host).encode())
    t1 = time.time()
    first = sock.recv(4096)
    ttfb = (time.time() - t1) * 1000
    total = len(first)
    sock.settimeout(8)
    try:
        while total < 200000:
            c = sock.recv(65536)
            if not c:
                break
            total += len(c)
    except (socket.timeout, OSError):
        pass
    sock.close()
    if not first:
        raise IOError("handshake OK but no data came back - the server could not reach %s:%d, or the return data path is broken" % (host, port))
    line = first.split(b"\r\n", 1)[0][:60].decode("latin-1")
    return hs_ms, {"ttfb_ms": round(ttfb, 1), "bytes": total, "status": line, "total_ms": round((time.time() - t0) * 1000, 1)}


def run_test(inst, host="example.com", port=80, secs=10):
    cfg = inst.cfg()
    st = unit_status(inst, systemd_show([inst.unit]))
    steps = [{"ok": st["active"] == "active", "title": "Service %s" % inst.unit,
              "detail": "%s, up %ds, %d auto-restarts" % (st["active"], st["uptime"], st["restarts"])}]
    if st["active"] != "active":
        return {"steps": steps, "verdict": "fail", "summary": "service is not running"}
    if inst.role == "client":
        sp = cfg.get("socks5_port", 0)
        listening = port_listening(sp, True)
        steps.append({"ok": listening, "title": "SOCKS5 listening on 127.0.0.1:%s" % sp, "detail": ""})
        if not listening:
            return {"steps": steps, "verdict": "fail", "summary": "SOCKS5 port not listening"}
        stop = threading.Event()
        box = {}
        th = threading.Thread(target=lambda: box.update(sn=sniff(cfg, 60, stop)), daemon=True)
        th.start()
        time.sleep(0.4)
        hs = []
        for i in range(3):
            try:
                ms, _ = socks_probe(sp, host, port, False)
                hs.append(ms)
            except Exception as e:
                steps.append({"ok": False, "title": "Tunnel handshake #%d" % (i + 1), "detail": str(e)})
            time.sleep(0.3)
        if hs:
            steps.append({"ok": True, "title": "Tunnel handshake (SYN/SYN-ACK through the spoofed path)",
                          "detail": "%d/3 OK, avg %.0f ms - control packets pass in BOTH directions" % (len(hs), sum(hs) / len(hs))})
        data_ok = False
        if hs:
            try:
                _, info = socks_probe(sp, host, port, True)
                data_ok = True
                steps.append({"ok": True, "title": "Data through the tunnel (HTTP%s to %s:%d)" % ("S" if port == 443 else "", host, port),
                              "detail": "%s - first byte %.0f ms, %d bytes in %.0f ms" % (info["status"], info["ttfb_ms"], info["bytes"], info["total_ms"])})
            except Exception as e:
                steps.append({"ok": False, "title": "Data through the tunnel (%s:%d)" % (host, port), "detail": str(e)})
        time.sleep(1.0)
        stop.set()
        th.join(3)
        for st2 in sniff_steps(cfg, box.get("sn", {"error": "capture did not run"}), "server"):
            if hs and st2["ok"] is False and st2["title"].startswith("No packets"):
                st2 = {"ok": None, "title": "Packet capture saw nothing",
                       "detail": "the handshake worked, so packets do flow; the local capture may be restricted on this host"}
            steps.append(st2)
        verdict = "ok" if (hs and data_ok) else ("warn" if hs else "fail")
        summary = {"ok": "Tunnel is up and packets pass in both directions.",
                   "warn": "Handshake works but data did not come back.",
                   "fail": "Tunnel handshake failed: nothing came back from the server."}[verdict]
        return {"steps": steps, "verdict": verdict, "summary": summary}
    # server: passive listen + log evidence
    rows = read_logs(inst, 1000, None, None, time.time() - 600)
    acc = len([r for r in rows if "accepted from" in r["msg"]])
    fwd = len([r for r in rows if "forwarding to" in r["msg"]])
    steps.append({"ok": acc > 0, "title": "Tunnels accepted in the last 10 minutes",
                  "detail": "%d accepted, %d forwarded to a target%s" % (acc, fwd, "" if acc else " (none yet)")})
    steps.append({"ok": None, "title": "Listening for %ds" % secs,
                  "detail": "Run the test on the CLIENT now (shadowsplit test) so packets flow while this captures."})
    sn = sniff(cfg, secs)
    steps += sniff_steps(cfg, sn, "client")
    good = "error" not in sn and (sum(sn["icmp"].values()) + sum(sn["udp"].values()) > 0)
    return {"steps": steps, "verdict": "ok" if good else ("warn" if acc else "fail"),
            "summary": "Client packets are arriving." if good else
                       ("No client packets during the capture window (the client may have been idle)." if acc else
                        "No client packets arrived.")}


def api_test(req, name):
    inst = _inst_or_404(name)
    host = str(req.json.get("host", "example.com")).strip()
    port = as_int(req.json.get("port", 80), 1, 65535)
    secs = as_int(req.json.get("secs", 10), 3, 30) or 10
    if not re.match(r"^[A-Za-z0-9.-]{1,253}$", host) or not port:
        raise ApiError(400, "invalid host/port")
    return run_test(inst, host, port, secs)


def _derive_key(psk):
    """Same rule as the core's packet::derive_key: hex decodes, else raw bytes."""
    k = str(psk).strip()
    if k and len(k) % 2 == 0 and re.fullmatch(r"[0-9A-Fa-f]+", k):
        return bytes.fromhex(k)
    return k.encode()


def _recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("connection closed")
        buf += chunk
    return buf


def uplink_probe(cfg, timeout=6.0):
    """Walk the same path the core's uplink takes - proxy, SOCKS5 CONNECT, the
    authenticated handshake, one keepalive round trip - and report the exact
    step that fails.  Returns {"ok", "failed", "detail", "steps", "rtt_ms"}; the
    failure codes match the core's (see socks5_client.rs)."""
    steps, state = [], {"t": time.time()}

    def ok(code):
        steps.append({"step": code, "ok": True, "ms": int((time.time() - state["t"]) * 1000)})
        state["t"] = time.time()

    def fail(code, detail=""):
        steps.append({"step": code, "ok": False, "ms": int((time.time() - state["t"]) * 1000)})
        return {"ok": False, "failed": code, "detail": str(detail)[:200], "steps": steps, "rtt_ms": None}

    host, port = str(cfg.get("peer_real_ip", "")), int(cfg.get("uplink_port") or UPLINK_PORT)
    proxy = str(cfg.get("uplink_proxy", UPLINK_PROXY) or "").strip()
    user, pw = str(cfg.get("uplink_proxy_user", "") or ""), str(cfg.get("uplink_proxy_pass", "") or "")
    key = _derive_key(cfg.get("pre_shared_key", ""))
    s = None
    stage = "proxy_unreachable"
    try:
        if proxy:
            ph, pp = proxy.rsplit(":", 1)
            try:
                s = socket.create_connection((ph, int(pp)), timeout)
            except socket.timeout:
                return fail("proxy_timeout")
            except OSError as e:
                return fail("proxy_unreachable", e)
            ok("proxy_reachable")
            s.settimeout(timeout)
            stage = "proxy_protocol"
            s.sendall(b"\x05\x02\x00\x02" if user else b"\x05\x01\x00")
            r = _recv_exact(s, 2)
            if r[0] != 5:
                return fail("proxy_protocol", "not a SOCKS5 proxy")
            if r[1] == 0xFF or (r[1] == 2 and not user):
                return fail("proxy_auth", "the proxy wants credentials this tunnel does not have" if r[1] == 2 else "no acceptable auth method")
            if r[1] == 2:
                ub, pb = user.encode(), pw.encode()
                s.sendall(b"\x01" + bytes([len(ub)]) + ub + bytes([len(pb)]) + pb)
                if _recv_exact(s, 2)[1] != 0:
                    return fail("proxy_auth", "wrong user name or password")
            elif r[1] != 0:
                return fail("proxy_protocol", "unsupported auth method %d" % r[1])
            try:
                req = b"\x05\x01\x00\x01" + socket.inet_aton(host) + struct.pack(">H", port)
            except OSError:
                return fail("proxy_protocol", "bad server address")
            s.sendall(req)
            h = _recv_exact(s, 4)
            if h[1] == 5:
                return fail("server_port_closed", "the proxy could not connect to %s:%d" % (host, port))
            if h[1] != 0:
                return fail("proxy_rejected", "SOCKS5 reply %d" % h[1])
            _recv_exact(s, {1: 6, 4: 18}.get(h[3]) or (_recv_exact(s, 1)[0] + 2))
            ok("proxy_connect")
        else:
            try:
                s = socket.create_connection((host, port), timeout)
            except socket.timeout:
                return fail("proxy_timeout", "the server did not answer on %s:%d" % (host, port))
            except ConnectionRefusedError:
                return fail("server_port_closed", "%s:%d refused the connection" % (host, port))
            except OSError as e:
                return fail("proxy_unreachable", e)
            ok("proxy_connect")
        s.settimeout(timeout)
        stage = "handshake_failed"
        cn = os.urandom(16)
        s.sendall(b"SSU1" + cn + hmac.new(key, b"hello" + b"SSU1" + cn, hashlib.sha256).digest())
        try:
            ch = _recv_exact(s, 48)
        except EOFError:
            return fail("handshake_failed", "the server closed the connection (wrong pre_shared_key, or this is not a Shadow Split uplink port)")
        sn = ch[:16]
        if not hmac.compare_digest(ch[16:], hmac.new(key, b"chal" + cn + sn, hashlib.sha256).digest()):
            return fail("handshake_failed", "the server did not prove knowledge of the pre_shared_key")
        s.sendall(hmac.new(key, b"proof" + sn + cn, hashlib.sha256).digest())
        try:
            if _recv_exact(s, 1) != b"\x01":
                return fail("handshake_failed", "unexpected reply")
        except EOFError:
            return fail("handshake_failed", "the server rejected the proof")
        ok("handshake")
        t0 = time.time()
        s.sendall(b"\x00\x00")
        if _recv_exact(s, 2) != b"\x00\x00":
            return fail("handshake_failed", "bad keepalive reply")
        rtt = int((time.time() - t0) * 1000)
        ok("keepalive")
        return {"ok": True, "failed": None, "detail": "", "steps": steps, "rtt_ms": max(rtt, 1)}
    except socket.timeout:
        return fail("handshake_timeout" if stage == "handshake_failed" else "proxy_timeout")
    except (OSError, EOFError) as e:
        return fail(stage, e)
    finally:
        if s is not None:
            try:
                s.close()
            except OSError:
                pass


REVERSE_VERDICTS = {0: None, 2: "denied", 4: "unreachable", 5: "refused", 1: "general", 7: "general", 8: "general"}


def reverse_probe(cfg, target, timeout=20.0):
    """Walk the path a program on this server takes through the reverse SOCKS5: the local proxy, the verdict of the
    Iran side (allowlist, dial) and the bytes that come back.  Returns {"ok", "failed", "detail", "steps", "bytes",
    "first_line"}; `target` is host:port (the Iran side must list it in reverse_allow)."""
    m = re.match(r"^([A-Za-z0-9._-]{1,253}):(\d{1,5})$", str(target or "").strip())
    if not m or not 1 <= int(m.group(2)) <= 65535:
        raise ValueError("target must look like host:port, e.g. 127.0.0.1:8000")
    host, port = m.group(1), int(m.group(2))
    lh, _, lp = str(cfg.get("reverse_socks_listen", "")).strip().rpartition(":")
    lh = lh.strip("[]") or "127.0.0.1"
    user, pw = str(cfg.get("reverse_socks_user", "") or ""), str(cfg.get("reverse_socks_pass", "") or "")
    steps, state = [], {"t": time.time()}

    def ok(code, detail=""):
        steps.append({"step": code, "ok": True, "ms": int((time.time() - state["t"]) * 1000), "detail": detail})
        state["t"] = time.time()

    def fail(code, detail="", **extra):
        steps.append({"step": code, "ok": False, "ms": int((time.time() - state["t"]) * 1000), "detail": detail})
        r = {"ok": False, "failed": code, "detail": detail, "steps": steps, "bytes": 0, "first_line": ""}
        r.update(extra)
        return r

    s = None
    try:
        try:
            s = socket.create_connection((lh, int(lp)), 4)
        except (OSError, ValueError) as e:
            return fail("proxy_down", "nothing listens on %s:%s - is reverse_socks_listen saved and the service restarted? (%s)" % (lh, lp, e))
        s.settimeout(timeout)
        s.sendall(b"\x05\x01\x02" if user else b"\x05\x01\x00")
        r = _recv_exact(s, 2)
        if r[1] == 0xFF:
            return fail("auth", "the proxy refused the offered login method")
        if r[1] == 2:
            ub, pb = user.encode(), pw.encode()
            s.sendall(b"\x01" + bytes([len(ub)]) + ub + bytes([len(pb)]) + pb)
            if _recv_exact(s, 2)[1] != 0:
                return fail("auth", "wrong user name or password")
        hb = host.encode()
        s.sendall(b"\x05\x01\x00\x03" + bytes([len(hb)]) + hb + struct.pack(">H", port))
        h = _recv_exact(s, 10)
        ok("proxy")
        code = h[1]
        if code != 0:
            return fail(REVERSE_VERDICTS.get(code, "general") or "general", "SOCKS5 reply %d" % code)
        ok("verdict", "the Iran side accepted %s:%d and connected" % (host, port))
        s.sendall(("GET / HTTP/1.0\r\nHost: %s:%d\r\nConnection: close\r\n\r\n" % (host, port)).encode())
        data, end = b"", time.time() + min(timeout, 8)
        s.settimeout(1.0)
        while time.time() < end and len(data) < 65536:
            try:
                chunk = s.recv(8192)
            except socket.timeout:
                if data:
                    break
                continue
            if not chunk:
                break
            data += chunk
        line = data.split(b"\n", 1)[0].decode("latin-1", "replace").strip()[:120]
        if not data:
            return fail("no_data", "connected, but the service sent nothing within %d s (it may need TLS or another protocol)" % min(timeout, 8))
        ok("data", "%d bytes came back" % len(data))
        return {"ok": True, "failed": None, "detail": "", "steps": steps, "bytes": len(data), "first_line": line}
    except socket.timeout:
        return fail("unreachable", "no answer in time - the tunnel may be down or the Iran side not answering")
    except (OSError, EOFError) as e:
        return fail("proxy_down", str(e))
    finally:
        if s is not None:
            try:
                s.close()
            except OSError:
                pass


def api_reverse_test(req, name):
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    if inst.role != "server" or not cfg.get("reverse_socks_listen"):
        raise ApiError(409, "the reverse SOCKS5 is not enabled on this tunnel")
    d = req.json if isinstance(req.json, dict) else {}
    try:
        return reverse_probe(cfg, d.get("target", ""))
    except ValueError as e:
        raise ApiError(400, str(e))


def api_uplink_test(req, name):
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    if inst.role != "client" or cfg.get("uplink_mode") != "split":
        raise ApiError(409, "this tunnel does not use the split uplink")
    return uplink_probe(cfg)


def _core_cap_ok(role, cap):
    """True unless the installed core is known to lack capability `cap`."""
    binp = os.path.join(CORE_BIN_DIR, "shadow-split-%s" % role)
    if not os.access(binp, os.X_OK):
        return True
    rc, out, _ = run([binp, "--capabilities"], timeout=10)
    return rc != 0 or cap in (out or "").split()


def _uplink_core_ok(role):
    """True unless the installed core is known to lack the split uplink."""
    return _core_cap_ok(role, "split-uplink")


def _health_uplink(add, inst, cfg, tag):
    """Split-uplink checks: proxy, uplink connections, spoofed arrivals, RTT, quota share, peer mismatch.
    Each carries a code the UI translates (hc_*/hh_*)."""
    if inst.role == "client" and cfg.get("uplink_mode") == "split":
        if not _uplink_core_ok("client"):
            add("fail", tag + "installed core has no split uplink", "run Update so the core supports uplink_mode=split", "no_core")
            return
        proxy = str(cfg.get("uplink_proxy", UPLINK_PROXY) or "").strip()
        if proxy:
            try:
                socket.create_connection((proxy.rsplit(":", 1)[0], int(proxy.rsplit(":", 1)[1])), 2).close()
                add("ok", tag + "uplink proxy %s is reachable" % proxy, "", "proxy_ok", {"proxy": proxy})
            except (OSError, ValueError):
                add("fail", tag + "uplink proxy %s is not reachable" % proxy,
                    "start the proxy (Xray/V2Ray) or fix the address in the tunnel's uplink settings", "proxy_down", {"proxy": proxy})
        u = read_uplink_stats(inst)
        want = int(cfg.get("uplink_conns", 2) or 2)
        if u is None:
            add("warn", tag + "no uplink statistics yet", "wait a few seconds after (re)starting the tunnel, then use Test uplink", "no_stats")
        else:
            up = int(u.get("uplink_connected", 0))
            add("ok" if up >= want else ("warn" if up else "fail"), tag + "uplink connections up: %d of %d" % (up, want),
                "" if up >= want else "use Test uplink to see which step fails (proxy, server port or key)", "conns", {"up": up, "want": want})
            if u.get("downlink_bytes_spoof", 0) == 0 and up:
                add("warn", tag + "no spoofed downlink packets have arrived",
                    "the server's forged packets are not reaching this host: check rp_filter (net.ipv4.conf.all.rp_filter=0) and whether the provider drops inbound spoofed traffic", "no_downlink")
            else:
                add("ok", tag + "spoofed downlink packets are arriving", "", "downlink_ok")
            if u.get("uplink_rtt_ms"):
                add("ok", tag + "uplink round trip %d ms through the proxy" % u["uplink_rtt_ms"], "", "rtt", {"ms": int(u["uplink_rtt_ms"])})
            if u.get("downlink_bytes_spoof", 0) > 1_000_000:
                add("ok", tag + "proxy carries %.1f%% of the downloaded bytes" % u.get("proxy_share_pct", 0), "", "share", {"pct": "%.1f" % u.get("proxy_share_pct", 0)})
            if u.get("uplink_reconnects", 0) >= 5:
                add("warn", tag + "the uplink reconnected %d times" % u["uplink_reconnects"], "the proxy or the path to the server is unstable", "flaps", {"n": int(u["uplink_reconnects"])})
        _health_uplink_peer(add, inst, cfg, tag)
    elif inst.role == "server" and _truthy(cfg.get("uplink_listen")):
        port = int(cfg.get("uplink_port", UPLINK_PORT) or UPLINK_PORT)
        if not _uplink_core_ok("server"):
            add("fail", tag + "installed core has no split uplink", "run Update so the core supports the uplink listener", "no_core")
            return
        if port_listening(port):
            add("ok", tag + "uplink listener is up on TCP %d" % port, "", "listen_ok", {"port": port})
        else:
            add("fail", tag + "nothing listens on TCP %d" % port, "restart the tunnel; check that the port is free", "listen_down", {"port": port})
        add("warn" if False else "ok", tag + "open TCP %d in the firewall / provider panel" % port,
            "split clients connect to this port through their proxy", "fw", {"port": port})
        u = read_uplink_stats(inst)
        if u:
            add("ok" if u.get("uplink_active", 0) else "warn", tag + "uplink connections open: %d" % u.get("uplink_active", 0),
                "" if u.get("uplink_active", 0) else "no split client is connected right now", "srv_conns", {"n": int(u.get("uplink_active", 0))})
            if u.get("uplink_auth_failed", 0) >= 3:
                add("warn", tag + "%d uplink handshakes failed" % u["uplink_auth_failed"],
                    "a client with the wrong pre_shared_key, or a scanner, is knocking on the port", "auth_failed", {"n": int(u["uplink_auth_failed"])})


def _health_uplink_peer(add, inst, cfg, tag):
    """Compare with the paired panel: listener on, same port, same key."""
    if not peer_map().get(inst.name):
        return
    try:
        ov = _peer_request("GET", "/api/sync/overview", tunnel=inst.name, timeout=4)
    except Exception:
        return
    t = next((x for x in (ov.get("tunnels") or []) if isinstance(x, dict) and x.get("name") == inst.name), None)
    if not t:
        return
    if not t.get("uplink_listen"):
        add("fail", tag + "split uplink is on here but the server does not listen for it",
            "on the server turn on 'Accept uplink over TCP' (or save this tunnel again to sync it)", "mm_listen")
    elif t.get("uplink_port") != cfg.get("uplink_port", UPLINK_PORT):
        add("fail", tag + "uplink port differs: here %s, server %s" % (cfg.get("uplink_port", UPLINK_PORT), t.get("uplink_port")),
            "set the same uplink port on both sides", "mm_port", {"here": cfg.get("uplink_port", UPLINK_PORT), "there": t.get("uplink_port")})
    if t.get("key_fp") and t["key_fp"] != fingerprint(str(cfg.get("pre_shared_key", ""))):
        add("fail", tag + "pre_shared_key differs from the server's (the uplink handshake will fail)",
            "copy the key from one panel to the other", "mm_key")


def _health_data_pipeline(add, inst, tag, st):
    """Where does this tunnel's handshake / traffic / agent data come from, and
    which link of that chain is broken? Every number on a tunnel card depends
    on the core reporting its statistics, so name the exact missing piece."""
    path = core_stats_path(inst.name)
    d = None
    try:
        age = time.time() - os.path.getmtime(path)
        d = read_core_file(inst.name)
    except OSError:
        age = None
    if d:
        add("ok", tag + "core statistics are flowing (stats file, %ds old)" % int(age))
        ovfl = int(d.get("raw_kernel_ovfl") or 0)
        if ovfl > 0:
            add("warn", tag + "kernel dropped %d raw socket packet(s) (SO_RXQ_OVFL)" % ovfl,
                "raise kernel socket buffers: sysctl -w net.core.rmem_max=8388608 net.core.wmem_max=8388608")
        return
    if age is not None:
        add("warn", tag + "core stats file is stale (%ds old)" % int(age),
            "the core stopped updating it - restart the tunnel; if it persists, check the service log")
        return
    # No file at all: find out which link is missing.
    binp = "/usr/local/bin/shadow-split-%s" % inst.role
    rc, out, _ = run([binp, "--capabilities"], timeout=10)
    caps = (out or "").split()
    if rc != 0 or "stats" not in caps:
        add("fail", tag + "installed core is an old build (no statistics)",
            "run Update (shadowsplit update) on this server so the core reports statistics")
        return
    rc, env, _ = run([SYSTEMCTL, "show", "-p", "Environment", inst.unit])
    if "SHADOW_STATS_FILE" not in (env or ""):
        add("fail", tag + "the service unit has no SHADOW_STATS_FILE",
            "the unit predates this version - run Update so it is regenerated, then restart the tunnel")
        return
    pid = st.get("pid") or 0
    started = int(st.get("uptime") or 0)
    if started < 30:
        add("warn", tag + "waiting for the first statistics (service started %ds ago)" % started)
        return
    add("fail", tag + "the core runs but wrote no stats file",
        "check /run/shadow-split exists and is writable by the shadow-split user: ls -ld /run/shadow-split")


def api_health(req):
    role = get_role()
    checks = []

    def add(level, title, hint="", code=None, args=None):
        c = {"level": level, "title": title, "hint": hint}
        if code:
            c["code"], c["args"] = code, args or {}
        checks.append(c)

    if not role:
        add("fail", "Not installed", "run install.sh")
        return {"checks": checks}
    binp = "/usr/local/bin/shadow-split-%s" % role
    add("ok" if os.access(binp, os.X_OK) else "fail", "Binary %s" % binp)
    add("ok" if os.path.exists(os.path.join(UNIT_DIR, "shadow-split-%s@.service" % role)) else "warn",
        "Template unit for panel-created tunnels", "re-run install.sh to add it")
    rc, out, _ = run([SYSTEMCTL, "show", "-p", "AmbientCapabilities,User", "shadow-split-%s.service" % role])
    add("ok" if "cap_net_raw" in out.lower() else "warn", "Service has CAP_NET_RAW (needed for raw sockets)")
    mon = systemd_show(["shadow-split-monitor.service"]).get("shadow-split-monitor.service", {})
    add("ok" if mon.get("ActiveState") == "active" else "warn", "Monitor service", "systemctl start shadow-split-monitor")
    for name in ("all", "default"):
        v = read_text("/proc/sys/net/ipv4/conf/%s/rp_filter" % name).strip()
        if v == "1":
            add("warn", "rp_filter=1 on '%s'" % name,
                "strict reverse-path filtering can drop packets whose spoofed source is not routed via the arrival interface")
    for kname in ("rmem_max", "wmem_max"):
        v = read_text("/proc/sys/net/core/%s" % kname).strip()
        if v.isdigit() and int(v) < 2097152:
            add("warn", "net.core.%s is %d bytes (< 2 MiB)" % (kname, int(v)),
                "small kernel socket buffers cap high-speed raw socket bursts; raise with: sysctl -w net.core.rmem_max=8388608 net.core.wmem_max=8388608")
    props = systemd_show([i.unit for i in instances()])
    for inst in instances():
        cfg = inst.cfg()
        tag = "[%s] " % inst.name
        st = unit_status(inst, props)
        add("ok" if st["active"] == "active" else "fail", tag + "service %s" % st["active"])
        missing = [k for k in ("real_ip", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip", "data_port", "icmp_id",
                               "pre_shared_key", "interface") if k not in cfg]
        add("ok" if not missing else "fail", tag + "config has all required fields", ", ".join(missing))
        if cfg.get("interface") and not os.path.exists("/sys/class/net/%s" % cfg["interface"]):
            add("fail", tag + "interface '%s' not found" % cfg["interface"],
                "raw sockets are bound to this interface (SO_BINDTODEVICE); the service fails to start until it exists")
        ok_cfg, detail = check_config_file(inst.role, inst.path)
        if not ok_cfg:
            add("fail", tag + "config rejected by the parser", (detail or "")[:200])
        pool = cfg.get("spoofed_ip_pool") or []
        if pool and cfg.get("spoofed_ip") not in pool:
            add("warn", tag + "spoofed IP is not in the pool", "with a pool set, only pool addresses are used")
        if inst.role == "client" and st["active"] == "active":
            ok = port_listening(cfg.get("socks5_port", 0), True)
            add("ok" if ok else "fail", tag + "SOCKS5 listening on 127.0.0.1:%s" % cfg.get("socks5_port"))
        if st["active"] == "active":
            _health_data_pipeline(add, inst, tag, st)
        if cfg.get("uplink_mode") == "split" or _truthy(cfg.get("uplink_listen")):
            _health_uplink(add, inst, cfg, tag)
    _health_foreign(add, instances())
    add("ok", "pre_shared_key authenticates every packet (HMAC-SHA256)",
        "both sides must share the identical key; packets failing authentication are dropped")
    return {"checks": checks}


_DIAG_FIELDS = ("pre_shared_key", "data_port", "socks5_port", "interface", "tunnel_count",
                "rto_min_ms", "max_retries", "reorder_tolerance_ms", "mtu", "initial_cwnd", "icmp_id",
                "real_ip", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip")


def _parser_field(detail):
    """Best-effort: pull the offending field name out of a parser error."""
    for f in _DIAG_FIELDS:
        if f in (detail or ""):
            return f
    return ""


def api_diagnose(req):
    """Tunnel-path doctor. Optional body {name, link}.

    Walks the whole path a tunnel depends on - config validity, config
    self-consistency, the kernel/interface environment that spoofed packets
    need, service state, peer reachability - and, when the operator pastes the
    OTHER host's setup link, compares the two configs field by field. Each
    finding names the config field at fault and how to fix it, so a failed
    setup points straight at the wrong setting instead of a raw log."""
    role = get_role()
    if not role:
        raise ApiError(409, "not installed")
    body = req.json if isinstance(req.json, dict) else {}
    name = str(body.get("name", "main")).strip() or "main"
    inst = _inst_or_404(name)
    cfg = inst.cfg()
    tcp = str(cfg.get("transport", "spoof")).lower() == "tcp"

    F = []

    def add(level, field, title, detail="", fix=""):
        F.append({"level": level, "field": field or "", "title": title,
                  "detail": detail or "", "fix": fix or ""})

    def safe(fn):
        try:
            fn()
        except Exception as e:                       # one broken probe must not abort the report
            add("warn", "", "a diagnostic check could not run", str(e))

    # 1 - does the binary's own parser accept the file? -----------------------
    def c_parser():
        ok, detail = check_config_file(role, inst.path)
        if ok:
            add("ok", "", "config is accepted by the %s parser" % role)
        else:
            add("fail", _parser_field(detail), "config rejected by the parser", detail,
                "fix the field named above and save")
    safe(c_parser)

    # 2 - config self-consistency --------------------------------------------
    def c_consistency():
        if cfg.get("real_ip") and cfg.get("real_ip") == cfg.get("peer_real_ip"):
            add("fail", "peer_real_ip", "real_ip and peer_real_ip are identical",
                "both ends are set to the same real address",
                "peer_real_ip must be the OTHER host's real IP")
        if not tcp and cfg.get("spoofed_ip") and cfg.get("spoofed_ip") == cfg.get("peer_spoofed_ip"):
            add("fail", "peer_spoofed_ip", "spoofed_ip and peer_spoofed_ip are identical",
                "each side must forge a different source address",
                "set peer_spoofed_ip to the source the peer forges (its spoofed_ip)")
        pool = cfg.get("spoofed_ip_pool") or []
        if not tcp and pool and cfg.get("spoofed_ip") not in pool:
            add("warn", "spoofed_ip_pool", "spoofed_ip is not in spoofed_ip_pool",
                "when a pool is set only pool addresses are used",
                "add spoofed_ip to the pool, or clear the pool")
    safe(c_consistency)

    # 3 - interface the raw sockets bind to (spoof mode only) -----------------
    def c_iface():
        if tcp:
            add("ok", "transport", "transport=tcp (standard socket; no raw sockets / spoofing)")
            return
        iface = cfg.get("interface") or ""
        if not iface:
            add("fail", "interface", "interface is empty",
                "raw sockets must bind to a device", "set interface to a real NIC (see: ip link)")
            return
        if not os.path.exists("/sys/class/net/%s" % iface):
            add("fail", "interface", "interface '%s' does not exist" % iface,
                "raw sockets are bound to it (SO_BINDTODEVICE); the service fails to start",
                "set interface to a device that exists (ip -o link)")
            return
        add("ok", "interface", "interface '%s' exists" % iface)
        det = detect_iface(cfg.get("real_ip", "")) if cfg.get("real_ip") else ""
        if det and det != iface:
            add("warn", "interface", "interface '%s' does not carry real_ip %s" % (iface, cfg.get("real_ip")),
                "real_ip %s is on '%s'" % (cfg.get("real_ip"), det),
                "usually interface should be the device that owns real_ip")
    safe(c_iface)

    # 4 - reverse-path filtering drops spoofed-source packets ------------------
    def c_rpfilter():
        if tcp:
            return
        iface = cfg.get("interface") or "all"
        for scope in dict.fromkeys(["all", iface]):
            v = read_text("/proc/sys/net/ipv4/conf/%s/rp_filter" % scope).strip()
            if v == "1":
                add("fail", "interface", "rp_filter=1 on '%s'" % scope,
                    "strict reverse-path filtering drops packets whose spoofed source is not routed back via the arrival interface - the most common silent tunnel failure",
                    "on BOTH ends: sysctl -w net.ipv4.conf.%s.rp_filter=2 (loose), and persist it" % scope)
    safe(c_rpfilter)

    # 4b - host firewall dropping incoming ICMP echo-request (e.g. udp2raw) ---
    def c_firewall():
        if tcp:
            return
        ipt_out = ""
        nft_out = ""
        rc, out, _ = run(["iptables", "-S", "INPUT"], timeout=2)
        if rc == 0 and out:
            ipt_out = out
        rc2, out2, _ = run(["nft", "list", "chain", "ip", "filter", "INPUT"], timeout=2)
        if rc2 == 0 and out2:
            nft_out = out2
        issues = _detect_firewall_blocks(ipt_out, nft_out, cfg.get("data_port"))
        for title, detail, fix in issues:
            add("fail", "icmp_id", title, detail, fix)
    safe(c_firewall)

    # 5 - capability + service state ------------------------------------------
    def c_service():
        if not tcp:
            rc, out, _ = run([SYSTEMCTL, "show", "-p", "AmbientCapabilities", inst.unit])
            if "cap_net_raw" not in (out or "").lower():
                add("fail", "", "service is missing CAP_NET_RAW",
                    "raw sockets cannot be opened without it", "re-run install.sh to repair the unit")
        st = unit_status(inst, systemd_show([inst.unit]))
        if st.get("active") == "active":
            add("ok", "", "service is active")
        else:
            add("fail", "", "service is %s" % st.get("active", "unknown"),
                "the process is not running", "shadowsplit start, then shadowsplit logs -f")
        if role == "client" and st.get("active") == "active":
            p = cfg.get("socks5_port", 0)
            if port_listening(p, True):
                add("ok", "socks5_port", "SOCKS5 is listening on 127.0.0.1:%s" % p)
            else:
                add("fail", "socks5_port", "SOCKS5 is not listening on 127.0.0.1:%s" % p,
                    "the client proxy never bound - initialisation did not complete",
                    "check shadowsplit logs; another process may hold the port")
    safe(c_service)

    # 6 - can we even reach the peer's real IP? -------------------------------
    def c_reach():
        peer = cfg.get("peer_real_ip")
        if not peer:
            return
        rc, out, err = run(["ping", "-c", "1", "-W", "1", peer], timeout=4)
        if rc == 0:
            add("ok", "peer_real_ip", "peer %s answers ICMP" % peer)
        else:
            add("warn", "peer_real_ip", "peer %s did not answer ICMP" % peer,
                "the peer may be down or ICMP may be filtered (the tunnel can still work if the data path is open)",
                "verify the peer host is up and reachable from here")
    safe(c_reach)

    # 7 - cross-check against the peer's setup link (the decisive check) -------
    link = str(body.get("link", "")).strip()
    if link:
        def c_peer():
            try:
                d = parse_link(link)
            except Exception as e:
                add("fail", "", "could not read the pasted link", str(e),
                    "paste the shadowsplit:// link generated on the OTHER host")
                return
            if d.get("role") != role:
                add("fail", "", "this link is for a %s host, but this host is a %s" % (d.get("role"), role),
                    "the link must be generated on the peer (the opposite role)", "")
                return
            # Symmetric fields - any difference is definitely wrong.
            sym = ["data_port"] + ([] if tcp else ["icmp_id"])
            for k in sym:
                if d.get(k) is not None and str(d.get(k)) != str(cfg.get(k)):
                    add("fail", k, "%s does not match the peer" % k,
                        "peer uses %s, this host has %s" % (d.get(k), cfg.get(k)),
                        "set %s = %s to match the peer" % (k, d.get(k)))
            if d.get("pre_shared_key") and cfg.get("pre_shared_key"):
                if fingerprint(d["pre_shared_key"]) != fingerprint(cfg["pre_shared_key"]):
                    add("fail", "pre_shared_key", "pre_shared_key does not match the peer",
                        "key fingerprints differ (peer %s vs here %s)" % (
                            fingerprint(d["pre_shared_key"]), fingerprint(cfg["pre_shared_key"])),
                        "re-import the peer link, or copy the peer's key exactly")
                else:
                    add("ok", "pre_shared_key", "pre_shared_key matches the peer")
            # Addressing - the link is already oriented for this host, so its
            # values are exactly what this host should have.
            addr = ["real_ip", "peer_real_ip"] + ([] if tcp else ["spoofed_ip", "peer_spoofed_ip"])
            for k in addr:
                if d.get(k) and str(d.get(k)) != str(cfg.get(k)):
                    add("fail", k, "%s does not match the peer's link" % k,
                        "peer link expects %s, this host has %s" % (d.get(k), cfg.get(k)),
                        "set %s = %s (or re-import the link)" % (k, d.get(k)))
        safe(c_peer)
    else:
        add("info", "", "paste the peer's setup link above for a full two-sided check",
            "most setup failures are a client/server mismatch (ports, ICMP id, key, or the spoofed-IP pairing)", "")

    summary = {"ok": 0, "warn": 0, "fail": 0, "info": 0}
    for f in F:
        summary[f["level"]] = summary.get(f["level"], 0) + 1
    return {"findings": F, "summary": summary, "checked": name}


def api_settings_get(req):
    p = load_panel()
    return {"watchdog": read_text(WATCHDOG_FILE).strip() or "off", "bind": p.get("bind"), "port": p.get("port"),
            "tls": bool(p.get("tls")), "path": str(p.get("path") or "")}


def api_watchdog(req):
    v = str(req.json.get("value", ""))
    if v not in ("off", "30m", "1h", "6h", "12h", "24h"):
        raise ApiError(400, "invalid value")
    rc, out, err = run([CTL, "watchdog", v], timeout=30)
    if rc:
        raise ApiError(500, (err or out).strip()[:300])
    return {"ok": True, "watchdog": v}


def api_password(req):
    old, new = str(req.json.get("old", "")), str(req.json.get("new", ""))
    p = load_panel()
    if not check_pw(old, p.get("pw", {})):
        raise ApiError(403, "wrong current password")
    if len(new) < 10:
        raise ApiError(400, "new password must be at least 10 characters")
    p["pw"] = hash_pw(new)
    save_panel(p)
    with SESS_LOCK:
        keep = _skey(req.token)
        for k in [k for k in SESSIONS if k != keep]:
            del SESSIONS[k]
        _save_sessions()
    return {"ok": True}


def api_mtu(req):
    """Path-MTU probe to the peer (DF-set ICMP, binary search) + a recommended
    tunnel mtu.  Linux only (uses `ping -M do`)."""
    inst = _inst_or_404(str((req.json or {}).get("name", "main")))
    cfg = inst.cfg()
    peer = cfg.get("peer_real_ip")
    if not peer or not v_ip(peer):
        raise ApiError(400, "no valid peer_real_ip configured")

    def fits(payload):
        rc, _o, _e = run(["ping", "-M", "do", "-s", str(payload), "-c", "1", "-W", "1", peer], timeout=4)
        return rc == 0

    lo, hi = 500, 1472  # ICMP payload; +28 (IP20+ICMP8) = MTU; 1472 -> 1500
    if not fits(lo):
        raise ApiError(502, "no DF-ping reply from %s - is it reachable and is ICMP allowed through?" % peer)
    best = lo
    while lo <= hi:
        mid = (lo + hi) // 2
        if fits(mid):
            best = mid; lo = mid + 1
        else:
            hi = mid - 1
    path_mtu = best + 28
    # Tunnel overhead (spoof/UDP): IP20 + UDP8 + ShadowPacket header20 + HMAC16.
    overhead = 64
    recommended = max(512, min(1400, path_mtu - overhead))
    return {"peer": peer, "path_mtu": path_mtu, "recommended_mtu": recommended,
            "current_mtu": cfg.get("mtu"), "overhead": overhead}


def _restart_panel_soon():
    # Return the HTTP response first, then restart (which kills this process).
    threading.Timer(1.0, lambda: run([CTL, "panel", "restart"], timeout=30)).start()


def _install_custom_cert(cert_path, key_path):
    """Validate and install an admin-supplied certificate/key pair (e.g. a
    real domain's Let's Encrypt cert, already uploaded to the server),
    replacing the self-signed one at ETC/panel.crt + ETC/panel.key so
    browsers stop warning about an untrusted/self-signed certificate."""
    for label, path in (("certificate", cert_path), ("private key", key_path)):
        if not path or not os.path.isfile(path):
            raise ApiError(400, "%s file not found: %s" % (label, path or "(empty)"))
    try:
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(cert_path, key_path)
    except ssl.SSLError as e:
        raise ApiError(400, "invalid certificate/key pair: %s" % e)
    except OSError as e:
        raise ApiError(400, "could not read certificate/key: %s" % e)
    atomic_write(os.path.join(ETC, "panel.crt"), read_text(cert_path), 0o644)
    atomic_write(os.path.join(ETC, "panel.key"), read_text(key_path), 0o600)


def api_panel_cfg(req):
    """Change the panel's own bind address / port / path / TLS, then restart it.
    The caller will have to reconnect on the new address."""
    d = req.json if isinstance(req.json, dict) else {}
    p = load_panel()
    changed = []
    if "port" in d:
        n = as_int(d.get("port"), 1, 65535)
        if not n:
            raise ApiError(400, "port must be 1-65535")
        p["port"] = n; changed.append("port")
    if "bind" in d:
        b = str(d.get("bind", "")).strip()
        if not v_ip(b):
            raise ApiError(400, "bind must be an IPv4 address")
        p["bind"] = b; changed.append("bind")
    if "tls" in d:
        p["tls"] = bool(d.get("tls")); changed.append("tls")
    if "path" in d:
        path = str(d.get("path", "")).strip().strip("/")
        if path and not re.match(r"^[A-Za-z0-9_-]{1,64}$", path):
            raise ApiError(400, "path may only contain letters, digits, _ and -")
        p["path"] = path; changed.append("path")
    custom_cert = "cert_path" in d or "key_path" in d
    if custom_cert:
        cert_path = str(d.get("cert_path", "")).strip()
        key_path = str(d.get("key_path", "")).strip()
        if not cert_path or not key_path:
            raise ApiError(400, "both the certificate and private key paths are required")
        _install_custom_cert(cert_path, key_path)
        p["tls"] = True
        changed += ["cert", "tls"]
    if not changed:
        raise ApiError(400, "nothing to change")
    save_panel(p)
    if p.get("tls") and not custom_cert:
        cert, key = os.path.join(ETC, "panel.crt"), os.path.join(ETC, "panel.key")
        if not (os.path.isfile(cert) and os.path.isfile(key)):
            # Generate self-signed cert in-process (calling `shadowsplitctl panel tls on`
            # would restart this panel synchronously before the HTTP response is sent).
            ip_s = detect_ip() or "127.0.0.1"
            san = "IP:127.0.0.1,IP:%s" % ip_s if v_ip(ip_s) else "IP:127.0.0.1"
            run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                 "-nodes", "-days", "3650", "-subj", "/CN=shadow-split-panel",
                 "-addext", "subjectAltName=" + san, "-keyout", key, "-out", cert], timeout=30)
            try:
                os.chmod(key, 0o600); os.chmod(cert, 0o644)
            except OSError:
                pass
    _restart_panel_soon()
    url = panel_url(p)  # panel_url() already appends the path
    return {"ok": True, "changed": changed, "bind": p.get("bind"), "port": p.get("port"),
            "tls": bool(p.get("tls")), "path": p.get("path", ""),
            "note": "panel is restarting - reconnect on %s" % url}


def api_panel_restart_now(req):
    """Restart the panel process itself, unconditionally (no config change)."""
    _restart_panel_soon()
    return {"ok": True, "note": "panel is restarting"}


def api_core_restart(req):
    """Restart every tunnel instance's systemd unit (the Rust client/server
    process) - not the panel. Mirrors candyctl/shadowsplitctl 'restart' for all."""
    results = []
    for inst in instances():
        rc, out, err = ctl("restart", inst.unit)
        results.append({"name": inst.name, "ok": rc == 0, "error": (err or out).strip()[:200] if rc else ""})
    return {"ok": all(r["ok"] for r in results), "results": results}


def api_panel_toggle(req):
    """Enable (autostart) or disable (stop + no autostart) the panel."""
    on = bool((req.json or {}).get("on", True))
    if on:
        rc, out, err = run([CTL, "panel", "enable"], timeout=30)
        if rc:
            raise ApiError(500, (err or out or "failed").strip()[:300])
        return {"ok": True, "enabled": True}
    # Disable stops this very process, so return first, then disable.
    threading.Timer(1.0, lambda: run([CTL, "panel", "disable"], timeout=30)).start()
    return {"ok": True, "enabled": False, "note": "panel is being disabled; this session will end"}


# ── peer sync (two panels paired by a shared token) ─────────────────────────

def _socks5_connect(proxy_host, proxy_port, dest_host, dest_port, timeout, auth=None):
    """Open `dest_host:dest_port` through a SOCKS5 CONNECT via `proxy_host:proxy_port`
    (no auth). Used only for the panel-to-panel sync HTTP call below - never for
    tunnel data, which the Rust core handles entirely on its own."""
    sock = socket.create_connection((proxy_host, proxy_port), timeout=timeout)
    try:
        sock.settimeout(timeout)
        sock.sendall(b"\x05\x02\x00\x02" if auth else b"\x05\x01\x00")   # ver5; no-auth (+ user/password when given)
        resp = _socks_recv_exact(sock, 2)
        if resp[0:1] != b"\x05" or resp[1:2] not in (b"\x00", b"\x02"):
            raise OSError("SOCKS5 proxy refused the offered auth methods (reply %r)" % resp)
        if resp[1:2] == b"\x02":
            if not auth:
                raise OSError("SOCKS5 proxy wants a user name and password")
            ub, pb = auth[0].encode(), auth[1].encode()
            sock.sendall(b"\x01" + bytes([len(ub)]) + ub + bytes([len(pb)]) + pb)
            if _socks_recv_exact(sock, 2)[1:2] != b"\x00":
                raise OSError("SOCKS5 proxy rejected the user name / password")
        host_b = dest_host.encode()
        req = b"\x05\x01\x00\x03" + bytes([len(host_b)]) + host_b + struct.pack(">H", dest_port)
        sock.sendall(req)
        head = _socks_recv_exact(sock, 4)
        if head[1:2] != b"\x00":
            raise OSError("SOCKS5 CONNECT failed (code %d)" % head[1])
        atyp = head[3]
        if atyp == 1:
            _socks_recv_exact(sock, 4 + 2)
        elif atyp == 4:
            _socks_recv_exact(sock, 16 + 2)
        elif atyp == 3:
            n = _socks_recv_exact(sock, 1)[0]
            _socks_recv_exact(sock, n + 2)
        else:
            raise OSError("SOCKS5 CONNECT: bad address type %d" % atyp)
        return sock
    except Exception:
        sock.close()
        raise


def _socks_recv_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise OSError("SOCKS5 proxy closed the connection")
        buf += chunk
    return buf


def _http_over_socket(sock, method, host, path, headers, body, timeout):
    """Minimal HTTP/1.1 client over an already-connected socket. Both ends of a
    sync call are this same panel, which always sends an explicit Content-Length
    (never chunked), so a full RFC-compliant client is not needed."""
    sock.settimeout(timeout)
    hdr = {"Host": host, "Connection": "close"}
    hdr.update(headers or {})
    if body is not None:
        hdr["Content-Length"] = str(len(body))
    lines = ["%s %s HTTP/1.1" % (method, path)]
    lines += ["%s: %s" % (k, v) for k, v in hdr.items()]
    req = ("\r\n".join(lines) + "\r\n\r\n").encode()
    sock.sendall(req + (body or b""))
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            raise OSError("connection closed before headers were received")
        buf += chunk
    head, _, rest = buf.partition(b"\r\n\r\n")
    lines = head.decode("iso-8859-1").split("\r\n")
    status = int(lines[0].split()[1])
    clen, chunked = None, False
    for line in lines[1:]:
        if line.lower().startswith("content-length:"):
            clen = int(line.split(":", 1)[1].strip())
        if line.lower().startswith("transfer-encoding:") and "chunked" in line.lower():
            chunked = True
    body_buf = rest
    if clen is not None:
        while len(body_buf) < clen:
            chunk = sock.recv(4096)
            if not chunk:
                break
            body_buf += chunk
        body_buf = body_buf[:clen]
    else:
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            body_buf += chunk
        if chunked:
            body_buf = _dechunk(body_buf)
    return status, body_buf


def _dechunk(b):
    out = b""
    while b:
        size_line, _, b = b.partition(b"\r\n")
        try:
            n = int(size_line.split(b";")[0].strip() or b"0", 16)
        except ValueError:
            break
        if n == 0:
            break
        out += b[:n]
        b = b[n + 2:]
    return out


_PEER_LAST_ROUTE = {"route": "", "at": 0}
_PEER_STATE = {}     # peer id -> last contact with that panel: {"ok", "route", "at", "error"}
_SYNC_LAST = {}      # tunnel -> outcome of its last config push: {"ok", "at", "error"}
PEER_LOCK = threading.RLock()


def peer_last_route(pid=None):
    r = (_PEER_STATE.get(pid) if pid else _PEER_LAST_ROUTE) or {}
    return r.get("route", "") if r.get("at") and time.time() - r["at"] < 120 else ""


def _peer_once(proxy, host, port, https, method, req_path, headers, data, timeout):
    """One connection attempt. `proxy` is (host, port) for a SOCKS5 hop, or None
    for a direct connection. Returns (status, raw_body); raises on a
    connection/transport failure so the caller can fall back to another route."""
    if proxy:
        sock = _socks5_connect(proxy[0], proxy[1], host, port, timeout)
    else:
        sock = socket.create_connection((host, port), timeout=timeout)
    try:
        if https:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE  # panels usually use self-signed certs
            sock = ctx.wrap_socket(sock, server_hostname=host)
        return _http_over_socket(sock, method, "%s:%s" % (host, port), req_path, headers, data, timeout)
    finally:
        try:
            sock.close()
        except Exception:
            pass


def _peer_routes(p):
    """Ordered list of (label, proxy_or_None) to reach the peer panel:
      1. through a local tunnel's own SOCKS5 proxy (only this node's client tunnels that
         are actually listening): the tunnel already works between the two hosts, so it
         is the most reliable path and needs no extra open port;
      2. through the SOCKS5 proxy configured in Settings;
      3. direct panel-to-panel (last: when the panel port is filtered it only costs timeouts).
    Only panel-sync HTTP uses this; tunnel data never touches it."""
    routes = []
    for inst in instances():
        if inst.role != "client":
            continue
        try:
            sp = int(inst.cfg().get("socks5_port") or 0)
        except (TypeError, ValueError):
            sp = 0
        if sp and port_listening(sp, True):
            routes.append(("tunnel:%s" % inst.name, ("127.0.0.1", sp)))
    proxy = str(p.get("sync_proxy") or "").strip()
    if proxy:
        ph, _, pp = proxy.partition(":")
        try:
            routes.append(("proxy", (ph, int(pp or "1080"))))
        except ValueError:
            pass
    routes.append(("direct", None))
    return routes


# ------------------------------------------------------- per-tunnel peers --
# panel.json keeps  "peers": {tunnel_name: {"peer_url", "sync_token", "sync_proxy"}}.
# A "peer panel" is identified by its URL: tunnels that point at the same URL share
# one token, one proxy and one connection (kept equal on every write); tunnels with
# different URLs never see each other's traffic.  The old single peer_url/sync_token
# at the top level is moved here once (migrate_peers) and still read until then.
def _norm_url(u):
    return str(u or "").strip().rstrip("/")


def peer_id(url):
    return hashlib.sha256(_norm_url(url).lower().encode()).hexdigest()[:10]


def _valid_peer(c):
    return isinstance(c, dict) and bool(c.get("peer_url")) and bool(c.get("sync_token"))


def _legacy_entry(p):
    c = {"peer_url": _norm_url(p.get("peer_url")), "sync_token": str(p.get("sync_token") or ""),
         "sync_proxy": str(p.get("sync_proxy") or "")}
    return c if (c["peer_url"] or c["sync_token"] or c["sync_proxy"]) else None


def _tunnel_names():
    return [i.name for i in instances()]


def peer_map(p=None):
    """tunnel -> complete peer config.  Never exposed through an API."""
    p = load_panel() if p is None else p
    peers = p.get("peers")
    if isinstance(peers, dict):
        return {str(n): c for n, c in peers.items() if _valid_peer(c)}
    leg = _legacy_entry(p)   # not migrated yet: the old peer applied to every tunnel
    if leg and _valid_peer(leg):
        return {n: dict(leg) for n in (set(_tunnel_names()) | {"main"})}
    return {}


def _default_tunnel(names=None):
    names = _tunnel_names() if names is None else names
    return "main" if (not names or "main" in names) else names[0]


def migrate_peers():
    """Move the old panel-level peer into per-tunnel storage, once.  A complete
    old peer was syncing every tunnel, so it is kept for every existing tunnel
    (they can be unpaired one by one); a half-filled one goes to 'main' only.
    The previous panel.json is kept next to it as panel.json.pre-peers."""
    with PEER_LOCK:
        p = load_panel()
        leg = _legacy_entry(p)
        if not leg:
            return False
        names = _tunnel_names()
        peers = dict(p.get("peers")) if isinstance(p.get("peers"), dict) else {}
        targets = (names or ["main"]) if _valid_peer(leg) else [_default_tunnel(names)]
        for n in targets:
            peers.setdefault(n, dict(leg))
        bak = PANEL_JSON + ".pre-peers"
        if not os.path.exists(bak):
            atomic_write(bak, read_text(PANEL_JSON), 0o600)
        for k in ("peer_url", "sync_token", "sync_proxy"):
            p.pop(k, None)
        p["peers"] = peers
        save_panel(p)
        return True


def _peers_update(fn):
    with PEER_LOCK:
        migrate_peers()
        p = load_panel()
        peers = dict(p["peers"]) if isinstance(p.get("peers"), dict) else {}
        out = fn(peers)
        p["peers"] = peers
        save_panel(p)
        return out


def _group_sync(peers, url, token, proxy):
    key = _norm_url(url).lower()
    for c in peers.values():
        if _norm_url(c.get("peer_url")).lower() == key and c.get("sync_token"):
            c["sync_token"], c["sync_proxy"] = token, proxy


def _check_proxy(sp):
    sp = str(sp or "").strip()
    if sp:
        host, _, port = sp.partition(":")
        if not host or not port.isdigit() or not (1 <= int(port) <= 65535):
            raise ApiError(400, "sync_proxy must look like host:port")
    return sp


def _check_peer_url(u):
    u = _norm_url(u)
    if not (u.startswith("http://") or u.startswith("https://")) or not urllib.parse.urlparse(u).hostname:
        raise ApiError(400, "peer_url must start with http:// or https://")
    return u


def peers_pair(names, url, token="", proxy=None, generate=False):
    """Pair the given tunnels with the panel at `url`.  If another tunnel already
    uses that URL its token/proxy are reused, so one panel = one token."""
    url = _check_peer_url(url)
    if proxy is not None:
        proxy = _check_proxy(proxy)
    names = list(dict.fromkeys(str(n) for n in (names or [])))
    if not names:
        raise ApiError(400, "choose at least one tunnel")
    known = set(_tunnel_names())
    for n in names:
        if n not in known:
            raise ApiError(404, "unknown tunnel: %s" % n)
    token = str(token or "").strip()
    reveal = []

    def go(peers):
        t, px = token, proxy
        same = [c for c in peers.values() if _valid_peer(c) and _norm_url(c["peer_url"]).lower() == url.lower()]
        if generate and same and not t:
            # Already paired with this panel: reuse its token.  Generating a new one
            # here used to rotate EVERY tunnel paired with that panel on this side
            # only, so the other panel rejected them all ("sync auth failed").
            t = same[0]["sync_token"]
        elif generate:
            t = secrets.token_urlsafe(32)
            reveal.append(t)
        elif not t:
            t = same[0]["sync_token"] if same else ""
            if not t:
                raise ApiError(400, "a shared token is required: paste the other panel's token or generate one")
        if px is None:
            px = same[0].get("sync_proxy", "") if same else ""
        for n in names:
            peers[n] = {"peer_url": url, "sync_token": t, "sync_proxy": px}
        _group_sync(peers, url, t, px)
    _peers_update(go)
    with AGENT_LOCK:
        st = agent_state_all()
        stale = [n for n in names if ((st.get(n) or {}).get("sync") or {}).get("state") == "unpaired"]
        for n in stale:
            st[n].pop("sync", None)
        if stale:
            _agent_save_state(st)
    return reveal[0] if reveal else None


def peers_unpair(names=None, pid=None):
    """Remove the pairing of the given tunnels, or of every tunnel on one panel."""
    names = set(str(n) for n in (names or []))
    gone = []

    def go(peers):
        for n, c in list(peers.items()):
            if n in names or (pid and peer_id(c.get("peer_url")) == pid):
                gone.append(n)
                del peers[n]
    _peers_update(go)
    now = time.time()
    with AGENT_LOCK:
        st = agent_state_all()
        for n in gone:
            _SYNC_LAST.pop(n, None)
            if n in st:
                st[n]["sync"] = {"state": "unpaired", "at": now}
        _agent_save_state(st)
    return gone


def _note_sync(tunnel, ok, error="", queued=False):
    _SYNC_LAST[tunnel] = {"ok": bool(ok), "at": time.time(), "error": str(error or "")[:200], "queued": bool(queued)}


def sync_tunnels_for_token(tok):
    """Tunnels of THIS panel whose pairing uses the token the caller presented.
    An empty set means the token is unknown.  Every stored token is compared, in
    constant time per comparison, so timing doesn't reveal which one matched."""
    tb = str(tok or "").encode("utf-8", "replace")
    allowed = set()
    for n, c in peer_map().items():
        if hmac.compare_digest(tb, str(c["sync_token"]).encode("utf-8", "replace")):
            allowed.add(n)
    return allowed


def _peer_attempts(peer, host, pid):
    """(label, socks_proxy_or_None, host_to_connect_to) in the order to try.  When a local tunnel's
    far end IS the peer host, a "tunnel-lo:<name>" attempt comes first: it asks the tunnel's far end to
    connect to ITS OWN 127.0.0.1:<panel port>, which works for a panel bound to loopback (the default)
    and for a filtered public port.  The route that worked within the last 15 minutes is tried first."""
    attempts = []
    paired = [n for n, c in peer_map().items() if peer_id(c.get("peer_url", "")) == pid]
    for label, proxy in _peer_routes(peer):
        if label.startswith("tunnel:"):
            name = label.split(":", 1)[1]
            inst = find_inst(name)
            try:
                far = str((inst.cfg().get("peer_real_ip") if inst else "") or "")
            except Exception:
                far = ""
            # the peer panel of a tunnel runs on that tunnel's far end, so a tunnel this peer is paired
            # with always gets the loopback attempt, even when the address in the URL is wrong
            if far and (far == host or name in paired):
                attempts.append(("tunnel-lo:" + name, proxy, "127.0.0.1"))
        attempts.append((label, proxy, host))
    st = _PEER_STATE.get(pid) or {}
    if st.get("ok") and st.get("route") and time.time() - st.get("at", 0) < 900:
        norm = lambda l: l.replace("-lo:", ":")
        attempts.sort(key=lambda a: 0 if norm(a[0]) == norm(st["route"]) else 1)     # stable: keeps the rest in order
    return attempts


def _heal_peer_url(old_url, tunnel, host):
    """The loopback route through `tunnel` reached the peer although the stored address differs from the
    tunnel's far end: the address was wrong (typo, other IP).  Point the pairing at the far end."""
    inst = find_inst(tunnel)
    try:
        far = str((inst.cfg().get("peer_real_ip") if inst else "") or "")
        if not far or far == host or not ipaddress.ip_address(far).is_global:
            return ""
    except (ValueError, AttributeError):
        return ""
    u = urllib.parse.urlparse(old_url)
    new = urllib.parse.urlunparse(u._replace(netloc=("[%s]" % far if ":" in far else far) + (":%d" % u.port if u.port else "")))
    with PEER_LOCK:
        p = load_panel()
        hit = False
        for c in (p.get("peers") or {}).values():
            if isinstance(c, dict) and _norm_url(c.get("peer_url")) == _norm_url(old_url):
                c["peer_url"] = new
                hit = True
        if hit:
            save_panel(p)
    return ("peer address corrected: %s -> %s" % (old_url, new)) if hit else ""


def _route_hint(errors):
    text = " ".join(errors)
    hints = []
    if "refused" in text or "Errno 111" in text:
        hints.append("connection refused: the other panel listens only on 127.0.0.1 or is down - set Settings > Web Panel > bind address to 0.0.0.0 there, or pair from the client side (it reaches the panel through its tunnel)")
    if "EOF" in text or "SSL" in text:
        hints.append("TLS/EOF: the peer may be plain http, a tunnel hop closed the connection, or the panel is bound to 127.0.0.1 - check its bind address")
    if "timed out" in text or "timeout" in text:
        hints.append("timed out: the port is filtered or the host is down")
    return "; ".join(hints)


def _peer_request(method, path, body=None, timeout=8, tunnel=None, peer=None):
    """Call a paired panel.  `peer` is a complete peer config; otherwise the one
    paired with `tunnel` (the old single-peer callers get the 'main' tunnel's)."""
    if peer is None:
        pm = peer_map()
        peer = pm.get(tunnel) if tunnel else (pm.get("main") or (pm[sorted(pm)[0]] if pm else None))
    base = _norm_url((peer or {}).get("peer_url"))
    tok = str((peer or {}).get("sync_token") or "")
    if not base or not tok:
        raise ApiError(400, "peer not paired - pair this tunnel with a peer panel in Settings > Peer Sync")
    pid = peer_id(base)
    data = json.dumps(body).encode() if body is not None else None
    u = urllib.parse.urlparse(base)
    https = u.scheme == "https"
    host = u.hostname or ""
    port = u.port or (443 if https else 80)
    req_path = (u.path.rstrip("/") + path) if u.path else path
    headers = {"X-Sync-Token": tok, "Content-Type": "application/json"}
    # Per-attempt timeout, bounded so the whole fallback chain can't stack up
    # into a long stall when several routes are down.
    per = max(2, min(int(timeout), 6))
    errors = []
    attempts = _peer_attempts(peer, host, pid)
    for label, proxy, ahost in attempts:
        # a filtered direct port must not stall the fallbacks behind it
        tmo = min(per, 3) if (proxy is None and len(attempts) > 1) else per
        try:
            status, raw = _peer_once(proxy, ahost, port, https, method, req_path, headers, data, tmo)
        except Exception as e:
            errors.append("%s: %s" % (label, e))
            continue
        # A real HTTP response (even an error status) means the peer was
        # reached - do not fall through to another route.
        now = time.time()
        _PEER_LAST_ROUTE.update(route=label, at=now)
        _PEER_STATE[pid] = {"ok": True, "route": label, "at": now, "error": ""}
        if label.startswith("tunnel-lo:") and status < 400:
            note = _heal_peer_url(base, label.split(":", 1)[1], host)
            if note:
                _PEER_STATE[pid]["note"] = note
                _PEER_STATE[peer_id(note.split(" -> ")[1])] = dict(_PEER_STATE[pid])
        try:
            parsed = json.loads(raw.decode()) if raw else {}
        except ValueError:
            parsed = {}
        if status == 401 and path.startswith("/api/sync/"):
            err = ApiError(502, "the other panel rejected the sync token: the two panels use different tokens "
                                "(it was changed on one side) - pair again with the same token on both panels")
            err.auth_failed = True
            _PEER_STATE[pid] = {"ok": False, "route": label, "at": now, "error": err.msg, "auth_failed": True}
            raise err
        if status >= 400:
            raise ApiError(502, "peer: %s" % (parsed.get("error") or ("HTTP %d" % status)))
        return parsed
    msg = "peer unreachable (tried %d route(s): %s)" % (len(errors), "; ".join(errors) or "none")
    hint = _route_hint(errors)
    if hint:
        msg += " - " + hint
    _PEER_STATE[pid] = {"ok": False, "route": "", "at": time.time(), "error": msg[:600]}
    raise ApiError(502, msg)


def peers_overview():
    """Everything the Peer Sync tab shows.  Reads cached state only (no network)
    and never includes a token."""
    migrate_peers()
    names = _tunnel_names()
    pm = peer_map()
    ast = agent_state_all()
    groups = {}
    for n in names:
        c = pm.get(n)
        if c:
            g = groups.setdefault(peer_id(c["peer_url"]), {"id": peer_id(c["peer_url"]), "peer_url": c["peer_url"],
                                                          "sync_proxy": c.get("sync_proxy", ""), "tunnels": []})
            cfg = _SYNC_LAST.get(n) or {}
            ag = (ast.get(n) or {}).get("sync") or {}
            if ag.get("state") == "unpaired":
                ag = {}
            ok_times = [x for x in ((cfg.get("at") if cfg.get("ok") else 0),
                                    (ag.get("at") if ag.get("state") == "synced" else 0)) if x]
            g["tunnels"].append({"name": n,
                                 "config": {"ok": cfg.get("ok"), "at": cfg.get("at"), "error": cfg.get("error", ""), "queued": bool(cfg.get("queued"))} if cfg else None,
                                 "agent": {"state": ag.get("state"), "at": ag.get("at"), "error": ag.get("error", "")} if ag else None,
                                 "last_sync": max(ok_times) if ok_times else None})
    out = []
    for pid, g in groups.items():
        st = _PEER_STATE.get(pid) or {}
        g["status"] = {"known": bool(st), "ok": st.get("ok"), "route": st.get("route", ""),
                       "at": st.get("at"), "error": st.get("error", ""), "auth_failed": bool(st.get("auth_failed")),
                       "pull_ago": _pull_ago([t["name"] for t in g["tunnels"]]), "note": st.get("note", "")}
        out.append(g)
    out.sort(key=lambda g: g["peer_url"])
    return {"peers": out, "tunnels": names, "unpaired": [n for n in names if n not in pm]}


def peers_test(tunnel=None, pid=None):
    """Live check of one paired panel (by tunnel or by panel id)."""
    pm = peer_map()
    if tunnel:
        c = pm.get(str(tunnel))
    else:
        c = next((x for x in pm.values() if peer_id(x["peer_url"]) == pid), None)
    if not c:
        raise ApiError(404, "that tunnel/panel is not paired")
    group = sorted(n for n, x in pm.items() if peer_id(x["peer_url"]) == peer_id(c["peer_url"]) and n in set(_tunnel_names()))
    t0 = time.time()
    try:
        r = _peer_request("GET", "/api/sync/overview", timeout=4, peer=c)
    except ApiError as e:
        ago = _pull_ago(group)
        if ago is not None and ago < 45 and not getattr(e, "auth_failed", False):
            # this panel cannot reach the other one (a tunnel only carries client -> server), but the other
            # panel is pulling from here right now: the link works, in that direction
            return {"ok": True, "pulled": True, "pull_ago": ago, "id": peer_id(c["peer_url"]), "route": "pull", "ms": None,
                    "tunnels": {n: True for n in group}}
        return {"ok": False, "id": peer_id(c["peer_url"]), "error": e.msg, "auth_failed": bool(getattr(e, "auth_failed", False)),
                "tunnels": {n: False for n in group}}
    remote = set(str(x.get("name")) for x in (r.get("tunnels") or []) if isinstance(x, dict))
    return {"ok": True, "id": peer_id(c["peer_url"]), "ms": round((time.time() - t0) * 1000),
            "route": peer_last_route(peer_id(c["peer_url"])), "host": r.get("host", ""), "role": r.get("role", ""),
            "build": r.get("build", ""), "remote_tunnels": sorted(remote),
            # False = the other panel does not have this tunnel paired with the same token
            "tunnels": {n: (n in remote) for n in group}}


def api_sync_overview(req):
    """Compact status served to a paired peer (token-authed)."""
    role = get_role()
    insts = instances()
    props = systemd_show([i.unit for i in insts]) if insts else {}
    allowed = getattr(req, "sync_allowed", None)
    tuns = []
    for i in insts:
        if allowed is not None and i.name not in allowed:
            continue
        st = unit_status(i, props)
        c = i.cfg()
        tuns.append({"name": i.name, "active": st.get("active"),
                     "transport": c.get("transport", "spoof"),
                     "data_port": c.get("data_port"), "icmp_id": c.get("icmp_id"),
                     "uplink_mode": c.get("uplink_mode", "direct"), "uplink_listen": _truthy(c.get("uplink_listen")),
                     "uplink_port": c.get("uplink_port", UPLINK_PORT), "key_fp": fingerprint(str(c.get("pre_shared_key", "")))})
    commit = ""
    if os.path.exists(BUILD_INFO):
        for line in read_text(BUILD_INFO).splitlines():
            if line.startswith("commit="):
                commit = line.split("=", 1)[1][:12]
    return {"role": role, "host": socket.gethostname(), "tunnels": tuns, "build": commit}


def _sync_scope(req, name):
    """A peer may only touch the tunnels this panel paired with its token."""
    allowed = getattr(req, "sync_allowed", None)
    if allowed is not None and name not in allowed:
        raise ApiError(403, "tunnel %s is not paired with this peer" % name)


def api_sync_apply(req):
    """Apply a config pushed by the paired peer (token-authed).  Reuses the
    validate -> write -> restart -> rollback path, so a bad push is reverted."""
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name", "main")).strip() or "main"
    _sync_scope(req, name)
    return _sync_apply(name, d)


def _sync_apply(name, d):
    inst = _inst_or_404(name)
    d = {k: v for k, v in d.items() if k in SYNC_FIELDS}
    # real_ip is this host's own address (it may be a private one behind NAT); the
    # sender only knows the public one, so it is never taken from a push.  The
    # sender's address is taken only when it is a public one.
    pr = str(d.get("peer_real_ip") or "")
    try:
        if pr and not ipaddress.ip_address(pr).is_global:
            d.pop("peer_real_ip")
    except ValueError:
        d.pop("peer_real_ip", None)
    cur = inst.cfg()
    clean, errs = validate(inst.role, dict(d), name, cur)
    if not errs and all(_cfg_same(clean, cur, k) for k in d):
        st = unit_status(inst, systemd_show([inst.unit]))
        return {"ok": True, "name": name, "active": st["active"], "warnings": [], "unchanged": True}
    active, warn = apply_edit(inst, d, "synced from peer")
    return {"ok": True, "name": name, "active": active, "warnings": warn}


def _cfg_same(clean, cur, k):
    """Is field k unchanged?  Keys that are only written when non-default count as their default."""
    if k == "uplink_listen":
        return _truthy(clean.get(k)) == _truthy(cur.get(k))
    return clean.get(k) == cur.get(k, UPLINK_PORT if k == "uplink_port" else None)


# Fields that must match on both ends (what peer_view mirrors); everything else is side-local.
SYNC_FIELDS = ("transport", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip", "spoofed_ip_pool", "allowed_peers",
               "data_port", "icmp_id", "tunnel_count", "mtu", "initial_cwnd", "pre_shared_key",
               "uplink_port", "uplink_listen")


def _legacy_target():
    """(tunnel, raw entry) the old single-peer API refers to: 'main', or the first
    paired tunnel when main isn't paired."""
    migrate_peers()
    p = load_panel()
    peers = p.get("peers") if isinstance(p.get("peers"), dict) else {}
    names = _tunnel_names()
    for n in ["main"] + sorted(peers):
        if n in peers and (n in names or not names):
            return n, peers[n]
    return _default_tunnel(names), {}


def api_peer_get(req):
    n, c = _legacy_target()
    return {"peer_url": c.get("peer_url", ""), "paired": bool(c.get("sync_token")),
            "sync_proxy": c.get("sync_proxy", "")}


def api_peer_set(req):
    """Old single-peer API, kept for existing scripts: it manages the peer of the
    'main' tunnel's panel.  Use /api/peers/* to pair other tunnels."""
    d = req.json if isinstance(req.json, dict) else {}
    n, cur = _legacy_target()
    if d.get("unpair"):
        pid = peer_id(cur["peer_url"]) if cur.get("peer_url") else None
        peers_unpair([n], pid)
        return {"ok": True, "paired": False, "peer_url": ""}
    url = _check_peer_url(d["peer_url"]) if d.get("peer_url") else (_norm_url(d.get("peer_url")) if "peer_url" in d else cur.get("peer_url", ""))
    proxy = _check_proxy(d["sync_proxy"]) if "sync_proxy" in d else cur.get("sync_proxy", "")
    reveal = secrets.token_urlsafe(32) if d.get("generate") else None
    token = reveal or str(d.get("sync_token") or "").strip() or cur.get("sync_token", "")
    out = {}

    def go(peers):
        peers[n] = {"peer_url": url, "sync_token": token, "sync_proxy": proxy}   # may be half-filled, as before
        if url and token:
            _group_sync(peers, url, token, proxy)
        out.update(peers[n])
    _peers_update(go)
    return {"ok": True, "paired": bool(out.get("sync_token")), "peer_url": out.get("peer_url", ""),
            "sync_proxy": out.get("sync_proxy", ""), "sync_token": reveal}


def api_peers_get(req):
    return peers_overview()


def _names_arg(d):
    v = d.get("tunnels", d.get("tunnel", []))
    return [v] if isinstance(v, str) else (v if isinstance(v, list) else [])


def _detect_firewall_blocks(ipt_input="", nft_input="", data_port=None):
    """Detect host iptables/nftables INPUT rules that silently drop incoming
    ICMP echo-request (type 8) control packets or UDP data packets (for example
    leftover udp2rawDwrW_* chains). Pure helper so it can be unit-tested."""
    issues = []
    seen = set()
    for raw in (ipt_input or "").splitlines():
        ln = raw.strip()
        if not ln.startswith("-A INPUT"):
            continue
        low = ln.lower()
        is_icmp8 = ("-p icmp" in low) and ("--icmp-type 8" in low or "echo-request" in low or ("--icmp-type" not in low))
        if is_icmp8 and ("-j drop" in low or "-j reject" in low or "udp2raw" in low):
            key = ("icmp", ln)
            if key not in seen:
                seen.add(key)
                hint = "remove the blocking rule(s), e.g.: iptables -D %s" % ln[3:]
                if "udp2raw" in low:
                    hint = "stop udp2raw or remove its ICMP-drop rule(s) in INPUT (iptables -S INPUT | grep udp2raw)"
                issues.append(("Firewall INPUT rule blocks incoming ICMP echo-request",
                               "Rule: %s — Shadow Split uses ICMP echo packets for SYN/SYN-ACK handshakes; dropping them causes rx_pkts=0." % ln,
                               hint))
        if data_port and ("-p udp" in low) and ("--dport %s" % data_port in low) and ("-j drop" in low or "-j reject" in low):
            key = ("udp", ln)
            if key not in seen:
                seen.add(key)
                issues.append(("Firewall INPUT rule drops UDP data_port %s" % data_port,
                               "Rule: %s" % ln,
                               "remove the rule or insert an ACCEPT rule above it for UDP/%s" % data_port))
    if not issues and nft_input:
        for raw in nft_input.splitlines():
            ln = raw.strip()
            low = ln.lower()
            if "icmp" in low and ("echo-request" in low or "type 8" in low) and ("drop" in low or "reject" in low or "udp2raw" in low):
                issues.append(("nftables INPUT rule blocks incoming ICMP echo-request",
                               "Rule: %s — Shadow Split handshakes (SYN/SYN-ACK) travel over ICMP echo." % ln,
                               "remove the blocking nftables/udp2raw rule from ip filter INPUT"))
                break
    return issues


def api_peers_pair(req):
    d = req.json if isinstance(req.json, dict) else {}
    gen = bool(d.get("generate"))
    token = peers_pair(_names_arg(d), d.get("peer_url", ""), d.get("sync_token", ""),
                       d.get("sync_proxy") if "sync_proxy" in d else None, gen)
    return dict(peers_overview(), ok=True, sync_token=token, token_reused=bool(gen and not token))


def api_peers_token(req):
    """Reveal the stored shared sync token for an already-paired peer panel or tunnel
    so an authenticated admin can copy it into the other panel."""
    d = req.json if isinstance(req.json, dict) else {}
    pid = str(d.get("id") or "").strip()
    names = _names_arg(d)
    pm = peer_map()
    target = None
    if names:
        for n in names:
            if n in pm and _valid_peer(pm[n]):
                target = pm[n]
                break
    elif pid:
        for c in pm.values():
            if _valid_peer(c) and peer_id(c["peer_url"]) == pid:
                target = c
                break
    if not target:
        raise ApiError(404, "paired peer not found")
    return {"ok": True, "peer_url": target["peer_url"], "sync_token": target["sync_token"]}


def api_peers_unpair(req):
    d = req.json if isinstance(req.json, dict) else {}
    if not _names_arg(d) and not d.get("id"):
        raise ApiError(400, "choose a tunnel or a panel to unpair")
    peers_unpair(_names_arg(d), str(d["id"]) if d.get("id") else None)
    return dict(peers_overview(), ok=True)


def api_peers_test(req):
    d = req.json if isinstance(req.json, dict) else {}
    names = _names_arg(d)
    return peers_test(names[0] if names else None, str(d.get("id") or "") or None)


# ---- one-link pairing ------------------------------------------------------------------------
# A tunnel's setup link also carries this panel's address and a pairing code.  Pasting it in
# the other panel's setup wizard creates the tunnel there under the SAME name and pairs the
# two panels for it in one go: the other panel calls /api/sync/pair here with the code, gets
# the sync token this panel uses for it (an existing pairing with that host is reused, so the
# tunnels already paired keep working) and stores it.  The code is valid for 7 days.
INVITE_TTL = 7 * 86400


def my_panel_url(req=None, fallback_ip=""):
    """How the other panel reaches this one: the address the browser used (unless it is a
    local / private one, e.g. an SSH port forward), else the tunnel's real_ip + panel port."""
    forced = os.environ.get("SHADOW_PUBLIC_URL", "").strip().rstrip("/")
    if forced:
        return forced
    p = load_panel()
    scheme = "https" if p.get("tls") else "http"
    port = int(p.get("port") or 7788)
    path = str(p.get("path") or "").strip("/")
    host = str(getattr(req, "host", "") or "").strip()
    hn = host.rsplit(":", 1)[0] if host.count(":") <= 1 else host.rsplit("]", 1)[0]
    hn = hn.strip("[]").lower()
    public = False
    if hn:
        try:
            public = ipaddress.ip_address(hn).is_global
        except ValueError:
            public = "." in hn and not hn.endswith((".local", ".localhost", ".lan", ".internal"))
    if public:
        base = "%s://%s" % (scheme, host)
    elif fallback_ip:
        base = "%s://%s:%d" % (scheme, "[%s]" % fallback_ip if ":" in fallback_ip else fallback_ip, port)
    else:
        return ""
    return base + ("/" + path if path else "")


def invite_for(name):
    """The pairing code for one tunnel (reused while it has more than a day left)."""
    with PEER_LOCK:
        p = load_panel()
        now = time.time()
        inv = {k: v for k, v in (p.get("invites") or {}).items() if isinstance(v, dict) and v.get("exp", 0) > now}
        cur = inv.get(name)
        if not cur or cur["exp"] - now < 86400:
            cur = inv[name] = {"tok": secrets.token_urlsafe(24), "exp": now + INVITE_TTL}
        if inv != p.get("invites"):
            p["invites"] = inv
            save_panel(p)
        return cur["tok"]


def invite_check(name, code):
    c = (load_panel().get("invites") or {}).get(name)
    return bool(isinstance(c, dict) and c.get("exp", 0) > time.time() and code and
                hmac.compare_digest(str(c.get("tok", "")).encode(), str(code).encode()))


def share_link(req, inst, cfg=None):
    """Setup link for the other side, with pairing info when this panel knows its own address."""
    cfg = cfg or inst.cfg()
    url = my_panel_url(req, cfg.get("real_ip", ""))
    extra = {"sync": {"url": url, "code": invite_for(inst.name)}} if url else None
    return make_link(inst.name, inst.role, cfg, extra)


def _host_of(u):
    return (urllib.parse.urlparse(_norm_url(u)).hostname or "").lower()


def _paired_with_host(host):
    """An existing complete pairing with that host (any tunnel), or None."""
    for c in peer_map().values():
        if _host_of(c["peer_url"]) == host:
            return c
    return None


def api_sync_pair(req, code):
    """Called by the other panel with the pairing code from a setup link made here."""
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name") or "")
    if not find_inst(name) or not invite_check(name, code):
        raise ApiError(401, "the pairing code is not valid (expired or replaced) - copy the setup link again")
    url = _check_peer_url(d.get("peer_url", ""))
    ex = _paired_with_host(_host_of(url))
    url, tok = (ex["peer_url"], ex["sync_token"]) if ex else (url, secrets.token_urlsafe(32))
    peers_pair([name], url, tok)
    tg_audit(0, "panel", "-", "paired via setup link", name, _host_of(url), src="sync")
    return {"ok": True, "name": name, "token": tok}


def pair_from_link(req, name, sync, real_ip=""):
    """This panel's half of one-link pairing.  Returns (paired, error)."""
    try:
        a_url = _check_peer_url(sync.get("url", ""))
        me = my_panel_url(req, real_ip)
        if not me:
            raise ApiError(400, "this panel's own address is unknown")
        ex = _paired_with_host(_host_of(a_url))
        peer = {"peer_url": a_url, "sync_token": str(sync.get("code") or ""), "sync_proxy": (ex or {}).get("sync_proxy", "")}
        r = _peer_request("POST", "/api/sync/pair", {"name": name, "peer_url": me}, timeout=10, peer=peer)
        tok = str((r or {}).get("token") or "")
        if not tok:
            raise ApiError(502, "the other panel did not return a token")
        peers_pair([name], ex["peer_url"] if ex else a_url, tok)
        return True, ""
    except ApiError as e:
        if getattr(e, "auth_failed", False):
            return False, "the other panel did not accept the pairing code (expired or replaced): copy the link there again"
        return False, e.msg


def api_wizard_apply(req):
    """Create the tunnel from the link (unless the same one exists) and pair the two panels."""
    chk = api_wizard_check(req)
    if not chk["ready"]:
        raise ApiError(400, "the checklist still has problems", {"checks": chk["checks"]})
    name, created = chk["name"], False
    if not chk["pair_only"]:
        r = Req()
        r.json, r.query, r.token, r.host = dict(chk["fields"], name=name), {}, "", getattr(req, "host", "")
        api_create(r)
        created = True
    paired, err = False, ""
    if chk.get("sync"):
        paired, err = pair_from_link(req, name, chk["sync"], chk["fields"].get("real_ip", ""))
    return {"ok": True, "name": name, "created": created, "paired": paired, "pair_error": err}


# ---- per-tunnel label / colour / note, synced with the paired panel ------------------------------
TMETA_FILE = os.path.join(ETC, "tunnel_meta.json")
TMETA_COLORS = ("", "blue", "green", "amber", "red", "purple", "pink", "teal")
_TMETA_LOCK = threading.Lock()


def tmeta_all():
    try:
        d = json.loads(read_text(TMETA_FILE) or "{}")
    except ValueError:
        d = {}
    return d if isinstance(d, dict) else {}


def tmeta_clean(d):
    d = d if isinstance(d, dict) else {}
    color = str(d.get("color") or "").strip().lower()
    return {"label": str(d.get("label") or "").strip()[:40], "color": color if color in TMETA_COLORS else "",
            "note": str(d.get("note") or "").strip()[:500]}


def tmeta_set(name, d, ts=None):
    """Store one tunnel's meta.  `ts` is given when it came from the peer: only a newer one wins."""
    with _TMETA_LOCK:
        allm = tmeta_all()
        cur = allm.get(name) or {}
        if ts is not None and float(ts) <= float(cur.get("ts") or 0):
            return False
        m = tmeta_clean(d)
        m["ts"] = float(ts) if ts is not None else round(time.time(), 3)
        allm[name] = m
        atomic_write(TMETA_FILE, json.dumps(allm), 0o600)
        return True


def api_tmeta_set(req):
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name") or "")
    _inst_or_404(name)
    tmeta_set(name, d)
    push = None
    if peer_map().get(name):
        try:
            _peer_request("POST", "/api/sync/meta", {"name": name, "meta": tmeta_all()[name]}, timeout=8, peer=peer_map()[name])
            push = {"ok": True}
            outbox_clear(name, kind="meta")
        except ApiError as e:
            push = {"ok": False, "error": e.msg}
            try:
                outbox_put(name, {"name": name, "meta": tmeta_all()[name]}, kind="meta")
                push["queued"] = True
            except Exception:
                pass
    return {"ok": True, "meta": tmeta_all().get(name), "peer": push}


def api_sync_meta_get(req):
    allowed = getattr(req, "sync_allowed", None)
    return {"tunnels": {n: m for n, m in tmeta_all().items() if find_inst(n) and (allowed is None or n in allowed)}}


def api_sync_meta_post(req):
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name") or "")
    _sync_scope(req, name)
    _inst_or_404(name)
    m = d.get("meta") if isinstance(d.get("meta"), dict) else {}
    return {"ok": True, "applied": tmeta_set(name, m, ts=m.get("ts") or 0)}


def meta_reconcile():
    """Adopt the peer's newer label/colour/note and push ours when newer (per paired panel)."""
    pm, groups = peer_map(), {}
    for inst in instances():
        c = pm.get(inst.name)
        if c:
            groups.setdefault(peer_id(c["peer_url"]), (c, []))[1].append(inst.name)
    for c, names in groups.values():
        try:
            remote = (_peer_request("GET", "/api/sync/meta", timeout=8, peer=c) or {}).get("tunnels") or {}
        except Exception:
            continue
        mine = tmeta_all()
        for n in names:
            r, m = remote.get(n) or {}, mine.get(n) or {}
            if float(r.get("ts") or 0) > float(m.get("ts") or 0):
                tmeta_set(n, r, ts=r["ts"])
            elif float(m.get("ts") or 0) > float(r.get("ts") or 0):
                try:
                    _peer_request("POST", "/api/sync/meta", {"name": n, "meta": m}, timeout=8, peer=c)
                except Exception:
                    pass


def api_events(req):
    st = load_state() or {}
    return {"events": (st.get("events") or [])[-500:]}


UPDATE_LOG = os.path.join(STATE, "update.log")
UPDATE_UNIT = "shadow-split-update"
REPO_API = "https://api.github.com/repos/primeshock/shadow-split/commits/master"


def _update_state():
    rc, out, _ = run([SYSTEMCTL, "show", UPDATE_UNIT + ".service", "-p", "ActiveState,Result,ExecMainStatus,LoadState"])
    d = {}
    for line in (out or "").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            d[k] = v
    return d


def _update_running():
    return _update_state().get("ActiveState") in ("active", "activating")


UPDATE_TOKEN_FILE = os.path.join(ETC, "update.token")


def _update_token():
    return read_text(UPDATE_TOKEN_FILE).strip()


def _github_headers():
    h = {"User-Agent": "shadow-split-panel", "Accept": "application/vnd.github+json"}
    tok = _update_token()
    if tok:
        h["Authorization"] = "Bearer " + tok       # private repository
    return h


def update_settings():
    """How updates reach GitHub: the local tunnel first (default), then a SOCKS5 proxy, then direct."""
    p = load_panel()
    return {"via_tunnel": p.get("update_via_tunnel", True) is not False, "proxy": str(p.get("update_proxy") or "").strip()}


def _parse_proxy(s):
    """'host:port', 'user:pass@host:port' (optionally socks5:// / socks5h://) -> dict, or None."""
    s = str(s or "").strip()
    s = re.sub(r"^socks5h?://", "", s)
    if not s:
        return None
    cred, _, hp = s.rpartition("@")
    host, _, port = hp.rpartition(":")
    user, _, pw = cred.partition(":")
    if not host or not port.isdigit() or not 1 <= int(port) <= 65535 or not re.match(r"^[A-Za-z0-9._-]+$", host):
        raise ValueError("expected host:port or user:password@host:port")
    if len(user) > 255 or len(pw) > 255:
        raise ValueError("user / password too long")
    return {"host": host, "port": int(port), "user": user, "pass": pw}


def _update_routes():
    """Ordered (label, proxy_dict_or_None): this node's own tunnel SOCKS5 (default), the proxy
    given in Settings > Update, then direct."""
    st = update_settings()
    routes = []
    if st["via_tunnel"]:
        for inst in instances():
            if inst.role != "client":
                continue
            try:
                sp = int(inst.cfg().get("socks5_port") or 0)
            except (TypeError, ValueError):
                sp = 0
            if sp and port_listening(sp, True):
                routes.append(("tunnel:%s" % inst.name, {"host": "127.0.0.1", "port": sp, "user": "", "pass": ""}))
    try:
        px = _parse_proxy(st["proxy"])
    except ValueError:
        px = None
    if px:
        routes.append(("proxy", px))
    routes.append(("direct", None))
    return routes


def _github_get(spec, timeout=8):
    u = urllib.parse.urlparse(REPO_API)
    if spec:
        sock = _socks5_connect(spec["host"], spec["port"], u.hostname, 443, timeout, (spec["user"], spec["pass"]) if spec["user"] else None)
    else:
        sock = socket.create_connection((u.hostname, 443), timeout=timeout)
    try:
        sock = ssl.create_default_context().wrap_socket(sock, server_hostname=u.hostname)    # GitHub's certificate IS verified
        return _http_over_socket(sock, "GET", u.hostname, u.path, _github_headers(), None, timeout)
    finally:
        try:
            sock.close()
        except OSError:
            pass


def _latest_commit():
    """(sha, route_label, spec, error): the first route that reaches GitHub."""
    errors = []
    for label, spec in _update_routes():
        try:
            status, raw = _github_get(spec)
            if status == 200:
                return json.loads(raw.decode()).get("sha", ""), label, spec, ""
            errors.append("%s: HTTP %d%s" % (label, status, (" - a private repository needs a GitHub token (Settings > Update)" if status in (401, 403, 404) and not _update_token() else
                                                              " - the GitHub token was not accepted (expired, or no read access to this repository)" if status in (401, 403, 404) else "")))
        except Exception as e:
            errors.append("%s: %s" % (label, e))
    return "", "", None, "could not reach GitHub (%s)" % "; ".join(errors)


def _proxy_env(spec):
    if not spec:
        return {}
    url = "socks5h://%s%s:%d" % ((urllib.parse.quote(spec["user"], safe="") + ":" + urllib.parse.quote(spec["pass"], safe="") + "@") if spec["user"] else "", spec["host"], spec["port"])
    env = {"RUSTUP_USE_CURL": "1", "CARGO_HTTP_PROXY": url, "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "http.proxy", "GIT_CONFIG_VALUE_0": url}
    for k in ("ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"):
        env[k] = url
    return env


def api_update_settings_get(req):
    st = update_settings()
    try:
        px = _parse_proxy(st["proxy"])
    except ValueError:
        px = None
    shown = ("%s@%s:%d" % (px["user"], px["host"], px["port"]) if px["user"] else "%s:%d" % (px["host"], px["port"])) if px else ""
    return {"via_tunnel": st["via_tunnel"], "proxy": shown, "has_pass": bool(px and px["pass"]), "has_token": bool(_update_token())}


def api_update_settings_set(req):
    d = req.json if isinstance(req.json, dict) else {}
    p = load_panel()
    if "github_token" in d:
        tok = str(d["github_token"] or "").strip()
        if not tok:
            try:
                os.remove(UPDATE_TOKEN_FILE)
            except OSError:
                pass
        elif re.match(r"^[A-Za-z0-9_-]{20,255}$", tok):
            atomic_write(UPDATE_TOKEN_FILE, tok + "\n", 0o600)
        else:
            raise ApiError(400, "github_token: that does not look like a GitHub personal access token")
    if "via_tunnel" in d:
        p["update_via_tunnel"] = bool(d["via_tunnel"])
    if "proxy" in d:
        raw = str(d["proxy"] or "").strip()
        try:
            new = _parse_proxy(raw)
        except ValueError as e:
            raise ApiError(400, "proxy: %s" % e)
        if new and new["user"] and not new["pass"]:        # keep the saved password when only the user name is shown/sent
            try:
                old = _parse_proxy(p.get("update_proxy"))
            except ValueError:
                old = None
            if old and old["user"] == new["user"]:
                new["pass"] = old["pass"]
        p["update_proxy"] = ("%s:%s@%s:%d" % (new["user"], new["pass"], new["host"], new["port"]) if new["user"] else "%s:%d" % (new["host"], new["port"])) if new else ""
    save_panel(p)
    return api_update_settings_get(req)


def api_update_status(req):
    cur = ""
    for line in read_text(BUILD_INFO).splitlines():
        if line.startswith("commit="):
            cur = line.split("=", 1)[1].strip()
    latest, err, route = "", "", ""
    if str(req.query.get("check", ["1"])[0]) != "0":
        latest, route, _spec, err = _latest_commit()
    st = _update_state()
    log = read_text(UPDATE_LOG).splitlines()[-80:]
    failed = st.get("ActiveState") == "failed"
    info = {}
    for line in read_text(BUILD_INFO).splitlines():
        k, _, v = line.partition("=")
        info[k] = v
    res = st.get("Result", "")
    exit_info = res if (failed and res and res not in ("success", "exit-code")) else st.get("ExecMainStatus", "")
    return {"current": cur[:12], "latest": latest[:12], "error": err, "route": route,
            "available": bool(latest and (not cur or (not latest.startswith(cur[:12]) and not cur.endswith(latest)))),
            "running": st.get("ActiveState") in ("active", "activating"),
            "panel_version": PANEL_VERSION, "installed_panel_version": info.get("panel_version", ""),
            "ui_build": ui_version(), "built": info.get("built", ""),
            "failed": failed, "exit": exit_info, "log": "\n".join(log)}


def api_update_start(req):
    import shutil
    if _update_running():
        raise ApiError(409, "an update is already running")
    if not os.access(CTL, os.X_OK):
        raise ApiError(500, "%s not found - re-run the installer" % CTL)
    if not shutil.which("systemd-run"):
        raise ApiError(500, "systemd-run is not available on this host; update from a shell: shadowsplit update")
    run([SYSTEMCTL, "reset-failed", UPDATE_UNIT + ".service"])   # clear a previous failed run
    _latest, _label, spec, _err = _latest_commit()               # the route that reaches GitHub right now (tunnel, proxy or direct)
    envs = ["--setenv=%s=%s" % kv for kv in sorted(_proxy_env(spec).items())]
    # A transient unit outlives the panel restart that the installer performs. The
    # environment is explicit because a transient unit does not inherit a login shell's.
    # Truncate UPDATE_LOG inside the root transient unit (the panel unit has ProtectSystem=strict).
    rc, out, err = run(["systemd-run", "--unit=" + UPDATE_UNIT, "--quiet",
                        "--setenv=HOME=/root", "--setenv=TERM=dumb", "--setenv=LANG=C.UTF-8",
                        "--setenv=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"] + envs + [
                        "-p", "StandardOutput=append:" + UPDATE_LOG,
                        "-p", "StandardError=append:" + UPDATE_LOG,
                        "/bin/sh", "-c", ': > "$1"; shift; exec "$@"', "_", UPDATE_LOG,
                        CTL, "update", "-y"], timeout=15)
    if rc:
        raise ApiError(500, "systemd-run failed: %s" % (err or out or "no output").strip()[:300])
    time.sleep(1.5)
    st = _update_state()
    if st.get("ActiveState") == "failed":
        tail = "\n".join(read_text(UPDATE_LOG).splitlines()[-8:])
        raise ApiError(500, "the update process exited immediately (exit %s). %s" % (st.get("ExecMainStatus", "?"), tail[-400:]))
    return {"ok": True}


def api_update_cancel(req):
    if not _update_running():
        run([SYSTEMCTL, "reset-failed", UPDATE_UNIT + ".service"])
        return {"ok": True, "was_running": False}
    rc, out, err = run([SYSTEMCTL, "stop", UPDATE_UNIT + ".service"], timeout=20)
    run([SYSTEMCTL, "reset-failed", UPDATE_UNIT + ".service"])
    if rc:
        raise ApiError(500, "failed to stop update: %s" % (err or out or "unknown").strip()[:200])
    return {"ok": True, "was_running": True}


def api_peer_status(req):
    t = str(req.query.get("tunnel", [""])[0]) or _legacy_target()[0]
    return _peer_request("GET", "/api/sync/overview", tunnel=t)


# ------------------------------------------------------------ sync outbox (pull) --
# A tunnel only carries traffic client -> server, so the abroad panel often cannot reach
# the Iran panel to push a change.  Failed pushes are queued here (one entry per tunnel,
# the latest wins) and the client-side panel pulls them through its own tunnel.
OUTBOX_FILE = os.path.join(ETC, "sync-outbox.json")
OUTBOX_LOCK = threading.Lock()
PULL_EVERY = 10


def _outbox_load():
    try:
        d = json.loads(read_text(OUTBOX_FILE) or "{}")
    except ValueError:
        d = {}
    return d if isinstance(d, dict) else {}


_PULL_SEEN = {}      # tunnel -> when the paired client panel last pulled from this panel


def _pull_ago(names):
    seen = [_PULL_SEEN[n] for n in names if n in _PULL_SEEN]
    return round(time.time() - max(seen)) if seen else None


def _ob_key(kind, name):
    return name if kind == "apply" else "%s:%s" % (kind, name)


def outbox_put(name, fields, kind="apply"):
    """Queue one change for the peer (kinds: apply = tunnel config, agent = agent settings, meta = label/colour/note)."""
    with OUTBOX_LOCK:
        d = _outbox_load()
        d[_ob_key(kind, name)] = {"rev": time.time_ns(), "fields": fields, "kind": kind, "name": name}
        atomic_write(OUTBOX_FILE, json.dumps(d), 0o600)


def outbox_clear(name, rev=None, kind="apply"):
    with OUTBOX_LOCK:
        d = _outbox_load()
        k = _ob_key(kind, name)
        if k in d and (rev is None or d[k].get("rev") == rev):
            d.pop(k)
            atomic_write(OUTBOX_FILE, json.dumps(d), 0o600)


def api_sync_outbox_get(req):
    allowed = getattr(req, "sync_allowed", None)
    for n in (allowed if allowed is not None else _tunnel_names()):
        _PULL_SEEN[n] = time.time()
    items = []
    for k, v in sorted(_outbox_load().items()):
        name = v.get("name") or k
        if allowed is None or name in allowed:
            items.append({"kind": v.get("kind", "apply"), "name": name, "rev": v.get("rev"), "fields": v.get("fields")})
    return {"items": items}


def api_sync_outbox_ack(req):
    d = req.json if isinstance(req.json, dict) else {}
    name, kind = str(d.get("name", "")), str(d.get("kind") or "apply")
    _sync_scope(req, name)
    outbox_clear(name, d.get("rev"), kind)
    # the peer applied it: this side's status turns "synced" (it could not learn that any other way)
    if kind == "apply":
        _note_sync(name, True)
    elif kind == "agent":
        with AGENT_LOCK:
            st = agent_state_all()
            st.setdefault(name, {})["sync"] = {"state": "synced", "at": time.time(), "note": "applied by the peer through its tunnel"}
            _agent_save_state(st)
    return {"ok": True}


def sync_pull_once():
    """Client panel: fetch the changes the paired server panel queued and apply them.
    Returns the number applied.  Only needs an outbound connection (through the tunnel)."""
    if get_role() != "client":
        return 0
    done, n = set(), 0
    for name, c in sorted(peer_map().items()):
        pid = peer_id(c.get("peer_url", ""))
        if pid in done or not find_inst(name):
            continue
        done.add(pid)
        try:
            r = _peer_request("GET", "/api/sync/outbox", timeout=4, peer=c)
        except Exception:
            continue
        for it in (r.get("items") if isinstance(r, dict) else None) or []:
            nm = str((it or {}).get("name", ""))
            kind = str(it.get("kind") or "apply")
            if not find_inst(nm) or not isinstance(it.get("fields"), dict):
                continue
            try:
                f = it["fields"]
                if kind == "apply":
                    _sync_apply(nm, f)
                elif kind == "agent":
                    agent_receive(nm, f.get("settings") or {})
                elif kind == "meta":
                    m = f.get("meta") if isinstance(f.get("meta"), dict) else {}
                    tmeta_set(nm, m, ts=m.get("ts") or 0)
                else:
                    continue
                _peer_request("POST", "/api/sync/outbox/ack", {"name": nm, "rev": it.get("rev"), "kind": kind}, timeout=4, peer=c)
                _note_sync(nm, True)
                n += 1
            except Exception as e:
                _note_sync(nm, False, "applying the change queued by the peer failed: %s" % getattr(e, "msg", e))
    return n


def sync_pull_loop():
    while True:
        time.sleep(PULL_EVERY)
        try:
            uplink_usage_tick()
        except Exception:
            pass
        try:
            sync_pull_once()
        except Exception:
            pass


def _maybe_push_peer(inst):
    """After a local change, push the mirrored config to the paired peer so both
    ends stay consistent.  Best-effort: returns a small status for the UI."""
    c = peer_map().get(inst.name)
    if not c:
        return None
    mirror = {"name": inst.name}
    try:
        mirror = peer_view(inst.role, inst.cfg())
        mirror["name"] = inst.name
        r = _peer_request("POST", "/api/sync/apply", mirror, peer=c)
        if not (isinstance(r, dict) and r.get("ok")):
            raise ApiError(502, "the peer did not acknowledge the change")
        _note_sync(inst.name, True)
        outbox_clear(inst.name)
        return {"ok": True}
    except (ApiError, Exception) as e:
        msg = getattr(e, "msg", None) or str(e)
        try:
            outbox_put(inst.name, mirror)
            msg += " - queued: the peer panel applies it when it next polls (client side pulls through its tunnel)"
        except Exception:
            pass
        _note_sync(inst.name, False, msg, queued=True)
        return {"ok": False, "error": msg, "queued": True}


# ---------------------------------------------------------------- smart agent --
# The smart agent watches each spoof-transport tunnel's measured retransmission
# rate and RTT (the core's `stats:` lines) and nudges the two knobs the core can
# apply live - rto_min_ms and max_retries - within bounds, with hysteresis,
# cooldowns and a rate limit.  Each endpoint tunes only its own sending
# direction (client: upload, server: download); the on/off switch and strategy
# are kept in sync with the paired panel.  It never restarts services: crash
# recovery stays with systemd and the watchdog timer, and the agent backs off
# (and reverts to the operator's baseline) when it sees a restart loop.
#
# It is not FEC: the wire protocol has no redundancy/parity packets, so the
# agent cannot recover lost data ahead of retransmission.  Adding parity would
# also multiply the forged-source packets the spoof transport sends, which this
# project deliberately does not do.
AGENT_JSON = os.path.join(ETC, "agent.json")
AGENT_STATE = os.path.join(RUN, "agent-state.json")
AGENT_LOCK = threading.Lock()
AGENT_EVAL_SEC = 30
AGENT_WINDOW_SEC = 300
AGENT_COOLDOWN_SEC = 600
AGENT_MAX_CHANGES_PER_HOUR = 4
AGENT_SETTLE_SEC = 120
AGENT_VERIFY_SEC = 75
AGENT_MIN_SENT = 200
AGENT_BAD_STREAK = 3          # consecutive bad evaluations before acting (~90 s)
AGENT_GOOD_STREAK = 20        # consecutive good evaluations before relaxing (~10 min)
AGENT_LOOP_RESTARTS = 3       # automatic restarts within 15 min = restart loop
AGENT_LOOP_PAUSE_SEC = 3600
AGENT_RESET_PAUSE_SEC = 1800
AGENT_MIN_RX = 200            # received data packets in the window before receive-side evidence counts
AGENT_REORDER_STEP = 40       # first reorder_tolerance_ms the agent tries (sim: 40-80 ms absorbs 5-30 ms of reordering)
AGENT_TRIAL_SEC = 240         # how long a tolerance change is observed before it is kept or rolled back
AGENT_TRIAL_SETTLE_SEC = 30   # samples this soon after the change still mix old and new behaviour
AGENT_TRIAL_RETRY_SEC = 3600  # no new attempt after a tolerance that did not help
AGENT_ACK_RATIO = 0.75        # acknowledged / sent below this, with no loss evidence = starved ACK path
AGENT_ACK_MIN_SENT = 500      # ...and only for real bulk traffic (sparse packets are acknowledged individually)
AGENT_STRATEGIES = {
    # enter/exit: retransmission-rate thresholds (%) with a gap for hysteresis.
    # reorder_cap: the largest reorder_tolerance_ms the agent may set (a tolerance slows
    # recovery from real loss, so the latency-first strategy keeps it small).
    "balanced":    {"enter": 5.0, "exit": 1.5, "rto_cap": 2000, "retries_cap": 20, "jitter": 0.5, "reorder_cap": 60},
    "reliability": {"enter": 3.0, "exit": 1.0, "rto_cap": 3000, "retries_cap": 30, "jitter": 0.35, "reorder_cap": 100},
    "low_latency": {"enter": 8.0, "exit": 2.0, "rto_cap": 1000, "retries_cap": 12, "jitter": 0.7, "reorder_cap": 40},
}
AGENT_DEFAULTS = {"enabled": False, "strategy": "balanced", "cpu_limit": 85, "rev": 0, "updated": 0, "by": ""}
_AGENT_CAPS = {}


def agent_settings_all():
    try:
        d = json.loads(read_text(AGENT_JSON) or "{}")
    except ValueError:
        d = {}
    t = d.get("tunnels") if isinstance(d, dict) else None
    return t if isinstance(t, dict) else {}


def agent_settings(name):
    s = dict(AGENT_DEFAULTS)
    s.update(agent_settings_all().get(name) or {})
    return s


def _agent_save_settings(name, s):
    allt = agent_settings_all()
    allt[name] = {k: s.get(k, AGENT_DEFAULTS[k]) for k in AGENT_DEFAULTS}
    atomic_write(AGENT_JSON, json.dumps({"tunnels": allt}, indent=2) + "\n", 0o600)


def agent_check_settings(d):
    """Validate the user-facing fields; returns the clean subset."""
    out = {}
    if "enabled" in d:
        out["enabled"] = bool(d["enabled"])
    if "strategy" in d:
        if d["strategy"] not in AGENT_STRATEGIES:
            raise ApiError(400, "strategy must be one of: %s" % ", ".join(AGENT_STRATEGIES))
        out["strategy"] = d["strategy"]
    if "cpu_limit" in d:
        n = as_int(d["cpu_limit"], 30, 100)
        if not n:
            raise ApiError(400, "cpu_limit must be 30-100")
        out["cpu_limit"] = n
    return out


def agent_state_all():
    try:
        d = json.loads(read_text(AGENT_STATE) or "{}")
    except ValueError:
        d = {}
    return d if isinstance(d, dict) else {}


def _agent_save_state(st):
    try:
        os.makedirs(RUN, exist_ok=True)
        atomic_write(AGENT_STATE, json.dumps(st), 0o600)
    except OSError as e:
        sys.stderr.write("agent: cannot save state: %s\n" % e)


def agent_caps(role):
    """Capability words the installed core reports (cached by binary mtime)."""
    binp = "/usr/local/bin/shadow-split-%s" % role
    try:
        mt = os.path.getmtime(binp)
    except OSError:
        return frozenset()
    hit = _AGENT_CAPS.get(binp)
    if hit and hit[0] == mt:
        return hit[1]
    rc, out, _ = run([binp, "--capabilities"], timeout=10)
    caps = frozenset((out or "").split()) if rc == 0 else frozenset()
    _AGENT_CAPS[binp] = (mt, caps)
    return caps


def agent_live_capable(role):
    """True when the installed core reloads tuning on SIGHUP.  Older binaries
    have no handler, and SIGHUP would terminate them, so this gates every
    signal the agent sends."""
    return "live-tuning" in agent_caps(role)


def agent_reorder_capable(role):
    """True when the core also reports the receive-side counters and applies
    reorder_tolerance_ms on reload."""
    caps = agent_caps(role)
    return "live-tuning" in caps and "reorder-tolerance" in caps


def _agent_log(mem, now, kind, msg, metrics=None):
    log = mem.setdefault("log", [])
    log.append({"ts": now, "kind": kind, "msg": msg, "m": metrics or {}})
    del log[:-50]


def agent_window(samples, now, since=0):
    """Aggregate the core's interval stats over the last AGENT_WINDOW_SEC
    (only samples newer than `since`, to judge the effect of a change)."""
    w = [x for x in samples or [] if now - x.get("ts", 0) <= AGENT_WINDOW_SEC and x.get("ts", 0) > since]
    if not w:
        return None
    sent = sum(x.get("sent") or 0 for x in w)
    retx = sum(x.get("retx") or 0 for x in w)
    srtts = [x["srtt_ms"] for x in w if isinstance(x.get("srtt_ms"), (int, float))]
    vars_ = [x["rttvar_ms"] for x in w if isinstance(x.get("rttvar_ms"), (int, float))]
    return {
        "samples": len(w), "sent": sent, "retx": retx,
        "gave_up": sum(x.get("gave_up") or 0 for x in w),
        "rtt_samples": sum(x.get("rtt_samples") or 0 for x in w),
        "retx_pct": round(100.0 * retx / sent, 2) if sent else None,
        "srtt_ms": round(srtts[-1], 1) if srtts else None,
        "rttvar_ms": round(vars_[-1], 1) if vars_ else None,
        "latest_ts": max(x.get("ts", 0) for x in w),
        "core_rto_min_ms": w[-1].get("rto_min_ms"), "core_max_retries": w[-1].get("max_retries"),
        "retx_timeout": sum(x.get("retx_timeout") or 0 for x in w),
        "retx_nack": sum(x.get("retx_nack") or 0 for x in w),
        # receive-side path counters (cores without them leave these at 0 / None)
        "rx_data": sum(x.get("rx_data") or 0 for x in w),
        "dup_rx": sum(x.get("dup_rx") or 0 for x in w),
        "ooo_rx": sum(x.get("ooo_rx") or 0 for x in w),
        "absorbed": sum(x.get("reorder_absorbed") or 0 for x in w),
        "core_reorder_tolerance_ms": w[-1].get("reorder_tolerance_ms"),
    }


def agent_reorder_signals(win):
    """Evidence of packet reordering in a window.  Reordering and loss both
    create gaps, but only reordering makes the peer re-send packets that were
    merely late: those copies arrive as duplicates (receive side), or show as
    NACK-driven retransmits with no timeouts and nothing abandoned (send side).
    With a tolerance set the duplicates disappear, so `absorbing` (gaps that
    filled before any NACK) is what shows reordering is still there."""
    rx, dup, ooo, ab = (win.get(k) or 0 for k in ("rx_data", "dup_rx", "ooo_rx", "absorbed"))
    sent, nack, to = (win.get(k) or 0 for k in ("sent", "retx_nack", "retx_timeout"))
    out = {"dup_pct": None, "absorbed_pct": None, "nack_pct": None,
           "spurious": False, "absorbing": False, "tx_suspect": False}
    if rx >= AGENT_MIN_RX:
        out["dup_pct"] = round(100.0 * dup / rx, 1)
        out["absorbed_pct"] = round(100.0 * ab / rx, 1)
        out["spurious"] = dup >= 20 and out["dup_pct"] >= 3.0 and (ooo == 0 or dup >= 0.2 * ooo)
        out["absorbing"] = ab >= 20 or out["absorbed_pct"] >= 2.0
    if sent >= AGENT_MIN_SENT:
        out["nack_pct"] = round(100.0 * nack / sent, 1)
        out["tx_suspect"] = (nack >= 20 and out["nack_pct"] >= 8.0 and 100.0 * to / sent < 1.0
                             and (win.get("gave_up") or 0) == 0)
    return out


def agent_trial_verdict(trial, post):
    """Did a reorder_tolerance_ms increase help?  Compares the retransmit rate
    before the change with the samples taken after it.  -> (verdict, text)
    where verdict is 'keep', 'rollback' or 'wait'."""
    if not post or post["sent"] < AGENT_MIN_SENT or post["samples"] < 3:
        return "wait", ""
    before, after = trial.get("retx_pct") or 0.0, post["retx_pct"] or 0.0
    if before <= 0 or after <= before * 0.7:
        return "keep", "retransmit rate %.1f%% -> %.1f%%" % (before, after)
    return "rollback", "retransmit rate %.1f%% -> %.1f%% (no clear improvement)" % (before, after)


def _tun(d):
    """A tuning dict with every knob present (state saved by older panels lacks the new one)."""
    d = dict(d or {})
    d.setdefault("reorder_tolerance_ms", 0)
    return d


def agent_decide(tuning, baseline, win, ctx, mem, strategy, now):
    """Pure decision step.  Returns (condition, explanation, new_tuning|None);
    updates the streak/cooldown bookkeeping in `mem`.  `tuning` and
    `baseline` are {"rto_min_ms", "max_retries"} dicts."""
    p = AGENT_STRATEGIES.get(strategy) or AGENT_STRATEGIES["balanced"]
    if ctx.get("transport") == "tcp":
        return "not_applicable", "the tcp transport retransmits in the kernel; there is nothing for the agent to tune", None
    if not ctx.get("live_ok"):
        return "observe_only", "the installed core cannot apply settings live - update it (shadowsplit update) to let the agent act", None
    if ctx.get("active") != "active":
        mem["streak_bad"] = mem["streak_good"] = 0
        return "service_down", "the tunnel service is not running; recovery is left to systemd and the watchdog", None

    hist = [r for r in mem.get("restart_hist", []) if now - r[0] <= 900]
    restarts = ctx.get("restarts", 0)
    if not hist or hist[-1][1] != restarts:
        hist.append([now, restarts])
    mem["restart_hist"] = hist[-20:]
    if len(hist) >= 2 and hist[-1][1] - hist[0][1] >= AGENT_LOOP_RESTARTS:
        mem["paused_until"] = now + AGENT_LOOP_PAUSE_SEC
        mem["streak_bad"] = mem["streak_good"] = 0
        mem["restart_hist"] = [[now, restarts]]
        if tuning != baseline:
            return "restart_loop", "%d automatic restarts in 15 min - reverting to the baseline settings and pausing for 1 h" % (hist[-1][1] - hist[0][1]), dict(baseline)
        return "restart_loop", "%d automatic restarts in 15 min - pausing for 1 h (settings are already at the baseline)" % (hist[-1][1] - hist[0][1]), None
    if now < mem.get("paused_until", 0):
        return "paused", "paused until %s" % time.strftime("%H:%M", time.localtime(mem["paused_until"])), None
    if ctx.get("uptime", 0) < AGENT_SETTLE_SEC:
        return "settling", "the service (re)started %ds ago; waiting for it to settle" % ctx.get("uptime", 0), None
    if not win or now - win["latest_ts"] > 75:
        return "no_metrics", "no recent statistics from the core yet", None
    if ctx.get("uplink_unstable"):
        mem["streak_bad"] = mem["streak_good"] = 0
        return "uplink_stall", "the uplink stream reconnected in the last 5 min; the retransmissions come from that stall, not from packet loss - not tuning", None
    if win["sent"] < AGENT_MIN_SENT:
        mem["streak_bad"] = mem["streak_good"] = 0
        return "idle", "too little traffic in the last 5 min to judge (%d packets)" % win["sent"], None

    rp, gave = win["retx_pct"] or 0.0, win["gave_up"]
    srtt, var = win["srtt_ms"], win["rttvar_ms"]
    if rp >= 50 and win["rtt_samples"] == 0:
        mem["streak_bad"] = mem["streak_good"] = 0
        return "peer_unresponsive", "%.0f%% of packets are retransmitted and no RTT replies arrive - the peer or the path is not answering; tuning cannot fix that (run the Tunnel doctor)" % rp, None

    # --- reordering: gaps that are late packets, not lost ones -----------------
    sig = agent_reorder_signals(win)
    tol, base_tol = tuning.get("reorder_tolerance_ms", 0), baseline.get("reorder_tolerance_ms", 0)
    cap = p["reorder_cap"]
    evidence = sig["spurious"] or sig["tx_suspect"]
    changes_r = [c for c in mem.get("changes", []) if now - c <= 3600]
    blocked_r = None
    if now < mem.get("cooldown_until", 0):
        blocked_r = "cooldown until %s" % time.strftime("%H:%M", time.localtime(mem["cooldown_until"]))
    elif len(changes_r) >= AGENT_MAX_CHANGES_PER_HOUR:
        blocked_r = "hourly change limit reached"
    if evidence:
        if sig["spurious"]:
            detail = "%d duplicate packets in 5 min (%.1f%% of the %d received): the peer re-sent packets that were only late" % (
                win["dup_rx"], sig["dup_pct"], win["rx_data"])
        else:
            detail = "%.1f%% of packets were re-sent on request with no timeouts and none abandoned: typical of reordering, not loss" % sig["nack_pct"]
        if not ctx.get("reorder_ok"):
            return "reordering", "%s; the installed core cannot absorb it - update it (shadowsplit update)" % detail, None
        mem["streak_calm"] = 0
        mem["streak_reo"] = mem.get("streak_reo", 0) + 1
        target = AGENT_REORDER_STEP if tol < AGENT_REORDER_STEP else (cap if (tol < cap and sig["spurious"]) else tol)
        target = min(target, cap)
        if now < mem.get("reorder_failed_until", 0):
            return "reordering", "%s; the last tolerance did not help, not retrying until %s" % (
                detail, time.strftime("%H:%M", time.localtime(mem["reorder_failed_until"]))), None
        if target <= tol:
            return "reordering", "%s; reorder_tolerance_ms is already at the strategy's limit (%d ms)" % (detail, tol), None
        if mem["streak_reo"] < AGENT_BAD_STREAK:
            return "reordering", "%s; confirming (%d/%d)" % (detail, mem["streak_reo"], AGENT_BAD_STREAK), None
        if blocked_r:
            return "reordering", "%s; would set reorder_tolerance_ms %d->%d but %s" % (detail, tol, target, blocked_r), None
        new = dict(tuning)
        new["reorder_tolerance_ms"] = target
        return "reordering", "%s -> reorder_tolerance_ms %d->%d (a gap must now outlast it before it counts as loss)" % (detail, tol, target), new
    mem["streak_reo"] = 0
    if ctx.get("reorder_ok") and tol > 0 and sig["absorbing"]:
        mem["streak_calm"] = 0
        return "reordering", "reorder_tolerance_ms=%d is absorbing reordering (%d gaps filled by themselves, %.1f%% of received packets); holding" % (
            tol, win["absorbed"], sig["absorbed_pct"]), None
    if ctx.get("reorder_ok") and tol > base_tol:
        mem["streak_calm"] = mem.get("streak_calm", 0) + 1
        if mem["streak_calm"] >= AGENT_GOOD_STREAK:
            if blocked_r:
                return "healthy", "no reordering for 10 min; would restore reorder_tolerance_ms=%d (it slows recovery from real loss) but %s" % (base_tol, blocked_r), None
            new = dict(tuning)
            new["reorder_tolerance_ms"] = base_tol
            return "healthy", "no reordering seen for 10 min -> reorder_tolerance_ms %d->%d (a tolerance slows recovery from real loss)" % (tol, base_tol), new
    else:
        mem["streak_calm"] = 0

    # --- ACK path starved: data goes out, few acknowledgements come back, and
    # there is no loss or reordering to explain it (typical ICMP rate limiting).
    ack_ratio = win["rtt_samples"] / float(win["sent"])
    rx_ok = (win.get("rx_data") or 0) >= AGENT_MIN_RX
    ooo_pct = 100.0 * (win.get("ooo_rx") or 0) / win["rx_data"] if rx_ok else None
    if win["sent"] >= AGENT_ACK_MIN_SENT and rp < 1.0 and gave == 0 and ack_ratio < AGENT_ACK_RATIO and (ooo_pct is None or ooo_pct < 2.0):
        mem["streak_ack"] = mem.get("streak_ack", 0) + 1
        detail = "only %.0f%% of %d data packets were acknowledged although just %.1f%% were re-sent" % (100 * ack_ratio, win["sent"], rp)
        if mem["streak_ack"] < AGENT_BAD_STREAK:
            return "icmp_throttle", "%s; confirming (%d/%d)" % (detail, mem["streak_ack"], AGENT_BAD_STREAK), None
        return "icmp_throttle", ("%s - the acknowledgement (ICMP) path looks rate-limited or lossy. No setting the agent can change helps; "
                                 "check the provider's ICMP limits (Tunnel doctor)" % detail), None
    mem["streak_ack"] = 0

    bad, good = rp >= p["enter"] or gave > 0, rp <= p["exit"] and gave == 0
    if bad:
        mem["streak_bad"] = mem.get("streak_bad", 0) + 1
        mem["streak_good"] = 0
    elif good:
        mem["streak_good"] = mem.get("streak_good", 0) + 1
        mem["streak_bad"] = 0
    else:
        mem["streak_bad"] = mem["streak_good"] = 0
        return "stable", "retransmit rate %.1f%% is inside the hysteresis band (%.1f-%.1f%%); holding" % (rp, p["exit"], p["enter"]), None

    pressured = ctx.get("cpu") is not None and ctx["cpu"] >= ctx.get("cpu_limit", 85)
    changes = [c for c in mem.get("changes", []) if now - c <= 3600]
    mem["changes"] = changes
    blocked = None
    if now < mem.get("cooldown_until", 0):
        blocked = "cooldown until %s" % time.strftime("%H:%M", time.localtime(mem["cooldown_until"]))
    elif len(changes) >= AGENT_MAX_CHANGES_PER_HOUR:
        blocked = "hourly change limit reached"

    if bad:
        jittery = srtt and var is not None and var / srtt >= p["jitter"]
        cond = "jitter" if jittery else "packet_loss"
        detail = "retransmit rate %.1f%%, %d gave up, srtt %s ms, rttvar %s ms" % (rp, gave, srtt, var)
        if pressured:
            return "resource_pressure", "%s; CPU is at %s%% (limit %s%%) so the agent will not escalate" % (detail, ctx["cpu"], ctx.get("cpu_limit")), None
        if mem["streak_bad"] < AGENT_BAD_STREAK:
            return cond, "%s; confirming (%d/%d)" % (detail, mem["streak_bad"], AGENT_BAD_STREAK), None
        new = dict(tuning)
        why = []
        if gave > 0 and tuning["max_retries"] < p["retries_cap"]:
            new["max_retries"] = min(p["retries_cap"], tuning["max_retries"] + 4)
            why.append("%d packets were abandoned -> max_retries %d->%d" % (gave, tuning["max_retries"], new["max_retries"]))
        if jittery and tuning["rto_min_ms"] < p["rto_cap"]:
            target = int(max(tuning["rto_min_ms"] * 1.5, srtt + 4 * var))
            new["rto_min_ms"] = min(p["rto_cap"], target)
            if new["rto_min_ms"] > tuning["rto_min_ms"]:
                why.append("RTT variance is high, so retransmits are likely spurious -> rto_min_ms %d->%d" % (tuning["rto_min_ms"], new["rto_min_ms"]))
            else:
                new["rto_min_ms"] = tuning["rto_min_ms"]
        if new == tuning:
            if cond == "packet_loss":
                return cond, "%s; this looks like real loss - the agent's knobs cannot add redundancy (no FEC in the protocol); try a lower MTU or check the path" % detail, None
            return cond, "%s; already at the strategy's limits" % detail, None
        if blocked:
            return cond, "%s; would change (%s) but %s" % (detail, "; ".join(why), blocked), None
        return cond, "; ".join(why), new

    if mem["streak_good"] < AGENT_GOOD_STREAK or tuning == baseline:
        return "healthy", "retransmit rate %.1f%%, srtt %s ms" % (rp, srtt), None
    new = {
        "rto_min_ms": max(baseline["rto_min_ms"], int(tuning["rto_min_ms"] * 0.75)),
        "max_retries": max(baseline["max_retries"], tuning["max_retries"] - 2),
    }
    if "reorder_tolerance_ms" in tuning:
        new["reorder_tolerance_ms"] = tuning["reorder_tolerance_ms"]
    if abs(new["rto_min_ms"] - baseline["rto_min_ms"]) <= baseline["rto_min_ms"] * 0.1:
        new["rto_min_ms"] = baseline["rto_min_ms"]
    if new == tuning:
        return "healthy", "retransmit rate %.1f%%, srtt %s ms" % (rp, srtt), None
    if blocked:
        return "healthy", "healthy for 10 min; would relax toward the baseline but %s" % blocked, None
    return "healthy", "healthy for 10 min (retransmit rate %.1f%%) -> stepping back toward the baseline" % rp, new


def _agent_tuning(cfg):
    rto = int(cfg.get("rto_min_ms", 200))
    if rto == 200 and (cfg.get("uplink_mode") == "split" or _truthy(cfg.get("uplink_listen"))):
        rto = 400     # the core raises a default floor itself in split mode (SPLIT_RTO_MIN_MS); report what it really runs
    return {"rto_min_ms": rto, "max_retries": int(cfg.get("max_retries", 8)),
            "reorder_tolerance_ms": int(cfg.get("reorder_tolerance_ms", 0) or 0)}


def _agent_confirmed(win, tuning):
    """Did the core report exactly these settings in its latest stats?  The
    reorder tolerance is compared only when the core reports it at all."""
    if win["core_rto_min_ms"] != tuning["rto_min_ms"] or win["core_max_retries"] != tuning["max_retries"]:
        return False
    rt = win.get("core_reorder_tolerance_ms")
    return rt is None or rt == tuning.get("reorder_tolerance_ms", 0)


_TUNING_KEYS = ("rto_min_ms", "max_retries", "reorder_tolerance_ms")


def _tuning_text(t):
    return " ".join("%s=%d" % (k, t.get(k, 0)) for k in _TUNING_KEYS)


def _agent_write_and_signal(inst, tuning, note):
    """Write the two live-tunable fields and SIGHUP the running core.  Returns
    the previous file content (for rollback) or raises ApiError."""
    cur = inst.cfg()
    clean, errs = validate(inst.role, dict(tuning), inst.name, cur)
    if errs:
        raise ApiError(400, "validation failed: %s" % errs)
    clean.pop("_warn", None)
    old = read_text(inst.path)
    _write_inst(inst, inst.role, clean, "%s %s" % (note, time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
    ok_cfg, detail = check_config_file(inst.role, inst.path)
    if not ok_cfg:
        atomic_write(inst.path, old, 0o640, SVC_USER)
        raise ApiError(400, "the core rejected the settings: %s" % detail[:200])
    pid = unit_status(inst, systemd_show([inst.unit]))["pid"]
    if pid > 0:
        try:
            os.kill(pid, signal.SIGHUP)
        except OSError as e:
            atomic_write(inst.path, old, 0o640, SVC_USER)
            raise ApiError(500, "could not signal the core: %s" % e)
    return old


def agent_tick_one(inst, settings, mem, ov_inst, samples, sysm, now):
    """One evaluation for one tunnel.  Applies at most one change."""
    cfg = inst.cfg()
    tuning = _agent_tuning(cfg)
    mem.setdefault("baseline", tuning)
    mem["baseline"] = _tun(mem["baseline"])
    win = agent_window(samples, now)

    pend = mem.get("pending")
    if pend:
        pend["tuning"] = _tun(pend["tuning"])
        if win and win["latest_ts"] > pend["at"] and _agent_confirmed(win, pend["tuning"]):
            _agent_log(mem, now, "verified", "the core confirmed %s" % _tuning_text(pend["tuning"]))
            mem.pop("pending", None)
        elif now > pend["deadline"]:
            try:
                atomic_write(inst.path, pend["old"], 0o640, SVC_USER)
                pid = unit_status(inst, systemd_show([inst.unit]))["pid"]
                if pid > 0:
                    os.kill(pid, signal.SIGHUP)
                _agent_log(mem, now, "rollback", "the core did not confirm the change within %ds - restored the previous settings" % AGENT_VERIFY_SEC)
            except OSError as e:
                _agent_log(mem, now, "error", "rollback failed: %s" % e)
            mem.pop("pending", None)
            mem["cooldown_until"] = now + AGENT_COOLDOWN_SEC
        mem["last_seen"] = _agent_tuning(inst.cfg())
        mem.update(condition="verifying", explanation="waiting for the core to confirm the last change",
                   metrics=win, tuning=tuning, at=now)
        return

    if mem.get("last_seen") and _tun(mem["last_seen"]) != tuning:
        mem["baseline"] = tuning
        mem["streak_bad"] = mem["streak_good"] = 0
        mem.pop("reorder_trial", None)
        _agent_log(mem, now, "manual", "settings changed outside the agent - new baseline %s" % _tuning_text(tuning))
    mem["last_seen"] = tuning

    # A reorder_tolerance_ms increase is kept only if it measurably lowered the
    # retransmit rate; otherwise it is rolled back and not retried for an hour.
    trial = mem.get("reorder_trial")
    if trial and now - trial["at"] >= AGENT_TRIAL_SEC:
        post = agent_window(samples, now, since=trial["at"] + AGENT_TRIAL_SETTLE_SEC)
        verdict, why = agent_trial_verdict(trial, post)
        if verdict == "keep":
            _agent_log(mem, now, "kept", "reorder_tolerance_ms=%d helped: %s" % (trial["to"], why))
            mem.pop("reorder_trial", None)
        elif verdict == "rollback" or now - trial["at"] > 1800:
            mem.pop("reorder_trial", None)
            if verdict == "rollback" and tuning.get("reorder_tolerance_ms", 0) == trial["to"]:
                back = dict(tuning)
                back["reorder_tolerance_ms"] = trial["from"]
                try:
                    old = _agent_write_and_signal(inst, back, "tolerance rolled back by the smart agent")
                except ApiError as e:
                    _agent_log(mem, now, "error", "could not roll back reorder_tolerance_ms: %s" % e.msg)
                else:
                    mem["pending"] = {"tuning": back, "old": old, "at": now, "deadline": now + AGENT_VERIFY_SEC}
                    mem["last_seen"] = back
                    mem["reorder_failed_until"] = now + AGENT_TRIAL_RETRY_SEC
                    mem["cooldown_until"] = now + AGENT_COOLDOWN_SEC
                    _agent_log(mem, now, "rollback", "reorder_tolerance_ms %d->%d did not help: %s - restored it; not retrying for 1 h" % (
                        trial["to"], trial["from"], why))
                    mem.update(condition="verifying", explanation="rolled back a tolerance that did not help; waiting for the core to confirm",
                               metrics=win, tuning=tuning, at=now)
                    return

    ctx = {"transport": str(cfg.get("transport", "spoof")).lower(), "live_ok": agent_live_capable(inst.role),
           "reorder_ok": agent_reorder_capable(inst.role),
           "active": ov_inst.get("active"), "restarts": ov_inst.get("restarts", 0), "uptime": ov_inst.get("uptime", 0),
           "cpu": (sysm or {}).get("cpu"), "cpu_limit": settings.get("cpu_limit", 85)}
    if cfg.get("uplink_mode") == "split":
        # A reconnecting uplink stream stalls the ACK path for a moment: the retransmissions
        # that follow are not packet loss, so the agent must not tune against them.
        up = read_uplink_stats(inst) or {}
        rc = up.get("uplink_reconnects")
        if rc is not None:
            if mem.get("uplink_rc") is not None and rc > mem["uplink_rc"]:
                mem["uplink_flap_at"] = now
            mem["uplink_rc"] = rc
        ctx["uplink_unstable"] = now - mem.get("uplink_flap_at", 0) < AGENT_WINDOW_SEC
    cond, expl, new = agent_decide(tuning, mem["baseline"], win, ctx, mem, settings.get("strategy"), now)
    if cond != mem.get("condition") or new:
        _agent_log(mem, now, cond, expl, win)
    mem.update(condition=cond, explanation=expl, metrics=win, tuning=tuning, at=now)
    if not new or new == tuning:
        return
    try:
        old = _agent_write_and_signal(inst, new, "tuned by the smart agent")
    except ApiError as e:
        _agent_log(mem, now, "error", "could not apply: %s" % e.msg)
        mem["cooldown_until"] = now + AGENT_COOLDOWN_SEC
        return
    mem["pending"] = {"tuning": new, "old": old, "at": now, "deadline": now + AGENT_VERIFY_SEC}
    mem["last_seen"] = new
    mem["changes"] = mem.get("changes", []) + [now]
    mem["cooldown_until"] = now + AGENT_COOLDOWN_SEC
    mem["streak_bad"] = mem["streak_good"] = 0
    mem["streak_reo"] = mem["streak_calm"] = 0
    if new.get("reorder_tolerance_ms", 0) > tuning.get("reorder_tolerance_ms", 0):
        mem["reorder_trial"] = {"at": now, "from": tuning.get("reorder_tolerance_ms", 0), "to": new["reorder_tolerance_ms"],
                                "retx_pct": (win or {}).get("retx_pct")}
    _agent_log(mem, now, "applied", ", ".join("%s %d->%d" % (k, tuning.get(k, 0), new.get(k, 0)) for k in _TUNING_KEYS
                                              if tuning.get(k, 0) != new.get(k, 0)) + " (sent SIGHUP; waiting for the core to confirm)")


def agent_reset(name):
    """Restore the operator's baseline tuning and pause the agent."""
    inst = _inst_or_404(name)
    with AGENT_LOCK:
        st = agent_state_all()
        mem = st.setdefault(name, {})
        base = _tun(mem.get("baseline") or _agent_tuning(inst.cfg()))
        mem.pop("reorder_trial", None)
        now = time.time()
        mem.pop("pending", None)
        if _agent_tuning(inst.cfg()) != base:
            if not agent_live_capable(inst.role):
                raise ApiError(409, "the installed core cannot apply settings live - edit the tunnel instead")
            old = _agent_write_and_signal(inst, base, "reset to baseline by the operator")
            mem["pending"] = {"tuning": base, "old": old, "at": now, "deadline": now + AGENT_VERIFY_SEC}
        mem["last_seen"] = base
        mem["paused_until"] = now + AGENT_RESET_PAUSE_SEC
        mem["streak_bad"] = mem["streak_good"] = 0
        mem.update(tuning=base, condition="paused", at=now,
                   explanation="reset to the baseline by the operator; paused for 30 min")
        _agent_log(mem, now, "reset", "operator reset to baseline %s; paused 30 min" % _tuning_text(base))
        _agent_save_state(st)
    return {"ok": True, "baseline": base}


# -- sync of the on/off switch and strategy with the paired panel
def _agent_payload(name, s):
    return {"name": name, "settings": {k: s.get(k, AGENT_DEFAULTS[k]) for k in AGENT_DEFAULTS}}


def agent_receive(name, incoming):
    """Apply settings pushed by the peer.  Newer revision wins; an equal
    revision with different content is a conflict both sides must see."""
    inc = dict(AGENT_DEFAULTS)
    inc.update({k: incoming.get(k) for k in AGENT_DEFAULTS if k in incoming})
    inc.update(agent_check_settings({k: incoming[k] for k in ("enabled", "strategy", "cpu_limit") if k in incoming}))
    inc["rev"] = as_int(incoming.get("rev"), 0, 2 ** 31) or 0
    with AGENT_LOCK:
        cur = agent_settings(name)
        same = all(cur.get(k) == inc.get(k) for k in ("enabled", "strategy", "cpu_limit"))
        if inc["rev"] > cur["rev"] or (inc["rev"] == cur["rev"] and same):
            _agent_save_settings(name, inc)
            st = agent_state_all()
            st.setdefault(name, {})["sync"] = {"state": "synced", "at": time.time(), "peer_rev": inc["rev"]}
            _agent_save_state(st)
            return {"ok": True, "settings": inc}
        return {"ok": False, "conflict": True, "settings": cur}


def agent_push(name):
    """Send this tunnel's agent settings to the paired panel and record the
    outcome; the UI never reports 'synced' without the peer's acknowledgement."""
    pc = peer_map().get(name)
    if not pc:
        res = {"state": "unpaired", "at": time.time()}
    else:
        s = agent_settings(name)
        try:
            r = _peer_request("POST", "/api/sync/agent", _agent_payload(name, s), timeout=8, peer=pc)
            if r.get("ok"):
                outbox_clear(name, kind="agent")
                res = {"state": "synced", "at": time.time(), "peer_rev": s["rev"]}
            elif r.get("conflict"):
                ps = r.get("settings") or {}
                if (ps.get("rev") or 0) > s["rev"]:
                    agent_receive(name, ps)
                    res = {"state": "synced", "at": time.time(), "peer_rev": ps.get("rev"), "note": "adopted the peer's newer settings"}
                else:
                    res = {"state": "conflict", "at": time.time(), "error": "both panels changed this tunnel's agent settings; change it again on one side to resolve"}
            else:
                res = {"state": "failed", "at": time.time(), "error": str(r.get("error") or "rejected")}
        except (ApiError, Exception) as e:
            msg = getattr(e, "msg", None) or str(e)
            try:
                outbox_put(name, _agent_payload(name, s), kind="agent")      # the peer pulls it through its tunnel
                res = {"state": "queued", "at": time.time(), "error": msg}
            except Exception:
                res = {"state": "failed", "at": time.time(), "error": msg}
    with AGENT_LOCK:
        st = agent_state_all()
        st.setdefault(name, {})["sync"] = res
        _agent_save_state(st)
    return res


def agent_reconcile():
    """Per paired panel: pull its settings for our tunnels that use it; adopt
    newer ones, push ours when newer.  A panel that is down is skipped without
    affecting the others."""
    pm = peer_map()
    groups = {}
    for inst in instances():
        c = pm.get(inst.name)
        if c:
            groups.setdefault(peer_id(c["peer_url"]), (c, []))[1].append(inst)
    for c, insts in groups.values():
        try:
            remote = (_peer_request("GET", "/api/sync/agent", timeout=8, peer=c) or {}).get("tunnels") or {}
        except Exception:
            continue
        for inst in insts:
            _agent_reconcile_one(inst, remote)


def _agent_reconcile_one(inst, remote):
    mine, theirs = agent_settings(inst.name), remote.get(inst.name)
    if not isinstance(theirs, dict):
        if mine["rev"] > 0:
            agent_push(inst.name)
        return
    their_rev = theirs.get("rev") or 0
    if their_rev > mine["rev"]:
        agent_receive(inst.name, theirs)
    elif their_rev < mine["rev"]:
        agent_push(inst.name)
    else:
        same = all(mine.get(k) == theirs.get(k) for k in ("enabled", "strategy", "cpu_limit"))
        res = ({"state": "synced", "at": time.time(), "peer_rev": their_rev} if same else
               {"state": "conflict", "at": time.time(), "peer_rev": their_rev,
                "error": "both panels hold different settings at the same revision; change it again on one side to resolve"})
        with AGENT_LOCK:
            st = agent_state_all()
            if (st.get(inst.name, {}).get("sync") or {}).get("state") != res["state"]:
                st.setdefault(inst.name, {})["sync"] = res
                _agent_save_state(st)


def agent_loop():
    last_sync = 0
    while True:
        time.sleep(AGENT_EVAL_SEC)
        try:
            now = time.time()
            if now - last_sync >= 60:
                last_sync = now
                agent_reconcile()
                meta_reconcile()
            state = load_state() or {}
            fresh = now - state.get("ts", 0) < SAMPLE_SEC * 4
            insts = instances()
            props = systemd_show([i.unit for i in insts]) if insts else {}
            with AGENT_LOCK:
                st = agent_state_all()
                for inst in insts:
                    s = agent_settings(inst.name)
                    mem = st.setdefault(inst.name, {})
                    if not s["enabled"]:
                        if mem.get("condition") != "off":
                            mem.update(condition="off", explanation="the agent is off for this tunnel", at=now)
                        mem.pop("pending", None)
                        continue
                    if not fresh:
                        mem.update(condition="no_metrics", explanation="the monitor service is not running", at=now)
                        continue
                    ovi = unit_status(inst, props)
                    samples = (state.get("arq_samples") or {}).get(inst.name) or []
                    try:
                        agent_tick_one(inst, s, mem, ovi, samples, state.get("system"), now)
                    except Exception as e:
                        _agent_log(mem, now, "error", "evaluation failed: %s" % e)
                _agent_save_state(st)
        except Exception as e:
            sys.stderr.write("agent loop error: %r\n" % (e,))


def api_agent_get(req):
    role = get_role()
    st = agent_state_all()
    out = {}
    for inst in instances():
        mem = st.get(inst.name, {})
        out[inst.name] = {
            "settings": agent_settings(inst.name),
            "direction": "upload (client -> server)" if role == "client" else "download (server -> client)",
            "transport": str(inst.cfg().get("transport", "spoof")).lower(),
            "state": {k: mem.get(k) for k in ("condition", "explanation", "metrics", "tuning", "baseline", "pending",
                                              "cooldown_until", "paused_until", "sync", "at")},
            "log": (mem.get("log") or [])[-30:],
        }
        if out[inst.name]["state"].get("pending"):
            out[inst.name]["state"]["pending"] = {"tuning": mem["pending"]["tuning"], "deadline": mem["pending"]["deadline"]}
    return {"tunnels": out, "strategies": list(AGENT_STRATEGIES), "live_ok": agent_live_capable(role) if role else False}


def api_agent_set(req, name):
    inst = _inst_or_404(name)
    d = agent_check_settings(req.json if isinstance(req.json, dict) else {})
    if not d:
        raise ApiError(400, "nothing to change")
    with AGENT_LOCK:
        s = agent_settings(name)
        st = agent_state_all()
        mem = st.setdefault(name, {})
        peer_rev = ((mem.get("sync") or {}).get("peer_rev") or 0)
        s.update(d)
        s["rev"] = max(s["rev"], peer_rev) + 1
        s["updated"] = time.time()
        s["by"] = socket.gethostname()
        if d.get("enabled"):
            mem["baseline"] = _agent_tuning(inst.cfg())
            mem["last_seen"] = mem["baseline"]
            mem["streak_bad"] = mem["streak_good"] = 0
            mem.pop("paused_until", None)
        _agent_log(mem, time.time(), "settings", "agent %s, strategy %s, cpu limit %s%%" % (
            "on" if s["enabled"] else "off", s["strategy"], s["cpu_limit"]))
        _agent_save_settings(name, s)
        _agent_save_state(st)
    return {"ok": True, "settings": s, "sync": agent_push(name)}


def api_sync_agent_get(req):
    allowed = getattr(req, "sync_allowed", None)
    return {"tunnels": {i.name: agent_settings(i.name) for i in instances()
                        if allowed is None or i.name in allowed}}


def api_sync_agent_post(req):
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name", ""))
    _sync_scope(req, name)
    _inst_or_404(name)
    return agent_receive(name, d.get("settings") or {})


# ------------------------------------------------------------------ telegram --
# A Telegram bot inside the panel (stdlib only, long polling).  The bot token is
# kept in its own 0600 file and is never returned by the API, logged or audited.
# Only configured admin chat IDs get any answer - everyone else is ignored
# silently.  Admins have a level: view (read only), operate (tunnel start/stop/
# restart, agent on/off/reset) or full (also restart core/panel, reset password).
# Dangerous actions need a confirm button.  The bot can also act on a PAIRED
# panel (typically the Iran side) through the token-authed /api/sync/action,
# which only reaches the tunnels paired with that token.  Speed tests and
# update/rollback are not available here yet.
TG_TOKEN_FILE = os.path.join(ETC, "telegram.token")
TG_LEADER_FILE = os.path.join(RUN, "telegram.lock")     # one process per server may poll / send alerts
# Under ETC, not STATE: the panel's systemd unit can only write ETC, the unit dir and /run/shadow-split.
TG_STATE_FILE = os.path.join(ETC, "telegram-state.json")
TG_AUDIT_FILE = os.path.join(ETC, "telegram-audit.jsonl")
TG_API = ("https", "api.telegram.org", 443)      # tests point this at a fake server
TG_LEVELS = ("view", "operate", "full")
TG_RANK = {"view": 0, "operate": 1, "full": 2}
TG_AUDIT_DAYS = 30
TG_CONFIRM_SEC = 90
TG_STALE_MSG_SEC = 120          # text commands older than this (bot was offline) are ignored
TG_ALERT_MIN_GAP = 600          # the same alert at most once per 10 min
TG_ALERT_BURST = 10             # and at most this many alerts per 10 min in total
TG_LOCK = threading.RLock()
_TG_STATUS = {"ok": None, "error": "", "at": 0, "bot": "", "route": ""}
_TG_POLL = {"ok": None, "error": "", "at": 0}      # the long-polling loop's own health (separate from the test button)
_TG_PENDING = {}                # confirm id -> pending action
_TG_SENT = {}                   # alert key -> last time sent
_TG_RECENT = []                 # times of recent alerts
_TG_DENIED = {}                 # chat id -> last time a denied attempt was audited
_TG_PRUNE = {"at": 0}
_TG_STOP = threading.Event()    # set by tests to end the background loops
_TG_LEADER = {"fd": None}       # held for the life of the process once this one is the poller
_TG_AL = {"inited": False, "down": {}, "cond": {}, "agent_ts": {}, "peer_bad": {}, "peer_sent": {}, "upd": None}
# action -> (minimum level, needs a confirm button)
TG_ACTIONS = {
    "tunnel_start": ("operate", False), "tunnel_stop": ("operate", True), "tunnel_restart": ("operate", True),
    "agent_on": ("operate", False), "agent_off": ("operate", False), "agent_reset": ("operate", True),
    "core_restart": ("full", True), "panel_restart": ("full", True), "resetpass": ("full", True),
    "admin_remove": ("full", True), "tunnel_speed": ("operate", False),
}
TG_SHORT = {"speed": "tunnel_speed", "start": "tunnel_start", "stop": "tunnel_stop", "restart": "tunnel_restart",
            "on": "agent_on", "off": "agent_off", "reset": "agent_reset",
            "core": "core_restart", "panel": "panel_restart", "pass": "resetpass", "rmadmin": "admin_remove"}
TG_ALERT_KINDS = ("down", "errors", "agent", "update", "peer")
TG_TRAFFIC = {"off": 0, "daily": 86400, "weekly": 7 * 86400}     # report interval in seconds
TG_TRAFFIC_FILE = os.path.join(ETC, "telegram-traffic.json")
TG_INVITE_SEC = 600
_TG_INVITES = {}                # code -> {"level", "by", "exp"}
_TG_JOIN_FAILS = {}             # chat id -> times of wrong /join codes
_TG_TRAFFIC_MEM = {"last": 0, "base": {}}      # used when the traffic file cannot be written
TG_TOKEN_RE = re.compile(r"^\d{5,16}:[A-Za-z0-9_-]{30,}$")


def tg_is_leader():
    """True when THIS process is the only one on the server allowed to poll Telegram and send
    alerts.  If a second panel process ever runs (for example one left over from an update),
    both would answer every message, so the loser stays quiet until the holder exits."""
    if _TG_LEADER["fd"] is not None:
        return True
    try:
        os.makedirs(os.path.dirname(TG_LEADER_FILE), exist_ok=True)
        fd = os.open(TG_LEADER_FILE, os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            os.close(fd)
            return False
        _TG_LEADER["fd"] = fd
        return True
    except OSError:
        return True                                    # cannot create the lock: do not silence the bot


def tg_config():
    t = load_panel().get("telegram") or {}
    admins = []
    for a in t.get("admins") or []:
        try:
            cid = int(a.get("id"))
        except (TypeError, ValueError, AttributeError):
            continue
        admins.append({"id": cid, "level": a.get("level") if a.get("level") in TG_LEVELS else "view",
                       "name": str(a.get("name") or "")[:40]})
    proxy = str(t.get("proxy") or "")
    # the saved proxy is only used while switched on (default: on once a proxy has been entered)
    return {"enabled": bool(t.get("enabled")), "admins": admins, "proxy": proxy,
            "proxy_on": bool(t.get("proxy_on", bool(proxy))), "alerts": _tg_alerts_of(t), "backup": bool(t.get("backup"))}


def _tg_alerts_of(t):
    """Notification switches: a master switch, one per kind (all on by default) and the traffic report schedule."""
    a = t.get("alerts") or {}
    out = {"on": bool(a.get("on", True))}
    for k in TG_ALERT_KINDS:
        out[k] = bool(a.get(k, True))
    out["traffic"] = a.get("traffic") if a.get("traffic") in TG_TRAFFIC else "off"
    return out


def tg_alerts_enabled(kind=None, cfg=None):
    a = (cfg or tg_config())["alerts"]
    if not a["on"]:
        return False
    if kind == "traffic":
        return a["traffic"] != "off"
    return kind is None or a.get(kind, True)


def tg_update_config(mutator):
    with TG_LOCK:
        p = load_panel()
        t = dict(p.get("telegram") or {})
        mutator(t)
        p["telegram"] = t
        save_panel(p)


def tg_set_alerts(patch):
    """Change notification switches (panel form and bot share this).  Unknown keys are rejected."""
    if not isinstance(patch, dict):
        raise ApiError(400, "alerts must be an object")
    for k, v in patch.items():
        if k == "traffic":
            if v not in TG_TRAFFIC:
                raise ApiError(400, "traffic must be one of: %s" % ", ".join(TG_TRAFFIC))
        elif k not in ("on",) + TG_ALERT_KINDS or not isinstance(v, bool):
            raise ApiError(400, "unknown notification setting: %s" % k)

    def go(t):
        a = _tg_alerts_of(t)
        a.update(patch)
        t["alerts"] = a
    tg_update_config(go)


def tg_proxy_suggestion():
    """A SOCKS5 address worth offering: this node's first client tunnel's own SOCKS5 port.  Only the
    client side of a tunnel listens on one; on the server side there is nothing to suggest."""
    for inst in instances():
        if inst.role == "client":
            try:
                port = int(inst.cfg().get("socks5_port") or 0)
            except (TypeError, ValueError):
                port = 0
            if port:
                return "127.0.0.1:%d" % port
    return ""


def tg_token():
    return read_text(TG_TOKEN_FILE).strip()


def _tg_scrub(msg, token=None):
    """Remove the bot token (and any /bot<token> URL part) from text that may be shown or logged."""
    s = str(msg)
    token = tg_token() if token is None else token
    if token:
        s = s.replace(token, "***")
    return re.sub(r"/bot\d+:[A-Za-z0-9_-]+", "/bot***", s)


def _tg_dechunk(body):
    out, i = b"", 0
    while True:
        j = body.find(b"\r\n", i)
        if j < 0:
            break
        try:
            n = int(body[i:j].split(b";")[0], 16)
        except ValueError:
            break
        if n == 0:
            break
        out += body[j + 2:j + 2 + n]
        i = j + 2 + n + 2
    return out


_TG_DNS = {}                     # host -> (expires, addresses): resolving on every call is slow on some VPS resolvers


def _tg_addrs(host, port):
    """Addresses of `host`, IPv4 first, cached for 5 min."""
    hit = _TG_DNS.get((host, port))
    if hit and hit[0] > time.time():
        return hit[1]
    infos = socket.getaddrinfo(host, port, 0, socket.SOCK_STREAM)
    infos.sort(key=lambda i: 0 if i[0] == socket.AF_INET else 1)
    _TG_DNS[(host, port)] = (time.time() + 300, infos)
    return infos


def _tg_connect(host, port, timeout):
    """TCP connect for the Bot API.  IPv4 goes first and each address gets a short timeout: a server
    whose IPv6 route is broken must not wait out the whole timeout before IPv4 is tried."""
    err = None
    for fam, typ, proto, _, addr in _tg_addrs(host, port):
        s = socket.socket(fam, typ, proto)
        try:
            s.settimeout(min(timeout, 6))
            s.connect(addr)
            s.settimeout(timeout)
            return s
        except OSError as e:
            s.close()
            err = e
    _TG_DNS.pop((host, port), None)              # all failed: look the name up again next time
    raise err or OSError("no address for %s" % host)


class _TgPreSend(OSError):
    """Connecting or the TLS handshake failed before any request bytes went out."""


def _tg_once(proxy, https, host, port, path, data, timeout, ctype="application/json"):
    """One HTTPS POST to the Bot API (certificate verified: the token is in the URL),
    directly or through a SOCKS5 proxy.  Returns (status, body)."""
    try:                                         # failures up to here mean nothing was sent: safe to retry
        if proxy:
            sock = _socks5_connect(proxy[0], proxy[1], host, port, timeout)
        else:
            sock = _tg_connect(host, port, timeout)
        if https:
            try:
                sock = ssl.create_default_context().wrap_socket(sock, server_hostname=host)
            except Exception:
                sock.close()
                raise
    except (OSError, ssl.SSLError) as e:
        raise _TgPreSend(str(e))
    try:
        sock.settimeout(timeout)
        head = ("POST %s HTTP/1.1\r\nHost: %s\r\nContent-Type: %s\r\nContent-Length: %d\r\n"
                "Connection: close\r\n\r\n" % (path, host, ctype, len(data))).encode()
        sock.sendall(head + data)
        buf = b""
        while True:
            chunk = sock.recv(65536)
            if not chunk:
                break
            buf += chunk
            if len(buf) > 4_000_000:
                break
    finally:
        try:
            sock.close()
        except OSError:
            pass
    hdr, _, body = buf.partition(b"\r\n\r\n")
    lines = hdr.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1]) if lines and len(lines[0].split()) > 1 else 0
    if any(l.lower().startswith("transfer-encoding:") and "chunked" in l.lower() for l in lines[1:]):
        body = _tg_dechunk(body)
    return status, body


def _tg_explain(err, route):
    """Say which route failed, and what a connection-level failure usually means."""
    out = "%s [%s]" % (err, route)
    low = str(err).lower()
    if route == "direct" and any(w in low for w in ("handshake", "timed out", "refused", "unreachable", "reset")):
        out += " - Telegram seems unreachable directly from this server: enter a SOCKS5 proxy below and switch it on"
    elif route != "direct" and any(w in low for w in ("handshake", "timed out", "refused", "unreachable", "reset", "socks")):
        out += " - the proxy could not reach Telegram: check that it is running and is a SOCKS5 proxy without a password"
    return out


def tg_call(method, params=None, timeout=25, cfg=None):
    """Bot API call -> the 'result' field.  Raises RuntimeError with a scrubbed message.
    The route used (direct / proxy) is kept in _TG_STATUS and named in every error."""
    token = tg_token()
    if not token:
        raise RuntimeError("no bot token set")
    cfg = cfg or tg_config()
    proxy = None
    if cfg["proxy"] and cfg.get("proxy_on", True):
        ph, _, pp = cfg["proxy"].partition(":")
        proxy = (ph, int(pp or "1080"))
    route = "via proxy %s:%d" % proxy if proxy else "direct"
    _TG_STATUS["route"] = route
    scheme, host, port = TG_API
    data = json.dumps(params or {}).encode()
    for attempt in (1, 2):                      # a TLS handshake can time out once on a flaky path
        try:
            status, raw = _tg_once(proxy, scheme == "https", host, port, "/bot%s/%s" % (token, method), data, timeout)
            d = json.loads(raw.decode() or "{}")
            break
        except Exception as e:
            if attempt == 1 and method != "getUpdates" and isinstance(e, _TgPreSend):
                continue                           # retried ONLY before sending, so a message can never go out twice
            raise RuntimeError(_tg_explain(_tg_scrub(e, token), route))
    if not d.get("ok"):
        raise RuntimeError(_tg_scrub(d.get("description") or ("HTTP %d" % status), token))
    return d.get("result")


def _tg_multipart(fields, fname, data, ctype="application/gzip"):
    b = "----shadowsplit" + secrets.token_hex(8)
    parts = [("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % (b, k, v)).encode() for k, v in fields.items()]
    parts.append(("--%s\r\nContent-Disposition: form-data; name=\"document\"; filename=\"%s\"\r\nContent-Type: %s\r\n\r\n" % (b, fname, ctype)).encode()
                 + data + b"\r\n")
    parts.append(("--%s--\r\n" % b).encode())
    return b"".join(parts), "multipart/form-data; boundary=" + b


def tg_send_document(chat, fname, data, caption="", cfg=None, timeout=120):
    """sendDocument with an in-memory file (nothing is written to this server's disk)."""
    token = tg_token()
    if not token:
        raise RuntimeError("no bot token set")
    cfg = cfg or tg_config()
    proxy = None
    if cfg["proxy"] and cfg.get("proxy_on", True):
        ph, _, pp = cfg["proxy"].partition(":")
        proxy = (ph, int(pp or "1080"))
    route = "via proxy %s:%d" % proxy if proxy else "direct"
    body, ctype = _tg_multipart({"chat_id": chat, "caption": caption[:900]}, fname, data)
    scheme, host, port = TG_API
    for attempt in (1, 2):
        try:
            status, raw = _tg_once(proxy, scheme == "https", host, port, "/bot%s/sendDocument" % token, body, timeout, ctype=ctype)
            d = json.loads(raw.decode() or "{}")
            break
        except Exception as e:
            if attempt == 1 and isinstance(e, _TgPreSend):
                continue
            raise RuntimeError(_tg_explain(_tg_scrub(e, token), route))
    if not d.get("ok"):
        raise RuntimeError(_tg_scrub(d.get("description") or ("HTTP %d" % status), token))
    return d.get("result")


TG_BACKUP_FILE = os.path.join(ETC, "telegram-backup.json")
TG_BACKUP_EVERY = 86400
TG_BACKUP_RETRY = 900
TG_BACKUP_MAX = 45 * 1024 * 1024         # the Bot API accepts at most 50 MB
_TG_BACKUP_TRY = {"at": 0.0}


def tg_backup_build():
    """-> (filename, tar.gz bytes) of the configuration only (small; no logs, history or bot token)."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        for rel in ("config.toml", "role", "psk", "panel.json", "agent.json", "bridges.json"):
            f = os.path.join(ETC, rel)
            if os.path.isfile(f):
                tf.add(f, arcname=rel)
        if os.path.isdir(TUNNELS):
            for n in sorted(os.listdir(TUNNELS)):
                if n.endswith(".toml"):
                    tf.add(os.path.join(TUNNELS, n), arcname="tunnels/" + n)
    data = buf.getvalue()
    if len(data) > TG_BACKUP_MAX:
        raise RuntimeError("the backup is larger than Telegram allows (%d bytes)" % len(data))
    return "shadow-backup-%s-%s.tar.gz" % (socket.gethostname(), time.strftime("%Y%m%d-%H%M")), data


def tg_backup_send(now=None):
    """Send a fresh backup to every FULL admin, keep nothing here.  -> number of admins reached."""
    name, data = tg_backup_build()
    cfg = tg_config()
    sent = 0
    for a in cfg["admins"]:
        if a["level"] != "full":
            continue
        tg_send_document(a["id"], name, data, "🗄 Shadow Split backup · %s · %s (%d KB). Contains keys - keep it private." % (
            socket.gethostname(), PANEL_VERSION, max(1, len(data) // 1024)), cfg=cfg)
        sent += 1
    if sent:
        try:
            atomic_write(TG_BACKUP_FILE, json.dumps({"last": time.time() if now is None else now, "size": len(data)}), 0o600)
        except OSError as e:
            sys.stderr.write("telegram backup state not saved: %s\n" % e)
        tg_audit(0, "bot", "-", "backup", "%d KB" % (len(data) // 1024), "sent to %d admin(s)" % sent)
    return sent


def tg_backup_state():
    try:
        return json.loads(read_text(TG_BACKUP_FILE) or "{}")
    except ValueError:
        return {}


def tg_backup_check(now=None):
    """Daily schedule (only while switched on); a failed attempt is retried after 15 minutes."""
    now = now or time.time()
    cfg = tg_config()
    if not cfg["backup"] or not any(a["level"] == "full" for a in cfg["admins"]):
        return False
    last = tg_backup_state().get("last", 0)
    if last and now - last < TG_BACKUP_EVERY:
        return False
    if now - _TG_BACKUP_TRY["at"] < TG_BACKUP_RETRY:
        return False
    _TG_BACKUP_TRY["at"] = now
    try:
        return tg_backup_send(now) > 0
    except RuntimeError as e:
        tg_notify("backup-fail", "⚠️ The daily backup could not be sent: %s" % str(e)[:200], now, "errors")
        return False


def tg_send(chat, text, keyboard=None, cfg=None, html=False):
    """html=True: `text` is Telegram HTML (the menus); otherwise it is plain text."""
    p = {"chat_id": chat, "text": str(text)[:4000], "disable_web_page_preview": True}
    if html:
        p["parse_mode"] = "HTML"
    if keyboard:
        p["reply_markup"] = {"inline_keyboard": keyboard}
    return tg_call("sendMessage", p, cfg=cfg)


# -- audit log (30 days) -----------------------------------------------------
def tg_audit(chat, name, level, action, target="", result="ok", src="telegram"):
    ent = {"ts": round(time.time(), 1), "chat": chat, "name": name, "level": level, "action": action,
           "target": str(target)[:60], "result": str(result)[:200], "src": src}
    with TG_LOCK:
        try:                                    # an unwritable audit file must never stop the bot
            os.makedirs(os.path.dirname(TG_AUDIT_FILE), exist_ok=True)
            fd = os.open(TG_AUDIT_FILE, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
            with os.fdopen(fd, "a", encoding="utf-8") as f:
                f.write(json.dumps(ent) + "\n")
            if time.time() - _TG_PRUNE["at"] > 3600:
                _TG_PRUNE["at"] = time.time()
                tg_audit_prune()
        except OSError as e:
            sys.stderr.write("telegram audit not written: %s\n" % e)


def tg_audit_prune(now=None):
    cut = (now or time.time()) - TG_AUDIT_DAYS * 86400
    rows = tg_audit_read(100000)
    keep = [r for r in rows if r.get("ts", 0) >= cut]
    if len(keep) != len(rows):
        atomic_write(TG_AUDIT_FILE, "".join(json.dumps(r) + "\n" for r in keep), 0o600)
    return len(rows) - len(keep)


def tg_audit_read(n=50):
    rows = []
    for line in read_text(TG_AUDIT_FILE).splitlines():
        try:
            rows.append(json.loads(line))
        except ValueError:
            continue
    return rows[-n:]


# -- actions -------------------------------------------------------------------
def _tg_req(body=None):
    r = Req()
    r.json = body if body is not None else {}
    r.query = {}
    r.token = ""
    return r


def tg_reset_password():
    pw = secrets.token_urlsafe(14)
    p = load_panel()
    p["pw"] = hash_pw(pw)
    save_panel(p)
    with SESS_LOCK:
        SESSIONS.clear()
        _save_sessions()
    return pw


def _tg_peer(scope):
    for n, c in peer_map().items():
        if peer_id(c["peer_url"]) == scope:
            return c
    raise ApiError(404, "that peer panel is no longer paired")


def tg_scope_label(scope):
    if scope == "L":
        return "this panel"
    try:
        return urllib.parse.urlparse(_tg_peer(scope)["peer_url"]).hostname or scope
    except ApiError:
        return scope


def tg_execute(action, scope, name):
    """Run an action here (scope 'L') or on a paired panel.  -> text for the admin."""
    if scope != "L":
        if action in ("resetpass", "admin_remove", "tunnel_speed"):
            raise ApiError(400, "that can only be done on this panel")
        r = _peer_request("POST", "/api/sync/action", {"action": action, "name": name}, timeout=10, peer=_tg_peer(scope))
        return "%s on %s: %s" % (action, tg_scope_label(scope), "done" if r.get("ok") else (r.get("error") or "failed"))
    return _tg_local_action(action, name)


def _tg_local_action(action, name):
    if action == "tunnel_speed":
        inst = find_inst(name)
        if not inst or inst.role != "client":
            raise ApiError(400, "the speed test needs a client tunnel on this panel")
        r = speedtest_run(inst, None, streams=4, seconds=8)
        if not r["success"]:
            return "speed test %s: failed - %s" % (name, r.get("error") or "no data")
        return "speed test %s: %.1f Mbps, first byte %s ms, %d/%d streams" % (
            name, r["mbps"], int(r["ttfb_ms"]) if r.get("ttfb_ms") is not None else "?", r["ok_streams"], r["streams"])
    if action in ("tunnel_start", "tunnel_stop", "tunnel_restart"):
        r = api_action(None, name, action.split("_", 1)[1])
        return "tunnel %s: %s -> %s" % (name, action.split("_", 1)[1], r.get("active"))
    if action in ("agent_on", "agent_off"):
        api_agent_set(_tg_req({"enabled": action == "agent_on"}), name)
        return "agent %s for %s" % ("on" if action == "agent_on" else "off", name)
    if action == "agent_reset":
        agent_reset(name)
        return "agent for %s reset to its baseline (paused 30 min)" % name
    if action == "core_restart":
        res = api_core_restart(None)
        return "core restart: %s" % ", ".join("%s %s" % (r["name"], "ok" if r["ok"] else "FAILED") for r in res["results"])
    if action == "panel_restart":
        _restart_panel_soon()
        return "the panel is restarting"
    if action == "resetpass":
        return "New panel password (shown once, all sessions were signed out):\n%s" % tg_reset_password()
    if action == "admin_remove":
        tg_admin_remove(int(name))
        return "Admin %s removed" % name
    raise ApiError(400, "unknown action")


def api_sync_action(req):
    """A paired panel's bot asks this panel to act.  Token-authed; tunnel actions
    only reach tunnels paired with that token."""
    d = req.json if isinstance(req.json, dict) else {}
    act, name = str(d.get("action", "")), str(d.get("name", ""))
    allowed = getattr(req, "sync_allowed", None)
    if act == "status":
        return api_sync_overview(req)
    if act not in TG_ACTIONS or act in ("resetpass", "admin_remove", "tunnel_speed"):
        raise ApiError(400, "unknown action")
    if act == "core_restart":
        results = []
        for inst in instances():
            if allowed is None or inst.name in allowed:
                rc, out, err = ctl("restart", inst.unit)
                results.append({"name": inst.name, "ok": rc == 0})
        out = {"ok": all(r["ok"] for r in results), "results": results}
    elif act == "panel_restart":
        _restart_panel_soon()
        out = {"ok": True}
    else:
        _sync_scope(req, name)
        _inst_or_404(name)
        _tg_local_action(act, name)
        out = {"ok": True}
    tg_audit(0, "peer panel", "-", act, name, "ok", src="sync")
    return out


# -- messages: HTML text + inline-keyboard menus, edited in place ------------------
def _h(x):
    return _html.escape(str(x), quote=False)


def _b(text, data):
    return {"text": text, "callback_data": data}


TG_COMMANDS = [("menu", "Main menu"), ("status", "Tunnels here and on paired panels"), ("tunnels", "Start, stop, restart tunnels"),
               ("agent", "Smart agent"), ("events", "Last events"), ("health", "Health checks"), ("traffic", "Traffic usage")]
_TG_SEEN = deque(maxlen=500)     # update ids already handled (a repeated delivery must not act twice)


def _tg_nav(refresh=None, back=None):
    row = []
    if back:
        row.append(_b("‹ Back", back))
    if refresh:
        row.append(_b("🔄 Refresh", refresh))
    return [row + [_b("🏠 Menu", "m:main")]]


def _tg_local_rows():
    insts = instances()
    props = systemd_show([i.unit for i in insts]) if insts else {}
    st = load_state()
    fresh = bool(st) and time.time() - st.get("ts", 0) < SAMPLE_SEC * 4
    return [describe(i, props, st if fresh else None) for i in insts]


def fmt_dur(s):
    s = int(s)
    return "%dd%dh" % (s // 86400, s % 86400 // 3600) if s >= 86400 else "%dh%dm" % (s // 3600, s % 3600 // 60) if s >= 3600 else "%dm" % (s // 60)


def _tg_tunnel_line(d):
    a = d.get("arq") or {}
    bits = [d.get("active", "?")]
    if d.get("active") == "active":
        bits.append("up %s" % fmt_dur(d.get("uptime", 0)))
    if a.get("retx_pct") is not None:
        bits.append("retx %.1f%%" % a["retx_pct"])
    if a.get("srtt_ms") is not None:
        bits.append("rtt %d ms" % a["srtt_ms"])
    return "%s <b>%s</b> · %s" % ("🟢" if d.get("active") == "active" else "🔴", _h(d["name"]), _h(" · ".join(bits)))


def _tg_peer_groups():
    """[(scope, label, [tunnel names])] for every paired panel."""
    return [(g["id"], urllib.parse.urlparse(g["peer_url"]).hostname or g["id"], [t["name"] for t in g["tunnels"]])
            for g in peers_overview()["peers"]]


def tg_status_text():
    lines = ["🖥 <b>%s</b> (%s)" % (_h(socket.gethostname()), _h(get_role() or "?"))]
    lines += [_tg_tunnel_line(d) for d in _tg_local_rows()] or ["no tunnels"]
    for scope, label, names in _tg_peer_groups():
        lines.append("")
        try:
            ov = _peer_request("GET", "/api/sync/overview", timeout=4, peer=_tg_peer(scope))
            lines.append("🖥 <b>%s</b> (%s)" % (_h(ov.get("host") or label), _h(ov.get("role") or "?")))
            remote = {t.get("name"): t for t in ov.get("tunnels") or []}
            for n in names:
                t = remote.get(n)
                lines.append("%s <b>%s</b> · %s" % ("🟢" if t and t.get("active") == "active" else "🔴", _h(n),
                                                   _h(t.get("active") if t else "not paired on that panel")))
        except ApiError as e:
            lines.append("🖥 <b>%s</b>: unreachable (%s)" % (_h(label), _h(e.msg[:80])))
    return "\n".join(lines)


def tg_events_text():
    evs = ((load_state() or {}).get("events") or [])[-10:]
    rows = ["%s %s %s: %s" % (time.strftime("%H:%M:%S", time.localtime(e.get("ts", 0))), e.get("level", ""),
                              e.get("inst", ""), e.get("msg", "")) for e in evs]
    return "<pre>%s</pre>" % _h("\n".join(rows)) if rows else "no recent events"


def tg_health_text():
    checks = api_health(None).get("checks") or []
    bad = [c for c in checks if c.get("level") != "ok"]
    lines = ["%d checks, %d need attention" % (len(checks), len(bad))]
    lines += ["%s %s" % ("⚠️" if c["level"] == "warn" else "❌", c["title"]) for c in bad[:15]]
    return _h("\n".join(lines))


def tg_screen(name, adm):
    """-> (html text, keyboard) for one menu screen."""
    ops = TG_RANK[adm["level"]] >= 1
    if name == "main":
        text = "🛰 <b>Shadow Split</b>\n<code>%s</code> · %s · level <b>%s</b>\n\nChoose a section:" % (
            _h(socket.gethostname()), _h(get_role() or "?"), _h(adm["level"]))
        kb = [[_b("📊 Status", "m:status"), _b("🚇 Tunnels", "m:tunnels")],
              [_b("🤖 Agent", "m:agent"), _b("📜 Events", "m:events")],
              [_b("🩺 Health", "m:health"), _b("📈 Traffic", "m:traffic")]]
        if TG_RANK[adm["level"]] >= 2:
            kb.append([_b("⚙️ Admin", "m:admin")])
        return text, kb
    if name == "traffic":
        return tg_screen_traffic()
    if name == "alerts" and TG_RANK[adm["level"]] >= 2:
        return tg_screen_alerts()
    if name == "admins" and TG_RANK[adm["level"]] >= 2:
        return tg_screen_admins(adm)
    if name == "backup" and TG_RANK[adm["level"]] >= 2:
        return tg_screen_backup()
    if name == "status":
        return "📊 <b>Status</b>\n\n%s" % tg_status_text(), _tg_nav("m:status")
    if name == "tunnels":
        local = _tg_local_rows()
        text = "🚇 <b>Tunnels</b>\n\n" + "\n".join(_tg_tunnel_line(d) for d in local)
        kb = []
        if ops:
            text += "\n\n▶ start · ⏹ stop · 🔄 restart"
            kb.append([_b("🖥 this panel", "m:tunnels")])
            kb += [[_b("▶ %s" % d["name"], "a:L:%s:start" % d["name"]), _b("⏹", "a:L:%s:stop" % d["name"]),
                    _b("🔄", "a:L:%s:restart" % d["name"])] + ([_b("⚡", "a:L:%s:speed" % d["name"])] if d.get("role") == "client" else [])
                   for d in local]
            for scope, label, names in _tg_peer_groups():
                kb.append([_b("🖥 %s" % label, "m:tunnels")])
                kb += [[_b("▶ %s" % n, "a:%s:%s:start" % (scope, n)), _b("⏹", "a:%s:%s:stop" % (scope, n)),
                        _b("🔄", "a:%s:%s:restart" % (scope, n))] for n in names]
        return text, kb + _tg_nav("m:tunnels")
    if name == "agent":
        st, lines, kb = agent_state_all(), [], []
        for inst in instances():
            s, mem = agent_settings(inst.name), st.get(inst.name, {})
            lines.append("%s <b>%s</b> · %s\n<i>%s</i>" % ("🟢" if s["enabled"] else "⚪", _h(inst.name), _h(mem.get("condition") or "-"),
                                                           _h((mem.get("explanation") or "")[:160])))
            if ops:
                kb.append([_b("🟢 %s on" % inst.name, "a:L:%s:on" % inst.name), _b("⚪ off", "a:L:%s:off" % inst.name),
                           _b("♻️ reset", "a:L:%s:reset" % inst.name)])
        return "🤖 <b>Smart agent</b>\n\n%s" % ("\n\n".join(lines) or "no tunnels"), kb + _tg_nav("m:agent")
    if name == "events":
        return "📜 <b>Last events</b>\n%s" % tg_events_text(), _tg_nav("m:events")
    if name == "health":
        return "🩺 <b>Health</b>\n\n%s" % tg_health_text(), _tg_nav("m:health")
    if name == "admin" and TG_RANK[adm["level"]] >= 2:
        return ("⚙️ <b>Admin</b>\nDangerous actions ask for a confirmation first.",
                [[_b("🔁 Restart all tunnels", "g:L:core")], [_b("♻️ Restart panel", "g:L:panel")],
                 [_b("🔑 New panel password", "g:L:pass")],
                 [_b("🔔 Notifications", "m:alerts"), _b("👥 Admins", "m:admins")],
                [_b("💾 Backup", "m:backup")]] + _tg_nav())
    return "⛔ <b>Not allowed</b>\nThis needs the full level (yours is %s)." % _h(adm["level"]), _tg_nav()


def tg_admin_save(admins):
    def go(t):
        t["admins"] = [{"id": a["id"], "level": a["level"], "name": a.get("name", "")} for a in admins]
    tg_update_config(go)


def tg_admin_remove(cid):
    admins = tg_config()["admins"]
    target = next((a for a in admins if a["id"] == cid), None)
    if not target:
        raise ApiError(404, "no such admin")
    if target["level"] == "full" and not [a for a in admins if a["id"] != cid and a["level"] == "full"]:
        raise ApiError(400, "that is the last full admin; add another one first")
    tg_admin_save([a for a in admins if a["id"] != cid])


def tg_admin_cycle(cid):
    admins = tg_config()["admins"]
    target = next((a for a in admins if a["id"] == cid), None)
    if not target:
        raise ApiError(404, "no such admin")
    new = TG_LEVELS[(TG_LEVELS.index(target["level"]) + 1) % len(TG_LEVELS)]
    if target["level"] == "full" and not [a for a in admins if a["id"] != cid and a["level"] == "full"]:
        raise ApiError(400, "that is the last full admin; add another one first")
    target["level"] = new
    tg_admin_save(admins)
    return new


def tg_invite_create(level, by):
    now = time.time()
    with TG_LOCK:
        for k in [k for k, v in _TG_INVITES.items() if v["exp"] < now]:
            del _TG_INVITES[k]
        code = secrets.token_urlsafe(6)
        _TG_INVITES[code] = {"level": level, "by": by, "exp": now + TG_INVITE_SEC}
    return code


def tg_join(code, user, chat):
    """A person sent /join <code> to the bot: make them an admin at the invited level.  -> admin | None"""
    now = time.time()
    cid = chat.get("id")
    if chat.get("type") != "private" or cid != user.get("id") or not isinstance(cid, int) or cid <= 0:
        return None
    with TG_LOCK:
        fails = [t for t in _TG_JOIN_FAILS.get(cid, []) if now - t < 600]
        _TG_JOIN_FAILS[cid] = fails
        if len(fails) >= 5:
            return None                                  # too many wrong codes: locked for 10 minutes
        inv = _TG_INVITES.pop(str(code), None)
        if not inv or inv["exp"] < now:
            fails.append(now)
            return None
    name = str(user.get("username") or user.get("first_name") or "")[:40]
    admins = tg_config()["admins"]
    existing = next((a for a in admins if a["id"] == cid), None)
    if existing:
        existing["level"] = inv["level"]
    else:
        admins.append({"id": cid, "level": inv["level"], "name": name})
    tg_admin_save(admins)
    return {"id": cid, "level": inv["level"], "name": name, "by": inv["by"]}


def tg_screen_admins(adm):
    admins = tg_config()["admins"]
    lines = ["👥 <b>Admins</b>", ""]
    kb = []
    for a in admins:
        lines.append("%s <code>%s</code> %s · <b>%s</b>" % ("👑" if a["level"] == "full" else "👤", a["id"], _h(a["name"]), a["level"]))
        kb.append([_b("🔁 %s · %s" % (a["name"] or a["id"], a["level"]), "ad:lv:%s" % a["id"]), _b("🗑", "a:L:%s:rmadmin" % a["id"])])
    lines += ["", "Tap a name to cycle its level (view → operate → full). To add someone, make an invite and ask them to send the code to this bot."]
    kb.append([_b("➕ Invite view", "ad:inv:view"), _b("➕ operate", "ad:inv:operate"), _b("➕ full", "ad:inv:full")])
    return "\n".join(lines), kb + _tg_nav("m:admins", "m:admin")


TG_KIND_LABEL = {"down": "Tunnel down / up", "errors": "Errors, peer not answering", "agent": "Restart loops, agent rollbacks",
                 "update": "Update results", "peer": "Peer panel unreachable"}


def tg_screen_alerts():
    a = tg_config()["alerts"]
    mark = lambda on: "✅" if on else "⛔"
    lines = ["🔔 <b>Notifications</b>", "", "%s all notifications" % mark(a["on"])]
    kb = [[_b("%s All notifications" % mark(a["on"]), "t:on")]]
    for k in TG_ALERT_KINDS:
        lines.append("%s %s" % (mark(a[k]), TG_KIND_LABEL[k]))
        kb.append([_b("%s %s" % (mark(a[k]), TG_KIND_LABEL[k]), "t:" + k)])
    lines += ["", "📈 Traffic report: <b>%s</b>" % a["traffic"]]
    kb.append([_b(("● " if a["traffic"] == m else "") + m.capitalize(), "tr:" + m) for m in TG_TRAFFIC])
    return "\n".join(lines), kb + _tg_nav("m:alerts", "m:admin")


def tg_screen_backup():
    c = tg_config()
    st = tg_backup_state()
    last = ("%s ago" % fmt_dur(time.time() - st["last"])) if st.get("last") else "never"
    text = ("💾 <b>Backup</b>\n\nDaily backup: <b>%s</b>\nLast sent: %s\n\n"
            "The configuration is sent here as a file to every <i>full</i> admin and is not kept on the server. "
            "It contains keys - keep it private.") % ("on" if c["backup"] else "off", _h(last))
    return text, [[_b("📤 Send the backup file now", "bk:now")], [_b(("⛔ Turn off" if c["backup"] else "✅ Turn on") + " daily backup", "bk:tog")]] + _tg_nav("m:backup", "m:admin")


def tg_screen_traffic():
    cur = _tg_traffic_now()
    st = _tg_traffic_state()
    lines = ["📈 <b>Traffic</b>", "", "<i>since the monitor started counting</i>"]
    lines += tg_traffic_lines({n: dict(v) for n, v in cur.items()})
    if st.get("last") and st.get("base"):
        lines += ["", "<i>since the last report (%s ago)</i>" % fmt_dur(time.time() - st["last"])]
        lines += tg_traffic_lines(tg_traffic_delta(cur, st["base"]))
    return "\n".join(lines), _tg_nav("m:traffic")


def tg_show(chat, msg, text, kb=None):
    """Edit the message a button was pressed on, so the chat stays one tidy panel;
    send a new message for typed commands or when editing is not possible."""
    if msg and msg.get("message_id"):
        try:
            tg_call("editMessageText", {"chat_id": chat, "message_id": msg["message_id"], "text": str(text)[:4000],
                                        "parse_mode": "HTML", "disable_web_page_preview": True,
                                        "reply_markup": {"inline_keyboard": kb or []}})
            return
        except RuntimeError as e:
            if "not modified" in str(e):
                return
    tg_send(chat, text, kb, html=True)


# -- update handling -----------------------------------------------------------
def tg_admin_for(user_id, chat):
    """The admin record for a PRIVATE chat with a configured admin, else None."""
    if chat.get("type") != "private" or chat.get("id") != user_id:
        return None
    for a in tg_config()["admins"]:
        if a["id"] == user_id:
            return a
    return None


def tg_pending_add(chat, action, scope, name):
    now = time.time()
    with TG_LOCK:
        for k in [k for k, v in _TG_PENDING.items() if v["exp"] < now]:
            del _TG_PENDING[k]
        pid = secrets.token_hex(4)
        _TG_PENDING[pid] = {"chat": chat, "action": action, "scope": scope, "name": name, "exp": now + TG_CONFIRM_SEC}
    return pid


def tg_describe(action, scope, name):
    where = "" if scope == "L" else " on %s" % tg_scope_label(scope)
    what = {"tunnel_start": "start tunnel %s", "tunnel_stop": "STOP tunnel %s", "tunnel_restart": "restart tunnel %s",
            "agent_on": "turn the agent on for %s", "agent_off": "turn the agent off for %s",
            "agent_reset": "reset the agent of %s to its baseline"}.get(action)
    if what:
        return what % name + where
    if action == "admin_remove":
        return "remove admin %s" % name
    return {"core_restart": "restart EVERY tunnel", "panel_restart": "restart the panel",
            "resetpass": "reset the panel password"}[action] + where


def _tg_back(action):
    return "m:tunnels" if action.startswith("tunnel_") else "m:agent" if action.startswith("agent_") \
        else "m:admins" if action == "admin_remove" else "m:admin"


def tg_run_action(adm, action, scope, name, confirmed):
    """-> (plain text, confirm keyboard | None).  Checks the level, asks for a confirm when needed, audits."""
    need, confirm = TG_ACTIONS[action]
    if TG_RANK[adm["level"]] < TG_RANK[need]:
        tg_audit(adm["id"], adm["name"], adm["level"], action, name, "denied: needs %s" % need)
        return "Not allowed: this needs the %s level (yours is %s)." % (need, adm["level"]), None
    if confirm and not confirmed:
        pid = tg_pending_add(adm["id"], action, scope, name)
        return "Really %s?" % tg_describe(action, scope, name), [[_b("✅ Yes", "y:" + pid), _b("Cancel", "n:" + pid)]]
    try:
        text = tg_execute(action, scope, name)
        tg_audit(adm["id"], adm["name"], adm["level"], action, "%s@%s" % (name, scope) if name else scope, "ok")
        return text, None
    except ApiError as e:
        tg_audit(adm["id"], adm["name"], adm["level"], action, name, "failed: %s" % e.msg)
        return "Failed: %s" % e.msg, None


def _tg_action_view(action, text, kb):
    """(html, keyboard) for the result of an action: the confirm prompt, or the outcome with Back/Menu."""
    if kb:
        return "❓ <b>Confirm</b>\n%s" % _h(text), kb
    lines = text.split("\n", 1)
    body = "<b>%s</b>" % _h(lines[0]) if len(lines) == 1 else "<b>%s</b>\n<code>%s</code>" % (_h(lines[0]), _h(lines[1])) \
        if action == "resetpass" else _h(text)
    ok = not text.startswith(("Failed", "Not allowed"))
    return "%s %s" % ("✅" if ok else "⚠️", body), _tg_nav(back=_tg_back(action))


def tg_handle_callback(cb):
    frm, msg = cb.get("from") or {}, cb.get("message") or {}
    adm = tg_admin_for(frm.get("id"), msg.get("chat") or {})
    if not adm:
        return                                   # not an admin: no reply at all
    chat = adm["id"]

    def _ack():
        try:
            tg_call("answerCallbackQuery", {"callback_query_id": cb.get("id")})
        except RuntimeError:
            pass
    threading.Thread(target=_ack, daemon=True).start()      # stops the button spinner; must not delay the real answer
    parts = str(cb.get("data") or "").split(":")
    if parts[0] in ("t", "tr", "ad", "bk") and TG_RANK[adm["level"]] < 2:
        tg_audit(adm["id"], adm["name"], adm["level"], "setting", ":".join(parts), "denied: needs full")
        tg_show(chat, msg, "⛔ <b>Not allowed</b>\nThis needs the full level.", _tg_nav())
    elif parts[0] == "t" and len(parts) == 2 and parts[1] in ("on",) + TG_ALERT_KINDS:
        cur = tg_config()["alerts"][parts[1]]
        tg_set_alerts({parts[1]: not cur})
        tg_audit(adm["id"], adm["name"], adm["level"], "notifications", parts[1], "off" if cur else "on")
        tg_show(chat, msg, *tg_screen_alerts())
    elif parts[0] == "bk" and len(parts) == 2 and parts[1] in ("now", "tog"):
        if parts[1] == "tog":
            cur = tg_config()["backup"]
            tg_update_config(lambda t: t.__setitem__("backup", not cur))
            tg_audit(adm["id"], adm["name"], adm["level"], "backup schedule", "daily", "off" if cur else "on")
            tg_show(chat, msg, *tg_screen_backup())
        else:
            try:
                n = tg_backup_send()
                tg_audit(adm["id"], adm["name"], adm["level"], "backup", "now", "sent to %d" % n)
                tg_show(chat, msg, "✅ Backup sent to %d admin(s)." % n if n else "⚠️ No admin with the full level.", _tg_nav(back="m:backup"))
            except RuntimeError as e:
                tg_show(chat, msg, "⚠️ Backup failed: %s" % _h(str(e)[:300]), _tg_nav(back="m:backup"))
    elif parts[0] == "tr" and len(parts) == 2 and parts[1] in TG_TRAFFIC:
        tg_set_alerts({"traffic": parts[1]})
        tg_audit(adm["id"], adm["name"], adm["level"], "traffic report", parts[1], "ok")
        tg_show(chat, msg, *tg_screen_alerts())
    elif parts[0] == "ad" and len(parts) == 3:
        try:
            if parts[1] == "lv":
                new = tg_admin_cycle(int(parts[2]))
                tg_audit(adm["id"], adm["name"], adm["level"], "admin level", parts[2], new)
                tg_show(chat, msg, *tg_screen_admins(adm))
            elif parts[1] == "inv" and parts[2] in TG_LEVELS:
                code = tg_invite_create(parts[2], adm["id"])
                tg_audit(adm["id"], adm["name"], adm["level"], "admin invite", parts[2], "created")
                tg_show(chat, msg, "➕ <b>Invite (%s)</b>\nAsk the person to send this to the bot, within 10 minutes (works once):\n\n<code>/join %s</code>" % (
                    _h(parts[2]), _h(code)), _tg_nav(back="m:admins"))
        except ApiError as e:
            tg_show(chat, msg, "⚠️ %s" % _h(e.msg), _tg_nav(back="m:admins"))
    elif parts[0] == "m" and len(parts) == 2:
        text, kb = tg_screen(parts[1], adm)
        tg_show(chat, msg, text, kb)
    elif parts[0] in ("y", "n") and len(parts) == 2:
        with TG_LOCK:
            pend = _TG_PENDING.pop(parts[1], None)
        if parts[0] == "n" or not pend:
            tg_show(chat, msg, "Cancelled." if pend else "⌛ That confirmation expired.", _tg_nav())
            return
        if pend["chat"] != chat or pend["exp"] < time.time():
            tg_show(chat, msg, "⌛ That confirmation expired.", _tg_nav())
            return
        text, kb = tg_run_action(adm, pend["action"], pend["scope"], pend["name"], True)
        tg_show(chat, msg, *_tg_action_view(pend["action"], text, kb))
    elif parts[0] == "a" and len(parts) == 4 and parts[3] in TG_SHORT:
        text, kb = tg_run_action(adm, TG_SHORT[parts[3]], parts[1], parts[2], False)
        tg_show(chat, msg, *_tg_action_view(TG_SHORT[parts[3]], text, kb))
    elif parts[0] == "g" and len(parts) == 3 and parts[2] in TG_SHORT:
        text, kb = tg_run_action(adm, TG_SHORT[parts[2]], parts[1], "", False)
        tg_show(chat, msg, *_tg_action_view(TG_SHORT[parts[2]], text, kb))


def tg_handle_message(m):
    frm = m.get("from") or {}
    words = str(m.get("text") or "").strip().split()
    if len(words) == 2 and words[0].split("@")[0].lower() == "/join":
        new = tg_join(words[1], frm, m.get("chat") or {})
        if new:
            tg_audit(new["id"], new["name"], new["level"], "admin joined", "invite by %s" % new["by"], "ok")
            tg_send(new["id"], "✅ You are now an admin (<b>%s</b>). Send /menu to begin." % _h(new["level"]), html=True)
            for a in tg_config()["admins"]:
                if a["id"] != new["id"]:
                    try:
                        tg_send(a["id"], "👥 %s joined as %s." % (new["name"] or new["id"], new["level"]))
                    except RuntimeError:
                        pass
        elif time.time() - _TG_DENIED.get(("join", (m.get("chat") or {}).get("id")), 0) > 3600:
            _TG_DENIED[("join", (m.get("chat") or {}).get("id"))] = time.time()
            tg_audit((m.get("chat") or {}).get("id"), str(frm.get("username") or "")[:30], "-", "ignored", "", "wrong or expired /join code")
        return
    adm = tg_admin_for(frm.get("id"), m.get("chat") or {})
    if not adm:
        cid = (m.get("chat") or {}).get("id")
        if cid and time.time() - _TG_DENIED.get(cid, 0) > 3600:      # remembered for the owner, never answered
            _TG_DENIED[cid] = time.time()
            tg_audit(cid, str(frm.get("username") or "")[:30], "-", "ignored", "", "not an admin")
        return
    if time.time() - (m.get("date") or time.time()) > TG_STALE_MSG_SEC:
        if time.time() - _TG_DENIED.get(("old", adm["id"]), 0) > 3600:
            _TG_DENIED[("old", adm["id"])] = time.time()
            tg_audit(adm["id"], adm["name"], adm["level"], "ignored", "", "message older than %d s (sent while the bot was off, or this server's clock is ahead)" % TG_STALE_MSG_SEC)
        return                                   # sent while the bot was offline: never act on old commands
    chat = adm["id"]
    word = str(m.get("text") or "").strip().split()[:1]
    cmd = word[0].split("@")[0].lower() if word else ""
    screens = {"/start": "main", "/menu": "main", "/help": "main", "/status": "status", "/tunnels": "tunnels",
               "/agent": "agent", "/events": "events", "/health": "health", "/traffic": "traffic"}
    try:
        if cmd in screens:
            text, kb = tg_screen(screens[cmd], adm)
            tg_send(chat, text, kb, html=True)
        elif cmd in ("/restartcore", "/restartpanel", "/resetpass"):
            act = {"/restartcore": "core_restart", "/restartpanel": "panel_restart", "/resetpass": "resetpass"}[cmd]
            text, kb = tg_run_action(adm, act, "L", "", False)
            tg_send(chat, *_tg_action_view(act, text, kb), html=True)
        elif cmd.startswith("/"):
            tg_send(chat, "Unknown command. Use /menu.")
    except ApiError as e:
        tg_send(chat, "Failed: %s" % e.msg)
    except RuntimeError:
        raise                                    # the Bot API itself is failing: the poll loop backs off
    except Exception as e:
        sys.stderr.write("telegram command %s failed: %s\n" % (cmd, _tg_scrub(repr(e))))
        tg_send(chat, "Something went wrong running %s." % cmd)


def tg_handle_update(u):
    if u.get("callback_query"):
        tg_handle_callback(u["callback_query"])
    elif u.get("message"):
        tg_handle_message(u["message"])


# -- alerts ----------------------------------------------------------------------
def tg_notify(key, text, now=None, kind=None, html=False):
    """Send `text` to every admin, deduplicated per key and rate-limited overall.  -> sent?
    `kind` is the notification switch that must be on (and the master switch)."""
    now = now or time.time()
    if not tg_alerts_enabled(kind):
        return False
    with TG_LOCK:
        if now - _TG_SENT.get(key, 0) < TG_ALERT_MIN_GAP:
            return False
        _TG_RECENT[:] = [t for t in _TG_RECENT if now - t < 600]
        if len(_TG_RECENT) >= TG_ALERT_BURST:
            return False
        _TG_SENT[key] = now
        _TG_RECENT.append(now)
    cfg = tg_config()
    for a in cfg["admins"]:
        try:
            tg_send(a["id"], text, cfg=cfg, html=html or kind == "traffic")
        except RuntimeError as e:
            sys.stderr.write("telegram alert to %s failed: %s\n" % (a["id"], e))
    tg_audit(0, "bot", "-", "alert", key, "sent")
    return True


def tg_alert_check(now=None, notify=None):
    """Compare the current state with the last check and alert on changes."""
    notify = notify or tg_notify
    now = now or time.time()
    al = _TG_AL
    insts = instances()
    props = systemd_show([i.unit for i in insts]) if insts else {}
    for i in insts:                                    # tunnel down / up (down needs 2 checks in a row)
        s = al["down"].setdefault(i.name, {"n": 0, "sent": False})
        if unit_status(i, props)["active"] != "active":
            s["n"] += 1
            if s["n"] >= 2 and not s["sent"]:
                s["sent"] = notify("down:" + i.name, "🔴 Tunnel %s is down on %s" % (i.name, socket.gethostname()), now, "down")
        else:
            if s["sent"]:
                notify("up:" + i.name, "🟢 Tunnel %s is back up on %s" % (i.name, socket.gethostname()), now, "down")
            s["n"], s["sent"] = 0, False
    for name, mem in agent_state_all().items():        # restart loop / agent rollback
        cond = mem.get("condition")
        if cond == "restart_loop" and al["cond"].get(name) != "restart_loop":
            notify("loop:" + name, "🔁 Tunnel %s is in a restart loop - the agent reverted to the baseline and paused" % name, now, "agent")
        al["cond"][name] = cond
        seen = al["agent_ts"].get(name, now)          # a tunnel seen for the first time: old log entries are history
        for e in mem.get("log") or []:
            if e.get("kind") == "rollback" and e.get("ts", 0) > seen:
                notify("rb:%s:%d" % (name, e["ts"]), "↩ Agent rolled back a change on %s: %s" % (name, e.get("msg", "")[:200]), now, "agent")
        al["agent_ts"][name] = max([seen] + [e.get("ts", 0) for e in mem.get("log") or []])
    urls = {peer_id(c["peer_url"]): urllib.parse.urlparse(c["peer_url"]).hostname for c in peer_map().values()}
    for pid, host in urls.items():                     # peer panel unreachable (3 checks in a row)
        st = _PEER_STATE.get(pid) or {}
        if st and st.get("ok") is False:
            al["peer_bad"][pid] = al["peer_bad"].get(pid, 0) + 1
            if al["peer_bad"][pid] >= 3 and not al["peer_sent"].get(pid):
                al["peer_sent"][pid] = notify("peer:" + pid, "📡 The peer panel %s is unreachable from %s" % (host, socket.gethostname()), now, "peer")
        elif st:
            if al["peer_sent"].get(pid):
                notify("peerup:" + pid, "📡 The peer panel %s is reachable again" % host, now, "peer")
            al["peer_bad"][pid], al["peer_sent"][pid] = 0, False
    for name, mem in agent_state_all().items():        # the agent says the peer / path is not answering at all
        if mem.get("condition") == "peer_unresponsive" and al["cond"].get(name + ":pu") != "peer_unresponsive":
            notify("pu:" + name, "⚠️ Tunnel %s: the other end is not answering. %s" % (name, (mem.get("explanation") or "")[:200]), now, "errors")
        al["cond"][name + ":pu"] = mem.get("condition")
    evs = (load_state() or {}).get("events") or []        # error-level events from the monitor
    last_ev = al.get("ev_ts")
    if last_ev is None:
        last_ev = now                                    # first look: older events are history
    new = [e for e in evs if e.get("level") == "error" and e.get("ts", 0) > last_ev]
    al["ev_ts"] = max([last_ev] + [e.get("ts", 0) for e in evs])
    for e in new[:3]:
        key = re.sub(r"\d+", "#", "%s %s" % (e.get("inst", ""), e.get("msg", "")))[:80]
        notify("err:" + key, "❗ %s: %s" % (e.get("inst") or "panel", str(e.get("msg", ""))[:300]), now, "errors")
    if len(new) > 3:
        notify("err:more", "❗ %d more error events - open Events in the panel" % (len(new) - 3), now, "errors")
    running = _update_state().get("ActiveState") in ("active", "activating")    # update finished while the panel stayed up
    if al["upd"] and not running:
        res = _update_state()
        ok = res.get("ActiveState") != "failed"
        notify("update:%d" % now, "%s Update %s on %s" % ("✅" if ok else "❌", "finished" if ok else "FAILED", socket.gethostname()), now, "update")
    al["upd"] = running


def _tg_traffic_now():
    """name -> lifetime {tx, rx} bytes, from the monitor's persisted per-tunnel counters."""
    out = {}
    for d in _tg_local_rows():
        nt = d.get("net_totals")
        if isinstance(nt, dict):
            out[d["name"]] = {"tx": int(nt.get("tx") or 0), "rx": int(nt.get("rx") or 0)}
    return out


def tg_traffic_delta(cur, base):
    """Usage since `base`; a counter that went DOWN (the monitor restarted its count) counts from zero."""
    out = {}
    for n, c in cur.items():
        b = base.get(n) or {}
        out[n] = {k: (c[k] - int(b.get(k, 0)) if c[k] >= int(b.get(k, 0)) else c[k]) for k in ("tx", "rx")}
    return out


def tg_traffic_lines(delta, lifetime=None):
    lines = ["<b>%s</b>  ↑ %s  ↓ %s" % (_h(n), _h(human(v["tx"])), _h(human(v["rx"]))) for n, v in sorted(delta.items())]
    if len(delta) > 1:
        lines.append("<b>total</b>  ↑ %s  ↓ %s" % (human(sum(v["tx"] for v in delta.values())), human(sum(v["rx"] for v in delta.values()))))
    return lines or ["no traffic numbers yet (is the monitor running?)"]


def _tg_traffic_state():
    try:
        d = json.loads(read_text(TG_TRAFFIC_FILE) or "{}")
    except ValueError:
        d = {}
    return d if d.get("last") else dict(_TG_TRAFFIC_MEM)


def _tg_traffic_save(last, base):
    _TG_TRAFFIC_MEM.update(last=last, base=base)
    try:
        atomic_write(TG_TRAFFIC_FILE, json.dumps({"last": last, "base": base}), 0o600)
    except OSError as e:
        sys.stderr.write("telegram traffic state not saved: %s\n" % e)


def tg_traffic_check(now=None, notify=None):
    """Send the per-tunnel usage since the last report when the schedule (daily / weekly) is due.  -> sent?"""
    notify = notify or tg_notify
    now = now or time.time()
    cfg = tg_config()
    mode = cfg["alerts"]["traffic"]
    if mode == "off" or not cfg["alerts"]["on"]:
        return False
    cur = _tg_traffic_now()
    if not cur:
        return False
    st = _tg_traffic_state()
    if not st.get("last"):
        _tg_traffic_save(now, cur)                        # the schedule starts now
        return False
    if now - st["last"] < TG_TRAFFIC[mode]:
        return False
    span = fmt_dur(now - st["last"])
    text = "📈 <b>Traffic</b> · %s · last %s\n%s" % (_h(socket.gethostname()), span, "\n".join(tg_traffic_lines(tg_traffic_delta(cur, st.get("base") or {}))))
    if notify("traffic:%d" % now, text, now, "traffic"):
        _tg_traffic_save(now, cur)
        return True
    return False


def tg_state_load():
    try:
        return json.loads(read_text(TG_STATE_FILE) or "{}")
    except ValueError:
        return {}


def tg_state_save(st):
    try:
        atomic_write(TG_STATE_FILE, json.dumps(st), 0o600)
    except OSError as e:                        # losing the saved offset only means re-reading a few updates
        sys.stderr.write("telegram state not saved: %s\n" % e)


def tg_announce_version(st):
    """After an update the panel restarts: tell the admins which version is running now."""
    if st.get("version") and st["version"] != PANEL_VERSION:
        tg_notify("version", "✅ %s now runs panel %s (was %s)" % (socket.gethostname(), PANEL_VERSION, st["version"]), kind="update")
    st["version"] = PANEL_VERSION


def _tg_handle_safe(u):
    try:
        tg_handle_update(u)
    except Exception as e:
        sys.stderr.write("telegram update failed: %s\n" % _tg_scrub(repr(e)))


def telegram_poll_loop():
    st = tg_state_load()
    backoff, announced = 1, False
    while not _TG_STOP.is_set():
        try:
            cfg = tg_config()
            if not (cfg["enabled"] and cfg["admins"] and tg_token()):
                _TG_STOP.wait(10)
                continue
            if not tg_is_leader():
                _TG_POLL.update(ok=None, error="another panel process on this server is already listening", at=time.time())
                _TG_STOP.wait(10)
                continue
            if not announced:
                announced = True
                tg_announce_version(st)
                tg_state_save(st)
                try:                                  # the "/" command list in Telegram's input box
                    tg_call("setMyCommands", {"commands": [{"command": c, "description": d} for c, d in TG_COMMANDS]}, cfg=cfg)
                except RuntimeError:
                    pass
            ups = tg_call("getUpdates", {"offset": st.get("offset", 0), "timeout": 25,
                                         "allowed_updates": ["message", "callback_query"]}, timeout=35, cfg=cfg)
            _TG_STATUS.update(ok=True, error="", at=time.time())
            _TG_POLL.update(ok=True, error="", at=time.time())
            for u in ups or []:
                st["offset"] = u["update_id"] + 1
                if u["update_id"] in _TG_SEEN:
                    continue
                _TG_SEEN.append(u["update_id"])
                threading.Thread(target=_tg_handle_safe, args=(u,), daemon=True).start()   # a slow one must not hold up the rest
            if ups:
                tg_state_save(st)
            backoff = 1
        except Exception as e:
            _TG_STATUS.update(ok=False, error=_tg_scrub(e), at=time.time())
            _TG_POLL.update(ok=False, error=_tg_scrub(e), at=time.time())
            _TG_STOP.wait(min(60, backoff))
            backoff *= 2


def telegram_alert_loop():
    while not _TG_STOP.is_set():
        _TG_STOP.wait(30)
        try:
            cfg = tg_config()
            if cfg["enabled"] and cfg["admins"] and tg_token() and tg_is_leader():
                tg_alert_check()
                tg_traffic_check()
                tg_backup_check()
        except Exception as e:
            sys.stderr.write("telegram alerts failed: %s\n" % _tg_scrub(repr(e)))


# -- settings API --------------------------------------------------------------------
def api_telegram_get(req):
    c = tg_config()
    return {"enabled": c["enabled"], "admins": c["admins"], "proxy": c["proxy"], "proxy_on": c["proxy_on"],
            "alerts": c["alerts"], "backup": {"on": c["backup"], "last": tg_backup_state().get("last"), "size": tg_backup_state().get("size")},
            "proxy_suggest": tg_proxy_suggestion(), "has_token": bool(tg_token()),
            "levels": list(TG_LEVELS), "status": dict(_TG_STATUS),
            "listening": {"expected": bool(c["enabled"] and c["admins"] and tg_token()), "now": time.time(), **_TG_POLL}}


def api_telegram_set(req):
    d = req.json if isinstance(req.json, dict) else {}
    p = load_panel()
    t = dict(p.get("telegram") or {})
    if "token" in d:
        tok = str(d["token"] or "").strip()
        if tok and not TG_TOKEN_RE.match(tok):
            raise ApiError(400, "that does not look like a bot token (123456:ABC...)")
        if tok:
            atomic_write(TG_TOKEN_FILE, tok + "\n", 0o600)
        elif os.path.exists(TG_TOKEN_FILE):
            os.remove(TG_TOKEN_FILE)
    if "proxy" in d:
        t["proxy"] = _check_proxy(d["proxy"])
        if "proxy_on" not in d and "proxy_on" not in t:
            t["proxy_on"] = bool(t["proxy"])
    if "proxy_on" in d:
        t["proxy_on"] = bool(d["proxy_on"])
    if "admins" in d:
        out, seen = [], set()
        if not isinstance(d["admins"], list) or len(d["admins"]) > 20:
            raise ApiError(400, "admins must be a list of at most 20 entries")
        for a in d["admins"]:
            try:
                cid = int(a.get("id"))
            except (TypeError, ValueError, AttributeError):
                raise ApiError(400, "every admin needs a numeric chat ID")
            if cid <= 0 or cid in seen:
                raise ApiError(400, "admin chat IDs must be positive and unique")
            if a.get("level") not in TG_LEVELS:
                raise ApiError(400, "level must be one of: %s" % ", ".join(TG_LEVELS))
            seen.add(cid)
            out.append({"id": cid, "level": a["level"], "name": str(a.get("name") or "")[:40]})
        t["admins"] = out
    if "enabled" in d:
        t["enabled"] = bool(d["enabled"])
    if "backup" in d:
        t["backup"] = bool(d["backup"])
    if "alerts" in d:
        tg_set_alerts(d["alerts"])
        t["alerts"] = (load_panel().get("telegram") or {}).get("alerts")
    p["telegram"] = t
    save_panel(p)
    return api_telegram_get(req)


def api_telegram_test(req):
    cfg = tg_config()
    try:
        bot = tg_call("getMe", cfg=cfg)
    except RuntimeError as e:
        _TG_STATUS.update(ok=False, error=str(e), at=time.time())
        return {"ok": False, "error": str(e)}
    _TG_STATUS.update(ok=True, error="", at=time.time(), bot=str((bot or {}).get("username") or ""))
    sent, errs = 0, []
    for a in cfg["admins"]:
        try:
            tg_send(a["id"], "Test message from the Shadow Split panel on %s" % socket.gethostname(), cfg=cfg)
            sent += 1
        except RuntimeError as e:
            errs.append("%s: %s" % (a["id"], e))
    return {"ok": not errs and sent > 0, "bot": _TG_STATUS["bot"], "sent": sent, "errors": errs, "route": _TG_STATUS["route"],
            "enabled": cfg["enabled"], "listening": bool(cfg["enabled"] and cfg["admins"])}


def api_telegram_backup(req):
    """Send a backup right now to the full admins (the file is never stored on this server)."""
    try:
        n = tg_backup_send()
    except RuntimeError as e:
        return {"ok": False, "error": str(e)}
    return {"ok": n > 0, "sent": n, "error": "" if n else "no admin with the full level"}


BACKUP_CONF = os.path.join(ETC, "backup.conf")
BACKUP_DIR = os.environ.get("SHADOW_BACKUP_DIR", "/root")


def _backup_conf():
    local, keep = True, 3
    for line in read_text(BACKUP_CONF).splitlines():
        k, _, v = line.partition("=")
        if k == "local" and v.strip() == "0":
            local = False
        elif k == "keep" and v.strip().isdigit() and 1 <= int(v) <= 50:
            keep = int(v)
    return local, keep


def _backup_files():
    out = []
    for f in glob.glob(os.path.join(BACKUP_DIR, "shadow-split-backup-*.tar.gz")):
        try:
            st = os.stat(f)
        except OSError:
            continue
        out.append({"name": os.path.basename(f), "size": st.st_size, "mtime": int(st.st_mtime)})
    return sorted(out, key=lambda x: -x["mtime"])


def api_backup_settings_get(req):
    local, keep = _backup_conf()
    files = _backup_files()
    return {"local": local, "keep": keep, "dir": BACKUP_DIR, "files": files, "total": sum(f["size"] for f in files)}


def api_backup_settings_set(req):
    d = req.json if isinstance(req.json, dict) else {}
    local, keep = _backup_conf()
    if "local" in d:
        local = bool(d["local"])
    if "keep" in d:
        k = as_int(d["keep"], 1, 50)
        if k is None:
            raise ApiError(400, "keep: 1-50")
        keep = k
    atomic_write(BACKUP_CONF, "local=%d\nkeep=%d\n" % (1 if local else 0, keep), 0o644)
    return api_backup_settings_get(req)


def api_backup_prune(req):
    """Delete old local copies by running the CLI outside the panel's sandbox (the unit cannot write /root)."""
    rc, out, err = run(["systemd-run", "--wait", "--collect", "--quiet", "--setenv=HOME=/root", CTL, "backup", "--prune"], timeout=60)
    r = api_backup_settings_get(req)
    r.update(ok=(rc == 0), output=(out or err or "").strip()[:300])
    return r


def api_backup_download(req):
    """The configuration backup for the browser (small .tar.gz as base64).  Needs the panel password:
    it contains the pre-shared keys.  Nothing is stored on the server."""
    pw = str((req.json or {}).get("password", ""))
    if not check_pw(pw, load_panel().get("pw", {})):
        raise ApiError(403, "wrong password")
    name, data = tg_backup_build()
    tg_audit(0, "panel", "-", "backup download", "%d KB" % (len(data) // 1024), "ok", src="panel")
    return {"ok": True, "name": name, "size": len(data), "b64": base64.b64encode(data).decode()}


def api_telegram_audit(req):
    return {"rows": list(reversed(tg_audit_read(100)))}


# ------------------------------------------------------ tunnel tools (session 4) --
# Diagnostics file, speed test through the tunnel's own SOCKS5, MTU "apply and verify",
# configuration export / import with a diff, and the second-side setup check.
def diag_secrets():
    """Every secret value the panel holds right now: used to scrub the diagnostics text."""
    vals = set()
    for inst in instances():
        ic = inst.cfg()
        for sk in ("pre_shared_key", "uplink_proxy_pass", "reverse_socks_pass"):
            k = ic.get(sk)
            if k:
                vals.add(str(k))
    vals.add(read_text(PSK_FILE).strip())
    vals.add(_update_token())
    p = load_panel()
    upx = p.get("update_proxy") or {}
    if isinstance(upx, dict) and upx.get("pass"):
        vals.add(str(upx["pass"]))
    rec = p.get("pw") or {}
    for k in ("hash", "salt"):
        if rec.get(k):
            vals.add(str(rec[k]))
    for c in (p.get("peers") or {}).values():
        if isinstance(c, dict) and c.get("sync_token"):
            vals.add(str(c["sync_token"]))
    if p.get("sync_token"):
        vals.add(str(p["sync_token"]))
    for c in (p.get("invites") or {}).values():
        if isinstance(c, dict) and c.get("tok"):
            vals.add(str(c["tok"]))
    vals.add(tg_token())
    with SESS_LOCK:
        for v in SESSIONS.values():
            if isinstance(v, dict) and v.get("csrf"):
                vals.add(str(v["csrf"]))
    return {v for v in vals if v and len(v) >= 6}


_DIAG_PATTERNS = [
    (re.compile(r"shadowsplit://[A-Za-z0-9_\-=]+"), "[setup link redacted]"),
    (re.compile(r"\b\d{5,16}:[A-Za-z0-9_-]{30,}\b"), "[bot token redacted]"),
    (re.compile(r"(?i)(pre_shared_key|sync_token|password|secret|token)(\s*[=:]\s*)\S+"), r"\1\2[redacted]"),
    (re.compile(r"\b[0-9a-fA-F]{48,}\b"), "[hex redacted]"),
]


def diag_scrub(text, secrets_=None):
    """Remove every known secret and anything shaped like one."""
    out = str(text)
    for v in sorted(secrets_ if secrets_ is not None else diag_secrets(), key=len, reverse=True):
        out = out.replace(v, "[redacted]")
    for rx, rep_ in _DIAG_PATTERNS:
        out = rx.sub(rep_, out)
    return out


def diag_report():
    """A plain-text report to attach to a bug report.  Keys, tokens, the password hash, sessions and
    setup links are removed (see diag_scrub)."""
    L = []
    add = L.append
    now = time.time()
    add("SHADOW SPLIT DIAGNOSTICS  %s UTC" % time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(now)))
    add("")
    add("== Versions ==")
    info = {}
    for line in read_text(BUILD_INFO).splitlines():
        k, _, v = line.partition("=")
        info[k] = v
    add("panel %s (installed %s)  core commit %s  built %s" % (PANEL_VERSION, info.get("panel_version", "?"), (info.get("commit") or "?")[:12], info.get("built", "?")))
    add("host %s  role %s  %s" % (socket.gethostname(), get_role() or "?", " ".join(os.uname()[:1] + os.uname()[2:3])))
    add("")
    add("== Health ==")
    try:
        for c in api_health(None).get("checks", []):
            add("[%s] %s%s" % (c.get("level"), c.get("title"), (" - " + c["hint"]) if c.get("hint") else ""))
    except Exception as e:
        add("health failed: %r" % (e,))
    insts = instances()
    props = systemd_show([i.unit for i in insts]) if insts else {}
    add("")
    add("== Tunnels (configuration without keys) ==")
    for i in insts:
        st = unit_status(i, props)
        add("-- %s (%s)  unit %s  active=%s restarts=%s uptime=%ss" % (i.name, i.role, i.unit, st["active"], st["restarts"], st["uptime"]))
        for k, v in sorted(redact(i.cfg()).items()):
            add("   %s = %s" % (k, v))
    add("")
    add("== Core statistics files ==")
    for i in insts:
        add("-- %s: %s" % (i.name, read_text(core_stats_path(i.name)).strip() or "(none)"))
    add("")
    add("== Monitor ==")
    st = load_state() or {}
    add("monitor %s; system %s" % ("running" if st and now - st.get("ts", 0) < SAMPLE_SEC * 4 else "NOT running", json.dumps(st.get("system", {}))[:600]))
    for n, v in (st.get("instances") or {}).items():
        add("-- %s: active=%s conns=%s rx=%s tx=%s arq=%s" % (n, v.get("active"), v.get("conns"), v.get("rx"), v.get("tx"), json.dumps(v.get("arq"))[:400]))
    add("")
    add("== Smart agent ==")
    ast = agent_state_all()
    for i in insts:
        s_, m_ = agent_settings(i.name), ast.get(i.name, {})
        add("-- %s: enabled=%s strategy=%s condition=%s | %s" % (i.name, s_["enabled"], s_["strategy"], m_.get("condition"), (m_.get("explanation") or "")[:200]))
        for e in (m_.get("log") or [])[-5:]:
            add("   %s %s %s" % (time.strftime("%H:%M:%S", time.localtime(e.get("ts", 0))), e.get("kind"), str(e.get("msg", ""))[:200]))
    add("")
    add("== Peers ==")
    try:
        for g in peers_overview()["peers"]:
            add("%s  tunnels=%s  reachable=%s route=%s error=%s" % (g["peer_url"], ",".join(t["name"] for t in g["tunnels"]),
                                                                  g["status"].get("ok"), g["status"].get("route"), g["status"].get("error")))
    except Exception as e:
        add("peers failed: %r" % (e,))
    add("")
    add("== History (7 days) ==")
    try:
        rows = history_load(now=now)
        for i in insts:
            u24 = history_uptime(rows, i.name, now - 86400, now)
            u7 = history_uptime(rows, i.name, now - 7 * 86400, now)
            add("-- %s: uptime 24h %s%% 7d %s%%" % (i.name, u24[0], u7[0]))
            for inc in history_incidents(rows, i.name, now - 7 * 86400, now)[:8]:
                add("   incident %s  %ss  %s" % (time.strftime("%m-%d %H:%M", time.localtime(inc["start"])), inc["duration"], inc["cause"]))
    except Exception as e:
        add("history failed: %r" % (e,))
    add("")
    add("== Telegram ==")
    c = tg_config()
    add("enabled=%s token_set=%s proxy_on=%s admins=%s alerts=%s backup=%s" % (c["enabled"], bool(tg_token()), c["proxy_on"], len(c["admins"]), json.dumps(c["alerts"]), c["backup"]))
    add("")
    add("== Last 200 log lines per tunnel ==")
    for i in insts:
        add("-- %s" % i.name)
        for r in read_logs(i, 200)[-200:]:
            add("%s %s %s" % (time.strftime("%H:%M:%S", time.localtime(r["ts"])), r["level"], r["msg"]))
    return diag_scrub("\n".join(L))


def api_diagnostics(req):
    return {"name": "shadow-diagnostics-%s-%s.txt" % (socket.gethostname(), time.strftime("%Y%m%d-%H%M")), "text": diag_report()}


# ---- speed test: parallel downloads through this node's tunnel SOCKS5 port ----------------
SPEED_FILE = os.path.join(ETC, "speedtests.json")
SPEED_DEFAULT_URL = "https://speed.cloudflare.com/__down?bytes=50000000"
SPEED_KEEP = 50
_SPEED_LOCK = threading.Lock()


def speed_check_url(u):
    u = str(u or "").strip() or SPEED_DEFAULT_URL
    pu = urllib.parse.urlparse(u)
    if len(u) > 400 or pu.scheme not in ("http", "https") or not pu.hostname:
        raise ApiError(400, "the speed-test URL must be http:// or https://")
    try:
        ip = ipaddress.ip_address(pu.hostname)
        if ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_unspecified or ip.is_multicast:
            raise ApiError(400, "the speed-test URL must point at a public host")
    except ValueError:
        if pu.hostname.lower() in ("localhost",) or pu.hostname.lower().endswith(".local"):
            raise ApiError(400, "the speed-test URL must point at a public host")
    return u


def _speed_stream(socks_port, url, seconds, max_bytes, out, idx):
    try:
        pu = urllib.parse.urlparse(url)
        https = pu.scheme == "https"
        host, port = pu.hostname, pu.port or (443 if https else 80)
        path = (pu.path or "/") + (("?" + pu.query) if pu.query else "")
        sock = _socks5_connect("127.0.0.1", socks_port, host, port, 10)
        if https:
            sock = ssl.create_default_context().wrap_socket(sock, server_hostname=host)
        sock.settimeout(10)
        t_req = time.time()
        sock.sendall(("GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n" % (path, host)).encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = sock.recv(16384)
            if not chunk:
                raise OSError("closed before the response headers")
            buf += chunk
            if len(buf) > 65536:
                raise OSError("response headers too large")
        ttfb = (time.time() - t_req) * 1000
        head, _, body = buf.partition(b"\r\n\r\n")
        code = int(head.split(b"\r\n")[0].split()[1])
        if code not in (200, 206):
            raise OSError("HTTP %d" % code)
        got, t0 = len(body), time.time()
        while time.time() - t0 < seconds and got < max_bytes:
            chunk = sock.recv(65536)
            if not chunk:
                break
            got += len(chunk)
        sock.close()
        out[idx] = {"ok": True, "bytes": got, "secs": max(0.001, time.time() - t0), "ttfb": ttfb}
    except Exception as e:
        out[idx] = {"ok": False, "error": _tg_scrub(str(e))[:120]}


def speed_history(name=None):
    try:
        rows = json.loads(read_text(SPEED_FILE) or "[]")
    except ValueError:
        rows = []
    rows = [r for r in rows if isinstance(r, dict)]
    return [r for r in rows if not name or r.get("name") == name][-SPEED_KEEP:]


def _speed_save(res):
    try:
        rows = json.loads(read_text(SPEED_FILE) or "[]")
    except ValueError:
        rows = []
    rows = [r for r in rows if isinstance(r, dict)]
    rows.append(res)
    per = defaultdict(list)
    for r in rows:
        per[r.get("name")].append(r)
    keep = []
    for n, lst in per.items():
        keep += lst[-SPEED_KEEP:]
    keep.sort(key=lambda r: r.get("ts", 0))
    atomic_write(SPEED_FILE, json.dumps(keep), 0o600)


def speedtest_run(inst, url=None, streams=4, seconds=8, save=True, max_bytes=200 * 1024 * 1024):
    """Download through THIS node's tunnel (its local SOCKS5 port).  Never automatic."""
    if inst.role != "client":
        raise ApiError(400, "a speed test runs on the client side (it uses the local SOCKS5 port)")
    cfg = inst.cfg()
    port = int(cfg.get("socks5_port") or 0)
    if not port or not port_listening(port, True):
        raise ApiError(409, "the tunnel's SOCKS5 port %s is not listening - is the tunnel running?" % (port or "?"))
    url = speed_check_url(url)
    streams = max(1, min(8, int(streams)))
    seconds = max(3, min(30, int(seconds)))
    if not _SPEED_LOCK.acquire(False):
        raise ApiError(409, "another speed test is running")
    try:
        out = [None] * streams
        ths = [threading.Thread(target=_speed_stream, args=(port, url, seconds, max_bytes, out, i), daemon=True) for i in range(streams)]
        t0 = time.time()
        for t_ in ths:
            t_.start()
        for t_ in ths:
            t_.join(seconds + 25)
        ok = [o for o in out if o and o.get("ok")]
        total = sum(o["bytes"] for o in ok)
        wall = max([o["secs"] for o in ok] or [max(0.001, time.time() - t0)])
        ttfbs = sorted(o["ttfb"] for o in ok)
        res = {"ts": round(time.time(), 1), "name": inst.name, "host": urllib.parse.urlparse(url).hostname, "streams": streams,
               "ok_streams": len(ok), "ttfb_ms": round(ttfbs[len(ttfbs) // 2], 1) if ttfbs else None, "bytes": total,
               "secs": round(wall, 2), "mbps": round(total * 8 / 1e6 / wall, 2) if ok else 0.0,
               "success": len(ok) == streams and total > 0,
               "error": "" if ok else str((out[0] or {}).get("error") or "no data received")}
        if save:
            try:
                _speed_save(res)
            except OSError as e:
                sys.stderr.write("speed test history not saved: %s\n" % e)
        return res
    finally:
        _SPEED_LOCK.release()


def api_speedtest_run(req):
    d = req.json if isinstance(req.json, dict) else {}
    inst = _inst_or_404(str(d.get("name", "main")))
    return speedtest_run(inst, d.get("url"), as_int(d.get("streams", 4), 1, 8) or 4, as_int(d.get("seconds", 8), 3, 30) or 8)


def api_speedtest_clear(req):
    name = str((req.json or {}).get("name") or "")
    try:
        rows = json.loads(read_text(SPEED_FILE) or "[]")
    except ValueError:
        rows = []
    keep = [r for r in rows if isinstance(r, dict) and r.get("name") != name]
    atomic_write(SPEED_FILE, json.dumps(keep), 0o600)
    return {"ok": True, "removed": len(rows) - len(keep)}


def api_speedtest_get(req):
    name = str((req.query.get("name") or [""])[0])
    return {"results": speed_history(name or None), "default_url": SPEED_DEFAULT_URL}


# ---- MTU: apply the recommended value, measure before / after, revert if it got worse ---------
_JOBS = {}
_JOBS_LOCK = threading.Lock()
MTU_WORSE = 0.90          # after < 90% of before = worse


def _job_set(jid, **kw):
    with _JOBS_LOCK:
        _JOBS.setdefault(jid, {}).update(kw)


def _wait_tunnel_up(inst, timeout=45):
    end = time.time() + timeout
    port = int(inst.cfg().get("socks5_port") or 0)
    while time.time() < end:
        st = unit_status(inst, systemd_show([inst.unit]))
        if st["active"] == "active" and (not port or port_listening(port, True)):
            time.sleep(4)                        # let the handshake finish
            return True
        time.sleep(2)
    return False


def mtu_verify_job(jid, inst, new_mtu, url):
    old = int(inst.cfg().get("mtu") or 1380)
    try:
        _job_set(jid, step="before", old=old, new=new_mtu)
        before = speedtest_run(inst, url)
        _job_set(jid, before=before, step="apply")
        apply_edit(inst, {"mtu": new_mtu}, "MTU %d (verified apply)" % new_mtu)
        _maybe_push_peer(inst)
        if not _wait_tunnel_up(inst):
            raise ApiError(500, "the tunnel did not come back up with MTU %d" % new_mtu)
        _job_set(jid, step="after")
        after = speedtest_run(inst, url)
        worse = (not after["success"]) or (before["success"] and after["mbps"] < before["mbps"] * MTU_WORSE)
        if worse:
            _job_set(jid, step="revert", after=after)
            apply_edit(inst, {"mtu": old}, "MTU reverted to %d (was slower)" % old)
            _maybe_push_peer(inst)
            _wait_tunnel_up(inst)
            _job_set(jid, step="done", decision="reverted", mtu=old)
        else:
            _job_set(jid, step="done", decision="kept", after=after, mtu=new_mtu)
    except ApiError as e:
        try:                                     # never leave a half-applied value behind
            if int(inst.cfg().get("mtu") or 0) != old:
                apply_edit(inst, {"mtu": old}, "MTU reverted after an error")
                _maybe_push_peer(inst)
        except Exception:
            pass
        _job_set(jid, step="error", error=e.msg, decision="reverted", mtu=old)
    except Exception as e:
        _job_set(jid, step="error", error=str(e)[:200], decision="unknown")


def api_mtu_apply(req):
    d = req.json if isinstance(req.json, dict) else {}
    inst = _inst_or_404(str(d.get("name", "main")))
    new_mtu = as_int(d.get("mtu"), 512, 1400)
    if not new_mtu:
        raise ApiError(400, "mtu must be between 512 and 1400")
    if inst.role != "client":
        raise ApiError(400, "verifying an MTU needs the client side (speed test); edit the tunnel to change it here")
    url = speed_check_url(d.get("url"))
    with _JOBS_LOCK:
        if any(j.get("step") not in ("done", "error") for j in _JOBS.values()):
            raise ApiError(409, "an MTU verification is already running")
    jid = secrets.token_hex(4)
    _job_set(jid, step="start", name=inst.name)
    threading.Thread(target=mtu_verify_job, args=(jid, inst, new_mtu, url), daemon=True).start()
    return {"job": jid}


def api_mtu_job(req):
    jid = str((req.query.get("id") or [""])[0])
    with _JOBS_LOCK:
        j = dict(_JOBS.get(jid) or {})
    if not j:
        raise ApiError(404, "unknown job")
    return j


# ---- configuration export / import with a diff preview -----------------------------------------
CFG_FORMAT = "shadowsplit-config"


def api_config_export(req):
    pw = str((req.json or {}).get("password", ""))
    if not check_pw(pw, load_panel().get("pw", {})):
        raise ApiError(403, "wrong password")
    role = get_role()
    bundle = {"format": CFG_FORMAT, "v": 1, "role": role, "host": socket.gethostname(),
              "exported": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
              "tunnels": {i.name: i.cfg() for i in instances()},
              "agent": {i.name: {k: agent_settings(i.name).get(k) for k in ("enabled", "strategy", "cpu_limit")} for i in instances()}}
    tg_audit(0, "panel", "-", "config export", "%d tunnel(s)" % len(bundle["tunnels"]), "ok", src="panel")
    return {"name": "shadow-config-%s-%s.json" % (socket.gethostname(), time.strftime("%Y%m%d-%H%M")), "bundle": bundle}


def _bundle_check(b):
    if not isinstance(b, dict) or b.get("format") != CFG_FORMAT or not isinstance(b.get("tunnels"), dict):
        raise ApiError(400, "that is not a Shadow Split configuration file")
    if b.get("role") != get_role():
        raise ApiError(400, "this file is for a %s node, this node is a %s" % (b.get("role"), get_role()))
    return b


def _show_val(k, v):
    if k in ("uplink_proxy_pass", "reverse_socks_pass"):
        return "(set)" if v else ""
    return "(key %s)" % fingerprint(str(v)) if k == "pre_shared_key" else v


def api_config_preview(req):
    b = _bundle_check((req.json or {}).get("bundle"))
    role = get_role()
    cur = {i.name: i for i in instances()}
    items = []
    for name, cfg in sorted(b["tunnels"].items()):
        if not NAME_RE.match(str(name)) or not isinstance(cfg, dict):
            items.append({"name": str(name)[:30], "status": "invalid", "errors": {"name": "bad entry"}, "diff": []})
            continue
        clean, errs = validate(role, dict(cfg), name, cur[name].cfg() if name in cur else None)
        clean.pop("_warn", None)
        if errs:
            items.append({"name": name, "status": "invalid", "errors": errs, "diff": []})
        elif name not in cur:
            items.append({"name": name, "status": "new", "errors": {}, "diff": []})
        else:
            old = cur[name].cfg()
            norm, nerr = validate(role, dict(old), name, old)       # compare like with like: fields a tunnel predates get their defaults
            if not nerr:
                norm.pop("_warn", None)
                old = dict(old, **{k: v for k, v in norm.items() if k not in old})
            diff = [{"field": k, "old": _show_val(k, old.get(k)), "new": _show_val(k, clean.get(k))}
                    for k in sorted(clean) if clean.get(k) != old.get(k) and not (old.get(k) is None and clean.get(k) in ("", [], 0))]
            items.append({"name": name, "status": "changed" if diff else "same", "errors": {}, "diff": diff})
    return {"role": role, "items": items, "kept": [n for n in cur if n not in b["tunnels"]]}


def api_config_apply(req):
    d = req.json if isinstance(req.json, dict) else {}
    if not check_pw(str(d.get("password", "")), load_panel().get("pw", {})):
        raise ApiError(403, "wrong password")
    b = _bundle_check(d.get("bundle"))
    names = [str(n) for n in (d.get("names") or [])]
    cur = {i.name: i for i in instances()}
    results = []
    for name in names:
        cfg = b["tunnels"].get(name)
        if not isinstance(cfg, dict):
            results.append({"name": name, "ok": False, "error": "not in the file"})
            continue
        try:
            if name in cur:
                apply_edit(cur[name], dict(cfg), "imported from a configuration file")
                _maybe_push_peer(cur[name])
            else:
                api_create(_tg_req(dict(cfg, name=name)))
            results.append({"name": name, "ok": True})
        except ApiError as e:
            results.append({"name": name, "ok": False, "error": e.msg})
    tg_audit(0, "panel", "-", "config import", ",".join(names)[:60], "%d ok" % sum(1 for r in results if r["ok"]), src="panel")
    return {"results": results}


# ---- second-side setup check ----------------------------------------------------------------
def api_wizard_check(req):
    """Paste the other side's setup link: prefill the fields and run a checklist for THIS host."""
    d = req.json if isinstance(req.json, dict) else {}
    role = get_role()
    checks = []

    def add(level, title, hint=""):
        checks.append({"level": level, "title": title, "hint": hint})
    if not role:
        raise ApiError(409, "not installed")
    try:
        link = parse_link(str(d.get("link", "")))
    except ValueError as e:
        raise ApiError(400, "invalid link: %s" % e)
    except Exception:
        raise ApiError(400, "invalid link: this is not a shadowsplit:// setup link")
    add("ok", "setup link understood")
    if link["role"] != role:
        add("fail", "the link is meant for a %s host, this host is a %s" % (link["role"], role), "generate the link on the other side's tunnel")
    else:
        add("ok", "the link matches this host's role (%s)" % role)
    sync = link.get("sync") if isinstance(link.get("sync"), dict) else None
    fields = {k: v for k, v in link.items() if k not in ("role", "v", "sync")}
    # The name always comes from the link: both panels must call the tunnel the same.
    name = str(fields.pop("name", "") or "main").strip().lower()
    same = find_inst(name)
    pair_only = False
    if same:
        c = same.cfg()
        pair_only = all(str(c.get(k)) == str(fields.get(k)) for k in ("data_port", "icmp_id", "pre_shared_key", "peer_real_ip"))
    ip = detect_ip()
    if ip and fields.get("real_ip") == ip:
        add("ok", "this host's address %s matches the link" % ip)
    elif ip:
        add("warn", "this host looks like %s but the link expects %s" % (ip, fields.get("real_ip")), "fix real_ip if the address is behind NAT")
    ifs = list_ifaces()
    iface = str(d.get("interface") or fields.get("interface") or detect_iface(fields.get("real_ip") or ip or "") or "")
    if iface and iface in ifs:
        add("ok", "interface %s exists" % iface)
        fields["interface"] = iface
    elif not pair_only:
        add("fail", "interface %s not found" % (iface or "(none)"), "pick one of: %s" % ", ".join(ifs[:8]))
    if pair_only:
        add("ok", "tunnel '%s' already exists here with the same settings: it will only be paired" % name)
    elif same:
        add("fail", "a different tunnel named '%s' already exists here" % name,
            "the name comes from the other panel; delete or change the tunnel '%s' here first" % name)
    else:
        add("ok", "the tunnel will be called '%s', the same as on the other panel" % name)
    if sync and sync.get("url") and sync.get("code"):
        add("ok", "the two panels will be paired automatically (%s)" % _host_of(sync["url"]))
    else:
        sync = None
        add("warn", "this link has no pairing info (made by an older panel)", "pair the panels in Settings > Peer Sync afterwards")
    if pair_only:
        return {"name": name, "fields": fields, "checks": checks, "ready": not any(x["level"] == "fail" for x in checks),
                "ifaces": ifs, "detect_ip": ip, "pair_only": True, "sync": sync}
    if os.access(os.path.join(CORE_BIN_DIR, "shadow-split-%s" % role), os.X_OK):
        add("ok", "the %s binary is installed" % role)
    else:
        add("fail", "the %s binary is missing" % role, "run install.sh again")
    if os.path.exists(os.path.join(UNIT_DIR, "shadow-split-%s@.service" % role)):
        add("ok", "the service template exists")
    else:
        add("warn", "the service template is missing", "re-run install.sh to upgrade")
    used = {int(i.cfg().get("data_port") or 0) for i in instances()}
    dp = as_int(fields.get("data_port"), 1, 65535)
    if dp and (dp in used or port_listening(dp)):
        add("warn", "data port %s is already in use on this host" % dp, "choose another data_port on BOTH sides")
    elif dp:
        add("ok", "data port %s is free" % dp)
    if role == "client":
        _dp, _icmp, sk = suggest_tunnel_defaults()
        sp = as_int(fields.get("socks5_port") or sk, 1, 65535) or sk
        if sp in {int(i.cfg().get("socks5_port") or 0) for i in instances()} or port_listening(sp):
            add("warn", "SOCKS5 port %s is in use" % sp, "using %d instead" % sk)
            sp = sk
        else:
            add("ok", "SOCKS5 port %s is free" % sp)
        fields["socks5_port"] = sp
    if not fields.get("pre_shared_key"):
        add("fail", "the link carries no pre-shared key")
    clean, errs = validate(role, dict(fields), name, None)
    if errs:
        add("fail", "the configuration is not valid yet", ", ".join("%s: %s" % kv for kv in errs.items()))
    else:
        add("ok", "the configuration validates")
    ready = not any(c["level"] == "fail" for c in checks)
    return {"name": name, "fields": fields, "checks": checks, "ready": ready, "ifaces": ifs, "detect_ip": ip,
            "pair_only": False, "sync": sync}


# ---------------------------------------------------------------- http server --
_UIV = []


def ui_version():
    if not _UIV:
        _UIV.append(hashlib.sha256(INDEX_HTML.encode()).hexdigest()[:10])
    return _UIV[0]


PWA_FILES = {
    "/manifest.webmanifest": ("application/manifest+json", json.dumps({
        "name": "Shadow Split", "short_name": "Shadow", "start_url": "./", "scope": "./", "display": "standalone",
        "background_color": "#0a0d14", "theme_color": "#0a0d14",
        "icons": [{"src": "icon.svg", "sizes": "any", "type": "image/svg+xml", "purpose": "any maskable"}]})),
    "/icon.svg": ("image/svg+xml", '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><defs><linearGradient id="g" x1="0" y1="0" x2="1" y2="1">'
                  '<stop offset="0" stop-color="#3b82f6"/><stop offset="1" stop-color="#7c5cff"/></linearGradient></defs>'
                  '<rect width="512" height="512" fill="url(#g)"/><text x="256" y="350" font-family="system-ui,Arial,sans-serif" font-size="300" '
                  'font-weight="700" text-anchor="middle" fill="#fff">S</text></svg>'),
    "/sw.js": ("application/javascript", "self.addEventListener('install',e=>self.skipWaiting());"
               "self.addEventListener('activate',e=>e.waitUntil(self.clients.claim()));self.addEventListener('fetch',()=>{});"),
}

INDEX_HTML = r'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="color-scheme" content="dark light">
<title>Shadow Split</title>
<link rel="icon" href="icon.svg" type="image/svg+xml">
<meta name="theme-color" content="#0a0d14">
<style nonce="__NONCE__">
/* ══════════════════════════ DESIGN TOKENS (:root) ══════════════════════════
   Base palette/radius/shadow. Redefined/extended many more times further down
   (search ":root{") — not yet consolidated into one source of truth (Phase B TODO). */
:root{--bg:#0a0d14;--bg2:#0f1420;--card:#141a28;--card2:#182032;--line:#243049;--tx:#eef1f8;--mut:#8f9ab2;--acc:#3b82f6;--acc2:#6fb7ff;--ok:#3ddc97;--warn:#f5b54a;--bad:#ff5d6c;--r:16px;--grad:linear-gradient(135deg,#3b82f6,#60a5fa 60%,#6fb7ff);--shadow:0 10px 30px -12px #000a;--ring:0 0 0 3px #3b82f633}
*{box-sizing:border-box}
html,body{margin:0;background:var(--bg);color:var(--tx);font:14px/1.5 system-ui,-apple-system,"Segoe UI",Roboto,Vazirmatn,Tahoma,sans-serif;-webkit-text-size-adjust:100%}
html{background:#06061a}body{background:transparent}
/* ---- Background: animated liquid-glass blobs behind the whole app (#bg .b1-.b4, @keyframes liq1-4) ---- */
#bg{position:fixed;inset:-80px;z-index:-1;overflow:hidden;pointer-events:none;background:radial-gradient(120% 90% at 50% 0%,#0a0a24 0%,#04040f 72%);transform:translate3d(calc(var(--mx,0)*22px),calc(var(--my,0)*22px),0);transition:transform 1.6s cubic-bezier(.2,.7,.2,1)}
#bg i{position:absolute;display:block;border-radius:50%;filter:blur(60px);opacity:.20;will-change:transform}
#bg .b1{width:54vmax;height:54vmax;left:-16vmax;top:-20vmax;background:#1e40af;animation:liq1 52s ease-in-out infinite}
#bg .b2{width:48vmax;height:48vmax;right:-18vmax;top:-10vmax;background:#2563eb;animation:liq2 60s ease-in-out infinite}
#bg .b3{width:50vmax;height:50vmax;left:10vmax;bottom:-26vmax;background:#4338ca;animation:liq3 66s ease-in-out infinite}
#bg .b4{width:38vmax;height:38vmax;right:-6vmax;bottom:-14vmax;background:#1d4ed8;opacity:.14;animation:liq4 56s ease-in-out infinite}
@keyframes liq1{0%,100%{transform:translate3d(0,0,0) scale(1)}50%{transform:translate3d(10vmax,10vmax,0) scale(1.08)}}
@keyframes liq2{0%,100%{transform:translate3d(0,0,0) scale(1)}50%{transform:translate3d(-10vmax,12vmax,0) scale(1.07)}}
@keyframes liq3{0%,100%{transform:translate3d(0,0,0) scale(1)}50%{transform:translate3d(10vmax,-10vmax,0) scale(1.06)}}
@keyframes liq4{0%,100%{transform:translate3d(0,0,0) scale(1)}50%{transform:translate3d(-10vmax,-8vmax,0) scale(1.08)}}
@media(prefers-reduced-motion:reduce){#bg i{animation:none}#bg{transition:none}}
/* ---- Global resets / base element styles ---- */
#app{position:relative;z-index:0}
@media(prefers-reduced-motion:no-preference){.card,.btn,nav.dock button{transition:transform .15s ease,border-color .15s ease,background .15s ease,box-shadow .15s ease}}
body{padding:env(safe-area-inset-top) env(safe-area-inset-right) calc(70px + env(safe-area-inset-bottom)) env(safe-area-inset-left)}
button,input,select{font:inherit;color:inherit}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;direction:ltr;unicode-bidi:plaintext}
/* ---- Early layout shell (.wrap/header.top/nav.dock)
   NOTE: header.top and nav.dock just below are DEAD CSS — the JS builds the
   header as <header class="tb"> and the nav as <nav class="sidenav">/<nav
   class="bnav">, never <header class="top"> or <nav class="dock">. This old
   bottom-dock-nav design was superseded by the sidebar+topbar shell further
   down ("v3 layout: app shell"). Safe to delete in Phase B cleanup. ---- */
.wrap{max-width:1100px;margin:0 auto;padding:14px}
header.top{display:flex;align-items:center;gap:10px;padding:12px 16px;border-bottom:1px solid var(--line);background:var(--bg2);background:color-mix(in srgb,var(--bg2) 82%,transparent);backdrop-filter:saturate(150%) blur(10px);-webkit-backdrop-filter:saturate(150%) blur(10px);position:sticky;top:0;z-index:5}
.logo{font-weight:800;font-size:18px;letter-spacing:.2px}.logo b{background:var(--grad);-webkit-background-clip:text;background-clip:text;-webkit-text-fill-color:transparent}
.sp{flex:1}
nav.dock{display:flex;gap:4px;padding:7px;background:var(--bg2);background:color-mix(in srgb,var(--bg2) 80%,transparent);backdrop-filter:saturate(150%) blur(14px);-webkit-backdrop-filter:saturate(150%) blur(14px);border:1px solid var(--line);border-radius:999px;position:fixed;left:50%;transform:translateX(-50%);bottom:calc(12px + env(safe-area-inset-bottom));z-index:6;box-shadow:0 12px 40px -8px #000b}
nav.dock button{background:none;border:0;padding:9px 16px;border-radius:999px;color:var(--mut);cursor:pointer;white-space:nowrap;font-weight:600}
nav.dock button:hover{color:var(--tx)}
nav.dock button.on{background:var(--grad);color:#fff;box-shadow:0 3px 10px -6px var(--acc)}
/* ---- Typography / layout primitives (h2, .grid, .stack) ---- */
h2{font-size:15px;margin:22px 0 10px;color:var(--mut);font-weight:600;text-transform:uppercase;letter-spacing:.6px}
.grid{display:grid;gap:12px;grid-template-columns:repeat(auto-fill,minmax(260px,1fr))}
.stack{display:flex;flex-direction:column;gap:16px}
/* ---- Version/info box (Settings > Update, Diagnose) ---- */
.verbox{margin:8px 0 10px;padding:10px 12px;border:1px solid var(--gl);border-radius:calc(var(--r) - 6px);background:rgba(0,0,0,.14);display:flex;flex-direction:column;gap:4px}
html[data-theme=light] .verbox{background:rgba(20,30,70,.035)}
.verbox .vrow{display:flex;align-items:center;gap:8px;flex-wrap:wrap;font-size:13px}
.verbox .vrow .lbl{min-width:96px}
.verbox b{font-size:15px}
/* ---- Card component (.card) — base definition, restyled again under the "v3" glass section below ---- */
.card{position:relative;background:linear-gradient(180deg,#1b2336cc,#131a28cc);border:1px solid #ffffff14;border-radius:var(--r);padding:16px;box-shadow:var(--shadow),inset 0 1px 0 #ffffff1f;backdrop-filter:blur(8px) saturate(140%);-webkit-backdrop-filter:blur(8px) saturate(140%)}
.grid .card:hover{transform:translateY(-1px);border-color:#ffffff28;box-shadow:var(--shadow),inset 0 1px 0 #ffffff26}
.big{font-size:28px;font-weight:800;letter-spacing:-.5px;background:linear-gradient(180deg,#fff,#b9c2d8);-webkit-background-clip:text;background-clip:text;-webkit-text-fill-color:transparent}.lbl{color:var(--mut);font-size:12px}
/* ---- Layout helpers (.row / .kv key-value grid / .pill / .tag) ---- */
.row{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.kv{display:grid;grid-template-columns:1fr 1fr;gap:6px 14px;margin:10px 0}
.kv div span{display:block}.kv .v{font-weight:600}
.pill{display:inline-block;padding:1px 9px;border-radius:999px;font-size:12px;border:1px solid var(--line);color:var(--mut)}
.pill.ok{color:var(--ok);border-color:#1f5b44;background:#12301f}.pill.warn{color:var(--warn);border-color:#6b4f17;background:#2a2110}.pill.bad{color:var(--bad);border-color:#6b2530;background:#2c1118}
.tag{font-size:11px;padding:1px 7px;border-radius:6px;background:#202942;color:var(--acc2)}
/* ---- Settings page tabs (early def, restyled later under ".setwrap") ---- */
.settop{margin-bottom:14px}
.stabs{display:flex;gap:4px;flex-wrap:wrap;margin-bottom:16px;padding-bottom:0;border-bottom:1px solid var(--line)}
.stabs button{background:none;border:0;border-bottom:2px solid transparent;padding:9px 12px;color:var(--mut);cursor:pointer;font-weight:600;font-size:13px}
.stabs button:hover{color:var(--tx)}
.stabs button.on{color:var(--acc2);border-bottom-color:var(--acc2)}
/* ---- Button component (.btn/.pri/.dng/.sm/.xs) — base definition, restyled again further down ---- */
.btn{background:#1b2338;border:1px solid var(--line);padding:8px 13px;border-radius:11px;cursor:pointer;font-weight:600}
.btn:hover{border-color:#3c4c78}.btn:active{transform:translateY(1px)}.btn.pri{background:var(--grad);color:#fff;border-color:transparent;box-shadow:0 2px 10px -6px var(--acc)}.btn.pri:hover{filter:brightness(1.07)}.btn.dng{color:var(--bad)}.btn.dng:hover{border-color:var(--bad)}.btn.sm{padding:5px 10px;font-size:12px}.btn.xs{padding:1px 7px;font-size:11px;margin-inline-start:8px;vertical-align:middle}
.btn:disabled{opacity:.5;cursor:default}
/* ---- Form inputs (text/select) ---- */
input,select{background:#0c1119;border:1px solid var(--line);border-radius:11px;padding:9px 11px;width:100%}
input:focus,select:focus{outline:none;box-shadow:var(--ring);border-color:var(--acc)}
input:hover,select:hover{border-color:#34426a}
label.f{display:block;margin:10px 0}label.f>span{display:block;color:var(--mut);font-size:12px;margin-bottom:3px}
.err{color:var(--bad);font-size:12px;margin-top:3px}.hint{color:var(--mut);font-size:12px;margin-top:3px}
/* ---- Warning banner, event list rows (.ev) ---- */
.banner{padding:10px 12px;border-radius:12px;margin:10px 0;border:1px solid #6b4f17;background:#2a2110;color:var(--warn)}
.ev{display:flex;gap:10px;padding:5px 0;border-bottom:1px dashed var(--line);font-size:13px}.ev time{color:var(--mut);min-width:64px}
.ev.error .m{color:var(--bad)}.ev.warn .m{color:var(--warn)}
/* ---- Modal / dialog (.overlay backdrop + .modal box) ---- */
.overlay{position:fixed;inset:0;background:#000c;backdrop-filter:blur(4px);-webkit-backdrop-filter:blur(4px);z-index:20;display:flex;align-items:flex-start;justify-content:center;padding:20px 12px;overflow:auto}
.modal{background:linear-gradient(180deg,#1b2336f2,#131a28f2);border:1px solid #ffffff1f;border-radius:var(--r);padding:18px;width:100%;max-width:560px;margin:auto 0;box-shadow:0 30px 80px -20px #000d,inset 0 1px 0 #ffffff1f;backdrop-filter:blur(12px) saturate(150%);-webkit-backdrop-filter:blur(12px) saturate(150%)}
.modal h3{margin:0 0 6px}
.two{display:grid;grid-template-columns:1fr 1fr;gap:0 12px}
.prow{padding:6px 0;border-top:1px solid var(--line)}.prow:first-child{border-top:0}.grow{flex:1}.stack.tight{gap:0}.btn.sm{padding:3px 9px;font-size:12px}
@media(max-width:560px){.two{grid-template-columns:1fr}}
/* ---- Log viewer (Logs tab) ---- */
pre.log{background:#070a10;border:1px solid var(--line);border-radius:12px;padding:10px;height:56vh;overflow:auto;margin:10px 0;font-size:12px;line-height:1.5;white-space:pre-wrap;word-break:break-all;direction:ltr;text-align:left}
pre.log .t{color:var(--mut)}.lv-ERROR{color:var(--bad)}.lv-WARN{color:var(--warn)}.lv-DEBUG,.lv-TRACE{color:var(--mut)}
/* ---- Health checklist rows (Health tab) ---- */
.chk{display:flex;gap:10px;padding:8px 0;border-bottom:1px solid var(--line)}.chk .i{width:22px;text-align:center;font-weight:700}
.i.ok{color:var(--ok)}.i.warn,.i.info{color:var(--warn)}.i.fail{color:var(--bad)}
.copy{word-break:break-all;background:var(--bg);border:1px solid var(--line);border-radius:10px;padding:8px 10px;margin:6px 0}
/* ---- Toast notification (toast() in panel.js) — Phase B replaces this with the "Dynamic Island" notify component ---- */
.toast{position:fixed;left:50%;transform:translateX(-50%);bottom:90px;background:#202942;border:1px solid var(--line);padding:9px 16px;border-radius:12px;z-index:30;max-width:90vw}
.toast.bad{border-color:var(--bad)}
/* ---- Login page ---- */
.loginwrap{min-height:calc(100vh - 70px);display:flex;align-items:center;justify-content:center;padding:24px}
.login{width:min(440px,100%)}
.login .logo{font-size:34px;text-align:center;margin-bottom:18px}
.login .card{padding:28px 26px}
.login input{height:54px;font-size:16px;border-radius:14px;padding:0 16px}
.login .btn.pri{width:100%;height:54px;font-size:16px;margin-top:6px}
.login label.f span{font-size:13px}
pre.log.ulog{height:150px;margin:10px 0 0}
.ulog:empty{display:none}
.sr{position:absolute;left:-9999px;width:1px;height:1px;opacity:0}
/* ---- Misc RTL + Diagnose/Health hint tweaks ---- */
[dir=rtl] .kv .v{text-align:start}
.hint.fix{color:var(--acc2)}
.chk .i{flex:0 0 22px}
.chk .ctext{min-width:0;flex:1}
.dhead{display:flex;gap:6px;margin-bottom:10px;flex-wrap:wrap}
/* ---- responsive ---- */
@media(max-width:760px){
  .wrap{padding:12px}
  .grid{grid-template-columns:1fr;gap:10px}
  .kv{grid-template-columns:1fr 1fr}
  .card{padding:14px}
  .big{font-size:24px}
}
@media(max-width:560px){
  nav.dock{left:12px;right:12px;transform:none;max-width:none;justify-content:space-between;gap:2px;overflow-x:auto;-webkit-overflow-scrolling:touch;scrollbar-width:none}
  nav.dock::-webkit-scrollbar{display:none}
  nav.dock button{padding:8px 12px;flex:0 0 auto}
  header.top{padding:10px 12px}
  .modal{padding:14px}
  .row{gap:6px}
}
@media(max-width:420px){
  .kv{grid-template-columns:1fr}
  nav.dock button{padding:8px 10px;font-size:13px}
}

/* ===== v3: theme variables, glass, sections, light theme ===== */
/* ---- Glass design tokens (blur/tint vars: --g1/--g2/--gl/--m1/--m2/--btn/--inp/--tagbg/--logbg/--dock/--ovl) ---- */
:root{--g1:rgba(34,40,72,.50);--g2:rgba(20,24,46,.36);--gl:rgba(255,255,255,.15);--m1:rgba(30,36,66,.86);--m2:rgba(18,22,44,.82);--btn:rgba(255,255,255,.07);--inp:rgba(5,7,20,.55);--tagbg:rgba(111,183,255,.13);--logbg:rgba(3,5,14,.62);--dock:rgba(14,16,34,.58);--ovl:rgba(0,0,8,.62)}
:root[data-theme=light]{--bg:#e9ecf8;--bg2:#f4f6ff;--line:#c5cde6;--tx:#161a2e;--mut:#56608a;--acc2:#2563eb;--shadow:0 12px 30px -16px rgba(40,56,130,.45);--ring:0 0 0 3px rgba(37,99,235,.25);--g1:rgba(255,255,255,.66);--g2:rgba(255,255,255,.44);--gl:rgba(255,255,255,.95);--m1:rgba(255,255,255,.92);--m2:rgba(246,248,255,.9);--btn:rgba(30,45,110,.07);--inp:rgba(255,255,255,.75);--tagbg:rgba(37,99,235,.10);--logbg:rgba(255,255,255,.75);--dock:rgba(255,255,255,.66);--ovl:rgba(30,40,90,.35)}
/* ---- Light theme overrides ---- */
html[data-theme=light]{background:#e6e9f7}
html[data-theme=light] #bg{background:radial-gradient(120% 90% at 50% 0%,#f6f3ff 0%,#e4e9fb 72%)}
html[data-theme=light] #bg i{opacity:.30}
html[data-theme=light] .big{background:linear-gradient(180deg,#161a2e,#3d4875);-webkit-background-clip:text;background-clip:text;-webkit-text-fill-color:transparent}
html[data-theme=light] .pill.ok{background:#dcfce7;border-color:#86efac;color:#15803d}
html[data-theme=light] .pill.warn{background:#fef3c7;border-color:#fcd34d;color:#a16207}
html[data-theme=light] .pill.bad{background:#fee2e2;border-color:#fca5a5;color:#b91c1c}
html[data-theme=light] .banner{background:#fef3c7;border-color:#fcd34d;color:#a16207}
html[data-theme=light] .btn.pri,html[data-theme=light] nav.dock button.on{color:#fff}
/* ---- Card component — liquid-glass restyle ---- */
.card{background:linear-gradient(160deg,var(--g1),var(--g2));border:1px solid var(--gl);box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.22),inset 0 -1px 0 rgba(255,255,255,.04);backdrop-filter:blur(18px) saturate(175%);-webkit-backdrop-filter:blur(18px) saturate(175%)}
.card::before{content:"";position:absolute;inset:0;border-radius:inherit;pointer-events:none;background:linear-gradient(125deg,rgba(255,255,255,.11),rgba(255,255,255,0) 40%)}
.modal{background:linear-gradient(160deg,var(--m1),var(--m2));border:1px solid var(--gl);backdrop-filter:blur(22px) saturate(170%);-webkit-backdrop-filter:blur(22px) saturate(170%)}
.overlay{background:var(--ovl)}
nav.dock,header.top{background:var(--dock);border-color:var(--gl);backdrop-filter:blur(18px) saturate(175%);-webkit-backdrop-filter:blur(18px) saturate(175%)}
.btn{background:var(--btn);border-color:var(--gl)}
input,select{background:var(--inp);border-color:var(--gl);color:var(--tx)}
.tag{background:var(--tagbg)}
pre.log{background:var(--logbg)}
.copy{background:var(--inp)}
.toast{background:var(--m1);color:var(--tx)}
/* ---- Toolbar / link box (Tunnels page actions) ---- */
.toolbar{display:flex;gap:10px;flex-wrap:wrap;margin:6px 0 22px}
.linkbox{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
/* ---- Form section divider (multi-field create/edit-tunnel forms) ---- */
.fsec{grid-column:1/-1;margin:20px 0 4px;padding-top:12px;border-top:1px solid var(--gl);font-weight:700;font-size:12px;letter-spacing:.7px;text-transform:uppercase;color:var(--mut)}
.fsec:first-child{margin-top:4px;border-top:0;padding-top:0}
label.f[hidden]{display:none}
/* ---- Update progress steps (Settings > Update) ---- */
.upstep{display:flex;gap:8px;align-items:baseline;padding:4px 0}.upstep .i{width:18px;text-align:center;font-weight:700}.upstep.ok .i{color:var(--ok)}.upstep.bad .i{color:var(--bad)}.upstep .ms{margin-inline-start:auto;color:var(--mut);font-variant-numeric:tabular-nums}

/* ===== v4: calmer glow, dashboard-style backdrop, clean light theme ===== */
/* ---- Button glow refinement ---- */
.btn.pri{box-shadow:0 2px 8px -3px rgba(59,130,246,.45)}
.btn.pri:hover{filter:brightness(1.06)}
nav.dock button.on{box-shadow:0 2px 8px -3px rgba(59,130,246,.5)}
.grid .card:hover{transform:none;border-color:rgba(255,255,255,.26);box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.24)}
.card{box-shadow:0 6px 18px -12px rgba(0,0,0,.7),inset 0 1px 0 rgba(255,255,255,.18)}
.card::before{background:linear-gradient(125deg,rgba(255,255,255,.07),rgba(255,255,255,0) 38%)}
.pill.dim{color:var(--acc2);border-color:rgba(111,183,255,.25);background:rgba(111,183,255,.07);opacity:.8}
.pill.ok{font-weight:600}
/* backdrop: near-black base, navy glow top-left, maroon bottom-right, faint grid */
html{background:#05060b}
#bg{background:radial-gradient(130% 100% at 0% 0%,#0b1033 0%,#05060b 62%)}
#bg i{opacity:.32}
#bg .b1{background:#1d2a8a}
#bg .b2{background:#3a1d7a}
#bg .b3{background:#2b1160}
#bg .b4{background:#5a1226;opacity:.30}
#bg::after{content:"";position:absolute;inset:0;pointer-events:none;background-image:linear-gradient(rgba(255,255,255,.028) 1px,transparent 1px),linear-gradient(90deg,rgba(255,255,255,.028) 1px,transparent 1px);background-size:42px 42px;-webkit-mask-image:radial-gradient(90% 80% at 50% 40%,#000 30%,transparent 100%);mask-image:radial-gradient(90% 80% at 50% 40%,#000 30%,transparent 100%)}
/* light theme: clean neutral panel, soft white glass, barely-there tint */
:root[data-theme=light]{--bg:#f3f5fa;--bg2:#ffffff;--line:#d5dbe8;--tx:#141a2e;--mut:#5b6685;--g1:rgba(255,255,255,.78);--g2:rgba(255,255,255,.58);--gl:rgba(20,30,70,.10);--m1:rgba(255,255,255,.96);--m2:rgba(247,249,254,.95);--btn:rgba(20,30,70,.05);--inp:#ffffff;--dock:rgba(255,255,255,.82);--shadow:0 6px 18px -12px rgba(30,45,100,.35)}
html[data-theme=light]{background:#f3f5fa}
html[data-theme=light] #bg{background:radial-gradient(120% 90% at 0% 0%,#eaeefc 0%,#f3f5fa 60%)}
html[data-theme=light] #bg i{opacity:.12}
html[data-theme=light] #bg .b1{background:#7c8cff}html[data-theme=light] #bg .b2{background:#b7a6ff}html[data-theme=light] #bg .b3{background:#9cc7ff}html[data-theme=light] #bg .b4{background:#ffb3d1;opacity:.10}
html[data-theme=light] #bg::after{background-image:linear-gradient(rgba(20,30,70,.045) 1px,transparent 1px),linear-gradient(90deg,rgba(20,30,70,.045) 1px,transparent 1px)}
html[data-theme=light] .card{box-shadow:0 4px 14px -10px rgba(30,45,100,.35),inset 0 1px 0 #fff}
html[data-theme=light] .card::before{background:linear-gradient(125deg,rgba(255,255,255,.55),rgba(255,255,255,0) 40%)}
html[data-theme=light] header.top,html[data-theme=light] nav.dock{border-color:var(--gl)}
html[data-theme=light] .btn{color:var(--tx)}
html[data-theme=light] .btn.pri{color:#fff}
html[data-theme=light] .pill.dim{color:#2563eb;background:rgba(37,99,235,.07);border-color:rgba(37,99,235,.25)}
html[data-theme=light] .big{background:none;-webkit-text-fill-color:var(--tx);color:var(--tx)}

/* ===== v6: no mouse reaction, thinner/darker dark theme, soft light theme, dock slide ===== */
:root{--grad:linear-gradient(135deg,#3b82f6,#3b82f6);--grad2:linear-gradient(135deg,#3b82f6,#7dd3fc)}
#bg{transform:none!important;transition:none!important}
html{background:#03040a}
#bg{background:radial-gradient(130% 100% at 0% 0%,#070b22 0%,#03040a 56%)}
#bg i{opacity:.24;filter:blur(100px)}
#bg .b1{width:44vmax;height:44vmax;left:-14vmax;top:-18vmax}
#bg .b2{width:38vmax;height:38vmax;right:-14vmax;top:-10vmax}
#bg .b3{width:42vmax;height:42vmax;left:20vmax;bottom:-28vmax}
#bg .b4{width:32vmax;height:32vmax;right:-8vmax;bottom:-14vmax;opacity:.17}
#bg::after{background-size:44px 44px}
/* soft, low-glare light theme (no pure white, muted blobs) */
:root[data-theme=light]{--bg:#e2e6ee;--bg2:#eaedf4;--line:#c8cfdc;--tx:#1d2540;--mut:#586282;--g1:rgba(240,243,249,.72);--g2:rgba(231,235,244,.54);--gl:rgba(30,40,80,.12);--m1:rgba(237,240,247,.97);--m2:rgba(229,233,243,.96);--btn:rgba(30,40,90,.06);--inp:#eef1f7;--dock:rgba(234,237,245,.86);--shadow:0 5px 14px -11px rgba(30,45,100,.28)}
html[data-theme=light]{background:#e2e6ee}
html[data-theme=light] #bg{background:radial-gradient(120% 90% at 0% 0%,#d6dcef 0%,#e2e6ee 62%)}
html[data-theme=light] #bg i{opacity:.07}
html[data-theme=light] #bg::after{background-image:linear-gradient(rgba(30,40,80,.05) 1px,transparent 1px),linear-gradient(90deg,rgba(30,40,80,.05) 1px,transparent 1px)}
html[data-theme=light] .card{box-shadow:0 3px 9px -8px rgba(30,45,100,.3),inset 0 1px 0 rgba(255,255,255,.45)}
html[data-theme=light] .card::before{background:linear-gradient(125deg,rgba(255,255,255,.22),rgba(255,255,255,0) 40%)}
html[data-theme=light] .banner{background:#f1e7c8;border-color:#dcc888;color:#7a5a0a}
html[data-theme=light] .pill.ok{background:#d6ecdf;border-color:#a9d3b9;color:#17653a}
html[data-theme=light] .pill.warn{background:#f1e7c8;border-color:#dcc888;color:#7a5a0a}
html[data-theme=light] .pill.bad{background:#f2d9d9;border-color:#deaaaa;color:#9b2c2c}
html[data-theme=light] input,html[data-theme=light] select{background:var(--inp)}
/* dock: sliding indicator + soft page transition */
/* ---- DEAD CSS: bottom-dock sliding indicator (.dind) for the old nav.dock
   design — placeDock() in panel.js only ever queries 'nav.dock', which the
   current markup never creates, so this never renders. Safe to delete. ---- */
.dind{position:absolute;top:7px;bottom:7px;left:0;width:0;border-radius:999px;background:var(--grad2);box-shadow:0 2px 8px -4px rgba(59,130,246,.55);transition:left .4s cubic-bezier(.3,.9,.3,1),width .4s cubic-bezier(.3,.9,.3,1);z-index:0;pointer-events:none}
nav.dock button{position:relative;z-index:1;transition:color .25s ease}
nav.dock button.on{background:none;box-shadow:none;color:#fff}
/* ---- LIVE: page-change entrance animation on #main (the real mount point) ---- */
#main{animation:vin .34s cubic-bezier(.2,.8,.2,1) both}
@keyframes vin{from{opacity:0;transform:translateY(10px)}to{opacity:1;transform:none}}
@media(prefers-reduced-motion:reduce){.dind{transition:none}#main{animation:none}}

/* ===== v7: slightly brighter dark theme, fainter light-theme grid, remember checkbox ===== */
html{background:#06070f}
#bg{background:radial-gradient(130% 100% at 0% 0%,#0b1030 0%,#06070f 58%)}
#bg i{opacity:.30}
#bg .b1{width:50vmax;height:50vmax}
#bg .b2{width:44vmax;height:44vmax}
#bg .b3{width:48vmax;height:48vmax}
#bg .b4{width:36vmax;height:36vmax;opacity:.22}
html[data-theme=light] #bg::after{background-image:linear-gradient(rgba(30,40,80,.022) 1px,transparent 1px),linear-gradient(90deg,rgba(30,40,80,.022) 1px,transparent 1px)}
/* ---- "Remember me" checkbox (Login page) ---- */
.rem{display:flex;align-items:center;gap:9px;margin:12px 0 4px;font-size:13px;color:var(--mut);cursor:pointer}
.login .rem input{width:18px;height:18px;padding:0;margin:0;accent-color:var(--acc)}

/* ===== v8: blurrier, less see-through liquid glass ===== */
:root{--g1:rgba(34,40,72,.62);--g2:rgba(20,24,46,.50);--m1:rgba(30,36,66,.90);--m2:rgba(18,22,44,.88);--dock:rgba(14,16,34,.66)}
:root[data-theme=light]{--g1:rgba(240,243,249,.82);--g2:rgba(231,235,244,.66);--m1:rgba(237,240,247,.98);--m2:rgba(229,233,243,.97);--dock:rgba(234,237,245,.90)}
.card{backdrop-filter:blur(30px) saturate(170%);-webkit-backdrop-filter:blur(30px) saturate(170%)}
.modal{backdrop-filter:blur(36px) saturate(170%);-webkit-backdrop-filter:blur(36px) saturate(170%)}
nav.dock,header.top{backdrop-filter:blur(30px) saturate(170%);-webkit-backdrop-filter:blur(30px) saturate(170%)}

/* ===== v9: user-tunable UI (variables set from Settings > Appearance) ===== */
.card{backdrop-filter:blur(var(--ub,30px)) saturate(170%);-webkit-backdrop-filter:blur(var(--ub,30px)) saturate(170%)}
.modal{backdrop-filter:blur(calc(var(--ub,30px)*1.2)) saturate(170%);-webkit-backdrop-filter:blur(calc(var(--ub,30px)*1.2)) saturate(170%)}
nav.dock,header.top{backdrop-filter:blur(var(--ub,30px)) saturate(170%);-webkit-backdrop-filter:blur(var(--ub,30px)) saturate(170%)}
#bg{opacity:var(--ubg,1)}
#bg::after{opacity:var(--ugrid,1)}
#bg i{animation-play-state:var(--uplay,running)}
#bg .b1{background:var(--c1,#1d2a8a);animation-duration:calc(46s*var(--uspd,1))}
#bg .b2{background:var(--c2,#3a1d7a);animation-duration:calc(54s*var(--uspd,1))}
#bg .b3{background:var(--c3,#2b1160);animation-duration:calc(60s*var(--uspd,1))}
#bg .b4{background:var(--c4,#5a1226);animation-duration:calc(50s*var(--uspd,1))}
html[data-theme=light] #bg .b1{background:#7c8cff}html[data-theme=light] #bg .b2{background:#b7a6ff}html[data-theme=light] #bg .b3{background:#9cc7ff}html[data-theme=light] #bg .b4{background:#ffb3d1}
html.compact .card{padding:11px}
html.compact .grid{gap:8px}
html.compact .kv{gap:3px 12px;margin:6px 0}
.hide{display:none}
/* ---- Collapsible section header (Settings > Appearance "advanced" toggle) ---- */
.uihead{display:flex;align-items:center;justify-content:space-between;gap:10px;cursor:pointer;user-select:none}
.uihead .chev{transition:transform .25s ease;color:var(--mut)}
.uihead.open .chev{transform:rotate(180deg)}
.uigrid{display:grid;grid-template-columns:1fr 1fr;gap:12px 20px;margin-top:10px}
@media(max-width:600px){.uigrid{grid-template-columns:1fr}}
.uigrid label.f{margin:0}
.uichecks{display:flex;flex-wrap:wrap;gap:6px 22px;margin:14px 0 12px}
.uichecks .rem{margin:0}
.val{color:var(--mut);font-size:12px;margin-inline-start:8px}
/* ---- Range slider — base def, restyled "Apple-like" further down ---- */
input[type=range]{padding:0;height:22px;border:0;background:transparent;accent-color:var(--acc);box-shadow:none}
input[type=checkbox]{width:18px;height:18px;padding:0;margin:0;accent-color:var(--acc)}

/* ===== v10: everything accent-coloured follows the palette (default: blue) ===== */
:root{--ring:0 0 0 3px color-mix(in srgb,var(--acc) 30%,transparent)}
.btn.pri{box-shadow:0 2px 8px -3px color-mix(in srgb,var(--acc) 55%,transparent)}
nav.dock button.on{box-shadow:none}
input[type=range],input[type=checkbox],.login .rem input{accent-color:var(--acc)}

/* ===== v11: boxes (cards/dialogs) have their own blur, separate from menu + header ===== */
.card{backdrop-filter:blur(var(--ubc,30px)) saturate(170%);-webkit-backdrop-filter:blur(var(--ubc,30px)) saturate(170%)}
.modal{backdrop-filter:blur(calc(var(--ubc,30px)*1.2)) saturate(170%);-webkit-backdrop-filter:blur(calc(var(--ubc,30px)*1.2)) saturate(170%)}

/* ===== v13: crisp shapes behind the boxes so the frosted blur is actually visible ===== */
#bg::after{background-image:linear-gradient(rgba(255,255,255,.045) 1px,transparent 1px),linear-gradient(90deg,rgba(255,255,255,.045) 1px,transparent 1px)}
html[data-theme=light] #bg::after{background-image:linear-gradient(rgba(30,40,80,.022) 1px,transparent 1px),linear-gradient(90deg,rgba(30,40,80,.022) 1px,transparent 1px)}

/* ===== v14: redesigned stat/tunnel cards, charts, heartbeat, responsive tuning ===== */
/* ---- Overview stat cards ---- */
.card.stat{display:flex;flex-direction:column;gap:2px}
.lbl.sub{min-height:14px}
/* ---- Mini SVG line chart (miniChart/hoverChart in panel.js) ---- */
.chartwrap{margin:10px 0 2px}
.chartwrap.dual{display:flex;flex-direction:column;gap:8px;margin:8px 0 2px}
.chartwrap.dual .mchart{height:40px}
.mchart{width:100%;height:64px;display:block;overflow:visible}
.mchart .mline{stroke:var(--acc2);stroke-width:2;stroke-linejoin:round;stroke-linecap:round;vector-effect:non-scaling-stroke}
.mchart .marea{opacity:1}
.mchart .gs1{stop-color:var(--acc2);stop-opacity:.33}
.mchart .gs2{stop-color:var(--acc2);stop-opacity:0}
.mchart .mbase{stroke:var(--acc2);stroke-opacity:.22;stroke-width:1;stroke-dasharray:1 5;vector-effect:non-scaling-stroke}
.mchart.up .mline{stroke:var(--acc2)}.mchart.up .gs1{stop-color:var(--acc2);stop-opacity:.3}.mchart.up .gs2{stop-color:var(--acc2);stop-opacity:0}
.mchart.dn .mline{stroke:#2f6fe0}.mchart.dn .gs1{stop-color:#2f6fe0;stop-opacity:.3}.mchart.dn .gs2{stop-color:#2f6fe0;stop-opacity:0}
.mchart .mflat{stroke:var(--line);stroke-width:1;stroke-dasharray:3 4}
.cstats{display:flex;justify-content:space-between;font-size:11px;color:var(--mut);letter-spacing:.3px;margin-top:2px}
.loadrow{display:grid;grid-template-columns:repeat(3,1fr);gap:4px;margin:6px 0 4px;text-align:center}
.loaditem{padding:4px 0}
.big.sm{font-size:19px}
/* ---- Heartbeat pulse indicator (tunnel active status) ---- */
.pill.beat{display:inline-flex;align-items:center;gap:6px}
.pill .hb{position:relative;width:6px;height:6px;border-radius:50%;background:currentColor;flex:0 0 auto}
.pill .hb::after{content:'';position:absolute;inset:-4px;border-radius:50%;border:1.4px solid currentColor;opacity:.65;animation:hbring 1.7s ease-out infinite}
@keyframes hbring{0%{transform:scale(.3);opacity:.7}100%{transform:scale(2.1);opacity:0}}
@media(prefers-reduced-motion:reduce){.pill .hb::after{animation:none;display:none}}
.pill.sm{font-size:11px;padding:1px 8px}
.linkbox{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 2px}
.tcard .addr{margin:3px 0 0}
.tcard.compact .kv.mini{grid-template-columns:1fr 1fr;gap:4px 12px;margin:8px 0 6px}
.tcard.compact .kv.mini .v{font-size:13px}
.tcard.full .kv{margin:12px 0}
/* ---- Tunnel detail sub-cards (connection info, agent) ---- */
.subgrid{display:grid;grid-template-columns:1fr 1fr;gap:10px;margin:14px 0 2px}
/* ---- Smart agent panel (Tunnels > per-tunnel agent) ---- */
.subcard.agent{grid-column:1/-1}
.agrow{margin:6px 0 4px}
.agexp{margin:2px 0 6px;color:var(--tx);opacity:.85}
.hint.warnt{color:var(--warn)}
.agsw{display:inline-flex;align-items:center;gap:6px;font-size:12px;font-weight:600;cursor:pointer}
.agsw input{width:auto;accent-color:var(--acc)}
select.sm{width:auto;padding:4px 8px;font-size:12px}
.aglog{max-height:60vh;overflow:auto;margin:8px 0}
.aglog .ev .m{white-space:normal}
.subcard{background:rgba(0,0,0,.18);border:1px solid var(--gl);border-radius:calc(var(--r) - 4px);padding:12px}
html[data-theme=light] .subcard{background:rgba(20,30,70,.035)}
.subhead{margin-bottom:2px}
.subtitle{font-size:12px;text-transform:uppercase;letter-spacing:.5px;color:var(--mut)}
.trow{display:flex;gap:16px;margin:4px 0}
.trow.sm{margin-top:8px;padding-top:8px;border-top:1px dashed var(--gl)}
.titem{display:flex;flex-direction:column;gap:1px}
.titem .v{font-weight:700;font-size:15px}
.titem .v.sm{font-size:12px;font-weight:600;color:var(--mut)}
.lbl.up{color:var(--acc2)}.lbl.dn{color:#2f6fe0}
.lbl.ospeed{margin-top:6px;font-size:10px;text-transform:uppercase;letter-spacing:.5px}
.row.acts{margin-top:14px;gap:6px}
.grid.wide{grid-template-columns:repeat(auto-fill,minmax(360px,1fr))}
/* ---- responsive v14 ---- */
@media(max-width:760px){
  .subgrid{grid-template-columns:1fr}
  .grid.wide{grid-template-columns:1fr}
  .loadrow{gap:2px}
}
@media(max-width:420px){
  .trow{gap:10px}
  .row.acts .btn{flex:1 1 auto}
}

/* ===== v3 layout: app shell (sidebar + top bar), one spacing scale ===== */
/* ---- Spacing + font-size scale tokens (--s1..--s5, --fs-s..--fs-xl) ---- */
:root{--s1:4px;--s2:8px;--s3:16px;--s4:24px;--s5:32px;--side:236px;--side-c:68px;--tbh:56px;--fs-s:12px;--fs-m:14px;--fs-l:18px;--fs-xl:24px}
body{padding:0}
.ico{width:20px;height:20px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round;flex:none}
.app{display:flex;min-height:100vh}
.mainc{flex:1;min-width:0;display:flex;flex-direction:column}
/* ---- Sidebar navigation (desktop) ---- */
.side{position:sticky;top:0;align-self:flex-start;height:100vh;width:var(--side);flex:none;display:flex;flex-direction:column;gap:var(--s3);padding:var(--s3) var(--s2);border-inline-end:1px solid var(--line);background:var(--g2);backdrop-filter:blur(var(--ub,24px)) saturate(160%);-webkit-backdrop-filter:blur(var(--ub,24px)) saturate(160%);z-index:7;overflow:hidden}
.side .brand{display:flex;align-items:center;gap:0;padding:var(--s2) var(--s3);font-size:var(--fs-l);font-weight:700;white-space:nowrap;color:var(--tx)}
.side .brand b{color:var(--acc2)}
.sidenav{display:flex;flex-direction:column;gap:var(--s1)}
.sidenav button,.bnav button{display:flex;align-items:center;gap:var(--s3);padding:10px var(--s3);border:0;border-radius:calc(var(--r) - 4px);background:transparent;color:var(--mut);font:inherit;font-weight:600;cursor:pointer;text-align:start;white-space:nowrap}
.sidenav button:hover,.bnav button:hover{background:var(--btn);color:var(--tx)}
.sidenav button.on,.bnav button.on{background:var(--grad2,var(--grad));color:#fff;box-shadow:0 6px 16px -8px color-mix(in srgb,var(--acc) 70%,transparent)}
.sidefoot{margin-top:auto;display:flex;justify-content:flex-end}
.sidefoot .collapse{display:flex;border:1px solid var(--line);background:var(--btn);color:var(--mut);border-radius:999px;padding:6px;cursor:pointer}
.sidefoot .collapse .ico{width:16px;height:16px;transition:transform .2s}
.app.collapsed .sidefoot .collapse .ico{transform:rotate(180deg)}
html[dir=rtl] .sidefoot .collapse .ico{transform:rotate(180deg)}
html[dir=rtl] .app.collapsed .sidefoot .collapse .ico{transform:none}
.app.collapsed .side{width:var(--side-c)}
.app.collapsed .lbl,.app.collapsed .side .brand .lbl{display:none}
.app.collapsed .sidenav button{justify-content:center;padding:10px}
.app.collapsed .side .brand{justify-content:center;padding:var(--s2) 0}
.app.collapsed .sidefoot{justify-content:center}
/* ---- Top bar (page title + status) ---- */
.tb{position:sticky;top:0;z-index:6;display:flex;align-items:center;gap:var(--s2);min-height:var(--tbh);padding:var(--s2) var(--s4);border-bottom:1px solid var(--line);background:var(--g2);backdrop-filter:blur(var(--ub,24px)) saturate(160%);-webkit-backdrop-filter:blur(var(--ub,24px)) saturate(160%)}
.tb .pt{margin:0;font-size:var(--fs-l);font-weight:700}
.tb .tstat{display:flex;gap:var(--s2);align-items:center}
.btn.ibtn{padding:6px 8px;line-height:0}
.btn.ibtn .ico{width:18px;height:18px}
.wrap{max-width:none;margin:0;padding:var(--s4)}
/* ---- Bottom nav (mobile, <640px) ---- */
.bnav{display:none}
@media(max-width:999px){
  .side{width:var(--side-c)}
  .side .lbl,.side .brand .lbl{display:none}
  .sidenav button{justify-content:center;padding:10px}
  .side .brand{justify-content:center;padding:var(--s2) 0}
  .sidefoot{display:none}
  .wrap{padding:var(--s3)}
}
@media(max-width:639px){
  .side{display:none}
  .tb{padding:var(--s2) var(--s3)}
  .tb .tag{display:none}
  body{padding-bottom:calc(68px + env(safe-area-inset-bottom))}
  .bnav{display:flex;position:fixed;inset-inline:0;bottom:0;z-index:8;justify-content:space-around;gap:2px;padding:6px 6px calc(6px + env(safe-area-inset-bottom));border-top:1px solid var(--line);background:var(--g1);backdrop-filter:blur(var(--ub,24px)) saturate(160%);-webkit-backdrop-filter:blur(var(--ub,24px)) saturate(160%)}
  .bnav button{flex:1;flex-direction:column;gap:2px;padding:6px 2px;font-size:10px;min-width:0}
  .bnav .lbl{display:block;overflow:hidden;text-overflow:ellipsis;max-width:100%}
}

/* active item: tinted with an accent bar, readable in both themes */
.sidenav button.on,.bnav button.on{background:color-mix(in srgb,var(--acc) 22%,transparent);color:var(--tx);box-shadow:inset 3px 0 0 var(--acc);}
html[dir=rtl] .sidenav button.on{box-shadow:inset -3px 0 0 var(--acc)}
.bnav button.on{box-shadow:none;color:var(--acc2)}
.sidenav button.on .ico,.bnav button.on .ico{color:var(--acc2)}
/* overview: dense grid */
h2{font-size:var(--fs-m);font-weight:700;letter-spacing:.06em;text-transform:uppercase;color:var(--mut);margin:var(--s4) 0 var(--s3)}
.statgrid{display:grid;gap:var(--s3);grid-template-columns:repeat(2,minmax(0,1fr));margin-bottom:var(--s3)}
@media(min-width:1000px){.statgrid{grid-template-columns:repeat(4,minmax(0,1fr))}}
.stat{padding:var(--s3);display:flex;flex-direction:column}
.stat .big{font-size:var(--fs-xl);line-height:1.2}
.stat .chartwrap{margin:auto 0 0;padding-top:var(--s2)}
.stat .mchart{height:44px}
.tgrid{display:grid;gap:var(--s3);grid-template-columns:minmax(0,1fr)}
@media(min-width:760px){.tgrid{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media(min-width:1400px){.tgrid{grid-template-columns:repeat(3,minmax(0,1fr))}}
.tgrid>.card{min-width:0}
.banner{margin-bottom:var(--s3)}
/* tunnel cards: header / chips / stats / charts / agent / actions as flat sections, no boxes in boxes */
.tcard{padding:var(--s3) var(--s4)}
.tcard.full .kv{margin:var(--s3) 0}
.tcard.full .subgrid{gap:0 var(--s4);margin:var(--s2) 0 0}
.tcard.full .subcard{background:none;border:0;border-top:1px solid var(--line);border-radius:0;box-shadow:none;padding:var(--s3) 0}
.tcard.full .row.acts{padding-top:var(--s3);border-top:1px solid var(--line);margin-top:var(--s1)}
@media(max-width:759px){.tcard.full .subgrid{grid-template-columns:minmax(0,1fr)}}
/* forms and check lists stay readable on a wide screen */
.v-diagnose>.card,.v-health>.card,.v-diagnose>.stack,.v-health>.stack{max-width:1100px}

/* ===== v4: Apple-like polish, iOS switches, dashboard cards, one page per tunnel ===== */
:root{--r:20px}
body{font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","Segoe UI",system-ui,Vazirmatn,Tahoma,sans-serif;letter-spacing:-.005em}
.card,.pc{border-radius:var(--r)}
.btn{border-radius:12px;font-weight:600}
.btn.pri{background:var(--acc);border-color:transparent;color:#fff;box-shadow:0 6px 16px -8px color-mix(in srgb,var(--acc) 80%,transparent)}
.btn.dng{background:color-mix(in srgb,var(--bad) 14%,transparent);color:var(--bad);border-color:transparent}
.tag,.pill{border-radius:999px}
/* iOS-style switches instead of tick boxes */
input[type=checkbox]{-webkit-appearance:none;appearance:none;width:44px;height:26px;border-radius:999px;border:0;margin:0;flex:none;position:relative;cursor:pointer;vertical-align:middle;background:color-mix(in srgb,var(--mut) 38%,transparent);transition:background .2s ease}
input[type=checkbox]::after{content:"";position:absolute;top:3px;inset-inline-start:3px;width:20px;height:20px;border-radius:50%;background:#fff;box-shadow:0 2px 5px rgba(0,0,0,.35);transition:transform .2s ease}
input[type=checkbox]:checked{background:var(--ok)}
input[type=checkbox]:checked::after{transform:translateX(18px)}
html[dir=rtl] input[type=checkbox]:checked::after{transform:translateX(-18px)}
input[type=checkbox]:focus-visible{outline:none;box-shadow:var(--ring)}
input[type=checkbox]:disabled{opacity:.45;cursor:default}
label.agsw,label.row.prow{display:flex;align-items:center;gap:var(--s2)}
/* dashboard card */
.pc{position:relative;background:linear-gradient(160deg,var(--g1),var(--g2));border:1px solid var(--gl);box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.12);backdrop-filter:blur(var(--ubc,18px)) saturate(170%);-webkit-backdrop-filter:blur(var(--ubc,18px)) saturate(170%);padding:var(--s4);min-width:0;display:flex;flex-direction:column;gap:var(--s2)}
.pch{display:flex;align-items:center;gap:var(--s2);color:var(--mut)}
.pch .ico{width:18px;height:18px;color:var(--acc2)}
.pch .pct{font-size:var(--fs-s);font-weight:700;letter-spacing:.08em;text-transform:uppercase}
.grow{flex:1}
.stat2 .bigv{display:flex;align-items:baseline;gap:4px}
.stat2 .bigv .n{font-size:34px;font-weight:700;line-height:1.1;letter-spacing:-.02em}
.stat2 .bigv .u{font-size:var(--fs-l);color:var(--mut);font-weight:600}
.stat2 .subl{min-height:1.4em}
.stat2 .cstats{display:flex;justify-content:space-between;margin-top:var(--s2);font-size:var(--fs-s);color:var(--mut);letter-spacing:.06em}
.stat2 .chartwrap{margin:auto -24px -24px;overflow:hidden;border-radius:0 0 var(--r) var(--r)}
.stat2 .mchart{height:72px;display:block}
.statgrid{gap:var(--s3)}
/* two-column rows that always fill the width */
/* ---- Two-column dashboard layout (tunnel detail: stats + session card) ---- */
.duo{display:grid;gap:var(--s3);grid-template-columns:minmax(0,1fr);margin-top:var(--s3)}
@media(min-width:1100px){.duo{grid-template-columns:minmax(0,2fr) minmax(0,1fr)}}
.speedc .chartwrap.wide{margin:var(--s2) 0 0}
.speedc .dchart{width:100%;height:190px;display:block;overflow:visible}
.dchart .dline{stroke-width:2.2;vector-effect:non-scaling-stroke;stroke-linecap:round;stroke-linejoin:round}
.dchart .dline.dn{stroke:var(--acc2)}.dchart .dline.up{stroke:var(--mut)}
.dchart .dn1{stop-color:var(--acc2);stop-opacity:.42}.dchart .dn2{stop-color:var(--acc2);stop-opacity:0}
.dchart .up1{stop-color:var(--mut);stop-opacity:.30}.dchart .up2{stop-color:var(--mut);stop-opacity:0}
.dchart .dgrid{stroke:var(--line);stroke-dasharray:3 6;vector-effect:non-scaling-stroke;opacity:.6}
.dchart .dbase{stroke:var(--acc2);stroke-dasharray:2 5;vector-effect:non-scaling-stroke;opacity:.7}
.dchart .mflat{stroke:var(--line);stroke-width:2;vector-effect:non-scaling-stroke}
.rt{display:inline-flex;align-items:center;gap:6px;font-size:var(--fs-m)}
.rt .ico{width:14px;height:14px}.rt.up .ico{color:var(--mut)}.rt.dn .ico{color:var(--acc2)}
.rt b{color:var(--tx);font-size:var(--fs-m);letter-spacing:0}
.frow{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));margin-top:var(--s3);padding-top:var(--s3);border-top:1px solid var(--line)}
.frow .fcell{display:flex;flex-direction:column;gap:2px;padding:0 var(--s3);border-inline-start:1px solid var(--line)}
.frow .fcell:first-child{border-inline-start:0;padding-inline-start:0}
.frow .fcell b{font-size:var(--fs-l);font-weight:700;letter-spacing:-.01em}
@media(max-width:639px){.frow{grid-template-columns:1fr 1fr}.frow .fcell:nth-child(3){grid-column:1/-1;border-inline-start:0;padding-inline-start:0;margin-top:var(--s2)}}
/* tunnel list card (overview) */
.tlist{display:flex;flex-direction:column;gap:var(--s1);margin-top:var(--s2)}
.trw{display:flex;align-items:center;gap:var(--s3);padding:var(--s3);border:0;border-radius:calc(var(--r) - 6px);background:var(--btn);color:var(--tx);font:inherit;cursor:pointer;text-align:start}
.trw:hover{background:color-mix(in srgb,var(--acc) 14%,var(--btn))}
.trw .nm{display:flex;flex-direction:column;gap:2px;min-width:0}
.trw .rates{display:flex;flex-direction:column;align-items:flex-end;gap:2px;font-size:var(--fs-s);font-variant-numeric:tabular-nums}
.trw .rates .up{color:var(--mut)}.trw .rates .dn{color:var(--acc2)}
.dot{width:10px;height:10px;border-radius:50%;flex:none;background:var(--mut)}
.dot.warn{background:var(--warn)}
.dot.ok{background:var(--ok);box-shadow:0 0 0 3px color-mix(in srgb,var(--ok) 25%,transparent)}
.dot.bad{background:var(--bad);box-shadow:0 0 0 3px color-mix(in srgb,var(--bad) 25%,transparent)}
/* segmented control: choose the tunnel */
.toolbar.tsel{display:flex;align-items:center;gap:var(--s2);flex-wrap:wrap;margin-bottom:var(--s3)}
.seg{display:inline-flex;gap:2px;padding:4px;border-radius:999px;background:var(--btn);border:1px solid var(--line);max-width:100%;overflow-x:auto;scrollbar-width:none}
.seg button{display:flex;align-items:center;gap:var(--s2);border:0;background:transparent;color:var(--mut);font:inherit;font-weight:600;padding:8px var(--s3);border-radius:999px;cursor:pointer;white-space:nowrap}
.seg button.on{background:var(--g1);color:var(--tx);box-shadow:0 2px 8px -3px rgba(0,0,0,.45),inset 0 0 0 1px var(--gl)}
.seg button .dot{width:8px;height:8px;box-shadow:none}
/* one tunnel's page */
.tpage{display:flex;flex-direction:column;gap:var(--s3)}
.tpage .statgrid,.tpage .duo{margin:0}
.headc{flex-direction:row;align-items:flex-start;justify-content:space-between;gap:var(--s4);flex-wrap:wrap}
.headc .hl{display:flex;flex-direction:column;gap:var(--s2);min-width:0}
.headc .tn{font-size:var(--fs-xl);letter-spacing:-.02em}
.headc .acts2{display:flex;gap:var(--s2);flex-wrap:wrap}
.kvr{display:flex;justify-content:space-between;align-items:center;gap:var(--s3);padding:var(--s2) 0;border-bottom:1px solid var(--line)}
.kvr:last-child{border-bottom:0}
.kvr b,.kvr .v{font-weight:600;text-align:end;word-break:break-all}
.agentc{padding:var(--s4)}
.agentc>.subcard.agent{background:none;border:0;padding:0;box-shadow:none}
@media(max-width:639px){.pc{padding:var(--s3)}.stat2 .chartwrap{margin:auto calc(-1*var(--s3)) calc(-1*var(--s3))}}

.duo>.pc{height:100%}
.pc.sessc .bigv .n{font-size:44px;font-weight:700;letter-spacing:-.02em}
.sessc .chartwrap{margin:auto -24px -24px;overflow:hidden;border-radius:0 0 var(--r) var(--r)}
.sessc .mchart{height:96px;display:block}
.sessc .cstats{display:flex;justify-content:space-between;font-size:var(--fs-s);color:var(--mut);letter-spacing:.06em;margin-top:var(--s2)}
.tlist{flex:1}.trw{flex:1;max-height:112px}

/* ===== v5: glass refresh, settings as one panel of rows, footer actions, motion ===== */
:root{--gl:rgba(255,255,255,.13);--shadow:0 22px 44px -26px rgba(0,0,0,.65)}
html[data-theme=light]{--gl:rgba(255,255,255,.9);--shadow:0 18px 40px -26px rgba(40,60,120,.45)}
#bg i{opacity:.55;filter:blur(80px)}
html[data-theme=light] #bg i{opacity:.40}
#bg .b1{background:var(--c1,#1d2a8a)}#bg .b2{background:var(--c2,#3a1d7a)}#bg .b3{background:var(--c3,#2b1160)}#bg .b4{background:var(--c4,#5a1226);opacity:.4}
.card,.pc,.setwrap,.modal{background:linear-gradient(160deg,var(--g1),var(--g2));border:1px solid var(--gl);box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.2),inset 0 0 0 1px rgba(255,255,255,.03);backdrop-filter:blur(var(--ubc,28px)) saturate(185%);-webkit-backdrop-filter:blur(var(--ubc,28px)) saturate(185%)}
html[data-theme=light] .card,html[data-theme=light] .pc,html[data-theme=light] .setwrap{box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.9)}
.side,.tb,.bnav{background:linear-gradient(180deg,var(--g1),var(--g2));backdrop-filter:blur(var(--ub,28px)) saturate(185%);-webkit-backdrop-filter:blur(var(--ub,28px)) saturate(185%)}
/* sidebar footer: theme / language / sign out */
.sidefoot{margin-top:auto;display:flex;flex-direction:column;gap:var(--s1);align-items:stretch}
.sidefoot .sfb{display:flex;align-items:center;gap:var(--s3);padding:10px var(--s3);border:0;border-radius:calc(var(--r) - 6px);background:transparent;color:var(--mut);font:inherit;font-weight:600;cursor:pointer;text-align:start;white-space:nowrap}
.sidefoot .sfb:hover{background:var(--btn);color:var(--tx)}
.sidefoot .sfb.dng:hover{background:color-mix(in srgb,var(--bad) 16%,transparent);color:var(--bad)}
.sidefoot .collapse{align-self:flex-end;margin-top:var(--s1)}
.app.collapsed .sidefoot .sfb{justify-content:center;padding:10px}
.app.collapsed .sidefoot .collapse{align-self:center}
@media(max-width:999px){.sidefoot{display:flex}.sidefoot .sfb{justify-content:center;padding:10px}.sidefoot .collapse{display:none}.side .lbl{display:none}}
/* settings: one glass panel, tabs on top, every setting a row (title + hint left, control right) */
.setwrap{display:block;margin-top:var(--s3);border-radius:var(--r);overflow:hidden;padding:0}
.setwrap .stabs{display:flex;gap:var(--s1);margin:0;padding:var(--s2) var(--s3);border-bottom:1px solid var(--line);overflow-x:auto;scrollbar-width:none;position:static}
.setwrap .stabs button{display:flex;align-items:center;gap:var(--s2);border:0;border-bottom:0;border-radius:12px;padding:10px 14px;background:transparent;color:var(--mut);font:inherit;font-weight:600;cursor:pointer;white-space:nowrap;transition:background .2s,color .2s}
.setwrap .stabs button .ico{width:18px;height:18px}
.setwrap .stabs button:hover{color:var(--tx);background:var(--btn)}
.setwrap .stabs button.on{background:color-mix(in srgb,var(--acc) 20%,transparent);color:var(--tx)}
.setwrap .stabs button.on .ico{color:var(--acc2)}
.setbody{padding:var(--s2) var(--s4) var(--s4);min-width:0;max-width:none}
.setbody>.card{background:none;border:0;box-shadow:none;backdrop-filter:none;-webkit-backdrop-filter:none;border-radius:0;padding:var(--s3) 0}
.setbody>.card+.card{border-top:1px solid var(--line)}
.setbody.sep{display:flex;flex-direction:column;gap:var(--s3)}
.setbody.sep>.card{background:var(--btn);border-radius:calc(var(--r) - 4px);padding:var(--s4);border:0}
.setbody.sep>.card+.card{border-top:0}
.setbody label.f{display:grid;grid-template-columns:minmax(0,1fr) minmax(200px,44%);column-gap:var(--s4);row-gap:2px;align-items:center;padding:var(--s3) 0;margin:0;border-bottom:1px solid var(--line)}
.setbody label.f:last-child{border-bottom:0}
.setbody label.f>span:first-child{grid-column:1;grid-row:1;font-weight:600;color:var(--tx);font-size:var(--fs-m);display:flex;gap:var(--s2);align-items:baseline}
.setbody label.f>input,.setbody label.f>select,.setbody label.f>textarea{grid-column:2;grid-row:1 / span 2;align-self:center;min-width:0;width:100%}
.setbody label.f>.hint{grid-column:1;grid-row:2;margin-top:0}
.setbody label.f .val{color:var(--acc2);font-weight:700;font-variant-numeric:tabular-nums}
@media(max-width:759px){.setbody{padding:var(--s2) var(--s3) var(--s3)}.setbody label.f{grid-template-columns:minmax(0,1fr)}.setbody label.f>input,.setbody label.f>select,.setbody label.f>textarea{grid-column:1;grid-row:auto}.setbody label.f>.hint{grid-row:auto}}
.setbody .uigrid{display:block;margin:0}
.uihead{cursor:default;margin-bottom:var(--s2)}
.uihead b{font-size:var(--fs-l)}
.uibody.hide{display:block}
/* update tab */
.verbox{background:none;border:0;padding:0;margin:var(--s2) 0;gap:0}
.verbox .vrow{display:flex;align-items:center;justify-content:space-between;gap:var(--s3);padding:var(--s3) 0;border-bottom:1px solid var(--line);font-size:var(--fs-m)}
.verbox .vrow:last-child{border-bottom:0}
.verbox .vrow .lbl{min-width:0;flex:1}
.ulog{margin-top:var(--s3);max-height:240px;overflow:auto;white-space:pre-wrap;word-break:break-all;background:var(--inp);border:1px solid var(--line);border-radius:calc(var(--r) - 6px);padding:var(--s3);font-size:var(--fs-s)}
/* Apple-like sliders */
input[type=range]{-webkit-appearance:none;appearance:none;height:28px;background:transparent;cursor:pointer;--p:50%;margin:0}
input[type=range]::-webkit-slider-runnable-track{height:6px;border-radius:999px;background:linear-gradient(90deg,var(--acc2) var(--p),color-mix(in srgb,var(--mut) 28%,transparent) var(--p))}
input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:24px;height:24px;margin-top:-9px;border-radius:50%;background:#fff;border:0;box-shadow:0 2px 8px rgba(0,0,0,.4),0 0 0 1px rgba(0,0,0,.06);transition:transform .15s}
input[type=range]:active::-webkit-slider-thumb{transform:scale(1.15)}
input[type=range]::-moz-range-track{height:6px;border-radius:999px;background:color-mix(in srgb,var(--mut) 28%,transparent)}
input[type=range]::-moz-range-progress{height:6px;border-radius:999px;background:var(--acc2)}
input[type=range]::-moz-range-thumb{width:24px;height:24px;border:0;border-radius:50%;background:#fff;box-shadow:0 2px 8px rgba(0,0,0,.4)}
input[type=range]:focus-visible{outline:none}
input[type=range]:focus-visible::-webkit-slider-thumb{box-shadow:var(--ring),0 2px 8px rgba(0,0,0,.4)}
/* motion: pages rise in once when they change (not on the 3 s refresh), controls respond */
@keyframes rise{from{opacity:0;transform:translateY(12px) scale(.985)}to{opacity:1;transform:none}}
@keyframes fadein{from{opacity:0}to{opacity:1}}
@keyframes pop{from{opacity:0;transform:translateY(8px) scale(.96)}to{opacity:1;transform:none}}
#main.enter{animation:fadein .16s ease-out both}
.overlay{animation:fadein .16s ease-out}.modal{animation:pop .2s cubic-bezier(.2,.85,.3,1)}
.side{transition:width .24s cubic-bezier(.2,.8,.2,1)}
.btn,.sidenav button,.bnav button,.sidefoot .sfb,.seg button,.trw{transition:background .16s ease,color .16s ease,border-color .16s ease,box-shadow .16s ease}
.btn:active,.trw:active,.seg button:active{transform:scale(.98)}
.stat2,.speedc,.sessc,.agentc{transition:border-color .18s ease,box-shadow .18s ease}
.seg button.on{transition:background .25s ease,box-shadow .25s ease}
input[type=checkbox],input[type=checkbox]::after{transition:background .25s ease,transform .25s cubic-bezier(.3,1.3,.5,1)}
@media(prefers-reduced-motion:reduce){*,*::before,*::after{animation-duration:.01ms!important;animation-delay:0s!important;transition-duration:.01ms!important}}

.setbody>.card::before,.setbody.sep>.card::before{display:none}
.setbody label.f:not(:has(.hint))>span:first-child{grid-row:1 / span 2;align-self:center}

/* v5.1: framed sections, smaller iOS switches in the theme colour, compact tunnel page */
.setbody.sep>.card{background:rgba(255,255,255,.04);border:1px solid var(--gl);border-radius:calc(var(--r) - 2px)}
html[data-theme=light] .setbody.sep>.card{background:rgba(255,255,255,.5)}
.setbody.sep>.card .f:not(label){border:1px solid var(--line);border-radius:calc(var(--r) - 6px);padding:var(--s3);margin-top:var(--s3);background:rgba(255,255,255,.03)}
.setbody.sep>.card label.f{border:1px solid var(--line);border-radius:calc(var(--r) - 6px);padding:var(--s3);margin-top:var(--s3);background:rgba(255,255,255,.03)}
input[type=checkbox]{width:38px;height:22px}
input[type=checkbox]::after{top:2px;inset-inline-start:2px;width:18px;height:18px}
input[type=checkbox]:checked{background:var(--acc)}
input[type=checkbox]:checked::after{transform:translateX(16px)}
html[dir=rtl] input[type=checkbox]:checked::after{transform:translateX(-16px)}
.tpage{max-width:1240px;margin-inline:auto;width:100%}
.pc{padding:20px}
.stat2 .chartwrap,.sessc .chartwrap{margin:auto -20px -20px}
.stat2 .bigv .n{font-size:30px}
.stat2 .mchart{height:52px}
.sessc .mchart{height:72px}
.sessc .bigv .n{font-size:36px}
.speedc .dchart{height:150px}
@media(max-width:639px){.pc{padding:var(--s3)}.stat2 .chartwrap,.sessc .chartwrap{margin:auto calc(-1*var(--s3)) calc(-1*var(--s3))}}

.setbody.sep>.card .f:not(label),.setbody.sep>.card label.f{border:1px solid rgba(255,255,255,.16);box-shadow:inset 0 1px 0 rgba(255,255,255,.06)}
html[data-theme=light] .setbody.sep>.card .f:not(label),html[data-theme=light] .setbody.sep>.card label.f{border-color:rgba(30,45,90,.16)}
.setbody.sep>.card label.f:last-child,.setbody.sep>.card label.f{border-bottom:1px solid rgba(255,255,255,.16)}
html[data-theme=light] .setbody.sep>.card label.f{border-bottom-color:rgba(30,45,90,.16)}

/* v5.2: calmer dark glass, chart tooltips, tidier rows */
:root{--gl:rgba(255,255,255,.09)}
.card,.pc,.setwrap,.modal{box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.10);backdrop-filter:blur(var(--ubc,28px)) saturate(140%);-webkit-backdrop-filter:blur(var(--ubc,28px)) saturate(140%)}
html[data-theme=light] .card,html[data-theme=light] .pc,html[data-theme=light] .setwrap{box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,.9)}
#bg i{opacity:.26}
html[data-theme=light] #bg i{opacity:.34}
.side,.tb,.bnav{background:rgba(8,10,20,.80);backdrop-filter:blur(var(--ub,28px)) saturate(140%);-webkit-backdrop-filter:blur(var(--ub,28px)) saturate(140%)}
html[data-theme=light] .side,html[data-theme=light] .tb,html[data-theme=light] .bnav{background:rgba(255,255,255,.72)}
.setbody.sep>.card{background:rgba(255,255,255,.035)}
html[data-theme=light] .setbody.sep>.card{background:rgba(255,255,255,.55)}
.setbody.sep>.card .f:not(label),.setbody.sep>.card label.f{background:rgba(0,0,0,.14);border-color:rgba(255,255,255,.10)}
html[data-theme=light] .setbody.sep>.card .f:not(label),html[data-theme=light] .setbody.sep>.card label.f{background:rgba(255,255,255,.6);border-color:rgba(30,45,90,.14)}
.setbody.sep>.card>.row:first-child{padding-bottom:var(--s3);border-bottom:1px solid var(--line);margin-bottom:var(--s2)}
.setbody.sep>.card .row.prow{padding:var(--s2) 0}
.setbody{max-width:1040px}
/* two fields side by side (bind address + port): label above its box, not a far-apart row */
.setbody .two{display:grid;grid-template-columns:1fr 1fr;gap:var(--s3)}
.setbody .two label.f{display:flex;flex-direction:column;align-items:stretch;gap:6px;border-bottom:0;padding:var(--s2) 0}
.setbody .two label.f>*{grid-column:auto;grid-row:auto}
@media(max-width:639px){.setbody .two{grid-template-columns:1fr}}
/* ---- Chart hover crosshair + tooltip (hoverChart in panel.js) ---- */
.xhair{stroke:var(--tx);opacity:.5;stroke-width:1;stroke-dasharray:3 4;vector-effect:non-scaling-stroke;pointer-events:none}
svg.hv{cursor:crosshair}
.ctip{position:fixed;z-index:60;pointer-events:none;display:none;padding:8px 12px;border-radius:12px;background:rgba(8,10,20,.94);color:#fff;border:1px solid rgba(255,255,255,.14);font-size:12px;line-height:1.5;box-shadow:0 12px 30px -10px #000c;white-space:nowrap}
.ctip .tt{color:#98a2bd;margin-bottom:2px}
.ctip .tl{display:flex;align-items:center;gap:6px;font-variant-numeric:tabular-nums}
.ctip .tdot{width:8px;height:8px;border-radius:50%;background:var(--acc2)}.ctip .tdot.up{background:#98a2bd}

/* ---- Up/down rate indicator swatch (tunnel list rows) ---- */
.sw{display:inline-block;width:14px;height:4px;border-radius:2px;vertical-align:middle;margin-inline-end:6px;background:var(--mut)}
.sw.dn{background:var(--acc2)}
.trw .rates .up,.trw .rates .dn{display:flex;align-items:center;justify-content:flex-end}

.login .rem input[type=checkbox],.rem input[type=checkbox]{width:38px;height:22px;padding:0;margin:0;flex:none}

/* history page */
.availc .abar{display:grid;grid-template-columns:repeat(96,minmax(0,1fr));gap:2px;margin-top:var(--s3)}
.ab{display:block;height:34px;border-radius:4px;background:color-mix(in srgb,var(--mut) 25%,transparent)}
.ab.up{background:var(--ok)}.ab.down{background:var(--bad)}.ab.part{background:var(--warn)}.ab.none{background:color-mix(in srgb,var(--mut) 22%,transparent)}
.legend{display:flex;gap:var(--s3);flex-wrap:wrap;text-transform:none;letter-spacing:0;font-weight:500}
.legend .lg{display:inline-flex;align-items:center;gap:6px;font-size:var(--fs-s)}
.legend .ab{width:12px;height:12px;border-radius:3px}
.frow2{display:flex;justify-content:space-between;margin-top:var(--s2)}
.chartwrap.hist{margin:var(--s2) 0 0}
.stat2 .chartwrap.hist .mchart{height:120px}
.ilist{display:flex;flex-direction:column;margin-top:var(--s2)}
.irow{display:grid;grid-template-columns:minmax(150px,1.2fr) minmax(90px,.7fr) minmax(0,2fr);gap:var(--s3);align-items:center;padding:var(--s3) 0;border-bottom:1px solid var(--line)}
.irow:last-child{border-bottom:0}
.irow.head{color:var(--mut);font-size:var(--fs-s);text-transform:uppercase;letter-spacing:.06em;font-weight:700;padding-top:var(--s2)}
.irow .ic{display:flex;align-items:center;gap:var(--s2)}
@media(max-width:639px){.availc .abar{grid-template-columns:repeat(96,minmax(0,1fr));gap:1px}.availc .ab{border-radius:1px}.irow{grid-template-columns:1fr}.irow.head{display:none}}
/* ---- Speed-test history rows (speedBox() — Tunnels/Diagnose) ---- */
.sprow{display:flex;flex-wrap:wrap;align-items:center;gap:var(--s2) var(--s3);padding:6px 0;border-bottom:1px solid var(--line)}.sprow:last-child{border-bottom:0}.sphist{display:flex;flex-direction:column}
/* ---- Config export/import diff rows (Settings > General) ---- */
.exrow{padding:8px 0;border-bottom:1px solid var(--line)}.exrow:last-of-type{border-bottom:0}.exrow .hint{overflow-wrap:anywhere}
/* ---- Sidebar/bottom-nav hover+active polish (later pass) ---- */
.sidenav button.on,.bnav button.on,html[dir=rtl] .sidenav button.on{box-shadow:none}
.sidenav button,.bnav button{position:relative;transition:background .22s ease,color .22s ease,transform .18s cubic-bezier(.2,.8,.2,1)}
.sidenav button .ico,.bnav button .ico{transition:transform .22s cubic-bezier(.2,.8,.2,1),color .22s ease}
.sidenav button:hover:not(.on){background:var(--btn);color:var(--tx);transform:translateX(3px)}
html[dir=rtl] .sidenav button:hover:not(.on){transform:translateX(-3px)}
.sidenav button:hover .ico,.bnav button:hover .ico{transform:scale(1.12)}
.sidenav button:active,.bnav button:active{transform:scale(.97)}
.sidenav button.on .ico,.bnav button.on .ico{color:var(--acc2)}
#main>.card+.card,#main>.card+.pc,#main>.pc+.pc,#main>.pc+.card{margin-top:var(--s3)}

/* ---- Tunnel colour tags (label/colour picker, Tunnels > Edit) ---- */
.mc-blue{--mc:#3b82f6}.mc-green{--mc:#22c55e}.mc-amber{--mc:#f59e0b}.mc-red{--mc:#ef4444}.mc-purple{--mc:#a855f7}.mc-pink{--mc:#ec4899}.mc-teal{--mc:#14b8a6}.mc-none{--mc:var(--mut)}
.tag.mc{border:1px solid color-mix(in srgb,var(--mc) 55%,transparent);background:color-mix(in srgb,var(--mc) 16%,transparent);color:var(--tx)}
.mc-dot{display:inline-block;width:8px;height:8px;border-radius:50%;background:var(--mc);margin-inline-start:6px}
.swatches{display:flex;gap:var(--s2);flex-wrap:wrap;margin-top:6px}
.swb{width:26px;height:26px;border-radius:50%;border:2px solid transparent;background:var(--mc);cursor:pointer;padding:0;transition:transform .15s ease,border-color .15s ease}
.swb.mc-none{background:transparent;border:2px dashed var(--mut)}.swb:hover{transform:scale(1.12)}.swb.on{border-color:var(--tx);box-shadow:0 0 0 3px color-mix(in srgb,var(--mc) 35%,transparent)}
.tnote{color:var(--mut);font-size:var(--fs-s);white-space:pre-wrap;overflow-wrap:anywhere;max-width:70ch}
textarea{width:100%;resize:vertical;font:inherit;color:var(--tx);background:var(--inp);border:1px solid var(--line);border-radius:12px;padding:10px 12px}
/* ---- Events page filter bar ---- */
.evf{display:flex;flex-wrap:wrap;gap:var(--s2);align-items:center;margin-bottom:var(--s3)}.evf select{width:auto;min-width:150px}.evf input{flex:1 1 180px;min-width:0;width:auto}.evbody .ev:last-child{border-bottom:0}
/* ---- Palette picker modal (Settings > Appearance) ---- */
.modal.pal{max-width:560px}.pal-list{display:flex;flex-direction:column;gap:2px;margin:var(--s2) 0;max-height:50vh;overflow:auto}
.pal-it{display:flex;justify-content:space-between;align-items:center;gap:var(--s3);padding:10px 12px;border:0;border-radius:10px;background:transparent;color:var(--tx);font:inherit;text-align:start;cursor:pointer}
.pal-it.on{background:color-mix(in srgb,var(--acc) 22%,transparent)}
/* ---- Keyboard-shortcuts help (? key) ---- */
kbd{font:600 11px/1 ui-monospace,Menlo,monospace;padding:4px 7px;border-radius:7px;border:1px solid var(--line);background:var(--btn);color:var(--mut)}
.kbrow{display:flex;justify-content:space-between;align-items:center;gap:var(--s3);padding:7px 0;border-bottom:1px solid var(--line)}.kbk{display:flex;gap:4px}
/* ---- Logs page toolbar ---- */
.logbar{display:flex;flex-wrap:wrap;gap:var(--s3);align-items:flex-end}.logbar .f{margin:0;min-width:130px}.logbar .f.grow{flex:1 1 200px}.logbar .logauto{align-self:center;padding-top:18px}
.logcard pre.log{margin:var(--s3) 0 0;height:52vh}
/* ---- Shared page-header / section-title helpers ---- */
h3.sect{margin:var(--s4) 0 var(--s2);font-size:var(--fs-s);letter-spacing:.06em;text-transform:uppercase;color:var(--mut)}
.cardhead{align-items:center;gap:var(--s3);margin-bottom:var(--s2)}
.pgtitle{margin:0;font-size:var(--fs-l);letter-spacing:0;text-transform:none;color:var(--tx)}

/* ══════════════════════════ Phase B: buttons — gradient fill, icon+label layout,
   hover/press motion, loading spinner. Appended last so it wins over the older
   .btn/.btn.pri/.btn.dng redefinitions above (same pattern this file already uses). ══════════════════════════ */
.btn{display:inline-flex;align-items:center;justify-content:center;gap:8px;
  transition:transform .18s cubic-bezier(.2,.8,.2,1),box-shadow .25s ease,filter .2s ease,background-position .5s ease,border-color .2s ease}
.btn .ico{width:16px;height:16px}
@media(hover:hover){.btn:hover{transform:translateY(-1px)}}
.btn:active{transform:translateY(0) scale(.97)}
.btn.pri{background:var(--grad);background-size:170% 170%;background-position:0% 50%;color:#fff;border-color:transparent;
  box-shadow:0 4px 14px -6px color-mix(in srgb,var(--acc) 60%,transparent),inset 0 1px 0 rgba(255,255,255,.25)}
@media(hover:hover){.btn.pri:hover{background-position:100% 50%;filter:brightness(1.05);
  box-shadow:0 8px 22px -8px color-mix(in srgb,var(--acc) 70%,transparent),inset 0 1px 0 rgba(255,255,255,.3)}}
.btn.pri:active{filter:brightness(.97)}
.btn.dng{background:color-mix(in srgb,var(--bad) 12%,transparent);color:var(--bad);border-color:transparent}
@media(hover:hover){.btn.dng:hover{background:color-mix(in srgb,var(--bad) 20%,transparent);box-shadow:0 4px 14px -8px color-mix(in srgb,var(--bad) 45%,transparent)}}
.btn:disabled{opacity:.6;cursor:default;transform:none;filter:none}
.btn .spin{width:14px;height:14px;border-radius:50%;border:2px solid currentColor;border-top-color:transparent;opacity:.8;flex:none;animation:btnspin .7s linear infinite}
@keyframes btnspin{to{transform:rotate(360deg)}}
@media(prefers-reduced-motion:reduce){.btn,.btn.pri{transition:background-color .15s ease,color .15s ease}.btn:hover,.btn.pri:hover{transform:none;filter:none;background-position:0% 50%}.btn .spin{animation-duration:1.6s}}

/* ---- Login page: more breathing room between logo/inputs/checkbox/button, entrance motion ---- */
.login .logo{margin-bottom:28px}
.login .card{padding:36px 32px}
.login label.f{margin:18px 0}
.login .rem{margin:20px 0 10px}
.login .err{margin:8px 0 2px;min-height:1px}
.login .btn.pri{margin-top:16px}
.loginwrap .login{animation:rise .5s cubic-bezier(.2,.8,.2,1) both}
@media(prefers-reduced-motion:reduce){.loginwrap .login{animation:none}}

/* ══════════════════════════ Phase B: "Dynamic Island" notifications (toast() in panel.js).
   #toasts is the fixed top-center stack; .toast resets the old position:fixed (set on
   .toast itself further up this file) back to a normal flex child so stacking works. ══════════════════════════ */
#toasts{position:fixed;top:calc(14px + env(safe-area-inset-top));left:50%;transform:translateX(-50%);
  z-index:50;display:flex;flex-direction:column;align-items:center;gap:8px;pointer-events:none;max-width:92vw}
.toast{position:static;left:auto;bottom:auto;transform:none;pointer-events:auto;
  display:inline-flex;align-items:center;gap:10px;padding:10px 18px;border-radius:999px;max-width:min(92vw,480px);
  background:rgba(14,16,28,.80);color:#fff;border:1px solid rgba(255,255,255,.14);
  box-shadow:0 14px 34px -12px #000c,inset 0 1px 0 rgba(255,255,255,.14);
  backdrop-filter:blur(22px) saturate(180%);-webkit-backdrop-filter:blur(22px) saturate(180%);
  font-size:13px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;
  animation:island-in .45s cubic-bezier(.2,.9,.25,1.3) both}
.toast .ico{width:16px;height:16px;flex:none;color:var(--ok)}
.toast.bad{background:rgba(42,15,20,.84);border-color:rgba(255,120,130,.28)}
.toast.bad .ico{color:var(--bad)}
.toast.out{animation:island-out .32s cubic-bezier(.4,0,1,1) both}
@keyframes island-in{from{opacity:0;transform:scale(.5);filter:blur(2px)}60%{opacity:1;transform:scale(1.03)}to{opacity:1;transform:scale(1);filter:none}}
@keyframes island-out{from{opacity:1;transform:scale(1)}to{opacity:0;transform:scale(.55);filter:blur(2px)}}
@media(prefers-reduced-motion:reduce){.toast{animation:fadein .2s ease both}.toast.out{animation:fadein .2s ease reverse both}}
html[data-theme=light] .toast{background:rgba(255,255,255,.88);color:var(--tx);border-color:rgba(20,30,70,.12);box-shadow:0 10px 26px -14px rgba(30,45,100,.35),inset 0 1px 0 #fff}
html[data-theme=light] .toast.bad{background:rgba(255,235,235,.94);border-color:rgba(220,60,70,.25)}
@media(max-width:420px){.toast{font-size:12px;padding:9px 14px}}

/* ══════════════════════════ Phase B: skeleton loaders (skel()/skelOverview()/skelHistory()
   in panel.js) — shimmering placeholders shown only while a page's first/range-changing
   fetch is in flight, never during the quiet background refresh. ══════════════════════════ */
.skel{position:relative;overflow:hidden;background:color-mix(in srgb,var(--mut) 12%,transparent);min-height:92px;box-shadow:none}
.skel.tall{min-height:150px}
.skelchip{width:140px;height:34px;border-radius:999px;min-height:0}
.skel::after{content:"";position:absolute;inset:0;background:linear-gradient(100deg,transparent 30%,color-mix(in srgb,var(--tx) 10%,transparent) 50%,transparent 70%);transform:translateX(-100%);animation:skelshine 1.6s ease-in-out infinite}
@keyframes skelshine{to{transform:translateX(100%)}}
@media(prefers-reduced-motion:reduce){.skel::after{animation:none;opacity:.5}}

/* ══════════════════════════ Phase B: frame + margins on large screens ══════════════════════════
   .app and .wrap (both used on EVERY page — the shell and every <main class="wrap">) were
   max-width:none, so the whole panel stretched edge-to-edge on wide/ultrawide monitors.
   Capping and centering both — at two different widths — gives a visible frame around the
   app and a bit of extra breathing room around content specifically, while being a pure
   max-width (never forces anything on narrower/responsive screens; a no-op below the cap). */
.app{max-width:1760px;margin-inline:auto}
main.wrap{max-width:1480px;margin-inline:auto;width:100%}

/* ══════════════════════════ Phase B: Liquid Glass v2 — stronger blur/saturation, a bright
   gradient rim (top-lit edge, the signature iOS/visionOS glass cue), a sheen overlay now
   shared by every glass surface (.card/.pc/.modal/.setwrap, not just .card), and livelier
   hover. Applied once here so it reaches every page that uses these shared classes. ══════════════════════════ */
.card,.pc,.modal,.setwrap{
  position:relative;border:1px solid transparent;
  background:linear-gradient(160deg,var(--g1),var(--g2)) padding-box,
    linear-gradient(180deg,rgba(255,255,255,.55),rgba(255,255,255,.07) 40%,rgba(255,255,255,0) 100%) border-box;
  backdrop-filter:blur(var(--ubc,30px)) saturate(190%) contrast(1.04);
  -webkit-backdrop-filter:blur(var(--ubc,30px)) saturate(190%) contrast(1.04);
}
/* Confirmed via devtools (the user inspected the matched rule directly) that the
   border-box gradient-rim trick above still shows through as an uneven blotch on
   a near-white light-theme card — reverting the *value* (previous commit) wasn't
   enough because some other declaration kept re-winning the cascade. Per the
   user's explicit request: force it with !important so nothing — present or
   added later — can reintroduce a background or box-shadow on these surfaces in
   light theme. Flat, bordered, shadowless; the rim/sheen trick stays dark-only. */
html[data-theme=light] .card,html[data-theme=light] .pc,html[data-theme=light] .modal,html[data-theme=light] .setwrap{
  background:var(--g2) !important;
  box-shadow:none !important;
  border-color:var(--gl) !important;
}
/* The rule above is broad enough to also match .card elements that were already
   meant to be background:none (transparent, no card chrome of their own) — the
   per-section cards inside a Settings tab (.setbody>.card: "Restart all tunnels",
   "Backup", "Export/import", ...). Those must stay transparent so only .setwrap's
   own background shows through, in every theme; restate it with matching
   specificity+!important so it wins back from the rule above in light theme. */
html[data-theme=light] .setbody>.card{background:none !important;box-shadow:none !important}
.side,.tb,.bnav{backdrop-filter:blur(min(var(--ub,14px),20px)) saturate(145%);-webkit-backdrop-filter:blur(min(var(--ub,14px),20px)) saturate(145%)}
.card,.pc{transition:border-color .18s ease,box-shadow .18s ease}
/* secondary buttons get the same gradient-rim glass treatment as cards */
.btn:not(.pri):not(.dng){
  border:1px solid transparent;
  background:linear-gradient(160deg,var(--btn),var(--btn)) padding-box,linear-gradient(180deg,rgba(255,255,255,.35),rgba(255,255,255,0) 60%) border-box;
}
@media(hover:hover){.btn:not(.pri):not(.dng):hover{
  background:linear-gradient(160deg,color-mix(in srgb,var(--acc) 12%,var(--btn)),var(--btn)) padding-box,linear-gradient(180deg,rgba(255,255,255,.5),rgba(255,255,255,0) 60%) border-box;
  box-shadow:0 6px 16px -10px color-mix(in srgb,var(--acc) 35%,transparent)}}
@media(prefers-reduced-motion:reduce){.card,.pc{transition:none}.card:hover,.pc:hover{transform:none}}
/* responsive: the frame/margins above are pure max-width and never fight the existing
   <999px/<639px sidebar-collapse and bottom-nav breakpoints already in this file */
@media(max-width:999px){.app{max-width:none}}

/* ══════════════════════════ Phase B round 2: consistent spacing, centered content,
   select chevrons, and a real (Apple "Liquid Glass") refraction material. Applied via
   shared classes (main.wrap, .setbody, .v-diagnose/.v-health, select, .btn.pri, .side,
   .tb, .bnav, .modal, .login .card) so every page picks it up, not just one. ══════════════════════════ */

/* ---- 1) Consistent vertical rhythm between every top-level block on every page.
   Previously, spacing only came from a handful of specific adjacent-sibling rules
   (e.g. "a .pc right after a .card/.pc"), which missed cases like a .pc right after
   a .duo (see History: the incidents card used to touch the row above it). A single
   rule on every child-after-a-child of main.wrap covers every page uniformly;
   margin collapsing means it never doubles up with a block's own margin-top. ---- */
main.wrap>*+*{margin-top:var(--s4)}

/* ---- 2) Two places capped their width without centering inside the (now centered)
   frame, so their content hugged the left edge instead of sitting in the middle:
   Diagnose/Health's long-form content, and the Settings tab body. ---- */
.v-diagnose>.card,.v-health>.card,.v-diagnose>.stack,.v-health>.stack{margin-inline:auto}
.setbody{margin-inline:auto}

/* ---- 3) Select chevron: native arrows sat flush against the edge with no inset.
   A custom inline chevron with real padding, mirrored for RTL and both themes. ---- */
select{appearance:none;-webkit-appearance:none;padding-inline-end:36px;
  background-repeat:no-repeat;background-position:right 13px center;background-size:15px;
  background-image:url("data:image/svg+xml,%3csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%238f9ab2' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3e%3cpath d='M6 9l6 6 6-6'/%3e%3c/svg%3e")}
[dir=rtl] select{background-position:13px center}
/* html[data-theme=light] input,select{background:var(--inp)} earlier in this file
   has the same specificity as a bare "select{...}" and comes first, so its shorthand
   background: reset background-repeat back to the default "repeat" in light theme
   only — that's why the chevron tiled across the whole width instead of showing once.
   Repeating repeat/position/size here too (not just the image) matches that rule's
   specificity and wins on source order, fixing it for light theme specifically. */
html[data-theme=light] select{
  background-repeat:no-repeat;background-position:right 13px center;background-size:15px;
  background-image:url("data:image/svg+xml,%3csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24' fill='none' stroke='%2356608a' stroke-width='2' stroke-linecap='round' stroke-linejoin='round'%3e%3cpath d='M6 9l6 6 6-6'/%3e%3c/svg%3e")
}
html[dir=rtl][data-theme=light] select{background-position:13px center}

/* ---- 4) Real Liquid Glass material: a subtle SVG refraction (feDisplacementMap,
   defined inline in index.html as #liquid-glass, no CDN/external asset) layered
   into backdrop-filter, plus a multi-layer box-shadow stack for the bright/dark
   edge reflections real glass has. Scoped to small, finite-count, NOT-continuously-
   repainted surfaces — primary buttons, dialogs, the login card — not the sidebar/
   topbar/bottom-nav (those are sticky and repaint on every scroll frame; stacking
   an SVG displacement filter on them is a real jank risk) and not bulk content
   cards (dozens on screen at once). This matches how Apple actually uses the
   material too: controls, not scrolling lists. @supports keeps every browser that
   can't parse an SVG-filter reference in backdrop-filter on the plain blur/shadow
   it already had — never a hard failure. */
/* Clean calibrated depth & elevation shadows (removed heavy SVG displacement & muddy 9-layer inset bevels) */
.sr-filters{position:absolute;overflow:hidden}
.modal,.login .card{
  box-shadow:0 24px 64px -18px rgba(0,0,0,.72),0 2px 10px rgba(0,0,0,.35),inset 0 1px 0 rgba(255,255,255,.14);
}
html[data-theme=light] .modal,html[data-theme=light] .login .card{
  box-shadow:0 24px 56px -18px rgba(20,30,80,.24),0 2px 8px rgba(20,30,80,.08),inset 0 1px 0 rgba(255,255,255,.95);
}

/* ---- 5) Button-row gaps were tighter than the rest of the new spacing scale. ---- */
.row{gap:10px}
.row.acts{gap:10px}

/* ---- 6) A status pill (e.g. "SOCKS5 not listening") sitting alone on its own line
   (a lone block-level div, no inline siblings to shrink-wrap against) was stretching
   to the full width of its card instead of hugging its text. Force content sizing
   explicitly instead of relying on inline-block's default, which some layout
   contexts override. ---- */
.pill{width:fit-content;max-width:100%}

/* ---- 7) Primary buttons: a fixed navy-blue → purple gradient (not the user-tunable
   palette var(--grad), which stays untouched for the sidebar/nav/logo that already
   use it) — plus a "water" wave that rises inside the button on hover, brightening
   and shifting toward light blue. ---- */
.btn.pri{
  background:linear-gradient(135deg,color-mix(in srgb,var(--pa,#6366f1) 65%,#1e1b4b) 0%,var(--pa,#6366f1) 55%,var(--pb,#a78bfa) 100%);
  color:#fff;border:1px solid rgba(255,255,255,.14);
}
.btn>.ico,.btn>span,.btn>.spin{position:relative;z-index:1}
@media(hover:hover){
  .btn.pri:hover{
    filter:brightness(1.07);
    box-shadow:0 6px 20px -6px color-mix(in srgb,var(--pa,#6366f1) 65%,transparent),inset 0 1px 0 rgba(255,255,255,.28);
  }
}

/* ---- 8) Same "missing spacing between a block's own children" issue as #1, one
   level deeper: every Settings card is a title + hint + input/button row, stacked
   with no margin between them at all (title→hint only had the hint's own 3px, and
   hint→row had nothing). Settings is the one page whose sections aren't built from
   main.wrap's direct children (each tab's fields live inside .setbody>.card), so
   the #1 fix doesn't reach them — same fix, one level deeper, covers every tab
   (General/Appearance/Web Panel/Peer Sync/Telegram/Security/Update alike). ---- */
.setbody>.card>*+*{margin-top:var(--s3)}

/* ══════════════════════════ 9) Whole-theme recolour: navy-blue → purple, pastel,
   minimal. --acc/--grad/--grad2/--c1-4 are set by JS (applyUI(), from PAL.default
   in panel.js — already updated there to this same indigo/violet family) and
   JS always wins over any CSS :root value for those specific vars (inline style
   beats a stylesheet rule), so only the vars JS does NOT touch are overridden
   here: --acc2 (not palette-driven) and the status colours, softened toward the
   same family without losing which is ok/warn/bad. "Minimal": the background
   grid and blobs are toned down so the glass panels read as the main focus. ══════════════════════════ */
:root{--acc2:#b9b0f7;--ok:#7fe0b3;--warn:#f0c674;--bad:#f28b98}
html[data-theme=light]{--acc2:#7c6fe0}
#bg::after{opacity:calc(.6*var(--ugrid,1))}   /* Show grid switch (applyUI sets --ugrid to 1 or 0) */
#bg i{opacity:.22}
html[data-theme=light] #bg i{opacity:.14}

/* ══ 10) Light theme: page/card/input backgrounds had all converged to nearly the
   same pale blue-grey, so inputs/selects and cards were hard to tell apart.
   Pull them apart: cards stay bright/elevated, inputs get a visibly recessed
   (slightly deeper-tinted) fill plus a subtle inset shadow, and secondary buttons
   get a touch more fill + a real border so they read as buttons at a glance. ══ */
html[data-theme=light]{--inp:#e4e9f4}
html[data-theme=light] input,html[data-theme=light] select,html[data-theme=light] textarea{
  box-shadow:inset 0 1px 3px rgba(30,45,100,.10);
}
html[data-theme=light] .btn:not(.pri):not(.dng){
  background:linear-gradient(160deg,rgba(30,45,110,.10),rgba(30,45,110,.05)) padding-box,
    linear-gradient(180deg,rgba(255,255,255,.8),rgba(255,255,255,0) 60%) border-box;
  border-color:rgba(20,30,70,.16);color:var(--tx);
}

/* ══ 11) The diagonal "sheen" overlay (.card::before etc., a corner-to-corner white
   gradient blended with mix-blend-mode:overlay) reads as a subtle light-catching
   glint on the dark theme it was tuned on, but overlay-blending extra white onto an
   already near-white light-theme card produces a visible uneven bright patch/blotch
   instead — exactly the "background colour differs across the card" bug. Minimal
   + correct fix: the sheen simply doesn't apply in light theme. ══ */
html[data-theme=light] .card::before,html[data-theme=light] .pc::before,
html[data-theme=light] .modal::before,html[data-theme=light] .setwrap::before{
  display:none;
}

/* ══ 12) Update tab: the version box (.verbox, panel version / core commit rows)
   had been stripped to padding:0/background:none for the plain-rows settings
   look, so text ran flush to the surrounding card's edges. Give it its own small
   inset "well" (same look as .subcard elsewhere) with real padding on every side.
   Also: an indeterminate progress bar (.uprogress, shown only while an update is
   actually running) and the "Update now" button now shows a spinner while busy. ══ */
.verbox{background:rgba(0,0,0,.16);border:1px solid var(--gl);border-radius:calc(var(--r) - 6px);padding:var(--s2) var(--s3)}
html[data-theme=light] .verbox{background:rgba(20,30,70,.05)}
.verbox .vrow{padding:var(--s2) 0}
.uprogress{height:4px;border-radius:999px;overflow:hidden;margin:var(--s2) 0;background:color-mix(in srgb,var(--mut) 20%,transparent)}
.uprogress.hide{display:none}
.uprogress::after{content:"";display:block;height:100%;width:40%;border-radius:999px;background:var(--grad);animation:uprog 1.3s ease-in-out infinite}
@keyframes uprog{0%{transform:translateX(-120%)}100%{transform:translateX(350%)}}
@media(prefers-reduced-motion:reduce){.uprogress::after{animation:none;width:100%}}

/* ══ 13) "Shine": --ush (0..1.5, set by applyUI from the Appearance card) scales every white
   highlight on the boxes - the diagonal sheen, the inset top edge and the hover border - so one
   control dims or removes them. Last layer on purpose: it wins over the earlier rules. ══ */
.card::before,.pc::before,.setwrap::before,.modal::before{opacity:var(--ush,1)}
.card,.pc,.setwrap,.modal{box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,calc(.18*var(--ush,1)))}
html[data-theme=light] .card,html[data-theme=light] .pc,html[data-theme=light] .setwrap,html[data-theme=light] .modal{
  box-shadow:var(--shadow),inset 0 1px 0 rgba(255,255,255,calc(.9*var(--ush,1)));
}
.grid .card:hover,.stat2:hover,.speedc:hover,.sessc:hover{border-color:rgba(255,255,255,calc(.26*var(--ush,1)))}
html[data-theme=light] .grid .card:hover,html[data-theme=light] .stat2:hover,html[data-theme=light] .speedc:hover,html[data-theme=light] .sessc:hover{border-color:var(--line)}
/* the bright 1px top rim (the border-box gradient of "Liquid Glass v2") belongs to the shine too */
.card,.pc,.modal,.setwrap{
  background:linear-gradient(160deg,var(--g1),var(--g2)) padding-box,
    linear-gradient(180deg,rgba(255,255,255,calc(.06 + .49*var(--ush,1))),rgba(255,255,255,calc(.04 + .03*var(--ush,1))) 40%,rgba(255,255,255,0) 100%) border-box;
}

/* ══ 14) The palette drives the primary buttons and accent text (they used a fixed navy-purple
   gradient and a fixed accent): --pa/--pb/--acc2 are set by applyUI from the chosen palette. ══ */
.btn.pri{
  background:linear-gradient(135deg,color-mix(in srgb,var(--pa,#6366f1) 55%,#0b1030) 0%,var(--pa,#6366f1) 55%,var(--pb,#a78bfa) 100%);
  background-size:160% 160%;background-position:0% 40%;
  box-shadow:0 2px 10px -4px color-mix(in srgb,var(--pa,#6366f1) 60%,transparent);
}
.btn.pri::after{
  background:radial-gradient(ellipse at center,color-mix(in srgb,var(--pb,#93c5fd) 60%,transparent) 0%,color-mix(in srgb,var(--pa,#60a5fa) 35%,transparent) 45%,transparent 72%);
}
@media(hover:hover){
  .btn.pri:hover{
    background:linear-gradient(135deg,var(--pa,#4338ca) 0%,var(--pb,#818cf8) 55%,color-mix(in srgb,var(--pb,#c4b5fd) 60%,#fff) 100%);
    background-position:100% 60%;filter:brightness(1.08) saturate(1.1);
  }
}

/* "Animate background" switch: `#bg .b1{animation:...}` (specificity 1,1,0) resets the play state that
   `#bg i{animation-play-state:var(--uplay)}` (1,0,1) sets, so the switch did nothing. Same specificity as
   the blobs, later in the file: */
#bg .b1,#bg .b2,#bg .b3,#bg .b4{animation-play-state:var(--uplay,running)}
.copyghost{position:fixed;top:0;inset-inline-start:0;width:1px;height:1px;opacity:0;pointer-events:none}   /* off-screen textarea for the copy fallback */

/* ══ 15) Logo mark: the white glyph (PNG, alpha only) used as a CSS mask, so it takes the palette gradient
   and shows on dark AND light themes. Data URI: no extra request, CSP img-src allows data:. ══ */
:root{--logo-mark:url("data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAIAAAACACAYAAADDPmHLAAAAAXNSR0IArs4c6QAAAHhlWElmTU0AKgAAAAgABAEaAAUAAAABAAAAPgEbAAUAAAABAAAARgEoAAMAAAABAAIAAIdpAAQAAAABAAAATgAAAAAAAAEsAAAAAQAAASwAAAABAAOgAQADAAAAAQABAACgAgAEAAAAAQAAAICgAwAEAAAAAQAAAIAAAAAAHeJAawAAAAlwSFlzAAAuIwAALiMBeKU/dgAACAFJREFUeAHtnVuIVVUYx52MTO1m2UVDUtPMW5phd8KysgsRZQa91ENBmhZEEJZRDxrRYw8ZEd20IAsyykjL6iEhxLTI0lLTyRQvaWpp3pt+fxrzDHPG2Wuf21pn/h/8OTPnfGvttX7ft/fZ67JnOnWymYAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJmIAJJEOgIZmWlrmhTU1NXajy+DJXW6y6ww0NDfuKfRDDe3WfAAS6K6AHo1FoOBqAeqJTkZKg0raWA9xCEuyv9IHy1F+NMyBPu0oqQ9CPo4Kr0AR0AxqIOqNamdoTpdVVAhD4E6B8J5qMlAAxXOEO0Y5orW4SgODfCOVn0JXR0o6wYcknAIHvAdcZ6EFUy8t8hOFtv0lJJwDBv5guvoZGtt9VexQjkGwCEPyb6NAsdGaxjvm9bASSTACCfwfdm426Z+umvdoiEO3wpK0GE3wN6xz8tgAFvp9UAhD8IQ5+YITbcU8mAQi+LvdvoLPb6ZM/DiCQ0j2AxvijA/pWzHUDby5Dy9FmtBeFmiZ2rkP3hha0f04CnP2j0T6U1z6h4Hh0es4mtChGPQ8ENGQ1vlqPiNKivwIAT19TM1CehZsfKTeVhZh5ZaavKee6sOgTAMq63F6fg/Ycykwh+NtylO0wRVJIgIeJRujN6suUmUzwD3eYSObsaCjYnIfJV4zL/yBKatwfYnNx1pnv4GegFnUC0P7bUcgNVCP+kwh+1EuwtDEaizYBOPu1ln9rIKlpBH9LYJkO7R5tAhCVXmhEQHSW4vtegL9dIRBzAgylfdq3l9Ve5ew/mNXZfv8RiDkBNO+f1fbgOD+rs/2OEog5AQYcbWa7P63GY327XnZoRSDmBAjZ6LHSw75Wsc30RswJEPL9vzVTb+3UikDMCRCywTPKhy5a0Y7wjZgTICSo3arM9sSA4+3G90CAf1VdY06AnQEkegf4lsM15Hh/xXx/EnMChMzoDWHmsJpLtCETVFHfn8ScABraZbX+OF6Q1bkUPxJNo5OQ5xDWlHK8SpeNOQF+oPNNGQHo7NdW8WrYOA6ip4uz2vdZHe1XQIAz7Qy0BWW1NTieXFBF2X+k/s5oUdYG4bcfDS57Q8pYYbRXAG6cttPPJQF9PR/fhwL887iOp5CeOs5qK3GM+isga0dq4sfZE7L5UifmDjSsEo2l3nPQOhRiz1WiLR2mTkj3Rn+EEMf3G1SW3b9HQFNfFzQPhdgBnPXwqq0UAkB8JYR6s+9CXkNu1NpsIvV0RW831xvy8hnOMfyBijb7lsQHQByB9oaQb/ZdymtJZyDl+6FPm+sLfQndzZREPGrSSMi/Hkq/2X8nr0+goK8E/LuhiWgjymOfUyhkLaMmXJM5KDB1Jm7LE4nmMr/wOh1dgoquG/C+vueHocfRcpTX9ATTZanATeY7CqiTgDqzRLDaKr4OrUKbkJ4N7ILOQppJ1FCy1Cnl5xnCTqWeJCylBNCcxRx0V8RkF9G2cSTA3xG3sUXTkkkAtZqrgO7sF6KQxRgVrYZt5CBjCH5SEz/RzgQWixhw9Zzf3aix2Oc1fG8Hx74nteDXkFdph+ZKoKHhWhSDbacRY0vrkUsHEwD6ILSsxhmgJLwiuPEuUB4CwO+J3qlREmiCqF95euJachMgCA1IkzabUDVsFweZhjR8tMVCgID0RVo32IMqYYeo9F00PJY+ux1FCBCgi9BLKGQzCe5tmpaYZ6OQfQBFWhbnW0nNA4QgJGB6ungcug1pavZclNW0IfVbNA99zPCukde6tLpNgMJokQw9+H0gGtL8qqnf01BXpOcPdqHfkSZxVqBVBF2/22IlQFC1P++8WraP42uRKuTKUsvm1texAX8f2op0R35KNXvH8bRyOAnpPmM+SuGPbVUTUWWPBXDd8W9GR2wFP9yPKr0rWIGfgBajQnuksj127f8TgLrG/R8U0i/4eSU/P4m0tFs2o74+aArSLqNipo0nQ8t2QFfUNgFAZ9kpvBu/BehRpD8zG/QVgX93pPUGTTAp2TTf3559hUNyk0NJjQIArL8a8jUK2fCpp4t+Q7rDX41+RVpV1D9z1Lq9nvTVaECjgr5Im0I0YtANZuh3+1OMHp6lXDKWTAIQ/M5Q/QjdHDFd7TC6liRYHHEbWzQtpf0AE2l5zMEXWF1JZpKsJ+mXFCyJBADoYGBOTwEobRyFnk6krVH8Z81jsiL42qS5AI05pmN8H17KV8GS+JrVskUpXAH+oclvovUtmx7tb7rBfAz9FG0LU2wYV4Je6AWkIV6MdpBGzUIaQdgqRQDAGp+/hfI8Lkaxspv2CXyIrqlUn11vEQIAH4leROVa96eqINPsn/YJXF2kecm8lcw8QFtECYDW/bXmPwFdjio5BNPS8VL0PprLTd5aXpO25BOgkD7JoFm8MWgs0nBMs3khf9MP9xZ2kN82oO/Ql+gLtILAa3axLqyuEqAwIiSDAt8XaQ7hQtQf9UGa8u3eLI2CFEzN4O1GfyKNNhrRz0ibQ9YRcH1Wl1a3CXCsaJEcmuPXwo36rwQ4QJB1tttMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMwARMIF4C/wKtA3wCNGuqfQAAAABJRU5ErkJggg==")}
.lmark{display:inline-block;flex:none;width:34px;height:34px;background:var(--grad);-webkit-mask:var(--logo-mark) center/contain no-repeat;mask:var(--logo-mark) center/contain no-repeat}
.side .brand .lmark{margin-inline-end:10px}
.app.collapsed .side .brand .lmark{margin-inline-end:0}
.login .logo{display:flex;flex-direction:column;align-items:center;gap:10px}
.lmark-lg{width:88px;height:88px}
@media(max-width:999px){.side .brand .lmark{margin-inline-end:0}}

/* ══ 16) NeoTunnel-inspired UI polish & Integrated Bridge UX ══
   Tabular numerals, RTL isolation, selectable connection-mode choice cards,
   progressive-disclosure <details class="adv"> accordions, unified Bridge
   status & verification chips, mobile Settings picker, and mobile bottom-sheet modals. */
[hidden]{display:none!important}
select{appearance:none!important;-webkit-appearance:none!important;-moz-appearance:none!important}
.bigv .n,.kv .v,.kvr b,.rates,.mono,.cstats{font-variant-numeric:tabular-nums}
.kv .v,.kvr b{white-space:nowrap}
.ltr{direction:ltr;unicode-bidi:isolate;display:inline-block}
.dot.off{background:transparent;border:2px solid var(--mut)}
html[data-theme=light] .modal{background:linear-gradient(160deg,rgba(250,252,255,.97),rgba(241,245,254,.96))}

/* Selectable connection-mode cards (Direct / Manual Proxy / Connect via Bridge) */
.choices{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:10px;margin:8px 0 12px;grid-column:1 / -1}
@media(max-width:640px){.choices{grid-template-columns:1fr}}
.choice{display:flex;flex-direction:column;gap:5px;text-align:start;padding:12px 14px;border-radius:calc(var(--r) - 4px);border:1px solid var(--line);background:rgba(255,255,255,.03);color:var(--tx);cursor:pointer;transition:border-color .2s ease,background .2s ease,transform .15s ease;font:inherit}
html[data-theme=light] .choice{background:rgba(20,30,70,.03)}
.choice:hover{border-color:color-mix(in srgb,var(--acc) 45%,var(--line));transform:translateY(-1px)}
.choice.on{border-color:var(--acc);background:color-mix(in srgb,var(--acc) 12%,transparent);box-shadow:0 0 0 1px color-mix(in srgb,var(--acc) 35%,transparent) inset}
.choice .ct{display:flex;align-items:center;gap:8px;font-weight:700;font-size:13.5px}
.choice .cd{font-size:12px;color:var(--mut);line-height:1.45}
.choice.br-feat{border-color:color-mix(in srgb,var(--acc) 38%,var(--line))}

/* Progressive-disclosure Advanced tuning accordion */
details.adv{grid-column:1 / -1;border:1px solid var(--line);border-radius:calc(var(--r) - 4px);padding:10px 14px;background:rgba(0,0,0,.12);margin-top:6px}
html[data-theme=light] details.adv{background:rgba(20,30,70,.035)}
details.adv>summary{display:flex;align-items:center;justify-content:space-between;gap:10px;cursor:pointer;list-style:none;font-weight:600;font-size:13px;color:var(--tx);user-select:none}
details.adv>summary::-webkit-details-marker{display:none}
details.adv>summary .asub{font-weight:400;font-size:12px;color:var(--mut)}
details.adv>summary::after{content:"▾";color:var(--mut);transition:transform .2s ease;margin-inline-start:auto}
details.adv[open]>summary::after{transform:rotate(180deg)}
details.adv[open]>summary{margin-bottom:12px;padding-bottom:8px;border-bottom:1px solid var(--line)}
.adv-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px 14px}
@media(max-width:640px){.adv-grid{grid-template-columns:1fr}}

/* Integrated Bridge card, protocol badges & verification chips */
.br-card{border-color:color-mix(in srgb,var(--acc) 32%,var(--gl))}
.br-kind{display:inline-flex;align-items:center;padding:2px 8px;border-radius:7px;font-size:11px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;background:color-mix(in srgb,var(--acc) 18%,transparent);color:var(--acc2);border:1px solid color-mix(in srgb,var(--acc) 32%,transparent)}
.br-kind:empty{display:none}
.br-checks{display:flex;flex-wrap:wrap;gap:6px;margin:10px 0 4px}
.br-chk{display:inline-flex;align-items:center;gap:5px;padding:3px 9px;border-radius:99px;font-size:11.5px;border:1px solid var(--line);background:rgba(255,255,255,.03)}
.br-chk.ok{border-color:color-mix(in srgb,var(--ok) 45%,transparent);color:var(--ok)}
.br-chk.bad{border-color:color-mix(in srgb,var(--bad) 45%,transparent);color:var(--bad)}
.br-chk.dim{color:var(--mut)}
.br-cta{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding:12px 14px;border-radius:calc(var(--r) - 4px);border:1px dashed color-mix(in srgb,var(--acc) 40%,var(--line));background:color-mix(in srgb,var(--acc) 6%,transparent)}
.br-cfg{width:100%;min-height:150px;resize:vertical;font-size:12px;line-height:1.45;font-family:var(--mono,ui-monospace,monospace)}
.br-file{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-bottom:6px}
.br-row{display:flex;align-items:center;gap:10px;padding:10px 0;border-bottom:1px solid var(--line);flex-wrap:wrap}
.br-row:last-child{border-bottom:0}
.br-note{padding:10px 12px;border-radius:10px;font-size:12.5px;line-height:1.5;border:1px solid var(--line);background:rgba(255,255,255,.03);margin-top:8px}
.br-note.ok{border-color:color-mix(in srgb,var(--ok) 45%,transparent);color:var(--ok)}
.br-note.warn{border-color:color-mix(in srgb,var(--warn) 45%,transparent);color:var(--warn)}
.br-note.bad{border-color:color-mix(in srgb,var(--bad) 45%,transparent);color:var(--bad)}

/* Dedicated Bridges & Load Balancer page (compact, tabbed IA) */
.br-bar{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap;margin-bottom:2px}
.br-h2{margin:0;font-size:17px;font-weight:700}
.br-tabs{width:fit-content;max-width:100%}
.stack-sm{display:flex;flex-direction:column;gap:8px}
.stack-xs{display:flex;flex-direction:column;gap:4px}

/* Compact 1-row Tunnel Uplink Path strip */
.br-strip{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;padding:12px 16px}
.br-strip-l{display:flex;align-items:center;gap:10px;min-width:0}
.br-strip-l>.ico{width:18px;height:18px;color:var(--acc2);flex:none}

/* Compact VPN Configs list rows */
.br-compact-list{padding:6px 14px;display:flex;flex-direction:column}
.br-item{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 0;border-bottom:1px solid var(--line);flex-wrap:wrap}
.br-item:last-child{border-bottom:0}
.br-item-main{display:flex;flex-direction:column;gap:5px;min-width:0;flex:1 1 320px}
.br-item-id{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.br-item-sub{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.br-item-sub .br-checks{margin:0}
.br-item-right{display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.br-item-acts{gap:5px}
.br-inlb-pill{display:inline-flex;align-items:center;gap:6px;padding:4px 9px;border-radius:99px;border:1px solid var(--line);background:rgba(255,255,255,.03);font-size:12px;cursor:pointer;white-space:nowrap}
html[data-theme=light] .br-inlb-pill{background:rgba(20,30,70,.035)}
.br-err-inline{font-size:11.5px;color:var(--bad)}

/* Load Balancer visual 3-step routing flow + 2-column layout */
.br-flow{display:grid;grid-template-columns:1fr auto 1.15fr auto 1fr;gap:10px;align-items:center;padding:12px 16px}
@media(max-width:760px){.br-flow{grid-template-columns:1fr;text-align:start}.br-farrow{transform:rotate(90deg);justify-self:center}}
.br-fnode{display:flex;flex-direction:column;gap:5px;padding:10px 12px;border-radius:12px;border:1px solid var(--line);background:rgba(255,255,255,.025)}
html[data-theme=light] .br-fnode{background:rgba(20,30,70,.03)}
.br-fnode-mid{border-color:color-mix(in srgb,var(--acc) 45%,var(--line));background:color-mix(in srgb,var(--acc) 8%,transparent)}
.br-fchips{display:flex;flex-wrap:wrap;gap:6px}
.br-farrow{color:var(--acc2);font-size:16px;font-weight:700}
.br-lb-2col{display:grid;grid-template-columns:minmax(0,1fr) minmax(0,1.15fr);gap:14px;align-items:start}
@media(max-width:860px){.br-lb-2col{grid-template-columns:1fr}}
.br-tun-pills{display:flex;flex-wrap:wrap;gap:8px}
.br-tun-chip{display:inline-flex;align-items:center;gap:8px;padding:7px 11px;border-radius:11px;border:1px solid var(--line);background:rgba(255,255,255,.03);cursor:pointer;font-size:12.5px}
.br-tun-chip.on{border-color:var(--acc);background:color-mix(in srgb,var(--acc) 14%,transparent)}
.br-prow{display:flex;align-items:center;gap:8px;padding:6px 8px;border-radius:10px;border:1px solid var(--line);font-size:12.5px}

/* Multi-config batch import queue */
.br-cfg-sm{min-height:78px}
.br-qlist{display:flex;flex-direction:column;gap:6px;max-height:190px;overflow:auto}
.br-qrow{display:flex;align-items:center;gap:6px;padding:6px 8px;border-radius:10px;border:1px solid var(--line);background:rgba(255,255,255,.025);flex-wrap:wrap}
.br-qin{width:115px;padding:4px 7px;font-size:12px}
.br-qep{font-size:11.5px;flex:1;min-width:90px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.br-qlbl{display:inline-flex;align-items:center;gap:3px;font-size:11.5px;color:var(--mut)}
.br-qnum{width:48px;padding:3px 5px;font-size:12px}
.br-imp-opts{gap:6px;padding-top:4px;border-top:1px solid var(--line)}

/* Monitoring KPIs & live status table */
.br-kpis{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px}
@media(max-width:960px){.br-kpis{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media(max-width:520px){.br-kpis{grid-template-columns:1fr}}
.br-kpi{display:flex;flex-direction:column;gap:4px;padding:12px 14px}
.br-kpi-h{display:flex;align-items:center;gap:7px;color:var(--mut);font-size:12px}
.br-kpi-h .ico{width:15px;height:15px;color:var(--acc2)}
.br-kpi-v{font-size:18px;font-weight:700;color:var(--tx);white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.br-tblwrap{padding:6px 12px;overflow-x:auto}
.br-tbl{width:100%;border-collapse:collapse;font-size:12.5px}
.br-tbl th{text-align:start;color:var(--mut);font-weight:600;font-size:11.5px;padding:8px 8px;border-bottom:1px solid var(--line);white-space:nowrap}
.br-tbl td{padding:9px 8px;border-bottom:1px solid var(--line);vertical-align:middle;white-space:nowrap}
.br-tbl td.ltr{display:table-cell;text-align:start}
.br-tbl tr:last-child td{border-bottom:0}
.br-tbl .br-checks{margin:0}
.br-meter{width:100%;height:6px;border:0;border-radius:99px;overflow:hidden;background:color-mix(in srgb,var(--mut) 20%,transparent);appearance:none;-webkit-appearance:none}
.br-meter-sm{width:64px;display:block;margin-top:4px}
.br-meter::-webkit-progress-bar{background:color-mix(in srgb,var(--mut) 20%,transparent);border-radius:99px}
.br-meter::-webkit-progress-value{background:var(--grad);border-radius:99px}
.br-meter::-moz-progress-bar{background:var(--grad);border-radius:99px}
.br-probes{min-height:84px}
.br-empty{display:flex;flex-direction:column;align-items:center;text-align:center;gap:10px;padding:28px 20px}
.br-empty .ico{width:32px;height:32px;color:var(--acc2)}
.br-empty h3{margin:0}

/* Mobile Settings picker (replaces wide scrolling tab strip on <= 639px) */
.sec-pick{display:none;width:100%;margin-bottom:12px}
@media(max-width:639px){
  .stabs,.setwrap .stabs{display:none}
  .sec-pick{display:block;min-height:44px;font-size:16px;line-height:1.35}
  /* Mobile bottom-sheet modals (NeoTunnel pattern) */
  .overlay{align-items:flex-end;padding:0}
  .modal{width:100%;max-width:none;max-height:92dvh;margin:auto 0 0;border-radius:22px 22px 0 0;padding-bottom:calc(18px + env(safe-area-inset-bottom,0px))}
  .modal::after{content:"";display:block;position:absolute;top:8px;left:50%;transform:translateX(-50%);width:40px;height:4px;border-radius:99px;background:var(--line)}
  .modal input,.modal select,.modal textarea{font-size:16px;min-height:42px}
  .modal .row .btn{min-height:44px;flex:1}
}

/* ══ 17) v1.2.0 Performance, Calibrated Shadows/Glows & Layout Polish ══ */
html,body{overflow-x:clip}
#bg i{opacity:.18;filter:blur(60px)}
html[data-theme=light] #bg i{opacity:.12}
.card,.pc,.setwrap{
  backdrop-filter:blur(min(var(--ubc,14px),20px)) saturate(140%);
  -webkit-backdrop-filter:blur(min(var(--ubc,14px),20px)) saturate(140%);
  border:1px solid rgba(255,255,255,.10);
  background:linear-gradient(165deg,var(--g1),var(--g2));
  box-shadow:0 12px 32px -18px rgba(0,0,0,.62),inset 0 1px 0 rgba(255,255,255,calc(.11*var(--ush,1)));
}
.modal{
  display:flex;flex-direction:column;gap:12px;padding:22px 24px;max-width:600px;max-height:88dvh;overflow-y:auto;
  backdrop-filter:blur(min(var(--ubc,14px),18px)) saturate(145%);
  -webkit-backdrop-filter:blur(min(var(--ubc,14px),18px)) saturate(145%);
  border:1px solid rgba(255,255,255,.14);
  background:linear-gradient(165deg,rgba(20,25,44,.95),rgba(13,16,30,.96));
  box-shadow:0 24px 64px -18px rgba(0,0,0,.74),0 2px 10px rgba(0,0,0,.32),inset 0 1px 0 rgba(255,255,255,.14);
}
html[data-theme=light] .card,html[data-theme=light] .pc,html[data-theme=light] .setwrap{
  background:rgba(255,255,255,.88) !important;
  border:1px solid rgba(20,30,70,.10) !important;
  box-shadow:0 8px 24px -16px rgba(25,40,95,.18),0 1px 2px rgba(20,30,70,.05) !important;
}
html[data-theme=light] .modal{
  background:rgba(255,255,255,.97) !important;
  border:1px solid rgba(20,30,70,.12) !important;
  box-shadow:0 24px 56px -18px rgba(20,30,80,.24),0 2px 8px rgba(20,30,80,.08) !important;
}
html[data-theme=light] .setbody>.card{background:none !important;border:0 !important;box-shadow:none !important}
.grid .card:hover,.card:hover,.pc:hover,.stat2:hover,.speedc:hover,.sessc:hover{transform:none}
.btn.pri{
  background:linear-gradient(135deg,color-mix(in srgb,var(--pa,#6366f1) 70%,#1e1b4b) 0%,var(--pa,#6366f1) 58%,var(--pb,#a78bfa) 100%);
  box-shadow:0 4px 14px -6px color-mix(in srgb,var(--pa,#6366f1) 55%,transparent),inset 0 1px 0 rgba(255,255,255,.22);
  border:1px solid rgba(255,255,255,.14);
}
html[data-theme=light] .btn.pri{
  box-shadow:0 6px 16px -8px color-mix(in srgb,var(--pa,#6366f1) 55%,transparent),inset 0 1px 0 rgba(255,255,255,.32);
  border-color:transparent;
}
.btn.pri::after{display:none !important}
.trw{transition:background .16s ease,border-color .16s ease}
@media(hover:hover){
  .trw:hover{background:color-mix(in srgb,var(--acc) 9%,var(--btn));border-color:color-mix(in srgb,var(--acc) 32%,var(--line))}
  .choice:hover{transform:none;border-color:color-mix(in srgb,var(--acc) 50%,var(--line));background:color-mix(in srgb,var(--acc) 6%,transparent)}
}
.modal h3{margin:0;font-size:17px;line-height:1.3}
.modal .two{gap:10px 14px}
.modal label.f{margin:0}
.modal .fsec{grid-column:1 / -1;margin-top:6px;padding-top:10px;border-top:1px solid var(--line);font-size:12px;font-weight:700;letter-spacing:.04em;text-transform:uppercase;color:var(--mut)}
.modal .fsec:first-child{margin-top:0;padding-top:0;border-top:0}
.modal .seg{display:flex;flex-wrap:wrap;gap:4px;border-radius:14px;width:100%;overflow:visible}
.modal .seg button{flex:1 1 auto;justify-content:center;padding:7px 11px;font-size:12.5px;border-radius:10px}
.clr-row{display:inline-flex;align-items:center;gap:8px;margin-top:8px;cursor:pointer;font-size:12.5px;color:var(--mut);user-select:none}
.clr-row:hover{color:var(--tx)}
.quick-row{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin-top:6px}
.tpage{gap:14px}
.headc{align-items:center;gap:14px}
.headc .acts2{gap:8px;align-items:center}
.br-strip{padding:14px 18px}
.br-strip-l .hint{margin-top:0}
.kvr{padding:9px 0}
.sprow{padding:8px 0}
.choices.c4{grid-template-columns:repeat(2,minmax(0,1fr))}
@media(max-width:640px){.choices.c4{grid-template-columns:1fr}.modal{padding:18px 16px}}
/* === TAILWIND:START (generated by frontend/, do not hand-edit — run `npm run build` in frontend/) === */
*,:after,:before{--tw-border-spacing-x:0;--tw-border-spacing-y:0;--tw-translate-x:0;--tw-translate-y:0;--tw-rotate:0;--tw-skew-x:0;--tw-skew-y:0;--tw-scale-x:1;--tw-scale-y:1;--tw-pan-x: ;--tw-pan-y: ;--tw-pinch-zoom: ;--tw-scroll-snap-strictness:proximity;--tw-gradient-from-position: ;--tw-gradient-via-position: ;--tw-gradient-to-position: ;--tw-ordinal: ;--tw-slashed-zero: ;--tw-numeric-figure: ;--tw-numeric-spacing: ;--tw-numeric-fraction: ;--tw-ring-inset: ;--tw-ring-offset-width:0px;--tw-ring-offset-color:#fff;--tw-ring-color:rgba(59,130,246,.5);--tw-ring-offset-shadow:0 0 #0000;--tw-ring-shadow:0 0 #0000;--tw-shadow:0 0 #0000;--tw-shadow-colored:0 0 #0000;--tw-blur: ;--tw-brightness: ;--tw-contrast: ;--tw-grayscale: ;--tw-hue-rotate: ;--tw-invert: ;--tw-saturate: ;--tw-sepia: ;--tw-drop-shadow: ;--tw-backdrop-blur: ;--tw-backdrop-brightness: ;--tw-backdrop-contrast: ;--tw-backdrop-grayscale: ;--tw-backdrop-hue-rotate: ;--tw-backdrop-invert: ;--tw-backdrop-opacity: ;--tw-backdrop-saturate: ;--tw-backdrop-sepia: ;--tw-contain-size: ;--tw-contain-layout: ;--tw-contain-paint: ;--tw-contain-style: }::backdrop{--tw-border-spacing-x:0;--tw-border-spacing-y:0;--tw-translate-x:0;--tw-translate-y:0;--tw-rotate:0;--tw-skew-x:0;--tw-skew-y:0;--tw-scale-x:1;--tw-scale-y:1;--tw-pan-x: ;--tw-pan-y: ;--tw-pinch-zoom: ;--tw-scroll-snap-strictness:proximity;--tw-gradient-from-position: ;--tw-gradient-via-position: ;--tw-gradient-to-position: ;--tw-ordinal: ;--tw-slashed-zero: ;--tw-numeric-figure: ;--tw-numeric-spacing: ;--tw-numeric-fraction: ;--tw-ring-inset: ;--tw-ring-offset-width:0px;--tw-ring-offset-color:#fff;--tw-ring-color:rgba(59,130,246,.5);--tw-ring-offset-shadow:0 0 #0000;--tw-ring-shadow:0 0 #0000;--tw-shadow:0 0 #0000;--tw-shadow-colored:0 0 #0000;--tw-blur: ;--tw-brightness: ;--tw-contrast: ;--tw-grayscale: ;--tw-hue-rotate: ;--tw-invert: ;--tw-saturate: ;--tw-sepia: ;--tw-drop-shadow: ;--tw-backdrop-blur: ;--tw-backdrop-brightness: ;--tw-backdrop-contrast: ;--tw-backdrop-grayscale: ;--tw-backdrop-hue-rotate: ;--tw-backdrop-invert: ;--tw-backdrop-opacity: ;--tw-backdrop-saturate: ;--tw-backdrop-sepia: ;--tw-contain-size: ;--tw-contain-layout: ;--tw-contain-paint: ;--tw-contain-style: }
/* === TAILWIND:END === */
</style>
</head>
<body>
<div id="bg" aria-hidden="true"><i class="b1"></i><i class="b2"></i><i class="b3"></i><i class="b4"></i></div>
<div id="app"></div>
<script nonce="__NONCE__">
'use strict';
const UIV='__UIV__';
/* ---------- user UI preferences (stored in this browser) ---------- */
const UI_DEF={theme:'dark',pal:'default',blur:14,cblur:14,glass:100,bg:100,anim:true,speed:1,grid:true,radius:16,compact:false,shine:true,shineAmt:70};
let UI=Object.assign({},UI_DEF);
try{const j=JSON.parse(localStorage.getItem('ui')||'null');if(j&&typeof j==='object'){Object.assign(UI,j);if(j.cblur==null&&j.blur!=null)UI.cblur=j.blur}else{const th=localStorage.getItem('theme');if(th==='light'||th==='dark')UI.theme=th}}catch(e){}
/* Colour palettes (Settings > Appearance > Colour palette, and the Ctrl+K palette picker) */
const PAL={
  default:{g:['#6366f1','#a78bfa'],g2:['#818cf8','#c4b5fd'],c:['#2a2d8a','#3b2f8f','#4c1d95','#581c87']},
  pink:{g:['#ff6fae','#a855f7'],g2:['#3b82f6','#7dd3fc'],c:['#1d2a8a','#3a1d7a','#2b1160','#5a1226']},
  ocean:{g:['#38bdf8','#6366f1'],g2:['#06b6d4','#67e8f9'],c:['#0b4f8a','#1d4ed8','#0e7490','#134e4a']},
  emerald:{g:['#34d399','#22c55e'],g2:['#10b981','#6ee7b7'],c:['#065f46','#14532d','#134e4a','#1e3a8a']},
  sunset:{g:['#fb923c','#f43f5e'],g2:['#f97316','#fcd34d'],c:['#7c2d12','#9f1239','#581c87','#78350f']},
  mono:{g:['#94a3b8','#64748b'],g2:['#64748b','#cbd5e1'],c:['#334155','#1e293b','#27272a','#3f3f46']}
};
/* Per-theme glass tint presets (dark/light), combined with the Settings > Appearance glass-opacity slider */
const GLASS={dark:{g1:[24,29,48,.72],g2:[13,16,32,.62]},light:{g1:[240,243,249,.82],g2:[231,235,244,.66]}};
/* Theme resolution + apply: dark/light/auto, palette, blur, glass, radius -> CSS vars */
function effTheme(){return UI.theme==='auto'?((window.matchMedia&&matchMedia('(prefers-color-scheme: light)').matches)?'light':'dark'):UI.theme}
function saveUI(){try{localStorage.setItem('ui',JSON.stringify(UI))}catch(e){}}
function applyUI(){
  const r=document.documentElement,st=r.style,th=effTheme();
  r.setAttribute('data-theme',th);
  const pal=PAL[UI.pal]||PAL.default;
  st.setProperty('--grad','linear-gradient(135deg,'+pal.g[0]+','+pal.g[1]+')');
  st.setProperty('--pa',pal.g[0]);st.setProperty('--pb',pal.g[1]);   // palette colours for buttons / accents (CSS derives the rest)
  st.setProperty('--acc2',th==='light'?'color-mix(in srgb,'+pal.g[0]+' 62%,#101426)':pal.g2[1]);   // accent text: readable on the theme
  st.setProperty('--grad2','linear-gradient(135deg,'+pal.g2[0]+','+pal.g2[1]+')');
  st.setProperty('--acc',pal.g[0]);
  pal.c.forEach((c,i)=>st.setProperty('--c'+(i+1),c));
  st.setProperty('--ub',UI.blur+'px');
  st.setProperty('--ubc',UI.cblur+'px');
  const gl=GLASS[th],f=UI.glass/100,rg=a=>'rgba('+a[0]+','+Math.round(a[1])+','+Math.round(a[2])+','+Math.max(.12,Math.min(.98,a[3]*f)).toFixed(3)+')';
  const sh=UI.shine?Math.min(1,Math.max(0,(+UI.shineAmt||0)/100)):0;   // shine 0 = a flat tint (no lighter top-left corner)
  const mixc=(a,b,k)=>a.map((v,i)=>v+(b[i]-v)*k);
  st.setProperty('--g1',rg(mixc(gl.g2,gl.g1,sh)));st.setProperty('--g2',rg(gl.g2));
  st.setProperty('--ush',UI.shine?(Math.max(0,Math.min(150,+UI.shineAmt||0))/100).toFixed(2):'0');   // one control for every white highlight on the boxes
  st.setProperty('--ubg',(UI.bg/100).toFixed(2));
  st.setProperty('--ugrid',UI.grid?'1':'0');
  st.setProperty('--uspd',String(UI.speed));
  st.setProperty('--uplay',UI.anim?'running':'paused');
  st.setProperty('--r',UI.radius+'px');
  r.classList.toggle('compact',!!UI.compact);
}
applyUI();
try{matchMedia('(prefers-color-scheme: light)').addEventListener('change',()=>{if(UI.theme==='auto')applyUI()})}catch(e){}
/* ---------- i18n ---------- */
const TR = {
/* English strings */
en: {
 ev_tab:'Events', upd_failed:'update failed - see the log below', ui_title:'Appearance & UI', ui_shine:'Shine (white highlight gradient on boxes)', ui_shine_amt:'Shine strength', ui_hint:'Visual preferences for this browser only (saved locally). Changes apply instantly.', ui_theme:'Theme', ui_pal:'Colour palette', ui_blur:'Menu & header blur', ui_cblur:'Box (card) blur', ui_glass:'Glass opacity', ui_bg:'Background colour strength', ui_radius:'Corner roundness', ui_speed:'Background motion speed', ui_anim:'Animate background', ui_grid:'Show grid', ui_compact:'Compact cards', ui_reset:'Reset to defaults', th_dark:'Dark', th_light:'Light', th_auto:'Auto (system)', pal_default:'Blue', pal_pink:'Pink / Purple', pal_ocean:'Ocean', pal_emerald:'Emerald', pal_sunset:'Sunset', pal_mono:'Mono', sp_slow:'Slow', sp_norm:'Normal', sp_fast:'Fast', remember:'Keep me signed in on this device (30 days)', sec_general:'General', sec_addr:'Addresses', sec_port:'Ports & interface', sec_perf:'Performance', sec_rel:'Reliability & restart', sec_sec:'Security', f_autorestart:'Auto-restart', h_autorestart:'What systemd does if the tunnel process exits', f_lossdec:'Window kept after a fast retransmit (%)', h_lossdec:'50 = the default (the window is halved on loss). 60-80 keeps more speed on noisy lines that lose packets without being congested; timeouts are not softened. Needs a core that supports it (older cores ignore it). Set it on the SENDING side of the traffic you care about (the server for downloads).', f_periodic:'Scheduled restart every (hours)', h_periodic:'0 = off. For example 6 restarts this tunnel every 6 hours; it is also restarted whenever it fails, whatever this value is.', ar_fail:'On failure (default)', ar_always:'Always', ar_no:'Never', f_restartsec:'Restart delay (seconds)', link_check:'checking link…', link_ok:'link OK', link_down:'peer unreachable', pending:'pending', pending_hint:'Running, but no connection has used this tunnel since it started: the tunnel connects on the first SOCKS5 connection. Press Test on the client side to check it.', host_ping:'host ping', host_ping_hint:'Ping to the other host itself (ICMP): it shows the host is reachable, not that the tunnel is connected.', link_host_only:'peer host up, tunnel not established', hs:'handshake', no_hs:'no handshake yet', peer_panel:'peer panel', via_tunnel:'via tunnel', via_proxy:'via proxy', theme:'Theme', upd_title:'Update', upd_hint:'Rebuilds from the latest release and restarts services. Your tunnels, keys and config are kept (a backup is taken first).', upd_cur:'current', upd_new:'latest', upd_now:'Update now', upd_check:'Check for update', upd_running:'update running…', upd_avail:'update available', upd_latest:'Your version is up to date', upd_warn:'Start the update now? The panel restarts during the update and you will have to sign in again.', upd_started:'update started', upd_reconnect:'panel is restarting… reconnecting', panel_ver:'Panel version', core_commit:'Core commit', upd_built:'Built', ver_stale:'Installed build-info shows %s - the panel process may not have restarted after the last update; click Restart Panel in the top bar.', overview:'Overview', tunnels:'Tunnels', logs:'Logs', health:'Health', diagnose:'Diagnose', settings:'Settings', login:'Sign in', password:'Password', logout:'Sign out',
 restart_panel:'Restart Panel', restart_core:'Restart Core', restart_panel_warn:'Restart the web panel now? You will be disconnected for a few seconds.', restart_core_warn:'Restart every tunnel now? Active connections on all tunnels will drop briefly.', restart_core_ok:'all tunnels restarted', restart_core_part:'some tunnels failed to restart - check Diagnose',
 ps_title:'Paired panels', ps_hint:'Easiest way: on the other panel press Link on a tunnel and paste it with “Pair with a setup link” (or in Tunnels > Setup wizard): the tunnel is created with the same name if needed and both panels are paired. Tunnels on the same panel share one token; edits and agent settings go only to that tunnel’s panel. Manual pairing is for special cases.', ps_link_pair:'Pair with a setup link', ps_pair:'Pair tunnels', ps_none:'No tunnel is paired yet.', ps_unpaired:'Not paired', ps_test:'Test', ps_test_all:'Test panel', ps_unpair_all:'Unpair all', ps_reach:'reachable', ps_unreach:'unreachable', ps_token_bad:'token rejected', ps_unknown:'not checked yet', ps_last:'last sync', ps_never:'never', ps_ago:'%s ago', ps_cfg:'config', ps_agent:'agent', ps_synced:'synced', ps_failed:'failed', sec_rev_srv:'Reverse SOCKS5 (this server → Iran)', f_revlisten:'SOCKS5 listen address', h_revlisten:'Empty = off. For example 127.0.0.1:1081. Programs on this server (a Telegram bot, curl) use it as a SOCKS5 proxy; every connection travels through the tunnel and is dialed from the Iran side, which only dials the destinations in its allowlist.', f_revuser:'Proxy user (optional)', f_revpass:'Proxy password (optional)', f_revpublic:'Allow a non-local listen address', h_revpublic:'Off keeps it on loopback. Switching it on needs a user and password: anyone who can reach the port could otherwise open connections into the Iran side.', sec_rev_cli:'Reverse SOCKS5 (Iran side)', f_revallow:'Allowed destinations', h_revallow:'What the Iran side may connect to when this server asks. Type * to allow every public destination: it becomes an exit in Iran for browsing Iranian sites, but it never reaches Iran\u2019s own network (127.0.0.1, 10.x, 192.168.x ...). Or list exact host:port entries, comma or line separated (these may be local, e.g. 127.0.0.1:8000); *:443 and site.example:* also work. Empty = the feature is off.', bk_local:'Local backup copies', bk_local_hint:'The command line and the automatic backup before an update or restore write .tar.gz copies to the folder below. Turn this off to keep nothing on this server: download a backup here or let the Telegram bot send it.', bk_local_on:'Keep local backup copies on this server', bk_keep:'Keep the newest', bk_files:'Copies', bk_extra:'More copies than the limit are on disk: delete them with the button below, or run: shadowsplit backup --prune', bk_prune:'Delete old copies now', bk_prune_ask:'Delete old local backup copies now? The newest are kept while local copies are on; all of them are removed when it is off.', ps_pulled_note:'Expected: this panel cannot reach the other one directly; its changes reach it when the other panel pulls them through its tunnel.', ps_queued:'queued - the other panel pulls it through its tunnel', ps_conflict:'conflict', ps_unp:'not paired', ps_remote_missing:'the other panel has no paired tunnel with this name (names must match on both panels)', ps_remote_has:'it has', ps_remote_ok:'paired on both sides', ps_link:'Tunnel setup link (optional)', ps_link_hint:'Paste this tunnel’s setup link to pre-fill the tunnel and the peer address (check the panel port). The link is read in your browser only and is never sent.', ps_pick:'Tunnels to pair', ps_reuse:'This panel is already paired: its token and proxy are reused.', ps_need_tunnel:'Choose at least one tunnel.', ps_confirm_unpair:'Unpair %s?', ps_confirm_all:'Unpair every tunnel from this panel?', ps_via:'route', ps_direct:'direct', ps_gen_hint:'Generate a new token (then enter it on the other panel for the same tunnels)', ps_busy:'checking…', ps_peer_has:'on the other panel:',
 c_reordering:'Packet reordering', c_icmp_throttle:'ICMP throttling', c_kept:'Kept', f_reorder:'Reorder tolerance (ms)', h_reorder:'How long a gap in the packet sequence must last before it counts as loss. 0 = react at once (default). Only useful on paths that reorder packets; it slows recovery from real loss a little. The smart agent can set it for you.', ag_reorder:'Duplicates', ag_absorbed:'absorbed',
 tab_telegram:'Telegram', tg_title:'Telegram bot', tg_hint:'Control this panel (and the panels paired with it) from Telegram and get alerts. Only the chat IDs listed below get any answer; everyone else is ignored silently. Send /start to your bot, then add your numeric chat ID (for example from @userinfobot).', tg_enable:'Bot enabled', tg_token:'Bot token', tg_token_ph:'123456:ABC… from @BotFather', tg_token_set:'token saved (hidden) - type to replace it', tg_token_hint:'Kept in a private file on this server; never shown again and never logged. A password reset done through the bot appears in your Telegram chat history.', tg_proxy:'SOCKS5 proxy for Telegram', tg_proxy_on:'Use proxy', tg_proxy_use:'Use', tg_proxy_fmt:'Format: host:port (SOCKS5, no password), for example %s. The suggestion is this panel’s own tunnel SOCKS5 port; any other SOCKS5 works too.', tg_proxy_nosuggest:'Format: host:port (SOCKS5, no password), for example 127.0.0.1:1080. This node has no tunnel SOCKS5 port (only the client side of a tunnel has one), so there is nothing to suggest: leave the proxy off if Telegram is reachable directly, or enter any SOCKS5 you can reach.', tg_proxy_hint:'Optional: route the bot through a SOCKS5 proxy for api.telegram.org, for servers where Telegram is blocked. Switch it off to connect directly (the address is kept).', tg_save:'Save', tg_test:'Send test message', tg_clear_token:'Remove token', tg_confirm_clear:'Remove the saved bot token? The bot stops until you add one again.', tg_admins:'Admins', tg_admin_id:'Chat ID', tg_admin_name:'Name (optional)', tg_add:'Add admin', tg_remove:'Remove', tg_lv_view:'View', tg_lv_operate:'Operate', tg_lv_full:'Full', tg_lv_hint:'View: read only. Operate: also start/stop/restart tunnels and agent on/off/reset. Full: also restart core/panel and reset the password.', tg_status_ok:'Connected as @%s', tg_status_bad:'Not connected: %s', tg_status_none:'Not checked yet', tg_listen_off:'Not listening for commands: switch “Bot enabled” on, add an admin and a token, then Save', tg_listen_ok:'Listening for commands (last check %s s ago)', tg_listen_bad:'Cannot receive commands: %s', tg_listen_wait:'Starting to listen…', tg_test_off:'The test message was sent, but the bot is NOT listening yet: switch “Bot enabled” on and press Save', tg_unsaved:'You have unsaved changes - press Save', tg_route:'Route used', tg_admin_dup:'That chat ID is already an admin', tg_audit:'Audit log', tg_audit_empty:'Nothing yet', tg_test_ok:'Test message sent to %s admin(s)', tg_alerts_hint:'Notifications go to every admin. Turn the kinds you do not want off; the bot (Admin > Notifications) has the same switches.', bk_title:'Backup', bk_hint:'Download the configuration (tunnels with their keys, panel settings) as one file - it needs your password because it contains the keys. Keep it private. A daily copy can also be sent to Telegram (Settings > Telegram).', bk_dl:'Download backup', tg_backup:'Daily backup', tg_backup_on:'Send every day', tg_backup_hint:'Sends the configuration (tunnels, keys, panel settings) to the full admins in Telegram as a file, once a day. Nothing is kept on this server, so it never fills the disk. The file contains keys: keep it private.', tg_backup_now:'Send backup now', tg_backup_last:'Last sent', tg_backup_never:'Not sent yet', tg_backup_ok:'Backup sent to %s admin(s)', tg_notif:'Notifications', tg_notif_on:'Notifications on', tg_al_down:'Tunnel down / back up', tg_al_errors:'Errors, and the other end not answering', tg_al_agent:'Restart loops and agent rollbacks', tg_al_update:'Update results', tg_al_peer:'Peer panel unreachable', tg_traffic:'Traffic usage report', tg_tr_off:'Off', tg_tr_daily:'Daily', tg_tr_weekly:'Weekly', tg_traffic_hint:'Sends upload / download usage per tunnel since the previous report. You can also open it any time in the bot with /traffic.',
 history:'History', up24:'24 h uptime', h_up24:'Uptime 24 h', h_up7:'Uptime 7 days', h_incidents:'Incidents', h_inc_title:'Incidents (7 days)', h_avail:'Availability', h_latency:'Latency (RTT)', h_retx:'Retransmit rate', h_sess:'Sessions', h_traffic:'Traffic', h_r_1h:'1 hour', h_r_6h:'6 hours', h_r_12h:'12 hours', h_r_24h:'24 hours', h_r_72h:'72 hours', h_r_7d:'7 days', h_l_up:'up', h_l_down:'down', h_l_part:'partly', h_l_none:'no data', h_start:'Start', h_duration:'Duration', h_cause:'Probable cause', h_ongoing:'ongoing', h_none:'No incidents in the last 7 days.', h_nodata:'No history recorded yet - the monitor writes one point per minute.', h_cov:'Only %s% of this period was recorded.', hc_service_stopped:'the service was stopped', hc_restarted:'the service restarted', hc_no_handshake:'no handshake: the peer is unreachable or a key/port does not match', hc_heavy_loss:'heavy packet loss just before', hc_no_peer_packets:'no packets from the peer',
 c_now:'now', avg_win:'Avg over window', rtt:'Latency (RTT)', open_all:'Open', details:'Details', f_addr:'Address', side_collapse:'Collapse menu', tb_up:'up', tb_down:'down', nav_more:'More', tab_general:'General', tab_appearance:'Appearance', tab_panel:'Web Panel', tab_peer:'Peer Sync', tab_security:'Security', tab_update:'Update',
 panel_path:'Custom URL path (optional)', panel_path_ph:'leave empty for none', panel_path_hint:'Serve the panel under an extra secret path, e.g. https://host:port/thispath — harder to find by scanning. Empty = served at the root, as now.',
 sync_proxy:'Sync via SOCKS5 proxy (optional)', sync_proxy_ph:'e.g. 127.0.0.1:1080', sync_proxy_hint:'Last-resort SOCKS5 proxy for panel-to-panel sync only (never tunnel data). The panels try to reach each other in this order: 1) directly, 2) through a local tunnel’s own SOCKS5 proxy, 3) through this proxy. Set it for a path that still works when both the direct link and the tunnels are down. Empty = only direct and tunnel are tried.',
 clear_events:'Clear', clear_events_confirm:'Clear all recent events? This cannot be undone.',
 ag_title:'Smart agent', ag_on:'On', ag_dir:'Tunes here', ag_up:'upload (client → server)', ag_down:'download (server → client)', ag_retx:'Retransmit rate', ag_retx_hist:'Retransmit rate (last 30 min)', ag_jitter:'Jitter', ag_gaveup:'Gave up', ag_now:'Now', ag_base:'baseline', ag_strategy:'Strategy', ag_log:'Decisions', ag_reset:'Reset to baseline', ag_reset_confirm:'Restore the settings the agent started from and pause it for 30 minutes?', ag_need_core:'The installed core cannot apply settings live yet - run Update so the agent can act (until then it only observes).', ag_saved_synced:'Saved and synced with the peer panel', ag_saved_local:'Saved (no peer panel paired)', ag_saved_unsynced:'Saved here, but the peer panel did not confirm',
 st_balanced:'Balanced', st_reliability:'Reliability first', st_low_latency:'Low latency',
 c_off:'Off', c_uplink_stall:'Uplink stalled', c_not_applicable:'Not needed (TCP)', c_observe_only:'Observe only', c_service_down:'Service down', c_restart_loop:'Restart loop', c_paused:'Paused', c_settling:'Settling', c_no_metrics:'No data yet', c_idle:'Idle', c_peer_unresponsive:'Peer not answering', c_stable:'Stable', c_jitter:'Jitter', c_packet_loss:'Packet loss', c_resource_pressure:'CPU pressure', c_healthy:'Healthy', c_verifying:'Verifying', c_applied:'Applied', c_verified:'Verified', c_rollback:'Rolled back', c_manual:'Manual change', c_reset:'Reset', c_settings:'Settings', c_error:'Error',
 sy_synced:'Synced', sy_queued:'Queued (peer pulls)', sy_failed:'Peer sync failed', sy_conflict:'Sync conflict', sy_unpaired:'Not paired', sy_pending:'Sync pending',
 cert_title:'Custom SSL certificate', cert_hint:'Use a real certificate for your domain (e.g. a Let’s Encrypt cert) instead of the self-signed one, so browsers stop warning about it. Give the paths to the files as already uploaded on this server — they are copied into place and TLS is turned on. The files must be readable by root and not live under /root or /home (the panel service cannot read those two directories).', cert_path:'Certificate file path (.crt / .pem / fullchain)', cert_path_ph:'/etc/letsencrypt/live/yourdomain/fullchain.pem', key_path:'Private key file path', key_path_ph:'/etc/letsencrypt/live/yourdomain/privkey.pem', cert_apply:'Apply certificate & restart panel', cert_both_required:'Both the certificate and the key path are required.',
 diag_title:'Tunnel doctor', diag_hint:'Checks the whole tunnel path and names the setting at fault. Paste the OTHER host’s setup link for a two-sided check (ports, ICMP id, key and spoofed-IP pairing).', peer_link:'Peer setup link (optional)', run_diag:'Run diagnosis', mtu_for:'test tunnel:', diag_for:'Tunnel:', mtu_test:'MTU test', mtu_path:'path MTU', mtu_rec:'recommended', mtu_cur:'current', mtu_apply:'Apply recommended',
 dg_dl:'Download diagnostics', dg_hint:'One redacted text file (versions, health, configuration without keys, last 200 log lines, stats) to share when asking for help. Keys, tokens and password hashes are removed.', sp_title:'Speed test', sp_hint:'Downloads a file through the tunnel’s SOCKS5 port with several parallel streams. It runs only when you press the button and uses real bandwidth.', sp_url:'Test file URL (empty = default)', sp_streams:'Parallel streams', 
 tm_edit:'Label, colour, note', tm_title:'Label, colour and note', tm_hint:'Shown on this tunnel everywhere. It is synced to the paired panel, so both sides show the same (the newer edit wins).', tm_label:'Label (short)', tm_color:'Colour', tm_note:'Note', tm_none:'none', tm_c_blue:'blue', tm_c_green:'green', tm_c_amber:'amber', tm_c_red:'red', tm_c_purple:'purple', tm_c_pink:'pink', tm_c_teal:'teal', tm_synced:'Saved and sent to the paired panel', tm_local:'Saved here (the paired panel did not answer)',
 ef_all:'All levels', ef_error:'Errors', ef_warn:'Warnings', ef_info:'Info', ef_tunnel:'All tunnels', ef_search:'Search…', ef_csv:'Download CSV', ef_count:'%s of %s events', ef_empty:'No event matches the filters',
 pal_title:'Quick actions', pal_ph:'Type a page, tunnel or action…', pal_none:'Nothing matches', pal_go:'Go to', pal_tunnel:'Tunnel', pal_theme:'Switch light / dark theme', pal_lang:'Switch language (EN / FA)', pal_wizard:'Setup wizard / pair with a link', pal_diag:'Download diagnostics', pal_speed:'Speed test', pal_keys:'Keyboard shortcuts', pal_logout:'Sign out', pal_hint:'↑ ↓ choose · Enter open · Esc close',
 kb_title:'Keyboard shortcuts', kb_palette:'Open quick actions', kb_help:'Show this list', kb_close:'Close dialogs', kb_goto:'Go to a page (press g, then the letter)',
 kb_o:'Overview', kb_t:'Tunnels', kb_b:'Bridges', kb_h:'History', kb_e:'Events', kb_l:'Logs', kb_d:'Diagnose', kb_s:'Settings', kb_a:'Health',
 sp_run:'Run speed test', sp_clear:'Clear results', sp_running:'Testing…', sp_ttfb:'first byte', sp_none:'No results yet', sp_notrend:'The trend appears after two successful tests', sp_hist:'Recent results', sp_ok:'OK', sp_fail:'Failed', sp_client:'The speed test needs the client side of a tunnel (it uses the SOCKS5 port).', mv_apply:'Apply & verify', mv_hint:'Applies the recommended MTU on both sides, measures speed before and after, and reverts automatically if it got slower.', mv_before:'Measuring speed before…', mv_apply_s:'Applying the new MTU…', mv_after:'Measuring speed after…', mv_revert:'Slower - reverting…', mv_kept:'Kept MTU %s (%s → %s Mbps)', mv_reverted:'Reverted to MTU %s: the new value was not faster (%s → %s Mbps)', mv_err:'Stopped: %s', wz_btn:'Setup wizard / import link', wz_title:'Setup wizard', wz_hint:'Paste the setup link of a tunnel from the other panel (Tunnels > Link). The tunnel is created here with the same name and both panels are paired for it in one step; if the same tunnel already exists here, it is only paired.', wz_check:'Check', wz_create:'Create tunnel', wz_edit:'Edit fields first', wz_name:'Tunnel name (from the link)', wz_pair:'Pair', wz_create_pair:'Create & pair', wz_done_both:'Tunnel created and both panels paired', wz_done_pair:'Both panels are paired for this tunnel', wz_pair_fail:'The tunnel is ready but pairing failed', ex_title:'Export / import configuration', ex_hint:'Export all tunnels and agent settings as one file (needs your password: it contains the keys). Import shows a preview of what would change before anything is applied.', ex_export:'Export', ex_import:'Import…', ex_prev:'Import preview', ex_new:'new', ex_changed:'changed', ex_same:'unchanged', ex_invalid:'invalid', ex_apply:'Apply selected', ex_none:'Nothing to apply', ex_done:'%s of %s applied',

 cpu:'CPU', mem:'Memory', disk:'Disk', load:'Load', uptime:'Uptime', restarts:'Auto-restarts', rss:'RAM', conns:'Connections', rx:'RX', tx:'TX', cavg:'AVG', cpeak:'PEAK', traffic:'Traffic', overall_speed:'live', overall_label:'Overall speed', upload:'Upload', download:'Download', sent:'Sent', received:'Received', conn_stats:'Connection Stats', conn_local:'SOCKS clients', conn_sessions:'tunnel sessions', open_sockets:'open sockets', tun_sessions:'live sessions', tun_payload:'this tunnel only', cores:'cores', net_title:'Network', net_whole:'whole server', net_peak:'Peak', net_avg:'Average', net_boot:'since boot', net_hint:'Total traffic of the network interface of this server - every tunnel, the proxy users and everything else. Per-tunnel traffic is on each tunnel card.', client:'client', server:'server',
 active:'active', inactive:'stopped', failed:'failed', activating:'starting', monitor_down:'The monitor service is not running - metrics and history are unavailable.', journal_err:'Cannot read the core logs:', nocore:'no core data', nocore_hint:'The service is running but the core is not reporting stats yet. If this persists, the core may be an older build - run Update. Handshake, traffic and agent data come from these stats.',
 events:'Recent events', none:'Nothing yet', details:'Details', start:'Start', stop:'Stop', restart:'Restart', del:'Delete', edit:'Edit', test:'Link test', key:'Key & link', link:'Setup link',
 create:'Create tunnel', import:'Import link', cancel:'Cancel', delete_btn:'Delete', deleted:'Deleted', save:'Save', close:'Close', confirm_del:'Delete tunnel "%s"? Its service and config are removed.',
 f_name:'Tunnel name', f_transport:'Transport', h_transport:'spoof = UDP+ICMP forged source · tcp = standard non-spoofed TCP', f_real:'Real IP', f_spoof:'Spoofed IP', f_pool:'Spoofed IP pool (comma-separated, optional)', f_peerpool:'Peer spoofed IP pool (optional)',
 h_peerpool:'Every pool address the peer may use, otherwise its packets are dropped (allowed_peers).', f_iface:'Interface', f_port:'Data port', f_icmp:'ICMP ID (0-65535 or 0x..)',
 f_socks:'SOCKS5 port', socks_edit:'Change SOCKS5 port', socks_hint:'The local SOCKS5 proxy port apps connect to (127.0.0.1). Saving restarts this tunnel, so active connections drop for a moment.', f_tun:'Tunnel count', f_mtu:'MTU', f_cwnd:'Initial CWND', f_retries:'Max retries', h_retries:'retransmits before giving up (1-100)', f_rto:'Min RTO (ms)', h_rto:'retransmit-timeout floor; raise on lossy/high-latency links (10-60000)', f_key:'Pre-shared key (blank = generate)', gen:'Generate', server:'server', client:'client',
 auto:'auto-detect', saved:'Saved', created:'Tunnel created', link_hint:'Paste this link in the other panel: Tunnels > Setup wizard. It creates the tunnel there with the same name and pairs both panels (its pairing code is valid for 7 days). It contains the key: keep it private.', fp:'Fingerprint', show:'Show',
 paste_link:'Paste a shadowsplit:// link', apply:'Apply', pw_confirm:'Enter the panel password to reveal the key', reveal:'Reveal',
 level:'Level', search:'Search', lines:'Lines', auto_refresh:'Auto-refresh', run:'Run check', host:'Host', port:'Port', running:'Running...', avg:'Average', handshake_ok:'handshakes OK',
 wd:'Restart all tunnels periodically (global)', wd_hint:'Restarts every tunnel on this server together, on a timer. For one tunnel on its own schedule use Tunnels > Edit > Scheduled restart. Crash recovery works independently of both.', chg_pw:'Change password', old_pw:'Current password', new_pw:'New password (10+ chars)',
 peer_cfg:'Peer server (auto-sync)', peer_hint:'Pair the two panels with the same shared token. Tunnel edits are then pushed to the peer automatically. Use HTTPS between panels.', peer_url:'Peer panel URL', peer_token:'Shared token', peer_token_ph:'paste the token from the other panel', peer_pair:'Pair', peer_gen:'Generate token', peer_check:'Check peer', peer_unpair:'Unpair', peer_paired:'Paired', peer_token_hint:'Copy this token to the OTHER panel (Settings > Peer), then set each panel\u2019s Peer URL.', peer_token_reused:'This panel already has a shared token — reused it so existing paired tunnels keep working. Copy and paste this token into the other panel.', ps_show_tok:'Show token', peer_gen_inline:'Generate', panel_cfg:'Web panel address', panel_cfg_hint:'Changing the port/address restarts the panel — you will reconnect on the new address.', panel_bind:'Bind address', panel_port:'Port', panel_save:'Save & restart panel', panel_warn:'Change the panel address and restart now? You will need to reconnect.', panel_disable:'Disable panel', panel_dis_warn:'Stop the web panel and turn off autostart? This session will end; re-enable it with: shadowsplit panel enable', panel_disabled:'panel is being disabled…',
 act_start_ok:'Started %s', act_stop_ok:'Stopped %s', act_restart_ok:'Restarted %s', working:'Working…',
 adv_tuning:'Advanced tuning & reliability', adv_tuning_sub:'MTU, CWND, retries, RTO, reorder tolerance, restart timers',
 up_direct_desc:'Forged-source UDP/ICMP straight to the server.', up_split_desc:'Send uplink through a manual local SOCKS5 proxy (e.g. Xray).', up_bridge:'Connect via Bridge', up_bridge_desc:'Import WireGuard or OpenVPN — auto-creates & verifies local SOCKS5 uplink.',
 br_title:'Integrated Bridge', br_connect:'Connect via Bridge', br_disconnect:'Disconnect bridge', br_switch:'Change bridge', br_manage:'Bridge', br_none:'No integrated bridges yet.', br_cta_title:'Need a reliable uplink path?', br_cta_hint:'Import a WireGuard (.conf) or OpenVPN (.ovpn) config right here — Shadow Split runs it in an isolated network namespace, verifies real traffic forwarding, and binds it to this tunnel automatically.',
 br_tab_new:'Import WG / OpenVPN', br_tab_exist:'Use existing bridge', br_name:'Bridge name (optional)', br_name_ph:'auto (e.g. br-main)', br_cfg_lbl:'WireGuard (.conf) or OpenVPN (.ovpn) configuration', br_cfg_ph:'Paste [Interface] ... or OpenVPN client profile here, or load a file above', br_load_file:'Load .conf / .ovpn file', br_detected:'Detected', br_user:'OpenVPN username (if required)', br_pass:'OpenVPN password (if required)', br_go:'Connect & verify', br_connecting:'Starting isolated VPN & verifying SOCKS5…', br_connected:'Bridge verified and bound to tunnel', br_connected_warn:'Bridge bound to tunnel (verification still connecting — check details)', br_unlinked:'Bridge disconnected; tunnel switched back to direct mode', br_verify:'Verify now', br_verifying:'Verifying…', br_restart:'Restart bridge', br_delete:'Delete bridge', br_del_ask:'Delete bridge "%s"? Any bound tunnel will switch back to direct mode.',
 br_st_healthy:'Healthy', br_st_connecting:'Connecting', br_st_starting:'Starting', br_st_degraded:'Degraded', br_st_recovering:'Recovering', br_st_down:'Down', br_st_stopped:'Stopped', br_st_error:'Error',
 br_endpoint:'Remote endpoint', br_local:'Internal SOCKS5', br_bound:'Bound tunnels', br_no_exist:'No saved bridges yet — switch to Import to add a WireGuard or OpenVPN config.', br_pick:'Choose bridge', br_disc_stop:'Also stop the bridge if no other tunnel uses it',
 bridges:'Bridges', br_page_sub:'Manage WireGuard & OpenVPN bridges, multi-bridge load balancer, live traffic usage, and health checks.',
 br_add:'Add bridge', br_test_all:'Test all', br_options:'Options', br_bind_tun:'Bind tunnel', br_start:'Start', br_stop:'Stop',
 br_kpi_active:'Healthy bridges', br_kpi_usage:'Total usage', br_kpi_conns:'Active connections', br_kpi_lb:'Load balancer',
 br_total_conns:'total sessions', br_fails:'failures', br_share:'Traffic share', br_usage:'Traffic & usage', br_pool_in:'In LB pool', br_pool_out:'Excluded from LB',
 br_lb_title:'Bridge Load Balancer', br_lb_hint:'Distribute or fail over traffic across multiple healthy bridges through one local SOCKS5 endpoint.',
 br_lb_enable:'Enable load balancer', br_lb_mode:'Balancing strategy', br_lb_port:'Local SOCKS5 port',
 br_lb_m_failover:'Failover (by priority)', br_lb_m_latency:'Lowest Ping (Latency)', br_lb_m_fastest:'Best Speed & Lowest Ping (Smart)', br_lb_m_rr:'Round-Robin', br_lb_m_lc:'Least Connections', br_lb_m_weighted:'Weighted', br_lb_m_aggregate:'Bandwidth Aggregate',
 br_lb_sticky:'Sticky sessions (same client → same bridge)', br_lb_kill:'Drop active connections when a bridge goes down',
 br_lb_adv:'Failover & timeout tuning', br_lb_attempts:'Failover attempts (1–8)', br_lb_dial:'Dial timeout (ms)', br_lb_total:'Total budget (ms)',
 br_lb_save:'Save & apply', br_lb_verify:'Verify LB', br_lb_bind:'Bind tunnel to LB', br_lb_pool_opt:'Load Balancer Pool (auto failover / balance)',
 br_opt_title:'Bridge options', br_opt_weight:'Weight (1–100)', br_opt_prio:'Priority (1–100, lower = preferred)', br_opt_inlb:'Include in load balancer pool', br_opt_mtu:'MTU (0 = auto)', br_opt_port:'Local SOCKS5 port', br_opt_probes:'Health probe targets (host:port per line)',
 br_bind_title:'Bind tunnel to bridge', br_bind_pick:'Client tunnel', br_bind_none:'No client spoof tunnels available to bind.', br_bind_go:'Bind & restart tunnel',
 br_empty_title:'No bridges configured yet', br_empty_hint:'Import one or more WireGuard (.conf) or OpenVPN (.ovpn) profiles to expose isolated local SOCKS5 proxies and combine them with the Load Balancer.',
 br_tab_configs:'VPN Configs', br_tab_lb:'Load Balancer', br_tab_mon:'Monitoring & Usage',
 br_import_multi:'Import VPNs', br_import_sub:'Load multiple WireGuard (.conf) or OpenVPN (.ovpn) files at once, or paste configs below.',
 br_pick_files:'Choose .conf / .ovpn files (multi)', br_paste_add:'Add pasted config', br_queue:'Queued configs', br_queue_empty:'Select one or more .conf / .ovpn files above, or paste a config and click Add.',
 br_add_all_lb:'Add all imported configs to Load Balancer pool', br_auto_en_lb:'Enable Load Balancer automatically', br_auto_bind:'Connect client tunnel (optional)', br_auto_bind_none:'Do not connect yet',
 br_import_go:'Import %s config(s)', br_imported_ok:'Imported %s bridge(s)', br_shared_auth:'OpenVPN credentials (applied to OpenVPN configs)',
 br_flow_in:'Client Tunnels', br_flow_lb:'Load Balancer', br_flow_out:'Active Pool', br_flow_no_tun:'No tunnel connected', br_flow_no_pool:'No configs in pool',
 br_lb_tunnels:'Connected Tunnels', br_lb_tunnels_hint:'Toggle which client tunnels send their uplink through this Load Balancer.', br_lb_members:'Pool Members', br_lb_members_hint:'Toggle which VPN configs participate in balancing/failover.',
 br_lb_desc_failover:'Uses the highest-priority (lowest P#) healthy bridge; switches automatically if it fails.',
 br_lb_desc_latency:'Routes every connection to the healthy bridge with the lowest live ping (ms), failing over automatically to the next-lowest ping.',
 br_lb_desc_fastest:'Smart hybrid: scores each healthy bridge by live ping + available speed/load headroom so traffic always takes the fastest, lowest-latency path.',
 br_lb_desc_rr:'Distributes each new connection evenly across all healthy bridges in turn.',
 disconnected:'disconnected', tb_pend:'pending', clear_proxy_pass:'Clear saved password (no auth)', h_uppass_opt:'Optional — leave empty if the SOCKS5 proxy has no password.',
 br_tab_tun:'Another tunnel', br_tun_pick:'Choose another tunnel on this panel as SOCKS5 uplink', br_tun_none:'No other client tunnels with a SOCKS5 port on this panel.',
 br_tun_card:'Panel tunnels (reusable as uplink)', br_tun_use:'Use as uplink', br_tun_lbl:'Tunnel',
 tun_test_card:'Tunnel test & speedtest', tun_link_test:'Test link', tun_quick_proxy:'Quick fill from another tunnel:',
 upd_cancel:'Stop update', upd_cancel_ask:'Stop the running update? This terminates the build process immediately.', upd_cancelled:'Update stopped',
 br_tab_direct:'Direct spoof', br_tab_manual:'Manual SOCKS5', up_path_title:'Uplink path',
 br_direct_hint:'Send packets directly with spoofed source IP (no proxy or bridge). Any bound bridge will be disconnected.', br_direct_go:'Switch to Direct',
 br_manual_hint:'Route uplink over TCP through a custom SOCKS5 proxy (e.g. Xray/V2Ray or another local proxy). Leave user & password empty if the proxy has no auth.', br_manual_go:'Save SOCKS5 uplink',
 br_switched_direct:'Switched to Direct spoof mode', br_switched_manual:'Switched to Manual SOCKS5 uplink',
 br_lb_desc_lc:'Routes new connections to the healthy bridge with the fewest active sessions.',
 br_lb_desc_weighted:'Distributes connections proportionally according to each bridge’s Weight (W).',
 br_lb_desc_aggregate:'Spreads load across all healthy bridges based on live bandwidth-to-weight ratio.',
 br_uplink_strip:'Uplink Path', br_uplink_change:'Change path', br_uplink_direct:'Direct Spoof (default)', br_uplink_manual:'Manual SOCKS5', br_manage_all:'Manage Bridges',
 br_err_refused:'Local SOCKS5 port is not listening yet (start the bridge service on Linux).', br_col_cfg:'Config', br_col_status:'Status', br_col_checks:'Checks', br_col_dl:'Download', br_col_ul:'Upload', br_col_route:'Routing', br_avg_rtt:'Avg latency', br_in_lb_short:'In LB', br_test_short:'Test', br_edit_short:'Edit',
 lang:'Language', copied:'Copied', copy_failed:'Could not copy automatically - select the text and press Ctrl/Cmd+C', peer_pulls:'pulls through its tunnel', copy:'Copy', not_listening:'SOCKS5 not listening', last_est:'Last handshake', ago:'ago', never:'never', build:'Build', role:'Role',
 note_key:'The pre-shared key authenticates every packet (HMAC). Both sides must use the identical key.', srv_test_hint:'Listens for client packets for 10 s. Press Run here, then run the test on the client at the same time.', no_tunnels:'No tunnels yet.', warnings:'Warnings', upl_used_total:'Proxy used (total)', upl_used_today:'Proxy used today', upl_used_month:'Proxy used this month', upl_used_hint:'Bytes sent through the proxy (uplink frames); the proxy\u2019s own TCP/protocol overhead is not counted, so its real usage is a little higher.', ps_pulled:'Connected: the other panel pulls through its tunnel', upd_route:'Update network', upd_route_hint:'Where updates are downloaded from. By default through this node\u2019s own tunnel when it is up; if not, through the SOCKS5 proxy below; if neither works, directly.', upd_via_tunnel:'Use the local tunnel first', upd_proxy:'SOCKS5 proxy (user:password@host:port, optional)', upd_via:'via', rv_title:'Reverse SOCKS5 test', rv_listen:'Proxy on this server', rv_target:'Destination on the Iran side (host:port)', rv_test:'Test', rv_testing:'Testing…', rv_ok:'Data came back through the tunnel', rv_hint:'Walks the same path your program uses: the local proxy, the Iran side\'s verdict (its Allowed destinations list, then the connection) and the bytes that come back. The destination must be listed on the Iran side.', rvs_proxy:'Local proxy answered', rvs_verdict:'Iran side accepted and connected', rvs_data:'Data came back', rve_proxy_down:'Nothing listens on the reverse proxy address - save the setting and restart the tunnel', rve_auth:'The proxy rejected the user / password', rve_denied:'Iran refused: the destination is not in its Allowed destinations', rve_refused:'Iran could not connect: nothing listens on that port there', rve_unreachable:'No verdict from the Iran side: the tunnel is down, the name does not resolve there, or the Iran side is not updated / has an empty allowlist', rve_general:'The Iran side reported an error', rve_no_data:'Connected, but the service sent nothing back (it may need TLS or another protocol)', upd_tok:'GitHub token (private repository)', upd_tok_hint:'A personal access token with read access to the repository; a fine-grained token with only Contents: read is enough. It is stored on this server only (0600), never shown again and never put in a command line. Leave empty to keep the saved one.', upd_tok_del:'Remove the saved token', upd_tok_del_ask:'Remove the saved GitHub token? Updates from a private repository fail until you set one again.',
 sec_uplink:'Uplink (this side → server)', f_uplink:'Uplink path', h_uplink:'Direct spoof = forged-source packets, as before. Via SOCKS5 proxy = everything this side sends goes over TCP through a local proxy; the server still answers with spoofed packets, so the proxy only carries the small uplink.', up_direct:'Direct spoof', up_split:'Via SOCKS5 proxy', f_upsport:'Server uplink port', h_upsport:'The TCP port the server listens on for uplinks (Accept uplink over TCP). Default 8443; it must be open on the server.', f_upproxy:'Proxy host:port', h_upproxy:'For example 127.0.0.1:10808 (Xray). Empty = plain TCP without a proxy.', f_upuser:'Proxy user (optional)', f_uppass:'Proxy password (optional)', h_uppass:'Never shown again. Leave empty to keep the saved one.', f_upconns:'Uplink connections (1-4)', f_upack:'ACK folding (1-8)', h_upack:'1 = off. Higher values save proxy quota but slow down how fast the download speeds up.', sec_uplink_srv:'Uplink listener', f_uplisten:'Accept uplink over TCP', up_off:'Off', up_on:'On', f_upport:'Uplink TCP port', h_upport:'Open this TCP port in the server firewall / provider panel. It must equal the client\'s port (synced automatically).', upl_title:'Uplink via proxy', upl_state:'State', upl_up:'connected', upl_down:'disconnected', upl_rtt:'Uplink round trip', upl_reconn:'Reconnects', upl_share:'Proxy share of download', upl_mult:'Quota saving', upl_test:'Test uplink', upl_testing:'Testing…', upl_ok:'The uplink works', upl_srv:'Uplink listener', upl_clients:'Open uplinks', upl_fails:'Failed handshakes', upl_port:'Port', upl_fw:'Open this TCP port in the firewall / provider panel.', ust_proxy_reachable:'Proxy reachable', ust_proxy_connect:'Connected to the server', ust_handshake:'Handshake (key accepted)', ust_keepalive:'Round trip', ue_proxy_unreachable:'Proxy unreachable - start Xray/V2Ray or fix the proxy address', ue_proxy_timeout:'No answer in time - the proxy or the server is not responding', ue_proxy_auth:'The proxy rejected the user/password', ue_proxy_rejected:'The proxy refused to connect to the server', ue_server_port_closed:'The server\'s uplink port is closed - enable \'Accept uplink over TCP\' on the server and open the port in its firewall', ue_proxy_protocol:'The address is not a SOCKS5 proxy', ue_handshake_failed:'Handshake failed - the pre_shared_key differs, or this is not a Shadow Split uplink port', ue_handshake_timeout:'Handshake timed out', ue_io:'Network error', hc_no_core:'The installed core has no split uplink', hh_no_core:'Run Update so the core supports uplink_mode=split', hc_proxy_ok:'Uplink proxy {proxy} is reachable', hc_proxy_down:'Uplink proxy {proxy} is not reachable', hh_proxy_down:'Start the proxy (Xray/V2Ray) or fix the address in the tunnel\'s uplink settings', hc_no_stats:'No uplink statistics yet', hh_no_stats:'Wait a few seconds after (re)starting the tunnel, then use Test uplink', hc_conns:'Uplink connections up: {up} of {want}', hh_conns:'Use Test uplink to see which step fails (proxy, server port or key)', hc_no_downlink:'No spoofed downlink packets have arrived', hh_no_downlink:'The server\'s forged packets do not reach this host: check rp_filter (net.ipv4.conf.all.rp_filter=0) and whether the provider drops inbound spoofed traffic', hc_downlink_ok:'Spoofed downlink packets are arriving', hc_rtt:'Uplink round trip {ms} ms through the proxy', hc_share:'The proxy carries {pct}% of the downloaded bytes', hc_flaps:'The uplink reconnected {n} times', hh_flaps:'The proxy or the path to the server is unstable', hc_listen_ok:'Uplink listener is up on TCP {port}', hc_listen_down:'Nothing listens on TCP {port}', hh_listen_down:'Restart the tunnel and check that the port is free', hc_fw:'Open TCP {port} in the firewall / provider panel', hh_fw:'Split clients connect to this port through their proxy', hc_srv_conns:'Uplink connections open: {n}', hh_srv_conns:'No split client is connected right now', hc_auth_failed:'{n} uplink handshakes failed', hh_auth_failed:'A client with the wrong pre_shared_key, or a scanner, is knocking on the port', hc_mm_listen:'Split uplink is on here but the server does not listen for it', hh_mm_listen:'On the server turn on \'Accept uplink over TCP\', or save this tunnel again to sync it', hc_mm_port:'Uplink port differs: here {here}, server {there}', hh_mm_port:'Set the same uplink port on both sides', hc_mm_key:'pre_shared_key differs from the server\'s (the uplink handshake will fail)', hh_mm_key:'Copy the key from one panel to the other'
},
/* Persian strings (RTL) */
fa: {
 ev_tab:'رویدادها', upd_failed:'آپدیت ناموفق بود - لاگ را ببین', ui_title:'ظاهر و رابط کاربری', ui_shine:'براقی (گرادیان سفید روی باکس‌ها)', ui_shine_amt:'شدت براقی', ui_hint:'تنظیمات ظاهری فقط برای همین مرورگر (به‌صورت محلی ذخیره می‌شود). تغییرات فوراً اعمال می‌شود.', ui_theme:'تم', ui_pal:'پالت رنگ', ui_blur:'بلور منو و هدر', ui_cblur:'بلور باکس‌ها (کارت‌ها)', ui_glass:'شفافیت شیشه', ui_bg:'شدت رنگ بک‌گراند', ui_radius:'گردی گوشه‌ها', ui_speed:'سرعت حرکت بک‌گراند', ui_anim:'بک‌گراند متحرک', ui_grid:'نمایش شبکه', ui_compact:'کارت‌های فشرده', ui_reset:'بازگشت به پیش‌فرض', th_dark:'تیره', th_light:'روشن', th_auto:'خودکار (سیستم)', pal_default:'آبی', pal_pink:'صورتی / بنفش', pal_ocean:'اقیانوسی', pal_emerald:'زمردی', pal_sunset:'غروب', pal_mono:'تک‌رنگ', sp_slow:'آهسته', sp_norm:'معمولی', sp_fast:'سریع', remember:'مرا در این دستگاه وارد نگه دار (۳۰ روز)', sec_general:'عمومی', sec_addr:'آدرس‌ها', sec_port:'پورت و اینترفیس', sec_perf:'کارایی', sec_rel:'پایداری و ری‌استارت', sec_sec:'امنیت', f_autorestart:'ری‌استارت خودکار', h_autorestart:'اگر پروسهٔ تونل بسته شد systemd چه کند', f_lossdec:'پنجره‌ی باقی‌مانده بعد از fast retransmit (٪)', h_lossdec:'۵۰ = پیش‌فرض (با هر گم‌شدن پنجره نصف می‌شود). ۶۰ تا ۸۰ روی خط‌های پرنویزی که بدون ازدحام بسته گم می‌کنند سرعت بیشتری نگه می‌دارد؛ timeout نرم نمی‌شود. به هسته‌ای نیاز دارد که پشتیبانی کند (هسته‌های قدیمی نادیده‌اش می‌گیرند). روی سمتِ فرستنده‌ی ترافیک مهم تنظیم کن (برای دانلود، سرور).', f_periodic:'ری‌استارت زمان‌بندی‌شده هر (ساعت)', h_periodic:'۰ = خاموش. مثلاً ۶ یعنی این تونل هر ۶ ساعت ری‌استارت می‌شود؛ بدون توجه به این مقدار، هر وقت خراب شود هم ری‌استارت می‌شود.', ar_fail:'هنگام خطا (پیش‌فرض)', ar_always:'همیشه', ar_no:'هرگز', f_restartsec:'تأخیر ری‌استارت (ثانیه)', link_check:'در حال بررسی ارتباط…', link_ok:'ارتباط برقرار', link_down:'طرف مقابل در دسترس نیست', pending:'در انتظار اتصال', pending_hint:'سرویس روشن است ولی از وقتی بالا آمده هیچ اتصالی از این تونل رد نشده: تونل با اولین اتصال SOCKS5 وصل می‌شود. برای بررسی، سمت کلاینت «تست» را بزن.', host_ping:'پینگ هاست', host_ping_hint:'پینگ (ICMP) به خودِ هاست مقابل: یعنی هاست در دسترس است، نه اینکه تونل وصل باشد.', link_host_only:'هاست طرف مقابل بالاست، تانل برقرار نیست', hs:'هندشیک', no_hs:'هنوز هندشیکی نشده', peer_panel:'پنل مقابل', via_tunnel:'از طریق تانل', via_proxy:'از طریق پروکسی', theme:'تم', upd_title:'آپدیت', upd_hint:'از آخرین نسخه دوباره build می‌کند و سرویس‌ها را ری‌استارت می‌کند. تونل‌ها، کلیدها و کانفیگ حفظ می‌شود (قبلش بکاپ گرفته می‌شود).', upd_cur:'فعلی', upd_new:'آخرین', upd_now:'آپدیت کن', upd_check:'بررسی آپدیت', upd_running:'در حال آپدیت…', upd_avail:'آپدیت موجود است', upd_latest:'نسخه شما به‌روز است', upd_warn:'آپدیت همین حالا شروع شود؟ پنل وسط آپدیت ری‌استارت می‌شود و باید دوباره وارد شوی.', upd_started:'آپدیت شروع شد', upd_reconnect:'پنل در حال ری‌استارت است… اتصال مجدد', panel_ver:'نسخهٔ پنل', core_commit:'کامیت هسته', upd_built:'ساخته‌شده', ver_stale:'build-info نسخهٔ %s را نشان می‌دهد - احتمالاً پروسهٔ پنل بعد از آخرین آپدیت ری‌استارت نشده؛ از نوار بالا «ری‌استارت پنل» را بزن.', overview:'نمای کلی', tunnels:'تونل‌ها', logs:'لاگ‌ها', health:'سلامت', diagnose:'عیب‌یابی', settings:'تنظیمات', login:'ورود', password:'رمز عبور', logout:'خروج',
 restart_panel:'ری‌استارت پنل', restart_core:'ری‌استارت Core', restart_panel_warn:'وب‌پنل همین حالا ری‌استارت شود؟ چند ثانیه قطع می‌شوی.', restart_core_warn:'همهٔ تونل‌ها همین حالا ری‌استارت شوند؟ اتصال‌های فعال روی همهٔ تونل‌ها لحظه‌ای قطع می‌شود.', restart_core_ok:'همهٔ تونل‌ها ری‌استارت شدند', restart_core_part:'ری‌استارت بعضی تونل‌ها ناموفق بود - Diagnose را ببین',
 ps_title:'پنل‌های جفت‌شده', ps_hint:'ساده‌ترین راه: در پنل مقابل روی یک تونل «لینک» را بزن و اینجا با «جفت‌کردن با لینک» (یا تونل‌ها ← ویزارد راه‌اندازی) بچسبان: اگر لازم باشد تونل با همان نام ساخته می‌شود و دو پنل جفت می‌شوند. تونل‌های یک پنل یک توکن مشترک دارند؛ ویرایش‌ها و تنظیمات ایجنت فقط به پنلِ همان تونل می‌رود. جفت‌کردن دستی برای موارد خاص است.', ps_link_pair:'جفت‌کردن با لینک', ps_pair:'جفت‌کردن تونل‌ها', ps_none:'هنوز هیچ تونلی جفت نشده است.', ps_unpaired:'جفت‌نشده', ps_test:'تست', ps_test_all:'تست پنل', ps_unpair_all:'قطع همه', ps_reach:'در دسترس', ps_unreach:'در دسترس نیست', ps_token_bad:'توکن رد شد', ps_unknown:'هنوز بررسی نشده', ps_last:'آخرین سینک', ps_never:'هرگز', ps_ago:'%s پیش', ps_cfg:'کانفیگ', ps_agent:'ایجنت', ps_synced:'سینک‌شده', ps_failed:'ناموفق', sec_rev_srv:'SOCKS5 معکوس (این سرور ← ایران)', f_revlisten:'آدرس شنود SOCKS5', h_revlisten:'خالی = خاموش. مثلاً 127.0.0.1:1081. برنامه‌های روی این سرور (بات تلگرام، curl) از آن به‌عنوان پروکسی SOCKS5 استفاده می‌کنند؛ هر اتصال از تونل می‌گذرد و از سمت ایران وصل می‌شود و ایران فقط مقصدهای لیست مجاز را وصل می‌کند.', f_revuser:'نام کاربری پروکسی (اختیاری)', f_revpass:'رمز پروکسی (اختیاری)', f_revpublic:'اجازه‌ی آدرس غیرمحلی', h_revpublic:'خاموش یعنی فقط loopback. روشن‌کردنش نام کاربری و رمز می‌خواهد، وگرنه هر کس به پورت برسد می‌تواند به سمت ایران اتصال باز کند.', sec_rev_cli:'SOCKS5 معکوس (سمت ایران)', f_revallow:'مقصدهای مجاز', h_revallow:'سمت ایران وقتی این سرور بخواهد به چه چیزی وصل شود. * بنویس تا هر مقصد عمومی مجاز شود: مثل یک خروجی در ایران برای باز کردن سایت‌های ایرانی، ولی هیچ‌وقت به شبکه‌ی خود ایران (127.0.0.1، 10.x، 192.168.x ...) نمی‌رسد. یا موارد دقیق host:port را با کاما یا خط جدا بنویس (این‌ها می‌توانند محلی باشند، مثل 127.0.0.1:8000)؛ *:443 و site.example:* هم کار می‌کنند. خالی = قابلیت خاموش.', bk_local:'نسخه‌های پشتیبان محلی', bk_local_hint:'خط فرمان و بکاپ خودکارِ قبل از آپدیت یا بازیابی، نسخه‌های .tar.gz را در پوشه زیر می‌نویسند. برای اینکه هیچ نسخه‌ای روی این سرور نماند این را خاموش کن: بکاپ را از همین‌جا دانلود کن یا بات تلگرام بفرستد.', bk_local_on:'نگه‌داشتن نسخه‌های پشتیبان روی این سرور', bk_keep:'جدیدترین‌ها را نگه دار', bk_files:'نسخه‌ها', bk_extra:'بیش از حد مجاز نسخه روی دیسک است: با دکمه زیر پاک کن یا بزن: shadowsplit backup --prune', bk_prune:'پاک‌کردن نسخه‌های قدیمی', bk_prune_ask:'نسخه‌های قدیمی پاک شوند؟ تا وقتی ذخیره محلی روشن است جدیدترین‌ها می‌مانند؛ با خاموش بودن همه پاک می‌شوند.', ps_pulled_note:'طبیعی است: این پنل مستقیم به آن یکی نمی‌رسد؛ تغییرها وقتی می‌رسند که آن پنل از طریق تونلش آن‌ها را بگیرد.', ps_queued:'در صف - پنل مقابل از طریق تونلش می‌گیرد', ps_conflict:'تداخل', ps_unp:'جفت‌نشده', ps_remote_missing:'پنل مقابل تونل جفت‌شده‌ای با این نام ندارد (نام باید در هر دو پنل یکی باشد)', ps_remote_has:'آن‌طرف دارد', ps_remote_ok:'از دو طرف جفت شده', ps_link:'لینک راه‌اندازی تونل (اختیاری)', ps_link_hint:'لینک راه‌اندازی این تونل را بچسبان تا تونل و آدرس طرف مقابل پر شود (پورت پنل را چک کن). لینک فقط در مرورگر خوانده می‌شود و ارسال نمی‌شود.', ps_pick:'تونل‌های مورد جفت‌شدن', ps_reuse:'این پنل قبلاً جفت شده: توکن و پراکسی‌اش دوباره استفاده می‌شود.', ps_need_tunnel:'حداقل یک تونل انتخاب کن.', ps_confirm_unpair:'جفتِ %s قطع شود؟', ps_confirm_all:'جفتِ همهٔ تونل‌ها با این پنل قطع شود؟', ps_via:'مسیر', ps_direct:'مستقیم', ps_gen_hint:'ساخت توکن جدید (بعد آن را برای همین تونل‌ها در پنل مقابل وارد کن)', ps_busy:'در حال بررسی…', ps_peer_has:'در پنل مقابل:',
 c_reordering:'جابه‌جایی بسته‌ها', c_icmp_throttle:'محدودیت ICMP', c_kept:'حفظ شد', f_reorder:'تحمل جابه‌جایی بسته (ms)', h_reorder:'مدتی که یک شکاف در توالی بسته‌ها باید دوام بیاورد تا «گم‌شدن» حساب شود. 0 = فوری (پیش‌فرض). فقط برای مسیرهایی که بسته‌ها را جابه‌جا می‌کنند مفید است و بازیابی گم‌شدن واقعی را کمی کند می‌کند. ایجنت هوشمند می‌تواند خودش تنظیمش کند.', ag_reorder:'بسته‌های تکراری', ag_absorbed:'جذب‌شده',
 tab_telegram:'تلگرام', tg_title:'بات تلگرام', tg_hint:'این پنل (و پنل‌های جفت‌شده با آن) را از تلگرام کنترل کن و هشدار بگیر. فقط به chat IDهای لیست زیر جواب داده می‌شود و بقیه بی‌صدا نادیده گرفته می‌شوند. اول به بات /start بفرست، بعد chat ID عددی خودت را اضافه کن (مثلاً از @userinfobot).', tg_enable:'بات روشن', tg_token:'توکن بات', tg_token_ph:'123456:ABC… از @BotFather', tg_token_set:'توکن ذخیره شده (پنهان) - برای تعویض تایپ کن', tg_token_hint:'در یک فایل خصوصی روی همین سرور نگه داشته می‌شود؛ دوباره نمایش داده نمی‌شود و لاگ نمی‌شود. رمزی که با بات ریست شود در تاریخچه‌ی چت تلگرام تو می‌ماند.', tg_proxy:'پراکسی SOCKS5 برای تلگرام', tg_proxy_on:'استفاده از پراکسی', tg_proxy_use:'استفاده از', tg_proxy_fmt:'قالب: host:port (SOCKS5 بدون رمز)، مثلاً %s. پیشنهاد، پورت SOCKS5 خودِ تونل همین پنل است؛ هر SOCKS5 دیگری هم می‌شود.', tg_proxy_nosuggest:'قالب: host:port (SOCKS5 بدون رمز)، مثلاً 127.0.0.1:1080. این سرور پورت SOCKS5 تونل ندارد (فقط سمت کلاینت تونل دارد) پس پیشنهادی نیست: اگر تلگرام مستقیم در دسترس است پراکسی را خاموش بگذار، وگرنه هر SOCKS5 قابل‌دسترس را بنویس.', tg_proxy_hint:'اختیاری: بات را از یک پراکسی SOCKS5 به api.telegram.org وصل کن، برای سرورهایی که تلگرام رویشان بسته است. خاموشش کنی مستقیم وصل می‌شود (آدرس ذخیره می‌ماند).', tg_save:'ذخیره', tg_test:'ارسال پیام آزمایشی', tg_clear_token:'حذف توکن', tg_confirm_clear:'توکن ذخیره‌شده حذف شود؟ بات تا اضافه‌شدن دوباره‌ی توکن متوقف می‌ماند.', tg_admins:'ادمین‌ها', tg_admin_id:'Chat ID', tg_admin_name:'نام (اختیاری)', tg_add:'افزودن ادمین', tg_remove:'حذف', tg_lv_view:'مشاهده', tg_lv_operate:'عملیات', tg_lv_full:'کامل', tg_lv_hint:'مشاهده: فقط خواندن. عملیات: به‌علاوه شروع/توقف/ری‌استارت تونل و روشن/خاموش/ریست ایجنت. کامل: به‌علاوه ری‌استارت هسته/پنل و ریست رمز.', tg_status_ok:'متصل به @%s', tg_status_bad:'متصل نیست: %s', tg_status_none:'هنوز بررسی نشده', tg_listen_off:'به دستورها گوش نمی‌دهد: «بات روشن» را فعال کن، یک ادمین و توکن اضافه کن و ذخیره را بزن', tg_listen_ok:'به دستورها گوش می‌دهد (آخرین بررسی %s ثانیه پیش)', tg_listen_bad:'دستورها دریافت نمی‌شود: %s', tg_listen_wait:'در حال شروع گوش‌دادن…', tg_test_off:'پیام آزمایشی فرستاده شد ولی بات هنوز گوش نمی‌دهد: «بات روشن» را فعال کن و ذخیره را بزن', tg_unsaved:'تغییرات ذخیره‌نشده داری - ذخیره را بزن', tg_route:'مسیر استفاده‌شده', tg_admin_dup:'این chat ID از قبل ادمین است', tg_audit:'لاگ عملیات', tg_audit_empty:'هنوز چیزی نیست', tg_test_ok:'پیام آزمایشی برای %s ادمین فرستاده شد', tg_alerts_hint:'اعلان‌ها برای همه‌ی ادمین‌ها می‌رود. نوع‌هایی که نمی‌خواهی را خاموش کن؛ بات (ادمین ← اعلان‌ها) همین کلیدها را دارد.', bk_title:'بکاپ', bk_hint:'تنظیمات (تونل‌ها با کلیدهایشان و تنظیمات پنل) را به‌صورت یک فایل دانلود کن - چون کلید دارد رمز پنل لازم است. خصوصی نگهش دار. یک نسخه‌ی روزانه را هم می‌شود در تلگرام گرفت (تنظیمات ← تلگرام).', bk_dl:'دانلود بکاپ', tg_backup:'بکاپ روزانه', tg_backup_on:'هر روز بفرست', tg_backup_hint:'تنظیمات (تونل‌ها، کلیدها، تنظیمات پنل) را روزی یک‌بار به‌صورت فایل در تلگرام برای ادمین‌های سطح کامل می‌فرستد. هیچ چیزی روی این سرور نگه داشته نمی‌شود، پس دیسک را پر نمی‌کند. فایل کلید دارد: خصوصی نگهش دار.', tg_backup_now:'ارسال بکاپ همین حالا', tg_backup_last:'آخرین ارسال', tg_backup_never:'هنوز فرستاده نشده', tg_backup_ok:'بکاپ برای %s ادمین فرستاده شد', tg_notif:'اعلان‌ها', tg_notif_on:'اعلان‌ها روشن', tg_al_down:'قطع و وصل تونل', tg_al_errors:'خطاها و جواب‌ندادن طرف مقابل', tg_al_agent:'حلقه‌ی ری‌استارت و برگشت ایجنت', tg_al_update:'نتیجه‌ی آپدیت', tg_al_peer:'در دسترس نبودن پنل مقابل', tg_traffic:'گزارش مصرف ترافیک', tg_tr_off:'خاموش', tg_tr_daily:'روزانه', tg_tr_weekly:'هفتگی', tg_traffic_hint:'مصرف آپلود و دانلود هر تونل از گزارش قبلی تا الان را می‌فرستد. هر وقت خواستی در بات با /traffic هم می‌بینی.',
 history:'تاریخچه', up24:'آپ‌تایم ۲۴ ساعت', h_up24:'آپ‌تایم ۲۴ ساعت', h_up7:'آپ‌تایم ۷ روز', h_incidents:'حادثه‌ها', h_inc_title:'حادثه‌ها (۷ روز)', h_avail:'دسترس‌پذیری', h_latency:'تأخیر (RTT)', h_retx:'نرخ ارسال مجدد', h_sess:'نشست‌ها', h_traffic:'ترافیک', h_r_1h:'۱ ساعت', h_r_6h:'۶ ساعت', h_r_12h:'۱۲ ساعت', h_r_24h:'۲۴ ساعت', h_r_72h:'۷۲ ساعت', h_r_7d:'۷ روز', h_l_up:'بالا', h_l_down:'قطع', h_l_part:'نیمه', h_l_none:'بدون داده', h_start:'شروع', h_duration:'مدت', h_cause:'علت احتمالی', h_ongoing:'ادامه دارد', h_none:'در ۷ روز اخیر حادثه‌ای نبوده.', h_nodata:'هنوز تاریخچه‌ای ثبت نشده - مانیتور هر دقیقه یک نقطه می‌نویسد.', h_cov:'فقط %s% از این بازه ثبت شده.', hc_service_stopped:'سرویس متوقف بود', hc_restarted:'سرویس ری‌استارت شد', hc_no_handshake:'هندشیک نشد: طرف مقابل در دسترس نیست یا کلید/پورت نمی‌خواند', hc_heavy_loss:'قبلش loss سنگین بود', hc_no_peer_packets:'هیچ بسته‌ای از طرف مقابل نیامد',
 c_now:'اکنون', avg_win:'میانگین بازه', rtt:'تأخیر (RTT)', open_all:'باز کردن', details:'جزئیات', f_addr:'آدرس', side_collapse:'جمع‌کردن منو', tb_up:'بالا', tb_down:'قطع', nav_more:'بیشتر', tab_general:'عمومی', tab_appearance:'ظاهر', tab_panel:'وب‌پنل', tab_peer:'سینک طرف مقابل', tab_security:'امنیت', tab_update:'آپدیت',
 panel_path:'مسیر سفارشی لینک (اختیاری)', panel_path_ph:'برای نداشتن مسیر خالی بگذار', panel_path_hint:'پنل را زیر یک مسیر مخفیِ اضافه سرو کن، مثلاً https://host:port/thispath — پیداکردنش با اسکن سخت‌تر می‌شود. خالی = مثل الان روی ریشه.',
 sync_proxy:'سینک از طریق پراکسی SOCKS5 (اختیاری)', sync_proxy_ph:'مثلاً 127.0.0.1:1080', sync_proxy_hint:'پراکسی SOCKS5 به‌عنوان آخرین راه، فقط برای سینک پنل‌ها (نه ترافیک تونل). پنل‌ها به این ترتیب همدیگر را امتحان می‌کنند: ۱) مستقیم، ۲) از طریق پروکسی SOCKS5 خودِ یک تونل محلی، ۳) از طریق این پراکسی. برای زمانی بگذار که هم اتصال مستقیم و هم تونل‌ها قطع‌اند ولی این مسیر کار می‌کند. خالی = فقط مستقیم و تونل امتحان می‌شوند.',
 clear_events:'پاک کردن', clear_events_confirm:'همهٔ رویدادهای اخیر پاک شوند؟ این کار قابل بازگشت نیست.',
 ag_title:'ایجنت هوشمند', ag_on:'روشن', ag_dir:'اینجا تنظیم می‌کند', ag_up:'آپلود (کلاینت ← سرور)', ag_down:'دانلود (سرور ← کلاینت)', ag_retx:'نرخ ارسال مجدد', ag_retx_hist:'نرخ ارسال مجدد (۳۰ دقیقهٔ اخیر)', ag_jitter:'جیتر', ag_gaveup:'رهاشده', ag_now:'الان', ag_base:'پایه', ag_strategy:'استراتژی', ag_log:'تصمیم‌ها', ag_reset:'برگشت به تنظیمات پایه', ag_reset_confirm:'تنظیماتی که ایجنت از آن شروع کرده برگردد و ایجنت ۳۰ دقیقه متوقف شود؟', ag_need_core:'Core نصب‌شده هنوز نمی‌تواند تنظیمات را زنده اعمال کند - آپدیت بزن تا ایجنت بتواند عمل کند (تا آن موقع فقط مشاهده می‌کند).', ag_saved_synced:'ذخیره شد و با پنل طرف مقابل سینک شد', ag_saved_local:'ذخیره شد (پنل طرف مقابل جفت نشده)', ag_saved_unsynced:'اینجا ذخیره شد، ولی پنل طرف مقابل تأیید نکرد',
 st_balanced:'متعادل', st_reliability:'اولویت پایداری', st_low_latency:'تأخیر کم',
 c_off:'خاموش', c_uplink_stall:'وقفه‌ی مسیر ارسال', c_not_applicable:'لازم نیست (TCP)', c_observe_only:'فقط مشاهده', c_service_down:'سرویس خاموش', c_restart_loop:'حلقهٔ ری‌استارت', c_paused:'متوقف', c_settling:'در حال پایدار شدن', c_no_metrics:'هنوز داده‌ای نیست', c_idle:'بی‌کار', c_peer_unresponsive:'طرف مقابل جواب نمی‌دهد', c_stable:'پایدار', c_jitter:'جیتر', c_packet_loss:'از دست رفتن پکت', c_resource_pressure:'فشار CPU', c_healthy:'سالم', c_verifying:'در حال تأیید', c_applied:'اعمال شد', c_verified:'تأیید شد', c_rollback:'برگشت داده شد', c_manual:'تغییر دستی', c_reset:'ریست', c_settings:'تنظیمات', c_error:'خطا',
 sy_synced:'سینک شد', sy_queued:'در صف (peer می‌گیرد)', sy_failed:'سینک ناموفق', sy_conflict:'تعارض سینک', sy_unpaired:'جفت نشده', sy_pending:'در انتظار سینک',
 cert_title:'سرتیفیکیت SSL اختصاصی', cert_hint:'به‌جای سرتیفیکیت خودامضا، یک سرتیفیکیت واقعی برای دامنه‌ات (مثلاً سرتیفیکیت Let’s Encrypt) استفاده کن تا مرورگرها دیگه هشدار ندن. مسیر فایل‌هایی که از قبل روی همین سرور آپلود کردی رو بده — کپی می‌شن و TLS روشن می‌شه. فایل‌ها باید توسط root قابل خوندن باشن و زیر /root یا /home نباشن (سرویس پنل اجازهٔ خوندن اون دو مسیر رو نداره).', cert_path:'مسیر فایل سرتیفیکیت (.crt / .pem / fullchain)', cert_path_ph:'/etc/letsencrypt/live/yourdomain/fullchain.pem', key_path:'مسیر فایل کلید خصوصی', key_path_ph:'/etc/letsencrypt/live/yourdomain/privkey.pem', cert_apply:'اعمال سرتیفیکیت و ری‌استارت پنل', cert_both_required:'هم مسیر سرتیفیکیت و هم مسیر کلید لازمه.',
 diag_title:'دکتر تونل', diag_hint:'کل مسیر تونل را بررسی می‌کند و تنظیمِ اشتباه را نام می‌برد. برای بررسی دوطرفه، لینکِ راه‌اندازیِ طرف مقابل را بچسبانید (پورت‌ها، ICMP id، کلید و جفت‌شدنِ IP جعلی).', peer_link:'لینک راه‌اندازی طرف مقابل (اختیاری)', run_diag:'اجرای عیب‌یابی', mtu_for:'تست MTU برای:', diag_for:'تانل:', mtu_test:'تست MTU', mtu_path:'MTU مسیر', mtu_rec:'پیشنهادی', mtu_cur:'فعلی', mtu_apply:'اعمال پیشنهادی',
 dg_dl:'دانلود فایل عیب‌یابی', dg_hint:'یک فایل متنی بدون اطلاعات حساس (نسخه‌ها، سلامت، تنظیمات بدون کلید، ۲۰۰ خط آخر لاگ، آمار) برای فرستادن موقع کمک‌خواستن. کلیدها، توکن‌ها و هش رمز حذف می‌شوند.', sp_title:'تست سرعت', sp_hint:'یک فایل را از راه پورت SOCKS5 تونل با چند جریان موازی دانلود می‌کند. فقط وقتی دکمه را بزنی اجرا می‌شود و پهنای باند واقعی مصرف می‌کند.', sp_url:'آدرس فایل تست (خالی = پیش‌فرض)', sp_streams:'جریان موازی', 
 tm_edit:'برچسب، رنگ، یادداشت', tm_title:'برچسب، رنگ و یادداشت', tm_hint:'همه‌جا روی همین تونل نمایش داده می‌شود و با پنل جفت‌شده سینک می‌شود تا دو طرف یکی باشند (ویرایشِ جدیدتر برنده است).', tm_label:'برچسب (کوتاه)', tm_color:'رنگ', tm_note:'یادداشت', tm_none:'بدون رنگ', tm_c_blue:'آبی', tm_c_green:'سبز', tm_c_amber:'کهربایی', tm_c_red:'قرمز', tm_c_purple:'بنفش', tm_c_pink:'صورتی', tm_c_teal:'فیروزه‌ای', tm_synced:'ذخیره شد و برای پنل جفت‌شده فرستاده شد', tm_local:'اینجا ذخیره شد (پنل جفت‌شده جواب نداد)',
 ef_all:'همه‌ی سطح‌ها', ef_error:'خطاها', ef_warn:'هشدارها', ef_info:'اطلاعات', ef_tunnel:'همه‌ی تونل‌ها', ef_search:'جستجو…', ef_csv:'دانلود CSV', ef_count:'%s از %s رویداد', ef_empty:'هیچ رویدادی با فیلترها نمی‌خواند',
 pal_title:'دسترسی سریع', pal_ph:'یک صفحه، تونل یا کار را بنویس…', pal_none:'چیزی پیدا نشد', pal_go:'رفتن به', pal_tunnel:'تونل', pal_theme:'تغییر تم روشن / تیره', pal_lang:'تغییر زبان (EN / FA)', pal_wizard:'ویزارد راه‌اندازی / جفت‌کردن با لینک', pal_diag:'دانلود فایل عیب‌یابی', pal_speed:'تست سرعت', pal_keys:'میانبرهای کیبورد', pal_logout:'خروج', pal_hint:'↑ ↓ انتخاب · Enter باز کردن · Esc بستن',
 kb_title:'میانبرهای کیبورد', kb_palette:'باز کردن دسترسی سریع', kb_help:'نمایش همین فهرست', kb_close:'بستن پنجره‌ها', kb_goto:'رفتن به یک صفحه (g را بزن، بعد حرف)',
 kb_o:'نمای کلی', kb_t:'تونل‌ها', kb_b:'بریج‌ها', kb_h:'تاریخچه', kb_e:'رویدادها', kb_l:'لاگ‌ها', kb_d:'عیب‌یابی', kb_s:'تنظیمات', kb_a:'سلامت',
 sp_run:'اجرای تست سرعت', sp_clear:'پاک‌کردن نتایج', sp_running:'در حال تست…', sp_ttfb:'اولین بایت', sp_none:'هنوز نتیجه‌ای نیست', sp_notrend:'روند بعد از دو تست موفق نمایش داده می‌شود', sp_hist:'نتایج اخیر', sp_ok:'موفق', sp_fail:'ناموفق', sp_client:'تست سرعت سمت کلاینت تونل را می‌خواهد (از پورت SOCKS5 استفاده می‌کند).', mv_apply:'اعمال و راستی‌آزمایی', mv_hint:'MTU پیشنهادی را روی هر دو طرف اعمال می‌کند، سرعت را قبل و بعد می‌سنجد و اگر کندتر شد خودکار برمی‌گرداند.', mv_before:'سنجش سرعت قبل…', mv_apply_s:'اعمال MTU جدید…', mv_after:'سنجش سرعت بعد…', mv_revert:'کندتر شد - در حال برگرداندن…', mv_kept:'MTU %s نگه داشته شد (%s ← %s Mbps)', mv_reverted:'به MTU %s برگشت: مقدار جدید سریع‌تر نبود (%s ← %s Mbps)', mv_err:'متوقف شد: %s', wz_btn:'ویزارد راه‌اندازی / ورود لینک', wz_title:'ویزارد راه‌اندازی', wz_hint:'لینک راه‌اندازی یک تونل را از پنل مقابل (تونل‌ها ← لینک) اینجا بچسبان. تونل با همان نام اینجا ساخته می‌شود و دو پنل در یک قدم برای آن جفت می‌شوند؛ اگر همین تونل از قبل اینجا باشد، فقط جفت می‌شود.', wz_check:'بررسی', wz_create:'ساخت تونل', wz_edit:'اول ویرایش فیلدها', wz_name:'نام تونل (از لینک)', wz_pair:'جفت‌کردن', wz_create_pair:'ساخت و جفت‌کردن', wz_done_both:'تونل ساخته شد و دو پنل جفت شدند', wz_done_pair:'دو پنل برای این تونل جفت شدند', wz_pair_fail:'تونل آماده است ولی جفت‌شدن ناموفق بود', ex_title:'خروجی / ورودی تنظیمات', ex_hint:'همه‌ی تونل‌ها و تنظیمات ایجنت را در یک فایل خروجی بگیر (رمز پنل لازم است چون کلید دارد). ورودی، قبل از اعمال هر چیز پیش‌نمایشِ تغییرات را نشان می‌دهد.', ex_export:'خروجی', ex_import:'ورودی…', ex_prev:'پیش‌نمایش ورودی', ex_new:'جدید', ex_changed:'تغییر کرده', ex_same:'بدون تغییر', ex_invalid:'نامعتبر', ex_apply:'اعمال موارد انتخابی', ex_none:'چیزی برای اعمال نیست', ex_done:'%s از %s اعمال شد',

 cpu:'پردازنده', mem:'حافظه', disk:'دیسک', load:'بار سیستم', uptime:'آپ‌تایم', restarts:'ری‌استارت خودکار', rss:'رم', conns:'اتصال‌ها', rx:'دریافت', tx:'ارسال', cavg:'میانگین', cpeak:'اوج', traffic:'ترافیک', overall_speed:'لحظه‌ای', overall_label:'سرعت کلی', upload:'آپلود', download:'دانلود', sent:'ارسال‌شده', received:'دریافت‌شده', conn_stats:'وضعیت اتصال', conn_local:'کلاینت‌های SOCKS', conn_sessions:'نشست‌های تانل', open_sockets:'سوکت باز', tun_sessions:'نشست زنده', tun_payload:'فقط همین تانل', cores:'هسته', net_title:'شبکه', net_whole:'کل سرور', net_peak:'اوج', net_avg:'میانگین', net_boot:'از زمان بوت', net_hint:'ترافیک کل کارت شبکهٔ این سرور - همهٔ تانل‌ها، کاربران پروکسی و هر چیز دیگر. ترافیک اختصاصی هر تانل روی کارت خودش است.', client:'کلاینت', server:'سرور',
 active:'فعال', inactive:'متوقف', failed:'خراب', activating:'در حال شروع', monitor_down:'سرویس مانیتور اجرا نیست؛ آمار و تاریخچه در دسترس نیست.', journal_err:'خواندن لاگ‌های هسته ممکن نیست:', nocore:'بدون داده‌ی هسته', nocore_hint:'سرویس بالاست ولی هسته هنوز آمار نمی‌دهد. اگر ادامه داشت، احتمالاً نسخه‌ی هسته قدیمی است - آپدیت بزن. هندشیک، ترافیک و دادهٔ ایجنت از همین آمار می‌آیند.',
 events:'رویدادهای اخیر', none:'هنوز چیزی نیست', details:'جزئیات', start:'شروع', stop:'توقف', restart:'ری‌استارت', del:'حذف', edit:'ویرایش', test:'تست لینک', key:'کلید و لینک', link:'لینک راه‌اندازی',
 create:'ساخت تونل', import:'وارد کردن لینک', cancel:'انصراف', delete_btn:'حذف', deleted:'حذف شد', save:'ذخیره', close:'بستن', confirm_del:'تونل «%s» حذف شود؟ سرویس و کانفیگ آن پاک می‌شود.',
 f_name:'نام تونل', f_transport:'نوع انتقال', h_transport:'spoof = UDP+ICMP با منبع جعلی · tcp = TCP استاندارد بدون جعل', f_real:'IP واقعی', f_spoof:'IP جعلی', f_pool:'استخر IP جعلی (با کاما، اختیاری)', f_peerpool:'استخر IP جعلی طرف مقابل (اختیاری)',
 h_peerpool:'همهٔ IPهایی که طرف مقابل ممکن است استفاده کند؛ وگرنه بسته‌هایش دور ریخته می‌شود (allowed_peers).', f_iface:'اینترفیس', f_port:'پورت دیتا', f_icmp:'ICMP ID ‏(۰ تا ۶۵۵۳۵ یا 0x..)',
 f_socks:'پورت SOCKS5', socks_edit:'تغییر پورت SOCKS5', socks_hint:'پورت پروکسی SOCKS5 محلی که اپ‌ها بهش وصل می‌شوند (127.0.0.1). با ذخیره، این تونل ری‌استارت می‌شود و اتصال‌های فعال لحظه‌ای قطع می‌شوند.', f_tun:'تعداد تونل', f_mtu:'MTU', f_cwnd:'CWND اولیه', f_retries:'حداکثر تلاش مجدد', h_retries:'تعداد ارسال مجدد پیش از انصراف (۱ تا ۱۰۰)', f_rto:'حداقل RTO (ms)', h_rto:'کف زمان‌بندی ارسال مجدد؛ در شبکه‌های پرافت/پرتأخیر بالاتر بگذارید (۱۰ تا ۶۰۰۰۰)', f_key:'کلید pre-shared (خالی = ساخت خودکار)', gen:'ساخت', server:'سرور', client:'کلاینت',
 auto:'تشخیص خودکار', saved:'ذخیره شد', created:'تونل ساخته شد', link_hint:'این لینک را در پنل مقابل بچسبان: تونل‌ها ← ویزارد راه‌اندازی. تونل را آنجا با همین نام می‌سازد و دو پنل را جفت می‌کند (کد جفت‌شدنش ۷ روز اعتبار دارد). کلید داخلش است: خصوصی نگهش دار.', fp:'اثر انگشت', show:'نمایش',
 paste_link:'لینک shadowsplit:// را بچسبانید', apply:'اعمال', pw_confirm:'برای نمایش کلید، رمز پنل را وارد کنید', reveal:'نمایش',
 level:'سطح', search:'جستجو', lines:'تعداد خط', auto_refresh:'به‌روزرسانی خودکار', run:'اجرای بررسی', host:'هاست', port:'پورت', running:'در حال اجرا...', avg:'میانگین', handshake_ok:'هندشیک موفق',
 wd:'ری‌استارت دوره‌ای همه‌ی تونل‌ها (سراسری)', wd_hint:'همه‌ی تونل‌های این سرور را با هم و با تایمر ری‌استارت می‌کند. برای زمان‌بندیِ جداگانه‌ی یک تونل از تونل‌ها ← ویرایش ← ری‌استارت زمان‌بندی‌شده استفاده کن. بازیابی خطا مستقل از هر دو کار می‌کند.', chg_pw:'تغییر رمز', old_pw:'رمز فعلی', new_pw:'رمز جدید (حداقل ۱۰ کاراکتر)',
 peer_cfg:'سرور طرف مقابل (سینک خودکار)', peer_hint:'دو پنل را با یک توکنِ مشترک جفت کن. بعد از آن، ویرایش‌های تونل خودکار به طرف مقابل push می‌شود. بینشان HTTPS استفاده کن.', peer_url:'آدرس پنلِ طرف مقابل', peer_token:'توکن مشترک', peer_token_ph:'توکن پنلِ دیگر را بچسبان', peer_pair:'جفت‌کردن', peer_gen:'ساخت توکن', peer_check:'بررسی طرف مقابل', peer_unpair:'قطع جفت', peer_paired:'جفت‌شده', peer_token_hint:'این توکن را در پنلِ دیگر وارد کن (تنظیمات > طرف مقابل)، بعد آدرس Peer هر دو را تنظیم کن.', peer_token_reused:'این پنل از قبل توکن مشترک دارد؛ همان توکن حفظ شد تا تونل‌های قبلی قطع نشوند. این توکن را کپی کن و در پنل دیگر وارد کن.', ps_show_tok:'نمایش توکن', peer_gen_inline:'ساخت', panel_cfg:'آدرس وب‌پنل', panel_cfg_hint:'تغییر پورت/آدرس پنل را ری‌استارت می‌کند — روی آدرس جدید دوباره وصل می‌شوی.', panel_bind:'آدرس Bind', panel_port:'پورت', panel_save:'ذخیره و ری‌استارت پنل', panel_warn:'آدرس پنل عوض و همین حالا ری‌استارت شود؟ باید دوباره وصل شوی.', panel_disable:'غیرفعال‌کردن پنل', panel_dis_warn:'وب‌پنل متوقف و autostart خاموش شود؟ این نشست بسته می‌شود؛ دوباره فعال‌کردن: shadowsplit panel enable', panel_disabled:'در حال غیرفعال‌کردن پنل…',
 lang:'زبان', copy_failed:'کپی خودکار نشد - متن را انتخاب کن و Ctrl/Cmd+C بزن', peer_pulls:'از طریق تونلش می‌گیرد', copied:'کپی شد', copy:'کپی', not_listening:'SOCKS5 در حال شنیدن نیست', last_est:'آخرین هندشیک', ago:'پیش', never:'هرگز', build:'نسخه', role:'نقش',
 note_key:'کلید پیش‌اشتراکی هر بسته را احراز هویت می‌کند (HMAC). هر دو طرف باید کلید یکسان داشته باشند.', srv_test_hint:'۱۰ ثانیه به بسته‌های کلاینت گوش می‌دهد. همین‌جا اجرا را بزنید و هم‌زمان تست را روی کلاینت اجرا کنید.', no_tunnels:'هنوز تونلی نیست.', warnings:'هشدارها', upl_used_total:'مصرف پروکسی (کل)', upl_used_today:'مصرف پروکسی امروز', upl_used_month:'مصرف پروکسی این ماه', upl_used_hint:'بایت‌هایی که از پروکسی فرستاده شده (فریم‌های ارسال)؛ سربار TCP و پروتکل خود پروکسی شمرده نمی‌شود، پس مصرف واقعی کمی بیشتر است.', ps_pulled:'وصل: پنل مقابل از طریق تونلش pull می‌کند', upd_route:'مسیر آپدیت', upd_route_hint:'آپدیت از کجا دانلود شود. پیش‌فرض از تونل خود این سرور (اگر بالاست)؛ اگر نه از پروکسی SOCKS5 زیر؛ اگر هیچ‌کدام نشد مستقیم.', upd_via_tunnel:'اول از تونل محلی', upd_proxy:'پروکسی SOCKS5 (user:password@host:port، اختیاری)', upd_via:'از طریق', rv_title:'تست SOCKS5 معکوس', rv_listen:'پروکسی روی این سرور', rv_target:'مقصد در سمت ایران (host:port)', rv_test:'تست', rv_testing:'در حال تست…', rv_ok:'داده از تونل برگشت', rv_hint:'همان مسیری که برنامه‌ات می‌رود را طی می‌کند: پروکسی محلی، تصمیم سمت ایران (اول لیست مقصدهای مجاز، بعد اتصال) و بایت‌هایی که برمی‌گردد. مقصد باید در سمت ایران مجاز شده باشد.', rvs_proxy:'پروکسی محلی جواب داد', rvs_verdict:'سمت ایران قبول کرد و وصل شد', rvs_data:'داده برگشت', rve_proxy_down:'روی آدرس پروکسی معکوس چیزی گوش نمی‌دهد - تنظیم را ذخیره و تونل را ری‌استارت کن', rve_auth:'پروکسی نام کاربری/رمز را رد کرد', rve_denied:'ایران رد کرد: مقصد در «مقصدهای مجاز» آن نیست', rve_refused:'ایران نتوانست وصل شود: آنجا روی آن پورت چیزی گوش نمی‌دهد', rve_unreachable:'از سمت ایران جوابی نیامد: تونل قطع است، نام آنجا resolve نمی‌شود، یا سمت ایران آپدیت نیست / لیست مجازش خالی است', rve_general:'سمت ایران خطا گزارش کرد', rve_no_data:'وصل شد ولی سرویس چیزی برنگرداند (شاید TLS یا پروتکل دیگری می‌خواهد)', upd_tok:'توکن گیت‌هاب (ریپوی خصوصی)', upd_tok_hint:'توکن دسترسی شخصی با اجازه‌ی خواندن ریپو؛ توکن fine-grained فقط با Contents: read کافی است. فقط روی همین سرور (با مجوز 0600) ذخیره می‌شود، دیگر نمایش داده نمی‌شود و هرگز در خط فرمان نمی‌آید. خالی بگذار تا توکن ذخیره‌شده بماند.', upd_tok_del:'حذف توکن ذخیره‌شده', upd_tok_del_ask:'توکن ذخیره‌شده حذف شود؟ آپدیت از ریپوی خصوصی تا وقتی دوباره توکن نگذاری شکست می‌خورد.',
 sec_uplink:'مسیر ارسال (این سمت ← سرور)', f_uplink:'مسیر ارسال', h_uplink:'اسپوف مستقیم = بسته‌های با مبدأ جعلی، مثل قبل. از طریق پروکسی SOCKS5 = هر چه این سمت می‌فرستد با TCP از یک پروکسی محلی می‌گذرد؛ سرور همچنان با بسته‌های اسپوف‌شده جواب می‌دهد، پس پروکسی فقط ترافیک کوچک ارسال را حمل می‌کند.', up_direct:'اسپوف مستقیم', up_split:'از طریق پروکسی SOCKS5', f_upsport:'پورت ارسال سرور', h_upsport:'پورت TCP که سرور برای ارسال گوش می‌دهد (پذیرش ارسال روی TCP). پیش‌فرض 8443؛ باید روی سرور باز باشد.', f_upproxy:'آدرس پروکسی (host:port)', h_upproxy:'مثلاً 127.0.0.1:10808 (Xray). خالی = TCP ساده بدون پروکسی.', f_upuser:'نام کاربری پروکسی (اختیاری)', f_uppass:'رمز پروکسی (اختیاری)', h_uppass:'دیگر نمایش داده نمی‌شود. برای نگه‌داشتن رمز ذخیره‌شده خالی بگذار.', f_upconns:'تعداد اتصال ارسال (۱ تا ۴)', f_upack:'ادغام ACK (۱ تا ۸)', h_upack:'۱ = خاموش. مقدار بالاتر حجم پروکسی را کم می‌کند ولی سرعت گرفتنِ دانلود را کندتر می‌کند.', sec_uplink_srv:'شنونده‌ی ارسال', f_uplisten:'پذیرش ارسال روی TCP', up_off:'خاموش', up_on:'روشن', f_upport:'پورت TCP ارسال', h_upport:'این پورت TCP را در فایروال سرور / پنل ارائه‌دهنده باز کن. باید با پورت کلاینت یکی باشد (خودکار سینک می‌شود).', upl_title:'ارسال از طریق پروکسی', upl_state:'وضعیت', upl_up:'وصل', upl_down:'قطع', upl_rtt:'تأخیر رفت‌وبرگشت ارسال', upl_reconn:'اتصال مجدد', upl_share:'سهم پروکسی از دانلود', upl_mult:'صرفه‌جویی حجم', upl_test:'تست ارسال', upl_testing:'در حال تست…', upl_ok:'مسیر ارسال کار می‌کند', upl_srv:'شنونده‌ی ارسال', upl_clients:'اتصال‌های باز', upl_fails:'هندشیک‌های ناموفق', upl_port:'پورت', upl_fw:'این پورت TCP را در فایروال / پنل ارائه‌دهنده باز کن.', ust_proxy_reachable:'پروکسی در دسترس است', ust_proxy_connect:'اتصال به سرور برقرار شد', ust_handshake:'هندشیک (کلید پذیرفته شد)', ust_keepalive:'رفت‌وبرگشت', ue_proxy_unreachable:'پروکسی در دسترس نیست - Xray/V2Ray را روشن کن یا آدرس پروکسی را درست کن', ue_proxy_timeout:'پاسخی در زمان مقرر نیامد - پروکسی یا سرور جواب نمی‌دهد', ue_proxy_auth:'پروکسی نام کاربری/رمز را رد کرد', ue_proxy_rejected:'پروکسی اجازه‌ی اتصال به سرور را نداد', ue_server_port_closed:'پورت ارسال سرور بسته است - «پذیرش ارسال روی TCP» را در سرور روشن و پورت را در فایروالش باز کن', ue_proxy_protocol:'این آدرس یک پروکسی SOCKS5 نیست', ue_handshake_failed:'هندشیک شکست خورد - pre_shared_key فرق دارد یا این پورت، پورت ارسال Shadow Split نیست', ue_handshake_timeout:'هندشیک به موقع تمام نشد', ue_io:'خطای شبکه', hc_no_core:'هسته‌ی نصب‌شده ارسال split را ندارد', hh_no_core:'Update را اجرا کن تا هسته uplink_mode=split را پشتیبانی کند', hc_proxy_ok:'پروکسی ارسال {proxy} در دسترس است', hc_proxy_down:'پروکسی ارسال {proxy} در دسترس نیست', hh_proxy_down:'پروکسی (Xray/V2Ray) را روشن کن یا آدرس را در تنظیمات ارسال تونل درست کن', hc_no_stats:'هنوز آماری از ارسال نیست', hh_no_stats:'چند ثانیه بعد از (ری)استارت تونل صبر کن، بعد «تست ارسال» را بزن', hc_conns:'اتصال‌های ارسال وصل: {up} از {want}', hh_conns:'با «تست ارسال» ببین کدام مرحله خراب است (پروکسی، پورت سرور یا کلید)', hc_no_downlink:'هیچ بسته‌ی اسپوف‌شده‌ای از دانلود نرسیده', hh_no_downlink:'بسته‌های جعلی سرور به این میزبان نمی‌رسند: rp_filter را بررسی کن (net.ipv4.conf.all.rp_filter=0) و اینکه ارائه‌دهنده ترافیک اسپوف ورودی را دور نمی‌ریزد', hc_downlink_ok:'بسته‌های اسپوف‌شده‌ی دانلود می‌رسند', hc_rtt:'رفت‌وبرگشت ارسال از پروکسی {ms} میلی‌ثانیه', hc_share:'پروکسی {pct}٪ از بایت‌های دانلودشده را حمل می‌کند', hc_flaps:'ارسال {n} بار دوباره وصل شد', hh_flaps:'پروکسی یا مسیر تا سرور ناپایدار است', hc_listen_ok:'شنونده‌ی ارسال روی TCP {port} بالاست', hc_listen_down:'چیزی روی TCP {port} گوش نمی‌دهد', hh_listen_down:'تونل را ری‌استارت کن و آزاد بودن پورت را بررسی کن', hc_fw:'پورت TCP {port} را در فایروال / پنل ارائه‌دهنده باز کن', hh_fw:'کلاینت‌های split از طریق پروکسی خود به این پورت وصل می‌شوند', hc_srv_conns:'اتصال‌های ارسال باز: {n}', hh_srv_conns:'الان هیچ کلاینت split وصل نیست', hc_auth_failed:'{n} هندشیک ارسال ناموفق بود', hh_auth_failed:'کلاینتی با pre_shared_key اشتباه یا یک اسکنر به این پورت می‌زند', hc_mm_listen:'ارسال split اینجا روشن است ولی سرور برایش گوش نمی‌دهد', hh_mm_listen:'در سرور «پذیرش ارسال روی TCP» را روشن کن، یا این تونل را دوباره ذخیره کن تا سینک شود', hc_mm_port:'پورت ارسال فرق دارد: اینجا {here}، سرور {there}', hh_mm_port:'پورت ارسال را در هر دو طرف یکسان کن', hc_mm_key:'pre_shared_key با سرور فرق دارد (هندشیک ارسال شکست می‌خورد)', hh_mm_key:'کلید را از یک پنل به دیگری کپی کن',
 act_start_ok:'تونل %s شروع شد', act_stop_ok:'تونل %s متوقف شد', act_restart_ok:'تونل %s ری‌استارت شد', working:'در حال انجام…',
 adv_tuning:'تنظیمات پیشرفته کارایی و پایداری', adv_tuning_sub:'MTU، CWND، تلاش مجدد، RTO، تحمل جابجایی، ری‌استارت زمان‌بندی‌شده',
 up_direct_desc:'ارسال مستقیم با بسته‌های مبدأ جعلی به سرور.', up_split_desc:'ارسال آپ‌لینک از طریق یک پروکسی SOCKS5 دستی (مثل Xray).', up_bridge:'اتصال از طریق Bridge', up_bridge_desc:'ایمپورت WireGuard یا OpenVPN — ساخت و تست خودکار SOCKS5 محلی و اتصال به تونل.',
 br_title:'بریج یکپارچه (Bridge)', br_connect:'اتصال از طریق Bridge', br_disconnect:'قطع بریج', br_switch:'تغییر بریج', br_manage:'بریج', br_none:'هنوز بریج یکپارچه‌ای ساخته نشده است.', br_cta_title:'مسیر ارسال پایدارتر می‌خواهید؟', br_cta_hint:'کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn) را همین‌جا وارد کنید — Shadow Split آن را در namespace ایزوله بالا می‌آورد، عبور واقعی ترافیک را تست می‌کند و خودکار به آپ‌لینک تونل وصل می‌کند.',
 br_tab_new:'ایمپورت WG / OpenVPN', br_tab_exist:'انتخاب بریج موجود', br_name:'نام بریج (اختیاری)', br_name_ph:'خودکار (مثلاً br-main)', br_cfg_lbl:'کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn)', br_cfg_ph:'متن [Interface] ... یا پروفایل OpenVPN را بچسبانید یا فایل انتخاب کنید', br_load_file:'بارگذاری فایل .conf / .ovpn', br_detected:'تشخیص‌داده‌شده', br_user:'نام کاربری OpenVPN (در صورت نیاز)', br_pass:'رمز عبور OpenVPN (در صورت نیاز)', br_go:'اتصال و راستی‌آزمایی', br_connecting:'در حال راه‌اندازی VPN ایزوله و تست SOCKS5…', br_connected:'بریج راستی‌آزمایی شد و خودکار به تونل وصل گردید', br_connected_warn:'بریج به تونل وصل شد (تست اتصال هنوز کامل نشده — جزئیات را ببینید)', br_unlinked:'بریج قطع شد و تونل به حالت مستقیم برگشت', br_verify:'تست اتصال', br_verifying:'در حال تست…', br_restart:'ری‌استارت بریج', br_delete:'حذف بریج', br_del_ask:'بریج «%s» حذف شود؟ تونل‌های متصل به آن به حالت مستقیم برمی‌گردند.',
 br_st_healthy:'سالم', br_st_connecting:'در حال اتصال', br_st_starting:'در حال شروع', br_st_degraded:'ناپایدار', br_st_recovering:'در حال بازیابی', br_st_down:'قطع', br_st_stopped:'متوقف', br_st_error:'خطا',
 br_endpoint:'مقصد VPN', br_local:'پروکسی SOCKS5 داخلی', br_bound:'تونل‌های متصل', br_no_exist:'هنوز بریج ذخیره‌شده‌ای نیست — از تب ایمپورت یک کانفیگ WireGuard یا OpenVPN اضافه کنید.', br_pick:'انتخاب بریج', br_disc_stop:'اگر تونل دیگری از این بریج استفاده نمی‌کند، آن را هم متوقف کن',
 bridges:'بریج‌ها', br_page_sub:'مدیریت بریج‌های WireGuard و OpenVPN، لود بالانسر چندبریجی، میزان مصرف ترافیک و سلامت اتصال.',
 br_add:'افزودن بریج', br_test_all:'تست همه', br_options:'آپشن‌ها', br_bind_tun:'اتصال به تونل', br_start:'شروع', br_stop:'توقف',
 br_kpi_active:'بریج‌های سالم', br_kpi_usage:'میزان مصرف کل', br_kpi_conns:'اتصال‌های فعال', br_kpi_lb:'لود بالانسر',
 br_total_conns:'کل نشست‌ها', br_fails:'خطاها', br_share:'سهم ترافیک', br_usage:'مصرف و ترافیک', br_pool_in:'عضو لود بالانسر', br_pool_out:'خارج از لود بالانسر',
 br_lb_title:'لود بالانسر بریج‌ها (Load Balancer)', br_lb_hint:'ترافیک را بین چند بریج سالم پخش یا به صورت خودکار Failover کنید و از یک آدرس SOCKS5 محلی تحویل بگیرید.',
 br_lb_enable:'فعال‌سازی لود بالانسر', br_lb_mode:'استراتژی تقسیم بار', br_lb_port:'پورت SOCKS5 محلی',
 br_lb_m_failover:'پشتیبان خودکار (بر اساس اولویت)', br_lb_m_latency:'کمترین پینگ (Lowest Ping)', br_lb_m_fastest:'بهترین سرعت و کمترین پینگ (هوشمند)', br_lb_m_rr:'چرخشی (Round-Robin)', br_lb_m_lc:'کمترین اتصال (Least-Conn)', br_lb_m_weighted:'وزن‌دار (Weighted)', br_lb_m_aggregate:'تجمیع پهنای باند (Aggregate)',
 br_lb_sticky:'چسبندگی نشست (Sticky — هر کلاینت روی یک بریج)', br_lb_kill:'قطع اتصال‌های باز هنگام افتادن بریج',
 br_lb_adv:'تنظیمات پیشرفته Failover و زمان‌انتظار', br_lb_attempts:'تعداد تلاش Failover (۱ تا ۸)', br_lb_dial:'زمان‌انتظار اتصال (ms)', br_lb_total:'کل بودجه زمانی (ms)',
 br_lb_save:'ذخیره و اعمال', br_lb_verify:'تست لود بالانسر', br_lb_bind:'اتصال تونل به لود بالانسر', br_lb_pool_opt:'استخر لود بالانسر (Failover و تقسیم بار خودکار)',
 br_opt_title:'تنظیمات بریج', br_opt_weight:'وزن (۱ تا ۱۰۰)', br_opt_prio:'اولویت (۱ تا ۱۰۰، کمتر = اولویت بالاتر)', br_opt_inlb:'عضویت در استخر لود بالانسر', br_opt_mtu:'MTU (۰ = خودکار)', br_opt_port:'پورت SOCKS5 محلی', br_opt_probes:'آدرس‌های تست سلامت (هر خط host:port)',
 br_bind_title:'اتصال تونل به بریج', br_bind_pick:'تونل کلاینت', br_bind_none:'تونل کلاینت spoof برای اتصال موجود نیست.', br_bind_go:'اتصال و ری‌استارت تونل',
 br_empty_title:'هنوز هیچ بریجی تنظیم نشده است', br_empty_hint:'یک یا چند کانفیگ WireGuard (.conf) یا OpenVPN (.ovpn) وارد کنید تا پروکسی SOCKS5 ایزوله بسازد و با لود بالانسر مدیریت شود.',
 br_tab_configs:'کانفیگ‌های VPN', br_tab_lb:'لود بالانسر', br_tab_mon:'پایش و مصرف',
 br_import_multi:'افزودن گروهی VPN', br_import_sub:'چند فایل WireGuard (.conf) یا OpenVPN (.ovpn) را همزمان انتخاب کنید یا متن کانفیگ را پایین بچسبانید.',
 br_pick_files:'انتخاب چند فایل .conf / .ovpn', br_paste_add:'افزودن متن به لیست', br_queue:'کانفیگ‌های آماده ایمپورت', br_queue_empty:'یک یا چند فایل .conf / .ovpn از بالا انتخاب کنید، یا متن کانفیگ را بچسبانید و «افزودن» را بزنید.',
 br_add_all_lb:'افزودن همه به استخر لود بالانسر', br_auto_en_lb:'روشن کردن خودکار لود بالانسر', br_auto_bind:'اتصال به تونل کلاینت (اختیاری)', br_auto_bind_none:'فعلاً متصل نشود',
 br_import_go:'ایمپورت %s کانفیگ', br_imported_ok:'%s بریج با موفقیت اضافه شد', br_shared_auth:'نام کاربری و رمز OpenVPN (برای فایل‌های OpenVPN)',
 br_flow_in:'تونل‌های کلاینت', br_flow_lb:'لود بالانسر', br_flow_out:'استخر فعال', br_flow_no_tun:'تونلی متصل نیست', br_flow_no_pool:'عضوی در استخر نیست',
 br_lb_tunnels:'تونل‌های متصل به لود بالانسر', br_lb_tunnels_hint:'با زدن تیک هر تونل، مسیر ارسال (Uplink) آن مستقیم به این لود بالانسر وصل می‌شود.', br_lb_members:'اعضای استخر لود بالانسر', br_lb_members_hint:'تیک هر کانفیگ را بزنید تا وارد یا خارج از لود بالانسر شود.',
 br_lb_desc_failover:'از بریج سالم با بالاترین اولویت (عدد P کمتر) استفاده می‌کند و هنگام قطعی خودکار سوئیچ می‌شود.',
 br_lb_desc_latency:'همیشه اتصال جدید را به بریج سالمی می‌فرستد که کمترین پینگ (میلی‌ثانیه) را دارد و در صورت قطعی خودکار به بعدی سوئیچ می‌شود.',
 br_lb_desc_fastest:'حالت هوشمند: همزمان کمترین پینگ و کمترین شلوغی/بیشترین سرعت آزاد هر بریج را محاسبه می‌کند تا بهترین سرعت و کمترین پینگ را بدهد.',
 br_lb_desc_rr:'هر اتصال جدید را به صورت چرخشی و مساوی بین بریج‌های سالم پخش می‌کند.',
 br_lb_desc_lc:'اتصال جدید را به بریج سالمی می‌فرستد که کمترین اتصال فعال را دارد.',
 br_lb_desc_weighted:'ترافیک را بر اساس وزن (W) هر بریج بین آن‌ها تقسیم می‌کند.',
 br_lb_desc_aggregate:'بار را بر اساس نسبت پهنای باند لحظه‌ای به وزن، بین همه بریج‌های سالم تجمیع می‌کند.',
 br_uplink_strip:'مسیر ارسال (Uplink)', br_uplink_change:'تغییر مسیر', br_uplink_direct:'اسپوف مستقیم (پیش‌فرض)', br_uplink_manual:'پروکسی SOCKS5 دستی', br_manage_all:'مدیریت بریج‌ها',
 br_err_refused:'پورت SOCKS5 محلی هنوز در حال شنیدن نیست (سرویس بریج روی سرور لینوکس باید فعال باشد).', br_col_cfg:'کانفیگ', br_col_status:'وضعیت', br_col_checks:'تست‌ها', br_col_dl:'دانلود', br_col_ul:'آپلود', br_col_route:'مسیر دهی', br_avg_rtt:'میانگین پینگ', br_in_lb_short:'عضو LB', br_test_short:'تست', br_edit_short:'تنظیم',
 disconnected:'قطع', tb_pend:'در انتظار', clear_proxy_pass:'حذف رمز ذخیره‌شده (بدون رمز)', h_uppass_opt:'اختیاری — اگر پروکسی SOCKS5 رمز ندارد خالی بگذارید.',
 br_tab_tun:'تانل دیگر', br_tun_pick:'انتخاب تانل دیگر روی همین پنل به‌عنوان اپلینک SOCKS5', br_tun_none:'تانل کلاینت دیگری با پورت SOCKS5 روی این پنل وجود ندارد.',
 br_tun_card:'تانل‌های همین پنل (قابل استفاده به‌عنوان اپلینک)', br_tun_use:'استفاده به‌عنوان اپلینک', br_tun_lbl:'تانل',
 tun_test_card:'تست اتصال و اسپیدتست تانل', tun_link_test:'تست لینک', tun_quick_proxy:'پر کردن سریع از تانل دیگر:',
 upd_cancel:'توقف آپدیت', upd_cancel_ask:'آپدیت در حال اجرا متوقف شود؟ فرآیند بیلد فوراً قطع می‌شود.', upd_cancelled:'آپدیت متوقف شد',
 br_tab_direct:'اسپوف مستقیم', br_tab_manual:'پروکسی SOCKS5 دستی', up_path_title:'مسیر ارسال (Uplink)',
 br_direct_hint:'ارسال مستقیم بسته‌ها با IP جعلی (بدون پروکسی و بدون بریج). اگر بریجی متصل باشد قطع می‌شود.', br_direct_go:'تغییر به حالت مستقیم',
 br_manual_hint:'مسیر ارسال (آپ‌لینک) از طریق یک پروکسی SOCKS5 دلخواه (مثل Xray یا هر پروکسی محلی). اگر پروکسی رمز ندارد نام کاربری و رمز را خالی بگذارید.', br_manual_go:'ذخیره پروکسی SOCKS5',
 br_switched_direct:'به حالت اسپوف مستقیم تغییر کرد', br_switched_manual:'به پروکسی SOCKS5 دستی تغییر کرد',
}};
/* Global app state: current view, csrf token, last /api/overview payload, language, log filters... */
const S = {csrf:'', meta:null, ov:null, view:'overview', lang:'', logs:{name:'', level:'', q:'', n:300, auto:true}, modal:0, timer:null, logTimer:null};
S.lang = localStorage.getItem('lang') || ((navigator.language||'').toLowerCase().startsWith('fa') ? 'fa' : 'en');
if(!TR[S.lang]) S.lang = 'en';
/* i18n lookup: t('key') -> current-language string, falling back to English */
const t = k => ((TR[S.lang]||TR.en)[k] ?? TR.en[k] ?? k);

/* ---------- helpers ---------- */
/* ════ h() — the hyperscript DOM-builder used by every page/component below ════ */
function h(tag, attrs, ...kids){
  const e=document.createElement(tag);
  for(const [k,v] of Object.entries(attrs||{})){
    if(v===false||v==null) continue;
    if(k==='class') e.className=v; else if(k==='text') e.textContent=v;
    else if(k.startsWith('on')) e.addEventListener(k.slice(2),v);
    else if(k==='value'||k==='checked'||k==='disabled'||k==='selected') e[k]=v;
    else e.setAttribute(k,v===true?'':v);
  }
  for(const c of kids.flat(Infinity)){ if(c==null||c===false) continue; e.append(c.nodeType?c:document.createTextNode(String(c))); }
  return e;
}
/* Formatting helpers: bytes, rate, duration, time-of-day */
const fmtB=n=>{n=+n||0;const u=['B','KB','MB','GB','TB'];let i=0;while(n>=1024&&i<4){n/=1024;i++}return (i?n.toFixed(1):Math.round(n))+' '+u[i]};
const fmtR=n=>fmtB(n)+'/s';
const fmtD=s=>{s=Math.floor(+s||0);const d=Math.floor(s/86400),hh=Math.floor(s%86400/3600),m=Math.floor(s%3600/60);return d?`${d}d ${hh}h`:hh?`${hh}h ${m}m`:m?`${m}m ${s%60}s`:`${s}s`};
const fmtT=ts=>new Date(ts*1000).toLocaleTimeString([], {hour12:false});
function apiBase(){
  const p=(location.pathname||'/').replace(/\/index\.html$/,'').replace(/\/+$/,'');
  return p&&p!=='/'?p:'';
}
/* ════ api() — fetch wrapper: adds CSRF token, respects custom URL path prefix, parses JSON, redirects to login on 401 ════ */
async function api(method,path,body){
  const o={method,headers:{'Content-Type':'application/json'},credentials:'same-origin'};
  if(method!=='GET') o.headers['X-CSRF-Token']=S.csrf;
  if(body!==undefined) o.body=JSON.stringify(body);
  const url=path.startsWith('/api/')?(apiBase()+path):path;
  const r=await fetch(url,o);let j={};try{j=await r.json()}catch(e){}
  const uv=r.headers.get('X-UI-Version');
  if(uv&&UIV&&uv!==UIV&&!window.__rl){window.__rl=1;location.reload();return new Promise(()=>{})}
  if(r.status===401&&path!=='/api/login'){stopTimers();renderLogin();throw Object.assign(new Error('login'),{handled:true})}
  if(!r.ok) throw Object.assign(new Error(j.error||('HTTP '+r.status)),{data:j});
  return j;
}
/* "Dynamic Island" notification — same toast(msg,bad) signature as before, so every
   existing call site (save/start/stop/restart/delete/... ~100 of them) keeps working
   unchanged; only the presentation (floating glass pill, top-center) changed. */
function toast(msg,bad){
  let host=document.getElementById('toasts');
  if(!host){host=h('div',{id:'toasts','aria-live':'polite'});document.body.append(host)}
  const e=h('div',{class:'toast'+(bad?' bad':'')},ico(bad?'alert':'check'),h('span',{text:msg}));
  host.append(e);
  setTimeout(()=>{e.classList.add('out');e.addEventListener('animationend',()=>e.remove(),{once:true})},bad?6000:2800);
}
/* Clipboard-copy helper (used by "copy" buttons throughout) */
async function copy(text){
  let ok=false;
  try{if(navigator.clipboard&&window.isSecureContext){await navigator.clipboard.writeText(text);ok=true}}catch(e){}
  if(!ok){   // plain http, a self-signed page or a blocked permission: the old textarea route
    const ta=h('textarea',{readonly:'',class:'copyghost'});ta.value=text;document.body.append(ta);ta.focus();ta.select();
    try{ta.setSelectionRange(0,text.length);ok=document.execCommand('copy')}catch(e){ok=false}
    ta.remove();
  }
  toast(ok?t('copied'):t('copy_failed'),!ok);
  return ok;
}
/* Dark/light toggle (sidebar footer button) */
function toggleTheme(){UI.theme=effTheme()==='light'?'dark':'light';saveUI();applyUI();renderShell()}
function stopTimers(){clearInterval(S.timer);clearInterval(S.logTimer);S.timer=S.logTimer=null}
function fill(el,...kids){el.replaceChildren(...kids.flat(Infinity).filter(c=>c!=null&&c!==false))}
/* Sets <html lang>/<html dir> for the current language (RTL for fa) */
function applyLang(){document.documentElement.lang=S.lang;document.documentElement.dir=S.lang==='fa'?'rtl':'ltr'}

/* ---------- modal ---------- */
/* Generic modal/dialog system (.overlay + .modal), used by every *Modal() function below */
function openModal(content){
  closeModal();S.modal=1;
  const ov=h('div',{class:'overlay',id:'ovl',onclick:e=>{if(e.target===ov)closeModal()}},h('div',{class:'modal'},content));
  document.body.append(ov);return ov;
}
function closeModal(){const o=document.getElementById('ovl');if(o)o.remove();S.modal=0}
/* ---- Styled confirm dialog (openModal-based), for migrating destructive actions off
   the blocking native confirm() one at a time — see del() for the reference call. ---- */
function confirmModal(msg,confirmLabel,onYes,danger){
  const yes=btn({variant:danger?'danger':'primary',icon:danger?'alert':'check',label:confirmLabel,onclick:async()=>{
    yes.disabled=true;const ic=yes.firstChild;yes.replaceChild(spin(),ic);
    try{await onYes()}finally{closeModal()}
  }});
  openModal([h('p',{class:'hint',text:msg}),h('div',{class:'row acts'},yes,btn({label:t('cancel'),onclick:closeModal}))]);
}

/* ---------- login ---------- */
/* ════════════════════════ LOGIN PAGE ════════════════════════ */
function renderLogin(){
  stopTimers();
  const ex=document.getElementById('pw');if(ex&&ex.value&&document.querySelector('.loginwrap'))return;
  applyLang();closeModal();
  const root=document.getElementById('app');root.replaceChildren();
  const user=h('input',{type:'text',name:'username',autocomplete:'username',value:'admin',class:'sr',tabindex:'-1','aria-hidden':'true'});
  const pw=h('input',{type:'password',name:'password',id:'pw',autocomplete:'current-password',placeholder:t('password'),required:true});
  const err=h('div',{class:'err'});
  const chk=h('input',{type:'checkbox',checked:true,id:'rem'});
  const rem=h('label',{class:'rem'},chk,h('span',{text:t('remember')}));
  const submitBtn=btn({variant:'primary',icon:'login',label:t('login'),type:'submit'});
  const form=h('form',{method:'post',action:'#',autocomplete:'on'},user,h('label',{class:'f'},h('span',{text:t('password')}),pw),rem,err,submitBtn);
  form.addEventListener('submit',async e=>{e.preventDefault();err.textContent='';submitBtn.disabled=true;
    const ic=submitBtn.firstChild;submitBtn.replaceChild(spin(),ic);
    try{const r=await api('POST','/api/login',{password:pw.value,remember:chk.checked});S.csrf=r.csrf;boot()}
    catch(x){err.textContent=x.message;submitBtn.disabled=false;submitBtn.replaceChild(ic,submitBtn.firstChild)}});
  root.append(h('div',{class:'loginwrap'},h('div',{class:'login'},h('div',{class:'logo'},h('i',{class:'lmark lmark-lg','aria-hidden':'true'}),h('span',{},h('b',{text:'Shadow'}),' Split')),h('div',{class:'card'},form))));
  pw.focus();
}

/* ---------- shell ---------- */
/* Boot sequence: check session, load /api/meta, then render the shell (or fall back to login) */
async function boot(){
  try{
    const s=await api('GET','/api/session');S.csrf=s.csrf;
    S.meta=await api('GET','/api/meta');
  }catch(e){if(!e.handled)renderLogin();return}
  renderShell();
}
/* DEAD CODE: positions the old .dind bottom-dock indicator — matching dead-CSS note
   is in panel.css near "nav.dock". Only ever called via a resize listener that
   queries 'nav.dock', which current markup never creates. Safe to delete in Phase B. */
function placeDock(nav){
  if(!nav) return;
  const ind=nav.querySelector('.dind'),on=nav.querySelector('button.on'); if(!ind||!on) return;
  const old=window.__dnav;
  // start the new indicator exactly where the old one was (no transition), THEN move it
  ind.style.transition='none';
  if(old){ind.style.left=old.l+'px';ind.style.width=old.w+'px'}
  const L=on.offsetLeft,W=on.offsetWidth;
  if(!old){ind.style.left=L+'px';ind.style.width=W+'px'}
  void ind.offsetWidth;
  ind.style.transition='';
  if(old) requestAnimationFrame(()=>{ind.style.left=L+'px';ind.style.width=W+'px'});
  window.__dnav={l:L,w:W};
}
addEventListener('resize',()=>{const n=document.querySelector('nav.dock');if(n){window.__dnav=null;placeDock(n)}});
/* ---------- app shell: sidebar + top bar (bottom nav on phones) ---------- */
/* Inline SVG icon library (CLAUDE.md requires icons = inline SVG, no icon fonts/sprites) */
const ICONS={
  check:'M4 12l5 5L20 6',
  alert:'M12 2L2 20h20L12 2z M12 9v5 M12 17h.01',
  login:'M15 3h4a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2h-4 M10 17l5-5-5-5 M15 12H3',
  overview:'M3 3h7v7H3z M14 3h7v7h-7z M14 14h7v7h-7z M3 14h7v7H3z',
  tunnels:'M7 7h13 M16 3l4 4-4 4 M17 17H4 M8 13l-4 4 4 4',
  bridges:'M4 7a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M14 7a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M9 17a3 3 0 1 0 6 0 3 3 0 0 0-6 0z M7 10v2a2 2 0 0 0 2 2h6a2 2 0 0 0 2-2v-2 M12 14v0',
  events:'M4 6h16 M4 12h16 M4 18h10',
  logs:'M4 5h16v14H4z M7 10l3 2-3 2 M12 15h5',
  health:'M3 12h4l2-6 4 12 2-6h6',
  diagnose:'M11 4a7 7 0 1 0 0 14 7 7 0 0 0 0-14z M20 20l-4-4',
  settings:'M4 7h9 M17 7h3 M4 17h3 M11 17h9 M15 4v6 M9 14v6',
  chev:'M15 6l-6 6 6 6',
  sun:'M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8z M12 2v2 M12 20v2 M4.9 4.9l1.4 1.4 M17.7 17.7l1.4 1.4 M2 12h2 M20 12h2 M4.9 19.1l1.4-1.4 M17.7 6.3l1.4-1.4',
  moon:'M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z',
  out:'M9 4H5v16h4 M16 8l4 4-4 4 M20 12H9',
  more:'M5 12h.01 M12 12h.01 M19 12h.01',
  history:'M3 12a9 9 0 1 0 3-6.7 M3 4v5h5 M12 7v5l3 2',
  cpu:'M6 6h12v12H6z M9 9h6v6H9z M9 2v4 M15 2v4 M9 18v4 M15 18v4 M2 9h4 M2 15h4 M18 9h4 M18 15h4',
  ram:'M3 8h18v8H3z M7 8v8 M11 8v8 M15 8v8',
  disk:'M4 6c0-1.7 3.6-3 8-3s8 1.3 8 3-3.6 3-8 3-8-1.3-8-3z M4 6v12c0 1.7 3.6 3 8 3s8-1.3 8-3V6',
  clock:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z M12 7v5l3 2',
  restart:'M20 12a8 8 0 1 1-2.3-5.7 M20 4v5h-5',
  net:'M3 17l6-6 4 4 8-8 M15 7h6v6',
  plus:'M12 5v14 M5 12h14',
  globe:'M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18z M3 12h18 M12 3c3 3.5 3 14.5 0 18 M12 3c-3 3.5-3 14.5 0 18',
  send:'M21 3L3 11l7 3 3 7z M10 14l11-11',
  shield:'M12 3l8 3v6c0 5-3.5 8-8 9-4.5-1-8-4-8-9V6z',
  download:'M12 4v11 M7 11l5 5 5-5 M4 20h16',
  brush:'M4 20c3 0 5-1 5-4a3 3 0 0 0-3-3c-2 0-2 3-2 4 0 1-1 3 0 3z M9 13l9-9a2.1 2.1 0 0 1 3 3l-9 9',
  panel:'M3 4h18v16H3z M3 9h18 M8 9v11'
};
/* Wraps an ICONS entry in an <svg class="ico"> */
function ico(n){
  const ns='http://www.w3.org/2000/svg',sv=document.createElementNS(ns,'svg'),p=document.createElementNS(ns,'path');
  sv.setAttribute('viewBox','0 0 24 24');sv.setAttribute('class','ico');sv.setAttribute('aria-hidden','true');
  p.setAttribute('d',ICONS[n]||'');sv.append(p);return sv;
}
/* ---- Shared button builder (btn()) — gradient/icon/loading-spinner button used by
   new/updated call sites; existing raw h('button',{class:'btn ...'}) calls keep
   working unchanged (base .btn/.pri/.dng CSS applies to both). ---- */
function spin(){return h('span',{class:'spin','aria-hidden':'true'})}
/* Swaps a btn()-built button's leading icon for a spinner (and back), for buttons
   whose busy state is driven by polling rather than a single awaited click. */
function setBtnIcon(el,name,loading){const cur=el.firstChild;if(!cur)return;el.replaceChild(loading?spin():ico(name),cur)}
function btn(o){
  o=o||{};
  const cls=['btn',o.variant==='primary'?'pri':o.variant==='danger'?'dng':'',o.sm?'sm':'',o.cls||''].filter(Boolean).join(' ');
  const kids=[];
  if(o.loading) kids.push(spin());
  else if(o.icon) kids.push(ico(o.icon));
  if(o.label!=null) kids.push(h('span',{text:o.label}));
  return h('button',{class:cls,type:o.type||'button',onclick:o.loading?null:o.onclick,disabled:o.disabled||o.loading,title:o.title},...kids);
}
/* Top-level nav items + sidebar/bottom-nav collapsed-state helpers */
const NAV=['overview','tunnels','bridges','history','events','logs','health','diagnose','settings'];
const navLabel=v=>t(v==='events'?'ev_tab':v);
const sideState=()=>{try{return localStorage.getItem('side')==='collapsed'?'collapsed':'open'}catch(e){return 'open'}};
async function doLogout(){try{await api('POST','/api/logout',{})}catch(e){}stopTimers();renderLogin()}
/* Refreshes the top bar's live status (role, up/down tunnel count) without a full re-render */
function updateTop(){
  const el=document.getElementById('tstat');if(!el||!S.ov) return;
  const ts=S.ov.tunnels||[];
  let up=0,pend=0,dn=0;
  for(const x of ts){const st=tunState(x);if(st==='active')up++;else if(st==='pending')pend++;else dn++}
  el.replaceChildren(...(ts.length?[
    up>0&&h('span',{class:'pill sm ok',text:up+' '+t('tb_up')}),
    pend>0&&h('span',{class:'pill sm warn',text:pend+' '+t('tb_pend')}),
    dn>0&&h('span',{class:'pill sm bad',text:dn+' '+t('tb_down')})
  ].filter(Boolean):[]));
}
/* ════ APP SHELL — sidebar + top bar + bottom nav, rebuilt on every navigation ════ */
function renderShell(){
  applyLang();
  const root=document.getElementById('app');root.replaceChildren();
  const go=v=>{S.view=v;renderShell()};
  const item=v=>h('button',{class:S.view===v?'on':'',title:navLabel(v),onclick:()=>go(v)},ico(v),h('span',{class:'lbl',text:navLabel(v)}));
  const light=document.documentElement.getAttribute('data-theme')==='light';
  const flipLang=()=>{S.lang=S.lang==='fa'?'en':'fa';localStorage.setItem('lang',S.lang);renderShell()};
  const foot=(ic,label,fn,cls)=>h('button',{class:'sfb'+(cls?' '+cls:''),title:label,onclick:fn},ico(ic),h('span',{class:'lbl',text:label}));
  const side=h('aside',{class:'side'},
    h('div',{class:'brand',dir:'ltr'},h('i',{class:'lmark','aria-hidden':'true'}),h('span',{class:'lbl'},h('b',{text:'Shadow'}),' Split')),
    h('nav',{class:'sidenav'},NAV.map(item)),
    h('div',{class:'sidefoot'},
      foot(light?'moon':'sun',light?t('th_dark'):t('th_light'),toggleTheme),
      foot('globe',S.lang==='fa'?'EN':'FA',flipLang),
      foot('out',t('logout'),doLogout,'dng'),
      h('button',{class:'collapse',title:t('side_collapse'),onclick:()=>{try{localStorage.setItem('side',sideState()==='open'?'collapsed':'open')}catch(e){}renderShell()}},ico('chev'))));
  const top=h('header',{class:'tb'},
    h('h1',{class:'pt',text:navLabel(S.view)}),
    h('span',{class:'tag',text:S.meta.role||'?'}),
    h('div',{class:'tstat',id:'tstat'}),
    h('div',{class:'sp'}));
  const more=()=>openModal([h('h3',{text:t('nav_more')}),
    h('div',{class:'stack'},['history','events','logs','health','diagnose'].map(v=>h('button',{class:'btn'+(S.view===v?' pri':''),onclick:()=>{closeModal();go(v)}},ico(v),h('span',{text:' '+navLabel(v)}))),
      h('button',{class:'btn',onclick:()=>{closeModal();toggleTheme()}},ico(light?'moon':'sun'),h('span',{text:' '+(light?t('th_dark'):t('th_light'))})),
      h('button',{class:'btn',onclick:()=>{closeModal();flipLang()}},ico('globe'),h('span',{text:' '+(S.lang==='fa'?'EN':'FA')})),
      h('button',{class:'btn dng',onclick:()=>{closeModal();doLogout()}},ico('out'),h('span',{text:' '+t('logout')}))),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
  const bnav=h('nav',{class:'bnav'},['overview','tunnels','bridges','settings'].map(item),
    h('button',{class:['history','events','logs','health','diagnose'].includes(S.view)?'on':'',onclick:more},ico('more'),h('span',{class:'lbl',text:t('nav_more')})));
  root.append(h('div',{class:'app'+(sideState()==='collapsed'?' collapsed':'')},side,h('div',{class:'mainc'},top,h('main',{class:'wrap v-'+S.view,id:'main'}))),bnav);
  stopTimers();updateTop();showView();
}
/* ════ ROUTER — dispatches S.view to the matching viewXxx() page renderer, mounts into #main ════ */
function showView(){
  const m=document.getElementById('main');if(!m) return;
  const viewChanged=(S.lastView!==S.view);
  S.lastView=S.view;
  if(S.noEnter){S.noEnter=0}else if(viewChanged){m.classList.remove('enter');void m.offsetWidth;m.classList.add('enter');
  clearTimeout(S.enterT);S.enterT=setTimeout(()=>m.classList.remove('enter'),260)}
  if(S.view==='history') return viewHistory(m);
  if(S.view==='logs') return viewLogs(m);
  if(S.view==='health') return viewHealth(m);
  if(S.view==='diagnose') return viewDiagnose(m);
  if(S.view==='settings') return viewSettings(m);
  // One refresh loop per view: callers (actions, edits, tabs) re-enter here, so
  // clear the previous interval first or every call would add another one.
  stopTimers();
  const tick=async()=>{
    if(document.hidden||S.modal||S.ticking) return;
    S.ticking=1;
    try{
      try{S.ov=await api('GET','/api/overview');S.lastTick=Date.now()}catch(e){return}
      updateTop();
      refreshPings(); if(S.view==='tunnels') refreshAgent();
      const fe=document.activeElement;
      if(fe&&m.contains(fe)&&/^(SELECT|INPUT|TEXTAREA)$/.test(fe.tagName)&&fe.type!=='checkbox') return;
      // Never swap the DOM under a pressed mouse/finger: the click would land on
      // a replaced button and never fire.
      if(S.press&&Date.now()-S.press<4000) return;
      if(S.hov&&Date.now()-S.hov<2500) return;   // reading a chart tooltip: do not redraw under the pointer
      const sy=window.scrollY; (S.view==='tunnels'?viewTunnels:S.view==='bridges'?viewBridges:S.view==='events'?viewEvents:viewOverview)(m); window.scrollTo(0,sy);
    }finally{S.ticking=0}
  };
  S._tick=tick;
  if(S.ov)(S.view==='tunnels'?viewTunnels:S.view==='bridges'?viewBridges:S.view==='events'?viewEvents:viewOverview)(m);   // paint at once from the last data; the tick refreshes it
  else m.replaceChildren(S.view==='tunnels'?skelTunnels():S.view==='events'?skelEvents():skelOverview());   // first load ever: nothing cached yet
  tick();S.timer=setInterval(tick,5000);
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden&&S._tick&&S.meta&&Date.now()-(S.lastTick||0)>4000)S._tick()});
document.addEventListener('pointerdown',()=>{S.press=Date.now()},true);
document.addEventListener('pointerup',()=>{setTimeout(()=>{S.press=0},250)},true);
document.addEventListener('pointercancel',()=>{S.press=0},true);

/* ---------- overview ---------- */
/* ════════════════════════ CHARTS — hand-built SVG line charts, no canvas/no library ════════════════════════ */
let CHART_UID=0;
function smoothPath(pts){
  // Catmull-Rom spline through the points, emitted as cubic beziers, so the
  // sparkline reads as a soft curve with no sharp corners or peaks.
  if(pts.length<2) return '';
  if(pts.length===2) return 'M'+pts[0][0]+','+pts[0][1]+' L'+pts[1][0]+','+pts[1][1];
  const T=1/6;
  let d='M'+pts[0][0].toFixed(2)+','+pts[0][1].toFixed(2);
  for(let i=0;i<pts.length-1;i++){
    const p0=pts[i-1]||pts[i],p1=pts[i],p2=pts[i+1],p3=pts[i+2]||p2;
    const c1x=p1[0]+(p2[0]-p0[0])*T,c1y=p1[1]+(p2[1]-p0[1])*T;
    const c2x=p2[0]-(p3[0]-p1[0])*T,c2y=p2[1]-(p3[1]-p1[1])*T;
    d+=' C'+c1x.toFixed(2)+','+c1y.toFixed(2)+' '+c2x.toFixed(2)+','+c2y.toFixed(2)+' '+p2[0].toFixed(2)+','+p2[1].toFixed(2);
  }
  return d;
}
function miniChart0(vals,opts){
  opts=opts||{};
  const ns='http://www.w3.org/2000/svg',W=260,H=72,id='mc'+(++CHART_UID);
  const svg=document.createElementNS(ns,'svg');
  svg.setAttribute('viewBox',`0 0 ${W} ${H}`);svg.setAttribute('preserveAspectRatio','none');
  svg.setAttribute('class','mchart'+(opts.cls?(' '+opts.cls):''));
  const vv=((vals||[]).filter(v=>typeof v==='number'&&isFinite(v)));
  const defs=document.createElementNS(ns,'defs');
  const grad=document.createElementNS(ns,'linearGradient');grad.setAttribute('id',id);grad.setAttribute('x1','0');grad.setAttribute('y1','0');grad.setAttribute('x2','0');grad.setAttribute('y2','1');
  const s1=document.createElementNS(ns,'stop');s1.setAttribute('offset','0%');s1.setAttribute('class','gs1');
  const s2=document.createElementNS(ns,'stop');s2.setAttribute('offset','100%');s2.setAttribute('class','gs2');
  grad.append(s1,s2);defs.append(grad);svg.append(defs);
  if(vv.length<2){
    const fl=document.createElementNS(ns,'line');fl.setAttribute('x1','0');fl.setAttribute('y1',H-4);fl.setAttribute('x2',W);fl.setAttribute('y2',H-4);fl.setAttribute('class','mflat');svg.append(fl);
    return svg;
  }
  let max=1e-9,sum=0;for(const v of vv){if(v>max)max=v;sum+=v;}
  const n=vv.length,pad=5,span=H-pad*2,yof=v=>H-pad-(v/max)*span;
  const pts=vv.map((v,i)=>[(i/(n-1)*W),yof(v)]);
  const sp=smoothPath(pts);
  if(opts.fill!==false){const ap=document.createElementNS(ns,'path');ap.setAttribute('d',sp+' L'+W+','+H+' L0,'+H+' Z');ap.setAttribute('fill',`url(#${id})`);ap.setAttribute('class','marea');svg.append(ap)}
  const my=yof(sum/n);
  const bl=document.createElementNS(ns,'line');bl.setAttribute('x1','0');bl.setAttribute('y1',my.toFixed(2));bl.setAttribute('x2',W);bl.setAttribute('y2',my.toFixed(2));bl.setAttribute('class','mbase');svg.append(bl);
  const pa=document.createElementNS(ns,'path');pa.setAttribute('d',sp);pa.setAttribute('fill','none');pa.setAttribute('class','mline');svg.append(pa);
  return svg;
}
function miniChart(vals,opts){const svg=miniChart0(vals,opts);if((opts||{}).step)svg.dataset.step=opts.step;if((opts||{}).end)svg.dataset.end=opts.end;hoverChart(svg,[{vals:vals,fmt:(opts||{}).fmt}]);return svg}
function hoverChart(svg,series){
  const isn=v=>typeof v==='number'&&isFinite(v);
  const n=Math.max(...series.map(x=>(x.vals||[]).length));
  if(!(n>=2)) return;
  const ns='http://www.w3.org/2000/svg',W=svg.viewBox.baseVal.width,H=svg.viewBox.baseVal.height;
  const line=document.createElementNS(ns,'line');line.setAttribute('class','xhair');line.setAttribute('y1','0');line.setAttribute('y2',String(H));line.style.display='none';svg.append(line);
  let tip=document.getElementById('ctip');if(!tip){tip=h('div',{id:'ctip',class:'ctip'});document.body.append(tip)}
  svg.classList.add('hv');
  svg.addEventListener('pointermove',e=>{
    const r=svg.getBoundingClientRect(),x=Math.min(1,Math.max(0,(e.clientX-r.left)/Math.max(1,r.width))),i=Math.round(x*(n-1));
    const px=(i/(n-1)*W).toFixed(1);line.setAttribute('x1',px);line.setAttribute('x2',px);line.style.display='';
    const step=+svg.dataset.step||((S.ov&&S.ov.step)||5),ago=(n-1-i)*step,endT=+svg.dataset.end||0;
    const when=endT?new Date((endT-ago)*1000).toLocaleString([],{hour12:false,month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'}):(ago?fmtD(ago)+' '+t('ago'):t('c_now'));
    tip.replaceChildren(h('div',{class:'tt',text:when}),...series.map(sr=>{const arr=sr.vals||[];const idx=arr.length===n?i:Math.round(i*(arr.length-1)/Math.max(1,n-1));const v=arr[idx];
      return h('div',{class:'tl'},sr.name?h('i',{class:'tdot '+(sr.cls||'')}):null,h('span',{text:(sr.name?sr.name+'  ':'')+(isn(v)?(sr.fmt?sr.fmt(v):Math.round(v*100)/100):'—')}))}));
    tip.style.display='block';
    const tw=tip.offsetWidth,th=tip.offsetHeight;
    tip.style.left=Math.max(8,Math.min(innerWidth-tw-8,e.clientX+14))+'px';
    tip.style.top=Math.max(8,Math.min(innerHeight-th-8,e.clientY+14))+'px';
    S.hov=Date.now();
  });
  svg.addEventListener('pointerleave',()=>{line.style.display='none';tip.style.display='none';S.hov=0});
}
/* Mean/last-value summary line under a mini chart */
function chartStats(vals,fmt){
  fmt=fmt||(v=>Math.round(v).toLocaleString());
  const vv=(vals||[]).filter(v=>typeof v==='number'&&isFinite(v));
  if(!vv.length) return h('div',{class:'cstats'},h('span',{text:t('cavg')+' —'}),h('span',{text:t('cpeak')+' —'}));
  const avg=vv.reduce((a,b)=>a+b,0)/vv.length,peak=Math.max(...vv);
  return h('div',{class:'cstats'},h('span',{text:t('cavg')+' '+fmt(avg)}),h('span',{text:t('cpeak')+' '+fmt(peak)}));
}
/* Small stat card with an inline mini chart (Overview grid) */
function statCard(label,val,sub,vals,cls,fmt){
  return h('div',{class:'card stat'},
    h('div',{class:'lbl',text:label}),
    h('div',{class:'big',text:val}),
    h('div',{class:'lbl sub',text:sub||' '}),
    h('div',{class:'chartwrap'},miniChart(vals,{cls})),
    chartStats(vals,fmt));
}
/* System-load card (Overview) */
function loadCard(sy,vals){
  const l=(Array.isArray(sy.load)&&sy.load.length===3)?sy.load:[0,0,0];
  const cores=Math.max(1,sy.cores||1);
  // load average is a queue length; relative to the core count it is a
  // utilisation: 1.0 on a 2-core box = 50% busy, >100% = work is queuing.
  const pct=Math.round(100*l[0]/cores);
  return h('div',{class:'card stat'},
    h('div',{class:'lbl',text:t('load')}),
    h('div',{class:'big',text:l[0].toFixed(2)}),
    h('div',{class:'lbl sub',text:'5m '+l[1].toFixed(2)+' · 15m '+l[2].toFixed(2)+' · '+cores+' '+t('cores')+' ('+pct+'%)'}),
    h('div',{class:'chartwrap'},miniChart(vals,{})),
    chartStats(vals,v=>v.toFixed(2)),
    h('div',{class:'lbl sub',text:t('uptime')+': '+fmtD(sy.uptime)}));
}
/* Network throughput card (Overview) */
function netBox(o){
  const sy=o.system||{},n=sy.net,nh=o.net_history||{};
  if(!n) return null;
  const peak=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?Math.max(...v):0};
  const avg=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?v.reduce((p,c)=>p+c,0)/v.length:0};
  return h('div',{class:'card netbox'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('net_title')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:n.iface+' · '+t('net_whole')})),
    h('div',{class:'trow'},
      h('div',{class:'titem'},h('span',{class:'lbl up',text:'↑ '+t('upload')}),h('span',{class:'v',text:fmtR(n.tx)})),
      h('div',{class:'titem'},h('span',{class:'lbl dn',text:'↓ '+t('download')}),h('span',{class:'v',text:fmtR(n.rx)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('net_peak')}),h('span',{class:'v sm',text:'↑ '+fmtR(peak(nh.tx))+'  ↓ '+fmtR(peak(nh.rx))})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('net_avg')}),h('span',{class:'v sm',text:'↑ '+fmtR(avg(nh.tx))+'  ↓ '+fmtR(avg(nh.rx))}))),
    h('div',{class:'chartwrap dual'},miniChart(nh.tx,{cls:'up'}),miniChart(nh.rx,{cls:'dn'})),
    h('div',{class:'trow sm'},
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('sent')+' · '+t('net_boot')}),h('span',{class:'v sm',text:fmtB(n.tx_total||0)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('received')+' · '+t('net_boot')}),h('span',{class:'v sm',text:fmtB(n.rx_total||0)}))),
    h('div',{class:'hint',text:t('net_hint')}));
}
// A running service is only "active" once authenticated packets flow; before that it is "pending" (waiting for the other side).
/* Tunnel status classifier: active/pending/disconnected/failed (strict two-way check) */
function tunState(x){
  if(x.active!=='active') return x.active;
  const c=x.config||{}, now=S.ov.now, q=x.arq||{}, u=x.uplink||{};
  if(x.role==='client'&&c.uplink_mode==='split'&&Object.keys(u).length&&((u.uplink_connected||0)===0)) return 'disconnected';
  const tw=(x.last_twoway!=null)?x.last_twoway:x.last_established;
  const twFresh=!!(tw&&now-tw<120);
  const liveNow=(q.bytes_rx||0)>0||(q.rtt_samples||0)>0||((q.established||0)>0&&(q.bytes_tx||0)>0);
  const splitLive=(x.role==='client'&&c.uplink_mode==='split'&&(u.uplink_connected||0)>0&&(u.uplink_rtt_ms||0)>0);
  if(x.syn_stalled&&!twFresh&&!liveNow) return 'disconnected';
  if(twFresh||liveNow||splitLive) return 'active';
  return 'pending';
}
/* Small coloured status pill (.pill), used throughout */
function pill(a){
  const m={active:'ok',failed:'bad',disconnected:'bad',activating:'warn',pending:'warn',inactive:''};
  const cls=m[a]||'warn';
  return h('span',{class:'pill '+cls+(a==='active'?' beat':''),title:a==='pending'?t('pending_hint'):null},a==='active'&&h('i',{class:'hb'}),t(a));
}
/* ---------- dashboard building blocks (cards with icon header, big number, AVG/PEAK, area chart) ---------- */
/* ".pc" dashboard-card shell (icon + title + body), used on stat/tunnel-detail pages */
function pcard(ic,title,right,...kids){
  return h('div',{class:'pc'},h('div',{class:'pch'},ic&&ico(ic),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),right||null),...kids);
}
/* Big-number stat tile with its own mini chart (tunnel detail page) */
function bigStat(ic,label,val,unit,sub,vals,fmt,cls){
  return h('div',{class:'pc stat2'},
    h('div',{class:'pch'},ico(ic),h('span',{class:'pct',text:label})),
    h('div',{class:'bigv'},h('span',{class:'n',text:val}),unit?h('span',{class:'u',text:unit}):null),
    h('div',{class:'lbl subl',text:sub||' '}),
    chartStats(vals,fmt),
    h('div',{class:'chartwrap'},miniChart(vals,{cls,fmt})));
}
/* Combined upload+download SVG chart (tunnel detail page) */
function dualChart(up,dn,ex){
  const ns='http://www.w3.org/2000/svg',W=600,H=170,id='dc'+(++CHART_UID);
  const svg=document.createElementNS(ns,'svg');
  svg.setAttribute('viewBox',`0 0 ${W} ${H}`);svg.setAttribute('preserveAspectRatio','none');svg.setAttribute('class','dchart');
  const clean=a=>(a||[]).filter(v=>typeof v==='number'&&isFinite(v));
  const A=clean(up),B=clean(dn),all=A.concat(B);
  const mkel=(tag,attrs)=>{const e=document.createElementNS(ns,tag);for(const k in attrs)e.setAttribute(k,attrs[k]);return e};
  if(Math.max(A.length,B.length)<2){svg.append(mkel('line',{x1:0,y1:H-6,x2:W,y2:H-6,class:'mflat'}));return svg}
  const max=Math.max(...all,1e-9),pad=8,yof=v=>H-pad-(v/max)*(H-pad*2);
  const defs=mkel('defs',{});
  for(const c of ['up','dn']){const g=mkel('linearGradient',{id:id+c,x1:0,y1:0,x2:0,y2:1});g.append(mkel('stop',{offset:'0%',class:c+'1'}),mkel('stop',{offset:'100%',class:c+'2'}));defs.append(g)}
  svg.append(defs);
  const draw=(vals,c)=>{if(vals.length<2)return;const n=vals.length,pts=vals.map((v,i)=>[i/(n-1)*W,yof(v)]),sp=smoothPath(pts);
    svg.append(mkel('path',{d:sp+' L'+W+','+H+' L0,'+H+' Z',fill:`url(#${id+c})`,class:'darea'}),mkel('path',{d:sp,class:'dline '+c,fill:'none'}))};
  for(let i=1;i<4;i++)svg.append(mkel('line',{x1:0,x2:W,y1:(H*i/4).toFixed(1),y2:(H*i/4).toFixed(1),class:'dgrid'}));
  draw(A,'up');draw(B,'dn');
  const avg=all.reduce((p,c)=>p+c,0)/all.length;svg.append(mkel('line',{x1:0,x2:W,y1:yof(avg).toFixed(1),y2:yof(avg).toFixed(1),class:'dbase'}));
  if(ex&&ex.step)svg.dataset.step=ex.step;if(ex&&ex.end)svg.dataset.end=ex.end;
  hoverChart(svg,[{vals:up,name:t('upload'),fmt:fmtR,cls:'up'},{vals:dn,name:t('download'),fmt:fmtR,cls:'dn'}]);
  return svg;
}
function avgOf(a){const v=(a||[]).filter(x=>typeof x==='number'&&isFinite(x));return v.length?v.reduce((p,c)=>p+c,0)/v.length:0}
/* Upload/download speed card (tunnel detail page) */
function speedCard(title,note,upNow,dnNow,upH,dnH,sent,recv,hint){
  const cell=(l,v)=>h('div',{class:'fcell'},h('span',{class:'lbl',text:l}),h('b',{text:v}));
  return h('div',{class:'pc speedc'},
    h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),
      h('span',{class:'rt up'},h('i',{class:'sw up'}),h('span',{class:'lbl',text:t('upload')}),h('b',{text:upNow})),
      h('span',{class:'rt dn'},h('i',{class:'sw dn'}),h('span',{class:'lbl',text:t('download')}),h('b',{text:dnNow}))),
    note?h('div',{class:'lbl',text:note}):null,
    h('div',{class:'chartwrap wide'},dualChart(upH,dnH)),
    h('div',{class:'frow'},cell(t('sent'),sent),cell(t('received'),recv),cell(t('avg_win'),'↑ '+fmtR(avgOf(upH))+'  ↓ '+fmtR(avgOf(dnH)))),
    hint?h('div',{class:'hint',text:hint}):null);
}
/* Navigates to one tunnel's detail page */
function openTunnel(name){S.tun=name;S.view='tunnels';renderShell()}
/* Tunnel list card (Overview) */
function tunList(o){
  const rows=o.tunnels.map(x=>h('button',{class:'trw',onclick:()=>openTunnel(x.name)},
    h('i',{class:'dot '+({active:'ok',pending:'warn'}[tunState(x)]||'bad')}),
    h('span',{class:'nm'},h('b',{text:x.name}),h('span',{class:'lbl',text:t(x.role)+' · '+(x.active==='active'?fmtD(x.uptime):t(x.active))+(tunState(x)==='pending'?' · '+t('pending'):'')+(x.uptime24!=null?' · 24h '+x.uptime24+'%':'')})),
    h('span',{class:'grow'}),
    h('span',{class:'rates'},h('span',{class:'up'},h('i',{class:'sw up'}),'↑ '+fmtR(x.tx)),h('span',{class:'dn'},h('i',{class:'sw dn'}),'↓ '+fmtR(x.rx)))));
  return pcard('tunnels',t('tunnels'),h('button',{class:'btn sm',onclick:()=>{S.view='tunnels';renderShell()},text:t('open_all')}),
    rows.length?h('div',{class:'tlist'},rows):h('div',{class:'hint',text:t('no_tunnels')}));
}
/* ---- Skeleton loaders: shimmering placeholders shown while a page's first (or
   range-changing) fetch is in flight — not on the quiet 3s/60s background refresh. ---- */
function skel(cls){return h('div',{class:'pc skel'+(cls?' '+cls:'')})}
function skelOverview(){return h('div',{class:'stack'},
  h('div',{class:'statgrid'},skel(),skel(),skel(),skel()),
  h('div',{class:'duo'},skel('tall'),skel('tall')))}
function skelHistory(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  h('div',{class:'statgrid'},skel(),skel(),skel(),skel()),
  skel('tall'),
  h('div',{class:'duo'},skel('tall'),skel()),
  h('div',{class:'duo'},skel(),skel()))}
function skelTunnels(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  h('div',{class:'duo'},skel('tall'),skel('tall')))}
function skelEvents(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('span',{class:'grow'})),
  skel(),skel())}
function skelLogs(){return h('div',{class:'stack'},h('div',{class:'row'},
  h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('span',{class:'grow'}),h('div',{class:'skel skelchip'})),
  skel('tall'))}
function skelSettings(){return h('div',{class:'stack'},
  h('div',{class:'row'},h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'}),h('div',{class:'skel skelchip'})),
  skel('tall'))}
/* ════════════════════════ OVERVIEW PAGE ════════════════════════ */
function viewOverview(m){
  const o=S.ov,sy=o.system||{},sh=o.sys_history||{},jh=o.journal||{},n=sy.net,nh=o.net_history||{};
  const pctv=(a,b)=>b?Math.round(100*a/b):null;
  const l=(Array.isArray(sy.load)&&sy.load.length===3)?sy.load:[0,0,0],cores=Math.max(1,sy.cores||1);
  fill(m,
    !o.monitor_up&&h('div',{class:'banner',text:t('monitor_down')}),
    (o.monitor_up&&jh.error)&&h('div',{class:'banner',text:t('journal_err')+' '+jh.error}),
    h('div',{class:'statgrid'},
      bigStat('cpu',t('cpu'),String(sy.cpu??0),'%','',sh.cpu,v=>v.toFixed(0)+'%'),
      bigStat('ram',t('mem'),sy.mem_total?String(pctv(sy.mem_used,sy.mem_total)):'-','%',fmtB(sy.mem_used)+' / '+fmtB(sy.mem_total),sh.mem,v=>v.toFixed(0)+'%'),
      bigStat('disk',t('disk'),sy.disk_total?String(pctv(sy.disk_used,sy.disk_total)):'-','%',fmtB(sy.disk_used)+' / '+fmtB(sy.disk_total),null,v=>v.toFixed(0)+'%'),
      bigStat('health',t('load'),l[0].toFixed(2),'','5m '+l[1].toFixed(2)+' · 15m '+l[2].toFixed(2)+' · '+cores+' '+t('cores')+' ('+Math.round(100*l[0]/cores)+'%)',sh.load,v=>v.toFixed(2))),
    h('div',{class:'duo'},
      n?speedCard(t('net_title'),n.iface+' · '+t('net_whole'),fmtR(n.tx),fmtR(n.rx),nh.tx,nh.rx,fmtB(n.tx_total||0),fmtB(n.rx_total||0),t('net_hint')):h('div',{class:'pc'}),
      tunList(o)),
    bridgeOverview(o),
    uplinkOverview(o));
}
/* ════ HISTORY PAGE — includes the 1h/24h/7d range selector
      (extend here + server HISTORY_RANGES for 6h/12h/72h) ════ */
async function viewHistory(m){
  if(!S.ov){try{S.ov=await api('GET','/api/overview')}catch(e){}}
  const names=(S.ov?S.ov.tunnels:[]).map(x=>x.name);
  if(!names.length){m.replaceChildren(h('div',{class:'pc',text:t('no_tunnels')}));return}
  if(!names.includes(S.tun))S.tun=names[0];
  S.hrange=S.hrange||'24h';
  stopTimers();
  m.replaceChildren(skelHistory());   // this call is always a fresh entry (first load or a tunnel/range switch), never the quiet 60s re-draw below
  const draw=async()=>{
    if(S.view!=='history'||S.modal||(S.hov&&Date.now()-S.hov<2500)) return;
    let d;try{d=await api('GET','/api/history?name='+encodeURIComponent(S.tun)+'&range='+S.hrange)}catch(e){if(!e.handled)toast(e.message,1);return}
    const sr=d.series,okN=a=>(a||[]).filter(v=>typeof v==='number').length;
    const avg=a=>{const v=(a||[]).filter(x=>typeof x==='number');return v.length?v.reduce((p,c)=>p+c,0)/v.length:null};
    const pct=v=>v==null?'—':String(v);
    const sel=h('div',{class:'seg'},names.map(n=>h('button',{class:n===S.tun?'on':'',onclick:()=>{S.tun=n;viewHistory(m)}},h('span',{text:n}))));
    const rng=h('div',{class:'seg'},['1h','6h','12h','24h','72h','7d'].map(k=>h('button',{class:k===S.hrange?'on':'',onclick:()=>{S.hrange=k;viewHistory(m)},text:t('h_r_'+k)})));
    const bar=h('div',{class:'abar'},d.bar.map(c=>h('i',{class:'ab '+c})));
    const fmtT2=ts=>new Date(ts*1000).toLocaleString([],{hour12:false,month:'short',day:'numeric',hour:'2-digit',minute:'2-digit'});
    const ex={step:d.step,end:d.bar_to};
    const chartCard=(ic,title,val,vals,fmt,cls)=>h('div',{class:'pc stat2'},h('div',{class:'pch'},ico(ic),h('span',{class:'pct',text:title}),h('span',{class:'grow'}),h('b',{text:val})),
      h('div',{class:'chartwrap hist'},miniChart(vals,{cls,fmt,step:d.step,end:d.bar_to})),chartStats(vals,fmt));
    const rows=d.incidents.map(i=>h('div',{class:'irow'},
      h('span',{class:'ic'},h('i',{class:'dot '+(i.ongoing?'bad':'ok')}),h('b',{text:fmtT2(i.start)})),
      h('span',{class:'idur',text:fmtD(i.duration)+(i.ongoing?' · '+t('h_ongoing'):'')}),
      h('span',{class:'icause lbl',text:t('hc_'+i.cause)})));
    const upv=d.uptime;
    const cov=(v,c)=>c<95?h('div',{class:'lbl',text:t('h_cov').replace('%s',String(c))}):null;
    m.replaceChildren(
      h('div',{class:'toolbar tsel'},sel,h('span',{class:'grow'}),rng),
      h('div',{class:'statgrid'},
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('clock'),h('span',{class:'pct',text:t('h_up24')})),h('div',{class:'bigv'},h('span',{class:'n',text:pct(upv['24h'])}),h('span',{class:'u',text:'%'})),cov(0,upv['24h_coverage'])||h('div',{class:'lbl',text:' '})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('clock'),h('span',{class:'pct',text:t('h_up7')})),h('div',{class:'bigv'},h('span',{class:'n',text:pct(upv['7d'])}),h('span',{class:'u',text:'%'})),cov(0,upv['7d_coverage'])||h('div',{class:'lbl',text:' '})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:t('h_latency')})),h('div',{class:'bigv'},h('span',{class:'n',text:avg(sr.rtt)==null?'—':String(Math.round(avg(sr.rtt)))}),h('span',{class:'u',text:'ms'})),h('div',{class:'lbl',text:t('cavg')})),
        h('div',{class:'pc stat2'},h('div',{class:'pch'},ico('restart'),h('span',{class:'pct',text:t('h_incidents')})),h('div',{class:'bigv'},h('span',{class:'n',text:String(d.incidents.length)})),h('div',{class:'lbl',text:t('h_inc_title')}))),
      h('div',{class:'pc availc'},h('div',{class:'pch'},ico('history'),h('span',{class:'pct',text:t('h_avail')}),h('span',{class:'grow'}),
          h('span',{class:'legend'},['up','down','part','none'].map(k=>h('span',{class:'lg'},h('i',{class:'ab '+k}),h('span',{text:t('h_l_'+k)}))))),
        bar,h('div',{class:'frow2'},h('span',{class:'lbl',text:fmtT2(d.bar_from)}),h('span',{class:'lbl',text:fmtT2(d.bar_to)}))),
      h('div',{class:'duo'},
        h('div',{class:'pc speedc'},h('div',{class:'pch'},ico('net'),h('span',{class:'pct',text:t('h_traffic')})),
          h('div',{class:'chartwrap wide'},dualChart(sr.tx,sr.rx,ex)),
          h('div',{class:'frow'},h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cavg')+' ↑'}),h('b',{text:fmtR(avg(sr.tx)||0)})),h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cavg')+' ↓'}),h('b',{text:fmtR(avg(sr.rx)||0)})),h('div',{class:'fcell'},h('span',{class:'lbl',text:t('cpeak')+' ↓'}),h('b',{text:fmtR(Math.max(0,...(sr.rx||[]).filter(v=>typeof v==='number')))})))),
        chartCard('net',t('h_latency'),avg(sr.rtt)==null?'—':Math.round(avg(sr.rtt))+' ms',sr.rtt,v=>Math.round(v)+' ms','')),
      h('div',{class:'duo'},
        chartCard('restart',t('h_retx'),avg(sr.retx)==null?'—':avg(sr.retx).toFixed(1)+'%',sr.retx,v=>v.toFixed(1)+'%','grn'),
        chartCard('tunnels',t('h_sess'),String(Math.max(0,...(sr.conns||[]).filter(v=>typeof v==='number'))),sr.conns,v=>String(Math.round(v)),'grn')),
      h('div',{class:'pc'},h('div',{class:'pch'},ico('events'),h('span',{class:'pct',text:t('h_inc_title')})),
        rows.length?h('div',{class:'ilist'},h('div',{class:'irow head'},h('span',{text:t('h_start')}),h('span',{text:t('h_duration')}),h('span',{text:t('h_cause')})),rows):h('div',{class:'hint',text:okN(sr.t)?t('h_none'):t('h_nodata')})));
  };
  await draw();
  S.timer=setInterval(draw,60000);
}
/* ════════════════════════ EVENTS PAGE ════════════════════════ */
function viewEvents(m){
  const F=S.evf=S.evf||{level:'',inst:'',q:''};
  const doClear=async()=>{if(!confirm(t('clear_events_confirm')))return;try{await api('POST','/api/events/clear',{});S.ov.events=[];S.evAll=[];showView();toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}};
  const all=()=>S.evAll||S.ov.events||[];
  const sel=(key,opts)=>{const i=h('select',{},opts.map(o=>h('option',{value:o[0],text:o[1]})));i.value=F[key];i.addEventListener('change',()=>{F[key]=i.value;draw()});return i};
  const names=[...new Set(all().map(e=>e.inst).filter(Boolean))];
  const lv=sel('level',[['',t('ef_all')],['error',t('ef_error')],['warn',t('ef_warn')],['info',t('ef_info')]]);
  const tn=sel('inst',[['',t('ef_tunnel')]].concat(names.map(n=>[n,n])));
  const q=h('input',{placeholder:t('ef_search'),value:F.q,autocomplete:'off','aria-label':t('ef_search')});q.addEventListener('input',()=>{F.q=q.value;draw()});
  const body=h('div',{class:'evbody',id:'evl'}),cnt=h('span',{class:'lbl'});
  const rows=()=>all().filter(e=>(!F.level||e.level===F.level)&&(!F.inst||e.inst===F.inst)&&(!F.q||(e.msg||'').toLowerCase().includes(F.q.toLowerCase())));
  function draw(){const r=rows();cnt.textContent=tf('ef_count',r.length,all().length);body.replaceChildren(...(r.length?[].concat(evList(r,500)):[h('div',{class:'lbl',text:t('ef_empty')})]))}
  fill(m,
    h('div',{class:'row'},h('h2',{class:'pgtitle',text:t('events')}),h('div',{class:'sp'}),
      h('button',{class:'btn sm',onclick:()=>{const r=rows();saveFile('shadow-events-'+new Date().toISOString().slice(0,10)+'.csv',evCsv(r),'text/csv')},text:t('ef_csv')}),
      h('button',{class:'btn sm',onclick:doClear,text:t('clear_events')})),
    h('div',{class:'card'},h('div',{class:'evf'},lv,tn,q,cnt),body));
  draw();
  if(!S.evAt||Date.now()-S.evAt>15000){S.evAt=Date.now();api('GET','/api/events').then(r=>{S.evAll=r.events||[];if(document.getElementById('evl'))draw()}).catch(()=>{})}
}
/* Shared event-row list renderer (Events page + tunnel detail's recent events) */
function evList(evs,max){
  if(!evs||!evs.length) return h('div',{class:'lbl',text:t('none')});
  return evs.slice().reverse().slice(0,max||25).map(e=>h('div',{class:'ev '+e.level},h('time',{class:'mono',text:fmtT(e.ts)}),h('span',{class:'tag',text:e.inst}),h('span',{class:'m mono',text:e.msg})));
}
/* Lightweight host-reachability ping cache (tunnel detail page) */
let PING={},PINGAT={};
function refreshPings(){
  if(S.view!=='tunnels'||!S.tun) return;
  const now=Date.now(), nm=S.tun;
  if(now-(PINGAT[nm]||0)<15000) return;
  PINGAT[nm]=now;
  api('GET','/api/tunnels/'+encodeURIComponent(nm)+'/ping').then(r=>{PING[nm]=r}).catch(()=>{PING[nm]={err:true}});
}
/* Connection/link-status box (tunnel detail page) */
function linkBox(x){
  const pg=PING[x.name],now=S.ov.now,hs=x.last_established;
  const c=x.config||{}, u=x.uplink||{}, q=x.arq||{};
  const tw=(x.last_twoway!=null)?x.last_twoway:hs;
  const chip=(c,txt)=>h('span',{class:'pill sm '+c,text:txt});
  if(!pg) return h('div',{class:'linkbox'},chip('warn',t('link_check')));
  const splitDown=(x.role==='client'&&c.uplink_mode==='split'&&Object.keys(u).length&&((u.uplink_connected||0)===0));
  const live=!splitDown&&!x.syn_stalled&&((tw&&now-tw<90)||(q.bytes_rx||0)>0||(q.rtt_samples||0)>0||((q.established||0)>0&&(q.bytes_tx||0)>0));
  const hostUp=pg.ping_ms!=null||pg.tcp_ms!=null;
  const parts=[chip(live?'ok':(hostUp?'warn':'bad'), live?t('link_ok'):(hostUp?t('link_host_only'):t('link_down')))];
  {const c=chip(pg.ping_ms!=null?'ok':'warn',t('host_ping')+' '+(pg.ping_ms!=null?pg.ping_ms+' ms':'—'));c.title=t('host_ping_hint');parts.push(c)}
  if(pg.tcp_ms!=null) parts.push(chip('','tcp '+pg.tcp_ms+' ms'));
  parts.push(chip(tw&&now-tw<90?'ok':'warn',tw?t('hs')+' '+fmtD(now-tw)+' '+t('ago'):t('no_hs')));
  if(pg.peer_panel){const pp=pg.peer_panel;const via=pp.via?(pp.via==='direct'?'':' · '+(pp.via.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy'))):'';parts.push(chip(pp.ok?'dim':'bad',t('peer_panel')+(pp.ok?(pp.pulled?' · '+t('peer_pulls'):' '+pp.ms+' ms'+via):' ✕')));}
  return h('div',{class:'linkbox'},parts);
}
/* Traffic box (tunnel detail page) */
function trafficBox(x){
  const hs=x.history||{},nt=x.net_totals||{};
  // Only the core's own per-tunnel counters are shown. With no core data the
  // numbers are unknown (not zero, and never the whole server's traffic).
  const known=x.traffic_src&&x.traffic_src!=='none';
  const sp=v=>known?fmtR(v):'—';
  return h('div',{class:'subcard'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('traffic')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:known?t('tun_payload'):t('nocore')})),
    h('div',{class:'trow'},
      h('div',{class:'titem'},h('span',{class:'lbl up',text:'↑ '+t('upload')}),h('span',{class:'v',text:sp(x.tx)})),
      h('div',{class:'titem'},h('span',{class:'lbl dn',text:'↓ '+t('download')}),h('span',{class:'v',text:sp(x.rx)}))),
    h('div',{class:'lbl ospeed',text:t('overall_label')}),
    h('div',{class:'chartwrap dual'},miniChart(hs.tx,{cls:'up'}),miniChart(hs.rx,{cls:'dn'})),
    h('div',{class:'trow sm'},
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('sent')}),h('span',{class:'v sm',text:fmtB(nt.tx||0)})),
      h('div',{class:'titem'},h('span',{class:'lbl',text:t('received')}),h('span',{class:'v sm',text:fmtB(nt.rx||0)}))));
}
/* Connection card (tunnel detail page) */
function connBox(x){
  const hs=x.history||{};
  const known=x.traffic_src&&x.traffic_src!=='none';
  return h('div',{class:'subcard'},
    h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('conn_stats')}),h('div',{class:'sp'}),h('span',{class:'lbl',text:known?t('tun_payload'):t('nocore')})),
    h('div',{class:'row'},h('div',{class:'big',text:known||x.role!=='client'?String(x.conns??0):'—'}),h('span',{class:'lbl',text:t('tun_sessions')}),x.role==='client'&&x.socks_conns!=null&&h('span',{class:'tag',title:t('conn_local'),text:t('conn_local')+' '+x.socks_conns})),
    h('div',{class:'chartwrap'},miniChart(hs.conns,{cls:'grn'})),
    chartStats(hs.conns));
}
/* ════════════════════════ SMART AGENT (Tunnels > per-tunnel agent) ════════════════════════ */
let AGENT_AT=0;
function refreshAgent(force){
  const now=Date.now();
  if(!force&&now-AGENT_AT<10000) return;
  AGENT_AT=now;
  api('GET','/api/agent').then(r=>{S.agent=r}).catch(()=>{});
}
const AGENT_PILL={healthy:'ok',stable:'ok',jitter:'warn',packet_loss:'warn',verifying:'warn',settling:'dim',idle:'dim',no_metrics:'dim',
  restart_loop:'bad',uplink_stall:'warn',reordering:'warn',icmp_throttle:'warn',peer_unresponsive:'bad',service_down:'bad',resource_pressure:'bad',off:'dim',not_applicable:'dim',observe_only:'warn',paused:'dim'};
/* Saves agent settings (enabled/strategy/cpu_limit), pushed to the paired panel */
function agentSet(name,body){
  return api('POST','/api/agent/'+name,body).then(r=>{
    const sy=(r.sync||{}).state;
    toast(sy==='synced'?t('ag_saved_synced'):sy==='unpaired'?t('ag_saved_local'):t('ag_saved_unsynced')+(r.sync&&r.sync.error?': '+r.sync.error:''),sy==='failed'||sy==='conflict');
    AGENT_AT=0;refreshAgent(true);
  }).catch(e=>{if(!e.handled)toast(e.message,1)});
}
/* Agent decision-log modal */
function agentLogModal(name){
  const a=((S.agent||{}).tunnels||{})[name]||{};
  const rows=(a.log||[]).slice().reverse();
  openModal([h('h3',{text:t('ag_log')+': '+name}),
    rows.length?h('div',{class:'aglog'},rows.map(e=>h('div',{class:'ev'},h('time',{class:'mono',text:fmtT(e.ts)}),h('span',{class:'tag',text:t('c_'+e.kind)||e.kind}),h('span',{class:'m',text:e.msg})))):h('div',{class:'lbl',text:t('none')}),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
/* Agent card UI (tunnel detail page) */
function agentBox(x){
  const all=S.agent||{},a=(all.tunnels||{})[x.name];
  const hs=x.history||{},q=x.arq||{};
  const pct=v=>v==null?'—':v.toFixed(1)+'%',ms=v=>v==null?'—':Math.round(v)+' ms';
  const metrics=h('div',{class:'trow'},
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_retx')}),h('span',{class:'v',text:pct(q.retx_pct)})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:'RTT'}),h('span',{class:'v',text:ms(q.srtt_ms)})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_jitter')}),h('span',{class:'v',text:ms(q.rttvar_ms)})),
    (q.rx_data>0)&&h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_reorder')}),h('span',{class:'v',text:pct(100*(q.dup_rx||0)/q.rx_data)+(q.reorder_absorbed?' · '+q.reorder_absorbed+' '+t('ag_absorbed'):'')})),
    h('div',{class:'titem'},h('span',{class:'lbl',text:t('ag_gaveup')}),h('span',{class:'v',text:q.gave_up==null?'—':String(q.gave_up)})));
  const head=h('div',{class:'row subhead'},h('b',{class:'subtitle',text:t('ag_title')}),h('div',{class:'sp'}));
  if(!a){
    return h('div',{class:'subcard agent'},head,h('div',{class:'lbl',text:t('running')}),metrics);
  }
  const st=a.settings||{},ss=a.state||{},sy=ss.sync||{},cond=st.enabled?(ss.condition||'no_metrics'):'off';
  const sw=h('input',{type:'checkbox'});sw.checked=!!st.enabled;
  sw.addEventListener('change',()=>agentSet(x.name,{enabled:sw.checked}));
  const strat=h('select',{class:'sm'},(all.strategies||['balanced']).map(k=>h('option',{value:k,text:t('st_'+k)})));strat.value=st.strategy||'balanced';
  strat.addEventListener('change',()=>agentSet(x.name,{strategy:strat.value}));
  const syncCls={synced:'ok',queued:'warn',failed:'bad',conflict:'bad',unpaired:'dim'}[sy.state]||'dim';
  head.append(h('label',{class:'agsw'},sw,h('span',{text:t('ag_on')})));
  const c=x.config||{},tun=ss.tuning||{rto_min_ms:c.rto_min_ms,max_retries:c.max_retries,reorder_tolerance_ms:c.reorder_tolerance_ms},base=ss.baseline||{};
  const rt=v=>v||0,sameT=base.rto_min_ms===tun.rto_min_ms&&base.max_retries===tun.max_retries&&rt(base.reorder_tolerance_ms)===rt(tun.reorder_tolerance_ms);
  const tuningTxt=tun.rto_min_ms?`rto_min_ms ${tun.rto_min_ms} · max_retries ${tun.max_retries} · reorder_tolerance_ms ${rt(tun.reorder_tolerance_ms)}`+(base.rto_min_ms&&!sameT?`  (${t('ag_base')}: ${base.rto_min_ms} / ${base.max_retries} / ${rt(base.reorder_tolerance_ms)})`:''):'—';
  return h('div',{class:'subcard agent'},head,
    h('div',{class:'row agrow'},
      h('span',{class:'pill sm '+(AGENT_PILL[cond]||'dim'),text:t('c_'+cond)}),
      st.enabled&&h('span',{class:'pill sm '+syncCls,title:sy.error||'',text:t('sy_'+(sy.state||'pending'))}),
      h('span',{class:'lbl',text:t('ag_dir')+': '+(x.role==='client'?t('ag_up'):t('ag_down'))})),
    st.enabled&&ss.explanation&&h('div',{class:'hint agexp',text:ss.explanation}),
    !all.live_ok&&(a.transport!=='tcp')&&h('div',{class:'hint warnt',text:t('ag_need_core')}),
    metrics,
    h('div',{class:'lbl ospeed',text:t('ag_retx_hist')}),
    h('div',{class:'chartwrap'},miniChart(hs.retx,{cls:'up'})),
    h('div',{class:'lbl'},t('ag_now')+': ',h('bdi',{class:'mono',dir:'ltr',text:tuningTxt})),
    h('div',{class:'row acts'},
      h('span',{class:'lbl',text:t('ag_strategy')}),strat,
      h('div',{class:'sp'}),
      h('button',{class:'btn sm',onclick:()=>agentLogModal(x.name),text:t('ag_log')}),
      h('button',{class:'btn sm',onclick:async()=>{if(!confirm(t('ag_reset_confirm')))return;try{await api('POST','/api/agent/'+x.name+'/reset',{});toast(t('saved'));AGENT_AT=0;refreshAgent(true)}catch(e){if(!e.handled)toast(e.message,1)}},text:t('ag_reset')})));
}
/* Tunnel-card builder — compact (list/overview) and full (detail page) variants */
function tc(x,full){
  const c=x.config||{},l5=x.log5||{info:0,warn:0,error:0};
  const kv=(k,v)=>h('div',{},h('span',{class:'lbl',text:k}),h('span',{class:'v',text:v}));
  const noCore=x.active==='active'&&S.ov.monitor_up&&!x.arq;
  const head=h('div',{class:'row'},h('b',{text:x.name}),h('span',{class:'tag',text:t(x.role)}),h('div',{class:'sp'}),noCore&&h('span',{class:'pill sm warn',title:t('nocore_hint'),text:t('nocore')}),pill(tunState(x)));
  const addr=h('div',{class:'lbl mono addr',text:`${c.real_ip||'?'} ⇄ ${c.peer_real_ip||'?'}  ·  ${(c.transport||'spoof')==='tcp'?'TCP':'UDP '+(c.data_port||'?')+' · ICMP '+(c.icmp_id??'?')}`});
  if(!full){
    return h('div',{class:'card tcard compact'},head,addr,
      h('div',{class:'kv mini'},
        kv(t('uptime'),fmtD(x.uptime)),
        kv(t('rx')+'/'+t('tx'),fmtR(x.rx)+' / '+fmtR(x.tx)),
        kv(t('last_est'),x.last_established?fmtD(S.ov.now-x.last_established)+' '+t('ago'):t('never')),
        kv(t('conns'),x.conns??0)),
      x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')}),
      h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>{S.view='tunnels';renderShell()},text:t('tunnels')})));
  }
  const busy=(S.pending||{})[x.name];
  const acts=[
    h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,x.active==='active'?'restart':'start'),text:busy&&busy!=='stop'?t('working'):(x.active==='active'?t('restart'):t('start'))}),
    x.active==='active'&&h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,'stop'),text:busy==='stop'?t('working'):t('stop')}),
    h('button',{class:'btn sm',onclick:()=>{S.logs.name=x.name;S.view='logs';renderShell()},text:t('logs')}),
    h('button',{class:'btn sm',onclick:()=>formModal('edit',x),text:t('edit')}),
    h('button',{class:'btn sm',onclick:()=>linkModal(x),text:t('link')}),
    h('button',{class:'btn sm',onclick:()=>keyModal(x),text:t('key')}),
    h('button',{class:'btn sm',onclick:()=>testModal(x),text:t('test')}),
    x.name!=='main'&&h('button',{class:'btn sm dng',onclick:()=>del(x),text:t('del')})];
  return h('div',{class:'card tcard full'},
    head,addr,linkBox(x),
    h('div',{class:'kv'},
      kv(t('uptime'),fmtD(x.uptime)),kv(t('restarts'),x.restarts),
      kv(t('cpu'),(x.cpu??0)+'%'),kv(t('rss'),fmtB(x.rss)),
      x.role==='client'?h('div',{},h('span',{class:'lbl',text:'SOCKS5'}),h('span',{class:'v'},'127.0.0.1:'+(c.socks5_port||'?'),h('button',{class:'btn xs',title:t('socks_edit'),onclick:()=>socksModal(x),text:'✎'}))):kv(t('f_tun'),c.tunnel_count),
      kv('log 5m',`${l5.info} / ${l5.warn} / ${l5.error}`)),
    x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')}),
    h('div',{class:'subgrid'},trafficBox(x),connBox(x),agentBox(x)),
    h('div',{class:'row acts'},acts));
}
/* Tunnel action: start/stop/restart */
async function act(name,a){
  S.pending=S.pending||{};
  if(S.pending[name]) return;
  S.pending[name]=a;showView();
  try{
    const r=await api('POST',`/api/tunnels/${name}/${a}`);
    toast(t('act_'+a+'_ok').replace('%s',name)+(r.active?' ('+t(r.active)+')':''));
  }catch(e){if(!e.handled)toast(e.message,1)}
  finally{delete S.pending[name];S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
}
/* Delete tunnel */
function del(x){confirmModal(t('confirm_del').replace('%s',x.name),t('delete_btn'),async()=>{
  try{await api('DELETE','/api/tunnels/'+x.name);toast(t('deleted'));S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}catch(e){if(!e.handled)toast(e.message,1)}
},true)}

/* ---------- tunnels ---------- */
const tfa=(k,a)=>t(k).replace(/\{(\w+)\}/g,(m,n)=>a&&a[n]!=null?a[n]:m);
/* Health-check text formatting (shared with runUpTest's result) */
function chkText(x){
  if(!x.code)return {title:x.title,hint:x.hint};
  const a=x.args||{};
  return {title:TR.en['hc_'+x.code]?tfa('hc_'+x.code,a):x.title,hint:TR.en['hh_'+x.code]?tfa('hh_'+x.code,a):x.hint};
}
/* Link test runner (handshake/data test) */
async function runUpTest(name){
  S.uptest=S.uptest||{};S.uptest[name]={busy:true};showView();
  try{S.uptest[name]={res:await api('POST','/api/tunnels/'+name+'/uplink-test',{})}}
  catch(e){S.uptest[name]={res:{ok:false,failed:'io',detail:e.message,steps:[]}}}
  showView();
}
/* Link test result UI */
function upTestResult(r){
  const rows=(r.steps||[]).map(s=>h('div',{class:'upstep '+(s.ok?'ok':'bad')},h('span',{class:'i',text:s.ok?'✓':'✗'}),h('span',{text:s.ok?t('ust_'+s.step):t('ue_'+s.step)}),h('span',{class:'ms',text:s.ms+' ms'})));
  return h('div',{class:'uptest'},...rows,
    r.ok?h('div',{class:'hint',text:t('upl_ok')+' · '+r.rtt_ms+' ms'}):r.detail?h('div',{class:'hint',text:r.detail}):null);
}
/* Uplink proxy-usage card (split uplink_mode) */
function uplinkCard(x){
  const c=x.config||{},u=x.uplink||{};
  const kv=(k,v)=>h('div',{class:'kvr'},h('span',{class:'lbl',text:k}),h('b',{dir:/^[\x00-\x7f×≈—]*$/.test(v)?'ltr':undefined,text:v}));
  if(x.role==='client'&&c.uplink_mode==='split'){
    const up=u.uplink_connected||0,want=c.uplink_conns||2,sh=u.proxy_share_pct,tr=(S.uptest||{})[x.name]||{};
    const btn=h('button',{class:'btn sm',disabled:!!tr.busy,onclick:()=>runUpTest(x.name),text:tr.busy?t('upl_testing'):t('upl_test')});
    return pcard('net',t('upl_title'),btn,
      kv(t('upl_state'),up>=want?t('upl_up'):(up?up+'/'+want:t('upl_down'))),
      kv(t('upl_rtt'),u.uplink_rtt_ms?u.uplink_rtt_ms+' ms':'—'),
      kv(t('upl_reconn'),String(u.uplink_reconnects??0)),
      kv(t('upl_share'),sh!=null&&u.downlink_bytes_spoof>0?sh.toFixed(2)+' %':'—'),
      kv(t('upl_mult'),sh>0&&u.downlink_bytes_spoof>0?'≈ '+Math.round(100/sh)+'×':'—'),
      kv(t('upl_used_total'),fmtB(u.usage_total||0)),
      kv(t('upl_used_today'),fmtB(u.usage_today||0)),
      kv(t('upl_used_month'),fmtB(u.usage_month||0)),
      h('div',{class:'hint',text:t('upl_used_hint')}),
      tr.res?upTestResult(tr.res):null);
  }
  if(x.role==='server'&&String(c.uplink_listen)==='true'){
    return pcard('net',t('upl_srv'),null,
      kv(t('upl_port'),'TCP '+(c.uplink_port||8443)),
      kv(t('upl_clients'),String(u.uplink_active??0)),
      kv(t('upl_fails'),String(u.uplink_auth_failed??0)),
      h('div',{class:'hint',text:t('upl_fw')}));
  }
  return null;
}
/* Uplink proxy-usage summary (Overview) */
async function runRevTest(name,target){
  S.revtest=S.revtest||{};S.revtest[name]={busy:true,target};showView();
  try{S.revtest[name]={res:await api('POST','/api/tunnels/'+name+'/reverse-test',{target}),target}}
  catch(e){S.revtest[name]={res:{ok:false,failed:'general',detail:e.message,steps:[]},target}}
  showView();
}
function reverseCard(x){
  const c=x.config||{};
  if(x.role!=='server'||!c.reverse_socks_listen)return null;
  const st=(S.revtest||{})[x.name]||{};
  const tin=h('input',{class:'mono',value:st.target||'127.0.0.1:8000',spellcheck:'false',autocomplete:'off'});
  const go=h('button',{class:'btn sm',disabled:!!st.busy,text:st.busy?t('rv_testing'):t('rv_test'),onclick:()=>runRevTest(x.name,tin.value.trim())});
  const r=st.res,rows=r?(r.steps||[]).map(q=>h('div',{class:'upstep '+(q.ok?'ok':'bad')},h('span',{class:'i',text:q.ok?'✓':'✗'}),h('span',{text:q.ok?t('rvs_'+q.step):t('rve_'+q.step)}),h('span',{class:'ms',text:q.ms+' ms'}))):[];
  return pcard('net',t('rv_title'),go,
    h('div',{class:'kvr'},h('span',{class:'lbl',text:t('rv_listen')}),h('b',{dir:'ltr',text:c.reverse_socks_listen})),
    h('label',{class:'f'},h('span',{text:t('rv_target')}),tin),
    r?h('div',{class:'uptest'},...rows,
      r.ok?h('div',{class:'hint',text:t('rv_ok')+' · '+r.bytes+' B · '+(r.first_line||'')}):h('div',{class:'hint fix',text:(r.detail||'')})):null,
    h('div',{class:'hint',text:t('rv_hint')}));
}
function brDotCls(st){
  return st==='healthy'?'ok':(st==='connecting'||st==='starting'||st==='degraded'||st==='recovering')?'warn':(st==='stopped'?'off':'bad');
}
function brPillCls(st){
  return st==='healthy'?'ok':(st==='connecting'||st==='starting'||st==='degraded'||st==='recovering')?'warn':(st==='stopped'?'dim':'bad');
}
function detectBridgeText(txt){
  const s=(txt||'').trim();
  if(!s) return '';
  if(/^\s*\[\s*Interface\s*\]/im.test(s)) return 'wireguard';
  if(/^\s*(?:--)?(remote|client|dev|proto)\b/im.test(s)||s.includes('<ca>')||s.includes('<connection>')) return 'openvpn';
  return '';
}
async function bridgeAct(name,action){
  S.brBusy=S.brBusy||{};
  S.brBusy[name]=action;showView();
  try{
    const r=await api('POST','/api/bridges/'+encodeURIComponent(name)+'/'+action,{});
    if(action==='test'){
      const ok=r.ok;
      toast(ok?(t('br_st_healthy')+(r.result&&r.result.ms?' · '+r.result.ms+' ms':'')):(fmtBrErr(r.result&&r.result.error)||t('br_st_down')),!ok);
    }else toast(t('saved'));
  }catch(e){if(!e.handled)toast(e.message,1)}
  finally{delete S.brBusy[name];S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
}
function bridgeDeleteModal(b){
  confirmModal(t('br_del_ask').replace('%s',b.name),t('br_delete'),async()=>{
    try{await api('DELETE','/api/bridges/'+encodeURIComponent(b.name)+'?force=1');toast(t('deleted'));S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
    catch(e){if(!e.handled)toast(e.message,1)}
  },true);
}
function bridgeDisconnectModal(x){
  const stopChk=h('input',{type:'checkbox',checked:true});
  const btn=h('button',{class:'btn dng',text:t('br_disconnect'),onclick:async()=>{
    btn.disabled=true;
    try{
      await api('DELETE','/api/tunnels/'+encodeURIComponent(x.name)+'/bridge',{stop_bridge:stopChk.checked});
      closeModal();toast(t('br_unlinked'));
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView();
    }catch(e){if(!e.handled)toast(e.message,1)}finally{btn.disabled=false}
  }});
  openModal([
    h('h3',{text:t('br_disconnect')+' · '+x.name}),
    h('label',{class:'row'},stopChk,h('span',{text:t('br_disc_stop')})),
    h('div',{class:'row'},btn,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))
  ]);
}
/* ════ UNIFIED UPLINK PATH / BRIDGE MODAL (Direct | Manual SOCKS5 | Another Tunnel | Existing Bridge / LB | Import WG/OVPN) ════ */
function bridgeModal(x){
  const bridges=(S.ov&&S.ov.bridges)||[];
  const otherTuns=((S.ov&&S.ov.tunnels)||[]).filter(o=>o.role==='client'&&(o.config||{}).socks5_port&&(!x||o.name!==x.name));
  const c=(x&&x.config)||{};
  let mode='new';
  if(x){
    if(x.bridge&&x.bridge.kind==='tunnel') mode='tunnel';
    else if(x.bridge) mode='exist';
    else if(c.uplink_mode==='split') mode='manual';
    else mode='direct';
  }else if(bridges.length){
    mode='exist';
  }
  const body=h('div',{class:'stack'});
  const err=h('div',{class:'err'});
  const note=h('div',{});
  const noFill=el=>{if(!el)return;el.setAttribute('data-lpignore','true');el.setAttribute('autocomplete','new-password');el.readOnly=true;const u=()=>{el.readOnly=false};el.addEventListener('focus',u,{once:true});el.addEventListener('pointerdown',u,{once:true})};

  // Direct spoof pane (only when editing a tunnel's path)
  const directPane=x?h('div',{class:'stack'},
    h('div',{class:'br-note'},t('br_direct_hint'))):null;

  // Manual SOCKS5 pane (only when editing a tunnel's path)
  let manProxy=null, manPort=null, manUser=null, manPass=null, manConns=null, manClrPw=null;
  let manualPane=null;
  if(x){
    manProxy=h('input',{class:'mono',value:(x.bridge?'':(c.uplink_proxy||'')),placeholder:'127.0.0.1:10808',autocomplete:'off',spellcheck:'false'});
    manPort=h('input',{class:'mono',type:'number',min:'1',max:'65535',value:String(c.uplink_port||8443)});
    manUser=h('input',{class:'mono',value:c.uplink_proxy_user||'',placeholder:'optional',spellcheck:'false'});
    manPass=h('input',{class:'mono',type:'password',value:'',placeholder:c.has_proxy_pass?'••••••••':'optional',spellcheck:'false'});
    manConns=h('input',{class:'mono',type:'number',min:'1',max:'4',value:String(c.uplink_conns||2)});
    noFill(manUser);noFill(manPass);
    let clrRow=null;
    if(c.has_proxy_pass){
      manClrPw=h('input',{type:'checkbox'});
      clrRow=h('div',{class:'clr-row'},manClrPw,h('span',{text:t('clear_proxy_pass'),onclick:()=>{manClrPw.checked=!manClrPw.checked}}));
    }
    const quickRow=otherTuns.length?h('div',{class:'quick-row'},h('span',{class:'lbl',text:t('tun_quick_proxy')}),
      otherTuns.map(o=>h('button',{class:'btn xs mono ltr',type:'button',text:`${o.name} (127.0.0.1:${o.config.socks5_port})`,onclick:()=>{
        manProxy.value='127.0.0.1:'+o.config.socks5_port;manUser.value='';manPass.value='';if(manClrPw)manClrPw.checked=true;
      }}))):null;
    manualPane=h('div',{class:'stack'},
      h('div',{class:'hint',text:t('br_manual_hint')}),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('f_upproxy')}),manProxy,h('div',{class:'hint',text:t('h_upproxy')}),quickRow),
        h('label',{class:'f'},h('span',{text:t('f_upsport')}),manPort,h('div',{class:'hint',text:t('h_upsport')}))),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('f_upuser')}),manUser),
        h('label',{class:'f'},h('span',{text:t('f_uppass')}),manPass,h('div',{class:'hint',text:t('h_uppass_opt')}),clrRow)),
      h('label',{class:'f'},h('span',{text:t('f_upconns')}),manConns));
  }

  // Import WG / OpenVPN pane
  const nameIn=h('input',{class:'mono',placeholder:t('br_name_ph'),value:(x&&x.bridge&&x.bridge.kind!=='tunnel'&&x.bridge.name!=='__lb__'&&x.bridge.name)||''});
  const cfgIn=h('textarea',{class:'br-cfg',placeholder:t('br_cfg_ph'),spellcheck:'false'});
  const detTag=h('span',{class:'br-kind',text:''});detTag.hidden=true;
  const userIn=h('input',{class:'mono',autocomplete:'off',placeholder:'username'});
  const passIn=h('input',{type:'password',autocomplete:'new-password',placeholder:'password'});
  const authRow=h('div',{class:'two'},
    h('label',{class:'f'},h('span',{text:t('br_user')}),userIn),
    h('label',{class:'f'},h('span',{text:t('br_pass')}),passIn));
  authRow.hidden=true;
  const syncDet=()=>{
    const k=detectBridgeText(cfgIn.value);
    if(k){detTag.textContent=t('br_detected')+': '+(k==='wireguard'?'WireGuard':'OpenVPN');detTag.hidden=false}
    else detTag.hidden=true;
    authRow.hidden=k!=='openvpn';
  };
  cfgIn.addEventListener('input',syncDet);
  const fileIn=h('input',{type:'file',accept:'.conf,.ovpn,.txt'});fileIn.hidden=true;
  fileIn.addEventListener('change',async()=>{
    const f=fileIn.files&&fileIn.files[0];if(!f)return;
    cfgIn.value=await f.text();
    if(!nameIn.value.trim()){
      const clean=f.name.replace(/\.(conf|ovpn|txt)$/i,'').toLowerCase().replace(/[^a-z0-9_-]+/g,'-').replace(/^-+|-+$/g,'').slice(0,24);
      if(clean) nameIn.value=clean;
    }
    syncDet();
  });
  const lb=(S.ov&&S.ov.bridge_lb)||null;
  const pickOpts=bridges.map(b=>h('option',{value:b.name,text:`${b.name} (${b.kind==='wireguard'?'WG':'OVPN'} · ${b.proxy} · ${t('br_st_'+(b.state||'down'))})`}));
  if(x&&lb&&(lb.enabled||bridges.length>1)) pickOpts.unshift(h('option',{value:'__lb__',text:`⚡ ${t('br_lb_pool_opt')} (${lb.proxy} · ${lb.mode})`}));
  const pickSel=h('select',{},pickOpts);
  if(x&&x.bridge&&(x.bridge.name==='__lb__'||bridges.some(b=>b.name===x.bridge.name))) pickSel.value=x.bridge.name;

  const tunSel=h('select',{},otherTuns.map(o=>{
    const st=tunState(o);
    return h('option',{value:'__tunnel:'+o.name,text:`${o.name} (127.0.0.1:${o.config.socks5_port} · ${t(st)})`});
  }));
  if(x&&x.bridge&&x.bridge.kind==='tunnel'&&otherTuns.some(o=>o.name===x.bridge.tunnel)) tunSel.value='__tunnel:'+x.bridge.tunnel;

  const newPane=h('div',{class:'stack'},
    h('div',{class:'br-file'},
      h('button',{class:'btn sm',type:'button',onclick:()=>fileIn.click(),text:t('br_load_file')}),
      fileIn,detTag),
    h('label',{class:'f'},h('span',{text:t('br_cfg_lbl')}),cfgIn),
    h('label',{class:'f'},h('span',{text:t('br_name')}),nameIn),
    authRow);
  const existPane=h('div',{class:'stack'},
    bridges.length?h('label',{class:'f'},h('span',{text:t('br_pick')}),pickSel):h('div',{class:'hint',text:t('br_no_exist')}));
  const tunPane=h('div',{class:'stack'},
    otherTuns.length?h('label',{class:'f'},h('span',{text:t('br_tun_pick')}),tunSel):h('div',{class:'hint',text:t('br_tun_none')}));

  const tabDir=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_direct'),onclick:()=>{mode='direct';drawMode()}}):null;
  const tabMan=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_manual'),onclick:()=>{mode='manual';drawMode()}}):null;
  const tabTun=x?h('button',{class:'btn sm',type:'button',text:t('br_tab_tun')+(otherTuns.length?' ('+otherTuns.length+')':''),onclick:()=>{mode='tunnel';drawMode()}}):null;
  const tabEx=h('button',{class:'btn sm',type:'button',text:t('br_tab_exist')+(bridges.length?' ('+bridges.length+')':''),onclick:()=>{mode='exist';drawMode()}});
  const tabNew=h('button',{class:'btn sm',type:'button',text:t('br_tab_new'),onclick:()=>{mode='new';drawMode()}});
  const tabs=h('div',{class:'seg'},tabDir,tabMan,tabTun,tabEx,tabNew);
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_go')});

  function drawMode(){
    if(tabDir) tabDir.className=mode==='direct'?'on':'';
    if(tabMan) tabMan.className=mode==='manual'?'on':'';
    if(tabTun) tabTun.className=mode==='tunnel'?'on':'';
    tabEx.className=mode==='exist'?'on':'';
    tabNew.className=mode==='new'?'on':'';
    err.textContent='';note.replaceChildren();
    body.replaceChildren(mode==='direct'?directPane:mode==='manual'?manualPane:mode==='tunnel'?tunPane:mode==='exist'?existPane:newPane);
    goBtn.textContent=mode==='direct'?t('br_direct_go'):mode==='manual'?t('br_manual_go'):t('br_go');
    goBtn.disabled=(mode==='exist'&&!bridges.length)||(mode==='tunnel'&&!otherTuns.length);
  }
  goBtn.addEventListener('click',async()=>{
    err.textContent='';note.replaceChildren();
    if(mode==='direct'&&x){
      goBtn.disabled=true;
      try{
        await api('PUT','/api/tunnels/'+encodeURIComponent(x.name),{uplink_mode:'direct',unbind_bridge:true});
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        closeModal();toast(t('br_switched_direct'));showView();
      }catch(e){if(!e.handled)err.textContent=e.message}finally{goBtn.disabled=false}
      return;
    }
    if(mode==='manual'&&x){
      const payload={
        uplink_mode:'split',
        unbind_bridge:true,
        uplink_proxy:manProxy.value.trim(),
        uplink_port:+manPort.value||8443,
        uplink_proxy_user:manUser.value.trim(),
        uplink_proxy_pass:manPass.value,
        uplink_conns:+manConns.value||2
      };
      if(manClrPw&&manClrPw.checked){payload.clear_proxy_pass=true;payload.uplink_proxy_pass=''}
      goBtn.disabled=true;
      try{
        await api('PUT','/api/tunnels/'+encodeURIComponent(x.name),payload);
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        closeModal();toast(t('br_switched_manual'));showView();
      }catch(e){
        if(!e.handled){
          const er=(e.data&&e.data.errors)||{};
          const detail=Object.entries(er).map(([k,v])=>k+': '+v).join(' · ');
          err.textContent=detail?(e.message+' — '+detail):e.message;
        }
      }finally{goBtn.disabled=false}
      return;
    }
    const payload={verify:true};
    if(mode==='new'){
      if(!cfgIn.value.trim()){err.textContent=t('br_cfg_ph');return}
      payload.config=cfgIn.value;
      if(nameIn.value.trim()) payload.bridge_name=nameIn.value.trim();
      if(userIn.value.trim()){payload.vpn_user=userIn.value.trim();payload.vpn_pass=passIn.value}
    }else if(mode==='tunnel'){
      payload.bridge_name=tunSel.value;
    }else{
      payload.bridge_name=pickSel.value;
    }
    goBtn.disabled=true;
    note.replaceChildren(h('div',{class:'br-note'},h('span',{class:'spin'}),' ',t('br_connecting')));
    try{
      const url=x?('/api/tunnels/'+encodeURIComponent(x.name)+'/bridge'):'/api/bridges';
      if(!x&&payload.bridge_name){payload.name=payload.bridge_name;delete payload.bridge_name}
      const r=await api('POST',url,payload);
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();
      const ok=r.bridge&&r.bridge.verified;
      toast(ok?t('br_connected'):t('br_connected_warn'),false);
      showView();
    }catch(e){
      note.replaceChildren();
      if(!e.handled) err.textContent=e.message;
    }finally{goBtn.disabled=false}
  });
  drawMode();
  openModal([
    h('h3',{text:(x?t('up_path_title'):t('br_connect'))+(x?' · '+x.name:'')}),
    !x&&h('div',{class:'hint',text:t('br_cta_hint')}),
    tabs,body,note,err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function fmtBrErr(err){
  if(!err) return '';
  const s=String(err);
  if(/connection refused|errno 61|errno 111/i.test(s)) return t('br_err_refused');
  return s;
}
function extractEndpointPreview(txt){
  const m1=txt.match(/^\s*Endpoint\s*=\s*([^\s#;]+)/mi);
  if(m1) return m1[1];
  const m2=txt.match(/^\s*remote\s+(\S+)(?:\s+(\d+))?/mi);
  if(m2) return m2[1]+(m2[2]?':'+m2[2]:'');
  return '';
}
function cleanBridgeSlug(raw,fallback){
  const s=String(raw||'').replace(/\.(conf|ovpn|txt)$/i,'').toLowerCase().replace(/[^a-z0-9_-]+/g,'-').replace(/^[^a-z0-9]+|[-_]+$/g,'').slice(0,24);
  return s||fallback||'br-1';
}
/* ════ MULTI-CONFIG BATCH IMPORT MODAL (multiple WG .conf + OpenVPN .ovpn -> LB) ════ */
function importBridgesModal(preBindTunnel){
  const items=[];
  const listEl=h('div',{class:'br-qlist'});
  const err=h('div',{class:'err'});
  const note=h('div',{});
  const pasteIn=h('textarea',{class:'br-cfg br-cfg-sm',placeholder:t('br_cfg_ph'),spellcheck:'false'});
  const userIn=h('input',{class:'mono',autocomplete:'off',placeholder:'username'});
  const passIn=h('input',{type:'password',autocomplete:'new-password',placeholder:'password'});
  const authRow=h('div',{class:'two'},
    h('label',{class:'f'},h('span',{text:t('br_user')}),userIn),
    h('label',{class:'f'},h('span',{text:t('br_pass')}),passIn));
  authRow.hidden=true;

  const inLbChk=h('input',{type:'checkbox',checked:true});
  const enLbChk=h('input',{type:'checkbox',checked:true});
  const tuns=((S.ov&&S.ov.tunnels)||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp');
  const bindSel=h('select',{},[h('option',{value:'',text:t('br_auto_bind_none')}),...tuns.map(x=>h('option',{value:x.name,text:x.name}))]);
  if(preBindTunnel) bindSel.value=preBindTunnel;
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_import_go').replace('%s','0')});

  const addRaw=(text,fname)=>{
    const parts=text.split(/^\s*---\s*$/m).map(s=>s.trim()).filter(Boolean);
    for(const part of parts){
      const kind=detectBridgeText(part);
      if(!kind){err.textContent='Could not detect WireGuard or OpenVPN in '+(fname||'pasted text');continue}
      const base=cleanBridgeSlug(fname,(kind==='wireguard'?'wg':'ovpn')+'-'+(items.length+1));
      let name=base, n=2;
      while(items.some(i=>i.name===name)) name=(base.slice(0,20)+'-'+(n++));
      items.push({name,kind,config:part,endpoint:extractEndpointPreview(part),prio:10*(items.length+1),weight:1});
    }
    drawQueue();
  };

  const fileIn=h('input',{type:'file',accept:'.conf,.ovpn,.txt',multiple:true});fileIn.hidden=true;
  fileIn.addEventListener('change',async()=>{
    err.textContent='';
    const fs=Array.from(fileIn.files||[]);
    for(const f of fs){ addRaw(await f.text(), f.name); }
    fileIn.value='';
  });

  function drawQueue(){
    const hasOvpn=items.some(i=>i.kind==='openvpn');
    authRow.hidden=!hasOvpn;
    goBtn.textContent=t('br_import_go').replace('%s',String(items.length));
    goBtn.disabled=items.length===0;
    if(!items.length){
      listEl.replaceChildren(h('div',{class:'hint',text:t('br_queue_empty')}));
      return;
    }
    listEl.replaceChildren(...items.map((it,idx)=>{
      const nIn=h('input',{class:'mono br-qin',value:it.name,oninput:()=>{it.name=nIn.value.trim().toLowerCase()}});
      const pIn=h('input',{type:'number',class:'br-qnum',min:'1',max:'100',value:String(it.prio),title:t('br_opt_prio'),oninput:()=>{it.prio=+pIn.value||10}});
      const wIn=h('input',{type:'number',class:'br-qnum',min:'1',max:'100',value:String(it.weight),title:t('br_opt_weight'),oninput:()=>{it.weight=+wIn.value||1}});
      return h('div',{class:'br-qrow'},
        h('span',{class:'br-kind',text:it.kind==='wireguard'?'WG':'OVPN'}),
        nIn,
        h('span',{class:'lbl mono ltr br-qep',text:it.endpoint||'—'}),
        h('label',{class:'br-qlbl',title:t('br_opt_prio')},'P',pIn),
        h('label',{class:'br-qlbl',title:t('br_opt_weight')},'W',wIn),
        h('button',{class:'btn xs dng',type:'button',title:t('del'),onclick:()=>{items.splice(idx,1);drawQueue()},text:'×'}));
    }));
  }

  goBtn.addEventListener('click',async()=>{
    if(pasteIn.value.trim()&&!items.length){ addRaw(pasteIn.value,''); pasteIn.value=''; if(!items.length)return; }
    err.textContent='';note.replaceChildren();goBtn.disabled=true;
    note.replaceChildren(h('div',{class:'br-note'},h('span',{class:'spin'}),' ',t('br_connecting')));
    try{
      const r=await api('POST','/api/bridges/batch',{
        items:items.map(i=>({name:i.name,config:i.config,prio:i.prio,weight:i.weight,in_lb:inLbChk.checked})),
        in_lb:inLbChk.checked,
        enable_lb:enLbChk.checked,
        bind_tunnel:bindSel.value||'',
        vpn_user:userIn.value.trim(),
        vpn_pass:passIn.value,
        verify:true
      });
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();
      toast(t('br_imported_ok').replace('%s',String(r.imported||items.length)));
      showView();
    }catch(e){note.replaceChildren();if(!e.handled)err.textContent=e.message}
    finally{goBtn.disabled=items.length===0}
  });

  drawQueue();
  openModal([
    h('h3',{text:t('br_import_multi')}),
    h('div',{class:'hint',text:t('br_import_sub')}),
    h('div',{class:'br-file'},
      h('button',{class:'btn sm pri',type:'button',onclick:()=>fileIn.click(),text:t('br_pick_files')}),
      fileIn,
      h('button',{class:'btn sm',type:'button',onclick:()=>{if(!pasteIn.value.trim())return;err.textContent='';addRaw(pasteIn.value,'');pasteIn.value=''},text:t('br_paste_add')})),
    pasteIn,
    h('div',{class:'lbl',text:t('br_queue')}),
    listEl,
    authRow,
    h('div',{class:'stack br-imp-opts'},
      h('label',{class:'row'},inLbChk,h('span',{text:t('br_add_all_lb')})),
      h('label',{class:'row'},enLbChk,h('span',{text:t('br_auto_en_lb')})),
      tuns.length?h('label',{class:'f'},h('span',{text:t('br_auto_bind')}),bindSel):null),
    note,err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function bridgeChecksEl(b){
  const item=(lbl,v)=>h('span',{class:'br-chk '+(v===true?'ok':v===false?'bad':'dim'),text:(v===true?'✓ ':v===false?'✕ ':'· ')+lbl});
  return h('div',{class:'br-checks'},
    item('SOCKS5',b.socks_ok),
    item('TCP',b.tcp_ok),
    item('TLS',b.tls_ok),
    b.dns_ok!=null?item('DNS',b.dns_ok):null);
}
/* Sleek single-row Uplink Path bar inside Tunnel page (replaces scattered bridge buttons) */
function bridgeCard(x){
  if(x.role!=='client'||(x.config||{}).transport==='tcp') return null;
  const c=x.config||{}, b=x.bridge;
  let modeLbl=t('br_uplink_direct'), detail='', pillEl=null;
  if(b){
    const st=b.state||'connecting';
    const isLb=b.name==='__lb__';
    const isTun=b.kind==='tunnel';
    modeLbl=isLb?t('br_lb_title'):(isTun?(t('br_tun_lbl')+': '+(b.tunnel||b.name.replace(/^__tunnel:/,''))):(t('br_manage')+': '+b.name));
    detail=(isLb?b.endpoint:(isTun?('SOCKS5 · '+b.proxy):((b.kind==='wireguard'?'WireGuard':'OpenVPN')+' · '+b.proxy)));
    pillEl=h('span',{class:'pill sm '+brPillCls(st)},h('i',{class:'dot '+brDotCls(st)}),' ',t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':''));
  }else if(c.uplink_mode==='split'){
    modeLbl=t('br_uplink_manual');
    detail=c.uplink_proxy||'plain TCP';
    pillEl=h('span',{class:'pill sm ok',text:'SOCKS5'});
  }
  return h('div',{class:'pc br-strip'},
    h('div',{class:'br-strip-l'},
      ico('bridges'),
      h('div',{class:'stack-xs'},
        h('div',{class:'row'},h('span',{class:'lbl',text:t('br_uplink_strip')+':'}),h('b',{text:modeLbl}),pillEl),
        detail?h('div',{class:'hint mono ltr',text:detail}):null)),
    h('div',{class:'row'},
      h('button',{class:'btn sm pri',type:'button',onclick:()=>bridgeModal(x),text:t('br_uplink_change')}),
      b?h('button',{class:'btn sm dng',type:'button',onclick:()=>bridgeDisconnectModal(x),text:t('br_disconnect')}):null,
      h('button',{class:'btn sm',type:'button',onclick:()=>{S.view='bridges';renderShell()},text:t('br_manage_all')})));
}
function bridgeOverview(o){
  const bs=o.bridges||[], lb=o.bridge_lb;
  if(!bs.length) return null;
  const rows=bs.slice(0,4).map(b=>{
    const st=b.state||'connecting';
    return h('div',{class:'br-row'},
      h('i',{class:'dot '+brDotCls(st)}),
      h('b',{text:b.name}),
      h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
      h('span',{class:'lbl mono ltr',text:b.proxy}),
      h('span',{class:'pill sm '+brPillCls(st),text:t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':'')}),
      b.in_lb!==false?h('span',{class:'tag',text:'LB'}):null,
      h('span',{class:'grow'}),
      h('span',{class:'lbl mono ltr',text:fmtB((b.rx_bytes||0)+(b.tx_bytes||0))}));
  });
  const act=h('button',{class:'btn xs',type:'button',onclick:()=>{S.view='bridges';renderShell()},text:t('br_manage_all')});
  const sub=lb&&lb.enabled?h('div',{class:'hint mono ltr'},'LB: ',t('br_lb_m_'+(lb.mode||'failover')),' · socks5://',lb.proxy):null;
  return pcard('bridges',t('bridges'),act,h('div',{},sub,rows));
}
/* ════════════════════════ BRIDGES & LOAD BALANCER PAGE (COMPACT TABBED UX) ════════════════════════ */
async function toggleBridgeInLb(b,checked){
  try{
    await api('PUT','/api/bridges/'+encodeURIComponent(b.name),{in_lb:checked});
    S.ov=await api('GET','/api/overview').catch(()=>S.ov);
    toast(t('saved'));showView();
  }catch(e){if(!e.handled)toast(e.message,1)}
}
async function toggleTunnelOnLb(tun,checked){
  try{
    if(checked){
      await api('POST','/api/tunnels/'+encodeURIComponent(tun.name)+'/bridge',{bridge_name:'__lb__',verify:false});
      toast(t('br_connected'));
    }else{
      await api('DELETE','/api/tunnels/'+encodeURIComponent(tun.name)+'/bridge',{stop_bridge:false});
      toast(t('br_unlinked'));
    }
    S.ov=await api('GET','/api/overview').catch(()=>S.ov);
    showView();
  }catch(e){if(!e.handled)toast(e.message,1)}
}
function bridgeOptionsModal(b){
  const wIn=h('input',{type:'number',min:'1',max:'100',value:String(b.weight??1)});
  const pIn=h('input',{type:'number',min:'1',max:'100',value:String(b.prio??10)});
  const lbChk=h('input',{type:'checkbox',checked:b.in_lb!==false});
  const mtuIn=h('input',{type:'number',min:'0',max:'1500',value:String(b.mtu??0)});
  const portIn=h('input',{type:'number',min:'1024',max:'65535',value:String(b.port||'')});
  const probesIn=h('textarea',{class:'br-cfg br-probes',spellcheck:'false',value:(b.probe_targets||[]).join('\n')});
  const err=h('div',{class:'err'});
  const saveBtn=h('button',{class:'btn pri',type:'button',text:t('save'),onclick:async()=>{
    err.textContent='';saveBtn.disabled=true;
    try{
      await api('PUT','/api/bridges/'+encodeURIComponent(b.name),{
        weight:+wIn.value||1, prio:+pIn.value||10, in_lb:lbChk.checked,
        mtu:+mtuIn.value||0, port:+portIn.value||undefined, probe_targets:probesIn.value
      });
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();toast(t('saved'));showView();
    }catch(e){if(!e.handled)err.textContent=e.message}finally{saveBtn.disabled=false}
  }});
  openModal([
    h('h3',{text:t('br_opt_title')+' · '+b.name}),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('br_opt_prio')}),pIn),
      h('label',{class:'f'},h('span',{text:t('br_opt_weight')}),wIn)),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('br_opt_port')}),portIn),
      h('label',{class:'f'},h('span',{text:t('br_opt_mtu')}),mtuIn)),
    h('label',{class:'row'},lbChk,h('span',{text:t('br_opt_inlb')})),
    h('label',{class:'f'},h('span',{text:t('br_opt_probes')}),probesIn),
    err,
    h('div',{class:'row'},saveBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function bridgeBindModal(targetBridge){
  const srcTun=targetBridge.startsWith('__tunnel:')?targetBridge.slice(9):'';
  const tuns=((S.ov&&S.ov.tunnels)||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp'&&(!srcTun||x.name!==srcTun));
  if(!tuns.length){toast(t('br_bind_none'),1);return}
  const sel=h('select',{},tuns.map(x=>h('option',{value:x.name,text:x.name+(x.bridge?' ('+(x.bridge.kind==='tunnel'?t('br_tun_lbl')+': '+x.bridge.tunnel:t('br_manage')+': '+x.bridge.name)+')':'')})));
  const err=h('div',{class:'err'});
  const goBtn=h('button',{class:'btn pri',type:'button',text:t('br_bind_go'),onclick:async()=>{
    err.textContent='';goBtn.disabled=true;
    try{
      await api('POST','/api/tunnels/'+encodeURIComponent(sel.value)+'/bridge',{bridge_name:targetBridge,verify:true});
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      closeModal();toast(t('br_connected'));showView();
    }catch(e){if(!e.handled)err.textContent=e.message}finally{goBtn.disabled=false}
  }});
  const label=targetBridge==='__lb__'?t('br_lb_title'):(srcTun?(t('br_tun_lbl')+': '+srcTun):targetBridge);
  openModal([
    h('h3',{text:t('br_bind_title')+' · '+label}),
    h('label',{class:'f'},h('span',{text:t('br_bind_pick')}),sel),
    err,
    h('div',{class:'row'},goBtn,h('button',{class:'btn',type:'button',onclick:closeModal,text:t('cancel')}))
  ]);
}
function viewBridges(m){
  const o=S.ov||{};
  const bs=o.bridges||[];
  const lb=o.bridge_lb||{enabled:false,mode:'failover',port:18100,proxy:'127.0.0.1:18100',sticky:false,kill_on_down:true,attempts:3,dial_ms:8000,total_ms:20000,state:'stopped',pool_healthy:0,pool_total:0,bound_tunnels:[]};
  const sum=o.bridge_summary||{total:bs.length,healthy:0,degraded:0,down:0,stopped:0,connecting:0,rx_bytes:0,tx_bytes:0,rate_rx:0,rate_tx:0,active_conns:0,total_conns:0};
  const totBytes=(sum.rx_bytes||0)+(sum.tx_bytes||0);
  if(!S.brTab) S.brTab='configs';

  // Compact header bar with live summary pills
  const testAllBtn=h('button',{class:'btn sm',type:'button',disabled:!bs.length,title:t('br_test_all'),text:t('br_test_all'),onclick:async()=>{
    testAllBtn.disabled=true;testAllBtn.textContent=t('br_verifying');
    try{
      await api('POST','/api/bridges/test-all',{});
      S.ov=await api('GET','/api/overview').catch(()=>S.ov);
      toast(t('saved'));showView();
    }catch(e){if(!e.handled)toast(e.message,1)}finally{testAllBtn.disabled=false;testAllBtn.textContent=t('br_test_all')}
  }});
  const headBar=h('div',{class:'br-bar'},
    h('div',{class:'row'},
      h('h2',{class:'br-h2',text:t('bridges')}),
      h('span',{class:'pill sm '+(sum.healthy>0?'ok':'dim'),text:`${sum.healthy||0}/${sum.total||0} ${t('br_st_healthy')}`}),
      h('span',{class:'tag mono ltr',text:fmtB(totBytes)}),
      lb.enabled?h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy('socks5://'+lb.proxy),text:'LB '+lb.proxy}):null),
    h('div',{class:'row'},
      testAllBtn,
      btn({icon:'plus',variant:'primary',sm:true,label:t('br_import_multi'),onclick:()=>importBridgesModal('')})));

  // Sub-tabs: VPN Configs | Load Balancer | Monitoring & Usage
  const tabs=[
    ['configs',t('br_tab_configs')+' ('+bs.length+')'],
    ['lb',t('br_tab_lb')+(lb.enabled?' · '+lb.pool_total:'')],
    ['monitor',t('br_tab_mon')]
  ];
  const tabBar=h('div',{class:'seg br-tabs'},tabs.map(([k,lbl])=>
    h('button',{class:S.brTab===k?'on':'',type:'button',onclick:()=>{S.brTab=k;showView()},text:lbl})));

  let body;
  if(S.brTab==='configs'){
    let vpnEl;
    if(!bs.length){
      vpnEl=h('div',{class:'pc br-card br-empty'},
        ico('bridges'),
        h('h3',{text:t('br_empty_title')}),
        h('div',{class:'hint',text:t('br_empty_hint')}),
        btn({icon:'plus',variant:'primary',label:t('br_import_multi'),onclick:()=>importBridgesModal('')}));
    }else{
      vpnEl=h('div',{class:'pc br-compact-list'},bs.map(b=>{
        const busy=(S.brBusy||{})[b.name];
        const st=b.state||'connecting';
        const isUp=b.desired==='up';
        const bTot=(b.rx_bytes||0)+(b.tx_bytes||0);
        const pct=totBytes>0?Math.round(bTot*100/totBytes):0;
        const lbSw=h('input',{type:'checkbox',checked:b.in_lb!==false,onchange:()=>toggleBridgeInLb(b,lbSw.checked)});
        const errTxt=fmtBrErr(b.error);
        return h('div',{class:'br-item'},
          h('div',{class:'br-item-main'},
            h('div',{class:'br-item-id'},
              h('i',{class:'dot '+brDotCls(st)}),
              h('b',{text:b.name}),
              h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
              h('span',{class:'pill sm '+brPillCls(st),title:errTxt||'',text:t('br_st_'+st)+(b.ms?' · '+b.ms+' ms':'')}),
              h('span',{class:'lbl mono ltr',text:b.endpoint||'—'}),
              h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy('socks5://'+b.proxy),text:':'+b.port})),
            h('div',{class:'br-item-sub'},
              bridgeChecksEl(b),
              h('span',{class:'lbl mono ltr',text:`↓${fmtB(b.rx_bytes||0)} ↑${fmtB(b.tx_bytes||0)} · ${b.active_conns||0}c`}),
              b.bound_tunnels&&b.bound_tunnels.length?h('span',{class:'tag',text:'→ '+b.bound_tunnels.join(', ')}):null,
              errTxt?h('span',{class:'br-err-inline',text:errTxt}):null)),
          h('div',{class:'br-item-right'},
            h('label',{class:'br-inlb-pill',title:t('br_opt_inlb')},lbSw,h('span',{text:t('br_in_lb_short')}),h('span',{class:'mono lbl',text:`P${b.prio??10}·W${b.weight??1}`})),
            h('div',{class:'row br-item-acts'},
              h('button',{class:'btn xs pri',type:'button',disabled:!!busy,title:t('br_verify'),onclick:()=>bridgeAct(b.name,'test'),text:busy==='test'?'…':t('br_test_short')}),
              h('button',{class:'btn xs',type:'button',disabled:!!busy,title:isUp?t('br_stop'):t('br_start'),onclick:()=>bridgeAct(b.name,isUp?'stop':'start'),text:isUp?t('br_stop'):t('br_start')}),
              h('button',{class:'btn xs',type:'button',title:t('br_options'),onclick:()=>bridgeOptionsModal(b),text:t('br_edit_short')}),
              h('button',{class:'btn xs dng',type:'button',title:t('del'),onclick:()=>bridgeDeleteModal(b),text:'×'}))));
      }));
    }
    const reusableTuns=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).socks5_port);
    const tunBridgeCard=reusableTuns.length?pcard('tunnels',t('br_tun_card'),null,
      h('div',{class:'br-compact-list'},reusableTuns.map(tn=>{
        const st=tunState(tn), sp=tn.config.socks5_port, px='127.0.0.1:'+sp;
        const users=(o.tunnels||[]).filter(u=>u.name!==tn.name&&u.bridge&&u.bridge.kind==='tunnel'&&u.bridge.tunnel===tn.name).map(u=>u.name);
        return h('div',{class:'br-item'},
          h('div',{class:'br-item-main'},
            h('div',{class:'br-item-id'},
              h('i',{class:'dot '+({active:'ok',pending:'warn'}[st]||'bad')}),
              h('b',{text:tn.name}),
              h('span',{class:'br-kind',text:'SOCKS5'}),
              h('span',{class:'pill sm '+({active:'ok',pending:'warn'}[st]||'bad'),text:t(st)}),
              h('button',{class:'btn xs mono ltr',type:'button',title:t('copy'),onclick:()=>copy(px),text:px}),
              users.length?h('span',{class:'tag',text:'→ '+users.join(', ')}):null)),
          h('div',{class:'br-item-right'},
            h('button',{class:'btn xs pri',type:'button',disabled:reusableTuns.length<2,onclick:()=>bridgeBindModal('__tunnel:'+tn.name),text:t('br_tun_use')})));
      }))):null;
    body=h('div',{class:'stack'},vpnEl,tunBridgeCard);
  }else if(S.brTab==='lb'){
    const clientTuns=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).transport!=='tcp');
    const poolMembers=bs.filter(b=>b.in_lb!==false);
    const lbSt=lb.enabled?(lb.state||'connecting'):'stopped';

    // Visual 3-stage routing pipeline diagram: Tunnels -> Load Balancer -> Pool
    const flow=h('div',{class:'pc br-flow'},
      h('div',{class:'br-fnode'},
        h('span',{class:'lbl',text:t('br_flow_in')}),
        h('div',{class:'br-fchips'},lb.bound_tunnels&&lb.bound_tunnels.length?lb.bound_tunnels.map(tn=>h('span',{class:'tag',text:tn})):h('span',{class:'hint',text:t('br_flow_no_tun')}))),
      h('span',{class:'br-farrow',text:'→'}),
      h('div',{class:'br-fnode br-fnode-mid'},
        h('div',{class:'row'},h('span',{class:'lbl',text:t('br_flow_lb')}),h('span',{class:'pill sm '+brPillCls(lbSt),text:t('br_st_'+lbSt)})),
        h('b',{class:'mono ltr',text:lb.enabled?('socks5://'+lb.proxy):t('c_off')}),
        h('span',{class:'hint',text:t('br_lb_m_'+(lb.mode||'failover'))})),
      h('span',{class:'br-farrow',text:'→'}),
      h('div',{class:'br-fnode'},
        h('span',{class:'lbl',text:t('br_flow_out')+' ('+poolMembers.length+')'}),
        h('div',{class:'br-fchips'},poolMembers.length?poolMembers.map(b=>h('span',{class:'tag'},h('i',{class:'dot '+brDotCls(b.state||'down')}),' ',b.name)):h('span',{class:'hint',text:t('br_flow_no_pool')}))));

    // Left column: Connected Tunnels (1-click toggles) + Pool Members
    const tunBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('tunnels'),h('span',{class:'pct',text:t('br_lb_tunnels')})),
      h('div',{class:'hint',text:t('br_lb_tunnels_hint')}),
      clientTuns.length?h('div',{class:'br-tun-pills'},clientTuns.map(tn=>{
        const on=!!(tn.bridge&&tn.bridge.name==='__lb__');
        const chk=h('input',{type:'checkbox',checked:on,onchange:()=>toggleTunnelOnLb(tn,chk.checked)});
        return h('label',{class:'br-tun-chip'+(on?' on':'')},chk,h('b',{text:tn.name}),h('span',{class:'lbl',text:on?'→ LB':(tn.bridge?('→ '+tn.bridge.name):'Direct')}));
      })):h('div',{class:'hint',text:t('br_bind_none')}));

    const poolBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('shield'),h('span',{class:'pct',text:t('br_lb_members')}),h('span',{class:'grow'}),h('button',{class:'btn xs',type:'button',onclick:()=>importBridgesModal(''),text:'+ '+t('br_add')})),
      h('div',{class:'hint',text:t('br_lb_members_hint')}),
      bs.length?h('div',{class:'stack-xs'},bs.map(b=>{
        const sw=h('input',{type:'checkbox',checked:b.in_lb!==false,onchange:()=>toggleBridgeInLb(b,sw.checked)});
        return h('div',{class:'br-prow'},
          sw,
          h('i',{class:'dot '+brDotCls(b.state||'down')}),
          h('b',{text:b.name}),
          h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}),
          h('span',{class:'lbl mono',text:`P${b.prio??10} · W${b.weight??1}`}),
          h('span',{class:'grow'}),
          h('button',{class:'btn xs',type:'button',onclick:()=>bridgeOptionsModal(b),text:t('br_edit_short')}));
      })):h('div',{class:'hint',text:t('br_empty_title')}));

    // Right column: Compact LB settings with live strategy explanation
    const lbEn=h('input',{type:'checkbox',checked:!!lb.enabled});
    const lbMode=h('select',{},['fastest','latency','failover','rr','lc','weighted','aggregate'].map(k=>h('option',{value:k,text:t('br_lb_m_'+k)})));
    lbMode.value=lb.mode||'failover';
    const modeDesc=h('div',{class:'hint',text:t('br_lb_desc_'+(lb.mode||'failover'))});
    lbMode.addEventListener('change',()=>{modeDesc.textContent=t('br_lb_desc_'+lbMode.value)});
    const lbPort=h('input',{type:'number',min:'1024',max:'65535',value:String(lb.port||18100)});
    const lbSticky=h('input',{type:'checkbox',checked:!!lb.sticky});
    const lbKill=h('input',{type:'checkbox',checked:lb.kill_on_down!==false});
    const lbAtt=h('input',{type:'number',min:'1',max:'8',value:String(lb.attempts||3)});
    const lbDial=h('input',{type:'number',min:'1000',max:'30000',value:String(lb.dial_ms||8000)});
    const lbTot=h('input',{type:'number',min:'2000',max:'60000',value:String(lb.total_ms||20000)});
    const lbSave=h('button',{class:'btn pri sm',type:'button',text:t('br_lb_save'),onclick:async()=>{
      lbSave.disabled=true;
      try{
        await api('PUT','/api/bridges/lb',{
          enabled:lbEn.checked, mode:lbMode.value, port:+lbPort.value||18100,
          sticky:lbSticky.checked, kill_on_down:lbKill.checked,
          attempts:+lbAtt.value||3, dial_ms:+lbDial.value||8000, total_ms:+lbTot.value||20000
        });
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);
        toast(t('saved'));showView();
      }catch(e){if(!e.handled)toast(e.message,1)}finally{lbSave.disabled=false}
    }});
    const lbTest=h('button',{class:'btn sm',type:'button',disabled:!lb.enabled,text:t('br_lb_verify'),onclick:async()=>{
      lbTest.disabled=true;lbTest.textContent=t('br_verifying');
      try{
        const r=await api('POST','/api/bridges/lb/test',{});
        toast(r.ok?(t('br_st_healthy')+(r.result&&r.result.ms?' · '+r.result.ms+' ms':'')):(fmtBrErr(r.result&&r.result.error)||t('br_st_down')),!r.ok);
        S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView();
      }catch(e){if(!e.handled)toast(e.message,1)}finally{lbTest.disabled=false;lbTest.textContent=t('br_lb_verify')}
    }});
    const errTxt=fmtBrErr(lb.error);
    const cfgBox=h('div',{class:'pc stack-sm'},
      h('div',{class:'pch'},ico('settings'),h('span',{class:'pct',text:t('br_lb_title')})),
      h('label',{class:'row'},lbEn,h('b',{text:t('br_lb_enable')})),
      h('div',{class:'two'},
        h('label',{class:'f'},h('span',{text:t('br_lb_mode')}),lbMode),
        h('label',{class:'f'},h('span',{text:t('br_lb_port')}),lbPort)),
      modeDesc,
      h('label',{class:'row'},lbSticky,h('span',{text:t('br_lb_sticky')})),
      h('label',{class:'row'},lbKill,h('span',{text:t('br_lb_kill')})),
      h('details',{class:'adv'},
        h('summary',{},h('span',{text:t('br_lb_adv')}),h('span',{class:'asub',text:`${lb.attempts||3}× · ${lb.dial_ms||8000}ms`})),
        h('div',{class:'adv-grid'},
          h('label',{class:'f'},h('span',{text:t('br_lb_attempts')}),lbAtt),
          h('label',{class:'f'},h('span',{text:t('br_lb_dial')}),lbDial),
          h('label',{class:'f'},h('span',{text:t('br_lb_total')}),lbTot))),
      lb.checked_at?bridgeChecksEl(lb):null,
      errTxt?h('div',{class:'br-note bad',text:errTxt}):null,
      h('div',{class:'row acts'},lbSave,lbTest));

    body=h('div',{class:'stack'},flow,h('div',{class:'br-lb-2col'},h('div',{class:'stack'},tunBox,poolBox),cfgBox));
  }else{
    // Tab 3: Monitoring & Usage
    const rtts=bs.map(b=>b.ms).filter(v=>typeof v==='number'&&v>0);
    const avgRtt=rtts.length?Math.round(rtts.reduce((a,b)=>a+b,0)/rtts.length)+' ms':'—';
    const totFails=bs.reduce((a,b)=>a+(b.fails||0),0);
    const kpi=(ic,lbl,val,sub)=>h('div',{class:'card br-kpi'},
      h('div',{class:'br-kpi-h'},ico(ic),h('span',{class:'lbl',text:lbl})),
      h('div',{class:'br-kpi-v mono ltr',text:val}),
      h('div',{class:'hint',text:sub}));
    const kpiRow=h('div',{class:'br-kpis'},
      kpi('bridges',t('br_kpi_active'),`${sum.healthy||0} / ${sum.total||0}`,`${t('br_st_degraded')}: ${sum.degraded||0} · ${t('br_st_down')}: ${sum.down||0}`),
      kpi('net',t('br_kpi_usage'),fmtB(totBytes),`↓ ${fmtB(sum.rx_bytes||0)} · ↑ ${fmtB(sum.tx_bytes||0)}`),
      kpi('tunnels',t('br_kpi_conns'),String(sum.active_conns||0),`${sum.total_conns||0} ${t('br_total_conns')}`),
      kpi('clock',t('br_avg_rtt'),avgRtt,`${totFails} ${t('br_fails')}`));

    const tblRows=bs.map(b=>{
      const st=b.state||'down';
      const bTot=(b.rx_bytes||0)+(b.tx_bytes||0);
      const pct=totBytes>0?Math.round(bTot*100/totBytes):0;
      const routeParts=[];
      if(b.in_lb!==false) routeParts.push(`LB (P${b.prio??10}·W${b.weight??1})`);
      if(b.bound_tunnels&&b.bound_tunnels.length) routeParts.push(...b.bound_tunnels);
      return h('tr',{},
        h('td',{},h('div',{class:'row'},h('b',{text:b.name}),h('span',{class:'br-kind',text:b.kind==='wireguard'?'WG':'OVPN'}))),
        h('td',{},h('span',{class:'pill sm '+brPillCls(st),text:t('br_st_'+st)+(b.ms?' · '+b.ms+'ms':'')})),
        h('td',{},bridgeChecksEl(b)),
        h('td',{class:'mono ltr'},fmtB(b.rx_bytes||0)+' ',h('span',{class:'lbl',text:'('+fmtR(b.rate_rx||0)+')'})),
        h('td',{class:'mono ltr'},fmtB(b.tx_bytes||0)+' ',h('span',{class:'lbl',text:'('+fmtR(b.rate_tx||0)+')'})),
        h('td',{class:'mono ltr'},`${b.active_conns||0}/${b.total_conns||0}`,totBytes>0?h('progress',{class:'br-meter br-meter-sm',max:'100',value:String(pct)}):null),
        h('td',{class:'lbl'},routeParts.join(' · ')||'—'));
    });
    const tbl=bs.length?h('div',{class:'pc br-tblwrap'},
      h('table',{class:'br-tbl'},
        h('thead',{},h('tr',{},
          h('th',{text:t('br_col_cfg')}),h('th',{text:t('br_col_status')}),h('th',{text:t('br_col_checks')}),
          h('th',{text:t('br_col_dl')}),h('th',{text:t('br_col_ul')}),h('th',{text:t('conns')}),h('th',{text:t('br_col_route')}))),
        h('tbody',{},tblRows))):h('div',{class:'pc hint',text:t('br_empty_title')});
    body=h('div',{class:'stack'},kpiRow,tbl);
  }

  m.replaceChildren(headBar,tabBar,body);
}
function uplinkOverview(o){
  const rows=(o.tunnels||[]).filter(x=>x.role==='client'&&(x.config||{}).uplink_mode==='split');
  if(!rows.length)return null;
  return pcard('net',t('upl_title'),null,rows.map(x=>{
    const u=x.uplink||{},sh=u.proxy_share_pct,have=sh!=null&&u.downlink_bytes_spoof>0;
    return h('div',{class:'kvr'},h('span',{class:'lbl',text:x.name+' · '+(u.uplink_connected?t('upl_up'):t('upl_down'))+' · ↻'+(u.uplink_reconnects??0)}),
      h('b',{dir:'ltr',text:(u.uplink_rtt_ms?u.uplink_rtt_ms+' ms':'—')+' · '+(have?sh.toFixed(1)+'%':'—')+(have&&sh>0?' · ≈'+Math.round(100/sh)+'×':'')}));
  }));
}
/* Inline Test & Speedtest card directly on each Tunnel page (state cached in S.sp across 3s refreshes) */
function tunnelSpeedCard(x){
  S.sp=S.sp||{};
  const st=S.sp[x.name]||(S.sp[x.name]={loaded:false,busy:false,results:[],defaultUrl:'',url:'',streams:4,msg:''});
  if(!st.loaded&&!st.loading&&x.role==='client'){
    st.loading=true;
    api('GET','/api/speedtest?name='+encodeURIComponent(x.name)).then(r=>{
      st.loaded=true;st.loading=false;st.results=r.results||[];st.defaultUrl=r.default_url||'';
      if(S.view==='tunnels'&&S.tun===x.name) showView();
    }).catch(()=>{st.loading=false});
  }
  const c=x.config||{}, isSplit=(x.role==='client'&&c.uplink_mode==='split');
  const headActs=h('div',{class:'row'},
    h('button',{class:'btn sm',type:'button',onclick:()=>testModal(x,true),text:t('tun_link_test')}),
    isSplit?h('button',{class:'btn sm',type:'button',onclick:()=>runUpTest(x.name),text:t('upl_test')}):null);
  if(x.role!=='client'){
    return pcard('health',t('tun_test_card'),headActs,h('div',{class:'hint',text:t('srv_test_hint')}));
  }
  const urlIn=h('input',{class:'mono',value:st.url,placeholder:st.defaultUrl||'https://speed.cloudflare.com/__down?bytes=50000000',autocomplete:'off',spellcheck:'false',autocapitalize:'off'});
  urlIn.addEventListener('input',()=>{st.url=urlIn.value});
  const strSel=h('select',{},[1,2,4,8].map(n=>h('option',{value:String(n),text:String(n)})));
  strSel.value=String(st.streams||4);
  strSel.addEventListener('change',()=>{st.streams=+strSel.value||4});
  const runBtn=h('button',{class:'btn pri sm',type:'button',disabled:st.busy,text:st.busy?t('sp_running'):t('sp_run'),onclick:async()=>{
    st.busy=true;st.msg='';showView();
    try{
      const r=await api('POST','/api/speedtest',{name:x.name,url:(st.url||'').trim(),streams:st.streams||4,seconds:8});
      if(!r.success) st.msg=r.error||t('sp_fail');
      const g=await api('GET','/api/speedtest?name='+encodeURIComponent(x.name));
      st.results=g.results||[];st.defaultUrl=g.default_url||st.defaultUrl;
    }catch(e){if(!e.handled)st.msg=e.message}
    finally{st.busy=false;showView()}
  }});
  const clrBtn=h('button',{class:'btn sm',type:'button',disabled:st.busy||!st.results.length,text:t('sp_clear'),onclick:async()=>{
    try{await api('POST','/api/speedtest/clear',{name:x.name});st.results=[];st.msg='';showView()}catch(e){if(!e.handled)toast(e.message,1)}
  }});
  const okList=st.results.filter(r=>r.success);
  const lastOk=okList.length?okList[okList.length-1]:null;
  const rows=st.results.length?st.results.slice(-5).reverse().map(r=>h('div',{class:'sprow'},
    h('span',{class:'lbl',text:new Date(r.ts*1000).toLocaleString()}),
    h('b',{text:r.success?r.mbps.toFixed(1)+' Mbps':'—'}),
    h('span',{class:'lbl',text:r.ttfb_ms!=null?t('sp_ttfb')+' '+Math.round(r.ttfb_ms)+' ms':''}),
    h('span',{class:'pill sm '+(r.success?'ok':'bad'),title:r.error||'',text:(r.ok_streams||0)+'/'+r.streams+' '+(r.success?t('sp_ok'):t('sp_fail'))})
  )):[h('div',{class:'hint',text:t('sp_none')})];
  return pcard('health',t('tun_test_card'),headActs,
    h('div',{class:'hint',text:t('sp_hint')}),
    h('div',{class:'two'},
      h('label',{class:'f'},h('span',{text:t('sp_url')}),urlIn),
      h('label',{class:'f'},h('span',{text:t('sp_streams')}),strSel)),
    h('div',{class:'row'},runBtn,clrBtn,lastOk?h('span',{class:'pill sm ok mono ltr',text:lastOk.mbps.toFixed(1)+' Mbps'+(lastOk.ttfb_ms!=null?' · '+Math.round(lastOk.ttfb_ms)+'ms':'')}):null),
    st.msg?h('div',{class:'err',text:st.msg}):null,
    okList.length>1?h('div',{class:'chartwrap'},miniChart(okList.map(r=>r.mbps),{fmt:v=>v.toFixed(1)+' Mbps'})):null,
    h('div',{class:'sphist'},rows));
}
/* ════════════════════════ TUNNEL DETAIL PAGE ════════════════════════ */
function tunnelPage(x){
  const c=x.config||{},l5=x.log5||{info:0,warn:0,error:0},hs=x.history||{},nt=x.net_totals||{};
  const known=x.traffic_src&&x.traffic_src!=='none';
  const busy=(S.pending||{})[x.name];
  const acts=[
    h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,x.active==='active'?'restart':'start'),text:busy&&busy!=='stop'?t('working'):(x.active==='active'?t('restart'):t('start'))}),
    x.active==='active'&&h('button',{class:'btn sm',disabled:!!busy,onclick:()=>act(x.name,'stop'),text:busy==='stop'?t('working'):t('stop')}),
    h('button',{class:'btn sm',onclick:()=>{S.logs.name=x.name;S.view='logs';renderShell()},text:t('logs')}),
    h('button',{class:'btn sm',onclick:()=>formModal('edit',x),text:t('edit')}),
    h('button',{class:'btn sm',onclick:()=>linkModal(x),text:t('link')}),
    h('button',{class:'btn sm',onclick:()=>metaModal(x),text:t('tm_edit')}),
    h('button',{class:'btn sm',onclick:()=>keyModal(x),text:t('key')}),
    h('button',{class:'btn sm',onclick:()=>testModal(x),text:t('test')}),
    x.name!=='main'&&h('button',{class:'btn sm dng',onclick:()=>del(x),text:t('del')})];
  const addr=`${c.real_ip||'?'} ⇄ ${c.peer_real_ip||'?'}  ·  ${(c.transport||'spoof')==='tcp'?'TCP':'UDP '+(c.data_port||'?')+' · ICMP '+(c.icmp_id??'?')}`;
  const kvr=(k,v)=>h('div',{class:'kvr'},h('span',{class:'lbl',text:k}),typeof v==='object'&&v&&v.nodeType?v:h('b',{text:v}));
  const sock=x.role==='client'?h('span',{class:'v'},'127.0.0.1:'+(c.socks5_port||'?'),h('button',{class:'btn xs',title:t('socks_edit'),onclick:()=>socksModal(x),text:'✎'})):null;
  const q=x.arq||{};
  const sess=h('div',{class:'pc sessc'},
    h('div',{class:'pch'},ico('tunnels'),h('span',{class:'pct',text:t('conn_stats')}),h('span',{class:'grow'}),x.role==='client'&&x.socks_conns!=null?h('span',{class:'tag',title:t('conn_local'),text:t('conn_local')+' '+x.socks_conns}):null),
    h('div',{class:'bigv'},h('span',{class:'n',text:known||x.role!=='client'?String(x.conns??0):'—'})),
    h('div',{class:'lbl subl',text:t('tun_sessions')}),
    chartStats(hs.conns),
    h('div',{class:'chartwrap'},miniChart(hs.conns,{cls:'grn'})));
  return h('div',{class:'tpage'},
    h('div',{class:'pc headc'},
      h('div',{class:'hl'},h('div',{class:'row'},h('b',{class:'tn',text:x.name}),tmChip(x),h('span',{class:'tag',text:t(x.role)}),pill(tunState(x)),
          h('span',{class:'lbl'},t('uptime')+' '+fmtD(x.uptime)+' · '+t('restarts')+' '+(x.restarts??0)),
          x.uptime24!=null&&h('span',{class:'pill sm '+(x.uptime24>=90?'ok':x.uptime24>=80?'warn':'bad'),title:t('h_up24'),text:t('up24')+' '+x.uptime24+'%'})),
        h('div',{class:'lbl mono addr',text:addr}),(x.tmeta&&x.tmeta.note)&&h('div',{class:'tnote',text:x.tmeta.note}),linkBox(x),
        x.listening===false&&x.active==='active'&&h('div',{class:'pill bad sm',text:t('not_listening')})),
      h('div',{class:'acts2'},acts)),
    h('div',{class:'statgrid'},
      bigStat('net',t('rtt'),q.srtt_ms!=null?String(Math.round(q.srtt_ms)):'—','ms',q.rttvar_ms!=null?t('ag_jitter')+' '+Math.round(q.rttvar_ms)+' ms':'',hs.srtt,v=>Math.round(v)+' ms'),
      bigStat('restart',t('ag_retx'),q.retx_pct!=null?q.retx_pct.toFixed(1):'—','%',(q.gave_up!=null?t('ag_gaveup')+' '+q.gave_up:''),hs.retx,v=>v.toFixed(1)+'%','grn'),
      bigStat('cpu',t('cpu'),String(x.cpu??0),'%','',hs.cpu,v=>v.toFixed(0)+'%'),
      bigStat('ram',t('rss'),fmtB(x.rss),'','',hs.rss,v=>fmtB(v))),
    h('div',{class:'duo'},
      speedCard(t('traffic'),known?t('tun_payload'):t('nocore'),known?fmtR(x.tx):'—',known?fmtR(x.rx):'—',hs.tx,hs.rx,fmtB(nt.tx||0),fmtB(nt.rx||0),null),
      sess),
    bridgeCard(x),
    uplinkCard(x),
    tunnelSpeedCard(x),
    reverseCard(x),
    h('div',{class:'duo'},
      h('div',{class:'pc agentc'},agentBox(x)),
      pcard('settings',t('details'),null,
        kvr(t('f_addr'),addr),
        x.role==='client'?kvr('SOCKS5',sock):kvr(t('f_tun'),String(c.tunnel_count??'')),
        kvr(t('uptime'),fmtD(x.uptime)),
        kvr(t('restarts'),String(x.restarts??0)),
        kvr('log 5m',`${l5.info} / ${l5.warn} / ${l5.error}`),
        kvr(t('last_est'),x.last_established?fmtD(S.ov.now-x.last_established)+' '+t('ago'):t('never')))));
}
/* ════════════════════════ TUNNELS LIST PAGE ════════════════════════ */
function viewTunnels(m){
  const o=S.ov,names=o.tunnels.map(x=>x.name);
  if(!names.includes(S.tun))S.tun=names[0];
  const x=o.tunnels.find(y=>y.name===S.tun);
  const tabs=h('div',{class:'seg'},o.tunnels.map(y=>h('button',{class:y.name===S.tun?'on':'',onclick:()=>{S.tun=y.name;showView()}},h('i',{class:'dot '+({active:'ok',pending:'warn'}[tunState(y)]||'bad')}),h('span',{text:y.name}),(y.tmeta&&y.tmeta.label)&&h('span',{class:'mc-dot mc-'+(y.tmeta.color||'none'),title:y.tmeta.label}))));
  m.replaceChildren(
    h('div',{class:'toolbar tsel'},tabs,h('span',{class:'grow'}),
      h('button',{class:'btn pri',onclick:async()=>{try{const mm=await api('GET','/api/meta');if(mm&&mm.defaults)S.meta.defaults=mm.defaults}catch(e){}formModal('create')}},ico('plus'),h('span',{text:t('create')})),
      h('button',{class:'btn',onclick:()=>wizardModal(),text:t('wz_btn')})),
    x?tunnelPage(x):h('div',{class:'pc',text:t('no_tunnels')}));
}
/* Field definitions for the create/edit tunnel form */
function fieldDefs(role){
  const me=t(role),peer=t(role==='client'?'server':'client');
  return [
   {sec:'sec_general'},
   {k:'name',l:t('f_name'),create:true},
   {k:'transport',l:t('f_transport'),hint:t('h_transport'),opts:[['spoof','UDP + ICMP (spoofed)'],['tcp','TCP (standard)']]},
   {sec:'sec_addr'},
   {k:'real_ip',l:`${t('f_real')} (${me})`},{k:'peer_real_ip',l:`${t('f_real')} (${peer})`},
   {k:'spoofed_ip',l:`${t('f_spoof')} (${me})`},{k:'peer_spoofed_ip',l:`${t('f_spoof')} (${peer})`},
   {k:'spoofed_ip_pool',l:t('f_pool'),list:true},
   {k:'allowed_peers',l:t('f_peerpool'),list:true,hint:t('h_peerpool')},
   {sec:'sec_port'},
   {k:'data_port',l:t('f_port')},{k:'icmp_id',l:t('f_icmp')},{k:'interface',l:t('f_iface'),select:true},
   role==='client'&&{k:'socks5_port',l:t('f_socks')},
   {sec:'sec_perf'},
   {k:'mtu',l:t('f_mtu')},{k:'initial_cwnd',l:t('f_cwnd')},
   {k:'max_retries',l:t('f_retries'),hint:t('h_retries')},{k:'rto_min_ms',l:t('f_rto'),hint:t('h_rto')},{k:'reorder_tolerance_ms',l:t('f_reorder'),hint:t('h_reorder')},{k:'loss_decrease_pct',l:t('f_lossdec'),hint:t('h_lossdec')},
   {k:'tunnel_count',l:t('f_tun')},
   role==='client'&&{sec:'sec_uplink'},
   role==='client'&&{k:'uplink_mode',l:t('f_uplink'),hint:t('h_uplink'),opts:[['direct',t('up_direct')],['split',t('up_split')]]},
   role==='client'&&{k:'uplink_proxy',l:t('f_upproxy'),hint:t('h_upproxy'),cond:true},
   role==='client'&&{k:'uplink_port',l:t('f_upsport'),hint:t('h_upsport'),cond:true},
   role==='client'&&{k:'uplink_proxy_user',l:t('f_upuser'),cond:true},
   role==='client'&&{k:'uplink_proxy_pass',l:t('f_uppass'),hint:t('h_uppass_opt'),cond:true},
   role==='client'&&{k:'uplink_conns',l:t('f_upconns'),cond:true},
   role==='client'&&{k:'uplink_ack_every',l:t('f_upack'),hint:t('h_upack'),cond:true},
   role==='server'&&{sec:'sec_uplink_srv'},
   role==='server'&&{k:'uplink_listen',l:t('f_uplisten'),opts:[['false',t('up_off')],['true',t('up_on')]]},
   role==='server'&&{k:'uplink_port',l:t('f_upport'),hint:t('h_upport')},
   role==='server'&&{sec:'sec_rev_srv'},
   role==='server'&&{k:'reverse_socks_listen',l:t('f_revlisten'),hint:t('h_revlisten')},
   role==='server'&&{k:'reverse_socks_user',l:t('f_revuser')},
   role==='server'&&{k:'reverse_socks_pass',l:t('f_revpass'),hint:t('h_uppass')},
   role==='server'&&{k:'reverse_socks_public',l:t('f_revpublic'),hint:t('h_revpublic'),opts:[['false',t('up_off')],['true',t('up_on')]]},
   role==='client'&&{sec:'sec_rev_cli'},
   role==='client'&&{k:'reverse_allow',l:t('f_revallow'),hint:t('h_revallow')},
   {sec:'sec_rel'},
   {k:'auto_restart',l:t('f_autorestart'),hint:t('h_autorestart'),opts:[['on-failure',t('ar_fail')],['always',t('ar_always')],['no',t('ar_no')]]},
   {k:'restart_sec',l:t('f_restartsec')},{k:'periodic_restart_h',l:t('f_periodic'),hint:t('h_periodic')},
   {sec:'sec_sec'},
   {k:'pre_shared_key',l:t('f_key'),key:true}
  ].filter(Boolean);
}
/* SOCKS5 port change modal (client tunnels) */
function socksModal(x){
  const cur=(x.config||{}).socks5_port||1080;
  const inp=h('input',{value:cur,inputmode:'numeric'});
  const err=h('div',{class:'err'});
  const save=h('button',{class:'btn pri',text:t('apply'),onclick:async()=>{
    err.textContent='';
    const v=+inp.value;
    if(!(Number.isInteger(v)&&v>=1024&&v<=65535)){err.textContent=t('f_socks')+': 1024-65535';return}
    if(v===cur){closeModal();return}
    try{await api('PUT','/api/tunnels/'+x.name,{socks5_port:v});toast(t('saved'));closeModal();S.ov=await api('GET','/api/overview').catch(()=>S.ov);showView()}
    catch(e){if(!e.handled){err.textContent=(e.data&&e.data.errors&&e.data.errors.socks5_port)?e.data.errors.socks5_port:e.message}}
  }});
  openModal([h('h3',{text:t('f_socks')+' · '+x.name}),
    h('div',{class:'hint',text:t('socks_hint')}),
    h('label',{class:'f'},h('span',{text:t('f_socks')}),inp),err,
    h('div',{class:'row'},save,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  setTimeout(()=>{inp.focus();inp.select()},50);
}
/* ════ CREATE / EDIT TUNNEL FORM MODAL (NeoTunnel-inspired progressive disclosure & 3-way uplink picker) ════ */
function formModal(mode,x,prefill){
  const role=S.meta.role,defs=fieldDefs(role),d=S.meta.defaults,cfg=(x&&x.config)||{},inputs={},errs={};
  const init=k=>{
    if(prefill&&prefill[k]!=null) return Array.isArray(prefill[k])?prefill[k].join(','):String(prefill[k]);
    if(mode==='edit'){const v=cfg[k];return Array.isArray(v)?v.join(','):(v==null?(k.startsWith('uplink_')&&k in d?String(d[k]):''):String(v))}
    if(k==='real_ip') return S.meta.detect_ip||''; if(k in d) return String(d[k]); if(k==='interface') return 'auto'; return '';
  };
  const ADV_SECS=new Set(['sec_perf','sec_rel']);
  let inAdv=false;
  const rows=[],advRows=[];
  for(const f of defs){
    if(f.sec){
      inAdv=ADV_SECS.has(f.sec);
      (inAdv?advRows:rows).push(h('div',{class:'fsec',text:t(f.sec)}));
      continue;
    }
    if(f.create&&mode==='edit') continue;
    let inp;
    if(f.opts){inp=h('select',{},f.opts.map(o=>h('option',{value:o[0],text:o[1]})));inp.value=init(f.k)||f.opts[0][0];if(![...inp.options].some(o=>o.value===inp.value))inp.value=f.opts[0][0]}
    else if(f.select){inp=h('select',{},h('option',{value:'auto',text:t('auto')}),S.meta.ifaces.map(i=>h('option',{value:i,text:i})));inp.value=init(f.k)||'auto';if(![...inp.options].some(o=>o.value===inp.value))inp.add(new Option(inp.value,inp.value)),inp.value=init(f.k)}
    else inp=h('input',{value:mode==='edit'&&f.key?'':init(f.k),autocomplete:'off',spellcheck:'false',class:'mono'});
    inputs[f.k]=inp;errs[f.k]=h('div',{class:'err'});
    const fieldEl=h('label',{class:'f'},h('span',{text:f.l}),f.key?h('div',{class:'row'},inp,h('button',{class:'btn sm',type:'button',onclick:async()=>{inp.value=(await api('POST','/api/keygen',{})).key},text:t('gen')})):inp,f.hint&&h('div',{class:'hint',text:f.hint}),errs[f.k]);
    (inAdv?advRows:rows).push(fieldEl);
  }
  if(advRows.length){
    rows.push(h('details',{class:'adv'},
      h('summary',{},h('span',{text:t('adv_tuning')}),h('span',{class:'asub',text:t('adv_tuning_sub')})),
      h('div',{class:'adv-grid'},advRows)));
  }
  const upMode=inputs.uplink_mode;
  let uplinkChoices=null;
  let clearPwChk=null;
  let clearPwRow=null;
  let quickProxyRow=null;
  let pickedMode='direct';
  if(upMode){
    pickedMode=(x&&x.bridge&&upMode.value==='split')?'bridge':(upMode.value==='split'?'split':'direct');
    const mkChoice=(val,title,desc,feat)=>{
      const btn=h('button',{type:'button',class:'choice'+(feat?' br-feat':'')},
        h('div',{class:'ct',text:title}),
        h('div',{class:'cd',text:desc}));
      btn.addEventListener('click',()=>{
        if(val==='bridge'){
          if(mode==='edit'&&x){closeModal();bridgeModal(x);return}
          upMode.value='split';
          pickedMode='split';
        }else{
          upMode.value=val;
          pickedMode=val;
        }
        syncUp();
      });
      btn._val=val;
      return btn;
    };
    const cDirect=mkChoice('direct',t('up_direct'),t('up_direct_desc'),false);
    const cSplit=mkChoice('split',t('up_split'),t('up_split_desc'),false);
    const cBridge=mode==='edit'&&x?mkChoice('bridge',t('up_bridge'),t('up_bridge_desc'),true):null;
    uplinkChoices=h('div',{class:'choices'},cDirect,cSplit,cBridge);
    const upLabel=upMode.closest('label');
    if(upLabel){
      const idx=rows.indexOf(upLabel);
      if(idx>=0) rows.splice(idx,0,uplinkChoices);
      upLabel.hidden=true;
    }
    const otherTuns=((S.ov&&S.ov.tunnels)||[]).filter(o=>o.role==='client'&&(o.config||{}).socks5_port&&(!x||o.name!==x.name));
    if(otherTuns.length&&inputs.uplink_proxy){
      const pxLabel=inputs.uplink_proxy.closest('label');
      quickProxyRow=h('div',{class:'quick-row'},h('span',{class:'lbl',text:t('tun_quick_proxy')}),
        otherTuns.map(o=>h('button',{class:'btn xs mono ltr',type:'button',text:`${o.name} (127.0.0.1:${o.config.socks5_port})`,onclick:()=>{
          inputs.uplink_proxy.value='127.0.0.1:'+o.config.socks5_port;
          if(inputs.uplink_proxy_user) inputs.uplink_proxy_user.value='';
          if(inputs.uplink_proxy_pass) inputs.uplink_proxy_pass.value='';
          if(clearPwChk) clearPwChk.checked=true;
          upMode.value='split';pickedMode='split';syncUp();
        }})));
      if(pxLabel) pxLabel.append(quickProxyRow);
    }
    if(cfg.has_proxy_pass&&inputs.uplink_proxy_pass){
      clearPwChk=h('input',{type:'checkbox'});
      clearPwRow=h('div',{class:'clr-row'},clearPwChk,h('span',{text:t('clear_proxy_pass'),onclick:()=>{clearPwChk.checked=!clearPwChk.checked}}));
      const pwLabel=inputs.uplink_proxy_pass.closest('label');
      if(pwLabel) pwLabel.append(clearPwRow);
    }
    const syncUp=()=>{
      const isSplit=(pickedMode!=='direct');
      upMode.value=isSplit?'split':'direct';
      cDirect.classList.toggle('on',pickedMode==='direct');
      cSplit.classList.toggle('on',pickedMode==='split');
      if(cBridge) cBridge.classList.toggle('on',pickedMode==='bridge');
      for(const f of defs){if(f&&f.cond&&inputs[f.k]){const lb=inputs[f.k].closest('label');if(lb)lb.hidden=!isSplit}}
    };
    upMode.addEventListener('change',()=>{pickedMode=(upMode.value==='split'?'split':'direct');syncUp()});syncUp();
  }
  const noAutofill=el=>{if(!el)return;el.setAttribute('data-lpignore','true');el.setAttribute('autocomplete','new-password');el.readOnly=true;const u=()=>{el.readOnly=false};el.addEventListener('focus',u,{once:true});el.addEventListener('pointerdown',u,{once:true})};
  noAutofill(inputs.uplink_proxy_user);
  noAutofill(inputs.pre_shared_key);
  if(inputs.uplink_proxy_pass){const pw=inputs.uplink_proxy_pass;pw.type='password';noAutofill(pw);if(cfg.has_proxy_pass)pw.placeholder='••••••••'}
  if(inputs.reverse_socks_pass){const pw=inputs.reverse_socks_pass;pw.type='password';noAutofill(pw);if(cfg.has_reverse_pass)pw.placeholder='••••••••'}
  const globalErr=h('div',{class:'err'});
  const save=h('button',{class:'btn pri',text:t('save')});
  const PW_KEYS=new Set(['uplink_proxy_pass','reverse_socks_pass']);
  save.addEventListener('click',async()=>{
    const data={};for(const f of defs){if(f.sec||(f.create&&mode==='edit'))continue;const raw=inputs[f.k].value;data[f.k]=PW_KEYS.has(f.k)?raw:raw.trim()}
    if(upMode){
      data.uplink_mode=(pickedMode==='direct')?'direct':'split';
      data.unbind_bridge=(pickedMode!=='bridge');
    }
    if(clearPwChk&&clearPwChk.checked){data.clear_proxy_pass=true;data.uplink_proxy_pass=''}
    for(const k in errs) errs[k].textContent='';globalErr.textContent='';save.disabled=true;
    try{
      const r=mode==='edit'?await api('PUT','/api/tunnels/'+x.name,data):await api('POST','/api/tunnels',data);
      closeModal();toast(t(mode==='edit'?'saved':'created')+(r.warnings&&r.warnings.length?' - '+r.warnings.join('; '):''));
      if(mode==='create'&&r.link) keyModal({name:r.name,role},r);
      S.ov=await api('GET','/api/overview');showView();
    }catch(e){
      if(e.handled)return;
      const er=(e.data&&e.data.errors)||{};
      let firstEl=null;
      for(const k in er){
        if(errs[k]){
          errs[k].textContent=er[k];
          const det=errs[k].closest('details');if(det) det.open=true;
          if(!firstEl) firstEl=errs[k];
        }
      }
      const errSummary=Object.entries(er).map(([k,v])=>k+': '+v).join(' · ');
      globalErr.textContent=errSummary?(e.message+' — '+errSummary):e.message;
      toast(globalErr.textContent,1);
      if(firstEl&&firstEl.scrollIntoView) firstEl.scrollIntoView({behavior:'smooth',block:'center'});
    }finally{save.disabled=false}
  });
  openModal([h('h3',{text:mode==='edit'?`${t('edit')}: ${x.name}`:t('create')}),h('div',{class:'two'},rows),globalErr,h('div',{class:'row'},save,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
}
/* Pre-shared-key reveal view */
function keyView(r){
  return [h('div',{class:'lbl',text:t('f_key')}),h('div',{class:'copy mono',text:r.key}),h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>copy(r.key),text:t('copy')}),h('span',{class:'lbl',text:`${t('fp')}: ${r.fp}`})),
    h('div',{class:'lbl',text:'Link'}),h('div',{class:'copy mono',text:r.link}),h('div',{class:'row'},h('button',{class:'btn sm',onclick:()=>copy(r.link),text:t('copy')})),
    h('div',{class:'hint',text:t('link_hint')}),h('div',{class:'hint',text:t('note_key')})];
}
/* Setup-link reveal modal */
async function linkModal(x){
  let r; try{ r=await api('GET','/api/tunnels/'+x.name+'/link'); }catch(e){ if(!e.handled)toast(e.message,1); return; }
  openModal([h('h3',{text:t('link')+': '+x.name}),
    h('div',{class:'hint',text:t('link_hint')}),
    h('div',{class:'copy mono',text:r.link}),
    h('div',{class:'hint',text:t('fp')+': '+(r.fp||'?')}),
    h('div',{class:'row'},
      h('button',{class:'btn pri',text:t('copy'),onclick:()=>copy(r.link)}),
      h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
/* Key reveal modal (re-auth with password) */
function keyModal(x,known){
  if(known&&known.key) return openModal([h('h3',{text:`${t('key')}: ${x.name}`}),keyView(known),h('button',{class:'btn',onclick:closeModal,text:t('close')})]);
  const pw=h('input',{type:'password'}),err=h('div',{class:'err'}),out=h('div',{});
  const go=async()=>{try{const r=await api('POST',`/api/tunnels/${x.name}/secret`,{password:pw.value});pw.value='';fill(out,keyView(r))}catch(e){if(!e.handled)err.textContent=e.message}};
  pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
  openModal([h('h3',{text:`${t('key')}: ${x.name}`}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,out,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('reveal')}),h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
  pw.focus();
}
/* Link test modal */
function testModal(x,auto){
  const client=x.role==='client';
  const host=h('input',{value:'example.com',class:'mono'}),port=h('input',{value:'80',class:'mono'}),out=h('div',{});
  const go=async()=>{
    out.replaceChildren(h('div',{class:'lbl',text:t('running')+(client?' (~20s)':' (10s)')}));
    try{
      const r=await api('POST',`/api/tunnels/${x.name}/test`,{host:host.value,port:port.value,secs:10});
      const sym=v=>v===true?'✓':v===false?'✕':'i',cls=v=>v===true?'ok':v===false?'fail':'info';
      out.replaceChildren(
        h('div',{class:'pill '+({ok:'ok',warn:'warn',fail:'bad'}[r.verdict]),text:r.summary}),
        ...r.steps.map(z=>h('div',{class:'chk'},h('div',{class:'i '+cls(z.ok),text:sym(z.ok)}),h('div',{},h('div',{text:z.title}),z.detail&&h('div',{class:'hint',text:z.detail})))));
    }catch(e){if(!e.handled)out.replaceChildren(h('div',{class:'err',text:e.message}))}
  };
  openModal([h('h3',{text:`${t('test')}: ${x.name}`}),
    client?h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('host')}),host),h('label',{class:'f'},h('span',{text:t('port')}),port)):h('div',{class:'hint',text:t('srv_test_hint')}),
    h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('run')}),h('button',{class:'btn',onclick:closeModal,text:t('close')})),out]);
  if(auto)go();
}

/* ---------- logs ---------- */
/* ════════════════════════ LOGS PAGE ════════════════════════ */
async function viewLogs(m){
  if(!S.ov){m.replaceChildren(skelLogs());S.ov=await api('GET','/api/overview').catch(()=>S.ov)}
  else api('GET','/api/overview').then(o=>{S.ov=o}).catch(()=>{});
  const names=((S.ov&&S.ov.tunnels)||[]).map(x=>x.name);
  if(!names.includes(S.logs.name)) S.logs.name=names[0]||'';
  const pane=h('pre',{class:'log mono'});
  const sel=h('select',{},names.map(n=>h('option',{value:n,text:n})));sel.value=S.logs.name;
  const lvl=h('select',{},['','INFO','WARN','ERROR','DEBUG'].map(v=>h('option',{value:v,text:v||'ALL'})));lvl.value=S.logs.level;
  const q=h('input',{value:S.logs.q,placeholder:t('search'),class:'mono'});
  const n=h('select',{},[100,300,1000].map(v=>h('option',{value:v,text:v})));n.value=S.logs.n;
  const auto=h('input',{type:'checkbox',checked:S.logs.auto});
  const load=async()=>{
    if(!S.logs.name) return;
    try{
      const r=await api('GET',`/api/tunnels/${S.logs.name}/logs?n=${S.logs.n}&level=${S.logs.level}&q=${encodeURIComponent(S.logs.q)}`);
      const atBottom=pane.scrollTop+pane.clientHeight>=pane.scrollHeight-30;
      pane.replaceChildren(...r.rows.map(x=>h('div',{class:'lv-'+x.level},h('span',{class:'t',text:fmtT(x.ts)+' '}),x.msg)));
      if(atBottom) pane.scrollTop=pane.scrollHeight;
    }catch(e){}
  };
  const upd=()=>{S.logs.name=sel.value;S.logs.level=lvl.value;S.logs.q=q.value;S.logs.n=+n.value;S.logs.auto=auto.checked;load()};
  [sel,lvl,n,auto].forEach(e=>e.addEventListener('change',upd));q.addEventListener('input',()=>{clearTimeout(q._t);q._t=setTimeout(upd,300)});
  const fl=(k,el)=>h('label',{class:'f'},h('span',{text:t(k)}),el);
  m.replaceChildren(
    h('div',{class:'card logcard'},
      h('div',{class:'logbar'},fl('tunnels',sel),fl('level',lvl),h('label',{class:'f grow'},h('span',{text:t('search')}),q),fl('lines',n),
        h('label',{class:'row logauto'},auto,h('span',{text:t('auto_refresh')}))),
      pane),
    h('h3',{class:'sect',text:t('events')}),h('div',{class:'card'},evList((S.ov&&S.ov.events)||[])));
  await load();pane.scrollTop=pane.scrollHeight;
  S.logTimer=setInterval(()=>{if(S.logs.auto&&!S.modal)load()},2000);
}

/* ---------- health ---------- */
/* ════════════════════════ HEALTH PAGE ════════════════════════ */
function viewHealth(m){
  const sev={ok:'✓',warn:'!',fail:'✕',info:'i'};
  const sum=h('div',{class:'row'}),list=h('div',{});
  const btn=h('button',{class:'btn pri',text:t('run')});
  const run=async()=>{btn.disabled=true;list.replaceChildren(h('div',{class:'lbl',text:t('running')}));
    try{const r=await api('GET','/api/health'),c={ok:0,warn:0,fail:0};r.checks.forEach(x=>{if(c[x.level]!=null)c[x.level]++});
      sum.replaceChildren(h('span',{class:'pill '+(c.fail?'bad':'ok'),text:c.fail+' ✕'}),h('span',{class:'pill warn',text:c.warn+' !'}),h('span',{class:'pill ok',text:c.ok+' ✓'}));
      list.replaceChildren(...r.checks.map(x=>h('div',{class:'chk'},h('div',{class:'i '+x.level,text:sev[x.level]||'i'}),h('div',{class:'ctext'},h('div',{text:chkText(x).title}),chkText(x).hint&&h('div',{class:'hint',text:chkText(x).hint})))))}
    catch(e){if(!e.handled)list.replaceChildren(h('div',{class:'err',text:e.message}))}
    finally{btn.disabled=false}};
  btn.addEventListener('click',run);
  m.replaceChildren(h('div',{class:'card'},h('div',{class:'row cardhead'},h('b',{text:t('health')}),sum,h('span',{class:'grow'}),btn),list));run();
}

/* ---------- diagnose (tunnel doctor) ---------- */
/* ════ DIAGNOSE PAGE — "the tunnel doctor" ════ */
function viewDiagnose(m){
  const sev={ok:'\u2713',warn:'!',fail:'\u2715',info:'i'};
  const link=h('input',{class:'mono',placeholder:'shadowsplit://\u2026',autocapitalize:'off',autocomplete:'off',spellcheck:'false'});
  const out=h('div',{class:'card'});
  const tnames=(S.ov&&S.ov.tunnels||[]).map(x=>x.name); if(!tnames.length) tnames.push('main');
  const tsel=h('select',{},tnames.map(n=>h('option',{value:n,text:n})));
  const run=async()=>{
    out.replaceChildren(h('div',{class:'lbl',text:t('running')}));
    try{
      const r=await api('POST','/api/diagnose',{name:tsel.value||'main',link:(link.value||'').trim()});
      const s=r.summary||{};
      const head=h('div',{class:'dhead'},
        h('span',{class:'pill '+(s.fail?'bad':s.warn?'warn':'ok'),text:(s.fail||0)+' \u2715'}),
        h('span',{class:'pill warn',text:(s.warn||0)+' !'}),
        h('span',{class:'pill ok',text:(s.ok||0)+' \u2713'}));
      const rows=(r.findings||[]).map(c=>h('div',{class:'chk'},
        h('div',{class:'i '+c.level,text:sev[c.level]||'i'}),
        h('div',{class:'ctext'},
          h('div',{class:'row'},h('span',{text:c.title}),c.field&&h('span',{class:'tag',text:c.field})),
          c.detail&&h('div',{class:'hint',text:c.detail}),
          c.fix&&h('div',{class:'hint fix',text:'\u2192 '+c.fix}))));
      out.replaceChildren(head,...rows);
    }catch(e){if(!e.handled)out.replaceChildren(h('div',{class:'err',text:e.message}))}
  };
  const mout=h('div',{class:'hint'}),vout=h('div',{class:'hint'});
  const mtu=async()=>{
    mout.textContent=t('running');
    const nm=tsel.value||'main';
    try{
      const r=await api('POST','/api/mtu',{name:nm});
      mout.replaceChildren(
        h('div',{},t('mtu_path')+': '+r.path_mtu+'  \u00b7  '+t('mtu_rec')+': '+r.recommended_mtu+'  \u00b7  '+t('mtu_cur')+': '+(r.current_mtu||'-')),
        h('div',{class:'row'},h('button',{class:'btn sm',text:t('mtu_apply'),onclick:async()=>{try{await api('PUT','/api/tunnels/'+nm,{mtu:r.recommended_mtu});toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}}),
          ((((S.ov&&S.ov.tunnels)||[]).find(y=>y.name===nm)||{}).role==='client')&&h('button',{class:'btn sm pri',text:t('mv_apply'),title:t('mv_hint'),onclick:()=>mtuVerify(nm,r.recommended_mtu,vout)})),
        h('div',{class:'hint',text:t('mv_hint')}),vout);
    }catch(e){if(!e.handled)mout.textContent=e.message}
  };
  m.replaceChildren(
    h('div',{class:'card'},
      h('b',{text:t('diag_title')}),
      h('div',{class:'hint',text:t('diag_hint')}),
      h('div',{class:'row'},h('span',{class:'lbl',text:t('diag_for')}),tsel),
      h('label',{class:'f'},h('span',{text:t('peer_link')}),link),
      h('div',{class:'row'},
        h('button',{class:'btn pri',onclick:run,text:t('run_diag')}),
        h('button',{class:'btn',onclick:mtu,text:t('mtu_test')}),
        h('button',{class:'btn',text:t('dg_dl'),title:t('dg_hint'),onclick:async()=>{try{const r=await api('GET','/api/diagnostics');saveFile(r.name,r.text)}catch(e){if(!e.handled)toast(e.message,1)}}})),
      mout),
    speedBox(tsel),
    h('div',{class:'lbl',text:'\u00a0'}),
    out);
  run();
}


const tf=(k,...a)=>a.reduce((z,v)=>z.replace('%s',v),t(k));
function saveFile(name,text,type){const url=URL.createObjectURL(new Blob([text],{type:type||'text/plain'})),a=h('a',{href:url,download:name});document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),4000)}
/* Password re-auth modal (reveal key, export config, apply backup...) */
function pwAsk(title,hint,btn,run){
  const pw=h('input',{type:'password'}),err=h('div',{class:'err'});
  const go=async()=>{try{await run(pw.value);pw.value=''}catch(e){if(!e.handled)err.textContent=e.message}};
  pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
  openModal([h('h3',{text:title}),hint&&h('div',{class:'hint',text:hint}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:btn}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);pw.focus();
}
/* Speed-test widget (Tunnels/Diagnose) */
function speedBox(tsel){
  const url=h('input',{class:'mono',autocomplete:'off',spellcheck:'false',autocapitalize:'off'});
  const streams=h('select',{},[1,2,4,8].map(n=>h('option',{value:String(n),text:String(n)})));streams.value='4';
  const trend=h('div',{class:'chartwrap'}),hist=h('div',{class:'sphist'}),msg=h('div',{class:'hint'});
  const run=h('button',{class:'btn pri',text:t('sp_run')}),clr=h('button',{class:'btn',text:t('sp_clear'),onclick:async()=>{try{await api('POST','/api/speedtest/clear',{name:tsel.value||'main'});await load()}catch(e){if(!e.handled)msg.textContent=e.message}}});
  const show=list=>{
    const ok=list.filter(x=>x.success);
    trend.replaceChildren(ok.length>1?miniChart(ok.map(x=>x.mbps),{fmt:v=>v.toFixed(1)+' Mbps'}):h('div',{class:'hint',text:t('sp_notrend')}));
    hist.replaceChildren(...(list.length?list.slice(-8).reverse().map(r=>h('div',{class:'sprow'},
      h('span',{class:'lbl',text:new Date(r.ts*1000).toLocaleString()}),
      h('b',{text:r.success?r.mbps.toFixed(1)+' Mbps':'—'}),
      h('span',{class:'lbl',text:r.ttfb_ms!=null?t('sp_ttfb')+' '+Math.round(r.ttfb_ms)+' ms':''}),
      h('span',{class:'pill sm '+(r.success?'ok':'bad'),title:r.error||'',text:(r.ok_streams||0)+'/'+r.streams+' '+(r.success?t('sp_ok'):t('sp_fail'))})
    )):[h('div',{class:'hint',text:t('sp_none')})]));
  };
  const load=async()=>{try{const r=await api('GET','/api/speedtest?name='+encodeURIComponent(tsel.value||'main'));url.placeholder=r.default_url;show(r.results||[])}catch(e){if(!e.handled)msg.textContent=e.message}};
  run.addEventListener('click',async()=>{
    run.disabled=true;run.textContent=t('sp_running');msg.textContent='';
    try{const r=await api('POST','/api/speedtest',{name:tsel.value||'main',url:url.value.trim(),streams:+streams.value,seconds:8});if(!r.success)msg.textContent=r.error||t('sp_fail');await load()}
    catch(e){if(!e.handled)msg.textContent=e.message}
    finally{run.disabled=false;run.textContent=t('sp_run')}
  });
  tsel.addEventListener('change',load);load();
  return h('div',{class:'card'},h('b',{text:t('sp_title')}),h('div',{class:'hint',text:t('sp_hint')}),
    h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('sp_url')}),url),h('label',{class:'f'},h('span',{text:t('sp_streams')}),streams)),
    h('div',{class:'row'},run,clr),msg,trend,h('div',{class:'lbl',text:t('sp_hist')}),hist);
}
/* MTU "apply & verify" flow */
async function mtuVerify(nm,mtu,out){
  const steps={start:'mv_before',before:'mv_before',apply:'mv_apply_s',after:'mv_after',revert:'mv_revert'};
  let jid;try{jid=(await api('POST','/api/mtu/apply',{name:nm,mtu})).job}catch(e){if(!e.handled)out.textContent=e.message;return}
  const mb=j=>j&&j.mbps!=null?j.mbps.toFixed(1):'?';
  const tick=async()=>{
    if(!out.isConnected)return;
    let j;try{j=await api('GET','/api/mtu/job?id='+jid)}catch(e){if(!e.handled)out.textContent=e.message;return}
    if(j.step==='error'){out.textContent=tf('mv_err',j.error||'?');return}
    if(j.step==='done'){out.textContent=j.decision==='kept'?tf('mv_kept',j.mtu,mb(j.before),mb(j.after)):tf('mv_reverted',j.mtu,mb(j.before),mb(j.after));return}
    out.textContent=t(steps[j.step]||'mv_before');setTimeout(tick,2000);
  };
  out.textContent=t('mv_before');tick();
}
/* ════ SETUP WIZARD modal (pair the second side from a setup link) ════ */
function wizardModal(prefill){if(typeof prefill!=='string')prefill='';
  const link=h('input',{class:'mono',placeholder:'shadowsplit://…',autocapitalize:'off',autocomplete:'off',spellcheck:'false'});if(prefill)link.value=prefill;
  const out=h('div'),err=h('div',{class:'err'}),sev={ok:'✓',warn:'!',fail:'✕'};
  const ifsel=h('select',{}),ifrow=h('label',{class:'f'},h('span',{text:t('f_iface')}),ifsel);ifrow.hidden=true;
  const go=h('button',{class:'btn pri',disabled:true,text:t('wz_create')});
  const edit=h('button',{class:'btn',disabled:true,text:t('wz_edit'),onclick:()=>{if(last){const f=Object.assign({},last.fields,{name:last.name});closeModal();formModal('create',null,f)}}});
  let last=null,timer=null;
  const body=()=>({link:link.value.trim(),interface:ifrow.hidden?'':ifsel.value});
  const check=async()=>{
    err.textContent='';go.disabled=edit.disabled=true;last=null;
    if(!link.value.trim())return;
    try{
      const r=await api('POST','/api/wizard/check',body());
      last=r;go.disabled=!r.ready;edit.disabled=!!r.pair_only;edit.hidden=!!r.pair_only;
      go.textContent=r.pair_only?t('wz_pair'):(r.sync?t('wz_create_pair'):t('wz_create'));
      if(!r.pair_only&&(!(r.ifaces||[]).includes(r.fields.interface)||!ifrow.hidden)){const first=ifrow.hidden,cur=ifsel.value;ifsel.replaceChildren(...(r.ifaces||[]).map(i=>h('option',{value:i,text:i})));if(cur)ifsel.value=cur;ifrow.hidden=false;
        if(first&&ifsel.value)return check()}           // re-check with the interface now shown
      out.replaceChildren(h('div',{class:'row'},h('span',{class:'lbl',text:t('wz_name')}),h('b',{class:'mono',text:r.name})),
        ...r.checks.map(c=>h('div',{class:'chk'},h('div',{class:'i '+c.level,text:sev[c.level]||'i'}),h('div',{class:'ctext'},h('div',{text:chkText(c).title}),chkText(c).hint&&h('div',{class:'hint fix',text:'→ '+chkText(c).hint})))));
    }catch(e){if(!e.handled){err.textContent=e.message;out.replaceChildren()}}
  };
  link.addEventListener('input',()=>{last=null;go.disabled=edit.disabled=true;clearTimeout(timer);timer=setTimeout(check,350)});
  ifsel.addEventListener('change',check);
  go.addEventListener('click',async()=>{
    if(!last)return;go.disabled=true;go.textContent=t('working');
    try{
      const r=await api('POST','/api/wizard/apply',body());closeModal();
      if(r.pair_error)toast(t('wz_pair_fail')+': '+r.pair_error,1);
      else toast(r.created?(r.paired?t('wz_done_both'):t('created')):t('wz_done_pair'));
      S.ov=await api('GET','/api/overview');S.tun=r.name;showView();
      if(r.created&&S.meta.role==='client')testModal({name:r.name,role:'client'},true);
    }catch(e){if(!e.handled){err.textContent=e.message;go.disabled=false;go.textContent=t('wz_create')}}
  });
  openModal([h('h3',{text:t('wz_title')}),h('div',{class:'hint',text:t('wz_hint')}),
    h('label',{class:'f'},h('span',{text:t('paste_link')}),link),ifrow,out,err,
    h('div',{class:'row'},go,edit,h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  link.focus();if(prefill)check();
}
/* Config export/import (Settings > General) */
function exportImportCard(){
  const file=h('input',{type:'file',accept:'application/json,.json'});file.hidden=true;
  const exp=h('button',{class:'btn',text:t('ex_export'),onclick:()=>pwAsk(t('ex_title'),t('bk_hint'),t('ex_export'),async pw=>{
    const r=await api('POST','/api/config/export',{password:pw});
    saveFile('shadow-config-'+new Date().toISOString().slice(0,10)+'.json',JSON.stringify(r.bundle,null,2),'application/json');closeModal();toast(t('saved'))})});
  const imp=h('button',{class:'btn',text:t('ex_import'),onclick:()=>file.click()});
  file.addEventListener('change',async()=>{
    const f=file.files[0];file.value='';if(!f)return;
    let bundle;try{bundle=JSON.parse(await f.text())}catch(e){toast('JSON?',1);return}
    let r;try{r=await api('POST','/api/config/preview',{bundle})}catch(e){if(!e.handled)toast(e.message,1);return}
    const picks={};
    const rows=r.items.map(it=>{
      const can=it.status==='new'||it.status==='changed';
      const cb=h('input',{type:'checkbox'});cb.checked=can;cb.disabled=!can;picks[it.name]=cb;
      return h('div',{class:'exrow'},h('label',{class:'row'},cb,h('b',{text:it.name}),h('span',{class:'pill sm '+(it.status==='invalid'?'bad':can?'warn':'ok'),text:t('ex_'+it.status)})),
        ...(it.diff||[]).map(d=>h('div',{class:'hint mono',text:d.field+': '+(d.old==null?'—':d.old)+' → '+(d.new==null?'—':d.new)})),
        ...Object.entries(it.errors||{}).map(([k,v])=>h('div',{class:'err',text:k+': '+v})));
    });
    const go=()=>{
      const names=Object.keys(picks).filter(n=>picks[n].checked);
      if(!names.length){toast(t('ex_none'),1);return}
      pwAsk(t('ex_prev'),t('bk_hint'),t('ex_apply'),async pw=>{
        const a=await api('POST','/api/config/apply',{bundle,names,password:pw});
        closeModal();toast(tf('ex_done',a.results.filter(x=>x.ok).length,a.results.length),a.results.some(x=>!x.ok));
        S.ov=await api('GET','/api/overview');showView()});
    };
    openModal([h('h3',{text:t('ex_prev')}),...rows,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('ex_apply')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  });
  return h('div',{class:'card'},h('b',{text:t('ex_title')}),h('div',{class:'hint',text:t('ex_hint')}),h('div',{class:'row'},exp,imp,file));
}


/* ---------- tunnel label / colour / note ---------- */
/* Tunnel label / colour / note */
const TM_COLORS=['blue','green','amber','red','purple','pink','teal'];
function tmChip(x){const m=x.tmeta||{};return m.label?h('span',{class:'tag mc mc-'+(m.color||'none'),text:m.label}):null}
/* Label/colour/note edit modal */
function metaModal(x){
  const m=x.tmeta||{};let color=m.color||'';
  const label=h('input',{value:m.label||'',maxlength:'40',autocomplete:'off'});
  const note=h('textarea',{rows:'3',maxlength:'500'});note.value=m.note||'';
  const err=h('div',{class:'err'});
  const sw=h('div',{class:'swatches'});
  const draw=()=>sw.replaceChildren(...[''].concat(TM_COLORS).map(c=>h('button',{type:'button',class:'swb mc-'+(c||'none')+(color===c?' on':''),title:t(c?'tm_c_'+c:'tm_none'),'aria-label':t(c?'tm_c_'+c:'tm_none'),onclick:()=>{color=c;draw()}})));
  draw();
  const save=async()=>{try{const r=await api('POST','/api/tmeta',{name:x.name,label:label.value,color,note:note.value});
      closeModal();toast(r.peer?(r.peer.ok?t('tm_synced'):t('tm_local')):t('saved'),r.peer&&!r.peer.ok);
      S.ov=await api('GET','/api/overview');showView()}catch(e){if(!e.handled)err.textContent=e.message}};
  openModal([h('h3',{text:t('tm_title')+': '+x.name}),h('div',{class:'hint',text:t('tm_hint')}),
    h('label',{class:'f'},h('span',{text:t('tm_label')}),label),h('div',{class:'f'},h('span',{text:t('tm_color')}),sw),
    h('label',{class:'f'},h('span',{text:t('tm_note')}),note),err,
    h('div',{class:'row'},h('button',{class:'btn pri',onclick:save,text:t('save')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
  label.focus();
}
/* ---------- events: filters and CSV ---------- */
/* Events CSV export */
function evCsv(rows){
  const q=v=>'"'+String(v==null?'':v).replace(/"/g,'""')+'"';
  return '﻿'+['time,level,tunnel,message'].concat(rows.map(e=>[new Date(e.ts*1000).toISOString(),e.level,e.inst,e.msg].map(q).join(','))).join('\r\n')+'\r\n';
}
/* ---------- quick actions (Ctrl/Cmd+K) and shortcuts ---------- */
const NAV_KEYS={o:'overview',t:'tunnels',b:'bridges',h:'history',e:'events',l:'logs',a:'health',d:'diagnose',s:'settings'};
function appReady(){return !!document.querySelector('aside.side,nav.dock')}
function gotoView(v){closeModal();S.view=v;renderShell()}
/* Command-palette entries (go to page, switch theme/language, sign out...) */
function paletteItems(){
  const it=[];
  for(const [k,v] of Object.entries(NAV_KEYS))it.push({k:t('pal_go')+' '+navLabel(v),hint:'g '+k,run:()=>gotoView(v)});
  for(const x of ((S.ov&&S.ov.tunnels)||[]))it.push({k:t('pal_tunnel')+' '+x.name+((x.tmeta&&x.tmeta.label)?' · '+x.tmeta.label:''),run:()=>{S.tun=x.name;gotoView('tunnels')}});
  it.push({k:t('pal_speed'),run:()=>gotoView('diagnose')},
    {k:t('pal_wizard'),run:()=>{closeModal();S.view='tunnels';renderShell();wizardModal()}},
    {k:t('pal_diag'),run:async()=>{closeModal();try{const r=await api('GET','/api/diagnostics');saveFile(r.name,r.text)}catch(e){if(!e.handled)toast(e.message,1)}}},
    {k:t('pal_theme'),run:()=>{closeModal();toggleTheme()}},
    {k:t('pal_lang'),run:()=>{closeModal();S.lang=S.lang==='fa'?'en':'fa';localStorage.setItem('lang',S.lang);renderShell()}},
    {k:t('pal_keys'),hint:'?',run:()=>shortcutsModal()},
    {k:t('pal_logout'),run:()=>{closeModal();doLogout()}});
  return it;
}
/* Command palette UI (Ctrl/Cmd+K) */
function paletteModal(){
  const inp=h('input',{placeholder:t('pal_ph'),autocomplete:'off',spellcheck:'false','aria-label':t('pal_title')}),list=h('div',{class:'pal-list',role:'listbox'});
  let items=paletteItems(),sel=0,shown=[];
  const draw=()=>{
    const q=inp.value.trim().toLowerCase();
    shown=items.filter(i=>!q||i.k.toLowerCase().includes(q)).slice(0,12);if(sel>=shown.length)sel=0;
    list.replaceChildren(...(shown.length?shown.map((i,n)=>h('button',{type:'button',class:'pal-it'+(n===sel?' on':''),role:'option',onclick:()=>i.run(),onmousemove:()=>{if(sel!==n){sel=n;draw()}}},h('span',{text:i.k}),i.hint&&h('kbd',{text:i.hint}))):[h('div',{class:'hint',text:t('pal_none')})]));
  };
  inp.addEventListener('input',()=>{sel=0;draw()});
  inp.addEventListener('keydown',e=>{
    if(e.key==='ArrowDown'){sel=Math.min(sel+1,shown.length-1);draw();e.preventDefault()}
    else if(e.key==='ArrowUp'){sel=Math.max(sel-1,0);draw();e.preventDefault()}
    else if(e.key==='Enter'){if(shown[sel])shown[sel].run();e.preventDefault()}
  });
  openModal([h('h3',{text:t('pal_title')}),inp,list,h('div',{class:'hint',text:t('pal_hint')})]);
  document.querySelector('#ovl .modal').classList.add('pal');draw();inp.focus();
}
/* Keyboard-shortcuts help modal (? key) */
function shortcutsModal(){
  const row=(keys,txt)=>h('div',{class:'kbrow'},h('span',{text:txt}),h('span',{class:'kbk'},...keys.map(k=>h('kbd',{text:k}))));
  const mod=/Mac|iPhone|iPad/.test(navigator.platform)?'⌘':'Ctrl';
  openModal([h('h3',{text:t('kb_title')}),row([mod,'K'],t('kb_palette')),row(['?'],t('kb_help')),row(['Esc'],t('kb_close')),
    h('div',{class:'hint',text:t('kb_goto')}),...Object.entries(NAV_KEYS).map(([k,v])=>row(['g',k],t('kb_'+k))),
    h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))]);
}
let GPEND=0;
document.addEventListener('keydown',e=>{
  if(!appReady())return;
  const tag=(e.target&&e.target.tagName)||'',typing=/^(INPUT|TEXTAREA|SELECT)$/.test(tag)||(e.target&&e.target.isContentEditable);
  if((e.ctrlKey||e.metaKey)&&e.key.toLowerCase()==='k'){e.preventDefault();if(document.querySelector('#ovl .modal.pal'))closeModal();else paletteModal();return}
  if(e.key==='Escape'){if(S.modal)closeModal();return}
  if(typing||e.ctrlKey||e.metaKey||e.altKey||S.modal)return;
  if(e.key==='?'){e.preventDefault();shortcutsModal();return}
  if(GPEND&&Date.now()-GPEND<1500){GPEND=0;const v=NAV_KEYS[e.key.toLowerCase()];if(v){e.preventDefault();gotoView(v)}return}
  if(e.key==='g')GPEND=Date.now();
});
(function(){            // PWA: manifest + a no-cache service worker (installable; API calls are never cached)
  const b=location.pathname.endsWith('/')?location.pathname:location.pathname+'/';
  document.head.append(h('link',{rel:'manifest',href:b+'manifest.webmanifest'}),h('link',{rel:'apple-touch-icon',href:b+'icon.svg'}));
  if('serviceWorker' in navigator&&window.isSecureContext)navigator.serviceWorker.register(b+'sw.js',{scope:b}).catch(()=>{});
})();

/* ---------- settings ---------- */
function localBackupCard(){
  const card=h('div',{class:'card'});
  const draw=r=>{
    const sw=h('input',{type:'checkbox',checked:!!r.local});
    const keep=h('input',{type:'number',min:'1',max:'50',value:String(r.keep),inputmode:'numeric'});
    const save=async body=>{try{draw(await api('POST','/api/settings/backup',body));toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}};
    sw.addEventListener('change',()=>save({local:sw.checked}));
    const files=r.files||[];
    const pr=h('button',{class:'btn dng',text:t('bk_prune'),onclick:async()=>{if(!confirm(t('bk_prune_ask')))return;try{const x=await api('POST','/api/settings/backup/prune',{});draw(x);toast(x.ok?t('saved'):(x.output||t('ps_failed')),!x.ok)}catch(e){if(!e.handled)toast(e.message,1)}}});
    fill(card,h('b',{text:t('bk_local')}),h('div',{class:'hint',text:t('bk_local_hint')}),
      h('label',{class:'rem'},sw,h('span',{text:t('bk_local_on')})),
      r.local&&h('div',{class:'row'},h('label',{class:'f'},h('span',{text:t('bk_keep')}),keep),h('button',{class:'btn',text:t('apply'),onclick:()=>save({keep:+keep.value})})),
      h('div',{class:'kvr'},h('span',{class:'lbl',text:t('bk_files')+' · '+r.dir}),h('b',{dir:'ltr',text:files.length+' · '+fmtB(r.total||0)})),
      files.length>(r.local?r.keep:0)&&h('div',{class:'hint fix',text:t('bk_extra')}),
      files.length?h('div',{class:'row'},pr):null);
  };
  api('GET','/api/settings/backup').then(draw).catch(()=>{});
  return card;
}
function uiCard(){
  const sel=(key,label,opts,num)=>{const i=h('select',{},opts.map(o=>h('option',{value:o[0],text:o[1]})));
    i.value=String(UI[key]);if(![...i.options].some(o=>o.value===i.value))i.value=opts[0][0];
    i.addEventListener('change',()=>{UI[key]=num?+i.value:i.value;saveUI();applyUI();if(key==='theme'||key==='pal'){S.noEnter=1;S.tabSw=1;renderShell()}});   // rebuild so JS-built parts (sidebar label, charts) follow
    return h('label',{class:'f'},h('span',{text:label}),i)};
  const rng=(key,label,min,max,step,unit)=>{const i=h('input',{type:'range',min:String(min),max:String(max),step:String(step),value:String(UI[key])});
    const v=h('span',{class:'val',text:UI[key]+unit});
    const fillTo=()=>i.style.setProperty('--p',((+i.value-min)/(max-min)*100).toFixed(1)+'%');fillTo();
    i.addEventListener('input',()=>{UI[key]=+i.value;v.textContent=i.value+unit;fillTo();saveUI();applyUI()});
    return h('label',{class:'f'},h('span',{},label,v),i)};
  const chk=(key,label)=>{const i=h('input',{type:'checkbox',checked:!!UI[key]});
    i.addEventListener('change',()=>{UI[key]=i.checked;saveUI();applyUI()});
    return h('label',{class:'rem'},i,h('span',{text:label}))};
  const body=h('div',{class:'uibody'},
    h('div',{class:'hint',text:t('ui_hint')}),
    h('div',{class:'uigrid'},
      sel('theme',t('ui_theme'),[['dark',t('th_dark')],['light',t('th_light')],['auto',t('th_auto')]]),
      sel('pal',t('ui_pal'),[['default',t('pal_default')],['pink',t('pal_pink')],['ocean',t('pal_ocean')],['emerald',t('pal_emerald')],['sunset',t('pal_sunset')],['mono',t('pal_mono')]]),
      rng('blur',t('ui_blur'),0,60,2,'px'),
      rng('cblur',t('ui_cblur'),0,80,2,'px'),
      rng('glass',t('ui_glass'),40,140,5,'%'),
      rng('bg',t('ui_bg'),0,150,5,'%'),
      rng('radius',t('ui_radius'),6,28,1,'px'),
      rng('shineAmt',t('ui_shine_amt'),0,150,5,'%'),
      sel('speed',t('ui_speed'),[['1.6',t('sp_slow')],['1',t('sp_norm')],['0.6',t('sp_fast')]],true)),
    h('div',{class:'uichecks'},chk('anim',t('ui_anim')),chk('grid',t('ui_grid')),chk('compact',t('ui_compact')),chk('shine',t('ui_shine'))),
    h('div',{class:'row'},h('button',{class:'btn',text:t('ui_reset'),onclick:()=>{UI=Object.assign({},UI_DEF);saveUI();applyUI();renderShell()}})));
  const head=h('div',{class:'uihead'},h('b',{text:t('ui_title')}));
  return h('div',{class:'card'},head,body);
}
/* ════════════════════════ SETTINGS PAGE (7 sub-tabs below) ════════════════════════ */
async function viewSettings(m){
  let st=S.tabSw&&S.stCache;
  if(!st){m.replaceChildren(skelSettings());st=await api('GET','/api/settings').catch(()=>({watchdog:'off'}));S.stCache=st}
  S.tabSw=0;
  S.setTab=S.setTab||'general';
  const b=(S.meta.build||{});

  // ---- top bar: sign out / restart panel / restart core ----
  const doRestartPanel=async()=>{if(!confirm(t('restart_panel_warn')))return;try{await api('POST','/api/settings/panel/restart',{});toast(t('upd_reconnect'))}catch(e){if(!e.handled)toast(e.message,1)}};
  const doRestartCore=async()=>{if(!confirm(t('restart_core_warn')))return;try{const r=await api('POST','/api/core/restart',{});toast(r.ok?t('restart_core_ok'):t('restart_core_part'));S.ov=await api('GET','/api/overview').catch(()=>S.ov)}catch(e){if(!e.handled)toast(e.message,1)}};
  const topbar=h('div',{class:'row settop'},
    h('button',{class:'btn',onclick:doRestartPanel,text:t('restart_panel')}),
    h('button',{class:'btn',onclick:doRestartCore,text:t('restart_core')}),
    h('div',{class:'sp'}));

  // ---- sub-tabs ----
  const TABS=[['general',t('tab_general')],['appearance',t('tab_appearance')],['panel',t('tab_panel')],['peer',t('tab_peer')],['telegram',t('tab_telegram')],['security',t('tab_security')],['update',t('tab_update')]];
  const TAB_ICO={general:'settings',appearance:'brush',panel:'panel',peer:'net',telegram:'send',security:'shield',update:'download'};
  const tabbar=h('nav',{class:'stabs'},TABS.map(([k,l])=>h('button',{class:S.setTab===k?'on':'',onclick:()=>{S.setTab=k;S.noEnter=1;S.tabSw=1;showView()}},ico(TAB_ICO[k]||'settings'),h('span',{text:l}))));
  const secPick=h('select',{class:'sec-pick','aria-label':t('settings')},TABS.map(([k,l])=>h('option',{value:k,text:l})));
  secPick.value=S.setTab;
  secPick.addEventListener('change',()=>{S.setTab=secPick.value;S.noEnter=1;S.tabSw=1;showView()});

  const sections=[];

  /* Settings > General tab (periodic restart, backup, export/import) */
  if(S.setTab==='general'){
    const wd=h('select',{},['off','30m','1h','6h','12h','24h'].map(v=>h('option',{value:v,text:v})));wd.value=st.watchdog;
    const wdBtn=h('button',{class:'btn',text:t('apply'),onclick:async()=>{try{await api('POST','/api/settings/watchdog',{value:wd.value});st.watchdog=wd.value;if(S.stCache)S.stCache.watchdog=wd.value;toast(t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const bkBtn=h('button',{class:'btn',text:t('bk_dl'),onclick:()=>{
      const pw=h('input',{type:'password'}),err=h('div',{class:'err'});
      const go=async()=>{try{const r=await api('POST','/api/backup/download',{password:pw.value});pw.value='';
          const bin=atob(r.b64),u8=new Uint8Array(bin.length);for(let i=0;i<bin.length;i++)u8[i]=bin.charCodeAt(i);
          const url=URL.createObjectURL(new Blob([u8],{type:'application/gzip'})),a=h('a',{href:url,download:r.name});document.body.append(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(url),4000);closeModal();toast(t('saved'))}
        catch(e){if(!e.handled)err.textContent=e.message}};
      pw.addEventListener('keydown',e=>{if(e.key==='Enter')go()});
      openModal([h('h3',{text:t('bk_title')}),h('div',{class:'hint',text:t('bk_hint')}),h('label',{class:'f'},h('span',{text:t('pw_confirm')}),pw),err,h('div',{class:'row'},h('button',{class:'btn pri',onclick:go,text:t('bk_dl')}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);pw.focus()}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('wd')}),h('div',{class:'hint',text:t('wd_hint')}),h('div',{class:'row'},wd,wdBtn)),
      h('div',{class:'card'},h('b',{text:t('bk_title')}),h('div',{class:'hint',text:t('bk_hint')}),h('div',{class:'row'},bkBtn)),
      localBackupCard(),
      exportImportCard(),
      h('div',{class:'card'},h('div',{class:'kv'},
        h('div',{},h('span',{class:'lbl',text:t('role')}),h('span',{class:'v',text:S.meta.role})),
        h('div',{},h('span',{class:'lbl',text:t('panel_ver')}),h('span',{class:'v mono',text:(b.running_panel_version||'?')+' · '+(b.ui_build||'')})),
        h('div',{},h('span',{class:'lbl',text:t('build')}),h('span',{class:'v mono',text:(b.commit||'?').slice(0,12)})),
        h('div',{},h('span',{class:'lbl',text:'Panel'}),h('span',{class:'v',text:`${st.bind||'?'}:${st.port||'?'} ${st.tls?'TLS':'HTTP'}${st.path?'/'+st.path:''}`})))));
  }

  /* Settings > Appearance tab (uses uiCard() above) */
  if(S.setTab==='appearance'){
    sections.push(uiCard());
  }

  /* Settings > Web Panel tab (bind/port/path/TLS) */
  if(S.setTab==='panel'){
    const pbind=h('input',{value:st.bind||'127.0.0.1'});
    const pport=h('input',{value:st.port||7788,inputmode:'numeric'});
    const ppath=h('input',{value:st.path||'',placeholder:t('panel_path_ph')});
    const ptls=h('select',{},[['off','HTTP'],['on','HTTPS (TLS)']].map(a=>h('option',{value:a[0],text:a[1]})));ptls.value=st.tls?'on':'off';
    const psave=h('button',{class:'btn pri',text:t('panel_save'),onclick:async()=>{if(!confirm(t('panel_warn')))return;try{const r=await api('POST','/api/settings/panel',{bind:pbind.value.trim(),port:+pport.value,tls:ptls.value==='on',path:ppath.value.trim()});toast(r.note||t('saved'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const pdis=h('button',{class:'btn dng',text:t('panel_disable'),onclick:async()=>{if(!confirm(t('panel_dis_warn')))return;try{await api('POST','/api/settings/panel/toggle',{on:false});toast(t('panel_disabled'))}catch(e){if(!e.handled)toast(e.message,1)}}});
    const certp=h('input',{placeholder:t('cert_path_ph')});
    const keyp=h('input',{placeholder:t('key_path_ph')});
    const certerr=h('div',{class:'err'});
    const certsave=h('button',{class:'btn pri',text:t('cert_apply'),onclick:async()=>{
      certerr.textContent='';
      if(!certp.value.trim()||!keyp.value.trim()){certerr.textContent=t('cert_both_required');return}
      if(!confirm(t('panel_warn')))return;
      try{const r=await api('POST','/api/settings/panel',{cert_path:certp.value.trim(),key_path:keyp.value.trim()});toast(r.note||t('saved'));certp.value=keyp.value=''}
      catch(e){if(!e.handled) certerr.textContent=e.message}}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('panel_cfg')}),h('div',{class:'hint',text:t('panel_cfg_hint')}),
        h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('panel_bind')}),pbind),h('label',{class:'f'},h('span',{text:t('panel_port')}),pport)),
        h('label',{class:'f'},h('span',{text:t('panel_path')}),ppath,h('div',{class:'hint',text:t('panel_path_hint')})),
        h('label',{class:'f'},h('span',{text:'TLS'}),ptls),
        h('div',{class:'row'},psave,pdis)),
      h('div',{class:'card'},h('b',{text:t('cert_title')}),h('div',{class:'hint',text:t('cert_hint')}),
        h('label',{class:'f'},h('span',{text:t('cert_path')}),certp),
        h('label',{class:'f'},h('span',{text:t('key_path')}),keyp),
        certerr,
        h('div',{class:'row'},certsave)));
  }

  /* Settings > Peer Sync tab */
  if(S.setTab==='peer'){
    const box=h('div',{class:'stack'});
    const T={};                                   // live test results, by panel id
    const ago=ts=>ts?t('ps_ago').replace('%s',fmtD(Date.now()/1000-ts)):t('ps_never');
    const chip=(c,x)=>h('span',{class:'pill sm '+c,text:x});
    const fail=e=>{if(!e.handled)toast(e.message,1)};
    const genPeerTok=()=>{const a=new Uint8Array(32);crypto.getRandomValues(a);return btoa(String.fromCharCode(...a)).replace(/\+/g,'-').replace(/\//g,'_').replace(/=+$/,'')};
    const tokenModal=(tok,reused)=>openModal([
      h('h3',{text:t('peer_token')}),
      h('div',{class:'hint',text:t(reused?'peer_token_reused':'peer_token_hint')}),
      h('div',{class:'copy mono ltr',text:tok}),
      h('div',{class:'row'},
        h('button',{class:'btn pri',type:'button',text:t('copy'),onclick:()=>copy(tok)}),
        h('button',{class:'btn',type:'button',onclick:closeModal,text:t('close')}))]);
    const state=x=>x==='synced'?chip('ok',t('ps_synced')):x==='conflict'?chip('warn',t('ps_conflict')):x==='queued'?chip('warn',t('ps_queued')):x==='failed'?chip('bad',t('ps_failed')):x==='unpaired'?chip('',t('ps_unp')):null;
    async function draw(){
      let d;try{d=await api('GET','/api/peers')}catch(e){fail(e);return}
      const peerCard=g=>{
        const r=T[g.id],st=g.status||{};
        const pulled=g.status&&g.status.pull_ago!=null&&g.status.pull_ago<45;
        const reach=r?(r.busy?chip('',t('ps_busy')):r.ok?(r.pulled?chip('ok',t('ps_pulled')+' · '+r.pull_ago+' s'):chip('ok',t('ps_reach')+' · '+r.ms+' ms'+(r.route&&r.route!=='direct'?' · '+(r.route.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy')):''))):(pulled&&!r.auth_failed?chip('ok',t('ps_pulled')):chip('bad',t(r.auth_failed?'ps_token_bad':'ps_unreach')))):
          st.known?(st.ok?chip('ok',t('ps_reach')+(st.route&&st.route!=='direct'?' · '+(st.route.indexOf('tunnel')===0?t('via_tunnel'):t('via_proxy')):'')):(pulled&&!st.auth_failed?chip('ok',t('ps_pulled')):chip('bad',t(st.auth_failed?'ps_token_bad':'ps_unreach')))):chip('',t('ps_unknown'));
        const test=async(names)=>{T[g.id]={busy:1};draw();try{T[g.id]=await api('POST','/api/peers/test',names?{tunnel:names}:{id:g.id})}catch(e){T[g.id]={ok:false,error:e.message,tunnels:{}}}draw()};
        const rows=g.tunnels.map(x=>{
          const has=r&&r.ok&&r.tunnels?r.tunnels[x.name]:null;
          return h('div',{class:'row prow'},
            h('b',{class:'mono',text:x.name}),
            x.config&&(x.config.ok?chip('ok',t('ps_cfg')+' '+t('ps_synced')):x.config.queued?chip('warn',t('ps_cfg')+' '+t('ps_queued')):chip('bad',t('ps_cfg')+' '+t('ps_failed'))),
            x.agent&&state(x.agent.state)&&h('span',{},t('ps_agent')+' ',state(x.agent.state)),
            has===false&&chip('warn',t('ps_remote_missing')+(r.remote_tunnels&&r.remote_tunnels.length?' - '+t('ps_remote_has')+': '+r.remote_tunnels.join(', '):'')),has===true&&chip('ok',t('ps_remote_ok')),
            h('span',{class:'hint',text:t('ps_last')+': '+ago(x.last_sync)}),
            (x.config&&!x.config.ok&&x.config.error)&&h('div',{class:'err',text:x.config.error}),
            (x.agent&&x.agent.error&&x.agent.state!=='synced'&&x.agent.state!=='queued')&&h('div',{class:'err',text:x.agent.error}),
            h('span',{class:'grow'}),
            h('button',{class:'btn sm',text:t('ps_test'),onclick:()=>test(x.name)}),
            h('button',{class:'btn sm dng',text:t('peer_unpair'),onclick:async()=>{if(!confirm(t('ps_confirm_unpair').replace('%s',x.name)))return;try{await api('POST','/api/peers/unpair',{tunnels:[x.name]});toast(t('saved'));draw()}catch(e){fail(e)}}}));
        });
        return h('div',{class:'card'},
          h('div',{class:'row'},h('b',{class:'mono',text:g.peer_url}),reach,h('span',{class:'grow'}),
            h('button',{class:'btn sm',type:'button',text:t('ps_show_tok'),onclick:async()=>{try{const res=await api('POST','/api/peers/token',{id:g.id});if(res&&res.sync_token)tokenModal(res.sync_token,false)}catch(e){fail(e)}}}),
            h('button',{class:'btn sm',text:t('ps_test_all'),onclick:()=>test(null)}),
            h('button',{class:'btn sm dng',text:t('ps_unpair_all'),onclick:async()=>{if(!confirm(t('ps_confirm_all')))return;try{await api('POST','/api/peers/unpair',{id:g.id});toast(t('saved'));draw()}catch(e){fail(e)}}})),
          g.sync_proxy&&h('div',{class:'hint',text:t('sync_proxy')+': '+g.sync_proxy}),
          (g.status&&g.status.note)&&h('div',{class:'hint',text:g.status.note}),
          (r&&!r.ok&&r.error)&&(pulled&&!r.auth_failed?h('div',{class:'hint',text:t('ps_pulled_note')}):h('div',{class:'err',text:r.error})),
          h('div',{class:'stack tight'},rows));
      };
      fill(box,
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('ps_title')}),h('span',{class:'grow'}),h('button',{class:'btn pri',text:t('ps_link_pair'),onclick:()=>wizardModal()}),h('button',{class:'btn',text:t('ps_pair'),onclick:()=>pairDialog(d,[])})),
          h('div',{class:'hint',text:t('ps_hint')}),
          (d.unpaired||[]).length>0&&h('div',{class:'row'},h('span',{class:'hint',text:t('ps_unpaired')+':'}),...d.unpaired.map(n=>h('button',{class:'pill sm',text:n+' +',onclick:()=>pairDialog(d,[n])})))),
        d.peers.length?d.peers.map(peerCard):h('div',{class:'hint',text:t('ps_none')}));
    }
    function pairDialog(d,pre){
      const urls=[...new Set(d.peers.map(g=>g.peer_url))];
      const picks=d.tunnels.map(n=>({n,cb:h('input',{type:'checkbox',checked:pre.includes(n)})}));
      const purl=h('input',{placeholder:'https://<peer-ip>:7788',list:'peerurls'});
      const dl=h('datalist',{id:'peerurls'},urls.map(u=>h('option',{value:u})));
      const ptok=h('input',{class:'grow mono ltr',placeholder:t('peer_token_ph'),autocomplete:'off'});
      const ptokCopy=h('button',{class:'btn sm',type:'button',text:t('copy'),onclick:()=>{if(!ptok.value.trim())ptok.value=genPeerTok();copy(ptok.value.trim())}});
      const ptokGen=h('button',{class:'btn sm',type:'button',text:t('peer_gen_inline'),onclick:()=>{ptok.value=genPeerTok();ptok.focus();ptok.select()}});
      const pproxy=h('input',{placeholder:t('sync_proxy_ph')});
      const plink=h('input',{placeholder:'shadowsplit://…',autocomplete:'off'});
      const reuse=h('div',{class:'hint'}),err=h('div',{class:'err'});
      const known=()=>d.peers.find(g=>g.peer_url.replace(/\/+$/,'').toLowerCase()===purl.value.trim().replace(/\/+$/,'').toLowerCase());
      purl.oninput=()=>{const g=known();reuse.textContent=g?t('ps_reuse'):'';if(g&&!pproxy.value)pproxy.value=g.sync_proxy||''};
      plink.oninput=()=>{try{                        // decoded locally; nothing is sent
        let b=plink.value.trim().replace(/^shadowsplit:\/\//,'').replace(/-/g,'+').replace(/_/g,'/');
        const j=JSON.parse(atob(b+'='.repeat((4-b.length%4)%4)));
        if(j.name){const x=picks.find(p=>p.n===j.name);if(x)x.cb.checked=true}
        if(j.peer_real_ip&&!purl.value){purl.value='https://'+(/:/.test(j.peer_real_ip)?'['+j.peer_real_ip+']':j.peer_real_ip)+':7788';purl.oninput()}
      }catch(e){}};
      const go=async gen=>{err.textContent='';const names=picks.filter(p=>p.cb.checked).map(p=>p.n);
        if(!names.length){err.textContent=t('ps_need_tunnel');return}
        const body={tunnels:names,peer_url:purl.value.trim()};
        if(pproxy.value.trim()||!known())body.sync_proxy=pproxy.value.trim();
        if(gen)body.generate=true;else if(ptok.value.trim())body.sync_token=ptok.value.trim();
        try{
          const r=await api('POST','/api/peers/pair',body);
          closeModal();toast(t('saved'));
          let showTok=r.sync_token||'';
          let reused=!!r.token_reused;
          if(!showTok&&gen){
            try{const tr=await api('POST','/api/peers/token',{tunnels:names});if(tr&&tr.sync_token){showTok=tr.sync_token;reused=true}}catch(_){}
          }
          if(showTok)tokenModal(showTok,reused);
          draw();
        }catch(e){if(!e.handled)err.textContent=e.message}};
      openModal([h('h3',{text:t('ps_pair')}),
        h('div',{class:'f'},h('span',{text:t('ps_pick')}),h('div',{class:'row'},picks.map(p=>h('label',{class:'row'},p.cb,h('span',{class:'mono',text:p.n}))))),
        h('label',{class:'f'},h('span',{text:t('ps_link')}),plink,h('div',{class:'hint',text:t('ps_link_hint')})),
        h('label',{class:'f'},h('span',{text:t('peer_url')}),purl,dl),reuse,
        h('div',{class:'f'},h('span',{text:t('peer_token')}),h('div',{class:'row'},ptok,ptokGen,ptokCopy)),
        h('label',{class:'f'},h('span',{text:t('sync_proxy')}),pproxy,h('div',{class:'hint',text:t('sync_proxy_hint')})),
        err,
        h('div',{class:'row'},h('button',{class:'btn pri',text:t('peer_pair'),onclick:()=>go(false)}),h('button',{class:'btn',title:t('ps_gen_hint'),text:t('peer_gen'),onclick:()=>go(true)}),h('button',{class:'btn',onclick:closeModal,text:t('cancel')}))]);
    }
    sections.push(box);
    await draw();
  }

  /* Settings > Telegram tab */
  if(S.setTab==='telegram'){
    // One form, one Save: everything you change (switches, proxy, token, admins) is kept
    // locally until you press Save, so nothing is lost when the page redraws.
    const box=h('div',{class:'stack'});
    const fail=e=>{if(!e.handled)toast(e.message,1)};
    const fmt=(k,v)=>t(k).replace('%s',v);
    let d=null,F=null,newId='',newName='',newLv='view';
    const load=async()=>{try{d=await api('GET','/api/telegram')}catch(e){fail(e);return false}
      F={enabled:d.enabled,proxy_on:d.proxy_on,proxy:d.proxy||'',token:'',admins:d.admins.map(a=>Object.assign({},a)),alerts:Object.assign({},d.alerts),backup:!!(d.backup&&d.backup.on),dirty:false};newId=newName='';newLv='view';return true};
    const dirty=()=>{F.dirty=true;const n=document.getElementById('tgdirty');if(n)n.textContent=t('tg_unsaved')};
    const pendingAdmin=()=>{const v=newId.trim();if(!v)return null;if(!/^\d+$/.test(v)||+v<=0){throw new Error(t('tg_admin_id'))}
      if(F.admins.some(a=>String(a.id)===v)){throw new Error(t('tg_admin_dup'))}return{id:parseInt(v,10),level:newLv,name:newName.trim()}};
    const save=async()=>{try{const pa=pendingAdmin();if(pa){F.admins.push(pa);newId=newName=''}
        const body={enabled:F.enabled,proxy_on:F.proxy_on,proxy:F.proxy.trim(),admins:F.admins,alerts:F.alerts,backup:F.backup};if(F.token.trim())body.token=F.token.trim();
        await api('POST','/api/telegram',body);toast(t('saved'));await load();render();return true}
      catch(e){if(e.handled)return false;toast(e.message,1);render();return false}};
    function render(){
      const en=h('input',{type:'checkbox',checked:F.enabled});en.addEventListener('change',()=>{F.enabled=en.checked;dirty()});
      const tok=h('input',{type:'password',autocomplete:'off',value:F.token,placeholder:d.has_token?t('tg_token_set'):t('tg_token_ph')});
      tok.addEventListener('input',()=>{F.token=tok.value;dirty()});
      const px=h('input',{value:F.proxy,placeholder:d.proxy_suggest||'host:port',disabled:!F.proxy_on});
      px.addEventListener('input',()=>{F.proxy=px.value;dirty()});
      const pon=h('input',{type:'checkbox',checked:F.proxy_on});
      pon.addEventListener('change',()=>{F.proxy_on=pon.checked;px.disabled=!pon.checked;if(pon.checked&&!F.proxy.trim()&&d.proxy_suggest){F.proxy=px.value=d.proxy_suggest}dirty()});
      const puse=d.proxy_suggest?h('button',{class:'btn sm',type:'button',text:t('tg_proxy_use')+' '+d.proxy_suggest,onclick:()=>{F.proxy_on=true;F.proxy=d.proxy_suggest;dirty();render()}}):null;
      const stt=d.status||{};
      const route=stt.route?h('div',{class:'hint',text:t('tg_route')+': '+stt.route}):null;
      const ls=d.listening||{},age=ls.at?Math.max(0,Math.round(ls.now-ls.at)):null;
      const listen=h('div',{class:'hint'+(ls.expected&&ls.ok===false?' err':''),text:!ls.expected?t('tg_listen_off'):ls.ok===true?fmt('tg_listen_ok',age):ls.ok===false?fmt('tg_listen_bad',ls.error||'?'):t('tg_listen_wait')});
      const stat=h('div',{class:'hint'+(stt.ok===false?' err':''),text:stt.ok===true?fmt('tg_status_ok',stt.bot||'?'):stt.ok===false?fmt('tg_status_bad',stt.error||'?'):t('tg_status_none')});
      const dirtyTxt=h('div',{class:'hint warnt',id:'tgdirty',text:F.dirty?t('tg_unsaved'):''});
      const saveBtn=h('button',{class:'btn pri',text:t('tg_save'),onclick:save});
      const test=h('button',{class:'btn',text:t('tg_test'),onclick:async()=>{
        if(F.dirty&&!await save())return;test.disabled=true;
        try{const r=await api('POST','/api/telegram/test',{});if(r.ok&&!r.listening)toast(t('tg_test_off'),1);else if(r.ok)toast(fmt('tg_test_ok',r.sent));else toast(r.error||(r.errors||[]).join('; ')||t('ps_failed'),1)}catch(e){fail(e)}
        test.disabled=false;await load();render()}});
      const clr=d.has_token&&h('button',{class:'btn dng',text:t('tg_clear_token'),onclick:async()=>{if(!confirm(t('tg_confirm_clear')))return;try{await api('POST','/api/telegram',{token:''});toast(t('saved'));await load();render()}catch(e){fail(e)}}});
      const audit=h('button',{class:'btn',text:t('tg_audit'),onclick:async()=>{try{const r=await api('GET','/api/telegram/audit');
        openModal([h('h3',{text:t('tg_audit')}),r.rows.length?h('div',{class:'aglog'},r.rows.map(e=>h('div',{class:'ev'},h('time',{class:'mono',text:new Date(e.ts*1000).toLocaleString([], {hour12:false})}),h('span',{class:'tag',text:e.action}),h('span',{class:'m',text:[e.name||e.chat,e.target,e.result].filter(Boolean).join(' · ')})))):h('div',{class:'lbl',text:t('tg_audit_empty')}),
          h('div',{class:'row'},h('button',{class:'btn',onclick:closeModal,text:t('close')}))])}catch(e){fail(e)}}});
      const lvSel=(cur,on)=>{const s=h('select',{class:'sm'},d.levels.map(k=>h('option',{value:k,text:t('tg_lv_'+k)})));s.value=cur;s.addEventListener('change',()=>on(s.value));return s};
      const rows=F.admins.map((a,i)=>h('div',{class:'row prow'},h('b',{class:'mono',text:String(a.id)}),h('span',{class:'lbl',text:a.name||''}),h('span',{class:'grow'}),
        lvSel(a.level,v=>{a.level=v;dirty()}),
        h('button',{class:'btn sm dng',text:t('tg_remove'),onclick:()=>{F.admins.splice(i,1);dirty();render()}})));
      const bkOn=h('input',{type:'checkbox',checked:F.backup});bkOn.addEventListener('change',()=>{F.backup=bkOn.checked;dirty()});
      const bkNow=h('button',{class:'btn',text:t('tg_backup_now'),onclick:async()=>{if(F.dirty&&!await save())return;bkNow.disabled=true;try{const r=await api('POST','/api/telegram/backup',{});if(r.ok)toast(fmt('tg_backup_ok',r.sent));else toast(r.error||t('ps_failed'),1)}catch(e){fail(e)}bkNow.disabled=false;await load();render()}});
      const alAll=h('input',{type:'checkbox',checked:F.alerts.on});alAll.addEventListener('change',()=>{F.alerts.on=alAll.checked;dirty();render()});
      const alRows=['down','errors','agent','update','peer'].map(k=>{const c=h('input',{type:'checkbox',checked:F.alerts[k],disabled:!F.alerts.on});c.addEventListener('change',()=>{F.alerts[k]=c.checked;dirty()});
        return h('label',{class:'row prow'},c,h('span',{text:t('tg_al_'+k)}))});
      const trSel=h('select',{class:'sm',disabled:!F.alerts.on},['off','daily','weekly'].map(k=>h('option',{value:k,text:t('tg_tr_'+k)})));trSel.value=F.alerts.traffic;trSel.addEventListener('change',()=>{F.alerts.traffic=trSel.value;dirty()});
      const nid=h('input',{placeholder:t('tg_admin_id'),inputmode:'numeric',value:newId}),nname=h('input',{placeholder:t('tg_admin_name'),value:newName});
      nid.addEventListener('input',()=>{newId=nid.value;if(newId.trim())dirty()});nname.addEventListener('input',()=>{newName=nname.value});
      const nlv=lvSel(newLv,v=>{newLv=v});
      const add=h('button',{class:'btn',text:t('tg_add'),onclick:()=>{try{const pa=pendingAdmin();if(!pa)return;F.admins.push(pa);newId=newName='';dirty();render()}catch(e){toast(e.message,1)}}});
      fill(box,
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_title')}),h('span',{class:'grow'}),h('label',{class:'agsw'},en,h('span',{text:t('tg_enable')}))),
          h('div',{class:'hint',text:t('tg_hint')}),
          h('label',{class:'f'},h('span',{text:t('tg_token')}),tok,h('div',{class:'hint',text:t('tg_token_hint')})),
          h('div',{class:'f'},h('div',{class:'row'},h('span',{text:t('tg_proxy')}),h('span',{class:'grow'}),h('label',{class:'agsw'},pon,h('span',{text:t('tg_proxy_on')}))),px,
            h('div',{class:'hint',text:t('tg_proxy_hint')}),h('div',{class:'hint',text:d.proxy_suggest?t('tg_proxy_fmt').replace('%s',d.proxy_suggest):t('tg_proxy_nosuggest')}),puse&&h('div',{class:'row'},puse))),
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_notif')}),h('span',{class:'grow'}),h('label',{class:'agsw'},alAll,h('span',{text:t('tg_notif_on')}))),
          h('div',{class:'hint',text:t('tg_alerts_hint')}),
          h('div',{class:'stack tight'},alRows),
          h('label',{class:'f'},h('span',{text:t('tg_traffic')}),trSel,h('div',{class:'hint',text:t('tg_traffic_hint')}))),
        h('div',{class:'card'},h('div',{class:'row'},h('b',{text:t('tg_backup')}),h('span',{class:'grow'}),h('label',{class:'agsw'},bkOn,h('span',{text:t('tg_backup_on')}))),
          h('div',{class:'hint',text:t('tg_backup_hint')}),
          h('div',{class:'row'},bkNow,h('span',{class:'lbl',text:(d.backup&&d.backup.last)?t('tg_backup_last')+' '+fmtD(Date.now()/1000-d.backup.last)+' '+t('ago'):t('tg_backup_never')}))),
        h('div',{class:'card'},h('b',{text:t('tg_admins')}),h('div',{class:'hint',text:t('tg_lv_hint')}),
          h('div',{class:'stack tight'},rows),
          h('div',{class:'two'},h('label',{class:'f'},h('span',{text:t('tg_admin_id')}),nid),h('label',{class:'f'},h('span',{text:t('tg_admin_name')}),nname)),
          h('div',{class:'row'},nlv,add)),
        h('div',{class:'card'},dirtyTxt,h('div',{class:'row'},saveBtn,test,clr,audit),stat,listen,route,h('div',{class:'hint',text:t('tg_alerts_hint')})));
    }
    sections.push(box);
    if(await load())render();
  }

  /* Settings > Security tab (password) */
  if(S.setTab==='security'){
    const o=h('input',{type:'password',autocomplete:'current-password'}),n=h('input',{type:'password',autocomplete:'new-password'}),perr=h('div',{class:'err'});
    const pwBtn=h('button',{class:'btn pri',text:t('save'),onclick:async()=>{perr.textContent='';try{await api('POST','/api/settings/password',{old:o.value,new:n.value});o.value=n.value='';toast(t('saved'))}catch(e){if(!e.handled)perr.textContent=e.message}}});
    sections.push(
      h('div',{class:'card'},h('b',{text:t('chg_pw')}),h('label',{class:'f'},h('span',{text:t('old_pw')}),o),h('label',{class:'f'},h('span',{text:t('new_pw')}),n),perr,pwBtn));
  }

  /* Settings > Update tab */
  if(S.setTab==='update'){
    const uver=h('div',{class:'verbox'});
    const ubuild=h('div',{class:'hint',text:t('running')});
    const uprog=h('div',{class:'uprogress hide'});
    const ulog=h('pre',{class:'log ulog'});
    const ubtn=btn({variant:'primary',icon:'download',label:t('upd_now')});
    const ucheck=h('button',{class:'btn',text:t('upd_check')});
    const ucancel=btn({variant:'danger',label:t('upd_cancel')});
    ucancel.hidden=true;
    const uref=async(chk)=>{
      try{
        const r=await api('GET','/api/update/status'+(chk===false?'?check=0':''));
        const stx=r.running?t('upd_running'):r.failed?(t('upd_failed')+' (exit '+(r.exit||'?')+')'):r.error?r.error:r.available?t('upd_avail'):t('upd_latest');
        fill(uver,
          h('div',{class:'vrow'},h('span',{class:'lbl',text:t('panel_ver')}),h('b',{class:'mono',text:r.panel_version||'?'}),h('span',{class:'tag mono',text:'UI '+(r.ui_build||'')})),
          h('div',{class:'vrow'},h('span',{class:'lbl',text:t('core_commit')}),h('span',{class:'v mono',text:(r.current||'?')})),
          r.built&&h('div',{class:'vrow'},h('span',{class:'lbl',text:t('upd_built')}),h('span',{class:'v mono',text:r.built})));
        ubuild.textContent=(r.latest?t('upd_new')+' '+t('core_commit')+': '+r.latest+'  ·  ':'')+stx+(r.route?'  ·  '+t('upd_via')+' '+r.route:'');
        ulog.textContent=r.log||'';ulog.scrollTop=ulog.scrollHeight;
        ubtn.disabled=(!r.available&&!r.failed)||!!r.running;
        ucancel.hidden=!r.running;
        setBtnIcon(ubtn,'download',!!r.running);
        uprog.classList.toggle('hide',!r.running);
        if(r.running){clearInterval(S.timer);S.timer=setInterval(()=>uref(false),3000)} else if(S.timer){clearInterval(S.timer);S.timer=null}
      }catch(e){ubuild.textContent=t('upd_reconnect');clearInterval(S.timer);S.timer=setInterval(()=>uref(false),4000)}
    };
    ubtn.onclick=async()=>{if(!confirm(t('upd_warn')))return;try{await api('POST','/api/update',{});toast(t('upd_started'));uprog.classList.remove('hide');ucancel.hidden=false;setBtnIcon(ubtn,'download',true);ubtn.disabled=true;clearInterval(S.timer);S.timer=setInterval(()=>uref(false),3000);uref(false)}catch(e){if(!e.handled)toast(e.message,1)}};
    ucancel.onclick=async()=>{if(!confirm(t('upd_cancel_ask')))return;ucancel.disabled=true;try{await api('POST','/api/update/cancel',{});toast(t('upd_cancelled'));uref(false)}catch(e){if(!e.handled)toast(e.message,1)}finally{ucancel.disabled=false}};
    ucheck.onclick=()=>uref(true);
    uref(true);
    const uvia=h('input',{type:'checkbox'});
    const uprx=h('input',{class:'mono',placeholder:'user:password@host:port',autocomplete:'off',spellcheck:'false'});
    const utok=h('input',{type:'password',class:'mono',autocomplete:'new-password',spellcheck:'false',placeholder:'ghp_…'});
    const udel=h('button',{class:'btn dng sm',text:t('upd_tok_del'),onclick:async()=>{if(!confirm(t('upd_tok_del_ask')))return;try{await api('POST','/api/settings/update',{github_token:''});toast(t('saved'));utok.placeholder='ghp_…';udel.hidden=true;uref(true)}catch(e){if(!e.handled)toast(e.message,1)}}});
    udel.hidden=true;
    const usave=h('button',{class:'btn',text:t('save')});
    api('GET','/api/settings/update').then(r=>{uvia.checked=!!r.via_tunnel;uprx.value=r.proxy||'';if(r.has_pass)uprx.placeholder='••••••••';if(r.has_token){utok.placeholder='••••••••';udel.hidden=false}}).catch(()=>{});
    usave.onclick=async()=>{try{const body={via_tunnel:uvia.checked,proxy:uprx.value.trim()};if(utok.value.trim())body.github_token=utok.value.trim();await api('POST','/api/settings/update',body);if(utok.value.trim()){utok.value='';utok.placeholder='••••••••';udel.hidden=false}toast(t('saved'));uref(true)}catch(e){if(!e.handled)toast(e.message,1)}};
    sections.push(
      h('div',{class:'card'},h('b',{text:t('upd_title')}),h('div',{class:'hint',text:t('upd_hint')}),uver,ubuild,uprog,h('div',{class:'row'},ubtn,ucheck,ucancel),ulog),
      h('div',{class:'card'},h('b',{text:t('upd_route')}),h('div',{class:'hint',text:t('upd_route_hint')}),
        h('label',{class:'row'},uvia,h('span',{text:t('upd_via_tunnel')})),
        h('label',{class:'f'},h('span',{text:t('upd_proxy')}),uprx),
        h('label',{class:'f'},h('span',{text:t('upd_tok')}),utok),h('div',{class:'hint',text:t('upd_tok_hint')}),
        h('div',{class:'row'},usave,udel)));
  }

  m.replaceChildren(topbar,h('div',{class:'setwrap'},tabbar,secPick,h('div',{class:'stack setbody'+(S.setTab==='telegram'||S.setTab==='peer'?' sep':'')},...sections)));
}

/* ---------- start ---------- */
applyLang();
api('GET','/api/session').then(()=>boot()).catch(e=>{if(!e.handled)renderLogin()});
</script>
</body>
</html>
'''


class Req(object):
    pass


# ── integrated ShadowBridge engine (WireGuard / OpenVPN -> local SOCKS5) ──────
_BRIDGE_MGR_CACHE = {}
_BRIDGE_MGR_LOCK = threading.Lock()


def _shadow_used_ports():
    """All local TCP ports claimed by Shadow Split tunnels and panel so bridges never collide."""
    used = set()
    p = load_panel()
    if p.get("port"):
        try:
            used.add(int(p["port"]))
        except (TypeError, ValueError):
            pass
    for inst in instances():
        try:
            c = inst.cfg()
        except Exception:
            continue
        for k in ("socks5_port", "uplink_port", "data_port"):
            v = c.get(k)
            if v:
                try:
                    used.add(int(v))
                except (TypeError, ValueError):
                    pass
    return used


def _bridge_mgr():
    """Return the centralized BridgeManager for the current ETC/RUN/UNIT_DIR, or None if bridge pkg absent."""
    try:
        from bridge.manager import BridgeManager, BridgeError  # noqa: F401
        from bridge import paths as bp
    except Exception:
        return None
    # Keep bridge.paths env in sync when running inside sandboxed tests.
    os.environ.setdefault("SHADOW_ETC_DIR", ETC)
    os.environ.setdefault("SHADOW_RUN_DIR", RUN)
    os.environ.setdefault("SHADOW_UNIT_DIR", UNIT_DIR)
    os.environ.setdefault("SHADOW_BIN_DIR", CORE_BIN_DIR)
    os.environ.setdefault("SHADOW_SYSTEMCTL", SYSTEMCTL)
    key = (bp.etc_dir(), bp.run_dir(), bp.unit_dir(), SYSTEMCTL)
    with _BRIDGE_MGR_LOCK:
        mgr = _BRIDGE_MGR_CACHE.get(key)
        if mgr is None:
            mgr = BridgeManager(extra_used_ports_fn=_shadow_used_ports)
            _BRIDGE_MGR_CACHE[key] = mgr
        return mgr


def _require_bridge_mgr():
    mgr = _bridge_mgr()
    if mgr is None:
        raise ApiError(503, "integrated bridge module is not installed (re-run install.sh)")
    return mgr


def _bridge_call(fn, *args, **kwargs):
    from bridge.confparse import ConfigError
    from bridge.manager import BridgeError
    try:
        return fn(*args, **kwargs)
    except (ConfigError, BridgeError, ValueError) as e:
        raise ApiError(400, str(e))


def api_bridges_list(req):
    mgr = _bridge_mgr()
    return {
        "bridges": mgr.list_bridges() if mgr is not None else [],
        "lb": mgr.get_lb() if mgr is not None else None,
        "summary": mgr.summary() if mgr is not None else {},
        "available": mgr is not None,
    }


def api_bridges_lb_get(req):
    mgr = _require_bridge_mgr()
    return {"lb": mgr.get_lb()}


def api_bridges_lb_set(req):
    mgr = _require_bridge_mgr()
    d = req.json if isinstance(req.json, dict) else {}
    lb = _bridge_call(
        mgr.set_lb,
        enabled=d.get("enabled") if "enabled" in d else None,
        mode=d.get("mode") if "mode" in d else None,
        port=int(d["port"]) if d.get("port") not in (None, "", 0) else None,
        sticky=d.get("sticky") if "sticky" in d else None,
        kill_on_down=d.get("kill_on_down") if "kill_on_down" in d else None,
        attempts=int(d["attempts"]) if d.get("attempts") not in (None, "") else None,
        dial_ms=int(d["dial_ms"]) if d.get("dial_ms") not in (None, "") else None,
        total_ms=int(d["total_ms"]) if d.get("total_ms") not in (None, "") else None,
    )
    return {"ok": True, "lb": lb}


def api_bridges_lb_test(req):
    mgr = _require_bridge_mgr()
    d = req.json if isinstance(req.json, dict) else {}
    dns_target = str(d.get("dns_target", "") or "").strip() or None
    return _bridge_call(mgr.test_lb, timeout=float(d.get("timeout") or 6.0), dns_target=dns_target)


def api_bridges_test_all(req):
    mgr = _require_bridge_mgr()
    results = []
    for b in mgr.list_bridges():
        if b.get("desired") == "up":
            try:
                results.append(mgr.verify_bridge(b["name"], timeout=5.0))
            except Exception as e:
                results.append({"bridge": b["name"], "ok": False, "error": str(e)})
    return {"ok": True, "results": results, "bridges": mgr.list_bridges(), "summary": mgr.summary()}


def api_bridges_update(req, name):
    mgr = _require_bridge_mgr()
    d = req.json if isinstance(req.json, dict) else {}
    targets = None
    if "probe_targets" in d:
        raw_t = d["probe_targets"]
        if isinstance(raw_t, str):
            targets = [x.strip() for x in raw_t.replace(",", "\n").splitlines() if x.strip()]
        elif isinstance(raw_t, list):
            targets = raw_t
    b = _bridge_call(
        mgr.update_bridge,
        name,
        weight=int(d["weight"]) if d.get("weight") not in (None, "") else None,
        prio=int(d["prio"]) if d.get("prio") not in (None, "") else None,
        in_lb=bool(d["in_lb"]) if "in_lb" in d else None,
        mtu=int(d["mtu"]) if d.get("mtu") not in (None, "") else None,
        port=int(d["port"]) if d.get("port") not in (None, "", 0) else None,
        probe_targets=targets,
    )
    return {"ok": True, "bridge": b}


def api_bridges_create(req):
    mgr = _require_bridge_mgr()
    d = req.json if isinstance(req.json, dict) else {}
    name = str(d.get("name", "")).strip().lower()
    cfg_text = str(d.get("config", "") or "")
    if not cfg_text.strip():
        raise ApiError(400, "paste or upload a WireGuard (.conf) or OpenVPN (.ovpn) configuration")
    if not name:
        from bridge import confparse
        kind = _bridge_call(confparse.detect_kind, cfg_text)
        prefix = "wg" if kind == "wireguard" else "ovpn"
        name = "%s-%s" % (prefix, secrets.token_hex(2))
    port = d.get("port")
    port = int(port) if port not in (None, "", 0, "auto") else None
    mtu = d.get("mtu")
    mtu = int(mtu) if mtu not in (None, "", 0) else None
    b = _bridge_call(
        mgr.create_bridge,
        name=name,
        config_text=cfg_text,
        vpn_user=str(d.get("vpn_user", "") or ""),
        vpn_pass=str(d.get("vpn_pass", "") or ""),
        port=port,
        mtu=mtu,
        weight=int(d["weight"]) if d.get("weight") not in (None, "") else 1,
        prio=int(d["prio"]) if d.get("prio") not in (None, "") else 10,
        in_lb=bool(d.get("in_lb", True)),
        auto_start=bool(d.get("auto_start", True)),
        verify=bool(d.get("verify", True)),
        overwrite=bool(d.get("overwrite", False)),
    )
    return {"ok": True, "bridge": b}


def api_bridges_batch(req):
    """Import multiple WireGuard (.conf) and/or OpenVPN (.ovpn) configs in one step,
    optionally adding them to the Load Balancer pool and binding a client tunnel."""
    mgr = _require_bridge_mgr()
    d = req.json if isinstance(req.json, dict) else {}
    items = d.get("items")
    if not isinstance(items, list) or not items:
        raise ApiError(400, "provide at least one WireGuard or OpenVPN configuration")
    if len(items) > 32:
        raise ApiError(400, "at most 32 configurations can be imported at once")

    default_in_lb = bool(d.get("in_lb", True))
    enable_lb = bool(d.get("enable_lb", False))
    lb_mode = str(d.get("lb_mode", "") or "").strip().lower() or None
    verify = bool(d.get("verify", True))
    auto_start = bool(d.get("auto_start", True))
    bind_tunnel = str(d.get("bind_tunnel", "") or "").strip()

    from bridge import confparse
    results = []
    created = []
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            results.append({"index": idx, "ok": False, "error": "invalid item"})
            continue
        cfg_text = str(item.get("config", "") or "")
        if not cfg_text.strip():
            results.append({"index": idx, "ok": False, "error": "empty configuration"})
            continue
        raw_name = str(item.get("name", "") or "").strip().lower()
        try:
            if not raw_name:
                kind = confparse.detect_kind(cfg_text)
                raw_name = "%s-%s" % ("wg" if kind == "wireguard" else "ovpn", secrets.token_hex(2))
            port = item.get("port")
            port = int(port) if port not in (None, "", 0, "auto") else None
            mtu = item.get("mtu")
            mtu = int(mtu) if mtu not in (None, "", 0) else None
            b = mgr.create_bridge(
                name=raw_name,
                config_text=cfg_text,
                vpn_user=str(item.get("vpn_user", "") or d.get("vpn_user", "") or ""),
                vpn_pass=str(item.get("vpn_pass", "") or d.get("vpn_pass", "") or ""),
                port=port,
                mtu=mtu,
                weight=int(item.get("weight") or 1),
                prio=int(item.get("prio") or (10 * (idx + 1))),
                in_lb=bool(item.get("in_lb", default_in_lb)),
                auto_start=auto_start,
                verify=verify,
                overwrite=bool(item.get("overwrite", True)),
            )
            created.append(b)
            results.append({"index": idx, "name": b["name"], "ok": True, "bridge": b})
        except Exception as e:
            results.append({"index": idx, "name": raw_name, "ok": False, "error": str(e)})

    if not created:
        first_err = next((r.get("error") for r in results if r.get("error")), "import failed")
        raise ApiError(400, first_err, {"results": results})

    lb = None
    if enable_lb:
        lb = _bridge_call(mgr.set_lb, enabled=True, mode=lb_mode)

    bound = None
    if bind_tunnel:
        target = "__lb__" if (enable_lb or len(created) > 1) else created[0]["name"]
        try:
            r_sub = Req()
            r_sub.json = {"bridge_name": target, "verify": False}
            bound = api_tunnel_bridge_connect(r_sub, bind_tunnel)
        except Exception as e:
            bound = {"ok": False, "error": str(e)}

    return {
        "ok": True,
        "imported": len(created),
        "failed": len(results) - len(created),
        "results": results,
        "lb": lb or mgr.get_lb(),
        "bound": bound,
        "bridges": mgr.list_bridges(),
        "summary": mgr.summary(),
    }


def api_bridges_action(req, name, action):
    mgr = _require_bridge_mgr()
    if action == "start":
        return {"ok": True, "bridge": _bridge_call(mgr.start_bridge, name, verify=True)}
    if action == "stop":
        return {"ok": True, "bridge": _bridge_call(mgr.stop_bridge, name)}
    if action == "restart":
        return {"ok": True, "bridge": _bridge_call(mgr.restart_bridge, name, verify=True)}
    if action == "test":
        d = req.json if isinstance(req.json, dict) else {}
        dns_target = str(d.get("dns_target", "") or "").strip() or None
        res = _bridge_call(mgr.verify_bridge, name, timeout=float(d.get("timeout") or 6.0), dns_target=dns_target)
        return {"ok": bool(res.get("ok")), "result": res, "bridge": mgr.bridge_view(name)}
    raise ApiError(404, "unknown bridge action")


def api_bridges_delete(req, name):
    mgr = _require_bridge_mgr()
    force = bool((req.json or {}).get("force")) or (req.query.get("force", [""])[0] in ("1", "true", "yes"))
    res = _bridge_call(mgr.delete_bridge, name, force=force)
    # If forced, also revert any previously bound tunnel to direct mode so no stale proxy remains.
    for tname in res.get("unbound_tunnels", []):
        try:
            inst = next((i for i in instances() if i.name == tname), None)
            if inst and inst.role == "client" and inst.cfg().get("uplink_mode") == "split":
                apply_edit(inst, {"uplink_mode": "direct", "uplink_proxy": ""}, "bridge removed; reverted to direct")
        except Exception:
            pass
    return {"ok": True, **res}


def api_tunnel_bridge_connect(req, name):
    """Unified 'Connect via Bridge' workflow for a client tunnel.

    Either imports a new WireGuard/OpenVPN config OR uses an existing bridge,
    verifies real end-to-end forwarding through its internal local SOCKS5 port,
    registers the endpoint automatically into the tunnel's Split Uplink config
    (`uplink_mode="split"`, `uplink_proxy="127.0.0.1:<port>"`), restarts the
    tunnel cleanly, and returns real unified status (never faking connected).
    """
    inst = _inst_or_404(name)
    if inst.role != "client":
        raise ApiError(400, "Connect via Bridge is available on client (Iran-side) tunnels only")
    cur_cfg = inst.cfg()
    if cur_cfg.get("transport", "spoof") != "spoof":
        raise ApiError(400, "Connect via Bridge uses split uplink and requires transport = spoof")
    d = req.json if isinstance(req.json, dict) else {}
    bname = str(d.get("bridge_name", "") or d.get("bridge", "") or "").strip()
    bname_low = bname.lower()
    cfg_text = str(d.get("config", "") or "")
    verify = bool(d.get("verify", True))
    require_verified = bool(d.get("require_verified", False))

    # Special case: route this tunnel's split uplink through ANOTHER local client tunnel's SOCKS5 port.
    if not cfg_text.strip() and bname_low.startswith("__tunnel:"):
        src_name = bname[9:].strip()
        if not src_name:
            raise ApiError(400, "choose a source tunnel")
        if src_name == name:
            raise ApiError(400, "a tunnel cannot use itself as its own uplink")
        src = find_inst(src_name)
        if not src or src.role != "client":
            raise ApiError(404, "source client tunnel '%s' not found" % src_name)
        scfg = src.cfg()
        sp = int(scfg.get("socks5_port") or 0)
        if not sp:
            raise ApiError(400, "source tunnel '%s' has no SOCKS5 port" % src_name)
        # Guard against a 2-tunnel circular loop (A -> B -> A).
        my_sp = int(cur_cfg.get("socks5_port") or 0)
        if scfg.get("uplink_mode") == "split" and my_sp:
            spx = str(scfg.get("uplink_proxy") or "").strip()
            if spx in ("127.0.0.1:%d" % my_sp, "localhost:%d" % my_sp):
                raise ApiError(400, "circular uplink loop: tunnel '%s' already routes through '%s'" % (src_name, name))
        proxy = "127.0.0.1:%d" % sp
        edit_payload = {
            "uplink_mode": "split",
            "uplink_proxy": proxy,
            "uplink_proxy_user": "",
            "uplink_proxy_pass": "",
            "clear_proxy_pass": True,
        }
        if d.get("uplink_port"):
            edit_payload["uplink_port"] = int(d["uplink_port"])
        if d.get("uplink_conns"):
            edit_payload["uplink_conns"] = int(d["uplink_conns"])
        active, warn = apply_edit(inst, edit_payload, "connected via tunnel '%s'" % src_name)
        binding = None
        bm = _bridge_mgr()
        if bm is not None:
            try:
                binding = bm.bind_tunnel(name, "__tunnel:" + src_name)
            except Exception:
                pass
        bridge = _tunnel_bridge_view(src_name, None, load_state(), [name])
        return {
            "ok": True,
            "bridge": bridge,
            "binding": binding,
            "tunnel": {"name": name, "active": active, "uplink_mode": "split", "uplink_proxy": proxy},
            "warnings": warn,
            "peer": _maybe_push_peer(inst),
        }

    mgr = _require_bridge_mgr()
    bname = bname_low

    if cfg_text.strip():
        if not bname:
            bname = ("br-" + name)[:24]
        bridge = _bridge_call(
            mgr.create_bridge,
            name=bname,
            config_text=cfg_text,
            vpn_user=str(d.get("vpn_user", "") or ""),
            vpn_pass=str(d.get("vpn_pass", "") or ""),
            port=int(d["port"]) if d.get("port") not in (None, "", 0, "auto") else None,
            mtu=int(d["mtu"]) if d.get("mtu") not in (None, "", 0) else None,
            auto_start=True,
            verify=verify,
            overwrite=True,
        )
    else:
        if not bname:
            raise ApiError(400, "select an existing bridge or provide a WireGuard/OpenVPN config")
        if bname == "__lb__":
            lb = _bridge_call(mgr.get_lb)
            if not lb.get("enabled"):
                lb = _bridge_call(mgr.set_lb, enabled=True)
            bridge = _bridge_call(mgr.bridge_view, "__lb__")
        else:
            bridge = _bridge_call(mgr.start_bridge, bname, verify=verify)

    if require_verified and not bridge.get("verified"):
        raise ApiError(502, "bridge started but failed end-to-end connectivity verification: %s" % (bridge.get("error") or "unreachable"),
                       {"bridge": bridge})

    # Wire the bridge's local SOCKS5 endpoint automatically into Shadow Split's existing Split Uplink.
    edit_payload = {
        "uplink_mode": "split",
        "uplink_proxy": bridge["proxy"],
        "uplink_proxy_user": "",
        "uplink_proxy_pass": "",
    }
    if d.get("uplink_port"):
        edit_payload["uplink_port"] = int(d["uplink_port"])
    if d.get("uplink_conns"):
        edit_payload["uplink_conns"] = int(d["uplink_conns"])
    active, warn = apply_edit(inst, edit_payload, "connected via bridge '%s'" % bridge["name"])
    binding = _bridge_call(mgr.bind_tunnel, name, bridge["name"])
    bridge = mgr.bridge_view(bridge["name"])
    return {
        "ok": True,
        "bridge": bridge,
        "binding": binding,
        "tunnel": {"name": name, "active": active, "uplink_mode": "split", "uplink_proxy": bridge["proxy"]},
        "warnings": warn,
        "peer": _maybe_push_peer(inst),
    }


def api_tunnel_bridge_disconnect(req, name):
    """Cleanly switch a client tunnel off Connect via Bridge (back to direct) without breaking other tunnels."""
    inst = _inst_or_404(name)
    if inst.role != "client":
        raise ApiError(400, "only client tunnels have a bridge binding")
    mgr = _require_bridge_mgr()
    prev = mgr.unbind_tunnel(name)
    active, warn = apply_edit(inst, {"uplink_mode": "direct", "uplink_proxy": ""}, "disconnected from bridge")
    # Optionally stop bridge if requested and no other tunnel is bound to it.
    stop_unused = bool((req.json or {}).get("stop_bridge"))
    stopped_bridge = False
    if stop_unused and prev and not prev.startswith("__tunnel:"):
        try:
            bv = mgr.bridge_view(prev)
            if not bv.get("bound_tunnels"):
                mgr.stop_bridge(prev)
                stopped_bridge = True
        except Exception:
            pass
    return {"ok": True, "unbound_bridge": prev, "stopped_bridge": stopped_bridge, "active": active, "warnings": warn}


def bridge_probe_loop():
    """Non-blocking background health verifier for active integrated bridges."""
    while True:
        try:
            mgr = _bridge_mgr()
            if mgr is not None:
                mgr.probe_all_async()
        except Exception as e:
            sys.stderr.write("bridge probe loop: %r\n" % (e,))
        time.sleep(30)


class Handler(BaseHTTPRequestHandler):
    server_version = "ShadowPanel"
    sys_version = ""
    timeout = 30
    protocol_version = "HTTP/1.1"

    def setup(self):
        if getattr(self.server, "tls", False):
            self.request.settimeout(10)
            self.request.do_handshake()
        BaseHTTPRequestHandler.setup(self)

    def log_message(self, fmt, *args):
        pass

    def _headers(self, code, ctype, length, extra=None, nonce=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(length))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-UI-Version", ui_version())
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        if nonce:
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; script-src 'nonce-%s'; style-src 'nonce-%s'; connect-src 'self'; "
                             "img-src 'self' data:; manifest-src 'self'; worker-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" % (nonce, nonce))
        for k, v in (extra or []):
            self.send_header(k, v)
        self.end_headers()

    def _accepts_gzip(self):
        return "gzip" in (self.headers.get("Accept-Encoding") or "").lower()

    def _send_body(self, code, ctype, raw_bytes, extra=None, nonce=None):
        hdrs = list(extra or [])
        body = raw_bytes
        if len(body) >= 1024 and self._accepts_gzip():
            body = gzip.compress(body, compresslevel=5)
            hdrs.append(("Content-Encoding", "gzip"))
            hdrs.append(("Vary", "Accept-Encoding"))
        self._headers(code, ctype, len(body), hdrs, nonce=nonce)
        self.wfile.write(body)

    def _json(self, code, obj, extra=None):
        body = json.dumps(obj, separators=(",", ":")).encode()
        self._send_body(code, "application/json", body, extra)

    def _cookie(self):
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == "shadow_split_session":
                return v
        return ""

    def _dispatch(self, method):
        u = urlparse(self.path)
        path = u.path
        prefix = str(load_panel().get("path") or "").strip("/")
        if prefix:
            pfx = "/" + prefix
            if path == pfx:
                path = "/"
            elif path.startswith(pfx + "/"):
                path = path[len(pfx):]
            else:
                self._json(404, {"error": "not found"})
                return
        if method == "GET" and path in ("/", "/index.html"):
            nonce = secrets.token_urlsafe(16)
            body = INDEX_HTML.replace("__NONCE__", nonce).replace("__UIV__", ui_version()).encode()
            self._send_body(200, "text/html; charset=utf-8", body, nonce=nonce)
            return
        if method == "GET" and path in PWA_FILES:
            ctype, body = PWA_FILES[path]
            self._headers(200, ctype, len(body.encode()))
            self.wfile.write(body.encode())
            return
        if not path.startswith("/api/"):
            self._json(404, {"error": "not found"})
            return
        ip = self.client_address[0]
        req = Req()
        req.query = parse_qs(u.query)
        req.token = self._cookie()
        req.host = str(self.headers.get("Host") or "")
        req.json = {}
        if method in ("POST", "PUT", "DELETE"):
            try:
                n = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                self._json(400, {"error": "invalid Content-Length"})
                return
            max_body = 2097152 if path == "/api/bridges/batch" else (524288 if (path.startswith("/api/bridges") or path.endswith("/bridge")) else 65536)
            if n < 0 or n > max_body:
                self._json(413 if n > max_body else 400, {"error": "body too large" if n > max_body else "invalid Content-Length"})
                return
            raw = self.rfile.read(n) if n else b""
            if raw:
                try:
                    req.json = json.loads(raw.decode())
                    if not isinstance(req.json, dict):
                        raise ValueError
                except ValueError:
                    self._json(400, {"error": "invalid JSON"})
                    return
        try:
            if path == "/api/login" and method == "POST":
                return self._login(ip, req)
            # Peer-sync channel: authenticated by a shared token, not a session.
            if path == "/api/sync/pair" and method == "POST":
                self._json(200, api_sync_pair(req, self.headers.get("X-Sync-Token") or "")); return
            if path.startswith("/api/sync/"):
                req.sync_allowed = sync_tunnels_for_token(self.headers.get("X-Sync-Token") or "")
                if not req.sync_allowed:
                    self._json(401, {"error": "sync auth failed"})
                    return
                if method == "GET" and path == "/api/sync/overview":
                    self._json(200, api_sync_overview(req)); return
                if method == "POST" and path == "/api/sync/apply":
                    self._json(200, api_sync_apply(req)); return
                if method == "GET" and path == "/api/sync/outbox":
                    self._json(200, api_sync_outbox_get(req)); return
                if method == "POST" and path == "/api/sync/outbox/ack":
                    self._json(200, api_sync_outbox_ack(req)); return
                if method == "GET" and path == "/api/sync/agent":
                    self._json(200, api_sync_agent_get(req)); return
                if method == "POST" and path == "/api/sync/agent":
                    self._json(200, api_sync_agent_post(req)); return
                if method == "GET" and path == "/api/sync/meta":
                    self._json(200, api_sync_meta_get(req)); return
                if method == "POST" and path == "/api/sync/meta":
                    self._json(200, api_sync_meta_post(req)); return
                if method == "POST" and path == "/api/sync/action":
                    self._json(200, api_sync_action(req)); return
                self._json(404, {"error": "not found"}); return
            sess = get_session(req.token)
            if not sess:
                self._json(401, {"error": "login required"})
                return
            if method != "GET":
                origin = self.headers.get("Origin")
                if origin and urlparse(origin).netloc != self.headers.get("Host"):
                    self._json(403, {"error": "bad origin"})
                    return
                if not hmac.compare_digest(self.headers.get("X-CSRF-Token") or "", sess["csrf"]):
                    self._json(403, {"error": "bad CSRF token"})
                    return
            res = self._route(method, path, req, sess)
            if method != "GET":
                _invalidate_overview()
            if res is not None:
                self._json(200, res)
        except ApiError as e:
            body = {"error": e.msg}
            body.update(e.extra)
            self._json(e.status, body)
        except Exception as e:
            sys.stderr.write("panel error on %s %s: %r\n" % (method, path, e))
            self._json(500, {"error": "internal error"})

    def _login(self, ip, req):
        if locked_out(ip):
            self._json(429, {"error": "too many attempts, try again in a few minutes"})
            return
        pw = str(req.json.get("password", ""))
        if check_pw(pw, load_panel().get("pw", {})):
            FAILS.pop(ip, None)
            remember = bool(req.json.get("remember"))
            tok, csrf = new_session(ip, remember)
            cookie = "shadow_split_session=%s; HttpOnly; SameSite=Strict; Path=/; Max-Age=%d%s" % (
                tok, 30 * 86400 if remember else 86400, "; Secure" if getattr(self.server, "tls", False) else "")
            self._json(200, {"ok": True, "csrf": csrf}, [("Set-Cookie", cookie)])
        else:
            note_fail(ip)
            sys.stderr.write("panel: failed login from %s\n" % ip)
            time.sleep(0.5)
            self._json(401, {"error": "wrong password"})

    def _route(self, method, path, req, sess):
        if method == "GET":
            if path == "/api/session":
                return {"csrf": sess["csrf"]}
            if path == "/api/overview":
                return api_overview(req)
            if path == "/api/meta":
                return api_meta(req)
            if path == "/api/health":
                return api_health(req)
            if path == "/api/events":
                return api_events(req)
            if path == "/api/settings":
                return api_settings_get(req)
            if path == "/api/peer":
                return api_peer_get(req)
            if path == "/api/peer/status":
                return api_peer_status(req)
            if path == "/api/peers":
                return api_peers_get(req)
            if path == "/api/history":
                return api_history(req)
            if path == "/api/diagnostics":
                return api_diagnostics(req)
            if path == "/api/speedtest":
                return api_speedtest_get(req)
            if path == "/api/mtu/job":
                return api_mtu_job(req)
            if path == "/api/telegram":
                return api_telegram_get(req)
            if path == "/api/telegram/audit":
                return api_telegram_audit(req)
            if path == "/api/update/status":
                return api_update_status(req)
            if path == "/api/settings/backup":
                return api_backup_settings_get(req)
            if path == "/api/settings/update":
                return api_update_settings_get(req)
            if path == "/api/agent":
                return api_agent_get(req)
            if path == "/api/settings/panel/prefix":
                return {"path": str(load_panel().get("path") or "")}
            if path == "/api/bridges":
                return api_bridges_list(req)
            if path == "/api/bridges/lb":
                return api_bridges_lb_get(req)
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/logs$", path)
            if m:
                return api_logs(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/link$", path)
            if m:
                return api_tunnel_link(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/ping$", path)
            if m:
                return api_tunnel_ping(req, m.group(1))
        elif method == "POST":
            if path == "/api/logout":
                with SESS_LOCK:
                    SESSIONS.pop(_skey(req.token), None)
                    _save_sessions()
                sec = "; Secure" if getattr(self.server, "tls", False) else ""
                self._json(200, {"ok": True}, [("Set-Cookie", "shadow_split_session=; HttpOnly; SameSite=Strict; Max-Age=0; Path=/" + sec)])
                return None
            if path == "/api/bridges":
                return api_bridges_create(req)
            if path == "/api/bridges/batch":
                return api_bridges_batch(req)
            if path == "/api/bridges/lb/test":
                return api_bridges_lb_test(req)
            if path == "/api/bridges/test-all":
                return api_bridges_test_all(req)
            m = re.match(r"^/api/bridges/([a-z0-9_-]+)/(start|stop|restart|test)$", path)
            if m:
                return api_bridges_action(req, m.group(1), m.group(2))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/bridge$", path)
            if m:
                return api_tunnel_bridge_connect(req, m.group(1))
            if path == "/api/keygen":
                return api_keygen(req)
            if path == "/api/tunnels":
                return api_create(req)
            if path == "/api/link/parse":
                return api_link_parse(req)
            if path == "/api/diagnose":
                return api_diagnose(req)
            if path == "/api/mtu":
                return api_mtu(req)
            if path == "/api/settings/watchdog":
                return api_watchdog(req)
            if path == "/api/settings/password":
                return api_password(req)
            if path == "/api/settings/panel":
                return api_panel_cfg(req)
            if path == "/api/settings/panel/toggle":
                return api_panel_toggle(req)
            if path == "/api/peer":
                return api_peer_set(req)
            if path == "/api/telegram":
                return api_telegram_set(req)
            if path == "/api/telegram/test":
                return api_telegram_test(req)
            if path == "/api/telegram/backup":
                return api_telegram_backup(req)
            if path == "/api/backup/download":
                return api_backup_download(req)
            if path == "/api/speedtest":
                return api_speedtest_run(req)
            if path == "/api/tmeta":
                return api_tmeta_set(req)
            if path == "/api/speedtest/clear":
                return api_speedtest_clear(req)
            if path == "/api/mtu/apply":
                return api_mtu_apply(req)
            if path == "/api/config/export":
                return api_config_export(req)
            if path == "/api/config/preview":
                return api_config_preview(req)
            if path == "/api/config/apply":
                return api_config_apply(req)
            if path == "/api/wizard/apply":
                return api_wizard_apply(req)
            if path == "/api/wizard/check":
                return api_wizard_check(req)
            if path == "/api/peers/pair":
                return api_peers_pair(req)
            if path == "/api/peers/token":
                return api_peers_token(req)
            if path == "/api/peers/unpair":
                return api_peers_unpair(req)
            if path == "/api/peers/test":
                return api_peers_test(req)
            if path == "/api/settings/panel/restart":
                return api_panel_restart_now(req)
            if path == "/api/core/restart":
                return api_core_restart(req)
            if path == "/api/events/clear":
                return api_events_clear(req)
            m = re.match(r"^/api/agent/([a-z0-9-]+)/reset$", path)
            if m:
                return agent_reset(m.group(1))
            m = re.match(r"^/api/agent/([a-z0-9-]+)$", path)
            if m:
                return api_agent_set(req, m.group(1))
            if path == "/api/update":
                return api_update_start(req)
            if path == "/api/update/cancel":
                return api_update_cancel(req)
            if path == "/api/settings/backup":
                return api_backup_settings_set(req)
            if path == "/api/settings/backup/prune":
                return api_backup_prune(req)
            if path == "/api/settings/update":
                return api_update_settings_set(req)
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/(start|stop|restart)$", path)
            if m:
                return api_action(req, m.group(1), m.group(2))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/secret$", path)
            if m:
                return api_secret(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/test$", path)
            if m:
                return api_test(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/uplink-test$", path)
            if m:
                return api_uplink_test(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/reverse-test$", path)
            if m:
                return api_reverse_test(req, m.group(1))
        elif method == "PUT":
            if path == "/api/bridges/lb":
                return api_bridges_lb_set(req)
            m = re.match(r"^/api/bridges/([a-z0-9_-]+)$", path)
            if m:
                return api_bridges_update(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)$", path)
            if m:
                return api_edit(req, m.group(1))
        elif method == "DELETE":
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)/bridge$", path)
            if m:
                return api_tunnel_bridge_disconnect(req, m.group(1))
            m = re.match(r"^/api/bridges/([a-z0-9_-]+)$", path)
            if m:
                return api_bridges_delete(req, m.group(1))
            m = re.match(r"^/api/tunnels/([a-z0-9-]+)$", path)
            if m:
                return api_delete(req, m.group(1))
        raise ApiError(404, "not found")

    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def do_PUT(self):
        self._dispatch("PUT")

    def do_DELETE(self):
        self._dispatch("DELETE")


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64

    def handle_error(self, request, client_address):
        pass


def cmd_panel():
    _load_sessions()
    try:
        migrate_peers()   # old single peer -> per-tunnel storage (once)
    except Exception as e:
        sys.stderr.write("peer migration skipped: %r\n" % (e,))
    threading.Thread(target=bridge_probe_loop, daemon=True, name="bridge-probe-loop").start()
    cfg = load_panel()
    if not cfg.get("pw"):
        sys.exit("panel: no password configured (run: shadowsplit panel passwd)")
    bind, port = cfg.get("bind", "127.0.0.1"), int(cfg.get("port", 7788))
    srv = Server((bind, port), Handler)
    srv.tls = False
    if cfg.get("tls"):
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(os.path.join(ETC, "panel.crt"), os.path.join(ETC, "panel.key"))
        srv.socket = ctx.wrap_socket(srv.socket, server_side=True, do_handshake_on_connect=False)
        srv.tls = True
    signal.signal(signal.SIGTERM, lambda *a: threading.Thread(target=srv.shutdown, daemon=True).start())
    threading.Thread(target=agent_loop, name="smart-agent", daemon=True).start()
    threading.Thread(target=sync_pull_loop, name="sync-pull", daemon=True).start()
    threading.Thread(target=telegram_poll_loop, name="telegram-poll", daemon=True).start()
    threading.Thread(target=telegram_alert_loop, name="telegram-alerts", daemon=True).start()
    sys.stderr.write("panel listening on %s://%s:%d\n" % ("https" if srv.tls else "http", bind, port))
    sys.stderr.flush()
    srv.serve_forever()


# ------------------------------------------------------------------ CLI views --
def human(n):
    n = float(n)
    for u in ("B", "KB", "MB", "GB", "TB"):
        if n < 1024 or u == "TB":
            return ("%.0f %s" if u == "B" else "%.1f %s") % (n, u)
        n /= 1024


def dur(s):
    s = int(s)
    d, s = divmod(s, 86400)
    h, s = divmod(s, 3600)
    m, s = divmod(s, 60)
    return ("%dd " % d if d else "") + ("%dh " % h if h or d else "") + "%dm %ds" % (m, s)


def cmd_monitor_view():
    C = {"r": "\033[31m", "g": "\033[32m", "y": "\033[33m", "b": "\033[36m", "d": "\033[2m", "0": "\033[0m"}
    try:
        while True:
            st = load_state()
            out = []
            if not st or time.time() - st.get("ts", 0) > 30:
                out.append(C["r"] + "monitor service is not running (systemctl start shadow-split-monitor)" + C["0"])
            else:
                s = st["system"]
                out.append("%sShadow Split monitor%s  role=%s  cpu %.0f%%  mem %s/%s  load %s  up %s" % (
                    C["b"], C["0"], st["role"], s["cpu"], human(s["mem_used"]), human(s["mem_total"]),
                    " ".join("%.2f" % x for x in s["load"]), dur(s["uptime"])))
                out.append("")
                out.append("%-14s %-10s %-10s %6s %9s %6s %12s %12s %s" % (
                    "TUNNEL", "STATE", "UPTIME", "CPU%", "RSS", "CONNS", "RX/s", "TX/s", "LOG(5m) i/w/e"))
                for n, i in st["instances"].items():
                    col = C["g"] if i["active"] == "active" else C["r"]
                    l5 = i["log5"]
                    out.append("%-14s %s%-10s%s %-10s %6.1f %9s %6d %12s %12s %d/%s%d%s/%s%d%s" % (
                        n, col, i["active"], C["0"], dur(i["uptime"]), i["cpu"], human(i["rss"]), i["conns"],
                        human(i["rx"]), human(i["tx"]), l5["info"], C["y"], l5["warn"], C["0"], C["r"], l5["error"], C["0"]))
                    if i.get("listening") is False and i["active"] == "active":
                        out.append("    %s! SOCKS5 port not listening%s" % (C["r"], C["0"]))
                out.append("")
                out.append(C["d"] + "recent events" + C["0"])
                for ev in st["events"][-12:]:
                    col = {"error": C["r"], "warn": C["y"]}.get(ev["level"], C["0"])
                    out.append("  %s %s%-5s%s [%s] %s" % (time.strftime("%H:%M:%S", time.localtime(ev["ts"])), col,
                                                         ev["level"], C["0"], ev["inst"], ev["msg"][:110]))
            sys.stdout.write("\033[H\033[2J" + "\n".join(out) + "\n\n(Ctrl-C to quit)\n")
            sys.stdout.flush()
            time.sleep(1)
    except KeyboardInterrupt:
        pass


def cmd_log_view(minlevel):
    role = get_role()
    if not role:
        sys.exit("not installed")
    minl = LEVEL_ORDER.get((minlevel or "info").upper(), 2)
    col = {"ERROR": "\033[31m", "WARN": "\033[33m", "INFO": "\033[0m", "DEBUG": "\033[2m", "TRACE": "\033[2m"}
    p = subprocess.Popen([JOURNALCTL, "-f", "-n", "50", "--no-pager", "-q", "-o", "json",
                          "-u", "shadow-split-%s.service" % role, "-u", "shadow-split-%s@*.service" % role],
                         stdout=subprocess.PIPE, text=True)
    try:
        for line in p.stdout:
            e = journal_entry(line)
            if not e:
                continue
            ts, msg, prio, unit = e
            lvl, _ = classify(msg, prio)
            if LEVEL_ORDER[lvl] < minl:
                continue
            sys.stdout.write("%s %s%-5s\033[0m [%s] %s\n" % (time.strftime("%H:%M:%S", time.localtime(ts)), col[lvl],
                                                              lvl, unit_to_name(unit) or "?", msg.strip()))
            sys.stdout.flush()
    except KeyboardInterrupt:
        pass
    finally:
        p.terminate()


# --------------------------------------------------------------------- admin --
def panel_url(cfg):
    host = cfg.get("bind", "127.0.0.1")
    if host in ("0.0.0.0", "::"):
        host = detect_ip() or "SERVER_IP"
    base = "%s://%s:%s" % ("https" if cfg.get("tls") else "http", host, cfg.get("port", 7788))
    return base + ("/" + cfg["path"] if cfg.get("path") else "")


def cmd_admin(argv):
    ap = argparse.ArgumentParser(prog="shadow-panel admin")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("init")
    a.add_argument("--bind", default="127.0.0.1")
    a.add_argument("--port", type=int, default=7788)
    a.add_argument("--tls", type=int, default=0)
    sub.add_parser("passwd")  # new password from stdin
    sub.add_parser("passwd-random")
    sub.add_parser("info")
    s = sub.add_parser("set")
    s.add_argument("key", choices=["bind", "port", "tls", "path"])
    s.add_argument("value")
    args = ap.parse_args(argv)
    cfg = load_panel()
    if args.cmd == "init":
        cfg.update({"bind": args.bind, "port": args.port, "tls": bool(args.tls)})
        save_panel(cfg)
    elif args.cmd == "passwd":
        pw = sys.stdin.readline().rstrip("\n")
        if len(pw) < 10:
            sys.exit("password must be at least 10 characters")
        cfg["pw"] = hash_pw(pw)
        save_panel(cfg)
    elif args.cmd == "passwd-random":
        pw = secrets.token_urlsafe(14)
        cfg["pw"] = hash_pw(pw)
        save_panel(cfg)
        print(pw)
    elif args.cmd == "info":
        print(panel_url(cfg))
    elif args.cmd == "set":
        if args.key == "port":
            p = as_int(args.value, 1, 65535)
            if not p:
                sys.exit("invalid port")
            cfg["port"] = p
        elif args.key == "bind":
            if not v_ip(args.value):
                sys.exit("invalid IPv4 address")
            cfg["bind"] = args.value
        elif args.key == "path":
            v = args.value.strip().strip("/")
            if v and not re.match(r"^[A-Za-z0-9_-]{1,64}$", v):
                sys.exit("path may only contain letters, digits, _ and -")
            cfg["path"] = v
        else:
            cfg["tls"] = args.value in ("1", "on", "true", "yes")
        save_panel(cfg)


# ------------------------------------------------------------- CLI helpers ----
def _pick_inst(name):
    insts = instances()
    if not insts:
        sys.exit("not installed")
    if not name:
        return insts[0]
    for i in insts:
        if i.name == name:
            return i
    sys.exit("no such tunnel: %s (have: %s)" % (name, ", ".join(i.name for i in insts)))


def cmd_test(argv):
    ap = argparse.ArgumentParser(prog="shadowsplit test")
    ap.add_argument("-t", "--tunnel", default="")
    ap.add_argument("--host", default="example.com")
    ap.add_argument("--port", type=int, default=80)
    ap.add_argument("--secs", type=int, default=10)
    a = ap.parse_args(argv)
    inst = _pick_inst(a.tunnel)
    if inst.role == "server":
        print("Server test: capturing for %ds. Run 'shadowsplit test' on the CLIENT now.\n" % a.secs)
    else:
        print("Testing tunnel '%s' via %s:%d (takes ~20 s)...\n" % (inst.name, a.host, a.port))
    r = run_test(inst, a.host, a.port, a.secs)
    sym = {True: "\033[32m PASS \033[0m", False: "\033[31m FAIL \033[0m", None: "\033[33m INFO \033[0m"}
    for st in r["steps"]:
        print("[%s] %s" % (sym[st["ok"]], st["title"]))
        if st["detail"]:
            print("         %s" % st["detail"])
    col = {"ok": "\033[32m", "warn": "\033[33m", "fail": "\033[31m"}[r["verdict"]]
    print("\n%s=> %s\033[0m" % (col, r["summary"]))
    sys.exit(0 if r["verdict"] == "ok" else 1)


def cmd_cfg(argv):
    ap = argparse.ArgumentParser(prog="shadowsplit set")
    ap.add_argument("action", choices=["set", "edit", "show"])
    ap.add_argument("-t", "--tunnel", default="")
    ap.add_argument("pairs", nargs="*")
    a = ap.parse_args(argv)
    inst = _pick_inst(a.tunnel)
    if a.action == "show":
        print(read_text(inst.path), end="")
        return
    try:
        if a.action == "set":
            data = {}
            for pr in a.pairs:
                if "=" not in pr:
                    sys.exit("expected key=value, got: %s" % pr)
                k, v = pr.split("=", 1)
                k = k.strip()
                if k not in ("transport", "real_ip", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip", "spoofed_ip_pool",
                             "allowed_peers", "data_port", "icmp_id", "tunnel_count", "mtu", "initial_cwnd", "interface",
                             "socks5_port", "pre_shared_key", "max_retries", "rto_min_ms", "reorder_tolerance_ms",
                             "loss_decrease_pct", "auto_restart", "restart_sec", "periodic_restart_h",
                             "uplink_mode", "uplink_listen", "uplink_port", "uplink_proxy", "uplink_conns", "uplink_ack_every"):
                    sys.exit("unknown field: %s" % k)
                data[k] = v.strip().strip('"')
            if not data:
                sys.exit("nothing to set")
            active, warn = apply_edit(inst, data, "edited with shadowsplitctl")
        else:
            editor = os.environ.get("VISUAL") or os.environ.get("EDITOR") or next(
                (e for e in ("nano", "vi") if subprocess.call(["which", e], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) == 0), "vi")
            fd, tmp = tempfile.mkstemp(prefix="shadow-edit-", suffix=".toml")
            os.close(fd)
            try:
                with open(tmp, "w") as f:
                    f.write(read_text(inst.path))
                while True:
                    subprocess.call(editor.split() + [tmp])
                    data = parse_toml(read_text(tmp))
                    clean, errs = validate(inst.role, data, inst.name, inst.cfg())
                    if not errs:
                        break
                    print("\nInvalid configuration:")
                    for k, v in errs.items():
                        print("  %s: %s" % (k, v))
                    if input("\n[Enter] edit again, [q] discard: ").strip().lower() == "q":
                        print("discarded")
                        return
                active, warn = apply_edit(inst, data, "edited with shadowsplitctl")
            finally:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
    except ApiError as e:
        print("error: %s" % e.msg)
        for k, v in (e.extra.get("errors") or {}).items():
            print("  %s: %s" % (k, v))
        sys.exit(1)
    for w in warn:
        print("warning: %s" % w)
    print("saved; service is %s" % active)


def cmd_link(argv):
    if argv and argv[0] == "parse":
        try:
            d = parse_link(sys.stdin.readline())
        except Exception as e:
            sys.exit("invalid link: %s" % e)
        print("role\t%s" % d["role"])
        for k in ("real_ip", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip", "data_port", "icmp_id",
                  "tunnel_count", "mtu", "initial_cwnd", "pre_shared_key"):
            if k in d:
                print("%s\t%s" % (k, d[k]))
        print("spoofed_pool\t%s" % ",".join(d.get("spoofed_ip_pool", [])))
        print("peer_pool\t%s" % ",".join(d.get("allowed_peers", [])))
        return
    name = argv[1] if len(argv) > 1 and argv[0] == "make" else (argv[0] if argv else "")
    inst = _pick_inst(name if name != "make" else "")
    print(make_link(inst.name, inst.role, inst.cfg()))


def cmd_diagnose(argv):
    ap = argparse.ArgumentParser(prog="shadowsplit diagnose")
    ap.add_argument("-t", "--tunnel", default="main")
    ap.add_argument("--link", default="")
    args = ap.parse_args(argv)

    class _Req:
        pass
    req = _Req()
    req.json = {"name": args.tunnel, "link": args.link}
    try:
        r = api_diagnose(req)
    except ApiError as e:
        sys.exit("diagnose: %s" % e)

    tty = sys.stdout.isatty()
    C = {"ok": "\033[32m", "warn": "\033[33m", "fail": "\033[31m", "info": "\033[36m", "0": "\033[0m"} if tty \
        else {k: "" for k in ("ok", "warn", "fail", "info", "0")}
    sym = {"ok": "✓", "warn": "!", "fail": "✕", "info": "i"}
    for f in r["findings"]:
        lvl = f["level"]
        line = "%s%s%s %s" % (C.get(lvl, ""), sym.get(lvl, "i"), C["0"], f["title"])
        if f.get("field"):
            line += "  [%s]" % f["field"]
        print(line)
        if f.get("detail"):
            print("    " + f["detail"])
        if f.get("fix"):
            print("    %s→ %s%s" % (C["info"], f["fix"], C["0"]))
    s = r["summary"]
    print("\n%d fail · %d warn · %d ok" % (s.get("fail", 0), s.get("warn", 0), s.get("ok", 0)))
    sys.exit(1 if s.get("fail", 0) else 0)


def cmd_mtu(argv):
    ap = argparse.ArgumentParser(prog="shadowsplit mtu")
    ap.add_argument("-t", "--tunnel", default="main")
    args = ap.parse_args(argv)

    class _R:
        pass
    req = _R()
    req.json = {"name": args.tunnel}
    try:
        r = api_mtu(req)
    except ApiError as e:
        sys.exit("mtu: %s" % e)
    print("peer %s: path MTU %d  ->  recommended tunnel mtu %d  (current %s)"
          % (r["peer"], r["path_mtu"], r["recommended_mtu"], r.get("current_mtu")))
    print("apply with:  shadowsplit -t %s set mtu=%d" % (args.tunnel, r["recommended_mtu"]))


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd = sys.argv[1]
    if cmd == "panel":
        cmd_panel()
    elif cmd == "monitor":
        cmd_monitor()
    elif cmd == "monitor-view":
        cmd_monitor_view()
    elif cmd == "log-view":
        cmd_log_view(sys.argv[2] if len(sys.argv) > 2 else "info")
    elif cmd == "admin":
        cmd_admin(sys.argv[2:])
    elif cmd == "test":
        cmd_test(sys.argv[2:])
    elif cmd == "cfg":
        cmd_cfg(sys.argv[2:])
    elif cmd == "link":
        cmd_link(sys.argv[2:])
    elif cmd == "mtu":
        cmd_mtu(sys.argv[2:])
    elif cmd == "diagnose":
        cmd_diagnose(sys.argv[2:])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
SHADOW_PANEL_PY_EOF
  chmod 0755 "$PANEL_PY.new"; chown root:root "$PANEL_PY.new"
  if ! cmp -s "$PANEL_PY.new" "$PANEL_PY" 2>/dev/null; then PANEL_CHANGED=1; fi
  mv -f "$PANEL_PY.new" "$PANEL_PY"
  python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' || die "python >= 3.8 is required"
  # Record the panel/UI release so the Update tab reflects it even when a later
  # core build fails (build-info's commit= is only rewritten on a good build).
  if [[ -f $BUILD_INFO ]]; then
    { grep -v '^panel_version=' "$BUILD_INFO" 2>/dev/null; printf 'panel_version=%s\n' "$SHADOW_RELEASE"; } >"$BUILD_INFO.tmp" && mv -f "$BUILD_INFO.tmp" "$BUILD_INFO"
    chmod 0644 "$BUILD_INFO"
  fi
}

link_prefill() { # let the operator paste the setup link produced by the other side
  [[ $NONINTERACTIVE == 1 ]] && return 0
  local link out k v
  echo >&2
  printf 'Paste the shadowsplit:// setup link from the other side (Enter = type values manually): ' >&2
  IFS= read -r link <"$TTY_IN" || return 0
  link=${link//[[:space:]]/}
  [[ -z $link ]] && return 0
  if ! out=$(printf '%s\n' "$link" | "${PY3[@]}" link parse 2>&1); then warn "$out"; return 0; fi
  if [[ $(printf '%s\n' "$out" | sed -n 's/^role\t//p') != "$ROLE" ]]; then
    warn "this link is meant for the other role; ignoring it"; return 0
  fi
  while IFS=$'\t' read -r k v; do
    case $k in
      real_ip|peer_real_ip|spoofed_ip|peer_spoofed_ip|data_port|icmp_id|tunnel_count|mtu|initial_cwnd)
        printf -v "SHADOW_${k^^}" '%s' "$v"; export "SHADOW_${k^^}" ;;
      pre_shared_key) SHADOW_PRE_SHARED_KEY=$v; export SHADOW_PRE_SHARED_KEY ;;
      spoofed_pool)   SHADOW_SPOOFED_POOL=$v; export SHADOW_SPOOFED_POOL ;;
      peer_pool)      SHADOW_PEER_POOL=$v; export SHADOW_PEER_POOL ;;
    esac
  done <<<"$out"
  ok "Loaded the link - you will only be asked for values that are local to this host."
}

ensure_panel_cert() {
  command -v openssl >/dev/null || die "openssl is required for HTTPS (install it or choose HTTP)"
  if [[ -f $ETC_DIR/panel.crt && -f $ETC_DIR/panel.key ]]; then
    # Older certs had no subjectAltName; browsers reject those for an IP even when trusted.
    openssl x509 -in "$ETC_DIR/panel.crt" -noout -text 2>/dev/null | grep -q "Subject Alternative Name" && return 0
    warn "Regenerating the panel certificate (the old one had no subjectAltName)"; PANEL_CHANGED=1
  fi
  local san="IP:127.0.0.1" ip
  for ip in $(hostname -I 2>/dev/null); do [[ $ip =~ ^[0-9.]+$ ]] && san+=",IP:$ip"; done
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=shadow-split" -addext "subjectAltName=$san" -keyout "$ETC_DIR/panel.key" -out "$ETC_DIR/panel.crt" >/dev/null 2>&1 \
  || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
    -subj "/CN=shadow-split" -keyout "$ETC_DIR/panel.key" -out "$ETC_DIR/panel.crt" >/dev/null 2>&1
  chmod 0600 "$ETC_DIR/panel.key"; chmod 0644 "$ETC_DIR/panel.crt"
}

ask_panel() {
  PANEL_ENABLE=1
  if [[ -f $PANEL_JSON ]]; then
    PANEL_KEEP=1
    if [[ $NONINTERACTIVE == 1 ]]; then [[ ${SHADOW_PANEL_RECONFIGURE:-0} == 1 ]] && PANEL_KEEP=0
    elif ! ask_yn "Web panel is already configured. Keep its settings?" y; then PANEL_KEEP=0; fi
    (( PANEL_KEEP )) && return 0
  fi
  if [[ ${SHADOW_PANEL-} == 0 ]]; then PANEL_ENABLE=0; return 0; fi
  if [[ $NONINTERACTIVE != 1 ]]; then
    echo >&2
    ask_yn "Install the web panel (monitor tunnels, create/edit tunnels, run tests)?" y || { PANEL_ENABLE=0; return 0; }
  fi
  local panel_bind panel_port
  ask panel_bind "Panel listen address (127.0.0.1 = local only, 0.0.0.0 = all interfaces)" "127.0.0.1" v_ipv4 "IPv4 address"
  ask panel_port "Panel port" "$(free_port 7788 panel)" v_port "1-65535"
  foreign_check panel "$((10#$panel_port))"
  PANEL_BIND=$panel_bind; PANEL_PORT=$((10#$panel_port)); PANEL_TLS=0
  if [[ $PANEL_BIND != 127.* ]]; then
    if [[ -n ${SHADOW_PANEL_TLS-} ]]; then [[ $SHADOW_PANEL_TLS == 1 ]] && PANEL_TLS=1
    elif ask_yn "Serve the panel over HTTPS with a self-signed certificate?" y; then PANEL_TLS=1; fi
    warn "The panel is reachable from the network: open TCP/$PANEL_PORT only to addresses you trust."
  fi
}

write_aux_units() {
  local py; py=$(command -v python3)
  cat >"$UNIT_DIR/shadow-split-monitor.service" <<UNIT
[Unit]
Description=Shadow Split monitor (metrics and log sampler)
After=shadow-split-$ROLE.service

[Service]
Type=simple
User=$SVC_USER
Group=$SVC_USER
SupplementaryGroups=systemd-journal
ExecStart=$py $PANEL_PY monitor
Restart=always
RestartSec=3
Environment=PYTHONDONTWRITEBYTECODE=1
RuntimeDirectory=shadow-split
RuntimeDirectoryMode=0755
RuntimeDirectoryPreserve=yes
ReadWritePaths=$STATE_DIR/monitor
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_INET
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
CapabilityBoundingSet=
UMask=0022

[Install]
WantedBy=multi-user.target
UNIT
  cat >"$UNIT_DIR/shadow-split-panel.service" <<UNIT
[Unit]
Description=Shadow Split web panel
Wants=network-online.target
After=network-online.target shadow-split-monitor.service

[Service]
Type=simple
ExecStart=$py $PANEL_PY panel
Restart=always
RestartSec=3
Environment=PYTHONDONTWRITEBYTECODE=1
# Runs as root because it manages systemd units and the config files; confined as far as that allows.
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=$ETC_DIR $UNIT_DIR /run/shadow-split -/etc/netns -/run/netns
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_UNIX AF_NETLINK AF_INET AF_INET6
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
UMask=0077

[Install]
WantedBy=multi-user.target
UNIT
  chmod 0644 "$UNIT_DIR/shadow-split-monitor.service" "$UNIT_DIR/shadow-split-panel.service"
}

setup_panel() {
  write_aux_units
  systemctl daemon-reload
  # monitor: always (feeds `shadowsplit monitor` and the panel)
  systemctl enable shadow-split-monitor.service >/dev/null 2>&1
  if systemctl is-active --quiet shadow-split-monitor.service; then
    (( PANEL_CHANGED )) && systemctl restart shadow-split-monitor.service
  else systemctl start shadow-split-monitor.service; fi
  ok "Monitor service running (shadowsplit monitor)"
  if (( ! PANEL_ENABLE )); then return 0; fi

  if (( ! PANEL_KEEP )); then
    "${PY3[@]}" admin init --bind "$PANEL_BIND" --port "$PANEL_PORT" --tls "$PANEL_TLS"
    if [[ -n ${SHADOW_PANEL_PASSWORD-} ]]; then
      printf '%s\n' "$SHADOW_PANEL_PASSWORD" | "${PY3[@]}" admin passwd || die "SHADOW_PANEL_PASSWORD must be at least 10 characters"
      PANEL_PW_SHOWN=$SHADOW_PANEL_PASSWORD
    else
      PANEL_PW_SHOWN=$("${PY3[@]}" admin passwd-random)
    fi
  fi
  if grep -q '"tls": true' "$PANEL_JSON"; then ensure_panel_cert; fi
  systemctl enable shadow-split-panel.service >/dev/null 2>&1
  if systemctl is-active --quiet shadow-split-panel.service; then
    if (( PANEL_CHANGED || ! PANEL_KEEP )); then systemctl restart shadow-split-panel.service; fi
  else systemctl start shadow-split-panel.service; fi
  sleep 1
  systemctl is-active --quiet shadow-split-panel.service || { journalctl -u shadow-split-panel.service -n 20 --no-pager >&2 || true; die "panel failed to start"; }
  ok "Web panel running at $("${PY3[@]}" admin info)"
}

setup_watchdog() {
  local want=${SHADOW_WATCHDOG-}
  if [[ -z $want ]]; then
    if [[ -r $ETC_DIR/watchdog ]]; then want=$(<"$ETC_DIR/watchdog")
    elif [[ $NONINTERACTIVE == 1 ]]; then want=off
    else
      echo >&2
      while :; do
        printf 'Periodic restart watchdog [off/30m/1h/6h/12h/24h] (off): ' >&2
        IFS= read -r want <"$TTY_IN" || die "input closed"; want=${want:-off}
        case $want in off|30m|1h|6h|12h|24h) break;; esac
      done
    fi
  fi
  "$SHADOWCTL" watchdog "$want" >/dev/null
  ok "Watchdog: $want"
}

verify_config() { # validate $CONF with the built binary before (re)starting the service
  local bin=$BIN_DIR/shadow-split-$ROLE out rc=0
  [[ -x $bin ]] || return 0
  out=$("$bin" --config "$CONF" --check-config 2>&1) || rc=$?
  case $rc in
    0) ok "Configuration accepted by the parser ($bin --check-config)";
       # surface any non-fatal warnings the binary printed
       printf '%s\n' "$out" | grep -i 'WARN' >&2 || true ;;
    1) printf '%s\n' "$out" >&2
       die "the generated config was rejected by the parser - fix $CONF and re-run" ;;
    *) warn "installed binary does not support --check-config; skipping pre-start validation" ;;
  esac
}

start_service() {
  local unit=shadow-split-$ROLE.service
  verify_config
  systemctl daemon-reload
  systemctl enable "$unit" >/dev/null 2>&1
  local need_restart=0
  (( ${BINARY_CHANGED:-0} || ${RECONFIGURED:-0} || ${UNIT_CHANGED:-0} )) && need_restart=1
  if systemctl is-active --quiet "$unit"; then
    if (( need_restart )); then info "Restarting $unit"; systemctl restart "$unit"; fi
  else
    info "Starting $unit"; systemctl start "$unit"
  fi
  # Extra tunnels created from the panel are separate units
  # (shadow-split-<role>@<name>); they kept running the OLD binary after an
  # update because only the main unit was restarted. Restart the running ones
  # too (try-restart never starts a tunnel the operator deliberately stopped).
  if (( need_restart )); then
    local tf tn
    for tf in "$TUNNELS_DIR"/*.toml; do
      [[ -e $tf ]] || continue
      tn=$(basename "$tf" .toml)
      if systemctl is-active --quiet "shadow-split-$ROLE@$tn.service"; then
        info "Restarting tunnel $tn"; systemctl try-restart "shadow-split-$ROLE@$tn.service" || warn "could not restart tunnel $tn"
      fi
    done
  fi
  sleep 2
  if ! systemctl is-active --quiet "$unit"; then
    journalctl -u "$unit" -n 30 --no-pager >&2 || true
    die "$unit is not running - see the log above"
  fi
  if [[ $ROLE == client ]]; then
    local p; p=$(cfg_get socks5_port)
    local i; for i in 1 2 3 4 5 6 7 8 9 10; do
      ss -H -ltn "sport = :$p" | awk '{print $4}' | grep -qx "127.0.0.1:$p" && { ok "SOCKS5 listening on 127.0.0.1:$p"; break; }
      sleep 0.5
    done
  fi
  ok "$unit is active"
}

summary() {
  echo >&2
  ok "Installation complete ($ROLE @ ${BUILD_REF:0:12})"
  echo "  shadowsplit status | tunnels | test | monitor | logs | config edit | set k=v | watchdog <v>" >&2
  if [[ $ROLE == client ]]; then
    echo "  shadowsplit socks-port <PORT>   change the local SOCKS5 port" >&2
    echo "  Test the tunnel end to end:  shadowsplit test" >&2
  else
    echo "  Make sure the firewall passes inbound UDP/$(cfg_get data_port) and ICMP echo from the client." >&2
    echo "  Then run  shadowsplit test  on the server AND on the client at the same time." >&2
  fi
  warn "pre_shared_key is validated but not yet enforced on the wire (packets are not authenticated); interface is now bound via SO_BINDTODEVICE."
}

final_report() { # printed last, to the terminal only (never to logs)
  local out=/dev/stdout key link has_tty=0
  if { : >/dev/tty; } 2>/dev/null; then out=/dev/tty; has_tty=1; elif [[ -t 1 ]]; then has_tty=1; fi
  if (( NONINTERACTIVE && ! has_tty )); then
    {
      echo
      echo "=================================================================="
      echo " Update complete (secrets omitted from non-interactive log;"
      echo " view key any time on the server with:  shadowsplit token)"
      if (( PANEL_ENABLE )) && [[ -f $PANEL_JSON ]]; then
        echo " WEB PANEL: $("${PY3[@]}" admin info)"
      fi
      echo "=================================================================="
      echo
    } >"$out"
    return 0
  fi
  key=$(<"$PSK_FILE")
  link=$("${PY3[@]}" link make main 2>/dev/null || true)
  {
    echo
    echo "=================================================================="
    echo " PRE-SHARED KEY  (show again any time:  shadowsplit token)"
    echo
    echo "   $key"
    echo
    echo "   fingerprint: $(key_fingerprint "$key")"
    if [[ -n $link ]]; then
      echo
      echo " SETUP LINK for the other side (contains the key and all matching values)."
      local other=server; [[ $ROLE == server ]] && other=client
      echo " Paste it into the $other installer, or panel > Tunnels > Import link:"
      echo
      echo "   $link"
    fi
    if (( PANEL_ENABLE )) && [[ -f $PANEL_JSON ]]; then
      echo
      echo " WEB PANEL: $("${PY3[@]}" admin info)"
      if [[ -n $PANEL_PW_SHOWN ]]; then echo "   password: $PANEL_PW_SHOWN   (shown once)"
      else echo "   password: unchanged  (reset with: shadowsplit panel passwd)"; fi
      if [[ $("${PY3[@]}" admin info) == *//127.0.0.1:* ]]; then
        echo "   local only - from your PC:  ssh -L 7788:127.0.0.1:$(sed -n 's/.*"port": *\([0-9]*\).*/\1/p' "$PANEL_JSON") root@<this-server>"
      fi
    fi
    echo "=================================================================="
    echo
  } >"$out"
}

on_build_term() {
  local ram disk
  ram=$(free -m 2>/dev/null | awk '/^Mem:/{printf "RAM %s/%sMB avail", $7, $2}' || echo "RAM ?")
  disk=$(df -h "$STATE_DIR" 2>/dev/null | awk 'NR==2{print $4" free"}' || echo "?")
  warn "Update received SIGTERM (15) during core build ($ram, disk $disk)"
  if (( ${PANEL_CHANGED:-0} )); then
    systemctl restart --no-block shadow-split-panel.service 2>/dev/null || true
  fi
  exit 143
}

main() {
  UNINSTALL_REQ=0
  UNINSTALL_ARGS=()
  parse_args "$@"
  require_root "$@"
  if (( UNINSTALL_REQ )); then
    (( NONINTERACTIVE )) && UNINSTALL_ARGS+=(-y)
    if [[ -x $SHADOWCTL ]]; then
      exec "$SHADOWCTL" uninstall "${UNINSTALL_ARGS[@]+"${UNINSTALL_ARGS[@]}"}"
    fi
    # Fallback when shadowsplitctl is missing on a broken/partial install: install it temporarily and uninstall.
    install_shadowsplitctl >/dev/null 2>&1 || true
    exec "$SHADOWCTL" uninstall "${UNINSTALL_ARGS[@]+"${UNINSTALL_ARGS[@]}"}"
  fi
  require_env
  setup_tty
  report_other_product
  choose_role
  install_deps
  ensure_user
  fetch_source
  # Update pure Python/bash/bridge components FIRST so a Rust toolchain or core
  # build crash/SIGTERM can never leave the panel and CLI stuck on an old version.
  install_bridge_components
  install_panel_files
  install_shadowsplitctl
  install_shadowsplit
  if (( NONINTERACTIVE )) && [[ -f $PANEL_JSON ]]; then
    write_aux_units
    systemctl daemon-reload 2>/dev/null || true
  fi
  trap on_build_term TERM
  build_and_install
  trap - TERM
  ask_panel
  configure
  write_service_unit
  setup_watchdog
  start_service
  setup_panel
  summary
  final_report
  if (( ${BUILD_FAILED:-0} )); then
    warn "=================================================================="
    warn "Core build FAILED. The panel, CLI and UI WERE updated (version $SHADOW_RELEASE),"
    warn "but the tunnel keeps running the previous core binary. Fix the error"
    warn "shown above and run 'shadowsplit update' again to rebuild the core."
    warn "=================================================================="
    exit 1
  fi
}

if [[ -z ${BASH_SOURCE[0]-} || ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
