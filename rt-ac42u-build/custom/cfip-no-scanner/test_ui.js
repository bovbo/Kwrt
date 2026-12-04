/* Offline DOM integration tests for the built LuCI module.
 * NODE_PATH=/path/to/node_modules node test_ui.js /path/to/extracted/main.js
 * Dependency: jsdom 26 (test-only, not shipped to the router).
 */
'use strict';
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');
const fsNode = require('node:fs');
const source = fsNode.readFileSync(process.argv[2], 'utf8');
if (source.includes('var nq = {}, nqPending')) { require('./test_ui_v18.js'); } else {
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
		if (Array.isArray(value)) value.forEach(append);
		else if (value != null && value !== false) el.appendChild(value.nodeType ? value : document.createTextNode(String(value)));
	}
	append(children);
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
let log = Array.from({ length: 600 }, (_, i) => 'log line ' + i).join('\n');
let jsonData, attemptData;
let rejectStatus = false, rejectReads = false, rejectLive = false;
let latencyCalls = 0, qualityCalls = 0, rejectQuality = false;
let qualityFixture = {updated:123, rows:[
 {id:'baidu',state:'pass',ms:187,checked:Date.now()/1000,reason:'首字节'},
 {id:'taobao',state:'timeout',ms:null,checked:Date.now()/1000,reason:'2 秒超时'},
 {id:'github',state:'http',ms:null,status:403,checked:Date.now()/1000,reason:'HTTP 403'},
 {id:'google',state:'pass',ms:532,checked:123,reason:'首字节'}]};
let liveFixture = {mode:'monitor', started:123, updated:124, reported:2, passed:1, download_ok:0, host:'probe.invalid', rows:[
 {ip:'192.0.2.99',fam:'v4',state:'pass',ms:42.5,tcp_ms:10,tls_ms:21,colo:'HKG',checked:Date.now()/1000,host:'probe.invalid'},
 {ip:'2001:db8::1',fam:'v6',state:'unknown',ms:null,checked:123,reason:'未返回样本',host:'probe.invalid'}]};
