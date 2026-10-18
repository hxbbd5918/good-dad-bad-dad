"""Offline tests: no router, network configuration or privileged operations."""
import gzip
import hashlib
import io
import json
import os
import re
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
import sys

BASE = Path(__file__).resolve().parents[1]
ROOT = BASE / "root"
BASH = r"C:\Program Files\Git\bin\bash.exe" if os.name == "nt" else "/bin/bash"
sys.path.insert(0, str(BASE))
from build import OUTPUT, VERSION, build

def shell(body):
    common = (ROOT / "usr/share/network-stability/common.sh").read_text(encoding="utf-8")
    engine = (ROOT / "usr/share/network-stability/engine.sh").read_text(encoding="utf-8")
    engine = engine.replace(". /usr/share/network-stability/common.sh", "")
    engine = engine[:engine.rindex('case "${1:-}" in')]
    logging = (ROOT / 'usr/share/network-stability/logging.sh').read_text(encoding='utf-8').replace('. /usr/share/libubox/jshn.sh', '')
    with tempfile.TemporaryDirectory() as work:
        script = Path(work) / "test.sh"
        isolation = '\nNS_STATE=$(mktemp -d /tmp/nstest.XXXXXX)\ntrap \'rm -rf "$NS_STATE"\' EXIT\n'
        # Git Bash has od but omits hexdump. This test-only adapter extracts the
        # same two bytes; disposable OpenWrt tests exercise native hexdump itself.
        adapter = """
if ! command -v hexdump >/dev/null 2>&1; then
    hexdump() {
        local source
        for source in "$@"; do :; done
        od -An -N2 -tu2 "$source" | tr -d ' \\n'
    }
fi
"""
        script.write_text("set -eu\n" + common + adapter + "\n" + engine + '\n' + logging + isolation + body, encoding="utf-8", newline="\n")
        result = subprocess.run([BASH, str(script)], capture_output=True, encoding="utf-8", timeout=20)
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)
        return result.stdout

VALID = """
interface=br-lan; mode=random; upload=1; autostart=0; duration=60; schedule=0
start_time=20:30; end_time=22:00; delay=80; jitter=20; loss=1
delay_min=30; delay_max=100; jitter_min=5; jitter_max=25; loss_min=0; loss_max=2
period_min=20; period_max=60; normal_percent=45; pass_ports='53 443 67 68 123'
targets='aa:bb:cc:dd:ee:02 192.168.1.100'
"""

MOCK = """
mkdir -p "$NS_STATE"
trap 'rm -rf "$NS_STATE"' EXIT
calls="$NS_STATE/calls"; : > "$calls"
ns_preflight() { ns_validate; }
ns_config_fingerprint() { echo mock-fingerprint; }
tc() {
    echo "tc $*" >> "$calls"
    if [ "$1 $2" = 'qdisc show' ]; then
        if [ -f "$NS_STATE/mockroot" ]; then echo "qdisc prio $NS_ROOT root"; else echo 'qdisc noqueue 0: root'; fi
        [ ! -f "$NS_STATE/mockingress" ] || echo 'qdisc ingress ffff: parent ffff:fff1'
    elif [ "$1 $2" = 'qdisc add' ]; then
        case "$*" in *'root handle 1a90:'*) touch "$NS_STATE/mockroot";; *'handle ffff: ingress'*) touch "$NS_STATE/mockingress";; esac
    elif [ "$1 $2" = 'qdisc del' ]; then
        case "$*" in *'root handle 1a90:'*) rm -f "$NS_STATE/mockroot";; *ingress*) rm -f "$NS_STATE/mockingress";; esac
    fi
    if [ "$1" = filter ] && [ "${fail_filter:-0}" = 1 ]; then return 1; fi
    return 0
}
ip() {
    echo "ip $*" >> "$calls"
    case "$1 $2" in
        'link add') touch "$NS_STATE/mockifb";;
        'link show') [ -f "$NS_STATE/mockifb" ]; return $?;;
        'link delete') rm -f "$NS_STATE/mockifb";;
    esac
    return 0
}
"""

# Sanitized tc text, including the observed deleted-IFB redirect rendering.
LEGACY_DOWN = """filter protocol ip pref 100 flower chain 0
filter protocol ip pref 100 flower chain 0 handle 0x1
  classid 1a90:1
  dst_mac aa:bb:cc:dd:ee:02
  eth_type ipv4
  ip_proto udp
  src_port 53
  skip_hw
  not_in_hw
filter protocol ip pref 10000 flower chain 0
filter protocol ip pref 10000 flower chain 0 handle 0x1
  classid 1a90:3
  dst_mac aa:bb:cc:dd:ee:02
  eth_type ipv4
  ip_proto udp
  ip_flags nofrag
  skip_hw
  not_in_hw
  action order 1: gact action pass
    random type none pass val 0
    index 1 ref 1 bind 1
"""
LEGACY_UP = """filter protocol ip pref 100 flower chain 0
filter protocol ip pref 100 flower chain 0 handle 0x1
  src_mac aa:bb:cc:dd:ee:02
  eth_type ipv4
  ip_proto udp
  src_port 53
  skip_hw
  not_in_hw
  action order 1: gact action pass
    random type none pass val 0
    index 2 ref 1 bind 1
filter protocol ip pref 10000 flower chain 0
filter protocol ip pref 10000 flower chain 0 handle 0x1
  src_mac aa:bb:cc:dd:ee:02
  eth_type ipv4
  ip_proto udp
  ip_flags nofrag
  skip_hw
  not_in_hw
  action order 1: mirred (Egress Redirect to device *) stolen
    index 3 ref 1 bind 1
"""
ORPHAN_MOCK = """
calls="$NS_STATE/calls"; : > "$calls"
touch "$NS_STATE/root-present" "$NS_STATE/ingress-present"
ns_recovery_interfaces() { echo br-lan; }
ip() { return 1; }
tc() {
    echo "tc $*" >> "$calls"
    case "$1 $2" in
        'qdisc show')
            if [ -f "$NS_STATE/root-present" ]; then
                echo 'qdisc prio 1a90: root refcnt 2 bands 3 priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0'
                echo 'qdisc netem 1a91: parent 1a90:3 limit 1024 delay 20ms 12ms loss 2%'
            fi
            [ ! -f "$NS_STATE/ingress-present" ] || echo 'qdisc ingress ffff: parent ffff:fff1 ----------------'
            return 0;;
        'filter show')
            case "$*" in *'parent 1a90:') cat "$NS_STATE/down";; *'parent ffff:') cat "$NS_STATE/up";; esac;;
        'qdisc del')
            [ "${ignore_delete:-0}" = 0 ] || return 0
            case "$*" in *ingress) rm -f "$NS_STATE/ingress-present";; *'root handle 1a90:') rm -f "$NS_STATE/root-present";; esac;;
    esac
}
"""

