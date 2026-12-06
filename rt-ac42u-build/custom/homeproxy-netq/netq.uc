#!/usr/bin/ucode
/* HomeProxy real-time network quality:
 *  - CN 4 sites + CN exit: strict Mainland direct DNS + direct WAN (never via proxy)
 *  - Overseas 6 sites: real-time parallel Clash API /proxies/<dedicated_group>/delay
 *    matching each site's HomeProxy app_rule group (balancer / urltest / chain / main-out)
 *  - Proxy exit IP: real-time trace via main proxy outbound */
import {readfile,writefile,rename,unlink,stat,open,readlink,mkdir,popen} from 'fs';

const TMP='/tmp/homeproxy-netq',RESULT=TMP+'/result.json';
const UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
const CN=[
 ['baidu','百度','https://www.baidu.com/',0,'www.baidu.com'],
 ['qq','腾讯 QQ','https://im.qq.com/',0,'im.qq.com'],
 ['taobao','淘宝','https://www.taobao.com/',0,'www.taobao.com'],
 ['jd','京东','https://www.jd.com/',0,'www.jd.com']
];
const FG=[
 ['google','Google','https://www.gstatic.com/generate_204'],
 ['youtube','YouTube','https://www.youtube.com/generate_204'],
 ['github','GitHub','https://github.com/robots.txt'],
 ['chatgpt','ChatGPT','https://chatgpt.com/cdn-cgi/trace'],
 ['claude','Claude','https://claude.ai/cdn-cgi/trace'],
 ['cloudflare','Cloudflare','https://cp.cloudflare.com/generate_204']
];
const BUILTIN_NAMES={
 youtube:'YouTube',
 google:'Google',
 github:'GitHub',
 ai_noncn:'AI 服务',
 cloudflare:'Cloudflare',
 telegram:'Telegram',
 twitter:'Twitter/X',
 tiktok:'TikTok'
};
const CN_EXIT_URL='https://r.inews.qq.com/api/ip2city';
const CN_EXIT_FALLBACK='https://4.ipw.cn/';
const PROXY_EXIT_URL='https://www.cloudflare.com/cdn-cgi/trace';

function sq(s){return "'"+replace(''+s,"'","'\\''")+"'";}
function sh(s){let p=popen(s);if(!p)return '';let v=p.read('all');p.close();return v;}
function hp_json(s){try{let j=json(s||'{}');return type(j)=='object'?j:{};}catch(e){return {};}}
function hp_encode(s){
 s=''+s;
 let out='';
 for(let i=0;i<length(s);i++){
  let c=substr(s,i,1);
  out+=match(c,/^[A-Za-z0-9_.~-]$/)?c:sprintf('%%%02X',ord(c));
 }
 return out;
}

function valid_ip(ip){
 if(type(ip)!='string'||length(ip)>45)return false;
 if(index(ip,':')>=0){
  if(!match(ip,/^[0-9a-fA-F:]+$/)||index(ip,':::')>=0)return false;
  let halves=split(ip,'::'),parts=filter(split(ip,':'),(p)=>length(p)>0);
  if(length(halves)>2||(length(halves)==1&&length(parts)!=8)||(length(halves)==2&&length(parts)>=8))return false;
  if(length(halves)==1&&(substr(ip,0,1)==':'||substr(ip,-1)==':'))return false;
  for(let p in parts)if(length(p)>4)return false;
  return true;
 }
 let parts=split(ip,'.');if(length(parts)!=4)return false;
 for(let n in parts)if(!match(n,/^[0-9]{1,3}$/)||int(n)>255)return false;
 return true;
}

