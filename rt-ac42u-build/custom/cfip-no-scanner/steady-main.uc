/* Final-candidate only: curl measures bytes on existing connections after
 * warmup, without writing payloads to disk. mcis remains the only scanner. */
function steady_final(C, fam, candidates, need, famcap) {
	if (C._skip_speed) return candidates;
	let helper = '/usr/libexec/cfip-steady-curl';
	if (!stat(helper)) { log('稳态终测组件缺失：不采用未终测 IP，保留现有 DNS'); return []; }
	let out = [], n = int(min2(length(candidates), min2(16, need * 2)));
	let shortlist = div16_pick(candidates, n);
	log(sprintf('--- %s：仅对 %d 个终选候选补做 curl 多连接稳态测速（t0/t1/t2/t3，丢弃预热载荷）---', fam, length(shortlist)));
	for (let e in shortlist) {
		let warm = int(bnum(C.speed_warmup_ms, 0, 9000, 1000));
		let duration = int(bnum(C.speed_duration_ms, 1000, 10000, 6000));
		let cap = int(min2(bnum(C.speed_max_mb, 1, 200, 50) * 1000000, famcap - S.dl));
		if (S.blocked || cap < 1000000 || time() + (warm + duration) / 1000 + 4 > S.fdl) {
			log('  稳态终测：时间或流量额度不足 / 端点已熔断；未测候选不参与本次 DNS 替换'); break;
		}
		let factor = govern(C);
		if (time() + (warm + duration) / 1000 + 4 > S.fdl) break;
		let count = int(bnum(C.speed_connections, 1, 16, 8) * factor); if (count < 1) count = 1;
		let text = sh(sq(helper) + ' ' + sq(e.ip) + ' ' + count + ' ' + warm + ' ' + duration + ' ' + cap + ' ' + sq(C.mark) + ' 0');
		let bytes = 0, steady = 0, span = 0, valid = 0, got = 0, hosts = [], why = '';
		for (let line in split(trim(text), '\n')) {
			let r = null; try { r = json(line); } catch (ex) { continue; }
			if (type(r) != 'object') continue;
			got++;
			let b = r.bytes == null ? cap / count : fnum(r.bytes, 0); if (b > 0) bytes += b;
			if (r.status == 403 || r.status == 429) S.blocked++;
			if (!r.ok) { why = r.error || ('HTTP ' + r.status); continue; }
			valid++; steady += fnum(r.steady_bytes, 0);
			if (r.seconds > span) span = r.seconds;
			if (index(hosts, r.host) < 0) push(hosts, r.host);
		}
		/* All downloaded body bytes count, including warmup and failed workers.
		 * Missing worker accounting reserves the full cap, never zero. */
		if (got < count) bytes = cap > bytes ? cap : bytes;
		dl_add(fam, bytes); L.req += count;
		let speed = span > 0 ? steady * 8.0 / span / 1000000 : 0;
		if (S.blocked || valid < (count > 1 ? 2 : 1) || speed < num(C.min_speed, 5)) {
			log(sprintf('  ✗ %s：有效连接 %d/%d，稳态 %.2f MB/s，载荷 %.2f MB%s', e.ip, valid, count, speed / 8, bytes / 1e6, why ? '；' + why : '；未达终测标准'));
			continue;
		}
		e.mcis_mbps = e.mbps; e.mbps = speed; e.cached = false;
		e.steady = { connections: valid, requested: count, seconds: span, bytes: steady, total_bytes: bytes, warmup_ms: warm, hosts: hosts };
		e.speed_source = 'curl-steady';
		push(out, e);
		log(sprintf('  ✓ %s：稳态 %.2f MB/s，有效连接 %d/%d，实际窗口 %.2f 秒（预热 %d ms 不计分），总载荷 %.2f MB', e.ip, speed / 8, valid, count, span, warm, bytes / 1e6));
	}
	return sort(out, (a, b) => (score_ent(C, b) - score_ent(C, a)) || (b.mbps - a.mbps));
}
