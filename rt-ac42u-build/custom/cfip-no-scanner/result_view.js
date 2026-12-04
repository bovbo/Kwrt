function renderSeg(j, redraw) {
	var key = RS.tab, src = (j.seg && j.seg[key]) || [];
	var current = RS.sfilter || 'all';
	var bar = E('div', { 'class': 'cfip-table-tools' }, ['all', 'v4', 'v6', 'dns', 'good', 'watch'].map(function (filter) {
		var label = { all: '全部', v4: 'IPv4', v6: 'IPv6', dns: '历史 DNS 状态', good: '优选池', watch: '考察池' }[filter];
		return chip(label, current === filter, function (ev) { ev.preventDefault(); RS.sfilter = filter; saveRS(); redraw(); });
	}));
	var list = src.filter(function (p) { return current === 'all' || (current === 'v4' ? p.fam !== 'v6' : current === 'v6' ? p.fam === 'v6' : p.state === current); });
	return E('div', {}, [
		E('p', { 'class': 'cfip-note' }, '晚高峰按路由器本地时间 ' + (j.peak || '配置的时段') + ' 统计；当前时段：' + (SEGNAME[j.seg_now] || '未记录') + '。晚高峰、非高峰与全天分开积累；某时段无数据时，需在该时段内运行至少一次。'),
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
		badge('DNS 快照在用', String(all.filter(function (p) { return p.used; }).length) + ' 个'),
		badge('本轮确认 A IP', String((j.wrote || {}).A || 0) + ' 个'),
		badge('本轮确认 AAAA IP', String((j.wrote || {}).AAAA || 0) + ' 个')
	]);
	var guide = E('div', { 'class': 'cfip-note cfip-guide' }, [
		E('p', {}, [E('strong', {}, '域名与运行档案：'), (j.domain || '未记录') + '；' + (j.profile || '未记录') + '。' + (j.speed_skipped ? '纯延迟模式：跳过下载，速度列显示 —。' : '测速模式：mcis 初筛 → 全域名校验 → curl 多连接终测 → 综合评分与网段分散 → 写 DNS。') + ' 扫描范围：' + (j.scope === 'official' ? '仅官方网段' : j.scope === 'all' ? '官方 + 全网段' : '未记录') + '；mcis ' + (j.mcis || '版本未记录') + '；后端 ' + (j.ver || '旧版') + '。']),
		E('p', {}, [E('strong', {}, '速度、延迟与评分怎么看：'), '速度统一为 MB/s，×8 为 Mbps；mcis 初筛、历史缓存与 curl 多连接聚合速度不是同一口径，不能把两列直接作涨跌对比。延迟/TLS/首字节以 ms 计，越低越好。稳定性为历史下载采样指标，不是长时间在线率。综合评分还考虑延迟等指标，速度评分封顶 ' + (j.speed_cap_mbps || 150) + ' Mbps（' + ((j.speed_cap_mbps || 150) / 8).toFixed(2) + ' MB/s），不是按原始速度简单降序。']),
		E('p', {}, [E('strong', {}, '实际窗口与预热：'), '默认 curl 仅对最终候选固定 IP，轮用 t0/t1/t2/t3.speed.cloudflare.com，8 连接、1 秒预热、6 秒目标。预热正文不参与速度评分，但计入流量。达到配置的载荷上限会提前结束，必须看实际窗口；短窗不等于已测满 6 秒。候选先补足名额，剩余预算充足时才对少量高分 IP 追加长窗确认，并非全部入选 IP 都已长窗确认。']),
		E('p', {}, [E('strong', {}, '本轮入选、写入与沿用：'), '终测通过仍需满足机房限制以及 IPv4 /16、IPv6 /32 分散；多域名必须全部通过才有资格入选。本轮入选不等于 DNS 写入成功；DNS 快照还可能包含沿用的旧 IP。A/AAAA 确认 IP 数不是 API 请求数，也不一定代表本次新建的记录数。新 IP 不足且会缩减现有数量时保留旧记录；新增有失败就不删旧记录。沿用不代表本轮健康，写入/回读未确认请看日志。']),
		E('p', {}, [E('strong', {}, '备用池与历史：'), '优选池通常为达到合格线且多次观察通过的备用 IP（一次含至少 3 次完整下载采样也可直接晋级）；考察池为观察次数不足或接近合格线的候选。复测合格可晋级，连续 3 次失败、过期或超出容量会淘汰；下次仍要复测，不能把备用池成绩当成本轮 curl 终测。晚高峰、非高峰、全天是历史均值，旧版与新版测速来源可能混合。']),
		E('p', {}, [E('strong', {}, '额度、并发与进度：'), 'DNS API 请求、下载正文流量、Workers/KV 分开统计，不互相换算。默认零 Worker；自定义 Worker 地址或显式受控 WS 增强需自行核对额度。mcis 扫描并发上限与 curl 终测连接数是两项设置，资源紧张会降低并发。多域名验证按域名批量补缺，日志显示通过数；时间/流量预算不足会停止追加，不用未测 IP 凑数。']),
		E('p', {}, [E('strong', {}, '页面操作：'), '各列表独立折叠与分页，可选每页 5/10/20/50 条；复制/CSV 导出作用于当前筛选的完整列表，不只当前页。每 5 秒静默获取状态、结果和日志，异常才提示。日志暂停仅暂停显示，状态与结果继续同步；日志行数只限制显示，导出仍含完整已读取日志。所有结果是上次运行或最新尝试的快照，不是实时 DNS 查询。修改参数后请保存并应用。'])
	]);
	var dnsBox = foldSection('dns', 'DNS 记录快照 · 含沿用记录', dns.length + ' 个域名', [
		E('p', { 'class': 'cfip-note' }, '本轮入选、成功写入、沿用旧记录是不同状态。⚠ 表示写入或回读未全部成功，不能当作已确认的实时 DNS。'),
		pagedTable('dns', ['域名 / 帐户', 'A · IPv4', 'AAAA · IPv6', '本次处理'], dns, function (d) {
			return [td(esc(d.name) + '\n' + esc(d.acct), 'cfip-mono'), td((d.v4 || []).join('\n'), 'cfip-mono'), td((d.v6 || []).join('\n'), 'cfip-mono'),
				td(E('span', { 'class': 'cfip-chip cfip-chip-' + (d.ok === false ? 'fail' : d.kept ? 'stale' : 'pass') }, d.ok === false ? '⚠ 未全部确认 · 查看日志' : d.kept ? '沿用旧记录' : d.skipped ? 'IP 未变 · 未调用写入 API' : (d.k4 || d.k6) ? '部分协议沿用' : '记录的写入结果正常'))];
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
			td([E('span', { 'class': 'cfip-chip' }, speedSource(p)), E('br'), E('span', { 'class': 'cfip-chip cfip-chip-' + (p.confirm_failed ? 'fail' : p.selected ? 'pass' : 'stale') }, ((mode === 'good' || mode === 'watch') ? '备用历史成绩 · 下次需复测' : resultState(p)))])];
	}, redraw, 5);
	var tabs = tabBar(j, redraw);
	var poolTip = E('p', { 'class': 'cfip-note' }, mode === 'good' ? '优选池：多次观察合格的备用 IP；下次优选轮流复测，候选不足时优先补位，当前成绩不代表本轮终测。' : mode === 'watch' ? '考察池：观察次数不足或接近合格线的候选；复测合格可晋级，连续 3 次失败、过期或超容量会淘汰。' : '本轮结果显示初筛与终测两种速度；请结合实际窗口、入选状态及 DNS 快照判断。');
	var resultBox = foldSection('results', 'IP 结果 · 初筛与终测分开显示', list.length + ' 条',
		RS.tab !== 'run' ? [tabs, renderSeg(j, redraw)] : [tabs, filters, poolTip, resultTable, exportBar(list)], true);
	var networkBox = foldSection('network', '网络档案与网段记忆', memory.length + ' 个记忆网段', [
		E('p', { 'class': 'cfip-note' }, '网络样本按运营商/地区/接入档案学习，半衰期 ' + (np.half_life_days || 7) + ' 天；学习网段 ' + (np.count || prefixes.length) + ' 个。历史学习只用于加权采样；精确 IP 健康与随机网段命中率分开，连续零命中的网段冷却并轮换探索。'),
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
		E('p', { 'class': 'cfip-note' }, '额度账本分三类，互不混算：① DNS API 以请求次数及 5 分钟窗口计；② 下载按正文 MB 计；③ Workers/KV 为独立服务额度。以下是本次结果快照，不是账户全局实时用量。'),
		E('p', { 'class': 'cfip-note' }, '下载正文含 IPv4/IPv6、复测、备用池、预热、终测、重点确认及失败请求；共用配置的总量上限，未用完额度可顺延。不等于速度，不含 TCP/TLS 头部开销。默认最终测速使用官方测速端点，不把下载 MB 当作 Workers 请求数。'),
		E('div', { 'class': 'cfip-summary' }, [badge('下载正文 / 上限', String(dl.mb == null ? '—' : dl.mb) + ' / ' + String(dl.cap || '—') + ' MB'), badge('DNS API 请求', String(api.run || 0) + ' 次'), badge('自定义初筛地址', q.custom ? '已配置 · 若为 Worker 请自行核对额度' : '未配置'), badge('默认最终测速', 'Cloudflare 测速服务')]),
		E('p', { 'class': 'cfip-note' }, 'DNS API：本次 ' + (api.run || 0) + ' 次；5 分钟窗口快照 ' + (api.win || 0) + ' / ' + (api.limit || '未记录') + ' 次；' + (api.cool ? '冷却剩余快照 ' + api.cool + ' 秒。' : '未记录冷却。') + '所有 Token 共用本插件请求保护；若其他程序也访问 API，需合并考虑。'),
		E('p', { 'class': 'cfip-note' }, '测速正文：IPv4 ' + (dl.v4 == null ? '未记录' : dl.v4) + ' MB；IPv6 ' + (dl.v6 == null ? '未记录' : dl.v6) + ' MB；下载请求 ' + (dl.req || 0) + ' 次。' + (dl.blocked ? '端点出现 403/429，已触发测速保护；请看日志。' : '未记录端点熔断。')),
		E('p', { 'class': 'cfip-note' }, 'Workers / KV：默认零 Worker 路径不调用；若填了自定义地址，它未必是 Worker，但如确为 Worker 会产生对应请求。受控 WS 增强也需单独核对；额度以你的账户套餐和服务面板为准，不按 DNS API 或下载流量推算。'),
		E('p', {}, (j.stages || []).map(function (stage) { return stage.name + '：' + fmtSec(stage.sec); }).join('　'))
	], false);
	return E('div', { 'class': 'cfip-results-v2' }, [summary, guide, resultBox, dnsBox, networkBox, historyBox, quota]);
}
