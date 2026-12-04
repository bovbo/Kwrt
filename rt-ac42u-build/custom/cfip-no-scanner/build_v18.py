"""Preserve the user's attached v11.18.0; narrowly patch it, not the old UI.
The baseline is intentionally immutable. No scanner or credentials are added.
"""
import base64
import gzip
import hashlib
import io
import json
from pathlib import Path
import re
import tarfile
import zipfile
from release_meta import VERSION, BASE_VERSION, ARCHIVE_NAME, ZIP_DATE

HERE = Path(__file__).resolve().parent
BASE = HERE / 'cfip-install-v11.18.0.base.sh'
OLD = 'v11.18.0-2026.12.04'


def once(s, a, b):
    if s.count(a) != 1:
        raise ValueError('v18 patch anchor count ' + str(s.count(a)) + ': ' + a[:90])
    return s.replace(a, b, 1)


def patch_backend(s):
    s = s.replace(OLD, VERSION)
    # Effective runtime values only: never erase saved user configuration.
    s = once(s, '\tc.probe_bad = bad;\n\treturn c;', '''\tc.probe_bad = bad;
    /* This build is explicitly zero CUSTOM Worker/KV. Public edge endpoints
     * still transfer bytes; a Worker-based proxy remains separately metered. */
    c.ws_mode = 'off'; c.ws_path = ''; c.probe_path = ''; c.dl_url = '';
    c.strict_probe = '1';
    c._host = null; /* Never accept a saved transient per-request override. */
\treturn c;''')
    a = s.index('function cmd_latencyrun()')
    b = s.index('const ENGINE_LOCK', a)
    s = s[:a] + (HERE/'domain_monitor_v18.uc').read_text() + '\nfunction cmd_latencyrun(){return cmd_domainrun();}\n' + s[b:]
    s = once(s, "else if (cmd == 'live') rc = cmd_live();", "else if (cmd == 'live') rc = cmd_domainlive();")
    a = s.index('/* ---------- 网络质量速测')
    b = s.index("let cmd = ARGV[0]", a)
    block = (HERE / 'netq_retired.uc').read_text()
    # netq functions depend on loadcfg/readpid, dispatch depends on cmd_netqrun.
    s = s[:a] + s[b:]
    s = once(s, 'const ENGINE_LOCK =', block + '\nconst ENGINE_LOCK =')
    s = once(s, "if (kind == 'latencyrun' || trim(readfile(ENGINE_LOCK + '/kind') || '') != 'latencyrun') return false;",
             "if (kind == 'latencyrun' || kind == 'netqrun' || index(['latencyrun','netqrun'], trim(readfile(ENGINE_LOCK + '/kind') || '')) < 0) return false;")
    s = s.replace("if (kind != 'latencyrun')", "if (kind != 'latencyrun' && kind != 'netqrun')")
    s = once(s, 'else rc = cmd_latencyrun();', "else if (kind == 'netqrun') rc = cmd_netqrun();\n\t\telse rc = cmd_latencyrun();")
    s = once(s, "print('检测异常：' + e + '\\n'); live_finish(1);", "print('检测异常：' + e + '\\n'); if (kind == 'latencyrun') { let j=domain_read(); j.running=false; j.notice='监测异常，保留原样本时间：'+e; domain_write(j); } else if (kind != 'netqrun') live_finish(1); unlink(NETQ_PID);")
    s = once(s, "else if (cmd == 'netqrun') rc = cmd_netqrun();", "else if (cmd == 'netqrun') rc = engine_dispatch('netqrun');")
    a=s.index('function cmd_latencybg()')
    b=s.index('\nlet cmd = ARGV[0]',a)
    s=s[:a]+'''function cmd_latencybg() {
        mkdirs();
        if(pidalive(readpid())) { print('优选运行中，域名监测暂停，不复用扫描样本\\n');return 0; }
        system(sq(SELF)+' latencyrun >/dev/null 2>&1 &');
        print('已请求优选域名 DNS 在用 IP × 实际 SNI trace 监测，60 秒限频\\n');return 0;
    }
'''+s[b:]
    return s


