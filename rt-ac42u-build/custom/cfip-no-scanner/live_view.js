		/* Polling reads RAM only. Active checks require explicit opt-in and run
		 * no faster than once per 30 seconds while this page remains visible. */
		var liveData = {}, liveSignature = '', liveAuto = false, liveRequestAt = 0;
		var liveContent = E('div', {}, '尚无本次开机的检测样本。优选产生的 mcis 结果将在此更新。');
		var liveNotice = E('div', { 'class': 'cfip-note', 'role': 'status' }, '');
		var liveToggle = E('input', { type: 'checkbox', 'change': function () {
			liveAuto = liveToggle.checked;
			if (liveAuto) requestLatency();
		} });
		var requestLatency = function () {
			if (Date.now() - liveRequestAt < 30000) {
				liveNotice.textContent = '已请求检测，30 秒内不重复启动；请看每个 IP 的检测时间。'; return;
			}
			liveRequestAt = Date.now();
			return requestWithTimeout(fs.exec('/usr/bin/cfip', ['latencybg']), 12000).then(function (r) {
				var text = (r && r.stdout || '已请求轮测，请等待最近检测时间更新。').trim();
				if (liveNotice.textContent !== text) liveNotice.textContent = text;
			}, function () { liveNotice.textContent = '轮测请求失败；旧样本保留，不代表当前在线。'; });
		};
		var paintLive = function (data, force) {
			if (!data || typeof data !== 'object' || Array.isArray(data)) throw Error('检测数据格式异常');
			liveData = data;
			var rows = Array.isArray(data.rows) ? data.rows : [];
			var now = Date.now() / 1000;
			var sig = JSON.stringify(data) + '|' + rows.map(function (r) { return now - Number(r.checked || 0) > 90 ? 'old' : 'recent'; }).join(',');
			if (!force && sig === liveSignature) return;
			liveSignature = sig;
			var timeText = function (ts) { return ts ? new Date(Number(ts) * 1000).toLocaleString() : '—'; };
			var metric = function (name, value) { return E('div', { 'class': 'cfip-metric' }, [E('small', {}, name), E('strong', {}, String(value))]); };
			var pass = rows.filter(function (r) { return r.state === 'pass'; }).length;
			var nodes = [
				E('div', { 'class': 'cfip-status' }, data.started ? (data.running ? '● 检测进行中 · ' : '○ 最近一轮 · ') + (data.stage || '') : '○ 等待真实检测'),
				E('p', { 'class': 'cfip-note' }, '样本模式：' + (data.mode === 'monitor' ? '在用 / 入选 IP 低频轮测' : '优选阶段观测') + '；探测域名：' + (data.host || '—') + '；最近写入：' + timeText(data.updated)),
				E('div', { 'class': 'cfip-summary' }, [metric('mcis 返回记录次数', data.reported || 0), metric('mcis 通过次数', data.passed || 0), metric('mcis 下载成功次数', data.download_ok || 0), metric('IPv4 90秒内通过 / 已记录 IP', rows.filter(function (r) { return r.fam === 'v4' && r.state === 'pass' && now - Number(r.checked || 0) <= 90; }).length + ' / ' + rows.filter(function (r) { return r.fam === 'v4'; }).length), metric('IPv6 90秒内通过 / 已记录 IP', rows.filter(function (r) { return r.fam === 'v6' && r.state === 'pass' && now - Number(r.checked || 0) <= 90; }).length + ' / ' + rows.filter(function (r) { return r.fam === 'v6'; }).length)])
			];
			if (data.notice) nodes.push(E('p', { 'class': 'cfip-note' }, '最近轮测提示（' + timeText(data.notice_time) + '）：' + data.notice));
			nodes.push(pagedTable('live-latency', ['IP / 协议', '探测域名', '实测机房', '最近状态', '综合延迟 ms', 'TCP / TLS ms', '检测时间', '说明'], rows, function (r) {
				var old = now - Number(r.checked || 0) > 90;
				var state = { pass: '本次域名检测通过', timeout: '超时', failed: '未通过', unknown: '未返回 / 未知' }[r.state] || '未知';
				var ms = function (n) { return n == null || !isFinite(Number(n)) || Number(n) < 0 ? '—' : Number(n).toFixed(1); };
				return [td(r.ip + ' · ' + (r.fam === 'v6' ? 'IPv6' : 'IPv4')), td(r.host || data.host), td(r.colo ? coloName(r.colo) + ' (' + r.colo + ')' : '未知'),
					td(E('span', { 'class': 'cfip-live-state ' + (old ? 'stale' : r.state === 'pass' ? 'pass' : 'fail') }, (old ? '历史样本 · ' : '最近样本 · ') + state)),
					td(ms(r.ms)), td(ms(r.tcp_ms) + ' / ' + ms(r.tls_ms)), td(timeText(r.checked)), td(r.reason || r.stage || '—')];
			}, function () { paintLive(liveData, true); }, 10));
			liveContent.replaceChildren.apply(liveContent, nodes);
		};
		var liveBox = E('section', { 'class': 'cfip-live' }, [
			E('h3', { 'class': 'cfip-heading' }, '实时观测 · IP 存活与延迟'),
			E('p', { 'class': 'cfip-note' }, '每 5 秒静默读取最近真实样本，不是每 5 秒重新扫描。优选时按 mcis 阶段完成后更新；空闲轮测每批最多 8 个 IP、并发 2、最多 12 秒且不下载，不写 DNS，默认零 Worker，不发 WS；自定义 Worker 探测域名需自行核对请求额度。全部 IP 的轮测周期随数量增加。'),
			E('p', { 'class': 'cfip-note' }, '综合延迟取 mcis score_ms，并非 ICMP ping。每行仅代表该次所列域名的 mcis 检测，通过不代表所有节点域名、下载或 DNS 入选均通过。返回记录可能是子集且含复测次数，不能当作总扫描 IP 数；仅保留最近 120 个 IP。90 秒前的样本标为历史，不推断当前在线；未返回不等于确认离线。'),
			E('div', { 'class': 'cfip-actions' }, [uiButton('立即轮测在用 IP', requestLatency), E('label', {}, [liveToggle, ' 页面可见时每 30 秒尝试轮测（默认关闭）'])]),
			liveNotice, liveContent
		]);
