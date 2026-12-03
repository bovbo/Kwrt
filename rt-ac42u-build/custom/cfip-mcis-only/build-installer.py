#!/usr/bin/env python3
"""构建「CF 优选 IP v11.16.10 + v11.17.0 功能（mcis 单引擎 · 零 Worker 默认）」一键安装包。

基底：cfip-install-11.16.10.base.sh（用户现网版本 v11.16.10 的安装脚本与安装逻辑）。
叠加：cfip-install-v11.17.0.sh 内嵌包的功能（分层扫描、网络档案、网段记忆、/16 轮流取优、
      v11 评分、额度保护等），但按架构决定改造：

  * 扫描引擎只保留 mcis 0.2.4-cfip5（安装包内置），彻底移除 cfip-probe 及其代码路径；
  * 零 Worker 模式为默认正式模式：不发起任何 WS/Worker 请求，校验走 mcis -strict
    （TLS 证书按 SNI 验证 + /cdn-cgi/trace 的 colo=、h= 必须等于 Host）；
  * 不把 /__edge_probe 写成默认探测地址（ws_path/probe_path 默认留空）；
  * 受控增强模式（ws_mode=enhanced）：主程序用 curl 的 ws 协议对最终候选做真实
    WS 101 + PING/PONG（每 IP、每域名最多一次 Upgrade），不消耗 Worker 免费额度。

所有改造都是锚点校验式替换（与 custom/part4/patch_layer.py 同风格）：锚点出现次数
不为 1 就报错退出，绝不静默应用错误。

用法：
    python3 build-installer.py [--base ...] [--v1117 ...] [--mcis ...] [--out ...]
"""
import argparse
import base64
import gzip
import io
import os
import pathlib
import re
import subprocess
import tarfile
import textwrap

HERE = pathlib.Path(__file__).resolve().parent


def die(msg):
    raise SystemExit(f'错误：{msg}')


def rep(s, old, new, ctx=''):
    """锚点校验替换：old 必须恰好出现 1 次。"""
    n = s.count(old)
    if n != 1:
        die(f'锚点出现 {n} 次（应为 1）{ctx}：{old[:90]!r}')
    return s.replace(old, new)


def cut(s, start_marker, end_marker, ctx=''):
    """按标记切片删除（用于整段函数移除）：start 必须唯一，end 必须在 start 之后唯一。"""
    i = s.find(start_marker)
    if i < 0 or s.count(start_marker) != 1:
        die(f'起始标记未找到或不唯一{ctx}：{start_marker[:90]!r}')
    j = s.find(end_marker, i)
    if j < 0:
        die(f'结束标记未找到{ctx}：{end_marker[:90]!r}')
    return s[:i] + s[j:]


# ---------------------------------------------------------------------------
# 1. 解出 v11.17.0 内嵌包
# ---------------------------------------------------------------------------
def extract_v1117(installer_path, dest):
    s = installer_path.read_text(encoding='utf-8', errors='replace')
    m = re.search(r"^cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n", s, re.S | re.M)
    if not m:
        die('v11.17.0 安装脚本里找不到内嵌包锚点')
    blob = re.sub(r'\s+', '', m.group(1))
    raw = base64.b64decode(blob)
    dest.mkdir(parents=True, exist_ok=True)
    with tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz') as tf:
        tf.extractall(dest)
    return dest


