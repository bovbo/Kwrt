#!/usr/bin/env python3
"""End-to-end test of homeproxy-cn-ip-update.sh (HP_CN_IP_LIVE_V1).

Synthetic sources are served by a fake wget.  Checks: optional custom list is
merged, the previous list is backed up exactly once, symlinks are refused, and
the live fw4 set gets generated + china_ip_manual.txt (this family only, valid
entries only) in ONE `nft -f` transaction.  When a real `nft` binary and user
namespaces are available (HP_TEST_NFT=/path/to/nft), the same run is repeated
against actual Linux nftables inside `unshare -Urn`, including stale-entry
removal on the next refresh.
"""
import ipaddress, os, pathlib, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
UPDATER = ROOT / 'custom/homeproxy-cn-ip-update.sh'
MERGER = ROOT / 'custom/homeproxy-cn-ip-merge.awk'


def awk_math_ok(cmd):
    p = subprocess.run(cmd + ['BEGIN { print 2^3 }'], text=True, capture_output=True)
    return p.returncode == 0 and p.stdout.strip() == '8'


SHELL = ['busybox', 'ash'] if shutil.which('busybox') and awk_math_ok(['busybox', 'awk']) else ['sh']


def sources(d):
    src = d / 'src'; src.mkdir()
    (src / 'ipv4.txt').write_text(''.join(f'10.{i // 256}.{i % 256}.0/24\n' for i in range(3600)) + '198.51.100.0/24\n')
    (src / 'china_ip.conf').write_text('# Size: 3100\n' + ''.join(f'IP-CIDR,172.{16 + i // 256}.{i % 256}.0/24\n' for i in range(3100)) + 'DOMAIN,example.invalid\n')
    (src / 'ipv6.txt').write_text(''.join(f'2400:{i:x}::/32\n' for i in range(1000)) + '2001:db8::/32\n')
    (src / 'china_ip_ipv6.conf').write_text('# Size: 1100\n' + ''.join(f'IP-CIDR6,2401:{i:x}::/32\n' for i in range(1100)))
    return src


def tool(path, text):
    path.write_text(text); path.chmod(0o755)


