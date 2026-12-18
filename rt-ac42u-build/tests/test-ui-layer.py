#!/usr/bin/env python3
"""Self-contained checks of custom/homeproxy-ui-layer.sh and tools/hp-layer-pack.py.

1. The embedded manifest, payloads and diffs are consistent (every sha256 in
   the manifest matches its payload; no orphan blocks).
2. Seed payloads equal the repository defaults they duplicate.
3. The real file engine, run by BusyBox ash on synthetic pristine/target trees
   packed by the real tool: exact reproduction (content and mode), idempotent
   re-run, repair of a damaged file, fail-closed on an unknown upstream file
   without touching anything, and `off` restoring the pristine tree.
"""
import hashlib, os, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer  # noqa: E402

ROOT = hp_layer.ROOT
TOOL = ROOT / 'tools' / 'hp-layer-pack.py'

# 1. manifest consistency
rows = hp_layer.manifest()
s = hp_layer.text()
kinds = {}
for kind, mode, path, a, b in rows:
    kinds[kind] = kinds.get(kind, 0) + 1
    if kind == 'new':
        assert hashlib.sha256(hp_layer.payload(path).encode()).hexdigest() == b, path
    elif kind == 'seed':
        hp_layer.payload(path)
    elif kind == 'patch':
        assert len(a) == 64 and len(b) == 64, path
        hp_layer.diff(path)
    elif kind == 'link':
        assert a.startswith('../'), path
    else:
        raise AssertionError(f'unknown manifest kind {kind}')
assert s.count("hp_put /") == kinds.get('new', 0) + kinds.get('seed', 0)
assert s.count("hp_diff /") == kinds.get('patch', 0)
print('PASS manifest:', ', '.join(f'{k}={v}' for k, v in sorted(kinds.items())))

# 2. seeds equal the repository defaults
lists = ROOT / 'custom' / 'homeproxy-default-lists'
for kind, mode, path, a, b in rows:
    if kind != 'seed':
        continue
    name = path.rsplit('/', 1)[1]
    src = ROOT / 'custom' / 'homeproxy-default-app-rules' if name == 'default-app-rules.uci' else lists / name
    assert hp_layer.payload(path) == src.read_text(encoding='utf-8'), f'{path} differs from {src}'
print('PASS seed payloads equal custom/homeproxy-default-lists and custom/homeproxy-default-app-rules')

# 3. engine on synthetic trees
if not shutil.which('busybox') or not shutil.which('diff'):
    print('SKIP engine test: busybox and diff are required'); sys.exit(0)


def write(p, data, mode=0o644):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(data, encoding='utf-8')
    os.chmod(p, mode)


def snapshot(root, skip=()):
    out = {}
    for p in sorted(Path(root).rglob('*')):
        rel = str(p.relative_to(root))
        if any(rel.startswith(x) for x in skip) or (p.is_dir() and not p.is_symlink()):
            continue
        if p.is_symlink():
            out[rel] = ('link', os.readlink(p))
        else:
            out[rel] = ('file', p.read_bytes(), stat.S_IMODE(p.stat().st_mode))
    return out


def run(layer, root, cmd='install'):
    bb = shutil.which('busybox')
    with tempfile.TemporaryDirectory() as t:
        b = Path(t, 'bin'); b.mkdir()
        for a in subprocess.run([bb, '--list'], capture_output=True, text=True, check=True).stdout.split():
            os.symlink(bb, b / a)
        return subprocess.run([str(b / 'ash'), str(layer), cmd], cwd=t, capture_output=True, text=True,
                              env={'PATH': str(b), 'HOME': t, 'HPL_ROOT': str(root)})


