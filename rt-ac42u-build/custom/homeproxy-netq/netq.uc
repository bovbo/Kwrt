#!/usr/bin/ucode
/* HomeProxy-only HTTPS measurements. Never called from CF IP selection. */
import {readfile,writefile,rename,unlink,stat,open,readlink,mkdir,popen} from 'fs';
const TMP='/tmp/homeproxy-netq',RESULT=TMP+'/result.json';
const CN=[['baidu','百度','https://www.baidu.com/',200],['qq','腾讯 QQ','https://www.qq.com/',200]];
const FG=[['youtube','YouTube','https://www.youtube.com/generate_204',204],['github','GitHub','https://github.com/',200],['google','Google','https://www.gstatic.com/generate_204',204],['claude','Claude','https://claude.ai/',200],['cloudflare','Cloudflare','https://cp.cloudflare.com/generate_204',204]];
const EXIT_URL='https://www.cloudflare.com/cdn-cgi/trace';
function sq(s){return "'"+replace(''+s,"'","'\\''")+"'";}
function sh(s){let p=popen(s);if(!p)return '';let v=p.read('all');p.close();return v;}
function hp_json(s){try{let j=json(s||'{}');return type(j)=='object'?j:{};}catch(e){return {};}}
function hp_encode(s){let out='';for(let i=0;i<length(s);i++){let c=substr(s,i,1);out+=match(c,/^[A-Za-z0-9_.~-]$/)?c:sprintf('%%%02X',ord(c));}return out;}
function hp_config(){
 for(let path in ['/var/run/homeproxy/hiddify-core-c.json','/var/run/homeproxy/hiddify-c.json','/var/run/homeproxy/sing-box-c.json']){
  let text=readfile(path);if(!text)continue;let cfg=hp_json(text),a=(cfg.experimental||{}).clash_api||{},m=match(a.external_controller||'',/^(127\.0\.0\.1|0\.0\.0\.0|\[::1\]|\[::\]):([0-9]{1,5})$/);
  if(!m||int(m[2])<1||int(m[2])>65535)return {error:'运行配置的 Clash API 地址不是受支持的本机监听地址'};
  let secret=''+(a.secret||'');if(length(secret)>512||match(secret,/[[:cntrl:]]/))return {error:'Clash API 认证配置格式不受支持'};
  let signature=match(trim(sh('sha256sum '+sq(path)+' 2>/dev/null')),/^[0-9a-f]{64}/);if(!signature)return {error:'无法验证运行配置签名，未发起代理检测'};
  return {signature:signature[0],cfg:cfg,base:'http://'+(index(m[1],':')>=0?'[::1]':'127.0.0.1')+':'+int(m[2]),secret:secret};
 }
 return {error:'未找到 HomeProxy 客户端运行配置；不猜测端口、不退回普通出口'};
}
let HP_API_SEQ=0;
function hp_api(h,path,timeout){
 /* Keep the secret out of argv, logs and result JSON. File mode is atomic. */
 let suffix=readlink('/proc/self')+'.'+(++HP_API_SEQ),cf=TMP+'/api.'+suffix+'.conf',out=TMP+'/api.'+suffix+'.json',meta=TMP+'/api.'+suffix+'.meta',fp=open(cf,'w',0600);
 if(!fp)return {error:'无法创建本地 API 认证文件'};
 fp.write('header = '+sprintf('%J','Authorization: Bearer '+h.secret)+'\n');fp.close();
 unlink(out);unlink(meta);let of=open(out,'w',0600);if(!of){unlink(cf);return {error:'无法创建本地 API 结果文件'};}of.close();
 let rc=system('curl -q --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=http')+' --request GET --connect-timeout 1 --max-time '+timeout+
  ' --max-filesize 2097152 --config '+sq(cf)+' --output '+sq(out)+' --write-out '+sq('%{http_code}')+' '+sq(h.base+path)+' >'+sq(meta)+' 2>/dev/null',int((timeout+1)*1000));
 let code=int(trim(readfile(meta)||'0')),body=hp_json(readfile(out));unlink(cf);unlink(out);unlink(meta);
 return {rc:rc,status:code,body:body};
}
function hp_context(h,answer){
 if(h.error)return {ok:false,reason:h.error};
 if(answer.rc!=0||answer.status!=200||type(answer.body.proxies)!='object')return {ok:false,reason:answer.status==401||answer.status==403?'本机 Clash API 认证失败':'本机 Clash API 不可用/格式异常'};
 let cfg=h.cfg,px=answer.body.proxies,tag=(cfg.route||{}).final,chain=[],seen={},ob=null;
 if(type(tag)!='string'||!length(tag))return {ok:false,reason:'运行配置没有明确的主出站；不猜测节点'};
 for(let depth=0;depth<16;depth++){
  if(seen[tag])return {ok:false,reason:'当前节点选择链循环'};seen[tag]=true;push(chain,tag);
  let p=px[tag];if(type(p)!='object')return {ok:false,reason:'主出站不在核心 API 中；无法确认当前节点'};
  let ty=lc(''+(p.type||''));
  if(index(['selector','urltest','url-test','fallback','loadbalance','load-balance'],ty)>=0){
   if(ty=='loadbalance'||ty=='load-balance')return {ok:false,reason:'负载均衡没有唯一当前节点，拒绝冒充固定节点'};
   if(type(p.now)!='string'||!length(p.now))return {ok:false,reason:'自动/选择组尚无当前节点'};tag=p.now;continue;
  }
  for(let o in cfg.outbounds||[])if(o.tag==tag)ob=o;
  if(!ob||index(['direct','block','dns','selector','urltest','fallback','loadbalance'],lc(ob.type||''))>=0||type(ob.server)!='string'||!length(ob.server))return {ok:false,reason:'当前出站不是可确认的代理节点（或为直连）'};
  /* A node with an opaque detour cannot be represented as one simple path. */
  if(ob.detour){let det=null;for(let o in cfg.outbounds||[])if(o.tag==ob.detour)det=o;if(!det||det.type!='direct')return {ok:false,reason:'节点存在额外代理/隧道 detour，暂不冒充单节点路径'};}
  let tls=ob.tls||{},hist=p.history||[],last=length(hist)?hist[length(hist)-1]:null;
  let ctx={ok:true,tag:tag,chain:chain,server:ob.server,port:ob.server_port,sni:tls.server_name||ob.server,
   protocol:ob.type,config_id:h.signature,history_delay:last&&+last.delay>0?+last.delay:null,history_time:last?last.time:null};
  /* Fingerprint credentials internally as well, but never persist or return them. */
  ctx.key=sprintf('%J',{node:ob,chain:chain,signature:h.signature});return ctx;
 }
 return {ok:false,reason:'当前节点选择链过深'};
}
function hp_load_context(){let h=hp_config();return {h:h,ctx:h.error?{ok:false,reason:h.error}:hp_context(h,hp_api(h,'/proxies',2))};}
function hp_public(c){return c.ok?{ok:true,tag:c.tag,chain:c.chain,server:c.server,port:c.port,sni:c.sni,protocol:c.protocol,config_id:c.config_id,history_delay:c.history_delay,history_time:c.history_time}: {ok:false,reason:c.reason};}
/* Only accept our first-priority unconditional rules from the generated config.
 * Neither a guessed proxy port nor the ordinary mixed-in is a safe substitute. */