def patch_ui(s):
    s = s.replace(OLD, VERSION)
    a = s.index('function siteCard(r) {')
    b = s.index('function exitCard(', a)
    s = s[:a] + (HERE / 'v18_ui_helpers.js').read_text() + (HERE / 'v18_navigation.js').read_text() + s[b:]
    s = once(s, 'capsBox.replaceChildren.apply(capsBox, nodes);', "nodes.push(capOf('green','探针：零自建 Worker / KV','仅指本插件探针，不代表 Workers 代理、外部订阅或账户总用量为零'));\n            replaceStable(capsBox,nodes);")
    s = once(s, 'ovBox.replaceChildren.apply(ovBox, cards.map(function (c, i) { return mkCard(i, c[0], c[1], c[2], c[3]); }));', 'overviewCompact(ovBox,cards.map(function(c,i){return mkCard(i,c[0],c[1],c[2],c[3]);}));')
    s = once(s, 'var picked = pool.filter(function (q) { return q.selected === true; }).length || pool.filter(isUsed).length;', "var picked = Number((j||{}).speed_schema)>=2 || pool.some(function(q){return typeof q.selected==='boolean';}) ? pool.filter(function(q){return q.selected===true;}).length : '旧版未区分';")
    s = s.replace('存活 IP 数 · 在用 ', '历史候选 · DNS 快照在用 ')
    s = once(s, "cloudflare: ['CF', '#f48120']", "googlevideo: ['GV','#465acb'], cloudflare: ['CF', '#f48120']")
    s = once(s, "box.addEventListener('toggle', function () { CFUI.sections[key] = box.open; saveUI(); });", "box.addEventListener('toggle', function () { CFUI.sections[key] = box.open; saveUI(); });\n\tdecorateFold(box);")
    s = once(s, 'last = d; });', 'last = d; decorateFold(d); });')
    s = once(s, "return E('div', { 'class': 'cfip-page' }, [panel, mapEl]);", "Array.prototype.forEach.call(panel.querySelectorAll('details'),decorateFold);\n\t\t\treturn E('div', { 'class': 'cfip-page' }, [panel, mapEl]);")
    s = once(s, 'var notify = function (msg, type) {', (HERE / 'v18_feedback.js').read_text().strip() + '\n\t\tvar notify = function (msg, type) {')
    # Keep result messages beside buttons; no global/page-top notification needed.
    a = s.index('var notify = function (msg, type) {')
    b = s.index('\n\t\tvar buildPicker', a)
    s = s[:a] + '''var notify = function (msg,type) { return localNotice(E('p',{},msg),type); };
        var run = function(args,msg) {
            localNotice(E('p',{},'正在执行，请稍候…'));
            return requestWithTimeout(fs.exec('/usr/bin/cfip',args),12000).then(function(r){
                var text=((r&&r.stdout)||'')+((r&&r.stderr)||'');
                notify((r&&r.code ? '执行未成功：' : '') + (text.trim()||msg||'已执行'),r&&r.code?'warning':'info');
                return refreshNow();
            },function(e){notify('执行失败：'+e,'danger');});
        };
''' + s[b:]
    a = s.index('var buildPicker')
    s = s[:a] + s[a:].replace('ui.addNotification(null, ', 'localNotice(')
    s = once(s, "E('details', { 'open': '', 'class': 'cfip-sec' }, [E('summary', {}, '运行结果", "actionFeedback,\n\t\t\tE('details', { 'open': '', 'class': 'cfip-sec' }, [E('summary', {}, '运行结果")
    s = once(s, '\t\t\tdrawAgo();', '\t\t\tpaintActionState();\n\t\t\tdrawAgo();')
    # Enforce zero-custom-Worker in UI as well: preserve old options read-only.
    s = once(s, '\t\treturn m.render().then(function (mapEl) {', '''        (s.children||[]).forEach(function(option){
            if (['ws_mode','ws_path','probe_path','dl_url'].indexOf(option.option)>=0) {
                option.readonly=true;
                option.description='本版固定零自建 Worker/KV：此旧配置保留但不执行；WS 关闭，自有探针和自定义下载地址禁用，测速使用官方公共端点。';
            }
        });
\t\treturn m.render().then(function (mapEl) {''')
    s = s.replace('已完成 · ', '本批结束 · ')
    s = s.replace('CN 国内直连', 'CN 国内站点（系统路由；未指定代理）')
    s = s.replace('国内直连 IPv4', '系统出口 IPv4').replace('国内直连 IPv6', '系统出口 IPv6')
    s = once(s, "var nqAuto = E('input'", "var nqProxy = E('input', {'type':'checkbox','change':function(){CFUI.netqProxy=nqProxy.checked;saveUI();}});\n        nqProxy.checked=CFUI.netqProxy===true;\n        var nqAuto = E('input'")
    s = once(s, "if (savedUI.netqAuto === false) CFUI.netqAuto = false;", "if (savedUI.netqAuto === false) CFUI.netqAuto = false;\n\tif (savedUI.netqProxy === true) CFUI.netqProxy = true;")
    s = once(s, "E('label', { 'class': 'cfip-auto' }, [nqAuto,", "E('label', {'class':'cfip-auto'}, [nqProxy,' 海外经 HomeProxy（默认关闭）']), E('label', { 'class': 'cfip-auto' }, [nqAuto,")
    s = s.replace("grp('🌍 国外（经代理 · 127.0.0.1:' + (nq.proxy_port || 5330) + '）',", "grp(nq.via_proxy ? '🌍 海外公共 204（显式代理 · 127.0.0.1:' + (nq.proxy_port || 5330) + '）' : '🌍 海外公共 204（系统路由；未指定代理）',")
    s = s.replace('if (nq.proxy && !nq.proxy_ok)', 'if (nq.via_proxy && nq.proxy && !nq.proxy_ok)')
    s = s.replace("exitCard('🌍', '代理出口', ex.proxy, '未取到')", "exitCard('🌍', '显式代理出口', ex.proxy, nq.via_proxy?'未取到':'未开启显式代理检测')")
    s = s.replace('经本机代理的 4 个国外站点全部超时', '经本机代理的 4 个公共端点均未达到预期响应（不一定全部超时）')
    s = s.replace('每个站点连测 4 次取中位数，失败比例显示为丢包；只发小请求，不下载、不写 DNS。国内站点走路由器本机直连，国外站点经 HomeProxy 本地端口，反映的是这台路由器的出口体验。优选运行期间自动延迟暂停。',
        '海外分别 GET YouTube、Googlevideo、Gstatic、Cloudflare 公共 generate_204，必须返回 204 且无正文才成功；不互相替代。国内保留原站点 GET 200 检测，明确不是 204。每站 2 次取中位数，失败比例是请求失败率，不是 ICMP 丢包；延迟为完整请求耗时（含 DNS/TCP/TLS）。每 60 秒至多一批、最多 4 站并发，优选/轮测时暂停。检测时间超过 3 分钟标历史；HTTP 不符和连接失败不判为在线。')
    s = once(s, '\t\tpaintNetq();\n\t\tvar stBox', "\t\tnetqBox.appendChild(E('p',{'class':'cfip-note'},'额度说明：本版不调用你自建的 Worker/Pages 探针，不读写 KV，禁止自定义测速地址与 WS 增强；公共 204/官方测速不使用你的 Worker/KV 凭证。DNS API 与下载字节不是 Workers 请求数；自定义外部订阅若指向你自己的 Worker，也会产生相应请求，请勿用于零额度路径。显式 HomeProxy 检测默认关闭，需主动勾选；系统路由也可能被透明代理接管，不能仅凭未指定代理就保证直连。若 HomeProxy 节点本身是 Workers/Pages 代理，经它传输的检测仍会消耗该代理额度，公共 204 不能让代理免计费。这里没有账户用量接口，不显示虚构的今日用量或剩余额度。'));\n\t\tpaintNetq();\n\t\tvar stBox")
    s = once(s, "var running = !!(nq.running || nqPending);", "var running = !!(nq.running || nqPending);\n            var signature=JSON.stringify(nq.direct||[])+JSON.stringify(nq.proxy||[])+JSON.stringify(nq.exit||{})+'|'+!!nq.ts+'|'+!!nq.proxy_ok+'|'+nq.proxy_port+'|'+!!nq.busy+'|'+!!nq.via_proxy+'|'+((routerNow()-(nq.ts||0))>540);")
    s = once(s, '\t\t\tvar kids = [];', "\t\t\tif (nqBody.__signature===signature) return;\n            nqBody.__signature=signature;\n\t\t\tvar kids = [];")
    # One persistent disclosure below the cards: timestamps, URLs, transport errors.
    s = once(s, "var nqBody = E('div', {});", "var nqBody = E('div', {});\n        var nqDetailBody=E('div',{});var nqDetail=E('details',{'class':'cfip-netq-details'},[E('summary',{},'检测详情 · 时间 / HTTP / 地址'),nqDetailBody]);decorateFold(nqDetail);")
    s = once(s, 'nqBar, nqBody,', 'nqBar, nqBody, nqDetail,')
    s = once(s, 'nqBody.replaceChildren.apply(nqBody, kids);', 'nqBody.replaceChildren.apply(nqBody, kids);\n            replaceStable(nqDetailBody,[netqDetails((nq.direct||[]).concat(nq.proxy||[]))]);')
    s = once(s, "\t\tpaintNetq();\n\t\tvar stBox", "\t\tvar nqHelp=E('details',{'class':'cfip-netq-help'},[E('summary',{},'检测方法与额度边界')]);\n        Array.prototype.slice.call(netqBox.children).filter(function(n){return n.matches('p.cfip-note');}).forEach(function(n){nqHelp.appendChild(n);});\n        netqBox.appendChild(nqHelp);decorateFold(nqHelp);\n        netqBox.insertBefore(E('p',{'class':'cfip-note cfip-netq-brief'},'HTTPS 请求耗时，非 ICMP ping；失败按真实 HTTP / 连接状态显示。零自建 Worker/KV 不代表 Worker 代理免计费。'),nqDetail);\n\t\tpaintNetq();\n\t\tvar stBox")
    s = once(s, "return E('div', { 'class': 'cfip-page' }, [panel, mapEl]);", "return categoryLayout(panel,mapEl,{crumb:crumb,feedback:actionFeedback,overview:ovBox,network:netqBox,result:resBox,live:liveBox,log:logBox,backend:stBox,caps:capsBox,countdown:cdBox});")
    # Do not swallow JSON/RPC errors: independent poll lanes keep old data.
    a = s.index('\t\tvar readNetq = function () {')
    b = s.index('\t\tvar requestNetq = function (manual) {', a)
    s = s[:a] + '''        var readNetq = function () {
            return requestWithTimeout(fs.exec('/usr/bin/cfip',['netq']),12000).then(function(r){
                var v=JSON.parse((r&&r.stdout)||'{}');
                if(!v || typeof v!=='object' || Array.isArray(v)) throw Error('检测格式异常');
                nq=v;
                if(nq.now) {NOWS.now=Number(nq.now);NOWS.at=Date.now();}
                if(nqPending && ((!nq.running && nq.ts && nq.ts>=nqReqAt-1) || Date.now()-nqTick>25000)) nqPending=false;
                paintNetq(); return v;
            });
        };
''' + s[b:]
    a = s.index('\t\tvar requestNetq = function (manual) {')
    b = s.index('\t\tvar netqBox', a)
    s = s[:a] + '''        var requestNetq = function (manual) {
            if(nqPending || nq.running || (nqTick && Date.now()-nqTick<60000)) return Promise.resolve();
            nqPending=true;nqReqAt=routerNow();nqTick=Date.now();paintNetq();
            return requestWithTimeout(fs.exec('/usr/bin/cfip',['netqbg',nqProxy.checked?'proxy':'system']),12000).then(function(){return readNetq();}).catch(function(){nqPending=false;paintNetq();nqNote.textContent='检测读取失败，原样本保留，下轮重试';});
        };
''' + s[b:]
    s = s.replace("!ST.start && !nq.running && !nqPending", "!ST.start && !liveData.running && !nq.running && !nqPending")
    s = once(s, "} else failed.push('延迟观测');", "} else failed.push('延迟观测');\n                if(!items[4].ok) failed.push('网络质量');")
    # The previous full stylesheet remains intact; append only the requested fixes.
    a = s.index("\t\t\tE('style', {}, ", s.index('var panel ='))
    b = s.index('\n', a)
    style = s[a:b]
    css = json.loads(style[style.index('"'):style.rindex('"')+1])
    css += '\n' + (HERE / 'v18_fixes.css').read_text()
    s = s[:a] + "\t\t\tE('style', {}, " + json.dumps(css, ensure_ascii=False) + '),' + s[b:]
    return s


