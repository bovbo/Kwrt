#!/bin/sh
# HP_CN_IP_MERGE_V1
# Rebuild the China IPv4/IPv6 lists from fresh IPCIDR-CHINA and Sukka sources.
# SukkaW/Surge source is CC BY-SA 2.0. Never use yesterday's merged file as input.
# HP_CN_IP_LIVE_V1: optional china_ip{4,6}_custom.txt is merged in, the previous
# list is backed up once (*.before-fresh-merge.bak), and the running fw4 set
# homeproxy_mainland_addr_v{4,6} (generated list + china_ip_manual.txt) is
# refreshed with a single atomic `nft -f` transaction.
set -u

SCRIPTS_DIR="${HP_CN_SCRIPTS_DIR:-/etc/homeproxy/scripts}"
RESOURCES_DIR="${HP_CN_RESOURCES_DIR:-/etc/homeproxy/resources}"
RUN_DIR="${HP_CN_RUN_DIR:-/var/run/homeproxy}"
LOG_PATH="$RUN_DIR/homeproxy.log"
MERGER="$SCRIPTS_DIR/homeproxy-cn-ip-merge.awk"

log_msg() {
  printf '%s [CHINA_IP] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo now)" "$*" >> "$LOG_PATH" 2>/dev/null || true
}

# BusyBox may run its own wget applet ahead of PATH; prefer the real wget-ssl.
WGET="${HP_FETCH_WGET:-/usr/libexec/wget-ssl}" # HP_FETCH_WGET_V1
[ -x "$WGET" ] || WGET=wget

fetch_one() {
  _url="$1"; _out="$2"; _try=1
  while [ "$_try" -le 2 ]; do
    rm -f "$_out"
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
      "$WGET" -q -T 15 -O "$_out" "$_url" >/dev/null 2>&1 &&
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
custom_file="$RESOURCES_DIR/china_ip${family}_custom.txt"
if [ -e "$custom_file" ] || [ -L "$custom_file" ]; then
  [ -f "$custom_file" ] && [ ! -L "$custom_file" ] && [ -r "$custom_file" ] ||
    fail "china_ip${family}_custom.txt is not a readable regular file"
  awk '{ sub(/\r$/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); if ($0 == "" || $0 ~ /^#/) next; print }' \
    "$custom_file" >> "$candidates" || fail "cannot read china_ip${family}_custom.txt"
fi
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
backup="$RESOURCES_DIR/china_ip$family.before-fresh-merge.bak"
[ ! -L "$target" ] && [ ! -L "$backup" ] || fail "symlinked list or backup refused"
# Keep the very first pre-merge list once; it is never used as an input.
if [ -s "$target" ] && [ ! -e "$backup" ]; then
  cat "$target" > "$tmpdir/backup" && chmod 0644 "$tmpdir/backup" &&
    cmp -s "$target" "$tmpdir/backup" && mv -f "$tmpdir/backup" "$backup" ||
    fail "cannot back up previous china_ip$family.txt"
fi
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

# Live refresh: same content the firewall template would render after a reload
# (generated list + this family's valid china_ip_manual.txt entries), compacted
# so the interval set never sees overlaps; flush+add in ONE nft transaction.
NFT="${HP_NFT:-nft}"
nftset="homeproxy_mainland_addr_v$family"
if command -v "$NFT" >/dev/null 2>&1 && "$NFT" list set inet fw4 "$nftset" >/dev/null 2>&1; then
  manual="$RESOURCES_DIR/china_ip_manual.txt"
  cat "$target" > "$tmpdir/live.in" || fail "cannot stage live set"
  if [ -f "$manual" ] && [ ! -L "$manual" ]; then
    awk -v family="$family" -v minbits="$([ "$family" = 4 ] && echo 8 || echo 16)" '
      { sub(/\r$/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
      $0 == "" || $0 ~ /^#/ { next }
      family == 4 && $0 ~ /:/ { next }
      family == 6 && $0 !~ /:/ { next }
      { n = split($0, p, "/"); if (n == 2 && p[2] ~ /^[0-9]+$/ && p[2] + 0 >= minbits) print }
    ' "$manual" > "$tmpdir/manual.fam" 2>/dev/null || : > "$tmpdir/manual.fam"
    while IFS= read -r cidr; do
      if printf '%s\n' "$cidr" | awk -v family="$family" -v mode=normalize -f "$MERGER" >/dev/null 2>&1; then
        printf '%s\n' "$cidr" >> "$tmpdir/live.in"
      else
        log_msg "IPv$family manual CIDR ignored (invalid): $cidr"
      fi
    done < "$tmpdir/manual.fam"
  fi
  if awk -v family="$family" -v mode=normalize -f "$MERGER" "$tmpdir/live.in" > "$tmpdir/live.norm" &&
     LC_ALL=C sort -t '|' -k1,1n -k2,2 "$tmpdir/live.norm" > "$tmpdir/live.sorted" &&
     awk -v family="$family" -v mode=compact -f "$MERGER" "$tmpdir/live.sorted" > "$tmpdir/live.cidrs" &&
     [ -s "$tmpdir/live.cidrs" ]; then
    { printf 'flush set inet fw4 %s\n' "$nftset"
      printf 'add element inet fw4 %s {\n' "$nftset"
      sed 's/$/,/' "$tmpdir/live.cidrs"
      printf '}\n'; } > "$tmpdir/live.nft"
    if "$NFT" -f "$tmpdir/live.nft" >/dev/null 2>&1; then
      log_msg "IPv$family live nft set $nftset refreshed: $(wc -l < "$tmpdir/live.cidrs" | tr -d ' ') CIDRs."
    else
      log_msg "IPv$family list updated but live nft refresh failed (set unchanged); restart firewall to apply."
    fi
  else
    log_msg "IPv$family list updated but live nft set could not be prepared; restart firewall to apply."
  fi
fi
rm -rf "$tmpdir"
exit 0
