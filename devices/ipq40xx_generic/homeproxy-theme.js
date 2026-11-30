'use strict';
'require baseclass';

/*
 * HomeProxy 统一界面主题（LuCI 模块写法：没有 export，用 return baseclass.extend）
 * 作用：1) 注入统一卡片样式  2) 界面英文统一翻成中文  3) 文本框自动撑高、不出现内部滚动条
 */

const HP_THEME_ID = 'hp-theme-css';

const HP_THEME_CSS = `
/* ===== 页面宽度：左右留白收窄，但不铺满 ===== */
#maincontent, .main .container, .main-right > .container, main > .container {
  max-width: 100% !important; width: 100% !important; margin-left: auto !important; margin-right: auto !important;
  padding-left: 6px !important; padding-right: 6px !important; box-sizing: border-box !important;
}
.cbi-map { max-width: 100% !important; margin: 0 !important; height: auto !important; }

/* ===== 页面大标题 ===== */
.cbi-map > h2, #maincontent > h2, .main h2 {
  margin: 8px 0 12px; padding: 10px 16px; font-weight: 900; font-size: 1.35em;
  color: #fff !important; background: linear-gradient(90deg, #168a55, #0aa5a0);
  border: 3px solid #0b6b4a; border-radius: 12px; box-shadow: 0 3px 0 rgba(0,0,0,.18);
}
.cbi-map-descr { font-weight: 600; margin: 6px 0 12px; }

/* ===== 顶部标签页：卡片按钮，选中变色 ===== */
ul.cbi-tabmenu, .cbi-tabmenu { display: flex !important; flex-wrap: wrap; gap: 8px; margin: 10px 0 14px !important; padding: 8px !important; border: 3px solid #0b6b4a; border-radius: 12px; background: #e3f4ec; list-style: none; }
.cbi-tabmenu > li { margin: 0 !important; }
.cbi-tabmenu > li > a { display: block; padding: 8px 16px !important; font-weight: 800 !important; color: #10333a !important; background: #fff; border: 2px solid #0aa5a0; border-radius: 9px; box-shadow: 0 2px 0 rgba(0,0,0,.14); text-decoration: none; }
.cbi-tabmenu > li:hover > a { background: #fff3e0; border-color: #ef6c00; }
.cbi-tabmenu > li.cbi-tab > a, .cbi-tabmenu > li.active > a { color: #fff !important; background: linear-gradient(90deg, #ef6c00, #ff9800); border-color: #b34700; }

/* ===== 分区：粗色边大框卡片（第一层绿青，嵌套层橙色） ===== */
.cbi-section {
  box-sizing: border-box; height: auto !important; max-height: none !important; overflow: visible !important;
  margin: 12px 0 16px; padding: 14px 16px; border: 3px solid #0b8a6a; border-bottom-width: 5px; border-radius: 14px;
  background: rgba(11,138,106,.16); box-shadow: 0 4px 12px rgba(0,0,0,.18);
}
.cbi-section .cbi-section { border-color: #ef6c00; background: rgba(255,152,0,.20); box-shadow: 0 2px 8px rgba(0,0,0,.10); }
.cbi-section .cbi-section .cbi-section { border-color: #0aa5a0; background: rgba(10,165,160,.20); }

/* 分区标题 */
.cbi-section > h3, .cbi-section > legend, .cbi-section > h4, .cbi-section-node > h3 {
  margin: -4px -4px 12px; padding: 8px 14px; font-weight: 900; color: #fff !important;
  background: linear-gradient(90deg, #0b8a6a, #0aa5a0); border-radius: 9px; border: 2px solid #076a52;
}
.cbi-section .cbi-section > h3, .cbi-section .cbi-section > legend, .cbi-section .cbi-section > h4 {
  background: linear-gradient(90deg, #ef6c00, #ff9800); border-color: #b34700;
}
.cbi-section-descr { font-weight: 600; margin-bottom: 10px; }

/* ===== 选项行：一行一张小卡片 ===== */
.cbi-value { box-sizing: border-box; margin: 6px 0 !important; padding: 8px 10px !important; border: 2px solid #0b8a6a; border-radius: 10px; background: rgba(11,138,106,.10); }
.cbi-value:hover { border-color: #ef6c00; }
.cbi-value:focus-within { border-color: #0aa5a0; background: #e0f6f3; color: #10333a; }
.cbi-value-title { font-weight: 800 !important; }
.cbi-value-description { font-weight: 500; opacity: .9; }
.cbi-value:has(input[type=checkbox]:checked) { border-color: #168a55; background: #e3f6e8; color: #10331a; }

/* ===== 表格：表头加粗、反差色；行卡片化；选中变色 ===== */
.cbi-section-table, table.table, .table { height: auto !important; max-height: none !important; overflow: visible !important; }
.cbi-section-table .cbi-section-table-titles .th, .cbi-section-table-titles .th, .table .tr.table-titles .th, table.table th, .table .th {
  font-weight: 900 !important; color: #fff !important; background: #0b8a6a !important; border-bottom: 3px solid #ef6c00 !important; padding: 8px 10px !important;
}
.cbi-section-table-row, .table .tr { border-bottom: 2px solid rgba(11,138,106,.7); }
.cbi-section-table-row:hover, .table .tr:hover { background: rgba(255,152,0,.14) !important; }
.cbi-section-table-row:has(input[type=checkbox]:checked) { background: #dceeff !important; box-shadow: inset 5px 0 0 #1769aa; }
.cbi-section-table-row.cbi-rowstyle-1 { background: rgba(10,165,160,.06); }

/* ===== 按钮 ===== */
.cbi-button, button.btn, .btn { font-weight: 800 !important; border-width: 2px !important; border-radius: 8px !important; }
.cbi-button-action, .cbi-button-apply, .cbi-button-save { color: #fff !important; background: linear-gradient(90deg, #168a55, #0aa5a0) !important; border-color: #0b6b4a !important; }
.cbi-button-negative, .cbi-button-remove, .cbi-button-reset { color: #fff !important; background: linear-gradient(90deg, #d84315, #ef6c00) !important; border-color: #a33200 !important; }

/* ===== 输入框 / 下拉 / 多选 ===== */
.cbi-value-field input:not([type=checkbox]):not([type=radio]), .cbi-value-field select, .cbi-value-field textarea { border: 2px solid #0aa5a0 !important; border-radius: 7px !important; font-weight: 600; max-width: 100%; box-sizing: border-box; }
.cbi-value-field textarea { height: auto; min-height: 90px; overflow: hidden !important; resize: vertical; }
input[type=checkbox], input[type=radio] { accent-color: #ef6c00; }
.cbi-dropdown > ul > li[selected], .cbi-dropdown > ul > li.selected { color: #fff !important; background: #168a55 !important; font-weight: 800; }

/* ===== 全部展开：不限高、不出现内部滚动 ===== */
.hp-list { height: auto !important; max-height: none !important; overflow: visible !important; }
.hp-tr, .hp-groups, .hp-pane { max-height: none !important; overflow: visible !important; }
.hp-row.hp-sel, .hp-card.on { border-color: #ef6c00 !important; background: #fff0d9 !important; color: #3a1f00 !important; box-shadow: inset 5px 0 0 #ef6c00 !important; }
.hp-card.on::before { background: #ef6c00 !important; border-color: #ef6c00 !important; }
.hp-pane-title, .hp-head { font-weight: 900; }
.hp-pane-title { background: #0b8a6a !important; color: #fff !important; }
.cbi-tab-descr { display: block; }

/* ===== 弹窗（编辑节点等）也用卡片风格 ===== */
.modal { max-width: 1100px !important; border: 3px solid #0b8a6a !important; border-radius: 14px !important; }
.modal > h4 { font-weight: 900; color: #fff !important; background: linear-gradient(90deg, #0b8a6a, #0aa5a0); border-radius: 9px; padding: 8px 14px; }

@media (max-width: 850px) {
  .cbi-section { padding: 10px; border-radius: 10px; }
  .cbi-tabmenu > li > a { padding: 6px 10px !important; }
}

/* ===== 液态玻璃：半透明 + 背景模糊 + 高光边 ===== */
html, body { background: linear-gradient(135deg, #a9b6f7 0%, #bdb0f3 50%, #cfa9ea 100%) fixed !important; }
.main, .main-right, #maincontent, .container, .cbi-map { background: transparent !important; }
.cbi-section, .cbi-value, .hp-batch,
#cbi-homeproxy-node .cbi-section-table-row, .modal, .cbi-tabmenu {
  -webkit-backdrop-filter: blur(16px) saturate(170%); backdrop-filter: blur(16px) saturate(170%);
}
.cbi-section { background: rgba(255,255,255,.20) !important; border: 3px solid rgba(16,190,150,.85) !important; border-bottom-width: 5px !important;
  box-shadow: 0 8px 28px rgba(60,40,140,.22), inset 0 1px 0 rgba(255,255,255,.7), inset 0 0 22px rgba(255,255,255,.12) !important; }
.cbi-section .cbi-section { background: rgba(255,170,80,.20) !important; border-color: rgba(255,140,30,.95) !important; }
.cbi-section .cbi-section .cbi-section { background: rgba(10,200,200,.18) !important; border-color: rgba(10,165,160,.95) !important; }
.cbi-value { background: rgba(255,255,255,.26) !important; border: 2px solid rgba(255,255,255,.75) !important;
  box-shadow: 0 3px 10px rgba(60,40,140,.14), inset 0 1px 0 rgba(255,255,255,.8) !important; }
.cbi-value:focus-within { background: rgba(120,230,215,.38) !important; border-color: rgba(10,165,160,.95) !important; }
.cbi-value:has(input[type=checkbox]:checked) { background: rgba(110,230,150,.38) !important; border-color: rgba(22,138,85,.95) !important; }
.cbi-tabmenu { background: rgba(255,255,255,.22) !important; border-color: rgba(16,190,150,.85) !important; }
.cbi-tabmenu > li > a { background: rgba(255,255,255,.40) !important; }
.cbi-tabmenu > li.cbi-tab > a, .cbi-tabmenu > li.active > a { background: linear-gradient(90deg, rgba(239,108,0,.95), rgba(255,152,0,.95)) !important; }
#cbi-homeproxy-node .cbi-section-table-row, .hp-batch {
  background: rgba(255,255,255,.30) !important; border: 2px solid rgba(255,255,255,.80) !important; border-bottom: 4px solid rgba(16,190,150,.85) !important;
  color: #1b1740 !important;
  box-shadow: 0 6px 18px rgba(60,40,140,.20), inset 0 1px 0 rgba(255,255,255,.9), inset 0 -1px 0 rgba(255,255,255,.25) !important; }
#cbi-homeproxy-node .cbi-section-table-row:hover { background: rgba(255,200,120,.40) !important; border-color: rgba(255,140,30,.95) !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-current { background: rgba(90,170,255,.38) !important; border: 3px solid rgba(23,105,170,.95) !important; color: #0c2440 !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-selected { background: rgba(255,120,120,.38) !important; border-color: rgba(214,69,69,.95) !important; }
.hp-row.hp-sel, .hp-card.on { background: rgba(255,190,100,.45) !important; }
.modal { background: rgba(235,232,255,.55) !important; border-color: rgba(16,190,150,.9) !important; }
.cbi-section-table-row:hover, .table .tr:hover { background: rgba(255,170,80,.28) !important; }
.cbi-section-table-row.cbi-rowstyle-1 { background: rgba(255,255,255,.14) !important; }


/* ===== 节点框内：浅天蓝玻璃 ===== */
.hp-card, .hp-row, #cbi-homeproxy-node .cbi-section-table-row {
  background: linear-gradient(145deg, rgba(196,236,250,.85), rgba(176,226,246,.72)) !important;
  border-color: rgba(60,160,200,.9) !important; color: #0c2a3a !important;
  -webkit-backdrop-filter: blur(14px) saturate(160%); backdrop-filter: blur(14px) saturate(160%);
}
.hp-card:hover, .hp-row:hover, #cbi-homeproxy-node .cbi-section-table-row:hover { background: linear-gradient(145deg, rgba(255,214,150,.9), rgba(255,196,120,.8)) !important; }
.hp-card.on, .hp-row.hp-sel { background: linear-gradient(145deg, rgba(255,205,130,.95), rgba(255,180,90,.9)) !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-current { background: linear-gradient(145deg, rgba(120,190,255,.9), rgba(90,165,245,.85)) !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-selected { background: linear-gradient(145deg, rgba(255,170,170,.9), rgba(250,140,140,.85)) !important; }


/* ===== 简约醒目：去掉多余线框，只保留最外层卡片 + 表头 + 状态色 ===== */
.cbi-section { border: 2px solid rgba(16,190,150,.9) !important; border-radius: 14px !important; background: rgba(255,255,255,.22) !important; box-shadow: 0 6px 20px rgba(60,40,140,.16) !important; }
.cbi-section .cbi-section, .cbi-section .cbi-section .cbi-section { border: 0 !important; box-shadow: none !important; background: transparent !important; padding: 0 !important; margin: 6px 0 !important; border-radius: 0 !important; }
.cbi-section > h3, .cbi-section > legend, .cbi-section > h4, .cbi-section-node > h3 { border: 0 !important; box-shadow: none !important; }
.cbi-value { border: 0 !important; border-bottom: 1px solid rgba(255,255,255,.55) !important; border-radius: 0 !important; background: transparent !important; box-shadow: none !important; margin: 0 !important; padding: 10px 6px !important; }
.cbi-value:focus-within { background: rgba(255,255,255,.28) !important; }
.cbi-value:has(input[type=checkbox]:checked) { background: rgba(110,230,150,.25) !important; }
.cbi-tabmenu { border: 0 !important; background: transparent !important; box-shadow: none !important; padding: 4px 0 !important; -webkit-backdrop-filter: none; backdrop-filter: none; }
.cbi-tabmenu > li > a { border: 0 !important; border-radius: 10px !important; box-shadow: none !important; background: rgba(255,255,255,.45) !important; }
.cbi-section-table, table.table, .table, .cbi-section-table-row, .table .tr { border-radius: 0 !important; }
.cbi-section-table-row, .table .tr { border-bottom: 1px solid rgba(255,255,255,.6) !important; }
.cbi-section-table .cbi-section-table-titles .th, .cbi-section-table-titles .th, .table .tr.table-titles .th, table.table th, .table .th { border: 0 !important; }
.cbi-value-field input:not([type=checkbox]):not([type=radio]), .cbi-value-field select, .cbi-value-field textarea,
textarea, input[type=text], select { border: 1px solid rgba(16,150,140,.7) !important; background: rgba(255,255,255,.55) !important; color: #12263a !important; border-radius: 8px !important; box-shadow: none !important; }
textarea { -webkit-backdrop-filter: blur(10px); backdrop-filter: blur(10px); }
.hp-card, .hp-row, #cbi-homeproxy-node .cbi-section-table-row { border: 1px solid rgba(60,160,200,.55) !important; border-bottom-width: 1px !important; box-shadow: 0 2px 8px rgba(60,40,140,.12) !important; border-radius: 12px !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-current { border: 2px solid rgba(23,105,170,.9) !important; }
.hp-row.hp-sel, .hp-card.on { box-shadow: none !important; border: 1px solid rgba(239,108,0,.9) !important; }
.hp-batch { border: 0 !important; box-shadow: none !important; background: rgba(255,255,255,.3) !important; }
.modal { border: 2px solid rgba(16,190,150,.9) !important; }


/* ===== 第 4 轮：下拉选中色、输入框拉长、选中更亮 ===== */
.cbi-dropdown > ul > li[selected], .cbi-dropdown > ul > li.selected, .cbi-dropdown > ul > li[selected]:hover {
  background: linear-gradient(145deg, rgba(196,236,250,.95), rgba(176,226,246,.9)) !important; color: #0c2a3a !important; font-weight: 800; border-radius: 6px; }
.cbi-dropdown > ul > li:hover { background: rgba(255,214,150,.9) !important; color: #3a1f00 !important; }
.cbi-value-field { flex: 1 1 auto !important; min-width: 0 !important; max-width: 100% !important; }
.cbi-value-field .cbi-dynlist, .cbi-value-field .cbi-dynlist > .item, .cbi-value-field .cbi-dynlist > .add-item,
.cbi-value-field input[type=text], .cbi-value-field input[type=password], .cbi-value-field input[type=number], .cbi-value-field textarea { width: 100% !important; max-width: 100% !important; box-sizing: border-box; }
.cbi-value-field .cbi-dynlist > .item { display: block; }
.cbi-value-field .cbi-dynlist > .add-item { display: flex; }
#cbi-homeproxy-node .cbi-section-table-row > .td { background: transparent !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-current, #cbi-homeproxy-node .cbi-section-table-row.hp-node-current:hover {
  background: linear-gradient(145deg, rgba(240,250,255,.98), rgba(222,243,255,.96)) !important; border: 2px solid rgba(23,105,170,.95) !important; color: #0c2440 !important; }
#cbi-homeproxy-node .cbi-section-table-row.hp-node-selected, #cbi-homeproxy-node .cbi-section-table-row.hp-node-selected:hover {
  background: linear-gradient(145deg, rgba(255,240,240,.98), rgba(255,222,222,.96)) !important; border: 2px solid rgba(214,69,69,.95) !important; }
.hp-card.on, .hp-row.hp-sel { background: linear-gradient(145deg, rgba(255,246,228,.98), rgba(255,230,190,.96)) !important; }


/* ===== THEME_V5：最终覆盖（提高优先级，保证生效）===== */
html body .cbi-dropdown[open] > ul.dropdown > li[selected], html body .cbi-dropdown[open] > ul.dropdown > li.selected {
  background: #bfe6ff !important; color: #0a2540 !important; font-weight: 800 !important; border-radius: 6px !important; }
html body .cbi-dropdown:not([open]) > ul > li, html body .cbi-dropdown:not([open]) > ul > li[selected], html body .cbi-dropdown:not([open]) > ul > li[display] {
  background: transparent !important; color: inherit !important; border-radius: 0 !important; }
html body .cbi-dropdown.btn > ul > li, html body .cbi-dropdown.btn > ul > li[selected] { background: transparent !important; color: #fff !important; }
html body .cbi-dropdown > ul > li:not([selected]):hover { background: #ffe2b3 !important; color: #3a1f00 !important; }
html body .cbi-value-field { flex: 1 1 0 !important; width: 100% !important; max-width: 100% !important; min-width: 0 !important; }
html body .cbi-value-field .cbi-dynlist { display: block !important; width: 100% !important; max-width: 100% !important; }
html body .cbi-value-field .cbi-dynlist > .item, html body .cbi-value-field .cbi-dynlist > .add-item { width: 100% !important; max-width: 100% !important; box-sizing: border-box !important; }
html body .cbi-value-field .cbi-dynlist > .item > span, html body .cbi-value-field .cbi-dynlist > .item > input { flex: 1 1 auto !important; }
html body .cbi-value-field input[type=text], html body .cbi-value-field input[type=password], html body .cbi-value-field input[type=number],
html body .cbi-value-field textarea { width: 100% !important; max-width: 100% !important; box-sizing: border-box !important; }
html body #cbi-homeproxy-node .cbi-section-table-row, html body .hp-card, html body .hp-row {
  background: linear-gradient(145deg, #b9e3ff, #8ccaff) !important; border: 1px solid #3b8fe0 !important; color: #08233d !important; }
html body #cbi-homeproxy-node .cbi-section-table-row > .td, html body #cbi-homeproxy-node .cbi-section-table-row > .td * { background-color: transparent !important; }
html body #cbi-homeproxy-node .cbi-section-table-row .cbi-button { background-color: rgba(255,255,255,.85) !important; }
html body #cbi-homeproxy-node .cbi-section-table-row:hover, html body .hp-card:hover { background: linear-gradient(145deg, #ffe9c4, #ffd08a) !important; border-color: #ef6c00 !important; }
html body #cbi-homeproxy-node .cbi-section-table-row.hp-node-current, html body #cbi-homeproxy-node .cbi-section-table-row.hp-node-current:hover {
  background: linear-gradient(145deg, #f4fbff, #dcf1ff) !important; border: 2px solid #1769aa !important; }
html body #cbi-homeproxy-node .cbi-section-table-row.hp-node-selected, html body #cbi-homeproxy-node .cbi-section-table-row.hp-node-selected:hover {
  background: linear-gradient(145deg, #fff3f3, #ffdede) !important; border: 2px solid #d64545 !important; }
html body .hp-card.on, html body .hp-row.hp-sel { background: linear-gradient(145deg, #fff7e6, #ffe3b0) !important; border: 2px solid #ef6c00 !important; }


/* ===== 节点选择器：去线条 + 可折叠 ===== */
html body .hp-tr, html body .hp-groups { border: 0 !important; box-shadow: none !important; background: transparent !important; padding: 4px !important; }
html body .hp-pane { border: 0 !important; border-radius: 12px !important; background: rgba(255,255,255,.18) !important; box-shadow: none !important; }
html body .hp-pane-title { border-bottom: 0 !important; user-select: none; }
html body .hp-tools, html body .hp-foot, html body .hp-list { border: 0 !important; border-top: 0 !important; }
html body .hp-foot { background: transparent !important; }
html body .hp-list { height: auto !important; max-height: none !important; overflow: visible !important; }
html body .hp-pane.hp-collapsed > *:not(.hp-pane-title) { display: none !important; }
html body .hp-pane.hp-collapsed > .hp-pane-title { border-radius: 12px !important; }
html body .cbi-value, html body .cbi-value-description + *, html body .cbi-section-descr { border-top: 0 !important; }


/* ===== 下拉菜单置顶：去掉会遮挡的叠层 ===== */
html body .cbi-section, html body .cbi-value, html body .cbi-tabmenu, html body .hp-batch, html body .hp-pane, html body textarea {
  -webkit-backdrop-filter: none !important; backdrop-filter: none !important; }
html body .cbi-section:has(.cbi-dropdown[open]), html body .cbi-value:has(.cbi-dropdown[open]), html body .cbi-section-node:has(.cbi-dropdown[open]),
html body .hp-pane:has(.cbi-dropdown[open]), html body .cbi-dynlist:has(.cbi-dropdown[open]) { position: relative !important; z-index: 100000 !important; overflow: visible !important; }
html body .cbi-dropdown[open] { z-index: 100001 !important; position: relative !important; }
html body .cbi-dropdown[open] > ul.dropdown { z-index: 100002 !important; background: #ffffff !important; color: #12263a !important;
  -webkit-backdrop-filter: none !important; backdrop-filter: none !important; box-shadow: 0 10px 30px rgba(40,30,120,.35) !important; border: 1px solid #9fb4d8 !important; opacity: 1 !important; }
html body .cbi-dropdown[open] > ul.dropdown > li { background: #ffffff; color: #12263a !important; }
html body .cbi-dropdown[open] > ul.dropdown > li:hover { background: #ffe2b3 !important; }
html body .cbi-dropdown[open] > ul.dropdown > li[selected] { background: #bfe6ff !important; }

`;

