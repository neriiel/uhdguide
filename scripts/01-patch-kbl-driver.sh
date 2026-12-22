#!/bin/bash
# 01-patch-kbl-driver.sh - Relabel the 3 Kaby Lake Intel userspace GPU binaries on a
# mounted macOS 27 volume from x86_64h (cpusubtype 8) to x86_64 (cpusubtype 3)
# and ad-hoc sign them so WindowServer / MTLCompilerService can dlopen() them.
#
# Works on both internal and external SSDs (must be run offline against a mounted
# macOS 27 volume, e.g., from macOS 26 Tahoe).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

MODE="--check"
SYS="${SYS:-/Volumes/macOS 27}"
BACKUP_DIR="${BACKUP_DIR:-$REPO_DIR/backups/kbl-driver}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--check|--apply|--revert] [options]

Options:
  --check                 Inspect target binaries without modifying anything (default)
  --apply                 Back up and patch x86_64h -> x86_64 (requires sudo)
  --revert                Restore original binaries from backup (requires sudo)
  --sys <path>            Mounted macOS 27 system volume (default: \$SYS or "/Volumes/macOS 27")
  --backup-dir <path>     Backup directory (default: <repo>/backups/kbl-driver)
  -h, --help              Show this help message

Examples:
  bash scripts/$(basename "$0") --check
  sudo bash scripts/$(basename "$0") --apply --sys "/Volumes/macOS 27"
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

TARGETS=(
  "$SYS/System/Library/Extensions/AppleIntelKBLGraphicsMTLDriver.bundle/Contents/MacOS/AppleIntelKBLGraphicsMTLDriver"
  "$SYS/System/Library/Extensions/AppleIntelGraphicsShared.bundle/Contents/MacOS/libMTLIGCCompilerPlugin.dylib"
  "$SYS/System/Library/Extensions/AppleIntelKBLGraphicsGLDriver.bundle/Contents/MacOS/AppleIntelKBLGraphicsGLDriver"
)

die() {
  echo "ERROR: $*" >&2
  exit 1
}

verify_target_volume() {
  [[ -d "$SYS" ]] || die "$SYS is not mounted."

  local real_sys
  real_sys="$(cd "$SYS" && pwd -P)"
  [[ "$real_sys" != "/" ]] || die "Refusing to operate on the currently booted root volume /."

  local ver_plist="$SYS/System/Library/CoreServices/SystemVersion.plist"
  [[ -f "$ver_plist" ]] || die "Missing $ver_plist."

  local prod_ver
  prod_ver="$(/usr/libexec/PlistBuddy -c 'Print :ProductVersion' "$ver_plist" 2>/dev/null || true)"
  [[ "$prod_ver" == 27.* ]] || die "Expected macOS 27.x at $SYS, got '$prod_ver'."

  python3 - "$SYS" <<'PY'
import plistlib, subprocess, sys

sys_path = sys.argv[1]

def diskutil_info(target):
    out = subprocess.check_output(["diskutil", "info", "-plist", target])
    return plistlib.loads(out)

vinfo = diskutil_info(sys_path)
dev_id = vinfo.get("DeviceIdentifier", "unknown")
parent_whole = vinfo.get("ParentWholeDisk")
phys_store = None

if parent_whole:
    try:
        apfs_out = subprocess.check_output(["diskutil", "apfs", "list", "-plist"])
        apfs = plistlib.loads(apfs_out)
        for c in apfs.get("Containers", []):
            if c.get("ContainerReference") == parent_whole:
                stores = c.get("PhysicalStores", [])
                if stores:
                    phys_store = stores[0].get("DeviceIdentifier")
                break
    except subprocess.CalledProcessError:
        pass

if phys_store:
    pinfo = diskutil_info(phys_store)
    whole_phys = pinfo.get("ParentWholeDisk") or phys_store
    winfo = diskutil_info(whole_phys)
else:
    whole_phys = parent_whole or dev_id
    winfo = diskutil_info(whole_phys)

media_name = winfo.get("MediaName", "unknown")
is_internal = winfo.get("Internal", "unknown")
kind = "internal" if is_internal is True else "external" if is_internal is False else f"Internal={is_internal}"
print(f"Target: {sys_path} -> /dev/{dev_id} -> /dev/{whole_phys} ({media_name}, {kind})")
PY

  echo "ProductVersion: $prod_ver"
}

