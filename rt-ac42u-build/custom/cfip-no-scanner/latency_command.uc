/* Low-cost monitor uses the EXISTING mcis, no download/DNS write/WS/Worker.
 * The shared atomic gate serializes scan/exttest/monitor processes. */
function latency_ip_valid(ip) {
	if (type(ip) != 'string' || length(ip) > 45) return false;
	if (index(ip, ':') >= 0) {
		if (!match(ip, /^[0-9a-fA-F:]+$/)) return false;
		let halves = split(ip, '::'); if (length(halves) > 2) return false;
		let parts = [];
		for (let h in halves) if (h) for (let x in split(h, ':')) {
			if (!match(x, /^[0-9a-fA-F]{1,4}$/)) return false; push(parts, x);
		}
		return length(halves) == 2 ? length(parts) < 8 : length(parts) == 8;
	}
	if (!match(ip, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)) return false;
	for (let p in split(ip, '.')) if (length(p) > 3 || int(p) > 255) return false;
	return true;
}
function latency_targets(C) {
	let ips = [], seen = {}, j = null;
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	/* DNS snapshot first; pool fallback only when no snapshot addresses exist. */
	for (let d in (j && j.dns) || []) for (let fam in ['v4', 'v6']) {
		if ((fam == 'v4' ? C.use_v4 : C.use_v6) != '1') continue;
		for (let ip in d[fam] || []) if (latency_ip_valid(ip) && !seen[ip]) { seen[ip] = true; push(ips, ip); }
	}
	if (!length(ips)) for (let p in (j && j.pool) || []) {
		if (!p.used && !p.selected) continue;
		if ((isv6(p.ip || '') ? C.use_v6 : C.use_v4) != '1') continue;
		if (latency_ip_valid(p.ip) && !seen[p.ip]) { seen[p.ip] = true; push(ips, p.ip); }
	}
	return ips;
}
function latency_notice(message, rc) {
	S.live = live_read(); S.live.notice = message; S.live.notice_time = time();
	/* A skipped request never renews any sample's checked timestamp. */
	live_write(); print(message + '\n'); return rc;
}
function cmd_latencyrun() {
	if (pidalive(readpid())) { return latency_notice('优选正在运行，复用扫描观测，不额外启动探测', 0); }
	let C = loadcfg(), previous = live_read();
	if (previous.mode == 'monitor' && previous.finished && time() - previous.finished < 25) {
		return latency_notice('轮测限频中，请稍后查看', 0);
	}
	if (!match(C.probe_host || C.host || '', /^[A-Za-z0-9.-]+$/)) { return latency_notice('探测域名格式不正确', 1); }
	let ips = latency_targets(C);
	if (!length(ips)) { return latency_notice('暂无已保存的 DNS/入选 IP，请先完成一次优选', 0); }
	let load = sysload(200);
	if (mem_tight(load, min2(85, bnum(C.load_limit, 50, 99, 93))) || load.cpu > 90) {
		return latency_notice('路由器资源紧张，本轮不启动附加检测', 0);
	}
	if (!mcis_info().neo || !match(C.mark || '', /^0x[0-9a-fA-F]+$|^[0-9]+$/) || match(C.mark || '', /^(0x0+|0+)$/)) {
		return latency_notice('需要已有 mcis cfip5 和有效的非零测速标记', 1);
	}
	if (!stat('/usr/bin/cfip-bypass')) { return latency_notice('缺少已有标记放行组件，拒绝可能被代理接管的探测', 1); }
	if (system(sq('/usr/bin/cfip-bypass') + ' ' + sq(C.mark) + ' >/dev/null 2>&1', 2000) != 0) { return latency_notice('标记放行失败，跳过本轮检测', 1); }
	let check = TMP + '/latency-mark.txt';
	let markrc = system('CFIP_MARK=' + sq(C.mark) + ' ' + sq(BIN) + ' -check-mark-socket >' + sq(check) + ' 2>&1', 2000);
	let marktext = readfile(check) || ''; unlink(check);
	if (markrc != 0 || index(marktext, '失败') >= 0 || !length(trim(marktext))) { return latency_notice('SO_MARK 自检未通过，未发送附加探测', 1); }
	let cursor = int(previous.cursor || 0) % length(ips), batch = [];
	for (let i = 0; i < min2(8, length(ips)); i++) push(batch, ips[(cursor + i) % length(ips)]);
	live_init('monitor', C);
	S.live.strict = true;
	S.live.cursor = (cursor + length(batch)) % length(ips); S.live.target_total = length(ips);
	/* Keep old rows WITH THEIR ORIGINAL timestamps, never refresh old latency. */
	S.live.rows = filter(previous.rows || [], (r) => index(ips, r.ip) >= 0);
	let file = TMP + '/latency.cidr', out = TMP + '/latency.csv', err = TMP + '/latency.err';
	writefile(file, join('\n', map(batch, (ip) => ip + (isv6(ip) ? '/128' : '/32'))) + '\n');
	unlink(out);
	let args = ['-cidr-file ' + sq(file), '-concurrency 2', '-budget ' + length(batch), '-rounds 1', '-timeout 2s', '-top 16', '-download-top 0'];
	push(args, '-strict');
	live_stage('在用 / 已入选 IP 低频轮测：' + length(batch) + '/' + length(ips) + '，并发 2，无下载');
	let command = 'CFIP_MARK=' + sq(C.mark) + ' GOMAXPROCS=1 GOGC=50 exec ' + sq(BIN) + ' ' + join(' ', args) +
		' -host ' + sq(C.probe_host || C.host) + ' -out csv -out-file ' + sq(out) + ' >/dev/null 2>' + sq(err);
	let rc = system(command, 12000), rows = filter(readcsv(out), (r) => index(batch, r.ip) >= 0), returned = {};
	for (let r in rows) returned[r.ip] = true;
	live_rows(rows, '在用 IP 轮测', rc, C.probe_host || C.host);
	let missing = [];
	for (let ip in batch) if (!returned[ip]) {
		S.live.rows = filter(S.live.rows, (r) => r.ip != ip);
		push(missing, { ip: ip, fam: isv6(ip) ? 'v6' : 'v4', state: 'unknown', ms: null, checked: time(), host: C.probe_host || C.host,
			reason: 'mcis 未返回该 IP 的样本（可能失败、未完成或被截断）；不推断为存活' });
	}
	for (let r in S.live.rows) push(missing, r);
	S.live.rows = slice(missing, 0, 120);
	unlink(file); unlink(out); unlink(err); live_finish(rc);
	print('轮测已完成；仅核验主探测域名，不授予全域名入选资格，也不修改 DNS\n'); return rc;
}
const ENGINE_LOCK = TMP + '/engine.lock';
function engine_lock_take(kind) {
	for (let attempt = 0; attempt < 18; attempt++) {
		if (mkdir(ENGINE_LOCK)) {
			if (!writefile(ENGINE_LOCK + '/pid', readlink('/proc/self'))) { system('rmdir ' + sq(ENGINE_LOCK)); return false; }
			writefile(ENGINE_LOCK + '/kind', kind); return true;
		}
		let pid = trim(readfile(ENGINE_LOCK + '/pid') || ''), st = stat(ENGINE_LOCK);
		if ((match(pid, /^[0-9]+$/) && !pidalive(pid)) || (!pid && st && time() - st.mtime > 60)) {
			unlink(ENGINE_LOCK + '/pid'); unlink(ENGINE_LOCK + '/kind'); system('rmdir ' + sq(ENGINE_LOCK)); continue;
		}
		/* A scheduled scan waits briefly for the bounded 12s monitor. Monitors
		 * never wait for a running scan and never kill another mcis process. */
		if (kind == 'latencyrun' || kind == 'qualityrun' || index(['latencyrun', 'qualityrun'], trim(readfile(ENGINE_LOCK + '/kind') || '')) < 0) return false;
		sleep(1000);
	}
	return false;
}
function engine_dispatch(kind) {
	mkdirs();
	if (!engine_lock_take(kind)) { print('扫描引擎正在使用，当前任务不重复启动\n'); return 1; }
	let rc = 1;
	try {
		if (kind != 'latencyrun' && kind != 'qualityrun') live_init(kind, loadcfg());
		if (kind == 'run') rc = run();
		else if (kind == 'exttest') rc = cmd_exttest();
		else if (kind == 'qualityrun') rc = cmd_qualityrun();
		else rc = cmd_latencyrun();
		if (kind != 'latencyrun' && kind != 'qualityrun') live_finish(rc);
	} catch (e) { rc = 1; print('检测异常：' + e + '\n'); if (kind != 'qualityrun') live_finish(1); }
	if (trim(readfile(ENGINE_LOCK + '/pid') || '') == readlink('/proc/self')) {
		unlink(ENGINE_LOCK + '/pid'); unlink(ENGINE_LOCK + '/kind'); system('rmdir ' + sq(ENGINE_LOCK));
	}
	return rc;
}
function cmd_latencybg() {
	mkdirs();
	if (pidalive(readpid())) { print('已有扫描/轮测，继续读取现有观测\n'); return 0; }
	system(sq(SELF) + ' latencyrun >/dev/null 2>&1 &');
	print('已请求低负载延迟轮测；资源不足/限频时会跳过，可查看最近检测时间\n'); return 0;
}