function hp_config(){
 for(let path in ['/var/run/homeproxy/hiddify-core-c.json','/var/run/homeproxy/hiddify-c.json','/var/run/homeproxy/sing-box-c.json']){
  let text=readfile(path);if(!text)continue;
  let cfg=hp_json(text),a=(cfg.experimental||{}).clash_api||{};
  let m=match(a.external_controller||'',/^([^:]+|\[[^\]]+\]):([0-9]{1,5})$/);
  let port=m?int(m[2]):9096;
  if(port<1||port>65535)port=9096;
  let host=(m&&index(m[1],':')>=0)?'[::1]':'127.0.0.1';
  let secret=''+(a.secret||'');
  if(length(secret)>512||match(secret,/[[:cntrl:]]/))return {error:'Clash API 认证配置格式不受支持'};
  let signature=match(trim(sh('sha256sum '+sq(path)+' 2>/dev/null')),/^[0-9a-f]{64}/);
  return {
   signature:signature?signature[0]:('ts-'+length(text)),
   cfg:cfg,
   port:port,
   base:'http://'+host+':'+port,
   secret:secret
  };
 }
 return {error:'HomeProxy 客户端尚未运行（未找到运行配置）'};
}

let HP_API_SEQ=0;
function hp_api(h,path,timeout){
 let suffix=(readlink('/proc/self')||'p')+'.'+(++HP_API_SEQ),
     cf=TMP+'/api.'+suffix+'.conf',out=TMP+'/api.'+suffix+'.json',meta=TMP+'/api.'+suffix+'.meta',
     fp=open(cf,'w',0600);
 if(!fp)return {error:'无法创建本地 API 认证文件'};
 if(length(h.secret))fp.write('header = '+sprintf('%J','Authorization: Bearer '+h.secret)+'\n');
 fp.close();
 unlink(out);unlink(meta);
 let of=open(out,'w',0600);if(!of){unlink(cf);return {error:'无法创建本地 API 结果文件'};}of.close();
 let rc=system('curl -q --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=http')+' --request GET --connect-timeout 2 --max-time '+timeout+
  ' --max-filesize 2097152 --config '+sq(cf)+' --output '+sq(out)+' --write-out '+sq('%{http_code}')+' '+sq(h.base+path)+' >'+sq(meta)+' 2>/dev/null',int((timeout+2)*1000));
 let code=int(trim(readfile(meta)||'0')),body=hp_json(readfile(out));
 unlink(cf);unlink(out);unlink(meta);
 return {rc:rc,status:code,body:body};
}

function find_cfg_item(cfg,tag){
 for(let o in cfg.outbounds||[])if(o.tag==tag)return o;
 for(let e in cfg.endpoints||[])if(e.tag==tag)return e;
 return null;
}

function mode_cn_label(ty){
 ty=lc(''+(ty||''));
 if(ty=='balancer'||ty=='loadbalance'||ty=='load-balance')return '负载均衡';
 if(ty=='urltest'||ty=='url-test')return '测速组';
 if(ty=='fallback')return '故障转移';
 if(ty=='selector'||ty=='select')return '手动组';
 return '';
}

/* Parse /etc/config/homeproxy app_rule & node labels cleanly without external deps */
function parse_hp_uci(){
 let raw=readfile('/etc/config/homeproxy')||'';
 let rules=[],nodeLabels={},cur=null;
 for(let line in split(raw,'\n')){
  let s=trim(line);
  if(!length(s)||substr(s,0,1)=='#')continue;
  let cm=match(s,/^config\s+([A-Za-z0-9_]+)(?:\s+['"]?([^'"\s]+)['"]?)?/);
  if(cm){
   if(cur){
    if(cur._type=='app_rule')push(rules,cur);
    else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
   }
   cur={_type:cm[1],_name:cm[2]||'',list_vals:[]};
   continue;
  }
  if(!cur)continue;
  let om=match(s,/^(option|list)\s+([A-Za-z0-9_]+)\s+(.*)$/);
  if(!om)continue;
  let val=trim(om[3]);
  if((substr(val,0,1)=="'"&&substr(val,-1)=="'")||(substr(val,0,1)=='"'&&substr(val,-1)=='"'))
   val=substr(val,1,length(val)-2);
  if(om[1]=='list'){
   push(cur.list_vals,val);
   cur[om[2]]=(cur[om[2]]?cur[om[2]]+' ':'')+val;
  }else{
   cur[om[2]]=val;
  }
 }
 if(cur){
  if(cur._type=='app_rule')push(rules,cur);
  else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
 }
 return {rules:rules,nodeLabels:nodeLabels};
}

