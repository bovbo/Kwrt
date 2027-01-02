#!/bin/sh
# 云上老兵·家宽 路由端最小冒烟（RT-AC42U / Kwrt，root 执行）
# 用法：sh smoke.sh [安装包目录]
# 不给目录时默认用脚本所在目录；目录里有 install.sh 会先执行一次安装（可重复执行）。
# 每一步输出 PASS/FAIL/WARN，便于真机逐项确认。

BASE="${1:-$(cd "$(dirname "$0")" && pwd)}"
PASS=0
FAIL=0

step() { printf '\n== %s ==\n' "$1"; }
ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1"; }
warn() { echo "WARN: $1"; }

jget() {
	command -v jsonfilter >/dev/null 2>&1 || return 0
	printf '%s' "$1" | jsonfilter -e "$2" 2>/dev/null
}

if [ "$(id -u)" != "0" ]; then
	echo "请用 root 运行（sh smoke.sh）" >&2
	exit 1
fi

step "1. install.sh 与安装文件"
if [ -f "$BASE/install.sh" ]; then
	if sh "$BASE/install.sh" >/tmp/homeip-smoke-install.log 2>&1; then
		ok "install.sh 执行成功（日志 /tmp/homeip-smoke-install.log）"
	else
		bad "install.sh 执行失败，查看 /tmp/homeip-smoke-install.log"
		tail -n 20 /tmp/homeip-smoke-install.log
	fi
else
	warn "目录 $BASE 里没有 install.sh，跳过安装，只检查已安装文件"
fi

missing=""
for f in /usr/bin/homeipd /etc/init.d/homeip /etc/config/homeip \
	/etc/homeproxy/scripts/generate_client.uc \
	/usr/share/rpcd/ucode/luci.homeip \
	/usr/share/luci/menu.d/luci-app-homeip.json \
	/usr/share/rpcd/acl.d/luci-app-homeip.json \
	/www/luci-static/resources/view/homeproxy/homeip.js; do
	[ -e "$f" ] || missing="$missing $f"
done
if [ -z "$missing" ]; then
	ok "homeipd、init、UCI、HomeProxy 补丁、LuCI 文件都已安装"
else
	bad "缺少安装文件:$missing"
fi
if grep -q 'homeip_merge' /etc/homeproxy/scripts/generate_client.uc 2>/dev/null; then
	ok "generate_client.uc 含 homeip 补丁"
else
	bad "generate_client.uc 没有 homeip_merge（补丁未安装）"
fi
if [ -f /etc/homeproxy/scripts/generate_client.uc.homeip.orig ]; then
	ok "HomeProxy 原脚本备份存在"
else
	warn "没有 /etc/homeproxy/scripts/generate_client.uc.homeip.orig 备份（若本次安装前无 HomeProxy 可忽略）"
fi

step "2. homeipd run：procd 服务、首次刷新与 status"
/etc/init.d/homeip restart >/dev/null 2>&1 || true
i=0
while [ "$i" -lt 15 ]; do
	pidof homeipd >/dev/null 2>&1 && break
	i=$((i + 1))
	sleep 1
done
PID="$(pidof homeipd 2>/dev/null || true)"
if [ -n "$PID" ]; then
	ok "homeipd 进程在运行（PID $PID）"
else
	bad "homeipd 没有运行；执行 logread -e homeip 查看原因"
fi

# 首次刷新要拉排行源/订阅，最多等 60 秒看到节点
i=0
ST=""
while [ "$i" -lt 60 ]; do
	ST="$(homeipd status -c /etc/config/homeip 2>/dev/null || true)"
	NODES="$(jget "$ST" '@.nodes')"
	if [ -n "$NODES" ] && [ "$NODES" -gt 0 ] 2>/dev/null; then
		break
	fi
	if ! command -v jsonfilter >/dev/null 2>&1 && printf '%s' "$ST" | grep -q '"generated_at"'; then
		break
	fi
	i=$((i + 1))
	sleep 1
done
echo "--- homeipd status ---"
printf '%s\n' "$ST"
echo "----------------------"
if printf '%s' "$ST" | grep -q '"fragment"'; then
	ok "homeipd status 返回 JSON"
else
	bad "homeipd status 没有返回 JSON（服务未启动或配置读取失败）"
