"""Check packet RTT and loss inside an already booted disposable OpenWrt VM."""
import datetime
import os
from pathlib import Path
import re
import subprocess
import sys

base = Path(__file__).resolve().parent
script = (base / 'test_router_packets.sh').read_text(encoding='utf-8')
transfer = base / 'runtime/packets.txt'
transfer.parent.mkdir(parents=True, exist_ok=True)
transfer.write_text("cat > /tmp/test-packets.sh <<'NST_PACKET_EOF'\n" + script +
                    "\nNST_PACKET_EOF\nsh /tmp/test-packets.sh\n", encoding='utf-8')
env = dict(os.environ, PYTHONUTF8='1')
result = subprocess.run([sys.executable, str(base / 'vm_console.py'), '--file', str(transfer), '--timeout', '90'],
                        capture_output=True, encoding='utf-8', env=env, timeout=100)
(base / 'runtime/packets-result.txt').write_text(result.stdout + result.stderr, encoding='utf-8')
if result.returncode:
    raise SystemExit(result.stdout + result.stderr)
output = result.stdout.replace('\r', '')
for label, minimum, maximum in [('IPV4_SELECTED', .85, 2.0), ('IPV6_SELECTED', .85, 2.0), ('IPV4_SECOND_TARGET', .85, 2.0), ('IPV4_UNSELECTED', 0, .5),
                                ('IPV4_EXEMPT', 0, .5), ('STOPPED', 0, .5)]:
    match = re.search(r'\nPACKET_TEST_' + label + r'\n(.*?)(?=\nPACKET_TEST_|\nroot@|\Z)', output, re.S)
    assert match, label
    stamps = re.findall(r'[<>] (\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}\.\d+)', match[1])
    assert len(stamps) == 2, f'{label}: expected a send and actual echoed reply: {match[1]}'
    start, end = (datetime.datetime.strptime(value, '%Y/%m/%d %H:%M:%S.%f') for value in stamps)
    elapsed = (end - start).total_seconds()
    assert minimum <= elapsed <= maximum, f'{label}: unexpected RTT {elapsed}'
    print(f'{label}: UDP echo RTT {elapsed:.6f} seconds PASS')
sections = {}
for label in ['FIRST_TARGET_COUNTS', 'SECOND_TARGET_COUNTS']:
    section = output.split('\nPACKET_TEST_' + label + '\n', 1)[1].split('\nPACKET_TEST_', 1)[0]
    sections[label] = {(direction, target): int(count) for direction, target, count in re.findall(r'(down|up) (aa:bb:cc:dd:ee:\d+) (\d+)', section)}
first, second = sections.values()
for direction in ['down', 'up']:
    assert first.get((direction, 'aa:bb:cc:dd:ee:02'), 0) > 0
    assert first.get((direction, 'aa:bb:cc:dd:ee:04'), 0) == 0
    assert second[(direction, 'aa:bb:cc:dd:ee:02')] == first[(direction, 'aa:bb:cc:dd:ee:02')]
    assert second[(direction, 'aa:bb:cc:dd:ee:04')] > 0
print('PER_DEVICE: separate IPv4/IPv6 MAC counters and exemption PASS')
loss_section = output.split('\nPACKET_TEST_LOSS_COUNTERS\n', 1)[1].split('\nPACKET_TEST_STOPPED\n', 1)[0]
sent, dropped = map(int, re.search(r'Sent \d+ bytes (\d+) pkt \(dropped (\d+)', loss_section).groups())
assert sent > 0 and dropped > 0 and sent + dropped >= 100, (sent, dropped)
print(f'LOSS: real IFB packets sent={sent}, dropped={dropped} PASS')
