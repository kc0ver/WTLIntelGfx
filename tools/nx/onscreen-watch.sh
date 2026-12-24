# SPDX-License-Identifier: BSD-2-Clause
# NativeXe：上屏看护脚本（LaunchDaemon 运行）。
#
# 常驻看护：只有连续 NX_WATCH_MAX_UNEXPECTED（缺省 3）次非预期退出/重启才写入
# -WindowServer，阻止后续 WindowServer 实例使用 NativeXe。窗口重启后能稳定存活
# NX_WATCH_STABLE_SECONDS（缺省 120 秒）就把计数清零，所以偶发一次崩溃不会禁用驱动。
# 显示管线在本次启动中仍可能处于启用状态，CoreDisplay 此时可能继续在初始化中断言。
# 重启整机后从软件桌面恢复。
# 不调用 kmutil unload：NMXAccel 正被 WindowServer 使用时同步 terminate 会内核死锁
# （日志 NMXAccel::terminate(kIOServiceSynchronous): THREAD_TIMED_OUT）。
# 测试时若会主动重启 WindowServer，用 NX_WATCH_EXPECT_RESTART=1 启动，跳过第一次 PID 变化。
# 可在系统级看护任务中设置 NX_WATCH_CAPTURE_DIR，并把 capture-panel.sh 安装在同一目录。
# NX_WATCH_CAPTURE_X/Y 指定 384x384 裁剪起点，缺省为 0,0。
#
# 同时把观察结果写到 /Library/XeGfx/onscreen-watch.log。
#
# 安装：
#   sudo install -m 755 tools/nx/onscreen-watch.sh /Library/XeGfx/onscreen-watch.sh
#   sudo install -m 644 tools/nx/org.nativexe.onscreenwatch.plist /Library/LaunchDaemons/
#   sudo launchctl bootstrap system /Library/LaunchDaemons/org.nativexe.onscreenwatch.plist
# 停止：sudo launchctl bootout system/org.nativexe.onscreenwatch
set -u
LOG=/Library/XeGfx/onscreen-watch.log
AL=/Library/GPUBundles/nvmtl-allow.txt
EXPECT=${NX_WATCH_EXPECT_RESTART:-0}
exec >>"$LOG" 2>&1
echo "=== onscreen watch start $(date '+%F %T') pid $$ expect=$EXPECT ==="

if [ -n "${NX_WATCH_CAPTURE_DIR:-}" ]; then
    /bin/bash "$(dirname "$0")/capture-panel.sh" "$NX_WATCH_CAPTURE_DIR" \
        "${NX_WATCH_CAPTURE_X:-0}" "${NX_WATCH_CAPTURE_Y:-0}" &
fi

last=$(pgrep -x WindowServer | head -1)
starts=0
missing=0
unexpected=0
lived=0
since_status=0
MAX_UNEXPECTED=${NX_WATCH_MAX_UNEXPECTED:-3}
STABLE_SECONDS=${NX_WATCH_STABLE_SECONDS:-120}
STATUS_EVERY=${NX_WATCH_STATUS_EVERY:-30}
while :; do
    sleep 2
    lived=$((lived + 2))
    since_status=$((since_status + 2))
    now=$(pgrep -x WindowServer | head -1)
    reason=
    if [ -z "$now" ]; then
        missing=$((missing + 1))
        if [ "$missing" -ge 3 ]; then
            unexpected=$((unexpected + 1))
            lived=0
            missing=0
            echo "[$(date +%T)] WindowServer gone for 6s (unexpected #$unexpected/$MAX_UNEXPECTED)"
            if [ "$unexpected" -ge "$MAX_UNEXPECTED" ]; then
                reason="WindowServer vanished $unexpected times in a row"
            fi
        fi
    else
        missing=0
        if [ "$now" != "$last" ]; then
            starts=$((starts + 1))
            last=$now
            if [ "$starts" -gt "$EXPECT" ]; then
                if [ "$lived" -ge "$STABLE_SECONDS" ]; then
                    unexpected=0
                else
                    unexpected=$((unexpected + 1))
                fi
                echo "[$(date +%T)] WindowServer restart #$starts pid=$now after ${lived}s (unexpected #$unexpected/$MAX_UNEXPECTED)"
            else
                echo "[$(date +%T)] WindowServer restart #$starts pid=$now after ${lived}s (expected)"
            fi
            lived=0
            since_status=$STATUS_EVERY
            if [ "$unexpected" -ge "$MAX_UNEXPECTED" ]; then
                reason="WindowServer restarted $unexpected times without staying up ${STABLE_SECONDS}s"
            fi
        fi
    fi
    if [ -n "$reason" ]; then
        echo "[$(date +%T)] $reason: writing -WindowServer to allow-list"
        if printf '# crash guard %s\n-WindowServer\n' "$(date '+%F %T')" > "$AL"; then
            echo "[$(date +%T)] display pipe may remain active; reboot for software desktop"
            break
        fi
        echo "[$(date +%T)] failed to update $AL"
        unexpected=0
    fi
    if [ "$since_status" -lt "$STATUS_EVERY" ]; then
        continue
    fi
    since_status=0
    mapped=0
    if [ -n "$now" ]; then
        mapped=$(vmmap "$now" 2>/dev/null | grep -c NXMTLDriver || true)
    fi
    ok=$(sysctl -n debug.nvaccel_iop_ok 2>/dev/null || echo -)
    flips=$(sysctl -n debug.nvaccel_iop_flips 2>/dev/null || echo -)
    vbl_hit=$(sysctl -n debug.nvaccel_iop_vbl_hit 2>/dev/null || echo -)
    vbl_miss=$(sysctl -n debug.nvaccel_iop_vbl_miss 2>/dev/null || echo -)
    agdc=$(sysctl -n debug.xegfx_agdc 2>/dev/null || echo -)
    stage=$(sysctl -n debug.xegfx_stage 2>/dev/null || echo -)
    fb=$(sysctl -n debug.nvaccelfb 2>/dev/null || echo -)
    echo "[$(date +%T)] ws=$now mapped=$mapped starts=$starts iop_ok=$ok flips=$flips vbl_hit=$vbl_hit vbl_miss=$vbl_miss agdc=$agdc stage=$stage fb=$fb"
done

sleep 20
echo "=== log dump $(date '+%F %T') ==="
/usr/bin/log show --last 8m --style compact --info --debug \
    --predicate 'process == "WindowServer" AND (eventMessage CONTAINS "NativeXe" OR eventMessage CONTAINS "NXErrorDomain" OR eventMessage CONTAINS "coreanimation" OR eventMessage CONTAINS "CoreDisplay")' 2>/dev/null | tail -250
echo "=== crash reports ==="
ls -lt /Library/Logs/DiagnosticReports 2>/dev/null | head -12
echo "=== allow-list ==="
cat "$AL"
echo "=== onscreen watch end $(date '+%F %T') ==="
