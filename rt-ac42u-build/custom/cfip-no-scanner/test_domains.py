"""Native domain-policy tests: all DNS/firewall/mcis effects are mocked."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from test_installer import payload, vm

HERE=Path(__file__).resolve().parent

@unittest.skipUnless(os.getenv('UCODE'),'set UCODE')
class DomainTests(unittest.TestCase):
    def execute(self,case):
        backend=payload(HERE/'cfip-install.sh')['usr/bin/cfip'][1].decode()
        validator=backend[backend.index('function latency_ip_valid('):backend.index('function latency_targets(')]
        setup=r'''
let files={},commands=[],dnsrc=0,tight=false,mark=true,bypass=true,mciscalls=0;
let configuredNames=['chosen.invalid','pending.invalid','bad.invalid'],configuredHosts=['node.invalid','second.invalid'],dnsText=null;
const TMP='/mock',DIR='/data',VERSION='test',BIN='/mcis',SELF='/cfip';
function sq(s){return "'"+s+"'";}
function readfile(p){return files[p];}
function writefile(p,v){files[p]=v;return length(v);}
function unlink(p){delete files[p];return true;}
function rename(a,b){files[b]=files[a];delete files[a];return true;}
function mkdirs(){}
function readpid(){return null;}
function pidalive(p){return false;}
function min2(a,b){return a<b?a:b;}
function bnum(v,a,b,d){return v==null?d:+v;}
function fnum(v,d){return v==null||v==''?d:+v;}
function loadcfg(){return {probe_host:configuredHosts[0],probe_all:configuredHosts,use_v4:'1',use_v6:'1',mark:'0x2024'};}
function loadaccts(C){return [{both:configuredNames,v4:[],v6:[]}];}
function acct_names(A){return A.both;}
function sysload(ms){return {cpu:1};}
function mem_tight(s,l){return tight;}
function mcis_info(){return {neo:true};}
function stat(p){return true;}
function readcsv(p){return [{ip:'192.0.2.10',ok:'true',score_ms:'12.3',connect_ms:'4',tls_ms:'8',colo:'TST'},
 {ip:'198.51.100.99',ok:'true',score_ms:'1'}];}
function system(cmd,ms){
 push(commands,cmd);
 if(index(cmd,'nslookup')==0){
  files[TMP+'/domain-lookup.txt']=dnsText!=null?dnsText:index(cmd,'pending.invalid')>=0?'Name: pending.invalid\nAddress: 192.0.2.20\n':
    'Server: resolver\nAddress: 192.0.2.53#53\n\nNon-authoritative answer:\nName: chosen.invalid\nAddress: 192.0.2.10\nAddress: 2001:db8::10\nAddress: 192.0.2.11\n';
  return index(cmd,'bad.invalid')>=0?1:dnsrc;
 }
 if(index(cmd,'cfip-bypass')>=0)return bypass?0:1;
 if(index(cmd,'-check-mark-socket')>=0){files[TMP+'/domain-mark.txt']=mark?'SO_MARK OK':'失败';return mark?0:1;}
 if(index(cmd,'-cidr-file')>=0)mciscalls++;
 return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            p=Path(td)/'case.uc';p.write_text(setup+validator+(HERE/'domain_monitor_v18.uc').read_text()+case)
            r=subprocess.run(vm()+[str(p)],capture_output=True,text=True)
            self.assertEqual(r.returncode,0,r.stderr+r.stdout)

    def test_dns_parser_excludes_resolver_and_validates_names(self):
        self.execute(r'''
if(domain_valid('x.invalid;touch')||domain_valid('-bad.invalid')||domain_valid('x..invalid')||!domain_valid('good-name.invalid'))exit(10);
let a=domain_answers('Server: a\nAddress: 192.0.2.53#53\n\nName: x.invalid\nAddress 1: 192.0.2.10 x.invalid\nAddress 2: 2001:db8::1\n');
if(length(a)!=2||a[0]!='192.0.2.10'||a[1]!='2001:db8::1')exit(11);
if(length(domain_answers('Server: a\nAddress: 192.0.2.53#53\n')))exit(12);
''')

    def test_actual_dns_intersection_only_and_actual_sni_pairs(self):
        self.execute(r'''
files[DIR+'/last.json']=sprintf('%J',{dns:[{name:'chosen.invalid',ok:true,vts:123,v4:['192.0.2.10'],v6:['2001:db8::10']},
 {name:'pending.invalid',ok:false,v4:['192.0.2.20']}],pool:[{ip:'203.0.113.99',used:true,selected:true}]});
if(cmd_domainrun()!=0)exit(10);let j=domain_read();
if(j.running||length(j.domains)!=3||j.target_total!=2||mciscalls!=2)exit(11);
if(j.domains[0].addresses[0]=='192.0.2.53'||length(j.domains[0].verified)!=2)exit(12);
if(length(j.domains[1].verified)||length(j.domains[2].verified))exit(13);
if(length(j.rows)!=4)exit(14);
for(let r in j.rows)if(r.ip=='198.51.100.99'||r.ip=='203.0.113.99'||r.ip=='192.0.2.11'||index(['node.invalid','second.invalid'],r.host)<0)exit(15);
if(j.rows[0].state!='pass'||j.rows[0].ms!=12.3||j.rows[2].state!='unknown'||j.rows[2].ms!=null)exit(16);
let cmd=join('\n',commands);if(index(cmd,"-host 'node.invalid'")<0||index(cmd,'-download-top 0 -strict')<0||index(cmd,' -concurrency 2 ')<0)exit(17);
if(index(cmd,'api.cloudflare.com')>=0||index(cmd,'--proxy')>=0||index(cmd,"-host 'chosen.invalid'")>=0)exit(18);
let n=length(commands);cmd_domainrun();if(length(commands)!=n)exit(19);
''')

    def test_no_pool_fallback_failed_dns_and_mark_fail_closed(self):
        self.execute(r'''
files[DIR+'/last.json']=sprintf('%J',{dns:[{name:'chosen.invalid',ok:true,v4:['192.0.2.10'],v6:[]}],pool:[{ip:'203.0.113.99',used:true}]});
mark=false;cmd_domainrun();if(mciscalls)exit(10);
let j=domain_read();if(!j.notice||length(j.rows))exit(11);
j.requested=time()-61;domain_write(j);mark=true;dnsrc=1;cmd_domainrun();j=domain_read();
if(mciscalls||j.target_total||length(j.rows)||j.domains[0].dns_ok||length(j.domains[0].addresses))exit(12);
j.requested=time()-61;domain_write(j);dnsrc=0;files[DIR+'/last.json']=sprintf('%J',{pool:[{ip:'203.0.113.99',used:true,selected:true}]});
cmd_domainrun();if(mciscalls||domain_read().target_total)exit(13);
''')

    def test_pair_rotation_config_change_and_no_official_fallback(self):
        self.execute(r'''
configuredNames=['chosen.invalid'];let ips=[];dnsText='Name: chosen.invalid\n';
for(let i=1;i<=10;i++){push(ips,'192.0.2.'+i);dnsText+='Address: 192.0.2.'+i+'\n';}
files[DIR+'/last.json']=sprintf('%J',{dns:[{name:'chosen.invalid',ok:true,v4:ips,v6:[]}]});
cmd_domainrun();let j=domain_read();if(j.pair_total!=20||j.cursor!=8||length(j.rows)!=8)exit(10);
j.requested=time()-61;domain_write(j);cmd_domainrun();j=domain_read();if(j.cursor!=16||length(j.rows)!=16)exit(11);
j.requested=time()-61;domain_write(j);cmd_domainrun();j=domain_read();if(j.cursor!=4||length(j.rows)!=20)exit(12);
let before=length(commands);configuredHosts=[];cmd_domainrun();if(length(commands)!=before)exit(13);
configuredHosts=['new-node.invalid'];cmd_domainrun();j=domain_read();
for(let r in j.rows)if(r.host!='new-node.invalid')exit(14);
if(index(join('\n',commands),"-host 'speed.cloudflare.com'")>=0)exit(15);
''')

    def test_round_robin_targets_stale_dns_and_address_family(self):
        self.execute(r'''
let domains=[{checked:time(),verified:['192.0.2.1','2001:db8::1','192.0.2.1']},{checked:1,verified:['192.0.2.9']}];
let c={use_v4:'1',use_v6:'1'};if(length(domain_targets(domains,c))!=2)exit(10);
c.use_v6='0';let t=domain_targets(domains,c);if(length(t)!=1||t[0]!='192.0.2.1')exit(11);
files[DOMAIN_MON]=sprintf('%J',{host:'node.invalid',rows:[{ip:'192.0.2.2',state:'pass'}]});
if(length(domain_read().rows)||length(domain_read().hosts))exit(12);
''')

if __name__=='__main__':unittest.main()