def orphan_fixture():
    return ("cat > \"$NS_STATE/down\" <<'NST_DOWN'\n" + LEGACY_DOWN + "NST_DOWN\n" +
            "cat > \"$NS_STATE/up\" <<'NST_UP'\n" + LEGACY_UP + "NST_UP\n")

class PluginTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build()

    def test_preflight_accepts_clean_bridge_and_rejects_conflicts(self):
        # Exercise the production preflight, including its successful return code.
        # Only external commands and the bridge existence check are simulated.
        shell(VALID + """
targets=192.168.1.100
[() {
    if builtin [ "$1" = -d ] && builtin [ "$2" = /sys/class/net/br-lan/bridge ]; then return 0; fi
    builtin [ "$@"
}
ip() {
    case "$*" in
        'link show dev br-lan') return 0;;
        '-4 route get 192.168.1.100') echo '192.168.1.100 dev br-lan src 192.168.1.1'; return 0;;
        'link show dev nstest-ifb') return "${ifb_exists:-1}";;
    esac
    return 1
}
uci() { return 1; }
tc() { echo "${qdisc_output:-qdisc noqueue 0: root}"; }
ns_preflight ''
ifb_exists=0
if ns_preflight ''; then echo 'Existing IFB accepted'; exit 1; fi
ifb_exists=1
qdisc_output='qdisc fq_codel 1: root refcnt 2'
if ns_preflight ''; then echo 'Existing QoS accepted'; exit 1; fi
qdisc_output='qdisc ingress ffff: parent ffff:fff1'
if ns_preflight ''; then echo 'Existing ingress accepted'; exit 1; fi
""")

    def test_lost_markers_recover_kernel_fingerprint_and_remove_redirects_first(self):
        shell(VALID + orphan_fixture() + ORPHAN_MOCK + """
ns_cleanup
[ ! -f "$NS_STATE/root-present" ] && [ ! -f "$NS_STATE/ingress-present" ]
[ ! -f "$NS_STATE/owner" ]
first=$(grep 'qdisc del' "$calls" | head -n 1)
[ "$first" = 'tc qdisc del dev br-lan ingress' ]
: > "$calls"; ns_cleanup
! grep -q 'qdisc del' "$calls"
""")

    def test_foreign_mixed_filters_prevent_orphan_deletion(self):
        shell(VALID + orphan_fixture() + ORPHAN_MOCK + """
echo 'filter protocol all pref 1 matchall chain 0 handle 0x1' >> "$NS_STATE/up"
if ns_cleanup; then exit 1; fi
[ -f "$NS_STATE/root-present" ] && [ -f "$NS_STATE/ingress-present" ]
! grep -q 'qdisc del' "$calls"
""")

    def test_cleanup_readback_failure_keeps_markers_and_can_retry(self):
        shell(VALID + orphan_fixture() + ORPHAN_MOCK + """
ignore_delete=1
if ns_cleanup; then exit 1; fi
[ -f "$NS_STATE/owner" ] && [ -f "$NS_STATE/ingress" ]
ignore_delete=0; ns_cleanup
[ ! -f "$NS_STATE/owner" ] && [ ! -f "$NS_STATE/root-present" ]
""")

    def test_partial_markers_are_rebuilt_before_cleanup(self):
        shell(VALID + orphan_fixture() + ORPHAN_MOCK + """
echo br-lan > "$NS_STATE/owner"
ns_cleanup
[ ! -f "$NS_STATE/root-present" ] && [ ! -f "$NS_STATE/ingress-present" ]
""")

    def test_legacy_classifier_rejects_unknown_protocol_chain_action_and_keys(self):
        shell(VALID + orphan_fixture() + """
cat "$NS_STATE/down" | ns_legacy_filters down
cat "$NS_STATE/up" | ns_legacy_filters up
for mutation in 's/ip_proto udp/ip_proto tcp/' 's/chain 0/chain 1/' 's/device \*/device other-ifb/' 's/src_mac/dst_mac/' 's/not_in_hw/in_hw/'; do
    if sed "$mutation" "$NS_STATE/up" | ns_legacy_filters up; then echo "accepted $mutation"; exit 1; fi
done
""")

    def test_shell_and_js_syntax(self):
        paths = [BASE / 'install.sh', BASE / 'package-manager.sh'] + list((ROOT / 'usr/libexec').glob('*')) + list((ROOT / 'usr/share/network-stability').glob('*.sh')) + list((ROOT / 'etc/init.d').glob('*'))
        for p in paths:
            subprocess.run([BASH, '-n', str(p)], check=True, capture_output=True)
        subprocess.run(['node', '--check', str(ROOT / 'www/luci-static/resources/view/network-stability/main.js')], check=True, capture_output=True)
        for p in ROOT.rglob('*.json'):
            json.loads(p.read_text(encoding='utf-8'))

    def test_install_archive_hashes_and_modes(self):
        blob = OUTPUT.read_bytes()
        header, payload = blob.split(b'\n__NST_PAYLOAD__\n', 1)
        self.assertIn(hashlib.sha256(payload).hexdigest().encode(), header)
        with tarfile.open(fileobj=io.BytesIO(gzip.decompress(payload))) as archive:
            names = archive.getnames()
            self.assertEqual(archive.extractfile('package-manager.sh').read(), (BASE / 'package-manager.sh').read_bytes().replace(b'\r\n', b'\n'))
            self.assertTrue(all(not x.startswith('/') and '..' not in x.split('/') for x in names))
            listing = archive.extractfile('files.list').read().decode().splitlines()
            checksums = archive.extractfile('files.sha256').read().decode().splitlines()
            self.assertEqual(len(listing), len(checksums))
            for line in checksums:
                digest, name = line.split('  ', 1)
                self.assertEqual(hashlib.sha256(archive.extractfile('root/' + name).read()).hexdigest(), digest)
                if name.startswith(('usr/libexec/', 'etc/init.d/')) or name.endswith('.sh'):
                    self.assertEqual(archive.getmember('root/' + name).mode, 0o755)
            self.assertNotIn(b'\r\n', archive.extractfile('root/usr/share/network-stability/engine.sh').read())
        result = subprocess.run([BASH, str(OUTPUT), '--list'], capture_output=True, encoding='utf-8', timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('root/www/luci-static/resources/view/network-stability/main.js', result.stdout)

    def test_corrupt_payload_is_rejected(self):
        with tempfile.TemporaryDirectory() as work:
            blob = bytearray(OUTPUT.read_bytes()); blob[-25] ^= 1
            p = Path(work) / 'broken.run'; p.write_bytes(blob)
            result = subprocess.run([BASH, str(p), '--list'], capture_output=True, encoding='utf-8', timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('校验失败', result.stderr)

    def test_packaged_dependencies_exist_in_target_firmware_feed(self):
        # Snapshot verified against the user's exact release/kernel repositories.
        # Check the shipped installer, not just its source: a stale artifact must fail.
        fixture = json.loads((BASE / 'tests/fixtures/openwrt-25.12.5-dependencies.json').read_text(encoding='utf-8'))
        payload = OUTPUT.read_bytes().split(b'\n__NST_PAYLOAD__\n', 1)[1]
        with tarfile.open(fileobj=io.BytesIO(gzip.decompress(payload))) as archive:
            installer = archive.extractfile('install.sh').read().decode()
            version = archive.extractfile('root/usr/share/network-stability/version').read().decode().strip()
        dependencies = re.search(r'^set -- (luci-base.*)$', installer, re.M).group(1).split()
        self.assertEqual(len(dependencies), len(set(dependencies)))
        self.assertEqual(set(dependencies), set(fixture['packages']))
        for name in dependencies:
            package = fixture['packages'][name]
            self.assertRegex(package['filename'], re.escape(name) + r'-\d.*\.apk$')
            if name.startswith('kmod-'):
                self.assertIn('/kmods/' + fixture['kernel'] + '/', package['repository'])
        makefile = (BASE / 'Makefile').read_text(encoding='utf-8')
        sdk_dependencies = re.search(r'^  DEPENDS:=(.*)$', makefile, re.M).group(1).split()
        self.assertEqual(set(dependencies), {name.removeprefix('+') for name in sdk_dependencies})
        self.assertEqual(version, VERSION)
        self.assertEqual(re.search(r'^PKG_VERSION:=(.*)$', makefile, re.M).group(1), VERSION)

    def test_address_ranges_and_injection(self):
        shell(VALID + """
ns_validate
for bad in '192.168.1.999' '01.2.3.4' '127.0.0.1' '224.0.0.1' '192.168.1.1;reboot' '$(reboot)' 'aa:bb:cc:dd:ee:ff;reboot' '01:00:00:00:00:00'; do
    if ns_ipv4 "$bad" || ns_mac "$bad"; then echo "accepted $bad"; exit 1; fi
done
targets='aa:bb:cc:dd:ee:02 192.168.1.100 aa:bb:cc:dd:ee:02'
if ns_validate 2>/dev/null; then exit 1; fi
targets='192.168.1.100'; delay_min=150; delay_max=50
if ns_validate 2>/dev/null; then exit 1; fi
delay_min=30; delay_max=100; pass_ports='53'
if ns_validate 2>/dev/null; then exit 1; fi
""")

    def test_schedule_boundaries_and_midnight(self):
        shell(VALID + """
schedule=1
ns_in_window 20:30; ns_in_window 21:00
if ns_in_window 20:29 || ns_in_window 22:00; then exit 1; fi
start_time=23:00; end_time=02:00
ns_in_window 23:00; ns_in_window 00:10; ns_in_window 01:59
if ns_in_window 02:00 || ns_in_window 22:59; then exit 1; fi
schedule=0; ns_in_window 05:00
""")

    def test_loaded_defaults_are_exported_using_real_uci_and_jshn_helpers(self):
        common = (ROOT / 'usr/share/network-stability/common.sh').read_text(encoding='utf-8')
        loader = common[common.index('ns_load() {'):common.index('ns_add_settings_json() {')].replace('. /lib/functions.sh', '')
        getter = (BASE / 'tests/fixtures/openwrt-config-get-25.12.sh').read_text(encoding='utf-8')
        jshn = (BASE / 'tests/fixtures/jshn.sh').read_text(encoding='utf-8')
        output = shell('set +u\n' + getter + '\n' + jshn + '\n' + loader + """
NO_EXPORT=1
config_load() { CONFIG_main_interface=br-lan; CONFIG_main_mode=mild; CONFIG_main_duration=0; }
ns_load
# Reproduce old status code: rereading without a default yields an empty string.
config_get raw main delay_min
[ -z "$raw" ]
[ "$delay_min" = 30 ]
json_init; ns_add_settings_json
json_get_keys exported
for name in $exported; do
    json_get_type setting_type "$name"; [ "$setting_type" != array ] || continue
    json_get_var setting "$name"
    printf '%s=%s\\n' "$name" "$setting"
done
""")
        values = dict(line.split('=', 1) for line in output.splitlines())
        expected = dict(re.findall(r"option (\w+) '([^']*)'", (ROOT / 'etc/config/network_stability').read_text(encoding='utf-8')))
        expected.update(mode='mild', duration='0')
        self.assertEqual(values, expected)

    def test_fixed_preset_repairs_unused_parameters_and_serializes_repaired_values(self):
        jshn = (BASE / 'tests/fixtures/jshn.sh').read_text(encoding='utf-8')
        shell('set +u\n' + jshn + '\n' + VALID + """
mode=mild; delay_min=''; delay_max=-1; period_min=9999; period_max=6; normal_percent=300
delay=321; jitter=bad; start_time=invalid; end_time=invalid
json_init; json_add_string delay_min '-1'
ns_validate
[ "$delay_min:$delay_max:$period_min:$period_max:$normal_percent" = 30:100:20:60:45 ]
[ "$delay" = 321 ]
# Production ns_save reconstructs this canonical object before persisting to UCI.
json_init; ns_add_settings_json
json_get_var value delay_min
[ "$value" = 30 ]
json_get_var value delay
[ "$value" = 321 ]
ns_choose
[ "$current_delay:$current_jitter:$current_loss" = 30:15:1 ]
""")

    def test_active_invalid_parameters_are_still_rejected(self):
        shell(VALID + """
mode=random; delay_min=-1
if ns_validate 2>/dev/null; then exit 1; fi
mode=custom; delay=-1
if ns_validate 2>/dev/null; then exit 1; fi
delay=80; schedule=1; start_time=invalid
if ns_validate 2>/dev/null; then exit 1; fi
""")

    def test_random_bounds_normal_periods(self):
        shell(VALID + """
normal_percent=100; ns_choose
[ "$current_phase" = normal ] && [ "$current_delay:$current_jitter:$current_loss" = 0:0:0 ]
normal_percent=0
for n in 1 2 3 4 5 6 7 8 9 10; do
    ns_choose
    [ "$current_phase" = active ]
    [ "$current_delay" -ge 30 ] && [ "$current_delay" -le 100 ]
    [ "$current_jitter" -ge 5 ] && [ "$current_jitter" -le 25 ]
    [ "$current_loss" -ge 0 ] && [ "$current_loss" -le 2 ]
done
""")

    def test_random_reader_failures_never_become_zero(self):
        shell(VALID + """
hexdump() { printf '%s' "$entropy_output"; return "$entropy_exit"; }
entropy_exit=0
for entropy_output in '' 'not-a-number' -1 65536 001; do
    if value=$(ns_random 0 99 2>/dev/null); then echo "Accepted invalid entropy: $value"; exit 1; fi
    [ -z "$value" ]
done
entropy_output=0; entropy_exit=1
if ns_random 0 99 >/dev/null 2>&1; then echo 'Reader failure ignored'; exit 1; fi
if ns_choose >/dev/null 2>&1; then echo 'Failed random selection ignored'; exit 1; fi
entropy_exit=0
[ "$(ns_random 0 99)" = 0 ]
[ "$(ns_random 20 20)" = 20 ]
""")

    def test_random_rejection_sampling_and_retry_limit(self):
        shell(VALID + """
echo 0 > "$NS_STATE/entropy_calls"
hexdump() {
    local count
    read -r count < "$NS_STATE/entropy_calls"
    echo $((count + 1)) > "$NS_STATE/entropy_calls"
    if [ "$count" = 0 ]; then echo 65535; else echo 99; fi
}
[ "$(ns_random 0 99)" = 99 ]
[ "$(cat "$NS_STATE/entropy_calls")" = 2 ]
hexdump() { echo 65535; }
if ns_random 0 99 >/dev/null 2>&1; then echo 'Rejection retry limit ignored'; exit 1; fi
""")

    def test_worker_random_reader_failure_restores_active_rules(self):
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() {
    echo "$running $applied $current_phase" >> "$NS_STATE/states"
    [ "$applied" != 1 ] || touch "$NS_STATE/fail_entropy"
}
ns_uptime() { cat "$NS_STATE/clock"; }
echo 0 > "$NS_STATE/clock"
sleep() { now=$(cat "$NS_STATE/clock"); echo $((now + $1)) > "$NS_STATE/clock"; }
hexdump() { [ ! -f "$NS_STATE/fail_entropy" ] || return 1; echo 0; }
mode=random; duration=0; normal_percent=0; period_min=5; period_max=5
(ns_worker)
grep -q '1 1 active' "$NS_STATE/states"
grep -q '0 0 stopped' "$NS_STATE/states"
[ ! -f "$NS_STATE/mockroot" ] && [ ! -f "$NS_STATE/mockingress" ]
[ ! -f "$NS_STATE/mockifb" ] && [ ! -f "$NS_STATE/worker.pid" ]
ns_read_logs | grep -q '读取随机数失败'
""")

    def test_mixed_targets_ipv6_exemptions_and_default_band(self):
        output = shell(VALID + MOCK + """
ns_choose; ns_attach
cat "$calls"
""")
        lines = output.splitlines()
        self.assertTrue(any('priomap ' + ' '.join(['0'] * 16) in x for x in lines))
        filters = [x for x in lines if 'filter add' in x]
        self.assertEqual(len(filters), 66)  # 3 address-family matches * (10 exemption + 1 test) * 2 directions
        for direction, key in [('1a90:', 'dst'), ('ffff:', 'src')]:
            relevant = [x for x in filters if f'parent {direction} ' in x]
            prefs = [x.split(' pref ')[1].split()[0] for x in relevant]
            self.assertEqual(len(prefs), len(set(prefs)))
            self.assertTrue(any(f'protocol ipv6 ' in x and f'{key}_mac aa:bb:cc:dd:ee:02' in x for x in relevant))
            self.assertFalse(any('protocol ipv6' in x and '192.168.1.100' in x for x in relevant))
            for port in ('53', '443'):
                for field in ('src_port', 'dst_port'):
                    self.assertTrue(any(f'{field} {port} ' in x for x in relevant))
            tests = [x for x in relevant if 'ip_flags nofrag' in x]
            self.assertEqual(len(tests), 3)
            self.assertTrue(all('ip_proto udp' in x for x in tests))

    def test_start_failure_and_stop_only_remove_owned_queues(self):
        shell(VALID + MOCK + """
ns_choose; fail_filter=1
if ns_attach 2>/dev/null; then exit 1; fi
ns_cleanup
[ ! -f "$NS_STATE/mockroot" ]
[ ! -f "$NS_STATE/owner" ]
: > "$calls"
ns_cleanup
if grep -q 'qdisc del' "$calls"; then exit 1; fi
# Another service has replaced the root queue: never remove its root.
echo br-lan > "$NS_STATE/owner"
tc() { echo "tc $*" >> "$calls"; if [ "$1 $2" = 'qdisc show' ]; then echo 'qdisc cake 8000: root'; fi; }
ns_cleanup
if grep -q 'qdisc del' "$calls"; then exit 1; fi
""")

    def test_read_acl_cannot_control_or_execute_shell(self):
        acl = json.loads((ROOT / 'usr/share/rpcd/acl.d/luci-app-network-stability.json').read_text(encoding='utf-8'))['luci-app-network-stability']
        self.assertEqual(set(acl['read']['file']), {'/usr/libexec/network-stability-status', '/usr/libexec/network-stability-logs'})
        self.assertEqual(set(acl['write']['file']), {'/usr/libexec/network-stability-control'})
        self.assertNotIn('/bin/sh', json.dumps(acl))

    def test_log_rotation_read_clear_and_dead_lock_recovery(self):
        shell("""
NS_LOG_LIMIT=32768
ns_log 信息 '启动测试'
if ns_error '测试错误' 2>/dev/null; then exit 1; fi
ns_read_logs | grep -q '测试错误'
# Fill across rotations; keep files bounded and show the latest entry.
message=$(head -c 4090 /dev/zero | tr '\\000' x)
for n in $(seq 1 20); do ns_log 信息 "$n $message"; done
[ "$(wc -c < "$NS_STATE/events.log")" -le 37000 ]
[ "$(wc -c < "$NS_STATE/events.previous.log")" -le 37000 ]
ns_read_logs | grep -q '20 xxx'
mkdir "$NS_STATE/log.lock"; echo 4194304 > "$NS_STATE/log.lock/pid"
ns_log 信息 '失效锁恢复成功'
ns_read_logs | grep -q '失效锁恢复成功'
ns_clear_logs
[ ! -f "$NS_STATE/events.previous.log" ]
ns_read_logs | grep -q '日志已手动清空'
if ns_read_logs | grep -q '启动测试'; then exit 1; fi
""")

    def test_tc_error_is_preserved_in_log(self):
        shell(VALID + MOCK + """
tc() { echo 'RTNETLINK answers: Invalid argument' >&2; return 2; }
if ns_tc qdisc add dev br-lan root; then exit 1; fi
ns_read_logs | grep -q 'RTNETLINK answers: Invalid argument'
ns_read_logs | grep -q 'tc qdisc add dev br-lan root'
""")

    def test_log_settings_validation(self):
        shell("""
log_interval=5; log_auto_clear=0; log_clear_time=04:00
ns_validate_log_settings
log_interval=0; if ns_validate_log_settings; then exit 1; fi
log_interval=61; if ns_validate_log_settings; then exit 1; fi
log_interval=1; log_auto_clear=2; if ns_validate_log_settings; then exit 1; fi
log_auto_clear=1; log_clear_time=24:00; if ns_validate_log_settings; then exit 1; fi
log_clear_time=23:59; ns_validate_log_settings
""")

    def test_preset_defaults_customization_and_validation(self):
        shell("""
ns_validate_presets
mode=mild; ns_choose; [ "$current_delay:$current_jitter:$current_loss" = 30:15:1 ]
mode=medium; ns_choose; [ "$current_delay:$current_jitter:$current_loss" = 90:45:3 ]
mode=severe; ns_choose; [ "$current_delay:$current_jitter:$current_loss" = 150:60:9 ]
mild_delay=37; mild_jitter=8; mild_loss=2; ns_validate_presets
mode=mild; ns_choose; [ "$current_delay:$current_jitter:$current_loss" = 37:8:2 ]
medium_loss=31; if ns_validate_presets; then exit 1; fi
medium_loss=3; severe_delay=''; if ns_validate_presets; then exit 1; fi
""")

    def test_burst_normal_first_cycles_and_saved_templates(self):
        shell("""
mode=burst; burst_level=medium; ns_validate_presets; ns_validate_trigger
ns_random() { [ "$1:$2" != 0:2 ] || exit 9; echo "$2"; }
medium_delay=97; medium_jitter=41; medium_loss=4
current_phase=waiting; ns_choose
[ "$current_phase:$current_delay:$current_jitter:$current_loss" = normal:0:0:0 ]
[ "$(ns_period)" = 120 ]
ns_choose
[ "$current_phase:$current_level:$current_delay:$current_jitter:$current_loss" = active:medium:97:41:4 ]
[ "$(ns_period)" = 30 ]
ns_choose
[ "$current_phase:$current_level:$current_delay:$current_jitter:$current_loss" = normal::0:0:0 ]
for round in 1 2 3 4 5; do
    ns_choose; [ "$current_phase:$current_level:$current_delay" = active:medium:97 ]
    ns_choose; [ "$current_phase:$current_delay" = normal:0 ]
done
burst_level=severe; ns_choose; [ "$current_phase:$current_level:$current_delay:$current_jitter:$current_loss" = active:severe:150:60:9 ]
ns_random() { return 1; }
if ns_period; then exit 1; fi
""")

    def test_trigger_validation_and_inactive_repair(self):
        shell("""
mode=burst; trigger_gap_min=5; trigger_gap_max=5; trigger_hold_min=5; trigger_hold_max=5
ns_validate_trigger
trigger_hold_min=0; if ns_validate_trigger; then exit 1; fi
trigger_hold_min=10; trigger_hold_max=5; if ns_validate_trigger; then exit 1; fi
trigger_hold_max=30; trigger_gap_min=120; trigger_gap_max=30; if ns_validate_trigger; then exit 1; fi
mode=mild; ns_validate_trigger
[ "$trigger_gap_min:$trigger_gap_max" = 30:120 ]
mode=mild; trigger_hold_min=bad; trigger_hold_max=0; ns_validate_trigger
[ "$trigger_hold_min:$trigger_hold_max" = 10:30 ]
burst_level=unknown; if ns_validate_trigger; then exit 1; fi
""")

    def test_burst_worker_timing_and_window_end_recovery(self):
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() {
    echo "$running $applied $current_phase $current_delay ${change_remaining:-0}" >> "$NS_STATE/states"
    [ "$running" != 1 ] || [ "$(cat "$NS_STATE/clock")" -lt 20 ] || exit 0
}
ns_uptime() { cat "$NS_STATE/clock"; }
ns_in_window() { [ "$(cat "$NS_STATE/clock")" -lt 15 ]; }
sleep() { local elapsed; elapsed=$(cat "$NS_STATE/clock"); echo $((elapsed + $1)) > "$NS_STATE/clock"; }
ns_random() { echo "$1"; }
echo 0 > "$NS_STATE/clock"
mode=burst; duration=0; trigger_gap_min=5; trigger_gap_max=5; trigger_hold_min=5; trigger_hold_max=5
ns_worker
grep -q '1 1 normal 0 5' "$NS_STATE/states"
grep -q '1 1 active 30 5' "$NS_STATE/states"
grep -q '1 0 waiting 0 0' "$NS_STATE/states"
[ ! -f "$NS_STATE/mockroot" ] && [ ! -f "$NS_STATE/mockifb" ]
ns_read_logs | grep -q '间歇触发：轻微模板'
ns_read_logs | grep -q '每日时段结束'
""")

    def test_weekly_validation_overlap_midnight_and_limits(self):
        shell("""
plan_type=weekly; weekly_slots='1|19:00|20:00|mild|continuous 1|20:00|21:00|medium|intermittent'
ns_validate_weekly
weekly_slots='7|23:00|01:00|mild|continuous 1|01:00|02:00|medium|intermittent'; ns_validate_weekly
weekly_slots='7|23:00|01:00|mild|continuous 1|00:30|02:00|medium|intermittent'
if ns_validate_weekly; then exit 1; fi
weekly_slots='5|23:00|01:00|mild|continuous 6|00:30|02:00|medium|intermittent'
if ns_validate_weekly; then exit 1; fi
for weekly_slots in '' '11|19:00|20:00|mild|continuous' '1|19:00|19:00|mild|continuous' '8|19:00|20:00|mild|continuous' '1|24:00|01:00|mild|continuous' '1|19:00|20:00|oops|continuous' '1|19:00|20:00|mild|bad'; do
    if ns_validate_weekly; then exit 1; fi
done
weekly_slots=''; for i in $(seq 1 33); do weekly_slots="$weekly_slots 1|19:00|20:00|mild|continuous"; done
if ns_validate_weekly; then exit 1; fi
plan_type=daily; weekly_slots=''; ns_validate_weekly
""")

    def test_weekly_selection_weekdays_sunday_and_boundaries(self):
        shell("""
plan_type=weekly; weekly_slots='12345|19:00|19:30|mild|continuous 12345|19:30|20:00|medium|intermittent 7|23:00|01:00|severe|continuous'
ns_validate_weekly
if ns_select_window '6 19:15:00'; then exit 1; fi
ns_select_window '1 19:00:00'; [ "$selected_slot_id:$mode:$segment_remaining" = 1:1:mild:1800 ]
ns_select_window '5 19:29:59'; [ "$mode:$segment_remaining" = mild:1 ]
ns_select_window '5 19:30:00'; [ "$selected_slot_id:$mode:$burst_level:$segment_remaining" = 2:5:burst:medium:1800 ]
if ns_select_window '5 20:00:00'; then exit 1; fi
ns_select_window '7 23:30:00'; [ "$selected_slot_id:$mode:$segment_remaining" = 3:7:severe:5400 ]
ns_select_window '1 00:30:00'; [ "$selected_slot_id:$mode:$segment_remaining" = 3:7:severe:1800 ]
if ns_select_window '1 01:00:00'; then exit 1; fi
""")

    def test_next_slot_uses_weekday_and_wraps_week(self):
        shell("""
rows='12345|08:00|23:59|mild|intermittent 67|23:59|07:59|medium|continuous'
[ "$(ns_next_slot "$rows" '6 23:01:23')" = '6 23:59 medium continuous 3457' ]
[ "$(ns_next_slot '1|19:00|20:00|severe|continuous' '7 23:30:00')" = '1 19:00 severe continuous 70200' ]
[ "$(ns_next_slot '7|23:00|01:00|mild|continuous' '1 01:00:00')" = '7 23:00 mild continuous 597600' ]
""")

    def test_weekly_worker_switches_without_rebuilding_filters_and_recovers(self):
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() {
    echo "$running $applied $current_phase $mode $current_delay ${selected_slot_id:-}" >> "$NS_STATE/states"
    [ "$running" != 1 ] || [ "$(cat "$NS_STATE/clock")" -lt 220 ] || exit 0
}
ns_uptime() { cat "$NS_STATE/clock"; }
sleep() { local elapsed; elapsed=$(cat "$NS_STATE/clock"); echo $((elapsed + $1)) > "$NS_STATE/clock"; }
date() {
    if [ "$1" = '+%u %H:%M:%S' ]; then
        local seconds; seconds=$(($(cat "$NS_STATE/clock") + 68390))
        printf '1 %02d:%02d:%02d\\n' $((seconds / 3600)) $((seconds / 60 % 60)) $((seconds % 60))
    else command date "$@"; fi
}
ns_random() { echo "$1"; }
echo 0 > "$NS_STATE/clock"
plan_type=weekly; duration=0; weekly_slots='1|19:00|19:01|mild|continuous 1|19:01|19:02|medium|intermittent 1|19:02|19:03|severe|continuous'
trigger_gap_min=15; trigger_gap_max=15; trigger_hold_min=15; trigger_hold_max=15
ns_worker
grep -q '1 1 active mild 30 1:1' "$NS_STATE/states"
grep -q '1 1 normal burst 0 2:1' "$NS_STATE/states"
grep -q '1 1 active burst 90 2:1' "$NS_STATE/states"
grep -q '1 1 active severe 150 3:1' "$NS_STATE/states"
grep -q '1 0 waiting severe 0 ' "$NS_STATE/states"
[ "$(grep -c 'tc qdisc add dev br-lan root handle' "$calls")" = 1 ]
[ ! -f "$NS_STATE/mockroot" ] && [ ! -f "$NS_STATE/mockifb" ]
ns_read_logs | grep -q '时段切换：'
""")

    def test_scheduled_clear_once_per_day_and_when_stopped(self):
        shell("""
ns_load() { log_interval=5; log_auto_clear=1; log_clear_time=04:00; }
fake_stamp='2026-10-13 03:59'
date() { if [ "$1" = '+%Y-%m-%d %H:%M' ]; then echo "$fake_stamp"; else command date "$@"; fi; }
ns_log 信息 KEEP_UNTIL_DUE
ns_log_maintenance
ns_read_logs | grep -q KEEP_UNTIL_DUE
fake_stamp='2026-10-13 04:00'
ns_log_maintenance
ns_read_logs | grep -q '日志已按每日设置自动清空'
! ns_read_logs | grep -q KEEP_UNTIL_DUE
ns_log 信息 AFTER_FIRST_CLEAR
ns_log_maintenance
ns_read_logs | grep -q AFTER_FIRST_CLEAR
fake_stamp='2026-10-14 04:00'
ns_log_maintenance
! ns_read_logs | grep -q AFTER_FIRST_CLEAR
[ -f "$NS_STATE/log-clear-id" ]
""")

    def test_summary_interval_deltas_and_no_false_stopped_heartbeat(self):
        shell("""
ns_load() { log_interval=5; log_auto_clear=0; log_clear_time=04:00; }
json_load() { return 0; }
json_get_values() { printf -v "$1" '%s' 'aa:bb:cc:dd:ee:02 aa:bb:cc:dd:ee:04'; }
json_get_var() {
    local value=0
    case "$2" in pid) value=333;; interface) value=br-lan;; upload|applied) value=1;; phase) value=active;; delay) value=60;; jitter) value=15;; loss) value=1;; start_time) value=00:00;; end_time) value=23:59;; esac
    printf -v "$1" '%s' "$value"
}
ns_alive() { [ "$alive" = 1 ]; }
fake_elapsed=100; alive=1; received=10
ns_uptime() { echo "$fake_elapsed"; }
ns_target_counters() { printf 'down aa:bb:cc:dd:ee:02 %s\\nup aa:bb:cc:dd:ee:02 20\\n' "$received"; }
ns_counters() { echo '100 10 0'; }
echo state > "$NS_STATE/status.json"; echo 333 > "$NS_STATE/worker.pid"
ns_log_maintenance
ns_read_logs | grep -q '接收新增 10 包、发送新增 20 包'
ns_read_logs | grep -q 'aa:bb:cc:dd:ee:04，接收新增 0 包、发送新增 0 包'
before=$(wc -l < "$NS_STATE/events.log")
fake_elapsed=200; received=12; ns_log_maintenance
[ "$before" = "$(wc -l < "$NS_STATE/events.log")" ]
fake_elapsed=400; ns_log_maintenance
ns_read_logs | grep -q '接收新增 2 包、发送新增 0 包'
before=$(wc -l < "$NS_STATE/events.log")
fake_elapsed=800; alive=0; ns_log_maintenance
[ "$before" = "$(wc -l < "$NS_STATE/events.log")" ]
""")

    def test_device_inventory_merges_dhcp_and_lan_neighbours(self):
        code = (ROOT / 'usr/share/network-stability/devices.sh').read_text(encoding='utf-8')
        output = shell(code + """
