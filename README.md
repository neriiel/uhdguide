# UHD 620 on macOS 27.2 (Golden Gate)

This is the EFI and set of scripts I used to get Intel UHD 620 Metal acceleration working without the black-box glitches on macOS 27.2 (`26B123`) using NullMoth Liberator. Tested on a Dell Inspiron 7570 (i7-8550U, 8 GB RAM), and it should work on other Kaby Lake UHD 620 or UHD 630 setups too if you adjust your framebuffer properties.

Before booting, make sure you generate your own `Mac17,3` SMBIOS values (`SystemSerialNumber`, `MLB`, `SystemUUID`, and `ROM`) with [GenSMBIOS](https://github.com/corpnewt/GenSMBIOS) and put them into `EFI/OC/config.plist`. Everything personal in the included config has been blanked out.

## What's in here

- `EFI/` - Working OpenCore EFI (with scrubbed SMBIOS placeholders)
- `scripts/` - Scripts to patch the KBL drivers, install the one-queue fix, and patch the Finder crash
- `src/kbl-onequeue/` - Prebuilt `kbl_onequeue.dylib`, its Objective-C source, and a quick Metal test

## Steps

Run these offline from macOS 26 (Tahoe) with your macOS 27 volumes mounted. They work on both internal and external SSDs. If your volume isn't named `/Volumes/macOS 27`, pass `--sys "/Volumes/YourName"` (and `--data` if needed).

1. **EFI**

   Copy `EFI/` to your macOS 27 EFI partition and fill in your SMBIOS inside `EFI/OC/config.plist`. `SPTLPUSB3Fix.kext` (spoofs `5917` to `5916` plus the USB 3.0 fix) and `igfxframe=0x59160000` are already configured for UHD 620. If you're on UHD 630, change `AAPL,ig-platform-id` and `device-id` to match your GPU.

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

Patch the Finder `.dmg` copy crash in `a2xhost-mac`:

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

Fix the "Unknown" CPU name in About This Mac:

```bash
printf 'Mac17,3|Intel Core i7-8550U|0x8086\n' | sudo tee /Library/NullMoth/a2x/identity
```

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
