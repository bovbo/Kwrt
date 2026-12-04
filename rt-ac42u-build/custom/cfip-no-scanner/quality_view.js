		var qualityData = {}, qualitySignature = '', qualityRequested = 0;
		var qualityAuto = E('input', { type: 'checkbox', checked: '' });
		var qualityMessage = E('span', { 'class': 'cfip-quality-note', role: 'status' }, '');
		var qualityCards = E('div', { 'class': 'cfip-quality-cards' });
		var qualityTime = E('span', { 'class': 'cfip-count' }, '尚未检测');
		var requestQuality = function () {
			if (Date.now() - qualityRequested < 60000) return Promise.resolve();
			qualityRequested = Date.now();
			return requestWithTimeout(fs.exec('/usr/bin/cfip', ['qualitybg']), 12000).then(function (r) {
				var message = String(r && r.stdout || '已请求检测').trim();
				if (qualityMessage.textContent !== message) qualityMessage.textContent = message;
			}, function () { qualityMessage.textContent = '请求失败；原检测结果保留，不代表当前状态。'; });
		};
		var paintQuality = function (data) {
			if (!data || typeof data !== 'object' || Array.isArray(data)) throw Error('网络检测格式异常');
			qualityData = data;
			var samples = Array.isArray(data.rows) ? data.rows : [], now = Date.now() / 1000;
			var signature = JSON.stringify(data) + samples.map(function (r) { return now - Number(r.checked || 0) > 180 ? 'old' : 'recent'; }).join(',');
			if (signature === qualitySignature) return;
			qualitySignature = signature;
			var updated = data.updated ? new Date(Number(data.updated) * 1000).toLocaleString() : '尚未检测';
			qualityTime.textContent = (data.running ? '● 正在检测 · ' : '○ 最近更新 · ') + updated;
			var groups = [
				['国内站点', [['baidu', '百度', '百'], ['qq', '腾讯', '腾'], ['taobao', '淘宝', '淘'], ['jd', '京东', '京']]],
				['海外站点', [['youtube', 'YouTube', 'YT'], ['github', 'GitHub', 'GH'], ['cloudflare', 'Cloudflare', 'CF'], ['google', 'Google', 'G']]]
			];
			var nodes = groups.map(function (group) {
				return E('div', { 'class': 'cfip-quality-group' }, [E('h4', { 'class': 'cfip-subheading' }, group[0] + ' · 路由器当前策略出口'),
					E('div', { 'class': 'cfip-quality-grid' }, group[1].map(function (site) {
						var r = samples.find(function (x) { return x.id === site[0]; });
						var old = r && now - Number(r.checked || 0) > 180;
						var state = r ? r.state : 'unknown';
						var labels = { pass: '响应正常', timeout: '超时', http: 'HTTP 响应受限', failed: '检测失败', unknown: '未检测' };
						var hasMs = r && state === 'pass' && r.ms != null && isFinite(Number(r.ms)) && Number(r.ms) >= 0;
						var shown = hasMs ? Math.round(Number(r.ms)) + ' ms' : (labels[state] || '未知');
						var cls = old ? 'stale' : state === 'pass' ? (Number(r.ms) > 500 ? 'slow' : 'pass') : state === 'unknown' ? 'stale' : 'fail';
						return E('article', { 'class': 'cfip-quality-card ' + cls, 'data-site': site[0] }, [
							E('span', { 'class': 'cfip-site-icon', 'aria-hidden': 'true' }, site[2]),
							E('div', {}, [E('strong', { 'class': 'cfip-site-name' }, site[1]), E('div', { 'class': 'cfip-latency-value' }, shown),
								E('span', { 'class': 'cfip-chip cfip-chip-' + cls }, (old ? '历史样本 · ' : '') + (labels[state] || '未知')),
								E('small', {}, r && r.checked ? new Date(Number(r.checked) * 1000).toLocaleTimeString() : '等待检测'),
								E('small', { 'class': 'cfip-site-reason' }, r ? r.reason || '' : '尚无真实检测数据')])
						]);
					}))]);
			});
			if (data.notice) nodes.push(E('p', { 'class': 'cfip-note' }, data.notice));
			qualityCards.replaceChildren.apply(qualityCards, nodes);
		};
		paintQuality({});
		var qualityBox = E('section', { 'class': 'cfip-quality' }, [
			E('div', { 'class': 'cfip-quality-header' }, [E('h3', { 'class': 'cfip-heading' }, '网络质量检测 · 常用站点延迟'), qualityTime]),
			E('div', { 'class': 'cfip-actions' }, [uiButton('立即检测网络质量', requestQuality), E('label', {}, [qualityAuto, ' 页面可见时自动检测（每 60 秒尝试一批）']), qualityMessage]),
			qualityCards,
			E('p', { 'class': 'cfip-note' }, '自动检测默认开启，仅本页可见且没有优选/轮测任务时尝试；关闭勾选、切到后台或离开本页即不再发起新检测。每批国内/海外各 2 站、串行执行，8 站约两批轮完；每站请求最多 2 秒（进程上限 3 秒），无重试、不跟随跳转，仅 HTTPS HEAD，不下载测速正文，仍有少量握手及响应头流量。超过 3 分钟标为历史。'),
			E('p', { 'class': 'cfip-note' }, '延迟是路由器发起 HTTPS 请求到首字节的时间，包含 DNS、TCP、TLS，不是 ICMP ping，也不是候选 IP 的 mcis 延迟。使用当前系统路由/透明代理策略；不指定代理、不打优选直连标记，无法确认是否经代理，因此不标“国内直连 / 国外经代理”。HTTP 403/405 等单独显示，不能据此判定网络断开。该检测不参与 IP 排名、不修改 DNS 或 HomeProxy。')
		]);
