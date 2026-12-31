#!/bin/sh
# 在 LAN 客户端上运行：验证大陆直连不泄漏，以及 IPv6 出口是否走代理。
# 用法：sh lan-check.sh [代理地址，例如 http://10.0.0.1:5330]
PROXY="${1:-}"
echo "== 直连大陆 IPv4（应不经过代理，能返回 CN IP）=="
curl -4 -s --max-time 8 https://1.1.1.1/cdn-cgi/trace | grep -E '^(ip|loc)=' || echo "IPv4 trace 失败"
echo "== 直连大陆 IPv6（本机有 IPv6 时）=="
curl -6 -s --max-time 8 https://[2606:4700:4700::1111]/cdn-cgi/trace | grep -E '^(ip|loc)=' || echo "无 IPv6 或 IPv6 trace 失败"
if [ -n "$PROXY" ]; then
  echo "== 经代理出口 IPv4/IPv6 =="
  curl -4 -x "$PROXY" -s --max-time 12 https://1.1.1.1/cdn-cgi/trace | grep -E '^(ip|loc)=' || echo "代理 IPv4 trace 失败"
  curl -6 -x "$PROXY" -s --max-time 12 https://[2606:4700:4700::1111]/cdn-cgi/trace | grep -E '^(ip|loc)=' || echo "代理 IPv6 trace 失败（节点可能不转发 IPv6）"
fi
echo "== 大陆目标连通性（应成功）=="
curl -4 -s -o /dev/null -w "223.5.5.5: %{http_code}\n" --max-time 8 http://223.5.5.5/ || echo "223.5.5.5 失败"
