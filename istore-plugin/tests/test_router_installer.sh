#!/bin/sh
# Only run inside a disposable QEMU VM, never on the user's router.
set -e
[ -f /tmp/nst-disposable-vm ] || { echo 'Disposable VM marker required.' >&2; exit 1; }
relay=http://10.0.2.100:8766
# Restricted networking reaches only the local relay. All package data and
# signatures are fetched unchanged from the matching official OpenWrt source.
for config in /etc/apk/repositories.d/* /etc/opkg/distfeeds.conf; do
    [ -f "$config" ] || continue
    sed -i "s#https\?://downloads.openwrt.org#$relay#g" "$config"
done
PATH=/usr/bin:/bin
export PATH
sh /tmp/plugin.run
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
[ "$(cat /usr/share/network-stability/version)" = 1.3.2 ]
[ -x /usr/libexec/network-stability-control ]
[ -s /usr/share/rpcd/acl.d/luci-app-network-stability.json ]
printf 'NATIVE_INSTALL_PASS: %s\n' "$(cat /etc/openwrt_release | grep DISTRIB_RELEASE)"
for script in test_router_random.sh test_router_roundtrip.sh test_router_service.sh test_router_modes.sh test_router_plan.sh; do
    wget -O "/tmp/$script" "$relay/test/$script"
    sh "/tmp/$script"
done
before=$(sha256sum /etc/config/network_stability)
sh /tmp/plugin.run
after=$(sha256sum /etc/config/network_stability)
[ "$before" = "$after" ]
printf 'NATIVE_UPGRADE_PASS: settings preserved and installed dependencies skipped\n'
