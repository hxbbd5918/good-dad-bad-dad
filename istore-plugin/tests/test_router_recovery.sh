#!/bin/sh
# Destructive fault injection is restricted to the disposable QEMU guest.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
trap '/usr/libexec/network-stability-control stop >/dev/null 2>&1' EXIT
wait_applied() {
    local attempts=0 value
    while :; do
        json_load "$(/usr/libexec/network-stability-status)"; json_get_var value applied
        [ "$value" != 1 ] || return 0
        attempts=$((attempts+1)); [ "$attempts" -lt 20 ]; sleep 1
    done
}
start_plan() { /usr/libexec/network-stability-control start; wait_applied; }
make_orphan() {
    kill -KILL "$(cat "$NS_STATE/worker.pid")"
    rm -f "$NS_STATE/worker.pid" "$NS_STATE/owner" "$NS_STATE/ingress" "$NS_STATE/ifb"
    ip link delete "$NS_IFB"
    json_load "$(/usr/libexec/network-stability-status)"; json_get_var value residual_rules
    [ "$value" = 1 ]
}
assert_clean() {
    ! tc qdisc show dev br-lan | grep -Eq '1a90:|1a91:|ingress'
    ! ip link show "$NS_IFB" >/dev/null 2>&1
    [ ! -f "$NS_STATE/owner" ]
}
# Existing saved all-week plan is prepared by the setup probe.
start_plan
make_orphan
/usr/libexec/network-stability-control stop
assert_clean
echo LOST_MARKERS_AND_DELETED_IFB_PAUSE_RECOVERY_PASS
start_plan
make_orphan
start_plan
[ "$(tc qdisc show dev br-lan | grep -c '^qdisc prio 1a90:')" = 1 ]
/usr/libexec/network-stability-control stop
assert_clean
echo START_REPAIRS_ORPHAN_WITHOUT_DUPLICATE_QUEUES_PASS
start_plan
before_pid=$(cat "$NS_STATE/worker.pid")
rm -f "$NS_STATE/worker.pid" "$NS_STATE/owner" "$NS_STATE/ingress" "$NS_STATE/ifb"
/usr/libexec/network-stability-control stop
! ns_alive "$before_pid"
assert_clean
echo LOST_PID_AND_OWNER_LIVE_WORKER_STOP_PASS
start_plan
make_orphan
tc filter add dev br-lan parent ffff: protocol all pref 42 matchall action pass
tc qdisc show dev br-lan > /tmp/recovery-before-queues
tc filter show dev br-lan parent ffff: > /tmp/recovery-before-filters
if /usr/libexec/network-stability-control stop; then exit 1; fi
tc qdisc show dev br-lan > /tmp/recovery-after-queues
tc filter show dev br-lan parent ffff: > /tmp/recovery-after-filters
cmp /tmp/recovery-before-queues /tmp/recovery-after-queues
cmp /tmp/recovery-before-filters /tmp/recovery-after-filters
tc filter del dev br-lan parent ffff: protocol all pref 42
/usr/libexec/network-stability-control stop
assert_clean
echo FOREIGN_MIXED_FILTERS_PRESERVED_PASS
start_plan
make_orphan
before_config=$(sha256sum /etc/config/network_stability)
wget -q -O /tmp/recovery-upgrade.run http://10.0.2.100:8766/artifact/network-stability.run
sh /tmp/recovery-upgrade.run
[ "$before_config" = "$(sha256sum /etc/config/network_stability)" ]
assert_clean
echo INSTALLER_REPAIRS_ORPHAN_AND_PRESERVES_CONFIG_PASS
