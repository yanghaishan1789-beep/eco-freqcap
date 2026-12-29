#!/system/bin/sh
# 手动立即应用一次当前配置，并打印结果（调试用）
MODDIR="${0%/*}/.."
. "$MODDIR/scripts/util.sh"

apply_once
echo "已应用："
for pol in "$BIG_POLICY" "$PRIME_POLICY"; do
    [ -n "$pol" ] || continue
    printf '  %s max=%s\n' "$pol" "$(cat "$pol/scaling_max_freq" 2>/dev/null)"
    governor_dir "$pol"
    g="$GOV_DIR"
    if [ -n "$g" ]; then
        printf '    %s up=%s down=%s hispeed_freq=%s hispeed_load=%s\n' \
            "${g##*/}" \
            "$(cat "$g/up_rate_limit_us" 2>/dev/null)" \
            "$(cat "$g/down_rate_limit_us" 2>/dev/null)" \
            "$(cat "$g/hispeed_freq" 2>/dev/null)" \
            "$(cat "$g/hispeed_load" 2>/dev/null)"
    fi
    # 单 policy 机型 BIG 与 PRIME 相同，只打印一次
    [ "$BIG_POLICY" = "$PRIME_POLICY" ] && break
done
if discover_gpu; then
    printf '  GPU max=%s\n' "$(cat "$GPU_NODE" 2>/dev/null)"
fi
