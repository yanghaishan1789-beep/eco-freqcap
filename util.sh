#!/system/bin/sh
# 省电限频 · 公共函数（v1.8.2）
#
# v1.8 修复要点：
#   - MOD_ID 与 module.prop 对齐（eco_freqcap_opt），不再误认原版模块目录
#   - 快照去重并保留最早一条：旧版 gov.snap 的去重 grep 用了字面量 \t，
#     从未匹配成功，重复条目会让卸载恢复到已被修改的值
#   - 快照新增 hispeed_freq / hispeed_load，卸载可完整恢复
#   - 只压低、不抬高：首次应用也不再顶掉厂商/温控压得更低的上限
#   - 记录自己写过的值（applied.state）：热改配置调高上限、或把
#     GPU_MAX_MHZ 改回 0 时，能真正抬回去，而不是等重启
#   - 配置一次性解析、节点只在值变化时写，减少守护进程的唤醒与写 sysfs
#   - 配置值做合理性校验，少写一个 0 不会把频率压到最低档
# v1.8.1（经第三方模型复核后修正）：
#   - 本机快照基线只有 1.7856/1.7472GHz，v1.8 的 1.9/2.0GHz 封顶高于
#     基线，CPU 限频实际不生效；默认配置改为基线以下的有效频点，
#     且封顶不低于快照原值时守护会写日志警告
#   - hispeed 快照只在开机 service 路径补录，热替换旧版时不再把
#     已被改过的值误记为原值
#   - 守护热路径改用 shell 内置 read + 内存缓存（频点表/调速器目录/
#     已应用值），进一步减少每轮 fork cat/awk
# v1.8.2（再次经第三方模型复核后修正）：
#   - com.*.freqcap 是普通 APK 包而非 Magisk 模块目录，检测改走
#     pm list packages / /data/app，不再只查 /data/adb/modules
#   - 配置注释里无效的放宽建议 1600000（吸附后不变）改为 1632000
#   - 调速器目录缓存每轮与 scaling_governor 核对，运行中切换
#     调速器（walt→schedutil）时自动失效重解析

MOD_ID=eco_freqcap_opt
if [ -n "$MODDIR" ] && [ -d "$MODDIR/config" ]; then
    :
elif [ -d "/data/adb/modules/$MOD_ID/config" ]; then
    MODDIR="/data/adb/modules/$MOD_ID"
else
    MODDIR="$(dirname "$0")/.."
fi
CONFIG="$MODDIR/config/eco.conf"

CPUFREQ_ROOT="${CPUFREQ_ROOT:-/sys/devices/system/cpu/cpufreq}"
# 快照目录沿用旧路径：从 v1.7 / 原版升级时保留最早记录的原始值，
# 避免把已被封顶的频率误记为“原始值”。与原版不可同时启用。
SNAP_DIR="${SNAP_DIR:-/data/adb/eco_freqcap}"
SNAP_MAX="$SNAP_DIR/max.snap"
SNAP_GOV="$SNAP_DIR/gov.snap"
APPLIED_STATE="$SNAP_DIR/applied.state"
LOG="$SNAP_DIR/eco.log"
GPU_SYSFS_ROOT="${GPU_SYSFS_ROOT:-/sys/class}"
MODULES_ROOT="${MODULES_ROOT:-/data/adb/modules}"
APP_ROOT="${APP_ROOT:-/data/app}"
BACKLIGHT_ROOT="${BACKLIGHT_ROOT:-/sys/class/backlight}"

export PATH="${PATH}:/data/adb/magisk:/data/adb/ksu/bin:/data/adb/ap/bin"

BIG_POLICY=""
PRIME_POLICY=""
GPU_NODE=""
GPU_AVAIL=""
SCREEN_NODE=""
# 守护热路径缓存（分号分隔的 key=value 串，避免每轮 fork cat/awk）
CACHE_AVAIL=""
CACHE_GOV=""
CACHE_APPLIED=""
CACHE_SNAP=""
CACHE_WARNED=""
READ_VAL=""
CLAMP_VAL=""
CLAMP_GPU_VAL=""
GOV_DIR=""
APPLIED_VAL=""
SNAP_VAL=""
CACHE_VAL=""
CACHE_OUT=""

