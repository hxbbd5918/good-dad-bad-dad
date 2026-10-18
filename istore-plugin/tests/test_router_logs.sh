#!/bin/sh
# Disposable OpenWrt VM only. Exercise cron and real UCI/procd without a browser.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/network-stability/logging.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
crontab -u root -l > /tmp/nst-cron-before
printf '%s\n' '13 3 * * * /bin/true # nst-keep-job' >> /tmp/nst-cron-before
crontab -u root /tmp/nst-cron-before
ns_log_cron_sync add; ns_log_cron_sync add
[ "$(crontab -l | grep -c '# network-stability-log$')" = 1 ]
crontab -l | grep -q '# nst-keep-job$'
ns_log_cron_sync remove
! crontab -l | grep -q '# network-stability-log$'
crontab -l | grep -q '# nst-keep-job$'
ns_log_cron_sync add
echo 'CRON_OWNERSHIP_PASS'
ip link show br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
ns_load; mode=mild; schedule=1; duration=0; start_time=00:00; end_time=23:59; upload=1
json_init; ns_add_settings_json
json_add_array targets; json_add_string '' aa:bb:cc:dd:ee:02; json_add_string '' aa:bb:cc:dd:ee:04; json_close_array
/usr/libexec/network-stability-control save "$(json_dump)"
/usr/libexec/network-stability-control start
count=0
while :; do
    status=$(/usr/libexec/network-stability-status); json_load "$status"; json_get_var applied applied
    [ "$applied" != 1 ] || break
    count=$((count + 1)); [ "$count" -lt 15 ]; sleep 1
done
json_get_var available traffic_available
[ "$available" = 1 ]
json_select traffic; json_get_keys keys; set -- $keys; [ "$#" = 2 ]; json_select ..
worker=$(cat "$NS_STATE/worker.pid")
/usr/libexec/network-stability-control save_logs '{"log_interval":"1","log_auto_clear":"0","log_clear_time":"04:15"}'
[ "$(cat "$NS_STATE/worker.pid")" = "$worker" ]
[ "$(uci -q get network_stability.main.autostart)" = 1 ]
[ "$(uci -q get network_stability.main.targets)" = 'aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04' ]
if /usr/libexec/network-stability-control save_logs '{"log_interval":"0","log_auto_clear":"1","log_clear_time":"bad"}'; then exit 1; fi
[ "$(uci -q get network_stability.main.log_interval)" = 1 ]
rm -f "$NS_STATE/summary-time"
/usr/libexec/network-stability-log-maintenance
ns_read_logs | grep -q '运行摘要：2 台设备'
ns_read_logs | grep -q '设备摘要：aa:bb:cc:dd:ee:02，接收新增 0 包、发送新增 0 包'
ns_read_logs | grep -q '设备摘要：aa:bb:cc:dd:ee:04，接收新增 0 包、发送新增 0 包'
before=$(sha256sum "$NS_STATE/events.log")
/usr/libexec/network-stability-log-maintenance
[ "$before" = "$(sha256sum "$NS_STATE/events.log")" ]
echo 'LOG_SETTINGS_AND_ZERO_TRAFFIC_SUMMARY_PASS'
clear_time=$(date +%H:%M)
/usr/libexec/network-stability-control save_logs "{\"log_interval\":\"1\",\"log_auto_clear\":\"1\",\"log_clear_time\":\"$clear_time\"}"
ns_log 信息 BEFORE_AUTO_CLEAR
rm -f "$NS_STATE/last-auto-clear"
/usr/libexec/network-stability-log-maintenance
ns_read_logs | grep -q '日志已按每日设置自动清空'
! ns_read_logs | grep -q BEFORE_AUTO_CLEAR
ns_read_logs | grep -q '运行摘要：2 台设备'
[ "$(cat "$NS_STATE/worker.pid")" = "$worker" ]
tc qdisc show dev br-lan | grep -q '^qdisc netem 1a91:'
before=$(sha256sum "$NS_STATE/events.log")
/usr/libexec/network-stability-log-maintenance
[ "$before" = "$(sha256sum "$NS_STATE/events.log")" ]
/usr/libexec/network-stability-control stop
rm -f "$NS_STATE/last-auto-clear"
ns_log 信息 OLD_STOPPED_LOG
/usr/libexec/network-stability-log-maintenance
! ns_read_logs | grep -q OLD_STOPPED_LOG
ns_read_logs | grep -q '日志已按每日设置自动清空'
[ "$(uci -q get network_stability.main.autostart)" = 0 ]
[ ! -f "$NS_STATE/worker.pid" ]
echo 'DAILY_CLEAR_RUNNING_AND_STOPPED_PASS'
# Observe a real cron tick: enabling the next minute does not require a browser.
uci set network_stability.main.log_clear_time="$(date +%H:%M -d "@$(($(date +%s) + 60))")"
uci commit network_stability
rm -f "$NS_STATE/last-auto-clear"
ns_log 信息 BEFORE_REAL_CRON
count=0
while ns_read_logs | grep -q BEFORE_REAL_CRON; do
    count=$((count + 1)); [ "$count" -le 35 ] || { echo 'Cron did not clear within 70 seconds'; exit 1; }; sleep 2
done
ns_read_logs | grep -q '日志已按每日设置自动清空'
echo 'REAL_CRON_TICK_PASS'
