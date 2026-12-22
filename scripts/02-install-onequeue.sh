#!/bin/bash
# 02-install-onequeue.sh - Install, check, or revert kbl_onequeue.dylib v3 +
# QuartzCore full-frame WindowServer env override for Intel Kaby Lake
# (AppleIntelKBLGraphicsMTLDriver) on macOS 27.x Golden Gate.
#
# Works on both internal and external SSDs (must be run offline against mounted
# macOS 27 System and Data volumes, e.g., from macOS 26 Tahoe).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="--check"
SYS="${SYS:-/Volumes/macOS 27}"
DATA=""
GGMACHO="${GGMACHO:-}"
BACKUP_DIR="${BACKUP_DIR:-$REPO_DIR/backups/kbl-onequeue}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--check|--apply|--revert] [options]

Options:
  --check                 Inspect target volumes and source artifacts (default)
  --apply                 Install kbl_onequeue.dylib and patch WindowServer env (requires sudo)
  --revert                Restore backed-up driver, ws-gate.sh, and a2x/env (requires sudo)
  --sys <path>            Mounted macOS 27 system volume (default: \$SYS or "/Volumes/macOS 27")
  --data <path>           Mounted macOS 27 Data volume (default: "<sys> - Data")
  --ggmacho <path>        Path to Liberator's ggmacho binary (auto-detected if omitted)
  --backup-dir <path>     Backup directory (default: <repo>/backups/kbl-onequeue)
  -h, --help              Show this help message

