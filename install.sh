#!/bin/sh
# gretong installer for macOS and Linux.
#
#   curl -fsSL https://github.com/TkgJamuKeliling/gretong/releases/latest/download/install.sh | sh
#   curl -fsSL .../install.sh | sh -s -- --tag v1.0.0
#
# Picks the archive for this machine, verifies it against SHA256SUMS, installs
# gretong to ~/.local/bin, adds that directory to PATH, keeps the store private
# to the owner, and prints the installed version.
set -eu
: "${HOME:?HOME is not set}"

REPO="TkgJamuKeliling/gretong"
PROG="gretong"
BIN_DIR="${GRETONG_BIN_DIR:-$HOME/.local/bin}"
TARGET="$BIN_DIR/$PROG"
HOME_DIR="${GRETONG_HOME:-$HOME/.gretong}"
STORE="$HOME_DIR/store"
WARP_DIR="$HOME_DIR/warp"
WARP_BIN="$WARP_DIR/wireproxy"
PROXIES_FILE="$HOME_DIR/proxies.txt"
WARP_SLOTS=4
WARP_VER="v1.1.3"
WARP_RELEASE="https://github.com/pufferffish/wireproxy/releases/download/$WARP_VER"
PROXIES_MARK="# gretong installer: exit routes (auto-provisioned)"

TAG=""
MODE="install"
TMP=""

OS=""
ARCH=""
PRETTY_OS=""
MACHINE=""
TRIPLE=""
ASSET=""
BIN_IN_ARCHIVE=""
WANT_FORMAT=""
PRETTY_FORMAT=""
ROSETTA=0
BASE=""
RELEASE=""
PATH_STATUS=""
PATH_RC=""
SERVICE_WAS_RUNNING=0
SERVICE_STATUS=""
AUTOSTART_STATUS=""
CHECKSUM=""
FORMAT=""
VERSION_LINE=""
DOWNLOAD_STATUS=""
DOWNLOAD_OK=0
READ_ONLY=0
ROUTES_STATUS=""
WP_PRIV=""
WP_PUB=""
OPENSSL_BIN=""
WARP_RATE_LIMITED=0

if [ -t 1 ]; then
  B=$(printf '\033[1m')
  RED=$(printf '\033[31m')
  YELLOW=$(printf '\033[33m')
  RESET=$(printf '\033[0m')
else
  B=""
  RED=""
  YELLOW=""
  RESET=""
fi

