#!/bin/sh
# 云上老兵·家宽 路由端安装脚本（OpenWrt / Kwrt，需 root）
# 只装 homeipd 服务与 HomeProxy 接入补丁，不打包 hiddify-core，不动防火墙规则。
set -e

BASE="$(cd "$(dirname "$0")" && pwd)"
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
BIN_SRC="${HOMEIPD_BIN:-$BASE/homeipd-linux-$BIN_ARCH}"
if [ -z "$HOMEIPD_BIN" ] && [ ! -f "$BIN_SRC" ] && [ -f "$BASE/homeipd" ]; then
	BIN_SRC="$BASE/homeipd"
fi
HP_SCRIPT="/etc/homeproxy/scripts/generate_client.uc"
HP_BACKUP="$HP_SCRIPT.homeip.orig"

if [ "$1" = "--uninstall" ]; then
	[ -x /etc/init.d/homeip ] && /etc/init.d/homeip stop 2>/dev/null || true
	[ -x /etc/init.d/homeip ] && /etc/init.d/homeip disable 2>/dev/null || true
	rm -f /usr/bin/homeipd /etc/init.d/homeip /etc/config/homeip
	rm -f /usr/share/rpcd/ucode/luci.homeip
	rm -f /usr/share/luci/menu.d/luci-app-homeip.json /usr/share/rpcd/acl.d/luci-app-homeip.json
	rm -f /www/luci-static/resources/view/homeproxy/homeip.js
	rm -rf /var/run/homeip
	if [ -f "$HP_BACKUP" ]; then
		mv -f "$HP_BACKUP" "$HP_SCRIPT"
		echo "已还原 HomeProxy generate_client.uc"
	fi
	echo "homeip 已卸载（HomeProxy 与 hiddify-core 保持不动）"
	exit 0
fi

if [ "$(id -u)" != "0" ]; then
	echo "请用 root 运行" >&2
	exit 1
fi

[ -x "$BIN_SRC" ] || [ -f "$BIN_SRC" ] || {
	echo "找不到 homeipd 二进制：$BIN_SRC（可用 HOMEIPD_BIN=路径 指定）" >&2
	exit 1
}

[ -x /usr/bin/hiddify-core ] || echo "警告：没找到 /usr/bin/hiddify-core，请先安装 HomeProxy（XiaoHaiSly 版，带 openvpn/masque 构建标签）"

install -m 0755 "$BIN_SRC" /usr/bin/homeipd
install -m 0755 "$BASE/homeip.init" /etc/init.d/homeip
[ -f /etc/config/homeip ] || install -m 0600 "$BASE/homeip.config" /etc/config/homeip
mkdir -p /var/run/homeip

# 精简中文 LuCI 页面（不改 HomeProxy 主界面）
if [ -d "$BASE/luci-app-homeip" ]; then
	LUCI="$BASE/luci-app-homeip"
	mkdir -p /usr/share/rpcd/ucode /usr/share/luci/menu.d /usr/share/rpcd/acl.d /www/luci-static/resources/view/homeproxy
	install -m 0755 "$LUCI/root/usr/share/rpcd/ucode/luci.homeip" /usr/share/rpcd/ucode/luci.homeip
	install -m 0644 "$LUCI/root/usr/share/luci/menu.d/luci-app-homeip.json" /usr/share/luci/menu.d/luci-app-homeip.json
	install -m 0644 "$LUCI/root/usr/share/rpcd/acl.d/luci-app-homeip.json" /usr/share/rpcd/acl.d/luci-app-homeip.json
	install -m 0644 "$LUCI/htdocs/luci-static/resources/view/homeproxy/homeip.js" /www/luci-static/resources/view/homeproxy/homeip.js
	[ -x /etc/init.d/rpcd ] && /etc/init.d/rpcd reload >/dev/null 2>&1 || true
	echo "已安装 LuCI 页面：服务 → HomeProxy → HomeIP 家宽"
fi

if [ -f "$HP_SCRIPT" ]; then
	[ -f "$HP_BACKUP" ] || cp -p "$HP_SCRIPT" "$HP_BACKUP"
	install -m 0755 "$BASE/generate_client.uc" "$HP_SCRIPT"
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