# 读文件第一行到 READ_VAL（shell 内置，不 fork）
read_first_line() {
    READ_VAL=""
    IFS= read -r READ_VAL < "$1" 2>/dev/null
    return 0
}

# cache_get <cache串> <key>：结果放 CACHE_VAL，未命中为空
cache_get() {
    CACHE_VAL=""
    case ";$1;" in
        *";$2="*)
            _rest=${1#*"$2="}
            CACHE_VAL=${_rest%%;*}
            ;;
    esac
}

# cache_set <cache串> <key> <value>：结果放 CACHE_OUT
cache_set() {
    CACHE_OUT=""
    _old_ifs=$IFS
    IFS=';'
    for _entry in $1; do
        case "$_entry" in
            ""|"$2="*) ;;
            *) CACHE_OUT="$CACHE_OUT;$_entry" ;;
        esac
    done
    IFS=$_old_ifs
    CACHE_OUT="$CACHE_OUT;$2=$3"
}

is_uint() {
    case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac
}

log() {
    mkdir -p "$SNAP_DIR" 2>/dev/null
    sz=0
    [ -f "$LOG" ] && sz=$(wc -c < "$LOG" 2>/dev/null || echo 0)
    is_uint "$sz" || sz=0
    if [ "$sz" -gt 65536 ]; then
        tail -c 32768 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
    fi
    printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null
}

# 一次性解析配置到全局变量，避免守护每轮为每个键 fork sed。
# 只接受白名单键，不用 eval。
load_config() {
    DAILY_BIG=""; DAILY_PRIME=""
    HISPEED_BIG_RATIO=""; HISPEED_BIG_LOAD=""
    HISPEED_PRIME_RATIO=""; HISPEED_PRIME_LOAD=""
    UP_LIMIT_US=""; DOWN_LIMIT_US=""
    INTERVAL=5; INTERVAL_OFF=60
    GPU_MAX_MHZ=""
    [ -r "$CONFIG" ] || return 1
    _cr=$(printf '\r')
    while IFS= read -r _line || [ -n "$_line" ]; do
        _line=${_line%"$_cr"}
        while case "$_line" in [[:space:]]*) true ;; *) false ;; esac; do
            _line=${_line#?}
        done
        case "$_line" in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
        _key=${_line%%=*}
        _val=${_line#*=}
        while case "$_key" in *[[:space:]]) true ;; *) false ;; esac; do
            _key=${_key%?}
        done
        _val=${_val%%#*}
        while case "$_val" in [[:space:]]*) true ;; *) false ;; esac; do
            _val=${_val#?}
        done
        while case "$_val" in *[[:space:]]) true ;; *) false ;; esac; do
            _val=${_val%?}
        done
        case "$_key" in
            DAILY_BIG) DAILY_BIG=$_val ;;
            DAILY_PRIME) DAILY_PRIME=$_val ;;
            HISPEED_BIG_RATIO) HISPEED_BIG_RATIO=$_val ;;
            HISPEED_BIG_LOAD) HISPEED_BIG_LOAD=$_val ;;
            HISPEED_PRIME_RATIO) HISPEED_PRIME_RATIO=$_val ;;
            HISPEED_PRIME_LOAD) HISPEED_PRIME_LOAD=$_val ;;
            UP_LIMIT_US) UP_LIMIT_US=$_val ;;
            DOWN_LIMIT_US) DOWN_LIMIT_US=$_val ;;
            INTERVAL) INTERVAL=$_val ;;
            INTERVAL_OFF) INTERVAL_OFF=$_val ;;
            GPU_MAX_MHZ) GPU_MAX_MHZ=$_val ;;
        esac
    done < "$CONFIG"
    return 0
}

