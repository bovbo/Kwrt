'use strict';
'require baseclass';
'require fs';
'require poll';

/* Client page only. No global theme mutation, no form recreation, no external
 * request from the browser. Domestic checks strictly go direct; overseas checks
 * run in real time via Clash API against each site's dedicated HomeProxy group. */
const SCRIPT='/etc/homeproxy/scripts/hp-netq.sh';
const SITES=[['baidu','百度'],['qq','腾讯 QQ'],['taobao','淘宝'],['jd','京东'],['google','Google'],['youtube','YouTube'],['github','GitHub'],['chatgpt','ChatGPT'],['claude','Claude'],['cloudflare','Cloudflare']];
const ICON={baidu:['#2932e1','du'],qq:['#12b7f5','Q'],taobao:['#ff5000','淘'],jd:['#e1251b','京'],google:['#4285f4','G'],youtube:['#ff0000','▶'],github:['#24292f','GH'],chatgpt:['#10a37f','AI'],claude:['#d97757','C'],cloudflare:['#f38020','CF']};
function el(tag,cls,text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!=null)n.textContent=text;return n;}
const CSS=`
.hp-netq{margin:14px 0 20px;padding:16px;min-width:0;border:1px solid #88bde5;border-radius:22px;background:linear-gradient(145deg,#ffffffb8,#d8ebfc86);box-shadow:inset 0 1px 1px #fff,0 5px 0 #739fbb22,0 8px 18px #275e8420;color:#203951}
.hp-netq *{box-sizing:border-box}.hp-netq-head{display:flex;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:12px}.hp-netq-head h3{font-size:15px;margin:0 auto 0 0;color:#166aab}.hp-netq button,.hp-netq a.hp-netq-btn,.hp-netq-path{font:inherit;border:1px solid #409cdd;border-radius:999px;padding:7px 16px;background:linear-gradient(#f8fcff,#d5eafa);color:#176ca9;box-shadow:inset 0 1px 1px #fff,0 3px 5px #22639429;text-decoration:none}.hp-netq button,.hp-netq a.hp-netq-btn{cursor:pointer;font-size:12px;font-weight:600}.hp-netq button:focus-visible,.hp-netq a.hp-netq-btn:focus-visible{outline:2px solid #ed9a2b;outline-offset:3px}.hp-netq-head label{font-size:12px;display:flex;gap:5px;align-items:center}
.hp-netq-path{display:block;font-size:12px;margin:10px 0;overflow-wrap:anywhere;line-height:1.7}.hp-netq-group{font-size:12px;color:#337cad;font-weight:600;margin:14px 4px 8px}.hp-netq-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:10px}.hp-netq .hp-netq-card{display:flex;min-width:0;min-height:72px;align-items:center;justify-content:space-between;gap:8px;border-radius:999px;padding:12px 18px;text-align:left;border:1px solid #81b4df;background:linear-gradient(145deg,#f9fcff,#cfe4f6);box-shadow:inset 0 1px 2px #fff,0 4px 0 #789fbb35,0 7px 12px #285b8020;color:inherit}.hp-netq .hp-netq-card.selected{border-color:#009d98;background:linear-gradient(140deg,#e8fff9,#9edfd4);box-shadow:inset 0 1px 2px #fff,0 4px 0 #008c7650,0 8px 14px #00847730}.hp-netq-card>span{min-width:0}.hp-netq-card strong{overflow-wrap:anywhere;font-size:13px}.hp-netq-card small{display:block;font-size:10px;color:#627b8b;margin-top:4px}.hp-netq-card b{font-size:19px;white-space:nowrap}.hp-netq-card i{font-style:normal;font-size:11px;margin-left:3px}.hp-netq-card .good{color:#009e7c}.hp-netq-card .warn{color:#c58117}.hp-netq-card .bad{color:#df4767}.hp-netq-card .muted{color:#71869a;font-size:12px}.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}.hp-netq-exits .hp-netq-card{flex-wrap:wrap}.hp-netq-ip{font-size:14px;font-weight:700;overflow-wrap:anywhere;flex:1 0 100%;font-family:monospace;color:#2571a6}.hp-netq-feedback,.hp-netq-summary{font-size:12px;line-height:1.7;margin:10px 4px;overflow-wrap:anywhere}.hp-netq details{margin-top:15px;border-top:1px solid #7aa6bd55;padding-top:10px;font-size:12px;line-height:1.8}.hp-netq summary{cursor:pointer;color:#237fb1}.hp-netq-detail{margin-top:8px;white-space:pre-wrap;overflow-wrap:anywhere;font-family:inherit}.hp-netq .hp-netq-note{color:#5b7689}.hp-netq button:disabled{opacity:.6;cursor:wait}
html[data-hp-mode="teal"] .hp-netq{background:linear-gradient(145deg,#073f43,#075e57);border-color:#6fcab3;color:#ecfff7}html[data-hp-mode="teal"] .hp-netq .hp-netq-card{background:linear-gradient(145deg,#0c595b,#087665);border-color:#6fcab3;color:#edfff8}html[data-hp-mode="teal"] .hp-netq .hp-netq-card.selected{background:linear-gradient(145deg,#168d78,#26a68c)}html[data-hp-mode="teal"] .hp-netq .hp-netq-path,html[data-hp-mode="teal"] .hp-netq a.hp-netq-btn,html[data-hp-mode="teal"] .hp-netq button{background:#07584d;color:#c7fff1;border-color:#6fcab3}html[data-hp-mode="teal"] .hp-netq h3,html[data-hp-mode="teal"] .hp-netq .hp-netq-group,html[data-hp-mode="teal"] .hp-netq summary,html[data-hp-mode="teal"] .hp-netq .hp-netq-ip{color:#c3f8ee}html[data-hp-mode="teal"] .hp-netq .good{color:#6dffc2}html[data-hp-mode="teal"] .hp-netq .warn{color:#ffd375}html[data-hp-mode="teal"] .hp-netq .bad{color:#ffa1b4}html[data-hp-mode="teal"] .hp-netq small,html[data-hp-mode="teal"] .hp-netq .hp-netq-note,html[data-hp-mode="teal"] .hp-netq .muted{color:#c1dbd4}
@media(max-width:600px){.hp-netq{padding:12px}.hp-netq-grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.hp-netq .hp-netq-exits{grid-template-columns:1fr}.hp-netq .hp-netq-card{padding:10px;gap:5px}.hp-netq-card b{font-size:17px}.hp-netq-head{align-items:flex-start}.hp-netq-head h3{flex-basis:100%}}
`;
const FLAG_SVG={
CN:'<rect width="30" height="20" fill="#de2910"/><polygon points="6,3 7.2,6.6 11,6.6 8,8.8 9.1,12.4 6,10.2 2.9,12.4 4,8.8 1,6.6 4.8,6.6" fill="#ffde00"/>',
HK:'<rect width="30" height="20" fill="#de2910"/><circle cx="15" cy="10" r="4.6" fill="#fff"/>',
TW:'<rect width="30" height="20" fill="#fe0000"/><rect width="15" height="10" fill="#000095"/><circle cx="7.5" cy="5" r="3" fill="#fff"/>',
JP:'<rect width="30" height="20" fill="#fff"/><circle cx="15" cy="10" r="6" fill="#bc002d"/>',
SG:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="10" fill="#ef3340"/><circle cx="7" cy="5" r="3.2" fill="#fff"/><circle cx="8.3" cy="5" r="3" fill="#ef3340"/>',
KR:'<rect width="30" height="20" fill="#fff"/><path d="M9 10a6 6 0 0 1 12 0z" fill="#cd2e3a"/><path d="M9 10a6 6 0 0 0 12 0z" fill="#0047a0"/><path d="M3 3h5M3 5h5M22 15h5M22 17h5" stroke="#000" stroke-width="1"/>',
US:'<rect width="30" height="20" fill="#fff"/><path d="M0 1.5h30M0 4.6h30M0 7.7h30M0 10.8h30M0 13.9h30M0 17h30M0 20h30" stroke="#b22234" stroke-width="1.54"/><rect width="13" height="10.8" fill="#3c3b6e"/>',
GB:'<rect width="30" height="20" fill="#012169"/><path d="M0 0L30 20M30 0L0 20" stroke="#fff" stroke-width="4"/><path d="M0 0L30 20M30 0L0 20" stroke="#c8102e" stroke-width="1.6"/><path d="M15 0V20M0 10H30" stroke="#fff" stroke-width="6"/><path d="M15 0V20M0 10H30" stroke="#c8102e" stroke-width="3.6"/>',
DE:'<rect width="30" height="20" fill="#ffce00"/><rect width="30" height="6.7" fill="#000"/><rect y="6.7" width="30" height="6.7" fill="#dd0000"/>',
FR:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#0055a4"/><rect x="20" width="10" height="20" fill="#ef4135"/>',
NL:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ae1c28"/><rect y="13.3" width="30" height="6.7" fill="#21468b"/>',
RU:'<rect width="30" height="20" fill="#fff"/><rect y="6.7" width="30" height="6.7" fill="#0039a6"/><rect y="13.3" width="30" height="6.7" fill="#d52b1e"/>',
CA:'<rect width="30" height="20" fill="#fff"/><rect width="7.5" height="20" fill="#d52b1e"/><rect x="22.5" width="7.5" height="20" fill="#d52b1e"/><path d="M15 4l1.6 4 3-1-1 4.5 2 .5-4.6 4.2.4 2.8h-2.8l.4-2.8-4.6-4.2 2-.5-1-4.5 3 1z" fill="#d52b1e"/>',
AU:'<rect width="30" height="20" fill="#00008b"/><circle cx="22" cy="13" r="2.2" fill="#fff"/><circle cx="22" cy="5" r="1.2" fill="#fff"/><circle cx="26" cy="9" r="1.2" fill="#fff"/><path d="M0 0h13v8H0z" fill="#012169"/><path d="M0 0L13 8M13 0L0 8" stroke="#fff" stroke-width="1.6"/><path d="M6.5 0V8M0 4H13" stroke="#c8102e" stroke-width="2"/>',
IN:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ff9933"/><rect y="13.3" width="30" height="6.7" fill="#138808"/><circle cx="15" cy="10" r="2.4" fill="none" stroke="#000080" stroke-width=".8"/>',
IT:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#009246"/><rect x="20" width="10" height="20" fill="#ce2b37"/>',
ES:'<rect width="30" height="20" fill="#aa151b"/><rect y="5" width="30" height="10" fill="#f1bf00"/>',
VN:'<rect width="30" height="20" fill="#da251d"/><polygon points="15,4 16.8,9 22,9 17.8,12 19.4,17 15,14 10.6,17 12.2,12 8,9 13.2,9" fill="#ff0"/>',
TH:'<rect width="30" height="20" fill="#a51931"/><rect y="3.3" width="30" height="13.4" fill="#f4f5f8"/><rect y="6.7" width="30" height="6.6" fill="#2d2a4a"/>',
MY:'<rect width="30" height="20" fill="#cc0001"/><path d="M0 2.9h30M0 8.6h30M0 14.3h30" stroke="#fff" stroke-width="1.4"/><rect width="15" height="11" fill="#010066"/><circle cx="6.4" cy="5.5" r="3" fill="#fc0"/>',
BR:'<rect width="30" height="20" fill="#009c3b"/><polygon points="15,2.5 27,10 15,17.5 3,10" fill="#ffdf00"/><circle cx="15" cy="10" r="4" fill="#002776"/>',
TR:'<rect width="30" height="20" fill="#e30a17"/><circle cx="11" cy="10" r="4.6" fill="#fff"/><circle cx="12.3" cy="10" r="3.7" fill="#e30a17"/>'
};
function flag(code){
 const c=String(code||'').toUpperCase(),w=el('span','hp-flag');
 if(FLAG_SVG[c]){w.innerHTML='<svg viewBox="0 0 30 20" width="24" height="16" role="img" aria-label="'+c+'">'+FLAG_SVG[c]+'</svg>';}
 else w.textContent=/^[A-Z]{2}$/.test(c)?c:'—';
 if(!FLAG_SVG[c])w.classList.add('code');
 return w;
}
const CSS2=`
.hp-netq .hp-netq-ip{display:flex;align-items:center;gap:6px;flex-wrap:wrap;width:100%;font-size:12px;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.hp-flag{display:inline-flex;align-items:center;line-height:0}.hp-flag svg{border-radius:3px;box-shadow:0 0 0 1px #0003}
.hp-flag.code{font:700 11px/1 ui-monospace,monospace;padding:3px 6px;border-radius:999px;background:#2d86d229;border:1px solid #2d86d266}
.hp-netq-card.hp-site{display:flex;align-items:center;gap:10px;text-align:left}
.hp-ico{flex:none;width:28px;height:28px;border-radius:8px;color:#fff;font:700 12px/28px system-ui,sans-serif;text-align:center;overflow:hidden}
.hp-mid{flex:1;min-width:0;display:flex;flex-direction:column;gap:4px}.hp-netq .hp-mid strong{font-size:14px;white-space:normal;overflow-wrap:anywhere;line-height:1.15}
.hp-grp{font-size:10px;line-height:1.25;color:#2b6f9e;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
html[data-hp-mode="teal"] .hp-grp{color:#a8f0df}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(215px,1fr))}
.hp-netq .hp-dots{display:flex;gap:3px}.hp-netq .hp-dots i{display:block;flex:none;width:8px;height:8px;min-width:8px;border-radius:50%;background:#d5dde6;font-size:0;padding:0;margin:0}.hp-netq .hp-dots i.g{background:#1f9d62}.hp-netq .hp-dots i.w{background:#e79a0c}.hp-netq .hp-dots i.b,.hp-netq .hp-dots i.f{background:#e5484d}
.hp-netq .hp-val{flex:none;display:flex;align-items:baseline;gap:2px;font-variant-numeric:tabular-nums}.hp-netq .hp-val b{font-size:17px}.hp-netq .hp-val i{font-style:normal;font-size:11px;opacity:.75;width:auto;height:auto}
.hp-val b.good{color:#1c8a3a}.hp-val b.warn{color:#c98a0a}.hp-val b.bad{color:#e0604a}.hp-val b.muted{color:#7a8794}
`;
function attach(root){
 if(!root||root.querySelector('.hp-netq'))return;
 if(!document.getElementById('hp-netq-css')){const style=el('style');style.id='hp-netq-css';style.textContent=CSS+CSS2;document.head.appendChild(style);}
 const box=el('section','hp-netq');box.setAttribute('aria-label','HomeProxy 实时网络质量检测');
 const head=el('div','hp-netq-head'),title=el('h3','','网络质量 · 国内直连 / 专用分流组实时真连接'),start=el('button','','立即全量测速'),dash=el('a','hp-netq-btn','内置分组面板 (:9096)'),label=el('label'),auto=el('input');
 auto.type='checkbox';start.type='button';dash.target='_blank';dash.rel='noopener noreferrer';
 dash.href='http://'+(window.location.hostname||'10.0.0.1')+':9096/dashboard/#/groups';
 try{auto.checked=localStorage.getItem('hp_netq_auto_v2')==='1';}catch(e){}
 label.append(auto,document.createTextNode('30 秒实时自动刷新'));head.append(title,start,dash,label);
 const feedback=el('div','hp-netq-feedback','正在读取核心状态与专用分流组…');feedback.setAttribute('role','status');
 const path=el('div','hp-netq-path','正在读取主出站与专用分流组…'),summary=el('p','hp-netq-summary');
 const exits=el('div','hp-netq-grid hp-netq-exits'),cn=el('div','hp-netq-grid'),fg=el('div','hp-netq-grid');
 const details=el('details'),detailTitle=el('summary','','检测详情 / 专用分流组映射与口径'),detail=el('pre','hp-netq-detail');
 const note=el('p','hp-netq-note','国内 4 站与国内直连出口强制走大陆 DNS（china-dns / 223.5.5.5）+ WAN 直连，绝不经过代理核心解析；海外 6 站全部并发调用内置 sing-box 核心 Clash API（/proxies/<专用组>/delay），自动匹配您在分流规则中配置的「油管视频 / 代码托管 / AI 服务 / 奈飞与CF网络」等独立负载均衡组、独立测速组、OpenVPN 链式落地或主节点，一次实时测完 10 站 + 两路出口 IP。');
 details.append(detailTitle,detail,note);
 box.append(head,feedback,path,exits,summary,el('div','hp-netq-group','国内四站 · 强制大陆 DNS + WAN 直连'),cn,el('div','hp-netq-group','海外六站 · 自动对应各自专用分流组经核心 Clash API 并发真连接实测'),fg,details);
 const anchor=root.querySelector('#service_status');if(anchor)anchor.after(box);else root.prepend(box);
 let data={},selected='',lastSig='',reading=false,pending=false,lastStart=0,autoBooted=false;
 function siteCard(r,isOverseas){
  const c=el('button','hp-netq-card hp-site'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const ic=ICON[r.id]||['#657080',String(r.name||'?').slice(0,1)],badge=el('span','hp-ico',ic[1]);badge.style.background=ic[0];
  const stale=r.checked&&data.now-r.checked>540,valid=r.ms!=null&&Number.isFinite(Number(r.ms));
  const dots=el('span','hp-dots'),hist=(r.history||[]).slice(-8);
  for(let k=0;k<8;k++){const h=hist[k],d=el('i',!h?'e':h.state!=='pass'?'f':Number(h.ms)<300?'g':Number(h.ms)<800?'w':'b');d.title=h?(h.state==='pass'?h.ms+' ms':'失败'):'未取得样本';dots.appendChild(d);}
  const mid=el('span','hp-mid'),nm=el('strong','',r.name);
  const grpText=isOverseas?(r.group||'主节点'):'强制直连';
  const grp=el('span','hp-grp',grpText+(r.via&&r.via!==r.outbound?' → '+r.via:''));
  mid.append(nm,grp,dots);
  const level=stale?'muted':r.state==='pass'?(r.ms<300?'good':r.ms<800?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  const word={restricted:'受限',http:'HTTP '+r.status,timeout:'超时',failed:'失败',unknown:'--',invalid:'无效'}[r.state];
  const val=el('span','hp-val');if(r.state==='pass'&&valid){val.append(el('b',level,String(r.ms)),el('i','','ms'));}else val.append(el('b',level,word||'--'));
  if(r.state==='restricted'&&valid)val.append(el('i','',' '+r.ms+'ms'));
  c.append(badge,mid,val);
  c.title=(stale?'历史样本\n':'')+(r.group?'测速分组：'+r.group+(r.outbound?' ('+r.outbound+')':'')+'\n':'')+(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function card(r,isExit){
  const c=el('button','hp-netq-card'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const left=el('span'),status={pass:'实测可达'+(r.colo?' · '+r.colo:''),restricted:'网站受限 · HTTP '+r.status,http:'HTTP '+r.status,timeout:'超时',failed:'连接失败',unknown:'待实测',invalid:'出口回显无效'}[r.state]||'待实测';
  const stale=r.checked&&data.now-r.checked>540;
  left.append(el('strong','',r.name),el('small','',(stale?'历史 · ':'')+status));
  const value=el('span'),valid=r.ms!=null&&Number.isFinite(Number(r.ms)),level=stale?'muted':r.state==='pass'?(r.ms<300?'good':r.ms<800?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  value.append(el('b',level,valid?String(r.ms):'—'),el('i','','ms'));c.append(left,value);
  if(isExit){const ipb=el('span','hp-netq-ip');if(r.ip){if(r.loc)ipb.append(flag(r.loc),el('span','',r.loc+(r.colo?' · '+r.colo:'')));ipb.append(el('b','',r.ip));}else ipb.textContent=r.state==='unknown'?'出口 IP 待实测':'出口 IP 未取到：'+(r.reason||'检测失败');c.append(ipb);}
  c.title=(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function draw(){
  start.disabled=pending||!!data.running;
  start.textContent=(pending||data.running)?'正在全量实测…':'立即全量测速';
  const node=data.node||{};
  if(node.port)dash.href='http://'+(window.location.hostname||'10.0.0.1')+':'+node.port+'/dashboard/#/groups';
  const s=JSON.stringify([data.direct,data.proxy,data.exits,node,data.summary,data.ready,data.reason,data.running,pending,(data.direct||[]).concat(data.proxy||[],data.exits||[]).map(r=>!!r.checked&&data.now-r.checked>540)]);
  if(s===lastSig)return;lastSig=s;
  path.textContent=node.ok?'全局默认出站：'+node.tag+(node.server&&node.server!=='动态分组调度'?' · 服务器 '+node.server+(node.port_num?':'+node.port_num:''):'')+' · 协议 '+node.protocol:'代理核心状态：'+(node.reason||'等待读取');
  summary.textContent=data.ready?(data.summary||'点击「立即全量测速」实时并发检测全部站点'):(data.reason||'检测路径尚未就绪');
  const direct=data.direct||SITES.slice(0,4).map(t=>({id:t[0],name:t[1],state:'unknown'})),proxy=data.proxy||SITES.slice(4).map(t=>({id:t[0],name:t[1],state:'unknown'}));
  cn.replaceChildren(...direct.map(r=>siteCard(r,false)));fg.replaceChildren(...proxy.map(r=>siteCard(r,true)));
  exits.replaceChildren(...(data.exits||[{id:'exit-direct',name:'国内直连出口',state:'unknown'},{id:'exit-proxy',name:'当前节点出口',state:'unknown'}]).map(r=>card(r,true)));
  detail.textContent=direct.concat(proxy,data.exits||[]).map(r=>(r.name||r.id)+(r.group?' ['+r.group+']':'')+' · '+(r.checked?new Date(r.checked*1000).toLocaleString():'未测')+' · '+(r.ms==null?'—':r.ms)+' ms · '+(r.reason||'')+'\n'+(r.url||'')+'\n历史：'+(r.history||[]).map(h=>(h.state==='pass'?h.ms+' ms':h.state)+' @ '+new Date(h.checked*1000).toLocaleTimeString()).join(' / ')).join('\n\n');
 }
 function read(){
  if(reading)return Promise.resolve();reading=true;
  return fs.exec(SCRIPT,['status']).then(r=>{if(r.code)throw Error('读取失败');const next=JSON.parse(r.stdout||'{}');if(!next||next.schema!==1)throw Error('结果格式异常');data=next;if(!data.running)pending=false;draw();if(!autoBooted&&data.ready&&!data.running&&(!data.ts||data.now-data.ts>90)){autoBooted=true;return run();}}).catch(()=>{feedback.textContent='读取状态失败，请确认 HomeProxy 已启动。';}).finally(()=>{reading=false;});
 }
 function run(){
  if(pending||data.running)return Promise.resolve();
  if(!data.ready){feedback.textContent=data.reason||'HomeProxy 核心尚未就绪，请先启动 HomeProxy。';return Promise.resolve();}
  pending=true;lastStart=Date.now();draw();feedback.textContent='正在并发实测国内 4 站（直连）+ 海外 6 站（各自专用分组真连接）+ 两路出口 IP…';
  return fs.exec(SCRIPT,['start']).then(r=>{feedback.textContent=(r.stdout||'已启动实时全量测速').trim();return read();}).catch(()=>{pending=false;draw();feedback.textContent='请求测速失败，未改动节点和分流规则。';});
 }
 start.addEventListener('click',run);
 auto.addEventListener('change',()=>{
  try{localStorage.setItem('hp_netq_auto_v2',auto.checked?'1':'0');}catch(e){}
  feedback.textContent=auto.checked?'已开启每 30 秒实时自动刷新测速。':'已关闭自动刷新；可随时手动点击「立即全量测速」。';
  if(auto.checked)run();
 });
 draw();read();
 poll.add(()=>{if(!box.isConnected||document.hidden)return Promise.resolve();return read().then(()=>{if(auto.checked&&data.ready&&!data.running&&!pending&&Date.now()-lastStart>=30000&&(!data.ts||data.now-data.ts>=28))return run();});},3);
}
return baseclass.extend({attach:attach});
