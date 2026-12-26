# native/air-to-nir — AIR → NIR（C++ 骨架）

## 吃什么 / 吐什么

- 吃：`.metallib` 里的 AIR 模块（当前目标：AIR 2.9）与入口点反射信息。
- 吐：每个入口点一个 Mesa `nir_shader *`（`struct nir_shader` 由调用方持有）。

## 接口

见 `include/nx_air.h`：`nx_air_parse` → `nx_air_module` → 枚举入口点 → `nx_air_to_nir`。

## 要做的映射（M1 起逐步补齐）

| AIR / MSL | NIR |
|---|---|
| ALU / 比较 / 类型转换 | 对应的 `nir_op`（float/int 分开） |
| 纹理 / 图像 采样、写 | `nir_tex` / `nir_image_*`，sampler 与 texture 分开两个变量 |
| `threadgroup` 变量 | shared 变量（`nir_variable` 带 `NIR_VAR_SHARED`）→ `nir_lower_shared` 一节按 Mesa 的变量模式 |
| `simdgroup` 操作 | subgroup ops（`nir_intrinsic_*_subgroup_*`） |
| 原子操作 | `nir_intrinsic_atomic_*` |
| stage in / out、builtin | `nir_variable`（输入输出）+ `nir_lower_io` |
| buffer / argument buffer 绑定 | uniform / storage 变量 + 显式绑定号；uniform buffer 拆成 NIR 的 UBO 成员访问 |
| push 常量 | 一块 uniform 变量（Metal 的 setBytes / push constants） |

## 实现顺序（M1，已完成 compute 子集）

**先复用，再补缺**（见 [docs/native/findings.md](../../docs/native/findings.md) §1）：以 UniXNU/NativeMetal 的 `cpp/air-to-nir`（BSD-2-Clause-Patent，约 1.9 万行）为底，
它已经覆盖 AIR 2.4–2.9 的 ALU、FP16、纹理/图像、原子、barrier、subgroup/quad、CFG、argument buffer 与函数常量，并在 macOS 27.3 系统 `.metallib` 上验证过（72.6% 通过，其余是诚实拒绝）。

1. 搬入 `mtlb_parser.cpp`、`bitcode_reader.cpp`（零 libLLVM 的 LLVM Bitstream 读取器）、`air_metadata.cpp`、`air_to_nir.cpp` 及对应头文件；
   保留原 SPDX 与版权头。`air_to_nir.cpp` 里只有 21 处提到 `ir3`，集中在 shader-compiler options 与两个 bindless 辅助上。
2. 去掉 `air_to_nir_internal.hpp` 里的 `freedreno/*` include，把 `ir3_get_compiler_options()` 换成 `native/nir-to-xe` 提供的 `nir_shader_compiler_options`；
   不搬 `ir3_pipeline.cpp`（Adreno 后端）与 `air_cache.cpp`。
3. 写 `nx_air_to_nir()`（返回 `nir_shader *`）把 `NmAirReflection` 转成 `xe-plan` 的绑定表；容器解析改走 `nx_air_parse` / `nx_air_module`。
4. 编译约定：包含 Mesa `nir.h` 的单元统一 `-DHAVE_FUNC_ATTRIBUTE_PACKED=1`（与 `-DNDEBUG` 配套），Mesa 源码与 `nir-to-xe` 用同一提交（NativeMetal 锁的 `85fda3b36405…`）。
5. M1 验收范围：compute 入口点（无参数 → `buffer(0)`）；之后补 vertex / fragment 的 stage in/out 与纹理/采样器（上游已验证，接上绑定表即可）。

## 参考与许可

- 复用来源：UniXNU/NativeMetal 的 `cpp/air-to-nir`（https://github.com/UniXNU/NativeMetal ，BSD-2-Clause-Patent，与本目录 BSD-2-Clause 兼容）；每个搬入文件保留原文件头。
- `UniXNU/AirNir` 是另一个独立的 kit（MIT），其 `Frontend.cpp` 只实现 12 条直线算术指令，**不采用**。
- `translator/`（metal2vulkan，LGPL-3.0）是 legacy：只看“明确拒绝哪些 Metal 特性”的清单，**代码不搬**。
- 本目录自有代码 BSD-2-Clause。

## 文件（M1 实现）

| 文件 | 内容 |
|---|---|
| `include/nx_air.h` | 对外接口 `nx_air_parse` 和 `nx_air_to_nir_ex`（含 `nx_air_linked_fn` 与 `nx_air_options.linked`/`linked_count`，支持 `MTLLinkedFunctions` 跨模块链接与 `specializedName` 别名）。翻译选项可返回 AIR 内联采样器的反射记录 |
| `include/air_to_nir/*` + `src/{mtlb_parser,bitcode_reader,air_metadata,air_to_nir}.cpp` | NativeMetal AIR 2.4–2.9 前端（保留 BSD-2-Clause-Patent 文件头）；去掉 `ir3` / `air_cache` / Adreno 后端 |
| `src/air_to_nir_internal.hpp` | 去掉 `freedreno/*`，NIR options 由调用方传入（Mesa 26.2.5 同一份头文件/ABI） |
| `src/air_reader.cpp` | `nx_air_module` 容器、入口点枚举、NativeMetal lowering 包装；M1 只开放 compute，`bindless=false`、`allow_fp16=false`、`local_size` 来自 `nx_air_options` |
| `src/air_imageblock.inc` | NativeMetal imageblock 辅助宏（原样保留，M1 未启用） |
| `CMakeLists.txt` | 占位构建（实际由 `native/metal/build.sh` 编译） |

**实测（2026-12-21）**：用系统 `CoreImage/default.metallib` 的 `convert_rgb8_to_rgba8_buffer` 经 `nx_air_to_nir_ex` → `nx_compile` 编出 `1376 bytes / SIMD16 / GRF 128`（`tests/m1_compile_air`）。
