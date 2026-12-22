# SPDX-License-Identifier: BSD-2-Clause
# Run with bash. MESA_SRC, MESA_BUILD and NX_OUT work as in build_m2.sh.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
B=${NX_OUT:-$HOME/src/NativeXe-build}

PLUGIN=$(bash "$R/native/metal/build.sh")
echo "plugin: $PLUGIN"

for test in m3_tex_draw m3_blit_constants m3_indexed_blend; do
  xcrun clang -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=26.0 \
    -Wall -Wextra -o "$B/$test" "$R/tests/$test.m" \
    -framework Foundation -framework Metal -framework IOKit
done

echo "tests: $B/m3_tex_draw $B/m3_blit_constants $B/m3_indexed_blend"
