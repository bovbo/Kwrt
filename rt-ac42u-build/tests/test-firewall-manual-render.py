#!/usr/bin/env python3
"""Render HomeProxy's real firewall_post.ut after hp_cn_ip_firewall_stage.

Covers a fresh template and the upgrade from the broken V1 block (which was
placed inside the china_ip4/6 loops and never unpacked fw4.parse_subnet()).
The rendered output must carry each valid manual CIDR exactly once per family,
skip comments/invalid/too-broad lines, and (with HP_TEST_NFT + unshare) load
into real nftables.  Needs HP_BASELINE_STAGE_DIR and UTPL (+ UCODE_LIB).
"""
import ipaddress, os, pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
LAYER = (ROOT / 'custom/homeproxy-ui-layer.sh').read_text()
BASE = pathlib.Path(os.environ['HP_BASELINE_STAGE_DIR']) / 'etc/homeproxy/scripts/firewall_post.ut'
UTPL = os.environ.get('UTPL', 'utpl'); LIB = os.environ.get('UCODE_LIB', '')
SHELL = ['busybox', 'ash'] if shutil.which('busybox') else ['sh']

# Exact block shipped by 49db126 (HP_CN_IP_MANUAL_V1), used as an upgrade fixture.
V1 = {4: '''\t\t{# HP_CN_IP_MANUAL_V1: persistent manual IPv4 CIDRs; not auto-pruned. #}
\t\t{% for (let manual_ip in split(readfile(resources_dir + '/china_ip_manual.txt') || '', /[\\r\\n]+/)): %}
\t\t\t{% let manual_subnet = fw4.parse_subnet(trim(manual_ip)); %}
\t\t\t{% if (manual_subnet && manual_subnet.family === 4 && manual_subnet.bits >= 0): %}
\t\t\t\t{{ manual_subnet.addr }}/{{ manual_subnet.bits }},
\t\t\t{% endif %}
\t\t{% endfor %}
'''}
V1[6] = V1[4].replace('IPv4', 'IPv6').replace('family === 4', 'family === 6')


def stage_fn():
    a = LAYER.index('hp_cn_ip_firewall_stage() {')
    b = LAYER.index('\n}\n\n# Best-effort map refresh', a) + 3
    return LAYER[a:b]


def apply_stage(work):
    cmd = 'fail(){ echo "$*" >&2; exit 1; }; say(){ :; }; WORK="$1"\n' + stage_fn() + '\nhp_cn_ip_firewall_stage\n'
    return subprocess.run(SHELL + ['-eu', '-c', cmd, 'x', str(work)], capture_output=True, text=True)


