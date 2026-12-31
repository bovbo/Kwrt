#!/bin/sh
# 在 LAN 客户端上运行：验证大陆直连不泄漏，以及 IPv4/IPv6 出口是否走代理。
# 用法：sh lan-check.sh [代理地址，例如 http://10.0.0.1:5330]
PROXY="${1:-}"

code() {
	# code <描述> <curl 参数...>；连通（非 000）返回 0，否则返回 1
	desc="$1"; shift
	out="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" 2>/dev/null)"
	if [ -n "$out" ] && [ "$out" != "000" ]; then
		case "$out" in
		2*|3*) echo "$desc: 通过（HTTP $out）" ;;
		*) echo "$desc: 已连通（HTTP $out）" ;;
		esac
		return 0
	fi
	echo "$desc: 失败"
	return 1
}

is_v4() {
	echo "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
}

is_v6() {
	case "$1" in
	*:*) return 0 ;;
	*) return 1 ;;
	esac
}

# trace_ip 把 Cloudflare trace 输出里的 ip= 行提取出来
trace_ip() {
	sed -n 's/^ip=//p' | head -n 1
}

# query_ip <family> <代理地址>：依次尝试多个出口 IP 目标，只接受对应族的地址
query_ip() {
	family="$1"; proxy="$2"
	if [ "$family" = "4" ]; then
		for u in https://api4.ipify.org https://www.cloudflare.com/cdn-cgi/trace; do
			ip="$(curl -s --max-time 8 -x "$proxy" "$u" 2>/dev/null | trace_ip)"
			if is_v4 "$ip"; then echo "$ip"; return 0; fi
		done
	else
		for u in https://api6.ipify.org https://ipv6.ident.me https://ipv6.ip.sb; do
			ip="$(curl -s --max-time 8 -x "$proxy" "$u" 2>/dev/null | tr -d ' \r\n')"
			if is_v6 "$ip"; then echo "$ip"; return 0; fi
		done
	fi
	return 1
}

echo "== 直连大陆 IPv4（不经过代理，应成功）=="
code "直连 IPv4 www.baidu.com" -4 https://www.baidu.com/
echo "== 直连大陆 IPv6（本机有 IPv6 时，应成功）=="
code "直连 IPv6 www.baidu.com" -6 https://www.baidu.com/

if [ -n "$PROXY" ]; then
	echo "== 经代理出口 IPv4 =="
	if code "代理 IPv4 连通性 www.google.com" -x "$PROXY" https://www.google.com/generate_204; then
		conn4=ok
	else
		conn4=bad
	fi
	ip4="$(query_ip 4 "$PROXY")"
	if [ -n "$ip4" ]; then
		echo "代理 IPv4 出口 IP: $ip4"
	elif [ "$conn4" = "ok" ]; then
		echo "代理 IPv4 出口 IP: 查询失败（IPv4 连通性已通过，不算出口失败）"
	else
		echo "代理 IPv4 出口 IP: 查询失败（IPv4 连通性也失败）"
	fi

	echo "== 经代理出口 IPv6 =="
	if code "代理 IPv6 连通性 ipv6.google.com" -x "$PROXY" https://ipv6.google.com/generate_204; then
		conn6=ok
	else
		conn6=bad
	fi
	ip6="$(query_ip 6 "$PROXY")"
	if [ -n "$ip6" ]; then
		echo "代理 IPv6 出口 IP: $ip6"
	elif [ "$conn6" = "ok" ]; then
		echo "代理 IPv6 出口 IP: 查询失败（IPv6 连通性已通过，不算出口失败）"
	else
		echo "代理 IPv6 出口 IP: 查询失败（IPv6 连通性也失败）"
	fi
fi

echo "== 大陆目标连通性（应成功）=="
code "大陆 IPv4 223.5.5.5" -4 http://223.5.5.5/
