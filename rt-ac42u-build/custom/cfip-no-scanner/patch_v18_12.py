#!/usr/bin/env python3
"""CF 优选 IP v11.18.12：在 v11.18.11 安装包（../cfip-install.sh）上叠加，原地重写安装包。

用法：python3 patch_v18_12.py [cfip-install.sh]（已是 v11.18.12 时自动跳过）

1. 「优选域名 · 实时监测」卡片显示延迟：大号毫秒数（该域名在用 IP 里最快的真连接延迟，按快慢着色）、
   通过数，以及最近 8 轮的样本点（绿 <300 ms / 黄 <800 ms / 红 更慢或不通），样式同站点延迟卡。
   每轮结果记在 /tmp/cfip/domain-hist.json（每个域名最近 8 轮）。
2. 新增「实时监测 SNI（指定）」：填了就只用这些域名做监测 SNI（例如 lho.mao88.eu.org）；
   留空则用「节点真实域名（SNI/Host）」列表的前 N 个，「每 IP 最多测几个 SNI」默认改为 3。
"""
import base64
import io
import re
import sys
import tarfile
from pathlib import Path

OLD_VER = 'v11.18.11-2026.12.07'
NEW_VER = 'v11.18.12-2026.12.07'


def once(s, a, b, what):
    n = s.count(a)
    if n != 1:
        raise SystemExit('锚点数量 %d（%s）：%s' % (n, what, a[:100]))
    return s.replace(a, b, 1)



DHIST = """/* v11.18.12：每个优选域名最近 8 轮实时监测结果（最快延迟 / 通过数），供网页样本点显示 */
const DHISTF = TMP + '/domain-hist.json';
function dhist_load() { let h = {}; try { h = json(readfile(DHISTF) || '{}'); } catch (e) {} return type(h) == 'object' && h ? h : {}; }
function dhist_record(j) {
	let h = dhist_load(), now = time(), best = {}, tested = {};
	for (let r in j.rows || []) {
		if (r.state == 'skip') continue;
		tested[r.ip] = true;
		if (r.state == 'pass' && r.ms != null && (best[r.ip] == null || r.ms < best[r.ip])) best[r.ip] = r.ms;
	}
	for (let d in j.domains || []) {
		let ips = filter(d.verified || [], (ip) => tested[ip] || best[ip] != null);
		if (!length(ips)) continue;
		let ms = null, n = 0;
		for (let ip in ips) if (best[ip] != null) { n++; if (ms == null || best[ip] < ms) ms = best[ip]; }
		let list = type(h[d.name]) == 'array' ? h[d.name] : [];
		unshift(list, { checked: now, state: n ? 'pass' : 'fail', ms: ms, pass: n, total: length(ips) });
		h[d.name] = slice(list, 0, 8);
	}
	for (let k in keys(h)) if (!length(filter(j.domains || [], (d) => d.name == k))) delete h[k];
	if (writefile(DHISTF + '.new', sprintf('%J', h))) rename(DHISTF + '.new', DHISTF);
	return h;
}
"""


def patch_backend(s):
    s = once(s, "mon_sni_src: 'custom', mon_sni_max: '6',", "mon_sni_src: 'custom', mon_sni_max: '3', mon_sni: '',", 'DEF')
    s = once(s, "function cmd_domainrun() {\n", DHIST + "function cmd_domainrun() {\n", 'dhist funcs')
    s = once(s, "let sni_src = index(['custom', 'hp', 'both'], C.mon_sni_src) >= 0 ? C.mon_sni_src : 'custom', sni_max = int(bnum(C.mon_sni_max, 1, 20, 6));",
             "let sni_src = index(['custom', 'hp', 'both'], C.mon_sni_src) >= 0 ? C.mon_sni_src : 'custom', sni_max = int(bnum(C.mon_sni_max, 1, 20, 3));\n"
             "\t/* v11.18.12：「实时监测 SNI（指定）」填了就只用它们 */\n"
             "\tlet sni_fixed = [];\n"
             "\tfor (let h in split(replace(replace('' + (C.mon_sni || ''), '，', ' '), /[' \\t,;]+/g, ' '), ' ')) { h = lc(trim(h)); if (domain_valid(h) && index(sni_fixed, h) < 0) push(sni_fixed, h); }\n"
             "\tif (length(sni_fixed)) sni_src = 'fixed';", 'fixed parse')
    s = once(s, "\t\tif (sni_src == 'hp') src = length(hp) ? hp : fallback_hosts;\n",
             "\t\tif (sni_src == 'fixed') src = sni_fixed;\n\t\telse if (sni_src == 'hp') src = length(hp) ? hp : fallback_hosts;\n", 'fixed src')
    s = once(s, "(sni_src == 'hp' ? '节点 SNI' : sni_src == 'both' ? '自定义 + 节点 SNI' : '自定义 SNI')",
             "(sni_src == 'fixed' ? '指定 SNI' : sni_src == 'hp' ? '节点 SNI' : sni_src == 'both' ? '自定义 + 节点 SNI' : '自定义 SNI')", 'reason')
    s = once(s, "\t\t\tlet hs = length(fallback_hosts) ? slice(fallback_hosts, 0, sni_max) : all_hosts;\n",
             "\t\t\tlet hs = length(sni_fixed) ? slice(sni_fixed, 0, sni_max) : length(fallback_hosts) ? slice(fallback_hosts, 0, sni_max) : all_hosts;\n", 'pool hs')
    s = once(s, "\t\tsort(j.rows, (a, b) => ((a.state == 'pass' ? 0 : 1) - (b.state == 'pass' ? 0 : 1)) || ((a.ms ?? 99999) - (b.ms ?? 99999)));\n\t}\n",
             "\t\tsort(j.rows, (a, b) => ((a.state == 'pass' ? 0 : 1) - (b.state == 'pass' ? 0 : 1)) || ((a.ms ?? 99999) - (b.ms ?? 99999)));\n"
             "\t\ttry { dhist_record(j); } catch (e) {}\n\t}\n", 'record')
    s = once(s, "\tj.streak = streak_load(); j.heal = heal_read();\n", "\tj.streak = streak_load(); j.heal = heal_read(); j.hist = dhist_load();\n", 'live hist')
    s = once(s, "hpmap: hpmap, ssrc: C.mon_sni_src, smax: C.mon_sni_max,", "hpmap: hpmap, ssrc: C.mon_sni_src, smax: C.mon_sni_max, sfix: C.mon_sni,", 'config key')
    return s


