# HANDOFF — NativeXe M3 桌面加速（当前基线：`m3-fix60`）

更新时间：2026-12-25 19:30（`m3-fix60` 已装机运行于 `WindowServer[10378]`，P0 已全部达成并提交检查点，详见 [docs/native/breakthrough-plan.md](docs/native/breakthrough-plan.md)）。工作区：`/Users/xiake/Desktop/nativexe`。
接手前先读本文件，再读 `AGENTS.md`、`docs/native/breakthrough-plan.md`、`docs/native/findings.md`（尤其 §20–§21）、`docs/native/architecture.md`、`docs/native/milestones.md`。

## 1. 当前目标与硬约束

- 唯一目标 GPU：Intel Arc 130T `8086:7D51`（Arrow Lake-H / Xe-LPG+ / GFX12.7），macOS 26.7.3（25G342）。
- 新代码只放 `native/`、`backend/`、`tests/`、`tools/nx/`、`docs/native/`；`shim/`、`xkpi/`、`kexts/` 除任务明确要求不改（本机无匹配已安装 kext 的源码树）。
- `native/` 下禁止 Vulkan、metal2vulkan、SPIR-V；`plugin/`、`translator/` 只读参考。
- 命名：`nx_`/`NX_`，类 `NX*`；新源文件首行 `SPDX-License-Identifier: BSD-2-Clause`；改接口同步改对应 `README.md`。
- 提交路径唯一：i915 softpin（`EXEC_OBJECT_PINNED|SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context；不编造 Mesa/genxml API。
- 真机红线：保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`；NMXAccel 使用中绝不 `kmutil unload`；重启 WindowServer 前必须征得用户确认；**绝不在 `nvmtl-allow.txt` 放行 `SecurityAgent`**；仓库与提交中绝不写入 sudo 密码。

## 2. 当前真机状态（`m3-fix60` 加速运行中）

- 当前加速桌面：`WindowServer[10378]`（`stage=7`、`agdc=1`、`fb=1`、`zcflip=1`、`debug.nvaccel_iop_zc_flips=26073/26073`、`debug.nvaccel_surface_gpu_on=0`、`debug.xegfx_gt_min=800`）。
- 已安装插件：`out/m3-fix60/metal/NXMTLDriver`（重签 `org.nativexe.NXMTLDriver`，`installed sha256: 109d38a4...`）。
  - 回滚备份：`/Library/XeGfx/backup-m1-plugin-20261225-192624`（`m3-fix59`）。
- 当前白名单 `/Library/GPUBundles/nvmtl-allow.txt`：
  - `-SecurityAgent` + `!*`（已实测顺利过登录屏并加载 24 种进程）。
  - 安全备份：`/Library/XeGfx/nvmtl-allow.txt.bak-allopen`（`!WindowServer`、`!Terminal`、`!System Information`）。
- 热关开关（无需重启 `WindowServer`）：
  - 关闭 `wsmark`：`sudo sysctl -w debug.nvaccel_surface_gpu_on=0`
  - 关闭 RT 定向 `IOSurface` 缓存：`sudo touch /Library/XeGfx/nosurfpin`
  - 关闭 `shmem` staging 缓存：`sudo touch /Library/XeGfx/noshmstage`（或仅关 seed 跳过：`noshmseed`）
  - 切换 `memcpy`：`sudo touch /Library/XeGfx/shmmemcpy`
- 已安装 kext：`XeGfx 0.0.48`、`XeGfxIntelFB 0.10.4`、`XeGfxAGDC 0.1.1`、`XeGfxAccel 0.9`（无匹配本地内核源码树，`/Library/Developer/KDKs/` 为空）。

## 3. 本阶段已证实的关键突破（详见 `findings.md` §21）

