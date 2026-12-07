#!/bin/sh
# 4 条分流规则（油管视频 / AI 服务（非大陆）/ 代码托管 / 奈飞与CF网络）的节点 ↔「OpenVPN 自动测速组」
#   sh /tmp/set-ovpn-auto-rules.sh          应用（改规则 → 重启 → 等新配置生成完 → 报告结果）
#   sh /tmp/set-ovpn-auto-rules.sh status   只看现状，不改任何东西
#   sh /tmp/set-ovpn-auto-rules.sh undo     改回「保持与主节点一致」
# 这些也都能在面板里改：客户端设置 → 路由规则 → 编辑规则 → 节点。本脚本只是批量改 4 条。
# 不动主节点、不动「国外视频」（独立负载均衡）。测试规则 hp_ovpn_test 一并删掉。
G=/etc/homeproxy/scripts/generate_client.uc
J=/www/luci-static/resources/view/homeproxy/client.js
U=/etc/homeproxy/scripts/homeproxy.uc
S=/etc/homeproxy/scripts/hp_tunnel_scan.uc
C=/var/run/homeproxy/hiddify-core-c.json
L=/var/run/homeproxy/homeproxy.log
MODE="${1:-apply}"

ovpn_ids() { uci show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.]*\)\.masque_json='.*openvpn-client.*/\1/p"; }

status() {
  echo '—— 现状 ——'
  grep -q 'HP_OVPN_AUTO_V1' "$G" 2>/dev/null && echo '生成器：已有 OpenVPN 自动测速组' || echo '生成器：没有 OpenVPN 自动测速组（需要装新版一体化脚本 / luci-app-homeproxy）'
  grep -q 'HP_OVPN_UI_V1' "$J" 2>/dev/null && echo '面板：已有 OpenVPN 选项' || {
    grep -q "hp-ovpn-auto" "$J" 2>/dev/null && echo '面板：只有下拉选项，没有新版开关（需要装新版一体化脚本）' || echo '面板：没有 OpenVPN 选项（需要装新版一体化脚本）'; }
  grep -q "'tailscale', 'hp-ovpn-auto'" "$U" 2>/dev/null && echo '节点清理：认得 OpenVPN 自动测速组' || echo '节点清理：不认得 OpenVPN 自动测速组（重启后规则会被改回主节点，需要装新版一体化脚本）'
  grep -q 'HP_SCAN_DEPS' "$S" 2>/dev/null && echo '凌晨测速：已带上前置中转' || echo '凌晨测速：旧版（OpenVPN 节点会被误判不通，需要装新版一体化脚本）'
  echo "OpenVPN 节点：$(ovpn_ids | wc -l) 个"
  for s in $(uci show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.=]*\)=app_rule$/\1/p"); do
    n=$(uci -q get homeproxy.$s.node); [ -n "$n" ] || n=main-out
    fb=$(uci -q get homeproxy.$s.hp_ovpn_fallback); [ "$n" = hp-ovpn-auto ] && n="$n（退回主节点：${fb:-1}）"
    echo "规则 $s（$(uci -q get homeproxy.$s.source)）：$n"
  done
  if [ -f "$C" ]; then
    echo "运行配置：OpenVPN 端点 $(grep -o '"type": *"openvpn-client"' "$C" | wc -l) 个；$(grep -o '"tag": *"\(OpenVPN[^"]*组\|OpenVPN自动测速[^"]*\|hp-ovpn-auto-[a-z]*\)"' "$C" | sed 's/.*"\([^"]*\)"$/\1/' | tr '\n' ' ')"
  fi
  grep 'OpenVPN 自动测速组' "$L" 2>/dev/null | tail -n 2 | sed 's/^.*\[DAEMON\] /日志：/'
  API=$(jsonfilter -i "$C" -e '@.experimental.clash_api.external_controller' 2>/dev/null); [ -n "$API" ] || API=127.0.0.1:9097
  SEC=$(jsonfilter -i "$C" -e '@.experimental.clash_api.secret' 2>/dev/null)
  UT=''
  grep -q '"OpenVPN自动测速"' "$C" 2>/dev/null && UT='OpenVPN%E8%87%AA%E5%8A%A8%E6%B5%8B%E9%80%9F'
  grep -q '"OpenVPN自动测速组"' "$C" 2>/dev/null && UT='OpenVPN%E8%87%AA%E5%8A%A8%E6%B5%8B%E9%80%9F%E7%BB%84'
  grep -q '"hp-ovpn-auto-ut"' "$C" 2>/dev/null && UT='hp-ovpn-auto-ut'
  if [ -n "$UT" ]; then
    now=$(curl -s -m 5 ${SEC:+-H "Authorization: Bearer $SEC"} "http://$API/proxies/$UT" | jsonfilter -e '@.now' 2>/dev/null)
    echo "测速组当前选中：${now:-（还没测完，稍后再看）}"
  fi
  code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null)
  echo "Google 测试：$code"
}

