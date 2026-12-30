#!/bin/sh
# 云上老兵·家宽 路由端安装脚本（OpenWrt / Kwrt，需 root）
# 只装 homeipd 服务与 HomeProxy 接入补丁，不打包 hiddify-core，不动防火墙规则。
# 同时支持两种目录结构，可重复执行：
#   发布包（扁平）：install.sh、homeip.init、homeip.config、generate_client.uc、luci-app-homeip/
#   仓库内（router/）：install.sh、files/、homeproxy/、luci-app-homeip/
set -e

BASE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$BASE/homeip.init" ] && [ -f "$BASE/homeip.config" ]; then
	DATA_DIR="$BASE"
	HP_DIR="$BASE"
else
	DATA_DIR="$BASE/files"
	HP_DIR="$BASE/homeproxy"
fi
LUCI_DIR="$BASE/luci-app-homeip"

ARCH="$(uname -m)"
case "$ARCH" in
	x86_64|amd64) BIN_ARCH=amd64 ;;
	aarch64|arm64) BIN_ARCH=arm64 ;;
	armv7l|armv7*) BIN_ARCH=armv7 ;;
	mipsel|mipsle) BIN_ARCH=mipsle ;;
	mips) BIN_ARCH=mips ;;
	riscv64) BIN_ARCH=riscv64 ;;
	*) BIN_ARCH="$ARCH" ;;
esac

HP_SCRIPT="/etc/homeproxy/scripts/generate_client.uc"
HP_BACKUP="$HP_SCRIPT.homeip.orig"
HP_BASE="$HP_DIR/generate_client.uc.orig"

# find_homeipd 按优先级定位二进制：显式 HOMEIPD_BIN > 发布包 > 仓库上级目录。
find_homeipd() {
	if [ -n "${HOMEIPD_BIN:-}" ]; then
		if [ -f "$HOMEIPD_BIN" ]; then
			printf '%s\n' "$HOMEIPD_BIN"
			return 0
		fi
		echo "错误：HOMEIPD_BIN=$HOMEIPD_BIN 不存在或不是普通文件" >&2
		return 1
	fi
	for c in \
		"$BASE/homeipd-linux-$BIN_ARCH" \
		"$BASE/homeipd" \
		"$BASE/../homeipd-linux-$BIN_ARCH" \
		"$BASE/../homeipd"; do
		if [ -f "$c" ]; then
			printf '%s\n' "$c"
			return 0
		fi
	done
	echo "错误：找不到 homeipd 二进制（架构 $BIN_ARCH）：$BASE/homeipd-linux-$BIN_ARCH（可用 HOMEIPD_BIN=路径 指定）" >&2
	return 1
}

# list_has 判断 uci list 是否包含指定值（与 Go 侧 hasListValue 一致）。
list_has() {
	for v in $(uci -q get "homeproxy.config.$1" 2>/dev/null); do
		v="$(printf '%s' "$v" | tr -d "'\"")"
		[ "$v" = "$2" ] && return 0
	done
	return 1
}

# remove_homeip_sections 删掉 /etc/config/homeproxy 里 homeipd 写入的 homeip_ 段，
# 并清理指向它们的引用；卸载或还原 HomeProxy 前必须做，否则上游脚本会读到
# 未知的 type=homeip 节点。
remove_homeip_sections() {
	command -v uci >/dev/null 2>&1 || return 0
	secs="$(uci -q show homeproxy 2>/dev/null | sed -n 's/^homeproxy\.\(homeip_[A-Za-z0-9_]*\)=.*/\1/p' | sort -u)"
	[ -n "$secs" ] || return 0
	batch=""
	for s in $secs; do
		batch="$batch
delete homeproxy.$s"
		for list in main_urltest_nodes main_fallback_nodes main_balancer_nodes; do
			if list_has "$list" "$s"; then
				batch="$batch
del_list homeproxy.config.$list='$s'"
			fi
		done
	done
	mn="$(uci -q get homeproxy.config.main_node 2>/dev/null || true)"
	case "$mn" in
	homeip_*)
		batch="$batch
set homeproxy.config.main_node='nil'"
		;;
	esac
	printf '%s\ncommit homeproxy\n' "$batch" | uci batch >/dev/null 2>&1 || true
}

# put 拷贝文件并设置权限（BusyBox 环境可能没有 install 命令）。
put() {
	cp -f "$2" "$3" && chmod "$1" "$3"
}

if [ "$(id -u)" != "0" ]; then
	echo "请用 root 运行" >&2
	exit 1
fi

if [ "$1" = "--uninstall" ]; then
	[ -x /etc/init.d/homeip ] && /etc/init.d/homeip stop 2>/dev/null || true
	[ -x /etc/init.d/homeip ] && /etc/init.d/homeip disable 2>/dev/null || true
	rm -f /usr/bin/homeipd /etc/init.d/homeip /etc/config/homeip
	rm -f /usr/share/rpcd/ucode/luci.homeip
	rm -f /usr/share/luci/menu.d/luci-app-homeip.json /usr/share/rpcd/acl.d/luci-app-homeip.json
	rm -f /www/luci-static/resources/view/homeproxy/homeip.js
	rm -rf /var/run/homeip
	remove_homeip_sections
	if [ -f "$HP_BACKUP" ]; then
		mv -f "$HP_BACKUP" "$HP_SCRIPT"
		echo "已还原 HomeProxy generate_client.uc（来自备份）"
	elif [ -f "$HP_SCRIPT" ] && [ -f "$HP_BASE" ] && grep -q 'homeip_merge' "$HP_SCRIPT" 2>/dev/null; then
		# 没有备份但脚本仍是 homeip 补丁版：还原成随包上游基线
		put 0755 "$HP_BASE" "$HP_SCRIPT"
		echo "已还原 HomeProxy generate_client.uc（来自随包上游基线）"
	fi
	if [ -x /etc/init.d/homeproxy ] && /etc/init.d/homeproxy running >/dev/null 2>&1; then
		/etc/init.d/homeproxy reload >/dev/null 2>&1 || true
	fi
	echo "homeip 已卸载（HomeProxy 与 hiddify-core 保持不动）"
	exit 0
