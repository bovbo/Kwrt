"""Real ucode VM, all network/process/resource calls mocked; no Internet tests."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent

SETUP = r'''
const TMP='/tmp/mock',VERSION='test',SELF='/cfip';
let files={},commands=[],mode='ok',busy=false,tight=false;
function readfile(p) {return files[p];}
function writefile(p,v) {files[p]=v;return length(v);}
function unlink(p) {delete files[p];}
function rename(a,b) {files[b]=files[a];delete files[a];return true;}
function sq(s) {return "'"+s+"'";}
function fnum(v,d) {return v==null||v==''?d:(+v==+v?+v:d);}
function min2(a,b) {return a<b?a:b;}
function bnum(v,a,b,d) {return v==null?d:+v;}
function mkdirs() {}
function loadcfg() {return {};}
function sysload(ms) {return {cpu:mode=='cpu'?99:1};}
function mem_tight(s,lim) {return tight;}
function pidalive(pid) {return busy;}
function readpid() {return busy?'123':null;}
function system(cmd,ms) {
 push(commands,{cmd:cmd,timeout:ms});
 files[TMP+'/quality-curl.txt'] = mode=='bad-output'?'malformed':
    mode=='http'?'403 0.155 0.155':mode=='redirect'?'302 0.187 0.200':
    mode=='timeout'?'000 0.000 2.000':'200 0.187 0.200';
 return mode=='timeout'?28:mode=='tls'?60:mode=='kill'?-9:0;
}
'''


@unittest.skipUnless(os.getenv('UCODE'), 'set UCODE for native quality tests')
class QualityTests(unittest.TestCase):
    def execute(self, checks):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / 'quality.uc'
            p.write_text(SETUP + (HERE / 'quality_command.uc').read_text() + checks)
            cmd = [os.environ['UCODE']]
            if os.getenv('UCODE_LIB'):
                cmd += ['-L', os.environ['UCODE_LIB']]
            result = subprocess.run(cmd + [str(p)], text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)

    def test_https_head_semantics_timeouts_and_safe_fixed_requests(self):
        self.execute(r'''
let site=QUALITY_SITES[0],r=quality_sample(site);
if(r.state!='pass' || r.ms!=187 || r.status!=200 || !r.checked)exit(10);
let command=commands[0];
for(let part in ['exec curl -q','--head','--output /dev/null','--connect-timeout 1','--max-time 2','--retry 0',"--noproxy '*'","--proto '=https'",site.url])
 if(index(command.cmd,part)<0)exit(11);
if(command.timeout!=3000)exit(12);
for(let part in ['--insecure','--location','--resolve','--proxy ','--interface','CFIP_MARK','/client/v4/'])
 if(index(command.cmd,part)>=0)exit(13);
mode='timeout';r=quality_sample(site);if(r.state!='timeout'||r.ms!=null)exit(14);
mode='kill';r=quality_sample(site);if(r.state!='timeout'||r.ms!=null)exit(15);
mode='tls';r=quality_sample(site);if(r.state!='failed'||r.ms!=null)exit(16);
mode='http';r=quality_sample(site);if(r.state!='http'||r.status!=403||r.ms!=null)exit(17);
mode='redirect';r=quality_sample(site);if(r.state!='pass'||r.status!=302||index(r.reason,'未跟随')<0)exit(18);
mode='bad-output';r=quality_sample(site);if(r.state!='failed'||r.ms!=null)exit(19);
if(length(QUALITY_SITES)!=8 || QUALITY_SITES[4].group!='海外站点')exit(20);
print('quality HTTPS PASS');
''')

    def test_batch_rotation_cooldown_resource_skip_and_no_false_timestamp(self):
        self.execute(r'''
if(cmd_qualityrun()!=0 || length(commands)!=4)exit(10);
let j=quality_read();if(j.running||length(j.rows)!=4||j.cursor!=2)exit(11);
let names=join(',',map(j.rows,(r)=>r.id));if(names!='baidu,qq,youtube,github')exit(12);
let oldtime=j.rows[0].checked;
cmd_qualityrun();if(length(commands)!=4)exit(13);
j.started=time()-61;files[QUALITYF]=sprintf('%J',j);mode='http';cmd_qualityrun();
j=quality_read();if(length(commands)!=8||length(j.rows)!=8||j.cursor!=0)exit(14);
if(j.rows[0].checked!=oldtime||j.rows[4].state!='http'||j.rows[4].ms!=null)exit(15);
j.started=time()-61;files[QUALITYF]=sprintf('%J',j);tight=true;
cmd_qualityrun();j=quality_read();if(length(commands)!=8||j.rows[0].checked!=oldtime||!j.notice)exit(16);
tight=false;mode='cpu';cmd_qualityrun();if(length(commands)!=8)exit(17);
mode='ok';busy=true;cmd_qualityrun();if(length(commands)!=8)exit(18);
busy=false;mode='timeout';cmd_qualityrun();j=quality_read();
if(length(commands)!=12||j.rows[4].state!='timeout'||j.rows[4].ms!=null)exit(19);
if(files[QUALITYF+'.new']||files[TMP+'/quality-curl.txt'])exit(20);
files[QUALITYF]='invalid';if(length(keys(quality_read())))exit(21);
print('quality rotation PASS');
''')


if __name__ == '__main__':
    unittest.main()
