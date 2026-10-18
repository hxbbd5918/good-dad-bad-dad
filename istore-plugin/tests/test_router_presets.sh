#!/bin/sh
# Only for a disposable OpenWrt VM; checks actual UCI, procd and netem.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
save_plan() {
    ns_load; mode="$1"; start_time=00:00; end_time=23:59; duration=0; schedule=1
    burst_level="${2:-medium}"
    trigger_gap_min=5; trigger_gap_max=5; trigger_hold_min=5; trigger_hold_max=5
    json_init; ns_add_settings_json
    json_add_array targets; json_add_string '' aa:bb:cc:dd:ee:02; json_close_array
    /usr/libexec/network-stability-control save "$(json_dump)"
}
wait_applied() {
    local attempt=0
    while :; do
        current=$(/usr/libexec/network-stability-status); json_load "$current"; json_get_var ready applied
        [ "$ready" != 1 ] || break
        attempt=$((attempt + 1)); [ "$attempt" -lt 15 ]; sleep 1
    done
}
ip link show br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
# Legacy configuration without template options receives the new defaults.
for key in mild_delay mild_jitter mild_loss medium_delay medium_jitter medium_loss severe_delay severe_jitter severe_loss; do uci -q delete "network_stability.main.$key" || :; done
uci commit network_stability
ns_load
for preset in mild medium severe; do
    mode="$preset"; ns_choose
    case "$preset" in mild) wanted=30:15:1;; medium) wanted=90:45:3;; severe) wanted=150:60:9;; esac
    [ "$current_delay:$current_jitter:$current_loss" = "$wanted" ]
done
echo 'LEGACY_NEW_DEFAULTS_PASS'
save_plan mild
/usr/libexec/network-stability-control start
wait_applied
json_get_var delay delay; [ "$delay" = 30 ]
original_worker=$(cat "$NS_STATE/worker.pid")
presets='{"mild_delay":"37","mild_jitter":"8","mild_loss":"2","medium_delay":"90","medium_jitter":"45","medium_loss":"3","severe_delay":"150","severe_jitter":"60","severe_loss":"9"}'
/usr/libexec/network-stability-control save_presets "$presets"
[ "$(cat "$NS_STATE/worker.pid")" = "$original_worker" ]
[ "$(uci -q get network_stability.main.autostart)" = 1 ]
[ "$(uci -q get network_stability.main.targets)" = aa:bb:cc:dd:ee:02 ]
json_load "$(/usr/libexec/network-stability-status)"; json_get_var delay delay; [ "$delay" = 30 ]
/usr/libexec/network-stability-control start
wait_applied
json_get_var delay delay; [ "$delay" = 37 ]
tc qdisc show dev br-lan | grep -q 'delay 37ms'
before=$(sha256sum /etc/config/network_stability)
if /usr/libexec/network-stability-control save_presets '{"mild_delay":"","mild_jitter":"8","mild_loss":"2","medium_delay":"90","medium_jitter":"45","medium_loss":"3","severe_delay":"150","severe_jitter":"60","severe_loss":"9"}'; then exit 1; fi
[ "$before" = "$(sha256sum /etc/config/network_stability)" ]
echo 'TEMPLATE_SAVE_READBACK_AND_APPLY_PASS'
save_plan burst
[ "$(uci -q get network_stability.main.mild_delay)" = 37 ]
/usr/libexec/network-stability-control start
wait_applied
json_get_var phase phase; json_get_var delay delay
[ "$phase:$delay" = normal:0 ]
deadline=$(($(date +%s) + 34)); saw_active=0; saw_return=0; last_phase=normal
while [ "$(date +%s)" -lt "$deadline" ]; do
    json_load "$(/usr/libexec/network-stability-status)"
    json_get_var phase phase; json_get_var level level; json_get_var delay delay; json_get_var next change_remaining
    [ "$next" -ge 0 ] && [ "$next" -le 5 ]
    if [ "$phase" = active ]; then
        [ "$level:$delay" = medium:90 ]
        json_select session; json_get_var selected burst_level; json_select ..
        [ "$selected" = medium ]
        [ "$last_phase" = active ] || saw_active=$((saw_active + 1))
    elif [ "$phase" = normal ] && [ "$last_phase" = active ]; then
        [ "$delay" = 0 ]; saw_return=$((saw_return + 1))
        [ "$saw_return" -lt 3 ] || break
    fi
    last_phase="$phase"
    sleep 1
done
[ "$saw_active:$saw_return" = 3:3 ]
ns_read_logs | grep -q '间歇触发：'
ns_read_logs | grep -q '触发等待：'
tc qdisc show dev br-lan | grep -q '^qdisc prio 1a90:'
echo 'FIXED_MEDIUM_BURST_THREE_CYCLES_PASS'
/usr/libexec/network-stability-control stop
save_plan burst severe
/usr/libexec/network-stability-control start
wait_applied
json_get_var phase phase; [ "$phase" = normal ]
sleep 7
json_load "$(/usr/libexec/network-stability-status)"; json_get_var phase phase; json_get_var level level
json_get_var delay delay; json_get_var jitter jitter; json_get_var loss loss
[ "$phase:$level:$delay:$jitter:$loss" = active:severe:150:60:9 ]
tc qdisc show dev br-lan | grep -q 'delay 150ms'
echo 'FIXED_SEVERE_BURST_PASS'
/usr/libexec/network-stability-control stop
save_plan medium
/usr/libexec/network-stability-control start
wait_applied
sleep 7
json_load "$(/usr/libexec/network-stability-status)"; json_get_var phase phase; json_get_var level level; json_get_var delay delay
[ "$phase:$level:$delay" = active:medium:90 ]
echo 'MEDIUM_CONTINUOUS_PASS'
/usr/libexec/network-stability-control stop
! tc qdisc show dev br-lan | grep -Eq '1a90:|1a91:|ingress'
! ip link show nstest-ifb >/dev/null 2>&1
echo 'PRESET_AND_TRIGGER_STOP_RESTORE_PASS'
