#!/bin/sh
# Disposable OpenWrt VM only; exercise the same stop/change/start daily workflow.
set -e
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
save_plan() {
    json_init; ns_add_settings_json
    json_add_array targets
    json_add_string '' aa:bb:cc:dd:ee:02
    json_add_string '' aa:bb:cc:dd:ee:04
    json_close_array
    /usr/libexec/network-stability-control save "$(json_dump)"
}
wait_phase() {
    local count=0 phase expected="$1"
    while :; do
        json_load "$(/usr/libexec/network-stability-status)"
        json_get_var phase phase
        [ "$phase" != "$expected" ] || return 0
        count=$((count + 1)); [ "$count" -lt 15 ] || return 1
        sleep 1
    done
}
ns_load
mode=mild; schedule=1; duration=0
hour=$(date +%H); minute=$(date +%M); hour=${hour#0}; minute=${minute#0}
now=$((hour * 60 + minute)); start=$(((now + 120) % 1440)); end=$(((now + 180) % 1440))
start_time=$(printf '%02d:%02d' "$((start / 60))" "$((start % 60))")
end_time=$(printf '%02d:%02d' "$((end / 60))" "$((end % 60))")
save_plan
/usr/libexec/network-stability-control start
wait_phase waiting
[ "$(uci -q get network_stability.main.autostart)" = 1 ]
/usr/libexec/network-stability-logs | grep -q '等待到点开始'
# Service loss/reboot must resume an armed daily plan.
/etc/init.d/network-stability stop
/etc/init.d/network-stability boot
wait_phase waiting
ns_load; mode=medium; autostart=0
save_plan
[ "$(uci -q get network_stability.main.autostart)" = 1 ]
json_load "$(/usr/libexec/network-stability-status)"
json_select session; json_get_var actual mode
[ "$actual" = mild ]
/usr/libexec/network-stability-control stop
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
/etc/init.d/network-stability boot
[ ! -f /tmp/network-stability/worker.pid ]
# Changing degree, then starting again, must use the new degree in the window.
ns_load; mode=medium; schedule=1; duration=0; start_time=00:00; end_time=23:59
save_plan
/usr/libexec/network-stability-control start
wait_phase active
json_get_var delay delay
[ "$delay" = 90 ]
json_select session; json_get_var actual mode
[ "$actual" = medium ]
/usr/libexec/network-stability-logs | grep -q '固定程度持续运行'
/usr/libexec/network-stability-control stop
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
printf 'NATIVE_DAILY_PLAN_PASS: waiting, reboot resume, save keeps session, stop disarms, degree change reapplied\n'
trap - EXIT
