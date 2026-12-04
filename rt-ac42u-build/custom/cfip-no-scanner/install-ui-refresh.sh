# Read the TARGET router's local system date, not the build machine's date.
CFIP_INSTALL_DATE="$(date +%Y.%m.%d)"
case "$CFIP_INSTALL_DATE" in
    [0-9][0-9][0-9][0-9].[0-9][0-9].[0-9][0-9]) ;;
    *) echo "无法读取系统日期，停止安装界面更新"; exit 1 ;;
esac
CFIP_INSTALLED_VERSION="v__BASE_VERSION__-$CFIP_INSTALL_DATE"
CFIP_VIEW_DIR="$R/www/luci-static/resources/view/cfip"
CFIP_MENU="$R/usr/share/luci/menu.d/luci-app-cfip.json"
# A new module URL defeats browser HTTP/module caches without editing any
# global LuCI/theme resource or requiring users to clear all browser data.
CFIP_VIEW_ID="main_cfip_$(date +%s)_$$"
for f in "$R/usr/bin/cfip" "$CFIP_VIEW_DIR/main.js"; do
    sed "s/__BUILD_VERSION__/$CFIP_INSTALLED_VERSION/g" "$f" > "$f.cfip-new" || exit 1
    cat "$f.cfip-new" > "$f" || exit 1
    rm -f "$f.cfip-new"
done
cp "$CFIP_VIEW_DIR/main.js" "$CFIP_VIEW_DIR/$CFIP_VIEW_ID.js" || exit 1
sed "s@cfip/main\"@cfip/$CFIP_VIEW_ID\"@g" "$CFIP_MENU" > "$CFIP_MENU.cfip-new" || exit 1
mv "$CFIP_MENU.cfip-new" "$CFIP_MENU" || exit 1
# Delete only aliases made by this installer, never unrelated app files.
for f in "$CFIP_VIEW_DIR"/main_cfip_*.js; do
    [ "$f" = "$CFIP_VIEW_DIR/$CFIP_VIEW_ID.js" ] || rm -f "$f"
done
# Modern LuCI uses luci-indexcache.*.json AND luci-modulecache directories.
rm -f "$R/tmp/luci-indexcache"* 2>/dev/null
rm -rf "$R/tmp/luci-modulecache" "$R/tmp/luci-modulecache/"* 2>/dev/null
if [ -z "$R" ]; then
    # restart, not reload: discard rpcd's in-memory LuCI menu/module cache.
    /etc/init.d/rpcd restart >/dev/null 2>&1 || echo "提示：rpcd 重启失败，请检查服务状态"
fi
