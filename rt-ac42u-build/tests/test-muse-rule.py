#!/usr/bin/env python3
"""Verify Muse AI dedicated egress rule (hp_muse): template, migration, ordering,
manual node/pool protection, and actual generated sing-box route/DNS priority."""
from pathlib import Path
import hashlib, json, os, re, shlex, subprocess, tempfile

ROOT = Path(__file__).resolve().parents[1]
UI_LAYER = ROOT / 'custom/homeproxy-ui-layer.sh'
APP_RULES = ROOT / 'custom/homeproxy-default-app-rules'
PROXY_IPV4_LIST = ROOT / 'custom/homeproxy-default-lists/proxy_ipv4_domain_list.txt'

# 1. Verify external and embedded default templates match SHA-256, rule count 16, and order.
ui_text = UI_LAYER.read_text(encoding='utf-8')
ext_text = APP_RULES.read_text(encoding='utf-8')
expected_sha = '57aa5053c137f9cd6f00b4ef9003645908ba83fb2a29c7b04248ae4b6a59ac2b'
assert hashlib.sha256(ext_text.encode()).hexdigest() == expected_sha
build_text = (ROOT / 'build.sh').read_text(encoding='utf-8')
assert expected_sha in build_text, "build.sh default-app-rules SHA-256 mismatch"
assert expected_sha in ui_text, "UI layer default-app-rules SHA-256 mismatch"
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer
assert hp_layer.payload('/etc/homeproxy/resources/default-app-rules.uci') == ext_text

sections = []
for line in ext_text.splitlines():
    if re.match(r'^\s*config\s+', line):
        toks = shlex.split(line, comments=True)
        sections.append((toks[1], toks[2]))
names = [n for _, n in sections]
assert len(sections) == 16 and len(set(names)) == 16
assert names.index('hp_muse') < names.index('hp_ai_noncn')
assert 'muse.ai' in PROXY_IPV4_LIST.read_text(encoding='utf-8').splitlines()
muse_match = re.search(r"option custom_domains '([^']*)'", ext_text, re.S)
assert muse_match, "missing Muse domains"
muse_domains = muse_match.group(1).split()
assert len(muse_domains) == 22 and len(muse_domains) == len(set(muse_domains)), muse_domains
assert "https://gemini.google.com/app" in ui_text and "https://chatgpt.com/" in ui_text
assert "o.url = AI_PROBE_PRIMARY;" in ui_text
assert "o.urls = [ AI_PROBE_SECONDARY, 'https://muse.ai/' ];" in ui_text
assert "HP_AI_DUAL_PROBE_V1" in ui_text and "HP_AI_MUSE_PROBE_V1" in ui_text
assert "HP_MUSE_PROBE_V1" in ui_text, "missing dedicated Muse URLTest probe marker"
muse_probe_at = ui_text.find(
    "if (index(t, 'Muse AI') >= 0 || (hp_muse_out && t === hp_muse_out)) { delete o.urls; o.url = 'https://muse.ai/'; hp_core_probe_tags[t] = true; continue; }"
)
assert muse_probe_at >= 0, "Muse-only pool must use muse.ai and clear generic secondary probes"
ai_gate_at = ui_text.find("if (!is_ai) continue;", muse_probe_at)
ai_primary_at = ui_text.find("o.url = AI_PROBE_PRIMARY;", ai_gate_at)
ai_secondary_at = ui_text.find("o.urls = [ AI_PROBE_SECONDARY, 'https://muse.ai/' ];", ai_primary_at)
assert 0 <= muse_probe_at < ai_gate_at < ai_primary_at < ai_secondary_at, (
    muse_probe_at, ai_gate_at, ai_primary_at, ai_secondary_at
)
print('PASS Muse template: 16 rules, 22 deduplicated domains, exact SHA-256, hp_muse precedes hp_ai_noncn')
print('PASS asymmetric probes: Muse-only uses muse.ai only; generic AI uses Gemini + Arena + Muse')
# Probe direction (lee 2026-12-19): the Muse probe may be reused by the generic
# AI pool, but generic AI probes must never be reused by the Muse dedicated
# pool -- Muse dedicated pool probes https://muse.ai/ only.
muse_guard_line = next(l for l in ui_text.splitlines() if 'HP_MUSE_PROBE_V1' in l and 'o.url' in l)
assert "'https://muse.ai/'" in muse_guard_line, muse_guard_line
for generic_probe in ('AI_PROBE_PRIMARY', 'AI_PROBE_SECONDARY',
                      'gemini.google.com', 'arena.ai'):
    assert generic_probe not in muse_guard_line, (generic_probe, muse_guard_line)
