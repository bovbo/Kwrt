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
	object: 'luci.homeip', method: 'connect', params: [ 'ips' ], expect: { '': {} }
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
		let selectedIPs = [];

		function renderStatus(s) {
			const state = s.state || (s.connected ? 'connected' : 'disconnected');
			const stateText = state === 'connected' ? '已连接' :
				(state === 'connecting' ? '正在连接' : '未连接');
			const sessions = s.sessions || [];
			const sessionRows = sessions.map((item) => E('li', {}, [
				value(item.node?.country) + ' · ' + value(item.ip) +
				' → 出口 ' + value(item.exit_ip) + ' · ' + value(item.socks) +
				' · ' + (item.state === 'connected' ? '已连接' : (item.state === 'connecting' ? '连接中' : '异常'))
			]));
			statusBox.replaceChildren(
				E('h3', {}, [ '独立隧道：' + sessions.length + '/' + value(s.max_tunnels || 3) ]),
				sessions.length ? E('ul', {}, sessionRows) : E('p', {}, [ '当前没有活动隧道' ]),
				E('p', {}, [ 'WARP 共享前置：' + (s.warp ? '已启用' : '未启用（拒绝直连）') ]),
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
						'type': 'checkbox', 'name': 'homeip-node',
						'checked': selectedIPs.includes(ip) ? 'checked' : null,
						'change': function(ev) {
							if (ev.target.checked) {
								if (!selectedIPs.includes(ip) && selectedIPs.length < 3)
									selectedIPs.push(ip);
								else if (selectedIPs.length >= 3 && !selectedIPs.includes(ip))
									ui.addNotification(null, E('p', {}, [ '最多同时选择 3 台独立隧道。' ]), 'warning');
							}
							else selectedIPs = selectedIPs.filter((item) => item !== ip);
						}
					}) ]),
					E('td', {}, [ value(n.country) + ' (' + value(n.country_short) + ')' ]),
					E('td', {}, [ ip ]), E('td', {}, [ value(n.score) ]),
					E('td', {}, [ value(n.ping) + ' ms' ]), E('td', {}, [ value(n.port) ])
				]));
			});
			nodeBox.replaceChildren(
				E('h3', {}, [ 'VPNGate 免费节点（' + (nodes || []).length + ' 台显示）' ]),
				E('p', {}, [ '来源：' + value(source) + '。可同时选择最多 3 台；每台独立建立 OpenVPN/TUN、策略路由和 SOCKS5 节点。所有节点数据与连接强制经 WARP；WARP 不可用即拒绝连接。' ]),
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
							return L.resolveDefault(connectNode(selectedIPs), {}).then((r) => {
								if (!r.ok) ui.addNotification(null, E('p', {}, [ r.error || '连接启动失败' ]), 'error');
								else ui.addNotification(null, E('p', {}, [ '已启动连接任务；状态和日志会自动刷新。' ]), 'info');
							});
						})
					}, [ selectedIPs.length ? '连接选中 ' + selectedIPs.length + ' 台独立节点' : '自动建立最多 3 台独立节点' ]),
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
			'每台 VPNGate 候选在 HomeProxy 中注册为独立 SOCKS5 节点。连接成功后可分别 URLTest，并进入 HomeProxy 节点组。'
		]));
		root.appendChild(E('p', { 'class': 'alert-message warning' }, [
			'节点映射：每台使用独立 SOCKS 端口（10888–10890）、TUN（hip0–hip2）、路由表、fwmark。自定义路由模式会创建命名 URLTest 路由节点；普通模式会把 HomeIP 节点加入 HomeProxy 主 URLTest 成员列表。需要在 HomeProxy 保存并应用后启用。中国大陆 IPv4/IPv6 直连规则不变。'
		]));
		root.appendChild(statusBox);
		root.appendChild(nodeBox);
		root.appendChild(E('div', { 'class': 'cbi-section' }, [
			E('h3', {}, [ '运行日志' ]), logBox
		]));
		return root;
	}
});
