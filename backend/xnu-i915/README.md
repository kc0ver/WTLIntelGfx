# backend/xnu-i915 — 对接 WTLIntelGfx 的 i915-on-XNU（M1 实现）

这里不重写内核驱动。上游已经在内核里跑通了 i915，这里只记录新驱动要走的接缝。

## 上游已经有的（全部沿用，不改）

```
用户态（NXDevice / backend）
   │  ioctl（DRM_IOCTL_I915_GEM_*，经 libdrm 或裸 ioctl）
   ▼
/dev/dri/renderD128 等 devfs 节点                    shim/（fd、vm、pci、dma、sched…）
drm core / TTM / i915（drm-kmod，经 LinuxKPI）        xkpi/ + shim/
LinuxKPI（FreeBSD）                                   shim/
XNU（IOKit / Mach / BSD KPI）
```

- `shim/`：FreeBSD 内核 API 在 XNU 上的实现（`docs/xg_*.md` 有每个区域的说明）。
- `xkpi/`：drm-kmod overlay + `xg_i915_*` 胶水。
- `kexts/XeGfxAccel/`：accelerator（`IOAccelerator` family），同时提供 IOKit user client——**WindowServer 沙盒打不开 `/dev/dri` 时，ioctl 从这里走**（上游 `userland/patches/libdrm-*.patch` 就是在做这件事）。
- `kexts/XeGfxIntelFB/`、`kexts/NMIntelFB/`、`kexts/XeGfxAGDC/`：framebuffer + AGDC，负责上屏。
- GuC：`compat.linuxkpi.i915_enable_guc=3` 由上游默认打开；Arrow Lake 没有 execlist 提交，必须走 GuC。

## M1 要做的

1. **实现 `backend/include/nx_backend.h`**（新文件 `src/nx_backend_xnu.cpp`）：
   - `nx_device_open`：打开 render node（`/dev/dri/renderD128`）；若被沙盒拒绝，改走 `XeGfxAccel` 的 user client（照 `userland/patches/libdrm-macos.patch` + `libdrm-xegfx.patch` 的做法，别自己发明）；
   - `nx_bo_alloc/free/map/gpu_addr`：`DRM_IOCTL_I915_GEM_CREATE` + `GEM_MMAP` + `GEM_CLOSE`（和 `backend/linux-i915` 一样，只是句柄来自 user client 通道）；
   - `nx_submit_exec`：`DRM_IOCTL_I915_GEM_EXECBUFFER2_WR` + `GEM_WAIT`，多 BO 与地址回填。
2. **accelerator port**：`NXDevice -initWithAcceleratorPort:` 拿到的 port 传给后端（M1 先存着，M2 可能用于 IOSurface / present）。
3. **present**（M2）：沿用上游上屏链。Arrow Lake-H（7D51）当前是拷贝上屏（上游 issue #14）；先照做，flip 以后再说。

## 不要做的

- 不要改 `shim/`、`xkpi/`、`kexts/`：能跑的内核栈先别动。
- 不要再引入 Vulkan / ANV：`plugin/`、`translator/` 是 legacy，只读参考。

## 会踩到的点（上游 README / docs 已验证）

- 沙盒：WindowServer 不能直接开 `/dev/dri`，必须走 accelerator 的 IOKit 通道。
- 缓存模式：XNU 下 BO 映射用 GPU 的 snooping write-back PAT（上游 stage 7 的经验）。
- `OSKextRequestResource` 不读 aux KC 里的 Resources，所以 GuC 固件是链进 kext 的——不用动。
- 内存：核显共享系统内存；`MTLStorageModeShared/Private` 都是普通 GEM BO。
