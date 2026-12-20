# backend/linux-i915 — M0 验证 harness

在 Linux 上、不碰 XNU，用裸 i915 ioctl 把提交路径跑通。同一台 Arc 130T（`8086:7D51`）笔记本引导 Linux 即可。
提交配方与 XNU 上的 `tools/xgprobe.c`（XeGfx 在 i915-on-XNU 跑通的第一个用户态客户端）**逐步对齐**，只有 mmap 不同（Linux 直接用 `mmap(2)`）：
改为 softpin 之后，这里跑通的 batch 可以原样搬到 `backend/xnu-i915`。

## 前置

- Linux 内核 ≥ 6.9（i915 对 Arrow Lake-H 7D51 的完整支持），走 **i915** 驱动（不是 `xe`）——和 WTLIntelGfx 的 i915-on-XNU 保持同一套提交 ABI。
- `/dev/dri/renderD128` 存在，用户在 `render` 组（或 root）。
- `m0_submit`（probe）只需要内核 uapi 头（`/usr/include/drm/i915_drm.h`）+ g++（C++20），运行时不依赖 libdrm。
- `m0_compile_cs` / `m0_compute_fill` 额外需要 Mesa 26.2.5 的 intel/compiler 静态库（构建期用 `libdrm-dev`、meson、ninja、python3-mako/yaml/packaging）。

## 构建 / 运行

```bash
# 1) 第一次：构建 Mesa 静态库（自动 apt 装依赖；下载 69MB 源码；几分钟）
bash scripts/build-mesa.sh

# 2) 构建 harness（默认使用 MESA_SRC=/tmp/mesa-26.2.5、MESA_BUILD=/tmp/mesa-build）
cd backend/linux-i915
make clean all
# 或 make MESA_SRC=... MESA_BUILD=... clean all

# 3) 运行三个 M0 用例
./nx_i915_probe                               # m0_submit（默认 probe）
./nx_i915_probe m0_compile_cs                 # NIR → Xe-LPG 机器码（纯 CPU）
NX_DUMP=nir,asm,cmd ./nx_i915_probe m0_compile_cs
./nx_i915_probe m0_compute_fill               # 真机 compute 复制 256B 并读回
NX_DUMP=cmd ./nx_i915_probe m0_compute_fill    # 同时落盘 m0_compute_fill.cmd
```

`NX_DUMP` 既支持逗号分隔的 `nir,asm,cmd`，也支持目录（如 `NX_DUMP=/tmp/nxdump`，视为全部打开）。
Mesa 26.2.5 不再带 BRW 反汇编器，`asm` 文件是**原始 dword 十六进制 + 元数据头**（`nx_shader.asm`）。

## 探针做什么

1. `open` → `I915_PARAM_CHIPSET_ID`（期望 `0x7d51`）、`I915_PARAM_REVISION`、`I915_PARAM_HAS_EXEC_SOFTPIN`；
2. `DRM_IOCTL_I915_QUERY` / `DRM_I915_QUERY_ENGINE_INFO` 枚举引擎（至少要有 `class 0 (render)`）；
3. `GEM_CONTEXT_CREATE` 建 context；`GEM_CREATE` 建两个 4 KB BO（target 在 `0x200000`、batch 在 `0x100000`）；
4. `GEM_MMAP_OFFSET`（`I915_MMAP_OFFSET_WC`）+ `mmap(2)` 映射；
5. batch：`MI_STORE_DWORD_IMM(target, 0x4e580001)` + `MI_BATCH_BUFFER_END`（6 个 dword）；
6. `EXECBUFFER2`：对象表 `{ target: PINNED|48B|WRITE, batch: PINNED|48B }`（batch 最后），
   `flags = I915_EXEC_RENDER | I915_EXEC_NO_RELOC`，`rsvd1 = ctx`，`batch_len = 24`；
7. `GEM_WAIT`（batch，2 s），然后 CPU 读回 `target[0]` 比对。

## 期望输出（0x7D51 真机）

**2026-12-20 已在 0x7D51 真机验证通过**：`softpin : 1`、`revision : 0x3`、render/copy/video/video-enhance 引擎、`readback : 0x4e580001 ok`、`submit_wait: ok`，退出码 0。完整日志见 [docs/native/m0-run.md](../../docs/native/m0-run.md)。

