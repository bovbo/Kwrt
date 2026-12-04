/* Offline DOM integration tests for the built LuCI module.
 * NODE_PATH=/path/to/node_modules node test_ui.js /path/to/extracted/main.js
 * Dependency: jsdom 26 (test-only, not shipped to the router).
 */
'use strict';
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');
const fsNode = require('node:fs');
const source = fsNode.readFileSync(process.argv[2], 'utf8');
const dom = new JSDOM('<!doctype html><html><body><aside id="test-sidebar"></aside><main class="main"><div class="container" id="maincontent" style="max-width:1280px"></div></main></body></html>', { url: 'https://router.invalid/' });
const { window } = dom;
const { document } = window;
window.scrollTo = () => {};
const intervals = [];
window.setInterval = fn => { intervals.push(fn); return intervals.length; };
window.clearInterval = () => {};
function E(tag, attrs, children) {
	const el = document.createElement(tag);
	for (const [name, value] of Object.entries(attrs || {})) {
		if (typeof value === 'function') el.addEventListener(name, value);
		else if (value !== false && value != null) el.setAttribute(name, value === true ? '' : String(value));
	}
	function append(value) {
		if (Array.isArray(value)) { el.appendChild(document.createTextNode(String(value))); }
		else if (value != null && value !== false) el.appendChild(value.nodeType ? value : document.createTextNode(String(value)));
	}
	(Array.isArray(children) ? children : [children]).forEach(append);
	return el;
}
class Option {
	constructor(name, tab) { this.option = name; this.tab = tab; }
	value() { return this; }
	depends() { return this; }
}
class Section {
	constructor() { this.children = []; }
	tab() {}
	taboption(tab, type, name) { const o = new Option(name, tab); this.children.push(o); return o; }
	option(type, name) { return this.taboption('basic', type, name); }
}
let renderWait;
class MapMock {
	constructor() { this.sections = []; }
	section() { const s = new Section(); this.sections.push(s); return s; }
	render() {
		return new Promise(resolve => { renderWait = () => {
			const map = E('div', {}), basic = E('div', { 'data-tab': 'basic' }), adv = E('div', { 'data-tab': 'adv' });
			// Tab header before the actual pane reproduced the old grouping bug.
			map.append(E('span', { 'data-tab': 'adv' }, '高级参数'), basic, adv);
			this.sections.forEach(s => s.children.forEach(o => (o.tab === 'adv' ? adv : basic).appendChild(E('div', { 'data-name': o.option }, o.option))));
			resolve(map);
		}; });
	}
}
const form = { Map: MapMock, NamedSection: Section, TypedSection: Section, Value: Option, Flag: Option, ListValue: Option, DynamicList: Option };
const callbacks = [];
const poll = { add(fn) { callbacks.push(fn); }, remove() {} };
let netqFixture={schema:4,current_node:{ok:true,tag:"Current test node",server:"chosen.invalid",sni:"node.invalid",history_delay:88,history_time:"2026-12-04T00:00:00Z"},summary:{state:"responding",text:"当前节点有站点响应"},ts:1000,now:1000,proxy_port:5330,proxy_ok:true,exit:{direct4:{ip:'192.0.2.10'}},direct:[
 {id:'baidu',name:'百度',ms:187,state:'pass',loss:0,n:2,checked:1000,url:'https://www.baidu.com/',reason:'GET 200'}],proxy:[
 {id:'youtube',name:'YouTube',via:'homeproxy-current',node:'Current test node',history:[{state:'pass',ms:80,checked:1000},{state:'failed',ms:null,checked:1000}],ms:80,state:'pass',loss:0,n:2,checked:1000,url:'https://www.youtube.com/generate_204'},
 {id:'github',name:'GitHub',ms:140,state:'pass',via:'homeproxy-current',loss:0,n:1,checked:1000,url:'https://github.com/'},
 {id:'claude',name:'Claude',ms:null,state:'failed',loss:100,n:1,checked:1000,url:'https://claude.ai/'},
 {id:'google',name:'Gstatic 204',ms:null,state:'timeout',loss:100,n:2,checked:1000},
 {id:'cloudflare',name:'Cloudflare 204',ms:532,state:'pass',loss:50,n:2,checked:1000}]};
