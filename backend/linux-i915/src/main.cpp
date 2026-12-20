// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M0 harness 入口（骨架）：
//   1) 打开 /dev/dri/renderD128，打印 REVISION / CHIPSET_ID（应看到 0x7D51）
//   2) 提交 MI_NOOP*8 + MI_BATCH_BUFFER_END，等待完成
// M0 后半段：按 tests/README.md 的 m0_compute_fill 接 nx_cmd / nx_compile。

#include "i915_device.h"

#include <drm/i915_drm.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <vector>

int main(int argc, char **argv)
{
    const char *node = (argc > 1) ? argv[1] : "/dev/dri/renderD128";
    nx::I915Device dev;
    if (!dev.open(node)) {
        std::fprintf(stderr, "nx_i915_probe: open %s: %s\n", node, std::strerror(errno));
        return 1;
    }

    uint64_t rev = 0, chipset = 0;
    if (dev.get_param(I915_PARAM_REVISION, &rev))
        std::printf("revision   : 0x%llx\n", (unsigned long long)rev);
    if (dev.get_param(I915_PARAM_CHIPSET_ID, &chipset)) {
        std::printf("chipset    : 0x%04llx%s\n", (unsigned long long)chipset,
                    chipset == 0x7D51 ? "  (Arc 130T / Arrow Lake-H)" : "  (期望 0x7D51)");
    }

    std::vector<uint32_t> cmd;
    cmd.insert(cmd.end(), 8, 0x00000000u);   // MI_NOOP
    cmd.push_back(0x05000000u);              // MI_BATCH_BUFFER_END

    int ret = dev.submit_wait(cmd.data(), cmd.size(), 0);
    if (ret) {
        std::fprintf(stderr, "nx_i915_probe: submit_wait: %s (%d)\n", std::strerror(-ret), ret);
        return 1;
    }

    std::printf("submit_wait: ok\n");
    return 0;
}
