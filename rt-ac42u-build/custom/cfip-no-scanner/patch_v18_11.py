#!/usr/bin/env python3
"""CF 优选 IP v11.18.11：在 v11.18.10 安装包（../cfip-install.sh）上叠加，原地重写安装包。

用法：python3 patch_v18_11.py [cfip-install.sh]（已是 v11.18.11 时自动跳过）

1. 实时监测的 SNI 来源可选（高级参数「实时监测 SNI 来源」），默认改为「自定义 SNI 列表」
   （基本设置「节点真实域名（SNI/Host）」里填的域名）；也可选「HomeProxy 节点 SNI」或「两者都用」。
   SNI 按小写去重（qovKYD…Pages.DeV 与 qovkyd…pages.dev 只测一次），每个 IP 最多测「每 IP 最多测几个 SNI」个（默认 6）。
2. 以前整轮硬限 25 秒，每个 SNI 一次 mcis，路由器上只来得及测第一个 SNI，后面全部显示「未通过」并计入连续失败。
   现在：时限按 SNI 个数放宽（30–150 秒）；某 IP 已有 SNI 通过就不再重复测；没测到的显示「未测」，不计入连续失败。
3. DNS 数量保护：现有记录多于设定个数（如现有 5、设定 4）时允许删到设定个数；仍禁止删到少于设定个数。
"""
import base64
import io
import re
import sys
import tarfile
from pathlib import Path

OLD_VER = 'v11.18.10-2026.12.07'
NEW_VER = 'v11.18.11-2026.12.07'


def once(s, a, b, what):
    n = s.count(a)
    if n != 1:
        raise SystemExit('锚点数量 %d（%s）：%s' % (n, what, a[:100]))
    return s.replace(a, b, 1)