date() { echo 1000; }
ns_device_rows() {
printf '%s\\n' \\
'bridge|br-lan' \\
'own|aa:bb:cc:dd:ee:10' \\
'lease|AA:BB:CC:DD:EE:02|192.168.1.100|测试手机|2000' \\
'lease|aa:bb:cc:dd:ee:02|192.168.1.100|测试手机|2000' \\
'lease|aa:bb:cc:dd:ee:06|192.168.1.106|过期设备|900' \\
'lease|aa:bb:cc:dd:ee:10|192.168.1.1|路由器|2000' \\
'lease|aa:bb:cc:dd:ee:12|999.1.1.1|错误地址|2000' \\
'neigh|aa:bb:cc:dd:ee:02|192.168.1.110|br-lan|REACHABLE' \\
'neigh|aa:bb:cc:dd:ee:02|fe80::2|br-lan|STALE' \\
'neigh|aa:bb:cc:dd:ee:04|fe80::4|br-lan|REACHABLE' \\
'neigh|aa:bb:cc:dd:ee:04|192.168.1.104|br-lan|STALE' \\
'neigh|aa:bb:cc:dd:ee:06|192.168.1.106|br-lan|FAILED' \\
'neigh|aa:bb:cc:dd:ee:08|192.168.2.1|eth-wan|REACHABLE' \\
'neigh|01:00:00:00:00:01|192.168.1.120|br-lan|REACHABLE' | tr '|' '\\t'
}
ns_device_inventory
""")
        devices = {row[0]: row for row in (line.split('\t') for line in output.splitlines())}
        self.assertEqual(set(devices), {'aa:bb:cc:dd:ee:02', 'aa:bb:cc:dd:ee:04'})
        phone = devices['aa:bb:cc:dd:ee:02']
        self.assertEqual(phone[1:5], ['192.168.1.100', '测试手机', 'br-lan', 'reachable'])
        self.assertEqual(set(phone[5].split()), {'192.168.1.100', '192.168.1.110', 'fe80::2'})
        static = devices['aa:bb:cc:dd:ee:04']
        self.assertEqual(static[1], '192.168.1.104')
        self.assertEqual(static[4], 'reachable')

    def test_device_neighbour_parser_skips_unresolved_entries(self):
        code = (ROOT / 'usr/share/network-stability/devices.sh').read_text(encoding='utf-8')
        output = shell(code + """
