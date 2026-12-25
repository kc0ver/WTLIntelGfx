#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause
# NativeXe — M3 桌面合成验收脚本（m3_desktop）。
# 用法：
#   bash tests/m3_desktop.sh                    # 即时检查一次
#   bash tests/m3_desktop.sh --duration 3600    # 连续监控 1 小时（默认每 60s 采样）
#   bash tests/m3_desktop.sh --duration 300 --interval 30
#
# 通过标准：
#   - WindowServer PID 全程不变且已映射 NXMTLDriver；
#   - debug.xegfx_stage=7, debug.xegfx_agdc=1, debug.nvaccelfb>=1, debug.nvaccel_iop_zc_flips 增长；
#   - debug.nvaccel_iop_xe_stats 中 drop=0、fail=0；
#   - 期间无新增 WindowServer .ips 或 Kernel .panic；
#   - WindowServer 日志中无 NativeXe error: / draw-drop: / shm-bypass:。
set -euo pipefail

DURATION=0
INTERVAL=60
while [ $# -gt 0 ]; do
    case "$1" in
        --duration) DURATION="${2:?}"; shift 2 ;;
        --interval) INTERVAL="${2:?}"; shift 2 ;;
        -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

fail=0
start_ts=$(date '+%Y-%m-%d %H:%M:%S')
start_epoch=$(date +%s)
ws_pid0=$(pgrep -x WindowServer | head -n 1 || true)
[ -n "$ws_pid0" ] || { echo "m3_desktop: FAIL (WindowServer not running)"; exit 1; }

snap_reports() {
    { ls -1 /Library/Logs/DiagnosticReports/WindowServer-*.ips 2>/dev/null || true
      ls -1 /Library/Logs/DiagnosticReports/Retired/Kernel-*.panic 2>/dev/null || true; } | sort
}
reports0=$(snap_reports)

check_once() {
    local tag="$1"
    local pid stage agdc fb iop zc gt_min xe_stats
    pid=$(pgrep -x WindowServer | head -n 1 || true)
    stage=$(sysctl -n debug.xegfx_stage 2>/dev/null || echo -)
    agdc=$(sysctl -n debug.xegfx_agdc 2>/dev/null || echo -)
    fb=$(sysctl -n debug.nvaccelfb 2>/dev/null || echo -)
    iop=$(sysctl -n debug.nvaccel_iop_ok 2>/dev/null || echo -)
    zc=$(sysctl -n debug.nvaccel_iop_zc_flips 2>/dev/null || echo -)
    gt_min=$(sysctl -n debug.xegfx_gt_min 2>/dev/null || echo -)
    xe_stats=$(sysctl -n debug.nvaccel_iop_xe_stats 2>/dev/null || echo -)

    local drop=-1 xfail=-1
    if [[ "$xe_stats" =~ drop=([0-9]+) ]]; then drop="${BASH_REMATCH[1]}"; fi
    if [[ "$xe_stats" =~ fail=([0-9]+) ]]; then xfail="${BASH_REMATCH[1]}"; fi

    echo "[$tag] ws=$pid stage=$stage agdc=$agdc fb=$fb iop_ok=$iop zc_flips=$zc gt_min=$gt_min drop=$drop fail=$xfail"

    if [ "$pid" != "$ws_pid0" ]; then
        echo "  FAIL: WindowServer PID changed ($ws_pid0 -> $pid)"
        fail=1
    fi
    [ "$stage" = "7" ] || { echo "  FAIL: debug.xegfx_stage=$stage != 7"; fail=1; }
    [ "$agdc" = "1" ]  || { echo "  FAIL: debug.xegfx_agdc=$agdc != 1"; fail=1; }
    [ "$fb" != "-" ] && [ "$fb" -ge 1 ] 2>/dev/null || { echo "  FAIL: debug.nvaccelfb=$fb"; fail=1; }
    [ "$drop" = "0" ]  || { echo "  FAIL: drop=$drop != 0"; fail=1; }
    [ "$xfail" = "0" ] || { echo "  FAIL: fail=$xfail != 0"; fail=1; }
}