def patch_backend(s):
    s = once(s, "inuse_final_max: '24',", "inuse_final_max: '24', mon_sni_src: 'custom', mon_sni_max: '6',", 'DEF')
    # ---- DNS 数量保护按设定个数
    s = once(s, "function syncdns(C, zone, name, type, ips) {", "function syncdns(C, zone, name, type, ips, cnt) {", 'syncdns sig')
    s = once(s, """	if (length(keys(want)) < length(keys(have))) {
		log(sprintf('  DNS 数量保护""", """	if (length(keys(want)) < length(keys(have)) && cnt && length(keys(want)) >= cnt)
		log(sprintf('  DNS %s %s：现有 %d 个多于设定 %d 个，删到设定个数', name, type, length(keys(have)), cnt));
	else if (length(keys(want)) < length(keys(have))) {
		log(sprintf('  DNS 数量保护""", 'guard')
    s = once(s, "ok4 = syncdns(AA.CC, zone, t.name, 'A', v4ips);", "ok4 = syncdns(AA.CC, zone, t.name, 'A', v4ips, wantn.v4);", 'call4')
    s = once(s, "ok6 = syncdns(AA.CC, zone, t.name, 'AAAA', v6ips);", "ok6 = syncdns(AA.CC, zone, t.name, 'AAAA', v6ips, wantn.v6);", 'call6')
    # ---- 实时监测 SNI 来源
    s = once(s, """	for (let host in C.probe_all || []) if (domain_valid(host) && index(fallback_hosts, host) < 0) push(fallback_hosts, host);
	if (!length(fallback_hosts) && domain_valid(C.probe_host)) push(fallback_hosts, C.probe_host);
	let names = [], snapshot = {};""", """	for (let host in C.probe_all || []) { host = lc(host); if (domain_valid(host) && index(fallback_hosts, host) < 0) push(fallback_hosts, host); }
	if (!length(fallback_hosts) && domain_valid(C.probe_host)) push(fallback_hosts, lc(C.probe_host));
	/* v11.18.11：SNI 来源 custom（自定义 SNI 列表，默认）/ hp（HomeProxy 节点 SNI）/ both；小写去重；每 IP 最多 sni_max 个 */
	let sni_src = index(['custom', 'hp', 'both'], C.mon_sni_src) >= 0 ? C.mon_sni_src : 'custom', sni_max = int(bnum(C.mon_sni_max, 1, 20, 6));
	const pick_hosts = (name) => {
		let hp = hpmap[lc(name)] || [], src = [], out = [];
		if (sni_src == 'hp') src = length(hp) ? hp : fallback_hosts;
		else if (sni_src == 'both') { for (let h in fallback_hosts) push(src, h); for (let h in hp) push(src, h); }
		else src = length(fallback_hosts) ? fallback_hosts : hp;
		for (let h in src) { h = lc(h); if (domain_valid(h) && index(out, h) < 0) push(out, h); }
		return slice(out, 0, sni_max);
	};
	let names = [], snapshot = {};""", 'fallback')
    s = once(s, """	for (let k in keys(hpmap)) for (let h in hpmap[k]) if (index(all_hosts, h) < 0) push(all_hosts, h);
	for (let h in fallback_hosts) if (index(all_hosts, h) < 0) push(all_hosts, h);
""", """	for (let name in names) for (let h in pick_hosts(name)) if (index(all_hosts, h) < 0) push(all_hosts, h);
	if (!length(all_hosts)) for (let h in slice(fallback_hosts, 0, sni_max)) push(all_hosts, h);
""", 'all_hosts')
    s = once(s, "\t\tlet dom_hosts = hpmap[lc(name)] && length(hpmap[lc(name)]) ? hpmap[lc(name)] : (length(fallback_hosts) ? fallback_hosts : all_hosts);\n",
             "\t\tlet dom_hosts = pick_hosts(name); if (!length(dom_hosts)) dom_hosts = all_hosts;\n", 'dom_hosts')
    s = once(s, "' 个 · 配对真实 SNI：' + join('、', dom_hosts))",
             "' 个 · ' + (sni_src == 'hp' ? '节点 SNI' : sni_src == 'both' ? '自定义 + 节点 SNI' : '自定义 SNI') + '：' + join('、', dom_hosts))", 'reason')
    s = once(s, "\t\t\tlet hs = length(fallback_hosts) ? fallback_hosts : all_hosts;\n",
             "\t\t\tlet hs = length(fallback_hosts) ? slice(fallback_hosts, 0, sni_max) : all_hosts;\n", 'pool hs')
    s = once(s, """		let deadline = time() + 25, results = {}, by_host = {};
		for (let p in pairs) {
			if (!by_host[p.host]) by_host[p.host] = [];
			if (index(by_host[p.host], p.ip) < 0) push(by_host[p.host], p.ip);
		}""", """		let results = {}, by_host = {}, tested = {}, passed = {};
		for (let p in pairs) {
			if (!by_host[p.host]) by_host[p.host] = [];
			if (index(by_host[p.host], p.ip) < 0) push(by_host[p.host], p.ip);
		}
		/* v11.18.11：时限按 SNI 个数放宽；已有 SNI 通过的 IP 不再重复测；没测到的记为「未测」 */
		let nh = length(keys(by_host)), dl_s = nh * 9 < 30 ? 30 : (nh * 9 > 150 ? 150 : nh * 9), deadline = time() + dl_s;
		j.deadline_s = dl_s;""", 'deadline')
    s = once(s, """			let ips = by_host[host];
			if (!length(ips) || time() >= deadline) continue;""", """			let ips = filter(by_host[host], (ip) => !passed[ip]);
			if (!length(ips) || time() >= deadline) continue;""", 'ips filter')
    s = once(s, "\t\t\tfor (let r in readcsv(out)) results[r.ip + '|' + host] = r;\n",
             "\t\t\tfor (let ip in ips) tested[ip + '|' + host] = true;\n\t\t\tfor (let r in readcsv(out)) { results[r.ip + '|' + host] = r; if (r.ok == 'true') passed[r.ip] = true; }\n", 'tested')
    s = once(s, "\t\t\tlet r = results[p.ip + '|' + p.host], pass = r && r.ok == 'true', ms = r ? fnum(r.score_ms, -1) : -1;\n",
             "\t\t\tlet r = results[p.ip + '|' + p.host], pass = r && r.ok == 'true', ms = r ? fnum(r.score_ms, -1) : -1, skip = !r && !tested[p.ip + '|' + p.host];\n", 'skip var')
    s = once(s, "\t\t\t\tstate: pass ? 'pass' : 'failed', ms:", "\t\t\t\tstate: pass ? 'pass' : skip ? 'skip' : 'failed', ms:", 'state')
    s = once(s, "\t\t\t\t\t: (r ? 'TLS 握手或 /cdn-cgi/trace 校验未通过' : '连接超时或无响应（建议重跑优选替换）')",
             "\t\t\t\t\t: skip ? (passed[p.ip] ? '未测：该 IP 已有其他 SNI 通过' : '未测：本轮时间用完（不计入连续失败）')\n\t\t\t\t\t: (r ? 'TLS 握手或 /cdn-cgi/trace 校验未通过' : '连接超时或无响应（建议重跑优选替换）')", 'skip reason')
    s = once(s, """	let ipok = {}, ipfam = {}, ipdom = {};
	for (let r in j.rows) {
		if (!exists(ipok, r.ip)) ipok[r.ip] = false;""", """	let ipok = {}, ipfam = {}, ipdom = {}, untested = {};
	for (let r in j.rows) {
		if (r.state == 'skip') { untested[r.ip] = true; continue; }
		if (!exists(ipok, r.ip)) ipok[r.ip] = false;""", 'streak skip')
    s = once(s, "\t\tfor (let ip in ips) if (st[ip]) out[ip] = st[ip];\n\t\tstreak_save(out);",
             "\t\tfor (let ip in ips) if (st[ip]) out[ip] = st[ip];\n\t\tfor (let ip in keys(untested)) if (!exists(out, ip) && st[ip]) out[ip] = st[ip];\n\t\tstreak_save(out);", 'streak keep1')
    s = once(s, "\tstreak_save(out); j.streak = out;\n\tlet bad =",
             "\tfor (let ip in keys(untested)) if (!exists(out, ip) && st[ip]) out[ip] = st[ip];\n\tstreak_save(out); j.streak = out;\n\tlet bad =", 'streak keep2')
    s = once(s, "if (j.running && time() - (j.requested || 0) > 45) {", "if (j.running && time() - (j.requested || 0) > int(j.deadline_s || 150) + 45) {", 'live timeout')
    s = once(s, "hosts: C.probe_all || [], host: C.probe_host, hpmap: hpmap,", "hosts: C.probe_all || [], host: C.probe_host, hpmap: hpmap, ssrc: C.mon_sni_src, smax: C.mon_sni_max,", 'config key')
    # 监测可能跑到 150 秒：卡死判定与定时优选等待时间相应放宽
    s = once(s, "(hk == 'latencyrun' || hk == 'netqrun') ? 120 :", "(hk == 'latencyrun' || hk == 'netqrun') ? 300 :", 'stale lim')
    s = once(s, "\tfor (let attempt = 0; attempt < 18; attempt++) {", "\tfor (let attempt = 0; attempt < 200; attempt++) {", 'wait')
    s = once(s, "优选会在它结束后自动开始（最多约 20 秒）", "优选会在它结束后自动开始（通常 1–2 分钟内）", 'start msg')
    return s


