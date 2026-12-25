# HANDOFF — NativeXe（M3 已结项，进入 M4；当前装机：`m3-fix61`）

更新时间：2026-12-25 20:05（**M3 按用户决策在 ~27 分钟实测稳定后结项通过**；`m3-fix62` 已离线提交 `61600ad` 待装机）。工作区：`/Users/xiake/Desktop/nativexe`。
接手前先读本文件，再读 `AGENTS.md`、`docs/native/breakthrough-plan.md`、`docs/native/findings.md`（尤其 §20–§21）、`docs/native/architecture.md`、`docs/native/milestones.md`。

## 1. 当前目标与硬约束

- 唯一目标 GPU：Intel Arc 130T `8086:7D51`（Arrow Lake-H / Xe-LPG+ / GFX12.7），macOS 26.7.3（25G342）。
- 新代码只放 `native/`、`backend/`、`tests/`、`tools/nx/`、`docs/native/`；`shim/`、`xkpi/`、`kexts/` 除任务明确要求不改（本机无匹配已安装 kext 的源码树）。
- `native/` 下禁止 Vulkan、metal2vulkan、SPIR-V；`plugin/`、`translator/` 只读参考。
- 命名：`nx_`/`NX_`，类 `NX*`；新源文件首行 `SPDX-License-Identifier: BSD-2-Clause`；改接口同步改对应 `README.md`。
- 提交路径唯一：i915 softpin（`EXEC_OBJECT_PINNED|SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context；不编造 Mesa/genxml API。
- 真机红线：保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`；NMXAccel 使用中绝不 `kmutil unload`；重启 WindowServer 前必须征得用户确认；**绝不在 `nvmtl-allow.txt` 放行 `SecurityAgent`**；仓库与提交中绝不写入 sudo 密码。

## 2. 当前真机状态（软件安全模式——`21:10:23` 内核 panic 重启后）

- 当前状态：**软件安全模式**（`/Library/XeGfx/autostart.disabled` 生效，内核未加载 `XeGfx`，`WindowServer[204]`，`onscreen-watch[306]`）。
- 最近 panic：`Retired/Kernel-2026-12-25-211023.panic`（`Zone: maps` `use-after-free`，同 `204605.panic` `Zone: VM map nodes` `xg_vm_map_ranges` UAF；`m4-fix66` 的 `g_nx_vm_lock` 仅能防单进程竞态，无法防 `!*` 跨进程 `XeGfx 0.0.48` 内核 `vm_map` 损坏）。
- 磁盘已安装插件：`out/m4-fix66/metal/NXMTLDriver`（重签 `org.nativexe.NXMTLDriver`，sha256 `ac840895...`）。
  - 回滚备份：`/Library/XeGfx/backup-m1-plugin-20261225-205532`（`m4-fix65`）、`/Library/XeGfx/backup-m1-plugin-20261225-204059`（`m4-fix64`）、`/Library/XeGfx/backup-m1-plugin-20261225-203632`（`m4-fix63`）。
- `m4-fix66` 实机已证实收益（`WindowServer[3254]`）：`vm-stat` `pool_hit=1454/1654`（**87.9%**，`munmap=0 remap=0 evict=0 held=17/5MB`），`exec` 从 `1150–1540 µs` 骤降至 **`390–585 µs`（-60%）**，叠加 `gt_min=2000` 桌面 `d=27.4–40.8` `avg=2.28–2.92 ms`。
- 当前白名单 `/Library/GPUBundles/nvmtl-allow.txt`：已收紧回 **`!WindowServer` / `!Terminal` / `!System Information`**（原 `!*` 备份于 `/Library/XeGfx/nvmtl-allow.txt.bak-m4-allopen`）。
- 离线构建产物：`out/m4-fix67/metal/NXMTLDriver`（P2.3 跳过批内不变 `3DSTATE_*` 与 `intel_get_urb_config` + 清理 `copy-who:`；软件模式下尚未安装与硬件回归）。
- 待排查视觉问题：见 `docs/native/breakthrough-plan.md` §4（三色按钮、Safari 下载按钮、Dock 右键菜单无模糊、日历图标缺失等）。
- 当前白名单 `/Library/GPUBundles/nvmtl-allow.txt`：
  - `-SecurityAgent`、`-iconservicesagent`、`!*`（`Spotlight` 已重新放行，用户确认「应用程序」图标已显示）。
  - 安全备份：`/Library/XeGfx/nvmtl-allow.txt.bak-allopen`（`!WindowServer`、`!Terminal`、`!System Information`）。
- 热关开关（无需重启 `WindowServer`）：
  - 关闭 `wsmark`：`sudo sysctl -w debug.nvaccel_surface_gpu_on=0`
  - 恢复默认最低频率：`sudo sysctl -w debug.xegfx_gt_min=800`
  - 关闭懒同步脏瓦片位图：`sudo touch /Library/XeGfx/nolazysnap`
  - 关闭 RT 定向 `IOSurface` 缓存：`sudo touch /Library/XeGfx/nosurfpin`
  - 关闭 `shmem` staging 缓存：`sudo touch /Library/XeGfx/noshmstage`（或仅关 seed 跳过：`noshmseed`）
  - 关闭多脏区列表：`sudo touch /Library/XeGfx/nodirtylist`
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
  - 6 分钟稳态 `WindowServer[10378]`：`upF=0.0(0.0MB)`、`exec=0.98–1.28 ms`、`avg=5.23–6.16 ms`、`rt-surf-stat=99.5%`、`shm-stat` 4,500 次 `17.2 MB` 均值 `2.60 ms`（`byp=0`、`skip=0`）、`error:/draw-drop:/shm-bypass:` 均为 `0`；
  - `nx_compile.cpp` 缓存升级 `NXSC-v2|mesa-26.2.5`（移除 `__DATE__|__TIME__`），补齐 `st.st_size` / `EINTR` / `fork` fallback 存缓存 / `nir_serialize(..., false)`。
- **`m3-fix61`（M3 结项基线，12/12 M3 PASS，~27 分钟零崩溃零 panic）**：
  - `19:37:45 → 20:04:43`（+37,119 帧）：`rt-surf-stat=99.9%`、`shm-stat` `35,000` 次均值 `2.34 ms`（`byp=0`、`upF=0.0`）、`exec=1.35–1.58 ms`、`avg=5.89–6.93 ms`、`drop=0 fail=0 timeouts=0`、`0 error / 0 draw-drop / 0 shm-bypass`。
- **`m3-fix62`（已离线构建并提交 `61600ad`，待装机进入 M4）**：
  - `I915_EXEC_BLT` / `GFX125_XY_BLOCK_COPY_BLT` 原语（`m3_blt_copy` 真机全 `bad=0`）+ 接入 `NXBlit.mm`；
  - 补齐 `MTLPixelFormatRGB10A2Unorm (90)`（`ISL_FORMAT_R10G10B10A2_UNORM`）。
- **下一步（M4）**：装机验证 `m3-fix62`（并测移除 `-Spotlight` / `-iconservicesagent` 效果），然后推进 P2.2b（`copyPs` / `BLT` / `RENDER`）、P2.3（增量 `3DSTATE_*` + persistent batch pool）、P2.4（真异步 fence）及 `gt_min` 动态策略。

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
