/* Exact-IP health belongs to the IP pool; random-prefix yield is separate.
 * Keep profiles isolated. Persist once per completed run, not per sample. */
function scanmem_init(C) {
	let doc = null;
	try { doc = json(readfile(DIR + '/scan-memory.json') || '{}'); } catch (e) { doc = {}; }
	S.scanmem = doc && type(doc.profiles) == 'object' ? doc : { profiles: {} };
	S.scanprofile = sprintf('%J', [C.profile_isp || '中国电信', C.profile_region || '广西', C.profile_access || '固定宽带']);
	S.scanmem.profiles[S.scanprofile] = S.scanmem.profiles[S.scanprofile] || { updated: time(), prefixes: {} };
	let profile = S.scanmem.profiles[S.scanprofile];
	if (!profile.netmem) {
		profile.netmem = [];
		/* Legacy memory has no profile tag: migrate only to the legacy default. */
		if (S.scanprofile == sprintf('%J', ['中国电信', '广西', '固定宽带'])) {
			let legacy = null; try { legacy = json(readfile(NETMEM) || '{}'); } catch (e) {}
			profile.netmem = (legacy && legacy.items) || [];
		}
	}
	S.scanrows = S.scanmem.profiles[S.scanprofile].prefixes;
	if (type(S.scanrows) != 'object') S.scanrows = {};
}
function scanmem_note(fam, prefix, sampled, passed) {
	if (!S.scanrows || sampled < 5 || !netmem_prefix_ok(fam, prefix)) return;
	let k = fam + '|' + prefix, old = S.scanrows[k] || {}, misses = passed == 0 ? int(old.misses || 0) + 1 : 0;
	S.scanrows[k] = { fam: fam, prefix: prefix, sampled: sampled, passed: passed, misses: misses,
		updated: time(), cooldown: misses >= 2 ? time() + 86400 : 0 };
}
function scanmem_order(fam, prefixes) {
	let ready = [], cold = [];
	for (let pf in prefixes) {
		let x = (S.scanrows || {})[fam + '|' + pf];
		if (x && x.cooldown > time()) push(cold, pf); else push(ready, pf);
	}
	ready = sort(ready, (a, b) => {
		let x = (S.scanrows || {})[fam + '|' + a], y = (S.scanrows || {})[fam + '|' + b];
		let xr = x ? x.passed * 1.0 / x.sampled : 0.1, yr = y ? y.passed * 1.0 / y.sampled : 0.1;
		return yr - xr;
	});
	cold = sort(cold, (a, b) => S.scanrows[fam + '|' + a].updated - S.scanrows[fam + '|' + b].updated);
	if (length(cold)) {
		push(ready, cold[0]);
		log(sprintf('  网段收益保护[%s]：%d 个连续零命中网段冷却 24 小时，本轮仅轮换探索 1 个；有效单 IP 仍可精确复测', fam, length(cold)));
	}
	return ready;
}
function scanmem_save() {
	if (!S.scanmem || !S.scanprofile) return;
	let rows = sort(map(keys(S.scanrows), (k) => S.scanrows[k]), (a, b) => b.updated - a.updated), keep = {};
	for (let x in slice(rows, 0, 512)) keep[x.fam + '|' + x.prefix] = x;
	S.scanmem.profiles[S.scanprofile] = { updated: time(), prefixes: keep, netmem: S.scanmem.profiles[S.scanprofile].netmem || [] };
	let profiles = sort(keys(S.scanmem.profiles), (a, b) => (S.scanmem.profiles[b].updated || 0) - (S.scanmem.profiles[a].updated || 0));
	for (let k in slice(profiles, 8)) delete S.scanmem.profiles[k];
	writefile(DIR + '/scan-memory.json', sprintf('%J', S.scanmem));
}

function netmem_write(text) {
	if (!S.scanprofile) { writefile(NETMEM, text); return; }
	let obj = json(text);
	S.scanmem.profiles[S.scanprofile].netmem = obj.items || [];
}