function paths(h){
 if(h.error)return {ok:false,reason:h.error};
 let cfg=h.cfg,rules=(cfg.route||{}).rules||[],result={ok:true},first=rules[0],second=rules[1];
 if(!first||!second||first.inbound!='hp-netq-direct'||first.outbound!='direct-out'||first.action!='route'||second.inbound!='hp-netq-proxy'||second.outbound!=cfg.route.final||second.action!='route')return {ok:false,reason:'检测专用入口尚未载入；安装后请重启一次 HomeProxy（不会自动重启）'};
 /* Do not accept additional predicates which could allow a request to fall through. */
 if(length(keys(first))!=3||length(keys(second))!=3)return {ok:false,reason:'检测入口规则不再是无条件强制路由'};
 let direct=null;
 for(let ob in cfg.outbounds||[])if(ob.tag=='direct-out')direct=ob;
 if(!direct||direct.type!='direct'||direct.detour||!direct.routing_mark)return {ok:false,reason:'核心直连出站缺少安全路由标记；不回退普通出口'};
 for(let kind in ['direct','proxy']){
  let list=filter(cfg.inbounds||[],(i)=>i.tag=='hp-netq-'+kind);
  if(length(list)!=1)return {ok:false,reason:'检测入口不存在或重复'};
  let i=list[0];if(i.type!='mixed'||i.listen!='127.0.0.1'||!i.listen_port||length(i.users||[]))return {ok:false,reason:'检测入口不是受支持的本机入口'};
  result[kind]='http://127.0.0.1:'+int(i.listen_port);
 }
 return result;
}
function same(a,b){return a.ok&&b.ok&&a.key==b.key;}
function empty_rows(list,reason){return map(list,(t)=>({id:t[0],name:t[1],url:t[2],expected:t[3],state:'unknown',ms:null,reason:reason,history:[]}));}
function empty_exit(kind){return {id:'exit-'+kind,name:kind=='direct'?'国内直连出口':'当前节点出口',state:'unknown',ip:null,ms:null,reason:'尚未实测'};}
function recent(r){return r.checked&&time()-r.checked<=540;}
function summary(rows,ctx){
 if(!ctx.ok)return ctx.reason;
 let r=filter(rows,(x)=>recent(x)),p=filter(r,(x)=>x.state=='pass'),restricted=filter(r,(x)=>x.state=='restricted'||x.state=='http');
 if(length(p))return '当前节点近期通过 '+length(p)+'/'+length(r)+' 站；单站失败不判节点失效';
 if(length(restricted))return '网站返回 HTTP 异常/限制；不能据此判整个节点失效';
 if(length(r)>=3)return '至少 3 个近期站点连接均失败：疑似链路异常，非确认失效';
 return '当前节点新鲜样本不足，尚不能判断是否失效';
}
function curl_command(job,proxy){
 /* URLs are fixed constants; no user-supplied host, shell or proxy settings. */
 return 'curl -q --silent --proxy '+sq(proxy)+' --noproxy '+sq('')+' --proto '+sq('=https')+
  ' --request GET --connect-timeout 2 --max-time 5 --retry 0 --max-filesize 1048576 --output '+sq(TMP+'/'+job.id+'.body')+
  ' --write-out '+sq('%{http_code} %{time_total} %{size_download}')+' '+sq(job.url)+' >'+sq(TMP+'/'+job.id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+job.id+'.meta');
}
function valid_ip(ip){
 /* Trace supplies a literal IP; never expose unbounded response text as an IP. */
 if(type(ip)!='string'||length(ip)>45)return false;
 if(index(ip,':')>=0){
  if(!match(ip,/^[0-9a-fA-F:]+$/)||index(ip,':::')>=0)return false;
  let halves=split(ip,'::'),parts=filter(split(ip,':'),(p)=>length(p)>0);
  if(length(halves)>2||length(halves)==1&&length(parts)!=8||length(halves)==2&&length(parts)>=8)return false;
  if(length(halves)==1&&(substr(ip,0,1)==':'||substr(ip,-1)==':'))return false;
  for(let p in parts)if(length(p)>4)return false;
  return true;
 }
 let parts=split(ip,'.');if(length(parts)!=4)return false;
 for(let n in parts)if(!match(n,/^[0-9]{1,3}$/)||int(n)>255)return false;
 return true;
}
function parse_job(job){
 let m=match(trim(readfile(TMP+'/'+job.id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9.]+) ([0-9]+)$/),body=job.exit?(readfile(TMP+'/'+job.id+'.body')||''):'';
 unlink(TMP+'/'+job.id+'.meta');unlink(TMP+'/'+job.id+'.body');
 let code=m?int(m[1]):0,rc=m?int(m[4]):-1,pass=!!m&&rc==0&&code==job.expected&&(job.expected!=204||+m[3]==0);
 let r={id:job.id,name:job.name,url:job.url,expected:job.expected,status:code,rc:rc,checked:time(),ms:m&&code>0?int(+m[2]*1000):null,
  state:pass?'pass':rc==28?'timeout':code==403||code==451?'restricted':code>0?'http':'failed',reason:pass?'HTTPS GET 与预期 HTTP 相符':rc==28?'请求超时':code>0?'实际 HTTP '+code+'，不代表节点失效':'连接/TLS/入口失败；未回退直连'};
 if(job.exit){let ipm=match(body,/(^|\n)ip=([^\r\n]+)/),ip=ipm?ipm[2]:null;r.ip=pass&&valid_ip(ip)?ip:null;if(!r.ip){r.state=pass?'invalid':r.state;r.reason=pass?'出口回显没有返回有效 IP':r.reason;}}
 return r;
}
/* Identity is a hash of the complete runtime config plus selected chain. */
function hp_identity(ctx){return ctx.config_id+'|'+sprintf('%J',ctx.chain);}
function status_identity(j,ctx){return j.node&&j.node.ok&&ctx.ok&&j.node_key==hp_identity(ctx);}
function read_status(){
 let j=hp_json(readfile(RESULT)),load=hp_load_context(),p=paths(load.h),ctx=load.ctx;
 if(!j.schema)j={schema:1,direct:empty_rows(CN,'等待直连检测'),proxy:empty_rows(FG,'等待当前节点检测'),exits:[empty_exit('direct'),empty_exit('proxy')]};
 let unchanged=status_identity(j,ctx);
 if(!unchanged){j.proxy=empty_rows(FG,'节点或配置变化，旧样本作废');if(j.exits)j.exits=map(j.exits,(r)=>r.id=='exit-proxy'?empty_exit('proxy'):r);}
 /* No /delay calls or external requests on a passive status poll. */
 j.node=hp_public(ctx);delete j.node_key;j.now=time();j.ready=p.ok&&ctx.ok;j.reason=!p.ok?p.reason:!ctx.ok?ctx.reason:'';
 if(!p.ok){j.direct=empty_rows(CN,p.reason);j.proxy=empty_rows(FG,p.reason);j.exits=[empty_exit('direct'),empty_exit('proxy')];}
 let pid=trim(readfile(TMP+'/lock/pid')||''),lock=stat(TMP+'/lock');j.running=!!(match(pid,/^[0-9]+$/)&&stat('/proc/'+pid)&&lock&&time()-lock.mtime<40);
 j.summary=summary(j.proxy||[],ctx);j.interval=180;j.stale_after=540;
 return j;
}
function run_batch(){
 let st=stat(RESULT);if(st&&time()-st.mtime<180)return;
 let before=hp_load_context(),ctx=before.ctx,p=paths(before.h),prev=hp_json(readfile(RESULT));
 if(!p.ok){print(p.reason+'\n');return;}
 let reuse=status_identity(prev,ctx),cursor=reuse?int(prev.cursor||0)%5:0;
 let jobs=[];
 for(let t in CN)push(jobs,{id:t[0],name:t[1],url:t[2],expected:t[3],kind:'direct'});
 if(ctx.ok)for(let i=0;i<2;i++){let t=FG[(cursor+i)%5];push(jobs,{id:t[0],name:t[1],url:t[2],expected:t[3],kind:'proxy'});}
 for(let kind in ['direct','proxy'])if(kind=='direct'||ctx.ok)push(jobs,{id:'exit-'+kind,name:kind=='direct'?'国内直连出口':'当前节点出口',url:EXIT_URL,expected:200,kind:kind,exit:true});
 let script=['#!/bin/sh','umask 077','PIDS=""', 'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; }', 'trap cleanup EXIT', "trap 'exit 130' INT", "trap 'exit 143' TERM"];
 for(let job in jobs){unlink(TMP+'/'+job.id+'.body');unlink(TMP+'/'+job.id+'.meta');push(script,'( '+curl_command(job,p[job.kind])+' ) & PIDS="$PIDS $!"');}push(script,'wait; PIDS=""');
 writefile(TMP+'/batch.sh',join('\n',script)+'\n');system('sh '+sq(TMP+'/batch.sh'),8000);unlink(TMP+'/batch.sh');
 let rows={};for(let job in jobs){let r=parse_job(job),old=null;
  let oldrows=job.kind=='proxy'&&!reuse?[]:job.exit?prev.exits||[]:job.kind=='direct'?prev.direct||[]:prev.proxy||[];
  for(let x in oldrows)if(x.id==job.id)old=x;
  r.history=slice(old?old.history||[]:[],0);push(r.history,{state:r.state,ms:r.ms,checked:r.checked});r.history=slice(r.history,-8);rows[job.id]=r;
 }
 let fg=map(FG,(t)=>{if(rows[t[0]])return rows[t[0]];if(reuse)for(let x in prev.proxy||[])if(x.id==t[0])return x;return empty_rows([t],'等待当前节点轮询')[0];});
 let after=hp_load_context(),changed=ctx.ok&&!same(ctx,after.ctx);
 if(changed){fg=empty_rows(FG,'检测期间节点/配置变化，本批海外样本作废');rows['exit-proxy']=empty_exit('proxy');ctx={ok:false,reason:'检测期间节点或配置变化；本批海外结果作废'};}
 /* Store only a config hash + public identity, never the internal key (credentials). */
 let j={schema:1,ts:time(),now:time(),node:hp_public(ctx),node_key:ctx.ok?hp_identity(ctx):null,cursor:(cursor+2)%5,
  direct:map(CN,(t)=>rows[t[0]]),proxy:fg,exits:[rows['exit-direct']||empty_exit('direct'),rows['exit-proxy']||empty_exit('proxy')]};
 writefile(RESULT+'.tmp',sprintf('%J',j));rename(RESULT+'.tmp',RESULT);
}
let cmd=ARGV[0];
if(cmd=='run')run_batch();
else if(cmd=='status')print(sprintf('%J',read_status())+'\n');
else exit(2);
