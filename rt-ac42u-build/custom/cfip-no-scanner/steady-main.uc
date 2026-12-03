/* curl is final-candidate only. mcis remains the sole scanning engine.
 * Every pass, including warmup/failed/confirmation requests, shares the ledger. */
function steady_measure(C, fam, e, famcap, confirming) {
	let warm = int(bnum(C.speed_warmup_ms, 0, 9000, 1000));
	let duration = int(bnum(C.speed_duration_ms, 1000, 10000, 6000));
	if (confirming && duration < 6000) duration = 6000;
	let limit = confirming ? bnum(C.speed_confirm_mb, 50, 200, 200) : bnum(C.speed_max_mb, 1, 200, 50);
	let cap = int(min2(limit * 1000000, famcap - S.dl));
	if (S.blocked || cap < 1000000 || time() + (warm + duration) / 1000 + 4 > S.fdl) return null;
	let factor = govern(C);
	if (time() + (warm + duration) / 1000 + 4 > S.fdl) return null;
	let count = int(bnum(C.speed_connections, 1, 16, 8) * factor); if (count < 1) count = 1;
	let text = sh(sq('/usr/libexec/cfip-steady-curl') + ' ' + sq(e.ip) + ' ' + count + ' ' + warm + ' ' + duration + ' ' + cap + ' ' + sq(C.mark) + ' 0');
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
	if (got < count) bytes = cap > bytes ? cap : bytes;
	dl_add(fam, bytes); L.req += count;
	let speed = span > 0 ? steady * 8.0 / span / 1000000 : 0;
	let minimum = min2(3, duration / 1000.0 * 0.8);
	if (S.blocked || valid < (count > 1 ? 2 : 1) || speed < num(C.min_speed, 5) || (confirming && span < minimum)) {
		log(sprintf('  ✗ %s %s：有效连接 %d/%d，%.2f MB/s，窗口 %.2f 秒，载荷 %.2f MB%s', confirming ? '重点确认' : '终测', e.ip, valid, count, speed / 8, span, bytes / 1e6, why ? '；' + why : '；未达速度 / 窗口标准'));
		return null;
	}
	if (e.speed_source != 'curl-steady') { e.initial_cached = !!e.cached; e.initial_mbps = e.mbps; e.mcis_mbps = e.cached ? null : e.mbps; }
	e.mbps = speed; e.cached = false;
	e.steady = { connections: valid, requested: count, seconds: span, target_seconds: duration / 1000.0, short_window: span < duration / 1000.0 * 0.8, confirmed: !!confirming, bytes: steady, total_bytes: bytes, warmup_ms: warm, hosts: hosts };
	e.speed_source = 'curl-steady';
	log(sprintf('  ✓ %s %s：多连接 %.2f MB/s（%s %.2f MB/s），连接 %d/%d，实际窗口 %.2f 秒 / 目标 %.2f 秒%s，预热 %d ms 不计分，载荷 %.2f MB；尚需评分选优与 DNS 写入', confirming ? '重点确认通过' : '终测通过', e.ip, speed / 8, e.initial_cached ? '历史缓存' : 'mcis 初筛', e.initial_mbps / 8.0, valid, count, span, duration / 1000.0, e.steady.short_window ? '【短窗样本】' : '', warm, bytes / 1e6));
	return e;
}
function steady_final(C, fam, candidates, need, famcap) {
	if (C._skip_speed) return candidates;
	if (!stat('/usr/libexec/cfip-steady-curl')) { log('终测组件缺失：保留现有 DNS'); return []; }
	let out = [], shortlist = div16_pick(candidates, need * 2), cursor = 0;
	log(sprintf('--- %s：curl 终测目标 %d 个，备选 %d 个；分批补缺，够用即停，不再固定封顶 16 ---', fam, need, length(shortlist)));
	for (let e in shortlist) {
		cursor++;
		if (S.blocked || famcap - S.dl < 1000000 || time() >= S.fdl) break;
		log(sprintf('  终测进度 %d/%d，合格 %d/%d，剩余预算 %.0f MB / %d 秒', cursor, length(shortlist), length(out), need, (famcap - S.dl) / 1e6, S.fdl - time()));
		let measured = steady_measure(C, fam, e, famcap, false);
		if (measured) push(out, measured);
		if (length(out) >= need) break;
	}
	out = sort(out, (a, b) => (score_ent(C, b) - score_ent(C, a)) || (b.mbps - a.mbps));
	/* Confirm a few prospective winners, never steal the budget needed to fill
	 * missing slots. Other results remain explicitly labelled short-window. */
	let confirm_n = int(bnum(C.speed_confirm_top, 0, 8, 3)), confirmed = 0;
	if (length(out) >= need && confirm_n > 0) {
		let removed = {};
		for (let e in slice(out, 0, confirm_n)) {
			let cost = bnum(C.speed_confirm_mb, 50, 200, 200) * 1000000;
			let target = bnum(C.speed_duration_ms, 1000, 10000, 6000); if (target < 6000) target = 6000;
			let seconds = (bnum(C.speed_warmup_ms, 0, 9000, 1000) + target) / 1000 + 4;
			if (S.blocked || famcap - S.dl < cost || time() + seconds > S.fdl) break;
			if (steady_measure(C, fam, e, famcap, true)) confirmed++;
			else { e.confirm_failed = true; removed[e.ip] = true; }
		}
		out = filter(out, (e) => !removed[e.ip]);
		for (let e in slice(shortlist, cursor)) {
			if (length(out) >= need || S.blocked || famcap - S.dl < 1000000 || time() >= S.fdl) break;
			let measured = steady_measure(C, fam, e, famcap, false);
			if (measured) push(out, measured);
		}
	}
	log(sprintf('  %s 终测结束：合格 %d/%d；重点长窗确认 %d 个（其余按实际窗口标记，预算不足不强行追加）', fam, length(out), need, confirmed));
	return sort(out, (a, b) => (score_ent(C, b) - score_ent(C, a)) || (b.mbps - a.mbps));
}
