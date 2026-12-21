#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause
# NativeXe M1: install NXMTLDriver.bundle and point XeGfxAccel at it, then rebuild AuxKC.
#
# Run as root:
#   NX_OUT=/tmp/NativeXe-build sudo -E bash tools/nx/install-m1-plugin.sh
#
# Changes (all backed up to /Library/XeGfx/backup-m1-plugin-<ts>/):
#   - /Library/Extensions/XeGfxAccel.kext/Contents/Info.plist
#       MetalPluginName      -> ../../../Library/GPUBundles/NXMTLDriver
#       MetalPluginClassName -> NXDevice
#   - /Library/GPUBundles/NXMTLDriver.bundle
#   - AuxiliaryKernelExtensions.kc (rebuilt; takes effect after reboot)
#
# Rollback:
#   sudo NX_OUT=/tmp/NativeXe-build bash tools/nx/install-m1-plugin.sh --revert <backup-dir>
set -u
if [ "$(id -u)" != 0 ]; then echo "run with sudo: NX_OUT=... sudo -E bash $0 [--revert backup-dir]" >&2; exit 2; fi
R=$(cd "$(dirname "$0")/../.." && pwd)
NX_OUT=${NX_OUT:-$HOME/src/NativeXe-build}
BUNDLE_SRC="$NX_OUT/metal/NXMTLDriver.bundle"
EXT=/Library/Extensions; GB=/Library/GPUBundles; D=/Library/XeGfx
KC=/Library/KernelCollections/AuxiliaryKernelExtensions.kc
KB=/System/Library/KernelCollections/BootKernelExtensions.kc
KS=/System/Library/KernelCollections/SystemKernelExtensions.kc
KEXT="$EXT/XeGfxAccel.kext"
PLIST="$KEXT/Contents/Info.plist"
BUNDLE_DST="$GB/NXMTLDriver.bundle"
TS=$(date +%Y%m%d-%H%M%S)

rebuild_auxkc() {
  local bk=$1 new="$KC.new"
  rm -f "$new"
  local repos=(--repository "$EXT")
  [ -d /Library/Apple/System/Library/Extensions ] && repos+=(--repository /Library/Apple/System/Library/Extensions)
  local karg=(--allow-missing-kdk)
  [ -f /System/Library/Kernels/kernel ] && karg+=(--kernel /System/Library/Kernels/kernel)
  if ! kmutil create -n aux --volume-root / "${karg[@]}" -B "$KB" -S "$KS" "${repos[@]}" -A "$new" -z > "$bk/kmutil.log" 2>&1; then
    grep -iE 'error|unresolved|symbol|denied' "$bk/kmutil.log" | head -20
    echo "kmutil create failed; old AuxKC left in place (log $bk/kmutil.log)" >&2
    return 1
  fi
  local ins
  ins=$(kmutil inspect -a x86_64 -A "$new" 2>/dev/null) || { echo "cannot inspect new AuxKC" >&2; return 1; }
  printf '%s\n' "$ins" > "$bk/new-collection.txt"
  for b in org.watchthelight.XeGfx org.watchthelight.XeGfxAccel org.watchthelight.XeGfxAGDC org.watchthelight.XeGfxIntelFB; do
    printf '%s\n' "$ins" | grep -q "^$b[[:space:]]" || { echo "MISSING from new collection: $b" >&2; rm -f "$new"; return 1; }
  done
  cp -p "$KC" "$bk/AuxiliaryKernelExtensions.kc.before" 2>/dev/null || true
  mv -f "$new" "$KC"; chown root:wheel "$KC"; chmod 744 "$KC"
  /usr/sbin/kcditto >/dev/null 2>&1 || true
  return 0
}

if [ "${1:-}" = "--revert" ]; then
  BK=${2:-}
  [ -n "$BK" ] && [ -d "$BK" ] || { echo "usage: sudo bash $0 --revert /Library/XeGfx/backup-m1-plugin-<ts>" >&2; exit 2; }
  [ -f "$BK/XeGfxAccel.Info.plist" ] && cp -p "$BK/XeGfxAccel.Info.plist" "$PLIST"
  rm -rf "$BUNDLE_DST"
  codesign --force --deep --sign - "$KEXT" >/dev/null 2>&1 || true
  rebuild_auxkc "$BK" || exit 1
  echo "reverted; reboot, then re-arm with: sudo xegfx-arm.sh --no-ws"
  exit 0
fi

[ -d "$KEXT" ] || { echo "missing $KEXT" >&2; exit 1; }
[ -d "$BUNDLE_SRC" ] || { echo "missing $BUNDLE_SRC (build first with NX_OUT=$NX_OUT bash tests/build_m1.sh)" >&2; exit 1; }
BK="$D/backup-m1-plugin-$TS"; mkdir -p "$BK"
cp -p "$PLIST" "$BK/XeGfxAccel.Info.plist"
[ -d "$BUNDLE_DST" ] && ditto "$BUNDLE_DST" "$BK/NXMTLDriver.bundle" 2>/dev/null || true
cp -p "$KC" "$BK/AuxiliaryKernelExtensions.kc.before" 2>/dev/null || true

/usr/libexec/PlistBuddy -c "Set :IOKitPersonalities:XeGfxAccel:MetalPluginName ../../../Library/GPUBundles/NXMTLDriver" "$PLIST" >/dev/null || exit 1
/usr/libexec/PlistBuddy -c "Set :IOKitPersonalities:XeGfxAccel:MetalPluginClassName NXDevice" "$PLIST" >/dev/null || exit 1
codesign --force --deep --sign - "$KEXT" >/dev/null 2>&1 || true

rm -rf "$GB.new"; mkdir -p "$GB.new"
ditto --norsrc --noextattr "$BUNDLE_SRC" "$GB.new/NXMTLDriver.bundle" || exit 1
xattr -cr "$GB.new"; chown -R root:wheel "$GB.new"; chmod -R u=rwX,go=rX "$GB.new"
codesign --force --deep --sign - "$GB.new/NXMTLDriver.bundle" >/dev/null 2>&1 || true
rm -rf "$BUNDLE_DST"; mkdir -p "$GB"; mv "$GB.new/NXMTLDriver.bundle" "$GB/NXMTLDriver.bundle"; rm -rf "$GB.new"
chown -R root:wheel "$BUNDLE_DST"; chmod -R u=rwX,go=rX "$BUNDLE_DST"

echo "XeGfxAccel: MetalPluginName=$(/usr/libexec/PlistBuddy -c 'Print :IOKitPersonalities:XeGfxAccel:MetalPluginName' "$PLIST"), MetalPluginClassName=$(/usr/libexec/PlistBuddy -c 'Print :IOKitPersonalities:XeGfxAccel:MetalPluginClassName' "$PLIST")"
rebuild_auxkc "$BK" || exit 1
echo "backup: $BK"
echo "done. Reboot, then: sudo xegfx-arm.sh --no-ws && $NX_OUT/m1_metal_compute"
