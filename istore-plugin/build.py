"""Build a deterministic .run supported by iStore manual upload, on any OS."""
from pathlib import Path
import gzip
import hashlib
import io
import json
import tarfile

BASE = Path(__file__).resolve().parent
VERSION = "1.3.2"
OUTPUT = BASE / "dist" / f"好爸爸坏爸爸-{VERSION}.run"

def content(path):
    return path.read_bytes().replace(b"\r\n", b"\n")

def executable(name):
    return name.startswith(("etc/init.d/", "usr/libexec/")) or name.endswith(".sh")

def build():
    files = {p.relative_to(BASE / "root").as_posix(): content(p)
             for p in sorted((BASE / "root").rglob("*")) if p.is_file()}
    files["usr/share/network-stability/version"] = (VERSION + "\n").encode()
    manifest = "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in sorted(files.items()))
    files["usr/share/network-stability/manifest.sha256"] = manifest.encode()
    names = "".join(name + "\n" for name in sorted(files)).encode()
    checksums = "".join(f"{hashlib.sha256(data).hexdigest()}  {name}\n" for name, data in sorted(files.items())).encode()
    entries = {"root/" + name: data for name, data in files.items()}
    entries.update({"install.sh": content(BASE / "install.sh"), "package-manager.sh": content(BASE / "package-manager.sh"), "files.list": names, "files.sha256": checksums,
                    "LICENSE": content(BASE / "LICENSE")})
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for name, data in sorted(entries.items()):
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o755 if executable(name.removeprefix("root/")) else 0o644
            info.mtime = 0
            archive.addfile(info, io.BytesIO(data))
    payload = gzip.compress(buffer.getvalue(), compresslevel=9, mtime=0)
    digest = hashlib.sha256(payload).hexdigest()
    header = f'''#!/bin/sh
# 好爸爸坏爸爸 {VERSION} — iStore 手动安装包
set -eu
umask 077
PAYLOAD_SHA256='{digest}'
line=$(awk '/^__NST_PAYLOAD__$/ {{ print NR + 1; exit }}' "$0")
[ -n "$line" ] || {{ echo '安装包格式错误。' >&2; exit 1; }}
work=$(mktemp -d /tmp/nst-installer.XXXXXX)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' INT TERM
tail -n +"$line" "$0" > "$work/payload.tar.gz"
printf '%s  %s\\n' "$PAYLOAD_SHA256" "$work/payload.tar.gz" | sha256sum -c - >/dev/null || {{ echo '安装包校验失败。' >&2; exit 1; }}
case "${{1:-}}" in
    --list) tar -tzf "$work/payload.tar.gz"; exit 0;;
    --extract) [ "$#" = 2 ] || exit 1; mkdir -p "$2"; tar -xzf "$work/payload.tar.gz" -C "$2"; exit 0;;
    --uninstall) /usr/libexec/network-stability-uninstall; exit $?;;
    '') ;;
    *) echo '无效参数。' >&2; exit 1;;
esac
tar -xzf "$work/payload.tar.gz" -C "$work"
sh "$work/install.sh" "$work"
exit $?
__NST_PAYLOAD__
'''.encode("utf-8")
    OUTPUT.parent.mkdir(exist_ok=True)
    OUTPUT.write_bytes(header + payload)
    checksum = hashlib.sha256(OUTPUT.read_bytes()).hexdigest()
    (OUTPUT.parent / "SHA256SUMS").write_text(f"{checksum}  {OUTPUT.name}\n", encoding="utf-8")
    (OUTPUT.parent / "构建信息.json").write_text(json.dumps({"name": "好爸爸坏爸爸", "version": VERSION,
        "format": "iStore .run", "target": "iStoreOS/OpenWrt (auto-detect APK/OPKG)", "architecture": "shell/js, no native binary",
        "bytes": OUTPUT.stat().st_size, "sha256": checksum}, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"{OUTPUT}\n{OUTPUT.stat().st_size:,} bytes\nSHA256 {checksum}")

if __name__ == "__main__":
    build()