def patch_ui(s):
    s = once(s, "'mon_on', 'mon_interval', 'mon_fail_n', ", "'mon_on', 'mon_interval', 'mon_fail_n', 'mon_sni_src', 'mon_sni_max', ", 'group')
    s = once(s, "\t\to.datatype = 'range(2,50)'; o.default = '5';\n",
             "\t\to.datatype = 'range(2,50)'; o.default = '5';\n"
             "\t\to = s.taboption('adv', form.ListValue, 'mon_sni_src', '实时监测 SNI 来源', '实时监测用哪些域名做 TLS SNI / Host：默认用基本设置「节点真实域名（SNI/Host）」里你自己填的域名；也可改用 HomeProxy 节点配置里的 tls_sni / ws_host，或两者都用。一个 IP 只要有一个 SNI 通过就算可用。');\n"
             "\t\to.value('custom', '自定义 SNI 列表（默认）'); o.value('hp', 'HomeProxy 节点 SNI（没有则用自定义）'); o.value('both', '两者都用'); o.default = 'custom';\n"
             "\t\to = s.taboption('adv', form.Value, 'mon_sni_max', '每 IP 最多测几个 SNI', '默认 6。按列表顺序取前几个；某 IP 已有 SNI 通过就不再测后面的。时限按个数自动放宽（30–150 秒），没测到的记为「未测」，不计入连续失败。');\n"
             "\t\to.datatype = 'range(1,20)'; o.default = '6';\n", 'form')
    s = once(s, "return host+'：'+(!r?'待测':r.state==='pass'?((r.ms!=null?r.ms+' ms':'通过')+(r.colo?' ['+r.colo+']':'')):'未通过');",
             "return host+'：'+(!r?'待测':r.state==='pass'?((r.ms!=null?r.ms+' ms':'通过')+(r.colo?' ['+r.colo+']':'')):r.state==='skip'?'未测':'未通过');", 'desc')
    s = once(s, "E('b',{},good?('✓ 真连接通过'+(bestR?' · '+bestR.ms+' ms'+(bestR.colo?' · '+bestR.colo:''):'')):'✗ 未通过 / 超时'),",
             "E('b',{},good?('✓ 真连接通过'+(bestR?' · '+bestR.ms+' ms'+(bestR.colo?' · '+bestR.colo:''):'')):(rr.some(function(v){return v.state!=='skip';})?'✗ 未通过 / 超时':'… 本轮未测')),", 'card')
    s = once(s, "td((r.state==='pass'?'✓ 通过':'✗ 失败')+(r.colo?' · '+r.colo:'')),",
             "td((r.state==='pass'?'✓ 通过':r.state==='skip'?'… 未测':'✗ 失败')+(r.colo?' · '+r.colo:'')),", 'table')
    s = once(s, "+(data.stage||'等待触发')+'；配对真实 SNI：'+", "+(data.stage||'等待触发')+'；测试 SNI：'+", 'note')
    return s



