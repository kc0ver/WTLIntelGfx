#!/usr/bin/env bash
# NativeXe M0：在 Linux 上构建 Mesa 26.2.5 的 intel/compiler 静态库。
# 用法： sudo apt-get 前置依赖由脚本自动装；然后直接：
#   bash scripts/build-mesa.sh
# 产物默认在 /tmp/mesa-26.2.5（源码）和 /tmp/mesa-build（构建）。
# 网络下载失败时脚本会明确报错；也可以手动把 mesa-26.2.5.tar.xz 放到
# /tmp/mesa-26.2.5.tar.xz 后重跑（脚本会跳过下载）。
set -euo pipefail

VER=26.2.5
MESA_SRC=${MESA_SRC:-/tmp/mesa-$VER}
MESA_BUILD=${MESA_BUILD:-/tmp/mesa-build}
TARBALL=${MESA_TARBALL:-/tmp/mesa-$VER.tar.xz}
FAKEBIN=${FAKEBIN:-/tmp/nx-mesa-fakebin}

if [ "$(id -u)" -eq 0 ]; then SUDO=""; else SUDO="sudo"; fi

echo "== 1/4 安装构建依赖 =="
if command -v apt-get >/dev/null 2>&1; then
    # Live 镜像上的 apt update 可能有 file:/cdrom 的 i386 警告；不影响安装。
    $SUDO apt-get update || true
    $SUDO apt-get install -y --no-install-recommends \
        build-essential pkg-config libdrm-dev ninja-build meson \
        python3-mako python3-yaml python3-packaging curl xz-utils ca-certificates
else
    echo "非 apt 系统：请自行确认已装 g++、pkg-config、libdrm-dev、ninja、meson、mako、yaml、packaging、curl、xz。"
fi

if ! command -v meson >/dev/null 2>&1; then
    echo "meson 未找到，尝试 pip 安装到用户目录..."
    python3 -m pip install --user 'meson>=1.4' || {
        echo "错误：无法安装 meson；请先安装 meson >= 1.4。" >&2
        exit 1
    }
    export PATH="$HOME/.local/bin:$PATH"
fi
command -v ninja >/dev/null 2>&1 || { echo "错误：缺少 ninja。" >&2; exit 1; }
command -v g++ >/dev/null 2>&1 || { echo "错误：缺少 g++。" >&2; exit 1; }
pkg-config --exists libdrm || {
    echo "错误：pkg-config 找不到 libdrm；请安装 libdrm-dev。" >&2
    exit 1
}

echo "== 2/4 准备 Mesa 源码（$VER） =="
if [ ! -f "$MESA_SRC/src/intel/compiler/brw/brw_compile_cs.cpp" ]; then
    if [ ! -s "$TARBALL" ]; then
        echo "下载 $TARBALL（约 69MB）..."
        ok=0
        for url in \
            "https://archive.mesa3d.org/mesa-$VER.tar.xz" \
            "https://mesa.freedesktop.org/archive/mesa-$VER.tar.xz"; do
            echo "  URL: $url"
            for attempt in 1 2 3 4 5 6 8 10; do
                if curl -fL --retry 5 --retry-all-errors --retry-delay 3 \
                        --connect-timeout 20 --max-time 1800 -C - \
                        -o "$TARBALL" "$url"; then
                    ok=1
                    break
                fi
                echo "  第 $attempt 次下载失败，5 秒后断点续传..."
                sleep 5
            done
            [ "$ok" = 1 ] && break
            echo "  该镜像失败，换下一个。"
        done
        if [ "$ok" != 1 ]; then
            echo "网络错误：Mesa $VER 源码下载失败（archive.mesa3d.org / mesa.freedesktop.org）。" >&2
            echo "请换网络重试，或手动下载后放到 $TARBALL 再运行本脚本。" >&2
            exit 1
        fi
    else
        echo "使用已有压缩包 $TARBALL"
    fi
    echo "解压到 $(dirname "$MESA_SRC") ..."
    tar -C "$(dirname "$MESA_SRC")" -xf "$TARBALL"
    if [ ! -f "$MESA_SRC/src/intel/compiler/brw/brw_compile_cs.cpp" ]; then
        echo "错误：解压后未找到 $MESA_SRC；压缩包可能不完整，请删除 $TARBALL 重下。" >&2
        exit 1
    fi
else
    echo "复用已有源码 $MESA_SRC"
fi

echo "== 3/4 准备 Meson 配置 =="
mkdir -p "$FAKEBIN"
# 我们只构建 intel/compiler 静态库，不需要 clc / vtn_bindgen2 / glslang 的产物；
# 缺少系统工具时用最小占位脚本通过 Meson 配置检查（与云主机验证配置一致）。
if ! command -v glslangValidator >/dev/null 2>&1; then
    cat > "$FAKEBIN/glslangValidator" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then echo "glslang: version: 15.0.0"; fi
exit 0
EOF
    chmod +x "$FAKEBIN/glslangValidator"
fi
if ! command -v mesa_clc >/dev/null 2>&1; then
    printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/mesa_clc"
    chmod +x "$FAKEBIN/mesa_clc"
fi
if ! command -v vtn_bindgen2 >/dev/null 2>&1; then
    printf '#!/bin/sh\nexit 0\n' > "$FAKEBIN/vtn_bindgen2"
    chmod +x "$FAKEBIN/vtn_bindgen2"
fi

if [ ! -f "$MESA_BUILD/build.ninja" ]; then
    echo "meson setup $MESA_BUILD ..."
    PATH="$FAKEBIN:$PATH" meson setup "$MESA_BUILD" "$MESA_SRC" \
        -Dbuildtype=release -Db_ndebug=true \
        -Dplatforms= -Dgallium-drivers= -Dvulkan-drivers=intel \
        -Dglx=disabled -Degl=disabled -Dgles2=disabled -Dopengl=false \
        -Dllvm=disabled -Dtools= -Dzstd=disabled -Dshader-cache=disabled \
        -Dexpat=disabled -Dlibunwind=disabled -Dvalgrind=disabled \
        -Dmesa-clc=system
else
    echo "复用已有构建目录 $MESA_BUILD"
fi

echo "== 4/4 构建 intel/compiler 静态库（首次约几分钟） =="
TARGETS=(
    src/intel/compiler/brw/libintel_compiler.a
    src/intel/compiler/gen/libintel_compiler_gen.a
    src/intel/compiler/libintel_compiler_nir.a
    src/compiler/nir/libnir.a
    src/compiler/libcompiler.a
    src/intel/dev/libintel_dev.a
    src/intel/common/libintel_common.a
    src/intel/isl/libisl.a
    src/intel/isl/libisl_tiled_memcpy.a
    src/intel/isl/libisl_tiled_memcpy_sse41.a
    src/util/libmesa_util.a
    src/util/blake3/libblake3.a
    src/util/libmesa_util_simd.a
    src/c11/impl/libmesa_util_c11.a
    src/intel/mda/libmda.a
)
for v in 40 50 60 70 75 80 90 110 120 125 200 300 350; do
    TARGETS+=("src/intel/isl/libisl_per_hw_ver${v}.a")
done
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 4)}
PATH="$FAKEBIN:$PATH" ninja -C "$MESA_BUILD" -j"$JOBS" "${TARGETS[@]}"

echo "Mesa 构建完成：MESA_SRC=$MESA_SRC MESA_BUILD=$MESA_BUILD"
echo "接下来： make -C backend/linux-i915 clean all"
