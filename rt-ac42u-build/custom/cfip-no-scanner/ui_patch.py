"""Compact, independently paged LuCI result panels and recoverable refresh."""
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def once(s, old, new):
    if s.count(old) != 1:
        raise ValueError(f'UI anchor count {s.count(old)}: {old[:100]!r}')
    return s.replace(old, new, 1)


def patch_ui_layout(s, version):
    a = s.index('function renderSeg(')
    b = s.index('var GROUPS = [', a)
    s = s[:a] + (HERE / 'ui_helpers.js').read_text() + '\n' + (HERE / 'result_read.js').read_text() + '\n' + (HERE / 'result_view.js').read_text() + '\n' + s[b:]
    s = once(s, "return E('button', { 'class': 'cbi-button' +", "return E('button', { 'type': 'button', 'class': 'cbi-button' +")
    # Old grouping picked the first data-tab node, sometimes the tab header.
    s = once(s, "\tvar pane = mapEl.querySelector('[data-tab=\"adv\"]');",
             "\tvar panes = mapEl.querySelectorAll('[data-tab=\"adv\"]');\n\tvar pane = Array.prototype.filter.call(panes, function (p) { return p.querySelector('[data-name]'); })[0];")
    a = s.index('\tvar tool = E(', s.index('function groupAdv('))
    b = s.index('\tvar st = E(', a)
    s = s[:a] + "\tif (!dets.length) return;\n\tvar tool = E('div', { 'class': 'cfip-table-tools' }, [q]);\n" + s[b:]
    s = once(s, "var det = E('details', { 'class': 'cfip-grp' });", "var det = E('details', { 'class': 'cfip-grp' });\n\t\tvar key = 'adv-' + g[0]; det.open = !!CFUI.sections[key];\n\t\tdet.addEventListener('toggle', function () { CFUI.sections[key] = det.open; saveUI(); });")
    s = once(s, 'var GROUPS = [', "var GROUPS = [\n\t['终选多连接测速与扫描并发上限', ['conc_cap', 'speed_connections', 'speed_warmup_ms', 'speed_duration_ms', 'speed_max_mb', 'speed_confirm_top', 'speed_confirm_mb']],")
    a = s.index("\t\tvar logBox = E('pre'")
    b = s.index('\t\tvar lastTxt =', a)
    s = s[:a] + '''\t\tvar rawLog = data[1] || '';
\t\tvar logBox = E('pre', { 'style': 'max-height:24em;overflow:auto;white-space:pre-wrap;font-size:12px;padding:12px;border-radius:10px;background:rgba(115,135,150,.07)' });
\t\tvar drawLog = function () {
\t\t\tvar lines = rawLog.split('\\n'), limit = Number(CFUI.logLimit) || 200;
\t\t\tvar text = (lines.length > limit ? '（显示最近 ' + limit + ' 行，共 ' + lines.length + ' 行；导出包含完整日志）\\n' : '') + lines.slice(-limit).join('\\n');
\t\t\tvar bottom = logBox.scrollTop + logBox.clientHeight >= logBox.scrollHeight - 20;
\t\t\tif (logBox.textContent !== text) logBox.textContent = text;
\t\t\tif (bottom) logBox.scrollTop = logBox.scrollHeight;
\t\t};
\t\tdrawLog();
''' + s[b:]
    s = once(s, "\t\tvar cdBox = E('div',", "\t\tvar statusPill = E('div', { 'class': 'cfip-status' });\n\t\tvar paintStatus = function (out) { stBox.textContent = parseStatus(out); var statusText = ST.start ? '● CF 优选 IP · 正在优选' : ST.enabled ? '● CF 优选 IP · 待机，定时优选已启用' : '○ CF 优选 IP · 定时优选未启用'; if (statusPill.textContent !== statusText) statusPill.textContent = statusText; };\n\t\tpaintStatus(data[2] && data[2].stdout);\n\t\tvar cdBox = E('div',")
    s = once(s, '\t\t\tstBox,', "\t\t\tstatusPill,\n\t\t\tfoldSection('backend-status', '后端状态详情', '', stBox, false),")
    anchor = "\t\tvar tick = window.setInterval(function () {"
    s = once(s, anchor, "\t\tvar syncBox = E('div', { 'class': 'cfip-sync', 'role': 'status', 'aria-live': 'polite', 'hidden': '' }, '');\n\t\tvar attachedOnce = false;\n" + anchor)
    s = once(s, "\t\t\tif (!cdBox.isConnected) { window.clearInterval(tick); return; }",
             "\t\t\tif (!cdBox.isConnected) {\n\t\t\t\tif (attachedOnce) { window.clearInterval(tick); if (refreshNow) poll.remove(refreshNow); if (onVisible) document.removeEventListener('visibilitychange', onVisible); }\n\t\t\t\treturn;\n\t\t\t}\n\t\t\tattachedOnce = true;")
    # Replace just the legacy global style node, not theme-wide page rules.
    a = s.index("\t\t\tE('style', {}, '", s.index('var panel ='))
    b = s.index('\n', a)
    css = (HERE / 'ui_style.css').read_text().strip()
    s = s[:a] + "\t\t\tE('style', {}, " + json.dumps(css, ensure_ascii=False) + '),' + s[b:]
    s = once(s, "'class': 'cbi-section cfip-wide'", "'class': 'cbi-section cfip-wide cfip-modern'")
    s = once(s, '\t\t\tcdBox,', "\t\t\tcdBox,\n\t\t\tsyncBox,\n\t\t\tuiButton('立即同步状态 / 日志', function () { refreshNow(); }),")
    s = once(s, "'🏆 IP 速度榜（上次运行）'", "'运行结果 · 入选情况与 DNS 快照'")
    s = once(s, "\t\t\t\tE('div', { 'style': 'margin:.3em 0 .5em' }, [", "\t\t\t\tE('div', { 'class': 'cfip-log-tools' }, [\n\t\t\t\t\tE('select', { 'aria-label': '日志显示行数', 'change': function (ev) { CFUI.logLimit = Number(ev.target.value); saveUI(); drawLog(); } }, [50, 200, 500, 1000].map(function (n) { var attrs = { value: String(n) }; if (n === (Number(CFUI.logLimit) || 200)) attrs.selected = ''; return E('option', attrs, '最近 ' + n + ' 行'); })),")
    s = once(s, "var t = logBox.textContent || '';", "var t = rawLog || '';")
    s = once(s, "logBox.textContent = '（日志已清空）';", "rawLog = ''; drawLog();")
    s = once(s, "m = new form.Map('cfip', 'CF 优选 IP  [v11.17.0-20261203]',", "m = new form.Map('cfip', 'CF 优选 IP [" + version + "]',")
    s = once(s, '四阶段真连接优选：TCP → 自定义 SNI TLS → WebSocket 101 + PING/PONG → 多连接稳态下载；网段按中国电信·广西·固定宽带样本自适应加权，最终按 /16 轮流取优，并保存最近 30 次成功优选历史。',
             '流程：mcis 扫描与初筛 → 节点域名批量校验 → curl 多连接终测 → 综合评分与网段分散 → 写入 DNS。默认零 Worker；初筛与终测速度分别显示，旧记录沿用会单独标注。修改设置后请保存并应用。')
    s = once(s, "\t\ts.tab('adv', '高级参数');", "\t\ts.tab('adv', '高级参数');\n\t\to = s.taboption('adv', form.Value, 'conc_cap', 'mcis 扫描并发上限', '第一层、第二层的并发还会受到此上限约束。默认 20；不控制 curl 终选下载连接数。内存紧张时会自动降低并发。');\n\t\to.datatype = 'range(1,200)'; o.default = '20';")
    a = s.index('\t\twindow.cfipLogPaused = false;')
    b = s.index('\n\t\treturn m.render()', a)
    s = s[:a] + (HERE / 'refresh_ui.js').read_text().rstrip() + s[b:]
    s = once(s, '\t\t\ttry { groupAdv(mapEl, s); } catch (e) { }', "\t\t\tmapEl.classList.add('cfip-form-v2');\n\t\t\ttry { groupAdv(mapEl, s); } catch (e) { console.warn('CFIP advanced grouping:', e); }\n\t\t\tArray.prototype.forEach.call(mapEl.querySelectorAll('.cbi-value-description'), function (description) {\n\t\t\t\tif (description.textContent.length < 100) return;\n\t\t\t\tvar help = E('details', { 'class': 'cfip-help' }, E('summary', {}, '展开参数说明与注意事项'));\n\t\t\t\tdescription.parentNode.insertBefore(help, description); help.appendChild(description);\n\t\t\t});")
    s = once(s, "o.datatype = 'range(1,200)'; o.default = '20';", "o.datatype = 'range(1,200)'; o.default = '20';\n\t\to = s.taboption('adv', form.Value, 'speed_confirm_top', '重点长窗确认 IP 数', '先按需补足终测名额，再对综合评分靠前的候选追加确认。默认最多 3 个；仅时间与流量充足时执行，其余保留短窗标签。0 为关闭。');\n\t\to.datatype = 'range(0,8)'; o.default = '3';\n\t\to = s.taboption('adv', form.Value, 'speed_confirm_mb', '重点确认单 IP 载荷上限（MB）', '默认 200 MB，包含预热，并计入本轮总量。确认目标至少 6 秒；不足最小窗口或失败者不入选，预算不足则不启动确认。');\n\t\to.datatype = 'range(50,200)'; o.default = '200';")
    a = s.index('function readLog() {')
    b = s.index('\nreturn view.extend', a)
    s = s[:a] + """function readLog() {
    return fs.read('/var/log/cfip.log').then(function (t) {
        if (t && String(t).trim()) return t;
        return fs.read('/etc/cfip/last_run.log').then(function (p) { return p ? '（上次运行保存的日志）\\n' + p : ''; }, function () { return ''; });
    }, function (error) {
        return fs.read('/etc/cfip/last_run.log').then(function (p) { if (!p) throw error; return '（实时日志暂不可读，显示上次保存日志）\\n' + p; });
    });
}
""" + s[b:]
    s = s.replace("L.resolveDefault(fs.read('/etc/cfip/last.json'), '')", "L.resolveDefault(requestWithTimeout(readResult(), 12000), '')")
    s = once(s, '\t\t\treadLog(),', "\t\t\tL.resolveDefault(requestWithTimeout(readLog(), 12000), ''),")
    s = s.replace("L.resolveDefault(fs.exec('/usr/bin/cfip', ['status']), null)", "L.resolveDefault(requestWithTimeout(fs.exec('/usr/bin/cfip', ['status']), 12000), null)")
    s = s.replace('CF 优选 IP ·', 'CF 优选 IP [' + version + '] ·')
    corrections = {
        '可填多个；入选前逐个验证，有一个不通就不入选。': '可填多个；入选前按域名批量验证，只补缺失项，全部通过才有资格入选。',
        '它是灰云 DNS 记录，不是 Worker 域名；Worker 域名填在下面的“节点真实域名”。': '它是灰云 DNS 记录；下方节点真实域名填写客户端实际使用的 SNI/Host，不要求部署 Worker。',
        '每个域名各写这么多个；合格 IP 不够时，只写合格的，每个域名分到的数量可能少一些。': '每个域名的目标数量。合格新 IP 不足时尝试保留旧记录补足；仍会缩减现有数量则停止该类型写入并告警，不强行删成更少。',
        '筛选只在阶段二 WS 101 + PING/PONG 取得 colo 后执行。': '筛选在 mcis 严格边缘校验取得 colo 后执行，不依赖 WS/PONG。',
        '筛选只在 WS 101 与 PING/PONG 阶段完成后执行。': '筛选基于 mcis 边缘校验返回的 colo，不要求 Worker 或 WS。',
        '探测只访问 Cloudflare 边缘（速度测试 + /cdn-cgi/trace），不经过你的 Worker，不消耗 Worker 请求额度。': '默认仅使用边缘 trace 与官方测速端点；若自行填写 Worker 初筛地址或启用受控 WS，请自行核对 Worker 请求额度。',
        '填自己的地址时注意：若该地址是你的 Worker，每次下载计 1 次 Workers 请求（零 Worker 模式请留空）。下载按稳态吞吐排序，不按单窗口峰值。': '仅影响 mcis 初筛；curl 终测固定用官方 t0/t1/t2/t3。若地址为 Worker，将产生对应请求（零 Worker 默认请留空）。',
    }
    for old, new in corrections.items():
        s = s.replace(old, new)
    # CSV exports must preserve the same provenance as the on-screen table.
    s = once(s, 'IP,类型,机房,速度MB/s,延迟ms,TLSms,首字节ms,评分', 'IP,类型,机房,当前成绩MB/s,延迟ms,TLSms,首字节ms,评分,测速来源,mcis初筛MB/s,终测窗口秒,选择状态')
    s = once(s, "p.score == null ? '' : p.score].join(',');", "p.score == null ? '' : p.score, speedSource(p), mbpsText(p.mcis_mbps), p.steady ? p.steady.seconds : '', resultState(p)].join(',');")
    s = once(s, "E('h3', { 'style': 'font-size:1.4em;font-weight:800;border-left:6px solid #1976d2;padding-left:.5em' }, '运行状态')", "E('h3', { 'class': 'cfip-heading' }, '运行状态')")
    s = once(s, "E('div', { 'style': 'margin-bottom:.8em' }, [", "E('div', { 'class': 'cfip-actions' }, [")
    s = once(s, "return E('div', {}, [panel, mapEl]);", "return E('div', { 'class': 'cfip-page' }, [panel, mapEl]);")
    return s
