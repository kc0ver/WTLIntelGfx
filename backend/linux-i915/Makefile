# NativeXe M0 harness（Linux + i915，裸 ioctl，不依赖 libdrm）
CXX ?= g++
CXXFLAGS ?= -std=c++20 -O2 -Wall -Wextra -I/usr/include/drm -Isrc
LDFLAGS ?=

OBJ = src/i915_device.o src/main.o
BIN = nx_i915_probe

all: $(BIN)

$(BIN): $(OBJ)
	$(CXX) $(CXXFLAGS) -o $@ $(OBJ) $(LDFLAGS)

%.o: %.cpp
	$(CXX) $(CXXFLAGS) -c -o $@ $<

clean:
	rm -f $(OBJ) $(BIN)

.PHONY: all clean
