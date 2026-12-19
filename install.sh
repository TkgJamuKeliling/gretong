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
STORE="${GRETONG_HOME:-$HOME/.gretong}/store"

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
