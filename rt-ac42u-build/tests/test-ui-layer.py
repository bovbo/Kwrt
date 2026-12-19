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

# 2b. fail-closed blackhole generator and migration regressions (run even without BusyBox).
import shlex

BLACKHOLE = hp_layer.payload('/etc/homeproxy/scripts/hp_blackhole.sh')
MIGRATE = hp_layer.function('hp_blackhole_migrate')
assert 'nft -c -f' in BLACKHOLE
assert 'conservative candidate failed nft validation' in BLACKHOLE
assert 'rm -f "$_f"' not in MIGRATE
assert 'sh "$_helper" >/dev/null 2>&1' in MIGRATE

def put_text(path, data, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data, encoding='utf-8')
    os.chmod(path, mode)

def run_blackhole(root, reject=''):
    bindir = root / 'bin'
    bindir.mkdir(parents=True, exist_ok=True)
    nft = bindir / 'nft'
    put_text(nft, """#!/bin/sh
file=''
while [ "$#" -gt 0 ]; do
  if [ "$1" = '-f' ] && [ "$#" -gt 1 ]; then file="$2"; shift 2; else shift; fi
done
echo "$file" >> "$MOCK_NFT_LOG"
if [ -n "$MOCK_NFT_REJECT" ] && grep -q -- "$MOCK_NFT_REJECT" "$file"; then exit 1; fi
exit 0
""", 0o755)
    helper = root / 'hp_blackhole.sh'
    put_text(helper, BLACKHOLE, 0o755)
    env = os.environ.copy()
    env.update({
        'HP_BLACKHOLE_ROOT': str(root),
        'MOCK_NFT_LOG': str(root / 'nft.log'),
        'MOCK_NFT_REJECT': reject,
        'PATH': str(bindir) + os.pathsep + os.environ.get('PATH', '')
    })
    return subprocess.run(['/bin/sh', str(helper)], capture_output=True, text=True, env=env)

with tempfile.TemporaryDirectory(prefix='hp-blackhole-gen-') as tmp:
    root = Path(tmp)
    resources = root / 'etc/homeproxy/resources'
    put_text(resources / 'china_ip_manual.txt',
             '1.2.3.0/24\n999.1.1.1/8\n2001:db8::/32\n2001:db8::1::/64\n')
    r = run_blackhole(root, '999.1.1.1/8')
    assert r.returncode == 0, r.stdout + r.stderr
    generated = (root / 'etc/nftables.d/hp-blackhole.nft').read_text()
    assert 'cn4=0 cn6=0' in generated, generated
    assert '999.1.1.1/8' not in generated and '2001:db8::1::/64' not in generated
    assert 'ct direction reply accept' in generated and ' drop' in generated
    assert len((root / 'nft.log').read_text().splitlines()) == 2
    print('PASS blackhole generator: invalid IPv4/IPv6 CIDR falls back to a validated conservative blackhole')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-valid-') as tmp:
    root = Path(tmp)
    resources = root / 'etc/homeproxy/resources'
    put_text(resources / 'china_ip_manual.txt',
             '1.2.3.0/24\n1.2.3.0/24\n2001:db8::/32\n2001:db8::/32\n')
    r = run_blackhole(root)
    assert r.returncode == 0, r.stdout + r.stderr
    generated = (root / 'etc/nftables.d/hp-blackhole.nft').read_text()
    assert 'cn4=1 cn6=1' in generated, generated
    assert 'set hp_blackhole_cn4 { type ipv4_addr; flags interval; auto-merge; elements = { 1.2.3.0/24 } }' in generated, generated
    assert 'set hp_blackhole_cn6 { type ipv6_addr; flags interval; auto-merge; elements = { 2001:db8::/32 } }' in generated, generated
    assert 'elements = { , ' not in generated and ',  }' not in generated, generated
    assert len((root / 'nft.log').read_text().splitlines()) == 1
    print('PASS blackhole generator: valid dual-stack CIDRs pass nft validation and are retained')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-invalid-v6-') as tmp:
    root = Path(tmp)
    resources = root / 'etc/homeproxy/resources'
    put_text(resources / 'china_ip_manual.txt', '1.2.3.0/24\n2001:db8::1::/64\n')
    r = run_blackhole(root, '2001:db8::1::/64')
    assert r.returncode == 0, r.stdout + r.stderr
    generated = (root / 'etc/nftables.d/hp-blackhole.nft').read_text()
    assert 'cn4=0 cn6=0' in generated, generated
    assert '2001:db8::1::/64' not in generated
    assert len((root / 'nft.log').read_text().splitlines()) == 2
    print('PASS blackhole generator: malformed IPv6 CIDR triggers conservative fallback')

