#!/usr/bin/env python3
"""Render the installed firewall_post.ut for every proxy mode and check the
actual nft rule order (HP_NFT_ORDER_V3, HP_CN_IP_RULE_PRIORITY_V2, HP_CN_SET_SAFE_V2).

For Redirect, TProxy, TUN and the router's own OUTPUT path:
  * China IPv4 *and* IPv6 destinations return before any rule that sends
    traffic to the core (only the core's own mark, explicit proxy destinations
    and tailnet ranges may come first);
  * reply-direction packets and the router's own addresses never enter the core;
  * both China sets are declared before the first chain uses them;
  * an empty / missing china_ip6.txt renders an empty set (reload still works),
    malformed or over-broad rows never reach nft.
With HP_TEST_NFT and an available network namespace, every rendering is also
loaded into real nft; the test tries an unprivileged namespace first, then a
sudo-only network namespace for hosted runners that disable user namespaces.
If both are blocked, it explicitly skips only kernel loading after render checks.

Needs HP_STAGE_DIR and UTPL (+ UCODE_LIB), like test-firewall-manual-render.py.
"""
import itertools, os, pathlib, re, shutil, subprocess, tempfile

STAGE = pathlib.Path(os.environ['HP_STAGE_DIR'])
TPL = STAGE / 'etc/homeproxy/scripts/firewall_post.ut'
BLACKHOLE = STAGE / 'etc/homeproxy/scripts/hp_blackhole.sh'
UTPL = os.environ.get('UTPL', 'utpl'); LIB = os.environ.get('UCODE_LIB', '')
NFT = os.environ.get('HP_TEST_NFT')

FW4_MOCK = '''return {
 parse_subnet: function(s) { let p = split(s, '/'), a = iptoarr(p[0]); if (!a) return null;
   return [ { family: length(a) == 16 ? 6 : 4, addr: arrtoip(a), mask: null, bits: +(p[1] ?? (length(a) == 16 ? 128 : 32)) } ]; },
 parse_mark: function(s) { return { mark: +s, mask: 0xffffffff }; },
 hex: function(x) { return sprintf('0x%x', x); }
};
'''


