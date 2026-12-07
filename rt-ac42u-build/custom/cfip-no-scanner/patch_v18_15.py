#!/usr/bin/env python3
"""CF 优选 IP v11.18.15：在 v11.18.14 安装包（../cfip-install.sh）上叠加，原地重写安装包。

用法：python3 patch_v18_15.py [cfip-install.sh]（已是 v11.18.15 时自动跳过）

修「mcis 初筛：严格校验通过 1 条，下载成功 1 条」紧接着「外部源 …：未通过（无结果返回）」：
- 真正原因：机房白名单。mcis 测通、下载也成功后才按机房筛，美国等外部源 IP 落在 LAX/SJC 等机房被丢掉，
  但日志先打印「通过」、丢弃时又不写原因，只剩「无结果返回」；而且还会重测一次，白白多下载一遍。
- 外部源存活探测阶段就按机房白名单筛掉（不再拿去下载测速），日志单独写「机房不在白名单 n 个（LAX、SJC…）」。
- mcis 那行改成筛完机房之后再打印，直白写清：「测 1 个：连通 1 个，下载成功 1 个；机房 LAX 不在白名单，丢弃」。
- 被机房筛掉 / 自定义域名连不通时写出具体原因，且不再重测；「无结果返回」改为「没拿到结果（mcis 没给原因）」。
"""
import base64
import io
import re
import sys
import tarfile
from pathlib import Path

OLD_VER = 'v11.18.14-2026.12.07'
NEW_VER = 'v11.18.15-2026.12.07'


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


def rep_all(s, pairs, what):
    for a, b in pairs:
        if a not in s:
            raise SystemExit('找不到（%s）：%s' % (what, a[:80]))
        s = s.replace(a, b)
    return s


