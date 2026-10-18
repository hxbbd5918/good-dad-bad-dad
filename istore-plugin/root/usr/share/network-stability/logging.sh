#!/bin/sh
# Short-lived cron maintenance; runs independently of the worker/browser.
ns_log_cron_sync() (
    umask 077
    command -v crontab >/dev/null && [ -x /etc/init.d/cron ] || { ns_error '系统缺少 cron，不能启用日志定时维护。'; exit 1; }
    local work
    work=$(mktemp -d /tmp/nst-cron.XXXXXX) || exit 1
    trap 'rm -rf "$work"' EXIT
    crontab -u root -l > "$work/before" 2>/dev/null || :
    sed '/# network-stability-log$/d' "$work/before" > "$work/after" || exit 1
    if [ "${1:-add}" = add ]; then
        printf '%s\n' '* * * * * /usr/libexec/network-stability-log-maintenance # network-stability-log' >> "$work/after"
    fi
    if ! cmp -s "$work/before" "$work/after"; then crontab -u root "$work/after" || exit 1; fi
    if [ "${1:-add}" = add ]; then
        if ! /etc/init.d/cron enable || ! /etc/init.d/cron start; then
            crontab -u root "$work/before" || :
            ns_error '日志定时服务启动失败，已恢复原定时任务。'; exit 1
        fi
    fi
)
ns_log_maintenance() (
    umask 077
    mkdir -p "$NS_STATE"
    chmod 700 "$NS_STATE"
    if ! mkdir "$NS_STATE/maintenance.lock" 2>/dev/null; then
        local old_pid
        old_pid=$(cat "$NS_STATE/maintenance.lock/pid" 2>/dev/null)
        if ns_uint "$old_pid" 1 4194304 && ! kill -0 "$old_pid" 2>/dev/null; then
            rm -f "$NS_STATE/maintenance.lock/pid"
            rmdir "$NS_STATE/maintenance.lock" 2>/dev/null || exit 0
            mkdir "$NS_STATE/maintenance.lock" 2>/dev/null || exit 0
        else exit 0; fi
    fi
    printf '%s\n' "$$" > "$NS_STATE/maintenance.lock/pid"
    trap 'rm -f "$NS_STATE/maintenance.lock/pid"; rmdir "$NS_STATE/maintenance.lock" 2>/dev/null' EXIT
    ns_load
    ns_validate_log_settings || exit 1
    local stamp today clock cleared=0 last_clear=''
    stamp=$(date '+%Y-%m-%d %H:%M'); today=${stamp% *}; clock=${stamp#* }
    [ ! -f "$NS_STATE/last-auto-clear" ] || read -r last_clear < "$NS_STATE/last-auto-clear"
    if [ "$log_auto_clear" = 1 ] && [ "$clock" = "$log_clear_time" ] && [ "$last_clear" != "$today" ]; then
        ns_clear_logs scheduled || exit 1
        printf '%s\n' "$today" > "$NS_STATE/last-auto-clear"
        cleared=1
    fi
    [ -s "$NS_STATE/status.json" ] || exit 0
    . /usr/share/libubox/jshn.sh
    json_load "$(cat "$NS_STATE/status.json")" || exit 0
    local pid runtime_targets runtime_interface runtime_upload runtime_applied phase delay jitter loss begin end level runtime_plan_type
    json_get_var pid pid
    ns_alive "$pid" && [ "$(cat "$NS_STATE/worker.pid" 2>/dev/null)" = "$pid" ] || exit 0
    json_get_values runtime_targets targets
    json_get_var runtime_interface interface
    json_get_var runtime_upload upload 0
    json_get_var runtime_applied applied 0
    json_get_var phase phase
    json_get_var runtime_plan_type plan_type daily
    json_get_var level level ''
    json_get_var delay delay 0; json_get_var jitter jitter 0; json_get_var loss loss 0
    json_get_var begin start_time; json_get_var end end_time
    local now previous_pid=0 previous_time=0 previous_phase='' count=0 target rows counts down up old_down old_up delta_down delta_up label phase_label upload_note down_note
    now=$(ns_uptime)
    [ ! -f "$NS_STATE/summary-time" ] || read -r previous_pid previous_time previous_phase < "$NS_STATE/summary-time"
    ns_uint "$previous_time" 0 2147483647 || previous_time=0
    if [ "$cleared" = 0 ] && [ "$previous_pid" = "$pid" ] && [ "$previous_phase" = "$phase" ] &&
        [ "$now" -ge "$previous_time" ] && [ $((now - previous_time)) -lt $((log_interval * 60)) ]; then exit 0; fi
    for target in $runtime_targets; do count=$((count + 1)); done
    if [ "$runtime_applied" != 1 ]; then
        if [ "$runtime_plan_type" = weekly ]; then ns_log 信息 "运行摘要：每周计划等待中，$count 台设备，当前无匹配时段，路由器时间 $clock。"
        else ns_log 信息 "运行摘要：计划等待中，$count 台设备，每日 $begin—$end，路由器时间 $clock。"; fi
        : > "$NS_STATE/summary-counts"
    else
        if ! rows=$(ns_target_counters "$runtime_interface" "$runtime_upload") || ! counts=$(ns_counters "$runtime_interface"); then
            ns_log 警告 '运行摘要：进程仍在，但无法读取测试队列；请检查是否有其他服务改动规则。'
        else
            set -- $counts
            down_note="下载累计通过 ${2:-0} 包、丢弃 ${3:-0} 包"
            case "$phase" in normal) phase_label=正常间歇;; *) phase_label=波动;; esac
            if [ "$phase" = active ]; then
                case "$level" in mild) phase_label='波动（轻微模板）';; medium) phase_label='波动（明显模板）';; severe) phase_label='波动（较强模板）';; esac
            fi
            upload_note='上传测试关闭'
            if [ "$runtime_upload" = 1 ]; then
                if counts=$(ns_counters "$NS_IFB"); then
                    set -- $counts; upload_note="上传累计通过 ${2:-0} 包、丢弃 ${3:-0} 包"
                else upload_note='上传测试队列暂不可读'; fi
            fi
            ns_log 信息 "运行摘要：$count 台设备，阶段 $phase_label，附加延迟 $delay 毫秒、抖动 $jitter 毫秒、设定丢包 $loss%；$down_note；$upload_note。"
            : > "$NS_STATE/summary-counts.tmp"
            for target in $runtime_targets; do
                counts=$(printf '%s\n' "$rows" | awk -v target="$target" '$2==target {if($1=="down") down=$3;if($1=="up") up=$3} END{printf "%.0f %.0f\n",down,up}')
                set -- $counts; down=${1:-0}; up=${2:-0}; old_down=0; old_up=0
                if [ "$previous_pid" = "$pid" ] && [ "$previous_phase" != waiting ] && [ -f "$NS_STATE/summary-counts" ]; then
                    counts=$(awk -v target="$target" '$1==target {print $2,$3;exit}' "$NS_STATE/summary-counts")
                    set -- $counts; old_down=${1:-0}; old_up=${2:-0}
                fi
                [ "$down" -ge "$old_down" ] || old_down=0
                [ "$up" -ge "$old_up" ] || old_up=0
                delta_down=$((down - old_down)); delta_up=$((up - old_up))
                label="$target"
                if [ -r /tmp/dhcp.leases ]; then
                    counts=$(awk -v target="$target" '(tolower($2)==target || $3==target) && $4!="*" {print $4;exit}' /tmp/dhcp.leases)
                    [ -z "$counts" ] || label="$counts ($target)"
                fi
                ns_log 信息 "设备摘要：$label，接收新增 $delta_down 包、发送新增 $delta_up 包（匹配的 UDP，进入队列前计数）。"
                printf '%s %s %s\n' "$target" "$down" "$up" >> "$NS_STATE/summary-counts.tmp"
            done
            mv "$NS_STATE/summary-counts.tmp" "$NS_STATE/summary-counts"
        fi
    fi
    printf '%s %s %s\n' "$pid" "$now" "$phase" > "$NS_STATE/summary-time"
)