say() { printf '%s\n' "$*"; }
warn() { printf '%s\n' "${YELLOW}warning:${RESET} $*" >&2; }
die() { printf '%s\n' "${RED}error:${RESET} $*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

# Prints an openssl that can make X25519 keys. macOS ships LibreSSL as
# /usr/bin/openssl, which has no X25519, so prefer a real OpenSSL when present.
openssl_bin() {
  local o
  for o in openssl /opt/homebrew/opt/openssl/bin/openssl /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl; do
    if command -v "$o" >/dev/null 2>&1 && "$o" genpkey -algorithm X25519 -out /dev/null 2>/dev/null; then
      printf '%s\n' "$o"
      return 0
    fi
  done
  return 1
}

usage() {
  cat <<EOF
gretong installer

Usage:
  sh install.sh [options]

Options:
  --tag <tag>    Install a specific release (for example v1.0.0)
  --check        Report what would happen; no changes, no download
  --dry-run      Print the install plan; no changes, no download
  --provision    Rebuild local exit routes only; no binary install
  -h, --help     Show this help

Downloads from:
  https://github.com/$REPO/releases
EOF
}

row() { printf '%-9s %s\n' "$1" "$2"; }

display() (
  case "$1" in
    "$HOME"/*) printf '~%s\n' "${1#"$HOME"}" ;;
    *) printf '%s\n' "$1" ;;
  esac
)

parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --tag)
        if [ $# -lt 2 ]; then die "--tag needs a value"; fi
        TAG=$2
        shift 2
        ;;
      --tag=*)
        TAG=${1#--tag=}
        [ -n "$TAG" ] || die "--tag needs a value"
        shift
        ;;
      --check)
        MODE=check
        shift
        ;;
      --dry-run)
        MODE=dry-run
        shift
        ;;
      --provision)
        MODE=provision
        shift
        ;;
      -h|--help)
        MODE=help
        shift
        ;;
      --)
        shift
        break
        ;;
      *)
        die "unknown argument: $1 (try --help)"
        ;;
    esac
  done
  if [ $# -gt 0 ]; then
    die "unexpected argument: $1"
  fi
  if [ -n "$TAG" ]; then
    case "$TAG" in
      -*|*[!A-Za-z0-9._-]*) die "invalid tag: $TAG" ;;
    esac
    case "$TAG" in
      [0-9]*) TAG="v$TAG" ;;
    esac
  fi
}

detect_platform() {
  local os arch translated musl
  os=$(uname -s 2>/dev/null || true)
  arch=$(uname -m 2>/dev/null || true)
  case "$os" in
    Darwin) OS=darwin; PRETTY_OS="macOS" ;;
    Linux) OS=linux; PRETTY_OS="Linux" ;;
    *) die "unsupported operating system: ${os:-unknown}. On Windows, run install.cmd." ;;
  esac
  case "$arch" in
    arm64|aarch64) ARCH=arm64 ;;
    x86_64|amd64) ARCH=x64 ;;
    *) die "unsupported CPU: ${arch:-unknown}" ;;
  esac

  ROSETTA=0
  if [ "$OS" = darwin ] && [ "$ARCH" = x64 ]; then
    translated=$(sysctl -n sysctl.proc_translated 2>/dev/null || true)
    if [ "$translated" = 1 ]; then
      ARCH=arm64
      ROSETTA=1
    fi
  fi

  if [ "$OS" = linux ]; then
    case "${PREFIX:-}" in
      *com.termux*) die "Termux uses Android's libc; the Linux build needs glibc." ;;
    esac
    musl=0
    if ldd --version 2>&1 | grep -qi musl; then musl=1; fi
    if ls /lib/ld-musl-* >/dev/null 2>&1; then musl=1; fi
    if [ "$musl" = 1 ]; then
      die "this is a musl system (Alpine). The release ships glibc builds only; there is no musl asset."
    fi
  fi

  case "$OS-$ARCH" in
    darwin-arm64) TRIPLE=aarch64-apple-darwin; WANT_FORMAT=macho-arm64; PRETTY_FORMAT="Mach-O arm64" ;;
    darwin-x64) TRIPLE=x86_64-apple-darwin; WANT_FORMAT=macho-x64; PRETTY_FORMAT="Mach-O x86_64" ;;
    linux-x64) TRIPLE=x86_64-unknown-linux-gnu; WANT_FORMAT=elf-x64; PRETTY_FORMAT="ELF x86_64" ;;
    linux-arm64) TRIPLE=aarch64-unknown-linux-gnu; WANT_FORMAT=elf-arm64; PRETTY_FORMAT="ELF arm64" ;;
    *) die "unsupported platform: $OS-$ARCH" ;;
  esac
  ASSET="$PROG-$TRIPLE.tar.gz"
  BIN_IN_ARCHIVE="$PROG-$TRIPLE/$PROG"
  MACHINE="$PRETTY_OS $ARCH"
  if [ "$OS" = darwin ] && [ "$ARCH" = arm64 ]; then
    MACHINE="$MACHINE (Apple Silicon)"
  fi
  if [ "$ROSETTA" = 1 ]; then
    MACHINE="$MACHINE, Rosetta"
  fi
}

set_base() {
  # GRETONG_BASE points the installer at a local directory instead of GitHub,
  # so a build can be smoke tested before it is published.
  if [ -n "${GRETONG_BASE:-}" ]; then
    BASE="$GRETONG_BASE"
    case "$BASE" in
      *://*) ;;
      *) BASE="file://$BASE" ;;
    esac
    RELEASE="${TAG:-local}"
    return 0
  fi
  if [ -n "$TAG" ]; then
    BASE="https://github.com/$REPO/releases/download/$TAG"
    RELEASE="$TAG"
  else
    BASE="https://github.com/$REPO/releases/latest/download"
    RELEASE="latest"
  fi
}

download() {
  local url dest
  url=$1
  dest=$2
  if have curl; then
    if [ -t 2 ]; then
      curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 --progress-bar -o "$dest" "$url" && return 0
    else
      curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 20 -o "$dest" "$url" && return 0
    fi
    return 1
  fi
  if have wget; then
    wget -q -O "$dest" "$url" && return 0
    return 1
  fi
  die "curl or wget is required to download $PROG"
}

sha256() {
  local file out
  file=$1
  if have shasum; then
    out=$(shasum -a 256 "$file") || die "could not hash $file"
  elif have sha256sum; then
    out=$(sha256sum "$file") || die "could not hash $file"
  else
    die "shasum or sha256sum is required"
  fi
  printf '%s\n' "$out" | awk '{print $1}'
}

verify_checksum() {
  local file sums expected actual
  file=$1
  sums=$2
  expected=$(awk -v a="$ASSET" '$2 == a { print tolower($1); exit }' "$sums")
  if [ -z "$expected" ]; then
    die "SHA256SUMS has no entry for $ASSET"
  fi
  actual=$(sha256 "$file")
  actual=$(printf '%s' "$actual" | tr 'A-F' 'a-f')
  if [ "$actual" != "$expected" ]; then
    die "checksum mismatch for $ASSET.
  expected: $expected
  actual:   $actual
The download is incomplete or the release is broken. Try again."
  fi
  CHECKSUM="OK"
}

check_format() {
  local file magic cpu class machine got
  file=$1
  magic=$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')
  case "$magic" in
    cffaedfe)
      cpu=$(od -An -tu4 -j4 -N4 "$file" 2>/dev/null | tr -d ' ')
      case "$cpu" in
        16777228) got=macho-arm64 ;;
        16777223) got=macho-x64 ;;
        *) got=macho-other ;;
      esac
      ;;
    7f454c46)
      class=$(od -An -tu1 -j4 -N1 "$file" 2>/dev/null | tr -d ' ')
      machine=$(od -An -tu2 -j18 -N2 "$file" 2>/dev/null | tr -d ' ')
      if [ "$class" = 2 ] && [ "$machine" = 62 ]; then
        got=elf-x64
      elif [ "$class" = 2 ] && [ "$machine" = 183 ]; then
        got=elf-arm64
      else
        got=elf-other
      fi
      ;;
    *) got=other ;;
  esac
  if [ "$got" = "$WANT_FORMAT" ]; then
    FORMAT="$PRETTY_FORMAT"
    return 0
  fi
  die "the downloaded file does not match this machine.
  file:     $ASSET ($got)
  machine:  $MACHINE
  expected: $ASSET ($PRETTY_FORMAT)
This release asset is mislabeled or corrupt; please report it."
}

check_service() {
  SERVICE_WAS_RUNNING=0
  SERVICE_STATUS="not running"
  local out first
  if [ -x "$TARGET" ]; then
    out=$("$TARGET" status 2>/dev/null || true)
    first=$(printf '%s\n' "$out" | sed -n '1p' | tr -d '\r')
    case "$first" in
      "gretong: running"*) SERVICE_WAS_RUNNING=1; SERVICE_STATUS="$first" ;;
      "gretong: stopped"*) SERVICE_STATUS="not running" ;;
      "") SERVICE_STATUS="unknown (installed binary did not run)" ;;
      *) SERVICE_STATUS="$first" ;;
    esac
  fi
}

stop_service() {
  if [ "$SERVICE_WAS_RUNNING" != 1 ]; then
    return 0
  fi
  if ! "$TARGET" stop >/dev/null 2>&1; then
    die "could not stop the running service.
Run '$TARGET stop' and try again."
  fi
  SERVICE_STATUS="stopped for upgrade"
}

autostart_install() {
  if [ "${GRETONG_NO_AUTOSTART:-0}" = "1" ]; then
    AUTOSTART_STATUS="skipped"
    return 0
  fi
  local out
  if out=$("$TARGET" autostart install 2>/dev/null); then
    out=$(printf '%s\n' "$out" | sed -n '1p' | tr -d '\r')
    AUTOSTART_STATUS=${out#autostart: }
    # The login service may have started the daemon (macOS bootstrap loads it
    # right away); do not leave the summary showing a stale not-running state.
    if [ "$SERVICE_WAS_RUNNING" != 1 ]; then
      check_service
    fi
    return 0
  fi
  AUTOSTART_STATUS="could not register"
  warn "could not register the login service; run: $TARGET autostart install"
}

autostart_plan() {
  if [ "${GRETONG_NO_AUTOSTART:-0}" = "1" ]; then
    AUTOSTART_STATUS="skipped"
    return 0
  fi
  local out first
  AUTOSTART_STATUS="would start at login"
  if [ -x "$TARGET" ]; then
    out=$("$TARGET" autostart status 2>/dev/null || true)
    first=$(printf '%s\n' "$out" | sed -n '1p' | tr -d '\r')
    case "$first" in
      "autostart: installed"*) AUTOSTART_STATUS=${first#autostart: } ;;
    esac
  fi
}

start_service() {
  if [ "$SERVICE_WAS_RUNNING" != 1 ]; then
    return 0
  fi
  local out
  if out=$("$TARGET" start 2>/dev/null); then
    out=$(printf '%s\n' "$out" | sed -n '1p' | tr -d '\r')
    SERVICE_STATUS="restarted${out:+ ($out)}"
    return 0
  fi
  SERVICE_STATUS="stopped (start failed)"
  warn "could not restart the service; run: $TARGET start"
}

install_binary() {
  local file backup had_old version code
  file=$1
  backup="$BIN_DIR/.$PROG.previous"
  had_old=0
  if ! mkdir -p "$BIN_DIR" 2>/dev/null; then
    die "could not create $BIN_DIR"
  fi
  if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
    rm -f "$backup" 2>/dev/null || true
    if ! mv "$TARGET" "$backup"; then
      die "could not move the old binary out of the way: $TARGET"
    fi
    had_old=1
  elif [ -e "$backup" ]; then
    had_old=1
  fi
  if ! cp "$file" "$TARGET"; then
    if [ "$had_old" = 1 ]; then mv "$backup" "$TARGET" 2>/dev/null || true; fi
    die "could not write $TARGET"
  fi
  chmod 755 "$TARGET" 2>/dev/null || true
  if [ "$OS" = darwin ]; then
    xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true
  fi
  if version=$("$TARGET" --version 2>&1); then
    version=$(printf '%s\n' "$version" | sed -n '1p' | tr -d '\r')
    case "$version" in
      "$PROG "*)
        VERSION_LINE="$version"
        ;;
      *)
        rm -f "$TARGET"
        if [ "$had_old" = 1 ]; then
          mv "$backup" "$TARGET" 2>/dev/null || true
          chmod 755 "$TARGET" 2>/dev/null || true
          if [ "$SERVICE_WAS_RUNNING" = 1 ]; then
            "$TARGET" start >/dev/null 2>&1 || true
          fi
        fi
        die "the new binary ran but printed no version. Rolled back."
        ;;
    esac
  else
    code=$?
    rm -f "$TARGET"
    if [ "$had_old" = 1 ]; then
      mv "$backup" "$TARGET" 2>/dev/null || true
      chmod 755 "$TARGET" 2>/dev/null || true
      if [ "$SERVICE_WAS_RUNNING" = 1 ]; then
        "$TARGET" start >/dev/null 2>&1 || true
      fi
    fi
    die "the new binary did not run (exit $code).
Rolled back to the previous binary."
  fi
  rm -f "$backup" 2>/dev/null || true
}

prepare_store() {
  if ! mkdir -p "$STORE" 2>/dev/null; then
    die "could not create $STORE"
  fi
  chmod 700 "$STORE" 2>/dev/null || true
  if [ -f "$STORE/key.bin" ]; then
    chmod 600 "$STORE/key.bin" 2>/dev/null || true
  fi
}

path_contains() (
  case ":$PATH:" in
    *":$BIN_DIR:"*) return 0 ;;
    *) return 1 ;;
  esac
)

rc_target() (
  local shell_name
  shell_name=$(basename "${SHELL:-sh}")
  case "$shell_name" in
    zsh) printf '%s\n' "$HOME/.zshrc" ;;
    bash)
      if [ "$OS" = darwin ] && [ -f "$HOME/.bash_profile" ]; then
        printf '%s\n' "$HOME/.bash_profile"
      elif [ -f "$HOME/.bashrc" ]; then
        printf '%s\n' "$HOME/.bashrc"
      else
        printf '%s\n' "$HOME/.bash_profile"
      fi
      ;;
    fish) printf '%s\n' "$HOME/.config/fish/config.fish" ;;
    *) printf '%s\n' "$HOME/.profile" ;;
  esac
)

rc_needle() {
  if [ "$BIN_DIR" = "$HOME/.local/bin" ]; then
    printf '%s\n' '.local/bin'
  else
    printf '%s\n' "$BIN_DIR"
  fi
}

rc_line() {
  local shell_name
  shell_name=$1
  if [ "$BIN_DIR" = "$HOME/.local/bin" ]; then
    case "$shell_name" in
      fish) printf '%s\n' 'fish_add_path "$HOME/.local/bin"' ;;
      *) printf '%s\n' 'export PATH="$HOME/.local/bin:$PATH"' ;;
    esac
  else
    case "$shell_name" in
      fish) printf 'fish_add_path "%s"\n' "$BIN_DIR" ;;
      *) printf 'export PATH="%s:$PATH"\n' "$BIN_DIR" ;;
    esac
  fi
}

add_path() {
  PATH_RC=""
  if path_contains; then
    PATH_STATUS="already on PATH"
    return 0
  fi
  local shell_name rc line
  shell_name=$(basename "${SHELL:-sh}")
  if [ "$shell_name" = fish ] && have fish; then
    if fish -c "fish_add_path '$BIN_DIR'" >/dev/null 2>&1; then
      PATH_STATUS="added with fish_add_path"
      PATH="$BIN_DIR:$PATH"
      return 0
    fi
  fi
  rc=$(rc_target)
  PATH_RC="$rc"
  if [ -f "$rc" ] && grep -Fq "$(rc_needle)" "$rc" 2>/dev/null; then
    PATH_STATUS="already in $(display "$rc")"
    PATH="$BIN_DIR:$PATH"
    return 0
  fi
  line=$(rc_line "$shell_name")
  if ! mkdir -p "$(dirname "$rc")" 2>/dev/null; then
    PATH_STATUS="could not create $(dirname "$rc")"
    warn "could not create $(dirname "$rc"); add $BIN_DIR to PATH manually"
    return 0
  fi
  if [ -s "$rc" ]; then
    if [ "$(tail -c 1 "$rc" | wc -l | tr -d ' ')" = 0 ]; then
      printf '\n' >> "$rc" || { PATH_STATUS="could not write $(display "$rc")"; return 0; }
    fi
  fi
  if printf '%s\n' "$line" >> "$rc" 2>/dev/null; then
    PATH_STATUS="added to $(display "$rc")"
    PATH="$BIN_DIR:$PATH"
  else
    PATH_STATUS="could not write $(display "$rc")"
    warn "could not write $rc; add $BIN_DIR to PATH manually"
  fi
}

path_plan() {
  if path_contains; then
    PATH_STATUS="already on PATH"
    return 0
  fi
  local shell_name rc
  shell_name=$(basename "${SHELL:-sh}")
  if [ "$shell_name" = fish ] && have fish; then
    PATH_STATUS="would add with fish_add_path"
    return 0
  fi
  rc=$(rc_target)
  if [ -f "$rc" ] && grep -Fq "$(rc_needle)" "$rc" 2>/dev/null; then
    PATH_STATUS="already in $(display "$rc")"
  else
    PATH_STATUS="would add to $(display "$rc")"
  fi
}

# Asset name of the userspace WireGuard client for this machine.
warp_asset() {
  case "$OS-$ARCH" in
    darwin-arm64) printf '%s\n' wireproxy_darwin_arm64.tar.gz ;;
    darwin-x64) printf '%s\n' wireproxy_darwin_amd64.tar.gz ;;
    linux-x64) printf '%s\n' wireproxy_linux_amd64.tar.gz ;;
    linux-arm64) printf '%s\n' wireproxy_linux_arm64.tar.gz ;;
    *) return 1 ;;
  esac
}

# Downloads the userspace tunnel client into the gretong home and verifies it
# against the checksum the upstream release publishes.
warp_install() {
  local asset tar sums want actual
  if [ -x "$WARP_BIN" ]; then
    return 0
  fi
  mkdir -p "$WARP_DIR" 2>/dev/null || { warn "could not create $WARP_DIR"; return 1; }
  asset=$(warp_asset) || return 1
  say "  fetching tunnel client ($asset)..."
  tar="$TMP/$asset"
  sums="$TMP/wireproxy-checksums.txt"
  if ! download "$WARP_RELEASE/checksums.txt" "$sums"; then
    warn "could not download the tunnel client checksums"
    return 1
  fi
  want=$(awk -v a="$asset" '$2 == a { print tolower($1); exit }' "$sums")
  if [ -z "$want" ]; then
    warn "the tunnel client checksum list has no entry for $asset"
    return 1
  fi
  if ! download "$WARP_RELEASE/$asset" "$tar"; then
    warn "could not download the tunnel client ($asset)"
    return 1
  fi
  actual=$(sha256 "$tar")
  actual=$(printf '%s' "$actual" | tr 'A-F' 'a-f')
  if [ "$actual" != "$want" ]; then
    warn "the tunnel client download did not match its published checksum"
    return 1
  fi
  if ! tar -xzf "$tar" -C "$WARP_DIR" 2>/dev/null; then
    warn "could not unpack the tunnel client"
    return 1
  fi
  if [ ! -f "$WARP_BIN" ]; then
    warn "the tunnel client is missing after unpacking"
    return 1
  fi
  chmod 755 "$WARP_BIN" 2>/dev/null || true
  if [ "$OS" = darwin ]; then
    xattr -dr com.apple.quarantine "$WARP_BIN" 2>/dev/null || true
  fi
  return 0
}

# Makes a fresh X25519 key pair with openssl; WP_PRIV and WP_PUB hold the bare
# 32-byte keys in base64 as WireGuard wants them.
warp_keypair() {
  local der pub
  der="$TMP/warp-key.der"
  pub="$TMP/warp-pub.der"
  if ! "$OPENSSL_BIN" genpkey -algorithm X25519 -outform DER -out "$der" 2>/dev/null; then
    return 1
  fi
  tail -c 32 "$der" > "$TMP/warp-priv.bin" 2>/dev/null || return 1
  if ! "$OPENSSL_BIN" pkey -inform DER -in "$der" -pubout -outform DER -out "$pub" 2>/dev/null; then
    return 1
  fi
  tail -c 32 "$pub" > "$TMP/warp-pub.bin" 2>/dev/null || return 1
  WP_PRIV=$(base64 < "$TMP/warp-priv.bin" | tr -d '\n')
  WP_PUB=$(base64 < "$TMP/warp-pub.bin" | tr -d '\n')
  rm -f "$der" "$pub" "$TMP/warp-priv.bin" "$TMP/warp-pub.bin"
  [ -n "$WP_PRIV" ] && [ -n "$WP_PUB" ]
}

# Reads one key=value field from a saved device file.
warp_device_field() {
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1
}

# Resolves the peer name to a bounded list of IPv4 edge addresses, comma joined.
warp_resolve_edge_ips() {
  local host out
  host=$1
  [ -n "$host" ] || return 0
  out=""
  if have dig; then
    out=$( (dig +short +time=2 +tries=1 A "$host" 2>/dev/null || true) | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -8 )
  fi
  if [ -z "$out" ] && have host; then
    out=$( (host -W 2 "$host" 2>/dev/null || host "$host" 2>/dev/null || true) | awk '/has address/ { print $4 }' | head -8 )
  fi
  if [ -z "$out" ] && have getent; then
    out=$(getent ahostsv4 "$host" 2>/dev/null | awk '{ print $1 }' | head -8)
  fi
  printf '%s\n' "$out" | awk 'NF' | tr '\n' ',' | sed 's/,$//'
}

# Picks a random edge endpoint ip:port from a saved device, with name and 2408 fallbacks.
warp_pick_endpoint() {
  local dev host ips ports ip port n r
  dev=$1
  host=$(warp_device_field "$dev" endpointHost)
  ips=$(warp_device_field "$dev" endpointIps)
  ports=$(warp_device_field "$dev" endpointPorts)
  [ -n "$host" ] || host="engage.cloudflareclient.com:2408"
  case "$host" in
    *:*) host=${host%:*} ;;
  esac
  ip=""
  if [ -n "$ips" ]; then
    n=$(printf '%s\n' "$ips" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$n" -gt 0 ]; then
      r=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
      case "$r" in ''|*[!0-9]*) r=$$ ;; esac
      ip=$(printf '%s\n' "$ips" | tr ',' '\n' | awk -v r="$r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  [ -n "$ip" ] || ip="$host"
  port=""
  if [ -n "$ports" ]; then
    n=$(printf '%s\n' "$ports" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$n" -gt 0 ]; then
      r=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
      case "$r" in ''|*[!0-9]*) r=$$ ;; esac
      port=$(printf '%s\n' "$ports" | tr ',' '\n' | awk -v r="$r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  case "$port" in ''|*[!0-9]*) port=2408 ;; esac
  printf '%s:%s\n' "$ip" "$port"
}

# Registers one anonymous free tunnel device unless this slot already has one.
warp_register() {
  local slot dev resp code attempt wait tos body peer v4 v6 max_attempts raw addr ep keyback id token acct acctid host ports ips
  slot=$1
  dev="$WARP_DIR/device-$slot.txt"
  if [ -f "$dev" ] && [ -n "$(warp_device_field "$dev" priv)" ] && [ -n "$(warp_device_field "$dev" peer)" ] && [ -n "$(warp_device_field "$dev" v4)" ]; then
    return 0
  fi
  warp_keypair || return 1
  tos=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  body=$(printf '{"key":"%s","install_id":"","fcm_token":"","tos":"%s","model":"PC","serial_number":"","locale":"en_US"}' "$WP_PUB" "$tos")
  resp="$TMP/warp-reg-$slot.json"
  max_attempts=3
  attempt=1
  while [ "$attempt" -le "$max_attempts" ]; do
    code=$(curl -sS --max-time 25 -o "$resp" -w '%{http_code}' -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
      -H "CF-Client-Version: a-6.11-2223" -H "User-Agent: okhttp/3.12.1" -H "Content-Type: application/json" \
      --data "$body" 2>/dev/null || true)
    if [ "$code" = 200 ]; then
      raw=$(tr -d '\r\n' < "$resp" 2>/dev/null || true)
      addr=$(printf '%s' "$raw" | grep -oE '"addresses"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
      ep=$(printf '%s' "$raw" | grep -oE '"endpoint"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
      peer=$(printf '%s' "$raw" | grep -oE '"public_key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
      v4=$(printf '%s' "$addr" | grep -oE '"v4"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
      v6=$(printf '%s' "$addr" | grep -oE '"v6"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
      keyback=$(printf '%s' "$raw" | grep -oE '"key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
      if [ -n "$keyback" ] && [ "$keyback" != "$WP_PUB" ]; then
        say "  exit route $slot/$WARP_SLOTS: registration stored a different key"
        break
      fi
      if [ -n "$peer" ] && [ -n "$v4" ]; then
        id=$(printf '%s' "$raw" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
        token=$(printf '%s' "$raw" | grep -oE '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
        acct=$(printf '%s' "$raw" | grep -oE '"account"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
        acctid=$(printf '%s' "$acct" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
        host=$(printf '%s' "$ep" | grep -oE '"host"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
        case "$host" in
          *:*) host=${host%:*} ;;
        esac
        [ -n "$host" ] || host="engage.cloudflareclient.com"
        ports=$(printf '%s' "$ep" | grep -oE '"ports"[[:space:]]*:[[:space:]]*\[[^]]*\]' | head -1 | sed 's/.*\[//; s/\].*//' | tr -d '[:space:]' || true)
        case "$ports" in ''|*[!0-9,]*) ports="" ;; esac
        ips=$(warp_resolve_edge_ips "$host")
        (
          umask 077
          {
            printf 'priv=%s\n' "$WP_PRIV"
            printf 'peer=%s\n' "$peer"
            printf 'v4=%s\n' "$v4"
            printf 'v6=%s\n' "$v6"
            printf 'deviceId=%s\n' "$id"
            printf 'token=%s\n' "$token"
            printf 'accountId=%s\n' "$acctid"
            printf 'endpointHost=%s\n' "$host"
            printf 'endpointIps=%s\n' "$ips"
            printf 'endpointPorts=%s\n' "$ports"
          } > "$dev.tmp.$$"
        ) && mv -f "$dev.tmp.$$" "$dev"
        rm -f "$resp"
        return 0
      fi
    fi
    case "$code" in
      429)
        WARP_RATE_LIMITED=1
        if [ "$attempt" -lt "$max_attempts" ]; then wait=$(( 5 * attempt )); else break; fi
        say "  exit route $slot/$WARP_SLOTS: Cloudflare rate limit (HTTP 429); retrying in ${wait}s"
        ;;
      000|"")
        if [ "$attempt" -lt "$max_attempts" ]; then wait=$(( 3 * attempt )); else break; fi
        say "  exit route $slot/$WARP_SLOTS: network error; retrying in ${wait}s"
        ;;
      5*)
        if [ "$attempt" -lt "$max_attempts" ]; then wait=$(( 3 * attempt )); else break; fi
        say "  exit route $slot/$WARP_SLOTS: server error (HTTP $code); retrying in ${wait}s"
        ;;
      *)
        break
        ;;
    esac
    sleep "$wait" 2>/dev/null || sleep 1
    attempt=$((attempt + 1))
  done
  rm -f "$resp"
  rm -f "$dev.tmp.$$" 2>/dev/null || true
  return 1
}

