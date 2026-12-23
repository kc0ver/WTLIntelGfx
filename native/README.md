# native/ — 原生 Metal 驱动（骨架）

五个子模块，职责和接口见 [../docs/native/architecture.md](../docs/native/architecture.md)。

| 子目录 | 语言 | 职责 | 状态 |
|---|---|---|---|
| `metal/` | ObjC++ | Metal 设备插件：`NXDevice : MTLIOAccelDevice`，`NX*` 对象与 encoder | M1/M2/M3 离屏真机 PASS（深度/模板、多纹理/采样器、mipmap/LOD、fence、异步命令缓冲提交、函数常量、BGR10A2、1DArray LUT、allow-list）；`build.sh` 可构建 `NXMTLDriver` / `.bundle` |
| `air-to-nir/` | C++ | `.metallib` / AIR 2.9 → Mesa NIR | 已移植 NativeMetal 前端，compute / vertex / fragment 路径实测编译通过；支持函数常量元数据与取值 |
| `nir-to-xe/` | C++ | NIR → Xe-LPG ISA（封装 Mesa brw 后端）+ 元数据 + 缓存 | Mesa 适配 + InlineData compute lowering（含 >4 buffer 指针表）+ render BTI（常量/纹理/采样器）映射 + 编译子进程隔离 |
| `xe-cmd/` | C++ | genxml 打包状态/命令，生成 dword 命令流 | M0 compute + M2/M3 3D render 状态（顶点/索引/混合/常量/多纹理采样器/深度模板/mipmap 布局/scissor/多种像素格式） |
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
