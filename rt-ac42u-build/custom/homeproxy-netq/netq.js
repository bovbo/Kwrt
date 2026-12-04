'use strict';
'require baseclass';
'require fs';
'require poll';

/* Client page only. No global theme mutation, no form recreation, no external
 * request from the browser. The router owns both measurement paths. */
const SCRIPT='/etc/homeproxy/scripts/hp-netq.sh';
const SITES=[['baidu','百度'],['qq','腾讯 QQ'],['youtube','YouTube'],['github','GitHub'],['google','Google'],['claude','Claude'],['cloudflare','Cloudflare']];
function el(tag,cls,text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!=null)n.textContent=text;return n;}
const CSS=`
.hp-netq{margin:14px 0 20px;padding:16px;min-width:0;border:1px solid #88bde5;border-radius:22px;background:linear-gradient(145deg,#ffffffb8,#d8ebfc86);box-shadow:inset 0 1px 1px #fff,0 5px 0 #739fbb22,0 8px 18px #275e8420;color:#203951}
.hp-netq *{box-sizing:border-box}.hp-netq-head{display:flex;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:12px}.hp-netq-head h3{font-size:15px;margin:0 auto 0 0;color:#166aab}.hp-netq button,.hp-netq-path{font:inherit;border:1px solid #409cdd;border-radius:999px;padding:7px 16px;background:linear-gradient(#f8fcff,#d5eafa);color:#176ca9;box-shadow:inset 0 1px 1px #fff,0 3px 5px #22639429}.hp-netq button{cursor:pointer}.hp-netq button:focus-visible{outline:2px solid #ed9a2b;outline-offset:3px}.hp-netq-head label{font-size:12px;display:flex;gap:5px;align-items:center}
.hp-netq-path{display:block;font-size:12px;margin:10px 0;overflow-wrap:anywhere;line-height:1.7}.hp-netq-group{font-size:12px;color:#337cad;font-weight:600;margin:14px 4px 8px}.hp-netq-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:10px}.hp-netq .hp-netq-card{display:flex;min-width:0;min-height:70px;align-items:center;justify-content:space-between;gap:8px;border-radius:999px;padding:12px 20px;text-align:left;border:1px solid #81b4df;background:linear-gradient(145deg,#f9fcff,#cfe4f6);box-shadow:inset 0 1px 2px #fff,0 4px 0 #789fbb35,0 7px 12px #285b8020;color:inherit}.hp-netq .hp-netq-card.selected{border-color:#009d98;background:linear-gradient(140deg,#e8fff9,#9edfd4);box-shadow:inset 0 1px 2px #fff,0 4px 0 #008c7650,0 8px 14px #00847730}.hp-netq-card>span{min-width:0}.hp-netq-card strong{overflow-wrap:anywhere;font-size:13px}.hp-netq-card small{display:block;font-size:10px;color:#627b8b;margin-top:5px}.hp-netq-card b{font-size:19px;white-space:nowrap}.hp-netq-card i{font-style:normal;font-size:11px;margin-left:3px}.hp-netq-card .good{color:#009e7c}.hp-netq-card .warn{color:#c58117}.hp-netq-card .bad{color:#df4767}.hp-netq-card .muted{color:#71869a;font-size:12px}.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}.hp-netq-exits .hp-netq-card{flex-wrap:wrap}.hp-netq-ip{font-size:14px;font-weight:700;overflow-wrap:anywhere;flex:1 0 100%;font-family:monospace;color:#2571a6}.hp-netq-feedback,.hp-netq-summary{font-size:12px;line-height:1.7;margin:10px 4px;overflow-wrap:anywhere}.hp-netq details{margin-top:15px;border-top:1px solid #7aa6bd55;padding-top:10px;font-size:12px;line-height:1.8}.hp-netq summary{cursor:pointer;color:#237fb1}.hp-netq-detail{margin-top:8px;white-space:pre-wrap;overflow-wrap:anywhere;font-family:inherit}.hp-netq .hp-netq-note{color:#5b7689}.hp-netq button:disabled{opacity:.6;cursor:wait}
html[data-hp-mode="teal"] .hp-netq{background:linear-gradient(145deg,#073f43,#075e57);border-color:#6fcab3;color:#ecfff7}html[data-hp-mode="teal"] .hp-netq .hp-netq-card{background:linear-gradient(145deg,#0c595b,#087665);border-color:#6fcab3;color:#edfff8}html[data-hp-mode="teal"] .hp-netq .hp-netq-card.selected{background:linear-gradient(145deg,#168d78,#26a68c)}html[data-hp-mode="teal"] .hp-netq .hp-netq-path{background:#07584d;color:#c7fff1}html[data-hp-mode="teal"] .hp-netq h3,html[data-hp-mode="teal"] .hp-netq .hp-netq-group,html[data-hp-mode="teal"] .hp-netq summary,html[data-hp-mode="teal"] .hp-netq .hp-netq-ip{color:#c3f8ee}html[data-hp-mode="teal"] .hp-netq .good{color:#6dffc2}html[data-hp-mode="teal"] .hp-netq .warn{color:#ffd375}html[data-hp-mode="teal"] .hp-netq .bad{color:#ffa1b4}html[data-hp-mode="teal"] .hp-netq small,html[data-hp-mode="teal"] .hp-netq .hp-netq-note,html[data-hp-mode="teal"] .hp-netq .muted{color:#c1dbd4}
@media(max-width:600px){.hp-netq{padding:12px}.hp-netq-grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.hp-netq .hp-netq-exits{grid-template-columns:1fr}.hp-netq .hp-netq-card{padding:10px;gap:5px}.hp-netq-card b{font-size:17px}.hp-netq-head{align-items:flex-start}.hp-netq-head h3{flex-basis:100%}}
`;
function attach(root){
 if(!root||root.querySelector('.hp-netq'))return;
 if(!document.getElementById('hp-netq-css')){const style=el('style');style.id='hp-netq-css';style.textContent=CSS;document.head.appendChild(style);}
 const box=el('section','hp-netq');box.setAttribute('aria-label','HomeProxy 当前节点网络检测');
 const head=el('div','hp-netq-head'),title=el('h3','','网络检测 · 国内直连 / 当前节点'),start=el('button','','检测一批'),label=el('label'),auto=el('input');auto.type='checkbox';start.type='button';
 label.append(auto,document.createTextNode('180 秒自动检测（默认关闭）'));head.append(title,start,label);
 const feedback=el('div','hp-netq-feedback','只读取已有结果，不自动发起外网检测。');feedback.setAttribute('role','status');
 const path=el('div','hp-netq-path','正在读取当前实际节点…'),summary=el('p','hp-netq-summary');
 const exits=el('div','hp-netq-grid hp-netq-exits'),cn=el('div','hp-netq-grid'),fg=el('div','hp-netq-grid');
 const details=el('details'),detailTitle=el('summary','','检测详情 / 口径与额度'),detail=el('pre','hp-netq-detail');
 const note=el('p','hp-netq-note','延迟为路由器经指定路径的 HTTPS GET 总耗时，非 ICMP ping。海外 204 必须状态 204 且空正文；GitHub / Claude 为首页 GET 200（不代表登录、地区或业务已解锁）。403 / 451 单列为网站受限，不判整个节点失效。出口 IP 来自两路独立 Cloudflare trace 回显，不是节点服务器 IP，也不保证与每个网站的出口相同。每批国内 2 站 + 海外轮转 2 站 + 两路出口各 1 次，五个海外站点需 3 批；540 秒后标历史。主动检测可能新增 Worker 代理请求；KV 取决于节点代码，不承诺零额度。不会切节点。');
 details.append(detailTitle,detail,note);box.append(head,feedback,path,exits,summary,el('div','hp-netq-group','国内 · 强制直连'),cn,el('div','hp-netq-group','海外五站 · 强制当前主节点'),fg,details);
 const anchor=root.querySelector('#service_status');if(anchor)anchor.after(box);else root.prepend(box);
 let data={},selected='',lastSig='',reading=false,pending=false,lastStart=0;
 function card(r,isExit){
  const c=el('button','hp-netq-card'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const left=el('span'),status={pass:'HTTP '+(r.status||'通过'),restricted:'网站受限 · HTTP '+r.status,http:'HTTP '+r.status,timeout:'超时',failed:'连接失败',unknown:'未检测',invalid:'出口回显无效'}[r.state]||'未检测';
  const stale=r.checked&&data.now-r.checked>540;
  left.append(el('strong','',r.name),el('small','',(stale?'历史 · ':'')+status));
  const value=el('span'),valid=r.ms!=null&&Number.isFinite(Number(r.ms)),level=stale?'muted':r.state==='pass'?(r.ms<300?'good':r.ms<800?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  value.append(el('b',level,valid?String(r.ms):'—'),el('i','','ms'));c.append(left,value);
  if(isExit)c.append(el('span','hp-netq-ip',r.ip||'出口 IP 待实测'));
  c.title=(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function draw(){
  start.disabled=pending||!!data.running;
  const node=data.node||{},s=JSON.stringify([data.direct,data.proxy,data.exits,node,data.summary,data.ready,data.reason,(data.direct||[]).concat(data.proxy||[],data.exits||[]).map(r=>!!r.checked&&data.now-r.checked>540)]);
  if(s===lastSig)return;lastSig=s;
  path.textContent=node.ok?'当前节点：'+node.tag+' · 服务器 '+node.server+':'+(node.port||'—')+' · SNI '+node.sni:'当前节点不可确认：'+(node.reason||'等待读取');
  summary.textContent=data.ready?(data.summary||'等待主动检测'):data.reason||'检测路径尚未就绪';
  const direct=data.direct||SITES.slice(0,2).map(t=>({id:t[0],name:t[1],state:'unknown'})),proxy=data.proxy||SITES.slice(2).map(t=>({id:t[0],name:t[1],state:'unknown'}));
  cn.replaceChildren(...direct.map(r=>card(r,false)));fg.replaceChildren(...proxy.map(r=>card(r,false)));
  exits.replaceChildren(...(data.exits||[{id:'exit-direct',name:'国内直连出口',state:'unknown'},{id:'exit-proxy',name:'当前节点出口',state:'unknown'}]).map(r=>card(r,true)));
  detail.textContent=direct.concat(proxy,data.exits||[]).map(r=>(r.name||r.id)+' · '+(r.checked?new Date(r.checked*1000).toLocaleString():'未测')+' · '+(r.ms==null?'—':r.ms)+' ms · HTTP '+(r.status||'—')+' · '+(r.reason||'')+'\n'+(r.url||'')+'\n历史：'+(r.history||[]).map(h=>(h.state==='pass'?h.ms+' ms':h.state)+' @ '+new Date(h.checked*1000).toLocaleTimeString()).join(' / ')).join('\n\n');
 }
 function read(){
  if(reading)return Promise.resolve();reading=true;
  return fs.exec(SCRIPT,['status']).then(r=>{if(r.code)throw Error('读取失败');const next=JSON.parse(r.stdout||'{}');if(!next||next.schema!==1)throw Error('结果格式异常');data=next;if(!data.running)pending=false;draw();}).catch(()=>{feedback.textContent='读取失败，保留已有样本；不会回退其它出口。';}).finally(()=>{reading=false;});
 }
 function run(){
  if(pending||data.running)return Promise.resolve();
  if(!data.ready){feedback.textContent=data.reason||'当前节点或专用检测路径不可用，请先检查 HomeProxy。';return Promise.resolve();}
  pending=true;lastStart=Date.now();draw();feedback.textContent='正在请求检测，可能新增代理连接…';
  return fs.exec(SCRIPT,['start']).then(r=>{feedback.textContent=r.stdout||'已请求检测';pending=false;return read();}).catch(()=>{pending=false;draw();feedback.textContent='请求失败，未改动节点和分流规则。';});
 }
 start.addEventListener('click',run);auto.addEventListener('change',()=>{feedback.textContent=auto.checked?'已开启页面可见时每 180 秒检测；可能产生代理请求。':'自动检测已关闭；已开始的本批会正常结束。';if(auto.checked)run();});
 draw();read();
 poll.add(()=>{if(!box.isConnected||document.hidden)return Promise.resolve();return read().then(()=>{if(auto.checked&&data.ready&&!data.running&&!pending&&Date.now()-lastStart>=180000&&(!data.ts||data.now-data.ts>=180))return run();});},5);
}
return baseclass.extend({attach:attach});