fi

for f in "$DATA_DIR/homeip.init" "$DATA_DIR/homeip.config" "$HP_DIR/generate_client.uc"; do
	if [ ! -f "$f" ]; then
		echo "错误：缺少安装文件 $f" >&2
		exit 1
	fi
done
if ! grep -q 'homeip_merge' "$HP_DIR/generate_client.uc" 2>/dev/null; then
	echo "错误：$HP_DIR/generate_client.uc 没有 homeip 补丁，拒绝安装" >&2
	exit 1
fi

BIN_SRC="$(find_homeipd)"

# 安装前先确认能安全替换 HomeProxy 脚本：HomeProxy 升级后脚本内容会变，
# 直接覆盖会把新版本降级成旧基线，所以默认拒绝，确认兼容后可用 HOMEIP_FORCE=1。
if [ -f "$HP_SCRIPT" ]; then
	if ! grep -q 'homeip_merge' "$HP_SCRIPT" 2>/dev/null; then
		if [ -f "$HP_BASE" ] && cmp -s "$HP_SCRIPT" "$HP_BASE"; then
			:
		elif [ "${HOMEIP_FORCE:-0}" = "1" ]; then
			echo "警告：$HP_SCRIPT 与随包的上游基线不一致，HOMEIP_FORCE=1 强制替换（请确认 HomeProxy 版本兼容）" >&2
		else
			echo "错误：$HP_SCRIPT 与随包的上游基线不一致（HomeProxy 可能已升级）。" >&2
			echo "      为避免覆盖新版脚本，已停止安装。确认兼容后可 HOMEIP_FORCE=1 sh install.sh 强制替换，或更新补丁后重试。" >&2
			exit 1
		fi
	fi
fi

[ -x /usr/bin/hiddify-core ] || echo "警告：没找到 /usr/bin/hiddify-core，请先安装 HomeProxy（XiaoHaiSly 版，带 openvpn/masque 构建标签）"

put 0755 "$BIN_SRC" /usr/bin/homeipd
put 0755 "$DATA_DIR/homeip.init" /etc/init.d/homeip
[ -f /etc/config/homeip ] || put 0600 "$DATA_DIR/homeip.config" /etc/config/homeip
mkdir -p /var/run/homeip

# 精简中文 LuCI 页面（不改 HomeProxy 主界面）
if [ -d "$LUCI_DIR" ]; then
	LUCI="$LUCI_DIR"
	mkdir -p /usr/share/rpcd/ucode /usr/share/luci/menu.d /usr/share/rpcd/acl.d /www/luci-static/resources/view/homeproxy
	put 0755 "$LUCI/root/usr/share/rpcd/ucode/luci.homeip" /usr/share/rpcd/ucode/luci.homeip
	put 0644 "$LUCI/root/usr/share/luci/menu.d/luci-app-homeip.json" /usr/share/luci/menu.d/luci-app-homeip.json
	put 0644 "$LUCI/root/usr/share/rpcd/acl.d/luci-app-homeip.json" /usr/share/rpcd/acl.d/luci-app-homeip.json
	put 0644 "$LUCI/htdocs/luci-static/resources/view/homeproxy/homeip.js" /www/luci-static/resources/view/homeproxy/homeip.js
	[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || true
	echo "已安装 LuCI 页面：服务 → HomeProxy → HomeIP 家宽"
fi

if [ -f "$HP_SCRIPT" ]; then
	if grep -q 'homeip_merge' "$HP_SCRIPT" 2>/dev/null; then
		# 已是补丁版：不覆盖原备份；缺备份时用随包上游基线补一份
		if [ ! -f "$HP_BACKUP" ] && [ -f "$HP_BASE" ]; then
			cp -p "$HP_BASE" "$HP_BACKUP"
		fi
	else
		# 上游原版（基线或强制替换）：备份当前实际版本，卸载时还原它
		cp -p "$HP_SCRIPT" "$HP_BACKUP"
	fi
	put 0755 "$HP_DIR/generate_client.uc" "$HP_SCRIPT"
	echo "已安装 HomeProxy generate_client.uc（原文件备份在 $HP_BACKUP）"
else
	echo "警告：没找到 $HP_SCRIPT，跳过 HomeProxy 补丁（未安装 HomeProxy？）"
fi

/etc/init.d/homeip enable
/etc/init.d/homeip restart

if [ -x /etc/init.d/homeproxy ] && /etc/init.d/homeproxy running >/dev/null 2>&1; then
	echo "重载 HomeProxy 使家宽节点生效…"
	/etc/init.d/homeproxy reload || true
fi

echo "完成。LuCI：服务 → HomeProxy → HomeIP 家宽；命令行：homeipd status / homeipd verify / homeipd speedtest"
echo "HomeProxy 的节点页会看到 homeip 节点（类型 homeip），可作为主节点或加入 URLTest / 故障转移列表。"