# Writes one wireproxy config for a slot, binding its SOCKS5 listener on loopback.
warp_write_conf() {
  local slot port dev conf priv peer v4 v6 endpoint tmp
  slot=$1
  port=$2
  dev="$WARP_DIR/device-$slot.txt"
  conf="$WARP_DIR/proxy-$slot.conf"
  priv=$(warp_device_field "$dev" priv)
  peer=$(warp_device_field "$dev" peer)
  v4=$(warp_device_field "$dev" v4)
  v6=$(warp_device_field "$dev" v6)
  if [ -z "$priv" ] || [ -z "$peer" ] || [ -z "$v4" ]; then
    return 1
  fi
  endpoint=$(warp_pick_endpoint "$dev")
  tmp="$conf.tmp.$$"
  (
    umask 077
    {
      printf '[Interface]\n'
      printf 'PrivateKey = %s\n' "$priv"
      if [ -n "$v6" ]; then
        printf 'Address = %s/32, %s/128\n' "$v4" "$v6"
      else
        printf 'Address = %s/32\n' "$v4"
      fi
      printf 'DNS = 1.1.1.1\n'
      printf '\n'
      printf '[Peer]\n'
      printf 'PublicKey = %s\n' "$peer"
      printf 'AllowedIPs = 0.0.0.0/0, ::/0\n'
      printf 'Endpoint = %s\n' "$endpoint"
      printf 'PersistentKeepalive = 25\n'
      printf '\n'
      printf '[Socks5]\n'
      printf 'BindAddress = 127.0.0.1:%s\n' "$port"
    } > "$tmp"
  ) && mv -f "$tmp" "$conf"
}

# Reads the SOCKS5 port of one wireproxy config.
warp_conf_port() {
  sed -n 's/^BindAddress = 127\.0\.0\.1://p' "$1" 2>/dev/null | head -1
}

# Whether something is listening on a loopback TCP port.
port_open() {
  local port
  port=$1
  if have lsof; then
    lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    return 1
  fi
  if have nc; then
    nc -z 127.0.0.1 "$port" >/dev/null 2>&1 && return 0
    return 1
  fi
  return 1
}

