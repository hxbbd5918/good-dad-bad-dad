"""Local-only package relay for disposable QEMU guests; not a router installer."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path, PurePosixPath
import threading
import urllib.parse
import urllib.request

BASE = Path(__file__).resolve().parents[1]
CACHE = BASE / 'tests/runtime/package-cache'
lock = threading.Lock()

class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def do_GET(self):
        # QEMU's chardev guestfwd keeps one local stream for sequential requests.
        self.close_connection = False
        path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
        parts = PurePosixPath(path).parts
        if '..' in parts:
            self.send_error(400); return
        if path == '/artifact/network-stability.run':
            from build import OUTPUT
            data = OUTPUT.read_bytes()
        elif path.startswith('/test/') and parts[-1] in {
            'test_router_roundtrip.sh', 'test_router_service.sh', 'test_router_modes.sh', 'test_router_installer.sh', 'test_router_random.sh', 'test_router_plan.sh'
        }:
            data = (BASE / 'tests' / parts[-1]).read_bytes()
        elif path.startswith(('/releases/25.12.5/', '/releases/24.10.5/')) and (
            path.endswith(('.apk', '.ipk', 'packages.adb', 'Packages.gz', 'Packages.sig'))
        ):
            cache = CACHE.joinpath(*parts[1:])
            try:
                with lock:
                    if not cache.exists():
                        data = urllib.request.urlopen(
                            'https://downloads.openwrt.org' + urllib.parse.quote(path, safe='/~'),
                            timeout=45).read()
                        cache.parent.mkdir(parents=True, exist_ok=True)
                        cache.write_bytes(data)
                    data = cache.read_bytes()
            except Exception as error:
                print('PACKAGE ERROR', path, str(error), flush=True)
                self.send_error(502); return
        else:
            self.send_error(404); return
        self.send_response(200)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Connection', 'keep-alive')
        self.end_headers()
        self.wfile.write(data)

if __name__ == '__main__':
    import sys
    sys.path.insert(0, str(BASE))
    print('QEMU package relay: 127.0.0.1:8766, official release packages only', flush=True)
    ThreadingHTTPServer(('127.0.0.1', 8766), Handler).serve_forever()
