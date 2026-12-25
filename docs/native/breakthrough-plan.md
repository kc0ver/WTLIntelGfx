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

- [x] **P1.1 ppGTT VA 回收**（[backend/xnu-i915/src/nx_backend_xnu.cpp](../../backend/xnu-i915/src/nx_backend_xnu.cpp)，`m3-fix61`）
  - 已替换为 `std::map<uint64_t, uint64_t> free_va` 双向合并 free-list（`1 MiB` 对齐，`GEM_CLOSE` 成功后归还，末尾直接回退 `next_va`）；12/12 M3 离屏 PASS，待装机验证。
- [x] **P1.2 评估 SLPC `gt_min` 升频策略**（已完成 `m3-fix60` 同负载三档实测：`800` → `avg=8.13 ms`、`1600` → `avg=6.49–6.61 ms`、`2000` → `avg=5.74–5.99 ms / wait=4.20–4.40 ms / max=9.40–10.71 ms`）
- [x] **P1.3 落地 `tests/m3_desktop.sh` 验收脚本**（即时验收已在 `WindowServer[10378]` PASS：`0 error / 0 draw-drop / 0 shm-bypass / drop=0 / fail=0`）
- [x] **P1.4 稳定性验收结项**（按用户决策于 ~27 分钟提前判定 M3 通过：`19:37:45 → 20:04:43`，`WindowServer[12975]` +37,119 帧、`35,000` 次 `17.3 MB` `shm` 拷贝均值 `2.34 ms`、`byp=0`、`upF=0.0`、`rt-surf-stat=99.9%`、`drop=0 fail=0 timeouts=0`、零崩溃/零 panic）

### P2：M4 质变 — 对齐同类项目核心架构

参考来源：`UniXNU/NativeMetal`（`SubmitManifestFlex` / 零拷贝 IOVA / UBWC）、`NullMoth/nvidia-macos-driver`（本仓库只读 [plugin/NVMTLObjects.m](../../plugin/NVMTLObjects.m) 的 `vram_tag` / `surface-remark`）、`WTLIntelGfx` / `ArrowWhatever` / `samwu07/xegfx-thinkbook14plus-mtl`（`ANV` 增量状态 / `BLT` / `userptr` 修复）。

- [ ] **P2.1 `vram_tag` 同 GPU 跨进程免拷贝**：参考 `plugin/NVMTLObjects.m:1299`。**已探测受限**：`renderD128` 上 `GEM_FLINK` 与 `/dev/dri/card0` 均为 `EACCES`，需内核侧支持 `IOSurface -> GEM` 导出或主节点权限后方可落地。
- [x] **P2.2a `I915_EXEC_BLT` 硬件拷贝原语**（`native/xe-cmd/src/nx_state_blt.cpp` + `tests/m3_blt_copy.cpp` 真机 **PASS**，`bad=0`；`2880×1800` 热态 `exec=29–96 µs` / `wait=1.05–1.12 ms`、`10 MB` `wait=0.64 ms`；已接入 `NXBlit.mm` `>= 64 KiB` 单级 2D Tile4 拷贝）。
- [x] **P2.2b 减少/搬离 `NXRender` `copyPs`**：`m4-fix63` 落地 `2 × 2 MiB` BT 窗口 512 切片池 + 多脏区；`m4-fix64` 提 BO 上限至 `512` 并用 `copy-who:` 抓出 19/19 为 `fixed_frag_lpf_cpf` 整屏过拷贝；`m4-fix65` 落地 `64×64` 懒同步脏瓦片位图（`dirtyRow[64]` + `±64px` pad），登录 `cp` 从 `4.7–5.0M → 0.0M`（`wait -83%`），桌面 `d=24.6` `cp` 从 `8.7–9.9M → 1.4M`（`avg=2861 µs`）；后续可评估缩小 `kSnapPad` 或 `EXEC_FENCE` 串接 `BLT`。
- [ ] **P2.3 增量 `3DSTATE_*` + persistent batch pool**：避免每笔 draw 全量重发状态与频繁分配/释放临时 BO。
- [ ] **P2.4 真异步 fence / timeline**：摆脱 `_execQueue → _waitQueue` 串行 `GEM_WAIT` 模型（视 `xg_drm_sync` 或内核演进能力推进）。
- [ ] **P2.5 评估上游新版 `XeGfx` 内核**：若后续获得匹配本机 `8086:7D51` 且含 `userptr` / `pmap_recycle_page` / SLPC 修复的开源内核树，独立评估升级（不与 `native/` 改动混在同一次试验中）。

### P3：扩大进程放开范围（系统 App 兼容性收尾）

