#!/bin/sh
# HP_CN_IP_MERGE_V1
# Rebuild the China IPv4/IPv6 lists from fresh IPCIDR-CHINA and Sukka sources.
# SukkaW/Surge source is CC BY-SA 2.0. Never use yesterday's merged file as input.
set -u

SCRIPTS_DIR="/etc/homeproxy/scripts"
RESOURCES_DIR="/etc/homeproxy/resources"
RUN_DIR="/var/run/homeproxy"
LOG_PATH="$RUN_DIR/homeproxy.log"
MERGER="$SCRIPTS_DIR/homeproxy-cn-ip-merge.awk"

log_msg() {
  printf '%s [CHINA_IP] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo now)" "$*" >> "$LOG_PATH" 2>/dev/null || true
}

fetch_one() {
  _url="$1"; _out="$2"; _try=1
  while [ "$_try" -le 2 ]; do
    rm -f "$_out"
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
      wget -q -T 15 -O "$_out" "$_url" >/dev/null 2>&1
    [ -s "$_out" ] && return 0
    _try=$((_try + 1))
    [ "$_try" -gt 2 ] || sleep 1
  done
  rm -f "$_out"
  return 1
}

fetch_any() {
  _out="$1"; shift
  for _url in "$@"; do
    fetch_one "$_url" "$_out" && return 0
  done
  return 1
}

tmpdir=""
stage=""
ver_stage=""
fail() {
  log_msg "IPv$family update failed: $*; existing china_ip$family.txt preserved."
  [ -z "$tmpdir" ] || rm -rf "$tmpdir"
  [ -z "$stage" ] || rm -f "$stage"
  [ -z "$ver_stage" ] || rm -f "$ver_stage"
  exit 1
}

family=""
[ "$#" -gt 0 ] && family="$1"
case "$family" in
  4)
    old_name="ipv4.txt"; sukka_name="china_ip.conf"; sukka_kind="IP-CIDR"
    min_base=3500; min_sukka=3000; min_merged=3000
    ;;
  6)
    old_name="ipv6.txt"; sukka_name="china_ip_ipv6.conf"; sukka_kind="IP-CIDR6"
    min_base=950; min_sukka=1000; min_merged=700
    ;;
  *)
    echo "Usage: $0 4|6" >&2
    exit 2
    ;;
esac

[ -s "$MERGER" ] || { log_msg "CIDR merge helper missing: $MERGER"; exit 1; }
mkdir -p "$RESOURCES_DIR" "$RUN_DIR" || exit 1

lockdir="$RUN_DIR/update_resources-china-ip$family.lock"
if ! mkdir "$lockdir" 2>/dev/null; then
  log_msg "IPv$family merge task already running."
  exit 2
fi
trap 'rm -rf "$tmpdir"; rm -f "$stage" "$ver_stage"; rm -rf "$lockdir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

tmpdir="$(mktemp -d "$RUN_DIR/china-ip$family.XXXXXX")" || exit 1
base_raw="$tmpdir/base.raw"; sukka_raw="$tmpdir/sukka.raw"
base_cidr="$tmpdir/base.cidrs"; sukka_cidr="$tmpdir/sukka.cidrs"
candidates="$tmpdir/candidates"; normalized="$tmpdir/normalized"
sorted="$tmpdir/sorted"; merged="$tmpdir/merged"

if ! fetch_any "$base_raw" \
  "https://gcore.jsdelivr.net/gh/1715173329/IPCIDR-CHINA@master/$old_name" \
  "https://fastly.jsdelivr.net/gh/1715173329/IPCIDR-CHINA@master/$old_name" \
  "https://raw.githubusercontent.com/1715173329/IPCIDR-CHINA/master/$old_name"; then
  fail "IPCIDR-CHINA source download failed"
fi

if ! fetch_any "$sukka_raw" "https://ruleset.skk.moe/List/ip/$sukka_name"; then
  fail "SukkaW/Surge source download failed"
