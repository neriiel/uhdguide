# UHD 620 on macOS 27.2 (Golden Gate)

This is the EFI and set of scripts I used to get Intel UHD 620 Metal acceleration working without the black-box glitches on macOS 27.2 (`26B123`) using NullMoth Liberator. Tested on a Dell Inspiron 7570 (i7-8550U, 8 GB RAM), and it should work on other Kaby Lake UHD 620 or UHD 630 setups too if you adjust your framebuffer properties.

## What's in here

- `EFI/` - Working OpenCore EFI
- `scripts/` - Scripts to patch the KBL drivers, install the one-queue fix, and patch the Finder crash
- `src/kbl-onequeue/` - Prebuilt `kbl_onequeue.dylib`, its Objective-C source, and a quick Metal test

## Do all this with an agent

If you'd rather have a coding agent (Antigravity, Claude Code, Codex, etc.) handle the patching for you from macOS 15/26, paste this prompt:

```text
Clone https://github.com/neriiel/uhdguide.git and read its README.md. I'm currently booted into macOS 15/26 and want you to patch my mounted macOS 27 (Golden Gate) installation for Intel UHD 620 Metal acceleration without black-box glitches.

1. Find the mounted macOS 27 System and Data volumes and NullMoth Liberator's `ggmacho` binary. Confirm those paths with me before modifying anything, and never touch the currently booted `/` volume.
2. Run `bash scripts/01-patch-kbl-driver.sh --check` and then `sudo bash scripts/01-patch-kbl-driver.sh --apply` with the right `--sys` path.
3. Run `bash scripts/02-install-onequeue.sh --check` and then `sudo bash scripts/02-install-onequeue.sh --apply` with the right `--sys`, `--data`, and `--ggmacho` flags.
4. Ask me if I also want the optional tweaks from the README (patching the Finder crash in `a2xhost-mac`, disabling Spotlight `mds` on macOS 27, and removing the `rbcpu` plists to use GPU RenderBox).
5. Verify everything succeeded and let me know when it's safe to reboot into macOS 27.
```

## Steps

This guide assumes you already have macOS 15/26 running.

Run these offline from macOS 26 (Tahoe) with your macOS 27 volumes mounted. If your volume isn't named `/Volumes/macOS 27`, pass `--sys "/Volumes/YourName"` (and `--data` if needed).

1. **Clone this repo**

   ```bash
   git clone https://github.com/neriiel/uhdguide.git
   cd uhdguide
   ```

2. **Patch the KBL drivers (`x86_64h` to `x86_64`)**

   ```bash
   bash scripts/01-patch-kbl-driver.sh --check
   sudo bash scripts/01-patch-kbl-driver.sh --apply
   ```

3. **Fix the black box glitches (`kbl_onequeue` + `CA_DISABLE_DIRTY_REGIONS=1`)**

   ```bash
   bash scripts/02-install-onequeue.sh --check
   sudo bash scripts/02-install-onequeue.sh --apply --ggmacho /path/to/v3-kit/driver_apple/ggmacho
   ```

   This drops in `kbl_onequeue.dylib`, sets `CA_DISABLE_DIRTY_REGIONS=1` for WindowServer, and links the dylib into `AppleIntelKBLGraphicsMTLDriver` using Liberator's `ggmacho`.

## Extra stuff (optional)

Patch the Finder crash in `a2xhost-mac`:

```bash
python3 scripts/03-patch-a2xhost-finder.py /path/to/a2xhost-mac.unsigned a2xhost-mac.patched.unsigned
codesign -f -s - -i .a2xhost-mac \
  --entitlements /path/to/a2xhost-standalone.entitlements.plist \
  a2xhost-mac.patched.unsigned
```

Disable Spotlight `mds` on macOS 27 if it keeps maxing out CPU:

```bash
sudo launchctl disable system/com.apple.metadata.mds
sudo launchctl bootout system /System/Library/LaunchDaemons/com.apple.metadata.mds.plist
```

Use GPU RenderBox instead of CPU by deleting `/Library/NullMoth/LaunchDaemons/com.nullmoth.rbcpu.daemon.plist` and `/Library/NullMoth/LaunchAgents/com.nullmoth.rbcpu.agent.plist`.

## Reverting

```bash
sudo bash scripts/02-install-onequeue.sh --revert
sudo bash scripts/01-patch-kbl-driver.sh --revert
```

## Building the dylib yourself

If you want to rebuild `kbl_onequeue.dylib` from source instead of using the prebuilt one:

```bash
clang -arch x86_64 -march=x86-64 -dynamiclib -O2 -Wall -Wextra \
  -install_name /Library/NullMoth/lib/kbl_onequeue.dylib \
  -framework Metal -framework Foundation -framework IOSurface -framework CoreFoundation -lobjc \
  -o src/kbl-onequeue/kbl_onequeue.dylib src/kbl-onequeue/kbl_onequeue.m
codesign -f -s - src/kbl-onequeue/kbl_onequeue.dylib
```

## What doesn't work well

- USB 3.0 can be broken out of the box on Sunrise Point-LP (fixable with an experimental kext, e.g. `SPTLPUSB3Fix.kext` included in `EFI/OC/Kexts`).
- Overall performance is noticeably slower than macOS 26 (especially window dragging and `arm64e` apps running through `a2xhost-mac`).
- Right-clicking icons on the Dock can freeze the Dock.