Examples:
  bash scripts/$(basename "$0") --check
  sudo bash scripts/$(basename "$0") --apply --ggmacho /path/to/v3-kit/driver_apple/ggmacho
  sudo bash scripts/$(basename "$0") --revert
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check|--apply|--revert)
      MODE="$1"
      shift
      ;;
    --sys)
      [[ $# -ge 2 ]] || { echo "ERROR: --sys requires a path." >&2; exit 1; }
      SYS="$2"
      shift 2
      ;;
    --data)
      [[ $# -ge 2 ]] || { echo "ERROR: --data requires a path." >&2; exit 1; }
      DATA="$2"
      shift 2
      ;;
    --ggmacho)
      [[ $# -ge 2 ]] || { echo "ERROR: --ggmacho requires a path." >&2; exit 1; }
      GGMACHO="$2"
      shift 2
      ;;
    --backup-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --backup-dir requires a path." >&2; exit 1; }
      BACKUP_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument '$1'. Use --help for usage." >&2
      exit 1
      ;;
  esac
done

DATA="${DATA:-${SYS} - Data}"
SRC_DYLIB="$REPO_DIR/src/kbl-onequeue/kbl_onequeue.dylib"
BACKUP_BIN="$BACKUP_DIR/AppleIntelKBLGraphicsMTLDriver.pre-onequeue"
BACKUP_WSGATE="$BACKUP_DIR/ws-gate.sh.pre-ca-env"
BACKUP_A2XENV="$BACKUP_DIR/a2x-env.pre-ca-env"

KBL_BIN="$SYS/System/Library/Extensions/AppleIntelKBLGraphicsMTLDriver.bundle/Contents/MacOS/AppleIntelKBLGraphicsMTLDriver"
INSTALL_DYLIB_REL="/Library/NullMoth/lib/kbl_onequeue.dylib"
DST_DYLIB="$DATA$INSTALL_DYLIB_REL"
DST_RINGSYNC="$DATA/Library/NullMoth/kbl-ringsync"
DST_A2XENV="$DATA/Library/NullMoth/a2x/env"
DST_WSGATE="$DATA/Library/NullMoth/bringup/ws-gate.sh"

CA_ENV_LINE='start_windowserver() { export CA_DISABLE_DIRTY_REGIONS=1; exec "$WS" "$@"; } # kbl-ca-env'

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo "==> $*"; }

resolve_ggmacho() {
  if [[ -n "$GGMACHO" ]]; then
    [[ -x "$GGMACHO" ]] || die "Specified --ggmacho is not executable: $GGMACHO"
    return 0
  fi

  local candidate
  if candidate="$(command -v ggmacho 2>/dev/null || true)" && [[ -n "$candidate" && -x "$candidate" ]]; then
    GGMACHO="$candidate"
    return 0
  fi

  for candidate in \
    "/Volumes/Shared/gg-root/v3-kit/driver_apple/ggmacho" \
    "$HOME/gg-root/v3-kit/driver_apple/ggmacho"; do
    if [[ -x "$candidate" ]]; then
      GGMACHO="$candidate"
      return 0
    fi
  done

  die "Could not find executable 'ggmacho'. Pass --ggmacho /path/to/v3-kit/driver_apple/ggmacho (from NullMoth Liberator)."
}

get_cpusubtype() {
  /usr/bin/otool -h "$1" 2>/dev/null | awk 'NR==4 {print $3}'
}

get_header_pad() {
  /usr/bin/python3 - "$1" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    data = f.read(16384)
magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, res = struct.unpack_from("<IIIIIIII", data, 0)
off = 32
min_sect = 1 << 60
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack_from("<II", data, off)
    if cmd == 0x19:
        for s in range(struct.unpack_from("<I", data, off + 64)[0]):
            so = off + 72 + s * 80
            soff = struct.unpack_from("<I", data, so + 48)[0]
            if 0 < soff < min_sect:
                min_sect = soff
    off += cmdsize
print(min_sect - (32 + sizeofcmds))
PY
}

verify_target_safety() {
  [ -d "$SYS" ] || die "Expected mounted system volume at $SYS"
  [ -d "$DATA" ] || die "Expected mounted data volume at $DATA"

  local real_sys real_data
  real_sys="$(cd "$SYS" && pwd -P)"
  real_data="$(cd "$DATA" && pwd -P)"
  [ "$real_sys" != "/" ] || die "Refusing to operate on the currently booted root volume /."
  [ "$real_data" != "/" ] || die "Refusing to operate on the currently booted root volume /."

  [ -f "$KBL_BIN" ] || die "Missing KBL Metal driver binary at $KBL_BIN"
  [ -f "$DST_WSGATE" ] || die "Missing ws-gate.sh at $DST_WSGATE"

  local ver_plist="$SYS/System/Library/CoreServices/SystemVersion.plist"
  [ -f "$ver_plist" ] || die "Missing $ver_plist"
  local prod_ver
  prod_ver=$(/usr/libexec/PlistBuddy -c "Print :ProductVersion" "$ver_plist" 2>/dev/null || true)
  case "$prod_ver" in
    27.*) ;;
    *) die "Refusing: $SYS ProductVersion is '$prod_ver' (expected 27.x)" ;;
  esac

  local vol dev_node parent_store phys_disk media_name is_internal
  for vol in "$SYS" "$DATA"; do
    dev_node=$(/usr/sbin/diskutil info -plist "$vol" 2>/dev/null | /usr/bin/plutil -extract DeviceIdentifier raw - 2>/dev/null || true)
    [ -n "$dev_node" ] || die "Could not determine DeviceIdentifier for $vol"
    parent_store=$(/usr/sbin/diskutil info -plist "$dev_node" 2>/dev/null | /usr/bin/plutil -extract APFSPhysicalStores.0.APFSPhysicalStore raw - 2>/dev/null || true)
    [ -n "$parent_store" ] || die "Could not determine APFSPhysicalStore for $vol ($dev_node)"
    phys_disk=$(/usr/sbin/diskutil info -plist "$parent_store" 2>/dev/null | /usr/bin/plutil -extract ParentWholeDisk raw - 2>/dev/null || true)
    [ -n "$phys_disk" ] || die "Could not determine ParentWholeDisk for $parent_store"
    media_name=$(/usr/sbin/diskutil info -plist "$phys_disk" 2>/dev/null | /usr/bin/plutil -extract MediaName raw - 2>/dev/null || true)
    is_internal=$(/usr/sbin/diskutil info -plist "$phys_disk" 2>/dev/null | /usr/bin/plutil -extract Internal raw - 2>/dev/null || true)

    echo "  Verified $vol -> /dev/$dev_node -> /dev/$phys_disk ($media_name, Internal=$is_internal, macOS $prod_ver)"
  done
}

verify_sources() {
  [ -f "$SRC_DYLIB" ] || die "Missing built dylib: $SRC_DYLIB"
  resolve_ggmacho
  local sub
  sub=$(get_cpusubtype "$SRC_DYLIB")
  [ "$sub" = "3" ] || die "Expected $SRC_DYLIB cpusubtype 3 (x86_64), got '$sub'"
}

do_check() {
  say "Verifying target macOS 27.x volumes"
  verify_target_safety
  say "Checking source artifacts"
  verify_sources
  echo "  Source dylib: $SRC_DYLIB (cpusubtype 3 OK, $(stat -f %z "$SRC_DYLIB") bytes)"
  echo "  ggmacho:      $GGMACHO (OK)"

  local sub pad linked a2x_state wsgate_state
  sub=$(get_cpusubtype "$KBL_BIN")
  pad=$(get_header_pad "$KBL_BIN")
  if /usr/bin/otool -L "$KBL_BIN" | grep -qF "$INSTALL_DYLIB_REL"; then
    linked="YES"
  else
    linked="NO"
  fi
  if [ -f "$DST_A2XENV" ] && grep -q '^WindowServer CA_DISABLE_DIRTY_REGIONS=1$' "$DST_A2XENV"; then
    a2x_state="configured"
  elif [ -f "$DST_A2XENV" ]; then
    a2x_state="present (missing CA_DISABLE_*)"
  else
    a2x_state="not created yet"
  fi
  if grep -q '# kbl-ca-env' "$DST_WSGATE"; then
    wsgate_state="patched (# kbl-ca-env)"
  elif grep -q '^start_windowserver() { exec "\$WS" "\$@"; }$' "$DST_WSGATE"; then
    wsgate_state="stock (ready to patch)"
  else
    wsgate_state="UNEXPECTED format: $(grep -m1 '^start_windowserver' "$DST_WSGATE" || echo missing)"
  fi

  say "Target KBL Metal driver & WindowServer status"
  echo "  Binary:       $KBL_BIN"
  echo "  cpusubtype:   $sub"
  echo "  Header pad:   $pad bytes (need >= 72)"
  echo "  Linked dylib: $linked"
  echo "  Backup bin:   $([ -f "$BACKUP_BIN" ] && echo "present ($BACKUP_BIN)" || echo "not created yet")"
  echo "  Installed:    $([ -f "$DST_DYLIB" ] && echo "present ($(stat -f %z "$DST_DYLIB") bytes)" || echo "not installed")"
  echo "  Ringsync cfg: $([ -f "$DST_RINGSYNC" ] && echo "present ($(tr '\n' ' ' < "$DST_RINGSYNC"))" || echo "not installed")"
  echo "  a2x/env:      $a2x_state"
  echo "  ws-gate.sh:   $wsgate_state"
  echo "  Backup gate:  $([ -f "$BACKUP_WSGATE" ] && echo "present ($BACKUP_WSGATE)" || echo "not created yet")"
  say "Check completed cleanly (no changes made)."
}

update_a2x_env() {
  mkdir -p "$DATA/Library/NullMoth/a2x"
  if [ -f "$DST_A2XENV" ] && [ ! -f "$BACKUP_A2XENV" ]; then
    mkdir -p "$BACKUP_DIR"
    /bin/cp -p "$DST_A2XENV" "$BACKUP_A2XENV"
  fi
  local tmp_env="${DST_A2XENV}.kbl_tmp"
  {
    if [ -f "$DST_A2XENV" ]; then
      grep -vE '^WindowServer (CA_DISABLE_DIRTY_REGIONS|CA_DISABLE_PARTIAL_FLATTEN|CA_DISABLE_SOFT_DIRTY_REGION)=' "$DST_A2XENV" || true
    fi
    echo "WindowServer CA_DISABLE_DIRTY_REGIONS=1"
  } > "$tmp_env"
  chown root:wheel "$tmp_env"
  chmod 644 "$tmp_env"
  mv -f "$tmp_env" "$DST_A2XENV"
}

update_ws_gate() {
  if [ ! -f "$BACKUP_WSGATE" ]; then
    mkdir -p "$BACKUP_DIR"
    /bin/cp -p "$DST_WSGATE" "$BACKUP_WSGATE"
  fi
  local tmp_gate="${DST_WSGATE}.kbl_tmp"
  /usr/bin/python3 - "$DST_WSGATE" "$tmp_gate" "$CA_ENV_LINE" <<'PY'
import sys
src, dst, repl = sys.argv[1], sys.argv[2], sys.argv[3]
with open(src, "r") as f:
    lines = f.readlines()
found = False
out = []
for line in lines:
    if line.startswith("start_windowserver()"):
        out.append(repl + "\n")
        found = True
    else:
        out.append(line)
if not found:
    sys.stderr.write("ERROR: start_windowserver() not found in ws-gate.sh\n")
    sys.exit(1)
with open(dst, "w") as f:
    f.writelines(out)
PY
  /bin/bash -n "$tmp_gate" || { rm -f "$tmp_gate"; die "Modified ws-gate.sh failed bash -n syntax check"; }
  chown root:wheel "$tmp_gate"
  chmod 755 "$tmp_gate"
  mv -f "$tmp_gate" "$DST_WSGATE"
}

do_apply() {
  [ "$(id -u)" -eq 0 ] || die "--apply must be run with sudo"
  say "Verifying target macOS 27.x volumes"
  verify_target_safety
  say "Verifying source artifacts"
  verify_sources

  if mount | grep -F " on $SYS (" | grep -q 'read-only'; then
    say "Remounting $SYS read-write"
    /sbin/mount -uw "$SYS"
    if mount | grep -F " on $SYS (" | grep -q 'read-only'; then
      die "$SYS remained read-only"
    fi
  fi

  say "Installing $INSTALL_DYLIB_REL (v3) on $DATA"
  mkdir -p "$DATA/Library/NullMoth/lib"
  chown root:wheel "$DATA/Library/NullMoth" "$DATA/Library/NullMoth/lib"
  chmod 755 "$DATA/Library/NullMoth" "$DATA/Library/NullMoth/lib"
  /usr/bin/install -o root -g wheel -m 755 "$SRC_DYLIB" "$DST_DYLIB"

  say "Writing empty ringsync config (disabled; CA_DISABLE_DIRTY_REGIONS=1 alone prevents black boxes)"
  : > "$DST_RINGSYNC"
  chown root:wheel "$DST_RINGSYNC"
  chmod 644 "$DST_RINGSYNC"

  say "Clearing old diagnostic logs (/tmp/kbl-targets.log, /tmp/kbl-passes.log)"
  rm -f "$DATA/private/tmp/kbl-targets.log" "$DATA/private/tmp/kbl-passes.log"

  say "Configuring QuartzCore full-frame env overrides in $DST_A2XENV"
  update_a2x_env

  say "Configuring QuartzCore full-frame env overrides in $DST_WSGATE"
  update_ws_gate

  if [ ! -f "$BACKUP_BIN" ]; then
    say "Backing up original AppleIntelKBLGraphicsMTLDriver"
    mkdir -p "$BACKUP_DIR"
    /bin/cp -p "$KBL_BIN" "$BACKUP_BIN"
  fi

  if /usr/bin/otool -L "$KBL_BIN" | grep -qF "$INSTALL_DYLIB_REL"; then
    say "AppleIntelKBLGraphicsMTLDriver already links $INSTALL_DYLIB_REL (skipping addlc)"
  else
    local pad
    pad=$(get_header_pad "$KBL_BIN")
    [ "$pad" -ge 72 ] || die "Insufficient Mach-O header pad ($pad < 72 bytes)"

    say "Patching AppleIntelKBLGraphicsMTLDriver with ggmacho addlc"
    local tmp_bin="${KBL_BIN}.kbl_onequeue.tmp"
    rm -f "$tmp_bin"
    "$GGMACHO" addlc "$KBL_BIN" "$tmp_bin" "$INSTALL_DYLIB_REL"
    [ "$(get_cpusubtype "$tmp_bin")" = "3" ] || { rm -f "$tmp_bin"; die "Patched binary lost cpusubtype 3"; }
    /usr/bin/otool -L "$tmp_bin" | grep -qF "$INSTALL_DYLIB_REL" || { rm -f "$tmp_bin"; die "Patched binary missing LC_LOAD_DYLIB"; }
    /usr/bin/codesign -f -s - -i com.apple.AppleIntelKBLGraphicsMTLDriver "$tmp_bin"
    chown root:wheel "$tmp_bin"
    chmod 755 "$tmp_bin"
    mv -f "$tmp_bin" "$KBL_BIN"
  fi

  /bin/sync
  say "Verification summary"
  /usr/bin/otool -L "$KBL_BIN" | grep -F "$INSTALL_DYLIB_REL"
  ls -la "$DST_DYLIB" "$DST_RINGSYNC" "$DST_A2XENV" "$DST_WSGATE"
  echo "--- a2x/env ---"
  cat "$DST_A2XENV"
  echo "--- ws-gate.sh start_windowserver ---"
  grep -n '^start_windowserver' "$DST_WSGATE"
  say "DONE. Reboot into macOS 27 Golden Gate to test."
}

do_revert() {
  [ "$(id -u)" -eq 0 ] || die "--revert must be run with sudo"
  say "Verifying target macOS 27.x volumes"
  verify_target_safety

  if mount | grep -F " on $SYS (" | grep -q 'read-only'; then
    say "Remounting $SYS read-write"
    /sbin/mount -uw "$SYS"
    if mount | grep -F " on $SYS (" | grep -q 'read-only'; then
      die "$SYS remained read-only"
    fi
  fi

  if [ -f "$BACKUP_BIN" ]; then
    say "Restoring AppleIntelKBLGraphicsMTLDriver from backup"
    local tmp_bin="${KBL_BIN}.restore.tmp"
    /bin/cp -p "$BACKUP_BIN" "$tmp_bin"
    chown root:wheel "$tmp_bin"
    chmod 755 "$tmp_bin"
    mv -f "$tmp_bin" "$KBL_BIN"
  fi

  if [ -f "$BACKUP_WSGATE" ]; then
    say "Restoring ws-gate.sh from backup"
    local tmp_gate="${DST_WSGATE}.restore.tmp"
    /bin/cp -p "$BACKUP_WSGATE" "$tmp_gate"
    chown root:wheel "$tmp_gate"
    chmod 755 "$tmp_gate"
    mv -f "$tmp_gate" "$DST_WSGATE"
  fi

  if [ -f "$DST_A2XENV" ]; then
    say "Removing WindowServer CA_DISABLE_* entries from $DST_A2XENV"
    local tmp_env="${DST_A2XENV}.restore.tmp"
    grep -vE '^WindowServer (CA_DISABLE_DIRTY_REGIONS|CA_DISABLE_PARTIAL_FLATTEN|CA_DISABLE_SOFT_DIRTY_REGION)=' "$DST_A2XENV" > "$tmp_env" || true
    if [ -s "$tmp_env" ]; then
      chown root:wheel "$tmp_env"
      chmod 644 "$tmp_env"
      mv -f "$tmp_env" "$DST_A2XENV"
    else
      rm -f "$tmp_env" "$DST_A2XENV"
    fi
  fi

  say "Removing installed dylib and ringsync config"
  rm -f "$DST_DYLIB" "$DST_RINGSYNC" "$DATA/private/tmp/kbl-targets.log" "$DATA/private/tmp/kbl-passes.log"
  /bin/sync

  say "Verification summary"
  if /usr/bin/otool -L "$KBL_BIN" | grep -qF "$INSTALL_DYLIB_REL"; then
    die "Revert verification failed: $INSTALL_DYLIB_REL still linked!"
  fi
  echo "  Reverted cleanly (driver, ws-gate.sh, a2x/env, dylib, ringsync)."
  say "REVERT DONE."
}

case "$MODE" in
  --check)  do_check ;;
  --apply)  do_apply ;;
  --revert) do_revert ;;
esac
