#!/usr/bin/env python3
"""Run the installed update_resources.sh download helpers (HP_RESFIX11/13) in BusyBox.

The helper block is taken from the layer's update_resources.sh diff and run with
a fake wget (no curl on PATH), covering: direct success, partial and empty
downloads rejected, raw.githubusercontent.com tried through gh-proxy first and
then the jsDelivr mirrors when gh-proxy fails (RESFIX13), proxy variables
stripped for direct requests, and hp_fetch_stdout. When the host has wget, a
truncated loopback HTTP response must be rejected as well.
"""
import os, shutil, subprocess, sys, tempfile, threading, http.server
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer  # noqa: E402

block = hp_layer.added('/etc/homeproxy/scripts/update_resources.sh', 'hp_proxy_ports() {', 'hp_fetch_stdout() {')
tail = hp_layer.diff('/etc/homeproxy/scripts/update_resources.sh')
assert block.count('hp_fetch() {') == 1 and 'HP_FETCH_WGET' in block
# complete hp_fetch_stdout (block stops at its first line)
plus = [l[1:] for l in tail.splitlines() if l.startswith('+')]
i = plus.index('hp_fetch_stdout() {')
j = plus.index('}', i)
block = block.rsplit('hp_fetch_stdout() {', 1)[0] + '\n'.join(plus[i:j + 1]) + '\n'

BB = shutil.which('busybox')
assert BB, 'busybox is required'

FAKE_WGET = r'''#!/bin/sh
# args: -q --timeout=8 --tries=1 [--header=..] -O out url
while [ "$#" -gt 0 ]; do case "$1" in -O) out=$2; shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac; done
via=direct; [ -n "${http_proxy:-}${https_proxy:-}" ] && via=proxy
echo "$via $url" >> "$FAKE_LOG"
case "$FAKE_CASE" in
  success) printf complete > "$out"; exit 0 ;;
  partial) printf partial > "$out"; exit 4 ;;
  empty) : > "$out"; exit 0 ;;
  proxy_only) [ "$via" = proxy ] || exit 4; printf complete > "$out"; exit 0 ;;
  mirror_only) case "$url" in https://gcore.jsdelivr.net/*) printf mirror > "$out"; exit 0 ;; esac; exit 4 ;;
esac
exit 99
'''


def env_for(d, case):
    return {'PATH': str(d / 'bin'), 'FAKE_LOG': str(d / 'log'), 'FAKE_CASE': case,
            'HP_FETCH_WGET': str(d / 'bin' / 'wget'), 'RUN_DIR': str(d),
            'http_proxy': 'http://ignored', 'https_proxy': 'http://ignored'}


def run(d, case, call):
    (d / 'log').write_text('')
    out = d / 'out'
    out.unlink(missing_ok=True)
    script = block + f'\nOUT="{out}"\n{call}\n'
    r = subprocess.run([str(d / 'bin' / 'ash'), '-c', script], env=env_for(d, case),
                       capture_output=True, text=True, timeout=60)
    return r, (out.read_text() if out.exists() else None), (d / 'log').read_text().splitlines()


with tempfile.TemporaryDirectory(prefix='hp-fetch-test-') as tmp:
    d = Path(tmp)
    (d / 'bin').mkdir()
    for a in subprocess.run([BB, '--list'], capture_output=True, text=True, check=True).stdout.split():
        if a not in ('wget', 'curl'):
            os.symlink(BB, d / 'bin' / a)
    (d / 'bin' / 'uci').write_text('#!/bin/sh\nexit 1\n')
    (d / 'bin' / 'wget').write_text(FAKE_WGET)
    for f in ('uci', 'wget'):
        (d / 'bin' / f).chmod(0o755)

    r, data, log = run(d, 'success', 'hp_fetch https://example.invalid/data "$OUT" -q')
    assert r.returncode == 0 and data == 'complete', (r.stderr, data)
    assert any(l.startswith('direct ') for l in log)
    print('PASS direct download accepted')

    for case in ('partial', 'empty'):
        r, data, log = run(d, case, 'hp_fetch https://example.invalid/data "$OUT" -q')
        assert r.returncode == 1 and data is None, (case, r.returncode, data)
    print('PASS partial and empty downloads rejected, output removed')

    r, data, log = run(d, 'proxy_only', 'hp_fetch https://example.invalid/data "$OUT" -q')
    assert r.returncode == 0 and data == 'complete', (r.stderr, data)
    print('PASS proxy path used when direct fails; direct requests carry no proxy variables')

    url = 'https://raw.githubusercontent.com/o/r/main/list.txt'
    r, data, log = run(d, 'mirror_only', f'hp_fetch {url} "$OUT" -q')
    assert r.returncode == 0 and data == 'mirror', (r.stderr, data, log)
    first = log[0].split(' ', 1)[1]
    assert first.startswith('https://gh-proxy.'), log
    assert any('gcore.jsdelivr.net/gh/o/r@main/list.txt' in l for l in log)
    print('PASS raw.githubusercontent.com: gh-proxy first, jsDelivr mirrors after gh-proxy fails (RESFIX13)')

    r, data, log = run(d, 'success', 'hp_fetch_stdout https://example.invalid/api -q > "$OUT"')
    assert r.returncode == 0 and data == 'complete', (r.stderr, data)
    print('PASS hp_fetch_stdout')

    real = shutil.which('wget')
    if real:
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = b'partial' if self.path == '/truncated' else b'complete'
                self.send_response(200)
                self.send_header('Content-Length', str(100 if self.path == '/truncated' else len(body)))
                self.end_headers(); self.wfile.write(body); self.close_connection = True

            def log_message(self, *a):
                pass
        srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
        th = threading.Thread(target=srv.serve_forever, daemon=True); th.start()
        try:
            os.unlink(d / 'bin' / 'wget'); os.symlink(real, d / 'bin' / 'wget')
            for path, ok in (('truncated', False), ('complete', True)):
                r, data, _ = run(d, '', f'hp_fetch http://127.0.0.1:{srv.server_port}/{path} "$OUT" -q')
                assert (r.returncode == 0) == ok and data == ('complete' if ok else None), (path, r.returncode, data)
            print('PASS host wget: truncated loopback response rejected, complete response accepted')
        finally:
            srv.shutdown(); srv.server_close(); th.join(timeout=3)
