/* Public connectivity checks: no account credentials, custom Worker or KV.
 * 204 providers are tested individually; never relabel one provider as another.
 * Explicit HomeProxy transport may itself be a Worker proxy: not quota-exempt. */
const NETQ = TMP + '/netq.json';
const NETQ_PID = TMP + '/netq.pid';
const NETQ_CN = [['baidu', '百度', 'https://www.baidu.com/', 200], ['tencent', '腾讯', 'https://www.qq.com/', 200],
	['taobao', '淘宝', 'https://www.taobao.com/', 200], ['jd', '京东', 'https://www.jd.com/', 200]];
const NETQ_FG = [['youtube', 'YouTube 204', 'https://www.youtube.com/generate_204', 204],
	['googlevideo', 'Googlevideo 204', 'https://www.googlevideo.com/generate_204', 204],
	['cloudflare', 'Cloudflare 204', 'https://cp.cloudflare.com/generate_204', 204],
	['google', 'Gstatic 204', 'https://www.gstatic.com/generate_204', 204]];
function netq_median(a) {
	if (!length(a)) return null;
	let s = sort(a, (x, y) => x - y), n = length(s);
	return n % 2 ? s[(n - 1) / 2] : int((s[n / 2 - 1] + s[n / 2]) / 2);
}
function netq_rows(dir, list, via) {
	let out = [];
	for (let t in list) {
		let ms = [], n = 0, ok = 0, lastcode = 0, lastrc = -1, body = 0;
		for (let ln in split(readfile(dir + '/' + t[0]) || '', '\n')) {
			let m = match(trim(ln), /^(-?[0-9]+) ([0-9]{3}) ([0-9.]+) ([0-9.]+)$/);
			if (!m) continue;
			n++; lastrc = int(m[1]); lastcode = int(m[2]); body = fnum(m[4], -1);
			let duration = fnum(m[3], -1);
			if (lastrc == 0 && lastcode == t[3] && duration >= 0 && (t[3] != 204 || body == 0)) {
				ok++; push(ms, int(duration * 1000 + 0.5));
			}
		}
		let state = ok > 0 ? 'pass' : !n ? 'unknown' : lastrc == 28 ? 'timeout' : lastrc == 0 ? 'http' : 'failed';
		push(out, { id: t[0], name: t[1], url: t[2], expected: t[3], via: via, n: n, ok: ok,
			loss: n ? int((n - ok) * 100 / n) : null, ms: netq_median(ms), state: state, status: lastcode, rc: lastrc,
			checked: n ? time() : null, reason: state == 'pass' ? (t[3] == 204 ? 'GET 204 无正文；完整请求耗时，含 DNS/TCP/TLS' : '国内站点 GET 200；完整请求耗时，非 204 探针') :
				state == 'http' ? '实际 HTTP ' + lastcode + '，预期 ' + t[3] + (t[3] == 204 && body != 0 ? ' 且应无正文' : '') :
				state == 'timeout' ? '请求超过 2 秒' : state == 'unknown' ? '未取得完整样本，不判定在线或离线' : 'curl 失败，退出码 ' + lastrc });
	}
	return out;
}
function netq_trace(txt) {
	let o = {};
	for (let ln in split(txt || '', '\n')) { let kv = split(trim(ln), '='); if (length(kv) == 2 && match(kv[0], /^(ip|loc|colo)$/)) o[kv[0]] = trim(kv[1]); }
	return o;
}
function cmd_netqrun() {
	mkdirs();
	if (pidalive(readpid())) { print('优选正在运行，暂停附加网络检测\n'); return 0; }
	let last = stat(NETQ);
	if (last && time() - last.mtime < 60) { print('60 秒内不重复检测\n'); return 0; }
	let C = loadcfg(), load = sysload(200);
	if (mem_tight(load, min2(85, bnum(C.load_limit, 50, 99, 93))) || load.cpu > 90) { print('资源紧张，跳过附加检测\n'); return 0; }
	writefile(NETQ_PID, readlink('/proc/self'));
	let dir = TMP + '/netq.d';
	/* Never parse a prior interrupted batch as a new sample. */
	for (let list in [NETQ_CN,NETQ_FG]) for (let t in list) unlink(dir + '/' + t[0]);
	for (let f in ['d4','d6','p4']) unlink(dir + '/' + f);
	let mp = trim(sh(UCI + ' -q get homeproxy.infra.mixed_port'));
	if (!match(mp, /^[0-9]+$/) || int(mp) < 1 || int(mp) > 65535) mp = '5330';
	let px = 'http://127.0.0.1:' + mp, via_proxy = ARGV[1] == 'proxy';
	/* All URLs and identifiers are fixed constants. Explicit --noproxy ''
	 * prevents NO_PROXY from bypassing an explicitly requested proxy. */
	let script = [
		'D=' + sq(dir), 'mkdir -p "$D"', 'PIDS=""',
		'trap \'[ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :\' EXIT INT TERM',
		'probe() { id=$1; url=$2; px=$3; i=0; : > "$D/$id"',
		' while [ $i -lt 2 ]; do',
		'  if [ -n "$px" ]; then set -- --proxy "$px" --noproxy ""; else set -- --noproxy "*"; fi',
		'  r=$(curl -q --silent --proto "=https" --request GET --output /dev/null --max-filesize 1048576 --connect-timeout 1 --max-time 2 --retry 0 "$@" --write-out \'%{http_code} %{time_total} %{size_download}\' "$url" 2>/dev/null); rc=$?',
		'  printf "%s %s\\n" "$rc" "$r" >> "$D/$id"; i=$((i+1)); done; }',
		'exitq() { id=$1; shift; curl -q --silent --proto "=https" --max-filesize 16384 --connect-timeout 1 --max-time 3 --retry 0 "$@" > "$D/$id" 2>/dev/null; }'
	];
	/* 4 concurrent sites, two rounds each; at most ~8s + 3s exit lookups. */
	for (let list in [NETQ_CN, NETQ_FG]) {
		for (let t in list) push(script, 'probe ' + sq(t[0]) + ' ' + sq(t[2]) + ' ' + sq(list == NETQ_CN || !via_proxy ? '' : px) + ' & PIDS="$PIDS $!"');
		push(script, 'wait; PIDS=""');
	}
	push(script, 'exitq d4 --noproxy "*" -4 https://myip.ipip.net/ & PIDS="$PIDS $!"',
		'exitq d6 --noproxy "*" -6 https://6.ipw.cn/ & PIDS="$PIDS $!"',
		via_proxy ? 'exitq p4 --proxy ' + sq(px) + ' --noproxy "" https://www.cloudflare.com/cdn-cgi/trace & PIDS="$PIDS $!"' : ': > "$D/p4"', 'wait; PIDS=""');
	let sf = TMP + '/netq.sh'; writefile(sf, join('\n', script) + '\n');
	let rc = system('exec sh ' + sq(sf) + ' >/dev/null 2>&1', 16000);
	let cn = netq_rows(dir, NETQ_CN, 'system'), fg = netq_rows(dir, NETQ_FG, via_proxy ? 'proxy' : 'system');
	let d4 = trim(readfile(dir + '/d4') || ''), d6 = trim(readfile(dir + '/d6') || ''), p4 = netq_trace(readfile(dir + '/p4'));
	let m4 = match(d4, /([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/);
	let loc4 = index(d4,'来自于') >= 0 ? trim(replace(split(d4,'\n')[0], /^.*来自于[：: ]*/, '')) : '';
	let ex = { direct4: m4 ? {ip: m4[1],loc:loc4} : null,
		direct6: d6 && match(d6, /^[0-9a-fA-F:]+$/) && index(d6, ':') >= 0 ? {ip:d6} : null,
		proxy: p4.ip ? {ip:p4.ip,loc:p4.loc || '',colo:p4.colo || ''} : null };
	writefile(NETQ + '.tmp', sprintf('%J', { schema: 2, via_proxy: via_proxy, ts: time(), ver: VERSION, proxy_port: int(mp),
		proxy_ok: !!length(filter(fg, (r) => r.ok > 0)), direct: cn, proxy: fg, exit: ex, busy: false, rc: rc }));
	rename(NETQ + '.tmp', NETQ);
	for (let list in [NETQ_CN,NETQ_FG]) for (let t in list) unlink(dir + '/' + t[0]);
	for (let f in ['d4','d6','p4']) unlink(dir + '/' + f);
	unlink(sf); unlink(NETQ_PID); system('rmdir ' + sq(dir) + ' 2>/dev/null'); return rc;
}
function cmd_netqbg() {
	mkdirs();
	if (pidalive(readpid())) { print('优选运行中，稍后再检测\n'); return 0; }
	system(sq(SELF) + ' netqrun ' + (ARGV[1] == 'proxy' ? 'proxy' : 'system') + ' >/dev/null 2>&1 &'); print('已请求公共端点检测（60 秒限频）\n'); return 0;
}
function cmd_netq() {
	let j = {};
	try { j = json(readfile(NETQ) || '{}'); } catch (e) {}
	if (type(j) != 'object' || j.schema != 2) j = {};
	let pid = trim(readfile(NETQ_PID) || ''), st = stat(NETQ_PID);
	j.running = !!(pid && pidalive(pid) && st && time() - st.mtime < 30);
	j.now = time(); print(sprintf('%J', j) + '\n'); return 0;
}