inspect_macho() {
  python3 - "$1" <<'PY'
import struct, sys

path = sys.argv[1]
with open(path, "rb") as f:
    hdr = f.read(12)
if len(hdr) < 12:
    print("too-short")
    sys.exit(0)
magic, cputype, cpusubtype = struct.unpack("<III", hdr)
sub = cpusubtype & 0xFFFFFF
if magic != 0xFEEDFACF:
    print(f"not-thin-macho(0x{magic:08x})")
elif cputype != 0x01000007:
    print(f"not-x86_64(0x{cputype:08x})")
elif sub == 8:
    print("x86_64h")
elif sub == 3:
    print("x86_64")
else:
    print(f"unexpected-subtype({sub})")
PY
}

ensure_writable() {
  if mount | grep -F " on $SYS (" | grep -q "read-only"; then
    echo "Remounting $SYS read-write..."
    /sbin/mount -uw "$SYS"
  fi
  if mount | grep -F " on $SYS (" | grep -q "read-only"; then
    die "$SYS is still mounted read-only."
  fi
}

verify_target_volume

case "$MODE" in
  --check)
    echo ""
    for f in "${TARGETS[@]}"; do
      [[ -f "$f" ]] || die "Missing target file: $f"
      st="$(inspect_macho "$f")"
      echo "[$st] $f"
      file "$f"
    done
    echo ""
    echo "Check complete. No files were modified."
    ;;

  --apply)
    [[ "$(id -u)" -eq 0 ]] || die "Run with sudo: sudo bash $0 --apply"
    ensure_writable
    mkdir -p "$BACKUP_DIR"

    for f in "${TARGETS[@]}"; do
      [[ -f "$f" ]] || die "Missing target file: $f"
      base="$(basename "$f")"
      st="$(inspect_macho "$f")"
      if [[ "$st" == "x86_64" ]]; then
        echo "[skip] $base is already x86_64"
        continue
      fi
      [[ "$st" == "x86_64h" ]] || die "Unexpected Mach-O type '$st' for $f"

      bak="$BACKUP_DIR/$base.orig"
      if [[ ! -f "$bak" ]]; then
        cp -p "$f" "$bak"
        echo "Backed up $base -> $bak"
      fi

      chflags norestricted "$f" 2>/dev/null || true
      printf '\x03' | dd of="$f" bs=1 seek=8 count=1 conv=notrunc 2>/dev/null
      /usr/bin/codesign -f -s - "$f"
      xattr -d com.apple.quarantine "$f" 2>/dev/null || true

      new_st="$(inspect_macho "$f")"
      [[ "$new_st" == "x86_64" ]] || die "Patch verification failed for $f (got '$new_st')"
      /usr/bin/codesign -v "$f"
      echo "[patched] $base: x86_64h -> x86_64 (ad-hoc signed & verified)"
    done

    sync
    echo ""
    echo "Final status:"
    for f in "${TARGETS[@]}"; do
      file "$f"
    done
    echo "Done. Continue to scripts/02-install-onequeue.sh or reboot into macOS 27 to test."
    ;;

  --revert)
    [[ "$(id -u)" -eq 0 ]] || die "Run with sudo: sudo bash $0 --revert"
    [[ -d "$BACKUP_DIR" ]] || die "Backup directory not found: $BACKUP_DIR"
    ensure_writable

    for f in "${TARGETS[@]}"; do
      base="$(basename "$f")"
      bak="$BACKUP_DIR/$base.orig"
      if [[ -f "$bak" ]]; then
        chflags norestricted "$f" 2>/dev/null || true
        cp -p "$bak" "$f"
        echo "[reverted] $base"
      else
        echo "[skip] No backup found for $base at $bak"
      fi
    done

    sync
    echo ""
    echo "Restored status:"
    for f in "${TARGETS[@]}"; do
      [[ -f "$f" ]] && file "$f"
    done
    echo "Revert complete."
    ;;
esac