# 兼容旧调用方式（手动脚本用），守护进程走 load_config。
read_cfg() {
    [ -r "$CONFIG" ] || return 1
    sed -n "s/^[[:space:]]*$1[[:space:]]*=//p" "$CONFIG" 2>/dev/null | tail -n 1 | \
        sed -e 's/[[:space:]]*#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/\r$//'
}

# 从 scaling_available_frequencies 取不超过目标的最高档，结果放 CLAMP_VAL
clamp_freq() {
    pol="$1"; target="$2"
    CLAMP_VAL=""
    is_uint "$target" || return 1
    [ "$target" -le 0 ] && return 1
    cache_get "$CACHE_AVAIL" "$pol"
    avail="$CACHE_VAL"
    if [ -z "$avail" ]; then
        read_first_line "$pol/scaling_available_frequencies"
        avail="$READ_VAL"
        if [ -n "$avail" ]; then
            cache_set "$CACHE_AVAIL" "$pol" "$avail"
            CACHE_AVAIL="$CACHE_OUT"
        fi
    fi
    [ -z "$avail" ] && { CLAMP_VAL="$target"; return 0; }
    best=""; lo=""
    for f in $avail; do
        is_uint "$f" || continue
        if [ -z "$lo" ] || [ "$f" -lt "$lo" ]; then lo="$f"; fi
        if [ "$f" -le "$target" ]; then
            if [ -z "$best" ] || [ "$f" -gt "$best" ]; then best="$f"; fi
        fi
    done
    [ -z "$best" ] && best="$lo"
    CLAMP_VAL="$best"
    return 0
}

# GPU 上限节点发现：优先高通 KGSL 的 max_gpuclk，其次 devfreq。结果缓存。
discover_gpu() {
    if [ -n "$GPU_NODE" ] && [ -w "$GPU_NODE" ]; then
        return 0
    fi
    GPU_NODE=""; GPU_AVAIL=""
    for n in "$GPU_SYSFS_ROOT"/kgsl/kgsl-3d0/max_gpuclk \
             "$GPU_SYSFS_ROOT"/devfreq/*kgsl*/max_freq; do
        [ -w "$n" ] || continue
        GPU_NODE="$n"; break
    done
    [ -n "$GPU_NODE" ] || return 1
    d="$(dirname "$GPU_NODE")"
    read_first_line "$d/gpu_available_frequencies"
    GPU_AVAIL="$READ_VAL"
    if [ -z "$GPU_AVAIL" ]; then
        read_first_line "$d/available_frequencies"
        GPU_AVAIL="$READ_VAL"
    fi
    return 0
}

# 从 GPU 可用频点里取不超过目标的最高档，结果放 CLAMP_GPU_VAL
clamp_gpu() {
    target="$1"
    CLAMP_GPU_VAL=""
    is_uint "$target" || return 1
    [ "$target" -le 0 ] && return 1
    [ -z "$GPU_AVAIL" ] && { CLAMP_GPU_VAL="$target"; return 0; }
    best=""; lo=""
    for f in $GPU_AVAIL; do
        is_uint "$f" || continue
        if [ -z "$lo" ] || [ "$f" -lt "$lo" ]; then lo="$f"; fi
        if [ "$f" -le "$target" ]; then
            if [ -z "$best" ] || [ "$f" -gt "$best" ]; then best="$f"; fi
        fi
    done
    [ -z "$best" ] && best="$lo"
    CLAMP_GPU_VAL="$best"
    return 0
}

# 按 cpuinfo_max_freq 排序：最高=PRIME，次高=BIG
discover_policies() {
    BIG_POLICY=""; PRIME_POLICY=""
    top=""; topf=0; second=""; secondf=0
    for d in "$CPUFREQ_ROOT"/policy*; do
        [ -d "$d" ] || continue
        read_first_line "$d/cpuinfo_max_freq"
        f="$READ_VAL"
        is_uint "$f" || continue
        if [ "$f" -gt "$topf" ]; then
            second="$top"; secondf="$topf"; top="$d"; topf="$f"
        elif [ "$f" -gt "$secondf" ]; then
            second="$d"; secondf="$f"
        fi
    done
    PRIME_POLICY="$top"
    BIG_POLICY="${second:-$top}"
}

