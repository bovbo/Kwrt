"""Attached-base preservation + real VM/shell tests with a local fake curl.
Never contact endpoints or use any user credentials.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_installer import payload, executable, vm

HERE=Path(__file__).resolve().parent


class BaselineTests(unittest.TestCase):
    def test_attachment_preserved_and_no_scanner_or_unrelated_payload_change(self):
        self.assertEqual(hashlib.sha256((HERE/'cfip-install-v11.18.0.base.sh').read_bytes()).hexdigest(),'a568cc1e8cbc53f2837f70db908fa3726960f67e30dec87e217a7c65b09a821d')
        p=payload(HERE/'cfip-install.sh');base=payload(HERE/'cfip-install-v11.18.0.base.sh')
        self.assertEqual(set(p),set(base))
        for name,entry in base.items():
            if name not in ('usr/bin/cfip','www/luci-static/resources/view/cfip/main.js'):
                self.assertEqual(entry,p[name],name)
        old=base['usr/bin/cfip'][1].decode();new=p['usr/bin/cfip'][1].decode()
        # Scope guard: do not roll back final-speed, DNS or selection logic.
        for start,end in [('function syncdns(', 'function '),('function dorun()', 'function run()'),('function hosts_prefetch(', '/* ---------- 外部优选源')]:
            a=old.index(start);b=new.index(start)
            x=old.index(end,a+len(start));y=new.index(end,b+len(start))
            self.assertEqual(old[a:x],new[b:y],start)
        self.assertNotIn('usr/bin/mcis',p)
        self.assertNotIn('usr/bin/cfip-probe',p)
        ui=p['www/luci-static/resources/view/cfip/main.js'][1].decode()
        self.assertIn('nqProxy.checked=CFUI.netqProxy===true',ui)
        self.assertIn('不显示虚构',ui)


@unittest.skipUnless(os.getenv('UCODE'),'set UCODE for native v18 tests')
class NetqTests(unittest.TestCase):
    def execute(self,text,env=None):
        with tempfile.TemporaryDirectory() as td:
            p=Path(td)/'case.uc';p.write_text(text)
            r=subprocess.run(vm()+[str(p)],capture_output=True,text=True,env=env)
            self.assertEqual(r.returncode,0,r.stderr+r.stdout)
            return r.stdout

    def test_strict_status_body_and_transport_validation(self):
        setup=r'''
const TMP='/mock',VERSION='test',SELF='/cfip',UCI='/uci';let files={},ARGV=[];
function readfile(p){return files[p];}
function stat(p){return null;}
function writefile(p,v){files[p]=v;return length(v);}
function rename(a,b){files[b]=files[a];return true;}
function unlink(p){}
function readlink(p){return '123';}
function sq(s){return s;}
function sh(s){return '5330';}
function mkdirs(){}
function readpid(){return null;}
function pidalive(p){return false;}
function sysload(ms){return {cpu:1};}
function mem_tight(s,l){return false;}
function loadcfg(){return {};}
function min2(a,b){return a<b?a:b;}
function bnum(v,a,b,d){return v==null?d:+v;}
function fnum(v,d){return v==null||v==''?d:(+v==+v?+v:d);}
'''
        self.execute(setup+(HERE/'netq_v18.uc').read_text()+r'''
function sample(text){files['/samples/youtube']=text;return netq_rows('/samples',[NETQ_FG[0]],'system')[0];}
let r=sample('0 204 0.123 0\n0 204 0.187 0\n');
if(r.ms!=155||r.ok!=2||r.loss!=0||r.state!='pass')exit(10);
r=sample('0 403 0.001 0\n0 302 0.001 0');if(r.ms!=null||r.ok||r.state!='http')exit(11);
r=sample('0 200 0.001 20');if(r.ms!=null||r.ok)exit(12);
r=sample('0 204 0.123 10');if(r.ms!=null||r.ok)exit(13);
r=sample('60 204 0.123 0');if(r.ms!=null||r.state!='failed')exit(14);
r=sample('28 000 2.000 0');if(r.state!='timeout'||r.ms!=null)exit(15);
r=sample('0 204 0.123 0\n28 000 2.000 0');if(r.ms!=123||r.loss!=50||r.ok!=1||r.n!=2)exit(16);
r=sample('bad output\n');if(r.state!='unknown'||r.ms!=null||r.loss!=null)exit(17);
r=sample('0 204 ... 0');if(r.ms!=null||r.ok)exit(18);
if(NETQ_FG[1][2]!='https://www.googlevideo.com/generate_204'||NETQ_FG[3][2]!='https://www.gstatic.com/generate_204')exit(19);
print('strict 204 PASS');
''')

    def test_deployed_engine_serializes_netq_without_touching_scan_observations(self):
        source=payload(HERE/'cfip-install.sh')['usr/bin/cfip'][1].decode()
        gate=source[source.index('const ENGINE_LOCK'):source.index('function cmd_latencybg')]
        self.execute(r'''
const TMP='/mock';let files={},locked=false,alive={},owner='123',init=0,finish=0,netq=0;
function mkdirs(){}
function mkdir(p){if(locked)return false;locked=true;return true;}
function readlink(p){return owner;}
function readfile(p){return files[p];}
function writefile(p,v){files[p]=v;return length(v);}
function unlink(p){delete files[p];}
function stat(p){return locked?{mtime:time()}:null;}
function pidalive(p){return alive[p];}
function sq(s){return s;}
function system(cmd){if(index(cmd,'rmdir')==0)locked=false;return 0;}
function sleep(ms){}
function live_init(k,c){init++;}
function live_finish(rc){finish++;}
function loadcfg(){return {};}
function run(){return 0;}
function cmd_exttest(){return 0;}
function cmd_latencyrun(){return 0;}
function cmd_netqrun(){netq++;return 0;}
''' + gate + r'''
if(engine_dispatch('netqrun')!=0||netq!=1||init||finish||locked)exit(10);
if(!engine_lock_take('run'))exit(11);alive['123']=true;owner='456';
if(engine_dispatch('netqrun')!=1||netq!=1)exit(12);
alive['123']=false;if(engine_dispatch('run')!=0||init!=1||finish!=1||locked)exit(13);
print('deployed engine gate PASS');
''')

    def test_effective_config_enforces_zero_custom_worker_without_erasing_settings(self):
        source=payload(HERE/'cfip-install.sh')['usr/bin/cfip'][1].decode()
        cfg=source[source.index('function loadcfg()'):source.index('function readlist(')]
        self.execute(r'''
const UCI='/uci';let DEF={ws_mode:'enhanced',ws_path:'/ws',probe_path:'/probe',dl_url:'https://custom.invalid/file',probe_host:'one.invalid two.invalid'};
function sh(s){return '';}
''' +cfg+r'''
let c=loadcfg();
if(c.ws_mode!='off'||c.ws_path||c.probe_path||c.dl_url||c.strict_probe!='1')exit(10);
if(c.probe_host!='one.invalid'||c.probe_more[0]!='two.invalid')exit(11);
if(DEF.ws_mode!='enhanced'||!DEF.dl_url)exit(12);
print('zero custom Worker effective config PASS');
''')

    def test_real_shell_get_requests_proxy_optin_and_cooldown(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td);(root/'work').mkdir();tools=root/'tools';tools.mkdir();log=root/'curl.jsonl'
            executable(tools/'curl',r'''#!/usr/bin/env python3
import sys,os,json
args=sys.argv[1:]
with open(os.environ['NETQ_TEST_LOG'],'a') as f:f.write(json.dumps(args)+'\n')
url=args[-1]
if '--write-out' in args:
 print('204 0.123 0' if url.endswith('/generate_204') else '200 0.234 100',end='')
elif 'myip.ipip.net' in url:print('当前 IP：192.0.2.1 来自于：测试地区')
elif '6.ipw.cn' in url:print('2001:db8::1')
else:print('ip=198.51.100.1\nloc=ZZ\ncolo=TST')
''')
            setup=r'''
import {readfile,writefile,rename,unlink,stat,mkdir,readlink} from 'fs';
const TMP=getenv('NETQ_TEST_TMP'),VERSION='test',SELF='/cfip',UCI='/uci';
function sq(s){return "'"+s+"'";}
function sh(s){return '5330';}
function mkdirs(){}
function readpid(){return null;}
function pidalive(p){return false;}
function sysload(ms){return {cpu:1};}
function mem_tight(s,l){return false;}
function loadcfg(){return {};}
function min2(a,b){return a<b?a:b;}
function bnum(v,a,b,d){return v==null?d:+v;}
function fnum(v,d){return v==null||v==''?d:(+v==+v?+v:d);}
'''
            env=dict(os.environ,NETQ_TEST_TMP=str(root/'work'),NETQ_TEST_LOG=str(log),PATH=str(tools)+':'+os.environ['PATH'])
            for mode in ('system','proxy'):
                (root/'work/netq.json').unlink(missing_ok=True);log.unlink(missing_ok=True)
                # ARGV[1] in the installed command; use an isolated local array.
                text=setup+(HERE/'netq_v18.uc').read_text().replace("ARGV[1]",json.dumps(mode))+r'''
let rc=cmd_netqrun();if(rc!=0)exit(10);
let j=json(readfile(NETQ));if(j.schema!=2||length(j.direct)!=4||length(j.proxy)!=4)exit(11);
for(let r in j.proxy)if(r.ok!=2||r.ms!=123||r.state!='pass')exit(12);
if(cmd_netqrun()!=0)exit(13); // same minute must not invoke any more curls
print(sprintf('%J',j));
'''
                out=self.execute(text,env)
                calls=[json.loads(line) for line in log.read_text().splitlines()]
                probes=[c for c in calls if '--write-out' in c]
                self.assertEqual(len(probes),16)
                for c in probes:
                    self.assertNotIn('-I',c);self.assertNotIn('--head',c);self.assertNotIn('--location',c);self.assertNotIn('--insecure',c)
                    self.assertEqual(c[c.index('--request')+1],'GET')
                    self.assertEqual(c[c.index('--proto')+1],'=https')
                    self.assertEqual(c[c.index('--max-time')+1],'2')
                    foreign=c[-1].endswith('/generate_204')
                    if mode=='proxy' and foreign:
                        self.assertEqual(c[c.index('--proxy')+1],'http://127.0.0.1:5330');self.assertEqual(c[c.index('--noproxy')+1],'')
                    else:
                        self.assertNotIn('--proxy',c);self.assertEqual(c[c.index('--noproxy')+1],'*')
                self.assertEqual(len(calls),19 if mode=='proxy' else 18)
                self.assertFalse((root/'work/netq.pid').exists())
                self.assertFalse((root/'work/netq.sh').exists())
                self.assertIn('"via_proxy":'+str(mode=='proxy').lower(),out.replace(' ',''))


if __name__=='__main__':unittest.main()
