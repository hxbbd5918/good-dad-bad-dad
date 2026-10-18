#!/bin/sh
# Disposable VM only: actual routed UDP echo, not mocked tc commands.
set -e
[ -f /tmp/nst-disposable-vm ] || exit 1
. /usr/share/network-stability/common.sh
sed '/^case "${1:-}" in/,$d' /usr/share/network-stability/engine.sh > /tmp/nst-engine-functions.sh
. /tmp/nst-engine-functions.sh
cleanup() {
    ns_cleanup || :
    for namespace in nst-client nst-server; do
        for pid in $(ip netns pids "$namespace" 2>/dev/null); do kill "$pid" 2>/dev/null || :; done
        ip netns del "$namespace" 2>/dev/null || :
    done
    ip addr del 192.168.50.1/24 dev br-lan 2>/dev/null || :
    ip -6 addr del fd00:50::1/64 dev br-lan 2>/dev/null || :
}
trap cleanup EXIT
ip netns add nst-client
ip netns add nst-server
ip link add nst-lan type veth peer name nst-client0
ip link set nst-client0 netns nst-client
ip link set nst-lan master br-lan
ip link set nst-lan up
ip link set br-lan up
ip addr add 192.168.50.1/24 dev br-lan
ip -6 addr add fd00:50::1/64 dev br-lan nodad
ip -n nst-client link set lo up
ip -n nst-client link set nst-client0 address aa:bb:cc:dd:ee:02
ip -n nst-client link set nst-client0 up
ip -n nst-client addr add 192.168.50.2/24 dev nst-client0
ip -n nst-client -6 addr add fd00:50::2/64 dev nst-client0 nodad
ip -n nst-client route add default via 192.168.50.1
ip -n nst-client -6 route add default via fd00:50::1
ip link add nst-wan type veth peer name nst-server0
ip link set nst-server0 netns nst-server
ip link set nst-wan up
ip addr add 198.18.2.1/24 dev nst-wan
ip -6 addr add fd00:52::1/64 dev nst-wan nodad
ip -n nst-server link set lo up
ip -n nst-server link set nst-server0 up
ip -n nst-server addr add 198.18.2.2/24 dev nst-server0
ip -n nst-server -6 addr add fd00:52::2/64 dev nst-server0 nodad
ip -n nst-server route add default via 198.18.2.1
ip -n nst-server -6 route add default via fd00:52::1
sysctl -w net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
for port in 9000 9002 9003 9004 9005 443 53; do
    ip netns exec nst-server socat UDP4-RECVFROM:$port,fork EXEC:/bin/cat >/dev/null 2>&1 &
    ip netns exec nst-server socat UDP6-RECVFROM:$port,ipv6only=1,fork EXEC:/bin/cat >/dev/null 2>&1 &
done
sleep 1
ns_load
interface=br-lan; targets='aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04'; mode=custom; upload=1
current_delay=500; current_jitter=0; current_loss=0
mkdir -p "$NS_STATE"
ns_attach
echo 'PACKET_TEST_IPV4_SELECTED'
printf 'udp4\n' | ip netns exec nst-client socat -v -t 3 -T 3 - UDP4:198.18.2.2:9000
echo 'PACKET_TEST_IPV6_SELECTED'
printf 'udp6\n' | ip netns exec nst-client socat -v -t 3 -T 3 - 'UDP6:[fd00:52::2]:9000'
echo 'PACKET_TEST_IPV4_EXEMPT'
printf 'pass\n' | ip netns exec nst-client socat -v -t 2 -T 2 - UDP4:198.18.2.2:443
echo 'PACKET_TEST_FIRST_TARGET_COUNTS'
ns_target_counters br-lan 1
ip -n nst-client link set nst-client0 address aa:bb:cc:dd:ee:04
ip -4 neigh flush dev br-lan
echo 'PACKET_TEST_IPV4_SECOND_TARGET'
printf 'two4\n' | ip netns exec nst-client socat -v -t 3 -T 3 - UDP4:198.18.2.2:9004
echo 'PACKET_TEST_SECOND_TARGET_COUNTS'
ns_target_counters br-lan 1
ip -n nst-client link set nst-client0 address aa:bb:cc:dd:ee:06
ip -4 neigh flush dev br-lan
echo 'PACKET_TEST_IPV4_UNSELECTED'
printf 'free\n' | ip netns exec nst-client socat -v -t 2 -T 2 - UDP4:198.18.2.2:9005
ip -n nst-client link set nst-client0 address aa:bb:cc:dd:ee:04
ip -4 neigh flush dev br-lan
echo 'PACKET_TEST_COUNTERS'
tc -s qdisc show dev br-lan
tc -s qdisc show dev nstest-ifb
current_delay=0; current_jitter=0; current_loss=30
ns_change
printf '%0100d' 0 | ip netns exec nst-client socat -b 1 -t 2 -T 2 - UDP4:198.18.2.2:9003 >/dev/null 2>&1
echo 'PACKET_TEST_LOSS_COUNTERS'
tc -s qdisc show dev nstest-ifb
ns_cleanup
echo 'PACKET_TEST_STOPPED'
printf 'stop\n' | ip netns exec nst-client socat -v -t 2 -T 2 - UDP4:198.18.2.2:9002
