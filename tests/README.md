# tests/ — 验收用例清单

每个里程碑至少一个可重复的用例。脚本/工具落地后放在本目录（`m0_*.sh`、`m1_*.m` …），
现在只有清单和通过标准。命名与 `docs/native/milestones.md` 对应。

## M0 — Linux i915 harness

| 用例 | 做什么 | 通过标准 | 工具 |
|---|---|---|---|
| `m0_submit` | 打开 `/dev/dri/renderD128`，读 chipset/softpin、枚举引擎、建 context，softpin 提交 `MI_STORE_DWORD_IMM(target, 0x4e580001) + MI_BATCH_BUFFER_END`（`NO_RELOC`，batch 最后）并 `GEM_WAIT`，CPU 读回 target | **PASS（2026-12-20，0x7D51 真机，见 [docs/native/m0-run.md](../docs/native/m0-run.md)）**：`nx_i915_probe` 退出码 0；输出含 `softpin    : 1`、`engine     : class 0 (render) instance 0`、`readback   : 0x4e580001 ok`、`submit_wait: ok`；chipset = `0x7d51` | `backend/linux-i915/nx_i915_probe`（已可编译，与 XNU 的 `tools/xgprobe.c` 同配方） |
| `m0_compile_cs` | 手写一个 NIR compute shader，`nx_compile` 编成 Xe 机器码 | **云主机 CPU 验证通过（2026-12-20）**：`nx_i915_probe m0_compile_cs` 退出码 0，打印 `code_size 336 bytes`、`simd 16`、`threads 4`、`grf 128`、`slm 0`；`NX_DUMP=nir,asm` 落盘 `nx_shader.nir` / `nx_shader.lowered.nir` / `nx_shader.asm`（原始 dword hex）。真机 `m0_compute_fill` 会再次编译同一 shader | `backend/linux-i915/nx_i915_probe m0_compile_cs`；`tests/m0_compile_cs.sh` |
| `m0_compute_fill` | compute shader 用 inline data 拿输入/输出 GPU VA，把 256 字节输入复制到输出，CPU 读回 | **PASS（2026-12-20，0x7D51 真机，见 [docs/native/m0-run.md](../docs/native/m0-run.md)）**：`nx_i915_probe m0_compute_fill` 退出码 0；输出含 `compute    : code_live=336 bytes, output 0x31..0x2a readback ok` 与 `m0_compute_fill: ok`；256/256 bytes 一致 | `backend/linux-i915/nx_i915_probe m0_compute_fill`；`tests/m0_compute_fill.sh` |

## M1 — macOS：Metal 插件 compute

| 用例 | 做什么 | 通过标准 | 工具 |
|---|---|---|---|
| `m1_compile_air` | CPU 侧把 `.metallib` 的 compute 入口点走完 AIR→NIR→Xe-LPG | **CPU 验证通过（2026-12-21，macOS 26）**：系统 `CoreImage/default.metallib` 的 `convert_rgb8_to_rgba8_buffer` 输出 `COMPILED ... size=1376 simd=16 threads=4 grf=128 slm=0`；`convert_rgb8_to_rgba8_texture` 输出 `size=2592` | `$NX_OUT/m1_compile_air <metallib> [function]` |
| `m1_backend_submit` | `backend/xnu-i915` 打开 render node、softpin 提交 `MI_STORE_DWORD_IMM` 并 `GEM_WAIT` 读回 | **PASS（2026-12-21，0x7D51 真机，见 [m1-run.md](../docs/native/m1-run.md)）**：`readback: 0x4e580001 ok`、`submit_wait: ok`，退出码 0 | `$NX_OUT/m1_backend_submit`（构建见下） |
| `m1_device` | 系统枚举 Metal 设备 | **PASS（2026-12-21，0x7D51 真机，见 [m1-run.md](../docs/native/m1-run.md)）**：`Metal devices: 1`、`Intel Arc 130T (NativeXe) \| registryID 0x7d51 \| lowPower 0 \| headless 0`、`m1_device: PASS`；需先装入切换后的 `XeGfxAccel`（`tools/nx/install-m1-plugin.sh` + 重启 + `arm-gpu.sh --no-ws`） | `$NX_OUT/m1_metal_compute`（不设 `NX_TEST_PLUGIN`） |
| `m1_metal_compute` | `MTLComputeCommandEncoder` 跑同一个 fill shader，`MTLBuffer` 读回；可走系统 `MTLCopyAllDevices`，也可进程内 `dlopen(NXMTLDriver)` → `[[NXDevice alloc] initWithAcceleratorPort:]`（`NMXAccel`） | **PASS（2026-12-21，0x7D51 真机）**：系统级（不设 `NX_TEST_PLUGIN`）与进程内两种模式均 `0 of 1024 wrong`、`m1_metal_compute: PASS`；`NX_LOG=info` 可见 BO 列表与 `GEM_WAIT`；连续 3 次通过 | `$NX_OUT/m1_metal_compute`（系统级）；`NX_TEST_PLUGIN=$NX_OUT/metal/NXMTLDriver NX_LOG=info $NX_OUT/m1_metal_compute`（进程内）；可选 `NX_TEST_METALLIB=<file.metallib>` |