function resolve_rule_outbound(r,px,cfg,nodeLabels){
 if(r.enabled!='1')return null;
 let mode=r.mode||'';
 if(mode=='direct')return {tag:'direct-out',badge:'直连规则'};
 if(mode=='block')return {tag:'block-out',badge:'阻断规则'};
 let src=r.source||'';
 let title=src=='custom'?(trim(r.custom_service_name||'')||'自定义组'):(BUILTIN_NAMES[src]||src||'分流组');
 if(index(['urltest','balance','fallback'],mode)>=0){
  let label=src=='custom'?((trim(r.custom_service_name||'')||'custom')+'-'+r._name):src;
  let tag='app-'+label+'-out';
  if(px[tag]||find_cfg_item(cfg,tag)){
   let mtext=mode=='balance'?'负载均衡':mode=='urltest'?'测速组':'故障转移';
   return {tag:tag,badge:title+' · '+mtext,title:title,mode:mtext};
  }
 }
 if(r.node){
  if(r.node=='main'){
   let ftag=(cfg.route||{}).final||'main-out';
   return {tag:ftag,badge:title+' · 主节点',title:title,mode:'主节点'};
  }
  let nlabel=nodeLabels[r.node]||'';
  let cand1='cfg-'+r.node+'-out';
  if(px[cand1]||find_cfg_item(cfg,cand1))return {tag:cand1,badge:title+(nlabel?' · '+nlabel:''),title:title,mode:nlabel};
  if(nlabel&&(px[nlabel]||find_cfg_item(cfg,nlabel)))return {tag:nlabel,badge:title+' · '+nlabel,title:title,mode:nlabel};
 }
 /* Fallback scan in px for matching app-<title>*-out */
 if(length(title)){
  for(let k in keys(px)){
   if(index(k,'app-'+title)==0)return {tag:k,badge:title,title:title,mode:mode_cn_label(px[k].type)};
  }
 }
 return null;
}

function site_matches_rule(siteId,r){
 let src=lc(r.source||'');
 let hay=lc(join(' ',[r.source||'',r.custom_service_name||'',r.custom_ruleset_url||'',r.domain||'',r.domain_suffix||'',r.domain_keyword||'']));
 if(siteId=='youtube')
  return src=='youtube'||!!match(hay,/(youtube|googlevideo|ytimg|油管|视频流媒|国外视频)/);
 if(siteId=='google')
  return src=='google'||!!match(hay,/(geosite-google|\/google\.srs|\bgoogle\b|gstatic|googleapis|谷歌)/);
 if(siteId=='github')
  return src=='github'||!!match(hay,/(github|gitlab|代码托管|开发者)/);
 if(siteId=='chatgpt')
  return src=='ai_noncn'||!!match(hay,/(ai_noncn|category-ai|openai|chatgpt|ai\s*服务|ai服务|\bai\b|人工智能)/);
 if(siteId=='claude')
  return src=='ai_noncn'||!!match(hay,/(ai_noncn|category-ai|anthropic|claude|ai\s*服务|ai服务|\bai\b|人工智能)/);
 if(siteId=='cloudflare')
  return src=='cloudflare'||!!match(hay,/(cloudflare|cf网络|奈飞与cf|\bcf\b)/);
 return false;
}

function describe_outbound(tag,px,cfg){
 let p=px[tag]||{},ty=lc(''+(p.type||'')),modeText=mode_cn_label(ty);
 let curTag=tag,seen={};
 for(let d=0;d<8;d++){
  if(seen[curTag])break;
  seen[curTag]=true;
  let cp=px[curTag];
  if(!cp)break;
  let cty=lc(''+(cp.type||''));
  if(index(['selector','urltest','url-test','fallback'],cty)>=0&&type(cp.now)=='string'&&length(cp.now)){
   curTag=cp.now;
   continue;
  }
  break;
 }
 let item=find_cfg_item(cfg,curTag)||find_cfg_item(cfg,tag)||{};
 let members=type(p.all)=='array'?length(p.all):0;
 let server=item.server||item.address||'';
 let port=item.server_port||item.port||null;
 let sni=(item.tls&&item.tls.server_name)||server||'';
 let proto=item.type||ty||'proxy';
 let detour=item.detour||'';
 return {
  tag:tag,
  active:curTag,
  mode:modeText,
  members:members,
  server:server,
  port:port,
  sni:sni,
  protocol:proto,
  detour:detour
 };
}

