#!/usr/bin/env python3
"""Test the actual BusyBox installer transform on isolated generator fixtures."""
import os,pathlib,subprocess,tempfile
ROOT=pathlib.Path(__file__).resolve().parents[1]
shell=(ROOT/'custom/homeproxy-ui-layer.sh').read_text()
start='hp_app_dns_order_stage() {\n';end='\ncase "${1:-ui-fix}" in\n'
assert shell.count(start)==1 and shell.count(end)==1
fn=shell[shell.index(start):shell.index(end)]
fixture='''/* DNS start */
let config={dns:{rules:[]}}, main_node='node', routing_mode='bypass_mainland_china';
function isEmpty(v) { return !v; }
function push_dns_group(a,b) {}
if (!isEmpty(main_node)) {
  push(config.dns.rules, { domain: ['list.test'], action: 'route' });
\tif (routing_mode === 'bypass_mainland_china') {
\t\tpush_dns_group('china-dns', []);
    push(config.dns.rules, {rule_set:'geosite-cn',action:'route'});
  }
}
/* DNS end */
let cfg={source:'custom',custom_mode:'domains'}, domain_tags=[], base_tag='custom';
function each(f) { f(); }
each(() => {
\t\t/* Let the corresponding DNS server resolve these domains */
\t\tif (!length(domain_tags))
\t\t\treturn;
\t\tif (false)
\t\t\tpush(config.dns.rules, {
        rule_set: domain_tags, action:'reject'
      });
\t\telse
\t\t\tpush(config.dns.rules, {
        rule_set:domain_tags, action:'route'
      });
\t});
/* Routing rules end */
print(sprintf('%J',config));
'''
with tempfile.TemporaryDirectory(prefix='hp-app-dns-test-') as tmp:
 d=pathlib.Path(tmp);target=d/'generate_client.uc'
 cmd='set -eu\nWORK="$1"\nfail(){ echo "$*" >&2; exit 1; }\n'+fn+'\nhp_app_dns_order_stage\n'
 def run(text):
  target.write_text(text)
  r=subprocess.run(['busybox','ash','-c',cmd,'test',str(d)],text=True,capture_output=True)
  return r,target.read_text()
 r,out=run(fixture);assert r.returncode==0,(r.stdout,r.stderr)
 assert out.count('HP_APP_DNS_ORDER_V1_BEGIN')==1 and out.count('_hp_app_dns_anchor: true')==1
 assert out.count('push(hp_app_dns_rules, {')==2 and "push(domain_tags, base_tag)" in out
 r,second=run(out);assert r.returncode==0 and second==out,(r.stdout,r.stderr)
 for bad in [fixture.replace('/* DNS start */','/* changed */'),fixture.replace("if (routing_mode === 'bypass_mainland_china')", "if (false)"), fixture.replace('/* Routing rules end */','/* missing */'),out.replace('HP_APP_DNS_ORDER_V1_END','MISSING_END')]:
  r,after=run(bad);assert r.returncode!=0 and after==bad,(r.stdout,r.stderr)
 print('PASS BusyBox application DNS transform, idempotent and unknown/corrupt anchors fail closed')
 # Optional real interpreter: preflight does not require host ucode.
 ucode=os.environ.get('UCODE')
 if ucode:
  r,out=run(fixture);assert r.returncode==0
  p=subprocess.run([ucode,'-e',out],text=True,capture_output=True)
  assert p.returncode==0,(p.stdout,p.stderr)
  import json
  rules=json.loads(p.stdout)['dns']['rules']
  assert rules==[{'domain':['list.test'],'action':'route'},{'rule_set':['custom'],'action':'route'},{'rule_set':'geosite-cn','action':'route'}],rules
  print('PASS real ucode executes transformed fixture, lists -> app -> generic; no leaked anchor')
