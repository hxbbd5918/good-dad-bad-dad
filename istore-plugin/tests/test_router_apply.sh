#!/bin/sh
# Disposable QEMU only. Never run on the user's router.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
ip link show br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
apply_config() {
    ns_load; plan_type=weekly; weekly_slots="${test_slots:-1234567|00:00|23:59|mild|continuous}"
    autostart=${test_enabled:-1}; mild_delay=${test_delay:-37}; log_interval=${test_log:-2}
    json_init; ns_add_settings_json
    json_add_array targets; json_add_string '' aa:bb:cc:dd:ee:02; json_close_array
    /usr/libexec/network-stability-control apply "$(json_dump)"
}
read_state() {
    json_load "$(/usr/libexec/network-stability-status)"
    json_get_var running running; json_get_var applied applied; json_get_var phase phase; json_get_var delay delay
}
wait_applied() {
    local count=0
    while :; do
        read_state; [ "$applied" != 1 ] || break
        count=$((count+1)); [ "$count" -lt 20 ]; sleep 1
    done
}
date -s '2026-10-19 12:00:00'
test_enabled=0; apply_config; read_state
[ "$running:$applied" = 0:0 ]
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
echo 'APPLY_DISABLED_SAVES_WITHOUT_START_PASS'
test_enabled=1; apply_config; wait_applied
[ "$delay" = 37 ]
worker=$(cat "$NS_STATE/worker.pid")
echo 'APPLY_ENABLED_STARTS_PLAN_PASS'
test_log=3; apply_config
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
[ "$(uci -q get network_stability.main.log_interval)" = 3 ]
echo 'LOG_ONLY_APPLY_PRESERVES_WORKER_PASS'
test_delay=41; apply_config; wait_applied
[ "$delay" = 41 ]
[ "$worker" != "$(cat "$NS_STATE/worker.pid")" ]
worker=$(cat "$NS_STATE/worker.pid")
echo 'PLAN_APPLY_TAKES_EFFECT_WITHOUT_START_BUTTON_PASS'
before=$(sha256sum /etc/config/network_stability)
uci set firewall.@defaults[0].flow_offloading=1; uci commit firewall
test_delay=55
if apply_config; then exit 1; fi
[ "$before" = "$(sha256sum /etc/config/network_stability)" ]
[ "$worker" = "$(cat "$NS_STATE/worker.pid")" ]
read_state; [ "$delay" = 41 ]
uci set firewall.@defaults[0].flow_offloading=0; uci commit firewall
echo 'PREFLIGHT_FAILURE_ROLLS_BACK_WITHOUT_STOPPING_OLD_PLAN_PASS'
cp -p /etc/init.d/network-stability /tmp/nst-init-good
cat > /etc/init.d/network-stability <<'NST_FAIL_ONCE'
#!/bin/sh
cp -p /tmp/nst-init-good /etc/init.d/network-stability
exit 1
NST_FAIL_ONCE
chmod 755 /etc/init.d/network-stability
if apply_config; then exit 1; fi
[ "$before" = "$(sha256sum /etc/config/network_stability)" ]
wait_applied; [ "$delay" = 41 ]
echo 'SERVICE_FAILURE_ROLLS_BACK_CONFIG_AND_PLAN_PASS'
test_delay=41
date -s '2026-10-17 23:01:23'
test_slots='12345|08:00|23:59|mild|intermittent 67|23:59|07:59|medium|continuous'
apply_config
sleep 2; read_state; [ "$running:$phase:$applied" = 1:waiting:0 ]
json_select next_slot; json_get_var day weekday; json_get_var next_time start; json_get_var next_level level; json_select ..
[ "$day:$next_time:$next_level" = 6:23:59:medium ]
echo 'SATURDAY_WAITING_REPORTS_EXACT_NEXT_EXECUTION_PASS'
test_enabled=0; apply_config; read_state
[ "$running:$applied" = 0:0 ]
! tc qdisc show dev br-lan | grep -Eq '1a90:|1a91:|ingress'
! ip link show nstest-ifb >/dev/null 2>&1
echo 'APPLY_DISABLED_STOPS_AND_RESTORES_PASS'