def patch_monitor_ui(s):
    a=s.index('var paintNetq = function () {')
    b=s.index('var readNetq = function () {',a)
    s=s[:a]+'''var paintNetq = function () {
            var running=!!(nq.running||nqPending), now=routerNow();
            nqBar.className='cfip-bar'+(running?' run':'');
            nqNote.textContent=running?'本批检测中…':nq.ts?'轮询一批完成 · '+ago(nq.ts):'尚未检测';
            var lists=[nq.direct||[],nq.proxy||[]];
            var signature=JSON.stringify([lists,nq.notice,nq.rc,nq.current_node,nq.summary,CFUI.siteSelected,lists.map(function(a){return a.map(function(r){return !r.checked||now-r.checked>540;});})]);
            if(nqBody.__signature===signature)return;nqBody.__signature=signature;
            var node=nq.current_node||nq.node||{},kids=[];
            kids.push(E('div',{'class':'cfip-node-path'},[
                E('strong',{},node.ok?'海外当前节点：'+node.tag:'海外节点不可确认'),
                E('span',{},node.ok?'服务器 '+node.server+':'+(node.port||'—')+' · SNI '+node.sni:'原因：'+(node.reason||'等待读取 HomeProxy 本机 API')),
                E('small',{},node.history_delay?'核心已有延迟 '+node.history_delay+' ms · 核心时间 '+(node.history_time||'未提供')+'（非下方五站独立成绩；读取不新增外网检测）':'暂无核心已有延迟'),
                E('b',{},(nq.summary||{}).text||'尚无当前节点的主动检测样本')
            ]));
            lists.forEach(function(rows,i){
                var recent=rows.filter(function(r){return r.checked&&now-r.checked<=540;}),pass=recent.filter(function(r){return r.state==='pass'&&r.ms!=null;}),avg=pass.length?Math.round(pass.reduce(function(n,r){return n+Number(r.ms);},0)/pass.length):null;
                kids.push(E('div',{'class':'cfip-grp-h '+(i?'b':'g')},(i?'海外五站 · 经当前实际节点 · 近期有响应 ':'国内站点 · 标记直连 · 近期 HTTP 通过 ')+pass.length+'/'+rows.length+(avg==null?'':' · 成功样本均值 '+avg+' ms')));
                kids.push(E('div',{'class':'cfip-sites'},rows.map(siteCard)));
            });
            if(nq.notice)kids.push(E('p',{'class':'cfip-note'},nq.notice));
            if(!nq.ts)kids.push(E('p',{'class':'cfip-note'},'点击「轮询检测一批」；每批国内 2 站、海外 2 站，下一批轮换；180 秒限频。'));
            nqBody.replaceChildren.apply(nqBody,kids);
            replaceStable(nqDetailBody,[netqDetails(lists[0].concat(lists[1]))]);
        };
        ''' +s[b:]
    a=s.index('var netqBox =');b=s.index('var stBox',a)
    s=s[:a]+'''var nqHelp=E('details',{'class':'cfip-netq-help'},[E('summary',{},'检测口径与额度边界'),
            E('p',{'class':'cfip-note'},'国内走标记直连 GET 200；海外通过本机 Clash API 对当前具体节点调用 URLTest（不使用可能分流的 mixed 端口），轮询 YouTube、GitHub、Google、Claude、Cloudflare。YouTube/Google/Cloudflare 用公共 204 地址，GitHub/Claude 用各自 HTTPS 网址，不伪造 204 路径。延迟是核心 URLTest 的请求耗时，不是 ICMP ping；核心 API 未提供目标 HTTP 状态/正文，返回延迟只能说明有响应，不能确认 204 或网站业务正常（403/地区限制也可能有延迟）。每批国内 2 站+海外 2 站、每站 1 次、180 秒至多一批，五站完整轮询需 3 批；超过 540 秒标历史。'),
            E('p',{'class':'cfip-note'},'当前节点、服务器和 SNI 从运行配置及本机 API 读取，不按域名列表猜配对，不切节点、不改 HomeProxy 配置。API 失效/认证失败/无法确认节点时不退回直连；节点或配置切换后旧海外样本作废。单站失败不判整个节点失效；多站失败只标疑似异常。读取核心已有延迟不新增外网请求，但主动五站检测可能新增代理连接；若节点使用 Worker，可能增加 Worker 调用，KV 取决于节点代码，不能承诺零额度。不显示虚构余额。')]);decorateFold(nqHelp);
        var netqBox=E('section',{'class':'cfip-netq'},[
            E('div',{'class':'cfip-netq-h'},[E('h3',{'class':'cfip-heading'},'网络质量速测 · 当前节点连通性'),
                E('span',{'class':'cfip-nq-right'},[nqNote,E('button',{'type':'button','class':'cbi-button','click':function(){requestNetq(true);}},'轮询检测一批'),E('label',{'class':'cfip-auto'},[nqAuto,' 自动检测（180 秒，默认关闭）'])])]),
            nqBar,nqBody,E('p',{'class':'cfip-note cfip-netq-brief'},'国内直连；海外经 HomeProxy 当前节点。延迟响应 ≠ 网站业务正常；单站失败 ≠ 节点失效。圆点记录真实检测，不是 ICMP 丢包。'),nqDetail,nqHelp]);
        paintNetq();
        ''' +s[b:]
    a=s.index('/* Polling reads RAM only.');b=s.index('var syncBox',a)
    s=s[:a]+(HERE/'domain_view_v18.js').read_text()+'\n        '+s[b:]
    s=s.replace("['netqbg',nqProxy.checked?'proxy':'system']","['netqbg','system']")
    s=s.replace('Date.now() - liveRequestAt >= 30000','Date.now() - liveRequestAt >= 60000')
    s=s.replace('network:netqBox,result:resBox','network:netqBox,domain:domainOverview,result:resBox')

    s=s.replace('本版固定零自建 Worker/KV：此旧配置保留但不执行；WS 关闭，自有探针和自定义下载地址禁用，测速使用官方公共端点。','旧值保留但不执行：WS、自建探针和自定义下载禁用；保留实际节点 SNI/Host 的 TLS + /cdn-cgi/trace 严格校验，不验证 WS/代理业务。')
    s=s.replace("'历史候选 · DNS 快照在用 '","'历史候选 · 非在线数 · 快照在用 '")
    s=s.replace('Date.now()-nqTick<60000','Date.now()-nqTick<180000').replace('Number(nq.ts) || 0) >= 60','Number(nq.ts) || 0) >= 180')
    s=s.replace('nqAuto.checked = CFUI.netqAuto !== false;', 'nqAuto.checked=false;CFUI.netqAuto=false;')
    s=s.replace("var nqNote = E('span'", "var nqAction=E('div',{'class':'cfip-note','role':'status'});\n        var nqNote = E('span'")
    s=s.replace('nqBar,nqBody,E(', 'nqBar,nqAction,nqBody,E(')
    a=s.index('var requestNetq = function (manual) {');b=s.index('var nqHelp=',a)
    s=s[:a]+'''var requestNetq=function(manual){
            if(ST.start){nqAction.textContent='优选运行中，附加网络检测暂停。';return Promise.resolve();}
            if(nqPending||nq.running){if(manual)nqAction.textContent='本批正在检测，请等待结果。';return Promise.resolve();}
            if(nqTick&&Date.now()-nqTick<180000){if(manual)nqAction.textContent='180 秒限频，还需 '+Math.ceil((180000-(Date.now()-nqTick))/1000)+' 秒；不会重复发请求。';return Promise.resolve();}
            nqPending=true;nqReqAt=routerNow();nqTick=Date.now();nqAction.textContent='正在请求当前节点检测，可能新增代理连接/请求…';paintNetq();
            return requestWithTimeout(fs.exec('/usr/bin/cfip',['netqbg']),12000).then(function(r){
                nqAction.textContent=((r&&r.stdout)||'已请求检测').trim();
                if(r&&r.code||/180 秒内|优选运行中/.test(nqAction.textContent))nqPending=false;
                return readNetq();
            }).catch(function(){nqPending=false;paintNetq();nqAction.textContent='请求或读取失败，保留旧样本；不回退直连。';});
        };
        '''+s[b:]
    a=s.index("var nqProxy = E('input'");b=s.index("var nqAuto = E('input'",a)
    s=s[:a]+s[b:]
    return s