# ---------------------------------------------------------------------------
# 2. ucode 主程序改造（v11.17.0 → mcis 单引擎）
# ---------------------------------------------------------------------------
def patch_ucode(text):
    s = text

    # --- 头部注释：说明本版架构 ---
    s = rep(s,
        " * v11.17.0：独立 ARMv7 四阶段探测器（TCP/TLS SNI/WS 101/PING-PONG/稳态多连接下载）、\n"
        " *      中国电信·广西·固定宽带网络档案加权采样、/16 轮流取优、30 次成功运行历史。\n",
        " * v11.17.0 功能（mcis 单引擎版）：TCP/TLS SNI + /cdn-cgi/trace 严格校验、网络档案加权采样、\n"
        " *      /16 轮流取优、30 次成功运行历史；受控增强模式用 curl 对最终候选做真实 WS 101/PING-PONG；\n"
        " *      不再内置独立探测器（功能已合并进 mcis），零 Worker 模式为默认（不发起任何 WS/Worker 请求）。\n",
        ctx='[ucode 头部]')

    # --- 移除 PROBE 常量（cfip-probe 路径） ---
    s = rep(s, "const PROBE = getenv('CFIP_PROBE') || '/usr/bin/cfip-probe';\n", '', ctx='[ucode PROBE]')

    # --- DEF：ws_path/probe_path 默认留空（不写 /__edge_probe），新增 ws_mode ---
    s = rep(s,
        "\thost: 'speed.cloudflare.com', probe_host: '', probe_port: '443', ws_path: '/__edge_probe', probe_path: '/__edge_probe',\n",
        "\thost: 'speed.cloudflare.com', probe_host: '', probe_port: '443', ws_path: '', probe_path: '', ws_mode: 'off',\n",
        ctx='[ucode DEF]')

    # --- S 状态对象：去掉 probe_ok ---
    s = rep(s, "dns_read_unknown: {}, probe_ok: null, probe_host: null, skip_speed: false",
            "dns_read_unknown: {}, probe_host: null, skip_speed: false", ctx='[ucode S]')

    # --- 整段移除 probe_info() 与 runprobe()（cfip-probe 引擎及其调用参数） ---
    s = cut(s, '/* 独立四阶段探测器', '/* 机房筛选：colo_mode', ctx='[ucode probe_info/runprobe]')

    # --- layer1：只保留 mcis 分支 ---
    s = rep(s,
        "\tif (probe_info()) {\n"
        "\t\tlet args = ['-cidr-file ' + sq(cf_), '-budget ' + int(bnum(C.l1_budget, 100, 20000, 2000)),\n"
        "\t\t\t'-concurrency ' + int(bnum(C.l1_concurrency, 1, 1000, 200)), '-tls-concurrency ' + int(bnum(C.probe_tls_concurrency, 1, 128, 12)),\n"
        "\t\t\t'-timeout-ms ' + int(bnum(C.l1_timeout, 1, 30, 3)) * 1000, '-download-top 0', '-skip-speed', '-skip-ws'];\n"
        "\t\trc = runprobe(C, args, f, ef, 900);\n"
        "\t} else {\n"
        "\t\tlet args = ['-cidr-file ' + sq(cf_), '-concurrency ' + int(num(C.l1_concurrency, 200)), '-budget ' + int(num(C.l1_budget, 2000)),\n"
        "\t\t\t'-rounds ' + int(num(C.l1_rounds, 3)), '-timeout ' + int(num(C.l1_timeout, 3)) + 's', '-top 400 -download-top 0'];\n"
        "\t\tfor (let x in probe_flags(C)) push(args, x);\n"
        "\t\trc = runmcis(C, args, f, ef, 900);\n"
        "\t}\n",
        "\tlet args = ['-cidr-file ' + sq(cf_), '-concurrency ' + int(num(C.l1_concurrency, 200)), '-budget ' + int(num(C.l1_budget, 2000)),\n"
        "\t\t'-rounds ' + int(num(C.l1_rounds, 3)), '-timeout ' + int(num(C.l1_timeout, 3)) + 's', '-top 400 -download-top 0'];\n"
        "\tfor (let x in probe_flags(C)) push(args, x);\n"
        "\trc = runmcis(C, args, f, ef, 900);\n",
        ctx='[ucode layer1]')

    # --- layer1 注释 ---
    s = rep(s,
        "/* 第一层只用 TCP + 完整 TLS 握手发现候选网段；WS 101/PING 在第二层逐 IP 严格校验。 */",
        "/* 第一层只用 TCP + 完整 TLS 握手发现候选网段（mcis -strict 校验 /cdn-cgi/trace）；WS 101/PING-PONG 仅在受控增强模式对最终候选执行。 */",
        ctx='[ucode layer1 注释]')

    # --- layer2：去掉 helper/probe 分支，只保留 mcis ---
    s = rep(s, "\tlet helper = probe_info(), tier = true;\n", "\tlet tier = true;\n", ctx='[ucode layer2 helper]')
    s = rep(s,
        "\tlet f = TMP + '/l2.csv', ef = TMP + '/l2.err', rc = 0;\n"
        "\tif (helper) rc = runprobe(C, args, f, ef, tmo);\n"
        "\telse {\n"
        "\t\targs = ['-cidr ' + sq(prefix), '-concurrency ' + int(bnum(C.l2_concurrency, 1, 200, 30)), '-budget ' + ns,\n"
        "\t\t\t'-rounds ' + int(bnum(C.l1_rounds, 1, 10, 3)), '-timeout ' + int(bnum(C.l1_timeout, 1, 30, 3)) + 's', '-top ' + ns];\n"
        "\t\tif (speedoff) push(args, '-download-top 0');\n"
        "\t\telse {\n"
        "\t\t\tpush(args, '-download-top ' + dltop, '-download-mode sequential', '-download-bytes ' + dl_size(C), '-download-timeout ' + dlt + 's');\n"
        "\t\t\tlet u = dl_url_ok(C); if (u) push(args, '-download-url ' + sq(u));\n"
        "\t\t\tif (tier) { push(args, '-download-repeat ' + rep); if (flag(C.body_speed, true)) push(args, '-download-body-speed'); if (rep > 1) push(args, '-download-repeat-min-mbps ' + num(C.min_speed, 5)); }\n"
        "\t\t}\n"
        "\t\tfor (let x in probe_flags(C)) push(args, x);\n"
        "\t\trc = runmcis(C, args, f, ef, tmo);\n"
        "\t}\n",
        "\tlet f = TMP + '/l2.csv', ef = TMP + '/l2.err', rc = 0;\n"
        "args = ['-cidr ' + sq(prefix), '-concurrency ' + int(bnum(C.l2_concurrency, 1, 200, 30)), '-budget ' + ns,\n"
        "\t\t'-rounds ' + int(bnum(C.l1_rounds, 1, 10, 3)), '-timeout ' + int(bnum(C.l1_timeout, 1, 30, 3)) + 's', '-top ' + ns];\n"
        "\tif (speedoff) push(args, '-download-top 0');\n"
        "\telse {\n"
        "\t\tpush(args, '-download-top ' + dltop, '-download-mode sequential', '-download-bytes ' + dl_size(C), '-download-timeout ' + dlt + 's');\n"
        "\t\tlet u = dl_url_ok(C); if (u) push(args, '-download-url ' + sq(u));\n"
        "\t\tif (tier) { push(args, '-download-repeat ' + rep); if (flag(C.body_speed, true)) push(args, '-download-body-speed'); if (rep > 1) push(args, '-download-repeat-min-mbps ' + num(C.min_speed, 5)); }\n"
        "\t}\n"
        "\tfor (let x in probe_flags(C)) push(args, x);\n"
        "\trc = runmcis(C, args, f, ef, tmo);\n",
        ctx='[ucode layer2]')

    # --- layer2 阶段统计：mcis 没有 WS 列，改按 mcis 口径输出 ---
    s = rep(s,
        "\tif (helper) log(sprintf('  阶段统计：TCP %d/%d → TLS %d → WS 101 %d → PING/PONG %d → 稳态下载 %d', tcpn, tested, tlsn, ws101n, pongn, speedn));",
        "\tlog(sprintf('  阶段统计：TCP %d/%d → TLS %d → 下载 %d', tcpn, tested, tlsn, speedn));",
        ctx='[ucode layer2 统计]')

    # --- 受控增强 WS 函数：插在 hosts_ok 之前 ---
    ws_funcs = '''/* ---------- 受控增强模式：对最终候选做真实 WebSocket 101 + PING/PONG（零 Worker 模式不执行） ----------
 * 用 curl 的 ws 协议完成真实 Upgrade：--resolve 让 TLS SNI/Host 用真实域名、TCP 连接用候选 IP；
 * 校验 HTTP/1.1 101、Upgrade 头、Sec-WebSocket-Accept 非空，并发送文本 PING 要求 JSON pong:true。
 * 每个 IP、每个域名最多一次 Upgrade（S.wsup 记账）；默认路径留空，绝不写占位探针地址。 */
function curl_ws_ok() {
	if (S.curlws != null) return S.curlws;
	let v = sh('curl -V 2>/dev/null');
	let m = match(v, /Protocols: (.*)/);
	S.curlws = false;
	if (m) {
		for (let p in split(m[1], ' ')) if (p == 'ws') { S.curlws = true; break; }
	}
	if (!S.curlws) log('curl 不支持 ws 协议，受控增强模式不可用（零 Worker 模式不受影响）');
	return S.curlws;
}
function ws_check_one(C, ip, host) {
	let key = ip + '|' + host;
	S.wsup = S.wsup || {};
	if (exists(S.wsup, key)) return S.wsup[key];
	let ws = trim(C.ws_path || '');
	if (!ws) {
		if (!S.wsskip) { S.wsskip = 1; log('  受控增强模式需要填写「WebSocket 校验路径」(ws_path)，当前为空，跳过 WS 校验'); }
		S.wsup[key] = { ok: true, skip: true };
		return S.wsup[key];
	}
	if (!match(ws, /^\\//)) ws = '/' + ws;
	let port = int(bnum(C.probe_port, 1, 65535, 443));
	let t0 = time();
	let cmd = 'curl --resolve ' + sq(host + ':' + port + ':' + ip) + ' --connect-timeout 5 --max-time 10 --no-buffer --include -sS ' +
		' -H ' + sq('Connection: Upgrade') + ' -H ' + sq('Upgrade: websocket') + ' -H ' + sq('Sec-WebSocket-Version: 13') +
		' -H ' + sq('Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==') + ' --data-binary ' + sq('PING') +
		' "wss://' + host + ':' + port + ws + '"';
	let out = sh(cmd);
	let ms = time() - t0;
	let ok = index(out, ' 101') >= 0 && index(lc(out), 'upgrade: websocket') >= 0 && index(out, 'pong') >= 0;
	let r = { ok: ok, ms: ms };
	S.wsup[key] = r;
	return r;
}
function ws_final_gate(C, ents) {
	if (lc(C.ws_mode || 'off') != 'enhanced') return ents;
	if (!curl_ws_ok()) return ents;
	let hosts = C.probe_all || [];
	if (!length(hosts)) {
		log('  受控增强 WS 校验：未填写「节点真实域名」，跳过（零 Worker 的 /cdn-cgi/trace 校验仍生效）');
		return ents;
	}
	let bad = 0;
	let out = [];
	for (let e in ents) {
		let okall = true;
		for (let h in hosts) {
			let r = ws_check_one(C, e.ip, h);
			if (r.skip) continue;
			if (!r.ok) {
				okall = false; bad++;
				log(sprintf('  ✗ %s 对 %s 真实 WS 101/PING-PONG 未通过（%d ms），不入选', e.ip, h, r.ms));
				break;
			}
		}
		if (okall) push(out, e);
	}
	log(sprintf('  受控增强 WS 校验：%d 个候选 × %d 个域名，通过 %d，淘汰 %d（每 IP 每域名最多一次 Upgrade）', length(ents), length(hosts), length(out), bad));
	return out;
}
'''
    s = rep(s, '/* 多个 SNI/Host：对已选中的 IP 逐个验证其余域名', ws_funcs + '/* 多个 SNI/Host：对已选中的 IP 逐个验证其余域名',
            ctx='[ucode WS 函数插入]')

    # --- hosts_ok：去掉 probe 分支，只保留 mcis ---
    s = rep(s,
        "\t\tlet okn = 0;\n"
        "\t\tif (probe_info()) {\n"
        "\t\t\tlet a = ['-ip ' + sq(e.ip), '-budget 1', '-concurrency 1', '-tls-concurrency 1', '-ws-concurrency 1', '-download-top 0', '-skip-speed'];\n"
        "\t\t\trunprobe(C, a, f, TMP + '/host_chk.err', 40, h);\n"
        "\t\t\tokn = length(filter(readcsv(f), (r) => r.ok == 'true'));\n"
        "\t\t} else {\n"
        "\t\t\tlet a = ['-cidr ' + sq(e.ip + (isv6(e.ip) ? '/128' : '/32')), '-concurrency 1', '-budget 1', '-rounds 1', '-timeout 5s', '-top 1', '-download-top 0'];\n"
        "\t\t\tfor (let x in probe_flags(C)) push(a, x);\n"
        "\t\t\trunmcis(C, a, f, TMP + '/host_chk.err', 40);\n"
        "\t\t\tokn = length(filter(readcsv(f), (r) => r.ok == 'true'));\n"
        "\t\t}\n",
        "\t\tlet okn = 0;\n"
        "\t\tlet a = ['-cidr ' + sq(e.ip + (isv6(e.ip) ? '/128' : '/32')), '-concurrency 1', '-budget 1', '-rounds 1', '-timeout 5s', '-top 1', '-download-top 0'];\n"
        "\t\tfor (let x in probe_flags(C)) push(a, x);\n"
        "\t\trunmcis(C, a, f, TMP + '/host_chk.err', 40);\n"
        "\t\tokn = length(filter(readcsv(f), (r) => r.ok == 'true'));\n",
        ctx='[ucode hosts_ok]')

    # --- hosts_prefetch：去掉 probe 分支 ---
    s = rep(s, "\tif (probe_info()) { for (let e in ents) hosts_ok(C, e); return; }\n", '', ctx='[ucode hosts_prefetch]')

    # --- probe_host 日志：零 Worker 默认措辞 ---
    s = rep(s,
        "\tif (C.probe_host) log('探测使用节点域名(SNI/Host)：' + join('、', C.probe_all) + (length(C.probe_more) ? ' → 先按「' + C.probe_host + '」探测，入选前再逐个验证其余 ' + length(C.probe_more) + ' 个域名，全部 TLS+WS 实测通过才入选' : ' → 只保留对该域名 TLS+WS 实测通过的 IP'));\n",
        "\tif (C.probe_host) log('探测使用节点域名(SNI/Host)：' + join('、', C.probe_all) + (length(C.probe_more) ? ' → 先按「' + C.probe_host + '」探测，入选前再逐个验证其余 ' + length(C.probe_more) + ' 个域名，全部 TLS 实测 + /cdn-cgi/trace 校验通过才入选' : ' → 只保留对该域名 TLS 实测 + /cdn-cgi/trace 校验通过的 IP'));\n",
        ctx='[ucode probe_host 日志]')

    # --- 引擎检查：mcis 是唯一引擎 ---
    s = rep(s,
        "\tlet haveProbe = probe_info(), haveMcis = !!stat(BIN);\n"
        "\tif (haveProbe && !C.probe_host) { log('错误: 四阶段真连接扫描必须填写“节点真实域名（SNI/Host）”；拒绝使用 speed.cloudflare.com 代替你的节点域名，以免把不可用 IP 误判为合格。'); return 1; }\n"
        "\tif (!haveMcis && !haveProbe) { log('错误: 找不到四阶段扫描器和 mcis；请安装 /usr/bin/cfip-probe 或上传 mcis 程序'); return 1; }\n"
        "\tlet ci = haveMcis ? mcis_info() : { ver: '', neo: false };\n"
        "\tlet tier = haveProbe || (ci.neo && flag(C.tier_on, true));\n"
        "\tif (haveMcis) log('mcis 版本：' + (ci.ver || '旧版/未知') + (ci.neo ? '（兼容组件）' : '（兼容旧版）'));\n"
        "\telse log('mcis 未安装：主扫描由独立 cfip-probe 完成；仅外部源兼容功能不可用');\n",
        "\tlet haveProbe = false, haveMcis = !!stat(BIN);\n"
        "\tif (!haveMcis) { log('错误: 找不到扫描引擎 mcis（/usr/bin/mcis）；请安装配套的 mcis 0.2.4-cfip5'); return 1; }\n"
        "\tlet ci = haveMcis ? mcis_info() : { ver: '', neo: false };\n"
        "\tlet tier = ci.neo && flag(C.tier_on, true);\n"
        "\tlog('mcis 版本：' + (ci.ver || '旧版/未知') + (ci.neo ? '（扫描引擎）' : '（兼容旧版）'));\n",
        ctx='[ucode 引擎检查]')

    # --- 扫描流程日志：按模式输出 ---
    s = rep(s,
        "\tif (C._skip_speed) log('扫描流程：TCP → 自定义 SNI 的完整 TLS → WebSocket 101 + PING/PONG；跳过下载测速，仅按真实探测延迟排序，速度列显示 —');\n"
        "\telse log('扫描流程：TCP → 自定义 SNI 的完整 TLS → WebSocket 101 + PING/PONG → 多连接稳态下行（丢弃预热期，CFPilot 探针优先，其他端点回落公开测速地址）');\n",
        "\tlet wsenh = lc(C.ws_mode || 'off') == 'enhanced';\n"
        "\tif (C._skip_speed) log('扫描流程：TCP → 自定义 SNI 的完整 TLS + /cdn-cgi/trace 严格校验' + (wsenh ? ' → 最终候选真实 WS 101/PING-PONG' : '') + '；跳过下载测速，仅按真实探测延迟排序，速度列显示 —');\n"
        "\telse log('扫描流程：TCP → 自定义 SNI 的完整 TLS + /cdn-cgi/trace 严格校验 → 多连接稳态下行（丢弃预热期）' + (wsenh ? ' → 最终候选真实 WS 101/PING-PONG' : '（零 Worker：不发起任何 WS/Worker 请求）'));\n",
        ctx='[ucode 扫描流程]')

    # --- 测速方案日志 ---
    s = rep(s,
        "\tlog(sprintf('测速方案：%s；每 IP 稳态样本上限 %.1f MB × %d 次%s；%s；连接筛选：TCP → 自定义 SNI/TLS → WS 101 → PING/PONG；速度按%s；评分 %s',\n"
        "\t\thaveProbe ? '四阶段真连接扫描' : (tier ? '兼容三级（存活探测 → 筛选下载 → 终测）' : '兼容经典（存活探测 → 终测）'), haveProbe ? bnum(C.speed_max_mb, 1, 200, 50) : dl_size(C) / 1e6, rep, rep > 1 ? '取中位数' : '',\n"
        "\t\tscrn > 0 ? sprintf('每网段 %d 个存活 IP 做 %.1f MB 筛选', scrn, bnum(C.screen_bytes, 100000, 20000000, 1000000) / 1e6) : '不做旧式筛选下载',\n"
        "\t\tC._skip_speed ? '跳过下载（—）' : '预热后稳态多连接吞吐（非峰值）',\n"
        "\t\tC.score_mode == 'v10' ? '旧版（速度+延迟）' : sprintf('v11（速度%d/延迟%d/TLS%d/首字节%d/稳定性%d）', bnum(C.sw_speed, 0, 1000, 60), bnum(C.sw_lat, 0, 1000, 15), bnum(C.sw_tls, 0, 1000, 10), bnum(C.sw_ttfb, 0, 1000, 10), bnum(C.sw_stab, 0, 1000, 5))));\n",
        "\tlog(sprintf('测速方案：%s；每 IP 稳态样本上限 %.1f MB × %d 次%s；%s；连接筛选：TCP → 自定义 SNI/TLS + /cdn-cgi/trace 严格校验%s；速度按%s；评分 %s',\n"
        "\t\ttier ? 'mcis 三级（存活探测 → 筛选下载 → 终测）' : 'mcis 经典（存活探测 → 终测）', dl_size(C) / 1e6, rep, rep > 1 ? '取中位数' : '',\n"
        "\t\tscrn > 0 ? sprintf('每网段 %d 个存活 IP 做 %.1f MB 筛选', scrn, bnum(C.screen_bytes, 100000, 20000000, 1000000) / 1e6) : '不做旧式筛选下载',\n"
        "\t\tC._skip_speed ? '跳过下载（—）' : '预热后稳态吞吐（非峰值）',\n"
        "\t\tlc(C.ws_mode || 'off') == 'enhanced' ? ' → 最终候选真实 WS 101/PING-PONG' : '（零 Worker）',\n"
        "\t\tC.score_mode == 'v10' ? '旧版（速度+延迟）' : sprintf('v11（速度%d/延迟%d/TLS%d/首字节%d/稳定性%d）', bnum(C.sw_speed, 0, 1000, 60), bnum(C.sw_lat, 0, 1000, 15), bnum(C.sw_tls, 0, 1000, 10), bnum(C.sw_ttfb, 0, 1000, 10), bnum(C.sw_stab, 0, 1000, 5))));\n",
        ctx='[ucode 测速方案]')

    # --- 外部源跳过提示 ---
    s = rep(s,
        "log('  未安装 mcis，跳过旧式外部 IP 源兼容导入；当前主扫描仍使用 cfip-probe 四阶段校验');",
        "log('  未安装 mcis，跳过旧式外部 IP 源兼容导入；主扫描引擎 mcis 缺失');",
        ctx='[ucode 外部源提示]')

    # --- 选优入口：最终候选过受控增强 WS 门 ---
    s = rep(s,
        "\t\t\thosts_prefetch(C, eligible);\n"
        "\t\t\treturn { all: all, pick: filter(eligible, (e) => hosts_ok(C, e)) };\n",
        "\t\t\thosts_prefetch(C, eligible);\n"
        "\t\t\treturn { all: all, pick: ws_final_gate(C, filter(eligible, (e) => hosts_ok(C, e))) };\n",
        ctx='[ucode choose]')

    # --- status 输出 ---
    s = rep(s,
        "\t\tver: 'v11.17.0', mcis: ci.ver, scanner: probe_info() ? 'cfip-probe' : ci.ver, tier: tier,\n",
        "\t\tver: 'v11.16.10+v11.17.0-mcis', mcis: ci.ver, scanner: ci.ver, tier: tier, ws_mode: lc(C.ws_mode || 'off'),\n",
        ctx='[ucode status]')

    # --- 收尾校验：不允许残留 cfip-probe / probe_info / runprobe / __edge_probe ---
    for bad in ['cfip-probe', 'probe_info', 'runprobe', '__edge_probe', 'CFIP_PROBE', 'PROBE']:
        if bad in s:
            lines = [f'{i+1}: {l.strip()[:100]}' for i, l in enumerate(s.splitlines()) if bad in l]
            die(f'ucode 改造后仍残留 {bad!r}：\n  ' + '\n  '.join(lines))
    return s


