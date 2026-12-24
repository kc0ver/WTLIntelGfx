# HANDOFF — NativeXe M3 桌面加速（阶段暂停点：`m3-fix35`）

更新时间：2026-12-25 01:02（开发阶段暂停，准备提交并推送当前代码与文档）。工作区：`/Users/xiake/Desktop/nativexe`。
接手前先读本文件，再读 `AGENTS.md`、`docs/native/findings.md`（尤其 §15–§16）、`docs/native/architecture.md`、`docs/native/milestones.md`、`docs/native/m3-handoff.md`。

## 1. 当前目标与硬约束

- 唯一目标 GPU：Intel Arc 130T `8086:7D51`（Arrow Lake-H / Xe-LPG+ / GFX12.7），macOS 26.7.3（25G342）。
- 新代码只放 `native/`、`backend/`、`tests/`、`tools/nx/`、`docs/native/`；`shim/`、`xkpi/`、`kexts/` 除任务明确要求不改。
- `native/` 下禁止 Vulkan、metal2vulkan、SPIR-V；`plugin/`、`translator/` 只读参考。
- 命名：`nx_`/`NX_`，类 `NX*`；新源文件首行 `SPDX-License-Identifier: BSD-2-Clause`；改接口同步改对应 `README.md`。
- 提交路径唯一：i915 softpin（`EXEC_OBJECT_PINNED|SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context；不编造 Mesa/genxml API。
- 真机红线：保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`；NMXAccel 使用中绝不 `kmutil unload`；重启 WindowServer 前必须征得用户确认；仓库与提交中绝不写入 sudo 密码。

## 2. 当前真机状态（`m3-fix35`，2026-12-25 01:02）

- 已安装插件：`m3-fix35`（`WindowServer` 运行中；`00:55:38` 打开地图崩溃后重启为 `pid=15272`）。
- 关键 `sysctl`（01:02 实测）：
  - `debug.xegfx_stage=7`、`debug.nvaccelfb=1`、`debug.nvaccel_iop_zcflip=1`、`debug.nvaccel_surface_gpu_on=1`（热开启，完整重启后 `arm-gpu.sh` 会恢复为 0）
  - `debug.nvaccel_surface_gpu_timeouts=3`
  - `debug.nvaccel_iop_xe_stats: surf=5 mark_us=9445(max=201121) flip_us=6(max=7661) latch_us=4306 dt_us=33330 cache=41355/15 async=21933 drop=0 fail=0`
- 热关开关（无需重启 WindowServer）：
  - 关闭 `wsmark`：`sudo sysctl -w debug.nvaccel_surface_gpu_on=0`
  - 关闭 RT 定向 `IOSurface` 缓存：`sudo touch /Library/XeGfx/nosurfpin`
- 已安装 kext（`kmutil showloaded` 此前确认）：`XeGfx 0.0.48`、`XeGfxIntelFB 0.10.4`、`XeGfxAGDC 0.1.1`、`XeGfxAccel 0.9`（内置 `'XGDR'` selector 1 `nvSurfMark` / selector 13 `nvSurfMarkSeq`）。
- `/Library/XeGfx/` 关键备份：`backup-m1-plugin-20261225-005317`（`m3-fix34`）、`backup-m1-plugin-20261225-002930`（`m3-fix33`）、`backup-m1-plugin-20261224-234532`（`m3-fix30`）、`backup-m1-plugin-20261224-223510`（`m3-fix25`）。

## 3. 本阶段已完成的内容（`m3-fix20` → `m3-fix35`）

- **`m3-fix20`**：修复 `3DSTATE_CLIP.NonPerspectiveBarycentricEnable`，彻底消除 8×8 均匀色块花屏；桌面液态玻璃正常显示。
- **`m3-fix33`**：
  - 修复 `m3-fix31` 锁屏梯形/竖线伪影：将 `3DSTATE_URB_ALLOC_*` 移回 `if (!skip_ps)` 之外（VS URB 大小随 draw 变化）。
  - 回退 `m3-fix32` 通用 64 项 / 512 MiB `NXSurfaceBO` 缓存：该缓存因 XNU 缺乏 `mmu_notifier` 长期 pin 客户端临时 IOSurface，2 分钟即触发 `pmap_recycle_page` panic（`Kernel-2026-12-25-000110.panic`）。
- **`m3-fix34`**：
  - `backend/xnu-i915` 拆分 `d->lock`：仅保护 `next_va`、`bo->map` 与 `EXECBUFFER2` 提交，将 `GEM_CREATE`/`GEM_USERPTR`/`GEM_CLOSE`/`MUNMAP`/`GEM_WAIT` 移出锁外。
  - 新增 `nx_ws_surface_mark`（`'XGDR'` selector 1）与 `nx_submit` 的 `exec_us`/`wait_us` 耗时输出；发现旧路径每批约一半耗时（5.2–6.7 ms）卡在 `EXECBUFFER2` 内。
