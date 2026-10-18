#!/bin/sh
# Run only inside an isolated, disposable OpenWrt VM. Changes its clock.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
slots='1|19:00|19:01|mild|continuous 1|19:01|19:02|medium|intermittent 1|19:02|19:03|severe|continuous'
save_all() {
    ns_load
    plan_type=weekly; weekly_slots="$1"; duration=0; schedule=1; start_time=00:00; end_time=23:59
    mild_delay=${preset_value:-37}; mild_jitter=15; mild_loss=1
    log_interval=2; log_auto_clear=1; log_clear_time=04:15
    trigger_gap_min=5; trigger_gap_max=5; trigger_hold_min=5; trigger_hold_max=5
    json_init; ns_add_settings_json
    json_add_array targets; json_add_string '' aa:bb:cc:dd:ee:02; json_close_array
    /usr/libexec/network-stability-control save "$(json_dump)"
}
read_status() {
    json_load "$(/usr/libexec/network-stability-status)"
    json_get_var applied applied; json_get_var phase phase; json_get_var delay delay
    json_select session; json_get_var live_mode mode; json_get_var live_type plan_type; json_get_var live_level burst_level; json_select ..
}
wait_mode() {
    local attempt=0
    while :; do
        read_status
        [ "$applied:$live_mode" != "1:$1" ] || break
        attempt=$((attempt + 1)); [ "$attempt" -lt 40 ]; sleep 1
    done
}
ip link show br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
save_all "$slots"
[ "$(uci -q get network_stability.main.mild_delay)" = 37 ]
[ "$(uci -q get network_stability.main.log_interval)" = 2 ]
[ "$(uci -q get network_stability.main.log_auto_clear)" = 1 ]
[ "$(uci -q get network_stability.main.weekly_slots)" = "$slots" ]
[ "$(crontab -l | grep -c '# network-stability-log$')" = 1 ]
echo 'UNIFIED_SAVE_ALL_FIELDS_PASS'
before=$(sha256sum /etc/config/network_stability)
if save_all '1|19:00|20:00|mild|continuous 1|19:30|21:00|medium|intermittent'; then exit 1; fi
[ "$before" = "$(sha256sum /etc/config/network_stability)" ]
preset_value=2500
if save_all "$slots"; then exit 1; fi
[ "$before" = "$(sha256sum /etc/config/network_stability)" ]
preset_value=37
echo 'UNIFIED_INVALID_INPUT_PRESERVES_CONFIG_PASS'
date -s '2026-10-19 19:00:10'
/usr/libexec/network-stability-control start
wait_mode mild
[ "$live_type:$delay" = weekly:37 ]
worker=$(cat "$NS_STATE/worker.pid")
filters=$(tc filter show dev br-lan parent 1a90: | sha256sum)
tc qdisc show dev br-lan | grep -q 'delay 37ms'
echo 'WEEKLY_MONDAY_CONTINUOUS_PASS'
date -s '2026-10-19 19:01:01'
wait_mode burst
[ "$live_level" = medium ]
saw_normal=0; saw_active=0; attempt=0
while [ "$attempt" -lt 10 ]; do
    read_status
    [ "$live_mode" = burst ]
    case "$phase:$delay" in normal:0) saw_normal=1;; active:90) saw_active=1;; *) exit 1;; esac
    attempt=$((attempt + 1)); sleep 1
done
[ "$saw_normal:$saw_active" = 1:1 ]
[ "$filters" = "$(tc filter show dev br-lan parent 1a90: | sha256sum)" ]
echo 'WEEKLY_ADJACENT_INTERMITTENT_PASS'
date -s '2026-10-19 19:02:01'
wait_mode severe
[ "$phase:$delay" = active:150 ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
[ "$filters" = "$(tc filter show dev br-lan parent 1a90: | sha256sum)" ]
tc qdisc show dev br-lan | grep -q 'delay 150ms'
echo 'WEEKLY_ADJACENT_SEVERE_NO_FILTER_REBUILD_PASS'
preset_value=41
save_all '1|19:00|19:01|mild|continuous 1|19:01|19:02|medium|intermittent 1|19:02|19:03|medium|continuous'
read_status
[ "$live_mode:$delay" = severe:150 ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
[ "$(uci -q get network_stability.main.mild_delay)" = 41 ]
echo 'SAVE_DOES_NOT_RESTART_OR_RELABEL_RUNTIME_PASS'
date -s '2026-10-20 19:00:10'
attempt=0
while :; do
    read_status
    [ "$phase:$applied" != waiting:0 ] || break
    attempt=$((attempt + 1)); [ "$attempt" -lt 40 ]; sleep 1
done
! tc qdisc show dev br-lan | grep -Eq '1a90:|1a91:|ingress'
! ip link show nstest-ifb >/dev/null 2>&1
echo 'WEEKLY_UNSELECTED_TUESDAY_RESTORES_PASS'
/usr/libexec/network-stability-control stop
ns_load; plan_type=weekly; weekly_slots='7|23:00|01:00|severe|continuous'
ns_validate_weekly
ns_select_window '7 23:30:00'; [ "$mode:$selected_slot_id" = severe:1:7 ]
ns_select_window '1 00:30:00'; [ "$mode:$selected_slot_id" = severe:1:7 ]
if ns_select_window '1 01:00:00'; then exit 1; fi
echo 'NATIVE_SUNDAY_TO_MONDAY_BOUNDARY_PASS'