let log = Array.from({ length: 600 }, (_, i) => 'log line ' + i).join('\n');
let jsonData, attemptData;
let rejectStatus = false, rejectReads = false, rejectLive = false, rejectNetq = false;
let netqCalls=0, startCalls=0, notifications=0;
let latencyCalls = 0, qualityCalls = 0, rejectQuality = false;
let qualityFixture = {updated:123, rows:[
 {id:'baidu',state:'pass',ms:187,checked:Date.now()/1000,reason:'首字节'},
 {id:'taobao',state:'timeout',ms:null,checked:Date.now()/1000,reason:'2 秒超时'},
 {id:'github',state:'http',ms:null,status:403,checked:Date.now()/1000,reason:'HTTP 403'},
 {id:'google',state:'pass',ms:532,checked:123,reason:'首字节'}]};
let liveFixture={policy:'sni-trace-v1',mode:'dns',now:1000,hosts:['node.invalid','second.invalid'],updated:1000,domains:[
 {name:'chosen.invalid',checked:1000,dns_ok:true,addresses:['192.0.2.99'],written:['192.0.2.99'],verified:['192.0.2.99'],reason:'实时 DNS 与成功写入快照交集'},
 {name:'other.invalid',checked:1000,dns_ok:true,addresses:['2001:db8::1'],written:['2001:db8::1'],verified:['2001:db8::1']}],rows:[
 {ip:'192.0.2.99',fam:'v4',state:'pass',ms:42.5,checked:1000,host:'node.invalid'},
 {ip:'192.0.2.99',fam:'v4',state:'failed',ms:null,checked:1000,host:'second.invalid'},
 {ip:'2001:db8::1',fam:'v6',state:'pass',ms:53,checked:1000,host:'node.invalid'},
 {ip:'2001:db8::1',fam:'v6',state:'pass',ms:54,checked:1000,host:'second.invalid'}]};
let status = '@now=1000\n@start=900\n@enabled=1\n@hasjob=1\n@next=1200\n@sched=1';
const fs = {
	read(path) { if (rejectReads) return Promise.reject(Error('read unavailable')); return Promise.resolve(path.endsWith('last.json') ? JSON.stringify(jsonData) : path.endsWith('last_attempt.json') ? JSON.stringify(attemptData || {}) : log); },
	exec(path, args) {
		if (args[0] === 'netq') return rejectNetq ? Promise.reject(Error('offline netq')) : Promise.resolve({stdout:JSON.stringify(netqFixture)});
        if (args[0] === 'netqbg') {netqCalls++;return Promise.resolve({stdout:'已请求公共端点检测'});}
        if (args[0] === 'start') {startCalls++;return Promise.resolve({stdout:'已在后台启动',code:0});}
        if (args[0] === 'test') return Promise.resolve({stdout:'Token 检查桩：未访问网络',code:0});
		if (args[0] === 'quality') return rejectQuality ? Promise.reject(Error('quality unavailable')) : Promise.resolve({stdout:JSON.stringify(qualityFixture)});
		if (args[0] === 'qualitybg') { qualityCalls++; return Promise.resolve({stdout:'网络检测已请求'}); }
		if (args[0] === 'live') return rejectLive ? Promise.reject(Error('live unavailable')) : Promise.resolve({stdout:JSON.stringify(liveFixture)});
		if (args[0] === 'latencybg') { latencyCalls++; return Promise.resolve({stdout:'轮测已请求'}); }
		if (args[0] === 'status') return rejectStatus ? Promise.reject(new Error('offline status')) : Promise.resolve({ stdout: status });
		return Promise.resolve({ stdout: '0', code: 0 });
	}
};
const L = { resolveDefault(p, fallback) { return Promise.resolve(p).catch(() => fallback); } };
const ui = { addNotification() {notifications++;}, createHandlerFn(ctx, fn) { return fn.bind(ctx); }, hideModal() {} };
const api = new Function('view', 'form', 'fs', 'poll', 'ui', 'L', 'E', 'window', 'document', 'navigator', 'setTimeout', source.replace('return view.extend({', 'window.testRegionPicker = regionPicker; window.testSiteCard = siteCard;\nreturn view.extend({'))(
	{ extend(v) { return v; } }, form, fs, poll, ui, L, E, window, document, window.navigator, window.setTimeout.bind(window));