M1 构建（先按 `docs/native/dependencies.md` 建好 Mesa 静态库）：

```bash
NX_OUT=/tmp/NativeXe-build bash tests/build_m1.sh
$NX_OUT/m1_compile_air /System/Library/Frameworks/CoreImage.framework/Versions/A/Resources/default.metallib convert_rgb8_to_rgba8_buffer
# 以下两条需要管理员权限加载 XeGfx 内核栈（/dev/dri/renderD128 + NMXAccel）
$NX_OUT/m1_backend_submit
$NX_OUT/m1_metal_compute   # 系统级；进程内加 NX_TEST_PLUGIN=$NX_OUT/metal/NXMTLDriver
```

## M2 — 上屏

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m2_clear` | render pass clear 到 IOSurface（纯红）+ 自有 BO RGBA8 clear（纯绿，`getBytes` 读回） | **离屏 PASS（2026-12-22，0x7D51 真机）**：`iosurface clear: first=0xffff0000, 0 of 4096 pixels wrong`、`own texture clear: first=0xff00ff00, 0 of 4096 pixels wrong`、`m2_clear: PASS`。**WindowServer 上屏未验证**（AGDC 未起，`debug.xegfx_agdc=-1`） |
| `m2_triangle` | 64×64 clear 黑 + 绿色三角形（顶点 (0,0)/(64,0)/(0,16) 像素坐标） | **离屏 PASS（2026-12-22）**：`pixels: green=512 black=3584 other=0`、`m2_triangle: PASS`（每行绿色宽度 `62-4y`，y=0..15） |

M2 构建与运行（需要已加载 XeGfx 内核栈；进程内 `dlopen` 模式不需要改系统 bundle）：

```bash
export PATH=$HOME/nx-deps/pybin:$HOME/nx-deps/py312/bin:$PATH PYTHONPATH=$HOME/nx-deps/py312
NX_OUT=$PWD/out bash tests/build_m2.sh
NX_TEST_PLUGIN=$NX_OUT/metal/NXMTLDriver NX_LOG=info $NX_OUT/m2_clear   # 进程内
./out/m2_clear                                                          # 系统级（已装 bundle）
NX_TEST_PLUGIN=$NX_OUT/metal/NXMTLDriver NX_LOG=info $NX_OUT/m2_triangle
```

M2 尚未完成的验收项：WindowServer 上屏可见（需重启 WindowServer，会注销会话）、`'XGDR'` 转发通路验证。
新 `NXMTLDriver.bundle` 已装到 `/Library/GPUBundles/`（2026-12-22 18:24）；未实现的 `MTL*` 协议方法由
`native/metal/src/NXProtocolStub.mm` 兜底（no-op/nil/0），系统级（不带 `NX_TEST_PLUGIN`）`m2_clear` /
`m2_triangle` / `m1_metal_compute` 均 PASS。

## M3 — render encoder 子集 / 桌面

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m3_tex_draw` | `buffer(1)`、UChar4Normalized、缓冲区线性纹理视图、颜色附件自采样与快照刷新 | **离屏 PASS（0x7D51）**：64×64 回读 4096 像素正确，两次自采样读取各自上一次绘制的结果 |
| `m3_blit_constants` | blit 填充/上传 → VS 和 FS 读取常量并采样 → blit 回读 | **离屏 PASS（2026-12-22，0x7D51 真机）**：连续 3 次 4096 个像素全部正确，行尾填充和常量字节一致，越界填充和过短绑定返回错误 |
| `m3_indexed_blend` | 16/32 位索引与顺序绘制、基顶点和基实例、alpha/常量混合及写掩码 | **离屏 PASS（0x7D51 真机）**：192 个像素全部正确，越界索引读取返回错误且保留目标纹理 |
| `m3_depth_stencil` | Depth32Float / Depth32Float_Stencil8 / 独立 Stencil8 的深度测试、清除、写使能、相等比较、depth bounds、模板比较/Replace/清 5、颜色 Load + 仅清深度及格式不匹配拒绝 | **离屏 PASS（0x7D51 真机）**：深度各段 0 错误像素，模板各段 0 错误像素，格式不匹配返回 `Error` 且保留目标 |
| `m3_texture_sampler` | 稀疏 `texture(0/2)` + `sampler(0/3)` + `buffer(5)` 常量联合绑定、缺失纹理拒绝；sampler 地址模式（clamp/repeat/mirror/clamp-to-zero/border color）、linear 过滤、anisotropy | **离屏 PASS（0x7D51 真机）**：多纹理混合 0 错误，12 个 sampler 单元 0 错误，缺失纹理索引返回错误且保留目标 |
| `m3_fence_multiencoder` | 同一 command buffer 内 blit 上传 → render 采样 → blit 回读 → compute 加一 → blit 同步，encoder 间用 `MTLFence` 连接 | **离屏 PASS（0x7D51 真机）**：渲染像素 512/512 正确，compute 结果 512/512 正确，fence 有效且完成回调被调用 |
| `m3_onscreen_compat` | BGR10A2、1DArray R32Float LUT、单 mip 3D 纹理、内联与显式 sampler、函数常量、2D 纹理尺寸上限 | **离屏 PASS（0x7D51）**：含 3D 两层上传、回读与混合 sampler 绑定 |
| `m3_mipmap` | 8×8 BGRA8 4 级 mip 纹理：逐级上传/回读、`generateMipmapsForTexture:`、多级 blit 复制、txl 显式级采样、LOD 0.5 三线性混合、LOD 钳制、无 mip 过滤 sampler、`get_num_mip_levels()`；级数超限/非 mip 纹理 generateMipmaps/越界级复制应报错 | **离屏 PASS（2026-12-22，0x7D51 真机）**：连续 3 次 `cpu 0 wrong, generate 0 wrong, gpu 0 wrong, 0 failures` |
| `m3_async_submit` | 命令缓冲异步提交、handler 状态、提交顺序、错误后恢复，以及 CoreDisplay SPI 返回后的计算结果回读和错误返回 | **离屏 PASS（2026-12-23，0x7D51 真机）**：含新增 SPI 场景，连续 3 次 `PASS (0 failures)` |
| `m3_submit_state` | 进程内验证 `waitUntilScheduled` 在 encoder 执行前返回，以及 CoreDisplay SPI 的成功与失败状态 | 无需 NMXAccel，输出 `m3_submit_state: PASS` |
| `m3_urb_transition` | 交替绘制 2/6 个 varying 的顶点着色器，跨 command buffer 验证 URB 容量分配 | **离屏 PASS（2026-12-23，0x7D51 真机）**：连续 4 帧 `status=4`、中心像素 `0xff00ff00` |
| `m3_quartzcore` | 用系统 CARenderer 离屏合成 sRGB 红色背景和带圆角的绿色子层，回读角落和中心 | **离屏 PASS（2026-12-23，0x7D51 真机）**：连续 3 次 `corner=0xffff0000 center=0xff00ff00`，与 QuartzCore `renderInContext:` 参考一致 |
| `m3_blt_copy` | `I915_EXEC_BLT` / `GFX125_XY_BLOCK_COPY_BLT` 2880×1800 `LIN→LIN`、`LIN→Tile4→LIN`、`Tile4→Tile4 777×555` 子矩形及越界/`bpp=3` 拒绝 | **PASS（2026-12-25，0x7D51 真机）**：全用例 `bad=0`，非法参数拒绝 |
| `m3_desktop` | WindowServer 桌面走原生路径合成（`tests/m3_desktop.sh`，支持 `--duration 3600`） | **PASS（2026-12-25 `m3-fix61`，`WindowServer[12975]`，~27 min 提前结项）**：`stage=7 agdc=1 fb=1 iop_ok=70757 zc_flips=70757 drop=0 fail=0 timeouts=0`、`0 error / 0 draw-drop / 0 shm-bypass / 0 crash / 0 panic`、`rt-surf-stat=99.9%`、`shm-stat` `35,000` 次均值 `2.34 ms`（`byp=0`）、`upF=0.0(0.0MB)`、`exec=1.35–1.58 ms`、`avg=5.89–6.93 ms` |