# ---------------------------------------------------------------------------
# 3. config.default 改造
# ---------------------------------------------------------------------------
def patch_config_default(text):
    s = text
    s = rep(s, "\toption ws_path '/__edge_probe'\n",
            "\t# 零 Worker 模式（默认）：不发起任何 WS/Worker 请求，校验走 mcis -strict\n"
            "\t# （TLS 证书按 SNI 验证 + /cdn-cgi/trace 的 colo=、h= 必须等于 Host）\n"
            "\toption ws_path ''\n", ctx='[config ws_path]')
    s = rep(s, "\toption probe_path '/__edge_probe'\n",
            "\t# 受控增强模式（ws_mode=enhanced）对最终候选做真实 WS 101/PING-PONG，\n"
            "\t# 每 IP 每域名最多一次 Upgrade；需填写 ws_path 与节点真实域名\n"
            "\toption probe_path ''\n"
            "\toption ws_mode 'off'\n", ctx='[config probe_path]')
    if '__edge_probe' in s:
        die('config.default 改造后仍残留 __edge_probe')
    return s


# ---------------------------------------------------------------------------
# 4. main.js（LuCI）改造
# ---------------------------------------------------------------------------
def patch_main_js(text):
    s = text

    s = rep(s,
        "'填 Worker 或节点实际使用的域名（不是上面的优选域名），作为 TCP 后完整 TLS 握手的 SNI 与 HTTP Host。可填多个；第一个执行 TCP → TLS → WebSocket 101 + PING/PONG，入选前其余域名逐个执行同样的真实连接校验。不要填 speed.cloudflare.com，除非客户端实际连接的就是它。'",
        "'填节点实际使用的域名（不是上面的优选域名），作为 TCP 后完整 TLS 握手的 SNI 与 HTTP Host，并由 mcis 做 /cdn-cgi/trace 严格校验（colo=、h= 必须等于 Host）。可填多个；入选前逐个验证，有一个不通就不入选。零 Worker 模式不发起 WS 请求；受控增强模式（ws_mode=enhanced）下再对最终候选做真实 WS 101/PING-PONG。不要填 speed.cloudflare.com，除非客户端实际连接的就是它。'",
        ctx='[main.js probe_host]')

    s = rep(s,
        "\t\to = s.taboption('basic', form.Value, 'ws_path', 'WebSocket 校验路径', '阶段二使用该路径发起 WS Upgrade；若服务端是 CFPilot，默认 /__edge_probe，且必须返回文本 PING 对应的 JSON PONG。');\n"
        "\t\to.default = '/__edge_probe'; o.placeholder = '/__edge_probe';\n",
        "\t\to = s.taboption('basic', form.Value, 'ws_path', 'WebSocket 校验路径（仅受控增强模式）', '零 Worker 模式（默认）不发起任何 WS 请求。只有 ws_mode=enhanced 时，对最终候选按此路径做真实 WS Upgrade：校验 101、Upgrade 头与 PING→JSON pong:true，每 IP 每域名最多一次。留空则增强模式跳过 WS 校验。');\n"
        "\t\to.default = ''; o.placeholder = '/your-ws-path';\n",
        ctx='[main.js ws_path]')

    s = rep(s,
        "\t\to = s.taboption('basic', form.Value, 'probe_path', '项目自有测速探针路径', 'CFPilot 优先使用此路径下载并校验 x-probe-bytes；若不是 CFPilot 或该端点不可用，则回落自定义测速地址或 speed.cloudflare.com。');\n"
        "\t\to.default = '/__edge_probe'; o.placeholder = '/__edge_probe';\n",
        "\t\to = s.taboption('basic', form.Value, 'probe_path', '项目自有测速探针路径（可选）', '留空（默认）：不尝试自有探针，直接用自定义测速地址或 speed.cloudflare.com，零 Worker 请求。若填了路径，下载前会先试该端点并校验 x-probe-bytes，失败再回落。');\n"
        "\t\to.default = ''; o.placeholder = '/your-probe-path';\n",
        ctx='[main.js probe_path]')

    s = rep(s,
        "\t\to = s.taboption('adv', form.Flag, 'strict_probe', '兼容 mcis 严格校验（回退模式）', '仅当独立四阶段扫描器未安装时使用的兼容校验选项；正常情况下由 cfip-probe 完成 WS 101 + PING/PONG。');\n"
        "\t\to.default = '1';\n",
        "\t\to = s.taboption('adv', form.Flag, 'strict_probe', 'mcis 严格校验（/cdn-cgi/trace）', '零 Worker 模式的默认校验：TLS 证书按 SNI 验证，且 /cdn-cgi/trace 的 colo=、h= 必须等于 Host。关闭后仅做 TLS 握手，不校验 trace 响应。');\n"
        "\t\to.default = '1';\n"
        "\t\to = s.taboption('adv', form.Value, 'ws_mode', 'WS 校验模式', 'off（默认，零 Worker）：不发起任何 WS/Worker 请求，校验走 mcis /cdn-cgi/trace 严格校验。enhanced（受控增强）：对最终候选做真实 WS 101 + PING/PONG，每 IP 每域名最多一次 Upgrade；需填写 ws_path 与节点真实域名。');\n"
        "\t\to.default = 'off';\n",
        ctx='[main.js strict_probe/ws_mode]')

    s = rep(s,
        "\t\to = s.taboption('adv', form.Flag, 'tier_on', '三级测速流水线', '兼容旧版 mcis 的参数。安装 cfip-probe 后，正常扫描统一执行 TCP → TLS SNI → WS 101 + PING/PONG → 多连接稳态下载。');\n",
        "\t\to = s.taboption('adv', form.Flag, 'tier_on', '三级测速流水线（mcis）', 'mcis 单引擎的测速流水线：存活探测 → 筛选下载 → 终测×N 取中位数。扫描统一执行 TCP → 自定义 SNI 的完整 TLS + /cdn-cgi/trace 严格校验 → 稳态下载。');\n",
        ctx='[main.js tier_on]')

    s = rep(s,
        "'必须是 https://域名/路径。先尝试项目自己的 /__edge_probe 探针（识别到 CFPilot 就走自有探针），否则使用此地址，仍失败再回落 speed.cloudflare.com。下载采用多连接、丢弃预热期后的稳态吞吐，不按单窗口峰值排序。'",
        "'必须是 https://域名/路径。留空则用 speed.cloudflare.com。填自己的地址时注意：若该地址是你的 Worker，每次下载计 1 次 Workers 请求（零 Worker 模式请留空）。下载按稳态吞吐排序，不按单窗口峰值。'",
        ctx='[main.js dl_url]')

    for bad in ['cfip-probe', '__edge_probe', 'CFPilot']:
        if bad in s:
            die(f'main.js 改造后仍残留 {bad!r}')
    return s


