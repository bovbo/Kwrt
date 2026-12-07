#!/usr/bin/env python3
"""CF 优选 IP v11.18.13：在 v11.18.12 安装包（../cfip-install.sh）上叠加，原地重写安装包。

用法：python3 patch_v18_13.py [cfip-install.sh]（已是 v11.18.13 时自动跳过）

1. 去掉「快照」「在用快照」「实时解析」等说法，统一改成通俗的「DNS 记录」「本机查到」「上轮保留」。
2. 实时监测统计按 IP 算：「DNS 记录共 N 个不同 IP（IPv4 a / IPv6 b），通 x 个」，路由器查到但不在记录里的旧 IP 单独一句；
   不再把结果文件池里「没写进 DNS」的 IP 混进来（以前 58 个 = 记录 + 旧缓存 + 池 IP）。
3. 监测说明（每几分钟 / 连续几轮）按当前保存的设置显示，不再沿用上一轮的旧值。
4. 设置页长说明自动换行（以前一行显示不下被截断）；「实时监测 SNI（指定）」输入框的灰色示例字改为「留空 = …」，避免误以为已填写。
"""
import base64
import io
import re
import sys
import tarfile
from pathlib import Path

OLD_VER = 'v11.18.12-2026.12.07'
NEW_VER = 'v11.18.13-2026.12.07'


def once(s, a, b, what):
    n = s.count(a)
    if n != 1:
        raise SystemExit('锚点数量 %d（%s）：%s' % (n, what, a[:100]))
    return s.replace(a, b, 1)



def rep_all(s, pairs, what):
    for a, b in pairs:
        if a not in s:
            raise SystemExit('找不到（%s）：%s' % (what, a[:80]))
        s = s.replace(a, b)
    return s


def patch_backend(s):
    s = rep_all(s, [
        ("? ('在用快照 ' + length(written) + ' 个 / 实时解析 ' + length(answers) + ' 个 · ' + (sni_src == 'fixed' ? '指定 SNI' : sni_src == 'hp' ? '节点 SNI' : sni_src == 'both' ? '自定义 + 节点 SNI' : '自定义 SNI') + '：' + join('、', dom_hosts))",
         "? ('DNS 记录 ' + length(written) + ' 个 · 本机查到 ' + length(answers) + ' 个 · 测试 SNI（' + (sni_src == 'fixed' ? '指定' : sni_src == 'hp' ? '节点' : sni_src == 'both' ? '自定义 + 节点' : '自定义') + '）：' + join('、', dom_hosts))"),
        ("'DNS写入+解析生效' : 'DNS快照在用'", "'DNS 记录（已生效）' : 'DNS 记录'"),
        ("ip_sources[ip] = '实时DNS解析';", "ip_sources[ip] = '本机查到（不在记录里，多为旧缓存）';"),
        ("'DNS 查询超时且无写入快照' : '尚无写入快照或可解析 A/AAAA 记录'", "'DNS 查询超时，也没有 DNS 记录' : '还没有 DNS 记录（先跑一次优选写入 DNS）'"),
        ("j.stage = '正在对全部 ' + j.target_total + ' 个写入 DNS 的在用 IP 执行 TCP + 真实 SNI TLS + /cdn-cgi/trace 真连接实测…';",
         "j.stage = '正在测试 ' + j.target_total + ' 个 IP（直连 TCP + TLS + /cdn-cgi/trace，不走代理）…';"),
        ("（仍需完成 DNS 写入；DNS 快照中的沿用记录不等于本轮入选）", "（还要写入 DNS；DNS 记录里上轮保留的旧 IP 不算本轮入选）"),
    ], 'backend text')
    s = once(s, "\tfor (let ip in pool_used) {\n", "\t/* v11.18.13：不在 DNS 记录里的池 IP 不再测（以前混进统计，数字对不上） */\n\tfor (let ip in []) {\n", 'pool extra')
    s = once(s, "\tj.stage = sprintf('实测完成：共测 %d 个优选域名、%d 个写入 DNS 的在用 IP（%d/%d 组真连接通过）', j.domain_total, j.target_total, pass_cnt, length(j.rows || []));\n",
             """	{
		/* v11.18.13：按 IP 统计；同一个 IP 被几个域名共用只算一次 */
		let recs = {}, ipass = {}, a4 = 0, a6 = 0, ex = 0, exp = 0, recp = 0;
		for (let d in j.domains || []) for (let ip in d.written || []) recs[ip] = true;
		for (let r in j.rows || []) if (r.state == 'pass') ipass[r.ip] = true;
		for (let ip in keys(recs)) { if (index(ip, ':') >= 0) a6++; else a4++; if (ipass[ip]) recp++; }
		for (let ip in keys(ip_domains)) if (!recs[ip]) { ex++; if (ipass[ip]) exp++; }
		j.counts = { rec: a4 + a6, v4: a4, v6: a6, pass: recp, extra: ex, extra_pass: exp };
		j.stage = sprintf('测完：%d 个优选域名，DNS 记录共 %d 个不同 IP（IPv4 %d / IPv6 %d），通 %d 个', j.domain_total, a4 + a6, a4, a6, recp) +
			(ex ? sprintf('；另有 %d 个是路由器查到、但不在记录里的旧 IP（通 %d 个）', ex, exp) : '') + '。几个域名共用的 IP 只算一次。';
	}
""", 'stage')
    s = once(s, """	let j = domain_read();
	if (j.config_key && j.config_key != domain_config_key(loadcfg())) {
		j.notice = '配置或 DNS 快照已更新，点击「实测全部 DNS 在用 IP 真连接」刷新最新状态';
	}""", """	let j = domain_read(), LC = loadcfg();
	if (j.config_key && j.config_key != domain_config_key(LC)) {
		j.notice = '设置或 DNS 记录有变化，点「实测全部 DNS 在用 IP 真连接」看最新结果';
	}
	/* v11.18.13：监测说明按当前保存的设置显示 */
	if (type(j.mon) != 'object') j.mon = {};
	j.mon.on = flag(LC.mon_on, true); j.mon.interval = int(bnum(LC.mon_interval, 3, 120, 10)); j.mon.fail_n = int(bnum(LC.mon_fail_n, 2, 50, 5));
	j.mon.heal_on = flag(LC.heal_on, true); j.mon.auto = j.mon.heal_on && is_enabled(LC);""", 'live mon')
    return s