# Picks an unused high local port.
pick_free_port() {
  local i p
  i=0
  while [ "$i" -lt 60 ]; do
    p=$(( 40000 + ( $(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ') % 20000 ) ))
    case "$p" in
      ''|*[!0-9]*) p=$(( 40000 + $$ % 20000 )) ;;
    esac
    if ! port_open "$p"; then
      printf '%s\n' "$p"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# Starts one slot's tunnel, reusing a live one or retrying a fresh port.
warp_start_slot() {
  local slot conf pidf log port attempt pid i
  slot=$1
  conf="$WARP_DIR/proxy-$slot.conf"
  pidf="$WARP_DIR/proxy-$slot.pid"
  log="$WARP_DIR/proxy-$slot.log"
  if [ -f "$conf" ]; then
    port=$(warp_conf_port "$conf")
    if [ -n "$port" ] && port_open "$port"; then
      return 0
    fi
  fi
  if ! warp_register "$slot"; then
    return 1
  fi
  attempt=0
  while [ "$attempt" -lt 4 ]; do
    port=$(warp_conf_port "$conf" 2>/dev/null || true)
    if [ -z "$port" ] || port_open "$port"; then
      port=$(pick_free_port) || return 1
    fi
    if ! warp_write_conf "$slot" "$port"; then
      return 1
    fi
    if have nohup; then
      nohup "$WARP_BIN" -c "$conf" -s > "$log" 2>&1 < /dev/null &
    else
      "$WARP_BIN" -c "$conf" -s > "$log" 2>&1 < /dev/null &
    fi
    pid=$!
    printf '%s\n' "$pid" > "$pidf"
    i=0
    while [ "$i" -lt 40 ]; do
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      if port_open "$port"; then
        return 0
      fi
      sleep 0.2 2>/dev/null || sleep 1
      i=$((i + 1))
    done
    kill "$pid" 2>/dev/null || true
    rm -f "$conf"
    attempt=$((attempt + 1))
  done
  return 1
}

# Writes the installer launcher that brings tunnels back after a reboot.
warp_write_up() {
  local path
  path="$WARP_DIR/up.sh"
  cat > "$path" <<'EOF'
#!/bin/sh
# Starts the local exit routes gretong's installer provisioned.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN="$DIR/wireproxy"
[ -x "$BIN" ] || exit 0
port_of() { sed -n 's/^BindAddress = 127\.0\.0\.1://p' "$1" | head -1; }
port_open() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$1" >/dev/null 2>&1 && return 0
    return 1
  fi
  return 1
}
if [ -x "$DIR/topup.sh" ]; then
  if command -v nohup >/dev/null 2>&1; then
    nohup "$DIR/topup.sh" >>"$DIR/topup.log" 2>&1 </dev/null &
  else
    "$DIR/topup.sh" >>"$DIR/topup.log" 2>&1 </dev/null &
  fi
fi
for conf in "$DIR"/proxy-*.conf; do
  [ -f "$conf" ] || continue
  port=$(port_of "$conf")
  [ -n "$port" ] || continue
  if port_open "$port"; then continue; fi
  if command -v nohup >/dev/null 2>&1; then
    nohup "$BIN" -c "$conf" -s >>"$DIR/tunnel.log" 2>&1 </dev/null &
  else
    "$BIN" -c "$conf" -s >>"$DIR/tunnel.log" 2>&1 </dev/null &
  fi
  printf '%s\n' "$!" > "${conf%.conf}.pid"
done
i=0
while [ "$i" -lt 30 ]; do
  missing=0
  for conf in "$DIR"/proxy-*.conf; do
    [ -f "$conf" ] || continue
    port=$(port_of "$conf")
    [ -n "$port" ] || continue
    if ! port_open "$port"; then missing=1; fi
  done
  [ "$missing" -eq 0 ] && exit 0
  sleep 0.3 2>/dev/null || sleep 1
  i=$((i + 1))
done
exit 0
EOF
  chmod 755 "$path" 2>/dev/null || true
}

# Writes the background launcher that fills exit-route slots Cloudflare rate
# limited at install time, rewriting the proxy file as each route comes up.
warp_write_topup() {
  local path tmp
  path="$WARP_DIR/topup.sh"
  tmp="$path.tmp.$$"
  {
    printf '#!/bin/sh\n'
    printf '# Retries local exit routes Cloudflare rate limited at install time.\n'
    printf "SLOTS=%s\n" "$WARP_SLOTS"
    printf "MARK='%s'\n" "$PROXIES_MARK"
    cat <<'EOF'
set -eu
# macOS /usr/bin/openssl is LibreSSL and lacks X25519; prefer a capable binary.
for _o in /opt/homebrew/opt/openssl/bin/openssl /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl; do
  if [ -x "$_o" ] && "$_o" genpkey -algorithm X25519 -out /dev/null 2>/dev/null; then
    PATH="$(dirname "$_o"):$PATH"; export PATH; break
  fi
done
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN="$DIR/wireproxy"
PROXIES="$DIR/../proxies.txt"
[ -x "$BIN" ] || exit 0
LOCK="$DIR/topup.lock"
if [ -d "$LOCK" ]; then
  old=$(cat "$LOCK/pid" 2>/dev/null || true)
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then exit 0; fi
  rm -rf "$LOCK"
fi
mkdir "$LOCK" 2>/dev/null || exit 0
printf '%s\n' "$$" > "$LOCK/pid"
trap 'rm -rf "$LOCK" 2>/dev/null || true' EXIT INT TERM HUP
LOG="$DIR/topup.log"
RATE_LIMITED=0
log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null || true
}
port_of() { sed -n 's/^BindAddress = 127\.0\.0\.1://p' "$1" 2>/dev/null | head -1; }
port_open() {
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$1" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$1" >/dev/null 2>&1 && return 0
    return 1
  fi
  return 1
}
pick_port() {
  i=0
  while [ "$i" -lt 60 ]; do
    p=$(( 40000 + ( $(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ') % 20000 ) ))
    case "$p" in
      ''|*[!0-9]*) p=$(( 40000 + $$ % 20000 )) ;;
    esac
    if ! port_open "$p"; then
      printf '%s\n' "$p"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}
field() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -1; }
resolve_edge_ips() {
  host=$1
  [ -n "$host" ] || return 0
  out=""
  if command -v dig >/dev/null 2>&1; then
    out=$( (dig +short +time=2 +tries=1 A "$host" 2>/dev/null || true) | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -8 )
  fi
  if [ -z "$out" ] && command -v host >/dev/null 2>&1; then
    out=$( (host -W 2 "$host" 2>/dev/null || host "$host" 2>/dev/null || true) | awk '/has address/ { print $4 }' | head -8 )
  fi
  if [ -z "$out" ] && command -v getent >/dev/null 2>&1; then
    out=$(getent ahostsv4 "$host" 2>/dev/null | awk '{ print $1 }' | head -8)
  fi
  printf '%s\n' "$out" | awk 'NF' | tr '\n' ',' | sed 's/,$//'
}
pick_endpoint() {
  dev=$1
  host=$(field "$dev" endpointHost)
  ips=$(field "$dev" endpointIps)
  ports=$(field "$dev" endpointPorts)
  [ -n "$host" ] || host="engage.cloudflareclient.com:2408"
  case "$host" in
    *:*) host=${host%:*} ;;
  esac
  ip=""
  if [ -n "$ips" ]; then
    n=$(printf '%s\n' "$ips" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$n" -gt 0 ]; then
      r=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
      case "$r" in ''|*[!0-9]*) r=$$ ;; esac
      ip=$(printf '%s\n' "$ips" | tr ',' '\n' | awk -v r="$r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  [ -n "$ip" ] || ip="$host"
  port=""
  if [ -n "$ports" ]; then
    n=$(printf '%s\n' "$ports" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$n" -gt 0 ]; then
      r=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
      case "$r" in ''|*[!0-9]*) r=$$ ;; esac
      port=$(printf '%s\n' "$ports" | tr ',' '\n' | awk -v r="$r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  case "$port" in ''|*[!0-9]*) port=2408 ;; esac
  printf '%s:%s\n' "$ip" "$port"
}
live_slot() {
  conf="$DIR/proxy-$1.conf"
  [ -f "$conf" ] || return 1
  p=$(port_of "$conf")
  [ -n "$p" ] && port_open "$p"
}
register_once() {
  slot=$1
  RATE_LIMITED=0
  work="$LOCK/key"
  rm -f "$work.der" "$work.bin" "$work.pub.der" "$work.pub.bin" "$work.resp"
  openssl genpkey -algorithm X25519 -outform DER -out "$work.der" 2>/dev/null || return 1
  tail -c 32 "$work.der" > "$work.bin" 2>/dev/null || return 1
  openssl pkey -inform DER -in "$work.der" -pubout -outform DER -out "$work.pub.der" 2>/dev/null || return 1
  tail -c 32 "$work.pub.der" > "$work.pub.bin" 2>/dev/null || return 1
  priv=$(base64 < "$work.bin" | tr -d '\n')
  pub=$(base64 < "$work.pub.bin" | tr -d '\n')
  tos=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  body=$(printf '{"key":"%s","install_id":"","fcm_token":"","tos":"%s","model":"PC","serial_number":"","locale":"en_US"}' "$pub" "$tos")
  code=$(curl -sS --max-time 25 -o "$work.resp" -w '%{http_code}' -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
    -H "CF-Client-Version: a-6.11-2223" -H "User-Agent: okhttp/3.12.1" -H "Content-Type: application/json" \
    --data "$body" 2>/dev/null || true)
  if [ "$code" = 429 ]; then RATE_LIMITED=1; fi
  [ "$code" = 200 ] || { rm -f "$work.resp"; return 1; }
  raw=$(tr -d '\r\n' < "$work.resp" 2>/dev/null || true)
  addr=$(printf '%s' "$raw" | grep -oE '"addresses"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  ep=$(printf '%s' "$raw" | grep -oE '"endpoint"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  peer=$(printf '%s' "$raw" | grep -oE '"public_key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  v4=$(printf '%s' "$addr" | grep -oE '"v4"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  v6=$(printf '%s' "$addr" | grep -oE '"v6"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  keyback=$(printf '%s' "$raw" | grep -oE '"key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  rm -f "$work.resp"
  if [ -n "$keyback" ] && [ "$keyback" != "$pub" ]; then return 1; fi
  [ -n "$peer" ] && [ -n "$v4" ] || return 1
  id=$(printf '%s' "$raw" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  token=$(printf '%s' "$raw" | grep -oE '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  acct=$(printf '%s' "$raw" | grep -oE '"account"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  acctid=$(printf '%s' "$acct" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  host=$(printf '%s' "$ep" | grep -oE '"host"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  case "$host" in
    *:*) host=${host%:*} ;;
  esac
  [ -n "$host" ] || host="engage.cloudflareclient.com"
  ports=$(printf '%s' "$ep" | grep -oE '"ports"[[:space:]]*:[[:space:]]*\[[^]]*\]' | head -1 | sed 's/.*\[//; s/\].*//' | tr -d '[:space:]' || true)
  case "$ports" in ''|*[!0-9,]*) ports="" ;; esac
  ips=$(resolve_edge_ips "$host")
  dev="$DIR/device-$slot.txt"
  (
    umask 077
    {
      printf 'priv=%s\n' "$priv"
      printf 'peer=%s\n' "$peer"
      printf 'v4=%s\n' "$v4"
      printf 'v6=%s\n' "$v6"
      printf 'deviceId=%s\n' "$id"
      printf 'token=%s\n' "$token"
      printf 'accountId=%s\n' "$acctid"
      printf 'endpointHost=%s\n' "$host"
      printf 'endpointIps=%s\n' "$ips"
      printf 'endpointPorts=%s\n' "$ports"
    } > "$dev.tmp.$$"
  ) && mv -f "$dev.tmp.$$" "$dev"
}
start_slot() {
  slot=$1
  dev="$DIR/device-$slot.txt"
  conf="$DIR/proxy-$slot.conf"
  [ -f "$dev" ] || return 1
  priv=$(field "$dev" priv)
  peer=$(field "$dev" peer)
  v4=$(field "$dev" v4)
  v6=$(field "$dev" v6)
  if [ -z "$priv" ] || [ -z "$peer" ] || [ -z "$v4" ]; then return 1; fi
  if live_slot "$slot"; then return 0; fi
  p=$(pick_port) || return 1
  endpoint=$(pick_endpoint "$dev")
  tmp="$conf.tmp.$$"
  (
    umask 077
    {
      printf '[Interface]\n'
      printf 'PrivateKey = %s\n' "$priv"
      if [ -n "$v6" ]; then
        printf 'Address = %s/32, %s/128\n' "$v4" "$v6"
      else
        printf 'Address = %s/32\n' "$v4"
      fi
      printf 'DNS = 1.1.1.1\n\n'
      printf '[Peer]\n'
      printf 'PublicKey = %s\n' "$peer"
      printf 'AllowedIPs = 0.0.0.0/0, ::/0\n'
      printf 'Endpoint = %s\n' "$endpoint"
      printf 'PersistentKeepalive = 25\n\n'
      printf '[Socks5]\n'
      printf 'BindAddress = 127.0.0.1:%s\n' "$p"
    } > "$tmp"
  ) || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$conf" || { rm -f "$tmp"; return 1; }
  if command -v nohup >/dev/null 2>&1; then
    nohup "$BIN" -c "$conf" -s >>"$DIR/tunnel.log" 2>&1 </dev/null &
  else
    "$BIN" -c "$conf" -s >>"$DIR/tunnel.log" 2>&1 </dev/null &
  fi
  pid=$!
  printf '%s\n' "$pid" > "${conf%.conf}.pid"
  i=0
  while [ "$i" -lt 40 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    if port_open "$p"; then return 0; fi
    sleep 0.2 2>/dev/null || sleep 1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  rm -f "$conf"
  return 1
}
write_proxies() {
  if [ -s "$PROXIES" ]; then
    head -1 "$PROXIES" 2>/dev/null | grep -Fqx "$MARK" || return 0
  fi
  tmp="$PROXIES.tmp.$$"
  (
    umask 077
    printf '%s\n' "$MARK"
    slot=1
    while [ "$slot" -le "$SLOTS" ]; do
      conf="$DIR/proxy-$slot.conf"
      if [ -f "$conf" ]; then
        p=$(port_of "$conf")
        if [ -n "$p" ] && port_open "$p"; then
          printf 'socks5h://127.0.0.1:%s\n' "$p"
        fi
      fi
      slot=$((slot + 1))
    done
  ) > "$tmp" || { rm -f "$tmp"; return 1; }
  count=$(grep -c '^socks5h://' "$tmp" 2>/dev/null || true)
  if [ "$count" = 0 ]; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$PROXIES"
}
missing_count() {
  m=0
  slot=1
  while [ "$slot" -le "$SLOTS" ]; do
    live_slot "$slot" || m=$((m + 1))
    slot=$((slot + 1))
  done
  printf '%s\n' "$m"
}
backoff() {
  case "$1" in
    0) printf '30\n' ;;
    1) printf '60\n' ;;
    2) printf '120\n' ;;
    3) printf '300\n' ;;
    4) printf '600\n' ;;
    *) printf '900\n' ;;
  esac
}
step=0
log "watching for missing exit routes"
while :; do
  left=$(missing_count)
  if [ "$left" -eq 0 ]; then break; fi
  brought=0
  rate=0
  slot=1
  while [ "$slot" -le "$SLOTS" ]; do
    if ! live_slot "$slot"; then
      if start_slot "$slot"; then
        brought=1
        write_proxies || true
        log "route $slot/$SLOTS up on 127.0.0.1:$(port_of "$DIR/proxy-$slot.conf")"
      elif [ "$rate" = 0 ]; then
        if register_once "$slot"; then
          if start_slot "$slot"; then
            brought=1
            write_proxies || true
            log "route $slot/$SLOTS registered and up on 127.0.0.1:$(port_of "$DIR/proxy-$slot.conf")"
          fi
        elif [ "$RATE_LIMITED" = 1 ]; then
          rate=1
        fi
      fi
    fi
    slot=$((slot + 1))
  done
  left=$(missing_count)
  if [ "$left" -eq 0 ]; then break; fi
  if [ "$rate" = 1 ]; then
    # A Cloudflare 429 is a short shared window: retry often and never back off
    # far, so a route comes up as soon as the window reopens.
    wait=15
  else
    if [ "$brought" = 1 ]; then step=0; fi
    wait=$(backoff "$step")
    if [ "$step" -lt 5 ]; then step=$((step + 1)); fi
  fi
  log "$left route(s) still down; retrying in ${wait}s"
  sleep "$wait" 2>/dev/null || sleep 60
done
write_proxies || true
log "all $SLOTS exit routes are up"
EOF
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  chmod 755 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$path" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

# Writes the exit route rotation script used when a provider cap is reached.
warp_write_rotate() {
  local path tmp
  path="$WARP_DIR/rotate.sh"
  tmp="$path.tmp.$$"
  {
    cat <<'EOF'
#!/bin/sh
# Rotates one local exit route to a fresh egress network when a provider cap is reached.
set -u
# macOS /usr/bin/openssl is LibreSSL and lacks X25519; prefer a capable binary.
for _o in /opt/homebrew/opt/openssl/bin/openssl /opt/homebrew/bin/openssl /usr/local/opt/openssl/bin/openssl; do
  if [ -x "$_o" ] && "$_o" genpkey -algorithm X25519 -out /dev/null 2>/dev/null; then
    PATH="$(dirname "$_o"):$PATH"; export PATH; break
  fi
done

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BIN="$DIR/wireproxy"
LOG="$DIR/rotate.log"
BURN="$DIR/warp-burned.json"
BLOCKED="$DIR/warp-reg-blocked-until"
LOCK="$DIR/warp-register.lock"
WARP_HOPS_MAX=3
BURN_TTL=1800000
BURN_KEEP=500
LOCK_HELD=0
SLOT=""
DEVFILE=""
PORT="${1:-}"
BURNED="${2:-}"

log() {
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null || true
}

case "$PORT" in
  ''|*[!0-9]*)
    log "invalid port: $PORT"
    exit 1
    ;;
esac

now_ms() {
  printf '%s\n' $(( $(date +%s) * 1000 ))
}

rand() {
  r_max=$1
  [ "$r_max" -gt 0 ] 2>/dev/null || r_max=1
  r_val=$(od -An -N2 -tu2 /dev/urandom 2>/dev/null | tr -d ' ')
  case "$r_val" in ''|*[!0-9]*) r_val=$$ ;; esac
  printf '%s\n' $(( r_val % r_max ))
}

sleep_ms() {
  sm_ms=$1
  [ "$sm_ms" -gt 0 ] 2>/dev/null || return 0
  sm_s=$(( (sm_ms + 999) / 1000 ))
  sleep "$sm_s" 2>/dev/null || sleep 1
}

field() {
  fd_file=$1
  fd_key=$2
  sed -n "s/^$fd_key=//p" "$fd_file" 2>/dev/null | head -1
}

net_key() {
  nk_ip=${1:-}
  [ -n "$nk_ip" ] || return 0
  printf '%s\n' "$nk_ip" | awk '
    function net_key(ip,   n, head, tail, nh, nt, h, t, full, i, z, cnt, out, x) {
      if (ip == "") return "";
      if (index(ip, ":") == 0) return ip;
      n = index(ip, "::");
      if (n > 0) {
        head = substr(ip, 1, n - 1);
        tail = substr(ip, n + 2);
        nh = (head == "") ? 0 : split(head, h, ":");
        nt = (tail == "") ? 0 : split(tail, t, ":");
        z = 8 - nh - nt;
        if (z < 0) z = 0;
        for (i = 1; i <= nh; i++) full[i] = h[i];
        for (i = 1; i <= z; i++) full[nh + i] = "0";
        for (i = 1; i <= nt; i++) full[nh + z + i] = t[i];
        cnt = nh + z + nt;
      } else {
        cnt = split(ip, full, ":");
      }
      out = "";
      for (i = 1; i <= 4 && i <= cnt; i++) {
        x = tolower(full[i]);
        sub(/^0+/, "", x);
        if (x == "") x = "0";
        out = out (i > 1 ? ":" : "") x;
      }
      return out;
    }
    { print net_key($0); }
  '
}

burned_has() {
  bh_key=${1:-}
  [ -n "$bh_key" ] || return 1
  [ -f "$BURN" ] || return 1
  bh_now=$(now_ms)
  awk -v k="$bh_key" -v now="$bh_now" -v ttl="$BURN_TTL" '
    {
      s = $0
      needle = "\"" k "\":"
      p = index(s, needle)
      while (p > 0) {
        rest = substr(s, p + length(needle))
        if (match(rest, /^[0-9]+/)) {
          at = substr(rest, 1, RLENGTH) + 0
          if (now - at < ttl) { found = 1; exit }
        }
        s = substr(s, p + length(needle))
        p = index(s, needle)
      }
    }
    END { exit found ? 0 : 1 }
  ' "$BURN" 2>/dev/null
}

burned_add() {
  ba_key=${1:-}
  [ -n "$ba_key" ] || return 0
  ba_now=$(now_ms)
  ba_tmp="$BURN.tmp.$$"
  ba_raw=""
  if [ -f "$BURN" ]; then
    ba_raw=$(tr -d '\r\n' < "$BURN" 2>/dev/null | sed -n 's/.*"keys"[[:space:]]*:[[:space:]]*{//p' | sed 's/}[}[:space:]]*$//' | tr ',' '\n')
  fi
  printf '%s\n' "$ba_raw" | awk -v k="$ba_key" -v now="$ba_now" -v ttl="$BURN_TTL" -v keep="$BURN_KEEP" '
    {
      line = $0
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line == "") next
      q = index(line, "\"")
      if (q == 0) next
      rest = substr(line, q + 1)
      e = index(rest, "\"")
      if (e == 0) next
      key = substr(rest, 1, e - 1)
      tail = substr(rest, e + 1)
      if (tail !~ /^[[:space:]]*:[[:space:]]*[0-9]+/) next
      sub(/^[[:space:]]*:[[:space:]]*/, "", tail)
      at = tail + 0
      if (now - at >= ttl) next
      if (key == k) { seen = 1 }
      if (!(key in m)) m[key] = at
    }
    END {
      if (!seen) m[k] = now
      n = 0
      for (key in m) { n++; keys[n] = key; vals[n] = m[key] }
      for (i = 2; i <= n; i++) {
        kv = keys[i]; vv = vals[i]; j = i - 1
        while (j >= 1 && vals[j] < vv) { keys[j+1] = keys[j]; vals[j+1] = vals[j]; j-- }
        keys[j+1] = kv; vals[j+1] = vv
      }
      if (n > keep) n = keep
      out = "{\"version\":2,\"keys\":{"
      for (i = 1; i <= n; i++) {
        out = out (i > 1 ? "," : "") "\"" keys[i] "\":" vals[i]
      }
      out = out "}}"
      print out
    }
  ' > "$ba_tmp" 2>/dev/null
  if [ -s "$ba_tmp" ]; then
    mv -f "$ba_tmp" "$BURN" 2>/dev/null || rm -f "$ba_tmp" 2>/dev/null || true
  else
    rm -f "$ba_tmp" 2>/dev/null || true
  fi
}

find_slot() {
  for fs_conf in "$DIR"/proxy-*.conf; do
    [ -f "$fs_conf" ] || continue
    if grep -Fqx "BindAddress = 127.0.0.1:$PORT" "$fs_conf" 2>/dev/null; then
      fs_name=$(basename "$fs_conf")
      fs_name=${fs_name#proxy-}
      fs_name=${fs_name%.conf}
      printf '%s\n' "$fs_name"
      return 0
    fi
  done
  return 1
}

port_open() {
  po_port=$1
  if command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$po_port" -sTCP:LISTEN >/dev/null 2>&1 && return 0
    return 1
  fi
  if command -v nc >/dev/null 2>&1; then
    nc -z 127.0.0.1 "$po_port" >/dev/null 2>&1 && return 0
    return 1
  fi
  return 1
}

keypair() {
  kp_base="$DIR/.rotate-key.$$"
  rm -f "$kp_base.der" "$kp_base.bin" "$kp_base.pub.der" "$kp_base.pub.bin" 2>/dev/null || true
  if ! openssl genpkey -algorithm X25519 -outform DER -out "$kp_base.der" 2>/dev/null; then
    rm -f "$kp_base.der" 2>/dev/null || true
    return 1
  fi
  if ! tail -c 32 "$kp_base.der" > "$kp_base.bin" 2>/dev/null; then
    rm -f "$kp_base.der" "$kp_base.bin" 2>/dev/null || true
    return 1
  fi
  if ! openssl pkey -inform DER -in "$kp_base.der" -pubout -outform DER -out "$kp_base.pub.der" 2>/dev/null; then
    rm -f "$kp_base.der" "$kp_base.bin" "$kp_base.pub.der" 2>/dev/null || true
    return 1
  fi
  if ! tail -c 32 "$kp_base.pub.der" > "$kp_base.pub.bin" 2>/dev/null; then
    rm -f "$kp_base.der" "$kp_base.bin" "$kp_base.pub.der" "$kp_base.pub.bin" 2>/dev/null || true
    return 1
  fi
  KP_PRIV=$(base64 < "$kp_base.bin" | tr -d '\n')
  KP_PUB=$(base64 < "$kp_base.pub.bin" | tr -d '\n')
  rm -f "$kp_base.der" "$kp_base.bin" "$kp_base.pub.der" "$kp_base.pub.bin" 2>/dev/null || true
  [ -n "$KP_PRIV" ] && [ -n "$KP_PUB" ]
}

resolve_edge_ips() {
  re_host=$1
  [ -n "$re_host" ] || return 0
  re_out=""
  if command -v dig >/dev/null 2>&1; then
    re_out=$( (dig +short +time=2 +tries=1 A "$re_host" 2>/dev/null || true) | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -8 )
  fi
  if [ -z "$re_out" ] && command -v host >/dev/null 2>&1; then
    re_out=$( (host -W 2 "$re_host" 2>/dev/null || host "$re_host" 2>/dev/null || true) | awk '/has address/ { print $4 }' | head -8 )
  fi
  if [ -z "$re_out" ] && command -v getent >/dev/null 2>&1; then
    re_out=$(getent ahostsv4 "$re_host" 2>/dev/null | awk '{ print $1 }' | head -8)
  fi
  printf '%s\n' "$re_out" | awk 'NF' | tr '\n' ',' | sed 's/,$//'
}

pick_endpoint() {
  pe_dev=$1
  pe_host=$(field "$pe_dev" endpointHost)
  pe_ips=$(field "$pe_dev" endpointIps)
  pe_ports=$(field "$pe_dev" endpointPorts)
  [ -n "$pe_host" ] || pe_host="engage.cloudflareclient.com:2408"
  case "$pe_host" in
    *:*) pe_host=${pe_host%:*} ;;
  esac
  pe_ip=""
  if [ -n "$pe_ips" ]; then
    pe_n=$(printf '%s\n' "$pe_ips" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$pe_n" -gt 0 ]; then
      pe_r=$(rand "$pe_n")
      pe_ip=$(printf '%s\n' "$pe_ips" | tr ',' '\n' | awk -v r="$pe_r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  [ -n "$pe_ip" ] || pe_ip="$pe_host"
  pe_port=""
  if [ -n "$pe_ports" ]; then
    pe_n=$(printf '%s\n' "$pe_ports" | tr ',' '\n' | awk 'NF { c++ } END { print c + 0 }')
    if [ "$pe_n" -gt 0 ]; then
      pe_r=$(rand "$pe_n")
      pe_port=$(printf '%s\n' "$pe_ports" | tr ',' '\n' | awk -v r="$pe_r" 'NF { a[++i]=$0 } END { print a[(r % i) + 1] }')
    fi
  fi
  case "$pe_port" in ''|*[!0-9]*) pe_port=2408 ;; esac
  printf '%s:%s\n' "$pe_ip" "$pe_port"
}

stop_tunnel() {
  st_pidf="$DIR/proxy-$SLOT.pid"
  st_pid=""
  if [ -f "$st_pidf" ]; then
    st_pid=$(cat "$st_pidf" 2>/dev/null || true)
  fi
  case "$st_pid" in ''|*[!0-9]*) st_pid="" ;; esac
  if [ -n "$st_pid" ]; then
    st_cmd=$(ps -p "$st_pid" -o command= 2>/dev/null || true)
    case "$st_cmd" in
      *"proxy-$SLOT.conf"*) kill "$st_pid" 2>/dev/null || true ;;
    esac
  fi
  if command -v pkill >/dev/null 2>&1; then
    pkill -f "wireproxy.*proxy-$SLOT.conf" 2>/dev/null || true
  fi
  rm -f "$st_pidf" 2>/dev/null || true
  st_i=0
  while [ "$st_i" -lt 20 ]; do
    if ! port_open "$PORT"; then return 0; fi
    sleep 0.25 2>/dev/null || sleep 1
    st_i=$((st_i + 1))
  done
  if command -v pkill >/dev/null 2>&1; then
    pkill -9 -f "wireproxy.*proxy-$SLOT.conf" 2>/dev/null || true
  fi
  st_i=0
  while [ "$st_i" -lt 10 ]; do
    if ! port_open "$PORT"; then return 0; fi
    sleep 0.25 2>/dev/null || sleep 1
    st_i=$((st_i + 1))
  done
  return 0
}

start_tunnel() {
  sn_conf="$DIR/proxy-$SLOT.conf"
  sn_pidf="$DIR/proxy-$SLOT.pid"
  [ -x "$BIN" ] || { log "tunnel client missing: $BIN"; return 1; }
  sn_priv=$(field "$DEVFILE" priv)
  sn_peer=$(field "$DEVFILE" peer)
  sn_v4=$(field "$DEVFILE" v4)
  sn_v6=$(field "$DEVFILE" v6)
  if [ -z "$sn_priv" ] || [ -z "$sn_peer" ] || [ -z "$sn_v4" ]; then
    log "saved device is incomplete"
    return 1
  fi
  sn_endpoint=$(pick_endpoint "$DEVFILE")
  sn_tmp="$sn_conf.tmp.$$"
  (
    umask 077
    {
      printf '[Interface]\n'
      printf 'PrivateKey = %s\n' "$sn_priv"
      if [ -n "$sn_v6" ]; then
        printf 'Address = %s/32, %s/128\n' "$sn_v4" "$sn_v6"
      else
        printf 'Address = %s/32\n' "$sn_v4"
      fi
      printf 'DNS = 1.1.1.1\n'
      printf '\n'
      printf '[Peer]\n'
      printf 'PublicKey = %s\n' "$sn_peer"
      printf 'AllowedIPs = 0.0.0.0/0, ::/0\n'
      printf 'Endpoint = %s\n' "$sn_endpoint"
      printf 'PersistentKeepalive = 25\n'
      printf '\n'
      printf '[Socks5]\n'
      printf 'BindAddress = 127.0.0.1:%s\n' "$PORT"
    } > "$sn_tmp"
  ) || { rm -f "$sn_tmp" 2>/dev/null || true; return 1; }
  mv -f "$sn_tmp" "$sn_conf" || { rm -f "$sn_tmp" 2>/dev/null || true; return 1; }
  if command -v nohup >/dev/null 2>&1; then
    nohup "$BIN" -c "$sn_conf" -s >> "$DIR/tunnel.log" 2>&1 < /dev/null &
  else
    "$BIN" -c "$sn_conf" -s >> "$DIR/tunnel.log" 2>&1 < /dev/null &
  fi
  sn_pid=$!
  printf '%s\n' "$sn_pid" > "$sn_pidf" 2>/dev/null || true
  sn_i=0
  while [ "$sn_i" -lt 40 ]; do
    if ! kill -0 "$sn_pid" 2>/dev/null; then
      break
    fi
    if port_open "$PORT"; then
      log "tunnel up on 127.0.0.1:$PORT"
      return 0
    fi
    sleep 0.25 2>/dev/null || sleep 1
    sn_i=$((sn_i + 1))
  done
  stop_tunnel
  log "the tunnel did not come up (see tunnel.log)"
  return 1
}

parse_response() {
  PR_PEER=""
  PR_V4=""
  PR_V6=""
  PR_KEYBACK=""
  PR_ID=""
  PR_TOKEN=""
  PR_ACCTID=""
  PR_HOST=""
  PR_PORTS=""
  pr_raw=$(tr -d '\r\n' < "$1" 2>/dev/null || true)
  [ -n "$pr_raw" ] || return 1
  pr_addr=$(printf '%s' "$pr_raw" | grep -oE '"addresses"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  pr_ep=$(printf '%s' "$pr_raw" | grep -oE '"endpoint"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  PR_PEER=$(printf '%s' "$pr_raw" | grep -oE '"public_key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_V4=$(printf '%s' "$pr_addr" | grep -oE '"v4"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_V6=$(printf '%s' "$pr_addr" | grep -oE '"v6"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_KEYBACK=$(printf '%s' "$pr_raw" | grep -oE '"key"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_ID=$(printf '%s' "$pr_raw" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_TOKEN=$(printf '%s' "$pr_raw" | grep -oE '"token"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  pr_acct=$(printf '%s' "$pr_raw" | grep -oE '"account"[[:space:]]*:[[:space:]]*\{[^}]*\}' | head -1 || true)
  PR_ACCTID=$(printf '%s' "$pr_acct" | grep -oE '"id"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  PR_HOST=$(printf '%s' "$pr_ep" | grep -oE '"host"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 | sed 's/^[^:]*:[[:space:]]*"//; s/"[[:space:]]*$//' || true)
  case "$PR_HOST" in
    *:*) PR_HOST=${PR_HOST%:*} ;;
  esac
  [ -n "$PR_HOST" ] || PR_HOST="engage.cloudflareclient.com"
  PR_PORTS=$(printf '%s' "$pr_ep" | grep -oE '"ports"[[:space:]]*:[[:space:]]*\[[^]]*\]' | head -1 | sed 's/.*\[//; s/\].*//' | tr -d '[:space:]' || true)
  case "$PR_PORTS" in ''|*[!0-9,]*) PR_PORTS="2408" ;; esac
  [ -n "$PR_PEER" ] && [ -n "$PR_V4" ]
}

write_device() {
  wd_priv=$1
  wd_peer=$2
  wd_v4=$3
  wd_v6=$4
  wd_id=$5
  wd_token=$6
  wd_acct=$7
  wd_host=$8
  wd_ips=$9
  wd_ports=${10}
  wd_tmp="$DEVFILE.tmp.$$"
  (
    umask 077
    {
      printf 'priv=%s\n' "$wd_priv"
      printf 'peer=%s\n' "$wd_peer"
      printf 'v4=%s\n' "$wd_v4"
      printf 'v6=%s\n' "$wd_v6"
      printf 'deviceId=%s\n' "$wd_id"
      printf 'token=%s\n' "$wd_token"
      printf 'accountId=%s\n' "$wd_acct"
      printf 'endpointHost=%s\n' "$wd_host"
      printf 'endpointIps=%s\n' "$wd_ips"
      printf 'endpointPorts=%s\n' "$wd_ports"
    } > "$wd_tmp"
  ) || { rm -f "$wd_tmp" 2>/dev/null || true; return 1; }
  mv -f "$wd_tmp" "$DEVFILE" || { rm -f "$wd_tmp" 2>/dev/null || true; return 1; }
  return 0
}

device_valid() {
  [ -f "$DEVFILE" ] || return 1
  [ -n "$(field "$DEVFILE" priv)" ] && [ -n "$(field "$DEVFILE" peer)" ] && [ -n "$(field "$DEVFILE" v4)" ]
}

reg_blocked_until() {
  rb_val=""
  if [ -f "$BLOCKED" ]; then
    rb_val=$(cat "$BLOCKED" 2>/dev/null || true)
  fi
  case "$rb_val" in ''|*[!0-9]*) rb_val=0 ;; esac
  printf '%s\n' "$rb_val"
}

register_network() {
  if ! command -v curl >/dev/null 2>&1; then
    log "curl missing"
    return 1
  fi
  if ! keypair; then
    log "could not make a key pair"
    return 1
  fi
  rn_tos=$(date -u +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
  rn_body=$(printf '{"key":"%s","install_id":"","fcm_token":"","tos":"%s","model":"PC","serial_number":"","locale":"en_US"}' "$KP_PUB" "$rn_tos")
  rn_resp="$DIR/.rotate-reg.$$"
  rn_ok=0
  rn_status=0
  rn_attempt=0
  while [ "$rn_attempt" -lt 6 ] && [ "$rn_ok" = 0 ]; do
    rn_code=$(curl -sS --max-time 20 -o "$rn_resp" -w '%{http_code}' -X POST "https://api.cloudflareclient.com/v0a2158/reg" \
      -H "CF-Client-Version: a-6.11-2223" -H "User-Agent: okhttp/3.12.1" -H "Content-Type: application/json" \
      --data "$rn_body" 2>/dev/null || true)
    case "$rn_code" in ''|*[!0-9]*) rn_status=0 ;; *) rn_status=$rn_code ;; esac
    if [ "$rn_status" = 429 ]; then
      printf '%s\n' $(( $(now_ms) + 60000 )) > "$BLOCKED" 2>/dev/null || true
    fi
    if [ "$rn_status" -ge 200 ] && [ "$rn_status" -lt 300 ]; then
      if parse_response "$rn_resp"; then
        if [ -z "$PR_KEYBACK" ] || [ "$PR_KEYBACK" = "$KP_PUB" ]; then
          rn_ok=1
          break
        else
          log "registration stored a different key"
        fi
      fi
    fi
    if [ "$rn_status" -ne 0 ] && [ "$rn_status" -lt 500 ] && [ "$rn_status" -ne 429 ]; then
      break
    fi
    if [ "$rn_status" = 429 ]; then
      rn_wait=$(( 2000 << rn_attempt ))
      [ "$rn_wait" -gt 30000 ] && rn_wait=30000
    else
      rn_wait=$(( 1200 * (rn_attempt + 1) ))
    fi
    rn_wait=$(( rn_wait + $(rand 700) ))
    sleep_ms "$rn_wait"
    rn_attempt=$((rn_attempt + 1))
  done
  rm -f "$rn_resp" 2>/dev/null || true
  if [ "$rn_ok" != 1 ]; then
    log "registration failed: HTTP $rn_status"
    return 1
  fi
  rn_host=$PR_HOST
  rn_ports=$PR_PORTS
  rn_ips=$(resolve_edge_ips "$rn_host")
  if ! write_device "$KP_PRIV" "$PR_PEER" "$PR_V4" "$PR_V6" "$PR_ID" "$PR_TOKEN" "$PR_ACCTID" "$rn_host" "$rn_ips" "$rn_ports"; then
    log "could not save the device"
    return 1
  fi
  log "registered $PR_V4 via $rn_host"
  return 0
}

refresh_key() {
  rk_id=$(field "$DEVFILE" deviceId)
  rk_token=$(field "$DEVFILE" token)
  [ -n "$rk_id" ] && [ -n "$rk_token" ] || return 1
  if ! command -v curl >/dev/null 2>&1; then
    log "curl missing"
    return 1
  fi
  if ! keypair; then
    log "could not make a key pair"
    return 1
  fi
  rk_resp="$DIR/.rotate-patch.$$"
  rk_code=$(curl -sS --max-time 20 -o "$rk_resp" -w '%{http_code}' -X PATCH "https://api.cloudflareclient.com/v0a2158/reg/$rk_id" \
    -H "CF-Client-Version: a-6.11-2223" -H "User-Agent: okhttp/3.12.1" -H "Content-Type: application/json" \
    -H "Authorization: Bearer $rk_token" --data "$(printf '{"key":"%s"}' "$KP_PUB")" 2>/dev/null || true)
  case "$rk_code" in ''|*[!0-9]*) rk_status=0 ;; *) rk_status=$rk_code ;; esac
  if [ "$rk_status" -lt 200 ] || [ "$rk_status" -ge 300 ]; then
    rm -f "$rk_resp" 2>/dev/null || true
    log "key rotation refused: HTTP $rk_status"
    return 1
  fi
  if ! parse_response "$rk_resp"; then
    rm -f "$rk_resp" 2>/dev/null || true
    log "key rotation failed: incomplete response"
    return 1
  fi
  if [ -n "$PR_KEYBACK" ] && [ "$PR_KEYBACK" != "$KP_PUB" ]; then
    rm -f "$rk_resp" 2>/dev/null || true
    log "key rotation stored a different key"
    return 1
  fi
  rk_newid=${PR_ID:-$rk_id}
  rk_newtoken=${PR_TOKEN:-$rk_token}
  rk_oldacct=$(field "$DEVFILE" accountId)
  rk_newacct=${PR_ACCTID:-$rk_oldacct}
  rk_host=$PR_HOST
  rk_ports=$PR_PORTS
  rk_ips=$(resolve_edge_ips "$rk_host")
  if ! write_device "$KP_PRIV" "$PR_PEER" "$PR_V4" "$PR_V6" "$rk_newid" "$rk_newtoken" "$rk_newacct" "$rk_host" "$rk_ips" "$rk_ports"; then
    rm -f "$rk_resp" 2>/dev/null || true
    log "could not save the device"
    return 1
  fi
  rm -f "$rk_resp" 2>/dev/null || true
  log "keys rotated $PR_V4 via $rk_host"
  return 0
}

release_lock() {
  if [ "${LOCK_HELD:-0}" = 1 ]; then
    rm -f "$LOCK" 2>/dev/null || true
    LOCK_HELD=0
  fi
}

await_register_turn() {
  lk_until=$(( $(now_ms) + 45000 ))
  while :; do
    if [ "$(now_ms)" -ge "$lk_until" ]; then
      return 0
    fi
    mkdir -p "$DIR" 2>/dev/null || true
    lk_tmp="$LOCK.$$.$(now_ms)"
    if ( umask 077; printf '%s\n' "$$" > "$lk_tmp" ) 2>/dev/null && ln "$lk_tmp" "$LOCK" 2>/dev/null; then
      rm -f "$lk_tmp" 2>/dev/null || true
      LOCK_HELD=1
      return 0
    fi
    rm -f "$lk_tmp" 2>/dev/null || true
    lk_holder=""
    if [ -f "$LOCK" ]; then
      lk_holder=$(cat "$LOCK" 2>/dev/null || true)
    fi
    case "$lk_holder" in
      ''|*[!0-9]*)
        rm -f "$LOCK" 2>/dev/null || true
        sleep_ms 100
        continue
        ;;
    esac
    if [ "$lk_holder" != "$$" ]; then
      if ! kill -0 "$lk_holder" 2>/dev/null; then
        rm -f "$LOCK" 2>/dev/null || true
        sleep_ms 100
        continue
      fi
    fi
    sleep_ms $(( 1000 + $(rand 500) ))
  done
}

register_with_lock() {
  if device_valid; then
    return 0
  fi
  await_register_turn
  if device_valid; then
    release_lock
    return 0
  fi
  register_network
  rwl_rc=$?
  release_lock
  return $rwl_rc
}

replace_device() {
  rp_backup=""
  if [ -f "$DEVFILE" ]; then
    rp_backup=$(cat "$DEVFILE" 2>/dev/null || true)
  fi
  rm -f "$DEVFILE" 2>/dev/null || true
  if register_with_lock; then
    return 0
  fi
  if [ -n "$rp_backup" ]; then
    rp_tmp="$DEVFILE.tmp.$$"
    if ( umask 077; printf '%s\n' "$rp_backup" > "$rp_tmp" ) 2>/dev/null && mv -f "$rp_tmp" "$DEVFILE" 2>/dev/null; then
      :
    else
      rm -f "$rp_tmp" 2>/dev/null || true
    fi
  fi
  return 1
}

egress_once() {
  eg_port=$PORT
  for eg_url in "https://icanhazip.com" "https://ifconfig.me/ip" "https://checkip.amazonaws.com"; do
    eg_out=$(curl -s --max-time 8 --socks5-hostname "127.0.0.1:$eg_port" "$eg_url" 2>/dev/null || true)
    eg_ip=$(printf '%s' "$eg_out" | tr -d ' \t\r\n')
    [ -n "$eg_ip" ] || continue
    if printf '%s' "$eg_ip" | grep -Eq '^[0-9a-fA-F:.]+$'; then
      printf '%s\n' "$eg_ip" | tr 'A-F' 'a-f'
      return 0
    fi
  done
  return 1
}

egress() {
  ew_until=$(( $(now_ms) + 20000 ))
  while :; do
    ew_ip=$(egress_once || true)
    if [ -n "$ew_ip" ]; then
      printf '%s\n' "$ew_ip"
      return 0
    fi
    if [ "$(now_ms)" -ge "$ew_until" ]; then
      return 1
    fi
    sleep_ms 1500
  done
}

hop() {
  h_attempt=$1
  h_reached=$2
  stop_tunnel
  h_have=0
  if device_valid; then
    h_have=1
  fi
  h_done=0
  if [ "$h_attempt" = 2 ] && [ "$h_have" = 1 ]; then
    h_token=$(field "$DEVFILE" token)
    h_devid=$(field "$DEVFILE" deviceId)
    if [ -n "$h_token" ] && [ -n "$h_devid" ]; then
      if refresh_key; then
        h_done=1
      fi
    fi
    if [ "$h_done" = 0 ] && [ -z "$h_token" ]; then
      if [ "$(now_ms)" -ge "$(reg_blocked_until)" ]; then
        if replace_device; then
          h_done=1
        else
          log "could not gain a device token; keeping the saved device"
        fi
      fi
    fi
  fi
  if [ "$h_done" = 0 ] && [ "$h_attempt" -ge 3 ] && [ "$h_reached" = 0 ] && [ "$h_have" = 1 ]; then
    if [ "$(now_ms)" -lt "$(reg_blocked_until)" ]; then
      log "registration is rate limited; keeping the saved device"
      return 1
    fi
    if replace_device; then
      h_done=1
    else
      log "could not replace the device; keeping the saved device"
    fi
  fi
  if [ "$h_done" = 0 ]; then
    if device_valid; then
      :
    else
      if ! register_with_lock; then
        return 1
      fi
    fi
  fi
  start_tunnel
}

if ! command -v openssl >/dev/null 2>&1; then
  log "openssl missing"
  exit 1
fi
if [ ! -x "$BIN" ]; then
  log "tunnel client missing: $BIN"
  exit 1
fi
SLOT=$(find_slot) || { log "no tunnel slot listens on 127.0.0.1:$PORT"; exit 1; }
case "$SLOT" in
  ''|*[!0-9]*)
    log "invalid slot for 127.0.0.1:$PORT"
    exit 1
    ;;
esac
DEVFILE="$DIR/device-$SLOT.txt"

trap 'release_lock' EXIT INT TERM HUP

before=$(egress_once || true)
if [ -z "$before" ]; then
  before="$BURNED"
fi
if [ -n "$BURNED" ]; then
  burned_add "$(net_key "$BURNED")"
fi
reached=0
broken=0
attempt=1
while [ "$attempt" -le "$WARP_HOPS_MAX" ]; do
  case "$attempt" in
    1) how="new session" ;;
    2) how="rotated keys" ;;
    *) how="restart/reg" ;;
  esac
  log "hopping ($how, try $attempt/$WARP_HOPS_MAX, egress was ${before:-unknown})"
  if ! hop "$attempt" "$reached"; then
    break
  fi
  after=$(egress || true)
  if [ -z "$after" ]; then
    broken=1
    log "the new connection did not come up"
    attempt=$((attempt + 1))
    continue
  fi
  reached=1
  broken=0
  if [ "$after" = "$before" ]; then
    log "the egress did not move"
    attempt=$((attempt + 1))
    continue
  fi
  if [ "$attempt" -lt "$WARP_HOPS_MAX" ]; then
    if [ -n "$BURNED" ] && [ "$after" = "$BURNED" ]; then
      log "landed on the burned network"
      attempt=$((attempt + 1))
      continue
    fi
    key=$(net_key "$after")
    if [ -n "$key" ] && burned_has "$key"; then
      log "landed on a network that is already out of quota ($key); hopping again"
      attempt=$((attempt + 1))
      continue
    fi
  fi
  log "rotated: ${before:-unknown} -> $after"
  exit 0
