#!/system/bin/sh
# v1.8 修复：旧版这里写的是 dirname/..，比模块目录高了一层，
# MODDIR 判断会走偏（快照恢复靠独立路径才没出事）。
MODDIR="${0%/*}"
. "$MODDIR/scripts/util.sh"

# 先停守护（其 trap 会恢复一次），避免它把刚恢复的值又压回去
stop_daemon

if restore_snapshot; then
    echo "已按快照恢复原始上限与工作点"
else
    echo "未找到快照，跳过恢复"
fi

# 快照目录与原版共享：原版还在启用时保留给它，只清自己的状态
if [ -d /data/adb/modules/eco_freqcap ] && \
   [ ! -f /data/adb/modules/eco_freqcap/disable ] && \
   [ ! -f /data/adb/modules/eco_freqcap/remove ]; then
    rm -f "$APPLIED_STATE" 2>/dev/null
    echo "原版 eco_freqcap 仍在启用，保留共享快照目录"
else
    rm -rf "$SNAP_DIR" 2>/dev/null
fi
exit 0
