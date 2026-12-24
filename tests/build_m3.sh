# SPDX-License-Identifier: BSD-2-Clause
# Run with bash. MESA_SRC, MESA_BUILD and NX_OUT work as in build_m2.sh.
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
B=${NX_OUT:-$HOME/src/NativeXe-build}

PLUGIN=$(bash "$R/native/metal/build.sh")
echo "plugin: $PLUGIN"

tests=(m3_tex_draw m3_blit_constants m3_indexed_blend m3_depth_stencil m3_texture_sampler
       m3_fence_multiencoder m3_onscreen_compat m3_mipmap m3_async_submit m3_submit_state
       m3_urb_transition m3_quartzcore)
for test in "${tests[@]}"; do
  frameworks=(-framework Foundation -framework Metal -framework IOKit)
  if [[ "$test" == m3_quartzcore ]]; then
    frameworks+=(-framework QuartzCore -framework CoreGraphics)
  fi
  xcrun clang -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=26.0 \
    -Wall -Wextra -o "$B/$test" "$R/tests/$test.m" \
    "${frameworks[@]}"
done

printf 'tests in %s: %s\n' "$B" "${tests[*]}"
