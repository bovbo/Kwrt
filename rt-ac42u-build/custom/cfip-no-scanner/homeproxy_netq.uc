/* Real current-node latency checks via the local Clash delay API.
 * Only GETs; never select nodes, alter rules, start a core or export secrets. */
const NETQ = TMP + '/netq-homeproxy-v1.json';
const NETQ_PID = TMP + '/netq.pid';
const NETQ_CN = [['baidu','百度','https://www.baidu.com/',200],['tencent','腾讯 QQ','https://www.qq.com/',200],
 ['taobao','淘宝','https://www.taobao.com/',200],['jd','京东','https://www.jd.com/',200]];
const NETQ_FG = [['youtube','YouTube','https://www.youtube.com/generate_204',204],
 ['github','GitHub','https://github.com/',0],['google','Google','https://www.gstatic.com/generate_204',204],
 ['claude','Claude','https://claude.ai/',0],['cloudflare','Cloudflare','https://cp.cloudflare.com/generate_204',204]];
function netq_median(a){if(!length(a))return null;let s=sort(a,(x,y)=>x-y),n=length(s);return n%2?s[(n-1)/2]:int((s[n/2-1]+s[n/2])/2);}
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
 let suffix=readlink('/proc/self')+'.'+(++HP_API_SEQ),cf=TMP+'/netq-api.'+suffix+'.conf',out=TMP+'/netq-api.'+suffix+'.json',meta=TMP+'/netq-api.'+suffix+'.meta',fp=open(cf,'w',0600);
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
function hp_site_delay(h,ctx,t){
 let a=hp_api(h,'/proxies/'+hp_encode(ctx.tag)+'/delay?timeout=2500&url='+hp_encode(t[2]),3),d=a.body.delay;
 let pass=a.rc==0&&a.status==200&&(type(d)=='int'||type(d)=='double')&&d>0&&d<60000;
 let state=pass?'pass':a.status==504?'timeout':a.rc!=0||index([200,503],a.status)<0?'proxy':'failed';
 return {id:t[0],name:t[1],url:t[2],expected:t[3],via:'homeproxy-current',state:state,
  ms:pass?d:null,n:state=='proxy'?0:1,ok:pass?1:0,loss:state=='proxy'?null:pass?0:100,checked:state=='proxy'?null:time(),api_status:a.status,rc:a.rc,node:ctx.tag,
  reason:pass?'核心 URLTest 返回延迟：证明链路收到响应；目标 HTTP 状态/204 正文未由此 API 提供，不等于业务可用':
   a.status==503?'该节点访问本站失败；单站失败不代表整个节点失效':a.status==401||a.status==403?'Clash API 认证失败，不代表节点失效':'检测失败/超时；不自动退回直连'};
}
function hp_connection_summary(rows,ctx){
 if(!ctx.ok)return {state:'unavailable',text:ctx.reason};
 let recent=filter(rows,(r)=>r.checked&&time()-r.checked<=540&&r.node==ctx.tag&&r.state!='unknown'&&r.state!='proxy'),passed=filter(recent,(r)=>r.state=='pass');
 if(length(passed))return {state:'responding',text:'当前节点有站点响应 '+length(passed)+'/'+length(recent)+'；其它站点失败不能据此判节点失效'};
 if(length(recent)>=3)return {state:'suspect',text:'至少 3 个近期站点均失败：疑似链路异常，非确认节点失效'};
 return {state:'unknown',text:'当前节点样本不足/过期，尚不能判断是否失效'};
}
function cmd_netqrun(){
 mkdirs();if(pidalive(readpid())){print('优选运行中，网络质量检测暂停\n');return 0;}
 let last=stat(NETQ);if(last&&time()-last.mtime<180){print('180 秒内不重复主动检测\n');return 0;}
 let C=loadcfg(),load=sysload(200);if(mem_tight(load,min2(85,bnum(C.load_limit,50,99,93)))||load.cpu>90)return 0;
 writefile(NETQ_PID,readlink('/proc/self'));
 let previous=hp_json(readfile(NETQ));if(previous.schema!=4)previous={};
 let before=hp_load_context(),ctx=before.ctx,cn=[],fg=[];
 /* Two requests per cycle on each side; foreign five sites complete in 3 cycles. */
 let cc=int(previous.cn_cursor||0)%length(NETQ_CN),fc=int(previous.fg_cursor||0)%length(NETQ_FG),dir=TMP+'/netq-hp.d';
 let script=['D='+sq(dir),'mkdir -p "$D"','PIDS=""','T=cfip_netq_$$',
  'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; nft delete table inet "$T" >/dev/null 2>&1 || :; }',
  'trap cleanup EXIT',"trap 'exit 130' INT","trap 'exit 143' TERM",'command -v nft >/dev/null 2>&1 || exit 21',
  '/usr/bin/cfip-bypass '+sq(C.mark||'')+' >/dev/null 2>&1 || exit 22',
  'base=$((40000 + ($$ % 200) * 32)); last=$((base+31))','nft -f - <<EOF || exit 23',
  'add table inet $T','add chain inet $T output { type route hook output priority -301; policy accept; }',
  'add rule inet $T output tcp dport 443 tcp sport $base-$last meta mark set '+(match(C.mark||'',/^(0x[0-9a-fA-F]+|[0-9]+)$/)?C.mark:'0'),'EOF',
  'probe() { id=$1; url=$2; r=$(curl -q --silent --proxy "" --noproxy "*" --proto "=https" --request GET --output /dev/null --max-filesize 1048576 --connect-timeout 1 --max-time 2 --retry 0 --local-port "$base-$last" --write-out \'%{http_code} %{time_total} %{size_download}\' "$url" 2>/dev/null); rc=$?; printf "%s %s\\n" "$rc" "$r" > "$D/$id"; }'];
 for(let i=0;i<2;i++){let t=NETQ_CN[(cc+i)%length(NETQ_CN)];unlink(dir+'/'+t[0]);push(script,'probe '+sq(t[0])+' '+sq(t[2])+' & PIDS="$PIDS $!"');}push(script,'wait; PIDS=""');
 let sf=TMP+'/netq-hp.sh';writefile(sf,join('\n',script)+'\n');
 let markok=match(C.mark||'',/^(0x[0-9a-fA-F]+|[0-9]+)$/)&&!match(C.mark,/^(0x0+|0+)$/);
 let rc=markok?system('exec sh '+sq(sf)+' >/dev/null 2>&1',4000):24;
 for(let i=0;i<length(NETQ_CN);i++){
  let t=NETQ_CN[i],active=i==cc||i==(cc+1)%length(NETQ_CN),old=null;for(let r in previous.direct||[])if(r.id==t[0])old=r;
  let r=old||{id:t[0],name:t[1],url:t[2],state:'unknown',ms:null,n:0,ok:0};
  if(active){let m=match(trim(readfile(dir+'/'+t[0])||''),/^([0-9]+) ([0-9]{3}) ([0-9.]+) ([0-9.]+)$/),pass=m&&int(m[1])==0&&int(m[2])==200&&fnum(m[3],-1)>=0;
   r={id:t[0],name:t[1],url:t[2],via:'marked-direct',expected:200,state:pass?'pass':!m?'unknown':int(m[1])==28?'timeout':int(m[1])==0?'http':'failed',ms:pass?int(fnum(m[3],0)*1000):null,n:m?1:0,ok:pass?1:0,loss:pass?0:100,checked:m?time():null,status:m?int(m[2]):null,reason:!m?'直连安全放行失败/没有完整样本':'国内直连 GET；实际 HTTP '+m[2]};}
  r.history=slice(old?old.history||[]:[],0);if(active&&r.n)push(r.history,{state:r.state,ms:r.ms,checked:r.checked});r.history=slice(r.history,-8);push(cn,r);unlink(dir+'/'+t[0]);
 }
 let same=ctx.ok&&previous.node&&previous.node.ok&&previous.node.tag==ctx.tag&&previous.node.server==ctx.server&&previous.node.sni==ctx.sni&&previous.node.config_id==ctx.config_id;
 for(let i=0;i<length(NETQ_FG);i++){
  let t=NETQ_FG[i],active=i==fc||i==(fc+1)%length(NETQ_FG),old=null;
  if(same)for(let r in previous.proxy||[])if(r.id==t[0])old=r;
  let r=old||{id:t[0],name:t[1],url:t[2],state:'unknown',ms:null,n:0,ok:0,reason:'当前节点下等待轮询'};
  if(active&&ctx.ok)r=hp_site_delay(before.h,ctx,t);
  if(!ctx.ok)r={id:t[0],name:t[1],url:t[2],state:'proxy',ms:null,n:0,ok:0,reason:ctx.reason};
  r.history=slice(old?old.history||[]:[],0);if(active&&r.n)push(r.history,{state:r.state,ms:r.ms,checked:r.checked});r.history=slice(r.history,-8);push(fg,r);
 }
 let after=hp_load_context(),changed=ctx.ok&&(!after.ctx.ok||after.ctx.key!=ctx.key);
 if(changed){for(let r in fg){r.state='unknown';r.ms=null;r.checked=null;r.n=0;r.ok=0;r.history=[];r.reason='检测期间当前节点/配置变化，本批海外结果作废';}ctx={ok:false,reason:'当前节点发生变化，请等下一批检测'};}
 let result={schema:4,ts:time(),now:time(),ver:VERSION,node:hp_public(ctx),direct:cn,proxy:fg,cn_cursor:(cc+2)%4,fg_cursor:(fc+2)%5,
  summary:hp_connection_summary(fg,ctx),interval:180,stale_after:540,via_proxy:true,rc:rc,notice:'海外通过当前实际节点调用核心 URLTest；耗时不是 ICMP ping。主动检测可能新增 Worker 连接/请求，不承诺零额度。'};
 writefile(NETQ+'.tmp',sprintf('%J',result));rename(NETQ+'.tmp',NETQ);unlink(sf);unlink(NETQ_PID);system('rmdir '+sq(dir)+' 2>/dev/null');
 print('本批检测结束；不切节点、不改 HomeProxy 配置\n');return 0;
}
function cmd_netqbg(){mkdirs();let last=stat(NETQ);if(last&&time()-last.mtime<180){print('180 秒内不重复主动检测；保留已有样本\n');return 0;}if(pidalive(readpid())){print('优选运行中，稍后再检测\n');return 0;}system(sq(SELF)+' netqrun >/dev/null 2>&1 &');print('已请求当前节点网络质量检测（180 秒限频，可能产生代理业务请求）\n');return 0;}
function hp_empty_sites(list,state,reason){return map(list,(t)=>({id:t[0],name:t[1],url:t[2],state:state,ms:null,n:0,ok:0,reason:reason,history:[]}));}
function cmd_netq(){
 let j=hp_json(readfile(NETQ));if(j.schema!=4)j={direct:hp_empty_sites(NETQ_CN,'unknown','等待直连检测'),proxy:hp_empty_sites(NETQ_FG,'unknown','等待当前节点检测')};
 /* Reading selection/history is local only; never call /delay from a poll. */
 let current=hp_load_context().ctx;
 if(j.node&&(!current.ok||!j.node.ok||current.tag!=j.node.tag||current.server!=j.node.server||current.sni!=j.node.sni||current.config_id!=j.node.config_id)){
  j.proxy=hp_empty_sites(NETQ_FG,'unknown','当前节点变化/不可确认，旧结果作废');j.summary={state:'unknown',text:'当前节点与上批不同/不可确认；旧海外结果不再展示'};
 }
 j.current_node=hp_public(current);let p=trim(readfile(NETQ_PID)||''),st=stat(NETQ_PID);j.running=!!(p&&pidalive(p)&&st&&time()-st.mtime<40);j.now=time();j.stale_after=540;j.interval=180;
 if(j.node&&current.ok&&j.node.tag==current.tag)j.summary=hp_connection_summary(j.proxy||[],current);
 print(sprintf('%J',j)+'\n');return 0;
}
