#!/bin/sh
# AI / 分流规则实际走哪条线 —— 只读诊断，不改任何配置
#   sh /tmp/diag-ai.sh        运行后 60 秒内，在电脑浏览器里刷新 https://claude.ai/cdn-cgi/trace
#   sh /tmp/diag-ai.sh 120    观察 120 秒
C=/var/run/homeproxy/hiddify-core-c.json
WATCH="${1:-60}"
[ -s "$C" ] || { echo "没有运行配置 $C（HomeProxy 没在运行？）"; exit 1; }
command -v ucode >/dev/null 2>&1 || { echo '缺少 ucode'; exit 1; }

API=$(jsonfilter -i "$C" -e '@.experimental.clash_api.external_controller' 2>/dev/null)
API=$(echo "${API:-127.0.0.1:9097}" | sed 's/^0\.0\.0\.0:/127.0.0.1:/; s/^\[::\]:/127.0.0.1:/; s/^:/127.0.0.1:/')
SEC=$(jsonfilter -i "$C" -e '@.experimental.clash_api.secret' 2>/dev/null)
MIX=$(jsonfilter -i "$C" -e '@.inbounds[@.type="mixed"].listen_port' 2>/dev/null | head -n 1)

echo '== 1. HomeProxy 模式 =='
echo "routing_mode=$(uci -q get homeproxy.config.routing_mode)  proxy_mode=$(uci -q get homeproxy.config.proxy_mode)  ipv6_support=$(uci -q get homeproxy.config.ipv6_support)"
echo "lan_proxy_mode=$(uci -q get homeproxy.control.lan_proxy_mode)  wan_direct_ipv4=$(uci -q get homeproxy.control.wan_direct_ipv4_ips | wc -w) 条"

echo
echo '== 2. 路由规则顺序（从上往下匹配，先中先走） =='
cat > /tmp/diag-ai-rules.uc <<'__UC__'
import { readfile } from 'fs';
const c = json(readfile(ARGV[0]));
let i = 0;
for (let r in ((c.route || {}).rules || [])) {
	i++;
	let w = [];
	for (let k in [ 'inbound', 'rule_set', 'domain', 'domain_suffix', 'domain_keyword', 'domain_regex', 'ip_cidr', 'ip_is_private', 'port', 'network', 'protocol', 'source_ip_cidr', 'clash_mode' ]) {
		const v = r[k];
		if (v == null) continue;
		push(w, k + '=' + (type(v) == 'array' ? join(',', slice(v, 0, 3)) + (length(v) > 3 ? sprintf('…(%d)', length(v)) : '') : v));
	}
	print(sprintf('%2d. %s  →  %s\n', i, length(w) ? join(' ', w) : '(全部)', r.outbound || r.action));
}
print('最后兜底（final）→ ', (c.route || {}).final, '\n');
__UC__
ucode /tmp/diag-ai-rules.uc "$C"

echo
echo '== 3. 路由器自己经核心访问 claude.ai（走同一套分流规则） =='
if [ -n "$MIX" ]; then
	curl -s -m 25 -x "socks5h://127.0.0.1:$MIX" https://claude.ai/cdn-cgi/trace | grep -E '^(ip|loc|colo)=' | tr '\n' ' '; echo
	echo '（loc=JP、colo=NRT 之类 = 走了 OpenVPN；loc=CN 或 colo=LAX/SJC + 你家 IP = 直连；104.28.x = 主节点 CF 出口）'
else
	echo '配置里没有 mixed 入站，跳过'
fi

echo
echo '== 4. claude.ai 的解析结果和防火墙直连名单 =='
for ip in $(nslookup claude.ai 127.0.0.1 2>/dev/null | sed -n 's/^Address[^:]*: *\([0-9.]*\)$/\1/p' | grep -v '^127\.' | sort -u); do
	hit=''
	for set in homeproxy_mainland_addr_v4 homeproxy_wan_direct_addr_v4 homeproxy_local_addr_v4 homeproxy_wan_proxy_addr_v4; do
		nft get element inet fw4 "$set" "{ $ip }" >/dev/null 2>&1 && hit="$hit $set"
	done
	echo "$ip  ${hit:-不在任何直连名单（正常，会交给核心）}"
done

echo
echo '== 5. 测速组现状 =='
cat > /tmp/diag-ai-px.uc <<'__UC__'
import { popen } from 'fs';
const api = ARGV[0], sec = ARGV[1] || '';
function get(path) {
	const p = popen(`curl -s -m 8 ${length(sec) ? "-H 'Authorization: Bearer " + sec + "'" : ''} 'http://${api}${path}'`);
	const t = p.read('all'); p.close();
	try { return json(t); } catch (e) { return null; }
}
const px = (get('/proxies') || {}).proxies || {};
function last(tag) {
	const h = (px[tag] || {}).history || [];
	return length(h) ? h[length(h) - 1].delay : null;
}
for (let g in [ 'main-out', 'OpenVPN自动测速组', 'OpenVPN故障转移组', 'OpenVPN自动测速', 'OpenVPN自动测速-主节点兜底', 'hp-ovpn-auto-ut', 'hp-ovpn-auto-out' ]) {
	if (!px[g]) continue;
	let chain = [ g ], cur = g;
	for (let k = 0; k < 4 && px[cur] && length(px[cur].now); k++) { cur = px[cur].now; push(chain, cur); }
	print(sprintf('%s：%d 个成员，当前 %s，最后实测 %s ms\n', g, length(px[g].all || []), join(' → ', chain), last(cur) ?? '—'));
}
__UC__
ucode /tmp/diag-ai-px.uc "$API" "$SEC"

echo
echo "== 6. 实时连接（${WATCH} 秒）：现在去电脑浏览器刷新 https://claude.ai/cdn-cgi/trace =="
echo '   （最好先关掉所有 claude.ai 标签页，或用无痕窗口——浏览器会复用旧连接）'
cat > /tmp/diag-ai-conn.uc <<'__UC__'
import { popen } from 'fs';
const api = ARGV[0], sec = ARGV[1] || '', secs = +ARGV[2] || 60;
const re = /claude|anthropic|openai|chatgpt|oaistatic|youtube|googlevideo|ytimg|github|netflix|gemini/;
let seen = {}, n = 0;
for (let t = 0; t < secs; t += 2) {
	const p = popen(`curl -s -m 3 ${length(sec) ? "-H 'Authorization: Bearer " + sec + "'" : ''} 'http://${api}/connections'`);
	const raw = p.read('all'); p.close();
	let j = null;
	try { j = json(raw); } catch (e) { j = null; }
	for (let c in ((j || {}).connections || [])) {
		const m = c.metadata || {};
		const h = length(m.host) ? m.host : m.destinationIP;
		if (!h || !match(h, re) || seen[c.id]) continue;
		seen[c.id] = true; n++;
		print(sprintf('%s %s:%s ← %s [%s] | 规则：%s %s | 线路：%s\n', m.network, h, m.destinationPort, m.sourceIP, m.type,
			c.rule, c.rulePayload || '', join(' → ', reverse(c.chains || []))));
	}
	system('sleep 2');
}
print(n ? sprintf('共 %d 条。\n', n) : '这段时间核心里一条相关连接都没有 → 浏览器的这些连接没经过 HomeProxy（直连/旧连接/IPv6/别的出口）。\n');
__UC__
ucode /tmp/diag-ai-conn.uc "$API" "$SEC" "$WATCH"
rm -f /tmp/diag-ai-rules.uc /tmp/diag-ai-px.uc /tmp/diag-ai-conn.uc