fi

# IPCIDR-CHINA is a plain one-CIDR-per-line source. Reject unexpected rows.
if ! awk -v minimum="$min_base" '
  {
    line=$0; sub(/\r$/, "", line);
    sub(/^[ \t]+/, "", line); sub(/[ \t]+$/, "", line);
    if (line=="" || line ~ /^#/) next;
    if (line !~ /^[0-9A-Fa-f:.]+\/[0-9]+$/) { bad=1; next; }
    print line; count++;
  }
  END { if (bad || count<minimum) exit 1; }
' "$base_raw" > "$base_cidr"; then
  fail "IPCIDR-CHINA format/count validation failed"
fi

# Sukka is a Surge rule list. Only IP-CIDR / IP-CIDR6 rows are accepted;
# DOMAIN records and headers are deliberately ignored.
if ! awk -F, -v wanted="$sukka_kind" -v minimum="$min_sukka" '
  {
    sub(/\r$/, "", $0);
    if ($0 ~ /^#[ \t]*Size:[ \t]*[0-9]+[ \t]*$/) {
      header=$0; sub(/^#[ \t]*Size:[ \t]*/, "", header); sub(/[ \t]*$/, "", header);
      if (advertised && advertised != header+0) bad=1;
      advertised=header+0; next;
    }
    field=$1; sub(/^[ \t]+/, "", field); sub(/[ \t]+$/, "", field);
    if (field != wanted) next;
    value=$2; sub(/^[ \t]+/, "", value); sub(/[ \t]+$/, "", value);
    if (value=="") { bad=1; next; }
    print value; count++;
  }
  END { if (bad || !advertised || advertised<minimum || count!=advertised) exit 1; }
' "$sukka_raw" > "$sukka_cidr"; then
  fail "Sukka source format/count validation failed"
fi

cat "$base_cidr" "$sukka_cidr" > "$candidates" || fail "cannot combine source candidates"
awk -v family="$family" -v mode=normalize -f "$MERGER" "$candidates" > "$normalized" ||
  fail "CIDR/address-family validation failed"
LC_ALL=C sort -t '|' -k1,1n -k2,2 "$normalized" > "$sorted" ||
  fail "CIDR sorting failed"
awk -v family="$family" -v mode=compact -f "$MERGER" "$sorted" > "$merged" ||
  fail "CIDR de-duplication/containment pass failed"

count="$(wc -l < "$merged" | tr -d ' ')"
case "$count" in ''|*[!0-9]*) count=0 ;; esac
[ "$count" -ge "$min_merged" ] && [ -s "$merged" ] ||
  fail "merged CIDR count ($count) below safety threshold"

target="$RESOURCES_DIR/china_ip$family.txt"
ver_target="$RESOURCES_DIR/china_ip$family.ver"
stage="$RESOURCES_DIR/.china_ip$family.txt.$$"
ver_stage="$RESOURCES_DIR/.china_ip$family.ver.$$"
stamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date)"
{
  printf 'updated=%s\n' "$stamp"
  printf 'family=IPv%s\n' "$family"
  printf 'merged_cidrs=%s\n' "$count"
  printf 'source_sha256:\n'
  sha256sum "$base_raw" "$sukka_raw"
} > "$ver_stage" || fail "cannot write version metadata"
cat "$merged" > "$stage" && chmod 0644 "$stage" || fail "cannot stage merged list"

# stage is in RESOURCES_DIR, so replacement is atomic on the target filesystem.
mv -f "$stage" "$target" || fail "atomic replacement failed"
if ! mv -f "$ver_stage" "$ver_target"; then
  log_msg "IPv$family list updated but version metadata could not be replaced."
fi

log_msg "IPv$family updated from IPCIDR-CHINA + SukkaW/Surge: $count unique non-contained CIDRs."
rm -rf "$tmpdir"
exit 0
