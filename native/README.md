# native/ — 原生 Metal 驱动（骨架）

五个子模块，职责和接口见 [../docs/native/architecture.md](../docs/native/architecture.md)。

| 子目录 | 语言 | 职责 | 状态 |
|---|---|---|---|
| `metal/` | ObjC++ | Metal 设备插件：`NXDevice : MTLIOAccelDevice`，`NX*` 对象与 encoder | 声明 + 空实现 |
| `air-to-nir/` | C++ | `.metallib` / AIR 2.9 → Mesa NIR | 头文件 + 空实现 |
| `nir-to-xe/` | C++ | NIR → Xe-LPG ISA（封装 Mesa brw 后端）+ 元数据 + 缓存 | 头文件 + 空实现 |
| `xe-cmd/` | C++ | genxml 打包状态/命令，生成 dword 命令流 | 只有 `nx_cmd_buf` 基础实现（NOOP / BATCH_END） |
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
- 构建脚本与 CMake 目前都是**占位**，M0 之前只保证 `backend/linux-i915` 能编译。
