# NativeXe M0 harness（Linux + i915，裸 ioctl）
# M0 后半段（m0_compile_cs / m0_compute_fill）需要 Mesa intel/compiler 静态库：
#   MESA_SRC   Mesa 26.2.5 源码树（默认 /tmp/mesa-26.2.5）
#   MESA_BUILD Mesa 构建目录（默认 /tmp/mesa-build）
# 没有的话先运行： bash scripts/build-mesa.sh
CXX ?= g++
MESA_SRC ?= /tmp/mesa-26.2.5
MESA_BUILD ?= /tmp/mesa-build

REPO_ROOT := $(abspath ../..)
MESA_INC = \
	-I$(MESA_SRC)/include \
	-I$(MESA_SRC)/src \
	-I$(MESA_SRC)/src/intel \
	-I$(MESA_SRC)/src/intel/compiler \
	-I$(MESA_SRC)/src/intel/compiler/brw \
	-I$(MESA_SRC)/src/intel/compiler/gen \
	-I$(MESA_SRC)/src/intel/genxml \
	-I$(MESA_SRC)/src/compiler/nir \
	-I$(MESA_SRC)/src/util \
	-I$(MESA_SRC)/src/util/format \
	-I$(MESA_BUILD)/src \
	-I$(MESA_BUILD)/src/intel \
	-I$(MESA_BUILD)/src/compiler \
	-I$(MESA_BUILD)/src/intel/compiler \
	-I$(MESA_BUILD)/src/intel/compiler/brw \
	-I$(MESA_BUILD)/src/intel/compiler/gen \
	-I$(MESA_BUILD)/src/intel/genxml \
	-I$(MESA_BUILD)/src/compiler/nir \
	-I$(MESA_BUILD)/src/util
NX_INC = \
	-Isrc \
	-I$(REPO_ROOT)/native/air-to-nir/include \
	-I$(REPO_ROOT)/native/nir-to-xe/include \
	-I$(REPO_ROOT)/native/xe-cmd/include

CXXFLAGS ?= -std=c++20 -O2 -Wall -Wextra -I/usr/include/drm
CXXFLAGS += $(NX_INC)
LDFLAGS ?=

OBJ = src/i915_device.o src/main.o src/nx_compile.o src/nx_state_compute.o src/nx_cmd_buffer.o
BIN = nx_i915_probe

# Mesa 静态库（必须用 --start-group：brw/nir/isl/util 互相引用）。
MESA_LIBS = -Wl,--start-group \
	$(MESA_BUILD)/src/intel/compiler/brw/libintel_compiler.a \
	$(MESA_BUILD)/src/intel/compiler/gen/libintel_compiler_gen.a \
	$(MESA_BUILD)/src/intel/compiler/libintel_compiler_nir.a \
	$(MESA_BUILD)/src/compiler/nir/libnir.a \
	$(MESA_BUILD)/src/compiler/libcompiler.a \
	$(MESA_BUILD)/src/intel/dev/libintel_dev.a \
	$(MESA_BUILD)/src/intel/common/libintel_common.a \
	$(MESA_BUILD)/src/intel/isl/libisl.a \
	$(wildcard $(MESA_BUILD)/src/intel/isl/libisl_per_hw_ver*.a) \
	$(MESA_BUILD)/src/intel/isl/libisl_tiled_memcpy.a \
	$(MESA_BUILD)/src/intel/isl/libisl_tiled_memcpy_sse41.a \
	$(MESA_BUILD)/src/util/libmesa_util.a \
	$(MESA_BUILD)/src/util/blake3/libblake3.a \
	$(MESA_BUILD)/src/util/libmesa_util_simd.a \
	$(MESA_BUILD)/src/c11/impl/libmesa_util_c11.a \
	$(MESA_BUILD)/src/intel/mda/libmda.a \
	-Wl,--end-group -lm -lpthread -ldl -lz
LIBDRM_LIBS ?= -ldrm

all: $(BIN)

$(BIN): $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ $(OBJ) $(MESA_LIBS) $(LIBDRM_LIBS) $(LDFLAGS)

# Mesa 适配代码（nx_compile / xe-cmd）需要 Mesa 头路径与 Mesa 构建时的配置宏。
MESA_CXXFLAGS = -Wno-unused-parameter -Wno-unused-function -Wno-missing-field-initializers -Wno-unused-variable -DNDEBUG -D_FILE_OFFSET_BITS=64 -D_GNU_SOURCE \
	-DHAVE_ENDIAN_H=1 -DHAVE_FUNC_ATTRIBUTE_PACKED=1 -DHAVE_STRUCT_TIMESPEC \
	-DHAVE_PTHREAD -DHAVE_LIBDRM -DMAJOR_IN_SYSMACROS -DHAVE_DLFCN_H \
	-DHAVE_MEMFD_CREATE -DHAVE_GETRANDOM -DHAVE_SECURE_GETENV \
	-DHAVE_POSIX_MEMALIGN -DHAVE_POSIX_FALLOCATE -DHAVE_FMEMOPEN \
	-DHAVE_REALLOCARRAY -DUSE_GCC_ATOMIC_BUILTINS -DHAVE_ZLIB

src/nx_compile.o: $(REPO_ROOT)/native/nir-to-xe/src/nx_compile.cpp
	$(CXX) $(CXXFLAGS) $(MESA_CXXFLAGS) $(MESA_INC) -c -o $@ $<

src/nx_cmd_buffer.o: $(REPO_ROOT)/native/xe-cmd/src/nx_cmd_buffer.cpp
	$(CXX) $(CXXFLAGS) $(MESA_CXXFLAGS) $(MESA_INC) -c -o $@ $<

src/nx_state_compute.o: $(REPO_ROOT)/native/xe-cmd/src/nx_state_compute.cpp
	$(CXX) $(CXXFLAGS) $(MESA_CXXFLAGS) $(MESA_INC) -c -o $@ $<

%.o: %.cpp
	$(CXX) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -f $(OBJ) $(BIN)

.PHONY: all clean
