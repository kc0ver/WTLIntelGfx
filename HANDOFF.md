# HANDOFF — NativeXe M3 桌面加速（当前基线：`m3-fix51`）

更新时间：2026-12-25 16:25（`m3-fix48` 彻底修复 3 个长期桌面画面 bug，`m3-fix49` 补齐 `NX_VERTEX_USHORT2`，`m3-fix50` 扩 `_shmSlowSids` 至 128 槽，`m3-fix51` 开启 `CA_FORCE_TRIPLE_BUFFERED_LATENCY` 并已装机验证）。工作区：`/Users/xiake/Desktop/nativexe`。
接手前先读本文件，再读 `AGENTS.md`、`docs/native/findings.md`（尤其 §15–§20）、`docs/native/architecture.md`、`docs/native/milestones.md`、`docs/native/m3-handoff.md`。

## 1. 当前目标与硬约束

- 唯一目标 GPU：Intel Arc 130T `8086:7D51`（Arrow Lake-H / Xe-LPG+ / GFX12.7），macOS 26.7.3（25G342）。
- 新代码只放 `native/`、`backend/`、`tests/`、`tools/nx/`、`docs/native/`；`shim/`、`xkpi/`、`kexts/` 除任务明确要求不改（用户已确认无匹配已安装 kext 的源码树）。
- `native/` 下禁止 Vulkan、metal2vulkan、SPIR-V；`plugin/`、`translator/` 只读参考。
- 命名：`nx_`/`NX_`，类 `NX*`；新源文件首行 `SPDX-License-Identifier: BSD-2-Clause`；改接口同步改对应 `README.md`。
- 提交路径唯一：i915 softpin（`EXEC_OBJECT_PINNED|SUPPORTS_48B_ADDRESS`）+ `I915_EXEC_NO_RELOC` + context；不编造 Mesa/genxml API。
- 真机红线：保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`；NMXAccel 使用中绝不 `kmutil unload`；重启 WindowServer 前必须征得用户确认；仓库与提交中绝不写入 sudo 密码。

## 2. 当前真机状态（关机前安全软件桌面，已回退 `m3-fix45`）

- 系统已于 `12:51` 硬重启回到安全软件桌面（`WindowServer[201]`，GPU 栈未加载，`/Library/XeGfx/autostart.disabled` 完好）。
- 已安装插件：已从 `/Library/XeGfx/backup-m1-plugin-20261225-123657` 回退至 **`m3-fix45`**（`sha256: ff9424d2640b7a9143162f7524877d194d617a2936d4aafd7df96b32a2086604`），与当前仓库源码一致；`nvmtl-allow.txt` 为 `!WindowServer`。
- `m3-fix45` 实机表现（回退前 `WindowServer[22759]`，稳定运行 34 分钟 0 panic / 0 错误）：
  - `upF=0.5 (8.7 MB)`、`exec=2.7–3.2 ms`、`rt-surf-stat` 命中率 `99.6%`（`held=20 bytes=141MB`）；
  - `debug.nvaccel_iop_xe_stats: drop=0 fail=0 async=136989`（会话内 `nvaccel_surface_gpu_timeouts` 累至 `29`）。
- 热关开关（无需重启 WindowServer）：
  - 关闭 `wsmark`：`sudo sysctl -w debug.nvaccel_surface_gpu_on=0`
  - 关闭 RT 定向 `IOSurface` 缓存：`sudo touch /Library/XeGfx/nosurfpin`
  - 关闭 `shmem` staging 缓存：`sudo touch /Library/XeGfx/noshmstage`（或仅关 seed 跳过：`noshmseed`）
- 已安装 kext：`XeGfx 0.0.48`、`XeGfxIntelFB 0.10.4`、`XeGfxAGDC 0.1.1`、`XeGfxAccel 0.9`（无匹配本地内核源码树，`/Library/Developer/KDKs/` 为空）。

## 3. 本阶段已完成的内容（`m3-fix36` → `m3-fix45`，`m3-fix46` 已回退）

- **`m3-fix36` / `m3-fix37`**：补齐 2 参数 `newComputePipelineStateWithDescriptor:error:` 与零拷贝 `newTextureViewWithPixelFormat:...`，**彻底修复打开「地图」导致 WindowServer `SIGABRT` 与 Dock 背景消失**；RT 缓存扩至 32 项 / 192 MiB（命中率 99%+）；新增 `NX_CMD_DRAW_SKIP_URB_ALLOC` 与 `memoryBarrierWithScope:`/`textureBarrier`；线性视图行距放宽至 `% 32`。
- **`m3-fix38`**：增加分项 `batch-stat`（`enc/exec/q/wait/urb/upF/upC`）。
- **`m3-fix40` / `m3-fix41`**：修复 `m3-fix39` 的 `-O2` ARC 递归 `os_unfair_lock` panic（`(__bridge_retained CFTypeRef)` + 锁外 `CFRelease`）；加入 SSE2 `movntdq`（`nx_stream_copy_wc()`）与 `shm-bypass`。
- **`m3-fix42`**：常量包跳过试验出现黑块已回退。
- **`m3-fix43`**：补齐硬件纹理 `swizzle`（`has_swizzle`/`swizzle[4]` → `isl_view.swizzle`）与 `wait-top:` 打点，确认 `A8Unorm`/swizzle/`replaceRegion:` 非缺失文字根因。
- **`m3-fix44` / `m3-fix45`**：`m3-fix44` 增量 dirty-rect `copyPs` 虽将 `wait-top` 降 20%，但无法消除残影/闪烁；`m3-fix45` 回退多级 mip GPU `copyPs` 与局部 dirty-rect `copyPs`，将 `wantShmStage` 上限放宽至 `< 24 MiB` 并改为 `recopy >= 4 ms` 1 次即旁路（12/12 M3 离屏 PASS，34 min 真机稳定）。
- **`m3-fix46`（已完整回退）**：2 步 `PIPE_CONTROL`（`WriteImmediateData` 写 `state_bo + 0x1A00` + `DepthStallEnable`）+ `Scheduled` 延后至提交后 + `_shmSlowSids[64]`，离线 12/12 PASS 但重启 `WindowServer[29128]` 约 12s 后冻结（`Retired/Kernel-2026-12-25-125113.panic`，`mp_kdp_enter()` NMI pending cpus 0 1）。已回退系统插件与仓库源码。

## 4. 关键已解决与未决问题

- **已彻底解决（`m3-fix48`，默认开启 `shm` 缓存 + `wsmark=1` 验证通过）**：
  - 上半屏视觉暂留（锯齿阶梯残影）、访达左上角 Liquid Glass 高光闪烁、锁屏回车背景加深。
  - **真凶**：`NXRender.mm:335` 单 encoder 64-draw 硬上限静默丢弃（`draw-gt64:` 实测 1 分钟命中 `com.apple.coreanimation.assembly-encoder` 16+ 次）。
- **未决问题**：
  1. **「终端」正文与「系统信息」左侧栏文字缺失**（已排除 `A8Unorm` 格式不支持、自定义 `swizzle`、`replaceRegion` 丢弃）。
  2. **M3 正式闭环门槛**：`m3_desktop` 验收用例与连续 ≥ 1 小时无 panic / 无 WS 崩溃稳定性跑测；`backend/xnu-i915` `d->next_va` 仍为只增不回收。
  3. **内核边界问题（缺源码，暂缓）**：鼠标指针切换破碎（`XeGfxIntelFB 0.10.4` 单缓冲光标）；`pmap_recycle_page` / `Metadata` zone page fault（`Kernel-2026-12-25-154645.panic` 发生于 `noshmstage=1` 期）。
  4. **M4 性能优化方向**：`_shmSlowSids` 已在 `m3-fix50` 扩至 128；独立验证 `CA_FORCE_TRIPLE_BUFFERED_LATENCY`（`idx=191`）；基于 RT 绑定脏区的增量 `copyPs`；`std::map` 双向合并 VA 分配器；独立 `sync_bo`（`WriteImmediateData`）+ 带 `seqno` 保护的通用 BO 池；带完整 cache key 的原子磁盘着色器缓存。
  5. **已知纠正**：`Private` 离屏颜色 RT 默认开 Tile4 已实现（`NXTexture.mm` `s_tile4=true`）；`_snapshotCache` 键无 `tiled` 且 `levels==1` 统一建为 Tile4，并非 linear/Tile4 互相踢出。

## 5. 工作区说明

- `HEAD` 已包含 `m3-fix36`–`m3-fix45` 全部已验证 `native/` 改动与文档更新；`m3-fix46` 已从源码和系统 bundle 回退。
- `kexts/` 未修改。

## 6. 常用构建与取证命令

```bash
# 构建 M3（需本机 ~/nx-deps）
cd /Users/xiake/Desktop/nativexe
NX_OUT=$PWD/out/m3-next MESA_SRC=$HOME/nx-deps/mesa-26.2.5 MESA_BUILD=$HOME/nx-deps/mesa-build \
PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312 \
bash native/metal/build.sh

# 查看运行时统计与崩溃
sysctl debug.xegfx_stage debug.nvaccelfb debug.nvaccel_iop_zcflip debug.nvaccel_surface_gpu_on debug.nvaccel_surface_gpu_timeouts debug.nvaccel_iop_xe_stats
/usr/bin/log show --last 10m --style compact --predicate 'process == "WindowServer" && eventMessage CONTAINS "NativeXe"' | tail -n 50
ls -lt /Library/Logs/DiagnosticReports/ | head -n 10
```