function hp_context(h,answer){
 if(h.error)return {ok:false,reason:h.error};
 if(answer.rc!=0||answer.status!=200||type(answer.body.proxies)!='object')
  return {ok:false,reason:answer.status==401||answer.status==403?'本机 Clash API 认证失败':'本机 Clash API 不可用 ('+answer.status+')'};
 let cfg=h.cfg,px=answer.body.proxies,finalTag=(cfg.route||{}).final||'main-out';
 if(!px[finalTag]&&!find_cfg_item(cfg,finalTag))
  return {ok:false,reason:'运行配置未找到默认主出站 '+finalTag};
 if(finalTag=='direct-out'||finalTag=='block-out')
  return {ok:false,reason:'当前全局主出站为直连/阻断，未启用代理节点'};
 let info=describe_outbound(finalTag,px,cfg);
 let uciData=parse_hp_uci();
 let siteTargets={};
 let defaultMode=info.mode||(info.active!=finalTag?info.active:'');
 let defaultBadge='主节点'+(defaultMode?' · '+defaultMode:'');
 for(let s in FG){
  let sid=s[0],matched=null;
  for(let r in uciData.rules){
   if(!site_matches_rule(sid,r))continue;
   let res=resolve_rule_outbound(r,px,cfg,uciData.nodeLabels);
   if(res){matched=res;break;}
  }
  if(!matched)matched={tag:finalTag,badge:defaultBadge,title:'主节点',mode:defaultMode};
  let sub=describe_outbound(matched.tag,px,cfg);
  matched.active=sub.active;
  matched.detour=sub.detour;
  matched.protocol=sub.protocol;
  siteTargets[sid]=matched;
 }
 let displayTag=info.mode?(finalTag+' ('+info.mode+(info.members?' · '+info.members+' 节点':'')+(info.active!=finalTag?' → '+info.active:'')+')'):info.active;
 if(length(info.detour))displayTag+=' [链式前置: '+info.detour+']';
 return {
  ok:true,
  port:h.port,
  tag:displayTag,
  final_tag:finalTag,
  active_tag:info.active,
  mode:info.mode,
  members:info.members,
  server:info.server||(info.mode?'动态分组调度':'隧道端点'),
  server_port:info.port,
  sni:info.sni||(length(info.detour)?('链式隧道 → '+info.detour):'按节点/分组配置'),
  protocol:info.protocol,
  detour:info.detour,
  config_id:h.signature,
  targets:siteTargets,
  key:h.signature+'|'+finalTag+'|'+info.active
 };
}

function hp_load_context(){
 let h=hp_config();
 return {h:h,ctx:h.error?{ok:false,reason:h.error}:hp_context(h,hp_api(h,'/proxies',3))};
}

function hp_public(c){
 return c.ok?{
  ok:true,port:c.port,tag:c.tag,final_tag:c.final_tag,active_tag:c.active_tag,
  mode:c.mode,members:c.members,server:c.server,port_num:c.server_port,
  sni:c.sni,protocol:c.protocol,detour:c.detour,config_id:c.config_id,targets:c.targets
 }:{ok:false,reason:c.reason};
}

