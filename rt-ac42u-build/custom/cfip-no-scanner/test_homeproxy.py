"""Current-node tests. All core API, DNS and firewall effects are local fakes."""
import os
import json
import http.server
import threading
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_installer import vm

HERE=Path(__file__).resolve().parent

@unittest.skipUnless(os.getenv('UCODE'),'set UCODE')
class HomeProxyTests(unittest.TestCase):
    def execute(self,case):
        setup=r'''
const TMP='/mock',VERSION='test',SELF='/cfip';let files={},commands=[],modes={},cooldown=false,current='node-a',apiDown=false,deny=false,change=false,delayCalls=0;
let outbound={tag:'node-a',type:'vless',server:'chosen.invalid',server_port:443,uuid:'test-not-a-real-credential',tls:{server_name:'actual.invalid'},transport:{type:'ws',path:'/example'}};
let cfg={route:{final:'main-out'},outbounds:[outbound,{tag:'direct-out',type:'direct'}],experimental:{clash_api:{external_controller:'127.0.0.1:9097',secret:'unit-test-only-secret'}}};
function readfile(p){if(p=='/var/run/homeproxy/hiddify-core-c.json')return sprintf('%J',cfg);return files[p];}
function writefile(p,v){files[p]=v;return length(v);}
function rename(a,b){files[b]=files[a];delete files[a];return true;}
function unlink(p){delete files[p];}
function open(p,mode,permissions){modes[p]=permissions;return {write:function(s){files[p]=s;},close:function(){}};}
function stat(p){return cooldown&&p==TMP+'/netq-homeproxy-v1.json'&&files[p]?{mtime:time()}:null;}
function readlink(p){return '123';}
function sq(s){return "'"+replace(s,"'","'\\''")+"'";}
function sh(s){return 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  config';}
function mkdirs(){}
function readpid(){return null;}
function pidalive(p){return false;}
function sysload(ms){return {cpu:1};}
function mem_tight(s,l){return false;}
function loadcfg(){return {mark:'0x2024'};}
function min2(a,b){return a<b?a:b;}
function bnum(v,a,b,d){return v==null?d:+v;}
function fnum(v,d){return v==null||v==''?d:+v;}
function lc(s){return lc(s);}
function system(cmd,ms){
 push(commands,cmd);
 if(index(cmd,'curl -q')==0){
  let om=match(cmd,/--output '([^']+)'/),mm=match(cmd,/>\s*'([^']+)'/),code=apiDown?0:deny?401:200,body={};
  if(index(cmd,'/delay?')>=0){delayCalls++;body={delay:123};if(change)current='other-node';}
  else {body={proxies:{'main-out':{type:'Selector',now:current},'node-a':{type:'VLESS',history:[{time:'2026-12-04T10:00:00Z',delay:88}]},'other-node':{type:'VLESS'}}};}
  if(om)files[om[1]]=sprintf('%J',body);if(mm)files[mm[1]]=''+code;
  return apiDown?7:0;
 }
 return 0;
}
'''.replace("function lc(s){return lc(s);}\n",'')
        with tempfile.TemporaryDirectory() as td:
            p=Path(td)/'case.uc';p.write_text(setup+(HERE/'homeproxy_netq.uc').read_text()+case)
            r=subprocess.run(vm()+[str(p)],capture_output=True,text=True)
            self.assertEqual(r.returncode,0,r.stderr+r.stdout)
            return r.stdout

    @unittest.skipUnless(shutil.which('curl'),'needs local curl')
    def test_real_local_api_auth_url_encoding_and_secret_cleanup(self):
        calls=[]
        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                calls.append((self.path,self.headers.get('Authorization')))
                code=200 if self.headers.get('Authorization')=='Bearer local-test-secret' else 401
                payload=json.dumps({'delay':145} if '/delay?' in self.path else {'proxies':{}}).encode()
                self.send_response(code);self.send_header('Content-Length',str(len(payload)));self.end_headers();self.wfile.write(payload)
            def log_message(self,*args):pass
        server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
        thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
        try:
            with tempfile.TemporaryDirectory() as td:
                root=Path(td)
                setup='''import {readfile,writefile,rename,unlink,stat,open,readlink} from 'fs';
const TMP=%s,SELF='/cfip',VERSION='test';
function sq(s){return "'"+replace(s,"'","'\\\\''")+"'";}
function fnum(v,d){return v==null||v==''?d:+v;}
''' % json.dumps(td)
                case='''
let h={base:'http://127.0.0.1:%d',secret:'local-test-secret'};
let r=hp_site_delay(h,{tag:'Node A/1'},NETQ_FG[0]);if(r.ms!=145||r.state!='pass')exit(10);
h.secret='wrong';r=hp_api(h,'/proxies',2);if(r.status!=401)exit(11);
''' % server.server_port
                p=root/'case.uc';p.write_text(setup+(HERE/'homeproxy_netq.uc').read_text()+case)
                r=subprocess.run(vm()+[str(p)],capture_output=True,text=True)
                self.assertEqual(r.returncode,0,r.stderr+r.stdout)
                self.assertFalse(list(root.glob('netq-api.*')))
                self.assertIn('/proxies/Node%20A%2F1/delay?',calls[0][0])
                self.assertIn('https%3A%2F%2Fwww.youtube.com%2Fgenerate_204',calls[0][0])
                self.assertEqual(calls[0][1],'Bearer local-test-secret')
        finally:
            server.shutdown();server.server_close();thread.join()

    def test_resolves_selected_concrete_node_and_redacts_credentials(self):
        self.execute(r'''
let x=hp_load_context();if(!x.ctx.ok||x.ctx.tag!='node-a'||x.ctx.server!='chosen.invalid'||x.ctx.sni!='actual.invalid')exit(10);
let safe=sprintf('%J',hp_public(x.ctx));if(index(safe,'unit-test-only-secret')>=0||index(safe,'test-not-a-real-credential')>=0||index(safe,'key')>=0)exit(11);
if(x.ctx.history_delay!=88||x.ctx.chain[0]!='main-out')exit(12);
for(let cmd in commands)if(index(cmd,'unit-test-only-secret')>=0||index(cmd,'/delay?')>=0)exit(13);
for(let path in keys(modes))if(modes[path]!=0600||files[path])exit(14);
if(hp_encode('A B/节点?')!='A%20B%2F%E8%8A%82%E7%82%B9%3F')exit(15);
''')

    def test_selector_direct_cycle_unknown_and_detour_fail_closed(self):
        self.execute(r'''
let h=hp_config(),answer={rc:0,status:200,body:{proxies:{'main-out':{type:'Selector',now:'main-out'}}}};
if(hp_context(h,answer).ok)exit(10);
answer.body.proxies['main-out'].now='missing';if(hp_context(h,answer).ok)exit(11);
answer.body.proxies['main-out']={type:'Direct'};h.cfg.route.final='direct-out';answer.body.proxies['direct-out']={type:'Direct'};
if(hp_context(h,answer).ok)exit(12);
cfg.route.final='node-a';outbound.detour='unknown-tunnel';if(hp_load_context().ctx.ok)exit(13);
delete outbound.detour;cfg.experimental.clash_api.external_controller='evil.invalid:9097';if(!hp_config().error)exit(14);
''')

    def test_foreign_uses_concrete_node_api_for_all_five_real_urls(self):
        self.execute(r'''
let x=hp_load_context();for(let t in NETQ_FG){let r=hp_site_delay(x.h,x.ctx,t);if(r.ms!=123||r.state!='pass'||r.node!='node-a'||r.via!='homeproxy-current')exit(10);}
if(delayCalls!=5||NETQ_FG[1][0]!='github'||NETQ_FG[3][0]!='claude')exit(11);
for(let cmd in commands)if(index(cmd,'/delay?')>=0){if(index(cmd,'/proxies/node-a/delay?')<0||index(cmd,'--request GET')<0||index(cmd,'--proxy \'\'')<0)exit(12);}
let r=hp_connection_summary([{node:'node-a',state:'pass',checked:time()}],x.ctx);if(r.state!='responding')exit(13);
r=hp_connection_summary([{node:'node-a',state:'failed',checked:time()}],x.ctx);if(r.state!='unknown')exit(14);
let failed=[];for(let i=0;i<3;i++)push(failed,{node:'node-a',state:'failed',checked:time()});if(hp_connection_summary(failed,x.ctx).state!='suspect')exit(15);
for(let r in failed)r.checked=1;if(hp_connection_summary(failed,x.ctx).state!='unknown')exit(16);
''')

    def test_api_failure_never_falls_back_and_passive_reads_never_probe(self):
        self.execute(r'''
apiDown=true;cmd_netqrun();let j=hp_json(readfile(NETQ));if(j.node.ok||delayCalls)exit(10);
for(let r in j.proxy)if(r.state!='proxy'||r.ms!=null)exit(11);
apiDown=false;cmd_netq();if(delayCalls)exit(12);
deny=true;let x=hp_load_context();if(x.ctx.ok)exit(13);
''')

    def test_foreign_rotation_180s_gate_and_config_id_invalidation(self):
        self.execute(r'''
cmd_netqrun();let j=hp_json(readfile(NETQ));if(j.fg_cursor!=2||delayCalls!=2||j.proxy[0].ms!=123||j.proxy[2].ms!=null)exit(10);
cooldown=true;let n=length(commands);cmd_netqrun();cmd_netqbg();if(length(commands)!=n||delayCalls!=2)exit(11);
cooldown=false;cmd_netqrun();j=hp_json(readfile(NETQ));if(j.fg_cursor!=4||j.proxy[2].ms!=123||j.proxy[4].ms!=null)exit(12);
cmd_netqrun();j=hp_json(readfile(NETQ));if(j.proxy[4].ms!=123||length(j.proxy[0].history)!=2)exit(13);
for(let r in j.proxy)if(r.ms!=123)exit(14);
''')

    def test_node_switch_invalidates_batch_and_previous_node_history(self):
        self.execute(r'''
change=true;cmd_netqrun();let j=hp_json(readfile(NETQ));if(j.node.ok)exit(10);
for(let r in j.proxy)if(r.ms!=null||r.checked||length(r.history))exit(11);
if(delayCalls!=2)exit(12);
''')

if __name__=='__main__':unittest.main()
