#!/bin/sh
# Unified HomeProxy UI + maintenance repair + URLTest pool + subscription manager integration.
# Based on XiaoHaiSly/luci-app-homeproxy main; UI, generated-config, RPC API and subscription extensions.
# Added on top: movable/adaptive cards (hp-cards), zero-edge public generate_204 + real-SNI
# TLS/trace scoring (hp-score), no-quota live-delay removal, built-in AI/video proxy group
# (HP_AI_VIDEO_V1) and customsite.json direct rules (HP_CUSTOMSITE_V1,
# custom/customsite.json -> /etc/homeproxy/resources/customsite.txt at build time).
# 2026-12-15 merge: corrected local rebuild layer (HP_REBUILD_V2, sha256 781abfc8)
# + arena branch ai-video/customsite (branch-only features preserved).
set -eu

BASE='/etc/homeproxy/custom-layer'
BACKUP='/etc/homeproxy/custom-layer/feature-original'
RESOURCE='/www/luci-static/resources'
VIEW="$RESOURCE/view/homeproxy"
CUSTOM='/www/luci-static/custom-layer'
HP_SCRIPT='/etc/homeproxy/scripts'
HELPER='/etc/homeproxy/scripts/homeproxy.uc'
RPC='/usr/share/rpcd/ucode/luci.homeproxy'
PERSIST='/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh'
SCHED_INIT='/etc/init.d/homeproxy-subscription-scheduler'
UI_INIT='/etc/init.d/homeproxy-ui-layer'
LEGACY_THEME_INIT='/etc/init.d/homeproxy-custom-layer'
HP_INITD='/etc/init.d/homeproxy'
HP_CRONTAB='/etc/crontabs/root'
STAMP=$(date '+%Y%m%d-%H%M%S' 2>/dev/null || echo now)
WORK="/tmp/homeproxy-ui-work.$$"

say() { printf '[homeproxy-ui] %s\n' "$*"; }
fail() { say "错误：$*" >&2; rm -rf "$WORK"; exit 1; }

write_payloads() {
  cat > "$WORK/homeproxy-fastdeps.js" <<'__HP_PAYLOAD_HOMEPROXY_FASTDEPS_JS__'
'use strict';
'require baseclass';
'require form';
'require dom';
'require ui';
'require rpc';
'require request';

/* HomeProxy 加速补丁：LuCI 表单联动检查时，每个选项都会 querySelectorAll 整个页面，
 * 节点多时是 O(节点×选项×DOM) 的卡死。这里在一次 checkDepends 期间建立索引，查表代替搜索。 */
const M = form.Map.prototype;
if (!M.__hpFastDeps) {
	M.__hpFastDeps = true;
	const origFind = M.findElements, origCheck = M.checkDepends;
	const ATTRS = { 'data-field': 1, 'data-section-id': 1, 'id': 1 };

	M.findElements = function(...args) {
		const idx = this.__hpIdx;
		if (idx && args.length == 2 && ATTRS[args[0]] && (args[0] != 'id' || String(args[1]).indexOf('cbid.') == 0))
			return idx[args[0]].get(String(args[1])) || [];
		return origFind.apply(this, args);
	};

	M.checkDepends = function(ev, n) {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function')
			return origCheck.call(this, ev, n);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a in ATTRS) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origCheck.call(this, ev, n); }
		finally { this.__hpIdx = null; }
	};
}

/* HP_FASTDEPS_V2：上面的索引只省掉了 DOM 搜索；剩下的大头是 cbid() 里的 String.format 和 lookupOption()。
 * 2000 节点实测加载期最长卡顿 2.8s → 见 README。 */
if (!M.__hpFastDepsV2) {
	M.__hpFastDepsV2 = true;
	/* lookupOption：同一次联动检查里，DOM 不变，结果可以按 (名字, section, config) 复用。 */
	const origLookup = M.lookupOption;
	M.lookupOption = function(name, section_id, config_name) {
		const idx = this.__hpIdx;
		if (!idx || typeof name != 'string') return origLookup.call(this, name, section_id, config_name);
		/* 与原版相同的结果，只是不用 String.format，并直接查索引 */
		const id = (name.indexOf('.') > -1) ? 'cbid.' + name : 'cbid.' + (config_name == null ? this.config : config_name) + '.' + section_id + '.' + name;
		const lk = idx.lk || (idx.lk = new Map());
		if (lk.has(id)) return lk.get(id);
		const list = idx['data-field'].get(id);
		const elem = list ? list[0] : null;
		const inst = elem ? dom.findClassInstance(elem) : null;
		const r = (inst instanceof form.AbstractValue) ? [ inst, id.split(/\./)[2] ] : null;
		lk.set(id, r);
		return r;
	};
	/* cbid()：结果只取决于 config / section_id / option，按实例缓存。 */
	const AV = form.AbstractValue && form.AbstractValue.prototype;
	if (AV && typeof AV.cbid == 'function') {
		const origCbid = AV.cbid;
		AV.cbid = function(section_id) {
			if (section_id == null || section_id === '') return origCbid.call(this, section_id);
			const cfg = this.uciconfig || (this.section && this.section.uciconfig) || (this.map && this.map.config);
			let c = this.__hpCbidC;
			if (!c || c.cfg !== cfg || c.opt !== this.option) c = this.__hpCbidC = { cfg: cfg, opt: this.option, m: new Map() };
			let v = c.m.get(section_id);
			if (v === undefined) { v = origCbid.call(this, section_id); c.m.set(section_id, v); }
			return v;
		};
	}
	/* 表格操作列宽：原版给每一行的单元格写内联宽度（2000 行 = 2000 次样式失效）；改为表格上一个 CSS 变量。 */
	const TS = form.TableSection && form.TableSection.prototype;
	if (TS && typeof TS.stabilizeActionColumnWidth == 'function') {
		TS.stabilizeActionColumnWidth = function(tableEl) {
			if (!tableEl || !tableEl.querySelector) return;
			const divs = tableEl.querySelectorAll('td.cbi-section-actions > div');
			let max = 0;
			for (let i = 0; i < divs.length && i < 40; i++) max = Math.max(max, divs[i].offsetWidth || 0);
			const saved = parseInt(tableEl.dataset.actionColWidth || '0', 10) || 0;
			if (max <= 0 && saved > 0) max = saved;
			if (max <= 0) return;
			tableEl.dataset.actionColWidth = String(max);
			tableEl.style.setProperty('--hp-actw', max + 'px');
			tableEl.classList.add('hp-actw');
			if (!tableEl.__actionColResizeAttached) {
				tableEl.__actionColResizeAttached = true;
				window.addEventListener('resize', () => { delete tableEl.dataset.actionColWidth; this.stabilizeActionColumnWidth(tableEl); });
			}
		};
	}
	/* 超长订阅地址 / 密钥（几百字符没有空格）不再把整页横向撑宽：单行省略，悬停看全文。 */
	if (!document.getElementById('hp-fastdeps-css')) {
		const st = document.createElement('style');
		st.id = 'hp-fastdeps-css';
		st.textContent = [
			'table.hp-actw th.cbi-section-actions,table.hp-actw td.cbi-section-actions{min-width:var(--hp-actw);width:var(--hp-actw)}',
			/* 节点卡片：屏幕外的卡片跳过排版/绘制（Ctrl+F 仍可搜索），几千个节点首屏排版从秒级降到毫秒级 */
			'#view tbody.hp-nodes>tr.hp-ncard{content-visibility:auto;contain-intrinsic-size:auto 76px}',
			'#view .cbi-value-field,#view .cbi-dynlist,#view .cbi-section,#view .cbi-map{min-width:0;max-width:100%}',
			'#view .cbi-dynlist>.item{max-width:100%;min-width:0;overflow:hidden;box-sizing:border-box}',
			'#view .cbi-dynlist>.item>span{display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}',
			'#view .cbi-value-field input[type=text],#view .cbi-value-field input[type=password],#view .cbi-dynlist .add-item input{max-width:100%;min-width:0;text-overflow:ellipsis}',
			'#view textarea{max-width:100%;box-sizing:border-box;word-break:break-all}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st);
	}
	/* HP_NEON3D：与 HP_RAINBOW 互补（3D 文字 / 标题 / 输入框彩线 / 极光青可读性 / 超长地址根因）；点击展开交给 HP_DYNLIST_WRAP */
	if (!document.getElementById('hp-neon3d-css')) {
		const stN = document.createElement('style');
		stN.id = 'hp-neon3d-css';
		stN.textContent = `/* HP_NEON3D（与 HP_RAINBOW 互补）：HP_RAINBOW 负责双色线框；这里补 3D 立体文字、标题、输入框/列表彩线、极光青可读性、超长地址根因 */
html body #maincontent #view { --n1:#1fc48a; --n2:#3b9cff; --n3:#a26bff; --n4:#ff5f86; --n5:#f5a524; --n6:#12bfc4; --n7:#ff7a45; --n8:#6f7dff; }
html body #maincontent #view .cbi-value:nth-child(8n+1) { --hc: var(--n2); }
html body #maincontent #view .cbi-value:nth-child(8n+2) { --hc: var(--n3); }
html body #maincontent #view .cbi-value:nth-child(8n+3) { --hc: var(--n1); }
html body #maincontent #view .cbi-value:nth-child(8n+4) { --hc: var(--n5); }
html body #maincontent #view .cbi-value:nth-child(8n+5) { --hc: var(--n4); }
html body #maincontent #view .cbi-value:nth-child(8n+6) { --hc: var(--n6); }
html body #maincontent #view .cbi-value:nth-child(8n+7) { --hc: var(--n7); }
html body #maincontent #view .cbi-value:nth-child(8n+8) { --hc: var(--n8); }

/* 页面标题 / 分区标题：单线贴边胶囊（HP_ONELINE） */
html body #maincontent #view > .cbi-map > h2,
html body #maincontent #view .cbi-section > h3,
html body #maincontent #view .cbi-section > legend {
  display: inline-block !important; padding: 4px 18px !important; border-radius: 16px !important; margin: 0 0 12px !important;
  background: linear-gradient(180deg, rgba(255,255,255,.95), rgba(228,240,252,.78)) !important;
  border: 2px solid var(--hpa) !important; min-height: 0 !important; height: auto !important; line-height: 1.35 !important;
  box-shadow: 0 6px 14px -9px rgba(0,0,0,.45) !important;
}
html body #maincontent #view > .cbi-map > h2 { --hpa: #3a86ff; --hpb: #06d6a0; }
html body #maincontent #view .cbi-section > h3, html body #maincontent #view .cbi-section > legend { --hpa: #7b2ff7; --hpb: #4cc9f0; }

/* 输入框 / 下拉框 / 列表项：所在行的颜色单线包边（不加大面积光晕，节点多时也不卡） */
html body #maincontent #view .cbi-value-field select,
html body #maincontent #view .cbi-value-field input[type=text],
html body #maincontent #view .cbi-value-field input[type=password],
html body #maincontent #view .cbi-value-field input[type=number],
html body #maincontent #view .cbi-value-field textarea,
html body #maincontent #view .cbi-value-field .cbi-dropdown:not(.cbi-button) {
  border: 2px solid color-mix(in srgb, var(--hc, #3b9cff) 75%, #fff) !important;
  box-shadow: inset 0 2px 4px rgba(25,95,190,.14) !important;
}
html body #maincontent #view .cbi-dynlist > .item {
  border: 2px solid color-mix(in srgb, var(--hc, #3b9cff) 70%, #fff) !important;
  box-shadow: inset 0 2px 1px rgba(255,255,255,.9), 0 4px 10px -6px rgba(10,50,110,.4) !important;
}
html body #maincontent #view .cbi-dynlist > .item:nth-child(4n+2) { border-color: color-mix(in srgb, var(--n3) 70%, #fff) !important; }
html body #maincontent #view .cbi-dynlist > .item:nth-child(4n+3) { border-color: color-mix(in srgb, var(--n1) 70%, #fff) !important; }
html body #maincontent #view .cbi-dynlist > .item:nth-child(4n+4) { border-color: color-mix(in srgb, var(--n5) 70%, #fff) !important; }
html body #maincontent #view .cbi-value-description { border-left: 3px solid var(--hc, #3b9cff) !important; padding: 2px 0 2px 9px !important; }
html body #maincontent #view .hp-us-node { border: 1.5px solid color-mix(in srgb, var(--n2) 45%, #fff) !important; }
html body #maincontent #view .hp-us-node:nth-child(4n+2) { border-color: color-mix(in srgb, var(--n3) 45%, #fff) !important; }
html body #maincontent #view .hp-us-node:nth-child(4n+3) { border-color: color-mix(in srgb, var(--n1) 45%, #fff) !important; }
html body #maincontent #view .hp-us-node:nth-child(4n+4) { border-color: color-mix(in srgb, var(--n5) 45%, #fff) !important; }

/* 3D 立体文字（冰川蓝：白色高光 + 深色投影） */
html body #maincontent #view > .cbi-map > h2 {
  color: #0b2a4a !important;
  text-shadow: 0 2px 6px rgba(10,40,90,.25) !important;
}
html body #maincontent #view .cbi-map-descr, html body #maincontent #view .cbi-value-title,
html body #maincontent .cbi-tabmenu > li:not(.cbi-tab) > a,
html body #maincontent #view .hp-us summary, html body #maincontent #view .hp-us-group:not(.on) .hp-us-group-name,
html body #maincontent #view .hp-us-group:not(.on) .hp-us-group-sub, html body #maincontent #view .cbi-section > h3,
html body #maincontent #view .cbi-section > legend, html body #maincontent #view .hp-us-pane h4,
html body #maincontent #view #service_status span[style*="font-size:0.9em"] {
  text-shadow: 0 1px 2px rgba(12,45,95,.18) !important;
}
html body #maincontent #view .cbi-value-description { text-shadow: none !important; }
html body #maincontent .cbi-tabmenu > li.cbi-tab > a,
html body #maincontent #view .hp-us-group.on, html body #maincontent #view .hp-us-group.on *, html body #maincontent #view .hp-us-help {
  text-shadow: 0 1px 2px rgba(0,30,80,.30) !important;
}

/* 极光青（深色底）：浅色胶囊会和浅色文字糊在一起，改成深色玻璃 + 浅色字 + 彩色光晕 */
:root[data-hp-mode="teal"] body #maincontent #view > .cbi-map > h2,
:root[data-hp-mode="teal"] body #maincontent #view .cbi-value-title,
:root[data-hp-mode="teal"] body #maincontent #view .cbi-section > h3,
:root[data-hp-mode="teal"] body #maincontent #view .cbi-section > legend {
  background: linear-gradient(180deg, rgba(255,255,255,.16) 0%, rgba(255,255,255,.05) 60%, rgba(0,0,0,.12) 100%) !important;
}
:root[data-hp-mode="teal"] body #maincontent #view .cbi-map-descr, :root[data-hp-mode="teal"] body #maincontent #view .cbi-value-title,
:root[data-hp-mode="teal"] body #maincontent .cbi-tabmenu > li:not(.cbi-tab) > a,
:root[data-hp-mode="teal"] body #maincontent #view .hp-us summary, :root[data-hp-mode="teal"] body #maincontent #view .hp-us summary *,
:root[data-hp-mode="teal"] body #maincontent #view .hp-us-group:not(.on) *, :root[data-hp-mode="teal"] body #maincontent #view .cbi-section > h3,
:root[data-hp-mode="teal"] body #maincontent #view .cbi-section > legend, :root[data-hp-mode="teal"] body #maincontent #view .hp-us-pane h4,
:root[data-hp-mode="teal"] body #maincontent #view .cbi-value-description,
:root[data-hp-mode="teal"] body #maincontent #view #service_status span[style*="font-size:0.9em"] {
  text-shadow: 0 1px 2px rgba(0,0,0,.40) !important;
}
:root[data-hp-mode="teal"] body #maincontent #view .cbi-value-title { color: #eafffb !important; -webkit-text-fill-color: #eafffb !important; }
:root[data-hp-mode="teal"] body #maincontent #view > .cbi-map > h2 { color: #eafffb !important; text-shadow: 0 2px 8px rgba(0,0,0,.45) !important; }

/* 超长订阅地址的根因：分区容器是 display:table，会按内容扩宽（max-width 对表格无效） */
html body #maincontent #view .cbi-section-node, html body #maincontent #view .cbi-section-node-tabbed { display: flow-root !important; width: auto !important; max-width: 100% !important; min-width: 0 !important; box-sizing: border-box; }
html body #maincontent #view .cbi-section-node > div, html body #maincontent #view .cbi-section-node [data-tab] { min-width: 0 !important; max-width: 100% !important; }

/* HP_NODE_PILL：当前节点 = 空心渐变描边胶囊（#be93c5→#7bc6cc），字色跟延迟一致（<800ms 绿 / <1500ms 黄 / 其余和测速未通过 红）；
   延迟 = 同款空心渐变胶囊 + 渐变发光描边，数字加粗、字色跟延迟状态（绿 / 黄 / 红，和节点名同色）。描边用遮罩挖空的伪元素画，胶囊本身透明。 */
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] { --hpg: linear-gradient(to right, #be93c5, #7bc6cc); line-height: 2; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > strong, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay), html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay {
  position: relative; display: inline-block; isolation: isolate; vertical-align: baseline;
  border: 0 !important; border-radius: 999px !important; background: transparent !important; box-shadow: none !important;
}
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > strong::before, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)::before, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay::before, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)::after, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay::after {
  content: ""; position: absolute; inset: 0; border-radius: inherit; padding: 1.6px; pointer-events: none;
  background: var(--hpg); -webkit-mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0); -webkit-mask-composite: xor; mask: linear-gradient(#000 0 0) content-box exclude, linear-gradient(#000 0 0);
}
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)::after, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay::after { inset: -2px; padding: 3.5px; filter: blur(5px); opacity: 1; z-index: -1; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > strong {
  margin: 0 2px 0 6px; padding: 1px 13px; font-weight: 700 !important; text-shadow: none !important;
}
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay), html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay {
  margin-left: 8px !important; padding: 0 11px !important; font-weight: 900 !important; letter-spacing: .2px; font-variant-numeric: tabular-nums;
  box-shadow: -3px 0 10px -3px rgba(190,147,197,.9), 3px 0 10px -3px rgba(123,198,204,.95) !important;
}
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay) { background-image: none !important; text-shadow: none !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="16a34a"] { color: #12b85a !important; -webkit-text-fill-color: #12b85a !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="d97706"] { color: #e09a00 !important; -webkit-text-fill-color: #e09a00 !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="dc2626"] { color: #f04848 !important; -webkit-text-fill-color: #f04848 !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="16a34a"] { color: #3dff8f !important; -webkit-text-fill-color: #3dff8f !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="d97706"] { color: #ffd43b !important; -webkit-text-fill-color: #ffd43b !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay)[style*="dc2626"] { color: #ff6b6b !important; -webkit-text-fill-color: #ff6b6b !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay { text-shadow: none !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="16a34a"]) > strong { color: #12b85a !important; -webkit-text-fill-color: #12b85a !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="d97706"]) > strong { color: #e09a00 !important; -webkit-text-fill-color: #e09a00 !important; }
html body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="dc2626"]) > strong, html body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span.hp-nodelay) > strong, html body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay { color: #f04848 !important; -webkit-text-fill-color: #f04848 !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="16a34a"]) > strong { color: #3dff8f !important; -webkit-text-fill-color: #3dff8f !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="d97706"]) > strong { color: #ffd43b !important; -webkit-text-fill-color: #ffd43b !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span[style*="dc2626"]) > strong, :root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"]:has(> span.hp-nodelay) > strong, :root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay { color: #ff6b6b !important; -webkit-text-fill-color: #ff6b6b !important; }
:root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > strong, :root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span.hp-nodelay, :root[data-hp-mode="teal"] body #maincontent #view p#service_status span[style*="font-size:0.9em"] > span[style*="font-weight:bold"]:not(.hp-nodelay) { text-shadow: 0 0 6px currentColor !important; }
`;
		(document.head || document.documentElement).appendChild(stN);
	}
	document.addEventListener('mouseover', (ev) => {
		const sp = ev.target && ev.target.closest && ev.target.closest('.cbi-dynlist>.item>span');
		if (sp && !sp.title && sp.scrollWidth > sp.clientWidth) sp.title = '点击展开全文';
	}, { passive: true });
	/* HP_DYNLIST_WRAP：超长订阅地址默认单行省略，点一下换行显示全文，再点收回。
	 * 限宽按“视口右边缘 - 列表左边缘”算成像素：主题给的 max-width:100% 是相对父元素，父元素自己被撑宽就失效。 */
	if (!document.getElementById('hp-dlwrap-css')) {
		const st2 = document.createElement('style');
		st2.id = 'hp-dlwrap-css';
		st2.textContent = [
			'html body #view .cbi-dynlist{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item>span{display:block !important;flex:0 1 auto !important;min-width:0 !important;max-width:100% !important;overflow:hidden !important;text-overflow:ellipsis !important;white-space:nowrap !important;cursor:pointer}',
			'html body #view .cbi-dynlist>.item.hp-wrap{border-radius:16px !important;height:auto !important}',
			'html body #view .cbi-dynlist>.item.hp-wrap>span{white-space:normal !important;word-break:break-all !important;overflow-wrap:anywhere !important;text-overflow:clip !important;line-height:1.45}',
			'html body #view .cbi-dynlist>.add-item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.add-item>input{min-width:0 !important;text-overflow:ellipsis}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st2);
	}
	const hpClampDyn = () => {
		const vw = document.documentElement.clientWidth || window.innerWidth || 0;
		if (!vw) return;
		document.querySelectorAll('#view .cbi-dynlist').forEach((dl) => {
			/* 隐藏标签页里的列表量不到位置（left=0），先跳过，切到该标签时再算 */
			if (!dl.offsetParent || !dl.getBoundingClientRect().width) return;
			const left = dl.getBoundingClientRect().left + (window.scrollX || 0) - (document.documentElement.scrollLeft || 0);
			const max = Math.max(180, Math.floor(vw - Math.max(0, left) - 28));
			if (dl.__hpMax !== max) { dl.__hpMax = max; dl.style.setProperty('--hp-dlmax', max + 'px'); }
		});
	};
	let hpClampQ = false;
	const hpClampSoon = () => { if (hpClampQ) return; hpClampQ = true; requestAnimationFrame(() => { hpClampQ = false; try { hpClampDyn(); } catch (e) {} }); };
	window.addEventListener('resize', hpClampSoon, { passive: true });
	document.addEventListener('click', (ev) => { if (ev.target && ev.target.closest && ev.target.closest('.cbi-tabmenu')) setTimeout(hpClampSoon, 50); }, true);
	document.addEventListener('cbi-dynlist-change', hpClampSoon, true);
	const hpWatchView = () => {
		const v = document.getElementById('view');
		if (!v || v.__hpDlWatch || !window.MutationObserver) return;
		v.__hpDlWatch = true;
		new MutationObserver(hpClampSoon).observe(v, { childList: true, subtree: true });
		hpClampSoon();
	};
	if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpWatchView); else hpWatchView();
	setTimeout(hpWatchView, 800);
	document.addEventListener('click', (ev) => {
		const it = ev.target && ev.target.closest && ev.target.closest('#view .cbi-dynlist>.item');
		const sp = it && it.querySelector(':scope>span');
		if (!sp) return;
		/* 右侧 ✕ 区域交给原版删除 */
		const aw = parseFloat(getComputedStyle(it, '::after').width) || 44;
		if (it.getBoundingClientRect().right - ev.clientX <= aw) return;
		if (!it.classList.contains('hp-wrap') && sp.scrollWidth <= sp.clientWidth + 1) return;
		it.classList.toggle('hp-wrap');
	}, true);
	/* HP_RAINBOW：面板上没选中的文字块都套多色 3D 线框（选中的保持原样：标签页当前项、已选订阅组卡片）。 */
	if (!document.getElementById('hp-rainbow-css')) {
		const st3 = document.createElement('style');
		st3.id = 'hp-rainbow-css';
		const pal = [ [ '#ff4d6d', '#ffb703' ], [ '#06d6a0', '#4cc9f0' ], [ '#7b2ff7', '#f72585' ], [ '#fb5607', '#ffbe0b' ],
			[ '#3a86ff', '#8338ec' ], [ '#2ec4b6', '#e71d36' ], [ '#ff006e', '#3a86ff' ], [ '#80ed99', '#ff9f1c' ] ];
		/* HP_ONELINE：单线贴边（不再是 彩线 + 白缝 + 彩线 的三层框） */
		const ring = 'border:2px solid var(--hpa) !important;box-shadow:0 6px 14px -9px rgba(0,0,0,.45) !important';
		const rows = [];
		const P = 'html body #maincontent #view ';
		const tabs = 'html body #maincontent .cbi-tabmenu>li:not(.cbi-tab):not(.active)>a,html body #maincontent ul.tabs>li:not(.active):not(.selected)>a';
		const targets = [
			P + '.cbi-map-descr', P + '#service_status span[style*="font-size:0.9em"]',
			P + '.cbi-value-title', P + '.hp-us summary', P + '.hp-us .hp-us-help', P + '.hp-us-group:not(.on)', tabs
		];
		rows.push(targets.join(',') + '{' + ring + ';transition:box-shadow .2s,transform .2s}');
		rows.push(P + '.cbi-map-descr{--hpa:' + pal[0][0] + ';--hpb:' + pal[0][1] + ';border-radius:14px !important;padding:6px 14px !important;display:inline-block !important}');
		rows.push(P + '#service_status{--hpa:' + pal[1][0] + ';--hpb:' + pal[1][1] + '}');
		rows.push(P + '#service_status span[style*="font-size:0.9em"]{--hpa:' + pal[3][0] + ';--hpb:' + pal[3][1] + ';display:inline-block;margin-top:8px;padding:3px 12px;border-radius:999px}');
		rows.push(P + '.cbi-value-title{align-self:center;padding:4px 12px !important;margin-right:14px !important;border-radius:999px;background:linear-gradient(180deg,rgba(255,255,255,.9),rgba(228,240,252,.75)) !important}');
		rows.push(P + '.hp-us summary{--hpa:' + pal[4][0] + ';--hpb:' + pal[4][1] + ';border-radius:999px !important}');
		rows.push(P + '.hp-us .hp-us-help{--hpa:' + pal[5][0] + ';--hpb:' + pal[5][1] + ';border-radius:999px !important}');
		rows.push(tabs + '{border-radius:999px !important}');
		rows.push('html body #maincontent .cbi-tabmenu,html body #maincontent ul.tabs{gap:14px 12px !important;padding:9px 11px !important}');
		for (let i = 0; i < pal.length; i++) {
			const v = '--hpa:' + pal[i][0] + ';--hpb:' + pal[i][1];
			const n = ':nth-child(' + pal.length + 'n+' + (i + 1) + ')';
			rows.push('html body #maincontent .cbi-tabmenu>li' + n + '>a,html body #maincontent ul.tabs>li' + n + '>a{' + v + '}');
			rows.push(P + '.hp-us-group' + n + '{' + v + '}');
			rows.push(P + '.cbi-value' + n + ' > .cbi-value-title{' + v + '}');
		}
		rows.push(P + '.hp-us-group:not(.on):hover,' + tabs.split(',').map((x) => x.replace('>a', ':hover>a')).join(',') + '{transform:translateY(-2px)}');
		st3.textContent = rows.join('\n');
		(document.head || document.documentElement).appendChild(st3);
	}
	/* HP_ONELINE：所有胶囊 / 卡片 / 按钮 / 徽标统一单线贴边；去掉多余外框；文字不叠影 */
	if (!document.getElementById('hp-oneline-css')) {
		const st4 = document.createElement('style');
		st4.id = 'hp-oneline-css';
		const C = [ '#3a86ff', '#ff4d6d', '#06d6a0', '#f5a524', '#7b2ff7', '#12bfc4', '#ff7a45', '#e0409a' ];
		const P = 'html body #maincontent #view ';
		const r = [
			/* 二级标签栏（路由设置 / DNS 设置…）外面的大框去掉 */
			'html body #maincontent #view ul.cbi-tabmenu{background:none !important;border:0 !important;box-shadow:none !important;padding:4px 2px !important;backdrop-filter:none !important}',
			/* 状态行（运行中 + 切换开关）外面的长方框去掉 */
			P + '#service_status{box-shadow:none !important;border:0 !important;outline:0 !important}',
			/* 选中的订阅组卡片 / 选中的标签：同样单线，不叠光圈 */
			P + '.hp-us-group.on{border:2px solid #1f7ae0 !important}',
			'html body #maincontent .cbi-tabmenu>li.cbi-tab>a{border:2px solid #4f5bd5 !important}',
			/* 状态页分区标题（连接检查 / 资源管理）：紧凑胶囊 */
			P + '.cbi-section>h3:not([name]){display:inline-block !important;width:auto !important}',
			/* 按钮：单线贴边，颜色跟所在行 */
			P + '.cbi-button,html body #maincontent .cbi-page-actions .cbi-button{border:2px solid color-mix(in srgb,var(--hb,var(--hc,#3a86ff)) 85%,#000) !important}',
			P + '.cbi-button-negative,' + P + '.cbi-button-remove,' + P + '.cbi-button-reset,html body #maincontent .cbi-page-actions .cbi-button-reset{--hb:#e5484d}',
			'html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply,html body #maincontent .cbi-page-actions .cbi-dropdown{--hb:#1f7ae0}',
			/* 状态页徽标（未检查 / 版本号）：单线贴边 */
			P + 'output strong[style*="color:green"]{border:2px solid #12a150 !important}',
			P + 'output strong[style*="color:gray"]{border:2px solid #8aa0b8 !important}',
			P + 'output strong[style*="color:red"]{border:2px solid #e5484d !important}',
			/* 顶部面包屑 / 页面标签（主题用内联样式画的胶囊）：用贴边描边盖住原来的白边 */
			'html body .vt-crumbs [data-hpc],html body .vt-pagetabs [data-hpc]{outline:2px solid var(--ho,#3a86ff) !important;outline-offset:-1px !important}',
			'html body .vt-crumbs [data-hpc="a"],html body .vt-pagetabs [data-hpc="a"]{--ho:#1668c7}',
			/* 面包屑当前页按钮：悬停 / 点开下拉时主题会给外层按钮刷一块白底（胶囊外面多出一个白方块） */
			'html body .vt-crumbs .vt-crumb-current,html body .vt-crumbs .vt-crumb-current:hover,html body .vt-crumbs .vt-crumb-current:focus,html body .vt-crumbs .vt-crumb-current:focus-visible,html body .vt-crumbs .vt-crumb-current:active,html body .vt-crumbs .vt-crumb-current[aria-expanded="true"]{background:transparent !important;box-shadow:none !important;outline:0 !important}',
			'html body .vt-crumbs .vt-crumb-current:hover>[data-hpc],html body .vt-crumbs .vt-crumb-current[aria-expanded="true"]>[data-hpc]{filter:brightness(1.08)}',
			/* 实心按钮（蓝 / 红）用同色系深一档的线，不配撞色 */
			P + '.hp-us .cbi-button-action{--hb:#1f7ae0}',
			P + '.hp-us .cbi-button-negative{--hb:#e5484d}',
			/* 极光青下日志标题看不清 */
			':root[data-hp-mode="teal"] body #maincontent #view h3[name]{color:#eafffb !important;-webkit-text-fill-color:#eafffb !important;text-shadow:0 1px 2px rgba(0,0,0,.4) !important}'
		];
		for (let i = 0; i < 4; i++) {
			r.push('html body .vt-pagetabs>a[data-hpc="i"]:nth-of-type(4n+' + (i + 1) + '),html body .vt-crumbs>a[data-hpc="i"]:nth-of-type(4n+' + (i + 1) + '){--ho:' + C[i + 1] + '}');
			r.push(P + 'h3[name] .cbi-button:nth-of-type(4n+' + (i + 1) + '),' + P + '.hp-us .cbi-button:not(.cbi-button-action):not(.cbi-button-negative):nth-of-type(4n+' + (i + 1) + '){--hb:' + C[(i * 2 + 1) % 8] + '}');
		}
		st4.textContent = r.join('\n');
		(document.head || document.documentElement).appendChild(st4);
	}
}
	/* HP_LAYOUT6（2026-12-14 lee 自查 6 项）：横幅/表单全宽、主题开关归位、卡片等高、按钮对比、保存栏不遮挡 */
	if (!document.getElementById('hp-layout6-css')) {
		const st6 = document.createElement('style');
		st6.id = 'hp-layout6-css';
		st6.textContent = [
			/* 2 横幅右半空白：说明/帮助/用途条全宽块级，不再 inline-block 只占左半 */
			'html body #maincontent #view .cbi-map-descr,html body #maincontent #view .hp-us .hp-us-help,html body #maincontent #view .hp-us .hp-us-usage,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-tab-descr{display:block !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .hp-us .hp-us-usage{display:flex !important}',
			'html body #maincontent #view > .cbi-map > h2{display:block !important;width:100% !important;box-sizing:border-box !important}',
			/* 2 表单控件只占左 1/3：字段区吃满剩余宽，文本类控件/下拉/动态列表全宽（勾选/单选/按钮不动） */
			'html body #maincontent #view .cbi-value > .cbi-value-field{flex:1 1 auto !important;min-width:0 !important}',
			'html body #maincontent #view .cbi-value-field input[type=text],html body #maincontent #view .cbi-value-field input[type=password],html body #maincontent #view .cbi-value-field input[type=number],html body #maincontent #view .cbi-value-field input[type=url],html body #maincontent #view .cbi-value-field input[type=search],html body #maincontent #view .cbi-value-field input[type=email],html body #maincontent #view .cbi-value-field input[type=tel],html body #maincontent #view .cbi-value-field select,html body #maincontent #view .cbi-value-field textarea,html body #maincontent #view .cbi-value-field .cbi-dropdown:not(.btn):not([class*="cbi-button"]){width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-dynlist{width:100% !important;max-width:100% !important;align-items:center !important}',
			'html body #maincontent #view .cbi-dynlist > .item{width:auto !important;max-width:100% !important}',
			'html body #maincontent #view .cbi-dynlist > .add-item{width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			/* 2 测速卡下高空白带 */
			'html body #maincontent{padding-bottom:24px !important}',
			'html body #maincontent #view .hp-netq{margin-bottom:16px !important}',
			/* 3 主题开关：归状态行右侧（JS 搬入），浅色标签不发虚 */
			'html body #hp-mode-toggle{position:static !important;float:none !important;flex:none !important;margin:0 0 0 auto !important;opacity:1 !important}',
			':root[data-hp-mode="blue"] body #hp-mode-toggle{background:linear-gradient(180deg,#ffffff,#d6e8f8) !important;border:2px solid #7fb2dd !important;color:#0b2a4a !important;-webkit-text-fill-color:#0b2a4a !important}',
			':root[data-hp-mode="blue"] body #hp-mode-toggle .lb{color:#0b2a4a !important;-webkit-text-fill-color:#0b2a4a !important;font-weight:800 !important;opacity:1 !important;text-shadow:none !important}',
			':root:not([data-hp-mode="blue"]) body #hp-mode-toggle .lb{color:#ffffff !important;-webkit-text-fill-color:#ffffff !important;font-weight:800 !important;opacity:1 !important;text-shadow:0 1px 2px rgba(0,0,0,.45) !important}',
			/* 4 订阅卡同排等高、按钮贴底（空腔只剩中段）、全部订阅组同高、长域名不断硬 */
			'html body #maincontent #view .hp-us-groups{align-items:center !important}',
			'html body #maincontent #view .hp-us-group{height:100% !important;align-self:stretch !important}',
			'html body #maincontent #view .hp-us-group .hp-us-cardbtn{margin-top:auto !important}',
			'html body #maincontent #view .hp-us-group-name{word-break:normal !important;overflow-wrap:anywhere !important}',
			/* 5 浅色主题一键入选/整组移出白字深底、保存按钮强对比 */
			'html body #maincontent #view .hp-us button.hp-us-cardbtn{background:#0b5fa5 !important;border-color:#0b5fa5 !important;color:#fff !important;-webkit-text-fill-color:#fff !important;text-shadow:none !important;opacity:1 !important}',
			'html body #maincontent #view .hp-us button.hp-us-cardbtn.off{background:#b42318 !important;border-color:#b42318 !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply,html body #maincontent .cbi-page-actions .cbi-dropdown{background:linear-gradient(180deg,#1f7ae0,#0b5fa5) !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border:2px solid #084a82 !important;font-weight:800 !important;opacity:1 !important;text-shadow:none !important}',
			'html body #maincontent .cbi-page-actions .cbi-button-reset{background:linear-gradient(180deg,#e5484d,#b42318) !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border:2px solid #8f1d13 !important;font-weight:800 !important;opacity:1 !important}',
			/* 6 保存栏不再悬浮遮挡：回文档流贴页尾，滚动时不盖卡片/按钮/说明 */
			'html body #maincontent .cbi-page-actions{position:static !important;bottom:auto !important;z-index:auto !important;margin-top:14px !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st6);
	}
	/* HP_TABROW（2026-12-14 lee 圈标签行）：全宽均分自适应、选中态清晰、去掉上方大空白，全页面标签统一 */
	if (!document.getElementById('hp-tabrow-css')) {
		const st7 = document.createElement('style');
		st7.id = 'hp-tabrow-css';
		st7.textContent = [
			'html body #maincontent #view ul.cbi-tabmenu,html body #maincontent ul.tabs,html body .vt-pagetabs{display:flex !important;flex-wrap:wrap !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important;gap:10px !important;margin:6px 0 12px !important;padding:0 !important;align-items:center !important}',
			'html body #maincontent #view .cbi-section-node-tabbed,html body #maincontent #view .cbi-section:has(>ul.cbi-tabmenu){padding-top:6px !important;margin-top:0 !important}',
			'html body #maincontent #view .hp-netq + .cbi-section,html body #maincontent #view .hp-netq + div{margin-top:0 !important;padding-top:0 !important}',
			'html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li{flex:1 1 0 !important;min-width:120px !important;margin:0 !important;padding:0 !important;list-style:none !important}',
			'html body .vt-pagetabs>a{flex:1 1 0 !important;min-width:120px !important;height:42px !important;max-height:42px !important;line-height:42px !important;padding:0 16px !important;display:flex !important;align-items:center !important;justify-content:center !important;border-radius:999px !important;white-space:nowrap !important;box-sizing:border-box !important;text-align:center !important}',
			'html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a{display:flex !important;align-items:center !important;justify-content:center !important;width:100% !important;height:42px !important;max-height:42px !important;min-height:42px !important;line-height:42px !important;font-size:15px !important;box-sizing:border-box !important;padding:0 16px !important;text-align:center !important;white-space:nowrap !important;border-radius:999px !important;font-weight:800 !important}',
			'html body #maincontent .cbi-tabmenu>li.cbi-tab>a,html body #maincontent .cbi-tabmenu>li.active>a,html body #maincontent ul.tabs>li.active>a,html body #maincontent ul.tabs>li.selected>a{background:linear-gradient(180deg,#5b7cff,#3346c8) !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border:2px solid #24338f !important;box-shadow:0 6px 16px -6px rgba(51,70,200,.8) !important;opacity:1 !important}',
			'@media (max-width:760px){html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li,html body .vt-pagetabs>a{flex:1 1 30% !important;min-width:0 !important}}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st7);
	}
	/* HP_MAINLABEL（2026-12-14 lee 圈主节点：主要的不明显，要大要醒目；并修复查剩余缺陷） */
	if (!document.getElementById('hp-mainlabel-css')) {
		const st8 = document.createElement('style');
		st8.id = 'hp-mainlabel-css';
		st8.textContent = [
			/* 主要标签：大字、粗、深底亮字，整页统一；不再小字淡胶囊 */
			'html body #maincontent #view .cbi-value{align-items:center !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-value > .cbi-value-title{display:flex !important;align-items:center !important;flex:0 0 clamp(190px,22%,300px) !important;min-height:52px !important;box-sizing:border-box !important;padding:10px 20px !important;margin:0 16px 0 0 !important;border-radius:999px !important;border:2px solid #12bfc4 !important;background:linear-gradient(180deg,#0d4a63,#08344d) !important;color:#eafffb !important;-webkit-text-fill-color:#eafffb !important;font-size:19px !important;font-weight:900 !important;line-height:1.25 !important;letter-spacing:.5px !important;text-shadow:0 1px 2px rgba(0,0,0,.45) !important;box-shadow:0 6px 16px -8px rgba(0,60,80,.75) !important;opacity:1 !important}',
			':root[data-hp-mode="blue"] body #maincontent #view .cbi-value > .cbi-value-title{background:linear-gradient(180deg,#1668c7,#0b4a8f) !important;border-color:#084a82 !important;color:#ffffff !important;-webkit-text-fill-color:#ffffff !important}',
			/* 主节点等关键项（JS 标记）：再大一号、金边金字、一眼看到 */
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex-basis:clamp(220px,24%,330px) !important;min-height:60px !important;padding:12px 22px !important;border:3px solid #ffb703 !important;background:linear-gradient(180deg,#7a4a00,#5c3700) !important;color:#ffe08a !important;-webkit-text-fill-color:#ffe08a !important;font-size:23px !important;box-shadow:0 0 0 2px rgba(255,183,3,.35),0 8px 20px -8px rgba(122,74,0,.9) !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field select,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field input{font-size:19px !important;font-weight:800 !important;min-height:56px !important}',
			/* 分区/页面标题同样大而醒目，但贴合文字宽，不再全宽空胶囊 */
			'html body #maincontent #view > .cbi-map > h2,html body #maincontent #view .cbi-section > h3,html body #maincontent #view .cbi-section > legend{display:inline-flex !important;align-items:center !important;width:fit-content !important;max-width:100% !important;box-sizing:border-box !important;padding:9px 22px !important;border-radius:999px !important;font-size:21px !important;font-weight:900 !important;line-height:1.3 !important}',
			'html body #maincontent #view .cbi-map-descr:empty,html body #maincontent #view .cbi-section-descr:empty,html body #maincontent #view .cbi-tab-descr:empty{display:none !important}',
			/* 说明、帮助、用途条、摘要：大圆角多彩线；卡片/节点行八色轮换细线（lee 色彩胶囊） */
			'html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-tab-descr,html body #maincontent #view .hp-us .hp-us-help,html body #maincontent #view .hp-us .hp-us-usage,html body #maincontent #view .hp-us summary{border-radius:24px !important;border:2px solid var(--hpa,#3a86ff) !important;box-shadow:none !important}',
			'html body #maincontent #view .hp-us summary{padding:10px 18px !important;font-size:18px !important;font-weight:900 !important}',
			'html body #maincontent #view .hp-us-group,html body #maincontent #view .hp-us-node{border:1.5px solid rgba(18,191,196,.55) !important;box-shadow:none !important}',
			'html body #maincontent #view .hp-us-group.on{border:2.5px solid #ffb703 !important}',
			'html body #maincontent #view .hp-us-group.cur{outline:2.5px solid #ff8c00 !important;outline-offset:1px !important}',
			/* 表单右半空白：字段区与控件吃满剩余宽 */
			'html body #maincontent #view .cbi-map,html body #maincontent #view .cbi-section,html body #maincontent #view .cbi-section-node{width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-value > .cbi-value-field{flex:1 1 auto !important;min-width:0 !important;width:auto !important;max-width:none !important}',
			'html body #maincontent #view .cbi-value-field > select,html body #maincontent #view .cbi-value-field > input[type=text],html body #maincontent #view .cbi-value-field > input[type=password],html body #maincontent #view .cbi-value-field > input[type=number],html body #maincontent #view .cbi-value-field > textarea,html body #maincontent #view .cbi-value-field > .cbi-dropdown{width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-value-description{width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			/* 保存栏：回文档流页尾（JS 移到页尾），中段滚动不遮挡 */
			'html body #maincontent .cbi-page-actions{position:static !important;inset:auto !important;transform:none !important;float:none !important;clear:both !important;width:auto !important;max-width:100% !important;z-index:auto !important;margin:18px 0 8px !important;padding:12px 0 4px !important;background:transparent !important;box-shadow:none !important}',
			/* 订阅卡：按内容高不留空腔、列更宽、长域名只在空格/点后自然换行不硬断 */
			'html body #maincontent #view .hp-us-groups{grid-template-columns:repeat(auto-fill,minmax(min(270px,100%),1fr)) !important;align-items:start !important}',
			'html body #maincontent #view .hp-us-group{height:auto !important;min-height:0 !important;align-self:start !important;padding:12px 14px !important;gap:5px !important}',
			'html body #maincontent #view .hp-us-group .hp-us-cardbtn{margin-top:8px !important}',
			'html body #maincontent #view .hp-us-allcard{min-height:118px !important;justify-content:center !important}',
			'html body #maincontent #view .hp-us-group-name{font-size:16px !important;font-weight:800 !important;line-height:1.35 !important;word-break:normal !important;overflow-wrap:normal !important;hyphens:none !important;text-wrap:balance}',
			/* HP_TABPILL：标签横向胶囊不变形——固定适中高、文字垂直居中，不拉成椭圆/方块 */
			'html body #maincontent #view ul.cbi-tabmenu,html body #maincontent ul.tabs,html body .vt-pagetabs{align-items:center !important;align-content:center !important}',
			'html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li{align-self:center !important;height:42px !important;min-height:42px !important;max-height:42px !important}',
			'html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a,html body .vt-pagetabs>a{display:flex !important;align-items:center !important;justify-content:center !important;height:42px !important;min-height:42px !important;max-height:42px !important;padding:0 18px !important;margin:0 !important;line-height:42px !important;font-size:16px !important;font-weight:800 !important;border-radius:999px !important;box-sizing:border-box !important;white-space:nowrap !important;text-align:center !important;vertical-align:middle !important}',
			'html body #maincontent .cbi-tabmenu>li>a>*,html body #maincontent ul.tabs>li>a>*,html body .vt-pagetabs>a>*{display:inline-flex !important;align-items:center !important;height:auto !important;min-height:0 !important;max-height:none !important;line-height:1 !important;margin:0 !important;padding:0 !important;vertical-align:middle !important}',
			'@media (max-width:760px){html body #maincontent #view .cbi-value{flex-wrap:wrap !important}html body #maincontent #view .cbi-value > .cbi-value-title,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex:1 1 100% !important;margin:0 0 8px !important}html body #maincontent #view .cbi-value > .cbi-value-field{flex:1 1 100% !important}}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st8);
	}
	/* HP_UNIFY（2026-12-14 lee 多图：字体模糊、卡片不一、风格不一）：全页面一套设计系统，压过前面所有层 */
	if (!document.getElementById('hp-unify-css')) {
		const st9 = document.createElement('style');
		st9.id = 'hp-unify-css';
		st9.textContent = [
			/* 字体锐利：去文字阴影/滤镜/缩放动画/过重字重/字距，统一字族与行高 */
			'html body #maincontent,html body #maincontent *{text-shadow:none !important;filter:none !important;letter-spacing:0 !important;-webkit-font-smoothing:auto !important;text-rendering:optimizeLegibility !important;font-synthesis:none !important}',
			'html body #maincontent #view,html body #maincontent #view button,html body #maincontent #view input,html body #maincontent #view select,html body #maincontent #view textarea{font-family:"Microsoft YaHei UI","PingFang SC","Noto Sans CJK SC",sans-serif !important}',
			'html body #maincontent #view h2,html body #maincontent #view h3,html body #maincontent #view legend,html body #maincontent #view .cbi-value-title,html body #maincontent #view .cbi-button,html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a{font-weight:700 !important}',
			/* 排版节奏借参考（间距/字级/齐整），色彩胶囊用 lee 的：多彩细线、子弹胶囊全圆角 */
			'html body #maincontent #view{--hp-line:#12bfc4;--hp-ink:#0b2a4a;--hp-card:rgba(255,255,255,.72);--hp-solid:#1668c7}',
			':root[data-hp-mode="teal"] body #maincontent #view{--hp-line:rgba(94,234,212,.55);--hp-ink:#eafffb;--hp-card:rgba(13,61,56,.72);--hp-solid:#0e7c86}',
			'html body #maincontent #view .cbi-section,html body #maincontent #view .hp-netq,html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .hp-us-help,html body #maincontent #view .hp-us-usage{border-radius:18px !important;border:2px solid var(--hpa,#12bfc4) !important;box-shadow:none !important;background-image:none !important}',
			/* 标题一套：19px、贴合文字、平面 */
			'html body #maincontent #view > .cbi-map > h2,html body #maincontent #view .cbi-section > h3,html body #maincontent #view .cbi-section > legend,html body #maincontent #view .hp-us summary{display:inline-flex !important;align-items:center !important;width:fit-content !important;max-width:100% !important;min-height:42px !important;padding:6px 18px !important;border-radius:999px !important;border:2px solid var(--hpa,#12bfc4) !important;background:var(--hp-card) !important;background-image:none !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:19px !important;line-height:1.3 !important;box-shadow:none !important}',
			/* 主要标签醒目不臃肿：18px/700、46px 高、纯色底；主节点 20px 金边 */
			'html body #maincontent #view .cbi-value > .cbi-value-title{display:flex !important;align-items:center !important;flex:0 0 clamp(180px,20%,260px) !important;min-height:46px !important;padding:8px 18px !important;margin:0 14px 0 0 !important;border-radius:999px !important;border:1.5px solid #0b4a8f !important;background:#1668c7 !important;background-image:none !important;color:#fff !important;-webkit-text-fill-color:#fff !important;font-size:18px !important;line-height:1.3 !important;box-shadow:none !important;opacity:1 !important}',
			':root[data-hp-mode="teal"] body #maincontent #view .cbi-value > .cbi-value-title{background:#0e7c86 !important;border-color:rgba(94,234,212,.7) !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex-basis:clamp(200px,22%,290px) !important;min-height:50px !important;border:2px solid #ffb703 !important;background:#7a4a00 !important;background-image:none !important;color:#ffe08a !important;-webkit-text-fill-color:#ffe08a !important;font-size:20px !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field select,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field input{font-size:17px !important;font-weight:700 !important;min-height:48px !important}',
			/* 标签一套：42px 横向子弹胶囊、文字居中、多彩线、选中蓝紫 */
			'html body #maincontent #view ul.cbi-tabmenu,html body #maincontent ul.tabs,html body .vt-pagetabs{display:flex !important;flex-wrap:wrap !important;gap:10px !important;align-items:center !important;margin:6px 0 12px !important;padding:0 !important;background:none !important;border:0 !important;box-shadow:none !important}',
			'html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li{flex:1 1 0 !important;min-width:130px !important;height:42px !important;min-height:42px !important;max-height:42px !important;margin:0 !important;padding:0 !important;align-self:center !important}',
			'html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a,html body .vt-pagetabs>a{display:flex !important;align-items:center !important;justify-content:center !important;width:100% !important;height:42px !important;min-height:42px !important;max-height:42px !important;padding:0 16px !important;margin:0 !important;border-radius:999px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-card,rgba(255,255,255,.72)) !important;background-image:none !important;color:var(--hp-ink,#0b2a4a) !important;-webkit-text-fill-color:var(--hp-ink,#0b2a4a) !important;font-size:16px !important;line-height:1.2 !important;text-align:center !important;white-space:nowrap !important;box-shadow:none !important;opacity:1 !important;box-sizing:border-box !important}',
			'html body #maincontent .cbi-tabmenu>li.cbi-tab>a,html body #maincontent .cbi-tabmenu>li.active>a,html body #maincontent ul.tabs>li.active>a,html body #maincontent ul.tabs>li.selected>a{background:#1668c7 !important;background-image:none !important;border-color:#0b4a8f !important;color:#fff !important;-webkit-text-fill-color:#fff !important;box-shadow:none !important}',
			'html body .vt-crumbs [data-hpc],html body .vt-pagetabs [data-hpc]{outline:2px solid var(--ho,#3a86ff) !important;outline-offset:-1px !important;box-shadow:none !important}',
			/* 按钮一套：42px 子弹胶囊、多彩线；主操作深蓝、危险深红 */
			'html body #maincontent #view .cbi-button,html body #maincontent .cbi-page-actions .cbi-button{display:inline-flex !important;align-items:center !important;justify-content:center !important;min-height:42px !important;padding:6px 18px !important;border-radius:999px !important;border:2px solid var(--hpa,#12bfc4) !important;background:var(--hp-card) !important;background-image:none !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:16px !important;line-height:1.2 !important;box-shadow:none !important;opacity:1 !important;--hb:#3a86ff !important}',
			'html body #maincontent #view .cbi-button-action,html body #maincontent #view .hp-us button.hp-us-cardbtn,html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply{background:#1668c7 !important;background-image:none !important;border-color:#0b4a8f !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body #maincontent #view .cbi-button-negative,html body #maincontent #view .cbi-button-remove,html body #maincontent #view .hp-us button.hp-us-cardbtn.off,html body #maincontent .cbi-page-actions .cbi-button-reset{background:#b42318 !important;background-image:none !important;border-color:#8f1d13 !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			/* 卡片同尺寸：同列宽、同高拉伸、同圆角边框间距、按钮贴底 */
			'html body #maincontent #view .hp-us-groups{display:grid !important;grid-template-columns:repeat(auto-fill,minmax(min(260px,100%),1fr)) !important;gap:12px !important;align-items:stretch !important}',
			'html body #maincontent #view .hp-us-group{display:flex !important;flex-direction:column !important;height:100% !important;min-height:132px !important;align-self:stretch !important;box-sizing:border-box !important;padding:14px 16px !important;gap:6px !important;border-radius:18px !important;border:2px solid var(--hpa,#12bfc4) !important;background:var(--hp-card) !important;background-image:none !important;box-shadow:none !important;outline:none !important}',
			'html body #maincontent #view .hp-us-group.on{border:2px solid #ffb703 !important}',
			'html body #maincontent #view .hp-us-group.cur{outline:2px solid #ff8c00 !important;outline-offset:1px !important}',
			'html body #maincontent #view .hp-us-allcard{min-height:132px !important;justify-content:center !important}',
			'html body #maincontent #view .hp-us-group-name{font-size:16px !important;font-weight:700 !important;line-height:1.35 !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;word-break:normal !important;overflow-wrap:normal !important;hyphens:none !important}',
			'html body #maincontent #view .hp-us-group .hp-us-cardbtn{align-self:flex-start !important;margin-top:auto !important;min-height:38px !important;padding:5px 18px !important;border-radius:999px !important;font-size:15px !important}',
			'html body #maincontent #view .hp-us-node{border-radius:999px !important;border:2px solid var(--hpa,#12bfc4) !important;background:var(--hp-card) !important;background-image:none !important;box-shadow:none !important}',
			/* 输入框与说明：清晰、不臃肿 */
			'html body #maincontent #view .cbi-value-field input,html body #maincontent #view .cbi-value-field select,html body #maincontent #view .cbi-value-field textarea{font-size:16px !important;font-weight:600 !important;line-height:1.4 !important;border-radius:18px !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-value-description{font-size:14px !important;font-weight:400 !important;line-height:1.5 !important;opacity:1 !important}',
			'@media (max-width:760px){html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li{flex:1 1 30% !important;min-width:0 !important}html body #maincontent #view .cbi-value{flex-wrap:wrap !important}html body #maincontent #view .cbi-value > .cbi-value-title,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex:1 1 100% !important;margin:0 0 8px !important}}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st9);
	}
	/* HP_COLORCAPSULE（2026-12-14 lee 纠正：保留我的色彩、胶囊）：
	   只借参考仓库的排版节奏（间距 8/12/16、字级 14/16/20、卡片齐整、数字等宽、字体清晰），
	   不用安静控制台灰白单色；恢复 lee 多彩配色（八色轮换细线）+ 子弹胶囊（标签/标题/按钮/徽标全圆角）。
	   字体清晰保留：无文字阴影、字重不超 700（主节点除外醒目）、无缩放滤镜。 */
	if (!document.getElementById('hp-colorcapsule-css')) {
		const st10 = document.createElement('style');
		st10.id = 'hp-colorcapsule-css';
		const CC = [ '#3a86ff', '#ff4d6d', '#06d6a0', '#f5a524', '#7b2ff7', '#12bfc4', '#ff7a45', '#e0409a' ];
		const rot = [];
		for (let i = 0; i < CC.length; i++) {
			const n = ':nth-child(' + CC.length + 'n+' + (i + 1) + ')';
			rot.push('html body #maincontent .cbi-tabmenu>li' + n + '>a,html body #maincontent ul.tabs>li' + n + '>a{--hpa:' + CC[i] + '}');
			rot.push('html body #maincontent #view .hp-us-group' + n + '{--hpa:' + CC[i] + '}');
			rot.push('html body #maincontent #view .cbi-value' + n + ' > .cbi-value-title{--hpa:' + CC[i] + '}');
			rot.push('html body #maincontent #view .hp-netq-card' + n + '{--hpa:' + CC[i] + '}');
			rot.push('html body #maincontent #view .hp-us-node' + n + '{--hpa:' + CC[i] + '}');
		}
		st10.textContent = [
			/* 排版节奏（借参考）：正文14/标题16/大数字20，间距8/12/16，数字等宽 */
			'html body #maincontent #view{--hp-ink:#0b2a4a;--hp-muted:#33506e;--hp-card:rgba(255,255,255,.82);--hp-wash:rgba(228,240,252,.75);font-size:14px !important;line-height:1.5 !important;color:var(--hp-ink) !important}',
			':root[data-hp-mode="teal"] body #maincontent #view{--hp-ink:#eafffb;--hp-muted:#bfe8dc;--hp-card:rgba(13,61,56,.82);--hp-wash:rgba(10,53,50,.75)}',
			'html body #maincontent #view .cbi-value-description,html body #maincontent #view .hp-us-group-sub,html body #maincontent #view .hp-netq-note,html body #maincontent #view .hp-us-help{font-size:13px !important;font-weight:400 !important;line-height:1.55 !important;color:var(--hp-muted) !important;-webkit-text-fill-color:var(--hp-muted) !important}',
			'html body #maincontent #view .hp-netq-card b,html body #maincontent #view .hp-netq-ip,html body #maincontent #view td{font-variant-numeric:tabular-nums !important}',
			/* 分区：多彩细线卡，内边距/间距按参考节奏 */
			'html body #maincontent #view .cbi-section,html body #maincontent #view .hp-netq{border-radius:18px !important;border:2px solid #12bfc4 !important;background:var(--hp-card) !important;box-shadow:0 6px 16px -10px rgba(0,60,80,.55) !important;padding:16px 18px !important;margin:0 0 12px !important}',
			'html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-tab-descr,html body #maincontent #view .hp-us-help,html body #maincontent #view .hp-us-usage{border-radius:24px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-wash) !important;box-shadow:none !important;padding:10px 18px !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important}',
			'html body #maincontent #view .hp-us-usage-k{border-radius:999px !important;background:#f5a524 !important;color:#4a2c00 !important;-webkit-text-fill-color:#4a2c00 !important;font-size:12.5px !important;font-weight:700 !important;padding:2px 12px !important}',
			'html body #maincontent #view .hp-us-usage-v{font-size:16px !important;font-weight:700 !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important}',
			/* 标题：子弹胶囊，多彩线 */
			'html body #maincontent #view > .cbi-map > h2,html body #maincontent #view .cbi-section > h3,html body #maincontent #view .cbi-section > legend,html body #maincontent #view .hp-us summary,html body #maincontent #view .hp-netq-head h3{display:inline-flex !important;align-items:center !important;width:fit-content !important;max-width:100% !important;min-height:40px !important;padding:6px 20px !important;border:2px solid var(--hpa,#7b2ff7) !important;border-radius:999px !important;background:var(--hp-wash) !important;box-shadow:none !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:16px !important;font-weight:700 !important;line-height:1.3 !important}',
			'html body #maincontent #view > .cbi-map > h2{--hpa:#3a86ff;font-size:20px !important}',
			/* 表单标签：子弹胶囊八色轮换；主节点金边金字大醒目 */
			'html body #maincontent #view .cbi-value{align-items:center !important;gap:0 !important;margin:0 0 8px !important}',
			'html body #maincontent #view .cbi-value > .cbi-value-title{display:flex !important;align-items:center !important;flex:0 0 clamp(180px,20%,260px) !important;min-height:46px !important;padding:8px 20px !important;margin:0 14px 0 0 !important;border-radius:999px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-wash) !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:17px !important;font-weight:700 !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex-basis:clamp(200px,22%,290px) !important;min-height:52px !important;border:3px solid #ffb703 !important;background:linear-gradient(180deg,#7a4a00,#5c3700) !important;color:#ffe08a !important;-webkit-text-fill-color:#ffe08a !important;font-size:21px !important;font-weight:800 !important;box-shadow:0 0 0 2px rgba(255,183,3,.35) !important}',
			/* 输入：胶囊圆角，行色细线，聚焦青环 */
			'html body #maincontent #view .cbi-value-field input,html body #maincontent #view .cbi-value-field select,html body #maincontent #view .cbi-value-field textarea,html body #maincontent #view .cbi-dropdown{min-height:42px !important;padding:7px 16px !important;border-radius:999px !important;border:2px solid var(--hc,#3b9cff) !important;background:var(--hp-card) !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:15px !important;font-weight:600 !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-value-field textarea{border-radius:18px !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field select,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-field input{min-height:50px !important;font-size:17px !important;font-weight:700 !important;border-color:#ffb703 !important}',
			'html body #maincontent #view .cbi-value-field input:focus,html body #maincontent #view .cbi-value-field select:focus,html body #maincontent #view .cbi-value-field textarea:focus{border-color:#12bfc4 !important;outline:2px solid rgba(18,191,196,.35) !important;outline-offset:0 !important}',
			/* 标签：子弹胶囊八色轮换线，选中蓝紫渐变白字，居中不变形 */
			'html body #maincontent #view ul.cbi-tabmenu,html body #maincontent ul.tabs,html body .vt-pagetabs{gap:10px !important;margin:6px 0 12px !important}',
			'html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a,html body .vt-pagetabs>a{height:42px !important;min-height:42px !important;max-height:42px !important;border-radius:999px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-wash) !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:15px !important;font-weight:700 !important;box-shadow:none !important}',
			'html body #maincontent .cbi-tabmenu>li.cbi-tab>a,html body #maincontent .cbi-tabmenu>li.active>a,html body #maincontent ul.tabs>li.active>a,html body #maincontent ul.tabs>li.selected>a{background:linear-gradient(180deg,#5b7cff,#3346c8) !important;border-color:#24338f !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body .vt-crumbs [data-hpc],html body .vt-pagetabs [data-hpc]{outline:2px solid var(--ho,#3a86ff) !important;outline-offset:-1px !important;border-radius:999px !important;box-shadow:none !important}',
			/* 按钮：子弹胶囊多彩线；主操作深蓝白字、危险深红白字 */
			'html body #maincontent #view .cbi-button,html body #maincontent .cbi-page-actions .cbi-button{min-height:42px !important;padding:6px 20px !important;border-radius:999px !important;border:2px solid var(--hb,#3a86ff) !important;background:var(--hp-wash) !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:15px !important;font-weight:700 !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-button-action,html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply{background:linear-gradient(180deg,#1f7ae0,#0b5fa5) !important;border-color:#084a82 !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body #maincontent #view .cbi-button-negative,html body #maincontent #view .cbi-button-remove,html body #maincontent .cbi-page-actions .cbi-button-reset{background:linear-gradient(180deg,#e5484d,#b42318) !important;border-color:#8f1d13 !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			/* 订阅卡/节点行：同尺寸齐整（借参考），八色轮换细线，选中金边、当前橙描边 */
			'html body #maincontent #view .hp-us-groups{gap:12px !important}',
			'html body #maincontent #view .hp-us-group{min-height:132px !important;padding:14px 16px !important;gap:6px !important;border-radius:18px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-card) !important;box-shadow:none !important;outline:none !important;transform:none !important}',
			'html body #maincontent #view .hp-us-group.on{border:3px solid #ffb703 !important;background:rgba(255,183,3,.14) !important}',
			'html body #maincontent #view .hp-us-group.cur{outline:2.5px solid #ff8c00 !important;outline-offset:1px !important}',
			'html body #maincontent #view .hp-us-allcard{min-height:132px !important}',
			'html body #maincontent #view .hp-us-group-name{font-size:16px !important;font-weight:700 !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important}',
			'html body #maincontent #view .hp-us-group-warn{color:#b06a00 !important;-webkit-text-fill-color:#b06a00 !important;font-weight:700 !important}',
			'html body #maincontent #view .hp-us button.hp-us-cardbtn{min-height:38px !important;padding:5px 18px !important;border-radius:999px !important;border:2px solid #084a82 !important;background:#0b5fa5 !important;color:#fff !important;-webkit-text-fill-color:#fff !important;font-size:15px !important;font-weight:700 !important;box-shadow:none !important}',
			'html body #maincontent #view .hp-us button.hp-us-cardbtn.off{border-color:#8f1d13 !important;background:#b42318 !important;color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body #maincontent #view .hp-us-node{border-radius:999px !important;border:2px solid var(--hpa,#3a86ff) !important;background:var(--hp-card) !important;box-shadow:none !important;color:var(--hp-ink) !important;padding:7px 16px !important}',
			'html body #maincontent #view .hp-us-node.sel{border-color:#ffb703 !important;background:rgba(255,183,3,.16) !important}',
			'html body #maincontent #view .hp-us-flag{border-radius:999px !important;font-size:12px !important;font-weight:700 !important;padding:1px 10px !important;border:1.5px solid currentColor !important}',
			'html body #maincontent #view .hp-us-flag.cn{color:#c5221f !important}',
			'html body #maincontent #view .hp-us-flag.dup{color:#b06a00 !important;background:rgba(245,165,36,.16) !important}',
			/* 测速卡：数字20等宽优先，多彩线卡，状态绿/琥珀/红 */
			'html body #maincontent #view .hp-netq-group{font-size:13px !important;font-weight:700 !important;color:var(--hp-muted) !important;margin:14px 0 8px !important}',
			'html body #maincontent #view .hp-netq-grid{gap:12px !important}',
			'html body #maincontent #view .hp-netq .hp-netq-card{min-height:68px !important;padding:12px 16px !important;border-radius:18px !important;border:2px solid var(--hpa,#12bfc4) !important;background:var(--hp-card) !important;box-shadow:none !important;color:var(--hp-ink) !important}',
			'html body #maincontent #view .hp-netq .hp-netq-card.selected{border-color:#06d6a0 !important;background:rgba(6,214,160,.14) !important}',
			'html body #maincontent #view .hp-netq-card strong{font-size:14px !important;font-weight:700 !important;color:var(--hp-ink) !important}',
			'html body #maincontent #view .hp-netq-card small{font-size:12px !important;color:var(--hp-muted) !important}',
			'html body #maincontent #view .hp-netq-card b{font-size:20px !important;font-weight:700 !important;white-space:nowrap !important;color:var(--hp-ink) !important}',
			'html body #maincontent #view .hp-netq-card .good{color:#0a9d58 !important}',
			'html body #maincontent #view .hp-netq-card .warn{color:#b06a00 !important}',
			'html body #maincontent #view .hp-netq-card .blue{color:#2d6cdf !important}',
			'html body #maincontent #view .hp-netq-card .bad{color:#c5221f !important}',
			'html body #maincontent #view .hp-netq-card .muted{color:var(--hp-muted) !important;font-size:13px !important}',
			'html body #maincontent #view .hp-netq-ip{color:var(--hp-ink) !important;font-weight:700 !important}',
			'html body #maincontent #view .hp-netq button,html body #maincontent #view .hp-netq a.hp-netq-btn{border-radius:999px !important;border:2px solid #12bfc4 !important;background:var(--hp-wash) !important;color:var(--hp-ink) !important;box-shadow:none !important;font-size:13px !important;font-weight:700 !important;padding:6px 16px !important}',
			'html body #maincontent #view .hp-netq-path{border-radius:24px !important;border:2px solid #7b2ff7 !important;background:var(--hp-wash) !important;color:var(--hp-muted) !important;font-size:12.5px !important}',
			/* 表格：彩线表头胶囊感，行细线，数字等宽 */
			'html body #maincontent #view table th{background:var(--hp-wash) !important;color:var(--hp-ink) !important;-webkit-text-fill-color:var(--hp-ink) !important;font-size:13px !important;font-weight:700 !important;border-bottom:2px solid #12bfc4 !important;padding:8px 12px !important}',
			'html body #maincontent #view table td{background:transparent !important;color:var(--hp-ink) !important;border-bottom:1px solid rgba(18,191,196,.35) !important;padding:8px 12px !important;font-size:14px !important}',
			/* 主题开关：胶囊多彩线 */
			'html body #hp-mode-toggle{border-radius:999px !important;border:2px solid #12bfc4 !important;background:var(--hp-wash,#e4f0fc) !important;box-shadow:none !important}',
			'html body #hp-mode-toggle .lb{font-size:13px !important;font-weight:700 !important}',
			'@media (max-width:760px){html body #maincontent #view .cbi-section,html body #maincontent #view .hp-netq{padding:12px !important}html body #maincontent #view .cbi-value > .cbi-value-title,html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{flex:1 1 100% !important;margin:0 0 8px !important}}'
		].concat(rot).join('\n');
		(document.head || document.documentElement).appendChild(st10);
	}
	/* HP_AUDIT_FIX（2026-12-14 全面自查）：开关看得见、保存按钮高对比、行高紧凑、去重复胶囊 */
	if (!document.getElementById('hp-audit-css')) {
		const stA = document.createElement('style');
		stA.id = 'hp-audit-css';
		stA.textContent = [
			/* 启用开关：原 input 通用胶囊样式把勾选框撑成空心椭圆、勾看不见。改真开关：灰=关、绿=开、圆钮位置一眼分明 */
			'html body #maincontent #view .cbi-value-field input[type=checkbox]{appearance:none !important;-webkit-appearance:none !important;width:54px !important;min-width:54px !important;height:30px !important;min-height:30px !important;padding:0 !important;margin:4px 10px 4px 0 !important;border-radius:999px !important;border:2px solid #7d93a8 !important;background:#d7e1ea !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;box-shadow:none !important}',
			'html body #maincontent #view .cbi-value-field input[type=checkbox]::after{content:"" !important;display:block !important;position:absolute !important;top:2px !important;left:2px !important;width:22px !important;height:22px !important;border-radius:50% !important;background:#fff !important;border:2px solid #7d93a8 !important;transition:left .15s !important}',
			'html body #maincontent #view .cbi-value-field input[type=checkbox]:checked{background:#0a9d58 !important;border-color:#067a44 !important}',
			'html body #maincontent #view .cbi-value-field input[type=checkbox]:checked::after{left:24px !important;border-color:#067a44 !important}',
			'html body #maincontent #view .cbi-value-field input[type=radio]{appearance:auto !important;-webkit-appearance:auto !important;width:20px !important;height:20px !important;min-height:20px !important;padding:0 !important;accent-color:#0b5fa5 !important;vertical-align:middle !important}',
			/* 保存/保存并应用：深蓝实底白粗字，含下拉拆分按钮与禁用态，不再白字浅底 */
			'html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply,html body #maincontent .cbi-page-actions .cbi-dropdown,html body #maincontent .cbi-page-actions .cbi-dropdown>ul>li,html body #maincontent #view .cbi-button-apply{background:#0b4a8f !important;background-image:none !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border:2px solid #06335f !important;font-weight:800 !important;opacity:1 !important;text-shadow:none !important}',
			'html body #maincontent .cbi-page-actions .cbi-button-save *,html body #maincontent .cbi-page-actions .cbi-button-apply *,html body #maincontent .cbi-page-actions .cbi-dropdown *{color:#fff !important;-webkit-text-fill-color:#fff !important}',
			'html body #maincontent .cbi-page-actions .cbi-button-save:disabled,html body #maincontent .cbi-page-actions .cbi-button-apply:disabled{background:#5b7d9e !important;color:#fff !important;-webkit-text-fill-color:#fff !important;opacity:1 !important}',
			'html body #maincontent .cbi-page-actions .cbi-button-reset{background:#a11d12 !important;background-image:none !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border:2px solid #6e120a !important;font-weight:800 !important;opacity:1 !important}',
			/* 行高紧凑：标签/输入/表格行收紧，空白减少，主要标签仍醒目 */
			'html body #maincontent #view .cbi-value{margin:0 0 4px !important;padding:2px 0 !important}',
			'html body #maincontent #view .cbi-value > .cbi-value-title{min-height:38px !important;padding:5px 18px !important;font-size:15.5px !important}',
			'html body #maincontent #view .cbi-value.hp-main-row > .cbi-value-title.hp-main-label{min-height:46px !important;font-size:20px !important}',
			'html body #maincontent #view .cbi-value-field input:not([type=checkbox]):not([type=radio]),html body #maincontent #view .cbi-value-field select,html body #maincontent #view .cbi-dropdown{min-height:38px !important;padding:5px 16px !important}',
			'html body #maincontent #view .cbi-section{padding:12px 16px !important;margin:0 0 10px !important}',
			'html body #maincontent #view table td{padding:5px 10px !important}',
			'html body #maincontent #view table th{padding:6px 10px !important}',
			'html body #maincontent #view .cbi-value-description{margin-top:2px !important}',
			/* 名称/服务双胶囊重复：JS 标记的重复格只留一份 */
			'html body #maincontent #view .hp-dup-hide{display:none !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stA);
		/* 表格行里相邻两格文字完全相同（名称=服务）时藏掉后一份胶囊 */
		const hpDedup = () => {
			document.querySelectorAll('#view table tr').forEach((tr) => {
				const cells = tr.querySelectorAll(':scope > td');
				for (let i = 1; i < cells.length; i++) {
					const a = (cells[i-1].textContent || '').trim(), b = (cells[i].textContent || '').trim();
					if (a && a === b && a.length <= 40) cells[i].classList.add('hp-dup-hide');
				}
			});
		};
		if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpDedup); else hpDedup();
		setTimeout(hpDedup, 600); setTimeout(hpDedup, 1800);
	}

	/* HP_FULLCHECK（2026-12-14 lee 全面全版全模式检查）：最后一层压过所有旧层。
	   文字不截断、标签垂直居中、开关/按钮对比、卡片齐整、空白遮挡，深浅两模式统一。 */
	if (!document.getElementById('hp-fullcheck-css')) {
		const stF = document.createElement('style');
		stF.id = 'hp-fullcheck-css';
		stF.textContent = [
			/* 标签：文字垂直水平居中（内层 span 一并归零，不贴顶不变形） */
			'html body #maincontent #view ul.cbi-tabmenu,html body #maincontent ul.tabs,html body .vt-pagetabs,html body .vt-crumbs{display:flex !important;flex-wrap:wrap !important;align-items:center !important;align-content:center !important;gap:10px !important}',
			'html body #maincontent .cbi-tabmenu>li,html body #maincontent ul.tabs>li{display:flex !important;align-items:center !important;align-self:center !important;height:42px !important;min-height:42px !important;max-height:42px !important;margin:0 !important;padding:0 !important}',
			'html body #maincontent .cbi-tabmenu>li>a,html body #maincontent ul.tabs>li>a,html body .vt-pagetabs>a,html body .vt-crumbs>a{display:flex !important;align-items:center !important;justify-content:center !important;align-content:center !important;height:42px !important;min-height:42px !important;max-height:42px !important;padding:0 18px !important;margin:0 !important;line-height:42px !important;white-space:nowrap !important;text-align:center !important;vertical-align:middle !important;box-sizing:border-box !important}',
			'html body #maincontent .cbi-tabmenu>li>a *,html body #maincontent ul.tabs>li>a *,html body .vt-pagetabs>a *,html body .vt-crumbs>a *{display:inline-flex !important;align-items:center !important;justify-content:center !important;height:auto !important;min-height:0 !important;max-height:none !important;margin:0 !important;padding:0 !important;line-height:1.15 !important;vertical-align:middle !important;transform:none !important;position:static !important}',
			/* 全站文字不截断：省略号/单行裁剪一律改自然换行 */
			'html body #maincontent #view .hp-grp,html body #maincontent #view .hp-netq-card strong,html body #maincontent #view .hp-netq-card small,html body #maincontent #view .hp-us-group-name,html body #maincontent #view .hp-us-tag,html body #maincontent #view .hp-score-row .nm,html body #maincontent #view .cbi-dynlist>.item>span,html body #maincontent #view td,html body #maincontent #view th,html body #maincontent #view .cbi-value-title,html body #maincontent #view .cbi-button,html body #maincontent #view button{white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;word-break:normal !important;max-width:100% !important}',
			'html body #maincontent #view .hp-us-tag{max-width:none !important;opacity:1 !important}',
			'html body #maincontent #view .cbi-dynlist>.item{height:auto !important;min-height:38px !important;align-items:center !important}',
			/* 测速卡：等高、内容全显、延迟数字不挤文字 */
			'html body #maincontent #view .hp-netq-grid{align-items:stretch !important}',
			'html body #maincontent #view .hp-netq .hp-netq-card{height:100% !important;min-height:76px !important;align-items:center !important;box-sizing:border-box !important}',
			'html body #maincontent #view .hp-netq .hp-mid{flex:1 1 auto !important;min-width:0 !important}',
			'html body #maincontent #view .hp-netq .hp-val{flex:none !important;margin-left:auto !important}',
			'html body #maincontent #view .hp-netq-card b{font-size:18px !important;white-space:nowrap !important}',
			'@media (min-width:1500px){html body #maincontent #view .hp-netq .hp-netq-fg{grid-template-columns:repeat(6,minmax(0,1fr)) !important}}',
			'@media (min-width:1080px) and (max-width:1499px){html body #maincontent #view .hp-netq .hp-netq-fg{grid-template-columns:repeat(3,minmax(0,1fr)) !important}}',
			/* 开关：全站（含表格行）真开关，灰关绿开 */
			'html body #maincontent #view input[type=checkbox]{appearance:none !important;-webkit-appearance:none !important;width:54px !important;min-width:54px !important;height:30px !important;min-height:30px !important;padding:0 !important;margin:2px 8px 2px 0 !important;border-radius:999px !important;border:2px solid #7d93a8 !important;background:#d7e1ea !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;box-shadow:none !important;flex:none !important}',
			'html body #maincontent #view input[type=checkbox]::after{content:"" !important;display:block !important;position:absolute !important;top:2px !important;left:2px !important;width:22px !important;height:22px !important;border-radius:50% !important;background:#fff !important;border:2px solid #7d93a8 !important;transition:left .15s !important}',
			'html body #maincontent #view input[type=checkbox]:checked{background:#0a9d58 !important;border-color:#067a44 !important}',
			'html body #maincontent #view input[type=checkbox]:checked::after{left:24px !important;border-color:#067a44 !important}',
			'html body #maincontent #view input[type=checkbox]:disabled{opacity:.55 !important;cursor:not-allowed !important}',
			/* 按钮对比：主深蓝白字、危险深红白字、普通深字浅底，深浅模式都看得清 */
			'html body #maincontent #view .cbi-button-action,html body #maincontent .cbi-page-actions .cbi-button-save,html body #maincontent .cbi-page-actions .cbi-button-apply,html body #maincontent .cbi-page-actions .cbi-dropdown{background:#0b4a8f !important;background-image:none !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border-color:#06335f !important;opacity:1 !important}',
			'html body #maincontent #view .cbi-button-negative,html body #maincontent #view .cbi-button-remove,html body #maincontent .cbi-page-actions .cbi-button-reset{background:#a11d12 !important;background-image:none !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border-color:#6e120a !important;opacity:1 !important}',
			':root[data-hp-mode="teal"] body #maincontent #view .cbi-button:not(.cbi-button-action):not(.cbi-button-negative):not(.cbi-button-remove){color:#eafffb !important;-webkit-text-fill-color:#eafffb !important}',
			/* 卡片齐整：订阅卡等高拉伸、按钮贴底 */
			'html body #maincontent #view .hp-us-groups{align-items:stretch !important}',
			'html body #maincontent #view .hp-us-group{height:100% !important;align-self:stretch !important;box-sizing:border-box !important}',
			'html body #maincontent #view .hp-us-group .hp-us-cardbtn{margin-top:auto !important}',
			/* 空白/遮挡：保存栏页尾静态、内容不被盖、横向不溢出 */
			'html body #maincontent .cbi-page-actions{position:static !important;inset:auto !important;transform:none !important;float:none !important;clear:both !important;z-index:auto !important}',
			'html body #maincontent #view{overflow-x:visible !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent{padding-bottom:28px !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stF);
	}
	/* HP_SCOREFIX（2026-12-14 页面检查剩余）：评分卡对比、复选框、空白、说明长句 */
	if (!document.getElementById('hp-scorefix-css')) {
		const stS = document.createElement('style');
		stS.id = 'hp-scorefix-css';
		stS.textContent = [
			/* 评分卡：标题/按钮显式配色，不再被主题通用 h3/button 染成黑字深底 */
			'html body #maincontent #view .hp-score{margin:8px 0 !important;padding:10px 12px !important;background:rgba(255,255,255,.88) !important;color:#0b2a4a !important;-webkit-text-fill-color:#0b2a4a !important}',
			'html body #maincontent #view .hp-score .hp-score-head{margin:0 0 8px !important;gap:8px !important}',
			'html body #maincontent #view .hp-score .hp-score-head h3{display:inline-flex !important;align-items:center !important;min-height:36px !important;margin:0 auto 0 0 !important;padding:4px 16px !important;background:#eef6ff !important;background-image:none !important;color:#0b2a4a !important;-webkit-text-fill-color:#0b2a4a !important;opacity:1 !important}',
			'html body #maincontent #view .hp-score button{display:inline-flex !important;align-items:center !important;justify-content:center !important;min-height:36px !important;padding:4px 16px !important;background:#eef6ff !important;background-image:none !important;color:#0b2a4a !important;-webkit-text-fill-color:#0b2a4a !important;opacity:1 !important;white-space:normal !important}',
			'html body #maincontent #view .hp-score button.on{background:#0b4a8f !important;color:#fff !important;-webkit-text-fill-color:#fff !important;border-color:#06335f !important}',
			':root[data-hp-mode="teal"] body #maincontent #view .hp-score{background:rgba(13,61,56,.9) !important;color:#eafffb !important;-webkit-text-fill-color:#eafffb !important}',
			':root[data-hp-mode="teal"] body #maincontent #view .hp-score .hp-score-head h3,:root[data-hp-mode="teal"] body #maincontent #view .hp-score button:not(.on){background:rgba(10,53,50,.92) !important;color:#eafffb !important;-webkit-text-fill-color:#eafffb !important}',
			/* 评分卡空白收紧：行距/内边距/说明间距统一小一号，空状态不叠双份说明 */
			'html body #maincontent #view .hp-score .hp-score-rows{gap:6px !important}',
			'html body #maincontent #view .hp-score .hp-score-row{padding:5px 12px !important;gap:10px !important;background:transparent !important;color:inherit !important}',
			'html body #maincontent #view .hp-score .hp-score-note{margin:6px 0 0 !important;opacity:1 !important;color:inherit !important;-webkit-text-fill-color:inherit !important;white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;max-height:none !important}',
			'html body #maincontent #view .hp-score .hp-score-rows .hp-score-note{margin:0 !important;padding:2px 4px !important}',
			/* 复选框：#maincontent 全域真开关（不只 #view）；节点批量小勾选保持方框真勾，不撑椭圆 */
			'html body #maincontent input[type=checkbox]:not(.hp-node-check){appearance:none !important;-webkit-appearance:none !important;width:54px !important;min-width:54px !important;max-width:54px !important;height:30px !important;min-height:30px !important;max-height:30px !important;padding:0 !important;margin:2px 8px 2px 0 !important;border-radius:999px !important;border:2px solid #7d93a8 !important;background:#d7e1ea !important;background-image:none !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;box-shadow:none !important;flex:none !important;opacity:1 !important}',
			'html body #maincontent input[type=checkbox]:not(.hp-node-check)::after{content:"" !important;display:block !important;position:absolute !important;top:2px !important;left:2px !important;width:22px !important;height:22px !important;border-radius:50% !important;background:#fff !important;border:2px solid #7d93a8 !important;transition:left .15s !important}',
			'html body #maincontent input[type=checkbox]:not(.hp-node-check):checked{background:#0a9d58 !important;border-color:#067a44 !important}',
			'html body #maincontent input[type=checkbox]:not(.hp-node-check):checked::after{left:24px !important;border-color:#067a44 !important}',
			'html body #maincontent input[type=checkbox].hp-node-check{appearance:auto !important;-webkit-appearance:auto !important;width:20px !important;min-width:20px !important;height:20px !important;min-height:20px !important;padding:0 !important;margin:0 !important;border-radius:4px !important;accent-color:#0a9d58 !important;cursor:pointer !important;vertical-align:middle !important;flex:none !important}',
			/* 说明长句：全显换行，不省略、不裁高、不单行挤压 */
			'html body #maincontent #view .cbi-value-description,html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-tab-descr,html body #maincontent #view .hp-netq-note,html body #maincontent #view .hp-us-help,html body #maincontent #view .hp-score-note{display:block !important;width:100% !important;max-width:100% !important;height:auto !important;max-height:none !important;white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;word-break:normal !important;-webkit-line-clamp:unset !important;line-clamp:unset !important;box-sizing:border-box !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stS);
	}
	/* HP_TABLOCK（2026-12-14 lee 截图标签仍贴顶、胶囊太高，说多少次）根治：
	   根因不是样式表没写居中——前面 HP_TABROW/TABPILL/UNIFY/COLORCAPSULE/FULLCHECK 五层都写了
	   display:flex + align-items:center + 高度锁定，但内嵌主题 hpFixTabs()/hpCapStyle() 用
	   MutationObserver 反复给 ul/li/a 写内联 style !important（a=inline-block、li=block+flex:0 0 auto、
	   ul=inline-flex+width:fit-content）。内联 !important 压过一切样式表 !important，于是 flex 居中
	   从未生效：链接是 inline-block、高度被样式表锁住、单行文字只能贴在内容盒顶部，下半截空置；
	   li 不均分、ul 不全宽也是同一原因。再叠样式表层永远修不好，必须同级内联锁定并守住。
	   本层：ul/li/a 全部内联 !important 锁 42px（容器/项/链接同高、line-height:42px 匹配、
	   flex 垂直水平居中），MutationObserver 盯住主题改写后立即改回（只写有差异的值，不打架不循环）；
	   颜色/边框/背景不动，保留 lee 多彩胶囊。安装时 hp_theme_fast 另把主题源头写法一并改掉。 */
	if (!window.__hpTabLock) {
		window.__hpTabLock = true;
		const hpSetImp = (n, prop, val) => {
			if (n.style.getPropertyValue(prop) !== val || n.style.getPropertyPriority(prop) !== 'important')
				n.style.setProperty(prop, val, 'important');
		};
		const hpLockA = (a, grow, margin, long) => {
			if (!a) return;
			hpSetImp(a, 'display', 'flex');
			hpSetImp(a, 'align-items', 'center');
			hpSetImp(a, 'justify-content', 'center');
			hpSetImp(a, 'align-content', 'center');
			hpSetImp(a, 'height', long ? 'auto' : '42px');
			hpSetImp(a, 'min-height', '42px');
			hpSetImp(a, 'max-height', long ? 'none' : '42px');
			hpSetImp(a, 'padding', long ? '8px 16px' : '0 16px');
			hpSetImp(a, 'margin', margin || '0');
			hpSetImp(a, 'line-height', long ? '1.3' : '42px');
			hpSetImp(a, 'white-space', long ? 'normal' : 'nowrap');
			hpSetImp(a, 'overflow', 'visible');
			hpSetImp(a, 'overflow-wrap', long ? 'anywhere' : 'normal');
			hpSetImp(a, 'text-overflow', 'clip');
			hpSetImp(a, 'max-width', '100%');
			hpSetImp(a, 'text-align', 'center');
			hpSetImp(a, 'vertical-align', 'middle');
			hpSetImp(a, 'box-sizing', 'border-box');
			if (grow && !long) { hpSetImp(a, 'flex', '1 1 120px'); hpSetImp(a, 'min-width', '0'); hpSetImp(a, 'width', '100%'); }
			if (long) { hpSetImp(a, 'flex', '0 1 auto'); hpSetImp(a, 'min-width', '0'); hpSetImp(a, 'width', 'auto'); }
			a.querySelectorAll(':scope > *').forEach((sp) => {
				hpSetImp(sp, 'display', 'inline-flex');
				hpSetImp(sp, 'align-items', 'center');
				hpSetImp(sp, 'justify-content', 'center');
				hpSetImp(sp, 'height', 'auto');
				hpSetImp(sp, 'min-height', '0');
				hpSetImp(sp, 'max-height', 'none');
				hpSetImp(sp, 'margin', '0');
				hpSetImp(sp, 'padding', '0');
				hpSetImp(sp, 'line-height', '1.2');
				hpSetImp(sp, 'vertical-align', 'middle');
				hpSetImp(sp, 'transform', 'none');
				hpSetImp(sp, 'position', 'static');
			});
		};
		const hpLockBar = (ul) => {
			const kids = Array.prototype.slice.call(ul.children).filter((li) => li.id !== 'hp-mode-toggle' && !li.classList.contains('hidden') && !li.hasAttribute('hidden'));
			/* 窄屏一行放不下才允许换行（容器高度放开），桌面一行时容器严格锁 42px */
			/* 节点页订阅筛选：标签多/名字长（订阅（域名）），等宽均分+单行必溢出裁切重叠。
			   这种栏改按内容宽排、自然换行全显；短标签栏（路由设置等 6 个）仍等宽 42px。 */
			const long = kids.length > 6 || kids.some((li) => ((li.textContent || '').trim().length > 14));
			const wrap = long || (ul.clientWidth > 0 && kids.length * 130 > ul.clientWidth + 10);
			hpSetImp(ul, 'display', 'flex');
			hpSetImp(ul, 'flex-direction', 'row');
			hpSetImp(ul, 'flex-wrap', 'wrap');
			hpSetImp(ul, 'align-items', 'center');
			hpSetImp(ul, 'align-content', 'center');
			hpSetImp(ul, 'width', '100%');
			hpSetImp(ul, 'max-width', '100%');
			hpSetImp(ul, 'height', wrap ? 'auto' : '42px');
			hpSetImp(ul, 'min-height', '42px');
			hpSetImp(ul, 'max-height', wrap ? 'none' : '42px');
			hpSetImp(ul, 'padding', '0');
			hpSetImp(ul, 'margin', '6px 0 12px');
			hpSetImp(ul, 'gap', '10px');
			hpSetImp(ul, 'box-sizing', 'border-box');
			kids.forEach((li) => {
				if (li.style.display === 'none' && li.style.getPropertyPriority('display') !== 'important') return;
				hpSetImp(li, 'display', 'flex');
				hpSetImp(li, 'align-items', 'center');
				hpSetImp(li, 'align-self', 'center');
				hpSetImp(li, 'flex', long ? '0 1 auto' : '1 1 120px');
				hpSetImp(li, 'float', 'none');
				hpSetImp(li, 'width', 'auto');
				hpSetImp(li, 'max-width', '100%');
				hpSetImp(li, 'height', long ? 'auto' : '42px');
				hpSetImp(li, 'min-height', '42px');
				hpSetImp(li, 'max-height', long ? 'none' : '42px');
				hpSetImp(li, 'overflow', 'visible');
				hpSetImp(li, 'margin', '0');
				hpSetImp(li, 'padding', '0');
				hpSetImp(li, 'list-style', 'none');
				hpSetImp(li, 'box-sizing', 'border-box');
				hpLockA(li.querySelector(':scope > a'), true, '0', long);
			});
		};
		const hpLockTabs = () => {
			document.querySelectorAll('#maincontent ul.cbi-tabmenu, #maincontent ul.tabs').forEach(hpLockBar);
			document.querySelectorAll('.vt-pagetabs').forEach((bar) => {
				hpSetImp(bar, 'display', 'flex');
				hpSetImp(bar, 'flex-wrap', 'wrap');
				hpSetImp(bar, 'align-items', 'center');
				hpSetImp(bar, 'align-content', 'center');
				hpSetImp(bar, 'height', '42px');
				hpSetImp(bar, 'min-height', '42px');
				hpSetImp(bar, 'max-height', '42px');
				hpSetImp(bar, 'gap', '10px');
				hpSetImp(bar, 'box-sizing', 'border-box');
			});
			document.querySelectorAll('.vt-pagetabs > a').forEach((a) => hpLockA(a, true, '0', (a.textContent || '').trim().length > 14));
			document.querySelectorAll('.vt-crumbs > a').forEach((a) => hpLockA(a, false, '0 4px'));
		};
		let hpLockQ = false;
		const hpLockSoon = () => {
			if (hpLockQ) return;
			hpLockQ = true;
			requestAnimationFrame(() => { hpLockQ = false; try { hpLockTabs(); } catch (e) {} });
		};
		if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpLockSoon); else hpLockSoon();
		setTimeout(hpLockSoon, 150); setTimeout(hpLockSoon, 600); setTimeout(hpLockSoon, 1800);
		window.addEventListener('resize', hpLockSoon, { passive: true });
		if (window.MutationObserver && document.body) {
			const hpTabSel = 'ul.cbi-tabmenu, ul.tabs, .vt-pagetabs, .vt-crumbs';
			new MutationObserver((records) => {
				for (const r of records) {
					const t = r.target && r.target.nodeType === 1 ? r.target : null;
					if (t && t.closest && t.closest(hpTabSel)) { hpLockSoon(); return; }
					for (const n of r.addedNodes || []) {
						if (n.nodeType === 1 && ((n.matches && n.matches(hpTabSel)) || (n.querySelector && n.querySelector(hpTabSel)))) { hpLockSoon(); return; }
					}
				}
			}).observe(document.body, { childList: true, subtree: true, attributes: true, attributeFilter: [ 'style', 'class' ] });
		}
	}
	/* 标记关键标签 + 保存栏移页尾（事件监听随节点保留） */
	if (!window.__hpMainLabel) {
		window.__hpMainLabel = true;
		const hpMainKeys = [ '主节点', '路由模式', '运行模式', '代理模式', '主出站', '默认出站' ];
		const hpMarkMain = () => {
			document.querySelectorAll('#view .cbi-value > .cbi-value-title').forEach((t) => {
				const txt = (t.textContent || '').trim();
				if (hpMainKeys.indexOf(txt) >= 0 || txt.indexOf('主节点') === 0) {
					t.classList.add('hp-main-label');
					if (t.parentElement) t.parentElement.classList.add('hp-main-row');
				}
			});
			const bar = document.querySelector('#maincontent .cbi-page-actions');
			const view = document.getElementById('view');
			if (bar && view && bar.parentElement !== view) view.appendChild(bar);
			else if (bar && view && view.lastElementChild !== bar) view.appendChild(bar);
			if (bar) { bar.style.removeProperty('position'); bar.style.removeProperty('bottom'); bar.style.removeProperty('right'); bar.style.removeProperty('left'); }
		};
		const hpMarkSoon = () => { try { hpMarkMain(); } catch (e) {} };
		if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpMarkSoon); else hpMarkSoon();
		setTimeout(hpMarkSoon, 300); setTimeout(hpMarkSoon, 1200); setTimeout(hpMarkSoon, 3000);
	}
	/* HP_MAINFRONT（2026-12-14 lee 反复强调：主要开关要醒目、排前面、前头版面）
	   以前只是把主节点标签放大，它仍埋在测速卡/评分卡/标签页下面，第一眼看不到。
	   本层把真正的表单行（启用/主节点/路由模式等）搬到 #view 最前头的大面板里：
	   搬的是原行本身（id/控件/事件全保留，保存照常），不是复制一份假开关；
	   节点选择器（main_urltest_nodes 池）不搬，只搬开关行本身，不占版面。
	   表单重画后 MutationObserver 再搬回前头；已在面板里的不动，不打架不循环。
	   状态行（运行中/当前节点/主题开关）也搬进同一面板，标题下、开关卡上，
	   和主节点一组，不再单独飘在上面（lee 2026-12-14 截图）。 */
	if (!window.__hpMainFront) {
		window.__hpMainFront = true;
		if (!document.getElementById('hp-mainfront-css')) {
			const stM = document.createElement('style');
			stM.id = 'hp-mainfront-css';
			stM.textContent = [
				/* 三张卡并排：不再整行拉满只用左边一截、右边大片空置看着错位 */
				'html body #maincontent #view #hp-mainfront{display:grid !important;grid-template-columns:repeat(auto-fit,minmax(min(210px,100%),260px)) !important;justify-content:start !important;gap:8px !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important;margin:0 0 10px !important;padding:8px 10px 10px !important;border:2px solid #12bfc4 !important;border-radius:18px !important;background:var(--hp-card,rgba(255,255,255,.82)) !important;box-shadow:0 6px 16px -10px rgba(0,60,80,.55) !important;position:static !important;overflow:visible !important}',
				':root[data-hp-mode="teal"] body #maincontent #view #hp-mainfront{background:var(--hp-card,rgba(13,61,56,.82)) !important}',
				'html body #maincontent #view #hp-mainfront .hp-mainfront-title{grid-column:1/-1 !important;display:block !important;margin:0 !important;padding:2px 14px !important;width:fit-content !important;border:2px solid #e0409a !important;border-radius:999px !important;background:var(--hp-wash,rgba(228,240,252,.75)) !important;color:var(--hp-ink,#0b2a4a) !important;-webkit-text-fill-color:var(--hp-ink,#0b2a4a) !important;font-size:16px !important;font-weight:700 !important;line-height:1.3 !important;letter-spacing:0 !important;text-shadow:none !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row{display:flex !important;flex-direction:column !important;align-items:stretch !important;justify-content:flex-start !important;gap:5px !important;width:auto !important;min-width:0 !important;max-width:100% !important;box-sizing:border-box !important;margin:0 !important;padding:7px !important;border:2px solid var(--hpa,#3a86ff) !important;border-radius:18px !important;background:var(--hp-card,rgba(255,255,255,.82)) !important;position:static !important;float:none !important;transform:none !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row > .cbi-value-title{flex:none !important;width:100% !important;max-width:100% !important;display:flex !important;align-items:center !important;justify-content:center !important;min-height:36px !important;margin:0 !important;padding:4px 14px !important;border:2px solid var(--hpa,#3a86ff) !important;border-radius:999px !important;background:var(--hp-wash,rgba(228,240,252,.75)) !important;color:var(--hp-ink,#0b2a4a) !important;-webkit-text-fill-color:var(--hp-ink,#0b2a4a) !important;font-size:16px !important;font-weight:700 !important;line-height:1.25 !important;text-align:center !important;text-shadow:none !important;box-shadow:none !important;box-sizing:border-box !important;white-space:normal !important;overflow:visible !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row > .cbi-value-field{flex:none !important;width:100% !important;min-width:0 !important;max-width:100% !important;display:flex !important;align-items:center !important;justify-content:center !important;gap:10px !important;margin:0 !important;padding:0 !important;box-sizing:border-box !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row select,html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row input[type=text],html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row .cbi-dropdown{flex:1 1 auto !important;width:100% !important;min-width:0 !important;max-width:100% !important;min-height:38px !important;margin:0 !important;padding:4px 14px !important;border:2px solid var(--hpa,#3a86ff) !important;border-radius:999px !important;background:var(--hp-card,rgba(255,255,255,.82)) !important;color:var(--hp-ink,#0b2a4a) !important;-webkit-text-fill-color:var(--hp-ink,#0b2a4a) !important;font-size:15px !important;font-weight:700 !important;line-height:1.3 !important;box-sizing:border-box !important;text-shadow:none !important}',
				'html body #maincontent #view #hp-mainfront .cbi-dropdown{position:relative !important;overflow:visible !important;z-index:30 !important}',
				'html body #maincontent #view #hp-mainfront .cbi-dropdown>ul{z-index:1000 !important;max-height:320px !important;overflow-y:auto !important}',
				'html body #maincontent #view #hp-mainfront .cbi-dropdown>ul>li{width:100% !important;max-width:100% !important;box-sizing:border-box !important;margin:0 !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row input[type=checkbox]{width:54px !important;min-width:54px !important;max-width:54px !important;height:30px !important;min-height:30px !important;max-height:30px !important;margin:2px auto !important;border:2px solid #7d93a8 !important;background:#d7e1ea !important;flex:none !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row input[type=checkbox]::after{top:2px !important;left:2px !important;width:22px !important;height:22px !important;border-width:2px !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row input[type=checkbox]:checked{background:#0a9d58 !important;border-color:#067a44 !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row input[type=checkbox]:checked::after{left:24px !important;border-color:#067a44 !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value-description{position:static !important;width:100% !important;max-width:100% !important;margin:0 !important;color:var(--hp-muted,#33506e) !important;-webkit-text-fill-color:var(--hp-muted,#33506e) !important;font-size:12.5px !important;line-height:1.45 !important;text-align:center !important;white-space:normal !important;overflow:visible !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row:nth-child(2){--hpa:#3a86ff}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row:nth-child(3){--hpa:#ff4d6d}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row:nth-child(4){--hpa:#06d6a0}',
				/* 状态行（运行中/当前节点/主题开关）与主要开关同一组：面板内整行，标题下、开关卡上 */
				'html body #maincontent #view #hp-mainfront #status_bar,html body #maincontent #view #hp-mainfront > #service_status{grid-column:1/-1 !important;order:1 !important;display:flex !important;flex-wrap:wrap !important;align-items:center !important;gap:8px !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important;margin:0 !important;padding:6px 10px !important;border:2px solid #06d6a0 !important;border-radius:999px !important;background:var(--hp-card,rgba(255,255,255,.82)) !important;position:static !important;float:none !important;transform:none !important;overflow:visible !important}',
				'html body #maincontent #view #hp-mainfront #status_bar #service_status{flex:1 1 auto !important;min-width:0 !important;margin:0 !important;padding:0 !important;border:0 !important;background:none !important;box-shadow:none !important}',
				'html body #maincontent #view #hp-mainfront #hp-mode-toggle{flex:none !important;margin:0 0 0 auto !important;position:static !important;float:none !important;transform:none !important}',
				'html body #maincontent #view #hp-mainfront .hp-mainfront-title{order:0 !important}',
				'html body #maincontent #view #hp-mainfront .cbi-value.hp-front-row{order:2 !important}',
				'html body #maincontent #view #hp-mainfront .hp-netq{grid-column:1/-1 !important;order:3 !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important;margin:0 !important}',
				'html body #maincontent #view .hp-dup-row{display:none !important}',
				'html body #maincontent #view #hp-mainfront{grid-template-columns:repeat(auto-fit,minmax(min(210px,100%),1fr)) !important}',
				'@media (max-width:1100px){html body #maincontent #view #hp-mainfront{grid-template-columns:repeat(2,minmax(0,1fr)) !important}}',
				'@media (max-width:700px){html body #maincontent #view #hp-mainfront{grid-template-columns:minmax(0,1fr) !important;padding:12px !important}}'
			].join('\n');
			(document.head || document.documentElement).appendChild(stM);
		}
		/* 只认 HomeProxy 自己 config 节的三项：启用/主节点/路由模式。
		   以前只看 data-name，Tailscale 节也有 enabled，就被误抓成「启用」；
		   现在必须 section=config（或 id 里写明 homeproxy.config），别节同名一律不抓。 */
		const hpFrontRank = (row) => {
			if (row.closest('table,.hp-us,.hp-netq,.hp-score')) return -1;
			const name = row.getAttribute('data-name') || '';
			const sid = row.getAttribute('data-section-id') || '';
			const rid = row.id || '';
			const wid = (row.querySelector('[id^="cbid.homeproxy."]') || {}).id || '';
			const inConfig = sid === 'config' || rid.indexOf('cbi-homeproxy-config-') === 0 || wid.indexOf('cbid.homeproxy.config.') === 0;
			const otherSection = (sid && sid !== 'config') || (rid.indexOf('cbi-homeproxy-') === 0 && rid.indexOf('cbi-homeproxy-config-') !== 0) || (wid.indexOf('cbid.homeproxy.') === 0 && wid.indexOf('cbid.homeproxy.config.') !== 0);
			if (otherSection) return -1;
			if (inConfig) {
				if (name === 'enabled' || rid === 'cbi-homeproxy-config-enabled' || wid === 'cbid.homeproxy.config.enabled') return 0;
				if (name === 'main_node' || rid === 'cbi-homeproxy-config-main_node' || wid === 'cbid.homeproxy.config.main_node') return 1;
				if (name === 'routing_mode' || rid === 'cbi-homeproxy-config-routing_mode' || wid === 'cbid.homeproxy.config.routing_mode') return 2;
				return -1;
			}
			/* 拿不到 section/id 时才按名字兜底，且必须是完整名字，带 Tailscale 等后缀的不抓 */
			const t = row.querySelector(':scope > .cbi-value-title');
			const txt = t ? (t.textContent || '').trim() : '';
			if (name === 'enabled' && (txt === '启用' || txt === '启用 HomeProxy')) return 0;
			if (name === 'main_node' && txt === '主节点') return 1;
			if (name === 'routing_mode' && txt === '路由模式') return 2;
			return -1;
		};
		let hpFrontBusy = false;
		const hpFront = () => {
			if (hpFrontBusy) return;
			const view = document.getElementById('view');
			if (!view) return;
			const rows = [];
			view.querySelectorAll('.cbi-value').forEach((row) => {
				if (row.closest('table')) return;
				const r = hpFrontRank(row);
				if (r >= 0) rows.push([ r, row ]);
			});
			if (!rows.length) return;
			rows.sort((a, b) => a[0] - b[0]);
			/* 重复行（主要开关一份、表单又一份）：优先留面板里的，表单重复行隐藏并禁用，
			   只留主要开关可操作，保存只提交面板那份，不再两处不一致 */
			const panel0 = document.getElementById('hp-mainfront');
			const seenRank = {};
			rows.forEach((pair) => { if (panel0 && panel0.contains(pair[1])) seenRank[pair[0]] = pair[1]; });
			for (let i = rows.length - 1; i >= 0; i--) {
				const row = rows[i][1];
				if (seenRank[rows[i][0]] && seenRank[rows[i][0]] !== row) {
					row.classList.add('hp-dup-row'); row.style.display = 'none';
					row.querySelectorAll('input,select,textarea,button').forEach((c) => { c.disabled = true; });
					rows.splice(i, 1);
				} else seenRank[rows[i][0]] = row;
			}
			hpFrontBusy = true;
			try {
				let panel = document.getElementById('hp-mainfront');
				if (!panel) {
					panel = document.createElement('div');
					panel.id = 'hp-mainfront';
					const h = document.createElement('div');
					h.className = 'hp-mainfront-title';
					h.textContent = '主要开关';
					panel.appendChild(h);
				}
				if (!panel.closest('#hp-cardboard') && (panel.parentElement !== view || view.firstElementChild !== panel))
					view.insertBefore(panel, view.firstElementChild);
				/* 状态行和主要开关一组（lee 截图：运行中/当前节点单独在上面、和主节点分开）：
				   把原状态行本身搬进面板，排在标题下、三张开关卡上；搬原节点，轮询更新/主题开关事件全保留。
				   已在面板正确位置就不动，避免反复搬动闪烁。 */
				const hpStatus = document.getElementById('status_bar') || document.getElementById('service_status');
				if (hpStatus && hpStatus !== panel && !hpStatus.contains(panel) && (!panel.contains(hpStatus) || (hpStatus.previousElementSibling && !hpStatus.previousElementSibling.classList.contains('hp-mainfront-title')))) {
					const hpTitle = panel.querySelector(':scope > .hp-mainfront-title');
					if (hpTitle && hpTitle.nextSibling) panel.insertBefore(hpStatus, hpTitle.nextSibling);
					else if (hpTitle) panel.appendChild(hpStatus);
					else panel.insertBefore(hpStatus, panel.firstChild);
				}
				/* 面板里混进的别节行（如启用 Tailscale）踢出去，去掉主要开关样式 */
				panel.querySelectorAll(':scope > .cbi-value').forEach((row) => {
					if (!rows.some((pair) => pair[1] === row)) {
						row.classList.remove('hp-front-row', 'hp-main-row');
						const tt = row.querySelector(':scope > .cbi-value-title');
						if (tt) tt.classList.remove('hp-main-label');
						view.appendChild(row);
					}
				});
				rows.forEach((pair) => {
					const row = pair[1];
					row.classList.add('hp-front-row', 'hp-main-row');
					/* 状态行进面板后 nth-child 错位，卡色按名次写死：启用蓝/主节点粉红/路由模式绿 */
					row.style.setProperty('--hpa', [ '#3a86ff', '#ff4d6d', '#06d6a0' ][pair[0]] || '#3a86ff');
					const t = row.querySelector(':scope > .cbi-value-title');
					if (t) t.classList.add('hp-main-label');
				});
				/* 只在位置/顺序真的不对时才搬：以前每次检查都把三行重新 append 一遍，
				   正在打开的主节点下拉被搬动就立刻弹回去（lee 点自动测速弹回就是这个）。
				   下拉开着或焦点在面板控件里时一律不搬。 */
				const hpOpen = panel.querySelector('.cbi-dropdown[open],.cbi-dropdown.open') ||
					(document.activeElement && panel.contains(document.activeElement) &&
					 /^(SELECT|INPUT)$/.test(document.activeElement.tagName || ''));
				if (!hpOpen) {
					const cur = Array.prototype.slice.call(panel.querySelectorAll(':scope > .cbi-value'));
					const want = rows.map((pair) => pair[1]);
					const same = cur.length === want.length && cur.every((r, i) => r === want[i]);
					if (!same) want.forEach((row) => panel.appendChild(row));
				}
			} catch (e) {} finally { hpFrontBusy = false; }
		};
		let hpFrontQ = false;
		const hpFrontSoon = () => {
			if (hpFrontQ) return;
			hpFrontQ = true;
			setTimeout(() => { hpFrontQ = false; hpFront(); }, 120);
		};
		if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpFrontSoon); else hpFrontSoon();
		setTimeout(hpFrontSoon, 400); setTimeout(hpFrontSoon, 1500); setTimeout(hpFrontSoon, 3500);
		if (window.MutationObserver && document.body) {
			new MutationObserver((records) => {
				if (hpFrontBusy) return;
				for (const r of records) {
					if (r.target && r.target.closest && r.target.closest('#hp-mainfront,#hp-cardboard')) continue;
					for (const n of r.addedNodes || []) {
						if (n.nodeType === 1 && n.id !== 'hp-mainfront' && !(n.closest && n.closest('#hp-mainfront')) &&
						    ((n.matches && n.matches('.cbi-value,#status_bar,#service_status')) || (n.querySelector && n.querySelector('.cbi-value,#status_bar,#service_status')))) { hpFrontSoon(); return; }
					}
				}
			}).observe(document.body, { childList: true, subtree: true });
		}
	}
	/* HP_SWITCHLOCK（2026-12-14 lee 截图 OpenVPN 等开关仍空心椭圆无圆钮，质疑全面检查）
	   漏检原因（大白话）：前面 AUDIT/FULLCHECK/SCOREFIX 三层都写了开关圆钮的
	   content/大小/位置，唯独没写 display；而内嵌主题有一条
	   input[type=checkbox]::after{content:none !important;display:none !important}
	   把圆钮整个杀掉。content 我们压过去了，display:none 没人压，圆钮永远不显示，
	   只剩灰色空心椭圆，开/关也分不清（checked 只改底色，截图里全是灰的）。
	   以前检查只数了样式写没写，没查主题有没有把圆钮关掉，所以漏了。
	   本层最后一层全页面统一：所有 checkbox（表单/表格/弹窗/规则行）真开关，
	   灰关绿开、圆钮 display:block 明示；LuCI .cbi-checkbox 的空 label 藏掉防双椭圆；
	   节点批量小勾选保持方框真勾；单选圆点一并明示。安装时另改主题源头封杀行。 */
	if (!document.getElementById('hp-switchlock-css')) {
		const stW = document.createElement('style');
		stW.id = 'hp-switchlock-css';
		stW.textContent = [
			'html body input[type=checkbox]:not(.hp-node-check){appearance:none !important;-webkit-appearance:none !important;display:inline-block !important;width:54px !important;min-width:54px !important;max-width:54px !important;height:30px !important;min-height:30px !important;max-height:30px !important;padding:0 !important;margin:2px 8px 2px 0 !important;border-radius:999px !important;border:2px solid #7d93a8 !important;background:#d7e1ea !important;background-image:none !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;box-shadow:none !important;flex:none !important;opacity:1 !important;box-sizing:border-box !important}',
			'html body input[type=checkbox]:not(.hp-node-check)::before{content:none !important;display:none !important}',
			'html body input[type=checkbox]:not(.hp-node-check)::after{content:"" !important;display:block !important;position:absolute !important;top:2px !important;left:2px !important;width:22px !important;height:22px !important;border-radius:50% !important;background:#fff !important;background-image:none !important;border:2px solid #7d93a8 !important;box-shadow:0 1px 3px rgba(0,0,0,.25) !important;transition:left .15s !important;opacity:1 !important;visibility:visible !important}',
			'html body input[type=checkbox]:not(.hp-node-check):checked{background:#0a9d58 !important;background-image:none !important;border-color:#067a44 !important}',
			'html body input[type=checkbox]:not(.hp-node-check):checked::after{left:24px !important;border-color:#067a44 !important}',
			'html body input[type=checkbox]:not(.hp-node-check):disabled{opacity:.55 !important;cursor:not-allowed !important}',
			'html body .cbi-checkbox{display:inline-flex !important;align-items:center !important;vertical-align:middle !important}',
			'html body .cbi-checkbox>label{display:none !important}',
			'html body input[type=checkbox].hp-node-check{appearance:none !important;-webkit-appearance:none !important;display:inline-block !important;width:20px !important;min-width:20px !important;max-width:20px !important;height:20px !important;min-height:20px !important;max-height:20px !important;padding:0 !important;margin:0 !important;border-radius:4px !important;border:2px solid #7d93a8 !important;background:#fff !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;flex:none !important;box-sizing:border-box !important}',
			'html body input[type=checkbox].hp-node-check::before,html body input[type=checkbox].hp-node-check::after{content:none !important;display:none !important}',
			'html body input[type=checkbox].hp-node-check:checked{background:#0a9d58 url("data:image/svg+xml,%3Csvg xmlns=\'http://www.w3.org/2000/svg\' viewBox=\'0 0 20 20\'%3E%3Cpath d=\'M5 10.5l3.2 3.2L15 6.8\' fill=\'none\' stroke=\'white\' stroke-width=\'2.6\' stroke-linecap=\'round\' stroke-linejoin=\'round\'/%3E%3C/svg%3E") center / 100% 100% no-repeat !important;border-color:#067a44 !important}',
			'html body input[type=radio]{appearance:none !important;-webkit-appearance:none !important;display:inline-block !important;width:20px !important;min-width:20px !important;height:20px !important;min-height:20px !important;padding:0 !important;margin:2px 8px 2px 0 !important;border-radius:50% !important;border:2px solid #7d93a8 !important;background:#fff !important;position:relative !important;cursor:pointer !important;vertical-align:middle !important;flex:none !important;box-sizing:border-box !important}',
			'html body input[type=radio]:checked{background:radial-gradient(circle,#fff 0 30%,rgba(255,255,255,0) 34%),#0a9d58 !important;border-color:#067a44 !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stW);
	}
	/* HP_NODEPAGE（2026-12-14 逐处检查剩余：节点页订阅筛选标签重叠溢出裁切、复选框仍空心、
	   说明截断、空白多）最后一层：
	   - 订阅筛选标签多且长，CSS 备份 TABLOCK 的按内容宽排（内联锁定为主，这里兜底）；
	   - 开关圆钮改画进 input 本体背景（径向渐变圆点），主题再杀 ::after 也杀不掉，
	     不再空心椭圆，灰关（圆点左）绿开（圆点右）一眼分明；
	   - 说明文字连同内层元素一律全显换行，父容器不裁高；
	   - 节点页空白收紧：分区/行/表格/卡片间距内边距统一小一号，空说明不占位。 */
	if (!document.getElementById('hp-nodepage-css')) {
		const stN = document.createElement('style');
		stN.id = 'hp-nodepage-css';
		stN.textContent = [
			'html body #maincontent #view ul.cbi-tabmenu:has(>li:nth-child(7)),html body #maincontent ul.tabs:has(>li:nth-child(7)){height:auto !important;max-height:none !important;overflow:visible !important;align-items:stretch !important}',
			'html body #maincontent #view ul.cbi-tabmenu:has(>li:nth-child(7))>li,html body #maincontent ul.tabs:has(>li:nth-child(7))>li{flex:0 1 auto !important;height:auto !important;max-height:none !important;max-width:100% !important;overflow:visible !important}',
			'html body #maincontent #view ul.cbi-tabmenu:has(>li:nth-child(7))>li>a,html body #maincontent ul.tabs:has(>li:nth-child(7))>li>a{height:auto !important;min-height:42px !important;max-height:none !important;width:auto !important;max-width:100% !important;padding:8px 16px !important;line-height:1.3 !important;white-space:normal !important;overflow:visible !important;overflow-wrap:anywhere !important;text-overflow:clip !important;box-sizing:border-box !important}',
			'html body #maincontent input[type=checkbox]:not(.hp-node-check){background:radial-gradient(circle at 15px center,#fff 0 10px,rgba(255,255,255,0) 11px),#d7e1ea !important}',
			'html body #maincontent input[type=checkbox]:not(.hp-node-check):checked{background:radial-gradient(circle at calc(100% - 15px) center,#fff 0 10px,rgba(255,255,255,0) 11px),#0a9d58 !important}',
			'html body #maincontent #view .cbi-value-description,html body #maincontent #view .cbi-value-description *,html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-map-descr *,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-section-descr *,html body #maincontent #view .cbi-tab-descr,html body #maincontent #view .cbi-tab-descr *,html body #maincontent #view .hp-us-help,html body #maincontent #view .hp-us-foot,html body #maincontent #view .hp-netq-note,html body #maincontent #view .hp-score-note{height:auto !important;max-height:none !important;white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;word-break:normal !important;-webkit-line-clamp:unset !important;line-clamp:unset !important}',
			'html body #maincontent #view .cbi-value,html body #maincontent #view .cbi-section,html body #maincontent #view .cbi-section-node,html body #maincontent #view .cbi-tabcontainer{overflow:visible !important}',
			'html body #maincontent #view .cbi-section{margin:0 0 10px !important;padding:10px 12px !important}',
			'html body #maincontent #view .cbi-value{margin:0 !important;padding:6px 0 !important;min-height:0 !important}',
			'html body #maincontent #view .cbi-value-description{margin:4px 0 0 !important;padding:0 !important}',
			'html body #maincontent #view table td,html body #maincontent #view table th{padding:6px 8px !important;line-height:1.4 !important;vertical-align:middle !important}',
			'html body #maincontent #view .hp-us{margin:4px 0 8px !important}',
			'html body #maincontent #view .hp-us-groups{gap:10px !important;margin:6px 0 8px !important}',
			'html body #maincontent #view .hp-us-group{min-height:0 !important;padding:10px 12px !important}',
			'html body #maincontent #view .hp-us-allcard{min-height:0 !important}',
			'html body #maincontent #view .hp-us-toolbar{margin:6px 0 !important;gap:8px !important}',
			'html body #maincontent #view .hp-us-pane{padding:0 !important}',
			'html body #maincontent #view .hp-us-pane h4{margin:0 0 6px !important}',
			'html body #maincontent #view .hp-us-stats{margin:8px 0 0 !important;padding:8px 12px !important}',
			'html body #maincontent #view .cbi-map-descr:empty,html body #maincontent #view .cbi-section-descr:empty,html body #maincontent #view .cbi-tab-descr:empty,html body #maincontent #view .cbi-value-description:empty{display:none !important;margin:0 !important;padding:0 !important}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stN);
	}

	/* HP_REBUILD_V3（2026-12-15 lee 三图：照搬旧错拼接不行，搬 CFIP v77 排版）
	   有框=可填、无框=说明；全宽自适应无右侧/左侧大空白；胶囊统一；不截断。 */
	if (!document.getElementById('hp-rebuild-v3-css')) {
		const stV3 = document.createElement('style');
		stV3.id = 'hp-rebuild-v3-css';
		stV3.textContent = [
			'html body #maincontent #view,html body #maincontent #view .cbi-map,html body #maincontent #view .cbi-section,html body #maincontent #view .cbi-section-node,html body #maincontent #view .cbi-tabcontainer,html body #maincontent #view [data-tab]{width:100% !important;max-width:100% !important;min-width:0 !important;box-sizing:border-box !important}',
			/* 说明：去框去底，小号灰青常规，左细线；不再像填写框 */
			'html body #maincontent #view .cbi-value-description,html body #maincontent #view .cbi-map-descr,html body #maincontent #view .cbi-section-descr,html body #maincontent #view .cbi-tab-descr{background:transparent !important;background-image:none !important;border:0 !important;border-left:3px solid #12bfc4 !important;border-radius:0 !important;box-shadow:none !important;padding:2px 0 2px 10px !important;margin:6px 0 0 !important;font-size:12.5px !important;font-weight:400 !important;line-height:1.55 !important;color:#5b7689 !important;-webkit-text-fill-color:#5b7689 !important;white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;max-height:none !important;width:100% !important;box-sizing:border-box !important}',
			':root[data-hp-mode="teal"] body #maincontent #view .cbi-value-description,:root[data-hp-mode="teal"] body #maincontent #view .cbi-map-descr{color:#9fc6c0 !important;-webkit-text-fill-color:#9fc6c0 !important}',
			/* 填写：16px 粗、42px 高、2px 青边；占位灰青斜体 */
			'html body #maincontent #view .cbi-value-field input[type=text],html body #maincontent #view .cbi-value-field input[type=password],html body #maincontent #view .cbi-value-field input[type=number],html body #maincontent #view .cbi-value-field input[type=url],html body #maincontent #view .cbi-value-field select,html body #maincontent #view .cbi-value-field textarea,html body #maincontent #view .cbi-value-field .cbi-dropdown{min-height:42px !important;font-size:16px !important;font-weight:700 !important;border:2px solid #12bfc4 !important;border-radius:18px !important;width:100% !important;max-width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-value-field input::placeholder,html body #maincontent #view .cbi-value-field textarea::placeholder{font-size:13px !important;font-weight:400 !important;font-style:italic !important;color:#7d93a8 !important;-webkit-text-fill-color:#7d93a8 !important}',
			'html body #maincontent #view .cbi-value-field input:disabled,html body #maincontent #view .cbi-value-field select:disabled{opacity:.55 !important}',
			/* 表单行：标签列收窄固定，字段吃满；DNS 不再左侧大空白 */
			'html body #maincontent #view .cbi-value{display:grid !important;grid-template-columns:190px minmax(0,1fr) !important;column-gap:12px !important;align-items:start !important;width:100% !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-value>.cbi-value-title{width:190px !important;max-width:190px !important;min-width:0 !important;margin:0 !important;box-sizing:border-box !important;white-space:normal !important;overflow-wrap:anywhere !important}',
			'html body #maincontent #view .cbi-value>.cbi-value-field{width:100% !important;min-width:0 !important;justify-self:stretch !important;text-align:left !important}',
			'html body #maincontent #view .cbi-value>.cbi-value-description{grid-column:2 !important}',
			/* 动态列表/DNS 胶囊：左对齐全宽，× 固定右侧，长字断行不挤 */
			'html body #maincontent #view .cbi-dynlist{display:flex !important;flex-wrap:wrap !important;justify-content:flex-start !important;align-items:center !important;gap:8px !important;width:100% !important;max-width:100% !important;margin:0 !important;box-sizing:border-box !important}',
			'html body #maincontent #view .cbi-dynlist>.item{position:relative !important;flex:1 1 320px !important;max-width:100% !important;min-width:0 !important;margin:0 !important;padding-right:46px !important;border-radius:18px !important;box-sizing:border-box !important;overflow:visible !important}',
			'html body #maincontent #view .cbi-dynlist>.item>span{display:block !important;min-width:0 !important;max-width:100% !important;white-space:normal !important;overflow:visible !important;text-overflow:clip !important;overflow-wrap:anywhere !important;word-break:break-all !important}',
			'html body #maincontent #view .cbi-dynlist>.add-item{flex:1 1 100% !important;width:100% !important;max-width:100% !important;margin:0 !important;box-sizing:border-box !important}',
			/* 节点页表格撑满 */
			'html body #maincontent #view table{width:100% !important;max-width:100% !important;table-layout:auto !important;box-sizing:border-box !important}',
			'html body #maincontent #view table th,html body #maincontent #view table td{white-space:normal !important;overflow-wrap:anywhere !important;vertical-align:middle !important}',
			'html body #maincontent #view .cbi-section-table-titles,html body #maincontent #view .cbi-section-table-descr{width:100% !important}',
			'@media(max-width:760px){html body #maincontent #view .cbi-value{grid-template-columns:minmax(0,1fr) !important}html body #maincontent #view .cbi-value>.cbi-value-title{width:100% !important;max-width:100% !important}html body #maincontent #view .cbi-value>.cbi-value-description{grid-column:1 !important}html body #maincontent #view .cbi-dynlist>.item{flex-basis:100% !important}}'
		].join('\n');
		(document.head || document.documentElement).appendChild(stV3);
	}
	/* HP_LAYOUT6 开关归位：主题把开关放 tabs/悬浮时，搬到状态行右端；无状态行则放标签栏右端 */
	if (!window.__hpLayout6Toggle) {
		window.__hpLayout6Toggle = true;
		let hpObs = null;
		const hpPlaceToggle = () => {
			const t = document.getElementById('hp-mode-toggle');
			if (!t) return;
			const host = document.querySelector('#status_bar') || document.querySelector('#maincontent ul.tabs') || document.querySelector('#maincontent .cbi-tabmenu');
			if (!host) return;
			if (t.parentElement !== host) { t.classList.remove('hp-fixed'); host.appendChild(t); }
			if (hpObs) { hpObs.disconnect(); hpObs = null; }
		};
		const hpPlaceSoon = () => { try { hpPlaceToggle(); } catch (e) {} };
		if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpPlaceSoon); else hpPlaceSoon();
		setTimeout(hpPlaceSoon, 300); setTimeout(hpPlaceSoon, 1200);
		if (window.MutationObserver) { hpObs = new MutationObserver(hpPlaceSoon); hpObs.observe(document.documentElement, { childList: true, subtree: true }); setTimeout(() => { if (hpObs) { hpObs.disconnect(); hpObs = null; } }, 8000); }
	}

/* HP_SAVE_INDEX：保存时 map.parse() 对每个节点×选项调用 formvalue()/isActive()，每次都搜索整页 DOM；同步阶段复用索引。 */
if (!M.__hpSaveIdx) {
	M.__hpSaveIdx = true;
	const origParse = M.parse;
	M.parse = function() {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function') return origParse.apply(this, arguments);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a of [ 'data-field', 'data-section-id', 'id' ]) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origParse.apply(this, arguments); }
		finally { this.__hpIdx = null; }
	};
}

/* HP_BG_RPC：LuCI 把所有发给路由器的请求（保存配置、提交应用、查服务状态）攒到「浏览器下一次刷新画面」才一起发
 * （luci.js 里 requestAnimationFrame(flushRequestQueue)）。浏览器对切到后台的标签页完全不刷新画面，
 * 所以点了「保存并应用」马上切走，请求就一直卡在浏览器里没发出去，切回来才发——路由器根本没收到。
 * 这里：标签页在后台时，这类回调改用消息队列马上执行（后台不节流）；前台完全照旧。带限速，防止有循环刷新时空转。 */
if (!window.__hpBgRaf && typeof window.requestAnimationFrame === 'function' && typeof MessageChannel === 'function') {
	window.__hpBgRaf = true;
	const origRaf = window.requestAnimationFrame.bind(window);
	const origCancel = window.cancelAnimationFrame ? window.cancelAnimationFrame.bind(window) : () => {};
	const pend = new Map();
	const mq = [];
	let mc = null, winT = 0, winN = 0;
	const drain = () => { const l = mq.splice(0); for (const f of l) { try { f(); } catch (e) { console.error(e); } } };
	const kick = (run) => {
		const n = Date.now();
		if (n - winT > 1000) { winT = n; winN = 0; }
		if (++winN > 30) { setTimeout(run, 250); return; }
		mq.push(run);
		if (!mc) { mc = new MessageChannel(); mc.port1.onmessage = drain; }
		mc.port2.postMessage(0);
	};
	window.requestAnimationFrame = function(cb) {
		let done = false, id = 0;
		const run = (ts) => {
			if (done) return;
			done = true; pend.delete(id);
			cb(typeof ts === 'number' ? ts : (window.performance ? performance.now() : Date.now()));
		};
		id = origRaf(run);
		pend.set(id, { run: run, stop: () => { done = true; } });
		if (document.hidden) kick(run);
		return id;
	};
	window.cancelAnimationFrame = function(id) {
		const p = pend.get(id);
		if (p) { p.stop(); pend.delete(id); }
		return origCancel(id);
	};
	/* 刚排上队、还没等到画面刷新就切走的，切走那一刻立即补发 */
	document.addEventListener('visibilitychange', () => {
		if (!document.hidden) return;
		for (const p of Array.from(pend.values())) kick(p.run);
	});
}

/* HP_BG_APPLY：「保存并应用」不再要求页面一直开着。
 * 原版是“带回滚”的应用：页面必须在 90 秒内不停发确认，否则路由器把配置回滚；浏览器把切走的标签页节流/冻结后，
 * 回来就一直“正在应用”，甚至改动被回滚。只改了 homeproxy 配置时，改为路由器端直接应用（不需要页面确认），
 * 立刻关掉遮罩，右下角提示后台进度；切走再回来会立即刷新状态；不再整页重载。改了其他配置（网络等）仍走原版安全流程。 */
if (!ui.changes.__hpBgApply) {
	ui.changes.__hpBgApply = true;
	const KEY = 'hp-bg-apply';
	const callChanges = rpc.declare({ object: 'uci', method: 'changes', expect: { changes: {} } });
	const callSvc = rpc.declare({ object: 'service', method: 'list', params: [ 'name' ], expect: { '': {} } });
	const origApply = ui.changes.apply;

	const svcState = () => L.resolveDefault(callSvc('homeproxy'), {}).then((res) => {
		const inst = (res && res.homeproxy && res.homeproxy.instances) || {};
		const pids = [], names = [];
		let running = false;
		for (const n in inst) { names.push(n); if (inst[n].running) { running = true; if (inst[n].pid) pids.push(inst[n].pid); } }
		return { running: running, pids: pids.sort().join(','), names: names };
	});

	let box = null, hideT = null, shownAt = 0, shownKind = '';
	const hm = () => { const d = new Date(); return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2); };
	const toast = (text, kind, sticky) => {
		shownAt = Date.now(); shownKind = kind || 'info';
		if (!box || !box.isConnected) {
			box = document.createElement('div');
			box.id = 'hp-bgapply-toast';
			box.setAttribute('role', 'status');
			box.style.cssText = 'position:fixed;right:18px;bottom:18px;z-index:100000;max-width:min(420px,calc(100vw - 36px));padding:12px 38px 12px 14px;border-radius:14px;font-size:14px;line-height:1.5;white-space:pre-line;box-shadow:0 8px 28px rgba(8,40,90,.28);color:#0b2545;background:#fff;border:1px solid #cfe0f5;transition:opacity .2s';
			const x = document.createElement('span');
			x.textContent = '×';
			x.style.cssText = 'position:absolute;right:10px;top:6px;cursor:pointer;font-size:18px;opacity:.6';
			x.onclick = () => { box.remove(); };
			box.appendChild(x);
			box.appendChild(document.createElement('div'));
			document.body.appendChild(box);
		}
		const colors = { info: [ '#fff', '#cfe0f5' ], done: [ '#eefaf1', '#9ad3a8' ], error: [ '#fff1f0', '#f0a29b' ], warn: [ '#fff8e6', '#f2cf7a' ] }[kind || 'info'];
		box.style.background = colors[0]; box.style.borderColor = colors[1];
		box.lastChild.textContent = text;
		clearTimeout(hideT);
		if (!sticky) hideT = setTimeout(() => { if (box) box.remove(); }, 8000);
	};

	let timer = null, job = null;
	const finish = () => { clearTimeout(timer); timer = null; job = null; try { sessionStorage.removeItem(KEY); } catch (e) {} };
	const poll = () => {
		if (!job) return;
		clearTimeout(timer);
		const sec = Math.round((Date.now() - job.t0) / 1000), tReq = Date.now();
		svcState().then((st) => {
			if (!job) return;
			/* 标签页被浏览器冻结时，查询会卡在半路，回来才返回：这时「用时」不准，改说「离开期间已完成」 */
			const late = Date.now() - tReq > 15000;
			if (st.running && st.pids && st.pids !== job.pid0) {
				toast(late ? '✓ HomeProxy 早已应用完成，服务在运行（在你离开这个页面期间完成，现在 ' + hm() + '）。'
					: '✓ HomeProxy 配置已应用，服务已重启并在运行（用时 ' + sec + ' 秒，' + hm() + ' 完成）。', 'done');
				return finish();
			}
			if (st.running && (sec >= 45 || late)) {
				toast('✓ HomeProxy 配置已应用，服务在运行（' + hm() + '）。', 'done');
				return finish();
			}
			if (!st.running && !st.names.length && sec >= 30 && !job.wasRunning) {
				toast('配置已应用（HomeProxy 当前未启用/未运行）。', 'done');
				return finish();
			}
			if (sec >= 300) {
				toast('配置已写入路由器，但 HomeProxy 5 分钟内没有恢复运行。\n请到「服务状态」查看日志（节点很多时生成配置会比较慢）。', 'warn', true);
				return finish();
			}
			toast('配置已保存并提交，HomeProxy 正在后台应用/重启…（' + sec + ' 秒）\n可以切到别的页面，回来会自动更新状态。', 'info', true);
			timer = setTimeout(poll, sec < 20 ? 2000 : 4000);
		});
	};
	const start = (j) => { job = j; try { sessionStorage.setItem(KEY, JSON.stringify(j)); } catch (e) {} timer = setTimeout(poll, 3000); };
	document.addEventListener('visibilitychange', () => {
		if (document.hidden) return;
		if (job) return poll();
		/* 已经完成的提示别一直挂着：切回来时超过 15 秒的「已完成」直接收起 */
		if (box && box.isConnected && shownKind === 'done' && Date.now() - shownAt > 15000) box.remove();
	});
	window.addEventListener('focus', () => { if (job) poll(); });
	/* 页面被刷新/被浏览器丢弃后重新打开：接着显示上一次后台应用的结果 */
	try {
		const prev = JSON.parse(sessionStorage.getItem(KEY) || 'null');
		if (prev && Date.now() - prev.t0 < 300000) setTimeout(() => start(prev), 500);
		else sessionStorage.removeItem(KEY);
	} catch (e) {}

	ui.changes.apply = function(checked) {
		const self = this, args = arguments;
		return L.resolveDefault(callChanges(), null).then((changes) => {
			const configs = changes ? Object.keys(changes).filter((c) => Array.isArray(changes[c]) ? changes[c].length : true) : null;
			if (!configs || !configs.length || configs.some((c) => c !== 'homeproxy'))
				return origApply.apply(self, args);
			return svcState().then((st0) => {
				toast('正在提交 HomeProxy 配置…', 'info', true);
				return request.request(L.url('admin/uci', 'apply_unchecked'), {
					method: 'post', timeout: 60000,
					query: { sid: L.env.sessionid, token: L.env.token }
				}).then((r) => {
					if (r.status !== 204 && r.status !== 200) throw new Error('HTTP ' + r.status);
					try { ui.hideModal(); } catch (e) {}
					try { ui.changes.changes = {}; ui.changes.setIndicator(0); } catch (e) {}
					document.dispatchEvent(new CustomEvent('uci-applied'));
					start({ t0: Date.now(), pid0: st0.pids, wasRunning: st0.running });
					toast('配置已保存并提交，HomeProxy 正在后台应用/重启…\n可以切到别的页面，回来会自动更新状态。', 'info', true);
				});
			}).catch((err) => {
				toast('后台应用失败：' + (err && err.message || err) + '\n改用原版应用流程…', 'error');
				return origApply.apply(self, args);
			});
		});
	};
}

/* 点击跟随：表单重画（保存/应用/切换后 renderContents）和整页刷新（应用配置、更新订阅后 reload）
 * 都会把页面高度清零，滚动位置跳回页头。这里重画前锁住高度、画完回到原位置；刷新前记下位置，载入后恢复。 */
if (!M.__hpKeepScroll) {
	M.__hpKeepScroll = true;
	const se = () => document.scrollingElement || document.documentElement;
	const origRC = M.renderContents;
	M.renderContents = function() {
		const live = this.root && this.root.isConnected;
		const y = live ? se().scrollTop : 0;
		const h = live ? se().scrollHeight : 0;
		if (live && y > 0) document.body.style.minHeight = h + 'px';
		return origRC.apply(this, arguments).then((node) => {
			if (live && y > 0) {
				requestAnimationFrame(() => {
					se().scrollTop = y;
					document.body.style.minHeight = '';
					se().scrollTop = Math.min(y, se().scrollHeight);
				});
			}
			return node;
		}, (err) => { document.body.style.minHeight = ''; throw err; });
	};

	const KEY = 'hp-scroll:' + location.pathname;
	const save = () => { try { sessionStorage.setItem(KEY, JSON.stringify({ y: se().scrollTop, t: Date.now() })); } catch (e) {} };
	window.addEventListener('beforeunload', save);
	window.addEventListener('pagehide', save);
	let saved = null;
	try { saved = JSON.parse(sessionStorage.getItem(KEY) || 'null'); sessionStorage.removeItem(KEY); } catch (e) {}
	if (saved && saved.y > 0 && Date.now() - saved.t < 180000) {
		try { history.scrollRestoration = 'manual'; } catch (e) {}
		let tries = 0;
		const restore = () => {
			const ready = !document.querySelector('#view .spinning') && document.querySelector('#view .cbi-map');
			if (ready && se().scrollHeight >= saved.y + window.innerHeight * 0.5) { se().scrollTop = saved.y; return; }
			if (ready && tries > 20) { se().scrollTop = saved.y; return; }
			if (++tries < 150) setTimeout(restore, 100);
		};
		setTimeout(restore, 50);
	}
}

return baseclass.extend({});
__HP_PAYLOAD_HOMEPROXY_FASTDEPS_JS__
  cat > "$WORK/homeproxy-urltest-selector.js" <<'__HP_PAYLOAD_HOMEPROXY_URLTEST_SELECTOR_JS__'
'use strict';
'require baseclass';
'require uci';
'require dom';
'require fs';

/*
 * HomeProxy 节点选择器（统一界面）
 *  - 自动测速（主节点）：订阅组卡片（每组可设取用数量）+ 节点双栏，沿用 hp_urltest_* 稳定抽样
 *  - 故障转移 / 负载均衡（主节点）以及路由节点弹窗里的三种节点列表：同样的卡片 + 双栏，直接写回原控件
 *  操作：点卡片 = 整组加入/移除；左栏点击 = 加入；右栏点击 = 移除；Shift+点击 = 连选；▲ = 上移
 */

const ST = { config: 'homeproxy', hashFn: null, proxyNodes: {}, root: null, pool: null, timer: null, started: false, health: {}, renders: [] };

/* HP_PICK_SMART_V1：重复节点 / 出口在中国的节点。
 *   重复 = 别名/名称、所属订阅组（项目）连同全部配置都完全相同（hpDupKey）。
 *   lee 纠正（2026-12-14）：9 个域名用在几十个项目里，已用别名名称区分，
 *   不同别名不是重复：一键入选不跳过，卡片不显示「与其它组相同」警告。
 *   hpTunKey 只作每日实测健康记录指纹，不再作重复判定。
 *   中国 = 名字带 (CN) / [CN] / 🇨🇳 / CN 开头，或每日实测记录（/etc/homeproxy/tunnel-health.json）7 天内测出出口在中国。 */
const HP_CN_RE = /\([Cc][Nn]\)|（CN）|\[CN\]|🇨🇳|^[ \t]*CN([ \t_|-]|$)/;
function hpTunKey(s) {
  const k = [];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.' || n === 'label' || n === 'grouphash') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    v = String(v == null ? '' : v);
    if (n === 'masque_link') v = v.replace(/#.*$/, '');
    k.push(n + '=' + v);
  });
  return k.join('&');
}
function hpDupKey(s, label, groupTitle) {
  const k = [ 'label=' + String(label || (s && s.label) || ''), 'group=' + String(groupTitle || ''), 'grouphash=' + String((s && s.grouphash) || '') ];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    /* masque_link 的 #别名也算进去，不截掉 */
    k.push(n + '=' + String(v == null ? '' : v));
  });
  return k.join('&');
}
function hpFp(str) {
  let h = 5381;
  const b = (typeof TextEncoder !== 'undefined') ? new TextEncoder().encode(str) : Array.from(unescape(encodeURIComponent(str))).map((c) => c.charCodeAt(0));
  for (let i = 0; i < b.length; i++) h = (h * 33 + b[i]) % 4294967296;
  return ('0000000' + h.toString(16)).slice(-8);
}
/* 官方 WARP 端点（162.159.192-207.x / 188.114.96-99.x / 2606:4700:… / *.cloudflareclient.com）直连：
 * Cloudflare 按连进来的宽带给出口 IP 标归属地 → 从国内直连出口就显示中国（AI 网站会拒绝）。
 * 经中转（韩国 211.47…、各国 IPv6 …a29f:c602 这类）或带前置 detour 的不算，出口跟中转所在地走。 */
function hpWarpDirect(s, tun) {
  if (!tun || !s) return false;
  let host = '', detour = !!s.detour;
  const link = String(s.masque_link || '');
  if (link) {
    const m = /^[a-z0-9+.-]+:\/\/(\[[^\]]+\]|[^:\/?#]+)/i.exec(link);
    if (m) host = m[1];
    if (/[?&](detour|dialer[-_]proxy)=/i.test(link)) detour = true;
  } else if (s.masque_json) {
    let o = null;
    try { o = JSON.parse(s.masque_json); } catch (e) { }
    if (o) {
      if (/openvpn/.test(String(o.type || ''))) return false;
      if (o.detour) detour = true;
      const dv = (o.masque && o.masque.device) || o.device || {};
      const pe = Array.isArray(o.peers) && o.peers[0] ? o.peers[0] : {};
      host = String(o.server || pe.address || pe.server || dv.endpoint_v4 || dv.endpoint_v6 || '').replace(/:[0-9]+$/, '');
    }
  }
  if (!host) host = String(s.address || s.server || '');
  if (detour) return false;
  host = host.replace(/^\[|\]$/g, '').toLowerCase();
  const v4 = /^(\d+)\.(\d+)\.(\d+)\.\d+$/.exec(host);
  if (v4) {
    const a = +v4[1], b = +v4[2], c = +v4[3];
    return (a === 162 && b === 159 && c >= 192 && c <= 207) || (a === 188 && b === 114 && c >= 96 && c <= 99);
  }
  return /^2606:4700:/.test(host) || /(^|\.)cloudflareclient\.com$/.test(host);
}
function hpCnWhy(n) {
  if (!n || n.key == null) return '';
  if (HP_CN_RE.test(n.label || '') || HP_CN_RE.test(n.rawLabel || '')) return '名字带 CN';
  const h = ST.health ? ST.health[n.id] : null;
  if (h && h.s === 'cn' && (!h.k || h.k === n.fp) && (Date.now() / 1000 - (+h.t || 0)) < 7 * 86400) return '每日实测：出口在中国';
  if (n.warpCn) return '官方 WARP 端点直连：出口 IP 归属地跟着你的宽带显示中国，AI 网站会拒绝（经中转的不算）';
  return '';
}
function hpIsCn(n) { return !!hpCnWhy(n); }
function hpLoadHealth() {
  if (ST.healthLoading) return;
  ST.healthLoading = true;
  try {
    fs.read('/etc/homeproxy/tunnel-health.json').then((t) => {
      let j = null;
      try { j = JSON.parse(t || '{}'); } catch (e) { }
      if (j && typeof j === 'object') {
        ST.health = j;
        ST.healthN = Object.keys(j).length;
        ST.renders = ST.renders.filter((r) => r.root.isConnected);
        ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } });
      }
    }).catch(() => { ST.healthFail = true; ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } }); });
  } catch (e) { ST.healthFail = true; }
}

/* HP_REAL_TYPE：sing-box JSON 订阅里的节点（vless / openvpn / wireguard …）在 HomeProxy 里统一存成 masque 类型
 * （masque_json 原样透传给核心），界面上换成真实协议显示；隧道判断与生成器 hp_node_is_endpoint 一致。 */
const HP_TUN_TYPES = { wireguard: 1, warp: 1, tailscale: 1, 'masque-client': 1, awg: 1, amneziawg: 1, 'openvpn-client': 1, 'openvpn-server': 1 };
function hpInnerType(s) {
  if (!s || s.type !== 'masque') return '';
  if (s.masque_json) {
    try { const o = JSON.parse(s.masque_json); if (o && o.type) return String(o.type); } catch (e) { }
    return '';
  }
  return 'masque-link';
}
function hpRealType(s) {
  const t = String((s && s.type) || '');
  if (t !== 'masque') return t;
  const x = hpInnerType(s);
  if (x === 'openvpn-client' || x === 'openvpn-server') return 'openvpn';
  if (x === 'masque-client' || x === 'masque-link' || !x) return 'masque';
  if (x === 'awg') return 'amneziawg';
  return x;
}
function hpIsTunnel(s) {
  if (!s) return false;
  if (s.type === 'wireguard') return true;
  if (s.type !== 'masque') return false;
  const x = hpInnerType(s);
  /* masque:// 链接 / 旧版字段：大多是 WARP 的 MASQUE，生成时是 warp 端点 */
  return x === 'masque-link' || !!HP_TUN_TYPES[x];
}
function hpFixLabel(label, s) {
  const t = hpRealType(s);
  const str = String(label == null ? '' : label);
  return (t && t !== 'masque' && str.indexOf('[masque] ') === 0) ? '[' + t + '] ' + str.slice(9) : str;
}
/* client.js 生成 proxy_nodes 之后、建表单之前调用：下拉框（主节点 / 分流规则节点）也显示真实协议 */
function fixNodeLabels(proxyNodes, config) {
  try {
    if (!proxyNodes) return;
    uci.sections(config || 'homeproxy', 'node', (s) => {
      const id = s['.name'];
      if (proxyNodes[id] != null) proxyNodes[id] = hpFixLabel(proxyNodes[id], s);
    });
  } catch (e) { console.error('[homeproxy-ui] fixNodeLabels', e); }
}
const LIST_OPT_RE = /^((main_)?(urltest|fallback|balancer)_nodes|hp_ovpn_g[1-3]_bak)$/;  /* HP_OVPN_BAK_PICKER：测速组备用节点也用卡片/双栏选择器 */
const TITLE_RE = /(URLTest|Fallback|Balancer|自动测速|故障转移|负载均衡).*(nodes|节点)/i;
const MAX_ROWS = 300;
const KIND_NAME = { urltest: '自动测速', fallback: '故障转移', balancer: '负载均衡', backup: '备用' };

function toArr(v) {
  return Array.isArray(v) ? v.slice() : ((v != null && v !== '') ? [ v ] : []);
}

function listValue(config, section, option) {
  return toArr(uci.get(config, section, option));
}

function el(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = text;
  return node;
}

/* 节点名拆分：[vless] 协议高亮 + 「优选域名/优选IP」小徽标（只改显示，不改数据） */
function buildLabel(label) {
  const box = el('span', 'hp-us-label');
  let rest = String(label == null ? '' : label);
  const m1 = rest.match(/^\[([^\]]{1,16})\]\s*/);
  if (m1) {
    box.appendChild(el('span', 'hp-us-proto', m1[1]));
    rest = rest.slice(m1[0].length);
  }
  const m2 = rest.match(/^(优选域名|优选IP|优选ip|优选)\s+/);
  if (m2) {
    box.appendChild(el('span', 'hp-us-badge', m2[1]));
    rest = rest.slice(m2[0].length);
  }
  box.appendChild(document.createTextNode(rest));
  return box;
}

function injectCss() {
  if (document.getElementById('hp-us-css')) return;
  const style = el('style');
  style.id = 'hp-us-css';
  style.textContent = `
.hp-us{margin:6px 0 12px;padding:0;color:inherit;width:100%;max-width:100%;box-sizing:border-box}
.hp-us *{box-sizing:border-box}
.hp-us details{border:0 !important;background:transparent !important;box-shadow:none !important}
.hp-us summary{cursor:pointer;font-weight:800;padding:8px 0;list-style:none}
.hp-us summary::-webkit-details-marker{display:none}
.hp-us summary:before{content:'▸';display:inline-block;margin-right:8px;transition:transform .15s}
.hp-us details[open] summary:before{transform:rotate(90deg)}
.hp-us-help{opacity:.8;font-size:.92em;margin:2px 0 10px;line-height:1.5}
.hp-us-groups{display:grid !important;grid-template-columns:repeat(auto-fill,minmax(min(230px,100%),1fr));gap:8px;margin:8px 0 12px;align-items:stretch !important}
.hp-us-group{display:flex !important;flex-direction:column;gap:4px;padding:8px 10px;border:1px solid var(--border-color,#8886);border-radius:10px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none;height:100% !important;min-height:0 !important;align-self:stretch !important;box-sizing:border-box}
.hp-us-group:hover{border-color:var(--primary-color,#16a085)}
.hp-us-group.on{border:2px solid var(--primary-color,#16a085);background:color-mix(in srgb,var(--primary-color,#16a085) 12%,var(--background-color,#fff))}
.hp-us-group-name{display:block;font-weight:700;font-size:15px !important;white-space:normal;word-break:normal;overflow-wrap:anywhere;line-height:1.3}
.hp-us-group-sub{display:block;opacity:.85;font-size:13px !important;line-height:1.35}
.hp-us-take{display:flex !important;align-items:center;gap:6px;font-size:.88em}
.hp-us-take input{width:72px !important;min-width:0 !important;max-width:72px !important;margin:0 !important;padding:4px 6px !important;height:auto !important}
.hp-us-toolbar{display:flex !important;flex-wrap:wrap;gap:8px;align-items:center;margin:10px 0}
.hp-us-toolbar input,.hp-us-toolbar select{width:auto !important;max-width:100%;margin:0 !important}
.hp-us-search{flex:1 1 220px;min-width:150px}
.hp-us-filter{flex:0 1 220px;min-width:150px}
.hp-us-btn{margin:0 !important;cursor:pointer}
.hp-us-btn[disabled]{opacity:.5;cursor:default}
.hp-us-columns{display:grid !important;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:14px}
.hp-us-pane{min-width:0;padding:4px 0}
.hp-us-pane h4{margin:0 0 8px;font-size:1em;font-weight:800}
.hp-us-list{display:flex !important;flex-direction:column;gap:5px;max-height:340px;overflow:auto;padding:0;margin:0}
.hp-us-node{display:flex !important;align-items:center;gap:8px;padding:7px 10px;border:1px solid var(--border-color,#8885);border-radius:8px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none}
.hp-us-node:hover{border-color:var(--primary-color,#16a085);background:var(--hover-bg,rgba(128,128,128,.12))}
.hp-us-node.sel{border-color:var(--primary-color,#16a085)}
.hp-us-label{flex:1;min-width:0;overflow-wrap:anywhere}
.hp-us-tag{font-size:.78em;opacity:.7;white-space:nowrap;max-width:40%;overflow:hidden;text-overflow:ellipsis}
.hp-us-pos{font-size:.78em;font-weight:800;opacity:.8}
.hp-us-act{font-weight:800;padding:0 6px;border-radius:5px}
.hp-us-act:hover{background:rgba(128,128,128,.25)}
.hp-us-empty{opacity:.65;padding:10px}
.hp-us-more{opacity:.7;padding:6px 10px;font-size:.88em}
.hp-us-stats{font-weight:800;margin:12px 0 4px;padding:10px 12px;border-radius:8px;background:var(--background-color-high,#8881)}
.hp-us-foot{font-size:.86em;opacity:.72;margin-top:6px}
.hp-us-err{color:#fff;background:#c0392b;padding:8px 12px;border-radius:8px;margin:6px 0;font-size:.92em}
.hp-us-usage{display:flex !important;flex-wrap:wrap;align-items:center;gap:8px 12px;margin:4px 0 10px;padding:9px 14px;border:2px solid #f08c00;border-radius:12px;background:#fff8ec !important;color:#4a2a00 !important;line-height:1.5}
.hp-us-usage-k{font-size:.82em;font-weight:800;padding:2px 10px;border-radius:999px;background:#f08c00;color:#fff !important}
.hp-us-usage-v{font-size:1.12em;font-weight:900;color:#a33f00 !important}
.hp-us-usage-n{font-size:.88em;font-weight:600;color:#6b4a1f !important}
.hp-us-group.cur{outline:3px solid #f08c00;outline-offset:1px}
.hp-us-allcard .hp-us-group-name{color:#a33f00}
.hp-us-group-warn{color:#b35c00;opacity:1 !important;font-weight:700}
.hp-us-cardbtn{align-self:flex-start;margin:auto 0 0 !important;-webkit-text-fill-color:#fff !important;padding:5px 16px !important;font-size:14px !important;font-weight:800 !important;border:2px solid #0b5fa5 !important;border-radius:999px !important;background:#0b5fa5 !important;color:#fff !important;text-shadow:none !important;opacity:1 !important;cursor:pointer;line-height:1.3 !important;height:auto !important;min-height:0 !important}
.hp-us-cardbtn:hover{background:#084a82 !important;border-color:#084a82 !important;color:#fff !important}
.hp-us-cardbtn.off{border-color:#b42318 !important;background:#b42318 !important;color:#fff !important}
.hp-us-cardbtn.off:hover{background:#8f1d13 !important;border-color:#8f1d13 !important}
html body #maincontent #view .hp-us button.hp-us-cardbtn,html body #maincontent #view .hp-us button.hp-us-cardbtn.off{color:#fff !important;-webkit-text-fill-color:#fff !important;text-shadow:none !important;opacity:1 !important}
.hp-us-flag{font-size:.74em;font-weight:800;padding:0 6px;border-radius:6px;border:1px solid;white-space:nowrap}
.hp-us-flag.cn{color:#c92a2a;border-color:#e03131;background:#fff5f5}
.hp-us-flag.dup{color:#b35c00;border-color:#f08c00;background:#fff8ec}
@media(max-width:760px){.hp-us-columns{grid-template-columns:1fr}.hp-us-list{max-height:240px}}
`;
  document.head.appendChild(style);
}

/* 读取订阅组与全部节点 */
function loadData() {
  const config = ST.config;
  const groups = [];
  const byHash = Object.create(null);
  for (const raw of listValue(config, 'subscription', 'subscription_url')) {
    try {
      const url = new URL(raw);
      const base = String(raw).replace(/#.*$/, '');
      let title = url.hostname;
      if (url.hash) {
        try { title = decodeURIComponent(url.hash.slice(1)) || url.hostname; } catch (e) { title = url.hash.slice(1) || url.hostname; }
      }
      const hash = ST.hashFn(base);
      if (byHash[hash]) continue;
      const g = { hash, key: hash, title, ids: [], url: base };
      groups.push(g);
      byHash[hash] = g;
    } catch (e) { }
  }
  const manual = { hash: '', key: '_manual', title: '手动添加', ids: [] };
  const nodes = [];
  const byId = Object.create(null);
  uci.sections(config, 'node', (s) => {
    const id = s['.name'];
    const label = hpFixLabel(ST.proxyNodes[id] || s.label || s.address || id, s);
    const g = (s.grouphash && byHash[s.grouphash]) ? byHash[s.grouphash] : manual;
    const key = hpDupKey(s, label, g.title);
    const tun = hpIsTunnel(s);
    const n = { id, label: String(label), rawLabel: String(s.label || ''), type: hpRealType(s), tun, group: g, key, fp: hpFp(hpTunKey(s)), dup: false, warpCn: hpWarpDirect(s, tun) };
    nodes.push(n);
    byId[id] = n;
    g.ids.push(id);
  });
  /* 名称/项目/配置全都相同的节点才算重复：第一个正常，后面的标「重复」；不同别名不标 */
  const firstKey = Object.create(null);
  nodes.forEach((n) => { if (firstKey[n.key]) { n.dup = true; n.dupOf = firstKey[n.key]; } else firstKey[n.key] = n.id; });
  /* 卡片名：订阅链接没写备注时标题只是域名（9 组域名用在几十个项目里分不清），
     用组内节点名最常见的前缀当名字，域名退到后面小字 */
  groups.forEach((g) => {
    if (!g.ids.length) return;
    const cnt = {};
    g.ids.forEach((id) => {
      const l = String((byId[id] || {}).label || '').replace(/^\[[^\]]+\]\s*/, '');
      const m = /^([^\s_\-·|]+)/.exec(l);
      if (m && m[1].length >= 2 && !/^\d+$/.test(m[1])) cnt[m[1]] = (cnt[m[1]] || 0) + 1;
    });
    let best = '', bn = 0;
    Object.keys(cnt).forEach((k) => { if (cnt[k] > bn) { bn = cnt[k]; best = k; } });
    if (best && bn >= Math.max(2, g.ids.length / 3) && g.title.indexOf(best) < 0)
      g.title = best + ' · ' + g.title;
  });
  /* 同名订阅（例如同一个转换站的 H2 / H3 两个链接）：卡片名后面补上区别 */
  const byTitle = Object.create(null);
  groups.forEach((g) => { (byTitle[g.title] = byTitle[g.title] || []).push(g); });
  Object.keys(byTitle).forEach((t) => {
    const set = byTitle[t];
    if (set.length < 2) return;
    const qs = set.map((g) => { try { return new URL(g.url).searchParams; } catch (e) { return new URLSearchParams(''); } });
    const allKeys = new Set();
    qs.forEach((q) => q.forEach((v, k) => allKeys.add(k)));
    const diffKeys = Array.from(allKeys).filter((k) => new Set(qs.map((q) => q.get(k))).size > 1);
    set.forEach((g, i) => {
      let h2 = 0, h3 = 0;
      g.ids.forEach((id) => { const l = byId[id] ? byId[id].label : ''; if (/(^|[^0-9A-Za-z])H2([^0-9A-Za-z]|$)/.test(l)) h2++; if (/(^|[^0-9A-Za-z])H3([^0-9A-Za-z]|$)/.test(l)) h3++; });
      let hint = '';
      if (h2 > h3) hint = 'H2 · TCP';
      else if (h3 > h2) hint = 'H3 · QUIC';
      if (!hint && diffKeys.length)
        hint = diffKeys.slice(0, 2).map((k) => { const v = qs[i].get(k); return v == null ? '无 ' + k : k + '=' + String(v).slice(0, 12); }).join(' ');
      g.title = t + ' · ' + (hint || '#' + (i + 1));
    });
  });
  return { groups, manual, nodes, byId };
}

/*
 * 把已选节点写回原来的列表控件。
 * 不用 setValue：它会逐个重新添加，每添加一个就触发一轮表单检查，节点多时要卡好几秒。
 * 这里一次性替换隐藏控件里的条目，只触发一次变更事件。
 */
function writeList(inst, box, arr, labelOf) {
  const addItem = Array.from(box.children).find((c) => c.classList && c.classList.contains('add-item'));
  if (!addItem) {
    inst.setValue(arr);
    return;
  }
  Array.from(box.children).forEach((c) => {
    if (c.classList && c.classList.contains('item')) box.removeChild(c);
  });
  const name = (inst.options && inst.options.name) || box.id || '';
  const frag = document.createDocumentFragment();
  const seen = new Set();
  arr.forEach((v) => {
    if (v == null || v === '' || seen.has(v)) return;
    seen.add(v);
    const item = el('div', 'item');
    item.appendChild(el('span', '', labelOf ? labelOf(v) : v));
    const hid = document.createElement('input');
    hid.type = 'hidden';
    hid.name = name;
    hid.value = v;
    item.appendChild(hid);
    frag.appendChild(item);
  });
  box.insertBefore(frag, addItem);
  try {
    box.dispatchEvent(new CustomEvent('cbi-dynlist-change', { bubbles: true, detail: { instance: inst, element: box } }));
  } catch (e) { }
}

/* 通用界面：卡片 + 双栏。适配器 ad 决定“选了什么、怎么保存” */
function buildUI(data, ad) {
  const st = { q: '', gf: '', lastL: -1, lastR: -1 };
  const ghost = (id) => ({ id, label: id + '（节点已不存在）', type: '', group: data.manual });
  const nodeOf = (id) => data.byId[id] || ghost(id);

  const root = el('section', 'hp-us' + (ad.pool ? ' hp-urltest-selector' : ''));
  const details = el('details');
  details.open = true;
  details.appendChild(el('summary', '', (ad.usage ? ad.usage + ' — ' : '') + ad.title));
  if (ad.usage) {
    const ub = el('div', 'hp-us-usage');
    ub.appendChild(el('span', 'hp-us-usage-k', '用于'));
    ub.appendChild(el('span', 'hp-us-usage-v', ad.usage));
    if (ad.usageNote) ub.appendChild(el('span', 'hp-us-usage-n', ad.usageNote));
    details.appendChild(ub);
  }
  details.appendChild(el('div', 'hp-us-help', ad.help + ' 卡片：点卡片＝只看这一组；卡片上的「一键入选」＝整组加入（只去掉名称和配置都完全相同的、出口在中国的；同域名不同别名/项目不算重复，不跳过）。'));

  const cards = el('div', 'hp-us-groups');
  details.appendChild(cards);

  const toolbar = el('div', 'hp-us-toolbar');
  const search = el('input', 'hp-us-search');
  search.type = 'search';
  search.placeholder = '搜索节点名称 / 类型 / 订阅组';
  search.setAttribute('autocomplete', 'off');
  const filter = el('select', 'hp-us-filter');
  const optAll = el('option', '', '全部订阅组 / 手动节点');
  optAll.value = '';
  filter.appendChild(optAll);
  ad.groups().forEach((g) => {
    const o = el('option', '', g.title);
    o.value = g.key;
    filter.appendChild(o);
  });
  const btnAdd = el('button', 'cbi-button cbi-button-action hp-us-btn', '全部加入');
  btnAdd.type = 'button';
  const btnDel = el('button', 'cbi-button hp-us-btn', '全部移除');
  btnDel.type = 'button';
  const btnClear = el('button', 'cbi-button cbi-button-negative hp-us-btn', '清空已选');
  btnClear.type = 'button';
  filter.style.setProperty('display', 'none', 'important');	/* 订阅组筛选改成点卡片 */
  const btnCn = el('button', 'cbi-button cbi-button-negative hp-us-btn', '移除中国出口');
  btnCn.type = 'button';
  btnCn.title = '把已选里标「中国出口」的全部移除（以前选进来的也会清掉）';
  btnCn.addEventListener('click', () => { ad.remove(ad.selected().filter((id) => data.byId[id] && hpIsCn(data.byId[id]))); render(); });
  toolbar.append(search, filter, btnAdd, btnDel, btnCn, btnClear);
  details.appendChild(toolbar);

  const columns = el('div', 'hp-us-columns');
  const left = el('div', 'hp-us-pane');
  const leftTitle = el('h4', '', '可选节点 · 点击加入（Shift 连选）');
  const leftList = el('div', 'hp-us-list');
  left.append(leftTitle, leftList);
  const right = el('div', 'hp-us-pane');
  const rightTitle = el('h4', '', '已选节点 · 点击移除（Shift 连选）');
  const rightList = el('div', 'hp-us-list');
  right.append(rightTitle, rightList);
  columns.append(left, right);
  details.appendChild(columns);

  const stats = el('div', 'hp-us-stats');
  details.appendChild(stats);
  /* HP_EP_CAP：已选的 MASQUE / WARP / WireGuard / OpenVPN 隧道节点太多时提示（生成配置时每组只启用 3 个）；vless 等普通节点不算 */
  const tunWarn = el('div', 'hp-us-tunwarn', '');
  tunWarn.style.cssText = 'display:none;margin:8px 0 2px;padding:7px 12px;border:2px solid #f5a524;border-radius:12px;background:rgba(245,165,36,.12);font-weight:600;line-height:1.5';
  details.appendChild(tunWarn);
  /* HP_TUN_CAP_UI：隧道类节点上限输入框，写 homeproxy.config.hp_tunnel_cap（0 = 不限，默认 3），点页面底部“保存并应用”生效 */
  const capBox = el('div', 'hp-us-tuncap', '');
  capBox.style.cssText = 'display:none;margin:8px 0 2px;padding:8px 12px;border:2px solid rgba(80,160,255,.55);border-radius:12px;background:rgba(80,160,255,.10);line-height:1.6;font-weight:600;white-space:pre-wrap';
  const capInfo = el('div', '', '');
  const capRow = el('div', '', '');
  capRow.style.cssText = 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:6px';
  const capLabel = el('span', '', '每个使用处最多启用的隧道节点数：');
  const capInput = document.createElement('input');
  capInput.type = 'number';
  capInput.min = '0';
  capInput.max = '99';
  capInput.step = '1';
  capInput.style.cssText = 'width:90px;padding:4px 8px;border-radius:8px;border:2px solid rgba(80,160,255,.6)';
  const capCur = uci.get(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap');
  capInput.value = /^[0-9]+$/.test(String(capCur == null ? '' : capCur)) ? String(capCur) : '3';
  const capHint = el('span', '', '（0 = 不限；改完点页面底部“保存并应用”）');
  capInput.addEventListener('change', () => {
    let v = parseInt(capInput.value, 10);
    if (!(v >= 0)) v = 3;
    if (v > 99) v = 99;
    capInput.value = String(v);
    uci.set(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap', String(v));
    capHint.textContent = '（已记下 ' + v + '，点页面底部“保存并应用”后生效' + ((v === 0 || v > 8) ? '；256MB 内存的路由器不建议超过 8，0 = 不限容易拖垮' : '') + '）';
    render();
  });
  capRow.append(capLabel, capInput, capHint);
  capBox.append(capInfo, capRow);
  details.appendChild(capBox);
  details.appendChild(el('div', 'hp-us-foot', ad.foot));
  root.appendChild(details);

  let leftShown = [];
  let rightShown = [];
  let leftAll = [];
  let rightAll = [];
  let posMap = new Map();
  let leftSkip = { dup: 0, cn: 0 };
  /* 一键入选：去掉出口在中国的、和已选 / 本次已挑的名称+项目+配置全相同的；不同别名不跳过 */
  const smartPick = (ids) => {
    const selKeys = new Set(ad.selected().map((id) => (data.byId[id] || {}).key).filter((k) => k != null));
    const out = [], skip = { dup: 0, cn: 0 };
    ids.forEach((id) => {
      const n = data.byId[id];
      if (!n) return;
      if (hpIsCn(n)) { skip.cn++; return; }
      if (selKeys.has(n.key)) { skip.dup++; return; }
      selKeys.add(n.key);
      out.push(id);
    });
    return { ids: out, skip };
  };
  const skipText = (k) => (k.dup || k.cn) ? '（去掉' + (k.dup ? ' 重复 ' + k.dup : '') + (k.cn ? ' 中国 ' + k.cn : '') + '）' : '';

  const matches = (n) => {
    if (st.gf && n.group.key !== st.gf) return false;
    if (!st.q) return true;
    return (n.label + ' ' + n.id + ' ' + n.type + ' ' + n.group.title).toLowerCase().indexOf(st.q) >= 0;
  };

  function fillList(listEl, items, side, emptyText) {
    const top = listEl.scrollTop;
    listEl.replaceChildren();
    if (!items.length) {
      listEl.appendChild(el('div', 'hp-us-empty', emptyText));
      return [];
    }
    const shown = items.slice(0, MAX_ROWS);
    shown.forEach((n, idx) => {
      const row = el('div', 'hp-us-node' + (side === 'R' ? ' sel' : ''));
      row.setAttribute('role', 'button');
      row.setAttribute('tabindex', '0');
      row.title = '[' + (n.type || '') + '] ' + n.group.title + ' ' + n.label;
      if (side === 'R' && ad.order) row.appendChild(el('span', 'hp-us-pos', '#' + (posMap.get(n.id) || 0)));
      row.appendChild(buildLabel(n.label));
      const why = hpCnWhy(n);
      if (why) { const f = el('span', 'hp-us-flag cn', '中国出口'); f.title = why; row.appendChild(f); row.title += '\n中国出口：' + why; }
      if (n.dup) { const f = el('span', 'hp-us-flag dup', '与已选同配置'); f.title = '和 ' + ((data.byId[n.dupOf] || {}).label || '另一个节点') + ' 名称、所属项目和配置都完全相同，一键入选会自动跳过'; row.appendChild(f); }
      row.appendChild(el('span', 'hp-us-tag', n.group.title));
      if (side === 'R' && ad.order) {
        const up = el('span', 'hp-us-act', '▲');
        up.title = '上移一位（故障转移按顺序尝试）';
        up.addEventListener('click', (ev) => { ev.stopPropagation(); ad.moveUp(n.id); render(); });
        row.appendChild(up);
      }
      row.appendChild(el('span', 'hp-us-act', side === 'R' ? '' : '＋'));
      const act = (ev) => {
        const lastKey = side === 'R' ? 'lastR' : 'lastL';
        let ids = [ n.id ];
        if (ev && ev.shiftKey && st[lastKey] >= 0 && st[lastKey] < shown.length) {
          const a = Math.min(st[lastKey], idx), b = Math.max(st[lastKey], idx);
          ids = shown.slice(a, b + 1).map((x) => x.id);
        }
        if (side === 'R') ad.remove(ids); else ad.add(ids);
        st[lastKey] = idx;
        render();
      };
      row.addEventListener('click', act);
      row.addEventListener('keydown', (ev) => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); act(ev); } });
      listEl.appendChild(row);
    });
    if (items.length > MAX_ROWS)
      listEl.appendChild(el('div', 'hp-us-more', '还有 ' + (items.length - MAX_ROWS) + ' 个没显示，请搜索或选订阅组缩小范围'));
    listEl.scrollTop = top;
    return shown;
  }

  function render() {
    cards.replaceChildren();
    if (!ad.groups().length) cards.appendChild(el('div', 'hp-us-empty', '没有订阅组：只有在「订阅」页保存了订阅链接，这里才会出现订阅组卡片；手动添加的节点请在下面的节点列表里选择。'));
    if (ad.groups().length) {
      const allCard = el('div', 'hp-us-group hp-us-allcard' + (st.gf ? '' : ' cur'));
      allCard.setAttribute('role', 'button');
      allCard.setAttribute('tabindex', '0');
      allCard.appendChild(el('span', 'hp-us-group-name', '全部订阅组'));
      allCard.appendChild(el('span', 'hp-us-group-sub', '共 ' + data.nodes.length + ' 个节点' + (st.gf ? '　点这里看全部' : '　正在看全部')));
      const actAll = () => { st.gf = ''; filter.value = ''; st.lastL = st.lastR = -1; render(); };
      allCard.addEventListener('click', actAll);
      allCard.addEventListener('keydown', (ev) => { if (ev.target === allCard && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); actAll(); } });
      cards.appendChild(allCard);
    }
    ad.groups().forEach((g) => {
      const stt = ad.groupState(g);
      const card = el('div', 'hp-us-group' + (stt.on ? ' on' : '') + (st.gf === g.key ? ' cur' : ''));
      card.setAttribute('role', 'button');
      card.setAttribute('tabindex', '0');
      card.title = g.title + '（点卡片＝只看这一组的节点）';
      card.appendChild(el('span', 'hp-us-group-name', g.title));
      card.appendChild(el('span', 'hp-us-group-sub', stt.sub));
      const nd = g.ids.filter((id) => data.byId[id] && data.byId[id].dup).length;
      const nc = g.ids.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
      if (nd || nc) card.appendChild(el('span', 'hp-us-group-sub hp-us-group-warn', (nd ? '与其它组名称和配置都完全相同 ' + nd + ' 个（一键入选自动跳过，不重复加）' : '') + (nc ? ' 中国出口 ' + nc + ' 个' : '')));
      const take = ad.takeInput ? ad.takeInput(g) : null;
      if (take) card.appendChild(take);
      const btn = el('button', 'cbi-button hp-us-cardbtn' + (stt.on ? ' off' : ''), stt.on ? '整组移出' : '一键入选');
      btn.type = 'button';
      btn.addEventListener('click', (ev) => {
        ev.stopPropagation();
        if (ad.pool) ad.toggleGroup(g);
        else if (stt.on) ad.remove(g.ids);
        else ad.add(smartPick(g.ids).ids);
        render();
      });
      card.appendChild(btn);
      const act = () => { st.gf = (st.gf === g.key) ? '' : g.key; filter.value = st.gf; st.lastL = st.lastR = -1; render(); };
      card.addEventListener('click', act);
      card.addEventListener('keydown', (ev) => { if (ev.target === card && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); act(); } });
      cards.appendChild(card);
    });

    const sel = ad.selected();
    const selSet = new Set(sel);
    posMap = new Map(sel.map((id, i) => [ id, i + 1 ]));
    leftAll = data.nodes.filter((n) => !selSet.has(n.id) && matches(n));
    rightAll = sel.map(nodeOf).filter(matches);
    leftShown = fillList(leftList, leftAll, 'L', data.nodes.length ? '没有可加入的节点（已全部选中，或被搜索条件过滤）' : '还没有任何节点，请先在“节点设置”里更新订阅');
    rightShown = fillList(rightList, rightAll, 'R', sel.length ? '没有匹配的已选节点' : '尚未选择节点：左边点一下就加入');
    leftTitle.textContent = '可选节点 · 点击加入（' + leftAll.length + '）';
    rightTitle.textContent = '已选节点 · 点击移除（' + rightAll.length + '）';
    const sp = smartPick(leftAll.map((n) => n.id));
    leftSkip = sp.skip;
    btnAdd.textContent = '一键入选（' + sp.ids.length + '）' + skipText(sp.skip);
    btnAdd.title = '把左栏当前列出的节点全部加入；出口在中国的、和已选配置完全相同的自动去掉（想要它们可以在左栏单独点）';
    btnAdd.disabled = !sp.ids.length;
    btnDel.textContent = '全部移除（' + rightAll.length + '）';
    btnDel.disabled = !rightAll.length;
    btnClear.disabled = !sel.length;
    const selCn = sel.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
    stats.textContent = ad.stats() + (selCn ? '　｜　⚠ 已选里有 ' + selCn + ' 个中国出口（右栏标红，点一下移除；或点下面「移除中国出口」）' : '') +
      '　｜　实测记录：' + (ST.healthN == null ? (ST.healthFail ? '读不到（只按名字 / 官方 WARP 判断）' : '读取中') : ST.healthN + ' 条');
    btnCn.textContent = '移除中国出口（' + selCn + '）';
    btnCn.disabled = !selCn;
    btnCn.style.display = selCn ? '' : 'none';
    const tun = sel.filter((id) => !!(nodeOf(id) || {}).tun).length;
    const capN = parseInt(capInput.value, 10);
    const capShow = isNaN(capN) ? 3 : capN;
    const capAll = data.nodes.filter((n) => n.tun).length;
    capBox.style.display = capAll ? '' : 'none';
    capInfo.textContent = '隧道类节点（有数量限制）= MASQUE / WARP / WireGuard / OpenVPN（列表里按真实协议显示为 [masque] [warp] [wireguard] [openvpn]）。\nvless / vmess / trojan / shadowsocks / hysteria2 / tuic / anytls / socks 等普通代理节点不受限制，全部启用。每个使用处（主节点组、每条分流规则的组）各自最多启用 ' + (capShow ? capShow + ' 个' : '不限') + '；当前全部节点里共有 ' + capAll + ' 个隧道类节点，本组已选 ' + tun + ' 个。';
    if (capShow > 0 && tun > capShow) {
      tunWarn.textContent = '⚠ 已选节点里有 ' + tun + ' 个隧道类节点（MASQUE / WARP / WireGuard / OpenVPN；不是订阅被限制，vless 等普通节点全部启用）：每个在用的节点组只启用 ' + capShow + ' 个（RT-AC42U 只有 256MB 内存，每个隧道都常驻一条连接；上限在上面的输入框改）。不是盲选：先去掉完全重复的，名字带 (CN) 或实测出口在中国的直接排除，再按测速挑最快的；每天凌晨 4 点把全部隧道节点分批实测一遍（HomeProxy 照常运行），组合变了才重启换上测得通且最快的。';
      tunWarn.style.display = '';
    } else tunWarn.style.display = 'none';
  }

  ad.rerender = render;
  search.addEventListener('input', () => { st.q = search.value.trim().toLowerCase(); st.lastL = st.lastR = -1; render(); });
  filter.addEventListener('change', () => { st.gf = filter.value; st.lastL = st.lastR = -1; render(); });
  btnAdd.addEventListener('click', () => { ad.add(smartPick(leftAll.map((n) => n.id)).ids); render(); });
  ST.renders.push({ root, fn: render });
  btnDel.addEventListener('click', () => { ad.remove(rightAll.map((n) => n.id)); render(); });
  btnClear.addEventListener('click', () => { ad.clear(); render(); });
  render();
  return root;
}

/* 自动测速：订阅组 + 手动节点 + 排除节点（沿用 hp_urltest_* 选项，由生成器稳定抽样） */
function poolAdapter(data, mirror) {
  const config = ST.config;
  const hashFn = ST.hashFn;
  const groups = data.groups;
  const knownIds = new Set(data.nodes.map((n) => n.id));
  const enabled = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
  const selectedGroups = new Set(listValue(config, 'config', 'hp_urltest_groups').filter((h) => groups.some((g) => g.hash === h)));
  const manualNodes = new Set(listValue(config, 'config', 'hp_urltest_manual_nodes').filter((id) => knownIds.has(id)));
  const excludedNodes = new Set(listValue(config, 'config', 'hp_urltest_excluded_nodes').filter((id) => knownIds.has(id)));
  const groupCounts = Object.create(null);
  for (const entry of listValue(config, 'config', 'hp_urltest_group_counts')) {
    const parts = String(entry).split('=');
    const count = parseInt(parts[1], 10);
    if (parts[0] && Number.isFinite(count) && count > 0) groupCounts[parts[0]] = count;
  }
  if (!enabled) {
    const legacy = Object.create(null);
    for (const id of listValue(config, 'config', 'main_urltest_nodes')) {
      const n = data.byId[id];
      if (!n) continue;
      if (n.group.hash) {
        selectedGroups.add(n.group.hash);
        legacy[n.group.hash] = (legacy[n.group.hash] || 0) + 1;
      } else manualNodes.add(id);
    }
    Object.keys(legacy).forEach((h) => { if (!groupCounts[h]) groupCounts[h] = legacy[h]; });
  }

  const setList = (option, values) => uci.set(config, 'config', option, values.length ? values : null);

  function stableSample(group, count) {
    const ranked = group.ids.map((id) => ({ id, rank: hashFn(group.hash + ':' + id) }))
      .sort((a, b) => a.rank.localeCompare(b.rank) || a.id.localeCompare(b.id));
    return ranked.slice(0, count).filter((x) => !excludedNodes.has(x.id)).map((x) => x.id);
  }

  function takeOf(g) {
    return Math.max(1, g.ids.length || 1);
  }

  function effective() {
    const groupNodes = new Set();
    for (const g of groups) {
      if (!selectedGroups.has(g.hash)) continue;
      stableSample(g, takeOf(g)).forEach((id) => groupNodes.add(id));
    }
    const merged = [];
    const seen = new Set();
    for (const id of manualNodes) {
      if (knownIds.has(id) && !excludedNodes.has(id) && !seen.has(id)) { merged.push(id); seen.add(id); }
    }
    for (const id of groupNodes) if (!seen.has(id)) { merged.push(id); seen.add(id); }
    return { groupNodes, merged };
  }

  function persist(enableSelector) {
    const already = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
    if (enableSelector !== false || already || selectedGroups.size || manualNodes.size || excludedNodes.size)
      uci.set(config, 'config', 'hp_urltest_selector_enabled', '1');
    setList('hp_urltest_groups', Array.from(selectedGroups));
    setList('hp_urltest_manual_nodes', Array.from(manualNodes));
    setList('hp_urltest_excluded_nodes', Array.from(excludedNodes));
    setList('hp_urltest_group_counts', groups.map((g) => g.hash + '=999999'));
    syncMirror();
  }

  /* 原来的“URLTest 节点”列表是必填项；把当前实际选中的节点同步进去，保存时才不会报“不能为空”。生成器会用自己算出的列表覆盖它。 */
  function syncMirror() {
    if (!mirror) return;
    try {
      writeList(mirror.inst, mirror.box, effective().merged, (id) => (data.byId[id] ? data.byId[id].label : id));
    } catch (e) {
      console.error('[homeproxy-ui] 同步原 URLTest 节点列表失败', e);
    }
  }

  const ad = {
    pool: true,
    order: false,
    usage: '主节点 · 自动测速组（main-out）',
    usageNote: '所有没被分流规则单独指定的流量都走这里',
    title: '自动测速 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或取消（手动导入的节点在「手动添加」组）；左栏点击节点加入，右栏点击节点移除；Shift+点击连选。结果进入实际生成的 main-out 测速组。',
    foot: '修改后用页面底部“保存并应用”提交。订阅抽样按订阅组与节点 ID 的稳定哈希排序，订阅更新后尽量保持原有抽样成员。',
    groups: () => groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: () => effective().merged,
    add(ids) {
      ids.forEach((id) => { manualNodes.add(id); excludedNodes.delete(id); });
      persist();
    },
    remove(ids) {
      const gn = effective().groupNodes;
      ids.forEach((id) => {
        manualNodes.delete(id);
        if (gn.has(id)) excludedNodes.add(id);
      });
      persist();
    },
    groupState(g) {
      const merged = new Set(effective().merged);
      const n = g.ids.filter((id) => merged.has(id)).length;
      const on = g.hash ? selectedGroups.has(g.hash) : (g.ids.length > 0 && n === g.ids.length);
      return { on, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      if (!g.hash) {
        const all = g.ids.length > 0 && g.ids.every((id) => manualNodes.has(id) && !excludedNodes.has(id));
        g.ids.forEach((id) => { if (all) manualNodes.delete(id); else { manualNodes.add(id); excludedNodes.delete(id); } });
      } else if (selectedGroups.has(g.hash)) {
        selectedGroups.delete(g.hash);
      } else {
        selectedGroups.add(g.hash);
        g.ids.forEach((id) => excludedNodes.delete(id));
      }
      persist();
    },
    takeInput: null,
    clear() {
      selectedGroups.clear();
      manualNodes.clear();
      excludedNodes.clear();
      persist();
    },
    moveUp() { },
    syncMirror,
    stats() {
      const e = effective();
      const manualOnly = Array.from(manualNodes).filter((id) => !e.groupNodes.has(id) && knownIds.has(id) && !excludedNodes.has(id)).length;
      return '实际参与测速：' + e.merged.length + ' 个　｜　订阅组抽样：' + e.groupNodes.size + ' 个　｜　单独节点：' + manualOnly + ' 个';
    }
  };
  return ad;
}

/* 故障转移 / 负载均衡 / 路由节点里的节点列表：直接读写原来的列表控件 */
function listAdapter(data, inst, box, kind, ctx) {
  ctx = ctx || {};
  /* HP_OVPN_BAK_SAVE：测速组备用节点直接读写 uci（hp_ovpn_gN_bak），表单保存时原控件不再写（client.js 里 write/remove 已置空），
     这样表单重画、切换开关后已选的不会丢 */
  const direct = (kind === 'backup' && ctx.name);
  let state = (direct ? toArr(uci.get(ST.config, 'config', ctx.name)) : toArr(inst.getValue())).filter((v) => v != null && v !== '');
  const cur = () => state;
  const commit = (arr) => {
    state = arr;
    if (direct) uci.set(ST.config, 'config', ctx.name, arr.length ? arr.slice() : null);
    try { writeList(inst, box, arr, (id) => (data.byId[id] ? data.byId[id].label : id)); } catch (e) { if (!direct) throw e; }
  };
  const ad = {
    pool: false,
    order: true,
    usage: ctx.usage || '',
    usageNote: ctx.note || '',
    title: KIND_NAME[kind] + '节点 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或移除；左栏点击节点加入，右栏点击节点移除；Shift+点击连选；▲ 上移' +
      (kind === 'fallback' ? '（故障转移按从上到下的顺序尝试）。' : '。'),
    foot: '修改后用页面底部“保存并应用”提交。',
    groups: () => data.groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: cur,
    add(ids) {
      const a = cur();
      const s = new Set(a);
      ids.forEach((id) => { if (!s.has(id)) { a.push(id); s.add(id); } });
      commit(a);
    },
    remove(ids) {
      const d = new Set(ids);
      commit(cur().filter((id) => !d.has(id)));
    },
    groupState(g) {
      const s = new Set(cur());
      const n = g.ids.filter((id) => s.has(id)).length;
      const selKeys = new Set(cur().map((id) => (data.byId[id] || {}).key));
      const want = g.ids.filter((id) => { const x = data.byId[id]; return x && !hpIsCn(x) && !s.has(id) && !selKeys.has(x.key); }).length;
      return { on: n > 0 && want === 0, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      const s = new Set(cur());
      if (g.ids.length && g.ids.every((id) => s.has(id))) ad.remove(g.ids); else ad.add(g.ids);
    },
    takeInput: null,
    clear() { commit([]); },
    moveUp(id) {
      const a = cur();
      const i = a.indexOf(id);
      if (i > 0) { const t = a[i - 1]; a[i - 1] = a[i]; a[i] = t; commit(a); }
    },
    stats() { return '已选 ' + cur().length + ' 个节点（共 ' + data.nodes.length + ' 个）'; }
  };
  return ad;
}

function kindOf(name, cv) {
  if (/^hp_ovpn_g[1-3]_bak$/.test(name || '')) return 'backup';
  let m = /(urltest|fallback|balancer)_nodes$/.exec(name || '');
  if (m) return m[1];
  const t = cv.querySelector('.cbi-value-title');
  const text = t ? (t.textContent || '') : '';
  if (/URLTest|自动测速/i.test(text)) return 'urltest';
  if (/Fallback|故障转移/i.test(text)) return 'fallback';
  return 'balancer';
}

/* HP_PICK_USAGE：醒目标出这个选择器是给谁用的（主节点 / 哪条分流规则 / 哪个测速组的备用） */
const HP_RULE_SRC = { openai: 'OpenAI', gemini: 'Gemini', claude: 'Claude', ai: 'AI', youtube: 'YouTube', netflix: 'Netflix', google: 'Google', github: 'GitHub',
  telegram: 'Telegram', twitter: 'Twitter / X', x: 'X', tiktok: 'TikTok', spotify: 'Spotify', disney: 'Disney+', microsoft: 'Microsoft', apple: 'Apple', steam: 'Steam' };
function usageOf(cv, name, kind) {
  const KN = { urltest: '自动测速组', fallback: '故障转移组', balancer: '负载均衡组', backup: '备用节点' };
  let m = /^hp_ovpn_g([1-3])_bak$/.exec(name || '');
  if (m) {
    const gn = uci.get(ST.config, 'config', 'hp_ovpn_g' + m[1] + '_name') || [ '家宽', '视频', '双跳' ][+m[1] - 1];
    return { usage: 'OpenVPN 测速组 ' + m[1] + '「' + gn + '」的备用节点', note: '分流规则选了「OpenVPN 自动测速组-' + gn + '」时：这里和本组一起测速选快的 → 两组都判死才退回主节点' };
  }
  if (/^main_/.test(name || '')) return { usage: '主节点 · ' + (KN[kind] || ''), note: '所有没被分流规则单独指定的流量都走这里' };
  const id = String(cv.id || '');
  m = /^cbi-[^-]+-(.+)-(urltest|fallback|balancer)_nodes$/.exec(id);
  const sid = m ? m[1] : '';
  const sec = sid ? uci.get(ST.config, sid) : null;
  if (sec && sec['.type'] === 'app_rule') {
    const src = String(sec.source || '');
    const nm = src === 'custom' ? (String(sec.custom_service_name || '').trim() || '自定义') : (HP_RULE_SRC[src] || src || sid);
    return { usage: '分流规则「' + nm + '」· ' + (KN[kind] || ''), note: '只有命中这条规则的流量走这里' };
  }
  if (sec && sec['.type'] === 'routing_node')
    return { usage: '路由节点「' + (sec.label || sid) + '」· ' + (KN[kind] || ''), note: '' };
  return { usage: (sid ? '「' + sid + '」· ' : '') + (KN[kind] || ''), note: '' };
}

function enhance(cv, data) {
  if (cv.getAttribute('data-hp-picker')) return false;
  const box = cv.querySelector('.cbi-dynlist') || cv.querySelector('.cbi-dropdown');
  if (!box) return false;
  const inst = dom.findClassInstance(box);
  if (!inst || typeof inst.getValue !== 'function' || typeof inst.setValue !== 'function')
    throw new Error('找不到节点列表控件实例');
  cv.setAttribute('data-hp-picker', '1');
  const name = cv.getAttribute('data-name') || '';
  const kind = kindOf(name, cv);
  const u = usageOf(cv, name, kind);
  const ui = buildUI(data, listAdapter(data, inst, box, kind, { name, usage: u.usage, note: u.note }));
  box.style.setProperty('display', 'none', 'important');
  box.parentNode.insertBefore(ui, box.nextSibling);
  return true;
}

function mainNodeValue() {
  const scopes = [ ST.root, document ];
  for (const scope of scopes) {
    if (!scope || !scope.querySelector) continue;
    const cv = scope.querySelector('.cbi-value[data-name="main_node"]') || scope.querySelector('[id*="cbi-homeproxy-config-main_node"]');
    if (!cv) continue;
    const sel = cv.querySelector('select');
    if (sel) return sel.value;
    const dd = cv.querySelector('.cbi-dropdown');
    if (dd) {
      const inst = dom.findClassInstance(dd);
      if (inst && typeof inst.getValue === 'function') {
        const v = inst.getValue();
        return Array.isArray(v) ? v[0] : v;
      }
    }
    const hid = cv.querySelector('input[type="hidden"]');
    if (hid) return hid.value;
  }
  return null;
}

function syncPool() {
  if (!ST.pool) return;
  const v = mainNodeValue();
  ST.pool.style.display = (v == null || v === 'urltest') ? '' : 'none';
}

function showErr(cv, e) {
  cv.setAttribute('data-hp-picker', 'err');
  console.error('[homeproxy-ui] 节点选择器', e);
  const msg = el('div', 'hp-us-err', '节点选择器出错：' + (e && e.message ? e.message : e) + '（已保留原控件）');
  cv.insertBefore(msg, cv.firstChild);
}

function scan() {
  if (typeof ST.hashFn !== 'function') return;
  try {
    buildPool(ST.root && ST.root.isConnected ? ST.root : document);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器（重建）', e);
  }
  const found = new Set();
  [ ST.root, document ].forEach((scope) => {
    if (scope && scope.querySelectorAll) scope.querySelectorAll('.cbi-value').forEach((cv) => found.add(cv));
  });
  let data = null;
  found.forEach((cv) => {
    if (cv.getAttribute('data-hp-picker')) return;
    const name = cv.getAttribute('data-name') || '';
    if (name === 'main_urltest_nodes') return;
    let ok = LIST_OPT_RE.test(name);
    if (!ok && !name) {
      const t = cv.querySelector('.cbi-value-title');
      ok = !!t && TITLE_RE.test(t.textContent || '');
    }
    if (!ok || !cv.querySelector('.cbi-dynlist, .cbi-dropdown')) return;
    try {
      if (!data) data = loadData();
      enhance(cv, data);
    } catch (e) {
      showErr(cv, e);
    }
  });
  syncPool();
}

function scheduleScan() {
  if (ST.timer) return;
  ST.timer = setTimeout(() => { ST.timer = null; scan(); }, 150);
}

function buildPool(root) {
  /* HP_POOL_REBUILD: 保存/应用后 LuCI 会重画整张表单，原始“URLTest 节点”行会重新出现；
     只要还有未接管的原始行就重建卡片选择器（之前只在首次 attach 时建一次，要刷新页面才恢复）。 */
  const rawRow = (() => {
    const l = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') || root.querySelector('[data-name="main_urltest_nodes"]') || root.querySelector('[id*="main_urltest_nodes"]');
    return l ? (l.closest('.cbi-value') || l.parentElement) : null;
  })();
  if (!rawRow || rawRow.getAttribute('data-hp-picker')) return;
  if (ST.pool && ST.pool.isConnected) ST.pool.remove();
  root.querySelectorAll('.hp-urltest-selector').forEach((n) => n.remove());
  const oldList = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') ||
    root.querySelector('[data-name="main_urltest_nodes"]') ||
    root.querySelector('[id*="main_urltest_nodes"]');
  if (!oldList) return;
  const oldRow = oldList.closest('.cbi-value') || oldList.parentElement;
  oldRow.setAttribute('data-hp-picker', 'pool');
  const data = loadData();
  let mirror = null;
  const oldBox = oldRow.querySelector('.cbi-dynlist');
  if (oldBox) {
    const oldInst = dom.findClassInstance(oldBox);
    if (oldInst && typeof oldInst.setValue === 'function') mirror = { inst: oldInst, box: oldBox };
  }
  const ad = poolAdapter(data, mirror);
  const ui = buildUI(data, ad);
  if (ad.syncMirror) ad.syncMirror();
  oldRow.style.setProperty('display', 'none', 'important');
  ST.pool = ui;
  if (oldRow.parentNode) oldRow.parentNode.insertBefore(ui, oldRow);
  else root.appendChild(ui);
}

function attach(root, config, map, proxyNodes, hashFn) {
  if (!root || typeof hashFn !== 'function') return;
  ST.config = config || 'homeproxy';
  ST.hashFn = hashFn;
  ST.proxyNodes = proxyNodes || {};
  ST.root = root;
  injectCss();
  hpLoadHealth();
  try {
    buildPool(root);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器', e);
    try { const r = root.querySelector('[data-name="main_urltest_nodes"]'); if (r) showErr(r, e); } catch (e2) { }
  }
  scan();
  if (!ST.started) {
    ST.started = true;
    if (window.MutationObserver)
      new MutationObserver(scheduleScan).observe(document.body, { childList: true, subtree: true });
    document.addEventListener('widget-change', syncPool, true);
    document.addEventListener('change', syncPool, true);
  }
}

return baseclass.extend({ attach, fixNodeLabels });
__HP_PAYLOAD_HOMEPROXY_URLTEST_SELECTOR_JS__
  cat > "$WORK/homeproxy-node-extras.js" <<'__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__'
'use strict';
'require baseclass';
'require form';
'require fs';
'require uci';
'require ui';
'require dom';
'require rpc';

/* HP_IMPORT_SUB_FIX_V1 HP_IMPORT_SUB_FIX_V2: import share links / subscription update robustness */
const hpCallUciCommit = rpc.declare({ object: 'uci', method: 'commit', params: [ 'config' ], reject: true });
let hpCurrentMap = null;
const HP_NOTICE_KEY = 'hp-node-notice';

function hpErrText(err) {
  if (!err) return '未知错误';
  if (typeof err === 'string') return err;
  return err.message || String(err);
}

/* Persist pending UI edits (e.g. a just-typed subscription URL) and commit them, because the
   background updater only reads the committed /etc/config/homeproxy. Only the options of the
   subscription section are parsed: map.save() would parse and re-render every node grid, which
   froze the browser for tens of seconds with a few hundred nodes. */
function hpParseSubscriptionOptions() {
  const map = hpCurrentMap;
  if (!map || !Array.isArray(map.children)) return Promise.resolve();
  const sec = map.children.filter((c) => c && c.section === 'subscription')[0];
  if (!sec || !Array.isArray(sec.children)) return Promise.resolve();
  const tasks = [];
  for (const opt of sec.children) {
    if (!opt || opt.subsection || opt instanceof form.Button || typeof opt.parse !== 'function') continue;
    try { tasks.push(Promise.resolve(opt.parse('subscription'))); } catch (e) { tasks.push(Promise.reject(e)); }
  }
  return Promise.all(tasks);
}

/* HP_UCI_CHUNK_V1: LuCI 把同一帧里的 RPC 合并成一个 POST 发给 uhttpd 的 /ubus，uhttpd 对单个 POST 有 64KB
   上限（超过直接断开连接 → ERR_CONNECTION_RESET / 「No related RPC reply」）。「移除全部订阅的节点」
   「删除选中」一次几百个 uci delete 正好超过。这里接管 uci.save()：
   - 大批量删除整个节点：交给路由器本地一次 uci batch 删除并提交（几百个也只要一两秒）；
   - 其余 RPC 分批发送，每批不超过 24KB / 40 个，一批完成再发下一批；
   - 重发时「节点已不存在」不算失败，避免半途失败后再也保存不了。 */
const HP_BATCH_BYTES = 24000, HP_BATCH_MAX = 40, HP_SERVER_RM_MIN = 20;
const HP_RM_SCRIPT = '/etc/homeproxy/scripts/start_subscription_update.sh';

function hpRunBatches(jobs) {
  const out = new Array(jobs.length);
  let i = 0;
  const next = () => {
    if (i >= jobs.length) return Promise.resolve(out);
    const start = i;
    let bytes = 0;
    while (i < jobs.length && i - start < HP_BATCH_MAX && (i === start || bytes + jobs[i].size <= HP_BATCH_BYTES)) {
      bytes += jobs[i].size;
      i++;
    }
    return Promise.all(jobs.slice(start, i).map((j, k) => j.run().then((r) => { out[start + k] = r; }))).then(next);
  };
  return next();
}

function hpNotFound(err) {
  return /ubus code 4\b|Resource not found|Not found/i.test(hpErrText(err));
}

/* 整节删除的 node 节点 ≥ 20 个时，交给路由器本地删除并提交；脚本不支持（旧版）时返回 false，走 RPC 分批。 */
function hpServerRemoveNodes(self, conf) {
  const st = self.state;
  const d = st.deletes[conf], v = st.values[conf] || {}, n = st.creates[conf] || {};
  if (!d) return Promise.resolve(false);
  const sids = Object.keys(d).filter((sid) => d[sid] === true && !n[sid] && v[sid] && v[sid]['.type'] === 'node' && /^[A-Za-z0-9_]+$/.test(sid));
  if (sids.length < HP_SERVER_RM_MIN) return Promise.resolve(false);
  const parts = [];
  for (let i = 0; i < sids.length; i += 200) parts.push(sids.slice(i, i + 200)); /* rpcd file exec 最多 254 个参数 */
  let ok = true;
  return parts.reduce((p, part) => p.then(() => {
    if (!ok) return;
    return L.resolveDefault(fs.exec(HP_RM_SCRIPT, [ '--remove-nodes' ].concat(part)), null).then((res) => {
      if (!res || res.code !== 0 || !/^removed \d+/.test(String(res.stdout || ''))) { ok = false; return; }
      for (const sid of part) { delete d[sid]; delete v[sid]; }
    });
  }), Promise.resolve()).then(() => {
    if (!Object.keys(d).length) delete st.deletes[conf];
    return ok;
  });
}

function hpChunkedSave() {
  const self = this, st = this.state;
  return hpServerRemoveNodes(self, 'homeproxy').then(() => {
    const jobs = [], snew = [], pkgs = {};
    const sz = (o) => 140 + JSON.stringify(o).length;
    for (const conf in st.deletes) {
      for (const sid in st.deletes[conf]) {
        const o = st.deletes[conf][sid];
        const opts = (o === true) ? null : Object.keys(o);
        jobs.push({ size: sz([ conf, sid, opts ]), run: () => self.callDelete(conf, sid, opts).catch((e) => hpNotFound(e) ? null : Promise.reject(e)) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.creates) {
      for (const sid in st.creates[conf]) {
        const sec = st.creates[conf][sid];
        const p = { type: null, name: null, values: {} };
        for (const k in sec) {
          if (k == '.type') p.type = sec[k];
          else if (k == '.create') p.name = sec[k];
          else if (k.charAt(0) != '.') p.values[k] = sec[k];
        }
        snew.push([ sec, jobs.length ]);
        jobs.push({ size: sz(p), run: () => self.callAdd(conf, p.type, p.name, p.values) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.changes) {
      for (const sid in st.changes[conf]) {
        const vals = st.changes[conf][sid];
        jobs.push({ size: sz([ conf, sid, vals ]), run: () => self.callSet(conf, sid, vals) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.reorder) pkgs[conf] = true;
    /* 本地删除已提交、页面上没有别的待保存修改时也要重新载入，让节点列表与路由器一致 */
    if (!Object.keys(pkgs).length && self.loaded && self.loaded.homeproxy) pkgs.homeproxy = true;
    return hpRunBatches(jobs).then((res) => {
      for (const [ sec, idx ] of snew) sec['.name'] = res[idx];
      return self.reorderSections();
    }).then(() => {
      const list = Object.keys(pkgs);
      self.unload(list);
      return self.load(list);
    });
  });
}

if (!uci.__hpChunkedSave) {
  uci.__hpChunkedSave = true;
  uci.save = hpChunkedSave;
}

/* HP_COMMIT_LIGHT_V1: 「只更新此订阅」前的保存/提交。
   原来固定走 uci.save() + uci.commit：uci.save() 结束时会把整个 homeproxy 配置（几百个节点时近 1MB）
   重新 uci get 一遍，还会和同一帧里的其它请求（读日志等）合并成一个批量 RPC，路由器回不出合法的
   JSON 数组时 LuCI 只报「No related RPC reply」。现在：
   - 页面和会话里都没有待保存的修改 → 不保存、不提交，直接去更新；
   - 只有选项修改/删除 → 只发这几个 set/delete，不重新载入整个配置；
   - 新建节点（导入分享链接）等其它情况才用 uci.save()；
   - 每一步网络类失败自动重试一次，错误里写清楚是哪一步。 */
const hpCallUciChanges = rpc.declare({ object: 'uci', method: 'changes', params: [ 'config' ], expect: { '': {} } });

function hpPendingKinds(conf) {
  const st = uci.state || {};
  const has = (k) => !!(st[k] && st[k][conf] && Object.keys(st[k][conf]).length);
  return { creates: has('creates'), changes: has('changes'), deletes: has('deletes'), reorder: has('reorder') };
}

function hpRetryable(err) {
  return /No related RPC reply|timed out|timeout|XHR|HTTP error|aborted|Failed to fetch|NetworkError/i.test(hpErrText(err));
}

function hpStep(name, fn) {
  const run = (left) => Promise.resolve().then(fn).catch((err) => {
    if (left > 0 && hpRetryable(err))
      return new Promise((r) => setTimeout(r, 1500)).then(() => run(left - 1));
    const e = new Error(name + '：' + hpErrText(err));
    e.hpStep = name;
    throw e;
  });
  return run(1);
}

/* 只发选项级 set/delete，然后把结果并入本地缓存，省掉 uci.save() 的整份重新载入。 */
function hpLightSave(conf) {
  const st = uci.state;
  const c = Object.assign({}, st.changes[conf] || {});
  const d = Object.assign({}, st.deletes[conf] || {});
  const tasks = [];
  for (const sid in d)
    tasks.push(d[sid] === true ? uci.callDelete(conf, sid, null) : uci.callDelete(conf, sid, Object.keys(d[sid])));
  for (const sid in c)
    tasks.push(uci.callSet(conf, sid, c[sid]));
  return Promise.all(tasks).then(() => {
    const v = st.values[conf] || {};
    for (const sid in d) {
      if (d[sid] === true) delete v[sid];
      else if (v[sid]) for (const o in d[sid]) delete v[sid][o];
    }
    for (const sid in c) {
      if (!v[sid]) continue;
      for (const o in c[sid]) {
        if (c[sid][o] == null) delete v[sid][o];
        else v[sid][o] = c[sid][o];
      }
    }
    if (st.changes[conf]) for (const sid in c) delete st.changes[conf][sid];
    if (st.deletes[conf]) for (const sid in d) delete st.deletes[conf][sid];
  });
}

function hpCommitConfig() {
  const conf = 'homeproxy';
  let local = false;
  return hpParseSubscriptionOptions().catch((err) => {
    throw new Error('页面上有字段未通过校验（比如订阅地址格式不对），请先修正：' + hpErrText(err));
  }).then(() => {
    const k = hpPendingKinds(conf);
    local = k.creates || k.changes || k.deletes || k.reorder;
    if (!local) return null;
    if (k.creates || k.reorder || k.deletes) return hpStep('保存修改', () => uci.save());
    return hpStep('保存修改', () => hpLightSave(conf));
  }).then(() => L.resolveDefault(hpCallUciChanges(conf), null)).then((res) => {
    /* 会话里确认没有未提交的修改：不提交（查询失败/回复异常时照常提交） */
    const pending = res && res.changes;
    if (!local && Array.isArray(pending) && !pending.length) return null;
    return hpStep('提交配置', () => hpCallUciCommit(conf));
  }).catch((err) => {
    if (err && /未通过校验/.test(err.message || '')) throw err;
    console.error('[homeproxy-ui] commit', err);
    throw new Error('写入配置失败：' + hpErrText(err));
  }).then(() => L.resolveDefault(fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh'), null)).then(() => {
    try { return Promise.resolve(ui.changes.init()).catch(() => null); } catch (e) { return null; }
  });
}

/* Toasts pinned to the bottom-right of the viewport: visible wherever the page is scrolled. */
function hpToastBox() {
  let box = document.getElementById('hp-toast-box');
  if (!box) {
    box = E('div', { id: 'hp-toast-box', style: 'position:fixed;right:18px;bottom:18px;z-index:30000;display:flex;flex-direction:column;align-items:flex-end;gap:8px;max-width:min(480px,calc(100vw - 36px));max-height:70vh;overflow:auto;pointer-events:none' });
    document.body.appendChild(box);
  }
  /* Stay above the sticky 保存/应用/复位 bar so it remains clickable. */
  const bar = document.querySelector('.cbi-page-actions');
  if (bar) {
    const r = bar.getBoundingClientRect();
    const fixed = /fixed|sticky/.test(getComputedStyle(bar).position) && r.top < window.innerHeight && r.bottom > 0;
    box.style.bottom = (fixed ? Math.max(18, Math.round(window.innerHeight - r.top) + 10) : 18) + 'px';
  }
  return box;
}

const HP_TOAST_COLORS = { info: '#1a73e8', done: '#1e8e3e', error: '#d93025' };

function hpNotify(content, kind, timeout) {
  const text = (content && content.textContent != null) ? content.textContent : String(content == null ? '' : content);
  if (!kind) kind = /失败|错误|超时|无法/.test(text) ? 'error' : 'info';
  const body = E('div', { style: 'flex:1;min-width:0;white-space:pre-wrap;word-break:break-word' }, [ content ]);
  const toast = E('div', { class: 'hp-toast', style: 'pointer-events:auto;display:flex;gap:10px;align-items:flex-start;padding:10px 12px;border-radius:12px;box-shadow:0 8px 28px rgba(0,40,90,.28);background:rgba(255,255,255,.98);color:#0b2545;font-size:13px;line-height:1.55;font-weight:600;border-left:5px solid ' + HP_TOAST_COLORS[kind] });
  const close = E('button', { type: 'button', title: '关闭', style: 'flex:none;border:0;background:transparent;font-size:18px;line-height:1;cursor:pointer;color:#5f6b7a;padding:0 2px', click: () => toast.remove() }, '×');
  toast.appendChild(body);
  toast.appendChild(close);
  hpToastBox().appendChild(toast);
  if (timeout === undefined) timeout = kind === 'error' ? 0 : 12000;
  let timer = timeout ? setTimeout(() => toast.remove(), timeout) : null;
  return {
    toast,
    update(newContent, newKind, newTimeout) {
      body.textContent = '';
      body.appendChild(typeof newContent === 'string' ? document.createTextNode(newContent) : newContent);
      if (newKind) toast.style.borderLeftColor = HP_TOAST_COLORS[newKind] || HP_TOAST_COLORS.info;
      if (timer) { clearTimeout(timer); timer = null; }
      if (newTimeout) timer = setTimeout(() => toast.remove(), newTimeout);
    }
  };
}

/* Status line directly under the button that was clicked. */
function hpInline(btn) {
  if (!btn || !btn.closest) return null;
  const field = btn.closest('.cbi-value-field') || btn.parentNode;
  if (!field) return null;
  let line = field.querySelector('.hp-inline-status');
  if (!line) {
    line = E('div', { class: 'hp-inline-status', style: 'margin-top:6px;font-size:13px;font-weight:700;white-space:pre-wrap;word-break:break-word' });
    field.appendChild(line);
  }
  return line;
}

/* Turn updater log lines into short Chinese explanations. */
function hpHumanize(line) {
  line = String(line || '').replace(/^.*\[SUBSCRIBE\]\s*/, '').trim();
  if (!line) return '';
  let m = line.match(/^(.*?)Failed to fetch resources from (\S+):\s+(.*)$/);
  if (m) m = [ m[0], m[2], m[3], m[1] ];
  if (m) {
    let host = m[1];
    try { host = new URL(m[1]).hostname; } catch (e) { }
    const d = m[2];
    let why = '连接失败';
    if (/exit status 4\b/.test(d)) why = '直连不通（网络/DNS 被阻断或超时）';
    else if (/exit status 5\b/.test(d)) why = 'SSL 证书校验失败';
    else if (/exit status 8\b/.test(d)) why = '服务器返回错误（地址失效或需要 token）';
    else if (/exit status 6\b/.test(d)) why = '需要认证';
    if (/127\.0\.0\.1:5330|over proxy 127\.0\.0\.1/.test(d)) why += '；走本地代理也失败（HomeProxy 未运行或代理节点不可用）';
    return (m[3] || '') + '拉取失败 ' + host + '：' + why;
  }
  if ((m = line.match(/^Successfully fetched (\d+) nodes of total (\d+) from (\S+?)\.?$/))) {
    let host = m[3];
    try { host = new URL(m[3]).hostname; } catch (e) { }
    return '已获取 ' + host + '：' + m[1] + ' 个节点（原始 ' + m[2] + ' 条）';
  }
  if ((m = line.match(/^(\d+) nodes added, (\d+) removed, (\d+) modified/))) return '新增 ' + m[1] + '，删除 ' + m[2] + '，修改 ' + m[3];
  if (/no valid node found/i.test(line)) return '没有拿到可用节点，原有节点已保留';
  if (/^Update failed; no valid subscription node was fetched/.test(line)) return '没有拿到可用节点，原有节点已保留，HomeProxy 未重启';
  if (/^Successfully updated subscriptions/.test(line)) return '订阅更新完成';
  if (/restart deferred/.test(line)) return '节点已保存；队列里的订阅全部更新完后统一重启一次 HomeProxy（只断一次网，配置没变就不重启）';
  if (/^Restarting service once/.test(line)) return '正在统一重启 HomeProxy（全部订阅只重启这一次）…';
  if (/^HomeProxy restarted after subscription updates/.test(line)) return 'HomeProxy 已统一重启';
  if (/^Restarting service/.test(line)) return '正在重启 HomeProxy…';
  if (/do not affect the running configuration/.test(line)) return '订阅变化没有影响正在使用的配置，HomeProxy 未重启（没有断网）';
  if ((m = line.match(/^Main proxy fetch failed .*retrying/))) return '经主代理拉取失败，1.5 秒后重试…';
  if (/^Subscription fetched through existing main proxy/.test(line)) return '订阅已通过现有主代理组拉取';
  if ((m = line.match(/^Direct fetch failed .*retrying/))) return '直连失败，1.5 秒后重试…';
  if ((m = line.match(/^Direct retry failed .*local mixed proxy/))) return '直连重试失败，改走本地代理…';
  if ((m = line.match(/^Adding node: (.*)\.$/))) return '新增节点：' + m[1];
  if ((m = line.match(/^Removing node: (.*)\.$/))) return '移除节点：' + m[1];
  if ((m = line.match(/^Skipping duplicate endpoint.*: (.*)\.$/))) return '跳过重复节点：' + m[1];
  if ((m = line.match(/^Skipping blacklist node: (.*)\.$/))) return '按关键词过滤：' + m[1];
  if ((m = line.match(/^Skipping endpoint already owned by another subscription: (.*?)\.?$/))) return '与其他订阅重复，跳过：' + m[1];
  return line;
}

function hpHumanizeAll(text) {
  return String(text || '').split('\n').map(hpHumanize).filter(Boolean)
    .filter((v, i, a) => a.indexOf(v) === i).join('\n');
}

function hpSetInline(line, text, kind) {
  if (!line) return;
  line.textContent = text;
  line.style.color = HP_TOAST_COLORS[kind] || HP_TOAST_COLORS.info;
}

function hpQueueNotice(text) {
  try { sessionStorage.setItem(HP_NOTICE_KEY, text); } catch (e) { }
}

function hpShowQueuedNotice() {
  let text = null;
  try { text = sessionStorage.getItem(HP_NOTICE_KEY); sessionStorage.removeItem(HP_NOTICE_KEY); } catch (e) { }
  if (text)
    hpNotify(text, /失败|无法解析/.test(text) ? 'error' : 'done', 20000);
}

/* Split pasted text into share links: one per line, several per line separated by
   whitespace, or a base64-encoded subscription blob. Raw spaces inside a #label are kept. */
function hpSplitLinks(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '').trim();
  if (!raw) return [];
  const scheme = /[a-z][a-z0-9+.-]*:\/\//i;
  let lines = raw.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
  if (!lines.some((l) => scheme.test(l))) {
    try {
      let b = raw.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
      while (b.length % 4) b += '=';
      const bin = atob(b);
      const decoded = new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
      if (scheme.test(decoded))
        lines = decoded.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
    } catch (e) { }
  }
  const out = [];
  for (const line of lines)
    for (const part of line.split(/\s+(?=[a-z][a-z0-9+.-]*:\/\/)/i))
      if (part.trim()) out.push(part.trim());
  return out.filter((v, i, a) => a.indexOf(v) === i);
}

/* A literal '%' or broken escape in the #label made decodeURIComponent() throw and
   silently abort the whole import in the original handler. */
function hpSanitizeLink(link) {
  const i = link.indexOf('#');
  if (i < 0) return link;
  const frag = link.slice(i + 1);
  try { decodeURIComponent(frag); return link; } catch (e) { }
  return link.slice(0, i + 1) + encodeURIComponent(frag);
}

function hpNodeKey(c) {
  /* HP_DUP_ALIAS_V1：别名/名称算进键，同域名不同项目不算重复、不跳过 */
  return [ c.label || '', c.type, c.address, c.port, c.uuid || c.password || '', c.ws_path || c.http_path || c.grpc_servicename || '',
    c.ws_host || c.httpupgrade_host || '', c.tls_sni || '', c.masque_link || '' ].map((v) => Array.isArray(v) ? v.join(',') : (v == null ? '' : String(v))).join('|');
}

function installLinkImport(ss, config, features, parseShareLink, md5) {
  ss.handleLinkImport = function() {
    const textarea = new ui.Textarea('', { rows: 10, placeholder: 'vless://…  vmess://…  ss://…  trojan://…  hysteria2://…（每行一条，也可粘贴 base64 订阅内容）' });
    const status = E('div', { class: 'hp-import-status', style: 'margin:.6em 0;white-space:pre-wrap;font-weight:600' });
    const setStatus = (text, bad) => {
      status.textContent = text || '';
      status.style.color = bad ? '#d93025' : '';
    };
    let busy = false;

    const doImport = () => {
      if (busy) return;
      const links = hpSplitLinks(textarea.getValue());
      if (!links.length) {
        setStatus('没有输入内容。', true);
        return;
      }
      busy = true;
      setStatus('正在解析 ' + links.length + ' 条链接…');
      const allowInsecure = uci.get(config, 'subscription', 'allow_insecure');
      const packetEncoding = uci.get(config, 'subscription', 'packet_encoding');
      const existingKeys = new Set();
      uci.sections(config, 'node', (n) => existingKeys.add(hpNodeKey(n)));
      let added = 0, duplicate = 0;
      const failed = [];

      links.forEach((link, idx) => {
        let cfg = null;
        try {
          cfg = parseShareLink(hpSanitizeLink(link), features);
        } catch (e) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：' + hpErrText(e));
          return;
        }
        if (!cfg) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：不支持的协议或格式');
          return;
        }
        if (!cfg.label) cfg.label = (cfg.address || 'node') + ':' + (cfg.port || '');
        if (cfg.tls === '1' && allowInsecure === '1') cfg.tls_insecure = '1';
        if ([ 'vless', 'vmess' ].includes(cfg.type)) cfg.packet_encoding = packetEncoding;
        const key = hpNodeKey(cfg);
        if (existingKeys.has(key)) { duplicate++; return; }
        /* Same label used to overwrite an existing node (md5(label) collision): suffix it instead. */
        const base = cfg.label;
        let n = 2, sid = md5(cfg.label);
        while (uci.get(config, sid)) {
          cfg.label = base + ' (' + (n++) + ')';
          sid = md5(cfg.label);
        }
        sid = uci.add(config, 'node', sid);
        Object.keys(cfg).forEach((k) => {
          if (cfg[k] != null && cfg[k] !== '') uci.set(config, sid, k, cfg[k]);
        });
        existingKeys.add(key);
        added++;
      });

      const summary = '新增 ' + added + ' 个节点' + (duplicate ? '，跳过重复 ' + duplicate + ' 个' : '') +
        (failed.length ? '，无法解析 ' + failed.length + ' 条' : '') + '（共 ' + links.length + ' 条）。';
      const failText = failed.length ? '\n' + failed.slice(0, 8).join('\n') + (failed.length > 8 ? '\n…' : '') : '';
      if (!added) {
        busy = false;
        setStatus((duplicate && !failed.length ? '这些节点都已存在，没有新增。' : '没有可导入的节点：') + summary + failText, !duplicate || failed.length);
        return;
      }
      setStatus(summary + '\n正在保存到路由器…');
      return hpCommitConfig(false).then(() => {
        setStatus(summary + '\n已保存，正在刷新页面…');
        hpQueueNotice('导入分享链接：' + summary + failText);
        location.reload();
      }).catch((err) => {
        busy = false;
        console.error('[homeproxy-ui] import', err);
        setStatus('导入失败：' + hpErrText(err) + '\n' + summary + failText, true);
      });
    };

    ui.showModal(_('Import share links'), [
      E('p', _('Support Hysteria, Shadowsocks, Trojan, v2rayN (VMess), and XTLS (VLESS) online configuration delivery standard.')),
      textarea.render(),
      status,
      E('div', { class: 'right' }, [
        E('button', { class: 'btn', click: ui.hideModal }, [ _('Cancel') ]), ' ',
        E('button', { class: 'btn cbi-button-action', click: ui.createHandlerFn(this, doImport) }, [ _('Import') ])
      ])
    ]);
  };
}

function hpReadLastLogLine(skip) {
  return L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    const lines = String(log || '').trim().split('\n').slice(skip || 0).filter((l) => l.indexOf('[SUBSCRIBE]') >= 0);
    return lines.length ? lines[lines.length - 1].replace(/^.*\[SUBSCRIBE\]\s*/, '') : '';
  });
}

const HP_ACTIVE_NOTES = {};

/* Returns true (and flashes the existing toast) when this job is already running. */
function hpAlreadyRunning(title) {
  const n = HP_ACTIVE_NOTES[title];
  if (!n || !n.toast.toast.isConnected) return false;
  const el = n.toast.toast;
  el.animate && el.animate([ { transform: 'scale(1)' }, { transform: 'scale(1.04)' }, { transform: 'scale(1)' } ], { duration: 350 });
  if (!el.parentNode) hpToastBox().appendChild(el);
  return true;
}

function hpReloadButton() {
  return E('button', { type: 'button', class: 'btn cbi-button cbi-button-apply', style: 'margin-top:6px', click: () => location.reload() }, '刷新页面查看新节点');
}

function hpProgressNote(title, anchor) {
  const toast = hpNotify(title + '：正在保存并提交…', 'info', 0);
  const inline = hpInline(anchor);
  hpSetInline(inline, '正在保存并提交…', 'info');
  const t0 = Date.now();
  const note = { skip: 0, toast };
  HP_ACTIVE_NOTES[title] = note;
  if (anchor && anchor.classList) anchor.classList.add('spinning');
  note.ready = L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    note.skip = String(log || '').trim().split('\n').length;
  });
  return Object.assign(note, {
    log: () => hpReadLastLogLine(note.skip),
    info: (text) => {
      toast.update(title + '：' + text, 'info');
      hpSetInline(inline, text, 'info');
    },
    set: (state, extra) => {
      const sec = Math.round((Date.now() - t0) / 1000);
      const t = state + '（已用 ' + sec + ' 秒）' + (extra ? ' — ' + hpHumanize(extra) : '');
      toast.update(title + '：' + t, 'info');
      hpSetInline(inline, t, 'info');
    },
    done: (text, kind, offerReload) => {
      kind = kind || (/失败|超时/.test(text) ? 'error' : 'done');
      text = hpHumanizeAll(text);
      if (HP_ACTIVE_NOTES[title] === note) delete HP_ACTIVE_NOTES[title];
      if (anchor && anchor.classList) anchor.classList.remove('spinning');
      if (offerReload) {
        toast.update(E('div', {}, [ E('div', {}, title + '：' + text), hpReloadButton() ]), kind, 0);
        if (inline) { hpSetInline(inline, text, kind); inline.appendChild(E('div', {}, hpReloadButton())); }
      } else {
        toast.update(title + '：' + text, kind, kind === 'error' ? 0 : 15000);
        hpSetInline(inline, text, kind);
      }
    }
  });
}

function addSubscriptionControls(section, subinfo) {
  window.__hpSubInfo = (subinfo || []).map((i) => ({ hash: i.hash, title: i.title }));
  for (const info of subinfo) {
    const update = section.taboption('subscription', form.Button, '_update_sub_' + info.hash,
      '更新订阅：' + info.title);
    update.inputstyle = 'apply';
    update.inputtitle = function() {
      let count = 0;
      uci.sections('homeproxy', 'node', (node) => {
        if (node.grouphash === info.hash) count++;
      });
      return '只更新此订阅（当前 ' + count + ' 个节点）';
    };
    update.onclick = function(ev) {
      const anchor = (ev && (ev.currentTarget || ev.target)) || document.activeElement;
      if (hpAlreadyRunning('订阅「' + info.title + '」')) return;
      const note = hpProgressNote('订阅「' + info.title + '」', anchor);
      return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate(info.hash, note)).then((res) => {
        if (res.code !== 0) {
          note.done('启动失败：' + (res.stderr || res.stdout || '未知错误'), 'error');
          return;
        }
        watchUpdate(info.hash, info.title, note);
      }).catch((err) => {
        note.done('启动失败：' + hpErrText(err), 'error');
      });
    };

    const week = section.taboption('subscription', form.MultiValue, 'sub_week_' + info.hash,
      '「' + info.title + '」更新星期',
      '点选更新日期；一个都不选 = 每天。只有填写下面的「几点」才会自动更新。');
    week.value('1', '周一');
    week.value('2', '周二');
    week.value('3', '周三');
    week.value('4', '周四');
    week.value('5', '周五');
    week.value('6', '周六');
    week.value('0', '周日');
    week.rmempty = true;
    week.depends('auto_update', '1');
    /* 界面由独立星期按钮接管，不再使用原生 MultiValue 下拉重绘 */
    week.modalonly = false;

    const hours = section.taboption('subscription', form.Value, 'sub_hours_' + info.hash,
      '「' + info.title + '」更新时间（几点）',
      '填 0-23 的整点，多个用英文逗号隔开，例如 3 或 3,15；留空 = 此订阅不自动更新。');
    hours.placeholder = '留空 = 不自动更新';
    hours.rmempty = true;
    hours.depends('auto_update', '1');
    hours.validate = function(_section_id, value) {
      if (!value) return true;
      if (!/^\d{1,2}(\s*,\s*\d{1,2})*$/.test(value.trim()))
        return '请填 0-23 的整点，多个用英文逗号隔开';
      for (const hour of value.split(',')) {
        const n = parseInt(hour.trim(), 10);
        if (n < 0 || n > 23) return '小时必须在 0-23 之间';
      }
      return true;
    };
  }
}

/* HP_START_RECOVER_V1：「启动更新」请求超时 / 被浏览器中断（路由器忙时常见）时，后台往往已经排上队。
   先查后台状态：排队中 / 更新中，或刚刚（这次点击之后）已经出了结果 → 当作启动成功，接着显示进度；
   查不到这次的任务 → 自动再发一次启动（脚本不会重复排队）；再失败才显示「启动失败」。 */
function hpStartUpdate(hash, note) {
  const START = '/etc/homeproxy/scripts/start_subscription_update.sh';
  const t0 = Date.now();
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const check = (left) => fs.exec_direct('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash, 'age' ]).then((res) => {
    const lines = String(res.stdout || '').trim().split('\n');
    const st = lines[0] || '';
    const am = lines.map((l) => l.match(/^@age (\d+)$/)).filter(Boolean)[0];
    const age = am ? +am[1] : Infinity;
    const since = Math.ceil((Date.now() - t0) / 1000) + 5;
    if (st === 'queued' || st === 'running') return true;
    if ((st === 'done' || st === 'error') && age <= since) return true;
    if (left > 0) return wait(3000).then(() => check(left - 1));
    return false;
  }, () => (left > 0) ? wait(3000).then(() => check(left - 1)) : false);
  return fs.exec_direct(START, [ hash ]).catch((err) => {
    if (!hpRetryable(err)) throw err;
    if (note) note.info('启动请求没有及时回应（路由器较忙），正在查看后台是否已经开始…');
    return check(2).then((ok) => {
      if (ok) return { code: 0, stdout: 'queued', recovered: true };
      if (note) note.info('后台还没收到任务，正在重新发送启动请求…');
      return fs.exec_direct(START, [ hash ]).catch((err2) => {
        if (!hpRetryable(err2)) throw err2;
        return check(3).then((ok2) => {
          if (ok2) return { code: 0, stdout: 'queued', recovered: true };
          throw new Error(hpErrText(err2) + '（已重试 1 次；请稍后再点一次，已经排队的任务不会重复）');
        });
      });
    });
  });
}

function waitForUpdate(hash, note) {
  return new Promise((resolve, reject) => {
    let attempts = 0;
    const poll = () => fs.exec_direct('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const state = output.split('\n')[0] || '';
      if (state === 'running' || state === 'queued' || state === 'idle') {
        if (note) note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 900) return setTimeout(poll, 2000);
        return reject(new Error('订阅更新状态等待超时（后台任务可能仍在运行）'));
      }
      if (state === 'done') return resolve(output);
      if (state === 'busy') return reject(new Error('另一个订阅正在更新'));
      if (state === 'error') return reject(new Error(output.split('\n').slice(1).join(' ')));
      if (attempts++ >= 900) return reject(new Error('订阅更新状态等待超时'));
      setTimeout(poll, 2000);
    }).catch((err) => {
      /* 单次读取失败（rpcd 繁忙/连接被断）不终止等待 */
      if (attempts++ < 900) return setTimeout(poll, 3000);
      reject(err);
    });
    setTimeout(poll, 1200);
  });
}

function startAllUpdate() {
  if (hpAlreadyRunning('更新全部订阅')) return Promise.resolve();
  const note = hpProgressNote('更新全部订阅', document.activeElement);
  return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate('all', note)).then((res) => {
    if (res.code !== 0) throw new Error(res.stderr || res.stdout || '无法启动后台更新');
    return waitForUpdate('all', note);
  }).then((out) => {
    const summary = String(out || '').split('\n').slice(1).filter(Boolean).join('\n');
    if (note && /restart deferred/.test(String(out || ''))) { hpFollowRestart(note, out); return out; }
    if (note) note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
    return out;
  }, (err) => {
    if (note) note.done('失败：' + hpErrText(err));
    throw err;
  });
}

/* HP_DEFER_RESTART: one clear result line from the updater log ("成功：获取…新增…删除…修改…"). */
function hpResultLine(raw) {
  const t = String(raw || '');
  let fetched = 0, total = 0, any = false;
  t.replace(/Successfully fetched (\d+) nodes of total (\d+)/g, (_m, a, b) => { fetched += +a; total += +b; any = true; return ''; });
  const c = t.match(/(\d+) nodes added, (\d+) removed(?:, (\d+) modified)?/);
  if (!c) return '✅ 更新成功';
  return '✅ 更新成功：' + (any ? '获取 ' + fetched + ' 个节点（原始 ' + total + ' 条），' : '') +
    '新增 ' + c[1] + '，删除 ' + c[2] + '，修改 ' + (c[3] || 0);
}

/* After a queued subscription finishes: show its result at once, then follow the single batch restart. */
function hpFollowRestart(note, raw) {
  let n = 0;
  const res = hpResultLine(raw);
  const poll = () => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ 'restart' ]).then((r) => {
    const lines = String(r.stdout || '').trim().split('\n');
    const st = lines.shift() || '';
    const msg = lines.join(' ');
    if (st === 'queued' || st === 'running') {
      note.info(res + '\n' + (st === 'queued' ? '⏳ 节点已保存，等队列里其余订阅完成后统一重启一次（没断网）' : '🔄 ' + (msg || '正在统一重启 HomeProxy…')));
      if (n++ < 600) return setTimeout(poll, 3000);
      return note.done(res + '\n统一重启状态等待超时；后台仍会继续。');
    }
    note.done(res + '\n' + (msg || '已应用'), 'done', true);
  }).catch(() => { if (n++ < 600) setTimeout(poll, 4000); else note.done(res + '\n读取统一重启状态失败'); });
  poll();
}

function watchUpdate(hash, title, note) {
  let attempts = 0;
  note = note || hpProgressNote('订阅「' + title + '」');
  const poll = () => {
    fs.exec_direct('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const lines = output.split('\n');
      const state = lines.shift() || '';
      if (state === 'running' || state === 'idle' || state === 'queued') {
        note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 450) setTimeout(poll, 2000);
        else note.done('状态等待超时；后台任务可能仍在运行。');
        return;
      }
      if (state === 'done') {
        if (/restart deferred/.test(output)) return hpFollowRestart(note, output);
        if (/nodes added/.test(output)) return note.done(hpResultLine(output) + '\n节点没有变化，HomeProxy 未重启（没有断网）', 'done', false);
        const summary = lines.filter(Boolean).map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => !/^Skipping /.test(l)).slice(-4).join('\n');
        note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
      } else if (state === 'error') {
        note.done('❌ 更新失败（原有节点已保留，HomeProxy 未重启）：' + lines.map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => l && !/^Skipping /.test(l)).slice(-3).join('\n'), 'error');
      } else if (state === 'busy') {
        note.done('另一个订阅正在更新，请稍后再试。', 'error');
      } else if (attempts++ < 180) {
        setTimeout(poll, 2000);
      } else {
        note.done('订阅更新状态等待超时；后台任务可能仍在运行。', 'error');
      }
    }).catch((err) => {
      if (attempts++ < 180) setTimeout(poll, 2000);
      else note.done('读取订阅更新状态失败：' + err, 'error');
    });
  };
  setTimeout(poll, 1200);
}

function attachWeekPickers(root) {
  const DAY_OPTS = [
    { v: '1', t: '周一' }, { v: '2', t: '周二' }, { v: '3', t: '周三' },
    { v: '4', t: '周四' }, { v: '5', t: '周五' }, { v: '6', t: '周六' }, { v: '0', t: '周日' }
  ];
  const toList = (v) => {
    if (Array.isArray(v)) return v.map(String).filter(Boolean);
    if (v == null || v === '') return [];
    return String(v).split(/[\s,]+/).filter(Boolean);
  };

  /*
   * 星期选择：不再调用 MultiValue/下拉的 setValue（会触发整控件重绘卡死）。
   * 只维护隐藏 input[name=...] 列表 + uci 缓存；保存时表单照常序列化这些 hidden。
   * 「每天（清空）」= 不写任何星期值（与原定时解析一致）。
   */
  const holders = new Set();
  root.querySelectorAll('.cbi-value[data-name^="sub_week_"]').forEach((cv) => holders.add(cv));
  root.querySelectorAll('[id*="sub_week_"]').forEach((item) => {
    const box = item.matches('.cbi-dropdown, select') ? item : (item.querySelector('.cbi-dropdown, select'));
    if (box) holders.add(box.closest('.cbi-value') || box.parentNode);
  });

  holders.forEach((cv) => {
    if (!cv || cv.dataset.hpWeekPicker === '1') return;
    const name = cv.getAttribute('data-name') || '';
    if (!name.startsWith('sub_week_')) {
      const guess = (cv.querySelector('[name*="sub_week_"]') || {}).name || '';
      if (!guess.includes('sub_week_')) return;
    }
    const optName = name.startsWith('sub_week_') ? name :
      ((cv.querySelector('[name*="sub_week_"]') || {}).name || '').replace(/\[\]$/, '');
    if (!optName) return;

    cv.dataset.hpWeekPicker = '1';

    /* 读出现有值：优先 UCI，其次控件实例，再次已有 hidden */
    let initial = [];
    try {
      const sid = cv.getAttribute('data-section-id') || 'subscription';
      initial = toList(uci.get('homeproxy', sid, optName));
    } catch (e) { }
    if (!initial.length) {
      const box = cv.querySelector('.cbi-dropdown');
      if (box) {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') initial = toList(inst.getValue());
        } catch (e) { }
      }
    }
    if (!initial.length) {
      initial = Array.from(cv.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]'))
        .map((i) => i.value).filter(Boolean);
    }

    const field = cv.querySelector('.cbi-value-field') || cv;
    /* 彻底隐藏原 MultiValue / 下拉 / 多选，避免任何重绘路径 */
    field.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((el) => {
      el.style.setProperty('display', 'none', 'important');
      el.setAttribute('aria-hidden', 'true');
    });

    /* 独立隐藏域容器：表单提交只认这些 input */
    let hidWrap = field.querySelector('.hp-week-hiddens');
    if (!hidWrap) {
      hidWrap = document.createElement('div');
      hidWrap.className = 'hp-week-hiddens';
      hidWrap.style.display = 'none';
      field.appendChild(hidWrap);
    }

    const state = new Set(initial);
    const chips = [];

    const writeHiddens = () => {
      hidWrap.replaceChildren();
      /* 清掉字段里其它同名 hidden，避免重复 */
      field.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]').forEach((n) => {
        if (!hidWrap.contains(n)) n.remove();
      });
      const ordered = DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      ordered.forEach((v) => {
        const inp = document.createElement('input');
        inp.type = 'hidden';
        inp.name = optName;
        inp.value = v;
        hidWrap.appendChild(inp);
      });
      try {
        const sid = cv.getAttribute('data-section-id') || 'subscription';
        uci.set('homeproxy', sid, optName, ordered.length ? ordered : null);
      } catch (e) { }
    };

    const syncChips = () => {
      chips.forEach((c) => c.el.classList.toggle('on', state.has(c.v)));
    };

    const picker = document.createElement('div');
    picker.className = 'hp-week-picker';
    DAY_OPTS.forEach((o) => {
      const chip = document.createElement('button');
      chip.type = 'button';
      chip.className = 'hp-week-chip';
      chip.textContent = o.t;
      chip.addEventListener('click', (ev) => {
        ev.preventDefault();
        ev.stopPropagation();
        if (state.has(o.v)) state.delete(o.v); else state.add(o.v);
        writeHiddens();
        syncChips();
      });
      picker.appendChild(chip);
      chips.push({ v: o.v, el: chip });
    });
    const all = document.createElement('button');
    all.type = 'button';
    all.className = 'hp-week-chip all';
    all.textContent = '每天（清空）';
    all.addEventListener('click', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      state.clear();
      writeHiddens();
      syncChips();
    });
    picker.appendChild(all);

    /* 插在字段最前，不碰原控件实例 */
    field.insertBefore(picker, field.firstChild);
    writeHiddens();
    syncChips();
    const hookValue = () => {
      const val = () => DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      cv.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((box) => {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') inst.getValue = val;
        } catch (e) { }
      });
    };
    hookValue();
  });
}

/* HP_SUB_NODE_DELETE_V1：批量选择条改成可重挂（节点表格是切标签时才渲染的，原来只在 attach 时试一次、
 * 那时一行都没有就永远不出现）；另外把「订阅已删除的孤儿节点」单独分成一个范围，方便一键清掉。 */
function attachBatchSelector(root, config, map) {
  /* HP_SUB_NODE_DELETE_V1.1：只认 node 类型的行。订阅设置那一节的行同样带 data-section-id，
   * 不过滤的话操作条会被塞进订阅标签里，节点这边只剩勾选框、看不到删除按钮（实机已证实）。 */
  const nodeIds = new Set();
  try { uci.sections(config, 'node', (sec) => nodeIds.add(sec['.name'])); } catch (e) { }
  const rows = Array.from(root.querySelectorAll('tr[data-section-id]')).filter((r) => nodeIds.has(r.getAttribute('data-section-id')));
  if (!rows.length) return;
  if (rows.every((r) => r.querySelector('.hp-node-checkbox-cell'))) return;
  const oldBar = root.querySelector('.hp-node-batchbar');
  if (oldBar) oldBar.remove();
  const css = document.createElement('style');
  css.textContent = `.hp-node-batchbar{display:flex;flex-wrap:wrap;gap:7px;align-items:center;margin:8px 0 12px}.hp-node-batchbar button{cursor:pointer}.hp-node-batchbar .hp-count{font-weight:800;margin-left:auto}.hp-node-check{width:16px;height:16px;cursor:pointer}.hp-node-checkbox-cell{width:32px;text-align:center}.hp-grp-hide{display:none !important}.hp-node-scope{min-width:220px;max-width:100%}`;
  root.appendChild(css);
  const bar = document.createElement('div');
  bar.className = 'hp-node-batchbar';
  const count = document.createElement('span');
  count.className = 'hp-count';
  function button(label, action, style) {
    const el = document.createElement('button');
    el.type = 'button';
    el.className = 'cbi-button ' + (style || '');
    el.textContent = label;
    el.addEventListener('click', action);
    bar.appendChild(el);
    return el;
  }
  const boxes = new Map();
  let lastIndex = -1;
  let scope = '';
  const subs = Array.isArray(window.__hpSubInfo) ? window.__hpSubInfo : [];
  const known = new Set(subs.map((i) => i.hash));
  const groupOf = (id) => {
    let g = '';
    try { g = uci.get(config, id, 'grouphash') || ''; } catch (e) { }
    if (g && known.has(g)) return g;
    return g ? '_orphan' : '_manual';
  };
  const inScope = (id) => scope === '' || groupOf(id) === scope;
  const scopeSel = document.createElement('select');
  scopeSel.className = 'hp-node-scope';
  const addOpt = (value, text) => { const o = document.createElement('option'); o.value = value; o.textContent = text; scopeSel.appendChild(o); };
  const gcount = Object.create(null);
  rows.forEach((row) => { const g = groupOf(row.getAttribute('data-section-id')); gcount[g] = (gcount[g] || 0) + 1; });
  addOpt('', '范围：全部节点（' + rows.length + '）');
  addOpt('_manual', '范围：手动添加（' + (gcount._manual || 0) + '）');
  if (gcount._orphan) addOpt('_orphan', '范围：孤儿节点（订阅已删除）（' + gcount._orphan + '）');
  subs.forEach((i) => addOpt(i.hash, '范围：订阅 ' + i.title + '（' + (gcount[i.hash] || 0) + '）'));
  bar.appendChild(scopeSel);
  function applyScope() {
    rows.forEach((row) => {
      const hide = !inScope(row.getAttribute('data-section-id'));
      row.classList.toggle('hp-grp-hide', hide);
      if (hide) row.style.setProperty('display', 'none', 'important'); else row.style.removeProperty('display');
    });
    updateCount();
  }
  scopeSel.addEventListener('change', () => { scope = scopeSel.value; applyScope(); });
  function updateCount() {
    const n = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).length;
    count.textContent = '已选 ' + n + ' 个节点（当前范围）';
  }
  const tables = new Set();
  rows.forEach((row, index) => {
    const id = row.getAttribute('data-section-id');
    if (!id || boxes.has(id)) return;
    const cell = document.createElement('td');
    cell.className = 'hp-node-checkbox-cell';
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.className = 'hp-node-check';
    box.setAttribute('aria-label', '选择节点 ' + id);
    box.addEventListener('click', (event) => {
      if (event.shiftKey && lastIndex >= 0) {
        const start = Math.min(lastIndex, index), end = Math.max(lastIndex, index);
        for (let i = start; i <= end; i++) {
          const item = boxes.get(rows[i].getAttribute('data-section-id'));
          if (item) item.checked = box.checked;
        }
      }
      lastIndex = index;
      updateCount();
    });
    cell.appendChild(box);
    row.insertBefore(cell, row.firstChild);
    boxes.set(id, box);
    const table = row.closest('table');
    if (table) tables.add(table);
  });
  for (const table of tables) {
    const header = table.querySelector('thead tr');
    if (header && !header.querySelector('.hp-node-checkbox-cell')) {
      const th = document.createElement('th');
      th.className = 'hp-node-checkbox-cell';
      header.insertBefore(th, header.firstChild);
    }
  }
  button('全选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = true; }); updateCount(); });
  button('反选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = !box.checked; }); updateCount(); });
  button('清空', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = false; }); updateCount(); });
  button('删除选中', () => {
    const ids = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).map(([id]) => id);
    if (!ids.length || !confirm('确定删除选中的 ' + ids.length + ' 个节点？')) return;
    for (const id of ids) uci.remove(config, id);
    map.save(null, true).then(() => ui.changes.apply(true)).catch((err) => {
      hpNotify(E('p', '批量删除失败：' + err));
    });
  }, 'cbi-button-reset');
  bar.appendChild(count);
  updateCount();
  const firstTable = rows[0].closest('table');
  const section = (firstTable && firstTable.closest('.cbi-section')) || (firstTable && firstTable.parentNode) || root;
  section.insertBefore(bar, firstTable || section.firstChild);
}

function attach(root, config, map) {
  if (!root) return;
  if (map) hpCurrentMap = map;
  hpShowQueuedNotice();
  if (map && !map._hpSubscriptionSchedulerWrapped) {
    const originalSave = map.save;
    map.save = function(cb, silent) {
      return originalSave.call(this, cb, silent).then((result) =>
        fs.exec_direct('/etc/homeproxy/scripts/update_subscription_schedule.sh').then(() => result));
    };
    map._hpSubscriptionSchedulerWrapped = true;
  }
  /* m.render() 已完成后挂接一次即可；移除重复的 600ms/2s 全表扫描。 */
  attachWeekPickers(root);
  if (!window.__hpWeekWatch && window.MutationObserver) {
    window.__hpWeekWatch = true;
    let busy = false;
    const run = () => {
      if (busy) return;
      const rows = document.querySelectorAll('.cbi-value[data-name^="sub_week_"]');
      if (!rows.length) return;
      busy = true;
      try {
        let need = false;
        rows.forEach((cv) => {
          if (!cv.querySelector('.hp-week-picker')) {
            if (cv.dataset.hpWeekPicker === '1') delete cv.dataset.hpWeekPicker;
            need = true;
          } else {
            cv.querySelectorAll('.cbi-dropdown, select[multiple]').forEach((el) => {
              if (el.style.display !== 'none') el.style.setProperty('display', 'none', 'important');
            });
          }
        });
        if (need) attachWeekPickers(document);
      } catch (e) {
        console.error('[homeproxy-ui] 星期选择', e);
      }
      busy = false;
    };
    let queued = false;
    new MutationObserver(() => { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; run(); }); }).observe(document.body, { childList: true, subtree: true });
  }
  attachBatchSelector(root, config, map);
  /* HP_SUB_NODE_DELETE_V1：节点表格随标签切换重新渲染，批量选择条要跟着补挂（和星期选择器同款做法） */
  if (!window.__hpBatchWatch && window.MutationObserver) {
    window.__hpBatchWatch = true;
    let bq = false;
    new MutationObserver(() => {
      if (bq) return;
      bq = true;
      requestAnimationFrame(() => { bq = false; try { attachBatchSelector(root, config, map); } catch (e) { } });
    }).observe(document.body, { childList: true, subtree: true });
  }
}

return baseclass.extend({ addSubscriptionControls, attach, startAllUpdate, installLinkImport });
__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__
  cat > "$WORK/generator-insert.txt" <<'__HP_PAYLOAD_GENERATOR_INSERT_TXT__'
const hp_selector_enabled = uci.get(uciconfig, ucimain, 'hp_urltest_selector_enabled') === '1';
if (hp_selector_enabled) {
  const hp_selected_groups = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_groups'));
  const hp_manual_nodes = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_manual_nodes'));
  const hp_excluded_nodes = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_excluded_nodes'));
  const hp_group_counts = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_group_counts'));
  const hp_group_set = {}, hp_excluded_set = {}, hp_candidates = {};
  for (let hash in hp_selected_groups)
    hp_group_set[hash] = true;
  for (let id in hp_excluded_nodes)
    hp_excluded_set[id] = true;
  uci.foreach(uciconfig, ucinode, (cfg) => {
    const hash = cfg.grouphash;
    if (!hash || !hp_group_set[hash] || isEmpty(cfg.type))
      return;
    if (!hp_candidates[hash])
      hp_candidates[hash] = [];
    push(hp_candidates[hash], { id: cfg['.name'], rank: md5(hash + ':' + cfg['.name']) });
  });
  const hp_effective_nodes = [], hp_seen_nodes = {};
  for (let id in hp_manual_nodes) {
    const cfg = uci.get_all(uciconfig, id) || {};
    if (!isEmpty(cfg.type) && !hp_excluded_set[id] && !hp_seen_nodes[id]) {
      push(hp_effective_nodes, id);
      hp_seen_nodes[id] = true;
    }
  }
  for (let hash in hp_selected_groups) {
    const take = 999999;
    const candidates = hp_candidates[hash] || [], ranked = [];
    for (let candidate in candidates) {
      let insert_at = length(ranked);
      for (let j = 0; j < length(ranked); j++) {
        if (candidate.rank < ranked[j].rank) {
          insert_at = j;
          break;
        }
      }
      push(ranked, candidate);
      for (let j = length(ranked) - 1; j > insert_at; j--)
        ranked[j] = ranked[j - 1];
      ranked[insert_at] = candidate;
    }
    let considered = 0;
    for (let candidate in ranked) {
      if (considered >= take)
        break;
      considered++;
      const id = candidate.id;
      if (hp_excluded_set[id] || hp_seen_nodes[id])
        continue;
      push(hp_effective_nodes, id);
      hp_seen_nodes[id] = true;
    }
  }
  main_urltest_nodes = hp_effective_nodes;
}
__HP_PAYLOAD_GENERATOR_INSERT_TXT__
  cat > "$WORK/update-target-insert.txt" <<'__HP_PAYLOAD_UPDATE_TARGET_INSERT_TXT__'
let update_target = '';
try {
  const target_fd = open(`${RUN_DIR}/subscription-update-target`, 'r');
  if (target_fd) {
    update_target = trim(target_fd.read('all'));
    target_fd.close();
  }
} catch (e) { }
let subscription_urls = [];
for (let url in all_subscription_urls) {
  if (!length(update_target) || md5(replace(url, /#.*$/, '')) === update_target)
    push(subscription_urls, url);
}
__HP_PAYLOAD_UPDATE_TARGET_INSERT_TXT__
  cat > "$WORK/update_subscription_one.sh" <<'__HP_PAYLOAD_UPDATE_SUBSCRIPTION_ONE_SH__'
#!/bin/sh
HASH="$1"
case "$HASH" in
  all) ;;
  * ) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;;
esac
RUN_DIR=/var/run/homeproxy
LOCK="$RUN_DIR/subscription-update.lock"
MARKER="$RUN_DIR/subscription-update-target"
STATUS="$RUN_DIR/subscription-update-$HASH.status"
OUT="$RUN_DIR/subscription-update-$HASH.log"
mkdir -p "$RUN_DIR"
if ! mkdir "$LOCK" 2>/dev/null; then
  printf 'busy\n另一个订阅更新任务正在运行。\n' > "$STATUS"
  exit 1
fi
cleanup() {
  rm -f "$MARKER"
  rmdir "$LOCK" 2>/dev/null
}
trap cleanup EXIT HUP INT TERM
printf 'running\n' > "$STATUS"
BEFORE_LINES=$(wc -l < "$RUN_DIR/homeproxy.log" 2>/dev/null || echo 0)
: > "$OUT"
if [ "$HASH" = all ]; then
  rm -f "$MARKER"
else
  printf '%s\n' "$HASH" > "$MARKER"
fi
# HP_UPDATE_WATCHDOG: a hung fetch/restart must not block the queue forever.
if command -v timeout >/dev/null 2>&1; then
  timeout -k 10 900 /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
else
  /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
fi
RC=$?
[ "$RC" != 124 ] && [ "$RC" != 137 ] || echo "FATAL ERROR: 订阅更新超过 15 分钟，已强制终止（多半是网络/DNS 卡住）。" >> "$OUT"
SUMMARY=$(tail -n +$((BEFORE_LINES + 1)) "$RUN_DIR/homeproxy.log" 2>/dev/null | grep -E 'Successfully fetched|No valid node found|Failed to fetch|Adding node:|Removing node:|Successfully updated|FATAL ERROR|Failed to update' | tail -n 12)
if [ "$RC" -eq 0 ] && ! printf '%s\n' "$SUMMARY" | grep -Eq 'FATAL ERROR|Failed to update subscriptions'; then
  {
    printf 'done\n'
    printf '%s\n' "$SUMMARY"
  } > "$STATUS"
else
  {
    printf 'error\n'
    printf '%s\n' "$SUMMARY"
    tail -n 12 "$OUT" 2>/dev/null
  } > "$STATUS"
fi
exit "$RC"
__HP_PAYLOAD_UPDATE_SUBSCRIPTION_ONE_SH__
  cat > "$WORK/start_subscription_update.sh" <<'__HP_PAYLOAD_START_SUBSCRIPTION_UPDATE_SH__'
#!/bin/sh
# HP_WORKER_LAUNCHER_V3
# HP_REMOVE_NODES_V1: 网页批量删节点时由这里一次 uci batch 删除并提交（几百个 RPC 会超过 uhttpd 64KB 上限）。
if [ "${1:-}" = "--remove-nodes" ]; then
  shift
  mkdir -p /var/run/homeproxy
  RL=/var/run/homeproxy/hp-remove-nodes.$$
  uci -q show homeproxy | sed -n "s/^homeproxy\.\([A-Za-z0-9_]*\)=node$/\1/p" > "$RL.all"
  : > "$RL.batch"
  rn=0
  for s in "$@"; do
    case "$s" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    grep -Fxq "$s" "$RL.all" || continue
    echo "delete homeproxy.$s" >> "$RL.batch"
    rn=$((rn + 1))
  done
  rrc=0
  if [ "$rn" -gt 0 ]; then
    uci batch < "$RL.batch" >/dev/null 2>&1 && uci commit homeproxy || rrc=1
  fi
  rm -f "$RL.all" "$RL.batch"
  [ "$rrc" = 0 ] || { echo remove-failed >&2; exit 1; }
  echo "removed $rn"
  exit 0
fi
HASH="${1:-}"
case "$HASH" in
  all) ;;
  *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || { echo invalid-subscription-hash >&2; exit 2; } ;;
esac
RUN_DIR=/var/run/homeproxy
QUEUE="$RUN_DIR/subscription-update.queue"
QLOCK="$RUN_DIR/subscription-update.queue.lock"
WLOCK="$RUN_DIR/subscription-update.worker.lock"
PIDF="$RUN_DIR/subscription-update.worker.pid"
ACTIVE="$RUN_DIR/subscription-update.active"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
STATUS="$RUN_DIR/subscription-update-$HASH.status"
mkdir -p "$RUN_DIR"

age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
# 队列锁：请求被浏览器/rpcd 中途掐断时锁会残留，超过 15 秒视为残留直接回收。
take_qlock() {
  i=0
  while ! mkdir "$QLOCK" 2>/dev/null; do
    if [ -d "$QLOCK" ] && [ "$(age_of "$QLOCK")" -ge 15 ]; then
      rmdir "$QLOCK" 2>/dev/null || true
      continue
    fi
    i=$((i + 1))
    [ "$i" -ge 10 ] && return 1
    sleep 1
  done
  return 0
}

if ! take_qlock; then
  printf 'error\n等待订阅队列锁超时，任务未入队，请重试。\n' > "$STATUS"
  echo queue-lock-timeout >&2
  exit 1
fi

CURRENT=$(sed -n '1p' "$STATUS" 2>/dev/null || true)
ACTIVE_HASH=$(cat "$ACTIVE" 2>/dev/null || true)
if [ "$CURRENT" = running ] && [ "$ACTIVE_HASH" = "$HASH" ] && worker_alive; then
  rmdir "$QLOCK" 2>/dev/null || true
  echo running
  exit 0
fi
if grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then
  # 已在队列里：不重复入队（防止连点产生重复任务）
  [ "$CURRENT" = queued ] || printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
else
  printf '%s\n' "$HASH" >> "$QUEUE"
  printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
fi
rmdir "$QLOCK" 2>/dev/null || true

if ! worker_alive; then
  [ -x "$WORKER" ] || {
    printf 'error\n后台 Worker 文件不存在或不可执行。\n' > "$STATUS"
    echo worker-missing >&2
    exit 1
  }
  if command -v setsid >/dev/null 2>&1; then
    setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
  else
    ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
  fi
fi
echo queued
exit 0
__HP_PAYLOAD_START_SUBSCRIPTION_UPDATE_SH__
  cat > "$WORK/subscription_update_status.sh" <<'__HP_PAYLOAD_SUBSCRIPTION_UPDATE_STATUS_SH__'
#!/bin/sh
# HP_STATUS_V3
HASH="$1"
case "$HASH" in all) ;; *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;; esac
RUN_DIR=/var/run/homeproxy
STATUS="$RUN_DIR/subscription-update-$HASH.status"
QUEUE="$RUN_DIR/subscription-update.queue"
PIDF="$RUN_DIR/subscription-update.worker.pid"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
if [ ! -f "$STATUS" ]; then
  if worker_alive && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then echo queued; else echo idle; fi
  exit 0
fi
S=$(sed -n '1p' "$STATUS")
if { [ "$S" = running ] || [ "$S" = queued ]; } && ! worker_alive && [ "$(age_of "$STATUS")" -ge 8 ]; then
  if [ "$S" = queued ] && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null && [ -x "$WORKER" ]; then
    # 排队任务没有 Worker 在跑（例如被系统结束），自动重新拉起
    if command -v setsid >/dev/null 2>&1; then
      setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
    else
      ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
    fi
  elif [ "$S" = running ]; then
    printf 'error\n后台更新进程已意外结束（可能被系统结束或重启了服务），请重试。\n' > "$STATUS"
  else
    printf 'error\n任务已不在队列中，请重新点击更新。\n' > "$STATUS"
  fi
fi
cat "$STATUS"
[ "${2:-}" = age ] && echo "@age $(age_of "$STATUS")"
exit 0
__HP_PAYLOAD_SUBSCRIPTION_UPDATE_STATUS_SH__
  cat > "$WORK/update_subscription_schedule.sh" <<'__HP_PAYLOAD_UPDATE_SUBSCRIPTION_SCHEDULE_SH__'
#!/bin/sh
# Each subscription uses its own weekdays/hours; the global switch enables all schedules.
# Read UCI lists with OpenWrt's list API, not `uci show` (which puts multiple URLs on one line).
. /lib/functions.sh
CRON=/etc/crontabs/root
TMP="/tmp/homeproxy-sub-cron.$$"
NEW="/tmp/homeproxy-sub-new.$$"
trap 'rm -f "$TMP" "$NEW"' EXIT HUP INT TERM
mkdir -p /etc/crontabs
[ -f "$CRON" ] || : > "$CRON"
config_load homeproxy || exit 1
: > "$NEW"
add_subscription_schedule() {
  local value="$1" base hash hours days valid h old_ifs
  [ -n "$value" ] || return 0
  base=${value%%#*}
  hash=$(printf '%s' "$base" | md5sum | awk '{print $1}')
  echo "$hash" | grep -Eq '^[0-9a-f]{32}$' || return 0
  config_get hours subscription "sub_hours_$hash"
  hours=$(printf '%s' "$hours" | tr -d ' ')
  [ -n "$hours" ] || return 0
  echo "$hours" | grep -Eq '^[0-9]+(,[0-9]+)*$' || return 0
  valid=1; old_ifs=$IFS; IFS=,
  for h in $hours; do
    [ "$h" -ge 0 ] 2>/dev/null && [ "$h" -le 23 ] 2>/dev/null || { valid=0; break; }
  done
  IFS=$old_ifs
  [ "$valid" = 1 ] || return 0
  config_get days subscription "sub_week_$hash"
  days=$(printf '%s' "$days" | tr ' ' ',' | sed 's/,,*/,/g; s/^,//; s/,$//')
  [ -n "$days" ] || days='0,1,2,3,4,5,6'
  echo "$days" | grep -Eq '^[0-6](,[0-6])*$' || return 0
  grep -Fq "#hp-sub-$hash" "$NEW" && return 0
  printf '0 %s * * %s [ "$(uci -q get homeproxy.subscription.auto_update)" = 1 ] && /etc/homeproxy/scripts/start_subscription_update.sh %s >/dev/null 2>&1 #hp-sub-%s\n' "$hours" "$days" "$hash" "$hash" >> "$NEW"
}
config_get_bool auto subscription auto_update 0
[ "$auto" = 1 ] && config_list_foreach subscription subscription_url add_subscription_schedule
grep -v '#hp-sub-' "$CRON" > "$TMP" || :
cat "$NEW" >> "$TMP"
if ! cmp -s "$CRON" "$TMP"; then
  cp "$TMP" "$CRON" || exit 1
  /etc/init.d/cron restart >/dev/null 2>&1 || true
fi
__HP_PAYLOAD_UPDATE_SUBSCRIPTION_SCHEDULE_SH__
  cat > "$WORK/ipv4-domain-ui-insert.txt" <<'__HP_PAYLOAD_IPV4_DOMAIN_UI_INSERT_TXT__'
/* HP ipv4-only domain list UI */
const extraDomainLists = [
  ['proxy_ipv4_domain_list', '代理_仅IPv4域名'],
  ['direct_ipv4_domain_list', '直连_仅IPv4域名']
];
for (const [type, title] of extraDomainLists) {
  ss.tab(type, title);
  so = ss.taboption(type, form.TextValue, '_' + type);
  so.rows = 10;
  so.monospace = true;
  so.datatype = 'hostname';
  so.load = function() {
    return L.resolveDefault(callReadDomainList(type)).then((res) => res.content || '', {});
  };
  so.write = function(_section_id, value) {
    return callWriteDomainList(type, value);
  };
  so.remove = function() {
    return callWriteDomainList(type, '');
  };
  so.validate = function(section_id, value) {
    if (section_id && value)
      for (const domain of value.split('\n'))
        if (domain && !stubValidator.apply('hostname', domain.trim()))
          return _('Expecting: %s').format(_('valid hostname'));
    return true;
  };
}
__HP_PAYLOAD_IPV4_DOMAIN_UI_INSERT_TXT__
  cat > "$WORK/ipv4-domain-generator-read.txt" <<'__HP_PAYLOAD_IPV4_DOMAIN_GENERATOR_READ_TXT__'

/* HP ipv4-only domain list load */
direct_ipv4_domain_list = trim(readfile(HP_DIR + '/resources/direct_ipv4_domain_list.txt') || '');
if (direct_ipv4_domain_list)
  direct_ipv4_domain_list = split(direct_ipv4_domain_list, /[\r\n]/);

proxy_ipv4_domain_list = trim(readfile(HP_DIR + '/resources/proxy_ipv4_domain_list.txt') || '');
if (proxy_ipv4_domain_list)
  proxy_ipv4_domain_list = split(proxy_ipv4_domain_list, /[\r\n]/);
__HP_PAYLOAD_IPV4_DOMAIN_GENERATOR_READ_TXT__
  cat > "$WORK/ipv4-domain-dns-insert.txt" <<'__HP_PAYLOAD_IPV4_DOMAIN_DNS_INSERT_TXT__'

  /* HP_PROXY_IPV4_DNS_V3 仅IPv4域名：必须在兜底 evaluate/respond 之前，否则 AAAA 先被回答、reject 轮不到。 */
  if (length(proxy_ipv4_domain_list)) {
    push(config.dns.rules, {
      rule_set: 'proxy-ipv4-domain',
      query_type: [28, 64, 65],
      action: 'reject'
    });
    push(config.dns.rules, {
      rule_set: 'proxy-ipv4-domain',
      action: 'route',
      server: 'main-dns',
    });
  }
  if (length(direct_ipv4_domain_list)) {
    push(config.dns.rules, {
      rule_set: 'direct-ipv4-domain',
      query_type: [28, 64, 65],
      action: 'reject'
    });
    push(config.dns.rules, {
      rule_set: 'direct-ipv4-domain',
      action: 'route',
      server: (routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns',
    });
  }
  /* HP_PROXY_IPV4_DNS_V3_END */
__HP_PAYLOAD_IPV4_DOMAIN_DNS_INSERT_TXT__
  cat > "$WORK/ipv4-domain-route-insert.txt" <<'__HP_PAYLOAD_IPV4_DOMAIN_ROUTE_INSERT_TXT__'

  /* HP_PROXY_IPV4_ROUTE_V3 四个域名列表：用户显式列入，优先于分流规则与 CF 直连。
     直连_仅IPv4/代理_仅IPv4/代理域名列表在此统一出口；直连域名列表由上游紧随其后
     （direct-domain → direct-out，同样在分流规则之前）。
     上游 proxy-domain 路由原本在分流规则之后且仅 bypass_mainland_china&&!bypass_china_ip
     时才生成，CF 直连会先抢走代理列表域名——迁移时删掉那块，这里提前生成。
     全部守 main_node：rule_set 定义在 main_node 块内，无主节点时引用未定义集会报错，
     且无主节点时 final 本就是 direct-out。 */
  if (!isEmpty(main_node) && length(direct_ipv4_domain_list))
    push(config.route.rules, {
      rule_set: 'direct-ipv4-domain',
      action: 'route',
      outbound: 'direct-out'
    });
  if (!isEmpty(main_node) && length(proxy_ipv4_domain_list))
    push(config.route.rules, {
      rule_set: 'proxy-ipv4-domain',
      action: 'route',
      outbound: main_out_tag
    });
  if (!isEmpty(main_node) && length(proxy_domain_list))
    push(config.route.rules, {
      rule_set: 'proxy-domain',
      action: 'route',
      outbound: main_out_tag
    });
  /* HP_PROXY_IPV4_ROUTE_V3_END */
__HP_PAYLOAD_IPV4_DOMAIN_ROUTE_INSERT_TXT__
  cat > "$WORK/ipv4-domain-rulesets-insert.txt" <<'__HP_PAYLOAD_IPV4_DOMAIN_RULESETS_INSERT_TXT__'

  /* HP ipv4-only route sets */
  if (length(proxy_ipv4_domain_list))
    push(config.route.rule_set, {
      type: 'inline',
      tag: 'proxy-ipv4-domain',
      rules: [ { domain_keyword: proxy_ipv4_domain_list } ]
    });

  if (length(direct_ipv4_domain_list))
    push(config.route.rule_set, {
      type: 'inline',
      tag: 'direct-ipv4-domain',
      rules: [ { domain_keyword: direct_ipv4_domain_list } ]
    });
__HP_PAYLOAD_IPV4_DOMAIN_RULESETS_INSERT_TXT__
  cat > "$WORK/hp-ruleset-generator.txt" <<'__HP_PAYLOAD_HP_RULESET_GENERATOR_TXT__'
		/* HP_RULESET_V2 merge-enhance: QuixoticHeart srs attached to an existing
		   rule (builtin AI/TikTok, custom video/ads) via hp_rs_url list, gated by
		   hp_rs_enabled=1. Same outbound/DNS handling as the host rule; no
		   separate app_rule entry. */
		if (cfg.hp_rs_enabled === '1') {
			let hp_rs_idx = 0;
			for (let hp_rs_url in normalizeList(cfg.hp_rs_url)) {
				if (isEmpty(hp_rs_url))
					continue;
				const hp_rs_tag = `${base_tag}-hp-rs-${hp_rs_idx++}`;
				push(domain_tags, hp_rs_tag);
				push(all_tags, hp_rs_tag);
				add_remote(hp_rs_tag, 'binary', hp_rs_url);
			}
		}
__HP_PAYLOAD_HP_RULESET_GENERATOR_TXT__
}

# Replace one literal occurrence in a file, without treating the anchor as a regexp.
replace_once() {
  file="$1"; old="$2"; new="$3"; tmp="$WORK/replace.$$"
  awk -v old="$old" -v new="$new" '
    {
      p = index($0, old);
      if (p) {
        print substr($0, 1, p - 1) new substr($0, p + length(old));
        count++;
      } else print;
    }
    END { if (count != 1) exit 41; }
  ' "$file" > "$tmp" || return 1
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# Replace every exact literal occurrence, and require an expected count.
replace_literal_count() {
  file="$1"; old="$2"; new="$3"; expected="$4"; tmp="$WORK/replace-count.$$"
  awk -v old="$old" -v new="$new" -v expected="$expected" '
    {
      rest=$0; out=""
      while ((p=index(rest, old)) > 0) {
        out = out substr(rest, 1, p - 1) new
        rest = substr(rest, p + length(old))
        count++
      }
      print out rest
    }
    END { if (count != expected) exit 45 }
  ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# Insert a text file immediately after one literal anchor; supports minified or multiline sources.
insert_after_file() {
  file="$1"; anchor="$2"; snippet="$3"; tmp="$WORK/insert.$$"
  awk -v anchor="$anchor" -v snippet="$snippet" '
    {
      p = index($0, anchor);
      if (p && !done) {
        print substr($0, 1, p + length(anchor) - 1);
        rest = substr($0, p + length(anchor));
        while ((getline line < snippet) > 0) print line;
        close(snippet);
        if (length(rest)) print rest;
        done = 1;
      } else print;
    }
    END { if (!done) exit 42; }
  ' "$file" > "$tmp" || return 1
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# Insert a payload file immediately before one exact literal anchor; works with minified single-line JS.
insert_before_file() {
  file="$1"; anchor="$2"; snippet="$3"; tmp="$WORK/insert-before.$$"
  awk -v anchor="$anchor" -v snippet="$snippet" '
    {
      p = index($0, anchor)
      if (p && !done) {
        prefix = substr($0, 1, p - 1)
        rest = substr($0, p)
        if (length(prefix)) print prefix
        while ((getline line < snippet) > 0) print line
        close(snippet)
        print rest
        done = 1
      } else print
    }
    END { if (!done) exit 47 }
  ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# HP_BLOCK_SYNC: upgrade an already-inserted marked block in place.
# hp_sync_block FILE START_MARK END_MARK SNIPPET [LEGACY_END_LINE]
# Replaces FILE's lines from the first line containing START_MARK through the next line containing
# END_MARK (or, for old blocks without an end marker, the next line exactly equal to LEGACY_END_LINE)
# with SNIPPET's own START_MARK..END_MARK lines. No change when already identical.
# Returns 0 = updated/identical, 1 = block not found / broken.
# HP_PROXY_IPV4_V3 迁移：删旧位置的仅IPv4 DNS 块（/* DNS end */ 前）、旧 proxy 路由块
# （分流规则之后）、HP_ROUTE_ORDER 挪位保险和已有的 v3 块，之后按 v3 位置重插（幂等）。
hp_ipv4_v3_migrate() {
  file="$1"; tmp="$WORK/ipv4-v3-migrate.$$"
  awk '
    state=="dns" {
      if ($0 ~ /HP_PROXY_IPV4_DNS_V3_END/) { state=""; next }
      if ($0 ~ /\/\* DNS end \*\//) { state=""; print; next }
      next
    }
    state=="route" {
      if ($0 ~ /HP_PROXY_IPV4_ROUTE_V3_END/) { state=""; next }
      if (oldroute && $0 ~ /\}\);/) { state=""; oldroute=0 }
      next
    }
    state=="order" {
      if ($0 ~ /if \(config\.route && config\.route\.final/) { state=""; print; next }
      next
    }
    state=="lateproxy" {
      if ($0 ~ /\}\);/) state=""
      next
    }
    /the proxy domain list wins over the China rule sets/ { state="lateproxy"; next }
    /HP ipv4-only DNS rules/ || /HP_PROXY_IPV4_DNS_V3 / { state="dns"; next }
    /HP ipv4-only proxy route/ { state="route"; oldroute=1; next }
    /HP_PROXY_IPV4_ROUTE_V3 / { state="route"; oldroute=0; next }
    state=="v2" { if ($0 ~ /^  }/) { state=""; print } next }
    /HP ipv4-only route rules v2/ { state="v2"; next }
    /HP_ROUTE_ORDER/ { state="order"; next }
    { print }
  ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"; rm -f "$tmp"
}

# 四个域名列表读取后统一清洗：去首尾空格、删空行。空字符串进 domain_keyword
# 可能匹配一切，带空格的域名则永远匹配不上。幂等：已有清洗行则跳过。
hp_list_filter() {
  file="$1"; var="$2"; tmp="$WORK/list-filter.$$"
  grep -Fq "$var = filter(map($var" "$file" && return 0
  awk -v var="$var" '
    { print }
    !done && index($0, var " = split(" var ",") {
      print "if (type(" var ") === '\''array'\'') " var " = filter(map(" var ", (d) => trim(d)), (d) => length(d)); /* HP_LIST_FILTER */"
      done = 1
    }
    END { if (!done) exit 49 }
  ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"; rm -f "$tmp"
}

# 在 MARK 行之后、第一个包含 ANCHOR 的行之前插入片段
insert_before_after_mark() {
  file="$1"; mark="$2"; anchor="$3"; snippet="$4"; tmp="$WORK/insert-bam.$$"
  awk -v mark="$mark" -v anchor="$anchor" -v snippet="$snippet" '
    !seen && index($0, mark) { seen = 1; print; next }
    seen && !done && index($0, anchor) { while ((getline line < snippet) > 0) print line; close(snippet); done = 1 }
    { print }
    END { if (!done) exit 48 }' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"; rm -f "$tmp"
}

hp_sync_block() {
  file="$1"; smark="$2"; emark="$3"; snippet="$4"; legacy="${5:-}"; tmp="$WORK/sync-block.$$"; want="$WORK/sync-want.$$"; have="$WORK/sync-have.$$"
  # HP_SYNC_FIX：旧块里已经有结束标记时，绝不能按“第一行 }”当旧块结尾（旧块中间的函数也以 } 收尾，
  # 会只替换前半截，后半截残留 → 生成器引用已删除的函数，例如 hp_rs_has_app 未声明）。
  if [ -n "$legacy" ] && [ "$(grep -cF "$emark" "$file" 2>/dev/null)" -ge 1 ]; then legacy=''; fi
  # 修复以前留下的残块：起始标记 1 个、结束标记 ≥2 个 → 第一个结束标记之后到最后一个结束标记（含）都是残留，删掉。
  if [ "$(grep -cF "$smark" "$file" 2>/dev/null)" = 1 ] && [ "$(grep -cF "$emark" "$file" 2>/dev/null)" -ge 2 ]; then
    awk -v s="$smark" -v e="$emark" -v n="$(grep -cF "$emark" "$file")" '
      index($0, s) { seen = 1 }
      seen && index($0, e) { k++; if (k == 1) { print; drop = 1; next } if (k == n) { drop = 0; next } }
      !drop { print }' "$file" > "$tmp" && cat "$tmp" > "$file"
    rm -f "$tmp"
    say "已清理残留的半截旧代码块：$(basename "$file") ← ${smark}"
  fi
  awk -v s="$smark" -v e="$emark" 'index($0, s) { f = 1 } f { print } f && index($0, e) { exit }' "$snippet" > "$want"
  grep -Fq "$emark" "$want" || { rm -f "$want"; return 1; }
  # 旧块没有结束标记时以 LEGACY_END_LINE 收尾；紧跟其后的结束标记行一并算进旧块（避免重复）
  awk -v s="$smark" -v e="$emark" -v l="$legacy" '
    st == 3 { if (index($0, e)) print; st = 2; exit }
    !st && index($0, s) { st = 1 }
    st == 1 { print; if (index($0, e)) { st = 2; exit } else if (length(l) && $0 == l) st = 3 }
    END { if (st != 2 && st != 3) exit 51 }' "$file" > "$have" || { rm -f "$want" "$have"; return 1; }
  if cmp -s "$want" "$have"; then rm -f "$want" "$have"; return 0; fi
  awk -v s="$smark" -v e="$emark" -v l="$legacy" -v snip="$want" '
    st == 3 { st = 2; if (index($0, e)) next }
    !st && index($0, s) { st = 1; while ((getline line < snip) > 0) print line; close(snip); next }
    st == 1 { if (index($0, e)) st = 2; else if (length(l) && $0 == l) st = 3; next }
    { print }
    END { if (st != 2 && st != 3) exit 52 }' "$file" > "$tmp" || { rm -f "$tmp" "$want" "$have"; return 1; }
  cat "$tmp" > "$file"; rm -f "$tmp" "$want" "$have"
  say "已升级旧版代码块：$(basename "$file") ← ${smark}"
}

# Insert a statement immediately before a regex match on either minified or formatted LuCI JS.
insert_before_regex() {
  file="$1"; pattern="$2"; statement="$3"; tmp="$WORK/regex.$$"
  awk -v pattern="$pattern" -v statement="$statement" '
    {
      if (!done && match($0, pattern)) {
        print substr($0, 1, RSTART - 1) statement substr($0, RSTART);
        done = 1;
      } else print;
    }
    END { if (!done) exit 43; }
  ' "$file" > "$tmp" || return 1
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# Insert a payload file immediately before the first regex match, preserving backslashes verbatim.
insert_before_file_regex() {
  file="$1"; pattern="$2"; snippet="$3"; tmp="$WORK/regex-before-file.$$"
  awk -v pattern="$pattern" -v snippet="$snippet" '
    {
      if (!done && match($0, pattern)) {
        prefix = substr($0, 1, RSTART - 1)
        rest = substr($0, RSTART)
        if (length(prefix)) printf "%s\n", prefix
        while ((getline line < snippet) > 0) print line
        close(snippet)
        print rest
        done = 1
      } else print
    }
    END { if (!done) exit 46 }
  ' "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# Insert a statement immediately after a render callback opening brace.
insert_after_regex() {
  file="$1"; pattern="$2"; statement="$3"; tmp="$WORK/regex-after.$$"
  awk -v pattern="$pattern" -v statement="$statement" '
    {
      if (!done && match($0, pattern)) {
        p = RSTART + RLENGTH;
        print substr($0, 1, p - 1) statement substr($0, p);
        done = 1;
      } else print;
    }
    END { if (!done) exit 44; }
  ' "$file" > "$tmp" || return 1
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# 清理本脚本以前生成的带时间戳备份；清理前先保证基线存在（用最旧的一份当基线）。
cleanup_old_backups() {
  [ -d "$BASE" ] || return 0
  mkdir -p "$BACKUP"
  for n in homeproxy-theme.js homeproxy-node-extras.js; do
    if [ ! -f "$BACKUP/$n.baseline" ]; then
      oldest=$(ls -tr "$BASE/$n".before-* 2>/dev/null | head -n 1)
      if [ -n "$oldest" ] && [ -f "$oldest" ]; then cp -p "$oldest" "$BACKUP/$n.baseline"; fi
    fi
    rm -f "$BASE/$n".before-*
  done
  rm -f "$BASE"/luci.homeproxy.before-*
}

backup_once() {
  src="$1"; name="$2"
  [ -f "$src" ] || fail "缺少源文件：$src"
  if [ ! -f "$BACKUP/$name" ]; then
    mkdir -p "$BACKUP"
    cp -p "$src" "$BACKUP/$name" || fail "备份失败：$src"
  fi
}

# rpcd 的文件执行白名单：订阅更新按钮要执行的 3 个脚本必须列进去，否则报 Access to command denied by ACL。
patch_exec_acl() {
  ACLF=''
  for f in /usr/share/rpcd/acl.d/*.json; do
    [ -f "$f" ] || continue
    if grep -Fq 'update_subscriptions.uc' "$f"; then ACLF="$f"; break; fi
  done
  if [ -z "$ACLF" ]; then
    say '警告：没有找到含 update_subscriptions.uc 的 rpcd ACL 文件，订阅更新按钮可能被拒绝'
    return 0
  fi
  if grep -Fq 'start_subscription_update.sh' "$ACLF"; then
    return 0
  fi
  mkdir -p "$BACKUP"
  [ -f "$BACKUP/$(basename "$ACLF").before-exec-acl" ] || cp -p "$ACLF" "$BACKUP/$(basename "$ACLF").before-exec-acl"
  ACL_NEW="$WORK/acl.new"
  if ! awk '
    !done && match($0, /"[^"]*update_subscriptions\.uc"[ \t]*:[ \t]*\[[^]]*\]/) {
      s = RSTART; l = RLENGTH
      entry = substr($0, s, l)
      a = entry; sub(/update_subscriptions\.uc/, "start_subscription_update.sh", a)
      b = entry; sub(/update_subscriptions\.uc/, "subscription_update_status.sh", b)
      c = entry; sub(/update_subscriptions\.uc/, "update_subscription_schedule.sh", c)
      print substr($0, 1, s + l - 1) ", " a ", " b ", " c substr($0, s + l)
      done = 1
      next
    }
    { print }
    END { if (!done) exit 47 }
  ' "$ACLF" > "$ACL_NEW"; then
    say "警告：没能在 $ACLF 里找到 update_subscriptions.uc 的权限条目，订阅更新按钮可能被拒绝"
    return 0
  fi
  if command -v jsonfilter >/dev/null 2>&1 && ! jsonfilter -q -i "$ACL_NEW" -e '@' >/dev/null 2>&1; then
    say "警告：修改后的 $ACLF 不是有效 JSON，已放弃修改"
    return 0
  fi
  cat "$ACL_NEW" > "$ACLF"
  [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  say 'rpcd 白名单已加入订阅更新脚本的执行权限；请退出 LuCI 重新登录后生效'
}

# MASQUE：XiaoHaiSly HomeProxy 没有 MASQUE 节点类型，hiddify-core 有（with_masque）。
# 订阅（masque:// / Xray JSON / Throne·sing-box JSON）→ 节点；生成配置时转成 masque 出站或 warp 端点。
masque_layer_extend() {
  cat > "$WORK/masque-helper.uc" <<'__HP_MASQUE_HELPER__'
/* HP MASQUE helper start: masque:// 链接 / sing-box JSON → hiddify-core 出站或 WARP 端点（照 hiddify ray2sing MasqueLinkSingbox 移植） */
const hp_mq_endpoint_types = { 'wireguard': true, 'warp': true, 'tailscale': true, 'masque-client': true, 'awg': true, 'amneziawg': true, 'openvpn-client': true, 'openvpn-server': true };
const hp_chain_meta = {};

function hp_mq_unesc(s) {
	return replace(s || '', /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

function hp_mq_bool(v, def) {
	v = lc(trim(v || ''));
	if (v in { 'true': 1, '1': 1, 'yes': 1, 'on': 1 }) return true;
	if (v in { 'false': 1, '0': 1, 'no': 1, 'off': 1 }) return false;
	return def;
}

function hp_mq_int(v) {
	const n = int(trim(v || ''));
	return (type(n) === 'int' && n > 0) ? n : null;
}

/* Go badoption.Duration：纯数字按秒，否则原样（如 5s、1m） */
function hp_mq_dur(v) {
	v = trim(v || '');
	if (!length(v)) return null;
	if (match(v, /^[0-9]+(\.[0-9]+)?$/)) return (+v > 0) ? v + 's' : null;
	return v;
}

function hp_mq_list(v) {
	let out = [];
	for (let i in split(v || '', ','))
		if (length(trim(i))) push(out, trim(i));
	return length(out) ? out : null;
}

function hp_mq_is6(e) {
	e = e || '';
	return (substr(e, 0, 1) === '[') || (match(e, /^[0-9A-Fa-f:.]+$/) && match(e, /:.*:/)) ? true : false;
}

function hp_mq_ip4_int(a) {
	const m = match(a, /^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$/);
	if (!m) return null;
	return ((+m[1]) * 16777216) + ((+m[2]) * 65536) + ((+m[3]) * 256) + (+m[4]);
}

/* cloudflare.IsWARPHost：WARP 网段，或 *.cloudflareclient.com */
function hp_mq_is_warp_host(host) {
	host = lc(trim(host || ''));
	if (!length(host)) return false;
	let m = match(host, /^\[([^\]]+)\](:[0-9]+)?$/);
	if (m) host = m[1];
	else if (!hp_mq_is6(host)) {
		m = match(host, /^([^:]+):[0-9]+$/);
		if (m) host = m[1];
	}
	const v4 = hp_mq_ip4_int(host);
	if (v4 !== null) {
		for (let p in [ ['162.159.192.0', 21], ['188.114.96.0', 20], ['8.6.112.0', 24], ['8.34.70.0', 24], ['8.34.146.0', 24],
		                ['8.35.211.0', 24], ['8.39.125.0', 24], ['8.39.204.0', 24], ['8.39.214.0', 24], ['8.47.69.0', 24] ]) {
			const size = 2 ** (32 - p[1]), base = hp_mq_ip4_int(p[0]);
			if (v4 >= base && v4 < base + size) return true;
		}
		return false;
	}
	if (hp_mq_is6(host)) {
		for (let p in [ '2606:4700:100:', '2606:4700:d0:', '2606:4700:102:', '2606:4700:103:', '2606:4700:104:' ])
			if (substr(host, 0, length(p)) === p) return true;
		return false;
	}
	host = replace(host, /\.$/, '');
	return host === 'cloudflareclient.com' || substr(host, -21) === '.cloudflareclient.com';
}

/* 去掉空值，等同 Go 的 omitempty */
function hp_mq_clean(v) {
	if (type(v) === 'object') {
		let o = {};
		for (let k in v) {
			const c = hp_mq_clean(v[k]);
			if (c === null || c === '' || (type(c) === 'array' && !length(c)) || (type(c) === 'object' && !length(keys(c))))
				continue;
			o[k] = c;
		}
		return o;
	}
	if (type(v) === 'array')
		return map(v, (e) => hp_mq_clean(e));
	return v;
}

function hp_masque_link(link, tag) {
	link = trim(link || '');
	if (lc(substr(link, 0, 9)) !== 'masque://') return null;

	let rest = substr(link, 9), name = '', query = '';
	let i = index(rest, '#');
	if (i >= 0) { name = hp_mq_unesc(substr(rest, i + 1)); rest = substr(rest, 0, i); }
	i = index(rest, '?');
	if (i >= 0) { query = substr(rest, i + 1); rest = substr(rest, 0, i); }
	rest = replace(rest, /\/+$/, '');

	let p = {};
	for (let kv in split(query, '&')) {
		if (!length(kv)) continue;
		const j = index(kv, '=');
		const k = lc(replace(trim(hp_mq_unesc(j < 0 ? kv : substr(kv, 0, j))), /[_-]/g, ''));
		const v = hp_mq_unesc(j < 0 ? '' : substr(kv, j + 1));
		p[k] = (k in p) ? p[k] + ',' + v : v;
	}
	const param = function(...ks) {
		for (let k in ks) {
			k = lc(replace(k, /[_-]/g, ''));
			if (k in p) return p[k];
		}
		return '';
	};

	let key = '', is_key_link = false, user = '', hostport = rest;
	const at = rindex(rest, '@');
	if (at > 0) {
		if (param('key', 'private_key') === '') { key = trim(hp_mq_unesc(substr(rest, 0, at))); is_key_link = true; }
		else user = hp_mq_unesc(substr(rest, 0, at));
		hostport = substr(rest, at + 1);
	} else if (at === 0)
		hostport = substr(rest, 1);

	let host = hostport, port = 443, m = match(hostport, /^\[([^\]]+)\](:([0-9]+))?$/);
	if (m) { host = m[1]; if (m[3]) port = +m[3]; }
	else if (!hp_mq_is6(hostport)) {
		m = match(hostport, /^([^:]*):([0-9]+)$/);
		if (m) { host = m[1]; port = +m[2]; }
	}

	const host_is_addr = (hp_mq_ip4_int(host) !== null) || hp_mq_is6(host) || index(host, '.') >= 0;
	const host_is_endpoint = !is_key_link && user === '' && param('endpoint', 'endpoint6') === '' && host_is_addr;
	let id = user;
	if (id === '' && !is_key_link && !host_is_endpoint) id = host;

	let device = {
		id: id,
		private_key: param('key', 'private_key'),
		endpoint_public_key: param('peer', 'endpoint_public_key', 'public_key'),
		ipv4: param('addr', 'ipv4'),
		ipv6: param('addr6', 'ipv6_addr'),
		endpoint_h2_v4: param('cfdef', 'endpoint_h2'),
		license: param('license')
	};
	for (let e in [ param('endpoint'), param('endpoint6') ]) {
		if (!length(e)) continue;
		if (hp_mq_is6(e)) device.endpoint_v6 = e; else device.endpoint_v4 = e;
	}
	if (length(device.endpoint_h2_v4) && hp_mq_is6(device.endpoint_h2_v4)) {
		device.endpoint_h2_v6 = device.endpoint_h2_v4;
		device.endpoint_h2_v4 = '';
	}

	let insecure = hp_mq_bool(param('insecure', 'masque_insecure'), false);
	if (is_key_link || host_is_endpoint) {
		if (is_key_link) device.private_key = key;
		const ep = hp_mq_is6(host) ? ('[' + host + ']:' + port) : (host + ':' + port);
		if (hp_mq_is6(host)) device.endpoint_v6 = ep; else device.endpoint_v4 = ep;
		for (let a in (hp_mq_list(param('address', 'ip')) || [])) {
			a = replace(a, /\/[0-9]+$/, '');
			if (hp_mq_ip4_int(a) !== null && !length(device.ipv4)) device.ipv4 = a;
			else if (hp_mq_is6(a) && !length(device.ipv6)) device.ipv6 = a;
		}
		if (!length(device.ipv4) && !length(device.ipv6)) device.ipv4 = '172.16.0.2';
		if (is_key_link) insecure = hp_mq_bool(param('insecure', 'allow_insecure'), true);
		name = replace(name, /\+/g, ' ');
	}

	let tls = {
		insecure: insecure,
		cipher_suites: hp_mq_list(param('cipher_suites')),
		curve_preferences: hp_mq_list(param('curve_preferences')),
		certificate_public_key_sha256: hp_mq_list(param('pin', 'pinned_peer_public_key_sha256', 'certificate_public_key_sha256')),
		fragment: (param('split') !== '' || param('packets') !== '' || hp_mq_bool(param('fragment'), false)) ? true : null,
		fragment_fallback_delay: hp_mq_dur(param('fragment_fallback_delay')),
		record_fragment: hp_mq_bool(param('record_fragment'), false) || null,
		kernel_tx: hp_mq_bool(param('kernel_tx'), false) || null,
		kernel_rx: hp_mq_bool(param('kernel_rx'), false) || null
	};
	const ech = replace(param('ech', 'ech_config_list'), / /g, '+');
	if (length(ech)) tls.ech = { enabled: true, config: [ ech ] };

	let vhttp = lc(param('vhttp', 'transport'));
	if (!length(vhttp) && hp_mq_bool(param('h2'), false)) vhttp = 'h2';
	if (!(vhttp in { 'h2': 1, 'h3': 1, 'auto': 1 })) vhttp = null;
	/* HP_MASQUE_H2_ENDPOINT_V2: H2 uses distinct endpoint fields in hiddify-core. */
	if (vhttp === 'h2' && (is_key_link || host_is_endpoint)) {
		if (length(device.endpoint_v4) && !length(device.endpoint_h2_v4)) device.endpoint_h2_v4 = device.endpoint_v4;
		if (length(device.endpoint_v6) && !length(device.endpoint_h2_v6)) device.endpoint_h2_v6 = device.endpoint_v6;
	}

	const scanner = {
		enabled: hp_mq_bool(param('scanner', 'scan'), true),
		count: hp_mq_int(param('scan_count')),
		concurrency: hp_mq_int(param('scan_concurrency')),
		max_rtt: hp_mq_dur(param('max_rtt', 'scan_max_rtt')),
		timeout: hp_mq_dur(param('scan_timeout'))
	};
	const server_name = param('sni', 'masque_sni', 'server_name');
	const common = {
		use_ipv6: hp_mq_bool(param('ipv6', 'use_ipv6', 'masque_ipv6'), false) || null,
		udp_keepalive_period: hp_mq_dur(param('udp_keepalive_period', 'keepalive', 'keep_alive_period')),
		udp_initial_packet_size: hp_mq_int(param('udp_initial_packet_size')),
		reconnect_delay: hp_mq_dur(param('reconnect_delay')),
		vhttp: vhttp,
		server_name: server_name
	};

	let is_warp = !length(server_name) || hp_mq_is_warp_host(server_name);
	for (let e in [ device.endpoint_v4, device.endpoint_v6, device.endpoint_h2_v4, device.endpoint_h2_v6 ])
		if (length(e) && hp_mq_is_warp_host(e)) is_warp = true;

	let out;
	if (is_warp) {
		/* WARP 的 MASQUE：warp 端点 mode=masque（能自动注册/更换设备） */
		out = {
			type: 'warp', tag: tag || name || 'MASQUE',
			unique_identifier: length(id) ? id : null,
			mode: 'masque',
			mtu: hp_mq_int(param('mtu')) || 1280,
			udp_timeout: hp_mq_dur(param('udp_timeout')),
			scanner: scanner,
			profile: { license: device.license },
			masque: { enabled: true, tls: tls, use_ipv6: common.use_ipv6, udp_keepalive_period: common.udp_keepalive_period,
			          udp_initial_packet_size: common.udp_initial_packet_size, reconnect_delay: common.reconnect_delay,
			          vhttp: common.vhttp, server_name: common.server_name }
		};
		if (length(device.private_key))
			out.masque.device = device;
		else if (!scanner.enabled) {
			for (let e in [ device.endpoint_v4, device.endpoint_v6, device.endpoint_h2_v4, device.endpoint_h2_v6 ]) {
				if (!length(e)) continue;
				let mm = match(e, /^\[?([^\]]+?)\]?:([0-9]+)$/);
				if (mm && !(hp_mq_is6(e) && substr(e, 0, 1) !== '[')) { out.server = mm[1]; out.server_port = +mm[2]; }
				else { out.server = replace(e, /^\[|\]$/g, ''); out.server_port = 443; }
				break;
			}
		}
	} else {
		if (!length(device.private_key)) {
			warn('homeproxy: masque link to a non-WARP server has no device key, ignoring it.\n');
			return null;
		}
		out = { type: 'masque', tag: tag || name || 'MASQUE', device: device, tls: tls,
		        udp_timeout: hp_mq_dur(param('udp_timeout')), mtu: hp_mq_int(param('mtu')),
		        unique_identifier: length(id) ? id : null, scanner: scanner };
		for (let k in common) out[k] = common[k];
	}
	return hp_mq_clean(out);
}

/* 兼容旧版 HP_MASQUE_SUPPORT 的结构化字段（masque_private_key / masque_peer_public_key / masque_sni …）：拼成 masque:// 链接再统一转换 */
function hp_mq_fields_link(node) {
	const esc = (v) => replace(replace(replace(replace(replace(replace('' + v, '%', '%25'), '&', '%26'), '#', '%23'), '=', '%3D'), '?', '%3F'), ' ', '%20');
	const host = node.address || '';
	const q = [ 'key=' + esc(node.masque_private_key), 'scanner=0' ];
	const add = (k, v) => { if (v != null && length('' + v)) push(q, k + '=' + esc(v)); };
	add('peer', node.masque_peer_public_key);
	add('addr', node.masque_ipv4);
	add('addr6', node.masque_ipv6);
	add('sni', node.masque_sni);
	add('vhttp', node.masque_vhttp);
	add('mtu', node.masque_mtu);
	if (node.masque_insecure === '1') add('insecure', '1');
	return 'masque://' + (hp_mq_is6(host) ? '[' + host + ']' : host) + ':' + (node.port || '443') + '?' + join('&', q);
}

/* 节点 → 出站/端点对象；masque_json 原样透传（订阅里的 sing-box JSON），masque_link 现场转换 */
function hp_masque_node(node, tag) {
	let obj = null;
	if (length(node.masque_json)) {
		try { obj = json(node.masque_json); } catch (e) { obj = null; }
		if (type(obj) !== 'object') {
			warn(`homeproxy: node ${node['.name']} has an invalid MASQUE JSON, ignoring it.\n`);
			return null;
		}
	} else if (length(node.masque_link))
		obj = hp_masque_link(node.masque_link, tag);
	else if (length(node.masque_private_key))
		obj = hp_masque_link(hp_mq_fields_link(node), tag);
	if (type(obj) !== 'object') {
		/* 无效节点：给一个连不通的出站，流量失败而不是绕过代理直连 */
		warn(`homeproxy: MASQUE node ${node['.name']} could not be converted, it will not pass traffic.\n`);
		return { type: 'socks', tag: tag, server: '127.0.0.1', server_port: 9 };
	}
	obj.tag = tag;
	const is_group_detour = obj.hp_detour_group === '1' || obj.hp_detour_group === true;
	delete obj.hp_detour_group;
	delete obj.hp_detour_label;
	if (obj.detour === '') delete obj.detour;
	if (length(obj.detour) && tag !== 'probe') {
		hp_chain_meta[tag] = {
			node_id: node['.name'] || '',
			grouphash: node.grouphash || '',
			detour: obj.detour,
			group_detour: is_group_detour
		};
		delete obj.routing_mark;
	} else if (obj.routing_mark == null && length(self_mark)) {
		obj.routing_mark = int(self_mark);
	}
	return obj;
}

function hp_node_is_endpoint(node) {
	if (type(node) !== 'object') return false;
	if (node.type === 'wireguard') return true;
	if (node.type !== 'masque') return false;
	const o = hp_masque_node(node, 'probe');
	/* 只看类型，不改动 node */
	return (type(o) === 'object' && hp_mq_endpoint_types[o.type]) ? true : false;
}
/* HP MASQUE helper end */
__HP_MASQUE_HELPER__
  cat > "$WORK/masque-subparse.uc" <<'__HP_MASQUE_SUBPARSE__'
/* HP MASQUE subscription start */
const hp_mq_sub_types = {
	'masque': true, 'warp': true, 'masque-client': true,
	'openvpn-client': true, 'wireguard': true, 'awg': true, 'amneziawg': true,
	'vless': true, 'vmess': true, 'trojan': true, 'shadowsocks': true,
	'hysteria2': true, 'hysteria': true, 'tuic': true, 'anytls': true,
	'socks': true, 'http': true
};
function hp_masque_from_link(link) {
	let name = '';
	const h = index(link, '#');
	if (h >= 0) name = urldecode(replace(substr(link, h + 1), /\+/g, ' '));
	let body = split(split(substr(link, 9), '#')[0], '?')[0];
	const at = rindex(body, '@');
	if (at >= 0) body = substr(body, at + 1);
	body = replace(body, /\/+$/, '');
	let m = match(body, /^\[([^\]]+)\](:([0-9]+))?$/) || match(body, /^([^:\/]+)(:([0-9]+))?$/);
	return {
		label: length(name) ? name : (m ? m[1] : 'MASQUE'),
		type: 'masque',
		address: m ? m[1] : null,
		port: (m && m[3]) ? m[3] : '443',
		masque_link: link
	};
}
function hp_masque_from_object(o) {
	let c = {};
	for (let k in o)
		if (k !== 'nodetype' && k !== 'hp_label') c[k] = o[k];
	const dev = (type(c.masque) === 'object' && type(c.masque.device) === 'object') ? c.masque.device :
		((type(c.device) === 'object') ? c.device : {});
	let addr = c.server, port = c.server_port;
	if (!addr && type(c.remotes) === 'array' && length(c.remotes)) {
		const rm = match('' + c.remotes[0], /^\[?([^\]]*?)\]?:([0-9]+)$/);
		if (rm) { addr = rm[1]; port = rm[2]; }
		else addr = '' + c.remotes[0];
	}
	if (!addr) {
		const e = dev.endpoint_v4 || dev.endpoint_v6 || '';
		const m = match(e, /^\[?([^\]]*?)\]?:([0-9]+)$/);
		if (m) { addr = m[1]; port = m[2]; }
		else if (length(e)) addr = e;
	}
	return {
		label: o.hp_label || c.tag || 'MASQUE',
		type: 'masque',
		address: addr || null,
		port: port ? ('' + port) : '443',
		masque_json: sprintf('%J', c)
	};
}
/* Xray 格式的 MASQUE 出站 → 等价 masque:// 链接（生成配置时再转成 hiddify-core 的 warp/masque） */
function hp_mq_from_xray(o) {
	if (type(o) !== 'object' || o.protocol !== 'masque') return null;
	const st = (type(o.settings) === 'object') ? o.settings : {};
	const ss = (type(o.streamSettings) === 'object') ? o.streamSettings : {};
	const ms = (type(ss.masqueSettings) === 'object') ? ss.masqueSettings : {};
	const w = (type(ms.warp) === 'object') ? ms.warp : ms;
	const tls = (type(ss.tlsSettings) === 'object') ? ss.tlsSettings : {};
	let host = st.address || st.server || '', port = st.port || st.server_port || 443;
	if (type(st.servers) === 'array' && type(st.servers[0]) === 'object') {
		host = host || st.servers[0].address;
		port = st.servers[0].port || port;
	}
	if (!length(host)) return null;
	const enc = (v) => urlencode('' + v);
	let q = [];
	const pk = w.privateKey || w.private_key || w.secretKey;
	if (length(pk)) push(q, 'privateKey=' + enc(pk));
	const pub = w.publicKey || w.public_key || w.peerPublicKey;
	if (length(pub)) push(q, 'publicKey=' + enc(pub));
	let addrs = w.address || w.addresses || w.localAddress;
	if (type(addrs) === 'string') addrs = split(addrs, ',');
	if (type(addrs) === 'array' && length(addrs)) push(q, 'ip=' + enc(join(',', addrs)));
	if (length(w.id || w.deviceId)) push(q, 'id_hint=' + enc(w.id || w.deviceId));
	if (length(w.license)) push(q, 'license=' + enc(w.license));
	let sni = tls.serverName || tls.server_name || '';
	sni = replace(sni, /^\[([^\]]+)\]\(.*\)$/, '$1');
	if (length(sni)) push(q, 'sni=' + enc(sni));
	const alpn = (type(tls.alpn) === 'array') ? tls.alpn : [];
	if (length(alpn) === 1 && (alpn[0] === 'h3' || alpn[0] === 'h2')) push(q, 'transport=' + alpn[0]);
	if (tls.allowInsecure === true || tls.insecure === true) push(q, 'insecure=1');
	if (length(tls.pinnedPeerCertificatePublicKeySha256 || tls.pinnedPeerPublicKeySha256))
		push(q, 'pin=' + enc(tls.pinnedPeerCertificatePublicKeySha256 || tls.pinnedPeerPublicKeySha256));
	if (w.mtu || ms.mtu) push(q, 'mtu=' + enc(w.mtu || ms.mtu));
	push(q, 'scanner=0');
	if (w.keepAlive || ms.keepAlive) push(q, 'keepalive=' + enc(w.keepAlive || ms.keepAlive));
	const h = (index(host, ':') >= 0 && substr(host, 0, 1) !== '[') ? ('[' + host + ']') : host;
	return 'masque://' + h + ':' + port + '?' + join('&', q) + '#' + enc(o.tag || ('MASQUE ' + host + ':' + port));
}
/* Throne / NekoBox 风格的 sing-box masque 端点（private_key/peer_public_key/http_version 写在顶层）→ masque:// 链接 */
function hp_mq_from_throne(o) {
	if (type(o) !== 'object' || o.type !== 'masque' || type(o.device) === 'object') return null;
	if (!length(o.server) || !(length(o.private_key) || length(o.peer_public_key))) return null;
	const enc = (v) => urlencode('' + v);
	let q = [];
	if (length(o.private_key)) push(q, 'privateKey=' + enc(o.private_key));
	if (length(o.peer_public_key)) push(q, 'publicKey=' + enc(o.peer_public_key));
	let addrs = o.address || o.local_address;
	if (type(addrs) === 'string') addrs = split(addrs, ',');
	if (type(addrs) === 'array' && length(addrs)) push(q, 'ip=' + enc(join(',', addrs)));
	const tls = (type(o.tls) === 'object') ? o.tls : {};
	if (length(tls.server_name)) push(q, 'sni=' + enc(tls.server_name));
	if (tls.insecure === true) push(q, 'insecure=1');
	const hv = '' + (o.http_version ?? '');
	push(q, 'transport=' + ((hv === '2' || lc(hv) === 'h2') ? 'h2' : 'h3'));
	if (o.mtu) push(q, 'mtu=' + enc(o.mtu));
	/* 订阅给的是指定 IP:端口，关掉端点扫描，保证每个节点真的走自己的端点 */
	push(q, 'scanner=0');
	if (o.udp_keepalive_period || o.keepalive) push(q, 'keepalive=' + enc(o.udp_keepalive_period || o.keepalive));
	const host = o.server, port = o.server_port || 443;
	const h = (index(host, ':') >= 0 && substr(host, 0, 1) !== '[') ? ('[' + host + ']') : host;
	return 'masque://' + h + ':' + port + '?' + join('&', q) + '#' + enc(o.tag || ('MASQUE ' + host + ':' + port));
}
/* JSON 订阅：完整配置（outbounds/endpoints）或配置数组里挑出 MASQUE/WARP 对象 */
function hp_mq_expand(parsed, nodes) {
	let out = [];
	const take = function(item, prefix) {
		const xl = hp_mq_from_xray(item) || hp_mq_from_throne(item);
		if (xl) {
			push(out, { nodetype: 'hp_masque_link', link: xl, hp_label: (length(prefix) ? prefix + ' ' : '') + (item.tag || '') });
			return true;
		}
		if (type(item) === 'object' && hp_mq_sub_types[item.type]) {
			item.nodetype = 'hp_singbox';
			if (length(prefix) && length(item.tag)) item.hp_label = prefix + ' ' + item.tag;
			else if (length(prefix)) item.hp_label = prefix;
			push(out, item);
			return true;
		}
		return false;
	};
	const from_config = function(cfg, prefix) {
		let n = 0, group_tags = {};
		if (type(cfg.outbounds) === 'array') {
			for (let g in cfg.outbounds) {
				if (type(g) === 'object' && length(g.tag) &&
				    (g.type === 'selector' || g.type === 'urltest' || g.type === 'fallback' || g.type === 'balancer'))
					group_tags[g.tag] = true;
			}
		}
		for (let list in [ cfg.outbounds, cfg.endpoints ])
			if (type(list) === 'array')
				for (let item in list) {
					if (type(item) === 'object' && length(item.detour) && group_tags[item.detour])
						item.hp_detour_group = '1';
					if (take(item, prefix)) n++;
				}
		return n;
	};
	if (type(parsed) === 'object')
		from_config(parsed, null);
	else if (type(parsed) === 'array') {
		for (let item in parsed) {
			if (type(item) !== 'object') continue;
			if (!take(item, null) && (type(item.outbounds) === 'array' || type(item.endpoints) === 'array'))
				from_config(item, item.remarks || item.tag || null);
		}
	}
	if (!length(out)) return nodes;
	let rest = [];
	for (let n in nodes)
		if (!(type(n) === 'object' && (n.nodetype === 'hp_singbox' || n.nodetype === 'hp_masque_link')))
			if (!(type(n) === 'object' && (type(n.outbounds) === 'array' || hp_mq_sub_types[n.type] || n.protocol === 'masque')))
				push(rest, n);
	for (let n in out) push(rest, n);
	return rest;
}
/* HP MASQUE subscription end */
__HP_MASQUE_SUBPARSE__
  cat > "$WORK/masque-gen-hook.txt" <<'__HP_MASQUE_HOOK__'
	/* HP MASQUE hook */
	if (type(node) === 'object' && node.type === 'masque')
		return hp_masque_node(node, node_out_tag(node['.name']));
__HP_MASQUE_HOOK__
  cat > "$WORK/masque-ui-options.js" <<'__HP_MASQUE_UI__'
	/* HP MASQUE options */
	o = s.option(form.TextValue, 'masque_link', _('MASQUE 链接'),
		_('masque:// 分享链接（与下方 JSON 二选一）。WARP 的 MASQUE 会生成 warp 端点（mode=masque，可自动注册设备）；自建 MASQUE 服务器需要链接里带设备私钥。'));
	o.depends('type', 'masque');
	o.rows = 3;
	o.monospace = true;
	o.modalonly = true;
	o.validate = function(section_id, value) {
		if (!value) return true;
		return /^masque:\/\//i.test(value.trim()) ? true : _('需要以 masque:// 开头');
	};

	o = s.option(form.TextValue, 'masque_json', _('MASQUE 出站 JSON'),
		_('hiddify-core 的 masque 出站 / warp 端点 / masque-client 端点 JSON，订阅导入时自动填写；tag 会自动替换，可留空改用上面的链接。'));
	o.depends('type', 'masque');
	o.rows = 8;
	o.monospace = true;
	o.modalonly = true;
	o.validate = function(section_id, value) {
		if (!value) {
			const link = this.section.formvalue(section_id, 'masque_link');
			if (link && link.trim()) return true;
			let pk = null;
			try { pk = this.section.formvalue(section_id, 'masque_private_key'); } catch (e) { pk = null; }
			return (pk && String(pk).trim()) ? true : _('请填写 MASQUE 链接或 JSON 其中之一');
		}
		try {
			const j = JSON.parse(value);
			return (j && typeof j === 'object' && !Array.isArray(j) && j.type) ? true : _('需要一个带 type 字段的 JSON 对象');
		} catch (e) {
			return _('JSON 格式错误：') + e.message;
		}
	};
__HP_MASQUE_UI__
  cat > "$WORK/masque-ui-share.js" <<'__HP_MASQUE_SHARE__'
	/* HP MASQUE share link */
	if (typeof uri === 'string' && /^masque:\/\//i.test(uri.trim())) {
		const link = uri.trim();
		let name = '', body = link.slice(9);
		const hi = body.indexOf('#');
		if (hi >= 0) {
			try { name = decodeURIComponent(body.slice(hi + 1).replace(/\+/g, ' ')); } catch (e) { name = body.slice(hi + 1); }
			body = body.slice(0, hi);
		}
		body = body.split('?')[0].replace(/\/+$/, '');
		if (body.lastIndexOf('@') >= 0) body = body.slice(body.lastIndexOf('@') + 1);
		const m = body.match(/^\[([^\]]+)\](?::(\d+))?$/) || body.match(/^([^:\/]+)(?::(\d+))?$/);
		return {
			label: name || (m ? m[1] : 'MASQUE'),
			type: 'masque',
			address: m ? m[1] : null,
			port: (m && m[2]) ? m[2] : '443',
			masque_link: link
		};
	}
__HP_MASQUE_SHARE__
  printf '%s\n' "	if (type(uri) === 'string' && match(trim(uri), /^masque:\/\//i))" "		return hp_masque_from_link(trim(uri));" > "$WORK/masque-parse-string.txt"
  printf '%s\n' "		else if (uri.nodetype === 'hp_singbox') {" "			config = hp_masque_from_object(uri);" "		}" "		else if (uri.nodetype === 'hp_masque_link') {" "			config = hp_masque_from_link(uri.link);" "			if (length(uri.hp_label)) config.label = uri.hp_label;" "		}" > "$WORK/masque-parse-object.txt"
  printf '%s\n' "		/* HP MASQUE json */" "		nodes = hp_mq_expand(parsed_ok ? parsed : null, nodes);" > "$WORK/masque-expand.txt"

  # 兼容：原版锚点，或旧版 HP_MASQUE_SUPPORT 已改写过的锚点（"|| X.type === 'masque'"），二者任一匹配即可
  mq_rep() { replace_once "$1" "$2" "$4" 2>/dev/null || replace_once "$1" "$3" "$4"; }
  # 按正则插入片段文件（兼容压缩/未压缩的 LuCI JS）：mq_ins FILE before|after ERE SNIPPET
  mq_ins() {
    _t="$WORK/mq-ins.$$"
    awk -v mode="$2" -v pattern="$3" -v snippet="$4" '
      {
        if (!done && match($0, pattern)) {
          cut = (mode == "after") ? RSTART + RLENGTH : RSTART
          pre = substr($0, 1, cut - 1); rest = substr($0, cut)
          if (length(pre)) print pre
          while ((getline line < snippet) > 0) print line
          close(snippet)
          if (length(rest)) print rest
          done = 1
        } else print
      }
      END { if (!done) exit 48 }' "$1" > "$_t" || { rm -f "$_t"; return 1; }
    cat "$_t" > "$1"; rm -f "$_t"
  }
  G="$WORK/generate_client.uc"; U="$WORK/update_subscriptions.uc"; N="$WORK/node.js"
  if ! grep -Fq 'HP MASQUE helper start' "$G"; then
    insert_before_file "$G" 'function generate_endpoint(node) {' "$WORK/masque-helper.uc" || fail 'MASQUE：生成器插入锚点不匹配'
    insert_after_file "$G" 'function generate_endpoint(node) {' "$WORK/masque-gen-hook.txt" || fail 'MASQUE：端点生成锚点不匹配'
    insert_after_file "$G" 'function generate_outbound(node) {' "$WORK/masque-gen-hook.txt" || fail 'MASQUE：出站生成锚点不匹配'
    mq_rep "$G" "if (main_node_cfg.type === 'wireguard') {" "if (main_node_cfg.type === 'wireguard' || main_node_cfg.type === 'masque') {" "if (hp_node_is_endpoint(main_node_cfg)) {" || fail 'MASQUE：主节点端点判断锚点不匹配'
    mq_rep "$G" "if (group_node.type === 'wireguard') {" "if (group_node.type === 'wireguard' || group_node.type === 'masque') {" "if (hp_node_is_endpoint(group_node)) {" || fail 'MASQUE：节点组端点判断锚点不匹配'
    mq_rep "$G" "if (cfg.type === 'wireguard')" "if (cfg.type === 'wireguard' || cfg.type === 'masque')" "if (hp_node_is_endpoint(cfg))" || fail 'MASQUE：分流节点端点判断锚点不匹配'
  else
    # HP_CHAIN_META_FIX：旧版 helper（没有 hp_chain_meta / OpenVPN 端点类型）只按标记跳过会留在原处，
    # 新的 HP_CHAIN_DETOUR 引用 hp_chain_meta → ucode 严格模式 Reference error，客户端配置生成失败。
    hp_sync_block "$G" 'HP MASQUE helper start' 'HP MASQUE helper end' "$WORK/masque-helper.uc" || fail 'MASQUE：旧版生成器 helper 升级失败（找不到结束标记）'
  fi
  if ! grep -Fq 'HP MASQUE subscription start' "$U"; then
    insert_before_file "$U" 'function parse_uri(uri) {' "$WORK/masque-subparse.uc" || fail 'MASQUE：订阅解析插入锚点不匹配'
    insert_after_file "$U" 'function parse_uri(uri) {' "$WORK/masque-parse-string.txt" || fail 'MASQUE：订阅链接解析锚点不匹配'
    insert_before_file "$U" "		else if (uri.v == '2') {" "$WORK/masque-parse-object.txt" || fail 'MASQUE：订阅 JSON 对象解析锚点不匹配'
    insert_before_file "$U" '/* SIP008 JSON entries need a marker understood by parse_uri(). */' "$WORK/masque-expand.txt" || fail 'MASQUE：订阅 JSON 展开锚点不匹配'
    replace_once "$U" "hp_core_value(config.hysteria_obfs_password)" "hp_core_value(config.hysteria_obfs_password), hp_core_value(config.masque_link), hp_core_value(config.masque_json)" || fail 'MASQUE：去重指纹锚点不匹配'
    replace_once "$U" "(vless|vmess|trojan|ss|shadowsocks|" "(masque|vless|vmess|trojan|ss|shadowsocks|" || fail 'MASQUE：订阅链接识别锚点不匹配'
  else
    hp_sync_block "$U" 'HP MASQUE subscription start' 'HP MASQUE subscription end' "$WORK/masque-subparse.uc" || fail 'MASQUE：旧版订阅解析升级失败（找不到结束标记）'
  fi
  # HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（CFNext 家宽 /woo/sub/clash 等）导入；openvpn + dialer-proxy → 经「隧道前置」的 OpenVPN 端点
  cat > "$WORK/clash-yaml.uc" <<'__HP_CLASH_YAML__'
/* HP CLASH YAML start */
/* HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（如 CFNext 家宽 /woo/sub/clash）→ HomeProxy 节点。
 * 只解析 proxies / proxy-groups 两段（外加带 & 锚点的段落）；
 * vless/vmess/trojan/ss/hysteria2/tuic 转成分享链接走原来的解析器（skip-cert-verify 另外补上），
 * masque 转 masque:// 链接（key/peer/addr/addr6/sni/mtu）走 MASQUE 链接解析（HP_CLASH_YAML_MASQUE_V1）；
 * openvpn / wireguard / socks5 / http 转成 hiddify-core 端点/出站 JSON；dialer-proxy 变成 detour（前置）。 */
function hp_cy_strip(s) {
	let q = '', n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) {
				if (q === "'" && substr(s, i + 1, 1) === "'") { i++; continue; }
				q = '';
			} else if (c === '\\' && q === '"') i++;
		} else if (c === '"' || c === "'") {
			if (i === 0 || match(substr(s, i - 1, 1), /[ \t:,\[{\-]/)) q = c;
		} else if (c === '#' && (i === 0 || match(substr(s, i - 1, 1), /[ \t]/)))
			return rtrim(substr(s, 0, i));
	}
	return rtrim(s);
}
function hp_cy_indent(s) {
	const m = match(s, /^ */);
	return length(m[0]);
}
function hp_cy_unq(s) {
	s = trim(s);
	if (substr(s, 0, 1) === '"' && substr(s, -1) === '"' && length(s) >= 2) {
		let v = null;
		try { v = json(s); } catch (e) { v = null; }
		return (type(v) === 'string') ? v : substr(s, 1, length(s) - 2);
	}
	if (substr(s, 0, 1) === "'" && substr(s, -1) === "'" && length(s) >= 2)
		return replace(substr(s, 1, length(s) - 2), "''", "'");
	return s;
}
/* 找 key 与 value 的分隔冒号（引号外，后面是空格或行尾）；没有返回 -1 */
function hp_cy_colon(s) {
	let q = '', n = length(s), depth = 0;
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) q = '';
			else if (c === '\\' && q === '"') i++;
		} else if ((c === '"' || c === "'") && i === 0) q = c;
		else if (c === '{' || c === '[') depth++;
		else if (c === '}' || c === ']') depth--;
		else if (c === ':' && depth <= 0 && (i + 1 === n || match(substr(s, i + 1, 1), /[ \t]/)))
			return i;
	}
	return -1;
}
function hp_cy_plain(s, anchors) {
	s = trim(s);
	if (s === '' || s === '~' || s === 'null' || s === 'Null' || s === 'NULL') return null;
	if (substr(s, 0, 1) === '*') return anchors[substr(s, 1)];
	if (s === 'true' || s === 'True' || s === 'TRUE') return true;
	if (s === 'false' || s === 'False' || s === 'FALSE') return false;
	if (match(s, /^-?[0-9]+$/) && length(s) < 16) return int(s);
	if (substr(s, 0, 1) === '"' || substr(s, 0, 1) === "'") return hp_cy_unq(s);
	return s;
}
/* 行内 {a: b, c: [d, e]} / [x, y] */
function hp_cy_flow(s, anchors) {
	let pos = 0;
	const n = length(s);
	const ws = function() { while (pos < n && match(substr(s, pos, 1), /[ \t\r\n]/)) pos++; };
	let val;
	const scalar = function(stops) {
		ws();
		const c = substr(s, pos, 1);
		if (c === '"' || c === "'") {
			let st = pos++;
			while (pos < n) {
				const d = substr(s, pos, 1);
				if (d === '\\' && c === '"') { pos += 2; continue; }
				if (d === c) {
					if (c === "'" && substr(s, pos + 1, 1) === "'") { pos += 2; continue; }
					pos++;
					break;
				}
				pos++;
			}
			return hp_cy_unq(substr(s, st, pos - st));
		}
		let st = pos;
		while (pos < n) {
			const d = substr(s, pos, 1);
			if (index(stops, d) >= 0) {
				if (d !== ':' || pos + 1 >= n || match(substr(s, pos + 1, 1), /[ \t,}\]]/)) break;
			}
			pos++;
		}
		return hp_cy_plain(substr(s, st, pos - st), anchors);
	};
	val = function() {
		ws();
		const c = substr(s, pos, 1);
		if (c === '{') {
			pos++;
			let o = {};
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === '}') { pos++; break; }
				const k = scalar(':,}');
				ws();
				let v = null;
				if (substr(s, pos, 1) === ':') { pos++; v = val(); }
				if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
				else if (k != null) o['' + k] = v;
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === '}') { pos++; break; }
				else if (pos < n && substr(s, pos, 1) !== '}') pos++;
			}
			return o;
		}
		if (c === '[') {
			pos++;
			let a = [];
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === ']') { pos++; break; }
				push(a, val());
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === ']') { pos++; break; }
				else if (pos < n) pos++;
			}
			return a;
		}
		return scalar(',}]');
	};
	return val();
}
function hp_cy_balanced(s) {
	let q = '', d = 0, n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') { if (c === q) q = ''; else if (c === '\\' && q === '"') i++; }
		else if (c === '"' || c === "'") q = c;
		else if (c === '{' || c === '[') d++;
		else if (c === '}' || c === ']') d--;
	}
	return d <= 0;
}
/* 缩进块解析器：L = 原始行数组（会就地改写列表项的 "- "），st = { i } 当前行号 */
function hp_cy_parser(L, anchors) {
	const N = length(L);
	const skip = function(st) {
		while (st.i < N) {
			const t = trim(L[st.i]);
			if (t === '' || substr(t, 0, 1) === '#' || t === '---') st.i++;
			else break;
		}
	};
	let block;
	/* 值：可能带 &锚点，可能是 | > 块、行内集合、标量，或空（下级缩进块） */
	const value = function(st, raw, ind) {
		let v = trim(raw), anc = null;
		const am = match(v, /^&([^ \t]+)[ \t]*(.*)$/);
		if (am) { anc = am[1]; v = am[2]; }
		let out;
		if (match(v, /^[|>][-+0-9]*$/)) {
			let lines = [], bi = -1;
			while (st.i < N) {
				const r = L[st.i];
				if (trim(r) === '') { push(lines, ''); st.i++; continue; }
				const ri = hp_cy_indent(r);
				if (ri <= ind) break;
				if (bi < 0) bi = ri;
				push(lines, substr(r, (ri < bi) ? ri : bi));
				st.i++;
			}
			while (length(lines) && lines[length(lines) - 1] === '') pop(lines);
			out = join(substr(v, 0, 1) === '>' ? ' ' : '\n', lines);
			if (substr(v, 0, 1) === '|' && index(v, '-') < 0) out += '\n';
		} else if (v === '') {
			skip(st);
			if (st.i < N) {
				const ni = hp_cy_indent(L[st.i]);
				const nt = ltrim(L[st.i]);
				if (ni > ind || (ni === ind && (nt === '-' || substr(nt, 0, 2) === '- ')))
					out = block(st, ni);
				else out = null;
			} else out = null;
		} else if (substr(v, 0, 1) === '{' || substr(v, 0, 1) === '[') {
			while (!hp_cy_balanced(v) && st.i < N) { v += ' ' + hp_cy_strip(trim(L[st.i])); st.i++; }
			out = hp_cy_flow(v, anchors);
		} else
			out = hp_cy_plain(v, anchors);
		if (anc) anchors[anc] = out;
		return out;
	};
	block = function(st, ind) {
		skip(st);
		if (st.i >= N) return null;
		const first = ltrim(L[st.i]);
		if (first === '-' || substr(first, 0, 2) === '- ') {
			let a = [];
			while (st.i < N) {
				skip(st);
				if (st.i >= N) break;
				const r = L[st.i], ri = hp_cy_indent(r), t = ltrim(r);
				if (ri !== ind || !(t === '-' || substr(t, 0, 2) === '- ')) break;
				const rest = substr(t, 1);
				const ci = ind + 1 + hp_cy_indent(rest);
				const content = hp_cy_strip(trim(rest));
				const fc = substr(content, 0, 1);
				if (content === '') { st.i++; push(a, value(st, '', ind)); }
				else if (fc !== '{' && fc !== '[' && fc !== '&' && fc !== '*' && hp_cy_colon(content) > 0) {
					/* "- key: v" → 把 "- " 换成空格，按内容列继续当映射解析 */
					let pad = '';
					for (let k = 0; k < ci; k++) pad += ' ';
					L[st.i] = pad + trim(rest);
					push(a, block(st, ci));
				} else { st.i++; push(a, value(st, content, ind)); }
			}
			return a;
		}
		let o = {};
		while (st.i < N) {
			skip(st);
			if (st.i >= N) break;
			const r = L[st.i], ri = hp_cy_indent(r);
			if (ri !== ind) break;
			const t = hp_cy_strip(trim(r));
			if (substr(t, 0, 2) === '- ' || t === '-') break;
			const c = hp_cy_colon(t);
			st.i++;
			if (c <= 0) continue;
			const k = hp_cy_unq(substr(t, 0, c));
			const v = value(st, substr(t, c + 1), ind);
			if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
			else o[k] = v;
		}
		return o;
	};
	return block;
}
/* 整个文档 → { proxies, groups }；只解析需要的顶层段，单段出错不影响其它段 */
function hp_cy_parse(text) {
	const L = split(replace(text, /\r/g, ''), '\n');
	const N = length(L);
	let anchors = {}, res = { proxies: [], groups: [], providers: 0 };
	let starts = [];
	for (let i = 0; i < N; i++) {
		const r = L[i];
		if (length(r) && !match(r, /^[- \t#]/) && hp_cy_colon(hp_cy_strip(r)) > 0) push(starts, i);
	}
	for (let si = 0; si < length(starts); si++) {
		const a = starts[si], b = (si + 1 < length(starts)) ? starts[si + 1] : N;
		const key = hp_cy_unq(substr(L[a], 0, hp_cy_colon(L[a])));
		if (key === 'proxy-providers') res.providers++;
		let want = (key === 'proxies' || key === 'proxy-groups');
		if (!want) {
			for (let j = a; j < b && !want; j++)
				if (match(L[j], /:[ \t]+&[^ \t]/) || match(L[j], /^[ \t]*-[ \t]+&[^ \t]/)) want = true;
		}
		if (!want) continue;
		let seg = [];
		for (let j = a; j < b; j++) push(seg, L[j]);
		try {
			const doc = hp_cy_parser(seg, anchors)({ i: 0 }, 0);
			if (type(doc) === 'object') {
				if (key === 'proxies' && type(doc.proxies) === 'array') res.proxies = doc.proxies;
				if (key === 'proxy-groups' && type(doc['proxy-groups']) === 'array') res.groups = doc['proxy-groups'];
			}
		} catch (e) {
			log(sprintf('Clash YAML: section "%s" could not be parsed (%s), skipped.', key, e));
		}
	}
	return res;
}
function hp_cy_is_yaml(body) {
	return !!match(body, /(^|\n)(proxies|proxy-groups)[ \t]*:[ \t]*(\r?\n|$)/);
}
function hp_cy_pem(v) {
	if (type(v) !== 'string') return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => trim(l)), (l) => length(l));
}
function hp_cy_s(v) { return (v == null) ? '' : ('' + v); }
function hp_cy_flag(v) { return v === true || v === 'true' || v === 1 || v === '1'; }
/* 生成分享链接需要的 query 串 */
function hp_cy_q(kv) {
	let q = [];
	for (let k in kv)
		if (kv[k] != null && hp_cy_s(kv[k]) !== '') push(q, k + '=' + urlencode(hp_cy_s(kv[k])));
	return length(q) ? ('?' + join('&', q)) : '';
}
function hp_cy_host(h) {
	h = hp_cy_s(h);
	return (index(h, ':') >= 0 && substr(h, 0, 1) !== '[') ? ('[' + h + ']') : h;
}
/* vless/vmess/trojan 共用的传输层参数 */
function hp_cy_transport(p, q) {
	const net = hp_cy_s(p.network) || 'tcp';
	q.type = net;
	if (net === 'ws') {
		const wo = (type(p['ws-opts']) === 'object') ? p['ws-opts'] : {};
		const hd = (type(wo.headers) === 'object') ? wo.headers : {};
		let path = hp_cy_s(wo.path) || '/';
		const ed = int(wo['max-early-data'] || 0);
		if (ed > 0 && index(path, '?ed=') < 0) path += '?ed=' + ed;
		q.path = path;
		q.host = hd.Host || hd.host || null;
	} else if (net === 'grpc') {
		const go = (type(p['grpc-opts']) === 'object') ? p['grpc-opts'] : {};
		q.serviceName = go['grpc-service-name'] || null;
	} else if (net === 'h2' || net === 'http') {
		const ho = (type(p['h2-opts']) === 'object') ? p['h2-opts'] : ((type(p['http-opts']) === 'object') ? p['http-opts'] : {});
		q.type = 'http';
		let host = ho.host;
		if (type(host) === 'array') host = join(',', host);
		let path = ho.path;
		if (type(path) === 'array') path = path[0];
		q.host = host || null;
		q.path = path || null;
	} else if (net === 'httpupgrade') {
		const ho = (type(p['http-upgrade-opts']) === 'object') ? p['http-upgrade-opts'] : ((type(p['ws-opts']) === 'object') ? p['ws-opts'] : {});
		const hd = (type(ho.headers) === 'object') ? ho.headers : {};
		q.path = ho.path || null;
		q.host = ho.host || hd.Host || null;
	} else if (net !== 'tcp') {
		return false;
	}
	return true;
}
function hp_cy_alpn(p) {
	return (type(p.alpn) === 'array') ? join(',', p.alpn) : (p.alpn ? hp_cy_s(p.alpn) : null);
}
/* 单个 Clash 代理 → { link } 或 { obj }；不支持返回 { skip: 原因 } */
function hp_cy_proxy(p) {
	const t = lc(hp_cy_s(p.type)), name = hp_cy_s(p.name), host = hp_cy_host(p.server), port = int(p.port || 0);
	if (!length(name) || !length(hp_cy_s(p.server)) || port < 1 || port > 65535)
		return { skip: 'missing server/port' };
	const frag = '#' + urlencode(name);
	const sni = p.servername || p.sni || null;
	const insecure = hp_cy_flag(p['skip-cert-verify']);
	if (t === 'vless' || t === 'trojan') {
		let q = {};
		if (t === 'vless') q.encryption = 'none';
		const ro = (type(p['reality-opts']) === 'object') ? p['reality-opts'] : null;
		if (ro) { q.security = 'reality'; q.pbk = ro['public-key']; q.sid = ro['short-id']; }
		else q.security = (t === 'trojan' || hp_cy_flag(p.tls)) ? 'tls' : 'none';
		q.sni = sni;
		q.alpn = hp_cy_alpn(p);
		q.fp = p['client-fingerprint'] || null;
		if (t === 'vless') q.flow = p.flow || null;
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const user = (t === 'vless') ? hp_cy_s(p.uuid) : hp_cy_s(p.password);
		if (!length(user)) return { skip: 'missing uuid/password' };
		return { link: t + '://' + urlencode(user) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'vmess') {
		let q = {};
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const v = {
			v: '2', ps: name, add: hp_cy_s(p.server), port: '' + port, id: hp_cy_s(p.uuid),
			aid: '' + int(p.alterId || 0), scy: hp_cy_s(p.cipher) || 'auto',
			net: q.type, type: 'none', host: q.host || '', path: q.path || q.serviceName || '',
			tls: hp_cy_flag(p.tls) ? 'tls' : '', sni: sni || '', alpn: hp_cy_alpn(p) || '',
			fp: p['client-fingerprint'] || ''
		};
		for (let k in [ 'host', 'path', 'tls', 'sni', 'alpn', 'fp' ])
			if (v[k] === '') delete v[k];
		return { link: 'vmess://' + b64enc(sprintf('%J', v)), insecure: insecure };
	}
	if (t === 'ss') {
		const method = hp_cy_s(p.cipher), pw = hp_cy_s(p.password);
		if (!length(method) || !length(pw)) return { skip: 'missing cipher/password' };
		let q = {};
		const po = (type(p['plugin-opts']) === 'object') ? p['plugin-opts'] : {};
		if (p.plugin === 'obfs')
			q.plugin = 'obfs-local;obfs=' + hp_cy_s(po.mode || 'http') + (po.host ? (';obfs-host=' + po.host) : '');
		else if (p.plugin === 'v2ray-plugin')
			q.plugin = 'v2ray-plugin;' + (hp_cy_flag(po.tls) ? 'tls;' : '') + 'mode=' + hp_cy_s(po.mode || 'websocket') +
				(po.host ? (';host=' + po.host) : '') + (po.path ? (';path=' + po.path) : '');
		else if (p.plugin) return { skip: 'unsupported ss plugin ' + p.plugin };
		const ui = replace(replace(replace(b64enc(method + ':' + pw), /=+$/, ''), /\+/g, '-'), /\//g, '_');
		return { link: 'ss://' + ui + '@' + host + ':' + port + hp_cy_q(q) + frag };
	}
	if (t === 'hysteria2' || t === 'hy2') {
		const q = { sni: sni, insecure: insecure ? '1' : null, obfs: p.obfs || null, 'obfs-password': p['obfs-password'] || null };
		return { link: 'hysteria2://' + urlencode(hp_cy_s(p.password || p.auth)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'tuic') {
		const q = { sni: sni, alpn: hp_cy_alpn(p), congestion_control: p['congestion-controller'] || null, udp_relay_mode: p['udp-relay-mode'] || null };
		return { link: 'tuic://' + urlencode(hp_cy_s(p.uuid)) + ':' + urlencode(hp_cy_s(p.password)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'openvpn') {
		const ca = hp_cy_pem(p.ca);
		if (!length(ca)) return { skip: 'openvpn without ca' };
		const net = lc(hp_cy_s(p.proto || p.network || (hp_cy_flag(p.udp) ? 'udp' : 'tcp')));
		const fallback = substr(trim(hp_cy_s(p.cipher)), 0, 40) || 'AES-128-CBC';
		let ciphers = [], seen = {};
		let dc = p['data-ciphers'] || p.data_ciphers || [];
		if (type(dc) === 'string') dc = split(dc, /[:, ]+/);
		for (let c in [ ...dc, fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
			c = substr(trim(hp_cy_s(c)), 0, 40);
			if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
		}
		let tls = { certificate: ca, certificate_profile: 'legacy',
			remote_certificate_tls: (p['remote-cert-tls'] === 'server') ? 'server' : 'none' };
		const cert = hp_cy_pem(p.cert), key = hp_cy_pem(p.key), tc = hp_cy_pem(p['tls-crypt']), ta = hp_cy_pem(p['tls-auth']);
		if (length(cert)) tls.client_certificate = cert;
		if (length(key)) tls.client_key = key;
		if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
		else if (length(ta)) {
			tls.control_wrap = { type: 'tls_auth', key: ta };
			const kd = hp_cy_s(p['key-direction']);
			if (kd === '0') tls.control_wrap.direction = 'server';
			else if (kd === '1') tls.control_wrap.direction = 'client';
		}
		let ep = {
			type: 'openvpn-client', tag: name, mode: 'tls', network: (net === 'udp') ? 'udp' : 'tcp',
			server: hp_cy_s(p.server), server_port: port,
			on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
			data_ciphers: ciphers, data_ciphers_fallback: fallback,
			auth: substr(trim(hp_cy_s(p.auth)), 0, 24) || 'SHA1',
			tls: tls
		};
		if (length(hp_cy_s(p.username))) { ep.username = hp_cy_s(p.username); ep.password = hp_cy_s(p.password); }
		const hs = int(p['handshake-timeout'] || p['hand-window'] || 0);
		if (hs >= 5 && hs <= 300) ep.handshake_window = hs + 's';
		const mtu = int(p.mtu || p['tun-mtu'] || 0);
		if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
		if (p['comp-lzo'] != null) {
			const c = lc(hp_cy_s(p['comp-lzo']));
			ep.compression_lzo = (c in [ 'no', 'yes', 'adaptive', 'false', 'true' ]) ? ((c === 'false') ? 'no' : ((c === 'true') ? 'yes' : c)) : 'yes';
		}
		return { obj: ep, udp: (net === 'udp') };
	}
	if (t === 'wireguard') {
		let addr = [];
		if (p.ip) push(addr, index(hp_cy_s(p.ip), '/') >= 0 ? hp_cy_s(p.ip) : (hp_cy_s(p.ip) + '/32'));
		if (p.ipv6) push(addr, index(hp_cy_s(p.ipv6), '/') >= 0 ? hp_cy_s(p.ipv6) : (hp_cy_s(p.ipv6) + '/128'));
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])) || !length(addr))
			return { skip: 'wireguard missing keys/ip' };
		let peer = { address: hp_cy_s(p.server), port: port, public_key: hp_cy_s(p['public-key']),
			allowed_ips: (type(p['allowed-ips']) === 'array') ? p['allowed-ips'] : [ '0.0.0.0/0', '::/0' ] };
		if (p['pre-shared-key']) peer.pre_shared_key = hp_cy_s(p['pre-shared-key']);
		if (type(p.reserved) === 'array') peer.reserved = p.reserved;
		let ep = { type: 'wireguard', tag: name, address: addr, private_key: hp_cy_s(p['private-key']), peers: [ peer ] };
		if (int(p.mtu || 0) >= 576) ep.mtu = int(p.mtu);
		return { obj: ep, udp: true };
	}
	if (t === 'socks5' || t === 'http') {
		const tls = (t === 'http' && hp_cy_flag(p.tls));
		if (!length(hp_cy_s(p['dialer-proxy']))) {
			const ui = length(hp_cy_s(p.username)) ? (urlencode(hp_cy_s(p.username)) + ':' + urlencode(hp_cy_s(p.password)) + '@') : '';
			return { link: ((t === 'socks5') ? 'socks5' : (tls ? 'https' : 'http')) + '://' + ui + host + ':' + port + frag, insecure: insecure };
		}
		let o = { type: (t === 'socks5') ? 'socks' : 'http', tag: name, server: hp_cy_s(p.server), server_port: port };
		if (length(hp_cy_s(p.username))) { o.username = hp_cy_s(p.username); o.password = hp_cy_s(p.password); }
		if (tls) o.tls = { enabled: true, server_name: sni, insecure: insecure };
		return { obj: o };
	}
	/* HP_MASQUE_CLASH_IMPORT_V2: WARP MASQUE nodes only; reject incompatible modes. */
	if (t === 'masque') {
		const net = lc(hp_cy_s(p.network || 'quic'));
		if (!(net in ['quic', 'h3', 'h2'])) return { skip: 'MASQUE network unsupported: ' + net };
		if (length(hp_cy_s(p['dialer-proxy']))) return { skip: 'MASQUE dialer-proxy not supported' };
		if (p.udp === false || p.udp === 'false') return { skip: 'MASQUE udp=false cannot be represented safely' };
		const uri = hp_cy_s(p.uri);
		if (length(uri) && uri !== 'https://cloudflareaccess.com' && uri !== 'https://cloudflareaccess.com/')
			return { skip: 'MASQUE non-default URI not supported' };
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])))
			return { skip: 'MASQUE missing private-key/public-key' };
		let addr = [];
		if (length(hp_cy_s(p.ip))) push(addr, hp_cy_s(p.ip));
		if (length(hp_cy_s(p.ipv6))) push(addr, hp_cy_s(p.ipv6));
		if (!length(addr)) return { skip: 'MASQUE missing tunnel address' };
		const q = { privateKey: p['private-key'], publicKey: p['public-key'], ip: join(',', addr),
		            sni: sni, transport: net === 'h2' ? 'h2' : 'h3', scanner: '0',
		            mtu: p.mtu || null, insecure: insecure ? '1' : null };
		return { link: 'masque://' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	return { skip: 'unsupported type ' + t };
}
/* 转换整份订阅：返回 { config: {outbounds, endpoints}（给 hp_mq_expand）, nodes: 链接节点, stats } */
function hp_cy_convert(text, opts) {
	opts = opts || {};
	const y = hp_cy_parse(text);
	let nodes = [], outbounds = [], endpoints = [], names = {}, groups = {}, st = { links: 0, objs: 0, skipped: 0, chained: 0 };
	for (let g in y.groups)
		if (type(g) === 'object' && length(hp_cy_s(g.name))) groups[hp_cy_s(g.name)] = g;
	for (let p in y.proxies)
		if (type(p) === 'object' && length(hp_cy_s(p.name))) names[hp_cy_s(p.name)] = true;
	for (let p in y.proxies) {
		if (type(p) !== 'object') continue;
		const r = hp_cy_proxy(p);
		const name = hp_cy_s(p.name);
		if (r.skip) {
			log(sprintf('Clash YAML: skipping %s (%s).', name || '?', r.skip));
			st.skipped++;
			continue;
		}
		const dp = hp_cy_s(p['dialer-proxy']);
		if (r.link) {
			if (length(dp)) log(sprintf('Clash YAML: %s uses dialer-proxy %s, which share links cannot carry; imported without it.', name, dp));
			push(nodes, { nodetype: 'hp_clash_uri', link: r.link, insecure: r.insecure ? '1' : '0' });
			st.links++;
			continue;
		}
		if (length(dp)) {
			if (r.udp && !opts.udp_chain) {
				log(sprintf('Clash YAML: skipping UDP node %s behind front %s (fronts usually relay TCP only; enable it in subscription options).', name, dp));
				st.skipped++;
				continue;
			}
			r.obj.detour = dp;
			st.chained++;
		}
		if (r.obj.type in [ 'openvpn-client', 'wireguard' ]) push(endpoints, r.obj);
		else push(outbounds, r.obj);
		st.objs++;
	}
	/* dialer-proxy 指向的组：放一个同名 urltest 占位，hp_mq_expand 据此标记“前置是组”，
	 * 生成配置时 HP_CHAIN_DETOUR 用本订阅里的普通节点建「隧道前置」测速组。 */
	let used = {};
	for (let list in [ endpoints, outbounds ])
		for (let o in list)
			if (length(o.detour) && groups[o.detour]) used[o.detour] = true;
	for (let gname in used) {
		const g = groups[gname];
		let members = [];
		for (let m in (type(g.proxies) === 'array' ? g.proxies : []))
			if (names[hp_cy_s(m)]) push(members, hp_cy_s(m));
		push(outbounds, { type: 'urltest', tag: gname, outbounds: members, url: 'https://www.google.com/generate_204', interval: '30m', idle_timeout: '60m' });
	}
	return { config: { outbounds: outbounds, endpoints: endpoints }, nodes: nodes, stats: st, providers: y.providers,
		proxies: length(y.proxies), groups: length(y.groups) };
}
/* HP CLASH YAML end */
__HP_CLASH_YAML__
  cat > "$WORK/clash-yaml-parse.txt" <<'__HP_CLASH_YAML_PARSE__'
	/* HP CLASH YAML parse */
	if (type(uri) === 'object' && uri.nodetype === 'hp_clash_uri') {
		const hp_cyc = parse_uri(uri.link);
		if (hp_cyc && uri.insecure === '1' && hp_cyc.tls === '1') hp_cyc.tls_insecure = '1';
		return hp_cyc;
	}
__HP_CLASH_YAML_PARSE__
  cat > "$WORK/clash-yaml-hook.txt" <<'__HP_CLASH_YAML_HOOK__'
		/* HP CLASH YAML hook */
		if (!parsed_ok && uci.get(uciconfig, ucisubscription, 'hp_clash_yaml') !== '0' && hp_cy_is_yaml(body)) {
			const hp_cy = hp_cy_convert(body, { udp_chain: uci.get(uciconfig, ucisubscription, 'hp_clash_udp_chain') === '1' });
			log(sprintf('Clash/Mihomo YAML: %d proxies, %d groups -> %d share-link nodes, %d tunnel/JSON nodes (%d via front proxy), %d skipped.',
				hp_cy.proxies, hp_cy.groups, hp_cy.stats.links, hp_cy.stats.objs, hp_cy.stats.chained, hp_cy.stats.skipped));
			if (hp_cy.providers)
				log('Clash YAML: proxy-providers are not downloaded; only the inline proxies are imported.');
			nodes = hp_cy.nodes;
			if (length(hp_cy.config.outbounds) || length(hp_cy.config.endpoints)) {
				parsed = hp_cy.config;
				parsed_ok = true;
			}
			hp_payload_format = 'clash-yaml';
		}
__HP_CLASH_YAML_HOOK__
  if ! grep -Fq 'HP CLASH YAML start' "$U"; then
    insert_before_file "$U" 'function parse_uri(uri) {' "$WORK/clash-yaml.uc" || fail 'Clash YAML：订阅解析插入锚点不匹配'
  else
    hp_sync_block "$U" 'HP CLASH YAML start' 'HP CLASH YAML end' "$WORK/clash-yaml.uc" || fail 'Clash YAML：旧版解析代码升级失败（找不到结束标记）'
  fi
  if ! grep -Fq 'HP CLASH YAML parse' "$U"; then
    insert_after_file "$U" 'function parse_uri(uri) {' "$WORK/clash-yaml-parse.txt" || fail 'Clash YAML：节点解析锚点不匹配'
  fi
  if ! grep -Fq 'HP CLASH YAML hook' "$U"; then
    insert_before_file "$U" '		/* HP MASQUE json */' "$WORK/clash-yaml-hook.txt" || fail 'Clash YAML：订阅展开锚点不匹配'
  fi
  if grep -Fq "this HomeProxy URI importer expects V2Ray links or SIP008 JSON." "$U"; then
    replace_once "$U" "Subscription response is Clash/Mihomo YAML; this HomeProxy URI importer expects V2Ray links or SIP008 JSON." "Subscription response is Clash/Mihomo YAML (import switch: subscription settings)." || fail 'Clash YAML：提示文字替换失败'
  fi
  grep -Fq 'HP CLASH YAML end' "$U" || fail 'Clash YAML：订阅解析校验失败'
  if ! grep -Fq 'HP MASQUE options' "$N"; then
    if ! grep -Fq "o.value('masque'" "$N"; then
      printf '%s\n' "o.value('masque', 'MASQUE / 叠加协议');" > "$WORK/masque-ui-value.js"
      mq_ins "$N" before "o[.]value[(][[:space:]]*'vless',[[:space:]]*_[(]'VLESS'[)][)];" "$WORK/masque-ui-value.js" || fail 'MASQUE：节点类型锚点不匹配'
    fi
    mq_ins "$N" before "o[[:space:]]*=[[:space:]]*s[.]option[(][[:space:]]*form[.]Value,[[:space:]]*'address',[[:space:]]*_[(]'Address'[)][)];" "$WORK/masque-ui-options.js" || fail 'MASQUE：节点选项锚点不匹配'
    sed -i -E "s#o\.depends\(\{[[:space:]]*'type':[[:space:]]*'direct',[[:space:]]*'!reverse':[[:space:]]*true[[:space:]]*\}\);#o.depends({'type': /^(direct|masque)\$/, '!reverse': true});#g" "$N" || fail 'MASQUE：地址/端口依赖替换失败'
    mq_ins "$N" after "function parseShareLink[(][[:space:]]*uri,[[:space:]]*features[[:space:]]*[)][[:space:]]*[{]" "$WORK/masque-ui-share.js" || say '警告：MASQUE 节点页“导入分享链接”入口未找到，masque:// 请用订阅导入'
  fi
  # 旧版节点类型名 → 新名（标明支持 OpenVPN / Sing-box 叠加）
  if grep -Fq "o.value('masque', 'MASQUE');" "$N"; then
    replace_once "$N" "o.value('masque', 'MASQUE');" "o.value('masque', 'MASQUE / 叠加协议');" || fail 'MASQUE：节点类型名升级失败'
  fi
  cat > "$WORK/ep-cap.txt" <<'__HP_EP_CAP__'
/* HP_EP_PICK2：MASQUE / WARP / WireGuard 节点每个都是常驻隧道（QUIC 连接 + 用户态网络栈），服务启动时全部建立。
 * 测速组 / 分流节点组里放几十上百个，会把路由器 CPU / 内存拖垮：服务显示“运行中”，但 DNS 和所有连接都超时（国内外全断）。
 * 每个在用的组最多启用 N 个（默认 3：RT-AC42U 只有 256MB 内存；homeproxy.config.hp_tunnel_cap 可改，0 = 不限）。
 * 不是盲选“前 N 个”：先去掉完全相同的重复节点，再按测速记录挑——上次测得通的优先（延迟低的在前），没测过的其次，
 * 测不通的排最后（失败超过 24 小时重新给机会）。测速记录由直连保护 hp_guard.sh 在核心运行时从 Clash API 读取，
 * 存在 /etc/homeproxy/tunnel-health.json。名字带 (CN) / [CN] / 🇨🇳 的、或每日测速测出出口在中国的隧道节点直接排除。
 * 每天凌晨 hp_tunnel_scan.sh 会把所有候选隧道节点分批全部实测一遍（hp_scan_all=1 时这里不限量、也不排除测不通的）。 */
const hp_ep_cap_max = (() => {
	const v = uci.get(uciconfig, ucimain, 'hp_tunnel_cap');
	return (v != null && match('' + v, /^[0-9]+$/)) ? +v : 3;
})();
const hp_tun_health = (() => {
	try {
		const j = json(readfile(HP_DIR + '/tunnel-health.json') || '{}');
		return (type(j) === 'object') ? j : {};
	} catch (e) {
		return {};
	}
})();
const hp_tun_now = time();
/* HP_OVPN_STABLE_PICK：同一测速状态里，本地双跳订阅「🛡稳定」榜的节点先占名额（面板：路由设置 → 隧道节点优先放稳定榜节点） */
const hp_tun_prefer_stable = (uci.get(uciconfig, ucimain, 'hp_ovpn_prefer_stable') !== '0');
const hp_scan_all = uci.get(uciconfig, ucimain, 'hp_scan_all') === '1';
function hp_tun_cn_label(l) {
	return !!match('' + (l || ''), /\([Cc][Nn]\)|（CN）|\[CN\]|🇨🇳|^[ \t]*CN([ \t_|-]|$)/);
}
const hp_tun_state = { tags: {}, spare: {}, keys: {} };
/* 节点指纹：订阅更新后同一个节点 ID 可能换成了别的服务器（VPNGate 名次一变就会这样），旧测速记录不能再套用。
 * 记录里带指纹 k，配置变了指纹就对不上 → 当成没测过。hp_tunnel_health.uc / hp_tunnel_scan.uc 用同样的算法。 */
function hp_tun_fp(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++)
		h = (h * 33 + ord(str, i)) % 4294967296;
	return sprintf('%08x', h);
}
function hp_tun_rec(id, fp) {
	const h = hp_tun_health[id];
	return (type(h) === 'object' && (!length(h.k) || h.k === fp)) ? h : {};
}
const hp_ep_cap_seen = {};
function hp_ep_cap_log(msg) {
	try {
		const t = localtime();
		const fh = require('fs').open(RUN_DIR + '/homeproxy.log', 'a');
		if (fh) {
			fh.write(sprintf('%04d-%02d-%02d %02d:%02d:%02d [DAEMON] %s\n', t.year, t.mon, t.mday, t.hour, t.min, t.sec, msg));
			fh.close();
		}
	} catch (e) {}
	warn('homeproxy: ' + msg + '\n');
}
function hp_tun_rank(h) {
	if (type(h) !== 'object' || !length(h.s))
		return 1;
	if (h.s === 'good')
		return 0;
	if (h.s === 'bad' && hp_tun_now - (+h.t || 0) > 86400)
		return 1;
	return (h.s === 'bad') ? 2 : 1;
}
function hp_tun_key(cfg) {
	let k = [];
	for (let n in sort(keys(cfg))) {
		if (substr(n, 0, 1) === '.' || n === 'label' || n === 'grouphash')
			continue;
		let v = cfg[n];
		if (type(v) === 'array')
			v = join(',', v);
		if (n === 'masque_link')
			v = replace('' + v, /#.*$/, '');
		push(k, n + '=' + v);
	}
	return join('&', k);
}
function hp_ep_cap(list, where) {
	if (type(list) !== 'array')
		return list;
	let tun = [], seen_key = {}, dup = {}, ndup = 0, idx = 0, ncn = 0;
	for (let id in list) {
		const cfg = uci.get_all(uciconfig, id) || {};
		if (!hp_node_is_endpoint(cfg))
			continue;
		const key = hp_tun_key(cfg), fp = hp_tun_fp(key);
		hp_tun_state.keys[id] = fp;
		const hc = hp_tun_rec(id, fp);
		if (hp_tun_cn_label(cfg.label) ||
		    (!hp_scan_all && hc.s === 'cn' && hp_tun_now - (+hc.t || 0) < 7 * 86400)) {
			dup[id] = true;
			ncn++;
			continue;
		}
		if (seen_key[key]) {
			dup[id] = true;
			ndup++;
			continue;
		}
		seen_key[key] = true;
		push(tun, { id: id, r: hp_tun_rank(hc), d: +hc.d || 99999, i: idx++,
			p: (hp_tun_prefer_stable && match('' + (cfg.label || ''), /稳定#[0-9]/)) ? 0 : 1 });
	}
	if (!length(tun) && !ndup && !ncn)
		return list;
	sort(tun, (a, b) => (a.r - b.r) || (a.p - b.p) || ((a.r === 0) ? (a.d - b.d) : 0) || (a.i - b.i));
	const max = (hp_scan_all || !hp_ep_cap_max) ? length(tun) : hp_ep_cap_max;
	/* 测不通的不占名额：有测得通 / 没测过的、或组里还有别的（非隧道）节点时，测不通的一个都不启用；
	   只有组里除此之外什么都没有时才留 1 个，免得整个组变空 */
	let others = 0;
	for (let id in list) {
		const c = uci.get_all(uciconfig, id) || {};
		if (c.type && !hp_node_is_endpoint(c))
			others++;
	}
	let usable = 0;
	for (let x in tun) if (x.r < 2) usable++;
	let keep = {}, cnt = [ 0, 0, 0 ], spare = 0, n = 0;
	for (let j = 0; j < length(tun); j++) {
		const allow = hp_scan_all || tun[j].r < 2 || (!usable && !others && n === 0);
		if (n < max && allow) {
			keep[tun[j].id] = true;
			cnt[tun[j].r]++;
			n++;
			hp_tun_state.tags[node_out_tag(tun[j].id)] = tun[j].id;
		} else if (tun[j].r < 2)
			spare++;
	}
	hp_tun_state.spare[where] = spare;
	let out = [];
	for (let id in list) {
		if (dup[id])
			continue;
		const cfg = uci.get_all(uciconfig, id) || {};
		if (hp_node_is_endpoint(cfg) && !keep[id])
			continue;
		push(out, id);
	}
	try {
		writefile(RUN_DIR + '/hp-tunnels.json', sprintf('%J', hp_tun_state));
	} catch (e) {}
	const skipped = length(tun) - (cnt[0] + cnt[1] + cnt[2]);
	if ((skipped || ndup || ncn) && !hp_ep_cap_seen[where] && !hp_scan_all) {
		hp_ep_cap_seen[where] = true;
		hp_ep_cap_log(sprintf('%s：%d 个 MASQUE/WARP/WireGuard/OpenVPN 隧道节点（完全重复的 %d 个已去掉，出口在中国 / 名字带 CN 的 %d 个已排除），按测速记录启用 %d 个：测得通 %d、没测过 %d、测不通 %d；其余 %d 个跳过（上限 hp_tunnel_cap=%d）。',
			where, length(tun), ndup, ncn, cnt[0] + cnt[1] + cnt[2], cnt[0], cnt[1], cnt[2], skipped, hp_ep_cap_max));
	}
	return out;
}
if (main_node === 'urltest')
	main_urltest_nodes = hp_ep_cap(main_urltest_nodes, '主节点自动测速组');
else if (main_node === 'fallback')
	main_fallback_nodes = hp_ep_cap(main_fallback_nodes, '主节点故障转移组');
else if (main_node === 'balancer')
	main_balancer_nodes = hp_ep_cap(main_balancer_nodes, '主节点负载均衡组');
/* HP_EP_PICK2 end */

__HP_EP_CAP__
  cat > "$WORK/ep-cap-vnl.txt" <<'__HP_EP_CAP_VNL__'
/* HP_EP_CAP：分流规则的测速 / 故障转移 / 负载均衡组同样限制隧道节点数量 */
function valid_node_list(list) {
	return hp_ep_cap(hp_vnl_raw(list), '分流规则节点组');
}

__HP_EP_CAP_VNL__
  # 旧版 HP_EP_CAP / HP_EP_CAP2（盲选前 N 个）→ 换成 HP_EP_PICK（去重 + 按测速记录挑）
  if grep -Fq 'function hp_vnl_raw(list)' "$G" && ! grep -Fq 'HP_EP_PICK2 end' "$G"; then
    _t="$WORK/epcap-old.$$"
    awk '
      !skip && !found && (index($0, "/* HP_EP_CAP：MASQUE / WARP / WireGuard") == 1 || index($0, "/* HP_EP_CAP2：MASQUE / WARP / WireGuard") == 1 || index($0, "/* HP_EP_PICK：MASQUE / WARP / WireGuard") == 1) { skip = 1; found = 1; next }
      skip { if (index($0, "main_balancer_nodes = hp_ep_cap(main_balancer_nodes")) { skip = 2 } ; if (skip == 2 && $0 == "") { skip = 0 } ; next }
      { print }
      END { if (!found || skip) exit 49 }' "$G" > "$_t" || { rm -f "$_t"; fail 'HP_EP_CAP：旧版限流代码块没找全，无法升级'; }
    cat "$_t" > "$G"; rm -f "$_t"
    insert_before_file "$G" '/* Main outbounds */' "$WORK/ep-cap.txt" || fail 'HP_EP_CAP：主节点组锚点不匹配'
  fi
  if ! grep -Fq 'function hp_vnl_raw(list)' "$G"; then
    replace_once "$G" "const main_fallback_nodes = normalizeList(" "let main_fallback_nodes = normalizeList(" || fail 'HP_EP_CAP：故障转移列表锚点不匹配'
    replace_once "$G" "const main_balancer_nodes = normalizeList(" "let main_balancer_nodes = normalizeList(" || fail 'HP_EP_CAP：负载均衡列表锚点不匹配'
    insert_before_file "$G" '/* Main outbounds */' "$WORK/ep-cap.txt" || fail 'HP_EP_CAP：主节点组锚点不匹配'
    replace_once "$G" "function valid_node_list(list) {" "function hp_vnl_raw(list) {" || fail 'HP_EP_CAP：分流节点组锚点不匹配'
    insert_before_file "$G" 'function app_rule_label(cfg) {' "$WORK/ep-cap-vnl.txt" || fail 'HP_EP_CAP：分流节点组插入锚点不匹配'
  fi
  hp_sync_block "$G" '/* HP_EP_PICK2：' '/* HP_EP_PICK2 end */' "$WORK/ep-cap.txt" || fail 'HP_EP_CAP：旧版隧道限流代码块升级失败'
  cat > "$WORK/chain-detour.txt" <<'__HP_CHAIN_DETOUR__'
/* HP_CHAIN_DETOUR_V1: wire front-proxy detour for stacked OpenVPN / Sing-box chained nodes */
if (length(keys(hp_chain_meta))) {
	config.outbounds = config.outbounds || [];
	config.endpoints = config.endpoints || [];
	let emitted_tags = {}, main_members = {};
	for (let o in config.outbounds) {
		if (o && length(o.tag)) emitted_tags[o.tag] = true;
		if (o && o.tag === 'main-out' && type(o.outbounds) === 'array')
			for (let m in o.outbounds) main_members[m] = true;
	}
	for (let e in config.endpoints)
		if (e && length(e.tag)) emitted_tags[e.tag] = true;

	let label_to_id = {}, gh_fronts = {}, all_fronts = [];
	uci.foreach(uciconfig, ucinode, (ncfg) => {
		const nid = ncfg['.name'];
		if (length(ncfg.label)) label_to_id[ncfg.label] = nid;
		if (hp_node_is_endpoint(ncfg)) return;
		if (ncfg.type === 'masque' && length(ncfg.masque_json)) {
			let mj = null;
			try { mj = json(ncfg.masque_json); } catch (e) { mj = null; }
			if (!mj || length(mj.detour)) return;
		}
		const gh = ncfg.grouphash || 'manual';
		gh_fronts[gh] = gh_fronts[gh] || [];
		push(gh_fronts[gh], nid);
		push(all_fronts, nid);
	});

	let built_front_groups = {}, hp_front_names = {}, hp_front_n = 0;
	/* HP_FRONT_IV / HP_URLTEST_INTERVAL_30M：隧道前置测速统一 30 分钟、空闲 60 分钟停测；
	 * 旧 UCI 里填的短间隔不再生效（省 CF 请求额度），idle_timeout 必须 ≥ interval。 */
	const hp_front_iv = 30;
	/* 组名用中文（Clash 面板「组」里直接显示）：全部订阅共用的叫「隧道前置-全部订阅」，按订阅分的依次叫「隧道前置」「隧道前置2」… */
	const hp_front_tag = function(key) {
		if (!hp_front_names[key])
			hp_front_names[key] = (key === 'any') ? '隧道前置-全部订阅' : ('隧道前置' + (hp_front_n++ ? hp_front_n : ''));
		return hp_front_names[key];
	};
	const ensure_node_emitted = function(nid) {
		const ntag = node_out_tag(nid);
		if (!emitted_tags[ntag]) {
			const ncfg = uci.get_all(uciconfig, nid);
			if (ncfg) {
				const gen = hp_node_is_endpoint(ncfg) ? generate_endpoint(ncfg) : generate_outbound(ncfg);
				if (gen) {
					if (hp_node_is_endpoint(ncfg)) push(config.endpoints, gen);
					else push(config.outbounds, gen);
					emitted_tags[ntag] = true;
				}
			}
		}
		return emitted_tags[ntag] ? ntag : null;
	};

	for (let item in [ ...config.endpoints, ...config.outbounds ]) {
		if (!item || !length(item.detour)) continue;
		delete item.routing_mark;
		if (emitted_tags[item.detour] && item.detour !== item.tag) continue;
		if (label_to_id[item.detour]) {
			const t = ensure_node_emitted(label_to_id[item.detour]);
			if (t && t !== item.tag) { item.detour = t; continue; }
		}
		const meta = hp_chain_meta[item.tag] || {};
		const gh = meta.grouphash || 'auto';
		const fg_key = length(gh_fronts[gh] || []) ? gh : 'any';
		const cand_ids = (fg_key === 'any') ? all_fronts : gh_fronts[gh];
		if (length(cand_ids)) {
			const fg_tag = hp_front_tag(fg_key);
			if (!built_front_groups[fg_tag]) {
				let ftags = [];
				for (let j = 0; j < length(cand_ids) && length(ftags) < 16; j++) {
					const t = ensure_node_emitted(cand_ids[j]);
					if (t && t !== item.tag) push(ftags, t);
				}
				if (length(ftags)) {
					push(config.outbounds, {
						type: 'urltest',
						tag: fg_tag,
						outbounds: ftags,
						url: 'https://www.gstatic.com/generate_204',
						interval: hp_front_iv + 'm',
						tolerance: 80,
						idle_timeout: '60m'
					});
					emitted_tags[fg_tag] = true;
					built_front_groups[fg_tag] = true;
				}
			}
			if (emitted_tags[fg_tag]) { item.detour = fg_tag; continue; }
		}
		if (emitted_tags['main-out'] && item.tag !== 'main-out' && !main_members[item.tag]) {
			item.detour = 'main-out';
			continue;
		}
		delete item.detour;
		if (length(self_mark)) item.routing_mark = int(self_mark);
	}
}
/* HP_CHAIN_DETOUR end */
__HP_CHAIN_DETOUR__
  if ! grep -Fq 'HP_CHAIN_DETOUR_V1' "$G"; then
    insert_before_file "$G" "system('mkdir -p ' + RUN_DIR);" "$WORK/chain-detour.txt" || fail 'MASQUE：链式前置注入锚点不匹配'
  else
    hp_sync_block "$G" 'HP_CHAIN_DETOUR_V1' 'HP_CHAIN_DETOUR end' "$WORK/chain-detour.txt" '}' || fail 'MASQUE：旧版链式前置代码块升级失败'
  fi
  # HP_OVPN_RELAY_V1：OpenVPN 端点经 VLESS/WS 前置时 hiddify-core 读超时不可用 → 本机 socks 中转（必须排在链式前置之后）
  cat > "$WORK/ovpn-relay.txt" <<'__HP_OVPN_RELAY__'
/* HP_OVPN_RELAY_V1: hiddify-core 的 openvpn-client（sing-openvpn）握手和保活都靠 SetReadDeadline；
 * VLESS/WS 这类前置连接调用 SetReadDeadline 直接返回 invalid argument → 刚发完 TLS 就
 * “use of closed network connection”，所有 OpenVPN 端点都连不上。
 * 处理：每个前置目标开一个仅本机的 socks 中转（socks 出站拿到的是普通 TCP 连接，支持读超时），
 * 端点 detour 改走这个中转，中转入站再按规则交给原来的前置（组）。
 * 前置是测速组时，中转改用去掉“只放行 443”前置（默认按名字 CFAPEX1.6 排除）的新组。
 * 另外：VPNGate 偶发 AUTH_FAILED 时默认 auth_retry=none 会把端点永久停掉 → 默认改成 nointeract（自动重试）。 */
if (type(config.endpoints) == 'array' && length(config.endpoints)) {
	let hp_ovr_used = {}, hp_ovr_type = {}, hp_ovr_obj = {}, hp_ovr_map = {}, hp_ovr_rules = [], hp_ovr_n = 0, hp_ovr_port = 5350;
	let hp_ovr_self = {}, hp_ovr_copies = {};
	/* 面板「客户端设置 → 路由设置 → OpenVPN 前置本机中转」：hp_ovpn_relay=0 关闭（核心已打 HP_OVPN_DEADLINE 补丁时可以关） */
	const hp_ovr_off = uci.get(uciconfig, 'config', 'hp_ovpn_relay') === '0';
	config.inbounds = config.inbounds || [];
	config.outbounds = config.outbounds || [];
	for (let i in config.inbounds) if (i && i.listen_port) hp_ovr_used[i.listen_port] = true;
	for (let o in config.outbounds) if (o && length(o.tag)) { hp_ovr_type[o.tag] = o.type; hp_ovr_obj[o.tag] = o; }
	for (let e in config.endpoints) if (e && length(e.tag)) hp_ovr_type[e.tag] = e.type;
	for (let e in config.endpoints) {
		if (!e || e.type != 'openvpn-client') continue;
		/* VPNGate（SoftEther）偶尔回 AUTH_FAILED，默认 auth_retry=none 会让端点永久停掉，改成自动重试 */
		if (!length(e.auth_retry)) e.auth_retry = 'nointeract';
		if (hp_ovr_off || !length(e.detour)) continue;
		if (!match(e.network || '', /^tcp/)) continue;
		const tgt = e.detour, tt = hp_ovr_type[tgt];
		if (!tt || tt == 'direct' || tt == 'block' || hp_ovr_self[tgt]) continue;
		if (!hp_ovr_map[tgt]) {
			while (hp_ovr_used[hp_ovr_port]) hp_ovr_port++;
			hp_ovr_used[hp_ovr_port] = true;
			const n = hp_ovr_n++;
			push(config.inbounds, { type: 'socks', tag: 'hp-ovr-in-' + n, listen: '127.0.0.1', listen_port: hp_ovr_port });
			const obtag = 'OpenVPN本机中转' + (n ? (n + 1) : '');
			hp_ovr_self[obtag] = true;
			let ob = { type: 'socks', tag: obtag, server: '127.0.0.1', server_port: hp_ovr_port, version: '5' };
			if (length(self_mark)) ob.routing_mark = int(self_mark);
			push(config.outbounds, ob);
			/* 前置是测速组时另建一个去掉“只放行 443”前置的组：这类前置（如 CFAPEX1.6）测 google.com:443 延迟最低、
			 * 会被选中，但 VPNGate 的 995/1959 等端口全被它掐断。测速记录是按节点全局共享的，没法用别的测速地址
			 * 区分，只能按名字排除：uci homeproxy.config.hp_ovpn_front_exclude（空格/逗号分隔，默认 CFAPEX1.6）。 */
			let rt = tgt;
			const g = hp_ovr_obj[tgt];
			if (g && g.type == 'urltest' && type(g.outbounds) == 'array' && length(g.outbounds) > 1) {
				let ex = uci.get(uciconfig, 'config', 'hp_ovpn_front_exclude');
				if (ex == null) ex = 'CFAPEX1.6';
				const pats = filter(split(type(ex) == 'array' ? join(' ', ex) : ('' + ex), /[ ,;|]+/), (x) => length(x));
				const keep = filter(g.outbounds, (t) => {
					for (let x in pats) if (index(lc(t), lc(x)) >= 0) return false;
					return true;
				});
				if (length(keep) && length(keep) < length(g.outbounds)) {
					rt = tgt + '-OpenVPN用';
					let ng = { ...g, tag: rt, outbounds: keep };
					push(config.outbounds, ng);
					hp_ovr_self[rt] = true;
					hp_ovr_copies[rt] = tgt;
				}
			}
			push(hp_ovr_rules, { inbound: 'hp-ovr-in-' + n, action: 'route', outbound: rt });
			hp_ovr_map[tgt] = obtag;
		}
		e.detour = hp_ovr_map[tgt];
		delete e.routing_mark;
	}
	/* 原测速组只剩 OpenVPN 在用、现在都改走中转了 → 删掉原组，去掉排除前置的新组接管原名（面板里不再出现两个几乎一样的组） */
	for (let rt in keys(hp_ovr_copies)) {
		const src = hp_ovr_copies[rt];
		let used = false;
		for (let x in [ ...config.endpoints, ...config.outbounds ]) {
			if (!x || x.tag === rt || x.tag === src) continue;
			if (x.detour === src || (type(x.outbounds) == 'array' && index(x.outbounds, src) >= 0)) { used = true; break; }
		}
		const rr = (config.route || {}).rules || [];
		for (let r in rr) if (r && r.outbound === src) used = true;
		if ((config.route || {}).final === src) used = true;
		for (let d in ((config.dns || {}).servers || [])) if (d && d.detour === src) used = true;
		if (used) continue;
		config.outbounds = filter(config.outbounds, (o) => !(o && o.tag === src));
		for (let o in config.outbounds) if (o && o.tag === rt) o.tag = src;
		for (let r in hp_ovr_rules) if (r.outbound === rt) r.outbound = src;
	}
	if (length(hp_ovr_rules)) {
		config.route = config.route || {};
		config.route.rules = [ ...hp_ovr_rules, ...(config.route.rules || []) ];
	}
}
/* HP_OVPN_RELAY end */
__HP_OVPN_RELAY__
  if ! grep -Fq 'HP_OVPN_RELAY_V1' "$G"; then
    insert_before_file "$G" "system('mkdir -p ' + RUN_DIR);" "$WORK/ovpn-relay.txt" || fail 'OpenVPN 中转：注入锚点不匹配'
  else
    hp_sync_block "$G" 'HP_OVPN_RELAY_V1' 'HP_OVPN_RELAY end' "$WORK/ovpn-relay.txt" || fail 'OpenVPN 中转：旧版代码块升级失败'
  fi
  grep -Fq 'HP_OVPN_RELAY end' "$G" || fail 'OpenVPN 中转：生成器校验失败'
  # HP_OVPN_AUTO_V1：分流规则节点新增「OpenVPN 自动测速组」——生成配置时现场收集全部 OpenVPN 节点，订阅更新后自动同步
  cat > "$WORK/ovpn-auto.txt" <<'__HP_OVPN_AUTO__'
/* HP_OVPN_AUTO_V1：分流规则的节点选「OpenVPN 自动测速组」（node=hp-ovpn-auto）时，生成配置那一刻现场收集
 * 全部 OpenVPN 节点（订阅更新增删节点后自动同步，不用改 uci），几条规则共用一个测速组 hp-ovpn-auto-ut。
 * 面板选项：
 *   规则里「OpenVPN 全部不可用时退回主节点」hp_ovpn_fallback（默认开）：开 → 用 hp-ovpn-auto-out = 故障转移[测速组, 主节点]；
 *   客户端设置 → 路由设置：hp_ovpn_auto_interval 测速间隔（秒，统一 1800=30 分钟，旧短间隔不再生效）、hp_ovpn_auto_tolerance 容差（毫秒，默认 150）。
 * 主节点 main-out 永远不放 OpenVPN 节点（订阅拉取另走本机混合入口经主代理组）。节点仍经 hp_ep_cap 去重 / 排除 CN / 限量。
 * 每次生成都在 /var/run/homeproxy/homeproxy.log 写一行结果（找到几个、启用几个、或为什么退回主节点）。 */
let hp_ovpn_auto_ut = null;
/* Clash 面板「组」里显示的中文组名（hp-netq / set-ovpn-auto-rules.sh 也按这两个名字找） */
const HP_OVPN_UT_TAG = 'OpenVPN自动测速组', HP_OVPN_OUT_TAG = 'OpenVPN故障转移组';
function hp_ovpn_auto_ids() {
	let ids = [];
	uci.foreach(uciconfig, ucinode, (n) => {
		if (n.type !== 'masque')
			return;
		const o = hp_masque_node(n, 'probe');
		if (type(o) === 'object' && o.type === 'openvpn-client')
			push(ids, n['.name']);
	});
	return ids;
}
function hp_ovpn_auto_outbound(cfg) {
	if (hp_ovpn_auto_ut == null) {
		const all = hp_ovpn_auto_ids();
		hp_tun_state.ovpn = HP_OVPN_UT_TAG;	/* 自动补充（hp_tunnel_health.uc）按这个组名检查 */
		const ids = hp_ep_cap(hp_vnl_raw(all), '分流规则 OpenVPN 自动测速组');
		if (!length(ids)) {
			hp_ovpn_auto_ut = '';
			hp_ep_cap_log(length(all) ?
				sprintf('分流规则 OpenVPN 自动测速组：%d 个 OpenVPN 节点全部被排除（重复 / 出口在中国 / 名字带 CN，详见上一行），用到它的规则改走主节点。', length(all)) :
				'分流规则 OpenVPN 自动测速组：当前没有 OpenVPN 节点，用到它的规则改走主节点。');
		} else {
			hp_ovpn_auto_ut = HP_OVPN_UT_TAG;
			const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
			if (!outbound_tag_defined(hp_ovpn_auto_ut))
				push(config.outbounds, {
					type: 'urltest',
					tag: hp_ovpn_auto_ut,
					outbounds: map(ids, (k) => node_out_tag(k)),
					url: 'https://www.youtube.com/generate_204',
					interval: '30m', idle_timeout: '60m' /* HP_URLTEST_INTERVAL_30M */,
					tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
				});
			for (let id in ids)
				add_node_outbound(id);
			hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组：找到 %d 个 OpenVPN 节点，启用 %d 个（组名：%s）。', length(all), length(ids), HP_OVPN_UT_TAG));
		}
	}
	if (!length(hp_ovpn_auto_ut))
		return main_out_tag;
	if (cfg.hp_ovpn_fallback === '0')
		return hp_ovpn_auto_ut;
	if (!outbound_tag_defined(HP_OVPN_OUT_TAG))
		push(config.outbounds, {
			type: 'fallback',
			tag: HP_OVPN_OUT_TAG,
			outbounds: [ hp_ovpn_auto_ut, main_out_tag ],
			blacklist_timeout: '2m'
		});
	return HP_OVPN_OUT_TAG;
}
/* HP_OVPN_GRP_V1：按内容分开的 OpenVPN 测速组（面板：客户端设置 → 路由设置 →「多个 OpenVPN 自动测速组」）。
 * 分流规则节点选 hp-ovpn-auto-1/2/3 → 各自的测速组「OpenVPN自动测速组-名称」（规则开了退回主节点时外面再套「OpenVPN故障转移组-名称」）。
 * 每组按「订阅」（节点的 grouphash）或「名称关键字」（节点名里含有）挑 OpenVPN 节点；
 * 两样都没填的组 = 其它组没挑走的 OpenVPN 节点（默认「家宽」就是这样：视频、双跳挑剩下的）。关键字填 - 表示不按关键字。
 * 组关掉、或一个节点都没挑到时，这条规则改用原来的「OpenVPN 自动测速组」（全部 OpenVPN 节点），不会断。
 * 每组单独受「隧道节点上限」限制；节点都是用到才连（on_demand），没被选中的组不建。 */
const HP_OVPN_GRP_DEF = [ null, { name: '家宽', kw: '' }, { name: '视频', kw: 'YT YouTube 油管 视频' }, { name: '双跳', kw: '纯净# 速度# 稳定# 在线# 评分# 延迟#' } ];
let hp_ovpn_grp_ut = {}, hp_ovpn_grp_tags = {}, hp_ovpn_all_ids = null;
function hp_ovpn_grp_conf(i) {
	const g = (k) => uci.get(uciconfig, ucimain, 'hp_ovpn_g' + i + '_' + k);
	const on = (uci.get(uciconfig, ucimain, 'hp_ovpn_groups') !== '0') && (g('on') !== '0');
	const name = trim('' + (g('name') || '')) || HP_OVPN_GRP_DEF[i].name;
	let subs = g('sub');
	subs = (type(subs) === 'array') ? subs : (length(subs) ? split('' + subs, /[ ,]+/) : []);
	let kwv = g('kw');
	if (kwv == null) kwv = HP_OVPN_GRP_DEF[i].kw;
	const kw = filter(split(lc('' + kwv), /[ ,，、;|]+/), (x) => length(x) && x !== '-');
	let sm = {};
	for (let h in subs) if (match(h, /^[0-9a-f]{32}$/)) sm[h] = true;
	return { i: i, on: on, name: name, subs: sm, kw: kw, filt: (length(keys(sm)) > 0 || length(kw) > 0) };
}
function hp_ovpn_grp_hit(c, n) {
	if (c.subs[n.gh]) return true;
	for (let k in c.kw) if (index(n.lb, k) >= 0) return true;
	return false;
}
function hp_ovpn_grp_pick(i) {
	if (hp_ovpn_all_ids == null) hp_ovpn_all_ids = hp_ovpn_auto_ids();
	const confs = map([ 1, 2, 3 ], (k) => hp_ovpn_grp_conf(k)), c = confs[i - 1];
	let out = [];
	for (let id in hp_ovpn_all_ids) {
		const n = { lb: lc('' + (uci.get(uciconfig, id, 'label') || '')), gh: '' + (uci.get(uciconfig, id, 'grouphash') || '') };
		if (c.filt) {
			if (hp_ovpn_grp_hit(c, n)) push(out, id);
			continue;
		}
		let taken = false;
		for (let o in confs) if (o.i !== i && o.on && o.filt && hp_ovpn_grp_hit(o, n)) { taken = true; break; }
		if (!taken) push(out, id);
	}
	return out;
}
/* HP_OVPN_BAK_V1：每个测速组可以单独选「备用节点」（路由设置 → 测速组 N：备用节点，hp_ovpn_gN_bak，可选任意节点，例如 MASQUE / WARP）。
 * 备用节点自成一个自动测速组「OpenVPN备用节点组-名称」。HP_OVPN_BAK_UT_V1 起：主组和备用组一起测速选快的
 * （「OpenVPN主备测速组-名称」），两个组都判死才退主节点（规则开了「退回主节点」时）；规则关了退回主节点
 * 就只在主组 + 备用组之间选快的。没选备用节点 = 照旧。 */
let hp_ovpn_bak_ut = {};
const HP_OVPN_BAK_TAG = 'OpenVPN备用节点组';
function hp_ovpn_bak_outbound(i) {
	if (hp_ovpn_bak_ut[i] != null)
		return hp_ovpn_bak_ut[i];
	hp_ovpn_bak_ut[i] = '';
	let bak = uci.get(uciconfig, ucimain, 'hp_ovpn_g' + i + '_bak');
	bak = (type(bak) === 'array') ? bak : (length(bak) ? split('' + bak, /[ ,]+/) : []);
	let want = [];
	for (let id in bak) {
		const cfg = uci.get_all(uciconfig, id);
		if (type(cfg) === 'object' && cfg['.type'] === ucinode && cfg.enabled !== '0')
			push(want, id);
	}
	if (!length(want))
		return '';
	const c = hp_ovpn_grp_conf(i), where = '分流规则 OpenVPN 自动测速组-' + c.name + ' 备用节点';
	const ids = hp_ep_cap(hp_vnl_raw(want), where);
	if (!length(ids)) {
		hp_ep_cap_log(sprintf('%s：选了 %d 个备用节点但全部被排除（重复 / 出口在中国 / 不可用），这一组挂了只能退回主节点。', where, length(want)));
		return '';
	}
	let tag = HP_OVPN_BAK_TAG + '-' + c.name;
	if (outbound_tag_defined(tag)) tag += i;
	const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
	push(config.outbounds, {
		type: 'urltest',
		tag: tag,
		outbounds: map(ids, (k) => node_out_tag(k)),
		url: 'https://cp.cloudflare.com/generate_204',
		interval: '30m', idle_timeout: '60m' /* HP_URLTEST_INTERVAL_30M */,
		tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
	});
	for (let id in ids)
		add_node_outbound(id);
	hp_ovpn_bak_ut[i] = tag;
	hp_ep_cap_log(sprintf('%s：选了 %d 个，启用 %d 个（组名：%s）。这一组的 OpenVPN 全挂了先切到它们。', where, length(want), length(ids), tag));
	return tag;
}
function hp_ovpn_grp_outbound(cfg) {
	const i = +substr(cfg.node, 13);
	if (!(i >= 1 && i <= 3))
		return hp_ovpn_auto_outbound(cfg);
	if (hp_ovpn_grp_ut[i] == null) {
		const c = hp_ovpn_grp_conf(i);
		hp_ovpn_grp_ut[i] = '';
		if (!c.on)
			hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：已关，用到它的规则改用全部 OpenVPN 节点的测速组。', c.name));
		else {
			const picked = hp_ovpn_grp_pick(i), where = '分流规则 OpenVPN 自动测速组-' + c.name;
			const ids = length(picked) ? hp_ep_cap(hp_vnl_raw(picked), where) : [];
			if (!length(ids))
				hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：%s，用到它的规则改用全部 OpenVPN 节点的测速组。', c.name,
					length(picked) ? sprintf('挑到 %d 个但全部被排除（重复 / 出口在中国）', length(picked)) :
					(c.filt ? '按订阅 / 关键字一个 OpenVPN 节点都没挑到' : '其它组挑剩下的 OpenVPN 节点一个都没有')));
			else {
				let tag = HP_OVPN_UT_TAG + '-' + c.name;
				if (hp_ovpn_grp_tags[tag] || outbound_tag_defined(tag)) tag += i;
				hp_ovpn_grp_tags[tag] = i;
				const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
				push(config.outbounds, {
					type: 'urltest',
					tag: tag,
					outbounds: map(ids, (k) => node_out_tag(k)),
					url: 'https://www.google.com/generate_204',
					interval: '30m', idle_timeout: '60m' /* HP_URLTEST_INTERVAL_30M */,
					tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
				});
				for (let id in ids)
					add_node_outbound(id);
				if (type(hp_tun_state.ovpn_groups) !== 'array') hp_tun_state.ovpn_groups = [];
				push(hp_tun_state.ovpn_groups, { tag: tag, where: where });	/* 自动补充按组分别检查 */
				try { writefile(RUN_DIR + '/hp-tunnels.json', sprintf('%J', hp_tun_state)); } catch (e) {}
				hp_ovpn_grp_ut[i] = tag;
				hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：%s挑到 %d 个 OpenVPN 节点，启用 %d 个（组名：%s）。', c.name,
					c.filt ? '' : '（其它组挑剩下的）', length(picked), length(ids), tag));
			}
		}
	}
	const ut = hp_ovpn_grp_ut[i];
	if (!length(ut))
		return hp_ovpn_auto_outbound(cfg);
	const bk = hp_ovpn_bak_outbound(i), nomain = (cfg.hp_ovpn_fallback === '0');
	if (nomain && !length(bk))
		return ut;
	/* HP_OVPN_BAK_UT_V1：选了备用节点时，主组和备用组先一起测速选快的（组名「OpenVPN主备测速组-名称」，
	 * 备用从全灭替补变轮换主力）；两个组都判死，才轮到外层故障转移退主节点。没选备用 = 照旧。
	 * 比的是两个组各自当前选中节点的延迟（组测自己的成员，外层不混编节点），容差沿用测速组容差压来回跳。 */
	let head = ut;
	if (length(bk)) {
		const pt = 'OpenVPN主备测速组' + substr(ut, length(HP_OVPN_UT_TAG));
		if (!outbound_tag_defined(pt)) {
			const iv2 = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl2 = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
			push(config.outbounds, {
				type: 'urltest',
				tag: pt,
				outbounds: [ ut, bk ],
				url: 'https://www.gstatic.com/generate_204',
				interval: '30m', idle_timeout: '60m' /* HP_URLTEST_INTERVAL_30M */,
				tolerance: match('' + (tl2 || ''), /^[0-9]+$/) ? +tl2 : 150
			});
			hp_ep_cap_log(sprintf('%s 与备用组一起测速选快的（组名：%s）。', ut, pt));
		}
		head = pt;
		if (nomain)
			return head;
	}
	const ft = HP_OVPN_OUT_TAG + substr(ut, length(HP_OVPN_UT_TAG));
	if (!outbound_tag_defined(ft)) {
		push(config.outbounds, {
			type: 'fallback',
			tag: ft,
			outbounds: [ head, main_out_tag ],
			blacklist_timeout: '2m'
		});
	}
	return ft;
}
/* HP_OVPN_AUTO end */

__HP_OVPN_AUTO__
  printf '%s\n' "	if (cfg.node === 'hp-ovpn-auto') return hp_ovpn_auto_outbound(cfg); /* HP_OVPN_AUTO_HOOK */" > "$WORK/ovpn-auto-hook.txt"
  if ! grep -Fq 'HP_OVPN_AUTO_V1' "$G"; then
    insert_before_file "$G" 'function app_rule_label(cfg) {' "$WORK/ovpn-auto.txt" || fail 'OpenVPN 自动测速组：生成器插入锚点不匹配'
  else
    hp_sync_block "$G" 'HP_OVPN_AUTO_V1' 'HP_OVPN_AUTO end' "$WORK/ovpn-auto.txt" || fail 'OpenVPN 自动测速组：旧版代码块升级失败'
  fi
  if ! grep -Fq 'HP_OVPN_AUTO_HOOK' "$G"; then
    insert_after_file "$G" 'function app_rule_outbound(cfg) {' "$WORK/ovpn-auto-hook.txt" || fail 'OpenVPN 自动测速组：分流出站锚点不匹配'
  fi
  grep -Fq 'HP_OVPN_AUTO end' "$G" && grep -Fq 'HP_OVPN_AUTO_HOOK' "$G" || fail 'OpenVPN 自动测速组：生成器校验失败'
  # HP_OVPN_GRP_V1：分流规则节点 hp-ovpn-auto-1/2/3（家宽 / 视频 / 双跳 等多个测速组）
  printf '%s\n' "	if (match(cfg.node || '', /^hp-ovpn-auto-[0-9]\$/)) return hp_ovpn_grp_outbound(cfg); /* HP_OVPN_GRP_HOOK */" > "$WORK/ovpn-grp-hook.txt"
  if ! grep -Fq 'HP_OVPN_GRP_HOOK' "$G"; then
    insert_after_file "$G" 'function app_rule_outbound(cfg) {' "$WORK/ovpn-grp-hook.txt" || fail 'OpenVPN 多个测速组：分流出站锚点不匹配'
  fi
  grep -Fq 'function hp_ovpn_grp_outbound' "$G" && grep -Fq 'HP_OVPN_GRP_HOOK' "$G" || fail 'OpenVPN 多个测速组：生成器校验失败'
  # HP_RULE_SEL_V1：Clash 面板按规则显示切换组（路由设置 → hp_rule_sel，默认开）
  cat > "$WORK/rule-sel.txt" <<'__HP_RULE_SEL__'
/* HP_RULE_SEL_V1：分流规则的节点选了「OpenVPN 自动测速组」（含 -家宽 / -视频 / -双跳）时，Clash 面板里给这条规则一张自己的卡片
 * 「规则·规则名」（selector）：卡片里第一个是原来的自动组（默认就用它：自动选最快、挂了切备用），后面直接是这条规则能用的
 * 节点（测速组的 OpenVPN 节点、备用节点、规则里另外挑的节点），各自显示延迟；点某个节点 = 这条规则固定用它，点回第一个恢复自动。
 * 不多建测速组、不多测速。手动选的记在缓存文件里，重启 / 更新订阅后还在。路由设置 →「Clash 面板按规则显示」（hp_rule_sel，'0' = 关）。 */
const HP_RULE_SEL_NAMES = { youtube: '油管视频', ai_noncn: 'AI 服务（非大陆）', github: '代码托管', cloudflare: '奈飞与CF网络', google: '谷歌', telegram: 'Telegram', twitter: 'Twitter/X', tiktok: 'TikTok' };
let hp_rule_sel_used = {};
/* 节点的标签名（reserved_out_tags，生成开始时就把所有节点的名字占好了）也要避开：不然后面才加进来的同名节点会被当成已存在 */
function hp_rule_sel_taken(t) {
	return !!(reserved_out_tags[t] || outbound_tag_defined(t));
}
function hp_rule_sel_want(cfg) {
	if (cfg.hp_rule_sel_skip || uci.get(uciconfig, ucimain, 'hp_rule_sel') === '0')
		return false;
	return !!match(cfg.node || '', /^hp-ovpn-auto(-[1-3])?$/);
}
/* 规则名：面板里填的名称；名称就是节点 ID（LuCI 自动填的 v / g / YouTube 这种）时用服务的中文名 */
function hp_rule_sel_name(cfg) {
	let name = trim('' + (cfg.label || ''));
	if (name === cfg['.name'] && (cfg.source !== 'custom' || length(trim('' + (cfg.custom_service_name || '')))))
		name = '';
	if (!length(name))
		name = (cfg.source === 'custom') ? trim('' + (cfg.custom_service_name || '')) : (HP_RULE_SEL_NAMES[cfg.source] || '');
	return length(name) ? name : cfg['.name'];
}
function hp_rule_sel_find(tag) {
	for (let o in config.outbounds)
		if (o && o.tag === tag)
			return o;
	return null;
}
/* 把自动组摊开成节点：故障转移组 → 测速组 / 备用组 → 节点（main-out 不摊开） */
function hp_rule_sel_flat(tag, out, depth) {
	if (tag === main_out_tag || depth > 3)
		return;
	const o = hp_rule_sel_find(tag);
	if (o && type(o.outbounds) === 'array' && index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
		for (let m in o.outbounds)
			hp_rule_sel_flat(m, out, depth + 1);
		return;
	}
	if (depth > 0 && index(out, tag) < 0)
		push(out, tag);
}
let hp_rule_sel_alias_tag = {};
function hp_rule_sel_alias(name, target) {
	if (hp_rule_sel_alias_tag[name] != null)
		return hp_rule_sel_alias_tag[name];
	let tag = name;
	if (hp_rule_sel_taken(tag))
		tag = name + '（规则切换）';
	if (hp_rule_sel_taken(tag))
		tag = '';
	else
		push(config.outbounds, { type: 'selector', tag, outbounds: [ target ], default: target });
	hp_rule_sel_alias_tag[name] = tag;
	return tag;
}
/* orig = 原来的组（钩子里递归 app_rule_outbound 算出来再传进来：ucode 不能引用后面才定义的函数） */
function hp_rule_sel_outbound(cfg, orig) {
	const name = hp_rule_sel_name(cfg);
	let tag = '规则·' + name;
	if (hp_rule_sel_used[tag] || hp_rule_sel_taken(tag))
		tag += '-' + cfg['.name'];
	if (hp_rule_sel_used[tag] || hp_rule_sel_taken(tag))
		return orig;
	hp_rule_sel_used[tag] = true;
	let opts = [ orig ];
	hp_rule_sel_flat(orig, opts, 0);
	/* 规则里另外挑的节点（编辑规则 →「切换组备选节点」，可不填） */
	if (length(cfg.urltest_nodes))
		for (let id in valid_node_list(cfg.urltest_nodes)) {
			add_node_outbound(id);
			const t = node_out_tag(id);
			if (index(opts, t) < 0 && outbound_tag_defined(t))
				push(opts, t);
		}
	/* 最后一个：保持与主节点一致（main-out）。不放直连：这些规则是要翻墙的网站，误点直连会打不开、露出本地 IP */
	if (orig !== main_out_tag) {
		const a = hp_rule_sel_alias('保持与主节点一致', main_out_tag);
		push(opts, length(a) ? a : main_out_tag);
	}
	push(config.outbounds, {
		type: 'selector',
		tag: tag,
		outbounds: opts,
		default: orig,
		interrupt_exist_connections: true
	});
	return tag;
}
/* HP_RULE_SEL end */

__HP_RULE_SEL__
  printf '%s\n' "	if (hp_rule_sel_want(cfg)) return hp_rule_sel_outbound(cfg, app_rule_outbound({ ...cfg, hp_rule_sel_skip: true })); /* HP_RULE_SEL_HOOK */" > "$WORK/rule-sel-hook.txt"
  if ! grep -Fq 'HP_RULE_SEL_V1' "$G"; then
    insert_before_file "$G" 'function app_rule_label(cfg) {' "$WORK/rule-sel.txt" || fail 'Clash 面板按规则显示切换组：生成器插入锚点不匹配'
  else
    hp_sync_block "$G" 'HP_RULE_SEL_V1' 'HP_RULE_SEL end' "$WORK/rule-sel.txt" || fail 'Clash 面板按规则显示切换组：旧版代码块升级失败'
  fi
  if ! grep -Fq 'HP_RULE_SEL_HOOK' "$G"; then
    insert_after_file "$G" 'function app_rule_outbound(cfg) {' "$WORK/rule-sel-hook.txt" || fail 'Clash 面板按规则显示切换组：分流出站锚点不匹配'
  fi
  grep -Fq 'HP_RULE_SEL end' "$G" && grep -Fq 'HP_RULE_SEL_HOOK' "$G" || fail 'Clash 面板按规则显示切换组：生成器校验失败'
  # 严格模式（ucode -S）下引用未声明变量会直接让配置生成失败：链式前置必须和声明它的 helper 同版本
  if grep -Fq 'HP_CHAIN_DETOUR_V1' "$G"; then
    grep -Fq 'const hp_chain_meta = {};' "$G" || fail 'MASQUE：生成器里有链式前置但缺少 hp_chain_meta 声明（helper 未升级）'
    grep -Fq 'HP_CHAIN_DETOUR end' "$G" || fail 'MASQUE：链式前置代码块缺少结束标记'
  fi
  grep -Fq 'hp_ep_cap(hp_vnl_raw(list)' "$G" && grep -Fq 'HP_EP_PICK2 end' "$G" || fail 'HP_EP_CAP：生成器校验失败'
  grep -Fq 'hp_node_is_endpoint(main_node_cfg)' "$G" || fail 'MASQUE：生成器校验失败'
  grep -Fq 'hp_mq_expand(parsed_ok ? parsed : null, nodes)' "$U" || fail 'MASQUE：订阅解析校验失败'
  grep -Fq "o.value('masque'" "$N" || fail 'MASQUE：节点页校验失败'
  say 'MASQUE：订阅/导入识别（masque://、Xray、Throne/sing-box JSON）+ 生成 masque 出站 / warp 端点 [已接入]'
}

# HP_NIL_LOG：主节点是「禁用」(nil) 时，原版启动脚本直接 return 1，日志里什么都没有，看起来就是“点了启动却一直停住”。
hp_init_nil_log() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_NIL_LOG' "$HP_INITD" && return 0
  _t="$WORK/initd.$$"
  awk '
    { print }
    !done && index($0, "if [ \"$outbound_node\" = \"nil\" ] && [ \"$server_enabled\" = \"0\" ] && [ \"$tailscale_enabled\" = \"0\" ]; then") {
      ind = $0; sub(/[^\t ].*$/, "", ind)
      print ind "\tlog \"主节点是「禁用」，HomeProxy 客户端不启动：请到「客户端设置」把主节点选回 自动测速 或某个节点，再保存并应用。\"  # HP_NIL_LOG"
      done = 1
    }
    END { if (!done) exit 50 }' "$HP_INITD" > "$_t" || { rm -f "$_t"; say '警告：启动脚本里没找到主节点为空的判断，未加“主节点禁用”日志'; return 0; }
  cat "$_t" > "$HP_INITD"; rm -f "$_t"
}

# HP_START_TIME：日志记录每段启动耗时；配置没变时不再多跑一遍 hiddify-core parse / version
# （低内存路由器上每加载一次核心都要很久，原版一次启动要加载 3 次）。
hp_init_fast() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_START_TIME' "$HP_INITD" && return 0
  _t="$WORK/initd-fast.$$"
  awk '
    !a && $0 == "start_service() {" {
      print "# HP_START_TIME：配置和核心都没变时跳过 parse 检查，核心版本号也缓存（每次加载核心都很慢）"
      print "hp_core_stamp() {"
      print "\tls -lL \"$PROG\" 2>\"/dev/null\" | awk '\''{print $5\"-\"$6\"-\"$7\"-\"$8}'\''"
      print "}"
      print "hp_config_check_cached() {"
      print "\tlocal sum"
      print "\tsum=\"$(md5sum < \"$1\" 2>\"/dev/null\" | cut -d\" \" -f1)-$(hp_core_stamp)\""
      print "\t[ \"$(cat \"$HP_DIR/.hp-checked\" 2>\"/dev/null\")\" = \"$sum\" ] && return 0"
      print "\tconfig_check \"$1\" || return 1"
      print "\techo \"$sum\" > \"$HP_DIR/.hp-checked\""
      print "}"
      print "hp_core_version() {"
      print "\tlocal st v"
      print "\tst=\"$(hp_core_stamp)\""
      print "\tv=\"$(cat \"$HP_DIR/.hp-core-version\" 2>\"/dev/null\")\""
      print "\tif [ \"${v%% *}\" = \"$st\" ] && [ -n \"${v#* }\" ]; then echo \"${v#* }\"; return; fi"
      print "\tv=\"$(\"$PROG\" version -n 2>\"/dev/null\")\""
      print "\t[ -n \"$v\" ] && echo \"$st $v\" > \"$HP_DIR/.hp-core-version\""
      print "\techo \"$v\""
      print "}"
      print ""
      print; print "\thp_t0=$(date +%s)  # HP_START_TIME"; a = 1; next
    }
    !b && index($0, "\t\tucode -S \"$HP_DIR/scripts/generate_client.uc\" 2>>\"$LOG_PATH\"") == 1 { print; print "\t\thp_t1=$(date +%s)"; b = 1; next }
    !c && $0 == "\t\telif ! config_check \"$RUN_DIR/hiddify-core-c.json\"; then" { print "\t\telif ! hp_config_check_cached \"$RUN_DIR/hiddify-core-c.json\"; then"; c = 1; cc = 1; next }
    cc == 1 && $0 == "\t\tfi" { print; print "\t\thp_t2=$(date +%s)"; cc = 2; next }
    !d && $0 == "\tucode \"$HP_DIR/scripts/firewall_pre.uc\"" { print "\thp_t3=$(date +%s)"; print; d = 1; next }
    !e && $0 == "\tlog \"hiddify-core $(\"$PROG\" version -n) started.\"" {
      print "\thp_t4=$(date +%s)"
      print "\tlog \"hiddify-core $(hp_core_version) started.\""
      print "\t[ -n \"$hp_t1\" ] && log \"启动耗时 $((hp_t4 - hp_t0)) 秒：生成配置 $((hp_t1 - hp_t0))s，配置检查 $((${hp_t2:-$hp_t1} - hp_t1))s，DNS/路由/进程 $((${hp_t3:-$hp_t4} - ${hp_t2:-$hp_t1}))s，防火墙 $((hp_t4 - ${hp_t3:-$hp_t4}))s（核心自己初始化到 DNS 就绪的时间看 [GUARD] 那行）\""
      e = 1; next
    }
    { print }
    END { if (!a || !b || !c || cc != 2 || !d || !e) exit 52 }' "$HP_INITD" > "$_t" || { rm -f "$_t"; say '警告：启动脚本锚点不匹配，未加启动耗时记录（HP_START_TIME）'; return 0; }
  cat "$_t" > "$HP_INITD"; rm -f "$_t"
}

# HP_LEAN：启动路径只做必须的事。配置没变就直接复用上次生成的核心配置（几百个节点时重新生成很慢），
# 孤儿节点清理只在配置变了才跑。诊断 / 维护手段（hp-check、hp-net、每日隧道测速）都不在启动路径上。
hp_init_lean() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_LEAN' "$HP_INITD" && return 0
  cat > "$WORK/lean-funcs.txt" <<'__HP_LEAN_FUNCS__'
# HP_LEAN
hp_cfg_sum() {
	md5sum /etc/config/homeproxy 2>"/dev/null" | cut -d" " -f1
}
hp_cleanup_cached() {
	[ "$(cat "$HP_DIR/.hp-cleaned" 2>"/dev/null")" = "$(hp_cfg_sum)" ] && return 0
	ucode -S "$HP_DIR/scripts/cleanup_urltest.uc" >>"$LOG_PATH" 2>&1
	hp_cfg_sum > "$HP_DIR/.hp-cleaned"
}
hp_gen_key() {
	{
		md5sum /etc/config/homeproxy /etc/config/network /etc/config/dhcp "$HP_DIR"/resources/*.txt "$HP_DIR/tunnel-health.json" \
			"$HP_DIR/scripts/generate_client.uc" "$HP_DIR/scripts/homeproxy.uc" 2>"/dev/null"
		ubus call network.interface status '{"interface":"wan"}' 2>"/dev/null" | jsonfilter -q -e '@["dns-server"][0]'
		ls -lL "$PROG" 2>"/dev/null" | awk '{print $5"-"$6"-"$7"-"$8}'
		date +%j
	} | md5sum | cut -d" " -f1
}
hp_generate_cached() {
	local key cdir="$HP_DIR/cache-gen"
	key="$(hp_gen_key)"
	if [ -s "$cdir/c.json" ] && [ "$(cat "$cdir/key" 2>"/dev/null")" = "$key" ]; then
		cp "$cdir/c.json" "$RUN_DIR/hiddify-core-c.json"
		[ -s "$cdir/tunnels.json" ] && cp "$cdir/tunnels.json" "$RUN_DIR/hp-tunnels.json"
		log "配置没变，直接复用上次生成的核心配置（跳过生成）"
		return 0
	fi
	rm -f "$RUN_DIR/hiddify-core-c.json"
	if ucode -S "$HP_DIR/scripts/generate_client.uc" 2>>"$LOG_PATH" && [ -s "$RUN_DIR/hiddify-core-c.json" ]; then
		mkdir -p "$cdir"
		rm -f "$cdir/key"
		cp "$RUN_DIR/hiddify-core-c.json" "$cdir/c.json"
		if [ -s "$RUN_DIR/hp-tunnels.json" ]; then cp "$RUN_DIR/hp-tunnels.json" "$cdir/tunnels.json"; else rm -f "$cdir/tunnels.json"; fi
		echo "$key" > "$cdir/key"
	fi
}

__HP_LEAN_FUNCS__
  _t="$WORK/initd-lean.$$"
  awk -v ff="$WORK/lean-funcs.txt" '
    !a && $0 == "start_service() {" { while ((getline line < ff) > 0) print line; close(ff); print; a = 1; next }
    !b && index($0, "ucode -S \"$HP_DIR/scripts/cleanup_urltest.uc\"") > 0 && index($0, "hp_cleanup") == 0 { print "\thp_cleanup_cached"; b = 1; next }
    !c && index($0, "ucode -S \"$HP_DIR/scripts/generate_client.uc\" 2>>\"$LOG_PATH\"") == 3 { print "\t\thp_generate_cached"; c = 1; next }
    { print }
    END { if (!a || !b || !c) exit 53 }' "$HP_INITD" > "$_t" || { rm -f "$_t"; say '警告：启动脚本锚点不匹配，未加快速启动（HP_LEAN），仍按原流程启动'; return 0; }
  cat "$_t" > "$HP_INITD"; rm -f "$_t"
}

# HP_FAST_START：极速启动——检测类工作不在每次启动时跑；防火墙 / DNS 接管等核心就绪后一次性生效；配置没变的 reload 不重启。
# HP_FAST_START 与 HP_LEAN 先后顺序都能装：早期 HP_FAST_START 把生成命令缩进成 3 个 Tab，HP_LEAN 认不出，这里改回 2 个
hp_fast2_lean_compat() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_FAST_START' "$HP_INITD" || return 0
  grep -Fq 'HP_LEAN' "$HP_INITD" && return 0
  _t="$WORK/initd-compat.$$"
  awk '$0 == "\t\t\tucode -S \"$HP_DIR/scripts/generate_client.uc\" 2>>\"$LOG_PATH\"" { sub(/^\t/, "") } { print }' "$HP_INITD" > "$_t" && sh -n "$_t" && cat "$_t" > "$HP_INITD"
  rm -f "$_t"
}

hp_init_fast2() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_FAST_START' "$HP_INITD" && return 0
  mkdir -p "$WORK/fs"
  cat > "$WORK/fs/s1.txt" <<'__HP_FS_S1__'
# HP_FAST_START：启动只做必须的事（检测类工作只在维护 / 核心起不来时做）——
#  · 不再用 config_load 把 600 多个节点整份读进 shell（每次几秒到十几秒，一次重启要读 3 遍），只用 uci get 取要用的十几个选项；
#  · 节点清理（cleanup_urltest）只在配置改过后跑；配置检查（hiddify-core parse，要多加载一次 80MB 核心）不在启动时跑，
#    核心起不来时直连保护会把核心报的错误写进日志（hp_check_config=1 可恢复启动前检查）；
#  · 有直连保护时，防火墙接管和 DNS 转发等核心 DNS 就绪后一次性生效：核心初始化期间全屋直连，防火墙 / dnsmasq 只重载一次；
#  · reload（保存并应用、WAN 重连、订阅更新）先生成新配置比较，运行配置没变就不重启。
config_load() { :; }
config_get() {
	[ $# -ge 3 ] || return 0
	local __hv
	__hv="$(uci -q get "$CONF.$2.$3")" || __hv="$4"
	[ -n "$__hv" ] || __hv="$4"
	eval "$1=\"\$__hv\""
}
config_get_bool() {
	local __hv
	__hv="$(uci -q get "$CONF.$2.$3")" || __hv="$4"
	case "$__hv" in
	1|on|true|yes|enabled) __hv=1 ;;
	0|off|false|no|disabled) __hv=0 ;;
	*) __hv="$4" ;;
	esac
	eval "$1=\"\$__hv\""
}
hp_cfg_stamp() {
	echo "$(date -r "/etc/config/$CONF" +%s 2>"/dev/null")-$(wc -c < "/etc/config/$CONF" 2>"/dev/null")"
}
hp_reconcile() {
	[ "$(hp_cfg_stamp)" = "$(cat "$RUN_DIR/.hp-reconciled" 2>"/dev/null")" ] && return 0
	ucode -S "$HP_DIR/scripts/cleanup_urltest.uc" >>"$LOG_PATH" 2>&1
	hp_cfg_stamp > "$RUN_DIR/.hp-reconciled"
}
# 和 精简启动补丁（配置没变复用上次生成的核心配置、清理只在配置变了才跑）共存：有它的函数就用它的
hp_clean_any() {
	if type hp_cleanup_cached >"/dev/null" 2>&1; then hp_cleanup_cached; else hp_reconcile; fi
}
hp_gen_any() {
	if type hp_generate_cached >"/dev/null" 2>&1; then hp_generate_cached; else ucode -S "$HP_DIR/scripts/generate_client.uc" 2>>"$LOG_PATH"; fi
}
# 运行签名：核心配置 + 影响防火墙 / DNS / 定时任务的设置（不含节点本身和界面层的选择器选项）+ 规则列表 + 核心程序
hp_sig() {
	{
		md5sum < "$RUN_DIR/hiddify-core-c.json"
		uci -q show "$CONF" | awk '
			/^[^.]+\.[^.=]+=/ { split($0, a, "="); skip = (a[2] == "node"); if (skip) next }
			skip { next }
			/^[^.]+\.config\.hp_(urltest|tunnel|scan)/ { next }
			/^[^.]+\.subscription\./ && !/^[^.]+\.subscription\.auto_update(_time)?=/ { next }
			{ print }'
		cat "$HP_DIR"/resources/*.txt 2>"/dev/null" | md5sum
		ls -l "$PROG" 2>"/dev/null"
	} | md5sum | cut -d" " -f1
}
hp_defer_ok() {
	[ "$(uci -q get "$CONF.config.hp_failopen")" != "0" ] && [ -x "$HP_DIR/scripts/hp_guard.sh" ] && [ "$server_enabled" != "1" ]
}

# HP_FAILCLOSED：fail-closed 模式（uci set homeproxy.config.hp_fail_mode=closed 开启；默认 open=原直连保护行为）
hp_fail_closed() {
	[ "$(uci -q get "$CONF.config.hp_fail_mode")" = "closed" ]
}
# HP_FAILCLOSED：国内直连版 dnsmasq 配置（核心不可用期间用）：只用配置里的国内 DNS 纯 IP 条目，不经过核心
hp_cn_dns_conf() {
	local s ips=""
	for s in $(uci -q get "$CONF.dns.china_dns_server" 2>/dev/null); do
		case "$s" in *[!0-9a-fA-F.:]*) continue ;; esac
		ips="$ips $s"
	done
	[ -n "$ips" ] || ips=" 223.5.5.5 119.29.29.29 180.76.76.76"
	{
		echo "# HP_FAILCLOSED: domestic-only DNS while the core is unavailable (auto-restored on recovery)"
		echo "no-resolv"
		for s in $ips; do echo "server=$s"; done
	} > "$1"
}

__HP_FS_S1__
  cat > "$WORK/fs/s2.txt" <<'__HP_FS_S2__'
	# HP_FAST_START：reload 时已经生成好的新配置（2 分钟内有效）直接用，不再生成第二遍
	if [ -s "$RUN_DIR/hiddify-core-c.json.pregen" ] && [ $(( $(date +%s) - $(date -r "$RUN_DIR/hiddify-core-c.json.pregen" +%s) )) -lt 120 ]; then
		mv "$RUN_DIR/hiddify-core-c.json.pregen" "$RUN_DIR/hiddify-core-c.json.next"
	else
		rm -f "$RUN_DIR/hiddify-core-c.json.pregen" "$RUN_DIR/hiddify-core-c.json.next"
	fi
__HP_FS_S2__
  cat > "$WORK/fs/s3.txt" <<'__HP_FS_S3__'
		if [ -s "$RUN_DIR/hiddify-core-c.json.next" ]; then
			mv "$RUN_DIR/hiddify-core-c.json.next" "$RUN_DIR/hiddify-core-c.json"
		else
		ucode -S "$HP_DIR/scripts/generate_client.uc" 2>>"$LOG_PATH"
		fi
__HP_FS_S3__
  cat > "$WORK/fs/s5.txt" <<'__HP_FS_S5__'
		if hp_fail_closed; then
			# HP_FAILCLOSED：启动窗口不撤接管——DNS 先切国内直连版、防火墙照常生效，核心 DNS 就绪后由守护换回
			mkdir -p "$RUN_DIR/failclosed"
			[ -e "$DNSMASQ_DIR/redirect-dns.conf" ] && cp "$DNSMASQ_DIR/redirect-dns.conf" "$RUN_DIR/failclosed/redirect-dns.conf"
			hp_cn_dns_conf "$DNSMASQ_DIR/redirect-dns.conf"
			date +%s > "$RUN_DIR/failclosed/since"
			: > "$RUN_DIR/failclosed/boot"
			/etc/init.d/dnsmasq restart >"/dev/null" 2>&1
		elif hp_defer_ok; then
			# HP_FAST_START：DNS 转发等核心 DNS 就绪后由直连保护一次性生效
			mkdir -p "$RUN_DIR/failopen"
			for hp_f in redirect-dns.conf proxy_list.conf; do
				[ -e "$DNSMASQ_DIR/$hp_f" ] && mv "$DNSMASQ_DIR/$hp_f" "$RUN_DIR/failopen/$hp_f"
			done
		else
			/etc/init.d/dnsmasq restart >"/dev/null" 2>&1
		fi
__HP_FS_S5__
  cat > "$WORK/fs/s6.txt" <<'__HP_FS_S6__'
		# HP_FAST_START：低内存路由器给核心一个软内存上限（默认物理内存的 45%），GC 早点回收、少用交换分区；hp_core_memlimit=0 关闭
		local hp_env="" hp_ml
		uname -r | grep -Eq "^6\.6" && hp_env="QUIC_GO_DISABLE_GSO=true"
		hp_ml="$(uci -q get "$CONF.config.hp_core_memlimit")"
		[ -n "$hp_ml" ] || hp_ml="$(awk '/^MemTotal:/ { m = int($2 / 1024); print (m < 512) ? int(m * 45 / 100) : 0 }' /proc/meminfo)"
		[ "${hp_ml:-0}" -gt 0 ] 2>"/dev/null" && hp_env="$hp_env GOMEMLIMIT=${hp_ml}MiB"
		[ -n "$hp_env" ] && procd_set_param env $hp_env
__HP_FS_S6__
  cat > "$WORK/fs/s7.txt" <<'__HP_FS_S7__'
	if [ -d "$RUN_DIR/failopen" ]; then
		# HP_FAST_START：防火墙接管等核心 DNS 就绪后由直连保护一次性生效（期间全屋直连：国内正常，外网稍等）
		[ -s "$RUN_DIR/fw4_post.nft" ] && mv "$RUN_DIR/fw4_post.nft" "$RUN_DIR/failopen/fw4_post.nft"
		: > "$RUN_DIR/fw4_post.nft"
		date +%s > "$RUN_DIR/failopen/since"
		: > "$RUN_DIR/failopen/boot"
	else
		fw4 reload >"/dev/null" 2>&1
	fi
__HP_FS_S7__
  cat > "$WORK/fs/s9.txt" <<'__HP_FS_S9__'
reload_service() {
	# HP_FAST_START：先生成新配置和正在运行的比较，运行配置没变就不重启（不断网）
	if [ "$(uci -q get "$CONF.config.main_node")" != "nil" ] && [ -s "$RUN_DIR/hp-sig" ] && \
	   [ -s "$RUN_DIR/hiddify-core-c.json" ] && pidof hiddify-core >"/dev/null" 2>&1; then
		hp_clean_any
		hp_gen_any
		if [ -s "$RUN_DIR/hiddify-core-c.json" ]; then
			if [ "$(hp_sig)" = "$(cat "$RUN_DIR/hp-sig")" ]; then
				log "重新应用：运行配置没有变化，不重启（不断网）。"
				return 0
			fi
			# 有 精简启动补丁 时启动会直接命中它的缓存；没有时把这份交给 start，不再生成第二遍
			type hp_generate_cached >"/dev/null" 2>&1 || cp "$RUN_DIR/hiddify-core-c.json" "$RUN_DIR/hiddify-core-c.json.pregen"
		fi
	fi
	log "Reloading service..."

	stop
	start
}
__HP_FS_S9__
  cat > "$WORK/fs/fast2.awk" <<'__HP_FS_AWK__'
function emit(f,   l) { while ((getline l < f) > 0) print l; close(f) }
BEGIN { D = ENVIRON["HPF"] }
!a && $0 == "start_service() {" { emit(D "/s1.txt"); print; a = 1; insvc = 1; next }
insvc && !b && $0 == "\tucode -S \"$HP_DIR/scripts/cleanup_urltest.uc\" >>\"$LOG_PATH\" 2>&1" { print "\thp_reconcile"; emit(D "/s2.txt"); b = 1; next }
insvc && !b && $0 == "\thp_cleanup_cached" { print; emit(D "/s2.txt"); b = 1; next }
insvc && !c && $0 == "\t\tucode -S \"$HP_DIR/scripts/generate_client.uc\" 2>>\"$LOG_PATH\"" { emit(D "/s3.txt"); c = 1; next }
insvc && !c && $0 == "\t\thp_generate_cached" { print; c = 1; next }
insvc && !d && $0 == "\t\telif ! hp_config_check_cached \"$RUN_DIR/hiddify-core-c.json\"; then" { print "\t\telif [ \"$(uci -q get \"$CONF.config.hp_check_config\")\" = \"1\" ] && ! hp_config_check_cached \"$RUN_DIR/hiddify-core-c.json\"; then"; d = 1; next }
insvc && !e && $0 == "\t\t/etc/init.d/dnsmasq restart >\"/dev/null\" 2>&1" { emit(D "/s5.txt"); e = 1; next }
insvc && !f && $0 == "\t\tuname -r | grep -Eq \"^6\\.6\" && procd_set_param env \"QUIC_GO_DISABLE_GSO\"=\"true\"" { emit(D "/s6.txt"); f = 1; next }
insvc && index($0, "utpl -S \"$HP_DIR/scripts/firewall_post.ut\"") { print; sawutpl = 1; next }
insvc && sawutpl && !g && $0 == "\tfw4 reload >\"/dev/null\" 2>&1" { emit(D "/s7.txt"); g = 1; next }
insvc && !h && index($0, "\t[ -n \"$hp_t1\" ] && log \"启动耗时") == 1 { print; print "\t[ -s \"$RUN_DIR/hiddify-core-c.json\" ] && hp_sig > \"$RUN_DIR/hp-sig\""; h = 1; next }
$0 == "stop_service() {" { insvc = 0 }
!i && $0 == "\tmkdir -p \"$RUN_DIR\"; touch \"$RUN_DIR/hp-guard.stop\"" { print; print "\trm -f \"$RUN_DIR/hp-sig\""; i = 1; next }
!j && $0 == "reload_service() {" { emit(D "/s9.txt"); j = 1; inrl = 1; next }
inrl { if ($0 == "}") inrl = 0; next }
{ print }
END { if (!a || !b || !c || !e || !f || !g || !h || !i || !j) { printf "missing:%s%s%s%s%s%s%s%s%s\n", a?"":" a", b?"":" b", c?"":" c", e?"":" e", f?"":" f", g?"":" g", h?"":" h", i?"":" i", j?"":" j" > "/dev/stderr"; exit 53 } }
__HP_FS_AWK__
  _t="$WORK/initd-fast2.$$"
  if HPF="$WORK/fs" awk -f "$WORK/fs/fast2.awk" "$HP_INITD" > "$_t" 2>"$WORK/fs/err" && sh -n "$_t"; then
    cat "$_t" > "$HP_INITD"
  else
    say "警告：启动脚本锚点不匹配，未装极速启动（HP_FAST_START）$(cat "$WORK/fs/err" 2>/dev/null)"
  fi
  rm -f "$_t"
}

# HP_HOT_RELOAD：只改了核心配置时 SIGHUP 原地热重载、后台预读核心程序、核心日志用本地时间（装在极速启动之上）
hp_init_v20() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_HOT_RELOAD' "$HP_INITD" && return 0
  grep -Fq 'HP_FAST_START' "$HP_INITD" || return 0
  mkdir -p "$WORK/v20"
  cat > "$WORK/v20/h1.txt" <<'__HP_V20_H1__'
# HP_HOT_RELOAD：启动 / 重新应用再提速——
#  · 改了节点 / 订阅 / 隧道组合这类“只影响核心配置”的变化：不再停掉核心重新加载 80MB 程序，而是 SIGHUP 让正在跑的核心
#    原地检查并换上新配置（坏配置会被核心拒绝、旧的继续跑，这时才走完整重启）；防火墙 / DNS 相关设置变了照旧完整重启；
#  · 启动时在后台把核心程序预读进内存（内存够才读），程序从闪存解压加载和配置生成同时进行；
#  · 核心日志用本地时间（固件没装时区数据库时按 /etc/TZ 生成时区文件交给核心）。
# HP_LOCALTIME：固件没装时区数据库时 /etc/localtime 是空链接，hiddify-core（Go 程序，不认 /etc/TZ 里 CST-8 这种写法）
# 日志就全是 UTC（+0000）。按 /etc/TZ 生成一个最小的时区文件（TZif v2，带同样的规则串，夏令时也对），
# 用 TZ=文件路径 交给核心，日志时间和系统日志一致。
hp_localtime_gen() {
	local tz name rest off sign h m s n out="$RUN_DIR/localtime"
	[ -s "/etc/localtime" ] && { rm -f "$out"; return 1; }
	tz="$(cat "/etc/TZ" 2>"/dev/null")"
	[ -n "$tz" ] || tz="$(uci -q get system.@system[0].timezone)"
	case "$tz" in
	"<"*">"*) name="${tz#<}"; name="${name%%>*}"; rest="${tz#*>}" ;;
	[A-Za-z][A-Za-z][A-Za-z]*) name="$(echo "$tz" | sed 's/[^A-Za-z].*$//')"; rest="${tz#"$name"}" ;;
	*) return 1 ;;
	esac
	off="$(echo "$rest" | sed -n 's/^\([+-]\{0,1\}[0-9]\{1,2\}\(:[0-9]\{1,2\}\)\{0,2\}\).*$/\1/p')"
	[ -n "$name" ] && [ -n "$off" ] || return 1
	[ -s "$out" ] && [ "$(tail -n 1 "$out" 2>"/dev/null")" = "$tz" ] && return 0
	sign=1
	case "$off" in -*) sign=-1; off="${off#-}" ;; +*) off="${off#+}" ;; esac
	h="${off%%:*}"; m=0; s=0
	case "$off" in *:*) m="${off#*:}"; case "$m" in *:*) s="${m#*:}"; m="${m%%:*}" ;; esac ;; esac
	h="${h#0}"; m="${m#0}"; s="${s#0}"
	n=$(( -sign * (${h:-0} * 3600 + ${m:-0} * 60 + ${s:-0}) ))
	{
		hp_tzif_blk "$name" "$n"
		hp_tzif_blk "$name" "$n"
		printf '\n%s\n' "$tz"
	} > "$out.$$" 2>"/dev/null" && mv "$out.$$" "$out" || { rm -f "$out.$$"; return 1; }
}
hp_tzif_b() { printf "\\$(printf '%03o' "$1")"; }
hp_tzif_be() { hp_tzif_b $(( ($1 >> 24) & 255 )); hp_tzif_b $(( ($1 >> 16) & 255 )); hp_tzif_b $(( ($1 >> 8) & 255 )); hp_tzif_b $(( $1 & 255 )); }
hp_tzif_blk() {
	local i=0
	printf 'TZif2'
	while [ $i -lt 15 ]; do hp_tzif_b 0; i=$((i + 1)); done
	hp_tzif_be 0; hp_tzif_be 0; hp_tzif_be 0; hp_tzif_be 0; hp_tzif_be 1; hp_tzif_be $(( ${#1} + 1 ))
	hp_tzif_be "$2"; hp_tzif_b 0; hp_tzif_b 0
	printf '%s' "$1"; hp_tzif_b 0
}
hp_preread() {
	local sz av
	[ "$(uci -q get "$CONF.config.hp_preread")" != "0" ] || return 0
	sz="$(ls -lL "$PROG" 2>"/dev/null" | awk '{ print int($5 / 1024) }')"
	av="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
	[ -n "$sz" ] && [ "${av:-0}" -gt $(( sz + 65536 )) ] 2>"/dev/null" || return 0
	( cat "$PROG" >"/dev/null" 2>&1 & ) >"/dev/null" 2>&1
}
# 运行签名里除核心配置以外的部分（防火墙 / DNS / 定时任务相关设置 + 规则列表 + 核心程序）
hp_sig_env() {
	{
		uci -q show "$CONF" | awk '
			/^[^.]+\.[^.=]+=/ { split($0, a, "="); skip = (a[2] == "node"); if (skip) next }
			skip { next }
			/^[^.]+\.config\.hp_(urltest|tunnel|scan)/ { next }
			/^[^.]+\.subscription\./ && !/^[^.]+\.subscription\.auto_update(_time)?=/ { next }
			{ print }'
		cat "$HP_DIR"/resources/*.txt 2>"/dev/null" | md5sum
		ls -l "$PROG" 2>"/dev/null"
	} | md5sum | cut -d" " -f1
}
hp_core_pid() {
	ubus call service list '{"name":"homeproxy"}' 2>"/dev/null" | jsonfilter -q -e '@.homeproxy.instances["hiddify-core-c"].pid'
}
hp_ino() { ls -iL "$1" 2>"/dev/null" | awk '{ print $1 }'; }
# 生成新配置前：记下正在跑的核心。核心在沙箱（ujail）里时，沙箱挂载的是启动那一刻的配置文件本身（.hp-run.json 是它的硬链接），
# 换成新文件核心看不到，热重载时要把新内容写回这个文件
hp_hot_prep() {
	local pid
	rm -f "$RUN_DIR/.hp-run.pid"
	[ "$(uci -q get "$CONF.config.hp_hot_reload")" != "0" ] || return 0
	[ "$(uci -q get "$CONF.server.enabled")" != "1" ] || return 0
	[ -s "$RUN_DIR/hp-sig-env" ] || return 0
	pid="$(hp_core_pid)"
	[ -n "$pid" ] && [ -d "/proc/$pid" ] || return 0
	if [ "$(readlink "/proc/$pid/ns/mnt")" != "$(readlink "/proc/1/ns/mnt")" ]; then
		[ -f "$RUN_DIR/.hp-run.json" ] || return 0
		[ "$(hp_ino "/proc/$pid/root$RUN_DIR/hiddify-core-c.json")" = "$(hp_ino "$RUN_DIR/.hp-run.json")" ] || return 0
		echo "$pid jail" > "$RUN_DIR/.hp-run.pid"
	else
		echo "$pid host" > "$RUN_DIR/.hp-run.pid"
	fi
}
# 运行签名变了：只有核心配置变了就热重载，成功返回 0；不适合热重载 / 核心拒绝新配置返回 1（调用方走完整重启）
hp_hot_reload() {
	local pid where new="$RUN_DIR/hiddify-core-c.json" run="$RUN_DIR/.hp-run.json" c0 c1 i=0 need av
	read -r pid where 2>"/dev/null" < "$RUN_DIR/.hp-run.pid"
	rm -f "$RUN_DIR/.hp-run.pid"
	[ -n "$pid" ] && [ "$pid" = "$(hp_core_pid)" ] || return 1
	[ "$(hp_sig_env)" = "$(cat "$RUN_DIR/hp-sig-env" 2>"/dev/null")" ] || return 1
	# HP_HOT_MEM：热重载时核心先把新配置完整搭一遍、检查通过才换下旧的（短时间内两份）。内存不够就不冒险，改完整重启
	need=$(uci -q get "$CONF.config.hp_hot_reload_minmem")
	[ -n "$need" ] || need=$(awk '/^RssAnon:/ { print int($2 / 2048) + 40 }' "/proc/$pid/status" 2>"/dev/null")
	av=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
	if [ "${av:-0}" -lt "${need:-80}" ] 2>"/dev/null"; then
		log "可用内存 ${av:-?}MB，不够让核心热重载（约要 ${need:-80}MB），改为完整重启。"
		return 1
	fi
	if [ "$where" = "jail" ]; then
		# 新配置要用 WireGuard / TUN / Tailscale 时核心不能在沙箱里跑，只能完整重启
		grep -Eq '"type": "(wireguard|tun|tailscale)"' "$new" && return 1
		[ -f "$run" ] || return 1
		if [ "$(hp_ino "$new")" != "$(hp_ino "$run")" ]; then
			cat "$new" > "$run" && ln -f "$run" "$new" || return 1
		fi
	fi
	c0="$(logread 2>"/dev/null" | grep -c 'reload service')"
	kill -HUP "$pid" 2>"/dev/null" || return 1
	while [ $i -lt 6 ]; do
		sleep 1
		i=$((i + 1))
		c1="$(logread 2>"/dev/null" | grep -c 'reload service')"
		if [ "${c1:-0}" -gt "${c0:-0}" ]; then
			log "核心拒绝了新配置（$(logread 2>"/dev/null" | grep 'reload service' | tail -n 1 | sed 's/.*reload service: //' | cut -c1-160)），改为完整重启。"
			return 1
		fi
	done
	hp_sig > "$RUN_DIR/hp-sig"
	log "重新应用：只有节点 / 出站变了，核心原地热重载（不重新加载 80MB 程序；DNS / 防火墙不动，国内不断网，核心几秒内换上新配置）。"
	return 0
}


__HP_V20_H1__
  cat > "$WORK/v20/v20.awk" <<'__HP_V20_AWK__'
function emit(f,   l) { while ((getline l < f) > 0) print l; close(f) }
BEGIN { D = ENVIRON["HPF"] }
!a && $0 == "start_service() {" { emit(D "/h1.txt"); print; a = 1; insvc = 1; next }
insvc && !b && $0 == "\tif [ \"$outbound_node\" != \"nil\" ] || [ \"$tailscale_enabled\" = \"1\" ]; then" { print "\thp_preread"; print; b = 1; next }
insvc && !c && $0 == "\t\t[ \"${hp_ml:-0}\" -gt 0 ] 2>\"/dev/null\" && hp_env=\"$hp_env GOMEMLIMIT=${hp_ml}MiB\"" { print; print "\t\thp_localtime_gen && hp_env=\"$hp_env TZ=$RUN_DIR/localtime\""; c = 1; next }
insvc && c && !d && $0 == "\t\t\tprocd_add_jail_mount \"/etc/TZ\"" { print; print "\t\t\t[ ! -s \"$RUN_DIR/localtime\" ] || procd_add_jail_mount \"$RUN_DIR/localtime\""; d = 1; next }
insvc && !e && $0 == "\t[ -s \"$RUN_DIR/hiddify-core-c.json\" ] && hp_sig > \"$RUN_DIR/hp-sig\"" { print; print "\t[ -s \"$RUN_DIR/hiddify-core-c.json\" ] && hp_sig_env > \"$RUN_DIR/hp-sig-env\" && ln -f \"$RUN_DIR/hiddify-core-c.json\" \"$RUN_DIR/.hp-run.json\""; e = 1; next }
$0 == "stop_service() {" { insvc = 0 }
!f && $0 == "\trm -f \"$RUN_DIR/hp-sig\"" { print; print "\trm -f \"$RUN_DIR/hp-sig-env\" \"$RUN_DIR/.hp-run.json\" \"$RUN_DIR/.hp-run.pid\""; f = 1; next }
$0 == "reload_service() {" { inrl = 1 }
inrl && !g && ($0 == "\t\thp_clean_any" || $0 == "\t\thp_reconcile") { print "\t\thp_hot_prep"; print; g = 1; next }
inrl && !h0 && index($0, "log \"重新应用：运行配置没有变化，不重启（不断网）。\"") { print; h0 = 1; next }
inrl && h0 == 1 && $0 == "\t\t\tfi" { print; print "\t\t\thp_hot_reload && return 0"; h0 = 2; next }
inrl && $0 == "}" { inrl = 0 }
{ print }
END { if (!a || !b || !c || !d || !e || !f || !g || h0 != 2) { printf "missing:%s%s%s%s%s%s%s%s\n", a?"":" a", b?"":" b", c?"":" c", d?"":" d", e?"":" e", f?"":" f", g?"":" g", (h0==2)?"":" h" > "/dev/stderr"; exit 53 } }
__HP_V20_AWK__
  _t="$WORK/initd-v20.$$"
  if HPF="$WORK/v20" awk -f "$WORK/v20/v20.awk" "$HP_INITD" > "$_t" 2>"$WORK/v20/err" && sh -n "$_t"; then
    cat "$_t" > "$HP_INITD"
  else
    say "警告：启动脚本锚点不匹配，未装热重载 / 本地时间（HP_HOT_RELOAD）$(cat "$WORK/v20/err" 2>/dev/null)"
  fi
  rm -f "$_t"
}

# v21：给已装 v20 的启动脚本补上热重载内存门槛（HP_HOT_MEM）、没装核心时的提示（HP_NO_CORE），并把两句与 HomeProxy 无关的报错静音
# （cron 自己的启动脚本 shift 报错；hiddify-core 软件包没建 hiddify-core 用户，chown 失败——核心照常以 root 在沙箱里跑）
hp_init_v21() {
  [ -f "$HP_INITD" ] || return 0
  _t="$WORK/initd-v21.$$"
  awk '
    !m && index($0, "\t[ \"$(hp_sig_env)\" = \"$(cat \"$RUN_DIR/hp-sig-env\" 2>\"/dev/null\")\" ] || return 1") == 1 && !have {
      print
      print "\t# HP_HOT_MEM：热重载时核心先把新配置完整搭一遍、检查通过才换下旧的（短时间内两份）。内存不够就不冒险，改完整重启"
      print "\tlocal need av"
      print "\tneed=$(uci -q get \"$CONF.config.hp_hot_reload_minmem\")"
      print "\t[ -n \"$need\" ] || need=$(awk '"'"'/^RssAnon:/ { print int($2 / 2048) + 40 }'"'"' \"/proc/$pid/status\" 2>\"/dev/null\")"
      print "\tav=$(awk '"'"'/^MemAvailable:/ { print int($2 / 1024) }'"'"' /proc/meminfo)"
      print "\tif [ \"${av:-0}\" -lt \"${need:-80}\" ] 2>\"/dev/null\"; then"
      print "\t\tlog \"可用内存 ${av:-?}MB，不够让核心热重载（约要 ${need:-80}MB），改为完整重启。\""
      print "\t\treturn 1"
      print "\tfi"
      m = 1; next
    }
    !nc && !havenc && $0 == "\trm -rf \"$RUN_DIR/hp-guard.stop\" \"$RUN_DIR/failopen\"  # HP_FAILOPEN" {
      print
      print "\t# HP_NO_CORE：固件不内置 hiddify-core（核心放在只读区启动要两分钟），刷机后单独装 ipk；没装时说清楚，不让 procd 反复拉起一个不存在的程序"
      print "\tif [ ! -x \"$PROG\" ]; then"
      print "\t\tmkdir -p \"$RUN_DIR\""
      print "\t\tlog \"没装 hiddify-core 核心程序：把 hiddify-core_*_slim.ipk（或 _full.ipk）传到 /tmp，运行 opkg install /tmp/hiddify-core_*.ipk，再启动 HomeProxy。\""
      print "\t\treturn 1"
      print "\tfi"
      nc = 1; next
    }
    $0 == "\tchown -R hiddify-core:hiddify-core \"$RUN_DIR\"" { print "\tchown -R hiddify-core:hiddify-core \"$RUN_DIR\" 2>\"/dev/null\""; next }
    $0 == "\t\t\t/etc/init.d/cron restart" { print "\t\t\t/etc/init.d/cron restart >\"/dev/null\" 2>&1"; next }
    { print }
  ' have="$(grep -Fq 'HP_HOT_MEM' "$HP_INITD" && echo 1)" havenc="$(grep -Fq 'HP_NO_CORE' "$HP_INITD" && echo 1)" "$HP_INITD" > "$_t" && sh -n "$_t" && cat "$_t" > "$HP_INITD" || say '警告：启动脚本 v21 补丁没打上（不影响使用）'
  rm -f "$_t"
}

# HP_FAILOPEN：hiddify-core 卡死 / 崩溃 / 启动慢时自动撤掉防火墙接管和 DNS 转发，国内不断网（只是外网不通）。
hp_init_guard() {
  cat > "$WORK/hp_guard.sh" <<'__HP_GUARD__'
#!/bin/sh
# HP_FAILOPEN：HomeProxy 直连保护（国内不断网）
# 每 10 秒直接问 hiddify-core 的 DNS 一个国内域名（随机 baidu.com 子域名，绕开缓存）。
# 核心卡死 / 崩溃 / 启动太慢时连续答不上 → 暂时撤掉 HomeProxy 的防火墙接管和 DNS 转发，
# 全屋回到“没开 HomeProxy”的状态：国内照常上网，只有外网不通；核心恢复后自动切回代理。
# 节点不通但核心正常时不会触发（国内域名走国内 DNS、国内 IP 直连，本来就不受影响）。
DNSMASQ_DIR="$1"
RUN_DIR='/var/run/homeproxy'
LOG="$RUN_DIR/homeproxy.log"
ST="$RUN_DIR/failopen"
STC="$RUN_DIR/failclosed"
FMODE=$(uci -q get homeproxy.config.hp_fail_mode); [ "$FMODE" = "closed" ] || FMODE=open
PORT=$(uci -q get homeproxy.infra.dns_port); PORT=${PORT:-5333}
FAILN=3
OKN=2
# HP_EP_PICK：核心正常运行 3 分钟后，每分钟记一次隧道节点测速结果；主节点组全部测不通时自动换一批（最多每 15 分钟一次）
ROTATE=$(uci -q get homeproxy.config.hp_tunnel_rotate); ROTATE=${ROTATE:-1}
HEALTH_UC=/etc/homeproxy/scripts/hp_tunnel_health.uc

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [GUARD] $*" >> "$LOG"; }

echo $$ > "$RUN_DIR/hp-guard.pid"
# HP_TUN_SCAN：每日凌晨测速的计划任务（升级固件保留旧 crontab 时会丢，这里补上）
if [ -f /etc/homeproxy/scripts/hp_tunnel_scan.sh ] && ! grep -Fq '#hp-tunscan' /etc/crontabs/root 2>/dev/null; then
	echo '0 4 * * * /bin/sh /etc/homeproxy/scripts/hp_tunnel_scan.sh #hp-tunscan' >> /etc/crontabs/root
	/etc/init.d/cron restart >/dev/null 2>&1
fi
N=0

probe() {
	N=$((N + 1))
	out="$RUN_DIR/hp-guard.probe"
	nslookup "hpchk$(date +%s)$$$N.baidu.com" "127.0.0.1:$PORT" > "$out" 2>&1 &
	p=$!
	( sleep 4; kill "$p" 2>/dev/null ) >/dev/null 2>&1 &
	k=$!
	wait "$p" 2>/dev/null
	kill "$k" 2>/dev/null
	grep -q 'NXDOMAIN\|^Name:' "$out" 2>/dev/null
}

stopping() { [ -e "$RUN_DIR/hp-guard.stop" ] || [ ! -e "$RUN_DIR/hiddify-core-c.json" ]; }

# 测速临时核心变成孤儿（测速脚本被意外杀掉）时清掉：它和正在跑的核心抢内存，核心加载会慢到两分钟
reap_scan() {
	sp=$(cat /var/run/hp-tunnel-scan.lock/pid 2>/dev/null)
	[ -n "$sp" ] && kill -0 "$sp" 2>/dev/null && return 0
	for p in $(pidof hiddify-core 2>/dev/null); do
		grep -q '/tmp/hp-scan/' "/proc/$p/cmdline" 2>/dev/null || continue
		kill "$p" 2>/dev/null && log "清掉测速留下的孤儿临时核心（PID $p，它一直占着内存，会拖慢核心启动）。"
	done
	# 测速进程已经没了但锁还在（会让以后每天的测速都“跳过”）：锁建立超过 2 分钟才清，避开刚开始测速的那一瞬间
	[ -n "$(find /var/run/hp-tunnel-scan.lock -maxdepth 0 -mmin +2 2>/dev/null)" ] && rm -rf /var/run/hp-tunnel-scan.lock /tmp/hp-scan
	return 0
}

# 启动计时：核心的 Clash API 端口开始监听 = 核心程序加载完、sing-box 启动完成（之后才轮到 DNS）
api_up() {
	ap=$(grep -o '"external_controller": *"[^"]*"' "$RUN_DIR/hiddify-core-c.json" 2>/dev/null | head -n 1 | sed 's/.*:\([0-9][0-9]*\)"$/\1/')
	[ -n "$ap" ] || return 1
	awk -v p=":$(printf '%04X' "$ap")" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

failopen() {
	stopping && return 1
	mkdir -p "$ST"
	if [ -s "$RUN_DIR/fw4_post.nft" ]; then
		cp "$RUN_DIR/fw4_post.nft" "$ST/fw4_post.nft" && : > "$RUN_DIR/fw4_post.nft"
	fi
	for f in redirect-dns.conf proxy_list.conf; do
		[ -e "$DNSMASQ_DIR/$f" ] && mv "$DNSMASQ_DIR/$f" "$ST/$f"
	done
	date +%s > "$ST/since"
	fw4 reload >/dev/null 2>&1
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	log "$1 → 已切到直连保护：国内照常上网，外网暂时不通；核心恢复后自动切回代理。"
}

# HP_FAILCLOSED：国内直连版 dnsmasq 配置（只用配置里的国内 DNS 纯 IP 条目）
hp_cn_dns_conf_guard() {
	local s ips=""
	for s in $(uci -q get homeproxy.dns.china_dns_server 2>/dev/null); do
		case "$s" in *[!0-9a-fA-F.:]*) continue ;; esac
		ips="$ips $s"
	done
	[ -n "$ips" ] || ips=" 223.5.5.5 119.29.29.29 180.76.76.76"
	{
		echo "# HP_FAILCLOSED: domestic-only DNS while the core is unavailable (auto-restored on recovery)"
		echo "no-resolv"
		for s in $ips; do echo "server=$s"; done
	} > "$1"
}

# HP_FAILCLOSED：核心故障时不撤防火墙接管（被接管的外网流量到不了核心就被拒绝），只把 DNS 换成国内直连版
failclose() {
	stopping && return 1
	mkdir -p "$STC"
	if [ -e "$DNSMASQ_DIR/redirect-dns.conf" ] && grep -Eq "127\.0\.0\.1[# ]$PORT" "$DNSMASQ_DIR/redirect-dns.conf" 2>/dev/null; then
		cp "$DNSMASQ_DIR/redirect-dns.conf" "$STC/redirect-dns.conf"
		hp_cn_dns_conf_guard "$DNSMASQ_DIR/redirect-dns.conf"
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	else
		log "redirect-dns.conf 不像是指向核心 DNS 的配置，保险起见不改它（防火墙接管还在，外网流量照样出不去，只是 DNS 也跟着等核心）。"
	fi
	date +%s > "$STC/since"
	log "$1 → 已切到断网保护（fail-closed）：防火墙接管保留，外网绝不直连；DNS 只走国内服务器。核心恢复后自动切回。"
}

failenter() {
	if [ "$FMODE" = "closed" ]; then failclose "$1"; else failopen "$1"; fi
}

restore() {
	stopping && { rm -rf "$ST" "$STC"; return 1; }
	if [ -d "$STC" ]; then
		local isboot= s tnow
		[ -f "$STC/boot" ] && isboot=1
		s=$(cat "$STC/since" 2>/dev/null); tnow=$(date +%s)
		if [ -s "$STC/redirect-dns.conf" ]; then
			cat "$STC/redirect-dns.conf" > "$DNSMASQ_DIR/redirect-dns.conf"
			/etc/init.d/dnsmasq restart >/dev/null 2>&1
		fi
		rm -rf "$STC"
		if [ -n "$isboot" ]; then
			log "hiddify-core 就绪（核心初始化 $((tnow - ${s:-$tnow})) 秒，期间防火墙接管一直在、外网零直连，DNS 走国内服务器）→ 开始代理。"
		else
			log "hiddify-core 恢复响应 → 已切回代理（断网保护持续 $((tnow - ${s:-$tnow})) 秒，期间外网零直连）。"
		fi
		return 0
	fi
	isboot=; [ -f "$ST/boot" ] && isboot=1
	tnow=$(date +%s); ta=$(cat "$ST/t_api" 2>/dev/null)
	[ -s "$ST/fw4_post.nft" ] && cat "$ST/fw4_post.nft" > "$RUN_DIR/fw4_post.nft"
	if [ -d "$DNSMASQ_DIR" ]; then
		for f in redirect-dns.conf proxy_list.conf; do
			[ -e "$ST/$f" ] && mv "$ST/$f" "$DNSMASQ_DIR/$f"
		done
	fi
	s=$(cat "$ST/since" 2>/dev/null); rm -rf "$ST"
	fw4 reload >/dev/null 2>&1
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	if [ -n "$isboot" ]; then
		s=${s:-$tnow}; det=
		if [ -n "$ta" ]; then
			det="：核心程序加载 + sing-box 启动 $((ta - s)) 秒，之后等 DNS 可用 $((tnow - ta)) 秒"
			if [ $((ta - s)) -ge 20 ]; then det="$det（慢在核心程序本身）"; elif [ $((tnow - ta)) -ge 20 ]; then det="$det（慢在核心启动后的 DNS）"; fi
		fi
		cp=$(pidof hiddify-core 2>/dev/null | cut -d' ' -f1)
		mf=; [ -n "$cp" ] && mf=$(awk '{ print $12 }' "/proc/$cp/stat" 2>/dev/null)
		mi=$(awk '/^MemAvailable:/ { a = int($2 / 1024) } /^SwapTotal:/ { t = $2 } /^SwapFree:/ { f = $2 } END { printf "可用内存 %dMB", a; if (t) printf "，交换区已用 %dMB", (t - f) / 1024 }' /proc/meminfo)
		log "hiddify-core 就绪（核心初始化 $((tnow - s)) 秒，期间全屋直连${det}；${mf:+核心读盘缺页 $mf 次，}$mi）→ 防火墙接管和 DNS 转发一次性生效，开始代理。"
	elif [ -n "$s" ]; then
		log "hiddify-core 恢复响应 → 已切回代理（直连保护持续 $(( $(date +%s) - s )) 秒）。"
	else
		log "hiddify-core 恢复响应 → 已切回代理。"
	fi
}

tunnel_health() {
	[ -f "$HEALTH_UC" ] || return 0
	ucode -S "$HEALTH_UC" 2>/dev/null | while IFS= read -r line; do
		case "$line" in
		'LOG '*) log "${line#LOG }" ;;
		ROTATE)
			[ "$ROTATE" = 1 ] || continue
			last=$(cat "$RUN_DIR/hp-rotate.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge 900 ] || continue
			echo "$now" > "$RUN_DIR/hp-rotate.last"
			log '主节点组里的节点全部测不通（外网本来就不通），自动换下一批隧道节点并重新应用 HomeProxy（核心原地热重载）；期间国内照常（uci set homeproxy.config.hp_tunnel_rotate=0 可关闭）。'
			( sleep 2; /etc/init.d/homeproxy reload ) >/dev/null 2>&1 </dev/null &
			;;
		# HP_OVPN_REFILL：OpenVPN 自动测速组测得通的太少 → 换一批 / 重新拉订阅（面板：路由设置 → OpenVPN 节点自动补充）
		'OVPN_ROTATE '*)
			set -- ${line#OVPN_ROTATE }
			last=$(cat "$RUN_DIR/hp-ovpn-rotate.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge 900 ] || continue
			echo "$now" > "$RUN_DIR/hp-ovpn-rotate.last"
			log "OpenVPN 自动测速组只有 $1/$2 个测得通，换上还没用过的 OpenVPN 节点（还有 $3 个可换），核心原地热重载，国内不受影响。"
			( sleep 2; /etc/init.d/homeproxy reload ) >/dev/null 2>&1 </dev/null &
			;;
		'OVPN_RESUB '*)
			set -- ${line#OVPN_RESUB }
			ok=$1; tot=$2; shift 2
			iv=$(uci -q get homeproxy.config.hp_ovpn_refill_interval); case "$iv" in ''|*[!0-9]*) iv=60 ;; esac
			[ "$iv" -lt 10 ] && iv=10
			last=$(cat "$RUN_DIR/hp-ovpn-resub.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge $((iv * 60)) ] || continue
			echo "$now" > "$RUN_DIR/hp-ovpn-resub.last"
			log "OpenVPN 自动测速组只有 $ok/$tot 个测得通，也没有别的 OpenVPN 节点可换 → 重新拉取它们所在的订阅（$# 个）换新服务器；更新完自动应用（节点变了核心热重载，不断网）。最短间隔 $iv 分钟。"
			# HP_CHAIN_REFILL_CACHE：告诉本地双跳订阅生成器这次是自动补充——前置沿用缓存，只重新拉 VPNGate 列表（少请求前置订阅）
			if [ "$(uci -q get homeproxy.config.hp_ovpn_refill_cache)" != 0 ]; then
				for h in "$@"; do echo "$h"; done >> "$RUN_DIR/hp-chain-refill.list"
			fi
			for h in "$@"; do
				/etc/homeproxy/scripts/start_subscription_update.sh "$h" >/dev/null 2>&1 </dev/null || log "订阅 $h 排队更新失败。"
			done
			;;
		esac
	done
}

mode=normal
[ -d "$ST" ] && mode=failopen
[ -d "$STC" ] && mode=failopen
up=0
last_h=0
boot=1
fails=0
oks=0
sleep 3
reap_scan
tick=0
while :; do
	tick=$((tick + 1)); [ $((tick % 6)) -eq 0 ] && reap_scan
	if stopping; then
		sleep 5
		continue
	fi
	[ -f "$ST/boot" ] && [ ! -f "$ST/t_api" ] && api_up && date +%s > "$ST/t_api"
	if probe; then
		fails=0
		oks=$((oks + 1))
		boot=0
		dead_logged=
		if [ "$mode" = failopen ] && { [ "$oks" -ge "$OKN" ] || [ -f "$ST/boot" ]; }; then
			restore && mode=normal
		fi
		now=$(date +%s)
		[ "$up" = 0 ] && up=$now
		if [ "$mode" = normal ] && [ $((now - up)) -ge 300 ] && [ $((now - last_h)) -ge 300 ]; then
			last_h=$now
			tunnel_health
		fi
	else
		oks=0
		up=0
		fails=$((fails + 1))
		if [ "$mode" = normal ]; then
			if [ "$boot" = 1 ]; then
				failenter 'hiddify-core 启动中，DNS 还没就绪' && mode=failopen
			elif [ "$fails" -ge "$FAILN" ]; then
				failenter "hiddify-core 的 DNS 连续 $fails 次无响应（核心卡住 / 崩溃 / 内存不足）" && mode=failopen
			fi
		fi
		# 核心进程没了（配置错误 / 崩溃 / 内存不足被杀）：把核心自己报的错误记下来，只记一次
		if [ "$fails" -ge 2 ] && [ -z "$dead_logged" ] && ! pidof hiddify-core >/dev/null 2>&1; then
			dead_logged=1
			why=$(grep -i 'fatal\|panic\|error' "$RUN_DIR/hiddify-core-c.log" 2>/dev/null | tail -n 2 | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-220 | tr '\n' ' ')
			oom=$( (logread 2>/dev/null; dmesg 2>/dev/null) | grep -i 'out of memory\|oom-kill' | grep -i hiddify | tail -n 1 | cut -c1-120)
			log "hiddify-core 没在运行：${why:-核心日志里没有错误信息}${oom:+；内核：$oom}（排查：sh /tmp/hp-net.sh；手动检查配置：hiddify-core parse /var/run/homeproxy/hiddify-core-c.json）"
		fi
	fi
	# 启动阶段每 2 秒问一次（核心一就绪就接管）；直连保护中 5 秒；平时 10 秒
	if [ "$mode" = failopen ] && [ -f "$ST/boot" ]; then sleep 2; elif [ "$mode" = failopen ]; then sleep 5; else sleep 10; fi
done
__HP_GUARD__
  sh -n "$WORK/hp_guard.sh" || fail 'hp_guard.sh 语法预检失败'
  cp "$WORK/hp_guard.sh" "$HP_SCRIPT/hp_guard.sh"
  chmod 0755 "$HP_SCRIPT/hp_guard.sh"
  cat > "$HP_SCRIPT/hp_tunnel_health.uc" <<'__HP_TUN_HEALTH__'
#!/usr/bin/ucode
/* HP_EP_PICK：从 Clash API 读隧道节点的测速结果，记到 /etc/homeproxy/tunnel-health.json（只在状态变化时写）。
 * 输出给 hp_guard.sh：  LOG <文字>    以及主节点组全部测不通且还有没试过的隧道节点时  ROTATE */
'use strict';
import { readfile, writefile, popen } from 'fs';

const RUN_DIR = '/var/run/homeproxy', HFILE = '/etc/homeproxy/tunnel-health.json';
function rjson(p) { try { const j = json(readfile(p) || ''); return (type(j) === 'object') ? j : null; } catch (e) { return null; } }

const st = rjson(RUN_DIR + '/hp-tunnels.json');
const cfg = rjson(RUN_DIR + '/hiddify-core-c.json');
if (!st || !cfg)
	exit(0);
const api = (cfg.experimental && cfg.experimental.clash_api) || {};
if (!api.external_controller)
	exit(0);
const secret = '' + (api.secret || '');
if (match(secret, /['\\]/))
	exit(0);
const fh = popen(sprintf("wget -q -t 1 -T 5 -O - %s 'http://%s/proxies' 2>/dev/null",
	length(secret) ? sprintf("--header 'Authorization: Bearer %s'", secret) : '', api.external_controller), 'r');
if (!fh)
	exit(0);
const body = fh.read('all');
fh.close();
let px;
try { px = json(body); } catch (e) { exit(0); }
px = (type(px) === 'object') ? px.proxies : null;
if (type(px) !== 'object')
	exit(0);

function alive(p) {
	const h = (type(p) === 'object') ? p.history : null;
	/* HP_DELAY_65535：hiddify-core 测不通时记 65535（不是 0），不能当成测得通 */
	return (type(h) === 'array' && length(h) && +h[length(h) - 1].delay > 0 && +h[length(h) - 1].delay < 60000) ? +h[length(h) - 1].delay : 0;
}

/* HP_TUN_FAILN：连续几次测不通才记为不通（面板：路由设置 → 隧道节点连续几次测不通才算不通，默认 2；1 = 一次就算） */
function uopt(o) {
	const f = popen(sprintf('uci -q get homeproxy.config.%s', o), 'r');
	if (!f) return null;
	const v = trim(f.read('all') || '');
	f.close();
	return length(v) ? v : null;
}
const failn = (() => {
	const v = uopt('hp_tunnel_fail_n');
	return (match('' + (v || ''), /^[0-9]+$/) && +v >= 1 && +v <= 10) ? +v : 2;
})();
const health = rjson(HFILE) || {};
const now = time();
let changed = false;
const fps = (type(st.keys) === 'object') ? st.keys : {};
for (let tag, id in st.tags) {
	if (type(px[tag]) !== 'object')
		continue;
	const d = alive(px[tag]);
	const fp = fps[id];
	let old = health[id] || {};
	if (length(fp) && length(old.k) && old.k !== fp)
		old = {};	/* 同一个 ID 已经换成别的服务器：旧记录作废 */
	if (d) {
		const dd = (+old.d || 0) - d;
		if (old.s !== 'good' || dd > 300 || dd < -300 || +old.f) {
			if (old.s !== 'good')
				print(sprintf('LOG 隧道节点「%s」测得通（%d ms），以后优先启用。\n', tag, d));
			health[id] = { s: 'good', d: d, t: now, loc: old.loc, k: fp };
			changed = true;
		}
	} else if (old.s === 'bad') {
		if (now - (+old.t || 0) > 86400) {
			print(sprintf('LOG 隧道节点「%s」测不通，下次生成配置时排到最后、换别的节点。\n', tag));
			health[id] = { s: 'bad', t: now, k: fp };
			changed = true;
		}
	} else {
		const f = (+old.f || 0) + 1;
		if (f >= failn) {
			print(sprintf((failn > 1) ? 'LOG 隧道节点「%s」连续 %d 次测不通，下次生成配置时排到最后、换别的节点。\n' :
				'LOG 隧道节点「%s」测不通，下次生成配置时排到最后、换别的节点。\n', tag, f));
			health[id] = { s: 'bad', t: now, k: fp };
		} else {
			/* 还没到连续次数：保留原状态，只记次数（偶尔一次超时不换节点） */
			let r = { ...old };
			r.f = f;
			r.k = fp;
			health[id] = r;
		}
		changed = true;
	}
}
if (changed) {
	/* 删掉已经不存在的节点记录，文件不会越积越大 */
	const ids = {};
	const u = popen("uci -q show homeproxy | sed -n 's/^homeproxy\\.\\([^.=]*\\)=node$/\\1/p'", 'r');
	if (u) { for (let l in split(u.read('all'), '\n')) if (length(l)) ids[l] = true; u.close(); }
	if (length(ids))
		for (let id in keys(health)) if (!ids[id]) delete health[id];
	writefile(HFILE + '.tmp', sprintf('%J', health)) && system(sprintf("mv '%s.tmp' '%s'", HFILE, HFILE));
}

/* 主节点组：全部成员都测不通（外网本来就不通）且还有没试过的隧道节点 → 让 guard 换一批 */
const mo = px['main-out'];
if (type(mo) === 'object' && type(mo.all) === 'array' && length(mo.all) && (+st.spare['主节点自动测速组'] || +st.spare['主节点故障转移组'] || +st.spare['主节点负载均衡组'])) {
	let any = false;
	for (let m in mo.all)
		if (alive(px[m])) { any = true; break; }
	if (!any)
		print('ROTATE\n');
}

/* HP_OVPN_REFILL：分流规则用的「OpenVPN 自动测速组」自动补充（面板：客户端设置 → 路由设置 → OpenVPN 节点自动补充）
 * HP_OVPN_REFILL_V2（保持满员）：满足任一条就补充，不再只看「测得通少于 N 个」：
 *   ① 测得通的少于 hp_ovpn_refill_min（生存线，默认 2；设 0 = 整体只记录不补充，和以前一样）；
 *   ② 组里有已确认测不通的成员（连续失败达到次数才算；只失败过一两次的不算死、也不再堵门）；
 *   ③ 组没满员（成员数 < 隧道节点上限）、成员全测得通、且没有可换的备用节点 → 拉订阅补人。
 *   补充动作：还有没启用过的节点 → OVPN_ROTATE 换一批；没有可换的 → OVPN_RESUB 重新拉订阅。
 *   例外：全组一个都没测过（刚启动 / 刚换过）时不动，等测完再说。冷却时间由 hp_guard.sh 控制。 */
function uget(o) {
	const f = popen(sprintf('uci -q get homeproxy.config.%s', o), 'r');
	if (!f) return null;
	const v = trim(f.read('all') || '');
	f.close();
	return length(v) ? v : null;
}
/* HP_OVPN_GRP_V1：除了原来的「OpenVPN 自动测速组」，家宽 / 视频 / 双跳 等多个测速组也分别检查；
 * 一次只输出一行：有组能换一批就 OVPN_ROTATE（重新生成配置时所有组一起换），否则把各组要重新拉取的订阅合在一行 OVPN_RESUB。 */
let ogroups = [];
if (length(st.ovpn)) push(ogroups, { tag: st.ovpn, where: '分流规则 OpenVPN 自动测速组' });
if (type(st.ovpn_groups) === 'array')
	for (let g in st.ovpn_groups) if (type(g) === 'object' && length(g.tag)) push(ogroups, g);
if (uget('hp_ovpn_refill') !== '0' && length(ogroups)) {
	const mv = uget('hp_ovpn_refill_min');
	const minv = match('' + (mv || ''), /^[0-9]+$/) ? +mv : 2;
	const cv = uget('hp_tunnel_cap');
	const capn = match('' + (cv || ''), /^[0-9]+$/) ? +cv : 3;	/* 0 = 不限：不按满员判断 */
	let rot = null, rsub = null, hs = {};
	for (let G in ogroups) {
		const og = px[G.tag];
		if (!(type(og) === 'object' && type(og.all) === 'array' && length(og.all))) continue;
		let ok = 0, untested = 0, deadn = 0;
		for (let m in og.all) {
			const h = (type(px[m]) === 'object') ? px[m].history : null;
			const hr = length(st.tags[m]) ? health[st.tags[m]] : null;
			if (type(h) !== 'array' || !length(h))
				untested++;
			else if (alive(px[m]))
				ok++;
			else if (type(hr) === 'object' && hr.s !== 'bad' && +hr.f > 0 && +hr.f < failn)
				untested++;	/* 只失败过一两次：还没确认不通，不算死的，也不堵门 */
			else
				deadn++;	/* 已确认测不通 */
		}
		const spare = +st.spare[G.where] || 0;
		let act = false;
		if (minv > 0) {
			if (ok < minv && ok < length(og.all)) act = true;	/* 生存线：测得通太少 */
			if (deadn > 0) act = true;	/* 组里有确认死的：换掉 */
			if (capn > 0 && length(og.all) < capn && !spare && ok === length(og.all)) act = true;	/* 全通但组没满、池子也没货：拉订阅补人 */
		}
		if (ok === 0 && untested === length(og.all)) act = false;	/* 一个都没测过：刚启动 / 刚换过，等测完再说 */
		if (!act) continue;
		if (spare > 0) {
			if (!rot) rot = [ ok, length(og.all), spare ];
			continue;
		}
		for (let m in og.all) {
			const id = st.tags[m];
			if (!length(id) || !match(id, /^[A-Za-z0-9_]+$/)) continue;
			const f = popen(sprintf('uci -q get homeproxy.%s.grouphash', id), 'r');
			if (!f) continue;
			const g = trim(f.read('all') || '');
			f.close();
			if (match(g, /^[0-9a-f]{32}$/)) hs[g] = true;
		}
		if (!rsub) rsub = [ ok, length(og.all) ];
	}
	if (rot)
		print(sprintf('OVPN_ROTATE %d %d %d\n', rot[0], rot[1], rot[2]));
	else if (rsub && length(keys(hs)))
		print(sprintf('OVPN_RESUB %d %d %s\n', rsub[0], rsub[1], join(' ', keys(hs))));
}
__HP_TUN_HEALTH__
  chmod 0755 "$HP_SCRIPT/hp_tunnel_health.uc"
  # HP_TUN_SCAN：每天凌晨 4 点把全部候选隧道节点分批实测（含出口国家），出口在中国的排除，换上测得通且最快的
  cat > "$HP_SCRIPT/hp_tunnel_scan.uc" <<'__HP_TUN_SCAN_UC__'
#!/usr/bin/ucode
/* HP_TUN_SCAN：每日隧道节点全量测速的辅助脚本
 *   plan  <工作目录> <每批个数>  从 gen.json / tunnels.json 拆出每批的小配置 bN.json + bN.map（端口\tid\t名称）
 *   diff  <工作目录>             比较新算出的启用组合和正在用的：输出 SAME 或 CHANGED 旧 → 新
 *   apply <工作目录>             把 results（id\t状态\t毫秒\t出口国家）写进 /etc/homeproxy/tunnel-health.json，
 *                               完全相同（只是名字不同）的重复节点一起更新；输出一行汇总 */
'use strict';
import { readfile, writefile, popen } from 'fs';
import { cursor } from 'uci';

const HFILE = '/etc/homeproxy/tunnel-health.json';
const cmd = ARGV[0], W = ARGV[1];
function rjson(p) { try { const j = json(readfile(p) || ''); return (type(j) === 'object') ? j : null; } catch (e) { return null; } }

function strip(o) {
	o = json(sprintf('%J', o));
	delete o.domain_resolver;
	return o;
}

if (cmd === 'plan') {
	const B = +ARGV[2] || 4;
	const gen = rjson(W + '/gen.json'), st = rjson(W + '/tunnels.json');
	if (!gen || !st || type(st.tags) !== 'object') { print('0\n'); exit(0); }
	const want = st.tags, byTag = {};
	for (let o in (gen.endpoints || [])) if (want[o.tag]) byTag[o.tag] = [ 'endpoints', strip(o) ];
	for (let o in (gen.outbounds || [])) if (want[o.tag]) byTag[o.tag] = [ 'outbounds', strip(o) ];
	const extra = {};
	for (let o in (gen.outbounds || [])) if (o.type === 'direct') extra[o.tag] = strip(o);
	let tags = filter(keys(want), (t) => byTag[t]);
	/* HP_SCAN_DEPS：隧道节点的前置（detour）、前置测速组成员、OpenVPN 本机中转（socks 出站 + 入站 + 路由规则）
	 * 都要一起放进测速配置，否则核心直接拒绝启动（dependency[hp-ovr-0] not found），所有 OpenVPN 节点都被误判为测不通。
	 * 中转端口改到 21500 起，避免和正在运行的 HomeProxy 抢端口。 */
	const allOut = {}, allEp = {}, relayTarget = {}, inPort = {}, inRoute = {};
	for (let o in (gen.outbounds || [])) if (o && length(o.tag)) allOut[o.tag] = o;
	for (let o in (gen.endpoints || [])) if (o && length(o.tag)) allEp[o.tag] = o;
	for (let i in (gen.inbounds || [])) if (i && i.listen === '127.0.0.1' && i.listen_port) inPort[i.listen_port] = i.tag;
	for (let r in ((gen.route || {}).rules || []))
		if (r && type(r.inbound) === 'string' && length(r.outbound)) inRoute[r.inbound] = r.outbound;
	/* 本机中转：socks 出站 127.0.0.1:端口 → 同端口的本机入站 → 该入站的路由规则指向的前置 */
	for (let t in keys(allOut)) {
		const o = allOut[t];
		if (o.type === 'socks' && o.server === '127.0.0.1' && inPort[o.server_port] && inRoute[inPort[o.server_port]])
			relayTarget[t] = inRoute[inPort[o.server_port]];
	}
	/* HP_ZERO_EDGE: only scan tunnel chains with no ordinary proxy detour;
	 * an OpenVPN/MASQUE node behind a Worker front would spend quota. */
	const hp_scan_tunnel = { warp:1, masque:1, 'masque-client':1, wireguard:1, awg:1,
		amneziawg:1, 'openvpn-client':1, 'openvpn-server':1, direct:1 };
	let hp_scan_safe; hp_scan_safe = function(tag, seen) {
		if (!tag || seen[tag]) return false;
		const o = allEp[tag] || allOut[tag];
		if (!o) return false;
		seen[tag] = true;
		let ok = false;
		const detour_ok = !length(o.detour || '') || hp_scan_safe(o.detour, seen);
		if (detour_ok) {
			if (hp_scan_tunnel[o.type]) ok = true;
			else if (relayTarget[tag]) ok = hp_scan_safe(relayTarget[tag], seen);
			else if (type(o.outbounds) === 'array' && length(o.outbounds) &&
				index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
				ok = true;
				for (let m in o.outbounds) if (!hp_scan_safe(m, seen)) { ok = false; break; }
			}
		}
		delete seen[tag];
		return ok;
	};
	tags = filter(tags, (t) => hp_scan_safe(t, {}));
	function addDeps(cfg, item, seen, relayPort) {
		let refs = [];
		if (length(item.detour)) push(refs, item.detour);
		if (type(item.outbounds) === 'array') for (let m in item.outbounds) push(refs, m);
		for (let t in refs) {
			if (seen[t]) continue;
			seen[t] = true;
			if (allEp[t]) {
				const x = strip(allEp[t]);
				push(cfg.endpoints, x);
				addDeps(cfg, x, seen, relayPort);
			} else if (allOut[t]) {
				if (allOut[t].type === 'direct' || allOut[t].type === 'block') continue;
				const x = strip(allOut[t]);
				if (relayTarget[t] && x.type === 'socks') {
					const port = relayPort[0]++;
					x.server_port = port;
					push(cfg.inbounds, { type: 'socks', tag: 'scan-' + t, listen: '127.0.0.1', listen_port: port });
					unshift(cfg.route.rules, { inbound: [ 'scan-' + t ], action: 'route', outbound: relayTarget[t] });
					push(cfg.outbounds, x);
					addDeps(cfg, { detour: relayTarget[t] }, seen, relayPort);
				} else {
					push(cfg.outbounds, x);
					addDeps(cfg, x, seen, relayPort);
				}
			}
		}
	}
	function mk(list, path) {
		const cfg = {
			log: { level: 'error', timestamp: false },
			dns: { servers: [ { tag: 'scan-dns', type: 'udp', server: '223.5.5.5' } ], final: 'scan-dns' },
			inbounds: [], outbounds: [], endpoints: [],
			route: { rules: [], final: 'direct-out', auto_detect_interface: true,
			         default_domain_resolver: { action: 'route', server: 'scan-dns' } }
		};
		let haveDirect = false;
		for (let t, o in extra) { push(cfg.outbounds, o); if (t === 'direct-out') haveDirect = true; }
		if (!haveDirect) push(cfg.outbounds, { type: 'direct', tag: 'direct-out' });
		let map = '';
		const seen = {}, relayPort = [ 21500 ];
		for (let t in extra) seen[t] = true;
		seen['direct-out'] = true;
		for (let t in list) seen[t] = true;
		for (let j = 0; j < length(list); j++) {
			const t = list[j], port = 21000 + j;
			push(cfg[byTag[t][0]], byTag[t][1]);
			addDeps(cfg, byTag[t][1], seen, relayPort);
			push(cfg.inbounds, { type: 'mixed', tag: 'scan-in-' + j, listen: '127.0.0.1', listen_port: port });
			push(cfg.route.rules, { inbound: [ 'scan-in-' + j ], action: 'route', outbound: t });
			map += sprintf('%d\t%s\t%s\n', port, want[t], t);
		}
		if (!length(cfg.endpoints)) delete cfg.endpoints;
		writefile(path + '.json', sprintf('%.J\n', cfg));
		writefile(path + '.map', map);
	}
	let n = 0;
	for (let i = 0; i < length(tags); i += B) {
		n++;
		const list = slice(tags, i, i + B);
		mk(list, sprintf('%s/b%d', W, n));
		/* 某个节点配置有问题会让整批核心起不来：再备一份单个节点的配置，整批失败时逐个测 */
		if (length(list) > 1)
			for (let j = 0; j < length(list); j++)
				mk([ list[j] ], sprintf('%s/b%d_%d', W, n, j));
	}
	print(n + '\n');
	exit(0);
}

if (cmd === 'apply') {
	const uci = cursor();
	uci.load('homeproxy');
	function key(cfg) {
		let k = [];
		for (let n in sort(keys(cfg))) {
			if (substr(n, 0, 1) === '.' || n === 'label' || n === 'grouphash') continue;
			let v = cfg[n];
			if (type(v) === 'array') v = join(',', v);
			if (n === 'masque_link') v = replace('' + v, /#.*$/, '');
			push(k, n + '=' + v);
		}
		return join('&', k);
	}
	/* 和生成器 hp_tun_fp 同一个算法：记录里带节点指纹，节点换了服务器旧记录自动作废 */
	function hp_fp(str) {
		let h = 5381;
		for (let i = 0; i < length(str); i++)
			h = (h * 33 + ord(str, i)) % 4294967296;
		return sprintf('%08x', h);
	}
	const byKey = {};
	uci.foreach('homeproxy', 'node', (s) => {
		if (s.type !== 'masque' && s.type !== 'wireguard') return;
		const k = key(s);
		byKey[k] = byKey[k] || [];
		push(byKey[k], s['.name']);
	});
	const health = rjson(HFILE) || {}, now = time();
	let good = [], ncn = 0, nbad = 0, total = 0;
	for (let l in split(readfile(W + '/results') || '', '\n')) {
		const f = split(l, '\t');
		if (length(f) < 4) continue;
		const id = f[0], s = f[1], d = +f[2] || 0, loc = f[3] || '';
		const cfg = uci.get_all('homeproxy', id);
		if (!cfg) continue;
		total++;
		const ck = key(cfg), fp = hp_fp(ck);
		const rec = (s === 'good') ? { s: 'good', d: d, t: now, loc: loc, k: fp } :
			(s === 'cn') ? { s: 'cn', t: now, loc: 'CN', k: fp } : { s: 'bad', t: now, k: fp };
		for (let x in (byKey[ck] || [ id ])) health[x] = rec;
		if (s === 'good') push(good, [ d, cfg.label || id, loc ]);
		else if (s === 'cn') ncn++;
		else nbad++;
	}
	const ids = {};
	uci.foreach('homeproxy', 'node', (s) => { ids[s['.name']] = true; });
	for (let x in keys(health)) if (!ids[x]) delete health[x];
	writefile(HFILE + '.tmp', sprintf('%J', health)) && system(sprintf("mv '%s.tmp' '%s'", HFILE, HFILE));
	sort(good, (a, b) => a[0] - b[0]);
	let top = [];
	for (let i = 0; i < length(good) && i < 5; i++) push(top, sprintf('%s %dms %s', good[i][1], good[i][0], good[i][2]));
	printf('实测 %d 个（去重后）：通 %d 个、出口在中国 %d 个（已排除）、不通 %d 个。最快：%s\n',
		total, length(good), ncn, nbad, length(top) ? join('；', top) : '无');
	exit(0);
}

if (cmd === 'diff') {
	const nw = rjson(W + '/tunnels.json'), cur = rjson('/var/run/homeproxy/hp-tunnels.json');
	if (!nw || type(nw.tags) !== 'object') { print('ERR\n'); exit(0); }
	const a = sort(keys((cur && cur.tags) || {})), b = sort(keys(nw.tags));
	if (join('\n', a) === join('\n', b))
		print('SAME\n');
	else
		printf('CHANGED %s → %s\n', length(a) ? join('、', a) : '无', length(b) ? join('、', b) : '无');
	exit(0);
}
__HP_TUN_SCAN_UC__
  cat > "$WORK/hp_tunnel_scan.sh" <<'__HP_TUN_SCAN_SH__'
#!/bin/sh
# HP_TUN_SCAN：每天凌晨把所有候选 MASQUE / WARP / WireGuard 隧道节点分批实测一遍（含出口国家），
# 出口在中国的排除，测得通的按延迟排序；每组该启用的组合变了才重启 HomeProxy，没变就不动。
# 测速期间 HomeProxy 照常运行：另起一个只装几个待测节点的小核心（程序文件和正在跑的核心共用内存，
# 额外占的只是它自己的运行内存，用 GOMEMLIMIT 压住）；可用内存不够就等、再不够就停止测速，绝不挤掉正在跑的核心。
# 关闭：uci set homeproxy.config.hp_tunnel_scan=0 && uci commit homeproxy
# 手动跑：sh /etc/homeproxy/scripts/hp_tunnel_scan.sh now
RUN_DIR='/var/run/homeproxy'
LOG="$RUN_DIR/homeproxy.log"
W='/tmp/hp-scan'
LOCK='/var/run/hp-tunnel-scan.lock'
PROG='/usr/bin/hiddify-core'
UC='/etc/homeproxy/scripts/hp_tunnel_scan.uc'
mkdir -p "$RUN_DIR"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [SCAN] $*" >> "$LOG"; [ -t 1 ] && echo "[SCAN] $*"; }

[ "$(uci -q get homeproxy.config.hp_tunnel_scan)" = 0 ] && [ "$1" != now ] && exit 0
[ -x "$PROG" ] || { log '没装 hiddify-core 核心程序，不测。'; exit 0; }
# 测速临时核心的命令行里都带 /tmp/hp-scan/；测速脚本被意外杀掉（如 SSH 断开）时它会变成孤儿一直占内存
orphans() { for p in $(pidof hiddify-core 2>/dev/null); do grep -q '/tmp/hp-scan/' "/proc/$p/cmdline" 2>/dev/null && echo "$p"; done; }
if ! mkdir "$LOCK" 2>/dev/null; then
	op=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then log '上一次测速还没结束，跳过。'; exit 0; fi
	rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || exit 0
	log '上一次测速没正常结束（锁还在、进程已没了），接着测。'
fi
echo $$ > "$LOCK/pid"
for p in $(orphans); do kill "$p" 2>/dev/null; log "清掉上次测速留下的临时核心（PID $p）。"; done
CORE=
cleanup() { [ -n "$CORE" ] && kill "$CORE" 2>/dev/null; rm -rf "$W" "$LOCK"; }
trap cleanup EXIT INT TERM HUP

MAIN=$(uci -q get homeproxy.config.main_node)
[ -z "$MAIN" ] || [ "$MAIN" = nil ] && { log '主节点是「禁用」，不测。'; exit 0; }
n=0
while ps w 2>/dev/null | grep -q '[s]ubscription_update_worker\|[u]pdate_subscription_one'; do
	n=$((n + 1)); [ "$n" -gt 60 ] && { log '订阅一直在更新，今天跳过测速。'; exit 0; }
	sleep 30
done

rm -rf "$W"; mkdir -p "$W/conf"
cp /etc/config/* "$W/conf/" 2>/dev/null
uci -q -c "$W/conf" set homeproxy.config.hp_scan_all=1
uci -q -c "$W/conf" commit homeproxy
sed -e "s#^const uci = cursor();#const uci = cursor('$W/conf');#" \
    -e "s#RUN_DIR + '/hiddify-core-c.json'#'$W/gen.json'#g" \
    -e "s#RUN_DIR + '/hp-tunnels.json'#'$W/tunnels.json'#g" \
    -e "s#RUN_DIR + '/homeproxy.log'#'$W/gen.log'#g" \
    /etc/homeproxy/scripts/generate_client.uc > "$W/gen.uc"
log '开始每日隧道节点测速：先生成全部候选节点…'
ucode -S -L /etc/homeproxy/scripts "$W/gen.uc" >/dev/null 2>"$W/gen.err"
B=$(uci -q get homeproxy.config.hp_tunnel_scan_batch); B=${B:-3}
MINMEM=$(uci -q get homeproxy.config.hp_tunnel_scan_minmem); MINMEM=${MINMEM:-30}
mem() { awk '/^MemAvailable:/{print int($2 / 1024)}' /proc/meminfo; }
NB=$(ucode -S "$UC" plan "$W" "$B" 2>>"$W/gen.err")
if [ -z "$NB" ] || [ "$NB" = 0 ]; then
	if [ ! -s "$W/gen.json" ]; then
		cp "$W/gen.err" /tmp/hp-scan.gen.err 2>/dev/null
		log "生成候选节点配置失败，今天不测（完整报错见 /tmp/hp-scan.gen.err）：$(grep -v '^[[:space:]]*$' "$W/gen.err" 2>/dev/null | head -n 2 | tr '\n' ' ' | cut -c1-200)"
	else
		log '当前在用的分组里没有需要测速的隧道节点（MASQUE / WARP / WireGuard / OpenVPN；出口在中国或名字带 CN 的不算），今天不用测。'
	fi
	exit 0
fi
TOTAL=$(ls "$W"/b*.map | grep -v "_" | xargs cat | wc -l)

WAS=
pidof hiddify-core >/dev/null 2>&1 && WAS=1
log "共 $TOTAL 个不重复的隧道节点，分 $NB 批测（每批 $B 个）；HomeProxy 照常运行，可用内存 $(mem) MB。"
T0=$(date +%s)
: > "$W/results"
# 起一个临时核心测一份配置（几个节点各占一个本地端口，同时测）；核心起不来返回 1
test_cfg() {
	GOMEMLIMIT=32MiB GOGC=50 "$PROG" srun --config "$1.json" > "$W/core.log" 2>&1 &
	CORE=$!
	# 看着内存：可用内存掉到 15MB 以下立刻杀掉测速核心，保护正在跑的 HomeProxy
	( c=$CORE; while kill -0 "$c" 2>/dev/null; do
		[ "$(mem)" -lt 15 ] && { kill "$c" 2>/dev/null; : > "$W/lowmem"; break; }
		sleep 1
	done ) >/dev/null 2>&1 &
	first=$(head -n 1 "$1.map" | cut -f1)
	k=0
	while :; do
		kill -0 "$CORE" 2>/dev/null || { wait "$CORE" 2>/dev/null; CORE=; return 1; }
		netstat -ltn 2>/dev/null | grep -q "127.0.0.1:$first " && break
		if [ "$k" -ge 120 ]; then kill "$CORE" 2>/dev/null; wait "$CORE" 2>/dev/null; CORE=; return 1; fi
		sleep 2; k=$((k + 2))
	done
	sleep 3
	rm -f "$W"/r.*
	while IFS="$(printf '\t')" read -r port id tag; do
		(
			loc=; t=0
			for try in 1 2; do
				out=$(curl -s -m 12 -x "socks5h://127.0.0.1:$port" -w '\nHPT=%{time_total}' https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
				loc=$(echo "$out" | sed -n 's/^loc=//p')
				if [ -n "$loc" ]; then
					t=$(echo "$out" | sed -n 's/^HPT=//p' | awk '{printf "%d", $1 * 1000}')
					break
				fi
			done
			if [ -z "$loc" ]; then res=bad; elif [ "$loc" = CN ]; then res=cn; else res=good; fi
			printf '%s\t%s\t%s\t%s\n' "$id" "$res" "$t" "$loc" > "$W/r.$port.tmp" && mv "$W/r.$port.tmp" "$W/r.$port"
		) </dev/null >/dev/null 2>&1 &
	done < "$1.map"
	want=$(wc -l < "$1.map")
	k=0
	while [ "$(ls "$W"/r.[0-9]* 2>/dev/null | grep -vc tmp)" -lt "$want" ] && [ "$k" -lt 45 ]; do sleep 1; k=$((k + 1)); done
	cat "$W"/r.[0-9]* 2>/dev/null | grep -v '^$' >> "$W/results"
	rm -f "$W"/r.*
	kill "$CORE" 2>/dev/null; wait "$CORE" 2>/dev/null; CORE=
	sleep 1
	return 0
}
mark_bad() {
	cut -f2 "$1.map" | sed 's/$/\tbad\t0\t-/' >> "$W/results"
	echo "$(cut -f3 "$1.map" | tr '\n' ' ')：$(grep -m1 -i 'fatal' "$W/core.log" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-120)" >> "$W/fatal"
}
i=1
while [ "$i" -le "$NB" ]; do
	k=0
	while [ "$(mem)" -lt "$MINMEM" ] && [ "$k" -lt 60 ]; do sleep 5; k=$((k + 5)); done
	if [ "$(mem)" -lt "$MINMEM" ] || [ -f "$W/lowmem" ]; then
		log "可用内存只有 $(mem) MB（要 ${MINMEM} MB 以上才测，hp_tunnel_scan_minmem 可调），为了不挤掉正在跑的 HomeProxy，剩下 $((NB - i + 1)) 批今天不测。"
		break
	fi
	if ! test_cfg "$W/b$i"; then
		if [ -f "$W/b${i}_0.json" ]; then
			j=0
			while [ -f "$W/b${i}_$j.json" ]; do
				test_cfg "$W/b${i}_$j" || mark_bad "$W/b${i}_$j"
				j=$((j + 1))
			done
		else
			mark_bad "$W/b$i"
		fi
	fi
	i=$((i + 1))
done
[ -s "$W/fatal" ] && log "有 $(wc -l < "$W/fatal") 份配置核心直接拒绝启动（节点参数有问题，记为测不通）：$(head -n 2 "$W/fatal" | tr '\n' ' ')"
SUM=$(ucode -S "$UC" apply "$W" 2>&1 | tail -n 1)
log "测速完成，用时 $(( $(date +%s) - T0 )) 秒。$SUM"
# 按新的测速记录重新算一遍每组该启用哪几个，和正在用的比较：变了才重启
if [ -n "$WAS" ]; then
	uci -q -c "$W/conf" delete homeproxy.config.hp_scan_all
	uci -q -c "$W/conf" commit homeproxy
	rm -f "$W/tunnels.json"
	ucode -S -L /etc/homeproxy/scripts "$W/gen.uc" >/dev/null 2>>"$W/gen.err"
	CH=$(ucode -S "$UC" diff "$W" 2>/dev/null | tail -n 1)
	case "$CH" in
	SAME*) log '每组启用的隧道节点没变，不重启。' ;;
	CHANGED*)
		log "启用的隧道节点要换：${CH#CHANGED }。重新应用 HomeProxy（只换隧道节点时核心原地热重载，几秒恢复；国内照常）。"
		/etc/init.d/homeproxy reload >/dev/null 2>&1
		;;
	*) log '没能比较新旧组合，保持现状不重启。' ;;
	esac
fi
__HP_TUN_SCAN_SH__
  sh -n "$WORK/hp_tunnel_scan.sh" || fail 'hp_tunnel_scan.sh 语法预检失败'
  cp "$WORK/hp_tunnel_scan.sh" "$HP_SCRIPT/hp_tunnel_scan.sh"
  chmod 0755 "$HP_SCRIPT/hp_tunnel_scan.sh" "$HP_SCRIPT/hp_tunnel_scan.uc"
  mkdir -p "${HP_CRONTAB%/*}" 2>/dev/null; touch "$HP_CRONTAB" 2>/dev/null || true
  if ! grep -Fq '#hp-tunscan' "$HP_CRONTAB" 2>/dev/null; then
    echo '0 4 * * * /bin/sh /etc/homeproxy/scripts/hp_tunnel_scan.sh #hp-tunscan' >> "$HP_CRONTAB" || say '警告：没能写入每日测速计划任务'
    if [ -z "${HPL_ROOT:-}" ] && [ -x /etc/init.d/cron ]; then /etc/init.d/cron restart >/dev/null 2>&1 || true; fi
  fi
  hp_init_fast
  hp_fast2_lean_compat
  hp_init_lean
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_FAILOPEN' "$HP_INITD" && return 0
  _t="$WORK/initd-guard.$$"
  awk '
    !a && $0 == "start_service() {" { print; getline; print; print "\trm -rf \"$RUN_DIR/hp-guard.stop\" \"$RUN_DIR/failopen\"  # HP_FAILOPEN"; print "\trm -rf \"$RUN_DIR/failclosed\"; rm -f /etc/nftables.d/hp-blackhole.nft  # HP_FAILCLOSED：撤掉上次停止留下的黑洞（接管随后由本服务重建）"; a = 1; next }
    !b && $0 == "\tprocd_open_instance \"log-cleaner\"" {
      print "\t# HP_FAILOPEN：直连保护（核心卡死 / 崩溃 / 启动慢时国内不断网）；uci set homeproxy.config.hp_failopen=0 可关闭"
      print "\tlocal hp_failopen"
      print "\tconfig_get_bool hp_failopen \"config\" \"hp_failopen\" \"1\""
      print "\tif [ \"$outbound_node\" != \"nil\" ] && [ \"$hp_failopen\" = \"1\" ] && [ -x \"$HP_DIR/scripts/hp_guard.sh\" ]; then"
      print "\t\tprocd_open_instance \"hp-guard\""
      print "\t\tprocd_set_param command \"$HP_DIR/scripts/hp_guard.sh\" \"$DNSMASQ_DIR\""
      print "\t\tprocd_set_param respawn"
      print "\t\tprocd_close_instance"
      print "\tfi"
      print ""
      b = 1
    }
    !c && $0 == "stop_service() {" {
      print
      print "\t# HP_FAILOPEN：先让直连保护停手，避免它在停止过程中把规则写回去"
      print "\tmkdir -p \"$RUN_DIR\"; touch \"$RUN_DIR/hp-guard.stop\""
      print "\t[ -s \"$RUN_DIR/hp-guard.pid\" ] && kill \"$(cat \"$RUN_DIR/hp-guard.pid\")\" 2>\"/dev/null\""
      print "\trm -rf \"$RUN_DIR/failopen\" \"$RUN_DIR/hp-guard.pid\" \"$RUN_DIR/hp-guard.probe\""
      print "\t# HP_FAILCLOSED：fail-closed 模式下停止服务也绝不直连——装上黑洞（只放行国内/内网转发），下次启动自动撤"
      print "\tif [ \"$(uci -q get \"$CONF.config.hp_fail_mode\")\" = \"closed\" ] && [ -x \"$HP_DIR/scripts/hp_blackhole.sh\" ]; then"
      print "\t\tsh \"$HP_DIR/scripts/hp_blackhole.sh\" >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1"
      print "\tfi"
      print "\trm -rf \"$RUN_DIR/failclosed\""
      c = 1; next
    }
    { print }
    END { if (!a || !b || !c) exit 51 }' "$HP_INITD" > "$_t" || { rm -f "$_t"; say '警告：启动脚本锚点不匹配，未装直连保护（HP_FAILOPEN）'; return 0; }
  cat "$_t" > "$HP_INITD"; rm -f "$_t"
}

# HP_FAILCLOSED：停机黑洞生成脚本（独立文件，停止服务时由 init 调用）
hp_failclosed_files() {
  cat > "$WORK/hp_blackhole.sh" <<'__HP_BLACKHOLE__'
#!/bin/sh
# HP_FAILCLOSED: generate /etc/nftables.d/hp-blackhole.nft — while HomeProxy is stopped,
# forwarded traffic may only reach domestic/private addresses; everything else is dropped.
# The file is removed automatically when HomeProxy starts again.
D=/etc/nftables.d
F=$D/hp-blackhole.nft
R=/etc/homeproxy/resources
mkdir -p "$D"
L4=""; L6=""
for f in "$R"/*.txt; do
  [ -f "$f" ] || continue
  case "$(basename "$f" | tr 'A-Z' 'a-z')" in *china*|*chnroute*|*cn_ip*|*china_ip*|*_cn_*|*cn-*) ;; *) continue ;; esac
  L4="$L4 $(grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$' "$f" 2>/dev/null | tr '\n' ' ')"
  L6="$L6 $(grep -E '^[0-9a-fA-F:]+/[0-9]+$' "$f" 2>/dev/null | tr '\n' ' ')"
L4=$(echo $L4 | tr ' ' '\n' | sort -u | tr '\n' ' ')
L6=$(echo $L6 | tr ' ' '\n' | sort -u | tr '\n' ' ')
done
N4=$(echo $L4 | wc -w); N6=$(echo $L6 | wc -w)
{
  echo "# HP_FAILCLOSED blackhole (cn4=$N4 cn6=$N6); removed automatically when HomeProxy starts"
  echo "table inet hp_blackhole {"
  [ "$N4" -gt 0 ] && echo "  set cn4 { type ipv4_addr; flags interval; elements = { $(echo $L4 | sed 's/ /, /g') } }"
  [ "$N6" -gt 0 ] && echo "  set cn6 { type ipv6_addr; flags interval; elements = { $(echo $L6 | sed 's/ /, /g') } }"
  echo "  chain fwd {"
  echo "    type filter hook forward priority -10; policy accept;"
  echo "    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4 } accept"
  [ "$N4" -gt 0 ] && echo "    ip daddr @cn4 accept"
  echo "    ip6 daddr { ::1/128, fe80::/10, fc00::/7, ff00::/8 } accept"
  [ "$N6" -gt 0 ] && echo "    ip6 daddr @cn6 accept"
  echo "    drop"
  echo "  }"
  echo "}"
} > "$F"
echo "hp-blackhole: $F written (cn4=$N4 cn6=$N6)"
__HP_BLACKHOLE__
  sh -n "$WORK/hp_blackhole.sh" || fail 'hp_blackhole.sh 语法预检失败'
  cp "$WORK/hp_blackhole.sh" "$HP_SCRIPT/hp_blackhole.sh"
  chmod 0755 "$HP_SCRIPT/hp_blackhole.sh"
}

# HP_FAILCLOSED：给已经装过 HP_FAILOPEN / HP_FAST_START 的 init 补装 fail-closed（全新安装走各补丁本体，不进这里）
hp_init_failclosed_upgrade() {
  [ -f "$HP_INITD" ] || return 0
  grep -Fq 'HP_FAILCLOSED' "$HP_INITD" && return 0
  grep -Fq 'HP_FAILOPEN' "$HP_INITD" || return 0
  mkdir -p "$WORK/fc"
  cat > "$WORK/fc/fc.awk" <<'__HP_FC_AWK__'
!u1 && $0 == "\trm -rf \"$RUN_DIR/hp-guard.stop\" \"$RUN_DIR/failopen\"  # HP_FAILOPEN" {
  print "\t# HP_FAILCLOSED：fail-closed 帮手（升级补装）"
  print "\thp_fail_closed() {"
  print "\t\t[ \"$(uci -q get \"$CONF.config.hp_fail_mode\")\" = \"closed\" ]"
  print "\t}"
  print "\thp_cn_dns_conf() {"
  print "\t\tlocal s ips=\"\""
  print "\t\tfor s in $(uci -q get \"$CONF.dns.china_dns_server\" 2>/dev/null); do"
  print "\t\t\tcase \"$s\" in *[!0-9a-fA-F.:]*) continue ;; esac"
  print "\t\t\tips=\"$ips $s\""
  print "\t\tdone"
  print "\t\t[ -n \"$ips\" ] || ips=\" 223.5.5.5 119.29.29.29 180.76.76.76\""
  print "\t\t{"
  print "\t\t\techo \"# HP_FAILCLOSED: domestic-only DNS (auto-restored)\""
  print "\t\t\techo \"no-resolv\""
  print "\t\t\tfor s in $ips; do echo \"server=$s\"; done"
  print "\t\t} > \"$1\""
  print "\t}"
  print
  print "\trm -rf \"$RUN_DIR/failclosed\"; rm -f /etc/nftables.d/hp-blackhole.nft  # HP_FAILCLOSED"
  u1 = 1; next
}
!u2 && $0 == "\t\tif hp_defer_ok; then" {
  print "\t\tif hp_fail_closed; then"
  print "\t\t\t# HP_FAILCLOSED：启动窗口不撤接管——DNS 先切国内直连版、防火墙照常生效，核心 DNS 就绪后由守护换回"
  print "\t\t\tmkdir -p \"$RUN_DIR/failclosed\""
  print "\t\t\t[ -e \"$DNSMASQ_DIR/redirect-dns.conf\" ] && cp \"$DNSMASQ_DIR/redirect-dns.conf\" \"$RUN_DIR/failclosed/redirect-dns.conf\""
  print "\t\t\thp_cn_dns_conf \"$DNSMASQ_DIR/redirect-dns.conf\""
  print "\t\t\tdate +%s > \"$RUN_DIR/failclosed/since\""
  print "\t\t\t: > \"$RUN_DIR/failclosed/boot\""
  print "\t\t\t/etc/init.d/dnsmasq restart >/dev/null 2>&1"
  print "\t\telif hp_defer_ok; then"
  u2 = 1; next
}
!u4 && $0 == "\trm -rf \"$RUN_DIR/failopen\" \"$RUN_DIR/hp-guard.pid\" \"$RUN_DIR/hp-guard.probe\"" {
  print
  print "\t# HP_FAILCLOSED：fail-closed 模式下停止服务也绝不直连——装上黑洞（只放行国内/内网转发），下次启动自动撤"
  print "\tif [ \"$(uci -q get \"$CONF.config.hp_fail_mode\")\" = \"closed\" ] && [ -x \"$HP_DIR/scripts/hp_blackhole.sh\" ]; then"
  print "\t\tsh \"$HP_DIR/scripts/hp_blackhole.sh\" >/dev/null 2>&1 && fw4 reload >/dev/null 2>&1"
  print "\tfi"
  print "\trm -rf \"$RUN_DIR/failclosed\""
  u4 = 1; next
}
{ print }
END { if (!u1 || !u2 || !u4) { printf "missing:%s%s%s\n", u1?"":" u1", u2?"":" u2", u4?"":" u4" > "/dev/stderr"; exit 52 } }
__HP_FC_AWK__
  _t="$WORK/initd-fc.$$"
  if awk -f "$WORK/fc/fc.awk" "$HP_INITD" > "$_t" 2>"$WORK/fc/err" && sh -n "$_t"; then
    cat "$_t" > "$HP_INITD"
  else
    say "警告：fail-closed 升级补丁锚点不匹配，未装（HP_FAILCLOSED）$(cat "$WORK/fc/err" 2>/dev/null)"
  fi
  rm -f "$_t"
}

subscription_layer_extend() {
  if [ -d /var/run/homeproxy/subscription-update.lock ] || [ -d /var/run/homeproxy/subscription-update.worker.lock ] || [ -s /var/run/homeproxy/subscription-update.queue ]; then
    # HP_STALE_QUEUE_HEAL: a lock/queue without any live updater process is stale (it blocks every later update forever).
    if ps w 2>/dev/null | grep -E 'subscription_update_worker\.sh|update_subscription_one\.sh|update_subscriptions\.uc' | grep -v grep >/dev/null 2>&1; then
      fail '订阅更新任务正在运行；等它结束（或执行：kill $(ps w | grep -E "subscription_update_worker|update_subscription_one|update_subscriptions.uc" | grep -v grep | awk "{print \$1}")）后再安装'
    fi
    say '发现残留的订阅更新锁/队列（没有任何更新进程在运行），已自动清理'
    rm -rf /var/run/homeproxy/subscription-update.lock /var/run/homeproxy/subscription-update.worker.lock /var/run/homeproxy/subscription-update.queue.lock
    rm -f /var/run/homeproxy/subscription-update.queue /var/run/homeproxy/subscription-update.active
    for st in /var/run/homeproxy/subscription-update-*.status; do
      [ -f "$st" ] || continue
      case "$(sed -n '1p' "$st")" in queued|running) printf 'error\n上次任务异常中断，已清理；请重新点更新。\n' > "$st" ;; esac
    done
  fi
  cat > "$WORK/wget-result-insert.txt" <<'__HP_WGET_RESULT__'
/* Return wget body and exit status separately; keep the original wGET API intact. */
export function wGETResult(url, ua, timeout) {
	if (!url || type(url) !== 'string')
		return { content: null, error: 'invalid URL' };
	if (!ua)
		ua = 'Wget/1.21 (HomeProxy, like v2rayN)';
	if (!timeout || int(timeout) < 1)
		timeout = 10;
	const output = executeCommand(`/usr/bin/wget -qO- --user-agent ${shellQuote(ua)} --timeout=${int(timeout)} --tries=1 ${shellQuote(url)}`);
	if (!output)
		return { content: null, error: 'wget execution failed' };
	if (output.exitcode !== 0)
		return { content: null, error: trim(output.stderr || '') || sprintf('wget exit status %d', output.exitcode) };
	if (output.binary)
		return { content: null, error: 'subscription response is binary' };
	const content = trim(output.stdout || '');
	if (!length(content))
		return { content: null, error: 'empty subscription response' };
	return { content, error: null };
};
__HP_WGET_RESULT__

  cat > "$WORK/updater-fetch-insert.txt" <<'__HP_UPDATER_FETCH__'
/* HP_SUB_FETCH_PROXY_V1: external subscriptions are fetched through the
 * existing main proxy group (local mixed inbound), with retries. MASQUE
 * subscriptions also go through the proxy. Removing the speed-test clone
 * tunnel never meant subscription direct fetch. Localhost subscriptions
 * (virtual/local files) stay local; direct is only a last resort. */
function hp_sub_mixed_port() {
	let port = '';
	try { port = uci.get(uciconfig, 'infra', 'mixed_port') || uci.get(uciconfig, 'config', 'mixed_port') || ''; } catch (e) { port = ''; }
	port = '' + port;
	return match(port, /^[0-9]+$/) ? port : '5330';
}

function fetch_via_local_proxy(url, ua) {
	const agent = shellQuote(ua || 'Wget/1.21 (HomeProxy, like v2rayN)');
	const target = shellQuote(url);
	const port = hp_sub_mixed_port();
	let output = null;
	if (system('command -v curl >/dev/null 2>&1') === 0) {
		output = executeCommand(`curl -fsSL --connect-timeout 10 --max-time 30 -A ${agent} -x ${shellQuote('socks5h://127.0.0.1:' + port)} ${target}`);
	} else {
		output = executeCommand(`http_proxy=${shellQuote('http://127.0.0.1:' + port)} https_proxy=${shellQuote('http://127.0.0.1:' + port)} /usr/bin/wget -qO- --user-agent ${agent} --timeout=30 --tries=1 ${target}`);
	}
	if (output && output.exitcode === 0 && !output.binary && !isEmpty(output.stdout))
		return { content: trim(output.stdout), error: null };
	let detail = output ? trim(output.stderr || '') : 'proxy command unavailable';
	if (!length(detail) && output)
		detail = sprintf('proxy exit status %d', output.exitcode);
	return { content: null, error: detail || 'main proxy fetch failed' };
}

function fetch_subscription(url, ua) {
	if (match(url || '', /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?\//i)) {
		let local_result = { content: null, error: 'not tried' };
		for (let attempt = 1; attempt <= 3; attempt++) {
			local_result = wGETResult(url, ua, 10);
			if (!isEmpty(local_result.content))
				return local_result;
			if (attempt < 3)
				sleep(1500);
		}
		return { content: null, error: sprintf('local subscription fetch failed after 3 tries: %s', local_result.error || 'unknown error') };
	}
	let result = { content: null, error: 'not tried' };
	for (let attempt = 1; attempt <= 3; attempt++) {
		result = fetch_via_local_proxy(url, ua);
		if (!isEmpty(result.content)) {
			log('Subscription fetched through existing main proxy group.');
			return result;
		}
		if (attempt < 3) {
			log(sprintf('Main proxy fetch failed (%s); retrying through main proxy in 1.5 seconds (%d/3).', result.error || 'unknown error', attempt + 1));
			sleep(1500);
		}
	}
	const proxy_error = result.error || 'unknown error';
	log(sprintf('Main proxy fetch failed after 3 tries (%s); trying direct as last resort.', proxy_error));
	result = wGETResult(url, ua, 10);
	if (!isEmpty(result.content))
		return result;
	return { content: null, error: sprintf('main proxy: %s; direct last resort: %s', proxy_error, result.error || 'unknown error') };
}

function hp_core_value(value) {
	if (value === null)
		return '';
	if (type(value) === 'array')
		return join(',', value);
	return '' + value;
}

/* Endpoint fingerprint: credentials and transport endpoint, never the display name. */
function hp_core_key(config) {
	/* HP_MASQUE_DEDUP_SAFE_V2: conservative exact identity; never collapse different credentials or transport. */
	if (config.type === 'masque' && (length(config.masque_link || '') || length(config.masque_json || ''))) {
		let fields = [];
		for (let k in sort(keys(config))) {
			if (k === 'label' || k === 'grouphash' || substr(k, 0, 1) === '.' || substr(k, 0, 2) === '__') continue;
			let v = config[k];
			if (v === null || v === '' || (type(v) === 'array' && !length(v))) continue;
			if (k === 'masque_link') v = replace('' + v, /#.*$/, '');
			push(fields, [k, v]);
		}
		return md5(sprintf('%J', [ 'hp-masque-identity-v2', fields ]));
	}
	return md5(sprintf('%J', [
		hp_core_value(config.type), hp_core_value(config.address), hp_core_value(config.port),
		hp_core_value(config.uuid), hp_core_value(config.username), hp_core_value(config.password),
		hp_core_value(config.transport), hp_core_value(config.ws_host),
		hp_core_value(config.http_host), hp_core_value(config.httpupgrade_host),
		hp_core_value(config.xhttp_host), hp_core_value(config.ws_path),
		hp_core_value(config.http_path), hp_core_value(config.xhttp_path),
		hp_core_value(config.grpc_servicename), hp_core_value(config.tls_sni),
		hp_core_value(config.shadowsocks_encrypt_method), hp_core_value(config.shadowsocks_plugin),
		hp_core_value(config.shadowsocks_plugin_opts), hp_core_value(config.hysteria_auth_payload),
		hp_core_value(config.hysteria_obfs_password)
	]));
}
__HP_UPDATER_FETCH__

  cat > "$WORK/updater-main-start-insert.txt" <<'__HP_MAIN_START__'
	/* Snapshot manual and other-subscription endpoints for HPDEDUP. */
	uci.foreach(uciconfig, ucinode, (cfg) => {
		const key = hp_core_key(cfg);
		if (!cfg.grouphash)
			hp_manual_core[key] = true;
		else {
			if (!hp_other_core[key])
				hp_other_core[key] = {};
			hp_other_core[key][cfg.grouphash] = true;
		}
	});
__HP_MAIN_START__

  cat > "$WORK/updater-endpoint-check-insert.txt" <<'__HP_ENDPOINT_CHECK__'
			const hp_key = hp_core_key(config);
			if (hp_manual_core[hp_key])
				log(sprintf('Endpoint matches a manual node; subscription copy is retained: %s.', config.label));
			if (hp_run_core[hp_key]) {
				log(sprintf('Skipping duplicate endpoint already accepted in this update: %s.', config.label));
				hp_has_duplicate_nodes = true;
				node_cache[groupHash]['__hp_duplicate__'] = true;
				continue;
			}
			if (length(update_target) && hp_other_core[hp_key]) {
				let exists_elsewhere = false;
				for (let existing_group in keys(hp_other_core[hp_key]))
					if (existing_group !== groupHash)
						exists_elsewhere = true;
				if (exists_elsewhere) {
					log(sprintf('Skipping endpoint already owned by another subscription: %s.', config.label));
					hp_has_duplicate_nodes = true;
					node_cache[groupHash]['__hp_duplicate__'] = true;
					continue;
				}
			}
__HP_ENDPOINT_CHECK__

  cat > "$WORK/updater-fetch-block.txt" <<'__HP_FETCH_BLOCK__'
		const fetch_result = fetch_subscription(url, user_agent);
		if (isEmpty(fetch_result.content)) {
			log(sprintf('Failed to fetch resources from %s: %s.', url, fetch_result.error || 'unknown error'));
			continue;
		}
		const res = fetch_result.content;
__HP_FETCH_BLOCK__

  cat > "$WORK/updater-node-diff.txt" <<'__HP_NODE_DIFF__'
			const refreshed_node = node_cache[cfg.grouphash][cfg['.name']];
			const new_keys = {};
			for (let v in keys(refreshed_node)) {
				if (substr(v, 0, 2) === '__')
					continue;
				new_keys[v] = true;
				const next_value = refreshed_node[v];
				const next_empty = next_value === null || next_value === '' ||
					(type(next_value) in ['array', 'object'] && length(next_value) === 0);
				if (!(v in cfg)) {
					if (!next_empty) {
						uci.set(uciconfig, cfg['.name'], v, next_value);
						modified++;
					}
				} else if (sprintf('%J', cfg[v]) !== sprintf('%J', next_value)) {
					if (next_empty)
						uci.delete(uciconfig, cfg['.name'], v);
					else
						uci.set(uciconfig, cfg['.name'], v, next_value);
					modified++;
				}
			}
			for (let v in keys(cfg)) {
				if (substr(v, 0, 1) === '.' || v in new_keys)
					continue;
				uci.delete(uciconfig, cfg['.name'], v);
				modified++;
			}
			refreshed_node.isExisting = true;
__HP_NODE_DIFF__

  # New helper: preserve the original wGET export and add a structured result API.
  if ! grep -Fq 'export function wGETResult(' "$WORK/homeproxy.uc"; then
    insert_before_file "$WORK/homeproxy.uc" '/* Utilities end */' "$WORK/wget-result-insert.txt" || fail 'homeproxy.uc 的 Utilities end 锚点不匹配'
  fi

  # HP_OVPN_AUTO_V1：节点清理（每次启动的 cleanup_urltest、订阅更新后）会把不认识的分流规则节点值改回「保持与主节点一致」，
  # 不加这一项，面板里选了「OpenVPN 自动测速组」一重启就被改回 main-out（日志：Node hp-ovpn-auto is unavailable）。
  if ! grep -Fq "'tailscale', 'hp-ovpn-auto'" "$WORK/homeproxy.uc"; then
    replace_once "$WORK/homeproxy.uc" "'direct-out', 'reject-out', 'tailscale']" "'direct-out', 'reject-out', 'tailscale', 'hp-ovpn-auto']" || fail 'homeproxy.uc 的分流节点白名单锚点不匹配（OpenVPN 自动测速组会被节点清理改回主节点）'
  fi
  grep -Fq "'tailscale', 'hp-ovpn-auto'" "$WORK/homeproxy.uc" || fail 'homeproxy.uc：OpenVPN 自动测速组白名单校验失败'
  # HP_OVPN_GRP_V1：多个测速组 hp-ovpn-auto-1/2/3 同样不能被节点清理改回主节点
  if ! grep -Fq "'hp-ovpn-auto-1'" "$WORK/homeproxy.uc"; then
    replace_once "$WORK/homeproxy.uc" "'tailscale', 'hp-ovpn-auto']" "'tailscale', 'hp-ovpn-auto', 'hp-ovpn-auto-1', 'hp-ovpn-auto-2', 'hp-ovpn-auto-3']" || fail 'homeproxy.uc 的分流节点白名单锚点不匹配（OpenVPN 多个测速组）'
  fi
  grep -Fq "'hp-ovpn-auto-3'" "$WORK/homeproxy.uc" || fail 'homeproxy.uc：OpenVPN 多个测速组白名单校验失败'

  # 面板这边也有一份同样的清理（homeproxy.js 的 reconcileUrltestNodes，保存节点页/删节点时执行），一样要认得 hp-ovpn-auto。
  if ! grep -Fq "'hp-ovpn-auto'" "$WORK/homeproxy.js"; then
    HP_N=$(grep -Eo "node *!== *'tailscale' *&& *!available\[node\]" "$WORK/homeproxy.js" | wc -l | tr -d ' ')
    [ "$HP_N" = 1 ] || fail "homeproxy.js 的分流节点清理锚点不匹配（找到 $HP_N 处）"
    sed -i -E "s/node *!== *'tailscale' *&& *!available\[node\]/node!=='tailscale'\&\&node!=='hp-ovpn-auto'\&\&!available[node]/" "$WORK/homeproxy.js"
  fi
  grep -Fq "node!=='hp-ovpn-auto'" "$WORK/homeproxy.js" || fail 'homeproxy.js：OpenVPN 自动测速组白名单校验失败'
  if ! grep -Fq 'hp-ovpn-auto-[0-9]' "$WORK/homeproxy.js"; then
    replace_once "$WORK/homeproxy.js" "node!=='hp-ovpn-auto'&&" "node!=='hp-ovpn-auto'&&!/^hp-ovpn-auto-[0-9]\$/.test(node)&&" || fail 'homeproxy.js 的分流节点清理锚点不匹配（OpenVPN 多个测速组）'
  fi
  grep -Fq 'hp-ovpn-auto-[0-9]' "$WORK/homeproxy.js" || fail 'homeproxy.js：OpenVPN 多个测速组白名单校验失败'

  # HP_WGET_TRIES1: GNU wget retries 20 times by default, so one unreachable subscription
  # blocked the whole queue for ~9 minutes per attempt. One try, bounded by --timeout.
  for HP_OLD in '--timeout=${int(timeout)} ${shellQuote(url)}' '--timeout=10 ${shellQuote(url)}'; do
    if grep -Fq -- "$HP_OLD" "$WORK/homeproxy.uc"; then
      HP_NEW=$(printf '%s' "$HP_OLD" | sed 's/ \${shellQuote(url)}$/ --tries=1 ${shellQuote(url)}/')
      replace_literal_count "$WORK/homeproxy.uc" "$HP_OLD" "$HP_NEW" "$(grep -Fo -- "$HP_OLD" "$WORK/homeproxy.uc" | wc -l | tr -d ' ')" || fail 'homeproxy.uc 的 wget 重试次数替换失败'
    fi
  done
  if ! grep -Fq 'HP_DEFER_RESTART' "$WORK/update_subscriptions.uc"; then
    HP_RS_N=$(grep -Fo "log('Restarting service...');" "$WORK/update_subscriptions.uc" | wc -l | tr -d ' ')
    [ "$HP_RS_N" -ge 1 ] || fail '订阅更新器找不到重启提示锚点'
    replace_literal_count "$WORK/update_subscriptions.uc" "log('Restarting service...');" "log((getenv('HP_DEFER_RESTART') === '1') ? 'Changes saved; HomeProxy restart deferred until all queued subscription updates finish.' : 'Restarting service...'); /* HP_DEFER_RESTART */" "$HP_RS_N" || fail '订阅更新器重启提示锚点不匹配'
    replace_once "$WORK/update_subscriptions.uc" "return system([ '/etc/init.d/homeproxy', action ]);" "if (getenv('HP_DEFER_RESTART') === '1') { if (action === 'start') { const hpf = open(RUN_DIR + '/subscription-update.restart-pending', 'w'); if (hpf) { hpf.write('' + time()); hpf.close(); } } return 0; } return system([ '/etc/init.d/homeproxy', action ]);" || fail '订阅更新器重启动作锚点不匹配'
  fi
  if grep -Fq -- '--timeout=30 ${target}' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" '--timeout=30 ${target}' '--timeout=30 --tries=1 ${target}' || fail '订阅更新器代理 wget 重试次数替换失败'
  fi
  # Extend only the imports actually used by the updater; retain its original parser and feature query.
  if grep -Fq 'wGET, decodeBase64Str, getTime, isEmpty, parseURL,' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'wGET, decodeBase64Str, getTime, isEmpty, parseURL,' 'wGETResult, decodeBase64Str, getTime, isEmpty, parseURL,' || fail '订阅更新器下载函数导入替换失败'
  elif ! grep -Fq 'wGETResult, decodeBase64Str' "$WORK/update_subscriptions.uc"; then
    fail '订阅更新器导入区既不是原版，也不是已集成版本'
  fi
  if grep -Fq 'reconcileUrltestNodes, validation, HP_DIR, RUN_DIR' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'reconcileUrltestNodes, validation, HP_DIR, RUN_DIR' 'reconcileUrltestNodes, validation, executeCommand, shellQuote, HP_DIR, RUN_DIR' || fail '订阅更新器执行工具导入替换失败'
  fi

  # 经主代理版 fetch 单独一份：旧版迁移时保留已有的 hp_core_*，
  # 只换拉取函数本身，不靠旧版注释锚点（各旧版注释写法不同，靠注释必翻车）。
  cat > "$WORK/updater-fetch-only.txt" <<'__HP_FETCH_ONLY__'
/* HP_SUB_FETCH_PROXY_V1: external subscriptions are fetched through the
 * existing main proxy group (local mixed inbound), with retries. MASQUE
 * subscriptions also go through the proxy. Removing the speed-test clone
 * tunnel never meant subscription direct fetch. Localhost subscriptions
 * (virtual/local files) stay local; direct is only a last resort. */
function hp_sub_mixed_port() {
	let port = '';
	try { port = uci.get(uciconfig, 'infra', 'mixed_port') || uci.get(uciconfig, 'config', 'mixed_port') || ''; } catch (e) { port = ''; }
	port = '' + port;
	return match(port, /^[0-9]+$/) ? port : '5330';
}

function fetch_via_local_proxy(url, ua) {
	const agent = shellQuote(ua || 'Wget/1.21 (HomeProxy, like v2rayN)');
	const target = shellQuote(url);
	const port = hp_sub_mixed_port();
	let output = null;
	if (system('command -v curl >/dev/null 2>&1') === 0) {
		output = executeCommand(`curl -fsSL --connect-timeout 10 --max-time 30 -A ${agent} -x ${shellQuote('socks5h://127.0.0.1:' + port)} ${target}`);
	} else {
		output = executeCommand(`http_proxy=${shellQuote('http://127.0.0.1:' + port)} https_proxy=${shellQuote('http://127.0.0.1:' + port)} /usr/bin/wget -qO- --user-agent ${agent} --timeout=30 --tries=1 ${target}`);
	}
	if (output && output.exitcode === 0 && !output.binary && !isEmpty(output.stdout))
		return { content: trim(output.stdout), error: null };
	let detail = output ? trim(output.stderr || '') : 'proxy command unavailable';
	if (!length(detail) && output)
		detail = sprintf('proxy exit status %d', output.exitcode);
	return { content: null, error: detail || 'main proxy fetch failed' };
}

function fetch_subscription(url, ua) {
	if (match(url || '', /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?\//i)) {
		let local_result = { content: null, error: 'not tried' };
		for (let attempt = 1; attempt <= 3; attempt++) {
			local_result = wGETResult(url, ua, 10);
			if (!isEmpty(local_result.content))
				return local_result;
			if (attempt < 3)
				sleep(1500);
		}
		return { content: null, error: sprintf('local subscription fetch failed after 3 tries: %s', local_result.error || 'unknown error') };
	}
	let result = { content: null, error: 'not tried' };
	for (let attempt = 1; attempt <= 3; attempt++) {
		result = fetch_via_local_proxy(url, ua);
		if (!isEmpty(result.content)) {
			log('Subscription fetched through existing main proxy group.');
			return result;
		}
		if (attempt < 3) {
			log(sprintf('Main proxy fetch failed (%s); retrying through main proxy in 1.5 seconds (%d/3).', result.error || 'unknown error', attempt + 1));
			sleep(1500);
		}
	}
	const proxy_error = result.error || 'unknown error';
	log(sprintf('Main proxy fetch failed after 3 tries (%s); trying direct as last resort.', proxy_error));
	result = wGETResult(url, ua, 10);
	if (!isEmpty(result.content))
		return result;
	return { content: null, error: sprintf('main proxy: %s; direct last resort: %s', proxy_error, result.error || 'unknown error') };
}
__HP_FETCH_ONLY__
  if ! grep -Fq 'HP_SUB_FETCH_PROXY_V1' "$WORK/update_subscriptions.uc" && grep -Fq 'function fetch_subscription(url, ua)' "$WORK/update_subscriptions.uc"; then
    # 旧版订阅拉取（直连版/直连后代理版/测速隧道版）：按函数定义整段换成经主代理重试版，
    # 不认注释锚点；本地双跳分派在 fetch_subscription 内，后面的
    # HP_CHAIN_LOCAL 阶段会按缺失自动补回。重复跑时已无旧函数，直接跳过。
    if grep -Fq 'function hp_core_key(config)' "$WORK/update_subscriptions.uc"; then
      HP_FETCH_SNIPPET="$WORK/updater-fetch-only.txt"
    else
      HP_FETCH_SNIPPET="$WORK/updater-fetch-insert.txt"
    fi
    awk -v snippet="$HP_FETCH_SNIPPET" '
      function scan(s,    i, c, n, d, q) {
        d = 0; q = intemplate ? "`" : ""
        for (i = 1; i <= length(s); i++) {
          c = substr(s, i, 1); n = substr(s, i + 1, 1)
          if (incomment) { if (c == "*" && n == "/") { incomment = 0; i++ } continue }
          if (q != "") {
            if (c == "\\") { i++; continue }
            if (c == q) { q = ""; intemplate = 0 }
            continue
          }
          if (c == "/" && n == "/") break
          if (c == "/" && n == "*") { incomment = 1; i++; continue }
          if (c == "\047" || c == "\"" || c == "`") { q = c; intemplate = (c == "`"); continue }
          if (c == "{") d++
          else if (c == "}") d--
        }
        return d
      }
      dropcomment { if ($0 ~ /\*\//) dropcomment = 0; next }
      /Fetch subscriptions without stopping|HP_ZERO_EDGE: fetch subscriptions|HP_SUB_FETCH_PROXY_V1: external subscriptions/ {
        if ($0 !~ /\*\//) dropcomment = 1
        next
      }
      removing {
        depth += scan($0)
        if (depth <= 0) removing = 0
        next
      }
      /^function hp_sub_mixed_port\(\) \{/ || /^function fetch_via_local_proxy\(url, ua\) \{/ || /^function fetch_subscription\(url, ua\) \{/ {
        if (!inserted) {
          while ((getline line < snippet) > 0) print line
          close(snippet); inserted = 1
        }
        depth = scan($0); removing = (depth > 0); removed++
        next
      }
      { print }
      END { if (!removed || removing) exit 62 }
    ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.direct.tmp" || fail '订阅拉取经主代理升级失败'
    mv "$WORK/update_subscriptions.direct.tmp" "$WORK/update_subscriptions.uc"
    [ "$(grep -Fc 'function fetch_via_local_proxy(url, ua)' "$WORK/update_subscriptions.uc")" = 1 ] || fail '订阅拉取主代理函数重复或缺失'
    [ "$(grep -Fc 'function fetch_subscription(url, ua)' "$WORK/update_subscriptions.uc")" = 1 ] || fail '订阅拉取函数重复或缺失'
    grep -Fq 'HP_SUB_FETCH_PROXY_V1' "$WORK/update_subscriptions.uc" || fail '订阅拉取经主代理标记缺失'
    ! grep -Fq 'hp-netq-public' "$WORK/update_subscriptions.uc" || fail '订阅更新器仍残留测速克隆隧道依赖'
    say '订阅拉取经现有主代理组重试 3 次（本机订阅本地拉取），失败保留旧节点；测速仍零边缘直连'
  elif ! grep -Fq 'function fetch_subscription(url, ua)' "$WORK/update_subscriptions.uc"; then
    insert_before_file "$WORK/update_subscriptions.uc" 'function parse_uri(uri) {' "$WORK/updater-fetch-insert.txt" || fail '订阅更新器解析函数锚点不匹配'
  fi
  # 升级已存在的更新器：不覆盖普通节点指纹，仅为 MASQUE 添加完整身份字段。
  if ! grep -Fq 'HP_MASQUE_DEDUP_SAFE_V2' "$WORK/update_subscriptions.uc"; then
    cat > "$WORK/masque-dedup-v2.txt" <<'__HP_MASQUE_DEDUP_V2__'
	/* HP_MASQUE_DEDUP_SAFE_V2: conservative exact identity; never collapse different credentials or transport. */
	if (config.type === 'masque' && (length(config.masque_link || '') || length(config.masque_json || ''))) {
		let fields = [];
		for (let k in sort(keys(config))) {
			if (k === 'label' || k === 'grouphash' || substr(k, 0, 1) === '.' || substr(k, 0, 2) === '__') continue;
			let v = config[k];
			if (v === null || v === '' || (type(v) === 'array' && !length(v))) continue;
			if (k === 'masque_link') v = replace('' + v, /#.*$/, '');
			push(fields, [k, v]);
		}
		return md5(sprintf('%J', [ 'hp-masque-identity-v2', fields ]));
	}
__HP_MASQUE_DEDUP_V2__
    insert_after_file "$WORK/update_subscriptions.uc" 'function hp_core_key(config) {' "$WORK/masque-dedup-v2.txt" || fail 'MASQUE 去重升级锚点不匹配'
  fi
  [ "$(grep -Fc 'HP_MASQUE_DEDUP_SAFE_V2' "$WORK/update_subscriptions.uc")" = 1 ] || fail 'MASQUE 去重代码重复或缺失'

  if ! grep -Fq 'const hp_manual_core = {}' "$WORK/update_subscriptions.uc"; then
    # The endpoint check is inserted at its parse-site below; global maps belong beside node_result.
    cat > "$WORK/updater-core-globals.txt" <<'__HP_CORE_GLOBALS__'
const hp_manual_core = {}, hp_other_core = {}, hp_run_core = {};
let hp_has_duplicate_nodes = false;
__HP_CORE_GLOBALS__
    insert_after_file "$WORK/update_subscriptions.uc" 'node_result = [];' "$WORK/updater-core-globals.txt" || fail '订阅更新器去重全局变量插入失败'
  fi

  if ! grep -Fq 'Snapshot manual and other-subscription endpoints for HPDEDUP.' "$WORK/update_subscriptions.uc"; then
    insert_after_file "$WORK/update_subscriptions.uc" 'function main() {' "$WORK/updater-main-start-insert.txt" || fail '订阅更新 main() 锚点不匹配'
  fi

  if ! grep -Fq 'Endpoint matches a manual node' "$WORK/update_subscriptions.uc"; then
    insert_before_file "$WORK/update_subscriptions.uc" 'const label = config.label;' "$WORK/updater-endpoint-check-insert.txt" || fail '节点端点去重插入锚点不匹配'
  fi
  if ! grep -Fq 'hp_run_core[hp_key] = true;' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'node_cache[groupHash][nameHash] = config;' 'node_cache[groupHash][nameHash] = config;\n\t\t\t\thp_run_core[hp_key] = true;' || fail '订阅节点去重登记锚点不匹配'
  fi

  # Replace just the original single wget block; parsing below remains byte-for-byte from the source.
  if grep -Fq 'const res = wGET(url, user_agent);' "$WORK/update_subscriptions.uc"; then
    awk -v snippet="$WORK/updater-fetch-block.txt" '
      !inblock && index($0, "const res = wGET(url, user_agent);") { while ((getline line < snippet) > 0) print line; close(snippet); inblock=1; found=1; next }
      inblock && index($0, "let nodes;") { inblock=0; print; next }
      inblock { next }
      { print }
      END { if (!found || inblock) exit 61 }
    ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.fetch.tmp" || fail '订阅下载调用块替换失败'
    mv "$WORK/update_subscriptions.fetch.tmp" "$WORK/update_subscriptions.uc"
  elif ! grep -Fq 'fetch_subscription(url, user_agent)' "$WORK/update_subscriptions.uc"; then
    fail '订阅下载调用不是原版，也不是已集成版本'
  fi

  # Remove the two old conditional stop/start blocks before fetching / on total fetch failure.
  if grep -Fq "if (via_proxy !== '1') {" "$WORK/update_subscriptions.uc"; then
    awk '
      /if \(via_proxy !== '\''1'\''\) \{/ { inblock=1; depth=0 }
      inblock {
        line=$0; opens=gsub(/\{/, "{", line); closes=gsub(/\}/, "}", line); depth += opens - closes
        if (depth <= 0) inblock=0
        next
      }
      { print }
    ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.nostop.tmp" || fail '移除旧版更新前停止服务分支失败'
    mv "$WORK/update_subscriptions.nostop.tmp" "$WORK/update_subscriptions.uc"
  fi

  if grep -Fq 'if (isEmpty(node_result)) {' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'if (isEmpty(node_result)) {' 'if (isEmpty(node_result) && !hp_has_duplicate_nodes) {' || fail '失败保留节点判断更新失败'
  fi

  # Single-subscription runs may only reconcile the targeted group; failed fetches keep their old nodes.
  if grep -Fq 'if (!node_cache[cfg.grouphash] || length(node_cache[cfg.grouphash]) === 0)' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'if (!node_cache[cfg.grouphash] || length(node_cache[cfg.grouphash]) === 0)' 'if (cfg.grouphash in node_cache && length(node_cache[cfg.grouphash]) === 0)' || fail '失败订阅保留条件修正失败'
  elif grep -Fq 'if (length(node_cache[cfg.grouphash]) === 0)' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'if (length(node_cache[cfg.grouphash]) === 0)' 'if (cfg.grouphash in node_cache && length(node_cache[cfg.grouphash]) === 0)' || fail '失败订阅保留条件修正失败'
  fi
  if ! grep -Fq 'cfg.grouphash !== update_target' "$WORK/update_subscriptions.uc"; then
    # Insert a narrowly-scoped guard at the cleanup loop, distinguished by the manual-node comment.
    cat > "$WORK/updater-single-guard.txt" <<'__HP_SINGLE_GUARD__'
		if (length(update_target) && cfg.grouphash !== update_target)
			return null;
__HP_SINGLE_GUARD__
    insert_before_file "$WORK/update_subscriptions.uc" '/* Empty object - failed to fetch nodes */' "$WORK/updater-single-guard.txt" || fail '单订阅清理隔离锚点不匹配'
  fi

  # Compare both directions: newly added fields, changed values and removed fields.
  if grep -Fq 'map(keys(cfg), (v) => {' "$WORK/update_subscriptions.uc" && grep -Fq '.isExisting = true;' "$WORK/update_subscriptions.uc"; then
    awk -v snippet="$WORK/updater-node-diff.txt" '
      !inblock && index($0, "map(keys(cfg), (v) => {") { while ((getline line < snippet) > 0) print line; close(snippet); inblock=1; found=1; next }
      inblock && index($0, ".isExisting = true;") { inblock=0; endfound=1; next }
      inblock { next }
      { print }
      END { if (!found || !endfound || inblock) exit 62 }
    ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.diff.tmp" || fail '双向参数变化比较替换失败'
    mv "$WORK/update_subscriptions.diff.tmp" "$WORK/update_subscriptions.uc"
  elif grep -Fq "const refreshed_node = node_cache[cfg.grouphash]" "$WORK/update_subscriptions.uc" || grep -Fq "const refreshed_node = node_cache[groupHash]" "$WORK/update_subscriptions.uc"; then
    : # Already integrated: retain the existing comparison block.
  else
    fail '节点参数比较代码无法识别；没有提交任何原版文件'
  fi

  if grep -Fq 'let added = 0, removed = 0;' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'let added = 0, removed = 0;' 'let added = 0, removed = 0, modified = 0;' || fail '变化统计变量插入失败'
  fi
  if grep -Fq 'let need_restart = true;' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'let need_restart = true;' 'let need_restart = (added > 0 || removed > 0 || modified > 0);' || fail '按真实节点变化决定重启的条件替换失败'
  fi
  if grep -Fq "log(sprintf('%s nodes added, %s removed.', added, removed));" "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" "log(sprintf('%s nodes added, %s removed.', added, removed));" "log(sprintf('%s nodes added, %s removed, %s modified.', added, removed, modified));" || fail '更新结果统计日志替换失败'
  fi

  # Catch/fatal errors never stop or start the service; the core remains in its prior state.
  cat > "$WORK/updater-tail.txt" <<'__HP_UPDATER_TAIL__'
if (length(update_target) && isEmpty(subscription_urls)) {
	log('[FATAL ERROR] Requested subscription group was not found.');
	exit(1);
} else if (!isEmpty(subscription_urls)) {
	try {
		const update_result = call(main);
		if (update_result === false) {
			log('Update failed; no valid subscription node was fetched. Existing nodes were preserved.');
			exit(1);
		}
	} catch(e) {
		log('[FATAL ERROR] An error occurred during updating subscriptions:');
		log(sprintf('%s: %s', e.type || 'Error', e.message || e));
		if (e.stacktrace && length(e.stacktrace))
			log(e.stacktrace[0].context || '');
		log('Update failed; HomeProxy service state was not changed by the fetch phase.');
		exit(1);
	}
}
__HP_UPDATER_TAIL__
  if grep -Eq '^[[:space:]]*if \(!isEmpty\(subscription_urls\)\)[[:space:]]*$' "$WORK/update_subscriptions.uc"; then
    awk -v snippet="$WORK/updater-tail.txt" '
      /^[[:space:]]*if \(!isEmpty\(subscription_urls\)\)[[:space:]]*$/ { while ((getline line < snippet) > 0) print line; close(snippet); replaced=1; exit }
      { print }
      END { if (!replaced) exit 63 }
    ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.tail.tmp" || fail '异常处理区替换失败'
    mv "$WORK/update_subscriptions.tail.tmp" "$WORK/update_subscriptions.uc"
  elif ! grep -Fq "const update_result = call(main);" "$WORK/update_subscriptions.uc"; then
    fail '订阅更新器尾部既不是原版，也不是已集成版本'
  fi

  # fs.exec_direct() returns plain text, not {code,stdout,stderr}; this UI consumes an exec result object.
  if grep -Fq 'fs.exec_direct(' "$WORK/homeproxy-node-extras.js"; then
    COUNT=$(grep -o 'fs\.exec_direct(' "$WORK/homeproxy-node-extras.js" | wc -l | tr -d ' ')
    replace_literal_count "$WORK/homeproxy-node-extras.js" 'fs.exec_direct(' 'fs.exec(' "$COUNT" || fail 'LuCI 后台执行接口适配失败'
  fi
  # Do not force a page reload after the first queued job; later queued jobs may still be running.
  if grep -Fq 'setTimeout(() => location.reload(), 1500);' "$WORK/homeproxy-node-extras.js"; then
    replace_once "$WORK/homeproxy-node-extras.js" 'setTimeout(() => location.reload(), 1500);' "/* reload skipped: later queued jobs may still be running */" || fail '后台更新自动刷新语句替换失败'
  fi

  # Serialized job queue: fast successive clicks on three subscriptions are queued, never reported as a false busy failure.
  cat > "$WORK/update_subscription_one.sh" <<'__HP_UPDATE_ONE__'
#!/bin/sh
HASH="$1"
case "$HASH" in all) ;; *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;; esac
RUN_DIR=/var/run/homeproxy
MARKER="$RUN_DIR/subscription-update-target"
STATUS="$RUN_DIR/subscription-update-$HASH.status"
OUT="$RUN_DIR/subscription-update-$HASH.log"
mkdir -p "$RUN_DIR"
printf 'running\n' > "$STATUS"
BEFORE_LINES=$(wc -l < "$RUN_DIR/homeproxy.log" 2>/dev/null || echo 0)
: > "$OUT"
if [ "$HASH" = all ]; then rm -f "$MARKER"; else printf '%s\n' "$HASH" > "$MARKER"; fi
# HP_UPDATE_WATCHDOG: a hung fetch/restart must not block the queue forever.
if command -v timeout >/dev/null 2>&1; then
  timeout -k 10 900 /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
else
  /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
fi
RC=$?
[ "$RC" != 124 ] && [ "$RC" != 137 ] || echo "FATAL ERROR: 订阅更新超过 15 分钟，已强制终止（多半是网络/DNS 卡住）。" >> "$OUT"
rm -f "$MARKER"
SUMMARY=$(tail -n +$((BEFORE_LINES + 1)) "$RUN_DIR/homeproxy.log" 2>/dev/null | grep -E 'Successfully fetched|No valid node found|Failed to fetch|Adding node:|Removing node:|modified|Successfully updated|FATAL ERROR|Failed to update|Skipping duplicate endpoint|Skipping endpoint already owned|restart deferred' | tail -n 16)
if [ "$RC" -eq 0 ] && ! printf '%s\n' "$SUMMARY" | grep -Eq 'FATAL ERROR|Failed to update subscriptions'; then
  { printf 'done\n'; printf '%s\n' "$SUMMARY"; } > "$STATUS"
else
  { printf 'error\n'; printf '%s\n' "$SUMMARY"; tail -n 12 "$OUT" 2>/dev/null; } > "$STATUS"
fi
exit "$RC"
__HP_UPDATE_ONE__

  cat > "$WORK/subscription_update_worker.sh" <<'__HP_UPDATE_WORKER__'
#!/bin/sh
# HP_WORKER_V3
RUN_DIR=/var/run/homeproxy
QUEUE="$RUN_DIR/subscription-update.queue"
QLOCK="$RUN_DIR/subscription-update.queue.lock"
WLOCK="$RUN_DIR/subscription-update.worker.lock"
PIDF="$RUN_DIR/subscription-update.worker.pid"
ACTIVE="$RUN_DIR/subscription-update.active"
TMP="$RUN_DIR/subscription-update.queue.tmp"
ONE=/etc/homeproxy/scripts/update_subscription_one.sh
mkdir -p "$RUN_DIR"

age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
take_qlock() {
  while ! mkdir "$QLOCK" 2>/dev/null; do
    if [ -d "$QLOCK" ] && [ "$(age_of "$QLOCK")" -ge 15 ]; then
      rmdir "$QLOCK" 2>/dev/null || true
      continue
    fi
    sleep 1
  done
}

# 只允许一个 Worker：锁里记录 PID，PID 已死就回收锁。
if ! mkdir "$WLOCK" 2>/dev/null; then
  OLD=$(cat "$PIDF" 2>/dev/null || true)
  if [ -n "$OLD" ] && [ -d "/proc/$OLD" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/$OLD/status" 2>/dev/null &&
     tr '\000' ' ' < "/proc/$OLD/cmdline" 2>/dev/null | grep -q 'subscription_update_worker'; then exit 0; fi
  if [ -z "$OLD" ] && [ "$(age_of "$WLOCK")" -lt 10 ]; then exit 0; fi
  rm -rf "$WLOCK"
  mkdir "$WLOCK" 2>/dev/null || exit 0
fi
echo $$ > "$PIDF"
cleanup() { rm -f "$ACTIVE" "$TMP"; [ "$(cat "$PIDF" 2>/dev/null)" != "$$" ] || rm -f "$PIDF"; rmdir "$WLOCK" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

while :; do
  take_qlock
  HASH=''
  if [ -s "$QUEUE" ]; then
    HASH=$(sed -n '1p' "$QUEUE")
    sed '1d' "$QUEUE" > "$TMP"
    mv "$TMP" "$QUEUE"
  fi
  if [ -z "$HASH" ] && [ -f "$RUN_DIR/subscription-update.restart-pending" ]; then
    # HP_DEFER_RESTART：队列里的订阅都更新完了才统一重启一次 HomeProxy（原来每个订阅各重启一次、各断一次网）。
    rmdir "$QLOCK" 2>/dev/null || true
    if [ -z "${HP_SETTLED:-}" ]; then
      HP_SETTLED=1
      sleep 8   # 连续点了好几个订阅时，让后面的也排进来，合并成一次重启
      continue
    fi
    printf 'restart\n' > "$ACTIVE"
    /bin/sh /etc/homeproxy/scripts/hp_deferred_restart.sh
    rm -f "$ACTIVE"
    HP_SETTLED=''
    continue
  fi
  if [ -z "$HASH" ]; then
    # 队列空：持有队列锁时先注销自己，再放锁，避免和新入队的请求错过。
    rm -f "$PIDF" "$ACTIVE"
    rmdir "$WLOCK" 2>/dev/null || true
    rmdir "$QLOCK" 2>/dev/null || true
    trap - EXIT
    exit 0
  fi
  printf '%s\n' "$HASH" > "$ACTIVE"
  HP_SETTLED=''
  rmdir "$QLOCK" 2>/dev/null || true

  STATUS="$RUN_DIR/subscription-update-$HASH.status"
  if [ "$HASH" = all ]; then LIMIT=1800; else LIMIT=420; fi
  # 纯 sh 看门狗代替 busybox timeout：timeout 会让 rpcd 的 file exec 一直等到任务结束，
  # 首次点击“更新”时启动请求会 30 秒超时（页面显示「启动失败：请求超时」）。
  HP_DEFER_RESTART=1 /bin/sh "$ONE" "$HASH" </dev/null &
  JP=$!
  ( i=0; while [ "$i" -lt "$LIMIT" ] && kill -0 "$JP" 2>/dev/null; do sleep 3; i=$((i + 3)); done
    if kill -0 "$JP" 2>/dev/null; then kill -TERM "$JP" 2>/dev/null; sleep 5; kill -KILL "$JP" 2>/dev/null; fi ) >/dev/null 2>&1 </dev/null &
  wait "$JP"
  RC=$?
  if [ "$RC" = 124 ] || [ "$RC" = 143 ] || [ "$RC" = 137 ]; then
    printf 'error\n订阅更新超过 %s 秒仍未完成，已中止。请检查订阅地址或网络后重试。\n' "$LIMIT" > "$STATUS"
    rm -f "$RUN_DIR/subscription-update-target"
  elif [ "$(sed -n '1p' "$STATUS" 2>/dev/null)" = running ]; then
    printf 'error\n订阅更新进程异常退出（返回码 %s）。\n' "$RC" > "$STATUS"
  fi
  rm -f "$ACTIVE"
done
__HP_UPDATE_WORKER__

  cat > "$WORK/start_subscription_update.sh" <<'__HP_START_UPDATE__'
#!/bin/sh
# HP_WORKER_LAUNCHER_V3
# HP_REMOVE_NODES_V1: 网页批量删节点时由这里一次 uci batch 删除并提交（几百个 RPC 会超过 uhttpd 64KB 上限）。
if [ "${1:-}" = "--remove-nodes" ]; then
  shift
  mkdir -p /var/run/homeproxy
  RL=/var/run/homeproxy/hp-remove-nodes.$$
  uci -q show homeproxy | sed -n "s/^homeproxy\.\([A-Za-z0-9_]*\)=node$/\1/p" > "$RL.all"
  : > "$RL.batch"
  rn=0
  for s in "$@"; do
    case "$s" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    grep -Fxq "$s" "$RL.all" || continue
    echo "delete homeproxy.$s" >> "$RL.batch"
    rn=$((rn + 1))
  done
  rrc=0
  if [ "$rn" -gt 0 ]; then
    uci batch < "$RL.batch" >/dev/null 2>&1 && uci commit homeproxy || rrc=1
  fi
  rm -f "$RL.all" "$RL.batch"
  [ "$rrc" = 0 ] || { echo remove-failed >&2; exit 1; }
  echo "removed $rn"
  exit 0
fi
HASH="${1:-}"
case "$HASH" in
  all) ;;
  *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || { echo invalid-subscription-hash >&2; exit 2; } ;;
esac
RUN_DIR=/var/run/homeproxy
QUEUE="$RUN_DIR/subscription-update.queue"
QLOCK="$RUN_DIR/subscription-update.queue.lock"
WLOCK="$RUN_DIR/subscription-update.worker.lock"
PIDF="$RUN_DIR/subscription-update.worker.pid"
ACTIVE="$RUN_DIR/subscription-update.active"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
STATUS="$RUN_DIR/subscription-update-$HASH.status"
mkdir -p "$RUN_DIR"

age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
# 队列锁：请求被浏览器/rpcd 中途掐断时锁会残留，超过 15 秒视为残留直接回收。
take_qlock() {
  i=0
  while ! mkdir "$QLOCK" 2>/dev/null; do
    if [ -d "$QLOCK" ] && [ "$(age_of "$QLOCK")" -ge 15 ]; then
      rmdir "$QLOCK" 2>/dev/null || true
      continue
    fi
    i=$((i + 1))
    [ "$i" -ge 10 ] && return 1
    sleep 1
  done
  return 0
}

if ! take_qlock; then
  printf 'error\n等待订阅队列锁超时，任务未入队，请重试。\n' > "$STATUS"
  echo queue-lock-timeout >&2
  exit 1
fi

CURRENT=$(sed -n '1p' "$STATUS" 2>/dev/null || true)
ACTIVE_HASH=$(cat "$ACTIVE" 2>/dev/null || true)
if [ "$CURRENT" = running ] && [ "$ACTIVE_HASH" = "$HASH" ] && worker_alive; then
  rmdir "$QLOCK" 2>/dev/null || true
  echo running
  exit 0
fi
if grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then
  # 已在队列里：不重复入队（防止连点产生重复任务）
  [ "$CURRENT" = queued ] || printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
else
  printf '%s\n' "$HASH" >> "$QUEUE"
  printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
fi
rmdir "$QLOCK" 2>/dev/null || true

if ! worker_alive; then
  [ -x "$WORKER" ] || {
    printf 'error\n后台 Worker 文件不存在或不可执行。\n' > "$STATUS"
    echo worker-missing >&2
    exit 1
  }
  if command -v setsid >/dev/null 2>&1; then
    setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
  else
    ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
  fi
fi
echo queued
exit 0
__HP_START_UPDATE__

  cat > "$WORK/subscription_update_status.sh" <<'__HP_UPDATE_STATUS__'
#!/bin/sh
# HP_STATUS_V3
HASH="$1"
case "$HASH" in all|restart) ;; *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;; esac
RUN_DIR=/var/run/homeproxy
STATUS="$RUN_DIR/subscription-update-$HASH.status"
QUEUE="$RUN_DIR/subscription-update.queue"
PIDF="$RUN_DIR/subscription-update.worker.pid"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
if [ "$HASH" = restart ]; then
  # HP_DEFER_RESTART：队列结束后统一重启的状态（queued = 等其余订阅完成，running = 正在重启）
  RS="$RUN_DIR/subscription-update-restart.status"
  if [ -f "$RUN_DIR/subscription-update.restart-pending" ]; then
    if ! worker_alive && [ "$(( $(date +%s) - $(date -r "$RUN_DIR/subscription-update.restart-pending" +%s 2>/dev/null || date +%s) ))" -ge 20 ] && [ -x "$WORKER" ]; then
      # 待重启标记还在但 Worker 已不在（被系统结束）：重新拉起，由它完成统一重启
      if command -v setsid >/dev/null 2>&1; then setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
      else ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null & fi
    fi
    printf 'queued\n等队列里其余订阅更新完成后统一重启一次\n'
  elif [ -f "$RS" ]; then
    if [ "$(sed -n '1p' "$RS")" = running ] && ! grep -q '^restart$' "$RUN_DIR/subscription-update.active" 2>/dev/null &&
       [ "$(( $(date +%s) - $(date -r "$RS" +%s 2>/dev/null || date +%s) ))" -ge 600 ]; then
      printf 'done\n重启状态已过期\n'
    else
      cat "$RS"
    fi
  else
    echo idle
  fi
  exit 0
fi
if [ ! -f "$STATUS" ]; then
  if worker_alive && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then echo queued; else echo idle; fi
  exit 0
fi
S=$(sed -n '1p' "$STATUS")
if { [ "$S" = running ] || [ "$S" = queued ]; } && ! worker_alive && [ "$(age_of "$STATUS")" -ge 8 ]; then
  if [ "$S" = queued ] && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null && [ -x "$WORKER" ]; then
    # 排队任务没有 Worker 在跑（例如被系统结束），自动重新拉起
    if command -v setsid >/dev/null 2>&1; then
      setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
    else
      ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
    fi
  elif [ "$S" = running ]; then
    printf 'error\n后台更新进程已意外结束（可能被系统结束或重启了服务），请重试。\n' > "$STATUS"
  else
    printf 'error\n任务已不在队列中，请重新点击更新。\n' > "$STATUS"
  fi
fi
cat "$STATUS"
# HP_START_RECOVER_V1：第二个参数 age → 末尾多输出一行「@age 秒数」（状态文件多久前写的），网页据此判断是不是这次点击的结果
[ "${2:-}" = age ] && echo "@age $(age_of "$STATUS")"
exit 0
__HP_UPDATE_STATUS__

  cat > "$WORK/update_subscription_schedule.sh" <<'__HP_UPDATE_SCHEDULE__'
#!/bin/sh
# Each subscription uses its own weekdays/hours; the global switch enables all schedules.
# Read UCI lists with OpenWrt's list API, not `uci show` (which puts multiple URLs on one line).
. /lib/functions.sh
CRON=/etc/crontabs/root
TMP="/tmp/homeproxy-sub-cron.$$"
NEW="/tmp/homeproxy-sub-new.$$"
trap 'rm -f "$TMP" "$NEW"' EXIT HUP INT TERM
mkdir -p /etc/crontabs
[ -f "$CRON" ] || : > "$CRON"
config_load homeproxy || exit 1
: > "$NEW"
add_subscription_schedule() {
  local value="$1" base hash hours days valid h old_ifs
  [ -n "$value" ] || return 0
  base=${value%%#*}
  hash=$(printf '%s' "$base" | md5sum | awk '{print $1}')
  echo "$hash" | grep -Eq '^[0-9a-f]{32}$' || return 0
  config_get hours subscription "sub_hours_$hash"
  hours=$(printf '%s' "$hours" | tr -d ' ')
  [ -n "$hours" ] || return 0
  echo "$hours" | grep -Eq '^[0-9]+(,[0-9]+)*$' || return 0
  valid=1; old_ifs=$IFS; IFS=,
  for h in $hours; do
    [ "$h" -ge 0 ] 2>/dev/null && [ "$h" -le 23 ] 2>/dev/null || { valid=0; break; }
  done
  IFS=$old_ifs
  [ "$valid" = 1 ] || return 0
  config_get days subscription "sub_week_$hash"
  days=$(printf '%s' "$days" | tr ' ' ',' | sed 's/,,*/,/g; s/^,//; s/,$//')
  [ -n "$days" ] || days='0,1,2,3,4,5,6'
  echo "$days" | grep -Eq '^[0-6](,[0-6])*$' || return 0
  grep -Fq "#hp-sub-$hash" "$NEW" && return 0
  printf '0 %s * * %s [ "$(uci -q get homeproxy.subscription.auto_update)" = 1 ] && /etc/homeproxy/scripts/start_subscription_update.sh %s >/dev/null 2>&1 #hp-sub-%s\n' "$hours" "$days" "$hash" "$hash" >> "$NEW"
}
config_get_bool auto subscription auto_update 0
[ "$auto" = 1 ] && config_list_foreach subscription subscription_url add_subscription_schedule
grep -v '#hp-sub-' "$CRON" > "$TMP" || :
cat "$NEW" >> "$TMP"
if ! cmp -s "$CRON" "$TMP"; then
  cp "$TMP" "$CRON" || exit 1
  /etc/init.d/cron restart >/dev/null 2>&1 || true
fi
__HP_UPDATE_SCHEDULE__

  cat > "$WORK/hp_deferred_restart.sh" <<'__HP_DEFERRED_RESTART__'
#!/bin/sh
# HP_DEFER_RESTART: one HomeProxy restart after a batch of subscription updates.
# If the regenerated client config is byte-identical to the running one (changed nodes are not
# used by the main node / groups / rules), HomeProxy is not restarted at all: no network drop.
RUN_DIR=/var/run/homeproxy
PENDING="$RUN_DIR/subscription-update.restart-pending"
LOG="$RUN_DIR/homeproxy.log"
C="$RUN_DIR/hiddify-core-c.json"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [SUBSCRIBE] $*" >> "$LOG"; }
RS="$RUN_DIR/subscription-update-restart.status"
[ -f "$PENDING" ] || exit 0
printf 'running\n正在统一应用订阅变更…\n' > "$RS"
rm -f "$PENDING"
if ubus call service list '{"name":"homeproxy"}' 2>/dev/null | grep -q '"running": true' && [ -s "$C" ]; then
  cp -p "$C" "$C.hp-prev"
  if ucode -S /etc/homeproxy/scripts/generate_client.uc 2>>"$LOG" && [ -s "$C" ] && cmp -s "$C" "$C.hp-prev"; then
    rm -f "$C.hp-prev"
    log 'Subscription changes do not affect the running configuration; HomeProxy was not restarted.'
    printf 'done\n订阅变化没有影响正在使用的配置，HomeProxy 未重启（没有断网）\n' > "$RS"
    exit 0
  fi
  rm -f "$C.hp-prev"
fi
log 'Restarting service once for all queued subscription updates...'
printf 'running\n正在统一应用订阅变更（只是节点变了就让核心原地热重载，不重启）…\n' > "$RS"
# HP_HOT_RELOAD：走 reload——运行配置没变不重启，只有节点 / 出站变了核心原地热重载，其它变化才完整重启
/etc/init.d/homeproxy reload
log 'HomeProxy restarted after subscription updates.'
printf 'done\n全部订阅已更新并统一应用一次（只是节点变了时核心原地热重载，不断网）\n' > "$RS"
__HP_DEFERRED_RESTART__
  chmod 0755 "$WORK/hp_deferred_restart.sh"
  chmod 0755 "$WORK/update_subscription_one.sh" "$WORK/subscription_update_worker.sh" \
    "$WORK/start_subscription_update.sh" "$WORK/subscription_update_status.sh" "$WORK/update_subscription_schedule.sh"

  # HP subscription parser: accept JSON, base64-encoded URI lists and plain URI lists.
  cat > "$WORK/subscription-parser-helpers.txt" <<'__HP_SUBSCRIPTION_PARSER_HELPERS__'
/* Decode subscription Base64 safely (URL-safe alphabet, line wraps and missing padding). */
function hp_decode_subscription_base64(source) {
	if (isEmpty(source))
		return null;

	let compact = replace(trim(source), /[\r\n\t ]+/g, '');
	if (!length(compact) || !match(compact, /^[A-Za-z0-9+/_-]*={0,2}$/))
		return null;

	try {
		return decodeBase64Str(compact);
	} catch (e) {
		return null;
	}
}

function hp_has_subscription_uri(source) {
	return match(source || '', /(^|\n)[ \t]*(vless|vmess|trojan|ss|shadowsocks|hysteria|hysteria2|hy2|tuic|anytls|socks4a?|socks5h?|http|https):\/\//i) != null;
}

/* Convert a VMess JSON share object into the same UCI node shape as vmess://. */
function hp_parse_vmess_json(vmess) {
	if (type(vmess) !== 'object' || vmess.v != '2')
		return null;

	const network = vmess.net || 'tcp';
	if (network in ['kcp', 'quic']) {
		log(sprintf('Skipping unsupported VMess JSON transport: %s.', network));
		return null;
	}

	const config = {
		label: vmess.ps ? urldecode(vmess.ps) : null,
		type: 'vmess',
		address: vmess.add,
		port: '' + vmess.port,
		uuid: vmess.id,
		vmess_alterid: vmess.aid,
		vmess_encrypt: vmess.scy || 'auto',
		vmess_global_padding: '1',
		transport: (network !== 'tcp') ? network : null,
		tls: (vmess.tls === 'tls' || vmess.tls === '1') ? '1' : '0',
		tls_sni: vmess.sni || vmess.host,
		tls_alpn: vmess.alpn ? split(vmess.alpn, ',') : null,
		tls_utls: core_features.with_utls ? vmess.fp : null
	};

	switch (network) {
	case 'grpc':
		config.grpc_servicename = vmess.path;
		break;
	case 'h2':
	case 'tcp':
		if (network === 'h2' || vmess.type === 'http') {
			config.transport = 'http';
			config.http_host = vmess.host ? split(vmess.host, ',') : null;
			config.http_path = vmess.path;
		}
		break;
	case 'httpupgrade':
		config.httpupgrade_host = vmess.host;
		config.http_path = vmess.path;
		break;
	case 'ws':
		config.ws_host = vmess.host;
		config.ws_path = vmess.path;
		if (config.ws_path && match(config.ws_path, /\?ed=/)) {
			config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
			config.websocket_early_data = split(config.ws_path, '?ed=')[1];
			config.ws_path = split(config.ws_path, '?ed=')[0];
		}
		break;
	}

	return config;
}
__HP_SUBSCRIPTION_PARSER_HELPERS__

  if ! grep -Fq 'function hp_decode_subscription_base64(source)' "$WORK/update_subscriptions.uc"; then
    insert_before_file "$WORK/update_subscriptions.uc" 'function parse_uri(uri) {' "$WORK/subscription-parser-helpers.txt" || fail '订阅解析辅助函数插入失败'
  fi

  if ! grep -Fq 'hp_parse_vmess_json(uri)' "$WORK/update_subscriptions.uc"; then
    cat > "$WORK/subscription-vmess-object-branch.txt" <<'__HP_SUBSCRIPTION_VMOBJ__'
		else if (uri.v == '2') {
			config = hp_parse_vmess_json(uri);
		}
__HP_SUBSCRIPTION_VMOBJ__
    insert_before_file "$WORK/update_subscriptions.uc" "} else if (type(uri) === 'string') {" "$WORK/subscription-vmess-object-branch.txt" || fail 'VMess JSON 对象分支插入失败'
  fi

  cat > "$WORK/subscription-parser-main.txt" <<'__HP_SUBSCRIPTION_PARSER_MAIN__'
		let nodes = [], parsed = null, parsed_ok = false;
		let body = trim(res), decoded = null;
		let hp_payload_format = 'plain-text';

		/* First accept direct JSON (array, SIP008 servers, or one VMess JSON node). */
		try {
			parsed = json(body);
			parsed_ok = true;
			hp_payload_format = 'json';
		} catch (e) {
			parsed_ok = false;
		}

		/* Next try URL-safe / wrapped Base64. It may decode to JSON or URI lines. */
		if (!parsed_ok) {
			decoded = hp_decode_subscription_base64(body);
			if (!isEmpty(decoded)) {
				const decoded_body = trim(replace(decoded, /\r/g, ''));
				try {
					parsed = json(decoded_body);
					parsed_ok = true;
					body = decoded_body;
					hp_payload_format = 'base64-json';
				} catch (e) {
					if (hp_has_subscription_uri(decoded_body)) {
						body = decoded_body;
						hp_payload_format = 'base64-uri-list';
					}
				}
			}
		}

		if (parsed_ok) {
			if (type(parsed) === 'array')
				nodes = parsed;
			else if (type(parsed) === 'object') {
				if (type(parsed.servers) === 'array')
					nodes = parsed.servers;
				else if (parsed.v == '2' || (parsed.server && parsed.method))
					nodes = [ parsed ];
				else
					nodes = [];
			}
			else
				nodes = [];
		} else {
			body = replace(body, /\r/g, '');
			if (match(body, /^[ \t]*<(html|!doctype)/i)) {
				log('Subscription response is HTML (possible proxy error or anti-bot page).');
				hp_payload_format = 'html-error-page';
				nodes = [];
			} else if (match(body, /^[ \t]*(proxies|proxy-providers)[ \t]*:/i)) {
				log('Subscription response is Clash/Mihomo YAML; this HomeProxy URI importer expects V2Ray links or SIP008 JSON.');
				hp_payload_format = 'clash-yaml-unsupported';
				nodes = [];
			} else {
				hp_payload_format = hp_has_subscription_uri(body) ? 'plain-uri-list' : 'unrecognized-text';
				nodes = split(trim(body), '\n');
			}
		}

		if (type(nodes) !== 'array')
			nodes = [];

		/* SIP008 JSON entries need a marker understood by parse_uri(). */
		if (length(nodes) && type(nodes[0]) === 'object' && nodes[0].server && nodes[0].method)
			map(nodes, (_, i) => nodes[i].nodetype = 'sip008');
__HP_SUBSCRIPTION_PARSER_MAIN__

  if grep -Fq 'const res = fetch_result.content;' "$WORK/update_subscriptions.uc"; then
    if ! grep -Fq "let hp_payload_format = 'plain-text';" "$WORK/update_subscriptions.uc"; then
      awk -v snippet="$WORK/subscription-parser-main.txt" '
        !inblock && index($0, "const res = fetch_result.content;") { print; fetch_seen=1; next }
        fetch_seen && !inblock && index($0, "let nodes;") {
          while ((getline line < snippet) > 0) print line
          close(snippet)
          replaced=1
          inblock=1
          next
        }
        inblock && index($0, "let count = 0;") { inblock=0; print; next }
        inblock { next }
        { print }
        END { if (!replaced || inblock) exit 66 }
      ' "$WORK/update_subscriptions.uc" > "$WORK/update_subscriptions.parser.tmp" || fail '无法安全替换原有订阅格式识别区'
      mv "$WORK/update_subscriptions.parser.tmp" "$WORK/update_subscriptions.uc"
    fi
  elif ! grep -Fq "let hp_payload_format = 'plain-text';" "$WORK/update_subscriptions.uc"; then
    fail '找不到订阅响应解析锚点，拒绝猜测修改'
  fi

  if grep -Fq "log(sprintf('No valid node found in %s.', url));" "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" "log(sprintf('No valid node found in %s.', url));" "log(sprintf('No valid node found in %s (response format: %s, lines: %s).', url, hp_payload_format, length(nodes)));" || fail '订阅解析诊断日志更新失败'
  fi
  # HP dedicated Shadowsocks URI parser: SIP002 Base64 userinfo + legacy whole-payload Base64.
  cat > "$WORK/ss-parser-helper.txt" <<'__HP_SS_PARSER_HELPER__'
/* HP dedicated Shadowsocks URI parser: supports SIP002, plain userinfo and legacy whole-payload Base64. */
function hp_ss_decode_component(value) {
	/* Preserve literal '+' while decoding percent escapes. */
	return urldecode(replace(value || '', /\+/g, '%2B'));
}

function hp_parse_shadowsocks_uri(uri, inherited_label) {
	let payload = substr(trim(uri), 5);
	let label = inherited_label || null;
	let query = '';

	const hash_pos = index(payload, '#');
	if (hash_pos >= 0) {
		if (!label)
			label = hp_ss_decode_component(substr(payload, hash_pos + 1));
		payload = substr(payload, 0, hash_pos);
	}

	const query_pos = index(payload, '?');
	if (query_pos >= 0) {
		query = substr(payload, query_pos + 1);
		payload = substr(payload, 0, query_pos);
	}

	let userinfo = '', authority = '';
	const at_pos = rindex(payload, '@');
	if (at_pos >= 0) {
		userinfo = substr(payload, 0, at_pos);
		authority = substr(payload, at_pos + 1);
	} else {
		/* Legacy SS URI: the complete method:password@host:port is Base64 encoded. */
		let whole = hp_decode_subscription_base64(payload);
		if (isEmpty(whole))
			whole = hp_decode_subscription_base64(hp_ss_decode_component(payload));
		if (!isEmpty(whole) && index(whole, '@') >= 0)
			return hp_parse_shadowsocks_uri('ss://' + trim(whole), label);

		log(sprintf('Skipping invalid shadowsocks URI: missing @ separator; label=%s.', label || 'unnamed'));
		return null;
	}

	/* SIP002 encodes method:password in Base64URL userinfo. */
	let credentials = null;
	if (index(userinfo, ':') < 0) {
		credentials = hp_decode_subscription_base64(userinfo);
		if (isEmpty(credentials) && match(userinfo, /%[0-9A-Fa-f]{2}/))
			credentials = hp_decode_subscription_base64(hp_ss_decode_component(userinfo));
	}
	if (isEmpty(credentials))
		credentials = hp_ss_decode_component(userinfo);

	const credential_sep = index(credentials, ':');
	if (credential_sep <= 0) {
		log(sprintf('Skipping invalid shadowsocks URI: missing method/password; label=%s.', label || 'unnamed'));
		return null;
	}

	const method = trim(substr(credentials, 0, credential_sep));
	const password = substr(credentials, credential_sep + 1);
	if (!length(method) || !length(password)) {
		log(sprintf('Skipping invalid shadowsocks URI: empty method/password; label=%s.', label || 'unnamed'));
		return null;
	}

	/* Parse host:port without URL parser userinfo restrictions (Base64 may contain / or =). */
	let hostport = match(authority, /^\[([^\]]+)\]:([0-9]+)$/);
	if (!hostport)
		hostport = match(authority, /^([^:]+):([0-9]+)$/);
	if (!hostport) {
		log(sprintf('Skipping invalid shadowsocks URI: invalid server host:port; label=%s.', label || 'unnamed'));
		return null;
	}

	const address = replace(hostport[1], /\[|\]/g, '');
	const port = hostport[2];
	if ((!validation('host', address) && !validation('ip6addr', address)) || !validation('port', port)) {
		log(sprintf('Skipping invalid shadowsocks URI: invalid server address/port %s:%s; label=%s.', address, port, label || 'unnamed'));
		return null;
	}

	let plugin = null, plugin_opts = null;
	if (query) {
		const parsed_query = parseURL('http://hp-ss.invalid/?' + query) || {};
		const params = parsed_query.searchParams || {};
		if (params.plugin) {
			const plugin_info = split(params.plugin, ';', 2);
			plugin = plugin_info[0];
			if (plugin === 'simple-obfs')
				plugin = 'obfs-local';
			plugin_opts = plugin_info[1];
		}
	}

	if (!label)
		label = (validation('ip6addr', address) ? '[' + address + ']' : address) + ':' + port;

	return {
		label,
		type: 'shadowsocks',
		address,
		port,
		shadowsocks_encrypt_method: method,
		password,
		shadowsocks_plugin: plugin,
		shadowsocks_plugin_opts: plugin_opts
	};
}
__HP_SS_PARSER_HELPER__

  cat > "$WORK/ss-parser-dispatch.txt" <<'__HP_SS_PARSER_DISPATCH__'
	if (type(uri) === 'string' && match(trim(uri), /^ss:\/\//i))
		return hp_parse_shadowsocks_uri(trim(uri));
__HP_SS_PARSER_DISPATCH__

  if ! grep -Fq 'function hp_parse_shadowsocks_uri(uri, inherited_label)' "$WORK/update_subscriptions.uc"; then
    insert_before_file "$WORK/update_subscriptions.uc" 'function parse_uri(uri) {' "$WORK/ss-parser-helper.txt" || fail 'SS 专用解析函数插入失败'
  fi
  if ! grep -Fq 'return hp_parse_shadowsocks_uri(trim(uri));' "$WORK/update_subscriptions.uc"; then
    insert_after_file "$WORK/update_subscriptions.uc" 'function parse_uri(uri) {' "$WORK/ss-parser-dispatch.txt" || fail 'SS URI 分派入口插入失败'
  fi
  grep -Fq 'function hp_parse_shadowsocks_uri(uri, inherited_label)' "$WORK/update_subscriptions.uc" || fail 'SS 解析函数预检失败'
  grep -Fq 'return hp_parse_shadowsocks_uri(trim(uri));' "$WORK/update_subscriptions.uc" || fail 'SS 分派入口预检失败'
  # HP_CHAIN_LOCAL：fusion worker 被 Cloudflare 封了以后，改由路由器本地生成「CF 前置 → VPNGate OpenVPN」双跳订阅。
  # 订阅地址写 http://127.0.0.1/hp-chain?list=clean,speed&n=6（boat 纯净度榜+速度榜各前 n 名）；前置订阅放在 UCI homeproxy.hp_chain.front（列表）。
  cat > "$WORK/hp_chain_sub.uc" <<'__HP_CHAIN_SUB__'
#!/usr/bin/ucode -S
/* HP_CHAIN_SUB_V1: 路由器本地生成「CF 前置 → VPNGate OpenVPN 落地」双跳订阅（替代 fusion worker）
 * 用法: ucode -S hp_chain_sub.uc '<查询串>' <输出文件>
 * 查询串（订阅地址 http://127.0.0.1/hp-chain?... 的 ? 后面）与 UCI homeproxy.hp_chain 同名选项，查询串优先:
 *   list=clean,speed  直接按 boat 网页的排行取前 n 名：clean=纯净度榜 speed=速度榜 ping=延迟榜 score=综合评分榜
 *                     stable=稳定榜（运行时长 45% + 纯净度 35% + 速度 20% 综合打分，运行不足 minup 天的不要，
 *                     同一网段 /24 最多 per24 台——VPNGate 家用电脑节点运行时长多半不到 1 天，纯净 100 的也常常几小时就下线）
 *                     （逗号分隔，默认 clean,speed 两份；两榜重复的节点只建一次，名字里同时标两个名次）
 *                     uptime=在线时长榜（这次连续运行最久的在前）
 *                     list=smart 改用 fusion worker 的分档筛选（拥堵/在线时长/延迟门槛）
 *   maxrisk=30  最高风险值（boat 的 quality.risk，= 100 - 纯净度；30 ≈ 只要纯净 70 以上），对所有榜单生效
 *   面板「节点设置 → 订阅 → 本地双跳订阅：榜单 / 国家 / 每份几名 / 最高风险 / 只要纯净住宅」= list / cc / n / maxrisk / clean 的默认值
 *   （HP_CHAIN_LIST_UI；订阅地址只写 http://127.0.0.1/hp-chain 时全部按面板来；写错的 ?、没值的 list 会被忽略）
 *   cc=JP,KR   国家（空=全部）     n=6       每份榜单取几名(1-30)
 *   clean=1    只要纯净住宅（榜单模式默认 0 不过滤，smart 默认 1）  minspeed=1  最低速度 Mbps（仅 smart）
 *   sort=clean|speed|ping|score（仅 smart）  fn=8      每个前置订阅最多取几个节点
 *   minup=2    稳定榜：最短运行天数（0-60，默认 2）  per24=2  稳定榜：同一 /24 网段最多几台（1-10，默认 2）
 *   minclean=50 稳定榜：最低纯净度（0-100，默认 50；0 = 不限，会选上 219.100.37.x 这类官方节点：极稳但纯净 40、被标记为代理）
 *   stable=off|add|only  稳定榜开关：add=在原有榜单前面加一份稳定榜，only=只用稳定榜（smart 模式不受影响）
 *   前置排除 / 前置更新方式（面板「节点设置 → 订阅」，UCI homeproxy.subscription.hp_chain_front_exclude / hp_chain_front_mode）：
 *     front_exclude=CFAPEX1.3,NZN  名字或地址含这些关键字的前置订阅直接跳过（不下载）
 *     front_mode=auto   手动 / 定时更新重新下载前置，自动补充时按「自动补充：前置用缓存」
 *     front_mode=cache  一直用缓存的前置（优选域名已由 DNS 优选维护，前置不用更新），只拉 boat 列表；没有缓存才下载
 *   OpenVPN 自动补充触发的更新（hp_guard.sh 把订阅哈希写进 /var/run/homeproxy/hp-chain-refill.list）：
 *   前置沿用 /etc/homeproxy/hp-chain/ 里的缓存、不请求前置订阅，只重新拉 VPNGate 列表（面板：路由设置 → 自动补充时前置用缓存）
 *   面板「节点 → 订阅」里的「本地双跳订阅：稳定节点优先」等选项存在 UCI homeproxy.subscription.hp_chain_*，
 *   优先级：订阅地址查询串 > homeproxy.hp_chain.<同名> > 面板选项 > 默认值
 *   front=<URL>（可重复，URL 需编码；也可 名称|URL）
 *   vg=<VPNGate 列表 worker 地址>    fetch=auto|proxy|direct
 */
import * as fs from 'fs';

let uci = null;
try { uci = require('uci').cursor(); } catch (e) { uci = null; }

const OUT = ARGV[1] || '/var/run/homeproxy/hp-chain.json';
const CACHE_DIR = getenv('HPC_CACHE') || '/etc/homeproxy/hp-chain';
const TMP_DIR = getenv('HPC_TMP') || '/var/run/homeproxy/hp-chain.d';
const UA_BROWSER = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';
const UA_SINGBOX = 'sing-box/1.12.0 (HomeProxy)';
const DEF_VG = 'https://boat.gigi-3e5.workers.dev';
const VG_CSV = 'https://www.vpngate.net/api/iphone/';
const GROUP_CF = 'CF_PRE', GROUP_VG = 'VG_AUTO';
const MAIL_PORTS = { '25': 1, '465': 1, '587': 1, '995': 1 };
const FRONT_TYPES = { vless: 1, vmess: 1, trojan: 1, shadowsocks: 1, hysteria2: 1, hysteria: 1, tuic: 1, anytls: 1 };
const COUNTRY_CN = {
	JP: '日本', US: '美国', KR: '韩国', TW: '台湾', HK: '香港', SG: '新加坡', GB: '英国', DE: '德国', FR: '法国',
	CA: '加拿大', AU: '澳大利亚', NL: '荷兰', RU: '俄罗斯', IN: '印度', BR: '巴西', VN: '越南', TH: '泰国',
	ID: '印度尼西亚', MY: '马来西亚', PH: '菲律宾', TR: '土耳其', IT: '意大利', ES: '西班牙', SE: '瑞典',
	CH: '瑞士', PL: '波兰', UA: '乌克兰', RO: '罗马尼亚', AR: '阿根廷', MX: '墨西哥', CL: '智利', ZA: '南非',
	KH: '柬埔寨', LA: '老挝', MN: '蒙古', KZ: '哈萨克斯坦', IR: '伊朗', IL: '以色列', AE: '阿联酋', EG: '埃及'
};

function log(msg) {
	warn('[hp-chain] ' + msg + '\n');
}

function unesc(s) {
	s = replace(s || '', /\+/g, ' ');
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

/* ---------- 参数 ---------- */
let Q = {}, QFRONT = [];
for (let kv in split(replace(ARGV[0] || '', /\?/g, '&'), '&')) {
	if (!length(kv)) continue;
	const j = index(kv, '=');
	const k = lc(trim(unesc(j < 0 ? kv : substr(kv, 0, j))));
	if (!length(k)) continue;
	const v = trim(unesc(j < 0 ? '' : substr(kv, j + 1)));
	if (k === 'front' || k === 'f') { if (length(v)) push(QFRONT, v); }
	else Q[k] = v;
}
function opt(k, def) {
	if (length(Q[k])) return Q[k];
	if (uci) {
		const v = uci.get('homeproxy', 'hp_chain', k);
		if (type(v) === 'string' && length(v)) return v;
	}
	return def;
}
/* 面板选项（homeproxy.subscription.hp_chain_<k>）作为默认值 */
function popt(k, def) {
	if (uci) {
		const v = uci.get('homeproxy', 'subscription', 'hp_chain_' + k);
		if (type(v) === 'string' && length(v)) def = v;
	}
	return opt(k, def);
}
function clamp_int(v, lo, hi, def) {
	const n = int(v);
	if (type(n) !== 'int' || (n === 0 && trim('' + v) !== '0')) return def;
	return n < lo ? lo : (n > hi ? hi : n);
}

const CC_LIST = (() => {
	let out = [], seen = {};
	for (let c in split(uc(popt('cc', '')), /[ ,;|\/，、]+/))
		if (match(c, /^[A-Z][A-Z]$/) && !seen[c]) { seen[c] = 1; push(out, c); }
	return slice(out, 0, 12);
})();
const N = clamp_int(popt('n', '6'), 1, 30, 6);
const RANK_KEYS = { clean: '纯净', speed: '速度', ping: '延迟', score: '评分', stable: '稳定', uptime: '在线' };
const RANK_ALIAS = { online: 'uptime', up: 'uptime', '在线': 'uptime', '纯净': 'clean', '速度': 'speed', '延迟': 'ping', '评分': 'score', '稳定': 'stable' };
const MAX_RISK = (() => {
	const v = trim('' + popt('maxrisk', ''));
	return length(v) ? clamp_int(v, 0, 100, -1) : -1;
})();
const MIN_UP_DAYS = clamp_int(popt('minup', '2'), 0, 60, 2);
const PER24 = clamp_int(popt('per24', '2'), 1, 10, 2);
const MIN_CLEAN = clamp_int(popt('minclean', '50'), 0, 100, 50);
const STABLE_MODE = (() => {
	const v = lc(popt('stable', 'off'));
	return (v in [ 'add', '1', 'on', 'yes', 'true' ]) ? 'add' : ((v === 'only') ? 'only' : 'off');
})();
const LISTS = (() => {
	let out = [], seen = {};
	const parse = (str) => {
		for (let k in split(lc(str || ''), /[ ,;|\/+，、]+/)) {
			k = RANK_ALIAS[k] || k;
			if ((RANK_KEYS[k] || k === 'smart') && !seen[k]) { seen[k] = 1; push(out, k); }
		}
	};
	parse(popt('list', 'clean,speed'));
	/* 订阅地址把榜单写成了 sort=score,clean（sort 本来只给 smart 用）：没给出有效 list 时按 sort 当榜单 */
	if (!length(Q.list) && length(Q.sort) && !(out[0] === 'smart')) {
		const keep = out; out = []; seen = {};
		parse(Q.sort);
		if (!length(out)) out = keep;
	}
	if (!length(out)) out = [ 'clean', 'speed' ];
	/* 面板「稳定节点优先」：only = 只用稳定榜；add = 稳定榜放最前，再接原来的榜单（smart 模式不改） */
	if (out[0] !== 'smart') {
		if (STABLE_MODE === 'only') out = [ 'stable' ];
		else if (STABLE_MODE === 'add') out = [ 'stable', ...filter(out, (k) => k !== 'stable') ];
	}
	return out;
})();
const SMART = (LISTS[0] === 'smart');
const CLEAN = !(popt('clean', SMART ? '1' : '0') in [ '0', 'false', 'no', 'off' ]);
const MIN_SPEED = clamp_int(opt('minspeed', '1'), 0, 1000, 1);
const SORT = (opt('sort', 'clean') in [ 'clean', 'speed', 'ping', 'score' ]) ? opt('sort', 'clean') : 'clean';
const FRONT_N = clamp_int(opt('fn', '8'), 1, 16, 8);
/* 前置总数上限：不管填多少个前置订阅，最终只放这么多个前置节点（轮流从各订阅取），内存不会随订阅数增长 */
const FRONT_TOTAL = clamp_int(opt('ft', '16'), 1, 16, 16);
const MAX_SOURCES = 20;
const FETCH = (opt('fetch', 'auto') in [ 'auto', 'proxy', 'direct' ]) ? opt('fetch', 'auto') : 'auto';
const VG_BASE = replace(opt('vg', DEF_VG), /\/+$/, '');
const MIXED = uci ? (uci.get('homeproxy', 'infra', 'mixed_port') || '5330') : '5330';

let FRONT_SRC = length(QFRONT) ? QFRONT : [];
if (!length(FRONT_SRC) && uci) {
	const l = uci.get('homeproxy', 'hp_chain', 'front');
	if (type(l) === 'array') FRONT_SRC = l;
	else if (type(l) === 'string' && length(l)) FRONT_SRC = [ l ];
}

/* ---------- 下载：先走本机代理（HomeProxy 混合端口），再直连 ---------- */
function sq(s) {
	return "'" + replace('' + s, /'/g, "'\\''") + "'";
}
const HAS_CURL = system('command -v curl >/dev/null 2>&1') === 0;
let FETCH_NET_FAIL = false;
function fetch_to(url, ua, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsSL --compressed --connect-timeout 8 --max-time ${maxt} -A ${sq(ua)} -o ${sq(out)}`;
		if (px) push(tries, [ 'proxy', `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --user-agent ${sq(ua)} --timeout=${maxt} --tries=1`;
		if (px) push(tries, [ 'proxy', `http_proxy=${sq('http://127.0.0.1:' + MIXED)} https_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	}
	/* HP_CHAIN_FRONT_FMT：记下这次是不是连服务器都没连上（curl 6/7/28/35/52/56），连不上就不必再换格式/UA 重试 */
	FETCH_NET_FAIL = true;
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t[1] + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) { FETCH_NET_FAIL = false; return t[0]; }
		if (!HAS_CURL || !(rc in [ 6, 7, 28, 35, 52, 56 ])) FETCH_NET_FAIL = false;
	}
	fs.unlink(out);
	return null;
}
/* HP_CHAIN_IPQ：POST（ip-api 批量查询用） */
function post_to(url, body_file, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsS --connect-timeout 8 --max-time ${maxt} -H 'Content-Type: application/json' --data-binary @${sq(body_file)} -o ${sq(out)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}`);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --timeout=${maxt} --post-file=${sq(body_file)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `http_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}`);
	}
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) return true;
	}
	fs.unlink(out);
	return false;
}

function readjson(path) {
	const s = fs.readfile(path);
	if (!s) return null;
	let j = null;
	try { j = json(s); } catch (e) { j = null; }
	return j;
}

function save_cache(name, obj) {
	const path = CACHE_DIR + '/' + name;
	const s = sprintf('%J', obj);
	if (fs.readfile(path) === s) return;
	fs.writefile(path + '.tmp', s);
	fs.rename(path + '.tmp', path);
}

/* ---------- 前置（CFPilot / CFNext 等 sing-box JSON 订阅） ---------- */
const INFO_RE = /📊|已用|剩余|流量|到期|过期|套餐|官网|重置|expire|traffic/i;

/* HP_CHAIN_FRONT_FMT：前置订阅给的是 Clash / Mihomo YAML 时也能用（解析器与订阅导入共用同一份） */
function urlencode(v) {
	v = '' + v;
	let o = '';
	for (let i = 0; i < length(v); i++) {
		const c = ord(v, i);
		if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 95 || c == 126) o += chr(c);
		else o += sprintf('%%%02X', c);
	}
	return o;
}
/* HP CLASH YAML parser (hp-chain copy) */
/* HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（如 CFNext 家宽 /woo/sub/clash）→ HomeProxy 节点。
 * 只解析 proxies / proxy-groups 两段（外加带 & 锚点的段落）；
 * vless/vmess/trojan/ss/hysteria2/tuic 转成分享链接走原来的解析器（skip-cert-verify 另外补上），
 * masque 转 masque:// 链接（key/peer/addr/addr6/sni/mtu）走 MASQUE 链接解析（HP_CLASH_YAML_MASQUE_V1）；
 * openvpn / wireguard / socks5 / http 转成 hiddify-core 端点/出站 JSON；dialer-proxy 变成 detour（前置）。 */
function hp_cy_strip(s) {
	let q = '', n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) {
				if (q === "'" && substr(s, i + 1, 1) === "'") { i++; continue; }
				q = '';
			} else if (c === '\\' && q === '"') i++;
		} else if (c === '"' || c === "'") {
			if (i === 0 || match(substr(s, i - 1, 1), /[ \t:,\[{\-]/)) q = c;
		} else if (c === '#' && (i === 0 || match(substr(s, i - 1, 1), /[ \t]/)))
			return rtrim(substr(s, 0, i));
	}
	return rtrim(s);
}
function hp_cy_indent(s) {
	const m = match(s, /^ */);
	return length(m[0]);
}
function hp_cy_unq(s) {
	s = trim(s);
	if (substr(s, 0, 1) === '"' && substr(s, -1) === '"' && length(s) >= 2) {
		let v = null;
		try { v = json(s); } catch (e) { v = null; }
		return (type(v) === 'string') ? v : substr(s, 1, length(s) - 2);
	}
	if (substr(s, 0, 1) === "'" && substr(s, -1) === "'" && length(s) >= 2)
		return replace(substr(s, 1, length(s) - 2), "''", "'");
	return s;
}
/* 找 key 与 value 的分隔冒号（引号外，后面是空格或行尾）；没有返回 -1 */
function hp_cy_colon(s) {
	let q = '', n = length(s), depth = 0;
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) q = '';
			else if (c === '\\' && q === '"') i++;
		} else if ((c === '"' || c === "'") && i === 0) q = c;
		else if (c === '{' || c === '[') depth++;
		else if (c === '}' || c === ']') depth--;
		else if (c === ':' && depth <= 0 && (i + 1 === n || match(substr(s, i + 1, 1), /[ \t]/)))
			return i;
	}
	return -1;
}
function hp_cy_plain(s, anchors) {
	s = trim(s);
	if (s === '' || s === '~' || s === 'null' || s === 'Null' || s === 'NULL') return null;
	if (substr(s, 0, 1) === '*') return anchors[substr(s, 1)];
	if (s === 'true' || s === 'True' || s === 'TRUE') return true;
	if (s === 'false' || s === 'False' || s === 'FALSE') return false;
	if (match(s, /^-?[0-9]+$/) && length(s) < 16) return int(s);
	if (substr(s, 0, 1) === '"' || substr(s, 0, 1) === "'") return hp_cy_unq(s);
	return s;
}
/* 行内 {a: b, c: [d, e]} / [x, y] */
function hp_cy_flow(s, anchors) {
	let pos = 0;
	const n = length(s);
	const ws = function() { while (pos < n && match(substr(s, pos, 1), /[ \t\r\n]/)) pos++; };
	let val;
	const scalar = function(stops) {
		ws();
		const c = substr(s, pos, 1);
		if (c === '"' || c === "'") {
			let st = pos++;
			while (pos < n) {
				const d = substr(s, pos, 1);
				if (d === '\\' && c === '"') { pos += 2; continue; }
				if (d === c) {
					if (c === "'" && substr(s, pos + 1, 1) === "'") { pos += 2; continue; }
					pos++;
					break;
				}
				pos++;
			}
			return hp_cy_unq(substr(s, st, pos - st));
		}
		let st = pos;
		while (pos < n) {
			const d = substr(s, pos, 1);
			if (index(stops, d) >= 0) {
				if (d !== ':' || pos + 1 >= n || match(substr(s, pos + 1, 1), /[ \t,}\]]/)) break;
			}
			pos++;
		}
		return hp_cy_plain(substr(s, st, pos - st), anchors);
	};
	val = function() {
		ws();
		const c = substr(s, pos, 1);
		if (c === '{') {
			pos++;
			let o = {};
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === '}') { pos++; break; }
				const k = scalar(':,}');
				ws();
				let v = null;
				if (substr(s, pos, 1) === ':') { pos++; v = val(); }
				if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
				else if (k != null) o['' + k] = v;
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === '}') { pos++; break; }
				else if (pos < n && substr(s, pos, 1) !== '}') pos++;
			}
			return o;
		}
		if (c === '[') {
			pos++;
			let a = [];
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === ']') { pos++; break; }
				push(a, val());
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === ']') { pos++; break; }
				else if (pos < n) pos++;
			}
			return a;
		}
		return scalar(',}]');
	};
	return val();
}
function hp_cy_balanced(s) {
	let q = '', d = 0, n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') { if (c === q) q = ''; else if (c === '\\' && q === '"') i++; }
		else if (c === '"' || c === "'") q = c;
		else if (c === '{' || c === '[') d++;
		else if (c === '}' || c === ']') d--;
	}
	return d <= 0;
}
/* 缩进块解析器：L = 原始行数组（会就地改写列表项的 "- "），st = { i } 当前行号 */
function hp_cy_parser(L, anchors) {
	const N = length(L);
	const skip = function(st) {
		while (st.i < N) {
			const t = trim(L[st.i]);
			if (t === '' || substr(t, 0, 1) === '#' || t === '---') st.i++;
			else break;
		}
	};
	let block;
	/* 值：可能带 &锚点，可能是 | > 块、行内集合、标量，或空（下级缩进块） */
	const value = function(st, raw, ind) {
		let v = trim(raw), anc = null;
		const am = match(v, /^&([^ \t]+)[ \t]*(.*)$/);
		if (am) { anc = am[1]; v = am[2]; }
		let out;
		if (match(v, /^[|>][-+0-9]*$/)) {
			let lines = [], bi = -1;
			while (st.i < N) {
				const r = L[st.i];
				if (trim(r) === '') { push(lines, ''); st.i++; continue; }
				const ri = hp_cy_indent(r);
				if (ri <= ind) break;
				if (bi < 0) bi = ri;
				push(lines, substr(r, (ri < bi) ? ri : bi));
				st.i++;
			}
			while (length(lines) && lines[length(lines) - 1] === '') pop(lines);
			out = join(substr(v, 0, 1) === '>' ? ' ' : '\n', lines);
			if (substr(v, 0, 1) === '|' && index(v, '-') < 0) out += '\n';
		} else if (v === '') {
			skip(st);
			if (st.i < N) {
				const ni = hp_cy_indent(L[st.i]);
				const nt = ltrim(L[st.i]);
				if (ni > ind || (ni === ind && (nt === '-' || substr(nt, 0, 2) === '- ')))
					out = block(st, ni);
				else out = null;
			} else out = null;
		} else if (substr(v, 0, 1) === '{' || substr(v, 0, 1) === '[') {
			while (!hp_cy_balanced(v) && st.i < N) { v += ' ' + hp_cy_strip(trim(L[st.i])); st.i++; }
			out = hp_cy_flow(v, anchors);
		} else
			out = hp_cy_plain(v, anchors);
		if (anc) anchors[anc] = out;
		return out;
	};
	block = function(st, ind) {
		skip(st);
		if (st.i >= N) return null;
		const first = ltrim(L[st.i]);
		if (first === '-' || substr(first, 0, 2) === '- ') {
			let a = [];
			while (st.i < N) {
				skip(st);
				if (st.i >= N) break;
				const r = L[st.i], ri = hp_cy_indent(r), t = ltrim(r);
				if (ri !== ind || !(t === '-' || substr(t, 0, 2) === '- ')) break;
				const rest = substr(t, 1);
				const ci = ind + 1 + hp_cy_indent(rest);
				const content = hp_cy_strip(trim(rest));
				const fc = substr(content, 0, 1);
				if (content === '') { st.i++; push(a, value(st, '', ind)); }
				else if (fc !== '{' && fc !== '[' && fc !== '&' && fc !== '*' && hp_cy_colon(content) > 0) {
					/* "- key: v" → 把 "- " 换成空格，按内容列继续当映射解析 */
					let pad = '';
					for (let k = 0; k < ci; k++) pad += ' ';
					L[st.i] = pad + trim(rest);
					push(a, block(st, ci));
				} else { st.i++; push(a, value(st, content, ind)); }
			}
			return a;
		}
		let o = {};
		while (st.i < N) {
			skip(st);
			if (st.i >= N) break;
			const r = L[st.i], ri = hp_cy_indent(r);
			if (ri !== ind) break;
			const t = hp_cy_strip(trim(r));
			if (substr(t, 0, 2) === '- ' || t === '-') break;
			const c = hp_cy_colon(t);
			st.i++;
			if (c <= 0) continue;
			const k = hp_cy_unq(substr(t, 0, c));
			const v = value(st, substr(t, c + 1), ind);
			if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
			else o[k] = v;
		}
		return o;
	};
	return block;
}
/* 整个文档 → { proxies, groups }；只解析需要的顶层段，单段出错不影响其它段 */
function hp_cy_parse(text) {
	const L = split(replace(text, /\r/g, ''), '\n');
	const N = length(L);
	let anchors = {}, res = { proxies: [], groups: [], providers: 0 };
	let starts = [];
	for (let i = 0; i < N; i++) {
		const r = L[i];
		if (length(r) && !match(r, /^[- \t#]/) && hp_cy_colon(hp_cy_strip(r)) > 0) push(starts, i);
	}
	for (let si = 0; si < length(starts); si++) {
		const a = starts[si], b = (si + 1 < length(starts)) ? starts[si + 1] : N;
		const key = hp_cy_unq(substr(L[a], 0, hp_cy_colon(L[a])));
		if (key === 'proxy-providers') res.providers++;
		let want = (key === 'proxies' || key === 'proxy-groups');
		if (!want) {
			for (let j = a; j < b && !want; j++)
				if (match(L[j], /:[ \t]+&[^ \t]/) || match(L[j], /^[ \t]*-[ \t]+&[^ \t]/)) want = true;
		}
		if (!want) continue;
		let seg = [];
		for (let j = a; j < b; j++) push(seg, L[j]);
		try {
			const doc = hp_cy_parser(seg, anchors)({ i: 0 }, 0);
			if (type(doc) === 'object') {
				if (key === 'proxies' && type(doc.proxies) === 'array') res.proxies = doc.proxies;
				if (key === 'proxy-groups' && type(doc['proxy-groups']) === 'array') res.groups = doc['proxy-groups'];
			}
		} catch (e) {
			log(sprintf('Clash YAML: section "%s" could not be parsed (%s), skipped.', key, e));
		}
	}
	return res;
}
function hp_cy_is_yaml(body) {
	return !!match(body, /(^|\n)(proxies|proxy-groups)[ \t]*:[ \t]*(\r?\n|$)/);
}
function hp_cy_pem(v) {
	if (type(v) !== 'string') return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => trim(l)), (l) => length(l));
}
function hp_cy_s(v) { return (v == null) ? '' : ('' + v); }
function hp_cy_flag(v) { return v === true || v === 'true' || v === 1 || v === '1'; }
/* 生成分享链接需要的 query 串 */
function hp_cy_q(kv) {
	let q = [];
	for (let k in kv)
		if (kv[k] != null && hp_cy_s(kv[k]) !== '') push(q, k + '=' + urlencode(hp_cy_s(kv[k])));
	return length(q) ? ('?' + join('&', q)) : '';
}
function hp_cy_host(h) {
	h = hp_cy_s(h);
	return (index(h, ':') >= 0 && substr(h, 0, 1) !== '[') ? ('[' + h + ']') : h;
}
/* vless/vmess/trojan 共用的传输层参数 */
function hp_cy_transport(p, q) {
	const net = hp_cy_s(p.network) || 'tcp';
	q.type = net;
	if (net === 'ws') {
		const wo = (type(p['ws-opts']) === 'object') ? p['ws-opts'] : {};
		const hd = (type(wo.headers) === 'object') ? wo.headers : {};
		let path = hp_cy_s(wo.path) || '/';
		const ed = int(wo['max-early-data'] || 0);
		if (ed > 0 && index(path, '?ed=') < 0) path += '?ed=' + ed;
		q.path = path;
		q.host = hd.Host || hd.host || null;
	} else if (net === 'grpc') {
		const go = (type(p['grpc-opts']) === 'object') ? p['grpc-opts'] : {};
		q.serviceName = go['grpc-service-name'] || null;
	} else if (net === 'h2' || net === 'http') {
		const ho = (type(p['h2-opts']) === 'object') ? p['h2-opts'] : ((type(p['http-opts']) === 'object') ? p['http-opts'] : {});
		q.type = 'http';
		let host = ho.host;
		if (type(host) === 'array') host = join(',', host);
		let path = ho.path;
		if (type(path) === 'array') path = path[0];
		q.host = host || null;
		q.path = path || null;
	} else if (net === 'httpupgrade') {
		const ho = (type(p['http-upgrade-opts']) === 'object') ? p['http-upgrade-opts'] : ((type(p['ws-opts']) === 'object') ? p['ws-opts'] : {});
		const hd = (type(ho.headers) === 'object') ? ho.headers : {};
		q.path = ho.path || null;
		q.host = ho.host || hd.Host || null;
	} else if (net !== 'tcp') {
		return false;
	}
	return true;
}
function hp_cy_alpn(p) {
	return (type(p.alpn) === 'array') ? join(',', p.alpn) : (p.alpn ? hp_cy_s(p.alpn) : null);
}
/* 单个 Clash 代理 → { link } 或 { obj }；不支持返回 { skip: 原因 } */
function hp_cy_proxy(p) {
	const t = lc(hp_cy_s(p.type)), name = hp_cy_s(p.name), host = hp_cy_host(p.server), port = int(p.port || 0);
	if (!length(name) || !length(hp_cy_s(p.server)) || port < 1 || port > 65535)
		return { skip: 'missing server/port' };
	const frag = '#' + urlencode(name);
	const sni = p.servername || p.sni || null;
	const insecure = hp_cy_flag(p['skip-cert-verify']);
	if (t === 'vless' || t === 'trojan') {
		let q = {};
		if (t === 'vless') q.encryption = 'none';
		const ro = (type(p['reality-opts']) === 'object') ? p['reality-opts'] : null;
		if (ro) { q.security = 'reality'; q.pbk = ro['public-key']; q.sid = ro['short-id']; }
		else q.security = (t === 'trojan' || hp_cy_flag(p.tls)) ? 'tls' : 'none';
		q.sni = sni;
		q.alpn = hp_cy_alpn(p);
		q.fp = p['client-fingerprint'] || null;
		if (t === 'vless') q.flow = p.flow || null;
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const user = (t === 'vless') ? hp_cy_s(p.uuid) : hp_cy_s(p.password);
		if (!length(user)) return { skip: 'missing uuid/password' };
		return { link: t + '://' + urlencode(user) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'vmess') {
		let q = {};
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const v = {
			v: '2', ps: name, add: hp_cy_s(p.server), port: '' + port, id: hp_cy_s(p.uuid),
			aid: '' + int(p.alterId || 0), scy: hp_cy_s(p.cipher) || 'auto',
			net: q.type, type: 'none', host: q.host || '', path: q.path || q.serviceName || '',
			tls: hp_cy_flag(p.tls) ? 'tls' : '', sni: sni || '', alpn: hp_cy_alpn(p) || '',
			fp: p['client-fingerprint'] || ''
		};
		for (let k in [ 'host', 'path', 'tls', 'sni', 'alpn', 'fp' ])
			if (v[k] === '') delete v[k];
		return { link: 'vmess://' + b64enc(sprintf('%J', v)), insecure: insecure };
	}
	if (t === 'ss') {
		const method = hp_cy_s(p.cipher), pw = hp_cy_s(p.password);
		if (!length(method) || !length(pw)) return { skip: 'missing cipher/password' };
		let q = {};
		const po = (type(p['plugin-opts']) === 'object') ? p['plugin-opts'] : {};
		if (p.plugin === 'obfs')
			q.plugin = 'obfs-local;obfs=' + hp_cy_s(po.mode || 'http') + (po.host ? (';obfs-host=' + po.host) : '');
		else if (p.plugin === 'v2ray-plugin')
			q.plugin = 'v2ray-plugin;' + (hp_cy_flag(po.tls) ? 'tls;' : '') + 'mode=' + hp_cy_s(po.mode || 'websocket') +
				(po.host ? (';host=' + po.host) : '') + (po.path ? (';path=' + po.path) : '');
		else if (p.plugin) return { skip: 'unsupported ss plugin ' + p.plugin };
		const ui = replace(replace(replace(b64enc(method + ':' + pw), /=+$/, ''), /\+/g, '-'), /\//g, '_');
		return { link: 'ss://' + ui + '@' + host + ':' + port + hp_cy_q(q) + frag };
	}
	if (t === 'hysteria2' || t === 'hy2') {
		const q = { sni: sni, insecure: insecure ? '1' : null, obfs: p.obfs || null, 'obfs-password': p['obfs-password'] || null };
		return { link: 'hysteria2://' + urlencode(hp_cy_s(p.password || p.auth)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'tuic') {
		const q = { sni: sni, alpn: hp_cy_alpn(p), congestion_control: p['congestion-controller'] || null, udp_relay_mode: p['udp-relay-mode'] || null };
		return { link: 'tuic://' + urlencode(hp_cy_s(p.uuid)) + ':' + urlencode(hp_cy_s(p.password)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'openvpn') {
		const ca = hp_cy_pem(p.ca);
		if (!length(ca)) return { skip: 'openvpn without ca' };
		const net = lc(hp_cy_s(p.proto || p.network || (hp_cy_flag(p.udp) ? 'udp' : 'tcp')));
		const fallback = substr(trim(hp_cy_s(p.cipher)), 0, 40) || 'AES-128-CBC';
		let ciphers = [], seen = {};
		let dc = p['data-ciphers'] || p.data_ciphers || [];
		if (type(dc) === 'string') dc = split(dc, /[:, ]+/);
		for (let c in [ ...dc, fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
			c = substr(trim(hp_cy_s(c)), 0, 40);
			if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
		}
		let tls = { certificate: ca, certificate_profile: 'legacy',
			remote_certificate_tls: (p['remote-cert-tls'] === 'server') ? 'server' : 'none' };
		const cert = hp_cy_pem(p.cert), key = hp_cy_pem(p.key), tc = hp_cy_pem(p['tls-crypt']), ta = hp_cy_pem(p['tls-auth']);
		if (length(cert)) tls.client_certificate = cert;
		if (length(key)) tls.client_key = key;
		if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
		else if (length(ta)) {
			tls.control_wrap = { type: 'tls_auth', key: ta };
			const kd = hp_cy_s(p['key-direction']);
			if (kd === '0') tls.control_wrap.direction = 'server';
			else if (kd === '1') tls.control_wrap.direction = 'client';
		}
		let ep = {
			type: 'openvpn-client', tag: name, mode: 'tls', network: (net === 'udp') ? 'udp' : 'tcp',
			server: hp_cy_s(p.server), server_port: port,
			on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
			data_ciphers: ciphers, data_ciphers_fallback: fallback,
			auth: substr(trim(hp_cy_s(p.auth)), 0, 24) || 'SHA1',
			tls: tls
		};
		if (length(hp_cy_s(p.username))) { ep.username = hp_cy_s(p.username); ep.password = hp_cy_s(p.password); }
		const hs = int(p['handshake-timeout'] || p['hand-window'] || 0);
		if (hs >= 5 && hs <= 300) ep.handshake_window = hs + 's';
		const mtu = int(p.mtu || p['tun-mtu'] || 0);
		if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
		if (p['comp-lzo'] != null) {
			const c = lc(hp_cy_s(p['comp-lzo']));
			ep.compression_lzo = (c in [ 'no', 'yes', 'adaptive', 'false', 'true' ]) ? ((c === 'false') ? 'no' : ((c === 'true') ? 'yes' : c)) : 'yes';
		}
		return { obj: ep, udp: (net === 'udp') };
	}
	if (t === 'wireguard') {
		let addr = [];
		if (p.ip) push(addr, index(hp_cy_s(p.ip), '/') >= 0 ? hp_cy_s(p.ip) : (hp_cy_s(p.ip) + '/32'));
		if (p.ipv6) push(addr, index(hp_cy_s(p.ipv6), '/') >= 0 ? hp_cy_s(p.ipv6) : (hp_cy_s(p.ipv6) + '/128'));
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])) || !length(addr))
			return { skip: 'wireguard missing keys/ip' };
		let peer = { address: hp_cy_s(p.server), port: port, public_key: hp_cy_s(p['public-key']),
			allowed_ips: (type(p['allowed-ips']) === 'array') ? p['allowed-ips'] : [ '0.0.0.0/0', '::/0' ] };
		if (p['pre-shared-key']) peer.pre_shared_key = hp_cy_s(p['pre-shared-key']);
		if (type(p.reserved) === 'array') peer.reserved = p.reserved;
		let ep = { type: 'wireguard', tag: name, address: addr, private_key: hp_cy_s(p['private-key']), peers: [ peer ] };
		if (int(p.mtu || 0) >= 576) ep.mtu = int(p.mtu);
		return { obj: ep, udp: true };
	}
	if (t === 'socks5' || t === 'http') {
		const tls = (t === 'http' && hp_cy_flag(p.tls));
		if (!length(hp_cy_s(p['dialer-proxy']))) {
			const ui = length(hp_cy_s(p.username)) ? (urlencode(hp_cy_s(p.username)) + ':' + urlencode(hp_cy_s(p.password)) + '@') : '';
			return { link: ((t === 'socks5') ? 'socks5' : (tls ? 'https' : 'http')) + '://' + ui + host + ':' + port + frag, insecure: insecure };
		}
		let o = { type: (t === 'socks5') ? 'socks' : 'http', tag: name, server: hp_cy_s(p.server), server_port: port };
		if (length(hp_cy_s(p.username))) { o.username = hp_cy_s(p.username); o.password = hp_cy_s(p.password); }
		if (tls) o.tls = { enabled: true, server_name: sni, insecure: insecure };
		return { obj: o };
	}
	/* HP_MASQUE_CLASH_IMPORT_V2: WARP MASQUE nodes only; reject incompatible modes. */
	if (t === 'masque') {
		const net = lc(hp_cy_s(p.network || 'quic'));
		if (!(net in ['quic', 'h3', 'h2'])) return { skip: 'MASQUE network unsupported: ' + net };
		if (length(hp_cy_s(p['dialer-proxy']))) return { skip: 'MASQUE dialer-proxy not supported' };
		if (p.udp === false || p.udp === 'false') return { skip: 'MASQUE udp=false cannot be represented safely' };
		const uri = hp_cy_s(p.uri);
		if (length(uri) && uri !== 'https://cloudflareaccess.com' && uri !== 'https://cloudflareaccess.com/')
			return { skip: 'MASQUE non-default URI not supported' };
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])))
			return { skip: 'MASQUE missing private-key/public-key' };
		let addr = [];
		if (length(hp_cy_s(p.ip))) push(addr, hp_cy_s(p.ip));
		if (length(hp_cy_s(p.ipv6))) push(addr, hp_cy_s(p.ipv6));
		if (!length(addr)) return { skip: 'MASQUE missing tunnel address' };
		const q = { privateKey: p['private-key'], publicKey: p['public-key'], ip: join(',', addr),
		            sni: sni, transport: net === 'h2' ? 'h2' : 'h3', scanner: '0',
		            mtu: p.mtu || null, insecure: insecure ? '1' : null };
		return { link: 'masque://' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	return { skip: 'unsupported type ' + t };
}
/* 转换整份订阅：返回 { config: {outbounds, endpoints}（给 hp_mq_expand）, nodes: 链接节点, stats } */
function hp_cy_convert(text, opts) {
	opts = opts || {};
	const y = hp_cy_parse(text);
	let nodes = [], outbounds = [], endpoints = [], names = {}, groups = {}, st = { links: 0, objs: 0, skipped: 0, chained: 0 };
	for (let g in y.groups)
		if (type(g) === 'object' && length(hp_cy_s(g.name))) groups[hp_cy_s(g.name)] = g;
	for (let p in y.proxies)
		if (type(p) === 'object' && length(hp_cy_s(p.name))) names[hp_cy_s(p.name)] = true;
	for (let p in y.proxies) {
		if (type(p) !== 'object') continue;
		const r = hp_cy_proxy(p);
		const name = hp_cy_s(p.name);
		if (r.skip) {
			log(sprintf('Clash YAML: skipping %s (%s).', name || '?', r.skip));
			st.skipped++;
			continue;
		}
		const dp = hp_cy_s(p['dialer-proxy']);
		if (r.link) {
			if (length(dp)) log(sprintf('Clash YAML: %s uses dialer-proxy %s, which share links cannot carry; imported without it.', name, dp));
			push(nodes, { nodetype: 'hp_clash_uri', link: r.link, insecure: r.insecure ? '1' : '0' });
			st.links++;
			continue;
		}
		if (length(dp)) {
			if (r.udp && !opts.udp_chain) {
				log(sprintf('Clash YAML: skipping UDP node %s behind front %s (fronts usually relay TCP only; enable it in subscription options).', name, dp));
				st.skipped++;
				continue;
			}
			r.obj.detour = dp;
			st.chained++;
		}
		if (r.obj.type in [ 'openvpn-client', 'wireguard' ]) push(endpoints, r.obj);
		else push(outbounds, r.obj);
		st.objs++;
	}
	/* dialer-proxy 指向的组：放一个同名 urltest 占位，hp_mq_expand 据此标记“前置是组”，
	 * 生成配置时 HP_CHAIN_DETOUR 用本订阅里的普通节点建「隧道前置」测速组。 */
	let used = {};
	for (let list in [ endpoints, outbounds ])
		for (let o in list)
			if (length(o.detour) && groups[o.detour]) used[o.detour] = true;
	for (let gname in used) {
		const g = groups[gname];
		let members = [];
		for (let m in (type(g.proxies) === 'array' ? g.proxies : []))
			if (names[hp_cy_s(m)]) push(members, hp_cy_s(m));
		push(outbounds, { type: 'urltest', tag: gname, outbounds: members, url: 'https://www.youtube.com/generate_204', interval: '30m', idle_timeout: '60m' });
	}
	return { config: { outbounds: outbounds, endpoints: endpoints }, nodes: nodes, stats: st, providers: y.providers,
		proxies: length(y.proxies), groups: length(y.groups) };
}
/* HP CLASH YAML parser end (hp-chain copy) */

/* 前置订阅依次尝试的「地址 + UA」：sing-box JSON → Clash YAML → v2rayN 分享链接 → 浏览器；
 * 面板「本地双跳订阅：前置格式回退」关掉时只试前三种（旧行为） */
const UA_CLASH = 'clash.meta/1.19.0 mihomo/1.19.0';
const UA_V2RAYN = 'v2rayN/6.45';
const UA_ROCKET = 'Shadowrocket/2070 CFNetwork/1410.0.3 Darwin/22.6.0';
const FRONT_FALLBACK = !(lc('' + popt('front_fallback', '1')) in [ '0', 'off', 'no', 'false' ]);
const FRONT_UA = trim('' + popt('front_ua', ''));
function front_url_variant(u) {
	/* CFPilot 订阅给的是 ?target=clash，改成 sing-box JSON；CFNext /sub/clash → /sub/singbox */
	let v = replace(u, /([?&])target=[^&]*/, '$1target=singbox');
	if (v === u) v = replace(u, /\/sub\/clash(\?|$)/, '/sub/singbox$1');
	return v;
}

function front_tries(src, meta) {
	let out = [], seen = {};
	const add = (u, ua, why) => { if (length(u) && length(ua) && !seen[u + '|' + ua]) { seen[u + '|' + ua] = 1; push(out, [ u, ua, why ]); } };
	if (FRONT_FALLBACK && type(meta) === 'object' && length(meta.url) && length(meta.ua)) add(meta.url, meta.ua, '上次成功的方式');
	if (length(FRONT_UA)) add(src, FRONT_UA, '自定义 UA');
	add(front_url_variant(src), UA_SINGBOX, 'sing-box');
	add(src, UA_SINGBOX, 'sing-box');
	add(src, UA_V2RAYN, 'v2rayN');
	if (FRONT_FALLBACK) {
		add(src, UA_CLASH, 'Clash');
		const cv = replace(src, /([?&])target=[^&]*/, '$1target=clash');
		if (cv !== src) add(cv, UA_CLASH, 'Clash');
		const bv = replace(src, /([?&])target=[^&]*/, '$1target=v2ray');
		if (bv !== src) add(bv, UA_V2RAYN, 'v2rayN');
		add(src, UA_ROCKET, 'Shadowrocket');
		add(src, UA_BROWSER, '浏览器');
	}
	return out;
}

/* ---- 分享链接（edgetunnel / CFnew 等默认给 base64 链接列表）→ sing-box 出站 ---- */
function qs_parse(q) {
	let o = {};
	for (let kv in split(q || '', '&')) {
		if (!length(kv)) continue;
		const j = index(kv, '=');
		o[lc(unesc(j < 0 ? kv : substr(kv, 0, j)))] = unesc(j < 0 ? '' : substr(kv, j + 1));
	}
	return o;
}
function b64any(s) {
	s = replace(replace(trim(s || ''), /-/g, '+'), /_/g, '/');
	s = replace(s, /[^A-Za-z0-9+\/=]/g, '');
	while (length(s) % 4) s += '=';
	let r = null;
	try { r = b64dec(s); } catch (e) { r = null; }
	return r;
}
function ws_path(o, path) {
	path = path || '/';
	/* edgetunnel 风格 /?ed=2560 → sing-box 早期数据 */
	const m = match(path, /^(.*)[?&]ed=([0-9]+)(.*)$/);
	if (m) {
		o.transport.max_early_data = int(m[2]);
		o.transport.early_data_header_name = 'Sec-WebSocket-Protocol';
		path = m[1] + m[3];
		path = replace(path, /\?$/, '');
		if (!length(path)) path = '/';
	}
	o.transport.path = path;
}
function apply_stream(o, p, host_default) {
	const net = lc(p.type || p.net || 'tcp');
	const sec = lc(p.security || p.tls || '');
	const host = p.host || '';
	if (net === 'ws') {
		o.transport = { type: 'ws' };
		ws_path(o, p.path);
		if (length(host)) o.transport.headers = { Host: host };
	} else if (net === 'grpc') {
		o.transport = { type: 'grpc', service_name: p.servicename || p.path || '' };
	} else if (net === 'httpupgrade') {
		o.transport = { type: 'httpupgrade', path: p.path || '/' };
		if (length(host)) o.transport.host = host;
	} else if (net !== 'tcp' && net !== '' && net !== 'none')
		return false; /* xhttp / kcp 等 sing-box 不支持的传输，跳过 */
	if (sec === 'tls' || sec === 'reality') {
		o.tls = { enabled: true, server_name: p.sni || p.peer || host || host_default };
		if (p.allowinsecure in [ '1', 'true' ] || p.insecure in [ '1', 'true' ]) o.tls.insecure = true;
		if (length(p.alpn)) o.tls.alpn = split(p.alpn, ',');
		o.tls.utls = { enabled: true, fingerprint: length(p.fp) ? p.fp : 'chrome' };
		if (sec === 'reality') {
			if (!length(p.pbk)) return false;
			o.tls.reality = { enabled: true, public_key: p.pbk, short_id: p.sid || '' };
		}
	}
	return true;
}
function host_port(hp) {
	let m = match(hp, /^\[([^\]]+)\]:([0-9]+)$/) || match(hp, /^([^:\/]+):([0-9]+)$/);
	return m ? [ m[1], int(m[2]) ] : null;
}
function link_to_outbound(l) {
	l = trim(l);
	let m = match(l, /^(vless|trojan):\/\/([^@]+)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { type: kind, tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1] };
		if (kind === 'vless') {
			o.uuid = unesc(m[2]);
			if (length(p.flow)) o.flow = p.flow;
		} else {
			o.password = unesc(m[2]);
			if (!length(p.security)) p.security = 'tls';
		}
		return apply_stream(o, p, hp[0]) ? o : null;
	}
	m = match(l, /^ss:\/\/([^#]+)(#(.*))?$/i);
	if (m) {
		let body = m[1], q = '';
		const qi = index(body, '?');
		if (qi >= 0) { q = substr(body, qi + 1); body = substr(body, 0, qi); }
		body = replace(body, /\/+$/, '');
		let ui = null, hp = null;
		const at = rindex(body, '@');
		if (at >= 0) {
			ui = unesc(substr(body, 0, at));
			if (index(ui, ':') < 0) ui = b64any(ui) || '';
			hp = host_port(substr(body, at + 1));
		} else {
			const d = b64any(body) || '';
			const a2 = rindex(d, '@');
			if (a2 >= 0) { ui = substr(d, 0, a2); hp = host_port(substr(d, a2 + 1)); }
		}
		const c = index(ui || '', ':');
		if (!hp || c <= 0) return null;
		if (length(qs_parse(q).plugin)) return null; /* 插件（obfs/v2ray-plugin）前置不支持 */
		return { type: 'shadowsocks', tag: length(m[3]) ? trim(unesc(m[3])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			method: substr(ui, 0, c), password: substr(ui, c + 1) };
	}
	m = match(l, /^(hysteria2|hy2|tuic|anytls):\/\/([^@]*)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			tls: { enabled: true, server_name: p.sni || p.peer || hp[0], alpn: length(p.alpn) ? split(p.alpn, ',') : [ 'h3' ] } };
		if (p.insecure in [ '1', 'true' ] || p.allowinsecure in [ '1', 'true' ]) o.tls.insecure = true;
		const ui = unesc(m[2]);
		if (kind === 'anytls') {
			o.type = 'anytls'; o.password = ui;
			if (!length(p.alpn)) delete o.tls.alpn;
		} else if (kind === 'tuic') {
			const c = index(ui, ':');
			if (c <= 0) return null;
			o.type = 'tuic'; o.uuid = substr(ui, 0, c); o.password = substr(ui, c + 1);
			o.congestion_control = p.congestion_control || 'bbr';
		} else {
			o.type = 'hysteria2'; o.password = ui;
			if (length(p.obfs)) o.obfs = { type: p.obfs, password: p['obfs-password'] || '' };
		}
		return o;
	}
	m = match(l, /^vmess:\/\/(.+)$/i);
	if (m) {
		let j = null;
		try { j = json(b64any(m[1]) || ''); } catch (e) { j = null; }
		if (type(j) !== 'object' || !length(j.add) || !j.port || !length(j.id)) return null;
		let o = { type: 'vmess', tag: j.ps || (j.add + ':' + j.port), server: j.add, server_port: int(j.port), uuid: j.id,
		          security: j.scy || 'auto', alter_id: int(j.aid || 0) };
		const p = { type: j.net, security: (j.tls === 'tls') ? 'tls' : '', host: j.host, path: j.path, sni: j.sni, alpn: j.alpn, fp: j.fp,
		            servicename: j.path, allowinsecure: '' + (j.allowInsecure ?? '') };
		return apply_stream(o, p, j.add) ? o : null;
	}
	return null;
}
function parse_links(body) {
	let text = body;
	if (!match(text, /:\/\//)) text = b64any(text) || '';
	let out = [];
	for (let l in split(text, /\r\n|\r|\n/)) {
		if (!match(l, /^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls):\/\//i)) continue;
		const o = link_to_outbound(l);
		if (o && !match(o.tag || '', INFO_RE)) push(out, o);
	}
	return out;
}

let PARSE_FMT = '';
function parse_front_yaml(raw) {
	let out = [];
	const y = hp_cy_parse(raw);
	for (let p in y.proxies) {
		if (type(p) !== 'object' || match('' + (p.name || ''), INFO_RE)) continue;
		const r = hp_cy_proxy(p);
		if (!r.link) continue;
		const o = link_to_outbound(r.link);
		if (!o) continue;
		if (r.insecure && type(o.tls) === 'object') o.tls.insecure = true;
		push(out, o);
	}
	return out;
}
function parse_front(path) {
	const raw = fs.readfile(path);
	PARSE_FMT = '';
	if (!raw) return null;
	let j = null;
	if (match(raw, /^[ \t\r\n]*[{\[]/)) {
		try { j = json(raw); } catch (e) { j = null; }
	}
	if (type(j) !== 'object' || type(j.outbounds) !== 'array') {
		if (j === null && hp_cy_is_yaml(raw)) {
			let l = null;
			try { l = parse_front_yaml(raw); } catch (e) { l = null; }
			if (length(l)) PARSE_FMT = 'Clash YAML';
			return length(l) ? l : null;
		}
		const l = (j === null && !match(raw, /^[ \t\r\n]*(proxies:|port:|mixed-port:|#|<)/i)) ? parse_links(raw) : [];
		if (length(l)) PARSE_FMT = match(raw, /:\/\//) ? '分享链接' : '分享链接(Base64)';
		return length(l) ? l : null;
	}
	PARSE_FMT = 'sing-box JSON';
	let out = [];
	for (let o in j.outbounds) {
		if (type(o) !== 'object' || !FRONT_TYPES[o.type] || !length(o.server) || !o.server_port) continue;
		if (match(o.tag || '', INFO_RE)) continue;
		delete o.detour;
		delete o.routing_mark;
		push(out, o);
	}
	return out;
}

let front_outbounds = [], front_tags = [], used = { [GROUP_CF]: 1, [GROUP_VG]: 1, 'PROXY': 1, 'direct': 1 };
function uniq_tag(base) {
	let t = base, i = 2;
	while (used[t]) t = base + ' #' + i++;
	used[t] = 1;
	return t;
}

/* HP_CHAIN_REFILL_CACHE：这次是不是 OpenVPN 自动补充触发的（输出文件名 hp-chain-<订阅哈希>.json） */
const REFILL_LIST = getenv('HPC_REFILL_LIST') || '/var/run/homeproxy/hp-chain-refill.list';
const REFILL = (() => {
	const m = match(OUT, /hp-chain-([0-9a-f]{32})\.json$/);
	const st = fs.stat(REFILL_LIST);
	/* 超过 15 分钟的标记作废（那次更新没跑成），免得之后手动更新也误用缓存 */
	if (st && time() - st.mtime > 900) { fs.unlink(REFILL_LIST); return false; }
	const raw = fs.readfile(REFILL_LIST);
	if (!m || !raw) return false;
	let hit = false, rest = [];
	for (let l in split(raw, '\n')) {
		l = trim(l);
		if (!length(l)) continue;
		if (l === m[1]) hit = true; else push(rest, l);
	}
	if (!hit) return false;
	if (length(rest)) fs.writefile(REFILL_LIST, join('\n', rest) + '\n');
	else fs.unlink(REFILL_LIST);
	return true;
})();
if (REFILL) log('OpenVPN 自动补充：前置沿用缓存（不请求前置订阅），只重新拉 VPNGate 列表');
/* HP_CHAIN_FRONT_OPTS */
const FRONT_CACHE_MODE = (lc(popt('front_mode', 'auto')) === 'cache');
if (FRONT_CACHE_MODE && !REFILL) log('前置更新方式：一直用缓存（只拉 boat / VPNGate 列表；没有缓存的前置才下载）');
const FRONT_EXCL = filter(map(split(lc(popt('front_exclude', '')), /[ ,;|，、]+/), (x) => trim(x)), (x) => length(x));
function front_excluded(name, src) {
	const n = lc(name), u = lc(src);
	for (let k in FRONT_EXCL)
		if (index(n, k) >= 0 || index(u, k) >= 0) return k;
	return null;
}
function shash(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++) h = ((h * 33) ^ ord(str, i)) & 0x7fffffff;
	return sprintf('%08x', h);
}
function front_meta(src) {
	const c = readjson(CACHE_DIR + '/front-' + shash(src) + '.json');
	return (type(c) === 'object' && c.src === src) ? c : null;
}
function front_cache(i, src) {
	for (let f in [ 'front-' + shash(src) + '.json', 'front' + i + '.json' ]) {
		const c = readjson(CACHE_DIR + '/' + f);
		if (type(c) === 'object' && c.src === src && length(c.list)) return c.list;
	}
	return null;
}

let per_front = [];
fs.mkdir(TMP_DIR);
fs.mkdir(CACHE_DIR);
const T0 = time();
for (let i = 0; i < length(FRONT_SRC) && i < MAX_SOURCES; i++) {
	let src = trim(FRONT_SRC[i]), name = '';
	const bar = index(src, '|');
	if (bar > 0 && !match(substr(src, 0, bar), /^https?:/)) { name = trim(substr(src, 0, bar)); src = trim(substr(src, bar + 1)); }
	if (!match(src, /^https?:\/\//)) continue;
	if (!length(name)) {
		const m = match(src, /^https?:\/\/([^\/.:]+)/);
		name = m ? m[1] : ('前置' + (i + 1));
	}
	const ex = front_excluded(name, src);
	if (ex) { log(sprintf('前置 %s 已排除（关键字 %s），不下载', name, ex)); continue; }
	const tmp = TMP_DIR + '/front' + i + '.json';
	let list = null;
	if (REFILL || FRONT_CACHE_MODE) {
		const c = front_cache(i, src);
		if (c) {
			push(per_front, { name: name, list: c });
			continue;
		}
	}
	/* 订阅很多时控制总耗时（HomeProxy 单次更新 420 秒超时），超时的直接用缓存 */
	const meta = front_meta(src);
	const tries = (time() - T0 > 200) ? [] : front_tries(src, meta);
	const TS = time();
	let ok_t = null, got_fmt = [];
	for (let t in tries) {
		/* 单个前置最多花 90 秒；连服务器都连不上就不再换格式重试 */
		if (time() - TS > 90 || time() - T0 > 240) break;
		const how = fetch_to(t[0], t[1], tmp, 25);
		if (how) {
			list = parse_front(tmp);
			if (length(list)) {
				ok_t = t;
				log(sprintf('前置 %s: %d 个节点 (%s，%s，%s)', name, length(list), PARSE_FMT, t[2], how));
				break;
			}
			push(got_fmt, t[2]);
		} else if (FETCH_NET_FAIL) {
			log(sprintf('前置 %s 连不上服务器，不再换格式重试', name));
			break;
		}
		list = null;
	}
	if (!length(list) && length(got_fmt))
		log(sprintf('前置 %s 能下载但认不出节点（试过：%s）', name, join('、', got_fmt)));
	fs.unlink(tmp);
	if (length(list)) {
		list = slice(list, 0, FRONT_N);
		save_cache('front-' + shash(src) + '.json', { src: src, list: list, url: ok_t[0], ua: ok_t[1] });
	} else {
		const c = front_cache(i, src);
		if (c) {
			list = c;
			log(sprintf('前置 %s 下载失败，沿用上次的 %d 个节点', name, length(list)));
		} else
			log(sprintf('前置 %s 下载失败，且没有缓存', name));
	}
	if (length(list)) push(per_front, { name: name, list: list });
}
/* 各前置轮流排、总数不超过 FRONT_TOTAL：生成器只取前 16 个前置节点做测速，保证每个前置订阅都有份 */
for (let k = 0; k < FRONT_N; k++)
	for (let pf in per_front) {
		if (k >= length(pf.list) || length(front_tags) >= FRONT_TOTAL) continue;
		let o = pf.list[k];
		o.tag = uniq_tag(pf.name + ' ' + (o.tag || (o.server + ':' + o.server_port)));
		push(front_outbounds, o);
		push(front_tags, o.tag);
	}
per_front = null;

/* ---------- VPNGate 列表 ---------- */
function parse_ovpn(raw) {
	let r = { proto: null, dev: null, auth_user_pass: false };
	let block = null, bl = [];
	const tags = { ca: 'ca', cert: 'cert', key: 'key', 'tls-crypt': 'tls_crypt', 'tls-auth': 'tls_auth' };
	for (let line in split(raw || '', /\r\n|\r|\n/)) {
		const t = trim(line), tl = lc(t);
		let m = match(tl, /^<(\/?)(ca|cert|key|tls-crypt|tls-auth)>$/);
		if (m) {
			if (m[1] === '') { block = tags[m[2]]; bl = []; }
			else { r[tags[m[2]]] = trim(join('\n', bl)); block = null; }
			continue;
		}
		if (block) { push(bl, replace(line, /\r$/, '')); continue; }
		if (!length(t) || substr(t, 0, 1) === '#' || substr(t, 0, 1) === ';') continue;
		const parts = split(t, /[ \t]+/);
		const dir = lc(parts[0]);
		const args = trim(substr(t, length(parts[0])));
		if (dir === 'remote') {
			if (parts[1] && !r.host) r.host = parts[1];
			if (parts[2] && !r.port) r.port = parts[2];
			if (parts[3] && !r.proto) r.proto = match(lc(parts[3]), /^tcp/) ? 'tcp' : (match(lc(parts[3]), /^udp/) ? 'udp' : null);
		} else if (dir === 'proto') {
			const p = lc(parts[1] || '');
			if (match(p, /^tcp/)) r.proto = 'tcp'; else if (match(p, /^udp/)) r.proto = 'udp';
		} else if (dir === 'port') {
			if (!r.port && parts[1]) r.port = parts[1];
		} else if (dir === 'cipher') r.cipher = args;
		else if (dir === 'data-ciphers') {
			r.data_ciphers = filter(map(split(args, ':'), (x) => trim(x)), (x) => length(x));
			if (!r.cipher && length(r.data_ciphers)) r.cipher = r.data_ciphers[0];
		} else if (dir === 'remote-cert-tls') r.remote_cert_tls = lc(parts[1] || '');
		else if (dir === 'auth') r.auth = args;
		else if (dir === 'comp-lzo') r.comp_lzo = length(args) ? args : 'yes';
		else if (dir === 'dev' || dir === 'dev-type') {
			const d = lc(args);
			if (match(d, /^tun/)) r.dev = 'tun'; else if (match(d, /^tap/)) r.dev = 'tap';
		} else if (dir === 'key-direction') r.key_direction = args;
		else if (dir === 'auth-user-pass') r.auth_user_pass = true;
		else if (dir === 'tun-mtu' || dir === 'link-mtu') { if (!r.mtu && parts[1]) r.mtu = parts[1]; }
		else if (dir === 'ping') r.ping = parts[1];
		else if (dir === 'ping-restart') r.ping_restart = parts[1];
		else if (dir === 'keepalive') { if (parts[1]) r.ping = parts[1]; if (parts[2]) r.ping_restart = parts[2]; }
	}
	return r;
}

function num(v) {
	const n = +v;
	return (type(n) in [ 'int', 'double' ] && n == n) ? n : 0;
}

/* 只保留 TCP、带 CA、非 tap、无需账号密码的配置，解析后立即丢掉 base64 原文 */
function take_server(pool, s, b64) {
	if (!length(b64)) return;
	let raw = null;
	try { raw = b64dec(replace(b64, /[^A-Za-z0-9+\/=]/g, '')); } catch (e) { raw = null; }
	if (!raw) return;
	const p = parse_ovpn(raw);
	if (p.proto !== 'tcp' || p.dev === 'tap' || p.auth_user_pass) return;
	if (!p.ca || index(p.ca, 'BEGIN CERTIFICATE') < 0) return;
	p.host = replace(p.host || s.ip || '', /[^A-Za-z0-9._:\-]/g, '');
	if (!length(p.host)) return;
	const q = (type(s.quality) === 'object') ? s.quality : null;
	push(pool, {
		idx: length(pool),
		ip: '' + (s.ip || ''), cc: uc('' + (s.countryShort || '')), country: '' + (s.countryLong || ''),
		score: num(s.score), ping: num(s.ping), speed: num(s.speed), sessions: (s.numSessions == null || s.numSessions === '') ? 999 : num(s.numSessions),
		uptime: num(s.uptime),
		q: q ? { proxy: !!q.proxy, hosting: !!q.hosting, clean: (q.clean == null || q.clean === '') ? null : num(q.clean), risk: (q.risk == null || q.risk === '') ? null : num(q.risk) } : null,
		p: p
	});
}

function load_vg_json(path, pool) {
	const j = readjson(path);
	const list = (type(j) === 'array') ? j : ((type(j) === 'object' && type(j.servers) === 'array' && !j.error) ? j.servers : null);
	if (!list) return false;
	for (let s in list)
		if (type(s) === 'object') take_server(pool, s, s.configDataBase64);
	return true;
}

/* vpngate.net 官方 CSV：#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,…,OpenVPN_ConfigData_Base64 */
function load_vg_csv(path, pool) {
	const fd = fs.open(path, 'r');
	if (!fd) return false;
	let got = false, line;
	while ((line = fd.read('line')) != null && length(line)) {
		line = trim(line);
		if (!length(line) || substr(line, 0, 1) === '*' || substr(line, 0, 1) === '#') continue;
		const f = split(line, ',');
		if (length(f) < 15) continue;
		take_server(pool, {
			ip: f[1], score: f[2], ping: f[3], speed: f[4], countryLong: f[5], countryShort: f[6],
			numSessions: f[7], uptime: f[8]
		}, f[length(f) - 1]);
		got = true;
	}
	fd.close();
	return got;
}

/* HP_CHAIN_IPQ：本机用 ip-api 给 VPNGate 服务器画像（boat 列表不通、改用 vpngate.net 官方列表时没有纯净度数据）。
 * ip-api 把所有 VPNGate 出口都标成 proxy，区分度主要靠：机房（hosting）、运营商名字是不是云/机房/VPN 公司、是否移动网络。
 * 打分（与 boat 的纯净度大致对齐）：100 起；ip-api 标代理 −15；机房 −50（名字也像机房再 −20）；
 * 名字像机房 −35；VPN 运营方（SoftEther 等）−45；移动网络 −5。结果缓存在 hp-chain/ipq.json（默认 3 天）。
 * 面板「本地双跳订阅：本机纯净度检测」：auto = 只给没有纯净度的服务器补；always = 全部用本机结果；off = 关。 */
const IPQ_MODE = (() => { const v = lc('' + popt('ipq', 'auto')); return (v in [ 'off', '0', 'no' ]) ? 'off' : ((v === 'always') ? 'always' : 'auto'); })();
const IPQ_DAYS = clamp_int(popt('ipq_days', '3'), 1, 30, 3);
const IPQ_MAX = 300;
const IPQ_DC_RE = /cloud|hosting|host|server|data ?cent|datacenter|vps|colo|idc|xserver|sakura|conoha|gmo|amazon|aws|google|microsoft|azure|oracle|ovh|hetzner|digitalocean|linode|akamai|vultr|choopa|contabo|leaseweb|m247|alibaba|aliyun|tencent|huawei cloud|kamatera|hostinger|ionos|scaleway|cdn77|datacamp|zenlayer/i;
const IPQ_VPN_RE = /softether|nobori|vpngate|vpn|proxy|tor exit/i;
function ipq_score(r) {
	const t = ((r.isp || '') + ' ' + (r.org || '') + ' ' + (r.as || ''));
	let c = 100;
	const vpn = !!match(t, IPQ_VPN_RE), dc = !!match(t, IPQ_DC_RE);
	if (r.proxy) c -= 15;
	if (r.hosting) c -= dc ? 70 : 50;
	else if (dc) c -= 35;
	if (vpn) c -= 45;
	if (r.mobile) c -= 5;
	c = (c < 0) ? 0 : ((c > 100) ? 100 : c);
	return { proxy: vpn, hosting: !!r.hosting || dc, clean: c, risk: 100 - c, isp: substr('' + (r.isp || r.org || ''), 0, 40), src: 'ip-api' };
}
function ipq_profile(pool) {
	if (IPQ_MODE === 'off' || !length(pool)) return;
	/* 不拖慢订阅更新：整次更新已经花了 4 分钟以上就不查了，查询本身最多约 1 分钟 */
	if (time() - T0 > 240) { log('本机纯净度检测：这次更新已经用时太长，跳过'); return; }
	const IT0 = time();
	const need = filter(pool, (x) => length(x.ip) && match(x.ip, /^[0-9.]+$/) && (IPQ_MODE === 'always' || !x.q || x.q.clean === null));
	if (!length(need)) return;
	const cpath = CACHE_DIR + '/ipq.json';
	let cache = readjson(cpath);
	if (type(cache) !== 'object') cache = {};
	const now = time(), ttl = IPQ_DAYS * 86400;
	let ask = [], seen = {};
	/* 先查所选国家、运行久、速度快的（查询次数有限：每次最多 3 批 × 100 个） */
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pri = sort([ ...need ], (a, b) => ((length(CC_LIST) ? (ccs[b.cc] ? 1 : 0) - (ccs[a.cc] ? 1 : 0) : 0)) || (b.uptime - a.uptime) || (b.speed - a.speed));
	for (let x in pri) {
		const c = cache[x.ip];
		if ((type(c) === 'array' && now - c[0] < ttl) || seen[x.ip]) continue;
		seen[x.ip] = 1;
		if (length(ask) < IPQ_MAX) push(ask, x.ip);
	}
	let asked = 0, got = 0;
	const FIELDS = 'status,query,countryCode,isp,org,as,mobile,proxy,hosting';
	const put = (r) => {
		if (type(r) !== 'object' || r.status !== 'success' || !length(r.query)) return;
		cache[r.query] = [ now, !!r.proxy, !!r.hosting, !!r.mobile, substr('' + (r.isp || ''), 0, 40), substr('' + (r.org || ''), 0, 40), substr('' + (r.as || ''), 0, 60) ];
		got++;
	};
	const body = TMP_DIR + '/ipq.req', out = TMP_DIR + '/ipq.res';
	let batch_ok = true;
	for (let i = 0; i < length(ask); i += 100) {
		if (time() - IT0 > 45) break;
		const part = slice(ask, i, i + 100);
		fs.writefile(body, sprintf('%J', part));
		asked += length(part);
		if (post_to('http://ip-api.com/batch?fields=' + FIELDS, body, out, 20)) {
			const res = readjson(out);
			if (type(res) === 'array') for (let r in res) put(r);
			else batch_ok = false;
		} else batch_ok = false;
		if (!batch_ok) break;
	}
	/* 批量接口不通时退回单个查询（最多 30 个，ip-api 免费版每分钟 45 次） */
	if (!batch_ok) {
		let n = 0, miss = 0;
		for (let ip in ask) {
			if (n >= 30 || miss >= 3 || time() - IT0 > 60) break;
			if (type(cache[ip]) === 'array' && now - cache[ip][0] < ttl) continue;
			n++;
			const g0 = got;
			if (fetch_to('http://ip-api.com/json/' + ip + '?fields=' + FIELDS, UA_BROWSER, out, 10)) put(readjson(out));
			miss = (got > g0) ? 0 : miss + 1;
		}
	}
	fs.unlink(body);
	fs.unlink(out);
	let used = 0, hit = 0;
	for (let x in need) {
		const c = cache[x.ip];
		if (type(c) !== 'array') continue;
		x.q = ipq_score({ proxy: c[1], hosting: c[2], mobile: c[3], isp: c[4], org: c[5], as: c[6] });
		used++;
	}
	hit = used - got;
	if (got) {
		/* 只留 30 天内、最多 3000 条，免得缓存越写越大 */
		let ks = filter(keys(cache), (k) => type(cache[k]) === 'array' && now - cache[k][0] < 30 * 86400);
		if (length(ks) > 3000) ks = slice(sort(ks, (a, b) => cache[b][0] - cache[a][0]), 0, 3000);
		let nc = {};
		for (let k in ks) nc[k] = cache[k];
		save_cache('ipq.json', nc);
	}
	log(sprintf('本机纯净度检测（ip-api，%s）：%d 个服务器有了纯净度（新查 %d、缓存 %d）%s', (IPQ_MODE === 'always') ? '全部重测' : '只补缺的',
		used, got, (hit > 0) ? hit : 0, (asked && !got) ? '；ip-api 没有回应，这次没有纯净度的服务器按其它指标排' : ''));
}

function clean_v(x, fb) {
	return (x.q && x.q.clean !== null) ? x.q.clean : fb;
}
function is_mail(x) {
	return MAIL_PORTS['' + (x.p.port || '')] ? 1 : 0;
}
function sort_nodes(list, mode, fb) {
	const ping_v = (x) => x.ping > 0 ? x.ping : 99999;
	const keys = {
		speed: [ (a, b) => b.speed - a.speed, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ],
		ping: [ (a, b) => ping_v(a) - ping_v(b), (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => b.score - a.score ],
		score: [ (a, b) => b.score - a.score, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.speed - a.speed ],
		clean: [ (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => is_mail(a) - is_mail(b), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ]
	}[mode] || [];
	return sort([ ...list ], (a, b) => {
		for (let f in keys) {
			const d = f(a, b);
			if (d) return d < 0 ? -1 : 1;
		}
		return 0;
	});
}

function select_nodes(pool) {
	let out = [], seen_ip = {}, seen_ep = {};
	const strict = (s) => {
		if (!CLEAN) return true;
		return !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50);
	};
	const append = (target, list, limit) => {
		for (let s in list) {
			if (length(target) >= limit) break;
			const ep = s.p.host + ':' + (s.p.port || '1194');
			if ((length(s.ip) && seen_ip[s.ip]) || seen_ep[ep]) continue;
			if (length(s.ip)) seen_ip[s.ip] = 1;
			seen_ep[ep] = 1;
			push(target, s);
		}
	};
	const fill = (target, limit, in_cc, has_cc) => {
		append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 50 && s.uptime >= 1800000 &&
			s.speed >= (MIN_SPEED > 10 ? MIN_SPEED : 10) * 1000000 && s.ping > 0 && s.ping <= 150), SORT, -1), limit);
		if (length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 80 &&
				(MIN_SPEED <= 0 || s.speed >= MIN_SPEED * 1000000)), SORT, -1), limit);
		if (has_cc && length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && !(s.q && s.q.clean !== null && s.q.clean < 30)), SORT, 40), limit);
	};
	if (length(CC_LIST) > 1) {
		const per = int((N + length(CC_LIST) - 1) / length(CC_LIST)) || 1;
		let lists = [];
		for (let c in CC_LIST) {
			let l = [];
			fill(l, per, (s) => s.cc === c, true);
			push(lists, l);
		}
		/* 按国家轮流取：JP, KR, JP, KR … */
		for (let k = 0; k < per && length(out) < N; k++)
			for (let l in lists)
				if (k < length(l) && length(out) < N) push(out, l[k]);
	} else {
		const ccs = {};
		for (let c in CC_LIST) ccs[c] = 1;
		fill(out, N, (s) => !length(CC_LIST) || ccs[s.cc], length(CC_LIST) > 0);
	}
	/* 所选国家凑不够时，用全球纯净节点、再用任意 TCP 节点补位（与 fusion worker 相同） */
	if (length(out) < N)
		append(out, sort_nodes(filter(pool, (s) => !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)), 'clean', -1), N);
	if (length(out) < N)
		append(out, sort_nodes(pool, 'clean', 50), N);
	return out;
}

/* 榜单模式：和 boat 网页一样，按单一指标排序（同分保持列表原顺序），只按国家/纯净开关过滤；
 * OpenVPN UDP 节点没法套 CF 前置（前置只转 TCP），在 take_server 里已经去掉 */
/* 稳定榜：运行时长（封顶 30 天）45% + 纯净度 35% + 速度（封顶 500Mbps）20%，在线人数超过 150 的按比例扣分。
 * VPNGate 的 uptime 是这台服务器这次连续运行了多久（毫秒），是“会不会突然下线”最直接的指标。 */
function stable_score(x) {
	const up = x.uptime / 86400000, sp = x.speed / 1000000, cl = clean_v(x, 50);
	let v = 45 * (up > 30 ? 1 : up / 30) + 35 * (cl / 100) + 20 * (sp > 500 ? 1 : sp / 500);
	if (x.sessions > 150 && x.sessions < 999) v -= (x.sessions - 150) / 20;
	return v;
}
function stable_list(pool) {
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pass = (x, up) => (!length(CC_LIST) || ccs[x.cc]) &&
		(!CLEAN || !!(x.q && !x.q.proxy && !x.q.hosting && x.q.clean !== null && x.q.clean >= 50)) &&
		x.uptime >= up * 86400000 && x.speed >= 20000000 && clean_v(x, 50) >= MIN_CLEAN;
	let l = filter(pool, (x) => pass(x, MIN_UP_DAYS));
	/* 满足天数的不够 n 个时放宽到 1 天，再不够就不限天数（仍按综合分排） */
	if (length(l) < N) l = filter(pool, (x) => pass(x, MIN_UP_DAYS > 1 ? 1 : 0));
	if (length(l) < N) l = filter(pool, (x) => pass(x, 0));
	for (let x in l) x.st = stable_score(x);
	l = sort(l, (a, b) => (b.st - a.st) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {}, net = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		const m = match(x.ip || '', /^([0-9]+\.[0-9]+\.[0-9]+)\./);
		const n24 = m ? m[1] : x.ip;
		if (length(n24) && (net[n24] || 0) >= PER24) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		if (length(n24)) net[n24] = (net[n24] || 0) + 1;
		push(out, x);
	}
	return out;
}

function rank_list(pool, key) {
	if (key === 'stable')
		return stable_list(pool);
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	let l = filter(pool, (s) => (!length(CC_LIST) || ccs[s.cc]) &&
		(!CLEAN || !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)));
	const v = (x) => (key === 'clean') ? clean_v(x, 0) : ((key === 'ping') ? (x.ping > 0 ? -x.ping : -99999) : (+x[key] || 0));
	l = sort(l, (a, b) => (v(b) - v(a)) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		push(out, x);
	}
	return out;
}

function pem_lines(v) {
	if (!v) return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => replace(trim(l), /[[:cntrl:]]/g, '')), (l) => length(l));
}
function flag(cc) {
	if (!match(cc || '', /^[A-Z][A-Z]$/)) return '🌐';
	return chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 0) - 65) + chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 1) - 65);
}

function build_endpoint(s, ranks) {
	const p = s.p;
	const port = int(match('' + (p.port || ''), /[0-9]+/)?.[0] || 0);
	if (port < 1 || port > 65535) return null;
	const ca = pem_lines(p.ca);
	if (!length(ca)) return null;
	const fallback = substr(trim(p.cipher || ''), 0, 40) || 'AES-128-CBC';
	let ciphers = [], seen = {};
	for (let c in [ ...(p.data_ciphers || []), fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
		c = substr(trim(c), 0, 40);
		if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
	}
	let tls = { certificate: ca, certificate_profile: 'legacy', remote_certificate_tls: (p.remote_cert_tls === 'server') ? 'server' : 'none' };
	const cert = pem_lines(p.cert), key = pem_lines(p.key), tc = pem_lines(p.tls_crypt), ta = pem_lines(p.tls_auth);
	if (length(cert)) tls.client_certificate = cert;
	if (length(key)) tls.client_key = key;
	if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
	else if (length(ta)) {
		tls.control_wrap = { type: 'tls_auth', key: ta };
		const kd = lc(trim(p.key_direction || ''));
		if (kd === '0' || kd === 'server') tls.control_wrap.direction = 'server';
		else if (kd === '1' || kd === 'client') tls.control_wrap.direction = 'client';
	}
	const cs = clean_v(s, null);
	const place = COUNTRY_CN[s.cc] || s.country || s.cc || '未知';
	const kind = (cs !== null && cs >= 50 && s.q && !s.q.proxy && !s.q.hosting) ? '纯净住宅' : 'VPNGate';
	const ctag = (cs === null) ? '纯净未知' : sprintf('纯净%d', int(cs));
	const name = uniq_tag(length(ranks) ?
		sprintf('%s %s %s-%s [%s]', join(' ', ranks), flag(s.cc), place, kind, ctag) :
		sprintf('%s %s-%s [%s]', flag(s.cc), place, kind, ctag));
	let ep = {
		type: 'openvpn-client', tag: name, mode: 'tls', network: 'tcp',
		server: p.host, server_port: port, detour: GROUP_CF,
		on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
		data_ciphers: ciphers, data_ciphers_fallback: fallback,
		auth: substr(trim(p.auth || ''), 0, 24) || 'SHA1',
		tls: tls
	};
	if (p.comp_lzo) {
		const c = lc(substr(trim(p.comp_lzo), 0, 16));
		ep.compression_lzo = (c in [ 'none', 'no', 'yes', 'adaptive', 'asym', 'disabled', 'off' ]) ? c : 'yes';
	}
	const mtu = int(p.mtu || 0), ping = int(p.ping || 0), pr = int(p.ping_restart || 0);
	if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
	if (ping > 0 && ping <= 3600) ep.ping_interval = ping + 's';
	if (pr > 0 && pr <= 86400) ep.ping_restart = pr + 's';
	return ep;
}

let endpoints = [];
{
	let pool = [], src = null;
	const tmp = TMP_DIR + '/vg.dat';
	if (length(VG_BASE) && fetch_to(VG_BASE + '/api/servers', UA_BROWSER, tmp, 45) && load_vg_json(tmp, pool) && length(pool))
		src = 'worker';
	if (!src) {
		pool = [];
		if (fetch_to(VG_CSV, UA_BROWSER, tmp, 60) && load_vg_csv(tmp, pool) && length(pool))
			src = 'vpngate.net';
	}
	fs.unlink(tmp);
	if (src) {
		log(sprintf('VPNGate 列表来自 %s：可用 TCP 配置 %d 个', src, length(pool)));
		try { ipq_profile(pool); } catch (e) { log('本机纯净度检测出错，跳过：' + e); }
		/* HP_CHAIN_MAXRISK：最高风险值（没有纯净度数据的 vpngate.net 列表不过滤） */
		if (MAX_RISK >= 0) {
			const risk = (x) => !x.q ? null : ((x.q.risk !== null) ? x.q.risk : ((x.q.clean !== null) ? 100 - x.q.clean : null));
			const kept = filter(pool, (x) => risk(x) === null || risk(x) <= MAX_RISK);
			if (length(kept)) {
				log(sprintf('最高风险 %d：留下 %d 个（去掉 %d 个）', MAX_RISK, length(kept), length(pool) - length(kept)));
				pool = kept;
				for (let i = 0; i < length(pool); i++) pool[i].idx = i;
			} else
				log(sprintf('最高风险 %d：一个都不剩，忽略这个条件', MAX_RISK));
		}
		if (SMART) {
			for (let s in select_nodes(pool)) {
				const ep = build_endpoint(s, null);
				if (ep) push(endpoints, ep);
			}
		} else {
			/* 两份（或多份）榜单合并：同一台服务器只建一个端点，名字里列出它在各榜的名次 */
			const icon = { clean: '🧼', speed: '⚡', ping: '📶', score: '🏆', stable: '🛡', uptime: '⏱' };
			let order = [], ranks = {};
			for (let k in LISTS) {
				let r = 1;
				for (let x in rank_list(pool, k)) {
					if (!ranks[x.idx]) { ranks[x.idx] = []; push(order, x); }
					push(ranks[x.idx], sprintf('%s%s#%d', icon[k], RANK_KEYS[k], r++));
				}
			}
			for (let x in order) {
				const ep = build_endpoint(x, ranks[x.idx]);
				if (ep) push(endpoints, ep);
			}
			log(sprintf('榜单 %s：每份前 %d 名，合并去重后 %d 个落地', join('+', LISTS), N, length(endpoints)));
		}
		pool = null;
		if (length(endpoints)) save_cache('vg.json', { key: sprintf('%J', [ LISTS, CC_LIST, N, CLEAN, MIN_SPEED, SORT, MIN_UP_DAYS, PER24, MIN_CLEAN ]), list: endpoints });
	}
	if (!length(endpoints)) {
		const c = readjson(CACHE_DIR + '/vg.json');
		if (type(c) === 'object' && length(c.list)) {
			endpoints = c.list;
			for (let e in endpoints) used[e.tag] = 1;
			log(sprintf('VPNGate 列表下载失败，沿用上次的 %d 个落地节点', length(endpoints)));
		} else
			log('VPNGate 列表下载失败，且没有缓存（boat worker 和 vpngate.net 在国内都要走代理：请确认 HomeProxy 正在运行、主节点可用，再点更新）');
	}
}

if (!length(endpoints) && !length(front_outbounds)) {
	log('前置和落地全部失败，不输出订阅（HomeProxy 会保留现有节点）');
	exit(1);
}

let ep_tags = map(endpoints, (e) => e.tag);
let outbounds = [ ...front_outbounds ];
if (length(front_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_CF, outbounds: front_tags, url: 'https://cp.cloudflare.com/generate_204', interval: '30m', idle_timeout: '60m', tolerance: 80 });
else
	for (let e in endpoints) delete e.detour;
if (length(ep_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_VG, outbounds: ep_tags, url: 'https://www.google.com/generate_204', interval: '30m', idle_timeout: '60m', tolerance: 150 });
push(outbounds, { type: 'selector', tag: 'PROXY', outbounds: filter([ length(ep_tags) ? GROUP_VG : null, length(front_tags) ? GROUP_CF : null ], (x) => x) });
push(outbounds, { type: 'direct', tag: 'direct' });

const s = sprintf('%J', { outbounds: outbounds, endpoints: endpoints });
fs.writefile(OUT + '.tmp', s);
fs.rename(OUT + '.tmp', OUT);
log(sprintf('已生成：前置 %d 个，落地 %d 个 → %s', length(front_tags), length(ep_tags), OUT));
exit(0);
__HP_CHAIN_SUB__
  cat > "$WORK/chain-local-helper.txt" <<'__HP_CHAIN_LOCAL__'
/* HP_CHAIN_LOCAL start: 订阅地址 http://127.0.0.1/hp-chain?... 不走网络，由路由器本地生成双跳订阅 */
function hp_chain_is_local(url) {
	return match(url || '', /^https?:\/\/(127\.0\.0\.1|localhost)(:[0-9]+)?\/hp-chain\/?(\?.*)?$/) ? true : false;
}

function hp_chain_local(url) {
	const m = match(url, /^https?:\/\/[^\/]+\/hp-chain\/?(\?(.*))?$/);
	const query = (m && m[2]) ? m[2] : '';
	const out = `${RUN_DIR}/hp-chain-${md5(url)}.json`;
	log('Building local chain subscription (CF front + VPNGate OpenVPN) on this router...');
	const r = executeCommand(`ucode -S ${shellQuote(HP_DIR + '/scripts/hp_chain_sub.uc')} ${shellQuote(query)} ${shellQuote(out)}`);
	for (let line in split(trim((r && r.stderr) || ''), '\n'))
		if (length(trim(line))) log(trim(line));
	if (!r || r.exitcode !== 0) {
		system(`rm -f ${shellQuote(out)}`);
		return { content: null, error: sprintf('local chain generator failed (exit %s)', r ? r.exitcode : '?') };
	}
	const fd = open(out, 'r');
	if (!fd)
		return { content: null, error: 'local chain output missing' };
	const content = trim(fd.read('all') || '');
	fd.close();
	system(`rm -f ${shellQuote(out)}`);
	return length(content) ? { content, error: null } : { content: null, error: 'local chain output empty' };
}
/* HP_CHAIN_LOCAL end */
__HP_CHAIN_LOCAL__
  printf '\tif (hp_chain_is_local(url)) return hp_chain_local(url);\n' > "$WORK/chain-local-dispatch.txt"
  if grep -Fq 'HP_CHAIN_LOCAL start' "$WORK/update_subscriptions.uc"; then
    hp_sync_block "$WORK/update_subscriptions.uc" 'HP_CHAIN_LOCAL start' 'HP_CHAIN_LOCAL end' "$WORK/chain-local-helper.txt" || fail '本地双跳订阅：旧版代码块升级失败'
  else
    insert_before_file "$WORK/update_subscriptions.uc" 'function fetch_subscription(url, ua) {' "$WORK/chain-local-helper.txt" || fail '本地双跳订阅：插入锚点不匹配'
  fi
  if ! grep -Fq 'if (hp_chain_is_local(url)) return hp_chain_local(url);' "$WORK/update_subscriptions.uc"; then
    insert_after_file "$WORK/update_subscriptions.uc" 'function fetch_subscription(url, ua) {' "$WORK/chain-local-dispatch.txt" || fail '本地双跳订阅：分派入口插入失败'
  fi
  grep -Fq 'HP_CHAIN_LOCAL end' "$WORK/update_subscriptions.uc" || fail '本地双跳订阅：更新器校验失败'
  grep -Fq 'HP_CHAIN_SUB_V1' "$WORK/hp_chain_sub.uc" || fail '本地双跳订阅：生成脚本写入失败'
  if command -v ucode >/dev/null 2>&1; then
    ucode -c -o "$WORK/hp_chain_sub.ucb" "$WORK/hp_chain_sub.uc" >"$WORK/hp-chain-preflight.log" 2>&1 || { cat "$WORK/hp-chain-preflight.log" >&2; fail '本地双跳订阅：生成脚本 ucode 编译预检失败'; }
    rm -f "$WORK/hp_chain_sub.ucb" "$WORK/hp-chain-preflight.log"
  fi

  # Sanity checks on staged files before the main installer commits them.
  grep -Fq 'export function wGETResult(' "$WORK/homeproxy.uc" || fail 'wGETResult 未进入 homeproxy.uc'
  grep -Fq 'function fetch_subscription(url, ua)' "$WORK/update_subscriptions.uc" || fail '订阅拉取函数未进入更新器'
  grep -Fq 'HP_SUB_FETCH_PROXY_V1' "$WORK/update_subscriptions.uc" || fail '订阅拉取未经主代理组（标记缺失）'
  ! grep -Fq 'hp-netq-public' "$WORK/update_subscriptions.uc" || fail '订阅更新器仍残留公共隧道依赖'
  grep -Fq 'hp_core_key(config)' "$WORK/update_subscriptions.uc" || fail 'HPDEDUP 端点指纹未进入更新器'
  grep -Fq 'modified > 0' "$WORK/update_subscriptions.uc" || fail '参数变化检测/按变化重启未进入更新器'
  if command -v ucode >/dev/null 2>&1; then
    # Compile the updater with the staged WORK directory first in the module search
    # path. Its named import from "homeproxy" makes ucode parse/resolve the staged
    # helper as a module. Do not use -c,module: this target's ucode CLI does not
    # support that compile flag and parses export statements as ordinary script.
    if ! ucode -L "$WORK" -c -o "$WORK/update_subscriptions.ucb" "$WORK/update_subscriptions.uc" >"$WORK/ucode-preflight.log" 2>&1; then
      cat "$WORK/ucode-preflight.log" >&2
      fail '订阅更新器或其 homeproxy 模块依赖 ucode 编译预检失败；未提交原版文件'
    fi
    rm -f "$WORK/update_subscriptions.ucb" "$WORK/ucode-preflight.log"
  fi
  for shfile in update_subscription_one.sh subscription_update_worker.sh start_subscription_update.sh subscription_update_status.sh update_subscription_schedule.sh hp_deferred_restart.sh; do
    sh -n "$WORK/$shfile" || fail "$shfile shell 语法预检失败；未提交原版文件"
  done
}
# Clash API / current-node maintenance. This lives in the same UI-layer installer so
# there is only one maintenance script to install, persist, run and roll back.
hp_clash_api_report() {
  CORE_BIN=/usr/bin/hiddify-core
  RUN_DIR=/var/run/homeproxy
  CFG="$RUN_DIR/hiddify-core-c.json"
  [ -s "$CFG" ] || CFG="$RUN_DIR/hiddify-c.json"

  echo '========== Hiddify-Core / Clash API =========='
  if [ -x "$CORE_BIN" ]; then
    CORE_VERSION=$("$CORE_BIN" version 2>&1 | sed -n '1p' || true)
    CORE_TAGS=$("$CORE_BIN" version 2>&1 | sed -n '/^Tags:/p' | head -n 1 || true)
    echo "$CORE_VERSION"
    if printf '%s\n' "$CORE_TAGS" | grep -q 'with_clash_api'; then
      echo 'Clash API 编译特性：[正常]'
    else
      echo 'Clash API 编译特性：[缺失]'
    fi
  else
    echo 'hiddify-core：[未安装或不可执行]'
  fi

  API_BIND=''
  if [ -s "$CFG" ] && command -v jsonfilter >/dev/null 2>&1; then
    API_BIND=$(jsonfilter -i "$CFG" -e '@.experimental.clash_api.external_controller' 2>/dev/null | head -n 1 || true)
  fi
  if [ -z "$API_BIND" ]; then
    DASH_PORT=$(uci -q get homeproxy.config.dashboard_port 2>/dev/null || true)
    case "$DASH_PORT" in ''|*[!0-9]*) DASH_PORT=9096 ;; esac
    API_BIND="127.0.0.1:$((DASH_PORT + 1)) (按 UCI 推算；运行配置未读到 external_controller)"
    API_PORT=$((DASH_PORT + 1))
  else
    API_PORT=${API_BIND##*:}
  fi
  echo "运行配置：$CFG"
  echo "Clash API：$API_BIND"

  if ! printf '%s' "$API_PORT" | grep -Eq '^[0-9]{1,5}$' || [ "$API_PORT" -lt 1 ] || [ "$API_PORT" -gt 65535 ]; then
    echo 'API 端口：[无法识别]'
  else
    if netstat -ln 2>/dev/null | grep -E "127\.0\.0\.1:${API_PORT}[[:space:]]" >/dev/null 2>&1; then
      echo "API 监听：127.0.0.1:$API_PORT [正常]"
    elif netstat -ln 2>/dev/null | grep -E ":${API_PORT}[[:space:]]" >/dev/null 2>&1; then
      echo "API 监听：端口 $API_PORT [有监听]"
    else
      echo "API 监听：端口 $API_PORT [未检测到]"
    fi

    API_SECRET=$(uci -q get homeproxy.config.dashboard_secret 2>/dev/null || true)
    API_TMP="/tmp/homeproxy-clash-main-$$.json"
    API_FAST_TMP="/tmp/homeproxy-clash-fast-$$.json"
    API_URL="http://127.0.0.1:$API_PORT/proxies/main-out"
    rm -f "$API_TMP" "$API_FAST_TMP"
    # Reproduce the exact one-second subprocess limit used by the installed RPC.
    if command -v timeout >/dev/null 2>&1; then
      if [ -n "$API_SECRET" ]; then
        if timeout 1 wget -q -O "$API_FAST_TMP" --header="Authorization: Bearer $API_SECRET" "$API_URL" >/dev/null 2>&1; then API_FAST_RC=0; else API_FAST_RC=$?; fi
      else
        if timeout 1 wget -q -O "$API_FAST_TMP" "$API_URL" >/dev/null 2>&1; then API_FAST_RC=0; else API_FAST_RC=$?; fi
      fi
      if [ "$API_FAST_RC" -eq 0 ] && [ -s "$API_FAST_TMP" ]; then
        echo "RPC 原 1 秒请求模拟：成功 ($(wc -c < "$API_FAST_TMP" | tr -d ' ') bytes)"
      else
        echo "RPC 原 1 秒请求模拟：失败/超时（返回码 $API_FAST_RC）"
      fi
    else
      echo 'RPC 原 1 秒请求模拟：系统没有 timeout 命令，未测试'
    fi
    if [ -n "$API_SECRET" ]; then
      if /usr/bin/wget -T 4 -qO "$API_TMP" --header="Authorization: Bearer $API_SECRET" "$API_URL" >/dev/null 2>&1; then API_RC=0; else API_RC=$?; fi
    else
      if /usr/bin/wget -T 4 -qO "$API_TMP" "$API_URL" >/dev/null 2>&1; then API_RC=0; else API_RC=$?; fi
    fi
    if [ "$API_RC" -eq 0 ] && [ -s "$API_TMP" ]; then
      echo "API /proxies/main-out：可访问 ($(wc -c < "$API_TMP" | tr -d ' ') bytes)"
      if command -v jsonfilter >/dev/null 2>&1; then
        API_NOW=$(jsonfilter -i "$API_TMP" -e '@.now' 2>/dev/null | head -n 1 || true)
        [ -n "$API_NOW" ] && echo "main-out 当前选中：$API_NOW" || echo 'main-out.now：为空或尚未产生当前选中节点'
      fi
    else
      echo "API /proxies/main-out：[请求失败，wget 返回码 $API_RC]"
    fi
    rm -f "$API_TMP" "$API_FAST_TMP"
  fi

  if CURRENT_NODE=$(ubus call luci.homeproxy current_node_get '{}' 2>&1); then
    if command -v jsonfilter >/dev/null 2>&1; then
      # jsonfilter -s expects the JSON string as its next argument; do not pipe
      # stdin into a bare -s (that silently makes every parsed field appear empty).
      CURRENT_NODE_TMP="/tmp/homeproxy-current-node-$$.json"
      if printf '%s\n' "$CURRENT_NODE" > "$CURRENT_NODE_TMP"; then
        CURRENT_ERROR=$(jsonfilter -i "$CURRENT_NODE_TMP" -e '@.error' 2>/dev/null | head -n 1 || true)
        CURRENT_LABEL=$(jsonfilter -i "$CURRENT_NODE_TMP" -e '@.active.label' 2>/dev/null | head -n 1 || true)
        CURRENT_DELAY=$(jsonfilter -i "$CURRENT_NODE_TMP" -e '@.delay' 2>/dev/null | head -n 1 || true)
        CURRENT_MODE=$(jsonfilter -i "$CURRENT_NODE_TMP" -e '@.mode' 2>/dev/null | head -n 1 || true)
        rm -f "$CURRENT_NODE_TMP"
        echo "Ubus current_node_get：mode=${CURRENT_MODE:-未知}，active=${CURRENT_LABEL:-无}，delay=${CURRENT_DELAY:-无}，error=${CURRENT_ERROR:-无}"
      else
        rm -f "$CURRENT_NODE_TMP"
        echo 'Ubus current_node_get：[无法写入临时 JSON 文件]'
        printf '%s\n' "$CURRENT_NODE"
      fi
    else
      printf 'Ubus current_node_get：%s\n' "$CURRENT_NODE"
    fi
  else
    echo "Ubus current_node_get：[调用失败] $CURRENT_NODE"
  fi
}

hp_clash_api_repair() {
  [ -s "$RPC" ] || fail "找不到 HomeProxy RPC 文件：$RPC"
  grep -Fq 'function clashApiGet(port, secret, path)' "$RPC" || fail '当前 RPC 文件没有识别到 hiddify-core Clash API 适配函数；为避免误改，停止自动修复。'
  mkdir -p "$WORK" "$BASE"
  cleanup_old_backups

  RPC_API_OLD='timeout 1 wget -q -O - %s %s 2>"/dev/null"'
  if command -v timeout >/dev/null 2>&1; then
    RPC_API_NEW='timeout 3 wget -q -O - %s %s 2>"/dev/null"'
  else
    # Some compact BusyBox builds omit the timeout applet; use wget's own timeout.
    RPC_API_NEW='wget -q -O - --timeout=3 %s %s 2>"/dev/null"'
  fi
  if grep -Fq "$RPC_API_OLD" "$RPC"; then
    FIX_BACKUP="$WORK/luci.homeproxy.pre-fix.$$"
    cp -p "$RPC" "$FIX_BACKUP" || fail 'Clash API 修复前备份失败，未修改 RPC。'
    replace_once "$RPC" "$RPC_API_OLD" "$RPC_API_NEW" || fail 'Clash API 请求超时参数替换失败；原 RPC 文件未提交。'
    if command -v ucode >/dev/null 2>&1; then
      if ! ucode -c -o "$WORK/luci.homeproxy.ucb" "$RPC" >"$WORK/rpc-preflight.log" 2>&1; then
        cp -p "$FIX_BACKUP" "$RPC"
        cat "$WORK/rpc-preflight.log" >&2
        fail 'RPC ucode 语法预检失败，已恢复修复前文件。'
      fi
      rm -f "$WORK/luci.homeproxy.ucb" "$WORK/rpc-preflight.log"
    fi
    rm -f "$FIX_BACKUP"
    say '已将 Clash API 请求等待上限从 1 秒调整为 3 秒（原始文件基线已在 feature-original/luci.homeproxy）。'
  elif grep -Fq "$RPC_API_NEW" "$RPC"; then
    say 'Clash API 请求等待上限已经是 3 秒，无需重复修改。'
  else
    fail '没有找到预期的 Clash API 请求超时语句（timeout 1 wget）；未修改 RPC。请先检查本机 HomeProxy 版本。'
  fi

  rm -f /var/run/homeproxy/current_node.json
  if [ -x /etc/init.d/rpcd ]; then
    /etc/init.d/rpcd restart >/dev/null 2>&1 || say '警告：rpcd 重载失败，请手动执行 /etc/init.d/rpcd restart'
  else
    say '警告：找不到 rpcd init 脚本，无法自动重载后端。'
  fi
  sleep 1
  rm -f /var/run/homeproxy/current_node.json
  say '修复后检测结果：'
  hp_clash_api_report
  # Keep this single-file maintainer as the persistent boot/UI-layer copy too.
  if [ -f "$0" ] && [ "$0" != "$PERSIST" ]; then
    mkdir -p "$(dirname "$PERSIST")"
    cp -p "$0" "$PERSIST" 2>/dev/null || true
    chmod 0755 "$PERSIST" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}

# HP_SESSION_REGRANT：路由器开了“永久在线”（rpcd 会话保存在闪存、重启后恢复），会话里的权限是登录那一刻定下的。
# 之后新加的 exec 白名单（网络检测脚本、订阅更新脚本）不会进旧会话 → 页面 fs.exec 被拒、显示“读取状态失败”。
# 这里把 HomeProxy 相关 ACL 里的 file 权限补进 root 的现有会话（ubus session grant，内存里生效，rpcd 停止时随会话一起保存）。
hp_session_regrant() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v ubus >/dev/null 2>&1 && command -v ucode >/dev/null 2>&1 || return 0
  set -- /usr/share/rpcd/acl.d/luci-app-homeproxy*.json
  [ -e "$1" ] || return 0
  rg_uc="/tmp/hp-regrant.$$.uc"
  cat > "$rg_uc" <<'__HP_REGRANT_UC__'
import { readfile } from 'fs';
let o = [], seen = {};
for (let f in ARGV) {
	let j = null;
	try { j = json(readfile(f) || '{}'); } catch (e) { j = null; }
	if (type(j) !== 'object') continue;
	for (let g in j) for (let m in [ 'read', 'write' ]) {
		const fl = (type(j[g]) === 'object' && type(j[g][m]) === 'object') ? j[g][m].file : null;
		if (type(fl) !== 'object') continue;
		for (let p in fl) for (let fn in (type(fl[p]) === 'array' ? fl[p] : [])) {
			if (seen[p + '\t' + fn]) continue;
			seen[p + '\t' + fn] = true;
			push(o, [ p, fn ]);
		}
	}
}
print(sprintf('%J', o));
__HP_REGRANT_UC__
  rg_objs=$(ucode "$rg_uc" "$@" 2>/dev/null) || rg_objs=''
  rm -f "$rg_uc"
  case "$rg_objs" in ''|'[ ]'|'[]') return 0 ;; esac
  ubus -t 10 wait_for session >/dev/null 2>&1 || return 0
  rg_n=0
  for rg_sid in $(ubus call session list 2>/dev/null | sed -n 's/.*"ubus_rpc_session": *"\([0-9a-f]\{32\}\)".*/\1/p'); do
    rg_u=$(ubus call session get "{\"ubus_rpc_session\":\"$rg_sid\",\"keys\":[\"username\"]}" 2>/dev/null | sed -n 's/.*"username": *"\([^"]*\)".*/\1/p')
    [ "$rg_u" = root ] || continue
    ubus call session grant "{\"ubus_rpc_session\":\"$rg_sid\",\"scope\":\"file\",\"objects\":$rg_objs}" >/dev/null 2>&1 && rg_n=$((rg_n + 1))
  done
  [ "$rg_n" -gt 0 ] && say "已把 HomeProxy 的脚本执行权限补进 $rg_n 个已登录会话（不用重新登录）"
  return 0
}


# HP_DEDUPE_V1：规则组去重合并。真机出现多条「油管视频」全是保持主节点：
# 同一内置 source / 同一自定义服务名只保留一条，保留信息最全的那条
# （已开启、有自选节点池、有规则集 URL 优先），其余条目的列表/开关并入
# 保留条后删除。用户自选池不丢，显式关闭不被重复条目冲掉（任一开启才开）。
hp_dedupe_app_rules() {
  _hp_plan=$(uci -q show homeproxy 2>/dev/null | awk '
    function unq(v) { gsub(/^\047|\047$/, "", v); return v }
    {
      line=$0
      if (line !~ /^homeproxy\./) next
      rest=substr(line, 11)
      eq=index(rest, "="); if (!eq) next
      lhs=substr(rest, 1, eq-1); val=unq(substr(rest, eq+1))
      dot=index(lhs, ".")
      if (!dot) { if (val=="app_rule") { n++; sec[n]=lhs; isrule[lhs]=1 } next }
      sname=substr(lhs, 1, dot-1); opt=substr(lhs, dot+1)
      if (opt=="source") source[sname]=val
      else if (opt=="custom_service_name") custom[sname]=val
      else if (opt=="enabled") enabled[sname]=val
      else if (opt=="node") node[sname]=val
      else if (opt=="hp_rs_url" || opt=="custom_url" || opt=="urltest_nodes" || opt=="balancer_nodes" || opt=="fallback_nodes") lists[sname]++
    }
    END {
      for (i=1;i<=n;i++) {
        sname=sec[i]; src=source[sname]
        if (src=="" ) continue
        key=(src=="custom") ? ("custom:" custom[sname]) : ("source:" src)
        if (src=="custom" && custom[sname]=="") continue
        score=(enabled[sname]=="1" ? 100 : 0) + lists[sname]*10
        if (node[sname]!="" && node[sname]!="main" && node[sname]!="main-out") score+=20
        if (sname ~ /^hp_/) score+=5
        if (!(key in keeper) || score>kscore[key]) {
          if (key in keeper) print "DEL " keeper[key] " " sname
          keeper[key]=sname; kscore[key]=score
        } else print "DEL " sname " " keeper[key]
      }
    }')
  [ -n "$_hp_plan" ] || return 0
  printf '%s\n' "$_hp_plan" | while read -r _hp_act _hp_dup _hp_keep; do
    [ "$_hp_act" = DEL ] || continue
    [ -n "$(uci -q get "homeproxy.$_hp_dup" || true)" ] || continue
    [ -n "$(uci -q get "homeproxy.$_hp_keep" || true)" ] || continue
    for _hp_list in hp_rs_url custom_url urltest_nodes balancer_nodes fallback_nodes custom_domain custom_ip; do
      for _hp_id in $(uci -q get "homeproxy.$_hp_dup.$_hp_list" || true); do
        case " $(uci -q get "homeproxy.$_hp_keep.$_hp_list" || true) " in
          *" $_hp_id "*) ;; *) uci -q add_list "homeproxy.$_hp_keep.$_hp_list=$_hp_id" ;;
        esac
      done
    done
    [ "$(uci -q get "homeproxy.$_hp_dup.enabled" || true)" = 1 ] && uci -q set "homeproxy.$_hp_keep.enabled=1"
    [ "$(uci -q get "homeproxy.$_hp_dup.hp_rs_enabled" || true)" = 1 ] && uci -q set "homeproxy.$_hp_keep.hp_rs_enabled=1"
    _hp_kn=$(uci -q get "homeproxy.$_hp_keep.node" || true)
    _hp_dn=$(uci -q get "homeproxy.$_hp_dup.node" || true)
    case "$_hp_kn" in ''|main|main-out)
      case "$_hp_dn" in ''|main|main-out) ;; *) uci -q set "homeproxy.$_hp_keep.node=$_hp_dn" ;; esac ;;
    esac
    for _hp_opt in label custom_mode custom_format; do
      [ -n "$(uci -q get "homeproxy.$_hp_keep.$_hp_opt" || true)" ] || {
        _hp_v=$(uci -q get "homeproxy.$_hp_dup.$_hp_opt" || true)
        [ -z "$_hp_v" ] || uci -q set "homeproxy.$_hp_keep.$_hp_opt=$_hp_v"
      }
    done
    uci -q delete "homeproxy.$_hp_dup"
    say "规则去重：重复条目 $_hp_dup 已合并进 $_hp_keep 后删除（节点池/规则集不丢）"
  done
  _hp_changed=1
}
# HP_DNS_KEEP_V1：安装不得清空 DNS。只在为空时补合理默认公共 DNS，
# 已有选择原样保留；config 单值与 dns 列表两种形态都补。
hp_seed_dns_defaults() {
  if [ -z "$(uci -q get homeproxy.config.dns_server || true)" ]; then
    uci -q set 'homeproxy.config.dns_server=https://dns.google/dns-query'; _hp_changed=1
    say 'DNS 恢复：海外 DNS 为空，已补 Google DoH 默认'
  fi
  if [ -z "$(uci -q get homeproxy.config.china_dns_server || true)" ]; then
    uci -q set 'homeproxy.config.china_dns_server=223.5.5.5'; _hp_changed=1
    say 'DNS 恢复：国内 DNS 为空，已补阿里 223.5.5.5 默认'
  fi
  if [ -n "$(uci -q get homeproxy.dns || true)" ]; then
    if [ -z "$(uci -q get homeproxy.dns.dns_server || true)" ]; then
      uci -q add_list 'homeproxy.dns.dns_server=https://dns.google/dns-query'
      uci -q add_list 'homeproxy.dns.dns_server=https://cloudflare-dns.com/dns-query'
      uci -q add_list 'homeproxy.dns.dns_server=https://dns.quad9.net/dns-query'
      _hp_changed=1; say 'DNS 恢复：海外 DNS 列表为空，已补 Google/Cloudflare/Quad9 DoH'
    fi
    if [ -z "$(uci -q get homeproxy.dns.china_dns_server || true)" ]; then
      uci -q add_list 'homeproxy.dns.china_dns_server=223.5.5.5'
      uci -q add_list 'homeproxy.dns.china_dns_server=119.29.29.29'
      uci -q add_list 'homeproxy.dns.china_dns_server=180.76.76.76'
      _hp_changed=1; say 'DNS 恢复：国内 DNS 列表为空，已补阿里/腾讯/百度'
    fi
  fi
}
# HP_RULE_POINT_V1：每组指向正确分流出口。新装没导入节点也开启、指向主节点；
# 有自选池就指向对应测速/均衡/故障转移组；main-out 不是合法面板值，改 main；
# 广告必须拦截、CF 必须直连。
hp_normalize_app_rules() {
  for _hp_sec in $(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '$3=="app_rule" { print $2 }'); do
    _hp_src=$(uci -q get "homeproxy.$_hp_sec.source" || true)
    _hp_name=$(uci -q get "homeproxy.$_hp_sec.custom_service_name" || true)
    _hp_label0=$(uci -q get "homeproxy.$_hp_sec.label" || true)
    # 真机修复：规则集 source 为空时面板服务列默认显示 YouTube。补 custom+名称。
    if [ -z "$_hp_src" ]; then
      case "$_hp_sec" in
        hp_rs_stream) _hp_name='流媒体规则集' ;; hp_rs_social) _hp_name='社交论坛规则集' ;;
        hp_rs_finance) _hp_name='加密金融规则集' ;; hp_rs_tech) _hp_name='微软苹果规则集' ;;
        hp_rs_adrules) _hp_name='广告规则集' ;; *) [ -n "$_hp_name" ] || _hp_name="$_hp_label0" ;;
      esac
      uci -q set "homeproxy.$_hp_sec.source=custom"; _hp_src=custom; _hp_changed=1
      [ -n "$_hp_name" ] && uci -q set "homeproxy.$_hp_sec.custom_service_name=$_hp_name"
      [ -n "$(uci -q get "homeproxy.$_hp_sec.custom_mode" || true)" ] || uci -q set "homeproxy.$_hp_sec.custom_mode=url_domain"
      [ -n "$(uci -q get "homeproxy.$_hp_sec.custom_format" || true)" ] || uci -q set "homeproxy.$_hp_sec.custom_format=binary"
    fi
    # 服务列标签按 source/自定义名写对：修全是油管、首行内部名 hp_rs_adrules
    case "$_hp_src" in
      ai_noncn) _hp_want_label='AI服务' ;; youtube) _hp_want_label='油管视频' ;;
      github) _hp_want_label='代码托管' ;; telegram) _hp_want_label='Telegram' ;;
      twitter) _hp_want_label='Twitter/X' ;; tiktok) _hp_want_label='TikTok' ;;
      google) _hp_want_label='谷歌' ;; cloudflare) _hp_want_label='奈飞与CF网络' ;;
      custom) _hp_want_label="$_hp_name" ;; *) _hp_want_label="$_hp_name" ;;
    esac
    case "$_hp_want_label" in hp_rs_*|hp_*) _hp_want_label='广告规则集' ;; esac
    if [ -n "$_hp_want_label" ] && [ "$(uci -q get "homeproxy.$_hp_sec.label" || true)" != "$_hp_want_label" ]; then
      uci -q set "homeproxy.$_hp_sec.label=$_hp_want_label"; _hp_changed=1
    fi
    _hp_node=$(uci -q get "homeproxy.$_hp_sec.node" || true)
    [ -n "$(uci -q get "homeproxy.$_hp_sec.enabled" || true)" ] || { uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1; }
    case "$_hp_name" in *广告*)
      case "$_hp_node" in reject-out|block-out) ;; *) uci -q set "homeproxy.$_hp_sec.node=reject-out"; _hp_changed=1 ;; esac
      continue ;;
    esac
    if [ "$_hp_src" = cloudflare ]; then
      [ "$_hp_node" = direct-out ] || { uci -q set "homeproxy.$_hp_sec.node=direct-out"; _hp_changed=1; }
      continue
    fi
    case "$_hp_node" in
      ''|main-out) _hp_node=main ;;
    esac
    if [ -n "$(uci -q get "homeproxy.$_hp_sec.urltest_nodes" || true)" ] && [ "$_hp_node" = main ]; then _hp_node=urltest
    elif [ -n "$(uci -q get "homeproxy.$_hp_sec.balancer_nodes" || true)" ] && [ "$_hp_node" = main ]; then _hp_node=balancer
    elif [ -n "$(uci -q get "homeproxy.$_hp_sec.fallback_nodes" || true)" ] && [ "$_hp_node" = main ]; then _hp_node=fallback
    fi
    # 每组指向自己测速组：无自选池时复制主组池一份（零边缘共用探针不重复扣），
    # 标记 hp_own_pool 后尊重 lee 后续手动改回 main，不反复覆盖。
    if [ "$_hp_node" = main ] && [ "$(uci -q get "homeproxy.$_hp_sec.hp_own_pool" || true)" != 1 ] && [ -n "$(uci -q get homeproxy.config.main_urltest_nodes || true)" ]; then
      for _hp_id in $(uci -q get homeproxy.config.main_urltest_nodes || true); do uci -q add_list "homeproxy.$_hp_sec.urltest_nodes=$_hp_id"; done
      uci -q set "homeproxy.$_hp_sec.hp_own_pool=1"; _hp_node=urltest; _hp_changed=1
    fi
    case "$_hp_node" in
      urltest) [ -n "$(uci -q get "homeproxy.$_hp_sec.urltest_nodes" || true)" ] || _hp_node=main ;;
      balancer) [ -n "$(uci -q get "homeproxy.$_hp_sec.balancer_nodes" || true)" ] || _hp_node=main ;;
      fallback) [ -n "$(uci -q get "homeproxy.$_hp_sec.fallback_nodes" || true)" ] || _hp_node=main ;;
    esac
    if [ "$_hp_node" != "$(uci -q get "homeproxy.$_hp_sec.node" || true)" ]; then
      uci -q set "homeproxy.$_hp_sec.node=$_hp_node"; _hp_changed=1
    fi
  done
}

# HP_APP_RULES_SEED_V1：内置 8 组分流默认补齐（只补缺失/修错误指向，不覆盖已有自定义节点池与显式关闭）
# HP_DEFAULT_RULES_V2: fresh firmware first boot seeds lee default rules.
# 复核修正（2026-12-15）：首启只调用层内完整补齐逻辑 hp_seed_app_rules
# （顺序广告第一/CF最后、规则集 URL、合并增强、DNS 默认、只补缺失、
# 显式关闭不重开），不再另写一份简版——简版顺序错、自定义规则集无 URL，
# 且开机自检在标记齐全时会跳过重装，首启后无人再修。
hp_default_rules_install() {
  mkdir -p "${HPL_ROOT:-}/etc/uci-defaults"
  cat > "${HPL_ROOT:-}/etc/uci-defaults/99-homeproxy-default-rules" <<'__HP_DEF_RULES__'
#!/bin/sh
# 配置或层脚本还没就绪就返回非零，uci-defaults 会保留到下次开机再试；
# 补齐逻辑只补缺失、幂等，重跑不会重复建规则。
[ -f /etc/config/homeproxy ] || exit 1
[ -x /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh ] || exit 1
/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh seed-rules >/tmp/homeproxy-default-rules.log 2>&1 || exit 1
exit 0
__HP_DEF_RULES__
  chmod 0755 "${HPL_ROOT:-}/etc/uci-defaults/99-homeproxy-default-rules"
}
hp_seed_app_rules() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v uci >/dev/null 2>&1 || return 0
  uci -q get homeproxy.config >/dev/null 2>&1 || return 0
  _hp_changed=0
  [ -n "$(uci -q get homeproxy.config.enabled || true)" ] || { uci -q set 'homeproxy.config.enabled=1'; _hp_changed=1; }
  [ -n "$(uci -q get homeproxy.config.routing_mode || true)" ] || { uci -q set 'homeproxy.config.routing_mode=bypass_mainland_china'; _hp_changed=1; }
  mkdir -p /etc/homeproxy
  [ -e /etc/homeproxy/cards-layout.txt ] || printf 'default\n' > /etc/homeproxy/cards-layout.txt
  [ -e /etc/homeproxy/hp-score.json ] || ln -s /tmp/hp-score.json /etc/homeproxy/hp-score.json 2>/dev/null || printf '{}\n' > /etc/homeproxy/hp-score.json
  hp_dedupe_app_rules
  hp_seed_dns_defaults
  # 默认全开只在第一次（装后直接上网）；之后尊重 lee 手动关掉的，不重装强行重开
  _hp_force_on=0
  if [ "$(uci -q get homeproxy.config.hp_seed_all_on_v3 || true)" != 1 ]; then _hp_force_on=1; uci -q set 'homeproxy.config.hp_seed_all_on_v3=1'; _hp_changed=1; fi
  # 顺序即目标排序：AI 最前，CF 直连最后（避免 CF 域名/IP 集抢走 AI 等专用流量）
  for _hp_spec in \
    'ai_noncn main AI服务' 'youtube main 油管视频' 'github main 代码托管' \
    'telegram main Telegram' 'twitter main Twitter/X' 'tiktok main TikTok' \
    'google main 谷歌' 'cloudflare direct-out 奈飞与CF网络'; do
    set -- $_hp_spec; _hp_src="$1"; _hp_defnode="$2"; _hp_label="$3"
    _hp_sec=$(uci -q show homeproxy | awk -F'[.=]' -v src="$_hp_src" '
      $3=="app_rule" { sec=$2 }
      $3=="source" { v=$4; gsub(/\047/,"",v); if (v==src) { print sec; exit } }')
    if [ -z "$_hp_sec" ]; then
      _hp_sec="hp_$_hp_src"
      uci -q set "homeproxy.$_hp_sec=app_rule"
      uci -q set "homeproxy.$_hp_sec.enabled=1"
      uci -q set "homeproxy.$_hp_sec.source=$_hp_src"
      uci -q set "homeproxy.$_hp_sec.node=$_hp_defnode"
      uci -q set "homeproxy.$_hp_sec.label=$_hp_label"
      uci -q set "homeproxy.$_hp_sec.urltest_tolerance=150"
      uci -q set "homeproxy.$_hp_sec.urltest_failover=1"
      _hp_changed=1; say "分流补齐：新建 $_hp_label（默认开启，出口 $_hp_defnode，可在面板改自己的节点池）"
      continue
    fi
    # 内置8组默认全部打开（lee 2026-12-14：装后保存应用直接上网，不用手动设置）
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
    _hp_node=$(uci -q get "homeproxy.$_hp_sec.node" || true)
    # 错误指向修正：出口为空；国外组误指直连；CF 组误指阻断。其余（含自选节点池/双跳组）原样保留
    if [ -z "$_hp_node" ] || { [ "$_hp_src" != cloudflare ] && [ "$_hp_node" = direct-out ]; } || \
       { [ "$_hp_src" = cloudflare ] && [ "$_hp_node" = block-out ]; }; then
      uci -q set "homeproxy.$_hp_sec.node=$_hp_defnode"; _hp_changed=1
      say "分流修正：$_hp_label 出口 $_hp_node -> $_hp_defnode"
    fi
  done
  # HP_RULESET_V2（lee 2026-12-14 纠正）：合并增强，不新建独立条目。
  # 内置已有 AI/TikTok：QuixoticHeart ai.srs/tiktok.srs 以 hp_rs_url 列表挂到
  # 内置规则段上，生成器 HP_RULESET_V2 段在 hp_rs_enabled=1 时并入同一出口/
  # DNS 处理，只补内置集没有的覆盖。流媒体 netflix/disney/spotify 并入已有
  # 「国外视频」自定义规则；没有才补一条合并的「流媒体规则集」（三合一，
  # 复制油管出口池，默认开）。广告 adrules 并入已有广告自定义规则；没有才
  # 补 hp_rs_adrules（默认开，reject-out）。旧版 hp_rs_ai/tiktok/netflix/
  # disney/spotify 独立条目迁移删除，其 enabled=1 状态带到合并目标的
  # hp_rs_enabled；合并增强默认全部打开，装后保存应用直接上网。
  # URL 用 gcore 节点（fastly/cdn 对 spotify.srs 实测 403）；规则文件不打包，
  # 只写 URL，核心经主组下载、cache_file 保留旧集。
  _hp_rs_base='https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5'
  # 旧独立条目是否我们建的（source=custom 且 custom_url 含 QuixoticHeart）
  # 合并：ai->ai_noncn、tiktok->tiktok（偏门补齐 HP_RULESET_V3：youtube/google/
  # googlefcm/gits/socialmedia 同理并入各自内置规则，只补内置集没有的覆盖）
  for _hp_spec in 'ai ai_noncn hp_rs_ai' 'tiktok tiktok hp_rs_tiktok' \
    'youtube youtube -' 'google google -' 'googlefcm google -' \
    'gits github -' 'socialmedia twitter -'; do
    set -- $_hp_spec; _hp_rs="$1"; _hp_src="$2"; _hp_old="$3"
    _hp_url="$_hp_rs_base/$_hp_rs.srs"
    _hp_sec=$(uci -q show homeproxy | awk -F'[.=]' -v src="$_hp_src" '
      $3=="app_rule" { sec=$2 }
      $3=="source" { v=$4; gsub(/\047/,"",v); if (v==src) { print sec; exit } }')
    [ -n "$_hp_sec" ] || continue
    case " $(uci -q get "homeproxy.$_hp_sec.hp_rs_url" || true) " in
      *" $_hp_url "*) ;;
      *) uci -q add_list "homeproxy.$_hp_sec.hp_rs_url=$_hp_url"; _hp_changed=1
         say "规则集合并：$_hp_rs.srs 已挂到内置 $_hp_src 规则（hp_rs_enabled 默认开）" ;;
    esac
    if [ "$(uci -q get "homeproxy.$_hp_old.source" || true)" = custom ]; then
      case "$(uci -q get "homeproxy.$_hp_old.custom_url" || true)" in
        *QuixoticHeart/rule-set*)
          [ "$(uci -q get "homeproxy.$_hp_old.enabled" || true)" = 1 ] && \
            uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"
          uci -q delete "homeproxy.$_hp_old"; _hp_changed=1
          say "规则集合并：删除旧独立条目 $_hp_old，开关状态已迁移" ;;
      esac
    fi
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.hp_rs_enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"; _hp_changed=1
    fi
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
  done
  # 流媒体三合一：优先并入已有「国外视频」，没有才补一条合并条目
  _hp_stream_on=0
  for _hp_old in hp_rs_netflix hp_rs_disney hp_rs_spotify; do
    if [ "$(uci -q get "homeproxy.$_hp_old.source" || true)" = custom ]; then
      case "$(uci -q get "homeproxy.$_hp_old.custom_url" || true)" in
        *QuixoticHeart/rule-set*)
          [ "$(uci -q get "homeproxy.$_hp_old.enabled" || true)" = 1 ] && _hp_stream_on=1
          uci -q delete "homeproxy.$_hp_old"; _hp_changed=1 ;;
      esac
    fi
  done
  _hp_sec=$(uci -q show homeproxy | awk -F'[.=]' '
    $3=="app_rule" { sec=$2 }
    $3=="custom_service_name" { v=$4; gsub(/\047/,"",v); if (v ~ /国外视频/) { print sec; exit } }')
  if [ -n "$_hp_sec" ]; then
    _hp_rs_added=0
    for _hp_rs in netflix disney spotify hbo primevideo hulu twitch abema bahamut dazn dmm niconico mytvsuper apple-tv; do
      _hp_url="$_hp_rs_base/$_hp_rs.srs"
      case " $(uci -q get "homeproxy.$_hp_sec.hp_rs_url" || true) " in
        *" $_hp_url "*) ;;
        *) uci -q add_list "homeproxy.$_hp_sec.hp_rs_url=$_hp_url"; _hp_changed=1; _hp_rs_added=1 ;;
      esac
    done
    [ "$_hp_stream_on" = 1 ] && uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.hp_rs_enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"; _hp_changed=1
    fi
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
    [ "$_hp_rs_added" = 1 ] && say '规则集合并：流媒体/直播冷门集（netflix/disney/spotify/hbo/primevideo/hulu/twitch/abema/bahamut/dazn/dmm/niconico/mytvsuper/apple-tv）已挂到「国外视频」规则（hp_rs_enabled 默认开）'
  elif [ -z "$(uci -q get homeproxy.hp_rs_stream || true)" ]; then
    uci -q set 'homeproxy.hp_rs_stream=app_rule'
    uci -q set 'homeproxy.hp_rs_stream.enabled=1'
    uci -q set 'homeproxy.hp_rs_stream.source=custom'
    uci -q set 'homeproxy.hp_rs_stream.custom_service_name=流媒体规则集'
    uci -q set 'homeproxy.hp_rs_stream.custom_mode=url_domain'
    uci -q set 'homeproxy.hp_rs_stream.custom_format=binary'
    for _hp_rs in netflix disney spotify hbo primevideo hulu twitch abema bahamut dazn dmm niconico mytvsuper apple-tv; do
      uci -q add_list "homeproxy.hp_rs_stream.custom_url=$_hp_rs_base/$_hp_rs.srs"
    done
    uci -q set 'homeproxy.hp_rs_stream.label=hp_rs_stream'
    _hp_fromsec=$(uci -q show homeproxy | awk -F'[.=]' '
      $3=="app_rule" { sec=$2 }
      $3=="source" { v=$4; gsub(/\047/,"",v); if (v=="youtube") { print sec; exit } }')
    _hp_fromnode=''
    [ -z "$_hp_fromsec" ] || _hp_fromnode=$(uci -q get "homeproxy.$_hp_fromsec.node" || true)
    case "$_hp_fromnode" in
      urltest|balancer|fallback)
        uci -q set "homeproxy.hp_rs_stream.node=$_hp_fromnode"
        for _hp_list in urltest_nodes balancer_nodes fallback_nodes; do
          for _hp_id in $(uci -q get "homeproxy.$_hp_fromsec.$_hp_list" || true); do
            uci -q add_list "homeproxy.hp_rs_stream.$_hp_list=$_hp_id"
          done
        done
        for _hp_opt in urltest_tolerance urltest_failover urltest_interval urltest_interrupt_exist_connections balancer_strategy; do
          _hp_val=$(uci -q get "homeproxy.$_hp_fromsec.$_hp_opt" || true)
          [ -z "$_hp_val" ] || uci -q set "homeproxy.hp_rs_stream.$_hp_opt=$_hp_val"
        done ;;
      ''|main) uci -q set 'homeproxy.hp_rs_stream.node=main' ;;
      *) uci -q set "homeproxy.hp_rs_stream.node=$_hp_fromnode" ;;
    esac
    _hp_changed=1; say '规则集补齐：无「国外视频」规则，新建合并的流媒体/直播规则集一条（默认开，复制油管出口池）'
  fi
  # 已有流媒体规则集条目：补齐新增冷门/直播集 URL（不只新建时写）
  if [ -n "$(uci -q get homeproxy.hp_rs_stream || true)" ]; then
    for _hp_rs in netflix disney spotify hbo primevideo hulu twitch abema bahamut dazn dmm niconico mytvsuper apple-tv; do
      _hp_url="$_hp_rs_base/$_hp_rs.srs"
      case " $(uci -q get 'homeproxy.hp_rs_stream.custom_url' || true) " in
        *" $_hp_url "*) ;;
        *) uci -q add_list "homeproxy.hp_rs_stream.custom_url=$_hp_url"; _hp_changed=1 ;;
      esac
    done
  fi
  # 偏门/小众补齐（HP_RULESET_V3）：无内置宿主的分类分组新建，默认开、主组出口
  # （面板可改节点池）；已有条目只补缺失 URL 并重新打开，与其它规则集一致。
  # 不接：cn/cncidr/gfw/proxy/private/fake-ip-filter（与 bypass_mainland_china
  # +四列表重复）、*-cn/bilibili/douyin（国内直连已覆盖）、cdn/speedtest
  # （体积大且易抢直连/测速流量）、dmca/iplocation-*/tld-proxy/httpdns
  # （PT 直连/归属地风控/误杀面，adrules 已含 httpdns 屏蔽）。
  for _hp_spec in \
    'hp_rs_social 社交论坛规则集 forum talkatone' \
    'hp_rs_finance 加密金融规则集 crypto paypal' \
    'hp_rs_tech 苹果代理规则集 apple-proxy onedrive'; do
    set -- $_hp_spec; _hp_sec="$1"; _hp_name="$2"; shift 2
    if [ -z "$(uci -q get "homeproxy.$_hp_sec" || true)" ]; then
      uci -q set "homeproxy.$_hp_sec=app_rule"
      uci -q set "homeproxy.$_hp_sec.source=custom"
      uci -q set "homeproxy.$_hp_sec.custom_service_name=$_hp_name"
      uci -q set "homeproxy.$_hp_sec.custom_mode=url_domain"
      uci -q set "homeproxy.$_hp_sec.custom_format=binary"
      uci -q set "homeproxy.$_hp_sec.label=$_hp_sec"
      uci -q set "homeproxy.$_hp_sec.node=main"
      _hp_changed=1; say "规则集补齐：新建 $_hp_name（默认开，主组出口，可在面板改节点池）"
    fi
    for _hp_rs in "$@"; do
      _hp_url="$_hp_rs_base/$_hp_rs.srs"
      case " $(uci -q get "homeproxy.$_hp_sec.custom_url" || true) " in
        *" $_hp_url "*) ;;
        *) uci -q add_list "homeproxy.$_hp_sec.custom_url=$_hp_url"; _hp_changed=1 ;;
      esac
    done
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
  done
  # 自查修正：microsoft/apple/games/ecommerce 集混有大量 .cn 域名（实测 34-129 个），
  # 整集走代理会把国内服务绕出国。已装的把这些 URL 摘掉，游戏组整组删除。
  for _hp_pair in 'hp_rs_finance ecommerce' 'hp_rs_tech microsoft' 'hp_rs_tech apple'; do
    set -- $_hp_pair
    case " $(uci -q get "homeproxy.$1.custom_url" || true) " in
      *" $_hp_rs_base/$2.srs "*)
        uci -q del_list "homeproxy.$1.custom_url=$_hp_rs_base/$2.srs"; _hp_changed=1
        say "规则集自查：$2.srs 含大量国内域名，已从 $1 摘除（国内服务不绕代理）" ;;
    esac
  done
  if [ -n "$(uci -q get homeproxy.hp_rs_games || true)" ]; then
    uci -q delete 'homeproxy.hp_rs_games'; _hp_changed=1
    say '规则集自查：游戏规则集含国内游戏域名，已整组删除'
  fi
  # 广告：优先并入已有广告自定义规则，没有才补 hp_rs_adrules
  _hp_sec=$(uci -q show homeproxy | awk -F'[.=]' '
    $3=="app_rule" { sec=$2 }
    $3=="custom_service_name" { v=$4; gsub(/\047/,"",v); if (v ~ /广告/) { print sec; exit } }')
  _hp_url="$_hp_rs_base/adrules.srs"
  if [ -n "$_hp_sec" ] && [ "$_hp_sec" != hp_rs_adrules ]; then
    _hp_rs_added=0
    case " $(uci -q get "homeproxy.$_hp_sec.hp_rs_url" || true) " in
      *" $_hp_url "*) ;;
      *) uci -q add_list "homeproxy.$_hp_sec.hp_rs_url=$_hp_url"; _hp_changed=1; _hp_rs_added=1 ;;
    esac
    if [ "$(uci -q get 'homeproxy.hp_rs_adrules.source' || true)" = custom ]; then
      case "$(uci -q get 'homeproxy.hp_rs_adrules.custom_url' || true)" in
        *QuixoticHeart/rule-set*)
          [ "$(uci -q get 'homeproxy.hp_rs_adrules.enabled' || true)" = 1 ] && \
            uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"
          uci -q delete 'homeproxy.hp_rs_adrules'; _hp_changed=1 ;;
      esac
    fi
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.hp_rs_enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.hp_rs_enabled=1"; _hp_changed=1
    fi
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
    case "$(uci -q get "homeproxy.$_hp_sec.node" || true)" in reject-out|block-out) ;; *) uci -q set "homeproxy.$_hp_sec.node=reject-out"; _hp_changed=1; say '广告规则出口已修正为拦截（reject-out），否则广告集只是被代理放行' ;; esac
    [ "${_hp_rs_added:-0}" = 1 ] && say '规则集合并：adrules 已挂到已有广告规则（hp_rs_enabled 默认开）'
  elif [ -z "$(uci -q get homeproxy.hp_rs_adrules || true)" ]; then
    uci -q set 'homeproxy.hp_rs_adrules=app_rule'
    uci -q set 'homeproxy.hp_rs_adrules.enabled=1'
    uci -q set 'homeproxy.hp_rs_adrules.source=custom'
    uci -q set 'homeproxy.hp_rs_adrules.custom_service_name=广告规则集'
    uci -q set 'homeproxy.hp_rs_adrules.custom_mode=url_domain'
    uci -q set 'homeproxy.hp_rs_adrules.custom_format=binary'
    uci -q add_list "homeproxy.hp_rs_adrules.custom_url=$_hp_url"
    uci -q set 'homeproxy.hp_rs_adrules.label=广告规则集'
    uci -q set 'homeproxy.hp_rs_adrules.node=reject-out'
    _hp_changed=1; say '规则集补齐：无广告规则，新建广告规则集一条（默认开，reject-out）'
  fi
  # 已有流媒体/广告规则集条目也默认打开
  for _hp_sec in hp_rs_stream hp_rs_adrules; do
    _hp_cur=$(uci -q get "homeproxy.$_hp_sec.enabled" || true); if [ -n "$(uci -q get "homeproxy.$_hp_sec" || true)" ] && [ "$_hp_cur" != 1 ] && { [ "$_hp_force_on" = 1 ] || [ -z "$_hp_cur" ]; }; then
      uci -q set "homeproxy.$_hp_sec.enabled=1"; _hp_changed=1
    fi
  done
  hp_normalize_app_rules
  hp_dedupe_app_rules
  # 排序：只在 app_rule 占的槽位内重排，其它段不动；自定义规则保持相对顺序排在 CF 直连之前。
  # 广告排面板规则第一（lee 2026-12-14）：四列表在生成器里仍在面板规则之前，
  # 用户手动直连/代理域名优先于广告拦截、不被误杀；面板内广告先于 AI 等专用组，
  # 否则广告/追踪域名先命中 AI/流媒体/社交等组被代理放行，拦截失效。
  _hp_reorder=$(uci -q show homeproxy | awk -F'[.=]' '
    function rank(src, custom, secname, label) {
      if (secname=="hp_rs_adrules") return -1
      if (src=="custom" && (custom ~ /广告/ || label ~ /广告/)) return -1
      if (src=="ai_noncn") return 0
      if (src=="custom" && (custom ~ /AI/ || label ~ /AI/)) return 1
      if (src=="youtube") return 3; if (src=="github") return 4
      if (src=="telegram") return 5; if (src=="twitter") return 6
      if (src=="tiktok") return 7; if (src=="google") return 8
      if (secname=="hp_rs_stream") return 9
      if (src=="custom" && (custom ~ /国外视频|流媒体/ || label ~ /国外视频|流媒体/)) return 9
      if (secname=="hp_rs_social") return 10
      if (src=="custom" && (custom ~ /社交|论坛/ || label ~ /社交|论坛/)) return 10
      if (secname=="hp_rs_finance") return 11
      if (src=="custom" && (custom ~ /加密|金融/ || label ~ /加密|金融/)) return 11
      if (secname=="hp_rs_games") return 12
      if (secname=="hp_rs_tech") return 12
      if (src=="custom" && (custom ~ /微软|苹果|游戏/ || label ~ /微软|苹果|游戏/)) return 12
      if (src=="cloudflare") return 15
      return 13
    }
    $3 ~ /^(config|node|app_rule|subscription|dns|infra|server|routing|access_control|hp_chain)$/ && !seen[$2]++ { idx++; pos[$2]=idx-1; order[idx]=$2 }
    $3=="app_rule" { n++; sec[n]=$2; src[n]=""; custom[n]=""; label[n]="" }
    $3=="source" { for (i=1;i<=n;i++) if (sec[i]==$2) src[i]=$4 }
    $3=="custom_service_name" { for (i=1;i<=n;i++) if (sec[i]==$2) custom[i]=$4 }
    $3=="label" { for (i=1;i<=n;i++) if (sec[i]==$2) label[i]=$4 }
    END {
      for (i=1;i<=n;i++) { gsub(/\047/,"",src[i]); gsub(/\047/,"",custom[i]); gsub(/\047/,"",label[i]); r[i]=rank(src[i],custom[i],sec[i],label[i]); slot[i]=pos[sec[i]] }
      # 目标槽位必须升序：uci reorder 是移动段，倒序逐个搬会把已排好的又挤乱
      # （真机 AI_视频-补充 跑到 AI服务 前就是倒序搬的锅）。升序插入：先把排第一的
      # 搬到第一个槽位，再排第二……前面放好的不再被后面的移动影响。
      for (i=1;i<=n;i++) for (j=1;j<=n-i;j++) if (slot[j+1]<slot[j]) { t=slot[j];slot[j]=slot[j+1];slot[j+1]=t }
      # 稳定冒泡排序（规则数少；同级保持原相对顺序）
      for (i=1;i<=n;i++) for (j=1;j<=n-i;j++) if (r[j+1]<r[j]) { t=r[j];r[j]=r[j+1];r[j+1]=t; t=sec[j];sec[j]=sec[j+1];sec[j+1]=t }
      changed=0; for (i=1;i<=n;i++) if (pos[sec[i]] != slot[i]) changed=1
      # 只要有一条要搬，就按目标顺序逐条搬全部：只搬错位的会把原本对位的挤乱
      if (changed) for (i=1;i<=n;i++) print sec[i] "=" slot[i]
    }')
  if [ -n "$_hp_reorder" ]; then
    for _hp_r in $_hp_reorder; do uci -q reorder "homeproxy.$_hp_r" || true; done
    _hp_changed=1; say '分流排序已理顺：广告规则集（面板第一，四列表之后） -> AI/AI自定义 -> 油管 -> 代码托管 -> 电报 -> 推特 -> 抖音国际版 -> 谷歌 -> 流媒体/直播规则集 -> 社交论坛 -> 加密金融 -> 游戏/微软苹果 -> 其它自定义（含国外视频） -> CF直连'
  fi
  [ "$_hp_changed" = 0 ] || uci -q commit homeproxy || true
}


install() {
  # HP_NETQ_PREREQUISITES: fail before touching installed files on live router.
  if [ -z "${HPL_ROOT:-}" ]; then for bin in curl timeout ucode; do command -v "$bin" >/dev/null 2>&1 || fail "网络检测依赖缺失：$bin"; done; fi
  for f in client.js node.js server.js status.js; do [ -s "$VIEW/$f" ] || fail "找不到 $VIEW/$f"; done
  [ -s "$HP_SCRIPT/generate_client.uc" ] || fail "找不到 $HP_SCRIPT/generate_client.uc"
  [ -s "$HP_SCRIPT/update_subscriptions.uc" ] || fail "找不到 $HP_SCRIPT/update_subscriptions.uc"
  [ -s "$HP_SCRIPT/update_crond.sh" ] || fail "找不到 $HP_SCRIPT/update_crond.sh"
  [ -s "$HP_SCRIPT/update_resources.sh" ] || fail "找不到 $HP_SCRIPT/update_resources.sh"
  [ -s "$RPC" ] || fail "找不到 $RPC"
  [ -s "$RESOURCE/homeproxy.js" ] || fail "找不到 HomeProxy 公共模块"

  mkdir -p "$WORK" "$BASE" "$CUSTOM" "$HP_SCRIPT"
  hp_customsite_seed
  write_payloads
  hp_netq_payloads
  hp_ai_video_payloads
  hp_customsite_payloads
  hp_score_payloads
  hp_cards_payloads
  write_embedded_theme "$WORK/homeproxy-theme.js" || fail "内嵌主题解码失败"
  backup_once "$VIEW/client.js" client.js
  backup_once "$VIEW/node.js" node.js
  backup_once "$VIEW/server.js" server.js
  backup_once "$VIEW/status.js" status.js
  backup_once "$HP_SCRIPT/generate_client.uc" generate_client.uc
  backup_once "$HP_SCRIPT/homeproxy.uc" homeproxy.uc
  backup_once "$HP_SCRIPT/update_subscriptions.uc" update_subscriptions.uc
  backup_once "$HP_SCRIPT/update_crond.sh" update_crond.sh
  backup_once "$HP_SCRIPT/update_resources.sh" update_resources.sh
  backup_once "$RPC" luci.homeproxy
  backup_once "$RESOURCE/homeproxy.js" homeproxy.js

  cp -p "$VIEW/client.js" "$WORK/client.js"
  cp -p "$RESOURCE/homeproxy.js" "$WORK/homeproxy.js"
  cp -p "$VIEW/node.js" "$WORK/node.js"
  cp -p "$VIEW/server.js" "$WORK/server.js"
  cp -p "$VIEW/status.js" "$WORK/status.js"
  cp -p "$HP_SCRIPT/generate_client.uc" "$WORK/generate_client.uc"
  cp -p "$HP_SCRIPT/homeproxy.uc" "$WORK/homeproxy.uc"
  cp -p "$HP_SCRIPT/update_subscriptions.uc" "$WORK/update_subscriptions.uc"
  cp -p "$HP_SCRIPT/update_crond.sh" "$WORK/update_crond.sh"
  cp -p "$HP_SCRIPT/update_resources.sh" "$WORK/update_resources.sh"
  cp -p "$RPC" "$WORK/luci.homeproxy"

  # Load the shared theme directly from each page; do not rely on indirect homeproxy.js imports.
  for page in client.js node.js server.js status.js; do
    if ! grep -Fq "'require homeproxy-theme';" "$WORK/$page"; then
      replace_once "$WORK/$page" "'require view';" "'require view';'require homeproxy-theme';" || fail "$page 的 LuCI 主题依赖锚点不匹配"
    fi
  done
  # 节点多时 LuCI 表单联动检查是 O(节点×选项×DOM)，挂接索引加速 + 点击/刷新后保持滚动位置。
  for page in client.js node.js server.js status.js; do
    if ! grep -Fq "'require homeproxy-fastdeps';" "$WORK/$page"; then
      replace_once "$WORK/$page" "'require homeproxy-theme';" "'require homeproxy-theme';'require homeproxy-fastdeps';" || fail "$page 的加速模块锚点不匹配"
    fi
  done

  # HP_OVPN_UI_V1：面板开关 / 选项——规则里的「退回主节点」开关和 OpenVPN 节点数；路由设置里的测速间隔、容差、前置中转、前置排除
  cat > "$WORK/ovpn-ui-rule.txt" <<'__HP_OVPN_UI_RULE__'
/* HP_OVPN_UI_V1 rule */ so = ss.option(form.DummyValue, '_hp_ovpn_count', 'OpenVPN 节点');
		so.modalonly = true;
		so.depends('node', 'hp-ovpn-auto');
		so.cfgvalue = function() {
			var n = 0;
			uci.sections('homeproxy', 'node', function(x) { if (/openvpn-client/.test(x.masque_json || '')) n++; });
			return n ? (n + ' 个（每次生成配置自动收集，订阅更新后自动同步；实际启用个数受「隧道节点上限」限制，几条规则共用一个测速组）') :
				'当前没有 OpenVPN 节点：这条规则会自动走主节点';
		};
		so = ss.option(form.Flag, 'hp_ovpn_fallback', 'OpenVPN 全部不可用时退回主节点',
			'开（默认）：OpenVPN 都连不上时这条规则的流量改走主节点，不断网（第一次切换要等十几秒，之后 2 分钟内直接走主节点）。关：只走 OpenVPN。');
		so.default = '1';
		so.rmempty = false;
		so.modalonly = true;
		so.depends('node', 'hp-ovpn-auto');

		
__HP_OVPN_UI_RULE__
  cat > "$WORK/ovpn-ui-global.txt" <<'__HP_OVPN_UI_GLOBAL__'
/* HP_OVPN_UI_V1 global */ o = s.taboption('routing', form.Value, 'hp_ovpn_auto_interval', 'OpenVPN 自动测速组：测速间隔（秒）',
			'分流规则的节点选「OpenVPN 自动测速组」时使用（几条规则共用一个测速组）。统一 1800 秒（30 分钟）测一次、60 分钟没流量停测，省 CF 请求额度；旧的短间隔安装时自动改成 1800，生成配置也统一按 30 分钟。');
		o.datatype = 'uinteger';
		o.placeholder = '1800';

		o = s.taboption('routing', form.Value, 'hp_ovpn_auto_tolerance', 'OpenVPN 自动测速组：容差（毫秒）',
			'延迟相差不超过这个值就不切换节点。默认 150。');
		o.datatype = 'uinteger';
		o.placeholder = '150';

		o = s.taboption('routing', form.Flag, 'hp_ovpn_relay', 'OpenVPN 前置本机中转',
			'OpenVPN 节点经 VLESS/WS 前置时，先进本机 socks 中转再交给前置（兼容未打 HP_OVPN_DEADLINE 补丁的 hiddify-core；已打补丁的核心可以关）。默认开。');
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('routing', form.Value, 'hp_ovpn_front_exclude', 'OpenVPN 前置排除（名称关键字）',
			'前置是测速组时，名字含这些关键字的前置不给 OpenVPN 用（只放行 443/80 端口的前置，如 CFAPEX1.6）。空格或逗号分隔；默认 CFAPEX1.6。');
		o.placeholder = 'CFAPEX1.6';
		o.depends('hp_ovpn_relay', '1');

		
__HP_OVPN_UI_GLOBAL__
  if ! grep -Fq 'HP_OVPN_UI_V1 rule' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "so[[:space:]]*=[[:space:]]*ss[.]option[(]hp[.]CBIStaticList,[[:space:]]*'urltest_nodes'" "$WORK/ovpn-ui-rule.txt" || fail 'client.js 的分流规则选项锚点不匹配（OpenVPN 规则选项）'
  fi
  cat > "$WORK/ovpn-ui-refill.txt" <<'__HP_OVPN_UI_REFILL__'
/* HP_OVPN_REFILL_UI */ o = s.taboption('routing', form.Flag, 'hp_ovpn_refill', 'OpenVPN 节点自动补充',
			'「OpenVPN 自动测速组」保持满员：测得通的少于下面的个数、或组里有测不通的节点、或组没满员又没有可换的节点时，自动补充：先换上还没用过的 OpenVPN 节点（核心热重载）；没有可换的就重新拉取这些节点所在的订阅，换新的 VPNGate 服务器（更新完自动应用，不断网）。每 5 分钟检查一次。组里最多放几个由「隧道节点上限」决定。默认开。');
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('routing', form.Value, 'hp_ovpn_refill_min', 'OpenVPN 自动补充：测得通少于几个时补充',
			'默认 2。0 = 只记录不补充。');
		o.datatype = 'uinteger';
		o.placeholder = '2';
		o.depends('hp_ovpn_refill', '1');

		o = s.taboption('routing', form.Value, 'hp_ovpn_refill_interval', 'OpenVPN 自动补充：重新拉取订阅最短间隔（分钟）',
			'换不出可用节点时多久最多重新拉一次订阅。默认 30，最小 10。');
		o.datatype = 'uinteger';
		o.placeholder = '30';
		o.depends('hp_ovpn_refill', '1');

		
__HP_OVPN_UI_REFILL__
  if ! grep -Fq 'HP_OVPN_UI_V1 global' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-ui-global.txt" || fail 'client.js 的路由设置锚点不匹配（OpenVPN 全局选项）'
  fi
  if ! grep -Fq 'HP_OVPN_REFILL_UI' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-ui-refill.txt" || fail 'client.js 的路由设置锚点不匹配（OpenVPN 自动补充选项）'
  fi
  cat > "$WORK/ovpn-ui-stable.txt" <<'__HP_OVPN_UI_STABLE__'
/* HP_OVPN_STABLE_UI */ o = s.taboption('routing', form.Flag, 'hp_ovpn_prefer_stable', '隧道节点优先放「🛡稳定」榜节点',
			'测速组 / 分流节点组的隧道节点有数量上限（隧道节点上限）。开（默认）：同样是测得通或同样没测过时，本地双跳订阅里名字带「🛡稳定#」的节点（运行时长长、纯净、速度快）先占名额。关：按节点列表顺序。');
		o.default = '1';
		o.rmempty = false;

		o = s.taboption('routing', form.Flag, 'hp_ovpn_refill_cache', 'OpenVPN 自动补充：前置用缓存',
			'开（默认）：自动补充重新拉本地双跳订阅时，前置节点沿用上次下载的，不再请求各个前置订阅，只拉 1 次 VPNGate 列表（省 CF 免费请求额度，前置节点也不会变）。关：每次都重新下载全部前置订阅。手动点更新、定时更新不受影响，照常全部重新下载。');
		o.default = '1';
		o.rmempty = false;
		o.depends('hp_ovpn_refill', '1');

		
__HP_OVPN_UI_STABLE__
  if ! grep -Fq 'HP_OVPN_STABLE_UI' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-ui-stable.txt" || fail 'client.js 的路由设置锚点不匹配（稳定节点 / 补充缓存选项）'
  fi
  cat > "$WORK/front-iv-ui.txt" <<'__HP_FRONT_IV_UI__'
/* HP_FRONT_IV_UI */ o = s.taboption('routing', form.Value, 'hp_front_test_interval', '隧道前置测速间隔（分钟）',
			'「隧道前置」测速组（OpenVPN / 链式节点经过的 CF 前置）多久测一次。统一 30 分钟测一次、60 分钟没流量停测，省 CF 请求（每次测速每个前置 1 个请求）；旧的短间隔安装时自动改成 30，生成配置也统一按 30 分钟。');
		o.datatype = 'range(1,1440)';
		o.placeholder = '30';

		o = s.taboption('routing', form.Value, 'hp_tunnel_fail_n', '隧道节点连续几次测不通才算不通',
			'直连保护每 5 分钟读一次隧道节点（OpenVPN / MASQUE / WireGuard）的测速结果。连续这么多次测不通才记为不通、排到最后，偶尔一次超时不换节点；OpenVPN 自动补充也等确认后再动。默认 2，1 = 一次就算。');
		o.datatype = 'range(1,10)';
		o.placeholder = '2';

		s.children.filter(function(c) { return c.option === 'hp_ovpn_refill_interval'; }).forEach(function(c) {
			c.placeholder = '60';
			c.description = '换不出可用节点时多久最多重新拉一次订阅。默认 60，最小 10。';
		});

		
__HP_FRONT_IV_UI__
  if ! grep -Fq 'HP_FRONT_IV_UI' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/front-iv-ui.txt" || fail 'client.js 的路由设置锚点不匹配（前置测速间隔 / 连续测不通选项）'
  fi
  # HP_OVPN_AUTO_V1：分流规则「节点」下拉框加「OpenVPN 自动测速组」（生成配置时自动收集全部 OpenVPN 节点）
  if ! grep -Fq "so.value('hp-ovpn-auto'" "$WORK/client.js"; then
    # 构建出来的 client.js 是压缩过的（逗号后没有空格），锚点按正则匹配
    insert_after_regex "$WORK/client.js" "so[.]value[(]'balancer',[[:space:]]*_[(]'Separate Balancer'[)][)];" "so.value('hp-ovpn-auto', 'OpenVPN 自动测速组（订阅自动同步）');" || fail 'client.js 的分流节点下拉锚点不匹配（OpenVPN 自动测速组）'
  fi

  # HP_OVPN_GRP_V1：分流规则「节点」下拉框加「OpenVPN 自动测速组-家宽 / -视频 / -双跳」（名字跟着路由设置里改）
  cat > "$WORK/ovpn-grp-dd.txt" <<'__HP_OVPN_GRP_DD__'
/* HP_OVPN_GRP_DD */ [ 1, 2, 3 ].forEach(function(i) { var nm = uci.get('homeproxy', 'config', 'hp_ovpn_g' + i + '_name') || [ '家宽', '视频', '双跳' ][i - 1], on = uci.get('homeproxy', 'config', 'hp_ovpn_groups') !== '0' && uci.get('homeproxy', 'config', 'hp_ovpn_g' + i + '_on') !== '0'; so.value('hp-ovpn-auto-' + i, 'OpenVPN 自动测速组-' + nm + (on ? '' : '（已关，暂按全部 OpenVPN 节点）')); });
__HP_OVPN_GRP_DD__
  if ! grep -Fq 'HP_OVPN_GRP_DD' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "so[.]value[(]'hp-ovpn-auto',[[:space:]]*'OpenVPN 自动测速组（订阅自动同步）'[)];" "$(cat "$WORK/ovpn-grp-dd.txt")" || fail 'client.js 的分流节点下拉锚点不匹配（OpenVPN 多个测速组）'
  fi
  # 规则里「OpenVPN 节点」「退回主节点」两项在选了这三个组时也显示；节点数按组分开显示
  cat > "$WORK/ovpn-grp-rule.txt" <<'__HP_OVPN_GRP_RULE__'
/* HP_OVPN_GRP_UI rule */ ss.children.filter(function(c) { return c.option === '_hp_ovpn_count' || c.option === 'hp_ovpn_fallback'; }).forEach(function(c) {
			[ 1, 2, 3 ].forEach(function(i) { c.depends('node', 'hp-ovpn-auto-' + i); });
			if (c.option !== '_hp_ovpn_count') return;
			c.cfgvalue = function() {
				var G = function(k) { return uci.get('homeproxy', 'config', k); }, all = [], gs = [];
				uci.sections('homeproxy', 'node', function(x) { if (/openvpn-client/.test(x.masque_json || '')) all.push({ lb: String(x.label || '').toLowerCase(), gh: x.grouphash || '' }); });
				if (!all.length) return '当前没有 OpenVPN 节点：这条规则会自动走主节点';
				[ 1, 2, 3 ].forEach(function(i) {
					var kw = G('hp_ovpn_g' + i + '_kw'), sub = G('hp_ovpn_g' + i + '_sub');
					if (kw == null) kw = [ '', 'YT YouTube 油管 视频', '纯净# 速度# 稳定# 在线# 评分# 延迟#' ][i - 1];
					kw = String(kw).toLowerCase().split(/[ ,，、;|]+/).filter(function(k) { return k && k !== '-'; });
					sub = L.toArray(sub).join(' ').split(/[ ,]+/).filter(function(h) { return /^[0-9a-f]{32}$/.test(h); });
					gs.push({ i: i, name: G('hp_ovpn_g' + i + '_name') || [ '家宽', '视频', '双跳' ][i - 1], kw: kw, sub: sub,
						on: G('hp_ovpn_groups') !== '0' && G('hp_ovpn_g' + i + '_on') !== '0', filt: kw.length > 0 || sub.length > 0 });
				});
				var hit = function(g, n) { return g.sub.indexOf(n.gh) >= 0 || g.kw.some(function(k) { return n.lb.indexOf(k) >= 0; }); };
				var parts = gs.map(function(g) {
					var n = all.filter(function(x) { return g.filt ? hit(g, x) : !gs.some(function(o) { return o.i !== g.i && o.on && o.filt && hit(o, x); }); }).length;
					return g.name + ' ' + n + ' 个' + (g.on ? '' : '（已关）');
				});
				return '全部 ' + all.length + ' 个；' + parts.join('，') + '（每次生成配置自动挑选；每组实际启用个数受「隧道节点上限」限制；某组一个都没有时改用全部）';
			};
		});

		
__HP_OVPN_GRP_RULE__
  if ! grep -Fq 'HP_OVPN_GRP_UI rule' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "so[[:space:]]*=[[:space:]]*ss[.]option[(]hp[.]CBIStaticList,[[:space:]]*'urltest_nodes'" "$WORK/ovpn-grp-rule.txt" || fail 'client.js 的分流规则选项锚点不匹配（OpenVPN 多个测速组）'
  fi
  # 路由设置：多个测速组的总开关、每组的开关 / 名称 / 订阅 / 关键字
  cat > "$WORK/ovpn-grp-global.txt" <<'__HP_OVPN_GRP_GLOBAL__'
/* HP_OVPN_GRP_UI global */ o = s.taboption('routing', form.Flag, 'hp_ovpn_groups', '多个 OpenVPN 自动测速组',
			'按内容分开用不同的 OpenVPN 节点：例如 AI / 对 IP 敏感的网站走「家宽」，YouTube 走「视频」，备用走本地「双跳」。' +
			'分流规则的节点里选「OpenVPN 自动测速组-家宽 / -视频 / -双跳」。每组按<b>订阅</b>或<b>名称关键字</b>挑节点，两样都不填 = 其它组挑剩下的 OpenVPN 节点。' +
			'某组关掉或一个节点都没挑到时，用到它的规则自动改用「OpenVPN 自动测速组」（全部 OpenVPN 节点），不会断。改完点「保存并应用」。默认开。');
		o.default = '1';
		o.rmempty = false;

		[ 1, 2, 3 ].forEach(function(i) {
			var dn = [ '家宽', '视频', '双跳' ][i - 1];
			var dk = [ '', 'YT YouTube 油管 视频', '纯净# 速度# 稳定# 在线# 评分# 延迟#' ][i - 1];
			var dd = [ '默认空 = 其它两组挑剩下的（例如 CFNext 家宽订阅里的 OpenVPN）', '默认 YT YouTube 油管 视频（YouTube 列表的节点名带 YT）', '默认 纯净# 速度# 稳定# 在线# 评分# 延迟#（本地双跳订阅的节点名都带这些）' ][i - 1];
			o = s.taboption('routing', form.Flag, 'hp_ovpn_g' + i + '_on', '测速组 ' + i + '：开',
				'关掉后分流规则里的「OpenVPN 自动测速组-' + (uci.get('homeproxy', 'config', 'hp_ovpn_g' + i + '_name') || dn) + '」暂按全部 OpenVPN 节点。');
			o.default = '1';
			o.rmempty = false;
			o.depends('hp_ovpn_groups', '1');

			o = s.taboption('routing', form.Value, 'hp_ovpn_g' + i + '_name', '测速组 ' + i + '：名称',
				'显示成「OpenVPN 自动测速组-名称」，Clash 面板里的组名是「OpenVPN自动测速组-名称」。');
			o.placeholder = dn;
			o.depends({ hp_ovpn_groups: '1', ['hp_ovpn_g' + i + '_on']: '1' });

			o = s.taboption('routing', form.MultiValue, 'hp_ovpn_g' + i + '_sub', '测速组 ' + i + '：按订阅挑',
				'选中的订阅里的 OpenVPN 节点都放进这一组（和下面的关键字是「或」的关系）。');
			(uci.get('homeproxy', 'subscription', 'subscription_url') || []).forEach(function(u) {
				var t; try { var x = new URL(u); t = x.hash ? decodeURIComponent(x.hash.slice(1)) : x.hostname + (x.pathname.length > 1 ? x.pathname.slice(0, 24) : ''); } catch (e) { return; }
				o.value(hp.calcStringMD5(u.replace(/#.*$/, '')), t);
			});
			var hpOrigTransformChoices = o.transformChoices;
			o.transformChoices = function() { return hpOrigTransformChoices.call(this) || {}; };
			o.placeholder = '不按订阅';
			o.depends({ hp_ovpn_groups: '1', ['hp_ovpn_g' + i + '_on']: '1' });

			o = s.taboption('routing', form.Value, 'hp_ovpn_g' + i + '_kw', '测速组 ' + i + '：按名称关键字挑',
				'节点名里含有其中任意一个就放进这一组，空格分隔，不分大小写。' + dd + '。填 - 表示不按关键字。');
			o.placeholder = dk || '不按关键字';
			o.depends({ hp_ovpn_groups: '1', ['hp_ovpn_g' + i + '_on']: '1' });
		});

		
__HP_OVPN_GRP_GLOBAL__
  if ! grep -Fq 'HP_OVPN_GRP_UI global' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-grp-global.txt" || fail 'client.js 的路由设置锚点不匹配（OpenVPN 多个测速组）'
  fi
  # 已存在旧的 OpenVPN 测速组控件时，也要补上空订阅列表修复。
  if ! grep -Fq 'hpOrigTransformChoices' "$WORK/client.js"; then
    cat > "$WORK/ovpn-empty-choices.js" <<'__HP_OVPN_EMPTY_CHOICES__'
var hpOrigTransformChoices = o.transformChoices;
o.transformChoices = function() { return hpOrigTransformChoices.call(this) || {}; };
__HP_OVPN_EMPTY_CHOICES__
    insert_before_file "$WORK/client.js" "o.placeholder = '不按订阅';" "$WORK/ovpn-empty-choices.js" || fail 'OpenVPN 订阅控件空列表修复锚点不匹配'
  fi

  # HP_OVPN_BAK_UI：每个 OpenVPN 测速组可单独选「备用节点」（挂了先切备用节点，再退回主节点）
  # 旧版（下拉勾选框）备用节点选项：先整块删掉，换成和「独立测速组」同款的卡片 / 双栏选择器
  if grep -Fq 'HP_OVPN_BAK_UI global' "$WORK/client.js"; then
    _t="$WORK/bak-old.$$"
    awk 'index($0, "/* HP_OVPN_BAK_UI global */") == 1 { skip = 1 } skip { if ($0 == "\t\t});") skip = 0; next } { print } END { if (skip) exit 49 }' "$WORK/client.js" > "$_t" || { rm -f "$_t"; fail 'client.js：旧版备用节点选项没找全，无法升级'; }
    cat "$_t" > "$WORK/client.js"; rm -f "$_t"
  fi
  cat > "$WORK/ovpn-bak-global.txt" <<'__HP_OVPN_BAK_GLOBAL__'
/* HP_OVPN_BAK2 global */ [ 1, 2, 3 ].forEach(function(i) {
			var o = s.taboption('routing', hp.CBIStaticList, 'hp_ovpn_g' + i + '_bak', '测速组 ' + i + '：备用节点',
				'这里选的节点自成一个备用测速组，和这一组的 OpenVPN 一起测速、谁快走谁（不再是全挂才顶上）；两个组都连不上，才退回主节点（规则里关了「退回主节点」就只在两组之间选）。可以选任意节点，建议选 MASQUE。同样受「隧道节点上限」限制。不选 = 照旧直接退回主节点。');
			Object.keys(proxy_nodes).forEach(function(k) { o.value(k, proxy_nodes[k]); });
			o.rmempty = true;
			o.retain = true;
			o.depends({ hp_ovpn_groups: '1', ['hp_ovpn_g' + i + '_on']: '1' });
		});
__HP_OVPN_BAK_GLOBAL__
  if ! grep -Fq 'HP_OVPN_BAK2 global' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-bak-global.txt" || fail 'client.js 的路由设置锚点不匹配（OpenVPN 测速组备用节点）'
  fi
  # HP_OVPN_BAK3：备用节点由卡片选择器直接写 uci；表单保存时原控件不写，避免把刚选的覆盖成空
  cat > "$WORK/ovpn-bak3.txt" <<'__HP_OVPN_BAK3__'
/* HP_OVPN_BAK3 fix */ s.children.filter(function(c) { return /^hp_ovpn_g[1-3]_bak$/.test(c.option || ''); }).forEach(function(c) {
			c.write = function() {};
			c.remove = function() {};
		});

		
__HP_OVPN_BAK3__
  if ! grep -Fq 'HP_OVPN_BAK3 fix' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/ovpn-bak3.txt" || fail 'client.js 的路由设置锚点不匹配（备用节点保存修复）'
  fi
  # HP_RULE_SEL_V1：路由设置里的开关
  cat > "$WORK/rule-sel-ui.txt" <<'__HP_RULE_SEL_UI__'
/* HP_RULE_SEL_UI global */ o = s.taboption('routing', form.Flag, 'hp_rule_sel', 'Clash 面板按规则显示',
			'分流规则的节点选了「OpenVPN 自动测速组」时，Clash 面板里每条规则一张自己的卡片「规则·规则名」（例如「规则·油管视频」）：' +
			'第一个是自动（默认，走法不变），后面是这条规则能用的节点和延迟；点某个节点 = 这条规则固定用它，点回第一个恢复自动，不影响其它规则，重启后还在。不放直连。改完点「保存并应用」。默认开。');
		o.default = '1';
		o.rmempty = false;

		
__HP_RULE_SEL_UI__
  # HP_RULE_SEL_V1：规则里选了 OpenVPN 测速组时，显示「面板卡片里的额外节点」（用 urltest_nodes 存，可不填）
  cat > "$WORK/rule-sel-rule.txt" <<'__HP_RULE_SEL_RULE__'
/* HP_RULE_SEL_UI rule */ (function() {
			if (uci.get('homeproxy', 'config', 'hp_rule_sel') === '0') return;
			var OV = [ 'hp-ovpn-auto', 'hp-ovpn-auto-1', 'hp-ovpn-auto-2', 'hp-ovpn-auto-3' ];
			var nodeOf = function(o, sid) {
				try { var l = o.map.lookupOption('node', sid); var v = l ? l[0].formvalue(l[1]) : null; if (v != null) return v; } catch (e) {}
				return uci.get('homeproxy', sid, 'node');
			};
			var isOv = function(o, sid) { return /^hp-ovpn-auto(-[1-3])?$/.test(nodeOf(o, sid) || ''); };
			var asOptional = function(fn) {
				return function(sid) {
					if (!isOv(this, sid)) return fn.apply(this, arguments);
					var o = this.optional; this.optional = true;
					try { return fn.apply(this, arguments); } finally { this.optional = o; }
				};
			};
			var first = ss.children.filter(function(c) { return c.option === 'urltest_nodes'; })[0];
			if (!first) return;
			OV.forEach(function(v) { first.depends('node', v); });
			first.parse = asOptional(first.parse);
			first.renderWidget = asOptional(first.renderWidget);
			var d = ss.option(form.DummyValue, '_hp_rule_sel_note', '面板卡片里的额外节点');
			d.modalonly = true;
			OV.forEach(function(v) { d.depends('node', v); });
			d.cfgvalue = function() {
				return 'Clash 面板里这条规则有自己的卡片「规则·规则名」：第一个是自动（默认），后面是测速组 / 备用节点里的节点，点哪个就固定用哪个。' +
					'下面的列表<b>可以不填</b>；填了的节点也放进这张卡片里可点（平时不用，不多测速）。';
			};
			d.rawhtml = true;
			ss.children.splice(ss.children.indexOf(first), 0, ss.children.pop());
		})();

		
__HP_RULE_SEL_RULE__
  # 升级：旧版的两段先删掉再插新的（client.js 是在原文件上改的，不删的话重装还是旧的）
  for _m in 'HP_RULE_SEL_UI rule|		})();' 'HP_RULE_SEL_UI global|		o.rmempty = false;'; do
    _k="${_m%%|*}"; _e="${_m#*|}"
    grep -Fq "/* $_k */" "$WORK/client.js" || continue
    _t="$WORK/rule-sel-old.$$"
    awk -v k="/* $_k */" -v e="$_e" 'index($0, k) == 1 { skip = 1 } skip { if ($0 == e) skip = 0; next } { print } END { if (skip) exit 49 }' "$WORK/client.js" > "$_t" || { rm -f "$_t"; fail "client.js：旧版「$_k」没找全，无法升级"; }
    cat "$_t" > "$WORK/client.js"; rm -f "$_t"
  done
  if ! grep -Fq 'HP_RULE_SEL_UI rule' "$WORK/client.js"; then
    # 锚点用代码不用注释：固件里的 client.js 是压缩过的（注释全删、多句挤一行）
    insert_before_file "$WORK/client.js" "s.tab('dashboard'" "$WORK/rule-sel-rule.txt" || fail 'client.js 的分流规则结尾锚点不匹配（面板卡片额外节点）'
  fi
  if ! grep -Fq 'HP_RULE_SEL_UI global' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(]'routing',[[:space:]]*form[.]ListValue,[[:space:]]*'routing_mode'" "$WORK/rule-sel-ui.txt" || fail 'client.js 的路由设置锚点不匹配（按规则显示切换组）'
  fi
  # 另一版的「测速组：备用节点」下拉框（HP_OVPN_BK_UI，选项 hp_ovpn_gN_backup）和卡片选择器重复：删掉，已选的并进 hp_ovpn_gN_bak
  if grep -Fq 'HP_OVPN_BK_UI global' "$WORK/client.js"; then
    _t="$WORK/bk-old.$$"
    awk 'index($0, "/* HP_OVPN_BK_UI global */") == 1 { skip = 1 } skip { if ($0 == "\t\t})();") skip = 0; next } { print } END { if (skip) exit 49 }' "$WORK/client.js" > "$_t" || { rm -f "$_t"; fail 'client.js：重复的备用节点下拉框没找全，无法删除'; }
    cat "$_t" > "$WORK/client.js"; rm -f "$_t"
  fi
  if grep -Fq 'HP_OVPN_BK_UI rule' "$WORK/client.js"; then
    _t="$WORK/bk-old.$$"
    awk 'index($0, "/* HP_OVPN_BK_UI rule */") == 1 { skip = 1 } skip { if ($0 == "\t\t});") skip = 0; next } { print } END { if (skip) exit 49 }' "$WORK/client.js" > "$_t" || { rm -f "$_t"; fail 'client.js：重复的备用节点说明没找全，无法删除'; }
    cat "$_t" > "$WORK/client.js"; rm -f "$_t"
  fi
  if [ -z "${HPL_ROOT:-}" ] && command -v uci >/dev/null 2>&1; then
    for _i in 1 2 3; do
      _old=$(uci -q get homeproxy.config.hp_ovpn_g${_i}_backup) || _old=''
      [ -n "$_old" ] || continue
      if [ -z "$(uci -q get homeproxy.config.hp_ovpn_g${_i}_bak)" ]; then
        for _v in $_old; do uci -q add_list homeproxy.config.hp_ovpn_g${_i}_bak="$_v"; done
      fi
      uci -q delete homeproxy.config.hp_ovpn_g${_i}_backup
      _bkmig=1
    done
    [ -z "${_bkmig:-}" ] || uci -q commit homeproxy
  fi
  cat > "$WORK/ovpn-bak-rule.txt" <<'__HP_OVPN_BAK_RULE__'
/* HP_OVPN_BAK_UI rule */ ss.children.filter(function(c) { return c.option === 'hp_ovpn_fallback'; }).forEach(function(c) {
			c.description = '开（默认）：OpenVPN 都连不上时这条规则的流量改走主节点，不断网（第一次切换要等十几秒，之后 2 分钟内直接走主节点）。关：只走 OpenVPN。选了「OpenVPN 自动测速组-家宽 / -视频 / -双跳」且在「路由设置 → 测速组：备用节点」里选了备用节点时：OpenVPN 全挂先切备用节点，备用节点也都不通才走主节点；这里关掉则只走 OpenVPN + 备用节点。';
		});
		ss.children.filter(function(c) { return c.option === '_hp_ovpn_count'; }).forEach(function(c) {
			var old = c.cfgvalue;
			c.cfgvalue = function() {
				var r = old.apply(this, arguments), G = function(k) { return uci.get('homeproxy', 'config', k); }, p = [];
				if (typeof r !== 'string' || r.indexOf('当前没有 OpenVPN 节点') === 0) return r;
				[ 1, 2, 3 ].forEach(function(i) {
					var n = L.toArray(G('hp_ovpn_g' + i + '_bak')).length;
					if (n) p.push((G('hp_ovpn_g' + i + '_name') || [ '家宽', '视频', '双跳' ][i - 1]) + ' ' + n + ' 个');
				});
				return r + (p.length ? '；备用节点：' + p.join('，') : '；备用节点：未设置（挂了直接退回主节点）');
			};
		});
		
__HP_OVPN_BAK_RULE__
  if ! grep -Fq 'HP_OVPN_BAK_UI rule' "$WORK/client.js"; then
    insert_before_file_regex "$WORK/client.js" "so[[:space:]]*=[[:space:]]*ss[.]option[(]hp[.]CBIStaticList,[[:space:]]*'urltest_nodes'" "$WORK/ovpn-bak-rule.txt" || fail 'client.js 的分流规则选项锚点不匹配（OpenVPN 测速组备用节点）'
  fi

  # Client page: add one self-contained dual-pane URLTest pool UI.
  if ! grep -Fq 'HP ipv4-only domain list UI' "$WORK/client.js"; then
    insert_before_file "$WORK/client.js" "s.tab('tailscale'," "$WORK/ipv4-domain-ui-insert.txt" || fail 'client.js 的双栈/仅 IPv4 域名列表插入点不匹配'
  fi

  if ! grep -Fq "'require homeproxy-urltest-selector as hpUrltestSelector';" "$WORK/client.js"; then
    replace_once "$WORK/client.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-urltest-selector as hpUrltestSelector';" || fail 'client.js 的模块依赖锚点不匹配'
  fi
  if ! grep -Fq 'hpUrltestSelector.fixNodeLabels(proxy_nodes' "$WORK/client.js"; then
    insert_before_regex "$WORK/client.js" "m[[:space:]]*=[[:space:]]*new[[:space:]]+form[.]Map[(]" 'void hpUrltestSelector.fixNodeLabels(proxy_nodes, data[0]), ' || fail 'client.js 的 form.Map 锚点不匹配（节点真实协议显示）'
  fi
  if ! grep -Fq 'hpUrltestSelector.attach(node, data[0], m, proxy_nodes, hp.calcStringMD5)' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "return m\.render\(\)\.then\([^{}]*=>[[:space:]]*\{" ' hpUrltestSelector.attach(node, data[0], m, proxy_nodes, hp.calcStringMD5);' || fail 'client.js 的 render 箭头回调锚点不匹配'
  fi

  # Node page: per-subscription controls, week chips, batch selection and background update.
  if ! grep -Fq "'require homeproxy-node-extras as hpNodeExtras';" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-node-extras as hpNodeExtras';" || fail 'node.js 的模块依赖锚点不匹配'
  fi
  # HP_NODE_REALTYPE：sing-box JSON 订阅（含本地双跳订阅）的节点统一存成 masque 类型，节点列表里改显示真实协议 + 节点名
  cat > "$WORK/node-realtype.txt" <<'__HP_NODE_REALTYPE__'
/* HP_NODE_REALTYPE */ s.children.filter(function(c) { return c.option === 'type'; }).forEach(function(c) { c.textvalue = function(sid) {
		var t = uci.get('homeproxy', sid, 'type');
		if (t !== 'masque') return form.ListValue.prototype.textvalue.apply(this, arguments);
		var j = uci.get('homeproxy', sid, 'masque_json'), x = j ? '' : 'masque';
		if (j) { try { x = String(JSON.parse(j).type || ''); } catch (e) { x = ''; } }
		var names = { 'openvpn-client': 'OpenVPN', 'openvpn-server': 'OpenVPN', vless: 'VLESS', vmess: 'VMess', trojan: 'Trojan',
			shadowsocks: 'Shadowsocks', hysteria: 'Hysteria', hysteria2: 'Hysteria2', tuic: 'TUIC', anytls: 'AnyTLS', socks: 'Socks', http: 'HTTP',
			wireguard: 'WireGuard', warp: 'WARP', awg: 'AmneziaWG', amneziawg: 'AmneziaWG', tailscale: 'Tailscale', 'masque-client': 'MASQUE', masque: 'MASQUE' };
		var n = names[x] || x || 'MASQUE';
		return '%h'.format(n);
	}; });
	
__HP_NODE_REALTYPE__
  if ! grep -Fq 'HP_NODE_REALTYPE' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]option[(][[:space:]]*form[.]Value,[[:space:]]*'address',[[:space:]]*_[(]'Address'[)][)];" "$WORK/node-realtype.txt" || fail 'node.js 的节点类型显示锚点不匹配（真实协议显示）'
  fi
  # HP_NODE_LABEL_TABLE_V1：列表显示订阅别名，地址仅在编辑窗口显示，节点配置不变。
  if grep -Fq "return '%h'.format(lb ? n + ' · ' + lb : n);" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "return '%h'.format(lb ? n + ' · ' + lb : n);" "return '%h'.format(n);" || fail '节点真实类型显示升级失败'
  fi
  if ! grep -Fq 'HP_NODE_LABEL_TABLE_V1' "$WORK/node.js"; then
    cat > "$WORK/node-label-table.txt" <<'__HP_NODE_LABEL_TABLE__'
/* HP_NODE_LABEL_TABLE_V1 */ s.children.forEach(function(c) {
  if (c.option === 'label') c.modalonly = false;
  else if (c.option === 'address') c.modalonly = true;
});
__HP_NODE_LABEL_TABLE__
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]option[(][[:space:]]*form[.]Value,[[:space:]]*'port',[[:space:]]*_[(]'Port'[)][)];" "$WORK/node-label-table.txt" || fail '节点列表别名显示锚点不匹配'
  fi
  # HP_CHAIN_STABLE_UI：节点 → 订阅 页里「本地双跳订阅（http://127.0.0.1/hp-chain?...）」的稳定节点选项
  cat > "$WORK/chain-stable-ui.txt" <<'__HP_CHAIN_STABLE_UI__'
/* HP_CHAIN_STABLE_UI */ o = s.taboption('subscription', form.ListValue, 'hp_chain_stable', '本地双跳订阅：稳定节点优先',
		'只对 http://127.0.0.1/hp-chain?... 这种本地双跳订阅生效。按 VPNGate 列表里的<b>运行时长</b>（45%）、<b>纯净度</b>（35%）、<b>速度</b>（20%）综合打分选落地，运行时长越长越不容易突然下线。<br/>' +
		'关（默认）：保持订阅地址里的榜单（如 list=clean,speed）。追加：先放一份「🛡稳定」榜，再接原来的榜单。只用稳定榜：只要稳定榜（节点最少、最省内存）。<br/>' +
		'订阅地址里写了 stable=… / minup=… 时以订阅地址为准。改完点「保存当前设置」再更新这个订阅。');
	o.value('off', '关');
	o.value('add', '追加稳定榜（放最前）');
	o.value('only', '只用稳定榜');
	o.default = 'off';

	o = s.taboption('subscription', form.Value, 'hp_chain_minup', '稳定榜：最短运行天数',
		'这次连续运行不到这么多天的服务器不要（不够 n 个时自动放宽到 1 天、再到不限）。默认 2，范围 0-60。');
	o.datatype = 'range(0,60)';
	o.placeholder = '2';
	o.depends({ hp_chain_stable: 'off', '!reverse': true });

	o = s.taboption('subscription', form.Value, 'hp_chain_minclean', '稳定榜：最低纯净度',
		'默认 50。填 0 不限：会选上 219.100.37.x（筑波大学官方 public-vpn）这类运行 40 多天的节点，非常稳，但纯净 40、被标为代理，AI 网站可能拒绝。');
	o.datatype = 'range(0,100)';
	o.placeholder = '50';
	o.depends({ hp_chain_stable: 'off', '!reverse': true });

	o = s.taboption('subscription', form.Value, 'hp_chain_per24', '稳定榜：同一网段最多几台',
		'同一 /24 网段的服务器通常一起掉线，限制数量能分散风险。默认 2，范围 1-10。');
	o.datatype = 'range(1,10)';
	o.placeholder = '2';
	o.depends({ hp_chain_stable: 'off', '!reverse': true });

	
__HP_CHAIN_STABLE_UI__
  if ! grep -Fq 'HP_CHAIN_STABLE_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/chain-stable-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（本地双跳订阅稳定节点选项）'
  fi
  # HP_CHAIN_LIST_UI：本地双跳订阅的榜单 / 国家 / 每份几名 / 最高风险 / 纯净住宅（订阅地址里写了的以订阅地址为准）
  cat > "$WORK/chain-list-ui.txt" <<'__HP_CHAIN_LIST_UI__'
/* HP_CHAIN_LIST_UI */ o = s.taboption('subscription', form.MultiValue, 'hp_chain_list', '本地双跳订阅：榜单',
		'订阅地址只写 <code>http://127.0.0.1/hp-chain</code> 时，按这里的设置挑 OpenVPN 落地；订阅地址里写了 list=… / cc=… / n=… 的，以订阅地址为准。' +
		'每份榜单各取前 n 名，重复的只建一次。<br/>纯净=纯净度最高；在线=这次连续运行最久（不容易突然下线）；稳定=在线时长 45% + 纯净 35% + 速度 20% 综合。改完点「保存当前设置」再更新订阅。');
	o.value('clean', '🧼 纯净度榜');
	o.value('uptime', '⏱ 在线时长榜');
	o.value('stable', '🛡 稳定榜（在线+纯净+速度）');
	o.value('speed', '⚡ 速度榜');
	o.value('score', '🏆 综合评分榜');
	o.value('ping', '📶 延迟榜');
	o.placeholder = '纯净度榜 + 速度榜（默认）';
	o.cfgvalue = function(sid) { var v = uci.get('homeproxy', sid, 'hp_chain_list'); return v ? String(v).split(/[ ,]+/).filter(function(x) { return x; }) : null; };
	o.write = function(sid, v) { return uci.set('homeproxy', sid, 'hp_chain_list', L.toArray(v).join(',')); };

	o = s.taboption('subscription', form.Value, 'hp_chain_cc', '本地双跳订阅：国家',
		'两位国家代码，逗号分隔，例如 JP,KR（多个国家时轮流取）。空 = 不限。');
	o.placeholder = 'JP,KR';

	o = s.taboption('subscription', form.Value, 'hp_chain_n', '本地双跳订阅：每份榜单取几名',
		'默认 6，范围 1-30。落地总数 ≈ 榜单份数 × n（去重后更少），每个 OpenVPN 节点都占内存，AC42U 建议总数不超过 12。');
	o.datatype = 'range(1,30)';
	o.placeholder = '6';

	o = s.taboption('subscription', form.Value, 'hp_chain_maxrisk', '本地双跳订阅：最高风险值',
		'boat 列表里每台服务器的风险值（= 100 − 纯净度）：0 = 纯净 100，45 = 纯净 55，60 = 纯净 40（被标为代理）。填 30 ≈ 只要纯净 100 的；空 = 不限。对所有榜单生效，筛完一个不剩时自动忽略。');
	o.datatype = 'range(0,100)';
	o.placeholder = '不限';

	o = s.taboption('subscription', form.Flag, 'hp_chain_clean', '本地双跳订阅：只要纯净住宅',
		'只要没被标成代理 / 机房、纯净度 50 以上的服务器。');
	o.default = '0';

	
__HP_CHAIN_LIST_UI__
  if ! grep -Fq 'HP_CHAIN_LIST_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/chain-list-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（本地双跳订阅榜单选项）'
  fi
  # HP_CHAIN_IPQ_UI：boat 列表不通、改用 vpngate.net 官方列表时，本机用 ip-api 补纯净度
  cat > "$WORK/chain-ipq-ui.txt" <<'__HP_CHAIN_IPQ_UI__'
/* HP_CHAIN_IPQ_UI */ o = s.taboption('subscription', form.ListValue, 'hp_chain_ipq', '本地双跳订阅：本机纯净度检测',
		'boat 列表打不开时会改用 vpngate.net 官方列表，那份列表<b>没有纯净度</b>，纯净度榜、最高风险值、只要纯净住宅都会失效。' +
		'打开后路由器自己向 ip-api.com 查这些服务器是不是机房 / VPN 公司 / 代理，算出纯净度（结果存在路由器上，几天内不重复查）。<br/>' +
		'只补缺的（默认）：只给没有纯净度的服务器查；全部重测：boat 给了纯净度也用本机结果；关：不查。');
	o.value('auto', '只补缺的（默认）');
	o.value('always', '全部重测');
	o.value('off', '关');
	o.default = 'auto';

	o = s.taboption('subscription', form.Value, 'hp_chain_ipq_days', '本机纯净度：结果保留几天',
		'同一台服务器几天内不重复查。默认 3，范围 1-30。');
	o.datatype = 'range(1,30)';
	o.placeholder = '3';
	o.depends({ hp_chain_ipq: 'off', '!reverse': true });

	
__HP_CHAIN_IPQ_UI__
  if ! grep -Fq 'HP_CHAIN_IPQ_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/chain-ipq-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（本机纯净度检测）'
  fi
  # HP_CLASH_YAML_UI：订阅设置里的 Clash / Mihomo YAML 导入开关
  cat > "$WORK/clash-yaml-ui.txt" <<'__HP_CLASH_YAML_UI__'
/* HP_CLASH_YAML_UI */ o = s.taboption('subscription', form.Flag, 'hp_clash_yaml', '导入 Clash / Mihomo 订阅',
		'订阅返回的是 Clash / Mihomo 配置（YAML，例如 CFNext 家宽订阅 …/woo/sub/clash）时也能导入：VLESS / VMess / Trojan / SS / Hysteria2 / TUIC 变成普通节点，OpenVPN / WireGuard 变成隧道节点。' +
		'写了 dialer-proxy（前置）的 OpenVPN 会自动经本订阅的普通节点组成的「隧道前置」测速组出去，和本地双跳订阅一样。策略组和分流规则不导入，用 HomeProxy 自己的「OpenVPN 自动测速组」、节点组代替。默认开。');
	o.default = '1';
	o.rmempty = false;

	o = s.taboption('subscription', form.Flag, 'hp_clash_udp_chain', 'Clash 订阅：经前置的 UDP 节点也导入',
		'CF 前置一般只转发 TCP，经前置的 UDP OpenVPN（例如 CFNext 的 XX-5）连不上，默认跳过。确定前置能转 UDP 时再打开。');
	o.default = '0';
	o.rmempty = false;
	o.depends('hp_clash_yaml', '1');

	
__HP_CLASH_YAML_UI__
  if ! grep -Fq 'HP_CLASH_YAML_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/clash-yaml-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（Clash YAML 导入开关）'
  fi
  # HP_CHAIN_FRONT_UI：本地双跳订阅的前置订阅列表、前置排除、前置更新方式
  cat > "$WORK/chain-front-ui.txt" <<'__HP_CHAIN_FRONT_UI__'
/* HP_CHAIN_FRONT_UI */ o = s.taboption('subscription', form.DynamicList, 'front', '本地双跳订阅：前置订阅',
		'本地双跳订阅（http://127.0.0.1/hp-chain?...）用的 CF 前置订阅，一行一个，可写成 名称|订阅地址。删掉一行就不再用这个前置。');
	o.ucisection = 'hp_chain';

	o = s.taboption('subscription', form.Value, 'hp_chain_front_exclude', '本地双跳订阅：前置排除（名称关键字）',
		'名字或地址含这些关键字的前置订阅直接跳过、不下载，例如 CFAPEX1.3 CFAPEX1.6 NZN。空格或逗号分隔。');
	o.placeholder = 'CFAPEX1.3 CFAPEX1.6 NZN';

	o = s.taboption('subscription', form.ListValue, 'hp_chain_front_mode', '本地双跳订阅：前置更新方式',
		'一直用缓存：前置节点只在第一次（或新加的前置订阅）下载一次，之后每次更新只拉 boat / VPNGate 列表换 OpenVPN 落地；适合前置优选域名已经由 DNS 优选维护的情况，前置节点不变、也不耗前置的请求额度。想重新下载前置时临时切回「自动」更新一次。');
	o.value('auto', '自动（手动 / 定时更新重新下载，自动补充时用缓存）');
	o.value('cache', '一直用缓存（只更新 boat 列表）');
	o.default = 'auto';

	
__HP_CHAIN_FRONT_UI__
  if ! grep -Fq 'HP_CHAIN_FRONT_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/chain-front-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（本地双跳订阅前置选项）'
  fi
  # HP_CHAIN_FRONT_FMT_UI：前置订阅换格式 / 换 UA 重试
  cat > "$WORK/chain-front-fmt-ui.txt" <<'__HP_CHAIN_FRONT_FMT_UI__'
/* HP_CHAIN_FRONT_FMT_UI */ o = s.taboption('subscription', form.Flag, 'hp_chain_front_fallback', '本地双跳订阅：前置换格式重试',
		'前置订阅下载回来认不出节点时，依次换成 Clash、Shadowrocket、浏览器的身份再下载一次。能认：sing-box JSON、Clash / Mihomo YAML、' +
		'VLESS / VMess / Trojan / SS / Hysteria2 / TUIC / AnyTLS 分享链接（含 Base64）。记住上次成功的方式，下次直接用。服务器连不上时不会反复重试。默认开。');
	o.default = '1';
	o.rmempty = false;

	o = s.taboption('subscription', form.Value, 'hp_chain_front_ua', '本地双跳订阅：前置自定义 UA',
		'某个前置订阅只认特定客户端时填，例如 <code>clash.meta</code>、<code>v2rayN/6.45</code>。空 = 自动。');
	o.placeholder = '自动';

	
__HP_CHAIN_FRONT_FMT_UI__
  if ! grep -Fq 'HP_CHAIN_FRONT_FMT_UI' "$WORK/node.js"; then
    insert_before_file_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s[.]taboption[(][[:space:]]*'subscription',[[:space:]]*form[.]Button,[[:space:]]*'_save_subscriptions'" "$WORK/chain-front-fmt-ui.txt" || fail 'node.js 的订阅设置锚点不匹配（前置换格式重试）'
  fi
  if ! grep -Fq 'hpNodeExtras.addSubscriptionControls(s, subinfo);' "$WORK/node.js"; then
    insert_before_regex "$WORK/node.js" "o[[:space:]]*=[[:space:]]*s\.taboption\([[:space:]]*'subscription',[[:space:]]*form\.Button,[[:space:]]*'_remove_subscriptions'" 'hpNodeExtras.addSubscriptionControls(s, subinfo);' || fail 'node.js 的订阅设置插入点不匹配'
  fi
  # 原版“移除 N 个节点”按钮删的是【所有订阅】的节点，却紧挨在最后一个订阅下面，容易误以为只删这个订阅。
  if grep -Fq "_('Remove %s nodes').format(subnodes.length)" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "_('Remove %s nodes').format(subnodes.length)" "'移除全部订阅的节点（所有订阅合计 %s 个）'.format(subnodes.length)" || fail 'node.js 移除全部订阅节点按钮文字替换失败'
  fi
  if ! grep -Fq "fs.exec_direct('/etc/homeproxy/scripts/update_subscriptions.uc')" "$WORK/node.js"; then :; else
    replace_once "$WORK/node.js" "fs.exec_direct('/etc/homeproxy/scripts/update_subscriptions.uc')" 'hpNodeExtras.startAllUpdate()' || fail 'node.js 的总订阅更新入口不匹配'
  fi
  # Part 4: replace the silent-failing share-link importer; tolerate duplicate / invalid subscription URLs.
  if ! grep -Fq 'hpNodeExtras.installLinkImport(' "$WORK/node.js"; then
    insert_before_regex "$WORK/node.js" "ss\.renderSectionAdd[[:space:]]*=[[:space:]]*function" 'hpNodeExtras.installLinkImport(ss, data[0], features, parseShareLink, hp.calcStringMD5);' || fail 'node.js 的导入分享链接接管点不匹配'
  fi
  if grep -Fq 'const url=new URL(suburl);' "$WORK/node.js"; then
    replace_once "$WORK/node.js" 'const url=new URL(suburl);' 'let url;try{url=new URL(suburl);}catch(e){continue;}' || fail 'node.js 订阅 URL 容错替换失败'
  elif grep -Fq 'const url = new URL(suburl);' "$WORK/node.js"; then
    replace_once "$WORK/node.js" 'const url = new URL(suburl);' 'let url; try { url = new URL(suburl); } catch (e) { continue; }' || fail 'node.js 订阅 URL 容错替换失败'
  fi
  if grep -Fq "subinfo.some((i)=>i.hash===urlhash)" "$WORK/node.js" || grep -Fq "subinfo.some((i) => i.hash === urlhash)" "$WORK/node.js"; then
    :  # 已去重（重复安装时不要再叠加一层判断）
  elif grep -Fq "subinfo.push({'hash':urlhash,'title':title});" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "subinfo.push({'hash':urlhash,'title':title});" "if(!subinfo.some((i)=>i.hash===urlhash))subinfo.push({'hash':urlhash,'title':title});" || fail 'node.js 重复订阅去重替换失败'
  elif grep -Fq "subinfo.push({ 'hash': urlhash, 'title': title });" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "subinfo.push({ 'hash': urlhash, 'title': title });" "if (!subinfo.some((i) => i.hash === urlhash)) subinfo.push({ 'hash': urlhash, 'title': title });" || fail 'node.js 重复订阅去重替换失败'
  fi
  # Update-all failure: the toast already shows the error; map.reset() re-rendered every grid (page freeze).
  HP_ALL_RELOAD_OLD="hpNodeExtras.startAllUpdate().then((res)=>{return location.reload();})"
  if grep -Fq -- "$HP_ALL_RELOAD_OLD" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "$HP_ALL_RELOAD_OLD" "hpNodeExtras.startAllUpdate().then((res)=>{})" || fail 'node.js 更新全部订阅后的刷新替换失败'
  fi
  HP_ALL_CATCH_OLD="catch((err)=>{ui.addNotification(null,E('p',_('An error occurred during updating subscriptions: %s').format(err)));return this.map.reset();});"
  if grep -Fq -- "$HP_ALL_CATCH_OLD" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "$HP_ALL_CATCH_OLD" "catch((err)=>{console.error('[homeproxy-ui] update all',err);});" || fail 'node.js 更新全部订阅的错误处理替换失败'
  fi
  if ! grep -Fq 'hpNodeExtras.attach(root, data[0], m);' "$WORK/node.js"; then
    replace_once "$WORK/node.js" 'return m.render();' 'return m.render().then((root) => { hpNodeExtras.attach(root, data[0], m); return root; });' || fail 'node.js 的页面 render 锚点不匹配'
  fi

  # Generator: combine manually selected nodes with deterministic per-subscription samples.
  if ! grep -Fq "import { md5 } from 'digest';" "$WORK/generate_client.uc"; then
    replace_once "$WORK/generate_client.uc" "'use strict';" "'use strict';\nimport { md5 } from 'digest';" || fail 'generate_client.uc 缺少 use strict 锚点'
  fi
  if ! grep -Fq 'direct_ipv4_domain_list, proxy_ipv4_domain_list' "$WORK/generate_client.uc"; then
    replace_once "$WORK/generate_client.uc" 'dns_default_strategy, direct_domain_list, proxy_domain_list;' 'dns_default_strategy, direct_domain_list, proxy_domain_list, direct_ipv4_domain_list, proxy_ipv4_domain_list;' || fail '生成器 IPv4 域名变量声明不匹配'
  fi
  if ! grep -Fq 'HP ipv4-only domain list load' "$WORK/generate_client.uc"; then
    insert_before_file_regex "$WORK/generate_client.uc" 'const proxy_mode' "$WORK/ipv4-domain-generator-read.txt" || fail 'generate_client.uc 的域名列表读取插入点不匹配'
  fi
  hp_ipv4_v3_migrate "$WORK/generate_client.uc" || fail '生成器仅IPv4旧块迁移失败'
  for hp_lv in direct_domain_list proxy_domain_list direct_ipv4_domain_list proxy_ipv4_domain_list; do
    hp_list_filter "$WORK/generate_client.uc" "$hp_lv" || fail "生成器域名列表清洗注入失败: $hp_lv"
  done
  if ! grep -Fq 'HP_PROXY_IPV4_DNS_V3 ' "$WORK/generate_client.uc"; then
    insert_after_file "$WORK/generate_client.uc" "config.dns.final = 'main-dns';" "$WORK/ipv4-domain-dns-insert.txt" || fail '生成器 DNS IPv4-only 规则插入失败'
  fi
  if ! grep -Fq 'HP ipv4-only route sets' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" '/* Application based routing rules */' "$WORK/ipv4-domain-rulesets-insert.txt" || fail '生成器 IPv4-only route-set 插入失败'
  fi
  if ! grep -Fq 'HP_PROXY_IPV4_ROUTE_V3 ' "$WORK/generate_client.uc"; then
    insert_after_file "$WORK/generate_client.uc" '/* Routing rules */' "$WORK/ipv4-domain-route-insert.txt" || fail '生成器 IPv4-only 路由规则插入失败'
  fi

  # HP_RULESET_V2：规则集合并增强进已有规则（不新建独立条目），生成器读 hp_rs_url
  if ! grep -Fq 'HP_RULESET_V2' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" 'if (!length(all_tags))' "$WORK/hp-ruleset-generator.txt" || fail '生成器规则集合并增强插入失败'
  fi
  # HP_RULESET_UPDATE_1D：远程规则集显式每日更新（24h）。上游 add_remote 原本
  # 不写 update_interval，靠核心默认 1d；显式写死，避免核心默认变化后不更新。
  # 仓库每日北京时间 07:30 构建，核心每 24h 经主组拉取，失败保留 cache_file 旧集。
  if ! grep -Fq 'HP_RULESET_UPDATE_1D' "$WORK/generate_client.uc"; then
    awk '
      /const add_remote = \(tag, format, url\) => \{/ { in_fn = 1 }
      in_fn && !done && $0 ~ /^[ \t]*url[ \t]*$/ {
        sub(/url[ \t]*$/, "url,"); print;
        print "\t\t\t\tupdate_interval: '\''1d'\'' /* HP_RULESET_UPDATE_1D 每日更新 */";
        done = 1; in_fn = 0; next
      }
      { print }
      END { if (!done) exit 43 }
    ' "$WORK/generate_client.uc" > "$WORK/generate_client.rsupd" || fail '生成器规则集每日更新间隔注入失败'
    mv "$WORK/generate_client.rsupd" "$WORK/generate_client.uc"
  fi
  grep -Fq 'HP_RULESET_UPDATE_1D' "$WORK/generate_client.uc" || fail '生成器规则集每日更新间隔校验失败'

  if grep -Fq "const main_urltest_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_urltest_nodes'));" "$WORK/generate_client.uc"; then
    replace_once "$WORK/generate_client.uc" "const main_urltest_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_urltest_nodes'));" "let main_urltest_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_urltest_nodes'));" || fail '无法切换 URLTest 节点列表为可合并变量'
  fi
  if ! grep -Fq 'const hp_selector_enabled = uci.get(uciconfig, ucimain' "$WORK/generate_client.uc"; then
    insert_after_file "$WORK/generate_client.uc" "let main_urltest_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_urltest_nodes'));" "$WORK/generator-insert.txt" || fail 'generate_client.uc 的 URLTest 插入锚点不匹配'
  fi

  # Subscription updater: a target hash means update exactly one subscription and preserve all others.
  if ! grep -Fq 'all_subscription_urls = uci.get(uciconfig, ucisubscription' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" "subscription_urls = uci.get(uciconfig, ucisubscription, 'subscription_url') || []," "all_subscription_urls = uci.get(uciconfig, ucisubscription, 'subscription_url') || []," || fail 'update_subscriptions.uc 的订阅 URL 变量锚点不匹配'
  fi
  if ! grep -Fq 'let update_target = ' "$WORK/update_subscriptions.uc"; then
    insert_after_file "$WORK/update_subscriptions.uc" '/* UCI config end */' "$WORK/update-target-insert.txt" || fail 'update_subscriptions.uc 的 UCI 配置结束锚点不匹配'
  fi
  if grep -Fq 'if (length(node_cache[cfg.grouphash]) === 0)' "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" 'if (length(node_cache[cfg.grouphash]) === 0)' 'if (!node_cache[cfg.grouphash] || length(node_cache[cfg.grouphash]) === 0)' || fail '单订阅更新保护条件替换失败'
  fi
  if grep -Fq "if (!cfg.grouphash || (node_cache[cfg.grouphash] && length(node_cache[cfg.grouphash]) === 0))" "$WORK/update_subscriptions.uc"; then
    replace_once "$WORK/update_subscriptions.uc" "if (!cfg.grouphash || (node_cache[cfg.grouphash] && length(node_cache[cfg.grouphash]) === 0))" "if (!cfg.grouphash || !node_cache[cfg.grouphash] || length(node_cache[cfg.grouphash]) === 0)" || fail '其他订阅节点标签保护条件替换失败'
  fi

  # Extend the ACL RPC allowlist for the two fixed IPv4-only domain-list resources.
  RPC_OLD="index(['direct_list', 'proxy_list'], req.args?.type) === -1"
  RPC_NEW="index(['direct_list', 'proxy_list', 'proxy_ipv4_domain_list', 'direct_ipv4_domain_list'], req.args?.type) === -1"
  RPC_OLD_COUNT=$(grep -Fc "$RPC_OLD" "$WORK/luci.homeproxy" || true)
  RPC_NEW_COUNT=$(grep -Fc "$RPC_NEW" "$WORK/luci.homeproxy" || true)
  RPC_CS_COUNT=$(grep -Fc "index(['direct_list', 'proxy_list', 'proxy_ipv4_domain_list', 'direct_ipv4_domain_list', 'customsite'], req.args?.type) === -1" "$WORK/luci.homeproxy" || true)
  if [ "$RPC_OLD_COUNT" = 2 ] && [ "$RPC_NEW_COUNT" = 0 ] && [ "$RPC_CS_COUNT" = 0 ]; then
    replace_literal_count "$WORK/luci.homeproxy" "$RPC_OLD" "$RPC_NEW" 2 || fail 'luci.homeproxy 域名列表 RPC 白名单替换失败'
  elif [ "$RPC_OLD_COUNT" != 0 ] || { [ "$RPC_NEW_COUNT" != 2 ] && [ "$RPC_CS_COUNT" != 2 ]; }; then
    fail 'luci.homeproxy 域名列表 RPC 白名单状态不完整，停止修改'
  fi
  hp_customsite_rpc

  # Keep Clash API reads below the 5-second LuCI polling interval. The 1-second
  # subprocess cutoff can truncate /proxies/main-out on low-power routers.
  RPC_API_OLD='timeout 1 wget -q -O - %s %s 2>"/dev/null"'
  if command -v timeout >/dev/null 2>&1; then
    RPC_API_NEW='timeout 3 wget -q -O - %s %s 2>"/dev/null"'
  else
    RPC_API_NEW='wget -q -O - --timeout=3 %s %s 2>"/dev/null"'
  fi
  if grep -Fq "$RPC_API_OLD" "$WORK/luci.homeproxy"; then
    replace_once "$WORK/luci.homeproxy" "$RPC_API_OLD" "$RPC_API_NEW" || fail 'Clash API 等待时间补丁写入失败'
    say 'RPC：Clash API 请求等待上限已由 1 秒调整为 3 秒'
  elif grep -Fq "$RPC_API_NEW" "$WORK/luci.homeproxy"; then
    say 'RPC：Clash API 请求等待上限已是 3 秒'
  else
    say '警告：当前 RPC 未匹配 Clash API 超时补丁锚点；保留原代码，安装继续'
  fi

  # The global auto-update cron remains responsible for geodata; subscription schedules are per-group.
  if grep -Fq 'update_subscriptions.uc' "$WORK/update_crond.sh"; then
    awk '!index($0, "update_subscriptions.uc") { print }' "$WORK/update_crond.sh" > "$WORK/update_crond.new" || fail 'update_crond.sh 处理失败'
    mv "$WORK/update_crond.new" "$WORK/update_crond.sh"
  fi

  subscription_layer_extend
  masque_layer_extend
  hp_init_nil_log
  hp_init_guard
  hp_init_fast2
  hp_failclosed_files
  hp_init_failclosed_upgrade
  hp_init_v20
  hp_init_v21
  # HP_URLTEST_INTERVAL_30M 面板文案升级：已装旧版 client.js 里 300 秒/可调长说明就地改掉（幂等）
  awk '/hp_ovpn_auto_interval/ { n=8 } n>0 { gsub(/o\.placeholder = '\''300'\'';/, "o.placeholder = '\''1800'\'';"); gsub(/默认 300。/, "统一 1800 秒（30 分钟）。"); n-- } { print }' "$WORK/client.js" > "$WORK/client.ovpn1800" || fail 'OpenVPN 测速间隔面板默认值升级失败'
  cat "$WORK/client.ovpn1800" > "$WORK/client.js"; rm -f "$WORK/client.ovpn1800"
  if grep -Fq '默认 300。' "$WORK/client.js"; then
    replace_once "$WORK/client.js" '几条规则共用一个测速组）。默认 300。' '几条规则共用一个测速组）。统一 1800 秒（30 分钟）测一次、60 分钟没流量停测，省 CF 请求额度；旧的短间隔安装时自动改成 1800，生成配置也统一按 30 分钟。' || fail 'OpenVPN 测速间隔面板说明升级失败'
  fi
  if grep -Fq '默认 30，范围 1-1440。' "$WORK/client.js"; then
    replace_once "$WORK/client.js" '前置优选域名已经由 DNS 优选维护时可以调长，省 CF 请求（每次测速每个前置 1 个请求）。默认 30，范围 1-1440。' '统一 30 分钟测一次、60 分钟没流量停测，省 CF 请求（每次测速每个前置 1 个请求）；旧的短间隔安装时自动改成 30，生成配置也统一按 30 分钟。' || fail '隧道前置测速间隔面板说明升级失败'
  fi
  # HP_URLTEST_ROTATE_V1：urltest 核心只支持单个测速 url，按组轮换分配地址池
  # google/gstatic/youtube/cp.cloudflare 四个 generate_204（lee 要求轮换、不是只用一个）：
  # 生成器里每个 generate_204 出现位置按顺序轮流改写，上游主组/分流组写死的 gstatic 也一并轮换，
  # 不同组用不同地址、单地址被墙/限流不拖垮全部组。按出现序号赋值，重装结果一致（幂等）。
  awk '
    BEGIN { n = split("https://www.google.com/generate_204 https://www.gstatic.com/generate_204 https://www.youtube.com/generate_204 https://cp.cloudflare.com/generate_204", pool, " "); i = 0 }
    {
      line = $0; out = ""
      while (match(line, /https:\/\/(www\.google\.com|www\.gstatic\.com|www\.youtube\.com|cp\.cloudflare\.com)\/generate_204/)) {
        out = out substr(line, 1, RSTART - 1) pool[(i % 4) + 1]; i++
        line = substr(line, RSTART + RLENGTH)
      }
      print out line
    }' "$WORK/generate_client.uc" > "$WORK/generate_client.rot" || fail '生成器测速地址轮换失败'
  mv "$WORK/generate_client.rot" "$WORK/generate_client.uc"

  # Preflight all patched files before replacing any live source.
  grep -Fq "'require homeproxy-theme';" "$WORK/client.js" || fail 'client.js 主题依赖校验失败'
  grep -Fq "'require homeproxy-theme';" "$WORK/node.js" || fail 'node.js 主题依赖校验失败'
  grep -Fq "'require homeproxy-theme';" "$WORK/server.js" || fail 'server.js 主题依赖校验失败'
  grep -Fq "'require homeproxy-theme';" "$WORK/status.js" || fail 'status.js 主题依赖校验失败'
  grep -Fq "'require homeproxy-fastdeps';" "$WORK/node.js" || fail 'node.js 加速模块校验失败'
  grep -Fq 'hpUrltestSelector.attach(node, data[0], m, proxy_nodes, hp.calcStringMD5)' "$WORK/client.js" || fail 'client.js 校验失败'
  grep -Fq 'hpUrltestSelector.fixNodeLabels(proxy_nodes' "$WORK/client.js" || fail 'client.js 真实协议显示未接入'
  grep -Fq 'hpNodeExtras.addSubscriptionControls(s, subinfo);' "$WORK/node.js" || fail 'node.js 订阅控件校验失败'
  grep -Fq 'hpNodeExtras.attach(root, data[0], m);' "$WORK/node.js" || fail 'node.js 批量节点控件校验失败'
  grep -Fq 'hpNodeExtras.installLinkImport(' "$WORK/node.js" || fail 'node.js 导入分享链接接管校验失败'
  grep -Fq 'hp_selector_enabled' "$WORK/generate_client.uc" || fail '生成器抽样逻辑校验失败'
  grep -Fq 'HP_PROXY_IPV4_DNS_V3 ' "$WORK/generate_client.uc" || fail '生成器代理 IPv4 域名规则校验失败'
  grep -Fq 'HP_PROXY_IPV4_ROUTE_V3 ' "$WORK/generate_client.uc" || fail '生成器直连 IPv4 域名规则校验失败'
  grep -Fq 'HP_RULESET_V2' "$WORK/generate_client.uc" || fail '生成器规则集合并增强校验失败'
  for hp_lv in direct_domain_list proxy_domain_list direct_ipv4_domain_list proxy_ipv4_domain_list; do
    grep -Fq "resources/${hp_lv%_domain_list}_list.txt" "$WORK/generate_client.uc" 2>/dev/null || grep -Fq "resources/${hp_lv}.txt" "$WORK/generate_client.uc" || fail "生成器域名列表路径校验失败: $hp_lv"
    grep -Fq "$hp_lv = filter(map($hp_lv" "$WORK/generate_client.uc" || fail "生成器域名列表清洗校验失败: $hp_lv"
  done
  grep -Fq "rule_set: 'proxy-domain'" "$WORK/generate_client.uc" || fail '生成器代理域名列表路由校验失败'
  grep -Fq 'the proxy domain list wins over the China rule sets' "$WORK/generate_client.uc" && fail '生成器代理域名列表靠后路由未清除'
  [ "$(grep -Fc 'proxy_ipv4_domain_list' "$WORK/luci.homeproxy")" -ge 2 ] || fail 'RPC 代理 IPv4 域名白名单校验失败'
  grep -Fq 'all_subscription_urls' "$WORK/update_subscriptions.uc" || fail '单订阅更新过滤校验失败'
  grep -Fq 'update_subscriptions.uc' "$WORK/update_crond.sh" && fail '全局定时任务仍会更新全部订阅，拒绝安装'

  # HP_CORE_FEATURES_CACHE: core_get_features ran `hiddify-core version` inside rpcd on every
  # client/node page load. With the ~100 MB binary on squashfs this blocks the single-threaded
  # rpcd for tens of seconds, so LuCI requests die (XHR aborted / ERR_INCOMPLETE_CHUNKED_ENCODING).
  # Serve a cached result keyed by the binary's size/mtime; refresh it in the background.
  cat > "$WORK/core_version_cached.sh" <<'__HP_CORE_VERSION_CACHED__'
#!/bin/sh
PROG=/usr/bin/hiddify-core
C=/etc/homeproxy/.core-version.cache
L=/var/run/homeproxy/core-version.lock
K=$(ls -lL "$PROG" 2>/dev/null | awk '{print $5"-"$6"-"$7"-"$8}')
if [ -s "$C" ] && [ "$(sed -n 1p "$C")" = "key $K" ]; then
  sed 1d "$C"
  exit 0
fi
mkdir -p /var/run/homeproxy
[ -d "$L" ] && [ -n "$(find "$L" -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir "$L" 2>/dev/null
if [ -x "$PROG" ] && mkdir "$L" 2>/dev/null; then
  ( "$PROG" version > "$C.tmp" 2>/dev/null && grep -q 'version' "$C.tmp" &&
      { echo "key $K"; cat "$C.tmp"; } > "$C.new" && mv "$C.new" "$C"
    rm -f "$C.tmp" "$C.new"; rmdir "$L" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
fi
[ "${1:-}" = wait ] && { while [ -d "$L" ]; do sleep 1; done; [ -s "$C" ] && sed 1d "$C"; exit 0; }
# A stale result (older binary) is better than blocking rpcd.
[ -s "$C" ] && sed 1d "$C"
exit 0
__HP_CORE_VERSION_CACHED__
  HP_FEAT_OLD='const fd = popen(`${PROG} version`);'
  HP_FEAT_NEW="const fd = popen('/etc/homeproxy/scripts/core_version_cached.sh');"
  if grep -Fq -- "$HP_FEAT_OLD" "$WORK/luci.homeproxy"; then
    replace_once "$WORK/luci.homeproxy" "$HP_FEAT_OLD" "$HP_FEAT_NEW" || fail 'luci.homeproxy 核心特性缓存补丁失败'
  fi
  grep -Fq "$HP_FEAT_NEW" "$WORK/luci.homeproxy" || say '警告：luci.homeproxy 未找到 core_get_features 的 hiddify-core version 调用，跳过缓存补丁'
  cp "$WORK/core_version_cached.sh" "$HP_SCRIPT/core_version_cached.sh"
  chmod 0755 "$HP_SCRIPT/core_version_cached.sh"
  # Pre-warm in the background (also runs at every boot via the layer's init script).
  "$HP_SCRIPT/core_version_cached.sh" >/dev/null 2>&1 &


  # HP_NO_QUOTA_PROBE：当前节点即时延迟不再经 Clash /delay 发 HTTP 请求
  # （经 Worker 节点会扣 10W）。只显示已有记录；真延迟由零边缘脚本评分探针给。
  if grep -Fq '/delay?' "$WORK/luci.homeproxy"; then
    awk '
      /const history = proxy \? proxy\.history : null;/ { print "\t\tconst history = proxy ? proxy.history : null; /* HP_NO_QUOTA_PROBE */"; next }
      /\/delay\?/ { print "\t\tlet r = null; /* HP_NO_QUOTA_PROBE: no HTTP delay probe through Worker */"; next }
      { print }' "$WORK/luci.homeproxy" > "$WORK/luci.homeproxy.noquota" || fail 'RPC 即时测速中和失败'
    cat "$WORK/luci.homeproxy.noquota" > "$WORK/luci.homeproxy"
    rm -f "$WORK/luci.homeproxy.noquota"
    say 'RPC：当前节点即时 HTTP 测速已停用（不扣 Worker），延迟看零边缘脚本评分'
  elif ! grep -Fq 'HP_NO_QUOTA_PROBE' "$WORK/luci.homeproxy"; then
    # 上游已无 /delay 即时探针：打标记证明已核查，固件校验认这个标记
    awk 'NR==1 { print; print "/* HP_NO_QUOTA_PROBE: upstream has no /delay HTTP probe; delay from zero-edge score only */"; next } { print }' "$WORK/luci.homeproxy" > "$WORK/luci.homeproxy.noquota" || fail 'RPC 无额度标记失败'
    cat "$WORK/luci.homeproxy.noquota" > "$WORK/luci.homeproxy"
    rm -f "$WORK/luci.homeproxy.noquota"
    say 'RPC：上游已无即时 HTTP 测速探针（不扣 Worker），延迟看零边缘脚本评分'
  fi
  if command -v ucode >/dev/null 2>&1 && ! ucode -c -o "$WORK/luci.homeproxy.dp.ucb" "$WORK/luci.homeproxy" >"$WORK/rpc-dp.log" 2>&1; then
    cat "$WORK/rpc-dp.log" >&2; fail 'luci.homeproxy 语法检查失败，未改动'
  fi
  rm -f "$WORK/luci.homeproxy.dp.ucb" "$WORK/rpc-dp.log"

  hp_ai_video_stage
  hp_customsite_stage
  grep -Fq 'HP_AI_VIDEO_V1' "$WORK/generate_client.uc" || fail '生成器内置 AI/视频代理组校验失败'
  grep -Fq 'HP_CUSTOMSITE_V1' "$WORK/generate_client.uc" || fail '生成器 customsite 直连规则块校验失败'
  hp_netq_stage
  hp_score_stage
  hp_cards_stage
  hp_urltest_interval_stage
  hp_shared_probe_stage
  hp_ech_stage
  hp_resfix_stage

  # Commit patched sources only after preflight passed.
  cp -p "$WORK/client.js" "$VIEW/client.js"
  cp -p "$WORK/node.js" "$VIEW/node.js"
  cp -p "$WORK/server.js" "$VIEW/server.js"
  cp -p "$WORK/status.js" "$VIEW/status.js"
  cp -p "$WORK/generate_client.uc" "$HP_SCRIPT/generate_client.uc"
  cp -p "$WORK/homeproxy.uc" "$HP_SCRIPT/homeproxy.uc"
  cp -p "$WORK/update_subscriptions.uc" "$HP_SCRIPT/update_subscriptions.uc"
  chmod 0755 "$HP_SCRIPT/update_subscriptions.uc"
  cp -p "$WORK/update_crond.sh" "$HP_SCRIPT/update_crond.sh"
  cp -p "$WORK/update_resources.sh" "$HP_SCRIPT/update_resources.sh"
  chmod 0755 "$HP_SCRIPT/update_resources.sh"
  cp -p "$WORK/luci.homeproxy" "$RPC"
  cp -p "$WORK/homeproxy.js" "$RESOURCE/homeproxy.js"
  if [ -x /etc/init.d/rpcd ]; then
    /etc/init.d/rpcd restart >/dev/null 2>&1 && say 'rpcd 已重载 IPv4 域名列表 RPC' || say '警告：rpcd 自动重载失败；请执行 /etc/init.d/rpcd restart'
  fi

  # Restore the exact embedded base theme before linking LuCI pages.
  cp "$WORK/homeproxy-theme.js" "$CUSTOM/homeproxy-theme.js"
  ln -sf '../custom-layer/homeproxy-theme.js' "$RESOURCE/homeproxy-theme.js"
  # Install the two LuCI feature modules. They live beside the existing theme module source.
  cp "$WORK/homeproxy-urltest-selector.js" "$CUSTOM/homeproxy-urltest-selector.js"
  cp "$WORK/homeproxy-node-extras.js" "$CUSTOM/homeproxy-node-extras.js"
  ln -sf '../custom-layer/homeproxy-urltest-selector.js' "$RESOURCE/homeproxy-urltest-selector.js"
  ln -sf '../custom-layer/homeproxy-node-extras.js' "$RESOURCE/homeproxy-node-extras.js"
  cp "$WORK/homeproxy-fastdeps.js" "$CUSTOM/homeproxy-fastdeps.js"
  ln -sf '../custom-layer/homeproxy-fastdeps.js' "$RESOURCE/homeproxy-fastdeps.js"

  # Install per-subscription update runner, status reader and schedule generator.
  cp "$WORK/update_subscription_one.sh" "$HP_SCRIPT/update_subscription_one.sh"
  cp "$WORK/start_subscription_update.sh" "$HP_SCRIPT/start_subscription_update.sh"
  cp "$WORK/subscription_update_status.sh" "$HP_SCRIPT/subscription_update_status.sh"
  cp "$WORK/subscription_update_worker.sh" "$HP_SCRIPT/subscription_update_worker.sh"
  cp "$WORK/hp_deferred_restart.sh" "$HP_SCRIPT/hp_deferred_restart.sh"
  chmod 0755 "$HP_SCRIPT/hp_deferred_restart.sh"
  cp "$WORK/update_subscription_schedule.sh" "$HP_SCRIPT/update_subscription_schedule.sh"
  chmod 0755 "$HP_SCRIPT"/update_subscription_one.sh "$HP_SCRIPT"/start_subscription_update.sh \
    "$HP_SCRIPT"/subscription_update_status.sh "$HP_SCRIPT"/update_subscription_schedule.sh
  chmod 0755 "$HP_SCRIPT/subscription_update_worker.sh"
  cp "$WORK/hp_chain_sub.uc" "$HP_SCRIPT/hp_chain_sub.uc"
  chmod 0755 "$HP_SCRIPT/hp_chain_sub.uc"
  # 本地双跳订阅的设置节（只建空节，不覆盖已有前置订阅）
  if command -v uci >/dev/null 2>&1 && ! uci -q get homeproxy.hp_chain >/dev/null 2>&1; then
    uci -q set homeproxy.hp_chain=hp_chain && uci -q commit homeproxy || true
  fi
  hp_default_rules_install
  hp_seed_app_rules
  hp_urltest_interval_uci
  patch_exec_acl
  hp_netq_install
  hp_score_install
  hp_cards_install
  hp_ech_acl

  cat > "$SCHED_INIT" <<'INIT_EOF'
#!/bin/sh /etc/rc.common
START=98
STOP=10
start() {
  /etc/homeproxy/scripts/update_subscription_schedule.sh >/dev/null 2>&1 || true
}
INIT_EOF
  chmod 0755 "$SCHED_INIT"
  "$SCHED_INIT" enable >/dev/null 2>&1 || true
  cat > "$UI_INIT" <<'UI_INIT_EOF'
#!/bin/sh /etc/rc.common
START=98
STOP=10
start() {
  V=/www/luci-static/resources/view/homeproxy
  S=/etc/homeproxy/scripts
  # Warm the hiddify-core version/feature cache so the client page never waits on the binary.
  [ -s /etc/homeproxy/.core-version.cache ] || { [ -x "$S/core_version_cached.sh" ] && ( sleep 180; "$S/core_version_cached.sh" >/dev/null 2>&1 ) >/dev/null 2>&1 & }
  if [ -x "$S/hp-netq.sh" ] &&
     grep -Fq 'hpNetq.attach(node)' "$V/client.js" &&
     grep -Fq 'hpUrltestSelector.fixNodeLabels(proxy_nodes' "$V/client.js" 2>/dev/null &&
     grep -Fq 'HP_REAL_TYPE' /www/luci-static/custom-layer/homeproxy-urltest-selector.js 2>/dev/null &&
     grep -Fq "'require homeproxy-fastdeps';" "$V/node.js" 2>/dev/null &&
     grep -Fq 'HP_IMPORT_SUB_FIX_V2' /www/luci-static/custom-layer/homeproxy-node-extras.js 2>/dev/null &&
     grep -Fq 'HP_COMMIT_LIGHT_V1' /www/luci-static/custom-layer/homeproxy-node-extras.js 2>/dev/null &&
     grep -Fq 'HP_UCI_CHUNK_V1' /www/luci-static/custom-layer/homeproxy-node-extras.js 2>/dev/null &&
     grep -Fq 'HP_REMOVE_NODES_V1' "$S/start_subscription_update.sh" 2>/dev/null &&
     grep -Fq 'core_version_cached.sh' /usr/share/rpcd/ucode/luci.homeproxy 2>/dev/null &&
     grep -Fq 'hpNodeExtras.attach' "$V/node.js" 2>/dev/null &&
     grep -Fq "'require homeproxy-theme';" "$V/client.js" 2>/dev/null &&
     grep -Fq 'HP_WORKER_V3' "$S/subscription_update_worker.sh" 2>/dev/null &&
     grep -Fq 'HP MASQUE helper start' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'HP_MASQUE_H2_ENDPOINT_V2' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'HP_MASQUE_CLASH_IMPORT_V2' "$S/update_subscriptions.uc" 2>/dev/null &&
     grep -Fq 'HP_MASQUE_DEDUP_SAFE_V2' "$S/update_subscriptions.uc" 2>/dev/null &&
     grep -Fq 'hpOrigTransformChoices' "$V/client.js" 2>/dev/null &&
     grep -Fq 'HP_NODE_LABEL_TABLE_V1' "$V/node.js" 2>/dev/null &&
     grep -Fq 'HP_CHAIN_DETOUR end' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'const hp_chain_meta = {};' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'HP_NETQ_DIRECT204_V2' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'HP_NETQ_PATH end' "$S/generate_client.uc" 2>/dev/null &&
     grep -Fq 'hpCards.attach(node)' "$V/client.js" 2>/dev/null &&
     [ -e /www/luci-static/resources/homeproxy-cards.js ] &&
     grep -Fq 'HP_PROXY_IPV4_ROUTE_V3 ' "$S/generate_client.uc" 2>/dev/null &&
     [ -e /www/luci-static/resources/homeproxy-fastdeps.js ] &&
     grep -Fql 'start_subscription_update.sh' /usr/share/rpcd/acl.d/*.json 2>/dev/null; then
    echo "界面层已就绪，跳过重装（不重启 rpcd）" >/tmp/homeproxy-ui-layer.boot.log
    /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant >>/tmp/homeproxy-ui-layer.boot.log 2>&1 || true
    return 0
  fi
  /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh install >/tmp/homeproxy-ui-layer.boot.log 2>&1 || true
}
UI_INIT_EOF
  chmod 0755 "$UI_INIT"
  "$UI_INIT" enable >/dev/null 2>&1 || true
  # The legacy restore.sh appends dependencies by line and is unsafe for one-line LuCI modules.
  [ ! -x "$LEGACY_THEME_INIT" ] || "$LEGACY_THEME_INIT" disable >/dev/null 2>&1 || true
  # Remove only the retired custom-layer runner and its exact per-minute cron entry.
  if [ -f /etc/crontabs/root ] && grep -qF '/etc/homeproxy-custom/apply.sh' /etc/crontabs/root; then
    sed -i '\#/etc/homeproxy-custom/apply.sh#d' /etc/crontabs/root
    /etc/init.d/cron restart >/dev/null 2>&1 || true
  fi
  rm -f "$LEGACY_THEME_INIT" /usr/libexec/homeproxy-custom-layer/restore.sh /etc/homeproxy-custom/apply.sh
  "$HP_SCRIPT/update_subscription_schedule.sh" || fail '订阅定时任务生成失败'

  mkdir -p "$(dirname "$PERSIST")"
  cp -p "$0" "$PERSIST" 2>/dev/null || true
  chmod 0755 "$PERSIST" 2>/dev/null || true
  rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true
  rm -rf /tmp/luci-modulecache 2>/dev/null || true
  # HP_CACHE_BUST：LuCI 给界面 JS 加的 ?v= 缓存键取自软件包数据库的修改时间；热修复不改软件包，
  # 浏览器就会继续用旧 JS（看起来“什么都没变”）。碰一下数据库时间戳，让浏览器重新下载。
  for HP_DB in /lib/apk/db/installed /usr/lib/opkg/status; do [ -f "$HP_DB" ] && touch -c "$HP_DB" 2>/dev/null && break; done
  rm -rf "$WORK"
  say '完整功能集成完成：界面扩展、URLTest 订阅稳定抽样、单订阅后台更新、分组调度、批量节点管理，以及 Clash API 读取超时修复。'
  say '未创建 UI 轮询 cron；自动更新只按每个订阅设置的小时/星期生成 cron。'
  say '没有重启 HomeProxy/Hiddify-Core；已刷新浏览器缓存键（重新打开 LuCI 页面即可加载新界面，不必 Ctrl+F5）；首次配置请进入“客户端设置”，主节点选 自动测速 / 故障转移 / 负载均衡 即可看到卡片选择器。'
}

status() {
  echo '========== HomeProxy UI + 维护修复器 =========='
  ls -l "$RESOURCE/homeproxy-theme.js" "$RESOURCE/homeproxy-urltest-selector.js" "$RESOURCE/homeproxy-node-extras.js" 2>/dev/null || true
  echo '-- 页面功能挂接 --'
  for page in client.js node.js server.js status.js; do grep -Fq "'require homeproxy-theme';" "$VIEW/$page" && echo "$page: 主题模块 [正常]" || echo "$page: 主题模块 [未接入]"; done
  grep -Fq 'hpUrltestSelector.attach' "$VIEW/client.js" && echo 'client.js: 节点卡片/双栏选择器 [正常]' || echo 'client.js: [未接入]'
  grep -Fq 'hpNodeExtras.addSubscriptionControls' "$VIEW/node.js" && echo 'node.js: 单订阅更新/星期小时控件 [正常]' || echo 'node.js: [未接入]'
  grep -Fq 'hpNodeExtras.attach' "$VIEW/node.js" && echo 'node.js: 批量选择/Shift 连选 [正常]' || echo 'node.js: [未接入]'
  grep -Fq "'require homeproxy-fastdeps';" "$VIEW/node.js" && echo 'node.js: 大量节点加速/滚动保持 [正常]' || echo 'node.js: 加速模块 [未接入]'
  grep -Fq 'HP MASQUE helper start' "$HP_SCRIPT/generate_client.uc" 2>/dev/null && echo 'MASQUE 节点（订阅/导入/生成）[正常]' || echo 'MASQUE 节点 [未接入]'
  grep -Fq 'HP_WORKER_V3' "$HP_SCRIPT/subscription_update_worker.sh" 2>/dev/null && echo '订阅后台队列 V3（残留锁回收/中断检测）[正常]' || echo '订阅后台队列 [旧版]'
  grep -Fq 'hp_selector_enabled' "$HP_SCRIPT/generate_client.uc" && echo 'generate_client.uc: 订阅稳定抽样 [正常]' || echo 'generate_client.uc: [未接入]'
  grep -Fq 'HP_PROXY_IPV4_ROUTE_V3 ' "$HP_SCRIPT/generate_client.uc" && grep -Fq "rule_set: 'proxy-domain'" "$HP_SCRIPT/generate_client.uc" && echo 'generate_client.uc: 四个域名列表（直连/代理/直连仅IPv4/代理仅IPv4）分流 [正常]' || echo 'generate_client.uc: 四个域名列表分流 [未接入]'
  grep -Fq 'proxy_ipv4_domain_list' "$RPC" && echo 'luci.homeproxy RPC: 仅 IPv4 域名读写白名单 [正常]' || echo 'luci.homeproxy RPC: [未接入]'
  grep -Fq 'hpCards.attach(node)' "$VIEW/client.js" 2>/dev/null && echo 'client.js: 卡片自定义排版（拖动/调宽/隐藏，布局存路由器）[正常]' || echo 'client.js: 卡片自定义排版 [未接入]'
  grep -Fq '/* HP_URLTEST_INTERVAL_30M:' "$HP_SCRIPT/generate_client.uc" 2>/dev/null && echo 'generate_client.uc: 自动测速统一 30 分钟/空闲 60 分钟 [正常]' || echo 'generate_client.uc: 自动测速间隔 [旧版]'
  grep -Fq 'HP_RESFIX_V1' "$HP_SCRIPT/update_resources.sh" 2>/dev/null && echo 'update_resources.sh: 资源下载直连重试+镜像轮换（不经隧道/Worker） [正常]' || echo 'update_resources.sh: [未接入]'
  grep -Fq 'HP_RESFIX_V1' "$RPC" 2>/dev/null && echo 'luci.homeproxy RPC: 谷歌检查公共204直连 [正常]' || echo 'luci.homeproxy RPC: 谷歌检查 [旧版]'
  grep -Fq 'all_subscription_urls' "$HP_SCRIPT/update_subscriptions.uc" && echo 'update_subscriptions.uc: 单订阅隔离更新 [正常]' || echo 'update_subscriptions.uc: [未接入]'
  grep -Fql 'start_subscription_update.sh' /usr/share/rpcd/acl.d/*.json 2>/dev/null && echo 'rpcd ACL: 订阅更新脚本执行权限 [正常]' || echo 'rpcd ACL: 订阅更新脚本执行权限 [缺失]'
  grep -Fq 'baseclass.extend' "$CUSTOM/homeproxy-urltest-selector.js" 2>/dev/null && echo 'homeproxy-urltest-selector.js: 模块返回类 [正常]' || echo 'homeproxy-urltest-selector.js: [需重装]'
  grep -Fq 'customsite' "$RPC" 2>/dev/null && echo 'luci.homeproxy RPC: customsite 直连规则读写 [正常]' || echo 'luci.homeproxy RPC: customsite [未接入]'
  grep -Fq 'HP_CUSTOMSITE_V1' "$HP_SCRIPT/generate_client.uc" 2>/dev/null && echo 'generate_client.uc: customsite 直连规则块 [正常]' || echo 'generate_client.uc: customsite [未接入]'
  grep -Fq 'ai-video-out' "$HP_SCRIPT/generate_client.uc" 2>/dev/null && echo 'generate_client.uc: 内置 AI/视频代理组（arena.ai / huaren.live / huavod.com，仅 IPv4）[正常]' || echo 'generate_client.uc: 内置 AI/视频代理组 [未接入]'
  [ -s "$HP_SCRIPT/../resources/customsite.txt" ] && echo 'customsite 直连规则：resources/customsite.txt 已就位' || true
  echo '-- 分组自动更新 --'
  grep -n '#hp-sub-' /etc/crontabs/root 2>/dev/null || echo '当前没有配置单订阅自动更新时间'
  echo '-- 备份 --'
  ls -l "$BACKUP" 2>/dev/null || true
  echo '-- 持久化统一脚本 --'
  ls -l "$PERSIST" 2>/dev/null || true
  ls -l "$UI_INIT" "$SCHED_INIT" 2>/dev/null || true
  [ -L /etc/rc.d/S99homeproxy-custom-layer ] && echo "旧版恢复挂钩：[仍启用]" || echo "旧版恢复挂钩：[已停用]"
  ls -l "$CUSTOM/homeproxy-urltest-selector.js" "$CUSTOM/homeproxy-node-extras.js" 2>/dev/null || true
  hp_clash_api_report
}

ui_fix() {
  mkdir -p "$WORK" "$BASE" "$CUSTOM"
  write_payloads
  hp_cards_payloads
  write_embedded_theme "$WORK/homeproxy-theme.js" || fail '内嵌主题解码失败，未修改当前界面文件。'
  [ -s "$WORK/homeproxy-node-extras.js" ] || fail '星期选择器模块生成失败，未修改当前界面文件。'

  # 基线备份：每个文件只保留一份固定名称，只在首次创建，以后维护不再覆盖、不再生成新备份。
  cleanup_old_backups
  if [ -s "$CUSTOM/homeproxy-theme.js" ] && [ ! -f "$BACKUP/homeproxy-theme.js.baseline" ]; then
    cp -p "$CUSTOM/homeproxy-theme.js" "$BACKUP/homeproxy-theme.js.baseline" || fail '主题文件基线备份失败。'
  fi
  if [ -s "$CUSTOM/homeproxy-node-extras.js" ] && [ ! -f "$BACKUP/homeproxy-node-extras.js.baseline" ]; then
    cp -p "$CUSTOM/homeproxy-node-extras.js" "$BACKUP/homeproxy-node-extras.js.baseline" || fail '节点模块基线备份失败。'
  fi

  cp "$WORK/homeproxy-theme.js" "$CUSTOM/homeproxy-theme.js" || fail '写入主题文件失败。'
  cp "$WORK/homeproxy-node-extras.js" "$CUSTOM/homeproxy-node-extras.js" || fail '写入节点设置模块失败。'
  cp "$WORK/homeproxy-urltest-selector.js" "$CUSTOM/homeproxy-urltest-selector.js" || fail '写入自动测速选择器模块失败。'
  ln -sf '../custom-layer/homeproxy-urltest-selector.js' "$RESOURCE/homeproxy-urltest-selector.js"
  ln -sf '../custom-layer/homeproxy-theme.js' "$RESOURCE/homeproxy-theme.js"
  ln -sf '../custom-layer/homeproxy-node-extras.js' "$RESOURCE/homeproxy-node-extras.js"
  cp "$WORK/homeproxy-fastdeps.js" "$CUSTOM/homeproxy-fastdeps.js" || fail '写入加速模块失败。'
  ln -sf '../custom-layer/homeproxy-fastdeps.js' "$RESOURCE/homeproxy-fastdeps.js"
  cp "$WORK/homeproxy-cards.js" "$CUSTOM/homeproxy-cards.js" || fail '写入卡片排版模块失败。'
  ln -sf '../custom-layer/homeproxy-cards.js' "$RESOURCE/homeproxy-cards.js"
  cp "$WORK/hp-cards.sh" "$HP_SCRIPT/hp-cards.sh" && chmod 0755 "$HP_SCRIPT/hp-cards.sh" || fail '写入卡片排版脚本失败。'
  mkdir -p "$(dirname "$PERSIST")"
  cp -p "$0" "$PERSIST" || fail '同步持久化维护脚本失败。'
  chmod 0755 "$PERSIST"
  rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true
  rm -rf /tmp/luci-modulecache 2>/dev/null || true
  # HP_CACHE_BUST：LuCI 给界面 JS 加的 ?v= 缓存键取自软件包数据库的修改时间；热修复不改软件包，
  # 浏览器就会继续用旧 JS（看起来“什么都没变”）。碰一下数据库时间戳，让浏览器重新下载。
  for HP_DB in /lib/apk/db/installed /usr/lib/opkg/status; do [ -f "$HP_DB" ] && touch -c "$HP_DB" 2>/dev/null && break; done
  rm -rf "$WORK"
  say '主题高对比修正与节点页性能优化已更新。'
  say '未修改 UCI 节点/订阅配置，未重启 rpcd、HomeProxy 或 Hiddify-Core。'
  say '请退出 LuCI 重新进入，或浏览器强制刷新 Ctrl+F5。'
}

off() {
  [ -d "$BACKUP" ] || fail '找不到 feature-original 备份目录，拒绝盲目回滚。'
  # customsite.txt 是用户自己的规则，关闭功能扩展时保留，不删除。
  rm -f "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json" "$RESOURCE/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq.uc"
  for pair in 'client.js:client.js' 'node.js:node.js' 'server.js:server.js' 'status.js:status.js'; do
    src=${pair%%:*}; dst=${pair#*:}; cp -p "$BACKUP/$src" "$VIEW/$dst"
  done
  for page in client.js node.js server.js status.js; do
    if ! grep -Fq "'require homeproxy-theme';" "$VIEW/$page"; then
      replace_once "$VIEW/$page" "'require view';" "'require view';'require homeproxy-theme';" || fail "回滚后 $page 主题挂接失败"
    fi
  done
  cp -p "$BACKUP/generate_client.uc" "$HP_SCRIPT/generate_client.uc"
  cp -p "$BACKUP/update_subscriptions.uc" "$HP_SCRIPT/update_subscriptions.uc"
  chmod 0755 "$HP_SCRIPT/update_subscriptions.uc"
  cp -p "$BACKUP/homeproxy.uc" "$HP_SCRIPT/homeproxy.uc"
  cp -p "$BACKUP/update_crond.sh" "$HP_SCRIPT/update_crond.sh"
  [ -f "$BACKUP/update_resources.sh" ] && cp -p "$BACKUP/update_resources.sh" "$HP_SCRIPT/update_resources.sh"
  cp -p "$BACKUP/luci.homeproxy" "$RPC"
  [ -f "$BACKUP/homeproxy.js" ] && cp -p "$BACKUP/homeproxy.js" "$RESOURCE/homeproxy.js"
  for b in "$BACKUP"/*.before-exec-acl; do
    [ -f "$b" ] || continue
    aclname=$(basename "$b" .before-exec-acl)
    [ ! -f "/usr/share/rpcd/acl.d/$aclname" ] || cp -p "$b" "/usr/share/rpcd/acl.d/$aclname"
  done
  [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  sed -i '/#hp-sub-/d;/#hp-tunscan/d;/#hp-score/d' /etc/crontabs/root 2>/dev/null || true
  rm -f "$RESOURCE/homeproxy-cards.js" "$CUSTOM/homeproxy-cards.js" "$HP_SCRIPT/hp-cards.sh" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-cards.json"
  rm -f "$HP_SCRIPT/hp-score.uc" "$HP_SCRIPT/hp-score.sh" "$CUSTOM/homeproxy-score.js" "$RESOURCE/homeproxy-score.js" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-score.json" /tmp/hp-score.json
  /etc/init.d/cron restart >/dev/null 2>&1 || true
  "$SCHED_INIT" disable >/dev/null 2>&1 || true
  "$UI_INIT" disable >/dev/null 2>&1 || true
  [ ! -x "$LEGACY_THEME_INIT" ] || "$LEGACY_THEME_INIT" disable >/dev/null 2>&1 || true
  rm -f "$UI_INIT" "$SCHED_INIT" "$RESOURCE/homeproxy-urltest-selector.js" "$RESOURCE/homeproxy-node-extras.js" "$RESOURCE/homeproxy-fastdeps.js" "$CUSTOM/homeproxy-fastdeps.js"
  rm -f "$HP_SCRIPT/update_subscription_one.sh" "$HP_SCRIPT/start_subscription_update.sh" \
"$HP_SCRIPT/subscription_update_status.sh" "$HP_SCRIPT/update_subscription_schedule.sh" "$HP_SCRIPT/subscription_update_worker.sh"
  rm -f "$CUSTOM/homeproxy-urltest-selector.js" "$CUSTOM/homeproxy-node-extras.js" "$PERSIST" "$HP_SCRIPT/hp_guard.sh" "$HP_SCRIPT/hp_tunnel_health.uc" "$HP_SCRIPT/hp_tunnel_scan.uc" "$HP_SCRIPT/hp_tunnel_scan.sh" "$HP_SCRIPT/hp_chain_sub.uc"
  rm -rf /var/run/homeproxy/hp-chain.d /var/run/homeproxy/hp-chain-*.json 2>/dev/null || true
  rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || true
  rm -rf /tmp/luci-modulecache 2>/dev/null || true
  # HP_CACHE_BUST：LuCI 给界面 JS 加的 ?v= 缓存键取自软件包数据库的修改时间；热修复不改软件包，
  # 浏览器就会继续用旧 JS（看起来“什么都没变”）。碰一下数据库时间戳，让浏览器重新下载。
  for HP_DB in /lib/apk/db/installed /usr/lib/opkg/status; do [ -f "$HP_DB" ] && touch -c "$HP_DB" 2>/dev/null && break; done
  say '功能扩展已关闭并回滚到安装前代码；基础 homeproxy-theme.js 主题文件未删除。'
}

hp_embedded_theme_payload() {
  awk '
    /^__HP_THEME_DATA_BEGIN__$/ { inside = 1; next }
    /^__HP_THEME_DATA_END__$/ { inside = 0; exit }
    inside { print }
  ' "$0"
}

# HP_THEME_FAST: hpHeadCards() ran on every DOM batch, scanning every a/button/li/span/div of the page
# (thousands of node-table cells) and re-aligning with up to 110 elementsFromPoint() layouts.
hp_theme_fast() {
  grep -Fq 'HP_THEME_FAST' "$1" && return 0
  replace_literal_count "$1" "document.querySelectorAll('a, button, li, span, div')" "hpOutside('a, button, li, span, div')" 2 || return 1
  replace_literal_count "$1" "document.querySelectorAll('nav, ol, ul, div, header, span')" "hpOutside('nav, ol, ul, div, header, span')" 1 || return 1
  replace_once "$1" "function hpCapsules() {" "/* HP_THEME_FAST: nav/breadcrumb never live inside .cbi-section; skip the node table. */ function hpOutside(sel) { try { return document.querySelectorAll(':is(' + sel + '):not(.cbi-section *):not(.modal *)'); } catch (e) { return document.querySelectorAll(sel); } } function hpCapsules() {" || return 1
  replace_once "$1" "#hp-mode-toggle.hp-instatus { position: absolute; float: none; right: 20px; top: 50%; transform: translateY(-50%); margin: 0 !important; z-index: 5; }" "#hp-mode-toggle.hp-instatus { position: static; float: none; transform: none; flex: none; margin: 0 0 0 auto !important; } #status_bar { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; width: 100%; box-sizing: border-box; } #status_bar #service_status { flex: 1 1 auto; min-width: 0; } .hp-netq { width: 100%; max-width: 100%; flex: 1 1 100%; clear: both; box-sizing: border-box; } html body #maincontent { padding-bottom: 24px; }" || return 1
  replace_once "$1" "#hp-mode-toggle.hp-fixed { top: 10px; right: 18px; }" "#hp-mode-toggle.hp-fixed { position: static; float: none; flex: none; margin: 0 18px 0 auto; }" || return 1
  replace_once "$1" "hpAlignFirst(found, found.querySelector('[data-hpc]'));" "if (found.__hpAlW !== window.innerWidth || (found.__hpAlN || 0) < 4) { found.__hpAlN = (found.__hpAlW === window.innerWidth ? (found.__hpAlN || 0) : 0) + 1; found.__hpAlW = window.innerWidth; hpAlignFirst(found, found.querySelector('[data-hpc]')); }" || return 1
  # HP_TABLOCK: 主题 hpFixTabs/hpCapStyle 内联 !important 把标签链接写成 inline-block、项写成
  # block+flex:0 0 auto、栏写成 inline-flex+fit-content，压过样式表 flex 居中，文字贴顶、胶囊显高。
  # 源头改成 flex 居中写法；前端 HP_TABLOCK 再内联锁 42px 并守住改写。
  replace_literal_count "$1" "hpImp(ul, 'width', ul.querySelector(':scope > #hp-mode-toggle') ? '100%' : 'fit-content')" "hpImp(ul, 'width', '100%')" 1 || return 1
  replace_literal_count "$1" "hpImp(ul, 'display', 'inline-flex')" "hpImp(ul, 'display', 'flex')" 1 || return 1
  replace_literal_count "$1" "hpImp(li, 'display', 'block')" "hpImp(li, 'display', 'flex')" 1 || return 1
  replace_literal_count "$1" "hpImp(li, 'flex', '0 0 auto')" "hpImp(li, 'flex', '1 1 120px')" 1 || return 1
  replace_literal_count "$1" "hpImp(a, 'display', 'inline-block')" "hpImp(a, 'display', 'flex')" 3 || return 1
  replace_literal_count "$1" "hpImp(a, 'padding', '8px 20px')" "hpImp(a, 'padding', '0 16px')" 1 || return 1
  replace_literal_count "$1" "hpImp(a, 'padding', '6px 18px')" "hpImp(a, 'padding', '0 16px')" 1 || return 1
  # HP_SWITCHLOCK: 主题把 checkbox 的 ::after 圆钮 content:none+display:none 全杀，
  # 前面几层开关样式只写了 content/位置没写 display，圆钮一直不显示，只剩空心椭圆。
  # 源头去掉对 checkbox::after 的封杀，前端 HP_SWITCHLOCK 再显式 display:block 双保险。
  replace_once "$1" "input[type=checkbox]::before, input[type=checkbox]::after, input[type=radio]::before, input[type=radio]::after { content: none !important; display: none !important; }" "input[type=checkbox]::before, input[type=radio]::before, input[type=radio]::after { content: none !important; display: none !important; } /* HP_SWITCHLOCK: checkbox::after 是开关圆钮，不许杀 */" || return 1
  return 0
}

write_embedded_theme() {
  output="$1"
  if hp_embedded_theme_payload | base64 -d > "$output" 2>/dev/null; then
    [ -s "$output" ] || return 1
    grep -Fq 'return baseclass.extend' "$output" || return 1
    hp_theme_fast "$output"; return $?
  fi
  rm -f "$output"
  if hp_embedded_theme_payload | busybox base64 -d > "$output" 2>/dev/null; then
    [ -s "$output" ] || return 1
    grep -Fq 'return baseclass.extend' "$output" || return 1
    hp_theme_fast "$output"; return $?
  fi
  rm -f "$output"
  return 1
}

: <<'__HP_THEME_EMBEDDED_BLOCK__'
__HP_THEME_DATA_BEGIN__
J3VzZSBzdHJpY3QnOwoncmVxdWlyZSBiYXNlY2xhc3MnOwoKLyoKICogSG9tZVByb3h5IOe7n+S4gOeVjOmdouS4u+mimO+8iEx1Q0kg5qih5Z2X5YaZ5rOV77ya5rKh5pyJIGV4cG9ydO+8jOeUqCByZXR1cm4gYmFzZWNsYXNzLmV4dGVuZO+8iQogKiDkvZznlKjvvJoxKSDms6jlhaXnu5/kuIDljaHniYfmoLflvI8gIDIpIOeVjOmdouiLseaWh+e7n+S4gOe/u+aIkOS4reaWhyAgMykg5paH5pys5qGG6Ieq5Yqo5pKR6auY44CB5LiN5Ye6546w5YaF6YOo5rua5Yqo5p2hCiAqLwoKY29uc3QgSFBfVEhFTUVfSUQgPSAnaHAtdGhlbWUtY3NzJzsKCmNvbnN0IEhQX1RIRU1FX0NTUyA9IGAKLyogPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KICAgSG9tZVByb3h5IOa2suaAgeeOu+eSg+S4u+mimCB2Ne+8iOaMieeQhuaDs+Wbvu+8muaegeWFiemdkiAvIOWGsOW3neiTne+8iQogICDmnoHlhYnpnZLvvJrmt7HnpZbmr43nu7/lpKfljaHniYcgKyDlj4zlsYLmj4/ovrnvvJvpnZLok53ljprnjrvnkoPlnZcgPSDpgInkuK3vvJvljYrpgI/mmI7njrvnkoMgPSDmnKrpgIkKICAg5Yaw5bed6JOd77ya5reh6JOd56Oo56CC5aSn5Y2h54mH77yb5Lqu6JOd5Y6a546755KD5Z2XID0g6YCJ5Lit77yb55m96Imy56Oo56CC546755KDID0g5pyq6YCJCiAgIOWtl+mHje+8muagh+mimCA3MDDvvIzmoIfnrb4v5oyJ6ZKuIDYwMO+8jOato+aWhyA0MDB+NTAw77yI5LiN5YaN55SoIDgwMC85MDDvvIkKICAgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0gKi8KOnJvb3QgewogIGNvbG9yLXNjaGVtZTogbGlnaHQ7CiAgLS1nbG9zczogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuODApIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4xMikgNDglLCByZ2JhKDI1NSwyNTUsMjU1LDApIDUyJSk7CiAgLS1nbG9zcy1kYXJrOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC4zNCkgMCUsIHJnYmEoMjU1LDI1NSwyNTUsLjA2KSA0OCUsIHJnYmEoMjU1LDI1NSwyNTUsMCkgNTIlKTsKICAtLXBhZ2UtYmc6IGxpbmVhci1ncmFkaWVudCgxNjBkZWcsICNFOEYxRjcgMCUsICNENkU4RjAgNTUlLCAjRTVFRkY1IDEwMCUpOwoKICAvKiDlpKfljaHniYcgPSDmnoHlhYnpnZLvvJrmt7HnpZbmr43nu7/lr7nop5LmuJDlj5ggKyDlpJblnIjkuq7ovrkgLyDmmpfnvJ0gLyDlhoXlnIjnu4bkuq7nur8gKi8KICAtLWJpZy1iZzogcmFkaWFsLWdyYWRpZW50KDEyMCUgOTAlIGF0IDYlIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4xMCksIHJnYmEoMjU1LDI1NSwyNTUsMCkgNTUlKSwgbGluZWFyLWdyYWRpZW50KDE2NWRlZywgIzAxMkIyMiAwJSwgIzAzNTM0MSA0MiUsICMwNjc0NTcgNzYlLCAjMEE4NDY2IDEwMCUpOwogIC0tYmlnLWVkZ2U6IHJnYmEoMTUwLDIyOCwyMTgsLjcwKTsKICAtLWJpZy1zaGFkb3c6IGluc2V0IDAgMCAwIDNweCByZ2JhKDIsMzgsMzIsLjYwKSwgaW5zZXQgMCAwIDAgNHB4IHJnYmEoMTUwLDIyOCwyMTgsLjUwKSwgaW5zZXQgMCA4cHggMTJweCAtNnB4IHJnYmEoMjU1LDI1NSwyNTUsLjIwKSwgMCAxNHB4IDMwcHggLTEycHggcmdiYSgwLDQwLDM0LC42NSk7CiAgLS1yaW5nLWdhcDogcmdiYSgyLDM4LDMyLC42MCk7CiAgLS1yaW5nLWxpbmU6IHJnYmEoMTUwLDIyOCwyMTgsLjU1KTsKICAtLW1ham9yLWluazogI0ZGRkZGRjsKICAtLW1ham9yLXN1YjogcmdiYSgyNTUsMjU1LDI1NSwuODgpOwogIC0tbGluay1pbms6ICM5RkYzRTg7CiAgLS1uZXN0LWJnOiByZ2JhKDAsMCwwLC4xNCk7CiAgLS1uZXN0LWVkZ2U6IHJnYmEoMTUwLDIyOCwyMTgsLjI4KTsKICAtLXJvdy1saW5lOiByZ2JhKDI1NSwyNTUsMjU1LC4xNCk7CgogIC8qIOWwj+WNoeeJh++8iOacqumAieS4re+8iT0g5Y2K6YCP5piO546755KDICovCiAgLS1zbWFsbC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuMTYpIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4wNSkgMTAwJSk7CiAgLS1zbWFsbC1zb2xpZDogcmdiYSgyNTUsMjU1LDI1NSwuMTApOwogIC0tc21hbGwtc29saWQtaG92ZXI6IHJnYmEoMjU1LDI1NSwyNTUsLjE4KTsKICAtLXNtYWxsLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjU1KTsKICAtLXNtYWxsLXNoYWRvdzogaW5zZXQgMCAxcHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjUwKSwgaW5zZXQgMCAtMnB4IDRweCByZ2JhKDAsMCwwLC4yNSksIDAgNnB4IDEycHggLTZweCByZ2JhKDAsMzAsMjUsLjYwKTsKICAtLXNtYWxsLWluazogI0ZGRkZGRjsKICAtLXNtYWxsLXN1YjogcmdiYSgyNTUsMjU1LDI1NSwuODIpOwoKICAvKiDljprnjrvnkoPlnZfvvIjpgInkuK0gLyDlvZPliY3vvIk9IOmdkuiTnSAqLwogIC0tc2xhYi1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzQzQjhFNiAwJSwgIzE0ODhCRSAyMiUsICMwQTZBQTAgNzAlLCAjMEU3RkIyIDEwMCUpOwogIC0tc2xhYi1lZGdlOiByZ2JhKDE2MCwyMzgsMjU1LC44NSk7CiAgLS1zbGFiLXNoYWRvdzogaW5zZXQgMCAycHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjYwKSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDEzMCwyMzUsMjU1LC41NSksIGluc2V0IDNweCAwIDJweCByZ2JhKDI1NSwyNTUsMjU1LC4yMiksIGluc2V0IC00cHggMCAzcHggcmdiYSgxNTAsMjQwLDI1NSwuMzUpLCAwIDAgMTRweCByZ2JhKDQwLDE5MCwyMzUsLjQ1KSwgMCA4cHggMTZweCAtNnB4IHJnYmEoMCwzMCw1MCwuNzApOwoKICAvKiDmoIfnrb7nu4QgKi8KICAtLWdycC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyMCw3MCwxMzAsLjU1KSwgcmdiYSgxNCw1MCwxMDAsLjQ1KSk7CiAgLS1ncnAtZWRnZTogcmdiYSgxNTAsMjAwLDI0MCwuNTApOwogIC0tdGFiLWluazogI0ZGRkZGRjsKICAtLXRhYi1hY3QtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICM1QTdDRUEgMCUsICMzNDUzQ0MgMTAwJSk7CiAgLS10YWItYWN0LWVkZ2U6IHJnYmEoMTkwLDIxMCwyNTUsLjg1KTsKICAtLXRhYi1hY3QtZ2xvdzogMCAwIDEycHggcmdiYSg5MCwxNDAsMjU1LC43NSk7CgogIC8qIOaMiemSriAqLwogIC0tYnRuLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC4xNiksIHJnYmEoMjU1LDI1NSwyNTUsLjA2KSk7CiAgLS1idG4taW5rOiAjRkZGRkZGOwogIC0tYnRuLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjQwKTsKICAtLWFjdC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzNDRDJGNyAwJSwgIzBBQTREQyAxMDAlKTsKICAtLWFjYzE6ICMyRjZGRTA7CiAgLS1hY2MyOiAjMzhDOEYyOwoKICAtLWN0bC1lZGdlOiAjOURCRkUwOwogIC0tY3RsLWluazogIzBBMkY1QTsKICAtLXRnLWJnOiB2YXIoLS1nbG9zcy1kYXJrKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgIzBDNUE1OCAwJSwgIzBBNDQ0OCAxMDAlKTsKCiAgLyog54q25oCB6IO25ZuKICovCiAgLS1waWxsLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjMUU5MTk0IDAlLCAjMTI2QTZEIDEwMCUpOwogIC0tcGlsbC1lZGdlOiAjMjhDRURDOwogIC0tcGlsbC1nbG93OiAwIDAgMTRweCByZ2JhKDQwLDIwNiwyMjAsLjYwKSwgaW5zZXQgMCAwIDEwcHggcmdiYSgxMjAsMjQwLDI1MCwuMzUpOwogIC0tcGlsbC1pbms6ICNDOUY4RjE7Cn0KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gewogIC0tcGFnZS1iZzogbGluZWFyLWdyYWRpZW50KDE2MGRlZywgI0UyRURGOCAwJSwgI0QwRTNGNCA1NSUsICNFMEVCRjYgMTAwJSk7CgogIC8qIOWkp+WNoeeJhyA9IOWGsOW3neiTne+8mua3oeiTneejqOeggiArIOeZveiJsuWPjOWxguaPj+i+uSAqLwogIC0tYmlnLWJnOiByYWRpYWwtZ3JhZGllbnQoMTIwJSA5MCUgYXQgNiUgMCUsIHJnYmEoMjU1LDI1NSwyNTUsLjQ1KSwgcmdiYSgyNTUsMjU1LDI1NSwwKSA1NSUpLCBsaW5lYXItZ3JhZGllbnQoMTYwZGVnLCAjOEZDMEVBIDAlLCAjQjdEOUYyIDM4JSwgI0M5RTNGNiA2MiUsICNBNkNCRUIgMTAwJSk7CiAgLS1iaWctZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOwogIC0tYmlnLXNoYWRvdzogaW5zZXQgMCAwIDAgM3B4IHJnYmEoMjU1LDI1NSwyNTUsLjg1KSwgaW5zZXQgMCAwIDAgNHB4IHJnYmEoMTEwLDE2NSwyMTUsLjQ1KSwgaW5zZXQgMCA4cHggMTJweCAtNnB4ICNmZmYsIDAgMTRweCAzMHB4IC0xMnB4IHJnYmEoMzAsODAsMTQwLC40NSk7CiAgLS1yaW5nLWdhcDogcmdiYSgyNTUsMjU1LDI1NSwuODUpOwogIC0tcmluZy1saW5lOiByZ2JhKDExMCwxNjUsMjE1LC41MCk7CiAgLS1tYWpvci1pbms6ICMwQjJBNEE7CiAgLS1tYWpvci1zdWI6ICMyNTUwN0M7CiAgLS1saW5rLWluazogIzBBNUFBNjsKICAtLW5lc3QtYmc6IHJnYmEoMjU1LDI1NSwyNTUsLjMwKTsKICAtLW5lc3QtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuNzUpOwogIC0tcm93LWxpbmU6IHJnYmEoMTAsNTAsMTAwLC4xNCk7CgogIC8qIOWwj+WNoeeJh++8iOacqumAieS4re+8iT0g55m96Imy56Oo56CC546755KDICovCiAgLS1zbWFsbC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuNzApIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4yNCkgMTAwJSk7CiAgLS1zbWFsbC1zb2xpZDogcmdiYSgyNTUsMjU1LDI1NSwuNDgpOwogIC0tc21hbGwtc29saWQtaG92ZXI6IHJnYmEoMjU1LDI1NSwyNTUsLjY2KTsKICAtLXNtYWxsLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXNtYWxsLXNoYWRvdzogaW5zZXQgMCAycHggMXB4ICNmZmYsIGluc2V0IDAgLTJweCA0cHggcmdiYSg2MCwxMjAsMTkwLC4zMCksIDAgNnB4IDEycHggLTZweCByZ2JhKDMwLDgwLDE1MCwuNDUpOwogIC0tc21hbGwtaW5rOiAjMEIyQTRBOwogIC0tc21hbGwtc3ViOiAjMkY1QTg2OwoKICAvKiDljprnjrvnkoPlnZfvvIjpgInkuK0gLyDlvZPliY3vvIk9IOS6ruiTnSAqLwogIC0tc2xhYi1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzdDQzRGQSAwJSwgIzNFOUNFRSAyNSUsICMxRjdBRTAgNzAlLCAjM0E5M0YwIDEwMCUpOwogIC0tc2xhYi1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45Mik7CiAgLS1zbGFiLXNoYWRvdzogaW5zZXQgMCAycHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjcwKSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDE1MCwyMTUsMjU1LC42MCksIGluc2V0IDNweCAwIDJweCByZ2JhKDI1NSwyNTUsMjU1LC4yOCksIGluc2V0IC00cHggMCAzcHggcmdiYSgxOTAsMjMwLDI1NSwuNDApLCAwIDAgMTRweCByZ2JhKDcwLDE2MCwyNTUsLjUwKSwgMCA4cHggMTZweCAtNnB4IHJnYmEoMjAsNzAsMTUwLC41NSk7CgogIC0tZ3JwLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC41NSksIHJnYmEoMjU1LDI1NSwyNTUsLjMyKSk7CiAgLS1ncnAtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOwogIC0tdGFiLWluazogIzBCMkE0QTsKICAtLXRhYi1hY3QtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICM4RUQwRkIgMCUsICMzQzlBRUMgMTAwJSk7CiAgLS10YWItYWN0LWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXRhYi1hY3QtZ2xvdzogMCAwIDEycHggcmdiYSg4MCwxNzAsMjU1LC43MCk7CgogIC0tYnRuLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC44MCksIHJnYmEoMjA1LDIyNSwyNDUsLjY1KSk7CiAgLS1idG4taW5rOiAjMEIyQTRBOwogIC0tYnRuLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLWFjdC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzVDQzRGQSAwJSwgIzFCOEJFNiAxMDAlKTsKICAtLWFjYzE6ICMxRjdBRTA7CiAgLS1hY2MyOiAjNEFBOEY1OwoKICAtLXRnLWJnOiB2YXIoLS1nbG9zcy1kYXJrKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgIzEyM0Y4MCAwJSwgIzIyNjhCOCAxMDAlKTsKCiAgLS1waWxsLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjRkZGRkZGIDAlLCAjRENFQkY5IDEwMCUpOwogIC0tcGlsbC1lZGdlOiAjRkZGRkZGOwogIC0tcGlsbC1nbG93OiAwIDAgMTJweCByZ2JhKDI1NSwyNTUsMjU1LC45NSksIDAgNHB4IDEwcHggLTRweCByZ2JhKDMwLDgwLDE1MCwuNDUpOwogIC0tcGlsbC1pbms6ICMwRjNGNkE7Cn0KCi8qID09PT09IOmhtemdouiDjOaZr+S4juWuveW6piA9PT09PSAqLwpodG1sLCBib2R5IHsgYmFja2dyb3VuZDogdmFyKC0tcGFnZS1iZykgZml4ZWQgIWltcG9ydGFudDsgfQoubWFpbiwgLm1haW4tcmlnaHQsICNtYWluY29udGVudCwgLmNvbnRhaW5lciwgLmNiaS1tYXAgeyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyB9CiNtYWluY29udGVudCwgLm1haW4gLmNvbnRhaW5lciwgLm1haW4tcmlnaHQgPiAuY29udGFpbmVyLCBtYWluID4gLmNvbnRhaW5lciB7CiAgbWF4LXdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IHdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IG1hcmdpbi1sZWZ0OiBhdXRvICFpbXBvcnRhbnQ7IG1hcmdpbi1yaWdodDogYXV0byAhaW1wb3J0YW50OwogIHBhZGRpbmctbGVmdDogNnB4ICFpbXBvcnRhbnQ7IHBhZGRpbmctcmlnaHQ6IDZweCAhaW1wb3J0YW50OyBib3gtc2l6aW5nOiBib3JkZXItYm94ICFpbXBvcnRhbnQ7Cn0KLmNiaS1tYXAgeyBtYXgtd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IGhlaWdodDogYXV0byAhaW1wb3J0YW50OyB9CgovKiA9PT09PSDpobXpnaLmoIfpopggKyDor7TmmI7vvJrkuIDlvKDlpKfljaHniYcgPT09PT0gKi8KLmNiaS1tYXAgPiBoMiwgI21haW5jb250ZW50ID4gaDIsIC5tYWluIGgyIHsKICBtYXJnaW46IDhweCAwIDAgIWltcG9ydGFudDsgcGFkZGluZzogMTJweCAxOHB4IDRweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNzAwOyBmb250LXNpemU6IDEuNGVtOwogIGNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWJpZy1iZykgIWltcG9ydGFudDsKICBib3JkZXI6IDFweCBzb2xpZCB2YXIoLS1iaWctZWRnZSkgIWltcG9ydGFudDsgYm9yZGVyLWJvdHRvbTogMCAhaW1wb3J0YW50OwogIGJvcmRlci1yYWRpdXM6IDE4cHggMThweCAwIDAgIWltcG9ydGFudDsgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjM1KSAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50Owp9Ci5jYmktbWFwLWRlc2NyIHsKICBtYXJnaW46IDAgMCAxMnB4ICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDJweCAxOHB4IDEycHggIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMDsKICBjb2xvcjogdmFyKC0tbWFqb3Itc3ViKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1iaWctYmcpICFpbXBvcnRhbnQ7CiAgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tYmlnLWVkZ2UpICFpbXBvcnRhbnQ7IGJvcmRlci10b3A6IDAgIWltcG9ydGFudDsKICBib3JkZXItcmFkaXVzOiAwIDAgMThweCAxOHB4ICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IGluc2V0IDAgLTFweCAycHggcmdiYSgyLDM1LDQwLC4yKSwgMCAxMHB4IDI2cHggLTEycHggcmdiYSg3LDUwLDkwLC40NSkgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50Owp9CgovKiA9PT09PSDpobXpnaLpobbpg6jlr7zoiKrvvIjlrqLmiLfnq6/orr7nva4gLyDoioLngrnorr7nva7igKbvvInvvJrnmb3oibLnjrvnkoPog7blm4ogPT09PT0gKi8KdWwudGFicyB7CiAgZGlzcGxheTogZmxleCAhaW1wb3J0YW50OyBmbGV4LXdyYXA6IHdyYXA7IGdhcDogNnB4OyBtYXJnaW46IDhweCAwIDE0cHggIWltcG9ydGFudDsgcGFkZGluZzogNXB4IDhweCAhaW1wb3J0YW50OwogIGxpc3Qtc3R5bGU6IG5vbmU7IHdpZHRoOiBmaXQtY29udGVudDsgbWF4LXdpZHRoOiAxMDAlOwogIGJhY2tncm91bmQ6IHJnYmEoMjU1LDI1NSwyNTUsLjgwKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCAjZmZmICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDk5OXB4OwogIGJveC1zaGFkb3c6IDAgNnB4IDE2cHggcmdiYSgzMCw3MCwxMTAsLjE2KSwgaW5zZXQgMCAycHggMnB4ICNmZmYsIGluc2V0IDAgLTJweCA0cHggcmdiYSgzMCwxMDAsMTkwLC4xMik7Cn0KdWwudGFicyA+IGxpIHsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IH0KdWwudGFicyA+IGxpID4gYSB7IGRpc3BsYXk6IGJsb2NrOyBwYWRkaW5nOiA2cHggMTVweCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiA5OTlweDsgZm9udC13ZWlnaHQ6IDYwMDsgY29sb3I6ICMxNDQwNkEgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgYm9yZGVyOiAwICFpbXBvcnRhbnQ7IG91dGxpbmU6IDAgIWltcG9ydGFudDsgdGV4dC1kZWNvcmF0aW9uOiBub25lOyBvcGFjaXR5OiAxICFpbXBvcnRhbnQ7IH0KdWwudGFicyA+IGxpLmFjdGl2ZSA+IGEsIHVsLnRhYnMgPiBsaS5zZWxlY3RlZCA+IGEgewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiAwIDAgMTBweCByZ2JhKDQ3LDE1NywyMzIsLjU1KSwgaW5zZXQgMCAxcHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjYpLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMCwzMCwxMTAsLjMwKTsKfQoKLyogPT09PT0g5YiG5Yy677ya5aSn5Y2h54mH77yb56ys5LqM5bGC5Y2K6YCP5piO77yb56ys5LiJ5bGC6LW35ouN5bmz77yI5raI6Zmk5aWX5aiD6L655qGG77yJID09PT09ICovCi5jYmktc2VjdGlvbiB7CiAgYm94LXNpemluZzogYm9yZGVyLWJveDsgaGVpZ2h0OiBhdXRvICFpbXBvcnRhbnQ7IG1heC1oZWlnaHQ6IG5vbmUgIWltcG9ydGFudDsgb3ZlcmZsb3c6IHZpc2libGUgIWltcG9ydGFudDsKICBtYXJnaW46IDAgMCAxNnB4ICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDE2cHggMThweCAhaW1wb3J0YW50OyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWJpZy1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tYmlnLWVkZ2UpICFpbXBvcnRhbnQ7CiAgYm9yZGVyLXJhZGl1czogMThweCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiB2YXIoLS1iaWctc2hhZG93KSAhaW1wb3J0YW50OwogIC13ZWJraXQtYmFja2Ryb3AtZmlsdGVyOiBub25lICFpbXBvcnRhbnQ7IGJhY2tkcm9wLWZpbHRlcjogbm9uZSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbiAuY2JpLXNlY3Rpb24gewogIG1hcmdpbjogMTBweCAwICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDE0cHggMTZweCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1uZXN0LWJnKSAhaW1wb3J0YW50OwogIGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLW5lc3QtZWRnZSkgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMTZweCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7CiAgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveCAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbiAuY2JpLXNlY3Rpb24gLmNiaS1zZWN0aW9uLAouY2JpLXNlY3Rpb24gLmNiaS1zZWN0aW9uLW5vZGUsIC5jYmktc2VjdGlvbiAuY2JpLXRhYmNvbnRhaW5lciwgLmNiaS1zZWN0aW9uIGZpZWxkc2V0LAouY2JpLXNlY3Rpb24gW2RhdGEtdGFiLXRpdGxlXSwgLmNiaS1zZWN0aW9uIFtkYXRhLXRhYl0gewogIGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7CiAgcGFkZGluZzogMCAhaW1wb3J0YW50OyBtYXJnaW4tbGVmdDogMCAhaW1wb3J0YW50OyBtYXJnaW4tcmlnaHQ6IDAgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMCAhaW1wb3J0YW50OwogIHdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IGJveC1zaXppbmc6IGJvcmRlci1ib3ggIWltcG9ydGFudDsKfQouY2JpLXNlY3Rpb24gLmNiaS1zZWN0aW9uIC5jYmktc2VjdGlvbiB7IG1hcmdpbjogNnB4IDAgIWltcG9ydGFudDsgfQouY2JpLXNlY3Rpb24gPiBoMywgLmNiaS1zZWN0aW9uID4gbGVnZW5kLCAuY2JpLXNlY3Rpb24gPiBoNCwgLmNiaS1zZWN0aW9uLW5vZGUgPiBoMywgLmNiaS1zZWN0aW9uLXRpdGxlIHsKICBtYXJnaW46IDAgMCAxMHB4OyBwYWRkaW5nOiAwOyBmb250LXdlaWdodDogNzAwOyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDAgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbi1kZXNjciwgLmNiaS10YWItZGVzY3IgeyBkaXNwbGF5OiBibG9jazsgZm9udC13ZWlnaHQ6IDYwMDsgY29sb3I6IHZhcigtLW1ham9yLXN1YikgIWltcG9ydGFudDsgbWFyZ2luLWJvdHRvbTogMTBweDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OyB9Ci5jYmktc2VjdGlvbiBwLCAuY2JpLXNlY3Rpb24gbGksIC5jYmktc2VjdGlvbiBkdCwgLmNiaS1zZWN0aW9uIGRkLCAuY2JpLXNlY3Rpb24gbGFiZWwsIC5jYmktc2VjdGlvbiAuaGVscC1ibG9jayB7IGNvbG9yOiB2YXIoLS1tYWpvci1pbmspOyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyB9Ci5jYmktc2VjdGlvbiBhIHsgY29sb3I6IHZhcigtLWxpbmstaW5rKSAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNzAwOyB9CgovKiA9PT09PSDnirbmgIHmoI/vvJrov5DooYznirbmgIHlgZrmiJAgM0Qg546755KD6IO25ZuKID09PT09ICovCiNzdGF0dXNfYmFyIHsgcGFkZGluZzogMTJweCAxNnB4ICFpbXBvcnRhbnQ7IH0KI3NlcnZpY2Vfc3RhdHVzIHsKICBkaXNwbGF5OiBibG9jazsgd2lkdGg6IGZpdC1jb250ZW50OyBtYXgtd2lkdGg6IDEwMCU7IG1hcmdpbjogMCAhaW1wb3J0YW50OyBwYWRkaW5nOiA5cHggMjBweDsgYm9yZGVyLXJhZGl1czogMjBweDsKICBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBsaW5lLWhlaWdodDogMS41NTsKICBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcy1kYXJrKSwgcmdiYSgyNTUsMjU1LDI1NSwuMTApOyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDEzMCwyMzUsMjE1LC43MCk7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjM1KSwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDAsMjUsMzAsLjMwKSwgMCAwIDE2cHggcmdiYSg0NSwyMTIsMTkxLC4yOCk7Cn0KI3NlcnZpY2Vfc3RhdHVzIGVtLCAjc2VydmljZV9zdGF0dXMgc3Ryb25nLCAjc2VydmljZV9zdGF0dXMgc3BhbiB7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IH0KI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJjb2xvcjpncmVlbiJdLCAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9IjE2YTM0YSJdIHsgY29sb3I6ICM4REY1QzAgIWltcG9ydGFudDsgfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOnJlZCJdLCAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImRjMjYyNiJdIHsgY29sb3I6ICNGRkIwQjAgIWltcG9ydGFudDsgfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImQ5NzcwNiJdIHsgY29sb3I6ICNGRkQ2ODQgIWltcG9ydGFudDsgfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImZvbnQtd2VpZ2h0OmJvbGQiXSB7IHBhZGRpbmc6IDAgOXB4OyBib3JkZXItcmFkaXVzOiA5OTlweDsgYmFja2dyb3VuZDogcmdiYSgwLDAsMCwuMzApOyBib3JkZXI6IDFweCBzb2xpZCBjdXJyZW50Q29sb3I7IH0KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gI3NlcnZpY2Vfc3RhdHVzIHsgYmFja2dyb3VuZDogdmFyKC0tZ2xvc3MpLCByZ2JhKDI1NSwyNTUsMjU1LC41NSk7IGJvcmRlci1jb2xvcjogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOyBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDI1LDk1LDE5MCwuMjApLCAwIDZweCAxNHB4IC02cHggcmdiYSgxMCw2MCwxMzAsLjQwKTsgfQo6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOmdyZWVuIl0sCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iMTZhMzRhIl0geyBjb2xvcjogIzBCNkIzQSAhaW1wb3J0YW50OyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6cmVkIl0sCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iZGMyNjI2Il0geyBjb2xvcjogI0IwMTkxOSAhaW1wb3J0YW50OyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iZDk3NzA2Il0geyBjb2xvcjogIzhBNEYwNSAhaW1wb3J0YW50OyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iZm9udC13ZWlnaHQ6Ym9sZCJdIHsgYmFja2dyb3VuZDogcmdiYSgyNTUsMjU1LDI1NSwuODUpOyB9CgovKiA9PT09PSDnirbmgIHmloflrZfvvIjpgJrov4cgLyDlpLHotKUgLyDniYjmnKzlj7cgLyDmnKrmo4Dmn6XvvInvvJrlgZrmiJDpq5jlr7nmr5TlsI/og7blm4rvvIzkuI3lho3nu7/lrZfokL3lnKjnu7/lupXkuIogPT09PT0gKi8KLmNiaS12YWx1ZS1maWVsZCBbc3R5bGUqPSJncmVlbiJdLCAuY2JpLXZhbHVlLWZpZWxkIFtzdHlsZSo9InJlZCJdOm5vdCguY2JpLWJ1dHRvbiksCi5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0iZ3JheSJdLCAuY2JpLXZhbHVlLWZpZWxkIFtzdHlsZSo9ImdyZXkiXSwgLmNiaS12YWx1ZS1maWVsZCBbc3R5bGUqPSJvcmFuZ2UiXSB7CiAgZGlzcGxheTogaW5saW5lLWJsb2NrOyBtYXJnaW4tbGVmdDogOHB4OyBwYWRkaW5nOiAycHggMTNweDsgYm9yZGVyLXJhZGl1czogOTk5cHg7IGZvbnQtd2VpZ2h0OiA2MDA7IGxpbmUtaGVpZ2h0OiAxLjU7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjcpLCBpbnNldCAwIC0ycHggNHB4IHJnYmEoMCwwLDAsLjE4KSwgMCAzcHggOHB4IC0ycHggcmdiYSgwLDAsMCwuMzUpOwp9Ci5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0iZ3JlZW4iXSB7IGNvbG9yOiAjMDQzNzFFICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMDQzNzFFICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgIzhERjVDMCwgIzM0RDM5OSkgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlLWZpZWxkIFtzdHlsZSo9InJlZCJdOm5vdCguY2JpLWJ1dHRvbikgeyBjb2xvcjogIzRBMDgwOCAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzRBMDgwOCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNGRkMyQzIsICNGODcxNzEpICFpbXBvcnRhbnQ7IH0KLmNiaS12YWx1ZS1maWVsZCBbc3R5bGUqPSJncmF5Il0sIC5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0iZ3JleSJdIHsgY29sb3I6ICMxRTJCM0IgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICMxRTJCM0IgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tZ2xvc3MpLCBsaW5lYXItZ3JhZGllbnQoMTM1ZGVnLCAjRURGMkY4LCAjQzREMkUyKSAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0ib3JhbmdlIl0geyBjb2xvcjogIzRBMkEwMiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzRBMkEwMiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNGRkUyQTgsICNGNUIwNEEpICFpbXBvcnRhbnQ7IH0KCi8qID09PT09IOWIhuWMuuWGheagh+etvu+8iOi3r+eUseiuvue9riAvIEROUyDorr7nva4gLyDorqLpmIUg4oCm77yJ77yaM0Qg546755KD6IO25ZuK77yM6YCJ5Lit5Y+Y5Lqu6JOd5Y+R5YWJID09PT09ICovCi5jYmktdGFibWVudSB7IGRpc3BsYXk6IGZsZXggIWltcG9ydGFudDsgZmxleC13cmFwOiB3cmFwOyBnYXA6IDEwcHg7IG1hcmdpbjogNHB4IDAgMTRweCAhaW1wb3J0YW50OyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBsaXN0LXN0eWxlOiBub25lOyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IH0KLmNiaS10YWJtZW51ID4gbGkgeyBtYXJnaW46IDAgIWltcG9ydGFudDsgfQouY2JpLXRhYm1lbnUgPiBsaSA+IGEgewogIGRpc3BsYXk6IGJsb2NrOyBwYWRkaW5nOiA4cHggMThweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNjAwOyBib3JkZXItcmFkaXVzOiA5OTlweCAhaW1wb3J0YW50OyB0ZXh0LWRlY29yYXRpb246IG5vbmU7CiAgY29sb3I6IHZhcigtLXNtYWxsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tc21hbGwtYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLXNtYWxsLWVkZ2UpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogdmFyKC0tc21hbGwtc2hhZG93KTsgb3BhY2l0eTogMSAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyBvdXRsaW5lOiAwICFpbXBvcnRhbnQ7Cn0KLmNiaS10YWJtZW51ID4gbGk6aG92ZXIgPiBhIHsgZmlsdGVyOiBicmlnaHRuZXNzKDEuMDcpOyB9Ci5jYmktdGFibWVudSA+IGxpLmNiaS10YWIgPiBhLCAuY2JpLXRhYm1lbnUgPiBsaS5hY3RpdmUgPiBhIHsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1hY3QtYmcpICFpbXBvcnRhbnQ7IGJvcmRlci1jb2xvcjogcmdiYSgyNTUsMjU1LDI1NSwuOSkgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiAwIDAgMTRweCByZ2JhKDQ3LDE1NywyMzIsLjgwKSwgaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjY1KSwgaW5zZXQgMCAtNHB4IDhweCByZ2JhKDAsMzAsMTEwLC4zNSk7Cn0KCi8qID09PT09IOmAiemhueihjO+8muW5s+mTuiArIOe7huWIhumalOe6vyA9PT09PSAqLwouY2JpLXZhbHVlIHsKICBib3gtc2l6aW5nOiBib3JkZXItYm94OyBkaXNwbGF5OiBmbGV4OyBmbGV4LXdyYXA6IHdyYXA7IGFsaWduLWl0ZW1zOiBmbGV4LXN0YXJ0OwogIG1hcmdpbjogMCAhaW1wb3J0YW50OyBwYWRkaW5nOiAxMHB4IDRweCAhaW1wb3J0YW50OyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3JkZXItYm90dG9tOiAxcHggc29saWQgdmFyKC0tcm93LWxpbmUpICFpbXBvcnRhbnQ7CiAgYm9yZGVyLXJhZGl1czogMCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7Cn0KLmNiaS12YWx1ZS5oaWRkZW4sIC5jYmktdmFsdWVbaGlkZGVuXSB7IGRpc3BsYXk6IG5vbmUgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlOmxhc3QtY2hpbGQgeyBib3JkZXItYm90dG9tOiAwICFpbXBvcnRhbnQ7IH0KLmNiaS12YWx1ZSA+IC5jYmktdmFsdWUtdGl0bGUgeyBmbGV4OiAwIDAgMTYwcHggIWltcG9ydGFudDsgd2lkdGg6IDE2MHB4ICFpbXBvcnRhbnQ7IG1heC13aWR0aDogMTYwcHggIWltcG9ydGFudDsgbWluLXdpZHRoOiAwICFpbXBvcnRhbnQ7IHBhZGRpbmctcmlnaHQ6IDEycHggIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBvcGFjaXR5OiAxICFpbXBvcnRhbnQ7IH0KLmNiaS12YWx1ZSA+IC5jYmktdmFsdWUtZmllbGQgeyBmbGV4OiAxIDEgMCAhaW1wb3J0YW50OyB3aWR0aDogYXV0byAhaW1wb3J0YW50OyBtaW4td2lkdGg6IDAgIWltcG9ydGFudDsgbWF4LXdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IGNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IH0KLmNiaS12YWx1ZS1kZXNjcmlwdGlvbiB7IGZvbnQtd2VpZ2h0OiA2MDA7IGNvbG9yOiB2YXIoLS1tYWpvci1zdWIpICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlLWZpZWxkIGxhYmVsLCAuY2JpLXZhbHVlLWZpZWxkIHNtYWxsLCAuY2JpLXZhbHVlLWZpZWxkIHN0cm9uZywgLmNiaS12YWx1ZS1maWVsZCBzcGFuIHsgY29sb3I6IGluaGVyaXQ7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IH0KLyog6IqC54K56YCJ5oup5Zmo5omA5Zyo6KGM77ya6ZqQ6JeP5qCH6aKY77yM5pW06KGM6ZO65ruh77yI6KKr5L6d6LWW6aG56ZqQ6JeP55qE6KGM5LuN54S25L+d5oyB6ZqQ6JeP77yJICovCi5jYmktdmFsdWU6aGFzKC5ocC11cykgeyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7IG1hcmdpbjogNHB4IDAgIWltcG9ydGFudDsgYm9yZGVyOiAwICFpbXBvcnRhbnQ7IH0KLmNiaS12YWx1ZTpoYXMoLmhwLXVzKTpub3QoLmhpZGRlbik6bm90KFtoaWRkZW5dKTpub3QoW3N0eWxlKj0iZGlzcGxheTogbm9uZSJdKTpub3QoW3N0eWxlKj0iZGlzcGxheTpub25lIl0pIHsgZGlzcGxheTogYmxvY2sgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlOmhhcyguaHAtdXMpID4gLmNiaS12YWx1ZS10aXRsZSB7IGRpc3BsYXk6IG5vbmUgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlOmhhcyguaHAtdXMpID4gLmNiaS12YWx1ZS1maWVsZCB7IGRpc3BsYXk6IGJsb2NrICFpbXBvcnRhbnQ7IHdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IG1heC13aWR0aDogMTAwJSAhaW1wb3J0YW50OyB9CgovKiA9PT09PSDooajmoLzvvJrmlbTooYzpk7rmu6HvvJvooYwgPSAzRCDnjrvnkoPlsI/ljaHniYcgPT09PT0gKi8KLmNiaS1zZWN0aW9uLXRhYmxlLCB0YWJsZS50YWJsZSwgLnRhYmxlIHsgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveDsgaGVpZ2h0OiBhdXRvICFpbXBvcnRhbnQ7IG1heC1oZWlnaHQ6IG5vbmUgIWltcG9ydGFudDsgb3ZlcmZsb3c6IHZpc2libGUgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgfQouY2JpLXNlY3Rpb24tdGFibGUtdGl0bGVzIC50aCwgLmNiaS1zZWN0aW9uLXRhYmxlLXRpdGxlcyB0aCwgLnRhYmxlIC50ci50YWJsZS10aXRsZXMgLnRoLCB0YWJsZS50YWJsZSB0aCwgLnRhYmxlIC50aCB7CiAgZm9udC13ZWlnaHQ6IDcwMCAhaW1wb3J0YW50OyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDAgIWltcG9ydGFudDsKICBib3JkZXItYm90dG9tOiAycHggc29saWQgdmFyKC0tcm93LWxpbmUpICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDhweCAxMHB4ICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsKfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LCAudGFibGUgLnRyLmNiaS1zZWN0aW9uLXRhYmxlLXJvdyB7CiAgY29sb3I6IHZhcigtLXNtYWxsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tc21hbGwtc29saWQpICFpbXBvcnRhbnQ7IGJhY2tncm91bmQtaW1hZ2U6IG5vbmUgIWltcG9ydGFudDsgYm94LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbi10YWJsZS1yb3cgPiAudGQsIC5jYmktc2VjdGlvbi10YWJsZS1yb3cgdGQsIC50YWJsZSAudHIuY2JpLXNlY3Rpb24tdGFibGUtcm93ID4gLnRkIHsKICBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kLWltYWdlOiBub25lICFpbXBvcnRhbnQ7IGNvbG9yOiB2YXIoLS1zbWFsbC1pbmspICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsKICBib3JkZXItYm90dG9tOiAxcHggc29saWQgdmFyKC0tc21hbGwtZWRnZSkgIWltcG9ydGFudDsKfQouY2JpLXNlY3Rpb24tdGFibGUtcm93IGEsIC5jYmktc2VjdGlvbi10YWJsZS1yb3cgc21hbGwgeyBjb2xvcjogdmFyKC0tc21hbGwtaW5rKSAhaW1wb3J0YW50OyB9Ci5jYmktc2VjdGlvbi10YWJsZS1yb3c6aG92ZXIsIC50YWJsZSAudHIuY2JpLXNlY3Rpb24tdGFibGUtcm93OmhvdmVyIHsgYmFja2dyb3VuZDogdmFyKC0tc21hbGwtc29saWQtaG92ZXIpICFpbXBvcnRhbnQ7IH0KLmNiaS1zZWN0aW9uLXRhYmxlLXJvdzpoYXMoaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCkgeyBib3gtc2hhZG93OiBpbnNldCA1cHggMCAwIHZhcigtLWFjYzIpICFpbXBvcnRhbnQ7IH0KLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1ub2RlLWN1cnJlbnQgeyBib3gtc2hhZG93OiBpbnNldCA1cHggMCAwICMzNEQzOTkgIWltcG9ydGFudDsgfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5vZGUtc2VsZWN0ZWQgeyBib3gtc2hhZG93OiBpbnNldCA1cHggMCAwICNGODcxNzEgIWltcG9ydGFudDsgfQoKLyogPT09PT0g5oyJ6ZKu77yaM0Qg546755KD6IO25ZuKID09PT09ICovCi5jYmktYnV0dG9uLCBidXR0b24uYnRuLCAuYnRuLCAuY2JpLXBhZ2UtYWN0aW9ucyAuY2JpLWRyb3Bkb3duIHsKICBmb250LXdlaWdodDogNjAwICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHJnYmEoMjU1LDI1NSwyNTUsLjkpICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDk5OXB4ICFpbXBvcnRhbnQ7CiAgY29sb3I6IHZhcigtLWN0bC1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyBvcGFjaXR5OiAxICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogdmFyKC0tZ2xvc3MpLCBsaW5lYXItZ3JhZGllbnQoMTM1ZGVnLCAjRjZGQUZGLCAjQzlERkY2KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMjUsOTUsMTkwLC4yMiksIDAgNXB4IDEwcHggLTNweCByZ2JhKDgsNDAsOTAsLjQwKSAhaW1wb3J0YW50Owp9Ci5jYmktYnV0dG9uLWFjdGlvbiwgLmNiaS1idXR0b24tYXBwbHksIC5jYmktYnV0dG9uLXNhdmUsIC5jYmktYnV0dG9uLXBvc2l0aXZlLCAuY2JpLWJ1dHRvbi1hZGQsCi5jYmktcGFnZS1hY3Rpb25zIC5jYmktZHJvcGRvd24sIC5jYmktZHJvcGRvd24uYnRuLCAuY2JpLWRyb3Bkb3duW2NsYXNzKj0iY2JpLWJ1dHRvbiJdIHsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1hY3QtYmcpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjYpLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMCwzMCwxMTAsLjM1KSwgMCA1cHggMTBweCAtM3B4IHJnYmEoOCw0MCwxMTAsLjUwKSAhaW1wb3J0YW50Owp9Ci5jYmktYnV0dG9uLW5lZ2F0aXZlLCAuY2JpLWJ1dHRvbi1yZW1vdmUsIC5jYmktYnV0dG9uLXJlc2V0IHsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgI0U1NDg0RCwgI0YyNzA2QSkgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggcmdiYSgyNTUsMjU1LDI1NSwuNTUpLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMTIwLDAsMTAsLjMwKSwgMCA1cHggMTBweCAtM3B4IHJnYmEoMTUwLDIwLDMwLC40NSkgIWltcG9ydGFudDsKfQouY2JpLWJ1dHRvbi1lZGl0LCAuY2JpLWJ1dHRvbi1uZXV0cmFsIHsgY29sb3I6IHZhcigtLWN0bC1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyB9Ci5jYmktYnV0dG9uOmhvdmVyLCBidXR0b24uYnRuOmhvdmVyIHsgZmlsdGVyOiBicmlnaHRuZXNzKDEuMDcpOyB9Ci5jYmktYnV0dG9uW2Rpc2FibGVkXSwgYnV0dG9uLmJ0bltkaXNhYmxlZF0geyBvcGFjaXR5OiAuNzIgIWltcG9ydGFudDsgZmlsdGVyOiBzYXR1cmF0ZSguNyk7IGN1cnNvcjogZGVmYXVsdDsgfQovKiDlupXpg6jmjInpkq7ljLrlubLlh4DjgIHkuI3lpZfoibLlnZcgKi8KLmNiaS1wYWdlLWFjdGlvbnMsIC5jYmktcGFnZS1hY3Rpb25zID4gZGl2LCAucGFnZS1hY3Rpb25zLCAuY2JpLXNlY3Rpb24tYWN0aW9ucyB7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IH0KLyog44CM5L+d5a2Y5bm25bqU55So44CN5LiL5ouJ5oyJ6ZKu77ya5qCH6aKY5paH5a2X5peg55m95bqV5pa55Z2X77yM5bGV5byA5ZCO5omN5piv55m96Imy6I+c5Y2VICovCi5jYmktcGFnZS1hY3Rpb25zIC5jYmktZHJvcGRvd24gPiB1bCwgLmNiaS1kcm9wZG93bi5idG4gPiB1bCwgLmNiaS1kcm9wZG93bltjbGFzcyo9ImNiaS1idXR0b24iXSA+IHVsIHsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgYm9yZGVyOiAwICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgfQouY2JpLXBhZ2UtYWN0aW9ucyAuY2JpLWRyb3Bkb3duID4gdWwgPiBsaSwgLmNiaS1kcm9wZG93bi5idG4gPiB1bCA+IGxpLCAuY2JpLWRyb3Bkb3duW2NsYXNzKj0iY2JpLWJ1dHRvbiJdID4gdWwgPiBsaSwKLmNiaS1wYWdlLWFjdGlvbnMgLmNiaS1kcm9wZG93biA+IHVsID4gbGkgPiAqLCAuY2JpLWRyb3Bkb3duLmJ0biA+IHVsID4gbGkgPiAqIHsKICBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7Cn0KLmNiaS1wYWdlLWFjdGlvbnMgLmNiaS1kcm9wZG93biA+IC5vcGVuLCAuY2JpLWRyb3Bkb3duLmJ0biA+IC5vcGVuLCAuY2JpLWRyb3Bkb3duW2NsYXNzKj0iY2JpLWJ1dHRvbiJdID4gLm9wZW4geyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBib3JkZXItbGVmdDogMXB4IHNvbGlkIHJnYmEoMjU1LDI1NSwyNTUsLjU1KSAhaW1wb3J0YW50OyB9Ci5jYmktcGFnZS1hY3Rpb25zIC5jYmktZHJvcGRvd25bb3Blbl0gPiB1bC5kcm9wZG93biwgLmNiaS1kcm9wZG93bi5idG5bb3Blbl0gPiB1bC5kcm9wZG93biwgLmNiaS1kcm9wZG93bltjbGFzcyo9ImNiaS1idXR0b24iXVtvcGVuXSA+IHVsLmRyb3Bkb3duIHsgYmFja2dyb3VuZDogI2ZmZiAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAxNHB4ICFpbXBvcnRhbnQ7IH0KLmNiaS1wYWdlLWFjdGlvbnMgLmNiaS1kcm9wZG93bltvcGVuXSA+IHVsLmRyb3Bkb3duID4gbGksIC5jYmktZHJvcGRvd24uYnRuW29wZW5dID4gdWwuZHJvcGRvd24gPiBsaSwgLmNiaS1kcm9wZG93bltjbGFzcyo9ImNiaS1idXR0b24iXVtvcGVuXSA+IHVsLmRyb3Bkb3duID4gbGkgewogIGNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6ICNmZmYgIWltcG9ydGFudDsKfQouY2JpLXBhZ2UtYWN0aW9ucyAuY2JpLWRyb3Bkb3duW29wZW5dID4gdWwuZHJvcGRvd24gPiBsaTpob3ZlciwgLmNiaS1kcm9wZG93bi5idG5bb3Blbl0gPiB1bC5kcm9wZG93biA+IGxpOmhvdmVyIHsgYmFja2dyb3VuZDogI0UxRUZGRCAhaW1wb3J0YW50OyB9Ci5jYmktc2VjdGlvbi1jcmVhdGUgeyBkaXNwbGF5OiBmbGV4OyBmbGV4LXdyYXA6IHdyYXA7IGFsaWduLWl0ZW1zOiBjZW50ZXI7IGdhcDogMTBweDsgbWFyZ2luLXRvcDogMTJweDsgfQoKLyogPT09PT0g5aSN6YCJ5qGGIC8g5Y2V6YCJ5qGG77yaM0Qg546755KD77yM6YCJ5Lit5Lqu6JOd77yI5Y6L6L+H5Li76aKY6Ieq5bim55qE6I2n5YWJ57u/77yJID09PT09ICovCmlucHV0W3R5cGU9Y2hlY2tib3hdLCBpbnB1dFt0eXBlPXJhZGlvXSB7CiAgLXdlYmtpdC1hcHBlYXJhbmNlOiBub25lICFpbXBvcnRhbnQ7IGFwcGVhcmFuY2U6IG5vbmUgIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveDsKICB3aWR0aDogMjFweCAhaW1wb3J0YW50OyBoZWlnaHQ6IDIxcHggIWltcG9ydGFudDsgbWluLXdpZHRoOiAyMXB4OyBtYXJnaW46IDAgIWltcG9ydGFudDsgcGFkZGluZzogMCAhaW1wb3J0YW50OyBmbGV4OiAwIDAgYXV0bzsgY3Vyc29yOiBwb2ludGVyOyB2ZXJ0aWNhbC1hbGlnbjogbWlkZGxlOyBwb3NpdGlvbjogcmVsYXRpdmU7CiAgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0RDRUFGOCkgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tY3RsLWVkZ2UpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggM3B4IHJnYmEoMjUsOTUsMTkwLC4yNSksIDAgMXB4IDAgcmdiYSgyNTUsMjU1LDI1NSwuNykgIWltcG9ydGFudDsgYWNjZW50LWNvbG9yOiB2YXIoLS1hY2MxKSAhaW1wb3J0YW50Owp9CmlucHV0W3R5cGU9Y2hlY2tib3hdIHsgYm9yZGVyLXJhZGl1czogN3B4ICFpbXBvcnRhbnQ7IH0KaW5wdXRbdHlwZT1yYWRpb10geyBib3JkZXItcmFkaXVzOiA1MCUgIWltcG9ydGFudDsgfQppbnB1dFt0eXBlPWNoZWNrYm94XTo6YmVmb3JlLCBpbnB1dFt0eXBlPWNoZWNrYm94XTo6YWZ0ZXIsIGlucHV0W3R5cGU9cmFkaW9dOjpiZWZvcmUsIGlucHV0W3R5cGU9cmFkaW9dOjphZnRlciB7IGNvbnRlbnQ6IG5vbmUgIWltcG9ydGFudDsgZGlzcGxheTogbm9uZSAhaW1wb3J0YW50OyB9Cmh0bWwgaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCB7CiAgYmFja2dyb3VuZDogdXJsKCJkYXRhOmltYWdlL3N2Zyt4bWwsJTNDc3ZnIHhtbG5zPSdodHRwOi8vd3d3LnczLm9yZy8yMDAwL3N2Zycgdmlld0JveD0nMCAwIDIwIDIwJyUzRSUzQ3BhdGggZD0nTTUgMTAuNWwzLjIgMy4yTDE1IDYuOCcgZmlsbD0nbm9uZScgc3Ryb2tlPSd3aGl0ZScgc3Ryb2tlLXdpZHRoPScyLjYnIHN0cm9rZS1saW5lY2FwPSdyb3VuZCcgc3Ryb2tlLWxpbmVqb2luPSdyb3VuZCcvJTNFJTNDL3N2ZyUzRSIpIGNlbnRlciAvIDEwMCUgMTAwJSBuby1yZXBlYXQsIHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsKICBib3JkZXItY29sb3I6ICNmZmYgIWltcG9ydGFudDsgYm94LXNoYWRvdzogMCAwIDhweCByZ2JhKDQ3LDE1NywyMzIsLjYpLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMCwzMCwxMTAsLjM1KSAhaW1wb3J0YW50Owp9Cmh0bWwgaW5wdXRbdHlwZT1yYWRpb106Y2hlY2tlZCB7CiAgYmFja2dyb3VuZDogcmFkaWFsLWdyYWRpZW50KGNpcmNsZSwgI2ZmZiAwIDMwJSwgcmdiYSgyNTUsMjU1LDI1NSwwKSAzNCUpLCB2YXIoLS1hY3QtYmcpICFpbXBvcnRhbnQ7CiAgYm9yZGVyLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IDAgMCA4cHggcmdiYSg0NywxNTcsMjMyLC42KSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDAsMzAsMTEwLC4zNSkgIWltcG9ydGFudDsKfQoKLyogPT09PT0g6L6T5YWl5qGGIC8g5LiL5ouJIC8g5paH5pys5qGG77ya55m95bqV5rex5a2X77yM5YaF5Ye556uL5L2TID09PT09ICovCmlucHV0Om5vdChbdHlwZT1jaGVja2JveF0pOm5vdChbdHlwZT1yYWRpb10pOm5vdChbdHlwZT1idXR0b25dKTpub3QoW3R5cGU9c3VibWl0XSk6bm90KFt0eXBlPXJlc2V0XSk6bm90KFt0eXBlPWhpZGRlbl0pOm5vdChbdHlwZT1yYW5nZV0pOm5vdCguY2JpLWJ1dHRvbiksCnNlbGVjdCwgdGV4dGFyZWEgewogIGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgY2FyZXQtY29sb3I6IHZhcigtLWN0bC1pbmspICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0YzRjhGRSAwJSwgI0ZGRkZGRiA0MCUpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWN0bC1lZGdlKSAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAxMnB4ICFpbXBvcnRhbnQ7IGZvbnQtd2VpZ2h0OiA2MDA7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggNHB4IHJnYmEoMjUsOTUsMTkwLC4xOCksIDAgMXB4IDAgcmdiYSgyNTUsMjU1LDI1NSwuNykgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50Owp9CmlucHV0OmZvY3VzLCBzZWxlY3Q6Zm9jdXMsIHRleHRhcmVhOmZvY3VzIHsgYm9yZGVyLWNvbG9yOiB2YXIoLS1hY2MyKSAhaW1wb3J0YW50OyBvdXRsaW5lOiBub25lICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDRweCByZ2JhKDI1LDk1LDE5MCwuMTgpLCAwIDAgMCAzcHggcmdiYSg0NywxNTcsMjMyLC4zMikgIWltcG9ydGFudDsgfQppbnB1dDo6cGxhY2Vob2xkZXIsIHRleHRhcmVhOjpwbGFjZWhvbGRlciB7IGNvbG9yOiAjNUE3QTk4ICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjNUE3QTk4ICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgfQouY2JpLXZhbHVlLWZpZWxkIHRleHRhcmVhIHsgbWluLWhlaWdodDogOTBweDsgb3ZlcmZsb3c6IGhpZGRlbiAhaW1wb3J0YW50OyByZXNpemU6IHZlcnRpY2FsOyBsaW5lLWhlaWdodDogMS41NTsgfQoKLyog5LiL5ouJ6YCJ5oup5qGG77yI5pmu6YCa77yJICovCi5jYmktZHJvcGRvd246bm90KC5idG4pOm5vdChbY2xhc3MqPSJjYmktYnV0dG9uIl0pIHsKICBjb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0YzRjhGRSAwJSwgI0ZGRkZGRiA0MCUpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWN0bC1lZGdlKSAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAxMnB4ICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggNHB4IHJnYmEoMjUsOTUsMTkwLC4xOCksIDAgMXB4IDAgcmdiYSgyNTUsMjU1LDI1NSwuNykgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDcwMDsKfQouY2JpLWRyb3Bkb3duOm5vdCguYnRuKTpub3QoW2NsYXNzKj0iY2JpLWJ1dHRvbiJdKTpmb2N1cy13aXRoaW4sIC5jYmktZHJvcGRvd25bb3Blbl06bm90KC5idG4pIHsgYm9yZGVyLWNvbG9yOiB2YXIoLS1hY2MyKSAhaW1wb3J0YW50OyBib3gtc2hhZG93OiAwIDAgMCAzcHggcmdiYSg0NywxNTcsMjMyLC4zMikgIWltcG9ydGFudDsgb3V0bGluZTogbm9uZSAhaW1wb3J0YW50OyB9Ci5jYmktZHJvcGRvd246bm90KC5idG4pOm5vdChbY2xhc3MqPSJjYmktYnV0dG9uIl0pID4gdWwgPiBsaSB7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgfQouY2JpLWRyb3Bkb3duW29wZW5dIHsgcG9zaXRpb246IHJlbGF0aXZlICFpbXBvcnRhbnQ7IHotaW5kZXg6IDEwMDAwMSAhaW1wb3J0YW50OyB9Ci5jYmktZHJvcGRvd25bb3Blbl0gPiB1bC5kcm9wZG93biB7IHotaW5kZXg6IDEwMDAwMiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiAjZmZmICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWN0bC1lZGdlKSAhaW1wb3J0YW50OyBib3gtc2hhZG93OiAwIDEwcHggMjhweCByZ2JhKDAsMCwwLC4yOCkgIWltcG9ydGFudDsgfQouY2JpLWRyb3Bkb3duW29wZW5dID4gdWwuZHJvcGRvd24gPiBsaSB7IGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogI2ZmZiAhaW1wb3J0YW50OyB9Ci5jYmktZHJvcGRvd25bb3Blbl0gPiB1bC5kcm9wZG93biA+IGxpOmhvdmVyIHsgYmFja2dyb3VuZDogI0UxRUZGRCAhaW1wb3J0YW50OyB9Ci5jYmktZHJvcGRvd25bb3Blbl0gPiB1bC5kcm9wZG93biA+IGxpW3NlbGVjdGVkXSB7IGJhY2tncm91bmQ6ICNDRkU0RkIgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMDsgfQouY2JpLXNlY3Rpb246aGFzKC5jYmktZHJvcGRvd25bb3Blbl0pLCAuY2JpLXZhbHVlOmhhcyguY2JpLWRyb3Bkb3duW29wZW5dKSB7IHBvc2l0aW9uOiByZWxhdGl2ZSAhaW1wb3J0YW50OyB6LWluZGV4OiAxMDAwMDAgIWltcG9ydGFudDsgb3ZlcmZsb3c6IHZpc2libGUgIWltcG9ydGFudDsgfQoKLyogPT09PT0g5Yqo5oCB5YiX6KGo77yIRE5TIOacjeWKoeWZqCAvIOiuoumYheWcsOWdgO+8ie+8mjNEIOeZveiJsuiDtuWbiu+8jOerlue6v+WcqOaWh+Wtl+S5i+WQju+8jOKclSDlnKjmnIDlj7MgPT09PT0gKi8KLmNiaS1keW5saXN0IHsgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWF4LXdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IGRpc3BsYXk6IGZsZXggIWltcG9ydGFudDsgZmxleC1kaXJlY3Rpb246IGNvbHVtbiAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogZmxleC1zdGFydCAhaW1wb3J0YW50OyBnYXA6IDhweCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDAgIWltcG9ydGFudDsgcGFkZGluZzogMCAhaW1wb3J0YW50OyB9Ci5jYmktZHlubGlzdCA+IC5pdGVtIHsKICBwb3NpdGlvbjogcmVsYXRpdmU7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7IGRpc3BsYXk6IGlubGluZS1mbGV4ICFpbXBvcnRhbnQ7IGFsaWduLWl0ZW1zOiBjZW50ZXI7IHdpZHRoOiBmaXQtY29udGVudCAhaW1wb3J0YW50OyBtYXgtd2lkdGg6IDEwMCUgIWltcG9ydGFudDsKICBtaW4taGVpZ2h0OiAzOHB4OyBtYXJnaW46IDAgIWltcG9ydGFudDsgcGFkZGluZzogN3B4IDUwcHggN3B4IDE2cHggIWltcG9ydGFudDsgb3ZlcmZsb3c6IGhpZGRlbiAhaW1wb3J0YW50OwogIGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjRkZGRkZGIDAlLCAjRTRGMEZDIDEwMCUpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkICNmZmYgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogOTk5cHggIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDI1LDk1LDE5MCwuMjApLCAwIDVweCAxMHB4IC00cHggcmdiYSg4LDQwLDkwLC40MCkgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDcwMDsKfQouY2JpLWR5bmxpc3QgPiAuaXRlbSA+IHNwYW4sIC5jYmktZHlubGlzdCA+IC5pdGVtID4gZGl2IHsKICBmbGV4OiAwIDEgYXV0bzsgbWluLXdpZHRoOiAwOyBtYXgtd2lkdGg6IDEwMCU7IG92ZXJmbG93OiBoaWRkZW47IHRleHQtb3ZlcmZsb3c6IGVsbGlwc2lzOyB3aGl0ZS1zcGFjZTogbm93cmFwOwogIGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDcwMDsKfQouY2JpLWR5bmxpc3QgPiAuaXRlbTo6YWZ0ZXIgewogIGNvbnRlbnQ6ICLinJUiOyBwb3NpdGlvbjogYWJzb2x1dGUgIWltcG9ydGFudDsgdG9wOiAwICFpbXBvcnRhbnQ7IHJpZ2h0OiAwICFpbXBvcnRhbnQ7IGJvdHRvbTogMCAhaW1wb3J0YW50OyBsZWZ0OiBhdXRvICFpbXBvcnRhbnQ7CiAgd2lkdGg6IDQwcHggIWltcG9ydGFudDsgaGVpZ2h0OiBhdXRvICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAhaW1wb3J0YW50OyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7CiAgZGlzcGxheTogZmxleCAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogY2VudGVyOyBqdXN0aWZ5LWNvbnRlbnQ6IGNlbnRlcjsgYm94LXNpemluZzogYm9yZGVyLWJveDsKICBmb250LXNpemU6IDE0cHg7IGZvbnQtd2VpZ2h0OiA3MDA7IGxpbmUtaGVpZ2h0OiAxOyBjb2xvcjogIzRFNkY5MCAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzRFNkY5MCAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3JkZXItbGVmdDogMXB4IHNvbGlkICNCQ0QzRUEgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMCA5OTlweCA5OTlweCAwICFpbXBvcnRhbnQ7IGN1cnNvcjogcG9pbnRlcjsKfQouY2JpLWR5bmxpc3QgPiAuaXRlbTpob3Zlcjo6YWZ0ZXIgeyBiYWNrZ3JvdW5kOiAjRkZFMEUwICFpbXBvcnRhbnQ7IGNvbG9yOiAjRDkyRDNBICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjRDkyRDNBICFpbXBvcnRhbnQ7IGJvcmRlci1sZWZ0LWNvbG9yOiAjRjJCMkIyICFpbXBvcnRhbnQ7IH0KLmNiaS1keW5saXN0ID4gLmFkZC1pdGVtIHsgZGlzcGxheTogZmxleCAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogc3RyZXRjaDsgZ2FwOiAwOyB3aWR0aDogYXV0byAhaW1wb3J0YW50OyBtaW4td2lkdGg6IDIyMHB4OyBtYXgtd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgYm9yZGVyOiAwICFpbXBvcnRhbnQ7IH0KLmNiaS1keW5saXN0ID4gLmFkZC1pdGVtID4gaW5wdXQsIC5jYmktZHlubGlzdCA+IC5hZGQtaXRlbSA+IC5jYmktZHJvcGRvd24geyBmbGV4OiAxIDEgYXV0bzsgbWluLXdpZHRoOiAwOyBib3JkZXItcmFkaXVzOiA5OTlweCAwIDAgOTk5cHggIWltcG9ydGFudDsgfQouY2JpLWR5bmxpc3QgPiAuYWRkLWl0ZW0gPiAuY2JpLWJ1dHRvbiB7IGJvcmRlci1yYWRpdXM6IDAgOTk5cHggOTk5cHggMCAhaW1wb3J0YW50OyBtaW4td2lkdGg6IDQ0cHg7IH0KCi8qID09PT09IOW8ueeql++8iOiKgueCuee8lui+keetie+8ie+8mua1heiJsueOu+eSg++8jOWGheWuuea3seWtlyA9PT09PSAqLwoubW9kYWwgewogIC0tbWFqb3ItaW5rOiAjMEEyRjVBOyAtLW1ham9yLXN1YjogIzJGNUM4RTsgLS1saW5rLWluazogIzBBNUFBNjsgLS1yb3ctbGluZTogcmdiYSgxMCw0Nyw5MCwuMTQpOwogIG1heC13aWR0aDogMTEwMHB4ICFpbXBvcnRhbnQ7IGNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDEzNWRlZywgI0YxRjhGRiAwJSwgI0NGRTRGOCAxMDAlKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCAjZmZmICFpbXBvcnRhbnQ7CiAgYm9yZGVyLXJhZGl1czogMjBweCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiAwIDIwcHggNTBweCByZ2JhKDAsNDAsOTAsLjM4KSwgaW5zZXQgMCAycHggMnB4ICNmZmYgIWltcG9ydGFudDsKfQoubW9kYWwgPiBoNCB7IGNvbG9yOiAjRjJGRkZDICFpbXBvcnRhbnQ7IGZvbnQtd2VpZ2h0OiA3MDA7IGJhY2tncm91bmQ6IGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICMwRjY1NjAsICMwOTNGNDcpOyBib3JkZXItcmFkaXVzOiAxMnB4OyBwYWRkaW5nOiA4cHggMTRweDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgfQoubW9kYWwgLmNiaS1zZWN0aW9uLCAubW9kYWwgLmNiaS1zZWN0aW9uIC5jYmktc2VjdGlvbiB7IGNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDAgIWltcG9ydGFudDsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IH0KLm1vZGFsIC5jYmktc2VjdGlvbi1kZXNjciwgLm1vZGFsIC5jYmktdGFiLWRlc2NyLCAubW9kYWwgLmNiaS12YWx1ZS1kZXNjcmlwdGlvbiB7IGNvbG9yOiAjMkY1QzhFICFpbXBvcnRhbnQ7IH0KCi8qID09PT09IOaXpeW/lyAvIOS7o+eggei+k+WHuu+8mua1heW6lea3seWtlyA9PT09PSAqLwpwcmUsIGNvZGUsIGtiZCwgc2FtcCwgLmxvZ3JlYWQsIC5sb2dyZWFkLW91dHB1dCwgcHJlLmxvZyB7IGNvbG9yOiAjMTIzMjRBICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMTIzMjRBICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6ICNGNkZBRkQgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgI0M4RDlFOCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiA4cHg7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgfQpwcmUsIC5sb2dyZWFkLCAubG9ncmVhZC1vdXRwdXQsIHByZS5sb2cgeyBkaXNwbGF5OiBibG9jazsgcGFkZGluZzogMTBweCAxMnB4ICFpbXBvcnRhbnQ7IG1heC1oZWlnaHQ6IDYwdmg7IG92ZXJmbG93OiBhdXRvICFpbXBvcnRhbnQ7IHdoaXRlLXNwYWNlOiBwcmUtd3JhcDsgb3ZlcmZsb3ctd3JhcDogYW55d2hlcmU7IGxpbmUtaGVpZ2h0OiAxLjU1OyB9CgovKiA9PT09PSDoioLngrnpgInmi6nlmajvvIjorqLpmIXnu4TljaHniYcgKyDlj4zmoI/oioLngrnvvInvvJozRCDnjrvnkoPog7blm4rljaHniYcgPT09PT0gKi8KLmhwLXVzIHsgY29sb3I6IHZhcigtLW1ham9yLWluaykgIWltcG9ydGFudDsgfQouaHAtdXMgc3VtbWFyeSwgLmhwLXVzIC5ocC11cy1oZWxwLCAuaHAtdXMgLmhwLXVzLXBhbmUgaDQsIC5ocC11cyAuaHAtdXMtZm9vdCB7IGNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgfQouaHAtdXMgLmhwLXVzLWhlbHAsIC5ocC11cyAuaHAtdXMtZm9vdCB7IGNvbG9yOiB2YXIoLS1tYWpvci1zdWIpICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ncm91cCwgLmhwLXVzIC5ocC11cy1ub2RlIHsKICBjb2xvcjogdmFyKC0tc21hbGwtaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1zbWFsbC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tc21hbGwtZWRnZSkgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiB2YXIoLS1zbWFsbC1zaGFkb3cpICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsKfQouaHAtdXMgLmhwLXVzLW5vZGUgeyBib3JkZXItcmFkaXVzOiAxNnB4ICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDdweCAxMnB4ICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ncm91cCB7IGJvcmRlci1yYWRpdXM6IDE4cHggIWltcG9ydGFudDsgcGFkZGluZzogMTJweCAxNHB4ICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ncm91cDpob3ZlciwgLmhwLXVzIC5ocC11cy1ub2RlOmhvdmVyIHsgZmlsdGVyOiBicmlnaHRuZXNzKDEuMDcpOyB0cmFuc2Zvcm06IHRyYW5zbGF0ZVkoLTFweCk7IH0KLmhwLXVzIC5ocC11cy1ncm91cC5vbiB7IGJvcmRlcjogMXB4IHNvbGlkICNmZmYgIWltcG9ydGFudDsgYm94LXNoYWRvdzogMCAwIDAgMnB4IHZhcigtLWFjYzIpLCAwIDAgMTRweCByZ2JhKDQ3LDE1NywyMzIsLjU1KSwgdmFyKC0tc21hbGwtc2hhZG93KSAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtbm9kZS5zZWwgeyBib3gtc2hhZG93OiBpbnNldCA1cHggMCAwIHZhcigtLWFjYzIpLCB2YXIoLS1zbWFsbC1zaGFkb3cpICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ncm91cC1uYW1lLCAuaHAtdXMgLmhwLXVzLWxhYmVsLCAuaHAtdXMgLmhwLXVzLXBvcyB7IGNvbG9yOiB2YXIoLS1zbWFsbC1pbmspICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgfQouaHAtdXMgLmhwLXVzLWdyb3VwLXN1YiwgLmhwLXVzIC5ocC11cy10YWcsIC5ocC11cyAuaHAtdXMtZW1wdHksIC5ocC11cyAuaHAtdXMtbW9yZSB7IGNvbG9yOiB2YXIoLS1zbWFsbC1zdWIpICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgfQouaHAtdXMgLmhwLXVzLWVtcHR5LCAuaHAtdXMgLmhwLXVzLW1vcmUgeyBjb2xvcjogdmFyKC0tbWFqb3Itc3ViKSAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtdGFrZSwgLmhwLXVzIC5ocC11cy10YWtlIHNwYW4geyBjb2xvcjogdmFyKC0tc21hbGwtc3ViKSAhaW1wb3J0YW50OyB9Ci5ocC11cy1hY3QgeyBkaXNwbGF5OiBpbmxpbmUtZ3JpZDsgcGxhY2UtaXRlbXM6IGNlbnRlcjsgbWluLXdpZHRoOiAyOHB4OyBoZWlnaHQ6IDI4cHg7IGJvcmRlci1yYWRpdXM6IDk5OXB4OyBsaW5lLWhlaWdodDogMTsgY29sb3I6IHZhcigtLXNtYWxsLWluaykgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtbm9kZSA+IC5ocC11cy1hY3Q6bGFzdC1jaGlsZCB7IGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjYpLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMCwzMCwxMTAsLjM1KSwgMCAzcHggN3B4IC0ycHggcmdiYSgwLDMwLDExMCwuNSk7IH0KLmhwLXVzIC5ocC11cy1ub2RlLnNlbCA+IC5ocC11cy1hY3Q6bGFzdC1jaGlsZCB7IGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgI0U1NDg0RCwgI0YyNzA2QSkgIWltcG9ydGFudDsgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjU1KSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDEyMCwwLDEwLC4zMCksIDAgM3B4IDdweCAtMnB4IHJnYmEoMTUwLDIwLDMwLC41KTsgfQouaHAtdXMgLmhwLXVzLWFjdDpob3ZlciB7IGZpbHRlcjogYnJpZ2h0bmVzcygxLjEpOyB9Ci8qIOWNj+iurumrmOS6riBbdmxlc3NdIOS4juOAjOS8mOmAieWfn+WQjeOAjeWwj+W+veaghyAqLwouaHAtdXMtcHJvdG8sIC5ocC11cy1iYWRnZSB7IGRpc3BsYXk6IGlubGluZS1ibG9jazsgbWFyZ2luLXJpZ2h0OiA2cHg7IHBhZGRpbmc6IDAgOHB4OyBib3JkZXItcmFkaXVzOiA5OTlweDsgZm9udC13ZWlnaHQ6IDYwMDsgZm9udC1zaXplOiAuOTJlbTsgbGluZS1oZWlnaHQ6IDEuNTU7IGNvbG9yOiAjMDUyRTQ1ICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMDUyRTQ1ICFpbXBvcnRhbnQ7IHRleHQtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IH0KLmhwLXVzLXByb3RvIHsgYmFja2dyb3VuZDogdmFyKC0tZ2xvc3MpLCBsaW5lYXItZ3JhZGllbnQoMTM1ZGVnLCAjN0FEQkY3LCAjMzVCOUU4KTsgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjcpLCAwIDFweCAzcHggcmdiYSgwLDQwLDgwLC4zKTsgfQouaHAtdXMtYmFkZ2UgeyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNCOUYwRjgsICM2RkQ2RUMpOyBib3gtc2hhZG93OiBpbnNldCAwIDFweCAxcHggcmdiYSgyNTUsMjU1LDI1NSwuOCksIDAgMXB4IDNweCByZ2JhKDAsNDAsODAsLjMpOyB9Ci5ocC11cyAuaHAtdXMtc3RhdHMgeyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiByZ2JhKDI1NSwyNTUsMjU1LC4xMikgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tbmVzdC1lZGdlKSAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAxNHB4ICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsgfQo6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSAuaHAtdXMgLmhwLXVzLXN0YXRzIHsgYmFja2dyb3VuZDogcmdiYSgyNTUsMjU1LDI1NSwuNjIpICFpbXBvcnRhbnQ7IH0KLmhwLXVzIGlucHV0LCAuaHAtdXMgc2VsZWN0LCAuaHAtdXMgLmhwLXVzLXRvb2xiYXIgaW5wdXQsIC5ocC11cyAuaHAtdXMtdG9vbGJhciBzZWxlY3QgeyBjb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgfQouaHAtdXMgLmhwLXVzLXNlYXJjaCwgLmhwLXVzIC5ocC11cy1maWx0ZXIgeyBib3JkZXItcmFkaXVzOiA5OTlweCAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtYnRuIHsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1lcnIgeyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiAjQzAzOTJCICFpbXBvcnRhbnQ7IH0KCi8qID09PT09IOiuoumYheabtOaWsOaYn+acnyAvIOaJuemHj+aTjeS9nOadoSA9PT09PSAqLwouaHAtd2Vlay1waWNrZXIgeyBkaXNwbGF5OiBmbGV4ICFpbXBvcnRhbnQ7IGZsZXgtd3JhcDogd3JhcCAhaW1wb3J0YW50OyBnYXA6IDhweCAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogY2VudGVyICFpbXBvcnRhbnQ7IG1hcmdpbjogNHB4IDAgOHB4ICFpbXBvcnRhbnQ7IH0KLmhwLXdlZWstY2hpcCwgLmhwLXdlZWstY2hpcC5hbGwgewogIG1hcmdpbjogMCAhaW1wb3J0YW50OyBtaW4td2lkdGg6IDYycHg7IHBhZGRpbmc6IDdweCAxNXB4ICFpbXBvcnRhbnQ7IGN1cnNvcjogcG9pbnRlcjsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiA5OTlweCAhaW1wb3J0YW50OwogIGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiAwJSwgI0UwRURGQSAxMDAlKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCAjZmZmICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4ICNmZmYsIGluc2V0IDAgLTNweCA2cHggcmdiYSgyNSw5NSwxOTAsLjIwKSwgMCA1cHggMTBweCAtNHB4IHJnYmEoOCw0MCw5MCwuNDApICFpbXBvcnRhbnQ7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsKfQouaHAtd2Vlay1jaGlwLmFsbCB7IG1pbi13aWR0aDogMDsgfQouaHAtd2Vlay1jaGlwOmhvdmVyIHsgZmlsdGVyOiBicmlnaHRuZXNzKC45Nyk7IH0KLmhwLXdlZWstY2hpcC5vbiB7IGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsgYm94LXNoYWRvdzogMCAwIDEycHggcmdiYSg0NywxNTcsMjMyLC42NSksIGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC42KSwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDAsMzAsMTEwLC4zNSkgIWltcG9ydGFudDsgfQouaHAtd2Vlay1jaGlwLmFsbC5vbiB7IGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgIzVCNzE4OSwgIzdDOTNBOSkgIWltcG9ydGFudDsgfQouaHAtbm9kZS1iYXRjaGJhciwgLmhwLW5vZGUtYmF0Y2hiYXIgLmhwLWNvdW50IHsgY29sb3I6IHZhcigtLW1ham9yLWluaykgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNjAwOyB9Ci5ocC1ub2RlLWJhdGNoYmFyIHsgZGlzcGxheTogZmxleDsgZmxleC13cmFwOiB3cmFwOyBhbGlnbi1pdGVtczogY2VudGVyOyBnYXA6IDhweDsgfQoKLyogPT09PT0g5LiA6ZSu5LqS5o2i5byA5YWz77ya5rex6ImyIDNEIOeOu+eSg+iDtuWbiu+8jOaUvuWcqOmhtemdouWvvOiIquWQjOS4gOihjOWPs+S+pyA9PT09PSAqLwojaHAtbW9kZS10b2dnbGUgewogIGZsb2F0OiByaWdodDsgZGlzcGxheTogaW5saW5lLWZsZXg7IGFsaWduLWl0ZW1zOiBjZW50ZXI7IGdhcDogMTBweDsgbWFyZ2luOiA4cHggMnB4IDhweCAxMnB4OyBwYWRkaW5nOiA2cHggMTRweDsgYm9yZGVyLXJhZGl1czogOTk5cHg7CiAgY3Vyc29yOiBwb2ludGVyOyB1c2VyLXNlbGVjdDogbm9uZTsgZm9udC13ZWlnaHQ6IDYwMDsgZm9udC1zaXplOiAxNHB4OyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLXRnLWJnKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC43NSkgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiAwIDZweCAxNHB4IC00cHggcmdiYSg2LDQwLDgwLC41NSksIGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC40NSksIGluc2V0IDAgLTNweCA2cHggcmdiYSgwLDIwLDQwLC40MCk7CiAgcG9zaXRpb246IHJlbGF0aXZlOyB6LWluZGV4OiAzMDsKfQojaHAtbW9kZS10b2dnbGUuaHAtZml4ZWQgeyBwb3NpdGlvbjogZml4ZWQ7IGZsb2F0OiBub25lOyB0b3A6IDY0cHg7IHJpZ2h0OiAxOHB4OyBtYXJnaW46IDA7IHotaW5kZXg6IDkwMDsgfQojaHAtbW9kZS10b2dnbGU6aG92ZXIgeyBmaWx0ZXI6IGJyaWdodG5lc3MoMS4xKTsgfQojaHAtbW9kZS10b2dnbGU6Zm9jdXMtdmlzaWJsZSB7IG91dGxpbmU6IDNweCBzb2xpZCByZ2JhKDQ3LDE1NywyMzIsLjU1KTsgfQojaHAtbW9kZS10b2dnbGUgLmxiIHsgY29sb3I6ICNmZmYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNmZmYgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IDAgMXB4IDJweCByZ2JhKDAsMCwwLC4zNSk7IH0KI2hwLW1vZGUtdG9nZ2xlIC5zdyB7IHBvc2l0aW9uOiByZWxhdGl2ZTsgd2lkdGg6IDQ4cHg7IGhlaWdodDogMjZweDsgYm9yZGVyLXJhZGl1czogMTNweDsgYmFja2dyb3VuZDogcmdiYSgwLDAsMCwuMzgpOyBib3gtc2hhZG93OiBpbnNldCAwIDJweCA0cHggcmdiYSgwLDAsMCwuNTApLCAwIDFweCAwIHJnYmEoMjU1LDI1NSwyNTUsLjI1KTsgfQojaHAtbW9kZS10b2dnbGUgLmtub2IgeyBwb3NpdGlvbjogYWJzb2x1dGU7IHRvcDogM3B4OyBsZWZ0OiAzcHg7IHdpZHRoOiAyMHB4OyBoZWlnaHQ6IDIwcHg7IGJvcmRlci1yYWRpdXM6IDUwJTsgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0NGRTBGMik7IGJveC1zaGFkb3c6IDAgMnB4IDVweCByZ2JhKDAsMCwwLC40NSk7IHRyYW5zaXRpb246IGxlZnQgLjJzOyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNocC1tb2RlLXRvZ2dsZSAua25vYiB7IGxlZnQ6IDI1cHg7IH0KCkBtZWRpYSAobWF4LXdpZHRoOiA4NTBweCkgewogIC5jYmktc2VjdGlvbiB7IHBhZGRpbmc6IDEwcHggIWltcG9ydGFudDsgfQogIC5jYmktdmFsdWUgPiAuY2JpLXZhbHVlLXRpdGxlIHsgZmxleDogMCAwIDEwMCUgIWltcG9ydGFudDsgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWF4LXdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IH0KICAuY2JpLXRhYm1lbnUgPiBsaSA+IGEgeyBwYWRkaW5nOiA2cHggMTJweCAhaW1wb3J0YW50OyB9CiAgI2hwLW1vZGUtdG9nZ2xlIHsgbWFyZ2luOiA0cHggMCA4cHggOHB4OyBwYWRkaW5nOiA0cHggMTBweDsgZm9udC1zaXplOiAxMnB4OyB9Cn0KCi8qID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiAgIOeQhuaDs+WbvumjjuagvOWxgu+8iOimhuebluS4iumdoueahOmAmueUqOagt+W8j++8iQogICA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PSAqLwovKiAtLS0g5qCH6aKYICsg6K+05piO77ya5ouG5oiQ5Lik5q615Lmf6KaB6L+e5oiQ5LiA5byg5Y2h77yI546v5b2i5o+P6L655Y+q55S75aSW5L6n5LiJ6L6577yJIC0tLSAqLwouY2JpLW1hcCA+IGgyLCAjbWFpbmNvbnRlbnQgPiBoMiwgLm1haW4gaDIgewogIGZvbnQtc2l6ZTogMS43NWVtOyBmb250LXdlaWdodDogNzAwICFpbXBvcnRhbnQ7IGxldHRlci1zcGFjaW5nOiAuMnB4OyBwYWRkaW5nOiAxNHB4IDIycHggMnB4ICFpbXBvcnRhbnQ7CiAgYm9yZGVyLXJhZGl1czogMTZweCAxNnB4IDAgMCAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCB2YXIoLS1iaWctZWRnZSkgIWltcG9ydGFudDsgYm9yZGVyLWJvdHRvbTogMCAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDNweCAwIDAgMCB2YXIoLS1yaW5nLWdhcCksIGluc2V0IC0zcHggMCAwIDAgdmFyKC0tcmluZy1nYXApLCBpbnNldCAwIDNweCAwIDAgdmFyKC0tcmluZy1nYXApLAogICAgICAgICAgICAgIGluc2V0IDRweCAwIDAgMCB2YXIoLS1yaW5nLWxpbmUpLCBpbnNldCAtNHB4IDAgMCAwIHZhcigtLXJpbmctbGluZSksIGluc2V0IDAgNHB4IDAgMCB2YXIoLS1yaW5nLWxpbmUpICFpbXBvcnRhbnQ7Cn0KLmNiaS1tYXAtZGVzY3IgewogIGZvbnQtd2VpZ2h0OiA0MDAgIWltcG9ydGFudDsgZm9udC1zaXplOiAuOThlbTsgcGFkZGluZzogMCAyMnB4IDE0cHggIWltcG9ydGFudDsKICBib3JkZXItcmFkaXVzOiAwIDAgMTZweCAxNnB4ICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWJpZy1lZGdlKSAhaW1wb3J0YW50OyBib3JkZXItdG9wOiAwICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgM3B4IDAgMCAwIHZhcigtLXJpbmctZ2FwKSwgaW5zZXQgLTNweCAwIDAgMCB2YXIoLS1yaW5nLWdhcCksIGluc2V0IDAgLTNweCAwIDAgdmFyKC0tcmluZy1nYXApLAogICAgICAgICAgICAgIGluc2V0IDRweCAwIDAgMCB2YXIoLS1yaW5nLWxpbmUpLCBpbnNldCAtNHB4IDAgMCAwIHZhcigtLXJpbmctbGluZSksIGluc2V0IDAgLTRweCAwIDAgdmFyKC0tcmluZy1saW5lKSwKICAgICAgICAgICAgICAwIDE0cHggMzBweCAtMTRweCByZ2JhKDAsNDAsMzQsLjU1KSAhaW1wb3J0YW50Owp9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIC5jYmktbWFwLWRlc2NyIHsgYm94LXNoYWRvdzogaW5zZXQgM3B4IDAgMCAwIHZhcigtLXJpbmctZ2FwKSwgaW5zZXQgLTNweCAwIDAgMCB2YXIoLS1yaW5nLWdhcCksIGluc2V0IDAgLTNweCAwIDAgdmFyKC0tcmluZy1nYXApLCBpbnNldCA0cHggMCAwIDAgdmFyKC0tcmluZy1saW5lKSwgaW5zZXQgLTRweCAwIDAgMCB2YXIoLS1yaW5nLWxpbmUpLCBpbnNldCAwIC00cHggMCAwIHZhcigtLXJpbmctbGluZSksIDAgMTRweCAzMHB4IC0xNHB4IHJnYmEoMzAsODAsMTQwLC40NSkgIWltcG9ydGFudDsgfQoKLyogLS0tIOWIhuWMuuWkp+WNoeeJh++8muWPjOWxguaPj+i+uSAtLS0gKi8KLmNiaS1zZWN0aW9uIHsgYm9yZGVyLXJhZGl1czogMTZweCAhaW1wb3J0YW50OyBwYWRkaW5nOiAxOHB4IDIycHggIWltcG9ydGFudDsgfQouY2JpLXNlY3Rpb24gPiBoMywgLmNiaS1zZWN0aW9uID4gbGVnZW5kLCAuY2JpLXNlY3Rpb24gPiBoNCwgLmNiaS1zZWN0aW9uLXRpdGxlIHsgZm9udC13ZWlnaHQ6IDcwMCAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWUgPiAuY2JpLXZhbHVlLXRpdGxlIHsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWUtZGVzY3JpcHRpb24sIC5jYmktc2VjdGlvbi1kZXNjciwgLmNiaS10YWItZGVzY3IgeyBmb250LXdlaWdodDogNDAwICFpbXBvcnRhbnQ7IH0KLmNiaS1zZWN0aW9uIC5jYmktc2VjdGlvbiB7IGJvcmRlci1yYWRpdXM6IDEycHggIWltcG9ydGFudDsgfQoKLyogLS0tIOeKtuaAgeiDtuWbiu+8muS6rumdkuaPj+i+uSArIOWkluWPkeWFie+8jOWtl+S9k+W4uOinhOS4jeaWnOS9k++8jOacq+Wwvue7v+iJsuW/g+i3syAtLS0gKi8KI3N0YXR1c19iYXIgeyBwYWRkaW5nOiAxNHB4IDIwcHggIWltcG9ydGFudDsgfQojc2VydmljZV9zdGF0dXMgewogIGRpc3BsYXk6IGJsb2NrOyB3aWR0aDogZml0LWNvbnRlbnQ7IG1heC13aWR0aDogMTAwJTsgcGFkZGluZzogOHB4IDIwcHggOXB4ICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDIycHg7CiAgY29sb3I6IHZhcigtLXBpbGwtaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1waWxsLWJnKSAhaW1wb3J0YW50OyBib3JkZXI6IDJweCBzb2xpZCB2YXIoLS1waWxsLWVkZ2UpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogdmFyKC0tcGlsbC1nbG93KSAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNDAwOwp9CiNzZXJ2aWNlX3N0YXR1cyBlbSB7IGZvbnQtc3R5bGU6IG5vcm1hbCAhaW1wb3J0YW50OyB9CiNzZXJ2aWNlX3N0YXR1cyBzdHJvbmcgeyBmb250LXdlaWdodDogNTAwOyB9CiNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6Z3JlZW4iXSwgI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSIxNmEzNGEiXSB7IGNvbG9yOiB2YXIoLS1waWxsLWluaykgIWltcG9ydGFudDsgfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOmdyZWVuIl0gc3Ryb25nOjphZnRlciB7CiAgY29udGVudDogIiI7IGRpc3BsYXk6IGlubGluZS1ibG9jazsgd2lkdGg6IDIwcHg7IGhlaWdodDogMTZweDsgbWFyZ2luLWxlZnQ6IDhweDsgdmVydGljYWwtYWxpZ246IC0ycHg7CiAgYmFja2dyb3VuZDogdXJsKCJkYXRhOmltYWdlL3N2Zyt4bWwsJTNDc3ZnIHhtbG5zPSdodHRwOi8vd3d3LnczLm9yZy8yMDAwL3N2Zycgdmlld0JveD0nMCAwIDIwIDE2JyUzRSUzQ3BhdGggZD0nTTEgOGg0bDIuNS02IDQgMTIgMi41LTZIMTknIGZpbGw9J25vbmUnIHN0cm9rZT0nJTIzMzhFMjdBJyBzdHJva2Utd2lkdGg9JzInIHN0cm9rZS1saW5lY2FwPSdyb3VuZCcgc3Ryb2tlLWxpbmVqb2luPSdyb3VuZCcvJTNFJTNDL3N2ZyUzRSIpIGNlbnRlciAvIGNvbnRhaW4gbm8tcmVwZWF0Owp9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6Z3JlZW4iXSBzdHJvbmc6OmFmdGVyIHsKICBiYWNrZ3JvdW5kLWltYWdlOiB1cmwoImRhdGE6aW1hZ2Uvc3ZnK3htbCwlM0NzdmcgeG1sbnM9J2h0dHA6Ly93d3cudzMub3JnLzIwMDAvc3ZnJyB2aWV3Qm94PScwIDAgMjAgMTYnJTNFJTNDcGF0aCBkPSdNMSA4aDRsMi41LTYgNCAxMiAyLjUtNkgxOScgZmlsbD0nbm9uZScgc3Ryb2tlPSclMjMxNEE0NEQnIHN0cm9rZS13aWR0aD0nMicgc3Ryb2tlLWxpbmVjYXA9J3JvdW5kJyBzdHJva2UtbGluZWpvaW49J3JvdW5kJy8lM0UlM0Mvc3ZnJTNFIik7Cn0KI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0geyBmb250LXdlaWdodDogNjAwOyBiYWNrZ3JvdW5kOiByZ2JhKDAsMCwwLC4yNik7IH0KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0geyBiYWNrZ3JvdW5kOiByZ2JhKDI1NSwyNTUsMjU1LC45KTsgfQoKLyogLS0tIOagh+etvu+8muaVtOe7hOaUvui/m+WNiumAj+aYjuWuueWZqO+8jOmAieS4rSA9IOmdm+iTnSAvIOS6ruiTneeOu+eSgyArIOWFieaZlSAtLS0gKi8KdWwudGFicywgLmNiaS10YWJtZW51IHsKICBkaXNwbGF5OiBmbGV4ICFpbXBvcnRhbnQ7IGZsZXgtd3JhcDogd3JhcDsgZ2FwOiA0cHggIWltcG9ydGFudDsgd2lkdGg6IGZpdC1jb250ZW50OyBtYXgtd2lkdGg6IDEwMCU7CiAgcGFkZGluZzogNHB4ICFpbXBvcnRhbnQ7IG1hcmdpbjogNnB4IDAgMTRweCAhaW1wb3J0YW50OyBsaXN0LXN0eWxlOiBub25lOwogIGJhY2tncm91bmQ6IHZhcigtLWdycC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tZ3JwLWVkZ2UpICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDEycHggIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDFweCAxcHggcmdiYSgyNTUsMjU1LDI1NSwuMzUpLCBpbnNldCAwIC0ycHggNHB4IHJnYmEoMCwwLDAsLjE4KSwgMCA2cHggMTRweCAtOHB4IHJnYmEoMCwzMCw2MCwuNSkgIWltcG9ydGFudDsKfQp1bC50YWJzID4gbGkgPiBhLCAuY2JpLXRhYm1lbnUgPiBsaSA+IGEgewogIGRpc3BsYXk6IGJsb2NrOyBwYWRkaW5nOiA3cHggMTZweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNjAwICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDlweCAhaW1wb3J0YW50OyB0ZXh0LWRlY29yYXRpb246IG5vbmU7CiAgY29sb3I6IHZhcigtLXRhYi1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS10YWItaW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OwogIGJvcmRlcjogMXB4IHNvbGlkIHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgb3V0bGluZTogMCAhaW1wb3J0YW50OyBvcGFjaXR5OiAxICFpbXBvcnRhbnQ7Cn0KdWwudGFicyA+IGxpOmhvdmVyID4gYSwgLmNiaS10YWJtZW51ID4gbGk6aG92ZXIgPiBhIHsgYmFja2dyb3VuZDogcmdiYSgyNTUsMjU1LDI1NSwuMTQpICFpbXBvcnRhbnQ7IGZpbHRlcjogbm9uZTsgfQp1bC50YWJzID4gbGkuYWN0aXZlID4gYSwgdWwudGFicyA+IGxpLnNlbGVjdGVkID4gYSwgLmNiaS10YWJtZW51ID4gbGkuY2JpLXRhYiA+IGEsIC5jYmktdGFibWVudSA+IGxpLmFjdGl2ZSA+IGEgewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogdmFyKC0tdGFiLWFjdC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tdGFiLWFjdC1lZGdlKSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IHZhcigtLXRhYi1hY3QtZ2xvdyksIGluc2V0IDAgMXB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC41NSksIGluc2V0IDAgLTNweCA1cHggcmdiYSgwLDEwLDYwLC4zMCkgIWltcG9ydGFudDsKfQoKLyogLS0tIOaMiemSru+8muWchuinkiA4cHjvvIzpnZLoibIgLyDnjrvnkoMgLyDpspHnuqIgLS0tICovCi5jYmktYnV0dG9uLCBidXR0b24uYnRuLCAuYnRuLCAuY2JpLXBhZ2UtYWN0aW9ucyAuY2JpLWRyb3Bkb3duIHsKICBib3JkZXItcmFkaXVzOiA4cHggIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OwogIGNvbG9yOiB2YXIoLS1idG4taW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tYnRuLWluaykgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiB2YXIoLS1idG4tYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWJ0bi1lZGdlKSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMXB4IDFweCByZ2JhKDI1NSwyNTUsMjU1LC40NSksIGluc2V0IDAgLTJweCAzcHggcmdiYSgwLDAsMCwuMTIpLCAwIDRweCAxMHB4IC00cHggcmdiYSgwLDMwLDQwLC41MCkgIWltcG9ydGFudDsKfQouY2JpLWJ1dHRvbi1hY3Rpb24sIC5jYmktYnV0dG9uLWFwcGx5LCAuY2JpLWJ1dHRvbi1zYXZlLCAuY2JpLWJ1dHRvbi1wb3NpdGl2ZSwgLmNiaS1idXR0b24tYWRkLAouY2JpLXBhZ2UtYWN0aW9ucyAuY2JpLWRyb3Bkb3duLCAuY2JpLWRyb3Bkb3duLmJ0biwgLmNiaS1kcm9wZG93bltjbGFzcyo9ImNiaS1idXR0b24iXSB7CiAgY29sb3I6ICNmZmYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNmZmYgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tYWN0LWJnKSAhaW1wb3J0YW50OyBib3JkZXItY29sb3I6IHJnYmEoMTkwLDI1MCwyNTUsLjg1KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMXB4IDFweCByZ2JhKDI1NSwyNTUsMjU1LC42NSksIGluc2V0IDAgLTNweCA1cHggcmdiYSgwLDYwLDExMCwuMjUpLCAwIDAgMTBweCByZ2JhKDQwLDE5MCwyMzUsLjQ1KSwgMCA0cHggMTBweCAtNHB4IHJnYmEoMCw0MCw4MCwuNSkgIWltcG9ydGFudDsKfQouY2JpLWJ1dHRvbi1uZWdhdGl2ZSwgLmNiaS1idXR0b24tcmVtb3ZlLCAuY2JpLWJ1dHRvbi1yZXNldCB7CiAgY29sb3I6ICNmZmYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNmZmYgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjRkY5NDgyIDAlLCAjRUM1QjRBIDEwMCUpICFpbXBvcnRhbnQ7IGJvcmRlci1jb2xvcjogcmdiYSgyNTUsMjA1LDE5NSwuOTApICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjU1KSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDEyMCwxMCwwLC4yNSksIDAgMCA4cHggcmdiYSgyNTUsMTIwLDEwMCwuMzUpLCAwIDRweCAxMHB4IC00cHggcmdiYSgxMjAsMjAsMTAsLjUpICFpbXBvcnRhbnQ7Cn0KLmNiaS1idXR0b24tZWRpdCwgLmNiaS1idXR0b24tbmV1dHJhbCB7IGNvbG9yOiB2YXIoLS1idG4taW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tYnRuLWluaykgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tYnRuLWJnKSAhaW1wb3J0YW50OyB9Ci5jYmktcGFnZS1hY3Rpb25zIC5jYmktZHJvcGRvd24gPiAub3BlbiwgLmNiaS1kcm9wZG93bi5idG4gPiAub3BlbiB7IGJvcmRlci1sZWZ0OiAxcHggc29saWQgcmdiYSgyNTUsMjU1LDI1NSwuNTUpICFpbXBvcnRhbnQ7IH0KCi8qIC0tLSDoioLngrnpgInmi6nlmajvvJrmnKrpgInkuK0gPSDnjrvnkoPvvIzpgInkuK0gPSDljprnjrvnkoPlnZfvvIjpnZLok50gLyDkuq7ok53vvInvvIzlnIbop5IgOHB4IC0tLSAqLwouaHAtdXMgLmhwLXVzLWdyb3VwIHsgYm9yZGVyLXJhZGl1czogOHB4ICFpbXBvcnRhbnQ7IGJvcmRlcjogMnB4IHNvbGlkIHZhcigtLXNtYWxsLWVkZ2UpICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDEycHggMTZweCAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtZ3JvdXAub24geyBiYWNrZ3JvdW5kOiB2YXIoLS1zbGFiLWJnKSAhaW1wb3J0YW50OyBib3JkZXI6IDJweCBzb2xpZCB2YXIoLS1zbGFiLWVkZ2UpICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IHZhcigtLXNsYWItc2hhZG93KSAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtZ3JvdXAub24gLmhwLXVzLWdyb3VwLW5hbWUsIC5ocC11cyAuaHAtdXMtZ3JvdXAub24gLmhwLXVzLWdyb3VwLXN1YiB7IGNvbG9yOiAjRkZGRkZGICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ncm91cC1uYW1lIHsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtZ3JvdXAtc3ViIHsgZm9udC13ZWlnaHQ6IDQwMCAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtZ3JvdXA6aG92ZXIsIC5ocC11cyAuaHAtdXMtbm9kZTpob3ZlciB7IGZpbHRlcjogYnJpZ2h0bmVzcygxLjA4KTsgdHJhbnNmb3JtOiBub25lOyB9Ci5ocC11cyAuaHAtdXMtbm9kZSB7IGJvcmRlci1yYWRpdXM6IDhweCAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCB2YXIoLS1zbWFsbC1lZGdlKSAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtbGFiZWwsIC5ocC11cyAuaHAtdXMtcG9zIHsgZm9udC13ZWlnaHQ6IDUwMCAhaW1wb3J0YW50OyB9Ci5ocC11cyAuaHAtdXMtbm9kZS5zZWwgeyBib3gtc2hhZG93OiBpbnNldCA0cHggMCAwIHZhcigtLWFjYzIpLCB2YXIoLS1zbWFsbC1zaGFkb3cpICFpbXBvcnRhbnQ7IH0KLmhwLXVzIC5ocC11cy1ub2RlID4gLmhwLXVzLWFjdDpsYXN0LWNoaWxkIHsgYm9yZGVyLXJhZGl1czogOHB4OyB9Ci5ocC11cy1hY3QgeyBib3JkZXItcmFkaXVzOiA4cHg7IH0KLmhwLXVzLXByb3RvLCAuaHAtdXMtYmFkZ2UgeyBib3JkZXItcmFkaXVzOiA1cHg7IGZvbnQtd2VpZ2h0OiA2MDA7IH0KLmhwLXVzIC5ocC11cy1zdGF0cyB7IGJvcmRlci1yYWRpdXM6IDEwcHggIWltcG9ydGFudDsgfQoKLyogLS0tIOW8gOWFsyAvIOaYn+acnyAvIOWKqOaAgeWIl+ihqO+8muWwj+Wchuinkue7n+S4gCAtLS0gKi8KI2hwLW1vZGUtdG9nZ2xlIHsgYm9yZGVyLXJhZGl1czogMTJweDsgZm9udC13ZWlnaHQ6IDYwMDsgfQojaHAtbW9kZS10b2dnbGUgLmxiIHsgZm9udC13ZWlnaHQ6IDYwMDsgfQouaHAtd2Vlay1jaGlwLCAuaHAtd2Vlay1jaGlwLmFsbCB7IGJvcmRlci1yYWRpdXM6IDhweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNjAwICFpbXBvcnRhbnQ7IH0KLmhwLXdlZWstY2hpcC5vbiB7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsgYm9yZGVyLWNvbG9yOiByZ2JhKDE5MCwyNTAsMjU1LC45KSAhaW1wb3J0YW50OyB9Ci5jYmktZHlubGlzdCA+IC5pdGVtIHsgYm9yZGVyLXJhZGl1czogMTBweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNTAwOyB9Ci5jYmktZHlubGlzdCA+IC5pdGVtOjphZnRlciB7IGJvcmRlci1yYWRpdXM6IDAgMTBweCAxMHB4IDAgIWltcG9ydGFudDsgfQouY2JpLWR5bmxpc3QgPiAuYWRkLWl0ZW0gPiBpbnB1dCwgLmNiaS1keW5saXN0ID4gLmFkZC1pdGVtID4gLmNiaS1kcm9wZG93biB7IGJvcmRlci1yYWRpdXM6IDhweCAwIDAgOHB4ICFpbXBvcnRhbnQ7IH0KLmNiaS1keW5saXN0ID4gLmFkZC1pdGVtID4gLmNiaS1idXR0b24geyBib3JkZXItcmFkaXVzOiAwIDhweCA4cHggMCAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0iZ3JlZW4iXSwgLmNiaS12YWx1ZS1maWVsZCBbc3R5bGUqPSJyZWQiXTpub3QoLmNiaS1idXR0b24pLCAuY2JpLXZhbHVlLWZpZWxkIFtzdHlsZSo9ImdyYXkiXSwgLmNiaS12YWx1ZS1maWVsZCBbc3R5bGUqPSJncmV5Il0sIC5jYmktdmFsdWUtZmllbGQgW3N0eWxlKj0ib3JhbmdlIl0geyBib3JkZXItcmFkaXVzOiA4cHg7IGZvbnQtd2VpZ2h0OiA2MDA7IH0KCi8qIC0tLSDpobXpnaLpobbpg6jlr7zoiKrlnKjmtYXoibLpobXpnaLkuIrvvJrnmb3oibLno6jnoIIgKyDmt7Hok53lrZfvvIzpgInkuK3ku43mmK/pnZvok50gLyDkuq7ok53njrvnkoMgLS0tICovCnVsLnRhYnMgewogIC0tZ3JwLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC45MCksIHJnYmEoMjM2LDI0NCwyNTEsLjcyKSk7CiAgLS1ncnAtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwxKTsKICAtLXRhYi1pbms6ICMxNDQwNkE7CiAgLS10YWItYWN0LWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjNUE5Q0YyIDAlLCAjMkY2RkUwIDEwMCUpOwogIC0tdGFiLWFjdC1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45NSk7CiAgLS10YWItYWN0LWdsb3c6IDAgMCAxMnB4IHJnYmEoNzAsMTMwLDI0MCwuNjApOwp9CnVsLnRhYnMgeyBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtMnB4IDRweCByZ2JhKDMwLDEwMCwxOTAsLjEyKSwgMCA2cHggMTRweCAtNnB4IHJnYmEoMjAsNzAsMTMwLC4zNSkgIWltcG9ydGFudDsgfQp1bC50YWJzID4gbGk6aG92ZXIgPiBhIHsgYmFja2dyb3VuZDogcmdiYSgzMCwxMDAsMjAwLC4xMCkgIWltcG9ydGFudDsgfQoKLyogPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KICAgdjbvvJrmoIfnrb7lvLrliLbkuIDmjpIgLyDlv4Pot7PliqjnlLsgLyDoioLngrnljaHniYfpk7rmu6EgLyDop4TliJnooaggLyDlvIDlhbPmlL7ov5vlr7zoiKrmnaEKICAgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0gKi8KCi8qIC0tLSDmiYDmnInmoIfnrb7mnaHvvJrkuIDmjpLlnIbop5Log7blm4rvvIzmsLjkuI3nq5bmjpLvvIjpmpDol4/nmoTmoIfnrb7ku43kv53mjIHpmpDol4/vvIkgLS0tICovCnVsLnRhYnMsIC5jYmktdGFibWVudSB7CiAgZGlzcGxheTogZmxleCAhaW1wb3J0YW50OyBmbGV4LWRpcmVjdGlvbjogcm93ICFpbXBvcnRhbnQ7IGZsZXgtd3JhcDogd3JhcCAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogY2VudGVyICFpbXBvcnRhbnQ7CiAgd2lkdGg6IGZpdC1jb250ZW50OyBtYXgtd2lkdGg6IDEwMCU7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7Cn0KdWwudGFicyA+IGxpLCAuY2JpLXRhYm1lbnUgPiBsaSB7CiAgZGlzcGxheTogYmxvY2sgIWltcG9ydGFudDsgZmxvYXQ6IG5vbmUgIWltcG9ydGFudDsgZmxleDogMCAwIGF1dG8gIWltcG9ydGFudDsgd2lkdGg6IGF1dG8gIWltcG9ydGFudDsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDAgIWltcG9ydGFudDsKICBib3JkZXI6IDAgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdHJhbnNwYXJlbnQgIWltcG9ydGFudDsgbGlzdC1zdHlsZTogbm9uZSAhaW1wb3J0YW50Owp9CnVsLnRhYnMgPiBsaS5oaWRkZW4sIC5jYmktdGFibWVudSA+IGxpLmhpZGRlbiwgLmNiaS10YWJtZW51ID4gbGlbc3R5bGUqPSJkaXNwbGF5Om5vbmUiXSwgLmNiaS10YWJtZW51ID4gbGlbc3R5bGUqPSJkaXNwbGF5OiBub25lIl0sCnVsLnRhYnMgPiBsaVtzdHlsZSo9ImRpc3BsYXk6bm9uZSJdLCB1bC50YWJzID4gbGlbc3R5bGUqPSJkaXNwbGF5OiBub25lIl0geyBkaXNwbGF5OiBub25lICFpbXBvcnRhbnQ7IH0KdWwudGFicyA+IGxpID4gYSwgLmNiaS10YWJtZW51ID4gbGkgPiBhIHsgd2hpdGUtc3BhY2U6IG5vd3JhcDsgfQovKiDliIbljLrlhoXnmoTmoIfnrb7mnaHnlKjlkIzmrL7njrvnkoPlupXvvIzlkozpobXpnaLlr7zoiKrnu5/kuIAgKi8KLmNiaS10YWJtZW51IHsKICAtLWdycC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuOTApLCByZ2JhKDIzNiwyNDQsMjUxLC43MikpOwogIC0tZ3JwLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsMSk7CiAgLS10YWItaW5rOiAjMTQ0MDZBOwogIC0tdGFiLWFjdC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzVBOUNGMiAwJSwgIzJGNkZFMCAxMDAlKTsKICAtLXRhYi1hY3QtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOwogIC0tdGFiLWFjdC1nbG93OiAwIDAgMTJweCByZ2JhKDcwLDEzMCwyNDAsLjYwKTsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtMnB4IDRweCByZ2JhKDMwLDEwMCwxOTAsLjEyKSwgMCA2cHggMTRweCAtNnB4IHJnYmEoMjAsNzAsMTMwLC4zNSkgIWltcG9ydGFudDsKfQouY2JpLXRhYm1lbnUgPiBsaTpob3ZlciA+IGEgeyBiYWNrZ3JvdW5kOiByZ2JhKDMwLDEwMCwyMDAsLjEwKSAhaW1wb3J0YW50OyB9CgovKiAtLS0g54q25oCB6IO25ZuK77ya5b+D6Lez5Zu+5qCH5Yqo6LW35p2lIC0tLSAqLwpAa2V5ZnJhbWVzIGhwLWJlYXQgewogIDAlLCAxMDAlIHsgdHJhbnNmb3JtOiBzY2FsZSgxKTsgZmlsdGVyOiBkcm9wLXNoYWRvdygwIDAgMnB4IHJnYmEoNTYsMjI2LDEyMiwuNTUpKTsgfQogIDE0JSB7IHRyYW5zZm9ybTogc2NhbGUoMS4zMik7IGZpbHRlcjogZHJvcC1zaGFkb3coMCAwIDdweCByZ2JhKDU2LDIyNiwxMjIsLjk1KSk7IH0KICAyOCUgeyB0cmFuc2Zvcm06IHNjYWxlKDEpOyB9CiAgNDIlIHsgdHJhbnNmb3JtOiBzY2FsZSgxLjIwKTsgZmlsdGVyOiBkcm9wLXNoYWRvdygwIDAgNXB4IHJnYmEoNTYsMjI2LDEyMiwuODApKTsgfQogIDcwJSB7IHRyYW5zZm9ybTogc2NhbGUoMSk7IH0KfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOmdyZWVuIl0gc3Ryb25nOjphZnRlciB7IHRyYW5zZm9ybS1vcmlnaW46IGNlbnRlcjsgYW5pbWF0aW9uOiBocC1iZWF0IDEuNHMgZWFzZS1pbi1vdXQgaW5maW5pdGU7IH0KQG1lZGlhIChwcmVmZXJzLXJlZHVjZWQtbW90aW9uOiByZWR1Y2UpIHsgI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJjb2xvcjpncmVlbiJdIHN0cm9uZzo6YWZ0ZXIgeyBhbmltYXRpb246IG5vbmU7IH0gfQoKLyogLS0tIOiKgueCueWIl+ihqO+8mueUseiEmuacrOaMieWIl+WQjeagh+iusCAuaHAtbm9kZXMgLyAuaHAtbmNhcmTvvIzlt6blj7Ppk7rmu6HnmoTljaHniYcgLS0tICovCi5jYmktc2VjdGlvbjpoYXMoLmhwLW5vZGVzKSwgLmNiaS1zZWN0aW9uLW5vZGU6aGFzKC5ocC1ub2RlcyksIC5jYmktdGFiY29udGFpbmVyOmhhcyguaHAtbm9kZXMpIHsgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWF4LXdpZHRoOiBub25lICFpbXBvcnRhbnQ7IH0KLmhwLW5vZGVzIHsKICBkaXNwbGF5OiBncmlkICFpbXBvcnRhbnQ7IGdyaWQtdGVtcGxhdGUtY29sdW1uczogcmVwZWF0KDIsIG1pbm1heCgwLCAxZnIpKTsgZ2FwOiAxMHB4OyB3aWR0aDogMTAwJSAhaW1wb3J0YW50OyBtYXgtd2lkdGg6IG5vbmUgIWltcG9ydGFudDsKICBtYXJnaW46IDAgIWltcG9ydGFudDsgcGFkZGluZzogMCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDAgIWltcG9ydGFudDsgYm94LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50Owp9CkBtZWRpYSAobWF4LXdpZHRoOiAxMDAwcHgpIHsgLmhwLW5vZGVzIHsgZ3JpZC10ZW1wbGF0ZS1jb2x1bW5zOiBtaW5tYXgoMCwgMWZyKTsgfSB9Ci5ocC1ub2RlcyA+IDpub3QoLmhwLW5jYXJkKSB7IGRpc3BsYXk6IG5vbmUgIWltcG9ydGFudDsgfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkIHsKICBkaXNwbGF5OiBncmlkICFpbXBvcnRhbnQ7IGdyaWQtdGVtcGxhdGUtY29sdW1uczogYXV0byBtaW5tYXgoMCwgMWZyKSA3MnB4IGF1dG8gYXV0bzsKICBncmlkLXRlbXBsYXRlLWFyZWFzOiAiY2hrIG5tIG5tIGFwIGFjdCIgImNoayBhZCBwbyB0eSBhY3QiOwogIGNvbHVtbi1nYXA6IDEwcHg7IHJvdy1nYXA6IDRweDsgYWxpZ24taXRlbXM6IGNlbnRlcjsgYm94LXNpemluZzogYm9yZGVyLWJveDsgd2lkdGg6IGF1dG8gIWltcG9ydGFudDsgbWluLXdpZHRoOiAwOyBtYXJnaW46IDAgIWltcG9ydGFudDsgcGFkZGluZzogMTBweCAxNHB4ICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogdmFyKC0tc21hbGwtYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMnB4IHNvbGlkIHZhcigtLXNtYWxsLWVkZ2UpICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDE0cHggIWltcG9ydGFudDsgYm94LXNoYWRvdzogdmFyKC0tc21hbGwtc2hhZG93KSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQ6aG92ZXIgeyBiYWNrZ3JvdW5kOiB2YXIoLS1zbWFsbC1iZykgIWltcG9ydGFudDsgZmlsdGVyOiBicmlnaHRuZXNzKDEuMDUpOyB9Ci50YWJsZSAudHIuY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkID4gLnRkLCAuY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkID4gLnRkLCAuY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkID4gdGQgewogIGRpc3BsYXk6IGJsb2NrOyBtaW4td2lkdGg6IDA7IHdpZHRoOiBhdXRvICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAhaW1wb3J0YW50OyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OwogIG92ZXJmbG93OiBoaWRkZW47IHRleHQtb3ZlcmZsb3c6IGVsbGlwc2lzOyB3aGl0ZS1zcGFjZTogbm93cmFwOwp9Ci5ocC1uY2FyZCA+IC50ZDo6YmVmb3JlLCAuaHAtbmNhcmQgPiB0ZDo6YmVmb3JlIHsgY29udGVudDogbm9uZSAhaW1wb3J0YW50OyBkaXNwbGF5OiBub25lICFpbXBvcnRhbnQ7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSIiXSB7IGRpc3BsYXk6IG5vbmUgIWltcG9ydGFudDsgfQouaHAtbmNhcmQgPiBbZGF0YS1ocGs9ImNoayJdIHsgZ3JpZC1hcmVhOiBjaGs7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJubSJdIHsgZ3JpZC1hcmVhOiBubTsgZm9udC13ZWlnaHQ6IDYwMDsgZm9udC1zaXplOiAxLjA0ZW07IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJhcCJdIHsgZ3JpZC1hcmVhOiBhcDsgb3ZlcmZsb3c6IHZpc2libGU7IHRleHQtYWxpZ246IHJpZ2h0OyB9Ci5ocC1uY2FyZCA+IFtkYXRhLWhwaz0idHkiXSB7IGdyaWQtYXJlYTogdHk7IGZvbnQtc2l6ZTogLjg4ZW07IGZvbnQtd2VpZ2h0OiA2MDA7IGNvbG9yOiB2YXIoLS1zbWFsbC1zdWIpICFpbXBvcnRhbnQ7IHRleHQtYWxpZ246IHJpZ2h0OyB9Ci5ocC1uY2FyZCA+IFtkYXRhLWhwaz0iYWQiXSB7IGdyaWQtYXJlYTogYWQ7IGZvbnQtc2l6ZTogLjllbTsgfQouaHAtbmNhcmQgPiBbZGF0YS1ocGs9InBvIl0geyBncmlkLWFyZWE6IHBvOyBmb250LXNpemU6IC45ZW07IGNvbG9yOiB2YXIoLS1zbWFsbC1zdWIpICFpbXBvcnRhbnQ7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJhY3QiXSB7IGdyaWQtYXJlYTogYWN0OyBvdmVyZmxvdzogdmlzaWJsZTsgd2hpdGUtc3BhY2U6IG5vd3JhcDsgfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkOmhhcyhpbnB1dFt0eXBlPWNoZWNrYm94XTpjaGVja2VkKSB7CiAgYmFja2dyb3VuZDogdmFyKC0tc2xhYi1iZykgIWltcG9ydGFudDsgYm9yZGVyLWNvbG9yOiB2YXIoLS1zbGFiLWVkZ2UpICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IHZhcigtLXNsYWItc2hhZG93KSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQ6aGFzKGlucHV0W3R5cGU9Y2hlY2tib3hdOmNoZWNrZWQpID4gLnRkLAouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkOmhhcyhpbnB1dFt0eXBlPWNoZWNrYm94XTpjaGVja2VkKSA+IC50ZCAqIHsgY29sb3I6ICNmZmYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNmZmY7IH0KLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZDpoYXMoaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCkgLmNiaS1idXR0b24geyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogaW5pdGlhbDsgfQoKLyogLS0tIOWFtuWug+ihqOagvO+8iOi3r+eUseinhOWImSAvIEROUyDop4TliJkg4oCm77yJ77ya5pW06KGM6ZO65ruh77yM5o6n5Lu2546755KD5YyWIC0tLSAqLwouY2JpLXZhbHVlOm5vdCguaGlkZGVuKTpub3QoW2hpZGRlbl0pOm5vdChbc3R5bGUqPSJkaXNwbGF5Om5vbmUiXSk6bm90KFtzdHlsZSo9ImRpc3BsYXk6IG5vbmUiXSk6aGFzKD4gLmNiaS12YWx1ZS1maWVsZCA+IC5jYmktc2VjdGlvbi10YWJsZSkgeyBkaXNwbGF5OiBibG9jayAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWU6aGFzKD4gLmNiaS12YWx1ZS1maWVsZCA+IC5jYmktc2VjdGlvbi10YWJsZSkgPiAuY2JpLXZhbHVlLXRpdGxlIHsgZGlzcGxheTogbm9uZSAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWU6aGFzKD4gLmNiaS12YWx1ZS1maWVsZCA+IC5jYmktc2VjdGlvbi10YWJsZSkgPiAuY2JpLXZhbHVlLWZpZWxkIHsgd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWF4LXdpZHRoOiBub25lICFpbXBvcnRhbnQ7IGZsZXg6IDEgMSAxMDAlICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAhaW1wb3J0YW50OyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7IH0KLmNiaS1zZWN0aW9uLXRhYmxlOm5vdCguaHAtbnRhYmxlKSAuY2JpLWRyb3Bkb3duOm5vdCguYnRuKTpub3QoW2NsYXNzKj0iY2JpLWJ1dHRvbiJdKSwKLmNiaS1zZWN0aW9uLXRhYmxlOm5vdCguaHAtbnRhYmxlKSBzZWxlY3QsCi5jYmktc2VjdGlvbi10YWJsZTpub3QoLmhwLW50YWJsZSkgaW5wdXQ6bm90KFt0eXBlPWNoZWNrYm94XSk6bm90KFt0eXBlPXJhZGlvXSk6bm90KFt0eXBlPWJ1dHRvbl0pOm5vdChbdHlwZT1zdWJtaXRdKTpub3QoW3R5cGU9aGlkZGVuXSk6bm90KC5jYmktYnV0dG9uKSB7CiAgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0U0RUZGQiAwJSwgI0QyRTRGNyAxMDAlKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCB2YXIoLS1jdGwtZWRnZSkgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMTBweCAhaW1wb3J0YW50OwogIGNvbG9yOiB2YXIoLS1jdGwtaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tY3RsLWluaykgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMDsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAzcHggcmdiYSgyNSw5NSwxOTAsLjE4KSwgMCAxcHggMCByZ2JhKDI1NSwyNTUsMjU1LC43KSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAuY2JpLXNlY3Rpb24tdGFibGUgaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCwgaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZS1yb3cgaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCB7CiAgYmFja2dyb3VuZDogdXJsKCJkYXRhOmltYWdlL3N2Zyt4bWwsJTNDc3ZnIHhtbG5zPSdodHRwOi8vd3d3LnczLm9yZy8yMDAwL3N2Zycgdmlld0JveD0nMCAwIDIwIDIwJyUzRSUzQ3BhdGggZD0nTTUgMTAuNWwzLjIgMy4yTDE1IDYuOCcgZmlsbD0nbm9uZScgc3Ryb2tlPSd3aGl0ZScgc3Ryb2tlLXdpZHRoPScyLjYnIHN0cm9rZS1saW5lY2FwPSdyb3VuZCcgc3Ryb2tlLWxpbmVqb2luPSdyb3VuZCcvJTNFJTNDL3N2ZyUzRSIpIGNlbnRlciAvIDEwMCUgMTAwJSBuby1yZXBlYXQsIHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsKICBib3JkZXItY29sb3I6ICNmZmYgIWltcG9ydGFudDsgYWNjZW50LWNvbG9yOiB2YXIoLS1hY2MyKSAhaW1wb3J0YW50Owp9Ci5jYmktc2VjdGlvbi1jcmVhdGUgLmNiaS1idXR0b24sIC5jYmktc2VjdGlvbi1jcmVhdGUgaW5wdXQuY2JpLWJ1dHRvbiwgLmNiaS1zZWN0aW9uLWNyZWF0ZSAuY2JpLWJ1dHRvbi1hZGQgewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgcmdiYSgxOTAsMjUwLDI1NSwuODUpICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDhweCAhaW1wb3J0YW50OwogIGZvbnQtd2VpZ2h0OiA2MDAgIWltcG9ydGFudDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMXB4IDFweCByZ2JhKDI1NSwyNTUsMjU1LC42NSksIGluc2V0IDAgLTNweCA1cHggcmdiYSgwLDYwLDExMCwuMjUpLCAwIDAgMTBweCByZ2JhKDQwLDE5MCwyMzUsLjQ1KSwgMCA0cHggMTBweCAtNHB4IHJnYmEoMCw0MCw4MCwuNSkgIWltcG9ydGFudDsKfQouY2JpLXNlY3Rpb24tY3JlYXRlIGlucHV0LmNiaS1pbnB1dC10ZXh0LCAuY2JpLXNlY3Rpb24tY3JlYXRlID4gaW5wdXRbdHlwZT10ZXh0XSB7IG1pbi13aWR0aDogMTgwcHg7IH0KCi8qIC0tLSDkuIDplK7kupLmjaLlvIDlhbPvvJrmlL7ov5vpobXpnaLlr7zoiKrmnaHlj7Pnq6/vvIjlm7rlrprlnKjooajlpLTvvIkgLS0tICovCnVsLnRhYnM6aGFzKD4gI2hwLW1vZGUtdG9nZ2xlKSB7IHdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IH0KI2hwLW1vZGUtdG9nZ2xlLmhwLWludGFiIHsgZmxvYXQ6IG5vbmU7IGRpc3BsYXk6IGlubGluZS1mbGV4OyBtYXJnaW46IDAgMnB4IDAgYXV0byAhaW1wb3J0YW50OyBhbGlnbi1zZWxmOiBjZW50ZXI7IGZsZXg6IDAgMCBhdXRvOyB9CiNocC1tb2RlLXRvZ2dsZS5ocC1maXhlZCB7IHRvcDogMTBweDsgcmlnaHQ6IDE4cHg7IH0KQG1lZGlhIChtYXgtd2lkdGg6IDg1MHB4KSB7IHVsLnRhYnM6aGFzKD4gI2hwLW1vZGUtdG9nZ2xlKSB7IHdpZHRoOiAxMDAlICFpbXBvcnRhbnQ7IH0gI2hwLW1vZGUtdG9nZ2xlLmhwLWludGFiIHsgbWFyZ2luOiA0cHggMCAwIGF1dG8gIWltcG9ydGFudDsgfSB9CgovKiA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQogICB2N++8muagh+etviA9IOavj+mhueeLrOeri+eahOeOu+eSg+iDtuWbiu+8iOS4gOaOku+8ie+8m+iKgueCueWNoeeJh+mHjOeahOaMiemSruaUuea1heiJsueOu+eSg++8jOWtl+eci+W+l+a4hQogICA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PSAqLwp1bC50YWJzLCAuY2JpLXRhYm1lbnUgewogIGdhcDogMTBweCAhaW1wb3J0YW50OyBwYWRkaW5nOiAwICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAwICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsKfQp1bC50YWJzID4gbGkgPiBhLCAuY2JpLXRhYm1lbnUgPiBsaSA+IGEgewogIHBhZGRpbmc6IDhweCAyMHB4ICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDk5OXB4ICFpbXBvcnRhbnQ7IGZvbnQtd2VpZ2h0OiA2MDAgIWltcG9ydGFudDsKICBjb2xvcjogIzE0NDA2QSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzE0NDA2QSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0UxRUNGOCkgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgI0ZGRkZGRiAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMjUsOTUsMTkwLC4xOCksIDAgNXB4IDEwcHggLTNweCByZ2JhKDgsNDAsOTAsLjQwKSAhaW1wb3J0YW50Owp9CnVsLnRhYnMgPiBsaTpob3ZlciA+IGEsIC5jYmktdGFibWVudSA+IGxpOmhvdmVyID4gYSB7IGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0NGRTJGNikgIWltcG9ydGFudDsgZmlsdGVyOiBub25lOyB9CnVsLnRhYnMgPiBsaS5hY3RpdmUgPiBhLCB1bC50YWJzID4gbGkuc2VsZWN0ZWQgPiBhLCAuY2JpLXRhYm1lbnUgPiBsaS5jYmktdGFiID4gYSwgLmNiaS10YWJtZW51ID4gbGkuYWN0aXZlID4gYSB7CiAgY29sb3I6ICNmZmYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNmZmYgIWltcG9ydGFudDsgYmFja2dyb3VuZDogdmFyKC0tYWN0LWJnKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC45KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IDAgMCAxNHB4IHJnYmEoNDcsMTU3LDIzMiwuODApLCBpbnNldCAwIDJweCAycHggcmdiYSgyNTUsMjU1LDI1NSwuNjUpLCBpbnNldCAwIC00cHggOHB4IHJnYmEoMCwzMCwxMTAsLjM1KSAhaW1wb3J0YW50Owp9CgouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkIC50ZCAuY2JpLWJ1dHRvbjpub3QoLmNiaS1idXR0b24tYXBwbHkpOm5vdCguY2JpLWJ1dHRvbi1yZW1vdmUpOm5vdCguY2JpLWJ1dHRvbi1uZWdhdGl2ZSk6bm90KC5jYmktYnV0dG9uLWFjdGlvbiksCi5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQgLnRkIC5kcmFnLWhhbmRsZSwgLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZCAudGQgW2NsYXNzKj0iZHJhZyJdIHsKICBjb2xvcjogIzBBMkY1QSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBBMkY1QSAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgI0Y2RkFGRiwgI0M5REZGNikgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgI2ZmZiAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMjUsOTUsMTkwLC4yMiksIDAgNHB4IDhweCAtM3B4IHJnYmEoOCw0MCw5MCwuNDApICFpbXBvcnRhbnQ7Cn0KLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZDpoYXMoaW5wdXRbdHlwZT1jaGVja2JveF06Y2hlY2tlZCkgLnRkIC5jYmktYnV0dG9uOm5vdCguY2JpLWJ1dHRvbi1hcHBseSk6bm90KC5jYmktYnV0dG9uLXJlbW92ZSk6bm90KC5jYmktYnV0dG9uLW5lZ2F0aXZlKTpub3QoLmNiaS1idXR0b24tYWN0aW9uKSB7CiAgY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsKfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkIC50ZCAuY2JpLWJ1dHRvbi1yZW1vdmUsIC5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQgLnRkIC5jYmktYnV0dG9uLW5lZ2F0aXZlIHsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50Owp9CgovKiAtLS0gdjjvvJrlvIDlhbPmlL7ov5vnirbmgIHljaHniYflj7PkvqfvvJvlvLnnqpfmjInpkq7vvJvor7TmmI7mloflrZfmjaLooYzvvJvmoIfpopjooYzpmpDol48gLS0tICovCiNzdGF0dXNfYmFyIHsgcG9zaXRpb246IHJlbGF0aXZlOyB9CiNocC1tb2RlLXRvZ2dsZS5ocC1pbnN0YXR1cyB7IHBvc2l0aW9uOiBhYnNvbHV0ZTsgZmxvYXQ6IG5vbmU7IHJpZ2h0OiAyMHB4OyB0b3A6IDUwJTsgdHJhbnNmb3JtOiB0cmFuc2xhdGVZKC01MCUpOyBtYXJnaW46IDAgIWltcG9ydGFudDsgei1pbmRleDogNTsgfQpAbWVkaWEgKG1heC13aWR0aDogODUwcHgpIHsgI2hwLW1vZGUtdG9nZ2xlLmhwLWluc3RhdHVzIHsgcG9zaXRpb246IHN0YXRpYzsgdHJhbnNmb3JtOiBub25lOyBtYXJnaW46IDhweCAwIDAgIWltcG9ydGFudDsgfSB9Ci5ocC1udGFibGUgLmNiaS1zZWN0aW9uLXRhYmxlLXRpdGxlcywgLmhwLW50YWJsZSAudGFibGUtdGl0bGVzLCAuaHAtbnRhYmxlIHRoZWFkIHsgZGlzcGxheTogbm9uZSAhaW1wb3J0YW50OyB9Ci5jYmktdmFsdWUtZGVzY3JpcHRpb24geyB3aGl0ZS1zcGFjZTogbm9ybWFsICFpbXBvcnRhbnQ7IG92ZXJmbG93LXdyYXA6IGFueXdoZXJlOyBtYXgtd2lkdGg6IDEwMCU7IH0KaHRtbCBib2R5IC5tb2RhbCAuY2JpLWJ1dHRvbiwgaHRtbCBib2R5IC5tb2RhbCBidXR0b24sIGh0bWwgYm9keSAubW9kYWwgLmJ0biwgaHRtbCBib2R5ICNtb2RhbF9vdmVybGF5IC5jYmktYnV0dG9uLCBodG1sIGJvZHkgI21vZGFsX292ZXJsYXkgYnV0dG9uIHsKICBtaW4td2lkdGg6IDk2cHg7IHBhZGRpbmc6IDdweCAyMHB4ICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDk5OXB4ICFpbXBvcnRhbnQ7IGZvbnQtd2VpZ2h0OiA2MDAgIWltcG9ydGFudDsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyBvcGFjaXR5OiAxICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogdmFyKC0tYWN0LWJnKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC45KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IDAgMCAxMnB4IHJnYmEoNDcsMTU3LDIzMiwuNiksIGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC42KSwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDAsMzAsMTEwLC4zNSkgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgLm1vZGFsIC5jYmktYnV0dG9uLW5lZ2F0aXZlLCBodG1sIGJvZHkgLm1vZGFsIC5jYmktYnV0dG9uLW5ldXRyYWwgeyBjb2xvcjogIzBBMkY1QSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBBMkY1QSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNGNkZBRkYsICNDOURGRjYpICFpbXBvcnRhbnQ7IH0KCi8qIC0tLSB2Oe+8mueKtuaAgeiDtuWbiiA9IOWSjOagh+etviAvIOaMiemSruWQjOasviAzRCDnmb3njrvnkoPvvIzmloflrZfkuI7lv4Pot7Pnu5/kuIDnu7/oibIgLS0tICovCiNzZXJ2aWNlX3N0YXR1cyB7CiAgYmFja2dyb3VuZDogdmFyKC0tZ2xvc3MpLCBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjRkZGRkZGLCAjRTFFQ0Y4KSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCAjRkZGRkZGICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDIycHggIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDI1LDk1LDE5MCwuMTgpLCAwIDVweCAxMHB4IC0zcHggcmdiYSg4LDQwLDkwLC40MCkgIWltcG9ydGFudDsKICBjb2xvcjogIzBCN0EzRSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBCN0EzRTsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsKfQojc2VydmljZV9zdGF0dXMgZW0sICNzZXJ2aWNlX3N0YXR1cyBzdHJvbmcsICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6Z3JlZW4iXSwgI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSIxNmEzNGEiXSB7IGNvbG9yOiAjMEI3QTNFICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMEI3QTNFOyB9CiNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6cmVkIl0sICNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iZGMyNjI2Il0geyBjb2xvcjogI0IwMTkxOSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI0IwMTkxOTsgfQojc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImQ5NzcwNiJdLCAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9Im9yYW5nZSJdIHsgY29sb3I6ICM4QTRGMDUgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICM4QTRGMDU7IH0KI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0geyBiYWNrZ3JvdW5kOiByZ2JhKDExLDEyMiw2MiwuMTApICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIGN1cnJlbnRDb2xvciAhaW1wb3J0YW50OyB9CiNzZXJ2aWNlX3N0YXR1cyBzcGFuW3N0eWxlKj0iY29sb3I6Z3JlZW4iXSBzdHJvbmc6OmFmdGVyIHsKICBiYWNrZ3JvdW5kLWltYWdlOiB1cmwoImRhdGE6aW1hZ2Uvc3ZnK3htbCwlM0NzdmcgeG1sbnM9J2h0dHA6Ly93d3cudzMub3JnLzIwMDAvc3ZnJyB2aWV3Qm94PScwIDAgMjAgMTYnJTNFJTNDcGF0aCBkPSdNMSA4aDRsMi41LTYgNCAxMiAyLjUtNkgxOScgZmlsbD0nbm9uZScgc3Ryb2tlPSclMjMxNEE0NEQnIHN0cm9rZS13aWR0aD0nMicgc3Ryb2tlLWxpbmVjYXA9J3JvdW5kJyBzdHJva2UtbGluZWpvaW49J3JvdW5kJy8lM0UlM0Mvc3ZnJTNFIikgIWltcG9ydGFudDsKfQouaHAtbm9kZS1iYXRjaGJhciBzZWxlY3QuaHAtbm9kZS1zY29wZSB7IHBhZGRpbmc6IDZweCAxMnB4ICFpbXBvcnRhbnQ7IH0KCi8qIC0tLSB2MTDvvJrlvLnnqpfmmK/mtYXoibLlupXvvIzph4zpnaLnmoTlsI/ljaHniYcgLyDmloflrZfkuIDlvovnlKjmt7HoibLmloflrZfnmoTlhrDlt53phY3oibLvvIzpgb/lhY3nmb3lrZfokL3lnKjnmb3lupXkuIogLS0tICovCmh0bWwgLm1vZGFsLCBodG1sICNtb2RhbF9vdmVybGF5IC5tb2RhbCB7CgogIC8qIOWkp+WNoeeJhyA9IOWGsOW3neiTne+8mua3oeiTneejqOeggiArIOeZveiJsuWPjOWxguaPj+i+uSAqLwogIC0tYmlnLWJnOiByYWRpYWwtZ3JhZGllbnQoMTIwJSA5MCUgYXQgNiUgMCUsIHJnYmEoMjU1LDI1NSwyNTUsLjQ1KSwgcmdiYSgyNTUsMjU1LDI1NSwwKSA1NSUpLCBsaW5lYXItZ3JhZGllbnQoMTYwZGVnLCAjOEZDMEVBIDAlLCAjQjdEOUYyIDM4JSwgI0M5RTNGNiA2MiUsICNBNkNCRUIgMTAwJSk7CiAgLS1iaWctZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOwogIC0tYmlnLXNoYWRvdzogaW5zZXQgMCAwIDAgM3B4IHJnYmEoMjU1LDI1NSwyNTUsLjg1KSwgaW5zZXQgMCAwIDAgNHB4IHJnYmEoMTEwLDE2NSwyMTUsLjQ1KSwgaW5zZXQgMCA4cHggMTJweCAtNnB4ICNmZmYsIDAgMTRweCAzMHB4IC0xMnB4IHJnYmEoMzAsODAsMTQwLC40NSk7CiAgLS1yaW5nLWdhcDogcmdiYSgyNTUsMjU1LDI1NSwuODUpOwogIC0tcmluZy1saW5lOiByZ2JhKDExMCwxNjUsMjE1LC41MCk7CiAgLS1tYWpvci1pbms6ICMwQjJBNEE7CiAgLS1tYWpvci1zdWI6ICMyNTUwN0M7CiAgLS1saW5rLWluazogIzBBNUFBNjsKICAtLW5lc3QtYmc6IHJnYmEoMjU1LDI1NSwyNTUsLjMwKTsKICAtLW5lc3QtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuNzUpOwogIC0tcm93LWxpbmU6IHJnYmEoMTAsNTAsMTAwLC4xNCk7CgogIC8qIOWwj+WNoeeJh++8iOacqumAieS4re+8iT0g55m96Imy56Oo56CC546755KDICovCiAgLS1zbWFsbC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuNzApIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4yNCkgMTAwJSk7CiAgLS1zbWFsbC1zb2xpZDogcmdiYSgyNTUsMjU1LDI1NSwuNDgpOwogIC0tc21hbGwtc29saWQtaG92ZXI6IHJnYmEoMjU1LDI1NSwyNTUsLjY2KTsKICAtLXNtYWxsLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXNtYWxsLXNoYWRvdzogaW5zZXQgMCAycHggMXB4ICNmZmYsIGluc2V0IDAgLTJweCA0cHggcmdiYSg2MCwxMjAsMTkwLC4zMCksIDAgNnB4IDEycHggLTZweCByZ2JhKDMwLDgwLDE1MCwuNDUpOwogIC0tc21hbGwtaW5rOiAjMEIyQTRBOwogIC0tc21hbGwtc3ViOiAjMkY1QTg2OwoKICAvKiDljprnjrvnkoPlnZfvvIjpgInkuK0gLyDlvZPliY3vvIk9IOS6ruiTnSAqLwogIC0tc2xhYi1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzdDQzRGQSAwJSwgIzNFOUNFRSAyNSUsICMxRjdBRTAgNzAlLCAjM0E5M0YwIDEwMCUpOwogIC0tc2xhYi1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45Mik7CiAgLS1zbGFiLXNoYWRvdzogaW5zZXQgMCAycHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjcwKSwgaW5zZXQgMCAtM3B4IDVweCByZ2JhKDE1MCwyMTUsMjU1LC42MCksIGluc2V0IDNweCAwIDJweCByZ2JhKDI1NSwyNTUsMjU1LC4yOCksIGluc2V0IC00cHggMCAzcHggcmdiYSgxOTAsMjMwLDI1NSwuNDApLCAwIDAgMTRweCByZ2JhKDcwLDE2MCwyNTUsLjUwKSwgMCA4cHggMTZweCAtNnB4IHJnYmEoMjAsNzAsMTUwLC41NSk7CgogIC0tZ3JwLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC41NSksIHJnYmEoMjU1LDI1NSwyNTUsLjMyKSk7CiAgLS1ncnAtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuOTUpOwogIC0tdGFiLWluazogIzBCMkE0QTsKICAtLXRhYi1hY3QtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICM4RUQwRkIgMCUsICMzQzlBRUMgMTAwJSk7CiAgLS10YWItYWN0LWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXRhYi1hY3QtZ2xvdzogMCAwIDEycHggcmdiYSg4MCwxNzAsMjU1LC43MCk7CgogIC0tYnRuLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC44MCksIHJnYmEoMjA1LDIyNSwyNDUsLjY1KSk7CiAgLS1idG4taW5rOiAjMEIyQTRBOwogIC0tYnRuLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLWFjdC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzVDQzRGQSAwJSwgIzFCOEJFNiAxMDAlKTsKICAtLWFjYzE6ICMxRjdBRTA7CiAgLS1hY2MyOiAjNEFBOEY1OwoKICAtLXRnLWJnOiB2YXIoLS1nbG9zcy1kYXJrKSwgbGluZWFyLWdyYWRpZW50KDEzNWRlZywgIzEyM0Y4MCAwJSwgIzIyNjhCOCAxMDAlKTsKCiAgLS1waWxsLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjRkZGRkZGIDAlLCAjRENFQkY5IDEwMCUpOwogIC0tcGlsbC1lZGdlOiAjRkZGRkZGOwogIC0tcGlsbC1nbG93OiAwIDAgMTJweCByZ2JhKDI1NSwyNTUsMjU1LC45NSksIDAgNHB4IDEwcHggLTRweCByZ2JhKDMwLDgwLDE1MCwuNDUpOwogIC0tcGlsbC1pbms6ICMwRjNGNkE7Cn0KLyog5Yaw5bed6JOd77ya5bqV6Imy5Y+W55CG5oOz5Zu+6YeM4pGj5Y+36Z2S6JOd5Y6a546755KD55qE6Imy55u477yM5pW05L2T5pu06JOd44CB5pu06YCa6YCPICovCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIHsKICAtLXBhZ2UtYmc6IGxpbmVhci1ncmFkaWVudCgxNjBkZWcsICNEQ0VCRkEgMCUsICNDNkUwRjcgNTUlLCAjREFFQUY4IDEwMCUpOwogIC0tYmlnLWJnOiByYWRpYWwtZ3JhZGllbnQoMTIwJSA5MCUgYXQgNiUgMCUsIHJnYmEoMjU1LDI1NSwyNTUsLjQ1KSwgcmdiYSgyNTUsMjU1LDI1NSwwKSA1NSUpLCBsaW5lYXItZ3JhZGllbnQoMTYwZGVnLCAjNUZCMUVFIDAlLCAjOENDQkY0IDM4JSwgI0FFREJGOCA2MiUsICM3MkI5RUYgMTAwJSk7Cn0KLyog5bu26L+f5bCP6IO25ZuK77ya5ZKM5qCH562+5ZCM5qy+IDNEIOeZveeOu+eSg++8m+eKtuaAgeiDtuWbiuW6leiJsueVpeW4pua3oeiTne+8jOiuqeWwj+iDtuWbiuiDvea1ruWHuuadpSAqLwojc2VydmljZV9zdGF0dXMgeyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNGMkY5RkYsICNEM0U2RjcpICFpbXBvcnRhbnQ7IH0KI3NlcnZpY2Vfc3RhdHVzIHNwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0gewogIGRpc3BsYXk6IGlubGluZS1ibG9jazsgcGFkZGluZzogMXB4IDE0cHggIWltcG9ydGFudDsgbWFyZ2luLWxlZnQ6IDRweDsgYm9yZGVyLXJhZGl1czogOTk5cHggIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDYwMCAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0U2RjBGQSkgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgI0ZGRkZGRiAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMjUsOTUsMTkwLC4xNiksIDAgNHB4IDhweCAtMnB4IHJnYmEoOCw0MCw5MCwuNDApICFpbXBvcnRhbnQ7Cn0KCi8qIC0tLSB2MTHvvJrlhrDlt53ok50gPSDmt7Hok53lpKfljaHniYfvvIjlj5blvIDlhbPog7blm4rnmoTok53vvIkrIOWNiumAj+aYjueOu+eSg+Wwj+WNoeeJh++8jOe7k+aehOS4juaegeWFiemdkuS4gOiHtCAtLS0gKi8KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gewogIC0tYmlnLWJnOiByYWRpYWwtZ3JhZGllbnQoMTIwJSA5MCUgYXQgNiUgMCUsIHJnYmEoMjU1LDI1NSwyNTUsLjE0KSwgcmdiYSgyNTUsMjU1LDI1NSwwKSA1NSUpLCBsaW5lYXItZ3JhZGllbnQoMTY1ZGVnLCAjMEUzQTc4IDAlLCAjMTk1M0EzIDQyJSwgIzIzNjdCQyA3NiUsICMyQjc2Q0UgMTAwJSk7CiAgLS1iaWctZWRnZTogcmdiYSgxNzAsMjA4LDI1MCwuNzUpOwogIC0tYmlnLXNoYWRvdzogaW5zZXQgMCAwIDAgM3B4IHJnYmEoOCwzMCw3MCwuNTUpLCBpbnNldCAwIDAgMCA0cHggcmdiYSgxNzAsMjA4LDI1MCwuNTUpLCBpbnNldCAwIDhweCAxMnB4IC02cHggcmdiYSgyNTUsMjU1LDI1NSwuMjIpLCAwIDE0cHggMzBweCAtMTJweCByZ2JhKDEwLDQwLDEwMCwuNjApOwogIC0tcmluZy1nYXA6IHJnYmEoOCwzMCw3MCwuNTUpOwogIC0tcmluZy1saW5lOiByZ2JhKDE3MCwyMDgsMjUwLC41NSk7CiAgLS1tYWpvci1pbms6ICNGRkZGRkY7CiAgLS1tYWpvci1zdWI6IHJnYmEoMjU1LDI1NSwyNTUsLjg4KTsKICAtLWxpbmstaW5rOiAjQkZFMEZGOwogIC0tbmVzdC1iZzogcmdiYSgwLDAsMCwuMTQpOwogIC0tbmVzdC1lZGdlOiByZ2JhKDE3MCwyMDgsMjUwLC4zMCk7CiAgLS1yb3ctbGluZTogcmdiYSgyNTUsMjU1LDI1NSwuMTYpOwogIC0tc21hbGwtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoMjU1LDI1NSwyNTUsLjIwKSAwJSwgcmdiYSgyNTUsMjU1LDI1NSwuMDcpIDEwMCUpOwogIC0tc21hbGwtc29saWQ6IHJnYmEoMjU1LDI1NSwyNTUsLjEyKTsKICAtLXNtYWxsLXNvbGlkLWhvdmVyOiByZ2JhKDI1NSwyNTUsMjU1LC4yMCk7CiAgLS1zbWFsbC1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC42MCk7CiAgLS1zbWFsbC1zaGFkb3c6IGluc2V0IDAgMXB4IDFweCByZ2JhKDI1NSwyNTUsMjU1LC41MCksIGluc2V0IDAgLTJweCA0cHggcmdiYSgwLDAsMCwuMjUpLCAwIDZweCAxMnB4IC02cHggcmdiYSgwLDIwLDYwLC42MCk7CiAgLS1zbWFsbC1pbms6ICNGRkZGRkY7CiAgLS1zbWFsbC1zdWI6IHJnYmEoMjU1LDI1NSwyNTUsLjgyKTsKfQo6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSAuaHAtdXMgLmhwLXVzLXN0YXRzIHsgYmFja2dyb3VuZDogcmdiYSgwLDAsMCwuMTgpICFpbXBvcnRhbnQ7IH0KCi8qIC0tLSDoioLngrnljaHniYfvvJrlj7PkvqfmjInpkq7kuI3lho3ooqvljovnvKnvvJvooajmoLzkuI3lho3lkJHlt6blj7PmuqLlh7rvvJvmjInpkq7mjInmloflrZfkuIroibLvvIjliKDpmaQgPSDnuqLoibLvvIkgLS0tICovCi5ocC1udGFibGUgeyBkaXNwbGF5OiBibG9jayAhaW1wb3J0YW50OyB3aWR0aDogMTAwJSAhaW1wb3J0YW50OyBtYXgtd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDAgIWltcG9ydGFudDsgYm9yZGVyLXNwYWNpbmc6IDA7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7IG92ZXJmbG93OiB2aXNpYmxlICFpbXBvcnRhbnQ7IH0KLmhwLW50YWJsZSA+IHRib2R5LCAuaHAtbm9kZXMgeyB3aWR0aDogMTAwJSAhaW1wb3J0YW50OyBtYXgtd2lkdGg6IDEwMCUgIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveDsgfQouY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkIHsgZ3JpZC10ZW1wbGF0ZS1jb2x1bW5zOiBhdXRvIG1pbm1heCgwLCAxZnIpIDY0cHggbWF4LWNvbnRlbnQgbWF4LWNvbnRlbnQgIWltcG9ydGFudDsgfQouaHAtbmNhcmQgPiBbZGF0YS1ocGs9ImFwIl0sIC5ocC1uY2FyZCA+IFtkYXRhLWhwaz0idHkiXSwgLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJhY3QiXSB7IG1pbi13aWR0aDogbWF4LWNvbnRlbnQ7IG92ZXJmbG93OiB2aXNpYmxlICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQgW2RhdGEtaHBiXSB7IG1pbi13aWR0aDogNTRweDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAuY2JpLXNlY3Rpb24tdGFibGUtcm93LmhwLW5jYXJkIFtkYXRhLWhwYj0iZGVsIl0gewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHJnYmEoMjU1LDIwNSwxOTUsLjkwKSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNGRjk0ODIgMCUsICNFQzVCNEEgMTAwJSkgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDFweCAxcHggcmdiYSgyNTUsMjU1LDI1NSwuNTUpLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMTIwLDEwLDAsLjI1KSwgMCAwIDhweCByZ2JhKDI1NSwxMjAsMTAwLC4zNSksIDAgNHB4IDEwcHggLTRweCByZ2JhKDEyMCwyMCwxMCwuNSkgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZCBbZGF0YS1ocGI9ImVkaXQiXSwgaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZS1yb3cuaHAtbmNhcmQgW2RhdGEtaHBiPSJkcmFnIl0gewogIGNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMEEyRjVBICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkICNmZmYgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNGNkZBRkYsICNDOURGRjYpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4ICNmZmYsIGluc2V0IDAgLTNweCA1cHggcmdiYSgyNSw5NSwxOTAsLjIyKSwgMCA0cHggOHB4IC0zcHggcmdiYSg4LDQwLDkwLC40MCkgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZCBbZGF0YS1ocGI9ImFwcCJdIHsKICBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC45KSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1hY3QtYmcpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjYpLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMCwzMCwxMTAsLjM1KSwgMCA0cHggMTBweCAtM3B4IHJnYmEoOCw0MCwxMTAsLjQ1KSAhaW1wb3J0YW50Owp9CgovKiAtLS0gdjEy77ya56ys5LiA6KGMID0g5ZCN56ew77yb56ys5LqM6KGMID0g5Zyw5Z2AIOerr+WPoyDljY/orq4g57Sn5oyo552A6Z2g5bem77yM5bqU55SoIC8g4omhIC8g57yW6L6RIC8g5Yig6ZmkIOW5tuaOkumdoOWPsyAtLS0gKi8KLmNiaS1zZWN0aW9uLXRhYmxlLXJvdy5ocC1uY2FyZCB7CiAgZ3JpZC10ZW1wbGF0ZS1jb2x1bW5zOiBhdXRvIG1pbm1heCgwLCBtYXgtY29udGVudCkgbWF4LWNvbnRlbnQgbWF4LWNvbnRlbnQgbWlubWF4KDhweCwgMWZyKSBtYXgtY29udGVudCBtYXgtY29udGVudCAhaW1wb3J0YW50OwogIGdyaWQtdGVtcGxhdGUtYXJlYXM6ICJjaGsgbm0gbm0gbm0gbm0gbm0gbm0iICJjaGsgYWQgcG8gdHkgZ2FwIGFwIGFjdCIgIWltcG9ydGFudDsKICBjb2x1bW4tZ2FwOiAxNHB4ICFpbXBvcnRhbnQ7IHJvdy1nYXA6IDhweCAhaW1wb3J0YW50OyBhbGlnbi1pdGVtczogY2VudGVyICFpbXBvcnRhbnQ7Cn0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJhcCJdIHsgZ3JpZC1hcmVhOiBhcCAhaW1wb3J0YW50OyB0ZXh0LWFsaWduOiBsZWZ0ICFpbXBvcnRhbnQ7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJ0eSJdIHsgZ3JpZC1hcmVhOiB0eSAhaW1wb3J0YW50OyB0ZXh0LWFsaWduOiBsZWZ0ICFpbXBvcnRhbnQ7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJhY3QiXSB7IGdyaWQtYXJlYTogYWN0ICFpbXBvcnRhbnQ7IG1hcmdpbi1sZWZ0OiAtNnB4ICFpbXBvcnRhbnQ7IH0KLmhwLW5jYXJkID4gW2RhdGEtaHBrPSJubSJdIHsgZ3JpZC1hcmVhOiBubSAhaW1wb3J0YW50OyB9CgovKiA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PQogICB2MTTvvJrnirbmgIHog7blm4rlrZfoibLlj43lt64gLyDpgInmi6nlmajmoIfpopjkuI7mj5DnpLrog7blm4ogLyDml6Xlv5fmjInpkq4gLyDmj5DnpLrmnaHog7blm4oKICAgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0gKi8KCi8qIC0tLSDnirbmgIHog7blm4rvvJrmraPmlofmt7Hmtbflhpvok53vvIzjgIzov5DooYzkuK3jgI0r5b+D6Lez57u/77yM5bu26L+f5bCP6IO25ZuKPea3seiTneW6leeZveWtl++8iOS4ieenjeminOiJsuS6kuebuOWPjeW3ru+8iSAtLS0gKi8KaHRtbCBib2R5ICNzZXJ2aWNlX3N0YXR1cyB7IGNvbG9yOiAjMTIzNTZCICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMTIzNTZCICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5ICNzZXJ2aWNlX3N0YXR1cyBlbSwgaHRtbCBib2R5ICNzZXJ2aWNlX3N0YXR1cyBzdHJvbmcsIGh0bWwgYm9keSAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOmdyZWVuIl0sIGh0bWwgYm9keSAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImNvbG9yOiBncmVlbiJdIHsKICBjb2xvcjogIzBBOEY0NSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBBOEY0NSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImZvbnQtd2VpZ2h0OmJvbGQiXSB7CiAgY29sb3I6ICNGRkZGRkYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNGRkZGRkYgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IDAgMXB4IDJweCByZ2JhKDAsMzAsOTAsLjU1KSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzLWRhcmssIGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoMjU1LDI1NSwyNTUsLjI4KSwgcmdiYSgyNTUsMjU1LDI1NSwwKSA1MCUpKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzNEOEJFQSAwJSwgIzE2NUJDMCAxMDAlKSAhaW1wb3J0YW50OwogIGJvcmRlcjogMXB4IHNvbGlkIHJnYmEoMjU1LDI1NSwyNTUsLjg1KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC41NSksIGluc2V0IDAgLTNweCA1cHggcmdiYSgwLDMwLDExMCwuMzUpLCAwIDRweCA4cHggLTJweCByZ2JhKDgsNDAsOTAsLjQ1KSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAjc2VydmljZV9zdGF0dXMgc3BhbltzdHlsZSo9ImZvbnQtd2VpZ2h0OmJvbGQiXSAqIHsgY29sb3I6ICNGRkZGRkYgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNGRkZGRkYgIWltcG9ydGFudDsgfQoKLyogLS0tIOi0n+i9veWdh+ihoeiKgueCuemAieaLqeWZqO+8muagh+mimCArIOaPkOekuiA9IOWtkOW8ueiDtuWbiiAtLS0gKi8KLmhwLXVzIHN1bW1hcnkgewogIGRpc3BsYXk6IGlubGluZS1mbGV4ICFpbXBvcnRhbnQ7IGFsaWduLWl0ZW1zOiBjZW50ZXI7IGdhcDogOHB4OyB3aWR0aDogZml0LWNvbnRlbnQ7IG1heC13aWR0aDogMTAwJTsgYm94LXNpemluZzogYm9yZGVyLWJveDsKICBwYWRkaW5nOiA4cHggMjJweCAhaW1wb3J0YW50OyBtYXJnaW46IDRweCAwIDhweCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiA5OTlweCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNzAwICFpbXBvcnRhbnQ7CiAgY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsgdGV4dC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNGRkZGRkYsICNFMUVDRjgpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkICNGRkZGRkYgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDJweCAycHggI2ZmZiwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDI1LDk1LDE5MCwuMTgpLCAwIDVweCAxMHB4IC0zcHggcmdiYSg4LDQwLDkwLC40MCkgIWltcG9ydGFudDsKfQouaHAtdXMgc3VtbWFyeTpiZWZvcmUgeyBtYXJnaW4tcmlnaHQ6IDAgIWltcG9ydGFudDsgY29sb3I6ICMxQjZGRDg7IH0KLmhwLXVzIC5ocC11cy1oZWxwIHsKICBkaXNwbGF5OiBibG9jazsgd2lkdGg6IGZpdC1jb250ZW50OyBtYXgtd2lkdGg6IDEwMCU7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7IG9wYWNpdHk6IDEgIWltcG9ydGFudDsKICBwYWRkaW5nOiA3cHggMjBweCAhaW1wb3J0YW50OyBtYXJnaW46IDJweCAwIDEycHggIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMjJweCAhaW1wb3J0YW50OyBsaW5lLWhlaWdodDogMS41OyBmb250LXdlaWdodDogNjAwOwogIGNvbG9yOiAjRkZGRkZGICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjRkZGRkZGICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuMjYpLCByZ2JhKDI1NSwyNTUsMjU1LC4xMCkpICFpbXBvcnRhbnQ7CiAgYm9yZGVyOiAxcHggc29saWQgcmdiYSgyNTUsMjU1LDI1NSwuNTUpICFpbXBvcnRhbnQ7CiAgYm94LXNoYWRvdzogaW5zZXQgMCAxcHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjU1KSwgaW5zZXQgMCAtMnB4IDRweCByZ2JhKDAsMzAsOTAsLjIwKSwgMCA0cHggOHB4IC0zcHggcmdiYSgwLDIwLDYwLC40MCkgIWltcG9ydGFudDsKfQouaHAtdXMgLmhwLXVzLWZvb3QgewogIGRpc3BsYXk6IGJsb2NrOyB3aWR0aDogZml0LWNvbnRlbnQ7IG1heC13aWR0aDogMTAwJTsgYm94LXNpemluZzogYm9yZGVyLWJveDsgb3BhY2l0eTogMSAhaW1wb3J0YW50OwogIHBhZGRpbmc6IDVweCAxNnB4ICFpbXBvcnRhbnQ7IGJvcmRlci1yYWRpdXM6IDE4cHggIWltcG9ydGFudDsKICBjb2xvcjogI0ZGRkZGRiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI0ZGRkZGRiAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoMjU1LDI1NSwyNTUsLjIwKSwgcmdiYSgyNTUsMjU1LDI1NSwuMDcpKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC40MCkgIWltcG9ydGFudDsKfQoKLyogLS0tIOaXpeW/l++8mua7muWKqOWMuiArIOaaguWBnCAvIOWkjeWItuaMiemSriAtLS0gKi8KI2xvZ190ZXh0YXJlYSB7IG92ZXJmbG93OiB2aXNpYmxlICFpbXBvcnRhbnQ7IG1heC1oZWlnaHQ6IG5vbmUgIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveDsgfQojbG9nX3RleHRhcmVhIHByZSB7IHdoaXRlLXNwYWNlOiBwcmUtd3JhcCAhaW1wb3J0YW50OyBtYXgtaGVpZ2h0OiBtaW4oNjJ2aCwgNjQwcHgpICFpbXBvcnRhbnQ7IG92ZXJmbG93OiBhdXRvICFpbXBvcnRhbnQ7IH0KLmhwLWxvZy1idG4geyBtYXJnaW4tbGVmdDogNnB4ICFpbXBvcnRhbnQ7IH0KLmhwLWxvZy1idG4uaHAtb24gewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLWFjdC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgcmdiYSgyNTUsMjU1LDI1NSwuOSkgIWltcG9ydGFudDsKfQoKLyogLS0tIOaPkOekuuadoe+8iOWQq+OAjOabtOaWsOiuoumYheaXtuWPkeeUn+mUmeivr+OAje+8iT0g546755KD6IO25ZuKIC0tLSAqLwpodG1sIGJvZHkgLmFsZXJ0LW1lc3NhZ2UsIGh0bWwgYm9keSAjbWFpbmNvbnRlbnQgPiAuYWxlcnQtbWVzc2FnZSwgaHRtbCBib2R5IC5jYmktbWFwID4gLmFsZXJ0LW1lc3NhZ2UgewogIGRpc3BsYXk6IGJsb2NrICFpbXBvcnRhbnQ7IGJveC1zaXppbmc6IGJvcmRlci1ib3g7IHdpZHRoOiBmaXQtY29udGVudDsgbWF4LXdpZHRoOiAxMDAlOwogIG1hcmdpbjogMTBweCAwICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDEwcHggMjRweCAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAyNnB4ICFpbXBvcnRhbnQ7CiAgY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICMwQTJGNUEgIWltcG9ydGFudDsgZm9udC13ZWlnaHQ6IDcwMCAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0UxRUNGOCkgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgI0ZGRkZGRiAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMjUsOTUsMTkwLC4xOCksIDAgNnB4IDE0cHggLTRweCByZ2JhKDgsNDAsOTAsLjQ1KSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAuYWxlcnQtbWVzc2FnZSA+ICosIGh0bWwgYm9keSAuYWxlcnQtbWVzc2FnZSBwLCBodG1sIGJvZHkgLmFsZXJ0LW1lc3NhZ2UgaDQgeyBtYXJnaW46IDJweCAwICFpbXBvcnRhbnQ7IGNvbG9yOiBpbmhlcml0ICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiBpbmhlcml0ICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5hbGVydC1tZXNzYWdlLmRhbmdlciwgaHRtbCBib2R5IC5hbGVydC1tZXNzYWdlLmVycm9yIHsKICBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNGRkYzRjIsICNGRkQ5RDYpICFpbXBvcnRhbnQ7IGNvbG9yOiAjOEExQzE0ICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjOEExQzE0ICFpbXBvcnRhbnQ7CiAgYm9yZGVyLWNvbG9yOiAjRkZFMURFICFpbXBvcnRhbnQ7Cn0KaHRtbCBib2R5IC5hbGVydC1tZXNzYWdlLndhcm5pbmcgeyBiYWNrZ3JvdW5kOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNGRkZCRUEsICNGRkU5QTgpICFpbXBvcnRhbnQ7IGNvbG9yOiAjNkI0QTAwICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjNkI0QTAwICFpbXBvcnRhbnQ7IH0KCi8qIC0tLSB2MTXvvJrmj5DnpLov6K+05piO6IO25ZuK55SoICM1NmNjZjLihpIjMmY4MGVkIOiTneiJsua4kOWPmCArIOeZveWtl++8iOW8ueeql+mHjOS5n+eci+W+l+a4he+8ie+8m+mdouWMheWxkSAvIOmhtemdouWvvOiIquihpeWwj+WNoeeJhyAtLS0gKi8KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtaGVscCwgaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtZm9vdCwgaHRtbCBib2R5IC5tb2RhbCAuaHAtdXMgLmhwLXVzLWhlbHAsIGh0bWwgYm9keSAubW9kYWwgLmhwLXVzIC5ocC11cy1mb290IHsKICBjb2xvcjogI0ZGRkZGRiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI0ZGRkZGRiAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogMCAxcHggMnB4IHJnYmEoMCw0MCwxMTAsLjU1KSAhaW1wb3J0YW50OwogIGJhY2tncm91bmQtaW1hZ2U6IGxpbmVhci1ncmFkaWVudCh0byByaWdodCwgIzU2Y2NmMiwgIzJmODBlZCkgIWltcG9ydGFudDsgYmFja2dyb3VuZC1jb2xvcjogIzJmODBlZCAhaW1wb3J0YW50OwogIGJvcmRlcjogMXB4IHNvbGlkIHJnYmEoMjU1LDI1NSwyNTUsLjg1KSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC41NSksIGluc2V0IDAgLTNweCA1cHggcmdiYSgwLDMwLDExMCwuMjUpLCAwIDRweCA4cHggLTNweCByZ2JhKDgsNDAsOTAsLjQ1KSAhaW1wb3J0YW50Owp9CgovKiAtLS0gdjE377ya6aG15aS05pCc57Si5qGG5Y675o6J6YeM6Z2i5aSa5Ye65p2l55qE55m96Imy6IO25ZuKIC0tLSAqLwpodG1sIGJvZHkgW2RhdGEtaHBjYXJkPSIxIl0gaW5wdXQsIGh0bWwgYm9keSBbZGF0YS1ocGNhcmQ9IjEiXSBpbnB1dDpmb2N1cywgaHRtbCBib2R5IFtkYXRhLWhwY2FyZD0iMSJdIGlucHV0OmhvdmVyIHsKICBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kLWltYWdlOiBub25lICFpbXBvcnRhbnQ7IGJvcmRlcjogMCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7IG91dGxpbmU6IG5vbmUgIWltcG9ydGFudDsKICBib3JkZXItcmFkaXVzOiAwICFpbXBvcnRhbnQ7IHBhZGRpbmctbGVmdDogNHB4ICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNTAwICFpbXBvcnRhbnQ7CiAgY29sb3I6ICMxMjM1NkIgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICMxMjM1NkIgIWltcG9ydGFudDsKfQoKLyogLS0tIHYyMe+8muacjeWKoeerr+etiemhtemdoueahOihqOagvCAvIOihqOWNleS4jeWGjei0tOedgOWNoeeJh+W3pui+ue+8mue7n+S4gOW3puWGhei+uei3nSAyMnB477yM5ZKM5YW25a6D6aG15a+56b2QIC0tLSAqLwpodG1sIGJvZHkgLmNiaS1zZWN0aW9uLXRhYmxlOm5vdCguaHAtbnRhYmxlKSAudGg6Zmlyc3QtY2hpbGQsIGh0bWwgYm9keSAuY2JpLXNlY3Rpb24tdGFibGU6bm90KC5ocC1udGFibGUpIC50ZDpmaXJzdC1jaGlsZCwKaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZTpub3QoLmhwLW50YWJsZSkgdGg6Zmlyc3QtY2hpbGQsIGh0bWwgYm9keSAuY2JpLXNlY3Rpb24tdGFibGU6bm90KC5ocC1udGFibGUpIHRkOmZpcnN0LWNoaWxkIHsgcGFkZGluZy1sZWZ0OiAyMnB4ICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZTpub3QoLmhwLW50YWJsZSkgeyB3aWR0aDogMTAwJSAhaW1wb3J0YW50OyBib3gtc2l6aW5nOiBib3JkZXItYm94OyB9Cmh0bWwgYm9keSAuY2JpLXNlY3Rpb24tdGFibGU6bm90KC5ocC1udGFibGUpIC50ci5wbGFjZWhvbGRlciA+IC50ZCwgaHRtbCBib2R5IC5jYmktc2VjdGlvbi10YWJsZTpub3QoLmhwLW50YWJsZSkgdHIucGxhY2Vob2xkZXIgPiB0ZCB7IHdpZHRoOiBhdXRvICFpbXBvcnRhbnQ7IHRleHQtYWxpZ246IGxlZnQgIWltcG9ydGFudDsgfQpodG1sIGJvZHkgLmNiaS1zZWN0aW9uID4gaDMsIGh0bWwgYm9keSAuY2JpLXNlY3Rpb24gPiBsZWdlbmQsIGh0bWwgYm9keSAuY2JpLXNlY3Rpb24tbm9kZSA+IGgzIHsgcGFkZGluZy1sZWZ0OiAyMnB4OyB9Cmh0bWwgYm9keSAuY2JpLXNlY3Rpb24tbm9kZSA+IC5jYmktdmFsdWUsIGh0bWwgYm9keSAuY2JpLXNlY3Rpb24gPiAuY2JpLXZhbHVlIHsgcGFkZGluZy1sZWZ0OiAyMnB4OyBwYWRkaW5nLXJpZ2h0OiAyMnB4OyBib3gtc2l6aW5nOiBib3JkZXItYm94OyB9CgovKiAtLS0gdjIy77ya6YCJ5oup5ZmoID0g5LiA5pW05Z2X546755KD5aSn5Z2X77yM5LiK6Z2i5Y+g5Yqg5qCH6aKY6IO25ZuKIC8g5o+Q56S66IO25ZuKIC8g6K6i6ZiF57uE5bCP5Y2h54mHIC0tLSAqLwpodG1sIGJvZHkgLmhwLXVzIHsKICBkaXNwbGF5OiBibG9jazsgYm94LXNpemluZzogYm9yZGVyLWJveDsgcGFkZGluZzogMTRweCAxOHB4IDE2cHggIWltcG9ydGFudDsgbWFyZ2luOiAxMnB4IDAgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMjJweCAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoMjU1LDI1NSwyNTUsLjEyKSwgcmdiYSgwLDAsMCwuMjApKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC4zMikgIWltcG9ydGFudDsKICBib3gtc2hhZG93OiBpbnNldCAwIDFweCAycHggcmdiYSgyNTUsMjU1LDI1NSwuMzApLCBpbnNldCAwIC0zcHggOHB4IHJnYmEoMCwwLDAsLjE4KSwgMCA4cHggMThweCAtOHB4IHJnYmEoMCwyMCw0MCwuNTUpICFpbXBvcnRhbnQ7Cn0KaHRtbCBib2R5IC5tb2RhbCAuaHAtdXMsIGh0bWwgYm9keSAjbW9kYWxfb3ZlcmxheSAuaHAtdXMgewogIGJhY2tncm91bmQ6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoMjU1LDI1NSwyNTUsLjc1KSwgcmdiYSgyMDAsMjI1LDI1MCwuNTUpKSAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCByZ2JhKDQwLDExMCwyMDAsLjMwKSAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMXB4IDJweCAjZmZmLCAwIDZweCAxNHB4IC04cHggcmdiYSgxMCw2MCwxMzAsLjM1KSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAuaHAtdXMgLmhwLXVzLXRha2UgeyBkaXNwbGF5OiBub25lICFpbXBvcnRhbnQ7IH0KCi8qID09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09CiAgIHYyNO+8muaVtOmhtSA9IOS4gOaVtOWdl+Wkp+WNoeeJh++8iOaXoOWIhuWJsuOAgeaXoOepuueZveOAgeS4jemUmeS9je+8ie+8m+S4iumdouWFqOmDqOWPoOWKoOiDtuWbiiAvIOWwj+WNoeeJhwogICA9PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PSAqLwpodG1sIGJvZHkgI21haW5jb250ZW50IHsKICBiYWNrZ3JvdW5kOiB2YXIoLS1iaWctYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWJpZy1lZGdlKSAhaW1wb3J0YW50OyBib3gtc2hhZG93OiB2YXIoLS1iaWctc2hhZG93KSAhaW1wb3J0YW50OwogIGJvcmRlci1yYWRpdXM6IDI0cHggIWltcG9ydGFudDsgYm94LXNpemluZzogYm9yZGVyLWJveCAhaW1wb3J0YW50OyBwYWRkaW5nOiAxOHB4IDI2cHggMjhweCAhaW1wb3J0YW50OyBtYXJnaW46IDhweCA2cHggMThweCAhaW1wb3J0YW50OwogIHdpZHRoOiBhdXRvICFpbXBvcnRhbnQ7IG1heC13aWR0aDogbm9uZSAhaW1wb3J0YW50Owp9Ci8qIOmHjOmdouWOn+adpeeahOS4gOWxguWxguWkp+WNoeeJh+WFqOmDqOaLjeW5s++8jOWPmOaIkOi/meWdl+Wkp+WNoeeJh+S4iueahOWGheWuuSAqLwpodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktc2VjdGlvbiwgaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXNlY3Rpb24gLmNiaS1zZWN0aW9uLApodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktbWFwID4gaDIsIGh0bWwgYm9keSAjbWFpbmNvbnRlbnQgPiBoMiwgaHRtbCBib2R5ICNtYWluY29udGVudCBoMiwKaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLW1hcC1kZXNjciwgaHRtbCBib2R5ICNtYWluY29udGVudCAjc3RhdHVzX2JhciwKaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXNlY3Rpb24tbm9kZSwgaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXRhYmNvbnRhaW5lciwgaHRtbCBib2R5ICNtYWluY29udGVudCBmaWVsZHNldCwgaHRtbCBib2R5ICNtYWluY29udGVudCAuaHAtdXMgewogIGJhY2tncm91bmQ6IHRyYW5zcGFyZW50ICFpbXBvcnRhbnQ7IGJhY2tncm91bmQtaW1hZ2U6IG5vbmUgIWltcG9ydGFudDsgYm9yZGVyOiAwICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMCAhaW1wb3J0YW50OwogIC13ZWJraXQtYmFja2Ryb3AtZmlsdGVyOiBub25lICFpbXBvcnRhbnQ7IGJhY2tkcm9wLWZpbHRlcjogbm9uZSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgLmNiaS1zZWN0aW9uIHsgcGFkZGluZzogNnB4IDAgIWltcG9ydGFudDsgbWFyZ2luOiAwIDAgOHB4ICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXNlY3Rpb24gLmNiaS1zZWN0aW9uIHsgcGFkZGluZzogNHB4IDAgIWltcG9ydGFudDsgbWFyZ2luOiA0cHggMCAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgaDIgeyBwYWRkaW5nOiA0cHggMCAycHggIWltcG9ydGFudDsgbWFyZ2luOiAwICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLW1hcC1kZXNjciB7IHBhZGRpbmc6IDAgMCAxMHB4ICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgI3N0YXR1c19iYXIgeyBwYWRkaW5nOiA2cHggMCAhaW1wb3J0YW50OyBtYXJnaW46IDAgMCA2cHggIWltcG9ydGFudDsgfQpodG1sIGJvZHkgI21haW5jb250ZW50IC5ocC11cyB7IHBhZGRpbmc6IDRweCAwICFpbXBvcnRhbnQ7IG1hcmdpbjogNnB4IDAgIWltcG9ydGFudDsgfQovKiDljrvmjonmiYDmnInliIblibLnur8gKi8KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXZhbHVlLCBodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktc2VjdGlvbi10YWJsZS10aXRsZXMsIGh0bWwgYm9keSAjbWFpbmNvbnRlbnQgLmNiaS1zZWN0aW9uLXRhYmxlLXRpdGxlcyAudGgsIGh0bWwgYm9keSAjbWFpbmNvbnRlbnQgLmNiaS1zZWN0aW9uLXRhYmxlIC50aCwKaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXNlY3Rpb24tdGFibGU6bm90KC5ocC1udGFibGUpIC50ZCwgaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXNlY3Rpb24tdGFibGU6bm90KC5ocC1udGFibGUpIC50ciwgaHRtbCBib2R5ICNtYWluY29udGVudCBociB7CiAgYm9yZGVyLXRvcDogMCAhaW1wb3J0YW50OyBib3JkZXItYm90dG9tOiAwICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IG5vbmUgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktdmFsdWUgeyBwYWRkaW5nOiA4cHggMCAhaW1wb3J0YW50OyB9Ci8qIOmhtemdoumhtumDqOmhteWktOWNoeeJh+S/neaMgeeLrOeri++8iOmhtuagj++8iSAqLwoKLyogPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0KICAgdjI177yI5oyJ55CG5oOz5Zu+5L6L77yJ77yaCiAgIMK3IOWGsOW3neiTnSA9IOa3oeiTneejqOegguWkp+WNoeeJhyArIOa3seiJsuaWh+Wtl++8iOS4jeWGjeaYr+a3seiTneW6le+8ie+8m+aegeWFiemdkiA9IOa3seelluavjee7vyArIOmdkuiJsuWFieaZlQogICDCtyDnirbmgIHog7blm4rlj6rljIXkvY/jgIxIb21lUHJveHkgKGhpZGRpZnktY29yZSB24oCmKSDov5DooYzkuK0g4pml44CN77yM5b2T5YmN6IqC54K55pS+5Zyo6IO25ZuK5LiL6Z2i5LiA6KGM5pmu6YCa5paH5a2XCiAgIMK3IOWIhuWMuuagh+etviA9IOS4gOe7hOWIhuauteiDtuWbiu+8iOi3r+eUseiuvue9riB8IOS4u+iKgueCuei0n+i9veWdh+ihoe+8ie+8jOmAieS4remhueWPkeWFiQogICDCtyDorqLpmIXnu4TlsI/ljaHniYcgPSAzRCDljprnjrvnkoPlnZfvvJvlhajpg6jliqDlhaUgPSDpnZLoibLvvIzlhajpg6jnp7vpmaQgPSDnjrvnkoPvvIzmuIXnqbrlt7LpgIkgPSDpspHnuqIKICAgPT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT09PT0gKi8KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gewogIC0tcGFnZS1iZzogbGluZWFyLWdyYWRpZW50KDE2MGRlZywgI0U0RUZGQSAwJSwgI0QzRTZGNiA1NSUsICNFNkYwRkEgMTAwJSk7CiAgLS1iaWctYmc6IHJhZGlhbC1ncmFkaWVudCgxMjAlIDkwJSBhdCA2JSAwJSwgcmdiYSgyNTUsMjU1LDI1NSwuNzApLCByZ2JhKDI1NSwyNTUsMjU1LDApIDU1JSksIGxpbmVhci1ncmFkaWVudCgxNjVkZWcsICNDRkU2RjggMCUsICNCOURBRjQgNDAlLCAjQzhFMkY3IDcwJSwgI0FERDJGMSAxMDAlKTsKICAtLWJpZy1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45NSk7CiAgLS1iaWctc2hhZG93OiBpbnNldCAwIDAgMCAzcHggcmdiYSgyNTUsMjU1LDI1NSwuODApLCBpbnNldCAwIDAgMCA0cHggcmdiYSgxMTAsMTcwLDIyNSwuNDUpLCBpbnNldCAwIDEwcHggMTZweCAtOHB4ICNmZmYsIDAgMTRweCAzMHB4IC0xMnB4IHJnYmEoMzAsODAsMTQwLC40MCk7CiAgLS1yaW5nLWdhcDogcmdiYSgyNTUsMjU1LDI1NSwuODUpOwogIC0tcmluZy1saW5lOiByZ2JhKDExMCwxNzAsMjI1LC40NSk7CiAgLS1tYWpvci1pbms6ICMwQjJBNEE7CiAgLS1tYWpvci1zdWI6ICMyQTU1ODI7CiAgLS1saW5rLWluazogIzBBNUFBNjsKICAtLW5lc3QtYmc6IHJnYmEoMjU1LDI1NSwyNTUsLjM1KTsKICAtLW5lc3QtZWRnZTogcmdiYSgyNTUsMjU1LDI1NSwuODUpOwogIC0tcm93LWxpbmU6IHJnYmEoMTAsNTAsMTAwLC4xMik7CiAgLS1zbWFsbC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuNzgpIDAlLCByZ2JhKDI1NSwyNTUsMjU1LC4zMCkgMTAwJSk7CiAgLS1zbWFsbC1zb2xpZDogcmdiYSgyNTUsMjU1LDI1NSwuNTUpOwogIC0tc21hbGwtc29saWQtaG92ZXI6IHJnYmEoMjU1LDI1NSwyNTUsLjcyKTsKICAtLXNtYWxsLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXNtYWxsLXNoYWRvdzogaW5zZXQgMCAycHggMXB4ICNmZmYsIGluc2V0IDAgLTNweCA2cHggcmdiYSg3MCwxMzAsMjAwLC4yOCksIDAgOHB4IDE0cHggLThweCByZ2JhKDMwLDgwLDE1MCwuNDUpOwogIC0tc21hbGwtaW5rOiAjMEIyQTRBOwogIC0tc21hbGwtc3ViOiAjMkY1QTg2OwogIC0tc2xhYi1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzhBQ0NGQiAwJSwgIzRBQTZGMCAyOCUsICMyMTgzRTQgNzIlLCAjNDhBMEYyIDEwMCUpOwogIC0tc2xhYi1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45NSk7CiAgLS1zbGFiLXNoYWRvdzogaW5zZXQgMCAycHggMXB4IHJnYmEoMjU1LDI1NSwyNTUsLjc1KSwgaW5zZXQgMCAtNHB4IDZweCByZ2JhKDE2MCwyMjAsMjU1LC42NSksIGluc2V0IDNweCAwIDJweCByZ2JhKDI1NSwyNTUsMjU1LC4zMCksIGluc2V0IC00cHggMCAzcHggcmdiYSgyMDAsMjM1LDI1NSwuNDUpLCAwIDAgMTZweCByZ2JhKDcwLDE2MCwyNTUsLjU1KSwgMCA4cHggMTZweCAtNnB4IHJnYmEoMjAsNzAsMTUwLC41MCk7CiAgLS1zZWctZ3JwLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC42MiksIHJnYmEoMjU1LDI1NSwyNTUsLjM0KSk7CiAgLS1zZWctZ3JwLWVkZ2U6IHJnYmEoMjU1LDI1NSwyNTUsLjk1KTsKICAtLXNlZy10YWItaW5rOiAjMEIyQTRBOwogIC0tc2VnLXRhYi1hY3QtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICNBNkRDRkMgMCUsICM1NUFFRjIgMTAwJSk7CiAgLS1zZWctdGFiLWFjdC1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45NSk7CiAgLS1zZWctdGFiLWFjdC1nbG93OiAwIDAgMTJweCByZ2JhKDgwLDE3MCwyNTUsLjY1KTsKICAtLWJ0bi1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyNTUsMjU1LDI1NSwuODgpLCByZ2JhKDIxNCwyMzIsMjQ4LC43MCkpOwogIC0tYnRuLWluazogIzBCMkE0QTsKICAtLWJ0bi1lZGdlOiByZ2JhKDI1NSwyNTUsMjU1LC45NSk7CiAgLS1hY3QtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsICM4RkQ4RkIgMCUsICMzRkE5RUUgMTAwJSk7CiAgLS1waWxsLWJnOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCByZ2JhKDI1NSwyNTUsMjU1LC45MikgMCUsIHJnYmEoMjIyLDIzOCwyNTAsLjg1KSAxMDAlKTsKICAtLXBpbGwtZWRnZTogcmdiYSgxMjAsMjMwLDIwMCwuOTUpOwogIC0tcGlsbC1nbG93OiAwIDAgMTRweCByZ2JhKDExMCwyMzUsMjAwLC43NSksIGluc2V0IDAgMCA4cHggcmdiYSgyNTUsMjU1LDI1NSwuOSk7CiAgLS1waWxsLWluazogIzBGM0Y2QTsKICAtLXRnLWJnOiB2YXIoLS1nbG9zcyksIGxpbmVhci1ncmFkaWVudCgxMzVkZWcsICNGRkZGRkYgMCUsICNENkU4RjggMTAwJSk7Cn0KOnJvb3Q6bm90KFtkYXRhLWhwLW1vZGU9ImJsdWUiXSkgewogIC0tc2VnLWdycC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgcmdiYSgyMCw2MCwxMjAsLjYyKSwgcmdiYSgxNCw0NCw5NiwuNTIpKTsKICAtLXNlZy1ncnAtZWRnZTogcmdiYSgxNTAsMjAwLDI0MCwuNTUpOwogIC0tc2VnLXRhYi1pbms6ICNGRkZGRkY7CiAgLS1zZWctdGFiLWFjdC1iZzogbGluZWFyLWdyYWRpZW50KDE4MGRlZywgIzZBODZGMCAwJSwgIzNBNTVEMCAxMDAlKTsKICAtLXNlZy10YWItYWN0LWVkZ2U6IHJnYmEoMjAwLDIxNSwyNTUsLjkwKTsKICAtLXNlZy10YWItYWN0LWdsb3c6IDAgMCAxNHB4IHJnYmEoMTAwLDE0MCwyNTUsLjgwKTsKICAtLXBpbGwtYmc6IGxpbmVhci1ncmFkaWVudCgxODBkZWcsIHJnYmEoNjAsMjAwLDIxNSwuNTUpIDAlLCByZ2JhKDE4LDExMCwxMjUsLjU1KSAxMDAlKTsKICAtLXBpbGwtZWRnZTogIzNFRTZGMDsKICAtLXBpbGwtZ2xvdzogMCAwIDE2cHggcmdiYSg2MCwyMjUsMjQwLC43MCksIGluc2V0IDAgMCAxMnB4IHJnYmEoMTQwLDI0NSwyNTAsLjQwKTsKICAtLXBpbGwtaW5rOiAjRTZGRkZCOwp9CgovKiDmoIfpopggLyDor7TmmI4gKi8KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLW1hcCA+IGgyLCBodG1sIGJvZHkgI21haW5jb250ZW50ID4gaDIgeyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyBmb250LXNpemU6IDEuOWVtICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLW1hcC1kZXNjciB7IGNvbG9yOiB2YXIoLS1tYWpvci1zdWIpICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1tYWpvci1zdWIpICFpbXBvcnRhbnQ7IH0KCi8qIOeKtuaAge+8muWkluahhumAj+aYju+8jOWPquacieesrOS4gOihjOaYr+WPkeWFieiDtuWbiu+8m+W9k+WJjeiKgueCueWcqOS4i+mdouS4gOihjCAqLwpodG1sIGJvZHkgI21haW5jb250ZW50ICNzZXJ2aWNlX3N0YXR1cyB7CiAgZGlzcGxheTogYmxvY2sgIWltcG9ydGFudDsgd2lkdGg6IGF1dG8gIWltcG9ydGFudDsgcGFkZGluZzogMCAhaW1wb3J0YW50OyBtYXJnaW46IDRweCAwIDAgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDAgIWltcG9ydGFudDsgYm94LXNoYWRvdzogbm9uZSAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiAwICFpbXBvcnRhbnQ7CiAgY29sb3I6IHZhcigtLW1ham9yLWluaykgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6IHZhcigtLW1ham9yLWluaykgIWltcG9ydGFudDsgbGluZS1oZWlnaHQ6IDEuNSAhaW1wb3J0YW50Owp9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgI3NlcnZpY2Vfc3RhdHVzID4gZW0gewogIGRpc3BsYXk6IGlubGluZS1mbGV4ICFpbXBvcnRhbnQ7IGFsaWduLWl0ZW1zOiBjZW50ZXI7IHBhZGRpbmc6IDhweCAyMnB4ICFpbXBvcnRhbnQ7IG1hcmdpbjogMCAwIDEwcHggIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogOTk5cHggIWltcG9ydGFudDsKICBmb250LXN0eWxlOiBub3JtYWwgIWltcG9ydGFudDsgZm9udC1zaXplOiAxLjA4ZW07IGJhY2tncm91bmQ6IHZhcigtLXBpbGwtYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMnB4IHNvbGlkIHZhcigtLXBpbGwtZWRnZSkgIWltcG9ydGFudDsgYm94LXNoYWRvdzogdmFyKC0tcGlsbC1nbG93KSAhaW1wb3J0YW50OwogIC13ZWJraXQtYmFja2Ryb3AtZmlsdGVyOiBibHVyKDZweCk7IGJhY2tkcm9wLWZpbHRlcjogYmx1cig2cHgpOwp9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgI3NlcnZpY2Vfc3RhdHVzID4gZW0sIGh0bWwgYm9keSAjbWFpbmNvbnRlbnQgI3NlcnZpY2Vfc3RhdHVzID4gZW0gKiB7IGNvbG9yOiB2YXIoLS1waWxsLWluaykgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6IHZhcigtLXBpbGwtaW5rKSAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAjbWFpbmNvbnRlbnQgI3NlcnZpY2Vfc3RhdHVzID4gZW0gc3BhbltzdHlsZSo9ImNvbG9yOnJlZCJdLCBodG1sIGJvZHkgI21haW5jb250ZW50ICNzZXJ2aWNlX3N0YXR1cyA+IGVtIHNwYW5bc3R5bGUqPSJjb2xvcjpyZWQiXSAqIHsgY29sb3I6ICNGRjhBOEEgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNGRjhBOEEgIWltcG9ydGFudDsgfQo6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSBib2R5ICNtYWluY29udGVudCAjc2VydmljZV9zdGF0dXMgPiBlbSBzcGFuW3N0eWxlKj0iY29sb3I6cmVkIl0sIDpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgI21haW5jb250ZW50ICNzZXJ2aWNlX3N0YXR1cyA+IGVtIHNwYW5bc3R5bGUqPSJjb2xvcjpyZWQiXSAqIHsgY29sb3I6ICNDMDI0MjQgIWltcG9ydGFudDsgLXdlYmtpdC10ZXh0LWZpbGwtY29sb3I6ICNDMDI0MjQgIWltcG9ydGFudDsgfQpodG1sIGJvZHkgI21haW5jb250ZW50ICNzZXJ2aWNlX3N0YXR1cyA+IGVtIHN0cm9uZyB7IGZvbnQtd2VpZ2h0OiA1MDAgIWltcG9ydGFudDsgfQpodG1sIGJvZHkgI21haW5jb250ZW50ICNzZXJ2aWNlX3N0YXR1cyA+IGVtIHNwYW5bc3R5bGUqPSJjb2xvcjpncmVlbiJdIHN0cm9uZzo6YWZ0ZXIgewogIGJhY2tncm91bmQtaW1hZ2U6IHVybCgiZGF0YTppbWFnZS9zdmcreG1sLCUzQ3N2ZyB4bWxucz0naHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmcnIHZpZXdCb3g9JzAgMCAyMCAxNiclM0UlM0NwYXRoIGQ9J00xIDhoNGwyLjUtNiA0IDEyIDIuNS02SDE5JyBmaWxsPSdub25lJyBzdHJva2U9JyUyMzM4RTI3QScgc3Ryb2tlLXdpZHRoPScyLjInIHN0cm9rZS1saW5lY2FwPSdyb3VuZCcgc3Ryb2tlLWxpbmVqb2luPSdyb3VuZCcvJTNFJTNDL3N2ZyUzRSIpICFpbXBvcnRhbnQ7Cn0KaHRtbCBib2R5ICNtYWluY29udGVudCAjc2VydmljZV9zdGF0dXMgPiBiciB7IGRpc3BsYXk6IG5vbmU7IH0KaHRtbCBib2R5ICNtYWluY29udGVudCAjc2VydmljZV9zdGF0dXMgPiBzcGFuW3N0eWxlKj0iZm9udC1zaXplOjAuOWVtIl0gewogIGRpc3BsYXk6IGJsb2NrOyBwYWRkaW5nOiAwIDAgMCAxNHB4OyBmb250LXNpemU6IDFlbSAhaW1wb3J0YW50OyBmb250LXdlaWdodDogNTAwOwogIGNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7Cn0KaHRtbCBib2R5ICNtYWluY29udGVudCAjc2VydmljZV9zdGF0dXMgPiBzcGFuW3N0eWxlKj0iZm9udC1zaXplOjAuOWVtIl0gPiBzdHJvbmcgeyBmb250LXdlaWdodDogNTAwICFpbXBvcnRhbnQ7IGNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1tYWpvci1pbmspICFpbXBvcnRhbnQ7IH0KCi8qIOWIhuWMuuagh+etvu+8muWIhuauteiDtuWbiue7hO+8iOmhtemdouWvvOiIqiB1bC50YWJzIOS7jeaYr+eLrOeri+eZveiJsuiDtuWbiu+8iSAqLwpodG1sIGJvZHkgLmNiaS10YWJtZW51IHsKICBkaXNwbGF5OiBpbmxpbmUtZmxleCAhaW1wb3J0YW50OyB3aWR0aDogZml0LWNvbnRlbnQgIWltcG9ydGFudDsgZ2FwOiAycHggIWltcG9ydGFudDsgcGFkZGluZzogNHB4ICFpbXBvcnRhbnQ7IG1hcmdpbjogNnB4IDAgMTRweCAhaW1wb3J0YW50OwogIGJhY2tncm91bmQ6IHZhcigtLXNlZy1ncnAtYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLXNlZy1ncnAtZWRnZSkgIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogMTJweCAhaW1wb3J0YW50OwogIGJveC1zaGFkb3c6IGluc2V0IDAgMXB4IDFweCByZ2JhKDI1NSwyNTUsMjU1LC4zNSksIGluc2V0IDAgLTJweCA1cHggcmdiYSgwLDAsMCwuMTYpLCAwIDZweCAxNHB4IC04cHggcmdiYSgwLDMwLDYwLC40NSkgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktdGFibWVudSA+IGxpID4gYSB7CiAgcGFkZGluZzogN3B4IDE4cHggIWltcG9ydGFudDsgYm9yZGVyLXJhZGl1czogOXB4ICFpbXBvcnRhbnQ7IGZvbnQtd2VpZ2h0OiA2MDAgIWltcG9ydGFudDsKICBjb2xvcjogdmFyKC0tc2VnLXRhYi1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1zZWctdGFiLWluaykgIWltcG9ydGFudDsKICBiYWNrZ3JvdW5kOiB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3JkZXI6IDFweCBzb2xpZCB0cmFuc3BhcmVudCAhaW1wb3J0YW50OyBib3gtc2hhZG93OiBub25lICFpbXBvcnRhbnQ7Cn0KaHRtbCBib2R5ICNtYWluY29udGVudCAuY2JpLXRhYm1lbnUgPiBsaTpob3ZlciA+IGEgeyBiYWNrZ3JvdW5kOiByZ2JhKDI1NSwyNTUsMjU1LC4xNCkgIWltcG9ydGFudDsgfQpodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktdGFibWVudSA+IGxpLmNiaS10YWIgPiBhLCBodG1sIGJvZHkgI21haW5jb250ZW50IC5jYmktdGFibWVudSA+IGxpLmFjdGl2ZSA+IGEgewogIGNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjZmZmICFpbXBvcnRhbnQ7IGJhY2tncm91bmQ6IHZhcigtLXNlZy10YWItYWN0LWJnKSAhaW1wb3J0YW50OwogIGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLXNlZy10YWItYWN0LWVkZ2UpICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IHZhcigtLXNlZy10YWItYWN0LWdsb3cpLCBpbnNldCAwIDJweCAycHggcmdiYSgyNTUsMjU1LDI1NSwuNDUpLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMCwyMCw5MCwuMzApICFpbXBvcnRhbnQ7Cn0KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gYm9keSAjbWFpbmNvbnRlbnQgLmNiaS10YWJtZW51ID4gbGkuY2JpLXRhYiA+IGEsIDpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgI21haW5jb250ZW50IC5jYmktdGFibWVudSA+IGxpLmFjdGl2ZSA+IGEgeyBjb2xvcjogIzBCMkE0QSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBCMkE0QSAhaW1wb3J0YW50OyB9CgovKiDorqLpmIXnu4TlsI/ljaHniYfvvJozRCDljprnjrvnkoPlnZcgKi8KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtZ3JvdXBzIHsgZ3JpZC10ZW1wbGF0ZS1jb2x1bW5zOiByZXBlYXQoYXV0by1maWxsLCBtaW5tYXgoMjAwcHgsIDFmcikpICFpbXBvcnRhbnQ7IGdhcDogMTRweCAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAuaHAtdXMgLmhwLXVzLWdyb3VwIHsKICBib3JkZXItcmFkaXVzOiAxMHB4ICFpbXBvcnRhbnQ7IHBhZGRpbmc6IDEycHggMTZweCAxM3B4ICFpbXBvcnRhbnQ7IGJvcmRlcjogMnB4IHNvbGlkIHZhcigtLXNtYWxsLWVkZ2UpICFpbXBvcnRhbnQ7CiAgYmFja2dyb3VuZDogdmFyKC0tc21hbGwtYmcpICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IHZhcigtLXNtYWxsLXNoYWRvdyksIGluc2V0IDAgMXB4IDAgcmdiYSgyNTUsMjU1LDI1NSwuNikgIWltcG9ydGFudDsKfQpodG1sIGJvZHkgLmhwLXVzIC5ocC11cy1ncm91cC5vbiB7IGJhY2tncm91bmQ6IHZhcigtLXNsYWItYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMnB4IHNvbGlkIHZhcigtLXNsYWItZWRnZSkgIWltcG9ydGFudDsgYm94LXNoYWRvdzogdmFyKC0tc2xhYi1zaGFkb3cpICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtZ3JvdXAtbmFtZSB7IGZvbnQtc2l6ZTogMS4xMmVtOyBmb250LXdlaWdodDogNjAwICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtZ3JvdXAub24gLmhwLXVzLWdyb3VwLW5hbWUsIGh0bWwgYm9keSAuaHAtdXMgLmhwLXVzLWdyb3VwLm9uIC5ocC11cy1ncm91cC1zdWIgeyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyB0ZXh0LXNoYWRvdzogMCAxcHggMnB4IHJnYmEoMCw0MCw5MCwuMzUpICFpbXBvcnRhbnQ7IH0KCi8qIOWFqOmDqOWKoOWFpSAvIOWFqOmDqOenu+mZpCAvIOa4heepuuW3sumAiSAqLwpodG1sIGJvZHkgLmhwLXVzIC5ocC11cy10b29sYmFyIHsgZ2FwOiAxMHB4ICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtYnRuIHsgcGFkZGluZzogOHB4IDE4cHggIWltcG9ydGFudDsgZm9udC1zaXplOiAxZW0gIWltcG9ydGFudDsgbGluZS1oZWlnaHQ6IDEuMyAhaW1wb3J0YW50OyBib3JkZXItcmFkaXVzOiA4cHggIWltcG9ydGFudDsgbWluLWhlaWdodDogMCAhaW1wb3J0YW50OyBoZWlnaHQ6IGF1dG8gIWltcG9ydGFudDsgfQpodG1sIGJvZHkgLmhwLXVzIC5ocC11cy1idG4uY2JpLWJ1dHRvbi1hY3Rpb24geyBjb2xvcjogI2ZmZiAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogI2ZmZiAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjNUZFMEZBIDAlLCAjMTZBRUUwIDEwMCUpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHJnYmEoMjAwLDI1MCwyNTUsLjkpICFpbXBvcnRhbnQ7IGJveC1zaGFkb3c6IDAgMCAxMnB4IHJnYmEoNTAsMjAwLDI0MCwuNTUpLCBpbnNldCAwIDJweCAycHggcmdiYSgyNTUsMjU1LDI1NSwuNTUpLCBpbnNldCAwIC0zcHggNXB4IHJnYmEoMCw2MCwxMTAsLjI1KSAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAuaHAtdXMgLmhwLXVzLWJ0bjpub3QoLmNiaS1idXR0b24tYWN0aW9uKTpub3QoLmNiaS1idXR0b24tbmVnYXRpdmUpIHsgY29sb3I6IHZhcigtLWJ0bi1pbmspICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiB2YXIoLS1idG4taW5rKSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiB2YXIoLS1idG4tYmcpICFpbXBvcnRhbnQ7IGJvcmRlcjogMXB4IHNvbGlkIHZhcigtLWJ0bi1lZGdlKSAhaW1wb3J0YW50OyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgLmhwLXVzIC5ocC11cy1idG4uY2JpLWJ1dHRvbi1hY3Rpb24geyBjb2xvcjogIzBCMkE0QSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogIzBCMkE0QSAhaW1wb3J0YW50OyBiYWNrZ3JvdW5kOiBsaW5lYXItZ3JhZGllbnQoMTgwZGVnLCAjQjhFOUZEIDAlLCAjNkNDNkY1IDEwMCUpICFpbXBvcnRhbnQ7IH0KaHRtbCBib2R5IC5ocC11cyAuaHAtdXMtc2VhcmNoLCBodG1sIGJvZHkgLmhwLXVzIC5ocC11cy1maWx0ZXIgeyBwYWRkaW5nOiA3cHggMTRweCAhaW1wb3J0YW50OyBoZWlnaHQ6IGF1dG8gIWltcG9ydGFudDsgfQoKLyog5Yaw5bed6JOd77ya5rWF6Imy5bqV5LiK55qE5byA5YWz6IO25ZuK44CB6aG16Z2i5a+86Iiq5LiO5Y2h54mH6YeM55qE55m95a2X57uf5LiA5pS55rex6ImyICovCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgI2hwLW1vZGUtdG9nZ2xlIC5sYiB7IGNvbG9yOiAjMEIyQTRBICFpbXBvcnRhbnQ7IC13ZWJraXQtdGV4dC1maWxsLWNvbG9yOiAjMEIyQTRBICFpbXBvcnRhbnQ7IH0KOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gYm9keSAjbWFpbmNvbnRlbnQgLmNiaS12YWx1ZS10aXRsZSwgOnJvb3RbZGF0YS1ocC1tb2RlPSJibHVlIl0gYm9keSAjbWFpbmNvbnRlbnQgbGFiZWwsCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgI21haW5jb250ZW50IC5jYmktc2VjdGlvbiA+IGgzLCA6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSBib2R5ICNtYWluY29udGVudCBsZWdlbmQsCjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgI21haW5jb250ZW50IC5ocC11cy1wYW5lIGg0LCA6cm9vdFtkYXRhLWhwLW1vZGU9ImJsdWUiXSBib2R5ICNtYWluY29udGVudCAuaHAtdXMtc3RhdHMgeyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyAtd2Via2l0LXRleHQtZmlsbC1jb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyB9Cmh0bWwgYm9keSAuaHAtdXMgLmhwLXVzLXN0YXRzIHsgYmFja2dyb3VuZDogdmFyKC0tbmVzdC1iZykgIWltcG9ydGFudDsgYm9yZGVyOiAxcHggc29saWQgdmFyKC0tbmVzdC1lZGdlKSAhaW1wb3J0YW50OyBjb2xvcjogdmFyKC0tbWFqb3ItaW5rKSAhaW1wb3J0YW50OyB9Cjpyb290W2RhdGEtaHAtbW9kZT0iYmx1ZSJdIGJvZHkgLmhwLXVzIC5ocC11cy1zdGF0cyB7IGJhY2tncm91bmQ6IHJnYmEoMjU1LDI1NSwyNTUsLjU1KSAhaW1wb3J0YW50OyB9CmA7CgovKiA9PT09PSDoi7Hmlocg4oaSIOS4reaWh++8iOaVtOWPpeWujOWFqOWMuemFjeaJjeabv+aNou+8iSA9PT09PSAqLwpjb25zdCBIUF9JMThOID0gewoJJ1RoZSBtb2Rlcm4gSW1tb3J0YWxXcnQgcHJveHkgcGxhdGZvcm0gZm9yIEFSTTY0L0FNRDY0LiBQb3dlcmVkIGJ5IEhpZGRpZnktQ29yZSc6ICfkuLogQVJNNjQvQU1ENjQg6K6+6K6h55qE546w5LujIEltbW9ydGFsV3J0IOS7o+eQhuW5s+WPsO+8jFBvd2VyZWQgYnkgSGlkZGlmeS1Db3JlJywKCSdIb21lUHJveHknOiAnSG9tZVByb3h5IOS7o+eQhicsICdFZGl0IG5vZGVzJzogJ+iKgueCueiuvue9ricsICdOb2Rlcyc6ICfoioLngrknLCAnTm9kZSc6ICfoioLngrknLAoJJ0NsaWVudCBzZXR0aW5ncyc6ICflrqLmiLfnq6/orr7nva4nLCAnTm9kZSBzZXR0aW5ncyc6ICfoioLngrnorr7nva4nLCAnU2VydmVyIHNldHRpbmdzJzogJ+acjeWKoeWZqOiuvue9ricsICdTZXJ2aWNlIHN0YXR1cyc6ICfmnI3liqHnirbmgIEnLAoJJ1JvdXRpbmcgU2V0dGluZ3MnOiAn6Lev55Sx6K6+572uJywgJ0ROUyBTZXR0aW5ncyc6ICdETlMg6K6+572uJywgJ1JvdXRpbmcgUnVsZXMnOiAn5YiG5rWB6KeE5YiZJywgJ0Rhc2hib2FyZCc6ICfku6rooajnm5gnLAoJJ0FjY2VzcyBDb250cm9sJzogJ+iuv+mXruaOp+WIticsICdUYWlsc2NhbGUnOiAnVGFpbHNjYWxlIOe7hOe9kScsICdTdWJzY3JpcHRpb25zJzogJ+iuoumYhScsICdJbnRlcmZhY2UgQ29udHJvbCc6ICfmjqXlj6PmjqfliLYnLAoJJ0xBTiBJUCBQb2xpY3knOiAn5bGA5Z+f572RIElQIOetlueVpScsICdXQU4gSVAgUG9saWN5JzogJ+W5v+Wfn+e9kSBJUCDnrZbnlaUnLCAnUHJveHkgRG9tYWluIExpc3QnOiAn5Luj55CG5Z+f5ZCN5YiX6KGoJywgJ0RpcmVjdCBEb21haW4gTGlzdCc6ICfnm7Tov57ln5/lkI3liJfooagnLAoJJ01haW4gbm9kZSc6ICfkuLvoioLngrknLCAnRGlzYWJsZSc6ICflhbPpl60nLCAnVVJMVGVzdCc6ICfoh6rliqjmtYvpgJ8nLCAnVGVzdCBpbnRlcnZhbCc6ICfmtYvpgJ/pl7TpmpQnLCAnVGVzdCB0b2xlcmFuY2UnOiAn5rWL6YCf5a655beuJywKCSdETlMgc2VydmVyJzogJ0ROUyDmnI3liqHlmagnLCAnQ2hpbmEgRE5TIHNlcnZlcic6ICflm73lhoUgRE5TIOacjeWKoeWZqCcsICdETlMgc2VydmVyIChmYWxsYmFjayknOiAnRE5TIOacjeWKoeWZqO+8iOWkh+eUqO+8iScsCgknQ2hpbmEgRE5TIHNlcnZlciAoZmFsbGJhY2spJzogJ+WbveWGhSBETlMg5pyN5Yqh5Zmo77yI5aSH55So77yJJywgJ0ROUyBmYWxsYmFjayBzdHJhdGVneSc6ICdETlMg5aSH55So562W55WlJywgJ0ROUyBmYWxsYmFjayB0aW1lb3V0JzogJ0ROUyDlpIfnlKjotoXml7YnLAoJJ1JvdXRpbmcgbW9kZSc6ICfot6/nlLHmqKHlvI8nLCAnQnlwYXNzIG1haW5sYW5kIENoaW5hJzogJ+e7lei/h+S4reWbveWkp+mZhicsICdHbG9iYWwnOiAn5YWo5bGAJywgJ1JvdXRpbmcgcG9ydHMnOiAn6Lev55Sx56uv5Y+jJywKCSdBbGwgcG9ydHMnOiAn5omA5pyJ56uv5Y+jJywgJ1Byb3h5IG1vZGUnOiAn5Luj55CG5qih5byPJywgJ1RDUC9JUCBzdGFjayc6ICdUQ1AvSVAg5Y2P6K6u5qCIJywgJ0J5cGFzcyBDaGluYSB0cmFmZmljJzogJ+e7lei/h+S4reWbvea1gemHjycsCgknUmVqZWN0IFFVSUMgdG8gbm9uLUNoaW5hJzogJ+aLkue7nemdnuS4reWbvSBRVUlDJywgJ0lQdjYgc3VwcG9ydCc6ICdJUHY2IOaUr+aMgScsICdSb3V0aW5nIHJ1bGUnOiAn5YiG5rWB6KeE5YiZJywgJ0FkZCBhIHJvdXRpbmcgcnVsZSc6ICfmt7vliqDliIbmtYHop4TliJknLAoJJ0VuYWJsZSc6ICflkK/nlKgnLCAnU2VydmljZSc6ICfmnI3liqEnLCAnU2VydmljZSBuYW1lJzogJ+acjeWKoeWQjeensCcsICdDdXN0b20nOiAn6Ieq5a6a5LmJJywgJ0N1c3RvbSBydWxlIHR5cGUnOiAn6Ieq5a6a5LmJ6KeE5YiZ57G75Z6LJywKCSdEb21haW4gbGlzdCc6ICfln5/lkI3liJfooagnLCAnQ3VzdG9tIGRvbWFpbnMnOiAn6Ieq5a6a5LmJ5Z+f5ZCNJywgJ0RpcmVjdCc6ICfnm7Tov54nLCAnUmVqZWN0JzogJ+aLkue7nScsICdTYW1lIGFzIG1haW4gbm9kZSc6ICflkIzkuLvoioLngrknLAoJJ1NlcGFyYXRlIFVSTFRlc3QnOiAn54us56uL6Ieq5Yqo5rWL6YCfJywgJ0ludGVycnVwdCBleGlzdGluZyBjb25uZWN0aW9ucyc6ICfkuK3mlq3njrDmnInov57mjqUnLCAnTGlzdGVuIHBvcnQnOiAn55uR5ZCs56uv5Y+jJywgJ0FQSSBzZWNyZXQnOiAnQVBJIOWvhumSpScsCgknT3BlbiBkYXNoYm9hcmQnOiAn5omT5byA5Luq6KGo55uYJywgJ0xpc3RlbiBpbnRlcmZhY2VzJzogJ+ebkeWQrOaOpeWPoycsICdCaW5kIGludGVyZmFjZSc6ICfnu5HlrprmjqXlj6MnLCAnUHJveHkgZmlsdGVyIG1vZGUnOiAn5Luj55CG6L+H5ruk5qih5byPJywKCSdQcm94eSBsaXN0ZWQgb25seSc6ICfku4Xku6PnkIbliJfooajlhoUnLCAnUHJveHkgYWxsIGV4Y2VwdCBsaXN0ZWQnOiAn5Luj55CG6Zmk5YiX6KGo5aSW5YWo6YOoJywgJ0RpcmVjdCBJUHY0IElQLXMnOiAn55u06L+eIElQdjQg5Zyw5Z2AJywgJ0RpcmVjdCBJUHY2IElQLXMnOiAn55u06L+eIElQdjYg5Zyw5Z2AJywKCSdQcm94eSBJUHY0IElQLXMnOiAn5Luj55CGIElQdjQg5Zyw5Z2AJywgJ1Byb3h5IElQdjYgSVAtcyc6ICfku6PnkIYgSVB2NiDlnLDlnYAnLCAnRGlyZWN0IE1BQy1zJzogJ+ebtOi/niBNQUMg5Zyw5Z2AJywgJ1Byb3h5IE1BQy1zJzogJ+S7o+eQhiBNQUMg5Zyw5Z2AJywKCSdHYW1pbmcgbW9kZSBJUHY0IElQLXMnOiAn5ri45oiP5qih5byPIElQdjQg5Zyw5Z2AJywgJ0dhbWluZyBtb2RlIElQdjYgSVAtcyc6ICfmuLjmiI/mqKHlvI8gSVB2NiDlnLDlnYAnLCAnR2FtaW5nIG1vZGUgTUFDLXMnOiAn5ri45oiP5qih5byPIE1BQyDlnLDlnYAnLAoJJ0dsb2JhbCBwcm94eSBJUHY0IElQLXMnOiAn5YWo5bGA5Luj55CGIElQdjQg5Zyw5Z2AJywgJ0dsb2JhbCBwcm94eSBJUHY2IElQLXMnOiAn5YWo5bGA5Luj55CGIElQdjYg5Zyw5Z2AJywgJ0dsb2JhbCBwcm94eSBNQUMtcyc6ICflhajlsYDku6PnkIYgTUFDIOWcsOWdgCcsCgknRW5hYmxlIFRhaWxzY2FsZSc6ICflkK/nlKggVGFpbHNjYWxlJywgJ0F1dGhlbnRpY2F0aW9uIGtleSc6ICforqTor4Hlr4bpkqUnLCAnTG9naW4gc3RhdHVzJzogJ+eZu+W9leeKtuaAgScsICdDb250cm9sIHNlcnZlcic6ICfmjqfliLbmnI3liqHlmagnLAoJJ0hvc3RuYW1lJzogJ+S4u+acuuWQjScsICdBY2NlcHQgcm91dGVzJzogJ+aOpeWPl+i3r+eUsScsICdFeGl0IG5vZGUnOiAn5Ye65Y+j6IqC54K5JywgJ0FkdmVydGlzZWQgcm91dGVzJzogJ+mAmuWRiui3r+eUsScsICdBZHZlcnRpc2UgYXMgZXhpdCBub2RlJzogJ+mAmuWRiuS4uuWHuuWPo+iKgueCuScsCgknQWxsb3cgTEFOIGFjY2VzcyB3aXRoIGV4aXQgbm9kZSc6ICflh7rlj6PoioLngrnml7blhYHorrjorr/pl67lsYDln5/nvZEnLAoJJ0FwcGx5JzogJ+W6lOeUqCcsICdBcHBsaWVkJzogJ+W3suW6lOeUqCcsICdMYWJlbCc6ICflkI3np7AnLCAnVHlwZSc6ICfnsbvlnosnLCAnQWRkcmVzcyc6ICflnLDlnYAnLCAnUG9ydCc6ICfnq6/lj6MnLCAnVXNlcm5hbWUnOiAn55So5oi35ZCNJywgJ1Bhc3N3b3JkJzogJ+WvhueggScsCgknQWRkIGEgbm9kZSc6ICfmt7vliqDoioLngrknLCAnSW1wb3J0IHNoYXJlIGxpbmtzJzogJ+WvvOWFpeWIhuS6q+mTvuaOpScsICdJbXBvcnQnOiAn5a+85YWlJywgJ0NhbmNlbCc6ICflj5bmtognLCAnU2F2ZSc6ICfkv53lrZgnLCAnU2F2ZSAmIEFwcGx5JzogJ+S/neWtmOW5tuW6lOeUqCcsCgknUmVzZXQnOiAn6YeN572uJywgJ0FkZCc6ICfmt7vliqAnLCAnRGVsZXRlJzogJ+WIoOmZpCcsICdFZGl0JzogJ+e8lui+kScsICdEaXNtaXNzJzogJ+WFs+mXrScsICdDbG9zZSc6ICflhbPpl60nLAoJJ0RhaWx5IEdlb0lQIHJlZnJlc2ggdGltZS4gU3Vic2NyaXB0aW9uIHVwZGF0ZXMgYXJlIGNvbmZpZ3VyZWQgaW5kZXBlbmRlbnRseSBmb3IgZWFjaCBVUkwgYmVsb3cuJzogJ+avj+aXpSBHZW9JUCDliLfmlrDml7bpl7TjgILorqLpmIXmm7TmlrDlnKjkuIvmlrnmjInmr4/kuKrorqLpmIXlnLDlnYDliIbliKvorr7nva7jgIInLCAnQXV0byB1cGRhdGUnOiAn6Ieq5Yqo5pu05pawJywgJ0dlb2RhdGEgdXBkYXRlIHRpbWUnOiAn5Zyw55CG5pWw5o2u5pu05paw5pe26Ze0JywgJ1VwZGF0ZSB2aWEgcHJveHknOiAn6YCa6L+H5Luj55CG5pu05pawJywgJ1N1YnNjcmlwdGlvbiBVUkwtcyc6ICforqLpmIXlnLDlnYAnLAoJJ0ZpbHRlciBub2Rlcyc6ICfov4fmu6ToioLngrknLCAnQmxhY2tsaXN0IG1vZGUnOiAn6buR5ZCN5Y2V5qih5byPJywgJ1doaXRlbGlzdCBtb2RlJzogJ+eZveWQjeWNleaooeW8jycsICdGaWx0ZXIga2V5d29yZHMnOiAn6L+H5ruk5YWz6ZSu6K+NJywKCSdVc2VyLUFnZW50JzogJ+eUqOaIt+S7o+eQhihVQSknLCAnQWxsb3cgaW5zZWN1cmUnOiAn5YWB6K645LiN5a6J5YWo6L+e5o6lJywgJ0RlZmF1bHQgcGFja2V0IGVuY29kaW5nJzogJ+m7mOiupOWMhee8lueggScsCgknU2F2ZSBzdWJzY3JpcHRpb25zIHNldHRpbmdzJzogJ+S/neWtmOiuoumYheiuvue9ricsICdTYXZlIGN1cnJlbnQgc2V0dGluZ3MnOiAn5L+d5a2Y5b2T5YmN6K6+572uJywgJ1VwZGF0ZSBub2RlcyBmcm9tIHN1YnNjcmlwdGlvbnMnOiAn5LuO6K6i6ZiF5pu05paw6IqC54K5JywKCSdSZW1vdmUgYWxsIG5vZGVzIGZyb20gc3Vic2NyaXB0aW9ucyc6ICfnp7vpmaTmiYDmnInorqLpmIXoioLngrknLCAnTm8gc3Vic2NyaXB0aW9uIGF2YWlsYWJsZSc6ICfmsqHmnInlj6/nlKjorqLpmIUnLCAnTm8gc3Vic2NyaXB0aW9uIG5vZGUnOiAn5rKh5pyJ6K6i6ZiF6IqC54K5JywKCSdUcmFuc3BvcnQnOiAn5Lyg6L6T5pa55byPJywgJ1RMUyc6ICdUTFMg5Yqg5a+GJywgJ1RMUyBTTkknOiAnVExTIFNOSScsICdUTFMgQUxQTic6ICdUTFMgQUxQTicsICdNdWx0aXBsZXgnOiAn5aSa6Lev5aSN55SoJywgJ1BhdGgnOiAn6Lev5b6EJywgJ0hvc3QnOiAn5Li75py6JywKCSdOb25lJzogJ+aXoCcsICdub25lJzogJ+aXoCcsICdkZWZhdWx0JzogJ+m7mOiupCcsICdEZWZhdWx0JzogJ+m7mOiupCcsICdhdXRvJzogJ+iHquWKqCcsICdDb2xsZWN0aW5nIGRhdGEuLi4nOiAn5q2j5Zyo5pS26ZuG5pWw5o2u4oCm4oCmJywKCSdSVU5OSU5HJzogJ+i/kOihjOS4rScsICdOT1QgUlVOTklORyc6ICfmnKrov5DooYwnLCAnQ3VycmVudCBub2RlJzogJ+W9k+WJjeiKgueCuScsCgknVW5zYXZlZCBDaGFuZ2VzJzogJ+acquS/neWtmOeahOabtOaUuScsICdDaGFuZ2VzJzogJ+abtOaUuScsICdDb25maWd1cmF0aW9uJzogJ+mFjee9ricKfTsKCmNvbnN0IEhQX1NLSVBfVEFHUyA9IHsgU0NSSVBUOiAxLCBTVFlMRTogMSwgVEVYVEFSRUE6IDEsIElOUFVUOiAxLCBDT0RFOiAxLCBQUkU6IDEgfTsKCmZ1bmN0aW9uIGhwVHJhbnNsYXRlKHJvb3QpIHsKCWlmICghcm9vdCB8fCAhZG9jdW1lbnQuY3JlYXRlVHJlZVdhbGtlcikgcmV0dXJuOwoJY29uc3Qgd2Fsa2VyID0gZG9jdW1lbnQuY3JlYXRlVHJlZVdhbGtlcihyb290LCBOb2RlRmlsdGVyLlNIT1dfVEVYVCwgbnVsbCk7Cgljb25zdCBub2RlcyA9IFtdOwoJd2hpbGUgKHdhbGtlci5uZXh0Tm9kZSgpKSBub2Rlcy5wdXNoKHdhbGtlci5jdXJyZW50Tm9kZSk7CgoJbm9kZXMuZm9yRWFjaCgobikgPT4gewoJCWNvbnN0IHAgPSBuLnBhcmVudE5vZGU7CgkJaWYgKCFwIHx8IEhQX1NLSVBfVEFHU1twLm5vZGVOYW1lXSkgcmV0dXJuOwoJCWNvbnN0IHJhdyA9IG4ubm9kZVZhbHVlOwoJCWlmICghcmF3KSByZXR1cm47CgkJY29uc3QgdCA9IHJhdy50cmltKCk7CgkJaWYgKCF0IHx8ICFPYmplY3QucHJvdG90eXBlLmhhc093blByb3BlcnR5LmNhbGwoSFBfSTE4TiwgdCkpIHJldHVybjsKCQluLm5vZGVWYWx1ZSA9IHJhdy5yZXBsYWNlKHQsIEhQX0kxOE5bdF0pOwoJfSk7CgoJcm9vdC5xdWVyeVNlbGVjdG9yQWxsKCdpbnB1dFt0eXBlPWJ1dHRvbl0sIGlucHV0W3R5cGU9c3VibWl0XScpLmZvckVhY2goKGIpID0+IHsKCQljb25zdCB2ID0gKGIudmFsdWUgfHwgJycpLnRyaW0oKTsKCQlpZiAoT2JqZWN0LnByb3RvdHlwZS5oYXNPd25Qcm9wZXJ0eS5jYWxsKEhQX0kxOE4sIHYpKSBiLnZhbHVlID0gSFBfSTE4Tlt2XTsKCX0pOwp9CgpmdW5jdGlvbiBocEF1dG9Hcm93KHJvb3QpIHsKCXJvb3QgPSByb290IHx8IGRvY3VtZW50OwoJY29uc3QgdGFyZ2V0cyA9IFtdOwoJaWYgKHJvb3Qubm9kZVR5cGUgPT09IDEgJiYgcm9vdC5tYXRjaGVzICYmIHJvb3QubWF0Y2hlcygndGV4dGFyZWEnKSkgdGFyZ2V0cy5wdXNoKHJvb3QpOwoJaWYgKHJvb3QucXVlcnlTZWxlY3RvckFsbCkgcm9vdC5xdWVyeVNlbGVjdG9yQWxsKCd0ZXh0YXJlYScpLmZvckVhY2goKHRhKSA9PiB0YXJnZXRzLnB1c2godGEpKTsKCXRhcmdldHMuZm9yRWFjaCgodGEpID0+IHsKCQl0YS5zdHlsZS5oZWlnaHQgPSAnYXV0byc7CgkJdGEuc3R5bGUuaGVpZ2h0ID0gKHRhLnNjcm9sbEhlaWdodCArIDQpICsgJ3B4JzsKCQlpZiAoIXRhLmRhdGFzZXQuaHBHcm93KSB7CgkJCXRhLmRhdGFzZXQuaHBHcm93ID0gJzEnOwoJCQl0YS5hZGRFdmVudExpc3RlbmVyKCdpbnB1dCcsICgpID0+IHsgdGEuc3R5bGUuaGVpZ2h0ID0gJ2F1dG8nOyB0YS5zdHlsZS5oZWlnaHQgPSAodGEuc2Nyb2xsSGVpZ2h0ICsgNCkgKyAncHgnOyB9KTsKCQl9Cgl9KTsKfQoKZnVuY3Rpb24gaHBJbmplY3RDc3MoKSB7CglsZXQgc3R5bGUgPSBkb2N1bWVudC5nZXRFbGVtZW50QnlJZChIUF9USEVNRV9JRCk7CglpZiAoIXN0eWxlKSB7CgkJc3R5bGUgPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCdzdHlsZScpOwoJCXN0eWxlLmlkID0gSFBfVEhFTUVfSUQ7CgkJZG9jdW1lbnQuaGVhZC5hcHBlbmRDaGlsZChzdHlsZSk7Cgl9CglzdHlsZS50ZXh0Q29udGVudCA9IEhQX1RIRU1FX0NTUzsKfQoKZnVuY3Rpb24gaHBUaWR5U3RhdHVzKCkgewoJY29uc3QgYm94ID0gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ3NlcnZpY2Vfc3RhdHVzJyk7CglpZiAoIWJveCkgcmV0dXJuOwoJYm94LnF1ZXJ5U2VsZWN0b3JBbGwoJ3NwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0nKS5mb3JFYWNoKChzcCkgPT4gewoJCWNvbnN0IHByZXYgPSBzcC5wcmV2aW91c1NpYmxpbmcsIG5leHQgPSBzcC5uZXh0U2libGluZzsKCQlpZiAocHJldiAmJiBwcmV2Lm5vZGVUeXBlID09PSAzICYmIC9cKFxzKiQvLnRlc3QocHJldi5ub2RlVmFsdWUpKSBwcmV2Lm5vZGVWYWx1ZSA9IHByZXYubm9kZVZhbHVlLnJlcGxhY2UoL1xzKlwoXHMqJC8sICcgJyk7CgkJaWYgKG5leHQgJiYgbmV4dC5ub2RlVHlwZSA9PT0gMyAmJiAvXlxzKlwpLy50ZXN0KG5leHQubm9kZVZhbHVlKSkgbmV4dC5ub2RlVmFsdWUgPSBuZXh0Lm5vZGVWYWx1ZS5yZXBsYWNlKC9eXHMqXCkvLCAnJyk7Cgl9KTsKCWJveC5xdWVyeVNlbGVjdG9yQWxsKCdzdHJvbmcnKS5mb3JFYWNoKChzdCkgPT4gewoJCWNvbnN0IHQgPSBzdC5maXJzdENoaWxkOwoJCWlmICh0ICYmIHQubm9kZVR5cGUgPT09IDMgJiYgL1xidnZcZC8udGVzdCh0Lm5vZGVWYWx1ZSkpIHQubm9kZVZhbHVlID0gdC5ub2RlVmFsdWUucmVwbGFjZSgvXGJ2dihcZCkvZywgJ3YkMScpOwoJfSk7Cgljb25zdCBuZCA9IGJveC5xdWVyeVNlbGVjdG9yKCdzcGFuW3N0eWxlKj0iZm9udC1zaXplOjAuOWVtIl0nKTsKCWlmIChuZCAmJiAv5b2T5YmN6IqC54K5fEN1cnJlbnQgbm9kZS8udGVzdChuZC50ZXh0Q29udGVudCkgJiYgIW5kLnF1ZXJ5U2VsZWN0b3IoJ3NwYW5bc3R5bGUqPSJmb250LXdlaWdodDpib2xkIl0sIC5ocC1ub2RlbGF5JykpIHsKCQljb25zdCB4ID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVudCgnc3BhbicpOwoJCXguY2xhc3NOYW1lID0gJ2hwLW5vZGVsYXknOwoJCXguc2V0QXR0cmlidXRlKCdzdHlsZScsICdjb2xvcjojZGMyNjI2O2ZvbnQtd2VpZ2h0OmJvbGQ7bWFyZ2luLWxlZnQ6NnB4Jyk7CgkJeC50ZXh0Q29udGVudCA9ICfmtYvpgJ/mnKrpgJrov4cnOwoJCW5kLmFwcGVuZENoaWxkKHgpOwoJfQp9CgpmdW5jdGlvbiBocEltcChuLCBwcm9wLCB2YWwpIHsKCWlmIChuLnN0eWxlLmdldFByb3BlcnR5VmFsdWUocHJvcCkgIT09IHZhbCB8fCBuLnN0eWxlLmdldFByb3BlcnR5UHJpb3JpdHkocHJvcCkgIT09ICdpbXBvcnRhbnQnKSBuLnN0eWxlLnNldFByb3BlcnR5KHByb3AsIHZhbCwgJ2ltcG9ydGFudCcpOwp9CgpmdW5jdGlvbiBocEtleU9mKHR4dCkgewoJdHh0ID0gU3RyaW5nKHR4dCB8fCAnJykucmVwbGFjZSgvXHMrL2csICcnKTsKCWlmICgv5bqU55SofEFwcGx5L2kudGVzdCh0eHQpKSByZXR1cm4gJ2FwJzsKCWlmICgv57G75Z6LfFR5cGUvaS50ZXN0KHR4dCkpIHJldHVybiAndHknOwoJaWYgKC/lnLDlnYB8QWRkcmVzcy9pLnRlc3QodHh0KSkgcmV0dXJuICdhZCc7CglpZiAoL+err+WPo3xQb3J0L2kudGVzdCh0eHQpKSByZXR1cm4gJ3BvJzsKCWlmICgv5ZCN56ewfOagh+etvnxMYWJlbHxOYW1lL2kudGVzdCh0eHQpKSByZXR1cm4gJ25tJzsKCXJldHVybiAnJzsKfQoKZnVuY3Rpb24gaHBGaXhUYWJzKCkgewoJZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgndWwudGFicywgLmNiaS10YWJtZW51JykuZm9yRWFjaCgodWwpID0+IHsKCQlocEltcCh1bCwgJ2Rpc3BsYXknLCAnZmxleCcpOwoJCWhwSW1wKHVsLCAnZmxleC1kaXJlY3Rpb24nLCAncm93Jyk7CgkJaHBJbXAodWwsICdmbGV4LXdyYXAnLCAnd3JhcCcpOwoJCWhwSW1wKHVsLCAnYWxpZ24taXRlbXMnLCAnY2VudGVyJyk7CgkJaHBJbXAodWwsICdtYXgtd2lkdGgnLCAnMTAwJScpOwoJCWNvbnN0IGlzTmF2ID0gdWwuZ2V0QXR0cmlidXRlKCdkYXRhLWhwbmF2JykgPT09ICcxJzsKCQkvKiB2MjXvvJrliIbljLrmoIfnrb7vvIguY2JpLXRhYm1lbnXvvInmmK/liIbmrrXog7blm4rnu4TvvIzlpJbop4Llhajpg6jkuqTnu5kgQ1NT77yM6L+Z6YeM5Y+q566h5o6S54mIICovCgkJY29uc3Qgc2VnID0gdWwuY2xhc3NMaXN0LmNvbnRhaW5zKCdjYmktdGFibWVudScpICYmICF1bC5xdWVyeVNlbGVjdG9yKCc6c2NvcGUgPiAjaHAtbW9kZS10b2dnbGUnKTsKCQlpZiAoIWlzTmF2KSBocEltcCh1bCwgJ3dpZHRoJywgdWwucXVlcnlTZWxlY3RvcignOnNjb3BlID4gI2hwLW1vZGUtdG9nZ2xlJykgPyAnMTAwJScgOiAnZml0LWNvbnRlbnQnKTsKCQlpZiAoc2VnKSBocEltcCh1bCwgJ2Rpc3BsYXknLCAnaW5saW5lLWZsZXgnKTsKCQlpZiAodWwuZ2V0QXR0cmlidXRlKCdkYXRhLWhwdCcpICE9PSAnMScgJiYgIWlzTmF2ICYmICFzZWcpIHsKCQkJdWwuc2V0QXR0cmlidXRlKCdkYXRhLWhwdCcsICcxJyk7CgkJCWhwSW1wKHVsLCAnYmFja2dyb3VuZCcsICd0cmFuc3BhcmVudCcpOwoJCQlocEltcCh1bCwgJ2JvcmRlcicsICcwJyk7CgkJCWhwSW1wKHVsLCAnYm94LXNoYWRvdycsICdub25lJyk7CgkJCWhwSW1wKHVsLCAncGFkZGluZycsICcwJyk7CgkJCWhwSW1wKHVsLCAnZ2FwJywgJzEwcHgnKTsKCQl9CgkJQXJyYXkucHJvdG90eXBlLmZvckVhY2guY2FsbCh1bC5jaGlsZHJlbiwgKGxpKSA9PiB7CgkJCWlmIChsaS5pZCA9PT0gJ2hwLW1vZGUtdG9nZ2xlJykgcmV0dXJuOwoJCQlpZiAobGkuY2xhc3NMaXN0LmNvbnRhaW5zKCdoaWRkZW4nKSB8fCBsaS5oYXNBdHRyaWJ1dGUoJ2hpZGRlbicpKSByZXR1cm47CgkJCWlmIChsaS5zdHlsZS5kaXNwbGF5ID09PSAnbm9uZScgJiYgbGkuc3R5bGUuZ2V0UHJvcGVydHlQcmlvcml0eSgnZGlzcGxheScpICE9PSAnaW1wb3J0YW50JykgcmV0dXJuOwoJCQlocEltcChsaSwgJ2Rpc3BsYXknLCAnYmxvY2snKTsKCQkJaHBJbXAobGksICdmbG9hdCcsICdub25lJyk7CgkJCWhwSW1wKGxpLCAnd2lkdGgnLCAnYXV0bycpOwoJCQlocEltcChsaSwgJ2ZsZXgnLCAnMCAwIGF1dG8nKTsKCQkJaHBJbXAobGksICdtYXJnaW4nLCAnMCcpOwoJCQljb25zdCBhID0gbGkucXVlcnlTZWxlY3RvcignOnNjb3BlID4gYScpOwoJCQlpZiAoIWEpIHJldHVybjsKCQkJY29uc3QgYWN0ID0gbGkuY2xhc3NMaXN0LmNvbnRhaW5zKCdhY3RpdmUnKSB8fCBsaS5jbGFzc0xpc3QuY29udGFpbnMoJ3NlbGVjdGVkJykgfHwgbGkuY2xhc3NMaXN0LmNvbnRhaW5zKCdjYmktdGFiJykgfHwgYS5jbGFzc0xpc3QuY29udGFpbnMoJ2FjdGl2ZScpOwoJCQljb25zdCBrZXkgPSBhY3QgPyAnYScgOiAnaSc7CgkJCWlmIChhLmdldEF0dHJpYnV0ZSgnZGF0YS1ocHQnKSA9PT0ga2V5KSByZXR1cm47CgkJCWEuc2V0QXR0cmlidXRlKCdkYXRhLWhwdCcsIGtleSk7CgkJCWlmIChzZWcpIHsKCQkJCVsnYmFja2dyb3VuZCcsICdib3JkZXInLCAnYm94LXNoYWRvdycsICdjb2xvcicsICctd2Via2l0LXRleHQtZmlsbC1jb2xvcicsICdwYWRkaW5nJywgJ2JvcmRlci1yYWRpdXMnXS5mb3JFYWNoKChwcikgPT4geyBhLnN0eWxlLnJlbW92ZVByb3BlcnR5KHByKTsgbGkuc3R5bGUucmVtb3ZlUHJvcGVydHkocHIpOyB9KTsKCQkJCWhwSW1wKGEsICdkaXNwbGF5JywgJ2lubGluZS1ibG9jaycpOwoJCQkJaHBJbXAoYSwgJ3doaXRlLXNwYWNlJywgJ25vd3JhcCcpOwoJCQkJaHBJbXAoYSwgJ3RleHQtZGVjb3JhdGlvbicsICdub25lJyk7CgkJCQlyZXR1cm47CgkJCX0KCQkJaHBJbXAobGksICdiYWNrZ3JvdW5kJywgJ3RyYW5zcGFyZW50Jyk7CgkJCWhwSW1wKGxpLCAnYm9yZGVyJywgJzAnKTsKCQkJaHBJbXAoYSwgJ2Rpc3BsYXknLCAnaW5saW5lLWJsb2NrJyk7CgkJCWhwSW1wKGEsICdwYWRkaW5nJywgJzhweCAyMHB4Jyk7CgkJCWhwSW1wKGEsICdib3JkZXItcmFkaXVzJywgJzk5OXB4Jyk7CgkJCWhwSW1wKGEsICdmb250LXdlaWdodCcsICc2MDAnKTsKCQkJaHBJbXAoYSwgJ3doaXRlLXNwYWNlJywgJ25vd3JhcCcpOwoJCQlocEltcChhLCAndGV4dC1kZWNvcmF0aW9uJywgJ25vbmUnKTsKCQkJaHBJbXAoYSwgJ3RleHQtc2hhZG93JywgJ25vbmUnKTsKCQkJaWYgKGFjdCkgewoJCQkJaHBJbXAoYSwgJ2NvbG9yJywgJyNmZmYnKTsKCQkJCWhwSW1wKGEsICctd2Via2l0LXRleHQtZmlsbC1jb2xvcicsICcjZmZmJyk7CgkJCQlocEltcChhLCAnYmFja2dyb3VuZCcsICd2YXIoLS1hY3QtYmcpJyk7CgkJCQlocEltcChhLCAnYm9yZGVyJywgJzFweCBzb2xpZCByZ2JhKDI1NSwyNTUsMjU1LC45KScpOwoJCQkJaHBJbXAoYSwgJ2JveC1zaGFkb3cnLCAnMCAwIDE0cHggcmdiYSg0NywxNTcsMjMyLC44MCksIGluc2V0IDAgMnB4IDJweCByZ2JhKDI1NSwyNTUsMjU1LC42NSksIGluc2V0IDAgLTRweCA4cHggcmdiYSgwLDMwLDExMCwuMzUpJyk7CgkJCX0gZWxzZSB7CgkJCQlocEltcChhLCAnY29sb3InLCAnIzE0NDA2QScpOwoJCQkJaHBJbXAoYSwgJy13ZWJraXQtdGV4dC1maWxsLWNvbG9yJywgJyMxNDQwNkEnKTsKCQkJCWhwSW1wKGEsICdiYWNrZ3JvdW5kJywgJ3ZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0UxRUNGOCknKTsKCQkJCWhwSW1wKGEsICdib3JkZXInLCAnMXB4IHNvbGlkICNGRkZGRkYnKTsKCQkJCWhwSW1wKGEsICdib3gtc2hhZG93JywgJ2luc2V0IDAgMnB4IDJweCAjZmZmLCBpbnNldCAwIC0zcHggNnB4IHJnYmEoMjUsOTUsMTkwLC4xOCksIDAgNXB4IDEwcHggLTNweCByZ2JhKDgsNDAsOTAsLjQwKScpOwoJCQl9CgkJfSk7Cgl9KTsKfQoKZnVuY3Rpb24gaHBUYWdOb2RlcygpIHsKCWRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJy5jYmktc2VjdGlvbi10YWJsZScpLmZvckVhY2goKHRiKSA9PiB7CgkJY29uc3Qgcm93cyA9IEFycmF5LnByb3RvdHlwZS5zbGljZS5jYWxsKHRiLnF1ZXJ5U2VsZWN0b3JBbGwoJy5jYmktc2VjdGlvbi10YWJsZS1yb3cnKSk7CgkJaWYgKCFyb3dzLmxlbmd0aCkgcmV0dXJuOwoJCWNvbnN0IHRpdGxlUm93ID0gdGIucXVlcnlTZWxlY3RvcignLmNiaS1zZWN0aW9uLXRhYmxlLXRpdGxlcywgLnRhYmxlLXRpdGxlcywgdGhlYWQgdHInKTsKCQljb25zdCB0aHMgPSB0aXRsZVJvdyA/IEFycmF5LnByb3RvdHlwZS5zbGljZS5jYWxsKHRpdGxlUm93LmNoaWxkcmVuKSA6IFtdOwoJCWNvbnN0IGtleUZvciA9IChjLCBpLCBuKSA9PiB7CgkJCWlmIChjLmNsYXNzTGlzdC5jb250YWlucygnaHAtbm9kZS1jaGVja2JveC1jZWxsJykpIHJldHVybiAnY2hrJzsKCQkJbGV0IGsgPSBocEtleU9mKGMuZ2V0QXR0cmlidXRlKCdkYXRhLW5hbWUnKSA9PT0gJ19hcHBseScgPyAn5bqU55SoJyA6IChjLmdldEF0dHJpYnV0ZSgnZGF0YS1uYW1lJykgfHwgJycpKTsKCQkJaWYgKCFrKSBrID0gaHBLZXlPZihjLmdldEF0dHJpYnV0ZSgnZGF0YS10aXRsZScpKTsKCQkJaWYgKCFrICYmIHRocy5sZW5ndGggPT09IG4gJiYgdGhzW2ldKSBrID0gaHBLZXlPZih0aHNbaV0udGV4dENvbnRlbnQpOwoJCQlyZXR1cm4gazsKCQl9OwoJCWNvbnN0IGZpcnN0ID0gQXJyYXkucHJvdG90eXBlLnNsaWNlLmNhbGwocm93c1swXS5jaGlsZHJlbik7CgkJY29uc3Qga2V5cyA9IGZpcnN0Lm1hcCgoYywgaSkgPT4ga2V5Rm9yKGMsIGksIGZpcnN0Lmxlbmd0aCkpOwoJCWNvbnN0IGlzTm9kZSA9IGtleXMuaW5kZXhPZigndHknKSA+PSAwICYmIGtleXMuaW5kZXhPZignYWQnKSA+PSAwICYmIGtleXMuaW5kZXhPZigncG8nKSA+PSAwOwoJCWNvbnN0IGhvbGRlciA9IHJvd3NbMF0ucGFyZW50RWxlbWVudDsKCQlpZiAoIWlzTm9kZSkgewoJCQl0Yi5jbGFzc0xpc3QucmVtb3ZlKCdocC1udGFibGUnKTsKCQkJaWYgKGhvbGRlcikgaG9sZGVyLmNsYXNzTGlzdC5yZW1vdmUoJ2hwLW5vZGVzJyk7CgkJCXJldHVybjsKCQl9CgkJdGIuY2xhc3NMaXN0LmFkZCgnaHAtbnRhYmxlJyk7CgkJaG9sZGVyLmNsYXNzTGlzdC5hZGQoJ2hwLW5vZGVzJyk7CgkJaHBJbXAoaG9sZGVyLCAnZGlzcGxheScsICdncmlkJyk7CgkJaWYgKGhvbGRlciAhPT0gdGIpIGhwSW1wKHRiLCAnZGlzcGxheScsICdibG9jaycpOwoJCXRiLnF1ZXJ5U2VsZWN0b3JBbGwoJy5jYmktc2VjdGlvbi10YWJsZS10aXRsZXMsIC50YWJsZS10aXRsZXMsIHRoZWFkJykuZm9yRWFjaCgoaCkgPT4gaHBJbXAoaCwgJ2Rpc3BsYXknLCAnbm9uZScpKTsKCQlyb3dzLmZvckVhY2goKHIpID0+IHsKCQkJci5jbGFzc0xpc3QuYWRkKCdocC1uY2FyZCcpOwoJCQlpZiAoci5jbGFzc0xpc3QuY29udGFpbnMoJ2hwLWdycC1oaWRlJykpIGhwSW1wKHIsICdkaXNwbGF5JywgJ25vbmUnKTsgZWxzZSBocEltcChyLCAnZGlzcGxheScsICdncmlkJyk7CgkJCWNvbnN0IGNlbGxzID0gQXJyYXkucHJvdG90eXBlLnNsaWNlLmNhbGwoci5jaGlsZHJlbik7CgkJCWNvbnN0IHBvczcgPSBbJ2NoaycsICdubScsICdhcCcsICd0eScsICdhZCcsICdwbycsICdhY3QnXTsKCQkJY2VsbHMuZm9yRWFjaCgoYywgaSkgPT4gewoJCQkJbGV0IGsgPSAoY2VsbHMubGVuZ3RoID09PSA3KSA/IHBvczdbaV0gOiBrZXlGb3IoYywgaSwgY2VsbHMubGVuZ3RoKTsKCQkJCWlmICghayAmJiBpID09PSBjZWxscy5sZW5ndGggLSAxKSBrID0gJ2FjdCc7CgkJCQlpZiAoIWspIGsgPSAnbm0nOwoJCQkJaWYgKGMuZ2V0QXR0cmlidXRlKCdkYXRhLWhwaycpICE9PSBrKSBjLnNldEF0dHJpYnV0ZSgnZGF0YS1ocGsnLCBrKTsKCQkJfSk7CgkJCUFycmF5LnByb3RvdHlwZS5mb3JFYWNoLmNhbGwoci5xdWVyeVNlbGVjdG9yQWxsKCdidXR0b24sIC5jYmktYnV0dG9uLCBpbnB1dFt0eXBlPWJ1dHRvbl0nKSwgKGJ0KSA9PiB7CgkJCQljb25zdCB0eCA9IFN0cmluZyhidC50ZXh0Q29udGVudCB8fCBidC52YWx1ZSB8fCAnJykucmVwbGFjZSgvXHMrL2csICcnKTsKCQkJCWxldCBiayA9ICcnOwoJCQkJaWYgKC9eKOWIoOmZpHxEZWxldGV8UmVtb3ZlKSQvaS50ZXN0KHR4KSkgYmsgPSAnZGVsJzsKCQkJCWVsc2UgaWYgKC9eKOe8lui+kXxFZGl0KSQvaS50ZXN0KHR4KSkgYmsgPSAnZWRpdCc7CgkJCQllbHNlIGlmICgvXijlt7LlupTnlKh85bqU55SofEFwcGxpZWR8QXBwbHkpJC9pLnRlc3QodHgpKSBiayA9ICdhcHAnOwoJCQkJZWxzZSBpZiAoYnQuY2xhc3NMaXN0LmNvbnRhaW5zKCdkcmFnLWhhbmRsZScpIHx8IC9eW+KJoeKYsF0kLy50ZXN0KHR4KSkgYmsgPSAnZHJhZyc7CgkJCQlpZiAoYmsgJiYgYnQuZ2V0QXR0cmlidXRlKCdkYXRhLWhwYicpICE9PSBiaykgYnQuc2V0QXR0cmlidXRlKCdkYXRhLWhwYicsIGJrKTsKCQkJfSk7CgkJfSk7Cgl9KTsKfQoKZnVuY3Rpb24gaHBGaXhUZXh0KCkgewoJY29uc3Qgc2V0ID0gKG5hbWUsIHRleHQpID0+IHsKCQljb25zdCByb3cgPSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yKCcuY2JpLXZhbHVlW2RhdGEtbmFtZT0iJyArIG5hbWUgKyAnIl0nKTsKCQlpZiAoIXJvdykgcmV0dXJuOwoJCWNvbnN0IGZpZWxkID0gcm93LnF1ZXJ5U2VsZWN0b3IoJy5jYmktdmFsdWUtZmllbGQnKSB8fCByb3c7CgkJbGV0IGQgPSByb3cucXVlcnlTZWxlY3RvcignLmNiaS12YWx1ZS1kZXNjcmlwdGlvbicpOwoJCWlmICghZCkgeyBkID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVudCgnZGl2Jyk7IGQuY2xhc3NOYW1lID0gJ2NiaS12YWx1ZS1kZXNjcmlwdGlvbic7IGZpZWxkLmFwcGVuZENoaWxkKGQpOyB9CgkJaWYgKGQuZ2V0QXR0cmlidXRlKCdkYXRhLWhwdCcpICE9PSAnMScpIHsgZC50ZXh0Q29udGVudCA9IHRleHQ7IGQuc2V0QXR0cmlidXRlKCdkYXRhLWhwdCcsICcxJyk7IH0KCX07CglzZXQoJ2F1dG9fdXBkYXRlJywgJ+aAu+W8gOWFs++8muW8gOWQr+WQjuWQr+eUqOiHquWKqOabtOaWsOOAguS4i+mdoueahOOAjOabtOaWsOaXtumXtOOAjeWPqueuoeWcsOeQhuaVsOaNru+8iOS4reWbvSBJUCDliJfooajnrYnvvInvvJvmr4/kuKrorqLpmIXnmoTmm7TmlrDmmJ/mnJ8gLyDml7bpl7TlnKjlkITorqLpmIXkuIvmlrnljZXni6zorr7nva7vvIzkuZ/pnIDopoHlhYjlvIDlkK/mnKzlvIDlhbPjgIInKTsKCXNldCgnYXV0b191cGRhdGVfdGltZScsICfov5nkuKrml7bpl7Tlj6rmmK/lnLDnkIbmlbDmja7nmoTmr4/ml6Xmm7TmlrDml7bpl7TvvIzkuI3mmK/orqLpmIXmm7TmlrDml7bpl7TvvJvorqLpmIXnmoTmm7TmlrDml7bpl7TlnKjlkITorqLpmIXph4zljZXni6zorr7nva7jgIInKTsKfQoKZnVuY3Rpb24gaHBMb2coKSB7Cglkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCdbaWQ9ImxvZ190ZXh0YXJlYSJdJykuZm9yRWFjaCgoYm94KSA9PiB7CgkJaWYgKGJveC5nZXRBdHRyaWJ1dGUoJ2RhdGEtaHBsb2cnKSA9PT0gJzEnKSByZXR1cm47CgkJYm94LnNldEF0dHJpYnV0ZSgnZGF0YS1ocGxvZycsICcxJyk7CgkJY29uc3Qgc3QgPSB7IHN0aWNrOiB0cnVlLCB0b3A6IDAsIHBhdXNlZDogZmFsc2UsIGZyb3plbjogbnVsbCB9OwoJCWNvbnN0IGF0Qm90dG9tID0gKGUpID0+IGUuc2Nyb2xsSGVpZ2h0IC0gZS5zY3JvbGxUb3AgLSBlLmNsaWVudEhlaWdodCA8IDQwOwoJCWNvbnN0IGp1bXAgPSAoZSwgeSkgPT4geyB0cnkgeyBlLnNjcm9sbFRvKHsgdG9wOiB5LCBsZWZ0OiAwLCBiZWhhdmlvcjogJ2luc3RhbnQnIH0pOyB9IGNhdGNoIChlcikgeyBlLnNjcm9sbFRvcCA9IHk7IH0gfTsKCQljb25zdCBzeW5jID0gKCkgPT4gewoJCQlpZiAoc3QucGF1c2VkICYmIHN0LmZyb3plbikgYm94LnJlcGxhY2VDaGlsZHJlbihzdC5mcm96ZW4uY2xvbmVOb2RlKHRydWUpKTsKCQkJY29uc3QgZSA9IGJveC5xdWVyeVNlbGVjdG9yKCdwcmUnKTsKCQkJaWYgKCFlKSByZXR1cm47CgkJCWlmIChzdC5wYXVzZWQpIGp1bXAoZSwgc3QudG9wKTsKCQkJZWxzZSBpZiAoc3Quc3RpY2spIGp1bXAoZSwgZS5zY3JvbGxIZWlnaHQpOwoJCQllbHNlIGp1bXAoZSwgc3QudG9wKTsKCQl9OwoJCWJveC5hZGRFdmVudExpc3RlbmVyKCdzY3JvbGwnLCAoZXYpID0+IHsKCQkJY29uc3QgZSA9IGV2LnRhcmdldDsKCQkJaWYgKGUgJiYgZS50YWdOYW1lID09PSAnUFJFJykgeyBzdC5zdGljayA9IGF0Qm90dG9tKGUpOyBzdC50b3AgPSBlLnNjcm9sbFRvcDsgfQoJCX0sIHRydWUpOwoJCWNvbnN0IG9icyA9IG5ldyBNdXRhdGlvbk9ic2VydmVyKCgpID0+IHsKCQkJb2JzLmRpc2Nvbm5lY3QoKTsKCQkJdHJ5IHsgc3luYygpOyB9IGZpbmFsbHkgeyBvYnMub2JzZXJ2ZShib3gsIHsgY2hpbGRMaXN0OiB0cnVlIH0pOyB9CgkJfSk7CgkJb2JzLm9ic2VydmUoYm94LCB7IGNoaWxkTGlzdDogdHJ1ZSB9KTsKCQlzeW5jKCk7CgkJY29uc3QgbWFwID0gYm94LmNsb3Nlc3QoJy5jYmktbWFwJyk7CgkJY29uc3QgaDMgPSBtYXAgPyBtYXAucXVlcnlTZWxlY3RvcignaDMnKSA6IG51bGw7CgkJaWYgKCFoMyB8fCBoMy5xdWVyeVNlbGVjdG9yKCcuaHAtbG9nLWJ0bicpKSByZXR1cm47CgkJY29uc3QgbWsgPSAobGFiZWwpID0+IHsKCQkJY29uc3QgYiA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2J1dHRvbicpOwoJCQliLnR5cGUgPSAnYnV0dG9uJzsKCQkJYi5jbGFzc05hbWUgPSAnYnRuIGNiaS1idXR0b24gY2JpLWJ1dHRvbi1hY3Rpb24gaHAtbG9nLWJ0bic7CgkJCWIudGV4dENvbnRlbnQgPSBsYWJlbDsKCQkJcmV0dXJuIGI7CgkJfTsKCQljb25zdCBicCA9IG1rKCfmmoLlgZzliLfmlrAnKTsKCQljb25zdCBidCA9IG1rKCfot7PliLDmnIDmlrAnKTsgLyogSFBfTE9HX0ZPTExPV19WMSAqLwoJCWNvbnN0IGJjID0gbWsoJ+WkjeWItuaXpeW/lycpOwoJCWJwLmFkZEV2ZW50TGlzdGVuZXIoJ2NsaWNrJywgKGV2KSA9PiB7CgkJCWV2LnByZXZlbnREZWZhdWx0KCk7CgkJCXN0LnBhdXNlZCA9ICFzdC5wYXVzZWQ7CgkJCWlmIChzdC5wYXVzZWQpIHsKCQkJCWNvbnN0IHByZSA9IGJveC5xdWVyeVNlbGVjdG9yKCdwcmUnKTsKCQkJCXN0LmZyb3plbiA9IHByZSA/IHByZS5jbG9uZU5vZGUodHJ1ZSkgOiBudWxsOwoJCQkJc3QudG9wID0gcHJlID8gcHJlLnNjcm9sbFRvcCA6IDA7CgkJCX0gZWxzZSB7CgkJCQlzdC5mcm96ZW4gPSBudWxsOwoJCQl9CgkJCWJwLnRleHRDb250ZW50ID0gc3QucGF1c2VkID8gJ+e7p+e7reWIt+aWsCcgOiAn5pqC5YGc5Yi35pawJzsKCQkJYnAuY2xhc3NMaXN0LnRvZ2dsZSgnaHAtb24nLCBzdC5wYXVzZWQpOwoJCX0pOwoJCWJ0LmFkZEV2ZW50TGlzdGVuZXIoJ2NsaWNrJywgKGV2KSA9PiB7CgkJCWV2LnByZXZlbnREZWZhdWx0KCk7CgkJCXN0LnBhdXNlZCA9IGZhbHNlOyBzdC5mcm96ZW4gPSBudWxsOyBzdC5zdGljayA9IHRydWU7CgkJCWJwLnRleHRDb250ZW50ID0gJ+aaguWBnOWIt+aWsCc7IGJwLmNsYXNzTGlzdC5yZW1vdmUoJ2hwLW9uJyk7CgkJCWNvbnN0IHByZSA9IGJveC5xdWVyeVNlbGVjdG9yKCdwcmUnKTsKCQkJaWYgKHByZSkgeyBqdW1wKHByZSwgcHJlLnNjcm9sbEhlaWdodCk7IHN0LnRvcCA9IHByZS5zY3JvbGxUb3A7IH0KCQl9KTsKCQliYy5hZGRFdmVudExpc3RlbmVyKCdjbGljaycsIChldikgPT4gewoJCQlldi5wcmV2ZW50RGVmYXVsdCgpOwoJCQljb25zdCBwcmUgPSAoc3QucGF1c2VkICYmIHN0LmZyb3plbikgPyBzdC5mcm96ZW4gOiBib3gucXVlcnlTZWxlY3RvcigncHJlJyk7CgkJCWNvbnN0IHR4dCA9IHByZSA/IHByZS50ZXh0Q29udGVudCA6IGJveC50ZXh0Q29udGVudDsKCQkJY29uc3QgZG9uZSA9ICgpID0+IHsgYmMudGV4dENvbnRlbnQgPSAn5bey5aSN5Yi2IOKckyc7IHNldFRpbWVvdXQoKCkgPT4geyBiYy50ZXh0Q29udGVudCA9ICflpI3liLbml6Xlv5cnOyB9LCAxNTAwKTsgfTsKCQkJY29uc3QgZmFsbGJhY2sgPSAoKSA9PiB7CgkJCQljb25zdCB0YSA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3RleHRhcmVhJyk7CgkJCQl0YS52YWx1ZSA9IHR4dDsKCQkJCXRhLnN0eWxlLmNzc1RleHQgPSAncG9zaXRpb246Zml4ZWQ7bGVmdDotOTk5OXB4O3RvcDowO29wYWNpdHk6MCc7CgkJCQlkb2N1bWVudC5ib2R5LmFwcGVuZENoaWxkKHRhKTsKCQkJCXRhLnNlbGVjdCgpOwoJCQkJbGV0IG9rID0gZmFsc2U7CgkJCQl0cnkgeyBvayA9IGRvY3VtZW50LmV4ZWNDb21tYW5kKCdjb3B5Jyk7IH0gY2F0Y2ggKGUpIHsgfQoJCQkJdGEucmVtb3ZlKCk7CgkJCQlpZiAob2spIGRvbmUoKTsgZWxzZSB7IGJjLnRleHRDb250ZW50ID0gJ+WkjeWItuWksei0pSc7IHNldFRpbWVvdXQoKCkgPT4geyBiYy50ZXh0Q29udGVudCA9ICflpI3liLbml6Xlv5cnOyB9LCAxNTAwKTsgfQoJCQl9OwoJCQlpZiAobmF2aWdhdG9yLmNsaXBib2FyZCAmJiB3aW5kb3cuaXNTZWN1cmVDb250ZXh0KSBuYXZpZ2F0b3IuY2xpcGJvYXJkLndyaXRlVGV4dCh0eHQpLnRoZW4oZG9uZSwgZmFsbGJhY2spOyBlbHNlIGZhbGxiYWNrKCk7CgkJfSk7CgkJaDMuYXBwZW5kQ2hpbGQoYnApOwoJCWgzLmFwcGVuZENoaWxkKGJ0KTsKCQloMy5hcHBlbmRDaGlsZChiYyk7Cgl9KTsKfQoKbGV0IGhwVWNpID0gbnVsbDsKZnVuY3Rpb24gaHBSQ2FwKHNwKSB7CglocEltcChzcCwgJ2Rpc3BsYXknLCAnaW5saW5lLWJsb2NrJyk7CglocEltcChzcCwgJ3BhZGRpbmcnLCAnOHB4IDE4cHgnKTsKCWhwSW1wKHNwLCAnYm9yZGVyLXJhZGl1cycsICcxNHB4Jyk7CglocEltcChzcCwgJ2JvcmRlcicsICcxcHggc29saWQgdmFyKC0tY3RsLWVkZ2UpJyk7CglocEltcChzcCwgJ2JhY2tncm91bmQnLCAnbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0YzRjhGRSAwJSwgI0RDRUFGQiAxMDAlKScpOwoJaHBJbXAoc3AsICdjb2xvcicsICd2YXIoLS1jdGwtaW5rKScpOwoJaHBJbXAoc3AsICctd2Via2l0LXRleHQtZmlsbC1jb2xvcicsICd2YXIoLS1jdGwtaW5rKScpOwoJaHBJbXAoc3AsICdmb250LXdlaWdodCcsICc3MDAnKTsKCWhwSW1wKHNwLCAnYm94LXNoYWRvdycsICdpbnNldCAwIDJweCA0cHggcmdiYSgyNSw5NSwxOTAsLjE0KSwgMCAycHggNnB4IHJnYmEoMCwwLDAsLjE4KScpOwoJaHBJbXAoc3AsICdsaW5lLWhlaWdodCcsICcxLjMnKTsKfQpjb25zdCBIUF9TUkNfQ04gPSB7IHlvdXR1YmU6ICfmsrnnrqHop4bpopEnLCB0aWt0b2s6ICfmipbpn7Plm73pmYXniYgnLCB0ZWxlZ3JhbTogJ+eUteaKpScsIHR3aXR0ZXI6ICfmjqjnibkgLyBYJywgZ29vZ2xlOiAn6LC35q2MJywgY2xvdWRmbGFyZTogJ+WliOmjnuS4jkNG572R57ucJywgZ2l0aHViOiAn5Luj56CB5omY566hJywgYWlfbm9uY246ICdBSSDmnI3liqHvvIjpnZ7lpKfpmYbvvIknIH07CmZ1bmN0aW9uIGhwUnVsZU5hbWVzKCkgewoJY29uc3QgY2VsbHMgPSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCd0cltkYXRhLXNlY3Rpb24taWRdIHRkW2RhdGEtbmFtZT0ic291cmNlIl0nKTsKCWlmICghY2VsbHMubGVuZ3RoKSByZXR1cm47CglpZiAoIWhwVWNpKSB7CgkJaWYgKGhwVWNpID09PSBmYWxzZSB8fCAhd2luZG93LkwgfHwgIUwucmVxdWlyZSkgcmV0dXJuOwoJCWhwVWNpID0gZmFsc2U7CgkJTC5yZXF1aXJlKCd1Y2knKS50aGVuKCh1KSA9PiB7IGhwVWNpID0gdTsgaHBSdWxlTmFtZXMoKTsgfSkuY2F0Y2goKCkgPT4geyB9KTsKCQlyZXR1cm47Cgl9CgljZWxscy5mb3JFYWNoKCh0ZCkgPT4gewoJCWNvbnN0IHRyID0gdGQuY2xvc2VzdCgndHJbZGF0YS1zZWN0aW9uLWlkXScpOwoJCWxldCBuYW1lID0gJyc7CgkJdHJ5IHsKCQkJY29uc3Qgc2lkID0gdHIuZ2V0QXR0cmlidXRlKCdkYXRhLXNlY3Rpb24taWQnKTsKCQkJY29uc3Qgc3JjID0gaHBVY2kuZ2V0KCdob21lcHJveHknLCBzaWQsICdzb3VyY2UnKTsKCQkJbmFtZSA9IHNyYyA9PT0gJ2N1c3RvbScgPyBTdHJpbmcoaHBVY2kuZ2V0KCdob21lcHJveHknLCBzaWQsICdjdXN0b21fc2VydmljZV9uYW1lJykgfHwgJycpLnRyaW0oKSA6IChIUF9TUkNfQ05bc3JjXSB8fCAnJyk7CgkJfSBjYXRjaCAoZSkgeyB9CgkJaWYgKCFuYW1lKSByZXR1cm47CgkJbGV0IHNwID0gdGQucXVlcnlTZWxlY3RvcignOnNjb3BlID4gLmhwLXJuYW1lJyk7CgkJaWYgKCFzcCkgewoJCQlzcCA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3NwYW4nKTsKCQkJc3AuY2xhc3NOYW1lID0gJ2hwLXJuYW1lJzsKCQkJdGQuYXBwZW5kQ2hpbGQoc3ApOwoJCX0KCQlpZiAoc3AudGV4dENvbnRlbnQgIT09IG5hbWUpIHNwLnRleHRDb250ZW50ID0gbmFtZTsKCQlocFJDYXAoc3ApOwoJCUFycmF5LnByb3RvdHlwZS5mb3JFYWNoLmNhbGwodGQuY2hpbGRyZW4sIChjKSA9PiB7CgkJCWlmIChjICE9PSBzcCAmJiBjLnN0eWxlLmdldFByb3BlcnR5VmFsdWUoJ2Rpc3BsYXknKSAhPT0gJ25vbmUnKSBjLnN0eWxlLnNldFByb3BlcnR5KCdkaXNwbGF5JywgJ25vbmUnLCAnaW1wb3J0YW50Jyk7CgkJfSk7CgkJLyog5ZCN56ew5YiX77ya5LiN5ZCr5Lit5paH77yI5aaCIFlPdVR1YmXjgIFBaeOAgTDvvInlsLHnu5/kuIDmmL7npLrkuK3mlofmnI3liqHlkI3vvIzlkIzmoLfnlKjog7blm4ogKi8KCQljb25zdCBmaXJzdCA9IHRyLnF1ZXJ5U2VsZWN0b3IoJ3RkJyk7CgkJaWYgKGZpcnN0ICYmIGZpcnN0ICE9PSB0ZCAmJiAhZmlyc3QucXVlcnlTZWxlY3RvcignaW5wdXQsIHNlbGVjdCwgYnV0dG9uLCAuY2JpLWRyb3Bkb3duLCAuY2JpLWNoZWNrYm94JykpIHsKCQkJbGV0IHNwMiA9IGZpcnN0LnF1ZXJ5U2VsZWN0b3IoJzpzY29wZSA+IC5ocC1ybmFtZScpOwoJCQlpZiAoIXNwMikgewoJCQkJY29uc3Qgb3JpZyA9IGZpcnN0LnRleHRDb250ZW50LnRyaW0oKTsKCQkJCWZpcnN0LnRleHRDb250ZW50ID0gJyc7CgkJCQlzcDIgPSBkb2N1bWVudC5jcmVhdGVFbGVtZW50KCdzcGFuJyk7CgkJCQlzcDIuY2xhc3NOYW1lID0gJ2hwLXJuYW1lJzsKCQkJCXNwMi5zZXRBdHRyaWJ1dGUoJ2RhdGEtb3JpZycsIG9yaWcpOwoJCQkJZmlyc3QuYXBwZW5kQ2hpbGQoc3AyKTsKCQkJfQoJCQljb25zdCBvcmlnMiA9IHNwMi5nZXRBdHRyaWJ1dGUoJ2RhdGEtb3JpZycpIHx8ICcnOwoJCQljb25zdCBzaG93ID0gL1vkuIAt6b6lXS8udGVzdChvcmlnMikgPyBvcmlnMiA6IG5hbWU7CgkJCWlmIChzcDIudGV4dENvbnRlbnQgIT09IHNob3cpIHNwMi50ZXh0Q29udGVudCA9IHNob3c7CgkJCWhwUkNhcChzcDIpOwoJCX0KCX0pOwoJZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgndGhbZGF0YS1uYW1lPSJzb3VyY2UiXScpLmZvckVhY2goKHRoKSA9PiB7CgkJaWYgKHRoLnRleHRDb250ZW50LnRyaW0oKSA9PT0gJ+acjeWKoScpIHRoLnRleHRDb250ZW50ID0gJ+acjeWKoeWQjSc7Cgl9KTsKfQoKZnVuY3Rpb24gaHBDYXBTdHlsZShhLCBhY3QpIHsKCWNvbnN0IGtleSA9IGFjdCA/ICdhJyA6ICdpJzsKCWlmIChhLmdldEF0dHJpYnV0ZSgnZGF0YS1ocGMnKSA9PT0ga2V5KSByZXR1cm47CglhLnNldEF0dHJpYnV0ZSgnZGF0YS1ocGMnLCBrZXkpOwoJaHBJbXAoYSwgJ2Rpc3BsYXknLCAnaW5saW5lLWJsb2NrJyk7CglocEltcChhLCAncGFkZGluZycsICc2cHggMThweCcpOwoJaHBJbXAoYSwgJ21hcmdpbicsICcwIDRweCcpOwoJaHBJbXAoYSwgJ2JvcmRlci1yYWRpdXMnLCAnOTk5cHgnKTsKCWhwSW1wKGEsICdmb250LXdlaWdodCcsICc2MDAnKTsKCWhwSW1wKGEsICd3aGl0ZS1zcGFjZScsICdub3dyYXAnKTsKCWhwSW1wKGEsICd0ZXh0LXNoYWRvdycsICdub25lJyk7CglocEltcChhLCAnZmxleCcsICcwIDAgYXV0bycpOwoJaHBJbXAoYSwgJ3dpZHRoJywgJ2F1dG8nKTsKCWhwSW1wKGEsICd0ZXh0LWFsaWduJywgJ2NlbnRlcicpOwoJaWYgKGFjdCkgewoJCWhwSW1wKGEsICdjb2xvcicsICcjZmZmJyk7CgkJaHBJbXAoYSwgJy13ZWJraXQtdGV4dC1maWxsLWNvbG9yJywgJyNmZmYnKTsKCQlocEltcChhLCAnYmFja2dyb3VuZCcsICd2YXIoLS1hY3QtYmcpJyk7CgkJaHBJbXAoYSwgJ2JvcmRlcicsICcxcHggc29saWQgcmdiYSgyNTUsMjU1LDI1NSwuOSknKTsKCQlocEltcChhLCAnYm94LXNoYWRvdycsICcwIDAgMTJweCByZ2JhKDQ3LDE1NywyMzIsLjcwKSwgaW5zZXQgMCAycHggMnB4IHJnYmEoMjU1LDI1NSwyNTUsLjY1KSwgaW5zZXQgMCAtM3B4IDZweCByZ2JhKDAsMzAsMTEwLC4zNSknKTsKCX0gZWxzZSB7CgkJaHBJbXAoYSwgJ2NvbG9yJywgJyMxNDQwNkEnKTsKCQlocEltcChhLCAnLXdlYmtpdC10ZXh0LWZpbGwtY29sb3InLCAnIzE0NDA2QScpOwoJCWhwSW1wKGEsICdiYWNrZ3JvdW5kJywgJ3ZhcigtLWdsb3NzKSwgbGluZWFyLWdyYWRpZW50KDE4MGRlZywgI0ZGRkZGRiwgI0UxRUNGOCknKTsKCQlocEltcChhLCAnYm9yZGVyJywgJzFweCBzb2xpZCAjRkZGRkZGJyk7CgkJaHBJbXAoYSwgJ2JveC1zaGFkb3cnLCAnaW5zZXQgMCAycHggMnB4ICNmZmYsIGluc2V0IDAgLTNweCA2cHggcmdiYSgyNSw5NSwxOTAsLjE4KSwgMCA0cHggOHB4IC0zcHggcmdiYSg4LDQwLDkwLC40MCknKTsKCX0KfQoKZnVuY3Rpb24gaHBDYXBzdWxlcygpIHsKCWNvbnN0IE5BViA9IFsn5a6i5oi356uv6K6+572uJywgJ+iKgueCueiuvue9ricsICfmnI3liqHlmajorr7nva4nLCAn5pyN5Yqh54q25oCBJ107Cgljb25zdCBtaW5lID0gKG4pID0+IG4uY2xvc2VzdCAmJiBuLmNsb3Nlc3QoJy5tb2RhbCwgI21vZGFsX292ZXJsYXksIHVsLnRhYnMsIC5jYmktdGFibWVudSwgI2hwLW1vZGUtdG9nZ2xlJyk7CgkvKiDpobXpnaLlr7zoiKrvvJrlkIzkuIDniLbnuqfkuIvlh7rnjrAgPj0yIOS4qui/meexu+agh+etvu+8jOWwsemAkOS4quWBmuaIkOiDtuWbiiAqLwoJY29uc3QgZ3JvdXBzID0gbmV3IE1hcCgpOwoJZG9jdW1lbnQucXVlcnlTZWxlY3RvckFsbCgnYSwgYnV0dG9uLCBsaSwgc3BhbiwgZGl2JykuZm9yRWFjaCgobikgPT4gewoJCWlmIChuLmNoaWxkcmVuLmxlbmd0aCA+IDEgfHwgbWluZShuKSkgcmV0dXJuOwoJCWNvbnN0IHR4ID0gKG4udGV4dENvbnRlbnQgfHwgJycpLnJlcGxhY2UoL1xzKy9nLCAnJyk7CgkJaWYgKE5BVi5pbmRleE9mKHR4KSA8IDApIHJldHVybjsKCQljb25zdCBob3N0ID0gbi5wYXJlbnRFbGVtZW50OwoJCWlmICghaG9zdCkgcmV0dXJuOwoJCWlmICghZ3JvdXBzLmhhcyhob3N0KSkgZ3JvdXBzLnNldChob3N0LCBbXSk7CgkJZ3JvdXBzLmdldChob3N0KS5wdXNoKG4pOwoJfSk7Cglncm91cHMuZm9yRWFjaCgoaXRlbXMpID0+IHsKCQlpZiAoaXRlbXMubGVuZ3RoIDwgMikgcmV0dXJuOwoJCWl0ZW1zLmZvckVhY2goKG4pID0+IHsKCQkJY29uc3QgY2xzID0gKG4uY2xhc3NOYW1lICYmIG4uY2xhc3NOYW1lLmJhc2VWYWwgPT09IHVuZGVmaW5lZCA/IFN0cmluZyhuLmNsYXNzTmFtZSkgOiAnJykgKyAnICcgKyAoKG4ucGFyZW50RWxlbWVudCAmJiBuLnBhcmVudEVsZW1lbnQuY2xhc3NOYW1lKSB8fCAnJyk7CgkJCWNvbnN0IGFjdCA9IC9hY3RpdmV8c2VsZWN0ZWR8Y3VycmVudC9pLnRlc3QoU3RyaW5nKG4uY2xhc3NOYW1lKSkgfHwgbi5nZXRBdHRyaWJ1dGUoJ2FyaWEtc2VsZWN0ZWQnKSA9PT0gJ3RydWUnIHx8IG4uZ2V0QXR0cmlidXRlKCdhcmlhLWN1cnJlbnQnKSAhPSBudWxsOwoJCQlocENhcFN0eWxlKG4sIGFjdCk7CgkJfSk7Cgl9KTsKCS8qIOmdouWMheWxke+8muacjeWKoSDigLogSG9tZVByb3h5IOKAuiDlrqLmiLfnq6/orr7nva4gKi8KCWNvbnN0IGJjID0gQXJyYXkucHJvdG90eXBlLmZpbmQuY2FsbChkb2N1bWVudC5xdWVyeVNlbGVjdG9yQWxsKCduYXYsIG9sLCB1bCwgZGl2LCBoZWFkZXIsIHNwYW4nKSwgKG4pID0+IHsKCQlpZiAobWluZShuKSB8fCBuLmNoaWxkcmVuLmxlbmd0aCA8IDIgfHwgbi5jaGlsZHJlbi5sZW5ndGggPiA5KSByZXR1cm4gZmFsc2U7CgkJY29uc3QgdHggPSAobi50ZXh0Q29udGVudCB8fCAnJykucmVwbGFjZSgvXHMrL2csICcnKTsKCQlyZXR1cm4gL17mnI3liqFb4oC6PlwvwrvCt10/SG9tZVByb3h5Ly50ZXN0KHR4KSAmJiB0eC5sZW5ndGggPCA0MDsKCX0pOwoJaWYgKGJjKSB7CgkJQXJyYXkucHJvdG90eXBlLmZvckVhY2guY2FsbChiYy5xdWVyeVNlbGVjdG9yQWxsKCdhLCBzcGFuLCBsaSwgYnV0dG9uJyksIChuKSA9PiB7CgkJCWlmIChuLmNoaWxkcmVuLmxlbmd0aCA+IDAgJiYgbi5xdWVyeVNlbGVjdG9yKCdhLCBzcGFuLCBsaSwgYnV0dG9uJykpIHJldHVybjsKCQkJY29uc3QgdHggPSAobi50ZXh0Q29udGVudCB8fCAnJykudHJpbSgpOwoJCQlpZiAoIXR4IHx8IC9eW+KAuj5cL8K7wrddJC8udGVzdCh0eCkgfHwgdHgubGVuZ3RoID4gMTIpIHJldHVybjsKCQkJaWYgKCFuLmdldEF0dHJpYnV0ZSgnZGF0YS1ocGMnKSAmJiAhL1tBLVphLXrkuIAt6b6lXS8udGVzdCh0eCkpIHJldHVybjsKCQkJaHBDYXBTdHlsZShuLCBOQVYuaW5kZXhPZih0eCkgPj0gMCB8fCBuLmdldEF0dHJpYnV0ZSgnYXJpYS1jdXJyZW50JykgIT0gbnVsbCk7CgkJfSk7Cgl9Cn0KCmZ1bmN0aW9uIGhwQmlnQ2FyZChuLCBwYWQpIHsKCWlmIChuLmdldEF0dHJpYnV0ZSgnZGF0YS1ocGNhcmQnKSA9PT0gJzEnKSByZXR1cm47CgluLnNldEF0dHJpYnV0ZSgnZGF0YS1ocGNhcmQnLCAnMScpOwoJaHBJbXAobiwgJ2JhY2tncm91bmQnLCAndmFyKC0tYmlnLWJnKScpOwoJaHBJbXAobiwgJ2JvcmRlcicsICcxcHggc29saWQgdmFyKC0tYmlnLWVkZ2UpJyk7CglocEltcChuLCAnYm94LXNoYWRvdycsICd2YXIoLS1iaWctc2hhZG93KScpOwoJaHBJbXAobiwgJ2JvcmRlci1yYWRpdXMnLCAnMjJweCcpOwoJaHBJbXAobiwgJ3BhZGRpbmcnLCBwYWQpOwoJaHBJbXAobiwgJ2JveC1zaXppbmcnLCAnYm9yZGVyLWJveCcpOwp9CgpmdW5jdGlvbiBocFJlZkxlZnQoY2FyZCkgewoJY29uc3QgcmVmID0gaHBSZWZDYXJkKGNhcmQpOwoJcmV0dXJuIHJlZiA/IHJlZi5nZXRCb3VuZGluZ0NsaWVudFJlY3QoKS5sZWZ0ICsgMjIgOiBudWxsOwp9CgpmdW5jdGlvbiBocEFsaWduRmlyc3QoY2FyZCwgZmlyc3QpIHsKCWNvbnN0IHRhcmdldCA9IGhwUmVmTGVmdChjYXJkKTsKCWlmICh0YXJnZXQgPT0gbnVsbCB8fCAhZmlyc3QpIHJldHVybjsKCWNvbnN0IGRlbHRhID0gdGFyZ2V0IC0gZmlyc3QuZ2V0Qm91bmRpbmdDbGllbnRSZWN0KCkubGVmdDsKCWlmIChNYXRoLmFicyhkZWx0YSkgPD0gMSkgcmV0dXJuOwoJY29uc3QgcGwgPSBwYXJzZUZsb2F0KGdldENvbXB1dGVkU3R5bGUoY2FyZCkucGFkZGluZ0xlZnQpIHx8IDA7CglocEltcChjYXJkLCAncGFkZGluZy1sZWZ0JywgTWF0aC5tYXgoOCwgTWF0aC5taW4oMTIwLCBNYXRoLnJvdW5kKHBsICsgZGVsdGEpKSkgKyAncHgnKTsKfQoKZnVuY3Rpb24gaHBOZXh0RWwoY2FyZCkgewoJY29uc3QgciA9IGNhcmQuZ2V0Qm91bmRpbmdDbGllbnRSZWN0KCk7Cgljb25zdCBjeCA9IE1hdGgucm91bmQoTWF0aC5taW4od2luZG93LmlubmVyV2lkdGggLSAyMCwgci5sZWZ0ICsgci53aWR0aCAvIDIpKTsKCWNvbnN0IHNlZW4gPSAoZSkgPT4gewoJCWNvbnN0IGNzID0gZ2V0Q29tcHV0ZWRTdHlsZShlKTsKCQlpZiAoY3MuYmFja2dyb3VuZEltYWdlICE9PSAnbm9uZScpIHJldHVybiB0cnVlOwoJCWNvbnN0IG0gPSBjcy5iYWNrZ3JvdW5kQ29sb3IubWF0Y2goL3JnYmE/XCgoW14pXSspXCkvKTsKCQlpZiAoIW0pIHJldHVybiBmYWxzZTsKCQljb25zdCBwYXJ0cyA9IG1bMV0uc3BsaXQoJywnKTsKCQlyZXR1cm4gKHBhcnRzLmxlbmd0aCA+IDMgPyBwYXJzZUZsb2F0KHBhcnRzWzNdKSA6IDEpID4gMC4yOwoJfTsKCWZvciAobGV0IHkgPSBNYXRoLnJvdW5kKHIuYm90dG9tKSArIDE7IHkgPCByLmJvdHRvbSArIDIyMDsgeSArPSAyKSB7CgkJY29uc3QgZWxzID0gZG9jdW1lbnQuZWxlbWVudHNGcm9tUG9pbnQoY3gsIHkpOwoJCWZvciAobGV0IGkgPSAwOyBpIDwgZWxzLmxlbmd0aDsgaSsrKSB7CgkJCWNvbnN0IGUgPSBlbHNbaV07CgkJCWlmIChlID09PSBkb2N1bWVudC5ib2R5IHx8IGUgPT09IGRvY3VtZW50LmRvY3VtZW50RWxlbWVudCB8fCBlLmNvbnRhaW5zKGNhcmQpIHx8IGNhcmQuY29udGFpbnMoZSkpIGNvbnRpbnVlOwoJCQlpZiAoZS5nZXRCb3VuZGluZ0NsaWVudFJlY3QoKS53aWR0aCA+PSB3aW5kb3cuaW5uZXJXaWR0aCAqIDAuNSAmJiBzZWVuKGUpKSByZXR1cm4gZTsKCQl9Cgl9CglyZXR1cm4gbnVsbDsKfQoKZnVuY3Rpb24gaHBOZXh0VG9wKGNhcmQpIHsKCWNvbnN0IGUgPSBocE5leHRFbChjYXJkKTsKCXJldHVybiBlID8gZS5nZXRCb3VuZGluZ0NsaWVudFJlY3QoKS50b3AgOiBudWxsOwp9CgpmdW5jdGlvbiBocFJlZkNhcmQoY2FyZCkgewoJbGV0IHJlZiA9IGRvY3VtZW50LmdldEVsZW1lbnRCeUlkKCdzZXJ2aWNlX3N0YXR1cycpOwoJd2hpbGUgKHJlZiAmJiByZWYgIT09IGRvY3VtZW50LmJvZHkgJiYgcmVmLmdldEJvdW5kaW5nQ2xpZW50UmVjdCgpLndpZHRoIDwgd2luZG93LmlubmVyV2lkdGggKiAwLjgpIHJlZiA9IHJlZi5wYXJlbnRFbGVtZW50OwoJaWYgKHJlZiAmJiByZWYgIT09IGRvY3VtZW50LmJvZHkgJiYgcmVmICE9PSBjYXJkICYmICFjYXJkLmNvbnRhaW5zKHJlZikpIHJldHVybiByZWY7CglyZXR1cm4gaHBOZXh0RWwoY2FyZCk7Cn0KCmZ1bmN0aW9uIGhwVHVuZUdhcChjYXJkKSB7Cglmb3IgKGxldCBrID0gMDsgayA8IDQ7IGsrKykgewoJCWNvbnN0IHRvcCA9IGhwTmV4dFRvcChjYXJkKTsKCQlpZiAodG9wID09IG51bGwpIHJldHVybjsKCQljb25zdCBnYXAgPSB0b3AgLSBjYXJkLmdldEJvdW5kaW5nQ2xpZW50UmVjdCgpLmJvdHRvbTsKCQlpZiAoZ2FwIDwgMCB8fCBnYXAgPiAxMjAgfHwgTWF0aC5hYnMoZ2FwIC0gMTQpIDw9IDEpIHJldHVybjsKCQljb25zdCBtYiA9IHBhcnNlRmxvYXQoZ2V0Q29tcHV0ZWRTdHlsZShjYXJkKS5tYXJnaW5Cb3R0b20pIHx8IDA7CgkJbGV0IG52ID0gKGdhcCA+IDE0KSA/IE1hdGgubWluKG1iLCAwKSAtIChnYXAgLSAxNCkgOiBtYiArICgxNCAtIGdhcCk7CgkJbnYgPSBNYXRoLm1heCgtNDAsIE1hdGgubWluKDIwLCBudikpOwoJCWhwSW1wKGNhcmQsICdtYXJnaW4tYm90dG9tJywgTWF0aC5yb3VuZChudikgKyAncHgnKTsKCX0KfQoKZnVuY3Rpb24gaHBIZWFkQ2FyZHMoKSB7CglpZiAoIXdpbmRvdy5fX2hwSEMyKSB7IHdpbmRvdy5fX2hwSEMyID0gMTsgWzMwMCwgMTIwMCwgMzAwMF0uZm9yRWFjaCgobXMpID0+IHNldFRpbWVvdXQoaHBIZWFkQ2FyZHMsIG1zKSk7IH0KCWNvbnN0IE5BViA9IFsn5a6i5oi356uv6K6+572uJywgJ+iKgueCueiuvue9ricsICfmnI3liqHlmajorr7nva4nLCAn5pyN5Yqh54q25oCBJ107CgkvKiDpobXpnaLlr7zoiKrmnaEgKi8KCWNvbnN0IGdyb3VwcyA9IG5ldyBNYXAoKTsKCWRvY3VtZW50LnF1ZXJ5U2VsZWN0b3JBbGwoJ2EsIGJ1dHRvbiwgbGksIHNwYW4sIGRpdicpLmZvckVhY2goKG4pID0+IHsKCQlpZiAobi5jaGlsZHJlbi5sZW5ndGggPiAxIHx8IChuLmNsb3Nlc3QgJiYgbi5jbG9zZXN0KCcubW9kYWwsICNtb2RhbF9vdmVybGF5LCAjaHAtbW9kZS10b2dnbGUsIC5jYmktc2VjdGlvbicpKSkgcmV0dXJuOwoJCWNvbnN0IHR4ID0gKG4udGV4dENvbnRlbnQgfHwgJycpLnJlcGxhY2UoL1xzKy9nLCAnJyk7CgkJaWYgKE5BVi5pbmRleE9mKHR4KSA8IDApIHJldHVybjsKCQljb25zdCBoID0gbi5wYXJlbnRFbGVtZW50OwoJCWlmICghaCkgcmV0dXJuOwoJCWdyb3Vwcy5zZXQoaCwgKGdyb3Vwcy5nZXQoaCkgfHwgMCkgKyAxKTsKCX0pOwoJZ3JvdXBzLmZvckVhY2goKGNudCwgaG9zdCkgPT4gewoJCWlmIChjbnQgPCAyKSByZXR1cm47CgkJaWYgKGhvc3QuZ2V0QXR0cmlidXRlKCdkYXRhLWhwbmF2JykgIT09ICcxJykgewoJCQlob3N0LnNldEF0dHJpYnV0ZSgnZGF0YS1ocG5hdicsICcxJyk7CgkJCWhwSW1wKGhvc3QsICdkaXNwbGF5JywgJ2ZsZXgnKTsKCQkJaHBJbXAoaG9zdCwgJ2ZsZXgtd3JhcCcsICd3cmFwJyk7CgkJCWhwSW1wKGhvc3QsICdhbGlnbi1pdGVtcycsICdjZW50ZXInKTsKCQkJaHBJbXAoaG9zdCwgJ2dhcCcsICcxMHB4Jyk7CgkJCWhwSW1wKGhvc3QsICd3aWR0aCcsICcxMDAlJyk7CgkJCWhwSW1wKGhvc3QsICdtYXgtd2lkdGgnLCAnMTAwJScpOwoJCQlocEltcChob3N0LCAnbWFyZ2luJywgJzhweCAwIDE0cHgnKTsKCQl9CgkJaWYgKGhvc3QuZ2V0QXR0cmlidXRlKCdkYXRhLWhwZmxhdCcpICE9PSAnMScpIHsKCQkJaG9zdC5zZXRBdHRyaWJ1dGUoJ2RhdGEtaHBmbGF0JywgJzEnKTsKCQkJaHBJbXAoaG9zdCwgJ2JhY2tncm91bmQnLCAndHJhbnNwYXJlbnQnKTsKCQkJaHBJbXAoaG9zdCwgJ2JvcmRlcicsICcwJyk7CgkJCWhwSW1wKGhvc3QsICdib3gtc2hhZG93JywgJ25vbmUnKTsKCQkJaHBJbXAoaG9zdCwgJ3BhZGRpbmcnLCAnMnB4IDAnKTsKCQkJaHBJbXAoaG9zdCwgJ2JveC1zaXppbmcnLCAnYm9yZGVyLWJveCcpOwoJCX0KCQlBcnJheS5wcm90b3R5cGUuZm9yRWFjaC5jYWxsKGhvc3QuY2hpbGRyZW4sIChjKSA9PiB7IGlmIChjLmlkID09PSAnaHAtbW9kZS10b2dnbGUnKSB7IGhwSW1wKGMsICdtYXJnaW4nLCAnMCAycHggMCBhdXRvJyk7IHJldHVybjsgfSBocEltcChjLCAnZmxleCcsICcwIDAgYXV0bycpOyBocEltcChjLCAnd2lkdGgnLCAnYXV0bycpOyBocEltcChjLCAnbWFyZ2luJywgJzAnKTsgfSk7CgkJY29uc3QgbWMgPSBkb2N1bWVudC5nZXRFbGVtZW50QnlJZCgnbWFpbmNvbnRlbnQnKTsKCQlpZiAobWMgJiYgIW1jLmNvbnRhaW5zKGhvc3QpKSB7CgkJCWNvbnN0IHJyID0gbWMuZ2V0Qm91bmRpbmdDbGllbnRSZWN0KCk7CgkJCWNvbnN0IGhyID0gaG9zdC5nZXRCb3VuZGluZ0NsaWVudFJlY3QoKTsKCQkJY29uc3QgbWwgPSBwYXJzZUZsb2F0KGdldENvbXB1dGVkU3R5bGUoaG9zdCkubWFyZ2luTGVmdCkgfHwgMDsKCQkJY29uc3QgZHggPSAocnIubGVmdCArIDI0KSAtIGhyLmxlZnQ7CgkJCWlmIChNYXRoLmFicyhkeCkgPiAxKSBocEltcChob3N0LCAnbWFyZ2luLWxlZnQnLCBNYXRoLnJvdW5kKG1sICsgZHgpICsgJ3B4Jyk7CgkJCWNvbnN0IHcgPSBNYXRoLnJvdW5kKHJyLndpZHRoIC0gNDgpOwoJCQlpZiAoTWF0aC5hYnModyAtIGhyLndpZHRoKSA+IDEpIHsgaHBJbXAoaG9zdCwgJ21heC13aWR0aCcsICdub25lJyk7IGhwSW1wKGhvc3QsICd3aWR0aCcsIHcgKyAncHgnKTsgfQoJCX0KCX0pOwoJY29uc3QgdGcgPSBkb2N1bWVudC5nZXRFbGVtZW50QnlJZCgnaHAtbW9kZS10b2dnbGUnKTsKCWlmICh0ZyAmJiAhZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ3N0YXR1c19iYXInKSAmJiBkb2N1bWVudC5xdWVyeVNlbGVjdG9yKCdbZGF0YS1ocG5hdj0iMSJdJykpIGhwUGxhY2VUb2dnbGUodGcpOwoJLyog6aG26YOo6aG15aS077ya6Z2i5YyF5bGRICsg5pCc57SiICsg5Yi35pawICovCgljb25zdCBiYyA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJ1tkYXRhLWhwY10nKTsKCWlmICghYmMpIHJldHVybjsKCWxldCBlbCA9IGJjLCBmb3VuZCA9IG51bGw7Cglmb3IgKGxldCBpID0gMDsgaSA8IDkgJiYgZWwgJiYgZWwgIT09IGRvY3VtZW50LmJvZHk7IGkrKywgZWwgPSBlbC5wYXJlbnRFbGVtZW50KSB7CgkJY29uc3QgciA9IGVsLmdldEJvdW5kaW5nQ2xpZW50UmVjdCgpOwoJCWlmIChyLndpZHRoID49IHdpbmRvdy5pbm5lcldpZHRoICogMC44ICYmIHIuaGVpZ2h0ID49IDQwICYmIHIuaGVpZ2h0IDw9IDE2MCkgeyBmb3VuZCA9IGVsOyBicmVhazsgfQoJfQoJaWYgKCFmb3VuZCkgcmV0dXJuOwoJaWYgKGZvdW5kLmdldEF0dHJpYnV0ZSgnZGF0YS1ocGNhcmQnKSAhPT0gJzEnKSB7CgkJaHBCaWdDYXJkKGZvdW5kLCAnOHB4IDE2cHgnKTsKCQlocEltcChmb3VuZCwgJ21hcmdpbicsICc2cHggMCA4cHgnKTsKCX0KCWhwQWxpZ25GaXJzdChmb3VuZCwgZm91bmQucXVlcnlTZWxlY3RvcignW2RhdGEtaHBjXScpKTsKCS8qIOWNoeeJh+S4iueahOWIhumalOespiAvIOijuOWbvuagh+aUueeZveiJsu+8jOmBv+WFjea3seiJsuW6leS4iueci+S4jeingSAqLwoJZm91bmQucXVlcnlTZWxlY3RvckFsbCgnKicpLmZvckVhY2goKG4pID0+IHsKCQlpZiAobi5nZXRBdHRyaWJ1dGUoJ2RhdGEtaHB3JykgPT09ICcxJykgcmV0dXJuOwoJCWNvbnN0IHR4ID0gKG4uY2hpbGRyZW4ubGVuZ3RoID8gJycgOiAobi50ZXh0Q29udGVudCB8fCAnJykudHJpbSgpKTsKCQljb25zdCBpc1NlcCA9IHR4ICYmIC9eW+KAuj5cL8K7wrddJC8udGVzdCh0eCk7CgkJbGV0IGJhcmUgPSBmYWxzZTsKCQlpZiAobi50YWdOYW1lID09PSAnc3ZnJyB8fCBuLnRhZ05hbWUgPT09ICdTVkcnIHx8IG4udGFnTmFtZSA9PT0gJ0knKSB7CgkJCWJhcmUgPSB0cnVlOwoJCQlmb3IgKGxldCBwID0gbi5wYXJlbnRFbGVtZW50OyBwICYmIHAgIT09IGZvdW5kOyBwID0gcC5wYXJlbnRFbGVtZW50KSB7CgkJCQljb25zdCBiZyA9IGdldENvbXB1dGVkU3R5bGUocCkuYmFja2dyb3VuZENvbG9yOwoJCQkJY29uc3QgbSA9IGJnLm1hdGNoKC9yZ2JhP1woKFteKV0rKVwpLyk7CgkJCQljb25zdCBhID0gbSA/IChtWzFdLnNwbGl0KCcsJykubGVuZ3RoID4gMyA/IHBhcnNlRmxvYXQobVsxXS5zcGxpdCgnLCcpWzNdKSA6IDEpIDogMDsKCQkJCWlmIChhID4gMC4yNSB8fCBnZXRDb21wdXRlZFN0eWxlKHApLmJhY2tncm91bmRJbWFnZSAhPT0gJ25vbmUnKSB7IGJhcmUgPSBmYWxzZTsgYnJlYWs7IH0KCQkJfQoJCX0KCQlpZiAoaXNTZXAgfHwgYmFyZSkgewoJCQluLnNldEF0dHJpYnV0ZSgnZGF0YS1ocHcnLCAnMScpOwoJCQlocEltcChuLCAnY29sb3InLCAnI2ZmZicpOwoJCQlocEltcChuLCAnLXdlYmtpdC10ZXh0LWZpbGwtY29sb3InLCAnI2ZmZicpOwoJCX0KCX0pOwp9CgpsZXQgaHBUaW1lciA9IG51bGw7CmxldCBocFBlbmRpbmdSb290cyA9IFtdOwpmdW5jdGlvbiBocFJlZnJlc2gocm9vdCkgewoJcm9vdCA9IHJvb3QgfHwgZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ21haW5jb250ZW50JykgfHwgZG9jdW1lbnQuYm9keTsKCWlmIChyb290Lm5vZGVUeXBlID09PSAzKSByb290ID0gcm9vdC5wYXJlbnRFbGVtZW50OwoJaWYgKCFyb290IHx8IHJvb3Qubm9kZVR5cGUgIT09IDEpIHJldHVybjsKCWlmICghaHBQZW5kaW5nUm9vdHMuc29tZSgoaXRlbSkgPT4gaXRlbSA9PT0gcm9vdCB8fCBpdGVtLmNvbnRhaW5zKHJvb3QpKSkgewoJCWhwUGVuZGluZ1Jvb3RzID0gaHBQZW5kaW5nUm9vdHMuZmlsdGVyKChpdGVtKSA9PiAhcm9vdC5jb250YWlucyhpdGVtKSk7CgkJaHBQZW5kaW5nUm9vdHMucHVzaChyb290KTsKCX0KCS8qIExhcmdlIG5vZGUgdGFibGVzIGNhbiBhcHBlbmQgaHVuZHJlZHMgb2Ygc2libGluZyByb3dzOyBjb2xsYXBzZSB0aGVtIHRvIHRoZWlyIGNvbW1vbiBwYXJlbnQuICovCglpZiAoaHBQZW5kaW5nUm9vdHMubGVuZ3RoID4gMzIpIHsKCQljb25zdCBwYXJlbnRzID0gaHBQZW5kaW5nUm9vdHMubWFwKChpdGVtKSA9PiBpdGVtLnBhcmVudEVsZW1lbnQpOwoJCWlmIChwYXJlbnRzLmxlbmd0aCAmJiBwYXJlbnRzWzBdICYmIHBhcmVudHMuZXZlcnkoKGl0ZW0pID0+IGl0ZW0gPT09IHBhcmVudHNbMF0pKQoJCQlocFBlbmRpbmdSb290cyA9IFsgcGFyZW50c1swXSBdOwoJfQoJaWYgKGhwVGltZXIpIHJldHVybjsKCWhwVGltZXIgPSBzZXRUaW1lb3V0KCgpID0+IHsKCQljb25zdCByb290cyA9IGhwUGVuZGluZ1Jvb3RzLnNwbGljZSgwKTsKCQlocFRpbWVyID0gbnVsbDsKCQlocEJ1aWxkVG9nZ2xlKCk7CgkJaHBUaWR5U3RhdHVzKCk7CgkJaHBUYWdOb2RlcygpOwoJCWhwRml4VGFicygpOwoJCWhwRml4VGV4dCgpOwoJCWhwUnVsZU5hbWVzKCk7CgkJaHBMb2coKTsKCQlocENhcHN1bGVzKCk7CgkJaHBIZWFkQ2FyZHMoKTsKCQlyb290cy5mb3JFYWNoKChpdGVtKSA9PiB7CgkJCWlmICghaXRlbS5pc0Nvbm5lY3RlZCkgcmV0dXJuOwoJCQlocFRyYW5zbGF0ZShpdGVtKTsKCQkJaHBBdXRvR3JvdyhpdGVtKTsKCQl9KTsKCX0sIDEwMCk7Cn0KCi8qID09PT09IOS4u+iJsiAvIOWJr+iJsiDliIfmjaLvvJrkuLvpnZLlia/ok50g4oeEIOS4u+iTneWJr+mdku+8iOiusOS9j+S4iuasoemAieaLqe+8iSA9PT09PSAqLwpjb25zdCBIUF9NT0RFX0tFWSA9ICdocC10aGVtZS1tb2RlJzsKCmZ1bmN0aW9uIGhwR2V0TW9kZSgpIHsKCXRyeSB7CgkJY29uc3QgdiA9IGxvY2FsU3RvcmFnZS5nZXRJdGVtKEhQX01PREVfS0VZKTsKCQlpZiAodiA9PT0gJ3RlYWwnIHx8IHYgPT09ICdibHVlJykgcmV0dXJuIHY7Cgl9IGNhdGNoIChlKSB7IH0KCXJldHVybiAnYmx1ZSc7Cn0KCmZ1bmN0aW9uIGhwVXBkYXRlVG9nZ2xlKCkgewoJY29uc3QgYm94ID0gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ2hwLW1vZGUtdG9nZ2xlJyk7CglpZiAoIWJveCkgcmV0dXJuOwoJY29uc3QgbW9kZSA9IGRvY3VtZW50LmRvY3VtZW50RWxlbWVudC5nZXRBdHRyaWJ1dGUoJ2RhdGEtaHAtbW9kZScpIHx8ICdibHVlJzsKCWNvbnN0IGxhYmVsID0gYm94LnF1ZXJ5U2VsZWN0b3IoJy5sYicpOwoJY29uc3QgdHh0ID0gKG1vZGUgPT09ICd0ZWFsJykgPyAn5p6B5YWJ6Z2SIC8g5Yaw5bed6JOdJyA6ICflhrDlt53ok50gLyDmnoHlhYnpnZInOwoJaWYgKGxhYmVsICYmIGxhYmVsLnRleHRDb250ZW50ICE9PSB0eHQpIGxhYmVsLnRleHRDb250ZW50ID0gdHh0OwoJYm94LnNldEF0dHJpYnV0ZSgnYXJpYS1jaGVja2VkJywgbW9kZSA9PT0gJ2JsdWUnID8gJ3RydWUnIDogJ2ZhbHNlJyk7Cglib3gudGl0bGUgPSAobW9kZSA9PT0gJ3RlYWwnID8gJ+W9k+WJje+8muS4u+mdkuWJr+iTnScgOiAn5b2T5YmN77ya5Li76JOd5Ymv6Z2SJykgKyAn77yI54K55Ye75YiH5o2i77yJJzsKfQoKZnVuY3Rpb24gaHBQbGFjZVRvZ2dsZShib3gpIHsKCWNvbnN0IGJhciA9IGRvY3VtZW50LmdldEVsZW1lbnRCeUlkKCdzdGF0dXNfYmFyJyk7Cgljb25zdCB1bCA9IGRvY3VtZW50LnF1ZXJ5U2VsZWN0b3IoJ3VsLnRhYnMnKTsKCWJveC5jbGFzc0xpc3QucmVtb3ZlKCdocC1maXhlZCcsICdocC1pbnRhYicsICdocC1pbnN0YXR1cycpOwoJaWYgKGJhcikgewoJCWlmIChib3gucGFyZW50Tm9kZSAhPT0gYmFyKSBiYXIuYXBwZW5kQ2hpbGQoYm94KTsKCQlib3guY2xhc3NMaXN0LmFkZCgnaHAtaW5zdGF0dXMnKTsKCX0gZWxzZSBpZiAoZG9jdW1lbnQucXVlcnlTZWxlY3RvcignW2RhdGEtaHBuYXY9IjEiXScpKSB7CgkJY29uc3QgbnYgPSBkb2N1bWVudC5xdWVyeVNlbGVjdG9yKCdbZGF0YS1ocG5hdj0iMSJdJyk7CgkJaWYgKGJveC5wYXJlbnROb2RlICE9PSBudiB8fCBib3ggIT09IG52Lmxhc3RFbGVtZW50Q2hpbGQpIG52LmFwcGVuZENoaWxkKGJveCk7CgkJYm94LmNsYXNzTGlzdC5hZGQoJ2hwLWludGFiJyk7Cgl9IGVsc2UgaWYgKHVsKSB7CgkJaWYgKGJveC5wYXJlbnROb2RlICE9PSB1bCB8fCBib3ggIT09IHVsLmxhc3RFbGVtZW50Q2hpbGQpIHVsLmFwcGVuZENoaWxkKGJveCk7CgkJYm94LmNsYXNzTGlzdC5hZGQoJ2hwLWludGFiJyk7Cgl9IGVsc2UgewoJCWlmIChib3gucGFyZW50Tm9kZSAhPT0gZG9jdW1lbnQuYm9keSkgZG9jdW1lbnQuYm9keS5hcHBlbmRDaGlsZChib3gpOwoJCWJveC5jbGFzc0xpc3QuYWRkKCdocC1maXhlZCcpOwoJfQp9CgpmdW5jdGlvbiBocFNldE1vZGUobW9kZSkgewoJZG9jdW1lbnQuZG9jdW1lbnRFbGVtZW50LnNldEF0dHJpYnV0ZSgnZGF0YS1ocC1tb2RlJywgbW9kZSk7Cgl0cnkgeyBsb2NhbFN0b3JhZ2Uuc2V0SXRlbShIUF9NT0RFX0tFWSwgbW9kZSk7IH0gY2F0Y2ggKGUpIHsgfQoJaHBVcGRhdGVUb2dnbGUoKTsKfQoKZnVuY3Rpb24gaHBCdWlsZFRvZ2dsZSgpIHsKCWlmICghZG9jdW1lbnQuYm9keSkgcmV0dXJuOwoJaWYgKCFkb2N1bWVudC5kb2N1bWVudEVsZW1lbnQuZ2V0QXR0cmlidXRlKCdkYXRhLWhwLW1vZGUnKSkKCQlkb2N1bWVudC5kb2N1bWVudEVsZW1lbnQuc2V0QXR0cmlidXRlKCdkYXRhLWhwLW1vZGUnLCBocEdldE1vZGUoKSk7Cgljb25zdCBoYXZlID0gZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ2hwLW1vZGUtdG9nZ2xlJyk7CglpZiAoaGF2ZSkgeyBocFBsYWNlVG9nZ2xlKGhhdmUpOyBocFVwZGF0ZVRvZ2dsZSgpOyByZXR1cm47IH0KCWNvbnN0IGJveCA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ2RpdicpOwoJYm94LmlkID0gJ2hwLW1vZGUtdG9nZ2xlJzsKCWJveC5zZXRBdHRyaWJ1dGUoJ3JvbGUnLCAnc3dpdGNoJyk7Cglib3guc2V0QXR0cmlidXRlKCd0YWJpbmRleCcsICcwJyk7Cgljb25zdCBsYWJlbCA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3NwYW4nKTsKCWxhYmVsLmNsYXNzTmFtZSA9ICdsYic7Cgljb25zdCBzdyA9IGRvY3VtZW50LmNyZWF0ZUVsZW1lbnQoJ3NwYW4nKTsKCXN3LmNsYXNzTmFtZSA9ICdzdyc7Cgljb25zdCBrbm9iID0gZG9jdW1lbnQuY3JlYXRlRWxlbWVudCgnc3BhbicpOwoJa25vYi5jbGFzc05hbWUgPSAna25vYic7Cglzdy5hcHBlbmRDaGlsZChrbm9iKTsKCWJveC5hcHBlbmRDaGlsZChsYWJlbCk7Cglib3guYXBwZW5kQ2hpbGQoc3cpOwoJY29uc3QgZmxpcCA9ICgpID0+IGhwU2V0TW9kZSgoZG9jdW1lbnQuZG9jdW1lbnRFbGVtZW50LmdldEF0dHJpYnV0ZSgnZGF0YS1ocC1tb2RlJykgPT09ICdibHVlJykgPyAndGVhbCcgOiAnYmx1ZScpOwoJYm94LmFkZEV2ZW50TGlzdGVuZXIoJ2NsaWNrJywgZmxpcCk7Cglib3guYWRkRXZlbnRMaXN0ZW5lcigna2V5ZG93bicsIChldikgPT4gewoJCWlmIChldi5rZXkgPT09ICdFbnRlcicgfHwgZXYua2V5ID09PSAnICcpIHsgZXYucHJldmVudERlZmF1bHQoKTsgZmxpcCgpOyB9Cgl9KTsKCWhwUGxhY2VUb2dnbGUoYm94KTsKCWhwVXBkYXRlVG9nZ2xlKCk7Cn0KCmZ1bmN0aW9uIGhwSW5zdGFsbCgpIHsKCWhwSW5qZWN0Q3NzKCk7CglocEJ1aWxkVG9nZ2xlKCk7CglpZiAoIXdpbmRvdy5fX2hwVGhlbWVPYnNlcnZlciAmJiB3aW5kb3cuTXV0YXRpb25PYnNlcnZlcikgewoJCXdpbmRvdy5fX2hwVGhlbWVPYnNlcnZlciA9IG5ldyBNdXRhdGlvbk9ic2VydmVyKChyZWNvcmRzKSA9PiB7CgkJCWhwVGlkeVN0YXR1cygpOwoJCQlocFRhZ05vZGVzKCk7CgkJCWhwRml4VGFicygpOwoJCQlyZWNvcmRzLmZvckVhY2goKHJlY29yZCkgPT4gewoJCQkJcmVjb3JkLmFkZGVkTm9kZXMuZm9yRWFjaCgobm9kZSkgPT4gewoJCQkJCWNvbnN0IHRhcmdldCA9IG5vZGUubm9kZVR5cGUgPT09IDEgPyBub2RlIDogKG5vZGUubm9kZVR5cGUgPT09IDMgPyBub2RlLnBhcmVudEVsZW1lbnQgOiBudWxsKTsKCQkJCQlpZiAoIXRhcmdldCB8fCB0YXJnZXQubm9kZU5hbWUgPT09ICdTQ1JJUFQnIHx8IHRhcmdldC5ub2RlTmFtZSA9PT0gJ1NUWUxFJykgcmV0dXJuOwoJCQkJCQlpZiAodGFyZ2V0LmlkID09PSAnaHAtbW9kZS10b2dnbGUnIHx8ICh0YXJnZXQuY2xvc2VzdCAmJiB0YXJnZXQuY2xvc2VzdCgnI2hwLW1vZGUtdG9nZ2xlJykpKSByZXR1cm47CgkJCQkJaHBSZWZyZXNoKHRhcmdldCk7CgkJCQl9KTsKCQkJfSk7CgkJfSk7CgkJd2luZG93Ll9faHBUaGVtZU9ic2VydmVyLm9ic2VydmUoZG9jdW1lbnQuYm9keSwgeyBjaGlsZExpc3Q6IHRydWUsIHN1YnRyZWU6IHRydWUgfSk7Cgl9CgkvKiBPbmUgZnVsbCBwYXNzIGF0IHBhZ2UgZW50cnk7IGxhdGVyIG11dGF0aW9ucyBhcmUgcHJvY2Vzc2VkIGluY3JlbWVudGFsbHkuICovCglocFJlZnJlc2goZG9jdW1lbnQuZ2V0RWxlbWVudEJ5SWQoJ21haW5jb250ZW50JykgfHwgZG9jdW1lbnQuYm9keSk7Cn0KCmhwSW5zdGFsbCgpOwppZiAoZG9jdW1lbnQucmVhZHlTdGF0ZSA9PT0gJ2xvYWRpbmcnKSBkb2N1bWVudC5hZGRFdmVudExpc3RlbmVyKCdET01Db250ZW50TG9hZGVkJywgaHBCdWlsZFRvZ2dsZSk7CgpyZXR1cm4gYmFzZWNsYXNzLmV4dGVuZCh7CglhcHBseTogaHBJbnN0YWxsLAoJaW5pdDogaHBJbnN0YWxsLAoJaW5qZWN0OiBocEluc3RhbGwsCglpbnN0YWxsOiBocEluc3RhbGwsCglyZW5kZXI6IGhwSW5zdGFsbCwKCXJlZnJlc2g6IGhwUmVmcmVzaCwKCXRyYW5zbGF0ZTogaHBUcmFuc2xhdGUKfSk7Cg==
__HP_THEME_DATA_END__
__HP_THEME_EMBEDDED_BLOCK__
# HP_NETQ_EMBED_BEGIN
hp_netq_payloads() {
  cat > "$WORK/hp-netq.uc" <<'__HP_NETQ_NETQ_UC__'
#!/usr/bin/ucode
/* HomeProxy real-time network quality (Passwall status-page model):
 *  - 4 connectivity cards exactly as Passwall: Aliyun + Google + GitHub +
 *    YouTube, each probing its own real URL with a HEAD request.
 *  - Aliyun probes router WAN direct. Google/GitHub/YouTube probe through
 *    the current outbound via a loopback SOCKS inbound forced to route.final
 *    (lee approved 2026-12-15): exactly one HEAD each, at most 3 Worker/KV
 *    requests per round when the current node is a CF Worker. Manual only,
 *    like Passwall: no auto probe on page open, no periodic probing.
 *  - Latency = time_starttransfer - time_pretransfer (Passwall algorithm). */
import {readfile,writefile,rename,unlink,stat,open,readlink,mkdir,popen} from 'fs';

const TMP='/tmp/homeproxy-netq',RESULT=TMP+'/result.json';
const UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
/* Passwall 状态页同款 4 张连通卡（Openwrt-Passwall/openwrt-passwall
 * status.htm + connect_status，2026-12-15 核对）：阿里云 / Google /
 * GitHub / YouTube，有几个用几个，不再自编海外三站。每张卡真测自己
 * 的实际地址，不拿公共 204 冒充站点。阿里云直连；海外三站经当前
 * 出站 SOCKS 真测（lee 2026-12-15 决定），每站只发 1 个 HEAD、不重试
 * 不换址，每轮最多扣 3 次 Worker 额度；延迟算法与 Passwall 相同。
 * 与 Passwall 一样只点测：打开页面不自动测、不定时测，闲置扣 0/天。 */
const CN=[
 ['aliyun','阿里云','https://www.aliyun.com/',0,'www.aliyun.com']
];
const FG=[
 ['google','Google','https://www.google.com/generate_204'],
 ['github','GitHub','https://github.com/'],
 ['youtube','YouTube','https://www.youtube.com/generate_204']
];
const BUILTIN_NAMES={
 youtube:'YouTube',
 google:'Google',
 github:'GitHub',
 ai_noncn:'AI 服务',
 cloudflare:'Cloudflare',
 telegram:'Telegram',
 twitter:'Twitter/X',
 tiktok:'TikTok'
};
const CN_EXIT_URL='https://r.inews.qq.com/api/ip2city';
const CN_EXIT_FALLBACK='https://ip.3322.net/';
const CN_EXIT_FALLBACK2='https://myip.ipip.net/';
const CN_EXIT_FALLBACK3='https://nstool.netease.com/';
/* 落地 IP 用非 Cloudflare 的回显（ipinfo，带 ASN/机构名）：CF Workers 类节点访问 Cloudflare 托管的网站时走的是 PROXYIP，
 * 用 cloudflare trace 看到的是 PROXYIP 而不是普通网站看到的出口。ipinfo 拿不到（限流等）才退回 trace */
const PROXY_EXIT_URL='https://ipinfo.io/json';
const PROXY_EXIT_FALLBACK='https://api.ip.sb/geoip';
const PROXY_EXIT_FALLBACK2='https://ipv4.icanhazip.com/';
const PROXY_EXIT_FALLBACK3='https://api.ipify.org/';
const DC_ORG=['cloudflare','google','amazon','aws','microsoft','azure','oracle','digitalocean','akamai','linode','vultr','choopa','ovh','hetzner','alibaba','aliyun','tencent','contabo','leaseweb','m247','datacamp','cdn77','g-core','gcore','hostinger','hostwinds','racknerd','bandwagon','it7 ','dmit','colocrossing','psychz','zenlayer','cogent','hurricane','fastly','huawei cloud','byteplus','bytedance','scaleway','ionos','kamatera','netcup','buyvm','frantech','greencloud','misaka','hkt global','pccw global','servers.com','datapacket','quadranet','sharktech','egihosting','cloudie','dataidea'];
function is_dc_org(org){org=lc(''+(org||''));if(!length(org))return null;for(let k in DC_ORG)if(index(org,k)>=0)return true;return false;}

function sq(s){return "'"+replace(''+s,"'","'\\''")+"'";}
function sh(s){let p=popen(s);if(!p)return '';let v=p.read('all');p.close();return v;}
function hp_json(s){try{let j=json(s||'{}');return type(j)=='object'?j:{};}catch(e){return {};}}
function hp_encode(s){
 s=''+s;
 let out='';
 for(let i=0;i<length(s);i++){
  let c=substr(s,i,1);
  out+=match(c,/^[A-Za-z0-9_.~-]$/)?c:sprintf('%%%02X',ord(c));
 }
 return out;
}

function valid_ip(ip){
 if(type(ip)!='string'||length(ip)>45)return false;
 if(index(ip,':')>=0){
  if(!match(ip,/^[0-9a-fA-F:]+$/)||index(ip,':::')>=0)return false;
  let halves=split(ip,'::'),parts=filter(split(ip,':'),(p)=>length(p)>0);
  if(length(halves)>2||(length(halves)==1&&length(parts)!=8)||(length(halves)==2&&length(parts)>=8))return false;
  if(length(halves)==1&&(substr(ip,0,1)==':'||substr(ip,-1)==':'))return false;
  for(let p in parts)if(length(p)>4)return false;
  return true;
 }
 let parts=split(ip,'.');if(length(parts)!=4)return false;
 for(let n in parts)if(!match(n,/^[0-9]{1,3}$/)||int(n)>255)return false;
 return true;
}

function hp_config(){
 for(let path in ['/var/run/homeproxy/hiddify-core-c.json','/var/run/homeproxy/hiddify-c.json','/var/run/homeproxy/sing-box-c.json']){
  let text=readfile(path);if(!text)continue;
  let cfg=hp_json(text),a=(cfg.experimental||{}).clash_api||{};
  let m=match(a.external_controller||'',/^([^:]+|\[[^\]]+\]):([0-9]{1,5})$/);
  let port=m?int(m[2]):9096;
  if(port<1||port>65535)port=9096;
  let host=(m&&index(m[1],':')>=0)?'[::1]':'127.0.0.1';
  let secret=''+(a.secret||'');
  if(length(secret)>512||match(secret,/[[:cntrl:]]/))return {error:'Clash API 认证配置格式不受支持'};
  let signature=match(trim(sh('sha256sum '+sq(path)+' 2>/dev/null')),/^[0-9a-f]{64}/);
  let dash={port:null,lan:false,ui:false};
  for(let sv in (type(cfg.services)=='array'?cfg.services:[])){
   if(type(sv)!='object'||sv.type!='api')continue;
   dash.port=int(sv.listen_port)||null;
   dash.lan=!!(sv.listen&&sv.listen!='127.0.0.1'&&sv.listen!='::1'&&sv.listen!='localhost');
   dash.ui=!!(type(sv.dashboard)=='object'&&sv.dashboard.enabled);
  }
  return {
   dash:dash,
   signature:signature?signature[0]:('ts-'+length(text)),
   cfg:cfg,
   port:port,
   base:'http://'+host+':'+port,
   secret:secret
  };
 }
 return {error:'HomeProxy 客户端尚未运行（未找到运行配置）'};
}

let HP_API_SEQ=0;
function hp_api(h,path,timeout){
 let suffix=(readlink('/proc/self')||'p')+'.'+(++HP_API_SEQ),
     cf=TMP+'/api.'+suffix+'.conf',out=TMP+'/api.'+suffix+'.json',meta=TMP+'/api.'+suffix+'.meta',
     fp=open(cf,'w',0600);
 if(!fp)return {error:'无法创建本地 API 认证文件'};
 if(length(h.secret))fp.write('header = '+sprintf('%J','Authorization: Bearer '+h.secret)+'\n');
 fp.close();
 unlink(out);unlink(meta);
 let of=open(out,'w',0600);if(!of){unlink(cf);return {error:'无法创建本地 API 结果文件'};}of.close();
 let rc=system('curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=http')+' --request GET --connect-timeout 2 --max-time '+timeout+
  ' --max-filesize 2097152 --config '+sq(cf)+' --output '+sq(out)+' --write-out '+sq('%{http_code}')+' '+sq(h.base+path)+' >'+sq(meta)+' 2>/dev/null',int((timeout+2)*1000));
 let code=int(trim(readfile(meta)||'0')),body=hp_json(readfile(out));
 unlink(cf);unlink(out);unlink(meta);
 return {rc:rc,status:code,body:body};
}

function find_cfg_item(cfg,tag){
 for(let o in cfg.outbounds||[])if(o.tag==tag)return o;
 for(let e in cfg.endpoints||[])if(e.tag==tag)return e;
 return null;
}

function mode_cn_label(ty){
 ty=lc(''+(ty||''));
 if(ty=='balancer'||ty=='loadbalance'||ty=='load-balance')return '负载均衡';
 if(ty=='urltest'||ty=='url-test')return '测速组';
 if(ty=='fallback')return '故障转移';
 if(ty=='selector'||ty=='select')return '手动组';
 return '';
}

/* Parse /etc/config/homeproxy app_rule & node labels cleanly without external deps */
let HP_MAIN={};
function parse_hp_uci(){
 let raw=readfile('/etc/config/homeproxy')||'';
 let rules=[],nodeLabels={},cur=null;
 for(let line in split(raw,'\n')){
  let s=trim(replace(line,'\t',' '));
  if(!length(s)||substr(s,0,1)=='#')continue;
  let cm=null;
  if(substr(s,0,7)=='config '){
   let rest=trim(substr(s,7)),sp=index(rest,' '),nm=sp<0?'':trim(substr(rest,sp+1));
   if(length(nm)>1&&(substr(nm,0,1)=="'"||substr(nm,0,1)=='"'))nm=substr(nm,1,length(nm)-2);
   cm=[null,sp<0?rest:substr(rest,0,sp),nm];
  }
  if(cm){
   if(cur){
    if(cur._type=='app_rule')push(rules,cur);
    else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
    else if(cur._type=='homeproxy'&&cur._name=='config')HP_MAIN=cur;
   }
   cur={_type:cm[1],_name:cm[2]||'',list_vals:[]};
   continue;
  }
  if(!cur)continue;
  let om=null,kind=substr(s,0,7)=='option '?'option':substr(s,0,5)=='list '?'list':null;
  if(kind){
   let rest=trim(substr(s,length(kind)+1)),sp=index(rest,' ');
   if(sp>0)om=[null,kind,substr(rest,0,sp),trim(substr(rest,sp+1))];
  }
  if(!om)continue;
  let val=trim(om[3]);
  if((substr(val,0,1)=="'"&&substr(val,-1)=="'")||(substr(val,0,1)=='"'&&substr(val,-1)=='"'))
   val=substr(val,1,length(val)-2);
  if(om[1]=='list'){
   push(cur.list_vals,val);
   cur[om[2]]=(cur[om[2]]?cur[om[2]]+' ':'')+val;
  }else{
   cur[om[2]]=val;
  }
 }
 if(cur){
  if(cur._type=='app_rule')push(rules,cur);
  else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
  else if(cur._type=='homeproxy'&&cur._name=='config')HP_MAIN=cur;
 }
 return {rules:rules,nodeLabels:nodeLabels};
}

function resolve_rule_outbound(r,px,cfg,nodeLabels){
 if(r.enabled!='1')return null;
 let mode=r.mode||'';
 if(mode=='direct')return {tag:'direct-out',badge:'直连规则'};
 if(mode=='block')return {tag:'block-out',badge:'阻断规则'};
 let src=r.source||'';
 let title=src=='custom'?(trim(r.custom_service_name||'')||'自定义组'):(BUILTIN_NAMES[src]||src||'分流组');
 if(index(['urltest','balance','fallback'],mode)>=0){
  let label=src=='custom'?((trim(r.custom_service_name||'')||'custom')+'-'+r._name):src;
  let tag='app-'+label+'-out';
  if(px[tag]||find_cfg_item(cfg,tag)){
   let mtext=mode=='balance'?'负载均衡':mode=='urltest'?'测速组':'故障转移';
   return {tag:tag,badge:title+' · '+mtext,title:title,mode:mtext};
  }
 }
 let gm=match(r.node||'',/^hp-ovpn-auto-([1-3])$/);
 if(r.node=='hp-ovpn-auto'||gm){
  /* HP_RULE_SEL_V1：规则有自己的卡片「规则·规则名」时按它显示（describe_outbound 会顺着 now 找到实际节点） */
  let SN={youtube:'油管视频',ai_noncn:'AI 服务（非大陆）',github:'代码托管',cloudflare:'奈飞与CF网络',google:'谷歌',telegram:'Telegram',twitter:'Twitter/X',tiktok:'TikTok'};
  let sl=trim(r.label||''),cn=trim(r.custom_service_name||'');
  if(sl==r._name&&(r.source!='custom'||length(cn)))sl='';
  if(!length(sl))sl=r.source=='custom'?cn:(SN[r.source]||'');
  if(!length(sl))sl=r._name;
  for(let t in ['规则·'+sl,'规则·'+sl+'-'+r._name])
   if(px[t]){let now=type(px[t].now)=='string'?px[t].now:'';return {tag:t,badge:title+' · 规则卡片'+(length(now)?'（当前：'+now+'）':''),title:title,mode:'规则卡片'};}
 }
 if(gm){
  /* HP_OVPN_GRP_V1：家宽 / 视频 / 双跳 等多个测速组；组没建（关了 / 没挑到节点）时生成器改用了全部 OpenVPN 节点的测速组 */
  let gn=HP_MAIN['hp_ovpn_g'+gm[1]+'_name']||['家宽','视频','双跳'][+gm[1]-1];
  for(let t in (r.hp_ovpn_fallback=='0'?['OpenVPN自动测速组-'+gn,'OpenVPN自动测速组-'+gn+gm[1]]:['OpenVPN故障转移组-'+gn,'OpenVPN故障转移组-'+gn+gm[1],'OpenVPN自动测速组-'+gn,'OpenVPN自动测速组-'+gn+gm[1]]))
   if(px[t]||find_cfg_item(cfg,t))return {tag:t,badge:title+' · OpenVPN 自动测速-'+gn,title:title,mode:'OpenVPN 自动测速-'+gn};
 }
 if(r.node=='hp-ovpn-auto'||gm){
  let otag=(cfg.route||{}).final||'main-out';
  for(let t in (r.hp_ovpn_fallback=='0'?['OpenVPN自动测速组','hp-ovpn-auto-ut']:['OpenVPN故障转移组','hp-ovpn-auto-out','OpenVPN自动测速组','hp-ovpn-auto-ut']))
   if(px[t]||find_cfg_item(cfg,t)){otag=t;break;}
  return {tag:otag,badge:title+' · OpenVPN 自动测速',title:title,mode:'OpenVPN 自动测速'};
 }
 if(r.node){
  if(r.node=='main'){
   let ftag=(cfg.route||{}).final||'main-out';
   return {tag:ftag,badge:title+' · 主节点',title:title,mode:'主节点'};
  }
  let nlabel=nodeLabels[r.node]||'';
  let cand1='cfg-'+r.node+'-out';
  if(px[cand1]||find_cfg_item(cfg,cand1))return {tag:cand1,badge:title+(nlabel?' · '+nlabel:''),title:title,mode:nlabel};
  if(nlabel&&(px[nlabel]||find_cfg_item(cfg,nlabel)))return {tag:nlabel,badge:title+' · '+nlabel,title:title,mode:nlabel};
 }
 /* Fallback scan in px for matching app-<title>*-out */
 if(length(title)){
  for(let k in keys(px)){
   if(index(k,'app-'+title)==0)return {tag:k,badge:title,title:title,mode:mode_cn_label(px[k].type)};
  }
 }
 return null;
}

function has_any(hay,list){for(let k in list)if(index(hay,k)>=0)return true;return false;}
function site_matches_rule(siteId,r){
 let src=lc(r.source||'');
 let hay=lc(join(' ',[r.source||'',r.custom_service_name||'',r.custom_ruleset_url||'',r.domain||'',r.domain_suffix||'',r.domain_keyword||'']));
 if(siteId=='youtube')
  return src=='youtube'||has_any(hay,['youtube','googlevideo','ytimg','油管','视频流媒','国外视频']);
 if(siteId=='google')
  return src=='google'||has_any(hay,['geosite-google','/google.srs','google','gstatic','googleapis','谷歌']);
 if(siteId=='github')
  return src=='github'||has_any(hay,['github','gitlab','代码托管','开发者']);
 if(siteId=='chatgpt')
  return src=='ai_noncn'||has_any(hay,['ai_noncn','category-ai','openai','chatgpt','ai服务','ai 服务','人工智能']);
 if(siteId=='claude')
  return src=='ai_noncn'||has_any(hay,['ai_noncn','category-ai','anthropic','claude','ai服务','ai 服务','人工智能']);
 if(siteId=='cloudflare')
  return src=='cloudflare'||has_any(hay,['cloudflare','cf网络','奈飞与cf']);
 return false;
}

function describe_outbound(tag,px,cfg){
 let p=px[tag]||{},ty=lc(''+(p.type||'')),modeText=mode_cn_label(ty);
 let curTag=tag,seen={};
 for(let d=0;d<8;d++){
  if(seen[curTag])break;
  seen[curTag]=true;
  let cp=px[curTag];
  if(!cp)break;
  let cty=lc(''+(cp.type||''));
  if(index(['selector','urltest','url-test','fallback'],cty)>=0&&type(cp.now)=='string'&&length(cp.now)){
   curTag=cp.now;
   continue;
  }
  break;
 }
 let item=find_cfg_item(cfg,curTag)||find_cfg_item(cfg,tag)||{};
 let members=type(p.all)=='array'?length(p.all):0;
 let server=item.server||item.address||'';
 let port=item.server_port||item.port||null;
 let sni=(item.tls&&item.tls.server_name)||server||'';
 let proto=item.type||ty||'proxy';
 let detour=item.detour||'';
 return {
  tag:tag,
  active:curTag,
  mode:modeText,
  members:members,
  server:server,
  port:port,
  sni:sni,
  protocol:proto,
  detour:detour
 };
}

function hp_context(h,answer){
 if(h.error)return {ok:false,reason:h.error};
 if(answer.rc!=0||answer.status!=200||type(answer.body.proxies)!='object')
  return {ok:false,reason:answer.status==401||answer.status==403?'本机 Clash API 认证失败':'本机 Clash API 不可用 ('+answer.status+')'};
 let cfg=h.cfg,px=answer.body.proxies,finalTag=(cfg.route||{}).final||'main-out';
 if(!px[finalTag]&&!find_cfg_item(cfg,finalTag))
  return {ok:false,reason:'运行配置未找到默认主出站 '+finalTag};
 if(finalTag=='direct-out'||finalTag=='block-out')
  return {ok:false,reason:'当前全局主出站为直连/阻断，未启用代理节点'};
 let info=describe_outbound(finalTag,px,cfg);
 let uciData=parse_hp_uci();
 let siteTargets={};
 let defaultMode=info.mode||(info.active!=finalTag?info.active:'');
 let defaultBadge='主节点'+(defaultMode?' · '+defaultMode:'');
 for(let s in FG){
  let sid=s[0],matched=null;
  for(let r in uciData.rules){
   if(!site_matches_rule(sid,r))continue;
   let res=resolve_rule_outbound(r,px,cfg,uciData.nodeLabels);
   if(res){matched=res;break;}
  }
  if(!matched)matched={tag:finalTag,badge:defaultBadge,title:'主节点',mode:defaultMode};
  let sub=describe_outbound(matched.tag,px,cfg);
  matched.active=sub.active;
  matched.detour=sub.detour;
  matched.protocol=sub.protocol;
  siteTargets[sid]=matched;
 }
 let displayTag=info.mode?(finalTag+' ('+info.mode+(info.members?' · '+info.members+' 节点':'')+(info.active!=finalTag?' → '+info.active:'')+')'):info.active;
 if(length(info.detour))displayTag+=' [链式前置: '+info.detour+']';
 return {
  ok:true,
  port:h.port,
  tag:displayTag,
  final_tag:finalTag,
  active_tag:info.active,
  mode:info.mode,
  members:info.members,
  server:info.server||(info.mode?'动态分组调度':'隧道端点'),
  server_port:info.port,
  sni:info.sni||(length(info.detour)?('链式隧道 → '+info.detour):'按节点/分组配置'),
  protocol:info.protocol,
  detour:info.detour,
  config_id:h.signature,
  targets:siteTargets,
  key:h.signature+'|'+finalTag+'|'+info.active
 };
}

function hp_load_context(){
 let h=hp_config();
 return {h:h,ctx:h.error?{ok:false,reason:h.error}:hp_context(h,hp_api(h,'/proxies',3))};
}

function hp_public(c){
 return c.ok?{
  ok:true,port:c.port,tag:c.tag,final_tag:c.final_tag,active_tag:c.active_tag,
  mode:c.mode,members:c.members,server:c.server,port_num:c.server_port,
  sni:c.sni,protocol:c.protocol,detour:c.detour,config_id:c.config_id,targets:c.targets
 }:{ok:false,reason:c.reason};
}

function measure_info(p,ctx){
 /* lee 决定（2026-12-15）：海外三站经当前出站 SOCKS 真测，接受每轮
  * 最多扣 3 次 Worker 额度（每站 1 个 HEAD，不重试、不换址）。 */
 let tag=ctx&&ctx.ok?(ctx.active_tag||ctx.final_tag):'当前出站';
 return {mode:'passwall-proxy',tag:tag,kind:'Passwall同款真延迟经当前出站',quota_per_run:3,
  proxy:p?p.proxy:null,
  label:'Passwall同款实际站点经当前出站真测（每轮最多扣3次10W）'};
}
function measure_targets(measure){
 let t={};
 for(let s in FG)t[s[0]]={tag:measure.tag,badge:measure.label,active:measure.tag};
 return t;
}
function paths(h){
 if(h.error)return {ok:true,dedicated:false,has_cn_dns_rule:false,direct:null,proxy:null,mixed:null,
  note:'核心未运行：阿里云直连实测，海外三站无法经当前出站真测（如实失败，不回退直连冒充）'};
 let cfg=h.cfg,inbs=cfg.inbounds||[],dPort=null,pPort=null,mPort=null,hasCnDnsRule=false;
 for(let i in inbs){
  if(i.tag=='hp-netq-direct'&&i.listen_port)dPort=int(i.listen_port);
  else if(i.tag=='hp-netq-proxy'&&i.listen_port)pPort=int(i.listen_port);
  else if(i.type=='mixed'&&i.listen_port&&!length(i.users||[]))mPort=int(i.listen_port);
 }
 for(let r in ((cfg.dns||{}).rules||[])){
  if(r.inbound=='hp-netq-direct')hasCnDnsRule=true;
 }
 return {
  ok:true,
  dedicated:!!dPort,
  has_cn_dns_rule:hasCnDnsRule,
  direct:dPort?('http://127.0.0.1:'+dPort):null,
  proxy:pPort?('socks5h://127.0.0.1:'+pPort):null,
  mixed:mPort?('socks5h://127.0.0.1:'+mPort):null,
  note:pPort?'':'提示：重启一次 HomeProxy 后将启用当前出站专用 SOCKS 检测入口；在此之前海外三站如实失败，不回退直连'
 };
}
function resolve_cn_ipv4(host){
 let out=sh('nslookup '+sq(host)+' 223.5.5.5 2>/dev/null || nslookup '+sq(host)+' 119.29.29.29 2>/dev/null');
 let seen=false;
 for(let line in split(out,'\n')){
  let s=trim(line);
  if(index(s,'Name:')==0){seen=true;continue;}
  if(!seen)continue;
  let m=match(s,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(m&&valid_ip(m[1])&&index(m[1],'127.')!=0&&index(m[1],'198.18.')!=0)return m[1];
 }
 return null;
}

function empty_rows(list,reason,targets){
 return map(list,(t)=>{
  let tgt=targets?targets[t[0]]:null;
  return {
   id:t[0],name:t[1],url:t[2],state:'unknown',ms:null,
   group:tgt?tgt.badge:null,outbound:tgt?tgt.tag:null,
   reason:reason,history:[]
  };
 });
}
function empty_exit(kind,measure){
 let name=kind=='direct'?'国内直连出口':'公共直连出口（回显不经出站，不扣10W）';
 return {id:'exit-'+kind,name:name,state:'unknown',ip:null,ms:null,reason:'等待实时测速'};
}
function recent(r){return r.checked&&time()-r.checked<=540;}
function summary(rows,ctx,p){
 if(!ctx.ok)return '核心状态：'+ctx.reason+'；海外三站无法经当前出站真测（如实失败）';
 let r=filter(rows,(x)=>recent(x)),passList=filter(r,(x)=>x.state=='pass');
 if(length(r)){
  let m=measure_info(p,ctx);
  let base='海外实时真连接通过 '+length(passList)+'/'+length(r)+' 站（'+m.label+'）';
  return (p&&length(p.note))?(base+' · '+p.note):base;
 }
 let m2=measure_info(p,ctx);return ((p&&length(p.note))?p.note+' · ':'')+'点击「立即全量测速」实测国内 1 站（直连）+ 海外 3 站 + 两路出口 IP；海外走'+m2.label;
}

/* Passwall 同款计时：只发 HEAD、不下载正文；延迟 = time_starttransfer - time_pretransfer
 * （去掉 DNS / TCP / TLS 握手，只算一次请求往返），握手时间单独给出；收到任何 HTTP 响应（含 3xx/4xx/5xx）即算连通 */
const PW_FMT='%{http_code} %{time_pretransfer} %{time_starttransfer}';
function pw_meta(id){
 let m=match(trim(readfile(TMP+'/'+id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9.]+) ([0-9]+)$/);
 unlink(TMP+'/'+id+'.meta');unlink(TMP+'/'+id+'.body');
 if(!m)return {code:0,rc:-1,ms:null,hs:null,ok:false};
 let code=int(m[1]),pre=+m[2],st=+m[3],rc=int(m[4]);
 let ok=rc==0&&code>=200&&code<600&&st>0&&st>=pre;
 let ms=int((st-pre)*1000+0.5);if(ms<1)ms=1;
 return {code:code,rc:rc,ok:ok,ms:ok?ms:null,hs:ok?int(pre*1000+0.5):null};
}
function pw_rc_text(rc){
 return {'5':'代理地址解析失败','6':'域名解析失败','7':'连接被拒绝','28':'超时','35':'TLS 握手失败','52':'服务器无响应','56':'连接被中断','60':'证书校验失败','97':'SOCKS 代理连接失败'}[''+rc]||('curl 错误 '+rc);
}

function cn_curl_cmd(job,p){
 /* 真 WAN 直连：路由器本机 curl 不经核心入站（核心 direct-out/china-dns/fake-ip/IPv6 任一异常都会误报直连不通），
  * 大陆 DNS 223.5.5.5 解析 IPv4 + --resolve 固定，-4 避开 AAAA 坏节点，SNI/证书仍按域名校验 */
 let id=job.id,rip=resolve_cn_ipv4(job.host);
 let resolveArg=rip?(' --resolve '+sq(job.host+':443:'+rip)):'';
 let proxyArg=rip?(' --proxy '+sq('')+' --noproxy '+sq('*')+' -4'):((p.direct&&p.has_cn_dns_rule)?(' --proxy '+sq(p.direct)+' --noproxy '+sq('')):(' --proxy '+sq('')+' --noproxy '+sq('*')));
 return 'curl -q --http1.1 --silent'+proxyArg+resolveArg+' --proto '+sq('=https')+
  ' -A '+sq(UA)+' -H '+sq('Accept: text/html,application/xhtml+xml,application/json,*/*;q=0.8')+
  ' --head --connect-timeout 3 --max-time 6 --retry 1 --retry-delay 1 --output /dev/null'+
  ' --write-out '+sq(PW_FMT)+' '+sq(job.url)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+id+'.meta');
}

function cn_exit_cmd(p){
 /* 同 cn_curl_cmd：真 WAN 直连优先（大陆 DNS 解析 IPv4 + --resolve + -4，不经核心），
  * qq 回显失败再试 3322、ipip（原 4.ipw.cn 已死，空回复），都失败才退回核心 hp-netq-direct 入站兜底 */
 let id='exit-direct';
 let ip1=resolve_cn_ipv4('r.inews.qq.com'),ip2=resolve_cn_ipv4('ip.3322.net'),ip3=resolve_cn_ipv4('myip.ipip.net'),ip4=resolve_cn_ipv4('nstool.netease.com');
 let r1=ip1?(' --resolve '+sq('r.inews.qq.com:443:'+ip1)):'';
 let r2=ip2?(' --resolve '+sq('ip.3322.net:443:'+ip2)):'';
 let r3=ip3?(' --resolve '+sq('myip.ipip.net:443:'+ip3)):'';
 let r4=ip4?(' --resolve '+sq('nstool.netease.com:443:'+ip4)):'';
 let direct='curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' -4';
 let via=(p.direct&&p.has_cn_dns_rule)?('curl -q --http1.1 --silent --proxy '+sq(p.direct)+' --noproxy '+sq('')):null;
 let tail=' --proto '+sq('=https')+' -A '+sq(UA)+' --connect-timeout 3 --max-time 6 --retry 1 --retry-delay 1 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq(PW_FMT)+' ';
 let cmd=direct+r1+tail+sq(CN_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r2+tail+sq(CN_EXIT_FALLBACK)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r3+tail+sq(CN_EXIT_FALLBACK2)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r4+tail+sq(CN_EXIT_FALLBACK3)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; ';
 if(via)cmd+='if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  via+tail+sq(CN_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; ';
 return cmd+'printf " %s\\n" "$rc" >>'+sq(TMP+'/'+id+'.meta');
}

function overseas_exit_cmd(){
 /* 海外出口回显也直连（不经隧道/Worker）：ipinfo 失败依次换备用回显，全失败如实报 */
 let id='exit-proxy';
 let base='curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 3 --max-time 6 --output '+sq(TMP+'/'+id+'.body')+' --write-out '+sq(PW_FMT)+' ';
 return base+sq(PROXY_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; '+
  'if [ "$rc" != "0" ] || ! grep -q '+sq('"ip"')+' '+sq(TMP+'/'+id+'.body')+' 2>/dev/null; then '+
  base+sq(PROXY_EXIT_FALLBACK)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  base+sq(PROXY_EXIT_FALLBACK2)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  base+sq(PROXY_EXIT_FALLBACK3)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'printf " %s
" "$rc" >>'+sq(TMP+'/'+id+'.meta');
}

function fg_real_cmd(job){
 /* 海外三站：真测卡片自己的实际地址，经当前出站专用 SOCKS 入站
  * (hp-netq-proxy，生成器强制 route.final)。每站只发 1 个 HEAD：
  * 不重试、不换址、不回退直连，每轮最多扣 3 次 Worker 额度。
  * 入站不存在时直接写失败 meta，不发任何请求。 */
 let id='fr_'+job.id;
 let meta=sq(TMP+'/'+id+'.meta');
 if(!job.proxy)
  return 'printf "000 0 0 7\n" >'+meta;
 let base='curl -q --http1.1 --silent --head --proxy '+sq(job.proxy)+' --noproxy '+sq('')+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 3 --max-time 5 --output /dev/null'+
  ' --write-out '+sq(PW_FMT)+' ';
 return base+sq(job.url)+' >'+meta+' 2>/dev/null; printf " %s\n" "$?" >>'+meta;
}
function parse_cn_job(job){
 let r=pw_meta(job.id);
 return {
  id:job.id,name:job.name,url:job.url,status:r.code,rc:r.rc,checked:time(),
  group:'国内直连',outbound:'direct-out',
  ms:r.ms,hs:r.hs,
  state:r.ok?'pass':r.rc==28?'timeout':'failed',
  reason:r.ok?('国内直连可达 (HTTP '+r.code+') · 请求往返 '+r.ms+' ms · 首次握手 '+r.hs+' ms'):('直连失败：'+pw_rc_text(r.rc))
 };
}

function parse_cn_exit(){
 let id='exit-direct';
 let body=trim(readfile(TMP+'/'+id+'.body')||'');
 let t=pw_meta(id),code=t.code,rc=t.rc,ms=t.ms;
 let ip=null,colo='直连';
 let j=hp_json(body);
 if(type(j)=='object'&&valid_ip(j.ip)){
  ip=j.ip;
  let region=trim((j.province||'')+(j.isp||''));
  if(length(region))colo=region;
 }else if(valid_ip(body)){
  ip=body;
 }else{
  let im=match(body,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(im&&valid_ip(im[1]))ip=im[1];
  if(!ip){let dm=match(body,/-([0-9]{1,3})-([0-9]{1,3})-([0-9]{1,3})-([0-9]{1,3})\.nstool\.netease\.com/);if(dm){let dip=dm[1]+'.'+dm[2]+'.'+dm[3]+'.'+dm[4];if(valid_ip(dip))ip=dip;}}
 }
 let pass=rc==0&&code>=200&&code<400&&!!ip;
 return {
  id:id,name:'国内直连出口',url:CN_EXIT_URL,status:code,rc:rc,checked:time(),
  ip:ip,loc:ip?'CN':null,colo:ip?colo:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  hs:pass?t.hs:null,
  reason:pass?('国内直连公网出口 ('+colo+') · 请求往返 '+ms+' ms · 首次握手 '+t.hs+' ms'):('国内出口回显失败：'+pw_rc_text(rc))
 };
}

function parse_overseas_exit(measure){
 let id='exit-proxy';
 let body=readfile(TMP+'/'+id+'.body')||'';
 let t=pw_meta(id),code=t.code,rc=t.rc,ms=t.ms;
 let j=hp_json(body),ip=null,loc=null,colo=null,org=null,src='ipinfo';
 if(valid_ip(j.ip)){
  ip=j.ip;
  loc=match(''+(j.country_code||j.country||''),/^[A-Z][A-Z]$/)?(j.country_code||j.country):null;
  colo=length(''+(j.city||''))?substr(''+j.city,0,40):null;
  org=length(''+(j.org||''))?substr(''+j.org,0,80):null;
 }else if(valid_ip(trim(body))){
  src='plain';ip=trim(body);
 }else{
  src='cloudflare';
  let ipm=match(body,/(^|\n)ip=([^\r\n]+)/);ip=ipm?trim(ipm[2]):null;
  let lm=match(body,/(^|\n)loc=([A-Z]{2})(\r|\n|$)/),cm=match(body,/(^|\n)colo=([A-Z]{3,4})(\r|\n|$)/);
  loc=lm?lm[2]:null;colo=cm?cm[2]:null;
 }
 let okIp=valid_ip(ip)?ip:null;
 let pass=rc==0&&code==200&&!!okIp,dc=is_dc_org(org);
 let kind=dc===true?'机房/数据中心 IP（不是住宅）':dc===false?'非常见机房网段（ISP/住宅类，纯净度要另查）':'';
 return {
  id:id,name:'公共直连出口（回显不经出站，不扣10W）',url:src=='ipinfo'?PROXY_EXIT_URL:PROXY_EXIT_FALLBACK,status:code,rc:rc,checked:time(),
  ip:okIp,loc:okIp?loc:null,colo:okIp?colo:null,org:okIp?org:null,dc:okIp?dc:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  hs:pass?t.hs:null,
  reason:pass?('公共直连出口 IP（回显直连不经出站，不扣10W） '+okIp+(org?' · '+org:'')+(length(kind)?' · '+kind:'')+' · 请求往返 '+ms+' ms · 首次握手 '+t.hs+' ms'):('公共直连出口回显失败：'+pw_rc_text(rc)+' · 回显直连，不扣10W')
 };
}

function parse_fg_job(job,real){
 let via=job.active||'';
 let viaNote=(via&&via!=job.outbound)?(' → '+via):'';
 let quotaNote=' · Passwall同款实际站点经当前出站真测，本轮最多扣3次10W';
 let out={
  id:job.id,name:job.name,url:job.url,
  status:real.code,rc:real.rc,checked:time(),
  ms:real.ok?real.ms:null,hs:real.ok?real.hs:null,
  group:job.badge,outbound:job.outbound,via:via,
  measure_mode:job.measure_mode,quota_per_run:job.quota_per_run,
  state:real.ok?'pass':(real.rc==28)?'timeout':'failed',
  reason:real.ok?('实际站点经当前出站可达 (HTTP '+real.code+') · 请求往返 '+real.ms+' ms · 首次握手 '+real.hs+' ms · ['+job.badge+']'+quotaNote)
   :('实际站点经当前出站失败：'+pw_rc_text(real.rc)+' · ['+job.badge+']'+quotaNote+'（如实显示，不回退直连）')
 };
 return out;
}

function hp_identity(ctx,p){let m=measure_info(p,ctx);return ctx.config_id+'|'+ctx.final_tag+'|'+m.mode+'|'+m.tag;}
function status_identity(j,ctx,p){return j.node&&j.node.ok&&ctx.ok&&j.node_key==hp_identity(ctx,p);}

function read_status(){
 let j=hp_json(readfile(RESULT)),load=hp_load_context(),p=paths(load.h),ctx=load.ctx;
 let measure=measure_info(p,ctx),targets=measure_targets(measure);
 if(!j.schema)j={schema:1,direct:empty_rows(CN,'等待直连实测',null),proxy:empty_rows(FG,'等待海外实测（'+measure.label+'）',targets),exits:[empty_exit('direct'),empty_exit('proxy',measure)]};
 if(length(j.direct||[])!=length(CN)||(j.direct&&j.direct[0]&&j.direct[0].id!='aliyun'))
  j.direct=empty_rows(CN,'已切换 Passwall 同款4站，点击立即全量测速',null);
 if(length(j.proxy||[])!=length(FG))
  j.proxy=empty_rows(FG,'已切换 Passwall 同款4站，点击立即全量测速（'+measure.label+'）',targets);
 if(!status_identity(j,ctx,p)&&ctx.ok){
  j.proxy=empty_rows(FG,'配置或测速路径已更新，点击立即全量测速（'+measure.label+'）',targets);
  if(j.exits)j.exits=map(j.exits,(r)=>r.id=='exit-proxy'?empty_exit('proxy',measure):r);
 }
 j.measure=measure;
 j.node=hp_public(ctx);
 j.dash=(load.h&&load.h.dash)?load.h.dash:null;
 delete j.node_key;
 j.now=time();
 j.ready=p.ok;
 j.reason=!p.ok?p.reason:'';
 let pid=trim(readfile(TMP+'/lock/pid')||''),lock=stat(TMP+'/lock');
 j.running=!!(match(pid,/^[0-9]+$/)&&stat('/proc/'+pid)&&lock&&time()-lock.mtime<50);
 j.summary=summary(j.proxy||[],ctx,p);
 j.interval=30;
 j.stale_after=540;
 return j;
}

function with_history(r,oldList){
 let old=null;
 for(let x in oldList||[])if(x.id==r.id)old=x;
 r.history=slice(old?old.history||[]:[],0);
 push(r.history,{state:r.state,ms:r.ms,checked:r.checked});
 r.history=slice(r.history,-8);
 return r;
}

function run_batch(){
 mkdir(TMP,0700);
 let before=hp_load_context(),h=before.h,ctx=before.ctx,p=paths(h),prev=hp_json(readfile(RESULT));
 if(!p.ok){print(p.reason+'\n');return;}
 let measure=measure_info(p,ctx);
 let reuse=status_identity(prev,ctx,p);
 let script=[
  '#!/bin/sh','umask 077','PIDS=""',
  'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; }',
  'trap cleanup EXIT',"trap 'exit 130' INT","trap 'exit 143' TERM"
 ];
 let cnJobs=[];
 for(let t in CN){
  let j={id:t[0],name:t[1],url:t[2],expected:t[3],host:t[4]};
  push(cnJobs,j);
  unlink(TMP+'/'+j.id+'.body');unlink(TMP+'/'+j.id+'.meta');
  push(script,'( '+cn_curl_cmd(j,p)+' ) & PIDS="$PIDS $!"');
 }
 unlink(TMP+'/exit-direct.body');unlink(TMP+'/exit-direct.meta');
 push(script,'( '+cn_exit_cmd(p)+' ) & PIDS="$PIDS $!"');

 let fgJobs=[];
 {
  /* 海外三站：每张卡真测自己的实际地址，经当前出站 SOCKS。
   * 每站 1 个 HEAD，每轮最多扣 3 次 Worker 额度。 */
  for(let t in FG){
   let hm=match(t[2],/^https:\/\/([^\/:]+)/);
   let j={id:t[0],name:t[1],url:t[2],urls:[t[2]],host:hm?lc(hm[1]):'',proxy:p.proxy,outbound:measure.tag,badge:measure.label,
    active:ctx.ok?(ctx.active_tag||ctx.final_tag):'当前出站不可用',
    measure_mode:measure.mode,quota_per_run:measure.quota_per_run};
   push(fgJobs,j);
   unlink(TMP+'/fr_'+j.id+'.meta');
   push(script,'( '+fg_real_cmd(j)+' ) & PIDS="$PIDS $!"');
  }
  unlink(TMP+'/exit-proxy.body');unlink(TMP+'/exit-proxy.meta');
  push(script,'( '+overseas_exit_cmd()+' ) & PIDS="$PIDS $!"');
 }
 push(script,'wait; PIDS=""');
 writefile(TMP+'/batch.sh',join('\n',script)+'\n');
 system('sh '+sq(TMP+'/batch.sh'),16000);
 unlink(TMP+'/batch.sh');
 let directRows=map(cnJobs,(j)=>with_history(parse_cn_job(j),prev.direct));
 let exDirect=with_history(parse_cn_exit(),prev.exits);
 let fgRows=map(fgJobs,(j)=>with_history(parse_fg_job(j,pw_meta('fr_'+j.id)),reuse?prev.proxy:[]));
 let exProxy=with_history(parse_overseas_exit(measure),reuse?prev.exits:[]);

 let out={
  schema:1,ts:time(),now:time(),
  node:hp_public(ctx),
  node_key:ctx.ok?hp_identity(ctx,p):null,
  measure:measure,
  direct:directRows,
  proxy:fgRows,
  exits:[exDirect,exProxy]
 };
 writefile(RESULT+'.tmp',sprintf('%J',out));
 rename(RESULT+'.tmp',RESULT);
}

let cmd=ARGV[0];
if(cmd=='run'){try{run_batch();}catch(e){writefile(TMP+'/last-error.txt',''+e);print('测速后端异常：'+e+'\n');}}
else if(cmd=='status'){
 try{print(sprintf('%J',read_status())+'\n');}
 catch(e){print(sprintf('%J',{schema:1,now:time(),ready:false,reason:'后端异常：'+substr(''+e,0,160),node:{ok:false,reason:'后端异常：'+substr(''+e,0,160)},direct:[],proxy:[],exits:[]})+'\n');}
}
else exit(2);
__HP_NETQ_NETQ_UC__
  cat > "$WORK/hp-netq.sh" <<'__HP_NETQ_NETQ_SH__'
#!/bin/sh
# Only two browser-exposed operations; all endpoints are compiled-in constants.
set -eu
umask 077
D=/tmp/homeproxy-netq
UC=/etc/homeproxy/scripts/hp-netq.uc
mkdir -p "$D"
case "${1:-status}" in
  status) exec ucode "$UC" status ;;
  start)
    now=$(date +%s); last=$(cat "$D/last-start" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if ! mkdir "$D/lock" 2>/dev/null; then
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      case "$pid" in ''|*[!0-9]*)
        lock_age=$((now - $(stat -c %Y "$D/lock" 2>/dev/null || echo "$now")))
        if [ "$lock_age" -lt 15 ]; then echo '正在实时测速中…'; exit 0; fi
        ;;
      esac
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo '正在实时测速中…'; exit 0; fi
      mkdir "$D/reaping" 2>/dev/null || { echo '正在实时测速中…'; exit 0; }
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then rmdir "$D/reaping"; echo '正在实时测速中…'; exit 0; fi
      if mv "$D/lock" "$D/stale.$$" 2>/dev/null; then rm -f "$D/stale.$$/pid"; rmdir "$D/stale.$$" 2>/dev/null || :; fi
      mkdir "$D/lock" 2>/dev/null || { rmdir "$D/reaping"; echo '正在实时测速中…'; exit 0; }
      rmdir "$D/reaping"
    fi
    if [ "$((now-last))" -lt 3 ]; then rmdir "$D/lock"; echo '刚刚已发起测速，正在读取结果…'; exit 0; fi
    date +%s > "$D/last-start"
    /etc/homeproxy/scripts/hp-netq-worker.sh >"$D/worker.log" 2>&1 &
    echo '已启动实时测速：国内 1 站强制直连 + 海外 3 站Passwall同款实际站点经当前出站真测（每轮最多扣3次10W，失败如实显示）+ 两路出口 IP。'
    ;;
  *) echo '用法：hp-netq.sh [status|start]' >&2; exit 2 ;;
esac
__HP_NETQ_NETQ_SH__
  cat > "$WORK/hp-netq-worker.sh" <<'__HP_NETQ_WORKER_SH__'
#!/bin/sh
# Internal job runner; NOT listed in browser file.exec ACL.
umask 077
D=/tmp/homeproxy-netq
[ -d "$D/lock" ] || exit 1
echo $$ > "$D/lock/pid"
trap 'rm -f "$D/lock/pid"; rmdir "$D/lock" 2>/dev/null || :' EXIT
timeout 30 ucode /etc/homeproxy/scripts/hp-netq.uc run
__HP_NETQ_WORKER_SH__
  cat > "$WORK/homeproxy-netq.js" <<'__HP_NETQ_NETQ_JS__'
'use strict';
'require baseclass';
'require fs';
'require poll';

/* Client page only. Aliyun strictly direct; Google/GitHub/YouTube probe
 * their real URLs through the current outbound SOCKS (one HEAD each, at
 * most 3 Worker requests per manual round). Manual only like Passwall:
 * page open does not auto-probe; status poll only reads cached results. */
const SCRIPT='/etc/homeproxy/scripts/hp-netq.sh';
const SITES=[['aliyun','阿里云'],['google','Google'],['github','GitHub'],['youtube','YouTube']];
const ICON={
 aliyun:['#f76e05','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M4 7l5-2v14l-5-2zm16 0l-5-2v14l5-2zM9 11h6v2H9z"/></svg>'],
 google:['#fff','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#4285f4" d="M21.6 12.2c0-.7-.1-1.4-.2-2H12v3.9h5.4a4.6 4.6 0 0 1-2 3v2.6h3.2c1.9-1.8 3-4.4 3-7.5z"/><path fill="#34a853" d="M12 22c2.7 0 5-.9 6.6-2.4l-3.2-2.6c-.9.6-2 1-3.4 1a6 6 0 0 1-5.7-4.1H3.1v2.6A10 10 0 0 0 12 22z"/><path fill="#fbbc05" d="M6.3 13.9a6 6 0 0 1 0-3.8V7.5H3.1a10 10 0 0 0 0 9z"/><path fill="#ea4335" d="M12 6c1.5 0 2.9.5 3.9 1.5l2.9-2.9A10 10 0 0 0 3.1 7.5l3.2 2.6A6 6 0 0 1 12 6z"/></svg>'],
 github:['#24292f','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M12 2a10 10 0 0 0-3.2 19.5c.5.1.7-.2.7-.5v-1.7c-2.8.6-3.4-1.2-3.4-1.2a2.7 2.7 0 0 0-1.1-1.5c-.9-.6.1-.6.1-.6a2.1 2.1 0 0 1 1.6 1 2.2 2.2 0 0 0 3 .9 2.2 2.2 0 0 1 .6-1.4c-2.2-.3-4.6-1.1-4.6-5a3.9 3.9 0 0 1 1-2.7 3.6 3.6 0 0 1 .1-2.6s.8-.3 2.8 1a9.4 9.4 0 0 1 5 0c2-1.3 2.8-1 2.8-1a3.6 3.6 0 0 1 .1 2.6 3.9 3.9 0 0 1 1 2.7c0 3.9-2.4 4.7-4.6 5a2.4 2.4 0 0 1 .7 1.9V21c0 .3.2.6.7.5A10 10 0 0 0 12 2z"/></svg>'],
 youtube:['#ff0000','<svg viewBox="0 0 24 24" width="24" height="24"><rect x="2" y="5" width="20" height="14" rx="4" fill="#fff" opacity=".22"/><path fill="#fff" d="M10 8.5v7l6-3.5z"/></svg>']
};
function el(tag,cls,text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!=null)n.textContent=text;return n;}
const CSS=`
.hp-netq{margin:14px 0 20px;padding:16px;min-width:0;border:1px solid #88bde5;border-radius:22px;background:linear-gradient(145deg,#ffffffb8,#d8ebfc86);box-shadow:inset 0 1px 1px #fff,0 5px 0 #739fbb22,0 8px 18px #275e8420;color:#203951}
.hp-netq *{box-sizing:border-box}.hp-netq-head{display:flex;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:12px}.hp-netq-head h3{font-size:15px;margin:0 auto 0 0;color:#166aab}.hp-netq button,.hp-netq a.hp-netq-btn,.hp-netq-path{font:inherit;border:1px solid #409cdd;border-radius:999px;padding:7px 16px;background:linear-gradient(#f8fcff,#d5eafa);color:#176ca9;box-shadow:inset 0 1px 1px #fff,0 3px 5px #22639429;text-decoration:none}.hp-netq button,.hp-netq a.hp-netq-btn{cursor:pointer;font-size:12px;font-weight:600}.hp-netq button:focus-visible,.hp-netq a.hp-netq-btn:focus-visible{outline:2px solid #ed9a2b;outline-offset:3px}.hp-netq-head label{font-size:12px;display:flex;gap:5px;align-items:center}
.hp-netq-path{display:block;font-size:12px;margin:10px 0;overflow-wrap:anywhere;line-height:1.7}.hp-netq-group{font-size:12px;color:#337cad;font-weight:600;margin:14px 4px 8px}.hp-netq-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:10px}.hp-netq .hp-netq-card{display:flex;min-width:0;min-height:72px;align-items:center;justify-content:space-between;gap:8px;border-radius:999px;padding:12px 18px;text-align:left;border:1px solid #81b4df;background:linear-gradient(145deg,#f9fcff,#cfe4f6);box-shadow:inset 0 1px 2px #fff,0 4px 0 #789fbb35,0 7px 12px #285b8020;color:inherit}.hp-netq .hp-netq-card.selected{border-color:#009d98;background:linear-gradient(140deg,#e8fff9,#9edfd4);box-shadow:inset 0 1px 2px #fff,0 4px 0 #008c7650,0 8px 14px #00847730}.hp-netq-card>span{min-width:0}.hp-netq-card strong{overflow-wrap:anywhere;font-size:13px}.hp-netq-card small{display:block;font-size:10px;color:#627b8b;margin-top:4px}.hp-netq-card b{font-size:19px;white-space:nowrap}.hp-netq-card i{font-style:normal;font-size:11px;margin-left:3px}.hp-netq-card .good{color:#009e7c}.hp-netq-card .warn{color:#c58117}.hp-netq-card .bad{color:#df4767}.hp-netq-card .muted{color:#71869a;font-size:12px}.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}.hp-netq-exits .hp-netq-card{flex-wrap:wrap}.hp-netq-ip{font-size:14px;font-weight:700;overflow-wrap:anywhere;flex:1 0 100%;font-family:monospace;color:#2571a6}.hp-netq-feedback,.hp-netq-summary{font-size:12px;line-height:1.7;margin:10px 4px;overflow-wrap:anywhere}.hp-netq details{margin-top:15px;border-top:1px solid #7aa6bd55;padding-top:10px;font-size:12px;line-height:1.8}.hp-netq summary{cursor:pointer;color:#237fb1}.hp-netq-detail{margin-top:8px;white-space:pre-wrap;overflow-wrap:anywhere;font-family:inherit}.hp-netq .hp-netq-note{color:#5b7689}.hp-netq button:disabled{opacity:.6;cursor:wait}
html[data-hp-mode="teal"] .hp-netq{background:linear-gradient(145deg,#073f43,#075e57);border-color:#6fcab3;color:#ecfff7}html[data-hp-mode="teal"] .hp-netq .hp-netq-card{background:linear-gradient(145deg,#0c595b,#087665);border-color:#6fcab3;color:#edfff8}html[data-hp-mode="teal"] .hp-netq .hp-netq-card.selected{background:linear-gradient(145deg,#168d78,#26a68c)}html[data-hp-mode="teal"] .hp-netq .hp-netq-path,html[data-hp-mode="teal"] .hp-netq a.hp-netq-btn,html[data-hp-mode="teal"] .hp-netq button{background:#07584d;color:#c7fff1;border-color:#6fcab3}html[data-hp-mode="teal"] .hp-netq h3,html[data-hp-mode="teal"] .hp-netq .hp-netq-group,html[data-hp-mode="teal"] .hp-netq summary,html[data-hp-mode="teal"] .hp-netq .hp-netq-ip{color:#c3f8ee}html[data-hp-mode="teal"] .hp-netq .good{color:#6dffc2}html[data-hp-mode="teal"] .hp-netq .warn{color:#ffd375}html[data-hp-mode="teal"] .hp-netq .bad{color:#ffa1b4}html[data-hp-mode="teal"] .hp-netq small,html[data-hp-mode="teal"] .hp-netq .hp-netq-note,html[data-hp-mode="teal"] .hp-netq .muted{color:#c1dbd4}
@media(max-width:600px){.hp-netq{padding:12px}.hp-netq-grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.hp-netq .hp-netq-exits{grid-template-columns:1fr}.hp-netq .hp-netq-card{padding:10px;gap:5px}.hp-netq-card b{font-size:17px}.hp-netq-head{align-items:flex-start}.hp-netq-head h3{flex-basis:100%}}
`;
const FLAG_SVG={
CN:'<rect width="30" height="20" fill="#de2910"/><polygon points="6,3 7.2,6.6 11,6.6 8,8.8 9.1,12.4 6,10.2 2.9,12.4 4,8.8 1,6.6 4.8,6.6" fill="#ffde00"/>',
HK:'<rect width="30" height="20" fill="#de2910"/><circle cx="15" cy="10" r="4.6" fill="#fff"/>',
TW:'<rect width="30" height="20" fill="#fe0000"/><rect width="15" height="10" fill="#000095"/><circle cx="7.5" cy="5" r="3" fill="#fff"/>',
JP:'<rect width="30" height="20" fill="#fff"/><circle cx="15" cy="10" r="6" fill="#bc002d"/>',
SG:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="10" fill="#ef3340"/><circle cx="7" cy="5" r="3.2" fill="#fff"/><circle cx="8.3" cy="5" r="3" fill="#ef3340"/>',
KR:'<rect width="30" height="20" fill="#fff"/><path d="M9 10a6 6 0 0 1 12 0z" fill="#cd2e3a"/><path d="M9 10a6 6 0 0 0 12 0z" fill="#0047a0"/><path d="M3 3h5M3 5h5M22 15h5M22 17h5" stroke="#000" stroke-width="1"/>',
US:'<rect width="30" height="20" fill="#fff"/><path d="M0 1.5h30M0 4.6h30M0 7.7h30M0 10.8h30M0 13.9h30M0 17h30M0 20h30" stroke="#b22234" stroke-width="1.54"/><rect width="13" height="10.8" fill="#3c3b6e"/>',
GB:'<rect width="30" height="20" fill="#012169"/><path d="M0 0L30 20M30 0L0 20" stroke="#fff" stroke-width="4"/><path d="M0 0L30 20M30 0L0 20" stroke="#c8102e" stroke-width="1.6"/><path d="M15 0V20M0 10H30" stroke="#fff" stroke-width="6"/><path d="M15 0V20M0 10H30" stroke="#c8102e" stroke-width="3.6"/>',
DE:'<rect width="30" height="20" fill="#ffce00"/><rect width="30" height="6.7" fill="#000"/><rect y="6.7" width="30" height="6.7" fill="#dd0000"/>',
FR:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#0055a4"/><rect x="20" width="10" height="20" fill="#ef4135"/>',
NL:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ae1c28"/><rect y="13.3" width="30" height="6.7" fill="#21468b"/>',
RU:'<rect width="30" height="20" fill="#fff"/><rect y="6.7" width="30" height="6.7" fill="#0039a6"/><rect y="13.3" width="30" height="6.7" fill="#d52b1e"/>',
CA:'<rect width="30" height="20" fill="#fff"/><rect width="7.5" height="20" fill="#d52b1e"/><rect x="22.5" width="7.5" height="20" fill="#d52b1e"/><path d="M15 4l1.6 4 3-1-1 4.5 2 .5-4.6 4.2.4 2.8h-2.8l.4-2.8-4.6-4.2 2-.5-1-4.5 3 1z" fill="#d52b1e"/>',
AU:'<rect width="30" height="20" fill="#00008b"/><circle cx="22" cy="13" r="2.2" fill="#fff"/><circle cx="22" cy="5" r="1.2" fill="#fff"/><circle cx="26" cy="9" r="1.2" fill="#fff"/><path d="M0 0h13v8H0z" fill="#012169"/><path d="M0 0L13 8M13 0L0 8" stroke="#fff" stroke-width="1.6"/><path d="M6.5 0V8M0 4H13" stroke="#c8102e" stroke-width="2"/>',
IN:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ff9933"/><rect y="13.3" width="30" height="6.7" fill="#138808"/><circle cx="15" cy="10" r="2.4" fill="none" stroke="#000080" stroke-width=".8"/>',
IT:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#009246"/><rect x="20" width="10" height="20" fill="#ce2b37"/>',
ES:'<rect width="30" height="20" fill="#aa151b"/><rect y="5" width="30" height="10" fill="#f1bf00"/>',
VN:'<rect width="30" height="20" fill="#da251d"/><polygon points="15,4 16.8,9 22,9 17.8,12 19.4,17 15,14 10.6,17 12.2,12 8,9 13.2,9" fill="#ff0"/>',
TH:'<rect width="30" height="20" fill="#a51931"/><rect y="3.3" width="30" height="13.4" fill="#f4f5f8"/><rect y="6.7" width="30" height="6.6" fill="#2d2a4a"/>',
MY:'<rect width="30" height="20" fill="#cc0001"/><path d="M0 2.9h30M0 8.6h30M0 14.3h30" stroke="#fff" stroke-width="1.4"/><rect width="15" height="11" fill="#010066"/><circle cx="6.4" cy="5.5" r="3" fill="#fc0"/>',
BR:'<rect width="30" height="20" fill="#009c3b"/><polygon points="15,2.5 27,10 15,17.5 3,10" fill="#ffdf00"/><circle cx="15" cy="10" r="4" fill="#002776"/>',
TR:'<rect width="30" height="20" fill="#e30a17"/><circle cx="11" cy="10" r="4.6" fill="#fff"/><circle cx="12.3" cy="10" r="3.7" fill="#e30a17"/>'
};
function flag(code){
 const c=String(code||'').toUpperCase(),w=el('span','hp-flag');
 if(FLAG_SVG[c]){w.innerHTML='<svg viewBox="0 0 30 20" width="24" height="16" role="img" aria-label="'+c+'">'+FLAG_SVG[c]+'</svg>';}
 else w.textContent=/^[A-Z]{2}$/.test(c)?c:'—';
 if(!FLAG_SVG[c])w.classList.add('code');
 return w;
}
const CSS2=`
.hp-netq .hp-netq-ip{display:flex;align-items:center;gap:6px;flex-wrap:wrap;width:100%;font-size:12px;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.hp-flag{display:inline-flex;align-items:center;line-height:0}.hp-flag svg{border-radius:3px;box-shadow:0 0 0 1px #0003}
.hp-flag.code{font:700 11px/1 ui-monospace,monospace;padding:3px 6px;border-radius:999px;background:#2d86d229;border:1px solid #2d86d266}
.hp-netq-card.hp-site{display:flex;align-items:center;gap:10px;text-align:left}
.hp-ico{flex:none;width:28px;height:28px;border-radius:8px;color:#fff;font:700 12px/28px system-ui,sans-serif;text-align:center;overflow:hidden;display:inline-flex;align-items:center;justify-content:center}.hp-ico svg{display:block;width:24px;height:24px}
.hp-mid{flex:1;min-width:0;display:flex;flex-direction:column;gap:4px}.hp-netq .hp-mid strong{font-size:14px;white-space:normal;overflow-wrap:anywhere;line-height:1.15}
.hp-grp{font-size:11px;line-height:1.3;color:#2b6f9e;white-space:normal;overflow:visible;text-overflow:clip;overflow-wrap:anywhere;word-break:normal}
html[data-hp-mode="teal"] .hp-grp{color:#a8f0df}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(215px,1fr))}
.hp-netq .hp-dots{display:flex;gap:3px}.hp-netq .hp-dots i{display:block;flex:none;width:8px;height:8px;min-width:8px;border-radius:50%;background:#d5dde6;font-size:0;padding:0;margin:0}.hp-netq .hp-dots i.g{background:#1f9d62}.hp-netq .hp-dots i.w{background:#e79a0c}.hp-netq .hp-dots i.b,.hp-netq .hp-dots i.f{background:#e5484d}
.hp-netq .hp-val{flex:none;display:flex;align-items:baseline;gap:2px;font-variant-numeric:tabular-nums}.hp-netq .hp-val b{font-size:17px}.hp-netq .hp-val i{font-style:normal;font-size:11px;opacity:.75;width:auto;height:auto}
.hp-val b.good{color:#0a9d58}.hp-val b.blue{color:#2d6cdf}.hp-val b.warn{color:#c98a0a}.hp-val b.bad{color:#e5484d}.hp-val b.muted{color:#7a8794}
/* HP_LAYOUT_FIX: netq full width outside status_bar; toggle stays in status row; sidebar-proof */
.hp-netq{width:100%;max-width:100%;flex:1 1 100%;clear:both;box-sizing:border-box}
#status_bar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;width:100%;box-sizing:border-box}
#status_bar #service_status{flex:1 1 auto;min-width:0}
#hp-mode-toggle.hp-instatus,#hp-mode-toggle.hp-fixed{position:static!important;float:none!important;transform:none!important;flex:none!important;margin:0 0 0 auto!important}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr))}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(min(215px,100%),1fr))}
.hp-netq{margin-bottom:16px}.hp-netq .hp-netq-note{padding-bottom:0;margin-bottom:0}
html body #maincontent{padding-bottom:24px}
/* HP_PASSWALL4: Passwall status 4 cards in one row (Aliyun/Google/GitHub/YouTube) */
.hp-netq .hp-netq-pw{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px}
.hp-netq .hp-netq-cn,.hp-netq .hp-netq-fg{display:contents}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}
.hp-netq .hp-netq-card{min-height:56px;padding:8px 12px}.hp-netq .hp-ico{width:28px;height:28px}
@media(max-width:899px){.hp-netq .hp-netq-pw{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media(max-width:560px){.hp-netq .hp-netq-pw,.hp-netq .hp-netq-exits{grid-template-columns:1fr}}
.hp-netq .hp-netq-card{height:100%}
`;
function attach(root){
 if(!root||root.querySelector('.hp-netq'))return;
 if(!document.getElementById('hp-netq-css')){const style=el('style');style.id='hp-netq-css';style.textContent=CSS+CSS2;document.head.appendChild(style);}
 const box=el('section','hp-netq');box.setAttribute('aria-label','HomeProxy 实时网络质量检测');
 const head=el('div','hp-netq-head'),title=el('h3','','网络质量 · Passwall同款4站真延迟（海外经当前出站·每轮最多扣3次）'),start=el('button','','立即全量测速'),dash=el('a','hp-netq-btn','分组面板 (:9096)');
 start.type='button';dash.target='_blank';dash.rel='noopener noreferrer';
 dash.href='http://'+(window.location.hostname||'10.0.0.1')+':9096/dashboard/#/groups';
 head.append(title,start,dash); /* HP_UI_FIX: no 30s auto-refresh checkbox, manual only */
 const feedback=el('div','hp-netq-feedback','正在读取核心状态与当前出站真测路径…');feedback.setAttribute('role','status');
 const path=el('div','hp-netq-path','正在读取主出站与海外测速路径…'),summary=el('p','hp-netq-summary');
 const exits=el('div','hp-netq-grid hp-netq-exits'),cn=el('div','hp-netq-cn'),fg=el('div','hp-netq-fg'),pw=el('div','hp-netq-pw');pw.append(cn,fg);
 const details=el('details'),detailTitle=el('summary','','检测详情 / 海外测速路径与请求额度口径'),detail=el('pre','hp-netq-detail');
 const note=el('p','hp-netq-note','Passwall 状态页同款 4 张卡：阿里云（国内直连）+ Google/GitHub/YouTube（海外经当前出站 SOCKS 真测），每张真测自己的实际地址，代表当前出口真通。海外每站只发 1 个 HEAD、不重试，每轮最多扣 3 次 10W 请求额度（当前节点不是 CF Worker 时不扣）。和 Passwall 一样只点测：打开页面不自动测、不定时测，闲置每天扣 0 次；状态每 3 秒只读缓存结果。延迟按 Passwall 算法：HEAD 请求，延迟=首字节时间-握手完成时间，握手另列。');
 details.append(detailTitle,detail,note);
 const fgTitle=el('div','hp-netq-group','Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）');
 box.append(head,feedback,path,exits,summary,fgTitle,pw,details);
 const stEl=root.querySelector('#status_bar')||root.querySelector('#service_status');const anchor=(stEl&&stEl.closest&&stEl.closest('#hp-mainfront'))||stEl;if(anchor)anchor.after(box);else root.prepend(box); /* HP_LAYOUT_FIX: netq outside status_bar; status merged into mainfront panel, netq after panel */
 let data={},selected='',lastSig='',reading=false,pending=false,lastStart=0,autoTried=false;
 function siteCard(r,isOverseas){
  const c=el('button','hp-netq-card hp-site'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const ic=ICON[r.id]||['#657080',String(r.name||'?').slice(0,1)],badge=el('span','hp-ico');if(String(ic[1]).startsWith('<svg'))badge.innerHTML=ic[1];else badge.textContent=ic[1];badge.style.background=ic[0];
  const stale=r.checked&&data.now-r.checked>540,valid=r.ms!=null&&Number.isFinite(Number(r.ms));
  const dots=el('span','hp-dots'),hist=(r.history||[]).slice(-8);
  for(let k=0;k<8;k++){const h=hist[k],d=el('i',!h?'e':h.state!=='pass'?'f':Number(h.ms)<=120?'g':Number(h.ms)<=400?'w':'b');d.title=h?(h.state==='pass'?h.ms+' ms':'失败'):'未取得样本';dots.appendChild(d);}
  const mid=el('span','hp-mid'),nm=el('strong','',r.name);
  const grpText=isOverseas?'':'强制直连'; /* HP_REBUILD_V2 PassWall style: overseas icon+latency+dots only */
  const grp=el('span','hp-grp',grpText+(r.via&&r.via!==r.outbound?' → '+r.via:''));
  mid.append(nm,grp,dots);
  const level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=250?'blue':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  const word={restricted:'受限',http:'HTTP '+r.status,timeout:'超时',failed:'失败',unknown:'待测',invalid:'无效'}[r.state];
  const val=el('span','hp-val');if(r.state==='pass'&&valid){val.append(el('b',level,String(r.ms)),el('i','','ms'));}else val.append(el('b',level,word||'待测'));
  if(r.state==='restricted'&&valid)val.append(el('i','',' '+r.ms+'ms'));
  c.append(badge,mid,val);
  c.title=(stale?'历史样本\n':'')+(r.group?'测速分组：'+r.group+(r.outbound?' ('+r.outbound+')':'')+'\n':'')+(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function card(r,isExit){
  const c=el('button','hp-netq-card'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const left=el('span'),status={pass:'实测可达'+(r.org?' · '+(r.dc===true?'机房 IP · ':r.dc===false?'非机房 · ':'')+r.org:(r.colo?' · '+r.colo:'')),restricted:'网站受限 · HTTP '+r.status,http:'HTTP '+r.status,timeout:'超时',failed:'连接失败',unknown:'待实测',invalid:'出口回显无效'}[r.state]||'待实测';
  const stale=r.checked&&data.now-r.checked>540;
  left.append(el('strong','',r.name),el('small','',(stale?'历史 · ':'')+status));
  const value=el('span'),valid=r.ms!=null&&Number.isFinite(Number(r.ms)),level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=250?'blue':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  value.append(el('b',level,valid?String(r.ms):'—'),el('i','','ms'));c.append(left,value);
  if(isExit){const ipb=el('span','hp-netq-ip');if(r.ip){if(r.loc)ipb.append(flag(r.loc),el('span','',r.loc+(r.colo?' · '+r.colo:'')));ipb.append(el('b','',r.ip));}else ipb.textContent=r.state==='unknown'?'出口 IP 待实测':'出口 IP 未取到：'+(r.reason||'检测失败');c.append(ipb);}
  c.title=(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function draw(){
  start.disabled=pending||!!data.running;
  const measure=data.measure||{};
  start.textContent=(pending||data.running)?'正在全量实测…':'立即全量测速（海外经当前出站·每轮最多扣3次）';
  fgTitle.textContent='Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）';
  const node=data.node||{};
  /* 面板端口 = 核心 api 服务端口（默认 9096）。node.port 是只听本机的 Clash API（面板端口 +1），局域网打不开，不能当面板地址 */
  const dsh=data.dash||{},dport=dsh.port||9096;dash.href='http://'+(window.location.hostname||'10.0.0.1')+':'+dport+'/dashboard/#/groups';
  if(data.dash&&(!dsh.lan||!dsh.ui)){dash.textContent='分组面板未开放';dash.title='核心的面板服务现在只听本机：路由器上没有面板文件 /etc/homeproxy/dashboard/index.html。到「HomeProxy → 客户端设置 → 面板」下载/更新面板并重启 HomeProxy 后，用 :'+dport+' 打开（:'+(dport+1)+' 是只给本机用的 Clash API，局域网本来就打不开）';}
  else{dash.textContent='分组面板 (:'+dport+')';dash.title='新标签页打开核心自带的分组面板';}
  const s=JSON.stringify([data.direct,data.proxy,data.exits,node,data.measure,data.summary,data.ready,data.reason,data.running,pending,(data.direct||[]).concat(data.proxy||[],data.exits||[]).map(r=>!!r.checked&&data.now-r.checked>540)]);
  if(s===lastSig)return;lastSig=s;
  path.textContent=node.ok?'全局默认出站：'+node.tag+(node.server&&node.server!=='动态分组调度'?' · 服务器 '+node.server+(node.port_num?':'+node.port_num:''):'')+' · 协议 '+node.protocol+' · 海外测速：'+(measure.label||'Passwall同款经当前出站真测（每轮最多扣3次10W）'):'代理核心状态：'+(node.reason||'等待读取');
  summary.textContent=/未找到|公共隧道/.test(data.summary||data.reason||'')?'旧测速结果已作废，点「立即全量测速」经当前出站重测（每轮最多扣3次10W）':(data.ready?(data.summary||'点击「立即全量测速」实时并发检测全部站点'):(data.reason||'检测路径尚未就绪'));
  const direct=data.direct||SITES.slice(0,1).map(t=>({id:t[0],name:t[1],state:'unknown'})),proxy=data.proxy||SITES.slice(1).map(t=>({id:t[0],name:t[1],state:'unknown'}));
  cn.replaceChildren(...direct.map(r=>siteCard(r,false)));fg.replaceChildren(...proxy.map(r=>siteCard(r,true)));
  exits.replaceChildren(...(data.exits||[{id:'exit-direct',name:'国内直连出口',state:'unknown'},{id:'exit-proxy',name:'公共直连出口（回显不经出站，不扣10W）',state:'unknown'}]).map(r=>card(r,true)));
  detail.textContent=direct.concat(proxy,data.exits||[]).map(r=>{if(/未找到|公共隧道/.test((r.group||'')+(r.reason||''))){r=Object.assign({},r,{group:'Passwall同款经当前出站真测',reason:'旧结果已作废，重新测速'});}return (r.name||r.id)+(r.group?' ['+r.group+']':'')+' · '+(r.checked?new Date(r.checked*1000).toLocaleString():'未测')+' · '+(r.ms==null?'—':r.ms)+' ms · '+(r.reason||'')+'\n'+(r.url||'')+'\n历史：'+(r.history||[]).map(h=>(h.state==='pass'?h.ms+' ms':h.state)+' @ '+new Date(h.checked*1000).toLocaleTimeString()).join(' / ');}).join('\n\n');
 }
 function read(){
  if(reading)return Promise.resolve();reading=true;
  return fs.exec(SCRIPT,['status']).then(r=>{if(r.code)throw Error('检测脚本退出码 '+r.code+(r.stderr?'：'+String(r.stderr).trim().slice(0,160):''));const next=JSON.parse(r.stdout||'{}');if(!next||next.schema!==1)throw Error('结果格式异常');data=next;if(!data.running)pending=false;draw();/* Passwall 同款只点测：打开页面不自动测、不定时测，避免无谓扣额度 */}).catch((e)=>{const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent=(n==='PermissionError'||/permission|denied|access/i.test(m))?'读取状态失败：当前登录会话没有执行检测脚本的权限（会话是加入检测功能之前登录的）。请在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant 后刷新页面，或退出 LuCI 重新登录。':(n==='NotFoundError'||/not ?found|no such/i.test(m))?'读取状态失败：找不到检测脚本 /etc/homeproxy/scripts/hp-netq.sh，请重新运行一次 homeproxy-ui-layer.sh install。':(/timeout|timed out/i.test(m))?'读取状态超时：路由器忙（核心刚启动或订阅更新中），稍后会自动重试。':'读取状态失败：'+m;}).finally(()=>{reading=false;});
 }
 function run(){
  if(pending||data.running)return Promise.resolve();
  if(!data.ready){feedback.textContent=data.reason||'HomeProxy 核心尚未就绪，请先启动 HomeProxy。';return Promise.resolve();}
  pending=true;lastStart=Date.now();draw();feedback.textContent='正在实测阿里云（直连）+ 海外 3 站（经当前出站真测，本轮最多扣3次10W）+ 两路出口 IP…';
  return fs.exec(SCRIPT,['start']).then(r=>{feedback.textContent=(r.stdout||'已启动实时全量测速').trim();return read();}).catch((e)=>{pending=false;draw();const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent='请求测速失败（未改动节点和分流规则）：'+((n==='PermissionError'||/permission|denied|access/i.test(m))?'当前登录会话没有启动检测脚本的权限，请退出 LuCI 重新登录，或在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant':(/timeout|timed out/i.test(m))?'路由器响应超时，稍后再试':(n?n+'：':'')+m);});
 }
 start.addEventListener('click',run);
 draw();read();
 poll.add(()=>{if(!box.isConnected||document.hidden)return Promise.resolve();return read();},3);
}
return baseclass.extend({attach:attach});
__HP_NETQ_NETQ_JS__
  cat > "$WORK/hp-netq-generator.txt" <<'__HP_NETQ_GENERATOR_UC__'
/* HP_NETQ_PATH_V1: loopback-only measurement inbounds, forced before all
 * split rules. hp-netq-direct -> direct-out (Aliyun, china-dns).
 * hp-netq-proxy -> route.final, the current outbound (lee 2026-12-15:
 * Google/GitHub/YouTube real-site HEAD via current outbound SOCKS, one
 * request each, at most 3 Worker/KV requests per manual round). */
if (config.route && config.route.final && config.route.final != 'direct-out') {
 let used={},tags={};
 for (let i in config.inbounds || []) { used[i.listen_port]=true; tags[i.tag]=true; }
 config.inbounds=config.inbounds || [];
 if (!tags['hp-netq-direct']) {
  let port=5341;
  while (used[port]) port++;
  used[port]=true;
  push(config.inbounds,{type:'mixed',tag:'hp-netq-direct',listen:'127.0.0.1',listen_port:port});
  config.route.rules=[{inbound:'hp-netq-direct',action:'route',outbound:'direct-out'},...(config.route.rules || [])];
  if (config.dns) {
   let has_cn=false;
   for (let srv in config.dns.servers || []) if (srv.tag == 'china-dns') has_cn=true;
   config.dns.rules=[{inbound:'hp-netq-direct',action:'route',server:has_cn?'china-dns':'default-dns'},...(config.dns.rules || [])];
  }
 }
 if (!tags['hp-netq-proxy']) {
  let port=5342;
  while (used[port]) port++;
  used[port]=true;
  push(config.inbounds,{type:'mixed',tag:'hp-netq-proxy',listen:'127.0.0.1',listen_port:port});
  config.route.rules=[{inbound:'hp-netq-proxy',action:'route',outbound:config.route.final},...(config.route.rules || [])];
  if (config.dns) {
   let has_def=false;
   for (let srv in config.dns.servers || []) if (srv.tag == 'default-dns') has_def=true;
   if (has_def) config.dns.rules=[{inbound:'hp-netq-proxy',action:'route',server:'default-dns'},...(config.dns.rules || [])];
  }
 }
}
/* HP_NETQ_PATH end */
__HP_NETQ_GENERATOR_UC__
  cat > "$WORK/hp-netq-acl.json" <<'__HP_NETQ_ACL__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy fixed-path network checks",
    "read": {
      "file": {
        "/etc/homeproxy/scripts/hp-netq.sh status": [
          "exec"
        ],
        "/etc/homeproxy/tunnel-health.json": [
          "read"
        ]
      }
    },
    "write": {
      "file": {
        "/etc/homeproxy/scripts/hp-netq.sh start": [
          "exec"
        ]
      }
    }
  }
}
__HP_NETQ_ACL__
}
hp_netq_stage() {
  if ! grep -Fq "'require homeproxy-netq as hpNetq';" "$WORK/client.js"; then
    replace_once "$WORK/client.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-netq as hpNetq';" || fail 'HomeProxy 检测模块依赖插入失败'
  fi
  if ! grep -Fq 'hpNetq.attach(node);' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "return m\.render\(\)\.then\([^{}]*=>[[:space:]]*\{" ' hpNetq.attach(node);' || fail 'HomeProxy 检测区插入失败'
  fi
  if ! grep -Fq 'HP_NETQ_PATH_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "system('mkdir -p ' + RUN_DIR);" "$WORK/hp-netq-generator.txt" || fail 'HomeProxy 专用入口生成器锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" 'HP_NETQ_PATH_V1' 'HP_NETQ_PATH end' "$WORK/hp-netq-generator.txt" '}' || fail 'HomeProxy 专用入口生成器旧版代码块升级失败'
  fi
  # ucode -c 查不出“引用未声明的函数”，这里直接核对：块只能有一份，旧版 hp_rs_* 函数不能有残留调用
  [ "$(grep -cF 'HP_NETQ_PATH end' "$WORK/generate_client.uc")" = 1 ] || fail 'HomeProxy 专用入口生成器代码块重复/残缺'
  if grep -q 'hp_rs_has_app(r)' "$WORK/generate_client.uc" && ! grep -q '^function hp_rs_has_app' "$WORK/generate_client.uc"; then
    fail 'HomeProxy 生成器残留旧版 hp_rs_has_app 调用'
  fi
  for f in hp-netq.sh hp-netq-worker.sh; do sh -n "$WORK/$f" || fail 'HomeProxy 检测脚本预检失败'; done
  if command -v ucode >/dev/null 2>&1; then
    ucode -c -o "$WORK/hp-netq.ucb" "$WORK/hp-netq.uc" || fail 'HomeProxy 检测 ucode 预检失败'
    ucode -L "$WORK" -c -o "$WORK/hp-netq-generator.ucb" "$WORK/generate_client.uc" || fail 'HomeProxy 生成器 ucode 预检失败'
    rm -f "$WORK/hp-netq.ucb" "$WORK/hp-netq-generator.ucb"
  fi
}
hp_netq_install() {
  cp "$WORK/hp-netq.uc" "$HP_SCRIPT/hp-netq.uc"
  cp "$WORK/hp-netq.sh" "$HP_SCRIPT/hp-netq.sh"
  cp "$WORK/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq-worker.sh"
  chmod 0755 "$HP_SCRIPT/hp-netq.uc" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh"
  rm -f /tmp/homeproxy-netq/result.json 2>/dev/null || true # 清旧隧道版测速缓存，防旧文案残留
  cp "$WORK/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js"
  ln -sf '../custom-layer/homeproxy-netq.js' "$RESOURCE/homeproxy-netq.js"
  mkdir -p "${HPL_ROOT:-}/usr/share/rpcd/acl.d"
  cp "$WORK/hp-netq-acl.json" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json"
  [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  hp_session_regrant
  say 'HomeProxy 网络检测已安装：国内直连 / 海外Passwall同款实际站点经当前出站真测（每轮最多扣3次10W，失败如实显示）/ 两路实测出口 IP。'
  say '请手动保存并应用一次 HomeProxy，旧的公共隧道检测入口/克隆端点随新生成配置消失；未自动重启核心。'
}
# HP_NETQ_EMBED_END
# HP_SCORE_V1：一期综合评分自动选优（参考 weicaixian86/luci-app-homeproxy score_nodes.uc 减法移植）
# 基础分 0-90：延迟对数 0.3 + 丢包/失败率 0.3（2 小时半衰期，样本<3 不罚）+ 退化惩罚 0.4
# （EMA 基线，超 1.5 倍/连续失败加罚，15 分钟半衰期衰减）。无速度分、无业务失败（二期）。
# Selector 组 hp-score-out 承接自动切换（urltest 不能手动选），原 urltest 主组保留备选；
# 默认关：hp_score_enabled=1 才自动切换，hp_score_route=1 才把主组流量改走评分组（可开关）。
hp_score_payloads() {
  cat > "$WORK/hp-score-generator.txt" <<'__HP_SCORE_GENERATOR__'
/* HP_SCORE_V1: Selector 综合评分组（成员=主组节点）；默认不接管流量，开关见 hp_score_enabled/hp_score_route */
if (config.outbounds && config.route && config.route.final && config.route.final != 'direct-out') {
 let hp_sc_main = null, hp_sc_tags = {};
 for (let o in config.outbounds) { hp_sc_tags[o.tag] = o; if (o.tag == config.route.final) hp_sc_main = o; }
 for (let o in config.endpoints || []) hp_sc_tags[o.tag] = o; /* MASQUE/WARP 等端点也在主组里，不收进来最优就永远选不到它们 */
 if (hp_sc_main && type(hp_sc_main.outbounds) == 'array' && length(hp_sc_main.outbounds) > 1 && !hp_sc_tags['hp-score-out']) {
  let hp_sc_members = [];
  for (let t in hp_sc_main.outbounds)
   if (hp_sc_tags[t] && t != 'hp-score-out' && t != 'direct-out' && t != 'block-out') push(hp_sc_members, t);
  if (length(hp_sc_members) > 1) {
   push(config.outbounds, { type: 'selector', tag: 'hp-score-out', outbounds: hp_sc_members, default: hp_sc_members[0], interrupt_exist_connections: false });
   let hp_sc_route = false;
   try { hp_sc_route = uci.get(uciconfig, ucimain, 'hp_score_route') == '1'; } catch (e) { }
   /* 接管单独开就生效：以前要求自动切换也开，lee 只开接管时路由根本没改，
      评分组没被任何规则引用，核心里查不到这个组，当前/最优全是 —。 */
   if (hp_sc_route) {
    for (let r in config.route.rules || []) if (r.outbound == hp_sc_main.tag) r.outbound = 'hp-score-out';
    config.route.final = 'hp-score-out';
   }
  }
 }
}
/* HP_SCORE_V1 end */
__HP_SCORE_GENERATOR__
  cat > "$WORK/hp-score.uc" <<'__HP_SCORE_UC__'
'use strict';
/* HP_SCORE_V1 评分后端：连续分批探测全部主组（每批 16 个、并发 8、单探 2.5s，适配 AC42U），状态 JSON 清理 1 小时旧条目 */
import { readfile, writefile, unlink, popen } from 'fs';
const STATE = '/tmp/hp-score.json'; /* RAM 状态：定时每30分钟全测一轮，写闪存伤 overlay，重启重测即可 */
const RUNCFG = '/var/run/homeproxy/hiddify-core-c.json';
const PUBLIC_PROBE_HOST = 'cp.cloudflare.com';
const PROBE_LABEL = '零边缘脚本：优选域名源IP测公共generate_204 + 实际SNI TLS/trace校验（不发WS/代理请求，扣额度0）';
const BATCH = 16, CONC = 8;
function clamp(v, a, b) { return v < a ? a : (v > b ? b : v); }
/* ucode 无 Math 对象：对数曲线查表插值（每翻倍 +0.188，等价 log(d/50)/log(40)），半衰期手写 */
function lat_cost(d) {
 if (d <= 50) return 0;
 const pts = [ [50,0],[100,0.188],[200,0.376],[400,0.564],[800,0.752],[1600,0.94],[2000,1] ];
 for (let i = 1; i < length(pts); i++) {
  if (d <= pts[i][0]) {
   const x0 = pts[i-1][0], y0 = pts[i-1][1], x1 = pts[i][0], y1 = pts[i][1];
   return clamp(y0 + (y1 - y0) * (d - x0) / (x1 - x0), 0, 1);
  }
 }
 return 1;
}
function half_decay(dt, half) { /* 0.5^(dt/half) */
 if (dt <= 0) return 1;
 let x = dt / half;
 if (x >= 20) return 0;
 const whole = int(x), frac = x - whole;
 const tab = [1,0.917,0.841,0.771,0.707,0.648,0.595,0.545,0.5];
 const idx = frac * 8, i0 = int(idx), i1 = i0 < 8 ? i0 + 1 : 8;
 let v = tab[i0] + (tab[i1] - tab[i0]) * (idx - i0);
 for (let i = 0; i < whole; i++) v *= 0.5;
 return v;
}
function cost_of(n) {
 if (!n || !n.delay) return 1;
 const tot = (n.okw || 0) + (n.failw || 0);
 const fr = tot >= 3 ? (n.failw || 0) / tot : 0;
 return clamp(0.3 * lat_cost(n.delay) + 0.3 * fr + 0.4 * clamp(n.degrade || 0, 0, 1), 0, 1);
}
function score_of(n) { return n && n.delay ? int(90 * (1 - cost_of(n)) + 0.5) : null; }
function upd(n, delay, now) {
 const dt = n.last ? now - n.last : 0;
 if (dt > 0) {
  /* 定时改30分钟一轮后，半衰期按轮次等比放长（成功/失败2小时、退化1小时），免得历史一轮就忘光 */
  const f = half_decay(dt, 7200), fd = half_decay(dt, 3600);
  n.okw = (n.okw || 0) * f; n.failw = (n.failw || 0) * f; n.degrade = (n.degrade || 0) * fd;
 }
 n.last = now;
 if (delay > 0) {
  n.okw = (n.okw || 0) + 1; n.consec = 0; n.delay = delay;
  n.ema = n.ema ? 0.7 * n.ema + 0.3 * delay : delay;
  if (n.base && delay > 1.5 * n.base) n.degrade = clamp((n.degrade || 0) + 0.2, 0, 1);
  n.base = n.base ? 0.95 * n.base + 0.05 * delay : delay;
 } else {
  n.failw = (n.failw || 0) + 1; n.consec = (n.consec || 0) + 1;
  const pw = [1, 2, 4, 8];
  n.degrade = clamp((n.degrade || 0) + 0.1 * pw[n.consec - 1 < 3 ? n.consec - 1 : 3], 0, 1);
  n.delay = 0;
 }
 n.cost = cost_of(n); n.score = score_of(n);
 const tot = (n.okw || 0) + (n.failw || 0);
 n.avail = tot > 0 ? int(100 * (n.okw || 0) / tot + 0.5) : null;
 return n;
}
function sq(s) { return "'" + replace('' + s, /'/g, "'\\''") + "'"; }
function ue(s) { let o = ''; s = '' + s; for (let i = 0; i < length(s); i++) { const c = substr(s, i, 1); o += match(c, /^[A-Za-z0-9._~-]$/) ? c : sprintf('%%%02X', ord(c)); } return o; }
function api_cfg() {
 let cfg = null;
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 const a = (cfg && cfg.experimental && cfg.experimental.clash_api) || {};
 if (!a.external_controller) return null;
 return { host: '' + a.external_controller, secret: '' + (a.secret || '') };
}
function curl_json(h, method, path, data) {
 let cmd = 'curl -s -m 4 --noproxy "*" -X ' + method;
 if (length(h.secret)) cmd += ' -H ' + sq('Authorization: Bearer ' + h.secret);
 if (data) cmd += ' -H ' + sq('Content-Type: application/json') + ' -d ' + sq(data);
 cmd += ' ' + sq('http://' + h.host + path) + ' 2>/dev/null';
 const fd = popen(cmd, 'r'); if (!fd) return null;
 const out = fd.read('all'); fd.close();
 try { return json(out || 'null'); } catch (e) { return null; }
}
function load_state() {
 let s = null;
 try { s = json(readfile(STATE) || '{}'); } catch (e) { }
 if (type(s) != 'object') s = {};
 s.nodes = type(s.nodes) == 'object' ? s.nodes : {};
 return s;
}
function config_items() {
 let cfg = null, items = {};
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 for (let o in (cfg && cfg.outbounds) || []) if (o && o.tag) items[o.tag] = o;
 for (let o in (cfg && cfg.endpoints) || []) if (o && o.tag) items[o.tag] = o;
 return items;
}
function ze_trim(s) { return replace('' + (s || ''), /^[ \t\r\n]+|[ \t\r\n]+$/g, ''); }
function ze_lower(s) { return lc(ze_trim(s)); }
function ze_is_domain(s) {
 s = ze_lower(s);
 return length(s) >= 4 && length(s) <= 253 && !!match(s, /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/);
}
function ze_valid_public_ip(ip) {
 ip = ze_trim(ip);
 if (index(ip, ':') >= 0) {
  const l = lc(ip);
  if (!match(l, /^[0-9a-f:]+$/) || (index(l, '::') < 0 && !match(l, /^([0-9a-f]{1,4}:){7}[0-9a-f]{1,4}$/))) return false;
  return !(l == '::1' || substr(l, 0, 5) == 'fe80:' || substr(l, 0, 2) == 'fc' || substr(l, 0, 2) == 'fd');
 }
 let m = match(ip, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
 if (!m) return false;
 const a = int(m[1]), b = int(m[2]);
 if (a < 1 || a > 223 || int(m[2]) > 255 || int(m[3]) > 255 || int(m[4]) > 255) return false;
 if (a == 10 || a == 127 || (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
     (a == 192 && b == 168) || (a == 198 && (b == 18 || b == 19)) || a == 0) return false;
 return true;
}
function ze_median(vals) {
 if (!length(vals)) return null;
 let v = slice(vals); sort(v, function(a, b) { return a - b; });
 const mid = int(length(v) / 2);
 return length(v) % 2 ? v[mid] : int((v[mid - 1] + v[mid]) / 2 + 0.5);
}
function ze_parse_trace(body, host) {
 /* 接入检测严格校验：必须是 Cloudflare trace 正文，h 与实际 Host 一致，
    且有 colo/tls/ip。只请求保留路径 /cdn-cgi/trace，不带 WS Upgrade、
    不带代理路径/自定义下载，Worker 业务不参与。 */
 let f = {};
 for (let line in split('' + (body || ''), '\n')) {
  const eq = index(line, '=');
  if (eq > 0) f[ze_trim(substr(line, 0, eq))] = ze_trim(substr(line, eq + 1));
 }
 return !!(f.fl && ze_lower(f.h || '') == ze_lower(host) && length(f.colo || '') >= 3 &&
  ze_valid_public_ip(f.ip || '') && index(lc(f.tls || ''), 'tls') == 0);
}
function ze_first_string(v) {
 if (type(v) == 'array') return length(v) ? '' + v[0] : '';
 return v == null ? '' : '' + v;
}
function ze_node_info(items, name) {
 /* 零边缘脚本模式只认优选域名节点：服务器是域名、带 TLS/SNI 或 WS 类
    传输。隧道类、链式 detour、纯 IP 节点不逐个探，标未测，不发代理请求。 */
 const it = items[name];
 if (!it) return null;
 const ty = '' + (it.type || '');
 const tunnel = { warp:1, masque:1, 'masque-client':1, wireguard:1, awg:1, amneziawg:1,
  'openvpn-client':1, 'openvpn-server':1, direct:1, block:1, reject:1, dns:1, selector:1,
  urltest:1, fallback:1, balancer:1 };
 if (tunnel[ty]) return null;
 if (length(it.detour || '') && it.detour != 'direct-out') return null;
 const domain = ze_lower(it.server || '');
 if (!ze_is_domain(domain)) return null;
 const tls = type(it.tls) == 'object' ? it.tls : {};
 const tr = type(it.transport) == 'object' ? it.transport : {};
 const headers = type(tr.headers) == 'object' ? tr.headers : {};
 let host = ze_lower(ze_first_string(headers.Host || headers.host || tr.host || ''));
 let sni = ze_lower(tls.server_name || '');
 if (!length(sni)) sni = length(host) ? host : domain;
 if (!length(host)) host = sni;
 if (!ze_is_domain(sni) || !ze_is_domain(host)) return null;
 const has_tls = tls.enabled == true || length(tls.server_name || '') > 0;
 const tr_type = lc('' + (tr.type || ''));
 if (!has_tls && index([ 'ws', 'websocket', 'httpupgrade', 'grpc', 'h2', 'http' ], tr_type) < 0) return null;
 let port = int(it.server_port || 443);
 if (port < 1 || port > 65535) port = 443;
 return { domain: domain, sni: sni, host: host, port: port };
}
function ze_parse_nslookup(out, want6, set, list) {
 let seen_name = false;
 for (let line in split('' + (out || ''), '\n')) {
  const t = ze_trim(line);
  if (index(t, 'Name:') == 0) { seen_name = true; continue; }
  if (!seen_name) continue;
  let m = match(t, /^Address:[ \t]*([^ \t]+)/);
  if (!m) continue;
  const ip = ze_trim(m[1]);
  if ((index(ip, ':') >= 0) != !!want6) continue;
  if (ze_valid_public_ip(ip) && !set[ip]) { set[ip] = true; push(list, ip); }
 }
}
function ze_resolve_domain(domain) {
 /* 每个优选域名只解析一次 A/AAAA；多解析器合并去重，拿全 IPv4 24 +
    IPv6 24。DNS 查询本身不经 Worker。 */
 let set = {}, list = [];
 const jobs = [
  [ 'A', '1.1.1.1', false ], [ 'A', '223.5.5.5', false ],
  [ 'AAAA', '2606:4700:4700::1111', true ], [ 'AAAA', '2400:3200::1', true ]
 ];
 for (let j in jobs) {
  const cmd = 'nslookup -type=' + j[0] + ' ' + sq(domain) + ' ' + sq(j[1]) + ' 2>/dev/null';
  const fd = popen(cmd, 'r');
  if (!fd) continue;
  const out = fd.read('all'); fd.close();
  ze_parse_nslookup(out, j[2], set, list);
  if (length(list) >= 64) break;
 }
 return slice(list, 0, 64);
}
function ze_resolve_arg(host, port, ip) {
 const addr = index(ip, ':') >= 0 ? '[' + ip + ']' : ip;
 return ' --resolve ' + sq(host + ':' + port + ':' + addr);
}
function ze_probe_public(sources) {
 /* 48 个源 IP 去重后每个只测一次公共 generate_204：连接固定到源 IP，
    但 SNI/Host 永远是公共 cp.cloudflare.com，绝不用 lee 的优选域名作
    Host，因此不进入他的 WebSocket/代理/Worker。 */
 let lines = [ '#!/bin/sh', 'umask 077' ], idx = 0;
 for (let ip in sources) {
  push(lines, 'curl -q -s --noproxy "*" --http1.1 --proto ' + sq('=https') +
   ' --connect-timeout 2 --max-time 4' + ze_resolve_arg(PUBLIC_PROBE_HOST, 443, ip) +
   ' -o /dev/null -w ' + sq('%{http_code} %{time_total}') + ' ' +
   sq('https://' + PUBLIC_PROBE_HOST + '/generate_204') +
   ' > /tmp/hp-ze-pub-' + idx + '.txt 2>/dev/null &');
  idx++;
  if (idx % CONC == 0) push(lines, 'wait');
 }
 push(lines, 'wait');
 writefile('/tmp/hp-ze-batch.sh', join('\n', lines) + '\n');
 system('sh /tmp/hp-ze-batch.sh', 30000);
 unlink('/tmp/hp-ze-batch.sh');
 let delays = {}; idx = 0;
 for (let ip in sources) {
  const out = ze_trim(readfile('/tmp/hp-ze-pub-' + idx + '.txt') || '');
  unlink('/tmp/hp-ze-pub-' + idx + '.txt'); idx++;
  let m = match(out, /^204[ \t]+([0-9.]+)$/);
  delays[ip] = m ? (int((+m[1]) * 1000 + 0.5) < 1 ? 1 : int((+m[1]) * 1000 + 0.5)) : 0;
 }
 return delays;
}
function ze_probe_traces(traces) {
 /* 每个域名/SNI/Host 组合只做一次实际 SNI TLS + /cdn-cgi/trace 严格
    校验，连接固定到该域名解析出的一个源 IP。证书按实际 SNI 校验，
    Host 用实际主机名；不发 WS Upgrade、不走代理业务路径。 */
 let lines = [ '#!/bin/sh', 'umask 077' ], idx = 0;
 for (let t in traces) {
  const url = 'https://' + t.sni + (t.port == 443 ? '' : ':' + t.port) + '/cdn-cgi/trace';
  push(lines, 'curl -q -s --noproxy "*" --http1.1 --proto ' + sq('=https') +
   ' --connect-timeout 2 --max-time 4' + ze_resolve_arg(t.sni, t.port, t.ip) +
   ' -H ' + sq('Host: ' + t.host) + ' -o /tmp/hp-ze-trace-' + idx + '.body' +
   ' -w ' + sq('%{http_code}') + ' ' + sq(url) +
   ' > /tmp/hp-ze-trace-' + idx + '.txt 2>/dev/null &');
  idx++;
  if (idx % CONC == 0) push(lines, 'wait');
 }
 push(lines, 'wait');
 writefile('/tmp/hp-ze-batch.sh', join('\n', lines) + '\n');
 system('sh /tmp/hp-ze-batch.sh', 30000);
 unlink('/tmp/hp-ze-batch.sh');
 let ok = {}; idx = 0;
 for (let t in traces) {
  const code = ze_trim(readfile('/tmp/hp-ze-trace-' + idx + '.txt') || '');
  const body = readfile('/tmp/hp-ze-trace-' + idx + '.body') || '';
  unlink('/tmp/hp-ze-trace-' + idx + '.txt');
  unlink('/tmp/hp-ze-trace-' + idx + '.body'); idx++;
  ok[t.key] = code == '200' && ze_parse_trace(body, t.host);
 }
 return ok;
}
function zero_edge_probe(items, names) {
 let infos = {}, domains = {}, domain_names = [];
 for (let name in names) {
  const info = ze_node_info(items, name);
  infos[name] = info;
  if (!info) continue;
  if (!domains[info.domain]) {
   domains[info.domain] = { domain: info.domain, ips: [], traces: {} };
   push(domain_names, info.domain);
  }
  const tkey = info.domain + '|' + info.sni + '|' + info.host + '|' + info.port;
  domains[info.domain].traces[tkey] = { key: tkey, domain: info.domain,
   sni: info.sni, host: info.host, port: info.port, ip: null };
 }
 sort(domain_names);
 let source_set = {}, sources = [];
 for (let d in domain_names) {
  const ips = ze_resolve_domain(d);
  domains[d].ips = ips;
  for (let ip in ips) if (!source_set[ip]) { source_set[ip] = true; push(sources, ip); }
 }
 sort(sources);
 const pub = length(sources) ? ze_probe_public(sources) : {};
 let traces = [], domain_delay = {}, domain_stats = [];
 for (let d in domain_names) {
  let good = [], best_ip = null, best_ms = null;
  for (let ip in domains[d].ips) {
   const ms = pub[ip] || 0;
   if (ms > 0) {
    push(good, ms);
    if (best_ms == null || ms < best_ms) { best_ms = ms; best_ip = ip; }
   }
  }
  let delay = ze_median(good);
  if (delay != null && length(domains[d].ips) && length(good) * 2 < length(domains[d].ips))
   delay = int(delay * (2 - length(good) / length(domains[d].ips)) + 0.5);
  domain_delay[d] = delay;
  push(domain_stats, { domain: d, sources: length(domains[d].ips),
   public_ok: length(good), delay: delay, best_source: best_ip });
  for (let k in keys(domains[d].traces)) {
   const t = domains[d].traces[k];
   t.ip = best_ip || (length(domains[d].ips) ? domains[d].ips[0] : null);
   if (t.ip) push(traces, t);
  }
 }
 const trace_ok = length(traces) ? ze_probe_traces(traces) : {};
 let delays = {}, mapped = 0, skipped = 0;
 for (let name in names) {
  const info = infos[name];
  if (!info) { delays[name] = -1; skipped++; continue; }
  mapped++;
  const tkey = info.domain + '|' + info.sni + '|' + info.host + '|' + info.port;
  delays[name] = (trace_ok[tkey] && domain_delay[info.domain] != null) ?
   domain_delay[info.domain] : 0;
 }
 return { delays: delays, stats: {
  domains: length(domain_names), domain_names: domain_names,
  sources: length(sources), public_probes: length(sources),
  trace_probes: length(traces), total_probes: length(sources) + length(traces),
  quota_requests: 0, public_host: PUBLIC_PROBE_HOST,
  mapped_nodes: mapped, skipped_nodes: skipped, domain_stats: domain_stats
 } };
}
function shared_groups() {
 /* 生成器把共用测速的大组改成 selector 并登记在 hp-shared-probe-groups；
    这里读生成配置拿每组全部节点（额外节点不丢），从多到少排好 */
 let cfg = null;
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 let tags = {}, marker = null;
 for (let o in (cfg && cfg.outbounds) || []) { if (o && o.tag) { tags[o.tag] = o; if (o.tag == 'hp-shared-probe-groups') marker = o; } }
 if (!marker || type(marker.outbounds) != 'array') return [];
 let groups = [];
 for (let name in marker.outbounds) {
  const o = tags[name];
  if (!o || type(o.outbounds) != 'array') continue;
  let pool = [];
  for (let m in o.outbounds)
   if (m != 'direct-out' && m != 'block-out' && m != 'reject-out') push(pool, m);
  if (length(pool)) push(groups, { tag: name, pool: pool, n: length(pool) });
 }
 sort(groups, function(a, b) { return b.n - a.n; });
 let seen = {};
 for (let g in groups) {
  let nu = 0;
  for (let m in g.pool) if (!seen[m]) { seen[m] = true; nu++; }
  g.new_unique = nu;
 }
 return groups;
}
function run(mode) {
 const h = api_cfg();
 if (!h) { print('评分：核心 Clash API 未就绪，跳过\n'); return 1; }
 const px = curl_json(h, 'GET', '/proxies', null);
 const proxies = px && type(px.proxies) == 'object' ? px.proxies : null;
 if (!proxies) { print('评分：读不到节点列表，跳过\n'); return 1; }
 const group_types = { 'Selector': 1, 'URLTest': 1, 'Fallback': 1, 'LoadBalance': 1, 'Relay': 1 };
 const enabled0 = system('uci -q get homeproxy.config.hp_score_enabled 2>/dev/null | grep -qx 1') == 0;
 const shared = shared_groups();
 if (mode == 'shared' && !length(shared) && !enabled0) { print('共用测速：没有共用组且评分未开，跳过\n'); return 0; }
 let members = {}, score_members = [], main_members = {};
 for (let name in proxies) {
  const p = proxies[name];
  if (!p || !group_types[p.type] || type(p.all) != 'array') continue;
  if (name != 'hp-score-out' && name != 'main-out') continue;
  for (let m in p.all) {
   if (proxies[m] && !group_types[proxies[m].type]) main_members[m] = true;
   if (name == 'hp-score-out') push(score_members, m);
  }
 }
 /* 并集只测一遍：手动/评分开时含主组；定时共用轮只测共用组并集，
    主组不在并集里就不重复测它（它自己的 urltest 或评分另算） */
 if (mode != 'shared' || enabled0)
  for (let m in keys(main_members)) members[m] = true;
 for (let g in shared)
  for (let m in g.pool)
   if (proxies[m] && !group_types[proxies[m].type]) members[m] = true;
 let names = keys(members); sort(names);
 if (!length(names)) { print('评分：没有可测节点\n'); return 1; }
 const now = time(), st = load_state();
 for (let k in keys(st.nodes))
  if (!members[k] && (st.nodes[k].last || 0) < now - 3600) delete st.nodes[k];
 /* 连续分批测完全部主组：以前每轮只测 16 个靠 cron 轮转，自动切换关时 cron 不跑，
    就停在 16/108 不动。现在一次运行内一批接一批测完（108 个约 7 批），
    每批仍只并发 8 个，不压 AC42U。 */
 let probed = 0, batches = 0, skipped = 0, url = PROBE_LABEL;
 const items = config_items();
 st.ts = now; st.probed = 0; st.total = length(names); st.url = url; st.running = true;
 writefile(STATE + '.tmp', sprintf('%J', st));
 system('mv ' + sq(STATE + '.tmp') + ' ' + sq(STATE));
 /* 零边缘脚本全局模式：不逐节点测。先按优选域名/SNI 分组，域名解析出的
    IPv4/IPv6 源 IP 全局去重（lee 现状 9 域名、48 源），每个源只测一次
    公共 generate_204；每个域名/SNI 再做一次实际 SNI TLS + trace 校验。
    节点分数由所属域名源延迟中位数映射，WS/自建探针/自定义下载全禁用。 */
 const ze = zero_edge_probe(items, names);
 const bnow = time();
 for (let name in names) {
  const d = ze.delays[name];
  if (d < 0) {
   skipped++;
   if (!st.nodes[name]) st.nodes[name] = { delay: 0, score: null };
   st.nodes[name].unmeasured = '非优选域名/隧道/链式节点未测（零边缘脚本不逐节点发代理请求，不扣额度）';
  } else {
   st.nodes[name] = upd(st.nodes[name] || {}, d, bnow);
   delete st.nodes[name].unmeasured;
  }
 }
 probed = length(names);
 batches = int((ze.stats.total_probes + CONC - 1) / CONC);
 st.zero_edge = ze.stats;
 url = sprintf('零边缘脚本：%d个优选域名、%d个源IP公共generate_204 + %d次SNI TLS/trace，一轮探针%d次，扣额度0',
  ze.stats.domains, ze.stats.sources, ze.stats.trace_probes, ze.stats.total_probes);
 st.cursor = 0; st.running = false;
 const now2 = time();
 let ranking = [];
 for (let name in keys(st.nodes)) {
  const n = st.nodes[name];
  if (main_members[name] && (n.last || 0) > now2 - 7200) push(ranking, { name: name, score: n.score, delay: n.delay || null, avail: n.avail, degrade: int((n.degrade || 0) * 100 + 0.5), cost: n.cost });
 }
 sort(ranking, function(a, b) { const d = (a.cost ?? 1) - (b.cost ?? 1); return d != 0 ? d : (a.name < b.name ? -1 : 1); });
 st.ranking = slice(ranking, 0, 20);
 st.ts = now2; st.probed = probed; st.total = length(names); st.url = url; st.batches = batches; st.skipped = skipped; st.probe_mode = 'zero-edge-public-generate204-trace'; st.quota_requests = 0;
 const grp = proxies['hp-score-out'];
 const main_grp = proxies['main-out'];
 st.group_ready = !!grp;
 /* 当前/最优兜底：评分组还没生成（没保存应用）时也不能全是 —，
    当前先显示主组正在用的节点，最优先显示排行第一。 */
 st.current = (grp && grp.now) ? grp.now : ((main_grp && main_grp.now) ? main_grp.now : null);
 let best = null;
 for (let r in ranking) if (index(score_members, r.name) >= 0 && r.score != null) { best = r; break; }
 if (!best) for (let r in ranking) if (r.score != null) { best = r; break; }
 st.best = best ? best.name : null;
 const enabled = system('uci -q get homeproxy.config.hp_score_enabled 2>/dev/null | grep -qx 1') == 0;
 const route_on = system('uci -q get homeproxy.config.hp_score_route 2>/dev/null | grep -qx 1') == 0;
 st.enabled = enabled; st.route = route_on;
 st.switched = null; st.switch_note = null;
 if (!grp)
  st.switch_note = '评分组还没生成：点一次「评分组接管」或保存并应用，核心重载后自动切换才生效。';
 else if (!enabled)
  st.switch_note = '自动切换关着：只出排行，不会自动换到最优节点。';
 else if (!route_on)
  st.switch_note = '评分组接管关着：自动切换只在后台换，主流量还走主节点自动测速。';
 if (enabled && best && grp) {
  if (best.name == grp.now) {
   st.switch_note = '当前已经是最优节点，不用换。';
  } else if (now2 - int(st.last_switch || 0) < 1800 && st.nodes[grp.now] && st.nodes[grp.now].delay) {
   /* 冷却跟定时一轮对齐改30分钟防来回跳；当前节点已测不通时不冷却，立刻换 */
   st.switch_note = '刚切换过不久，30 分钟冷却内先不换，防来回跳。';
  } else {
   const cur = st.nodes[grp.now];
   if (!cur || !cur.delay || best.cost < cost_of(cur) * 0.9) {
    curl_json(h, 'PUT', '/proxies/hp-score-out', sprintf('%J', { name: best.name }));
    /* 回读确认真换过去了才算数，不再发完请求就当成功 */
    const chk = curl_json(h, 'GET', '/proxies/hp-score-out', null);
    if (chk && chk.now == best.name) {
     st.last_switch = now2; st.current = best.name; st.switched = best.name;
     st.switch_note = '已自动切换到最优节点。';
     print('评分切换：' + grp.now + ' → ' + best.name + '（' + best.score + ' 分）\n');
    } else {
     st.switch_note = '自动切换没成功：核心没接受切换（当前仍是 ' + ((chk && chk.now) || grp.now || '未知') + '），保存并应用后再测一轮。';
    }
   } else {
    st.switch_note = '最优只比当前好一点（不到 10%），先不换，防来回跳。';
   }
  }
 }
 /* 共用测速逐组选优：同一份并集结果，每组只在自己池里挑最优，
    好 10% 以上或当前已测不通才切，防来回跳 */
 st.shared = { groups: [], union: 0, switched: [] };
 {
  let seen_u = {};
  for (let g in shared) {
   for (let m in g.pool) if (members[m]) seen_u[m] = true;
   let gbest = null;
   for (let m in g.pool) {
    const n = st.nodes[m];
    if (n && n.delay && n.score != null && (!gbest || cost_of(n) < cost_of(st.nodes[gbest]))) gbest = m;
   }
   const gcur = proxies[g.tag] ? proxies[g.tag].now : null;
   let gnote = null;
   if (!gbest) gnote = '本轮池里没有测通的节点，保持当前';
   else if (gbest == gcur) gnote = '当前已是本组最优';
   else {
    const cn = gcur ? st.nodes[gcur] : null;
    if (!cn || !cn.delay || cost_of(st.nodes[gbest]) < cost_of(cn) * 0.9) {
     curl_json(h, 'PUT', '/proxies/' + ue(g.tag), sprintf('%J', { name: gbest }));
     const chk = curl_json(h, 'GET', '/proxies/' + ue(g.tag), null);
     if (chk && chk.now == gbest) { gnote = '已切到本组最优 ' + gbest; push(st.shared.switched, g.tag); }
     else gnote = '切换没成功，保持当前';
    } else gnote = '最优只好一点（不到10%），先不换';
   }
   push(st.shared.groups, { tag: g.tag, n: g.n, new_unique: g.new_unique, current: gcur, best: gbest, note: gnote });
  }
  st.shared.union = length(keys(seen_u));
 }
 writefile(STATE + '.tmp', sprintf('%J', st));
 system('mv ' + sq(STATE + '.tmp') + ' ' + sq(STATE));
 print('评分完成：本轮测 ' + probed + '/' + length(names) + '（' + batches + ' 批），最优 ' + (st.best || '无') + '\n');
 return 0;
}
function selftest() {
 if (type(popen) != 'function' || type(readfile) != 'function' || type(writefile) != 'function' || type(unlink) != 'function') { print('selftest fail fs imports\\n'); return 1; }
 let n = {}, now = 100000;
 for (let i = 0; i < 5; i++) n = upd(n, 100, now + i * 1800);
 if (!(n.score >= 80)) { print('selftest fail good score ' + n.score + '\n'); return 1; }
 let bad = upd({}, 0, now); bad = upd(bad, 0, now + 1800); bad = upd(bad, 0, now + 3600);
 if (!(bad.degrade > 0.5 && bad.score == null)) { print('selftest fail degrade\n'); return 1; }
 if (!(lat_cost(150) < lat_cost(500) && lat_cost(500) < lat_cost(2000))) { print('selftest fail lat\n'); return 1; }
 if (ze_median([300, 100, 200]) != 200 || ze_median([100, 300]) != 200) { print('selftest fail median\n'); return 1; }
 if (!ze_parse_trace('fl=1\nh=example.com\nip=1.2.3.4\ncolo=SIN\ntls=TLSv1.3\n', 'example.com')) { print('selftest fail trace\n'); return 1; }
 if (ze_parse_trace('fl=1\nh=other.example\nip=1.2.3.4\ncolo=SIN\ntls=TLSv1.3\n', 'example.com')) { print('selftest fail trace host\n'); return 1; }
 if (!ze_valid_public_ip('104.16.1.1') || ze_valid_public_ip('198.18.0.1') || ze_valid_public_ip('192.168.1.1')) { print('selftest fail ip\n'); return 1; }
 print('selftest ok score=' + n.score + ' zero-edge\n');
 return 0;
}
const cmd = ARGV[0] || 'run';
if (cmd == 'run') exit(run('run'));
else if (cmd == 'shared') exit(run('shared'));
else if (cmd == 'selftest') exit(selftest());
else exit(2);
__HP_SCORE_UC__
  cat > "$WORK/hp-score.sh" <<'__HP_SCORE_SH__'
#!/bin/sh
# HP_SCORE_V1 入口：cron 每 30 分钟评分（一次连续分批测完全部主组，省请求额度）；手动立即评分不变；开关走 UCI（默认关）
set -eu
umask 077
UC=/etc/homeproxy/scripts/hp-score.uc
STATE=/tmp/hp-score.json
case "${1:-status}" in
  status)
    en=$(uci -q get homeproxy.config.hp_score_enabled 2>/dev/null || echo 0)
    rt=$(uci -q get homeproxy.config.hp_score_route 2>/dev/null || echo 0)
    if [ -s "$STATE" ]; then
      printf '{"enabled":%s,"route":%s,"state":' "$([ "$en" = 1 ] && echo true || echo false)" "$([ "$rt" = 1 ] && echo true || echo false)"
      cat "$STATE"
      printf '}\n'
    else
      printf '{"enabled":%s,"route":%s,"state":null}\n' "$([ "$en" = 1 ] && echo true || echo false)" "$([ "$rt" = 1 ] && echo true || echo false)"
    fi
    ;;
  cron)
    # 评分开、或有共用测速组时每30分钟跑一轮并集探测；都没有就跳过不耗额度
    if [ "$(uci -q get homeproxy.config.hp_score_enabled 2>/dev/null || echo 0)" = 1 ] || grep -q 'hp-shared-probe-groups' /var/run/homeproxy/hiddify-core-c.json 2>/dev/null; then
      exec "$0" shared
    fi
    exit 0 ;;
  shared)
    mkdir /tmp/hp-score.lock 2>/dev/null || { echo '评分正在运行，跳过'; exit 0; }
    trap 'rmdir /tmp/hp-score.lock 2>/dev/null || :' EXIT
    timeout 1200 ucode "$UC" shared
    ;;
  run)
    mkdir /tmp/hp-score.lock 2>/dev/null || { echo '评分正在运行，跳过'; exit 0; }
    trap 'rmdir /tmp/hp-score.lock 2>/dev/null || :' EXIT
    timeout 1200 ucode "$UC" run
    ;;
  enable) uci set homeproxy.config.hp_score_enabled=1; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分自动切换已开并已应用（核心已重载生成评分组）；两个开关都开才真正接管上网' ;;
  disable) uci set homeproxy.config.hp_score_enabled=0; uci commit homeproxy; echo '评分自动切换已关' ;;
  route-on) uci set homeproxy.config.hp_score_route=1; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分组接管已开并已应用（核心已重载，主流量改走评分组）' ;;
  route-off) uci set homeproxy.config.hp_score_route=0; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分组接管已关并已应用（主流量回到主节点自动测速）' ;;
  *) echo '用法：hp-score.sh [status|run|shared|enable|disable|route-on|route-off]' >&2; exit 2 ;;
esac
__HP_SCORE_SH__
  cat > "$WORK/homeproxy-score.js" <<'__HP_SCORE_JS__'
'use strict';
'require baseclass';
'require fs';
'require poll';
/* HP_SCORE_V1 排行卡：保留 lee 色彩胶囊，分数大字多彩 */
const SCRIPT = '/etc/homeproxy/scripts/hp-score.sh';
const COLORS = ['#2d6cdf','#e5488c','#12a150','#e8a100','#7b2ff7','#12bfc4','#ff6b35','#d6336c'];
function el(tag, cls, text) { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; if (tag === 'button') n.type = 'button'; return n; }
const CSS = `
.hp-score{margin:8px 0;padding:10px 12px;border:2px solid #7b2ff7;border-radius:18px;background:var(--hp-card,rgba(255,255,255,.88));color:var(--hp-ink,#0b2a4a)}
.hp-score *{box-sizing:border-box}
.hp-score-head{display:flex;flex-wrap:wrap;gap:8px;align-items:center;margin-bottom:8px}
.hp-score-head h3{margin:0 auto 0 0;padding:4px 16px;border:2px solid #e5488c;border-radius:999px;font-size:16px;background:var(--hp-wash,#eef6ff);color:var(--hp-ink,#0b2a4a)}
.hp-score button{border:2px solid #12bfc4;border-radius:999px;padding:4px 16px;min-height:36px;background:var(--hp-wash,#eef6ff);color:var(--hp-ink,#0b2a4a);font-weight:700;cursor:pointer}
.hp-score button.on{background:#0b4a8f;color:#fff;border-color:#06335f}
.hp-score{width:100%;box-sizing:border-box}.hp-score-rows{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:6px}@media(max-width:900px){.hp-score-rows{grid-template-columns:minmax(0,1fr)}}.hp-score-help{margin:0 0 8px}.hp-score-help summary{cursor:pointer;display:inline-block;padding:2px 14px;border:2px solid #12bfc4;border-radius:999px;font-size:12.5px;font-weight:700}.hp-score-help .hp-score-note{margin-top:6px}
.hp-score-row{display:flex;flex-wrap:wrap;align-items:center;gap:10px;padding:5px 12px;border:2px solid;border-radius:18px;min-width:0;max-width:100%;box-sizing:border-box}
.hp-score-row .rk{font-weight:700;flex:none}
.hp-score-row .nm{flex:1;min-width:0;overflow:visible;text-overflow:clip;white-space:normal;overflow-wrap:anywhere}
.hp-score-row .sc{font-size:24px;font-weight:700;flex:none;font-variant-numeric:tabular-nums}
.hp-score-row .meta{flex:none;font-size:12px;opacity:.75;font-variant-numeric:tabular-nums}
.hp-score-note{font-size:12.5px;margin-top:6px;line-height:1.55;white-space:normal;overflow:visible;overflow-wrap:anywhere}
.hp-score-rows .hp-score-note{margin-top:0;padding:2px 4px}
@media(max-width:640px){.hp-score-row .meta{display:inline-flex}}
`;
function attach(node) {
  if (!node || node.querySelector('.hp-score')) return;
  const style = el('style'); style.textContent = CSS; node.appendChild(style);
  const box = el('section', 'hp-score');
  const head = el('div', 'hp-score-head');
  head.appendChild(el('h3', null, '综合评分排行'));
  const btnRun = el('button', null, '立即评分');
  const btnEn = el('button', null, '自动切换');
  const btnRt = el('button', null, '评分组接管');
  head.appendChild(btnRun); head.appendChild(btnEn); head.appendChild(btnRt);
  const rows = el('div', 'hp-score-rows');
  const note = el('div', 'hp-score-note', '基础分 0–90：延迟 + 失败率 + 退化惩罚；零边缘脚本模式，自动切换开时每 30 分钟测一轮，手动立即评分随时测，10% 容差防抖。');
  const help = el('details', 'hp-score-help'); help.appendChild(el('summary', null, '说明（点开看）')); const helpBody = el('div', 'hp-score-note', '两个开关怎么分：自动切换＝评分后自动把评分组里当前用的节点换成分数最高的（好 10% 以上才换，防来回跳）；评分组接管＝让主组流量改走评分组，这样自动切换才真正影响上网。只开自动切换不开接管，等于只在后台换、不生效；两个都开才算评分选优真正接管。速度分和自定义下载已禁用，只算基础分 0–90。零边缘脚本：只用优选域名解析出的源 IP 测公共 generate_204（公共 Host/SNI，不用你的域名作 Host），再按实际 SNI/主机名做 TLS + /cdn-cgi/trace 严格校验；不发 WebSocket、不验证代理业务、不进你的 Worker。lee 现状 9 个优选域名、IPv4/IPv6 各 24 合并 48 个源，一轮约 48 次公共探针 + 9 次 trace = 57 次，扣额度 0。排行里的毫秒不是逐个节点实测的延迟，是该节点所属优选域名那批源 IP 延迟的中间值（中位数）：同一域名下的节点共用同一个数，所以会出现多个 1064ms、1893ms 一模一样，这不是坏了，也不是节点本身的真实延迟。'); help.appendChild(helpBody);
  box.appendChild(head); box.appendChild(help); box.appendChild(rows); box.appendChild(note);
  const netq = node.querySelector('.hp-netq');
  if (netq && netq.parentNode) netq.parentNode.insertBefore(box, netq.nextSibling);
  else node.insertBefore(box, node.firstChild);
  let cur = { enabled: false, route: false };
  function draw(d) {
    cur = d || cur;
    btnEn.classList.toggle('on', !!cur.enabled);
    btnRt.classList.toggle('on', !!cur.route);
    btnEn.textContent = '自动切换' + (cur.enabled ? '（开）' : '（关）');
    btnRt.textContent = '评分组接管' + (cur.route ? '（开）' : '（关）');
    rows.textContent = '';
    const st = cur.state;
    if (!st || !st.ranking || !st.ranking.length) {
      rows.appendChild(el('div', 'hp-score-note', '暂无评分数据，点「立即评分」测一轮。'));
      return;
    }
    st.ranking.slice(0, 10).forEach((r, i) => {
      const row = el('div', 'hp-score-row');
      row.style.borderColor = COLORS[i % COLORS.length];
      row.appendChild(el('span', 'rk', String(i + 1)));
      row.appendChild(el('span', 'nm', r.name + (st.current === r.name ? '（当前）' : '') + (st.best === r.name ? '（最优）' : '')));
      const sc = el('span', 'sc', r.score == null ? '—' : String(r.score));
      sc.style.color = r.score == null ? '#7a8794' : r.score >= 70 ? '#0a9d58' : r.score >= 50 ? '#2d6cdf' : r.score >= 30 ? '#c98a0a' : '#e5484d';
      row.appendChild(sc);
      const meta = el('span', 'meta');
      const dEl = el('b', null, r.delay ? '源IP中位 ' + r.delay + 'ms' : '不通'); dEl.title = '同一优选域名下的节点共用源 IP 延迟中位数，不是逐节点实测延迟';
      dEl.style.color = !r.delay ? '#e5484d' : r.delay <= 120 ? '#0a9d58' : r.delay <= 250 ? '#2d6cdf' : r.delay <= 400 ? '#c98a0a' : '#e5484d';
      dEl.style.fontSize = '16px';
      meta.appendChild(dEl);
      if (r.avail != null) meta.appendChild(el('span', null, ' · 可用 ' + r.avail + '%'));
      row.appendChild(meta);
      rows.appendChild(row);
    });
    /* 三处当前节点统一：接管开时状态行当前节点以评分组为准 */
    if (cur.route && st.current) {
      document.querySelectorAll('#service_status, #status_bar').forEach(n => {
        n.querySelectorAll('*').forEach(x => {
          if (!x.children.length && /当前节点/.test(x.textContent || '') && x.textContent.indexOf(st.current) < 0)
            x.textContent = x.textContent.replace(/(当前节点[:：]?\s*)\S+/, '$1' + st.current);
        });
      });
    }
    note.textContent = '基础分 0–90：延迟 + 失败率 + 退化惩罚；本轮映射节点 ' + (st.probed || 0) + '/' + (st.total || 0) + (st.zero_edge ? '，零边缘探针 ' + st.zero_edge.total_probes + ' 次（' + st.zero_edge.domains + ' 域名/' + st.zero_edge.sources + ' 源公共 generate_204 + ' + st.zero_edge.trace_probes + ' 次 SNI trace，扣额度 0）' : '') + '，当前 ' + (st.current || '—') + '，最优 ' + (st.best || '—') + '。' + (st.switch_note ? st.switch_note : '');
  }
  let busy = false;
  function errText(e) {
    const m = String((e && e.message) || e || ''), n = String((e && e.name) || '');
    if (n === 'PermissionError' || /permission|denied|access/i.test(m))
      return '没有执行评分脚本的权限（登录会话是装评分之前开的）：退出 LuCI 重新登录，或在路由器重跑一次安装脚本后再刷新。';
    if (/timeout|timed out/i.test(m)) return '路由器响应超时，稍后再点一次。';
    return (n ? n + '：' : '') + m;
  }
  function read() {
    return fs.exec(SCRIPT, ['status']).then(r => {
      try { draw(JSON.parse(r.stdout || '{}')); } catch (e) { }
    }).catch(e => {
      if (!cur.state) rows.textContent = '', rows.appendChild(el('div', 'hp-score-note', '读不到评分状态：' + errText(e)));
    });
  }
  function act(arg, label) {
    if (busy) return Promise.resolve();
    busy = true;
    [btnRun, btnEn, btnRt].forEach(b => { b.disabled = true; });
    if (arg === 'run') { btnRun.textContent = '评分中…'; note.textContent = '正在连续分批测完全部主组节点（每批 16 个，108 个约半分钟），测完排行自动出现…'; }
    return fs.exec(SCRIPT, [arg]).then(r => {
      const out = String((r && r.stdout) || '').trim(), err = String((r && r.stderr) || '').trim();
      return read().then(() => {
        if (r && r.code) note.textContent = label + '没成功：' + (out || err || ('退出码 ' + r.code));
        else if (arg === 'run' && (!cur.state || !cur.state.ranking || !cur.state.ranking.length))
          note.textContent = '这一轮没测到可用节点：' + (out || '核心或主组节点暂时不通，稍后再点一次。');
        else if (out) note.textContent = out;
      });
    }).catch(e => { note.textContent = label + '没成功：' + errText(e); }).then(() => {
      busy = false;
      [btnRun, btnEn, btnRt].forEach(b => { b.disabled = false; });
      btnRun.textContent = '立即评分';
    });
  }
  btnRun.addEventListener('click', ev => { ev.preventDefault(); act('run', '立即评分'); });
  btnEn.addEventListener('click', ev => { ev.preventDefault(); act(cur.enabled ? 'disable' : 'enable', '自动切换'); });
  btnRt.addEventListener('click', ev => { ev.preventDefault(); act(cur.route ? 'route-off' : 'route-on', '评分组接管'); });
  draw(null); read();
  poll.add(() => { if (!box.isConnected || document.hidden) return Promise.resolve(); return read(); }, 15);
}
return baseclass.extend({ attach: attach });
__HP_SCORE_JS__
  cat > "$WORK/hp-score-acl.json" <<'__HP_SCORE_ACL__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy composite score ranking",
    "read": { "file": { "/etc/homeproxy/scripts/hp-score.sh status": ["exec"] } },
    "write": { "file": {
      "/etc/homeproxy/scripts/hp-score.sh run": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh enable": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh disable": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh route-on": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh route-off": ["exec"]
    } }
  }
}
__HP_SCORE_ACL__
}
hp_score_stage() {
  if ! grep -Fq "'require homeproxy-score as hpScore';" "$WORK/client.js"; then
    replace_once "$WORK/client.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-score as hpScore';" || fail '评分模块依赖插入失败'
  fi
  if ! grep -Fq 'hpScore.attach(node);' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "return m\.render\(\)\.then\([^{}]*=>[[:space:]]*\{" ' hpScore.attach(node);' || fail '评分排行卡插入失败'
  fi
  if ! grep -Fq 'HP_SCORE_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "system('mkdir -p ' + RUN_DIR);" "$WORK/hp-score-generator.txt" || fail '评分生成器锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" 'HP_SCORE_V1' 'HP_SCORE_V1 end' "$WORK/hp-score-generator.txt" || fail '评分生成器旧块升级失败'
  fi
  [ "$(grep -cF 'HP_SCORE_V1 end' "$WORK/generate_client.uc")" = 1 ] || fail '评分生成器代码块重复/残缺'
  if ! grep -Fq "'hp-score-out'" "$WORK/homeproxy.uc"; then
    if grep -Fq "'hp-ovpn-auto-3']" "$WORK/homeproxy.uc"; then
      replace_once "$WORK/homeproxy.uc" "'hp-ovpn-auto-3']" "'hp-ovpn-auto-3', 'hp-score-out']" || fail '评分组白名单注入失败'
    else
      say '警告：homeproxy.uc 分流白名单锚点未找到，评分组可能被节点清理改回主节点'
    fi
  fi
  sh -n "$WORK/hp-score.sh" || fail '评分入口脚本预检失败'
  if command -v ucode >/dev/null 2>&1; then
    ucode -c -o "$WORK/hp-score.ucb" "$WORK/hp-score.uc" || fail '评分 ucode 预检失败'
    rm -f "$WORK/hp-score.ucb"
    ucode "$WORK/hp-score.uc" selftest || fail '评分逻辑自测失败'
  fi
}
hp_score_install() {
  cp "$WORK/hp-score.uc" "$HP_SCRIPT/hp-score.uc"
  cp "$WORK/hp-score.sh" "$HP_SCRIPT/hp-score.sh"
  chmod 0755 "$HP_SCRIPT/hp-score.uc" "$HP_SCRIPT/hp-score.sh"
  cp "$WORK/homeproxy-score.js" "$CUSTOM/homeproxy-score.js"
  ln -sf '../custom-layer/homeproxy-score.js' "$RESOURCE/homeproxy-score.js"
  mkdir -p "${HPL_ROOT:-}/usr/share/rpcd/acl.d"
  cp "$WORK/hp-score-acl.json" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-score.json"
  if [ -z "${HPL_ROOT:-}" ]; then
    [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
    hp_session_regrant
  fi
  if [ -z "${HPL_ROOT:-}" ]; then
    mkdir -p /etc/crontabs
    touch "$HP_CRONTAB"
    sed -i '/#hp-score/d' "$HP_CRONTAB"
    echo '*/30 * * * * /etc/homeproxy/scripts/hp-score.sh cron #hp-score' >> "$HP_CRONTAB"
    [ ! -x /etc/init.d/cron ] || /etc/init.d/cron restart >/dev/null 2>&1 || true
  fi
  say '综合评分已安装：每 30 分钟连续分批测完全部主组（手动立即评分不变），默认关自动切换/接管，客户端页排行卡开关。'
}


# HP_CARDS_V1：客户端页卡片自定义排版（lee 2026-12-14：像 Vantage 示例一样自己拖动排列）
# 主要开关/网络质量测速/综合评分/表单分区等现有卡片收进一个网格板：
# 「自定义排版」后拖动手柄排序（也可上下移）、调宽（1-4 格）、隐藏/显示，
# 「完成并保存」把布局存路由器 /etc/homeproxy/cards-layout.txt（所有浏览器一致），
# 路由器保存失败才退回浏览器 localStorage 并在工具栏标明。复位清掉布局回默认顺序。
# 搬的是原卡片节点本身（表单行/控件/事件全保留），只改顺序和显隐，不碰保存逻辑；
# 标签页内部的分区不搬，避免把标签内容拽出标签页。
hp_cards_payloads() {
  cat > "$WORK/hp-cards.sh" <<'__HP_CARDS_SH__'
#!/bin/sh
# HP_CARDS_V1 布局存取：o=id,id;h=id;w=id=2 这种安全字符格式，不存标题、不存任意文本
set -eu
F=/etc/homeproxy/cards-layout.txt
case "${1:-get}" in
  get) [ -s "$F" ] && cat "$F" || true ;;
  set)
    v="${2:-}"
    [ "${#v}" -le 4096 ] || exit 2
    case "$v" in *[!A-Za-z0-9_,\;=:-]*) exit 2 ;; esac
    mkdir -p /etc/homeproxy
    printf '%s' "$v" > "$F.tmp" && mv "$F.tmp" "$F"
    chmod 0644 "$F" 2>/dev/null || true
    echo '布局已保存到路由器'
    ;;
  reset) rm -f "$F"; echo '布局已复位' ;;
  *) echo '用法：hp-cards.sh [get|set 布局|reset]' >&2; exit 2 ;;
esac
__HP_CARDS_SH__
  cat > "$WORK/homeproxy-cards.js" <<'__HP_CARDS_JS__'
'use strict';
'require baseclass';
'require fs';
/* HP_CARDS_V1 客户端页卡片自定义排版：拖动排序/调宽/隐藏，布局存路由器 */
const SCRIPT = '/etc/homeproxy/scripts/hp-cards.sh';
const LSKEY = 'hp-cards-layout-v5'; /* HP_REBUILD_V5 */
const LOCKED_FULL = {}; /* HP_REBUILD_V5: no locked tracks, Vantage pack */
const COLORS = ['#3a86ff', '#ff4d6d', '#06d6a0', '#f5a524', '#7b2ff7', '#12bfc4', '#ff6b35', '#e0409a'];
const CSS = `
#hp-cards-toolbar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;width:100%;box-sizing:border-box;margin:0 0 10px;padding:8px 10px;border:2px solid #12bfc4;border-radius:18px;background:var(--hp-card,rgba(255,255,255,.82));color:var(--hp-ink,#0b2a4a)}
#hp-cards-toolbar .hp-cards-title{padding:4px 16px;border:2px solid #e0409a;border-radius:999px;background:var(--hp-wash,rgba(228,240,252,.75));font-size:15px;font-weight:700;line-height:1.3}
#hp-cards-toolbar button{border:2px solid #3a86ff;border-radius:999px;padding:4px 16px;min-height:36px;background:var(--hp-wash,#eef6ff);color:var(--hp-ink,#0b2a4a);font-weight:700;cursor:pointer}
#hp-cards-toolbar button.hp-cards-done{border-color:#067a44;background:#0a9d58;color:#fff}
#hp-cards-toolbar .hp-cards-status{font-size:12.5px;color:var(--hp-muted,#33506e)}
#hp-cardboard{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px;align-items:start;grid-auto-flow:dense;width:100%;box-sizing:border-box;margin:0 0 12px}
#hp-cardboard .hp-cardwrap{min-width:0;position:relative;box-sizing:border-box}
#hp-cardboard .hp-cardwrap[data-span="1"]{grid-column:span 1}
#hp-cardboard .hp-cardwrap[data-span="2"]{grid-column:span 2}
#hp-cardboard .hp-cardwrap[data-span="3"]{grid-column:span 3}
#hp-cardboard .hp-cardwrap[data-span="4"]{grid-column:span 4}
#hp-cardboard .hp-cardwrap>*:not(.hp-cardbar){margin:0!important;width:100%!important;max-width:100%!important;box-sizing:border-box}
#hp-cardboard .hp-cardbar{display:none}
#hp-cardboard.editing .hp-cardwrap{outline:2px dashed var(--hpc,#3a86ff);outline-offset:3px;border-radius:18px}
#hp-cardboard.editing .hp-cardbar{display:flex;flex-wrap:wrap;align-items:center;gap:6px;margin:0 0 8px;padding:6px 8px;border:2px solid var(--hpc,#3a86ff);border-radius:999px;background:var(--hp-wash,rgba(228,240,252,.9));color:var(--hp-ink,#0b2a4a)}
#hp-cardboard .hp-cardbar .hp-cardname{font-weight:700;font-size:14px;padding:2px 10px;border:2px solid var(--hpc,#3a86ff);border-radius:999px;background:var(--hp-card,rgba(255,255,255,.85))}
#hp-cardboard .hp-cardbar button{border:2px solid var(--hpc,#3a86ff);border-radius:999px;padding:2px 12px;min-height:32px;background:var(--hp-card,rgba(255,255,255,.85));color:var(--hp-ink,#0b2a4a);font-weight:700;cursor:pointer}
#hp-cardboard .hp-cardbar .hp-drag{cursor:grab;touch-action:none;user-select:none;-webkit-user-select:none}
#hp-cardboard .hp-cardbar .hp-drag:active{cursor:grabbing}
#hp-cardboard .hp-cardwrap.hp-card-hidden{display:none}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden{display:block;opacity:.75}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden>*:not(.hp-cardbar){display:none!important}
#hp-cardboard .hp-card-ph{border:2px dashed #e0409a;border-radius:18px;box-sizing:border-box;background:rgba(224,64,154,.08)}
#hp-cardboard .hp-cardwrap.hp-dragging{box-shadow:0 14px 34px -12px rgba(0,60,80,.65);opacity:.96}
.hp-score-rows{max-height:430px;overflow:auto}
#view .cbi-value{display:flex;align-items:flex-start;gap:12px;width:100%;box-sizing:border-box}
#view .cbi-value>.cbi-value-title{flex:0 0 clamp(170px,24%,300px);box-sizing:border-box}
#view .cbi-value>.cbi-value-field{flex:1 1 auto;min-width:0;box-sizing:border-box}
#view .cbi-dynlist{display:flex;flex-wrap:wrap;gap:8px;justify-content:flex-start;align-items:center;width:100%;box-sizing:border-box}
#view .cbi-dynlist>*{margin:0!important}
#view .cbi-value.hp-collapsed>.cbi-value-field,#view .cbi-value.hp-collapsed>.cbi-value-description{display:none!important}
.hp-collapse-btn{display:inline-flex;align-items:center;white-space:nowrap;flex:none;border:2px solid #12bfc4;border-radius:999px;padding:2px 12px;min-height:32px;margin-left:8px;background:var(--hp-wash,#eef6ff);color:var(--hp-ink,#0b2a4a);font-weight:700;cursor:pointer;vertical-align:middle}
@media(max-width:760px){#view .cbi-value{flex-wrap:wrap}#view .cbi-value>.cbi-value-title{flex:1 1 100%}}
@media(max-width:1100px){#hp-cardboard{grid-template-columns:repeat(2,minmax(0,1fr))}#hp-cardboard .hp-cardwrap[data-span="3"],#hp-cardboard .hp-cardwrap[data-span="4"]{grid-column:span 2}}
@media(max-width:700px){#hp-cardboard{grid-template-columns:minmax(0,1fr)}#hp-cardboard .hp-cardwrap[data-span]{grid-column:span 1}}
/* HP_SCREEN15: lee 15 screenshots - headline once on top, dense full width, no truncation */
#hp-headline{display:flex;flex-wrap:wrap;align-items:center;gap:8px;width:100%;box-sizing:border-box;margin:0 0 8px;padding:6px 10px;border:2px solid #3a86ff;border-radius:18px;background:var(--hp-card,rgba(255,255,255,.82));color:var(--hp-ink,#0b2a4a)}
#hp-headline h2{margin:0!important;padding:2px 16px!important;border:2px solid #3a86ff;border-radius:999px;font-size:18px;line-height:1.35}
#hp-headline .cbi-map-descr{flex:1 1 320px;margin:0!important;padding:4px 14px;border:2px solid #ff4d6d;border-radius:999px;white-space:normal;overflow-wrap:anywhere}
.hp-dup-row,.hp-dup-head{display:none!important}
#hp-cardboard .hp-cardwrap{overflow:visible}
#hp-cardboard .hp-score-row{flex-wrap:wrap;border-radius:18px}
#hp-cardboard .hp-score-note,#hp-cardboard .hp-netq-note{white-space:normal;overflow-wrap:anywhere;max-height:none}
#view .cbi-section{width:100%;max-width:100%;box-sizing:border-box}
#view .cbi-value{display:grid;grid-template-columns:minmax(170px,240px) minmax(0,1fr);align-items:start;column-gap:12px}
#view .cbi-value>.cbi-value-title{width:auto;min-width:0}
#view .cbi-value>.cbi-value-field{width:100%;min-width:0;justify-self:start;text-align:left}
#view .cbi-value-field .cbi-dynlist,#view .cbi-value-field .cbi-dropdown{justify-content:flex-start;margin-left:0;margin-right:auto;text-align:left}
/* HP_REBUILD_V2: removed forced-show all dropdown options */
#view .cbi-value.hp-dns-row .cbi-dynlist{justify-content:flex-start!important}
.hp-dns-warn{display:inline-block;margin:4px 0;padding:2px 12px;border:2px solid #e5484d;border-radius:999px;color:#c5221f;font-weight:700}
#maincontent .cbi-page-actions{position:sticky!important;bottom:6px;z-index:60;display:flex;flex-wrap:wrap;justify-content:flex-end;gap:8px;width:100%;box-sizing:border-box;margin:10px 0 0!important;padding:8px 10px!important;border:2px solid #12bfc4;border-radius:18px;background:var(--hp-card,rgba(255,255,255,.94));box-shadow:0 8px 22px -12px rgba(0,60,80,.6)}
#view .cbi-value-field .cbi-dropdown,#view .cbi-value-field .cbi-dynlist{width:100%!important;max-width:100%!important;min-width:0!important;box-sizing:border-box}
#view .cbi-dropdown>ul{max-width:100%!important;min-width:0!important;box-sizing:border-box}
#view .cbi-dropdown>ul>li,#view .cbi-dynlist>.item{max-width:100%!important;min-width:0!important;box-sizing:border-box;overflow-wrap:anywhere;word-break:break-all}
#view .cbi-dynlist>.item>span{display:block;min-width:0;max-width:100%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
#view .cbi-value-field input,#view .cbi-value-field select{max-width:100%!important;min-width:0!important;box-sizing:border-box}
#view .cbi-value-title{display:flex;align-items:center;flex-wrap:wrap;gap:6px;min-width:0}
@media(max-width:760px){#view .cbi-value{grid-template-columns:minmax(0,1fr)}}

/* HP_REBUILD_V2: lee 2026-12-15 12 screenshots */
#view .cbi-dropdown{position:relative!important;overflow:visible!important}
#view .cbi-dropdown>ul{list-style:none!important;margin:0!important;padding:4px!important;box-sizing:border-box}
#view .cbi-dropdown:not([open])>ul>li:not([selected]){display:none!important}
#view .cbi-dropdown:not([open])>ul>li[selected]{display:block!important;white-space:normal;overflow-wrap:anywhere}
#view .cbi-dropdown[open]>ul{position:absolute!important;z-index:1000!important;top:calc(100% + 4px);left:0;right:0;max-height:340px;overflow-y:auto;background:var(--hp-card,#fff)!important;border:2px solid var(--hc,#3a86ff)!important;border-radius:18px!important;box-shadow:0 14px 34px -14px rgba(0,60,80,.65)!important}
#view .cbi-dropdown[open]>ul>li{display:block!important;visibility:visible!important;opacity:1!important;padding:7px 14px!important;margin:3px 0!important;border:2px solid transparent;border-radius:999px!important;white-space:normal;overflow-wrap:anywhere;cursor:pointer}
#view .cbi-dropdown[open]>ul>li:hover,#view .cbi-dropdown[open]>ul>li[selected]{border-color:var(--hc,#3a86ff)!important;background:var(--hp-wash,#eef6ff)!important}
#view .cbi-dropdown>input{max-width:100%!important;box-sizing:border-box}
.cbi-tabmenu>li>a,#view .cbi-tabmenu>li>a{border-radius:999px!important}
.cbi-tabmenu>li.cbi-tab>a,#view .cbi-tabmenu>li.cbi-tab>a{border-radius:999px!important}
#view .cbi-value{grid-template-columns:minmax(150px,230px) minmax(0,1fr)!important}
#view .cbi-value-field>input[type=text],#view .cbi-value-field>input[type=url],#view .cbi-value-field>select{width:min(100%,560px)!important}
#view .cbi-value-field>input[type=number]{width:min(100%,220px)!important}
#view .cbi-value-field>.cbi-dropdown,#view .cbi-value-field>.cbi-dynlist{width:min(100%,760px)!important}
.hp-ovpn-card{margin:14px 0;padding:12px 14px;border:2px solid #7b2ff7;border-radius:18px;background:var(--hp-wash,rgba(228,240,252,.55));box-sizing:border-box}
.hp-ovpn-card>h4{display:inline-block;margin:0 0 10px;padding:4px 16px;border:2px solid #7b2ff7;border-radius:999px;background:var(--hp-card,#fff);color:var(--hp-ink,#0b2a4a);font-size:15px}
#hp-headline #status_bar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;flex:1 1 320px;min-width:0}
.hp-netq .hp-netq-fg .hp-grp{display:none!important}
.hp-netq .hp-netq-fg .hp-netq-card,.hp-netq .hp-netq-cn .hp-netq-card{border-radius:999px!important;min-height:54px!important}
.modal .modal-title,.modal header{background:linear-gradient(90deg,#3a86ff,#12bfc4)!important;color:#06283d!important;border-radius:18px 18px 0 0!important}
@media(max-width:760px){#view .cbi-value{grid-template-columns:minmax(0,1fr)!important}}

/* HP_REBUILD_V3 cards: full width, no right blank, headline descr unboxed */
#hp-cardboard{grid-template-columns:repeat(4,minmax(0,1fr))!important;width:100%!important}
#hp-cardboard .hp-cardwrap[data-locked="1"]{grid-column:span 4!important}
#hp-headline{display:block!important;width:100%!important;box-sizing:border-box!important}
#hp-headline h2{display:inline-flex!important;width:auto!important;max-width:100%!important}
#hp-headline .cbi-map-descr{display:block!important;width:100%!important;max-width:100%!important;flex:none!important;background:transparent!important;border:0!important;border-left:3px solid #12bfc4!important;border-radius:0!important;padding:2px 0 2px 10px!important;margin:6px 0 0!important;font-size:12.5px!important;font-weight:400!important;color:#5b7689!important;white-space:normal!important;overflow:visible!important;overflow-wrap:anywhere!important;box-sizing:border-box!important}
#hp-headline #status_bar{display:flex!important;flex-wrap:wrap!important;width:100%!important;margin-top:8px!important}
#view .cbi-value{grid-template-columns:190px minmax(0,1fr)!important}
#view .cbi-value-field>input[type=text],#view .cbi-value-field>input[type=url],#view .cbi-value-field>select,#view .cbi-value-field>.cbi-dropdown,#view .cbi-value-field>.cbi-dynlist{width:100%!important;max-width:100%!important}
#view .cbi-dynlist{justify-content:flex-start!important;width:100%!important}
#view .cbi-dynlist>.item{flex:1 1 320px!important;margin:0!important;padding-right:46px!important;border-radius:18px!important}
#view .cbi-value-description{background:transparent!important;border:0!important;border-left:3px solid #12bfc4!important;border-radius:0!important;font-size:12.5px!important;font-weight:400!important;color:#5b7689!important;padding:2px 0 2px 10px!important}
@media(max-width:760px){#view .cbi-value{grid-template-columns:minmax(0,1fr)!important}}
/* HP_REBUILD_V5 Vantage pack: absolute free placement, auto splice */
#hp-cardboard{display:block!important;position:relative!important}
#hp-cardboard .hp-cardwrap{position:absolute!important;transition:left .18s ease,top .18s ease,width .18s ease}
#hp-cardboard .hp-cardwrap.hp-dragging{transition:none!important;z-index:10000}
#hp-cardboard .hp-ghost{position:absolute;border:2px dashed #e0409a;border-radius:18px;background:rgba(224,64,154,.08);box-sizing:border-box;pointer-events:none;z-index:1}
#hp-cardboard.editing .hp-subdrag{cursor:grab!important;outline:2px dashed rgba(18,191,196,.55);outline-offset:2px}
#hp-cardboard.editing .cbi-value.hp-subdrag{outline:2px dashed rgba(224,64,154,.5);outline-offset:2px;border-radius:18px}
#hp-cardboard .hp-sub-ph{border:2px dashed #e0409a;border-radius:999px;box-sizing:border-box;flex:none}
#view .hp-netq-grid,#view .hp-score-rows{display:flex!important;flex-wrap:wrap!important;gap:8px!important}
#view .hp-netq-card{flex:1 1 180px!important}
#view .hp-score-row{flex:1 1 320px!important}
`;
function el(tag, cls, text) { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; if (tag === 'button') n.type = 'button'; return n; }
function sid(s) { return String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 48) || 'card'; }
function attach(root) {
  if (!root || root.querySelector('#hp-cardboard')) return;
  if (!document.getElementById('hp-cards-css')) {
    const st = el('style'); st.id = 'hp-cards-css'; st.textContent = CSS;
    (document.head || document.documentElement).appendChild(st);
  }
  const toolbar = el('div'); toolbar.id = 'hp-cards-toolbar';
  const title = el('span', 'hp-cards-title', '卡片排版');
  const btnEdit = el('button', null, '自定义排版');
  const btnDone = el('button', 'hp-cards-done', '完成并保存');
  const btnCancel = el('button', null, '取消');
  const btnReset = el('button', null, '复位');
  const status = el('span', 'hp-cards-status', '点「自定义排版」大项小项全可拖自动接合，说明跟随对应项');
  btnDone.style.display = 'none'; btnCancel.style.display = 'none'; btnReset.style.display = 'none';
  toolbar.append(title, btnEdit, btnDone, btnCancel, btnReset, status);
  const board = el('div'); board.id = 'hp-cardboard';
  /* 片头只出现一次且在最前：把 map 的 h2+说明搬到 view 顶部一行，重复的藏掉 */
  (function headline() {
    const heads = Array.prototype.slice.call(root.querySelectorAll('.cbi-map > h2, .cbi-map > .cbi-map-descr, #view > h2'));
    if (!heads.length) return;
    let bar = root.querySelector('#hp-headline');
    if (!bar) { bar = el('div'); bar.id = 'hp-headline'; }
    const seen = {};
    heads.forEach(h => {
      const key = h.tagName + ':' + (h.textContent || '').trim();
      if (seen[key]) { h.classList.add('hp-dup-head'); return; }
      seen[key] = 1; bar.appendChild(h);
    });
    if (root.firstElementChild !== bar) root.insertBefore(bar, root.firstChild);
  })();
  const map = root.querySelector('.cbi-map');
  if (map) {
    /* 标题片头（h2+说明）永远在最前：工具栏/卡片板插到片头之后、第一个分区之前 */
    const anchor = map.querySelector(':scope > .cbi-section, :scope > .cbi-page-actions');
    if (anchor) { map.insertBefore(toolbar, anchor); map.insertBefore(board, anchor); }
    else { map.appendChild(toolbar); map.appendChild(board); }
    const hl = root.querySelector('#hp-headline');
    if (hl && hl.nextSibling !== toolbar && toolbar.parentElement === map) { /* board stays in map, headline already first */ }
  } else { root.insertBefore(board, root.firstChild); root.insertBefore(toolbar, board); }

  let state = { order: [], hidden: {}, span: {}, col: {} };
  let defaults = [];
  let editing = false, snapshot = null, applying = false, saveWhere = '路由器';
  const wraps = () => Array.prototype.slice.call(board.querySelectorAll(':scope > .hp-cardwrap'));
  const clone = (s) => JSON.parse(JSON.stringify(s));
  function serialize() {
    const o = wraps().map(w => w.dataset.cardId);
    const h = o.filter(id => state.hidden[id]);
    const w = o.filter(id => state.span[id] && state.span[id] !== 4).map(id => id + '=' + state.span[id]);
    const c = o.filter(id => state.col[id]).map(id => id + '=' + state.col[id]);
    return 'o:' + o.join(',') + ';h:' + h.join(',') + ';w:' + w.join(',') + ';c:' + c.join(',');
  }
  function parse(s) {
    const out = { order: [], hidden: {}, span: {}, col: {} };
    String(s || '').split(';').forEach(part => {
      const i = part.indexOf(':'); if (i < 0) return;
      const k = part.slice(0, i), v = part.slice(i + 1);
      if (!v) return;
      if (k === 'o') out.order = v.split(',').filter(Boolean);
      if (k === 'h') v.split(',').filter(Boolean).forEach(id => { out.hidden[id] = 1; });
      if (k === 'w') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 1 && n <= 4) out.span[a[0]] = n; });
      if (k === 'c') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 0 && n <= 3) out.col[a[0]] = n; });
    });
    return out;
  }
  function refreshBars() {
    wraps().forEach((w, i) => {
      w.style.setProperty('--hpc', COLORS[i % COLORS.length]);
      w.dataset.locked = '';
      w.dataset.span = String(state.span[w.dataset.cardId] || 4);
      w.classList.toggle('hp-card-hidden', !!state.hidden[w.dataset.cardId]);
      const hb = w.querySelector('.hp-hidebtn');
      if (hb) hb.textContent = state.hidden[w.dataset.cardId] ? '显示' : '隐藏';
      const wb = w.querySelector('.hp-widthval');
      if (wb) wb.textContent = '宽 ' + (state.span[w.dataset.cardId] || 4) + '/4 · 列 ' + ((state.col[w.dataset.cardId]||0)+1);
    });
  }
  function colsNow(){ const bw=board.clientWidth||root.clientWidth||1200; return bw>1100?4:bw>700?2:1; }
  function pack(items,cols,gap){ /* Vantage layout.pack: column bottoms, stretch short column */
    const bottoms=Array(cols).fill(0),last=Array(cols).fill(null),rects={};
    const stretch=(col,top)=>{ const id=last[col],r=id&&rects[id]; if(!r)return; const g=top-bottoms[col]; if(g<=0)return;
      for(let j=r.c;j<r.c+r.w;j++) if(last[j]!==id) return; r.h+=g;
      for(let j=r.c;j<r.c+r.w;j++) if(last[j]===id) bottoms[j]=r.top+r.h+gap; };
    items.forEach(it=>{ const w=Math.max(1,Math.min(cols,it.w|0)),at=Math.max(0,Math.min(cols-w,it.c|0)); let top=0;
      for(let i=at;i<at+w;i++) top=Math.max(top,bottoms[i]);
      for(let i=at;i<at+w;i++) stretch(i,top);
      rects[it.id]={c:at,w:w,top:top,h:Math.max(0,it.h||0)};
      for(let i=at;i<at+w;i++){bottoms[i]=top+rects[it.id].h+gap;last[i]=it.id;} });
    const end=Math.max.apply(null,bottoms.concat([0]));
    for(let c=0;c<cols;c++) stretch(c,end);
    return {rects:rects,height:Math.max(0,Math.max.apply(null,bottoms.concat([0]))-gap)};
  }
  let lastRects={}, dragId=null;
  function applyLayout(){
    const list=wraps(), rank=w=>{const oi=state.order.indexOf(w.dataset.cardId); if(oi>=0)return oi;
      if(w.dataset.cardId==='headline')return -1; const di=defaults.indexOf(w.dataset.cardId); return 1000+(di>=0?di:999);};
    const sorted=list.slice().sort((a,b)=>rank(a)-rank(b));
    if(sorted.some((w,i)=>w!==list[i])){applying=true;sorted.forEach(w=>board.appendChild(w));applying=false;}
    const cols=colsNow(),gap=12,bw=board.clientWidth||root.clientWidth||1200,step=(bw+gap)/cols;
    const shown=sorted.filter(w=>editing||!state.hidden[w.dataset.cardId]);
    shown.forEach(w=>{const id=w.dataset.cardId,span=Math.min(cols,state.span[id]||4);
      w.style.width=(span*step-gap)+'px'; w.style.display='';});
    sorted.filter(w=>!shown.includes(w)).forEach(w=>{w.style.display='none';});
    const items=shown.map(w=>({id:w.dataset.cardId,c:Math.min(cols-Math.min(cols,state.span[w.dataset.cardId]||4),state.col[w.dataset.cardId]||0),w:Math.min(cols,state.span[w.dataset.cardId]||4),h:w.offsetHeight}));
    const p=pack(items,cols,gap); lastRects=p.rects; board.style.height=p.height+'px';
    shown.forEach(w=>{const r=p.rects[w.dataset.cardId]; if(!r||w.dataset.cardId===dragId)return;
      w.style.left=(r.c*step)+'px'; w.style.top=r.top+'px';});
    refreshBars();
  }
  function syncOrder() { state.order = wraps().map(w => w.dataset.cardId); }
  function move(w, dir) {
    const list = wraps(), i = list.indexOf(w), j = i + dir;
    if (j < 0 || j >= list.length) return;
    if (dir < 0) board.insertBefore(w, list[j]); else board.insertBefore(list[j], w);
    syncOrder(); applyLayout();
  }
  function startDrag(ev,w){ /* Vantage dragMove: pointer -> column + target, live repack, ghost */
    if(!editing||(ev.button!=null&&ev.button!==0))return; ev.preventDefault();
    const id=w.dataset.cardId,rect=w.getBoundingClientRect(),br0=board.getBoundingClientRect();
    const gx=ev.clientX-rect.left,gy=ev.clientY-rect.top; dragId=id;
    const ghost=el('div','hp-ghost'); board.appendChild(ghost);
    w.classList.add('hp-dragging'); w.style.width=rect.width+'px';
    const onMove=e=>{ const br=board.getBoundingClientRect(),cols=colsNow(),gap=12,step=(br.width+gap)/cols;
      const x=e.clientX-br.left-gx,y=e.clientY-br.top-gy;
      w.style.left=x+'px'; w.style.top=y+'px';
      const span=Math.min(cols,state.span[id]||4);
      state.col[id]=Math.max(0,Math.min(cols-span,Math.round(x/step)));
      const px=e.clientX-br.left,py=e.clientY-br.top; let target=null,after=false;
      wraps().forEach(c=>{ if(c===w||state.hidden[c.dataset.cardId])return; const r=lastRects[c.dataset.cardId]; if(!r)return;
        const rx=r.c*step,rw=r.w*step-gap;
        if(px>=rx&&px<=rx+rw&&py>=r.top&&py<=r.top+r.h){target=c;after=py>r.top+r.h/2;} });
      if(target){ const list=wraps(),from=list.indexOf(w); board.removeChild(w);
        const ref=after?target.nextSibling:target; board.insertBefore(w,ref); syncOrder(); }
      applyLayout(); const r=lastRects[id];
      if(r){ghost.style.left=(r.c*step)+'px';ghost.style.top=r.top+'px';ghost.style.width=(r.w*step-gap)+'px';ghost.style.height=r.h+'px';}
      if(e.clientY<64)window.scrollBy(0,-8); else if(e.clientY>window.innerHeight-64)window.scrollBy(0,8);
    };
    const onUp=()=>{ document.removeEventListener('pointermove',onMove);document.removeEventListener('pointerup',onUp);document.removeEventListener('pointercancel',onUp);
      ghost.remove(); dragId=null; w.classList.remove('hp-dragging'); syncOrder(); applyLayout(); };
    document.addEventListener('pointermove',onMove);document.addEventListener('pointerup',onUp);document.addEventListener('pointercancel',onUp);
  }

  function subId(n){ if(n.dataset.hpSubId)return n.dataset.hpSubId;
    const base=n.dataset.name||n.id||((n.querySelector('.cbi-value-title')||n).textContent||'').trim().slice(0,40);
    let h=0; for(let i=0;i<base.length;i++)h=(h*31+base.charCodeAt(i))>>>0;
    n.dataset.hpSubId='s'+h.toString(36); return n.dataset.hpSubId; }
  function subParentKey(n){ const w=n.closest('.hp-cardwrap'); return (w?w.dataset.cardId:'root')+'/'+(n.parentElement?n.parentElement.className:''); }
  function saveSub(){ try{ const map=JSON.parse(localStorage.getItem('hp-sub-order-v5')||'{}');
    root.querySelectorAll('.hp-subdrag').forEach(n=>{ const k=subParentKey(n); map[k]=map[k]||[];
      const id=subId(n); if(!map[k].includes(id))map[k].push(id); });
    root.querySelectorAll('.hp-subdrag').forEach(n=>{ const k=subParentKey(n);
      map[k]=Array.prototype.slice.call(n.parentElement.children).filter(c=>c.classList&&c.classList.contains('hp-subdrag')).map(subId); });
    localStorage.setItem('hp-sub-order-v5',JSON.stringify(map)); }catch(e){} }
  function restoreSub(){ try{ const map=JSON.parse(localStorage.getItem('hp-sub-order-v5')||'{}');
    Object.keys(map).forEach(k=>{ const nodes=Array.prototype.slice.call(root.querySelectorAll('.hp-subdrag')).filter(n=>subParentKey(n)===k);
      if(nodes.length<2)return; const parent=nodes[0].parentElement;
      map[k].forEach(id=>{ const n=nodes.find(x=>subId(x)===id); if(n&&n.parentElement===parent)parent.appendChild(n); }); });
  }catch(e){} }
  function subDrag(node){ /* small cards/capsules: drag within flex group, placeholder auto-splices */
    if(node.dataset.hpSub)return; node.dataset.hpSub='1'; node.classList.add('hp-subdrag');
    node.addEventListener('pointerdown',ev=>{ if(!editing||(ev.button!=null&&ev.button!==0))return;
      if(ev.target.closest('input,select,textarea,a,.cbi-button-remove'))return;
      ev.preventDefault(); const r=node.getBoundingClientRect(),ph=el('div','hp-sub-ph');
      ph.style.width=r.width+'px';ph.style.height=r.height+'px'; node.parentElement.insertBefore(ph,node);
      const dx=ev.clientX-r.left,dy=ev.clientY-r.top;
      Object.assign(node.style,{position:'fixed',left:r.left+'px',top:r.top+'px',width:r.width+'px',zIndex:10001,pointerEvents:'none'});
      const mv=e=>{node.style.left=(e.clientX-dx)+'px';node.style.top=(e.clientY-dy)+'px';
        const under=document.elementFromPoint(e.clientX,e.clientY);
        const t=under&&under.closest?under.closest('.hp-subdrag'):null;
        if(t&&t!==node&&t.parentElement){const tr=t.getBoundingClientRect();
          const after=e.clientX>tr.left+tr.width/2||e.clientY>tr.top+tr.height/2;
          t.parentElement.insertBefore(ph,after?t.nextSibling:t);} };
      const up=()=>{document.removeEventListener('pointermove',mv);document.removeEventListener('pointerup',up);
        ph.parentElement.insertBefore(node,ph);ph.remove();
        ['position','left','top','width','zIndex','pointerEvents'].forEach(k=>node.style[k]=''); saveSub(); applyLayout();};
      document.addEventListener('pointermove',mv);document.addEventListener('pointerup',up); });
  }
  function wrapCard(node, id, name) {
    const w = el('div', 'hp-cardwrap'); w.dataset.cardId = id;
    const bar = el('div', 'hp-cardbar');
    const handle = el('button', 'hp-drag', '⠿ 拖动');
    handle.title = '按住拖动排序';
    handle.addEventListener('pointerdown', ev => startDrag(ev, w));
    const up = el('button', null, '↑'); up.title = '上移';
    const down = el('button', null, '↓'); down.title = '下移';
    const narrower = el('button', null, '宽−');
    const wider = el('button', null, '宽＋');
    const widthVal = el('span', 'hp-widthval', '宽 4/4');
    const hide = el('button', 'hp-hidebtn', '隐藏');
    up.addEventListener('click', ev => { ev.preventDefault(); move(w, -1); });
    down.addEventListener('click', ev => { ev.preventDefault(); move(w, 1); });
    narrower.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.max(1, (state.span[id] || 4) - 1); applyLayout(); });
    wider.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.min(4, (state.span[id] || 4) + 1); applyLayout(); });
    hide.addEventListener('click', ev => { ev.preventDefault(); if (state.hidden[id]) delete state.hidden[id]; else state.hidden[id] = 1; applyLayout(); });
    bar.append(handle, el('span', 'hp-cardname', name), up, down, narrower, widthVal, wider, hide);
    w.appendChild(bar);
    board.appendChild(w);
    w.appendChild(node);
    return w;
  }
  function pageFixes() {
    /* OpenVPN 间隔强制 1800：旧值 300 直接改面板值并同步说明 */
    root.querySelectorAll('.cbi-value[data-name="hp_ovpn_auto_interval"] input').forEach(inp => {
      const v = parseInt(inp.value, 10);
      if (!inp.dataset.hpFixed && (!v || v < 1800)) { inp.dataset.hpFixed = '1'; inp.value = '1800'; inp.dispatchEvent(new Event('change', { bubbles: true })); }
      const row = inp.closest('.cbi-value');
      if (row) row.querySelectorAll('.cbi-value-description').forEach(d => { d.textContent = d.textContent.replace(/默认 300。?/g, '统一 1800 秒（30 分钟）。'); });
    });
    /* DNS 行左对齐 + 海外 DNS 为空提示 */
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      const name = row.dataset.name || '';
      if (name !== 'dns_server' && name !== 'china_dns_server') return;
      row.classList.add('hp-dns-row');
      const field = row.querySelector('.cbi-value-field');
      if (!field || field.querySelector('.hp-dns-warn')) return;
      const items = field.querySelectorAll('.cbi-dynlist > .item, input[type="hidden"][value]');
      const has = Array.prototype.some.call(items, n => (n.value || n.textContent || '').trim());
      if (!has) field.appendChild(el('span', 'hp-dns-warn', (name === 'dns_server' ? '海外 DNS 为空' : '国内 DNS 为空') + '：保存前请选一个，或重装层脚本自动补默认'));
    });
    /* 路由端口等下拉：点击时把被误藏的选项全部放出来，保留全部选项 */
    root.querySelectorAll('.cbi-dropdown').forEach(dd => {
      if (dd.dataset.hpGuard) return; dd.dataset.hpGuard = '1';
      dd.addEventListener('click', () => {
        dd.querySelectorAll('ul > li').forEach(li => { li.classList.remove('hp-dup-hide'); li.style.removeProperty('display'); });
      }, true);
    });
  }
  function collapseDefaultOff() {
    pageFixes();
    /* OpenVPN 测速组 1/2/3 关着时，整组行收起只留开关行+展开箭头 */
    [1, 2, 3].forEach(i => {
      const onRow = root.querySelector('.cbi-value[data-name="hp_ovpn_g' + i + '_on"]');
      if (!onRow) return;
      const cb = onRow.querySelector('input[type="checkbox"]');
      const rows = Array.prototype.slice.call(root.querySelectorAll('.cbi-value[data-name^="hp_ovpn_g' + i + '_"]')).filter(r => r !== onRow);
      const apply = () => { const off = cb && !cb.checked; rows.forEach(r => { r.style.display = off && !onRow.dataset.hpExpanded ? 'none' : ''; }); };
      if (!onRow.dataset.hpCollapse) {
        onRow.dataset.hpCollapse = '1';
        const titleEl = onRow.querySelector('.cbi-value-field') || onRow.querySelector('.cbi-value-title') || onRow;
        const btn = el('button', 'hp-collapse-btn', '▸ 展开');
        btn.addEventListener('click', ev => { ev.preventDefault(); onRow.dataset.hpExpanded = onRow.dataset.hpExpanded ? '' : '1'; btn.textContent = onRow.dataset.hpExpanded ? '▾ 收起' : '▸ 展开'; apply(); });
        titleEl.appendChild(btn);
        if (cb) cb.addEventListener('change', apply);
      }
      apply();
    });
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      if (row.dataset.hpCollapse) return;
      const name = row.dataset.name || '';
      const cb = row.querySelector('input[type="checkbox"]');
      if (!cb || cb.checked) return;
      const text = row.textContent || '';
      if (name !== 'hp_ovpn_refill' && name !== 'hp_ovpn_groups' && text.indexOf('默认关') < 0) return;
      row.dataset.hpCollapse = '1';
      row.classList.add('hp-collapsed');
      const titleEl = row.querySelector('.cbi-value-field') || row.querySelector('.cbi-value-title') || row;
      const btn = el('button', 'hp-collapse-btn', '▸ 展开');
      btn.addEventListener('click', ev => {
        ev.preventDefault();
        const on = row.classList.toggle('hp-collapsed');
        btn.textContent = on ? '▸ 展开' : '▾ 收起';
      });
      titleEl.appendChild(btn);
      cb.addEventListener('change', () => {
        if (cb.checked) { row.classList.remove('hp-collapsed'); btn.textContent = '▾ 收起'; }
      });
    });
  }
  function collect() {
    if (editing) return; /* HP_REBUILD_V2 */
    collapseDefaultOff();
    /* HP_REBUILD_V2: status + theme toggle move into headline card (movable, first) */
    const hl0 = root.querySelector('#hp-headline');
    if (hl0) ['#status_bar', '#hp-mode-toggle'].forEach(sel => {
      const n = root.querySelector(sel);
      if (n && !hl0.contains(n)) hl0.appendChild(n);
    });
    /* HP_REBUILD_V2: OpenVPN four rows = independent sub-card inside its tab */
    if (!root.querySelector('.hp-ovpn-card')) {
      const names = ['hp_ovpn_auto_interval', 'hp_ovpn_auto_tolerance', 'hp_ovpn_relay', 'hp_ovpn_front_exclude'];
      const rows = names.map(n => root.querySelector('.cbi-value[data-name="' + n + '"]')).filter(Boolean);
      if (rows.length && rows[0].parentElement) {
        const card = el('div', 'hp-ovpn-card');
        card.appendChild(el('h4', null, 'OpenVPN 自动测速组'));
        rows[0].parentElement.insertBefore(card, rows[0]);
        rows.forEach(r => card.appendChild(r));
      }
    }
    const actions = root.querySelector('.cbi-page-actions');
    if (actions && root.lastElementChild !== actions) root.appendChild(actions);
    if (applying) return;
    const found = [];
    const add = (node, id, name, rank) => { if (node && !node.closest('#hp-cardboard .hp-cardwrap')) found.push({ node, id, name, rank }); };
    add(root.querySelector('#hp-headline'), 'headline', '片头 · 状态与主题', -1);
    add(root.querySelector('#hp-mainfront'), 'mainfront', '主要开关', 0);
    add(root.querySelector('.hp-netq'), 'netq', '网络质量测速', 1);
    add(root.querySelector('.hp-score'), 'score', '综合评分排行', 2);
    if (!state.span.headline) state.span.headline = 4;
    if (!state.span.mainfront) state.span.mainfront = 4;
    if (!state.span.score || state.span.score < 4) state.span.score = 4; /* 评分全宽密排，不留右半空白 */
    if (!state.span.netq) state.span.netq = 4;
    let secN = 0;
    root.querySelectorAll('.cbi-section').forEach(sec => {
      if (sec.closest('#hp-cardboard') || sec.closest('.modal')) return;
      if (sec.closest('[data-tab]') && !sec.querySelector(':scope > ul.cbi-tabmenu')) return;
      if (sec.parentElement && sec.parentElement.closest('.cbi-section')) return;
      if (sec.querySelector(':scope > ul.cbi-tabmenu') || sec.classList.contains('cbi-section-node-tabbed')) {
        add(sec, 'form', '表单设置', 10); state.span.form = 4; return;
      }
      const h = sec.querySelector(':scope > h3, :scope > legend');
      const name = h ? (h.textContent || '').trim().slice(0, 24) : '';
      secN++;
      let nm = name;
      if (!nm) { const t = sec.querySelector('.cbi-tabmenu > li > a, .cbi-value-title'); nm = t ? (t.textContent || '').trim().slice(0, 24) : ''; }
      const sidv='sec-' + sid(sec.id || nm || ('s' + secN)); add(sec, sidv, nm || ('设置分区 ' + secN), 10 + secN); if(!state.span[sidv])state.span[sidv]=2; if(state.col[sidv]==null)state.col[sidv]=(secN%2)*2;
    });
    found.sort((a, b) => a.rank - b.rank);
    let changed = false;
    const used = {};
    wraps().forEach(w => { used[w.dataset.cardId] = 1; });
    found.forEach(f => {
      let id = f.id, n = 2;
      while (used[id]) id = f.id + '-' + (n++);
      used[id] = 1;
      wrapCard(f.node, id, f.name);
      if (defaults.indexOf(id) < 0) defaults.push(id);
      changed = true;
    });
    /* HP_REBUILD_V5 subdivide: tab panels + OpenVPN as own cards; capsules sub-drag */
    root.querySelectorAll('.cbi-value, .cbi-tabmenu > li, .cbi-dynlist > .item, .hp-netq-card, .hp-score-row, .hp-main-card, .cbi-section > h3, .cbi-section-node, .hp-ovpn-card').forEach(subDrag); restoreSub();
    if (true) { /* HP_REBUILD_V5 always repack */
      const rankOf = (id) => id === 'headline' ? -1 : id === 'mainfront' ? 0 : id === 'netq' ? 1 : id === 'score' ? 2 : 10 + defaults.indexOf(id);
      defaults.sort((a, b) => rankOf(a) - rankOf(b));
      applyLayout();
    }
  }
  function setEditing(on) {
    editing = on;
    board.classList.toggle('editing', on);
    btnEdit.style.display = on ? 'none' : '';
    btnDone.style.display = on ? '' : 'none';
    btnCancel.style.display = on ? '' : 'none';
    btnReset.style.display = on ? '' : 'none';
    refreshBars();
  }
  btnEdit.addEventListener('click', ev => {
    ev.preventDefault(); collect(); snapshot = clone(state); syncOrder(); snapshot.order = state.order.slice();
    setEditing(true);
    status.textContent = '拖动手柄排序，宽−/宽＋调宽，隐藏/显示卡片，点「完成并保存」存到' + saveWhere;
  });
  btnCancel.addEventListener('click', ev => {
    ev.preventDefault();
    if (snapshot) { state = clone(snapshot); applyLayout(); }
    setEditing(false); status.textContent = '已取消，未保存改动';
  });
  btnReset.addEventListener('click', ev => {
    ev.preventDefault();
    state = { order: defaults.slice(), hidden: {}, span: {}, col: {} };
    snapshot = clone(state); applyLayout();
    try { localStorage.removeItem(LSKEY); } catch (e) {}
    fs.exec(SCRIPT, ['reset']).then(() => { saveWhere = '路由器'; status.textContent = '已复位为默认排版（布局存路由器）'; })
      .catch(() => { saveWhere = '浏览器'; status.textContent = '已复位为默认排版（路由器保存不可用，布局存浏览器）'; });
  });
  btnDone.addEventListener('click', ev => {
    ev.preventDefault(); syncOrder();
    const data = serialize();
    fs.exec(SCRIPT, ['set', data]).then(() => {
      saveWhere = '路由器';
      try { localStorage.removeItem(LSKEY); } catch (e) {}
      setEditing(false); status.textContent = '布局已保存到路由器，刷新和换浏览器都保持';
    }).catch(() => {
      saveWhere = '浏览器';
      try { localStorage.setItem(LSKEY, data); } catch (e) {}
      setEditing(false); status.textContent = '路由器保存失败，布局已存当前浏览器';
    });
  });
  collect();
  fs.exec(SCRIPT, ['get']).then(r => {
    const data = String((r && r.stdout) || '').trim();
    if (data) { state = parse(data); saveWhere = '路由器'; }
    else {
      try { const ls = localStorage.getItem(LSKEY); if (ls) { state = parse(ls); saveWhere = '浏览器'; } } catch (e) {}
    }
    collect(); applyLayout();
  }).catch(() => {
    try { const ls = localStorage.getItem(LSKEY); if (ls) { state = parse(ls); saveWhere = '浏览器'; } } catch (e) {}
    collect(); applyLayout();
  });
  let collectQ = false;
  const collectSoon = () => {
    if (collectQ) return; collectQ = true;
    setTimeout(() => { collectQ = false; try { collect(); } catch (e) {} }, 150);
  };
  if (window.MutationObserver) {
    new MutationObserver(records => {
      if (applying || editing) return;
      for (const r of records) {
        if (r.target && r.target.closest && r.target.closest('#hp-cardboard,#hp-cards-toolbar')) continue;
        for (const n of r.addedNodes || []) {
          if (n.nodeType === 1 && n.id !== 'hp-cardboard' && !(n.closest && n.closest('#hp-cardboard')) &&
              ((n.matches && n.matches('#hp-mainfront,.hp-netq,.hp-score,.cbi-section')) ||
               (n.querySelector && n.querySelector('#hp-mainfront,.hp-netq,.hp-score,.cbi-section')))) { collectSoon(); return; }
        }
      }
    }).observe(root, { childList: true, subtree: true });
  }
  [400, 1200, 3000].forEach(t => setTimeout(collectSoon, t));
  window.addEventListener('resize', () => { if (!editing) applyLayout(); }); /* HP_REBUILD_V5 */
}
return baseclass.extend({ attach: attach });
__HP_CARDS_JS__
  cat > "$WORK/hp-cards-acl.json" <<'__HP_CARDS_ACL__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy client card layout",
    "read": { "file": { "/etc/homeproxy/scripts/hp-cards.sh get": ["exec"] } },
    "write": { "file": {
      "/etc/homeproxy/scripts/hp-cards.sh set *": ["exec"],
      "/etc/homeproxy/scripts/hp-cards.sh reset": ["exec"]
    } }
  }
}
__HP_CARDS_ACL__
}
hp_cards_stage() {
  if ! grep -Fq "'require homeproxy-cards as hpCards';" "$WORK/client.js"; then
    replace_once "$WORK/client.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-cards as hpCards';" || fail '卡片排版模块依赖插入失败'
  fi
  if ! grep -Fq 'hpCards.attach(node);' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "return m\.render\(\)\.then\([^{}]*=>[[:space:]]*\{" ' hpCards.attach(node);' || fail '卡片排版插入失败'
  fi
  sh -n "$WORK/hp-cards.sh" || fail '卡片排版入口脚本预检失败'
}
hp_cards_install() {
  cp "$WORK/hp-cards.sh" "$HP_SCRIPT/hp-cards.sh"
  chmod 0755 "$HP_SCRIPT/hp-cards.sh"
  cp "$WORK/homeproxy-cards.js" "$CUSTOM/homeproxy-cards.js"
  ln -sf '../custom-layer/homeproxy-cards.js' "$RESOURCE/homeproxy-cards.js"
  mkdir -p "${HPL_ROOT:-}/usr/share/rpcd/acl.d"
  cp "$WORK/hp-cards-acl.json" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-cards.json"
  if [ -z "${HPL_ROOT:-}" ]; then
    [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
    hp_session_regrant
  fi
  say '客户端卡片自定义排版已安装：主要开关/测速/评分/表单分区可拖动排序、调宽、隐藏，布局存路由器。'
}

# HP_URLTEST_INTERVAL_30M：原自动测速也统一 30 分钟（lee 2026-12-14，省 10W 请求额度）。
# 审计到的组：上游生成的主组 main-out / UDP 主组 / 分流组 / 自定义测速组（UCI 默认 180 秒、
# 空闲 1800 秒，旧 UCI 还可能存着更短的），层内隧道前置组、OpenVPN 自动/分组/备用/主备组、
# Clash YAML dialer-proxy 占位组、本地双跳订阅的 CF 前置组（原 3 分钟）/VG 落地组（原 5 分钟）。
# 层内自建组已逐个写死 30m/60m；上游组靠生成器末尾最后一道覆盖：config.outbounds 里
# 所有 type=urltest 一律 interval=30m、idle_timeout=60m（空闲必须 ≥ 间隔，60 分钟没流量停测），
# 旧 UCI 短间隔、面板默认值都压不过这一道。评分是另一套探测（已 30 分钟一轮），不在此列。
hp_urltest_interval_stage() {
  cat > "$WORK/hp-urltest-interval.txt" <<'__HP_URLTEST_INTERVAL__'
/* HP_URLTEST_INTERVAL_30M: every generated urltest group probes every 30m, idle 60m.
 * Covers main-out / UDP main / app-rule / custom groups from upstream (UCI default 180s)
 * plus layer-built front/OpenVPN/placeholder groups; old short UCI values cannot win. */
if (config.outbounds) {
 for (let hp_uti_o in config.outbounds) {
  if (hp_uti_o && hp_uti_o.type == 'urltest') {
   hp_uti_o.interval = '30m';
   hp_uti_o.idle_timeout = '60m';
  }
 }
}
/* HP_URLTEST_INTERVAL_30M end */
__HP_URLTEST_INTERVAL__
  # 注意：HP_URLTEST_INTERVAL_30M 这个名字还会出现在隧道前置/OpenVPN 块的注释里，
  # 只认代码块起始行 /* HP_URLTEST_INTERVAL_30M: ，否则首次安装会误判旧块已存在、
  # 找不到结束标记而升级失败（lee 真机 2026-12-14）。
  if ! grep -Fq '/* HP_URLTEST_INTERVAL_30M:' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "system('mkdir -p ' + RUN_DIR);" "$WORK/hp-urltest-interval.txt" || fail '自动测速 30 分钟：生成器锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" '/* HP_URLTEST_INTERVAL_30M:' 'HP_URLTEST_INTERVAL_30M end' "$WORK/hp-urltest-interval.txt" || fail '自动测速 30 分钟：旧版代码块升级失败'
  fi
  [ "$(grep -cF 'HP_URLTEST_INTERVAL_30M end' "$WORK/generate_client.uc")" = 1 ] || fail '自动测速 30 分钟：生成器代码块重复/残缺'
  say '自动测速已统一：所有测速组 30 分钟测一次、60 分钟没流量停测（主组/分流组/前置/OpenVPN 全含，旧短间隔不再生效）。'
}
# 安装时把旧 UCI 里的短间隔抬到 30 分钟，让面板显示和实际生成一致（生成器覆盖是最后一道保险）。
# 只抬短的、不动已经 ≥30 分钟的；字段不存在不新建（面板默认值已同步 1800/30）。
hp_urltest_interval_uci() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v uci >/dev/null 2>&1 || return 0
  uci -q get homeproxy.config >/dev/null 2>&1 || return 0
  _hp_uti_changed=0
  # 主组/UDP 主组/OpenVPN 组：秒
  for _hp_uti_opt in main_urltest_interval main_udp_urltest_interval hp_ovpn_auto_interval; do
    _hp_uti_v=$(uci -q get "homeproxy.config.$_hp_uti_opt" 2>/dev/null || true)
    case "$_hp_uti_v" in ''|*[!0-9]*)
      if [ "$_hp_uti_opt" = hp_ovpn_auto_interval ]; then uci -q set "homeproxy.config.$_hp_uti_opt=1800" && _hp_uti_changed=1; fi
      continue ;;
    esac
    if [ "$_hp_uti_v" -lt 1800 ]; then uci -q set "homeproxy.config.$_hp_uti_opt=1800" && _hp_uti_changed=1; fi
  done
  # 主组空闲（若有此字段）：秒，抬到 3600
  for _hp_uti_opt in main_urltest_idle_timeout main_udp_urltest_idle_timeout; do
    _hp_uti_v=$(uci -q get "homeproxy.config.$_hp_uti_opt" 2>/dev/null || true)
    case "$_hp_uti_v" in ''|*[!0-9]*) continue ;; esac
    if [ "$_hp_uti_v" -lt 3600 ]; then uci -q set "homeproxy.config.$_hp_uti_opt=3600" && _hp_uti_changed=1; fi
  done
  # 隧道前置：分钟
  _hp_uti_v=$(uci -q get homeproxy.config.hp_front_test_interval 2>/dev/null || true)
  case "$_hp_uti_v" in ''|*[!0-9]*) ;; *) if [ "$_hp_uti_v" -lt 30 ]; then uci -q set homeproxy.config.hp_front_test_interval=30 && _hp_uti_changed=1; fi ;; esac
  # 分流/自定义测速组各节的 urltest_interval（秒）/urltest_idle_timeout（秒）
  for _hp_uti_line in $(uci -q show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.=]*\)\.urltest_interval='\{0,1\}\([0-9]*\)'\{0,1\}$/\1=\2/p"); do
    _hp_uti_sec=${_hp_uti_line%%=*}; _hp_uti_v=${_hp_uti_line##*=}
    case "$_hp_uti_v" in ''|*[!0-9]*) continue ;; esac
    if [ "$_hp_uti_v" -lt 1800 ]; then uci -q set "homeproxy.$_hp_uti_sec.urltest_interval=1800" && _hp_uti_changed=1; fi
  done
  for _hp_uti_line in $(uci -q show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.=]*\)\.urltest_idle_timeout='\{0,1\}\([0-9]*\)'\{0,1\}$/\1=\2/p"); do
    _hp_uti_sec=${_hp_uti_line%%=*}; _hp_uti_v=${_hp_uti_line##*=}
    case "$_hp_uti_v" in ''|*[!0-9]*) continue ;; esac
    if [ "$_hp_uti_v" -lt 3600 ]; then uci -q set "homeproxy.$_hp_uti_sec.urltest_idle_timeout=3600" && _hp_uti_changed=1; fi
  done
  # 节点型测速组（type=urltest 的 node 节）interval/idle_timeout 是时长字符串如 10m/30m：短于 30m/60m 的抬齐
  # 只认 type=urltest 的节，不碰订阅更新等其它 interval 字段。
  for _hp_uti_sec in $(uci -q show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.=]*\)\.type='\{0,1\}urltest'\{0,1\}$/\1/p"); do
    for _hp_uti_pair in interval:1800:30m idle_timeout:3600:60m; do
      _hp_uti_opt=${_hp_uti_pair%%:*}; _hp_uti_rest=${_hp_uti_pair#*:}
      _hp_uti_min=${_hp_uti_rest%%:*}; _hp_uti_want=${_hp_uti_rest##*:}
      _hp_uti_v=$(uci -q get "homeproxy.$_hp_uti_sec.$_hp_uti_opt" 2>/dev/null || true)
      case "$_hp_uti_v" in [0-9]*s|[0-9]*m|[0-9]*h) ;; *) continue ;; esac
      _hp_uti_n=${_hp_uti_v%[smh]}; _hp_uti_u=${_hp_uti_v##*[0-9]}
      case "$_hp_uti_n" in ''|*[!0-9]*) continue ;; esac
      case "$_hp_uti_u" in s) _hp_uti_sec_v=$_hp_uti_n ;; m) _hp_uti_sec_v=$((_hp_uti_n * 60)) ;; h) _hp_uti_sec_v=$((_hp_uti_n * 3600)) ;; *) continue ;; esac
      if [ "$_hp_uti_sec_v" -lt "$_hp_uti_min" ]; then uci -q set "homeproxy.$_hp_uti_sec.$_hp_uti_opt=$_hp_uti_want" && _hp_uti_changed=1; fi
    done
  done
  if [ "$_hp_uti_changed" = 1 ]; then
    uci -q commit homeproxy || true
    say '旧 UCI 里的短测速间隔已抬到 30 分钟（空闲 60 分钟），面板显示与实际一致。'
  fi
}

# HP_SHARED_PROBE_V1：分流共用测速、向下兼容（lee 2026-12-14 选3）。
# 大白话一句：各组节点从多到少排，相同节点跳过不重复，消除重复后一轮只测
# 并集那几个；每组全部节点都保留（额外节点不丢），按同一份测速结果在自己
# 池里选最优。核心的 urltest 组各测各的、结果不共享，所以大组（≥24 个且
# 与别的大组有重叠）改成 selector，由评分后端每 30 分钟把并集每个节点只探
# 一次，再逐组把 selector 切到自己池里最优的节点。没有重叠的大组保留原
# urltest（能闲置停测）；少量专用池（<24 个，如 AI 组 10 个）、OpenVPN 组、
# 隧道前置组、UDP 主组保留单独测。规则指向、顺序、直连/阻断全不动。
hp_shared_probe_stage() {
  cat > "$WORK/hp-shared-probe.txt" <<'__HP_SHARED_PROBE__'
/* HP_SHARED_PROBE_V1: downward-compatible shared probing. Groups keep ALL
 * their nodes (extra nodes are not dropped); identical nodes are probed once.
 * Core urltest groups cannot share results, so big groups (>=24 leaves) that
 * overlap another big group become selectors listed in the marker selector
 * hp-shared-probe-groups. The score backend probes the union once per 30min
 * round and switches each selector to the best node inside its own pool.
 * HP_NO_QUOTA_PROBE: core urltest sends HTTP through the node, which spends
 * lee's Worker quota. Every urltest/fallback/balancer group that is not
 * provably tunnel-only (MASQUE/WARP/WireGuard/OpenVPN chain with no ordinary
 * proxy detour) becomes a selector; the backend ranks leaves by direct TCP
 * zero-edge public generate_204 + actual-SNI trace (no WS/proxy request, quota 0). Tunnel-only
 * groups keep urltest because probing through them cannot invoke a Worker.
 * Rule references/order and direct/block/reject are untouched. */
if (config.outbounds && config.route) {
 let hp_sp_tags = {};
 for (let hp_sp_o in config.outbounds) if (hp_sp_o && hp_sp_o.tag) hp_sp_tags[hp_sp_o.tag] = hp_sp_o;
 for (let hp_sp_e in config.endpoints || []) if (hp_sp_e && hp_sp_e.tag) hp_sp_tags[hp_sp_e.tag] = hp_sp_e;
 let hp_sp_flat_list; hp_sp_flat_list = function(tag, out, set, depth, seen) {
  let o = hp_sp_tags[tag];
  if (o && depth < 5 && type(o.outbounds) == 'array' &&
      index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
   if (seen[tag]) return;
   seen[tag] = true;
   for (let m in o.outbounds) hp_sp_flat_list(m, out, set, depth + 1, seen);
   delete seen[tag];
   return;
  }
  if (!set[tag]) { set[tag] = true; push(out, tag); }
 };
 let hp_sp_tunnel = { warp:true, masque:true, 'masque-client':true, wireguard:true, awg:true,
  amneziawg:true, 'openvpn-client':true, 'openvpn-server':true };
 let hp_sp_safe; hp_sp_safe = function(tag, seen) {
  if (!tag || seen[tag]) return false;
  let o = hp_sp_tags[tag]; if (!o) return false;
  seen[tag] = true;
  let ok = false;
  if (!length(o.detour || '') || hp_sp_safe(o.detour, seen)) {
   if (hp_sp_tunnel[o.type]) ok = true;
   else if (type(o.outbounds) == 'array' && length(o.outbounds) &&
            index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
    ok = true;
    for (let m in o.outbounds) if (!hp_sp_safe(m, seen)) { ok = false; break; }
   }
  }
  delete seen[tag];
  return ok;
 };
 let hp_sp_cands = [];
 for (let hp_sp_o in config.outbounds) {
  if (!hp_sp_o || index([ 'urltest', 'fallback', 'balancer' ], hp_sp_o.type) < 0 ||
      type(hp_sp_o.outbounds) != 'array' || !length(hp_sp_o.outbounds))
   continue;
  let t = hp_sp_o.tag;
  if (t == 'hp-score-out' || t == 'hp-shared-probe-groups') continue;
  if (hp_sp_safe(t, {})) continue; /* 纯隧道组：经它测速不进 Worker，保留原测速 */
  let leaves = [], set = {};
  hp_sp_flat_list(t, leaves, set, 0, {});
  let real = filter(leaves, function(m) { return m != 'direct-out' && m != 'block-out' && m != 'reject-out'; });
  if (length(real))
   push(hp_sp_cands, { tag: t, obj: hp_sp_o, leaves: leaves, set: set, n: length(real) });
 }
 /* 从多到少排：大组先测，它测过的节点后面各组跳过不重复 */
 sort(hp_sp_cands, function(a, b) { return b.n - a.n; });
 let hp_sp_part = hp_sp_cands;
 if (length(hp_sp_part)) {
  let hp_sp_seen = {}, hp_sp_union = 0, hp_sp_desc = [];
  for (let hp_sp_c in hp_sp_part) {
   let hp_sp_new = 0;
   for (let m in hp_sp_c.leaves)
    if (m != 'direct-out' && m != 'block-out' && m != 'reject-out' && !hp_sp_seen[m]) {
     hp_sp_seen[m] = true; hp_sp_new++; hp_sp_union++;
    }
   push(hp_sp_desc, hp_sp_c.tag + ' ' + hp_sp_c.n + '个(新测' + hp_sp_new + ')');
   /* 改 selector：成员=自己全部节点（展开嵌套组，保证最优节点能被选中），
      默认保留原默认（还在池里时），否则第一个节点 */
   let hp_sp_def = hp_sp_c.obj.default;
   if (!hp_sp_def || !hp_sp_c.set[hp_sp_def]) hp_sp_def = hp_sp_c.leaves[0];
   hp_sp_c.obj.type = 'selector';
   hp_sp_c.obj.outbounds = hp_sp_c.leaves;
   hp_sp_c.obj.default = hp_sp_def;
   hp_sp_c.obj.interrupt_exist_connections = false;
   delete hp_sp_c.obj.url;
   delete hp_sp_c.obj.interval;
   delete hp_sp_c.obj.idle_timeout;
   delete hp_sp_c.obj.tolerance;
  }
  if (!hp_sp_tags['hp-shared-probe-groups']) {
   let hp_sp_names = [];
   for (let hp_sp_c in hp_sp_part) push(hp_sp_names, hp_sp_c.tag);
   push(config.outbounds, { type: 'selector', tag: 'hp-shared-probe-groups',
    outbounds: hp_sp_names, default: hp_sp_names[0], interrupt_exist_connections: false });
  }
  try {
   hp_ep_cap_log(sprintf('零额度测速：各组从多到少去重（%s），节点按优选域名/SNI 分组、源 IP 去重，只测公共 generate_204 + 实际 SNI TLS/trace（不发 WS/代理请求、扣额度 0）；每组节点全保留、按共享结果在自己池里选最优，纯隧道组保留原测速（不进 Worker）。',
    join('、', hp_sp_desc), hp_sp_union));
  } catch (e) { }
 }
}
/* HP_SHARED_PROBE_V1 end */
__HP_SHARED_PROBE__
  if ! grep -Fq 'HP_SHARED_PROBE_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "system('mkdir -p ' + RUN_DIR);" "$WORK/hp-shared-probe.txt" || fail '分流共用测速：生成器锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" 'HP_SHARED_PROBE_V1' 'HP_SHARED_PROBE_V1 end' "$WORK/hp-shared-probe.txt" || fail '分流共用测速：旧版代码块升级失败'
  fi
  [ "$(grep -cF 'HP_SHARED_PROBE_V1 end' "$WORK/generate_client.uc")" = 1 ] || fail '分流共用测速：生成器代码块重复/残缺'
  say '零边缘脚本已接入：含普通节点的测速组全改选择器，评分只按优选域名/SNI 分组、源IP去重测公共generate_204 + 实际SNI TLS/trace（不发WS/代理请求、扣额度0），纯隧道组保留原测速，节点全保留各自选最优。'
}

# HP_ECH_V1：ECH 上传后端补齐（参考 szwjp/luci-app-homeproxy-pro）
# 前端按名分 tmp、后端 client_ech_conf 标签 + isValidECHConfig() PEM 校验、ACL 显式 4 个 tmp 路径。
hp_ech_stage() {
  # homeproxy.uc：validatePEM + isValidECHConfig 导出
  if ! grep -Fq 'isValidECHConfig' "$WORK/homeproxy.uc"; then
    cat > "$WORK/hp-ech-helper.txt" <<'__HP_ECH_HELPER__'
/* HP_ECH_V1 PEM validation: ECH config list has its own markers, isValidPEM would reject it */
function hp_validate_pem(content, beg, end) {
	if (isEmpty(content))
		return false;
	const lines = split(trim(content), /\r?\n/);
	let start = false, i;
	for (i = 0; i < length(lines); i++) {
		if (match(lines[i], beg))
			start = true;
		else if (start && !b64dec(lines[i]) && length(lines[i]) !== 64)
			break;
	}
	if (!start || i < length(lines) - 1 || !match(lines[i], end))
		return false;
	return true;
};
export function isValidECHConfig(content) {
	return hp_validate_pem(content,
		/^-----BEGIN ECH CONFIGS-----$/,
		/^-----END ECH CONFIGS-----$/);
};
/* HP_ECH_V1 end */
__HP_ECH_HELPER__
    if grep -Fq '/* PEM validation end */' "$WORK/homeproxy.uc"; then
      insert_before_file "$WORK/homeproxy.uc" '/* PEM validation end */' "$WORK/hp-ech-helper.txt" || fail 'ECH 校验函数插入失败'
    elif grep -Fq '/* Utilities end */' "$WORK/homeproxy.uc"; then
      insert_before_file "$WORK/homeproxy.uc" '/* Utilities end */' "$WORK/hp-ech-helper.txt" || fail 'ECH 校验函数插入失败'
    else
      cat "$WORK/hp-ech-helper.txt" >> "$WORK/homeproxy.uc"
    fi
  fi
  grep -Fq 'export function isValidECHConfig' "$WORK/homeproxy.uc" || fail 'ECH 校验函数未进入 homeproxy.uc'
  # 前端：按名分 tmp 路径
  if grep -Fq "ui.uploadFile('/tmp/homeproxy_certificate.tmp'" "$WORK/homeproxy.js"; then
    replace_once "$WORK/homeproxy.js" "ui.uploadFile('/tmp/homeproxy_certificate.tmp'" "ui.uploadFile('/tmp/homeproxy_cert_' + filename + '.tmp'" || fail 'ECH 前端 tmp 路径替换失败'
  fi
  # 后端 RPC：import + kind 分流 + client_ech_conf 标签
  if ! grep -Fq 'client_ech_conf' "$WORK/luci.homeproxy"; then
    if ! grep -Fq 'isValidECHConfig' "$WORK/luci.homeproxy"; then
      replace_once "$WORK/luci.homeproxy" "import { cursor } from 'uci';" "import { cursor } from 'uci';
import { isValidECHConfig } from '/etc/homeproxy/scripts/homeproxy.uc'; /* HP_ECH_V1 */" || fail 'ECH RPC import 插入失败'
    fi
    if grep -Fq 'const writeCertificate = (filename, priv) => {' "$WORK/luci.homeproxy"; then
      replace_once "$WORK/luci.homeproxy" 'const writeCertificate = (filename, priv) => {' 'const writeCertificate = (filename, kind) => { /* HP_ECH_V1 */' || fail 'ECH writeCertificate 签名替换失败'
      replace_once "$WORK/luci.homeproxy" "const tmpcert = '/tmp/homeproxy_certificate.tmp';" 'const tmpcert = `/tmp/homeproxy_cert_${filename}.tmp`;' || fail 'ECH tmpcert 路径替换失败'
      replace_once "$WORK/luci.homeproxy" '/* Kanged from luci-proto-openconnect */' "if (kind === 'ech' && !isValidECHConfig(filecontent)) { system(\`rm -f \${tmpcert}\`); return { result: false, error: 'this does not look like a correct ECH config' }; } else if (kind !== 'ech') { /* Kanged from luci-proto-openconnect */" || fail 'ECH 校验分支插入失败'
      replace_once "$WORK/luci.homeproxy" 'const beg = priv ?' "const beg = kind === 'key' ?" || fail 'ECH beg 替换失败'
      replace_once "$WORK/luci.homeproxy" 'end = priv ?' "end = kind === 'key' ?" || fail 'ECH end 替换失败'
      replace_once "$WORK/luci.homeproxy" '/* Sanitize certificate */' '} /* Sanitize certificate */' || fail 'ECH 校验分支闭合失败'
      replace_once "$WORK/luci.homeproxy" 'return writeCertificate(filename, false);' "return writeCertificate(filename, 'cert');" || fail 'ECH cert 标签替换失败'
      replace_once "$WORK/luci.homeproxy" 'return writeCertificate(filename, true);' "return writeCertificate(filename, 'key');" || fail 'ECH key 标签替换失败'
      awk '/const writeCertificate/ { incert=1 } incert && !done && /^[ \t]*default:/ { print "\t\t\tcase '\''client_ech_conf'\'':"; print "\t\t\t\treturn writeCertificate(filename, '\''ech'\'');"; print "\t\t\t\tbreak;"; done=1 } { print } END { if (!done) exit 53 }' "$WORK/luci.homeproxy" > "$WORK/luci.homeproxy.ech" || fail 'ECH client_ech_conf 标签插入失败'
      cat "$WORK/luci.homeproxy.ech" > "$WORK/luci.homeproxy"
      rm -f "$WORK/luci.homeproxy.ech" "$WORK/luci.homeproxy.ech2"
      if grep -Fq 'writefile(`${HP_DIR}/certs/${filename}.pem`, filecontent);' "$WORK/luci.homeproxy"; then
        replace_once "$WORK/luci.homeproxy" 'writefile(`${HP_DIR}/certs/${filename}.pem`, filecontent);' 'writefile(`${HP_DIR}/certs/${filename}.pem`, filecontent);
				system(`chmod 600 ${HP_DIR}/certs/${filename}.pem`);' || fail 'ECH certs 权限收紧失败'
      fi
    else
      say '警告：luci.homeproxy certificate_write 形态未识别，ECH 后端未补（请核对版本）'
    fi
  fi
  if grep -Fq 'client_ech_conf' "$WORK/luci.homeproxy"; then
    say 'ECH 上传后端已补齐：client_ech_conf 标签 + isValidECHConfig PEM 校验'
  fi
}
hp_ech_acl() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  ACLF=''
  for f in /usr/share/rpcd/acl.d/luci-app-homeproxy.json /usr/share/rpcd/acl.d/*.json; do
    [ -f "$f" ] || continue
    if grep -Fq 'homeproxy_cert' "$f" || grep -Fq 'luci.homeproxy' "$f"; then ACLF="$f"; break; fi
  done
  [ -n "$ACLF" ] || { say '警告：没找到 HomeProxy ACL 文件，ECH 上传 tmp 路径未补'; return 0; }
  if grep -Fq '/tmp/homeproxy_cert_client_ech_conf.tmp' "$ACLF"; then return 0; fi
  mkdir -p "$BACKUP"
  [ -f "$BACKUP/$(basename "$ACLF").before-ech-acl" ] || cp -p "$ACLF" "$BACKUP/$(basename "$ACLF").before-ech-acl"
  ACL_NEW="$WORK/acl-ech.new"
  if grep -Fq '/tmp/homeproxy_certificate.tmp' "$ACLF"; then
    awk '{
      if (!done && match($0, /"\/tmp\/homeproxy_certificate\.tmp"[ \t]*:[ \t]*\[[^]]*\]/)) {
        s = RSTART; l = RLENGTH
        print substr($0, 1, s - 1) "\"/tmp/homeproxy_cert_server_publickey.tmp\": [ \"write\" ], \"/tmp/homeproxy_cert_server_privatekey.tmp\": [ \"write\" ], \"/tmp/homeproxy_cert_client_ca.tmp\": [ \"write\" ], \"/tmp/homeproxy_cert_client_ech_conf.tmp\": [ \"write\" ]" substr($0, s + l)
        done = 1; next
      }
      print
    } END { if (!done) exit 54 }' "$ACLF" > "$ACL_NEW" || { say '警告：ACL tmp 条目替换失败，ECH 上传可能被拒'; return 0; }
  else
    say '警告：ACL 里没找到旧 tmp 条目，ECH 四路径未补'
    return 0
  fi
  if command -v jsonfilter >/dev/null 2>&1 && ! jsonfilter -q -i "$ACL_NEW" -e '@' >/dev/null 2>&1; then
    say '警告：修改后的 ACL 不是有效 JSON，已放弃'
    return 0
  fi
  cat "$ACL_NEW" > "$ACLF"
  [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  say 'rpcd ACL 已显式列出 4 个证书 tmp 路径（含 client_ech_conf）'
}

# HP_RESFIX_V2：资源管理更新 + 谷歌检查（2026-12-14 lee 纠正）
# 原来公共 204 / 直连好好的，不要改不能通的 MASQUE 隧道。资源下载恢复
# 路由器 WAN 直连重试（清掉代理环境变量，不经隧道、不经主组 Worker、
# 不扣 10W），IP 库四源镜像轮换并校验内容；谷歌检查恢复公共
# generate_204 四地址（google/gstatic/youtube/cp.cloudflare）轮换直连，
# 四个都失败就如实失败。百度直连重试不变。
hp_resfix_stage() {
  cat > "$WORK/hp-resfix-fetch.txt" <<'__HP_RESFIX_FETCH__'
# HP_RESFIX_V2 HP_DIRECT204: direct only, no tunnel / Worker proxy.
hp_fetch() {
	_hp_url="$1"; _hp_out="$2"; _hp_hdr="${3:--q}"; _hp_tmo="${4:-8}"
	_hp_try=1
	while [ "$_hp_try" -le "${HP_FETCH_TRIES:-3}" ]; do
		rm -f "$_hp_out"
		env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
			wget --timeout="$_hp_tmo" --tries=1 -q "$_hp_hdr" -O "$_hp_out" "$_hp_url" 2>/dev/null
		[ -s "$_hp_out" ] && return 0
		_hp_try=$((_hp_try + 1))
		[ "$_hp_try" -gt "${HP_FETCH_TRIES:-3}" ] || sleep 1
	done
	rm -f "$_hp_out"
	return 1
}
__HP_RESFIX_FETCH__
  cat > "$WORK/hp-resfix-helper.txt" <<'__HP_RESFIX_HELPER__'
# HP_RESFIX_V2 HP_DIRECT204: direct only, no tunnel / Worker proxy.
hp_fetch() {
	_hp_url="$1"; _hp_out="$2"; _hp_hdr="${3:--q}"; _hp_tmo="${4:-8}"
	_hp_try=1
	while [ "$_hp_try" -le "${HP_FETCH_TRIES:-3}" ]; do
		rm -f "$_hp_out"
		env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
			wget --timeout="$_hp_tmo" --tries=1 -q "$_hp_hdr" -O "$_hp_out" "$_hp_url" 2>/dev/null
		[ -s "$_hp_out" ] && return 0
		_hp_try=$((_hp_try + 1))
		[ "$_hp_try" -gt "${HP_FETCH_TRIES:-3}" ] || sleep 1
	done
	rm -f "$_hp_out"
	return 1
}
hp_fetch_stdout() {
	_hp_tmp="$RUN_DIR/.hp-fetch.$$"
	if hp_fetch "$1" "$_hp_tmp" "${2:--q}"; then
		cat "$_hp_tmp"; rm -f "$_hp_tmp"; return 0
	fi
	rm -f "$_hp_tmp"; return 1
}
__HP_RESFIX_HELPER__
  if grep -Fq 'hp_fetch()' "$WORK/update_resources.sh"; then
    if grep -Fq 'hp-netq-public' "$WORK/update_resources.sh" || grep -Fq 'for _hp_mode in' "$WORK/update_resources.sh" || grep -Fq 'HP_FETCH_MODES' "$WORK/update_resources.sh"; then
      # 旧版资源下载经公共隧道/主组：hp_fetch 整段换直连版，调用处去掉代理模式
      awk -v snippet="$WORK/hp-resfix-fetch.txt" '
        /^hp_fetch\(\) \{/ { while ((getline line < snippet) > 0) print line; close(snippet); skip=1; found=1; next }
        skip && /^\}/ { skip=0; next }
        skip { next }
        { gsub(/HP_FETCH_MODES="[^"]*" /, "HP_FETCH_TRIES=1 "); print }
        END { if (!found || skip) exit 63 }
      ' "$WORK/update_resources.sh" > "$WORK/update_resources.direct" || fail '资源下载去隧道升级失败'
      cat "$WORK/update_resources.direct" > "$WORK/update_resources.sh"
      rm -f "$WORK/update_resources.direct"
      say '资源下载已取消隧道依赖：直连重试 + 镜像轮换，不经 Worker'
    fi
  else
    insert_before_file "$WORK/update_resources.sh" 'check_list_update() {' "$WORK/hp-resfix-helper.txt" || fail '资源下载助手插入失败'
    replace_once "$WORK/update_resources.sh" \
      'local list_info="$($wget "${github_token:--q}" -O- "https://api.github.com/repos/$listrepo/commits?sha=$listref&path=$listname&per_page=1")"' \
      'local list_info="$(hp_fetch_stdout "https://api.github.com/repos/$listrepo/commits?sha=$listref&path=$listname&per_page=1" "${github_token:--q}")"' \
      || fail '资源版本查询改直连重试失败'
    replace_once "$WORK/update_resources.sh" \
      'local commit_info="$($wget "${github_token:--q}" -O- "https://api.github.com/repos/$repo/commits?sha=$branch&per_page=1")"' \
      'local commit_info="$(hp_fetch_stdout "https://api.github.com/repos/$repo/commits?sha=$branch&per_page=1" "${github_token:--q}")"' \
      || fail '仪表盘版本查询改直连重试失败'
    replace_once "$WORK/update_resources.sh" \
      'if ! $wget "https://fastly.jsdelivr.net/gh/$listrepo@$list_sha/$listname" -O "$RUN_DIR/$listname" || [ ! -s "$RUN_DIR/$listname" ]; then' \
      'hp_ok=0; for hp_url in "https://gcore.jsdelivr.net/gh/$listrepo@$list_sha/$listname" "https://fastly.jsdelivr.net/gh/$listrepo@$list_sha/$listname" "https://cdn.jsdelivr.net/gh/$listrepo@$list_sha/$listname" "https://raw.githubusercontent.com/$listrepo/$list_sha/$listname"; do if HP_FETCH_TRIES=1 hp_fetch "$hp_url" "$RUN_DIR/$listname" "-q" && grep -Eq "^[0-9a-fA-F:.]+/[0-9]+[[:space:]]*$" "$RUN_DIR/$listname"; then hp_ok=1; break; fi; done; if [ "$hp_ok" != 1 ]; then' \
      || fail 'IP 库下载镜像轮换替换失败'
    replace_once "$WORK/update_resources.sh" \
      'if ! $wget "${github_token:--q}" -O "$tmp_zip" "https://codeload.github.com/$repo/zip/$commit_sha" || [ ! -s "$tmp_zip" ]; then' \
      'if ! hp_fetch "https://codeload.github.com/$repo/zip/$commit_sha" "$tmp_zip" "${github_token:--q}" 30; then' \
      || fail '仪表盘下载改直连重试失败'
  fi
  grep -Fq 'hp_fetch_stdout "https://api.github.com' "$WORK/update_resources.sh" || fail '资源下载补丁校验失败'
  ! grep -Fq 'hp-netq-public' "$WORK/update_resources.sh" || fail '资源下载仍残留公共隧道依赖'
  sh -n "$WORK/update_resources.sh" || fail 'update_resources.sh 语法预检失败'
  # 谷歌检查：公共 generate_204 四地址轮换直连；百度直连重试。
  # 旧版经隧道/主组的 hp_cmd 整行换掉，新装从原版单行替换。
  cat > "$WORK/hp-cc-new.txt" <<'__HP_CC_NEW__'
const hp_cmd = (req.args?.site === 'google') ? 'n=$(( $(date +%s) % 4 )); set -- https://www.google.com/generate_204 https://www.gstatic.com/generate_204 https://www.youtube.com/generate_204 https://cp.cloudflare.com/generate_204; while [ "$n" -gt 0 ]; do set -- "$2" "$3" "$4" "$1"; n=$((n-1)); done; for u in "$@"; do env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY /usr/bin/wget -qT4 -O /dev/null "$u" 2>/dev/null && exit 0; done; exit 1' : 'for i in 1 2; do env -u http_proxy -u https_proxy /usr/bin/wget --spider -qT4 https://www.baidu.com 2>/dev/null && exit 0; done; exit 1'; /* HP_RESFIX_V2 HP_DIRECT204 */ return { result: (system(hp_cmd, 20000) === 0) };
__HP_CC_NEW__
  if grep -Fq 'const hp_cmd =' "$WORK/luci.homeproxy"; then
    if ! grep -Fq 'HP_DIRECT204' "$WORK/luci.homeproxy"; then
      awk -v snippet="$WORK/hp-cc-new.txt" '
        /const hp_cmd =/ { while ((getline line < snippet) > 0) print line; close(snippet); done=1; next }
        { print }
        END { if (!done) exit 64 }
      ' "$WORK/luci.homeproxy" > "$WORK/luci.homeproxy.direct" || fail '谷歌检查去隧道升级失败'
      cat "$WORK/luci.homeproxy.direct" > "$WORK/luci.homeproxy"
      rm -f "$WORK/luci.homeproxy.direct"
      say '谷歌检查已取消隧道依赖：公共 204 四地址轮换直连'
    fi
  else
    HP_CC_OLD='return { result: (system(`/usr/bin/wget --spider -qT3 ${url} 2>"/dev/null"`, 3100) === 0) };'
    HP_CC_NEW=$(cat "$WORK/hp-cc-new.txt")
    if grep -Fq -- "$HP_CC_OLD" "$WORK/luci.homeproxy"; then
      replace_once "$WORK/luci.homeproxy" "$HP_CC_OLD" "$HP_CC_NEW" || fail '谷歌检查改公共204直连失败'
    else
      say '警告：luci.homeproxy 里没找到 connection_check 旧代码，跳过谷歌检查修复（HP_RESFIX_V2）'
    fi
  fi
  if grep -Fq 'HP_DIRECT204' "$WORK/luci.homeproxy" && command -v ucode >/dev/null 2>&1 && ! ucode -c -o "$WORK/luci.homeproxy.resfix.ucb" "$WORK/luci.homeproxy" >"$WORK/rpc-resfix.log" 2>&1; then
    cat "$WORK/rpc-resfix.log" >&2; fail 'luci.homeproxy 谷歌检查补丁语法检查失败，未改动'
  fi
  rm -f "$WORK/luci.homeproxy.resfix.ucb" "$WORK/rpc-resfix.log"
  ! grep -Fq 'hp-netq-public' "$WORK/luci.homeproxy" || fail '谷歌检查仍残留公共隧道依赖'
  say '资源更新直连重试、谷歌检查公共 204 四地址轮换直连（不经隧道/Worker，不扣10W，失败如实显示）'
}


# HP_CUSTOMSITE_V1：用户直连规则（customsite）。
# 权威清单是 custom/customsite.json（构建时由 build.sh 转成 line 格式）；
# 生成器读 /etc/homeproxy/resources/customsite.txt，每行 "<type>=<value>"，
# 类型：domain / domain_suffix / domain_keyword / domain_regex / ip_cidr。
# 域名类规则合并成一个 inline rule-set 走 direct-out；ip_cidr 单独成一条 ip 规则。
# 文件缺失或为空时完全不改动现有路由。
hp_customsite_payloads() {
  cat > "$WORK/customsite-generator.txt" <<'__HP_CUSTOMSITE_GENERATOR_UC__'
/* HP_CUSTOMSITE_V1: user direct rules from /etc/homeproxy/resources/customsite.txt.
 * One entry per line: "<type>=<value>" with type one of domain, domain_suffix,
 * domain_keyword, domain_regex, ip_cidr. A bare line (no "=") is treated as an
 * exact domain. Domain entries are merged into one inline rule-set routed to
 * direct-out; ip_cidr entries become one inline ip rule. The file is optional:
 * missing or empty leaves routing untouched. */
let cs_set = { domain: [], domain_suffix: [], domain_keyword: [], domain_regex: [], ip_cidr: [] };
try {
	for (let cs_line in split(readfile(HP_DIR + '/resources/customsite.txt') || '', '\n')) {
		cs_line = trim(cs_line);
		if (isEmpty(cs_line) || index(cs_line, '#') == 0)
			continue;
		const cs_eq = index(cs_line, '=');
		if (cs_eq <= 0) {
			if (cs_set.domain.length < 1000) push(cs_set.domain, cs_line);
			continue;
		}
		const cs_type = lc(trim(substr(cs_line, 0, cs_eq)));
		const cs_value = trim(substr(cs_line, cs_eq + 1));
		if (cs_value && cs_set[cs_type]) push(cs_set[cs_type], cs_value);
	}
} catch (e) { cs_set = { domain: [], domain_suffix: [], domain_keyword: [], domain_regex: [], ip_cidr: [] }; }
if (length(cs_set.domain) || length(cs_set.domain_suffix) || length(cs_set.domain_keyword) || length(cs_set.domain_regex)) {
	let cs_rules = [];
	if (length(cs_set.domain)) push(cs_rules, { domain: cs_set.domain });
	if (length(cs_set.domain_suffix)) push(cs_rules, { domain_suffix: cs_set.domain_suffix });
	if (length(cs_set.domain_keyword)) push(cs_rules, { domain_keyword: cs_set.domain_keyword });
	if (length(cs_set.domain_regex)) push(cs_rules, { domain_regex: cs_set.domain_regex });
	if (!rule_set_defined('customsite-direct')) {
		push(config.route.rule_set, { type: 'inline', tag: 'customsite-direct', rules: cs_rules });
		push(config.route.rules, { rule_set: 'customsite-direct', action: 'route', outbound: 'direct-out' });
	}
}
if (length(cs_set.ip_cidr))
	push(config.route.rules, { ip_cidr: cs_set.ip_cidr, action: 'route', outbound: 'direct-out' });
/* HP_CUSTOMSITE_V1 end */
__HP_CUSTOMSITE_GENERATOR_UC__
}
hp_customsite_seed() {
  local res="$HP_SCRIPT/../resources"
  mkdir -p "$res" || return 0
  if [ ! -e "$res/customsite.txt" ]; then
    : > "$res/customsite.txt"
    say 'customsite 直连规则：已创建空文件（每行一条，如 domain=example.com）'
  elif [ -s "$res/customsite.txt" ]; then
    say 'customsite 直连规则：沿用现有 resources/customsite.txt'
  fi
}
hp_ai_video_payloads() {
  cat > "$WORK/ai-video-generator.txt" <<'__HP_AI_VIDEO_GENERATOR_UC__'
/* HP_AI_VIDEO_V1: built-in proxy group for the AI / video services; IPv4 only. */
let ai_video_members = [];
if (main_node === 'urltest') ai_video_members = main_urltest_nodes;
else if (main_node === 'fallback') ai_video_members = main_fallback_nodes;
else if (main_node === 'balancer') ai_video_members = main_balancer_nodes;
else if (main_node !== 'nil' && !isEmpty(main_node)) ai_video_members = [ main_node ];

if (uci.get(uciconfig, ucimain, 'hp_ai_video') !== '0' && !isEmpty(ai_video_members) && !outbound_tag_defined('ai-video-out')) {
	push(config.outbounds, {
		type: 'urltest',
		tag: 'ai-video-out',
		outbounds: map(ai_video_members, (k) => node_out_tag(k)),
		interval: strToTime(uci.get(uciconfig, ucimain, 'main_urltest_interval') || '120'),
		tolerance: strToInt(uci.get(uciconfig, ucimain, 'main_urltest_tolerance')),
		interrupt_exist_connections: strToBool(uci.get(uciconfig, ucimain, 'main_urltest_interrupt_exist_connections'))
	});
}

if (outbound_tag_defined('ai-video-out') && !rule_set_defined('ai-video-proxy')) {
	push(config.route.rule_set, {
		type: 'inline',
		tag: 'ai-video-proxy',
		rules: [ { domain: [ 'arena.ai', 'huaren.live', 'huavod.com' ] } ]
	});
}

if (outbound_tag_defined('ai-video-out')) {
	push(config.route.rules, {
		rule_set: 'ai-video-proxy',
		ip_version: 4,
		action: 'route',
		outbound: 'ai-video-out'
	});
}
/* HP_AI_VIDEO_V1 end */
__HP_AI_VIDEO_GENERATOR_UC__
}

hp_ai_video_stage() {
  [ -s "$WORK/generate_client.uc" ] || return 0
  if ! grep -Fq 'HP_AI_VIDEO_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "if (ipv6_support === '1')" "$WORK/ai-video-generator.txt" || fail '内置 AI/视频代理组插入锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" '/* HP_AI_VIDEO_V1:' 'HP_AI_VIDEO_V1 end' "$WORK/ai-video-generator.txt" || fail '内置 AI/视频代理组升级失败'
  fi
  [ "$(grep -cF 'HP_AI_VIDEO_V1 end' "$WORK/generate_client.uc")" = 1 ] || fail '内置 AI/视频代理组重复或残缺'
}

hp_customsite_stage() {
  [ -s "$WORK/generate_client.uc" ] || return 0
  if ! grep -Fq 'HP_CUSTOMSITE_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "rule_set: [ 'geosite-cn', 'geoip-cn' ]," "$WORK/customsite-generator.txt" || fail 'customsite 规则块插入锚点不匹配'
  else
    hp_sync_block "$WORK/generate_client.uc" '/* HP_CUSTOMSITE_V1:' 'HP_CUSTOMSITE_V1 end' "$WORK/customsite-generator.txt" || fail 'customsite 规则块升级失败'
  fi
  [ "$(grep -cF 'HP_CUSTOMSITE_V1 end' "$WORK/generate_client.uc")" = 1 ] || fail 'customsite 规则块重复或残缺'
}
hp_customsite_rpc() {
  local old="index(['direct_list', 'proxy_list', 'proxy_ipv4_domain_list', 'direct_ipv4_domain_list'], req.args?.type) === -1"
  local new="index(['direct_list', 'proxy_list', 'proxy_ipv4_domain_list', 'direct_ipv4_domain_list', 'customsite'], req.args?.type) === -1"
  local o n
  o=$(grep -Fc "$old" "$WORK/luci.homeproxy" || true)
  n=$(grep -Fc "$new" "$WORK/luci.homeproxy" || true)
  if [ "$o" = 2 ] && [ "$n" = 0 ]; then
    replace_literal_count "$WORK/luci.homeproxy" "$old" "$new" 2 || fail 'luci.homeproxy customsite 白名单替换失败'
  elif [ "$o" != 0 ] || [ "$n" != 2 ]; then
    fail 'luci.homeproxy 域名列表白名单状态不完整，停止修改'
  fi
}

case "${1:-install}" in
  install) install ;;
  seed-rules) hp_seed_app_rules ;;
  regrant) hp_session_regrant ;;
  status|check) status ;;
  repair|fix) hp_clash_api_repair ;;
  ui-fix|theme-fix) ui_fix ;;
  clean|cleanup) cleanup_old_backups; say '已清理旧的时间戳备份，只保留 feature-original 里的固定基线。' ;;
  off|uninstall) off ;;
  *) echo '用法：sh /tmp/homeproxy-ui-layer.sh [install|status|repair|ui-fix|clean|off]' ; exit 2 ;;
esac