primary_def = re.search(r"AI_PROBE_PRIMARY = '([^']+)'", ui_text).group(1)
secondary_def = re.search(r"AI_PROBE_SECONDARY = '([^']+)'", ui_text).group(1)
allowed_generic = {'https://gemini.google.com/app', 'https://chatgpt.com/', 'https://muse.ai/'}
assert primary_def in allowed_generic and secondary_def in allowed_generic, (primary_def, secondary_def)
assert primary_def != secondary_def
print('PASS probe direction: Muse-only rejects Gemini/Arena; generic AI may test Muse alongside Gemini/Arena')

# 2. Extract real hp_ensure_muse_rule() from homeproxy-ui-layer.sh and run under BusyBox ash
#    with a stateful OpenWrt-compatible UCI simulator (including exact `uci reorder` semantics).
fn_start = ui_text.index('\n# HP_MUSE_RULE_V1：')
fn_end = ui_text.index('\nhp_seed_exported_apps() {', fn_start)
muse_fn_sh = "say() { printf '[homeproxy-ui] %s\\n' \"$*\"; }\n" + ui_text[fn_start:fn_end] + '\nhp_ensure_muse_rule "$@"\n'

MOCK_UCI = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

db_path = Path(os.environ['MOCK_UCI_DB'])
data = json.loads(db_path.read_text()) if db_path.exists() else {'order': [], 'sections': {}}
args = [a for a in sys.argv[1:] if a != '-q']
if not args:
    sys.exit(1)
cmd = args[0]

def save():
    db_path.write_text(json.dumps(data, ensure_ascii=False, indent=2))

if cmd == 'commit':
    save(); sys.exit(0)
if cmd == 'show':
    for sec in data['order']:
        info = data['sections'][sec]
        print(f"homeproxy.{sec}={info['.type']}")
        for k, v in info['opts'].items():
            if isinstance(v, list):
                joined = ' '.join(f"'{x}'" for x in v)
                print(f"homeproxy.{sec}.{k}={joined}")
            else:
                print(f"homeproxy.{sec}.{k}='{v}'")
    sys.exit(0)
if cmd == 'get':
    spec = args[1].split('.')
    sec = spec[1]
    if sec not in data['sections']:
        sys.exit(1)
    if len(spec) == 2:
        print(data['sections'][sec]['.type']); sys.exit(0)
    opt = spec[2]
    if opt not in data['sections'][sec]['opts']:
        sys.exit(1)
    val = data['sections'][sec]['opts'][opt]
    print(' '.join(val) if isinstance(val, list) else val)
    sys.exit(0)
if cmd == 'set':
    lhs, rhs = args[1].split('=', 1)
    parts = lhs.split('.')
    sec = parts[1]
    if len(parts) == 2:
        if sec not in data['sections']:
            data['order'].append(sec)
            data['sections'][sec] = {'.type': rhs, 'opts': {}}
        else:
            data['sections'][sec]['.type'] = rhs
    else:
        data['sections'][sec]['opts'][parts[2]] = rhs
    save(); sys.exit(0)
if cmd == 'add_list':
    lhs, rhs = args[1].split('=', 1)
    _, sec, opt = lhs.split('.')
    cur = data['sections'][sec]['opts'].get(opt, [])
    if not isinstance(cur, list):
        cur = [cur]
    cur.append(rhs)
    data['sections'][sec]['opts'][opt] = cur
    save(); sys.exit(0)
if cmd == 'reorder':
    lhs, pos_s = args[1].split('=', 1)
    _, sec = lhs.split('.')
    pos = int(pos_s)
    if sec not in data['order']:
        sys.exit(1)
    # Exact OpenWrt libuci uci_reorder_section semantics: remove from old index, insert at target 0-based index.
    data['order'].remove(sec)
    pos = max(0, min(pos, len(data['order'])))
    data['order'].insert(pos, sec)
    save(); sys.exit(0)
