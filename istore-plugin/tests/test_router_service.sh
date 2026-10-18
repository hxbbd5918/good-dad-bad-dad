#!/bin/sh
# ONLY for a disposable OpenWrt VM; creates a private bridge, no external NIC.
set -e
ip link show dev br-lan >/dev/null 2>&1 || ip link add br-lan type bridge
ip link set br-lan up
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
ns_load
mode=mild; duration=0; schedule=0; upload=1
json_init
ns_add_settings_json
json_add_array targets
json_add_string '' aa:bb:cc:dd:ee:02
json_add_string '' aa:bb:cc:dd:ee:04
json_close_array
/usr/libexec/network-stability-control save "$(json_dump)"
/usr/libexec/network-stability-control start
count=0
while :; do
    status=$(/usr/libexec/network-stability-status)
    json_load "$status"
    json_get_var applied applied
    [ "$applied" != 1 ] || break
    count=$((count + 1))
    [ "$count" -lt 15 ] || { printf '%s\n' "$status"; /usr/libexec/network-stability-logs; exit 1; }
    sleep 1
done
json_get_var running running
[ "$running" = 1 ]
tc qdisc show dev br-lan | grep '^qdisc prio 1a90:'
tc qdisc show dev br-lan | grep '^qdisc netem 1a91:'
tc qdisc show dev br-lan | grep '^qdisc ingress ffff:'
tc qdisc show dev nstest-ifb | grep '^qdisc netem 1a91:'
# Native flower filters must match both targets in IPv4 and IPv6, both directions.
for mac in aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04; do
    for protocol in ip ipv6; do
        tc filter show dev br-lan parent 1a90: protocol "$protocol" | grep -q "dst_mac $mac"
        tc filter show dev br-lan parent ffff: protocol "$protocol" | grep -q "src_mac $mac"
    done
done
printf 'ROUTER_START_PASS: procd worker alive, native prio/netem/flower/IFB installed\n'
/usr/libexec/network-stability-control stop
status=$(/usr/libexec/network-stability-status)
json_load "$status"
json_get_var running running
json_get_var applied applied
[ "$running" = 0 ] && [ "$applied" = 0 ]
! tc qdisc show dev br-lan | grep -E '(1a90:|1a91:|ingress)'
! ip link show dev nstest-ifb >/dev/null 2>&1
[ ! -f /tmp/network-stability/worker.pid ]
printf 'ROUTER_STOP_PASS: worker stopped, private queues and IFB removed\n'
trap - EXIT
