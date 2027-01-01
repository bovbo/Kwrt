'use strict';

'require view';
'require rpc';
'require ui';
'require poll';

// 藏侧边栏 HomeProxy 子菜单（顶部标签已够用，侧边重复展开是主题行为）
(function() {
	var st = document.createElement('style');
	st.textContent = '.vt-rail-sub .vt-rail-sub{display:none!important}';
	document.head.appendChild(st);
})();

const callStatus = rpc.declare({
	object: 'luci.homeip', method: 'status', timeout: 20, expect: { '': {} }
});
const callRefresh = rpc.declare({
	object: 'luci.homeip', method: 'refresh', timeout: 320, expect: { '': {} }
});
const callVerify = rpc.declare({
	object: 'luci.homeip', method: 'verify', timeout: 320, expect: { '': {} }
});
const callSpeedtest = rpc.declare({
	object: 'luci.homeip', method: 'speedtest', timeout: 320, expect: { '': {} }
});
const callSwitch = rpc.declare({
	object: 'luci.homeip', method: 'switch_node', params: [ 'node' ], expect: { '': {} }
});
const callDiag = rpc.declare({
	object: 'luci.homeip', method: 'diag', timeout: 60, expect: { '': {} }
});
const callSetWarp = rpc.declare({
	object: 'luci.homeip', method: 'set_warp', params: [ 'detour', 'auto' ], expect: { '': {} }
});
const callSetSelect = rpc.declare({
	object: 'luci.homeip', method: 'set_select', timeout: 320,
	params: [ 'mode', 'min_up_days', 'min_clean', 'per24', 'countries', 'max_risk', 'clean_only' ],
	expect: { '': {} }
});
const callImport = rpc.declare({
	object: 'luci.homeip', method: 'add_import', timeout: 320, params: [ 'urls' ], expect: { '': {} }
});
const callSetQuota = rpc.declare({
	object: 'luci.homeip', method: 'set_quota', timeout: 320, params: [ 'free', 'tunnels' ], expect: { '': {} }
});

function val(v, dash) {
	return (v === undefined || v === null || v === '') ? (dash || '—') : String(v);
}

function kindText(k) {
	switch (k) {
	case 'free': return 'VPNGate 免费家宽';
	case 'panel': return '配对订阅';
	case 'import': return '导入订阅';
	default: return val(k);
	}
}

function checkNameText(k) {
	switch (k) {
	case 'node_select': return '选节点';
	case 'tcp_exit': return 'TCP 出口';
	case 'udp_exit': return 'UDP 出口';
	case 'ipv6_exit': return 'IPv6 出口';
	case 'cn_direct_route': return '大陆直连路由';
	case 'firewall_homeproxy': return 'HomeProxy 防火墙';
	default: return val(k);
	}
}

function roleText(n) {
	if (!n.warp) return '';
	switch (n.role) {
	case 'front': return 'CN WARP·只作前置';
	case 'exit': return 'WARP·直连出口';
	case 'unknown': return 'WARP·国家未知';
	default: return 'WARP';
	}
}