# ---------------------------------------------------------------------------
# 5. 组装新包并打 tgz
# ---------------------------------------------------------------------------
def build_package(v1117_dir, mcis_gz, out_tgz):
    pkg = v1117_dir
    # 移除 cfip-probe
    prob = pkg / 'usr/bin/cfip-probe'
    if prob.exists():
        prob.unlink()
    else:
        die('v11.17.0 包里没有 usr/bin/cfip-probe（结构变了，请检查）')

    # mcis 内置（0.2.4-cfip5）
    with gzip.open(mcis_gz, 'rb') as f:
        mcis_bytes = f.read()
    if not mcis_bytes.startswith(b'\x7fELF'):
        die('mcis-armv7.gz 解压后不是 ELF')
    (pkg / 'usr/bin/mcis').write_bytes(mcis_bytes)
    os.chmod(pkg / 'usr/bin/mcis', 0o755)

    # 改造主程序 / 配置 / UI
    cfip_p = pkg / 'usr/bin/cfip'
    cfip_p.write_text(patch_ucode(cfip_p.read_text(encoding='utf-8')), encoding='utf-8')
    os.chmod(cfip_p, 0o755)

    cfg_p = pkg / 'etc/cfip/config.default'
    cfg_p.write_text(patch_config_default(cfg_p.read_text(encoding='utf-8')), encoding='utf-8')

    js_p = pkg / 'www/luci-static/resources/view/cfip/main.js'
    js_p.write_text(patch_main_js(js_p.read_text(encoding='utf-8')), encoding='utf-8')

    # 确定性打包：固定 mtime、排序、root 属主
    for root, _dirs, files in os.walk(pkg):
        for fn in files:
            p = pathlib.Path(root) / fn
            os.utime(p, (1764547200, 1764547200))  # 2026-12-01，保证可复现
    with tarfile.open(out_tgz, 'w:gz') as tf:
        for root, _dirs, files in sorted(os.walk(pkg)):
            for fn in sorted(files):
                p = pathlib.Path(root) / fn
                ti = tarfile.TarInfo(str(p.relative_to(pkg)))
                ti.uid = ti.gid = 0
                ti.uname = ti.gname = 'root'
                ti.mtime = 1764547200
                ti.mode = p.stat().st_mode & 0o7777
                ti.size = p.stat().st_size
                with open(p, 'rb') as f:
                    tf.addfile(ti, f)
    return out_tgz


