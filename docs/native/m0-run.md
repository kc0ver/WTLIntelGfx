# M0 实测记录：Linux i915 提交探针（0x7D51）

日期：2026-12-20
状态：**M0 全部通过（`m0_submit` / `m0_compile_cs` / `m0_compute_fill`，2026-12-20，`8086:7D51` 真机）**；macOS/M1 代码已落地，真机 GPU 验收见 `tests/README.md`。

## 环境

- 系统：Ubuntu 26.04.1 LTS Live（`BOOT_IMAGE=/casper/vmlinuz`），x86_64
- 内核：`7.0.0-30-generic #30-Ubuntu SMP PREEMPT_DYNAMIC Fri Jul 31 18:22:54 UTC 2026`
- 编译器：`g++ (Ubuntu 15.2.0-16ubuntu1) 15.2.0`
- 代码：`kc0ver/WTLIntelGfx` `main` @ `22499e4`
- 显卡：`00:02.0 VGA compatible controller [0300]: Intel Corporation Arrow Lake-P [Arc Pro 130T/140T] [8086:7d51] (rev 03)`
- 内核驱动：`i915`（`/dev/dri/renderD128` 可读写；内核同时加载了 `xe` 模块，但设备由 `i915` 接管）

## 命令与结果

```bash
make -C ~/nativexe-m0/backend/linux-i915 clean all
~/nativexe-m0/backend/linux-i915/nx_i915_probe; echo "probe_exit=$?"
```

```text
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
probe_exit=0
```

## M0 完整链路（2026-12-20 真机通过）

在 `~/nativexe-m0`（`main` @ `82fe169`）上，Mesa 26.2.5 静态库构建完成后：

```bash
make -C backend/linux-i915 clean all
./backend/linux-i915/nx_i915_probe m0_compile_cs
./backend/linux-i915/nx_i915_probe m0_compute_fill; echo "fill_exit=$?"
```

```text
m0_compile_cs: ok
code_size  : 336 bytes
simd       : 16 (dispatch width 16, threads 4, mask 0xffff)
grf        : 128
slm        : 0 bytes
local_size : 64 x 1 x 1 (glid mask 0x1, max_threads 112)
chipset    : 0x7d51
compute    : code_live=336 bytes, output 0x31..0x2a readback ok
m0_compute_fill: ok
fill_exit=0
```

这证明 NIR → Mesa `brw_compile` → Xe-LPG 机器码 → genxml（`STATE_BASE_ADDRESS` / `PIPELINE_SELECT(GPGPU)` / `CFE_STATE` / `COMPUTE_WALKER`）→ i915 softpin execbuffer（render 引擎）→ GuC → GPU 执行 → CPU 读回 256 字节逐字节一致的整条 M0 链路已在 0x7D51 真机跑通。输出首尾字节 `0x31` / `0x2a` 与 pattern `i*7+0x31` 一致。

## dmesg 摘录（启动相关）

```text
i915 0000:00:02.0: [drm] Found meteorlake (device ID 7d51) integrated display version 14.00 stepping D0
i915 0000:00:02.0: [drm] VT-d active for gfx access
i915 0000:00:02.0: [drm] Finished loading DMC firmware i915/mtl_dmc.bin (v2.23)
i915 0000:00:02.0: [drm] GT0: GuC firmware i915/mtl_guc_70.bin version 70.53.0
i915 0000:00:02.0: [drm] GT0: GUC: submission enabled
i915 0000:00:02.0: [drm] GT0: GUC: SLPC enabled
i915 0000:00:02.0: [drm] GT0: GUC: RC enabled
i915 0000:00:02.0: [drm] GT1: GuC firmware i915/mtl_guc_70.bin version 70.53.0
i915 0000:00:02.0: [drm] GT1: HuC firmware i915/mtl_huc_gsc.bin version 8.5.4
i915 0000:00:02.0: [drm] GT1: HuC: authenticated for clear media
i915 0000:00:02.0: [drm] GT1: GUC: submission enabled
i915 0000:00:02.0: [drm] GT1: GUC: SLPC enabled
i915 0000:00:02.0: [drm] GT1: GUC: RC enabled
i915 0000:00:02.0: [drm] Protected Xe Path (PXP) protected content support initialized
i915 0000:00:02.0: [drm] *ERROR* [CRTC:150:pipe A] DSB 0 poll error
i915 0000:00:02.0: [drm] Registered 4 planes with drm panic
[drm] Initialized i915 1.6.0 for 0000:00:02.0 on minor 1
fbcon: i915drmfb (fb0) is primary device
i915 0000:00:02.0: [drm] fb0: i915drmfb frame buffer device
i915 0000:00:02.0: [drm] GT1: Loaded GSC firmware i915/mtl_gsc_1.bin (cv1.0, r102.1.15.1926, svn 1)
i915 0000:00:02.0: [drm] GT1: HuC: authenticated for all workloads
i915 0000:00:02.0: [drm] PHY A failed to request refclk
```

## 结论与待观察项

- `I915_PARAM_HAS_EXEC_SOFTPIN` 在 7D51 的 i915 上为 `1`，render 引擎存在，softpin + `MI_STORE_DWORD_IMM` 提交经 GuC 完成并由 CPU 读回 `0x4e580001`，`GEM_WAIT` 正常返回。
- i915 将该设备标为 `meteorlake (device ID 7d51)`、`display version 14.00 stepping D0`，与上游 `7D55` 的 display version 14 一致。
- GuC（`70.53.0`）、HuC、DMC、GSC 固件均加载成功，GuC submission/SLPC/RC 已启用。
- 启动日志中有 `[CRTC:150:pipe A] DSB 0 poll error` 和 `PHY A failed to request refclk`，属于显示相关的观察项；本次提交探针不受影响，后续 M2 显示/上屏阶段需要重点核对。
- 2026-12-20 后续：`m0_compile_cs` 与 `m0_compute_fill` 已在同一台 0x7D51 真机上通过，M0 三个验收用例全部 PASS。
