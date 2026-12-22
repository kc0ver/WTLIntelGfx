# M3 离屏阶段交接

2026-12-22 在 Intel Arc 130T（`8086:7D51`）、macOS 26.7.3（25G342）完成两组离屏验收。测试进程从构建目录加载 NativeXe，经 NMXAccel 和 i915 提交 GPU 绘制。WindowServer PID 始终为 198，AGDC、framebuffer 注册、IOP 和显示管线计数均为 0。

## 已通过的验收

| 用例 | 真机结果 | 覆盖范围 |
|---|---|---|
| `m3_tex_draw` | 连续 3 次 4096/4096 像素正确 | 稀疏顶点属性、顶点缓冲偏移、非零 `vertexStart`、UV 插值、BGRA8 2D 纹理 nearest 采样 |
| `m3_blit_constants` | 连续 3 次 4096/4096 像素正确，行尾填充和常量字节一致 | 缓冲区 fill/copy、缓冲区与纹理间复制、纹理间复制、VS/FS 常量绑定及 `setBytes:` 快照、blit → GPU render → blit 顺序 |
| `m3_blit_constants` 错误路径 | 越界填充与过短常量绑定均使命令缓冲返回 `Error` | 无效 blit 批次保留目标缓冲区内容，无效绘制保留目标纹理内容 |
| `m3_indexed_blend` | 192/192 像素正确，越界索引读取返回错误且保留目标纹理 | 16/32 位索引、正负基顶点、顺序/索引绘制的基实例、独立 alpha、常量混合和写掩码 |
| M1/M2 回归 | `m1_metal_compute`、`m2_clear`、`m2_triangle` 同批通过 | compute 1024/1024 dword、IOSurface 和自有纹理 clear、绿色三角形 512 像素 |

AIR 输入槽已统一映射到 Mesa 的顶点属性和插值槽。修复后，CoreDisplay 的 `TextureCopy` 可编成 304 字节 Xe 机器码，`m3_tex_draw` 首轮出现的 384 个错误像素全部消失。

Blit 目前在同步 `commit` 中使用 CPU 映射执行，支持线性缓冲区和单层 BGRA8/RGBA8 2D 纹理。GPU 绘制在前一批提交完成后读取数据。VS/FS 常量通过绑定表读取，每阶段支持 `buffer(0…15)`，缓冲区偏移按 16 字节对齐，`setBytes:` 每次最多复制 4096 字节。

## 复现

前提是 XeGfx 已运行到 stage 7，`NMXAccel` 和 `/dev/dri/renderD128` 已出现。以下命令只构建本地插件并在测试进程中加载。

```bash
export NX_OUT="$PWD/out"
bash tests/build_m3.sh
export NX_TEST_PLUGIN="$NX_OUT/metal/NXMTLDriver"
"$NX_OUT/m3_tex_draw"
"$NX_OUT/m3_blit_constants"
"$NX_OUT/m3_indexed_blend"
sysctl debug.xegfx_stage debug.xegfx_agdc debug.nvaccelfb debug.nvaccel_iop debug.nvaccel_heads_piped
```

离屏验收时 `debug.xegfx_stage=7`，其余四项为 0。M3 测试使用构建目录里的插件，系统插件仍是此前的测试版本。

## 待完成

- 单颜色目标已接入直接索引绘制和颜色混合。离屏渲染还缺深度/模板及更完整的纹理和采样器绑定。1× MSAA 已覆盖。多 encoder 同步串行工作，fence 和异步队列仍待实现。
- M2 上屏和 `'XGDR'` 沙盒转发仍待验证。已有报告记录了 CoreDisplay 的 LUT 纹理断言；回退预检期间还出现了 SkyLight 软件合成崩溃。该预检结束后进行了人工重启，fbcapex A/B 两组都未开始。
- M3 桌面验收暂停。已知 CoreDisplay 兼容缺口包括 1DArray R32Float LUT、BGR10A2Unorm 渲染目标和着色器函数常量。重开桌面实验前需先验证回退，再验收 `m3_desktop` 和至少一小时的稳定性。

完整验收标准和用例见 [里程碑](milestones.md) 与 [测试清单](../../tests/README.md)。
