#!/bin/bash
# NativeXe: build the Metal plugin bundle (NXMTLDriver) for M1/M2.
#
#   MESA_SRC   Mesa source tree (default $HOME/nx-deps/mesa-26.2.5)
#   MESA_BUILD Mesa build dir   (default $HOME/nx-deps/mesa-build)
#   NX_OUT     output root      (default $HOME/src/NativeXe-build)
#
# Build Mesa first with native/metal/build-mesa-macos.sh.
set -euo pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
O=${NX_OUT:-$HOME/src/NativeXe-build}/metal
MS=${MESA_SRC:-$HOME/nx-deps/mesa-26.2.5}
MB=${MESA_BUILD:-$HOME/nx-deps/mesa-build}

if [ ! -f "$MB/src/compiler/nir/libnir.a" ] || [ ! -f "$MB/src/intel/compiler/brw/libintel_compiler.a" ]; then
  echo "build.sh: Mesa static libs not found in MESA_BUILD=$MB (run native/metal/build-mesa-macos.sh)" >&2
  exit 2
fi
mkdir -p "$O/obj"

CXX="xcrun clang++ -arch x86_64"
MINVER="-mmacosx-version-min=26.0"
COMMON="-std=c++20 -O2 $MINVER -DNDEBUG -DHAVE_FUNC_ATTRIBUTE_PACKED=1 \
  -DUTIL_ARCH_LITTLE_ENDIAN=1 -DUTIL_ARCH_BIG_ENDIAN=0 -DHAVE_PTHREAD=1 \
  -DHAVE_TIMESPEC_GET=1 -DHAVE_STRUCT_TIMESPEC=1 -DNM_AIR_HAS_MESA=1 \
  -Wno-unused-parameter -Wno-missing-field-initializers -Wno-unused-variable \
  -Wno-unused-function -Wno-c99-designator -Wno-deprecated-declarations"
OBJC="$COMMON -fobjc-arc -Wno-objc-protocol-method-implementation \
  -Wno-incomplete-implementation -Wno-protocol -Wno-objc-protocol-property-synthesis"

NX_INC="-I$R/native/metal/src -I$R/native/air-to-nir/include -I$R/native/air-to-nir/src \
  -I$R/native/nir-to-xe/include -I$R/native/xe-cmd/include -I$R/backend/include \
  -I$R/backend/xnu-i915/src"
MESA_INC="-I$MS/include -I$MS/src -I$MS/src/compiler -I$MS/src/compiler/nir -I$MS/src/util \
  -I$MS/src/intel -I$MS/src/intel/compiler -I$MS/src/intel/compiler/brw \
  -I$MS/src/intel/compiler/gen -I$MS/src/intel/genxml -I$MS/src/intel/isl -I$MS/src/intel/dev \
  -I$MB/src -I$MB/src/compiler -I$MB/src/compiler/nir -I$MB/src/intel \
  -I$MB/src/intel/compiler -I$MB/src/intel/compiler/brw -I$MB/src/intel/compiler/gen \
  -I$MB/src/intel/genxml"

OBJS=""
for f in NXDevice NXCommandQueue NXCommandBuffer NXTexture NXRender NXBlit NXProtocolStub NXCaPacing; do
  $CXX $OBJC $NX_INC -c "$R/native/metal/src/$f.mm" -o "$O/obj/$f.o"
  OBJS="$OBJS $O/obj/$f.o"
done
for f in mtlb_parser bitcode_reader air_metadata air_reader air_to_nir; do
  $CXX $COMMON $NX_INC $MESA_INC -c "$R/native/air-to-nir/src/$f.cpp" -o "$O/obj/$f.o"
  OBJS="$OBJS $O/obj/$f.o"
done
$CXX $COMMON $NX_INC $MESA_INC -c "$R/native/nir-to-xe/src/nx_compile.cpp" -o "$O/obj/nx_compile.o"
OBJS="$OBJS $O/obj/nx_compile.o"
for f in nx_state_compute nx_state_render nx_state_blt nx_cmd_buffer; do
  $CXX $COMMON $NX_INC $MESA_INC -c "$R/native/xe-cmd/src/$f.cpp" -o "$O/obj/$f.o"
  OBJS="$OBJS $O/obj/$f.o"
done
for f in nx_xnu_ioctl nx_backend_xnu; do
  $CXX $COMMON -I$R/backend/include -I$R/backend/xnu-i915/src -I$R/backend/xnu-i915/include/uapi \
    -c "$R/backend/xnu-i915/src/$f.cpp" -o "$O/obj/$f.o"
  OBJS="$OBJS $O/obj/$f.o"
done

LIBS=""
for f in \
  src/intel/compiler/brw/libintel_compiler.a \
  src/intel/compiler/gen/libintel_compiler_gen.a \
  src/intel/compiler/libintel_compiler_nir.a \
  src/compiler/nir/libnir.a \
  src/compiler/libcompiler.a \
  src/intel/dev/libintel_dev.a \
  src/intel/common/libintel_common.a \
  src/intel/isl/libisl.a \
  src/intel/isl/libisl_per_hw_ver*.a \
  src/intel/isl/libisl_tiled_memcpy.a \
  src/intel/isl/libisl_tiled_memcpy_sse41.a \
  src/util/libmesa_util.a \
  src/util/blake3/libblake3.a \
  src/util/libmesa_util_simd.a \
  src/c11/impl/libmesa_util_c11.a \
  src/intel/mda/libmda.a; do
  LIBS="$LIBS $MB/$f"
done

$CXX -arch x86_64 -bundle $MINVER -o "$O/NXMTLDriver" $OBJS $LIBS -lz \
  -framework Foundation -framework Metal -framework IOKit -framework CoreFoundation -framework IOSurface
codesign -f -s - "$O/NXMTLDriver" 2>/dev/null || true
BUNDLE="$O/NXMTLDriver.bundle"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS"
cp "$O/NXMTLDriver" "$BUNDLE/Contents/MacOS/NXMTLDriver"
cp "$R/native/metal/Info.plist" "$BUNDLE/Contents/Info.plist"
codesign --force --deep --sign - "$BUNDLE" 2>/dev/null || true
echo "$O/NXMTLDriver"
