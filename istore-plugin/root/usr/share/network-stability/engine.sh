#!/bin/sh
# SPDX-License-Identifier: MIT
. /usr/share/network-stability/common.sh

ns_preflight() {
    ns_validate || return 1
    { [ "${plan_type:-daily}" != weekly ] && ! ns_dynamic; } || ns_random 0 99 >/dev/null || return 1
    [ -n "$targets" ] || { ns_error '请先勾选设备并保存设置，再启用计划。'; return 1; }
    command -v tc >/dev/null && command -v ip >/dev/null || { ns_error '缺少 tc-full 或 ip-full。请重新安装插件依赖。'; return 1; }
    ip link show dev "$interface" >/dev/null 2>&1 || { ns_error "接口不存在：$interface"; return 1; }
    [ -d "/sys/class/net/$interface/bridge" ] || { ns_error '请选择实际承载目标设备的 LAN 网桥接口。'; return 1; }
    local target own route defaults offload root
    for target in $targets; do
        case "$target" in
            *:*)
                own=$(cat "/sys/class/net/$interface/address")
                [ "$target" != "$own" ] || { ns_error '不能把路由器本身作为目标。'; return 1; };;
            *)
                route=$(ip -4 route get "$target" 2>/dev/null) || { ns_error "无法路由到 $target"; return 1; }
                case "$route" in local\ *|broadcast\ *|*' via '*) ns_error "目标 $target 不是该 LAN 上的终端地址。"; return 1;; esac
                case " $route " in *" dev $interface "*) ;; *) ns_error "目标 $target 不在接口 $interface 上。"; return 1;; esac;;
        esac
    done
    defaults=$(uci -q show firewall | sed -n 's/^firewall\.\([^=]*\)=defaults$/\1/p')
    for offload in $defaults; do
        [ "$(uci -q get "firewall.$offload.flow_offloading")" != 1 ] && [ "$(uci -q get "firewall.$offload.flow_offloading_hw")" != 1 ] || { ns_error '请先在防火墙设置中关闭软件/硬件流量分载，否则流量可能绕过测试。'; return 1; }
    done
    root=$(tc qdisc show dev "$interface") || return 1
    # Never delete an existing SQM/QoS/ingress/clsact configuration.
    if [ "$1" != allow_owned ] || ! [ -f "$NS_STATE/owner" ] || [ "$(cat "$NS_STATE/owner")" != "$interface" ]; then
        printf '%s\n' "$root" | grep -Eq ' (ingress|clsact) ' && { ns_error "接口 $interface 存在无法确认归属的入站规则，已保留。请查看日志，勿直接删除其他服务的队列。"; return 1; }
        printf '%s\n' "$root" | grep ' root ' | grep -v '^qdisc noqueue 0:' | grep -q . && { ns_error '该接口已有 SQM/QoS 根队列，请选择空闲网桥或先停用对应功能。'; return 1; }
        ip link show dev "$NS_IFB" >/dev/null 2>&1 && { ns_error "保留接口 $NS_IFB 已存在，请先排查旧实例。"; return 1; }
    fi
    return 0
}
ns_tc() {
    local result message
    tc "$@" 2> "$NS_STATE/tc-error.$$"; result=$?
    if [ "$result" != 0 ]; then
        message=$(cat "$NS_STATE/tc-error.$$")
        ns_error "流量规则设置失败（tc $*）：$message"
    fi
    rm -f "$NS_STATE/tc-error.$$"
    return "$result"
}
ns_netem() {
    # Queue cap bounds kernel memory. No bandwidth cap and no user-space relay.
    local dev="$1" operation="$2" parent="$3" handle="$4"
    ns_tc qdisc "$operation" dev "$dev" $parent handle "$handle" netem limit 1024 delay "${current_delay}ms" "${current_jitter}ms" loss "${current_loss}%"
}
ns_filter() {
    local direction="$1" protocol="$2" key="$3" target="$4" type="$5" portkey="$6" port="$7" preference="$8"
    if [ "$direction" = down ]; then
        if [ "$type" = pass ]; then
            ns_tc filter add dev "$interface" parent "$NS_ROOT" protocol "$protocol" pref "$preference" flower skip_hw "$key" "$target" ip_proto udp "$portkey" "$port" classid "${NS_ROOT}1"
        else
            ns_tc filter add dev "$interface" parent "$NS_ROOT" protocol "$protocol" pref "$preference" flower skip_hw "$key" "$target" ip_proto udp ip_flags nofrag classid "${NS_ROOT}3" action pass
        fi
    elif [ "$type" = pass ]; then
        ns_tc filter add dev "$interface" parent ffff: protocol "$protocol" pref "$preference" flower skip_hw "$key" "$target" ip_proto udp "$portkey" "$port" action pass
    else
        ns_tc filter add dev "$interface" parent ffff: protocol "$protocol" pref "$preference" flower skip_hw "$key" "$target" ip_proto udp ip_flags nofrag action mirred egress redirect dev "$NS_IFB"
    fi
}
ns_rules() {
    local direction="$1" target protocol protocols key port portkey exemption=100 impairment=10000
    for target in $targets; do
        case "$target" in *:*) protocols='ip ipv6'; key=mac;; *) protocols=ip; key=ip;; esac
        if [ "$direction" = down ]; then key="dst_$key"; else key="src_$key"; fi
        for protocol in $protocols; do
            for port in $pass_ports; do
                for portkey in src_port dst_port; do
                    # A distinct preference for every mask avoids flower mask conflicts.
                    ns_filter "$direction" "$protocol" "$key" "$target" pass "$portkey" "$port" "$exemption" || return 1
                    exemption=$((exemption + 1))
                done
            done
            ns_filter "$direction" "$protocol" "$key" "$target" impair '' '' "$impairment" || return 1
            impairment=$((impairment + 1))
        done
    done
}
ns_legacy_filters() {
    # Accept only the exact flower/pass/redirect schema emitted by this plugin.
    # Unknown keys, classifiers, chains or actions make recovery fail closed.
    # '*' is tc's rendering of a redirect whose old IFB has already disappeared.
    awk -v direction="$1" -v minimum="${2:-1}" -v ifb="$NS_IFB" -v root="$NS_ROOT" '
        function finish() {
            if (!record) return;
            if (!target || !udp || !skip || !ether) bad=1;
            if (pref<10000) {
                if (!port || nofrag) bad=1;
                if (direction=="up" ? action!="pass" : action!="" || classid!=root "1") bad=1;
            } else {
                impaired++;
                if (port || !nofrag) bad=1;
                if (direction=="up" ? action!="redirect" : action!="pass" || classid!=root "3") bad=1;
            }
            records++; record=0;
        }
        $1=="filter" {
            finish(); pref=0; protocol=""; handle=""; classid="";
            for(i=2;i<=NF;i++) {
                if ($i=="protocol") {protocol=$(++i); continue}
                if ($i=="pref") {pref=$(++i)+0; continue}
                if ($i=="chain") {if($(++i)!="0")bad=1; continue}
                if ($i=="parent") {i++; continue}
                if ($i=="handle") {handle=$(++i); continue}
                if ($i=="classid" || $i=="flowid") {classid=$(++i); continue}
                if ($i!="flower") bad=1;
            }
            if ((protocol!="ip" && protocol!="ipv6") || pref<100 || (pref>2147 && pref<10000) || pref>10063) bad=1;
            if (!handle) next;
            if (handle!="0x1") bad=1;
            record=1; target=udp=skip=ether=port=nofrag=0; action=""; next;
        }
        NF==0 {next}
        !record {bad=1; next}
        $1==(direction=="up"?"src_mac":"dst_mac") || $1==(direction=="up"?"src_ip":"dst_ip") {if(target++)bad=1; next}
        $1=="eth_type" {if($2!="ipv4" && $2!="ipv6")bad=1; ether=1; next}
        $1=="ip_proto" {if($2!="udp")bad=1; udp=1; next}
        $1=="src_port" || $1=="dst_port" {if(port++ || $2!~/^[0-9]+$/ || $2<1 || $2>65535)bad=1; next}
        $1=="ip_flags" {if($2!="nofrag")bad=1; nofrag=1; next}
        $1=="skip_hw" {skip=1; next}
        $1=="not_in_hw" {next}
        $1=="classid" || $1=="flowid" {classid=$2; next}
        $1=="action" {
            if(action!="")bad=1;
            if($0~/action order 1: gact action pass[[:space:]]*$/)action="pass";
            else if(direction=="up" && $0~/action order 1: mirred \(Egress Redirect to device / && $NF=="stolen") {
                value=$0; sub(/^.*to device /,"",value); sub(/\).*$/,"",value);
                if(value!=ifb && value!="*")bad=1; action="redirect";
            } else bad=1;
            next;
        }
        $1=="random" {if($0!~/random type none pass val 0[[:space:]]*$/)bad=1; next}
        $1=="index" {next}
        {bad=1}
        END {finish(); if(bad || (minimum && (!records || !impaired)))exit 1}
    '
}
ns_recovery_interfaces() {
    local path
    [ -z "${interface:-}" ] || printf '%s\n' "$interface"
    for path in /sys/class/net/*/bridge; do
        [ ! -d "$path" ] || { path=${path%/bridge}; printf '%s\n' "${path##*/}"; }
    done
}
ns_reclaim_legacy() {
    local dev="$1" queues down up ifb_queue has_ingress=0 has_ifb=0
    queues=$(tc qdisc show dev "$dev" 2>/dev/null) || return 1
    printf '%s\n' "$queues" | awk -v root="$NS_ROOT" -v netem="$NS_NETEM" '
        $1=="qdisc" && $2=="prio" && $3==root && $4=="root" {r++;next}
        $1=="qdisc" && $2=="netem" && $3==netem && $4=="parent" && $5==root "3" {n++;next}
        $1=="qdisc" && $2=="ingress" && $3=="ffff:" {next}
        NF {bad=1}
        END {if(bad || r!=1 || n!=1)exit 1}
    ' || return 1
    down=$(tc filter show dev "$dev" parent "$NS_ROOT" 2>/dev/null) || return 1
    printf '%s\n' "$down" | ns_legacy_filters down || return 1
    if printf '%s\n' "$queues" | grep -q '^qdisc ingress ffff:'; then
        up=$(tc filter show dev "$dev" parent ffff: 2>/dev/null) || return 1
        printf '%s\n' "$up" | ns_legacy_filters up || return 1
        has_ingress=1
    fi
    if ip link show dev "$NS_IFB" >/dev/null 2>&1; then
        ifb_queue=$(tc qdisc show dev "$NS_IFB" 2>/dev/null) || return 1
        printf '%s\n' "$ifb_queue" | grep -q "^qdisc netem $NS_NETEM root" || return 1
        has_ifb=1
    fi
    printf '%s\n' "$dev" > "$NS_STATE/owner" || return 1
    [ "$has_ingress" = 0 ] || touch "$NS_STATE/ingress" || return 1
    [ "$has_ifb" = 0 ] || touch "$NS_STATE/ifb" || return 1
    ns_log 信息 "已从实际队列和完整过滤规则找回插件归属：接口 $dev，入站 $has_ingress，IFB $has_ifb。"
}
ns_read_queues() {
    local value
    if value=$(tc qdisc show dev "$1" 2>/dev/null); then printf '%s\n' "$value"
    elif ip link show dev "$1" >/dev/null 2>&1; then ns_error "无法读取接口 $1 的队列，未把读取失败当成清理成功。"; return 1
    fi
}
ns_cleanup_recorded() {
    local owned='' result=0 queues
    [ -f "$NS_STATE/owner" ] && owned=$(cat "$NS_STATE/owner")
    if [ -n "$owned" ]; then
        queues=$(ns_read_queues "$owned") || return 1
        # Remove redirects before their destination; never leave redirects to '*'.
        if [ -f "$NS_STATE/ingress" ] && printf '%s\n' "$queues" | grep -q '^qdisc ingress ffff:'; then
            local filters
            filters=$(tc filter show dev "$owned" parent ffff: 2>/dev/null) || return 1
            printf '%s\n' "$filters" | ns_legacy_filters up 0 || { ns_error "接口 $owned 入站队列混有其他规则，已保留现场，恢复未完成。"; return 1; }
            tc qdisc del dev "$owned" ingress || return 1
            queues=$(ns_read_queues "$owned") || return 1
            if printf '%s\n' "$queues" | grep -q '^qdisc ingress ffff:'; then ns_error '入站队列删除后仍存在，恢复未完成。'; return 1; fi
        fi
        if printf '%s\n' "$queues" | grep -q "^qdisc prio $NS_ROOT "; then
            tc qdisc del dev "$owned" root handle "$NS_ROOT" || result=1
            queues=$(ns_read_queues "$owned") || return 1
            if printf '%s\n' "$queues" | grep -q "^qdisc prio $NS_ROOT "; then result=1; fi
        fi
        [ "$result" = 0 ] || { ns_error '下载队列恢复未完成，已保留归属信息以便重试。'; return 1; }
        if [ -f "$NS_STATE/ifb" ] && ip link show dev "$NS_IFB" >/dev/null 2>&1; then
            ip link delete dev "$NS_IFB" || result=1
            if ip link show dev "$NS_IFB" >/dev/null 2>&1; then result=1; fi
        fi
    fi
    if [ "$result" = 0 ]; then rm -f "$NS_STATE/owner" "$NS_STATE/ingress" "$NS_STATE/ifb"; fi
    applied=0
    return "$result"
}
ns_cleanup() {
    local dev queues owned=''
    [ ! -f "$NS_STATE/owner" ] || owned=$(cat "$NS_STATE/owner")
    if [ -n "$owned" ]; then
        queues=$(ns_read_queues "$owned") || return 1
        if { [ ! -f "$NS_STATE/ingress" ] && printf '%s\n' "$queues" | grep -q '^qdisc ingress ffff:'; } ||
            { [ ! -f "$NS_STATE/ifb" ] && ip link show dev "$NS_IFB" >/dev/null 2>&1; }; then
            ns_reclaim_legacy "$owned" || { ns_error '归属记录不完整且无法核验全部规则，恢复未完成。'; return 1; }
        fi
    fi
    ns_cleanup_recorded || return 1
    # Temporary bookkeeping may be missing after an interrupted old installation
    # or external /tmp cleanup. Dedicated handles alone are not proof of ownership.
    for dev in $(ns_recovery_interfaces | sort -u); do
        queues=$(ns_read_queues "$dev") || return 1
        if printf '%s\n' "$queues" | grep -q "^qdisc prio $NS_ROOT "; then
            ns_reclaim_legacy "$dev" || { ns_error "接口 $dev 有疑似插件残留，但规则归属不完整或混有其他服务，未自动删除。"; return 1; }
            ns_cleanup_recorded || return 1
            ns_log 信息 "残留测试规则已清理并核验：$dev。"
        fi
    done
    applied=0
}
ns_attach() {
    ns_preflight || return 1
    # All priorities map to the normal band. Only explicit target rules use band 3.
    printf '%s\n' "$interface" > "$NS_STATE/owner" || return 1
    ns_tc qdisc add dev "$interface" root handle "$NS_ROOT" prio bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 || return 1
    ns_netem "$interface" add "parent ${NS_ROOT}3" "$NS_NETEM" || return 1
    ns_rules down || return 1
    if [ "$upload" = 1 ]; then
        touch "$NS_STATE/ifb" || return 1
        ip link add "$NS_IFB" type ifb || return 1
        ip link set dev "$NS_IFB" up || return 1
        ns_netem "$NS_IFB" add root "$NS_NETEM" || return 1
        touch "$NS_STATE/ingress" || return 1
        ns_tc qdisc add dev "$interface" handle ffff: ingress || return 1
        ns_rules up || return 1
    fi
    applied=1
}
ns_change() {
    # 'change' preserves queue statistics; random periods never recreate filters.
    tc qdisc show dev "$interface" | grep -q "^qdisc prio $NS_ROOT " || { ns_error '测试队列已被其他服务替换。'; return 1; }
    ns_netem "$interface" change "parent ${NS_ROOT}3" "$NS_NETEM" || return 1
    [ "$upload" != 1 ] || ns_netem "$NS_IFB" change root "$NS_NETEM"
}
ns_state() {
    . /usr/share/libubox/jshn.sh
    json_init
    json_add_boolean running "$running"
    json_add_boolean applied "$applied"
    json_add_string phase "$current_phase"
    json_add_string interface "$interface"
    json_add_string mode "$mode"
    json_add_string plan_type "${plan_type:-daily}"
    json_add_string slot_id "${selected_slot_id:-}"
    json_add_string slot_days "${selected_days:-}"
    json_add_string config_fingerprint "${config_fingerprint:-}"
    json_add_array weekly_slots
    for target in ${weekly_slots:-}; do json_add_string '' "$target"; done
    json_close_array
    json_add_string burst_level "${burst_level:-mild}"
    json_add_string level "${current_level:-}"
    json_add_int change_remaining "${change_remaining:-0}"
    json_add_string start_time "$start_time"
    json_add_string end_time "$end_time"
    json_add_boolean upload "$upload"
    json_add_array targets
    for target in $targets; do json_add_string '' "$target"; done
    json_close_array
    json_add_int delay "${current_delay:-0}"
    json_add_int jitter "${current_jitter:-0}"
    json_add_int loss "${current_loss:-0}"
    json_add_int remaining "${remaining:-0}"
    json_add_string error "${last_error:-}"
    json_add_int pid "$$"
    json_add_int updated "$(ns_uptime)"
    json_dump > "$NS_STATE/status.tmp"
    mv "$NS_STATE/status.tmp" "$NS_STATE/status.json"
}
ns_log_update() {
    local period="$1" label=''
    case "${current_level:-${burst_level:-mild}}" in mild) label=轻微;; medium) label=明显;; severe) label=较强;; esac
    case "$mode" in
        burst)
            if [ "$current_phase" = normal ]; then
                ns_log 信息 "触发等待：正常连接，不增加波动；约 $period 秒后触发 $label 模板。"
            else
                ns_log 信息 "间歇触发：$label 模板，延迟 $current_delay 毫秒，抖动 $current_jitter 毫秒，丢包 $current_loss%；持续约 $period 秒后恢复正常。"
            fi;;
        random)
            if [ "$current_phase" = normal ]; then label=正常; else label=波动; fi
            ns_log 信息 "随机参数更新：阶段 $label，延迟 $current_delay 毫秒，抖动 $current_jitter 毫秒，丢包 $current_loss%，下次更新约 $period 秒后。";;
    esac
}
ns_finish() {
    [ -z "$sleeper" ] || { kill "$sleeper" 2>/dev/null; wait "$sleeper" 2>/dev/null; }
    if ! ns_cleanup; then last_error='恢复未完全成功，请检查队列和日志。'
    else ns_log 信息 '测试会话结束，测试规则已恢复并核验。'; fi
    if [ -n "$last_error" ]; then ns_log 错误 "$last_error"; fi
    running=0; current_phase=stopped; remaining=0; change_remaining=0
    ns_state
    rm -f "$NS_STATE/worker.pid"
}
ns_worker() {
    umask 077; mkdir -p "$NS_STATE"
    chmod 700 "$NS_STATE"
    if [ -n "$(ns_worker_pids)" ]; then ns_error '已有测试实例运行，未启动重复进程。'; return 1; fi
    ns_load
    config_fingerprint=$(ns_config_fingerprint) || return 1
    if [ "${plan_type:-daily}" = weekly ]; then ns_log 信息 '每周分时段计划开始，按星期与时间自动切换强度及运行方式。'
    else ns_log 信息 "测试计划开始：每日 $start_time—$end_time，模式 $mode。"; fi
    running=1; applied=0; current_phase=waiting; current_level=''; change_remaining=0; last_error=''; sleeper=''
    trap 'exit 0' INT TERM
    trap ns_finish EXIT
    ns_cleanup || { last_error='上次规则恢复失败。'; ns_state; return 1; }
    printf '%s\n' "$$" > "$NS_STATE/worker.pid"
    ns_preflight 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); ns_state; return 1; }
    local deadline=0 now next=0 wait_seconds session_started=0 period waiting_logged=0 applied_slot_id='' checked_at boundary_wait level_label style_label
    while :; do
        now=$(ns_uptime)
        checked_at=$now
        if [ "$deadline" -gt 0 ] && [ "$now" -ge "$deadline" ]; then ns_log 信息 '测试时长到点，自动停止并恢复。'; break; fi
        if ns_select_window; then
            waiting_logged=0
            if [ "$applied" = 0 ] || [ "$applied_slot_id" != "$selected_slot_id" ]; then
                current_phase=waiting
                ns_choose 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); break; }
                if [ "$applied" = 0 ]; then
                    ns_attach 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); break; }
                else
                    ns_change 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); break; }
                fi
                applied_slot_id="$selected_slot_id"
                if [ "${plan_type:-daily}" = weekly ]; then
                    case "$burst_level" in mild) level_label=轻微;; medium) level_label=明显;; severe) level_label=较强;; esac
                    style_label=持续; [ "$mode" != burst ] || style_label=间歇
                    ns_log 信息 "时段切换：星期 $selected_days，$start_time—$end_time，$level_label，$style_label。"
                fi
                ns_log 信息 "规则已应用：接口 $interface，延迟 $current_delay 毫秒，抖动 $current_jitter 毫秒，丢包 $current_loss%。"
                ns_dynamic || ns_log 信息 '固定程度持续运行中；按日志设置定期记录运行摘要，到结束时间自动恢复。'
                now=$(ns_uptime)
                if [ "$session_started" = 0 ]; then
                    session_started=1
                    [ "$duration" = 0 ] || deadline=$((now + duration * 60))
                fi
                next=0
                if ns_dynamic; then
                    period=$(ns_period 2> "$NS_STATE/error") || { last_error=$(cat "$NS_STATE/error"); break; }
                    next=$((now + period))
                    ns_log_update "$period"
                fi
            fi
            if ns_dynamic && [ "$now" -ge "$next" ]; then
                ns_choose 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); break; }
                ns_change 2> "$NS_STATE/error" || { last_error=$(cat "$NS_STATE/error"); break; }
                now=$(ns_uptime)
                period=$(ns_period 2> "$NS_STATE/error") || { last_error=$(cat "$NS_STATE/error"); break; }
                next=$((now + period))
                ns_log_update "$period"
            fi
        else
            [ "$applied" = 0 ] || ns_log 信息 '每日时段结束，恢复规则并等待下个时段。'
            [ "$applied" = 0 ] || ns_cleanup || { last_error='时段结束时恢复失败。'; break; }
            current_phase=waiting; current_level=''; current_delay=0; current_jitter=0; current_loss=0
            applied_slot_id=''; selected_slot_id=''; selected_days=''
            if [ "$waiting_logged" = 0 ]; then
                if [ "${plan_type:-daily}" = weekly ]; then ns_log 信息 '当前没有匹配的每周时段，已恢复正常，等待下个时间段。'
                else ns_log 信息 "计划已开始，当前不在每日 $start_time—$end_time 时间段内，等待到点开始；等待期间不增加网络波动。路由器时间 $(date '+%H:%M:%S')。"; fi
                waiting_logged=1
            fi
        fi
        now=$(ns_uptime)
        remaining=0; [ "$deadline" = 0 ] || remaining=$((deadline - now))
        change_remaining=0
        if ns_dynamic && [ "$applied" = 1 ]; then change_remaining=$((next - now)); fi
        [ "$change_remaining" -ge 0 ] || change_remaining=0
        ns_state
        wait_seconds=30
        if [ "${plan_type:-daily}" = weekly ] && [ "$applied" = 1 ]; then
            boundary_wait=$((segment_remaining - now + checked_at))
            [ "$boundary_wait" -ge "$wait_seconds" ] || wait_seconds=$boundary_wait
        fi
        if ns_dynamic && [ "$applied" = 1 ] && [ $((next - now)) -lt "$wait_seconds" ]; then wait_seconds=$((next - now)); fi
        if [ "$remaining" -gt 0 ] && [ "$remaining" -lt "$wait_seconds" ]; then wait_seconds=$remaining; fi
        [ "$wait_seconds" -gt 0 ] || wait_seconds=1
        sleep "$wait_seconds" & sleeper=$!; wait "$sleeper"; sleeper=''
    done
}
case "${1:-}" in
    worker) ns_worker;;
    check) ns_log 信息 '开始运行环境检查。'; ns_load; ns_preflight allow_owned && ns_log 信息 '运行环境检查通过。';;
    recover)
        mkdir -p "$NS_STATE"; chmod 700 "$NS_STATE"
        command -v tc >/dev/null && command -v ip >/dev/null || { ns_error '缺少 tc 或 ip，无法核验恢复结果。'; exit 1; }
        [ -z "$(ns_worker_pids)" ] || { ns_error '测试进程仍在运行，请先通过暂停计划停止，避免边运行边清理。'; exit 1; }
        ns_load
        ns_cleanup || { ns_error '规则恢复未完成，已保留无法确认归属的队列和诊断信息。'; exit 1; };;
    *) ns_error '无效操作。'; exit 1;;
esac