def patch_ui(s):
    s = rep_all(s, [
        ("'DNS 快照在用 / 沿用'", "'在 DNS 记录里（上轮保留）'"),
        ("'本轮入选 · DNS 快照在用'", "'本轮入选 · 在 DNS 记录里'"),
        ("/DNS 快照在用|沿用/", "/在 DNS 记录里|沿用|上轮保留/"),
        ("'写入 DNS 快照：'", "'Cloudflare 上的 DNS 记录：'"),
        ("' ｜ 本机实时解析：'", "' ｜ 路由器现在查到的：'"),
        ("'DNS 记录快照 · 含沿用记录'", "'DNS 记录（含上轮保留的）'"),
        ("5 分钟窗口快照 ", "5 分钟内 "),
        ("冷却剩余快照 ", "冷却还剩 "),
        ("· 快照在用 ", "· 在 DNS 记录里 "),
        ("的快照，不是实时 DNS 查询", "的结果，不是实时 DNS 查询"),
        ("以下是本次结果快照，", "以下是本次结果，"),
        ("'DNS写入 '+(d.written||[]).length+' · 实时解析 '+(d.addresses||[]).length+' · SNI '", "'DNS 记录 '+(d.written||[]).length+' · 本机查到 '+(d.addresses||[]).length+' · SNI '"),
        ("o.placeholder = 'lho.mao88.eu.org';", "o.placeholder = '留空 = 按上面的来源取前几个';"),
    ], 'ui text')
    s = s.replace('DNS 快照在用', '在 DNS 记录里').replace('DNS 快照', 'DNS 记录')
    a = s.index("'直接提取全部优选域名的「DNS 写入快照在用 IP + 本机实时解析 IP」")
    b = s.index("一次测完不轮转。'", a) + len("一次测完不轮转。'")
    s = s[:a] + "'测试每个优选域名的 IP：Cloudflare 上的 DNS 记录，加上路由器现在查到的（不在记录里的多为旧缓存）。用下面的测试 SNI 直连（不走代理）做 TCP + TLS + /cdn-cgi/trace 真连接，卡片显示最快延迟和最近 8 轮结果。'" + s[b:]
    if '快照' in s:
        import re
        raise SystemExit('main.js 仍有「快照」：' + repr(re.findall('.{0,20}快照.{0,20}', s)[:5]))
    s = once(s, ".cfip-page .cfip-domain-card .cfip-dom-lat { line-height:1.25; margin:4px 0 2px; }\\n",
             ".cfip-page .cfip-domain-card .cfip-dom-lat { line-height:1.25; margin:4px 0 2px; }\\n"
             ".cfip-page .cfip-form-v2 .cbi-value { flex-wrap:wrap; }\\n"
             ".cfip-page .cfip-form-v2 .cbi-value-field { min-width:0 !important; max-width:100% !important; flex:1 1 0; white-space:normal !important; }\\n"
             ".cfip-page .cfip-form-v2 .cbi-value-description { white-space:normal !important; overflow-wrap:anywhere; word-break:break-word; text-overflow:clip !important; overflow:visible !important; max-width:100% !important; }\\n", 'css wrap')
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
    inst = inst.replace(OLD_VER, NEW_VER).replace('v11.18.12', 'v11.18.13')
    path.write_text(inst, encoding='utf-8')
    print('已生成 ' + NEW_VER + ' → ' + str(path))


if __name__ == '__main__':
    main()