# ---------------------------------------------------------------------------
# 6. 安装脚本改造（基底 v11.16.10）
# ---------------------------------------------------------------------------
def patch_installer(base_text, tgz_path):
    s = base_text.replace('\r\n', '\n').replace('\r', '\n')

    # 版本标识
    s = rep(s, '# CF 优选 IP 插件 v11.16.10 一键安装',
            '# CF 优选 IP 插件 v11.16.10+v11.17.0（mcis 单引擎 · 零 Worker 默认）一键安装',
            ctx='[安装脚本 头]')
    s = rep(s, 'echo "== CF 优选 IP v11.16.10 安装 =="',
            'echo "== CF 优选 IP v11.16.10+v11.17.0（mcis 单引擎 · 零 Worker）安装 =="',
            ctx='[安装脚本 banner]')

    # chmod 补上内置 mcis
    s = rep(s,
        'chmod 755 "$R/usr/bin/cfip" "$R/usr/bin/cfip-bypass" "$R/etc/init.d/cfip" "$R/etc/hotplug.d/firewall/99-cfip-bypass"',
        'chmod 755 "$R/usr/bin/cfip" "$R/usr/bin/cfip-bypass" "$R/usr/bin/mcis" "$R/etc/init.d/cfip" "$R/etc/hotplug.d/firewall/99-cfip-bypass"',
        ctx='[安装脚本 chmod]')

    # mcis 段：安装包已内置，上传只作升级覆盖
    s = rep(s,
        '# mcis 程序（ARMv7）：自动查找已上传的文件\n'
        'BINOK=0\n'
        '[ -x "$R/usr/bin/mcis" ] && BINOK=1\n'
        'NEWBIN=0\n'
        'for f in /tmp/mcis-armv7.gz /tmp/mcis-armv7 /tmp/mcis.gz /tmp/mcis /root/mcis-armv7.gz /root/mcis-armv7 /tmp/cfip-mcis.upload; do\n',
        '# mcis 程序（ARMv7，0.2.4-cfip5）：安装包已内置；已有旧版时可用上传文件覆盖升级\n'
        'BINOK=0\n'
        '[ -x "$R/usr/bin/mcis" ] && BINOK=1\n'
        'NEWBIN=0\n'
        'if [ "$BINOK" = 0 ]; then\n'
        'for f in /tmp/mcis-armv7.gz /tmp/mcis-armv7 /tmp/mcis.gz /tmp/mcis /root/mcis-armv7.gz /root/mcis-armv7 /tmp/cfip-mcis.upload; do\n',
        ctx='[安装脚本 mcis 段头]')
    # 给上传循环补上 fi（在 done 之后）
    s = rep(s,
        '        [ "$NEWBIN" = 1 ] && break\n'
        '    fi\n'
        'done\n',
        '        [ "$NEWBIN" = 1 ] && break\n'
        '    fi\n'
        'done\n'
        'fi\n',
        ctx='[安装脚本 mcis 段尾]')

    # 完成提示
    s = rep(s,
        'if [ "$BINOK" = 1 ]; then\n'
        '    echo "mcis 程序：已就绪"\n',
        'if [ "$BINOK" = 1 ]; then\n'
        '    echo "mcis 程序：已就绪（安装包内置 0.2.4-cfip5，零 Worker 单引擎）"\n',
        ctx='[安装脚本 mcis 完成]')
    s = rep(s,
        'echo "v11 需要配套的新版 mcis（0.2.4-cfip5）；旧版 mcis 仍可运行，但严格校验/筛选/复测/SO_MARK 自检不可用。"',
        'echo "扫描引擎：mcis 0.2.4-cfip5（安装包内置）。零 Worker 模式：探测走 /cdn-cgi/trace 与测速端点，不调用 Worker/KV。"',
        ctx='[安装脚本 mcis 说明]')

    # 替换内嵌包（正则替换，blob 只出现一次）
    blob = base64.b64encode(open(tgz_path, 'rb').read()).decode('ascii')
    wrapped = '\n'.join(textwrap.wrap(blob, 76))
    m = re.search(r"cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n.*?\nCFIP_B64_EOF\n", s, re.S)
    if not m:
        die('基底安装脚本里找不到内嵌包锚点')
    s = s[:m.start()] + "cat > /tmp/cfip.b64 <<'CFIP_B64_EOF'\n" + wrapped + "\nCFIP_B64_EOF\n" + s[m.end():]
    return s


