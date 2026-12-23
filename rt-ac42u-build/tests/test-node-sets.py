#!/usr/bin/env python3
"""HP_NODE_DOMAIN_SETS_V1: the installed hp_node_sets.uc turns node host names
into dnsmasq nftset lines for homeproxy_wan_proxy_addr_v4/v6.

Checked with the firmware ucode and a stand-in uci module:
  * host names from node `address` and from `masque_json.server` are emitted;
  * a name is emitted once, lower case, without a trailing dot or `:port`;
  * literal addresses, sections without a `type`, single-label names and names
    with characters dnsmasq would reject are skipped;
  * the IPv6 nftset is added only when ipv6_support=1;
  * the installed init script writes them to node_sets.conf and the fail-open
    guard moves that file with redirect-dns.conf / proxy_list.conf.

Needs HP_STAGE_DIR, UCODE and UCODE_LIB, like the other stage tests.
"""
import json, os, pathlib, re, subprocess, tempfile

STAGE = pathlib.Path(os.environ['HP_STAGE_DIR'])
SCRIPT = STAGE / 'etc/homeproxy/scripts/hp_node_sets.uc'
INIT = STAGE / 'etc/init.d/homeproxy'
GUARD = STAGE / 'etc/homeproxy/scripts/hp_guard.sh'
UCODE = os.environ.get('UCODE', 'ucode')
LIB = os.environ.get('UCODE_LIB', '')

assert SCRIPT.is_file(), SCRIPT
assert os.access(SCRIPT, os.X_OK), f'{SCRIPT} is not executable'
init_text = INIT.read_text(encoding='utf-8')
assert 'HP_NODE_DOMAIN_SETS_V1' in init_text, 'init script does not call hp_node_sets.uc'
assert re.search(r'ucode -S "\$HP_DIR/scripts/hp_node_sets\.uc" > "\$DNSMASQ_DIR/node_sets\.conf"', init_text), \
    'init script must write the nftset lines to node_sets.conf'
assert 'for hp_f in redirect-dns.conf proxy_list.conf node_sets.conf; do' in init_text, \
    'fail-open guard must move node_sets.conf with the other dnsmasq files'
assert 'for f in redirect-dns.conf proxy_list.conf node_sets.conf; do' in GUARD.read_text(encoding='utf-8'), \
    'hp_guard.sh fail-open lists must include node_sets.conf'
assert init_text.index('HP_NODE_DOMAIN_SETS_V1') < init_text.index('hp_fail_closed; then', init_text.index('HP_NODE_DOMAIN_SETS_V1')), \
    'node nftset lines must be written before the fail-open / fail-closed DNS switch'

NODES = [
    {'type': 'vless', 'address': 'Node.Example.COM.'},
    {'type': 'vless', 'address': 'dup.example.com'},
    {'type': 'vless', 'address': 'dup.example.com'},
    {'type': 'vless', 'address': '  spaced.example.com  '},
    {'type': 'vless', 'address': 'port.example.com:8443'},
    {'type': 'masque', 'address': '', 'masque_json': '{"server":"json.example.org","server_port":443}'},
    {'type': 'masque', 'address': '103.192.212.176', 'masque_json': '{"server":"103.192.212.176"}'},
    {'type': 'shadowsocks', 'address': '[2001:db8::7]'},
    {'type': 'vless', 'address': 'labelonly'},
    {'type': 'vless', 'address': 'bad_host.example.com'},
    {'type': 'vless', 'address': 'double..dot.example.com'},
    {'address': 'untyped.example.com'},
    {'type': '', 'address': 'emptytype.example.com'},
]


def render(nodes, v6):
    m = pathlib.Path(TMP, 'mod'); m.mkdir(exist_ok=True)
    db = {'config': {'ipv6_support': '1' if v6 else '0'}}
    for i, n in enumerate(nodes):
        db['node%d' % i] = dict(n, **{'.type': 'node'})
    (m / 'uci.uc').write_text(
        "import { readfile } from 'fs';\n"
        "export function cursor() { const db = json(readfile('%s'));\n"
        " return { load: function() { return true; }, get: function(n, s, o) { return db[s]?.[o]; },\n"
        "   foreach: function(n, t, cb) { for (let k in db) if (db[k] && db[k]['.type'] === t) cb(db[k], k); } }; }\n"
        % json.dumps(db).replace('\\', '\\\\').replace("'", "\\'").replace('%', '%%'))
    args = [UCODE, '-L', str(m)] + (['-L', LIB] if LIB else []) + [str(SCRIPT)]
    p = subprocess.run(args, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    return p.stdout.splitlines()


with tempfile.TemporaryDirectory(prefix='hp-node-sets-') as TMP:
    want4 = 'nftset=/%s/4#inet#fw4#homeproxy_wan_proxy_addr_v4'
    want_both = want4 + ',6#inet#fw4#homeproxy_wan_proxy_addr_v6'
    names = ['dup.example.com', 'json.example.org', 'node.example.com', 'port.example.com', 'spaced.example.com']
    got = render(NODES, True)
    assert got == [want_both % n for n in names], got
    got = render(NODES, False)
    assert got == [want4 % n for n in names], got
    assert render([], True) == [], 'empty config must print nothing'
    assert render([{'address': 'untyped.example.com'}], True) == [], 'untyped nodes must print nothing'
    print('PASS node domain sets: host names (address + masque_json server) deduplicated and validated; '
          'IPv6 nftset only with ipv6_support=1; init writes node_sets.conf and the fail-open guard moves it')
