#!/usr/bin/env python3
"""Execute the generator produced by build.sh's actual installer, with mocked UCI/ubus.
Not a full firmware build; DNS/network/core tested independently where indicated.
"""
from pathlib import Path
import copy,json,os,subprocess,tempfile
P=Path(__file__).resolve().parent
stage=Path(os.environ['HP_STAGE_DIR'])/'etc/homeproxy/scripts'
UC=os.environ['UCODE']; LIB=os.environ['UCODE_LIB']
base={'config':{'main_node':'n1','routing_mode':'bypass_mainland_china','ipv6_support':'1'},'infra':{},'control':{},'tailscale':{},
'n1':{'.type':'node','.name':'n1','type':'socks','address':'127.0.0.1','port':'1080'},
'ad':{'.type':'app_rule','.name':'ad','enabled':'1','source':'custom','custom_mode':'domains','custom_domains':'ads.google.test','custom_service_name':'ads','node':'reject-out'},
'g':{'.type':'app_rule','.name':'g','enabled':'1','source':'google','node':'main-out'},
'yt':{'.type':'app_rule','.name':'yt','enabled':'1','source':'youtube','node':'direct-out'}}
with tempfile.TemporaryDirectory(prefix='hp-full-generated-') as root:
 r=Path(root);m=r/'modules';(m/'luci').mkdir(parents=True);(r/'resources').mkdir();(r/'run').mkdir()
 h=(stage/'homeproxy.uc').read_text().replace("'/etc/homeproxy'",repr(root)).replace("'/var/run/homeproxy'",repr(root+'/run'))
 a=h.index('export function validation(datatype, data) {');b=h.index('\n};',a)+3
 h=h[:a]+'export function validation(datatype, data) { return !!data; };'+h[b:]
 (m/'homeproxy.uc').write_text(h)
 (m/'digest.uc').write_text("export function md5(s) { return 'mock-digest-' + s; }\n")
 (m/'luci/http.uc').write_text('export function urldecode_params(s) { return {}; }\n')
 (m/'ubus.uc').write_text("export function connect(){ return {call:function(a,b,c){return {'dns-server':['127.0.0.1']};}};}\n")
 (m/'uci.uc').write_text("""import {readfile} from 'fs';
export function cursor(){let db=json(readfile('FIXTURE/uci.json'));return {
load:function(n){return true;},get:function(n,s,o){return db[s]?.[o];},get_all:function(n,s){return db[s];},
foreach:function(n,k,fn){for(let x in keys(db))if(db[x]['.type']==k)fn(db[x]);}};}""".replace('FIXTURE',root))
 def run(db,direct='',proxy='',p4='',d4='',cs='', scripts=stage):
  (r/'uci.json').write_text(json.dumps(db))
  for name,data in [('direct_list.txt',direct),('proxy_list.txt',proxy),('proxy_ipv4_domain_list.txt',p4),('direct_ipv4_domain_list.txt',d4),('customsite.txt',cs)]: (r/'resources'/name).write_text(data)
  p=subprocess.run([UC,'-L',str(m),'-L',LIB,str(scripts/'generate_client.uc')],capture_output=True,text=True)
  if p.returncode: raise RuntimeError('generator failed: '+p.stderr+'\n'+p.stdout)
  return json.loads((r/'run/hiddify-core-c.json').read_text())
 baseline=Path(os.environ['HP_BASELINE_STAGE_DIR'])/'etc/homeproxy/scripts'
 for mode in ('global','bypass_mainland_china'):
  for lists in (False,True):
   db=copy.deepcopy(base);db['config']['routing_mode']=mode
   args=('direct.test\n','proxy.test\n','ipv4.test\n','','') if lists else ('','','','','')
   old=run(db,*args,scripts=baseline); c=run(db,*args)
   rules=c['dns']['rules']; rr=c['route']['rules']
   # Route vs pristine: the layer adds its own rules on purpose (net-quality inbounds,
   # ranked direct/proxy list rules, China fallback, rule-set update_interval), so
   # compare what must not change: app-rule order/outbounds, final, outbounds, rule-set tags.
   def app_rules(rr): return [(x.get('rule_set'),x.get('outbound'),x.get('action')) for x in rr if 'app-rule-' in json.dumps(x.get('rule_set'))]
   assert app_rules(c['route']['rules'])==app_rules(old['route']['rules']),(app_rules(c['route']['rules']),app_rules(old['route']['rules']))
   assert c['route'].get('final')==old['route'].get('final') and c['outbounds']==old['outbounds']
   assert {x['tag'] for x in old['route'].get('rule_set') or []} <= {x['tag'] for x in c['route'].get('rule_set') or []}
   # HP_CN_CORE_FALLBACK_V1 HP_CN_CORE_FALLBACK_V2: firewall China bypass on ->
   # core safety net sends only leaked mainland IPv4 direct (fzxb-cn4 + manual
   # IPv4); leaked mainland IPv6 must go to the main proxy, never direct-out.
   fb=[i for i,x in enumerate(c['route']['rules']) if x.get('outbound')=='direct-out' and 'fzxb-cn4' in json.dumps(x)]
   fb_tags={'fzxb-cn4','manual-cn-ip-v4'}
   assert not [x for x in c['route']['rules'] if x.get('outbound')=='direct-out' and 'geoip-cn' in json.dumps(x)], 'IPv6 China direct fallback must be gone'
   if mode=='bypass_mainland_china':
    remote={x['tag'] for x in c['route'].get('rule_set') or [] if x.get('type')=='remote'}
    def tags(x): v=x.get('rule_set'); return v if isinstance(v,list) else ([v] if v else [])
    app_idx=[i for i,x in enumerate(c['route']['rules']) if 'app-rule-' in json.dumps(x.get('rule_set'))]
    first_app=min(app_idx)
    last_app=max(app_idx)
    sniff=next(i for i,x in enumerate(c['route']['rules']) if x.get('action')=='sniff')
    assert len(fb)==1 and sniff<first_app<=last_app<fb[0],(fb,sniff,first_app,last_app)
    if lists:
     px=next(i for i,x in enumerate(c['route']['rules']) if 'proxy.test' in json.dumps(x))
     assert px<fb[0],'proxy_list domains (dnsmasq wan_proxy set) must keep matching before the China fallback'
   else:
    assert not fb,fb
   assert c['dns']['servers']==old['dns']['servers'] and c['dns'].get('strategy')==old['dns'].get('strategy')
   def pos(seq,tag):return next(i for i,x in enumerate(seq) if x.get('action')!='predefined' and tag in (x.get('rule_set') if isinstance(x.get('rule_set'),list) else [x.get('rule_set')]))  # skip HP_PROXY_V4_ONLY_V1 AAAA blanks
   ad=pos(rules,'app-rule-ads-ad');g=pos(rules,'app-rule-google-domain');y=pos(rules,'app-rule-youtube-domain')
   rg=pos(rr,'app-rule-google-domain');ry=pos(rr,'app-rule-youtube-domain')
   assert pos(rr,'app-rule-ads-ad')<rg<ry and ad<g<y
   assert rules[ad]['action']=='reject' and rules[g]['server']=='main-dns'
   assert rules[y]['server']==('china-dns' if mode=='bypass_mainland_china' else 'default-dns')
   assert not any('_hp_app_dns_anchor' in r for r in rules)
   if lists:
    assert any('proxy.test' in str(x) for x in rules[:ad]);assert any('direct.test' in str(x) for x in rules[:ad])
    assert any('ipv4.test' in str(x) for x in rules[:ad])
   if mode=='bypass_mainland_china':
    cn=pos(rules,'geosite-cn');assert y<cn
    old_cn=pos(old['dns']['rules'],'geosite-cn');old_g=pos(old['dns']['rules'],'app-rule-google-domain');assert old_cn<old_g
   print('PASS actual installer generated',mode,'lists',lists,'app order, policy, route/outbounds unchanged')
 # HP_CN_CORE_FALLBACK_V3: customsite direct IP stays before the China direct fallback.
 db_ip=copy.deepcopy(base);db_ip['config']['routing_mode']='bypass_mainland_china'
 c_ip=run(db_ip,cs='ip_cidr=203.0.113.0/24\n'); rr_ip=c_ip['route']['rules']
 fb_ip=next(i for i,x in enumerate(rr_ip) if x.get('outbound')=='direct-out' and 'fzxb-cn4' in json.dumps(x))
 cs_ip=next(i for i,x in enumerate(rr_ip) if x.get('outbound')=='direct-out' and '203.0.113.0/24' in json.dumps(x))
 assert cs_ip<fb_ip,(cs_ip,fb_ip)
 print('PASS core China fallback follows all app rules and customsite IP rules')
 # Disabled app skipped, enhancement merged with keyword rule, IP-only rule not invented.
 db=copy.deepcopy(base);db['g']['enabled']='0';db['ad']['hp_rs_enabled']='1';db['ad']['hp_rs_url']=['https://example.invalid/extra.srs']
 db['ip']={'.type':'app_rule','.name':'ip','enabled':'1','source':'custom','custom_mode':'url_ip','custom_url_ip':['https://example.invalid/ip.srs'],'node':'direct-out'}
 c=run(db);rules=c['dns']['rules']; assert not any('app-rule-google-domain' in str(x) for x in rules)
 ad=next(x for x in rules if 'app-rule-ads-ad' in x.get('rule_set',[]))
 assert ad['rule_set']==['app-rule-ads-ad-hp-rs-0','app-rule-ads-ad'] and ad['action']=='reject'
 assert not any('app-rule-ip-ip-0' in str(x) for x in rules)
 db['config']['main_node']='nil';assert run(db)==run(db,scripts=baseline)
 print('PASS disabled, enhanced custom inline, IP-only, no-main baseline identity')
 # Send selected rules emitted by actual installed generator through the real core.
 from hp_loopback_dns import trial,route
 db=copy.deepcopy(base);c=run(db);rules=c['dns']['rules']
 ad=next(x for x in rules if x.get('rule_set')==['app-rule-ads-ad'])
 google=next(x for x in rules if x.get('rule_set')==['app-rule-google-domain'] and x.get('action')=='route')
 rs=[{'tag':'app-rule-ads-ad','type':'inline','rules':[{'domain_keyword':['ads.google.test']}]}, {'tag':'app-rule-google-domain','type':'inline','rules':[{'domain_suffix':['google.test']}]}]
 result,_=trial('real-installed-generator-prefix-core',[ad,dict(google,server='test-dns'),route()],[('ads.google.test',28),('www.google.test',28),('outside.test',28)],rule_sets=rs)
 assert [x[2]['rcode'] for x in result]==[5,0,0] and [x[2]['answer_count'] for x in result]==[0,1,1]
 print('PASS selected actual generated DNS rules in test Core, dual-stack AAAA preserved')
 # Run the ENTIRE generated DNS rule list, with loopback DNS servers and inline
 # fixture replacements for remote SRS. Network/outbounds are not production.
 import socket,threading,time
 from hp_loopback_dns import serve,udp_port,ask,BIN,wait_ready
 def core_generated(label,generated,queries=None,cn=('192.0.2.0/24','2001:db8::/32')):
  sockets=[]; stops=[];threads=[];seen={}
  servers=[]
  for tag in ('china-dns','main-dns','default-dns'):
   s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind(('127.0.0.1',0));ev=threading.Event();log=[]
   t=threading.Thread(target=serve,args=(s,ev,log),daemon=True);t.start();sockets.append(s);stops.append(ev);threads.append(t);seen[tag]=log
   servers.append({'type':'udp','tag':tag,'server':'127.0.0.1','server_port':s.getsockname()[1]})
  port=udp_port()
  sets=[{'tag':'app-rule-ads-ad','type':'inline','rules':[{'domain_keyword':['ads.google.test']}]},
        {'tag':'app-rule-google-domain','type':'inline','rules':[{'domain_suffix':['google.test']}]},
        {'tag':'app-rule-youtube-domain','type':'inline','rules':[{'domain_suffix':['youtube.test']}]},
        {'tag':'geosite-cn','type':'inline','rules':[{'domain_suffix':['google.test','youtube.test']}]},
        {'tag':'geosite-noncn','type':'inline','rules':[{'domain_suffix':['foreign.test']}]},
        {'tag':'geoip-cn','type':'inline','rules':[{'ip_cidr':list(cn)}]}]
  cfg={'log':{'level':'error'},'dns':{'servers':servers,'rules':generated['dns']['rules'],'final':'main-dns','disable_cache':True},'inbounds':[{'type':'direct','tag':'dns-in','listen':'127.0.0.1','listen_port':port}],'outbounds':[{'type':'direct','tag':'direct-out'}],'route':{'rules':[{'inbound':'dns-in','action':'hijack-dns'}],'final':'direct-out','default_domain_resolver':{'server':'default-dns'},'rule_set':sets}}
  cfgpath=r/(label+'.json');cfgpath.write_text(json.dumps(cfg));logpath=r/(label+'.log')
  with logpath.open('w+') as log:
   proc=subprocess.Popen([BIN,'srun','-c',str(cfgpath)],stdout=log,stderr=log)
   try:
    wait_ready(proc,port)
    if proc.poll() is not None:log.flush();raise RuntimeError(logpath.read_text())
    answers=[ask(port,h,q) for h,q in (queries or [('ads.google.test',28),('www.google.test',1),('www.google.test',28),('www.youtube.test',28),('www.foreign.test',65)])]
    return answers,{k:list(v) for k,v in seen.items()}
   finally:
    proc.terminate();proc.wait(timeout=5)
    for ev in stops:ev.set()
    for sock in sockets:sock.close()
    for t in threads:t.join(timeout=.5)
 db=copy.deepcopy(base);db['config']['routing_mode']='bypass_mainland_china'
 before=run(db,scripts=baseline);db['config']['hp_proxy_ipv4_only']='0';after=run(db);del db['config']['hp_proxy_ipv4_only']
 old_ans,old_seen=core_generated('before',before);new_ans,new_seen=core_generated('after',after)
 assert ('www.google.test',28) in old_seen['china-dns'] and ('www.google.test',28) in new_seen['main-dns'],(old_seen,new_seen)
 assert old_ans[0]['rcode']==0 and new_ans[0]['rcode']==5,(old_ans,new_ans)
 assert new_ans[1]['answer_count']==new_ans[2]['answer_count']==new_ans[3]['answer_count']==1,new_ans
 assert ('www.youtube.test',28) in new_seen['china-dns'],new_seen
 print('PASS full generated DNS rule list in real test Core: baseline overlap reproduced, app reject/main/direct policies correct; A and AAAA retained')
 # HP_ECH_GUARD_V1: HTTPS/SVCB answered empty for every name (no ECH config reaches
 # LAN clients that use the router DNS); the baseline still forwarded them.
 # HP_DNS_STRIP_NODROP_V1: empty NOERROR (predefined), not REFUSED (reject drops after 50 hits/30 s).
 assert old_ans[4]['answer_count']==1 and new_ans[4]['rcode']==0 and new_ans[4]['answer_count']==0,(old_ans[4],new_ans[4])
 assert ('www.foreign.test',65) not in new_seen['main-dns'] and ('www.foreign.test',65) not in new_seen['china-dns'],new_seen
 print('PASS HTTPS/SVCB (type 65) answered empty (NOERROR, no upstream query) by the generated DNS rules in real test Core')
 # HP_ECH_GUARD_V1 route side: ECH outer name -> main proxy right after sniff, before any
 # direct-out rule (Cloudflare app rule, China fallback, customsite); '0' turns it off.
 db=copy.deepcopy(base);db['cf']={'.type':'app_rule','.name':'cf','enabled':'1','source':'cloudflare','node':'direct-out'}
 db['hv']={'.type':'app_rule','.name':'hv','enabled':'1','source':'custom','custom_mode':'domains','custom_domains':'huavod.com\nhuaren.live','custom_service_name':'海外视频_仅IPV4','node':'main-out'}
 c=run(db,cs='domain_suffix=direct.test\n');rr=c['route']['rules'];dr=c['dns']['rules']
 ech=[i for i,x in enumerate(rr) if x.get('domain')==['cloudflare-ech.com']]
 sniff=next(i for i,x in enumerate(rr) if x.get('action')=='sniff')
 first_direct=next(i for i,x in enumerate(rr) if x.get('outbound')=='direct-out' and not x.get('inbound'))
 assert len(ech)==1 and ech[0]==sniff+1 and ech[0]<first_direct,(ech,sniff,first_direct)
 assert rr[ech[0]]['outbound']==c['route']['final'],(rr[ech[0]],c['route']['final'])
 cf=next(i for i,x in enumerate(rr) if 'app-rule-cloudflare-ip' in json.dumps(x.get('rule_set')))
 assert ech[0]<cf
 strip=[i for i,x in enumerate(dr) if x.get('query_type')==[64,65] and x.get('action')=='predefined' and x.get('rcode')=='NOERROR' and len(x)==3]
 assert len(strip)==1 and all(x.get('inbound') for x in dr[:strip[0]]),(strip,dr[:strip[0]+1])
 vid=next(x for x in c['route']['rule_set'] if x['tag']=='video-domains-proxy')
 assert 'okhuaren.com' in vid['rules'][0]['domain_suffix'],vid
 db['config']['hp_ech_guard']='0';c0=run(db,cs='domain_suffix=direct.test\n')
 assert 'cloudflare-ech.com' not in json.dumps(c0['route']['rules']) and not [x for x in c0['dns']['rules'] if x.get('query_type')==[64,65] and len(x)==2]
 db['config']['hp_ech_guard']='0';db['config']['main_node']='nil';assert 'cloudflare-ech' not in json.dumps(run(db))
 print('PASS ECH guard: cloudflare-ech.com -> main proxy right after sniff, before Cloudflare/China/customsite direct; HTTPS/SVCB strip first; hp_ech_guard=0 off; okhuaren.com in video set')
 # HP_PROXY_V4_ONLY_V1: AAAA answered empty for every name that resolves through a
 # proxied DNS server (main-dns rules, non-China fallback, proxied final); China /
 # direct names keep AAAA; A untouched; hp_proxy_ipv4_only=0 or ipv6_support!=1 off.
 # HP_DNS_STRIP_NODROP_V1: no strip rule (query_type within 28/64/65) keeps action reject.
 db=copy.deepcopy(base);db['config']['main_node']='urltest';db['config']['main_urltest_nodes']=['n1','n2']
 db['n2']={'.type':'node','.name':'n2','type':'socks','address':'127.0.0.2','port':'1080'}
 c=run(db,'direct.test\n','proxy.test\n','ipv4.test\n','','');dr=c['dns']['rules']
 assert not [x for x in dr if x.get('action')=='reject' and x.get('query_type') and set(x['query_type'])<={28,64,65}],dr
 assert [x for x in dr if x.get('rule_set')==['app-rule-ads-ad'] and x.get('action')=='reject'],'ad-block reject must stay'
 blank=lambda x: x.get('query_type')==[28] and x.get('action')=='predefined' and x.get('rcode')=='NOERROR'
 for i,x in enumerate(dr):
  if x.get('action')=='route' and x.get('server')=='main-dns' and not x.get('inbound'):
   assert blank(dr[i-1]) or (dr[i-1].get('action')=='predefined' and 28 in dr[i-1].get('query_type',[])),(i,dr[i-1],x)
  if i and x.get('action')=='route' and x.get('server') in ('china-dns','default-dns'):
   assert not blank(dr[i-1]) or dr[i-1].get('rule_set')!=x.get('rule_set'),(i,dr[i-1],x)
 assert blank(dr[-1]) and len(dr[-1])==3,dr[-1]
 q=[('www.google.test',1),('www.google.test',28),('www.youtube.test',28),('www.foreign.test',28),('www.foreign.test',1),('unknown.test',28),('direct.test',28)]
 ans,seen=core_generated('v4only-cn',c,q)
 assert [a['answer_count'] for a in ans]==[1,0,1,0,1,1,1] and all(a['rcode']==0 for a in ans),ans
 assert ('www.google.test',28) not in seen['main-dns'] and ('www.foreign.test',28) not in seen['main-dns'],seen
 ans,seen=core_generated('v4only-noncn',c,[('unknown.test',28),('unknown.test',1)],cn=('198.51.100.0/24','2001:db9::/32'))
 assert [a['answer_count'] for a in ans]==[0,1] and all(a['rcode']==0 for a in ans),ans
 db['config']['hp_proxy_ipv4_only']='0';c0=run(db,'direct.test\n','proxy.test\n','ipv4.test\n','','')
 assert not [x for x in c0['dns']['rules'] if blank(x) and x.get('rule_set')=='geosite-noncn'] and not blank(c0['dns']['rules'][-1])
 ans,_=core_generated('v4only-off',c0,[('www.google.test',28),('www.foreign.test',28)]);assert [a['answer_count'] for a in ans]==[1,1],ans
 db['config']['hp_proxy_ipv4_only']='1';db['config']['ipv6_support']='0';c6=run(db,'direct.test\n','proxy.test\n','ipv4.test\n','','')
 assert not blank(c6['dns']['rules'][-1])
 print('PASS proxy IPv4-only DNS: proxied AAAA empty (main-dns rules, non-CN fallback, final), China/direct AAAA kept, A kept, off by hp_proxy_ipv4_only=0; strip rules never reject')
