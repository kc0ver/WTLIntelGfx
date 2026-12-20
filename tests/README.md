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

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m1_device` | 系统枚举 Metal 设备 | `NXDevice` 出现（name `Intel Arc 130T (NativeXe)`） |
| `m1_metal_compute` | `MTLComputeCommandEncoder` 跑 `m0_compute_fill` 的同一个 shader，`MTLBuffer` 读回；进程内加载：改 `mtlprobe.m` 为 `NX_TEST_PLUGIN=<bundle>`：`dlopen` → `[[NXDevice alloc] initWithAcceleratorPort:]`（`NMXAccel`） | 逐字节一致；`NX_LOG=info` 可见一次提交的 BO 与 fence；不装 `/Library/GPUBundles` 也能跑 |

## M2 — 上屏

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m2_clear` | render pass clear 到 IOSurface（纯红），上屏 | WindowServer 显示纯红；像素读回 `0xFFFF0000` |
| `m2_triangle` | 全屏三角形（红底绿三角） | 64×64 画面中恰好 512 个绿色像素（参考上游 `vkdraw` 的期望值） |

## M3 — render encoder 子集 / 桌面

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m3_tex_draw` | 顶点缓冲 + 纹理 + 采样器画一个带纹理的三角形 | 像素与参考一致 |
| `m3_desktop` | WindowServer 桌面走原生路径合成 | 桌面完整、拖动正常、无回退；连续 ≥ 1 小时不 panic |

## M4 — 性能

| 用例 | 做什么 | 通过标准 |
|---|---|---|
| `m4_perf` | 记录桌面帧率与 CPU 时间 | GPU 帧率 ≥ 60 fps（120 Hz 面板），CPU 占用不高于上游 Vulkan 路径 |

## 约定

- 每个用例都接受 `NX_LOG=info,plan,cmd`、`NX_DUMP=<dir>` 输出中间结果（NIR、命令流）。
- 结果以读回 buffer / 像素为准，不看“看起来正常”。
- 用例失败时写清楚：哪一层（编译 / 打包 / 提交 / 结果）、哪个 BO、期望值 vs 实际值。
- `m0_*` 在 Linux 用 i915；M1 起的 `m*_*` 在 macOS 26 / `8086:7D51` 真机上跑，同步语义先按“提交即等待 + 写 IOSurface 的 command buffer commit 时等待完成”。
