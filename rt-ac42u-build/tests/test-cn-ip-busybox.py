#!/usr/bin/env python3
"""Run homeproxy-cn-ip-update.sh against the router's real BusyBox applets.

The firmware's BusyBox is built without FEATURE_SORT_BIG (``sort`` has no
-t/-k) and has no ``comm`` applet; host GNU tools hide both. This test runs
the updater with ONLY BusyBox applets on PATH (plus fake curl/nft/uci and a
host flock, which the firmware ships as /usr/bin/flock) and checks:

* the merged lists equal a Python ipaddress reference (no CIDR loss);
* the live nft refresh: full first, then skip, then a real diff;
* gh-proxy tier failing fast immediately falls through to the mirrors;
* a stale pre-RESFIX13 mkdir lock is reclaimed, a live flock holder is
  waited for and never produces exit 2.

Set HP_TEST_BUSYBOX to the command that runs the firmware busybox, e.g.
  HP_TEST_BUSYBOX="qemu-arm -L <rootfs> <rootfs>/bin/busybox"
Without it the test is skipped (exit 0) with a notice.
"""
import ipaddress
import os
import random
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CUSTOM = ROOT / 'rt-ac42u-build/custom'
APPLETS = ('awk sort sed cat cp mv rm mkdir mktemp wc tr date chmod sleep kill '
           'env ls head grep touch tail comm').split()


def make_sources(d: Path, seed: int):
    rnd = random.Random(seed)
    v4 = set()
    while len(v4) < 4200:
        p = rnd.choice([16] + [19, 20, 21, 22, 23] * 2 + [24] * 10)
        a = (rnd.choice([1, 14, 27, 36, 39, 42, 58, 59, 60, 61, 101, 106, 110, 111, 112, 113,
                         114, 115, 116, 117, 118, 119, 120, 121, 122, 123, 124, 125, 175, 180,
                         182, 183, 202, 203, 210, 211, 218, 219, 220, 221, 222, 223]) << 24) | rnd.getrandbits(24)
        v4.add(str(ipaddress.ip_network(f'{ipaddress.IPv4Address(a)}/{p}', strict=False)))
    v6 = set()
    while len(v6) < 1400:
        p = rnd.choice([29, 30, 31, 32, 32, 32, 36, 40, 48])
        a = (rnd.choice([0x2400, 0x2401, 0x2402, 0x2403, 0x2404, 0x2405, 0x2406, 0x2407,
                         0x2408, 0x2409, 0x240a, 0x240b, 0x240c, 0x240e, 0x2a0a, 0x2a0e]) << 112) | rnd.getrandbits(112)
        v6.add(str(ipaddress.ip_network(f'{ipaddress.IPv6Address(a)}/{p}', strict=False)))
    v4, v6 = sorted(v4), sorted(v6)
    base4, sk4 = v4[:3800], v4[300:]
    base6, sk6 = v6[:1100], v6[200:]
    (d / 'ipv4.txt').write_text('\n'.join(base4) + '\n')
    (d / 'ipv6.txt').write_text('\n'.join(base6) + '\n')
    (d / 'china_ip.conf').write_text(f'# Size: {len(sk4)}\n' + ''.join(f'IP-CIDR,{c}\n' for c in sk4))
    (d / 'china_ip_ipv6.conf').write_text(f'# Size: {len(sk6)}\n' + ''.join(f'IP-CIDR6,{c}\n' for c in sk6))
    return base4 + sk4, base6 + sk6


def reference(cidrs):
    nets = sorted({ipaddress.ip_network(c, strict=False) for c in cidrs},
                  key=lambda n: (int(n.network_address), n.prefixlen))
    kept, m = [], -1
    for n in nets:
        if int(n.broadcast_address) <= m:
            continue
        kept.append(n); m = int(n.broadcast_address)
    return kept


