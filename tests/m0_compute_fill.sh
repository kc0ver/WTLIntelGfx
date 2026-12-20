#!/usr/bin/env bash
# M0 验收：真机 compute 复制 256 字节并读回（需要 /dev/dri/renderD128）
set -euo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
BIN="$HERE/backend/linux-i915/nx_i915_probe"
NODE=${1:-/dev/dri/renderD128}
[ -x "$BIN" ] || { echo "先构建：make -C backend/linux-i915 clean all" >&2; exit 1; }
DUMP=$(mktemp -d /tmp/nx-m0-fill.XXXXXX)
NX_DUMP=${NX_DUMP:-$DUMP} "$BIN" m0_compute_fill "$NODE"
echo "dumps: $DUMP"
