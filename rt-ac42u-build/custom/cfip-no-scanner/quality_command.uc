/* Fixed HTTPS HEAD targets only. No user URL, token, --resolve, fwmark,
 * Worker, DNS API or speed download. Uses the router's CURRENT routing rules;
 * --noproxy only ignores explicit curl proxy env, not transparent proxies. */
const QUALITYF = TMP + '/quality.json';
const QUALITY_SITES = [
	{ id: 'baidu', name: '百度', icon: '百', group: '国内站点', url: 'https://www.baidu.com/' },
	{ id: 'qq', name: '腾讯', icon: '腾', group: '国内站点', url: 'https://www.qq.com/' },
	{ id: 'taobao', name: '淘宝', icon: '淘', group: '国内站点', url: 'https://www.taobao.com/' },
	{ id: 'jd', name: '京东', icon: '京', group: '国内站点', url: 'https://www.jd.com/' },
	{ id: 'youtube', name: 'YouTube', icon: 'YT', group: '海外站点', url: 'https://www.youtube.com/' },
	{ id: 'github', name: 'GitHub', icon: 'GH', group: '海外站点', url: 'https://github.com/' },
	{ id: 'cloudflare', name: 'Cloudflare', icon: 'CF', group: '海外站点', url: 'https://www.cloudflare.com/' },
	{ id: 'google', name: 'Google', icon: 'G', group: '海外站点', url: 'https://www.google.com/' }
];
function quality_read() {
	try { let j = json(readfile(QUALITYF) || '{}'); return type(j) == 'object' ? j : {}; } catch (e) { return {}; }
}
function quality_write(j) {
	j.updated = time();
	if (writefile(QUALITYF + '.new', sprintf('%J', j))) rename(QUALITYF + '.new', QUALITYF);
}
function quality_sample(site) {
	let out = TMP + '/quality-curl.txt'; unlink(out);
	let command = 'exec curl -q --silent --noproxy ' + sq('*') + ' --proto ' + sq('=https') +
		' --head --output /dev/null --connect-timeout 1 --max-time 2 --retry 0 --write-out ' +
		sq('%{http_code} %{time_starttransfer} %{time_total}') + ' ' + sq(site.url) + ' >' + sq(out) + ' 2>/dev/null';
	let rc = system(command, 3000), text = trim(readfile(out) || ''); unlink(out);
	let m = match(text, /^([0-9]{3}) ([0-9.]+) ([0-9.]+)$/);
	let status = m ? int(m[1]) : 0, first = m ? fnum(m[2], -1) : -1;
	let state = rc == 0 && status >= 200 && status < 400 && first >= 0 ? 'pass' :
		(rc == 28 || rc == -9 || rc == 124 ? 'timeout' : (rc == 0 && status > 0 ? 'http' : 'failed'));
	return { id: site.id, name: site.name, icon: site.icon, group: site.group, state: state, status: status,
		ms: state == 'pass' ? first * 1000 : null, checked: time(), rc: rc,
		reason: state == 'pass' ? (status >= 300 ? 'HTTPS HEAD 重定向响应，未跟随跳转' : 'HTTPS HEAD 首字节，含 DNS/TCP/TLS') :
			state == 'http' ? '站点返回 HTTP ' + status + '，可能限制 HEAD 或触发风控，不等于网络断开' :
			state == 'timeout' ? '2 秒内未取得完整响应' : '连接 / DNS / TLS 或工具失败；curl 退出码 ' + rc };
}
function cmd_qualityrun() {
	if (pidalive(readpid())) { print('优选正在运行，跳过附加网络质量检测\n'); return 0; }
	let previous = quality_read(), now = time();
	if (previous.started && now - previous.started < 60) { print('网络质量检测每 60 秒至多一批\n'); return 0; }
	let load = sysload(200), C = loadcfg();
	if (mem_tight(load, min2(85, bnum(C.load_limit, 50, 99, 93))) || load.cpu > 90) {
		previous.notice = '资源紧张，暂停附加检测；原检测时间保持不变'; quality_write(previous); return 0;
	}
	let cursor = int(previous.cursor || 0) % 4, selected = {};
	/* Two domestic and two overseas per batch, one request at a time. */
	for (let i = 0; i < 2; i++) { selected[QUALITY_SITES[(cursor + i) % 4].id] = true; selected[QUALITY_SITES[4 + (cursor + i) % 4].id] = true; }
	let j = { running: true, started: now, cursor: (cursor + 2) % 4, rows: previous.rows || [], mode: 'router-policy', notice: '', version: VERSION };
	quality_write(j);
	try {
		for (let site in QUALITY_SITES) if (selected[site.id]) {
			let sample = quality_sample(site);
			j.rows = filter(j.rows, (r) => r.id != site.id); push(j.rows, sample); quality_write(j);
		}
	} catch (e) { j.notice = '检测异常，未完成项目保留原检测时间'; }
	j.running = false; j.finished = time(); quality_write(j);
	print('本批网络质量检测完成；未修改路由、代理、优选参数或 DNS\n'); return 0;
}
function cmd_quality() {
	let j = quality_read(), pid = trim(readfile(TMP + '/engine.lock/pid') || '');
	if (j.running && !pidalive(pid)) { j.running = false; j.notice = '上一批检测已中断，未完成项目不视为成功'; }
	print(sprintf('%J', j) + '\n'); return 0;
}
function cmd_qualitybg() {
	mkdirs();
	if (pidalive(readpid())) { print('正在优选，网络质量检测稍后再试\n'); return 0; }
	system(sq(SELF) + ' qualityrun >/dev/null 2>&1 &');
	print('已请求一批轻量网络质量检测；限频或资源紧张时会跳过\n'); return 0;
}
