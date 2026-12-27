#!/bin/sh
# Static verification for the build-time CFIP overlay:
# unpack the embedded plugin, apply custom/cfip-overlay/*.pl in name order,
# install custom/cfip-overlay/rootfs/*, then check required markers and options.
# This host has no ucode runtime, so this checks source text and config only.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
tr -d '\r' < "$ROOT/custom/cfip-install-v11.18.78.sh" \
  | sed -n "/^cat > \/tmp\/cfip.b64 <<'CFIP_B64_EOF'$/,/^CFIP_B64_EOF$/p" \
  | sed '1d;$d' | base64 -d > "$TMP/cfip.tgz"
mkdir -p "$TMP/r/etc/cfip" "$TMP/r/etc/config"
tar -xzf "$TMP/cfip.tgz" -C "$TMP/r" --no-same-owner
for p in "$ROOT"/custom/cfip-overlay/*.pl; do
  [ -e "$p" ] || continue
  perl "$p" "$TMP/r/usr/bin/cfip"
done
MAINJS="$TMP/r/www/luci-static/resources/view/cfip/main.js"
[ -f "$MAINJS" ] || { echo "  [缺] cfip 插件包界面文件 main.js"; exit 1; }
for p in "$ROOT"/custom/cfip-overlay/ui/*.pl; do
  [ -e "$p" ] || continue
  perl "$p" "$MAINJS"
done
if [ -d "$ROOT/custom/cfip-overlay/rootfs" ]; then
  cp -a "$ROOT/custom/cfip-overlay/rootfs/." "$TMP/r/"
  find "$TMP/r/usr/bin" -maxdepth 1 -name 'cfip-*' -type f -exec chmod 755 {} +
  [ ! -f "$TMP/r/etc/hotplug.d/firewall/99-cfip-cgroup-bypass" ] || chmod 755 "$TMP/r/etc/hotplug.d/firewall/99-cfip-cgroup-bypass"
fi
cp "$ROOT/custom/cfip-user-config" "$TMP/r/etc/config/cfip"
cp "$ROOT/custom/cfip-seed-pool.json" "$TMP/r/etc/cfip/pool.json"
CFIP="$TMP/r/usr/bin/cfip"
CFG="$TMP/r/etc/config/cfip"
fail=0
ck() {
  if eval "$2"; then echo "  [OK] $1"; else echo "  [缺] $1"; fail=1; fi
}
ck "base: zero-edge config" 'grep -Eq "^[[:space:]]*option ws_mode .off.[[:space:]]*$" "$CFG" && grep -Fq "c.ws_mode = " "$CFIP"'
ck "base: no custom dl_url/ws_path/probe_path" '! grep -Eq "^[[:space:]]*option (dl_url|ws_path|probe_path) .+[^[:space:]]" "$CFG"'
ck "01 scoped token" 'grep -Eq "^[[:space:]]*option api_token_scoped " "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_SCOPED_TOKEN" "$CFIP"'
ck "02 notify" 'grep -Eq "^[[:space:]]*option notify_on " "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_NOTIFY" "$CFIP"'
ck "03 dns mode" 'grep -Eq "^[[:space:]]*option dns_mode .multi." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_DNS_MODE" "$CFIP" && grep -Fq "count: ov_dns_want(C, '\''v4'\'')" "$CFIP"'
ck "04 gh sync" 'grep -Eq "^[[:space:]]*option gh_sync " "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_GHSYNC" "$CFIP"'
ck "05 tls monitor" 'grep -Eq "^[[:space:]]*option mon_tls_sni .cloudflare.com." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_TLS_MON" "$CFIP"'
ck "06 probe split" 'grep -Eq "^[[:space:]]*option probe_separation .1." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_PROBE_SPLIT" "$CFIP" && grep -Fq "speed.cloudflare.com" "$TMP/r/usr/libexec/cfip-steady-curl"'
ck "07 expand24" 'grep -Eq "^[[:space:]]*option expand24 .1." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_EXPAND24" "$CFIP"'
ck "08 trace 1034 filter" 'grep -Eq "^[[:space:]]*option trace_reject_1034 .1." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_TRACE1034" "$CFIP" && grep -Fq "ov_trace_ok(C, ip)" "$CFIP" && [ -x "$TMP/r/usr/bin/cfip-mark-curl" ] && grep -Fq "cfip-mark-curl" "$CFIP"'
ck "09 multi-stream" 'grep -Eq "^[[:space:]]*option stream_cap .16." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_STREAM" "$CFIP"'
ck "10 adaptive mode" 'grep -Eq "^[[:space:]]*option adaptive_mode .guarded." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_ADAPTIVE" "$CFIP"'
ck "11 rill learner" 'grep -Eq "^[[:space:]]*option rill_on .1." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_RILL" "$CFIP" && grep -Fq "ov_rill_load" "$CFIP"'
ck "12 unlock probe" 'grep -Eq "^[[:space:]]*option unlock_on " "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_UNLOCK" "$CFIP" && [ -x "$TMP/r/usr/bin/cfip-unlock" ] && grep -Fq "resolve" "$TMP/r/usr/bin/cfip-unlock" && grep -Fq "cfip-mark-curl" "$TMP/r/usr/bin/cfip-unlock"'
ck "13 ASN CIDR scan" 'grep -Eq "^[[:space:]]*option scan_cidrs " "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_CIDR" "$CFIP" && grep -Fq "ov_custom_cidrs(C, fam" "$CFIP"'
ck "14 panel upload" 'grep -Eq "^[[:space:]]*option panel_upload .0." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_PANEL" "$CFIP"'
ck "15 cgroup bypass" 'grep -Eq "^[[:space:]]*option bypass_mode .auto." "$CFG" && grep -Fq "LEE_CFIP_OVERLAY_CGROUP" "$CFIP" && [ -x "$TMP/r/usr/bin/cfip-cgroup-bypass" ] && grep -Fq "cgroup.procs" "$CFIP" && grep -Fq "cgroup v2 未生效" "$TMP/r/usr/bin/cfip-cgroup-bypass" && [ -x "$TMP/r/etc/hotplug.d/firewall/99-cfip-cgroup-bypass" ] && grep -Fq "rule_add" "$TMP/r/usr/bin/cfip-cgroup-bypass"'
ck "rootfs scripts: sh -n" 'for s in "$TMP/r/usr/bin/cfip-mark-curl" "$TMP/r/usr/bin/cfip-unlock" "$TMP/r/usr/bin/cfip-cgroup-bypass" "$TMP/r/etc/hotplug.d/firewall/99-cfip-cgroup-bypass"; do sh -n "$s" || exit 1; done'
ck "UI tab: 增强选项（15 项）" 'grep -Fq "LEE_CFIP_OVERLAY_UI" "$MAINJS" && grep -Fq "s.tab('\''enh'\'', '\''增强选项（15 项）'\'')" "$MAINJS"'
ck "UI options: all 15 overlay keys present" 'for k in api_token_scoped notify_on notify_tg_token notify_tg_chat notify_pushplus_token dns_mode max_records gh_sync gh_token gh_repo gh_branch gh_path mon_tls_sni probe_separation expand24 trace_reject_1034 stream_cap adaptive_mode rill_on rill_max unlock_on unlock_targets scan_cidrs panel_upload panel_url panel_token bypass_mode; do grep -Fq "'\''$k'\''" "$MAINJS" || exit 1; done'
ck "UI options: keys exist in shipped config" 'for k in api_token_scoped notify_on dns_mode max_records gh_sync mon_tls_sni probe_separation expand24 trace_reject_1034 stream_cap adaptive_mode rill_on rill_max unlock_on unlock_targets scan_cidrs panel_upload bypass_mode; do grep -Eq "^[[:space:]]*option $k " "$CFG" || exit 1; done'
ck "UI dropdown: readable dark select options" 'grep -Fq "cfip-enh-select-options" "$MAINJS" && grep -Fq -- "-webkit-text-fill-color:#e6f2ff!important" "$MAINJS"'
ck "ucode helpers: defined before first use" 'perl "$ROOT/tests/check-cfip-ucode-order.pl" "$CFIP" >/dev/null'
ck "06 probe split: no forward flag() call in loadcfg" '! sed -n "/^function loadcfg/,/^}/p" "$CFIP" | grep -q "flag("'
# FEATURE_CHECKS
[ "$fail" = 0 ]
