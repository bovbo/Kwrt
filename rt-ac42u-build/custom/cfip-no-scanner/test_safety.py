#!/usr/bin/env python3
"""Native-ucode regression tests for adaptive selection and DNS safety.
Use UCODE and optionally UCODE_LIB. All network/file operations are mocked.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent


@unittest.skipUnless(os.getenv('UCODE'), 'set UCODE for native runtime tests')
class SafetyTests(unittest.TestCase):
    def execute(self, setup, source, checks):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / 'case.uc'
            p.write_text(setup + (HERE / source).read_text() + checks)
            cmd = [os.environ['UCODE']]
            if os.getenv('UCODE_LIB'):
                cmd += ['-L', os.environ['UCODE_LIB']]
            r = subprocess.run(cmd + [str(p)], text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr + r.stdout)

    def test_dns_no_shrink_partial_create_delete_failure_and_readback(self):
        self.execute(r'''
let S={}, calls=[], mode='ok', records=[];
function log(s) {}
function cferr(j) {return 'mock';}
function sameset(a,b) {return join(',',sort(a))==join(',',sort(b));}
function cf(C,method,path,data) {
 push(calls,method);
 if(method=='GET') {
  if(mode=='read-fail') return null;
  if(mode=='mismatch' && length(calls)>1) return {success:true,result:[]};
  if(mode=='paged') return {success:true,result:records,result_info:{total_count:200}};
  return {success:true,result:map(records,(x)=>{return {id:x.id,content:x.content};})};
 }
 if(method=='POST') {
  if(mode=='partial' && data.content=='new2') return {success:false};
  push(records,{id:data.content,content:data.content}); return {success:true};
 }
 if(mode=='delete-fail') return {success:false};
 let id=split(path,'/');id=id[length(id)-1];
 records=filter(records,(x)=>x.id!=id);return {success:true};
}
function reset(m) {mode=m;calls=[];records=[{id:'o1',content:'old1'},{id:'o2',content:'old2'}];}
''', 'dns_sync.uc', r'''
reset('ok'); if(syncdns({},'z','unit.invalid','A',['new1'])) exit(10);
if(join(',',calls)!='GET' || length(records)!=2) exit(11);
reset('partial'); if(syncdns({},'z','unit.invalid','A',['new1','new2'])) exit(12);
if(index(calls,'DELETE')>=0 || length(records)!=3) exit(13);
reset('delete-fail');if(syncdns({},'z','unit.invalid','A',['new1','new2'])) exit(14);
reset('mismatch');if(syncdns({},'z','unit.invalid','A',['new1','new2'])) exit(15);
reset('read-fail');if(syncdns({},'z','unit.invalid','A',['new1','new2']) || length(calls)!=1) exit(16);
reset('ok');if(!syncdns({},'z','unit.invalid','AAAA',['new1','new2'])) exit(17);
if(!sameset(map(records,(r)=>r.content),['new1','new2'])) exit(18);
if(calls[length(calls)-1]!='GET') exit(19);
reset('ok');if(!syncdns({},'z','unit.invalid','A',['old1','old2']) || length(calls)!=1) exit(20);
reset('paged');if(syncdns({},'z','unit.invalid','A',['new1','new2']) || length(calls)!=1) exit(21);
S.ownership_unknown={v4:true};reset('ok');if(syncdns({},'z','unit.invalid','A',['new1','new2']) || length(calls)) exit(22);
print('DNS safety: PASS');
''')

    def test_24_slots_fill_after_failures_and_confirmation_failures(self):
        self.execute(r'''
function min2(a,b) {return a<b?a:b;}
function bnum(v,lo,hi,d) {return v==null?d:+v;}
function num(v,d) {return v==null?d:+v;}
function fnum(v,d) {return v==null?d:+v;}
function sq(s) {return s;}
function log(s) {}
function stat(p) {return true;}
function govern(C) {return 1;}
function div16_pick(a,n) {return slice(a,0,n);}
function score_ent(C,e) {return e.mbps;}
let S={dl:0,blocked:0,fdl:time()+1000},L={req:0},calls=0,mode='ok';
function dl_add(f,b) {S.dl+=b;}
function sh(cmd) {
 calls++;let fail=(mode=='first-fail' && calls<=2)||(mode=='confirm-fail' && calls==25);
 return sprintf('%J',{ok:!fail,status:200,bytes:1000000,steady_bytes:4000000,seconds:4,host:'t0.speed.cloudflare.com'});
}
function reset(m) {S={dl:0,blocked:0,fdl:time()+1000};L={req:0};calls=0;mode=m;}
function entries() {let a=[];for(let i=0;i<48;i++) push(a,{ip:'192.0.2.'+(i+1),mbps:8});return a;}
''', 'steady-main.uc', r'''
let C={speed_connections:1,min_speed:1,speed_confirm_top:0,mark:'0x2024'};
let r=steady_final(C,'v4',entries(),24,1000000000);
if(length(r)!=24 || calls!=24) exit(10);
reset('first-fail');r=steady_final(C,'v6',entries(),24,1000000000);
if(length(r)!=24 || calls!=26) exit(11);
reset('confirm-fail');C.speed_confirm_top=3;r=steady_final(C,'v4',entries(),24,1000000000);
if(length(r)!=24 || calls!=28 || length(filter(r,(e)=>e.confirm_failed))) exit(12);
if(length(filter(r,(e)=>e.steady.confirmed))!=2) exit(13);
reset('ok');C.speed_confirm_top=3;r=steady_final(C,'v4',entries(),24,25000000);
if(length(r)!=24 || calls!=24 || S.dl!=24000000) exit(14);
reset('ok');S.fdl=time()-1;r=steady_final(C,'v4',entries(),24,1000000000);
if(length(r)||calls) exit(15);
reset('ok');C._skip_speed=true;r=steady_final(C,'v4',entries(),24,1000000000);
if(length(r)!=48||calls) exit(16);
reset('ok');C._skip_speed=false;C.speed_confirm_top=0;
let cached=[{ip:'192.0.2.1',mbps:99,cached:true}];r=steady_final(C,'v4',cached,1,1000000000);
if(!r[0].initial_cached || r[0].mcis_mbps!=null || r[0].initial_mbps!=99) exit(17);
print('24-slot selection and confirmation: PASS');
''')

    def test_allocation_preserves_existing_owners_on_partial_dns_updates(self):
        self.execute(r"""
