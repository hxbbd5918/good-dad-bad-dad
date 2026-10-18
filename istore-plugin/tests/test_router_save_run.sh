#!/bin/sh
# Isolated disposable QEMU only. This test changes the VM clock, never a router.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
ip link show br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
date -s '2026-10-19 12:00:00'
save_config() {
    ns_load; plan_type=weekly; weekly_slots='1234567|00:00|23:59|mild|continuous'
    # Save must ignore any submitted runtime flag, even from an older client.
    autostart=1; mild_delay=${test_delay:-37}; log_interval=${test_log:-2}
    json_init; ns_add_settings_json
    json_add_array targets; json_add_string '' aa:bb:cc:dd:ee:02; json_close_array
    /usr/libexec/network-stability-control save "$(json_dump)"
}
read_state() {
    json_load "$(/usr/libexec/network-stability-status)"
    json_get_var running running; json_get_var applied applied; json_get_var delay delay
    json_get_var pending pending_changes
}
wait_applied() {
    local count=0
    while :; do
        read_state; [ "$applied" != 1 ] || break
        count=$((count+1)); [ "$count" -lt 20 ]; sleep 1
    done
}
/usr/libexec/network-stability-control stop
save_config; read_state
[ "$running:$applied" = 0:0 ]
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
echo SAVE_PAUSED_DOES_NOT_ENABLE_PASS
/usr/libexec/network-stability-control start; wait_applied
[ "$delay:$pending" = 37:0 ]
worker=$(cat "$NS_STATE/worker.pid")
echo ENABLE_USES_SAVED_CONFIG_PASS
test_delay=41; save_config; read_state
[ "$running:$delay:$pending" = 1:37:1 ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
[ "$(uci -q get network_stability.main.autostart)" = 1 ]
echo SAVE_RUNNING_PRESERVES_SESSION_AND_REPORTS_PENDING_PASS
uci set firewall.@defaults[0].flow_offloading=1; uci commit firewall
if /usr/libexec/network-stability-control start; then exit 1; fi
read_state; [ "$delay:$pending" = 37:1 ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
[ "$(uci -q get network_stability.main.mild_delay)" = 41 ]
uci set firewall.@defaults[0].flow_offloading=0; uci commit firewall
echo FAILED_UPDATE_KEEPS_OLD_SESSION_AND_SAVED_EDITS_PASS
/usr/libexec/network-stability-control start; wait_applied
[ "$delay:$pending" = 41:0 ]
[ "$worker" != "$(cat "$NS_STATE/worker.pid")" ]
worker=$(cat "$NS_STATE/worker.pid")
echo EXPLICIT_UPDATE_SWITCHES_TO_SAVED_CONFIG_PASS
/usr/libexec/network-stability-control start
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
test_log=3; save_config; read_state
[ "$delay:$pending" = 41:0 ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
echo REPEATED_ENABLE_AND_LOG_SAVE_PRESERVE_WORKER_PASS
/usr/libexec/network-stability-control stop; read_state
[ "$running:$applied" = 0:0 ]
[ "$(uci -q get network_stability.main.mild_delay)" = 41 ]
test_delay=43; save_config; read_state
[ "$running:$applied" = 0:0 ]
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
! tc qdisc show dev br-lan | grep -Eq '1a90:|1a91:|ingress'
! ip link show nstest-ifb >/dev/null 2>&1
echo PAUSE_RESTORES_AND_SUBSEQUENT_SAVE_STAYS_PAUSED_PASS