done
if [ "$broken" = 1 ]; then
  stop_tunnel
  log "the tunnel was closed again because it was not passing any traffic"
fi
exit 1
EOF
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  chmod 755 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$path" 2>/dev/null || { rm -f "$tmp"; return 1; }
  return 0
}

# Starts the background top-up launcher, detached from the install process.
warp_spawn_topup() {
  local path
  path="$WARP_DIR/topup.sh"
  [ -x "$path" ] || return 0
  if have nohup; then
    nohup "$path" >/dev/null 2>&1 < /dev/null &
  else
    "$path" >/dev/null 2>&1 < /dev/null &
  fi
  return 0
}

# Writes ~/.gretong/proxies.txt from the live local tunnels. An existing file
# the user made by hand is left alone.
write_proxies_file() {
  local tmp slot conf port had
  had=0
  if [ -s "$PROXIES_FILE" ]; then
    if ! head -1 "$PROXIES_FILE" 2>/dev/null | grep -Fqx "$PROXIES_MARK"; then
      return 1
    fi
    had=1
  fi
  tmp="$PROXIES_FILE.tmp.$$"
  (
    umask 077
    {
      printf '%s\n' "$PROXIES_MARK"
      slot=1
      while [ "$slot" -le "$WARP_SLOTS" ]; do
        conf="$WARP_DIR/proxy-$slot.conf"
        if [ -f "$conf" ]; then
          port=$(warp_conf_port "$conf")
          if [ -n "$port" ] && port_open "$port"; then
            printf 'socks5h://127.0.0.1:%s\n' "$port"
          fi
        fi
        slot=$((slot + 1))
      done
    } > "$tmp"
  ) || { rm -f "$tmp"; return 1; }
  if ! mv -f "$tmp" "$PROXIES_FILE"; then
    rm -f "$tmp"
    return 1
  fi
  if [ "$had" = 1 ]; then
    touch "$PROXIES_FILE" 2>/dev/null || true
  fi
  return 0
}