let S={current_dns:{'a.invalid':{v4:{ok:true,ips:['old-a']}},'b.invalid':{v4:{ok:true,ips:['old-b']}}}};
""", 'dns_allocate.uc', r"""
let result=deal_owned([{ip:'old-b'},{ip:'new-1'},{ip:'old-a'},{ip:'new-2'}],['a.invalid','b.invalid'],2,'v4');
if(join(',',map(result[0],(e)=>e.ip))!='old-a,new-1' || join(',',map(result[1],(e)=>e.ip))!='old-b,new-2') exit(10);
S.current_dns['a.invalid'].v4.ips=['duplicate'];S.current_dns['b.invalid'].v4.ips=['duplicate'];
result=deal_owned([{ip:'duplicate'},{ip:'new'}],['a.invalid','b.invalid'],2,'v4');
if(length(result[0])+length(result[1])!=1) exit(11);
print('allocation ownership: PASS');
""")

    def test_random_prefix_yield_isolated_profiles_and_cooldown_rotation(self):
        self.execute(r'''
const DIR='/mock',NETMEM='/mock/netmem.json';
let S={},saved=null;
function readfile(p) {return p==NETMEM?'{}':(saved||'{}');}
function writefile(p,text) {saved=text;}
function log(s) {}
function netmem_prefix_ok(f,p) {return true;}
''', 'scan_memory.uc', r'''
let C={profile_isp:'A',profile_region:'R',profile_access:'wired'};
scanmem_init(C);
scanmem_note('v4','192.0.2.0/24',1,0);if(length(keys(S.scanrows))) exit(10);
scanmem_note('v4','192.0.2.0/24',30,0);scanmem_note('v4','192.0.2.0/24',30,0);
scanmem_note('v4','198.51.100.0/24',30,0);scanmem_note('v4','198.51.100.0/24',30,0);
scanmem_note('v4','203.0.113.0/24',30,15);
let ordered=scanmem_order('v4',['192.0.2.0/24','198.51.100.0/24','203.0.113.0/24']);
if(length(ordered)!=2 || ordered[0]!='203.0.113.0/24') exit(11);
netmem_write(' {"items":[{"prefix":"test-A"}]}');scanmem_save();
let savedA=S.scanprofile;
S={};scanmem_init({profile_isp:'B'});
if(length(keys(S.scanrows)) || length(S.scanmem.profiles[S.scanprofile].netmem)) exit(12);
scanmem_save();S={};scanmem_init(C);
if(length(keys(S.scanrows))!=3 || S.scanmem.profiles[S.scanprofile].netmem[0].prefix!='test-A') exit(13);
scanmem_note('v4','192.0.2.0/24',30,10);
if(S.scanrows['v4|192.0.2.0/24'].cooldown || S.scanrows['v4|192.0.2.0/24'].misses) exit(14);
for(let i=0;i<12;i++){S={};scanmem_init({profile_isp:'ISP'+i});scanmem_save();}
if(length(keys(json(saved).profiles))>8) exit(15);
print('prefix-yield memory: PASS');
''')


if __name__ == '__main__':
    unittest.main(verbosity=2)
