#!/bin/sh
# add-ovpn-test-rule.sh — 加一条「OpenVPN测试」分流规则：只有查 IP 的网站走 OpenVPN 端点，其它流量不受影响
# 用法：sh /tmp/add-ovpn-test-rule.sh        删除：sh /tmp/add-ovpn-test-rule.sh undo
R=hp_ovpn_test
CFG=/var/run/homeproxy/hiddify-core-c.json
LOG=/var/run/homeproxy/hiddify-core-c.log
if [ "$1" = undo ]; then
  uci -q delete homeproxy.$R; uci commit homeproxy; /etc/init.d/homeproxy restart; echo "已删除测试规则"; exit 0
fi
ids=$(uci show homeproxy | sed -n "s/^homeproxy\.\([^.]*\)\.masque_json='.*openvpn-client.*/\1/p")
n=$(echo $ids | wc -w)
[ "$n" -gt 0 ] || { echo "没找到 OpenVPN 节点（masque_json 里含 openvpn-client 的节点）"; exit 1; }
echo "找到 $n 个 OpenVPN 节点"
uci -q delete homeproxy.$R
uci set homeproxy.$R=app_rule
uci set homeproxy.$R.enabled='1'
uci set homeproxy.$R.source='custom'
uci set homeproxy.$R.custom_service_name='OpenVPN测试'
uci set homeproxy.$R.custom_mode='domains'
uci set homeproxy.$R.custom_domains='ip-api.com
ipinfo.io'
uci set homeproxy.$R.node='urltest'
for s in $ids; do uci add_list homeproxy.$R.urltest_nodes="$s"; done
uci commit homeproxy
/etc/init.d/homeproxy restart
echo "等 40 秒让端点握手 ..."
sleep 40
echo "== 配置里的 OpenVPN 端点："
jsonfilter -i $CFG -e '@.endpoints[*]' | grep -o '"tag": *"[^"]*"\|"server": *"[^"]*", *"server_port": *[0-9]*'
echo "== 中转：$(grep -o '"hp-ovr-[^"]*"' $CFG | sort -u | tr '\n' ' ')"
echo "== 握手结果："
grep -E "tunnel (re-)?established|client terminated" $LOG | tail -10 | cut -c1-200
grep -E "session with" $LOG | grep -v "address list exhausted" | tail -6 | cut -c1-220
echo "== 经 OpenVPN 查出口 IP（应显示日本/韩国等 VPNGate 地址）："
curl -s -m 25 -x socks5h://127.0.0.1:5330 "http://ip-api.com/line/?fields=query,country,isp"; echo
echo "== 对比：普通流量（应为前置/CF 地址）"
curl -s -m 15 -x socks5h://127.0.0.1:5330 -o /dev/null -w "google %{http_code} %{time_total}s\n" https://www.google.com/generate_204