fi
NODES="$(jget "$ST" '@.nodes')"
ACTIVE="$(jget "$ST" '@.active_tunnels')"
MAXT="$(jget "$ST" '@.config.max_tunnels')"
if [ -n "$NODES" ]; then
	if [ "$NODES" -gt 0 ] 2>/dev/null; then
		ok "节点片段已有 $NODES 个节点（active_tunnels=$ACTIVE, max_tunnels=$MAXT）"
	else
		bad "节点数为 0（看 logread -e homeip 与 /var/run/homeip/profile.json）"
	fi
	if [ -n "$MAXT" ] && [ "$MAXT" -gt 0 ] 2>/dev/null && [ -n "$ACTIVE" ]; then
		if [ "$ACTIVE" -le "$MAXT" ] 2>/dev/null; then
			ok "隧道数未超上限：$ACTIVE <= $MAXT"
		else
			bad "隧道数超上限：$ACTIVE > $MAXT"
		fi
	fi
else
	warn "没有 jsonfilter 命令，跳过节点数/隧道数数值检查（看上面 JSON 里的 nodes 与 active_tunnels）"
fi
echo "--- logread -e homeip（最近 10 行）---"
logread -e homeip 2>/dev/null | tail -n 10 || true

step "3. homeipd refresh：在线刷新一次"
OUT="$(homeipd refresh -c /etc/config/homeip 2>&1)"
RC=$?
echo "$OUT"
if [ "$RC" -eq 0 ] && printf '%s' "$OUT" | grep -q '^ok:'; then
	ok "refresh 成功"
else
	bad "refresh 失败（退出码 $RC；离线环境看是否只是排行源/VPNGate 拉取失败，旧片段会保留）"
fi

step "4. homeipd verify：真实出口端到端校验"
VOUT="$(homeipd verify -c /etc/config/homeip 2>&1)"
RC=$?
echo "$VOUT"
if [ "$RC" -eq 0 ] && printf '%s' "$VOUT" | grep -q '"ok": true'; then
	ok "verify 通过（TCP/UDP/大陆直连/nft 校验看 checks 明细）"
else
	bad "verify 未通过（退出码 $RC）：先确认 HomeProxy 正在运行、节点可用、hiddify-core 带 openvpn/masque 标签"
fi

step "5. ucode 语法检查"
if command -v ucode >/dev/null 2>&1; then
	for f in /etc/homeproxy/scripts/generate_client.uc /usr/share/rpcd/ucode/luci.homeip; do
		if ucode -c "$f" >/tmp/homeip-smoke-ucode.log 2>&1; then
			ok "ucode 语法通过：$f"
		else
			bad "ucode 语法失败：$f"
			cat /tmp/homeip-smoke-ucode.log
		fi
	done
else
	bad "没有 ucode 命令，无法检查 ucode 语法（LuCI 依赖 ucode，请先确认已安装）"
fi

step "6. LuCI rpcd 后端（ubus luci.homeip）"
/etc/init.d/rpcd restart >/dev/null 2>&1 || true
sleep 2
LJ="$(ubus call luci.homeip status 2>&1)"
RC=$?
echo "$LJ"
if [ "$RC" -eq 0 ] && printf '%s' "$LJ" | grep -q '"ok": true'; then
	ok "ubus call luci.homeip status 正常返回 ok=true"
else
	bad "LuCI 后端调用失败（退出码 $RC；检查 /usr/share/rpcd/ucode/luci.homeip 与 /usr/share/rpcd/acl.d/luci-app-homeip.json，重启 rpcd）"
fi

step "7. 片段节点与 HomeProxy UCI 段一致"
LN="$(jget "$LJ" '@.nodes')"
SECTIONS="$(uci -q show homeproxy 2>/dev/null | grep -c '^homeproxy\.homeip_[A-Za-z0-9_]*=node' || true)"
echo "片段节点=$LN，/etc/config/homeproxy 的 homeip_ 段=$SECTIONS"
if [ -n "$LN" ] && [ "$LN" = "$SECTIONS" ]; then
	ok "HomeProxy 节点段数量与片段一致（$SECTIONS）"
elif [ -z "$LN" ]; then
	warn "没有 jsonfilter 或 LuCI 后端状态，跳过数量比对"
else
	bad "HomeProxy 节点段数量与片段不一致（片段 $LN，UCI $SECTIONS）：检查 homeipd 日志里的“写入 HomeProxy 节点”错误"
fi

printf '\n汇总：PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