def run_case(nft_real=None):
    with tempfile.TemporaryDirectory(prefix='hp-cn-live-') as tmp:
        d = pathlib.Path(tmp); res = d / 'res'; run = d / 'run'; scripts = d / 'scripts'; b = d / 'bin'
        for x in (res, run, scripts, b): x.mkdir()
        shutil.copy(MERGER, scripts / 'homeproxy-cn-ip-merge.awk')
        src = sources(d)
        tool(b / 'curl', '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; -x|-H|--connect-timeout|--max-time) shift 2;; -*) shift;; *) url="$1"; shift;; esac; done\n'
             'f="${url##*/}"; [ -f "$SRC/$f" ] || exit 22; cp "$SRC/$f" "$out"\n')
        tool(b / 'wget', '#!/bin/sh\nwhile [ "$#" -gt 0 ]; do case "$1" in -O) out="$2"; shift 2;; -T) shift 2;; -*) shift;; *) url="$1"; shift;; esac; done\n'
             'f="${url##*/}"; [ -f "$SRC/$f" ] || exit 1; cp "$SRC/$f" "$out"\n')
        if nft_real:
            tool(b / 'nft', f'#!/bin/sh\nexec {nft_real} "$@"\n')
            for v in (4, 6):
                subprocess.run([nft_real, 'add', 'table', 'inet', 'fw4'], check=True)
                subprocess.run([nft_real, 'add', 'set', 'inet', 'fw4', f'homeproxy_mainland_addr_v{v}',
                                '{ type ' + ('ipv4_addr' if v == 4 else 'ipv6_addr') + '; flags interval; auto-merge; }'], check=True)
                subprocess.run([nft_real, 'add', 'element', 'inet', 'fw4', f'homeproxy_mainland_addr_v{v}',
                                '{ ' + ('192.0.2.0/24' if v == 4 else '3fff:1::/32') + ' }'], check=True)
        else:
            # Fake nft: the set exists; record each -f batch.
            tool(b / 'nft', '#!/bin/sh\ncase "$1" in list|get) exit 0;; -c) cat >/dev/null; exit 0;; -f) n=$(ls "$LOG" 2>/dev/null | wc -l); cp "$2" "$LOG/batch$n"; exit 0;; esac\nexit 1\n')
            (d / 'nftlog').mkdir()
        manual = res / 'china_ip_manual.txt'
        manual.write_text('# HP_CN_IP_MANUAL_V3\n  203.0.113.7/24  \n1.2.3.4/7\n\n2001:db9::1/32\n2a01::1/15\n0.0.0.0/0\nnot-a-cidr\n999.1.1.1/24\n')
        (res / 'china_ip4_custom.txt').write_text('# own\n100.64.0.0/16\n')
        (res / 'china_ip4.txt').write_text('192.0.2.0/24\n')  # yesterday's list
        env = dict(os.environ, PATH=f'{b}:{os.environ["PATH"]}', SRC=str(src), LOG=str(d / 'nftlog'),
                   HP_FETCH_WGET=str(b / 'wget'), HP_NFT=str(b / 'nft'),
                   HP_CN_SCRIPTS_DIR=str(scripts), HP_CN_RESOURCES_DIR=str(res), HP_CN_RUN_DIR=str(run))

        def update(v):
            p = subprocess.run(SHELL + [str(UPDATER), str(v)], env=env, text=True, capture_output=True)
            log = (run / 'homeproxy.log').read_text() if (run / 'homeproxy.log').exists() else ''
            assert p.returncode == 0, (v, p.stdout, p.stderr, log)
            return log

        log = update(4); update(6)
        out4 = (res / 'china_ip4.txt').read_text().split()
        assert '100.64.0.0/16' in out4 and '198.51.100.0/24' in out4 and '192.0.2.0/24' not in out4
        (res / 'china_ip4.before-fresh-merge.bak').write_text('legacy\n')
        update(4)  # successful update deletes the legacy backup
        assert not (res / 'china_ip4.before-fresh-merge.bak').exists()
        assert not (res / 'china_ip6.before-fresh-merge.bak').exists()
        ver = (res / 'china_ip4.ver').read_text()
        assert ver.count('\n') == 1 and ver.strip().endswith('Z'), ver  # single-line version
        log_text = (run / 'homeproxy.log').read_text()
        assert 'manual CIDR ignored (invalid):' in log_text and '999.1.1.1/24' in log_text
        assert 'rejected over-broad manual IPv4 CIDR' in log_text and '1.2.3.4/7' in log_text
        assert 'rejected over-broad manual IPv6 CIDR' in log_text and '2a01::1/15' in log_text
        assert '0.0.0.0/0' in log_text
        assert 'accepted' not in log_text, 'over-broad manual CIDRs must be skipped, never accepted'

        if nft_real:
            def has(v, e):
                return subprocess.run([nft_real, 'get', 'element', 'inet', 'fw4', f'homeproxy_mainland_addr_v{v}', '{ ' + e + ' }'],
                                      capture_output=True).returncode == 0
            assert has(4, '203.0.113.0/24') and has(4, '100.64.0.0/16') and has(4, '10.1.2.0/24') and has(4, '198.51.100.0/24')
            assert not has(4, '192.0.2.0/24'), 'stale element must be flushed in the same transaction'
            assert not has(4, '0.0.0.0/7') and not has(6, '2a00::/15'), 'over-broad manual prefixes (IPv4 </8, IPv6 </16) must be skipped'
            assert not has(4, '0.0.0.0/0'), 'manual /0 must never be loaded'
            assert has(6, '2001:db9::/32') and has(6, '2001:db8::/32') and not has(6, '3fff:1::/32')
            (src / 'ipv4.txt').write_text((src / 'ipv4.txt').read_text().replace('198.51.100.0/24\n', ''))
            update(4)
            assert not has(4, '198.51.100.0/24') and has(4, '203.0.113.0/24')
            # HP_CN_LIVE_GUARD_V1: list unchanged but the live set was emptied (fw4 reload
            # while the file was empty, manual flush) -> the updater must refill it.
            subprocess.run([nft_real, 'flush', 'set', 'inet', 'fw4', 'homeproxy_mainland_addr_v6'], check=True)
            update(6)
            assert has(6, '2001:db8::/32') and has(6, '2001:db9::/32'), 'emptied live IPv6 set must be refilled even if the list is unchanged'
            print('PASS real nftables (unshare -Urn): atomic flush+add, manual/custom kept, stale removed, over-broad manual skipped, emptied live set refilled')
        else:
            batches = sorted((d / 'nftlog').iterdir())
            assert len(batches) == 2, batches  # 3rd run unchanged -> diff skip, no nft batch
            def body(path):
                lines = path.read_text().splitlines()
                return lines, {ipaddress.ip_network(x.rstrip(',')) for x in lines[2:-1]}
            b4, n4 = body(batches[0])
            assert b4[0] == 'flush set inet fw4 homeproxy_mainland_addr_v4'
            assert b4[1] == 'add element inet fw4 homeproxy_mainland_addr_v4 {' and b4[-1] == '}'
            assert all(x.endswith(',') for x in b4[2:-1])
            assert {ipaddress.ip_network('203.0.113.0/24'), ipaddress.ip_network('100.64.0.0/16')} <= n4
            assert all(n.version == 4 for n in n4) and ipaddress.ip_network('0.0.0.0/0') not in n4
            assert ipaddress.ip_network('0.0.0.0/7') not in n4, 'over-broad manual IPv4 /7 must be skipped'
            b6, n6 = body(batches[1])
            assert b6[0] == 'flush set inet fw4 homeproxy_mainland_addr_v6'
            assert ipaddress.ip_network('2001:db9::/32') in n6 and all(n.version == 6 for n in n6)
            assert ipaddress.ip_network('2a00::/15') not in n6, 'over-broad manual IPv6 /15 must be skipped'
            print(f'PASS cn-ip-update ({" ".join(SHELL)}): custom merged, legacy backup deleted on success, manual per-family, diff nft batch')

        # symlinked list refused, previous file untouched
        (res / 'china_ip4.txt').unlink(); (d / 'victim').write_text('keep\n'); (res / 'china_ip4.txt').symlink_to(d / 'victim')
        p = subprocess.run(SHELL + [str(UPDATER), '4'], env=env, text=True, capture_output=True)
        assert p.returncode != 0 and (d / 'victim').read_text() == 'keep\n'


if __name__ == '__main__':
    if os.environ.get('HP_CN_LIVE_INNER') == '1':
        run_case(os.environ['HP_TEST_NFT']); sys.exit(0)
    run_case(None)
    nft = os.environ.get('HP_TEST_NFT')
    if nft and shutil.which('unshare'):
        r = subprocess.run(['unshare', '-Urn', sys.executable, __file__], env=dict(os.environ, HP_CN_LIVE_INNER='1'))
        sys.exit(r.returncode)