当前 `-SecurityAgent` + `!*` 已可顺利登录并加载 24 种进程，暴露的非致命缺口按需补齐：
- [ ] `iconservicesagent` / `Spotlight`：~~`fmt=90`（`RGB10A2Unorm`）~~（`m3-fix62` 已修复，用户确认 Spotlight「应用程序」图标已显示）；仍待处理 `externFunctionNames` / 链接函数（`_outerGorS` / `_conv3x3sym` / `_asgDown*` / `_lanczosUp*`）与 `NXCommandBuffer.mm:471` 空 `compute encoder without dispatch`（注意 `m3_async_submit` 与 `m3_submit_state` 依赖空 compute encoder 作为人为错误触发用例，放开时需同步迁移这两项测试）。
- [ ] `VTDecoderXPCService` / `efilogin-helper`：定位并处理 `error: not implemented (M1)`。
- [ ] `SecurityAgent`（登录窗口）：在 `LoginUIKit` → `AvatarKit -[AVTView initWithFrame:options:]` → `VFX` 崩溃（`SIGSEGV` at `0x18`，之前伴随 `RenderBox precondition failure` 和 `-[NXTexture setPurgeableState:]` stub）。修好前**必须保持 `-SecurityAgent` 排除**。

## 3. 安全红线与已知坑（每次改动前必核）

1. **绝不在 `NMXAccel` 正被 `WindowServer` 使用时执行 `kmutil unload`**（会导致内核同步 terminate 死锁）。
2. **保留 `/Library/XeGfx/autostart.disabled` 与 `org.nativexe.onscreenwatch`**；重启 `WindowServer` 前必须征得用户确认。
3. **绝对不要在 `nvmtl-allow.txt` 放行 `SecurityAgent`**（会连续 `SIGSEGV` 带走 `WindowServer` 并触发 `-WindowServer` 熔断）。
4. **不要在 `native/` 引入 Vulkan / metal2vulkan / SPIR-V**；`plugin/` 与 `translator/` 仅只读参考。
5. **仓库与提交中绝不写入 sudo 密码**。
6. **每次实机实验尽量单变量**；做离线探针验证假设（如 `iosurf_xproc_sameva`），不要直接拿 `WindowServer` 赌 panic。
7. **回滚点**：当前 `m4-fix66` 运行中，备份 `/Library/XeGfx/backup-m1-plugin-20261225-205532`（`m4-fix65`）、`204059`（`m4-fix64`）、`203632`（`m4-fix63`）；白名单安全备份 `/Library/XeGfx/nvmtl-allow.txt.bak-allopen`（`!WindowServer` / `!Terminal` / `!System Information`）。

## 4. 已知视觉 / UI 小 Bug 清单（待修，2026-12-25 用户截图记录）

- [ ] **窗口左上角三色按钮（红/黄/绿）异常**：点击缩小按钮时三个按钮都会消失；附截图显示 Antigravity 标题栏红/黄/绿三颗圆点内无 `×`/`-`/`⤢` 符号（待排查对应 App / `WindowServer` 符号图层混合或裁剪）。
- [ ] **Safari 工具栏下载按钮消失**：截图显示 Safari 右上液态玻璃工具栏胶囊左侧（分享按钮左旁）空白，下载图标不可见（待排查 `Safari` 日志 / SF Symbol 或遮罩纹理路径）。
- [ ] **Dock 右键菜单透明无模糊**：截图显示菜单背后桌面壁纸/文字（如 `显示最近使用的项目` 后方的输入框文字）清晰透出、完全无高斯模糊；用户确认在 `m4-fix65` **之前版本就存在**（非懒同步脏瓦片回归），待抓右键点击时的 `WindowServer` / `Dock` 模糊管线排查。
- [ ] **Spotlight「应用程序」中「日历」App 图标空白**：其余图标与「应用程序」背景毛玻璃均正常，唯独动态绘制日期的「日历」图标缺失（待排查 `Spotlight` / `Calendar` 动态图标渲染或 `iconservicesagent` 排除的影响）。
- [ ] **切换时鼠标光标撕裂**（内核侧）：源于已安装的 `XeGfxIntelFB 0.10.4`（本机无对应内核源码树，无法在 `native/` 侧修复）。
- [ ] **访达左上角 Liquid Glass 白色高光闪烁**：此前已确认在 `noshmseed` / `noshmstage` 下均存在（详见 [findings.md](findings.md)）。
- [ ] **`iconservicesagent` 仍处于白名单排除**：缺 `_outerGorS` / `_innerGorS` / `_conv3x3sym` / `_asgDown*` / `_lanczosUp*` 链接函数（`Spotlight` 在 `m3-fix62` 补齐 `RGB10A2Unorm (90)` 后「应用程序」图标已正常显示）。
- [ ] **`SecurityAgent` 仍处于白名单排除**：`LoginUIKit → AvatarKit → VFX` 崩溃，修复前**禁止放行**。
