function renderSeg(j, redraw) {
	var key = RS.tab, src = (j.seg && j.seg[key]) || [];
	var current = RS.sfilter || 'all';
	var bar = E('div', { 'class': 'cfip-table-tools' }, ['all', 'v4', 'v6', 'dns', 'good', 'watch'].map(function (filter) {
		var label = { all: '全部', v4: 'IPv4', v6: 'IPv6', dns: '历史 DNS 状态', good: '优选池', watch: '考察池' }[filter];
		return chip(label, current === filter, function (ev) { ev.preventDefault(); RS.sfilter = filter; saveRS(); redraw(); });
	}));
	var list = src.filter(function (p) { return current === 'all' || (current === 'v4' ? p.fam !== 'v6' : current === 'v6' ? p.fam === 'v6' : p.state === current); });
	return E('div', {}, [
		E('p', { 'class': 'cfip-note' }, '历史滚动均值，不是本轮终测。旧版 mcis 与新版 curl 成绩可能混合，不宜直接比较；以「本轮结果」的测速来源和 DNS 快照为准。'),
		bar,
		pagedTable('segment-' + key + '-' + current, ['IP / 地址族', '历史均速 MB/s', '延迟 ms', '评分', '样本', '最近', '历史状态'], list, function (p) {
			return [td(p.ip + (p.fam === 'v6' ? '\nIPv6' : '\nIPv4'), 'cfip-mono'), td(p.speed_skipped ? '—' : mbpsText(p.mbps)), td(p.ms), td(p.score), td(p.n), td(ago(p.last)), td(STATE[p.state] || '历史记录')];
		}, redraw, 5), exportBar(list)
	]);
}
function renderResult(txt, redraw) {
	var j; try { j = JSON.parse(txt); } catch (e) { return E('p', { 'class': 'cfip-note' }, '尚无完整运行结果。优选期间请查看下方实时日志；运行结束后结果会自动更新。'); }
	if (!j || typeof j !== 'object') return E('p', {}, '暂无可显示的结果');
	var all = Array.isArray(j.pool) ? j.pool : [], dns = Array.isArray(j.dns) ? j.dns : [];
	if (Number(j.speed_schema || 0) < 2) all = all.map(function (p) {
		var copy = Object.assign({}, p); copy.used = dns.some(function (d) { return (d.v4 || []).concat(d.v6 || []).indexOf(p.ip) >= 0; }); return copy;
	});
	var backup = Array.isArray(j.backup) ? j.backup : [];
	var np = j.network_profile || {}, prefixes = Array.isArray(np.prefixes) ? np.prefixes : [], memory = Array.isArray(np.netmem) ? np.netmem : [];
	var history = Array.isArray(j.run_history) ? j.run_history.slice().reverse() : [];
	var hasSelection = Number(j.speed_schema) >= 2 || all.some(function (p) { return typeof p.selected === 'boolean'; });
	var badge = function (title, value) { return E('div', { 'class': 'cfip-metric' }, [E('small', {}, title), E('strong', {}, value)]); };
	var summary = E('div', { 'class': 'cfip-summary' }, [
		badge('上次完成 / 尝试', esc(j.time || '未知')), badge('耗时', fmtSec(j.sec)),
		badge('运行结果', j.latest_attempt ? '最新尝试 · DNS 未全部确认' : j.ok ? '完成' : '未全部成功 · 看日志'),
		badge('本轮入选', hasSelection ? String(all.filter(function (p) { return p.selected; }).length) + ' 个' : '旧版未区分'),
		badge('DNS 快照在用', String(all.filter(function (p) { return p.used; }).length) + ' 个')
	]);
	var guide = E('div', { 'class': 'cfip-note' }, [
		E('strong', {}, '先初筛，再终测，最后写 DNS。'),
		' mcis 初筛速度与 curl 多连接聚合速度不是同一口径；终测通过也不等于必定入选，还要按综合评分、机房与网段分散选取。',
		E('br'), '速度单位统一为 MB/s（×8 为 Mbps）。达到配置的流量上限时，终测会提前结束；明显短于目标时标为短窗；优先补足名额，有剩余预算才对少量高分候选追加长窗确认。',
		E('br'), '综合评分不等于速度降序；速度评分封顶 ' + (j.speed_cap_mbps || 150) + ' Mbps（' + ((j.speed_cap_mbps || 150) / 8).toFixed(2) + ' MB/s），超过后仍会比较延迟等指标。',
		E('br'), E('small', {}, '档案：' + esc(j.profile || '未记录') + '　后端：' + esc(j.ver || '旧版') + '　以下为上次运行快照，不是实时 DNS 查询。')
	]);
	var dnsBox = foldSection('dns', 'DNS 记录快照 · 含沿用记录', dns.length + ' 个域名', [
		E('p', { 'class': 'cfip-note' }, '本轮入选、成功写入、沿用旧记录是不同状态。⚠ 表示写入或回读未全部成功，不能当作已确认的实时 DNS。'),
		pagedTable('dns', ['域名 / 帐户', 'A · IPv4', 'AAAA · IPv6', '本次处理'], dns, function (d) {
			return [td(esc(d.name) + '\n' + esc(d.acct), 'cfip-mono'), td((d.v4 || []).join('\n'), 'cfip-mono'), td((d.v6 || []).join('\n'), 'cfip-mono'),
				td(d.ok === false ? '⚠ 未全部确认 · 查看日志' : d.kept ? '沿用旧记录' : d.skipped ? 'IP 未变 · 未调用写入 API' : (d.k4 || d.k6) ? '部分协议沿用' : '记录的写入结果正常')];
		}, redraw, 5)
	], false);
	var mode = RS.filter || 'used';
	var list = mode === 'good' || mode === 'watch' ? backup.filter(function (p) { return p.state === mode; }) : all.filter(function (p) {
		return mode === 'used' ? p.used : mode === 'selected' ? p.selected : mode === 'steady' ? p.speed_source === 'curl-steady' : mode === 'v4' ? p.fam !== 'v6' : mode === 'v6' ? p.fam === 'v6' : true;
	});
	var filterNames = { used: 'DNS 快照在用', selected: '本轮入选', steady: '终测通过', all: '全部候选', v4: 'IPv4', v6: 'IPv6', good: '优选池', watch: '考察池' };
	var filters = E('div', { 'class': 'cfip-table-tools' }, Object.keys(filterNames).map(function (k) {
		return chip(filterNames[k], mode === k, function (ev) { ev.preventDefault(); RS.filter = k; saveRS(); redraw(); });
	}));
	var resultTable = pagedTable('results-' + mode, ['IP / 机房', 'mcis 初筛 / 缓存 MB/s', 'curl 终测 MB/s', '终测样本', '延迟 ms / 评分', '来源 / 选择状态'], list, function (p) {
		var steady = p.steady, final = p.speed_source === 'curl-steady';
		var sample = steady ? Number(steady.seconds).toFixed(2) + ' 秒 · ' + steady.connections + '/' + steady.requested + ' 连接' + ((steady.short_window || steady.seconds < 3) ? '\n短窗 · 流量封顶或提前结束' : '') : '未记录终测窗口';
		if (steady && steady.confirmed) sample += '\n重点长窗已确认';
		if (p.confirm_failed) sample += '\n重点确认失败 · 不入选';
		return [td(esc(p.ip) + '\n' + coloName(p.colo), 'cfip-mono'), td(p.speed_skipped ? '—' : (p.initial_cached ? mbpsText(p.initial_mbps) + '\n历史缓存 · 非本轮初筛' : p.cached ? mbpsText(p.mbps) + '\n历史缓存 · 非本轮初筛' : mbpsText(p.mcis_mbps == null ? (final ? null : p.mbps) : p.mcis_mbps))),
			td(final ? mbpsText(p.mbps) : '—', final ? 'cfip-final-speed' : ''), td(sample), td(esc(p.ms) + ' ms / ' + esc(p.score)),
			td(speedSource(p) + '\n' + ((mode === 'good' || mode === 'watch') ? '备用历史成绩 · 下次需复测' : resultState(p)))];
	}, redraw, 5);
	var tabs = tabBar(j, redraw);
	var resultBox = foldSection('results', 'IP 结果 · 初筛与终测分开显示', list.length + ' 条',
		RS.tab !== 'run' ? [tabs, renderSeg(j, redraw)] : [tabs, filters, resultTable, exportBar(list)], true);
	var networkBox = foldSection('network', '网络档案与网段记忆', memory.length + ' 个记忆网段', [
		E('p', { 'class': 'cfip-note' }, '记忆只影响下次采样顺序，不直接授予 IP 入选资格。零 Worker 模式不把 WS/PONG 计为已验证；没有采集的统计显示为未记录。'),
		pagedTable('scan-yield', ['随机采样网段', '命中 / 采样', '连续零命中', '下次采样'], np.scan_yield || [], function (p) {
			return [td(p.prefix, 'cfip-mono'), td(p.passed + ' / ' + p.sampled), td(p.misses || 0), td(p.cooldown > Date.now() / 1000 ? '冷却中 · 轮换探索' : '按命中率排序')];
		}, redraw, 5),
		pagedTable('memory', ['记忆网段', '地址族', '延迟 ms', '最后达标'], memory, function (p) { return [td(p.prefix, 'cfip-mono'), td(p.fam === 'v6' ? 'IPv6' : 'IPv4'), td(p.ms), td(ago(p.last))]; }, redraw, 5),
		pagedTable('network', ['采样网段', '总体样本', 'TCP 样本', 'TLS 样本', '最近'], prefixes, function (p) { return [td(p.prefix, 'cfip-mono'), td(p.overall_n ? p.overall_ok + '/' + p.overall_n : '未记录'), td(p.tcp_n ? p.tcp_ok + '/' + p.tcp_n : '未记录'), td(p.tls_n ? p.tls_ok + '/' + p.tls_n : '未记录'), td(ago(p.updated))]; }, redraw, 5)
	], false);
	var historyBox = foldSection('history', '运行历史 · 最近 30 次成功记录', history.length + ' 次', pagedTable('history', ['时间', '档案', '用时', 'A / AAAA', '下载 MB'], history, function (p) {
		return [td(p.time), td(p.profile), td(fmtSec(p.sec)), td(String((p.wrote || {}).A || 0) + ' / ' + String((p.wrote || {}).AAAA || 0)), td(p.dl_mb)];
	}, redraw, 5), false);
	var q = j.quota || {}, api = q.api || {}, dl = q.dl || {};
	var quota = foldSection('quota', '流量、请求与阶段用时', (j.dl_mb == null ? '—' : j.dl_mb) + ' MB', [
		E('p', { 'class': 'cfip-note' }, '正文载荷含初筛、预热、终测和失败请求；不等于下载速度，不含 TCP/TLS 头部开销。'),
		E('div', { 'class': 'cfip-summary' }, [badge('下载正文 / 上限', String(dl.mb == null ? '—' : dl.mb) + ' / ' + String(dl.cap || '—') + ' MB'), badge('DNS API 请求', String(api.run || 0) + ' 次'), badge('自定义初筛地址', q.custom ? '已配置 · 若为 Worker 请自行核对额度' : '未配置'), badge('默认最终测速', 'Cloudflare 测速服务')]),
		E('p', {}, (j.stages || []).map(function (stage) { return stage.name + '：' + fmtSec(stage.sec); }).join('　'))
	], false);
	return E('div', { 'class': 'cfip-results-v2' }, [summary, guide, resultBox, dnsBox, networkBox, historyBox, quota]);
}
