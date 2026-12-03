/* Exact candidates only. Missing/failed samples never count as success.
 * Cache per-IP/per-domain successes; retry missing pairs in one batch rather
 * than restarting mcis for every IP × domain combination. */
function hosts_prefetch(C, ents) {
	if (!length(C.probe_more)) return;
	S.hostok = S.hostok || {}; S.hostdomain = S.hostdomain || {};
	let ips = [];
	for (let e in ents) if (!exists(S.hostok, e.ip) && index(ips, e.ip) < 0) push(ips, e.ip);
	if (!length(ips)) return;
	let started = time();
	log(sprintf('  多域名验证开始：%d 个候选 × %d 个附加域名；仅批量补测缺失项，不逐 IP 串行重跑', length(ips), length(C.probe_more)));
	for (let h in C.probe_more) {
		for (let attempt = 0; attempt < 2; attempt++) {
			let todo = filter(ips, (ip) => !((S.hostdomain[ip] || {})[h]));
			if (!length(todo)) break;
			let remaining = S.fdl ? S.fdl - time() : 20;
			if (remaining < 2) break;
			let f = TMP + '/host_bat.csv', cf_ = TMP + '/host_bat.cidr';
			writefile(cf_, join('\n', map(todo, (ip) => ip + (isv6(ip) ? '/128' : '/32'))) + '\n');
			unlink(f); /* Never consume CSV left by an interrupted prior run. */
			C._host = h;
			let a = ['-cidr-file ' + sq(cf_), '-concurrency ' + min2(length(todo), 20), '-budget ' + length(todo) * 3,
				'-rounds 1', '-timeout 5s', '-top 400', '-download-top 0'];
			for (let flag_ in probe_flags(C)) push(a, flag_);
			runmcis(C, a, f, TMP + '/host_bat.err', int(min2(20, remaining)));
			C._host = null;
			for (let r in readcsv(f)) if (r.ok == 'true' && index(todo, r.ip) >= 0) {
				S.hostdomain[r.ip] = S.hostdomain[r.ip] || {}; S.hostdomain[r.ip][h] = true;
			}
			unlink(f); unlink(cf_);
		}
		let passed = length(filter(ips, (ip) => (S.hostdomain[ip] || {})[h]));
		log(sprintf('    域名 %s：%d/%d 个候选通过（累计 %d 秒）', h, passed, length(ips), time() - started));
	}
	let n = 0;
	for (let ip in ips) {
		let ok = true;
		for (let h in C.probe_more) if (!((S.hostdomain[ip] || {})[h])) ok = false;
		S.hostok[ip] = ok; if (ok) n++;
	}
	log(sprintf('  多域名验证完成：%d/%d 个候选全部通过，用时 %d 秒；未通过或超时者不入选', n, length(ips), time() - started));
}
function hosts_ok(C, e) {
	return !length(C.probe_more) || !!((S.hostok || {})[e.ip]);
}