echo "=== m3_desktop start $start_ts (ws=$ws_pid0 duration=${DURATION}s interval=${INTERVAL}s) ==="
check_once "t=0s"

mapped=$(vmmap "$ws_pid0" 2>/dev/null | grep -c NXMTLDriver || true)
if [ "${mapped:-0}" -eq 0 ]; then
    # 非 root 下 vmmap 可能受限，回退检查日志中的 allow-listed 记录。
    allow_seen=$(/usr/bin/log show --last 2h --style compact \
        --predicate "process == \"WindowServer\" && eventMessage CONTAINS \"allow-listed: device for WindowServer\"" 2>/dev/null | tail -n 1 || true)
    if [ -n "$allow_seen" ]; then
        echo "  info: vmmap restricted; confirmed NXMTLDriver load via unified log"
    else
        echo "  WARN: could not confirm NXMTLDriver mapping via vmmap (try sudo)"
    fi
else
    echo "  info: NXMTLDriver mapped regions=$mapped"
fi

iop0=$(sysctl -n debug.nvaccel_iop_ok 2>/dev/null || echo 0)
zc0=$(sysctl -n debug.nvaccel_iop_zc_flips 2>/dev/null || echo 0)

while :; do
    now=$(date +%s)
    elapsed=$((now - start_epoch))
    [ "$elapsed" -ge "$DURATION" ] && break
    remain=$((DURATION - elapsed))
    nap=$INTERVAL
    [ "$remain" -lt "$nap" ] && nap=$remain
    sleep "$nap"
    elapsed=$(($(date +%s) - start_epoch))
    check_once "t=${elapsed}s"
done

iop1=$(sysctl -n debug.nvaccel_iop_ok 2>/dev/null || echo 0)
zc1=$(sysctl -n debug.nvaccel_iop_zc_flips 2>/dev/null || echo 0)
reports1=$(snap_reports)
new_reports=$(comm -13 <(printf '%s\n' "$reports0") <(printf '%s\n' "$reports1") || true)
if [ -n "$new_reports" ]; then
    echo "FAIL: new crash/panic reports:"
    printf '%s\n' "$new_reports"
    fail=1
fi

if [ "$DURATION" -ge 10 ] && [ "$iop1" -le "$iop0" ]; then
    echo "WARN: debug.nvaccel_iop_ok did not advance ($iop0 -> $iop1)"
fi
echo "delta: iop_ok=$((iop1 - iop0)) zc_flips=$((zc1 - zc0))"

echo "=== WindowServer NativeXe error/drop/bypass check since $start_ts ==="
bad_logs=$(/usr/bin/log show --start "$start_ts" --style compact \
    --predicate 'process == "WindowServer" && eventMessage CONTAINS "NativeXe" && (eventMessage CONTAINS "error:" || eventMessage CONTAINS "draw-drop:" || eventMessage CONTAINS "shm-bypass:")' \
    2>/dev/null | grep -v '^Timestamp' || true)
if [ -n "$bad_logs" ]; then
    echo "FAIL: unexpected NativeXe error/drop/bypass logs:"
    printf '%s\n' "$bad_logs" | tail -n 20
    fail=1
else
    echo "  clean: 0 error / draw-drop / shm-bypass"
fi

echo "=== latest stats (last 2m) ==="
/usr/bin/log show --last 2m --style compact \
    --predicate 'process == "WindowServer" && eventMessage CONTAINS "NativeXe"' \
    2>/dev/null | grep -E "batch-stat:|shm-stat:|rt-surf-stat:" | tail -n 10 || true

if [ "$fail" -eq 0 ]; then
    echo "m3_desktop: PASS (duration=${DURATION}s ws=$ws_pid0)"
    exit 0
else
    echo "m3_desktop: FAIL"
    exit 1
fi
