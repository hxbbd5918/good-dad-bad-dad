#!/bin/sh
# Disposable OpenWrt VM only. Use the native entropy tool, never a mocked RNG.
set -e
. /usr/share/network-stability/common.sh
seen=' '; count=0
while [ "$count" -lt 32 ]; do
    sample=$(ns_random 20 60)
    ns_uint "$sample" 20 60
    seen="$seen$sample "
    count=$((count + 1))
done
unique=$(printf '%s\n' "$seen" | tr ' ' '\n' | sed '/^$/d' | sort -u | wc -l)
[ "$unique" -gt 1 ]
printf 'NATIVE_RANDOM_VARIATION_PASS: %s different periods in 32 samples\n' "$unique"
mode=random; normal_percent=45
delay_min=30; delay_max=100; jitter_min=5; jitter_max=25; loss_min=0; loss_max=2
normal_count=0; active_count=0; count=0
while [ "$count" -lt 64 ]; do
    ns_choose
    if [ "$current_phase" = normal ]; then
        [ "$current_delay:$current_jitter:$current_loss" = 0:0:0 ]
        normal_count=$((normal_count + 1))
    else
        ns_uint "$current_delay" 30 100
        ns_uint "$current_jitter" 5 25
        ns_uint "$current_loss" 0 2
        active_count=$((active_count + 1))
    fi
    count=$((count + 1))
done
[ "$normal_count" -gt 0 ] && [ "$active_count" -gt 0 ]
printf 'NATIVE_RANDOM_PHASE_PASS: normal=%s active=%s\n' "$normal_count" "$active_count"
