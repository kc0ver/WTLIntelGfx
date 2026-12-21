# M1 实测记录：macOS Metal 插件 compute（0x7D51）

日期：2026-12-21
状态：**M1 全部在 `8086:7D51` 真机通过**（`m1_backend_submit` / `m1_compile_air` / `m1_device` / `m1_metal_compute` 全部 PASS），含系统级 `MTLCopyAllDevices()` 枚举（`XeGfxAccel` 插件已切到 `NXMTLDriver`/`NXDevice`，重启 + `arm-gpu.sh --no-ws` 后验证）。

## 环境

- 机型：Lenovo XiaoXin Pro 14 IAH10（SMBIOS MacBookPro16,2）
- CPU / GPU：Intel Core Ultra 5 225H / Arc 130T `8086:7D51` rev 0x03
- 系统：macOS 26.7.3（25G342），x86_64
- 内核栈：`/Users/xiake/Desktop/xegfx` 的 XeGfx 0.0.48 + XeGfxAccel 0.9 + XeGfxIntelFB 0.10.2 + XeGfxAGDC 0.1.1（已装入 AuxKC）
- 工具：Xcode Command Line Tools / Apple clang 21；Mesa 26.2.5 源码（`/tmp/mesa-26.2.5`）+ macOS 静态库（`/tmp/mesa-build`）

## 准备内核栈

```bash
sudo bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws
```

输出：

```text
stage 1..7 done
xegfx-arm: AGDC did not come up (debug.xegfx_agdc=-1)
```

AGDC 未起不影响 M1 的渲染/提交测试；stages 1..7 已让 i915 与 accelerator 起来：

```text
crw-rw-rw- 1 root 44 0x22800080 12月 21 22:19 /dev/dri/renderD128
```

## 构建

```bash
# Mesa 静态库（一次性，脚本幂等地修正 Mesa 26.2.5 两处驱动门控）
MESA_SRC=/tmp/mesa-26.2.5 MESA_BUILD=/tmp/mesa-build bash native/metal/build-mesa-macos.sh

# NXMTLDriver + M1 测试
NX_OUT=/tmp/NativeXe-build bash tests/build_m1.sh
```

## 结果

### 1. backend/xnu-i915 softpin 提交（`m1_backend_submit`）

```text
readback   : 0x4e580001 ok
submit_wait: ok
backend_rc=0
```

说明 `GEM_CREATE` / `GEM_MMAP_OFFSET(WC)` + `'N' 0x40 映射` / `GEM_CONTEXT_CREATE` / `EXECBUFFER2(softpin, NO_RELOC, batch last)` / `GEM_WAIT` 在 i915-on-XNU 上全部可用。

### 2. CPU 侧 AIR→NIR→Xe（`m1_compile_air`）

```text
$ /tmp/NativeXe-build/m1_compile_air \
    /System/Library/Frameworks/CoreImage.framework/Versions/A/Resources/default.metallib \
    convert_rgb8_to_rgba8_buffer
/System/Library/Frameworks/CoreImage.framework/Versions/A/Resources/default.metallib: 60 functions
  [1] convert_rgb8_to_rgba8_buffer stage=kernel
COMPILED: convert_rgb8_to_rgba8_buffer size=1376 simd=16 threads=4 grf=128 slm=0
cpu_rc=0
```

另一个系统 compute kernel `convert_rgb8_to_rgba8_texture` 输出 `size=2592 simd=16 threads=4 grf=128 slm=0`。

### 3. Metal compute 全链路（`m1_metal_compute`）

```text
$ NX_TEST_PLUGIN=/tmp/NativeXe-build/metal/NXMTLDriver NX_LOG=info \
    /tmp/NativeXe-build/m1_metal_compute
NativeXe: device ready: Intel Arc 130T (NativeXe), chipset 0x7d51
test plugin /tmp/NativeXe-build/metal/NXMTLDriver: Intel Arc 130T (NativeXe)
using Intel Arc 130T (NativeXe)
NativeXe: library: 1 functions from 3904 bytes
  library: OK
NativeXe: pipeline 'fill': 272 bytes, simd=16 threads=4 grf=128 slm=0 ls=64x1x1 code_va=0x100000
  compute pipeline: OK
NativeXe: submit: ring=render groups=16x1x1 ls=64x1x1 cmd=88 dwords bos=3
NativeXe:   bo[0] va=0x100000 size=4096
NativeXe:   bo[1] va=0x110000 size=4096
NativeXe:   bo[2] va=0x120000 size=4096 (batch)
NativeXe:   bind[0] va=0x110000 offset=0
NativeXe: submit: done (fence GEM_WAIT ok)
  command buffer status 4
  values: [0]=0x58670000 [1023]=0x58670bfd, 0 of 1024 wrong
m1_metal_compute: PASS
```