# Provisions local exit routes at install time so farming works on a fresh machine.
provision_proxies() {
  ROUTES_STATUS=""
  WARP_RATE_LIMITED=0
  if [ "${GRETONG_NO_PROXIES:-0}" = 1 ]; then
    ROUTES_STATUS="skipped"
    return 0
  fi
  if ! have openssl; then
    ROUTES_STATUS="unavailable (openssl missing)"
    warn "openssl is missing; local exit routes were not installed"
    return 0
  fi
  if ! OPENSSL_BIN=$(openssl_bin); then
    ROUTES_STATUS="unavailable (openssl lacks X25519)"
    warn "openssl has no X25519 support (macOS /usr/bin/openssl is LibreSSL); install OpenSSL 3+ (brew install openssl) and re-run the installer; local exit routes were not installed"
    return 0
  fi
  say "Provisioning $WARP_SLOTS local exit routes..."
  if ! warp_install; then
    ROUTES_STATUS="unavailable"
    return 0
  fi
  local slot ok skipped port
  ok=0
  skipped=0
  slot=1
  while [ "$slot" -le "$WARP_SLOTS" ]; do
    if [ "$WARP_RATE_LIMITED" = 1 ] && [ ! -f "$WARP_DIR/device-$slot.txt" ]; then
      skipped=$((skipped + 1))
    elif warp_start_slot "$slot"; then
      ok=$((ok + 1))
      port=$(warp_conf_port "$WARP_DIR/proxy-$slot.conf" 2>/dev/null || true)
      say "  exit route $slot/$WARP_SLOTS: up on 127.0.0.1:$port"
    else
      say "  exit route $slot/$WARP_SLOTS: unavailable"
      if [ "$WARP_RATE_LIMITED" = 1 ] && [ ! -f "$WARP_DIR/device-$slot.txt" ]; then
        skipped=$((skipped + 1))
      fi
    fi
    slot=$((slot + 1))
  done
  if [ "$skipped" -gt 0 ]; then
    say "  $skipped local exit route(s) skipped after Cloudflare rate limit (HTTP 429)"
  fi
  warp_write_up
  warp_write_topup || true
  warp_write_rotate || true
  if [ "$ok" = 0 ]; then
    if [ "$WARP_RATE_LIMITED" = 1 ]; then
      ROUTES_STATUS="unavailable (Cloudflare rate limit HTTP 429; adding routes automatically)"
      warn "Cloudflare is rate limiting new exit routes from this network; gretong adds them automatically in the background"
    else
      ROUTES_STATUS="none (direct connection)"
      warn "no local exit route could be started; farming will use a direct connection"
    fi
    warp_spawn_topup
    return 0
  fi
  if write_proxies_file; then
    if [ "$skipped" -gt 0 ]; then
      ROUTES_STATUS="$ok local tunnels ($skipped pending, added automatically)"
    else
      ROUTES_STATUS="$ok local tunnels"
    fi
  else
    ROUTES_STATUS="$ok local tunnels (kept existing $(display "$PROXIES_FILE"))"
  fi
  if [ "$ok" -lt "$WARP_SLOTS" ]; then
    warp_spawn_topup
  fi
}