function notify(msg, kind) {
	var note = ui.addNotification(null, E('p', {}, [ msg ]), kind || 'info');
	// 通知自动消失，不堆积：成功/进度 6 秒，失败 15 秒看清原因
	var ttl = (kind === 'error') ? 15000 : 6000;
	setTimeout(function() {
		var el = note && note.nodeType ? note : document.querySelector('.alert-message:last-of-type');
		if (el && el.parentNode) el.parentNode.removeChild(el);
	}, ttl);
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,

	load: function() {
		return L.resolveDefault(callStatus(), { ok: false, error: 'homeipd 忙，稍等几秒自动重试' });
	},

	busy: function(btn, promise) {
		btn.disabled = true;
		this._busy = true;
		return promise.finally(() => { btn.disabled = false; this._busy = false; });
	},

	render: function(data) {
		const self = this;
		const statusBox = E('div', { 'class': 'cbi-section' });
		const nodeBox = E('div', { 'class': 'cbi-section' });
		const sourcesBox = E('div', { 'class': 'cbi-section' });
		let last = data || {};

		function renderStatus(d) {
			last = d || {};
			if (!d || d.ok === false) {
				statusBox.replaceChildren(
					E('h3', {}, [ 'HomeIP 状态' ]),
					E('p', { 'style': 'color:#c0392b' }, [ val(d && d.error, 'homeipd 未运行') ])
				);
				return;
			}
			const st = d.status || null;
			const sp = d.speed || null;
			const cfg = d.config || {};
			let summary;
			if (!st)
				summary = E('p', {}, [ '尚未做真实出口校验，点「立刻校验」检查经家宽节点的真实出口。' ]);
			else {
				summary = E('div', {}, [
					E('p', {}, [
						'真实出口：', E('strong', {}, [ val(st.exit_ip) ]), '（' + val(st.exit_loc) + '，WARP=' + val(st.warp) + '）',
						st.node ? ' · 校验节点：' + st.node : ''
					]),
					E('p', {}, [ '校验结果：' + (st.ok ? '通过' : '失败') + (st.error ? '（' + st.error + '）' : '') +
						' · 时间：' + val(st.checked_at) + ' · 延迟：' + val(st.latency_ms, '—') + ' ms' ]),
					(st.checks && st.checks.length) ? E('ul', {}, st.checks.map((c) =>
						E('li', { 'style': 'word-break:break-all' }, [ checkNameText(c.name) + '：' + (c.skipped ? '跳过' : (c.warn ? '警告' : (c.ok ? '通过' : '失败'))) + ' — ' + val(c.detail) ])
					)) : ''
				]);
			}
			statusBox.replaceChildren(
				E('h3', {}, [ 'HomeIP 状态' ]),
				E('p', {}, [ '节点数：' + val(d.nodes, '0') +
					' · 同时运行隧道：' + val(d.active_tunnels, '0') + '/' + (cfg.max_tunnels ? cfg.max_tunnels : '不限') +
					' · 当前 HomeProxy 主节点：' + val(d.main_node, '未设置') +
					' · HomeProxy 节点同步：' + (cfg.homeproxy_uci ? '已开启' : '已关闭') ]),
				sp ? E('p', { 'style': 'word-break:break-all' }, [ '最近测速：' + val(sp.at) + ' · 最快：' + val(sp.best) + (sp.switched_to ? ' · 已自动切换到 ' + sp.switched_to : '') + (sp.error ? ' · 错误：' + sp.error : '') + ' · 自动切换模式：' + val(cfg.auto_switch_mode) ]) : '',
				E('p', {}, [ 'WARP 前置（warp_detour）：' + (d.warp_detour ? d.warp_detour + '（生效中）' : '未使用') +
					' · 自动回退：' + (cfg.warp_detour_auto ? '已开启' : '已关闭') +
					(cfg.warp_detour && d.warp_detour && cfg.warp_detour !== d.warp_detour ? ' · 配置值 ' + cfg.warp_detour + ' 已失效，已自动改选' : '') ]),
				d.warp_detour_note ? E('p', {}, [ 'WARP 前置说明：' + d.warp_detour_note ]) : '',
				summary
			);
		}

		function renderSources(d) {
			const src = (d && d.sources) || [];
			sourcesBox.replaceChildren(
				E('h3', {}, [ '节点来源' ]),
				src.length ? E('ul', {}, src.map((s) => E('li', {}, [ String(s) ])))
					: E('p', {}, [ '暂无来源，点「刷新节点」拉取 VPNGate 免费家宽/订阅。' ])
			);
		}

		function renderNodes(d) {
			const rows = [
				E('tr', {}, [
					E('th', {}, [ '节点' ]), E('th', {}, [ '来源' ]), E('th', {}, [ '国家' ]),
					E('th', {}, [ '服务器' ]), E('th', {}, [ '纯净度' ]), E('th', {}, [ '连续运行' ]), E('th', {}, [ '真实延迟' ]), E('th', {}, [ '操作' ])
				])
			];
			const list = (d && d.node_list) || [];
			list.forEach((n) => {
				let delay;
				if (n.delay_ok)
					delay = E('span', { 'style': 'color:' + (n.delay_ms < 800 ? '#16a34a' : (n.delay_ms < 1500 ? '#d97706' : '#dc2626')) + ';font-weight:bold' }, [ n.delay_ms + ' ms' ]);
				else if (n.delay_error)
					delay = E('span', { 'style': 'color:#c0392b', 'title': n.delay_error }, [ '失败：' + String(n.delay_error).slice(0, 60) ]);
				else if (n.alive === false)
					delay = E('span', { 'style': 'color:#c0392b', 'title': n.alive_note || '' }, [ String(n.alive_note || '验活失败').slice(0, 60) ]);
				else if (n.alive === true)
					delay = E('span', { 'style': 'color:#16a34a', 'title': n.alive_note || '' }, [ '验活通过' ]);
				else if (n.alive_note)
					delay = E('span', { 'style': 'color:#d97706', 'title': n.alive_note }, [ String(n.alive_note).slice(0, 60) ]);
				else
					delay = '—';
				const btn = E('button', {
					'class': 'btn cbi-button cbi-button-action',
					'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
						return self.busy(btn, L.resolveDefault(callSwitch(n.section), {}).then((r) => {
							if (!r.ok) notify(r.output || '切换失败', 'error');
							else notify('已把 HomeProxy 主节点切到 ' + n.label, 'info');
							return refresh();
						}));
					})
				}, [ n.role === 'front' ? '只作前置' : (n.selected ? '当前主节点' : '切换为主节点') ]);
				if (n.selected || n.role === 'front')
					btn.disabled = true;
				if (n.role === 'front')
					btn.title = 'CN WARP 是机房出口，只作 VPNGate 家宽前置候选，不进出口组、不能切成主节点';
				let purity = '—';
				if (n.clean != null || n.residential != null) {
					const parts = [];
					if (n.clean != null) parts.push(String(n.clean));
					if (n.residential != null) parts.push(n.residential ? '住宅' : '机房');
					purity = E('span', { 'style': 'color:' + (n.residential === false ? '#c0392b' : (n.clean >= 80 ? '#16a34a' : '#d97706')) + ';font-weight:bold' }, [ parts.join(' ') ]);
				}
				rows.push(E('tr', {}, [
					E('td', {}, [ val(n.label), n.best ? E('span', { 'style': 'color:#16a34a' }, [ ' ★最快' ]) : '' ]),
					E('td', {}, [ kindText(n.kind), roleText(n) ? E('span', { 'style': 'color:' + (n.role === 'front' ? '#c0392b' : '#d97706') + ';font-weight:bold' }, [ ' ' + roleText(n) ]) : '' ]),
					E('td', {}, [ val(n.country) ]),
					E('td', {}, [ val(n.server) + (n.port ? ':' + n.port : '') ]),
					E('td', {}, [ purity ]),
					E('td', {}, [ n.uptime_days != null ? (Math.round(n.uptime_days * 10) / 10 + ' 天') : '—' ]),
					E('td', {}, [ delay ]),
					E('td', {}, [ btn ])
				]));
			});
			nodeBox.replaceChildren(
				E('h3', {}, [ 'HomeIP 节点（' + list.length + ' 台；CN WARP 只作前置不进出口组，其余已同步到 /etc/config/homeproxy）' ]),
				list.length ? E('table', { 'class': 'table cbi-section-table' }, rows)
					: E('p', {}, [ '还没有节点。' ])
			);
		}

		function apply(d) {
			renderStatus(d);
			renderSources(d);
			renderNodes(d);
		}

		function refresh() {
			return L.resolveDefault(callStatus(), { ok: false, error: 'homeipd 忙，稍等几秒自动重试' }).then(function(d) {
				if ((!d || d.ok === false) && last && last.ok) {
					notify('homeipd 忙，稍等几秒自动重试（显示的是上次状态）', 'warning');
					return;
				}
				apply(d);
			});
		}

		const btnRefresh = E('button', {
			'class': 'btn cbi-button cbi-button-action',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在刷新节点…', 'info');
				return self.busy(btnRefresh, L.resolveDefault(callRefresh(), {}).then((r) => {
					notify(r.ok ? '节点已刷新并同步到 HomeProxy' : ('刷新失败：' + val(r.error || r.output, '后台无返回（可能超时），稍后刷新页面看结果')), r.ok ? 'info' : 'error');
					return refresh();
				}));
			})
		}, [ '刷新节点' ]);

		const btnVerify = E('button', {
			'class': 'btn cbi-button cbi-button-positive',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在经家宽节点做真实出口校验…', 'info');
				return self.busy(btnVerify, L.resolveDefault(callVerify(), {}).then((r) => {
					if (!r.ok) notify('校验失败：' + val(r.error || r.output, '页面等待超时或后台无返回，稍后刷新看结果'), 'error');
					else notify(r.status && r.status.ok ? '出口校验通过' : '出口校验未通过：' + val(r.status && r.status.error), r.status && r.status.ok ? 'info' : 'error');
					return refresh();
				}));
			})
		}, [ '立刻校验' ]);

		const btnDiag = E('button', {
			'class': 'btn cbi-button cbi-button-neutral',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				return self.busy(btnDiag, L.resolveDefault(callDiag(), {}).then((r) => {
					if (!r.ok) { notify('诊断失败：' + val(r.error || r.output, '页面等待超时或后台无返回'), 'error'); return; }
					const d = r.diag || {};
					const hp = d.health && d.health.nodes ? Object.keys(d.health.nodes).length : 0;
					notify('HomeProxy=' + (d.homeproxy_running ? '运行中' : '未运行') + ' · 内存可用 ' + val(d.mem_avail_mb) + '/' + val(d.mem_total_mb) + ' MB' + (d.memory_pressure ? '（内存紧张）' : '') + ' · 健康记录 ' + hp + ' 条 · 主节点 ' + val(d.main_node), d.memory_pressure ? 'warning' : 'info');
				}));
			})
		}, [ '诊断' ]);

		const btnSpeed = E('button', {
			'class': 'btn cbi-button cbi-button-action',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在经真实节点逐台测速，约需数十秒…', 'info');
				return self.busy(btnSpeed, L.resolveDefault(callSpeedtest(), {}).then((r) => {
					if (!r.ok) notify('测速失败：' + val(r.error || r.output, '页面等待超时或后台无返回，稍后刷新看结果'), 'error');
					else notify('测速完成，最快节点：' + val(r.speed && r.speed.best), 'info');
					return refresh();
				}));
			})
		}, [ '真实延迟测速' ]);

		const cfg0 = last.config || {};
		const inpDetour = E('input', {
			'class': 'cbi-input-text', 'style': 'width: 340px',
			'placeholder': '留空=自动选择；也可填 HomeProxy 节点标签，如 FI-Hetzner_Online',
			'value': cfg0.warp_detour || ''
		});
		const chkWarpAuto = E('input', {
			'type': 'checkbox', 'checked': cfg0.warp_detour_auto !== false
		});
		const btnSaveWarp = E('button', {
			'class': 'btn cbi-button cbi-button-save',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在保存 WARP 前置设置并刷新节点…', 'info');
				return self.busy(btnSaveWarp, L.resolveDefault(callSetWarp(inpDetour.value.trim(), chkWarpAuto.checked), {}).then((r) => {
					notify(r.ok ? 'WARP 前置设置已保存并刷新' : ('保存失败：' + val(r.error || r.output, '后台无返回（可能超时），稍后刷新页面看结果')), r.ok ? 'info' : 'error');
					return refresh();
				}));
			})
		}, [ '保存 WARP 前置' ]);

		const selMode = E('select', { 'class': 'cbi-input-select' }, [
			E('option', { 'value': 'add' }, [ '追加稳定榜（放最前）' ]),
			E('option', { 'value': 'only' }, [ '只用稳定榜' ]),
			E('option', { 'value': 'off' }, [ '关（纯净·速度竞争）' ])
		]);
		selMode.value = cfg0.select_stable_mode || 'add';
		const inpMinUp = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'value': cfg0.select_min_up_days != null ? cfg0.select_min_up_days : 2 });
		const inpMinClean = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'value': cfg0.select_min_clean != null ? cfg0.select_min_clean : 50 });
		const inpPer24 = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'value': cfg0.select_per24 != null ? cfg0.select_per24 : 2 });
		const inpCountries = E('input', { 'class': 'cbi-input-text', 'style': 'width: 180px', 'placeholder': '空=不限，如 JP,KR', 'value': cfg0.select_countries || '' });
		const inpMaxRisk = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'placeholder': '空=不限', 'value': (cfg0.select_max_risk != null && cfg0.select_max_risk >= 0) ? cfg0.select_max_risk : '' });
		const chkCleanOnly = E('input', { 'type': 'checkbox', 'checked': !!cfg0.select_clean_only });
		const btnSaveSelect = E('button', {
			'class': 'btn cbi-button cbi-button-save',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在保存选台设置并刷新节点…', 'info');
				return self.busy(btnSaveSelect, L.resolveDefault(callSetSelect(
					selMode.value, inpMinUp.value.trim(), inpMinClean.value.trim(), inpPer24.value.trim(),
					inpCountries.value.trim(), inpMaxRisk.value.trim(), chkCleanOnly.checked), {}).then((r) => {
					notify(r.ok ? '选台设置已保存并刷新' : ('保存失败：' + val(r.error || r.output, '后台无返回（可能超时），稍后刷新页面看结果')), r.ok ? 'info' : 'error');
					return refresh();
				}));
			})
		}, [ '保存选台设置' ]);

		const inpImport = E('textarea', {
			'class': 'cbi-input-textarea', 'style': 'width: 100%; min-height: 64px',
			'placeholder': '一行一个订阅链接，支持 Clash/Mihomo YAML（.yaml）、sing-box JSON、base64 和 vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 单节点链接'
		});
		const btnImport = E('button', {
			'class': 'btn cbi-button cbi-button-save',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				if (!inpImport.value.trim()) { self._busy = false; notify('先粘贴订阅链接再导入', 'warning'); return; }
				notify('正在导入订阅并刷新节点…', 'info');
				return self.busy(btnImport, L.resolveDefault(callImport(inpImport.value.trim()), {}).then((r) => {
					notify(r.ok ? ('导入完成：' + val(r.output, '已刷新')) : ('导入失败：' + val(r.error || r.output, '后台无返回（可能超时），稍后刷新页面看结果')), r.ok ? 'info' : 'error');
					if (r.ok) inpImport.value = '';
					return refresh();
				}));
			})
		}, [ '导入订阅' ]);

		const inpFree = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'value': cfg0.max_free_nodes != null ? cfg0.max_free_nodes : 12 });
		const inpTunnels = E('input', { 'class': 'cbi-input-text', 'style': 'width: 90px', 'value': cfg0.max_tunnels != null ? cfg0.max_tunnels : 13 });
		const btnSaveQuota = E('button', {
			'class': 'btn cbi-button cbi-button-save',
			'click': ui.createHandlerFn(self, function() { if (self._busy) { notify('上一项还在执行，等它完成再点', 'warning'); return; } self._busy = true;
				notify('正在保存台数设置并刷新节点…', 'info');
				return self.busy(btnSaveQuota, L.resolveDefault(callSetQuota(inpFree.value.trim(), inpTunnels.value.trim()), {}).then((r) => {
					notify(r.ok ? ('台数已保存：免费家宽 ' + inpFree.value.trim() + ' 台，隧道上限 ' + inpTunnels.value.trim() + ' 条') : ('保存失败：' + val(r.error || r.output, '后台无返回（可能超时），稍后刷新页面看结果')), r.ok ? 'info' : 'error');
					return refresh();
				}));
			})
		}, [ '保存台数' ]);

		const selRow = function(title, field, desc) {
			return E('div', { 'class': 'cbi-value' }, [
				E('label', { 'class': 'cbi-value-title' }, [ title ]),
				E('div', { 'class': 'cbi-value-field' }, [ field, desc ? E('div', { 'class': 'cbi-value-description' }, [ desc ]) : '' ])
			]);
		};

		apply(last);
		poll.add(L.bind(function() { return refresh(); }, this), 5);

		return E('div', { 'class': 'cbi-map' }, [
			E('h2', {}, [ 'HomeIP 家宽' ]),
			E('p', {}, [ '本页管理 VPNGate 免费家宽与订阅节点：查看来源和真实出口，刷新节点，经真实节点测速，并把 HomeProxy 主节点切到某台节点。不改动 HomeProxy 主界面、DNS 与分流规则。' ]),
			E('div', { 'class': 'cbi-section' }, [
				E('div', {}, [ btnRefresh, ' ', btnVerify, ' ', btnSpeed, ' ', btnDiag ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ 'WARP 前置（warp_detour）' ]),
				E('p', {}, [ 'WARP 端点经哪个已有 HomeProxy 节点出站（订阅刷新改了节点标签会自动回退）。留空=自动挑选可达节点。' ]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '指定节点标签' ]),
					E('div', { 'class': 'cbi-value-field' }, [ inpDetour ])
				]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '自动回退' ]),
					E('div', { 'class': 'cbi-value-field' }, [ chkWarpAuto, ' 找不到或不可达时自动挑选可达前置' ])
				]),
				E('div', {}, [ btnSaveWarp ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ '选台设置（稳定榜）' ]),
				E('p', {}, [ '按运行时长 45% + 纯净度 35% + 速度 20% 综合打分选台，运行时长越长越不容易突然下线。追加：稳定榜先占一半名额，其余纯净·速度补满；只用稳定榜：台最少、最省内存。' ]),
				selRow('稳定节点优先', selMode),
				selRow('最短运行天数', inpMinUp, '这次连续运行不到这么多天的不要（不够自动放宽到 1 天、再到不限）。默认 2，范围 0-60。'),
				selRow('最低纯净度', inpMinClean, '默认 50。填 0 不限：会选上筑波官方台这类运行很久但纯净 40、被标为代理的节点。'),
				selRow('同一网段最多几台', inpPer24, '同一 /24 网段通常一起掉线。默认 2，范围 1-10。'),
				selRow('国家', inpCountries, '两位国家代码逗号分隔，如 JP,KR。空 = 不限，凑不够用全球补位。'),
				selRow('最高风险值', inpMaxRisk, '风险 = 100 − 纯净度。空 = 不限；填 30 ≈ 只要纯净 100 的。'),
				selRow('只要纯净住宅', E('span', {}, [ chkCleanOnly, ' 没被标代理/机房且纯净 50 以上' ])),
				E('div', {}, [ btnSaveSelect ])
			]),
			E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, [ '导入订阅（支持 YAML）' ]),
				E('p', {}, [ '支持 Clash/Mihomo YAML（.yaml，含 wireguard/masque/openvpn 端点和 dialer-proxy 链）、sing-box JSON、base64 订阅，以及 vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 单节点链接，一行一个，可多个一起导入。隧道总数 = 免费家宽台数 + WARP 前置 1 条 + 导入节点中的隧道类（wireguard/masque/openvpn）；vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 等普通节点不是隧道，不受隧道上限限制、不会被截断。隧道占满时只截导入隧道，在下面手动调台数给导入隧道留位置。WARP 类节点（wireguard/masque/AmneziaWG）按国家分类：CN 的只作 VPNGate 家宽前置候选，不进出口组、不冒充家宽；非 CN 的可直连当出口（标注 WARP 直连出口）；国家判不出的标注未知、不进自动组。' ]),
				E('div', { 'class': 'cbi-value' }, [
					E('label', { 'class': 'cbi-value-title' }, [ '订阅链接' ]),
					E('div', { 'class': 'cbi-value-field' }, [ inpImport ])
				]),
				E('div', {}, [ btnImport ]),
				selRow('免费家宽台数', inpFree, '手动调整，默认 12，范围 0-24。调小给导入隧道留位置，填 0 只用导入节点。普通节点不限量。'),
				selRow('同时运行隧道上限', inpTunnels, '默认 13（12 台家宽 + WARP 前置 1 条）。隧道 = 免费家宽 + WARP 前置 + 导入 wireguard/masque/openvpn；普通节点（vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 等）不是隧道，不限量。范围 2-40，隧道越多越吃内存，RT-AC42U 建议不超过 16。'),
				E('div', {}, [ btnSaveQuota ])
			]),
			statusBox,
			sourcesBox,
			nodeBox
		]);
	}
});