- 输入 MSL `kernel void fill(device uint *out [[buffer(0)]], uint i [[thread_position_in_grid]]) { out[i] = i * 3u + 0x58670000u; }`。
- 系统 `MTLIOAccelDevice` 源码编译器生成 MTLB（3904 字节）→ `nx_air_parse` → AIR→NIR → Intel brw 编出 `272 bytes / SIMD16 / threads 4 / GRF 128`。
- `dispatchThreads(1024,1,1)` / `threadsPerThreadgroup(64,1,1)` → 16 个 workgroup；InlineData 填输出 BO 的 GPU VA `0x110000`。
- 连续运行 3 次均 `PASS`。

## 踩到的点（M1）

- `_MTLGetMTLCompilerLLVMVersionForDevice` 会向 `NXDevice` 发私有 SPI `featureProfile`；未实现时抛 `NSInvalidArgumentException`。补齐 `featureProfile=10002` 及 `doubleFPConfig/singleFPConfig/halfFPConfig/getTimestampFrequency/...` 后源码库编译通过。
- AIR lowering 输出的 NIR 含 `function_temp` 变量与系统值 intrinsic；`nx_compile` 在 `brw_compile` 前必须补 `nir_shader_gather_info()` + `brw_preprocess_nir()`，否则 `brw_from_nir_emit_intrinsic()` 会触发 `UNREACHABLE`（SIGILL）。
- Mesa macOS 构建默认禁用驱动时会生成 `nir_stub.c` 的 `libnir.a`；`native/metal/build-mesa-macos.sh` 通过把 `with_any_intel` / `with_gfx_compute` 门控置真解决。
- 只读 `O_RDONLY` clone 节点 / `'XGDR'` 回退在 M1 的独立进程测试里没有触发（进程直接 `O_RDWR` 打开 `renderD128`）；WindowServer 沙盒通路仍按上游 `xg_fd_remote_ioctl` 实现，M2 再验证。

## 系统级 `m1_device` 切换

仓库内 `kexts/XeGfxAccel/accel/xe/Info.plist` 已改为：

```xml
<key>MetalPluginName</key><string>../../../Library/GPUBundles/NXMTLDriver</string>
<key>MetalPluginClassName</key><string>NXDevice</string>
```

`native/metal/build.sh` 会生成 `$NX_OUT/metal/NXMTLDriver.bundle`（`Contents/MacOS/NXMTLDriver` + `Info.plist`）。在当前系统上安装并重建 AuxKC（管理员权限，生效需重启）：

```bash
NX_OUT=/tmp/NativeXe-build sudo -E bash tools/nx/install-m1-plugin.sh
# 重启后重新武装（--no-ws 即可，M1 不需要 AGDC；脚本未安装到 PATH，用完整路径）
sudo bash /Users/xiake/Desktop/xegfx/package/scripts/arm-gpu.sh --no-ws
/Users/xiake/Desktop/nativexe/out/m1_metal_compute   # 不设 NX_TEST_PLUGIN，走系统 MTLCopyAllDevices
```

脚本会备份 `/Library/Extensions/XeGfxAccel.kext/Contents/Info.plist`、旧 `NXMTLDriver.bundle` 与旧 AuxKC 到 `/Library/XeGfx/backup-m1-plugin-<ts>/`（本次为 `/Library/XeGfx/backup-m1-plugin-20261221-223521/`）；回滚：`sudo bash tools/nx/install-m1-plugin.sh --revert <backup-dir>` 后重启。

### 实测结果（2026-12-21 22:40，重启后）

```text
$ /Users/xiake/Desktop/nativexe/out/m1_backend_submit
readback   : 0x4e580001 ok
submit_wait: ok

$ /Users/xiake/Desktop/nativexe/out/m1_metal_compute
Metal devices: 1
  Intel Arc 130T (NativeXe) | registryID 0x7d51 | lowPower 0 | headless 0
m1_device: PASS
using Intel Arc 130T (NativeXe)
  library: OK
  compute pipeline: OK
  command buffer status 4
  values: [0]=0x58670000 [1023]=0x58670bfd, 0 of 1024 wrong
m1_metal_compute: PASS
```

说明：重启前新 AuxKC 尚未被加载（`ioreg` 仍显示旧的 `NVMTLDevice/NVMTLDriver`，系统枚举为 0）；重启后生效。旧 `/Library/GPUBundles/NVMTLDriver.bundle` 保留在系统里，未删除。构建产物已复制到仓库 `out/`（`.gitignore` 忽略）。
