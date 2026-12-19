#!/usr/bin/env python3
"""Local QEMU user-mode smoke test of the built image, no router/network access."""
import contextlib,http.server,json,os,pathlib,socket,subprocess,tempfile,threading,time,urllib.request
root=pathlib.Path(os.environ.get('HP_SMOKE_ROOT','/tmp/hp-build-auth/smoke/rootfs'));bin=pathlib.Path(os.environ.get('HP_SMOKE_BINARY',str(root/'usr/bin/hiddify-core')));assert bin.is_file()
def port():
 with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]
class Server(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200);self.end_headers();self.wfile.write(b'local-ok')
 def log_message(self,*args):pass
srv=http.server.ThreadingHTTPServer(('127.0.0.1',0),Server);threading.Thread(target=srv.serve_forever,daemon=True).start(); service=srv.server_port
api=port();mixed=port();secret='local-test-only';
conf={'log':{'level':'error'},'inbounds':[{'type':'mixed','tag':'local','listen':'127.0.0.1','listen_port':mixed}],
'outbounds':[{'type':'urltest','tag':'auto-test','outbounds':['first','second'],'url':f'http://127.0.0.1:{service}/','interval':'1h','idle_timeout':'1h'}, {'type':'direct','tag':'first'},{'type':'direct','tag':'second'}],
'route':{'final':'auto-test'},'experimental':{'clash_api':{'external_controller':f'127.0.0.1:{api}','secret':secret}}}
with tempfile.TemporaryDirectory(prefix='local-core-smoke-') as d:
 p=pathlib.Path(d);(p/'config.json').write_text(json.dumps(conf));log=open(p/'core.log','w+')
 proc=subprocess.Popen(['qemu-arm-static','-cpu','cortex-a7','-L',str(root),str(bin),'srun','-c',str(p/'config.json')],stdout=log,stderr=log)
 try:
  for _ in range(100):
   if proc.poll() is not None:
    log.flush();print('failed startup:',(p/'core.log').read_text()[-1200:]);raise SystemExit(1)
   try:
    with socket.create_connection(('127.0.0.1',api),timeout=.2):break
   except OSError:time.sleep(.2)
  else:raise SystemExit('API not ready')
  req=urllib.request.Request(f'http://127.0.0.1:{api}/proxies/auto-test',data=b'{"name":"second"}',headers={'Authorization':'Bearer '+secret,'Content-Type':'application/json'},method='PUT')
  with urllib.request.urlopen(req,timeout=5) as r: assert r.status==204
  req=urllib.request.Request(f'http://127.0.0.1:{api}/proxies/auto-test',headers={'Authorization':'Bearer '+secret})
  with urllib.request.urlopen(req,timeout=5) as r:result=json.load(r)
  assert result.get('now')=='second',result
  with socket.create_connection(('127.0.0.1',mixed),timeout=3) as s:
   s.sendall(f'GET http://127.0.0.1:{service}/ HTTP/1.1\r\nHost: 127.0.0.1:{service}\r\nConnection: close\r\n\r\n'.encode());s.settimeout(5);response=b''
   while True:
    z=s.recv(8192)
    if not z:break
    response+=z
  assert b'local-ok' in response
  print(f"ARM QEMU: Hiddify Core {os.environ.get('HP_EXPECTED_HIDDIFY_VERSION', '6.x')} startup, URLTest manual select and loopback proxy PASS")
 finally:
  proc.terminate()
  try:proc.wait(timeout=5)
  except subprocess.TimeoutExpired:proc.kill();proc.wait()
  log.close();srv.shutdown()