/* ===== 英文 → 中文（整句完全匹配才替换） ===== */
const HP_I18N = {
	'HomeProxy': 'HomeProxy 代理', 'Edit nodes': '节点设置', 'Nodes': '节点', 'Node': '节点',
	'Client settings': '客户端设置', 'Node settings': '节点设置', 'Server settings': '服务器设置', 'Service status': '服务状态',
	'Routing Settings': '路由设置', 'DNS Settings': 'DNS 设置', 'Routing Rules': '分流规则', 'Dashboard': '仪表盘',
	'Access Control': '访问控制', 'Tailscale': 'Tailscale 组网', 'Subscriptions': '订阅', 'Interface Control': '接口控制',
	'LAN IP Policy': '局域网 IP 策略', 'WAN IP Policy': '广域网 IP 策略', 'Proxy Domain List': '代理域名列表', 'Direct Domain List': '直连域名列表',
	'Main node': '主节点', 'Disable': '关闭', 'URLTest': '自动测速', 'Test interval': '测速间隔', 'Test tolerance': '测速容差',
	'DNS server': 'DNS 服务器', 'China DNS server': '国内 DNS 服务器', 'DNS server (fallback)': 'DNS 服务器（备用）',
	'China DNS server (fallback)': '国内 DNS 服务器（备用）', 'DNS fallback strategy': 'DNS 备用策略', 'DNS fallback timeout': 'DNS 备用超时',
	'Routing mode': '路由模式', 'Bypass mainland China': '绕过中国大陆', 'Global': '全局', 'Routing ports': '路由端口',
	'All ports': '所有端口', 'Proxy mode': '代理模式', 'TCP/IP stack': 'TCP/IP 协议栈', 'Bypass China traffic': '绕过中国流量',
	'Reject QUIC to non-China': '拒绝非中国 QUIC', 'IPv6 support': 'IPv6 支持', 'Routing rule': '分流规则', 'Add a routing rule': '添加分流规则',
	'Enable': '启用', 'Service': '服务', 'Service name': '服务名称', 'Custom': '自定义', 'Custom rule type': '自定义规则类型',
	'Domain list': '域名列表', 'Custom domains': '自定义域名', 'Direct': '直连', 'Reject': '拒绝', 'Same as main node': '同主节点',
	'Separate URLTest': '独立自动测速', 'Interrupt existing connections': '中断现有连接', 'Listen port': '监听端口', 'API secret': 'API 密钥',
	'Open dashboard': '打开仪表盘', 'Listen interfaces': '监听接口', 'Bind interface': '绑定接口', 'Proxy filter mode': '代理过滤模式',
	'Proxy listed only': '仅代理列表内', 'Proxy all except listed': '代理除列表外全部', 'Direct IPv4 IP-s': '直连 IPv4 地址', 'Direct IPv6 IP-s': '直连 IPv6 地址',
	'Proxy IPv4 IP-s': '代理 IPv4 地址', 'Proxy IPv6 IP-s': '代理 IPv6 地址', 'Direct MAC-s': '直连 MAC 地址', 'Proxy MAC-s': '代理 MAC 地址',
	'Gaming mode IPv4 IP-s': '游戏模式 IPv4 地址', 'Gaming mode IPv6 IP-s': '游戏模式 IPv6 地址', 'Gaming mode MAC-s': '游戏模式 MAC 地址',
	'Global proxy IPv4 IP-s': '全局代理 IPv4 地址', 'Global proxy IPv6 IP-s': '全局代理 IPv6 地址', 'Global proxy MAC-s': '全局代理 MAC 地址',
	'Enable Tailscale': '启用 Tailscale', 'Authentication key': '认证密钥', 'Login status': '登录状态', 'Control server': '控制服务器',
	'Hostname': '主机名', 'Accept routes': '接受路由', 'Exit node': '出口节点', 'Advertised routes': '通告路由', 'Advertise as exit node': '通告为出口节点',
	'Allow LAN access with exit node': '出口节点时允许访问局域网',
	'Apply': '应用', 'Applied': '已应用', 'Label': '名称', 'Type': '类型', 'Address': '地址', 'Port': '端口', 'Username': '用户名', 'Password': '密码',
	'Add a node': '添加节点', 'Import share links': '导入分享链接', 'Import': '导入', 'Cancel': '取消', 'Save': '保存', 'Save & Apply': '保存并应用',
	'Reset': '重置', 'Add': '添加', 'Delete': '删除', 'Edit': '编辑', 'Dismiss': '关闭', 'Close': '关闭',
	'Daily GeoIP refresh time. Subscription updates are configured independently for each URL below.': '每日 GeoIP 刷新时间。订阅更新在下方按每个订阅地址分别设置。', 'Auto update': '自动更新', 'Geodata update time': '地理数据更新时间', 'Update via proxy': '通过代理更新', 'Subscription URL-s': '订阅地址',
	'Filter nodes': '过滤节点', 'Blacklist mode': '黑名单模式', 'Whitelist mode': '白名单模式', 'Filter keywords': '过滤关键词',
	'User-Agent': '用户代理(UA)', 'Allow insecure': '允许不安全连接', 'Default packet encoding': '默认包编码',
	'Save subscriptions settings': '保存订阅设置', 'Save current settings': '保存当前设置', 'Update nodes from subscriptions': '从订阅更新节点',
	'Remove all nodes from subscriptions': '移除所有订阅节点', 'No subscription available': '没有可用订阅', 'No subscription node': '没有订阅节点',
	'Transport': '传输方式', 'TLS': 'TLS 加密', 'TLS SNI': 'TLS SNI', 'TLS ALPN': 'TLS ALPN', 'Multiplex': '多路复用', 'Path': '路径', 'Host': '主机',
	'None': '无', 'none': '无', 'default': '默认', 'Default': '默认', 'auto': '自动', 'Collecting data...': '正在收集数据……',
	'RUNNING': '运行中', 'NOT RUNNING': '未运行', 'Current node': '当前节点',
	'Unsaved Changes': '未保存的更改', 'Changes': '更改', 'Configuration': '配置'
};

