/*
 * HomeIP VPNGate residential egress control, embedded in HomeProxy.
 */
'use strict';
'require view';
'require rpc';
'require ui';
'require poll';

const callStatus = rpc.declare({
	object: 'luci.homeip', method: 'status', expect: { '': {} }
});
const callNodes = rpc.declare({
	object: 'luci.homeip', method: 'nodes', expect: { '': {} }
});
const refreshNodes = rpc.declare({
	object: 'luci.homeip', method: 'refresh_nodes', expect: { '': {} }
});
const connectNode = rpc.declare({
	object: 'luci.homeip', method: 'connect', params: [ 'ip' ], expect: { '': {} }
});
const disconnectNode = rpc.declare({
	object: 'luci.homeip', method: 'disconnect', expect: { '': {} }
});

function value(v) {
	return (v === undefined || v === null || v === '') ? '—' : String(v);
}

return view.extend({
	load: function() {
		return Promise.all([
			L.resolveDefault(callStatus(), {}),
			L.resolveDefault(callNodes(), { nodes: [] })
		]);
	},

	render: function(data) {
		const root = E('div', { 'class': 'cbi-map' });
		const statusBox = E('div', { 'class': 'cbi-section' });
		const nodeBox = E('div', { 'class': 'cbi-section' });
		const logBox = E('pre', {
			'style': 'max-height:220px;overflow:auto;white-space:pre-wrap;word-break:break-word'
		});
		let selectedIP = '';

		function renderStatus(s) {
			const state = s.state || (s.connected ? 'connected' : 'disconnected');
			const stateText = state === 'connected' ? '已连接' :
				(state === 'connecting' ? '正在连接' : '未连接');
			const detail = s.node ? (value(s.node.country) + ' · ' + value(s.node.ip)) : '尚无活动节点';
			statusBox.replaceChildren(
				E('h3', {}, [ '连接状态：' + stateText ]),
				E('p', {}, [ '当前节点：' + detail ]),
				E('p', {}, [ '实际出口 IPv4：' + value(s.exit_ip) ]),
				E('p', {}, [ 'WARP 前置：' + (s.warp ? '已启用' : '未启用（拒绝直连）') ]),
				E('p', {}, [ 'HomeProxy 本地 SOCKS：127.0.0.1:10888' ]),
				s.last_error ? E('p', { 'style': 'color:#c0392b' }, [ '最近错误：' + s.last_error ]) : ''
			);
			logBox.textContent = (s.logs || []).join('\n');
		}

		function renderNodes(nodes, source) {
			const rows = [
				E('tr', {}, [
					E('th', {}, [ '选择' ]), E('th', {}, [ '国家/地区' ]),
					E('th', {}, [ '出口 IP' ]), E('th', {}, [ '评分' ]),
					E('th', {}, [ 'Ping' ]), E('th', {}, [ '端口' ])
				])
			];
			(nodes || []).forEach((n) => {
				const ip = String(n.ip || '');
				rows.push(E('tr', {}, [
					E('td', {}, [ E('input', {
						'type': 'radio', 'name': 'homeip-node',
						'checked': selectedIP === ip ? 'checked' : null,
						'change': function() { selectedIP = ip; }
					}) ]),
					E('td', {}, [ value(n.country) + ' (' + value(n.country_short) + ')' ]),
					E('td', {}, [ ip ]), E('td', {}, [ value(n.score) ]),
					E('td', {}, [ value(n.ping) + ' ms' ]), E('td', {}, [ value(n.port) ])
				]));
			});
			nodeBox.replaceChildren(
				E('h3', {}, [ 'VPNGate 免费节点（' + (nodes || []).length + ' 台显示）' ]),
				E('p', {}, [ '来源：' + value(source) + '。自动连接优先试 443 端口、按 /24 分散；所有 VPNGate 节点数据与 OpenVPN 连接强制经 WARP；WARP 不可用即拒绝连接。' ]),
				E('div', { 'class': 'right' }, [
					E('button', {
						'class': 'btn cbi-button cbi-button-action',
						'click': ui.createHandlerFn(this, function() {
							return L.resolveDefault(refreshNodes(), { nodes: [] }).then((r) => {
								renderNodes(r.nodes || [], r.source);
							});
						})
					}, [ '刷新 VPNGate 清单' ]),
					' ',
					E('button', {
						'class': 'btn cbi-button cbi-button-positive',
						'click': ui.createHandlerFn(this, function() {
							return L.resolveDefault(connectNode(selectedIP), {}).then((r) => {
								if (!r.ok) ui.addNotification(null, E('p', {}, [ r.error || '连接启动失败' ]), 'error');
								else ui.addNotification(null, E('p', {}, [ '已启动连接任务；状态和日志会自动刷新。' ]), 'info');
							});
						})
					}, [ selectedIP ? '连接选中节点' : '自动连接可用节点' ]),
					' ',
					E('button', {
						'class': 'btn cbi-button cbi-button-negative',
						'click': ui.createHandlerFn(this, function() {
							return L.resolveDefault(disconnectNode(), {}).then(() => {
								ui.addNotification(null, E('p', {}, [ '已发送断开命令。' ]), 'info');
							});
						})
					}, [ '断开' ])
				]),
				E('table', { 'class': 'table cbi-section-table' }, rows)
			);
		}

		renderStatus(data[0] || {});
		renderNodes((data[1] || {}).nodes || [], (data[1] || {}).source);
		poll.add(L.bind(function() {
			return L.resolveDefault(callStatus(), {}).then(renderStatus);
		}, this));

		root.appendChild(E('h2', {}, [ 'HomeIP · VPNGate 家宽出口' ]));
		root.appendChild(E('p', {}, [
			'本页只管理 VPNGate 免费家宽出口。连接成功后，HomeProxy 使用「HomeIP · VPNGate 家宽」本地 SOCKS5 出站；VPNGate 候选目前由本页点选，尚未分别注册为 HomeProxy 独立节点。'
		]));
		root.appendChild(E('p', { 'class': 'alert-message warning' }, [
			'使用方式：先在本页选择 VPNGate 候选并连接。HomeProxy 目前只看到一个「HomeIP · VPNGate 家宽」本地出站，它代表当前活动候选；不能用 HomeProxy URLTest 分别测速本页所有候选。中国大陆 IPv4/IPv6 直连仍由 HomeProxy 的现有防火墙分流保护。'
		]));
		root.appendChild(statusBox);
		root.appendChild(nodeBox);
		root.appendChild(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ '运行日志' ]), logBox
		]));
		return root;
	}
});
