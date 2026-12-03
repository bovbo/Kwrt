"""Runtime compatibility, bounded multi-host validation and explicit speed provenance."""
from pathlib import Path

HERE = Path(__file__).resolve().parent


def once(s, old, new):
    if s.count(old) != 1:
        raise ValueError(f'Runtime anchor count {s.count(old)}: {old[:100]!r}')
    return s.replace(old, new, 1)


def patch_runtime(s):
    start = s.index('function hosts_ok(C, e) {')
    end = s.index('/* ---------- 外部优选源', start)
    s = s[:start] + (HERE / 'hosts_verify.uc').read_text() + '\n' + s[end:]
    s = once(s, '\t\t\thosts_prefetch(C, eligible);',
             '\t\t\t/* Verify a bounded shortlist, preserving every configured Host requirement. */\n'
             '\t\t\teligible = filter(eligible, (e) => !exists(S.hostok || {}, e.ip) || S.hostok[e.ip]);\n'
             '\t\t\teligible = div16_pick(eligible, int(F.need * 2));\n'
             '\t\t\thosts_prefetch(C, eligible);')
    s = once(s, '\tlet rc = system(cmd, tmo * 1000);',
             '\tif (S.fdl) {\n'
             '\t\tlet left = S.fdl - time();\n'
             '\t\tif (left <= 0) return 124;\n'
             '\t\ttmo = int(min2(tmo, left));\n'
             '\t}\n'
             '\tlet rc = system(cmd, tmo * 1000);')
    s = once(s,
             "\tlog(sprintf('  阶段统计：TCP %d/%d → TLS %d → 下载 %d', tcpn, tested, tlsn, speedn));",
             "\tlog(sprintf('  mcis 初筛：返回 %d 条，严格校验通过 %d 条，下载成功 %d 条（非连接数、非 MB）', tested, length(alive), speedn));")
    s = once(s, '存活 %d，终测成功 %d，最高 %.2f MB/s', '严格校验通过 %d，初筛下载合格 %d，初筛最高 %.2f MB/s')
    s = s.replace('复测(在用)', 'mcis 初筛复测(在用)').replace('复测(池)', 'mcis 初筛复测(池)').replace('  备用复测 %s', '  mcis 初筛复测 %s')
    s = s.replace('网段记忆只由真实 WS/PING 通过且延迟达标的样本刷新', '网段记忆由 mcis 严格校验通过且延迟达标的样本刷新')
    s = s.replace('机房代码只有阶段二 101 响应才可获得', '机房代码来自 mcis 的真实边缘校验响应')
    s = once(s,
             'mcis: ci.ver, scanner: ci.ver, tier: tier,',
             "mcis: ci.ver, scanner: ci.ver, speed_schema: 2, speed_cap_mbps: bnum(C.sp_cap, 1, 100000, 150), tier: tier,")
    s = once(s,
             "speed_source: e.speed_source || 'mcis', steady: e.steady || null,",
             "speed_source: e.speed_source || 'mcis', mcis_mbps: e.speed_source == 'curl-steady' ? e.mcis_mbps : (e.cached ? null : e.mbps), initial_mbps: e.initial_mbps, initial_cached: !!e.initial_cached, steady: e.steady || null, selected: exists(sel, e.ip),")
    s = once(s,
             "\tlog('  说明：带标记那一行的出口 IP 是你自己宽带的 IPv6（240e/2408/2409 等开头）就是直连；IPv6 机房由运营商的 IPv6 国际线路决定，常和 IPv4 不同（例如电信 IPv6 常落 FRA），这不是走了代理');",
             "\tlog('  IPv6 自检仅针对一个目标；超时不能单独证明 fwmark 被拦，也不能证明 IPv6 整体不可用。请结合出口地址、路由和后续实际 IPv6 探测判断。');")
    s = once(s,
             "\tlet totdl = L.dl;",
             "\tfor (let fam in ['v4', 'v6']) log(sprintf('最终入选[%s]：%s（仍需完成 DNS 写入；DNS 快照中的沿用记录不等于本轮入选）', fam, join(', ', map(chosen[fam] || [], (e) => e.ip))));\n\tlet totdl = L.dl;")
    # Safety fixes apply to the existing sync path, with actual post-write readback.
    start = s.index('function syncdns(')
    end = s.index('/* ---------- 主流程', start)
    s = s[:start] + (HERE / 'dns_sync.uc').read_text() + '\n' + s[end:]
    s = once(s, 'function netmem_load() {', (HERE / 'scan_memory.uc').read_text() + '\nfunction netmem_load() {')
    s = once(s, '\tlet C = loadcfg();\n\tC._skip_speed', '\tlet C = loadcfg();\n\tscanmem_init(C);\n\tC._skip_speed')
    s = once(s, '\treturn map(a, (x) => x.prefix);', '\treturn scanmem_order(fam, map(a, (x) => x.prefix));')
    s = once(s, '\tnetmem_touch_batch(fam, alive);', '\tif (nsamp != 1) {\n\t\tnetmem_touch_batch(fam, alive);\n\t\tif (rc == 0) scanmem_note(fam, prefix, ns, length(alive));\n\t}')
    s = once(s, '\tlet totdl = L.dl;', '\tscanmem_save();\n\tlet totdl = L.dl;')
    s = once(s, 'prefixes: slice(prefixes, 0, 40), netmem: netmem',
             'prefixes: slice(prefixes, 0, 100), netmem: netmem, scan_yield: map(keys(S.scanrows || {}), (k) => S.scanrows[k])')
    s = once(s, "selected: exists(sel, e.ip),", "selected: exists(sel, e.ip), confirm_failed: !!e.confirm_failed,")
    s = s.replace('入选前再逐个验证其余 ', '入选前按域名批量验证其余 ')
    s = s.replace('按稳态下载速度', '按终测综合评分与网段分散')
    s = once(s, "let raw = readfile(NETMEM), j = null,", "let raw = S.scanprofile ? sprintf('%J', { items: S.scanmem.profiles[S.scanprofile].netmem || [] }) : readfile(NETMEM), j = null,")
    s = s.replace('writefile(NETMEM, sprintf(', 'netmem_write(sprintf(')
    s = once(s, 'for (let ip in inc) if (!exists(pool, ip) || !pool[ip].inc) push(need_re, ip);',
             'for (let ip in inc) if (!exists(rt, ip) && (!exists(pool, ip) || !pool[ip].inc)) push(need_re, ip);')
    s = s.replace("let e = retest(C, F.name, ip, hist);", "rt[ip] = true; let e = retest(C, F.name, ip, hist);")
    s = once(s, 'if (exists(pool, m.ip) && pool[m.ip].inc) continue;', 'if (exists(rt, m.ip) || (exists(pool, m.ip) && pool[m.ip].inc)) continue;')
    s = once(s, 'if (exists(pool, m.ip)) continue;', 'if (exists(pool, m.ip) || exists(rt, m.ip)) continue;')
    s = once(s, "\t\t\t\tlog(sprintf('  %s 采样 %d，严格校验通过 %d，初筛下载合格 %d，初筛最高 %.2f MB/s（累计下载 %.0f MB 流量）', pf, r.sampled, length(r.alive), length(r.out), best / 8.0, S.dl / 1e6));",
             "\t\t\t\tlog(sprintf('  %s 采样 %d，严格校验通过 %d，初筛下载合格 %d，初筛最高 %.2f MB/s（累计下载 %.0f MB 流量）', pf, r.sampled, length(r.alive), length(r.out), best / 8.0, S.dl / 1e6));\n"
             "\t\t\t\tlet ready_count = length(filter(map(keys(pool), (k) => pool[k]), (e) => e.fam == F.name && e.mbps >= minspd));\n"
             "\t\t\t\tif (ready_count >= F.need) { log(sprintf('  初筛候选已足 %d/%d，停止追加网段；仍需全域名校验和 curl 终测', ready_count, F.need)); break; }")
    s = once(s, '\t\tlet cand = layer1(C, F.name, F.ranges);',
             "\t\tlet recent = filter(map(keys(S.scanrows || {}), (k) => S.scanrows[k]), (x) => x.fam == F.name && time() - x.updated < 21600 && x.passed >= 2 && x.passed * 1.0 / x.sampled >= 0.1);\n"
             "\t\tlet memory_first = length(recent) >= 4;\n"
             "\t\tlet cand = [];\n"
             "\t\tif (memory_first) log('  至少 4 个网段在 6 小时内随机采样命中良好：先复用网段记忆，不足时自动补跑第一层');\n"
             "\t\telse cand = layer1(C, F.name, F.ranges);")
    s = once(s, '\t\t\tif (round > int(num(C.l3_rounds, 2))) break;',
             "\t\t\tif (memory_first && time() < S.fdl && !dl_over(famcap)) {\n"
             "\t\t\t\tmemory_first = false; let fallback_t = time();\n"
             "\t\t\t\tlog('  记忆网段未补足，自动补跑第一层寻找新网段');\n"
             "\t\t\t\tlet fresh = layer1(C, F.name, F.ranges);\n"
             "\t\t\t\tpush(stages, { name: F.name + ' 记忆不足补跑第一层', sec: elapsed(fallback_t) });\n"
             "\t\t\t\tqueue = map(filter(slice(fresh, 0, int(num(C.l1_subnets, 10))), (x) => !tried[x.prefix]), (x) => x.prefix);\n"
             "\t\t\t\tif (length(queue)) { round = 0; continue; }\n"
             "\t\t\t}\n"
             "\t\t\tif (round > int(num(C.l3_rounds, 2))) break;")
    s = once(s, 'function syncdns(', (HERE / 'dns_allocate.uc').read_text() + '\nfunction syncdns(')
    s = once(s, 'let lists = deal(pick, length(F.doms), F.count);', 'let lists = deal_owned(pick, F.doms, F.count, F.name);\n\t\tchosen[F.name] = [];\n\t\tfor (let group in lists) for (let e in group) push(chosen[F.name], e);')
    s = once(s, "\tS.current_dns = {};", "\tS.current_dns = {}; S.ownership_unknown = {};")
    s = s.replace('S.current_dns[t.name][fam] = d;', 'S.current_dns[t.name][fam] = d;\n\t\t\tif (!d.ok) S.ownership_unknown[fam] = true;')
    s = once(s, "let keep = filter(split(m6, '\\n'), (l) => index(l, '标记') >= 0 && index(l, '套接字') < 0);",
             "let keep = filter(split(m6, '\\n'), (l) => index(l, '标记') >= 0 && index(l, '套接字') < 0 && index(l, '结论') < 0);")
    s = s.replace('Zone OK，DNS 可读写', 'Zone OK，DNS 读取通过（写权限在实际写入时确认）')
    s = once(s, 'used: exists(sel, e.ip) || exists(inuse, e.ip)', 'used: exists(inuse, e.ip)')
    return s
