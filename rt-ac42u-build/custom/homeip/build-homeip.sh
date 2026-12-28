#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd)"
GO_BIN="${GO_BIN:-go}"
OUTDIR="${1:-$ROOT/out}"
WORKDIR="${2:-$ROOT/work}"
ARCH_PKG="${ARCH_PKG:-arm_cortex-a7_neon-vfpv4}"
USQUE_REF="671805cc9fd54748ace416710c886d556fb33bd0"

mkdir -p "$OUTDIR" "$WORKDIR"
cd "$ROOT"
"$GO_BIN" test ./...
"$GO_BIN" vet ./...

USQUE_SRC="$WORKDIR/usque"
if [ ! -d "$USQUE_SRC/.git" ]; then
  git clone --filter=blob:none https://github.com/Diniboy1123/usque.git "$USQUE_SRC"
fi
git -C "$USQUE_SRC" fetch --depth 1 origin "$USQUE_REF"
git -C "$USQUE_SRC" checkout -q --detach "$USQUE_REF"
grep -q '^go 1\.27\.5$' "$USQUE_SRC/go.mod" || {
  echo "usque 源码 Go 版本不匹配（需要 Go 1.27.5）" >&2
  exit 1
}

STAGE="$WORKDIR/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/usr/bin" "$STAGE/etc/init.d" "$STAGE/etc/rc.d" \
  "$STAGE/usr/share/rpcd/ucode" "$STAGE/usr/share/rpcd/acl.d" \
  "$STAGE/usr/share/luci/menu.d" "$STAGE/www/luci-static/resources/view/homeproxy"
install -D -m 0644 "$ROOT/keep.d/homeip" "$STAGE/lib/upgrade/keep.d/homeip"

export CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 GOTOOLCHAIN=local
"$GO_BIN" build -trimpath -ldflags="-s -w" -o "$STAGE/usr/bin/homeipd" .
(
  cd "$USQUE_SRC"
  "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$STAGE/usr/bin/usque" .
)

for bin in "$STAGE/usr/bin/homeipd" "$STAGE/usr/bin/usque"; do
  file "$bin"
  readelf -h "$bin" | grep -Eq 'Class:[[:space:]]+ELF32' || {
    echo "$bin 不是 ELF32" >&2; exit 1;
  }
  readelf -h "$bin" | grep -Eq 'Machine:[[:space:]]+ARM$' || {
    echo "$bin 不是 ARM ELF" >&2; exit 1;
  }
done

install -m 0755 "$ROOT/files/homeip.init" "$STAGE/etc/init.d/homeip"
ln -sf ../init.d/homeip "$STAGE/etc/rc.d/S99homeip"
install -m 0755 "$ROOT/files/luci.homeip" "$STAGE/usr/share/rpcd/ucode/luci.homeip"
install -m 0644 "$ROOT/files/luci-app-homeip.json" "$STAGE/usr/share/rpcd/acl.d/luci-app-homeip.json"
install -m 0644 "$ROOT/files/homeip-menu.json" "$STAGE/usr/share/luci/menu.d/luci-app-homeip.json"
install -m 0644 "$ROOT/files/homeip.js" "$STAGE/www/luci-static/resources/view/homeproxy/homeip.js"

(
  cd "$STAGE"
  tar --owner=0 --group=0 --numeric-owner --sort=name -czf "$WORKDIR/data.tar.gz" .
)

mkdir -p "$STAGE/control"
cat > "$STAGE/control/control" <<EOF
Package: homeip
Version: 0.1.0-r1
Depends: libc, openvpn-openssl, kmod-tun, ip-full, ca-bundle, curl, ucode, luci-app-homeproxy
Source: https://github.com/zjh012600/laobing-homeip-windows (router port)
Section: net
Architecture: $ARCH_PKG
Installed-Size: $(du -sb "$STAGE/usr" "$STAGE/etc" "$STAGE/www" | awk '{s+=$1} END{print s}')
Description: VPNGate free residential egress manager for HomeProxy (ARMv7, no VPS)
EOF
cat > "$STAGE/control/postinst" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] || {
  rm -f /tmp/luci-indexcache.* 2>/dev/null
  rm -rf /tmp/luci-modulecache/ 2>/dev/null
  killall -HUP rpcd 2>/dev/null || true
  /etc/init.d/homeip enable 2>/dev/null || true
  /etc/init.d/homeip start 2>/dev/null || true
}
exit 0
EOF
cat > "$STAGE/control/prerm" <<'EOF'
#!/bin/sh
[ -n "${IPKG_INSTROOT}" ] || /etc/init.d/homeip stop 2>/dev/null || true
exit 0
EOF
chmod 0755 "$STAGE/control/postinst" "$STAGE/control/prerm"
(
  cd "$STAGE/control"
  tar --owner=0 --group=0 --numeric-owner --sort=name -czf "$WORKDIR/control.tar.gz" ./control ./postinst ./prerm
)

echo '2.0' > "$WORKDIR/debian-binary"
IPK="$OUTDIR/homeip_0.1.0-r1_${ARCH_PKG}.ipk"
(
  cd "$WORKDIR"
  tar --owner=0 --group=0 --numeric-owner -czf "$IPK" ./debian-binary ./data.tar.gz ./control.tar.gz
)
tar -xzOf "$IPK" ./control.tar.gz | tar -xzO ./control | grep -q '^Package: homeip
echo "Built $IPK ($(du -h "$IPK" | cut -f1))"

echo "Built $IPK ($(du -h "$IPK" | cut -f1))"
