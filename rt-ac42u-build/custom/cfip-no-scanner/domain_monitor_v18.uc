/* Test ALL IPs written into DNS (last.json snapshot + live DNS answers) across ALL
 * configured domains using each domain's real HomeProxy node SNI/Host (or C.probe_all).
 * Socket-marked mcis bypasses transparent proxy so every test is a true direct connection. */
const DOMAIN_MON = TMP + '/domain-monitor-sni-v2.json';
function domain_valid(name) {
	if (type(name) != 'string' || length(name) > 253 || index(name, '.') < 0) return false;
	for (let label in split(name, '.')) if (!match(label, /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/i)) return false;
	return true;
}
function domain_answers(text) {
	let out = [], answer = false;
	for (let line in split(text || '', '\n')) {
		if (match(line, /^\s*(Name:|Non-authoritative answer:)/i)) answer = true;
		if (!answer) continue;
		let m = match(line, /^[[:space:]]*Address([[:space:]]+[0-9]+)?:[[:space:]]*([^[:space:]#]+)/i);
		if (m && latency_ip_valid(m[2]) && index(out, m[2]) < 0) push(out, m[2]);
	}
	return out;
}
function hp_domain_sni_map() {
	let text = readfile('/etc/config/homeproxy') || '';
	let map_out = {}, in_node = false, addr = '', snis = [];
	const flush = () => {
		if (in_node && domain_valid(addr) && length(snis)) {
			let k = lc(addr);
			if (!map_out[k]) map_out[k] = [];
			for (let s in snis) if (domain_valid(s) && index(map_out[k], s) < 0) push(map_out[k], s);
		}
		addr = ''; snis = [];
	};
	for (let raw in split(text, '\n')) {
		let line = trim(raw);
		if (!length(line) || substr(line, 0, 1) == '#') continue;
		let cm = match(line, /^config[[:space:]]+([A-Za-z0-9_]+)/);
		if (cm) {
			flush();
			in_node = (cm[1] == 'node');
			continue;
		}
		if (!in_node) continue;
		let om = match(line, /^option[[:space:]]+([A-Za-z0-9_]+)[[:space:]]+['"]?([^'"]+)['"]?$/);
		if (!om) continue;
		let k = om[1], v = trim(om[2]);
		if (k == 'address') addr = v;
		else if (k == 'tls_sni' || k == 'ws_host' || k == 'httpupgrade_host') {
			if (domain_valid(v) && index(snis, v) < 0) push(snis, v);
		}
	}
	flush();
	return map_out;
}
function domain_read() {
	let j = {}; try { j = json(readfile(DOMAIN_MON) || '{}'); } catch (e) {}
	return type(j) == 'object' && j.policy == 'sni-trace-v2' ? j : { policy: 'sni-trace-v2', mode: 'dns', hosts: [], domains: [], rows: [] };
}
function domain_write(j) {
	j.policy = 'sni-trace-v2';
	if (writefile(DOMAIN_MON + '.new', sprintf('%J', j))) rename(DOMAIN_MON + '.new', DOMAIN_MON);
}
function domain_notice(text, rc) {
	let j = domain_read(); j.notice = text; j.notice_time = time(); domain_write(j); print(text + '\n'); return rc;
}
function domain_config_key(C) {
	let names = [], sets = [], last = {}, hpmap = hp_domain_sni_map();
	for (let A in loadaccts(C)) for (let name in acct_names(A)) if (domain_valid(name) && index(names, name) < 0) push(names, name);
	try { last = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	for (let d in last.dns || []) if (index(names, d.name) >= 0) push(sets, { name: d.name, ok: d.ok, kept: d.kept, vts: d.vts, v4: d.v4, v6: d.v6 });
	return sprintf('%J', { names: names, hosts: C.probe_all || [], host: C.probe_host, hpmap: hpmap, v4: C.use_v4, v6: C.use_v6, sets: sets });
}
function cmd_domainrun() {
	mkdirs();
	if (pidalive(readpid())) return domain_notice('优选主扫描运行中，域名真连接测试稍后执行', 0);
	let C = loadcfg(), old = domain_read(), started = time(), fallback_hosts = [], all_hosts = [];
	let hpmap = hp_domain_sni_map(), config_key = domain_config_key(C);
	if (old.config_key != config_key) old = {};
	for (let host in C.probe_all || []) if (domain_valid(host) && index(fallback_hosts, host) < 0) push(fallback_hosts, host);
	if (!length(fallback_hosts) && domain_valid(C.probe_host)) push(fallback_hosts, C.probe_host);
	let names = [], snapshot = {};
	for (let A in loadaccts(C)) for (let name in acct_names(A)) if (domain_valid(name) && index(names, name) < 0) push(names, name);
	for (let k in keys(hpmap)) for (let h in hpmap[k]) if (index(all_hosts, h) < 0) push(all_hosts, h);
	for (let h in fallback_hosts) if (index(all_hosts, h) < 0) push(all_hosts, h);
	if (!length(all_hosts) && domain_valid(C.host)) push(all_hosts, C.host);
	if (!length(names)) return domain_notice('尚未配置优选域名，请先在下方填写优选域名并保存', 1);

	let last = {}; try { last = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	for (let d in last.dns || []) if (domain_valid(d.name)) snapshot[d.name] = d;
	/* Also gather any DNS-snapshot used IPs from last.json pools in case last.dns had partial metadata */
	let pool_used = [];
	for (let fam in ['v4', 'v6']) {
		if ((fam == 'v6' ? C.use_v6 : C.use_v4) != '1') continue;
		for (let p in last[fam] || []) if (p && (p.used || p.selected) && latency_ip_valid(p.ip) && index(pool_used, p.ip) < 0) push(pool_used, p.ip);
	}

	let j = {
		config_key: config_key, policy: 'sni-trace-v2', mode: 'dns', hosts: all_hosts,
		started: started, requested: started, running: true, updated: started,
		domains: [], rows: [], stage: '正在解析全部优选域名并汇总已写入 DNS 的在用 IP…'
	};
	domain_write(j);

	let pairs = [], pair_seen = {}, ip_domains = {}, ip_sources = {};
	for (let name in names) {
		let f = TMP + '/domain-lookup.txt'; unlink(f);
		let rc_ns = system('nslookup ' + sq(name) + ' >' + sq(f) + ' 2>/dev/null', 2500);
		let answers = rc_ns == 0 ? domain_answers(readfile(f)) : [];
		unlink(f);
		let snap = snapshot[name];
		let has_snap = !!(snap && (snap.ok === true || snap.kept === true || length(snap.v4 || []) || length(snap.v6 || [])));
		let written = [];
		if (has_snap) {
			for (let fam in ['v4', 'v6']) {
				if ((fam == 'v6' ? C.use_v6 : C.use_v4) != '1') continue;
				for (let ip in snap[fam] || []) if (latency_ip_valid(ip) && index(written, ip) < 0) push(written, ip);
			}
		}
		/* Union of DNS-written snapshot IPs + live resolved IPs so EVERY written IP is tested */
		let tested_ips = [];
		for (let ip in written) {
			if ((index(ip, ':') >= 0 ? C.use_v6 : C.use_v4) != '1') continue;
			if (index(tested_ips, ip) < 0) push(tested_ips, ip);
			ip_sources[ip] = index(answers, ip) >= 0 ? 'DNS写入+解析生效' : 'DNS快照在用';
		}
		for (let ip in answers) {
			if ((index(ip, ':') >= 0 ? C.use_v6 : C.use_v4) != '1') continue;
			if (index(tested_ips, ip) < 0) {
				push(tested_ips, ip);
				ip_sources[ip] = '实时DNS解析';
			}
		}
		let dom_hosts = hpmap[lc(name)] && length(hpmap[lc(name)]) ? hpmap[lc(name)] : (length(fallback_hosts) ? fallback_hosts : all_hosts);
		for (let ip in tested_ips) {
			if (!ip_domains[ip]) ip_domains[ip] = [];
			if (index(ip_domains[ip], name) < 0) push(ip_domains[ip], name);
			for (let h in dom_hosts) {
				let pk = ip + '|' + h;
				if (!pair_seen[pk]) {
					pair_seen[pk] = true;
					push(pairs, { ip: ip, host: h });
				}
			}
		}
		let inter = filter(answers, (ip) => index(written, ip) >= 0);
		push(j.domains, {
			name: name, checked: time(), dns_ok: rc_ns == 0 && length(answers) > 0,
			addresses: answers, written: written, verified: tested_ips, intersect: inter,
			hosts: dom_hosts, snapshot_ok: has_snap, snapshot_ts: has_snap ? snap.vts : null,
			reason: length(tested_ips)
				? ('在用快照 ' + length(written) + ' 个 / 实时解析 ' + length(answers) + ' 个 · 配对真实 SNI：' + join('、', dom_hosts))
				: (rc_ns != 0 ? 'DNS 查询超时且无写入快照' : '尚无写入快照或可解析 A/AAAA 记录')
		});
	}
	/* Also test any extra DNS-used pool IPs not yet covered */
	for (let ip in pool_used) {
		if (!ip_domains[ip]) {
			ip_domains[ip] = ['DNS快照池'];
			ip_sources[ip] = 'DNS快照在用';
			let hs = length(fallback_hosts) ? fallback_hosts : all_hosts;
			for (let h in hs) {
				let pk = ip + '|' + h;
				if (!pair_seen[pk]) { pair_seen[pk] = true; push(pairs, { ip: ip, host: h }); }
			}
		}
	}

	j.domain_total = length(names);
	j.target_total = length(keys(ip_domains));
	j.pair_total = length(pairs);

	let rc = 0, ready = length(pairs) > 0;
	if (ready && (!mcis_info().neo || !match(C.mark || '', /^(0x[0-9a-fA-F]+|[0-9]+)$/) || match(C.mark || '', /^(0x0+|0+)$/))) {
		j.notice = 'mcis 或非零标记不可用，未发起真连接测试'; ready = false;
	}
	if (ready && (!stat('/usr/bin/cfip-bypass') || system(sq('/usr/bin/cfip-bypass') + ' ' + sq(C.mark) + ' >/dev/null 2>&1', 2000) != 0)) {
		j.notice = '直连标记放行失败，拒绝经由代理伪造测试结果'; ready = false;
	}
	let check = TMP + '/domain-mark.txt';
	if (ready) {
		let mc = system('CFIP_MARK=' + sq(C.mark) + ' ' + sq(BIN) + ' -check-mark-socket >' + sq(check) + ' 2>&1', 2000), text = readfile(check) || '';
		if (mc != 0 || index(text, '失败') >= 0 || !length(trim(text))) { j.notice = 'SO_MARK 自检失败，未发起 HTTPS 真连接'; ready = false; }
		unlink(check);
	}
	if (ready) {
		let deadline = time() + 25, results = {}, by_host = {};
		for (let p in pairs) {
			if (!by_host[p.host]) by_host[p.host] = [];
			if (index(by_host[p.host], p.ip) < 0) push(by_host[p.host], p.ip);
		}
		j.stage = '正在对全部 ' + j.target_total + ' 个写入 DNS 的在用 IP 执行 TCP + 真实 SNI TLS + /cdn-cgi/trace 真连接实测…';
		domain_write(j);
		for (let host in keys(by_host)) {
			let ips = by_host[host];
			if (!length(ips) || time() >= deadline) continue;
			let file = TMP + '/domain.cidr', out = TMP + '/domain.csv', err = TMP + '/domain.err'; unlink(out);
			writefile(file, join('\n', map(ips, (ip) => ip + (index(ip, ':') >= 0 ? '/128' : '/32'))) + '\n');
			let budget = length(ips);
			let status = system('CFIP_MARK=' + sq(C.mark) + ' GOMAXPROCS=1 GOGC=50 exec ' + sq(BIN) + ' -cidr-file ' + sq(file) +
				' -concurrency 6 -budget ' + budget + ' -rounds 1 -timeout 2s -top ' + (budget + 4) + ' -download-top 0 -strict -host ' + sq(host) +
				' -out csv -out-file ' + sq(out) + ' >/dev/null 2>' + sq(err), int(min2(20000, (deadline - time()) * 1000)));
			if (status != 0) rc = status;
			for (let r in readcsv(out)) results[r.ip + '|' + host] = r;
			unlink(file); unlink(out); unlink(err);
		}
		j.rows = [];
		for (let p in pairs) {
			let r = results[p.ip + '|' + p.host], pass = r && r.ok == 'true', ms = r ? fnum(r.score_ms, -1) : -1;
			let tcp_ms = r ? fnum(r.connect_ms, -1) : -1, tls_ms = r ? fnum(r.tls_ms, -1) : -1;
			push(j.rows, {
				ip: p.ip, fam: index(p.ip, ':') >= 0 ? 'v6' : 'v4', host: p.host, checked: time(),
				source: ip_sources[p.ip] || 'DNS在用', domains: ip_domains[p.ip] || [],
				state: pass ? 'pass' : 'failed', ms: pass && ms >= 0 ? ms : null, colo: r && r.colo ? r.colo : null,
				tcp_ms: tcp_ms >= 0 ? tcp_ms : null, tls_ms: tls_ms >= 0 ? tls_ms : null,
				reason: pass
					? ('真连接通过（TCP ' + (tcp_ms >= 0 ? tcp_ms + 'ms' : '—') + ' / TLS ' + (tls_ms >= 0 ? tls_ms + 'ms' : '—') + (r && r.colo ? ' / 机房 ' + r.colo : '') + '）')
					: (r ? 'TLS 握手或 /cdn-cgi/trace 校验未通过' : '连接超时或无响应（建议重跑优选替换）')
			});
		}
		sort(j.rows, (a, b) => ((a.state == 'pass' ? 0 : 1) - (b.state == 'pass' ? 0 : 1)) || ((a.ms ?? 99999) - (b.ms ?? 99999)));
	}
	let pass_cnt = length(filter(j.rows || [], (r) => r.state == 'pass'));
	j.running = false; j.finished = time(); j.updated = time();
	j.stage = sprintf('实测完成：共测 %d 个优选域名、%d 个写入 DNS 的在用 IP（%d/%d 组真连接通过）', j.domain_total, j.target_total, pass_cnt, length(j.rows || []));
	if (!length(pairs) && !j.notice) j.notice = '尚未发现已写入 DNS 的 IP 或实时解析记录，请先运行一次 CF 优选写入 DNS';
	domain_write(j);
	print(j.stage + '\n');
	return rc;
}
function cmd_domainlive() {
	let j = domain_read();
	if (j.config_key && j.config_key != domain_config_key(loadcfg())) {
		j.notice = '配置或 DNS 快照已更新，点击「实测全部 DNS 在用 IP 真连接」刷新最新状态';
	}
	j.now = time();
	if (j.running && time() - (j.requested || 0) > 45) { j.running = false; j.notice = '上批测试超时结束，已保留实测结果'; }
	print(sprintf('%J', j) + '\n'); return 0;
}
