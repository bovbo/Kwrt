from pathlib import Path
import json,os,subprocess
D=Path(__file__).resolve().parents[1]; shell=(D/'custom/homeproxy-ui-layer.sh').read_text(); marker="  cat > \"$WORK/ranked-domains.uc\" <<'__HP_RANKED_UC_END__'\n"; start=shell.index(marker)+len(marker); block=shell[start:shell.index('\n__HP_RANKED_UC_END__',start)]; U=os.environ.get('UCODE','ucode'); env=dict(os.environ)
def run(p4=(),d4=(),p=(),d=(),cs=None,main=True):
 cs=cs or {'domain':[],'domain_suffix':[],'domain_keyword':[],'domain_regex':[],'ip_cidr':[]}
 inp={'p4':p4,'d4':d4,'p':p,'d':d,'cs':cs,'main':main}
 pre='let x='+json.dumps(inp)+'; let proxy_ipv4_domain_list=x.p4,direct_ipv4_domain_list=x.d4,proxy_domain_list=x.p,direct_domain_list=x.d,cs_set=x.cs,main_node=x.main?"node":"",main_out_tag="proxy-out",routing_mode="bypass_mainland_china"; function isEmpty(x){return !x;}\n'
 pre+='let config={dns:{rules:[{action:"pre-dns"},{rule_set:"proxy-ipv4-domain",action:"route"},{rule_set:"direct-ipv4-domain",action:"route"},{rule_set:"proxy-domain",action:"route"},{rule_set:"direct-domain",action:"route"},{action:"post-dns"}]},route:{rules:[{action:"pre-route"},{rule_set:"proxy-ipv4-domain",action:"route"},{rule_set:"direct-ipv4-domain",action:"route"},{rule_set:"proxy-domain",action:"route"},{rule_set:"direct-domain",action:"route"},{rule_set:"customsite-direct",action:"route",outbound:"direct-out"},{ip_cidr:["192.0.2.0/24"],action:"route",outbound:"direct-out"},{action:"post-route"}]}};\n'
 output=subprocess.check_output([U,'-e',pre+block+'\nprint(sprintf("%J",config));'],env=env,text=True)
 return json.loads(output)
def match(r,host,q=None):
 if q is not None and 'query_type' in r and q not in r['query_type']:return False
 for k in ('domain','domain_keyword','domain_suffix'):
  for x in r.get(k,[]):
   if (k=='domain' and host==x) or (k=='domain_keyword' and x in host) or (k=='domain_suffix' and (host==x or host.endswith('.'+x.lstrip('.')))):return True
 return False
def first(c,part,host,q=None):return next((r for r in c[part]['rules'] if match(r,host,q)),None)
def case(kw,host,want,reqdns=None):
 c=run(**kw);route=first(c,'route',host); assert route and route['outbound']==want,(kw,host,route)
 dns=first(c,'dns',host,1);expected='main-dns' if want=='proxy-out' else 'china-dns';assert dns and dns['server']==expected,(kw,host,dns)
 if reqdns:
  dns=first(c,'dns',host,28);assert dns['action']==reqdns,(kw,host,dns)
 assert c['route']['rules'][0]['action']=='pre-route' and c['dns']['rules'][0]['action']=='pre-dns'
 assert any(x.get('rule_set')=='customsite-direct' for x in c['route']['rules']);assert any('ip_cidr' in x for x in c['route']['rules'])
case(dict(d=['cloudflare.com'],p=['dash.cloudflare.com']),'dash.cloudflare.com','proxy-out')
case(dict(d=['cloudflare.com'],p=['dash.cloudflare.com']),'api.cloudflare.com','direct-out')
case(dict(d4=['api.cloudflare.com'],p4=['cloudflare.com']),'api.cloudflare.com','direct-out','reject')
case(dict(d4=['cloudflare.com'],p4=['api.cloudflare.com']),'api.cloudflare.com','proxy-out','reject')
case(dict(d=['same.example'],p=['same.example']),'same.example','proxy-out','route')
case(dict(d4=['same.example'],p4=['same.example']),'same.example','proxy-out','reject')
case(dict(d=['sub.example.com'],p4=['example.com']),'sub.example.com','direct-out','route')
case(dict(d=['example.com'],p4=['sub.example.com']),'sub.example.com','proxy-out','reject')
case(dict(p=['example.com'],cs={'domain':['sub.example.com']}),'sub.example.com','direct-out')
case(dict(p=['example.com'],cs={'domain_suffix':['example.com']}),'example.com','proxy-out')
case(dict(p=['sub.example.com'],cs={'domain_suffix':['example.com']}),'sub.example.com','proxy-out')
case(dict(p=['example.com'],cs={'domain_suffix':['sub.example.com']}),'sub.example.com','direct-out')
c=run(main=False);assert c['route']['rules'][1]['rule_set']=='proxy-ipv4-domain' and c['dns']['rules'][1]['rule_set']=='proxy-ipv4-domain'
print('PASS actual ucode ranked blocks: 11 overlap cases, DNS A/AAAA, customsite exact/suffix, no-node, original prefix and regex/IP fallback')
P=D/'custom/homeproxy-default-lists'
def read(n):return [x.strip() for x in (P/n).read_text().splitlines() if x.strip() and not x.lstrip().startswith('#')]
cs={'domain':[],'domain_suffix':[],'domain_keyword':[],'domain_regex':[],'ip_cidr':[]}
for l in read('customsite.txt'):
 k,sep,v=l.partition('=');cs[(k.lower() if sep else 'domain')].append(v if sep else k)
inputs=dict(p4=read('proxy_ipv4_domain_list.txt'),d4=read('direct_ipv4_domain_list.txt'),p=read('proxy_list.txt'),d=read('direct_list.txt'),cs=cs)
c=run(**inputs);domains=[]
for key,kind in [('p4','domain_keyword'),('d4','domain_keyword'),('p','domain_keyword'),('d','domain_keyword')]:
 for v in inputs[key]:domains.append((v.lower(),kind,key[0]=='p',key.endswith('4')))
for kind in ('domain','domain_suffix','domain_keyword'):
 for v in cs[kind]:domains.append((v.lower(),kind,False,False))
def matches(x,host):
 v,k,_,_=x
 return (host==v if k=='domain' else v in host if k=='domain_keyword' else host==v or host.endswith('.'+v.lstrip('.')))
checks=0
for host in sorted({v for v,k,_,_ in domains if k!='domain_keyword' or '.' in v}):
 candidates=[x for x in domains if matches(x,host)]
 if not candidates:continue
 expected=sorted(candidates,key=lambda x:(-len(x[0]),-int(x[2]),-int(x[3]),x[1]))[0]
 rule=first(c,'route',host)
 assert rule and rule['outbound']==('proxy-out' if expected[2] else 'direct-out'),(host,expected,rule)
 dns=first(c,'dns',host,28)
 assert dns and (dns['action']=='reject')==expected[3],(host,expected,dns)
 checks+=1
print('PASS actual uploaded lists: compared',checks,'candidate hostnames, DNS AAAA policy and routing to ranked matcher; generated rules',len(c['route']['rules']),len(c['dns']['rules']))