- **`m3-fix35`**：
  - 定向 `RenderTarget` `IOSurface` 缓存（仅缓存 WindowServer 的 `MTLTextureUsageRenderTarget`，上限 8 项 / 192 MiB，支持 `/Library/XeGfx/nosurfpin` 热关）；`exec` 从 5.2–6.7 ms 降至典型 1.0–3.0 ms（重负载 4–7 ms）。
  - `backend` 拆分 `nx_submit_async()` + `nx_wait_handle()`；`NXDevice` 新增 `_waitQueue` 与 3 槽 scratch ring，异步执行 `GEM_WAIT`、释放槽位、更新 `wsmark` 与完成回调。
  - `native/nir-to-xe` 将 `nir_intrinsic_load_num_workgroups` 降级到 `InlineData[2..4]`（强制 `uses_buffer_table=1`），导出 `uses_num_workgroups` / `uses_barrier`；`native/xe-cmd` 补齐 `slm_bytes` → `SharedLocalMemorySize` 与 `uses_barrier` → `NumberOfBarriers = BARRIER_SIZE_B1`（`BarrierEnable = false`）。离线真机执行 `compute_average_luma` 输出逐分量正确。
- **当前真机主观体验（`m3-fix35`）**：
  - 鼠标拂过 Dock 栏流畅度明显进步，输入法不再卡顿；
  - 滚网页和拖窗口有微小进步，距离日用稳定 60 Hz 仍有差距。

## 4. 关键未决问题（下次恢复时按此排查）

1. **打开「地图」App 仍导致 WindowServer `SIGABRT`**：
   - 最新崩溃报告：`/Library/Logs/DiagnosticReports/WindowServer-2026-12-25-005538.ips`（`COREANIMATION`，`function=compute_average_luma`，栈顶 `CA::OGL::MetalContext::get_compute_pipeline`）。
   - 统一日志显示崩溃前一刻（`00:55:37.301`）仅输出 `newFunctionWithDescriptor: class=MTLFunctionDescriptor name=compute_average_luma specialized=- constants=0`，随后**无** `NativeXe` 错误日志即终止。下次需核查 WindowServer 实际走的 compute pipeline 创建/编译路径并补日志。
2. **拖动「系统信息」窗口存在视觉暂留**：部分窗口内容停留在屏幕上（残影），成因尚未排查（怀疑与局部更新、`wsmark`、RT 缓存复用或 `zcflip` 时序有关，未验证）。
3. **「终端」客户端区域与「系统信息」左侧栏文字缺失**：已知未修（按用户要求暂缓）。恢复后可对比上游 `samwu07/xegfx-thinkbook14plus-mtl` 的 `memoryBarrierWithScope:` / `textureBarrier` 快照刷新及 `bytesPerRow % 32` 线性纹理视图对齐方案。
4. **帧率距稳定 60 Hz 仍有差距**：
   - `rt-surf-stat` 在 `pid=15272` 的 00:57:45–00:58:59 期间 `misses` 飙升至 `4901`（`held=8 bytes=16–49MB`），随后稳定在 `4901`；说明 8 项上限在多窗口场景存在淘汰抖动。
   - 未缓存的 `ShaderRead` 客户端 IOSurface 每次仍走 `GEM_USERPTR`，`exec_us` 仍在 1–4 ms（重负载可达 7 ms）。
   - `batch-stat` 典型 `wait_us` 在 0.9–5.0 ms；01:01:01 记录一次 `r_slice=6`。
5. **稳定性验收尚未完成**：尚未进行 ≥ 1 小时无 panic、无 WindowServer 崩溃连续运行；`XeGfx 0.0.48` 在无 `mmu_notifier` 的 XNU 下若客户端 surface 竞争仍存在历史 `pmap_recycle_page` 风险。

## 5. 工作区改动范围（待提交推送）

- `backend/`：`include/nx_backend.h`、`xnu-i915/src/{nx_backend_xnu.cpp,nx_xnu_ioctl.cpp,nx_xnu_ioctl.h}`、`README.md`、`xnu-i915/README.md`
- `native/nir-to-xe/`：`include/nx_compile.h`、`src/nx_compile.cpp`、`README.md`
- `native/xe-cmd/`：`include/nx_cmd.h`、`src/{nx_cmd_buffer.cpp,nx_state_compute.cpp,nx_state_render.cpp}`、`README.md`
- `native/metal/`：`src/{NXMetal.h,NXDevice.mm,NXRender.mm,NXCommandBuffer.mm,NXTexture.mm,NXBlit.mm,NXProtocolStub.mm}`、`README.md`
- `tests/`：`build_m3.sh`、`m3_quartzcore.m`、`m3_tex_draw.m`、`m3_texture_sampler.m`、`m3_urb_transition.m`、`README.md`
- `tools/nx/onscreen-watch.sh`
- `kexts/`（既有未提交改动，本轮未修改）：`XeGfxAGDC/nvrm-agdc.cpp`、`XeGfxIntelFB/intelfb.cpp`
- `docs/native/`：`architecture.md`、`findings.md`、`m3-handoff.md`、`milestones.md` 与本文件 `HANDOFF.md`

## 6. 常用构建与取证命令

```bash
# 构建 M3（需本机 ~/nx-deps）
cd /Users/xiake/Desktop/nativexe
NX_OUT=$PWD/out/m3-next MESA_SRC=$HOME/nx-deps/mesa-26.2.5 MESA_BUILD=$HOME/nx-deps/mesa-build \
PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312 \
bash tests/build_m3.sh

# 查看运行时统计与崩溃
sysctl debug.xegfx_stage debug.nvaccelfb debug.nvaccel_iop_zcflip debug.nvaccel_surface_gpu_on debug.nvaccel_surface_gpu_timeouts debug.nvaccel_iop_xe_stats
/usr/bin/log show --last 10m --style compact --predicate 'process == "WindowServer" && composedMessage CONTAINS "NativeXe"' | tail -n 50
ls -lt /Library/Logs/DiagnosticReports/ | head -n 10
```
