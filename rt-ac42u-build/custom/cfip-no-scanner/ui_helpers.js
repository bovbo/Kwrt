/* Compact result sections. UI state is separate from router configuration. */
var CFUI = { tables: {}, sections: {} };
try {
	var savedUI = JSON.parse(window.localStorage.getItem('cfip_ui_v2') || '{}');
	if (savedUI.tables) CFUI.tables = savedUI.tables;
	if (savedUI.sections) CFUI.sections = savedUI.sections;
	if ([50, 200, 500, 1000].indexOf(Number(savedUI.logLimit)) >= 0) CFUI.logLimit = Number(savedUI.logLimit);
} catch (e) {}
function saveUI() { try { window.localStorage.setItem('cfip_ui_v2', JSON.stringify(CFUI)); } catch (e) {} }
function uiButton(label, action, disabled) {
	return E('button', { 'type': 'button', 'class': 'cbi-button', 'disabled': !!disabled, 'click': function (ev) { ev.preventDefault(); action(); } }, label);
}
function foldSection(key, title, count, content, open) {
	var expanded = Object.prototype.hasOwnProperty.call(CFUI.sections, key) ? !!CFUI.sections[key] : !!open;
	var attrs = { 'class': 'cfip-fold', 'data-section': key };
	if (expanded) attrs.open = '';
	var box = E('details', attrs, [
		E('summary', {}, [E('span', {}, title), E('span', { 'class': 'cfip-count' }, String(count == null ? '' : count))]),
		E('div', { 'class': 'cfip-fold-body' }, content)
	]);
	box.addEventListener('toggle', function () { CFUI.sections[key] = box.open; saveUI(); });
	return box;
}
function pagedTable(key, heads, items, row, redraw, defaultSize) {
	var state = CFUI.tables[key] || { size: defaultSize || 5, page: 0 };
	if ([5, 10, 20, 50].indexOf(Number(state.size)) < 0) state.size = defaultSize || 5;
	state.size = Number(state.size);
	var pages = Math.max(1, Math.ceil(items.length / state.size));
	state.page = Math.max(0, Math.min(pages - 1, Number(state.page) || 0));
	CFUI.tables[key] = state;
	var start = state.page * state.size;
	var rows = [E('tr', {}, heads.map(function (h) { return E('th', { 'scope': 'col' }, h); }))];
	items.slice(start, start + state.size).forEach(function (item, i) { rows.push(E('tr', {}, row(item, start + i))); });
	if (!items.length) rows.push(E('tr', {}, E('td', { 'colspan': String(heads.length), 'class': 'cfip-empty' }, '暂无记录')));
	var select = E('select', { 'aria-label': titleForTable(key) + '每页条数', 'change': function () { state.size = Number(select.value); state.page = 0; saveUI(); redraw(); } },
		[5, 10, 20, 50].map(function (n) { var a = { value: String(n) }; if (n === state.size) a.selected = ''; return E('option', a, String(n) + ' 条 / 页'); }));
	return E('div', { 'class': 'cfip-paged', 'data-table': key }, [
		E('div', { 'class': 'cfip-table-tools' }, [
			E('span', {}, items.length ? (start + 1) + '–' + Math.min(start + state.size, items.length) + ' / 共 ' + items.length + ' 条' : '共 0 条'),
			select,
			uiButton('上一页', function () { state.page--; saveUI(); redraw(); }, !state.page),
			E('span', {}, (state.page + 1) + ' / ' + pages),
			uiButton('下一页', function () { state.page++; saveUI(); redraw(); }, state.page >= pages - 1)
		]),
		E('div', { 'class': 'cfip-table-scroll' }, E('table', { 'class': 'table cfip-tbl cfip-compact' }, rows))
	]);
}
function titleForTable(key) { return { dns: 'DNS 快照', history: '运行历史', network: '网络样本', memory: '网段记忆', results: 'IP 结果' }[key] || 'IP 列表'; }
function td(value, cls) { return E('td', { 'class': cls || '' }, value == null || value === '' ? '—' : value); }
function mbpsText(value) { return value == null || !isFinite(Number(value)) ? '—' : (Number(value) / 8).toFixed(2); }
function speedSource(p) {
	if (p.speed_skipped) return '纯延迟';
	if (p.speed_source === 'curl-steady') return 'curl 多连接终测';
	if (p.cached) return '历史缓存 / 初筛';
	return p.speed_source === 'mcis' ? 'mcis 初筛' : '旧版 / 来源未记录';
}
function resultState(p) {
	if (p.confirm_failed) return '重点确认失败 · 不入选';
	if (p.selected && p.used) return '本轮入选 · DNS 快照在用';
	if (p.selected) return '本轮入选 · 查看 DNS 写入结果';
	if (p.used) return 'DNS 快照在用 / 沿用';
	if (p.speed_source === 'curl-steady') return '终测通过 · 未入选';
	return '仅初筛 / 未终测';
}
function requestWithTimeout(promise, ms) {
	return new Promise(function (resolve, reject) {
		var timer = window.setTimeout(function () { reject(new Error('请求超过 ' + Math.round(ms / 1000) + ' 秒，下轮自动重试')); }, ms);
		Promise.resolve(promise).then(function (v) { window.clearTimeout(timer); resolve(v); }, function (e) { window.clearTimeout(timer); reject(e); });
	});
}
function resilientRefresh(tasks, apply, report) {
	/* One failed/hung endpoint must not freeze logs, status or future polls. */
	return Promise.all(tasks.map(function (task) {
		return requestWithTimeout(Promise.resolve().then(task), 12000).then(function (value) { return { ok: true, value: value }; }, function (error) { return { ok: false, error: error }; });
	})).then(function (results) {
		try { apply(results); } catch (e) { report('界面更新失败：' + e.message); }
		return results;
	}).catch(function (e) { report('刷新失败，将自动重试：' + e.message); return []; });
}