def main():
    bb = os.environ.get('HP_TEST_BUSYBOX')
    if not bb:
        print('SKIP test-cn-ip-busybox: set HP_TEST_BUSYBOX to the firmware busybox command')
        return
    bbv = shlex.split(bb)
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        src, b, res, run, scripts, log = (d / x for x in ('src', 'bin', 'res', 'run', 'scripts', 'nftlog'))
        for x in (src, b, res, run, scripts, log):
            x.mkdir()
        shutil.copy(CUSTOM / 'homeproxy-cn-ip-merge.awk', scripts)
        shutil.copy(CUSTOM / 'homeproxy-cn-ip-update.sh', scripts)
        all4, all6 = make_sources(src, 1218)
        for a in APPLETS:
            w = b / a
            w.write_text('#!/bin/sh\nexec ' + ' '.join(shlex.quote(x) for x in bbv) + f' {a} "$@"\n')
            w.chmod(0o755)
        (b / 'flock').symlink_to(shutil.which('flock'))
        (b / 'curl').write_text(
            '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; '
            '-x|-H|--connect-timeout|--max-time) shift 2;; -*) shift;; *) url="$1"; shift;; esac; done\n'
            'case "$url" in *${FAIL_PAT:-@none@}*) exit 7;; esac\n'
            'echo "$url" >> "$LOG/urls"\n'
            'f="${url##*/}"; [ -f "$SRC/$f" ] || exit 22; /bin/cp "$SRC/$f" "$out"\n')
        (b / 'nft').write_text(
            '#!/bin/sh\ncase "$1" in list) exit 0;; get) [ -e "$LOG/live-empty" ] && exit 1; exit 0;; -c) /bin/cat >/dev/null; exit 0;; '
            '-f) n=$(/bin/ls "$LOG" | /bin/grep -c batch); /bin/cp "$2" "$LOG/batch$n"; exit 0;; esac\nexit 1\n')
        (b / 'uci').write_text('#!/bin/sh\nexit 1\n')
        for x in ('curl', 'nft', 'uci'):
            (b / x).chmod(0o755)
        env = {'PATH': str(b), 'HOME': tmp, 'SRC': str(src), 'LOG': str(log),
               'HP_CN_SCRIPTS_DIR': str(scripts), 'HP_CN_RESOURCES_DIR': str(res),
               'HP_CN_RUN_DIR': str(run), 'FAIL_PAT': 'gh-proxy'}

        def update(fam, **extra):
            e = dict(env, **extra)
            t = time.time()
            r = subprocess.run(bbv + ['sh', str(scripts / 'homeproxy-cn-ip-update.sh'), str(fam)],
                               env=e, capture_output=True, text=True, timeout=600)
            return r, time.time() - t

        # 1) gh-proxy tier fails fast -> mirrors are tried at once (no 2s/10s stall, no failure)
        r, dt = update(4)
        assert r.returncode == 0, (r.returncode, r.stderr, (run / 'homeproxy.log').read_text())
        urls = (log / 'urls').read_text()
        assert 'jsdelivr' in urls and 'gh-proxy' not in urls, urls
        r6, _ = update(6)
        assert r6.returncode == 0, r6.stderr
        for fam, allc in ((4, all4), (6, all6)):
            got = sorted((ipaddress.ip_network(x) for x in (res / f'china_ip{fam}.txt').read_text().split()),
                         key=lambda n: (int(n.network_address), n.prefixlen))
            want = reference(allc)
            assert got == want, (fam, len(got), len(want))
            assert len(got) > (3000 if fam == 4 else 700)
            ver = (res / f'china_ip{fam}.ver').read_text()
            assert ver.count('\n') == 1 and ver.strip().endswith('Z'), ver
        batches = sorted(p for p in log.iterdir() if p.name.startswith('batch'))
        assert len(batches) == 2 and batches[0].read_text().startswith('flush set'), batches

        # 2) unchanged -> skip (no nft batch); changed source -> diff batch (awk diff, no comm)
        r, _ = update(4)
        assert r.returncode == 0 and len([p for p in log.iterdir() if p.name.startswith('batch')]) == 2
        # HP_CN_LIVE_GUARD_V1: unchanged list but the live set lost its elements -> full refill
        (log / 'live-empty').write_text('')
        r, _ = update(4)
        (log / 'live-empty').unlink()
        assert r.returncode == 0, r.stderr
        refill = sorted((p for p in log.iterdir() if p.name.startswith('batch')), key=lambda p: int(p.name[5:]))
        assert len(refill) == 3 and refill[-1].read_text().startswith('flush set inet fw4 homeproxy_mainland_addr_v4'), refill
        assert 'does not hold the applied list; full refresh' in (run / 'homeproxy.log').read_text()
        lines = (src / 'ipv4.txt').read_text().splitlines()
        (src / 'ipv4.txt').write_text('\n'.join(lines + ['198.18.0.0/15']) + '\n')
        r, _ = update(4)
        assert r.returncode == 0, r.stderr
        last = sorted((p for p in log.iterdir() if p.name.startswith('batch')), key=lambda p: int(p.name[5:]))[-1]
        body = last.read_text()
        assert body.startswith('add element inet fw4 homeproxy_mainland_addr_v4') and '198.18.0.0/15' in body, body
        assert 'flush set' not in body
        assert '(diff, +1 -0' in (run / 'homeproxy.log').read_text()

        # 3) stale pre-RESFIX13 mkdir lock (owner gone) is reclaimed
        stale = run / 'update_resources-china-ip6.lock'
        stale.mkdir(); (stale / 'pid').write_text('999999\n')
        r, _ = update(6)
        assert r.returncode == 0 and not stale.exists(), (r.returncode, r.stderr)

        # 4) live holder: waited for, never exit 2; short wait budget -> clean exit 1
        lockf = run / 'update_resources-china-ip4.flock'
        holder = subprocess.Popen(['flock', str(lockf), 'sleep', '4'])
        time.sleep(0.5)
        r, dt = update(4, HP_CN_LOCK_WAIT='1')
        assert r.returncode == 1 and '另一个更新任务' in r.stderr, (r.returncode, r.stderr)
        r, dt = update(4, HP_CN_LOCK_WAIT='60')
        holder.wait()
        assert r.returncode == 0 and dt >= 2.5, (r.returncode, dt, r.stderr)

        # 5) holder finished a successful update meanwhile -> report success without re-running
        holder = subprocess.Popen(['flock', str(lockf), 'sh', '-c',
                                   f'sleep 2; echo 2099-01-01T00:00:00Z > {res}/china_ip4.ver'])
        time.sleep(0.5)
        n_before = (log / 'urls').read_text().count('\n')
        r, _ = update(4)
        holder.wait()
        assert r.returncode == 0 and (log / 'urls').read_text().count('\n') == n_before, r.stderr
        assert 'just updated by the concurrent run' in (run / 'homeproxy.log').read_text()
        print(f'PASS cn-ip-update on firmware BusyBox ({bbv[-1]}): exact vs ipaddress, mirror fallback, '
              'skip/diff without comm, stale lock reclaimed, live holder waited (no exit 2)')


if __name__ == '__main__':
    main()
