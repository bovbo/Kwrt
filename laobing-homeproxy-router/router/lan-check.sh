#!/bin/sh
# 在 LAN 客户端上运行：验证大陆直连不泄漏，以及 IPv4/IPv6 出口是否走代理。
# 用法：sh lan-check.sh [代理地址，例如 http://10.0.0.1:5330]
PROXY="${1:-}"
code() {
	# code <描述> <curl 参数...>
	desc="$1"; shift
	out="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" 2>/dev/null)"
	if [ -n "$out" ] && [ "$out" != "000" ]; then
		case "$out" in
		2*|3*) echo "$desc: 通过（HTTP $out）" ;;
		*) echo "$desc: 已连通（HTTP $out）" ;;
		esac
	else
		echo "$desc: 失败"
	fi
}
echo "== 直连大陆 IPv4（不经过代理，应成功）=="
code "直连 IPv4 www.baidu.com" -4 https://www.baidu.com/
echo "== 直连大陆 IPv6（本机有 IPv6 时，应成功）=="
code "直连 IPv6 www.baidu.com" -6 https://www.baidu.com/
if [ -n "$PROXY" ]; then
	echo "== 经代理出口 IPv4/IPv6 =="
	code "代理 IPv4 www.google.com" -x "$PROXY" https://www.google.com/generate_204
	ip4="$(curl -s --max-time 12 -x "$PROXY" https://api.ipify.org 2>/dev/null)"
	[ -n "$ip4" ] && echo "代理 IPv4 出口 IP: $ip4" || echo "代理 IPv4 出口 IP 获取失败"
	code "代理 IPv6 ipv6.google.com" -x "$PROXY" https://ipv6.google.com/generate_204
	ip6="$(curl -s --max-time 12 -x "$PROXY" https://api6.ipify.org 2>/dev/null)"
	[ -n "$ip6" ] && echo "代理 IPv6 出口 IP: $ip6" || echo "代理 IPv6 出口 IP 获取失败"
fi
echo "== 大陆目标连通性（应成功）=="
code "大陆 IPv4 223.5.5.5" -4 http://223.5.5.5/