const HP_SKIP_TAGS = { SCRIPT: 1, STYLE: 1, TEXTAREA: 1, INPUT: 1, CODE: 1, PRE: 1 };

function hpTranslate(root) {
	if (!root || !document.createTreeWalker) return;
	const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
	const nodes = [];
	while (walker.nextNode()) nodes.push(walker.currentNode);

	nodes.forEach((n) => {
		const p = n.parentNode;
		if (!p || HP_SKIP_TAGS[p.nodeName]) return;
		const raw = n.nodeValue;
		if (!raw) return;
		const t = raw.trim();
		if (!t || !Object.prototype.hasOwnProperty.call(HP_I18N, t)) return;
		n.nodeValue = raw.replace(t, HP_I18N[t]);
	});

	root.querySelectorAll('input[type=button], input[type=submit]').forEach((b) => {
		const v = (b.value || '').trim();
		if (Object.prototype.hasOwnProperty.call(HP_I18N, v)) b.value = HP_I18N[v];
	});
}

function hpAutoGrow(root) {
	(root || document).querySelectorAll('textarea').forEach((ta) => {
		ta.style.height = 'auto';
		ta.style.height = (ta.scrollHeight + 4) + 'px';
		if (!ta.dataset.hpGrow) {
			ta.dataset.hpGrow = '1';
			ta.addEventListener('input', () => { ta.style.height = 'auto'; ta.style.height = (ta.scrollHeight + 4) + 'px'; });
		}
	});
}

function hpInjectCss() {
	let style = document.getElementById(HP_THEME_ID);
	if (!style) {
		style = document.createElement('style');
		style.id = HP_THEME_ID;
		document.head.appendChild(style);
	}
	style.textContent = HP_THEME_CSS;
}

let hpTimer = null;
function hpRefresh() {
	if (hpTimer) return;
	hpTimer = setTimeout(() => {
		hpTimer = null;
		const root = document.getElementById('maincontent') || document.body;
		hpTranslate(root);
		hpAutoGrow(root);
	}, 120);
}

function hpInstall() {
	hpInjectCss();
	if (!window.__hpThemeObserver && window.MutationObserver) {
		window.__hpThemeObserver = new MutationObserver(hpRefresh);
		window.__hpThemeObserver.observe(document.body, { childList: true, subtree: true });
	}
	hpRefresh();
}

hpInstall();

return baseclass.extend({
	apply: hpInstall,
	init: hpInstall,
	inject: hpInstall,
	install: hpInstall,
	render: hpInstall,
	refresh: hpRefresh,
	translate: hpTranslate
});