```
chipset    : 0x7d51  (Arc 130T / Arrow Lake-H)
revision   : 0x3
softpin    : 1
engine     : class 0 (render) instance 0
engine     : class 1 (copy) instance 0
engine     : class 2 (video) instance 0
engine     : class 2 (video) instance 1
engine     : class 3 (video-enhance) instance 0
engine     : class 4 (other) instance 0
readback   : 0x4e580001 ok
submit_wait: ok
```

退出码 0 仅当 `softpin = 1`、有 render 引擎、读回值等于 `0x4e580001`。任何一步失败打印 `nx_i915_probe: …` 到 stderr 并返回 1。
（在没有 GPU 节点的机器上会在第 1 步报 `open /dev/dri/renderD128: No such file or directory`，属预期。）

## 文件

| 文件 | 内容 |
|---|---|
| `src/i915_device.h/.cpp` | `nx::I915Device`：`open`、`get_param`、`bo_create`、`bo_map`（`GEM_MMAP_OFFSET` + `mmap`）、`bo_unmap`、`bo_close`、`query_engines`、`context_create/destroy`、`exec_softpin`、`wait` |
| `src/main.cpp` | 三个入口：`[probe]` / `m0_compile_cs` / `m0_compute_fill`；含 softpin BO、命令回填、读回校验与 `NX_DUMP` |
| `../../native/nir-to-xe/src/nx_compile.cpp` | Mesa 适配层：0x7D51 devinfo → `brw_compiler_create` → `brw_nir_lower_cs_intrinsics` → `brw_compile`；手写 NIR compute shader 构建器 |
| `../../native/xe-cmd/src/nx_state_compute.cpp` | `gen125_pack.h` 打 Xe-LPG compute 命令：两次 pre-flush → SBA → PIPELINE_SELECT(GPGPU) → CFE_STATE → COMPUTE_WALKER → post-flush |

## `m0_compile_cs`（云主机与 0x7D51 真机均已通过）

`nx_build_m0_fill_shader` 手写一个 workgroup=(64,1,1) 的 NIR compute shader：从 `InlineData[0..1]` / `[2..3]` 读输入/输出 GPU VA，
每个 invocation 按 `local_invocation_id.x * 4` 做一次 `load_global` + `store_global`。`nx_compile` 调 Mesa 26.2.5 的 `brw_compile`，
当前云主机与真机结果一致：

```
code_size  : 336 bytes
simd       : 16 (dispatch width 16, threads 4, mask 0xffff)
grf        : 128
slm        : 0 bytes
local_size : 64 x 1 x 1 (glid mask 0x1, max_threads 112)
```

## `m0_compute_fill`（2026-12-20 已在 0x7D51 真机通过）

1. 编译上述 shader；`nx_cmd_emit_compute` 组装 86 dword compute 状态包，harness 补 1 个 MI_NOOP 对齐到 8 字节 + `MI_BATCH_BUFFER_END`（共 88 dword / 352 字节）。
2. 四个 4KB BO softpin：code=`0x400000`、input=`0x200000`、output=`0x300000`、batch=`0x100000`；对象表输出带 `EXEC_OBJECT_WRITE`，batch 最后。
3. Render 引擎 `EXECBUFFER2(NO_RELOC)` → `GEM_WAIT` → CPU 逐字节比较 256 字节（pattern `i*7+0x31`）。真机输出：`compute : code_live=336 bytes, output 0x31..0x2a readback ok`、`m0_compute_fill: ok`、`fill_exit=0`。
4. 命令顺序：`PIPE_CONTROL(pre: CS stall + HDC + RT + Depth + Untyped)` → `STATE_BASE_ADDRESS` → 同样 pre-flush → `PIPELINE_SELECT(GPGPU, MaskBits=0x93)` → `CFE_STATE(MaxThreads=112, OverDispatch=2)` → `COMPUTE_WALKER(SIMD16, threads=4, ExecutionMask=0xffff, EmitLocal=1)` → `PIPE_CONTROL(post: CS stall + HDC + Untyped)`。

## 接下来（M0 验收之后）

1. 把 `I915Device` 按 `backend/include/nx_backend.h` 包一层 C 接口（`nx_device_open` 等）；`nx_bo_alloc` 管 VA 池，`nx_bo_gpu_addr` 返回固定地址。
2. `nx_ring` 映射到引擎：`RENDER`/`COMPUTE` → `Engine::Render`，`COPY` → `Engine::Copy`（BLT）；Video/VideoEnhance 留给 M3 之后的异步队列。
3. 开始 M1：macOS Metal 设备插件 + `backend/xnu-i915` + `air-to-nir` compute 子集。
