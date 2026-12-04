"""Offline native tests for real sample feed, bounded monitor and engine gate.
All network, firewall and process actions below are mocked. No router access.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


@unittest.skipUnless(os.getenv('UCODE'), 'set UCODE for native runtime tests')
class LiveTests(unittest.TestCase):
    def execute(self, text):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / 'case.uc'
            p.write_text(text)
            cmd = [os.environ['UCODE']]
            if os.getenv('UCODE_LIB'):
                cmd += ['-L', os.environ['UCODE_LIB']]
            r = subprocess.run(cmd + [str(p)], text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)

    def test_feed_actual_csv_semantics_dedup_bound_and_atomic_write(self):
        self.execute(r'''
let S={},files={},writes=0,renames=0;
const TMP='/mock',VERSION='test';
function readfile(p) {return files[p];}
function writefile(p,v) {files[p]=v;writes++;return length(v);}
function rename(a,b) {files[b]=files[a];delete files[a];renames++;return true;}
function flag(v,d) {return v==null?d:v=='1';}
function isv6(ip) {return index(ip,':')>=0;}
function fnum(v,d) {return v==null||v==''?d:+v;}
''' + (HERE / 'live_state.uc').read_text() + r'''
live_init('run',{host:'primary.invalid',strict_probe:'1'});
live_rows([{ip:'192.0.2.1',ok:'true',score_ms:'42.5',connect_ms:'10',tls_ms:'20',download_ok:'true',colo:'HKG'},
 {ip:'2001:db8::1',ok:'false',error:'connection timeout',score_ms:''}], 'phase1',0,'extra.invalid');
if(S.live.reported!=2 || S.live.passed!=1 || S.live.download_ok!=1) exit(10);
if(S.live.rows[0].state!='timeout' || S.live.rows[0].ms!=null || S.live.rows[1].ms!=42.5) exit(11);
if(S.live.rows[1].host!='extra.invalid') exit(12);
let checked=S.live.rows[0].checked;
live_stage('waiting');if(S.live.rows[0].checked!=checked) exit(13);
live_rows([{ip:'192.0.2.1',ok:'false',error:'TLS error'}], 'phase2',1,'other.invalid');
if(length(S.live.rows)!=2 || S.live.rows[0].state!='failed' || S.live.reported!=3 || S.live.passed!=1) exit(14);
if(S.live.rows[0].ms!=null) exit(15); // must not retain previous passing latency
let many=[];for(let i=0;i<150;i++) push(many,{ip:'198.51.100.'+i,ok:'true',score_ms:'1'});
live_rows(many,'bounded',0);if(length(S.live.rows)!=120 || S.live.rows[0].ip!='198.51.100.149') exit(16);
live_finish(0);if(S.live.running || !S.live.finished || writes!=renames || files[LIVEF+'.new']) exit(17);
if(live_read().reported!=153) exit(18);
files[LIVEF]='broken';if(length(keys(live_read()))) exit(19);
print('live feed PASS');
''')

    def test_monitor_round_robin_cooldown_resources_and_no_downloads(self):
        self.execute(r'''
let files={},S={},commands=[],rows=[],busy=false,tight=false,bypass=true,markok=true;
const TMP='/mock',DIR='/data',VERSION='test',BIN='/mcis',SELF='/cfip';
function sq(s) {return "'"+s+"'";}
function readfile(p) {return files[p];}
function writefile(p,v) {files[p]=v;return length(v);}
function unlink(p) {delete files[p];return true;}
function rename(a,b) {files[b]=files[a];delete files[a];return true;}
function stat(p) {return p=='/usr/bin/cfip-bypass';}
function mkdir(p) {return true;}
function readlink(p) {return '123';}
function sleep(n) {}
function mkdirs() {}
function pidalive(p) {return busy;}
function readpid() {return busy?'123':null;}
function min2(a,b) {return a<b?a:b;}
function bnum(v,a,b,d) {return v==null?d:+v;}
function fnum(v,d) {return v==null||v==''?d:+v;}
function flag(v,d) {return v==null?d:v=='1';}
function isv6(ip) {return index(ip,':')>=0;}
function mcis_info() {return {neo:true};}
function sysload(ms) {return {cpu:1};}
function mem_tight(s,lim) {return tight;}
function loadcfg() {return {host:'probe.invalid',use_v4:'1',use_v6:'1',mark:'0x2024'};}
function readcsv(p) {return rows;}
function system(cmd,ms) {
 push(commands,{cmd:cmd,timeout:ms});
 if(index(cmd,'cfip-bypass')>=0) return bypass?0:1;
 if(index(cmd,'-check-mark-socket')>=0) {files[TMP+'/latency-mark.txt']=markok?'SO_MARK OK':'失败';return markok?0:1;}
 return 0;
}
function run() {return 0;}
function cmd_exttest() {return 0;}
function cmd_qualityrun() {return 0;}
''' + (HERE / 'live_state.uc').read_text() + (HERE / 'latency_command.uc').read_text() + r'''
let ips=[];for(let i=1;i<=20;i++) push(ips,'192.0.2.'+i);
files[DIR+'/last.json']=sprintf('%J',{dns:[{v4:ips,v6:['2001:db8::1']}],pool:[]});
if(length(latency_targets(loadcfg()))!=21) exit(10);
for(let ip in ['256.0.0.1','1.2.3','::x','2001:::1','2001:db8::1;id','::::']) if(latency_ip_valid(ip)) exit(11);
for(let ip in ['192.0.2.1','2001:db8::1','::1']) if(!latency_ip_valid(ip)) exit(12);
rows=[{ip:'192.0.2.1',ok:'true',score_ms:'12'}];
if(cmd_latencyrun()!=0 || S.live.cursor!=8 || S.live.target_total!=21 || length(S.live.rows)!=8) exit(13);
if(S.live.rows[0].state!='unknown' || S.live.running) exit(14);
let probe=commands[length(commands)-1];
for(let flag in ['-concurrency 2','-rounds 1','-download-top 0','-strict','GOMAXPROCS=1','exec']) if(index(probe.cmd,flag)<0) exit(15);
if(probe.timeout!=12000 || index(probe.cmd,'curl')>=0) exit(16);
let n=length(commands);cmd_latencyrun();if(length(commands)!=n) exit(17);
let previous=live_read();previous.finished=time()-30;files[LIVEF]=sprintf('%J',previous);
cmd_latencyrun();if(S.live.cursor!=16 || S.live.rows[0].ip!='192.0.2.9') exit(18);
previous=live_read();previous.finished=time()-30;files[LIVEF]=sprintf('%J',previous);
let sampletime=S.live.rows[0].checked;
tight=true;n=length(commands);cmd_latencyrun();if(length(commands)!=n) exit(19);
if(live_read().rows[0].checked!=sampletime || !live_read().notice) exit(24);
tight=false;busy=true;cmd_latencyrun();if(length(commands)!=n) exit(20);
busy=false;bypass=false;cmd_latencyrun();if(length(commands)!=n+1) exit(21);
bypass=true;markok=false;n=length(commands);cmd_latencyrun();if(length(commands)!=n+2) exit(22);
files[DIR+'/last.json']=sprintf('%J',{dns:[],pool:[{ip:'192.0.2.55',selected:true},{ip:'192.0.2.56'}]});
if(join(',',latency_targets(loadcfg()))!='192.0.2.55') exit(23);
print('monitor PASS');
''')

    def test_engine_atomic_gate_live_owner_stale_recovery_and_cleanup(self):
        # Test the exact gate without any monitor/network dependencies.
        source = (HERE / 'latency_command.uc').read_text()
        source = source[source.index('const ENGINE_LOCK'):source.index('function cmd_latencybg')]
        self.execute(r'''
const TMP='/mock';let files={},locked=false,owner='100',alive={},mode='ok',released=0,waits=0,started=0,finished=0;
function sq(s) {return s;}
function mkdirs() {}
function mkdir(p) {if(locked)return false;locked=true;return true;}
function writefile(p,v) {files[p]=v;return length(v);}
function readfile(p) {return files[p];}
function readlink(p) {return owner;}
function unlink(p) {delete files[p];}
function stat(p) {return locked?{mtime:time()-100}:null;}
function pidalive(p) {return alive[p];}
function system(cmd) {if(index(cmd,'rmdir')==0){locked=false;released++;}return 0;}
function sleep(ms) {waits++;if(waits==2){alive['200']=false;}}
function loadcfg() {return {};}
function live_init(kind,C) {started++;}
function live_finish(rc) {finished++;}
function run() {if(mode=='throw')die('mock error');return 0;}
function cmd_exttest() {return 0;}
function cmd_qualityrun() {return 0;}
function cmd_latencyrun() {return 0;}
''' + source + r'''
alive['100']=true;if(!engine_lock_take('run'))exit(10);
owner='200';if(engine_lock_take('latencyrun'))exit(11);
if(engine_lock_take('run'))exit(12);
alive['100']=false;if(!engine_lock_take('latencyrun') || files[ENGINE_LOCK+'/pid']!='200')exit(13);
alive['200']=true;owner='300';if(!engine_lock_take('run') || waits!=2)exit(14);
// reset a completed owner, then dispatch cleans the gate on success and exceptions
alive['300']=false;owner='400';if(engine_dispatch('run')!=0 || locked || started!=1 || finished!=1)exit(15);
mode='throw';if(engine_dispatch('exttest')!=0 || locked)exit(16);
// use run() throwing, not exttest
if(engine_dispatch('run')!=1 || locked || finished!=3)exit(17);
let beforeQuality=finished, beforeInit=started;
mode='ok';if(engine_dispatch('qualityrun')!=0 || locked || finished!=beforeQuality || started!=beforeInit)exit(18);
print('engine gate PASS');
''')


class CatalogTests(unittest.TestCase):
    def test_picker_catalog_matches_backend_expansion(self):
        # Extract backend source from the rebuilt installer; avoid duplicate geography guesses.
        from test_installer import payload
        s = payload(HERE / 'cfip-install.sh')['usr/bin/cfip'][1].decode()
        block = s[s.index('const COUNTRY_COLOS'):s.index('function colo_mode')]
        backend = dict(re.findall(r"([A-Z]{2}): '([^']+)'", block))
        data = json.loads((HERE / 'region_catalog.json').read_text())
        self.assertEqual({r['code']: ','.join(r['colos']) for r in data['countries']}, backend)
        self.assertEqual(data['asia'], re.search(r"const ASIA_COLOS = '([^']+)'", block)[1].split(','))
        self.assertTrue(all(r['name'] != r['code'] for r in data['countries']))


if __name__ == '__main__':
    unittest.main()