def render(tpl_path, root):
    m = root / 'mod'; m.mkdir(exist_ok=True)
    (m / 'uci.uc').write_text('''export function cursor() { const db = { config: { routing_mode: 'bypass_mainland_china', ipv6_support: '1', proxy_mode: 'redirect_tproxy' } };
 return { load: function() { return true; }, get: function(n, s, o) { return db[s]?.[o]; }, foreach: function() {} }; }\n''')
    (m / 'hpmock.uc').write_text("export function isEmpty(v) { return v == null || v === '' || (type(v) === 'array' && !length(v)); }\n")
    (m / 'fw4.uc').write_text('''return {
 parse_subnet: function(s) { let p = split(s, '/'), a = iptoarr(p[0]); if (!a) return null;
   return [ { family: length(a) == 16 ? 6 : 4, addr: arrtoip(a), mask: null, bits: +(p[1] ?? (length(a) == 16 ? 128 : 32)) } ]; },
 parse_mark: function(s) { return { mark: +s, mask: 0xffffffff }; },
 hex: function(x) { return sprintf('0x%x', x); }
};\n''')
    t = tpl_path.read_text().replace("'/etc/homeproxy/resources'", repr(str(root / 'res'))) \
        .replace("'/etc/homeproxy/scripts/homeproxy.uc'", "'hpmock'")
    (root / 'r.ut').write_text(t)
    args = [UTPL] + (['-L', LIB] if LIB else []) + ['-L', str(m), '-S', str(root / 'r.ut')]
    p = subprocess.run(args, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return p.stdout


def elements(out, name):
    blk = re.search(r'set ' + name + r' \{.*?elements = \{(.*?)\n\t\}\n\}', out, re.S)
    assert blk, name
    return [x.strip().rstrip(',') for x in blk.group(1).split('\n') if x.strip()]


with tempfile.TemporaryDirectory(prefix='hp-fw-manual-') as tmp:
    root = pathlib.Path(tmp); (root / 'res').mkdir()
    (root / 'res/china_ip4.txt').write_text(''.join(f'10.{i // 256}.{i % 256}.0/24\n' for i in range(3000)))
    (root / 'res/china_ip6.txt').write_text(''.join(f'2400:{i:x}::/32\n' for i in range(800)))
    (root / 'res/china_ip_manual.txt').write_text('# HP_CN_IP_MANUAL_V1\n 203.0.113.7/24 \n\n203.0.113.0/24\n2001:db9::1/32\n'
                                                  '0.0.0.0/0\n::/0\nnot-a-cidr\n1.2.3.4/33\n10.0.0.0-10.0.0.5\n198.51.100.1\n')
    base = BASE.read_text()
    # V1 fixture: insert after each `{{ cnipN }},` line exactly like 49db126 did.
    v1 = base.replace('\t\t{{ cnip4 }},\n', '\t\t{{ cnip4 }},\n' + V1[4], 1).replace('\t\t{{ cnip6 }},\n', '\t\t{{ cnip6 }},\n' + V1[6], 1)
    assert v1.count('HP_CN_IP_MANUAL_V1') == 2
    results = {}
    for label, text in (('fresh', base), ('upgrade-from-v1', v1)):
        w = root / label; w.mkdir(); (w / 'firewall_post.ut').write_text(text)
        r = apply_stage(w); assert r.returncode == 0, (label, r.stderr)
        once = (w / 'firewall_post.ut').read_text()
        r = apply_stage(w); assert r.returncode == 0 and (w / 'firewall_post.ut').read_text() == once, (label, 'not idempotent')
        assert once.count("china_ip_manual.txt')") == 1, 'manual list must be read exactly once'
        assert '{# HP_CN_IP_MANUAL_V1:' not in once and 'manual_subnet' not in once
        out = render(w / 'firewall_post.ut', root)
        e4, e6 = elements(out, 'homeproxy_mainland_addr_v4'), elements(out, 'homeproxy_mainland_addr_v6')
        assert len(e4) == 3001 and e4.count('203.0.113.0/24') == 1, e4[-5:]
        assert len(e6) == 801 and e6.count('2001:db9::/32') == 1, e6[-5:]
        for e in e4: assert ipaddress.ip_network(e).version == 4 and ipaddress.ip_network(e).prefixlen >= 8
        for e in e6: assert ipaddress.ip_network(e).version == 6 and ipaddress.ip_network(e).prefixlen >= 16
        results[label] = out
    assert results['fresh'] == results['upgrade-from-v1']
    # Unknown/corrupt shape must fail closed and leave the file untouched.
    w = root / 'corrupt'; w.mkdir(); bad = base.replace('const resources_dir', 'const resources_dirx'); (w / 'firewall_post.ut').write_text(bad)
    assert apply_stage(w).returncode != 0 and (w / 'firewall_post.ut').read_text() == bad
    print('PASS firewall_post.ut manual CIDRs: single read, once per family, V1 upgrade identical, invalid/too-broad skipped, fail-closed')
    nft = os.environ.get('HP_TEST_NFT')
    if nft and shutil.which('unshare'):
        out = results['fresh']
        sets = re.findall(r'(set homeproxy_mainland_addr_v[46] \{.*?\n\}\n)', out, re.S)
        assert len(sets) == 2
        (root / 'sets.nft').write_text('table inet fw4 {\n' + ''.join(sets) + '}\n')
        p = subprocess.run(['unshare', '-Urn', nft, '-c', '-f', str(root / 'sets.nft')], capture_output=True, text=True)
        assert p.returncode == 0, p.stderr
        print('PASS rendered mainland sets accepted by real nftables (nft -c)')
