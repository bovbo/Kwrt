        /* DNS monitoring and scanner observations are deliberately separate. */
        var liveData={},liveSignature='',liveAuto=false,liveRequestAt=0;
        var liveContent=E('div',{},'等待域名监测样本。不会沿用旧节点域名扫描结果。');
        var liveNotice=E('div',{'class':'cfip-note','role':'status'});
        var domainBody=E('div',{'class':'cfip-domain-grid'},'尚无监测样本，点击「检测优选域名」。');
        var domainFocus=E('div',{'class':'cfip-domain-focus'});
        var liveToggle=E('input',{'type':'checkbox','change':function(){liveAuto=liveToggle.checked;if(liveAuto)requestLatency();}});
        var requestLatency=function(){
            if(ST.start){liveNotice.textContent='优选运行中，监测暂停；不把扫描样本当作在用状态。';return;}
            if(liveData.running || liveRequestAt && Date.now()-liveRequestAt<60000){liveNotice.textContent='已请求监测，每 60 秒至多一批。';return;}
            liveRequestAt=Date.now();liveNotice.textContent='正在请求 DNS / 实际 SNI trace 监测…';
            return requestWithTimeout(fs.exec('/usr/bin/cfip',['latencybg']),12000).then(function(r){
                liveNotice.textContent=((r&&r.stdout)||'已请求监测').trim();
            },function(){liveNotice.textContent='请求失败；旧样本保留，不推断在线。';});
        };
        var domainOverview=E('section',{'class':'cfip-domain-monitor'},[
            E('div',{'class':'cfip-domain-header'},[E('h3',{'class':'cfip-heading'},'优选域名 · DNS 在用 IP 真连接'),uiButton('检测优选域名',requestLatency)]),
            E('label',{'class':'cfip-auto'},[liveToggle,' 页面可见时每 60 秒尝试监测（默认关闭）']),
            E('p',{'class':'cfip-note'},'本机实时 DNS 答案 ∩ 已成功校验的写入快照 → 固定 IP → 节点实际 SNI/Host 的 TLS + /cdn-cgi/trace。不请求 WS/自建业务探针；通过不等于代理业务端到端可用；不回退历史候选池。'),
            liveNotice,domainBody,domainFocus
        ]);
        var paintLive=function(data,force){
            if(!data || typeof data!=='object' || Array.isArray(data))throw Error('域名监测格式异常');
            if(data.policy!=='sni-trace-v1')data={policy:'sni-trace-v1',domains:[],rows:[],notice:'旧节点域名扫描样本不再展示；请重新检测优选域名。'};
            liveData=data;
            var rows=data.rows||[],domains=data.domains||[],now=Number(data.now)||routerNow();
            var stale=function(t){return !t || now-Number(t)>180;};
            var signature=JSON.stringify([domains,rows,data.hosts,data.notice,data.running,data.stage,CFUI.monitorDomain,domains.map(function(d){return stale(d.checked);}),rows.map(function(r){return stale(r.checked);})]);
            if(!force && signature===liveSignature)return;liveSignature=signature;
            var timeText=function(t){return t?new Date(Number(t)*1000).toLocaleString():'尚未检测';};
            var matched=function(d){return rows.filter(function(r){return (d.verified||[]).indexOf(r.ip)>=0;});};
            var hosts=data.hosts||[];
            var allPass=function(ip){return hosts.length>0&&hosts.every(function(host){return rows.some(function(r){return r.ip===ip&&r.host===host&&!stale(r.checked)&&r.state==='pass';});});};
            var chosen=domains.filter(function(d){return d.name===CFUI.monitorDomain;})[0]||domains[0];
            var cards=domains.map(function(d){
                var rr=matched(d),recent=!stale(d.checked),passed=recent?(d.verified||[]).filter(allPass).length:0;
                var selected=chosen&&chosen.name===d.name;
                return E('button',{'type':'button','class':'cfip-domain-card'+(selected?' selected':''),'aria-pressed':String(!!selected),'data-domain':d.name,
                    'click':function(){CFUI.monitorDomain=d.name;saveUI();paintLive(liveData,true);}},[
                    E('strong',{},d.name),
                    E('span',{},!d.checked?'等待 DNS 查询':!recent?'历史 DNS 答案':d.dns_ok?'DNS 已解析':'DNS 未取得答案'),
                    E('span',{},'解析 '+(d.addresses||[]).length+' · 写入快照交集 '+(d.verified||[]).length+' · 近期全部 SNI 通过的 IP  '+passed),
                    E('small',{},timeText(d.checked))
                ]);
            });
            replaceStable(domainBody,cards.length?cards:[E('p',{'class':'cfip-note'},data.notice||'等待配置域名或首次检测；旧候选数量不代表在线。')]);
            var focus=[];
            if(chosen){
                focus.push(E('strong',{},chosen.name+' · '+(chosen.reason||'等待查询')));
                focus.push(E('p',{'class':'cfip-note'},'实时解析：'+((chosen.addresses||[]).join('、')||'未取得')+'；成功写入快照：'+((chosen.written||[]).join('、')||'无可确认快照')));
                focus.push(E('div',{'class':'cfip-domain-ip-grid'},(chosen.verified||[]).map(function(ip){
                    var rr=rows.filter(function(v){return v.ip===ip;}),good=!stale(chosen.checked)&&allPass(ip);
                    var desc=hosts.map(function(host){var r=rr.filter(function(v){return v.host===host;})[0];return host+'：'+(!r?'待测':stale(r.checked)?'历史':r.state==='pass'?(r.ms==null?'通过':r.ms+' ms'):r.state==='unknown'?'未知':'未通过');}).join('；');
                    return E('div',{'class':'cfip-domain-ip '+(good?'pass':'unknown')},[
                        E('code',{},ip),E('b',{},good?'全部 SNI 近期通过':'部分通过 / 待测 / 历史 / 未通过'),
                        E('small',{},desc||'未配置实际 SNI，不使用官方域名替代')
                    ]);
                })));
            }
            if(data.notice)focus.push(E('p',{'class':'cfip-note'},data.notice));
            replaceStable(domainFocus,focus);
            var nodes=[E('p',{'class':'cfip-note'},(data.running?'正在监测 · ':'最近一批 · ')+(data.stage||'等待请求')+'；实际 SNI：'+(data.hosts||[]).join('、')+'；严格 trace，不发 WS。')];
            nodes.push(pagedTable('live-latency',['DNS 在用 IP','关联优选域名','SNI / TLS + trace 状态','综合延迟 ms','检测时间','说明'],rows,function(r){
                var labels=domains.filter(function(d){return (d.verified||[]).indexOf(r.ip)>=0;}).map(function(d){return d.name;});
                return [td(ipCell(r.ip,r.fam)),td(labels.join('、')),td(r.host+' · '+(stale(r.checked)?'历史样本':r.state==='pass'?'此 IP/SNI 通过':'未通过 / 未返回')),td(r.ms==null?'—':String(r.ms)),td(timeText(r.checked)),td(r.reason||'—')];
            },function(){paintLive(liveData,true);},10));
            liveContent.replaceChildren.apply(liveContent,nodes);
        };
        var liveBox=E('section',{'class':'cfip-live'},[E('h3',{'class':'cfip-heading'},'域名监测 · 在用 IP 明细'),
            E('p',{'class':'cfip-note'},'请求在概览的「检测优选域名」启动。每批查询最多 4 个域名，轮转检测最多 8 个 IP/SNI 组合，并发 2、探测总预算 12 秒。DNS 是本机解析器视图，可能有缓存；成功快照包含沿用记录，不等同本轮全新入选。监测不调用 DNS API、不写记录。'),liveContent]);
