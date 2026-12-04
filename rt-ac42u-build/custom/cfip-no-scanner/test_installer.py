#!/usr/bin/env python3
"""Offline regression tests. Optional real ucode VM: UCODE=... UCODE_LIB=... .
No external HTTP requests, router firewall changes or real DNS writes.
"""
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import tarfile
import tempfile
import time
import unittest
import zipfile
from steady_patch import VERSION
from release_meta import BASE_VERSION

HERE = Path(__file__).resolve().parent
UCODE = os.environ.get('UCODE')
UCODE_LIB = os.environ.get('UCODE_LIB')


def payload(path):
    blob = re.search(r"<<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF", path.read_text(), re.S)[1]
    with tarfile.open(fileobj=io.BytesIO(base64.b64decode(blob)), mode='r:gz') as tf:
        return {m.name.removeprefix('./'): (m.mode, tf.extractfile(m).read()) for m in tf if m.isfile()}


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)


def vm():
    return [UCODE] + (['-L', UCODE_LIB] if UCODE_LIB else [])


FAKE_CURL = '''#!/usr/bin/env python3
import sys,time,os,json
args=sys.argv[1:]
def arg(k):return args[args.index(k)+1]
mode=os.environ.get('FAKE_MODE','stream')
cap=int(arg('--max-filesize'))
headers=arg('--dump-header')
status='403' if mode=='403' else ('000' if mode=='tls' else '200')
with open(headers,'w') as f:f.write('HTTP/1.1 '+status+' Test\\r\\nContent-Length: '+str(cap)+'\\r\\n\\r\\n')
if os.environ.get('CURL_LOG'):
 with open(os.environ['CURL_LOG'],'a') as f:f.write(json.dumps(args)+'\\n')
sent=0
try:
 if mode not in ('403','tls'):
  start=time.monotonic()
  while time.monotonic()-start<1.9 and sent<cap:
   n=min(cap-sent,65536 if time.monotonic()-start<0.6 else 16384)
   os.write(1,b'x'*n);sent+=n
   time.sleep(0.02 if mode!='short' else 0.0001)
except BrokenPipeError:pass
sys.stderr.write('CFIP_META '+status+' '+str(sent)+' 192.0.2.1\\n')
sys.exit(28 if mode=='timeout' else (60 if mode=='tls' else (22 if mode=='403' else 0)))
'''


class PackageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(['python3', str(HERE / 'build-installer.py')], check=True)
        cls.package = payload(HERE / 'cfip-install.sh')

    def test_package_and_reproducibility(self):
        p = HERE / 'cfip-install.sh'
        before = hashlib.sha256(p.read_bytes()).digest()
        zip_before = (HERE / 'cfip-install-no-scanner.zip').read_bytes()
        subprocess.run(['python3', str(HERE / 'build-installer.py')], check=True)
        self.assertEqual(before, hashlib.sha256(p.read_bytes()).digest())
        self.assertEqual(zip_before, (HERE / 'cfip-install-no-scanner.zip').read_bytes())
        with zipfile.ZipFile(HERE / 'cfip-install-no-scanner.zip') as archive:
            self.assertEqual(archive.namelist(), ['cfip-install.sh'])
            self.assertEqual(archive.read('cfip-install.sh'), p.read_bytes())
        main = self.package['usr/bin/cfip'][1].decode()
        self.assertIn("const VERSION = '" + VERSION + "';", main)
        self.assertIn("print('cfip-backend: ' + VERSION + '\\n');", main)
        self.assertIn('ver: VERSION,', main)
        self.assertIn("log('===== 开始优选（CF 优选 IP [' + VERSION + ']）=====');", main)
        self.assertNotIn('cfip-backend: v11.16.8', main)
        ui = self.package['www/luci-static/resources/view/cfip/main.js'][1].decode()
        menu = self.package['usr/share/luci/menu.d/luci-app-cfip.json'][1].decode()
        self.assertEqual(json.loads(menu)['admin/services/cfip']['title'], 'CF 优选 IP')
        for value in [ui, p.read_text()]:
            self.assertIn('CF 优选 IP [' + VERSION + ']', value)
        self.assertIn('used: exists(inuse, e.ip)', main)
        self.assertNotIn('min2(16, F.need', main)
        self.assertNotIn('min2(32, F.need', main)
        self.assertEqual((HERE / ('CFIP-' + VERSION + '-no-scanner.zip')).read_bytes(), zip_before)
        self.assertEqual(len(self.package), 14)
        self.assertNotIn('usr/bin/mcis', self.package)
        self.assertNotIn('usr/bin/cfip-probe', self.package)
        original = payload(HERE.parent / 'cfip-install.sh')
        for name, entry in original.items():
            if name not in ('usr/bin/mcis', 'usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js', 'usr/share/luci/menu.d/luci-app-cfip.json'):
                self.assertEqual(entry, self.package[name])
        for name in ['cfip-install.sh', 'steady-curl.sh']:
            subprocess.run(['sh', '-n', str(HERE / name)], check=True)

    def test_staged_install_preserves_scanner_and_settings(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            env = dict(os.environ, CFIP_ROOT=td)
            cmd = ['sh', str(HERE / 'cfip-install.sh')]
            p = subprocess.run(cmd, env=env, capture_output=True)
            self.assertEqual(p.returncode, 1)
            self.assertEqual(list(root.iterdir()), [])
            (root / 'usr/bin').mkdir(parents=True)
            (root / 'etc/config').mkdir(parents=True)
            (root / 'tmp').mkdir()
            scanner = root / 'usr/bin/mcis'
            executable(scanner, '#!/bin/sh\nexit 0\n')
            scanner.chmod(0o751)
            before = scanner.stat()
            cfg = root / 'etc/config/cfip'
            cfg.write_text('# user settings\n')
            tools = root / 'tools'
            tools.mkdir()
            executable(tools / 'ucode', '#!/bin/sh\nexit 0\n')
            env['PATH'] = str(tools) + ':' + env['PATH']
            executable(tools / 'date', '#!/bin/sh\ncase "$1" in +%Y.%m.%d) echo 2027.01.05;; +%s) echo 1799107200;; *) exit 1;; esac\n')
            (root / 'tmp/luci-indexcache.test.json').write_text('stale')
            (root / 'tmp/luci-modulecache').mkdir()
            (root / 'tmp/luci-modulecache/old').write_text('stale')
            for _ in range(2):
                p = subprocess.run(cmd, env=env, capture_output=True, text=True)
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            after = scanner.stat()
            self.assertEqual((before.st_mode, before.st_mtime_ns, before.st_ino),
                             (after.st_mode, after.st_mtime_ns, after.st_ino))
            self.assertEqual(scanner.read_text(), '#!/bin/sh\nexit 0\n')
            self.assertEqual(cfg.read_text(), '# user settings\n')
            for name, (_, data) in self.package.items():
                installed = (root / name).read_bytes()
                if name in ('usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js'):
                    data = data.replace(VERSION.encode(), ('v' + BASE_VERSION + '-2027.01.05').encode())
                elif name == 'usr/share/luci/menu.d/luci-app-cfip.json':
                    menu = json.loads(installed)['admin/services/cfip']
                    self.assertEqual(menu['title'], 'CF 优选 IP')
                    self.assertRegex(menu['action']['path'], r'^cfip/main_cfip_1799107200_[0-9]+$')
                    alias = root / ('www/luci-static/resources/view/' + menu['action']['path'] + '.js')
                    self.assertEqual(alias.read_bytes(), (root / 'www/luci-static/resources/view/cfip/main.js').read_bytes())
                    continue
                self.assertEqual(installed, data)
            self.assertFalse((root / 'tmp/luci-indexcache.test.json').exists())
            self.assertFalse((root / 'tmp/luci-modulecache').exists())
            self.assertEqual(len(list((root / 'www/luci-static/resources/view/cfip').glob('main_cfip_*.js'))), 1)
            self.assertIn('v' + BASE_VERSION + '-2027.01.05', p.stdout)

    @unittest.skipUnless(UCODE, 'set UCODE for DNS read runtime regression')
    def test_dnsread_runtime_success_empty_error_and_missing_zone(self):
        original = payload(HERE.parent / 'cfip-install.sh')['usr/bin/cfip'][1].decode()
        fixed = self.package['usr/bin/cfip'][1].decode()
        checks = r'''
S.zones = { 'unit.invalid': { A: {id:0, token:'test'}, zone:'test-zone' } };
let t = { name:'unit.invalid' };
DNS_REPLY = { success:true, result:[{content:'192.0.2.1'},{content:'192.0.2.1'},{content:'2001:db8::1'}] };
let a = dnsread({}, t, 'v4');
if (!a.ok || length(a.ips)!=1 || a.ips[0]!='192.0.2.1' || index(DNS_PATH,'type=A&')<0) exit(20);
let b = dnsread({}, t, 'v6');
if (!b.ok || length(b.ips)!=1 || b.ips[0]!='2001:db8::1' || index(DNS_PATH,'type=AAAA&')<0) exit(21);
DNS_REPLY = { success:true, result:[] };
let c = dnsread({}, t, 'v4');
if (!c.ok || length(c.ips)) exit(22);
DNS_REPLY = { success:false, errors:[{code:10000,message:'Authentication error'}] };
let d = dnsread({}, t, 'v4');
if (d.ok || index(d.why,'10000 Authentication error')<0) exit(23);
DNS_REPLY = null;
let e = dnsread({}, t, 'v6');
if (e.ok || !length(e.why)) exit(24);
S.zones = {};
let f = dnsread({}, t, 'v4');
if (f.ok || f.why!='Zone 不可用' || DNS_CALLS!=5) exit(25);
print('DNS runtime regression: PASS');
'''
        def harness(source):
            # Keep actual declaration order and real dnsread/acctcc/cferr;
            # replace only HTTP transport with an offline fixture.
            source = source.split("let cmd = ARGV[0] || 'status';")[0]
            source = source.replace('const BIN   =', "let DNS_REPLY = null, DNS_PATH = '', DNS_CALLS = 0;\nconst BIN   =", 1)
            start = source.index('function cf_req(')
            end = source.index('function cf(C,', start)
            stub = '''function cf_req(C, method, path, body, tmo, retry, nobreak) {
if (C.api_token!='test' || method!='GET' || !nobreak) exit(26);
DNS_PATH=path; DNS_CALLS++; return DNS_REPLY;
}
'''
            return source[:start] + stub + source[end:] + checks
        with tempfile.TemporaryDirectory() as td:
            script = Path(td) / 'dns-runtime.uc'
            script.write_text(harness(original))
            broken = subprocess.run(vm() + [str(script)], capture_output=True, text=True)
            self.assertNotEqual(broken.returncode, 0)
            self.assertIn('access to undeclared variable cf_req', broken.stderr)
            script.write_text(harness(fixed))
            result = subprocess.run(vm() + [str(script)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn('DNS runtime regression: PASS', result.stdout)

    @unittest.skipUnless(UCODE, 'set UCODE for native ucode compile checks')
    def test_native_compile(self):
        with tempfile.TemporaryDirectory() as td:
            for name in ('usr/bin/cfip', 'usr/libexec/cfip-steady-worker.uc'):
                p = Path(td) / Path(name).name
                p.write_bytes(self.package[name][1])
                subprocess.run(vm() + ['-c', '-o', '/dev/null', str(p)], check=True)


@unittest.skipUnless(UCODE, 'set UCODE for streaming and orchestration tests')
class SteadyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        executable(self.root / 'curl', FAKE_CURL)
        self.env = dict(os.environ, PATH=str(self.root) + ':' + os.environ['PATH'])

    def tearDown(self):
        self.tmp.cleanup()

    def worker(self, mode='stream', ip='192.0.2.1', cap=10000000):
        env = dict(self.env, FAKE_MODE=mode)
        cmd = vm() + [str(HERE / 'steady-worker.uc'), ip, 't0.speed.cloudflare.com',
                      '49152', '700', '1000', str(cap), str(self.root / 'meta'), str(time.monotonic())]
        p = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=10)
        self.assertEqual(p.returncode, 0, p.stderr)
        return json.loads(p.stdout)

    def test_discards_fast_warmup_and_counts_all_bytes(self):
        r = self.worker()
        self.assertTrue(r['ok'], r)
        self.assertGreater(r['bytes'], r['steady_bytes'] * 2)
        self.assertGreater(r['mbps'], 4.5)
        self.assertLess(r['mbps'], 8.0)  # warmup burst would greatly inflate this
        self.assertAlmostEqual(r['seconds'], 1, delta=0.1)

    def test_http_tls_and_short_samples_rejected(self):
        for mode in ('403', 'tls'):
            r = self.worker(mode)
            self.assertFalse(r['ok'], r)
        r = self.worker('short', cap=100000)
        self.assertFalse(r['ok'], r)

    def test_expected_deadline_timeout_can_keep_valid_sample(self):
        r = self.worker('timeout')
        self.assertTrue(r['ok'], r)

    def supervisor(self, ip, nft_fail=False):
        logfile = self.root / 'nft.log'
        executable(self.root / 'nft', '#!/bin/sh\necho "$*" >> ' + shlex.quote(str(logfile)) + '\n'
                   + ('exit 1\n' if nft_fail else '[ "$1" != "-f" ] || cat >> ' + shlex.quote(str(logfile)) + '\nexit 0\n'))
        executable(self.root / 'ucode', '#!/bin/sh\nexec ' + ' '.join(map(shlex.quote, vm())) + ' "$@"\n')
        bypass = self.root / 'bypass'
        executable(bypass, '#!/bin/sh\nexit 0\n')
        script = (HERE / 'steady-curl.sh').read_text().replace('/usr/bin/cfip-bypass', str(bypass)).replace(
            '/usr/libexec/cfip-steady-worker.uc', str(HERE / 'steady-worker.uc'))
        p = self.root / 'helper.sh'
        p.write_text(script)
        env = dict(self.env, CURL_LOG=str(self.root / 'curl.log'))
        r = subprocess.run(['sh', str(p), ip, '4', '700', '1000', '20000000', '0x2024', '0'],
                           env=env, capture_output=True, text=True, timeout=15)
        return r, logfile

    def test_parallel_ipv6_sni_and_firewall_cleanup(self):
        r, log = self.supervisor('2001:db8::1')
        self.assertEqual(r.returncode, 0, r.stderr)
        rows = [json.loads(line) for line in r.stdout.splitlines()]
        self.assertEqual(len(rows), 4)
        self.assertTrue(all(x['ok'] for x in rows), rows)
        calls = [json.loads(line) for line in (self.root / 'curl.log').read_text().splitlines()]
        resolves = {c[c.index('--resolve') + 1] for c in calls}
        self.assertEqual(resolves, {f't{i}.speed.cloudflare.com:443:[2001:db8::1]' for i in range(4)})
        for c in calls:
            self.assertNotIn('--insecure', c)
            self.assertNotIn('--location', c)
            self.assertIn('--noproxy', c)
        self.assertEqual(len({c[c.index('--local-port') + 1] for c in calls}), 4)
        self.assertIn('ip6 daddr @target tcp dport 443', log.read_text())
        self.assertIn('type ipv6_addr; flags timeout; timeout 45s; elements = { 2001:db8::1 }', log.read_text())
        self.assertIn('delete table inet cfip_steady_', log.read_text())

    def test_firewall_failure_downloads_nothing(self):
        r, log = self.supervisor('192.0.2.1', nft_fail=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertFalse((self.root / 'curl.log').exists())
        self.assertIn('delete table inet cfip_steady_', log.read_text())

    def test_batch_host_validation_caches_only_verified_pairs(self):
        setup = r'''
let S={fdl:time()+200}, TMP='/tmp/mock', calls=[], rows=[];
function min2(a,b) {return a<b?a:b;}
function log(s) {}
function sq(s) {return s;}
function isv6(s) {return index(s,':')>=0;}
function writefile(p,s) {}
function unlink(p) {}
function probe_flags(C) {return ['-strict'];}
function readcsv(p) {return rows;}
function runmcis(C,args,out,err,tmo) {
if (tmo>20) exit(30);
push(calls,C._host);
if (C._host=='a.invalid') rows=length(calls)==1?[{ip:'192.0.2.1',ok:'true'}]:[{ip:'192.0.2.2',ok:'true'}];
else rows=[{ip:'192.0.2.1',ok:'true'}];
return 0;
}
'''
        checks = r'''
let C={probe_more:['a.invalid','b.invalid']}, ents=[{ip:'192.0.2.1'},{ip:'192.0.2.2'}];
hosts_prefetch(C,ents);
if (length(calls)!=4 || !hosts_ok(C,ents[0]) || hosts_ok(C,ents[1]) || C._host!=null) exit(31);
if (!S.hostdomain['192.0.2.2']['a.invalid'] || S.hostdomain['192.0.2.2']['b.invalid']) exit(32);
hosts_prefetch(C,ents); if(length(calls)!=4) exit(33);
S={fdl:time()-1}; hosts_prefetch(C,ents);
if(length(calls)!=4 || hosts_ok(C,ents[0])) exit(34);
if(!hosts_ok({probe_more:[]},ents[0])) exit(35);
print('batch-host validation: PASS');
'''
        script = self.root / 'hosts.uc'
        script.write_text(setup + (HERE / 'hosts_verify.uc').read_text() + checks)
        r = subprocess.run(vm() + [str(script)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)

    def test_final_gate_budget_latency_mode_and_ranking(self):
        # Run the actual injected function in a native VM with isolated fixtures.
        setup = '''
function min2(a,b) { return a < b ? a : b; }
function bnum(v,lo,hi,d) { return v == null ? d : +v; }
function num(v,d) { return v == null ? d : +v; }
function fnum(v,d) { return v == null ? d : +v; }
function sq(s) { return s; }
function log(s) {}
function stat(p) { return true; }
function govern(C) { return 1; }
function div16_pick(a,n) { return slice(a,0,n); }
function score_ent(C,e) { return e.mbps; }
let S = { dl:0, blocked:0, fdl:time()+1000 }, L = {req:0};
function dl_add(fam,b) { S.dl += b; }
let calls=0, mode='ok';
function sh(cmd) { calls++; return sprintf('%J', {ok:true,status:mode=='403'?403:200,bytes:1000000,steady_bytes:calls*500000,seconds:1,host:'t0.speed.cloudflare.com'}); }
'''
        checks = '''
let C={speed_connections:1,min_speed:1,mark:'0x2024'}, e=[{ip:'192.0.2.1',mbps:1},{ip:'192.0.2.2',mbps:2}];
let r=steady_final(C,'v4',e,2,20000000);
if (length(r)!=2 || r[0].ip!='192.0.2.2' || r[0].mbps!=8 || S.dl!=2000000 || L.req!=2) exit(10);
let before=calls;
S.fdl=time(); if (length(steady_final(C,'v4',e,2,20000000)) || calls!=before) exit(11);
S.fdl=time()+1000; if (length(steady_final(C,'v4',e,2,S.dl)) || calls!=before) exit(12);
C._skip_speed=true; if (length(steady_final(C,'v4',e,2,20000000))!=2 || calls!=before) exit(13);
C._skip_speed=false; mode='403'; if (length(steady_final(C,'v4',e,2,20000000)) || S.blocked!=1) exit(14);
print('ok');
'''
        script = self.root / 'gate.uc'
        script.write_text(setup + (HERE / 'steady-main.uc').read_text() + checks)
        r = subprocess.run(vm() + [str(script)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr + r.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
