#!/bin/sh
# Run ONLY in a disposable OpenWrt VM with this plugin installed.
# Uses native UCI/jshn; no mocked configuration persistence.
set -e
. /usr/share/network-stability/common.sh
. /usr/share/libubox/jshn.sh
ns_load
duration=0
json_init
ns_add_settings_json
json_add_array targets
json_add_string '' aa:bb:cc:dd:ee:02
json_add_string '' aa:bb:cc:dd:ee:04
json_close_array
request=$(json_dump)
/usr/libexec/network-stability-control save "$request"
[ -s /etc/config/network_stability ]
[ "$(uci -q get network_stability.main.targets)" = 'aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04' ]
# A new process must read both targets from the committed file.
loaded=$(sh -c '. /usr/share/network-stability/common.sh; ns_load; printf "%s" "$targets"')
[ "$loaded" = 'aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04' ]
# The same status entry point read by LuCI must expose both devices.
json_load "$(/usr/libexec/network-stability-status)"
json_select settings
json_select targets
json_get_keys keys
set -- $keys
[ "$#" = 2 ]
json_get_var first 1
json_get_var second 2
[ "$first" = aa:bb:cc:dd:ee:02 ]
[ "$second" = aa:bb:cc:dd:ee:04 ]
# Re-saving must preserve settings, including the explicit zero duration.
/usr/libexec/network-stability-control save "$request"
[ "$(uci -q get network_stability.main.duration)" = 0 ]
printf 'ROUTER_ROUNDTRIP_PASS: native UCI commit, two targets, fresh process and LuCI status\n'