check_download() {
  DOWNLOAD_OK=0
  local code path
  case "$BASE" in
    file://*)
      path="${BASE#file://}/$ASSET"
      if [ -f "$path" ]; then
        DOWNLOAD_OK=1
        DOWNLOAD_STATUS="available (local)"
      else
        DOWNLOAD_STATUS="not available (local)"
      fi
      ;;
    *)
      if have curl; then
        code=$(curl -sIL -o /dev/null -w '%{http_code}' "$BASE/$ASSET" 2>/dev/null || true)
        case "$code" in
          200) DOWNLOAD_OK=1; DOWNLOAD_STATUS="available (200)" ;;
          000|"") DOWNLOAD_STATUS="unreachable" ;;
          *) DOWNLOAD_STATUS="not available (HTTP $code)" ;;
        esac
      elif have wget; then
        if wget --spider -q "$BASE/$ASSET" >/dev/null 2>&1; then
          DOWNLOAD_OK=1
          DOWNLOAD_STATUS="available"
        else
          DOWNLOAD_STATUS="not available"
        fi
      else
        DOWNLOAD_STATUS="unknown (curl or wget required)"
      fi
      ;;
  esac
}

print_summary() {
  printf '\n'
  printf '%sgretong installer%s\n' "$B" "$RESET"
  printf '\n'
  row "Machine" "$MACHINE"
  row "Asset" "$ASSET"
  row "Release" "$RELEASE"
  if [ -n "$CHECKSUM" ]; then row "Checksum" "$CHECKSUM"; fi
  if [ -n "$FORMAT" ]; then row "Format" "$FORMAT"; fi
  if [ -n "$DOWNLOAD_STATUS" ]; then row "Download" "$DOWNLOAD_STATUS"; fi
  row "Install" "$(display "$TARGET")"
  row "PATH" "$PATH_STATUS"
  if [ -n "$ROUTES_STATUS" ]; then row "Routes" "$ROUTES_STATUS"; fi
  row "Service" "$SERVICE_STATUS"
  if [ -n "$AUTOSTART_STATUS" ]; then row "Autostart" "$AUTOSTART_STATUS"; fi
  if [ -n "$VERSION_LINE" ]; then row "Version" "$VERSION_LINE"; fi
  printf '\n'
}