function paths(h){
 if(h.error)return {ok:false,reason:h.error};
 let cfg=h.cfg,inbs=cfg.inbounds||[],dPort=null,pPort=null,mPort=null,hasCnDnsRule=false;
 for(let i in inbs){
  if(i.tag=='hp-netq-direct'&&i.listen_port)dPort=int(i.listen_port);
  else if(i.tag=='hp-netq-proxy'&&i.listen_port)pPort=int(i.listen_port);
  else if(i.type=='mixed'&&i.listen_port&&!length(i.users||[]))mPort=int(i.listen_port);
 }
 for(let r in ((cfg.dns||{}).rules||[])){
  if(r.inbound=='hp-netq-direct')hasCnDnsRule=true;
 }
 return {
  ok:true,
  dedicated:!!(dPort&&pPort),
  has_cn_dns_rule:hasCnDnsRule,
  direct:dPort?('http://127.0.0.1:'+dPort):null,
  proxy:pPort?('http://127.0.0.1:'+pPort):(mPort?('http://127.0.0.1:'+mPort):null),
  note:(dPort&&pPort&&hasCnDnsRule)?'':'提示：重启一次 HomeProxy 后将启用独立直连 DNS 检测入口（当前已用直连 DNS 保护与核心 API 正常实测）'
 };
}

function resolve_cn_ipv4(host){
 let out=sh('nslookup '+sq(host)+' 223.5.5.5 2>/dev/null || nslookup '+sq(host)+' 119.29.29.29 2>/dev/null');
 let seen=false;
 for(let line in split(out,'\n')){
  let s=trim(line);
  if(index(s,'Name:')==0){seen=true;continue;}
  if(!seen)continue;
  let m=match(s,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(m&&valid_ip(m[1])&&index(m[1],'127.')!=0&&index(m[1],'198.18.')!=0)return m[1];
 }
 return null;
}

function empty_rows(list,reason,targets){
 return map(list,(t)=>{
  let tgt=targets?targets[t[0]]:null;
  return {
   id:t[0],name:t[1],url:t[2],state:'unknown',ms:null,
   group:tgt?tgt.badge:null,outbound:tgt?tgt.tag:null,
   reason:reason,history:[]
  };
 });
}
function empty_exit(kind){
 return {id:'exit-'+kind,name:kind=='direct'?'国内直连出口':'当前节点出口',state:'unknown',ip:null,ms:null,reason:'等待实时测速'};
}
function recent(r){return r.checked&&time()-r.checked<=540;}
function summary(rows,ctx,p){
 if(!ctx.ok)return ctx.reason;
 let r=filter(rows,(x)=>recent(x)),passList=filter(r,(x)=>x.state=='pass');
 if(length(r)){
  let base='海外实时真连接通过 '+length(passList)+'/'+length(r)+' 站（均按各自专用分流组经核心 Clash API 并发实测）';
  return (p&&length(p.note))?(base+' · '+p.note):base;
 }
 return (p&&length(p.note))?p.note:'点击「立即全量测速」即可并发实测国内 4 站 + 海外 6 站（按各自专用分组）+ 两路出口 IP';
}

function cn_curl_cmd(job,p){
 let id=job.id,resolveArg='';
 if(!p.direct||!p.has_cn_dns_rule){
  let rip=resolve_cn_ipv4(job.host);
  if(rip)resolveArg=' --resolve '+sq(job.host+':443:'+rip);
 }
 let proxyArg=(p.direct&&p.has_cn_dns_rule)?(' --proxy '+sq(p.direct)+' --noproxy '+sq('')):(' --proxy '+sq('')+' --noproxy '+sq('*'));
 return 'curl -q --silent --location --max-redirs 2'+proxyArg+resolveArg+' --proto '+sq('=https')+
  ' -A '+sq(UA)+' -H '+sq('Accept: text/html,application/xhtml+xml,application/json,*/*;q=0.8')+
  ' --connect-timeout 2 --max-time 5 --retry 0 --max-filesize 524288 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total}')+' '+sq(job.url)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+id+'.meta');
}

function cn_exit_cmd(p){
 let id='exit-direct',resolve1='',resolve2='';
 if(!p.direct||!p.has_cn_dns_rule){
  let ip1=resolve_cn_ipv4('r.inews.qq.com');
  if(ip1)resolve1=' --resolve '+sq('r.inews.qq.com:443:'+ip1);
  let ip2=resolve_cn_ipv4('4.ipw.cn');
  if(ip2)resolve2=' --resolve '+sq('4.ipw.cn:443:'+ip2);
 }
 let proxyArg=(p.direct&&p.has_cn_dns_rule)?(' --proxy '+sq(p.direct)+' --noproxy '+sq('')):(' --proxy '+sq('')+' --noproxy '+sq('*'));
 return 'curl -q --silent'+proxyArg+resolve1+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 2 --max-time 4 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total}')+' '+sq(CN_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; ' +
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then ' +
  'curl -q --silent'+proxyArg+resolve2+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 2 --max-time 4 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total}')+' '+sq(CN_EXIT_FALLBACK)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'printf " %s\\n" "$rc" >>'+sq(TMP+'/'+id+'.meta');
}