def patch_ui(s):
    s = once(s, "'mon_sni_src', 'mon_sni_max', ", "'mon_sni_src', 'mon_sni', 'mon_sni_max', ", 'group')
    s = once(s, "\t\to = s.taboption('adv', form.Value, 'mon_sni_max', '每 IP 最多测几个 SNI', '默认 6。",
             "\t\to = s.taboption('adv', form.Value, 'mon_sni', '实时监测 SNI（指定，可填多个）', '填了就只用这些域名做实时监测的 TLS SNI / Host（例如 lho.mao88.eu.org），优先于上面的来源；留空则按上面的来源取前几个。必须是解析到 Cloudflare、能走 /cdn-cgi/trace 的域名：www.google.com / gstatic / youtube 的 generate_204 不在 Cloudflare 上，直连 CF IP 测不了（那是 HomeProxy 页「经节点」测速的用途）。');\n"
             "\t\to.placeholder = 'lho.mao88.eu.org';\n"
             "\t\to = s.taboption('adv', form.Value, 'mon_sni_max', '每 IP 最多测几个 SNI', '默认 3。", 'form')
    s = once(s, "\t\to.datatype = 'range(1,20)'; o.default = '6';\n", "\t\to.datatype = 'range(1,20)'; o.default = '3';\n", 'form default')
    s = once(s, """                    E('span',{},!d.checked?'待实测':passed>0?('✓ 真连接可用 '+passed+'/'+total+(best!=null?' · 最快 '+best+' ms':'')):(total?'✗ 0/'+total+' 通过':'无在用 IP')),""",
             """                    E('div',{'class':'cfip-dom-lat'},!d.checked?[E('b',{'class':'cfip-dim'},'待实测')]:best!=null?[E('b',{'class':lvlOf(best)},String(Math.round(best))),E('i',{},' ms'),E('em',{},' · 通 '+passed+'/'+total)]:[E('b',{'class':'cfip-down'},total?'不通':'无在用 IP'),E('em',{},total?' · 0/'+total:'')]),
                    sampleDots(((data.hist||{})[d.name])||[]),""", 'card lat')
    s = once(s, ".cfip-page .cfip-grp > summary { display:flex !important; justify-content:space-between; width:100%; box-sizing:border-box; }\\n",
             ".cfip-page .cfip-grp > summary { display:flex !important; justify-content:space-between; width:100%; box-sizing:border-box; }\\n"
             ".cfip-page .cfip-domain-card .cfip-dom-lat { line-height:1.25; margin:4px 0 2px; }\\n"
             ".cfip-page .cfip-domain-card .cfip-dom-lat b { font-size:26px; font-weight:800; }\\n"
             ".cfip-page .cfip-domain-card .cfip-dom-lat b.good { color:#1f9d55; } .cfip-page .cfip-domain-card .cfip-dom-lat b.mid { color:#d99530; } .cfip-page .cfip-domain-card .cfip-dom-lat b.bad { color:#e0484d; } .cfip-page .cfip-domain-card .cfip-dom-lat b.cfip-down { color:#e0484d; font-size:20px; } .cfip-page .cfip-domain-card .cfip-dom-lat b.cfip-dim { color:#8a97a6; font-size:18px; }\\n"
             ".cfip-page .cfip-domain-card .cfip-dom-lat i, .cfip-page .cfip-domain-card .cfip-dom-lat em { font-style:normal; font-size:13px; font-weight:650; color:#5c6b7a; }\\n"
             ".cfip-page .cfip-domain-card .cfip-sample-dots { display:flex; gap:5px; margin:2px 0 4px; }\\n"
             ".cfip-page .cfip-domain-card .cfip-sample-dot { width:11px; height:11px; }\\n", 'css')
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
    inst = inst.replace(OLD_VER, NEW_VER).replace('v11.18.11', 'v11.18.12')
    path.write_text(inst, encoding='utf-8')
    print('已生成 ' + NEW_VER + ' → ' + str(path))


if __name__ == '__main__':
    main()