# 当前调速器的参数目录，结果放 GOV_DIR：优先 scaling_governor 实际值，
# 避免 schedutil 目录存在但实际在跑 walt 时记错/写错节点。
# 缓存每轮与 scaling_governor 核对（内置 read，开销极小），
# 运行中切换调速器时自动失效重解析。
governor_dir() {
    pol="$1"
    read_first_line "$pol/scaling_governor"
    gov="$READ_VAL"
    cache_get "$CACHE_GOV" "$pol"
    if [ -n "$CACHE_VAL" ]; then
        if [ -z "$gov" ] || [ "$CACHE_VAL" = "$pol/$gov" ]; then
            GOV_DIR="$CACHE_VAL"
            return 0
        fi
    fi
    GOV_DIR=""
    if [ -n "$gov" ] && [ -d "$pol/$gov" ]; then
        GOV_DIR="$pol/$gov"
    else
        for g in walt schedutil interactive; do
            if [ -d "$pol/$g" ]; then
                GOV_DIR="$pol/$g"
                break
            fi
        done
    fi
    if [ -n "$GOV_DIR" ]; then
        cache_set "$CACHE_GOV" "$pol" "$GOV_DIR"
        CACHE_GOV="$CACHE_OUT"
        return 0
    fi
    return 1
}

