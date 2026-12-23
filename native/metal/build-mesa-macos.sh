#!/bin/bash
# NativeXe: build the Mesa subset (NIR + intel/compiler + genxml + isl) for macOS x86_64.
#
#   MESA_SRC    Mesa source tree (default $HOME/nx-deps/mesa-26.2.5; downloaded if the tarball is missing)
#   MESA_BUILD  Meson build dir  (default $HOME/nx-deps/mesa-build)
#   MESA_VER    Mesa version     (default 26.2.5, same as M0)
#
# 依赖放 $HOME/nx-deps 而不是 /tmp：macOS 重启会清空 /tmp。
# Needs Python >= 3.10 with meson, ninja, mako and packaging on PATH
# (see docs/native/dependencies.md). The script patches two gating lines in the
# Mesa source copy so the Intel compiler/NIR libraries are built without enabling
# a full gallium/vulkan driver on macOS.
set -euo pipefail
MS=${MESA_SRC:-$HOME/nx-deps/mesa-26.2.5}
MB=${MESA_BUILD:-$HOME/nx-deps/mesa-build}
VER=${MESA_VER:-26.2.5}

if [ ! -f "$MS/meson.build" ]; then
  dir=$(dirname "$MS")
  mkdir -p "$dir"
  echo "build-mesa-macos: downloading mesa-$VER.tar.xz ..." >&2
  curl -fsSL -o "$dir/mesa-$VER.tar.xz" "https://archive.mesa3d.org/mesa-$VER.tar.xz"
  (cd "$dir" && tar xJf "mesa-$VER.tar.xz")
  [ -d "$dir/mesa-$VER" ] && mv "$dir/mesa-$VER" "$MS"
fi

python3 - "$MS/meson.build" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
changed = False
if "with_any_intel = [\n  with_gallium_crocus,\n  with_gallium_i915,\n  with_gallium_iris,\n  with_intel_hasvk,\n  with_intel_tools,\n  with_intel_vk,\n].contains(true) or true" not in s:
    old = "with_any_intel = [\n  with_gallium_crocus,\n  with_gallium_i915,\n  with_gallium_iris,\n  with_intel_hasvk,\n  with_intel_tools,\n  with_intel_vk,\n].contains(true)"
    assert old in s
    s = s.replace(old, old + " or true", 1)
    changed = True
if "].contains(true) or true\nif with_gfx_compute" not in s:
    old = "].contains(true)\nif with_gfx_compute"
    assert old in s
    s = s.replace(old, "].contains(true) or true\nif with_gfx_compute", 1)
    changed = True
if changed:
    open(p, "w").write(s)
PY

# Mesa 26.2.5 loop peeling moves the header to the body's last block.
# That block can be unreachable when an earlier block supplies the back edge.
python3 - "$MS/src/compiler/nir/nir_opt_loop.c" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
source = path.read_text()
old = """   /* The loop must have exactly one continue block. */
   if (nir_block_num_preds(header_block) != 2)
      return false;

   nir_cf_node *if_node = nir_cf_node_next(&header_block->cf_node);
"""
new = """   /* Peeling reinserts code at the preheader and the body's last block.
    * Both must be actual header predecessors. An earlier continue can
    * leave the body's last block unreachable.
    */
   if (nir_block_num_preds(header_block) != 2 ||
       !nir_block_has_pred(header_block, prev_block) ||
       !nir_block_has_pred(header_block, nir_loop_last_block(loop)))
      return false;

   nir_cf_node *if_node = nir_cf_node_next(&header_block->cf_node);
"""
if new not in source:
    if source.count(old) != 1:
        raise SystemExit("unexpected Mesa nir_opt_loop.c; check the pinned loop peeling patch")
    path.write_text(source.replace(old, new))
PY

if [ ! -f "$MB/build.ninja" ]; then
  meson setup "$MB" "$MS" -Dbuildtype=release -Dplatforms= -Dgallium-drivers= \
    -Dvulkan-drivers= -Dglx=disabled -Degl=disabled -Dgles1=disabled -Dgles2=disabled
fi
TARGETS=$(cd "$MB" && ninja -t targets all 2>/dev/null | grep -o 'src/intel/isl/libisl_per_hw_ver[0-9]*\.a' | sort -u)
ninja -C "$MB" -j 10 \
  src/compiler/nir/libnir.a src/compiler/libcompiler.a \
  src/intel/compiler/brw/libintel_compiler.a \
  src/intel/compiler/gen/libintel_compiler_gen.a \
  src/intel/compiler/libintel_compiler_nir.a \
  src/intel/dev/libintel_dev.a src/intel/common/libintel_common.a \
  src/intel/isl/libisl.a src/intel/isl/libisl_tiled_memcpy.a \
  src/intel/isl/libisl_tiled_memcpy_sse41.a \
  src/util/libmesa_util.a src/util/blake3/libblake3.a \
  src/util/libmesa_util_simd.a src/c11/impl/libmesa_util_c11.a \
  src/intel/mda/libmda.a $TARGETS
echo "Mesa libs ready in $MB"
