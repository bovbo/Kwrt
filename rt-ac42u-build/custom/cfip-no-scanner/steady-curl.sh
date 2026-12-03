#!/bin/sh
# Internal final-candidate download helper. No CIDR search, DNS writes or scanner installation.
set -u
[ "$#" = 7 ] || exit 2
ip=$1; count=$2; warm=$3; duration=$4; cap=$5; mark=$6; hostoffset=$7
case "$ip" in ''|*[!0-9a-fA-F:.]*) exit 2;; esac
for n in "$count" "$warm" "$duration" "$cap" "$hostoffset"; do
    case "$n" in ''|*[!0-9]*) exit 2;; esac
done
case "$mark" in 0x*) case "${mark#0x}" in ''|*[!0-9a-fA-F]*) exit 2;; esac;; *) case "$mark" in ''|*[!0-9]*) exit 2;; esac;; esac
[ "$count" -ge 1 ] && [ "$count" -le 16 ] && [ "$warm" -le 9000 ] &&
[ "$duration" -ge 1000 ] && [ "$duration" -le 10000 ] &&
[ "$cap" -ge 65536 ] && [ "$cap" -le 200000000 ] || exit 2
[ "$(printf '%d' "$mark" 2>/dev/null)" -gt 0 ] || { echo '{"ok":false,"error":"稳态测速需要非零放行标记"}'; exit 1; }
command -v nft >/dev/null 2>&1 || { echo '{"ok":false,"error":"缺少 nft，不能保证绕开透明代理；拒绝测速"}'; exit 1; }
/usr/bin/cfip-bypass "$mark" >&2 || exit 1
work=$(mktemp -d /tmp/cfip-steady.XXXXXX) || exit 1
chmod 700 "$work"
table=cfip_steady_$$
pids=''
cleanup() {
    trap - EXIT INT TERM HUP
    [ -z "$pids" ] || kill $pids 2>/dev/null || :
    nft delete table inet "$table" >/dev/null 2>&1 || :
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
base=$((49152 + ($$ % 1000) * 16))
last=$((base + count - 1))
family=ip
addrtype=ipv4_addr
case "$ip" in *:*) family=ip6; addrtype=ipv6_addr;; esac
# Scoped to this candidate's TCP/443 and helper-owned source-port range; does
# not bypass the entire IP or change HomeProxy configuration. Cleaned on exit.
if ! nft -f - <<EOF
add table inet $table
add chain inet $table output { type route hook output priority -301; policy accept; }
add set inet $table target { type $addrtype; flags timeout; timeout 45s; elements = { $ip }; }
add rule inet $table output $family daddr @target tcp dport 443 tcp sport $base-$last meta mark set $mark
EOF
then
    echo '{"ok":false,"error":"无法建立测速临时放行规则；拒绝使用可能经过代理的结果"}'
    exit 1
fi
per=$((cap / count))
epoch=$(ucode -e 'let t = clock(true); print(t[0] + t[1] / 1000000000.0);') || exit 1
case "$epoch" in ''|*[!0-9.]*) exit 1;; esac
i=0
while [ "$i" -lt "$count" ]; do
    host=t$(((i + hostoffset) % 4)).speed.cloudflare.com
    ucode /usr/libexec/cfip-steady-worker.uc "$ip" "$host" "$((base + i))" "$warm" "$duration" "$per" "$work/$i.meta" "$epoch" >"$work/$i.json" 2>"$work/$i.err" &
    pids="$pids $!"
    i=$((i + 1))
done
for pid in $pids; do wait "$pid" || :; done
pids=''
i=0
while [ "$i" -lt "$count" ]; do
    if [ -s "$work/$i.json" ]; then cat "$work/$i.json"; else echo '{"ok":false,"error":"测速计数进程未返回结果"}'; fi
    i=$((i + 1))
done
