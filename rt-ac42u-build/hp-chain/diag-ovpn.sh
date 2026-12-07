#!/bin/sh
# diag-ovpn.sh — 只读诊断：主节点走向 / 前置可达性 / OpenVPN 端点真实报错
CFG=/var/run/homeproxy/hiddify-core-c.json
LOG=/var/run/homeproxy/hiddify-core-c.log
S=$(jsonfilter -i $CFG -e '@.experimental.clash_api.secret' 2>/dev/null)
C=$(jsonfilter -i $CFG -e '@.experimental.clash_api.external_controller' 2>/dev/null | sed 's/^0\.0\.0\.0/127.0.0.1/;s/^\[::\]/127.0.0.1/')
[ -n "$C" ] || C=127.0.0.1:9097
api() { curl -s -m 30 -H "Authorization: Bearer $S" "http://$C$1"; }

echo "== 1. 主节点设置"
echo "main_node=$(uci -q get homeproxy.config.main_node)"
for o in main_urltest_nodes main_fallback_nodes main_balancer_nodes; do
  n=$(uci -q get homeproxy.config.$o | wc -w); [ "$n" -gt 0 ] && echo "$o: $n 个"
done
echo "main-out 当前成员（前 20）:"
jsonfilter -i $CFG -e '@.outbounds[@.tag="main-out"].outbounds[*]' 2>/dev/null | head -20
echo "main-out 当前选中: $(api /proxies/main-out | grep -o '"now":"[^"]*"')"

echo; echo "== 2. 经主节点访问（mixed 5330）"
curl -s -m 15 -x socks5h://127.0.0.1:5330 -o /dev/null -w "google %{http_code} %{time_total}s\n" https://www.google.com/generate_204
curl -s -m 15 -x socks5h://127.0.0.1:5330 -o /dev/null -w "boat   %{http_code} %{time_total}s\n" https://boat.gigi-3e5.workers.dev/api/servers

echo; echo "== 3. OpenVPN 中转组（hp-ovr-g-0）成员测速"
echo "当前选中: $(api /proxies/hp-ovr-g-0 | grep -o '"now":"[^"]*"')"
echo "-- 测 gstatic:443"
api "/group/hp-ovr-g-0/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=6000" | tr ',' '\n'; echo
echo "-- 测 portquiz:995（非 443 端口）"
api "/group/hp-ovr-g-0/delay?url=http%3A%2F%2Fportquiz.net%3A995%2F&timeout=6000" | tr ',' '\n'; echo

echo; echo "== 4. OpenVPN 端点真实报错（去掉 exhausted）"
grep -E "session with|tunnel|terminated" $LOG | grep -v "address list exhausted" | tail -8 | cut -c1-260
