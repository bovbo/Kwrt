'use strict';
'require dom';
'require rpc';
'require ui';
'require view';

const callState = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_state',
	expect: { '': {} }
});
const callNodes = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_nodes',
	expect: { '': {} }
});
const callRefresh = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_refresh',
	expect: { '': {} }
});
const callImport = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_import',
	params: ['limit', 'ip'],
	expect: { '': {} }
});
const callWarp = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_warp',
	params: ['enabled'],
	expect: { '': {} }
});
const callActivate = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_activate',
	expect: { '': {} }
});
const callRestore = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_restore',
	expect: { '': {} }
});
const callRemove = rpc.declare({
	object: 'luci.homeproxy',
	method: 'homeip_remove',
	expect: { '': {} }
});

function actionResult(result) {
	if (!result || result.ok !== true) {
		const message = (result && result.error) ? result.error : _('Unknown error');
		ui.addNotification(null, E('p', {}, message), 'error');
		return false;
	}
	ui.addNotification(null, E('p', {}, result.message || _('Operation completed.')));
	return true;
}

function button(label, fn, style) {
	return E('button', {
		'class': 'cbi-button ' + (style || 'cbi-button-action'),
		'click': function(ev) {
			ev.preventDefault();
			const el = ev.currentTarget;
			el.disabled = true;
			Promise.resolve(fn()).then((result) => {
				actionResult(result);
				window.setTimeout(() => window.location.reload(), 500);
			}).catch((err) => {
				ui.addNotification(null, E('p', {}, err.message || String(err)), 'error');
			}).finally(() => { el.disabled = false; });
		}
	}, label);
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(callState(), {}),
			L.resolveDefault(callNodes(), {})
		]);
	},

	render: function(data) {
		const state = data[0] || {};
		const nodeResult = data[1] || {};
		const nodes = nodeResult.nodes || [];
		const imported = state.imported_nodes || [];
		const warpOn = state.warp_enabled !== false;

		const statusRows = [
			[_('Imported VPNGate nodes'), String(state.imported_count || 0)],
			[_('HomeProxy URLTest'), state.auto_test_active ? _('Active') : _('Not active')],
			[_('WARP MASQUE front'), warpOn ? _('Enabled') : _('Disabled')],
			[_('Current HomeProxy main node'), state.main_node || 'nil'],
			[_('Node list source'), nodeResult.source || _('Not loaded')]
		];

		const table = E('table', { 'class': 'table' }, [
			E('tr', {}, [E('th', {}, _('Country')), E('th', {}, _('IPv4')), E('th', {}, _('Port')), E('th', {}, _('Score')), E('th', {}, _('Ping'))])
		]);
		for (const node of nodes.slice(0, 40)) {
			table.appendChild(E('tr', {}, [
				E('td', {}, (node.country_code || '') + ' ' + (node.country || '')),
				E('td', {}, node.ip || ''),
				E('td', {}, String(node.port || '')),
				E('td', {}, String(node.score || '')),
				E('td', {}, (node.ping || 0) > 0 ? String(node.ping) + ' ms' : '—')
			]));
		}
		if (!nodes.length)
			table.appendChild(E('tr', {}, [E('td', { colspan: '5' }, _('No cached nodes. Refresh the list first.'))]));

		const summary = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('HomeIP status')),
			E('div', { 'class': 'table' }, statusRows.map((row) =>
				E('div', { 'class': 'tr' }, [
					E('div', { 'class': 'td left', 'style': 'font-weight:600' }, row[0]),
					E('div', { 'class': 'td' }, row[1])
				])
			))
		]);

		const controls = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('VPNGate free residential nodes')),
			E('p', {}, _('Import a small set of public VPNGate OpenVPN profiles into HomeProxy. The Hiddify Core OpenVPN endpoint is used; no separate OpenVPN, Mihomo or usque binary is installed.')),
			E('p', {}, _('The embedded Windows seed list and VPS pairing functions are intentionally excluded to reduce firmware and overlay usage. The last successful online list is cached on the router.')),
			E('div', { 'class': 'cbi-page-actions' }, [
				button(_('Refresh VPNGate list'), () => callRefresh()),
				button(_('Import fastest 5 nodes'), () => callImport(5, '')),
				button(_('Enable HomeIP URLTest'), () => callActivate()),
				button(_('Restore previous HomeProxy main node'), () => callRestore(), 'cbi-button'),
				button(_('Remove imported HomeIP nodes'), () => callRemove(), 'cbi-button-negative')
			]),
			E('div', { 'class': 'cbi-page-actions' }, [
				button(warpOn ? _('Turn WARP MASQUE off') : _('Turn WARP MASQUE on'), () => callWarp(!warpOn), 'cbi-button')
			])
		]);

		const list = E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, _('Available VPNGate nodes') + ' (' + (nodeResult.count || 0) + ')'),
			table
		]);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, _('VPNGate HomeIP')),
			E('p', {}, _('Free VPNGate residential exit via Hiddify Core OpenVPN, optionally fronted by native WARP MASQUE.')),
			summary,
			controls,
			list
		]);
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
