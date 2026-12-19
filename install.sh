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
CHECKSUM=""
FORMAT=""
VERSION_LINE=""
DOWNLOAD_STATUS=""
DOWNLOAD_OK=0
READ_ONLY=0
ROUTES_STATUS=""
WP_PRIV=""
WP_PUB=""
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

usage() {
  cat <<EOF
gretong installer

Usage:
  sh install.sh [options]

Options:
  --tag <tag>    Install a specific release (for example v1.0.0)
  --check        Report what would happen; no changes, no download
  --dry-run      Print the install plan; no changes, no download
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
  if ! openssl genpkey -algorithm X25519 -outform DER -out "$der" 2>/dev/null; then
    return 1
  fi
  tail -c 32 "$der" > "$TMP/warp-priv.bin" 2>/dev/null || return 1
  if ! openssl pkey -inform DER -in "$der" -pubout -outform DER -out "$pub" 2>/dev/null; then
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

# Registers one anonymous free tunnel device unless this slot already has one.
warp_register() {
  local slot dev resp code attempt wait tos body peer v4 v6 max_attempts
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
      peer=$(tr ',' '\n' < "$resp" | grep -m1 '"public_key":"' | sed 's/.*"public_key":"\([^"]*\)".*/\1/')
      v4=$(tr ',' '\n' < "$resp" | grep -m1 '"addresses"' | sed 's/.*"v4":"\([^"]*\)".*/\1/')
      v6=$(tr ',' '\n' < "$resp" | awk '/"addresses"/{ getline; print; exit }' | sed 's/.*"v6":"\([^"]*\)".*/\1/')
      if [ -n "$peer" ] && [ -n "$v4" ]; then
        (
          umask 077
          {
            printf 'priv=%s\n' "$WP_PRIV"
            printf 'peer=%s\n' "$peer"
            printf 'v4=%s\n' "$v4"
            printf 'v6=%s\n' "$v6"
          } > "$dev"
        )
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
  return 1
}

# Writes one wireproxy config for a slot, binding its SOCKS5 listener on loopback.
warp_write_conf() {
  local slot port dev conf priv peer v4 v6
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
      printf 'Endpoint = engage.cloudflareclient.com:2408\n'
      printf 'PersistentKeepalive = 25\n'
      printf '\n'
      printf '[Socks5]\n'
      printf 'BindAddress = 127.0.0.1:%s\n' "$port"
    } > "$conf"
  )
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
  if [ "$ok" = 0 ]; then
    if [ "$WARP_RATE_LIMITED" = 1 ]; then
      ROUTES_STATUS="unavailable (Cloudflare rate limit HTTP 429)"
      warn "Cloudflare is rate limiting new exit routes from this network; run the installer again later to add them"
    else
      ROUTES_STATUS="none (direct connection)"
      warn "no local exit route could be started; farming will use a direct connection"
    fi
    return 0
  fi
  warp_write_up
  if write_proxies_file; then
    if [ "$skipped" -gt 0 ]; then
      ROUTES_STATUS="$ok local tunnels ($skipped skipped: rate limited)"
    else
      ROUTES_STATUS="$ok local tunnels"
    fi
  else
    ROUTES_STATUS="$ok local tunnels (kept existing $(display "$PROXIES_FILE"))"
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
  add_path

  print_summary
  print_done
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

main "$@"
