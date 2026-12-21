# NativeXe — backend/xnu-i915（macOS + i915-on-XNU）
#
#   make -C backend/xnu-i915
# 产物：libnxbackend_xnu.a（被 native/metal/build.sh 链接进 NXMTLDriver）。
# 需要 Xcode Command Line Tools（xcrun clang++）与 macOS SDK。

CXX ?= xcrun clang++
AR ?= xcrun ar
CXXFLAGS ?= -arch x86_64 -std=c++20 -O2 -mmacosx-version-min=26.0 -Wall -Wextra
CPPFLAGS = -Iinclude -I../include -Isrc -Iinclude/uapi

OBJDIR = build
OBJS = $(OBJDIR)/nx_xnu_ioctl.o $(OBJDIR)/nx_backend_xnu.o
LIB = libnxbackend_xnu.a

all: $(LIB)

$(OBJDIR):
	mkdir -p $(OBJDIR)

$(OBJDIR)/%.o: src/%.cpp | $(OBJDIR)
	$(CXX) $(CXXFLAGS) $(CPPFLAGS) -c $< -o $@

$(LIB): $(OBJS)
	$(AR) rcs $@ $(OBJS)

clean:
	rm -rf $(OBJDIR) $(LIB)

.PHONY: all clean