function proxy_exit_cmd(p){
 let id='exit-proxy';
 if(!p.proxy)return 'printf "000 0 1\\n" >'+sq(TMP+'/'+id+'.meta');
 return 'curl -q --silent --proxy '+sq(p.proxy)+' --noproxy '+sq('')+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 3 --max-time 6 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total}')+' '+sq(PROXY_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+id+'.meta');
}

function clash_delay_cmd(h,job,authConf){
 let id='fg_'+job.id;
 let apiUrl=h.base+'/proxies/'+hp_encode(job.outbound)+'/delay?url='+hp_encode(job.url)+'&timeout=5500';
 let cfgArg=authConf?(' --config '+sq(authConf)):'';
 return 'curl -q --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=http')+' --request GET'+cfgArg+
  ' --connect-timeout 2 --max-time 7 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total}')+' '+sq(apiUrl)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+id+'.meta');
}

function parse_cn_job(job){
 let m=match(trim(readfile(TMP+'/'+job.id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9]+)$/);
 unlink(TMP+'/'+job.id+'.meta');unlink(TMP+'/'+job.id+'.body');
 let code=m?int(m[1]):0,rc=m?int(m[3]):-1;
 let pass=!!m&&rc==0&&code>=200&&code<400;
 return {
  id:job.id,name:job.name,url:job.url,status:code,rc:rc,checked:time(),
  group:'国内直连',outbound:'direct-out',
  ms:m&&code>0?int(+m[2]*1000):null,
  state:pass?'pass':rc==28?'timeout':code==403||code==451?'restricted':code>0?'http':'failed',
  reason:pass?'国内直连 DNS + WAN 实测可达 (HTTP '+code+')':rc==28?'直连超时':code>0?'HTTP '+code:'直连连接失败'
 };
}

