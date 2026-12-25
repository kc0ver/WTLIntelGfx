# NativeXe 破局方案（退出死区、关门 M3、迈向 M4）

> 创建时间：2026-12-25（基线：`m3-fix59` 实机运行于 `WindowServer[8290]`）。
> 本文件是接下来工作的**唯一路线图与检查表**，避免在后续会话/重启中遗忘已证实的根因或重新回到“改启发式阈值 → 上屏赌 panic”的死区。
> 实测依据见 [findings.md](findings.md) §20–§21，日常交接见 [../../HANDOFF.md](../../HANDOFF.md)。

## 1. 核心判断：主路线没错，错在“外围工程重心”

- **没有想错的部分**：`AIR → NIR → Xe-LPG ISA → genxml → i915 softpin` 主路线已经跑通（对齐 `UniXNU/NativeMetal` 的 `AIR → NIR → IR3 → PM4`）。CPU 编码 `enc` 仅 `0.25–0.45 ms`（占批耗时 ~4%），桌面与液态玻璃渲染正确，内核零拷贝翻页 `debug.nvaccel_iop_zc_flips` 已在真机生效（非早期文档误以为的“纯拷屏”）。
- **真正让我们困在死区里的 4 个盲点**：
  1. **客户端 `IOSurface` 慢 7.6 倍的 1 行根因**：[NXTexture.mm](../../native/metal/src/NXTexture.mm) 原先 `hit->_surface = NULL` 不 retain `IOSurfaceRef`，导致 `WindowServer` 跨进程每次重新 `IOSurfaceLookup` 都 unmap 并 minor fault 4,440 页（**`7.0–7.9 ms` / `2.1–2.4 GB/s`**），而保活 1 份引用后同一虚拟地址复用，稳态仅 **`1.09–1.37 ms`（`12.4–16.3 GB/s`）**。
  2. **`shm-bypass` 正在自残**：它源于 `m3-fix41` 还没修冷 BO fault 与跨进程 unmap fault 的时期；现在 `2880×1580` 拷贝已降到 `4.4–5.8 ms`（仅在 `seed` 变化时发生），但 `4.0 ms` 阈值仍把它永久踢回 `GEM_USERPTR`，换来的是**每帧** `EXECBUFFER2` 多吃 `3.6–5.9 ms`（`upF=0.5 / 8.7MB`）外加必爆的 `pmap_recycle_page` / `zone_require` panic（`Kernel-2026-12-25-162905.panic`、`183949.panic`）。
  3. **GPU 带宽墙与帧间 `RC6` 爬坡**：相同负载 `d=24.5 bo=38.5 cp=4.0(9.9M)` 下，`debug.xegfx_gt_min` 从 `800` 提至 `2000` 可把 GPU `wait` 从 **`5.71–5.91 ms` 降到 `4.09–4.47 ms`（-28%）**；剩下 ~4.1 ms 已逼近 LPDDR5X 带宽墙（`px=37.7/10.4M + cp=4.0(9.9M)` ≈ 272 MB/batch），大头是 3D `RENDER` 引擎跑全屏 `copyPs`。
  4. **底层设施欠账**：`backend/xnu-i915` 的 `d->next_va` 只增不回收；没有 `vram_tag`（同 GPU 渲染的客户端 ↔ `WindowServer` 仍在重复拷贝）；`nx_compile.cpp` 缓存 key 混入 `__DATE__|__TIME__` 导致每次重编插件都清空磁盘缓存并触发 `11.7s` `Xgc` 登录风暴。

## 2. 分阶段执行单（严格按顺序推进，不跳步）

### P0：`m3-fix60` — 立刻切断 `GEM_USERPTR` 自残回路与缓存失效（最高优先级）

目标：**把客户端 `IOSurface` 彻底留在 `shm` staging，把 `upF` 打到 `0.0 MB`、`exec` 打回 `~1.1 ms`，消除客户端 `USERPTR` panic 诱因，并修好着色器缓存复用。**

- [x] **P0.1 默认关闭 `shm-bypass -> GEM_USERPTR`**（[NXTexture.mm](../../native/metal/src/NXTexture.mm)）
  - 已改为仅当 `/Library/XeGfx/allowshmbypass` 存在时才启用回退；`_shmSurfCache` 字节上限提至 `256 MiB`；`shm-stat:` 提前至第 `50` / `200` / 每 `500` 次。
  - 实机证实后 300 次稳态拷贝均值已降至 **`2.38 ms`（`16.7 MB ≈ 7.0 GB/s`）**，`byp=0`、`shm-slow(kept)` 仅登录初期 6 次（`n=5`）。
- [x] **P0.2 加固 `nx_compile.cpp` 磁盘着色器缓存**（[nx_compile.cpp](../../native/nir-to-xe/src/nx_compile.cpp)）
  - 已升级至 `NXSC-v2|mesa-26.2.5`（移除 `__DATE__|__TIME__`），补齐 `st.st_size` 校验、`EINTR` 重试、`pipe()/fork()` 回退存缓存与 `nir_serialize(..., false)`。
- [x] **P0.3 验证与提交**（`m3-fix60`：12/12 M3 PASS，实机 `WindowServer[10378]`：`upF=0.0(0.0MB)`、`exec=1.15–1.54 ms`、`error:/draw-drop:/shm-bypass:` 均为 `0`，已提交检查点）

### P1：M3 正式关门 — 长跑稳定性 + `m3_desktop` 验收

目标：**完成 M3 全部硬验收条件，正式宣布 M3 收官。**

- [ ] **P1.1 ppGTT VA 回收**（[backend/xnu-i915/src/nx_backend_xnu.cpp](../../backend/xnu-i915/src/nx_backend_xnu.cpp)）
  - 将 `d->next_va` 单调只增 bump allocator 改为带合并的 free-list（按 `1 MiB` 对齐回收），防止长跑会话永久泄漏 ppGTT 虚拟地址。