- **`m3-fix58`（未提交）**：`nx_compile.cpp` 4 槽并发 + 磁盘着色器缓存（`Terminal`/`System Information` 启动从 `11–28s` 降至 `< 0.5s`）；`_shmSlowSids` 记录 `(w, h, bpr, fmt)` 防 ID 复用污染；清理临时诊断代码。
- **`m3-fix59`（未提交，12/12 M3 离屏 PASS，当前装机）**：
  - 定量证实 `NXTexture.mm` 不 retain `IOSurfaceRef` 导致跨进程 `2880×1578` 每次 minor fault `7.0–7.9 ms`（`2.1–2.4 GB/s`），保活后同一 VA 复用降至 `1.04–1.37 ms`（`12.4–16.3 GB/s`）；
  - 实机 `m3-fix59`：`shm-bypass` `cp` 从 `7.6–31.0 ms` 降至 `4.4–5.8 ms`，被踢前 `exec` 从 `3.95–4.84 ms` 降至 `2.59–3.12 ms`，`19:19:50` 后 `0` 错误 / `0` 崩溃 / `0` panic；
  - `-[NXSurfaceBO dealloc]` 中 `_isShmem` `nx_bo *` 延后至 `_waitQueue` 回收/释放；
  - `NXDevice` 拦截 `newLibraryWithStitchedDescriptor:error:` 防 `CoreImage` 空指针 `SIGSEGV`（`WindowServer[4303]`）；
  - 确认 `debug.xegfx_gt_min=2000` 可将相同负载 `wait` 从 `5.7–5.9 ms` 降至 `4.1–4.5 ms`（-28%）。
- **`m3-fix60`（12/12 M3 PASS，当前装机，P0 完成）**：
  - 默认关闭 `shm-bypass -> GEM_USERPTR`（仅 `/Library/XeGfx/allowshmbypass` 可重开），`_shmSurfCache` 扩至 `256 MiB`；
  - 实机 `WindowServer[10378]`：`upF=0.0(0.0MB)`、`exec` 降至 **`1.15–1.54 ms`**（轻负载 `avg=2.02 ms`）、`shm-stat` 稳态 `cp≈2.38 ms`、`error:/draw-drop:/shm-bypass:` 均为 `0`；
  - `nx_compile.cpp` 缓存升级 `NXSC-v2|mesa-26.2.5`（移除 `__DATE__|__TIME__`），补齐 `st.st_size` / `EINTR` / `fork` fallback 存缓存 / `nir_serialize(..., false)`。
- **下一步（按 `docs/native/breakthrough-plan.md` P1 开始）**：`backend/xnu-i915` `d->next_va` VA 合并回收、评估 `gt_min` 升频、落地 `tests/m3_desktop`、连续 ≥ 1 小时稳定性验收。

## 5. 工作区与常用命令

- 当前未提交改动：`m3-fix58` + `m3-fix59`（`nx_compile.cpp`、`NXMetal.h`、`NXRender.mm`、`NXTexture.mm`、`NXDevice.mm` 及文档）。
- 构建：
  ```bash
  cd /Users/xiake/Desktop/nativexe
  NX_OUT=$PWD/out/m3-next MESA_SRC=$HOME/nx-deps/mesa-26.2.5 MESA_BUILD=$HOME/nx-deps/mesa-build \
  PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312 \
  bash native/metal/build.sh
  ```
- 状态与日志：
  ```bash
  sysctl debug.xegfx_stage debug.nvaccelfb debug.nvaccel_iop_ok debug.nvaccel_iop_zc_flips debug.nvaccel_surface_gpu_on debug.nvaccel_surface_gpu_timeouts debug.xegfx_gt_min debug.xegfx_gt_act
  /usr/bin/log show --last 5m --style compact --predicate 'process == "WindowServer" && eventMessage CONTAINS "NativeXe"' | grep -E "shm-stat:|shm-bypass:|batch-stat:|rt-surf-stat:|error:" | tail -n 30
  ls -lt /Library/Logs/DiagnosticReports/ | head -n 10
  ```
