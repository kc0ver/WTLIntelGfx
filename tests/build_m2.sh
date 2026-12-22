#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause
# NativeXe M2: build NXMTLDriver + m2 tests.
#
#   MESA_SRC / MESA_BUILD  Mesa tree/build (default $HOME/nx-deps/mesa-26.2.5, $HOME/nx-deps/mesa-build)
#   NX_OUT                 output root     (default $HOME/src/NativeXe-build)
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
B=${NX_OUT:-$HOME/src/NativeXe-build}
mkdir -p "$B"

PLUGIN=$(bash "$R/native/metal/build.sh")
echo "plugin: $PLUGIN"

for t in m2_clear m2_triangle; do
  xcrun clang -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=26.0 \
    -Wno-deprecated-declarations -Wno-objc-property-no-attribute \
    -o "$B/$t" "$R/tests/$t.m" \
    -framework Foundation -framework Metal -framework IOKit -framework IOSurface \
    -framework CoreFoundation
done

echo "tests: $B/m2_clear $B/m2_triangle"