def patch_backend(s):
    # 1. layer2：日志移到机房筛选之后，写清原因
    s = once(s, "\tlog(sprintf('  mcis 初筛：返回 %d 条，严格校验通过 %d 条，下载成功 %d 条（非连接数、非 MB）', tested, length(alive), speedn));\n", "", 'l2 log old')
    s = once(s, """		alive = filter(alive, allow); out = filter(out, allow);
	}
	if (!opt.nodl && !speedoff && dl_url_ok(C) && flag(C.dl_guard, true)) {""",
"""		/* v11.18.15：记下被机房规则筛掉的，写清原因 */
		let gone = {};
		for (let x in alive) if (!allow(x)) gone[uc(x.colo || '') || '未知'] = true;
		let cfn = length(filter(alive, (x) => !allow(x)));
		alive = filter(alive, allow); out = filter(out, allow);
		if (cfn) {
			L2C.n = cfn;
			L2C.codes = join('、', slice(keys(gone), 0, 6));
			if (!length(alive)) S.why = '机房 ' + L2C.codes + (cm.mode == 'include' ? ' 不在机房白名单' : ' 在机房黑名单') + '，丢弃';
		}
	}
	{
		let msg = !tested ? sprintf('  mcis 测 %d 个：没有返回结果（超时或连不上）', ns)
			: sprintf('  mcis 测 %d 个：连通（TCP+TLS+trace）%d 个，下载测速成功 %d 个', tested, length(alive) + L2C.n, speedn);
		if (L2C.n) msg += sprintf('；其中 %d 个机房（%s）%s，丢弃', L2C.n, L2C.codes, cm.mode == 'include' ? '不在白名单' : '在黑名单');
		else if (tested && length(alive) < tested && S.why) msg += '；没通过的原因：' + S.why;
		if (!opt.quiet) log(msg);
		L2C.n = 0; L2C.codes = '';
	}
	if (!opt.nodl && !speedoff && dl_url_ok(C) && flag(C.dl_guard, true)) {""", 'l2 colo')
    s = once(s, "function layer2(C, fam, prefix, nsamp, opt) {\n",
             "const L2C = { n: 0, codes: '' };\nfunction layer2(C, fam, prefix, nsamp, opt) {\n", 'L2C')
    s = once(s, "\t\tif (r.ok != 'true') { S.why = '阶段校验失败：' + (r.error || ('HTTP ' + r.status)); continue; }",
             "\t\tif (r.ok != 'true') { S.why = '连通校验没过：' + (r.error || ('HTTP ' + r.status)); continue; }", 'why ok')
    # 2. retest：机房被筛 / 下载超时 不再重测
    s = once(s, "\tif (!length(r.out) && !S.blocked && index(S.why || '', 'timeout') < 0) {",
             "\tif (!length(r.out) && !S.blocked && index(S.why || '', 'timeout') < 0 && index(S.why || '', '机房') < 0) {", 'no retry')
    # 3. 外部源存活探测阶段就按机房筛
    s = once(s, "\t\tfor (let r in filter(readcsv(f), (r) => r.ok == 'true')) if (!exists(alive, r.ip)) alive[r.ip] = { ip: r.ip, ms: num(r.score_ms, 99999), colo: r.colo || '' };\n",
             "\t\tfor (let r in filter(readcsv(f), (r) => r.ok == 'true')) {\n"
             "\t\t\tif (exists(alive, r.ip)) continue;\n"
             "\t\t\tif (!colo_allowed(C, { colo: r.colo || '' })) { cbad[r.ip] = uc(r.colo || '') || '未知'; continue; }   /* v11.18.15：机房不符合就不拿去下载测速 */\n"
             "\t\t\talive[r.ip] = { ip: r.ip, ms: num(r.score_ms, 99999), colo: r.colo || '' };\n"
             "\t\t}\n", 'ext colo')
    s = once(s, "\tlet alive = {}, probed = {};\n\tfor (let off = 0; off < length(list); off += BATCH) {",
             "\tlet alive = {}, probed = {}, cbad = {};\n\tfor (let off = 0; off < length(list); off += BATCH) {", 'cbad decl')
    s = once(s, "\tlet nbad = length(keys(probed)) - length(al);\n",
             "\tlet ncolo = length(keys(cbad)), nbad = length(keys(probed)) - length(al) - ncolo;\n", 'nbad')
    s = once(s, "\tif (nbad > 0) log(sprintf('  外部源[%s]：%d 个 IP 连不上/校验不过，已从临时 IP 池删除', fam, nbad));\n",
             "\tif (nbad > 0) log(sprintf('  外部源[%s]：%d 个 IP 连不上 / 连通校验没过，已从临时 IP 池删除', fam, nbad));\n"
             "\tif (ncolo > 0) { let cc = {}; for (let ip in keys(cbad)) cc[cbad[ip]] = (cc[cbad[ip]] || 0) + 1;\n"
             "\t\tlog(sprintf('  外部源[%s]：%d 个 IP 能连通，但机房不符合机房设置（%s），不做下载测速', fam, ncolo, join('、', map(slice(sort(keys(cc), (a, b) => cc[b] - cc[a]), 0, 8), (k) => k + ' ' + cc[k] + ' 个')))); }\n", 'ext colo log')
    s = once(s, "存活（含严格校验/机房筛选）%d 个，用时 %d 秒', fam, length(list), length(keys(probed)), length(al), time() - t0));",
             "能连通且机房符合 %d 个，用时 %d 秒', fam, length(list), length(keys(probed)), length(al), time() - t0));", 'ext summary')
    s = once(s, "\t\tif (e && !hosts_ok(C, e)) e = null;\n\t\tlet lowe = null;",
             "\t\tif (e && !hosts_ok(C, e)) { e = null; S.why = '用你的自定义域名（真实 SNI）连不通'; }\n\t\tlet lowe = null;", 'hosts why')
    s = s.replace("S.why || '无结果返回'", "S.why || '没拿到结果（mcis 没给原因）'")
    s = s.replace("采样 %d，严格校验通过 %d，初筛下载合格 %d", "采样 %d，连通 %d，初筛下载合格 %d")
    if '无结果返回' in s:
        raise SystemExit('还有「无结果返回」')
    return s


def patch_ui(s):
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
    inst = inst.replace(OLD_VER, NEW_VER).replace('v11.18.14', 'v11.18.15')
    path.write_text(inst, encoding='utf-8')
    print('已生成 ' + NEW_VER + ' → ' + str(path))


if __name__ == '__main__':
    main()
