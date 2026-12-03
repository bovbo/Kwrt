/* RAM-only observation feed. CSV output is a returned subset, not every
 * attempted socket. Never call these counters total scanned IPs. */
const LIVEF = TMP + '/live.json';
function live_read() {
	try { let j = json(readfile(LIVEF) || '{}'); return type(j) == 'object' ? j : {}; } catch (e) { return {}; }
}
function live_write() {
	if (!S.live) return;
	S.live.updated = time();
	/* rename is atomic on /tmp; UI never reads half a JSON document. */
	if (writefile(LIVEF + '.new', sprintf('%J', S.live))) rename(LIVEF + '.new', LIVEF);
}
function live_init(mode, C) {
	S.live = { version: VERSION, mode: mode, started: time(), updated: time(), running: true,
		stage: '准备探测', host: C.probe_host || C.host, strict: flag(C.strict_probe, true),
		reported: 0, passed: 0, download_ok: 0, rows: [], seq: 0 };
	live_write();
}
function live_stage(stage) {
	if (!S.live) return;
	S.live.stage = stage; live_write();
}
function live_rows(rows, stage, rc, host) {
	if (!S.live) return;
	let recent = {}, order = [];
	let old = S.live.rows || [];
	for (let i = length(old) - 1; i >= 0; i--) { let e = old[i]; recent[e.ip] = e; push(order, e.ip); }
	for (let r in rows || []) {
		if (!r.ip || !match(r.ip, /^[0-9a-fA-F:.]+$/)) continue;
		S.live.reported++;
		let passed = r.ok == 'true', state = passed ? 'pass' : (index(lc(r.error || r.err || ''), 'timeout') >= 0 ? 'timeout' : 'failed');
		if (passed) S.live.passed++;
		if (r.download_ok == 'true') S.live.download_ok++;
		let ms = r.score_ms != null && r.score_ms !== '' ? fnum(r.score_ms, -1) : -1;
		let row = { ip: r.ip, fam: isv6(r.ip) ? 'v6' : 'v4', state: state, ms: ms >= 0 ? ms : null,
			tcp_ms: r.connect_ms ? fnum(r.connect_ms, -1) : null, tls_ms: r.tls_ms ? fnum(r.tls_ms, -1) : null,
			colo: r.colo || '', checked: time(), reason: substr(r.error || r.err || '', 0, 160), stage: stage, host: host || S.live.host };
		order = filter(order, (ip) => ip != r.ip); push(order, r.ip); recent[r.ip] = row;
	}
	S.live.rows = [];
	for (let i = length(order) - 1; i >= 0 && length(S.live.rows) < 120; i--) push(S.live.rows, recent[order[i]]);
	S.live.seq++; S.live.stage = stage; S.live.last_rc = rc; live_write();
}
function live_finish(rc) {
	if (!S.live) return;
	S.live.running = false; S.live.finished = time(); S.live.rc = rc;
	S.live.stage = rc == 0 ? '本轮结束' : '本轮结束 / 查看日志或说明'; live_write();
}