SKIP = ('etc/homeproxy/custom-layer', 'usr/libexec/homeproxy-custom-layer')
with tempfile.TemporaryDirectory(prefix='hp-layer-test-') as tmp:
    t = Path(tmp)
    P, T, layer = t / 'pristine', t / 'target', t / 'layer.sh'
    shutil.copy(hp_layer.LAYER, layer)
    js = ''.join(f"const a{i}={i};" for i in range(50))
    write(P / 'www/luci-static/resources/view/homeproxy/client.js', js + "'require view';" + js)  # no final newline
    write(P / 'etc/homeproxy/scripts/update_crond.sh', '#!/bin/sh\none\ntwo\nthree\n', 0o755)
    write(P / 'etc/init.d/homeproxy', 'start_service() {\n\ttrue\n}\nreload_service() {\n\ttrue\n}\n', 0o755)
    write(P / 'etc/homeproxy/scripts/keep.uc', 'unchanged\n', 0o755)
    shutil.copytree(P, T, symlinks=True)
    write(T / 'www/luci-static/resources/view/homeproxy/client.js', js + "'require view';'require homeproxy-theme';" + js + '\n')
    write(T / 'etc/homeproxy/scripts/update_crond.sh', '#!/bin/sh\n# head\none\nTWO\n', 0o755)
    write(T / 'etc/init.d/homeproxy', 'start_service() {\n\thook\n\ttrue\n}\nreload_service() {\n\thook\n\ttrue\n}\n', 0o755)
    write(T / 'etc/homeproxy/scripts/new.sh', '#!/bin/sh\necho "$HOME" `date` \\n\n', 0o755)
    write(T / 'www/luci-static/custom-layer/m.js', "'use strict';\n")
    write(T / 'etc/homeproxy/resources/seed.txt', 'default\n')
    (T / 'www/luci-static/resources/m.js').symlink_to('../custom-layer/m.js')
    r = subprocess.run([sys.executable, str(TOOL), 'pack', '--pristine', str(P), '--target', str(T), '--layer', str(layer)],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    want = snapshot(T, SKIP)

    out = t / 'out'; shutil.copytree(P, out, symlinks=True)
    r = run(layer, out); assert r.returncode == 0, r.stdout + r.stderr
    assert snapshot(out, SKIP) == want, 'install did not reproduce the target tree'
    assert (out / 'usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh').read_bytes() == layer.read_bytes()
    r = run(layer, out); assert r.returncode == 0 and '本次更新 0 个文件' in r.stdout, r.stdout
    assert run(layer, out, 'verify').returncode == 0
    print('PASS engine: exact reproduction (content + mode + links), idempotent re-run, verify')

    # user edits to seed files survive; damaged managed files are repaired
    write(out / 'etc/homeproxy/resources/seed.txt', 'mine\n')
    write(out / 'etc/homeproxy/scripts/update_crond.sh', 'broken\n', 0o644)
    (out / 'www/luci-static/resources/m.js').unlink()
    assert run(layer, out, 'verify').returncode != 0
    r = run(layer, out); assert r.returncode == 0, r.stdout + r.stderr
    got = snapshot(out, SKIP)
    assert got.pop('etc/homeproxy/resources/seed.txt')[1] == b'mine\n'
    want2 = dict(want); want2.pop('etc/homeproxy/resources/seed.txt')
    assert got == want2
    print('PASS engine: damaged files repaired from feature-original, seed files never overwritten')

    # unknown upstream version: fail closed and change nothing
    bad = t / 'bad'; shutil.copytree(P, bad, symlinks=True)
    write(bad / 'etc/init.d/homeproxy', 'start_service() {\n\tother\n}\n', 0o755)
    before = snapshot(bad)
    r = run(layer, bad); assert r.returncode != 0 and 'sha256' in r.stderr, r.stdout + r.stderr
    assert snapshot(bad) == before, 'files changed although the upstream file was unknown'
    print('PASS engine: unknown upstream file fails closed without touching any file')

    # off restores the pristine tree (seed files are user data and stay)
    r = run(layer, out, 'off'); assert r.returncode == 0, r.stdout + r.stderr
    got = snapshot(out, SKIP); got.pop('etc/homeproxy/resources/seed.txt')
    assert got == snapshot(P), 'off did not restore the pristine files'
    print('PASS engine: off restores every pristine file')