# 其他频率控制的检测（只警告不拦截）：
# fas-rs / scene_systemless 是 Magisk 模块目录，看 disable/remove；
# com.*.freqcap 是普通 APK 包，查 pm / /data/app。
# 多套控制互相覆盖时以最后写入者为准，建议只保留一套。
warn_other_freq_controllers() {
    for _other in fas-rs scene_systemless; do
        if [ -d "$MODULES_ROOT/$_other" ] && \
           [ ! -f "$MODULES_ROOT/$_other/disable" ] && \
           [ ! -f "$MODULES_ROOT/$_other/remove" ]; then
            log "WARN 检测到其他频率控制模块 $_other 仍在启用，可能与本模块互相覆盖，建议只保留一套频率控制"
        fi
    done
    for _pkg in com.ruoqing.freqcap com.ktwo.freqcap com.mess1on.socfreqcap; do
        _found=0
        if command -v pm >/dev/null 2>&1; then
            if pm list packages "$_pkg" 2>/dev/null | grep -q "^package:$_pkg$"; then
                _found=1
            fi
        fi
        if [ "$_found" -eq 0 ]; then
            for _d in "$APP_ROOT"/*"$_pkg"*; do
                if [ -e "$_d" ]; then
                    _found=1
                    break
                fi
            done
        fi
        if [ "$_found" -eq 1 ]; then
            log "WARN 检测到频率控制应用 $_pkg 已安装，可能与本模块互相覆盖频率，建议只保留一套频率控制"
        fi
    done
    return 0
}

write_if_diff() {
    path="$1"; val="$2"
    [ -e "$path" ] || return 0
    read_first_line "$path"
    [ "$READ_VAL" = "$val" ] || printf '%s\n' "$val" > "$path" 2>/dev/null
}

# 快照去重：保留每个节点最早一条（那才是未被本模块改动过的原始值）。
# 旧版 gov.snap 可能积累了大量重复条目，靠这一步修复。
sanitize_snapshots() {
    mkdir -p "$SNAP_DIR" 2>/dev/null || return 1
    if [ -s "$SNAP_MAX" ]; then
        awk -F'|' '!seen[$1]++' "$SNAP_MAX" > "$SNAP_MAX.tmp" 2>/dev/null && \
            mv -f "$SNAP_MAX.tmp" "$SNAP_MAX"
    fi
    if [ -s "$SNAP_GOV" ]; then
        _tab=$(printf '\t')
        awk -F"$_tab" '!seen[$1]++' "$SNAP_GOV" > "$SNAP_GOV.tmp" 2>/dev/null && \
            mv -f "$SNAP_GOV.tmp" "$SNAP_GOV"
    fi
    return 0
}

_add_snap() {
    grep -qF "$1|" "$SNAP_MAX" 2>/dev/null && return 0
    printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$SNAP_MAX" 2>/dev/null
}

_add_gov_snap() {
    [ -n "$2" ] || return 0
    _tab=$(printf '\t')
    grep -qF "$1$_tab" "$SNAP_GOV" 2>/dev/null && return 0
    printf '%s\t%s\n' "$1" "$2" >> "$SNAP_GOV" 2>/dev/null
}

# 快照：记录会被改动的节点（增量补录，不覆盖已有条目）
save_snapshot() {
    mkdir -p "$SNAP_DIR" 2>/dev/null || return 1
    [ -e "$SNAP_MAX" ] || : > "$SNAP_MAX" 2>/dev/null || return 1
    [ -e "$SNAP_GOV" ] || : > "$SNAP_GOV" 2>/dev/null
    sanitize_snapshots
    for pol in "$CPUFREQ_ROOT"/policy*; do
        [ -r "$pol/scaling_max_freq" ] || continue
        v="$(cat "$pol/scaling_max_freq" 2>/dev/null)"
        m="$(stat -c %a "$pol/scaling_max_freq" 2>/dev/null)"
        is_uint "$v" || continue
        is_uint "$m" || m=644
        _add_snap "$pol/scaling_max_freq" "$v" "$m"
        governor_dir "$pol"
        g="$GOV_DIR"
        [ -n "$g" ] || continue
        # hispeed 只在开机 service 路径补录（SNAPSHOT_HISPEED=1）：
        # 热替换运行中的旧版时，当前值已被旧版改过，不能记为原值。
        if [ "$SNAPSHOT_HISPEED" = "1" ]; then
            _nodes="target_loads up_rate_limit_us down_rate_limit_us hispeed_freq hispeed_load"
        else
            _nodes="target_loads up_rate_limit_us down_rate_limit_us"
        fi
        for node in $_nodes; do
            [ -r "$g/$node" ] || continue
            _add_gov_snap "$g/$node" "$(cat "$g/$node" 2>/dev/null)"
        done
    done
    if discover_gpu; then
        v="$(cat "$GPU_NODE" 2>/dev/null)"
        m="$(stat -c %a "$GPU_NODE" 2>/dev/null)"
        if is_uint "$v"; then
            is_uint "$m" || m=644
            _add_snap "$GPU_NODE" "$v" "$m"
        fi
    fi
    [ -s "$SNAP_MAX" ]
}

get_snap_value() {
    [ -r "$SNAP_MAX" ] || return 1
    awk -F'|' -v p="$1" '$1 == p { print $2; exit }' "$SNAP_MAX" 2>/dev/null
}

# 已应用值：先查内存缓存，未命中再读文件，结果放 APPLIED_VAL
get_applied() {
    cache_get "$CACHE_APPLIED" "$1"
    if [ -n "$CACHE_VAL" ]; then
        APPLIED_VAL="$CACHE_VAL"
        return 0
    fi
    APPLIED_VAL=""
    [ -r "$APPLIED_STATE" ] || return 1
    APPLIED_VAL="$(awk -F'|' -v p="$1" '$1 == p { print $2; exit }' "$APPLIED_STATE" 2>/dev/null)"
    if [ -n "$APPLIED_VAL" ]; then
        cache_set "$CACHE_APPLIED" "$1" "$APPLIED_VAL"
        CACHE_APPLIED="$CACHE_OUT"
    fi
    return 0
}

set_applied() {
    cache_set "$CACHE_APPLIED" "$1" "$2"
    CACHE_APPLIED="$CACHE_OUT"
    mkdir -p "$SNAP_DIR" 2>/dev/null || return 1
    if [ -f "$APPLIED_STATE" ]; then
        awk -F'|' -v p="$1" '$1 != p' "$APPLIED_STATE" > "$APPLIED_STATE.tmp" 2>/dev/null
    else
        : > "$APPLIED_STATE.tmp" 2>/dev/null
    fi
    printf '%s|%s\n' "$1" "$2" >> "$APPLIED_STATE.tmp" 2>/dev/null
    mv -f "$APPLIED_STATE.tmp" "$APPLIED_STATE" 2>/dev/null
}

clear_applied() {
    cache_set "$CACHE_APPLIED" "$1" ""
    CACHE_APPLIED="$CACHE_OUT"
    [ -f "$APPLIED_STATE" ] || return 0
    awk -F'|' -v p="$1" '$1 != p' "$APPLIED_STATE" > "$APPLIED_STATE.tmp" 2>/dev/null && \
        mv -f "$APPLIED_STATE.tmp" "$APPLIED_STATE" 2>/dev/null
}

# 快照原值（带缓存），结果放 SNAP_VAL
get_snap_cached() {
    cache_get "$CACHE_SNAP" "$1"
    if [ -n "$CACHE_VAL" ]; then
        SNAP_VAL="$CACHE_VAL"
        return 0
    fi
    SNAP_VAL="$(get_snap_value "$1")"
    if [ -n "$SNAP_VAL" ]; then
        cache_set "$CACHE_SNAP" "$1" "$SNAP_VAL"
        CACHE_SNAP="$CACHE_OUT"
    fi
    return 0
}

# 封顶不低于快照基线时限频不生效，日志警告一次（每个目标值一次）
warn_if_cap_ineffective() {
    path="$1"; want="$2"
    get_snap_cached "$path"
    is_uint "$SNAP_VAL" || return 0
    [ "$want" -ge "$SNAP_VAL" ] || return 0
    cache_get "$CACHE_WARNED" "$path:$want"
    [ -n "$CACHE_VAL" ] && return 0
    cache_set "$CACHE_WARNED" "$path:$want" "1"
    CACHE_WARNED="$CACHE_OUT"
    log "WARN $path 封顶 $want 不低于快照基线 $SNAP_VAL，限频不生效；如需限频请把配置调到基线以下的有效频点"
    return 0
}

# 把上限写到 want：只压低；只有当当前值正是我们上次写的值时才允许抬高
# （热改配置调高上限）。厂商/温控压得更低时不干预。
apply_max_cap() {
    path="$1"; want="$2"
    is_uint "$want" || return 1
    [ "$want" -gt 0 ] || return 1
    read_first_line "$path"
    cur="$READ_VAL"
    is_uint "$cur" || return 1
    get_applied "$path"
    last="$APPLIED_VAL"
    if [ "$cur" -gt "$want" ]; then
        printf '%s\n' "$want" > "$path" 2>/dev/null || return 1
        [ "$last" = "$want" ] || set_applied "$path" "$want"
    elif [ "$cur" -lt "$want" ] && [ -n "$last" ] && [ "$cur" -eq "$last" ]; then
        printf '%s\n' "$want" > "$path" 2>/dev/null || return 1
        set_applied "$path" "$want"
    elif [ "$cur" -eq "$want" ] && [ "$last" != "$want" ]; then
        set_applied "$path" "$want"
    fi
    return 0
}

# 取消封顶时把上限恢复到快照原值（仅当当前值是我们写的）。
restore_cap_if_ours() {
    path="$1"
    read_first_line "$path"
    cur="$READ_VAL"
    get_applied "$path"
    last="$APPLIED_VAL"
    is_uint "$cur" || return 0
    [ -n "$last" ] && [ "$cur" -eq "$last" ] || return 0
    orig="$(get_snap_value "$path")"
    is_uint "$orig" || return 0
    case "$path" in
        */scaling_max_freq)
            clamp_freq "${path%/*}" "$orig"
            orig="$CLAMP_VAL" ;;
        *)
            if discover_gpu && [ "$path" = "$GPU_NODE" ]; then
                clamp_gpu "$orig"
                orig="$CLAMP_GPU_VAL"
            fi
            ;;
    esac
    is_uint "$orig" || return 0
    printf '%s\n' "$orig" > "$path" 2>/dev/null
    clear_applied "$path"
    return 0
}