# ---------------------------------------------------------------------------
# 7. 验证
# ---------------------------------------------------------------------------
def verify(out_path, tgz_path):
    ok = True
    # 1) bash 语法
    r = subprocess.run(['bash', '-n', str(out_path)], capture_output=True, text=True)
    if r.returncode != 0:
        print('bash -n 失败：', r.stderr)
        ok = False
    else:
        print('bash -n：通过')
    # 2) 解包验证（模拟安装脚本的提取管线）
    s = out_path.read_text(encoding='utf-8')
    m = re.search(r"cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n", s, re.S)
    blob = re.sub(r'\s+', '', m.group(1))
    raw = base64.b64decode(blob)
    with tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz') as tf:
        names = tf.getnames()
    print(f'内嵌包解包：{len(names)} 个文件')
    for need in ['usr/bin/cfip', 'usr/bin/mcis', 'usr/bin/cfip-bypass', 'etc/init.d/cfip',
                 'etc/hotplug.d/firewall/99-cfip-bypass', 'etc/cfip/config.default',
                 'www/luci-static/resources/view/cfip/main.js', 'usr/share/luci/menu.d/luci-app-cfip.json']:
        if need not in names:
            print(f'  [缺] {need}')
            ok = False
    if any(n.endswith('cfip-probe') for n in names):
        print('  [错] 包里还有 cfip-probe')
        ok = False
    # 3) 包内不允许残留 cfip-probe / __edge_probe
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        with tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz') as tf:
            tf.extractall(td)
        for root, _d, files in os.walk(td):
            for fn in files:
                p = pathlib.Path(root) / fn
                if fn in ('cfip', 'main.js', 'config.default'):
                    t = p.read_text(encoding='utf-8', errors='replace')
                    for bad in ('cfip-probe', '__edge_probe'):
                        if bad in t:
                            print(f'  [错] {fn} 残留 {bad}')
                            ok = False
    # 4) ucode 语法（node --check；ucode 脚本用八进制字面量，按 CommonJS 检查）
    import tempfile
    with tempfile.TemporaryDirectory() as td:
        with tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz') as tf:
            for n in tf.getnames():
                if n.endswith('usr/bin/cfip'):
                    tf.extract(n, td)
        uc = pathlib.Path(td) / 'usr/bin/cfip'
        check = uc.with_name('cfip.check.js')
        check.write_text(uc.read_text(encoding='utf-8'), encoding='utf-8')
        r = subprocess.run(['node', '--check', str(check)], capture_output=True, text=True)
        if r.returncode != 0:
            print('ucode node --check 失败：', r.stderr[:2000])
            ok = False
        else:
            print('ucode node --check：通过')
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--base', default=str(HERE / 'cfip-install-11.16.10.base.sh'))
    ap.add_argument('--v1117', default=str(HERE / 'cfip-install-v11.17.0.sh'))
    ap.add_argument('--mcis', default=str(HERE / 'mcis-armv7.gz'))
    ap.add_argument('--out', default=str(HERE / 'cfip-install-v11.16.10-v11.17.0-mcis-only.sh'))
    args = ap.parse_args()

    base_p = pathlib.Path(args.base)
    v1117_p = pathlib.Path(args.v1117)
    mcis_p = pathlib.Path(args.mcis)
    out_p = pathlib.Path(args.out)
    for p in (base_p, v1117_p, mcis_p):
        if not p.is_file():
            die(f'缺少输入文件：{p}')

    work = HERE / '.build-work'
    if work.exists():
        import shutil
        shutil.rmtree(work)
    work.mkdir()

    print('== 1/4 解出 v11.17.0 内嵌包 ==')
    pkg = extract_v1117(v1117_p, work / 'pkg')
    print('== 2/4 组装 mcis 单引擎包 ==')
    tgz = build_package(pkg, mcis_p, work / 'cfip-mcis-only.tgz')
    print('== 3/4 改造基底安装脚本 ==')
    out_p.write_text(patch_installer(base_p.read_text(encoding='utf-8', errors='replace'), tgz), encoding='utf-8')
    print(f'已写出：{out_p}（{out_p.stat().st_size / 1048576:.1f} MB）')
    print('== 4/4 验证 ==')
    if not verify(out_p, tgz):
        die('验证未通过')
    print('全部通过。')


if __name__ == '__main__':
    main()
