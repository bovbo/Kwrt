#!/bin/sh
# HP_CN_IP_MERGE_V1 HP_RESFIX11 HP_RESFIX12 HP_RESFIX13 HP_CN_IP_MERGE_V3 HP_CN_IP_MANUAL_V3 HP_CN_LIVE_GUARD_V1
# Rebuild the China IPv4/IPv6 lists from fresh IPCIDR-CHINA and Sukka sources.
# SukkaW/Surge source is CC BY-SA 2.0. Never use yesterday's merged file as input.
# HP_CN_IP_LIVE_V1: optional china_ip{4,6}_custom.txt is merged in, no
# persistent backup is kept (a legacy *.before-fresh-merge.bak is deleted
# after a successful update), and the running fw4 set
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

# HP_RESFIX11 HP_RESFIX13: gh-proxy(直连+代理)优先竞速, 首胜杀光, 单文件上限30秒;
# 第一梯队全挂立刻放第二梯队 (旧版全挂即 break, jsdelivr 等镜像从未尝试)
hp_proxy_ports() {
	_p="$(uci -q get homeproxy.infra.mixed_port 2>/dev/null)"
	[ -n "$_p" ] || _p="$(uci -q get homeproxy.config.mixed_port 2>/dev/null)"
	case "$_p" in ''|*[!0-9]*) _p=5330 ;; esac
	echo "$_p"
}
# hp_dl_one <out> <url> <mode:direct|端口> [header]
hp_dl_one() {
	_o="$1"; _u="$2"; _m="$3"; _h="${4:-}"
	if command -v curl >/dev/null 2>&1; then
		if [ "$_m" = direct ]; then
			exec env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
				curl -fsSL -4 --connect-timeout 4 --max-time 20 \
				${_h:+-H "$_h"} -o "$_o" "$_u" 2>/dev/null
			return 1
		fi
		exec curl -fsSL -x "http://127.0.0.1:$_m" --noproxy "" \
			--connect-timeout 4 --max-time 20 ${_h:+-H "$_h"} \
			-o "$_o" "$_u" 2>/dev/null && [ -s "$_o" ] && return 0
		return 1
	fi
	_w="${HP_FETCH_WGET:-/usr/libexec/wget-ssl}"
	[ -x "$_w" ] || _w=/usr/bin/wget
	[ -x "$_w" ] || _w=wget
	if [ "$_m" = direct ]; then
		exec env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
			"$_w" -q --timeout=8 --tries=1 ${_h:+--header="$_h"} \
			-O "$_o" "$_u" 2>/dev/null && [ -s "$_o" ] && return 0
		return 1
	fi
	exec env http_proxy="http://127.0.0.1:$_m" https_proxy="http://127.0.0.1:$_m" \
		"$_w" -q --timeout=8 --tries=1 ${_h:+--header="$_h"} \
		-O "$_o" "$_u" 2>/dev/null && [ -s "$_o" ] && return 0
	return 1
}
# hp_race_launch <dir> <tag> <url> <mode> <header>; 结果写入全局 _pids
hp_race_launch() {
	( _cp=""
	  trap '[ -n "$_cp" ] && kill "$_cp" 2>/dev/null; exit 1' TERM INT
	  hp_dl_one "$1/$2" "$3" "$4" "$5" & _cp=$!
	  wait "$_cp" && [ -s "$1/$2" ] && touch "$1/$2.ok"
	) &
	_pids="$_pids $!"
}
hp_race_killall() {
	[ -n "${_pids:-}" ] || return 0
	kill $_pids 2>/dev/null
	sleep 0.2 2>/dev/null || sleep 1
	kill -9 $_pids 2>/dev/null
	wait $_pids 2>/dev/null
	_pids=""
}
# HP_RESFIX11 hp_fetch_any <out> <header> <url...>
hp_fetch_any() {
	_out="$1"; _hdr="$2"; shift 2
	_gh=""; _rest=""
	for _u in "$@"; do
		_rest="$_rest $_u"
		if [ -z "$_hdr" ]; then
			case "$_u" in
				https://raw.githubusercontent.com/*|https://github.com/*)
					_gh="$_gh https://gh-proxy.com/$_u https://gh-proxy.org/$_u" ;;
			esac
		fi
	done
	_port="$(hp_proxy_ports)"
	_d="$(mktemp -d)" || return 1
	_pids=""; _i=0
	# 第一梯队: gh-proxy 直连+代理同时发; 无gh-proxy时全部镜像直连+代理
	if [ -n "$_gh" ]; then
		for _url in $_gh; do
			_i=$((_i + 1)); hp_race_launch "$_d" "a$_i" "$_url" direct "$_hdr"
			_i=$((_i + 1)); hp_race_launch "$_d" "a$_i" "$_url" "$_port" "$_hdr"
		done
	else
		for _url in $_rest; do
			_i=$((_i + 1)); hp_race_launch "$_d" "a$_i" "$_url" direct "$_hdr"
			_i=$((_i + 1)); hp_race_launch "$_d" "a$_i" "$_url" "$_port" "$_hdr"
		done
		_rest=""
	fi
	_tier2=0; _waited=0
	# 0.2秒轮询 x150 = 单文件总上限30秒 (单路 curl 自身 20 秒上限)
	while [ "$_waited" -lt 150 ]; do
		for _ok in "$_d"/*.ok; do
			[ -e "$_ok" ] || continue
			if cp "${_ok%.ok}" "$_out" && [ -s "$_out" ]; then
				hp_race_killall; rm -rf "$_d"; return 0
			fi
		done
		_alive=0
		for _pid in $_pids; do kill -0 "$_pid" 2>/dev/null && _alive=1; done
		# 2秒无胜者, 或第一梯队已全部失败: 第二梯队其余镜像直连+代理
		if [ "$_tier2" = 0 ] && [ -n "$_rest" ] && { [ "$_waited" -ge 10 ] || [ "$_alive" = 0 ]; }; then
			_tier2=1; _alive=1
			for _url in $_rest; do
				_i=$((_i + 1)); hp_race_launch "$_d" "b$_i" "$_url" direct "$_hdr"
				_i=$((_i + 1)); hp_race_launch "$_d" "b$_i" "$_url" "$_port" "$_hdr"
			done
		fi
		[ "$_alive" = 1 ] || break
		sleep 0.2 2>/dev/null || sleep 1
		_waited=$((_waited + 1))
	done
	# 最后一查(刚完成就到上限的情况)
	for _ok in "$_d"/*.ok; do
		[ -e "$_ok" ] || continue
		if cp "${_ok%.ok}" "$_out" && [ -s "$_out" ]; then
			hp_race_killall; rm -rf "$_d"; return 0
		fi
	done
	hp_race_killall; rm -rf "$_d"; rm -f "$_out"
	return 1
}
fetch_any() { _o="$1"; shift; hp_fetch_any "$_o" "" "$@"; }

tmpdir=""
stage=""
ver_stage=""
fail() {
  echo "IPv$family 更新失败：$*（旧库已保留）" >&2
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

# HP_RESFIX13 lock: never exit 2 for "busy" (the async RPC launcher uses 2 for
# "still running", so a stale mkdir lock left by a killed run made the
# resources page spin on "正在更新…" forever). flock is released by the kernel
# when the holder dies, so no stale lock can survive. A live holder is waited
# for; if it finished a successful update meanwhile, report that result.
ver_file="$RESOURCES_DIR/china_ip$family.ver"
ver_before="$(head -n 1 "$ver_file" 2>/dev/null || true)"
lockdir=""
legacy_lockdir="$RUN_DIR/update_resources-china-ip$family.lock"
lockfile="$RUN_DIR/update_resources-china-ip$family.flock"
hp_lock_wait="${HP_CN_LOCK_WAIT:-240}"
case "$hp_lock_wait" in ''|*[!0-9]*) hp_lock_wait=240 ;; esac
hp_waited_lock=0
if [ -d "$legacy_lockdir" ] && [ ! -L "$legacy_lockdir" ]; then
  # Pre-RESFIX13 mkdir lock: only removed when its owner is gone or it is old.
  hp_lpid="$(cat "$legacy_lockdir/pid" 2>/dev/null || true)"
  case "$hp_lpid" in ''|*[!0-9]*) hp_lpid="" ;; esac
  if [ -z "$hp_lpid" ] || ! kill -0 "$hp_lpid" 2>/dev/null; then
    rm -rf "$legacy_lockdir" && log_msg "IPv$family stale legacy lock removed."
  fi
fi
if command -v flock >/dev/null 2>&1 && [ ! -L "$lockfile" ] && exec 9>"$lockfile"; then
  if ! flock -n 9 2>/dev/null; then
    log_msg "IPv$family update already running; waiting up to ${hp_lock_wait}s."
    hp_waited_lock=1
    flock -w "$hp_lock_wait" 9 2>/dev/null || {
      echo "IPv$family 更新失败：另一个更新任务超过 ${hp_lock_wait} 秒仍未结束（旧库已保留）" >&2
      log_msg "IPv$family update skipped: another run still holds the lock."
      exit 1
    }
  fi
else
  # No flock: pid-stamped mkdir lock with stale-owner reclaim.
  lockdir="$legacy_lockdir"
  hp_i=0
  while ! mkdir "$lockdir" 2>/dev/null; do
    hp_lpid="$(cat "$lockdir/pid" 2>/dev/null || true)"
    case "$hp_lpid" in ''|*[!0-9]*) hp_lpid="" ;; esac
    if [ -z "$hp_lpid" ] || ! kill -0 "$hp_lpid" 2>/dev/null; then
      if [ "$hp_i" -ge 2 ] || [ -n "$hp_lpid" ]; then
        rm -rf "$lockdir"; log_msg "IPv$family stale lock removed."; continue
      fi
    fi
    hp_waited_lock=1
    hp_i=$((hp_i + 1))
    [ "$hp_i" -le "$hp_lock_wait" ] || {
      echo "IPv$family 更新失败：另一个更新任务超过 ${hp_lock_wait} 秒仍未结束（旧库已保留）" >&2
      exit 1
    }
    sleep 1
  done
  echo "$$" > "$lockdir/pid" 2>/dev/null || true
fi
trap 'rm -rf "$tmpdir"; rm -f "$stage" "$ver_stage"; [ -z "$lockdir" ] || rm -rf "$lockdir"' EXIT
if [ "$hp_waited_lock" = 1 ]; then
  hp_ver_now="$(head -n 1 "$ver_file" 2>/dev/null || true)"
  if [ -n "$hp_ver_now" ] && [ "$hp_ver_now" != "$ver_before" ]; then
    log_msg "IPv$family was just updated by the concurrent run ($hp_ver_now)."
    exit 0
  fi
fi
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
  "https://testingcf.jsdelivr.net/gh/1715173329/IPCIDR-CHINA@master/$old_name" \
  "https://raw.githubusercontent.com/1715173329/IPCIDR-CHINA/master/$old_name"; then
  fail "IPCIDR-CHINA source download failed"
fi

if ! fetch_any "$sukka_raw" "https://ruleset.skk.moe/List/ip/$sukka_name" "https://ruleset-mirror.skk.moe/List/ip/$sukka_name" "https://raw.githubusercontent.com/SukkaLab/ruleset.skk.moe/master/List/ip/$sukka_name" "https://gcore.jsdelivr.net/gh/SukkaLab/ruleset.skk.moe@master/List/ip/$sukka_name" "https://fastly.jsdelivr.net/gh/SukkaLab/ruleset.skk.moe@master/List/ip/$sukka_name"; then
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
  # HP_CN_MANUAL_WIDTH_V1: over-broad custom CIDRs (IPv4 </8, IPv6 </16) skipped,
  # never merged into the generated China list (0.0.0.0/0 would direct everything).
  awk -v minbits="$([ "$family" = 4 ] && echo 8 || echo 16)" '
    { sub(/\r$/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, ""); if ($0 == "" || $0 ~ /^#/) next;
      n = split($0, p, "/"); if (n == 2 && p[2] ~ /^[0-9]+$/ && p[2] + 0 < minbits) next; print }' \
    "$custom_file" >> "$candidates" || fail "cannot read china_ip${family}_custom.txt"
fi
awk -v family="$family" -v mode=normalize -f "$MERGER" "$candidates" > "$normalized" ||
  fail "CIDR/address-family validation failed"
LC_ALL=C sort "$normalized" > "$sorted" ||
  fail "CIDR sorting failed"
awk -v family="$family" -v mode=compact -f "$MERGER" "$sorted" > "$merged" ||
  fail "CIDR de-duplication/containment pass failed"

count="$(wc -l < "$merged" | tr -d ' ')"
case "$count" in ''|*[!0-9]*) count=0 ;; esac
[ "$count" -ge "$min_merged" ] && [ -s "$merged" ] ||
  fail "merged CIDR count ($count) below safety threshold"

target="$RESOURCES_DIR/china_ip$family.txt"
ver_target="$RESOURCES_DIR/china_ip$family.ver"
legacy_backup="$RESOURCES_DIR/china_ip$family.before-fresh-merge.bak"
[ ! -L "$target" ] || fail "symlinked list refused"
# No persistent backup: the old list stays in place until the staged list
# atomically replaces it, so a failed update already preserves it.
stage="$RESOURCES_DIR/.china_ip$family.txt.$$"
ver_stage="$RESOURCES_DIR/.china_ip$family.ver.$$"
stamp="$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date)"
# .ver must stay a single-line version string (multi-line metadata made the
# resources page show "undefined"); do not add extra metadata files.
printf '%s\n' "$stamp" > "$ver_stage" || fail "cannot write version metadata"
cat "$merged" > "$stage" && chmod 0644 "$stage" || fail "cannot stage merged list"

# stage is in RESOURCES_DIR, so replacement is atomic on the target filesystem.
mv -f "$stage" "$target" || fail "atomic replacement failed"
if mv -f "$ver_stage" "$ver_target"; then
  # Update succeeded: drop the legacy one-time backup so resources/ stays
  # tidy and backups never accumulate. rm -f on a symlink removes only
  # the link itself.
  if [ -e "$legacy_backup" ] || [ -L "$legacy_backup" ]; then
    rm -f "$legacy_backup" &&
      log_msg "IPv$family legacy backup removed after successful update."
  fi
else
  log_msg "IPv$family list updated but version metadata could not be replaced; legacy backup kept."
fi

log_msg "IPv$family updated from IPCIDR-CHINA + SukkaW/Surge: $count unique non-contained CIDRs."

# Live refresh: same content the firewall template would render after a reload
# (generated list + this family's valid china_ip_manual.txt entries), compacted
# so the interval set never sees overlaps; flush+add in ONE nft transaction.
# HP_RESFIX12: diff nft refresh. The old path re-normalised/re-compacted the
# whole list and flush+re-added every element (10-35s on the router). Now:
# manual entries are validated in one awk pass; with no manual entries the
# already-compacted merged list is used as-is, otherwise the main merge's
# sorted output is reused. The live set is updated with ONE transaction
# containing only added/removed elements (diff vs the last applied list in
# RUN_DIR); unchanged content skips nft entirely; a failed diff falls back
# to the old atomic flush+add. Set existence is probed with `nft -c`
# (no full set dump), falling back to `nft list set` if -c is unsupported.
NFT="${HP_NFT:-nft}"
nftset="homeproxy_mainland_addr_v$family"
hp_t0="$(date +%s 2>/dev/null || echo 0)"
case "$hp_t0" in ''|*[!0-9]*) hp_t0=0 ;; esac
hp_set_ok=0
if command -v "$NFT" >/dev/null 2>&1; then
  if printf 'flush set inet fw4 %s\n' "$nftset" | "$NFT" -c -f - >/dev/null 2>&1; then
    hp_set_ok=1
  elif "$NFT" list set inet fw4 "$nftset" >/dev/null 2>&1; then
    hp_set_ok=1
  fi
fi
if [ "$hp_set_ok" = 1 ]; then
  manual="$RESOURCES_DIR/china_ip_manual.txt"
  : > "$tmpdir/manual.fam"; : > "$tmpdir/manual.norm"
  if [ -f "$manual" ] && [ ! -L "$manual" ]; then
    awk -v family="$family" '
      { sub(/\r$/, ""); sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
      $0 == "" || $0 ~ /^#/ { next }
      family == 4 && $0 ~ /:/ { next }
      family == 6 && $0 !~ /:/ { next }
      {
        n = split($0, p, "/");
        if (n != 2 || p[2] !~ /^[0-9]+$/) {
          printf "invalid manual IPv%d CIDR at line %d: %s\n", family, NR, $0 > "/dev/stderr";
          next;
        }
        bits = p[2] + 0; maxbits = (family == 4) ? 32 : 128;
        if (bits < ((family == 4) ? 8 : 16) || bits > maxbits) {
          printf "rejected over-broad manual IPv%d CIDR (IPv4 </8, IPv6 </16 skipped): %s\n", family, $0 > "/dev/stderr";
          next;
        }
        print $0;
      }
    ' "$manual" > "$tmpdir/manual.fam" 2> "$tmpdir/manual-filter.err" || : > "$tmpdir/manual.fam"
    while IFS= read -r hp_notice; do
      [ -n "$hp_notice" ] && log_msg "$hp_notice"
    done < "$tmpdir/manual-filter.err"
    if [ -s "$tmpdir/manual.fam" ]; then
      awk -v family="$family" -v mode=normalize -f "$MERGER" \
        "$tmpdir/manual.fam" > "$tmpdir/manual.norm" 2> "$tmpdir/manual.err" || true
      while IFS= read -r hp_bad; do
        [ -n "$hp_bad" ] && log_msg "IPv$family manual CIDR ignored (invalid): $hp_bad"
      done < "$tmpdir/manual.err"
    fi
  fi
  hp_prep=1
  if [ -s "$tmpdir/manual.norm" ]; then
    cat "$sorted" "$tmpdir/manual.norm" |
      LC_ALL=C sort > "$tmpdir/live.sorted.norm" &&
    awk -v family="$family" -v mode=compact -f "$MERGER" \
      "$tmpdir/live.sorted.norm" > "$tmpdir/live.cidrs" &&
    [ -s "$tmpdir/live.cidrs" ] || hp_prep=0
  else
    cp "$merged" "$tmpdir/live.cidrs" || hp_prep=0
  fi
  if [ "$hp_prep" = 1 ] && LC_ALL=C sort "$tmpdir/live.cidrs" > "$tmpdir/live.final"; then
    hp_base="$RUN_DIR/china_ip$family.live.cidrs"
    hp_total="$(wc -l < "$tmpdir/live.final" | tr -d ' ')"
    hp_mode=full; hp_add=0; hp_del=0
    # BusyBox on the router has no comm applet: set difference via awk
    # (a missing comm silently produced empty diffs = "unchanged" skip).
    # Any awk failure keeps hp_mode=full.
    if [ -s "$hp_base" ] &&
       awk 'NR == FNR { n[$0] = 1; next } !($0 in n)' "$tmpdir/live.final" "$hp_base" > "$tmpdir/live.del" &&
       awk 'NR == FNR { n[$0] = 1; next } !($0 in n)' "$hp_base" "$tmpdir/live.final" > "$tmpdir/live.add"; then
      hp_del="$(wc -l < "$tmpdir/live.del" | tr -d ' ')"
      hp_add="$(wc -l < "$tmpdir/live.add" | tr -d ' ')"
      if [ "$hp_del" = 0 ] && [ "$hp_add" = 0 ]; then hp_mode=skip; else hp_mode=diff; fi
    fi
    # HP_CN_LIVE_GUARD_V1: skip/diff trust the cached base only if the live set really
    # holds it (a firewall reload while the list file was empty, or a flushed set,
    # would otherwise stay empty until the next real change). Probe the first and
    # last element that the base and the new list share; a miss forces a full refresh.
    if [ "$hp_mode" != full ]; then
      # elements kept from the applied base = new list minus additions
      # (an empty first file would break awk's NR == FNR idiom, hence the -s test)
      if [ -s "$tmpdir/live.add" ]; then
        awk 'NR == FNR { a[$0] = 1; next } !($0 in a)' "$tmpdir/live.add" "$tmpdir/live.final" > "$tmpdir/live.keep" 2>/dev/null || : > "$tmpdir/live.keep"
      else
        cp "$tmpdir/live.final" "$tmpdir/live.keep"
      fi
      if [ -s "$tmpdir/live.keep" ]; then
        hp_first="$(head -n 1 "$tmpdir/live.keep")"; hp_last="$(tail -n 1 "$tmpdir/live.keep")"
        if ! { "$NFT" get element inet fw4 "$nftset" "{ $hp_first }" >/dev/null 2>&1 &&
               "$NFT" get element inet fw4 "$nftset" "{ $hp_last }" >/dev/null 2>&1; }; then
          log_msg "IPv$family live nft set $nftset does not hold the applied list; full refresh."
          hp_mode=full
        fi
      fi
    fi
    hp_ok=0
    if [ "$hp_mode" = skip ]; then
      hp_ok=1
    elif [ "$hp_mode" = diff ]; then
      { if [ -s "$tmpdir/live.del" ]; then
          printf 'delete element inet fw4 %s {\n' "$nftset"
          sed 's/$/,/' "$tmpdir/live.del"
          printf '}\n'
        fi
        if [ -s "$tmpdir/live.add" ]; then
          printf 'add element inet fw4 %s {\n' "$nftset"
          sed 's/$/,/' "$tmpdir/live.add"
          printf '}\n'
        fi; } > "$tmpdir/live.nft"
      if "$NFT" -f "$tmpdir/live.nft" >/dev/null 2>&1; then
        hp_ok=1
      else
        log_msg "IPv$family diff nft refresh failed, falling back to full refresh."
        hp_mode=full
      fi
    fi
    if [ "$hp_mode" = full ]; then
      { printf 'flush set inet fw4 %s\n' "$nftset"
        printf 'add element inet fw4 %s {\n' "$nftset"
        sed 's/$/,/' "$tmpdir/live.final"
        printf '}\n'; } > "$tmpdir/live.nft"
      "$NFT" -f "$tmpdir/live.nft" >/dev/null 2>&1 && hp_ok=1
    fi
    hp_t1="$(date +%s 2>/dev/null || echo 0)"
    case "$hp_t1" in ''|*[!0-9]*) hp_t1="$hp_t0" ;; esac
    if [ "$hp_ok" = 1 ]; then
      cp "$tmpdir/live.final" "$hp_base.tmp.$$" && mv -f "$hp_base.tmp.$$" "$hp_base" || true
      log_msg "IPv$family live nft set $nftset refreshed in $((hp_t1 - hp_t0))s ($hp_mode, +$hp_add -$hp_del, $hp_total CIDRs)."
    else
      log_msg "IPv$family list updated but live nft refresh failed (set unchanged); restart firewall to apply."
    fi
  else
    log_msg "IPv$family list updated but live nft set could not be prepared; restart firewall to apply."
  fi
fi
rm -rf "$tmpdir"
exit 0