restore_snapshot() {
    [ -r "$SNAP_MAX" ] || return 1
    sanitize_snapshots
    while IFS='|' read -r path val mode; do
        [ -n "$path" ] && [ -e "$path" ] || continue
        is_uint "$val" || continue
        # 快照可能来自旧系统版本，恢复前吸附到当前可用频点
        case "$path" in
            */scaling_max_freq)
                clamp_freq "${path%/*}" "$val"
                is_uint "$CLAMP_VAL" && val="$CLAMP_VAL"
                ;;
            *)
                if discover_gpu && [ "$path" = "$GPU_NODE" ]; then
                    clamp_gpu "$val"
                    is_uint "$CLAMP_GPU_VAL" && val="$CLAMP_GPU_VAL"
                fi
                ;;
        esac
        chmod 0644 "$path" 2>/dev/null
        printf '%s\n' "$val" > "$path" 2>/dev/null
        chmod "${mode:-644}" "$path" 2>/dev/null
    done < "$SNAP_MAX"
    if [ -r "$SNAP_GOV" ]; then
        _tab=$(printf '\t')
        while IFS="$_tab" read -r path val; do
            [ -n "$path" ] && [ -e "$path" ] || continue
            [ -n "$val" ] || continue
            chmod 0644 "$path" 2>/dev/null
            printf '%s\n' "$val" > "$path" 2>/dev/null
        done < "$SNAP_GOV"
    fi
    rm -f "$APPLIED_STATE" 2>/dev/null
    CACHE_APPLIED=""
    return 0
}

