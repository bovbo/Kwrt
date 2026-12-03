/* The catalog matches the backend's finite, static colo expansion exactly. */
var regionCatalog = __REGION_CATALOG__;
function regionPicker(node) {
	var wrap = E('div', { 'class': 'cfip-regions' }, [node]);
	var input = node.matches && node.matches('input') ? node : node.querySelector('input[type=text], input');
	if (!input) return wrap;
	var aliases = { ASIA: regionCatalog.asia }, known = {}, controls = [];
	regionCatalog.countries.forEach(function (country) {
		aliases[country.code] = country.colos;
		country.colos.forEach(function (c) { known[c] = true; });
	});
	function codes() {
		var out = [];
		String(input.value || '').toUpperCase().split(/[^A-Z0-9]+/).filter(Boolean).forEach(function (token) {
			(aliases[token] || [token]).forEach(function (c) { if (out.indexOf(c) < 0) out.push(c); });
		});
		return out;
	}
	function sync() {
		var list = codes();
		controls.forEach(function (ctl) {
			var count = ctl.colos.filter(function (c) { return list.indexOf(c) >= 0; }).length;
			ctl.input.checked = count === ctl.colos.length;
			ctl.input.indeterminate = count > 0 && count < ctl.colos.length;
		});
	}
	function write(list) {
		input.value = list.join(',');
		var Ev = input.ownerDocument.defaultView.Event;
		input.dispatchEvent(new Ev('input', { bubbles: true }));
		input.dispatchEvent(new Ev('change', { bubbles: true }));
		sync();
	}
	function checkbox(label, colos, cls) {
		var cb = E('input', { type: 'checkbox', 'change': function () {
			var list = codes().filter(function (c) { return colos.indexOf(c) < 0; });
			if (cb.checked) list = list.concat(colos);
			write(list);
		} });
		controls.push({ input: cb, colos: colos });
		return E('label', { 'class': cls || 'cfip-colo-check' }, [cb, E('span', {}, label)]);
	}
	wrap.appendChild(E('p', { 'class': 'cfip-note' }, '中文国家/地区表示 Cloudflare 边缘机房归组，不是 IP 注册地或服务器国籍。Anycast 路由可能变化；这是有限静态映射，不是全球完整机房库。不猜测未知机房。'));
	wrap.appendChild(E('div', { 'class': 'cfip-actions' }, [
		uiButton('全选内置机房', function () { write(codes().filter(function (c) { return !known[c]; }).concat(Object.keys(known))); }),
		uiButton('清空内置选择', function () { write(codes().filter(function (c) { return !known[c]; })); })
	]));
	wrap.appendChild(E('div', { 'class': 'cfip-region-grid' }, regionCatalog.countries.map(function (country) {
		return E('div', { 'class': 'cfip-region' }, [
			checkbox(country.name + ' ' + country.code, country.colos, 'cfip-country-check'),
			E('div', { 'class': 'cfip-colos' }, country.colos.map(function (c) { return checkbox(c, [c]); }))
		]);
	})));
	input.addEventListener('input', sync); input.addEventListener('change', sync); sync();
	return wrap;
}