let status = '@now=1000\n@start=900\n@enabled=1\n@hasjob=1\n@next=1200\n@sched=1';
const fs = {
	read(path) { if (rejectReads) return Promise.reject(Error('read unavailable')); return Promise.resolve(path.endsWith('last.json') ? JSON.stringify(jsonData) : path.endsWith('last_attempt.json') ? JSON.stringify(attemptData || {}) : log); },
	exec(path, args) {
		if (args[0] === 'quality') return rejectQuality ? Promise.reject(Error('quality unavailable')) : Promise.resolve({stdout:JSON.stringify(qualityFixture)});
		if (args[0] === 'qualitybg') { qualityCalls++; return Promise.resolve({stdout:'网络检测已请求'}); }
		if (args[0] === 'live') return rejectLive ? Promise.reject(Error('live unavailable')) : Promise.resolve({stdout:JSON.stringify(liveFixture)});
		if (args[0] === 'latencybg') { latencyCalls++; return Promise.resolve({stdout:'轮测已请求'}); }
		if (args[0] === 'status') return rejectStatus ? Promise.reject(new Error('offline status')) : Promise.resolve({ stdout: status });
		return Promise.resolve({ stdout: '0', code: 0 });
	}
};
const L = { resolveDefault(p, fallback) { return Promise.resolve(p).catch(() => fallback); } };
const ui = { addNotification() {}, createHandlerFn(ctx, fn) { return fn.bind(ctx); }, hideModal() {} };
const api = new Function('view', 'form', 'fs', 'poll', 'ui', 'L', 'E', 'window', 'document', 'navigator', source.replace('return view.extend({', 'window.testRegionPicker = regionPicker;\nreturn view.extend({'))(
	{ extend(v) { return v; } }, form, fs, poll, ui, L, E, window, document, window.navigator);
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
	jsonData = fixture();
	const initial = [JSON.stringify(jsonData), log, { stdout: status }];
	const pending = api.render(initial);
	// The countdown timer must survive async form rendering before attachment.
	intervals[0]();
	renderWait();
	const panel = await pending;
	document.getElementById('maincontent').appendChild(panel);
	intervals[0]();
	const notice = document.querySelector('.cfip-sync');
	assert(notice.hidden); assert.equal(notice.textContent, '');
	assert(document.querySelector('.cfip-page')); assert(!document.querySelector('.cfip-status-pill'));
	const css = fsNode.readFileSync(__dirname + '/ui_style.css', 'utf8');
	assert(css.includes('linear-gradient(')); assert(css.includes(':has(.cfip-page)'));
	assert(css.includes('@media (max-width: 700px)'));
	assert(css.includes('border: 1px solid var(--cfip-metric-line)'));
	assert(css.includes('.cfip-metric:nth-child(5n+2)'));
	assert.equal(window.getComputedStyle(document.querySelector('.cfip-status')).borderTopWidth, '1px');
	assert.equal(window.getComputedStyle(document.querySelector('.cfip-status')).borderRadius, '999px');
	assert(css.includes('.cbi-value-title')); assert(css.includes('.cfip-compact tr td')); assert(css.includes('.cfip-chip-pass'));
	assert.equal(document.querySelectorAll('.cfip-quality-card').length,8);
	assert.equal(window.getComputedStyle(document.getElementById('test-sidebar')).width, '');
	// Successful polling must not touch the notice or stable status text at all.
	let flashes = [], statusChanges = [];
	const watcher = new window.MutationObserver(records => flashes.push(...records));
	const statusWatcher = new window.MutationObserver(records => statusChanges.push(...records));
	watcher.observe(notice, {childList:true, subtree:true, attributes:true, characterData:true});
	statusWatcher.observe(document.querySelector('.cfip-status'), {childList:true, subtree:true, characterData:true});
	await callbacks[0](); await callbacks[0]();
	assert(notice.hidden); assert.equal(flashes.length, 0); assert.equal(statusChanges.length, 0);
	watcher.disconnect(); statusWatcher.disconnect();
    // Real observation semantics; no unsolicited probes and no redraw for identical samples.
    assert.equal(latencyCalls, 0);
    assert(document.querySelector('.cfip-live').textContent.includes('42.5'));
    assert(document.querySelector('.cfip-live').textContent.includes('未返回 / 未知'));
    assert(document.querySelector('.cfip-live').textContent.includes('历史样本'));
    let liveChanges=[];
    const liveWatcher=new window.MutationObserver(r=>liveChanges.push(...r));
    liveWatcher.observe(document.querySelector('.cfip-live'),{childList:true,subtree:true,characterData:true});
    await callbacks[0](); assert.equal(liveChanges.length,0); liveWatcher.disconnect();
    button('立即轮测在用 IP').click(); await Promise.resolve();
    button('立即轮测在用 IP').click(); await Promise.resolve(); assert.equal(latencyCalls,1);
    rejectLive=true; await callbacks[0]();
    assert(document.querySelector('.cfip-live').textContent.includes('42.5')); assert(!notice.hidden);
    rejectLive=false; await callbacks[0](); assert(notice.hidden);
    // Network quality is distinct from mcis, with real states, timestamp and no redraw.
    assert.equal(qualityCalls,0); // initial status says a scan is running
    assert(document.querySelector('[data-site="baidu"]').textContent.includes('187 ms'));
    assert(document.querySelector('[data-site="taobao"]').textContent.includes('超时'));
    assert(!document.querySelector('[data-site="taobao"]').textContent.includes('null ms'));
    assert(document.querySelector('[data-site="google"]').textContent.includes('历史样本'));
    assert(document.querySelector('[data-site="github"]').textContent.includes('HTTP 响应受限'));
    let qualityChanges=[];
    const qualityWatcher=new window.MutationObserver(r=>qualityChanges.push(...r));
    qualityWatcher.observe(document.querySelector('.cfip-quality-cards'),{childList:true,subtree:true,characterData:true});
    await callbacks[0](); assert.equal(qualityChanges.length,0); qualityWatcher.disconnect();
    button('立即检测网络质量').click(); await Promise.resolve();
    button('立即检测网络质量').click(); await Promise.resolve(); assert.equal(qualityCalls,1);
    rejectQuality=true; await callbacks[0](); assert(!notice.hidden);
    assert(document.querySelector('[data-site="baidu"]').textContent.includes('187 ms'));
    rejectQuality=false; await callbacks[0](); assert(notice.hidden);
    // Country/colo checkbox roundtrip, alias expansion, mixed state and custom codes.
    const regionInput=E('input',{type:'text'}); regionInput.value='JP,HKG,ZZZ';
    const picker=window.testRegionPicker(regionInput); panel.appendChild(picker);
    const label=(text)=>[...picker.querySelectorAll('label')].find(el=>el.textContent===text).querySelector('input');
    assert(label('日本 JP').checked); assert(label('中国香港 HK').checked);
    label('NRT').click(); assert(label('日本 JP').indeterminate); assert(!label('日本 JP').checked);
    assert(regionInput.value.includes('KIX')); assert(!regionInput.value.includes('NRT')); assert(regionInput.value.includes('ZZZ'));
    button('清空内置选择',picker).click(); assert.equal(regionInput.value,'ZZZ');
    button('全选内置机房',picker).click(); assert(regionInput.value.includes('ZZZ')); assert(label('美国 US').checked);
    regionInput.value='ASIA,XYZ'; regionInput.dispatchEvent(new window.Event('input'));
    assert(label('中国香港 HK').checked); assert(!label('美国 US').checked);
    button('清空内置选择',picker).click(); assert.equal(regionInput.value,'XYZ');

	assert(!button('全部展开')); assert(!button('全部收起'));
	assert.equal(document.querySelectorAll('[data-tab="basic"] .cfip-grp').length, 0);
	assert(document.querySelector('[data-tab="adv"] .cfip-grp [data-name="speed_connections"]'));
	assert.equal(tableRows('dns'), 5);
	assert.equal(tableRows('history'), 5);
	assert.equal(tableRows('memory'), 5);
	assert.equal(tableRows('results-used'), 5);
	assert(document.body.textContent.includes('curl 终测 MB/s'));
	assert(document.body.textContent.includes('mcis 初筛 / 缓存 MB/s'));
	assert(document.body.textContent.includes('短窗'));
	assert(document.body.textContent.includes('21.00'));
	assert(document.body.textContent.includes('6.00'));
	assert(log.split('\n').length > document.querySelector('pre[style*="max-height:24em"]').textContent.split('\n').length);
	// Independent per-section pagination, preserved over a live data redraw.
	const dnsSection = document.querySelector('[data-section="dns"]');
	dnsSection.open = true;
	dnsSection.dispatchEvent(new window.Event('toggle'));
	const choose = document.querySelector('[data-table="dns"] select');
	choose.value = '10'; choose.dispatchEvent(new window.Event('change'));
	assert.equal(tableRows('dns'), 10); assert.equal(tableRows('history'), 5);
	button('下一页', document.querySelector('[data-table="dns"]')).click();
	assert.equal(tableRows('dns'), 2);
	// One endpoint rejection must not stop logs or the next successful poll.
	rejectStatus = true; log += '\nNEW LIVE LINE';
	await callbacks[0]();
	assert(document.querySelector('pre[style*="max-height:24em"]').textContent.includes('NEW LIVE LINE'));
	assert(!document.querySelector('.cfip-sync').hidden);
	assert(document.querySelector('.cfip-sync').textContent.includes('下轮自动重试'));
	let repeatedErrors = [];
	const errorWatcher = new window.MutationObserver(records => repeatedErrors.push(...records));
	errorWatcher.observe(notice, {childList:true, subtree:true, attributes:true, characterData:true});
	await callbacks[0]();
	assert.equal(repeatedErrors.length, 0); errorWatcher.disconnect();
	rejectStatus = false; status = '@now=1100\n@start=0\n@enabled=1\n@hasjob=1\n@next=1200\n@sched=1';
	jsonData.time = 'completed without F5';
	await callbacks[0]();
	assert(document.body.textContent.includes('completed without F5'));
	assert(!document.body.textContent.includes('正在优选中，已运行'));
	assert.equal(tableRows('dns'), 2);
	assert(document.querySelector('[data-section="dns"]').open);
	assert(document.querySelector('.cfip-sync').hidden);
	assert.equal(document.querySelector('.cfip-sync').textContent, '');
	rejectReads = true; log = 'must not replace previous log';
	await callbacks[0]();
	assert(document.body.textContent.includes('completed without F5'));
	assert(document.querySelector('pre[style*="max-height:24em"]').textContent.includes('NEW LIVE LINE'));
	rejectReads = false;
	attemptData = Object.assign({}, jsonData, {ts: 900000, time: 'LATEST ATTEMPT', ok: false});
	await callbacks[0]();
	assert(document.body.textContent.includes('LATEST ATTEMPT'));
	assert(document.body.textContent.includes('最新尝试 · DNS 未全部确认'));
	attemptData = null;
	// Filters never turn an initial-screen-only result into a final speed.
	button('全部候选').click();
	const resultSize = document.querySelector('[data-table="results-all"] select');
	resultSize.value = '50'; resultSize.dispatchEvent(new window.Event('change'));
	assert.equal(tableRows('results-all'), 24);
	assert(document.body.textContent.includes('仅初筛 / 未终测'));
	// Regression: a rejected/hung task and an apply error both settle; no poll
	// callback is left rejected, which formerly could freeze the LuCI queue.
	const helperSource = fsNode.readFileSync(__dirname + '/ui_helpers.js', 'utf8');
	const helper = new Function('window', 'E', helperSource + '; return {resilientRefresh,requestWithTimeout};')(window, E);
	let reports = [];
	const entries = await helper.resilientRefresh([() => Promise.reject(Error('bad')), () => Promise.resolve('ok')], r => {
		assert.equal(r[0].ok, false); assert.equal(r[1].value, 'ok'); throw Error('render');
	}, s => reports.push(s));
	assert.equal(entries.length, 2); assert.equal(reports.length, 1);
	await assert.rejects(helper.requestWithTimeout(new Promise(() => {}), 5), /自动重试/);
    // Auto quality attempts only while visible, enabled, idle and due.
    const realNow=Date.now; let testNow=realNow()+61000; Date.now=()=>testNow;
    Object.defineProperty(document,'hidden',{configurable:true,value:true});
    await callbacks[0](); assert.equal(qualityCalls,1);
    Object.defineProperty(document,'hidden',{configurable:true,value:false});
    await callbacks[0](); await Promise.resolve(); assert.equal(qualityCalls,2);
    await callbacks[0](); assert.equal(qualityCalls,2);
    const autoQuality=document.querySelector('.cfip-quality input[type=checkbox]');
    assert(autoQuality.checked); autoQuality.checked=false; testNow+=61000;
    await callbacks[0](); assert.equal(qualityCalls,2);
    autoQuality.checked=true; liveFixture.running=true;
    await callbacks[0](); assert.equal(qualityCalls,2);
    liveFixture.running=false; qualityFixture.running=true;
    await callbacks[0](); assert.equal(qualityCalls,2);
    qualityFixture.running=false;
    await callbacks[0](); await Promise.resolve(); assert.equal(qualityCalls,3);
    Date.now=realNow;
	console.log('UI DOM integration: PASS (folds, per-section paging, state persistence, async mount, refresh recovery, speed provenance)');
	panel.remove();
	assert(!document.getElementById('maincontent').matches(':has(.cfip-page)'));
	window.close();
}
main().catch(e => { console.error(e); window.close(); process.exitCode = 1; });

}