# CPU 封顶。目标低于 500MHz 视为配置写错（多半少写了 0），按取消封顶处理。
apply_cpu_cap() {
    pol="$1"; target="$2"
    [ -n "$pol" ] || return 0
    if is_uint "$target" && [ "$target" -ge 500000 ]; then
        clamp_freq "$pol" "$target"
        want="$CLAMP_VAL"
        if [ -n "$want" ]; then
            warn_if_cap_ineffective "$pol/scaling_max_freq" "$want"
            apply_max_cap "$pol/scaling_max_freq" "$want"
        fi
    else
        restore_cap_if_ours "$pol/scaling_max_freq"
    fi
    return 0
}

# GPU 上限：0 = 取消封顶并恢复原值；100~2000MHz 之外视为写错，不干预。
apply_gpu() {
    gmax="${1:-$GPU_MAX_MHZ}"
    is_uint "$gmax" || return 0
    discover_gpu || return 0
    if [ "$gmax" -eq 0 ]; then
        restore_cap_if_ours "$GPU_NODE"
        return 0
    fi
    if [ "$gmax" -lt 100 ] || [ "$gmax" -gt 2000 ]; then
        return 0
    fi
    clamp_gpu "$((gmax * 1000000))"
    want="$CLAMP_GPU_VAL"
    if [ -n "$want" ]; then
        warn_if_cap_ineffective "$GPU_NODE" "$want"
        apply_max_cap "$GPU_NODE" "$want"
    fi
    return 0
}

# 屏幕状态检测：优先 bl_power（0=亮，非0=灭），其次 brightness（0=灭）
detect_screen_node() {
    SCREEN_NODE=""
    for n in "$BACKLIGHT_ROOT"/panel0-backlight/bl_power \
             "$BACKLIGHT_ROOT"/panel0-backlight/brightness \
             "$BACKLIGHT_ROOT"/*/brightness; do
        [ -r "$n" ] || continue
        SCREEN_NODE="$n"
        break
    done
}

is_screen_off() {
    [ -n "$SCREEN_NODE" ] || detect_screen_node
    [ -n "$SCREEN_NODE" ] || return 1
    read_first_line "$SCREEN_NODE"
    v="$READ_VAL"
    is_uint "$v" || return 1
    case "$SCREEN_NODE" in
        */bl_power) [ "$v" != "0" ] ;;
        *) [ "$v" = "0" ] ;;
    esac
}