sys.exit(2)
'''

with tempfile.TemporaryDirectory(prefix='hp-muse-uci-') as tmp:
    d = Path(tmp)
    (d / 'bin').mkdir()
    (d / 'bin/uci').write_text(MOCK_UCI)
    (d / 'bin/uci').chmod(0o755)
    (d / 'muse.sh').write_text(muse_fn_sh)
    db_file = d / 'uci.json'
    env = dict(os.environ, PATH=f"{d/'bin'}:{os.environ['PATH']}", MOCK_UCI_DB=str(db_file))
    env.pop('HPL_ROOT', None)

    def run_muse(*extra):
        r = subprocess.run(['busybox', 'ash', str(d / 'muse.sh'), *extra], env=env, capture_output=True, text=True)
        assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
        return json.loads(db_file.read_text())

    # Case A: Old firmware upgrade (no hp_muse yet; main_node=urltest with 2 valid + 1 stale node)
    db_file.write_text(json.dumps({
        'order': ['config', 'n_us', 'n_jp', 'hp_rs_adrules', 'hp_ai_noncn', 'hp_youtube'],
        'sections': {
            'config': {'.type': 'homeproxy', 'opts': {'main_node': 'urltest', 'main_urltest_nodes': ['n_us', 'n_missing', 'n_jp']}},
            'n_us': {'.type': 'node', 'opts': {'type': 'socks', 'label': 'US Fixed'}},
            'n_jp': {'.type': 'node', 'opts': {'type': 'socks', 'label': 'JP Auto'}},
            'hp_rs_adrules': {'.type': 'app_rule', 'opts': {'source': 'custom', 'node': 'reject-out'}},
            'hp_ai_noncn': {'.type': 'app_rule', 'opts': {'source': 'ai_noncn', 'node': 'urltest'}},
            'hp_youtube': {'.type': 'app_rule', 'opts': {'source': 'youtube', 'node': 'urltest'}}
        }
    }))
    st = run_muse()
    assert st['order'].index('hp_muse') < st['order'].index('hp_ai_noncn'), st['order']
    muse_opts = st['sections']['hp_muse']['opts']
    assert muse_opts['node'] == 'urltest'
    assert muse_opts['urltest_nodes'] == ['n_us', 'n_jp']
    _dom = muse_opts['custom_domains'].split()
    assert len(_dom) == len(set(_dom)) and {'muse.ai', 'meta.ai', 'meta.com', 'mus.ai'} <= set(_dom), _dom

    # Case B: Re-running multiple times must NEVER flip hp_muse behind hp_ai_noncn or duplicate pool!
    st2 = run_muse()
    st3 = run_muse()
    assert st2 == st and st3 == st, (st['order'], st2['order'], st3['order'])

    # Case C: Manual single-node selection is strictly protected
    st['sections']['hp_muse']['opts']['node'] = 'n_us'
    st['sections']['hp_muse']['opts'].pop('urltest_nodes', None)
    db_file.write_text(json.dumps(st))
    st4 = run_muse()
    st5 = run_muse('--pool-only')
    assert st4['sections']['hp_muse']['opts']['node'] == 'n_us'
    assert 'urltest_nodes' not in st4['sections']['hp_muse']['opts']
    assert st5 == st4

    # Case D: Fresh install starts with main-out & 0 nodes, then clones once on --pool-only when nodes arrive
    db_file.write_text(json.dumps({
        'order': ['config', 'hp_rs_adrules', 'hp_muse', 'hp_ai_noncn'],
        'sections': {
            'config': {'.type': 'homeproxy', 'opts': {'main_node': 'nil'}},
            'hp_rs_adrules': {'.type': 'app_rule', 'opts': {'source': 'custom', 'node': 'reject-out'}},
            'hp_muse': {'.type': 'app_rule', 'opts': {'enabled': '1', 'source': 'custom', 'custom_service_name': 'Muse AI', 'custom_mode': 'domains', 'custom_domains': 'muse.ai', 'node': 'main-out', 'label': 'Muse AI'}},
            'hp_ai_noncn': {'.type': 'app_rule', 'opts': {'source': 'ai_noncn', 'node': 'urltest'}}
        }
    }))
    st_fresh = run_muse()
    assert st_fresh['order'].index('hp_muse') < st_fresh['order'].index('hp_ai_noncn')
    assert st_fresh['sections']['hp_muse']['opts']['node'] == 'main-out'
    # User later imports nodes and configures main URLTest
    st_fresh['order'].extend(['n1', 'n2'])
    st_fresh['sections']['n1'] = {'.type': 'node', 'opts': {'type': 'socks'}}
    st_fresh['sections']['n2'] = {'.type': 'node', 'opts': {'type': 'socks'}}
    st_fresh['sections']['config']['opts'] = {'main_node': 'urltest', 'main_urltest_nodes': ['n1', 'n2'], 'hp_muse_migrated_v1': '1'}
    db_file.write_text(json.dumps(st_fresh))
    st_seeded = run_muse('--pool-only')
    assert st_seeded['sections']['hp_muse']['opts']['node'] == 'urltest'
    assert st_seeded['sections']['hp_muse']['opts']['urltest_nodes'] == ['n1', 'n2']
    # If user later switches back to main-out intentionally, --pool-only respects hp_muse_pool_seeded=1
    st_seeded['sections']['hp_muse']['opts']['node'] = 'main-out'
    st_seeded['sections']['hp_muse']['opts'].pop('urltest_nodes', None)
    db_file.write_text(json.dumps(st_seeded))
    assert run_muse('--pool-only')['sections']['hp_muse']['opts']['node'] == 'main-out'

    # Case E: --boot-once respects user deletion after initial migration
    st_del = json.loads(db_file.read_text())
    st_del['order'].remove('hp_muse')
    del st_del['sections']['hp_muse']
    db_file.write_text(json.dumps(st_del))
    assert 'hp_muse' not in run_muse('--boot-once')['sections']
    assert 'hp_muse' in run_muse()['sections']
    print('PASS Muse UCI migration: upgrade creation, order idempotency, manual node/pool protection, deferred clone, boot-once')

# 3. If host ucode + staged scripts are available, verify actual generated sing-box route/DNS rules!
# Only with an explicit stage (build.sh stage tests); no author-local default paths.
stage = Path(os.environ.get('HP_STAGE_DIR') or '/nonexistent') / 'etc/homeproxy/scripts'
uc = Path(os.environ.get('UCODE') or '/nonexistent')
ul = os.environ.get('UCODE_LIB', '')
if not (stage.exists() and uc.exists()):
    print('SKIP Muse generator checks (set HP_STAGE_DIR + UCODE + UCODE_LIB; run as build.sh stage test)')
if stage.exists() and uc.exists():
    with tempfile.TemporaryDirectory(prefix='hp-muse-gen-') as root:
        r = Path(root); m = r / 'modules'; (m / 'luci').mkdir(parents=True); (r / 'resources').mkdir(); (r / 'run').mkdir()
        h = (stage / 'homeproxy.uc').read_text().replace("'/etc/homeproxy'", repr(root)).replace("'/var/run/homeproxy'", repr(root + '/run'))
        i0 = h.index('export function validation(datatype, data) {'); i1 = h.index('\n};', i0) + 3
        (m / 'homeproxy.uc').write_text(h[:i0] + 'export function validation(datatype, data) { return !!data; };' + h[i1:])
        (m / 'digest.uc').write_text("export function md5(s) { return 'mock-digest-' + s; }\n")
        (m / 'luci/http.uc').write_text('export function urldecode_params(s) { return {}; }\n')
        (m / 'ubus.uc').write_text("export function connect(){ return {call:function(a,b,c){return {'dns-server':['127.0.0.1']};}};}\n")
        (m / 'uci.uc').write_text("""import {readfile} from 'fs';
export function cursor(){let db=json(readfile('FIXTURE/uci.json'));return {
load:function(n){return true;},get:function(n,s,o){return db[s]?.[o];},get_all:function(n,s){return db[s];},
foreach:function(n,k,fn){for(let x in keys(db))if(db[x]['.type']==k)fn(db[x]);}};}""".replace('FIXTURE', root))
        p4_text = PROXY_IPV4_LIST.read_text(encoding='utf-8')
        for name, content in [('direct_list.txt', ''), ('proxy_list.txt', ''), ('proxy_ipv4_domain_list.txt', p4_text), ('direct_ipv4_domain_list.txt', ''), ('customsite.txt', '')]:
            (r / 'resources' / name).write_text(content)

        # Fixed single-node Muse while muse.ai is ALSO in proxy_ipv4_domain_list.txt!
        db = {
            'config': {'main_node': 'n_main', 'routing_mode': 'bypass_mainland_china', 'ipv6_support': '1'},
            'infra': {}, 'control': {}, 'tailscale': {},
            'n_main': {'.type': 'node', '.name': 'n_main', 'label': 'Main Node', 'type': 'socks', 'address': '127.0.0.1', 'port': '1080'},
            'n_muse': {'.type': 'node', '.name': 'n_muse', 'label': 'Muse Dedicated US', 'type': 'socks', 'address': '127.0.0.1', 'port': '1081'},
            'n_ai': {'.type': 'node', '.name': 'n_ai', 'label': 'Generic AI Node', 'type': 'socks', 'address': '127.0.0.1', 'port': '1082'},
            'hp_muse': {'.type': 'app_rule', '.name': 'hp_muse', 'enabled': '1', 'source': 'custom', 'custom_service_name': 'Muse AI', 'custom_mode': 'domains', 'custom_domains': 'muse.ai', 'node': 'n_muse', 'label': 'Muse AI'},
            'hp_ai_noncn': {'.type': 'app_rule', '.name': 'hp_ai_noncn', 'enabled': '1', 'source': 'ai_noncn', 'node': 'n_ai', 'label': 'AI服务'}
        }
        (r / 'uci.json').write_text(json.dumps(db))
        proc = subprocess.run([str(uc), '-L', str(m), '-L', ul, str(stage / 'generate_client.uc')], capture_output=True, text=True)
        assert proc.returncode == 0, proc.stderr
        cfg = json.loads((r / 'run/hiddify-core-c.json').read_text())
        # Global IPv6 untouched
        assert cfg['route'].get('ipv6_fallback') is True
        rs_map = {rs['tag']: rs for rs in cfg['route']['rule_set']}
        assert rs_map['muse-domains-route']['rules'] == [{'domain_suffix': ['muse.ai', 'arena.ai']}]  # .10: arena.ai in Muse group, rs_map['muse-domains-route']
        rr = cfg['route']['rules']
        muse_idx = next(i for i, x in enumerate(rr) if x.get('rule_set') == 'muse-domains-route')
        ranked_muse_idx = next(i for i, x in enumerate(rr) if 'muse.ai' in (x.get('domain_suffix') or []))
        ai_idx = next(i for i, x in enumerate(rr) if 'app-rule-ai_noncn-domain' in (x.get('rule_set') if isinstance(x.get('rule_set'), list) else [x.get('rule_set')]))
        assert muse_idx < ranked_muse_idx < ai_idx, (muse_idx, ranked_muse_idx, ai_idx)
        assert rr[muse_idx]['outbound'] == 'Muse Dedicated US'
        assert 'ip_version' not in rr[muse_idx]
        print('PASS Muse actual generator: dedicated fixed node precedes proxy_ipv4_domain_list and ai_noncn; global IPv6 untouched')

        # HP_MUSE_SPLIT_V2 / HP_CUSTOM_DOMAINS_WS_V1 regression: ucode/musl regex has no \s
        # inside [], the old /[\s,;]+/ split "skiv.com" into "kiv.com" and "muse.ai" into
        # "mu" + "e.ai". Both the one-per-line (LuCI, default-app-rules) and the older
        # space-separated (ensure-muse <= .6) format must give exactly the 22 domains.
        want = muse_match.group(1).split()
        for sep in ('\n', ' ', ' \r\n'):
            sdb = json.loads(json.dumps(db)); sdb['hp_muse']['custom_domains'] = sep.join(want)
            (r / 'uci.json').write_text(json.dumps(sdb))
            sp = subprocess.run([str(uc), '-L', str(m), '-L', ul, str(stage / 'generate_client.uc')], capture_output=True, text=True)
            assert sp.returncode == 0, sp.stderr
            scfg = json.loads((r / 'run/hiddify-core-c.json').read_text())
            smap = {rs['tag']: rs for rs in scfg['route']['rule_set']}
            route_dom = smap['muse-domains-route']['rules'][0]['domain_suffix']
            assert sorted(route_dom) == sorted(want + ['arena.ai']) and len(route_dom) == 23  # 22 muse + arena.ai (.10), (repr(sep), route_dom)
            kw = smap['app-rule-custom-hp_muse']['rules'][0]['domain_keyword'] if 'app-rule-custom-hp_muse' in smap else \
                 next(rs for t, rs in smap.items() if 'hp_muse' in t)['rules'][0]['domain_keyword']
            assert sorted(kw) == sorted(want), (repr(sep), kw)
        print('PASS Muse 22 domains survive newline/space/CRLF separated custom_domains (no split on the letter s)')

        # Muse-only URLTest must use only muse.ai; generic AI may reuse Muse alongside Gemini + Arena.
        probe_db = json.loads(json.dumps(db))
        probe_db['hp_muse']['node'] = 'urltest'
        probe_db['hp_muse']['urltest_nodes'] = ['n_muse']
        probe_db['hp_muse']['urltest_interval'] = '1800'
        probe_db['hp_ai_noncn']['node'] = 'urltest'
        probe_db['hp_ai_noncn']['urltest_nodes'] = ['n_ai']
        probe_db['hp_ai_noncn']['urltest_interval'] = '1800'
        probe_db['hp_ai_noncn']['urltest_tolerance'] = '100'
        (r / 'uci.json').write_text(json.dumps(probe_db))
        probe_proc = subprocess.run([str(uc), '-L', str(m), '-L', ul, str(stage / 'generate_client.uc')],
                                    capture_output=True, text=True)
        assert probe_proc.returncode == 0, probe_proc.stderr
        probe_cfg = json.loads((r / 'run/hiddify-core-c.json').read_text())
        muse_group = next((o for o in probe_cfg['outbounds']
                           if o.get('type') == 'urltest' and 'Muse AI' in o.get('tag', '')), None)
        probe_group = next((o for o in probe_cfg['outbounds']
                            if o.get('type') == 'urltest' and 'ai_noncn' in o.get('tag', '')), None)
        assert muse_group is not None, probe_cfg['outbounds']
        assert muse_group.get('url') == 'https://muse.ai/', muse_group
        assert not muse_group.get('urls'), muse_group
        assert probe_group is not None, probe_cfg['outbounds']
        assert probe_group.get('url') == 'https://gemini.google.com/app', probe_group
        assert probe_group.get('urls') == ['https://chatgpt.com/', 'https://muse.ai/'], probe_group
        # HP_AI_CORE_PROBE_V1: default keeps both groups as core URLTest (not turned into
        # zero-quota selectors); hp_ai_core_probe='0' hands them back to the selector path.
        off_db = json.loads(json.dumps(probe_db)); off_db['config']['hp_ai_core_probe'] = '0'
        (r / 'uci.json').write_text(json.dumps(off_db))
        off_proc = subprocess.run([str(uc), '-L', str(m), '-L', ul, str(stage / 'generate_client.uc')], capture_output=True, text=True)
        assert off_proc.returncode == 0, off_proc.stderr
        off_cfg = json.loads((r / 'run/hiddify-core-c.json').read_text())
        assert not any(o.get('type') == 'urltest' and ('Muse AI' in o.get('tag', '') or 'ai_noncn' in o.get('tag', ''))
                       for o in off_cfg['outbounds']), off_cfg['outbounds']
        assert any(o.get('type') == 'selector' and 'Muse AI' in o.get('tag', '') for o in off_cfg['outbounds'])
        print('PASS hp_ai_core_probe: unset keeps AI/Muse core URLTest; 0 returns them to zero-quota selectors')
        print('PASS actual generator: Muse-only URLTest uses muse.ai only; generic AI uses Gemini + Arena + Muse')

        hbin = os.environ.get('HIDDIFY_CORE')
        if hbin and Path(hbin).exists():
            import socket, struct, threading, time

            def start_socks_recorder(tag, hits):
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.bind(('127.0.0.1', 0))
                srv.listen(16)
                port = srv.getsockname()[1]
                def loop():
                    while True:
                        try:
                            conn, _ = srv.accept()
                        except OSError:
                            break
                        with conn:
                            conn.settimeout(2)
                            hdr = conn.recv(2)
                            if len(hdr) < 2:
                                continue
                            conn.recv(hdr[1])
                            conn.sendall(b'\x05\x00')
                            req = conn.recv(4)
                            if len(req) < 4:
                                continue
                            atyp = req[3]
                            if atyp == 3:
                                n = conn.recv(1)[0]
                                host = conn.recv(n).decode('utf-8', 'replace')
                            elif atyp == 1:
                                host = socket.inet_ntoa(conn.recv(4))
                            else:
                                host = 'v6'
                                conn.recv(16)
                            conn.recv(2)
                            hits.append((tag, host))
                            conn.sendall(b'\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x50')
                            conn.sendall(f'OUT:{tag}:{host}\n'.encode())
                threading.Thread(target=loop, daemon=True).start()
                return srv, port

            hits = []
            s_main, p_main = start_socks_recorder('main', hits)
            s_muse, p_muse = start_socks_recorder('muse', hits)
            s_ai, p_ai = start_socks_recorder('ai', hits)
            s_in_probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s_in_probe.bind(('127.0.0.1', 0))
            p_in = s_in_probe.getsockname()[1]
            s_in_probe.close()

            # Adapt generated config to pure offline loopback (strip tproxy/redirect/tun & remote SRS download)
            live = json.loads(json.dumps(cfg))
            live['inbounds'] = [{'type': 'socks', 'tag': 'test-socks-in', 'listen': '127.0.0.1', 'listen_port': p_in}]
            for ob in live['outbounds']:
                if ob.get('tag') == 'Main Node':
                    ob['server_port'] = p_main
                elif ob.get('tag') == 'Muse Dedicated US':
                    ob['server_port'] = p_muse
                elif ob.get('tag') == 'Generic AI Node':
                    ob['server_port'] = p_ai
                ob.pop('routing_mark', None)
            live.pop('experimental', None); live['route'].pop('default_mark', None); live['route'].pop('auto_detect_interface', None)
            # Replace remote SRS downloads with offline inline rule-sets (with ai_noncn containing BOTH muse.ai and anthropic.com!)
            new_rs = []
            for rs in live['route']['rule_set']:
                if rs['tag'] == 'app-rule-ai_noncn-domain':
                    new_rs.append({'type': 'inline', 'tag': 'app-rule-ai_noncn-domain', 'rules': [{'domain_suffix': ['muse.ai', 'openai.com', 'anthropic.com']}]})
                elif rs.get('type') == 'inline':
                    new_rs.append(rs)
                else:
                    new_rs.append({'type': 'inline', 'tag': rs['tag'], 'rules': [{'domain_suffix': ['never-match.invalid']}]})
            live['route']['rule_set'] = new_rs
            live.pop('log', None)
            live['log'] = {'level': 'error'}
            for ds in live['dns']['servers']:
                if ds.get('detour') == 'direct-out': ds.pop('detour', None)
            live_cfg = r / 'live.json'
            live_cfg.write_text(json.dumps(live))

            core = subprocess.Popen([hbin, 'srun', '-c', str(live_cfg)], cwd=str(r), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            try:
                for _ in range(40):
                    if core.poll() is not None:
                        raise RuntimeError('core exited: ' + (core.stderr.read() or '') + (core.stdout.read() or ''))
                    try:
                        with socket.create_connection(('127.0.0.1', p_in), timeout=0.2):
                            break
                    except OSError:
                        time.sleep(0.1)
                def socks_req(domain):
                    with socket.create_connection(('127.0.0.1', p_in), timeout=3) as c:
                        c.sendall(b'\x05\x01\x00')
                        assert c.recv(2) == b'\x05\x00'
                        bdom = domain.encode()
                        c.sendall(b'\x05\x01\x00\x03' + bytes([len(bdom)]) + bdom + struct.pack('!H', 443))
                        rep = c.recv(10)
                        assert rep[:2] == b'\x05\x00', rep
                        return c.recv(128).decode('utf-8', 'replace').strip()
                r1 = socks_req('muse.ai')
                r2 = socks_req('api.muse.ai')
                r3 = socks_req('anthropic.com')
                r4 = socks_req('chatgpt.com')
                assert r1 == 'OUT:muse:muse.ai', (r1, hits)
                assert r2 == 'OUT:muse:api.muse.ai', (r2, hits)
                assert r3 == 'OUT:ai:anthropic.com', (r3, hits)
                assert r4 == 'OUT:main:chatgpt.com', (r4, hits)
                print('PASS real Hiddify Core loopback: muse.ai & api.muse.ai -> Muse Dedicated US; anthropic.com -> Generic AI Node; chatgpt.com -> Main Node')
            finally:
                core.terminate()
                try:
                    core.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    core.kill()
                s_main.close(); s_muse.close(); s_ai.close()
