"""Offline tests: fake runtime config/API, real ucode and local-only curl tunnels."""
import base64
import http.server
import json
import os
from pathlib import Path
import select
import socket
import socketserver
import ssl
import subprocess
import tempfile
import threading
import unittest

HERE=Path(__file__).resolve().parent
UC=os.getenv('UCODE')
LIB=os.getenv('UCODE_LIB')
def vm():return [UC]+(['-L',LIB] if LIB else [])

@unittest.skipUnless(UC,'set UCODE and UCODE_LIB for native tests')
class NativeTests(unittest.TestCase):
    def execute(self,script,env=None):
        with tempfile.TemporaryDirectory() as td:
            p=Path(td)/'case.uc';p.write_text(script)
            r=subprocess.run(vm()+[str(p)],capture_output=True,text=True,env=env)
            self.assertEqual(r.returncode,0,r.stdout+r.stderr)
            return r.stdout
    def functions(self):
        s=(HERE/'netq.uc').read_text();return s[:s.index('let cmd=ARGV[0];')]
    def test_generator_forces_two_loopback_routes_and_preserves_user_rules(self):
        self.execute("""
let config={inbounds:[{tag:'mixed-in',listen_port:5341}],route:{final:'main-out',rules:[{domain:'test.invalid',outbound:'direct-out'}]}};
"""+(HERE/'generator.uc').read_text()+"""
if(config.inbounds[1].listen!='127.0.0.1'||config.inbounds[1].listen_port!=5343||config.inbounds[2].listen_port!=5344)exit(10);
if(config.route.rules[0].outbound!='direct-out'||config.route.rules[1].outbound!='main-out'||config.route.rules[2].domain!='test.invalid')exit(11);
""")
    def test_missing_or_conditional_routes_fail_closed(self):
        self.execute(self.functions()+"""
let cfg={route:{final:'main-out',rules:[]},outbounds:[{tag:'direct-out',type:'direct',routing_mark:100}],inbounds:[{tag:'hp-netq-direct',type:'mixed',listen:'127.0.0.1',listen_port:5341},{tag:'hp-netq-proxy',type:'mixed',listen:'127.0.0.1',listen_port:5342}]};
if(paths({cfg:cfg}).ok)exit(10);
cfg.route.rules=[{inbound:'hp-netq-direct',action:'route',outbound:'direct-out'},{inbound:'hp-netq-proxy',action:'route',outbound:'main-out'}];
if(!paths({cfg:cfg}).ok)exit(11);
cfg.route.rules[0].domain=['other.invalid'];if(paths({cfg:cfg}).ok)exit(12);delete cfg.route.rules[0].domain;
cfg.inbounds[1].listen='0.0.0.0';if(paths({cfg:cfg}).ok)exit(13);cfg.inbounds[1].listen='127.0.0.1';
cfg.outbounds[0].routing_mark=0;if(paths({cfg:cfg}).ok)exit(14);
""")
    def test_selection_chain_rejects_direct_cycle_and_opaque_detour(self):
        self.execute(self.functions()+"""
let ob={tag:'node-a',type:'vless',server:'chosen.invalid',server_port:443,tls:{server_name:'actual.invalid'},uuid:'not-real'};
let h={signature:'abc',cfg:{route:{final:'main-out'},outbounds:[ob]}};
let answer={rc:0,status:200,body:{proxies:{'main-out':{type:'Selector',now:'node-a'},'node-a':{type:'VLESS'}}}};
let c=hp_context(h,answer);if(!c.ok||c.tag!='node-a'||c.sni!='actual.invalid')exit(10);
if(index(sprintf('%J',hp_public(c)),'not-real')>=0||index(hp_identity(c),'not-real')>=0)exit(11);
ob.detour='unknown';if(hp_context(h,answer).ok)exit(12);delete ob.detour;
answer.body.proxies['main-out'].now='main-out';if(hp_context(h,answer).ok)exit(13);
answer.body.proxies['main-out'].now='node-a';ob.type='direct';if(hp_context(h,answer).ok)exit(14);
""")
    def test_http_204_body_restrictions_ip_and_history_semantics(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td)
            source=self.functions().replace("const TMP='/tmp/homeproxy-netq'",'const TMP='+json.dumps(td))
            self.execute(source+"""
let job={id:'test',name:'Test',url:'https://test.invalid/',expected:204};
writefile(TMP+'/test.meta','204 0.123 1 0');writefile(TMP+'/test.body','x');let r=parse_job(job);if(r.state=='pass'||r.ms!=123)exit(10);
writefile(TMP+'/test.meta','204 0.123 0 0');r=parse_job(job);if(r.state!='pass')exit(11);
writefile(TMP+'/test.meta','403 0.234 0 0');r=parse_job(job);if(r.state!='restricted'||r.ms!=234)exit(12);
writefile(TMP+'/test.meta','000 5.000 0 28');r=parse_job(job);if(r.state!='timeout'||r.ms!=null)exit(13);
job.exit=true;job.expected=200;
writefile(TMP+'/test.meta','200 0.012 12 0');writefile(TMP+'/test.body','ip=192.0.2.15\\n');r=parse_job(job);if(r.ip!='192.0.2.15'||r.ms!=12)exit(14);
writefile(TMP+'/test.meta','200 0.012 12 0');writefile(TMP+'/test.body','ip=not-an-ip\\n');r=parse_job(job);if(r.ip||r.state!='invalid')exit(15);
if(valid_ip('999.1.2.3')||!valid_ip('2001:db8::1')||valid_ip('::::')||valid_ip('1:2:3:4:5:6:7')||valid_ip('1::2::3'))exit(16);
let ctx={ok:true},rows=[{checked:time(),state:'restricted'},{checked:time(),state:'failed'},{checked:time(),state:'timeout'}];
if(index(summary(rows,ctx),'网站返回 HTTP')<0)exit(17);
rows[0].state='failed';if(index(summary(rows,ctx),'疑似')<0)exit(18);
rows[0].checked=time()-541;if(index(summary(rows,ctx),'不足')<0)exit(19);
""")

    def test_real_curl_through_distinct_local_tunnels_and_no_passive_probes(self):
        # All CONNECTs go to local TLS fixtures, never the requested public hosts.
        with tempfile.TemporaryDirectory() as td:
            root=Path(td);cert=root/'cert.pem';key=root/'key.pem';calls=[];selection=['node-a'];auth=[];switch_on_site=[False]
            subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-keyout',str(key),'-out',str(cert),'-days','1','-subj','/CN=local-netq-test','-addext','subjectAltName=DNS:www.baidu.com,DNS:www.qq.com,DNS:www.youtube.com,DNS:github.com,DNS:www.gstatic.com,DNS:claude.ai,DNS:cp.cloudflare.com,DNS:www.cloudflare.com'],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            servers=[];threads=[]
            def launch(server):
                servers.append(server);t=threading.Thread(target=server.serve_forever,daemon=True);t.start();threads.append(t);return server
            def endpoint(ip):
                class H(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        calls.append((ip,self.headers.get('Host'),self.path))
                        if switch_on_site[0] and ip=='198.51.100.20':selection[0]='node-b'
                        body=('ip='+ip+'\ncolo=LAX\n').encode() if self.path=='/cdn-cgi/trace' else b''
                        code=204 if self.path=='/generate_204' else 200
                        self.send_response(code);self.send_header('Content-Length',str(len(body)));self.end_headers();self.wfile.write(body)
                    def log_message(self,*args):pass
                server=http.server.ThreadingHTTPServer(('127.0.0.1',0),H)
                context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER);context.load_cert_chain(cert,key);server.socket=context.wrap_socket(server.socket,server_side=True)
                return launch(server)
            def proxy(target):
                class P(socketserver.StreamRequestHandler):
                    def handle(self):
                        line=self.rfile.readline()
                        if not line.startswith(b'CONNECT '):return
                        while self.rfile.readline() not in (b'\r\n',b'\n',b''):pass
                        self.wfile.write(b'HTTP/1.1 200 Connection established\r\n\r\n');self.wfile.flush()
                        with socket.create_connection(('127.0.0.1',target.server_port)) as remote:
                            while True:
                                ready,_,_=select.select([self.connection,remote],[],[],8)
                                if not ready:break
                                for s in ready:
                                    b=s.recv(65536)
                                    if not b:return
                                    (remote if s is self.connection else self.connection).sendall(b)
                class Server(socketserver.ThreadingTCPServer):allow_reuse_address=True;daemon_threads=True
                return launch(Server(('127.0.0.1',0),P))
            direct=proxy(endpoint('192.0.2.10'));foreign=proxy(endpoint('198.51.100.20'))
            class API(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    auth.append(self.headers.get('Authorization'))
                    b=json.dumps({'proxies':{'main-out':{'type':'Selector','now':selection[0]},'node-a':{'type':'VLESS'},'node-b':{'type':'VLESS'}}}).encode()
                    self.send_response(200);self.send_header('Content-Length',str(len(b)));self.end_headers();self.wfile.write(b)
                def log_message(self,*args):pass
            api=launch(http.server.ThreadingHTTPServer(('127.0.0.1',0),API))
            cfg={'route':{'final':'main-out','rules':[{'inbound':'hp-netq-direct','action':'route','outbound':'direct-out'},{'inbound':'hp-netq-proxy','action':'route','outbound':'main-out'}]},'inbounds':[{'tag':'hp-netq-'+kind,'type':'mixed','listen':'127.0.0.1','listen_port':port} for kind,port in [('direct',direct.server_address[1]),('proxy',foreign.server_address[1])]],'outbounds':[{'tag':'node-a','type':'vless','server':'chosen.invalid','tls':{'server_name':'actual.invalid'},'uuid':'secret-uuid'},{'tag':'node-b','type':'vless','server':'other.invalid','tls':{'server_name':'second.invalid'}},{'tag':'direct-out','type':'direct','routing_mark':100}],'experimental':{'clash_api':{'external_controller':'127.0.0.1:'+str(api.server_port),'secret':'local-test-secret'}}}
            config=root/'config.json';config.write_text(json.dumps(cfg));work=root/'work';work.mkdir()
            source=(HERE/'netq.uc').read_text().replace("const TMP='/tmp/homeproxy-netq'",'const TMP='+json.dumps(str(work))).replace('/var/run/homeproxy/hiddify-core-c.json',str(config))
            script=root/'netq.uc';script.write_text(source)
            env={**os.environ,'CURL_CA_BUNDLE':str(cert)}
            def call(cmd):
                r=subprocess.run(vm()+[str(script),cmd],capture_output=True,text=True,env=env)
                self.assertEqual(r.returncode,0,r.stdout+r.stderr);return r.stdout
            try:
                call('status');self.assertEqual(calls,[])
                call('run');j=json.loads((work/'result.json').read_text())
                self.assertEqual([x['state'] for x in j['direct']],['pass','pass'])
                self.assertEqual([x['state'] for x in j['proxy'][:2]],['pass','pass'])
                self.assertEqual([x['ip'] for x in j['exits']],['192.0.2.10','198.51.100.20'])
                self.assertEqual(len(calls),6)
                self.assertTrue(all(ip=='192.0.2.10' for ip,host,path in calls if host in ['www.baidu.com','www.qq.com']))
                self.assertTrue(all(ip=='198.51.100.20' for ip,host,path in calls if host in ['www.youtube.com','github.com']))
                persisted=(work/'result.json').read_text();self.assertNotIn('secret-uuid',persisted);self.assertNotIn('local-test-secret',persisted)
                self.assertTrue(all(h=='Bearer local-test-secret' for h in auth));self.assertFalse(list(work.glob('api.*')))
                call('status');call('run');self.assertEqual(len(calls),6) # passive + 180s gate
                os.utime(work/'result.json',(1,1));call('run');self.assertEqual(len(calls),12)
                j=json.loads((work/'result.json').read_text());self.assertEqual(j['cursor'],4);self.assertEqual(j['proxy'][3]['name'],'Claude')
                os.utime(work/'result.json',(1,1));call('run');j=json.loads((work/'result.json').read_text())
                self.assertTrue(all(x['state']=='pass' for x in j['proxy']));self.assertEqual(len(j['proxy'][0]['history']),2)
                selection[0]='node-b';j=json.loads(call('status'));self.assertTrue(all(x['ms'] is None for x in j['proxy']));self.assertIsNone(j['exits'][1]['ip'])
                selection[0]='node-a';switch_on_site[0]=True;os.utime(work/'result.json',(1,1));call('run')
                j=json.loads((work/'result.json').read_text());self.assertFalse(j['node']['ok']);self.assertTrue(all(x['ms'] is None for x in j['proxy']));self.assertIsNone(j['exits'][1]['ip'])
                self.assertEqual(j['exits'][0]['ip'],'192.0.2.10')
                config.write_text('{}');j=json.loads(call('status'));self.assertFalse(j['ready']);self.assertEqual(len(calls),24)
            finally:
                for s in servers:s.shutdown();s.server_close()
                for t in threads:t.join()

class WrapperTests(unittest.TestCase):
    def test_concurrent_start_cooldown_and_dead_lock_recovery(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td);work=root/'work';worker=root/'worker.sh';runner=root/'netq.sh'
            worker.write_text('#!/bin/sh\necho $$ > '+str(work)+'/lock/pid\necho run >> '+str(root)+'/runs\nsleep 0.1\nrm -f '+str(work)+'/lock/pid; rmdir '+str(work)+'/lock\n')
            worker.chmod(0o755)
            runner.write_text((HERE/'netq.sh').read_text().replace('/tmp/homeproxy-netq',str(work)).replace('/etc/homeproxy/scripts/hp-netq-worker.sh',str(worker)))
            ps=[subprocess.Popen(['sh',str(runner),'start'],stdout=subprocess.PIPE,stderr=subprocess.PIPE) for _ in range(12)]
            for p in ps:
                out,err=p.communicate(timeout=5);self.assertEqual(p.returncode,0,err)
            import time
            time.sleep(.2)
            self.assertEqual((root/'runs').read_text().splitlines(),['run'])
            self.assertFalse((work/'lock').exists())
            (work/'last-start').write_text('0');(work/'lock').mkdir();(work/'lock'/'pid').write_text('99999999')
            subprocess.run(['sh',str(runner),'start'],check=True,capture_output=True)
            time.sleep(.2)
            self.assertEqual(len((root/'runs').read_text().splitlines()),2)
            self.assertFalse((work/'lock').exists());self.assertFalse((work/'reaping').exists())
            denied=subprocess.run(['sh',str(runner),'worker'],capture_output=True);self.assertEqual(denied.returncode,2)


class EmbedTests(unittest.TestCase):
    def test_stage_hook_is_idempotent_and_keeps_forms_and_user_routes(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td);stage=root/'stage';stage.mkdir()
            (stage/'client.js').write_text("'require homeproxy as hp';\nfunction render(){return m.render().then((node) => {\nreturn node;\n});}\n")
            (stage/'generate_client.uc').write_text("let config={route:{final:'main-out',rules:[{domain:'test.invalid'}]},inbounds:[]};\nconst RUN_DIR='/unused';\nsystem('mkdir -p ' + RUN_DIR);\n")
            text=(HERE.parent/'homeproxy-ui-layer.sh').read_text();text=text[:text.rindex('case "${1:-install}" in')]
            script=root/'stage.sh';script.write_text(text+'\nWORK='+str(stage)+'\nhp_netq_payloads\nhp_netq_stage\nhp_netq_stage\n')
            r=subprocess.run(['sh',str(script)],capture_output=True,text=True);self.assertEqual(r.returncode,0,r.stdout+r.stderr)
            client=(stage/'client.js').read_text();generator=(stage/'generate_client.uc').read_text()
            self.assertEqual(client.count('hpNetq.attach(node);'),1);self.assertEqual(generator.count('HP_NETQ_PATH_V1'),1)
            self.assertIn("{domain:'test.invalid'}",generator);self.assertIn('return node;',client)
            self.assertEqual(subprocess.run(['node','--check',str(stage/'client.js')],capture_output=True).returncode,0)

    def test_embedded_sources_match_and_shell_is_valid(self):
        target=HERE.parent/'homeproxy-ui-layer.sh';s=target.read_text()
        for src in ['netq.uc','netq.sh','worker.sh','netq.js','generator.uc']:
            delimiter='__HP_NETQ_'+src.upper().replace('.','_')+'__'
            embedded=s.split("<<'"+delimiter+"'\n",1)[1].split(delimiter+'\n',1)[0]
            self.assertEqual(embedded,(HERE/src).read_text(),src)
        self.assertEqual(subprocess.run(['sh','-n',str(target)]).returncode,0)
        acl=json.loads(s.split("<<'__HP_NETQ_ACL__'\n")[1].split('__HP_NETQ_ACL__')[0])['luci-app-homeproxy']
        self.assertEqual(list(acl['read']['file']),['/etc/homeproxy/scripts/hp-netq.sh status'])
        self.assertEqual(list(acl['write']['file']),['/etc/homeproxy/scripts/hp-netq.sh start'])
        self.assertIn('hpNetq.attach(node);',s)

if __name__=='__main__':unittest.main()