function fixture() {
	const ips = Array.from({ length: 24 }, (_, i) => ({ ip: '192.0.2.' + (i + 1), fam: 'v4', score: 90 - i,
		mbps: 168, mcis_mbps: 48, speed_source: i < 12 ? 'curl-steady' : 'mcis', ms: 50, used: i < 9, selected: i < 3,
		steady: i < 12 ? { seconds: 2.1, requested: 8, connections: 8, short_window: true } : null }));
	return { time: 'test run', ver: 'test-ui2', sec: 100, ok: true, pool: ips, dns: ips.slice(0, 12).map((p, i) => ({ name: 'unit' + i + '.invalid', acct: 'test', v4: [p.ip], v6: [], kept: i > 4 })),
		run_history: Array.from({ length: 12 }, (_, i) => ({ time: 'history' + i })), network_profile: { netmem: Array.from({ length: 18 }, (_, i) => ({ prefix: '192.0.' + i + '.0/24', fam: 'v4', ms: 80 })) },
		seg: { off: ips.map(p => ({ ...p, state: 'dns' })) }, seg_now: 'off', backup: [], quota: {} };
}
function tableRows(key) { return document.querySelector('[data-table="' + key + '"] table').rows.length - 1; }
function button(text, within = document) { return [...within.querySelectorAll('button')].find(b => b.textContent === text); }
async function main() {
    jsonData=fixture();
    const pending=api.render([JSON.stringify(jsonData),log,{stdout:status}]);
    intervals[0]();renderWait();const panel=await pending;
    document.getElementById('maincontent').appendChild(panel);intervals[0]();
    await callbacks[0]();
    assert(!document.body.textContent.includes('[object HTML'));
    assert(!document.body.textContent.includes('[object Object]'));
    const site=id=>document.querySelector('[data-site="'+id+'"]');
    assert(site('youtube').textContent.includes('80'));assert(site('youtube').querySelector('b'));
    assert(site('baidu').textContent.includes('187'));
    assert(site('github').textContent.includes('140'));assert(site('claude').textContent.includes('本站未响应'));
    assert(site('google').textContent.includes('超时'));
    assert(site('cloudflare').textContent.includes('失败 50%'));
    assert(!document.querySelector('.cfip-netq').textContent.includes('显示为丢包'));
    assert(document.querySelector('.cfip-netq').textContent.includes('禁止')===false);
    assert(document.querySelector('.cfip-netq').textContent.includes('不退回直连'));
    assert.equal(netqCalls,0); // active detection defaults off
    assert(panel.querySelector('.cfip-node-path').textContent.includes('Current test node'));
    assert(panel.querySelector('.cfip-node-path').textContent.includes('核心已有延迟 88 ms'));
    assert(site('youtube').textContent.includes('有响应'));
    assert.equal(panel.querySelectorAll('.cfip-netq input[type=checkbox]').length,1); // only auto, no proxy
    assert(panel.querySelector('.cfip-netq').textContent.includes('网络质量速测 · 当前节点连通性'));
    const unit=window.testSiteCard({id:'youtube',name:'YT',ms:123,state:'pass',loss:50,n:2,checked:1000});
    assert.equal(unit.querySelector('b').textContent,'123');assert(unit.querySelector('i').textContent.includes('ms'));
    assert(!unit.textContent.includes('[object'));
    const unknown=window.testSiteCard({id:'x',name:'Unknown',ms:null,state:'unknown',n:0});
    assert(unknown.textContent.includes('未返回'));assert(!unknown.textContent.includes('超时'));
    // Actual categories hide inactive content without destroying forms or data.
    const tabs=[...panel.querySelectorAll('.cfip-category-nav [role=tab]')];assert.equal(tabs.length,7);
    const pane=k=>panel.querySelector('#cfip-pane-'+k);
    assert(!pane('overview').hidden);assert(pane('overview').contains(button('立即优选')));assert(pane('overview').contains(button('停止')));assert(pane('overview').contains(button('检测优选域名')));assert(pane('settings').hidden);assert(pane('logs').hidden);
    assert.equal(pane('overview').querySelectorAll('.cfip-cards')[0].children.length,8);
    assert(!site('baidu').querySelector('.cfip-site-meta'));assert(!site('baidu').textContent.includes('https://'));
    const detail=panel.querySelector('.cfip-netq-details');assert(!detail.open);assert(detail.textContent.includes('https://www.baidu.com/'));
    detail.open=true;detail.dispatchEvent(new window.Event('toggle'));await callbacks[0]();assert(detail.open);
    netqFixture.direct[0].ms=188;await callbacks[0]();assert(detail.open);assert(site('baidu').textContent.includes('188'));
    netqFixture.direct[0].ms=187;await callbacks[0]();
    const map=panel.querySelector('.cfip-form-v2');const draft=E('input',{type:'text'});draft.value='unsaved test value';map.appendChild(draft);
    tabs[3].click();assert(!pane('settings').hidden);assert(pane('overview').hidden);assert(pane('settings').contains(map));
    tabs[3].dispatchEvent(new window.KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}));
    assert(!pane('tools').hidden);assert(pane('tools').contains(panel.querySelector('.cfip-action-feedback')));
    tabs[0].click();assert(!pane('overview').hidden);assert(pane('overview').contains(panel.querySelector('.cfip-action-feedback')));
    assert.strictEqual(map,panel.querySelector('.cfip-form-v2'));assert.equal(draft.value,'unsaved test value');
    draft.dispatchEvent(new window.Event('invalid',{bubbles:false}));assert(!pane('settings').hidden);
    assert(panel.querySelector('.cfip-crumb .p.b').textContent.includes('参数设置'));draft.remove();tabs[0].click();
    // IP/SNI pairs are never combined into a false all-host pass.
    const domain=name=>panel.querySelector('[data-domain="'+name+'"]');
    assert(domain('chosen.invalid').textContent.includes('近期全部 SNI 通过的 IP  0'));
    assert(domain('other.invalid').textContent.includes('近期全部 SNI 通过的 IP  1'));
    assert(!panel.querySelector('.cfip-domain-focus .cfip-domain-ip').classList.contains('pass'));
    domain('other.invalid').click();assert(domain('other.invalid').classList.contains('selected'));
    assert.equal(domain('other.invalid').getAttribute('aria-pressed'),'true');
    assert(panel.querySelector('.cfip-domain-focus .cfip-domain-ip').classList.contains('pass'));
    site('youtube').click();assert(site('youtube').classList.contains('selected'));assert.equal(site('youtube').getAttribute('aria-pressed'),'true');
    assert.equal(site('youtube').querySelectorAll('.cfip-sample-dot').length,8);
    assert.equal(site('youtube').querySelectorAll('.cfip-sample-dot.empty').length,6); // two real outcomes, no invented samples
    const monitorChanges=[];const monitorWatch=new window.MutationObserver(r=>monitorChanges.push(...r));
    monitorWatch.observe(panel.querySelector('.cfip-domain-grid'),{childList:true,subtree:true,characterData:true});
    await callbacks[0]();await callbacks[0]();assert.equal(monitorChanges.length,0);monitorWatch.disconnect();
    liveFixture.rows[3].checked=1;await callbacks[0]();assert(!panel.querySelector('.cfip-domain-focus .cfip-domain-ip').classList.contains('pass'));
    liveFixture.rows[3].checked=1000;await callbacks[0]();
    // All collapsible sections, including advanced groups and dynamic tables.
    const details=[...panel.querySelectorAll('details')];assert(details.length>8);
    for(const d of details) {
        const sum=d.querySelector('summary');assert(sum.querySelector('.cfip-fold-arrow'));assert(sum.querySelector('.cfip-fold-hint'));
        assert.equal(sum.getAttribute('aria-expanded'),String(d.open));
    }
    const fold=panel.querySelector('[data-section="results"]');
    fold.open=false;fold.dispatchEvent(new window.Event('toggle'));
    assert(fold.querySelector('.cfip-fold-hint').textContent.includes('展开'));
    assert.equal(fold.querySelector('.cfip-fold-arrow').textContent,'▶');
    fold.open=true;fold.dispatchEvent(new window.Event('toggle'));
    assert(fold.querySelector('.cfip-fold-hint').textContent.includes('收起'));
    // Preserve per-list pagination and folding on new result data.
    assert.equal(tableRows('dns'),5);
    const size=panel.querySelector('[data-table="dns"] select');size.value='10';size.dispatchEvent(new window.Event('change'));
    assert.equal(tableRows('dns'),10);
    jsonData.time='new result';await callbacks[0]();assert.equal(tableRows('dns'),10);
    assert(panel.querySelector('[data-section="results"] summary .cfip-fold-arrow'));
    // Network card body does not redraw for identical samples, even if now changes.
    const netqBody=panel.querySelector('.cfip-netq .cfip-sites').parentNode;
    let changes=[];const watcher=new window.MutationObserver(r=>changes.push(...r));
    watcher.observe(netqBody,{childList:true,subtree:true,characterData:true});
    await callbacks[0]();await callbacks[0]();assert.equal(changes.length,0);watcher.disconnect();
    let overviewChanges=[];const overviewWatcher=new window.MutationObserver(r=>overviewChanges.push(...r));
    overviewWatcher.observe(panel.querySelector('.cfip-caps'),{childList:true,subtree:true,characterData:true});
    overviewWatcher.observe(panel.querySelector('.cfip-cards'),{childList:true,subtree:true,characterData:true});
    await callbacks[0]();await callbacks[0]();assert.equal(overviewChanges.length,0);overviewWatcher.disconnect();
    rejectNetq=true;await callbacks[0]();assert(!panel.querySelector('.cfip-sync').hidden);assert(site('youtube').textContent.includes('80'));
    rejectNetq=false;await callbacks[0]();assert(panel.querySelector('.cfip-sync').hidden);
    button('立即优选').click();await new Promise(r=>setImmediate(r));
    assert.equal(startCalls,1);assert(panel.querySelector('.cfip-action-feedback').textContent.includes('已在后台启动'));
    assert(panel.querySelector('.cfip-action-state').textContent.includes('优选运行中'));assert.equal(notifications,0);
    tabs[4].click();button('测试 Token / Zone').click();await new Promise(r=>setImmediate(r));
    assert(panel.querySelector('.cfip-action-feedback').textContent.includes('Token 检查桩'));assert.equal(notifications,0);
    assert(pane('tools').contains(panel.querySelector('.cfip-action-feedback')));tabs[0].click();
    // Directly edit text / checkbox codes without losing custom regions.
    const regionInput=E('input',{type:'text'});regionInput.value='JP,ZZZ';const picker=window.testRegionPicker(regionInput);pane('settings').appendChild(picker);
    button('清空内置选择',picker).click();assert.equal(regionInput.value,'ZZZ');
    // Auto pause when hidden/scan busy; one request when idle and due.
    status='@now=1200\n@start=0\n@enabled=1';netqFixture.ts=1000;netqFixture.now=1200;
    Object.defineProperty(document,'hidden',{configurable:true,value:true});await callbacks[0]();assert.equal(netqCalls,0);
    Object.defineProperty(document,'hidden',{configurable:true,value:false});await callbacks[0]();assert.equal(netqCalls,0);
    const auto=panel.querySelector('.cfip-netq input[type=checkbox]');assert(!auto.checked);auto.checked=true;auto.dispatchEvent(new window.Event('change'));await new Promise(r=>setImmediate(r));assert.equal(netqCalls,1);
    await callbacks[0]();assert.equal(netqCalls,1);
    assert(!document.body.textContent.includes('[object HTML'));
    if(process.env.CFIP_PREVIEW) fsNode.writeFileSync(process.env.CFIP_PREVIEW,'<!doctype html>'+document.documentElement.outerHTML);
    panel.remove();assert(!document.getElementById('maincontent').matches(':has(.cfip-page)'));window.close();
    console.log('v18 LuCI one-level DOM: PASS (204 states, no object stringification, fold arrows, local action feedback, categories, keyboard, stable forms, compact details, paging, polling)');
}
main().catch(e=>{console.error(e);window.close();process.exitCode=1;});
