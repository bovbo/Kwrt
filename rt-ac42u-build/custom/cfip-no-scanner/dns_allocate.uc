/* Do not move an existing IP between domains: an old owner may be preserved
 * by quantity protection or an API failure. Moving it would create duplicates. */
function deal_owned(list, names, count, fam) {
	let owner = {}, groups = [], fresh = [], assigned = {};
	for (let i = 0; i < length(names); i++) {
		push(groups, []);
		let snapshot = ((S.current_dns || {})[names[i]] || {})[fam];
		for (let ip in (snapshot && snapshot.ok ? snapshot.ips : [])) {
			if (exists(owner, ip) && owner[ip] != i) owner[ip] = -1;
			else owner[ip] = i;
		}
	}
	for (let e in list) {
		if (assigned[e.ip]) continue;
		assigned[e.ip] = true;
		if (!exists(owner, e.ip)) { push(fresh, e); continue; }
		let i = owner[e.ip];
		if (i >= 0 && length(groups[i]) < count) push(groups[i], e);
	}
	let cursor = 0;
	for (let e in fresh) {
		let placed = false;
		for (let k = 0; k < length(names); k++) {
			let i = (cursor + k) % length(names);
			if (length(groups[i]) >= count) continue;
			push(groups[i], e); cursor = (i + 1) % length(names); placed = true; break;
		}
		if (!placed) break;
	}
	return groups;
}
