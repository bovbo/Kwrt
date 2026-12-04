        /* Real-connection verification of ALL IPs written into DNS across ALL configured domains. */
        var liveData={},liveSignature='',liveAuto=false,liveRequestAt=0;
        var liveContent=E('div',{},'点击上方「实测全部 DNS 在用 IP 真连接」即可一次测完所有已写入 DNS 的 IP。');
        var liveNotice=E('div',{'class':'cfip-note','role':'status'});
        var domainBody=E('div',{'class':'cfip-domain-grid'},'尚无实测样本，点击右上角「实测全部 DNS 在用 IP 真连接」。');
        var domainFocus=E('div',{'class':'cfip-domain-focus'});
        var liveToggle=E('input',{'type':'checkbox','change':function(){liveAuto=liveToggle.checked;if(liveAuto)requestLatency(true);}});
        var requestLatency=function(manual){
            if(ST.start){liveNotice.textContent='优选主扫描运行中，请待扫描完成后再测。';return;}
            if(liveData.running){if(manual)liveNotice.textContent='正在实测全部写入 DNS 的 IP，请稍候 3–5 秒…';return;}
            if(!manual && liveRequestAt && Date.now()-liveRequestAt<60000)return;
            liveRequestAt=Date.now();liveNotice.textContent='正在对全部优选域名已写入 DNS 的在用 IP 执行真连接实测（TCP + 真实节点 SNI TLS + trace）…';
            return requestWithTimeout(fs.exec('/usr/bin/cfip',['latencybg']),15000).then(function(r){
                liveNotice.textContent=((r&&r.stdout)||'已启动 DNS 在用 IP 真连接测试').trim();
            },function(){liveNotice.textContent='请求失败；保留上次实测样本。';});
        };
        var domainOverview=E('section',{'class':'cfip-domain-monitor'},[
            E('div',{'class':'cfip-domain-header'},[E('h3',{'class':'cfip-heading'},'优选域名 · 写入 DNS 的在用 IP 真连接实测'),uiButton('实测全部 DNS 在用 IP 真连接',function(){requestLatency(true);})]),
            E('label',{'class':'cfip-auto'},[liveToggle,' 页面可见时每 60 秒自动巡检（默认关闭，手动点击不受限频限制）']),
            E('p',{'class':'cfip-note'},'直接提取全部优选域名的「DNS 写入快照在用 IP + 本机实时解析 IP」，自动配对 HomeProxy 对应节点的真实 TLS SNI/Host（或优选配置 SNI），强制绕过代理执行真实 TCP + TLS + /cdn-cgi/trace 连接测速，一次测完不轮转。'),
            liveNotice,domainBody,domainFocus
        ]);
        var paintLive=function(data,force){
            if(!data || typeof data!=='object' || Array.isArray(data))throw Error('域名监测格式异常');
            if(data.policy!=='sni-trace-v2')data={policy:'sni-trace-v2',domains:[],rows:[],notice:'点击「实测全部 DNS 在用 IP 真连接」即可开始全量测试。'};
            liveData=data;
            var rows=data.rows||[],domains=data.domains||[],now=Number(data.now)||routerNow();
            var stale=function(t){return !t || now-Number(t)>300;};
            var signature=JSON.stringify([domains,rows,data.hosts,data.notice,data.running,data.stage,CFUI.monitorDomain,domains.map(function(d){return stale(d.checked);}),rows.map(function(r){return stale(r.checked);})]);
            if(!force && signature===liveSignature)return;liveSignature=signature;
            var timeText=function(t){return t?new Date(Number(t)*1000).toLocaleString():'尚未检测';};
            var domPassCount=function(d){
                var hs=(d.hosts&&d.hosts.length)?d.hosts:(data.hosts||[]);
                return (d.verified||[]).filter(function(ip){
                    return hs.length>0 && hs.some(function(h){
                        return rows.some(function(r){return r.ip===ip&&r.host===h&&r.state==='pass';});
                    });
                }).length;
            };
            var domBestMs=function(d){
                var best=null;
                (d.verified||[]).forEach(function(ip){
                    rows.forEach(function(r){
                        if(r.ip===ip && r.state==='pass' && r.ms!=null){
                            if(best===null || Number(r.ms)<best) best=Number(r.ms);
                        }
                    });
                });
                return best;
            };
            var chosen=domains.filter(function(d){return d.name===CFUI.monitorDomain;})[0]||domains[0];
            var cards=domains.map(function(d){
                var recent=!stale(d.checked),passed=domPassCount(d),total=(d.verified||[]).length,best=domBestMs(d);
                var selected=chosen&&chosen.name===d.name;
                return E('button',{'type':'button','class':'cfip-domain-card'+(selected?' selected':''),'aria-pressed':String(!!selected),'data-domain':d.name,
                    'click':function(){CFUI.monitorDomain=d.name;saveUI();paintLive(liveData,true);}},[
                    E('strong',{},d.name),
                    E('span',{},!d.checked?'待实测':passed>0?('✓ 真连接可用 '+passed+'/'+total+(best!=null?' · 最快 '+best+' ms':'')):(total?'✗ 0/'+total+' 通过':'无在用 IP')),
                    E('span',{},'DNS写入 '+(d.written||[]).length+' · 实时解析 '+(d.addresses||[]).length+' · SNI '+((d.hosts||[]).slice(0,2).join('、')||'自动')),
                    E('small',{},(recent?'':'历史 · ')+timeText(d.checked))
                ]);
            });
            replaceStable(domainBody,cards.length?cards:[E('p',{'class':'cfip-note'},data.notice||'点击「实测全部 DNS 在用 IP 真连接」开始全量实测。')]);
            var focus=[];
            if(chosen){
                var chHosts=(chosen.hosts&&chosen.hosts.length)?chosen.hosts:(data.hosts||[]);
                focus.push(E('strong',{},chosen.name+' · '+(chosen.reason||'等待实测')));
                focus.push(E('p',{'class':'cfip-note'},'写入 DNS 快照：'+((chosen.written||[]).join('、')||'无')+' ｜ 本机实时解析：'+((chosen.addresses||[]).join('、')||'未解析到')));
                focus.push(E('div',{'class':'cfip-domain-ip-grid'},(chosen.verified||[]).map(function(ip){
                    var rr=rows.filter(function(v){return v.ip===ip;}),good=rr.some(function(v){return v.state==='pass';});
                    var bestR=rr.filter(function(v){return v.state==='pass'&&v.ms!=null;}).sort(function(a,b){return a.ms-b.ms;})[0];
                    var desc=chHosts.map(function(host){
                        var r=rr.filter(function(v){return v.host===host;})[0];
                        return host+'：'+(!r?'待测':r.state==='pass'?((r.ms!=null?r.ms+' ms':'通过')+(r.colo?' ['+r.colo+']':'')):'未通过');
                    }).join('；');
                    return E('div',{'class':'cfip-domain-ip '+(good?'pass':'unknown')},[
                        E('code',{},ip),
                        E('b',{},good?('✓ 真连接通过'+(bestR?' · '+bestR.ms+' ms'+(bestR.colo?' · '+bestR.colo:''):'')):'✗ 未通过 / 超时'),
                        E('small',{},desc||'等待测试')
                    ]);
                })));
            }
            if(data.stage)focus.push(E('p',{'class':'cfip-note'},(data.running?'⏳ ':'✅ ')+data.stage));
            if(data.notice)focus.push(E('p',{'class':'cfip-note'},data.notice));
            replaceStable(domainFocus,focus);
            var nodes=[E('p',{'class':'cfip-note'},(data.running?'正在全量实测 · ':'最近实测 · ')+(data.stage||'等待触发')+'；配对真实 SNI：'+((data.hosts||[]).join('、')||'自动'))];
            nodes.push(pagedTable('live-latency',['DNS 在用 IP','来源','关联优选域名','配对真实 SNI','真连接状态 / 机房','综合 ms (TCP/TLS)','检测时间'],rows,function(r){
                var labels=(r.domains&&r.domains.length)?r.domains:domains.filter(function(d){return (d.verified||[]).indexOf(r.ip)>=0;}).map(function(d){return d.name;});
                var msText=r.ms==null?'—':(r.ms+' ms'+((r.tcp_ms!=null||r.tls_ms!=null)?' ('+(r.tcp_ms??'—')+'/'+(r.tls_ms??'—')+')':''));
                return [
                    td(ipCell(r.ip,r.fam)),
                    td(r.source||'DNS在用'),
                    td(labels.join('、')||'—'),
                    td(r.host||'—'),
                    td((r.state==='pass'?'✓ 通过':'✗ 失败')+(r.colo?' · '+r.colo:'')),
                    td(msText),
                    td(timeText(r.checked))
                ];
            },function(){paintLive(liveData,true);},15));
            liveContent.replaceChildren.apply(liveContent,nodes);
        };
        var liveBox=E('section',{'class':'cfip-live'},[E('h3',{'class':'cfip-heading'},'写入 DNS 的在用 IP 真连接明细'),
            E('p',{'class':'cfip-note'},'全量并发实测所有已写入 DNS 的 IPv4/IPv6 与实时解析 IP，自动匹配 HomeProxy 节点真实 SNI 执行严格 TLS + /cdn-cgi/trace 握手，不经过本机代理核心。'),liveContent]);
