"""Anchor-checked integration of final-only curl throughput measurement."""
from pathlib import Path
from runtime_patch import patch_runtime
from ui_patch import patch_ui_layout
from live_patch import patch_live, patch_live_ui

HERE = Path(__file__).resolve().parent
from release_meta import VERSION, DISPLAY_NAME


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError(f'Expected one anchor: {old[:100]!r}')
    return text.replace(old, new, 1)


def patch_main(text):
    # ucode function declarations are lexical, not JavaScript-style hoisted.
    # Resolve all three dnsread dependencies before compiling its closure.
    start = text.index('/* Cloudflare DNS 回读：')
    end = text.index('/* 网段记忆：', start)
    dnsread = text[start:end]
    if dnsread.count('function dnsread(C, t, fam) {') != 1:
        raise ValueError('Unexpected DNS read block')
    text = text[:start] + text[end:]
    text = replace_once(text, 'function resolvezone(C, accts, t) {',
                        dnsread + 'function resolvezone(C, accts, t) {')
    for dependency in ('cf_req', 'cferr', 'acctcc'):
        if text.index('function ' + dependency + '(') > text.index('function dnsread('):
            raise ValueError('dnsread dependency declared too late: ' + dependency)
    text = replace_once(text, 'const BIN   =', "const VERSION = '" + VERSION + "';\n\nconst BIN   =")
    text = replace_once(text, "print('cfip-backend: v11.16.8-2026-12-02\\n');",
                        "print('cfip-backend: ' + VERSION + '\\n');")
    text = replace_once(text, "log('===== 开始优选（cfip v11.17.0）=====');",
                        "log('===== 开始优选（CF 优选 IP [' + VERSION + ']）=====');")
    text = replace_once(text,
        '不再内置独立探测器（功能已合并进 mcis），零 Worker 模式为默认（不发起任何 WS/Worker 请求）。',
        'mcis 唯一扫描器；curl 仅补做终选稳态下载与受控增强校验，零 Worker 为默认模式。')
    text = replace_once(text, 'function hosts_ok(C, e) {', (HERE / 'steady-main.uc').read_text() + 'function hosts_ok(C, e) {')
    text = replace_once(text,
        '\t\tlet famcap = (maxdl - L.dl) * 1.0 / (nf - fi);',
        '\t\tlet steadycap = (maxdl - L.dl) * 1.0 / (nf - fi);\n'
        '\t\t/* Reserve 65% of each family payload budget for final curl measurements. */\n'
        '\t\tlet famcap = C._skip_speed ? steadycap : steadycap * 0.35;')
    text = replace_once(text,
        '\t\tS.extdl = time() + int(share * 0.3);',
        '\t\tlet steadydeadline = S.fdl;\n'
        '\t\tif (!C._skip_speed) {\n'
        '\t\t\tlet slots = F.need * 2;\n'
        '\t\t\tlet seconds = (bnum(C.speed_warmup_ms, 0, 9000, 1000) + bnum(C.speed_duration_ms, 1000, 10000, 6000)) / 1000 + 4;\n'
        '\t\t\tS.fdl -= int(min2(share * 0.4, slots * seconds + 5));\n'
        '\t\t}\n'
        '\t\tS.extdl = time() + int((S.fdl - time()) * 0.3);')
    text = replace_once(text,
        '\t\tlet pk = colo_pick(ch.pick, ccap, length(ch.pick));',
        '\t\tS.fdl = steadydeadline;\n'
        '\t\tch.pick = steady_final(C, F.name, ch.pick, F.need, steadycap);\n'
        '\t\tlet pk = colo_pick(ch.pick, ccap, length(ch.pick));')
    text = replace_once(text, "ver: 'v11.16.10+v11.17.0-mcis',", "ver: VERSION,")
    text = replace_once(text,
        'mbps: e.mbps, ms: e.ms, tls: e.tls, ttfb: e.ttfb, tcp: e.tcp, stab: e.stab, runs: e.runs, cached: e.cached ? true : false,',
        "mbps: e.mbps, speed_source: e.speed_source || 'mcis', steady: e.steady || null, ms: e.ms, tls: e.tls, ttfb: e.ttfb, tcp: e.tcp, stab: e.stab, runs: e.runs, cached: e.cached ? true : false,")
    return patch_live(patch_runtime(text))


def patch_ui(text):
    text = replace_once(text,
        "'每个 IP 每次测速稳态载荷上限（MB）'",
        "'每个终选 IP 载荷上限（MB，含预热）'")
    text = replace_once(text,
        '仍执行 TCP、完整 TLS、WS 101 与 PING/PONG；不发起下载，最终只按真实连接延迟排序，速度显示 —。',
        '仍由 mcis 执行 TCP/TLS 和严格边缘校验；不进行下载及 curl 稳态终测，速度显示 —。零 Worker 默认模式不发起 WS 请求。')
    text = replace_once(text,
        "'speed_connections', '下载并发连接数'",
        "'speed_connections', '终选候选下载并发连接数', 'mcis 扫描后，由 curl 固定候选 IP，轮流使用 t0/t1/t2/t3.speed.cloudflare.com。默认 8 连接；仅稳态载荷参与评分。'")
    text = replace_once(text,
        "'speed_max_mb', '每个终选 IP 载荷上限（MB，含预热）'",
        "'speed_max_mb', '每个终选 IP 载荷上限（MB，含预热）', '载荷直接流式计数，不落盘。达到上限可提前结束；稳态样本不足不参与 DNS 替换。'")
    return patch_live_ui(patch_ui_layout(text, VERSION))
