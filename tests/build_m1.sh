#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause
# NativeXe M1: build NXMTLDriver + m1 tests.
#
#   MESA_SRC / MESA_BUILD  Mesa tree/build (default $HOME/nx-deps/mesa-26.2.5, $HOME/nx-deps/mesa-build)
#   NX_OUT                 output root     (default $HOME/src/NativeXe-build)
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
B=${NX_OUT:-$HOME/src/NativeXe-build}
mkdir -p "$B"

PLUGIN=$(bash "$R/native/metal/build.sh")
echo "plugin: $PLUGIN"

xcrun clang++ -arch x86_64 -std=c++20 -O2 -mmacosx-version-min=26.0 -Wall -Wextra \
  -I"$R/backend/include" -I"$R/backend/xnu-i915/src" -I"$R/backend/xnu-i915/include/uapi" \
  -o "$B/m1_backend_submit" \
  "$R/tests/m1_backend_submit.cpp" \
  "$R/backend/xnu-i915/src/nx_xnu_ioctl.cpp" \
  "$R/backend/xnu-i915/src/nx_backend_xnu.cpp" \
  -framework IOKit -framework CoreFoundation

xcrun clang++ -arch x86_64 -fobjc-arc -O2 -mmacosx-version-min=26.0 \
  -Wno-deprecated-declarations -Wno-objc-property-no-attribute \
  -o "$B/m1_metal_compute" "$R/tests/m1_metal_compute.m" \
  -framework Foundation -framework Metal -framework IOKit

# CPU-side AIR->NIR->Xe check (no kext needed)
MS=${MESA_SRC:-$HOME/nx-deps/mesa-26.2.5}
MB=${MESA_BUILD:-$HOME/nx-deps/mesa-build}
LIBS=""
for f in \
  src/intel/compiler/brw/libintel_compiler.a \
  src/intel/compiler/gen/libintel_compiler_gen.a \
  src/intel/compiler/libintel_compiler_nir.a \
  src/compiler/nir/libnir.a src/compiler/libcompiler.a \
  src/intel/dev/libintel_dev.a src/intel/common/libintel_common.a \
  src/intel/isl/libisl.a src/intel/isl/libisl_per_hw_ver*.a \
  src/intel/isl/libisl_tiled_memcpy.a src/intel/isl/libisl_tiled_memcpy_sse41.a \
  src/util/libmesa_util.a src/util/blake3/libblake3.a \
  src/util/libmesa_util_simd.a src/c11/impl/libmesa_util_c11.a \
  src/intel/mda/libmda.a; do
  LIBS="$LIBS $MB/$f"
done
O="$B/metal/obj"
xcrun clang++ -arch x86_64 -std=c++20 -O2 -mmacosx-version-min=26.0 \
  -I"$R/native/air-to-nir/include" -I"$R/native/nir-to-xe/include" \
  -o "$B/m1_compile_air" "$R/tests/m1_compile_air.cpp" \
  "$O/mtlb_parser.o" "$O/bitcode_reader.o" "$O/air_metadata.o" "$O/air_reader.o" \
  "$O/air_to_nir.o" "$O/nx_compile.o" $LIBS -lz

echo "tests: $B/m1_backend_submit $B/m1_metal_compute $B/m1_compile_air"
