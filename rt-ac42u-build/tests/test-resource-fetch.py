#!/usr/bin/env python3
"""Exercise actual staged hp_fetch helpers in BusyBox, using a fake wget only."""
import os,pathlib,subprocess,tempfile
ROOT=pathlib.Path(__file__).resolve().parents[1]
shell=(ROOT/'custom/homeproxy-ui-layer.sh').read_text()
def payload(name,marker):
 prefix=f'  cat > "$WORK/{name}" <<\'{marker}\'\n'; assert shell.count(prefix)==1
 return shell.split(prefix,1)[1].split('\n'+marker,1)[0]
blocks=[payload('hp-resfix-fetch.txt','__HP_RESFIX_FETCH__'),payload('hp-resfix-helper.txt','__HP_RESFIX_HELPER__')]
assert all(b.count('hp_fetch() {')==1 for b in blocks)
with tempfile.TemporaryDirectory(prefix='hp-fetch-test-') as tmp:
 d=pathlib.Path(tmp);(d/'bin').mkdir();(d/'counter').write_text('0')
 wget='''#!/bin/sh
[ -z "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ] || exit 90
n=$(cat "$FAKE_COUNTER"); n=$((n + 1)); echo "$n" > "$FAKE_COUNTER"
while [ "$#" -gt 0 ]; do case "$1" in -O) out=$2; shift 2 ;; *) shift ;; esac; done
case "$FAKE_CASE" in
 partial_always) printf partial > "$out"; exit 4 ;;
 partial_then_success) if [ "$n" = 1 ]; then printf partial > "$out"; exit 4; fi; printf complete > "$out"; exit 0 ;;
 empty_then_success) if [ "$n" = 1 ]; then : > "$out"; exit 0; fi; printf complete > "$out"; exit 0 ;;
 success) printf complete > "$out"; exit 0 ;;
 dns_failure) exit 4 ;;
esac
exit 99
'''
 (d/'bin/wget').write_text(wget);(d/'bin/wget').chmod(0o755)
 (d/'bin/sleep').write_text('#!/bin/sh\nexit 0\n');(d/'bin/sleep').chmod(0o755)
 for idx,block in enumerate(blocks):
  for case,expected_code,expected_count,expected_data in [('partial_always',1,3,None),('partial_then_success',0,2,'complete'),('empty_then_success',0,2,'complete'),('success',0,1,'complete'),('dns_failure',1,3,None)]:
   (d/'counter').write_text('0');out=d/'download';out.unlink(missing_ok=True)
   test=block+'\nif hp_fetch https://example.invalid/data "$OUT" -q 1; then exit 0; else exit 1; fi\n'
   env=dict(os.environ,PATH=str(d/'bin')+':'+os.environ['PATH'],OUT=str(out),FAKE_COUNTER=str(d/'counter'),FAKE_CASE=case,HP_FETCH_TRIES='3',HP_FETCH_WGET=str(d/'bin/wget'),http_proxy='http://ignored',https_proxy='http://ignored',HTTP_PROXY='http://ignored',HTTPS_PROXY='http://ignored')
   result=subprocess.run(['busybox','ash','-eu','-c',test],env=env,capture_output=True,text=True)
   assert result.returncode==expected_code,(idx,case,result.returncode,result.stderr)
   assert int((d/'counter').read_text())==expected_count,(idx,case,(d/'counter').read_text())
   assert (out.read_text() if out.exists() else None)==expected_data,(idx,case)
   print('PASS helper',idx,case)
