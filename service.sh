#!/system/bin/sh
MODDIR="${0%/*}"
. "$MODDIR/scripts/util.sh"

# 等服务稳定
i=0
until [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || [ "$i" -ge 60 ]; do
    sleep 2
    i=$((i + 1))
done
[ -f "$MODDIR/disable" ] && exit 0

# 与原版 eco_freqcap 不可同时启用：两者会互相顶掉对方的封顶。
# 原版已禁用/待删除时不拦截，快照目录共享正好保留原始值。
if [ -d "$MODULES_ROOT/eco_freqcap" ] && \
   [ ! -f "$MODULES_ROOT/eco_freqcap/disable" ] && \
   [ ! -f "$MODULES_ROOT/eco_freqcap/remove" ]; then
    log "检测到原版 eco_freqcap 仍在启用，本模块退出，避免互相冲突"
    exit 0
fi

mkdir -p "$SNAP_DIR" 2>/dev/null

# 其他频率控制（模块与应用）只警告不拦截，见 util.sh
warn_other_freq_controllers

# 先停旧守护并等它恢复快照，再应用新配置，避免旧守护的恢复
# 把刚写好的封顶又顶回去（旧版顺序相反，靠守护首轮巡检补救）。
stop_daemon

# 开机路径、应用之前补录 hispeed 原值（此时 sysfs 已重置为默认值）
SNAPSHOT_HISPEED=1
apply_once 2>/dev/null
SNAPSHOT_HISPEED=0

setsid /system/bin/sh "$MODDIR/scripts/daemon.sh" >/dev/null 2>&1 </dev/null &
exit 0