# 升降频限速：只在值被系统改掉时补写，不再每轮无谓写 sysfs。
apply_rate_limits() {
    pol="$1"
    up="${2:-$UP_LIMIT_US}"
    down="${3:-$DOWN_LIMIT_US}"
    [ -n "$pol" ] || return 0
    governor_dir "$pol"
    g="$GOV_DIR"
    [ -n "$g" ] || return 0
    if is_uint "$up" && [ "$up" -le 100000 ]; then
        write_if_diff "$g/up_rate_limit_us" "$up"
    fi
    if is_uint "$down" && [ "$down" -le 100000 ]; then
        write_if_diff "$g/down_rate_limit_us" "$down"
    fi
    return 0
}

# walt hispeed：hispeed_freq = 当前封顶 × 千分比；hispeed_load = 负载阈值。
# ratio 钳制在 300~1000，load 钳制在 10~100，防配置写错。
apply_hispeed() {
    pol="$1"; ratio="$2"; load="$3"
    [ -n "$pol" ] && [ -d "$pol/walt" ] || return 0
    is_uint "$ratio" || return 0
    [ "$ratio" -lt 300 ] && ratio=300
    [ "$ratio" -gt 1000 ] && ratio=1000
    read_first_line "$pol/scaling_max_freq"
    max="$READ_VAL"
    is_uint "$max" || return 0
    clamp_freq "$pol" "$((max * ratio / 1000))"
    want="$CLAMP_VAL"
    [ -n "$want" ] && write_if_diff "$pol/walt/hispeed_freq" "$want"
    if is_uint "$load"; then
        [ "$load" -lt 10 ] && load=10
        [ "$load" -gt 100 ] && load=100
        write_if_diff "$pol/walt/hispeed_load" "$load"
    fi
    return 0
}

# 停掉旧守护：校验 pid 确实是本模块的 daemon.sh，避免 pid 复用误杀；
# 等它退出（其 trap 会恢复快照）后再返回，超时才强杀。
stop_daemon() {
    pid_file="$SNAP_DIR/daemon.pid"
    [ -f "$pid_file" ] || return 0
    old="$(cat "$pid_file" 2>/dev/null)"
    if ! is_uint "$old"; then
        rm -f "$pid_file" 2>/dev/null
        return 0
    fi
    if [ -r "/proc/$old/cmdline" ]; then
        cmd="$(tr '\000' ' ' < "/proc/$old/cmdline" 2>/dev/null)"
        case "$cmd" in
            *daemon.sh*) ;;
            *) rm -f "$pid_file" 2>/dev/null; return 0 ;;
        esac
    fi
    kill "$old" 2>/dev/null
    i=0
    while [ "$i" -lt 5 ] && kill -0 "$old" 2>/dev/null; do
        sleep 1
        i=$((i + 1))
    done
    if kill -0 "$old" 2>/dev/null; then
        kill -9 "$old" 2>/dev/null
    fi
    rm -f "$pid_file" 2>/dev/null
    return 0
}

apply_once() {
    discover_policies
    [ -n "$PRIME_POLICY" ] || return 1
    save_snapshot || log "WARN 快照写入失败，卸载将无法恢复原值"
    load_config || return 1
    if [ -n "$BIG_POLICY" ] && [ "$BIG_POLICY" != "$PRIME_POLICY" ]; then
        apply_cpu_cap "$BIG_POLICY" "$DAILY_BIG"
        apply_rate_limits "$BIG_POLICY"
        apply_hispeed "$BIG_POLICY" "$HISPEED_BIG_RATIO" "$HISPEED_BIG_LOAD"
    fi
    apply_cpu_cap "$PRIME_POLICY" "$DAILY_PRIME"
    apply_rate_limits "$PRIME_POLICY"
    apply_hispeed "$PRIME_POLICY" "$HISPEED_PRIME_RATIO" "$HISPEED_PRIME_LOAD"
    apply_gpu
    return 0
}