NS_LEASE_FILE="$NS_STATE/leases"; : > "$NS_LEASE_FILE"
ip() {
    case "$1" in
    -4) printf '%s\\n' '192.168.1.104 dev br-lan lladdr aa:bb:cc:dd:ee:04 STALE' '192.168.1.105 dev br-lan INCOMPLETE';;
    -6) printf '%s\\n' 'fe80::4 dev br-lan lladdr aa:bb:cc:dd:ee:04 router REACHABLE';;
    esac
}
ns_device_rows | grep '^neigh'
""")
        rows = [line.split('\t') for line in output.splitlines()]
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0], ['neigh', 'aa:bb:cc:dd:ee:04', '192.168.1.104', 'br-lan', 'STALE'])
        self.assertEqual(rows[1], ['neigh', 'aa:bb:cc:dd:ee:04', 'fe80::4', 'br-lan', 'REACHABLE'])

    def test_worker_timer_expiry_and_cleanup(self):
        # Exercise the real worker loop and EXIT trap with a virtual monotonic clock.
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() { echo "$running $applied $current_phase" >> "$NS_STATE/states"; }
ns_uptime() { cat "$NS_STATE/clock"; }
echo 0 > "$NS_STATE/clock"
duration=1; mode=custom; upload=1
sleep() { now=$(cat "$NS_STATE/clock"); echo $((now + $1)) > "$NS_STATE/clock"; }
# Subshell runs the production EXIT cleanup without terminating this assertion scope.
(ns_worker)
[ ! -f "$NS_STATE/mockroot" ]
[ ! -f "$NS_STATE/mockingress" ]
[ ! -f "$NS_STATE/mockifb" ]
[ ! -f "$NS_STATE/worker.pid" ]
grep -q '1 1 active' "$NS_STATE/states"
grep -q '0 0 stopped' "$NS_STATE/states"
""")

    def test_worker_setup_failure_rolls_back(self):
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() { echo "$running $applied $current_phase" >> "$NS_STATE/states"; }
ns_uptime() { echo 0; }
fail_filter=1
(ns_worker)
[ ! -f "$NS_STATE/mockroot" ]
[ ! -f "$NS_STATE/owner" ]
[ ! -f "$NS_STATE/worker.pid" ]
grep -q '0 0 stopped' "$NS_STATE/states"
""")

    def test_daily_schedule_recovers_and_starts_next_day(self):
        # Use virtual time: verify full windows and next-day application at duration=0.
        shell(VALID + MOCK + """
ns_load() { :; }
ns_state() {
    echo "$running $applied $current_phase" >> "$NS_STATE/states"
    if [ "$running" = 1 ] && [ "$(cat "$NS_STATE/clock")" -ge 180 ]; then exit 0; fi
}
ns_uptime() { cat "$NS_STATE/clock"; }
echo 0 > "$NS_STATE/clock"
duration=0; mode=custom; schedule=1; upload=0
ns_in_window() {
    now=$(cat "$NS_STATE/clock")
    [ "$now" -lt 60 ] || { [ "$now" -ge 120 ] && [ "$now" -lt 180 ]; }
}
sleep() {
    now=$(cat "$NS_STATE/clock"); echo $((now + $1)) > "$NS_STATE/clock"
}
(ns_worker)
[ "$(grep -c 'qdisc add dev br-lan root handle 1a90:' "$calls")" -eq 2 ]
[ "$(grep -c 'qdisc del dev br-lan root handle 1a90:' "$calls")" -eq 2 ]
grep -q '1 0 waiting' "$NS_STATE/states"
[ ! -f "$NS_STATE/mockroot" ]
""")

if __name__ == '__main__':
    unittest.main(verbosity=2)
