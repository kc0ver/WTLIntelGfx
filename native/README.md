# native/ — 原生 Metal 驱动（骨架）

五个子模块，职责和接口见 [../docs/native/architecture.md](../docs/native/architecture.md)。

| 子目录 | 语言 | 职责 | 状态 |
|---|---|---|---|
| `metal/` | ObjC++ | Metal 设备插件：`NXDevice : MTLIOAccelDevice`，`NX*` 对象与 encoder | M1 真机 PASS（含系统级 `m1_device`）；`build.sh` 可构建 `NXMTLDriver` / `.bundle` |
| `air-to-nir/` | C++ | `.metallib` / AIR 2.9 → Mesa NIR | M1：已移植 NativeMetal 前端，compute 路径实测编译通过 |
| `nir-to-xe/` | C++ | NIR → Xe-LPG ISA（封装 Mesa brw 后端）+ 元数据 + 缓存 | M0/M1：Mesa 适配 + InlineData buffer lowering 已实现 |
| `xe-cmd/` | C++ | genxml 打包状态/命令，生成 dword 命令流 | M0 compute 路径（genxml `nx_state_compute.cpp` + 基础 buffer） |
| `xe-plan/` | C++ | Metal 编码状态 → 渲染通道 / 资源 / 同步的“计划” | 头文件 + 空实现 |

依赖方向（单向）：

```
metal ──▶ air-to-nir ──▶ nir-to-xe ──┐
  │                                  ├──▶ xe-cmd ──▶ backend (backend/include/nx_backend.h)
  └──────────▶ xe-plan ──────────────┘
```

规则：

- 子模块之间只通过 `include/` 里的 C 接口调用，不互相 `#include "src/..."`。
- 只有 `native/metal` 可以 `#import <Metal/Metal.h>`。
- `native/` 里不出现 Vulkan / SPIR-V / `nvmtl_*`。`plugin/`、`translator/` 是 legacy，只读参考。
- 每个子目录有自己的 `README.md`，写清“这个模块吃什么、吐什么、现在到哪一步”。
- `backend/linux-i915`（M0）与 `native/metal/build.sh` + `backend/xnu-i915`（M1 macOS）可构建；其余 CMake 仍是占位。