print_done() {
  case "$PATH_STATUS" in
    added*|already\ in*)
      if [ -n "$PATH_RC" ]; then
        printf 'Done. Open a new terminal or run: . %s\n' "$(display "$PATH_RC")"
      else
        printf 'Done. Open a new terminal.\n'
      fi
      ;;
    *) printf 'Done.\n' ;;
  esac
}

cleanup() {
  if [ -n "${TMP:-}" ] && [ -d "$TMP" ]; then
    rm -rf "$TMP"
  fi
}

main() {
  parse_args "$@"
  if [ "$MODE" = help ]; then
    usage
    exit 0
  fi
  detect_platform
  set_base

  if [ "$MODE" = check ] || [ "$MODE" = dry-run ]; then
    READ_ONLY=1
    ROUTES_STATUS="would provision $WARP_SLOTS local tunnels"
    check_service
    autostart_plan
    path_plan
    if [ "$MODE" = check ]; then
      check_download
    else
      DOWNLOAD_STATUS="would download $BASE/$ASSET"
    fi
    print_summary
    printf 'No changes made.\n'
    if [ "$MODE" = check ] && [ "$DOWNLOAD_OK" != 1 ]; then
      exit 1
    fi
    exit 0
  fi

  TMP=$(mktemp -d "${TMPDIR:-/tmp}/gretong.XXXXXX") || die "could not create a temporary directory"
  if [ "$MODE" = provision ]; then
    provision_proxies
    printf 'Routes: %s\n' "${ROUTES_STATUS:-unknown}"
    exit 0
  fi
  local file
  file="$TMP/$ASSET"

  printf 'Downloading %s (%s)...\n' "$ASSET" "$RELEASE"
  if ! download "$BASE/$ASSET" "$file"; then
    die "could not download $ASSET.
Manual download: https://github.com/$REPO/releases/latest
Asset: $ASSET"
  fi
  if ! download "$BASE/SHA256SUMS" "$TMP/SHA256SUMS"; then
    die "could not download SHA256SUMS.
Manual download: https://github.com/$REPO/releases/latest"
  fi

  verify_checksum "$file" "$TMP/SHA256SUMS"
  if ! tar -xzf "$file" -C "$TMP" 2>/dev/null; then
    die "could not extract $ASSET"
  fi
  if [ ! -f "$TMP/$BIN_IN_ARCHIVE" ]; then
    die "the archive does not contain $BIN_IN_ARCHIVE"
  fi
  check_format "$TMP/$BIN_IN_ARCHIVE"
  check_service
  stop_service
  install_binary "$TMP/$BIN_IN_ARCHIVE"
  prepare_store
  provision_proxies
  start_service
  autostart_install
  add_path

  print_summary
  print_done
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

main "$@"