def render(root, cfg, control, tailscale=False, nodes=None):
    m = root / 'mod'; m.mkdir(exist_ok=True)
    db = {'config': cfg, 'infra': {}, 'control': control, 'tailscale': {'enabled': '1' if tailscale else '0'}}
    for i, n in enumerate(nodes or []):
        db['node%d' % i] = dict(n, **{'.type': 'node'})
    (m / 'uci.uc').write_text('export function cursor() { const db = %s;\n'
                              ' return { load: function() { return true; }, get: function(n, s, o) { return db[s]?.[o]; },\n'
                              '   foreach: function(n, t, cb) { for (let k in db) if (db[k] && db[k][\'.type\'] === t) cb(db[k], k); } }; }\n'
                              % __import__('json').dumps(db))
    (m / 'hpmock.uc').write_text("export function isEmpty(v) { return v == null || v === '' || (type(v) === 'array' && !length(v)); }\n")
    (m / 'fw4.uc').write_text(FW4_MOCK)
    t = TPL.read_text().replace("'/etc/homeproxy/resources'", repr(str(root / 'res'))) \
        .replace("'/etc/homeproxy/scripts/homeproxy.uc'", "'hpmock'")
    (root / 'r.ut').write_text(t)
    args = [UTPL, '-L', str(m)] + (['-L', LIB] if LIB else []) + ['-S', str(root / 'r.ut')]
    p = subprocess.run(args, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return p.stdout


def chains(out):
    res = {}
    for mm in re.finditer(r'^chain (\S+) \{\n(.*?)^\}', out, re.S | re.M):
        rules = [l.strip() for l in mm.group(2).split('\n') if l.strip() and not l.strip().startswith('type ')]
        res.setdefault(mm.group(1), []).extend(rules)
    return res


def set_elems(out, name):
    mm = re.search(r'^set ' + name + r' \{(.*?)^\}', out, re.S | re.M)
    if not mm:
        return None
    em = re.search(r'elements = \{(.*?)\}', mm.group(1), re.S)
    # nft allows both one-line comma-separated elements and one element per line.
    return [] if not em else [x.strip() for x in re.split(r'[,\n]', em.group(1)) if x.strip()]


ALLOWED_BEFORE_CN = (
    '@homeproxy_wan_proxy_addr_v4', '@homeproxy_wan_proxy_addr_v6',   # explicit proxy destinations
    '100.64.0.0/10', 'fd7a:115c:a1e0::/48',                           # tailnet ranges -> endpoint
)
DIVERT = re.compile(r'goto homeproxy_(redirect_proxy|redirect_proxy_port|mangle_tproxy|mangle_tproxy_port|mangle_mark|mangle_tun_mark)\b'
                    r'|meta mark set|tproxy |redirect to|counter goto homeproxy_redirect$|counter goto homeproxy_mangle_prerouting$|counter goto homeproxy_mangle_tun$')


def first(rules, pred):
    return next((i for i, r in enumerate(rules) if pred(r)), None)


def check_decision_chain(name, rules, v6, bypass, ctx):
    cn4 = first(rules, lambda r: r.startswith('ip daddr @homeproxy_mainland_addr_v4') and r.endswith('return'))
    cn6 = first(rules, lambda r: r.startswith('ip6 daddr @homeproxy_mainland_addr_v6') and r.endswith('return'))
    loc = first(rules, lambda r: r == 'fib daddr type local counter return')
    assert loc is not None, (ctx, name, 'router-local return missing')
    # HP_CN_NEVER_CORE_V1: bypass mode always returns mainland IPv4/IPv6 at the
    # firewall, even when the legacy bypass_china_ip UCI switch is '0'.
    assert cn4 is not None, (ctx, name, 'China IPv4 return missing')
    if v6:
        assert cn6 is not None, (ctx, name, 'China IPv6 return missing (HP_CN_IP_RULE_PRIORITY_V2 regression)')
    else:
        assert cn6 is None, (ctx, name, 'IPv6 rule rendered while ipv6_support=0')
    # Within-family ordering: wan_direct precedes China bypass for each family (only
    # chains that use the wan_direct sets; TUN inlines them already in v4-then-v6 order).
    wd4 = first(rules, lambda r: r.startswith('ip daddr @homeproxy_wan_direct_addr_v4'))
    if wd4 is not None:
        assert wd4 < cn4, (ctx, name, 'wan_direct v4 must precede China v4', wd4, cn4)
        if v6:
            wd6 = first(rules, lambda r: r.startswith('ip6 daddr @homeproxy_wan_direct_addr_v6'))
            if wd6 is not None:
                assert wd6 < cn6, (ctx, name, 'wan_direct v6 must precede China v6', wd6, cn6)
    if not v6:
        d = first(rules, lambda r: DIVERT.search(r) and not any(a in r for a in ALLOWED_BEFORE_CN))
        if wd4 is not None:
            assert d is not None and wd4 < cn4 < d, (ctx, name, 'v4 direct order wrong', wd4, cn4, d)
        else:
            assert d is not None and cn4 < d, (ctx, name, 'China v4 must precede divert', cn4, d)
    for i, r in enumerate(rules):
        if not DIVERT.search(r):
            continue
        if any(a in r for a in ALLOWED_BEFORE_CN):
            continue
        assert loc < i, (ctx, name, 'router-local return after divert', r)
        assert cn4 < i, (ctx, name, 'China IPv4 return after divert', r)
        if v6:
            assert cn6 < i, (ctx, name, 'China IPv6 return after divert', r)


def check(out, mode, v6, bypass, ctx):
    ch = chains(out)
    first_chain = out.index('\nchain ')
    for fam in ('v4', 'v6'):
        nm = 'homeproxy_mainland_addr_' + fam
        if fam == 'v4' or v6:
            pos = out.find('set ' + nm + ' {')
            assert 0 <= pos < first_chain, (ctx, nm, 'set must be declared before the chains using it')
    decision = []
    if 'redirect' in mode:
        decision.append('homeproxy_redirect')
        assert 'jump homeproxy_redirect' in '\n'.join(ch['homeproxy_output_redir']), ctx
    if 'tproxy' in mode:
        decision += ['homeproxy_mangle_prerouting', 'homeproxy_mangle_output']
        for c in ('homeproxy_mangle_lanac', 'homeproxy_mangle_output'):
            assert ch[c][0] == 'ct direction reply counter return', (ctx, c, ch[c][:2])
    if 'tun' in mode:
        decision.append('homeproxy_mangle_tun')
        assert ch['homeproxy_mangle_tun'][0] == 'ct direction reply counter return', (ctx, ch['homeproxy_mangle_tun'][:2])
        assert any('jump homeproxy_mangle_tun' in r for r in ch['mangle_output']), ctx
    for c in decision:
        check_decision_chain(c, ch[c], v6, bypass, ctx)
    # every chain that can divert is one of the checked decision chains or a pure target chain
    targets = {'homeproxy_redirect_proxy', 'homeproxy_redirect_proxy_port', 'homeproxy_mangle_tproxy', 'homeproxy_mangle_tproxy_port',
               'homeproxy_mangle_mark', 'homeproxy_mangle_tun_mark', 'homeproxy_redirect_lanac', 'homeproxy_mangle_lanac',
               'dstnat', 'mangle_prerouting', 'mangle_output', 'homeproxy_output_redir'}
    for c, rules in ch.items():
        if c in decision or c in targets:
            continue
        assert not any(DIVERT.search(r) for r in rules), (ctx, 'unchecked chain diverts traffic', c)
    return ch


CONTROLS = {
    'plain': {},
    'acl': {
        'lan_proxy_mode': 'except_listed', 'lan_direct_ipv4_ips': ['192.168.1.9'], 'lan_direct_mac_addrs': ['00:11:22:33:44:55'],
        'lan_global_proxy_mac_addrs': ['aa:bb:cc:dd:ee:ff'], 'lan_global_proxy_ipv4_ips': ['192.168.1.50'],
        'lan_global_proxy_ipv6_ips': ['2408:8000::50/128'],
        'lan_gaming_mode_ipv4_ips': ['192.168.1.60'], 'lan_gaming_mode_mac_addrs': ['aa:bb:cc:dd:ee:01'],
        'wan_proxy_ipv4_ips': ['1.2.3.4'], 'wan_proxy_ipv6_ips': ['2001:4860::8888'],
        'wan_direct_ipv4_ips': ['8.8.4.4'], 'wan_direct_ipv6_ips': ['2001:4860::8844'],
        'listen_interfaces': ['br-lan'],
    },
    'listed': {'lan_proxy_mode': 'listed_only', 'lan_proxy_ipv4_ips': ['192.168.1.70'], 'lan_proxy_mac_addrs': ['aa:bb:cc:dd:ee:02']},
}

with tempfile.TemporaryDirectory(prefix='hp-nft-order-') as tmp:
    root = pathlib.Path(tmp); res = root / 'res'; res.mkdir()
    (res / 'china_ip4.txt').write_text('1.0.1.0/24\n1.0.2.0/23\n36.0.0.0/10\n999.1.1.1/8\n1.2.3.4/33\n0.0.0.0/0\n1.2.3.0/7\n'
                                       '2400:1::/32\n110.0.0.1/8\n')
    (res / 'china_ip6.txt').write_text('2400:3200::/32\n240e::/18\n2408:8000::/20\n2400::/8\n::/0\n1.2.3.0/24\n'
                                       'zz::/32\n2001:250::1/32\n')
    (res / 'china_ip_manual.txt').write_text('# HP_CN_IP_MANUAL_V3\n203.0.113.7/24\n2001:db9::/32\n10.0.0.0/7\n2400::/15\n')
    loaded = 0
    renders = []
    for mode, v6, bypass, ctl, ts in itertools.product(('redirect_tproxy', 'redirect_tun', 'tun'), (True, False), (True, False),
                                                        CONTROLS, (False, True)):
        cfg = {'routing_mode': 'bypass_mainland_china', 'proxy_mode': mode, 'ipv6_support': '1' if v6 else '0',
               'bypass_china_ip': '1' if bypass else '0', 'reject_quic': '1'}
        ctx = f'{mode} v6={v6} bypass={bypass} acl={ctl} tailscale={ts}'
        out = render(root, cfg, CONTROLS[ctl], ts)
        check(out, mode, v6, bypass, ctx)
        renders.append((ctx, out))
    print(f'PASS nft order: {len(renders)} renderings (Redirect/TProxy/TUN/OUTPUT x IPv6 x bypass x ACL x tailnet): '
          'China v4/v6 return before every core divert, router-local + reply-direction never diverted')

    # Lists were validated: only real CIDRs of the right family with prefix in range, host bits cleared.
    out = render(root, {'proxy_mode': 'redirect_tproxy', 'ipv6_support': '1'}, {})
    e4, e6 = set_elems(out, 'homeproxy_mainland_addr_v4'), set_elems(out, 'homeproxy_mainland_addr_v6')
    assert e4 == ['1.0.1.0/24', '1.0.2.0/23', '36.0.0.0/10', '110.0.0.0/8', '203.0.113.0/24'], e4
    assert e6 == ['2400:3200::/32', '240e::/18', '2408:8000::/20', '2001:250::/32', '2001:db9::/32'], e6
    print('PASS China lists: malformed, wrong-family and over-broad rows dropped (v4 </8, v6 </12 generated, </16 manual), host bits cleared')

    # HP_WAN_PROXY_NODE_AUTO_V1: node server addresses join the wan_proxy sets, so a
    # node inside a mainland CIDR is still proxied. Domain nodes stay with the nftset lists.
    nodes = [
        {'type': 'masque', 'address': '103.192.212.176'},
        {'type': 'masque', 'address': '103.192.212.176', 'masque_json': '{"server":"103.192.212.176","server_port":443}'},
        {'type': 'shadowsocks', 'address': '2001:db8::7'},
        {'type': 'vmess', 'address': 'node.example.com'},
        {'address': '9.9.9.9'},
    ]
    out = render(root, {'proxy_mode': 'redirect_tproxy', 'ipv6_support': '1'},
                 {'wan_proxy_ipv4_ips': ['1.2.3.4']}, nodes=nodes)
    w4, w6 = set_elems(out, 'homeproxy_wan_proxy_addr_v4'), set_elems(out, 'homeproxy_wan_proxy_addr_v6')
    assert w4 == ['1.2.3.4', '103.192.212.176'], w4
    assert w6 == ['2001:db8::7'], w6
    print('PASS node addresses: literal IPv4/IPv6 and masque_json server join wan_proxy sets (deduplicated); domain and untyped entries stay out')

    # Empty and missing IPv6 list: empty set, still a valid ruleset, IPv6 rules intact.
    for state in ('empty', 'missing'):
        if state == 'empty':
            (res / 'china_ip6.txt').write_text('')
        else:
            (res / 'china_ip6.txt').unlink()
        (res / 'china_ip_manual.txt').write_text('203.0.113.0/24\n')
        out = render(root, {'proxy_mode': 'redirect_tproxy', 'ipv6_support': '1'}, {})
        assert set_elems(out, 'homeproxy_mainland_addr_v6') == [], state
        (res / 'china_ip_manual.txt').write_text(''); (res / 'china_ip4.txt').write_text('')
        out2 = render(root, {'proxy_mode': 'tun', 'ipv6_support': '1'}, {})
        assert set_elems(out2, 'homeproxy_mainland_addr_v4') == [] and set_elems(out2, 'homeproxy_mainland_addr_v6') == [], state
        renders.append(('both lists ' + state, out2))
        check(out, 'redirect_tproxy', True, True, 'v6 list ' + state)
        renders.append(('v6 list ' + state, out))
    print('PASS empty/missing china_ip6.txt: empty IPv6 set rendered, reload-safe, IPv6 China return rules kept')

    def namespace_prefix():
        candidates = []
        if shutil.which('unshare'):
            candidates.append(['unshare', '-Urn'])
            if shutil.which('sudo'):
                candidates.append(['sudo', '-n', 'unshare', '-n'])
        errors = []
        for prefix in candidates:
            probe = subprocess.run(prefix + ['true'], capture_output=True, text=True)
            if probe.returncode == 0:
                return prefix, ''
            detail = (probe.stderr or probe.stdout).strip().replace('\n', ' ')[:180]
            errors.append(f"{' '.join(prefix)}: {detail}")
        return None, '; '.join(errors)

    NS, NS_ERROR = namespace_prefix() if NFT else (None, '')
    if NFT and NS:
        base = ('table inet fw4 {\n chain dstnat { type nat hook prerouting priority dstnat; }\n'
                ' chain mangle_prerouting { type filter hook prerouting priority mangle; }\n'
                ' chain mangle_output { type route hook output priority mangle; }\n')
        def kernel_has(rule):
            f = root / 'probe.nft'
            f.write_text('table inet probe {\n chain c { type filter hook prerouting priority mangle; %s }\n}\n' % rule)
            return subprocess.run(NS + [NFT, '-f', str(f)], capture_output=True).returncode == 0
        missing = [k for k, rule in (('fib', 'fib daddr type local return'),
                                      ('tproxy', 'meta l4proto udp tproxy ip to 127.0.0.1:1 accept')) if not kernel_has(rule)]
        if missing:
            # The rule text is still parsed by nft; only the kernel object is replaced.
            print('NOTE host kernel lacks nft', '/'.join(missing), '- those expressions are stubbed for the load test')
        def stub(out):
            if 'fib' in missing:
                out = out.replace('fib daddr type local counter return', 'meta l4proto != 255 counter return')
            if 'tproxy' in missing:
                out = re.sub(r'tproxy ip6? to \S+ ', '', out)
            return out
        for i, (ctx, out) in enumerate(renders):
            out = stub(out)
            f = root / f'load{i}.nft'
            f.write_text(base + '}\ntable inet fw4 {\n' + out + '\n}\n')
            p = subprocess.run(NS + [NFT, '-f', str(f)], capture_output=True, text=True)
            assert p.returncode == 0, (ctx, p.stderr[-2000:])
            loaded += 1
        # fw4 includes /etc/nftables.d/*.nft INSIDE "table inet fw4 { ... }"
        # Give the generator the exact rooted filesystem layout it uses on-router.
        # Do not rewrite shell source literals: the generator derives both D and R
        # from HP_BLACKHOLE_ROOT, so stale string replacements silently hit /etc.
        bh = root / 'bh'
        resources = bh / 'etc/homeproxy/resources'
        nft_dir = bh / 'etc/nftables.d'
        fakebin = bh / 'bin'
        resources.mkdir(parents=True)
        nft_dir.mkdir(parents=True)
        fakebin.mkdir(parents=True)
        (resources / 'china_ip4.txt').write_text('1.0.1.0/24\n36.0.0.0/10\n1.0.1.0/24\n0.0.0.0/0\n')
        (resources / 'china_ip6.txt').write_text('2400:3200::/32\n2400:3200::/32\n::/0\n')

        # The generator must call nft -c before replacing the file. Mock only
        # this preflight command; the generated include is subsequently loaded
        # by the real nft binary inside the network namespace below.
        nft_mock = fakebin / 'nft'
        nft_mock.write_text("""#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = "-c" ] && [ "$2" = "-f" ] || exit 2
[ -s "$3" ] || exit 3
grep -q '^table inet hp_blackhole_check {' "$3" || exit 4
exit 0
""")
        nft_mock.chmod(0o755)
        env = os.environ.copy()
        env['HP_BLACKHOLE_ROOT'] = str(bh)
        env['PATH'] = str(fakebin) + os.pathsep + env.get('PATH', '')
        script = BLACKHOLE.read_text()
        p = subprocess.run(['sh', '-c', script], env=env, capture_output=True, text=True)
        assert p.returncode == 0, p.stderr
        inc_path = nft_dir / 'hp-blackhole.nft'
        assert inc_path.is_file(), (p.stdout, p.stderr, str(inc_path))
        inc = inc_path.read_text()
        assert 'table inet' not in inc, inc
        print('PASS blackhole generator: HP_BLACKHOLE_ROOT isolates output under the temporary root')
        assert '0.0.0.0/0' not in inc and '::/0' not in inc, inc
        # Also assert the textual list format so a fake preflight nft cannot
        # hide empty CIDR tokens; the real nft load below remains authoritative.
        assert 'elements = { 1.0.1.0/24, 36.0.0.0/10 }' in inc, inc
        assert 'elements = { 2400:3200::/32 }' in inc, inc
        assert not re.search(r'elements = \{\s*,|,\s*\}', inc), inc
        f = root / 'bh.nft'
        f.write_text('table inet fw4 {\n include "%s"\n chain forward { type filter hook forward priority filter; }\n}\n' % inc_path)
        p = subprocess.run(NS + [NFT, '-f', str(f)], capture_output=True, text=True)
        assert p.returncode == 0, ('blackhole include must be valid inside table inet fw4', p.stderr[-1500:], inc)
        lst = subprocess.run(NS + ['sh', '-c', f'{NFT} -f {f} && {NFT} list chain inet fw4 hp_blackhole_fwd'],
                             capture_output=True, text=True)
        assert lst.returncode == 0 and 'drop' in lst.stdout and '@hp_blackhole_cn6' in lst.stdout, lst.stdout + lst.stderr
        print(f'PASS real nft: {loaded} renderings loaded; fail-closed blackhole loads inside table inet fw4')
    elif NFT:
        print('SKIP real nft kernel load: runner forbids user/network namespaces; all nft render/order assertions above still ran')
        if NS_ERROR:
            print('NOTE namespace probe:', NS_ERROR)
    else:
        print('SKIP real nft load (set HP_TEST_NFT)')