- [ ] **P1.2 评估 SLPC `gt_min` 升频策略**
  - 实测 `debug.xegfx_gt_min=2000` 让 GPU `wait` 降 28%（`5.8 ms → 4.2 ms`）。在 P0 消掉 `exec=4 ms` 后复测 `gt_min=800` vs `1600` vs `2000` 的帧率、功耗与温度表现，决定是否纳入默认启动参数或按活跃状态动态调节。
- [ ] **P1.3 落地 `tests/m3_desktop` 验收脚本**
  - 自动化采集与断言：`WindowServer` 存活时间、`mapped=5`、`stage=7`、`agdc=1`、`fb=1`、`zcflip=1`、`drop=0`、`fail=0`、`timeouts`、`0` 条新 `.ips` / `.panic`、周期性 `batch-stat` / `shm-stat` / `rt-surf-stat` 摘要。
- [ ] **P1.4 连续 ≥ 1 小时真机稳定性验收**
  - 在日常桌面负载（`WindowServer` + `Terminal` + `System Information` + Electron/浏览器等，按当时稳定的白名单策略）连续运行 ≥ 1 小时，无 `pmap_recycle_page` / `zone_require` panic、无 `WindowServer` 崩溃、无画面退化 → **标记 M3 完成**。

### P2：M4 质变 — 对齐同类项目核心架构

参考来源：`UniXNU/NativeMetal`（`SubmitManifestFlex` / 零拷贝 IOVA / UBWC）、`NullMoth/nvidia-macos-driver`（本仓库只读 [plugin/NVMTLObjects.m](../../plugin/NVMTLObjects.m) 的 `vram_tag` / `surface-remark`）、`WTLIntelGfx` / `ArrowWhatever` / `samwu07/xegfx-thinkbook14plus-mtl`（`ANV` 增量状态 / `BLT` / `userptr` 修复）。

- [ ] **P2.1 `vram_tag` 同 GPU 跨进程免拷贝**：参考 `plugin/NVMTLObjects.m:1299`，给 `Terminal` / `System Information` 等 NativeXe 客户端渲染进 `IOSurface` 的帧打 `(surfaceID, plane, seed)` 标签（配合共享 GEM / `FLINK` 或内核导出），让 `WindowServer` 跳过 `surface-in` 拷贝。
- [ ] **P2.2 `I915_EXEC_BLT` 搬离 `copyPs`**：把纹理全屏拷贝从 3D `RENDER` 引擎迁到 `BLT`/`BCS` 引擎，或进一步减少 linear ↔ Tile4 往返，直接压低 `wait=4.1 ms` 的 ~272 MB/batch 带宽消耗。
- [ ] **P2.3 增量 `3DSTATE_*` + persistent batch pool**：避免每笔 draw 全量重发状态与频繁分配/释放临时 BO。
- [ ] **P2.4 真异步 fence / timeline**：摆脱 `_execQueue → _waitQueue` 串行 `GEM_WAIT` 模型（视 `xg_drm_sync` 或内核演进能力推进）。
- [ ] **P2.5 评估上游新版 `XeGfx` 内核**：若后续获得匹配本机 `8086:7D51` 且含 `userptr` / `pmap_recycle_page` / SLPC 修复的开源内核树，独立评估升级（不与 `native/` 改动混在同一次试验中）。

### P3：扩大进程放开范围（系统 App 兼容性收尾）

当前 `-SecurityAgent` + `!*` 已可顺利登录并加载 24 种进程，暴露的非致命缺口按需补齐：
- [ ] `iconservicesagent` / `Spotlight`：`newTextureWithDescriptor failed: fmt=90`（`BGR10A2Unorm`, `66×66`/`258×258`, `usage=0x7 storage=1`）、`externFunctionNames` / 链接函数（`_outerGorS` / `_conv3x3sym` / `_asgDown*` / `_lanczosUp*`）与 `compute encoder without dispatch`。
- [ ] `VTDecoderXPCService` / `efilogin-helper`：定位并处理 `error: not implemented (M1)`。
- [ ] `SecurityAgent`（登录窗口）：在 `LoginUIKit` → `AvatarKit -[AVTView initWithFrame:options:]` → `VFX` 崩溃（`SIGSEGV` at `0x18`，之前伴随 `RenderBox precondition failure` 和 `-[NXTexture setPurgeableState:]` stub）。修好前**必须保持 `-SecurityAgent` 排除**。

## 3. 安全红线与已知坑（每次改动前必核）

1. **绝不在 `NMXAccel` 正被 `WindowServer` 使用时执行 `kmutil unload`**（会导致内核同步 terminate 死锁）。
2. **保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`**；重启 `WindowServer` 前必须征得用户确认。
3. **绝对不要在 `nvmtl-allow.txt` 放行 `SecurityAgent`**（会连续 `SIGSEGV` 带走 `WindowServer` 并触发 `-WindowServer` 熔断）。
4. **不要在 `native/` 引入 Vulkan / metal2vulkan / SPIR-V**；`plugin/` 与 `translator/` 仅只读参考。
5. **仓库与提交中绝不写入 sudo 密码**。
6. **每次实机实验尽量单变量**；做离线探针验证假设（如 `iosurf_xproc_sameva`），不要直接拿 `WindowServer` 赌 panic。
7. **回滚点**：当前 `m3-fix60` 安装前备份在 `/Library/XeGfx/backup-m1-plugin-20261225-192624`（`m3-fix59`）；白名单安全备份在 `/Library/XeGfx/nvmtl-allow.txt.bak-allopen`（`!WindowServer` / `!Terminal` / `!System Information`）。
