#!/bin/sh
# ONLY for a disposable OpenWrt VM, after test_router_service.sh.
set -e
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
save_settings() {
    json_init; ns_add_settings_json
    json_add_array targets
    json_add_string '' aa:bb:cc:dd:ee:02
    json_add_string '' aa:bb:cc:dd:ee:04
    json_close_array
    /usr/libexec/network-stability-control save "$(json_dump)"
}
wait_phase() {
    local expected="$1" count=0 actual
    while :; do
        json_load "$(/usr/libexec/network-stability-status)"
        json_get_var actual phase
        [ "$actual" != "$expected" ] || return 0
        count=$((count + 1)); [ "$count" -lt 15 ] || return 1
        sleep 1
    done
}
ns_load
mode=random; schedule=0; duration=0; period_min=5; period_max=5; normal_percent=0
save_settings
/usr/libexec/network-stability-control clear_logs
/usr/libexec/network-stability-control start
wait_phase active
sleep 6
json_load "$(/usr/libexec/network-stability-status)"
json_get_var running running; json_get_var applied applied
[ "$running" = 1 ] && [ "$applied" = 1 ]
updates=$(/usr/libexec/network-stability-logs | grep -c '随机参数更新')
[ "$updates" -ge 2 ]
printf 'ROUTER_RANDOM_PASS: native netem change, multiple random cycles\n'
/usr/libexec/network-stability-control stop
ns_load
schedule=1; duration=0
hour=$(date +%H); minute=$(date +%M)
hour=${hour#0}; minute=${minute#0}
now=$((hour * 60 + minute))
start=$(((now + 120) % 1440)); end=$(((now + 180) % 1440))
start_time=$(printf '%02d:%02d' "$((start / 60))" "$((start % 60))")
end_time=$(printf '%02d:%02d' "$((end / 60))" "$((end % 60))")
save_settings
/usr/libexec/network-stability-control start
wait_phase waiting
json_get_var running running; json_get_var applied applied
[ "$running" = 1 ] && [ "$applied" = 0 ]
! tc qdisc show dev br-lan | grep -E '(1a90:|1a91:|ingress)'
/usr/libexec/network-stability-control stop
printf 'ROUTER_SCHEDULE_PASS: outside daily window waits without affecting traffic\n'
trap - EXIT