离屏绘制用例通过进程内插件加载，需已有 `NMXAccel` 与 `/dev/dri/renderD128`。
`m1_compile_air` 指定函数名时也可从系统 metallib 单独编译片段着色器，该命令可在未加载加速器时运行。

```bash
export NX_OUT="$PWD/out"
bash tests/build_m3.sh
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_submit_state"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_tex_draw"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_blit_constants"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_indexed_blend"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_depth_stencil"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_texture_sampler"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_fence_multiencoder"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_onscreen_compat"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_mipmap"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_async_submit"
NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver" "$NX_OUT/m3_quartzcore"
bash tests/build_m1.sh
"$NX_OUT/m1_compile_air" /System/Library/Frameworks/CoreDisplay.framework/Versions/A/Resources/default.metallib TextureCopy
```

## M4 — 性能

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m4_offline_checks` | CPU-only 离线校验 `nx_cmd_render_draw` 不变量（`MULTISAMPLE`/`SAMPLE_MASK` 必发、`NonPerspectiveBarycentricEnable`、`CutIndex`、2-RT MRT、`batch_flags`）、`nx_cmd_blt_copy` 8B 对齐与溢出拒绝、`nx_cmd_emit_compute` 与 `dirtyRow` bit-run 切分/合并 | **PASS（2026-12-26，`m4-fix87`，无需 `XeGfx`）**：`render invariants: ok (full=257 dw, skipped=128 dw, -50%)`、`blt/compute/dirty runs: ok`、`m4_offline_checks: PASS` |
| `m4_caps_probe` | 探测 `8086:7D51` 上 `HAS_EXEC_TIMELINE_FENCES`、`DRM_CAP_SYNCOBJ_TIMELINE`、`GEM_CREATE_EXT_SET_PAT(3)`、`GEM_FLINK` | **PASS（2026-12-26 真机）**：全部返回 `1` / `OK` |
| `m4_timeline_probe` | 裸 ioctl 验证 `TIMELINE_FENCES` + `SYNCOBJ_TIMELINE_WAIT`（无 `GEM_WAIT`）与跨引擎 `RENDER → BLT` 依赖 | **PASS（2026-12-26 真机）**：`exec=15–47 µs / wait=100–212 µs`、`cross-engine=0xbbbb0006` |
| `m4_backend_timeline` | 通过 `nx_backend.h` 验证 `nx_timeline_*` 与跨引擎 `RENDER → BLT` 依赖 | **PASS（2026-12-26 真机）**：`RENDER->BLT wait=128us q=2 readback=0xbbbb0002` |
| `m4_perf` | 记录桌面帧率与 CPU 时间 | GPU 帧率 ≥ 60 fps（120 Hz 面板），CPU 占用不高于上游 Vulkan 路径 |

## 约定

- 每个用例都接受 `NX_LOG=info,plan,cmd`、`NX_DUMP=<dir>` 输出中间结果（NIR、命令流）。
- 结果以读回 buffer / 像素为准，不看“看起来正常”。
- 用例失败时写清楚：哪一层（编译 / 打包 / 提交 / 结果）、哪个 BO、期望值 vs 实际值。
- `m0_*` 在 Linux 用 i915；M1 起的 `m*_*` 在 macOS 26 / `8086:7D51` 真机上跑。`commit` 异步派发到设备级串行队列，需要结果可见时用 `waitUntilCompleted`（各 encoder 内部仍是同步提交 + `GEM_WAIT`）。`m1_compile_air` 是纯 CPU 用例，可在加载内核栈之前运行；`m1_backend_submit` / `m1_metal_compute` 需要已加载 XeGfx（未加载时分别报 `/dev/dri` 不存在 / `no NMXAccel service`）。系统级 `m1_metal_compute` 需要已执行 `tools/nx/install-m1-plugin.sh` 并重启 + `arm-gpu.sh --no-ws`；进程内模式只需 `/dev/dri/renderD128` 与 `NMXAccel` 服务。