def selection_only_ui(s):
    """No hidden network panel, passive API reads or automatic probes in CF IP."""
    a=s.index('var nq = {}, nqPending');b=s.index('var stBox',a)
    s=s[:a]+s[b:]
    s=s.replace('network:netqBox,','')
    s=s.replace('\n\t\t\tnetqBox,','')
    s=s.replace("function () { return fs.exec('/usr/bin/cfip', ['live']); },\n\t\t\t\tfunction () { return readNetq(); }", "function () { return fs.exec('/usr/bin/cfip', ['live']); }")
    s='\n'.join(line for line in s.split('\n') if "items[4].ok" not in line and 'CFUI.netqAuto !== false &&' not in line)
    s=s.replace('panes.overview.append(mainActions,parts.feedback,parts.overview,parts.domain,parts.network);','panes.overview.append(mainActions,parts.feedback,parts.overview,parts.domain);')
    assert 'readNetq()' not in s and 'requestNetq(' not in s and 'netqBox' not in s
    return s


def build():
    source=BASE.read_text()
    pattern=r"^cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n"
    match=re.search(pattern,source,re.M|re.S)
    output=io.BytesIO();count=0
    with tarfile.open(fileobj=io.BytesIO(base64.b64decode(match[1])),mode='r:gz') as src, tarfile.open(fileobj=output,mode='w') as dst:
        for m in src:
            name=m.name.removeprefix('./')
            if name.startswith('/') or '..' in Path(name).parts: raise ValueError('unsafe path')
            m.name=name
            if m.isfile():
                if name in ('usr/bin/mcis','usr/bin/cfip-probe'): raise ValueError('scanner must not be shipped')
                data=src.extractfile(m).read()
                if name=='usr/bin/cfip':data=patch_backend(data.decode()).encode()
                if name=='www/luci-static/resources/view/cfip/main.js':data=selection_only_ui(patch_monitor_ui(patch_ui(data.decode()))).encode()
                m.size=len(data);count+=1;dst.addfile(m,io.BytesIO(data))
            else:dst.addfile(m)
    encoded=base64.b64encode(gzip.compress(output.getvalue(),mtime=0)).decode()
    blob='\n'.join(encoded[i:i+76] for i in range(0,len(encoded),76))
    text=source[:match.start()]+"cat > /tmp/cfip.b64 <<'CFIP_B64_EOF'\n"+blob+'\nCFIP_B64_EOF\n'+source[match.end():]
    text=text.replace('国内直连 / 国外经代理 / 出口地址，自动延迟', 'CF IP 优选 / 稳态吞吐终测 / DNS 写入 / 实际 SNI 校验（网络检测已移至 HomeProxy）').replace(OLD,VERSION).replace('CFIP_INSTALLED_VERSION="v11.18.0-', 'CFIP_INSTALLED_VERSION="v'+BASE_VERSION+'-')
    path=HERE/'cfip-install.sh';path.write_text(text);path.chmod(0o755)
    path.with_suffix('.sh.sha256').write_text(hashlib.sha256(path.read_bytes()).hexdigest()+'  '+path.name+'\n')
    with zipfile.ZipFile(HERE/ARCHIVE_NAME,'w',zipfile.ZIP_DEFLATED) as z:
        info=zipfile.ZipInfo('cfip-install.sh',date_time=ZIP_DATE);info.compress_type=zipfile.ZIP_DEFLATED;info.external_attr=0o100755<<16
        z.writestr(info,path.read_bytes())
    data=(HERE/ARCHIVE_NAME).read_bytes();(HERE/'cfip-install-no-scanner.zip').write_bytes(data)
    (HERE/(ARCHIVE_NAME+'.sha256')).write_text(hashlib.sha256(data).hexdigest()+'  '+ARCHIVE_NAME+'\n')
    print(str(path)+': '+str(path.stat().st_size)+' bytes; '+str(count)+' payload files (attached v11.18.0 base)')
