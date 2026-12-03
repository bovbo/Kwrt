/* Safety gate: never shrink existing RRsets to a partial selection.
 * Create everything first; any failed create prevents ALL old-record deletes.
 * API replies alone are not a confirmed snapshot: read back the final RRset. */
function syncdns(C, zone, name, type, ips) {
	if ((S.ownership_unknown || {})[type == 'A' ? 'v4' : 'v6']) {
		log('  DNS 安全保护：同协议有域名未能回读，无法确认旧 IP 归属，本协议暂不修改'); return false;
	}
	let q = '/zones/' + zone + '/dns_records?type=' + type + '&name=' + name + '&per_page=100';
	let j = cf(C, 'GET', q, null);
	if (!j || !j.success || !j.result) { log('  DNS 读取失败，停止修改 ' + name + ' ' + type + '：' + cferr(j)); return false; }
	if ((j.result_info && j.result_info.total_count > length(j.result)) || length(j.result) >= 100) {
		log('  DNS 记录未完整读取，停止修改 ' + name + ' ' + type); return false;
	}
	let have = {}, want = {};
	for (let r in j.result) {
		/* Duplicate contents require record-ID-aware cleanup. Preserve rather than
		 * silently discard IDs in this map-based synchronizer. */
		if (exists(have, r.content)) { log('  DNS 存在重复内容，保留原记录并提示人工检查：' + name); return false; }
		have[r.content] = r.id;
	}
	for (let ip in ips) want[ip] = true;
	if (length(keys(want)) < length(keys(have))) {
		log(sprintf('  DNS 数量保护 %s %s：可用候选 %d，现有 %d，禁止缩减；本类型记录保持不变（旧记录不代表本轮健康）', name, type, length(keys(want)), length(keys(have))));
		return false;
	}
	if (sameset(keys(have), keys(want))) {
		log('  DNS ' + name + ' ' + type + '：实时回读与目标相同，无需新增或删除'); return true;
	}
	let created = 0, deleted = 0, fail = 0;
	for (let ip in keys(want)) {
		if (exists(have, ip)) continue;
		let k = cf(C, 'POST', '/zones/' + zone + '/dns_records', { type: type, name: name, content: ip, ttl: 60, proxied: false, comment: 'cfip' });
		if (k && k.success) created++;
		else { fail++; log('  创建 ' + type + ' ' + ip + ' 失败：' + cferr(k)); }
	}
	if (fail) { log('  DNS 新增未全部成功：禁止删除任何旧记录；部分新增可能已生效，下轮回读后重试'); return false; }
	for (let ip in keys(have)) {
		if (exists(want, ip)) continue;
		let k = cf(C, 'DELETE', '/zones/' + zone + '/dns_records/' + have[ip], null);
		if (k && k.success) deleted++;
		else { fail++; log('  删除旧记录 ' + ip + ' 失败：' + cferr(k)); }
	}
	log(sprintf('  DNS %s %s：保留 %d，新增 %d，删除 %d，失败 %d', name, type, length(filter(keys(want), (ip) => exists(have, ip))), created, deleted, fail));
	if (fail) return false;
	let check = cf(C, 'GET', q, null);
	if (!check || !check.success || !check.result || !sameset(map(check.result, (r) => r.content), keys(want))) {
		log('  DNS 写后回读未确认：' + name + ' ' + type + '，不标记写入成功'); return false;
	}
	if (S.dns_read_unknown) delete S.dns_read_unknown[name + '|' + (type == 'A' ? 'v4' : 'v6')];
	log('  DNS 写后回读已确认：' + name + ' ' + type);
	return true;
}