def main():
    path = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / 'cfip-install.sh')
    inst = path.read_text(encoding='utf-8')
    if NEW_VER in inst:
        print('已经是 ' + NEW_VER + '，跳过'); return
    m = re.search(r"cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n", inst, re.S)
    if not m:
        raise SystemExit('找不到安装包里的 base64 段')
    raw = base64.b64decode(m.group(1))
    src = tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz')
    out = io.BytesIO()
    dst = tarfile.open(fileobj=out, mode='w:gz', format=tarfile.GNU_FORMAT)
    seen = set()
    for ti in src.getmembers():
        data = src.extractfile(ti).read() if ti.isfile() else None
        if data is not None:
            name = ti.name.lstrip('./')
            txt = None
            if name in ('usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js'):
                txt = data.decode('utf-8')
                txt = patch_backend(txt) if name == 'usr/bin/cfip' else patch_ui(txt)
                seen.add(name)
            if OLD_VER.encode() in data or txt is not None:
                txt = (txt if txt is not None else data.decode('utf-8')).replace(OLD_VER, NEW_VER)
                data = txt.encode('utf-8')
            ti.size = len(data)
            dst.addfile(ti, io.BytesIO(data))
        else:
            dst.addfile(ti)
    dst.close()
    if seen != {'usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js'}:
        raise SystemExit('安装包里缺少要打补丁的文件：' + repr(seen))
    b64 = base64.encodebytes(out.getvalue()).decode('ascii').rstrip('\n')
    inst = inst[:m.start(1)] + b64 + inst[m.end(1):]
    inst = inst.replace(OLD_VER, NEW_VER).replace('v11.18.10', 'v11.18.11')
    path.write_text(inst, encoding='utf-8')
    print('已生成 ' + NEW_VER + ' → ' + str(path))


if __name__ == '__main__':
    main()