function parse_cn_exit(){
 let id='exit-direct';
 let m=match(trim(readfile(TMP+'/'+id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9]+)$/);
 let body=trim(readfile(TMP+'/'+id+'.body')||'');
 unlink(TMP+'/'+id+'.meta');unlink(TMP+'/'+id+'.body');
 let code=m?int(m[1]):0,rc=m?int(m[3]):-1,ms=m&&code>0?int(+m[2]*1000):null;
 let ip=null,colo='直连';
 let j=hp_json(body);
 if(type(j)=='object'&&valid_ip(j.ip)){
  ip=j.ip;
  let region=trim((j.province||'')+(j.isp||''));
  if(length(region))colo=region;
 }else if(valid_ip(body)){
  ip=body;
 }else{
  let im=match(body,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(im&&valid_ip(im[1]))ip=im[1];
 }
 let pass=rc==0&&code>=200&&code<400&&!!ip;
 return {
  id:id,name:'国内直连出口',url:CN_EXIT_URL,status:code,rc:rc,checked:time(),
  ip:ip,loc:ip?'CN':null,colo:ip?colo:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  reason:pass?('国内直连公网出口 ('+colo+')'):'国内出口回显超时或不可达'
 };
}

function parse_proxy_exit(){
 let id='exit-proxy';
 let m=match(trim(readfile(TMP+'/'+id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9]+)$/);
 let body=readfile(TMP+'/'+id+'.body')||'';
 unlink(TMP+'/'+id+'.meta');unlink(TMP+'/'+id+'.body');
 let code=m?int(m[1]):0,rc=m?int(m[3]):-1,ms=m&&code>0?int(+m[2]*1000):null;
 let ipm=match(body,/(^|\n)ip=([^\r\n]+)/),ip=ipm?trim(ipm[2]):null;
 let lm=match(body,/(^|\n)loc=([A-Z]{2})(\r|\n|$)/),cm=match(body,/(^|\n)colo=([A-Z]{3,4})(\r|\n|$)/);
 let okIp=valid_ip(ip)?ip:null;
 let pass=rc==0&&code==200&&!!okIp;
 return {
  id:id,name:'当前节点出口',url:PROXY_EXIT_URL,status:code,rc:rc,checked:time(),
  ip:okIp,loc:okIp&&lm?lm[2]:null,colo:okIp&&cm?cm[2]:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  reason:pass?'经主代理出站实测 Cloudflare trace 出口 IP':'代理出口回显超时或连接失败'
 };
}

function parse_fg_job(job,pxAfter){
 let id='fg_'+job.id;
 let m=match(trim(readfile(TMP+'/'+id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9]+)$/);
 let raw=readfile(TMP+'/'+id+'.body')||'';
 unlink(TMP+'/'+id+'.meta');unlink(TMP+'/'+id+'.body');
 let code=m?int(m[1]):0,rc=m?int(m[3]):-1;
 let body=hp_json(raw),delay=(type(body)=='object'&&+body.delay>0)?int(+body.delay):null;
 let errMsg=(type(body)=='object'&&type(body.message)=='string')?body.message:'';
 let pass=rc==0&&code==200&&delay!=null;
 let via=job.active||'';
 if(pxAfter&&pxAfter[job.outbound]&&type(pxAfter[job.outbound].now)=='string'&&length(pxAfter[job.outbound].now))
  via=pxAfter[job.outbound].now;
 let viaNote=(via&&via!=job.outbound)?(' → '+via):'';
 return {
  id:job.id,name:job.name,url:job.url,
  status:pass?200:code,rc:rc,checked:time(),
  ms:pass?delay:null,
  group:job.badge,
  outbound:job.outbound,
  via:via,
  state:pass?'pass':(code==504||rc==28||index(lc(errMsg),'timeout')>=0)?'timeout':'failed',
  reason:pass?('专用组 ['+job.badge+']'+viaNote+' 真连接延迟 '+delay+' ms'):('专用组 ['+job.badge+']'+viaNote+' 失败'+(length(errMsg)?'：'+errMsg:''))
 };
}

function hp_identity(ctx){return ctx.config_id+'|'+ctx.final_tag;}
function status_identity(j,ctx){return j.node&&j.node.ok&&ctx.ok&&j.node_key==hp_identity(ctx);}

function read_status(){
 let j=hp_json(readfile(RESULT)),load=hp_load_context(),p=paths(load.h),ctx=load.ctx;
 let targets=ctx.ok?ctx.targets:null;
 if(!j.schema)j={schema:1,direct:empty_rows(CN,'等待直连实测',null),proxy:empty_rows(FG,'等待专用组真连接实测',targets),exits:[empty_exit('direct'),empty_exit('proxy')]};
 if(!status_identity(j,ctx)&&ctx.ok){
  j.proxy=empty_rows(FG,'配置或主出站已更新，点击立即全量测速',targets);
  if(j.exits)j.exits=map(j.exits,(r)=>r.id=='exit-proxy'?empty_exit('proxy'):r);
 }else if(ctx.ok&&j.proxy){
  for(let r in j.proxy){
   let t=targets[r.id];
   if(t){r.group=t.badge;r.outbound=t.tag;}
  }
 }
 j.node=hp_public(ctx);
 delete j.node_key;
 j.now=time();
 j.ready=p.ok&&ctx.ok;
 j.reason=!p.ok?p.reason:!ctx.ok?ctx.reason:'';
 let pid=trim(readfile(TMP+'/lock/pid')||''),lock=stat(TMP+'/lock');
 j.running=!!(match(pid,/^[0-9]+$/)&&stat('/proc/'+pid)&&lock&&time()-lock.mtime<35);
 j.summary=summary(j.proxy||[],ctx,p);
 j.interval=30;
 j.stale_after=540;
 return j;
}

function with_history(r,oldList){
 let old=null;
 for(let x in oldList||[])if(x.id==r.id)old=x;
 r.history=slice(old?old.history||[]:[],0);
 push(r.history,{state:r.state,ms:r.ms,checked:r.checked});
 r.history=slice(r.history,-8);
 return r;
}

function run_batch(){
 mkdir(TMP,0700);
 let before=hp_load_context(),h=before.h,ctx=before.ctx,p=paths(h),prev=hp_json(readfile(RESULT));
 if(!p.ok){print(p.reason+'\n');return;}
 let reuse=status_identity(prev,ctx);
 let authConf=null;
 if(ctx.ok&&length(h.secret)){
  authConf=TMP+'/clash_auth.'+(readlink('/proc/self')||'p')+'.conf';
  let fp=open(authConf,'w',0600);
  if(fp){fp.write('header = '+sprintf('%J','Authorization: Bearer '+h.secret)+'\n');fp.close();}
 }
 let script=[
  '#!/bin/sh','umask 077','PIDS=""',
  'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; }',
  'trap cleanup EXIT',"trap 'exit 130' INT","trap 'exit 143' TERM"
 ];
 let cnJobs=[];
 for(let t in CN){
  let j={id:t[0],name:t[1],url:t[2],expected:t[3],host:t[4]};
  push(cnJobs,j);
  unlink(TMP+'/'+j.id+'.body');unlink(TMP+'/'+j.id+'.meta');
  push(script,'( '+cn_curl_cmd(j,p)+' ) & PIDS="$PIDS $!"');
 }
 unlink(TMP+'/exit-direct.body');unlink(TMP+'/exit-direct.meta');
 push(script,'( '+cn_exit_cmd(p)+' ) & PIDS="$PIDS $!"');

 let fgJobs=[];
 if(ctx.ok){
  for(let t in FG){
   let tgt=ctx.targets[t[0]]||{tag:ctx.final_tag,badge:'主节点',active:ctx.active_tag};
   let j={id:t[0],name:t[1],url:t[2],outbound:tgt.tag,badge:tgt.badge,active:tgt.active};
   push(fgJobs,j);
   unlink(TMP+'/fg_'+j.id+'.body');unlink(TMP+'/fg_'+j.id+'.meta');
   push(script,'( '+clash_delay_cmd(h,j,authConf)+' ) & PIDS="$PIDS $!"');
  }
  unlink(TMP+'/exit-proxy.body');unlink(TMP+'/exit-proxy.meta');
  push(script,'( '+proxy_exit_cmd(p)+' ) & PIDS="$PIDS $!"');
 }
 push(script,'wait; PIDS=""');
 writefile(TMP+'/batch.sh',join('\n',script)+'\n');
 system('sh '+sq(TMP+'/batch.sh'),12000);
 unlink(TMP+'/batch.sh');
 if(authConf)unlink(authConf);

 let pxAfter=null;
 if(ctx.ok){
  let ansAfter=hp_api(h,'/proxies',2);
  if(ansAfter.rc==0&&ansAfter.status==200&&type(ansAfter.body.proxies)=='object')
   pxAfter=ansAfter.body.proxies;
 }

 let directRows=map(cnJobs,(j)=>with_history(parse_cn_job(j),prev.direct));
 let exDirect=with_history(parse_cn_exit(),prev.exits);
 let fgRows=ctx.ok
  ? map(fgJobs,(j)=>with_history(parse_fg_job(j,pxAfter),reuse?prev.proxy:[]))
  : empty_rows(FG,ctx.reason,null);
 let exProxy=ctx.ok
  ? with_history(parse_proxy_exit(),reuse?prev.exits:[])
  : empty_exit('proxy');

 let out={
  schema:1,ts:time(),now:time(),
  node:hp_public(ctx),
  node_key:ctx.ok?hp_identity(ctx):null,
  direct:directRows,
  proxy:fgRows,
  exits:[exDirect,exProxy]
 };
 writefile(RESULT+'.tmp',sprintf('%J',out));
 rename(RESULT+'.tmp',RESULT);
}

let cmd=ARGV[0];
if(cmd=='run')run_batch();
else if(cmd=='status')print(sprintf('%J',read_status())+'\n');
else exit(2);
