"""Talk to an isolated local OpenWrt QEMU serial console (no router access)."""
import argparse
from pathlib import Path
import re
import socket
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument('--file')
parser.add_argument('--command')
parser.add_argument('--boot', action='store_true')
parser.add_argument('--timeout', type=int, default=90)
parser.add_argument('--port', type=int, default=58901)
args = parser.parse_args()
text = Path(args.file).read_text(encoding='utf-8') if args.file else args.command
buffer = b''
deadline = time.monotonic() + args.timeout
with socket.create_connection(('127.0.0.1', args.port), timeout=5) as connection:
    connection.settimeout(1)
    connection.sendall(b'\r')
    ready = False
    while time.monotonic() < deadline:
        try: data = connection.recv(65536)
        except socket.timeout:
            if args.boot: connection.sendall(b'\r')
            continue
        if not data: break
        buffer += data
        if b'root@OpenWrt:' in buffer or b'NST-VM# ' in buffer:
            ready = True; break
    if not ready:
        raise SystemExit('VM console did not become ready: ' + buffer[-3000:].decode(errors='replace'))
    if text:
        token = 'NST_DONE_' + uuid.uuid4().hex
        script = text.rstrip() + '\nprintf "\\n' + token + ':%s\\n" "$?"\n'
        connection.sendall(script.replace('\n', '\r').encode())
        buffer = b''
        while time.monotonic() < deadline:
            try: data = connection.recv(65536)
            except socket.timeout: continue
            if not data: break
            buffer += data
            if re.search(rb'\n' + token.encode() + rb':\d+\r?\n', buffer): break
        else: raise SystemExit('VM command timed out: ' + buffer[-4000:].decode(errors='replace'))
output = buffer.decode('utf-8', errors='replace')
output = re.sub(r'\x1b\[[0-9;?]*[A-Za-z]', '', output)
print(output[-18000:])
if text:
    completed = re.search(r'\n' + token + r':(\d+)\r?\n', output)
    if completed:
        raise SystemExit(int(completed.group(1)))