print('PASS BusyBox actual payloads: failed partial files rejected, retries, failure cleanup, proxy vars removed')
# Test the actual migration block against the previously published helper and
# ensure it neither damages hp_fetch_stdout nor rewrites unknown implementations.
new_pair='"$_hp_wget" --timeout="$_hp_tmo" --tries=1 -q "$_hp_hdr" -O "$_hp_out" "$_hp_url" 2>/dev/null &&\n\t\t\t[ -s "$_hp_out" ] && return 0'
old_pair='wget --timeout="$_hp_tmo" --tries=1 -q "$_hp_hdr" -O "$_hp_out" "$_hp_url" 2>/dev/null\n\t\t[ -s "$_hp_out" ] && return 0'
assert blocks[1].count(new_pair)==1
init='\t_hp_wget="${HP_FETCH_WGET:-/usr/libexec/wget-ssl}" # HP_FETCH_WGET_V1\n\t[ -x "$_hp_wget" ] || { [ -z "${HP_FETCH_WGET:-}" ] || return 1; _hp_wget=/usr/bin/wget; }\n\t[ -x "$_hp_wget" ] || return 1\n'
assert blocks[1].count(init)==1
old=blocks[1].replace(init,'').replace(new_pair,old_pair)+'\n'
start='  # Upgrade an already-installed V2 helper as well as fresh installs.'
end='  grep -Fq \'hp_fetch_stdout "https://api.github.com\' "$WORK/update_resources.sh"'
assert shell.count(start)==1 and shell.count(end)==1
migration=shell[shell.index(start):shell.index(end)]
with tempfile.TemporaryDirectory(prefix='hp-fetch-migration-') as tmp:
 d=pathlib.Path(tmp);target=d/'update_resources.sh';target.write_text(old+'\n# keep unrelated custom setting\n')
 cmd='fail(){ echo "$*" >&2; exit 1; }; WORK="$1"\n'+migration
 def upgrade():return subprocess.run(['busybox','ash','-eu','-c',cmd,'test',str(d)],capture_output=True,text=True)
 r=upgrade();assert r.returncode==0,(r.stdout,r.stderr)
 new=target.read_text();assert '# keep unrelated custom setting' in new and 'hp_fetch_stdout() {' in new
 assert '\t"$_hp_wget" --timeout="$_hp_tmo" --tries=1 -q "$_hp_hdr" -O "$_hp_out" "$_hp_url" 2>/dev/null &&\n\t\t\t[ -s "$_hp_out" ] && return 0' in new
 assert upgrade().returncode==0 and target.read_text()==new
 modified=old.replace('wget --timeout="$_hp_tmo"','wget --custom-timeout="$_hp_tmo"');target.write_text(modified)
 assert upgrade().returncode!=0 and target.read_text()==modified
 print('PASS migration of old helper, idempotency, unrelated code preserved, unknown variant fails closed')
# Exercise a real host wget on a local HTTP response that ends prematurely.
# The router's wget-ssl version is not substituted for by this host test.
import http.server,threading,shutil
real_wget=shutil.which('wget')
if real_wget:
 class Handler(http.server.BaseHTTPRequestHandler):
  def do_GET(self):
   payload=b'partial' if self.path=='/truncated' else b'complete'
   self.send_response(200);self.send_header('Content-Length',str(100 if self.path=='/truncated' else len(payload)));self.end_headers();self.wfile.write(payload);self.close_connection=True
  def log_message(self,*args):pass
 srv=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler);thread=threading.Thread(target=srv.serve_forever,daemon=True);thread.start()
 try:
  with tempfile.TemporaryDirectory(prefix='hp-fetch-local-') as tmp:
   d=pathlib.Path(tmp);(d/'wget').symlink_to(real_wget)
   for block in blocks:
    for path,ok in [('truncated',False),('complete',True)]:
     out=d/'out';out.unlink(missing_ok=True)
     cmd=block+'\nif hp_fetch "$URL" "$OUT" -q 2; then exit 0; else exit 1; fi\n'
     env=dict(os.environ,PATH=str(d)+':'+os.environ['PATH'],URL=f'http://127.0.0.1:{srv.server_port}/{path}',OUT=str(out),HP_FETCH_TRIES='1',HP_FETCH_WGET=str(d/'wget'))
     r=subprocess.run(['busybox','ash','-eu','-c',cmd],env=env,capture_output=True,text=True,timeout=8)
     assert (r.returncode==0)==ok,(path,r.returncode,r.stderr)
     assert (out.read_text() if out.exists() else None)==('complete' if ok else None)
  print('PASS actual host wget: truncated loopback HTTP rejected and complete response accepted')
 finally:
  srv.shutdown();srv.server_close();thread.join(timeout=3)