def run_migration(root, with_helper=True, helper_body=None, fw4_fail=False):
    root = Path(root)
    helper = root / 'etc/homeproxy/scripts/hp_blackhole.sh'
    if with_helper:
        put_text(helper, helper_body, 0o755)
    old = root / 'etc/nftables.d/hp-blackhole.nft'
    put_text(old, 'table inet hp_blackhole {\n chain old {\n }\n}\n')
    bindir = root / 'bin'
    bindir.mkdir(parents=True, exist_ok=True)
    fw4 = bindir / 'fw4'
    put_text(fw4, '#!/bin/sh\necho "$*" >> "$FW4_LOG"\n[ "$MOCK_FW4_FAIL" != 1 ]\n', 0o755)
    script = "\n".join([
        '#!/bin/sh', 'set -eu',
        'R=' + shlex.quote(str(root)),
        'HP_SCRIPT="$R/etc/homeproxy/scripts"',
        'WORK="$R/work"',
        "say() { printf '%s\n' \"$*\"; }",
        'fail() { echo "ERROR:$*" >&2; exit 1; }',
        MIGRATE,
        'hp_blackhole_migrate'
    ])
    env = os.environ.copy()
    env.update({
        'HP_BLACKHOLE_ROOT': str(root),
        'FW4_LOG': str(root / 'fw4.log'),
        'MOCK_FW4_FAIL': '1' if fw4_fail else '0',
        'PATH': str(bindir) + os.pathsep + os.environ.get('PATH', '')
    })
    return subprocess.run(['/bin/sh', '-c', script], capture_output=True, text=True, env=env), old

with tempfile.TemporaryDirectory(prefix='hp-blackhole-migrate-fail-') as tmp:
    root = Path(tmp)
    failing = '#!/bin/sh\n# HP_BLACKHOLE_FW4_V2\nexit 23\n'
    r, old = run_migration(root, helper_body=failing)
    assert r.returncode != 0, r.stdout + r.stderr
    assert old.read_text() == 'table inet hp_blackhole {\n chain old {\n }\n}\n'
    assert not (root / 'fw4.log').exists()
    assert '旧文件已恢复并保留' in r.stderr + r.stdout
    print('PASS blackhole migration: generator failure restores and preserves the legacy file; no fw4 reload')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-migrate-missing-') as tmp:
    root = Path(tmp)
    r, old = run_migration(root, with_helper=False)
    assert r.returncode != 0, r.stdout + r.stderr
    assert old.read_text() == 'table inet hp_blackhole {\n chain old {\n }\n}\n'
    assert not (root / 'fw4.log').exists()
    print('PASS blackhole migration: missing generator fails closed and preserves the legacy file')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-migrate-ok-') as tmp:
    root = Path(tmp)
    successful = '''#!/bin/sh
# HP_BLACKHOLE_FW4_V2
tmp="$HP_BLACKHOLE_ROOT/etc/nftables.d/hp-blackhole.nft.tmp"
cat > "$tmp" <<'EOF'
chain hp_blackhole_fwd {
  type filter hook forward priority -10; policy accept;
  ct direction reply accept
  drop
}
EOF
mv -f "$tmp" "$HP_BLACKHOLE_ROOT/etc/nftables.d/hp-blackhole.nft"
'''
    r, old = run_migration(root, helper_body=successful)
    assert r.returncode == 0, r.stdout + r.stderr
    migrated = old.read_text()
    assert 'chain hp_blackhole_fwd {' in migrated and not migrated.lstrip().startswith('table ')
    assert (root / 'fw4.log').read_text().strip() == 'reload'
    assert not list((root / 'etc/nftables.d').glob('hp-blackhole.nft.migrate.*'))
    print('PASS blackhole migration: verified new file replaces legacy file atomically, then fw4 reloads')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-migrate-reload-fail-') as tmp:
    root = Path(tmp)
    successful = '''#!/bin/sh
# HP_BLACKHOLE_FW4_V2
tmp="$HP_BLACKHOLE_ROOT/etc/nftables.d/hp-blackhole.nft.tmp"
cat > "$tmp" <<'EOF'
chain hp_blackhole_fwd {
  type filter hook forward priority -10; policy accept;
  ct direction reply accept
  drop
}
EOF
mv -f "$tmp" "$HP_BLACKHOLE_ROOT/etc/nftables.d/hp-blackhole.nft"
'''
    r, old = run_migration(root, helper_body=successful, fw4_fail=True)
    assert r.returncode != 0, r.stdout + r.stderr
    migrated = old.read_text()
    assert 'chain hp_blackhole_fwd {' in migrated and not migrated.lstrip().startswith('table ')
    assert (root / 'fw4.log').read_text().strip() == 'reload'
    assert not list((root / 'etc/nftables.d').glob('hp-blackhole.nft.migrate.*'))
    assert 'fw4 reload 失败' in r.stdout + r.stderr
    print('PASS blackhole migration: fw4 reload failure is reported while the valid table-scoped file is retained')

with tempfile.TemporaryDirectory(prefix='hp-blackhole-migrate-bad-output-') as tmp:
    root = Path(tmp)
    unchanged = '#!/bin/sh\n# HP_BLACKHOLE_FW4_V2\nexit 0\n'
    r, old = run_migration(root, helper_body=unchanged)
    assert r.returncode != 0, r.stdout + r.stderr
    assert old.read_text() == 'table inet hp_blackhole {\n chain old {\n }\n}\n'
    assert '旧文件已恢复并保留' in r.stderr + r.stdout
    print('PASS blackhole migration: successful exit without a valid replacement is rejected and rolled back')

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
