# SPDX-License-Identifier: BSD-2-Clause
# NativeXe：安装构建目录里的 NXMTLDriver.bundle 到 /Library/GPUBundles，并设置上屏白名单。
#
#   sudo bash tools/nx/install-onscreen-plugin.sh [bundle-path]
#
# 默认 bundle 路径：<repo>/out/metal/NXMTLDriver.bundle
#
# 行为：
#   - 备份现有 /Library/GPUBundles/NXMTLDriver.bundle 与 nvmtl-allow.txt 到
#     /Library/XeGfx/backup-m1-plugin-<ts>/；
#   - 安装新 bundle（ditto + ad-hoc 签名 + root:wheel 权限）；
#   - 把 /Library/GPUBundles/nvmtl-allow.txt 写成只放行 WindowServer 的 armed-only 规则。
#
# 回退：把备份目录里的 bundle 拷回 /Library/GPUBundles/，并还原 nvmtl-allow.txt。
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo: sudo bash $0 [bundle-path]" >&2; exit 2; }

R=$(cd "$(dirname "$0")/../.." && pwd)
BUNDLE_SRC=${1:-$R/out/metal/NXMTLDriver.bundle}
GB=/Library/GPUBundles
D=/Library/XeGfx
TS=$(date +%Y%m%d-%H%M%S)

[ -d "$BUNDLE_SRC" ] || { echo "missing bundle: $BUNDLE_SRC (build first: NX_OUT=$R/out bash tests/build_m3.sh)" >&2; exit 1; }

BK="$D/backup-m1-plugin-$TS"
mkdir -p "$BK"
[ -d "$GB/NXMTLDriver.bundle" ] && ditto "$GB/NXMTLDriver.bundle" "$BK/NXMTLDriver.bundle"
[ -f "$GB/nvmtl-allow.txt" ] && cp -p "$GB/nvmtl-allow.txt" "$BK/nvmtl-allow.txt.before"

NEW="$GB/NXMTLDriver.bundle.new"
rm -rf "$NEW"
ditto --norsrc --noextattr "$BUNDLE_SRC" "$NEW"
xattr -cr "$NEW"
chown -R root:wheel "$NEW"
chmod -R u=rwX,go=rX "$NEW"
codesign --force --deep --sign - "$NEW" >/dev/null 2>&1 || true
rm -rf "$GB/NXMTLDriver.bundle"
mv "$NEW" "$GB/NXMTLDriver.bundle"

cat > "$GB/nvmtl-allow.txt" <<'ALLOW'
# NativeXe onscreen bring-up: only WindowServer while the accelerator is armed.
!WindowServer
ALLOW
chown root:wheel "$GB/nvmtl-allow.txt"
chmod 644 "$GB/nvmtl-allow.txt"

shasum -a 256 "$GB/NXMTLDriver.bundle/Contents/MacOS/NXMTLDriver" | tee "$BK/installed.sha256"
echo "backup: $BK"
echo "installed: $GB/NXMTLDriver.bundle"
echo "next: sudo bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws"
