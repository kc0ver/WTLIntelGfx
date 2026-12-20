#!/bin/bash
# NativeXe: 构建 Metal 插件 bundle（骨架；M1 之前不保证能链接）。
# 产物: $NX_OUT/NXMTLDriver（默认 ~/src/NativeXe-build/metal/）。
# 需要: Xcode Command Line Tools（clang / Metal SDK）。
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
O=${NX_OUT:-$HOME/src/NativeXe-build}/metal
mkdir -p "$O"

xcrun clang++ -arch x86_64 -std=c++20 -fobjc-arc -bundle -O1 \
  -mmacosx-version-min=15.0 \
  -Wno-objc-protocol-method-implementation -Wno-incomplete-implementation \
  -I"$R/native/metal/src" -I"$R/backend/include" \
  -o "$O/NXMTLDriver" "$R"/native/metal/src/*.mm \
  -framework Foundation -framework Metal -framework IOSurface -framework IOKit -framework CoreFoundation

codesign -f -s - "$O/NXMTLDriver" 2>/dev/null || true
echo "$O/NXMTLDriver"
