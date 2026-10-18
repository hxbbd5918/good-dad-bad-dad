#!/bin/sh
# SPDX-License-Identifier: MIT
# All UCI and JSON values are data. Never source configuration or use eval.
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

NS_STATE=/tmp/network-stability
NS_CONFIG=network_stability
NS_IFB=nstest-ifb
NS_ROOT=1a90:
NS_NETEM=1a91:
NS_LOG_LIMIT=262144

# Serialize the RAM-only log; keep at most two ~256 KiB files.
ns_log_lock() {
    local attempt lock_pid
    mkdir -p "$NS_STATE" || return 1
    chmod 700 "$NS_STATE"
    for attempt in 1 2 3 4 5; do
        if mkdir "$NS_STATE/log.lock" 2>/dev/null; then
            printf '%s\n' "$$" > "$NS_STATE/log.lock/pid"
            trap 'rm -f "$NS_STATE/log.lock/pid"; rmdir "$NS_STATE/log.lock" 2>/dev/null' EXIT
            trap 'exit 0' INT TERM
            return 0
        fi
        lock_pid=$(cat "$NS_STATE/log.lock/pid" 2>/dev/null)
        if ns_uint "$lock_pid" 1 4194304 && ! kill -0 "$lock_pid" 2>/dev/null; then
            rm -f "$NS_STATE/log.lock/pid"
            rmdir "$NS_STATE/log.lock" 2>/dev/null || :
        fi
        # Some OpenWrt BusyBox builds reject fractional sleep values.
        sleep 1
    done
    return 1
}
ns_log() (
    umask 077
    ns_log_lock || exit 0
    level="$1"; shift
    message=$(printf '%s' "$*" | tr '\r\n' '  ' | head -c 4096)
    if [ -f "$NS_STATE/events.log" ] && [ "$(wc -c < "$NS_STATE/events.log")" -ge "$NS_LOG_LIMIT" ]; then
        mv "$NS_STATE/events.log" "$NS_STATE/events.previous.log" || exit 0
    fi
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$message" >> "$NS_STATE/events.log"
    exit 0
)
ns_read_logs() {
    { [ ! -f "$NS_STATE/events.previous.log" ] || cat "$NS_STATE/events.previous.log";
      [ ! -f "$NS_STATE/events.log" ] || cat "$NS_STATE/events.log"; } | tail -n 2000
}
ns_clear_logs() (
    umask 077
    ns_log_lock || { printf '%s\n' '日志正在更新，请稍后再试。' >&2; exit 1; }
    rm -f "$NS_STATE/events.previous.log"
    local reason='日志已手动清空。'
    [ "${1:-}" != scheduled ] || reason='日志已按每日设置自动清空；测试继续，包数统计未清零。'
    printf '%s [信息] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$reason" > "$NS_STATE/events.log"
    printf '%s:%s\n' "$(ns_uptime)" "$$" > "$NS_STATE/log-clear-id"
)
ns_counters() {
    local output
    output=$(tc -s qdisc show dev "$1" 2>/dev/null) || return 1
    printf '%s\n' "$output" | awk '
        $1 == "qdisc" { selected = ($2 == "netem" && $3 == "1a91:") }
        selected && $1 == "Sent" {
            gsub(/[,()]/, " "); drops=0;
            for (i=1;i<=NF;i++) if ($i == "dropped") drops=$(i+1);
            print $2, $4, drops; found=1; exit;
        }
        END { if (!found) exit 1 }'
}
ns_target_counters() {
    local down up=''
    down=$(tc -s filter show dev "$1" parent "$NS_ROOT" 2>/dev/null) || return 1
    [ "$2" != 1 ] || up=$(tc -s filter show dev "$1" parent ffff: 2>/dev/null) || return 1
    { printf 'NST_DIRECTION down\n%s\nNST_DIRECTION up\n%s\n' "$down" "$up"; } | awk '
        $1 == "NST_DIRECTION" { direction=$2; eligible=0; next }
        $1 == "filter" {
            eligible=0; address=""; action=0;
            for (i=1;i<NF;i++) if ($i == "pref") eligible=($(i+1)>=10000);
        }
        eligible && ($1 == "dst_mac" || $1 == "src_mac" || $1 == "dst_ip" || $1 == "src_ip") {
            address=tolower($2); sub(/\/.*/, "", address);
        }
        eligible && $1 == "action" && $2 == "order" { action=1 }
        eligible && action && address != "" && $1 == "Sent" { count[direction SUBSEP address]+=$4; action=0 }
        END { for (key in count) { split(key, parts, SUBSEP); printf "%s %s %.0f\n",parts[1],parts[2],count[key] } }'
}
ns_error() { printf '%s\n' "$*" >&2; ns_log 错误 "$*"; return 1; }
ns_uint() {
    case "$1" in ''|*[!0-9]*|0[0-9]*) return 1;; esac
    [ "${#1}" -le 10 ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]
}
ns_time() { printf '%s\n' "$1" | grep -Eq '^([01][0-9]|2[0-3]):[0-5][0-9]$'; }
ns_ipv4() {
    printf '%s\n' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' || return 1
    local old_ifs="$IFS" part first=1
    IFS=.; set -- $1; IFS="$old_ifs"
    for part in "$@"; do
        ns_uint "$part" 0 255 || return 1
        if [ "$first" = 1 ]; then [ "$part" -gt 0 ] && [ "$part" -lt 224 ] && [ "$part" -ne 127 ] || return 1; first=0; fi
    done
}
ns_mac() {
    printf '%s\n' "$1" | grep -Eq '^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$' || return 1
    case "$1" in 00:00:00:00:00:00|ff:ff:ff:ff:ff:ff) return 1;; esac
    # The low bit of the first octet must be zero (unicast).
    case "$1" in ?[02468aAcCeE]:*) return 0;; *) return 1;; esac
}
ns_load() {
    . /lib/functions.sh
    config_load "$NS_CONFIG"
    config_get interface main interface br-lan
    config_get targets main targets ''
    config_get mode main mode mild
    config_get plan_type main plan_type daily
    config_get weekly_slots main weekly_slots ''
    config_get upload main upload 1
    config_get autostart main autostart 0
    config_get duration main duration 0
    config_get schedule main schedule 1
    config_get start_time main start_time 20:30
    config_get end_time main end_time 22:00
    config_get delay main delay 80
    config_get jitter main jitter 20
    config_get loss main loss 1
    config_get delay_min main delay_min 30
    config_get delay_max main delay_max 100
    config_get jitter_min main jitter_min 5
    config_get jitter_max main jitter_max 25
    config_get loss_min main loss_min 0
    config_get loss_max main loss_max 2
    config_get period_min main period_min 20
    config_get period_max main period_max 60
    config_get normal_percent main normal_percent 45
    config_get pass_ports main pass_ports '53 443 67 68 123'
    config_get log_interval main log_interval 5
    config_get log_auto_clear main log_auto_clear 0
    config_get log_clear_time main log_clear_time 04:00
    config_get mild_delay main mild_delay 30
    config_get mild_jitter main mild_jitter 15
    config_get mild_loss main mild_loss 1
    config_get medium_delay main medium_delay 90
    config_get medium_jitter main medium_jitter 45
    config_get medium_loss main medium_loss 3
    config_get severe_delay main severe_delay 150
    config_get severe_jitter main severe_jitter 60
    config_get severe_loss main severe_loss 9
    config_get trigger_gap_min main trigger_gap_min 30
    config_get trigger_gap_max main trigger_gap_max 120
    config_get trigger_hold_min main trigger_hold_min 10
    config_get trigger_hold_max main trigger_hold_max 30
    config_get burst_level main burst_level mild
    # The removed three-template mode becomes a fixed continuous grade.
    [ "$mode" != template_random ] || mode="$burst_level"
}
ns_add_settings_json() {
    # Export the effective values already loaded with defaults, not raw missing UCI options.
    json_add_string interface "$interface"
    json_add_string mode "$mode"
    json_add_string plan_type "${plan_type:-daily}"
    json_add_array weekly_slots
    local slot
    for slot in ${weekly_slots:-}; do json_add_string '' "$slot"; done
    json_close_array
    json_add_string burst_level "$burst_level"
    json_add_string upload "$upload"
    json_add_string autostart "$autostart"
    json_add_string duration "$duration"
    json_add_string schedule "$schedule"
    json_add_string start_time "$start_time"
    json_add_string end_time "$end_time"
    json_add_string delay "$delay"
    json_add_string jitter "$jitter"
    json_add_string loss "$loss"
    json_add_string delay_min "$delay_min"
    json_add_string delay_max "$delay_max"
    json_add_string jitter_min "$jitter_min"
    json_add_string jitter_max "$jitter_max"
    json_add_string loss_min "$loss_min"
    json_add_string loss_max "$loss_max"
    json_add_string period_min "$period_min"
    json_add_string period_max "$period_max"
    json_add_string normal_percent "$normal_percent"
    json_add_string pass_ports "$pass_ports"
    json_add_string log_interval "$log_interval"
    json_add_string log_auto_clear "$log_auto_clear"
    json_add_string log_clear_time "$log_clear_time"
    json_add_string mild_delay "$mild_delay"
    json_add_string mild_jitter "$mild_jitter"
    json_add_string mild_loss "$mild_loss"
    json_add_string medium_delay "$medium_delay"
    json_add_string medium_jitter "$medium_jitter"
    json_add_string medium_loss "$medium_loss"
    json_add_string severe_delay "$severe_delay"
    json_add_string severe_jitter "$severe_jitter"
    json_add_string severe_loss "$severe_loss"
    json_add_string trigger_gap_min "$trigger_gap_min"
    json_add_string trigger_gap_max "$trigger_gap_max"
    json_add_string trigger_hold_min "$trigger_hold_min"
    json_add_string trigger_hold_max "$trigger_hold_max"
}
ns_validate_trigger() {
    burst_level=${burst_level-mild}
    case "$burst_level" in mild|medium|severe) ;; *) ns_error '间歇测试强度无效。'; return 1;; esac
    trigger_gap_min=${trigger_gap_min-30}; trigger_gap_max=${trigger_gap_max-120}
    trigger_hold_min=${trigger_hold_min-10}; trigger_hold_max=${trigger_hold_max-30}
    if [ "${mode:-}" != burst ] && [ "${plan_type:-daily}" != weekly ]; then
        ns_uint "$trigger_gap_min" 5 3600 || trigger_gap_min=30
        ns_uint "$trigger_gap_max" 5 3600 || trigger_gap_max=120
        [ "$trigger_gap_min" -le "$trigger_gap_max" ] || { trigger_gap_min=30; trigger_gap_max=120; }
    fi
    case "${plan_type:-daily}:${mode:-}" in weekly:*|*:burst) ;; *)
        ns_uint "$trigger_hold_min" 5 600 || trigger_hold_min=10
        ns_uint "$trigger_hold_max" 5 600 || trigger_hold_max=30
        [ "$trigger_hold_min" -le "$trigger_hold_max" ] || { trigger_hold_min=10; trigger_hold_max=30; };;
    esac
    ns_uint "$trigger_gap_min" 5 3600 && ns_uint "$trigger_gap_max" 5 3600 &&
        [ "$trigger_gap_min" -le "$trigger_gap_max" ] || { ns_error '正常间隔应为 5～3600 秒，最小值不能大于最大值。'; return 1; }
    ns_uint "$trigger_hold_min" 5 600 && ns_uint "$trigger_hold_max" 5 600 &&
        [ "$trigger_hold_min" -le "$trigger_hold_max" ] || { ns_error '每次触发持续时间应为 5～600 秒，最小值不能大于最大值。'; return 1; }
}
ns_validate_presets() {
    mild_delay=${mild_delay-30}; mild_jitter=${mild_jitter-15}; mild_loss=${mild_loss-1}
    medium_delay=${medium_delay-90}; medium_jitter=${medium_jitter-45}; medium_loss=${medium_loss-3}
    severe_delay=${severe_delay-150}; severe_jitter=${severe_jitter-60}; severe_loss=${severe_loss-9}
    local value
    for value in "$mild_delay" "$medium_delay" "$severe_delay"; do ns_uint "$value" 0 2000 || { ns_error '强度模板延迟应为 0～2000 毫秒。'; return 1; }; done
    for value in "$mild_jitter" "$medium_jitter" "$severe_jitter"; do ns_uint "$value" 0 1000 || { ns_error '强度模板抖动应为 0～1000 毫秒。'; return 1; }; done
    for value in "$mild_loss" "$medium_loss" "$severe_loss"; do ns_uint "$value" 0 30 || { ns_error '强度模板丢包率应为 0～30%。'; return 1; }; done
}
ns_validate_log_settings() {
    log_interval=${log_interval:-5}; log_auto_clear=${log_auto_clear:-0}; log_clear_time=${log_clear_time:-04:00}
    ns_uint "$log_interval" 1 60 || { ns_error '日志摘要间隔应为 1～60 分钟。'; return 1; }
    case "$log_auto_clear" in 0|1) ;; *) ns_error '日志自动清理开关无效。'; return 1;; esac
    ns_time "$log_clear_time" || { ns_error '日志清理时间无效，请使用 HH:MM。'; return 1; }
}
ns_normalize_inactive() {
    # Repair only invalid parameters which the selected mode does not use.
    # Active custom/random values are still validated and never silently replaced.
    if [ "$mode" != custom ]; then
        ns_uint "$delay" 0 2000 || delay=80
        ns_uint "$jitter" 0 1000 || jitter=20
        ns_uint "$loss" 0 30 || loss=1
    fi
    if [ "$mode" != random ]; then
        ns_uint "$delay_min" 0 2000 || delay_min=30
        ns_uint "$delay_max" 0 2000 || delay_max=100
        ns_uint "$jitter_min" 0 1000 || jitter_min=5
        ns_uint "$jitter_max" 0 1000 || jitter_max=25
        ns_uint "$loss_min" 0 30 || loss_min=0
        ns_uint "$loss_max" 0 30 || loss_max=2
        ns_uint "$period_min" 5 600 || period_min=20
        ns_uint "$period_max" 5 600 || period_max=60
        ns_uint "$normal_percent" 0 100 || normal_percent=45
        [ "$delay_min" -le "$delay_max" ] || { delay_min=30; delay_max=100; }
        [ "$jitter_min" -le "$jitter_max" ] || { jitter_min=5; jitter_max=25; }
        [ "$loss_min" -le "$loss_max" ] || { loss_min=0; loss_max=2; }
        [ "$period_min" -le "$period_max" ] || { period_min=20; period_max=60; }
    fi
    if [ "$schedule" = 0 ] || [ "${plan_type:-daily}" = weekly ]; then
        ns_time "$start_time" || start_time=20:30
        ns_time "$end_time" || end_time=22:00
        [ "$start_time" != "$end_time" ] || { start_time=20:30; end_time=22:00; }
    fi
}
ns_validate() {
    ns_validate_weekly || return 1
    ns_validate_log_settings || return 1
    ns_validate_presets || return 1
    ns_validate_trigger || return 1
    printf '%s\n' "$interface" | grep -Eq '^[a-zA-Z0-9_.:-]{1,15}$' || { ns_error '接口名称无效。'; return 1; }
    case "$mode" in random|mild|medium|severe|custom|burst) ;; *) ns_error '测试模式无效。'; return 1;; esac
    ns_normalize_inactive
    local flag value count=0 target port seen=' '
    for flag in "$upload" "$autostart" "$schedule"; do case "$flag" in 0|1) ;; *) ns_error '开关参数无效。'; return 1;; esac; done
    ns_uint "$duration" 0 1440 || { ns_error '限时应为 0～1440 分钟。'; return 1; }
    ns_time "$start_time" && ns_time "$end_time" && [ "$start_time" != "$end_time" ] || { ns_error '每日时段无效，起止时间不能相同。'; return 1; }
    for value in "$delay" "$delay_min" "$delay_max"; do ns_uint "$value" 0 2000 || { ns_error '延迟应为 0～2000 毫秒。'; return 1; }; done
    for value in "$jitter" "$jitter_min" "$jitter_max"; do ns_uint "$value" 0 1000 || { ns_error '抖动应为 0～1000 毫秒。'; return 1; }; done
    for value in "$loss" "$loss_min" "$loss_max"; do ns_uint "$value" 0 30 || { ns_error '丢包率应为 0～30%。'; return 1; }; done
    ns_uint "$period_min" 5 600 && ns_uint "$period_max" 5 600 && ns_uint "$normal_percent" 0 100 || { ns_error '随机周期应为 5～600 秒，正常时段概率为 0～100%。'; return 1; }
    [ "$delay_min" -le "$delay_max" ] && [ "$jitter_min" -le "$jitter_max" ] && [ "$loss_min" -le "$loss_max" ] && [ "$period_min" -le "$period_max" ] || { ns_error '随机范围的最小值不能大于最大值。'; return 1; }
    for target in $targets; do
        ns_ipv4 "$target" || ns_mac "$target" || { ns_error "设备地址无效：$target"; return 1; }
        case "$seen" in *" $target "*) ns_error "设备重复：$target"; return 1;; esac
        seen="$seen$target "; count=$((count + 1))
    done
    [ "$count" -le 32 ] || { ns_error '最多填写 32 个 MAC 或 IPv4 地址。'; return 1; }
    count=0; seen=' '
    for port in $pass_ports; do
        ns_uint "$port" 1 65535 || { ns_error "放行端口无效：$port"; return 1; }
        case "$seen" in *" $port "*) ns_error "放行端口重复：$port"; return 1;; esac
        seen="$seen$port "; count=$((count + 1))
    done
    [ "$count" -le 16 ] || { ns_error '最多填写 16 个放行端口。'; return 1; }
    case " $pass_ports " in *' 53 '*) ;; *) ns_error '必须保留 DNS 放行端口 53。'; return 1;; esac
    case " $pass_ports " in *' 443 '*) ;; *) ns_error '必须保留 QUIC 放行端口 443。'; return 1;; esac
}
ns_validate_weekly() {
    plan_type=${plan_type-daily}; weekly_slots=${weekly_slots-}
    case "$plan_type" in daily|weekly) ;; *) ns_error '计划方式无效。'; return 1;; esac
    [ "$plan_type" != weekly ] || [ -n "$weekly_slots" ] || { ns_error '请至少添加一个每周时间段。'; return 1; }
    local slot count=0 message
    for slot in $weekly_slots; do
        count=$((count + 1))
        [ "$count" -le 32 ] || { ns_error '最多设置 32 个每周时间段。'; return 1; }
        printf '%s\n' "$slot" | grep -Eq '^[1-7]{1,7}\|([01][0-9]|2[0-3]):[0-5][0-9]\|([01][0-9]|2[0-3]):[0-5][0-9]\|(mild|medium|severe)\|(continuous|intermittent)$' || { ns_error "第 $count 个每周时间段格式无效。"; return 1; }
    done
    [ -n "$weekly_slots" ] || return 0
    message=$(printf '%s\n' $weekly_slots | awk -F '|' '
        function minutes(t, p) {split(t,p,":"); return p[1]*60+p[2]}
        function add(a,b,row, i) {
            for(i=1;i<=n;i++) if(a<ends[i] && b>starts[i]) {
                printf "第 %d 与第 %d 个时间段重叠（含跨午夜和跨星期），请调整。\n", owners[i],row; exit 1
            }
            starts[++n]=a; ends[n]=b; owners[n]=row
        }
        { start=minutes($2); end=minutes($3); days=" "
          if(start==end) {printf "第 %d 个时间段的起止时间不能相同。\n",NR; exit 1}
          for(k=1;k<=length($1);k++) {
            day=substr($1,k,1)
            if(index(days," " day " ")) {printf "第 %d 个时间段的星期重复。\n",NR;exit 1}
            days=days day " "; a=(day-1)*1440+start; b=(day-1)*1440+end
            if(end<start) b+=1440
            if(b>10080) {add(a,10080,NR);add(0,b-10080,NR)} else add(a,b,NR)
          }
        }') || { ns_error "$message"; return 1; }
}
# Select one immutable worker snapshot row. A cross-midnight row belongs to
# its starting weekday; wrap Sunday into Monday without changing that rule.
ns_select_window() {
    selected_slot_id=daily; selected_days=''; segment_remaining=0
    [ "${plan_type:-daily}" = weekly ] || { ns_in_window; return $?; }
    local stamp="${1:-$(date '+%u %H:%M:%S')}" selected
    selected=$(printf '%s\n' $weekly_slots | awk -F '|' -v stamp="$stamp" '
        function seconds(t,p) {split(t,p,":");return p[1]*3600+p[2]*60}
        BEGIN {split(stamp,p,"[ :]");now=(p[1]-1)*86400+p[2]*3600+p[3]*60+p[4]}
        { s=seconds($2);e=seconds($3);span=e-s;if(span<0)span+=86400
          for(k=1;k<=length($1);k++) {
            d=substr($1,k,1);a=(d-1)*86400+s;elapsed=now-a;if(elapsed<0)elapsed+=604800
            if(elapsed>=0 && elapsed<span) {print NR ":" d,$1,$2,$3,$4,$5,span-elapsed;exit}
          }
        }') || return 1
    selected_slot_id=''; selected_days=''
    [ -n "$selected" ] || return 1
    set -- $selected
    selected_slot_id=$1; selected_days=$2; start_time=$3; end_time=$4; burst_level=$5; mode=$5
    [ "$6" != intermittent ] || mode=burst
    segment_remaining=$7
}
ns_next_slot() {
    # Immutable worker rows, not possibly edited UCI settings.
    local rows="$1" stamp="${2:-$(date '+%u %H:%M:%S')}"
    [ -n "$rows" ] || return 0
    printf '%s\n' $rows | awk -F '|' -v stamp="$stamp" '
        BEGIN {split(stamp,p,"[ :]");now=(p[1]-1)*86400+p[2]*3600+p[3]*60+p[4];best=604801}
        {split($2,t,":");for(k=1;k<=length($1);k++) {
            d=substr($1,k,1);delta=(d-1)*86400+t[1]*3600+t[2]*60-now
            if(delta<0)delta+=604800
            if(delta<best) {best=delta;day=d;clock=$2;level=$4;style=$5}
        }}
        END {if(best<604801)print day,clock,level,style,best}'
}
ns_config_fingerprint() (
    . /usr/share/libubox/jshn.sh
    # Log preferences never require rebuilding the traffic queues.
    autostart=0; log_interval=0; log_auto_clear=0; log_clear_time=''
    json_init; ns_add_settings_json
    json_dump | sha256sum | awk '{print $1}'
)
ns_random() {
    local minimum="${1:-}" maximum="${2:-}" number range limit attempts=0
    ns_uint "$minimum" 0 65535 && ns_uint "$maximum" 0 65535 && [ "$minimum" -le "$maximum" ] || { ns_error '随机数范围无效。'; return 1; }
    range=$((maximum - minimum + 1))
    limit=$((65536 - 65536 % range))
    while :; do
        # OpenWrt BusyBox includes hexdump but often omits od. Capture its status
        # directly: a pipeline used to hide the missing command and turn '' into 0.
        # Sixteen-bit values also avoid signed overflow on 32-bit shells.
        number=$(hexdump -n 2 -e '1/2 "%u"' /dev/urandom 2>&1) || { ns_error "读取随机数失败：$number"; return 1; }
        ns_uint "$number" 0 65535 || { ns_error "随机数输出无效：$number"; return 1; }
        if [ "$number" -lt "$limit" ]; then
            printf '%s\n' "$((minimum + number % range))"
            return 0
        fi
        # Rejection sampling avoids favouring the lower part of the range.
        attempts=$((attempts + 1))
        [ "$attempts" -lt 16 ] || { ns_error '随机数连续超出取样范围，已取消本次测试。'; return 1; }
    done
}
ns_preset_values() {
    current_level="$1"
    case "$1" in
        mild) current_delay=${mild_delay:-30}; current_jitter=${mild_jitter:-15}; current_loss=${mild_loss:-1};;
        medium) current_delay=${medium_delay:-90}; current_jitter=${medium_jitter:-45}; current_loss=${medium_loss:-3};;
        severe) current_delay=${severe_delay:-150}; current_jitter=${severe_jitter:-60}; current_loss=${severe_loss:-9};;
        *) ns_error '强度模板无效。'; return 1;;
    esac
}
ns_dynamic() { case "$mode" in random|burst) return 0;; *) return 1;; esac; }
ns_period() {
    case "$mode" in
        random) ns_random "$period_min" "$period_max";;
        burst)
            if [ "$current_phase" = normal ]; then ns_random "$trigger_gap_min" "$trigger_gap_max"
            else ns_random "$trigger_hold_min" "$trigger_hold_max"; fi;;
        *) ns_error '当前模式没有随机周期。'; return 1;;
    esac
}
ns_choose() {
    local roll previous_phase="${current_phase:-waiting}"
    current_phase=active
    current_level=''
    case "$mode" in
        mild|medium|severe) ns_preset_values "$mode";;
        burst)
            if [ "$previous_phase" != normal ]; then
                current_delay=0; current_jitter=0; current_loss=0; current_phase=normal
            else
                ns_preset_values "${burst_level:-mild}" || return 1
            fi;;
        custom) current_delay=$delay; current_jitter=$jitter; current_loss=$loss;;
        random)
            roll=$(ns_random 0 99) || return 1
            if [ "$roll" -lt "$normal_percent" ]; then
                current_delay=0; current_jitter=0; current_loss=0; current_phase=normal
            else
                current_delay=$(ns_random "$delay_min" "$delay_max") || return 1
                current_jitter=$(ns_random "$jitter_min" "$jitter_max") || return 1
                current_loss=$(ns_random "$loss_min" "$loss_max") || return 1
            fi;;
    esac
}
ns_in_window() {
    [ "$schedule" = 1 ] || return 0
    # HH:MM strings have a fixed width, so lexical comparison is safe.
    local now="${1:-$(date +%H:%M)}"
    if [ "$start_time" \< "$end_time" ]; then
        [ "$now" = "$start_time" ] || { [ "$now" \> "$start_time" ] && [ "$now" \< "$end_time" ]; }
    else
        [ "$now" = "$start_time" ] || [ "$now" \> "$start_time" ] || [ "$now" \< "$end_time" ]
    fi
}
ns_uptime() { local n; read -r n rest < /proc/uptime; printf '%s\n' "${n%%.*}"; }
ns_alive() {
    ns_uint "$1" 1 4194304 && kill -0 "$1" 2>/dev/null &&
        tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | awk '
            NR==1 && $0!~/\/(sh|ash|bash|dash|ksh|busybox)$/ && $0!="/usr/share/network-stability/engine.sh" {bad=1}
            $0=="/usr/share/network-stability/engine.sh" && NR<=3 {script=NR}
            script && NR==script+1 && $0=="worker" {found=1}
            END {if(bad || !found || NR!=script+1)exit 1}
        '
}
# Recover a lost pid file without starting a second copy of our worker.
ns_worker_pids() {
    local path pid scan_pid rest
    # $$ stays the parent shell PID in command substitutions. /proc/self is the
    # actual scanning shell, which must not mistake itself for a second worker.
    read -r scan_pid rest < /proc/self/stat
    for path in /proc/[0-9]*/cmdline; do
        pid=${path%/cmdline}; pid=${pid##*/}
        [ "$pid" = "$$" ] || [ "$pid" = "$scan_pid" ] || ! ns_alive "$pid" || printf '%s\n' "$pid"
    done
}
