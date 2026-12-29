#!/system/bin/sh
# 省电限频 · 常驻守护：只在被顶高时压回，不改其他节点（v1.8.1）
MODDIR="${0%/*}/.."
. "$MODDIR/scripts/util.sh"

PID_FILE="$SNAP_DIR/daemon.pid"
SLEEP_PID=""

cleanup() {
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
    read -r p < "$PID_FILE" 2>/dev/null
    if [ "$p" = "$$" ]; then
        rm -f "$PID_FILE" 2>/dev/null
        restore_snapshot
        log "守护退出，已按快照恢复"
    fi
    exit 0
}
trap cleanup INT TERM HUP

# 可被信号打断的 sleep：熄屏 60 秒巡检时收到 TERM 也能立即恢复退出，
# 不必等 sleep 结束或被强杀。
sleep_iv() {
    sleep "$1" &
    SLEEP_PID=$!
    wait "$SLEEP_PID" 2>/dev/null
    SLEEP_PID=""
}

mkdir -p "$SNAP_DIR" 2>/dev/null
printf '%s\n' "$$" > "$PID_FILE"
log "守护启动 pid=$$"

# 补录尚未记录的节点，保证退出/卸载时能还原。
# hispeed 不在这里补录：守护启动时它已被 apply_once 改过，
# 原值只能在开机 service 路径、应用之前记录。
SNAPSHOT_HISPEED=0
save_snapshot 2>/dev/null
discover_policies

while :; do
    if ! load_config; then
        sleep_iv 5
        continue
    fi

    # 亮屏 5 秒一巡，熄屏 60 秒一巡：熄屏负载低，没必要频繁唤醒打断深睡
    if is_screen_off; then
        iv="$INTERVAL_OFF"
        is_uint "$iv" || iv=60
        [ "$iv" -lt 10 ] && iv=10
        [ "$iv" -gt 600 ] && iv=600
    else
        iv="$INTERVAL"
        is_uint "$iv" || iv=5
        [ "$iv" -lt 2 ] && iv=2
        [ "$iv" -gt 300 ] && iv=300
    fi

    # policy 拓扑不会变，缓存；仅在失效时重新发现
    if [ -z "$PRIME_POLICY" ] || [ ! -d "$PRIME_POLICY" ]; then
        discover_policies
    fi
    if [ -z "$PRIME_POLICY" ]; then
        sleep_iv "$iv"
        continue
    fi

    # 上限：只在当前值更高时压回；热改配置调高时靠 applied.state 抬回；
    # 厂商/温控压得更低时尊重其值。
    if [ -n "$BIG_POLICY" ] && [ "$BIG_POLICY" != "$PRIME_POLICY" ]; then
        apply_cpu_cap "$BIG_POLICY" "$DAILY_BIG"
        apply_rate_limits "$BIG_POLICY"
        apply_hispeed "$BIG_POLICY" "$HISPEED_BIG_RATIO" "$HISPEED_BIG_LOAD"
    fi
    apply_cpu_cap "$PRIME_POLICY" "$DAILY_PRIME"
    apply_rate_limits "$PRIME_POLICY"
    apply_hispeed "$PRIME_POLICY" "$HISPEED_PRIME_RATIO" "$HISPEED_PRIME_LOAD"

    # GPU：被系统/热管理顶高时压回；改回 0 时恢复原值
    apply_gpu

    sleep_iv "$iv"
done