[ "$MODE" = status ] && { status; exit 0; }

if [ "$MODE" != undo ] && { ! grep -q 'HP_OVPN_AUTO_V1' "$G" 2>/dev/null || ! grep -q "'tailscale', 'hp-ovpn-auto'" "$U" 2>/dev/null; }; then
  echo '一体化脚本是旧版（生成器或节点清理还不认得 OpenVPN 自动测速组）。先执行：sh /tmp/homeproxy-ui-layer.sh install'
  exit 1
fi

rm -f /var/run/rpcd/uci-*/homeproxy 2>/dev/null

match_sec() { # $1 = 显示名 $2 = 内置 source
  for pass in name source; do
    for s in $(uci show homeproxy 2>/dev/null | sed -n "s/^homeproxy\.\([^.=]*\)=app_rule$/\1/p"); do
      [ "$(uci -q get homeproxy.$s.node)" = balancer ] && continue
      uci show homeproxy.$s 2>/dev/null | grep -q '国外视频' && continue
      if [ $pass = name ]; then uci show homeproxy.$s 2>/dev/null | grep -Fq "$1" && { echo "$s"; return 0; }
      else [ "$(uci -q get homeproxy.$s.source)" = "$2" ] && { echo "$s"; return 0; }; fi
    done
  done
  return 1
}

if [ "$MODE" = undo ]; then NEW=main-out; else NEW=hp-ovpn-auto; fi
n=0
for pair in '油管视频|youtube' 'AI 服务（非大陆）|ai_noncn' '代码托管|github' '奈飞与CF网络|cloudflare'; do
  name="${pair%%|*}"; src="${pair##*|}"
  s=$(match_sec "$name" "$src") || { echo "没找到分流规则：$name（跳过）"; continue; }
  uci set homeproxy.$s.node="$NEW"
  echo "$name → homeproxy.$s.node=$NEW"
  n=$((n + 1))
done
if [ "$MODE" != undo ] && uci -q get homeproxy.hp_ovpn_test >/dev/null; then
  uci delete homeproxy.hp_ovpn_test && echo '已删除测试规则 hp_ovpn_test'
fi
uci commit homeproxy

echo "已修改 $n 条规则，重启 HomeProxy 并等新配置生成（节点多时要几十秒）……"
T0=$(date +%s)
/etc/init.d/homeproxy restart >/dev/null 2>&1
i=0
while [ $i -lt 120 ]; do
  [ -f "$C" ] && [ "$(date -r "$C" +%s 2>/dev/null || echo 0)" -ge "$T0" ] && pidof hiddify-core >/dev/null && break
  sleep 2; i=$((i + 2))
done
[ $i -ge 120 ] && echo '等了 2 分钟新配置还没生成 / 核心没起来，下面是现状和日志：' && logread -e homeproxy 2>/dev/null | tail -n 15
sleep 5
status
