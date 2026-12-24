#!/bin/sh
# HomeProxy 界面层：RT-AC42U Kwrt + luci-app-homeproxy（XiaoHaiSly，Hiddify 6）
#
# 用法：homeproxy-ui-layer.sh [命令]
#   install（默认）  安装或修复全部界面层文件，可重复运行
#   status           查看校验结果、计划任务、Clash API 和国内直连集合状态
#   cn-status        只看国内 IPv4/IPv6 直连集合是否真正生效（集合为空即未保护）
#   verify           只做文件校验，全部一致时返回 0
#   boot             开机自检，由 /etc/init.d/homeproxy-ui-layer 调用
#   seed-rules       补全默认分流规则模板，导入 16 条规则，补 Muse AI
#   seed-lists       补全并刷新默认规则列表（版本升级时刷新；用户新增条目保留）
#   device-check     真机自检：国内 IPv4/IPv6 不进核心、防火墙集合与界面说明
#   why [域名...]    分流诊断：核心/直连保护状态、域名解析、nft 集合命中、核心出口和当前连接
#   ensure-muse [--boot-once|--pool-only]、ensure-muse-pool、regrant
#   off              还原 HomeProxy 原版文件，卸载界面层
#
# 工作方式：
#   - 新增文件逐字节内嵌在 hp_payloads 中。
#   - 对上游文件的修改以 unified diff（-U0）内嵌在 hp_patches 中。
#     只对 sha256 完全匹配的上游原版打补丁，补丁结果也必须与清单中的 sha256 一致，否则不写入任何文件。
#   - 上游原版备份在 feature-original/，供重装和 off 使用。
#   - 编译时设置 HPL_ROOT=<暂存目录>，所有路径都落在暂存目录内，不触碰 uci、rpcd、cron。
#   - 生成区（hp_manifest、hp_payloads、hp_patches）由 tools/hp-layer-pack.py 生成，不要手工修改。
#   - 版本与修改记录见 rt-ac42u-build/CHANGELOG.md。
set -eu

HP_LAYER_VERSION='lee-20261224.1'
HP_LIST_SEED_VERSION='2026-12-21.2'
R="${HPL_ROOT:-}"
BACKUP="$R/etc/homeproxy/custom-layer/feature-original"
HP_SCRIPT="$R/etc/homeproxy/scripts"
PERSIST="$R/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh"
SEED_STATE="$R/etc/homeproxy/custom-layer/seed-lists.state"
SEED_COPY="$R/etc/homeproxy/custom-layer/seed-lists"
SCHED_INIT="$R/etc/init.d/homeproxy-subscription-scheduler"
UI_INIT="$R/etc/init.d/homeproxy-ui-layer"
HP_CRONTAB="$R/etc/crontabs/root"
WORK="/tmp/homeproxy-ui-work.$$"

say() { printf '[homeproxy-ui] %s\n' "$*"; }
fail() { say "错误：$*" >&2; rm -rf "$WORK"; exit 1; }
live() { [ -z "$R" ]; }
hp_sha() { [ -f "$1" ] && sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---------------------------------------------------------------- 文件引擎
# 清单每行：类型 权限 路径 参数1 参数2
#   new   新增文件              -              目标 sha256
#   patch 改上游文件            原版 sha256    目标 sha256
#   seed  缺失时才创建（用户数据） -              -
#   link  符号链接              链接目标        -
hp_put() { mkdir -p "$WORK/new${1%/*}"; cat > "$WORK/new$1"; }
hp_diff() { mkdir -p "$WORK/diff${1%/*}"; cat > "$WORK/diff$1"; }

# 用 -U0 unified diff 把原版 $1 改成 $3；删除行逐行核对，任何不一致都失败。
hp_apply_diff() {
  awk -v src="$1" -v out="$3" '
    function copy_to(k) { while (pos <= k) { print S[pos] > out; pos++ } }
    BEGIN {
      while ((r = (getline l < src)) > 0) S[++n] = l
      if (r < 0) { bad = 1; exit 3 }
      close(src); pos = 1; printf "" > out
    }
    /^@@ / {
      c = split(substr($2, 2), a, ","); os = a[1] + 0; oc = (c > 1) ? a[2] + 0 : 1
      if (os < pos - 1 || os > n) { bad = 1; exit 4 }
      copy_to(oc == 0 ? os : os - 1); next
    }
    /^-/ { if (pos > n || S[pos] != substr($0, 2)) { bad = 1; exit 4 } pos++; next }
    /^\+/ { print substr($0, 2) > out; next }
    { bad = 1; exit 5 }
    END { if (bad) exit 4; copy_to(n); close(out) }
  ' "$2"
}

# 找上游原版：feature-original 备份（ACL 也认 *.before-exec-acl 这个备份名）或当前文件本身，按 sha256 认定。
hp_pristine() {
  for _c in "$BACKUP/${1##*/}" "$BACKUP/${1##*/}.before-exec-acl" "$R$1"; do
    [ "$(hp_sha "$_c")" = "$2" ] && { printf '%s\n' "$_c"; return 0; }
  done
  return 1
}

# 生成全部目标文件到 $WORK/out，并逐个核对 sha256；此阶段不改动任何已安装文件。
hp_stage_all() {
  rm -rf "$WORK"; mkdir -p "$WORK/out" || fail "无法创建工作目录 $WORK"
  hp_manifest > "$WORK/manifest"
  hp_payloads
  hp_patches
  while read -r _k _m _p _a _b; do
    case "$_k" in
      new) mkdir -p "$WORK/out${_p%/*}"; cp "$WORK/new$_p" "$WORK/out$_p" ;;
      patch)
        mkdir -p "$WORK/out${_p%/*}"
        if [ "$(hp_sha "$R$_p")" = "$_b" ]; then
          cp "$R$_p" "$WORK/out$_p"
        else
          _src=$(hp_pristine "$_p" "$_a") || fail "$_p 既不是本版本，也不是受支持的上游原版（sha256 不匹配），未改动任何文件"
          hp_apply_diff "$_src" "$WORK/diff$_p" "$WORK/out$_p" || fail "$_p 补丁应用失败，未改动任何文件"
        fi ;;
      *) continue ;;
    esac
    [ "$(hp_sha "$WORK/out$_p")" = "$_b" ] || fail "$_p 生成结果 sha256 不符，未改动任何文件"
  done < "$WORK/manifest"
}

# HP_LIST_SEED_REFRESH_V1: default list seeds are refreshed on version upgrade.
# Unmodified seeds are replaced; user-added lines are kept (3-way merge against
# the copy of the last seed written by the layer).
hp_seed_state_sha() {
  [ -f "$SEED_STATE" ] || return 0
  grep -v '^#' "$SEED_STATE" 2>/dev/null | awk -v p="$1" '$2 == p { s = $1 } END { if (s != "") print s }'
}
hp_seed_state_current() {
  [ -f "$SEED_STATE" ] && [ "$(sed -n '1p' "$SEED_STATE")" = "# HP_LIST_SEED_VERSION=$HP_LIST_SEED_VERSION" ]
}
hp_seed_state_set() { # path sha
  if hp_seed_state_current && [ "$(hp_seed_state_sha "$1")" = "$2" ]; then return 0; fi
  mkdir -p "${SEED_STATE%/*}"
  _st="$SEED_STATE.hp-new.$$"
  {
    printf '# HP_LIST_SEED_VERSION=%s\n' "$HP_LIST_SEED_VERSION"
    [ -f "$SEED_STATE" ] && grep -v '^#' "$SEED_STATE" | awk -v p="$1" '$2 != p' || :
    printf '%s %s\n' "$2" "$1"
  } > "$_st" && mv -f "$_st" "$SEED_STATE"
}
# Shipped seed hashes before the 2026-12-20 list cleanup (unmodified old routers).
hp_seed_legacy_sha() {
  case "$1" in
    /etc/homeproxy/resources/customsite.txt) echo 33b914c33538525e0a541dd59be48ce36708a26844784d039b8bf05ac3d4844d ;;
    /etc/homeproxy/resources/default-app-rules.uci) echo a1592c53fdf137bc37d949b486e3664e34d9da913a469706d5465a6f1219ea76 ;;
    /etc/homeproxy/resources/direct_ipv4_domain_list.txt) echo 331253c66cd3dbd328191acf1883618db4e6dc150efa64db3ece4f4b8b976e68 ;;
    /etc/homeproxy/resources/proxy_ipv4_domain_list.txt) echo ae0691a8b5235af0a3b92eda8b925a32ff7d63d387342d42fa39d7d1d758c1aa ;;
  esac
}
# Print new seed lines, then lines that exist only in the current user file.
hp_seed_merge() { # current old new
  awk '
    FILENAME == ARGV[1] { cur[++nc] = $0; next }
    FILENAME == ARGV[2] { oc[$0]++; next }
    FILENAME == ARGV[3] { seed[++ns] = $0; innew[$0] = 1; next }
    END {
      for (i = 1; i <= ns; i++) if (!seen[seed[i]]++) print seed[i]
      for (i = 1; i <= nc; i++) {
        l = cur[i]
        if (innew[l]) continue
        if (oc[l] > 0) { oc[l]--; continue }
        if (seen[l]++) continue
        print l
      }
    }' "$1" "$2" "$3"
}
# Keep current file, append seed lines that are missing (conservative fallback).
hp_seed_append() { # current new
  awk 'FILENAME == ARGV[1] { cur[++n] = $0; have[$0] = 1; next }
    FILENAME == ARGV[2] { if (!have[$0] && !seen[$0]++) add[++m] = $0; next }
    END { for (i = 1; i <= n; i++) print cur[i]; for (i = 1; i <= m; i++) print add[i] }' "$1" "$2"
}
hp_seed_apply() { # mode path dest newseed
  _smode="$1"; _spath="$2"; _sdest="$3"; _ssrc="$4"
  _cur_sha=$(hp_sha "$_sdest" || :)
  # Staging (build) / test root: old behaviour, create missing seeds only.
  if ! live; then
    if [ -z "$_cur_sha" ]; then
      mkdir -p "${_sdest%/*}"; cp "$_ssrc" "$_sdest" && chmod "$_smode" "$_sdest" || fail "创建失败：$_spath"
      say "已初始化 ${_spath##*/}"
      echo "$_spath" >> "$WORK/changed"
    fi
    return 0
  fi
  _new_sha=$(hp_sha "$_ssrc")
  _old_sha=$(hp_seed_state_sha "$_spath")
  _copy="$SEED_COPY/${_spath##*/}"
  if [ -z "$_cur_sha" ]; then
    mkdir -p "${_sdest%/*}"; cp "$_ssrc" "$_sdest" && chmod "$_smode" "$_sdest" || fail "创建失败：$_spath"
    say "已初始化 ${_spath##*/}"
    echo "$_spath" >> "$WORK/changed"
  elif [ "$_cur_sha" != "$_new_sha" ]; then
    _user_bak="$SEED_COPY/${_spath##*/}.user.bak"
    if [ -n "$_old_sha" ] && [ "$_cur_sha" = "$_old_sha" ]; then
      cp "$_ssrc" "$_sdest.hp-new.$$" && chmod "$_smode" "$_sdest.hp-new.$$" && mv -f "$_sdest.hp-new.$$" "$_sdest" || fail "写入失败：$_spath"
      say "已更新默认列表 ${_spath##*/}（未修改过）"
      echo "$_spath" >> "$WORK/changed"
    elif [ "$_cur_sha" = "$(hp_seed_legacy_sha "$_spath")" ]; then
      cp "$_ssrc" "$_sdest.hp-new.$$" && chmod "$_smode" "$_sdest.hp-new.$$" && mv -f "$_sdest.hp-new.$$" "$_sdest" || fail "写入失败：$_spath"
      say "已更新默认列表 ${_spath##*/}（旧版默认内容）"
      echo "$_spath" >> "$WORK/changed"
    else
      mkdir -p "$SEED_COPY"
      cp -p "$_sdest" "$_user_bak" 2>/dev/null || :
      if [ -f "$_copy" ]; then
        hp_seed_merge "$_sdest" "$_copy" "$_ssrc" > "$_sdest.hp-new.$$" || fail "合并列表失败：$_spath"
        say "已刷新默认列表 ${_spath##*/}（现有条目按旧版默认合并，用户新增条目保留；备份在 ${_user_bak##*/}）"
      else
        hp_seed_append "$_sdest" "$_ssrc" > "$_sdest.hp-new.$$" || fail "合并列表失败：$_spath"
        say "已补充默认列表 ${_spath##*/} 的新增条目（现有条目全部保留；备份在 ${_user_bak##*/}）"
      fi
      if ! cmp -s "$_sdest.hp-new.$$" "$_sdest"; then
        chmod "$_smode" "$_sdest.hp-new.$$" && mv -f "$_sdest.hp-new.$$" "$_sdest" || fail "写入失败：$_spath"
        echo "$_spath" >> "$WORK/changed"
      else
        rm -f "$_sdest.hp-new.$$"
      fi
    fi
  fi
  if [ -f "$_sdest" ]; then
    mkdir -p "$SEED_COPY"
    cp -f "$_ssrc" "$_copy" || fail "保存默认列表副本失败：$_spath"
    hp_seed_state_set "$_spath" "$_new_sha"
  fi
}

# 写入：先备份上游原版，再只替换内容有变化的文件（原子 mv）；种子文件按版本刷新。
hp_commit_all() {
  : > "$WORK/changed"
  while read -r _k _m _p _a _b; do
    _d="$R$_p"
    case "$_k" in
      link)
        [ "$(readlink "$_d" 2>/dev/null)" = "$_a" ] && continue
        mkdir -p "${_d%/*}"; ln -sfn "$_a" "$_d" || fail "链接失败：$_p"
        echo "$_p" >> "$WORK/changed"; continue ;;
      seed)
        if [ -L "$_d" ]; then rm -f "$_d"; fi
        hp_seed_apply "$_m" "$_p" "$_d" "$WORK/new$_p"
        continue ;;
      patch)
        if [ ! -f "$BACKUP/${_p##*/}" ] && _src=$(hp_pristine "$_p" "$_a"); then
          mkdir -p "$BACKUP"; cp -p "$_src" "$BACKUP/${_p##*/}" || fail "备份原版失败：$_p"
        fi ;;
    esac
    if [ ! -f "$_d" ] || [ -L "$_d" ] || ! cmp -s "$WORK/out$_p" "$_d"; then
      mkdir -p "${_d%/*}"
      cp "$WORK/out$_p" "$_d.hp-new.$$" && chmod "$_m" "$_d.hp-new.$$" && mv -f "$_d.hp-new.$$" "$_d" || fail "写入失败：$_p"
      echo "$_p" >> "$WORK/changed"
    else
      chmod "$_m" "$_d"
    fi
  done < "$WORK/manifest"
}

# 校验已安装文件；不一致的路径记在 HP_BAD。
hp_verify() {
  HP_BAD=''
  while read -r _k _m _p _a _b; do
    case "$_k" in
      new|patch) [ "$(hp_sha "$R$_p")" = "$_b" ] || HP_BAD="$HP_BAD $_p" ;;
      link) [ "$(readlink "$R$_p" 2>/dev/null)" = "$_a" ] || HP_BAD="$HP_BAD $_p" ;;
    esac
  done <<__HP_VERIFY__
$(hp_manifest)
__HP_VERIFY__
  [ -z "$HP_BAD" ]
}

# 只补缺失的种子文件（规则列表、默认分流模板）。
hp_seed_files() {
  rm -rf "$WORK"; mkdir -p "$WORK" || fail "无法创建工作目录 $WORK"
  hp_manifest | grep '^seed ' > "$WORK/manifest" || :
  hp_payloads
  hp_commit_all
}

# ---------------------------------------------------------------- 路由器运行时
# 每日 04:00 隧道节点测速；每 30 分钟共用测速组探测（无共用组且评分关闭时脚本自行跳过）。
hp_cron_line() {
  grep -Fqx -- "$1" "$HP_CRONTAB" && return 0
  sed -i "/#$2\$/d" "$HP_CRONTAB"
  printf '%s\n' "$1" >> "$HP_CRONTAB"
  _cron_changed=1
}
hp_ensure_cron() {
  live || return 0
  mkdir -p "${HP_CRONTAB%/*}"; touch "$HP_CRONTAB"
  _cron_changed=0
  hp_cron_line '0 4 * * * /bin/sh /etc/homeproxy/scripts/hp_tunnel_scan.sh #hp-tunscan' hp-tunscan
  hp_cron_line '*/30 * * * * /etc/homeproxy/scripts/hp-score.sh cron #hp-score' hp-score
  [ "$_cron_changed" = 0 ] || /etc/init.d/cron restart >/dev/null 2>&1 || :
}

hp_cache_bust() {
  rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null || :
  rm -rf /tmp/luci-modulecache 2>/dev/null || :
  # LuCI 的 JS 缓存键取自软件包数据库修改时间；不改软件包时需碰一下时间戳，浏览器才会重新下载。
  for _db in /lib/apk/db/installed /usr/lib/opkg/status; do [ -f "$_db" ] && touch -c "$_db" 2>/dev/null && break; done
  return 0
}

# HP_BLACKHOLE_FW4_V3 migration:
# Never remove a legacy fail-closed file merely because its generator is missing
# or failed. Keep a byte-for-byte backup until the new table-scoped file is verified.
hp_blackhole_migrate() {
  local _f="$R/etc/nftables.d/hp-blackhole.nft"
  local _helper="$HP_SCRIPT/hp_blackhole.sh"
  local _backup="${_f}.migrate.$$"
  [ -f "$_f" ] && grep -q '^[[:space:]]*table[[:space:]]' "$_f" || return 0

  [ -x "$_helper" ] && grep -q HP_BLACKHOLE_FW4_V2 "$_helper" ||
    fail '旧黑洞文件需要迁移，但新版生成器缺失；原文件已保留，未删除保护文件'

  cp -p "$_f" "$_backup" || fail '无法备份旧黑洞文件；未执行迁移'
  if ! sh "$_helper" >/dev/null 2>&1; then
    mv -f "$_backup" "$_f" || fail '黑洞生成失败，且旧文件恢复失败；请立即检查 /etc/nftables.d/hp-blackhole.nft'
    fail '黑洞迁移生成失败；旧文件已恢复并保留，未删除保护文件'
  fi

  if [ ! -s "$_f" ] ||
     grep -q '^[[:space:]]*table[[:space:]]' "$_f" ||
     ! grep -q '^[[:space:]]*chain[[:space:]]*hp_blackhole_fwd[[:space:]]*{' "$_f"; then
    mv -f "$_backup" "$_f" || fail '黑洞迁移结果无效，且旧文件恢复失败；请立即检查防火墙文件'
    fail '黑洞迁移结果未通过格式校验；旧文件已恢复并保留'
  fi

  rm -f "$_backup" || fail '新黑洞文件已生成，但迁移备份清理失败；请检查 .migrate.* 文件'
  if command -v fw4 >/dev/null 2>&1; then
    if ! fw4 reload >/dev/null 2>&1; then
      say '错误：黑洞文件已迁移为 fw4 表内格式，但 fw4 reload 失败；新文件保留，请检查防火墙日志'
      return 1
    fi
  else
    say '警告：黑洞文件已迁移，但未找到 fw4，跳过防火墙重载'
  fi
  say '旧格式 fail-closed 黑洞文件已安全迁移为 fw4 表内格式；旧文件备份已校验后清理'
}

install() {
  if live; then
    for _bin in curl timeout ucode uci sha256sum; do
      command -v "$_bin" >/dev/null 2>&1 || fail "缺少依赖：$_bin"
    done
  fi
  hp_stage_all
  hp_commit_all
  _n=$(grep -c . "$WORK/changed" || :)
  if live; then
    uci -q get homeproxy.hp_chain >/dev/null 2>&1 || { uci -q set homeproxy.hp_chain=hp_chain && uci -q commit homeproxy || :; }
    mkdir -p "$WORK"
    hp_seed_exported_apps || say '默认规则未自动导入；已有配置或稍后可重试。'
    hp_ensure_muse_rule || say 'Muse AI 规则检查失败；请检查 HomeProxy UCI 配置。'
    hp_ensure_cron
    hp_blackhole_migrate
    "$SCHED_INIT" enable >/dev/null 2>&1 || :
    "$UI_INIT" enable >/dev/null 2>&1 || :
    "$HP_SCRIPT/update_subscription_schedule.sh" || fail '订阅定时任务生成失败'
    if grep -q '^/usr/share/rpcd/' "$WORK/changed"; then
      [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || say '警告：rpcd 重载失败，请执行 /etc/init.d/rpcd restart'
    fi
    hp_session_regrant
    # HP_INSTALL_RELOAD_V1: LuCI「保存并应用」在 UCI 没改时根本不重载，生成器变了要在这里重新应用一次
    _hp_regen=''
    if grep -Eq '^/etc/homeproxy/scripts/(generate_client|homeproxy)\.uc$|^/etc/init\.d/homeproxy$' "$WORK/changed" && \
       pidof hiddify-core >/dev/null 2>&1; then _hp_regen=1; fi
    rm -f /tmp/homeproxy-netq/result.json 2>/dev/null || :
    "$HP_SCRIPT/core_version_cached.sh" >/dev/null 2>&1 &
    [ "$_n" = 0 ] || hp_cache_bust
  fi
  if [ -f "$0" ] && ! cmp -s "$0" "$PERSIST" 2>/dev/null; then
    mkdir -p "${PERSIST%/*}"
    cp "$0" "$PERSIST.hp-new.$$" && chmod 0755 "$PERSIST.hp-new.$$" && mv -f "$PERSIST.hp-new.$$" "$PERSIST" || fail '保存维护脚本失败'
  fi
  hp_verify || fail "安装后校验失败：$HP_BAD"
  rm -rf "$WORK"
  say "界面层 $HP_LAYER_VERSION 已就绪（本次更新 $_n 个文件）"
  if live && [ -n "${_hp_regen:-}" ]; then
    say '生成器有变化，正在重新应用 HomeProxy（运行配置变了核心会重启，期间全屋直连十几秒）…'
    if timeout 150 /etc/init.d/homeproxy reload >/dev/null 2>&1; then
      say '已重新应用；可执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh why 查看'
    else
      say '警告：自动重新应用失败，请执行 /etc/init.d/homeproxy restart'
    fi
  elif live && [ "$_n" != 0 ]; then
    say '未重启 HomeProxy/Hiddify-Core；重新打开 LuCI 页面即可加载新界面。'
  fi
}

boot() {
  if hp_verify && hp_seed_state_current; then
    say "界面层 $HP_LAYER_VERSION 文件校验一致，跳过重装"
    hp_ensure_muse_rule --boot-once || :
    hp_ensure_cron
    hp_blackhole_migrate
    hp_session_regrant
  else
    say "文件与本版本不一致，重新安装：$HP_BAD"
    install
  fi
}

status() {
  echo "========== HomeProxy 界面层 $HP_LAYER_VERSION =========="
  if hp_verify; then
    echo '文件校验：全部与本版本一致 [正常]'
  else
    echo '文件校验：以下文件不一致 [需修复，执行 install]'
    for _p in $HP_BAD; do echo "  $_p"; done
  fi
  for _f in "$UI_INIT" "$SCHED_INIT" "$PERSIST"; do
    [ -x "$_f" ] && echo "$_f [存在]" || echo "$_f [缺失]"
  done
  ls /etc/rc.d/S*homeproxy-ui-layer >/dev/null 2>&1 && echo '开机自检：[已启用]' || echo '开机自检：[未启用]'
  echo '-- 计划任务 --'
  grep -E '#hp-(sub-|tunscan|score)' "$HP_CRONTAB" 2>/dev/null || echo '（无）'
  echo '-- 上游原版备份 --'
  ls "$BACKUP" 2>/dev/null || echo '（无）'
  hp_clash_api_report
  hp_cn_report
}

# HP_CN_STATUS_V1: China direct protection per family, judged from the live nft set,
# not from the rule text. An empty or missing set is reported as NOT protected.
hp_cn_report() {
  local _v6 _fam _file _n _set _state _out
  _v6=$(uci -q get homeproxy.config.ipv6_support 2>/dev/null || true)
  echo '-- 国内 IP 直连（防火墙集合） --'
  if [ "$(uci -q get homeproxy.config.routing_mode 2>/dev/null || echo bypass_mainland_china)" != bypass_mainland_china ]; then
    echo '防火墙国内直连：未开启（非 bypass_mainland_china 模式）'
    return 0
  fi
  for _fam in 4 6; do
    _file="$R/etc/homeproxy/resources/china_ip$_fam.txt"
    _n=$(grep -c '/' "$_file" 2>/dev/null || true)
    _set="homeproxy_mainland_addr_v$_fam"
    if [ "$_fam" = 6 ] && [ "$_v6" != 1 ]; then
      _state='IPv6 代理未开启，IPv6 不进核心（直连）'
    elif ! command -v nft >/dev/null 2>&1; then
      _state='无法检查（没有 nft）'
    elif ! _out=$(nft list set inet fw4 "$_set" 2>/dev/null); then
      _state='[未保护] 集合不存在（HomeProxy 未运行或防火墙未加载）'
    elif printf '%s\n' "$_out" | grep -Eq 'elements = \{[[:space:]]*[^[:space:]}]'; then
      _state='[已保护] 集合已加载'
    elif [ "$_fam" = 6 ]; then
      _state="[未保护] 集合为空，国内 IPv6 会进入核心并走代理（核心不再直连 IPv6）；请在「资源管理」更新 IPv6 库"
    else
      _state="[未保护] 集合为空，国内 IPv4 会进入核心（核心按 fzxb-cn4 兜底直连）；请在「资源管理」更新 IPv4 库"
    fi
    echo "IPv$_fam：库文件 ${_n:-0} 条；$_state"
  done
}

# HP_DEVICE_CHECK_V1: on-router self-check for mainland IPv4/IPv6 direct bypass.
device_check() {
  local _fail=0 _v6 _mode _s _theme _set _out _fam _run
  _mode=$(uci -q get homeproxy.config.routing_mode 2>/dev/null || echo bypass_mainland_china)
  _v6=$(uci -q get homeproxy.config.ipv6_support 2>/dev/null || :)
  _s="$R/etc/homeproxy/scripts"
  _theme="$R/www/luci-static/custom-layer/homeproxy-theme.js"
  _run="$R/var/run/homeproxy/hiddify-core-c.json"
  echo '========== HomeProxy 真机自检（国内直连不进核心） =========='
  if [ "$_mode" = bypass_mainland_china ]; then
    echo '[通过] routing_mode=bypass_mainland_china'
  else
    echo "[提示] routing_mode=$_mode（非绕过大陆模式，国内直连规则不适用）"
  fi
  if grep -Fq 'HP_CN_NEVER_CORE_V1' "$_s/firewall_post.ut" 2>/dev/null; then
    echo '[通过] 防火墙模板：国内 IPv4/IPv6 固定直连'
  else
    echo '[失败] 防火墙模板缺少 HP_CN_NEVER_CORE_V1'; _fail=1
  fi
  if grep -Fq 'HP_CN_CORE_FALLBACK_V2' "$_s/generate_client.uc" 2>/dev/null; then
    echo '[通过] 核心生成器：国内 IPv6 无直连兜底'
  else
    echo '[失败] 核心生成器缺少 HP_CN_CORE_FALLBACK_V2'; _fail=1
  fi
  if [ -f "$_theme" ] && grep -Fq 'HP_CN_NEVER_CORE_UI_V1' "$_theme" && grep -Fq 'function hpBypassText' "$_theme"; then
    echo '[通过] LuCI 主题包含绕过中国流量锁定逻辑（请在浏览器打开页面确认开关已禁用）'
  else
    echo '[失败] LuCI 主题缺少绕过中国流量锁定逻辑'; _fail=1
  fi
  for _fam in 4 6; do
    _set="homeproxy_mainland_addr_v$_fam"
    if [ "$_fam" = 6 ] && [ "$_v6" != 1 ]; then
      echo "IPv$_fam：IPv6 代理未开启，不进核心"; continue
    fi
    if ! command -v nft >/dev/null 2>&1; then
      echo "[失败] 没有 nft，无法检查集合 $_set"; _fail=1; continue
    fi
    if _out=$(nft list set inet fw4 "$_set" 2>/dev/null) && printf '%s\n' "$_out" | grep -Eq 'elements = \{[[:space:]]*[^[:space:]}]'; then
      echo "[通过] 防火墙集合 $_set 已加载且非空"
    else
      echo "[失败] 防火墙集合 $_set 不存在或为空（HomeProxy 未运行或防火墙未加载）"; _fail=1
    fi
  done
  if [ -s "$_run" ]; then
    _chk=$(ucode -e 'import { readfile } from "fs"; let c = null; try { c = json(readfile(ARGV[0])); } catch (e) {} if (type(c) != "object") { print("bad"); exit(0); } let rules = (type(c.route) == "object" && type(c.route.rules) == "array") ? c.route.rules : []; let has4 = 0, bad = 0; for (let r in rules) { let t = r.rule_set; if (type(t) != "array") continue; if (r.outbound == "direct-out" && index(t, "fzxb-cn4") >= 0) has4 = 1; if (r.outbound == "direct-out" && (index(t, "geoip-cn") >= 0 || index(t, "geoip-cn6") >= 0 || index(t, "fzxb-cn6") >= 0)) bad = 1; } if (has4 && !bad) print("ok"); else print(bad ? "bad" : "missing");' "$_run" 2>/dev/null || :)
    if [ "$_chk" = ok ]; then
      echo '[通过] 运行配置直连路由只用 IPv4-only 国内兜底，不含 geoip-cn/geoip-cn6/fzxb-cn6 直连'
    else
      echo '[失败] 运行配置中的核心兜底不是 IPv4-only（请重新应用 HomeProxy 配置）'; _fail=1
    fi
  else
    echo '[提示] 未找到运行配置 /var/run/homeproxy/hiddify-core-c.json（可先应用配置）'
  fi
  if [ "$_fail" = 0 ]; then echo '自检结果：全部通过'; return 0; fi
  echo '自检结果：有失败项，请查看上面的 [失败] 行'; return 1
}

# HP_WHY_V1: 某个网站为什么走直连 / 走代理（只读诊断，不改任何配置）。
# 例：sh homeproxy-ui-layer.sh why huavod.com cdn2.okhuaren.com
hp_why() {
  local _run=/var/run/homeproxy _d _t _ip _ips _fam _set _hit _v _k _port _mx _api _sec _since _tmp _n
  [ $# -gt 0 ] || set -- huavod.com huaren.live cdn2.okhuaren.com
  echo '========== HomeProxy 分流诊断（只读，不改配置） =========='
  echo "本脚本界面层：$HP_LAYER_VERSION；已安装：$(sed -n "s/^HP_LAYER_VERSION='\(.*\)'\$/\1/p" "$PERSIST" 2>/dev/null | head -n 1)"
  for _k in routing_mode proxy_mode ipv6_support main_node hp_fail_mode hp_ech_guard hp_proxy_ipv4_only; do
    printf '  %s=%s\n' "$_k" "$(uci -q get "homeproxy.config.$_k" 2>/dev/null || echo '（未设置）')"
  done
  if pidof hiddify-core >/dev/null 2>&1; then echo '[正常] hiddify-core 在运行'
  else echo '[异常] hiddify-core 没在运行 → LAN 全部直连（看 /var/run/homeproxy/hiddify-core-c.log）'; fi
  if [ -d "$_run/failopen" ]; then
    _since=$(cat "$_run/failopen/since" 2>/dev/null || echo 0)
    echo "[异常] 直连保护（failopen）已持续 $(( $(date +%s) - ${_since:-0} )) 秒：防火墙接管已撤，LAN 全部直连"
  fi
  [ -d "$_run/failclosed" ] && echo '[异常] 断网保护（failclosed）中：外网不通'
  if [ -s "$_run/fw4_post.nft" ]; then echo '[正常] 防火墙接管文件 fw4_post.nft 非空'
  else echo '[异常] fw4_post.nft 为空 → 防火墙没有接管，LAN 流量全部直连'; fi
  _n=$(nft list ruleset 2>/dev/null | grep -c '!homeproxy' || :)
  echo "  已加载的 HomeProxy nft 规则：${_n:-0} 条"
  grep '\[GUARD\]' "$_run/homeproxy.log" 2>/dev/null | tail -n 3 | sed 's/^/  /' || :
  if grep -q 'cloudflare-ech.com' "$_run/hiddify-core-c.json" 2>/dev/null; then
    echo '[正常] 运行配置含 ECH 防护（HTTPS 记录置空 + cloudflare-ech.com 走主代理）'
  else
    echo '[提示] 运行配置没有 ECH 防护：浏览器对 Cloudflare 站点用 ECH 时，核心只看到 cloudflare-ech.com，会落到「奈飞与CF网络」直连'
  fi
  if [ -s "$_run/hiddify-core-c.json" ] && [ "$R/etc/homeproxy/scripts/generate_client.uc" -nt "$_run/hiddify-core-c.json" ]; then
    echo '[提示] 生成器比运行配置新：执行 /etc/init.d/homeproxy reload 让新规则生效（LuCI 不改设置点保存并应用不会重载）'
  fi
  _port=$(uci -q get homeproxy.infra.dns_port 2>/dev/null || echo 5333)
  _mx=$(uci -q get homeproxy.infra.mixed_port 2>/dev/null || echo 5330)
  for _d in "$@"; do
    echo "---------- $_d ----------"
    for _t in a aaaa; do
      _ips=$(nslookup -type=$_t "$_d" "127.0.0.1:$_port" 2>/dev/null | awk '/^Name:/ { n = 1; next } n && /^Address/ { print $NF }' || :)
      [ -n "$_ips" ] || { [ "$_t" = aaaa ] && echo "  aaaa：无（走代理的域名只给 IPv4，或在仅 IPv4 名单里，属正常）" || echo "  $_t：核心 DNS 无记录或拒答"; continue; }
      for _ip in $_ips; do
        _fam=4; case "$_ip" in *:*) _fam=6 ;; esac
        _hit=''
        for _set in wan_proxy mainland wan_direct; do
          nft get element inet fw4 "homeproxy_${_set}_addr_v$_fam" "{ $_ip }" >/dev/null 2>&1 && _hit="$_hit $_set"
        done
        case "$_hit" in
          *wan_proxy*) _v='强制代理集合 → 进核心' ;;
          *mainland*) _v='国内集合 → 防火墙直接直连，不进核心' ;;
          *wan_direct*) _v='直连集合 → 不进核心' ;;
          *) _v='不在国内/直连集合 → 进核心按规则分流' ;;
        esac
        echo "  $_t $_ip：$_v"
      done
    done
    if command -v curl >/dev/null 2>&1; then
      _tmp=$(curl -s -m 10 -x "socks5h://127.0.0.1:$_mx" "https://$_d/cdn-cgi/trace" 2>/dev/null | grep -E '^(ip|loc)=' | tr '\n' ' ' || :)
      [ -n "$_tmp" ] && echo "  经核心规则访问的出口：$_tmp（loc=CN 表示核心把它判成直连）"
    fi
  done
  if command -v curl >/dev/null 2>&1; then
    _tmp=$(curl -s -m 10 -x "socks5h://127.0.0.1:$_mx" https://cloudflare-ech.com/cdn-cgi/trace 2>/dev/null | grep -E '^(ip|loc)=' | tr '\n' ' ' || :)
    [ -n "$_tmp" ] && echo "ECH 外层名 cloudflare-ech.com 的出口：$_tmp（loc=CN 表示 ECH 连接走直连）"
  fi
  _api=$(sed -n 's/.*"external_controller": *"[^"]*:\([0-9][0-9]*\)".*/\1/p' "$_run/hiddify-core-c.json" 2>/dev/null | head -n 1)
  _sec=$(uci -q get homeproxy.config.dashboard_secret 2>/dev/null || :)
  _tmp="/tmp/hp-why-conn.$$.json"
  if [ -n "$_api" ] && wget -T 4 -qO "$_tmp" ${_sec:+--header="Authorization: Bearer $_sec"} "http://127.0.0.1:$_api/connections" >/dev/null 2>&1; then
    echo '---------- 核心当前连接（匹配上面的域名 / cloudflare-ech.com） ----------'
    ucode -e 'import { readfile } from "fs"; let c = json(readfile(ARGV[0])) || {}; let n = 0;
      for (let x in c.connections || []) { let m = x.metadata || {}; let h = m.host || m.sniffHost || "";
        let hit = (h == "cloudflare-ech.com"); for (let i = 1; i < length(ARGV); i++) if (index(h, ARGV[i]) >= 0) hit = true;
        if (!hit) continue; n++;
        print(sprintf("  %s %s:%s ← %s  出口 %s  规则 %s %s\n", h, m.destinationIP || "", m.destinationPort || "", m.sourceIP || "", join(" > ", x.chains || []), x.rule || "", x.rulePayload || "")); }
      if (!n) print("  （没有匹配的连接：先在电脑上打开网页再运行）\n");' "$_tmp" "$@" 2>/dev/null || echo '  解析失败'
  else
    echo '[提示] Clash API 读取失败，跳过当前连接'
  fi
  rm -f "$_tmp"
  echo '电脑上也可以直接打开 https://huavod.com/cdn-cgi/trace 看 loc=（CN = 直连）。'
}

off() {
  [ -d "$BACKUP" ] || fail '找不到 feature-original 备份目录，拒绝盲目回滚。'
  live && { "$UI_INIT" disable >/dev/null 2>&1 || :; "$SCHED_INIT" disable >/dev/null 2>&1 || :; }
  hp_manifest | while read -r _k _m _p _a _b; do
    case "$_k" in
      patch)
        if [ -f "$BACKUP/${_p##*/}" ]; then cp -p "$BACKUP/${_p##*/}" "$R$_p"
        elif [ -f "$BACKUP/${_p##*/}.before-exec-acl" ]; then cp -p "$BACKUP/${_p##*/}.before-exec-acl" "$R$_p"
        else say "警告：没有 ${_p##*/} 的原版备份，保留当前文件"; fi ;;
      new|link) rm -f "$R$_p" ;;
    esac
  done
  if live; then
    sed -i '/#hp-sub-/d;/#hp-tunscan/d;/#hp-score/d' "$HP_CRONTAB" 2>/dev/null || :
    /etc/init.d/cron restart >/dev/null 2>&1 || :
    [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || :
    rm -rf /var/run/homeproxy/hp-chain.d /var/run/homeproxy/hp-chain-*.json 2>/dev/null || :
    hp_cache_bust
  fi
  rm -f "$PERSIST"
  say '界面层已卸载：上游文件已从 feature-original 还原；规则列表等用户文件保留。'
}

hp_clash_api_report() {
  echo '========== Hiddify-Core / Clash API =========='
  if [ -x /usr/bin/hiddify-core ]; then
    /usr/bin/hiddify-core version 2>&1 | sed -n '1p'
    /usr/bin/hiddify-core version 2>&1 | grep -q 'with_clash_api' && echo 'Clash API 编译特性：[正常]' || echo 'Clash API 编译特性：[缺失]'
  else
    echo 'hiddify-core：[未安装或不可执行]'
  fi
  _cfg=/var/run/homeproxy/hiddify-core-c.json
  _port=''
  [ -s "$_cfg" ] && command -v jsonfilter >/dev/null 2>&1 && \
    _port=$(jsonfilter -i "$_cfg" -e '@.experimental.clash_api.external_controller' 2>/dev/null | sed -n '1s/.*://p')
  if [ -z "$_port" ]; then
    _port=$(uci -q get homeproxy.config.dashboard_port 2>/dev/null || :)
    case "$_port" in ''|*[!0-9]*) _port=9096 ;; esac
    _port=$((_port + 1))
  fi
  _secret=$(uci -q get homeproxy.config.dashboard_secret 2>/dev/null || :)
  _tmp="/tmp/homeproxy-clash-main-$$.json"
  if wget -T 4 -qO "$_tmp" ${_secret:+--header="Authorization: Bearer $_secret"} "http://127.0.0.1:$_port/proxies/main-out" >/dev/null 2>&1 && [ -s "$_tmp" ]; then
    echo "Clash API 127.0.0.1:$_port /proxies/main-out：[正常]"
    command -v jsonfilter >/dev/null 2>&1 && echo "main-out 当前选中：$(jsonfilter -i "$_tmp" -e '@.now' 2>/dev/null || :)"
  else
    echo "Clash API 127.0.0.1:$_port /proxies/main-out：[请求失败]"
  fi
  rm -f "$_tmp"
}

# 开了“永久在线”时 rpcd 会话在重启后恢复，会话权限停留在登录那一刻；把 HomeProxy ACL 的 file 权限补进 root 的现有会话，免得页面 fs.exec 被拒。
hp_session_regrant() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v ubus >/dev/null 2>&1 && command -v ucode >/dev/null 2>&1 || return 0
  set -- /usr/share/rpcd/acl.d/luci-app-homeproxy*.json
  [ -e "$1" ] || return 0
  rg_uc="/tmp/hp-regrant.$$.uc"
  cat > "$rg_uc" <<'__HP_REGRANT_UC__'
import { readfile } from 'fs';
let o = [], seen = {};
for (let f in ARGV) {
	let j = null;
	try { j = json(readfile(f) || '{}'); } catch (e) { j = null; }
	if (type(j) !== 'object') continue;
	for (let g in j) for (let m in [ 'read', 'write' ]) {
		const fl = (type(j[g]) === 'object' && type(j[g][m]) === 'object') ? j[g][m].file : null;
		if (type(fl) !== 'object') continue;
		for (let p in fl) for (let fn in (type(fl[p]) === 'array' ? fl[p] : [])) {
			if (seen[p + '\t' + fn]) continue;
			seen[p + '\t' + fn] = true;
			push(o, [ p, fn ]);
		}
	}
}
print(sprintf('%J', o));
__HP_REGRANT_UC__
  rg_objs=$(ucode "$rg_uc" "$@" 2>/dev/null) || rg_objs=''
  rm -f "$rg_uc"
  case "$rg_objs" in ''|'[ ]'|'[]') return 0 ;; esac
  ubus -t 10 wait_for session >/dev/null 2>&1 || return 0
  rg_n=0
  for rg_sid in $(ubus call session list 2>/dev/null | sed -n 's/.*"ubus_rpc_session": *"\([0-9a-f]\{32\}\)".*/\1/p'); do
    rg_u=$(ubus call session get "{\"ubus_rpc_session\":\"$rg_sid\",\"keys\":[\"username\"]}" 2>/dev/null | sed -n 's/.*"username": *"\([^"]*\)".*/\1/p')
    [ "$rg_u" = root ] || continue
    ubus call session grant "{\"ubus_rpc_session\":\"$rg_sid\",\"scope\":\"file\",\"objects\":$rg_objs}" >/dev/null 2>&1 && rg_n=$((rg_n + 1))
  done
  [ "$rg_n" -gt 0 ] && say "已把 HomeProxy 的脚本执行权限补进 $rg_n 个已登录会话（不用重新登录）"
  return 0
}

# HP_MUSE_RULE_V1：Muse AI 独立规则。只补缺失的规则，不覆盖用户已选的节点或测速池；--pool-only 只做一次测速池复制。
hp_ensure_muse_rule() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v uci >/dev/null 2>&1 || return 0
  uci -q get homeproxy.config >/dev/null 2>&1 || return 0
  local _hp_mode="${1:-full}" _hp_muse_changed=0 _hp_main_mode _hp_id _hp_count=0
  local _hp_ai_sec _hp_ai_pos _hp_rule_node _hp_pool_seeded _hp_muse_pos _hp_migrated _hp_candidates _muse_domains

  _hp_migrated=$(uci -q get homeproxy.config.hp_muse_migrated_v1 || true)
  if ! uci -q get homeproxy.hp_muse >/dev/null 2>&1; then
    if [ "$_hp_mode" = "--pool-only" ]; then
      return 0
    fi
    if [ "$_hp_mode" = "--boot-once" ] && [ "$_hp_migrated" = 1 ]; then
      return 0
    fi
    uci -q set 'homeproxy.hp_muse=app_rule' || return 1
    uci -q set 'homeproxy.hp_muse.enabled=1'
    uci -q set 'homeproxy.hp_muse.source=custom'
    uci -q set 'homeproxy.hp_muse.custom_service_name=Muse AI'
    uci -q set 'homeproxy.hp_muse.custom_mode=domains'
    # One domain per line: the format of the LuCI textarea and of default-app-rules.
    # Muse AI: 22 deduplicated domains (same list as custom/homeproxy-default-app-rules),
    # one per line like the LuCI textarea.
    _muse_domains='skiv.com mus.ai meta.com muse.ai museai.com meta.ai metaaivm.com metaaiusercontent.com ecto1usercontent.com ecto1.ai hatch.ecto1.ai hatch-api.meta.ai auth.meta.com meta.graph.meta.com atmeta.com meta-agents-apps.workers.dev ai.meta.com node.hatch.one meta.privacy-gateway.cloudflare.com meta.hpke-keys.privacy-gateway.cloudflare.com meta-ohttp-relay-prod.fastly-edge.com meta-ohttp-config-prod.fastly-edge.com'
    uci -q set "homeproxy.hp_muse.custom_domains=$(printf '%s\n' $_muse_domains)"
    uci -q set 'homeproxy.hp_muse.node=urltest'
    uci -q set 'homeproxy.hp_muse.label=Muse AI'
    uci -q set 'homeproxy.hp_muse.urltest_interval=1800'
    uci -q set 'homeproxy.hp_muse.urltest_tolerance=150'
    uci -q set 'homeproxy.hp_muse.urltest_failover=1'
    uci -q set 'homeproxy.hp_muse.hp_own_pool=1'
    uci -q set 'homeproxy.config.hp_muse_migrated_v1=1'
    _hp_muse_changed=1
  elif [ "$_hp_migrated" != 1 ] && [ "$_hp_mode" != "--pool-only" ]; then
    uci -q set 'homeproxy.config.hp_muse_migrated_v1=1'
    _hp_muse_changed=1
  fi

  # A fresh template starts at main-out. Clone the current main URLTest list once,
  # giving Muse its own selectable/testable group. A manually selected single node
  # or an already configured Muse URLTest/Fallback/Balancer pool is left untouched.
  _hp_rule_node=$(uci -q get homeproxy.hp_muse.node || true)
  _hp_pool_seeded=$(uci -q get homeproxy.hp_muse.hp_muse_pool_seeded || true)
  if { [ "$_hp_rule_node" = main-out ] || [ "$_hp_rule_node" = urltest ]; } && [ "$_hp_pool_seeded" != 1 ] &&
     [ -z "$(uci -q get homeproxy.hp_muse.urltest_nodes || true)" ] &&
     [ -z "$(uci -q get homeproxy.hp_muse.fallback_nodes || true)" ] &&
     [ -z "$(uci -q get homeproxy.hp_muse.balancer_nodes || true)" ]; then
    _hp_main_mode=$(uci -q get homeproxy.config.main_node || true)
    if [ "$_hp_main_mode" = urltest ]; then
      _hp_candidates=$(uci -q get homeproxy.config.main_urltest_nodes || true)
      if [ -z "$_hp_candidates" ] && [ "$(uci -q get homeproxy.config.hp_urltest_selector_enabled || true)" = 1 ]; then
        _hp_candidates=$(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '
          $1=="homeproxy" && $2=="config" && $3=="hp_urltest_groups" {
            v=$0; sub(/^[^=]*=/,"",v); gsub(/\047/,"",v)
            for (i=1;i<=split(v,a," ");i++) if (a[i]!="") grp[a[i]]=1
          }
          $1=="homeproxy" && $2=="config" && $3=="hp_urltest_manual_nodes" {
            v=$0; sub(/^[^=]*=/,"",v); gsub(/\047/,"",v)
            for (i=1;i<=split(v,a," ");i++) if (a[i]!="") man[++nm]=a[i]
          }
          $1=="homeproxy" && $2=="config" && $3=="hp_urltest_excluded_nodes" {
            v=$0; sub(/^[^=]*=/,"",v); gsub(/\047/,"",v)
            for (i=1;i<=split(v,a," ");i++) if (a[i]!="") exc[a[i]]=1
          }
          $1=="homeproxy" && $3=="node" && NF==3 { isnode[$2]=1; order[++no]=$2 }
          $1=="homeproxy" && $3=="grouphash" { v=$4; gsub(/\047/,"",v); ghash[$2]=v }
          END {
            for (i=1;i<=nm;i++) { id=man[i]; if (isnode[id] && !exc[id] && !seen[id]++) printf "%s ", id }
            for (i=1;i<=no;i++) { id=order[i]; if (grp[ghash[id]] && !exc[id] && !seen[id]++) printf "%s ", id }
          }')
      fi
      for _hp_id in $_hp_candidates; do
        uci -q get "homeproxy.$_hp_id" >/dev/null 2>&1 || continue
        uci -q add_list "homeproxy.hp_muse.urltest_nodes=$_hp_id"
        _hp_count=$((_hp_count + 1))
      done
      if [ "$_hp_count" -gt 0 ]; then
        uci -q set 'homeproxy.hp_muse.node=urltest'
        uci -q set 'homeproxy.hp_muse.hp_own_pool=1'
        uci -q set 'homeproxy.hp_muse.hp_muse_pool_seeded=1'
        _hp_muse_changed=1
        say 'Muse AI 已复制主 URLTest 节点成员，建立独立测速组'
      fi
    fi
  fi

  # Muse must be tested before ai_noncn, whose remote rule-set also contains muse.ai.
  # Only reorder when hp_muse is currently AFTER ai_noncn.
  if [ "$_hp_mode" != "--pool-only" ]; then
    _hp_ai_sec=$(uci -q show homeproxy 2>/dev/null | awk -F'[.=]' '
      /^homeproxy\.[^.=]+=app_rule$/ { sec=$2 }
      $1=="homeproxy" && $3=="source" { v=$4; gsub(/\047/,"",v); if (v=="ai_noncn" && sec!="") { print sec; exit } }')
    if [ -n "$_hp_ai_sec" ]; then
      _hp_muse_pos=$(uci -q show homeproxy 2>/dev/null | awk '
        /^homeproxy\.[^.=]+=[^.=]+$/ { s=$0; sub(/^homeproxy\./,"",s); sub(/=.*$/,"",s); if (s=="hp_muse") { print n; exit } n++ }')
      _hp_ai_pos=$(uci -q show homeproxy 2>/dev/null | awk -v target="$_hp_ai_sec" '
        /^homeproxy\.[^.=]+=[^.=]+$/ { s=$0; sub(/^homeproxy\./,"",s); sub(/=.*$/,"",s); if (s==target) { print n; exit } n++ }')
      if [ -n "$_hp_muse_pos" ] && [ -n "$_hp_ai_pos" ] && [ "$_hp_muse_pos" -gt "$_hp_ai_pos" ]; then
        uci -q reorder "homeproxy.hp_muse=$_hp_ai_pos" || return 1
        _hp_muse_changed=1
      fi
    fi
  fi

  if [ "$_hp_muse_changed" = 1 ]; then
    uci -q commit homeproxy || return 1
  fi
  [ "$_hp_mode" = "--pool-only" ] || say 'Muse AI 独立规则已就绪（分流优先级高于通用 AI）；节点可在「规则」中单独指定'
}

hp_seed_exported_apps() {
  [ -z "${HPL_ROOT:-}" ] || return 0
  command -v uci >/dev/null 2>&1 || { say 'UCI 不可用，未导入默认规则'; return 1; }
  local source="$HP_SCRIPT/../resources/default-app-rules.uci" testdir="$WORK/uci-app-rules-check" sec count
  [ -s "$source" ] && [ -f /etc/config/homeproxy ] || { say '规则模板或 HomeProxy 配置不存在'; return 1; }
  [ ! -L "$source" ] || { say '默认规则模板是符号链接，停止自动导入'; return 1; }
  [ "$(sha256sum "$source" | awk '{print $1}')" = 57aa5053c137f9cd6f00b4ef9003645908ba83fb2a29c7b04248ae4b6a59ac2b ] || { say '默认规则模板与批准的版本不同，停止自动导入'; return 1; }
  if uci -q show homeproxy | grep -Eq '^homeproxy\.[^.=]+=app_rule$'; then
    say '已有分流规则，保留原配置，不导入默认规则'; return 0
  fi
  if [ -n "$(uci -q changes homeproxy 2>/dev/null || true)" ]; then
    say 'HomeProxy 存在未提交的更改，未导入默认规则'; return 1
  fi
  for sec in $(awk '$1 == "config" && $2 == "app_rule" {gsub(/\047/, "", $3); print $3}' "$source"); do
    case "$sec" in ''|*[!A-Za-z0-9_]*) say '默认规则节名不安全，停止导入'; return 1 ;; esac
    if uci -q get "homeproxy.$sec" >/dev/null 2>&1; then say '默认规则节名与已有配置冲突，未导入'; return 1; fi
  done
  mkdir -p "$testdir/config" "$testdir/delta" || return 1
  cp -p /etc/config/homeproxy "$testdir/config/homeproxy" || return 1
  uci -c "$testdir/config" -t "$testdir/delta" -q -m import homeproxy < "$source" || { say '默认规则预检导入失败'; return 1; }
  uci -c "$testdir/config" -t "$testdir/delta" -q commit homeproxy || { say '默认规则预检提交失败'; return 1; }
  count=$(uci -c "$testdir/config" -t "$testdir/delta" -q show homeproxy | grep -Ec '^homeproxy\.[^.=]+=app_rule$' || true)
  [ "$count" = 16 ] || { say '默认规则预检数量不是 16，未修改当前配置'; return 1; }
  uci -q -m import homeproxy < "$source" || { say '默认规则导入失败，请检查 UCI 暂存'; return 1; }
  uci -q commit homeproxy || { say '默认规则提交失败，请检查 UCI 暂存'; return 1; }
  rm -rf "$testdir"
  say '已导入 16 条默认规则；未包含节点 ID，空测速组暂时回退主节点。'
}

# >>> HP-LAYER-GENERATED >>>
# 由 tools/hp-layer-pack.py 根据上游原版与目标文件树生成，请勿手工修改。
hp_manifest() {
  cat <<'__HP_MANIFEST__'
seed 0666 /etc/homeproxy/resources/default-app-rules.uci - -
new 0666 /etc/homeproxy/scripts/core_version_cached.sh - 6691ad535afbd978f6ab450d108b2aaea5a52f0a1ddda6aa225217537fd61ae9
patch 0666 /etc/homeproxy/scripts/firewall_post.ut 91a44be5aaf63cf2f55b403e0aa737a97fcad53895908e99a74e3b837b0488da 81463e410d6213c3c139a7b51bde36dcb6381962653ccf36e71e0b0494f4cef6
patch 0666 /etc/homeproxy/scripts/generate_client.uc 1ee880be5f75f36e6c3c4da461a74e5bffc001be9519109d2551657d2e41052f 8c85668ddffab005fd86ac6ac072c70397edc06a39225edfec3f1e92db5e3fea
patch 0666 /etc/homeproxy/scripts/homeproxy.uc eb1330dc9acba31f42084a8429c0474f71e59bf7ca14d08e2d59b6d29764e6d4 fc00fb1c04b55278324b070fc36006325dba283765dc4f0a83fb52fb162a89df
new 0666 /etc/homeproxy/scripts/hp-cards.sh - 115dc4c0620cae7bc8fc4a005afaaac888b8e8de8832be8ac18dfc6a62a12b7a
new 0666 /etc/homeproxy/scripts/hp-netq-worker.sh - 1ac5552cc3161e590f3616af7969eb635e95bb751832a25686dd8fa5c5f809bd
new 0666 /etc/homeproxy/scripts/hp-netq.sh - 72dee5da2c84bfa39c263c9f441a3f9234332731617a1c27293e8bc0c0469015
new 0666 /etc/homeproxy/scripts/hp-netq.uc - 2bb61f0c3413c72f6668fe2188dd913b68d55687008b2139f5e2666c5a1f96a7
new 0666 /etc/homeproxy/scripts/hp-res-async.sh - acdbb196b48eb640c29709ee2000b276c7b80fd6905d3ebed84c6a41c14a7d28
new 0666 /etc/homeproxy/scripts/hp-score.sh - 0178a09cb9907e6f2c07b14b1ac274efe4b6248e9c6314559ad5d987cf27fbbf
new 0666 /etc/homeproxy/scripts/hp-score.uc - eef54a46b2868c1ee2b11a6d70f2a413b7212d82c3706a82d50109788ca4f147
new 0666 /etc/homeproxy/scripts/hp_blackhole.sh - d59c4abacc0248696e032c84de7891a5bb5abf6ad527d3374fb6a04801454301
new 0666 /etc/homeproxy/scripts/hp_chain_sub.uc - 9f3a5120cf57e76913c3367c3f1b44a785b5e14d3bfef3ffa1ecebf62016c855
new 0666 /etc/homeproxy/scripts/hp_deferred_restart.sh - d6d6b44c3fac9ae7a929f0b54bbb9fafb8379bb8f8652f649279d887a9711ac2
new 0666 /etc/homeproxy/scripts/hp_guard.sh - 90582004305b60e515cdb3f7f825c2dfe018a7be23dbc054b241abf44be790d1
new 0666 /etc/homeproxy/scripts/hp_node_sets.uc - 99da87ad3014fd99e6331946227c4ad0bb0ef61faf3522c2d32da7a26c6e02e9
new 0666 /etc/homeproxy/scripts/hp_tunnel_health.uc - 69757dc83da2b8b8218421657187194c1a372bf4451039d58b849ef4cbd5a507
new 0666 /etc/homeproxy/scripts/hp_tunnel_scan.sh - 82fbb5076dd761617524551a5639edf7d2f04c8a4a008b3b4dc1ea7b62f0073e
new 0666 /etc/homeproxy/scripts/hp_tunnel_scan.uc - 2c98e386ea882948c3b76200d97859fa1c15eea51de636e0ba86155048564e00
new 0666 /etc/homeproxy/scripts/start_subscription_update.sh - 76911577b177484cfa2d31b4cff4100aa4380ea7fd9f6cc1722fd81bebd7b98c
new 0666 /etc/homeproxy/scripts/subscription_update_status.sh - cd1f4ba8efb8acae8940a03a5350f7f0ae26e9b1d86a0e8f06cfc9ed0f4a575b
new 0666 /etc/homeproxy/scripts/subscription_update_worker.sh - aff7b9982b37cce27a1094e7acb88ef2edf2a6c79502a521f7a88eb4dd9385b9
patch 0666 /etc/homeproxy/scripts/update_crond.sh bea6204dde9e1e4cbc58fb26020e9ace786a032eda70f670922258bc70b1e6d2 95f47bff35cd5b99083776cd027c7be57705822007cced00f9d8a6465240c894
patch 0666 /etc/homeproxy/scripts/update_resources.sh 2a4c34b4eee8548670e5135d23813f706f6b37e86c4905a1679a95b5cc7f9f3b de60dbbdd5ce363e975fcf123d09cc24047faaa33f987bbf548d44d34eca4680
new 0666 /etc/homeproxy/scripts/update_subscription_one.sh - 9c588598411b4b7d46b18a2319b56615d60184b513e386b95d11d68caf97ef3d
new 0666 /etc/homeproxy/scripts/update_subscription_schedule.sh - 445ee3e671397f7346875309a09b964f66dc60f1314fe17f474ce8de79483ea0
patch 0666 /etc/homeproxy/scripts/update_subscriptions.uc 5b6e48911c0d4935ba90929ce48dacf15bb1fa03b5b25bad713daaa6c40fdf88 a9e1d25ecfb1b7b0a33cff7ddc9b2072f46837d165fd9823ef9c36a3595646d4
patch 0666 /etc/init.d/homeproxy 57b8b7e53c0437b61e647f226257e852dc224bcf41d24e40e58306e79968fdfa 4e356959182383d512c3844fd8be4b06ecaccc33725da10e5225cd55d01d4b12
new 0666 /etc/init.d/homeproxy-subscription-scheduler - 37d4eb058f70e14b752401665736c042d92c8cc8a128d55a5ebc3b383297a63d
new 0666 /etc/init.d/homeproxy-ui-layer - b062a4a59e0d56b65080cfe4834782cb7608cee6754d530a178ddeb99a9b0c9e
new 0666 /usr/share/rpcd/acl.d/luci-app-homeproxy-cards.json - 68dd28283634a2d573a6962e6b1820b78eaef55cab36261a37a3a4404e8368a9
new 0666 /usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json - fb47ade63a56330b8039b60493f1fd98c985f1a81f3e2f41fda5c8cdc58063fd
new 0666 /usr/share/rpcd/acl.d/luci-app-homeproxy-score.json - af8915ff3462144599eec677d4b87603ae37fff83df33a9471a52f91155d6745
patch 0666 /usr/share/rpcd/acl.d/luci-app-homeproxy.json 77052b4ab308c86e9e413700b53ee8749c325cd034ae2faa9033d1b585eac71d 9e1fd392c776e88eb7e4257517255e217c450c2deada7c1cf225faebf75834d9
patch 0666 /usr/share/rpcd/ucode/luci.homeproxy 25cff2f63ab0a488e80a1c53085083e9b7b78932a126c41a2021d3abe4762873 2d08ced0e5febfa8f1d7d66a12e076ef96b0f24d9d2460f70190c30f9573ebe1
new 0666 /www/luci-static/custom-layer/homeproxy-cards.js - 9f83c2c501ec80858427d669cf29c83f5a2f84737011b45f984a217cd5e2bdb4
new 0666 /www/luci-static/custom-layer/homeproxy-fastdeps.js - 2a2365e5d51c51fb2a5987e47113e99908d38c396b8aecfa082565b37a7ee652
new 0666 /www/luci-static/custom-layer/homeproxy-netq.js - b82f8137cbe94c8509ee8f4a49387b53bc58596bd422aa132af8f4c60f6c7244
new 0666 /www/luci-static/custom-layer/homeproxy-node-extras.js - db7898aa333b58844fec0f549d0b39034a105bf853c5570cc66f303cb15aaa61
new 0666 /www/luci-static/custom-layer/homeproxy-score.js - 09e45ca3a26af74694c0a838dc42dbddff65ed6c08a5272491a9aa486a546cee
new 0666 /www/luci-static/custom-layer/homeproxy-theme.js - 1737c9dd199d74cb9829ffcc15fee3c8a08cde2bf4a7885c8973f873edc299de
new 0666 /www/luci-static/custom-layer/homeproxy-urltest-selector.js - 92bb194b44f25beb4138286f71ca310aaec4a0d17f765e34fc4ec68f30674d00
new 0666 /www/luci-static/resources/homeproxy-cards.js - 9f83c2c501ec80858427d669cf29c83f5a2f84737011b45f984a217cd5e2bdb4
new 0666 /www/luci-static/resources/homeproxy-fastdeps.js - 2a2365e5d51c51fb2a5987e47113e99908d38c396b8aecfa082565b37a7ee652
new 0666 /www/luci-static/resources/homeproxy-netq.js - b82f8137cbe94c8509ee8f4a49387b53bc58596bd422aa132af8f4c60f6c7244
new 0666 /www/luci-static/resources/homeproxy-node-extras.js - db7898aa333b58844fec0f549d0b39034a105bf853c5570cc66f303cb15aaa61
new 0666 /www/luci-static/resources/homeproxy-score.js - 09e45ca3a26af74694c0a838dc42dbddff65ed6c08a5272491a9aa486a546cee
new 0666 /www/luci-static/resources/homeproxy-theme.js - 1737c9dd199d74cb9829ffcc15fee3c8a08cde2bf4a7885c8973f873edc299de
new 0666 /www/luci-static/resources/homeproxy-urltest-selector.js - 92bb194b44f25beb4138286f71ca310aaec4a0d17f765e34fc4ec68f30674d00
patch 0666 /www/luci-static/resources/homeproxy.js f0e89f930282fd3cdef2e552d1e8f50dc1c88930d3cb4f15a8ddd09d8f235585 dce4497bd15821355e86a231b0793b382a61bd8f018c6a499158ef1b21ff0d7a
patch 0666 /www/luci-static/resources/view/homeproxy/client.js 792c1e9a5f15e37ef5330ded42d13fa3d593382b405dd0ebdf8b0635fde25f7b f8bbdd22fc0a664fb3b0513e90b137486fbb499b0252649afe6329cc77fec45c
patch 0666 /www/luci-static/resources/view/homeproxy/node.js d933ac3f95cdcaad19a39012ff7e9f8120e1a431c912ba6785753e3b69938815 30102b6bdbcb22b2390075832151aaf5f2878f08b10ea052a0c2d5aff1b89906
patch 0666 /www/luci-static/resources/view/homeproxy/server.js dfff9f67b8eac6caeb605a2beaab00fa872bcc0627d3fd3ab4aaa2fb5956b0ab 2eeac9d7d043c7dc6d2bd9236bfb059510c00ca8dcf96a928433b7e99ce9735c
patch 0666 /www/luci-static/resources/view/homeproxy/status.js 3a1b6c29e74dbefe849a2e4ff4df50dcf1f6697088c4cad9289cb43a53879e97 bee4a094f2bd8ebce7f4435a9c4fe13031de9315f2cce98483529ad70c074405
__HP_MANIFEST__
}

hp_payloads() {
hp_put /etc/homeproxy/resources/default-app-rules.uci <<'__HP_EOF__'
config app_rule 'hp_rs_adrules'
	option enabled '1'
	option source 'custom'
	option custom_service_name '广告规则集'
	option custom_mode 'url_domain'
	option custom_format 'binary'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/adrules.srs'
	option label '广告规则集'
	option node 'reject-out'

# HP_MUSE_RULE_V2: dedicated egress with full Muse/Meta domain list; keep before the generic AI rule.
# Domains matched as domain_suffix by generator (muse-domains-route). Refresh-safe via default-app-rules + ensure-muse.
config app_rule 'hp_muse'
	option enabled '1'
	option source 'custom'
	option custom_service_name 'Muse AI'
	option custom_mode 'domains'
	option custom_domains 'skiv.com
mus.ai
meta.com
muse.ai
museai.com
meta.ai
metaaivm.com
metaaiusercontent.com
ecto1usercontent.com
ecto1.ai
hatch.ecto1.ai
hatch-api.meta.ai
auth.meta.com
meta.graph.meta.com
atmeta.com
meta-agents-apps.workers.dev
ai.meta.com
node.hatch.one
meta.privacy-gateway.cloudflare.com
meta.hpke-keys.privacy-gateway.cloudflare.com
meta-ohttp-relay-prod.fastly-edge.com
meta-ohttp-config-prod.fastly-edge.com'
	option node 'urltest'
	option label 'Muse AI'
	option urltest_interval '1800'
	option urltest_tolerance '150'
	option urltest_failover '1'
	option hp_own_pool '1'

# 通用 AI 组：独立自动测速池；Gemini + Arena 双 URL 并行探测，任一地址成功即视为节点可用，失败节点按周期重测。
config app_rule 'hp_ai_noncn'
	option enabled '1'
	option source 'ai_noncn'
	option node 'urltest'
	option label 'AI服务'
	option urltest_tolerance '100'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/ai.srs'
	option hp_rs_enabled '1'
	option urltest_interval '1800'
	option urltest_interrupt_exist_connections '0'
	option hp_own_pool '1'

# AI_仅IPV4: 独立 URLTest 池；与通用 AI 组使用相同的 Gemini + Arena 双 URL 并行探测。
config app_rule 'AI'
	option enabled '1'
	option source 'custom'
	option custom_service_name 'AI_仅IPV4'
	option custom_mode 'domains'
	option custom_domains 'arena.ai'
	option node 'urltest'
	option label 'AI_仅IPV4'
	option urltest_interval '1800'
	option urltest_tolerance '80'
	option urltest_interrupt_exist_connections '0'
	option hp_own_pool '1'

config app_rule 'hp_youtube'
	option enabled '1'
	option source 'youtube'
	option node 'urltest'
	option label '油管视频'
	option urltest_tolerance '150'
	option urltest_failover '1'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/youtube.srs'
	option hp_rs_enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_github'
	option enabled '1'
	option source 'github'
	option node 'urltest'
	option label '代码托管'
	option urltest_tolerance '150'
	option urltest_failover '1'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/gits.srs'
	option hp_rs_enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_telegram'
	option enabled '1'
	option source 'telegram'
	option node 'urltest'
	option label 'Telegram'
	option urltest_tolerance '150'
	option urltest_failover '1'
	option hp_own_pool '1'

config app_rule 'hp_twitter'
	option enabled '1'
	option source 'twitter'
	option node 'urltest'
	option label 'Twitter/X'
	option urltest_tolerance '150'
	option urltest_failover '1'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/socialmedia.srs'
	option hp_rs_enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_tiktok'
	option enabled '1'
	option source 'tiktok'
	option node 'urltest'
	option label 'TikTok'
	option urltest_tolerance '150'
	option urltest_failover '1'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/tiktok.srs'
	option hp_rs_enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_google'
	option enabled '1'
	option source 'google'
	option node 'urltest'
	option label '谷歌'
	option urltest_tolerance '150'
	option urltest_failover '1'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/google.srs'
	list hp_rs_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/googlefcm.srs'
	option hp_rs_enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_rs_stream'
	option enabled '1'
	option source 'custom'
	option custom_service_name '流媒体规则集'
	option custom_mode 'url_domain'
	option custom_format 'binary'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/netflix.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/disney.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/spotify.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/hbo.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/primevideo.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/hulu.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/twitch.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/abema.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/bahamut.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/dazn.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/dmm.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/niconico.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/mytvsuper.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/apple-tv.srs'
	option label '流媒体规则集'
	option node 'urltest'
	option hp_own_pool '1'

config app_rule 'hp_rs_social'
	option source 'custom'
	option custom_service_name '社交论坛规则集'
	option custom_mode 'url_domain'
	option custom_format 'binary'
	option label '社交论坛规则集'
	option node 'urltest'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/forum.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/talkatone.srs'
	option enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_rs_finance'
	option source 'custom'
	option custom_service_name '加密金融规则集'
	option custom_mode 'url_domain'
	option custom_format 'binary'
	option label '加密金融规则集'
	option node 'urltest'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/crypto.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/paypal.srs'
	option enabled '1'
	option hp_own_pool '1'

config app_rule 'hp_rs_tech'
	option source 'custom'
	option custom_service_name '苹果代理规则集'
	option custom_mode 'url_domain'
	option custom_format 'binary'
	option label '苹果代理规则集'
	option node 'urltest'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/apple-proxy.srs'
	list custom_url 'https://gcore.jsdelivr.net/gh/QuixoticHeart/rule-set@ruleset/singbox/version5/onedrive.srs'
	option enabled '1'
	option hp_own_pool '1'

config app_rule 'HW'
	option enabled '1'
	option source 'custom'
	option custom_service_name '海外视频组'
	option custom_mode 'domains'
	option custom_domains 'huaren.live
huavod.com'
	option node 'urltest'
	option label '海外视频组'
	option hp_own_pool '1'

config app_rule 'hp_cloudflare'
	option enabled '1'
	option source 'cloudflare'
	option node 'direct-out'
	option label '奈飞与CF网络'
	option urltest_tolerance '150'
	option urltest_failover '1'
__HP_EOF__
hp_put /etc/homeproxy/scripts/core_version_cached.sh <<'__HP_EOF__'
#!/bin/sh
PROG=/usr/bin/hiddify-core
C=/etc/homeproxy/.core-version.cache
L=/var/run/homeproxy/core-version.lock
K=$(ls -lL "$PROG" 2>/dev/null | awk '{print $5"-"$6"-"$7"-"$8}')
if [ -s "$C" ] && [ "$(sed -n 1p "$C")" = "key $K" ]; then
  sed 1d "$C"
  exit 0
fi
mkdir -p /var/run/homeproxy
[ -d "$L" ] && [ -n "$(find "$L" -maxdepth 0 -mmin +10 2>/dev/null)" ] && rmdir "$L" 2>/dev/null
if [ -x "$PROG" ] && mkdir "$L" 2>/dev/null; then
  ( "$PROG" version > "$C.tmp" 2>/dev/null && grep -q 'version' "$C.tmp" &&
      { echo "key $K"; cat "$C.tmp"; } > "$C.new" && mv "$C.new" "$C"
    rm -f "$C.tmp" "$C.new"; rmdir "$L" 2>/dev/null ) </dev/null >/dev/null 2>&1 &
fi
[ "${1:-}" = wait ] && { while [ -d "$L" ]; do sleep 1; done; [ -s "$C" ] && sed 1d "$C"; exit 0; }
# A stale result (older binary) is better than blocking rpcd.
[ -s "$C" ] && sed 1d "$C"
exit 0
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-cards.sh <<'__HP_EOF__'
#!/bin/sh
# HP_CARDS_V1 布局存取：o=id,id;h=id;w=id=2 这种安全字符格式，不存标题、不存任意文本
set -eu
F=/etc/homeproxy/cards-layout.txt
case "${1:-get}" in
  get) [ -s "$F" ] && cat "$F" || true ;;
  set)
    v="${2:-}"
    [ "${#v}" -le 4096 ] || exit 2
    case "$v" in *[!A-Za-z0-9_,\;=:-]*) exit 2 ;; esac
    mkdir -p /etc/homeproxy
    printf '%s' "$v" > "$F.tmp" && mv "$F.tmp" "$F"
    chmod 0644 "$F" 2>/dev/null || true
    echo '布局已保存到路由器'
    ;;
  reset) rm -f "$F"; echo '布局已复位' ;;
  *) echo '用法：hp-cards.sh [get|set 布局|reset]' >&2; exit 2 ;;
esac
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-netq-worker.sh <<'__HP_EOF__'
#!/bin/sh
# Internal job runner; NOT listed in browser file.exec ACL.
umask 077
D=/tmp/homeproxy-netq
[ -d "$D/lock" ] || exit 1
echo $$ > "$D/lock/pid"
trap 'rm -f "$D/lock/pid"; rmdir "$D/lock" 2>/dev/null || :' EXIT
timeout 30 ucode /etc/homeproxy/scripts/hp-netq.uc run
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-netq.sh <<'__HP_EOF__'
#!/bin/sh
# Only two browser-exposed operations; all endpoints are compiled-in constants.
set -eu
umask 077
D=/tmp/homeproxy-netq
UC=/etc/homeproxy/scripts/hp-netq.uc
mkdir -p "$D"
case "${1:-status}" in
  status) exec ucode "$UC" status ;;
  start)
    now=$(date +%s); last=$(cat "$D/last-start" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if ! mkdir "$D/lock" 2>/dev/null; then
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      case "$pid" in ''|*[!0-9]*)
        lock_age=$((now - $(stat -c %Y "$D/lock" 2>/dev/null || echo "$now")))
        if [ "$lock_age" -lt 15 ]; then echo '正在实时测速中…'; exit 0; fi
        ;;
      esac
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo '正在实时测速中…'; exit 0; fi
      mkdir "$D/reaping" 2>/dev/null || { echo '正在实时测速中…'; exit 0; }
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then rmdir "$D/reaping"; echo '正在实时测速中…'; exit 0; fi
      if mv "$D/lock" "$D/stale.$$" 2>/dev/null; then rm -f "$D/stale.$$/pid"; rmdir "$D/stale.$$" 2>/dev/null || :; fi
      mkdir "$D/lock" 2>/dev/null || { rmdir "$D/reaping"; echo '正在实时测速中…'; exit 0; }
      rmdir "$D/reaping"
    fi
    if [ "$((now-last))" -lt 3 ]; then rmdir "$D/lock"; echo '刚刚已发起测速，正在读取结果…'; exit 0; fi
    date +%s > "$D/last-start"
    /etc/homeproxy/scripts/hp-netq-worker.sh >"$D/worker.log" 2>&1 &
    echo '已启动实时测速：国内 1 站强制直连 + 海外 3 站Passwall同款实际站点经当前出站真测（每轮最多扣3次10W，失败如实显示）+ 两路出口 IP。'
    ;;
  *) echo '用法：hp-netq.sh [status|start]' >&2; exit 2 ;;
esac
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-netq.uc <<'__HP_EOF__'
#!/usr/bin/ucode
/* HomeProxy real-time network quality (Passwall status-page model):
 *  - 4 connectivity cards exactly as Passwall: Aliyun + Google + GitHub +
 *    YouTube, each probing its own real URL with a HEAD request.
 *  - Aliyun probes router WAN direct. Google/GitHub/YouTube probe through
 *    the current outbound via a loopback SOCKS inbound forced to route.final
 *    (lee approved 2026-12-15): exactly one HEAD each, at most 3 Worker/KV
 *    requests per round when the current node is a CF Worker. Manual only,
 *    like Passwall: no auto probe on page open, no periodic probing.
 *  - Latency = time_starttransfer - time_pretransfer (Passwall algorithm). */
import {readfile,writefile,rename,unlink,stat,open,readlink,mkdir,popen} from 'fs';

const TMP='/tmp/homeproxy-netq',RESULT=TMP+'/result.json';
const UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';
/* Passwall 状态页同款 4 张连通卡（Openwrt-Passwall/openwrt-passwall
 * status.htm + connect_status，2026-12-15 核对）：阿里云 / Google /
 * GitHub / YouTube，有几个用几个，不再自编海外三站。每张卡真测自己
 * 的实际地址，不拿公共 204 冒充站点。阿里云直连；海外三站经当前
 * 出站 SOCKS 真测（lee 2026-12-15 决定），每站只发 1 个 HEAD、不重试
 * 不换址，每轮最多扣 3 次 Worker 额度；延迟算法与 Passwall 相同。
 * 与 Passwall 一样只点测：打开页面不自动测、不定时测，闲置扣 0/天。 */
const CN=[
 ['aliyun','阿里云','https://www.aliyun.com/',0,'www.aliyun.com']
];
const FG=[
 ['google','Google','https://www.google.com/generate_204'],
 ['github','GitHub','https://github.com/'],
 ['youtube','YouTube','https://www.youtube.com/generate_204']
];
const BUILTIN_NAMES={
 youtube:'YouTube',
 google:'Google',
 github:'GitHub',
 ai_noncn:'AI 服务',
 cloudflare:'Cloudflare',
 telegram:'Telegram',
 twitter:'Twitter/X',
 tiktok:'TikTok'
};
const CN_EXIT_URL='https://r.inews.qq.com/api/ip2city';
const CN_EXIT_FALLBACK='https://ip.3322.net/';
const CN_EXIT_FALLBACK2='https://myip.ipip.net/';
const CN_EXIT_FALLBACK3='https://nstool.netease.com/';
/* 落地 IP 用非 Cloudflare 的回显（ipinfo，带 ASN/机构名）：CF Workers 类节点访问 Cloudflare 托管的网站时走的是 PROXYIP，
 * 用 cloudflare trace 看到的是 PROXYIP 而不是普通网站看到的出口。ipinfo 拿不到（限流等）才退回 trace */
const PROXY_EXIT_URL='https://ipinfo.io/json';
const PROXY_EXIT_FALLBACK='https://api.ip.sb/geoip';
const PROXY_EXIT_FALLBACK2='https://ipv4.icanhazip.com/';
const PROXY_EXIT_FALLBACK3='https://api.ipify.org/';
const DC_ORG=['cloudflare','google','amazon','aws','microsoft','azure','oracle','digitalocean','akamai','linode','vultr','choopa','ovh','hetzner','alibaba','aliyun','tencent','contabo','leaseweb','m247','datacamp','cdn77','g-core','gcore','hostinger','hostwinds','racknerd','bandwagon','it7 ','dmit','colocrossing','psychz','zenlayer','cogent','hurricane','fastly','huawei cloud','byteplus','bytedance','scaleway','ionos','kamatera','netcup','buyvm','frantech','greencloud','misaka','hkt global','pccw global','servers.com','datapacket','quadranet','sharktech','egihosting','cloudie','dataidea'];
function is_dc_org(org){org=lc(''+(org||''));if(!length(org))return null;for(let k in DC_ORG)if(index(org,k)>=0)return true;return false;}

function sq(s){return "'"+replace(''+s,"'","'\\''")+"'";}
function sh(s){let p=popen(s);if(!p)return '';let v=p.read('all');p.close();return v;}
function hp_json(s){try{let j=json(s||'{}');return type(j)=='object'?j:{};}catch(e){return {};}}
function hp_encode(s){
 s=''+s;
 let out='';
 for(let i=0;i<length(s);i++){
  let c=substr(s,i,1);
  out+=match(c,/^[A-Za-z0-9_.~-]$/)?c:sprintf('%%%02X',ord(c));
 }
 return out;
}

function valid_ip(ip){
 if(type(ip)!='string'||length(ip)>45)return false;
 if(index(ip,':')>=0){
  if(!match(ip,/^[0-9a-fA-F:]+$/)||index(ip,':::')>=0)return false;
  let halves=split(ip,'::'),parts=filter(split(ip,':'),(p)=>length(p)>0);
  if(length(halves)>2||(length(halves)==1&&length(parts)!=8)||(length(halves)==2&&length(parts)>=8))return false;
  if(length(halves)==1&&(substr(ip,0,1)==':'||substr(ip,-1)==':'))return false;
  for(let p in parts)if(length(p)>4)return false;
  return true;
 }
 let parts=split(ip,'.');if(length(parts)!=4)return false;
 for(let n in parts)if(!match(n,/^[0-9]{1,3}$/)||int(n)>255)return false;
 return true;
}

function hp_config(){
 for(let path in ['/var/run/homeproxy/hiddify-core-c.json','/var/run/homeproxy/hiddify-c.json','/var/run/homeproxy/sing-box-c.json']){
  let text=readfile(path);if(!text)continue;
  let cfg=hp_json(text),a=(cfg.experimental||{}).clash_api||{};
  let m=match(a.external_controller||'',/^([^:]+|\[[^\]]+\]):([0-9]{1,5})$/);
  let port=m?int(m[2]):9096;
  if(port<1||port>65535)port=9096;
  let host=(m&&index(m[1],':')>=0)?'[::1]':'127.0.0.1';
  let secret=''+(a.secret||'');
  if(length(secret)>512||match(secret,/[[:cntrl:]]/))return {error:'Clash API 认证配置格式不受支持'};
  let signature=match(trim(sh('sha256sum '+sq(path)+' 2>/dev/null')),/^[0-9a-f]{64}/);
  let dash={port:null,lan:false,ui:false};
  for(let sv in (type(cfg.services)=='array'?cfg.services:[])){
   if(type(sv)!='object'||sv.type!='api')continue;
   dash.port=int(sv.listen_port)||null;
   dash.lan=!!(sv.listen&&sv.listen!='127.0.0.1'&&sv.listen!='::1'&&sv.listen!='localhost');
   dash.ui=!!(type(sv.dashboard)=='object'&&sv.dashboard.enabled);
  }
  return {
   dash:dash,
   signature:signature?signature[0]:('ts-'+length(text)),
   cfg:cfg,
   port:port,
   base:'http://'+host+':'+port,
   secret:secret
  };
 }
 return {error:'HomeProxy 客户端尚未运行（未找到运行配置）'};
}

let HP_API_SEQ=0;
function hp_api(h,path,timeout){
 let suffix=(readlink('/proc/self')||'p')+'.'+(++HP_API_SEQ),
     cf=TMP+'/api.'+suffix+'.conf',out=TMP+'/api.'+suffix+'.json',meta=TMP+'/api.'+suffix+'.meta',
     fp=open(cf,'w',0600);
 if(!fp)return {error:'无法创建本地 API 认证文件'};
 if(length(h.secret))fp.write('header = '+sprintf('%J','Authorization: Bearer '+h.secret)+'\n');
 fp.close();
 unlink(out);unlink(meta);
 let of=open(out,'w',0600);if(!of){unlink(cf);return {error:'无法创建本地 API 结果文件'};}of.close();
 let rc=system('curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=http')+' --request GET --connect-timeout 2 --max-time '+timeout+
  ' --max-filesize 2097152 --config '+sq(cf)+' --output '+sq(out)+' --write-out '+sq('%{http_code}')+' '+sq(h.base+path)+' >'+sq(meta)+' 2>/dev/null',int((timeout+2)*1000));
 let code=int(trim(readfile(meta)||'0')),body=hp_json(readfile(out));
 unlink(cf);unlink(out);unlink(meta);
 return {rc:rc,status:code,body:body};
}

function find_cfg_item(cfg,tag){
 for(let o in cfg.outbounds||[])if(o.tag==tag)return o;
 for(let e in cfg.endpoints||[])if(e.tag==tag)return e;
 return null;
}

function mode_cn_label(ty){
 ty=lc(''+(ty||''));
 if(ty=='balancer'||ty=='loadbalance'||ty=='load-balance')return '负载均衡';
 if(ty=='urltest'||ty=='url-test')return '测速组';
 if(ty=='fallback')return '故障转移';
 if(ty=='selector'||ty=='select')return '手动组';
 return '';
}

/* Parse /etc/config/homeproxy app_rule & node labels cleanly without external deps */
let HP_MAIN={};
function parse_hp_uci(){
 let raw=readfile('/etc/config/homeproxy')||'';
 let rules=[],nodeLabels={},cur=null;
 for(let line in split(raw,'\n')){
  let s=trim(replace(line,'\t',' '));
  if(!length(s)||substr(s,0,1)=='#')continue;
  let cm=null;
  if(substr(s,0,7)=='config '){
   let rest=trim(substr(s,7)),sp=index(rest,' '),nm=sp<0?'':trim(substr(rest,sp+1));
   if(length(nm)>1&&(substr(nm,0,1)=="'"||substr(nm,0,1)=='"'))nm=substr(nm,1,length(nm)-2);
   cm=[null,sp<0?rest:substr(rest,0,sp),nm];
  }
  if(cm){
   if(cur){
    if(cur._type=='app_rule')push(rules,cur);
    else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
    else if(cur._type=='homeproxy'&&cur._name=='config')HP_MAIN=cur;
   }
   cur={_type:cm[1],_name:cm[2]||'',list_vals:[]};
   continue;
  }
  if(!cur)continue;
  let om=null,kind=substr(s,0,7)=='option '?'option':substr(s,0,5)=='list '?'list':null;
  if(kind){
   let rest=trim(substr(s,length(kind)+1)),sp=index(rest,' ');
   if(sp>0)om=[null,kind,substr(rest,0,sp),trim(substr(rest,sp+1))];
  }
  if(!om)continue;
  let val=trim(om[3]);
  if((substr(val,0,1)=="'"&&substr(val,-1)=="'")||(substr(val,0,1)=='"'&&substr(val,-1)=='"'))
   val=substr(val,1,length(val)-2);
  if(om[1]=='list'){
   push(cur.list_vals,val);
   cur[om[2]]=(cur[om[2]]?cur[om[2]]+' ':'')+val;
  }else{
   cur[om[2]]=val;
  }
 }
 if(cur){
  if(cur._type=='app_rule')push(rules,cur);
  else if(cur._type=='node'&&cur._name&&cur.label)nodeLabels[cur._name]=cur.label;
  else if(cur._type=='homeproxy'&&cur._name=='config')HP_MAIN=cur;
 }
 return {rules:rules,nodeLabels:nodeLabels};
}

function resolve_rule_outbound(r,px,cfg,nodeLabels){
 if(r.enabled!='1')return null;
 let mode=r.mode||'';
 if(mode=='direct')return {tag:'direct-out',badge:'直连规则'};
 if(mode=='block')return {tag:'block-out',badge:'阻断规则'};
 let src=r.source||'';
 let title=src=='custom'?(trim(r.custom_service_name||'')||'自定义组'):(BUILTIN_NAMES[src]||src||'分流组');
 if(index(['urltest','balance','fallback'],mode)>=0){
  let label=src=='custom'?((trim(r.custom_service_name||'')||'custom')+'-'+r._name):src;
  let tag='app-'+label+'-out';
  if(px[tag]||find_cfg_item(cfg,tag)){
   let mtext=mode=='balance'?'负载均衡':mode=='urltest'?'测速组':'故障转移';
   return {tag:tag,badge:title+' · '+mtext,title:title,mode:mtext};
  }
 }
 let gm=match(r.node||'',/^hp-ovpn-auto-([1-3])$/);
 if(r.node=='hp-ovpn-auto'||gm){
  /* HP_RULE_SEL_V1：规则有自己的卡片「规则·规则名」时按它显示（describe_outbound 会顺着 now 找到实际节点） */
  let SN={youtube:'油管视频',ai_noncn:'AI 服务（非大陆）',github:'代码托管',cloudflare:'奈飞与CF网络',google:'谷歌',telegram:'Telegram',twitter:'Twitter/X',tiktok:'TikTok'};
  let sl=trim(r.label||''),cn=trim(r.custom_service_name||'');
  if(sl==r._name&&(r.source!='custom'||length(cn)))sl='';
  if(!length(sl))sl=r.source=='custom'?cn:(SN[r.source]||'');
  if(!length(sl))sl=r._name;
  for(let t in ['规则·'+sl,'规则·'+sl+'-'+r._name])
   if(px[t]){let now=type(px[t].now)=='string'?px[t].now:'';return {tag:t,badge:title+' · 规则卡片'+(length(now)?'（当前：'+now+'）':''),title:title,mode:'规则卡片'};}
 }
 if(gm){
  /* HP_OVPN_GRP_V1：家宽 / 视频 / 双跳 等多个测速组；组没建（关了 / 没挑到节点）时生成器改用了全部 OpenVPN 节点的测速组 */
  let gn=HP_MAIN['hp_ovpn_g'+gm[1]+'_name']||['家宽','视频','双跳'][+gm[1]-1];
  for(let t in (r.hp_ovpn_fallback=='0'?['OpenVPN自动测速组-'+gn,'OpenVPN自动测速组-'+gn+gm[1]]:['OpenVPN故障转移组-'+gn,'OpenVPN故障转移组-'+gn+gm[1],'OpenVPN自动测速组-'+gn,'OpenVPN自动测速组-'+gn+gm[1]]))
   if(px[t]||find_cfg_item(cfg,t))return {tag:t,badge:title+' · OpenVPN 自动测速-'+gn,title:title,mode:'OpenVPN 自动测速-'+gn};
 }
 if(r.node=='hp-ovpn-auto'||gm){
  let otag=(cfg.route||{}).final||'main-out';
  for(let t in (r.hp_ovpn_fallback=='0'?['OpenVPN自动测速组','hp-ovpn-auto-ut']:['OpenVPN故障转移组','hp-ovpn-auto-out','OpenVPN自动测速组','hp-ovpn-auto-ut']))
   if(px[t]||find_cfg_item(cfg,t)){otag=t;break;}
  return {tag:otag,badge:title+' · OpenVPN 自动测速',title:title,mode:'OpenVPN 自动测速'};
 }
 if(r.node){
  if(r.node=='main'){
   let ftag=(cfg.route||{}).final||'main-out';
   if(ftag=='direct-out'||ftag=='block-out')ftag='main-out';
   return {tag:ftag,badge:title+' · 主节点',title:title,mode:'主节点'};
  }
  let nlabel=nodeLabels[r.node]||'';
  let cand1='cfg-'+r.node+'-out';
  if(px[cand1]||find_cfg_item(cfg,cand1))return {tag:cand1,badge:title+(nlabel?' · '+nlabel:''),title:title,mode:nlabel};
  if(nlabel&&(px[nlabel]||find_cfg_item(cfg,nlabel)))return {tag:nlabel,badge:title+' · '+nlabel,title:title,mode:nlabel};
 }
 /* Fallback scan in px for matching app-<title>*-out */
 if(length(title)){
  for(let k in keys(px)){
   if(index(k,'app-'+title)==0)return {tag:k,badge:title,title:title,mode:mode_cn_label(px[k].type)};
  }
 }
 return null;
}

function has_any(hay,list){for(let k in list)if(index(hay,k)>=0)return true;return false;}
function site_matches_rule(siteId,r){
 let src=lc(r.source||'');
 let hay=lc(join(' ',[r.source||'',r.custom_service_name||'',r.custom_ruleset_url||'',r.domain||'',r.domain_suffix||'',r.domain_keyword||'']));
 if(siteId=='youtube')
  return src=='youtube'||has_any(hay,['youtube','googlevideo','ytimg','油管','视频流媒','国外视频']);
 if(siteId=='google')
  return src=='google'||has_any(hay,['geosite-google','/google.srs','google','gstatic','googleapis','谷歌']);
 if(siteId=='github')
  return src=='github'||has_any(hay,['github','gitlab','代码托管','开发者']);
 if(siteId=='chatgpt')
  return src=='ai_noncn'||has_any(hay,['ai_noncn','category-ai','openai','chatgpt','ai服务','ai 服务','人工智能']);
 if(siteId=='claude')
  return src=='ai_noncn'||has_any(hay,['ai_noncn','category-ai','anthropic','claude','ai服务','ai 服务','人工智能']);
 if(siteId=='cloudflare')
  return src=='cloudflare'||has_any(hay,['cloudflare','cf网络','奈飞与cf']);
 return false;
}

function describe_outbound(tag,px,cfg){
 let p=px[tag]||{},ty=lc(''+(p.type||'')),modeText=mode_cn_label(ty);
 let curTag=tag,seen={};
 for(let d=0;d<8;d++){
  if(seen[curTag])break;
  seen[curTag]=true;
  let cp=px[curTag];
  if(!cp)break;
  let cty=lc(''+(cp.type||''));
  if(index(['selector','urltest','url-test','fallback'],cty)>=0&&type(cp.now)=='string'&&length(cp.now)){
   curTag=cp.now;
   continue;
  }
  break;
 }
 let item=find_cfg_item(cfg,curTag)||find_cfg_item(cfg,tag)||{};
 let members=type(p.all)=='array'?length(p.all):0;
 let server=item.server||item.address||'';
 let port=item.server_port||item.port||null;
 let sni=(item.tls&&item.tls.server_name)||server||'';
 let proto=item.type||ty||'proxy';
 let detour=item.detour||'';
 return {
  tag:tag,
  active:curTag,
  mode:modeText,
  members:members,
  server:server,
  port:port,
  sni:sni,
  protocol:proto,
  detour:detour
 };
}

function hp_context(h,answer){
 if(h.error)return {ok:false,reason:h.error};
 if(answer.rc!=0||answer.status!=200||type(answer.body.proxies)!='object')
  return {ok:false,reason:answer.status==401||answer.status==403?'本机 Clash API 认证失败':'本机 Clash API 不可用 ('+answer.status+')'};
 let cfg=h.cfg,px=answer.body.proxies,finalTag=(cfg.route||{}).final||'main-out';
 if(finalTag=='direct-out'||finalTag=='block-out'){
  /* bypass mode: final direct, overseas split rules still proxy; measure via main-out */
  if(px['main-out']||find_cfg_item(cfg,'main-out'))finalTag='main-out';
  else if(px['hp-score-out']||find_cfg_item(cfg,'hp-score-out'))finalTag='hp-score-out';
  else return {ok:false,reason:'当前全局主出站为直连/阻断，且无主代理组，未启用代理节点'};
 }
 if(!px[finalTag]&&!find_cfg_item(cfg,finalTag))
  return {ok:false,reason:'运行配置未找到默认主出站 '+finalTag};
 let info=describe_outbound(finalTag,px,cfg);
 let uciData=parse_hp_uci();
 let siteTargets={};
 let defaultMode=info.mode||(info.active!=finalTag?info.active:'');
 let defaultBadge='主节点'+(defaultMode?' · '+defaultMode:'');
 for(let s in FG){
  let sid=s[0],matched=null;
  for(let r in uciData.rules){
   if(!site_matches_rule(sid,r))continue;
   let res=resolve_rule_outbound(r,px,cfg,uciData.nodeLabels);
   if(res){matched=res;break;}
  }
  if(!matched)matched={tag:finalTag,badge:defaultBadge,title:'主节点',mode:defaultMode};
  let sub=describe_outbound(matched.tag,px,cfg);
  matched.active=sub.active;
  matched.detour=sub.detour;
  matched.protocol=sub.protocol;
  siteTargets[sid]=matched;
 }
 let displayTag=info.mode?(finalTag+' ('+info.mode+(info.members?' · '+info.members+' 节点':'')+(info.active!=finalTag?' → '+info.active:'')+')'):info.active;
 if(length(info.detour))displayTag+=' [链式前置: '+info.detour+']';
 return {
  ok:true,
  port:h.port,
  tag:displayTag,
  final_tag:finalTag,
  active_tag:info.active,
  mode:info.mode,
  members:info.members,
  server:info.server||(info.mode?'动态分组调度':'隧道端点'),
  server_port:info.port,
  sni:info.sni||(length(info.detour)?('链式隧道 → '+info.detour):'按节点/分组配置'),
  protocol:info.protocol,
  detour:info.detour,
  config_id:h.signature,
  targets:siteTargets,
  key:h.signature+'|'+finalTag+'|'+info.active
 };
}

function hp_load_context(){
 let h=hp_config();
 return {h:h,ctx:h.error?{ok:false,reason:h.error}:hp_context(h,hp_api(h,'/proxies',3))};
}

function hp_public(c){
 return c.ok?{
  ok:true,port:c.port,tag:c.tag,final_tag:c.final_tag,active_tag:c.active_tag,
  mode:c.mode,members:c.members,server:c.server,port_num:c.server_port,
  sni:c.sni,protocol:c.protocol,detour:c.detour,config_id:c.config_id,targets:c.targets
 }:{ok:false,reason:c.reason};
}

function measure_info(p,ctx){
 /* lee 决定（2026-12-15）：海外三站经当前出站 SOCKS 真测，接受每轮
  * 最多扣 3 次 Worker 额度（每站 1 个 HEAD，不重试、不换址）。 */
 let tag=ctx&&ctx.ok?(ctx.active_tag||ctx.final_tag):'当前出站';
 return {mode:'passwall-proxy',tag:tag,kind:'Passwall同款真延迟经当前出站',quota_per_run:3,
  proxy:p?p.proxy:null,
  label:'Passwall同款实际站点经当前出站真测（每轮最多扣3次10W）'};
}
function measure_targets(measure){
 let t={};
 for(let s in FG)t[s[0]]={tag:measure.tag,badge:measure.label,active:measure.tag};
 return t;
}
function paths(h){
 if(h.error)return {ok:true,dedicated:false,has_cn_dns_rule:false,direct:null,proxy:null,mixed:null,
  note:'核心未运行：阿里云直连实测，海外三站无法经当前出站真测（如实失败，不回退直连冒充）'};
 let cfg=h.cfg,inbs=cfg.inbounds||[],dPort=null,pPort=null,mPort=null,hasCnDnsRule=false;
 for(let i in inbs){
  if(i.tag=='hp-netq-direct'&&i.listen_port)dPort=int(i.listen_port);
  else if(i.tag=='hp-netq-proxy'&&i.listen_port)pPort=int(i.listen_port);
  else if(i.type=='mixed'&&i.listen_port&&!length(i.users||[]))mPort=int(i.listen_port);
 }
 for(let r in ((cfg.dns||{}).rules||[])){
  if(r.inbound=='hp-netq-direct')hasCnDnsRule=true;
 }
 return {
  ok:true,
  dedicated:!!dPort,
  has_cn_dns_rule:hasCnDnsRule,
  direct:dPort?('http://127.0.0.1:'+dPort):null,
  proxy:pPort?('socks5h://127.0.0.1:'+pPort):null,
  mixed:mPort?('socks5h://127.0.0.1:'+mPort):null,
  note:pPort?'':'提示：重启一次 HomeProxy 后将启用当前出站专用 SOCKS 检测入口；在此之前海外三站如实失败，不回退直连'
 };
}
function resolve_cn_ipv4(host){
 let out=sh('nslookup '+sq(host)+' 223.5.5.5 2>/dev/null || nslookup '+sq(host)+' 119.29.29.29 2>/dev/null');
 let seen=false;
 for(let line in split(out,'\n')){
  let s=trim(line);
  if(index(s,'Name:')==0){seen=true;continue;}
  if(!seen)continue;
  let m=match(s,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(m&&valid_ip(m[1])&&index(m[1],'127.')!=0&&index(m[1],'198.18.')!=0)return m[1];
 }
 return null;
}

function empty_rows(list,reason,targets){
 return map(list,(t)=>{
  let tgt=targets?targets[t[0]]:null;
  return {
   id:t[0],name:t[1],url:t[2],state:'unknown',ms:null,
   group:tgt?tgt.badge:null,outbound:tgt?tgt.tag:null,
   reason:reason,history:[]
  };
 });
}
function empty_exit(kind,measure){
 let name=kind=='direct'?'国内直连出口':'公共直连出口（回显不经出站，不扣10W）';
 return {id:'exit-'+kind,name:name,state:'unknown',ip:null,ms:null,reason:'等待实时测速'};
}
function recent(r){return r.checked&&time()-r.checked<=540;}
function summary(rows,ctx,p){
 if(!ctx.ok)return '核心状态：'+ctx.reason+'；海外三站无法经当前出站真测（如实失败）';
 let r=filter(rows,(x)=>recent(x)),passList=filter(r,(x)=>x.state=='pass');
 if(length(r)){
  let m=measure_info(p,ctx);
  let base='海外实时真连接通过 '+length(passList)+'/'+length(r)+' 站（'+m.label+'）';
  return (p&&length(p.note))?(base+' · '+p.note):base;
 }
 let m2=measure_info(p,ctx);return ((p&&length(p.note))?p.note+' · ':'')+'点击「立即全量测速」实测国内 1 站（直连）+ 海外 3 站 + 两路出口 IP；海外走'+m2.label;
}

/* Passwall 同款计时：只发 HEAD、不下载正文；延迟 = time_starttransfer - time_pretransfer
 * （去掉 DNS / TCP / TLS 握手，只算一次请求往返），握手时间单独给出；收到任何 HTTP 响应（含 3xx/4xx/5xx）即算连通 */
const PW_FMT='%{http_code} %{time_pretransfer} %{time_starttransfer}';
function pw_meta(id){
 let m=match(trim(readfile(TMP+'/'+id+'.meta')||''),/^([0-9]{3}) ([0-9.]+) ([0-9.]+) ([0-9]+)$/);
 unlink(TMP+'/'+id+'.meta');unlink(TMP+'/'+id+'.body');
 if(!m)return {code:0,rc:-1,ms:null,hs:null,ok:false};
 let code=int(m[1]),pre=+m[2],st=+m[3],rc=int(m[4]);
 let ok=rc==0&&code>=200&&code<600&&st>0&&st>=pre;
 let ms=int((st-pre)*1000+0.5);if(ms<1)ms=1;
 return {code:code,rc:rc,ok:ok,ms:ok?ms:null,hs:ok?int(pre*1000+0.5):null};
}
function pw_rc_text(rc){
 return {'5':'代理地址解析失败','6':'域名解析失败','7':'连接被拒绝','28':'超时','35':'TLS 握手失败','52':'服务器无响应','56':'连接被中断','60':'证书校验失败','97':'SOCKS 代理连接失败'}[''+rc]||('curl 错误 '+rc);
}

function cn_curl_cmd(job,p){
 /* 真 WAN 直连：路由器本机 curl 不经核心入站（核心 direct-out/china-dns/fake-ip/IPv6 任一异常都会误报直连不通），
  * 大陆 DNS 223.5.5.5 解析 IPv4 + --resolve 固定，-4 避开 AAAA 坏节点，SNI/证书仍按域名校验 */
 let id=job.id,rip=resolve_cn_ipv4(job.host);
 let resolveArg=rip?(' --resolve '+sq(job.host+':443:'+rip)):'';
 let proxyArg=rip?(' --proxy '+sq('')+' --noproxy '+sq('*')+' -4'):((p.direct&&p.has_cn_dns_rule)?(' --proxy '+sq(p.direct)+' --noproxy '+sq('')):(' --proxy '+sq('')+' --noproxy '+sq('*')));
 return 'curl -q --http1.1 --silent'+proxyArg+resolveArg+' --proto '+sq('=https')+
  ' -A '+sq(UA)+' -H '+sq('Accept: text/html,application/xhtml+xml,application/json,*/*;q=0.8')+
  ' --head --connect-timeout 3 --max-time 6 --retry 1 --retry-delay 1 --output /dev/null'+
  ' --write-out '+sq(PW_FMT)+' '+sq(job.url)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; printf " %s\\n" "$?" >>'+sq(TMP+'/'+id+'.meta');
}

function cn_exit_cmd(p){
 /* 同 cn_curl_cmd：真 WAN 直连优先（大陆 DNS 解析 IPv4 + --resolve + -4，不经核心），
  * qq 回显失败再试 3322、ipip（原 4.ipw.cn 已死，空回复），都失败才退回核心 hp-netq-direct 入站兜底 */
 let id='exit-direct';
 let ip1=resolve_cn_ipv4('r.inews.qq.com'),ip2=resolve_cn_ipv4('ip.3322.net'),ip3=resolve_cn_ipv4('myip.ipip.net'),ip4=resolve_cn_ipv4('nstool.netease.com');
 let r1=ip1?(' --resolve '+sq('r.inews.qq.com:443:'+ip1)):'';
 let r2=ip2?(' --resolve '+sq('ip.3322.net:443:'+ip2)):'';
 let r3=ip3?(' --resolve '+sq('myip.ipip.net:443:'+ip3)):'';
 let r4=ip4?(' --resolve '+sq('nstool.netease.com:443:'+ip4)):'';
 let direct='curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' -4';
 let via=(p.direct&&p.has_cn_dns_rule)?('curl -q --http1.1 --silent --proxy '+sq(p.direct)+' --noproxy '+sq('')):null;
 let tail=' --proto '+sq('=https')+' -A '+sq(UA)+' --connect-timeout 3 --max-time 6 --retry 1 --retry-delay 1 --output '+sq(TMP+'/'+id+'.body')+
  ' --write-out '+sq(PW_FMT)+' ';
 let cmd=direct+r1+tail+sq(CN_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r2+tail+sq(CN_EXIT_FALLBACK)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r3+tail+sq(CN_EXIT_FALLBACK2)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  direct+r4+tail+sq(CN_EXIT_FALLBACK3)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; ';
 if(via)cmd+='if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  via+tail+sq(CN_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; ';
 return cmd+'printf " %s\\n" "$rc" >>'+sq(TMP+'/'+id+'.meta');
}

function overseas_exit_cmd(){
 /* 海外出口回显也直连（不经隧道/Worker）：ipinfo 失败依次换备用回显，全失败如实报 */
 let id='exit-proxy';
 let base='curl -q --http1.1 --silent --proxy '+sq('')+' --noproxy '+sq('*')+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 3 --max-time 6 --output '+sq(TMP+'/'+id+'.body')+' --write-out '+sq(PW_FMT)+' ';
 return base+sq(PROXY_EXIT_URL)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; '+
  'if [ "$rc" != "0" ] || ! grep -q '+sq('"ip"')+' '+sq(TMP+'/'+id+'.body')+' 2>/dev/null; then '+
  base+sq(PROXY_EXIT_FALLBACK)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  base+sq(PROXY_EXIT_FALLBACK2)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'if [ "$rc" != "0" ] || [ ! -s '+sq(TMP+'/'+id+'.body')+' ]; then '+
  base+sq(PROXY_EXIT_FALLBACK3)+' >'+sq(TMP+'/'+id+'.meta')+' 2>/dev/null; rc=$?; fi; '+
  'printf " %s
" "$rc" >>'+sq(TMP+'/'+id+'.meta');
}

function fg_real_cmd(job){
 /* 海外三站：真测卡片自己的实际地址，经当前出站专用 SOCKS 入站
  * (hp-netq-proxy，生成器强制 route.final)。每站只发 1 个 HEAD：
  * 不重试、不换址、不回退直连，每轮最多扣 3 次 Worker 额度。
  * 入站不存在时直接写失败 meta，不发任何请求。 */
 let id='fr_'+job.id;
 let meta=sq(TMP+'/'+id+'.meta');
 if(!job.proxy)
  return 'printf "000 0 0 7\n" >'+meta;
 let base='curl -q --http1.1 --silent --proxy '+sq(job.proxy)+' --noproxy '+sq('')+' --proto '+sq('=https')+' -A '+sq(UA)+
  ' --connect-timeout 3 --max-time 5 --output /dev/null'+
  ' --write-out '+sq(PW_FMT)+' ';
 return base+sq(job.url)+' >'+meta+' 2>/dev/null; printf " %s\n" "$?" >>'+meta;
}
function parse_cn_job(job){
 let r=pw_meta(job.id);
 return {
  id:job.id,name:job.name,url:job.url,status:r.code,rc:r.rc,checked:time(),
  group:'国内直连',outbound:'direct-out',
  ms:r.ms,hs:r.hs,
  state:r.ok?'pass':r.rc==28?'timeout':'failed',
  reason:r.ok?('国内直连可达 (HTTP '+r.code+') · 请求往返 '+r.ms+' ms · 首次握手 '+r.hs+' ms'):('直连失败：'+pw_rc_text(r.rc))
 };
}

function parse_cn_exit(){
 let id='exit-direct';
 let body=trim(readfile(TMP+'/'+id+'.body')||'');
 let t=pw_meta(id),code=t.code,rc=t.rc,ms=t.ms;
 let ip=null,colo='直连';
 let j=hp_json(body);
 if(type(j)=='object'&&valid_ip(j.ip)){
  ip=j.ip;
  let region=trim((j.province||'')+(j.isp||''));
  if(length(region))colo=region;
 }else if(valid_ip(body)){
  ip=body;
 }else{
  let im=match(body,/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3})/);
  if(im&&valid_ip(im[1]))ip=im[1];
  if(!ip){let dm=match(body,/-([0-9]{1,3})-([0-9]{1,3})-([0-9]{1,3})-([0-9]{1,3})\.nstool\.netease\.com/);if(dm){let dip=dm[1]+'.'+dm[2]+'.'+dm[3]+'.'+dm[4];if(valid_ip(dip))ip=dip;}}
 }
 let pass=rc==0&&code>=200&&code<400&&!!ip;
 return {
  id:id,name:'国内直连出口',url:CN_EXIT_URL,status:code,rc:rc,checked:time(),
  ip:ip,loc:ip?'CN':null,colo:ip?colo:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  hs:pass?t.hs:null,
  reason:pass?('国内直连公网出口 ('+colo+') · 请求往返 '+ms+' ms · 首次握手 '+t.hs+' ms'):('国内出口回显失败：'+pw_rc_text(rc))
 };
}

function parse_overseas_exit(measure){
 let id='exit-proxy';
 let body=readfile(TMP+'/'+id+'.body')||'';
 let t=pw_meta(id),code=t.code,rc=t.rc,ms=t.ms;
 let j=hp_json(body),ip=null,loc=null,colo=null,org=null,src='ipinfo';
 if(valid_ip(j.ip)){
  ip=j.ip;
  loc=match(''+(j.country_code||j.country||''),/^[A-Z][A-Z]$/)?(j.country_code||j.country):null;
  colo=length(''+(j.city||''))?substr(''+j.city,0,40):null;
  org=length(''+(j.org||''))?substr(''+j.org,0,80):null;
 }else if(valid_ip(trim(body))){
  src='plain';ip=trim(body);
 }else{
  src='cloudflare';
  let ipm=match(body,/(^|\n)ip=([^\r\n]+)/);ip=ipm?trim(ipm[2]):null;
  let lm=match(body,/(^|\n)loc=([A-Z]{2})(\r|\n|$)/),cm=match(body,/(^|\n)colo=([A-Z]{3,4})(\r|\n|$)/);
  loc=lm?lm[2]:null;colo=cm?cm[2]:null;
 }
 let okIp=valid_ip(ip)?ip:null;
 let pass=rc==0&&code==200&&!!okIp,dc=is_dc_org(org);
 let kind=dc===true?'机房/数据中心 IP（不是住宅）':dc===false?'非常见机房网段（ISP/住宅类，纯净度要另查）':'';
 return {
  id:id,name:'公共直连出口（回显不经出站，不扣10W）',url:src=='ipinfo'?PROXY_EXIT_URL:PROXY_EXIT_FALLBACK,status:code,rc:rc,checked:time(),
  ip:okIp,loc:okIp?loc:null,colo:okIp?colo:null,org:okIp?org:null,dc:okIp?dc:null,ms:pass?ms:null,
  state:pass?'pass':rc==28?'timeout':'failed',
  hs:pass?t.hs:null,
  reason:pass?('公共直连出口 IP（回显直连不经出站，不扣10W） '+okIp+(org?' · '+org:'')+(length(kind)?' · '+kind:'')+' · 请求往返 '+ms+' ms · 首次握手 '+t.hs+' ms'):('公共直连出口回显失败：'+pw_rc_text(rc)+' · 回显直连，不扣10W')
 };
}

function parse_fg_job(job,real){
 let via=job.active||'';
 let viaNote=(via&&via!=job.outbound)?(' → '+via):'';
 let quotaNote=' · Passwall同款实际站点经当前出站真测，本轮最多扣3次10W';
 let out={
  id:job.id,name:job.name,url:job.url,
  status:real.code,rc:real.rc,checked:time(),
  ms:real.ok?real.ms:null,hs:real.ok?real.hs:null,
  group:job.badge,outbound:job.outbound,via:via,
  measure_mode:job.measure_mode,quota_per_run:job.quota_per_run,
  state:real.ok?'pass':(real.rc==28)?'timeout':'failed',
  reason:real.ok?('实际站点经当前出站可达 (HTTP '+real.code+') · 请求往返 '+real.ms+' ms · 首次握手 '+real.hs+' ms · ['+job.badge+']'+quotaNote)
   :('实际站点经当前出站失败：'+pw_rc_text(real.rc)+' · ['+job.badge+']'+quotaNote+'（如实显示，不回退直连）')
 };
 return out;
}

function hp_identity(ctx,p){let m=measure_info(p,ctx);return ctx.config_id+'|'+ctx.final_tag+'|'+m.mode+'|'+m.tag;}
function status_identity(j,ctx,p){return j.node&&j.node.ok&&ctx.ok&&j.node_key==hp_identity(ctx,p);}

function read_status(){
 let j=hp_json(readfile(RESULT)),load=hp_load_context(),p=paths(load.h),ctx=load.ctx;
 let measure=measure_info(p,ctx),targets=measure_targets(measure);
 if(!j.schema)j={schema:1,direct:empty_rows(CN,'等待直连实测',null),proxy:empty_rows(FG,'等待海外实测（'+measure.label+'）',targets),exits:[empty_exit('direct'),empty_exit('proxy',measure)]};
 if(length(j.direct||[])!=length(CN)||(j.direct&&j.direct[0]&&j.direct[0].id!='aliyun'))
  j.direct=empty_rows(CN,'已切换 Passwall 同款4站，点击立即全量测速',null);
 if(length(j.proxy||[])!=length(FG))
  j.proxy=empty_rows(FG,'已切换 Passwall 同款4站，点击立即全量测速（'+measure.label+'）',targets);
 if(!status_identity(j,ctx,p)&&ctx.ok){
  j.proxy=empty_rows(FG,'配置或测速路径已更新，点击立即全量测速（'+measure.label+'）',targets);
  if(j.exits)j.exits=map(j.exits,(r)=>r.id=='exit-proxy'?empty_exit('proxy',measure):r);
 }
 j.measure=measure;
 j.node=hp_public(ctx);
 j.dash=(load.h&&load.h.dash)?load.h.dash:null;
 delete j.node_key;
 j.now=time();
 j.ready=p.ok;
 j.reason=!p.ok?p.reason:'';
 let pid=trim(readfile(TMP+'/lock/pid')||''),lock=stat(TMP+'/lock');
 j.running=!!(match(pid,/^[0-9]+$/)&&stat('/proc/'+pid)&&lock&&time()-lock.mtime<50);
 j.summary=summary(j.proxy||[],ctx,p);
 j.interval=30;
 j.stale_after=540;
 return j;
}

function with_history(r,oldList){
 let old=null;
 for(let x in oldList||[])if(x.id==r.id)old=x;
 r.history=slice(old?old.history||[]:[],0);
 push(r.history,{state:r.state,ms:r.ms,checked:r.checked});
 r.history=slice(r.history,-8);
 return r;
}

function run_batch(){
 mkdir(TMP,0700);
 let before=hp_load_context(),h=before.h,ctx=before.ctx,p=paths(h),prev=hp_json(readfile(RESULT));
 if(!p.ok){print(p.reason+'\n');return;}
 let measure=measure_info(p,ctx);
 let reuse=status_identity(prev,ctx,p);
 let script=[
  '#!/bin/sh','umask 077','PIDS=""',
  'cleanup() { trap - EXIT INT TERM; [ -z "$PIDS" ] || kill $PIDS 2>/dev/null || :; wait 2>/dev/null || :; }',
  'trap cleanup EXIT',"trap 'exit 130' INT","trap 'exit 143' TERM"
 ];
 let cnJobs=[];
 for(let t in CN){
  let j={id:t[0],name:t[1],url:t[2],expected:t[3],host:t[4]};
  push(cnJobs,j);
  unlink(TMP+'/'+j.id+'.body');unlink(TMP+'/'+j.id+'.meta');
  push(script,'( '+cn_curl_cmd(j,p)+' ) & PIDS="$PIDS $!"');
 }
 unlink(TMP+'/exit-direct.body');unlink(TMP+'/exit-direct.meta');
 push(script,'( '+cn_exit_cmd(p)+' ) & PIDS="$PIDS $!"');

 let fgJobs=[];
 {
  /* 海外三站：每张卡真测自己的实际地址，经当前出站 SOCKS。
   * 每站 1 个 HEAD，每轮最多扣 3 次 Worker 额度。 */
  for(let t in FG){
   let hm=match(t[2],/^https:\/\/([^\/:]+)/);
   let j={id:t[0],name:t[1],url:t[2],urls:[t[2]],host:hm?lc(hm[1]):'',proxy:p.proxy,outbound:measure.tag,badge:measure.label,
    active:ctx.ok?(ctx.active_tag||ctx.final_tag):'当前出站不可用',
    measure_mode:measure.mode,quota_per_run:measure.quota_per_run};
   push(fgJobs,j);
   unlink(TMP+'/fr_'+j.id+'.meta');
   push(script,'( '+fg_real_cmd(j)+' ) & PIDS="$PIDS $!"');
  }
  unlink(TMP+'/exit-proxy.body');unlink(TMP+'/exit-proxy.meta');
  push(script,'( '+overseas_exit_cmd()+' ) & PIDS="$PIDS $!"');
 }
 push(script,'wait; PIDS=""');
 writefile(TMP+'/batch.sh',join('\n',script)+'\n');
 system('sh '+sq(TMP+'/batch.sh'),16000);
 unlink(TMP+'/batch.sh');
 let directRows=map(cnJobs,(j)=>with_history(parse_cn_job(j),prev.direct));
 let exDirect=with_history(parse_cn_exit(),prev.exits);
 let fgRows=map(fgJobs,(j)=>with_history(parse_fg_job(j,pw_meta('fr_'+j.id)),reuse?prev.proxy:[]));
 let exProxy=with_history(parse_overseas_exit(measure),reuse?prev.exits:[]);

 let out={
  schema:1,ts:time(),now:time(),
  node:hp_public(ctx),
  node_key:ctx.ok?hp_identity(ctx,p):null,
  measure:measure,
  direct:directRows,
  proxy:fgRows,
  exits:[exDirect,exProxy]
 };
 writefile(RESULT+'.tmp',sprintf('%J',out));
 rename(RESULT+'.tmp',RESULT);
}

let cmd=ARGV[0];
if(cmd=='run'){try{run_batch();}catch(e){writefile(TMP+'/last-error.txt',''+e);print('测速后端异常：'+e+'\n');}}
else if(cmd=='status'){
 try{print(sprintf('%J',read_status())+'\n');}
 catch(e){print(sprintf('%J',{schema:1,now:time(),ready:false,reason:'后端异常：'+substr(''+e,0,160),node:{ok:false,reason:'后端异常：'+substr(''+e,0,160)},direct:[],proxy:[],exits:[]})+'\n');}
}
else exit(2);
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-res-async.sh <<'__HP_EOF__'
#!/bin/sh
# HP_RESFIX9_V1 资源更新异步启动/轮询 (由 RPC resources_update 调用)
# 用法: hp-res-async.sh <type> -- <更新命令...>
# 退出码: 2=已启动/正在更新  0=更新成功  3=已是最新  1=更新失败
# 语义: 无状态->后台启动并回2; 在跑->回2; 跑完->回真实退出码并清状态
#       (结果保留120秒, 过期作废重新启动, 防旧结果被下一次点击误领)
set -u
type="${1:-}"; shift 2>/dev/null || true
[ "${1:-}" = "--" ] && shift
case "$type" in ''|*[!a-z0-9_]*) echo "类型不合法: $type" >&2; exit 1 ;; esac
[ $# -ge 1 ] || { echo "无更新命令" >&2; exit 1; }
DIR="${HP_RES_ASYNC_DIR:-/var/run/homeproxy/res-async}"
mkdir -p "$DIR" || exit 1
run="$DIR/$type.running"; done="$DIR/$type.done"; log="$DIR/$type.log"

if [ -f "$run" ]; then
  pid="$(cat "$run" 2>/dev/null)"
  case "$pid" in ''|*[!0-9]*) pid="" ;; esac
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    exit 2
  fi
  # 进程已死却没写结果: 当失败收尾, 不无限重启
  rm -f "$run"
  [ -f "$done" ] || { printf '1\n%s\n' "$(date +%s)" > "$done"; }
fi

if [ -f "$done" ]; then
  code="$(sed -n '1p' "$done" 2>/dev/null)"
  ts="$(sed -n '2p' "$done" 2>/dev/null)"
  case "$code" in ''|*[!0-9]*) code=1 ;; esac
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  now="$(date +%s)"
  rm -f "$done"
  if [ $((now - ts)) -le 120 ]; then
    exit "$code"
  fi
  # 结果过期: 落到下面重新启动
fi

# 后台启动: 完全脱离 rpcd, 跑完写退出码+时间戳
cmd="$*"
# HP_RESFIX13: a job exit 2 means "another instance holds the lock"; passing
# it through would collide with our own 2 (= still running) and make the page
# restart the job on every poll until the deadline. Report it as a failure.
(
  eval "$cmd" >"$log" 2>&1
  rc=$?
  if [ "$rc" = 2 ]; then
    echo "另一个更新任务正在进行，稍后再点检查更新（旧库未动）" >> "$log"; rc=1
  fi
  printf '%s\n%s\n' "$rc" "$(date +%s)" > "$done.tmp.$$" && mv "$done.tmp.$$" "$done"
  rm -f "$run"
) </dev/null >/dev/null 2>&1 &
echo $! > "$run"
exit 2
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-score.sh <<'__HP_EOF__'
#!/bin/sh
# HP_SCORE_V1 入口：cron 每 30 分钟评分（一次连续分批测完全部主组，省请求额度）；手动立即评分不变；开关走 UCI（默认关）
set -eu
umask 077
UC=/etc/homeproxy/scripts/hp-score.uc
STATE=/tmp/hp-score.json
case "${1:-status}" in
  status)
    en=$(uci -q get homeproxy.config.hp_score_enabled 2>/dev/null || echo 0)
    rt=$(uci -q get homeproxy.config.hp_score_route 2>/dev/null || echo 0)
    if [ -s "$STATE" ]; then
      printf '{"enabled":%s,"route":%s,"state":' "$([ "$en" = 1 ] && echo true || echo false)" "$([ "$rt" = 1 ] && echo true || echo false)"
      cat "$STATE"
      printf '}\n'
    else
      printf '{"enabled":%s,"route":%s,"state":null}\n' "$([ "$en" = 1 ] && echo true || echo false)" "$([ "$rt" = 1 ] && echo true || echo false)"
    fi
    ;;
  cron)
    # 评分开、或有共用测速组时每30分钟跑一轮并集探测；都没有就跳过不耗额度
    if [ "$(uci -q get homeproxy.config.hp_score_enabled 2>/dev/null || echo 0)" = 1 ] || grep -q 'hp-shared-probe-groups' /var/run/homeproxy/hiddify-core-c.json 2>/dev/null; then
      exec "$0" shared
    fi
    exit 0 ;;
  shared)
    mkdir /tmp/hp-score.lock 2>/dev/null || { echo '评分正在运行，跳过'; exit 0; }
    trap 'rmdir /tmp/hp-score.lock 2>/dev/null || :' EXIT
    timeout 1200 ucode "$UC" shared
    ;;
  run)
    mkdir /tmp/hp-score.lock 2>/dev/null || { echo '评分正在运行，跳过'; exit 0; }
    trap 'rmdir /tmp/hp-score.lock 2>/dev/null || :' EXIT
    timeout 1200 ucode "$UC" run
    ;;
  enable) uci set homeproxy.config.hp_score_enabled=1; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分自动切换已开并已应用（核心已重载生成评分组）；两个开关都开才真正接管上网' ;;
  disable) uci set homeproxy.config.hp_score_enabled=0; uci commit homeproxy; echo '评分自动切换已关' ;;
  route-on) uci set homeproxy.config.hp_score_route=1; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分组接管已开并已应用（核心已重载，主流量改走评分组）' ;;
  route-off) uci set homeproxy.config.hp_score_route=0; uci commit homeproxy; timeout 60 /etc/init.d/homeproxy reload >/dev/null 2>&1 || true; echo '评分组接管已关并已应用（主流量回到主节点自动测速）' ;;
  *) echo '用法：hp-score.sh [status|run|shared|enable|disable|route-on|route-off]' >&2; exit 2 ;;
esac
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp-score.uc <<'__HP_EOF__'
'use strict';
/* HP_SCORE_V1 评分后端：连续分批探测全部主组（每批 16 个、并发 8、单探 2.5s，适配 AC42U），状态 JSON 清理 1 小时旧条目 */
import { readfile, writefile, unlink, popen } from 'fs';
const STATE = '/tmp/hp-score.json'; /* RAM 状态：定时每30分钟全测一轮，写闪存伤 overlay，重启重测即可 */
const RUNCFG = '/var/run/homeproxy/hiddify-core-c.json';
const PUBLIC_PROBE_HOST = 'cp.cloudflare.com';
const PROBE_LABEL = '零边缘脚本：优选域名源IP测公共generate_204 + 实际SNI TLS/trace校验（不发WS/代理请求，扣额度0）';
const BATCH = 16, CONC = 8;
const CORE_PROBE_URL = 'https://www.google.com/generate_204', CORE_PROBE_TIMEOUT = 5000;
function clamp(v, a, b) { return v < a ? a : (v > b ? b : v); }
/* ucode 无 Math 对象：对数曲线查表插值（每翻倍 +0.188，等价 log(d/50)/log(40)），半衰期手写 */
function lat_cost(d) {
 if (d <= 50) return 0;
 const pts = [ [50,0],[100,0.188],[200,0.376],[400,0.564],[800,0.752],[1600,0.94],[2000,1] ];
 for (let i = 1; i < length(pts); i++) {
  if (d <= pts[i][0]) {
   const x0 = pts[i-1][0], y0 = pts[i-1][1], x1 = pts[i][0], y1 = pts[i][1];
   return clamp(y0 + (y1 - y0) * (d - x0) / (x1 - x0), 0, 1);
  }
 }
 return 1;
}
function half_decay(dt, half) { /* 0.5^(dt/half) */
 if (dt <= 0) return 1;
 let x = dt / half;
 if (x >= 20) return 0;
 const whole = int(x), frac = x - whole;
 const tab = [1,0.917,0.841,0.771,0.707,0.648,0.595,0.545,0.5];
 const idx = frac * 8, i0 = int(idx), i1 = i0 < 8 ? i0 + 1 : 8;
 let v = tab[i0] + (tab[i1] - tab[i0]) * (idx - i0);
 for (let i = 0; i < whole; i++) v *= 0.5;
 return v;
}
function cost_of(n) {
 if (!n || !n.delay) return 1;
 const tot = (n.okw || 0) + (n.failw || 0);
 const fr = tot >= 3 ? (n.failw || 0) / tot : 0;
 return clamp(0.3 * lat_cost(n.delay) + 0.3 * fr + 0.4 * clamp(n.degrade || 0, 0, 1), 0, 1);
}
function score_of(n) { return n && n.delay ? int(90 * (1 - cost_of(n)) + 0.5) : null; }
function upd(n, delay, now) {
 const dt = n.last ? now - n.last : 0;
 if (dt > 0) {
  /* 定时改30分钟一轮后，半衰期按轮次等比放长（成功/失败2小时、退化1小时），免得历史一轮就忘光 */
  const f = half_decay(dt, 7200), fd = half_decay(dt, 3600);
  n.okw = (n.okw || 0) * f; n.failw = (n.failw || 0) * f; n.degrade = (n.degrade || 0) * fd;
 }
 n.last = now;
 if (delay > 0) {
  n.okw = (n.okw || 0) + 1; n.consec = 0; n.delay = delay;
  n.ema = n.ema ? 0.7 * n.ema + 0.3 * delay : delay;
  if (n.base && delay > 1.5 * n.base) n.degrade = clamp((n.degrade || 0) + 0.2, 0, 1);
  n.base = n.base ? 0.95 * n.base + 0.05 * delay : delay;
 } else {
  n.failw = (n.failw || 0) + 1; n.consec = (n.consec || 0) + 1;
  const pw = [1, 2, 4, 8];
  n.degrade = clamp((n.degrade || 0) + 0.1 * pw[n.consec - 1 < 3 ? n.consec - 1 : 3], 0, 1);
  n.delay = 0;
 }
 n.cost = cost_of(n); n.score = score_of(n);
 const tot = (n.okw || 0) + (n.failw || 0);
 n.avail = tot > 0 ? int(100 * (n.okw || 0) / tot + 0.5) : null;
 return n;
}
function sq(s) { return "'" + replace('' + s, /'/g, "'\\''") + "'"; }
function ue(s) { let o = ''; s = '' + s; for (let i = 0; i < length(s); i++) { const c = substr(s, i, 1); o += match(c, /^[A-Za-z0-9._~-]$/) ? c : sprintf('%%%02X', ord(c)); } return o; }
function api_cfg() {
 let cfg = null;
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 const a = (cfg && cfg.experimental && cfg.experimental.clash_api) || {};
 if (!a.external_controller) return null;
 return { host: '' + a.external_controller, secret: '' + (a.secret || '') };
}
function curl_json(h, method, path, data) {
 let cmd = 'curl -s -m 4 --noproxy "*" -X ' + method;
 if (length(h.secret)) cmd += ' -H ' + sq('Authorization: Bearer ' + h.secret);
 if (data) cmd += ' -H ' + sq('Content-Type: application/json') + ' -d ' + sq(data);
 cmd += ' ' + sq('http://' + h.host + path) + ' 2>/dev/null';
 const fd = popen(cmd, 'r'); if (!fd) return null;
 const out = fd.read('all'); fd.close();
 try { return json(out || 'null'); } catch (e) { return null; }
}
function load_state() {
 let s = null;
 try { s = json(readfile(STATE) || '{}'); } catch (e) { }
 if (type(s) != 'object') s = {};
 s.nodes = type(s.nodes) == 'object' ? s.nodes : {};
 return s;
}
function config_items() {
 let cfg = null, items = {};
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 for (let o in (cfg && cfg.outbounds) || []) if (o && o.tag) items[o.tag] = o;
 for (let o in (cfg && cfg.endpoints) || []) if (o && o.tag) items[o.tag] = o;
 return items;
}
function ze_trim(s) { return replace('' + (s || ''), /^[ \t\r\n]+|[ \t\r\n]+$/g, ''); }
function ze_lower(s) { return lc(ze_trim(s)); }
function ze_is_domain(s) {
 s = ze_lower(s);
 return length(s) >= 4 && length(s) <= 253 && !!match(s, /^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$/);
}
function ze_valid_public_ip(ip) {
 ip = ze_trim(ip);
 if (index(ip, ':') >= 0) {
  const l = lc(ip);
  if (!match(l, /^[0-9a-f:]+$/) || (index(l, '::') < 0 && !match(l, /^([0-9a-f]{1,4}:){7}[0-9a-f]{1,4}$/))) return false;
  return !(l == '::1' || substr(l, 0, 5) == 'fe80:' || substr(l, 0, 2) == 'fc' || substr(l, 0, 2) == 'fd');
 }
 let m = match(ip, /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);
 if (!m) return false;
 const a = int(m[1]), b = int(m[2]);
 if (a < 1 || a > 223 || int(m[2]) > 255 || int(m[3]) > 255 || int(m[4]) > 255) return false;
 if (a == 10 || a == 127 || (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
     (a == 192 && b == 168) || (a == 198 && (b == 18 || b == 19)) || a == 0) return false;
 return true;
}
function ze_median(vals) {
 if (!length(vals)) return null;
 let v = slice(vals); sort(v, function(a, b) { return a - b; });
 const mid = int(length(v) / 2);
 return length(v) % 2 ? v[mid] : int((v[mid - 1] + v[mid]) / 2 + 0.5);
}
function ze_parse_trace(body, host) {
 /* 接入检测严格校验：必须是 Cloudflare trace 正文，h 与实际 Host 一致，
    且有 colo/tls/ip。只请求保留路径 /cdn-cgi/trace，不带 WS Upgrade、
    不带代理路径/自定义下载，Worker 业务不参与。 */
 let f = {};
 for (let line in split('' + (body || ''), '\n')) {
  const eq = index(line, '=');
  if (eq > 0) f[ze_trim(substr(line, 0, eq))] = ze_trim(substr(line, eq + 1));
 }
 return !!(f.fl && ze_lower(f.h || '') == ze_lower(host) && length(f.colo || '') >= 3 &&
  ze_valid_public_ip(f.ip || '') && index(lc(f.tls || ''), 'tls') == 0);
}
function ze_first_string(v) {
 if (type(v) == 'array') return length(v) ? '' + v[0] : '';
 return v == null ? '' : '' + v;
}
function ze_node_info(items, name) {
 /* 零边缘脚本模式只认优选域名节点：服务器是域名、带 TLS/SNI 或 WS 类
    传输。隧道类、链式 detour、纯 IP 节点不逐个探，标未测，不发代理请求。 */
 const it = items[name];
 if (!it) return null;
 const ty = '' + (it.type || '');
 const tunnel = { warp:1, masque:1, 'masque-client':1, wireguard:1, awg:1, amneziawg:1,
  'openvpn-client':1, 'openvpn-server':1, direct:1, block:1, reject:1, dns:1, selector:1,
  urltest:1, fallback:1, balancer:1, hysteria2:1, hysteria:1, tuic:1 };
 if (tunnel[ty]) return null;
 if (length(it.detour || '') && it.detour != 'direct-out') return null;
 const domain = ze_lower(it.server || '');
 if (!ze_is_domain(domain)) return null;
 const tls = type(it.tls) == 'object' ? it.tls : {};
 const tr = type(it.transport) == 'object' ? it.transport : {};
 const headers = type(tr.headers) == 'object' ? tr.headers : {};
 let host = ze_lower(ze_first_string(headers.Host || headers.host || tr.host || ''));
 let sni = ze_lower(tls.server_name || '');
 if (!length(sni)) sni = length(host) ? host : domain;
 if (!length(host)) host = sni;
 if (!ze_is_domain(sni) || !ze_is_domain(host)) return null;
 const has_tls = tls.enabled == true || length(tls.server_name || '') > 0;
 const tr_type = lc('' + (tr.type || ''));
 if (!has_tls && index([ 'ws', 'websocket', 'httpupgrade', 'grpc', 'h2', 'http' ], tr_type) < 0) return null;
 let port = int(it.server_port || 443);
 if (port < 1 || port > 65535) port = 443;
 return { domain: domain, sni: sni, host: host, port: port };
}
function ze_parse_nslookup(out, want6, set, list) {
 let seen_name = false;
 for (let line in split('' + (out || ''), '\n')) {
  const t = ze_trim(line);
  if (index(t, 'Name:') == 0) { seen_name = true; continue; }
  if (!seen_name) continue;
  let m = match(t, /^Address:[ \t]*([^ \t]+)/);
  if (!m) continue;
  const ip = ze_trim(m[1]);
  if ((index(ip, ':') >= 0) != !!want6) continue;
  if (ze_valid_public_ip(ip) && !set[ip]) { set[ip] = true; push(list, ip); }
 }
}
function ze_resolve_domain(domain) {
 /* 每个优选域名只解析一次 A/AAAA；多解析器合并去重，拿全 IPv4 24 +
    IPv6 24。DNS 查询本身不经 Worker。 */
 let set = {}, list = [];
 const jobs = [
  [ 'A', '1.1.1.1', false ], [ 'A', '223.5.5.5', false ],
  [ 'AAAA', '2606:4700:4700::1111', true ], [ 'AAAA', '2400:3200::1', true ]
 ];
 for (let j in jobs) {
  const cmd = 'nslookup -type=' + j[0] + ' ' + sq(domain) + ' ' + sq(j[1]) + ' 2>/dev/null';
  const fd = popen(cmd, 'r');
  if (!fd) continue;
  const out = fd.read('all'); fd.close();
  ze_parse_nslookup(out, j[2], set, list);
  if (length(list) >= 64) break;
 }
 return slice(list, 0, 64);
}
function ze_resolve_arg(host, port, ip) {
 const addr = index(ip, ':') >= 0 ? '[' + ip + ']' : ip;
 return ' --resolve ' + sq(host + ':' + port + ':' + addr);
}
function ze_probe_public(sources) {
 /* 48 个源 IP 去重后每个只测一次公共 generate_204：连接固定到源 IP，
    但 SNI/Host 永远是公共 cp.cloudflare.com，绝不用 lee 的优选域名作
    Host，因此不进入他的 WebSocket/代理/Worker。 */
 let lines = [ '#!/bin/sh', 'umask 077' ], idx = 0;
 for (let ip in sources) {
  push(lines, 'curl -q -s --noproxy "*" --http1.1 --proto ' + sq('=https') +
   ' --connect-timeout 2 --max-time 4' + ze_resolve_arg(PUBLIC_PROBE_HOST, 443, ip) +
   ' -o /dev/null -w ' + sq('%{http_code} %{time_total}') + ' ' +
   sq('https://' + PUBLIC_PROBE_HOST + '/generate_204') +
   ' > /tmp/hp-ze-pub-' + idx + '.txt 2>/dev/null &');
  idx++;
  if (idx % CONC == 0) push(lines, 'wait');
 }
 push(lines, 'wait');
 writefile('/tmp/hp-ze-batch.sh', join('\n', lines) + '\n');
 system('sh /tmp/hp-ze-batch.sh', 30000);
 unlink('/tmp/hp-ze-batch.sh');
 let delays = {}; idx = 0;
 for (let ip in sources) {
  const out = ze_trim(readfile('/tmp/hp-ze-pub-' + idx + '.txt') || '');
  unlink('/tmp/hp-ze-pub-' + idx + '.txt'); idx++;
  let m = match(out, /^204[ \t]+([0-9.]+)$/);
  delays[ip] = m ? (int((+m[1]) * 1000 + 0.5) < 1 ? 1 : int((+m[1]) * 1000 + 0.5)) : 0;
 }
 return delays;
}
function ze_probe_traces(traces) {
 /* 每个域名/SNI/Host 组合只做一次实际 SNI TLS + /cdn-cgi/trace 严格
    校验，连接固定到该域名解析出的一个源 IP。证书按实际 SNI 校验，
    Host 用实际主机名；不发 WS Upgrade、不走代理业务路径。 */
 let lines = [ '#!/bin/sh', 'umask 077' ], idx = 0;
 for (let t in traces) {
  const url = 'https://' + t.sni + (t.port == 443 ? '' : ':' + t.port) + '/cdn-cgi/trace';
  push(lines, 'curl -q -s --noproxy "*" --http1.1 --proto ' + sq('=https') +
   ' --connect-timeout 2 --max-time 4' + ze_resolve_arg(t.sni, t.port, t.ip) +
   ' -H ' + sq('Host: ' + t.host) + ' -o /tmp/hp-ze-trace-' + idx + '.body' +
   ' -w ' + sq('%{http_code}') + ' ' + sq(url) +
   ' > /tmp/hp-ze-trace-' + idx + '.txt 2>/dev/null &');
  idx++;
  if (idx % CONC == 0) push(lines, 'wait');
 }
 push(lines, 'wait');
 writefile('/tmp/hp-ze-batch.sh', join('\n', lines) + '\n');
 system('sh /tmp/hp-ze-batch.sh', 30000);
 unlink('/tmp/hp-ze-batch.sh');
 let ok = {}; idx = 0;
 for (let t in traces) {
  const code = ze_trim(readfile('/tmp/hp-ze-trace-' + idx + '.txt') || '');
  const body = readfile('/tmp/hp-ze-trace-' + idx + '.body') || '';
  unlink('/tmp/hp-ze-trace-' + idx + '.txt');
  unlink('/tmp/hp-ze-trace-' + idx + '.body'); idx++;
  ok[t.key] = code == '200' && ze_parse_trace(body, t.host);
 }
 return ok;
}
function zero_edge_probe(items, names) {
 let infos = {}, domains = {}, domain_names = [];
 for (let name in names) {
  const info = ze_node_info(items, name);
  infos[name] = info;
  if (!info) continue;
  if (!domains[info.domain]) {
   domains[info.domain] = { domain: info.domain, ips: [], traces: {} };
   push(domain_names, info.domain);
  }
  const tkey = info.domain + '|' + info.sni + '|' + info.host + '|' + info.port;
  domains[info.domain].traces[tkey] = { key: tkey, domain: info.domain,
   sni: info.sni, host: info.host, port: info.port, ip: null };
 }
 sort(domain_names);
 let source_set = {}, sources = [];
 for (let d in domain_names) {
  const ips = ze_resolve_domain(d);
  domains[d].ips = ips;
  for (let ip in ips) if (!source_set[ip]) { source_set[ip] = true; push(sources, ip); }
 }
 sort(sources);
 const pub = length(sources) ? ze_probe_public(sources) : {};
 let traces = [], domain_delay = {}, domain_stats = [];
 for (let d in domain_names) {
  let good = [], best_ip = null, best_ms = null;
  for (let ip in domains[d].ips) {
   const ms = pub[ip] || 0;
   if (ms > 0) {
    push(good, ms);
    if (best_ms == null || ms < best_ms) { best_ms = ms; best_ip = ip; }
   }
  }
  let delay = ze_median(good);
  if (delay != null && length(domains[d].ips) && length(good) * 2 < length(domains[d].ips))
   delay = int(delay * (2 - length(good) / length(domains[d].ips)) + 0.5);
  domain_delay[d] = delay;
  push(domain_stats, { domain: d, sources: length(domains[d].ips),
   public_ok: length(good), delay: delay, best_source: best_ip });
  for (let k in keys(domains[d].traces)) {
   const t = domains[d].traces[k];
   t.ip = best_ip || (length(domains[d].ips) ? domains[d].ips[0] : null);
   if (t.ip) push(traces, t);
  }
 }
 const trace_ok = length(traces) ? ze_probe_traces(traces) : {};
 let delays = {}, mapped = 0, skipped = 0;
 for (let name in names) {
  const info = infos[name];
  if (!info) { delays[name] = -1; skipped++; continue; }
  mapped++;
  const tkey = info.domain + '|' + info.sni + '|' + info.host + '|' + info.port;
  delays[name] = (trace_ok[tkey] && domain_delay[info.domain] != null) ?
   domain_delay[info.domain] : 0;
 }
 return { delays: delays, stats: {
  domains: length(domain_names), domain_names: domain_names,
  sources: length(sources), public_probes: length(sources),
  trace_probes: length(traces), total_probes: length(sources) + length(traces),
  quota_requests: 0, public_host: PUBLIC_PROBE_HOST,
  mapped_nodes: mapped, skipped_nodes: skipped, domain_stats: domain_stats
 } };
}
function core_probe(h, proxies, names) {
 /* 零边缘脚本不覆盖的节点（纯 IP、Hysteria2/TUIC 等 UDP、WireGuard 和
    其他非域名/TLS 传输节点）改由核心 Clash API 逐节点测延迟：请求直达
    节点服务器，不经过优选域名 Worker，同样不扣额度。 */
 let lines = [ '#!/bin/sh', 'umask 077' ], todo = [], res = {}, idx = 0;
 for (let name in names) {
  const p = proxies[name];
  if (!p || !p.type) { res[name] = null; continue; }
  push(todo, name);
 }
 for (let name in todo) {
  let cmd = 'curl -s -m 7 --noproxy ' + sq('*');
  if (length(h.secret)) cmd += ' -H ' + sq('Authorization: Bearer ' + h.secret);
  cmd += ' ' + sq('http://' + h.host + '/proxies/' + ue(name) +
   '/delay?url=' + ue(CORE_PROBE_URL) + '&timeout=' + CORE_PROBE_TIMEOUT) +
   ' > /tmp/hp-cp-' + idx + '.json 2>/dev/null &';
  push(lines, cmd); idx++;
  if (idx % CONC == 0) push(lines, 'wait');
 }
 if (idx % CONC != 0) push(lines, 'wait');
 if (length(todo)) {
  writefile('/tmp/hp-cp-batch.sh', join('\n', lines) + '\n');
  system('sh /tmp/hp-cp-batch.sh', 60000);
  unlink('/tmp/hp-cp-batch.sh');
 }
 let tested = 0, failed = 0, i = 0;
 for (let name in todo) {
  let j = null;
  try { j = json(ze_trim(readfile('/tmp/hp-cp-' + i + '.json') || '') || 'null'); } catch (e) { j = null; }
  unlink('/tmp/hp-cp-' + i + '.json'); i++;
  const d = (j && j.delay != null) ? int(j.delay) : 0;
  if (d > 0) { res[name] = d; tested++; } else { res[name] = 0; failed++; }
 }
 return { delays: res, tested: tested, failed: failed, total: length(todo) };
}
function shared_groups() {
 /* 生成器把共用测速的大组改成 selector 并登记在 hp-shared-probe-groups；
    这里读生成配置拿每组全部节点（额外节点不丢），从多到少排好 */
 let cfg = null;
 try { cfg = json(readfile(RUNCFG) || '{}'); } catch (e) { }
 let tags = {}, marker = null;
 for (let o in (cfg && cfg.outbounds) || []) { if (o && o.tag) { tags[o.tag] = o; if (o.tag == 'hp-shared-probe-groups') marker = o; } }
 if (!marker || type(marker.outbounds) != 'array') return [];
 let groups = [];
 for (let name in marker.outbounds) {
  const o = tags[name];
  if (!o || type(o.outbounds) != 'array') continue;
  let pool = [];
  for (let m in o.outbounds)
   if (m != 'direct-out' && m != 'block-out' && m != 'reject-out') push(pool, m);
  if (length(pool)) push(groups, { tag: name, pool: pool, n: length(pool) });
 }
 sort(groups, function(a, b) { return b.n - a.n; });
 let seen = {};
 for (let g in groups) {
  let nu = 0;
  for (let m in g.pool) if (!seen[m]) { seen[m] = true; nu++; }
  g.new_unique = nu;
 }
 return groups;
}
function run(mode) {
 const h = api_cfg();
 if (!h) { print('评分：核心 Clash API 未就绪，跳过\n'); return 1; }
 const px = curl_json(h, 'GET', '/proxies', null);
 const proxies = px && type(px.proxies) == 'object' ? px.proxies : null;
 if (!proxies) { print('评分：读不到节点列表，跳过\n'); return 1; }
 const group_types = { 'Selector': 1, 'URLTest': 1, 'Fallback': 1, 'LoadBalance': 1, 'Relay': 1 };
 const enabled0 = system('uci -q get homeproxy.config.hp_score_enabled 2>/dev/null | grep -qx 1') == 0;
 const shared = shared_groups();
 if (mode == 'shared' && !length(shared) && !enabled0) { print('共用测速：没有共用组且评分未开，跳过\n'); return 0; }
 let members = {}, score_members = [], main_members = {};
 for (let name in proxies) {
  const p = proxies[name];
  if (!p || !group_types[p.type] || type(p.all) != 'array') continue;
  if (name != 'hp-score-out' && name != 'main-out') continue;
  for (let m in p.all) {
   if (proxies[m] && !group_types[proxies[m].type]) main_members[m] = true;
   if (name == 'hp-score-out') push(score_members, m);
  }
 }
 /* 并集只测一遍：手动/评分开时含主组；定时共用轮只测共用组并集，
    主组不在并集里就不重复测它（它自己的 urltest 或评分另算） */
 if (mode != 'shared' || enabled0)
  for (let m in keys(main_members)) members[m] = true;
 for (let g in shared)
  for (let m in g.pool)
   if (proxies[m] && !group_types[proxies[m].type]) members[m] = true;
 let names = keys(members); sort(names);
 if (!length(names)) { print('评分：没有可测节点\n'); return 1; }
 const now = time(), st = load_state();
 for (let k in keys(st.nodes))
  if (!members[k] && (st.nodes[k].last || 0) < now - 3600) delete st.nodes[k];
 /* 连续分批测完全部主组：以前每轮只测 16 个靠 cron 轮转，自动切换关时 cron 不跑，
    就停在 16/108 不动。现在一次运行内一批接一批测完（108 个约 7 批），
    每批仍只并发 8 个，不压 AC42U。 */
 let probed = 0, batches = 0, skipped = 0, url = PROBE_LABEL;
 const items = config_items();
 st.ts = now; st.probed = 0; st.total = length(names); st.url = url; st.running = true;
 writefile(STATE + '.tmp', sprintf('%J', st));
 system('mv ' + sq(STATE + '.tmp') + ' ' + sq(STATE));
 /* 零边缘脚本全局模式：不逐节点测。先按优选域名/SNI 分组，域名解析出的
    IPv4/IPv6 源 IP 全局去重（lee 现状 9 域名、48 源），每个源只测一次
    公共 generate_204；每个域名/SNI 再做一次实际 SNI TLS + trace 校验。
    节点分数由所属域名源延迟中位数映射，WS/自建探针/自定义下载全禁用。 */
 const ze = zero_edge_probe(items, names);
 const cp_names = [];
 for (let name in names) if (ze.delays[name] < 0) push(cp_names, name);
 const cp = length(cp_names) ? core_probe(h, proxies, cp_names) : { delays: {}, tested: 0, failed: 0, total: 0 };
 const bnow = time();
 for (let name in names) {
  let d = ze.delays[name];
  if (d < 0) d = (cp.delays[name] != null) ? cp.delays[name] : -1;
  if (d < 0) {
   skipped++;
   if (!st.nodes[name]) st.nodes[name] = { delay: 0, score: null };
   st.nodes[name].unmeasured = '核心未提供该节点测速接口，暂未测（零边缘脚本不逐节点发代理请求，不扣额度）';
  } else {
   let prev = st.nodes[name];
   if (prev && prev.unmeasured) prev = null; /* 之前未测节点的旧失败记录清零，按本轮实测重新评分 */
   st.nodes[name] = upd(prev || {}, d, bnow);
   delete st.nodes[name].unmeasured;
  }
 }
 probed = length(names);
 batches = int((ze.stats.total_probes + CONC - 1) / CONC) + int((cp.total + CONC - 1) / CONC);
 st.zero_edge = ze.stats;
 st.core_probe = { nodes: cp.total, tested: cp.tested, failed: cp.failed, url: CORE_PROBE_URL };
 url = sprintf('零边缘脚本：%d个优选域名、%d个源IP generate_204 + %d次SNI TLS/trace；纯IP/Hysteria2/WireGuard等%d个节点核心API测速（成功%d/失败%d），扣额度0',
  ze.stats.domains, ze.stats.sources, ze.stats.trace_probes, cp.total, cp.tested, cp.failed);
 st.cursor = 0; st.running = false;
 const now2 = time();
 let ranking = [];
 for (let name in keys(st.nodes)) {
  const n = st.nodes[name];
  if (main_members[name] && (n.last || 0) > now2 - 7200) push(ranking, { name: name, score: n.score, delay: n.delay || null, avail: n.avail, degrade: int((n.degrade || 0) * 100 + 0.5), cost: n.cost });
 }
 sort(ranking, function(a, b) { const d = (a.cost ?? 1) - (b.cost ?? 1); return d != 0 ? d : (a.name < b.name ? -1 : 1); });
 st.ranking = slice(ranking, 0, 20);
 st.ts = now2; st.probed = probed; st.total = length(names); st.url = url; st.batches = batches; st.skipped = skipped; st.probe_mode = 'zero-edge-public-generate204-trace+core-delay'; st.quota_requests = 0;
 const grp = proxies['hp-score-out'];
 const main_grp = proxies['main-out'];
 st.group_ready = !!grp;
 /* 当前/最优兜底：评分组还没生成（没保存应用）时也不能全是 —，
    当前先显示主组正在用的节点，最优先显示排行第一。 */
 st.current = (grp && grp.now) ? grp.now : ((main_grp && main_grp.now) ? main_grp.now : null);
 let best = null;
 for (let r in ranking) if (index(score_members, r.name) >= 0 && r.score != null) { best = r; break; }
 if (!best) for (let r in ranking) if (r.score != null) { best = r; break; }
 st.best = best ? best.name : null;
 const enabled = system('uci -q get homeproxy.config.hp_score_enabled 2>/dev/null | grep -qx 1') == 0;
 const route_on = system('uci -q get homeproxy.config.hp_score_route 2>/dev/null | grep -qx 1') == 0;
 st.enabled = enabled; st.route = route_on;
 st.switched = null; st.switch_note = null;
 if (!grp)
  st.switch_note = '评分组还没生成：点一次「评分组接管」或保存并应用，核心重载后自动切换才生效。';
 else if (!enabled)
  st.switch_note = '自动切换关着：只出排行，不会自动换到最优节点。';
 else if (!route_on)
  st.switch_note = '评分组接管关着：自动切换只在后台换，主流量还走主节点自动测速。';
 if (enabled && best && grp) {
  if (best.name == grp.now) {
   st.switch_note = '当前已经是最优节点，不用换。';
  } else if (now2 - int(st.last_switch || 0) < 1800 && st.nodes[grp.now] && st.nodes[grp.now].delay) {
   /* 冷却跟定时一轮对齐改30分钟防来回跳；当前节点已测不通时不冷却，立刻换 */
   st.switch_note = '刚切换过不久，30 分钟冷却内先不换，防来回跳。';
  } else {
   const cur = st.nodes[grp.now];
   if (!cur || !cur.delay || best.cost < cost_of(cur) * 0.9) {
    curl_json(h, 'PUT', '/proxies/hp-score-out', sprintf('%J', { name: best.name }));
    /* 回读确认真换过去了才算数，不再发完请求就当成功 */
    const chk = curl_json(h, 'GET', '/proxies/hp-score-out', null);
    if (chk && chk.now == best.name) {
     st.last_switch = now2; st.current = best.name; st.switched = best.name;
     st.switch_note = '已自动切换到最优节点。';
     print('评分切换：' + grp.now + ' → ' + best.name + '（' + best.score + ' 分）\n');
    } else {
     st.switch_note = '自动切换没成功：核心没接受切换（当前仍是 ' + ((chk && chk.now) || grp.now || '未知') + '），保存并应用后再测一轮。';
    }
   } else {
    st.switch_note = '最优只比当前好一点（不到 10%），先不换，防来回跳。';
   }
  }
 }
 /* 共用测速逐组选优：同一份并集结果，每组只在自己池里挑最优，
    好 10% 以上或当前已测不通才切，防来回跳 */
 st.shared = { groups: [], union: 0, switched: [] };
 {
  let seen_u = {};
  for (let g in shared) {
   for (let m in g.pool) if (members[m]) seen_u[m] = true;
   let gbest = null;
   for (let m in g.pool) {
    const n = st.nodes[m];
    if (n && n.delay && n.score != null && (!gbest || cost_of(n) < cost_of(st.nodes[gbest]))) gbest = m;
   }
   const gcur = proxies[g.tag] ? proxies[g.tag].now : null;
   let gnote = null;
   if (!gbest) gnote = '本轮池里没有测通的节点，保持当前';
   else if (gbest == gcur) gnote = '当前已是本组最优';
   else {
    const cn = gcur ? st.nodes[gcur] : null;
    if (!cn || !cn.delay || cost_of(st.nodes[gbest]) < cost_of(cn) * 0.9) {
     curl_json(h, 'PUT', '/proxies/' + ue(g.tag), sprintf('%J', { name: gbest }));
     const chk = curl_json(h, 'GET', '/proxies/' + ue(g.tag), null);
     if (chk && chk.now == gbest) { gnote = '已切到本组最优 ' + gbest; push(st.shared.switched, g.tag); }
     else gnote = '切换没成功，保持当前';
    } else gnote = '最优只好一点（不到10%），先不换';
   }
   push(st.shared.groups, { tag: g.tag, n: g.n, new_unique: g.new_unique, current: gcur, best: gbest, note: gnote });
  }
  st.shared.union = length(keys(seen_u));
 }
 writefile(STATE + '.tmp', sprintf('%J', st));
 system('mv ' + sq(STATE + '.tmp') + ' ' + sq(STATE));
 print('评分完成：本轮测 ' + probed + '/' + length(names) + '（' + batches + ' 批），最优 ' + (st.best || '无') + '\n');
 return 0;
}
function selftest() {
 if (type(popen) != 'function' || type(readfile) != 'function' || type(writefile) != 'function' || type(unlink) != 'function') { print('selftest fail fs imports\\n'); return 1; }
 let n = {}, now = 100000;
 for (let i = 0; i < 5; i++) n = upd(n, 100, now + i * 1800);
 if (!(n.score >= 80)) { print('selftest fail good score ' + n.score + '\n'); return 1; }
 let bad = upd({}, 0, now); bad = upd(bad, 0, now + 1800); bad = upd(bad, 0, now + 3600);
 if (!(bad.degrade > 0.5 && bad.score == null)) { print('selftest fail degrade\n'); return 1; }
 if (!(lat_cost(150) < lat_cost(500) && lat_cost(500) < lat_cost(2000))) { print('selftest fail lat\n'); return 1; }
 if (ze_median([300, 100, 200]) != 200 || ze_median([100, 300]) != 200) { print('selftest fail median\n'); return 1; }
 if (!ze_parse_trace('fl=1\nh=example.com\nip=1.2.3.4\ncolo=SIN\ntls=TLSv1.3\n', 'example.com')) { print('selftest fail trace\n'); return 1; }
 if (ze_parse_trace('fl=1\nh=other.example\nip=1.2.3.4\ncolo=SIN\ntls=TLSv1.3\n', 'example.com')) { print('selftest fail trace host\n'); return 1; }
 if (!ze_valid_public_ip('104.16.1.1') || ze_valid_public_ip('198.18.0.1') || ze_valid_public_ip('192.168.1.1')) { print('selftest fail ip\n'); return 1; }
 print('selftest ok score=' + n.score + ' zero-edge\n');
 return 0;
}
const cmd = ARGV[0] || 'run';
if (cmd == 'run') exit(run('run'));
else if (cmd == 'shared') exit(run('shared'));
else if (cmd == 'selftest') exit(selftest());
else exit(2);
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_blackhole.sh <<'__HP_EOF__'
#!/bin/sh
# HP_FAILCLOSED: generate /etc/nftables.d/hp-blackhole.nft.
# While HomeProxy is stopped, only domestic/private forwarded traffic is allowed.
# The file is removed automatically when HomeProxy starts again.
# HP_BLACKHOLE_FW4_V2: fw4 includes /etc/nftables.d/*.nft inside "table inet fw4 { }".
# This file must contain only table members, never a nested "table" declaration.
ROOT="${HP_BLACKHOLE_ROOT:-}"
D="${ROOT}/etc/nftables.d"
F="$D/hp-blackhole.nft"
R="${ROOT}/etc/homeproxy/resources"
TMP="$F.tmp.$$"
CHECK="$D/.hp-blackhole-check.$$"
cleanup() { rm -f "$TMP" "$CHECK"; }
trap cleanup EXIT HUP INT TERM

mkdir -p "$D" || { echo "hp-blackhole: cannot create $D" >&2; exit 1; }
command -v nft >/dev/null 2>&1 || { echo "hp-blackhole: nft is required for safe validation" >&2; exit 1; }

L4=""
L6=""
for f in "$R"/*.txt; do
  [ -f "$f" ] || continue
  case "$(basename "$f" | tr 'A-Z' 'a-z')" in
    *china*|*chnroute*|*cn_ip*|*china_ip*|*_cn_*|*cn-*) ;;
    *) continue ;;
  esac
  # These lexical filters reject wrong families and over-broad prefixes.
  # nft -c below performs the authoritative address/parser validation.
  L4="$L4 $(awk -F/ '$0 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/ && $2+0>=8 && $2+0<=32' "$f" 2>/dev/null | tr '\n' ' ')"
  L6="$L6 $(awk -F/ '$0 ~ /^[0-9a-fA-F:]+\/[0-9]+$/ && $0 ~ /:/ && $2+0>=16 && $2+0<=128' "$f" 2>/dev/null | tr '\n' ' ')"
done
normalize_cidrs() {
  # Filter empty tokens before sorting/joining. Command-substitution inputs may
  # contain leading/trailing spaces; preserving them creates invalid nft
  # "elements = { , ... , }" lists.
  printf '%s\n' "$1" | tr ' ' '\n' | awk 'NF { print }' | sort -u | awk '
    NF { printf "%s%s", sep, $0; sep = " " }
    END { printf "\n" }
  '
}
L4=$(normalize_cidrs "$L4")
L6=$(normalize_cidrs "$L6")
N4=$(printf '%s\n' "$L4" | awk '{ n += NF } END { print n+0 }')
N6=$(printf '%s\n' "$L6" | awk '{ n += NF } END { print n+0 }')

write_candidate() {
  {
    echo "# HP_FAILCLOSED blackhole (cn4=$N4 cn6=$N6); removed automatically when HomeProxy starts"
    [ "$N4" -gt 0 ] && echo "set hp_blackhole_cn4 { type ipv4_addr; flags interval; auto-merge; elements = { $(echo "$L4" | sed 's/ /, /g') } }"
    [ "$N6" -gt 0 ] && echo "set hp_blackhole_cn6 { type ipv6_addr; flags interval; auto-merge; elements = { $(echo "$L6" | sed 's/ /, /g') } }"
    echo "chain hp_blackhole_fwd {"
    echo "  type filter hook forward priority -10; policy accept;"
    echo "  ct direction reply accept"
    echo "  ip daddr { 127.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4 } accept"
    [ "$N4" -gt 0 ] && echo "  ip daddr @hp_blackhole_cn4 accept"
    echo "  ip6 daddr { ::1/128, fe80::/10, fc00::/7, ff00::/8 } accept"
    [ "$N6" -gt 0 ] && echo "  ip6 daddr @hp_blackhole_cn6 accept"
    echo "  drop"
    echo "}"
  } > "$TMP"
}

validate_candidate() {
  {
    printf 'table inet hp_blackhole_check {\n'
    cat "$TMP"
    printf '}\n'
  } > "$CHECK" || return 1
  nft -c -f "$CHECK" >/dev/null 2>&1
}

write_candidate || { echo "hp-blackhole: cannot write temporary candidate" >&2; exit 1; }
if ! validate_candidate; then
  # If any resource line is malformed (for example 999.1.1.1/8 or an invalid
  # IPv6 literal), discard the entire CN allowlist and keep a conservative
  # private/reply-only blackhole. Do not write syntactically invalid nft code.
  echo "hp-blackhole: nft rejected a CN CIDR; retrying with an empty CN allowlist (fail-closed)" >&2
  L4=""; L6=""; N4=0; N6=0
  write_candidate && validate_candidate || {
    echo "hp-blackhole: even the conservative candidate failed nft validation; existing file is unchanged" >&2
    exit 1
  }
fi

mv -f "$TMP" "$F" || { echo "hp-blackhole: cannot atomically replace $F" >&2; exit 1; }
echo "hp-blackhole: $F written (cn4=$N4 cn6=$N6)"
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_chain_sub.uc <<'__HP_EOF__'
#!/usr/bin/ucode -S
/* HP_CHAIN_SUB_V1: 路由器本地生成「CF 前置 → VPNGate OpenVPN 落地」双跳订阅（替代 fusion worker）
 * 用法: ucode -S hp_chain_sub.uc '<查询串>' <输出文件>
 * 查询串（订阅地址 http://127.0.0.1/hp-chain?... 的 ? 后面）与 UCI homeproxy.hp_chain 同名选项，查询串优先:
 *   list=clean,speed  直接按 boat 网页的排行取前 n 名：clean=纯净度榜 speed=速度榜 ping=延迟榜 score=综合评分榜
 *                     stable=稳定榜（运行时长 45% + 纯净度 35% + 速度 20% 综合打分，运行不足 minup 天的不要，
 *                     同一网段 /24 最多 per24 台——VPNGate 家用电脑节点运行时长多半不到 1 天，纯净 100 的也常常几小时就下线）
 *                     （逗号分隔，默认 clean,speed 两份；两榜重复的节点只建一次，名字里同时标两个名次）
 *                     uptime=在线时长榜（这次连续运行最久的在前）
 *                     list=smart 改用 fusion worker 的分档筛选（拥堵/在线时长/延迟门槛）
 *   maxrisk=30  最高风险值（boat 的 quality.risk，= 100 - 纯净度；30 ≈ 只要纯净 70 以上），对所有榜单生效
 *   面板「节点设置 → 订阅 → 本地双跳订阅：榜单 / 国家 / 每份几名 / 最高风险 / 只要纯净住宅」= list / cc / n / maxrisk / clean 的默认值
 *   （HP_CHAIN_LIST_UI；订阅地址只写 http://127.0.0.1/hp-chain 时全部按面板来；写错的 ?、没值的 list 会被忽略）
 *   cc=JP,KR   国家（空=全部）     n=6       每份榜单取几名(1-30)
 *   clean=1    只要纯净住宅（榜单模式默认 0 不过滤，smart 默认 1）  minspeed=1  最低速度 Mbps（仅 smart）
 *   sort=clean|speed|ping|score（仅 smart）  fn=8      每个前置订阅最多取几个节点
 *   minup=2    稳定榜：最短运行天数（0-60，默认 2）  per24=2  稳定榜：同一 /24 网段最多几台（1-10，默认 2）
 *   minclean=50 稳定榜：最低纯净度（0-100，默认 50；0 = 不限，会选上 219.100.37.x 这类官方节点：极稳但纯净 40、被标记为代理）
 *   stable=off|add|only  稳定榜开关：add=在原有榜单前面加一份稳定榜，only=只用稳定榜（smart 模式不受影响）
 *   前置排除 / 前置更新方式（面板「节点设置 → 订阅」，UCI homeproxy.subscription.hp_chain_front_exclude / hp_chain_front_mode）：
 *     front_exclude=CFAPEX1.3,NZN  名字或地址含这些关键字的前置订阅直接跳过（不下载）
 *     front_mode=auto   手动 / 定时更新重新下载前置，自动补充时按「自动补充：前置用缓存」
 *     front_mode=cache  一直用缓存的前置（优选域名已由 DNS 优选维护，前置不用更新），只拉 boat 列表；没有缓存才下载
 *   OpenVPN 自动补充触发的更新（hp_guard.sh 把订阅哈希写进 /var/run/homeproxy/hp-chain-refill.list）：
 *   前置沿用 /etc/homeproxy/hp-chain/ 里的缓存、不请求前置订阅，只重新拉 VPNGate 列表（面板：路由设置 → 自动补充时前置用缓存）
 *   面板「节点 → 订阅」里的「本地双跳订阅：稳定节点优先」等选项存在 UCI homeproxy.subscription.hp_chain_*，
 *   优先级：订阅地址查询串 > homeproxy.hp_chain.<同名> > 面板选项 > 默认值
 *   front=<URL>（可重复，URL 需编码；也可 名称|URL）
 *   vg=<VPNGate 列表 worker 地址>    fetch=auto|proxy|direct
 */
import * as fs from 'fs';

let uci = null;
try { uci = require('uci').cursor(); } catch (e) { uci = null; }

const OUT = ARGV[1] || '/var/run/homeproxy/hp-chain.json';
const CACHE_DIR = getenv('HPC_CACHE') || '/etc/homeproxy/hp-chain';
const TMP_DIR = getenv('HPC_TMP') || '/var/run/homeproxy/hp-chain.d';
const UA_BROWSER = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';
const UA_SINGBOX = 'sing-box/1.12.0 (HomeProxy)';
const DEF_VG = 'https://boat.gigi-3e5.workers.dev';
const VG_CSV = 'https://www.vpngate.net/api/iphone/';
const GROUP_CF = 'CF_PRE', GROUP_VG = 'VG_AUTO';
const MAIL_PORTS = { '25': 1, '465': 1, '587': 1, '995': 1 };
const FRONT_TYPES = { vless: 1, vmess: 1, trojan: 1, shadowsocks: 1, hysteria2: 1, hysteria: 1, tuic: 1, anytls: 1 };
const COUNTRY_CN = {
	JP: '日本', US: '美国', KR: '韩国', TW: '台湾', HK: '香港', SG: '新加坡', GB: '英国', DE: '德国', FR: '法国',
	CA: '加拿大', AU: '澳大利亚', NL: '荷兰', RU: '俄罗斯', IN: '印度', BR: '巴西', VN: '越南', TH: '泰国',
	ID: '印度尼西亚', MY: '马来西亚', PH: '菲律宾', TR: '土耳其', IT: '意大利', ES: '西班牙', SE: '瑞典',
	CH: '瑞士', PL: '波兰', UA: '乌克兰', RO: '罗马尼亚', AR: '阿根廷', MX: '墨西哥', CL: '智利', ZA: '南非',
	KH: '柬埔寨', LA: '老挝', MN: '蒙古', KZ: '哈萨克斯坦', IR: '伊朗', IL: '以色列', AE: '阿联酋', EG: '埃及'
};

function log(msg) {
	warn('[hp-chain] ' + msg + '\n');
}

function unesc(s) {
	s = replace(s || '', /\+/g, ' ');
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

/* ---------- 参数 ---------- */
let Q = {}, QFRONT = [];
for (let kv in split(replace(ARGV[0] || '', /\?/g, '&'), '&')) {
	if (!length(kv)) continue;
	const j = index(kv, '=');
	const k = lc(trim(unesc(j < 0 ? kv : substr(kv, 0, j))));
	if (!length(k)) continue;
	const v = trim(unesc(j < 0 ? '' : substr(kv, j + 1)));
	if (k === 'front' || k === 'f') { if (length(v)) push(QFRONT, v); }
	else Q[k] = v;
}
function opt(k, def) {
	if (length(Q[k])) return Q[k];
	if (uci) {
		const v = uci.get('homeproxy', 'hp_chain', k);
		if (type(v) === 'string' && length(v)) return v;
	}
	return def;
}
/* 面板选项（homeproxy.subscription.hp_chain_<k>）作为默认值 */
function popt(k, def) {
	if (uci) {
		const v = uci.get('homeproxy', 'subscription', 'hp_chain_' + k);
		if (type(v) === 'string' && length(v)) def = v;
	}
	return opt(k, def);
}
function clamp_int(v, lo, hi, def) {
	const n = int(v);
	if (type(n) !== 'int' || (n === 0 && trim('' + v) !== '0')) return def;
	return n < lo ? lo : (n > hi ? hi : n);
}

const CC_LIST = (() => {
	let out = [], seen = {};
	for (let c in split(uc(popt('cc', '')), /[ ,;|\/，、]+/))
		if (match(c, /^[A-Z][A-Z]$/) && !seen[c]) { seen[c] = 1; push(out, c); }
	return slice(out, 0, 12);
})();
const N = clamp_int(popt('n', '6'), 1, 30, 6);
const RANK_KEYS = { clean: '纯净', speed: '速度', ping: '延迟', score: '评分', stable: '稳定', uptime: '在线' };
const RANK_ALIAS = { online: 'uptime', up: 'uptime', '在线': 'uptime', '纯净': 'clean', '速度': 'speed', '延迟': 'ping', '评分': 'score', '稳定': 'stable' };
const MAX_RISK = (() => {
	const v = trim('' + popt('maxrisk', ''));
	return length(v) ? clamp_int(v, 0, 100, -1) : -1;
})();
const MIN_UP_DAYS = clamp_int(popt('minup', '2'), 0, 60, 2);
const PER24 = clamp_int(popt('per24', '2'), 1, 10, 2);
const MIN_CLEAN = clamp_int(popt('minclean', '50'), 0, 100, 50);
const STABLE_MODE = (() => {
	const v = lc(popt('stable', 'off'));
	return (v in [ 'add', '1', 'on', 'yes', 'true' ]) ? 'add' : ((v === 'only') ? 'only' : 'off');
})();
const LISTS = (() => {
	let out = [], seen = {};
	const parse = (str) => {
		for (let k in split(lc(str || ''), /[ ,;|\/+，、]+/)) {
			k = RANK_ALIAS[k] || k;
			if ((RANK_KEYS[k] || k === 'smart') && !seen[k]) { seen[k] = 1; push(out, k); }
		}
	};
	parse(popt('list', 'clean,speed'));
	/* 订阅地址把榜单写成了 sort=score,clean（sort 本来只给 smart 用）：没给出有效 list 时按 sort 当榜单 */
	if (!length(Q.list) && length(Q.sort) && !(out[0] === 'smart')) {
		const keep = out; out = []; seen = {};
		parse(Q.sort);
		if (!length(out)) out = keep;
	}
	if (!length(out)) out = [ 'clean', 'speed' ];
	/* 面板「稳定节点优先」：only = 只用稳定榜；add = 稳定榜放最前，再接原来的榜单（smart 模式不改） */
	if (out[0] !== 'smart') {
		if (STABLE_MODE === 'only') out = [ 'stable' ];
		else if (STABLE_MODE === 'add') out = [ 'stable', ...filter(out, (k) => k !== 'stable') ];
	}
	return out;
})();
const SMART = (LISTS[0] === 'smart');
const CLEAN = !(popt('clean', SMART ? '1' : '0') in [ '0', 'false', 'no', 'off' ]);
const MIN_SPEED = clamp_int(opt('minspeed', '1'), 0, 1000, 1);
const SORT = (opt('sort', 'clean') in [ 'clean', 'speed', 'ping', 'score' ]) ? opt('sort', 'clean') : 'clean';
const FRONT_N = clamp_int(opt('fn', '8'), 1, 16, 8);
/* 前置总数上限：不管填多少个前置订阅，最终只放这么多个前置节点（轮流从各订阅取），内存不会随订阅数增长 */
const FRONT_TOTAL = clamp_int(opt('ft', '16'), 1, 16, 16);
const MAX_SOURCES = 20;
const FETCH = (opt('fetch', 'auto') in [ 'auto', 'proxy', 'direct' ]) ? opt('fetch', 'auto') : 'auto';
const VG_BASE = replace(opt('vg', DEF_VG), /\/+$/, '');
const MIXED = uci ? (uci.get('homeproxy', 'infra', 'mixed_port') || '5330') : '5330';

let FRONT_SRC = length(QFRONT) ? QFRONT : [];
if (!length(FRONT_SRC) && uci) {
	const l = uci.get('homeproxy', 'hp_chain', 'front');
	if (type(l) === 'array') FRONT_SRC = l;
	else if (type(l) === 'string' && length(l)) FRONT_SRC = [ l ];
}

/* ---------- 下载：先走本机代理（HomeProxy 混合端口），再直连 ---------- */
function sq(s) {
	return "'" + replace('' + s, /'/g, "'\\''") + "'";
}
const HAS_CURL = system('command -v curl >/dev/null 2>&1') === 0;
let FETCH_NET_FAIL = false;
function fetch_to(url, ua, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsSL --compressed --connect-timeout 8 --max-time ${maxt} -A ${sq(ua)} -o ${sq(out)}`;
		if (px) push(tries, [ 'proxy', `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --user-agent ${sq(ua)} --timeout=${maxt} --tries=1`;
		if (px) push(tries, [ 'proxy', `http_proxy=${sq('http://127.0.0.1:' + MIXED)} https_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	}
	/* HP_CHAIN_FRONT_FMT：记下这次是不是连服务器都没连上（curl 6/7/28/35/52/56），连不上就不必再换格式/UA 重试 */
	FETCH_NET_FAIL = true;
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t[1] + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) { FETCH_NET_FAIL = false; return t[0]; }
		if (!HAS_CURL || !(rc in [ 6, 7, 28, 35, 52, 56 ])) FETCH_NET_FAIL = false;
	}
	fs.unlink(out);
	return null;
}
/* HP_CHAIN_IPQ：POST（ip-api 批量查询用） */
function post_to(url, body_file, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsS --connect-timeout 8 --max-time ${maxt} -H 'Content-Type: application/json' --data-binary @${sq(body_file)} -o ${sq(out)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}`);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --timeout=${maxt} --post-file=${sq(body_file)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `http_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}`);
	}
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) return true;
	}
	fs.unlink(out);
	return false;
}

function readjson(path) {
	const s = fs.readfile(path);
	if (!s) return null;
	let j = null;
	try { j = json(s); } catch (e) { j = null; }
	return j;
}

function save_cache(name, obj) {
	const path = CACHE_DIR + '/' + name;
	const s = sprintf('%J', obj);
	if (fs.readfile(path) === s) return;
	fs.writefile(path + '.tmp', s);
	fs.rename(path + '.tmp', path);
}

/* ---------- 前置（CFPilot / CFNext 等 sing-box JSON 订阅） ---------- */
const INFO_RE = /📊|已用|剩余|流量|到期|过期|套餐|官网|重置|expire|traffic/i;

/* HP_CHAIN_FRONT_FMT：前置订阅给的是 Clash / Mihomo YAML 时也能用（解析器与订阅导入共用同一份） */
function urlencode(v) {
	v = '' + v;
	let o = '';
	for (let i = 0; i < length(v); i++) {
		const c = ord(v, i);
		if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 95 || c == 126) o += chr(c);
		else o += sprintf('%%%02X', c);
	}
	return o;
}
/* HP CLASH YAML parser (hp-chain copy) */
/* HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（如 CFNext 家宽 /woo/sub/clash）→ HomeProxy 节点。
 * 只解析 proxies / proxy-groups 两段（外加带 & 锚点的段落）；
 * vless/vmess/trojan/ss/hysteria2/tuic 转成分享链接走原来的解析器（skip-cert-verify 另外补上），
 * masque 转 masque:// 链接（key/peer/addr/addr6/sni/mtu）走 MASQUE 链接解析（HP_CLASH_YAML_MASQUE_V1）；
 * openvpn / wireguard / socks5 / http 转成 hiddify-core 端点/出站 JSON；dialer-proxy 变成 detour（前置）。 */
function hp_cy_strip(s) {
	let q = '', n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) {
				if (q === "'" && substr(s, i + 1, 1) === "'") { i++; continue; }
				q = '';
			} else if (c === '\\' && q === '"') i++;
		} else if (c === '"' || c === "'") {
			if (i === 0 || match(substr(s, i - 1, 1), /[ \t:,\[{\-]/)) q = c;
		} else if (c === '#' && (i === 0 || match(substr(s, i - 1, 1), /[ \t]/)))
			return rtrim(substr(s, 0, i));
	}
	return rtrim(s);
}
function hp_cy_indent(s) {
	const m = match(s, /^ */);
	return length(m[0]);
}
function hp_cy_unq(s) {
	s = trim(s);
	if (substr(s, 0, 1) === '"' && substr(s, -1) === '"' && length(s) >= 2) {
		let v = null;
		try { v = json(s); } catch (e) { v = null; }
		return (type(v) === 'string') ? v : substr(s, 1, length(s) - 2);
	}
	if (substr(s, 0, 1) === "'" && substr(s, -1) === "'" && length(s) >= 2)
		return replace(substr(s, 1, length(s) - 2), "''", "'");
	return s;
}
/* 找 key 与 value 的分隔冒号（引号外，后面是空格或行尾）；没有返回 -1 */
function hp_cy_colon(s) {
	let q = '', n = length(s), depth = 0;
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) q = '';
			else if (c === '\\' && q === '"') i++;
		} else if ((c === '"' || c === "'") && i === 0) q = c;
		else if (c === '{' || c === '[') depth++;
		else if (c === '}' || c === ']') depth--;
		else if (c === ':' && depth <= 0 && (i + 1 === n || match(substr(s, i + 1, 1), /[ \t]/)))
			return i;
	}
	return -1;
}
function hp_cy_plain(s, anchors) {
	s = trim(s);
	if (s === '' || s === '~' || s === 'null' || s === 'Null' || s === 'NULL') return null;
	if (substr(s, 0, 1) === '*') return anchors[substr(s, 1)];
	if (s === 'true' || s === 'True' || s === 'TRUE') return true;
	if (s === 'false' || s === 'False' || s === 'FALSE') return false;
	if (match(s, /^-?[0-9]+$/) && length(s) < 16) return int(s);
	if (substr(s, 0, 1) === '"' || substr(s, 0, 1) === "'") return hp_cy_unq(s);
	return s;
}
/* 行内 {a: b, c: [d, e]} / [x, y] */
function hp_cy_flow(s, anchors) {
	let pos = 0;
	const n = length(s);
	const ws = function() { while (pos < n && match(substr(s, pos, 1), /[ \t\r\n]/)) pos++; };
	let val;
	const scalar = function(stops) {
		ws();
		const c = substr(s, pos, 1);
		if (c === '"' || c === "'") {
			let st = pos++;
			while (pos < n) {
				const d = substr(s, pos, 1);
				if (d === '\\' && c === '"') { pos += 2; continue; }
				if (d === c) {
					if (c === "'" && substr(s, pos + 1, 1) === "'") { pos += 2; continue; }
					pos++;
					break;
				}
				pos++;
			}
			return hp_cy_unq(substr(s, st, pos - st));
		}
		let st = pos;
		while (pos < n) {
			const d = substr(s, pos, 1);
			if (index(stops, d) >= 0) {
				if (d !== ':' || pos + 1 >= n || match(substr(s, pos + 1, 1), /[ \t,}\]]/)) break;
			}
			pos++;
		}
		return hp_cy_plain(substr(s, st, pos - st), anchors);
	};
	val = function() {
		ws();
		const c = substr(s, pos, 1);
		if (c === '{') {
			pos++;
			let o = {};
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === '}') { pos++; break; }
				const k = scalar(':,}');
				ws();
				let v = null;
				if (substr(s, pos, 1) === ':') { pos++; v = val(); }
				if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
				else if (k != null) o['' + k] = v;
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === '}') { pos++; break; }
				else if (pos < n && substr(s, pos, 1) !== '}') pos++;
			}
			return o;
		}
		if (c === '[') {
			pos++;
			let a = [];
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === ']') { pos++; break; }
				push(a, val());
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === ']') { pos++; break; }
				else if (pos < n) pos++;
			}
			return a;
		}
		return scalar(',}]');
	};
	return val();
}
function hp_cy_balanced(s) {
	let q = '', d = 0, n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') { if (c === q) q = ''; else if (c === '\\' && q === '"') i++; }
		else if (c === '"' || c === "'") q = c;
		else if (c === '{' || c === '[') d++;
		else if (c === '}' || c === ']') d--;
	}
	return d <= 0;
}
/* 缩进块解析器：L = 原始行数组（会就地改写列表项的 "- "），st = { i } 当前行号 */
function hp_cy_parser(L, anchors) {
	const N = length(L);
	const skip = function(st) {
		while (st.i < N) {
			const t = trim(L[st.i]);
			if (t === '' || substr(t, 0, 1) === '#' || t === '---') st.i++;
			else break;
		}
	};
	let block;
	/* 值：可能带 &锚点，可能是 | > 块、行内集合、标量，或空（下级缩进块） */
	const value = function(st, raw, ind) {
		let v = trim(raw), anc = null;
		const am = match(v, /^&([^ \t]+)[ \t]*(.*)$/);
		if (am) { anc = am[1]; v = am[2]; }
		let out;
		if (match(v, /^[|>][-+0-9]*$/)) {
			let lines = [], bi = -1;
			while (st.i < N) {
				const r = L[st.i];
				if (trim(r) === '') { push(lines, ''); st.i++; continue; }
				const ri = hp_cy_indent(r);
				if (ri <= ind) break;
				if (bi < 0) bi = ri;
				push(lines, substr(r, (ri < bi) ? ri : bi));
				st.i++;
			}
			while (length(lines) && lines[length(lines) - 1] === '') pop(lines);
			out = join(substr(v, 0, 1) === '>' ? ' ' : '\n', lines);
			if (substr(v, 0, 1) === '|' && index(v, '-') < 0) out += '\n';
		} else if (v === '') {
			skip(st);
			if (st.i < N) {
				const ni = hp_cy_indent(L[st.i]);
				const nt = ltrim(L[st.i]);
				if (ni > ind || (ni === ind && (nt === '-' || substr(nt, 0, 2) === '- ')))
					out = block(st, ni);
				else out = null;
			} else out = null;
		} else if (substr(v, 0, 1) === '{' || substr(v, 0, 1) === '[') {
			while (!hp_cy_balanced(v) && st.i < N) { v += ' ' + hp_cy_strip(trim(L[st.i])); st.i++; }
			out = hp_cy_flow(v, anchors);
		} else
			out = hp_cy_plain(v, anchors);
		if (anc) anchors[anc] = out;
		return out;
	};
	block = function(st, ind) {
		skip(st);
		if (st.i >= N) return null;
		const first = ltrim(L[st.i]);
		if (first === '-' || substr(first, 0, 2) === '- ') {
			let a = [];
			while (st.i < N) {
				skip(st);
				if (st.i >= N) break;
				const r = L[st.i], ri = hp_cy_indent(r), t = ltrim(r);
				if (ri !== ind || !(t === '-' || substr(t, 0, 2) === '- ')) break;
				const rest = substr(t, 1);
				const ci = ind + 1 + hp_cy_indent(rest);
				const content = hp_cy_strip(trim(rest));
				const fc = substr(content, 0, 1);
				if (content === '') { st.i++; push(a, value(st, '', ind)); }
				else if (fc !== '{' && fc !== '[' && fc !== '&' && fc !== '*' && hp_cy_colon(content) > 0) {
					/* "- key: v" → 把 "- " 换成空格，按内容列继续当映射解析 */
					let pad = '';
					for (let k = 0; k < ci; k++) pad += ' ';
					L[st.i] = pad + trim(rest);
					push(a, block(st, ci));
				} else { st.i++; push(a, value(st, content, ind)); }
			}
			return a;
		}
		let o = {};
		while (st.i < N) {
			skip(st);
			if (st.i >= N) break;
			const r = L[st.i], ri = hp_cy_indent(r);
			if (ri !== ind) break;
			const t = hp_cy_strip(trim(r));
			if (substr(t, 0, 2) === '- ' || t === '-') break;
			const c = hp_cy_colon(t);
			st.i++;
			if (c <= 0) continue;
			const k = hp_cy_unq(substr(t, 0, c));
			const v = value(st, substr(t, c + 1), ind);
			if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
			else o[k] = v;
		}
		return o;
	};
	return block;
}
/* 整个文档 → { proxies, groups }；只解析需要的顶层段，单段出错不影响其它段 */
function hp_cy_parse(text) {
	const L = split(replace(text, /\r/g, ''), '\n');
	const N = length(L);
	let anchors = {}, res = { proxies: [], groups: [], providers: 0 };
	let starts = [];
	for (let i = 0; i < N; i++) {
		const r = L[i];
		if (length(r) && !match(r, /^[- \t#]/) && hp_cy_colon(hp_cy_strip(r)) > 0) push(starts, i);
	}
	for (let si = 0; si < length(starts); si++) {
		const a = starts[si], b = (si + 1 < length(starts)) ? starts[si + 1] : N;
		const key = hp_cy_unq(substr(L[a], 0, hp_cy_colon(L[a])));
		if (key === 'proxy-providers') res.providers++;
		let want = (key === 'proxies' || key === 'proxy-groups');
		if (!want) {
			for (let j = a; j < b && !want; j++)
				if (match(L[j], /:[ \t]+&[^ \t]/) || match(L[j], /^[ \t]*-[ \t]+&[^ \t]/)) want = true;
		}
		if (!want) continue;
		let seg = [];
		for (let j = a; j < b; j++) push(seg, L[j]);
		try {
			const doc = hp_cy_parser(seg, anchors)({ i: 0 }, 0);
			if (type(doc) === 'object') {
				if (key === 'proxies' && type(doc.proxies) === 'array') res.proxies = doc.proxies;
				if (key === 'proxy-groups' && type(doc['proxy-groups']) === 'array') res.groups = doc['proxy-groups'];
			}
		} catch (e) {
			log(sprintf('Clash YAML: section "%s" could not be parsed (%s), skipped.', key, e));
		}
	}
	return res;
}
function hp_cy_is_yaml(body) {
	return !!match(body, /(^|\n)(proxies|proxy-groups)[ \t]*:[ \t]*(\r?\n|$)/);
}
function hp_cy_pem(v) {
	if (type(v) !== 'string') return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => trim(l)), (l) => length(l));
}
function hp_cy_s(v) { return (v == null) ? '' : ('' + v); }
function hp_cy_flag(v) { return v === true || v === 'true' || v === 1 || v === '1'; }
/* 生成分享链接需要的 query 串 */
function hp_cy_q(kv) {
	let q = [];
	for (let k in kv)
		if (kv[k] != null && hp_cy_s(kv[k]) !== '') push(q, k + '=' + urlencode(hp_cy_s(kv[k])));
	return length(q) ? ('?' + join('&', q)) : '';
}
function hp_cy_host(h) {
	h = hp_cy_s(h);
	return (index(h, ':') >= 0 && substr(h, 0, 1) !== '[') ? ('[' + h + ']') : h;
}
/* vless/vmess/trojan 共用的传输层参数 */
function hp_cy_transport(p, q) {
	const net = hp_cy_s(p.network) || 'tcp';
	q.type = net;
	if (net === 'ws') {
		const wo = (type(p['ws-opts']) === 'object') ? p['ws-opts'] : {};
		const hd = (type(wo.headers) === 'object') ? wo.headers : {};
		let path = hp_cy_s(wo.path) || '/';
		const ed = int(wo['max-early-data'] || 0);
		if (ed > 0 && index(path, '?ed=') < 0) path += '?ed=' + ed;
		q.path = path;
		q.host = hd.Host || hd.host || null;
	} else if (net === 'grpc') {
		const go = (type(p['grpc-opts']) === 'object') ? p['grpc-opts'] : {};
		q.serviceName = go['grpc-service-name'] || null;
	} else if (net === 'h2' || net === 'http') {
		const ho = (type(p['h2-opts']) === 'object') ? p['h2-opts'] : ((type(p['http-opts']) === 'object') ? p['http-opts'] : {});
		q.type = 'http';
		let host = ho.host;
		if (type(host) === 'array') host = join(',', host);
		let path = ho.path;
		if (type(path) === 'array') path = path[0];
		q.host = host || null;
		q.path = path || null;
	} else if (net === 'httpupgrade') {
		const ho = (type(p['http-upgrade-opts']) === 'object') ? p['http-upgrade-opts'] : ((type(p['ws-opts']) === 'object') ? p['ws-opts'] : {});
		const hd = (type(ho.headers) === 'object') ? ho.headers : {};
		q.path = ho.path || null;
		q.host = ho.host || hd.Host || null;
	} else if (net !== 'tcp') {
		return false;
	}
	return true;
}
function hp_cy_alpn(p) {
	return (type(p.alpn) === 'array') ? join(',', p.alpn) : (p.alpn ? hp_cy_s(p.alpn) : null);
}
/* 单个 Clash 代理 → { link } 或 { obj }；不支持返回 { skip: 原因 } */
function hp_cy_proxy(p) {
	const t = lc(hp_cy_s(p.type)), name = hp_cy_s(p.name), host = hp_cy_host(p.server), port = int(p.port || 0);
	if (!length(name) || !length(hp_cy_s(p.server)) || port < 1 || port > 65535)
		return { skip: 'missing server/port' };
	const frag = '#' + urlencode(name);
	const sni = p.servername || p.sni || null;
	const insecure = hp_cy_flag(p['skip-cert-verify']);
	if (t === 'vless' || t === 'trojan') {
		let q = {};
		if (t === 'vless') q.encryption = 'none';
		const ro = (type(p['reality-opts']) === 'object') ? p['reality-opts'] : null;
		if (ro) { q.security = 'reality'; q.pbk = ro['public-key']; q.sid = ro['short-id']; }
		else q.security = (t === 'trojan' || hp_cy_flag(p.tls)) ? 'tls' : 'none';
		q.sni = sni;
		q.alpn = hp_cy_alpn(p);
		q.fp = p['client-fingerprint'] || null;
		if (t === 'vless') q.flow = p.flow || null;
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const user = (t === 'vless') ? hp_cy_s(p.uuid) : hp_cy_s(p.password);
		if (!length(user)) return { skip: 'missing uuid/password' };
		return { link: t + '://' + urlencode(user) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'vmess') {
		let q = {};
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const v = {
			v: '2', ps: name, add: hp_cy_s(p.server), port: '' + port, id: hp_cy_s(p.uuid),
			aid: '' + int(p.alterId || 0), scy: hp_cy_s(p.cipher) || 'auto',
			net: q.type, type: 'none', host: q.host || '', path: q.path || q.serviceName || '',
			tls: hp_cy_flag(p.tls) ? 'tls' : '', sni: sni || '', alpn: hp_cy_alpn(p) || '',
			fp: p['client-fingerprint'] || ''
		};
		for (let k in [ 'host', 'path', 'tls', 'sni', 'alpn', 'fp' ])
			if (v[k] === '') delete v[k];
		return { link: 'vmess://' + b64enc(sprintf('%J', v)), insecure: insecure };
	}
	if (t === 'ss') {
		const method = hp_cy_s(p.cipher), pw = hp_cy_s(p.password);
		if (!length(method) || !length(pw)) return { skip: 'missing cipher/password' };
		let q = {};
		const po = (type(p['plugin-opts']) === 'object') ? p['plugin-opts'] : {};
		if (p.plugin === 'obfs')
			q.plugin = 'obfs-local;obfs=' + hp_cy_s(po.mode || 'http') + (po.host ? (';obfs-host=' + po.host) : '');
		else if (p.plugin === 'v2ray-plugin')
			q.plugin = 'v2ray-plugin;' + (hp_cy_flag(po.tls) ? 'tls;' : '') + 'mode=' + hp_cy_s(po.mode || 'websocket') +
				(po.host ? (';host=' + po.host) : '') + (po.path ? (';path=' + po.path) : '');
		else if (p.plugin) return { skip: 'unsupported ss plugin ' + p.plugin };
		const ui = replace(replace(replace(b64enc(method + ':' + pw), /=+$/, ''), /\+/g, '-'), /\//g, '_');
		return { link: 'ss://' + ui + '@' + host + ':' + port + hp_cy_q(q) + frag };
	}
	if (t === 'hysteria2' || t === 'hy2') {
		const q = { sni: sni, insecure: insecure ? '1' : null, obfs: p.obfs || null, 'obfs-password': p['obfs-password'] || null };
		return { link: 'hysteria2://' + urlencode(hp_cy_s(p.password || p.auth)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'tuic') {
		const q = { sni: sni, alpn: hp_cy_alpn(p), congestion_control: p['congestion-controller'] || null, udp_relay_mode: p['udp-relay-mode'] || null };
		return { link: 'tuic://' + urlencode(hp_cy_s(p.uuid)) + ':' + urlencode(hp_cy_s(p.password)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'openvpn') {
		const ca = hp_cy_pem(p.ca);
		if (!length(ca)) return { skip: 'openvpn without ca' };
		const net = lc(hp_cy_s(p.proto || p.network || (hp_cy_flag(p.udp) ? 'udp' : 'tcp')));
		const fallback = substr(trim(hp_cy_s(p.cipher)), 0, 40) || 'AES-128-CBC';
		let ciphers = [], seen = {};
		let dc = p['data-ciphers'] || p.data_ciphers || [];
		if (type(dc) === 'string') dc = split(dc, /[:, ]+/);
		for (let c in [ ...dc, fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
			c = substr(trim(hp_cy_s(c)), 0, 40);
			if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
		}
		let tls = { certificate: ca, certificate_profile: 'legacy',
			remote_certificate_tls: (p['remote-cert-tls'] === 'server') ? 'server' : 'none' };
		const cert = hp_cy_pem(p.cert), key = hp_cy_pem(p.key), tc = hp_cy_pem(p['tls-crypt']), ta = hp_cy_pem(p['tls-auth']);
		if (length(cert)) tls.client_certificate = cert;
		if (length(key)) tls.client_key = key;
		if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
		else if (length(ta)) {
			tls.control_wrap = { type: 'tls_auth', key: ta };
			const kd = hp_cy_s(p['key-direction']);
			if (kd === '0') tls.control_wrap.direction = 'server';
			else if (kd === '1') tls.control_wrap.direction = 'client';
		}
		let ep = {
			type: 'openvpn-client', tag: name, mode: 'tls', network: (net === 'udp') ? 'udp' : 'tcp',
			server: hp_cy_s(p.server), server_port: port,
			on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
			data_ciphers: ciphers, data_ciphers_fallback: fallback,
			auth: substr(trim(hp_cy_s(p.auth)), 0, 24) || 'SHA1',
			tls: tls
		};
		if (length(hp_cy_s(p.username))) { ep.username = hp_cy_s(p.username); ep.password = hp_cy_s(p.password); }
		const hs = int(p['handshake-timeout'] || p['hand-window'] || 0);
		if (hs >= 5 && hs <= 300) ep.handshake_window = hs + 's';
		const mtu = int(p.mtu || p['tun-mtu'] || 0);
		if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
		if (p['comp-lzo'] != null) {
			const c = lc(hp_cy_s(p['comp-lzo']));
			ep.compression_lzo = (c in [ 'no', 'yes', 'adaptive', 'false', 'true' ]) ? ((c === 'false') ? 'no' : ((c === 'true') ? 'yes' : c)) : 'yes';
		}
		return { obj: ep, udp: (net === 'udp') };
	}
	if (t === 'wireguard') {
		let addr = [];
		if (p.ip) push(addr, index(hp_cy_s(p.ip), '/') >= 0 ? hp_cy_s(p.ip) : (hp_cy_s(p.ip) + '/32'));
		if (p.ipv6) push(addr, index(hp_cy_s(p.ipv6), '/') >= 0 ? hp_cy_s(p.ipv6) : (hp_cy_s(p.ipv6) + '/128'));
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])) || !length(addr))
			return { skip: 'wireguard missing keys/ip' };
		let peer = { address: hp_cy_s(p.server), port: port, public_key: hp_cy_s(p['public-key']),
			allowed_ips: (type(p['allowed-ips']) === 'array') ? p['allowed-ips'] : [ '0.0.0.0/0', '::/0' ] };
		if (p['pre-shared-key']) peer.pre_shared_key = hp_cy_s(p['pre-shared-key']);
		if (type(p.reserved) === 'array') peer.reserved = p.reserved;
		let ep = { type: 'wireguard', tag: name, address: addr, private_key: hp_cy_s(p['private-key']), peers: [ peer ] };
		if (int(p.mtu || 0) >= 576) ep.mtu = int(p.mtu);
		return { obj: ep, udp: true };
	}
	if (t === 'socks5' || t === 'http') {
		const tls = (t === 'http' && hp_cy_flag(p.tls));
		if (!length(hp_cy_s(p['dialer-proxy']))) {
			const ui = length(hp_cy_s(p.username)) ? (urlencode(hp_cy_s(p.username)) + ':' + urlencode(hp_cy_s(p.password)) + '@') : '';
			return { link: ((t === 'socks5') ? 'socks5' : (tls ? 'https' : 'http')) + '://' + ui + host + ':' + port + frag, insecure: insecure };
		}
		let o = { type: (t === 'socks5') ? 'socks' : 'http', tag: name, server: hp_cy_s(p.server), server_port: port };
		if (length(hp_cy_s(p.username))) { o.username = hp_cy_s(p.username); o.password = hp_cy_s(p.password); }
		if (tls) o.tls = { enabled: true, server_name: sni, insecure: insecure };
		return { obj: o };
	}
	/* HP_MASQUE_CLASH_IMPORT_V2: WARP MASQUE nodes only; reject incompatible modes. */
	if (t === 'masque') {
		const net = lc(hp_cy_s(p.network || 'quic'));
		if (!(net in ['quic', 'h3', 'h2'])) return { skip: 'MASQUE network unsupported: ' + net };
		if (length(hp_cy_s(p['dialer-proxy']))) return { skip: 'MASQUE dialer-proxy not supported' };
		if (p.udp === false || p.udp === 'false') return { skip: 'MASQUE udp=false cannot be represented safely' };
		const uri = hp_cy_s(p.uri);
		if (length(uri) && uri !== 'https://cloudflareaccess.com' && uri !== 'https://cloudflareaccess.com/')
			return { skip: 'MASQUE non-default URI not supported' };
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])))
			return { skip: 'MASQUE missing private-key/public-key' };
		let addr = [];
		if (length(hp_cy_s(p.ip))) push(addr, hp_cy_s(p.ip));
		if (length(hp_cy_s(p.ipv6))) push(addr, hp_cy_s(p.ipv6));
		if (!length(addr)) return { skip: 'MASQUE missing tunnel address' };
		const q = { privateKey: p['private-key'], publicKey: p['public-key'], ip: join(',', addr),
		            sni: sni, transport: net === 'h2' ? 'h2' : 'h3', scanner: '0',
		            mtu: p.mtu || null, insecure: insecure ? '1' : null };
		return { link: 'masque://' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	return { skip: 'unsupported type ' + t };
}
/* 转换整份订阅：返回 { config: {outbounds, endpoints}（给 hp_mq_expand）, nodes: 链接节点, stats } */
function hp_cy_convert(text, opts) {
	opts = opts || {};
	const y = hp_cy_parse(text);
	let nodes = [], outbounds = [], endpoints = [], names = {}, groups = {}, st = { links: 0, objs: 0, skipped: 0, chained: 0 };
	for (let g in y.groups)
		if (type(g) === 'object' && length(hp_cy_s(g.name))) groups[hp_cy_s(g.name)] = g;
	for (let p in y.proxies)
		if (type(p) === 'object' && length(hp_cy_s(p.name))) names[hp_cy_s(p.name)] = true;
	for (let p in y.proxies) {
		if (type(p) !== 'object') continue;
		const r = hp_cy_proxy(p);
		const name = hp_cy_s(p.name);
		if (r.skip) {
			log(sprintf('Clash YAML: skipping %s (%s).', name || '?', r.skip));
			st.skipped++;
			continue;
		}
		const dp = hp_cy_s(p['dialer-proxy']);
		if (r.link) {
			if (length(dp)) log(sprintf('Clash YAML: %s uses dialer-proxy %s, which share links cannot carry; imported without it.', name, dp));
			push(nodes, { nodetype: 'hp_clash_uri', link: r.link, insecure: r.insecure ? '1' : '0' });
			st.links++;
			continue;
		}
		if (length(dp)) {
			if (r.udp && !opts.udp_chain) {
				log(sprintf('Clash YAML: skipping UDP node %s behind front %s (fronts usually relay TCP only; enable it in subscription options).', name, dp));
				st.skipped++;
				continue;
			}
			r.obj.detour = dp;
			st.chained++;
		}
		if (r.obj.type in [ 'openvpn-client', 'wireguard' ]) push(endpoints, r.obj);
		else push(outbounds, r.obj);
		st.objs++;
	}
	/* dialer-proxy 指向的组：放一个同名 urltest 占位，hp_mq_expand 据此标记“前置是组”，
	 * 生成配置时 HP_CHAIN_DETOUR 用本订阅里的普通节点建「隧道前置」测速组。 */
	let used = {};
	for (let list in [ endpoints, outbounds ])
		for (let o in list)
			if (length(o.detour) && groups[o.detour]) used[o.detour] = true;
	for (let gname in used) {
		const g = groups[gname];
		let members = [];
		for (let m in (type(g.proxies) === 'array' ? g.proxies : []))
			if (names[hp_cy_s(m)]) push(members, hp_cy_s(m));
		push(outbounds, { type: 'urltest', tag: gname, outbounds: members, url: 'https://www.youtube.com/generate_204', interval: '30m', idle_timeout: '60m' });
	}
	return { config: { outbounds: outbounds, endpoints: endpoints }, nodes: nodes, stats: st, providers: y.providers,
		proxies: length(y.proxies), groups: length(y.groups) };
}
/* HP CLASH YAML parser end (hp-chain copy) */

/* 前置订阅依次尝试的「地址 + UA」：sing-box JSON → Clash YAML → v2rayN 分享链接 → 浏览器；
 * 面板「本地双跳订阅：前置格式回退」关掉时只试前三种（旧行为） */
const UA_CLASH = 'clash.meta/1.19.0 mihomo/1.19.0';
const UA_V2RAYN = 'v2rayN/6.45';
const UA_ROCKET = 'Shadowrocket/2070 CFNetwork/1410.0.3 Darwin/22.6.0';
const FRONT_FALLBACK = !(lc('' + popt('front_fallback', '1')) in [ '0', 'off', 'no', 'false' ]);
const FRONT_UA = trim('' + popt('front_ua', ''));
function front_url_variant(u) {
	/* CFPilot 订阅给的是 ?target=clash，改成 sing-box JSON；CFNext /sub/clash → /sub/singbox */
	let v = replace(u, /([?&])target=[^&]*/, '$1target=singbox');
	if (v === u) v = replace(u, /\/sub\/clash(\?|$)/, '/sub/singbox$1');
	return v;
}

function front_tries(src, meta) {
	let out = [], seen = {};
	const add = (u, ua, why) => { if (length(u) && length(ua) && !seen[u + '|' + ua]) { seen[u + '|' + ua] = 1; push(out, [ u, ua, why ]); } };
	if (FRONT_FALLBACK && type(meta) === 'object' && length(meta.url) && length(meta.ua)) add(meta.url, meta.ua, '上次成功的方式');
	if (length(FRONT_UA)) add(src, FRONT_UA, '自定义 UA');
	add(front_url_variant(src), UA_SINGBOX, 'sing-box');
	add(src, UA_SINGBOX, 'sing-box');
	add(src, UA_V2RAYN, 'v2rayN');
	if (FRONT_FALLBACK) {
		add(src, UA_CLASH, 'Clash');
		const cv = replace(src, /([?&])target=[^&]*/, '$1target=clash');
		if (cv !== src) add(cv, UA_CLASH, 'Clash');
		const bv = replace(src, /([?&])target=[^&]*/, '$1target=v2ray');
		if (bv !== src) add(bv, UA_V2RAYN, 'v2rayN');
		add(src, UA_ROCKET, 'Shadowrocket');
		add(src, UA_BROWSER, '浏览器');
	}
	return out;
}

/* ---- 分享链接（edgetunnel / CFnew 等默认给 base64 链接列表）→ sing-box 出站 ---- */
function qs_parse(q) {
	let o = {};
	for (let kv in split(q || '', '&')) {
		if (!length(kv)) continue;
		const j = index(kv, '=');
		o[lc(unesc(j < 0 ? kv : substr(kv, 0, j)))] = unesc(j < 0 ? '' : substr(kv, j + 1));
	}
	return o;
}
function b64any(s) {
	s = replace(replace(trim(s || ''), /-/g, '+'), /_/g, '/');
	s = replace(s, /[^A-Za-z0-9+\/=]/g, '');
	while (length(s) % 4) s += '=';
	let r = null;
	try { r = b64dec(s); } catch (e) { r = null; }
	return r;
}
function ws_path(o, path) {
	path = path || '/';
	/* edgetunnel 风格 /?ed=2560 → sing-box 早期数据 */
	const m = match(path, /^(.*)[?&]ed=([0-9]+)(.*)$/);
	if (m) {
		o.transport.max_early_data = int(m[2]);
		o.transport.early_data_header_name = 'Sec-WebSocket-Protocol';
		path = m[1] + m[3];
		path = replace(path, /\?$/, '');
		if (!length(path)) path = '/';
	}
	o.transport.path = path;
}
function apply_stream(o, p, host_default) {
	const net = lc(p.type || p.net || 'tcp');
	const sec = lc(p.security || p.tls || '');
	const host = p.host || '';
	if (net === 'ws') {
		o.transport = { type: 'ws' };
		ws_path(o, p.path);
		if (length(host)) o.transport.headers = { Host: host };
	} else if (net === 'grpc') {
		o.transport = { type: 'grpc', service_name: p.servicename || p.path || '' };
	} else if (net === 'httpupgrade') {
		o.transport = { type: 'httpupgrade', path: p.path || '/' };
		if (length(host)) o.transport.host = host;
	} else if (net !== 'tcp' && net !== '' && net !== 'none')
		return false; /* xhttp / kcp 等 sing-box 不支持的传输，跳过 */
	if (sec === 'tls' || sec === 'reality') {
		o.tls = { enabled: true, server_name: p.sni || p.peer || host || host_default };
		if (p.allowinsecure in [ '1', 'true' ] || p.insecure in [ '1', 'true' ]) o.tls.insecure = true;
		if (length(p.alpn)) o.tls.alpn = split(p.alpn, ',');
		o.tls.utls = { enabled: true, fingerprint: length(p.fp) ? p.fp : 'chrome' };
		if (sec === 'reality') {
			if (!length(p.pbk)) return false;
			o.tls.reality = { enabled: true, public_key: p.pbk, short_id: p.sid || '' };
		}
	}
	return true;
}
function host_port(hp) {
	let m = match(hp, /^\[([^\]]+)\]:([0-9]+)$/) || match(hp, /^([^:\/]+):([0-9]+)$/);
	return m ? [ m[1], int(m[2]) ] : null;
}
function link_to_outbound(l) {
	l = trim(l);
	let m = match(l, /^(vless|trojan):\/\/([^@]+)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { type: kind, tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1] };
		if (kind === 'vless') {
			o.uuid = unesc(m[2]);
			if (length(p.flow)) o.flow = p.flow;
		} else {
			o.password = unesc(m[2]);
			if (!length(p.security)) p.security = 'tls';
		}
		return apply_stream(o, p, hp[0]) ? o : null;
	}
	m = match(l, /^ss:\/\/([^#]+)(#(.*))?$/i);
	if (m) {
		let body = m[1], q = '';
		const qi = index(body, '?');
		if (qi >= 0) { q = substr(body, qi + 1); body = substr(body, 0, qi); }
		body = replace(body, /\/+$/, '');
		let ui = null, hp = null;
		const at = rindex(body, '@');
		if (at >= 0) {
			ui = unesc(substr(body, 0, at));
			if (index(ui, ':') < 0) ui = b64any(ui) || '';
			hp = host_port(substr(body, at + 1));
		} else {
			const d = b64any(body) || '';
			const a2 = rindex(d, '@');
			if (a2 >= 0) { ui = substr(d, 0, a2); hp = host_port(substr(d, a2 + 1)); }
		}
		const c = index(ui || '', ':');
		if (!hp || c <= 0) return null;
		if (length(qs_parse(q).plugin)) return null; /* 插件（obfs/v2ray-plugin）前置不支持 */
		return { type: 'shadowsocks', tag: length(m[3]) ? trim(unesc(m[3])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			method: substr(ui, 0, c), password: substr(ui, c + 1) };
	}
	m = match(l, /^(hysteria2|hy2|tuic|anytls):\/\/([^@]*)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			tls: { enabled: true, server_name: p.sni || p.peer || hp[0], alpn: length(p.alpn) ? split(p.alpn, ',') : [ 'h3' ] } };
		if (p.insecure in [ '1', 'true' ] || p.allowinsecure in [ '1', 'true' ]) o.tls.insecure = true;
		const ui = unesc(m[2]);
		if (kind === 'anytls') {
			o.type = 'anytls'; o.password = ui;
			if (!length(p.alpn)) delete o.tls.alpn;
		} else if (kind === 'tuic') {
			const c = index(ui, ':');
			if (c <= 0) return null;
			o.type = 'tuic'; o.uuid = substr(ui, 0, c); o.password = substr(ui, c + 1);
			o.congestion_control = p.congestion_control || 'bbr';
		} else {
			o.type = 'hysteria2'; o.password = ui;
			if (length(p.obfs)) o.obfs = { type: p.obfs, password: p['obfs-password'] || '' };
		}
		return o;
	}
	m = match(l, /^vmess:\/\/(.+)$/i);
	if (m) {
		let j = null;
		try { j = json(b64any(m[1]) || ''); } catch (e) { j = null; }
		if (type(j) !== 'object' || !length(j.add) || !j.port || !length(j.id)) return null;
		let o = { type: 'vmess', tag: j.ps || (j.add + ':' + j.port), server: j.add, server_port: int(j.port), uuid: j.id,
		          security: j.scy || 'auto', alter_id: int(j.aid || 0) };
		const p = { type: j.net, security: (j.tls === 'tls') ? 'tls' : '', host: j.host, path: j.path, sni: j.sni, alpn: j.alpn, fp: j.fp,
		            servicename: j.path, allowinsecure: '' + (j.allowInsecure ?? '') };
		return apply_stream(o, p, j.add) ? o : null;
	}
	return null;
}
function parse_links(body) {
	let text = body;
	if (!match(text, /:\/\//)) text = b64any(text) || '';
	let out = [];
	for (let l in split(text, /\r\n|\r|\n/)) {
		if (!match(l, /^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls):\/\//i)) continue;
		const o = link_to_outbound(l);
		if (o && !match(o.tag || '', INFO_RE)) push(out, o);
	}
	return out;
}

let PARSE_FMT = '';
function parse_front_yaml(raw) {
	let out = [];
	const y = hp_cy_parse(raw);
	for (let p in y.proxies) {
		if (type(p) !== 'object' || match('' + (p.name || ''), INFO_RE)) continue;
		const r = hp_cy_proxy(p);
		if (!r.link) continue;
		const o = link_to_outbound(r.link);
		if (!o) continue;
		if (r.insecure && type(o.tls) === 'object') o.tls.insecure = true;
		push(out, o);
	}
	return out;
}
function parse_front(path) {
	const raw = fs.readfile(path);
	PARSE_FMT = '';
	if (!raw) return null;
	let j = null;
	if (match(raw, /^[ \t\r\n]*[{\[]/)) {
		try { j = json(raw); } catch (e) { j = null; }
	}
	if (type(j) !== 'object' || type(j.outbounds) !== 'array') {
		if (j === null && hp_cy_is_yaml(raw)) {
			let l = null;
			try { l = parse_front_yaml(raw); } catch (e) { l = null; }
			if (length(l)) PARSE_FMT = 'Clash YAML';
			return length(l) ? l : null;
		}
		const l = (j === null && !match(raw, /^[ \t\r\n]*(proxies:|port:|mixed-port:|#|<)/i)) ? parse_links(raw) : [];
		if (length(l)) PARSE_FMT = match(raw, /:\/\//) ? '分享链接' : '分享链接(Base64)';
		return length(l) ? l : null;
	}
	PARSE_FMT = 'sing-box JSON';
	let out = [];
	for (let o in j.outbounds) {
		if (type(o) !== 'object' || !FRONT_TYPES[o.type] || !length(o.server) || !o.server_port) continue;
		if (match(o.tag || '', INFO_RE)) continue;
		delete o.detour;
		delete o.routing_mark;
		push(out, o);
	}
	return out;
}

let front_outbounds = [], front_tags = [], used = { [GROUP_CF]: 1, [GROUP_VG]: 1, 'PROXY': 1, 'direct': 1 };
function uniq_tag(base) {
	let t = base, i = 2;
	while (used[t]) t = base + ' #' + i++;
	used[t] = 1;
	return t;
}

/* HP_CHAIN_REFILL_CACHE：这次是不是 OpenVPN 自动补充触发的（输出文件名 hp-chain-<订阅哈希>.json） */
const REFILL_LIST = getenv('HPC_REFILL_LIST') || '/var/run/homeproxy/hp-chain-refill.list';
const REFILL = (() => {
	const m = match(OUT, /hp-chain-([0-9a-f]{32})\.json$/);
	const st = fs.stat(REFILL_LIST);
	/* 超过 15 分钟的标记作废（那次更新没跑成），免得之后手动更新也误用缓存 */
	if (st && time() - st.mtime > 900) { fs.unlink(REFILL_LIST); return false; }
	const raw = fs.readfile(REFILL_LIST);
	if (!m || !raw) return false;
	let hit = false, rest = [];
	for (let l in split(raw, '\n')) {
		l = trim(l);
		if (!length(l)) continue;
		if (l === m[1]) hit = true; else push(rest, l);
	}
	if (!hit) return false;
	if (length(rest)) fs.writefile(REFILL_LIST, join('\n', rest) + '\n');
	else fs.unlink(REFILL_LIST);
	return true;
})();
if (REFILL) log('OpenVPN 自动补充：前置沿用缓存（不请求前置订阅），只重新拉 VPNGate 列表');
/* HP_CHAIN_FRONT_OPTS */
const FRONT_CACHE_MODE = (lc(popt('front_mode', 'auto')) === 'cache');
if (FRONT_CACHE_MODE && !REFILL) log('前置更新方式：一直用缓存（只拉 boat / VPNGate 列表；没有缓存的前置才下载）');
const FRONT_EXCL = filter(map(split(lc(popt('front_exclude', '')), /[ ,;|，、]+/), (x) => trim(x)), (x) => length(x));
function front_excluded(name, src) {
	const n = lc(name), u = lc(src);
	for (let k in FRONT_EXCL)
		if (index(n, k) >= 0 || index(u, k) >= 0) return k;
	return null;
}
function shash(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++) h = ((h * 33) ^ ord(str, i)) & 0x7fffffff;
	return sprintf('%08x', h);
}
function front_meta(src) {
	const c = readjson(CACHE_DIR + '/front-' + shash(src) + '.json');
	return (type(c) === 'object' && c.src === src) ? c : null;
}
function front_cache(i, src) {
	for (let f in [ 'front-' + shash(src) + '.json', 'front' + i + '.json' ]) {
		const c = readjson(CACHE_DIR + '/' + f);
		if (type(c) === 'object' && c.src === src && length(c.list)) return c.list;
	}
	return null;
}

let per_front = [];
fs.mkdir(TMP_DIR);
fs.mkdir(CACHE_DIR);
const T0 = time();
for (let i = 0; i < length(FRONT_SRC) && i < MAX_SOURCES; i++) {
	let src = trim(FRONT_SRC[i]), name = '';
	const bar = index(src, '|');
	if (bar > 0 && !match(substr(src, 0, bar), /^https?:/)) { name = trim(substr(src, 0, bar)); src = trim(substr(src, bar + 1)); }
	if (!match(src, /^https?:\/\//)) continue;
	if (!length(name)) {
		const m = match(src, /^https?:\/\/([^\/.:]+)/);
		name = m ? m[1] : ('前置' + (i + 1));
	}
	const ex = front_excluded(name, src);
	if (ex) { log(sprintf('前置 %s 已排除（关键字 %s），不下载', name, ex)); continue; }
	const tmp = TMP_DIR + '/front' + i + '.json';
	let list = null;
	if (REFILL || FRONT_CACHE_MODE) {
		const c = front_cache(i, src);
		if (c) {
			push(per_front, { name: name, list: c });
			continue;
		}
	}
	/* 订阅很多时控制总耗时（HomeProxy 单次更新 420 秒超时），超时的直接用缓存 */
	const meta = front_meta(src);
	const tries = (time() - T0 > 200) ? [] : front_tries(src, meta);
	const TS = time();
	let ok_t = null, got_fmt = [];
	for (let t in tries) {
		/* 单个前置最多花 90 秒；连服务器都连不上就不再换格式重试 */
		if (time() - TS > 90 || time() - T0 > 240) break;
		const how = fetch_to(t[0], t[1], tmp, 25);
		if (how) {
			list = parse_front(tmp);
			if (length(list)) {
				ok_t = t;
				log(sprintf('前置 %s: %d 个节点 (%s，%s，%s)', name, length(list), PARSE_FMT, t[2], how));
				break;
			}
			push(got_fmt, t[2]);
		} else if (FETCH_NET_FAIL) {
			log(sprintf('前置 %s 连不上服务器，不再换格式重试', name));
			break;
		}
		list = null;
	}
	if (!length(list) && length(got_fmt))
		log(sprintf('前置 %s 能下载但认不出节点（试过：%s）', name, join('、', got_fmt)));
	fs.unlink(tmp);
	if (length(list)) {
		list = slice(list, 0, FRONT_N);
		save_cache('front-' + shash(src) + '.json', { src: src, list: list, url: ok_t[0], ua: ok_t[1] });
	} else {
		const c = front_cache(i, src);
		if (c) {
			list = c;
			log(sprintf('前置 %s 下载失败，沿用上次的 %d 个节点', name, length(list)));
		} else
			log(sprintf('前置 %s 下载失败，且没有缓存', name));
	}
	if (length(list)) push(per_front, { name: name, list: list });
}
/* 各前置轮流排、总数不超过 FRONT_TOTAL：生成器只取前 16 个前置节点做测速，保证每个前置订阅都有份 */
for (let k = 0; k < FRONT_N; k++)
	for (let pf in per_front) {
		if (k >= length(pf.list) || length(front_tags) >= FRONT_TOTAL) continue;
		let o = pf.list[k];
		o.tag = uniq_tag(pf.name + ' ' + (o.tag || (o.server + ':' + o.server_port)));
		push(front_outbounds, o);
		push(front_tags, o.tag);
	}
per_front = null;

/* ---------- VPNGate 列表 ---------- */
function parse_ovpn(raw) {
	let r = { proto: null, dev: null, auth_user_pass: false };
	let block = null, bl = [];
	const tags = { ca: 'ca', cert: 'cert', key: 'key', 'tls-crypt': 'tls_crypt', 'tls-auth': 'tls_auth' };
	for (let line in split(raw || '', /\r\n|\r|\n/)) {
		const t = trim(line), tl = lc(t);
		let m = match(tl, /^<(\/?)(ca|cert|key|tls-crypt|tls-auth)>$/);
		if (m) {
			if (m[1] === '') { block = tags[m[2]]; bl = []; }
			else { r[tags[m[2]]] = trim(join('\n', bl)); block = null; }
			continue;
		}
		if (block) { push(bl, replace(line, /\r$/, '')); continue; }
		if (!length(t) || substr(t, 0, 1) === '#' || substr(t, 0, 1) === ';') continue;
		const parts = split(t, /[ \t]+/);
		const dir = lc(parts[0]);
		const args = trim(substr(t, length(parts[0])));
		if (dir === 'remote') {
			if (parts[1] && !r.host) r.host = parts[1];
			if (parts[2] && !r.port) r.port = parts[2];
			if (parts[3] && !r.proto) r.proto = match(lc(parts[3]), /^tcp/) ? 'tcp' : (match(lc(parts[3]), /^udp/) ? 'udp' : null);
		} else if (dir === 'proto') {
			const p = lc(parts[1] || '');
			if (match(p, /^tcp/)) r.proto = 'tcp'; else if (match(p, /^udp/)) r.proto = 'udp';
		} else if (dir === 'port') {
			if (!r.port && parts[1]) r.port = parts[1];
		} else if (dir === 'cipher') r.cipher = args;
		else if (dir === 'data-ciphers') {
			r.data_ciphers = filter(map(split(args, ':'), (x) => trim(x)), (x) => length(x));
			if (!r.cipher && length(r.data_ciphers)) r.cipher = r.data_ciphers[0];
		} else if (dir === 'remote-cert-tls') r.remote_cert_tls = lc(parts[1] || '');
		else if (dir === 'auth') r.auth = args;
		else if (dir === 'comp-lzo') r.comp_lzo = length(args) ? args : 'yes';
		else if (dir === 'dev' || dir === 'dev-type') {
			const d = lc(args);
			if (match(d, /^tun/)) r.dev = 'tun'; else if (match(d, /^tap/)) r.dev = 'tap';
		} else if (dir === 'key-direction') r.key_direction = args;
		else if (dir === 'auth-user-pass') r.auth_user_pass = true;
		else if (dir === 'tun-mtu' || dir === 'link-mtu') { if (!r.mtu && parts[1]) r.mtu = parts[1]; }
		else if (dir === 'ping') r.ping = parts[1];
		else if (dir === 'ping-restart') r.ping_restart = parts[1];
		else if (dir === 'keepalive') { if (parts[1]) r.ping = parts[1]; if (parts[2]) r.ping_restart = parts[2]; }
	}
	return r;
}

function num(v) {
	const n = +v;
	return (type(n) in [ 'int', 'double' ] && n == n) ? n : 0;
}

/* 只保留 TCP、带 CA、非 tap、无需账号密码的配置，解析后立即丢掉 base64 原文 */
function take_server(pool, s, b64) {
	if (!length(b64)) return;
	let raw = null;
	try { raw = b64dec(replace(b64, /[^A-Za-z0-9+\/=]/g, '')); } catch (e) { raw = null; }
	if (!raw) return;
	const p = parse_ovpn(raw);
	if (p.proto !== 'tcp' || p.dev === 'tap' || p.auth_user_pass) return;
	if (!p.ca || index(p.ca, 'BEGIN CERTIFICATE') < 0) return;
	p.host = replace(p.host || s.ip || '', /[^A-Za-z0-9._:\-]/g, '');
	if (!length(p.host)) return;
	const q = (type(s.quality) === 'object') ? s.quality : null;
	push(pool, {
		idx: length(pool),
		ip: '' + (s.ip || ''), cc: uc('' + (s.countryShort || '')), country: '' + (s.countryLong || ''),
		score: num(s.score), ping: num(s.ping), speed: num(s.speed), sessions: (s.numSessions == null || s.numSessions === '') ? 999 : num(s.numSessions),
		uptime: num(s.uptime),
		q: q ? { proxy: !!q.proxy, hosting: !!q.hosting, clean: (q.clean == null || q.clean === '') ? null : num(q.clean), risk: (q.risk == null || q.risk === '') ? null : num(q.risk) } : null,
		p: p
	});
}

function load_vg_json(path, pool) {
	const j = readjson(path);
	const list = (type(j) === 'array') ? j : ((type(j) === 'object' && type(j.servers) === 'array' && !j.error) ? j.servers : null);
	if (!list) return false;
	for (let s in list)
		if (type(s) === 'object') take_server(pool, s, s.configDataBase64);
	return true;
}

/* vpngate.net 官方 CSV：#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,…,OpenVPN_ConfigData_Base64 */
function load_vg_csv(path, pool) {
	const fd = fs.open(path, 'r');
	if (!fd) return false;
	let got = false, line;
	while ((line = fd.read('line')) != null && length(line)) {
		line = trim(line);
		if (!length(line) || substr(line, 0, 1) === '*' || substr(line, 0, 1) === '#') continue;
		const f = split(line, ',');
		if (length(f) < 15) continue;
		take_server(pool, {
			ip: f[1], score: f[2], ping: f[3], speed: f[4], countryLong: f[5], countryShort: f[6],
			numSessions: f[7], uptime: f[8]
		}, f[length(f) - 1]);
		got = true;
	}
	fd.close();
	return got;
}

/* HP_CHAIN_IPQ：本机用 ip-api 给 VPNGate 服务器画像（boat 列表不通、改用 vpngate.net 官方列表时没有纯净度数据）。
 * ip-api 把所有 VPNGate 出口都标成 proxy，区分度主要靠：机房（hosting）、运营商名字是不是云/机房/VPN 公司、是否移动网络。
 * 打分（与 boat 的纯净度大致对齐）：100 起；ip-api 标代理 −15；机房 −50（名字也像机房再 −20）；
 * 名字像机房 −35；VPN 运营方（SoftEther 等）−45；移动网络 −5。结果缓存在 hp-chain/ipq.json（默认 3 天）。
 * 面板「本地双跳订阅：本机纯净度检测」：auto = 只给没有纯净度的服务器补；always = 全部用本机结果；off = 关。 */
const IPQ_MODE = (() => { const v = lc('' + popt('ipq', 'auto')); return (v in [ 'off', '0', 'no' ]) ? 'off' : ((v === 'always') ? 'always' : 'auto'); })();
const IPQ_DAYS = clamp_int(popt('ipq_days', '3'), 1, 30, 3);
const IPQ_MAX = 300;
const IPQ_DC_RE = /cloud|hosting|host|server|data ?cent|datacenter|vps|colo|idc|xserver|sakura|conoha|gmo|amazon|aws|google|microsoft|azure|oracle|ovh|hetzner|digitalocean|linode|akamai|vultr|choopa|contabo|leaseweb|m247|alibaba|aliyun|tencent|huawei cloud|kamatera|hostinger|ionos|scaleway|cdn77|datacamp|zenlayer/i;
const IPQ_VPN_RE = /softether|nobori|vpngate|vpn|proxy|tor exit/i;
function ipq_score(r) {
	const t = ((r.isp || '') + ' ' + (r.org || '') + ' ' + (r.as || ''));
	let c = 100;
	const vpn = !!match(t, IPQ_VPN_RE), dc = !!match(t, IPQ_DC_RE);
	if (r.proxy) c -= 15;
	if (r.hosting) c -= dc ? 70 : 50;
	else if (dc) c -= 35;
	if (vpn) c -= 45;
	if (r.mobile) c -= 5;
	c = (c < 0) ? 0 : ((c > 100) ? 100 : c);
	return { proxy: vpn, hosting: !!r.hosting || dc, clean: c, risk: 100 - c, isp: substr('' + (r.isp || r.org || ''), 0, 40), src: 'ip-api' };
}
function ipq_profile(pool) {
	if (IPQ_MODE === 'off' || !length(pool)) return;
	/* 不拖慢订阅更新：整次更新已经花了 4 分钟以上就不查了，查询本身最多约 1 分钟 */
	if (time() - T0 > 240) { log('本机纯净度检测：这次更新已经用时太长，跳过'); return; }
	const IT0 = time();
	const need = filter(pool, (x) => length(x.ip) && match(x.ip, /^[0-9.]+$/) && (IPQ_MODE === 'always' || !x.q || x.q.clean === null));
	if (!length(need)) return;
	const cpath = CACHE_DIR + '/ipq.json';
	let cache = readjson(cpath);
	if (type(cache) !== 'object') cache = {};
	const now = time(), ttl = IPQ_DAYS * 86400;
	let ask = [], seen = {};
	/* 先查所选国家、运行久、速度快的（查询次数有限：每次最多 3 批 × 100 个） */
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pri = sort([ ...need ], (a, b) => ((length(CC_LIST) ? (ccs[b.cc] ? 1 : 0) - (ccs[a.cc] ? 1 : 0) : 0)) || (b.uptime - a.uptime) || (b.speed - a.speed));
	for (let x in pri) {
		const c = cache[x.ip];
		if ((type(c) === 'array' && now - c[0] < ttl) || seen[x.ip]) continue;
		seen[x.ip] = 1;
		if (length(ask) < IPQ_MAX) push(ask, x.ip);
	}
	let asked = 0, got = 0;
	const FIELDS = 'status,query,countryCode,isp,org,as,mobile,proxy,hosting';
	const put = (r) => {
		if (type(r) !== 'object' || r.status !== 'success' || !length(r.query)) return;
		cache[r.query] = [ now, !!r.proxy, !!r.hosting, !!r.mobile, substr('' + (r.isp || ''), 0, 40), substr('' + (r.org || ''), 0, 40), substr('' + (r.as || ''), 0, 60) ];
		got++;
	};
	const body = TMP_DIR + '/ipq.req', out = TMP_DIR + '/ipq.res';
	let batch_ok = true;
	for (let i = 0; i < length(ask); i += 100) {
		if (time() - IT0 > 45) break;
		const part = slice(ask, i, i + 100);
		fs.writefile(body, sprintf('%J', part));
		asked += length(part);
		if (post_to('http://ip-api.com/batch?fields=' + FIELDS, body, out, 20)) {
			const res = readjson(out);
			if (type(res) === 'array') for (let r in res) put(r);
			else batch_ok = false;
		} else batch_ok = false;
		if (!batch_ok) break;
	}
	/* 批量接口不通时退回单个查询（最多 30 个，ip-api 免费版每分钟 45 次） */
	if (!batch_ok) {
		let n = 0, miss = 0;
		for (let ip in ask) {
			if (n >= 30 || miss >= 3 || time() - IT0 > 60) break;
			if (type(cache[ip]) === 'array' && now - cache[ip][0] < ttl) continue;
			n++;
			const g0 = got;
			if (fetch_to('http://ip-api.com/json/' + ip + '?fields=' + FIELDS, UA_BROWSER, out, 10)) put(readjson(out));
			miss = (got > g0) ? 0 : miss + 1;
		}
	}
	fs.unlink(body);
	fs.unlink(out);
	let used = 0, hit = 0;
	for (let x in need) {
		const c = cache[x.ip];
		if (type(c) !== 'array') continue;
		x.q = ipq_score({ proxy: c[1], hosting: c[2], mobile: c[3], isp: c[4], org: c[5], as: c[6] });
		used++;
	}
	hit = used - got;
	if (got) {
		/* 只留 30 天内、最多 3000 条，免得缓存越写越大 */
		let ks = filter(keys(cache), (k) => type(cache[k]) === 'array' && now - cache[k][0] < 30 * 86400);
		if (length(ks) > 3000) ks = slice(sort(ks, (a, b) => cache[b][0] - cache[a][0]), 0, 3000);
		let nc = {};
		for (let k in ks) nc[k] = cache[k];
		save_cache('ipq.json', nc);
	}
	log(sprintf('本机纯净度检测（ip-api，%s）：%d 个服务器有了纯净度（新查 %d、缓存 %d）%s', (IPQ_MODE === 'always') ? '全部重测' : '只补缺的',
		used, got, (hit > 0) ? hit : 0, (asked && !got) ? '；ip-api 没有回应，这次没有纯净度的服务器按其它指标排' : ''));
}

function clean_v(x, fb) {
	return (x.q && x.q.clean !== null) ? x.q.clean : fb;
}
function is_mail(x) {
	return MAIL_PORTS['' + (x.p.port || '')] ? 1 : 0;
}
function sort_nodes(list, mode, fb) {
	const ping_v = (x) => x.ping > 0 ? x.ping : 99999;
	const keys = {
		speed: [ (a, b) => b.speed - a.speed, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ],
		ping: [ (a, b) => ping_v(a) - ping_v(b), (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => b.score - a.score ],
		score: [ (a, b) => b.score - a.score, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.speed - a.speed ],
		clean: [ (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => is_mail(a) - is_mail(b), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ]
	}[mode] || [];
	return sort([ ...list ], (a, b) => {
		for (let f in keys) {
			const d = f(a, b);
			if (d) return d < 0 ? -1 : 1;
		}
		return 0;
	});
}

function select_nodes(pool) {
	let out = [], seen_ip = {}, seen_ep = {};
	const strict = (s) => {
		if (!CLEAN) return true;
		return !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50);
	};
	const append = (target, list, limit) => {
		for (let s in list) {
			if (length(target) >= limit) break;
			const ep = s.p.host + ':' + (s.p.port || '1194');
			if ((length(s.ip) && seen_ip[s.ip]) || seen_ep[ep]) continue;
			if (length(s.ip)) seen_ip[s.ip] = 1;
			seen_ep[ep] = 1;
			push(target, s);
		}
	};
	const fill = (target, limit, in_cc, has_cc) => {
		append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 50 && s.uptime >= 1800000 &&
			s.speed >= (MIN_SPEED > 10 ? MIN_SPEED : 10) * 1000000 && s.ping > 0 && s.ping <= 150), SORT, -1), limit);
		if (length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 80 &&
				(MIN_SPEED <= 0 || s.speed >= MIN_SPEED * 1000000)), SORT, -1), limit);
		if (has_cc && length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && !(s.q && s.q.clean !== null && s.q.clean < 30)), SORT, 40), limit);
	};
	if (length(CC_LIST) > 1) {
		const per = int((N + length(CC_LIST) - 1) / length(CC_LIST)) || 1;
		let lists = [];
		for (let c in CC_LIST) {
			let l = [];
			fill(l, per, (s) => s.cc === c, true);
			push(lists, l);
		}
		/* 按国家轮流取：JP, KR, JP, KR … */
		for (let k = 0; k < per && length(out) < N; k++)
			for (let l in lists)
				if (k < length(l) && length(out) < N) push(out, l[k]);
	} else {
		const ccs = {};
		for (let c in CC_LIST) ccs[c] = 1;
		fill(out, N, (s) => !length(CC_LIST) || ccs[s.cc], length(CC_LIST) > 0);
	}
	/* 所选国家凑不够时，用全球纯净节点、再用任意 TCP 节点补位（与 fusion worker 相同） */
	if (length(out) < N)
		append(out, sort_nodes(filter(pool, (s) => !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)), 'clean', -1), N);
	if (length(out) < N)
		append(out, sort_nodes(pool, 'clean', 50), N);
	return out;
}

/* 榜单模式：和 boat 网页一样，按单一指标排序（同分保持列表原顺序），只按国家/纯净开关过滤；
 * OpenVPN UDP 节点没法套 CF 前置（前置只转 TCP），在 take_server 里已经去掉 */
/* 稳定榜：运行时长（封顶 30 天）45% + 纯净度 35% + 速度（封顶 500Mbps）20%，在线人数超过 150 的按比例扣分。
 * VPNGate 的 uptime 是这台服务器这次连续运行了多久（毫秒），是“会不会突然下线”最直接的指标。 */
function stable_score(x) {
	const up = x.uptime / 86400000, sp = x.speed / 1000000, cl = clean_v(x, 50);
	let v = 45 * (up > 30 ? 1 : up / 30) + 35 * (cl / 100) + 20 * (sp > 500 ? 1 : sp / 500);
	if (x.sessions > 150 && x.sessions < 999) v -= (x.sessions - 150) / 20;
	return v;
}
function stable_list(pool) {
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pass = (x, up) => (!length(CC_LIST) || ccs[x.cc]) &&
		(!CLEAN || !!(x.q && !x.q.proxy && !x.q.hosting && x.q.clean !== null && x.q.clean >= 50)) &&
		x.uptime >= up * 86400000 && x.speed >= 20000000 && clean_v(x, 50) >= MIN_CLEAN;
	let l = filter(pool, (x) => pass(x, MIN_UP_DAYS));
	/* 满足天数的不够 n 个时放宽到 1 天，再不够就不限天数（仍按综合分排） */
	if (length(l) < N) l = filter(pool, (x) => pass(x, MIN_UP_DAYS > 1 ? 1 : 0));
	if (length(l) < N) l = filter(pool, (x) => pass(x, 0));
	for (let x in l) x.st = stable_score(x);
	l = sort(l, (a, b) => (b.st - a.st) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {}, net = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		const m = match(x.ip || '', /^([0-9]+\.[0-9]+\.[0-9]+)\./);
		const n24 = m ? m[1] : x.ip;
		if (length(n24) && (net[n24] || 0) >= PER24) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		if (length(n24)) net[n24] = (net[n24] || 0) + 1;
		push(out, x);
	}
	return out;
}

function rank_list(pool, key) {
	if (key === 'stable')
		return stable_list(pool);
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	let l = filter(pool, (s) => (!length(CC_LIST) || ccs[s.cc]) &&
		(!CLEAN || !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)));
	const v = (x) => (key === 'clean') ? clean_v(x, 0) : ((key === 'ping') ? (x.ping > 0 ? -x.ping : -99999) : (+x[key] || 0));
	l = sort(l, (a, b) => (v(b) - v(a)) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		push(out, x);
	}
	return out;
}

function pem_lines(v) {
	if (!v) return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => replace(trim(l), /[[:cntrl:]]/g, '')), (l) => length(l));
}
function flag(cc) {
	if (!match(cc || '', /^[A-Z][A-Z]$/)) return '🌐';
	return chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 0) - 65) + chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 1) - 65);
}

function build_endpoint(s, ranks) {
	const p = s.p;
	const port = int(match('' + (p.port || ''), /[0-9]+/)?.[0] || 0);
	if (port < 1 || port > 65535) return null;
	const ca = pem_lines(p.ca);
	if (!length(ca)) return null;
	const fallback = substr(trim(p.cipher || ''), 0, 40) || 'AES-128-CBC';
	let ciphers = [], seen = {};
	for (let c in [ ...(p.data_ciphers || []), fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
		c = substr(trim(c), 0, 40);
		if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
	}
	let tls = { certificate: ca, certificate_profile: 'legacy', remote_certificate_tls: (p.remote_cert_tls === 'server') ? 'server' : 'none' };
	const cert = pem_lines(p.cert), key = pem_lines(p.key), tc = pem_lines(p.tls_crypt), ta = pem_lines(p.tls_auth);
	if (length(cert)) tls.client_certificate = cert;
	if (length(key)) tls.client_key = key;
	if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
	else if (length(ta)) {
		tls.control_wrap = { type: 'tls_auth', key: ta };
		const kd = lc(trim(p.key_direction || ''));
		if (kd === '0' || kd === 'server') tls.control_wrap.direction = 'server';
		else if (kd === '1' || kd === 'client') tls.control_wrap.direction = 'client';
	}
	const cs = clean_v(s, null);
	const place = COUNTRY_CN[s.cc] || s.country || s.cc || '未知';
	const kind = (cs !== null && cs >= 50 && s.q && !s.q.proxy && !s.q.hosting) ? '纯净住宅' : 'VPNGate';
	const ctag = (cs === null) ? '纯净未知' : sprintf('纯净%d', int(cs));
	const name = uniq_tag(length(ranks) ?
		sprintf('%s %s %s-%s [%s]', join(' ', ranks), flag(s.cc), place, kind, ctag) :
		sprintf('%s %s-%s [%s]', flag(s.cc), place, kind, ctag));
	let ep = {
		type: 'openvpn-client', tag: name, mode: 'tls', network: 'tcp',
		server: p.host, server_port: port, detour: GROUP_CF,
		on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
		data_ciphers: ciphers, data_ciphers_fallback: fallback,
		auth: substr(trim(p.auth || ''), 0, 24) || 'SHA1',
		tls: tls
	};
	if (p.comp_lzo) {
		const c = lc(substr(trim(p.comp_lzo), 0, 16));
		ep.compression_lzo = (c in [ 'none', 'no', 'yes', 'adaptive', 'asym', 'disabled', 'off' ]) ? c : 'yes';
	}
	const mtu = int(p.mtu || 0), ping = int(p.ping || 0), pr = int(p.ping_restart || 0);
	if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
	if (ping > 0 && ping <= 3600) ep.ping_interval = ping + 's';
	if (pr > 0 && pr <= 86400) ep.ping_restart = pr + 's';
	return ep;
}

let endpoints = [];
{
	let pool = [], src = null;
	const tmp = TMP_DIR + '/vg.dat';
	if (length(VG_BASE) && fetch_to(VG_BASE + '/api/servers', UA_BROWSER, tmp, 45) && load_vg_json(tmp, pool) && length(pool))
		src = 'worker';
	if (!src) {
		pool = [];
		if (fetch_to(VG_CSV, UA_BROWSER, tmp, 60) && load_vg_csv(tmp, pool) && length(pool))
			src = 'vpngate.net';
	}
	fs.unlink(tmp);
	if (src) {
		log(sprintf('VPNGate 列表来自 %s：可用 TCP 配置 %d 个', src, length(pool)));
		try { ipq_profile(pool); } catch (e) { log('本机纯净度检测出错，跳过：' + e); }
		/* HP_CHAIN_MAXRISK：最高风险值（没有纯净度数据的 vpngate.net 列表不过滤） */
		if (MAX_RISK >= 0) {
			const risk = (x) => !x.q ? null : ((x.q.risk !== null) ? x.q.risk : ((x.q.clean !== null) ? 100 - x.q.clean : null));
			const kept = filter(pool, (x) => risk(x) === null || risk(x) <= MAX_RISK);
			if (length(kept)) {
				log(sprintf('最高风险 %d：留下 %d 个（去掉 %d 个）', MAX_RISK, length(kept), length(pool) - length(kept)));
				pool = kept;
				for (let i = 0; i < length(pool); i++) pool[i].idx = i;
			} else
				log(sprintf('最高风险 %d：一个都不剩，忽略这个条件', MAX_RISK));
		}
		if (SMART) {
			for (let s in select_nodes(pool)) {
				const ep = build_endpoint(s, null);
				if (ep) push(endpoints, ep);
			}
		} else {
			/* 两份（或多份）榜单合并：同一台服务器只建一个端点，名字里列出它在各榜的名次 */
			const icon = { clean: '🧼', speed: '⚡', ping: '📶', score: '🏆', stable: '🛡', uptime: '⏱' };
			let order = [], ranks = {};
			for (let k in LISTS) {
				let r = 1;
				for (let x in rank_list(pool, k)) {
					if (!ranks[x.idx]) { ranks[x.idx] = []; push(order, x); }
					push(ranks[x.idx], sprintf('%s%s#%d', icon[k], RANK_KEYS[k], r++));
				}
			}
			for (let x in order) {
				const ep = build_endpoint(x, ranks[x.idx]);
				if (ep) push(endpoints, ep);
			}
			log(sprintf('榜单 %s：每份前 %d 名，合并去重后 %d 个落地', join('+', LISTS), N, length(endpoints)));
		}
		pool = null;
		if (length(endpoints)) save_cache('vg.json', { key: sprintf('%J', [ LISTS, CC_LIST, N, CLEAN, MIN_SPEED, SORT, MIN_UP_DAYS, PER24, MIN_CLEAN ]), list: endpoints });
	}
	if (!length(endpoints)) {
		const c = readjson(CACHE_DIR + '/vg.json');
		if (type(c) === 'object' && length(c.list)) {
			endpoints = c.list;
			for (let e in endpoints) used[e.tag] = 1;
			log(sprintf('VPNGate 列表下载失败，沿用上次的 %d 个落地节点', length(endpoints)));
		} else
			log('VPNGate 列表下载失败，且没有缓存（boat worker 和 vpngate.net 在国内都要走代理：请确认 HomeProxy 正在运行、主节点可用，再点更新）');
	}
}

if (!length(endpoints) && !length(front_outbounds)) {
	log('前置和落地全部失败，不输出订阅（HomeProxy 会保留现有节点）');
	exit(1);
}

let ep_tags = map(endpoints, (e) => e.tag);
let outbounds = [ ...front_outbounds ];
if (length(front_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_CF, outbounds: front_tags, url: 'https://cp.cloudflare.com/generate_204', interval: '30m', idle_timeout: '60m', tolerance: 80 });
else
	for (let e in endpoints) delete e.detour;
if (length(ep_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_VG, outbounds: ep_tags, url: 'https://www.google.com/generate_204', interval: '30m', idle_timeout: '60m', tolerance: 150 });
push(outbounds, { type: 'selector', tag: 'PROXY', outbounds: filter([ length(ep_tags) ? GROUP_VG : null, length(front_tags) ? GROUP_CF : null ], (x) => x) });
push(outbounds, { type: 'direct', tag: 'direct' });

const s = sprintf('%J', { outbounds: outbounds, endpoints: endpoints });
fs.writefile(OUT + '.tmp', s);
fs.rename(OUT + '.tmp', OUT);
log(sprintf('已生成：前置 %d 个，落地 %d 个 → %s', length(front_tags), length(ep_tags), OUT));
exit(0);
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_deferred_restart.sh <<'__HP_EOF__'
#!/bin/sh
# HP_DEFER_RESTART: one HomeProxy restart after a batch of subscription updates.
# If the regenerated client config is byte-identical to the running one (changed nodes are not
# used by the main node / groups / rules), HomeProxy is not restarted at all: no network drop.
RUN_DIR=/var/run/homeproxy
PENDING="$RUN_DIR/subscription-update.restart-pending"
LOG="$RUN_DIR/homeproxy.log"
C="$RUN_DIR/hiddify-core-c.json"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [SUBSCRIBE] $*" >> "$LOG"; }
RS="$RUN_DIR/subscription-update-restart.status"
[ -f "$PENDING" ] || exit 0
printf 'running\n正在统一应用订阅变更…\n' > "$RS"
rm -f "$PENDING"
if ubus call service list '{"name":"homeproxy"}' 2>/dev/null | grep -q '"running": true' && [ -s "$C" ]; then
  cp -p "$C" "$C.hp-prev"
  if ucode -S /etc/homeproxy/scripts/generate_client.uc 2>>"$LOG" && [ -s "$C" ] && cmp -s "$C" "$C.hp-prev"; then
    rm -f "$C.hp-prev"
    log 'Subscription changes do not affect the running configuration; HomeProxy was not restarted.'
    printf 'done\n订阅变化没有影响正在使用的配置，HomeProxy 未重启（没有断网）\n' > "$RS"
    exit 0
  fi
  rm -f "$C.hp-prev"
fi
log 'Restarting service once for all queued subscription updates...'
printf 'running\n正在统一应用订阅变更（只是节点变了就让核心原地热重载，不重启）…\n' > "$RS"
# HP_HOT_RELOAD：走 reload——运行配置没变不重启，只有节点 / 出站变了核心原地热重载，其它变化才完整重启
/etc/init.d/homeproxy reload
log 'HomeProxy restarted after subscription updates.'
printf 'done\n全部订阅已更新并统一应用一次（只是节点变了时核心原地热重载，不断网）\n' > "$RS"
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_guard.sh <<'__HP_EOF__'
#!/bin/sh
# HP_FAILOPEN：HomeProxy 直连保护（国内不断网）
# 每 10 秒直接问 hiddify-core 的 DNS 一个国内域名（随机 baidu.com 子域名，绕开缓存）。
# 核心卡死 / 崩溃 / 启动太慢时连续答不上 → 暂时撤掉 HomeProxy 的防火墙接管和 DNS 转发，
# 全屋回到“没开 HomeProxy”的状态：国内照常上网，只有外网不通；核心恢复后自动切回代理。
# 节点不通但核心正常时不会触发（国内域名走国内 DNS、国内 IP 直连，本来就不受影响）。
DNSMASQ_DIR="$1"
RUN_DIR='/var/run/homeproxy'
LOG="$RUN_DIR/homeproxy.log"
ST="$RUN_DIR/failopen"
STC="$RUN_DIR/failclosed"
FMODE=$(uci -q get homeproxy.config.hp_fail_mode); [ "$FMODE" = "closed" ] || FMODE=open
PORT=$(uci -q get homeproxy.infra.dns_port); PORT=${PORT:-5333}
FAILN=3
OKN=2
# HP_EP_PICK：核心正常运行 3 分钟后，每分钟记一次隧道节点测速结果；主节点组全部测不通时自动换一批（最多每 15 分钟一次）
ROTATE=$(uci -q get homeproxy.config.hp_tunnel_rotate); ROTATE=${ROTATE:-1}
HEALTH_UC=/etc/homeproxy/scripts/hp_tunnel_health.uc

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [GUARD] $*" >> "$LOG"; }

echo $$ > "$RUN_DIR/hp-guard.pid"
# HP_TUN_SCAN：每日凌晨测速的计划任务（升级固件保留旧 crontab 时会丢，这里补上）
if [ -f /etc/homeproxy/scripts/hp_tunnel_scan.sh ] && ! grep -Fq '#hp-tunscan' /etc/crontabs/root 2>/dev/null; then
	echo '0 4 * * * /bin/sh /etc/homeproxy/scripts/hp_tunnel_scan.sh #hp-tunscan' >> /etc/crontabs/root
	/etc/init.d/cron restart >/dev/null 2>&1
fi
N=0

probe() {
	N=$((N + 1))
	out="$RUN_DIR/hp-guard.probe"
	nslookup "hpchk$(date +%s)$$$N.baidu.com" "127.0.0.1:$PORT" > "$out" 2>&1 &
	p=$!
	( sleep 4; kill "$p" 2>/dev/null ) >/dev/null 2>&1 &
	k=$!
	wait "$p" 2>/dev/null
	kill "$k" 2>/dev/null
	grep -q 'NXDOMAIN\|^Name:' "$out" 2>/dev/null
}

stopping() { [ -e "$RUN_DIR/hp-guard.stop" ] || [ ! -e "$RUN_DIR/hiddify-core-c.json" ]; }

# 测速临时核心变成孤儿（测速脚本被意外杀掉）时清掉：它和正在跑的核心抢内存，核心加载会慢到两分钟
reap_scan() {
	sp=$(cat /var/run/hp-tunnel-scan.lock/pid 2>/dev/null)
	[ -n "$sp" ] && kill -0 "$sp" 2>/dev/null && return 0
	for p in $(pidof hiddify-core 2>/dev/null); do
		grep -q '/tmp/hp-scan/' "/proc/$p/cmdline" 2>/dev/null || continue
		kill "$p" 2>/dev/null && log "清掉测速留下的孤儿临时核心（PID $p，它一直占着内存，会拖慢核心启动）。"
	done
	# 测速进程已经没了但锁还在（会让以后每天的测速都“跳过”）：锁建立超过 2 分钟才清，避开刚开始测速的那一瞬间
	[ -n "$(find /var/run/hp-tunnel-scan.lock -maxdepth 0 -mmin +2 2>/dev/null)" ] && rm -rf /var/run/hp-tunnel-scan.lock /tmp/hp-scan
	return 0
}

# 启动计时：核心的 Clash API 端口开始监听 = 核心程序加载完、sing-box 启动完成（之后才轮到 DNS）
api_up() {
	ap=$(grep -o '"external_controller": *"[^"]*"' "$RUN_DIR/hiddify-core-c.json" 2>/dev/null | head -n 1 | sed 's/.*:\([0-9][0-9]*\)"$/\1/')
	[ -n "$ap" ] || return 1
	awk -v p=":$(printf '%04X' "$ap")" '$4 == "0A" && substr($2, length($2) - 4) == p { f = 1 } END { exit !f }' /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

failopen() {
	stopping && return 1
	mkdir -p "$ST"
	if [ -s "$RUN_DIR/fw4_post.nft" ]; then
		cp "$RUN_DIR/fw4_post.nft" "$ST/fw4_post.nft" && : > "$RUN_DIR/fw4_post.nft"
	fi
	for f in redirect-dns.conf proxy_list.conf node_sets.conf; do
		[ -e "$DNSMASQ_DIR/$f" ] && mv "$DNSMASQ_DIR/$f" "$ST/$f"
	done
	date +%s > "$ST/since"
	fw4 reload >/dev/null 2>&1
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	log "$1 → 已切到直连保护：国内照常上网，外网暂时不通；核心恢复后自动切回代理。"
}

# HP_FAILCLOSED：国内直连版 dnsmasq 配置（只用配置里的国内 DNS 纯 IP 条目）
hp_cn_dns_conf_guard() {
	local s ips=""
	for s in $(uci -q get homeproxy.dns.china_dns_server 2>/dev/null); do
		case "$s" in *[!0-9a-fA-F.:]*) continue ;; esac
		ips="$ips $s"
	done
	[ -n "$ips" ] || ips=" 223.5.5.5 119.29.29.29 180.76.76.76"
	{
		echo "# HP_FAILCLOSED: domestic-only DNS while the core is unavailable (auto-restored on recovery)"
		echo "no-resolv"
		for s in $ips; do echo "server=$s"; done
	} > "$1"
}

# HP_FAILCLOSED：核心故障时不撤防火墙接管（被接管的外网流量到不了核心就被拒绝），只把 DNS 换成国内直连版
failclose() {
	stopping && return 1
	mkdir -p "$STC"
	if [ -e "$DNSMASQ_DIR/redirect-dns.conf" ] && grep -Eq "127\.0\.0\.1[# ]$PORT" "$DNSMASQ_DIR/redirect-dns.conf" 2>/dev/null; then
		cp "$DNSMASQ_DIR/redirect-dns.conf" "$STC/redirect-dns.conf"
		hp_cn_dns_conf_guard "$DNSMASQ_DIR/redirect-dns.conf"
		/etc/init.d/dnsmasq restart >/dev/null 2>&1
	else
		log "redirect-dns.conf 不像是指向核心 DNS 的配置，保险起见不改它（防火墙接管还在，外网流量照样出不去，只是 DNS 也跟着等核心）。"
	fi
	date +%s > "$STC/since"
	log "$1 → 已切到断网保护（fail-closed）：防火墙接管保留，外网绝不直连；DNS 只走国内服务器。核心恢复后自动切回。"
}

failenter() {
	if [ "$FMODE" = "closed" ]; then failclose "$1"; else failopen "$1"; fi
}

restore() {
	stopping && { rm -rf "$ST" "$STC"; return 1; }
	if [ -d "$STC" ]; then
		local isboot= s tnow
		[ -f "$STC/boot" ] && isboot=1
		s=$(cat "$STC/since" 2>/dev/null); tnow=$(date +%s)
		if [ -s "$STC/redirect-dns.conf" ]; then
			cat "$STC/redirect-dns.conf" > "$DNSMASQ_DIR/redirect-dns.conf"
			/etc/init.d/dnsmasq restart >/dev/null 2>&1
		fi
		rm -rf "$STC"
		if [ -n "$isboot" ]; then
			log "hiddify-core 就绪（核心初始化 $((tnow - ${s:-$tnow})) 秒，期间防火墙接管一直在、外网零直连，DNS 走国内服务器）→ 开始代理。"
		else
			log "hiddify-core 恢复响应 → 已切回代理（断网保护持续 $((tnow - ${s:-$tnow})) 秒，期间外网零直连）。"
		fi
		return 0
	fi
	isboot=; [ -f "$ST/boot" ] && isboot=1
	tnow=$(date +%s); ta=$(cat "$ST/t_api" 2>/dev/null)
	[ -s "$ST/fw4_post.nft" ] && cat "$ST/fw4_post.nft" > "$RUN_DIR/fw4_post.nft"
	if [ -d "$DNSMASQ_DIR" ]; then
		for f in redirect-dns.conf proxy_list.conf node_sets.conf; do
			[ -e "$ST/$f" ] && mv "$ST/$f" "$DNSMASQ_DIR/$f"
		done
	fi
	s=$(cat "$ST/since" 2>/dev/null); rm -rf "$ST"
	fw4 reload >/dev/null 2>&1
	/etc/init.d/dnsmasq restart >/dev/null 2>&1
	if [ -n "$isboot" ]; then
		s=${s:-$tnow}; det=
		if [ -n "$ta" ]; then
			det="：核心程序加载 + sing-box 启动 $((ta - s)) 秒，之后等 DNS 可用 $((tnow - ta)) 秒"
			if [ $((ta - s)) -ge 20 ]; then det="$det（慢在核心程序本身）"; elif [ $((tnow - ta)) -ge 20 ]; then det="$det（慢在核心启动后的 DNS）"; fi
		fi
		cp=$(pidof hiddify-core 2>/dev/null | cut -d' ' -f1)
		mf=; [ -n "$cp" ] && mf=$(awk '{ print $12 }' "/proc/$cp/stat" 2>/dev/null)
		mi=$(awk '/^MemAvailable:/ { a = int($2 / 1024) } /^SwapTotal:/ { t = $2 } /^SwapFree:/ { f = $2 } END { printf "可用内存 %dMB", a; if (t) printf "，交换区已用 %dMB", (t - f) / 1024 }' /proc/meminfo)
		log "hiddify-core 就绪（核心初始化 $((tnow - s)) 秒，期间全屋直连${det}；${mf:+核心读盘缺页 $mf 次，}$mi）→ 防火墙接管和 DNS 转发一次性生效，开始代理。"
	elif [ -n "$s" ]; then
		log "hiddify-core 恢复响应 → 已切回代理（直连保护持续 $(( $(date +%s) - s )) 秒）。"
	else
		log "hiddify-core 恢复响应 → 已切回代理。"
	fi
}

tunnel_health() {
	[ -f "$HEALTH_UC" ] || return 0
	ucode -S "$HEALTH_UC" 2>/dev/null | while IFS= read -r line; do
		case "$line" in
		'LOG '*) log "${line#LOG }" ;;
		ROTATE)
			[ "$ROTATE" = 1 ] || continue
			last=$(cat "$RUN_DIR/hp-rotate.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge 900 ] || continue
			echo "$now" > "$RUN_DIR/hp-rotate.last"
			log '主节点组里的节点全部测不通（外网本来就不通），自动换下一批隧道节点并重新应用 HomeProxy（核心原地热重载）；期间国内照常（uci set homeproxy.config.hp_tunnel_rotate=0 可关闭）。'
			( sleep 2; /etc/init.d/homeproxy reload ) >/dev/null 2>&1 </dev/null &
			;;
		# HP_OVPN_REFILL：OpenVPN 自动测速组测得通的太少 → 换一批 / 重新拉订阅（面板：路由设置 → OpenVPN 节点自动补充）
		'OVPN_ROTATE '*)
			set -- ${line#OVPN_ROTATE }
			last=$(cat "$RUN_DIR/hp-ovpn-rotate.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge 900 ] || continue
			echo "$now" > "$RUN_DIR/hp-ovpn-rotate.last"
			log "OpenVPN 自动测速组只有 $1/$2 个测得通，换上还没用过的 OpenVPN 节点（还有 $3 个可换），核心原地热重载，国内不受影响。"
			( sleep 2; /etc/init.d/homeproxy reload ) >/dev/null 2>&1 </dev/null &
			;;
		'OVPN_RESUB '*)
			set -- ${line#OVPN_RESUB }
			ok=$1; tot=$2; shift 2
			iv=$(uci -q get homeproxy.config.hp_ovpn_refill_interval); case "$iv" in ''|*[!0-9]*) iv=60 ;; esac
			[ "$iv" -lt 10 ] && iv=10
			last=$(cat "$RUN_DIR/hp-ovpn-resub.last" 2>/dev/null || echo 0)
			now=$(date +%s)
			[ $((now - last)) -ge $((iv * 60)) ] || continue
			echo "$now" > "$RUN_DIR/hp-ovpn-resub.last"
			log "OpenVPN 自动测速组只有 $ok/$tot 个测得通，也没有别的 OpenVPN 节点可换 → 重新拉取它们所在的订阅（$# 个）换新服务器；更新完自动应用（节点变了核心热重载，不断网）。最短间隔 $iv 分钟。"
			# HP_CHAIN_REFILL_CACHE：告诉本地双跳订阅生成器这次是自动补充——前置沿用缓存，只重新拉 VPNGate 列表（少请求前置订阅）
			if [ "$(uci -q get homeproxy.config.hp_ovpn_refill_cache)" != 0 ]; then
				for h in "$@"; do echo "$h"; done >> "$RUN_DIR/hp-chain-refill.list"
			fi
			for h in "$@"; do
				/etc/homeproxy/scripts/start_subscription_update.sh "$h" >/dev/null 2>&1 </dev/null || log "订阅 $h 排队更新失败。"
			done
			;;
		esac
	done
}

mode=normal
[ -d "$ST" ] && mode=failopen
[ -d "$STC" ] && mode=failopen
up=0
last_h=0
boot=1
fails=0
oks=0
sleep 3
reap_scan
tick=0
while :; do
	tick=$((tick + 1)); [ $((tick % 6)) -eq 0 ] && reap_scan
	if stopping; then
		sleep 5
		continue
	fi
	[ -f "$ST/boot" ] && [ ! -f "$ST/t_api" ] && api_up && date +%s > "$ST/t_api"
	if probe; then
		fails=0
		oks=$((oks + 1))
		boot=0
		dead_logged=
		if [ "$mode" = failopen ] && { [ "$oks" -ge "$OKN" ] || [ -f "$ST/boot" ]; }; then
			restore && mode=normal
		fi
		now=$(date +%s)
		[ "$up" = 0 ] && up=$now
		if [ "$mode" = normal ] && [ $((now - up)) -ge 300 ] && [ $((now - last_h)) -ge 300 ]; then
			last_h=$now
			tunnel_health
		fi
	else
		oks=0
		up=0
		fails=$((fails + 1))
		if [ "$mode" = normal ]; then
			if [ "$boot" = 1 ]; then
				failenter 'hiddify-core 启动中，DNS 还没就绪' && mode=failopen
			elif [ "$fails" -ge "$FAILN" ]; then
				failenter "hiddify-core 的 DNS 连续 $fails 次无响应（核心卡住 / 崩溃 / 内存不足）" && mode=failopen
			fi
		fi
		# 核心进程没了（配置错误 / 崩溃 / 内存不足被杀）：把核心自己报的错误记下来，只记一次
		if [ "$fails" -ge 2 ] && [ -z "$dead_logged" ] && ! pidof hiddify-core >/dev/null 2>&1; then
			dead_logged=1
			why=$(grep -i 'fatal\|panic\|error' "$RUN_DIR/hiddify-core-c.log" 2>/dev/null | tail -n 2 | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-220 | tr '\n' ' ')
			oom=$( (logread 2>/dev/null; dmesg 2>/dev/null) | grep -i 'out of memory\|oom-kill' | grep -i hiddify | tail -n 1 | cut -c1-120)
			log "hiddify-core 没在运行：${why:-核心日志里没有错误信息}${oom:+；内核：$oom}（排查：sh /tmp/hp-net.sh；手动检查配置：hiddify-core parse /var/run/homeproxy/hiddify-core-c.json）"
		fi
	fi
	# 启动阶段每 2 秒问一次（核心一就绪就接管）；直连保护中 5 秒；平时 10 秒
	if [ "$mode" = failopen ] && [ -f "$ST/boot" ]; then sleep 2; elif [ "$mode" = failopen ]; then sleep 5; else sleep 10; fi
done
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_node_sets.uc <<'__HP_EOF__'
#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * HP_NODE_DOMAIN_SETS_V1: node host names resolve into the wan_proxy nft sets.
 * A node domain can point at an address inside a China CIDR. The dnsmasq
 * nftset lines printed here put the resolved address into
 * homeproxy_wan_proxy_addr_v4/v6; that rule runs before the mainland return in
 * every chain, so the node itself is always proxied.
 *
 * Only nftset lines are emitted, never a server= line: the node domain must not
 * be sent to the core's own DNS, because that would need the node to be up
 * already. Literal node addresses are handled by firewall_post.ut.
 */

'use strict';

import { cursor } from 'uci';

const uci = cursor();
const config = 'homeproxy';
uci.load(config);

const v6 = uci.get(config, 'config', 'ipv6_support') === '1';

function hp_host(value) {
	if (type(value) !== 'string')
		return null;
	let host = trim(value);
	if (length(host) > 1 && substr(host, 0, 1) === '[') {
		let end = index(host, ']');
		if (end < 0)
			return null;
		host = substr(host, 1, end - 1);
	}
	else if (match(host, /^[^:]+:[0-9]+$/)) {
		host = substr(host, 0, index(host, ':'));
	}
	host = lc(trim(host));
	while (length(host) && substr(host, length(host) - 1) === '.')
		host = substr(host, 0, length(host) - 1);
	/* literal addresses are handled by firewall_post.ut */
	if (!length(host) || iptoarr(host))
		return null;
	if (length(host) > 253 || index(host, '.') < 0)
		return null;
	if (!match(host, /^[a-z0-9_][a-z0-9_.-]*$/) || match(host, /^[.-]|\.\.|[-.]\.|\.-/))
		return null;
	return host;
}

const seen = {}, hosts = [];

function hp_add(value) {
	let host = hp_host(value);
	if (!host || seen[host])
		return;
	seen[host] = true;
	push(hosts, host);
}

uci.foreach(config, 'node', function (node) {
	if (type(node.type) !== 'string' || !length(trim(node.type)))
		return;
	hp_add(node.address);
	/* sing-box JSON nodes keep the server inside masque_json */
	if (length(node.masque_json)) {
		let obj = null;
		try { obj = json(node.masque_json); } catch (e) { obj = null; }
		if (obj && type(obj) === 'object')
			hp_add(obj.server);
	}
});

for (let host in sort(hosts))
	printf('nftset=/%s/4#inet#fw4#homeproxy_wan_proxy_addr_v4%s\n', host,
		v6 ? ',6#inet#fw4#homeproxy_wan_proxy_addr_v6' : '');
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_tunnel_health.uc <<'__HP_EOF__'
#!/usr/bin/ucode
/* HP_EP_PICK：从 Clash API 读隧道节点的测速结果，记到 /etc/homeproxy/tunnel-health.json（只在状态变化时写）。
 * 输出给 hp_guard.sh：  LOG <文字>    以及主节点组全部测不通且还有没试过的隧道节点时  ROTATE */
'use strict';
import { readfile, writefile, popen } from 'fs';

const RUN_DIR = '/var/run/homeproxy', HFILE = '/etc/homeproxy/tunnel-health.json';
function rjson(p) { try { const j = json(readfile(p) || ''); return (type(j) === 'object') ? j : null; } catch (e) { return null; } }

const st = rjson(RUN_DIR + '/hp-tunnels.json');
const cfg = rjson(RUN_DIR + '/hiddify-core-c.json');
if (!st || !cfg)
	exit(0);
const api = (cfg.experimental && cfg.experimental.clash_api) || {};
if (!api.external_controller)
	exit(0);
const secret = '' + (api.secret || '');
if (match(secret, /['\\]/))
	exit(0);
const fh = popen(sprintf("wget -q -t 1 -T 5 -O - %s 'http://%s/proxies' 2>/dev/null",
	length(secret) ? sprintf("--header 'Authorization: Bearer %s'", secret) : '', api.external_controller), 'r');
if (!fh)
	exit(0);
const body = fh.read('all');
fh.close();
let px;
try { px = json(body); } catch (e) { exit(0); }
px = (type(px) === 'object') ? px.proxies : null;
if (type(px) !== 'object')
	exit(0);

function alive(p) {
	const h = (type(p) === 'object') ? p.history : null;
	/* HP_DELAY_65535：hiddify-core 测不通时记 65535（不是 0），不能当成测得通 */
	return (type(h) === 'array' && length(h) && +h[length(h) - 1].delay > 0 && +h[length(h) - 1].delay < 60000) ? +h[length(h) - 1].delay : 0;
}

/* HP_TUN_FAILN：连续几次测不通才记为不通（面板：路由设置 → 隧道节点连续几次测不通才算不通，默认 2；1 = 一次就算） */
function uopt(o) {
	const f = popen(sprintf('uci -q get homeproxy.config.%s', o), 'r');
	if (!f) return null;
	const v = trim(f.read('all') || '');
	f.close();
	return length(v) ? v : null;
}
const failn = (() => {
	const v = uopt('hp_tunnel_fail_n');
	return (match('' + (v || ''), /^[0-9]+$/) && +v >= 1 && +v <= 10) ? +v : 2;
})();
const health = rjson(HFILE) || {};
const now = time();
let changed = false;
const fps = (type(st.keys) === 'object') ? st.keys : {};
for (let tag, id in st.tags) {
	if (type(px[tag]) !== 'object')
		continue;
	const d = alive(px[tag]);
	const fp = fps[id];
	let old = health[id] || {};
	if (length(fp) && length(old.k) && old.k !== fp)
		old = {};	/* 同一个 ID 已经换成别的服务器：旧记录作废 */
	if (d) {
		const dd = (+old.d || 0) - d;
		if (old.s !== 'good' || dd > 300 || dd < -300 || +old.f) {
			if (old.s !== 'good')
				print(sprintf('LOG 隧道节点「%s」测得通（%d ms），以后优先启用。\n', tag, d));
			health[id] = { s: 'good', d: d, t: now, loc: old.loc, k: fp };
			changed = true;
		}
	} else if (old.s === 'bad') {
		if (now - (+old.t || 0) > 86400) {
			print(sprintf('LOG 隧道节点「%s」测不通，下次生成配置时排到最后、换别的节点。\n', tag));
			health[id] = { s: 'bad', t: now, k: fp };
			changed = true;
		}
	} else {
		const f = (+old.f || 0) + 1;
		if (f >= failn) {
			print(sprintf((failn > 1) ? 'LOG 隧道节点「%s」连续 %d 次测不通，下次生成配置时排到最后、换别的节点。\n' :
				'LOG 隧道节点「%s」测不通，下次生成配置时排到最后、换别的节点。\n', tag, f));
			health[id] = { s: 'bad', t: now, k: fp };
		} else {
			/* 还没到连续次数：保留原状态，只记次数（偶尔一次超时不换节点） */
			let r = { ...old };
			r.f = f;
			r.k = fp;
			health[id] = r;
		}
		changed = true;
	}
}
if (changed) {
	/* 删掉已经不存在的节点记录，文件不会越积越大 */
	const ids = {};
	const u = popen("uci -q show homeproxy | sed -n 's/^homeproxy\\.\\([^.=]*\\)=node$/\\1/p'", 'r');
	if (u) { for (let l in split(u.read('all'), '\n')) if (length(l)) ids[l] = true; u.close(); }
	if (length(ids))
		for (let id in keys(health)) if (!ids[id]) delete health[id];
	writefile(HFILE + '.tmp', sprintf('%J', health)) && system(sprintf("mv '%s.tmp' '%s'", HFILE, HFILE));
}

/* 主节点组：全部成员都测不通（外网本来就不通）且还有没试过的隧道节点 → 让 guard 换一批 */
const mo = px['main-out'];
if (type(mo) === 'object' && type(mo.all) === 'array' && length(mo.all) && (+st.spare['主节点自动测速组'] || +st.spare['主节点故障转移组'] || +st.spare['主节点负载均衡组'])) {
	let any = false;
	for (let m in mo.all)
		if (alive(px[m])) { any = true; break; }
	if (!any)
		print('ROTATE\n');
}

/* HP_OVPN_REFILL：分流规则用的「OpenVPN 自动测速组」自动补充（面板：客户端设置 → 路由设置 → OpenVPN 节点自动补充）
 * HP_OVPN_REFILL_V2（保持满员）：满足任一条就补充，不再只看「测得通少于 N 个」：
 *   ① 测得通的少于 hp_ovpn_refill_min（生存线，默认 2；设 0 = 整体只记录不补充，和以前一样）；
 *   ② 组里有已确认测不通的成员（连续失败达到次数才算；只失败过一两次的不算死、也不再堵门）；
 *   ③ 组没满员（成员数 < 隧道节点上限）、成员全测得通、且没有可换的备用节点 → 拉订阅补人。
 *   补充动作：还有没启用过的节点 → OVPN_ROTATE 换一批；没有可换的 → OVPN_RESUB 重新拉订阅。
 *   例外：全组一个都没测过（刚启动 / 刚换过）时不动，等测完再说。冷却时间由 hp_guard.sh 控制。 */
function uget(o) {
	const f = popen(sprintf('uci -q get homeproxy.config.%s', o), 'r');
	if (!f) return null;
	const v = trim(f.read('all') || '');
	f.close();
	return length(v) ? v : null;
}
/* HP_OVPN_GRP_V1：除了原来的「OpenVPN 自动测速组」，家宽 / 视频 / 双跳 等多个测速组也分别检查；
 * 一次只输出一行：有组能换一批就 OVPN_ROTATE（重新生成配置时所有组一起换），否则把各组要重新拉取的订阅合在一行 OVPN_RESUB。 */
let ogroups = [];
if (length(st.ovpn)) push(ogroups, { tag: st.ovpn, where: '分流规则 OpenVPN 自动测速组' });
if (type(st.ovpn_groups) === 'array')
	for (let g in st.ovpn_groups) if (type(g) === 'object' && length(g.tag)) push(ogroups, g);
if (uget('hp_ovpn_refill') !== '0' && length(ogroups)) {
	const mv = uget('hp_ovpn_refill_min');
	const minv = match('' + (mv || ''), /^[0-9]+$/) ? +mv : 2;
	const cv = uget('hp_tunnel_cap');
	const capn = match('' + (cv || ''), /^[0-9]+$/) ? +cv : 3;	/* 0 = 不限：不按满员判断 */
	let rot = null, rsub = null, hs = {};
	for (let G in ogroups) {
		const og = px[G.tag];
		if (!(type(og) === 'object' && type(og.all) === 'array' && length(og.all))) continue;
		let ok = 0, untested = 0, deadn = 0;
		for (let m in og.all) {
			const h = (type(px[m]) === 'object') ? px[m].history : null;
			const hr = length(st.tags[m]) ? health[st.tags[m]] : null;
			if (type(h) !== 'array' || !length(h))
				untested++;
			else if (alive(px[m]))
				ok++;
			else if (type(hr) === 'object' && hr.s !== 'bad' && +hr.f > 0 && +hr.f < failn)
				untested++;	/* 只失败过一两次：还没确认不通，不算死的，也不堵门 */
			else
				deadn++;	/* 已确认测不通 */
		}
		const spare = +st.spare[G.where] || 0;
		let act = false;
		if (minv > 0) {
			if (ok < minv && ok < length(og.all)) act = true;	/* 生存线：测得通太少 */
			if (deadn > 0) act = true;	/* 组里有确认死的：换掉 */
			if (capn > 0 && length(og.all) < capn && !spare && ok === length(og.all)) act = true;	/* 全通但组没满、池子也没货：拉订阅补人 */
		}
		if (ok === 0 && untested === length(og.all)) act = false;	/* 一个都没测过：刚启动 / 刚换过，等测完再说 */
		if (!act) continue;
		if (spare > 0) {
			if (!rot) rot = [ ok, length(og.all), spare ];
			continue;
		}
		for (let m in og.all) {
			const id = st.tags[m];
			if (!length(id) || !match(id, /^[A-Za-z0-9_]+$/)) continue;
			const f = popen(sprintf('uci -q get homeproxy.%s.grouphash', id), 'r');
			if (!f) continue;
			const g = trim(f.read('all') || '');
			f.close();
			if (match(g, /^[0-9a-f]{32}$/)) hs[g] = true;
		}
		if (!rsub) rsub = [ ok, length(og.all) ];
	}
	if (rot)
		print(sprintf('OVPN_ROTATE %d %d %d\n', rot[0], rot[1], rot[2]));
	else if (rsub && length(keys(hs)))
		print(sprintf('OVPN_RESUB %d %d %s\n', rsub[0], rsub[1], join(' ', keys(hs))));
}
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_tunnel_scan.sh <<'__HP_EOF__'
#!/bin/sh
# HP_TUN_SCAN：每天凌晨把所有候选 MASQUE / WARP / WireGuard 隧道节点分批实测一遍（含出口国家），
# 出口在中国的排除，测得通的按延迟排序；每组该启用的组合变了才重启 HomeProxy，没变就不动。
# 测速期间 HomeProxy 照常运行：另起一个只装几个待测节点的小核心（程序文件和正在跑的核心共用内存，
# 额外占的只是它自己的运行内存，用 GOMEMLIMIT 压住）；可用内存不够就等、再不够就停止测速，绝不挤掉正在跑的核心。
# 关闭：uci set homeproxy.config.hp_tunnel_scan=0 && uci commit homeproxy
# 手动跑：sh /etc/homeproxy/scripts/hp_tunnel_scan.sh now
RUN_DIR='/var/run/homeproxy'
LOG="$RUN_DIR/homeproxy.log"
W='/tmp/hp-scan'
LOCK='/var/run/hp-tunnel-scan.lock'
PROG='/usr/bin/hiddify-core'
UC='/etc/homeproxy/scripts/hp_tunnel_scan.uc'
mkdir -p "$RUN_DIR"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') [SCAN] $*" >> "$LOG"; [ -t 1 ] && echo "[SCAN] $*"; }

[ "$(uci -q get homeproxy.config.hp_tunnel_scan)" = 0 ] && [ "$1" != now ] && exit 0
[ -x "$PROG" ] || { log '没装 hiddify-core 核心程序，不测。'; exit 0; }
# 测速临时核心的命令行里都带 /tmp/hp-scan/；测速脚本被意外杀掉（如 SSH 断开）时它会变成孤儿一直占内存
orphans() { for p in $(pidof hiddify-core 2>/dev/null); do grep -q '/tmp/hp-scan/' "/proc/$p/cmdline" 2>/dev/null && echo "$p"; done; }
if ! mkdir "$LOCK" 2>/dev/null; then
	op=$(cat "$LOCK/pid" 2>/dev/null)
	if [ -n "$op" ] && kill -0 "$op" 2>/dev/null; then log '上一次测速还没结束，跳过。'; exit 0; fi
	rm -rf "$LOCK"; mkdir "$LOCK" 2>/dev/null || exit 0
	log '上一次测速没正常结束（锁还在、进程已没了），接着测。'
fi
echo $$ > "$LOCK/pid"
for p in $(orphans); do kill "$p" 2>/dev/null; log "清掉上次测速留下的临时核心（PID $p）。"; done
CORE=
cleanup() { [ -n "$CORE" ] && kill "$CORE" 2>/dev/null; rm -rf "$W" "$LOCK"; }
trap cleanup EXIT INT TERM HUP

MAIN=$(uci -q get homeproxy.config.main_node)
[ -z "$MAIN" ] || [ "$MAIN" = nil ] && { log '主节点是「禁用」，不测。'; exit 0; }
n=0
while ps w 2>/dev/null | grep -q '[s]ubscription_update_worker\|[u]pdate_subscription_one'; do
	n=$((n + 1)); [ "$n" -gt 60 ] && { log '订阅一直在更新，今天跳过测速。'; exit 0; }
	sleep 30
done

rm -rf "$W"; mkdir -p "$W/conf"
cp /etc/config/* "$W/conf/" 2>/dev/null
uci -q -c "$W/conf" set homeproxy.config.hp_scan_all=1
uci -q -c "$W/conf" commit homeproxy
sed -e "s#^const uci = cursor();#const uci = cursor('$W/conf');#" \
    -e "s#RUN_DIR + '/hiddify-core-c.json'#'$W/gen.json'#g" \
    -e "s#RUN_DIR + '/hp-tunnels.json'#'$W/tunnels.json'#g" \
    -e "s#RUN_DIR + '/homeproxy.log'#'$W/gen.log'#g" \
    /etc/homeproxy/scripts/generate_client.uc > "$W/gen.uc"
log '开始每日隧道节点测速：先生成全部候选节点…'
ucode -S -L /etc/homeproxy/scripts "$W/gen.uc" >/dev/null 2>"$W/gen.err"
B=$(uci -q get homeproxy.config.hp_tunnel_scan_batch); B=${B:-3}
MINMEM=$(uci -q get homeproxy.config.hp_tunnel_scan_minmem); MINMEM=${MINMEM:-30}
mem() { awk '/^MemAvailable:/{print int($2 / 1024)}' /proc/meminfo; }
NB=$(ucode -S "$UC" plan "$W" "$B" 2>>"$W/gen.err")
if [ -z "$NB" ] || [ "$NB" = 0 ]; then
	if [ ! -s "$W/gen.json" ]; then
		cp "$W/gen.err" /tmp/hp-scan.gen.err 2>/dev/null
		log "生成候选节点配置失败，今天不测（完整报错见 /tmp/hp-scan.gen.err）：$(grep -v '^[[:space:]]*$' "$W/gen.err" 2>/dev/null | head -n 2 | tr '\n' ' ' | cut -c1-200)"
	else
		log '当前在用的分组里没有需要测速的隧道节点（MASQUE / WARP / WireGuard / OpenVPN；出口在中国或名字带 CN 的不算），今天不用测。'
	fi
	exit 0
fi
TOTAL=$(ls "$W"/b*.map | grep -v "_" | xargs cat | wc -l)

WAS=
pidof hiddify-core >/dev/null 2>&1 && WAS=1
log "共 $TOTAL 个不重复的隧道节点，分 $NB 批测（每批 $B 个）；HomeProxy 照常运行，可用内存 $(mem) MB。"
T0=$(date +%s)
: > "$W/results"
# 起一个临时核心测一份配置（几个节点各占一个本地端口，同时测）；核心起不来返回 1
test_cfg() {
	GOMEMLIMIT=64MiB GOGC=50 "$PROG" srun --config "$1.json" > "$W/core.log" 2>&1 &
	CORE=$!
	# 看着内存：可用内存掉到 15MB 以下立刻杀掉测速核心，保护正在跑的 HomeProxy
	( c=$CORE; while kill -0 "$c" 2>/dev/null; do
		[ "$(mem)" -lt 15 ] && { kill "$c" 2>/dev/null; : > "$W/lowmem"; break; }
		sleep 1
	done ) >/dev/null 2>&1 &
	first=$(head -n 1 "$1.map" | cut -f1)
	k=0
	while :; do
		kill -0 "$CORE" 2>/dev/null || { wait "$CORE" 2>/dev/null; CORE=; return 1; }
		netstat -ltn 2>/dev/null | grep -q "127.0.0.1:$first " && break
		if [ "$k" -ge 120 ]; then kill "$CORE" 2>/dev/null; wait "$CORE" 2>/dev/null; CORE=; return 1; fi
		sleep 2; k=$((k + 2))
	done
	sleep 3
	rm -f "$W"/r.*
	while IFS="$(printf '\t')" read -r port id tag; do
		(
			loc=; t=0
			for try in 1 2; do
				out=$(curl -s -m 12 -x "socks5h://127.0.0.1:$port" -w '\nHPT=%{time_total}' https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
				loc=$(echo "$out" | sed -n 's/^loc=//p')
				if [ -n "$loc" ]; then
					t=$(echo "$out" | sed -n 's/^HPT=//p' | awk '{printf "%d", $1 * 1000}')
					break
				fi
			done
			if [ -z "$loc" ]; then res=bad; elif [ "$loc" = CN ]; then res=cn; else res=good; fi
			printf '%s\t%s\t%s\t%s\n' "$id" "$res" "$t" "$loc" > "$W/r.$port.tmp" && mv "$W/r.$port.tmp" "$W/r.$port"
		) </dev/null >/dev/null 2>&1 &
	done < "$1.map"
	want=$(wc -l < "$1.map")
	k=0
	while [ "$(ls "$W"/r.[0-9]* 2>/dev/null | grep -vc tmp)" -lt "$want" ] && [ "$k" -lt 45 ]; do sleep 1; k=$((k + 1)); done
	cat "$W"/r.[0-9]* 2>/dev/null | grep -v '^$' >> "$W/results"
	rm -f "$W"/r.*
	kill "$CORE" 2>/dev/null; wait "$CORE" 2>/dev/null; CORE=
	sleep 1
	return 0
}
mark_bad() {
	cut -f2 "$1.map" | sed 's/$/\tbad\t0\t-/' >> "$W/results"
	echo "$(cut -f3 "$1.map" | tr '\n' ' ')：$(grep -m1 -i 'fatal' "$W/core.log" | sed 's/\x1b\[[0-9;]*m//g' | cut -c1-120)" >> "$W/fatal"
}
i=1
while [ "$i" -le "$NB" ]; do
	k=0
	while [ "$(mem)" -lt "$MINMEM" ] && [ "$k" -lt 60 ]; do sleep 5; k=$((k + 5)); done
	if [ "$(mem)" -lt "$MINMEM" ] || [ -f "$W/lowmem" ]; then
		log "可用内存只有 $(mem) MB（要 ${MINMEM} MB 以上才测，hp_tunnel_scan_minmem 可调），为了不挤掉正在跑的 HomeProxy，剩下 $((NB - i + 1)) 批今天不测。"
		break
	fi
	if ! test_cfg "$W/b$i"; then
		if [ -f "$W/b${i}_0.json" ]; then
			j=0
			while [ -f "$W/b${i}_$j.json" ]; do
				test_cfg "$W/b${i}_$j" || mark_bad "$W/b${i}_$j"
				j=$((j + 1))
			done
		else
			mark_bad "$W/b$i"
		fi
	fi
	i=$((i + 1))
done
[ -s "$W/fatal" ] && log "有 $(wc -l < "$W/fatal") 份配置核心直接拒绝启动（节点参数有问题，记为测不通）：$(head -n 2 "$W/fatal" | tr '\n' ' ')"
SUM=$(ucode -S "$UC" apply "$W" 2>&1 | tail -n 1)
log "测速完成，用时 $(( $(date +%s) - T0 )) 秒。$SUM"
# 按新的测速记录重新算一遍每组该启用哪几个，和正在用的比较：变了才重启
if [ -n "$WAS" ]; then
	uci -q -c "$W/conf" delete homeproxy.config.hp_scan_all
	uci -q -c "$W/conf" commit homeproxy
	rm -f "$W/tunnels.json"
	ucode -S -L /etc/homeproxy/scripts "$W/gen.uc" >/dev/null 2>>"$W/gen.err"
	CH=$(ucode -S "$UC" diff "$W" 2>/dev/null | tail -n 1)
	case "$CH" in
	SAME*) log '每组启用的隧道节点没变，不重启。' ;;
	CHANGED*)
		log "启用的隧道节点要换：${CH#CHANGED }。重新应用 HomeProxy（只换隧道节点时核心原地热重载，几秒恢复；国内照常）。"
		/etc/init.d/homeproxy reload >/dev/null 2>&1
		;;
	*) log '没能比较新旧组合，保持现状不重启。' ;;
	esac
fi
__HP_EOF__
hp_put /etc/homeproxy/scripts/hp_tunnel_scan.uc <<'__HP_EOF__'
#!/usr/bin/ucode
/* HP_TUN_SCAN：每日隧道节点全量测速的辅助脚本
 *   plan  <工作目录> <每批个数>  从 gen.json / tunnels.json 拆出每批的小配置 bN.json + bN.map（端口\tid\t名称）
 *   diff  <工作目录>             比较新算出的启用组合和正在用的：输出 SAME 或 CHANGED 旧 → 新
 *   apply <工作目录>             把 results（id\t状态\t毫秒\t出口国家）写进 /etc/homeproxy/tunnel-health.json，
 *                               完全相同（只是名字不同）的重复节点一起更新；输出一行汇总 */
'use strict';
import { readfile, writefile, popen } from 'fs';
import { cursor } from 'uci';

const HFILE = '/etc/homeproxy/tunnel-health.json';
const cmd = ARGV[0], W = ARGV[1];
function rjson(p) { try { const j = json(readfile(p) || ''); return (type(j) === 'object') ? j : null; } catch (e) { return null; } }

function strip(o) {
	o = json(sprintf('%J', o));
	delete o.domain_resolver;
	return o;
}

if (cmd === 'plan') {
	const B = +ARGV[2] || 4;
	const gen = rjson(W + '/gen.json'), st = rjson(W + '/tunnels.json');
	if (!gen || !st || type(st.tags) !== 'object') { print('0\n'); exit(0); }
	const want = st.tags, byTag = {};
	for (let o in (gen.endpoints || [])) if (want[o.tag]) byTag[o.tag] = [ 'endpoints', strip(o) ];
	for (let o in (gen.outbounds || [])) if (want[o.tag]) byTag[o.tag] = [ 'outbounds', strip(o) ];
	const extra = {};
	for (let o in (gen.outbounds || [])) if (o.type === 'direct') extra[o.tag] = strip(o);
	let tags = filter(keys(want), (t) => byTag[t]);
	/* HP_SCAN_DEPS：隧道节点的前置（detour）、前置测速组成员、OpenVPN 本机中转（socks 出站 + 入站 + 路由规则）
	 * 都要一起放进测速配置，否则核心直接拒绝启动（dependency[hp-ovr-0] not found），所有 OpenVPN 节点都被误判为测不通。
	 * 中转端口改到 21500 起，避免和正在运行的 HomeProxy 抢端口。 */
	const allOut = {}, allEp = {}, relayTarget = {}, inPort = {}, inRoute = {};
	for (let o in (gen.outbounds || [])) if (o && length(o.tag)) allOut[o.tag] = o;
	for (let o in (gen.endpoints || [])) if (o && length(o.tag)) allEp[o.tag] = o;
	for (let i in (gen.inbounds || [])) if (i && i.listen === '127.0.0.1' && i.listen_port) inPort[i.listen_port] = i.tag;
	for (let r in ((gen.route || {}).rules || []))
		if (r && type(r.inbound) === 'string' && length(r.outbound)) inRoute[r.inbound] = r.outbound;
	/* 本机中转：socks 出站 127.0.0.1:端口 → 同端口的本机入站 → 该入站的路由规则指向的前置 */
	for (let t in keys(allOut)) {
		const o = allOut[t];
		if (o.type === 'socks' && o.server === '127.0.0.1' && inPort[o.server_port] && inRoute[inPort[o.server_port]])
			relayTarget[t] = inRoute[inPort[o.server_port]];
	}
	/* HP_ZERO_EDGE: only scan tunnel chains with no ordinary proxy detour;
	 * an OpenVPN/MASQUE node behind a Worker front would spend quota. */
	const hp_scan_tunnel = { warp:1, masque:1, 'masque-client':1, wireguard:1, awg:1,
		amneziawg:1, 'openvpn-client':1, 'openvpn-server':1, direct:1 };
	let hp_scan_safe; hp_scan_safe = function(tag, seen) {
		if (!tag || seen[tag]) return false;
		const o = allEp[tag] || allOut[tag];
		if (!o) return false;
		seen[tag] = true;
		let ok = false;
		const detour_ok = !length(o.detour || '') || hp_scan_safe(o.detour, seen);
		if (detour_ok) {
			if (hp_scan_tunnel[o.type]) ok = true;
			else if (relayTarget[tag]) ok = hp_scan_safe(relayTarget[tag], seen);
			else if (type(o.outbounds) === 'array' && length(o.outbounds) &&
				index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
				ok = true;
				for (let m in o.outbounds) if (!hp_scan_safe(m, seen)) { ok = false; break; }
			}
		}
		delete seen[tag];
		return ok;
	};
	tags = filter(tags, (t) => hp_scan_safe(t, {}));
	function addDeps(cfg, item, seen, relayPort) {
		let refs = [];
		if (length(item.detour)) push(refs, item.detour);
		if (type(item.outbounds) === 'array') for (let m in item.outbounds) push(refs, m);
		for (let t in refs) {
			if (seen[t]) continue;
			seen[t] = true;
			if (allEp[t]) {
				const x = strip(allEp[t]);
				push(cfg.endpoints, x);
				addDeps(cfg, x, seen, relayPort);
			} else if (allOut[t]) {
				if (allOut[t].type === 'direct' || allOut[t].type === 'block') continue;
				const x = strip(allOut[t]);
				if (relayTarget[t] && x.type === 'socks') {
					const port = relayPort[0]++;
					x.server_port = port;
					push(cfg.inbounds, { type: 'socks', tag: 'scan-' + t, listen: '127.0.0.1', listen_port: port });
					unshift(cfg.route.rules, { inbound: [ 'scan-' + t ], action: 'route', outbound: relayTarget[t] });
					push(cfg.outbounds, x);
					addDeps(cfg, { detour: relayTarget[t] }, seen, relayPort);
				} else {
					push(cfg.outbounds, x);
					addDeps(cfg, x, seen, relayPort);
				}
			}
		}
	}
	function mk(list, path) {
		const cfg = {
			log: { level: 'error', timestamp: false },
			dns: { servers: [ { tag: 'scan-dns', type: 'udp', server: '223.5.5.5' } ], final: 'scan-dns' },
			inbounds: [], outbounds: [], endpoints: [],
			route: { rules: [], final: 'direct-out', auto_detect_interface: true,
			         default_domain_resolver: { action: 'route', server: 'scan-dns' } }
		};
		let haveDirect = false;
		for (let t, o in extra) { push(cfg.outbounds, o); if (t === 'direct-out') haveDirect = true; }
		if (!haveDirect) push(cfg.outbounds, { type: 'direct', tag: 'direct-out' });
		let map = '';
		const seen = {}, relayPort = [ 21500 ];
		for (let t in extra) seen[t] = true;
		seen['direct-out'] = true;
		for (let t in list) seen[t] = true;
		for (let j = 0; j < length(list); j++) {
			const t = list[j], port = 21000 + j;
			push(cfg[byTag[t][0]], byTag[t][1]);
			addDeps(cfg, byTag[t][1], seen, relayPort);
			push(cfg.inbounds, { type: 'mixed', tag: 'scan-in-' + j, listen: '127.0.0.1', listen_port: port });
			push(cfg.route.rules, { inbound: [ 'scan-in-' + j ], action: 'route', outbound: t });
			map += sprintf('%d\t%s\t%s\n', port, want[t], t);
		}
		if (!length(cfg.endpoints)) delete cfg.endpoints;
		writefile(path + '.json', sprintf('%.J\n', cfg));
		writefile(path + '.map', map);
	}
	let n = 0;
	for (let i = 0; i < length(tags); i += B) {
		n++;
		const list = slice(tags, i, i + B);
		mk(list, sprintf('%s/b%d', W, n));
		/* 某个节点配置有问题会让整批核心起不来：再备一份单个节点的配置，整批失败时逐个测 */
		if (length(list) > 1)
			for (let j = 0; j < length(list); j++)
				mk([ list[j] ], sprintf('%s/b%d_%d', W, n, j));
	}
	print(n + '\n');
	exit(0);
}

if (cmd === 'apply') {
	const uci = cursor();
	uci.load('homeproxy');
	function key(cfg) {
		let k = [];
		for (let n in sort(keys(cfg))) {
			if (substr(n, 0, 1) === '.' || n === 'label' || n === 'grouphash') continue;
			let v = cfg[n];
			if (type(v) === 'array') v = join(',', v);
			if (n === 'masque_link') v = replace('' + v, /#.*$/, '');
			push(k, n + '=' + v);
		}
		return join('&', k);
	}
	/* 和生成器 hp_tun_fp 同一个算法：记录里带节点指纹，节点换了服务器旧记录自动作废 */
	function hp_fp(str) {
		let h = 5381;
		for (let i = 0; i < length(str); i++)
			h = (h * 33 + ord(str, i)) % 4294967296;
		return sprintf('%08x', h);
	}
	const byKey = {};
	uci.foreach('homeproxy', 'node', (s) => {
		if (s.type !== 'masque' && s.type !== 'wireguard') return;
		const k = key(s);
		byKey[k] = byKey[k] || [];
		push(byKey[k], s['.name']);
	});
	const health = rjson(HFILE) || {}, now = time();
	let good = [], ncn = 0, nbad = 0, total = 0;
	for (let l in split(readfile(W + '/results') || '', '\n')) {
		const f = split(l, '\t');
		if (length(f) < 4) continue;
		const id = f[0], s = f[1], d = +f[2] || 0, loc = f[3] || '';
		const cfg = uci.get_all('homeproxy', id);
		if (!cfg) continue;
		total++;
		const ck = key(cfg), fp = hp_fp(ck);
		const rec = (s === 'good') ? { s: 'good', d: d, t: now, loc: loc, k: fp } :
			(s === 'cn') ? { s: 'cn', t: now, loc: 'CN', k: fp } : { s: 'bad', t: now, k: fp };
		for (let x in (byKey[ck] || [ id ])) health[x] = rec;
		if (s === 'good') push(good, [ d, cfg.label || id, loc ]);
		else if (s === 'cn') ncn++;
		else nbad++;
	}
	const ids = {};
	uci.foreach('homeproxy', 'node', (s) => { ids[s['.name']] = true; });
	for (let x in keys(health)) if (!ids[x]) delete health[x];
	writefile(HFILE + '.tmp', sprintf('%J', health)) && system(sprintf("mv '%s.tmp' '%s'", HFILE, HFILE));
	sort(good, (a, b) => a[0] - b[0]);
	let top = [];
	for (let i = 0; i < length(good) && i < 5; i++) push(top, sprintf('%s %dms %s', good[i][1], good[i][0], good[i][2]));
	printf('实测 %d 个（去重后）：通 %d 个、出口在中国 %d 个（已排除）、不通 %d 个。最快：%s\n',
		total, length(good), ncn, nbad, length(top) ? join('；', top) : '无');
	exit(0);
}

if (cmd === 'diff') {
	const nw = rjson(W + '/tunnels.json'), cur = rjson('/var/run/homeproxy/hp-tunnels.json');
	if (!nw || type(nw.tags) !== 'object') { print('ERR\n'); exit(0); }
	const a = sort(keys((cur && cur.tags) || {})), b = sort(keys(nw.tags));
	if (join('\n', a) === join('\n', b))
		print('SAME\n');
	else
		printf('CHANGED %s → %s\n', length(a) ? join('、', a) : '无', length(b) ? join('、', b) : '无');
	exit(0);
}
__HP_EOF__
hp_put /etc/homeproxy/scripts/start_subscription_update.sh <<'__HP_EOF__'
#!/bin/sh
# HP_WORKER_LAUNCHER_V3
# HP_REMOVE_NODES_V1: 网页批量删节点时由这里一次 uci batch 删除并提交（几百个 RPC 会超过 uhttpd 64KB 上限）。
if [ "${1:-}" = "--remove-nodes" ]; then
  shift
  mkdir -p /var/run/homeproxy
  RL=/var/run/homeproxy/hp-remove-nodes.$$
  uci -q show homeproxy | sed -n "s/^homeproxy\.\([A-Za-z0-9_]*\)=node$/\1/p" > "$RL.all"
  : > "$RL.batch"
  rn=0
  for s in "$@"; do
    case "$s" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    grep -Fxq "$s" "$RL.all" || continue
    echo "delete homeproxy.$s" >> "$RL.batch"
    rn=$((rn + 1))
  done
  rrc=0
  if [ "$rn" -gt 0 ]; then
    uci batch < "$RL.batch" >/dev/null 2>&1 && uci commit homeproxy || rrc=1
  fi
  rm -f "$RL.all" "$RL.batch"
  [ "$rrc" = 0 ] || { echo remove-failed >&2; exit 1; }
  echo "removed $rn"
  exit 0
fi
HASH="${1:-}"
case "$HASH" in
  all) ;;
  *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || { echo invalid-subscription-hash >&2; exit 2; } ;;
esac
RUN_DIR=/var/run/homeproxy
QUEUE="$RUN_DIR/subscription-update.queue"
QLOCK="$RUN_DIR/subscription-update.queue.lock"
WLOCK="$RUN_DIR/subscription-update.worker.lock"
PIDF="$RUN_DIR/subscription-update.worker.pid"
ACTIVE="$RUN_DIR/subscription-update.active"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
STATUS="$RUN_DIR/subscription-update-$HASH.status"
mkdir -p "$RUN_DIR"

age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
# 队列锁：请求被浏览器/rpcd 中途掐断时锁会残留，超过 15 秒视为残留直接回收。
take_qlock() {
  i=0
  while ! mkdir "$QLOCK" 2>/dev/null; do
    if [ -d "$QLOCK" ] && [ "$(age_of "$QLOCK")" -ge 15 ]; then
      rmdir "$QLOCK" 2>/dev/null || true
      continue
    fi
    i=$((i + 1))
    [ "$i" -ge 10 ] && return 1
    sleep 1
  done
  return 0
}

if ! take_qlock; then
  printf 'error\n等待订阅队列锁超时，任务未入队，请重试。\n' > "$STATUS"
  echo queue-lock-timeout >&2
  exit 1
fi

CURRENT=$(sed -n '1p' "$STATUS" 2>/dev/null || true)
ACTIVE_HASH=$(cat "$ACTIVE" 2>/dev/null || true)
if [ "$CURRENT" = running ] && [ "$ACTIVE_HASH" = "$HASH" ] && worker_alive; then
  rmdir "$QLOCK" 2>/dev/null || true
  echo running
  exit 0
fi
if grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then
  # 已在队列里：不重复入队（防止连点产生重复任务）
  [ "$CURRENT" = queued ] || printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
else
  printf '%s\n' "$HASH" >> "$QUEUE"
  printf 'queued\n任务已排队，前面的订阅完成后自动执行。\n' > "$STATUS"
fi
rmdir "$QLOCK" 2>/dev/null || true

if ! worker_alive; then
  [ -x "$WORKER" ] || {
    printf 'error\n后台 Worker 文件不存在或不可执行。\n' > "$STATUS"
    echo worker-missing >&2
    exit 1
  }
  if command -v setsid >/dev/null 2>&1; then
    setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
  else
    ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
  fi
fi
echo queued
exit 0
__HP_EOF__
hp_put /etc/homeproxy/scripts/subscription_update_status.sh <<'__HP_EOF__'
#!/bin/sh
# HP_STATUS_V3
HASH="$1"
case "$HASH" in all|restart) ;; *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;; esac
RUN_DIR=/var/run/homeproxy
STATUS="$RUN_DIR/subscription-update-$HASH.status"
QUEUE="$RUN_DIR/subscription-update.queue"
PIDF="$RUN_DIR/subscription-update.worker.pid"
WORKER=/etc/homeproxy/scripts/subscription_update_worker.sh
age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
worker_alive() {
  p=$(cat "$PIDF" 2>/dev/null || true)
  [ -n "$p" ] && [ -d "/proc/$p" ] || return 1
  grep -q '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null && return 1
  tr '\000' ' ' < "/proc/$p/cmdline" 2>/dev/null | grep -q 'subscription_update_worker' || return 1
  return 0
}
if [ "$HASH" = restart ]; then
  # HP_DEFER_RESTART：队列结束后统一重启的状态（queued = 等其余订阅完成，running = 正在重启）
  RS="$RUN_DIR/subscription-update-restart.status"
  if [ -f "$RUN_DIR/subscription-update.restart-pending" ]; then
    if ! worker_alive && [ "$(( $(date +%s) - $(date -r "$RUN_DIR/subscription-update.restart-pending" +%s 2>/dev/null || date +%s) ))" -ge 20 ] && [ -x "$WORKER" ]; then
      # 待重启标记还在但 Worker 已不在（被系统结束）：重新拉起，由它完成统一重启
      if command -v setsid >/dev/null 2>&1; then setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
      else ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null & fi
    fi
    printf 'queued\n等队列里其余订阅更新完成后统一重启一次\n'
  elif [ -f "$RS" ]; then
    if [ "$(sed -n '1p' "$RS")" = running ] && ! grep -q '^restart$' "$RUN_DIR/subscription-update.active" 2>/dev/null &&
       [ "$(( $(date +%s) - $(date -r "$RS" +%s 2>/dev/null || date +%s) ))" -ge 600 ]; then
      printf 'done\n重启状态已过期\n'
    else
      cat "$RS"
    fi
  else
    echo idle
  fi
  exit 0
fi
if [ ! -f "$STATUS" ]; then
  if worker_alive && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null; then echo queued; else echo idle; fi
  exit 0
fi
S=$(sed -n '1p' "$STATUS")
if { [ "$S" = running ] || [ "$S" = queued ]; } && ! worker_alive && [ "$(age_of "$STATUS")" -ge 8 ]; then
  if [ "$S" = queued ] && grep -Fxq "$HASH" "$QUEUE" 2>/dev/null && [ -x "$WORKER" ]; then
    # 排队任务没有 Worker 在跑（例如被系统结束），自动重新拉起
    if command -v setsid >/dev/null 2>&1; then
      setsid /bin/sh "$WORKER" >/dev/null 2>&1 </dev/null &
    else
      ( trap '' HUP; exec /bin/sh "$WORKER" ) >/dev/null 2>&1 </dev/null &
    fi
  elif [ "$S" = running ]; then
    printf 'error\n后台更新进程已意外结束（可能被系统结束或重启了服务），请重试。\n' > "$STATUS"
  else
    printf 'error\n任务已不在队列中，请重新点击更新。\n' > "$STATUS"
  fi
fi
cat "$STATUS"
# HP_START_RECOVER_V1：第二个参数 age → 末尾多输出一行「@age 秒数」（状态文件多久前写的），网页据此判断是不是这次点击的结果
[ "${2:-}" = age ] && echo "@age $(age_of "$STATUS")"
exit 0
__HP_EOF__
hp_put /etc/homeproxy/scripts/subscription_update_worker.sh <<'__HP_EOF__'
#!/bin/sh
# HP_WORKER_V3
RUN_DIR=/var/run/homeproxy
QUEUE="$RUN_DIR/subscription-update.queue"
QLOCK="$RUN_DIR/subscription-update.queue.lock"
WLOCK="$RUN_DIR/subscription-update.worker.lock"
PIDF="$RUN_DIR/subscription-update.worker.pid"
ACTIVE="$RUN_DIR/subscription-update.active"
TMP="$RUN_DIR/subscription-update.queue.tmp"
ONE=/etc/homeproxy/scripts/update_subscription_one.sh
mkdir -p "$RUN_DIR"

age_of() {
  now=$(date +%s)
  m=$(date -r "$1" +%s 2>/dev/null || echo "$now")
  echo $((now - m))
}
take_qlock() {
  while ! mkdir "$QLOCK" 2>/dev/null; do
    if [ -d "$QLOCK" ] && [ "$(age_of "$QLOCK")" -ge 15 ]; then
      rmdir "$QLOCK" 2>/dev/null || true
      continue
    fi
    sleep 1
  done
}

# 只允许一个 Worker：锁里记录 PID，PID 已死就回收锁。
if ! mkdir "$WLOCK" 2>/dev/null; then
  OLD=$(cat "$PIDF" 2>/dev/null || true)
  if [ -n "$OLD" ] && [ -d "/proc/$OLD" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/$OLD/status" 2>/dev/null &&
     tr '\000' ' ' < "/proc/$OLD/cmdline" 2>/dev/null | grep -q 'subscription_update_worker'; then exit 0; fi
  if [ -z "$OLD" ] && [ "$(age_of "$WLOCK")" -lt 10 ]; then exit 0; fi
  rm -rf "$WLOCK"
  mkdir "$WLOCK" 2>/dev/null || exit 0
fi
echo $$ > "$PIDF"
cleanup() { rm -f "$ACTIVE" "$TMP"; [ "$(cat "$PIDF" 2>/dev/null)" != "$$" ] || rm -f "$PIDF"; rmdir "$WLOCK" 2>/dev/null || true; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

while :; do
  take_qlock
  HASH=''
  if [ -s "$QUEUE" ]; then
    HASH=$(sed -n '1p' "$QUEUE")
    sed '1d' "$QUEUE" > "$TMP"
    mv "$TMP" "$QUEUE"
  fi
  if [ -z "$HASH" ] && [ -f "$RUN_DIR/subscription-update.restart-pending" ]; then
    # HP_DEFER_RESTART：队列里的订阅都更新完了才统一重启一次 HomeProxy（原来每个订阅各重启一次、各断一次网）。
    rmdir "$QLOCK" 2>/dev/null || true
    if [ -z "${HP_SETTLED:-}" ]; then
      HP_SETTLED=1
      sleep 8   # 连续点了好几个订阅时，让后面的也排进来，合并成一次重启
      continue
    fi
    printf 'restart\n' > "$ACTIVE"
    /bin/sh /etc/homeproxy/scripts/hp_deferred_restart.sh
    rm -f "$ACTIVE"
    HP_SETTLED=''
    continue
  fi
  if [ -z "$HASH" ]; then
    # 队列空：持有队列锁时先注销自己，再放锁，避免和新入队的请求错过。
    rm -f "$PIDF" "$ACTIVE"
    rmdir "$WLOCK" 2>/dev/null || true
    rmdir "$QLOCK" 2>/dev/null || true
    trap - EXIT
    exit 0
  fi
  printf '%s\n' "$HASH" > "$ACTIVE"
  HP_SETTLED=''
  rmdir "$QLOCK" 2>/dev/null || true

  STATUS="$RUN_DIR/subscription-update-$HASH.status"
  if [ "$HASH" = all ]; then LIMIT=1800; else LIMIT=420; fi
  # 纯 sh 看门狗代替 busybox timeout：timeout 会让 rpcd 的 file exec 一直等到任务结束，
  # 首次点击“更新”时启动请求会 30 秒超时（页面显示「启动失败：请求超时」）。
  HP_DEFER_RESTART=1 /bin/sh "$ONE" "$HASH" </dev/null &
  JP=$!
  ( i=0; while [ "$i" -lt "$LIMIT" ] && kill -0 "$JP" 2>/dev/null; do sleep 3; i=$((i + 3)); done
    if kill -0 "$JP" 2>/dev/null; then kill -TERM "$JP" 2>/dev/null; sleep 5; kill -KILL "$JP" 2>/dev/null; fi ) >/dev/null 2>&1 </dev/null &
  wait "$JP"
  RC=$?
  if [ "$RC" = 124 ] || [ "$RC" = 143 ] || [ "$RC" = 137 ]; then
    printf 'error\n订阅更新超过 %s 秒仍未完成，已中止。请检查订阅地址或网络后重试。\n' "$LIMIT" > "$STATUS"
    rm -f "$RUN_DIR/subscription-update-target"
  elif [ "$(sed -n '1p' "$STATUS" 2>/dev/null)" = running ]; then
    printf 'error\n订阅更新进程异常退出（返回码 %s）。\n' "$RC" > "$STATUS"
  fi
  rm -f "$ACTIVE"
done
__HP_EOF__
hp_put /etc/homeproxy/scripts/update_subscription_one.sh <<'__HP_EOF__'
#!/bin/sh
HASH="$1"
case "$HASH" in all) ;; *) echo "$HASH" | grep -Eq '^[0-9a-f]{32}$' || exit 2 ;; esac
RUN_DIR=/var/run/homeproxy
MARKER="$RUN_DIR/subscription-update-target"
STATUS="$RUN_DIR/subscription-update-$HASH.status"
OUT="$RUN_DIR/subscription-update-$HASH.log"
mkdir -p "$RUN_DIR"
printf 'running\n' > "$STATUS"
BEFORE_LINES=$(wc -l < "$RUN_DIR/homeproxy.log" 2>/dev/null || echo 0)
: > "$OUT"
if [ "$HASH" = all ]; then rm -f "$MARKER"; else printf '%s\n' "$HASH" > "$MARKER"; fi
# HP_UPDATE_WATCHDOG: a hung fetch/restart must not block the queue forever.
if command -v timeout >/dev/null 2>&1; then
  timeout -k 10 900 /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
else
  /etc/homeproxy/scripts/update_subscriptions.uc >> "$OUT" 2>&1
fi
RC=$?
[ "$RC" != 124 ] && [ "$RC" != 137 ] || echo "FATAL ERROR: 订阅更新超过 15 分钟，已强制终止（多半是网络/DNS 卡住）。" >> "$OUT"
rm -f "$MARKER"
SUMMARY=$(tail -n +$((BEFORE_LINES + 1)) "$RUN_DIR/homeproxy.log" 2>/dev/null | grep -E 'Successfully fetched|No valid node found|Failed to fetch|Adding node:|Removing node:|modified|Successfully updated|FATAL ERROR|Failed to update|Skipping duplicate endpoint|Skipping endpoint already owned|restart deferred' | tail -n 16)
if [ "$RC" -eq 0 ] && ! printf '%s\n' "$SUMMARY" | grep -Eq 'FATAL ERROR|Failed to update subscriptions'; then
  { printf 'done\n'; printf '%s\n' "$SUMMARY"; } > "$STATUS"
else
  { printf 'error\n'; printf '%s\n' "$SUMMARY"; tail -n 12 "$OUT" 2>/dev/null; } > "$STATUS"
fi
exit "$RC"
__HP_EOF__
hp_put /etc/homeproxy/scripts/update_subscription_schedule.sh <<'__HP_EOF__'
#!/bin/sh
# Each subscription uses its own weekdays/hours; the global switch enables all schedules.
# Read UCI lists with OpenWrt's list API, not `uci show` (which puts multiple URLs on one line).
. /lib/functions.sh
CRON=/etc/crontabs/root
TMP="/tmp/homeproxy-sub-cron.$$"
NEW="/tmp/homeproxy-sub-new.$$"
trap 'rm -f "$TMP" "$NEW"' EXIT HUP INT TERM
mkdir -p /etc/crontabs
[ -f "$CRON" ] || : > "$CRON"
config_load homeproxy || exit 1
: > "$NEW"
add_subscription_schedule() {
  local value="$1" base hash hours days valid h old_ifs
  [ -n "$value" ] || return 0
  base=${value%%#*}
  hash=$(printf '%s' "$base" | md5sum | awk '{print $1}')
  echo "$hash" | grep -Eq '^[0-9a-f]{32}$' || return 0
  config_get hours subscription "sub_hours_$hash"
  hours=$(printf '%s' "$hours" | tr -d ' ')
  [ -n "$hours" ] || return 0
  echo "$hours" | grep -Eq '^[0-9]+(,[0-9]+)*$' || return 0
  valid=1; old_ifs=$IFS; IFS=,
  for h in $hours; do
    [ "$h" -ge 0 ] 2>/dev/null && [ "$h" -le 23 ] 2>/dev/null || { valid=0; break; }
  done
  IFS=$old_ifs
  [ "$valid" = 1 ] || return 0
  config_get days subscription "sub_week_$hash"
  days=$(printf '%s' "$days" | tr ' ' ',' | sed 's/,,*/,/g; s/^,//; s/,$//')
  [ -n "$days" ] || days='0,1,2,3,4,5,6'
  echo "$days" | grep -Eq '^[0-6](,[0-6])*$' || return 0
  grep -Fq "#hp-sub-$hash" "$NEW" && return 0
  printf '0 %s * * %s [ "$(uci -q get homeproxy.subscription.auto_update)" = 1 ] && /etc/homeproxy/scripts/start_subscription_update.sh %s >/dev/null 2>&1 #hp-sub-%s\n' "$hours" "$days" "$hash" "$hash" >> "$NEW"
}
config_get_bool auto subscription auto_update 0
[ "$auto" = 1 ] && config_list_foreach subscription subscription_url add_subscription_schedule
grep -v '#hp-sub-' "$CRON" > "$TMP" || :
cat "$NEW" >> "$TMP"
if ! cmp -s "$CRON" "$TMP"; then
  cp "$TMP" "$CRON" || exit 1
  /etc/init.d/cron restart >/dev/null 2>&1 || true
fi
__HP_EOF__
hp_put /etc/init.d/homeproxy-subscription-scheduler <<'__HP_EOF__'
#!/bin/sh /etc/rc.common
START=98
STOP=10
start() {
  /etc/homeproxy/scripts/update_subscription_schedule.sh >/dev/null 2>&1 || true
}
__HP_EOF__
hp_put /etc/init.d/homeproxy-ui-layer <<'__HP_EOF__'
#!/bin/sh /etc/rc.common
START=98
STOP=10
start() {
  S=/etc/homeproxy/scripts
  # Warm the hiddify-core version cache so the client page never waits on the binary.
  [ -s /etc/homeproxy/.core-version.cache ] || { [ -x "$S/core_version_cached.sh" ] && ( sleep 180; "$S/core_version_cached.sh" >/dev/null 2>&1 ) >/dev/null 2>&1 & }
  /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh boot >/tmp/homeproxy-ui-layer.boot.log 2>&1 || true
}
__HP_EOF__
hp_put /usr/share/rpcd/acl.d/luci-app-homeproxy-cards.json <<'__HP_EOF__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy client card layout",
    "read": { "file": { "/etc/homeproxy/scripts/hp-cards.sh get": ["exec"] } },
    "write": { "file": {
      "/etc/homeproxy/scripts/hp-cards.sh set *": ["exec"],
      "/etc/homeproxy/scripts/hp-cards.sh reset": ["exec"]
    } }
  }
}
__HP_EOF__
hp_put /usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json <<'__HP_EOF__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy fixed-path network checks",
    "read": {
      "file": {
        "/etc/homeproxy/scripts/hp-netq.sh status": [
          "exec"
        ],
        "/etc/homeproxy/tunnel-health.json": [
          "read"
        ]
      }
    },
    "write": {
      "file": {
        "/etc/homeproxy/scripts/hp-netq.sh start": [
          "exec"
        ]
      }
    }
  }
}
__HP_EOF__
hp_put /usr/share/rpcd/acl.d/luci-app-homeproxy-score.json <<'__HP_EOF__'
{
  "luci-app-homeproxy": {
    "description": "HomeProxy composite score ranking",
    "read": { "file": { "/etc/homeproxy/scripts/hp-score.sh status": ["exec"] } },
    "write": { "file": {
      "/etc/homeproxy/scripts/hp-score.sh run": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh enable": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh disable": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh route-on": ["exec"],
      "/etc/homeproxy/scripts/hp-score.sh route-off": ["exec"]
    } }
  }
}
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-cards.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require fs';
/* HP_CARDS_V1 客户端页卡片自定义排版：拖动排序/调宽/隐藏，布局存路由器 */
const SCRIPT = '/etc/homeproxy/scripts/hp-cards.sh';
const LSKEY = 'hp-cards-layout-v22'; /* HP_REBUILD_V22 OpenVPN/VPN own independent card, ignore v21 layout */
const CSS = `
#hp-cards-toolbar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin:0 0 12px;padding:8px;border:1px solid var(--hp-line);border-radius:10px;background:var(--hp-card);color:var(--hp-ink)}
#hp-cards-toolbar .hp-cards-title{font-weight:700}
#hp-cards-toolbar .hp-cards-status{font-size:13px;color:var(--hp-muted)}
#hp-cardboard{display:block;position:relative;width:100%;min-width:0;box-sizing:border-box;margin-bottom:12px}
#hp-cardboard .hp-cardwrap{position:absolute;box-sizing:border-box;min-width:0;padding:12px;border:1px solid var(--hp-line);border-radius:12px;background:var(--hp-card);color:var(--hp-ink);overflow:visible}
#hp-cardboard .hp-cardwrap>*:not(.hp-cardbar){max-width:100%;box-sizing:border-box}
#hp-cardboard .hp-cardbar{display:none}
#hp-cardboard.editing .hp-cardbar{display:flex;flex-wrap:wrap;align-items:center;gap:6px;margin:0 0 10px;padding:6px;border-bottom:1px solid var(--hp-line)}
#hp-cardboard.editing .hp-cardwrap{outline:2px dashed var(--hp-line);outline-offset:2px}
#hp-cardboard .hp-cardbar .hp-cardname{font-weight:700}
#hp-cardboard .hp-cardbar .hp-drag{cursor:grab;touch-action:none;user-select:none}
#hp-cardboard .hp-cardwrap.hp-card-hidden{display:none}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden{display:block;opacity:.8}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden>*:not(.hp-cardbar){display:none}
#hp-cardboard .hp-ghost,#hp-cardboard .hp-card-ph{position:absolute;pointer-events:none;border:2px dashed var(--hp-focus);border-radius:12px;box-sizing:border-box}
#hp-cardboard .hp-cardwrap.hp-dragging{z-index:30;box-shadow:0 8px 24px #0005}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card){min-width:0;max-width:100%}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card)>h4{margin:0 0 8px}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card) .cbi-value{min-width:0}
#view .cbi-value.hp-collapsed>.cbi-value-field,#view .cbi-value.hp-collapsed>.cbi-value-description{display:none}
.hp-collapse-btn{margin-left:8px}
.hp-score-rows{max-height:430px;overflow:auto}
`;
function el(tag, cls, text) { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; if (tag === 'button') n.type = 'button'; return n; }
function sid(s) { return String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 48) || 'card'; }
function attach(root) {
  if (!root || root.querySelector('#hp-cardboard')) return;
  if (!document.getElementById('hp-cards-css')) {
    const st = el('style'); st.id = 'hp-cards-css'; st.textContent = CSS;
    (document.head || document.documentElement).appendChild(st);
  }
  const toolbar = el('div'); toolbar.id = 'hp-cards-toolbar';
  const title = el('span', 'hp-cards-title', '卡片排版');
  const btnEdit = el('button', null, '自定义排版');
  const btnDone = el('button', 'hp-cards-done', '完成并保存');
  const btnCancel = el('button', null, '取消');
  const btnReset = el('button', null, '复位');
  const status = el('span', 'hp-cards-status', '点「自定义排版」每个功能组独立卡片全可拖可缩放自动接合，说明跟随对应组');
  btnDone.style.display = 'none'; btnCancel.style.display = 'none'; btnReset.style.display = 'none';
  toolbar.append(title, btnEdit, btnDone, btnCancel, btnReset, status);
  const board = el('div'); board.id = 'hp-cardboard';
  /* 片头只出现一次且在最前：把 map 的 h2+说明搬到 view 顶部一行，重复的藏掉 */
  (function headline() {
    const heads = Array.prototype.slice.call(root.querySelectorAll('.cbi-map > h2, .cbi-map > .cbi-map-descr, #view > h2'));
    if (!heads.length) return;
    let bar = root.querySelector('#hp-headline');
    if (!bar) { bar = el('div'); bar.id = 'hp-headline'; }
    const seen = {};
    heads.forEach(h => {
      const key = h.tagName + ':' + (h.textContent || '').trim();
      if (seen[key]) { h.classList.add('hp-dup-head'); return; }
      seen[key] = 1; bar.appendChild(h);
    });
    if (root.firstElementChild !== bar) root.insertBefore(bar, root.firstChild);
  })();
  const map = root.querySelector('.cbi-map');
  if (map) {
    /* 标题片头（h2+说明）永远在最前：工具栏/卡片板插到片头之后、第一个分区之前 */
    const anchor = map.querySelector(':scope > .cbi-section, :scope > .cbi-page-actions');
    if (anchor) { map.insertBefore(toolbar, anchor); map.insertBefore(board, anchor); }
    else { map.appendChild(toolbar); map.appendChild(board); }
    const hl = root.querySelector('#hp-headline');
    if (hl && hl.nextSibling !== toolbar && toolbar.parentElement === map) { /* board stays in map, headline already first */ }
  } else { root.insertBefore(board, root.firstChild); root.insertBefore(toolbar, board); }

  let state = { order: [], hidden: {}, span: {}, col: {}, pos: {} }; /* HP_REBUILD_V9 free pos */
  let defaults = [];
  let editing = false, snapshot = null, subSnapshot = null, applying = false, saveWhere = '路由器';
  let layoutTimer = null;
  const sizeObserver = window.ResizeObserver ? new ResizeObserver(() => { if (!dragId && !layoutTimer) layoutTimer = setTimeout(() => { layoutTimer = null; applyLayout(); }, 80); }) : null;
  let tabSel = root.__hpActiveTab || null, tabMenuEl = null; /* keep selection across redraw */
  const TABKEY = 'hp-client-tab:' + location.pathname;
  try { if(!tabSel)tabSel=sessionStorage.getItem(TABKEY)||null; } catch(e) {}
  const wraps = () => Array.prototype.slice.call(board.querySelectorAll(':scope > .hp-cardwrap'));
  const clone = (s) => JSON.parse(JSON.stringify(s));
  function serialize() {
    const o = wraps().map(w => w.dataset.cardId);
    const h = o.filter(id => state.hidden[id]);
    const w = o.filter(id => state.span[id]).map(id => id + '=' + state.span[id]);
    const c = o.filter(id => state.col[id] != null).map(id => id + '=' + state.col[id]);
    const pp = o.filter(id => state.pos && state.pos[id]).map(id => id + '=' + Math.round(state.pos[id].x*1000) + '_' + Math.round(state.pos[id].y));
    return 'v22;o:' + o.join(',') + ';h:' + h.join(',') + ';w:' + w.join(',') + ';c:' + c.join(',') + ';p:' + pp.join(',');
  }
  function parse(s) {
    const out = { order: [], hidden: {}, span: {}, col: {}, pos: {} };
    if (!/^v22;/.test(String(s || ''))) return out; /* V22 ignore old layout where VPN rows were split */
    String(s || '').slice(4).split(';').forEach(part => {
      const i = part.indexOf(':'); if (i < 0) return;
      const k = part.slice(0, i), v = part.slice(i + 1);
      if (!v) return;
      if (k === 'o') out.order = v.split(',').filter(Boolean);
      if (k === 'h') v.split(',').filter(Boolean).forEach(id => { out.hidden[id] = 1; });
      if (k === 'w') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 1 && n <= 4) out.span[a[0]] = n; });
      if (k === 'p') v.split(',').forEach(p2 => { const a = p2.split('='); const b = (a[1]||'').split('_'); if (a[0] && b.length===2) out.pos[a[0]] = { x: parseInt(b[0],10)/1000, y: parseInt(b[1],10) }; });
      if (k === 'c') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 0 && n <= 3) out.col[a[0]] = n; });
    });
    return out;
  }
  function refreshBars() {
    wraps().forEach((w, i) => {
      w.dataset.locked = '';
      w.dataset.span = String(state.span[w.dataset.cardId] || 4);
      w.classList.toggle('hp-card-hidden', !!state.hidden[w.dataset.cardId]);
      const hb = w.querySelector('.hp-hidebtn');
      if (hb) hb.textContent = state.hidden[w.dataset.cardId] ? '显示' : '隐藏';
      const wb = w.querySelector('.hp-widthval');
      if (wb) wb.textContent = '宽 ' + (state.span[w.dataset.cardId] || 4) + '/4 · 列 ' + (((lastRects[w.dataset.cardId]||{}).c!=null?lastRects[w.dataset.cardId].c:(state.col[w.dataset.cardId]||0))+1);
    });
  }
  function colsNow(){ const bw=board.clientWidth||root.clientWidth||1200; return bw>1100?4:bw>700?2:1; }
  function pack(items,cols,gap){ /* Vantage layout.pack: column bottoms, stretch short column */
    const bottoms=Array(cols).fill(0),rects={};
    items.forEach(it=>{ const w=Math.max(1,Math.min(cols,it.w|0));
      /* HP_REBUILD_V31: no explicit column -> best-fit column (shortest bottom),
         half cards pair up two-column instead of all stacking left, right blank */
      let at=it.c;
      if(at==null||at<0){ at=0; let best=Infinity;
        for(let c0=0;c0<=cols-w;c0++){ let t=0; for(let i=c0;i<c0+w;i++)t=Math.max(t,bottoms[i]);
          if(t<best){best=t;at=c0;} } }
      else at=Math.max(0,Math.min(cols-w,at|0));
      let top=0;
      for(let i=at;i<at+w;i++) top=Math.max(top,bottoms[i]);
      rects[it.id]={c:at,w:w,top:top,h:Math.max(0,it.h||0),oh:Math.max(0,it.h||0)};
      for(let i=at;i<at+w;i++){bottoms[i]=top+rects[it.id].h+gap;} });
    return {rects:rects,height:Math.max(0,Math.max.apply(null,bottoms.concat([0]))-gap)};
  }
  let lastRects={}, dragId=null;
  const observedPools = new WeakSet();
  function applyLayout(){
    const list=wraps(), rank=w=>{const oi=state.order.indexOf(w.dataset.cardId); if(oi>=0)return oi;
      if(w.dataset.cardId==='headline')return -1; const di=defaults.indexOf(w.dataset.cardId); return 1000+(di>=0?di:999);};
    const sorted=list.slice().sort((a,b)=>rank(a)-rank(b));
    if(sorted.some((w,i)=>w!==list[i])){applying=true;sorted.forEach(w=>board.appendChild(w));applying=false;}
    const cols=colsNow(),gap=12,bw=board.clientWidth||root.clientWidth||1200,step=(bw+gap)/cols;
    /* HP_REBUILD_V31: tab click filters cards to that tab (rows were extracted
       from tab panels into the board, so native panel toggling looked dead).
       Untagged cards (headline/mainfront/netq/score) always show; if no tagged
       card matches the selected key (attribute mismatch) fail open, show all. */
    const tabOk=w=>{ if(!tabSel)return true;
      if(w.dataset.hpTab==='__form__'){ const c=tabMenuEl&&tabMenuEl._hpContainer;
        const pn=c?Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).find(x=>x.dataset.tab===tabSel||x.dataset.tabTitle===tabSel):null;
        return !!(pn&&pn.querySelector('table,.cbi-section-table,button,input,select,textarea')); }
      if(!w.dataset.hpTab&&!w.dataset.hpTabTitle)return true;
      return w.dataset.hpTab===tabSel||w.dataset.hpTabTitle===tabSel; };
    const anyTabMatch=!!(tabSel && tabMenuEl && tabMenuEl._hpContainer && Array.from(tabMenuEl._hpContainer.querySelectorAll('[data-tab]')).some(p=>!(p.parentElement && p.parentElement.closest('[data-tab]')) && (p.dataset.tab===tabSel||p.dataset.tabTitle===tabSel))) || sorted.some(w=>w.dataset.hpTab&&w.dataset.hpTab!=='__form__'&&tabOk(w));
    const inactive = w => {
      /* The URLTest picker intentionally hides its original LuCI row and
         inserts the usable selector beside it. Do not hide the whole card. */
      const pool = w.querySelector(':scope > .hp-urltest-selector');
      if (pool) {
        if (sizeObserver && !observedPools.has(pool)) { sizeObserver.observe(pool); observedPools.add(pool); }
        return pool.style.display === 'none';
      }
      const row = w.querySelector(':scope > .cbi-value');
      if (row && (row.classList.contains('hidden') || row.style.display === 'none')) return true;
      const group = w.querySelector(':scope > .hp-grp-card');
      if (group) {
        const rows = Array.from(group.querySelectorAll('.cbi-value'));
        if (rows.length && rows.every(r => r.classList.contains('hidden') || r.style.display === 'none')) return true;
      }
      const section = w.querySelector(':scope > .cbi-section');
      return !!(section && !section.querySelector('input:not([type=hidden]),select,textarea,button,table,.cbi-section-table,.cbi-section-create'));
    };
    const shown=sorted.filter(w=>!inactive(w)&&(editing||!state.hidden[w.dataset.cardId])&&(!tabSel||!anyTabMatch||tabOk(w)));
    shown.forEach(w=>{const id=w.dataset.cardId,span=Math.min(cols,state.span[id]||4);
      w.style.width=(span*step-gap)+'px'; w.style.height='auto'; w.style.display='';});
    sorted.filter(w=>!shown.includes(w)).forEach(w=>{w.style.display='none';});
    const items=shown.map(w=>({id:w.dataset.cardId,c:state.col[w.dataset.cardId]==null?-1:Math.min(cols-Math.min(cols,state.span[w.dataset.cardId]||4),Math.round(state.col[w.dataset.cardId]*cols/4)),w:Math.min(cols,state.span[w.dataset.cardId]||4),h:w.offsetHeight})); /* V31 auto column unless dragged */
    const p=pack(items,cols,gap); lastRects=p.rects; board.style.height=p.height+'px';
    /* HP_REBUILD_V11 pack auto-join no holes; drag target sets order/col */
    shown.forEach(w=>{const r=p.rects[w.dataset.cardId]; if(!r||w.dataset.cardId===dragId)return;
      w.style.left=(r.c*step)+'px'; w.style.top=r.top+'px'; w.style.height=r.h+'px'; w.style.width=(r.w*step-gap)+'px'; /* V13/V31 stretch fill width+height, no hole/right blank */});
    refreshBars();
  }
  function syncOrder() { state.order = wraps().map(w => w.dataset.cardId); }
  function move(w, dir) {
    const list = wraps(), i = list.indexOf(w), j = i + dir;
    if (j < 0 || j >= list.length) return;
    if (dir < 0) board.insertBefore(w, list[j]); else board.insertBefore(list[j], w);
    syncOrder(); applyLayout();
  }
  function startDrag(ev,w){ /* Vantage dragMove: pointer -> column + target, live repack, ghost */
    if(!editing||(ev.button!=null&&ev.button!==0))return; ev.preventDefault();
    const id=w.dataset.cardId,rect=w.getBoundingClientRect(),br0=board.getBoundingClientRect();
    const gx=ev.clientX-rect.left,gy=ev.clientY-rect.top; dragId=id;
    const ghost=el('div','hp-ghost'); board.appendChild(ghost);
    w.classList.add('hp-dragging'); w.style.width=rect.width+'px'; w.style.left=(rect.left-board.getBoundingClientRect().left)+'px'; w.style.top=(rect.top-board.getBoundingClientRect().top)+'px';
    const onMove=e=>{ const br=board.getBoundingClientRect(),cols=colsNow(),gap=12,step=(br.width+gap)/cols;
      const span=Math.min(cols,state.span[id]||4);
      const maxX=Math.max(0,br.width-(span*step-gap));
      const x=Math.max(0,Math.min(maxX,e.clientX-br.left-gx)),y=Math.max(0,e.clientY-br.top-gy);
      w.style.left=x+'px'; w.style.top=y+'px';
      if (cols > 1 && span < cols) state.col[id]=Math.max(0,Math.min(4-(state.span[id]||4),Math.round(x/step)*(4/cols))); /* HP_COL_FIX_V2: preserve desktop column when a medium/mobile card spans the whole visible grid */
      state.pos=state.pos||{}; state.pos[id]={x:Math.max(0,Math.min(1,x/br.width)),y:Math.max(0,y)}; /* V9 no track snap */
      const px=e.clientX-br.left,py=e.clientY-br.top; let target=null,after=false;
      wraps().forEach(c=>{ if(c===w||state.hidden[c.dataset.cardId])return; const r=lastRects[c.dataset.cardId]; if(!r)return;
        const rx=r.c*step,rw=r.w*step-gap;
        if(px>=rx&&px<=rx+rw&&py>=r.top&&py<=r.top+r.h){target=c;after=py>r.top+r.h/2;} });
      if(target){ const list=wraps(),from=list.indexOf(w); board.removeChild(w);
        const ref=after?target.nextSibling:target; board.insertBefore(w,ref); syncOrder(); }
      applyLayout(); const r=lastRects[id];
      if(r){ghost.style.left=(r.c*step)+'px';ghost.style.top=r.top+'px';ghost.style.width=(r.w*step-gap)+'px';ghost.style.height=r.h+'px';}
      if(e.clientY<64)window.scrollBy(0,-8); else if(e.clientY>window.innerHeight-64)window.scrollBy(0,8);
    };
    const onUp=()=>{ document.removeEventListener('pointermove',onMove);document.removeEventListener('pointerup',onUp);document.removeEventListener('pointercancel',onUp);
      ghost.remove(); dragId=null; w.classList.remove('hp-dragging'); syncOrder(); applyLayout(); };
    document.addEventListener('pointermove',onMove);document.addEventListener('pointerup',onUp);document.addEventListener('pointercancel',onUp);
  }

  function subId(n){ if(n.dataset.hpSubId)return n.dataset.hpSubId;
    const base=n.dataset.name||n.id||((n.querySelector('.cbi-value-title')||n).textContent||'').trim().slice(0,40);
    let h=0; for(let i=0;i<base.length;i++)h=(h*31+base.charCodeAt(i))>>>0;
    n.dataset.hpSubId='s'+h.toString(36); return n.dataset.hpSubId; }
  function subParentKey(n, legacy){
    const w=n.closest('.hp-cardwrap'), parent=n.parentElement, base=(w?w.dataset.cardId:'root')+'/'+(parent?parent.className:'');
    if(legacy || !parent)return base;
    const parts=[];let p=parent;
    while(p && p!==w && p!==root){
      const siblings=p.parentElement?Array.from(p.parentElement.children).filter(x=>x.tagName===p.tagName):[];
      parts.push(p.tagName.toLowerCase()+':'+(p.id||p.dataset.tab||p.dataset.sectionId||siblings.indexOf(p)));
      p=p.parentElement;
    }
    return base+'/'+parts.reverse().join('/');
  }
  function subGroups(){
    const groups=new Map();root.querySelectorAll('.hp-subdrag').forEach(n=>{if(!groups.has(n.parentElement))groups.set(n.parentElement,[]);groups.get(n.parentElement).push(n);});return groups;
  }
  function saveSub(){try{
    const map={};subGroups().forEach(nodes=>{if(nodes.length)map[subParentKey(nodes[0])]=nodes.map(subId);});
    localStorage.setItem('hp-sub-order-v5',JSON.stringify(map));
  }catch(e){}}
  function restoreSub(){try{
    const map=JSON.parse(localStorage.getItem('hp-sub-order-v5')||'{}'), groups=subGroups(), counts={};
    groups.forEach(nodes=>{if(nodes.length){const k=subParentKey(nodes[0],true);counts[k]=(counts[k]||0)+1;}});
    groups.forEach((nodes,parent)=>{if(nodes.length<2)return;
      const key=subParentKey(nodes[0]),old=subParentKey(nodes[0],true),order=map[key] || (counts[old]===1?map[old]:null);
      if(!Array.isArray(order))return;
      const arranged=[];order.forEach(id=>{const n=nodes.find(x=>subId(x)===id && !arranged.includes(x));if(n)arranged.push(n);});
      nodes.forEach(n=>{if(!arranged.includes(n))arranged.push(n);});
      if(arranged.every((n,i)=>n===nodes[i]))return;
      const markers=nodes.map(()=>document.createComment('hp-order'));
      nodes.forEach((n,i)=>parent.replaceChild(markers[i],n));
      markers.forEach((m,i)=>parent.replaceChild(arranged[i],m));
    });
  }catch(e){}}
  function subDrag(node){ /* small cards/capsules: drag within flex group, placeholder auto-splices */
    if(node.dataset.hpSub)return; node.dataset.hpSub='1'; node.classList.add('hp-subdrag');
    node.addEventListener('pointerdown',ev=>{ if(!editing||(ev.button!=null&&ev.button!==0))return;
      const control=ev.target.closest('input,select,textarea,a,button,.cbi-dropdown,[role=button],[role=combobox]');
      if(control && control!==node)return;
      ev.preventDefault(); ev.stopPropagation(); const originalParent=node.parentElement, originalNext=node.nextSibling;
      const originalNodes=Array.from(originalParent.children).filter(n=>n.classList.contains('hp-subdrag'));
      const markers=originalNodes.map(n=>{const m=document.createComment('hp-order-slot'); originalParent.insertBefore(m,n); return m;});
      const r=node.getBoundingClientRect(),ph=el('div','hp-sub-ph');
      ph.style.width=r.width+'px';ph.style.height=r.height+'px'; node.parentElement.insertBefore(ph,node);
      const dx=ev.clientX-r.left,dy=ev.clientY-r.top;
      Object.assign(node.style,{position:'fixed',left:r.left+'px',top:r.top+'px',width:r.width+'px',zIndex:10001,pointerEvents:'none'});
      const mv=e=>{node.style.left=(e.clientX-dx)+'px';node.style.top=(e.clientY-dy)+'px';
        const under=document.elementFromPoint(e.clientX,e.clientY);
        const t=under&&under.closest?under.closest('.hp-subdrag'):null;
        if(t&&t!==node&&t.parentElement===ph.parentElement){const tr=t.getBoundingClientRect();
          const after=e.clientX>tr.left+tr.width/2||e.clientY>tr.top+tr.height/2;
          t.parentElement.insertBefore(ph,after?t.nextSibling:t);} };
      const up=(e)=>{document.removeEventListener('pointermove',mv);document.removeEventListener('pointerup',up);document.removeEventListener('pointercancel',up);
        if(e.type==='pointercancel' && originalParent.isConnected) originalParent.insertBefore(node,originalNext && originalNext.parentNode===originalParent?originalNext:null); else ph.parentElement.insertBefore(node,ph);ph.remove();
        const ordered=e.type==='pointercancel' ? originalNodes : Array.from(originalParent.children).filter(n=>originalNodes.includes(n));
        ordered.forEach(n=>n.remove()); markers.forEach((m,i)=>{if(ordered[i])m.replaceWith(ordered[i]);else m.remove();});
        ['position','left','top','width','zIndex','pointerEvents'].forEach(k=>node.style[k]=''); applyLayout();};
      document.addEventListener('pointermove',mv);document.addEventListener('pointerup',up);document.addEventListener('pointercancel',up); });
  }
  function tabKeysOf(node){ /* outermost [data-tab] panel = the main tab this row came from */
    let pn=node&&node.closest?node.closest('[data-tab]'):null,last=null;
    while(pn){ last=pn; pn=pn.parentElement?pn.parentElement.closest('[data-tab]'):null; }
    return last?[last.dataset.tab||'',last.dataset.tabTitle||'']:['','']; }
  function tabLiKey(li,menu){ const a=li.querySelector(':scope > a');
    const k=(a&&a.dataset&&(a.dataset.tab||a.dataset.tabTitle))||li.dataset.tab||li.dataset.tabTitle||'';
    if(k)return k;
    const c=menu._hpContainer; if(!c)return '';
    const panels=Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).filter(x=>!(x.parentElement&&x.parentElement.closest('[data-tab]')));
    const lis=Array.prototype.slice.call(menu.querySelectorAll(':scope > li'));
    const pn=panels[lis.indexOf(li)]; return pn?(pn.dataset.tab||pn.dataset.tabTitle||''):''; }
  function selectTab(menu,key,apply){ tabSel=key; root.__hpActiveTab=key; try { sessionStorage.setItem(TABKEY,key); } catch(e) {}
    Array.prototype.slice.call(menu.querySelectorAll(':scope > li')).forEach(li=>{
      const on=tabLiKey(li,menu)===key;
      li.classList.toggle('cbi-tab',on); li.classList.toggle('active',on); li.classList.toggle('cbi-tab-disabled',!on); });
    const c=menu._hpContainer;
    if(c)Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).forEach(pn=>{
      if(pn.parentElement&&pn.parentElement.closest('[data-tab]'))return;
      const on=pn.dataset.tab===key||pn.dataset.tabTitle===key;
      const was=pn.getAttribute('data-tab-active')==='true';
      pn.setAttribute('data-tab-active',on?'true':'false'); pn.style.display=on?'':'none';
      if(on&&!was)pn.dispatchEvent(new CustomEvent('cbi-tab-active',{detail:{tab:pn.dataset.tab}})); });
    if(apply!==false)applyLayout(); }
  function bindTabMenu(){ /* V31: tab bar lives outside the board, board never covers/intercepts it */
    const menu=root.querySelector('.cbi-section-node-tabbed ul.cbi-tabmenu, .cbi-section ul.cbi-tabmenu, ul.cbi-tabmenu');
    if(!menu)return; tabMenuEl=menu;
    if(!menu._hpContainer)menu._hpContainer=menu.closest('.cbi-section-node-tabbed,.cbi-section')||menu.parentElement;
    if(board.parentElement&&menu.nextSibling!==board)board.parentElement.insertBefore(menu,board);
    menu.classList.add('hp-tabbar');
    if(!menu.dataset.hpTabBound){ menu.dataset.hpTabBound='1';
      menu.addEventListener('click',ev=>{ const li=ev.target.closest?ev.target.closest('li'):null;
        if(!li||!menu.contains(li))return; const key=tabLiKey(li,menu); if(!key)return;
        ev.preventDefault(); selectTab(menu,key); }); }
    const lis=Array.prototype.slice.call(menu.querySelectorAll(':scope > li'));
    const wanted=tabSel&&lis.find(li=>tabLiKey(li,menu)===tabSel);
    const cur=wanted||lis.find(li=>li.classList.contains('cbi-tab')||li.classList.contains('active'))||lis[0];
    if(cur)selectTab(menu,tabLiKey(cur,menu),false); }
  function nestedKey(menu){
    const group=menu.nextElementSibling;
    if(!group||!group.querySelector('[data-tab]'))return '';
    const sec=group.getAttribute('data-section-id')||group.id||'';
    return sec+'|'+Array.from(menu.querySelectorAll(':scope > li[data-tab]')).map(li=>li.dataset.tab).join(',');
  }
  const NESTKEY='hp-client-subtabs:'+location.pathname;
  if(!root.__hpNestedTabs){try{root.__hpNestedTabs=JSON.parse(sessionStorage.getItem(NESTKEY)||'{}')}catch(e){root.__hpNestedTabs={}}}
  if(!root.__hpNestedTabCapture){root.__hpNestedTabCapture=true;root.addEventListener('click',ev=>{
    const li=ev.target.closest&&ev.target.closest('.cbi-tabmenu:not(.hp-tabbar)>li[data-tab]');
    if(!li||!root.contains(li))return;
    const k=nestedKey(li.parentElement);if(!k)return;root.__hpNestedTabs[k]=li.dataset.tab;
    try{sessionStorage.setItem(NESTKEY,JSON.stringify(root.__hpNestedTabs))}catch(e){}
  },true)}
  function restoreNested(){root.querySelectorAll('.cbi-tabmenu:not(.hp-tabbar)').forEach(menu=>{
    const k=nestedKey(menu),want=k&&root.__hpNestedTabs[k];if(!want)return;
    const li=Array.from(menu.querySelectorAll(':scope > li[data-tab]')).find(n=>n.dataset.tab===want);
    if(li&&!li.classList.contains('cbi-tab')){const link=li.querySelector(':scope > a');if(link)link.click()}
  })}
  function wrapCard(node, id, name, tab, tabTitle) {
    const w = el('div', 'hp-cardwrap'); w.dataset.cardId = id; w.dataset.hpTab = tab || ''; w.dataset.hpTabTitle = tabTitle || ''; /* V31 */
    const section = node.closest('[data-section-id]'); if (section) w.dataset.sectionId = section.dataset.sectionId;
    const bar = el('div', 'hp-cardbar');
    const handle = el('button', 'hp-drag', '⠿ 拖动');
    handle.title = '按住拖动排序';
    handle.addEventListener('pointerdown', ev => startDrag(ev, w));
    const up = el('button', null, '↑'); up.title = '上移';
    const down = el('button', null, '↓'); down.title = '下移';
    const narrower = el('button', null, '宽−');
    const wider = el('button', null, '宽＋');
    const widthVal = el('span', 'hp-widthval', '宽 4/4');
    const hide = el('button', 'hp-hidebtn', '隐藏');
    up.addEventListener('click', ev => { ev.preventDefault(); move(w, -1); });
    down.addEventListener('click', ev => { ev.preventDefault(); move(w, 1); });
    narrower.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.max(1, (state.span[id] || 4) - 1); applyLayout(); });
    wider.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.min(4, (state.span[id] || 4) + 1); applyLayout(); });
    hide.addEventListener('click', ev => { ev.preventDefault(); if (state.hidden[id]) delete state.hidden[id]; else state.hidden[id] = 1; applyLayout(); });
    bar.append(handle, el('span', 'hp-cardname', name), up, down, narrower, widthVal, wider, hide);
    w.appendChild(bar);
    board.appendChild(w);
    w.appendChild(node);
    if (sizeObserver) sizeObserver.observe(node);
    return w;
  }
  function pageFixes() {
    /* DNS 行左对齐 + 海外 DNS 为空提示 */
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      const name = row.dataset.name || '';
      if (name !== 'dns_server' && name !== 'china_dns_server') return;
      row.classList.add('hp-dns-row');
      const field = row.querySelector('.cbi-value-field');
      if (!field || field.querySelector('.hp-dns-warn')) return;
      const items = field.querySelectorAll('.cbi-dynlist > .item, input[type="hidden"][value]');
      const has = Array.prototype.some.call(items, n => (n.value || n.textContent || '').trim());
      if (!has) field.appendChild(el('span', 'hp-dns-warn', (name === 'dns_server' ? '海外 DNS 为空' : '国内 DNS 为空') + '：保存前请选一个，或重装层脚本自动补默认'));
    });

  }
  function collapseDefaultOff() {
    pageFixes();
    /* OpenVPN 测速组 1/2/3 关着时，整组行收起只留开关行+展开箭头 */
    [1, 2, 3].forEach(i => {
      const onRow = root.querySelector('.cbi-value[data-name="hp_ovpn_g' + i + '_on"]');
      if (!onRow) return;
      const cb = onRow.querySelector('input[type="checkbox"]');
      const rows = Array.prototype.slice.call(root.querySelectorAll('.cbi-value[data-name^="hp_ovpn_g' + i + '_"]')).filter(r => r !== onRow);
      const apply = () => { const off = cb && !cb.checked; rows.forEach(r => { r.style.display = off && !onRow.dataset.hpExpanded ? 'none' : ''; }); };
      if (!onRow.dataset.hpCollapse) {
        onRow.dataset.hpCollapse = '1';
        const titleEl = onRow.querySelector('.cbi-value-field') || onRow.querySelector('.cbi-value-title') || onRow;
        const btn = el('button', 'hp-collapse-btn', '▸ 展开');
        btn.addEventListener('click', ev => { ev.preventDefault(); onRow.dataset.hpExpanded = onRow.dataset.hpExpanded ? '' : '1'; btn.textContent = onRow.dataset.hpExpanded ? '▾ 收起' : '▸ 展开'; apply(); });
        titleEl.appendChild(btn);
        if (cb) cb.addEventListener('change', apply);
      }
      apply();
    });
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      if (row.dataset.hpCollapse) return;
      const name = row.dataset.name || '';
      const cb = row.querySelector('input[type="checkbox"]');
      if (!cb || cb.checked) return;
      const text = row.textContent || '';
      if (name !== 'hp_ovpn_refill' && name !== 'hp_ovpn_groups' && text.indexOf('默认关') < 0) return;
      row.dataset.hpCollapse = '1';
      row.classList.add('hp-collapsed');
      const titleEl = row.querySelector('.cbi-value-field') || row.querySelector('.cbi-value-title') || row;
      const btn = el('button', 'hp-collapse-btn', '▸ 展开');
      btn.addEventListener('click', ev => {
        ev.preventDefault();
        const on = row.classList.toggle('hp-collapsed');
        btn.textContent = on ? '▸ 展开' : '▾ 收起';
      });
      titleEl.appendChild(btn);
      cb.addEventListener('change', () => {
        if (cb.checked) { row.classList.remove('hp-collapsed'); btn.textContent = '▾ 收起'; }
      });
    });
  }
  function collect() {
    if (!root.contains(board)) return;
    root.querySelectorAll('*').forEach(e=>{if(e.children.length===0&&/vundefined/.test(e.textContent||''))e.textContent=e.textContent.replace(/vundefined/g,'未安装/未检测');});
    /* HP_REBUILD_V13 collect mainfront/headline even in editing */
    collapseDefaultOff();
    /* HP_REBUILD_V2: status + theme toggle move into headline card (movable, first) */
    const hl0 = root.querySelector('#hp-headline');
    if (hl0) ['#status_bar', '#hp-mode-toggle'].forEach(sel => {
      const n = root.querySelector(sel);
      if (n && !hl0.contains(n)) hl0.appendChild(n);
    });
    /* HP_REBUILD_V2: OpenVPN four rows = independent sub-card inside its tab */
    if (!root.querySelector('.hp-ovpn-card')) {
      const names = ['hp_ovpn_auto_interval', 'hp_ovpn_auto_tolerance', 'hp_ovpn_relay', 'hp_ovpn_front_exclude'];
      const rows = names.map(n => root.querySelector('.cbi-value[data-name="' + n + '"]')).filter(Boolean);
      if (rows.length && rows[0].parentElement) {
        const card = el('div', 'hp-ovpn-card');
        card.appendChild(el('h4', null, 'OpenVPN · VPN 独立组'));
        rows[0].parentElement.insertBefore(card, rows[0]);
        const section = rows[0].closest('[data-section-id]'); const tab = tabKeysOf(rows[0])[0];
        rows.forEach(r => { const rs = r.closest('[data-section-id]');
          if ((rs ? rs.dataset.sectionId : '') === (section ? section.dataset.sectionId : '') && tabKeysOf(r)[0] === tab) card.appendChild(r); });
      }
    }
    /* HP_REBUILD_V22: OpenVPN/VPN = ONE independent group card, fully separate from
       main node and routing groups. Sweep EVERY VPN row: hp_ovpn_* (auto/refill/groups
       1-3 on/name/sub/kw/bak), tunnel rows hp_front_ and hp_tunnel_ (front interval,
       tunnel fail count, cap) and any row titled OpenVPN/隧道/测速组 N. Runs even after
       the card entered the board so late-rendered rows still join the same card. */
    (function ovpnGroup() {
      const card = root.querySelector('.hp-ovpn-card');
      if (!card) return;
      const cardSection = card.closest('[data-section-id]') || card.closest('.hp-cardwrap[data-section-id]');
      const cardSectionId = cardSection && cardSection.dataset.sectionId;
      const cardTab = card.closest('.hp-cardwrap') ? card.closest('.hp-cardwrap').dataset.hpTab : tabKeysOf(card)[0];
      const h = card.querySelector(':scope > h4');
      if (h) h.textContent = 'OpenVPN · VPN 独立组';
      const isVpn = row => {
        const nm = row.dataset.name || '';
        if (/^(hp_ovpn_|hp_front_|hp_tunnel_|_hp_ovpn_)/.test(nm)) return true;
        const t = row.querySelector('.cbi-value-title');
        const title = ((t ? t.textContent : '') || '').replace(/▸ 展开|▾ 收起/g, '').trim();
        return /OpenVPN|隧道节点|隧道前置/.test(title) || /^测速组 [1-3][：:]/.test(title) || /^多个 OpenVPN/.test(title);
      };
      root.querySelectorAll('.cbi-section .cbi-value').forEach(row => {
        if (row.closest('.modal,.hp-ovpn-card,.hp-us,table') || row.querySelector('.cbi-section,table,[data-tab]') || (row.parentElement && row.parentElement.closest('.cbi-value'))) return;
        if (!isVpn(row)) return;
        const section = row.closest('[data-section-id]'); const tab = row.closest('.hp-cardwrap') ? row.closest('.hp-cardwrap').dataset.hpTab : tabKeysOf(row)[0];
        if ((section && section.dataset.sectionId || '') !== (cardSectionId || '') || (tab || '') !== (cardTab || '')) return;
        const wrap = row.closest('#hp-cardboard .hp-cardwrap');
        card.appendChild(row);
        if (wrap && !wrap.querySelector('.cbi-value')) wrap.remove(); /* late row had own fn card: drop empty shell */
      });
    })();
    /* HP_REBUILD_V21: routing functional groups = own cards. Tabbed form rows live inside
       .cbi-section-node, which V19 excluded, so the whole routing group never split. */
    (function groupify() {
      const GROUPS = [
        { id: 'grp-route', name: '路由方式组', re: /^(routing_port|proxy_mode|bypass_china|reject_quic|ipv6_support|ipv6|clash_panel.*|hp_clash.*)$/, tre: /^(路由端口|代理模式|绕过中国流量|拒绝非大陆 QUIC|IPv6 支持|Clash 面板.*)$/ },
        { id: 'grp-test', name: '自动测速组', re: /(^|_)urltest_(interval|tolerance|idle_timeout)$/, tre: /^(测试间隔|测试容差)$/ },
        { id: 'grp-failover', name: '故障转移组', re: /(^|_)(urltest_failover|fallback_nodes|blacklist_timeout)$/, tre: /^(Failover 模式|故障转移节点|黑名单超时)$/ },
        { id: 'grp-balance', name: '负载均衡组', re: /(^|_)balancer_(nodes|strategy)$/, tre: /^(负载均衡节点|策略)$/ }
      ];
      const rows = Array.prototype.slice.call(root.querySelectorAll('.cbi-section .cbi-value')).filter(row =>
        !row.closest('#hp-cardboard,.modal,#hp-mainfront,.hp-ovpn-card,.hp-grp-card,.hp-netq,.hp-score,.hp-us,table') && !row.querySelector('.cbi-section,table,[data-tab]') && !(row.parentElement && row.parentElement.closest('.cbi-value')));
      const bucket = {}; let lastGrp = null, lastScope = null;
      rows.forEach(row => {
        const t = row.querySelector('.cbi-value-title');
        const title = ((t ? t.textContent : '') || '').replace(/▸ 展开|▾ 收起/g, '').trim();
        const nm = row.dataset.name || '';
        const sec = row.closest('[data-section-id]'); const tab = tabKeysOf(row)[0];
        const scope = (sec ? sec.dataset.sectionId : '') + '|' + tab;
        let g = GROUPS.find(x => x.re.test(nm) || x.tre.test(title));
        if (!g && (/interrupt/.test(nm) || title === '中断现有连接') && lastGrp && scope === lastScope) g = lastGrp;
        if (!g) return;
        lastGrp = g; lastScope = scope;
        const key = g.id + '|' + scope;
        (bucket[key] = bucket[key] || { g, rows: [], scope }).rows.push(row);
      });
      Object.keys(bucket).forEach(key => {
        const b = bucket[key], id = b.g.id;
        let card = Array.from(root.querySelectorAll('.hp-grp-card[data-grp]')).find(c => c.dataset.grp === id && c.dataset.hpScope === b.scope);
        if (card && card.closest('#hp-cardboard')) return;
        if (!card) {
          card = el('div', 'hp-grp-card'); card.dataset.grp = id; card.dataset.hpScope = b.scope;
          card.appendChild(el('h4', null, b.g.name));
          if (b.rows[0].parentElement) b.rows[0].parentElement.insertBefore(card, b.rows[0]);
        }
        b.rows.forEach(r => card.appendChild(r));
      });
    })();
    const actions = root.querySelector('.cbi-page-actions');
    if (actions && root.lastElementChild !== actions) root.appendChild(actions);
    if (applying) return;
    const found = [];
    const add = (node, id, name, rank, tabOverride) => { if (!node) return;
      const owner = node.closest('#hp-cardboard .hp-cardwrap');
      if (owner && (!(id === 'netq' || id === 'score') || owner.dataset.cardId === id)) return;
      const tk=tabOverride?[tabOverride,'']:tabKeysOf(node);
      found.push({ node, id, name, rank, tab: tk[0], tabTitle: tk[1] }); };
    add(root.querySelector('#hp-headline'), 'headline', '片头 · 状态与主题', -1);
    add(root.querySelector('#hp-mainfront'), 'mainfront', '主要开关', 0);
    add(root.querySelector('.hp-netq'), 'netq', '网络质量测速', 1);
    add(root.querySelector('.hp-score'), 'score', '综合评分排行', 2);
    [['grp-route','路由方式组',5],['grp-test','自动测速组',6],['grp-failover','故障转移组',7],['grp-balance','负载均衡组',8]].forEach(a => {
      root.querySelectorAll('.hp-grp-card[data-grp="' + a[0] + '"]').forEach((card, i) => add(card, i ? a[0] + '-' + sid(card.dataset.hpScope) : a[0], a[1], a[2]));
      if (!state.span[a[0]]) state.span[a[0]] = 2; /* V21 group half width, pack auto-join */
    });
    add(root.querySelector('.hp-ovpn-card'), 'ovpn', 'OpenVPN · VPN 独立组', 9); if(!state.span.ovpn)state.span.ovpn=2; /* V22 VPN whole group full width default, resizable */
    if (!state.span.headline) state.span.headline=4; if (!state.span.mainfront) state.span.mainfront=4;
    if (!state.span.score) state.span.score = 2; /* V13 default half, pack fills beside headline */
    if (!state.span.netq) state.span.netq = 2; /* V13 netq+score side by side, no hole */
    /* HP_REBUILD_V21: remaining function rows = own cards; tabbed rows are inside
       .cbi-section-node so it must NOT be excluded (that kept routing whole in V19/V20) */
    let fnN = 0;
    root.querySelectorAll('.cbi-section .cbi-value').forEach(row => {
      if (row.closest('#hp-cardboard,.modal,#hp-mainfront,.hp-ovpn-card,.hp-grp-card,.hp-netq,.hp-score,.hp-us,table')) return;
      if (row.querySelector('.cbi-section,table,[data-tab]') || (row.parentElement && row.parentElement.closest('.cbi-value'))) return;
      /* VPN rows from another section/tab remain separate rather than being silently dropped. */
      const t = row.querySelector('.cbi-value-title');
      const nm = ((t ? t.textContent : '') || row.dataset.name || '功能').replace(/▸ 展开|▾ 收起/g, '').trim().slice(0, 28) || '功能';
      const fid = 'fn-' + sid(row.dataset.name || nm);
      fnN++;
      add(row, fid, nm, 20 + fnN);
      if (!state.span[fid]) state.span[fid] = (row.dataset.name === 'main_urltest_nodes' || row.querySelector('textarea')) ? 4 : 2;
    });
    let secN = 0;
    root.querySelectorAll('.cbi-section').forEach(sec => {
      if (sec.closest('#hp-cardboard,#hp-headline,#hp-mainfront,.modal')) return;
      if (sec.closest('[data-tab]') && !sec.querySelector(':scope > ul.cbi-tabmenu')) return;
      if (sec.parentElement && sec.parentElement.closest('.cbi-section')) return;
      if (!sec.querySelector('.cbi-section-node, table')) {
        if (sec.textContent.trim() || sec.querySelector('input,select,textarea,button')) add(sec, 'sec-' + sid(sec.id || 'content'), '状态或设置', 10);
        return;
      }
      if (sec.querySelector(':scope > ul.cbi-tabmenu') || sec.classList.contains('cbi-section-node-tabbed')) {
        add(sec, 'form', '规则表格', 10, '__form__'); if (!state.span.form) state.span.form = 4; return; /* V31 form card shows only on tabs with leftover table/controls */
      }
      const h = sec.querySelector(':scope > h3, :scope > legend');
      const name = h ? (h.textContent || '').trim().slice(0, 24) : '';
      secN++;
      let nm = name;
      if (!nm) { const t = sec.querySelector('.cbi-tabmenu > li > a, .cbi-value-title'); nm = t ? (t.textContent || '').trim().slice(0, 24) : ''; }
      const sidv='sec-' + sid(sec.id || nm || ('s' + secN)); add(sec, sidv, nm || ('设置分区 ' + secN), 10 + secN); if(!state.span[sidv])state.span[sidv]=4; if(state.col[sidv]==null)state.col[sidv]=0; /* V17 section full width no left blank */
    });
    found.sort((a, b) => a.rank - b.rank);
    let changed = false;
    const used = {};
    wraps().forEach(w => { used[w.dataset.cardId] = 1; });
    found.forEach(f => {
      let id = f.id, n = 2;
      while (used[id]) id = f.id + '-' + (n++);
      used[id] = 1;
      wrapCard(f.node, id, f.name, f.tab, f.tabTitle);
      if (defaults.indexOf(id) < 0) defaults.push(id);
      changed = true;
    });
    /* HP_REBUILD_V5 subdivide: tab panels + OpenVPN as own cards; capsules sub-drag */
    bindTabMenu(); /* HP_REBUILD_V31 tab bar out of board + click switching */
    root.querySelectorAll('#hp-mainfront .hp-front-row, #hp-mainfront .hp-main-card, .hp-ovpn-card .cbi-value, .hp-grp-card .cbi-value, .cbi-dynlist > .item, .hp-netq-card, .hp-score-row, .hp-main-card, .cbi-section > h3, .cbi-section-node').forEach(subDrag); if (!editing) restoreSub(); /* Restore only outside editing */
    if (true) { /* HP_REBUILD_V5 always repack */
      const rankOf = (id) => id === 'headline' ? -5 : id === 'mainfront' ? -4 : id === 'fn-enabled' ? -3 : id === 'fn-main-node' ? -2 : id === 'fn-routing-mode' ? -1 : id === 'netq' ? 1 : id === 'score' ? 2 : 10 + defaults.indexOf(id);
      defaults.sort((a, b) => rankOf(a) - rankOf(b));
      applyLayout();
    }
  }
  function setEditing(on) {
    editing = on;
    board.classList.toggle('editing', on);
    btnEdit.style.display = on ? 'none' : '';
    btnDone.style.display = on ? '' : 'none';
    btnCancel.style.display = on ? '' : 'none';
    btnReset.style.display = on ? '' : 'none';
    refreshBars(); applyLayout();
  }
  btnEdit.addEventListener('click', ev => {
    ev.preventDefault(); collect(); snapshot = clone(state); syncOrder(); snapshot.order = state.order.slice();
    subSnapshot = subGroups();
    setEditing(true);
    status.textContent = '每个功能组独立卡片全可拖，宽−/宽＋缩放，自动接合，点「完成并保存」存到' + saveWhere;
  });
  btnCancel.addEventListener('click', ev => {
    ev.preventDefault();
    if (snapshot) { state = clone(snapshot); }
    if (subSnapshot) subSnapshot.forEach((nodes, parent) => {
      const wanted = nodes.filter(n => n.parentElement === parent);
      const current = Array.from(parent.children).filter(n => wanted.includes(n));
      const positions = current.map(n => { const m = document.createComment('hp-order'); parent.replaceChild(m, n); return m; });
      positions.forEach((m, i) => parent.replaceChild(wanted[i], m));
    });
    setEditing(false); applyLayout(); status.textContent = '已取消，未保存改动';
  });
  btnReset.addEventListener('click', ev => {
    ev.preventDefault();
    state = { order: defaults.slice(), hidden: {}, span: {}, col: {}, pos: {} };
    snapshot = clone(state); applyLayout();
    fs.exec(SCRIPT, ['reset']).then(r => { if (!r || r.code !== 0) throw new Error('reset failed');
      try { localStorage.removeItem(LSKEY); } catch (e) {}
      saveWhere = '路由器'; status.textContent = '已复位为默认排版（布局存路由器）'; })
      .catch(() => { let stored = false; try { localStorage.setItem(LSKEY, serialize()); stored = true; } catch (e) {}
        saveWhere = '浏览器'; status.textContent = stored ? '路由器复位失败，默认排版已存当前浏览器' : '复位未能保存，路由器和浏览器均不可用'; });
  });
  btnDone.addEventListener('click', ev => {
    ev.preventDefault(); syncOrder(); saveSub();
    const data = serialize();
    fs.exec(SCRIPT, ['set', data]).then(r => { if (!r || r.code !== 0) throw new Error('save failed');
      saveWhere = '路由器';
      try { localStorage.removeItem(LSKEY); } catch (e) {}
      setEditing(false); status.textContent = '布局已保存到路由器，刷新和换浏览器都保持';
    }).catch(() => {
      saveWhere = '浏览器';
      let stored = false; try { localStorage.setItem(LSKEY, data); stored = true; } catch (e) {}
      setEditing(false); status.textContent = stored ? '路由器保存失败，布局已存当前浏览器' : '布局保存失败，路由器和浏览器均不可用';
    });
  });
  collect();
  restoreNested();
  fs.exec(SCRIPT, ['get']).then(r => {
    if (!r || r.code !== 0) throw new Error('load failed');
    const data = String(r.stdout || '').trim();
    let ls = ''; try { ls = localStorage.getItem(LSKEY) || ''; } catch (e) {}
    if (!editing && ls) { state = parse(ls); saveWhere = '浏览器'; }
    else if (!editing && data) { state = parse(data); saveWhere = '路由器'; }
    collect(); applyLayout();
  }).catch(() => {
    try { const ls = localStorage.getItem(LSKEY); if (!editing && ls) { state = parse(ls); saveWhere = '浏览器'; } } catch (e) {}
    collect(); applyLayout();
  });
  let collectQ = false;
  const collectSoon = () => {
    if (collectQ) return; collectQ = true;
    setTimeout(() => { collectQ = false; try { collect(); } catch (e) {} }, 150);
  };
  let rootObserver = null, depObserver = null;
  const onResize = () => { if (!editing && root.contains(board)) applyLayout(); };
  if (window.MutationObserver) {
    rootObserver = new MutationObserver(records => {
      if (!root.contains(board)) {
        rootObserver.disconnect(); if (depObserver) depObserver.disconnect();
        if (sizeObserver) sizeObserver.disconnect(); window.removeEventListener('resize', onResize);
        const extras = [board.querySelector('.hp-netq'), board.querySelector('.hp-score')].filter(Boolean);
        for (const r of records) for (const n of r.removedNodes || []) {
          if (n.nodeType === 1 && n.tagName === 'STYLE' && /\.hp-score/.test(n.textContent || '')) root.appendChild(n);
        }
        extras.forEach(n => root.appendChild(n));
        attach(root); return;
      }
      if (applying) return; /* V13 late mainfront collect */
      for (const r of records) {
        if (r.target && r.target.closest && r.target.closest('#hp-cardboard,#hp-cards-toolbar')) continue;
        for (const n of r.addedNodes || []) {
          if (n.nodeType === 1 && n.id !== 'hp-cardboard' && !(n.closest && n.closest('#hp-cardboard')) &&
              ((n.matches && n.matches('#hp-mainfront,.hp-netq,.hp-score,.cbi-section,.cbi-value')) ||
               (n.querySelector && n.querySelector('#hp-mainfront,.hp-netq,.hp-score,.cbi-section,.cbi-value')))) { collectSoon(); return; }
        }
      }
    });
    rootObserver.observe(root, { childList: true, subtree: true });
  }
  [100,400,1200,3000,6000].forEach(t => setTimeout(collectSoon, t)); /* HP_REBUILD_V15 late mainfront force collect */
  if (window.MutationObserver) {
    let depTimer = null;
    depObserver = new MutationObserver(records => { if (!records.some(r => r.target.matches && r.target.matches('.cbi-value,.hp-urltest-selector'))) return;
      if (!depTimer) depTimer = setTimeout(() => { depTimer = null; applyLayout(); }, 50);
    }); depObserver.observe(board, {subtree:true,attributes:true,attributeFilter:['class','style']});
  }
  window.addEventListener('resize', onResize);
}
return baseclass.extend({ attach: attach });
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-fastdeps.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require form';
'require dom';
'require ui';
'require rpc';
'require request';
const M = form.Map.prototype;
if (!M.__hpFastDeps) {
	M.__hpFastDeps = true;
	const origFind = M.findElements, origCheck = M.checkDepends;
	const ATTRS = { 'data-field': 1, 'data-section-id': 1, 'id': 1 };

	M.findElements = function(...args) {
		const idx = this.__hpIdx;
		if (idx && args.length == 2 && ATTRS[args[0]] && (args[0] != 'id' || String(args[1]).indexOf('cbid.') == 0))
			return idx[args[0]].get(String(args[1])) || [];
		return origFind.apply(this, args);
	};

	M.checkDepends = function(ev, n) {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function')
			return origCheck.call(this, ev, n);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a in ATTRS) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origCheck.call(this, ev, n); }
		finally { this.__hpIdx = null; }
	};
}

if (!M.__hpFastDepsV2) {
M.__hpFastDepsV2 = true;
const origLookup = M.lookupOption;
M.lookupOption = function(name, section_id, config_name) {
		const idx = this.__hpIdx;
		if (!idx || typeof name != 'string') return origLookup.call(this, name, section_id, config_name);
		/* 与原版相同的结果，只是不用 String.format，并直接查索引 */
		const id = (name.indexOf('.') > -1) ? 'cbid.' + name : 'cbid.' + (config_name == null ? this.config : config_name) + '.' + section_id + '.' + name;
		const lk = idx.lk || (idx.lk = new Map());
		if (lk.has(id)) return lk.get(id);
		const list = idx['data-field'].get(id);
		const elem = list ? list[0] : null;
		const inst = elem ? dom.findClassInstance(elem) : null;
		const r = (inst instanceof form.AbstractValue) ? [ inst, id.split(/\./)[2] ] : null;
		lk.set(id, r);
		return r;
	};
const AV = form.AbstractValue && form.AbstractValue.prototype;
if (AV && typeof AV.cbid == 'function') {
		const origCbid = AV.cbid;
		AV.cbid = function(section_id) {
			if (section_id == null || section_id === '') return origCbid.call(this, section_id);
			const cfg = this.uciconfig || (this.section && this.section.uciconfig) || (this.map && this.map.config);
			let c = this.__hpCbidC;
			if (!c || c.cfg !== cfg || c.opt !== this.option) c = this.__hpCbidC = { cfg: cfg, opt: this.option, m: new Map() };
			let v = c.m.get(section_id);
			if (v === undefined) { v = origCbid.call(this, section_id); c.m.set(section_id, v); }
			return v;
		};
	}
const TS = form.TableSection && form.TableSection.prototype;
if (TS && typeof TS.stabilizeActionColumnWidth == 'function') {
		TS.stabilizeActionColumnWidth = function(tableEl) {
			if (!tableEl || !tableEl.querySelector) return;
			const divs = tableEl.querySelectorAll('td.cbi-section-actions > div');
			let max = 0;
			for (let i = 0; i < divs.length && i < 40; i++) max = Math.max(max, divs[i].offsetWidth || 0);
			const saved = parseInt(tableEl.dataset.actionColWidth || '0', 10) || 0;
			if (max <= 0 && saved > 0) max = saved;
			if (max <= 0) return;
			tableEl.dataset.actionColWidth = String(max);
			tableEl.style.setProperty('--hp-actw', max + 'px');
			tableEl.classList.add('hp-actw');
			if (!tableEl.__actionColResizeAttached) {
				tableEl.__actionColResizeAttached = true;
				window.addEventListener('resize', () => { delete tableEl.dataset.actionColWidth; this.stabilizeActionColumnWidth(tableEl); });
			}
		};
	}
if (!document.getElementById('hp-fastdeps-css')) {
		const st = document.createElement('style');
		st.id = 'hp-fastdeps-css';
		st.textContent = [
			'table.hp-actw th.cbi-section-actions,table.hp-actw td.cbi-section-actions{min-width:var(--hp-actw);width:var(--hp-actw)}',
			/* 节点卡片：屏幕外的卡片跳过排版/绘制（Ctrl+F 仍可搜索），几千个节点首屏排版从秒级降到毫秒级 */
			'#view tbody.hp-nodes>tr.hp-ncard{content-visibility:auto;contain-intrinsic-size:auto 76px}',
			'#view .cbi-value-field,#view .cbi-dynlist,#view .cbi-section,#view .cbi-map{min-width:0;max-width:100%}',
			'#view .cbi-dynlist>.item{max-width:100%;min-width:0;overflow:hidden;box-sizing:border-box}',
			'#view .cbi-dynlist>.item>span{display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}',
			'#view .cbi-value-field input[type=text],#view .cbi-value-field input[type=password],#view .cbi-dynlist .add-item input{max-width:100%;min-width:0;text-overflow:ellipsis}',
			'#view textarea{max-width:100%;box-sizing:border-box;word-break:break-all}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st);
	}
if (!document.getElementById('hp-dlwrap-css')) {
		const st2 = document.createElement('style');
		st2.id = 'hp-dlwrap-css';
		st2.textContent = [
			'html body #view .cbi-dynlist{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item>span{display:block !important;flex:0 1 auto !important;min-width:0 !important;max-width:100% !important;overflow:hidden !important;text-overflow:ellipsis !important;white-space:nowrap !important;cursor:pointer}',
			'html body #view .cbi-dynlist>.item.hp-wrap{border-radius:16px !important;height:auto !important}',
			'html body #view .cbi-dynlist>.item.hp-wrap>span{white-space:normal !important;word-break:break-all !important;overflow-wrap:anywhere !important;text-overflow:clip !important;line-height:1.45}',
			'html body #view .cbi-dynlist>.add-item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.add-item>input{min-width:0 !important;text-overflow:ellipsis}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st2);
	}
const hpClampDyn = () => {
		const vw = document.documentElement.clientWidth || window.innerWidth || 0;
		if (!vw) return;
		document.querySelectorAll('#view .cbi-dynlist').forEach((dl) => {
			/* 隐藏标签页里的列表量不到位置（left=0），先跳过，切到该标签时再算 */
			if (!dl.offsetParent || !dl.getBoundingClientRect().width) return;
			const left = dl.getBoundingClientRect().left + (window.scrollX || 0) - (document.documentElement.scrollLeft || 0);
			const max = Math.max(180, Math.floor(vw - Math.max(0, left) - 28));
			if (dl.__hpMax !== max) { dl.__hpMax = max; dl.style.setProperty('--hp-dlmax', max + 'px'); }
		});
	};
let hpClampQ = false;
const hpClampSoon = () => { if (hpClampQ) return; hpClampQ = true; requestAnimationFrame(() => { hpClampQ = false; try { hpClampDyn(); } catch (e) {} }); };
window.addEventListener('resize', hpClampSoon, { passive: true });
document.addEventListener('click', (ev) => { if (ev.target && ev.target.closest && ev.target.closest('.cbi-tabmenu')) setTimeout(hpClampSoon, 50); }, true);
document.addEventListener('cbi-dynlist-change', hpClampSoon, true);
const hpWatchView = () => {
		const v = document.getElementById('view');
		if (!v || v.__hpDlWatch || !window.MutationObserver) return;
		v.__hpDlWatch = true;
		new MutationObserver(hpClampSoon).observe(v, { childList: true, subtree: true });
		hpClampSoon();
	};
if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpWatchView); else hpWatchView();
setTimeout(hpWatchView, 800);
document.addEventListener('click', (ev) => {
		const it = ev.target && ev.target.closest && ev.target.closest('#view .cbi-dynlist>.item');
		const sp = it && it.querySelector(':scope>span');
		if (!sp) return;
		/* 右侧 ✕ 区域交给原版删除 */
		const aw = parseFloat(getComputedStyle(it, '::after').width) || 44;
		if (it.getBoundingClientRect().right - ev.clientX <= aw) return;
		if (!it.classList.contains('hp-wrap') && sp.scrollWidth <= sp.clientWidth + 1) return;
		it.classList.toggle('hp-wrap');
	}, true);
}

if (!M.__hpSaveIdx) {
	M.__hpSaveIdx = true;
	const origParse = M.parse;
	M.parse = function() {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function') return origParse.apply(this, arguments);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a of [ 'data-field', 'data-section-id', 'id' ]) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origParse.apply(this, arguments); }
		finally { this.__hpIdx = null; }
	};
}

if (!window.__hpBgRaf && typeof window.requestAnimationFrame === 'function' && typeof MessageChannel === 'function') {
	window.__hpBgRaf = true;
	const origRaf = window.requestAnimationFrame.bind(window);
	const origCancel = window.cancelAnimationFrame ? window.cancelAnimationFrame.bind(window) : () => {};
	const pend = new Map();
	const mq = [];
	let mc = null, winT = 0, winN = 0;
	const drain = () => { const l = mq.splice(0); for (const f of l) { try { f(); } catch (e) { console.error(e); } } };
	const kick = (run) => {
		const n = Date.now();
		if (n - winT > 1000) { winT = n; winN = 0; }
		if (++winN > 30) { setTimeout(run, 250); return; }
		mq.push(run);
		if (!mc) { mc = new MessageChannel(); mc.port1.onmessage = drain; }
		mc.port2.postMessage(0);
	};
	window.requestAnimationFrame = function(cb) {
		let done = false, id = 0;
		const run = (ts) => {
			if (done) return;
			done = true; pend.delete(id);
			cb(typeof ts === 'number' ? ts : (window.performance ? performance.now() : Date.now()));
		};
		id = origRaf(run);
		pend.set(id, { run: run, stop: () => { done = true; } });
		if (document.hidden) kick(run);
		return id;
	};
	window.cancelAnimationFrame = function(id) {
		const p = pend.get(id);
		if (p) { p.stop(); pend.delete(id); }
		return origCancel(id);
	};
	/* 刚排上队、还没等到画面刷新就切走的，切走那一刻立即补发 */
	document.addEventListener('visibilitychange', () => {
		if (!document.hidden) return;
		for (const p of Array.from(pend.values())) kick(p.run);
	});
}

if (!ui.changes.__hpBgApply) {
	ui.changes.__hpBgApply = true;
	const KEY = 'hp-bg-apply';
	const callChanges = rpc.declare({ object: 'uci', method: 'changes', expect: { changes: {} } });
	const callSvc = rpc.declare({ object: 'service', method: 'list', params: [ 'name' ], expect: { '': {} } });
	const origApply = ui.changes.apply;

	const svcState = () => L.resolveDefault(callSvc('homeproxy'), {}).then((res) => {
		const inst = (res && res.homeproxy && res.homeproxy.instances) || {};
		const pids = [], names = [];
		let running = false;
		for (const n in inst) { names.push(n); if (inst[n].running) { running = true; if (inst[n].pid) pids.push(inst[n].pid); } }
		return { running: running, pids: pids.sort().join(','), names: names };
	});

	let box = null, hideT = null, shownAt = 0, shownKind = '';
	const hm = () => { const d = new Date(); return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2); };
	const toast = (text, kind, sticky) => {
		shownAt = Date.now(); shownKind = kind || 'info';
		if (!box || !box.isConnected) {
			box = document.createElement('div');
			box.id = 'hp-bgapply-toast';
			box.setAttribute('role', 'status');
			box.style.cssText = 'position:fixed;right:18px;bottom:18px;z-index:100000;max-width:min(420px,calc(100vw - 36px));padding:12px 38px 12px 14px;border-radius:14px;font-size:14px;line-height:1.5;white-space:pre-line;box-shadow:0 8px 28px rgba(8,40,90,.28);color:#0b2545;background:#fff;border:1px solid #cfe0f5;transition:opacity .2s';
			const x = document.createElement('span');
			x.textContent = '×';
			x.style.cssText = 'position:absolute;right:10px;top:6px;cursor:pointer;font-size:18px;opacity:.6';
			x.onclick = () => { box.remove(); };
			box.appendChild(x);
			box.appendChild(document.createElement('div'));
			document.body.appendChild(box);
		}
		const colors = { info: [ '#fff', '#cfe0f5' ], done: [ '#eefaf1', '#9ad3a8' ], error: [ '#fff1f0', '#f0a29b' ], warn: [ '#fff8e6', '#f2cf7a' ] }[kind || 'info'];
		box.style.background = colors[0]; box.style.borderColor = colors[1];
		box.lastChild.textContent = text;
		clearTimeout(hideT);
		if (!sticky) hideT = setTimeout(() => { if (box) box.remove(); }, 8000);
	};

	let timer = null, job = null;
	const finish = () => { clearTimeout(timer); timer = null; job = null; try { sessionStorage.removeItem(KEY); } catch (e) {} };
	const poll = () => {
		if (!job) return;
		clearTimeout(timer);
		const sec = Math.round((Date.now() - job.t0) / 1000), tReq = Date.now();
		svcState().then((st) => {
			if (!job) return;
			/* 标签页被浏览器冻结时，查询会卡在半路，回来才返回：这时「用时」不准，改说「离开期间已完成」 */
			const late = Date.now() - tReq > 15000;
			if (st.running && st.pids && st.pids !== job.pid0) {
				toast(late ? '✓ HomeProxy 早已应用完成，服务在运行（在你离开这个页面期间完成，现在 ' + hm() + '）。'
					: '✓ HomeProxy 配置已应用，服务已重启并在运行（用时 ' + sec + ' 秒，' + hm() + ' 完成）。', 'done');
				return finish();
			}
			if (st.running && (sec >= 45 || late)) {
				toast('✓ HomeProxy 配置已应用，服务在运行（' + hm() + '）。', 'done');
				return finish();
			}
			if (!st.running && !st.names.length && sec >= 30 && !job.wasRunning) {
				toast('配置已应用（HomeProxy 当前未启用/未运行）。', 'done');
				return finish();
			}
			if (sec >= 300) {
				toast('配置已写入路由器，但 HomeProxy 5 分钟内没有恢复运行。\n请到「服务状态」查看日志（节点很多时生成配置会比较慢）。', 'warn', true);
				return finish();
			}
			toast('配置已保存并提交，HomeProxy 正在后台应用/重启…（' + sec + ' 秒）\n可以切到别的页面，回来会自动更新状态。', 'info', true);
			timer = setTimeout(poll, sec < 20 ? 2000 : 4000);
		});
	};
	const start = (j) => { job = j; try { sessionStorage.setItem(KEY, JSON.stringify(j)); } catch (e) {} timer = setTimeout(poll, 3000); };
	document.addEventListener('visibilitychange', () => {
		if (document.hidden) return;
		if (job) return poll();
		/* 已经完成的提示别一直挂着：切回来时超过 15 秒的「已完成」直接收起 */
		if (box && box.isConnected && shownKind === 'done' && Date.now() - shownAt > 15000) box.remove();
	});
	window.addEventListener('focus', () => { if (job) poll(); });
	/* 页面被刷新/被浏览器丢弃后重新打开：接着显示上一次后台应用的结果 */
	try {
		const prev = JSON.parse(sessionStorage.getItem(KEY) || 'null');
		if (prev && Date.now() - prev.t0 < 300000) setTimeout(() => start(prev), 500);
		else sessionStorage.removeItem(KEY);
	} catch (e) {}

	ui.changes.apply = function(checked) {
		const self = this, args = arguments;
		return L.resolveDefault(callChanges(), null).then((changes) => {
			const configs = changes ? Object.keys(changes).filter((c) => Array.isArray(changes[c]) ? changes[c].length : true) : null;
			if (!configs || !configs.length || configs.some((c) => c !== 'homeproxy'))
				return origApply.apply(self, args);
			return svcState().then((st0) => {
				toast('正在提交 HomeProxy 配置…', 'info', true);
				return request.request(L.url('admin/uci', 'apply_unchecked'), {
					method: 'post', timeout: 60000,
					query: { sid: L.env.sessionid, token: L.env.token }
				}).then((r) => {
					if (r.status !== 204 && r.status !== 200) throw new Error('HTTP ' + r.status);
					try { ui.hideModal(); } catch (e) {}
					try { ui.changes.changes = {}; ui.changes.setIndicator(0); } catch (e) {}
					document.dispatchEvent(new CustomEvent('uci-applied'));
					start({ t0: Date.now(), pid0: st0.pids, wasRunning: st0.running });
					toast('配置已保存并提交，HomeProxy 正在后台应用/重启…\n可以切到别的页面，回来会自动更新状态。', 'info', true);
				});
			}).catch((err) => {
				toast('后台应用失败：' + (err && err.message || err) + '\n改用原版应用流程…', 'error');
				return origApply.apply(self, args);
			});
		});
	};
}

if (!M.__hpKeepScroll) {
	M.__hpKeepScroll = true;
	const se = () => document.scrollingElement || document.documentElement;
	const origRC = M.renderContents;
	M.renderContents = function() {
		const live = this.root && this.root.isConnected;
		const y = live ? se().scrollTop : 0;
		const h = live ? se().scrollHeight : 0;
		if (live && y > 0) document.body.style.minHeight = h + 'px';
		return origRC.apply(this, arguments).then((node) => {
			if (live && y > 0) {
				requestAnimationFrame(() => {
					se().scrollTop = y;
					document.body.style.minHeight = '';
					se().scrollTop = Math.min(y, se().scrollHeight);
				});
			}
			return node;
		}, (err) => { document.body.style.minHeight = ''; throw err; });
	};

	const KEY = 'hp-scroll:' + location.pathname;
	const save = () => { try { sessionStorage.setItem(KEY, JSON.stringify({ y: se().scrollTop, t: Date.now() })); } catch (e) {} };
	window.addEventListener('beforeunload', save);
	window.addEventListener('pagehide', save);
	let saved = null;
	try { saved = JSON.parse(sessionStorage.getItem(KEY) || 'null'); sessionStorage.removeItem(KEY); } catch (e) {}
	if (saved && saved.y > 0 && Date.now() - saved.t < 180000) {
		try { history.scrollRestoration = 'manual'; } catch (e) {}
		let tries = 0;
		const restore = () => {
			const ready = !document.querySelector('#view .spinning') && document.querySelector('#view .cbi-map');
			if (ready && se().scrollHeight >= saved.y + window.innerHeight * 0.5) { se().scrollTop = saved.y; return; }
			if (ready && tries > 20) { se().scrollTop = saved.y; return; }
			if (++tries < 150) setTimeout(restore, 100);
		};
		setTimeout(restore, 50);
	}
}

if (!window.__hpV26Hook && /homeproxy/.test(location.pathname)) {
	window.__hpV26Hook = 1;
	let hpV26Reason = '';
	const hpV26Find = (o) => {
		if (!o || typeof o !== 'object') return '';
		if (typeof o.result === 'boolean' && typeof o.reason === 'string' && o.reason) return o.reason;
		for (const k in o) { const r = hpV26Find(o[k]); if (r) return r; }
		return '';
	};
	const hpV26Annotate = () => {
		try {
			if (!hpV26Reason) return;
			const labels = document.querySelectorAll('#view *');
			for (const el of labels) {
				if (el.children.length || (el.textContent || '').trim() !== '谷歌') continue;
				let row = el;
				for (let i = 0; i < 6 && row.parentElement; i++) {
					row = row.parentElement;
					if (/通过|未通过|失败/.test(row.textContent || '') && /检查/.test(row.textContent || '')) break;
				}
				if (!row || !/检查/.test(row.textContent || '')) continue;
				let tag = row.querySelector('.hp-v26-reason');
				if (!tag) {
					tag = document.createElement('span');
					tag.className = 'hp-v26-reason';
					tag.style.cssText = 'margin-left:8px;font-weight:800;color:#d92d20;-webkit-text-fill-color:#d92d20';
					row.appendChild(tag);
				}
				if (tag.textContent !== hpV26Reason) tag.textContent = hpV26Reason;
				return;
			}
		} catch (e) {}
	};
	try {
		const hpV26Fetch = window.fetch;
		if (hpV26Fetch) window.fetch = function () {
			const pr = hpV26Fetch.apply(this, arguments);
			try {
				pr.then((r) => {
					try {
						r.clone().text().then((t) => {
							try {
								if (t.indexOf('reason') < 0) return;
								const found = hpV26Find(JSON.parse(t));
								if (found) { hpV26Reason = found; hpV26Annotate(); setTimeout(hpV26Annotate, 300); }
							} catch (e) {}
						});
					} catch (e) {}
				});
			} catch (e) {}
			return pr;
		};
	} catch (e) {}
	try {
		new MutationObserver(() => hpV26Annotate()).observe(document.documentElement, { childList: true, subtree: true, characterData: true });
	} catch (e) {}
}


/* HP_DOMAIN_VALUE_CHECK_V2: the four domain lists accept one full hostname
   per line. This wraps the existing LuCI validator; files are never altered
   automatically. Reject short keywords because the generator uses substring
   matches and even one letter could otherwise affect unrelated traffic. */
if (form.TextValue && !form.TextValue.prototype.__hpDomainValueCheckV2) {
  const proto=form.TextValue.prototype, oldValidator=proto.getValidator;
  const opts=['_proxy_domain_list','_direct_domain_list','_proxy_ipv4_domain_list','_direct_ipv4_domain_list'];
  function fullDomain(v) {
    if (v.length>253 || !/^[A-Za-z0-9.-]+$/.test(v)) return false;
    const parts=v.split('.');
    if (parts.length<2) return false;
    for (const part of parts)
      if (!part || part.length>63 || !/^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$/.test(part)) return false;
    const tld=parts[parts.length-1];
    return tld.length>=2 && /^[A-Za-z][A-Za-z0-9-]*[A-Za-z0-9]$/.test(tld);
  }
  proto.getValidator=function(section_id) {
    const original=oldValidator.call(this,section_id);
    if (!this.map || this.map.config !== 'homeproxy' || opts.indexOf(this.option)<0) return original;
    return function(value) {
      const lines=String(value||'').split(/\r?\n/);
      for (let i=0;i<lines.length;i++) {
        const v=lines[i].trim();
        if (v && !fullDomain(v)) return '第 '+(i+1)+' 行不是完整域名。请每行填写一个域名，例如 example.com；不能填单个字母、数字或 IP 地址。';
      }
      return original(value);
    };
  };
  /* Validate before Map.parse() starts any write, even when a textarea never
     received keyup/blur or a saved tab is currently hidden. */
  const oldParse=M.parse;
  M.parse=function(...args) {
    if (this.config === 'homeproxy' && this.root && this.root.querySelectorAll) {
      for (const option of opts) {
        const rows=this.root.querySelectorAll('[data-name="'+option+'"]');
        for (const row of rows) {
          const field=row.querySelector('textarea'); if(!field || field.disabled) continue;
          const lines=String(field.value||'').split(/\r?\n/);
          for(let i=0;i<lines.length;i++) {
            const v=lines[i].trim();
            if(v && !fullDomain(v)) {
              const names={'_proxy_domain_list':'代理域名列表','_direct_domain_list':'直连域名列表','_proxy_ipv4_domain_list':'代理仅 IPv4 域名','_direct_ipv4_domain_list':'直连仅 IPv4 域名'};
              const msg=names[option]+'第 '+(i+1)+' 行不是完整域名，请填写如 example.com，不能填写单个字母、数字或 IP 地址。';
              field.classList.add('cbi-input-invalid');field.setAttribute('data-tooltip',msg);field.setAttribute('data-tooltip-style','error');
              return Promise.reject(new TypeError(msg));
            }
          }
        }
      }
    }
    return oldParse.apply(this,args);
  };
  proto.__hpDomainValueCheckV2=true;
}

return baseclass.extend({});
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-netq.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require fs';
'require poll';

/* Client page only. Aliyun strictly direct; Google/GitHub/YouTube probe
 * their real URLs through the current outbound SOCKS (one HEAD each, at
 * most 3 Worker requests per manual round). Manual only like Passwall:
 * page open does not auto-probe; status poll only reads cached results. */
const SCRIPT='/etc/homeproxy/scripts/hp-netq.sh';
const SITES=[['aliyun','阿里云'],['google','Google'],['github','GitHub'],['youtube','YouTube']];
const ICON={
 aliyun:['#f76e05','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M4 7l5-2v14l-5-2zm16 0l-5-2v14l5-2zM9 11h6v2H9z"/></svg>'],
 google:['#fff','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#4285f4" d="M21.6 12.2c0-.7-.1-1.4-.2-2H12v3.9h5.4a4.6 4.6 0 0 1-2 3v2.6h3.2c1.9-1.8 3-4.4 3-7.5z"/><path fill="#34a853" d="M12 22c2.7 0 5-.9 6.6-2.4l-3.2-2.6c-.9.6-2 1-3.4 1a6 6 0 0 1-5.7-4.1H3.1v2.6A10 10 0 0 0 12 22z"/><path fill="#fbbc05" d="M6.3 13.9a6 6 0 0 1 0-3.8V7.5H3.1a10 10 0 0 0 0 9z"/><path fill="#ea4335" d="M12 6c1.5 0 2.9.5 3.9 1.5l2.9-2.9A10 10 0 0 0 3.1 7.5l3.2 2.6A6 6 0 0 1 12 6z"/></svg>'],
 github:['#24292f','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M12 2a10 10 0 0 0-3.2 19.5c.5.1.7-.2.7-.5v-1.7c-2.8.6-3.4-1.2-3.4-1.2a2.7 2.7 0 0 0-1.1-1.5c-.9-.6.1-.6.1-.6a2.1 2.1 0 0 1 1.6 1 2.2 2.2 0 0 0 3 .9 2.2 2.2 0 0 1 .6-1.4c-2.2-.3-4.6-1.1-4.6-5a3.9 3.9 0 0 1 1-2.7 3.6 3.6 0 0 1 .1-2.6s.8-.3 2.8 1a9.4 9.4 0 0 1 5 0c2-1.3 2.8-1 2.8-1a3.6 3.6 0 0 1 .1 2.6 3.9 3.9 0 0 1 1 2.7c0 3.9-2.4 4.7-4.6 5a2.4 2.4 0 0 1 .7 1.9V21c0 .3.2.6.7.5A10 10 0 0 0 12 2z"/></svg>'],
 youtube:['#ff0000','<svg viewBox="0 0 24 24" width="24" height="24"><rect x="2" y="5" width="20" height="14" rx="4" fill="#fff" opacity=".22"/><path fill="#fff" d="M10 8.5v7l6-3.5z"/></svg>']
};
function el(tag,cls,text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!=null)n.textContent=text;return n;}
const CSS=`
.hp-netq{margin:14px 0 20px;padding:16px;min-width:0;border:1px solid #88bde5;border-radius:22px;background:linear-gradient(145deg,#ffffffb8,#d8ebfc86);box-shadow:inset 0 1px 1px #fff,0 5px 0 #739fbb22,0 8px 18px #275e8420;color:#203951}
.hp-netq *{box-sizing:border-box}.hp-netq-head{display:flex;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:12px}.hp-netq-head h3{font-size:15px;margin:0 auto 0 0;color:#166aab}.hp-netq button,.hp-netq a.hp-netq-btn,.hp-netq-path{font:inherit;border:1px solid #409cdd;border-radius:999px;padding:7px 16px;background:linear-gradient(#f8fcff,#d5eafa);color:#176ca9;box-shadow:inset 0 1px 1px #fff,0 3px 5px #22639429;text-decoration:none}.hp-netq button,.hp-netq a.hp-netq-btn{cursor:pointer;font-size:12px;font-weight:600}.hp-netq button:focus-visible,.hp-netq a.hp-netq-btn:focus-visible{outline:2px solid #ed9a2b;outline-offset:3px}.hp-netq-head label{font-size:12px;display:flex;gap:5px;align-items:center}
.hp-netq-path{display:block;font-size:12px;margin:10px 0;overflow-wrap:anywhere;line-height:1.7}.hp-netq-group{font-size:12px;color:#337cad;font-weight:600;margin:14px 4px 8px}.hp-netq-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:10px}.hp-netq .hp-netq-card{display:flex;min-width:0;min-height:72px;align-items:center;justify-content:space-between;gap:8px;border-radius:999px;padding:12px 18px;text-align:left;border:1px solid #81b4df;background:linear-gradient(145deg,#f9fcff,#cfe4f6);box-shadow:inset 0 1px 2px #fff,0 4px 0 #789fbb35,0 7px 12px #285b8020;color:inherit}.hp-netq .hp-netq-card.selected{border-color:#009d98;background:linear-gradient(140deg,#e8fff9,#9edfd4);box-shadow:inset 0 1px 2px #fff,0 4px 0 #008c7650,0 8px 14px #00847730}.hp-netq-card>span{min-width:0}.hp-netq-card strong{overflow-wrap:anywhere;font-size:13px}.hp-netq-card small{display:block;font-size:10px;color:#627b8b;margin-top:4px}.hp-netq-card b{font-size:19px;white-space:nowrap}.hp-netq-card i{font-style:normal;font-size:11px;margin-left:3px}.hp-netq-card .good{color:#009e7c}.hp-netq-card .warn{color:#c58117}.hp-netq-card .bad{color:#df4767}.hp-netq-card .muted{color:#71869a;font-size:12px}.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}.hp-netq-exits .hp-netq-card{flex-wrap:wrap}.hp-netq-ip{font-size:14px;font-weight:700;overflow-wrap:anywhere;flex:1 0 100%;font-family:monospace;color:#2571a6}.hp-netq-feedback,.hp-netq-summary{font-size:12px;line-height:1.7;margin:10px 4px;overflow-wrap:anywhere}.hp-netq details{margin-top:15px;border-top:1px solid #7aa6bd55;padding-top:10px;font-size:12px;line-height:1.8}.hp-netq summary{cursor:pointer;color:#237fb1}.hp-netq-detail{margin-top:8px;white-space:pre-wrap;overflow-wrap:anywhere;font-family:inherit}.hp-netq .hp-netq-note{color:#5b7689}.hp-netq button:disabled{opacity:.6;cursor:wait}
html[data-hp-mode="teal"] .hp-netq{background:linear-gradient(145deg,#073f43,#075e57);border-color:#6fcab3;color:#ecfff7}html[data-hp-mode="teal"] .hp-netq .hp-netq-card{background:linear-gradient(145deg,#0c595b,#087665);border-color:#6fcab3;color:#edfff8}html[data-hp-mode="teal"] .hp-netq .hp-netq-card.selected{background:linear-gradient(145deg,#168d78,#26a68c)}html[data-hp-mode="teal"] .hp-netq .hp-netq-path,html[data-hp-mode="teal"] .hp-netq a.hp-netq-btn,html[data-hp-mode="teal"] .hp-netq button{background:#07584d;color:#c7fff1;border-color:#6fcab3}html[data-hp-mode="teal"] .hp-netq h3,html[data-hp-mode="teal"] .hp-netq .hp-netq-group,html[data-hp-mode="teal"] .hp-netq summary,html[data-hp-mode="teal"] .hp-netq .hp-netq-ip{color:#c3f8ee}html[data-hp-mode="teal"] .hp-netq .good{color:#6dffc2}html[data-hp-mode="teal"] .hp-netq .warn{color:#ffd375}html[data-hp-mode="teal"] .hp-netq .bad{color:#ff3b30}html[data-hp-mode="teal"] .hp-netq small,html[data-hp-mode="teal"] .hp-netq .hp-netq-note,html[data-hp-mode="teal"] .hp-netq .muted{color:#c1dbd4}
@media(max-width:600px){.hp-netq{padding:12px}.hp-netq-grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.hp-netq .hp-netq-exits{grid-template-columns:1fr}.hp-netq .hp-netq-card{padding:10px;gap:5px}.hp-netq-card b{font-size:17px}.hp-netq-head{align-items:flex-start}.hp-netq-head h3{flex-basis:100%}}
`;
const FLAG_SVG={
CN:'<rect width="30" height="20" fill="#de2910"/><polygon points="6,3 7.2,6.6 11,6.6 8,8.8 9.1,12.4 6,10.2 2.9,12.4 4,8.8 1,6.6 4.8,6.6" fill="#ffde00"/>',
HK:'<rect width="30" height="20" fill="#de2910"/><circle cx="15" cy="10" r="4.6" fill="#fff"/>',
TW:'<rect width="30" height="20" fill="#fe0000"/><rect width="15" height="10" fill="#000095"/><circle cx="7.5" cy="5" r="3" fill="#fff"/>',
JP:'<rect width="30" height="20" fill="#fff"/><circle cx="15" cy="10" r="6" fill="#bc002d"/>',
SG:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="10" fill="#ef3340"/><circle cx="7" cy="5" r="3.2" fill="#fff"/><circle cx="8.3" cy="5" r="3" fill="#ef3340"/>',
KR:'<rect width="30" height="20" fill="#fff"/><path d="M9 10a6 6 0 0 1 12 0z" fill="#cd2e3a"/><path d="M9 10a6 6 0 0 0 12 0z" fill="#0047a0"/><path d="M3 3h5M3 5h5M22 15h5M22 17h5" stroke="#000" stroke-width="1"/>',
US:'<rect width="30" height="20" fill="#fff"/><path d="M0 1.5h30M0 4.6h30M0 7.7h30M0 10.8h30M0 13.9h30M0 17h30M0 20h30" stroke="#b22234" stroke-width="1.54"/><rect width="13" height="10.8" fill="#3c3b6e"/>',
GB:'<rect width="30" height="20" fill="#012169"/><path d="M0 0L30 20M30 0L0 20" stroke="#fff" stroke-width="4"/><path d="M0 0L30 20M30 0L0 20" stroke="#c8102e" stroke-width="1.6"/><path d="M15 0V20M0 10H30" stroke="#fff" stroke-width="6"/><path d="M15 0V20M0 10H30" stroke="#c8102e" stroke-width="3.6"/>',
DE:'<rect width="30" height="20" fill="#ffce00"/><rect width="30" height="6.7" fill="#000"/><rect y="6.7" width="30" height="6.7" fill="#dd0000"/>',
FR:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#0055a4"/><rect x="20" width="10" height="20" fill="#ef4135"/>',
NL:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ae1c28"/><rect y="13.3" width="30" height="6.7" fill="#21468b"/>',
RU:'<rect width="30" height="20" fill="#fff"/><rect y="6.7" width="30" height="6.7" fill="#0039a6"/><rect y="13.3" width="30" height="6.7" fill="#d52b1e"/>',
CA:'<rect width="30" height="20" fill="#fff"/><rect width="7.5" height="20" fill="#d52b1e"/><rect x="22.5" width="7.5" height="20" fill="#d52b1e"/><path d="M15 4l1.6 4 3-1-1 4.5 2 .5-4.6 4.2.4 2.8h-2.8l.4-2.8-4.6-4.2 2-.5-1-4.5 3 1z" fill="#d52b1e"/>',
AU:'<rect width="30" height="20" fill="#00008b"/><circle cx="22" cy="13" r="2.2" fill="#fff"/><circle cx="22" cy="5" r="1.2" fill="#fff"/><circle cx="26" cy="9" r="1.2" fill="#fff"/><path d="M0 0h13v8H0z" fill="#012169"/><path d="M0 0L13 8M13 0L0 8" stroke="#fff" stroke-width="1.6"/><path d="M6.5 0V8M0 4H13" stroke="#c8102e" stroke-width="2"/>',
IN:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ff9933"/><rect y="13.3" width="30" height="6.7" fill="#138808"/><circle cx="15" cy="10" r="2.4" fill="none" stroke="#000080" stroke-width=".8"/>',
IT:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#009246"/><rect x="20" width="10" height="20" fill="#ce2b37"/>',
ES:'<rect width="30" height="20" fill="#aa151b"/><rect y="5" width="30" height="10" fill="#f1bf00"/>',
VN:'<rect width="30" height="20" fill="#da251d"/><polygon points="15,4 16.8,9 22,9 17.8,12 19.4,17 15,14 10.6,17 12.2,12 8,9 13.2,9" fill="#ff0"/>',
TH:'<rect width="30" height="20" fill="#a51931"/><rect y="3.3" width="30" height="13.4" fill="#f4f5f8"/><rect y="6.7" width="30" height="6.6" fill="#2d2a4a"/>',
MY:'<rect width="30" height="20" fill="#cc0001"/><path d="M0 2.9h30M0 8.6h30M0 14.3h30" stroke="#fff" stroke-width="1.4"/><rect width="15" height="11" fill="#010066"/><circle cx="6.4" cy="5.5" r="3" fill="#fc0"/>',
BR:'<rect width="30" height="20" fill="#009c3b"/><polygon points="15,2.5 27,10 15,17.5 3,10" fill="#ffdf00"/><circle cx="15" cy="10" r="4" fill="#002776"/>',
TR:'<rect width="30" height="20" fill="#e30a17"/><circle cx="11" cy="10" r="4.6" fill="#fff"/><circle cx="12.3" cy="10" r="3.7" fill="#e30a17"/>'
};
function flag(code){
 const c=String(code||'').toUpperCase(),w=el('span','hp-flag');
 if(FLAG_SVG[c]){w.innerHTML='<svg viewBox="0 0 30 20" width="24" height="16" role="img" aria-label="'+c+'">'+FLAG_SVG[c]+'</svg>';}
 else w.textContent=/^[A-Z]{2}$/.test(c)?c:'—';
 if(!FLAG_SVG[c])w.classList.add('code');
 return w;
}
const CSS2=`
.hp-netq .hp-netq-ip{display:flex;align-items:center;gap:6px;flex-wrap:wrap;width:100%;font-size:12px;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.hp-flag{display:inline-flex;align-items:center;line-height:0}.hp-flag svg{border-radius:3px;box-shadow:0 0 0 1px #0003}
.hp-flag.code{font:700 11px/1 ui-monospace,monospace;padding:3px 6px;border-radius:999px;background:#2d86d229;border:1px solid #2d86d266}
.hp-netq-card.hp-site{display:flex;align-items:center;gap:10px;text-align:left}
.hp-ico{flex:none;width:28px;height:28px;border-radius:8px;color:#fff;font:700 12px/28px system-ui,sans-serif;text-align:center;overflow:hidden;display:inline-flex;align-items:center;justify-content:center}.hp-ico svg{display:block;width:24px;height:24px}
.hp-mid{flex:1;min-width:0;display:flex;flex-direction:column;gap:4px}.hp-netq .hp-mid strong{font-size:14px;white-space:normal;overflow-wrap:anywhere;line-height:1.15}
.hp-grp{font-size:11px;line-height:1.3;color:#2b6f9e;white-space:normal;overflow:visible;text-overflow:clip;overflow-wrap:anywhere;word-break:normal}
html[data-hp-mode="teal"] .hp-grp{color:#a8f0df}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(215px,1fr))}
.hp-netq .hp-dots{display:flex;gap:3px}.hp-netq .hp-dots i{display:block;flex:none;width:8px;height:8px;min-width:8px;border-radius:50%;background:#d5dde6;font-size:0;padding:0;margin:0}.hp-netq .hp-dots i.g{background:#1f9d62}.hp-netq .hp-dots i.w{background:#e79a0c}.hp-netq .hp-dots i.b,.hp-netq .hp-dots i.f{background:#e5484d}
.hp-netq .hp-val{flex:none;display:flex;align-items:baseline;gap:2px;font-variant-numeric:tabular-nums}.hp-netq .hp-val b{font-size:17px}.hp-netq .hp-val i{font-style:normal;font-size:11px;opacity:.75;width:auto;height:auto}
.hp-val b.good{color:#0a9d58}.hp-val b.blue{color:#2d6cdf}.hp-val b.warn{color:#c98a0a}.hp-val b.bad{color:#e5484d}.hp-val b.muted{color:#7a8794}
/* HP_LAYOUT_FIX: netq full width outside status_bar; toggle stays in status row; sidebar-proof */
.hp-netq{width:100%;max-width:100%;flex:1 1 100%;clear:both;box-sizing:border-box}
#status_bar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;width:100%;box-sizing:border-box}
#status_bar #service_status{flex:1 1 auto;min-width:0}
#hp-mode-toggle.hp-instatus,#hp-mode-toggle.hp-fixed{position:static!important;float:none!important;transform:none!important;flex:none!important;margin:0 0 0 auto!important}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr))}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(min(215px,100%),1fr))}
.hp-netq{margin-bottom:16px}.hp-netq .hp-netq-note{padding-bottom:0;margin-bottom:0}
html body #maincontent{padding-bottom:24px}
/* HP_PASSWALL4: Passwall status 4 cards in one row (Aliyun/Google/GitHub/YouTube) */
.hp-netq .hp-netq-pw{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px}
.hp-netq .hp-netq-cn,.hp-netq .hp-netq-fg{display:contents}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}
.hp-netq .hp-netq-card{min-height:56px;padding:8px 12px}.hp-netq .hp-ico{width:28px;height:28px}
@media(max-width:899px){.hp-netq .hp-netq-pw{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media(max-width:560px){.hp-netq .hp-netq-pw,.hp-netq .hp-netq-exits{grid-template-columns:1fr}}
.hp-netq .hp-netq-card{height:100%}
/* 出口卡：自适应圆角边框（不再椭圆）、内容自动置中、字体醒目 */
.hp-netq .hp-netq-exits .hp-netq-card{border-radius:22px;justify-content:center;align-items:center;text-align:center;padding:14px 18px;min-height:0;height:auto;width:100%}
.hp-netq .hp-netq-exits .hp-netq-card>span:first-child{display:flex;flex-direction:column;align-items:center;text-align:center;min-width:0}
.hp-netq .hp-netq-exits .hp-netq-card strong{font-size:17px;font-weight:900;line-height:1.3}
.hp-netq .hp-netq-exits .hp-netq-card small{font-size:13px;font-weight:700;line-height:1.45}
.hp-netq .hp-netq-exits .hp-netq-card .hp-exit-note{font-size:12px;font-weight:700;opacity:.85;line-height:1.4}
.hp-netq .hp-netq-exits .hp-netq-card b{font-size:24px;font-weight:900}
.hp-netq .hp-netq-exits .hp-netq-ip{justify-content:center;text-align:center;font-size:15px;font-weight:800}
.hp-netq .hp-netq-exits .hp-netq-ip b{font-size:21px;font-weight:900;letter-spacing:.02em}
`;
function attach(root){
 if(!root||root.querySelector('.hp-netq'))return;
 if(!document.getElementById('hp-netq-css')){const style=el('style');style.id='hp-netq-css';style.textContent=CSS+CSS2;document.head.appendChild(style);}
 const box=el('section','hp-netq');box.setAttribute('aria-label','HomeProxy 实时网络质量检测');
 const head=el('div','hp-netq-head'),title=el('h3','','网络质量 · Passwall同款4站真延迟（海外经当前出站·每轮最多扣3次）'),start=el('button','','立即全量测速'),dash=el('a','hp-netq-btn','分组面板 (:9096)');
 start.type='button';dash.target='_blank';dash.rel='noopener noreferrer';
 dash.href='http://'+(window.location.hostname||'10.0.0.1')+':9096/dashboard/#/groups';
 const autoLb=el('label','hp-netq-auto'),autoCk=document.createElement('input');
 autoCk.type='checkbox';autoLb.style.cssText='display:inline-flex;align-items:center;gap:6px;font-weight:700;cursor:pointer;margin:0 8px';
 let autoOn=true;try{autoOn=localStorage.getItem('hp-netq-auto')!=='0';}catch(e){}
 autoCk.checked=autoOn;autoLb.append(autoCk,document.createTextNode('自动测速'));
 autoLb.title='勾选：打开本页后约每 60 秒自动测一轮；不勾选：只在点「立即全量测速」时才测';
 autoCk.addEventListener('change',()=>{autoOn=autoCk.checked;try{localStorage.setItem('hp-netq-auto',autoOn?'1':'0');}catch(e){}if(autoOn)tick();});
 head.append(title,start,autoLb,dash); /* HP_UI_FIX: no 30s auto-refresh checkbox, manual only */
 const feedback=el('div','hp-netq-feedback','正在读取核心状态与当前出站真测路径…');feedback.setAttribute('role','status');
 const path=el('div','hp-netq-path','正在读取主出站与海外测速路径…'),summary=el('p','hp-netq-summary');
 const exits=el('div','hp-netq-grid hp-netq-exits'),cn=el('div','hp-netq-cn'),fg=el('div','hp-netq-fg'),pw=el('div','hp-netq-pw');pw.append(cn,fg);
 const details=el('details'),detailTitle=el('summary','','检测详情 / 海外测速路径与请求额度口径'),detail=el('pre','hp-netq-detail');
 const note=el('p','hp-netq-note','Passwall 状态页同款 4 张卡：阿里云（国内直连）+ Google/GitHub/YouTube（海外经当前出站 SOCKS 真测），每张真测自己的实际地址，代表当前出口真通。海外每站只发 1 个 HEAD、不重试，每轮最多扣 3 次 10W 请求额度（当前节点不是 CF Worker 时不扣）。勾选「自动测速」时，打开客户端页约每 60 秒测一次，不勾选则只在手动点击时测；离开或关闭后不再发起新一轮，正在运行的一轮最长约 30 秒结束。延迟按 Passwall 算法：HEAD 请求，延迟=首字节时间-握手完成时间，握手另列。');
 details.append(detailTitle,detail,note);
 const fgTitle=el('div','hp-netq-group','Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）');
 box.append(head,feedback,path,exits,summary,fgTitle,pw,details);
 const stEl=root.querySelector('#status_bar')||root.querySelector('#service_status');const anchor=(stEl&&stEl.closest&&stEl.closest('#hp-mainfront'))||stEl;if(anchor)anchor.after(box);else root.prepend(box); /* HP_LAYOUT_FIX: netq outside status_bar; status merged into mainfront panel, netq after panel */
 let data={},selected='',lastSig='',reading=false,pending=false,lastStart=0,autoTried=false;
 function siteCard(r,isOverseas){
  const c=el('button','hp-netq-card hp-site'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const ic=ICON[r.id]||['#657080',String(r.name||'?').slice(0,1)],badge=el('span','hp-ico');if(String(ic[1]).startsWith('<svg'))badge.innerHTML=ic[1];else badge.textContent=ic[1];badge.style.background=ic[0];
  const stale=r.checked&&data.now-r.checked>540,valid=r.ms!=null&&Number.isFinite(Number(r.ms));
  const dots=el('span','hp-dots'),hist=(r.history||[]).slice(-8);
  for(let k=0;k<8;k++){const h=hist[k],d=el('i',!h?'e':h.state!=='pass'?'f':Number(h.ms)<=120?'g':Number(h.ms)<=400?'w':'b');d.title=h?(h.state==='pass'?h.ms+' ms':'失败'):'未取得样本';dots.appendChild(d);}
  const mid=el('span','hp-mid'),nm=el('strong','',r.name);
  const grpText=isOverseas?'':'强制直连'; /* HP_REBUILD_V2 PassWall style: overseas icon+latency+dots only */
  const grp=el('span','hp-grp',grpText+(r.via&&r.via!==r.outbound?' → '+r.via:''));
  mid.append(nm,grp,dots);
  const level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  const word={restricted:'受限',http:'HTTP '+r.status,timeout:'超时',failed:'失败',unknown:'待测',invalid:'无效'}[r.state];
  const val=el('span','hp-val');if(r.state==='pass'&&valid){val.append(el('b',level,String(r.ms)),el('i','','ms'));}else val.append(el('b',level,word||'待测'));
  if(r.state==='restricted'&&valid)val.append(el('i','',' '+r.ms+'ms'));
  c.append(badge,mid,val);
  c.title=(stale?'历史样本\n':'')+(r.group?'测速分组：'+r.group+(r.outbound?' ('+r.outbound+')':'')+'\n':'')+(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 const ZH_LOC={CN:'中国',HK:'中国香港',TW:'中国台湾',JP:'日本',SG:'新加坡',KR:'韩国',US:'美国',GB:'英国',DE:'德国',FR:'法国',NL:'荷兰',RU:'俄罗斯',CA:'加拿大',AU:'澳大利亚',IN:'印度',IT:'意大利',ES:'西班牙',VN:'越南',TH:'泰国',MY:'马来西亚',BR:'巴西',TR:'土耳其',FI:'芬兰',SE:'瑞典',CH:'瑞士',PL:'波兰',ID:'印度尼西亚',PH:'菲律宾',AE:'阿联酋',ZA:'南非',MX:'墨西哥',AR:'阿根廷',CL:'智利',NZ:'新西兰',IE:'爱尔兰',AT:'奥地利',BE:'比利时',DK:'丹麦',NO:'挪威',PT:'葡萄牙',CZ:'捷克',RO:'罗马尼亚',UA:'乌克兰',IL:'以色列',EG:'埃及',NG:'尼日利亚',KE:'肯尼亚',PK:'巴基斯坦',BD:'孟加拉国',LK:'斯里兰卡',MM:'缅甸',KH:'柬埔寨',LA:'老挝',MO:'中国澳门'};
 const ZH_CITY={Singapore:'新加坡',Tokyo:'东京',Osaka:'大阪',Seoul:'首尔','Hong Kong':'中国香港',Taipei:'台北',Frankfurt:'法兰克福',London:'伦敦',Paris:'巴黎',Amsterdam:'阿姆斯特丹',Helsinki:'赫尔辛基',Sydney:'悉尼',Mumbai:'孟买',Bangkok:'曼谷','Kuala Lumpur':'吉隆坡',Jakarta:'雅加达',Manila:'马尼拉',Hanoi:'河内','Ho Chi Minh City':'胡志明市',Toronto:'多伦多',Vancouver:'温哥华',Chicago:'芝加哥',Dallas:'达拉斯',Seattle:'西雅图',Denver:'丹佛',Atlanta:'亚特兰大',Miami:'迈阿密',Phoenix:'凤凰城',Ashburn:'阿什本','Los Angeles':'洛杉矶','San Jose':'圣何塞','New York':'纽约',Zurich:'苏黎世',Stockholm:'斯德哥尔摩',Warsaw:'华沙',Milan:'米兰',Madrid:'马德里',Vienna:'维也纳',Brussels:'布鲁塞尔',Copenhagen:'哥本哈根',Oslo:'奥斯陆',Lisbon:'里斯本',Prague:'布拉格',Bucharest:'布加勒斯特',Kyiv:'基辅',Istanbul:'伊斯坦布尔',Dubai:'迪拜',Johannesburg:'约翰内斯堡','Sao Paulo':'圣保罗','São Paulo':'圣保罗',Santiago:'圣地亚哥',Auckland:'奥克兰',Dublin:'都柏林'};
 function zhPlace(loc,colo){const c=ZH_LOC[String(loc||'').toUpperCase()]||'';let city=colo?String(colo).trim():'';if(city&&!/[一-鿿]/.test(city))city=ZH_CITY[city]||'';if(c&&city&&city!==c)return c+' · '+city;return c||city;}
 function cleanOrg(o){return String(o||'').replace(/\bAS\d+\b/gi,'').replace(/^\s*[·\-–—]\s*/,'').replace(/\s*[·\-–—]\s*$/,'').replace(/\s{2,}/g,' ').trim();}
 function card(r,isExit){
  const c=el('button','hp-netq-card'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const left=el('span'),orgZh=cleanOrg(r.org),placeZh=zhPlace(r.loc,r.colo),status={pass:'实测可达'+(orgZh?' · '+(r.dc===true?'机房地址 · ':r.dc===false?'非机房 · ':'')+orgZh:(placeZh?' · '+placeZh:'')),restricted:'网站受限 · HTTP '+r.status,http:'HTTP '+r.status,timeout:'超时',failed:'连接失败',unknown:'待实测',invalid:'出口回显无效'}[r.state]||'待实测';
  const stale=r.checked&&data.now-r.checked>540;
  const nameParts=String(r.name||'').match(/^(.+?)\s*[（(]([^）)]+)[）)]\s*$/);
  left.append(el('strong','',nameParts?nameParts[1]:r.name));
  if(nameParts)left.append(el('small','hp-exit-note',nameParts[2]));
  left.append(el('small','',(stale?'历史 · ':'')+status));
  const value=el('span'),valid=r.ms!=null&&Number.isFinite(Number(r.ms)),level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  value.append(el('b',level,valid?String(r.ms):'—'),el('i','','ms'));c.append(left,value);
  if(isExit){const ipb=el('span','hp-netq-ip');if(r.ip){if(r.loc)ipb.append(flag(r.loc));if(placeZh)ipb.append(el('span','',placeZh));ipb.append(el('b','',r.ip));}else ipb.textContent=r.state==='unknown'?'出口 IP 待实测':'出口 IP 未取到：'+(r.reason||'检测失败');c.append(ipb);}
  c.title=cleanOrg(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function draw(){
  /* A round takes at most ~30s; never let the measuring state stick. */
  if(pending&&lastStart&&Date.now()-lastStart>45000)pending=false;
  if(!pending&&!data.running&&/^(正在实测|已启动|正在实时|刚刚已发起)/.test(feedback.textContent||''))feedback.textContent='';
  start.disabled=pending||!!data.running;
  const measure=data.measure||{};
  const node=data.node||{};
  const s=JSON.stringify([data.direct,data.proxy,data.exits,node,data.measure,data.summary,data.ready,data.reason,data.running,pending,(data.direct||[]).concat(data.proxy||[],data.exits||[]).map(r=>!!r.checked&&data.now-r.checked>540)]);
  if(s===lastSig)return;lastSig=s;
  start.textContent=(pending||data.running)?'正在全量实测…':'立即全量测速（海外经当前出站·每轮最多扣3次）';
  fgTitle.textContent='Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）';
  /* 面板端口 = 核心 api 服务端口（默认 9096）。node.port 是只听本机的 Clash API（面板端口 +1），局域网打不开，不能当面板地址 */
  const dsh=data.dash||{},dport=dsh.port||9096;dash.href='http://'+(window.location.hostname||'10.0.0.1')+':'+dport+'/dashboard/#/groups';
  if(data.dash&&(!dsh.lan||!dsh.ui)){dash.textContent='分组面板未开放';dash.title='核心的面板服务现在只听本机：路由器上没有面板文件 /etc/homeproxy/dashboard/index.html。到「HomeProxy → 客户端设置 → 面板」下载/更新面板并重启 HomeProxy 后，用 :'+dport+' 打开（:'+(dport+1)+' 是只给本机用的 Clash API，局域网本来就打不开）';}
  else{dash.textContent='分组面板 (:'+dport+')';dash.title='新标签页打开核心自带的分组面板';}
  path.textContent=node.ok?'全局默认出站：'+node.tag+(node.server&&node.server!=='动态分组调度'?' · 服务器 '+node.server+(node.port_num?':'+node.port_num:''):'')+' · 协议 '+node.protocol+' · 海外测速：'+(measure.label||'Passwall同款经当前出站真测（每轮最多扣3次10W）'):'代理核心状态：'+(node.reason||'等待读取');
  summary.textContent=/未找到|公共隧道/.test(data.summary||data.reason||'')?'旧测速结果已作废，点「立即全量测速」经当前出站重测（每轮最多扣3次10W）':(data.ready?(data.summary||'打开页面自动检测，约每60秒一轮；也可手动检测'):(data.reason||'检测路径尚未就绪'));
  const direct=data.direct||SITES.slice(0,1).map(t=>({id:t[0],name:t[1],state:'unknown'})),proxy=data.proxy||SITES.slice(1).map(t=>({id:t[0],name:t[1],state:'unknown'}));
  cn.replaceChildren(...direct.map(r=>siteCard(r,false)));fg.replaceChildren(...proxy.map(r=>siteCard(r,true)));
  exits.replaceChildren(...(data.exits||[{id:'exit-direct',name:'国内直连出口',state:'unknown'},{id:'exit-proxy',name:'公共直连出口（回显不经出站，不扣10W）',state:'unknown'}]).map(r=>card(r,true)));
  detail.textContent=direct.concat(proxy,data.exits||[]).map(r=>{if(/未找到|公共隧道/.test((r.group||'')+(r.reason||''))){r=Object.assign({},r,{group:'Passwall同款经当前出站真测',reason:'旧结果已作废，重新测速'});}return (r.name||r.id)+(r.group?' ['+r.group+']':'')+' · '+(r.checked?new Date(r.checked*1000).toLocaleString():'未测')+' · '+(r.ms==null?'—':r.ms)+' ms · '+(r.reason||'')+'\n'+(r.url||'')+'\n历史：'+(r.history||[]).map(h=>(h.state==='pass'?h.ms+' ms':h.state)+' @ '+new Date(h.checked*1000).toLocaleTimeString()).join(' / ');}).join('\n\n');
 }
 function read(){
  if(reading)return Promise.resolve();reading=true;
  return fs.exec(SCRIPT,['status']).then(r=>{if(r.code)throw Error('检测脚本退出码 '+r.code+(r.stderr?'：'+String(r.stderr).trim().slice(0,160):''));const next=JSON.parse(r.stdout||'{}');if(!next||next.schema!==1)throw Error('结果格式异常');data=next;if(!data.running)pending=false;draw();/* 页面可见时自动检测；页面关闭后不再启动新一轮 */}).catch((e)=>{if(pending&&lastStart&&Date.now()-lastStart>45000){pending=false;draw();}const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent=(n==='PermissionError'||/permission|denied|access/i.test(m))?'读取状态失败：当前登录会话没有执行检测脚本的权限（会话是加入检测功能之前登录的）。请在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant 后刷新页面，或退出 LuCI 重新登录。':(n==='NotFoundError'||/not ?found|no such/i.test(m))?'读取状态失败：找不到检测脚本 /etc/homeproxy/scripts/hp-netq.sh，请重新运行一次 homeproxy-ui-layer.sh install。':(/timeout|timed out/i.test(m))?'读取状态超时：路由器忙（核心刚启动或订阅更新中），稍后会自动重试。':'读取状态失败：'+m;}).finally(()=>{reading=false;});
 }
 function run(){
  if(pending||data.running)return Promise.resolve();
  if(!data.ready){feedback.textContent=data.reason||'HomeProxy 核心尚未就绪，请先启动 HomeProxy。';return Promise.resolve();}
  pending=true;lastStart=Date.now();draw();feedback.textContent='正在实测阿里云（直连）+ 海外 3 站（经当前出站真测，本轮最多扣3次10W）+ 两路出口 IP…';
  return fs.exec(SCRIPT,['start']).then(r=>{feedback.textContent=(r.stdout||'已启动实时全量测速').trim();return read();}).catch((e)=>{pending=false;draw();const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent='请求测速失败（未改动节点和分流规则）：'+((n==='PermissionError'||/permission|denied|access/i.test(m))?'当前登录会话没有启动检测脚本的权限，请退出 LuCI 重新登录，或在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant':(/timeout|timed out/i.test(m))?'路由器响应超时，稍后再试':(n?n+'：':'')+m);});
 }
 start.addEventListener('click',run);
 /* Visible client page only: start once ready, then at most once per minute.
    The router enforces a shared lock across tabs. No new request after detach. */
 function tick(){
  if(!box.isConnected || document.hidden) return Promise.resolve();
  return read().then(()=>{
   if(autoOn && box.isConnected && !document.hidden && data.ready && !data.running && !pending && Date.now()-lastStart>=60000) return run();
  });
 }
 draw();tick();
 poll.add(tick,3);
}
return baseclass.extend({attach:attach});
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-node-extras.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require form';
'require fs';
'require uci';
'require ui';
'require dom';
'require rpc';

/* HP_IMPORT_SUB_FIX_V1 HP_IMPORT_SUB_FIX_V2: import share links / subscription update robustness */
const hpCallUciCommit = rpc.declare({ object: 'uci', method: 'commit', params: [ 'config' ], reject: true });
let hpCurrentMap = null;
const HP_NOTICE_KEY = 'hp-node-notice';

function hpErrText(err) {
  if (!err) return '未知错误';
  if (typeof err === 'string') return err;
  return err.message || String(err);
}

/* Persist pending UI edits (e.g. a just-typed subscription URL) and commit them, because the
   background updater only reads the committed /etc/config/homeproxy. Only the options of the
   subscription section are parsed: map.save() would parse and re-render every node grid, which
   froze the browser for tens of seconds with a few hundred nodes. */
function hpParseSubscriptionOptions() {
  const map = hpCurrentMap;
  if (!map || !Array.isArray(map.children)) return Promise.resolve();
  const sec = map.children.filter((c) => c && c.section === 'subscription')[0];
  if (!sec || !Array.isArray(sec.children)) return Promise.resolve();
  const tasks = [];
  for (const opt of sec.children) {
    if (!opt || opt.subsection || opt instanceof form.Button || typeof opt.parse !== 'function') continue;
    try { tasks.push(Promise.resolve(opt.parse('subscription'))); } catch (e) { tasks.push(Promise.reject(e)); }
  }
  return Promise.all(tasks);
}

/* HP_UCI_CHUNK_V1: LuCI 把同一帧里的 RPC 合并成一个 POST 发给 uhttpd 的 /ubus，uhttpd 对单个 POST 有 64KB
   上限（超过直接断开连接 → ERR_CONNECTION_RESET / 「No related RPC reply」）。「移除全部订阅的节点」
   「删除选中」一次几百个 uci delete 正好超过。这里接管 uci.save()：
   - 大批量删除整个节点：交给路由器本地一次 uci batch 删除并提交（几百个也只要一两秒）；
   - 其余 RPC 分批发送，每批不超过 24KB / 40 个，一批完成再发下一批；
   - 重发时「节点已不存在」不算失败，避免半途失败后再也保存不了。 */
const HP_BATCH_BYTES = 24000, HP_BATCH_MAX = 40, HP_SERVER_RM_MIN = 20;
const HP_RM_SCRIPT = '/etc/homeproxy/scripts/start_subscription_update.sh';

function hpRunBatches(jobs) {
  const out = new Array(jobs.length);
  let i = 0;
  const next = () => {
    if (i >= jobs.length) return Promise.resolve(out);
    const start = i;
    let bytes = 0;
    while (i < jobs.length && i - start < HP_BATCH_MAX && (i === start || bytes + jobs[i].size <= HP_BATCH_BYTES)) {
      bytes += jobs[i].size;
      i++;
    }
    return Promise.all(jobs.slice(start, i).map((j, k) => j.run().then((r) => { out[start + k] = r; }))).then(next);
  };
  return next();
}

function hpNotFound(err) {
  return /ubus code 4\b|Resource not found|Not found/i.test(hpErrText(err));
}

/* 整节删除的 node 节点 ≥ 20 个时，交给路由器本地删除并提交；脚本不支持（旧版）时返回 false，走 RPC 分批。 */
function hpServerRemoveNodes(self, conf) {
  const st = self.state;
  const d = st.deletes[conf], v = st.values[conf] || {}, n = st.creates[conf] || {};
  if (!d) return Promise.resolve(false);
  const sids = Object.keys(d).filter((sid) => d[sid] === true && !n[sid] && v[sid] && v[sid]['.type'] === 'node' && /^[A-Za-z0-9_]+$/.test(sid));
  if (sids.length < HP_SERVER_RM_MIN) return Promise.resolve(false);
  const parts = [];
  for (let i = 0; i < sids.length; i += 200) parts.push(sids.slice(i, i + 200)); /* rpcd file exec 最多 254 个参数 */
  let ok = true;
  return parts.reduce((p, part) => p.then(() => {
    if (!ok) return;
    return L.resolveDefault(fs.exec(HP_RM_SCRIPT, [ '--remove-nodes' ].concat(part)), null).then((res) => {
      if (!res || res.code !== 0 || !/^removed \d+/.test(String(res.stdout || ''))) { ok = false; return; }
      for (const sid of part) { delete d[sid]; delete v[sid]; }
    });
  }), Promise.resolve()).then(() => {
    if (!Object.keys(d).length) delete st.deletes[conf];
    return ok;
  });
}

function hpChunkedSave() {
  const self = this, st = this.state;
  return hpServerRemoveNodes(self, 'homeproxy').then(() => {
    const jobs = [], snew = [], pkgs = {};
    const sz = (o) => 140 + JSON.stringify(o).length;
    for (const conf in st.deletes) {
      for (const sid in st.deletes[conf]) {
        const o = st.deletes[conf][sid];
        const opts = (o === true) ? null : Object.keys(o);
        jobs.push({ size: sz([ conf, sid, opts ]), run: () => self.callDelete(conf, sid, opts).catch((e) => hpNotFound(e) ? null : Promise.reject(e)) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.creates) {
      for (const sid in st.creates[conf]) {
        const sec = st.creates[conf][sid];
        const p = { type: null, name: null, values: {} };
        for (const k in sec) {
          if (k == '.type') p.type = sec[k];
          else if (k == '.create') p.name = sec[k];
          else if (k.charAt(0) != '.') p.values[k] = sec[k];
        }
        snew.push([ sec, jobs.length ]);
        jobs.push({ size: sz(p), run: () => self.callAdd(conf, p.type, p.name, p.values) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.changes) {
      for (const sid in st.changes[conf]) {
        const vals = st.changes[conf][sid];
        jobs.push({ size: sz([ conf, sid, vals ]), run: () => self.callSet(conf, sid, vals) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.reorder) pkgs[conf] = true;
    /* 本地删除已提交、页面上没有别的待保存修改时也要重新载入，让节点列表与路由器一致 */
    if (!Object.keys(pkgs).length && self.loaded && self.loaded.homeproxy) pkgs.homeproxy = true;
    return hpRunBatches(jobs).then((res) => {
      for (const [ sec, idx ] of snew) sec['.name'] = res[idx];
      return self.reorderSections();
    }).then(() => {
      const list = Object.keys(pkgs);
      self.unload(list);
      return self.load(list);
    });
  });
}

if (!uci.__hpChunkedSave) {
  uci.__hpChunkedSave = true;
  uci.save = hpChunkedSave;
}

/* HP_COMMIT_LIGHT_V1: 「只更新此订阅」前的保存/提交。
   原来固定走 uci.save() + uci.commit：uci.save() 结束时会把整个 homeproxy 配置（几百个节点时近 1MB）
   重新 uci get 一遍，还会和同一帧里的其它请求（读日志等）合并成一个批量 RPC，路由器回不出合法的
   JSON 数组时 LuCI 只报「No related RPC reply」。现在：
   - 页面和会话里都没有待保存的修改 → 不保存、不提交，直接去更新；
   - 只有选项修改/删除 → 只发这几个 set/delete，不重新载入整个配置；
   - 新建节点（导入分享链接）等其它情况才用 uci.save()；
   - 每一步网络类失败自动重试一次，错误里写清楚是哪一步。 */
const hpCallUciChanges = rpc.declare({ object: 'uci', method: 'changes', params: [ 'config' ], expect: { '': {} } });

function hpPendingKinds(conf) {
  const st = uci.state || {};
  const has = (k) => !!(st[k] && st[k][conf] && Object.keys(st[k][conf]).length);
  return { creates: has('creates'), changes: has('changes'), deletes: has('deletes'), reorder: has('reorder') };
}

function hpRetryable(err) {
  return /No related RPC reply|timed out|timeout|XHR|HTTP error|aborted|Failed to fetch|NetworkError/i.test(hpErrText(err));
}

function hpStep(name, fn) {
  const run = (left) => Promise.resolve().then(fn).catch((err) => {
    if (left > 0 && hpRetryable(err))
      return new Promise((r) => setTimeout(r, 1500)).then(() => run(left - 1));
    const e = new Error(name + '：' + hpErrText(err));
    e.hpStep = name;
    throw e;
  });
  return run(1);
}

/* 只发选项级 set/delete，然后把结果并入本地缓存，省掉 uci.save() 的整份重新载入。 */
function hpLightSave(conf) {
  const st = uci.state;
  const c = Object.assign({}, st.changes[conf] || {});
  const d = Object.assign({}, st.deletes[conf] || {});
  const tasks = [];
  for (const sid in d)
    tasks.push(d[sid] === true ? uci.callDelete(conf, sid, null) : uci.callDelete(conf, sid, Object.keys(d[sid])));
  for (const sid in c)
    tasks.push(uci.callSet(conf, sid, c[sid]));
  return Promise.all(tasks).then(() => {
    const v = st.values[conf] || {};
    for (const sid in d) {
      if (d[sid] === true) delete v[sid];
      else if (v[sid]) for (const o in d[sid]) delete v[sid][o];
    }
    for (const sid in c) {
      if (!v[sid]) continue;
      for (const o in c[sid]) {
        if (c[sid][o] == null) delete v[sid][o];
        else v[sid][o] = c[sid][o];
      }
    }
    if (st.changes[conf]) for (const sid in c) delete st.changes[conf][sid];
    if (st.deletes[conf]) for (const sid in d) delete st.deletes[conf][sid];
  });
}

function hpCommitConfig() {
  const conf = 'homeproxy';
  let local = false;
  return hpParseSubscriptionOptions().catch((err) => {
    throw new Error('页面上有字段未通过校验（比如订阅地址格式不对），请先修正：' + hpErrText(err));
  }).then(() => {
    const k = hpPendingKinds(conf);
    local = k.creates || k.changes || k.deletes || k.reorder;
    if (!local) return null;
    if (k.creates || k.reorder || k.deletes) return hpStep('保存修改', () => uci.save());
    return hpStep('保存修改', () => hpLightSave(conf));
  }).then(() => L.resolveDefault(hpCallUciChanges(conf), null)).then((res) => {
    /* 会话里确认没有未提交的修改：不提交（查询失败/回复异常时照常提交） */
    const pending = res && res.changes;
    if (!local && Array.isArray(pending) && !pending.length) return null;
    return hpStep('提交配置', () => hpCallUciCommit(conf));
  }).catch((err) => {
    if (err && /未通过校验/.test(err.message || '')) throw err;
    console.error('[homeproxy-ui] commit', err);
    throw new Error('写入配置失败：' + hpErrText(err));
  }).then(() => L.resolveDefault(fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh'), null)).then(() => {
    try { return Promise.resolve(ui.changes.init()).catch(() => null); } catch (e) { return null; }
  });
}

/* Toasts pinned to the bottom-right of the viewport: visible wherever the page is scrolled. */
function hpToastBox() {
  let box = document.getElementById('hp-toast-box');
  if (!box) {
    box = E('div', { id: 'hp-toast-box', style: 'position:fixed;right:18px;bottom:18px;z-index:30000;display:flex;flex-direction:column;align-items:flex-end;gap:8px;max-width:min(480px,calc(100vw - 36px));max-height:70vh;overflow:auto;pointer-events:none' });
    document.body.appendChild(box);
  }
  /* Stay above the sticky 保存/应用/复位 bar so it remains clickable. */
  const bar = document.querySelector('.cbi-page-actions');
  if (bar) {
    const r = bar.getBoundingClientRect();
    const fixed = /fixed|sticky/.test(getComputedStyle(bar).position) && r.top < window.innerHeight && r.bottom > 0;
    box.style.bottom = (fixed ? Math.max(18, Math.round(window.innerHeight - r.top) + 10) : 18) + 'px';
  }
  return box;
}

const HP_TOAST_COLORS = { info: '#1a73e8', done: '#1e8e3e', error: '#d93025' };

function hpNotify(content, kind, timeout) {
  const text = (content && content.textContent != null) ? content.textContent : String(content == null ? '' : content);
  if (!kind) kind = /失败|错误|超时|无法/.test(text) ? 'error' : 'info';
  const body = E('div', { style: 'flex:1;min-width:0;white-space:pre-wrap;word-break:break-word' }, [ content ]);
  const toast = E('div', { class: 'hp-toast', style: 'pointer-events:auto;display:flex;gap:10px;align-items:flex-start;padding:10px 12px;border-radius:12px;box-shadow:0 8px 28px rgba(0,40,90,.28);background:rgba(255,255,255,.98);color:#0b2545;font-size:13px;line-height:1.55;font-weight:600;border-left:5px solid ' + HP_TOAST_COLORS[kind] });
  const close = E('button', { type: 'button', title: '关闭', style: 'flex:none;border:0;background:transparent;font-size:18px;line-height:1;cursor:pointer;color:#5f6b7a;padding:0 2px', click: () => toast.remove() }, '×');
  toast.appendChild(body);
  toast.appendChild(close);
  hpToastBox().appendChild(toast);
  if (timeout === undefined) timeout = kind === 'error' ? 0 : 12000;
  let timer = timeout ? setTimeout(() => toast.remove(), timeout) : null;
  return {
    toast,
    update(newContent, newKind, newTimeout) {
      body.textContent = '';
      body.appendChild(typeof newContent === 'string' ? document.createTextNode(newContent) : newContent);
      if (newKind) toast.style.borderLeftColor = HP_TOAST_COLORS[newKind] || HP_TOAST_COLORS.info;
      if (timer) { clearTimeout(timer); timer = null; }
      if (newTimeout) timer = setTimeout(() => toast.remove(), newTimeout);
    }
  };
}

/* Status line directly under the button that was clicked. */
function hpInline(btn) {
  if (!btn || !btn.closest) return null;
  const field = btn.closest('.cbi-value-field') || btn.parentNode;
  if (!field) return null;
  let line = field.querySelector('.hp-inline-status');
  if (!line) {
    line = E('div', { class: 'hp-inline-status', style: 'margin-top:6px;font-size:13px;font-weight:700;white-space:pre-wrap;word-break:break-word' });
    field.appendChild(line);
  }
  return line;
}

/* Turn updater log lines into short Chinese explanations. */
function hpHumanize(line) {
  line = String(line || '').replace(/^.*\[SUBSCRIBE\]\s*/, '').trim();
  if (!line) return '';
  let m = line.match(/^(.*?)Failed to fetch resources from (\S+):\s+(.*)$/);
  if (m) m = [ m[0], m[2], m[3], m[1] ];
  if (m) {
    let host = m[1];
    try { host = new URL(m[1]).hostname; } catch (e) { }
    const d = m[2];
    let why = '连接失败';
    if (/exit status 4\b/.test(d)) why = '直连不通（网络/DNS 被阻断或超时）';
    else if (/exit status 5\b/.test(d)) why = 'SSL 证书校验失败';
    else if (/exit status 8\b/.test(d)) why = '服务器返回错误（地址失效或需要 token）';
    else if (/exit status 6\b/.test(d)) why = '需要认证';
    if (/127\.0\.0\.1:5330|over proxy 127\.0\.0\.1/.test(d)) why += '；走本地代理也失败（HomeProxy 未运行或代理节点不可用）';
    return (m[3] || '') + '拉取失败 ' + host + '：' + why;
  }
  if ((m = line.match(/^Successfully fetched (\d+) nodes of total (\d+) from (\S+?)\.?$/))) {
    let host = m[3];
    try { host = new URL(m[3]).hostname; } catch (e) { }
    return '已获取 ' + host + '：' + m[1] + ' 个节点（原始 ' + m[2] + ' 条）';
  }
  if ((m = line.match(/^(\d+) nodes added, (\d+) removed, (\d+) modified/))) return '新增 ' + m[1] + '，删除 ' + m[2] + '，修改 ' + m[3];
  if (/no valid node found/i.test(line)) return '没有拿到可用节点，原有节点已保留';
  if (/^Update failed; no valid subscription node was fetched/.test(line)) return '没有拿到可用节点，原有节点已保留，HomeProxy 未重启';
  if (/^Successfully updated subscriptions/.test(line)) return '订阅更新完成';
  if (/restart deferred/.test(line)) return '节点已保存；队列里的订阅全部更新完后统一重启一次 HomeProxy（只断一次网，配置没变就不重启）';
  if (/^Restarting service once/.test(line)) return '正在统一重启 HomeProxy（全部订阅只重启这一次）…';
  if (/^HomeProxy restarted after subscription updates/.test(line)) return 'HomeProxy 已统一重启';
  if (/^Restarting service/.test(line)) return '正在重启 HomeProxy…';
  if (/do not affect the running configuration/.test(line)) return '订阅变化没有影响正在使用的配置，HomeProxy 未重启（没有断网）';
  if ((m = line.match(/^Main proxy fetch failed .*retrying/))) return '经主代理拉取失败，1.5 秒后重试…';
  if (/^Subscription fetched through existing main proxy/.test(line)) return '订阅已通过现有主代理组拉取';
  if ((m = line.match(/^Direct fetch failed .*retrying/))) return '直连失败，1.5 秒后重试…';
  if ((m = line.match(/^Direct retry failed .*local mixed proxy/))) return '直连重试失败，改走本地代理…';
  if ((m = line.match(/^Adding node: (.*)\.$/))) return '新增节点：' + m[1];
  if ((m = line.match(/^Removing node: (.*)\.$/))) return '移除节点：' + m[1];
  if ((m = line.match(/^Skipping duplicate endpoint.*: (.*)\.$/))) return '跳过重复节点：' + m[1];
  if ((m = line.match(/^Skipping blacklist node: (.*)\.$/))) return '按关键词过滤：' + m[1];
  if ((m = line.match(/^Skipping endpoint already owned by another subscription: (.*?)\.?$/))) return '与其他订阅重复，跳过：' + m[1];
  return line;
}

function hpHumanizeAll(text) {
  return String(text || '').split('\n').map(hpHumanize).filter(Boolean)
    .filter((v, i, a) => a.indexOf(v) === i).join('\n');
}

function hpSetInline(line, text, kind) {
  if (!line) return;
  line.textContent = text;
  line.style.color = HP_TOAST_COLORS[kind] || HP_TOAST_COLORS.info;
}

function hpQueueNotice(text) {
  try { sessionStorage.setItem(HP_NOTICE_KEY, text); } catch (e) { }
}

function hpShowQueuedNotice() {
  let text = null;
  try { text = sessionStorage.getItem(HP_NOTICE_KEY); sessionStorage.removeItem(HP_NOTICE_KEY); } catch (e) { }
  if (text)
    hpNotify(text, /失败|无法解析/.test(text) ? 'error' : 'done', 20000);
}

/* Split pasted text into share links: one per line, several per line separated by
   whitespace, or a base64-encoded subscription blob. Raw spaces inside a #label are kept. */
function hpSplitLinks(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '').trim();
  if (!raw) return [];
  const scheme = /[a-z][a-z0-9+.-]*:\/\//i;
  let lines = raw.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
  if (!lines.some((l) => scheme.test(l))) {
    try {
      let b = raw.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
      while (b.length % 4) b += '=';
      const bin = atob(b);
      const decoded = new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
      if (scheme.test(decoded))
        lines = decoded.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
    } catch (e) { }
  }
  const out = [];
  for (const line of lines)
    for (const part of line.split(/\s+(?=[a-z][a-z0-9+.-]*:\/\/)/i))
      if (part.trim()) out.push(part.trim());
  return out.filter((v, i, a) => a.indexOf(v) === i);
}

/* A literal '%' or broken escape in the #label made decodeURIComponent() throw and
   silently abort the whole import in the original handler. */
function hpSanitizeLink(link) {
  const i = link.indexOf('#');
  if (i < 0) return link;
  const frag = link.slice(i + 1);
  try { decodeURIComponent(frag); return link; } catch (e) { }
  return link.slice(0, i + 1) + encodeURIComponent(frag);
}

function hpNodeKey(c) {
  /* HP_DUP_ALIAS_V1：别名/名称算进键，同域名不同项目不算重复、不跳过 */
  return [ c.label || '', c.type, c.address, c.port, c.uuid || c.password || '', c.ws_path || c.http_path || c.grpc_servicename || '',
    c.ws_host || c.httpupgrade_host || '', c.tls_sni || '', c.masque_link || '' ].map((v) => Array.isArray(v) ? v.join(',') : (v == null ? '' : String(v))).join('|');
}

function installLinkImport(ss, config, features, parseShareLink, md5) {
  ss.handleLinkImport = function() {
    const textarea = new ui.Textarea('', { rows: 10, placeholder: 'vless://…  vmess://…  ss://…  trojan://…  hysteria2://…（每行一条，也可粘贴 base64 订阅内容）' });
    const status = E('div', { class: 'hp-import-status', style: 'margin:.6em 0;white-space:pre-wrap;font-weight:600' });
    const setStatus = (text, bad) => {
      status.textContent = text || '';
      status.style.color = bad ? '#d93025' : '';
    };
    let busy = false;

    const doImport = () => {
      if (busy) return;
      const links = hpSplitLinks(textarea.getValue());
      if (!links.length) {
        setStatus('没有输入内容。', true);
        return;
      }
      busy = true;
      setStatus('正在解析 ' + links.length + ' 条链接…');
      const allowInsecure = uci.get(config, 'subscription', 'allow_insecure');
      const packetEncoding = uci.get(config, 'subscription', 'packet_encoding');
      const existingKeys = new Set();
      uci.sections(config, 'node', (n) => existingKeys.add(hpNodeKey(n)));
      let added = 0, duplicate = 0;
      const failed = [];

      links.forEach((link, idx) => {
        let cfg = null;
        try {
          cfg = parseShareLink(hpSanitizeLink(link), features);
        } catch (e) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：' + hpErrText(e));
          return;
        }
        if (!cfg) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：不支持的协议或格式');
          return;
        }
        if (!cfg.label) cfg.label = (cfg.address || 'node') + ':' + (cfg.port || '');
        if (cfg.tls === '1' && allowInsecure === '1') cfg.tls_insecure = '1';
        if ([ 'vless', 'vmess' ].includes(cfg.type)) cfg.packet_encoding = packetEncoding;
        const key = hpNodeKey(cfg);
        if (existingKeys.has(key)) { duplicate++; return; }
        /* Same label used to overwrite an existing node (md5(label) collision): suffix it instead. */
        const base = cfg.label;
        let n = 2, sid = md5(cfg.label);
        while (uci.get(config, sid)) {
          cfg.label = base + ' (' + (n++) + ')';
          sid = md5(cfg.label);
        }
        sid = uci.add(config, 'node', sid);
        Object.keys(cfg).forEach((k) => {
          if (cfg[k] != null && cfg[k] !== '') uci.set(config, sid, k, cfg[k]);
        });
        existingKeys.add(key);
        added++;
      });

      const summary = '新增 ' + added + ' 个节点' + (duplicate ? '，跳过重复 ' + duplicate + ' 个' : '') +
        (failed.length ? '，无法解析 ' + failed.length + ' 条' : '') + '（共 ' + links.length + ' 条）。';
      const failText = failed.length ? '\n' + failed.slice(0, 8).join('\n') + (failed.length > 8 ? '\n…' : '') : '';
      if (!added) {
        busy = false;
        setStatus((duplicate && !failed.length ? '这些节点都已存在，没有新增。' : '没有可导入的节点：') + summary + failText, !duplicate || failed.length);
        return;
      }
      setStatus(summary + '\n正在保存到路由器…');
      return hpCommitConfig(false).then(() => {
        setStatus(summary + '\n已保存，正在刷新页面…');
        hpQueueNotice('导入分享链接：' + summary + failText);
        location.reload();
      }).catch((err) => {
        busy = false;
        console.error('[homeproxy-ui] import', err);
        setStatus('导入失败：' + hpErrText(err) + '\n' + summary + failText, true);
      });
    };

    ui.showModal(_('Import share links'), [
      E('p', _('Support Hysteria, Shadowsocks, Trojan, v2rayN (VMess), and XTLS (VLESS) online configuration delivery standard.')),
      textarea.render(),
      status,
      E('div', { class: 'right' }, [
        E('button', { class: 'btn', click: ui.hideModal }, [ _('Cancel') ]), ' ',
        E('button', { class: 'btn cbi-button-action', click: ui.createHandlerFn(this, doImport) }, [ _('Import') ])
      ])
    ]);
  };
}

function hpReadLastLogLine(skip) {
  return L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    const lines = String(log || '').trim().split('\n').slice(skip || 0).filter((l) => l.indexOf('[SUBSCRIBE]') >= 0);
    return lines.length ? lines[lines.length - 1].replace(/^.*\[SUBSCRIBE\]\s*/, '') : '';
  });
}

const HP_ACTIVE_NOTES = {};

/* Returns true (and flashes the existing toast) when this job is already running. */
function hpAlreadyRunning(title) {
  const n = HP_ACTIVE_NOTES[title];
  if (!n || !n.toast.toast.isConnected) return false;
  const el = n.toast.toast;
  el.animate && el.animate([ { transform: 'scale(1)' }, { transform: 'scale(1.04)' }, { transform: 'scale(1)' } ], { duration: 350 });
  if (!el.parentNode) hpToastBox().appendChild(el);
  return true;
}

function hpReloadButton() {
  return E('button', { type: 'button', class: 'btn cbi-button cbi-button-apply', style: 'margin-top:6px', click: () => location.reload() }, '刷新页面查看新节点');
}

function hpProgressNote(title, anchor) {
  const toast = hpNotify(title + '：正在保存并提交…', 'info', 0);
  const inline = hpInline(anchor);
  hpSetInline(inline, '正在保存并提交…', 'info');
  const t0 = Date.now();
  const note = { skip: 0, toast };
  HP_ACTIVE_NOTES[title] = note;
  if (anchor && anchor.classList) anchor.classList.add('spinning');
  note.ready = L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    note.skip = String(log || '').trim().split('\n').length;
  });
  return Object.assign(note, {
    log: () => hpReadLastLogLine(note.skip),
    info: (text) => {
      toast.update(title + '：' + text, 'info');
      hpSetInline(inline, text, 'info');
    },
    set: (state, extra) => {
      const sec = Math.round((Date.now() - t0) / 1000);
      const t = state + '（已用 ' + sec + ' 秒）' + (extra ? ' — ' + hpHumanize(extra) : '');
      toast.update(title + '：' + t, 'info');
      hpSetInline(inline, t, 'info');
    },
    done: (text, kind, offerReload) => {
      kind = kind || (/失败|超时/.test(text) ? 'error' : 'done');
      text = hpHumanizeAll(text);
      if (HP_ACTIVE_NOTES[title] === note) delete HP_ACTIVE_NOTES[title];
      if (anchor && anchor.classList) anchor.classList.remove('spinning');
      if (offerReload) {
        toast.update(E('div', {}, [ E('div', {}, title + '：' + text), hpReloadButton() ]), kind, 0);
        if (inline) { hpSetInline(inline, text, kind); inline.appendChild(E('div', {}, hpReloadButton())); }
      } else {
        toast.update(title + '：' + text, kind, kind === 'error' ? 0 : 15000);
        hpSetInline(inline, text, kind);
      }
    }
  });
}

function addSubscriptionControls(section, subinfo) {
  window.__hpSubInfo = (subinfo || []).map((i) => ({ hash: i.hash, title: i.title }));
  for (const info of subinfo) {
    const update = section.taboption('subscription', form.Button, '_update_sub_' + info.hash,
      '更新订阅：' + info.title);
    update.inputstyle = 'apply';
    update.inputtitle = function() {
      let count = 0;
      uci.sections('homeproxy', 'node', (node) => {
        if (node.grouphash === info.hash) count++;
      });
      return '只更新此订阅（当前 ' + count + ' 个节点）';
    };
    update.onclick = function(ev) {
      const anchor = (ev && (ev.currentTarget || ev.target)) || document.activeElement;
      if (hpAlreadyRunning('订阅「' + info.title + '」')) return;
      const note = hpProgressNote('订阅「' + info.title + '」', anchor);
      return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate(info.hash, note)).then((res) => {
        if (res.code !== 0) {
          note.done('启动失败：' + (res.stderr || res.stdout || '未知错误'), 'error');
          return;
        }
        watchUpdate(info.hash, info.title, note);
      }).catch((err) => {
        note.done('启动失败：' + hpErrText(err), 'error');
      });
    };

    const week = section.taboption('subscription', form.MultiValue, 'sub_week_' + info.hash,
      '「' + info.title + '」更新星期',
      '点选更新日期；一个都不选 = 每天。只有填写下面的「几点」才会自动更新。');
    week.value('1', '周一');
    week.value('2', '周二');
    week.value('3', '周三');
    week.value('4', '周四');
    week.value('5', '周五');
    week.value('6', '周六');
    week.value('0', '周日');
    week.rmempty = true;
    week.depends('auto_update', '1');
    /* 界面由独立星期按钮接管，不再使用原生 MultiValue 下拉重绘 */
    week.modalonly = false;

    const hours = section.taboption('subscription', form.Value, 'sub_hours_' + info.hash,
      '「' + info.title + '」更新时间（几点）',
      '填 0-23 的整点，多个用英文逗号隔开，例如 3 或 3,15；留空 = 此订阅不自动更新。');
    hours.placeholder = '留空 = 不自动更新';
    hours.rmempty = true;
    hours.depends('auto_update', '1');
    hours.validate = function(_section_id, value) {
      if (!value) return true;
      if (!/^\d{1,2}(\s*,\s*\d{1,2})*$/.test(value.trim()))
        return '请填 0-23 的整点，多个用英文逗号隔开';
      for (const hour of value.split(',')) {
        const n = parseInt(hour.trim(), 10);
        if (n < 0 || n > 23) return '小时必须在 0-23 之间';
      }
      return true;
    };
  }
}

/* HP_START_RECOVER_V1：「启动更新」请求超时 / 被浏览器中断（路由器忙时常见）时，后台往往已经排上队。
   先查后台状态：排队中 / 更新中，或刚刚（这次点击之后）已经出了结果 → 当作启动成功，接着显示进度；
   查不到这次的任务 → 自动再发一次启动（脚本不会重复排队）；再失败才显示「启动失败」。 */
function hpStartUpdate(hash, note) {
  const START = '/etc/homeproxy/scripts/start_subscription_update.sh';
  const t0 = Date.now();
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const check = (left) => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash, 'age' ]).then((res) => {
    const lines = String(res.stdout || '').trim().split('\n');
    const st = lines[0] || '';
    const am = lines.map((l) => l.match(/^@age (\d+)$/)).filter(Boolean)[0];
    const age = am ? +am[1] : Infinity;
    const since = Math.ceil((Date.now() - t0) / 1000) + 5;
    if (st === 'queued' || st === 'running') return true;
    if ((st === 'done' || st === 'error') && age <= since) return true;
    if (left > 0) return wait(3000).then(() => check(left - 1));
    return false;
  }, () => (left > 0) ? wait(3000).then(() => check(left - 1)) : false);
  return fs.exec(START, [ hash ]).catch((err) => {
    if (!hpRetryable(err)) throw err;
    if (note) note.info('启动请求没有及时回应（路由器较忙），正在查看后台是否已经开始…');
    return check(2).then((ok) => {
      if (ok) return { code: 0, stdout: 'queued', recovered: true };
      if (note) note.info('后台还没收到任务，正在重新发送启动请求…');
      return fs.exec(START, [ hash ]).catch((err2) => {
        if (!hpRetryable(err2)) throw err2;
        return check(3).then((ok2) => {
          if (ok2) return { code: 0, stdout: 'queued', recovered: true };
          throw new Error(hpErrText(err2) + '（已重试 1 次；请稍后再点一次，已经排队的任务不会重复）');
        });
      });
    });
  });
}

function waitForUpdate(hash, note) {
  return new Promise((resolve, reject) => {
    let attempts = 0;
    const poll = () => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const state = output.split('\n')[0] || '';
      if (state === 'running' || state === 'queued' || state === 'idle') {
        if (note) note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 900) return setTimeout(poll, 2000);
        return reject(new Error('订阅更新状态等待超时（后台任务可能仍在运行）'));
      }
      if (state === 'done') return resolve(output);
      if (state === 'busy') return reject(new Error('另一个订阅正在更新'));
      if (state === 'error') return reject(new Error(output.split('\n').slice(1).join(' ')));
      if (attempts++ >= 900) return reject(new Error('订阅更新状态等待超时'));
      setTimeout(poll, 2000);
    }).catch((err) => {
      /* 单次读取失败（rpcd 繁忙/连接被断）不终止等待 */
      if (attempts++ < 900) return setTimeout(poll, 3000);
      reject(err);
    });
    setTimeout(poll, 1200);
  });
}

function startAllUpdate() {
  if (hpAlreadyRunning('更新全部订阅')) return Promise.resolve();
  const note = hpProgressNote('更新全部订阅', document.activeElement);
  return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate('all', note)).then((res) => {
    if (res.code !== 0) throw new Error(res.stderr || res.stdout || '无法启动后台更新');
    return waitForUpdate('all', note);
  }).then((out) => {
    const summary = String(out || '').split('\n').slice(1).filter(Boolean).join('\n');
    if (note && /restart deferred/.test(String(out || ''))) { hpFollowRestart(note, out); return out; }
    if (note) note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
    return out;
  }, (err) => {
    if (note) note.done('失败：' + hpErrText(err));
    throw err;
  });
}

/* HP_DEFER_RESTART: one clear result line from the updater log ("成功：获取…新增…删除…修改…"). */
function hpResultLine(raw) {
  const t = String(raw || '');
  let fetched = 0, total = 0, any = false;
  t.replace(/Successfully fetched (\d+) nodes of total (\d+)/g, (_m, a, b) => { fetched += +a; total += +b; any = true; return ''; });
  const c = t.match(/(\d+) nodes added, (\d+) removed(?:, (\d+) modified)?/);
  if (!c) return '✅ 更新成功';
  return '✅ 更新成功：' + (any ? '获取 ' + fetched + ' 个节点（原始 ' + total + ' 条），' : '') +
    '新增 ' + c[1] + '，删除 ' + c[2] + '，修改 ' + (c[3] || 0);
}

/* After a queued subscription finishes: show its result at once, then follow the single batch restart. */
function hpFollowRestart(note, raw) {
  let n = 0;
  const res = hpResultLine(raw);
  const poll = () => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ 'restart' ]).then((r) => {
    const lines = String(r.stdout || '').trim().split('\n');
    const st = lines.shift() || '';
    const msg = lines.join(' ');
    if (st === 'queued' || st === 'running') {
      note.info(res + '\n' + (st === 'queued' ? '⏳ 节点已保存，等队列里其余订阅完成后统一重启一次（没断网）' : '🔄 ' + (msg || '正在统一重启 HomeProxy…')));
      if (n++ < 600) return setTimeout(poll, 3000);
      return note.done(res + '\n统一重启状态等待超时；后台仍会继续。');
    }
    note.done(res + '\n' + (msg || '已应用'), 'done', true);
  }).catch(() => { if (n++ < 600) setTimeout(poll, 4000); else note.done(res + '\n读取统一重启状态失败'); });
  poll();
}

function watchUpdate(hash, title, note) {
  let attempts = 0;
  note = note || hpProgressNote('订阅「' + title + '」');
  const poll = () => {
    fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const lines = output.split('\n');
      const state = lines.shift() || '';
      if (state === 'running' || state === 'idle' || state === 'queued') {
        note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 450) setTimeout(poll, 2000);
        else note.done('状态等待超时；后台任务可能仍在运行。');
        return;
      }
      if (state === 'done') {
        if (/restart deferred/.test(output)) return hpFollowRestart(note, output);
        if (/nodes added/.test(output)) return note.done(hpResultLine(output) + '\n节点没有变化，HomeProxy 未重启（没有断网）', 'done', false);
        const summary = lines.filter(Boolean).map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => !/^Skipping /.test(l)).slice(-4).join('\n');
        note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
      } else if (state === 'error') {
        note.done('❌ 更新失败（原有节点已保留，HomeProxy 未重启）：' + lines.map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => l && !/^Skipping /.test(l)).slice(-3).join('\n'), 'error');
      } else if (state === 'busy') {
        note.done('另一个订阅正在更新，请稍后再试。', 'error');
      } else if (attempts++ < 180) {
        setTimeout(poll, 2000);
      } else {
        note.done('订阅更新状态等待超时；后台任务可能仍在运行。', 'error');
      }
    }).catch((err) => {
      if (attempts++ < 180) setTimeout(poll, 2000);
      else note.done('读取订阅更新状态失败：' + err, 'error');
    });
  };
  setTimeout(poll, 1200);
}

function attachWeekPickers(root) {
  const DAY_OPTS = [
    { v: '1', t: '周一' }, { v: '2', t: '周二' }, { v: '3', t: '周三' },
    { v: '4', t: '周四' }, { v: '5', t: '周五' }, { v: '6', t: '周六' }, { v: '0', t: '周日' }
  ];
  const toList = (v) => {
    if (Array.isArray(v)) return v.map(String).filter(Boolean);
    if (v == null || v === '') return [];
    return String(v).split(/[\s,]+/).filter(Boolean);
  };

  /*
   * 星期选择：不再调用 MultiValue/下拉的 setValue（会触发整控件重绘卡死）。
   * 只维护隐藏 input[name=...] 列表 + uci 缓存；保存时表单照常序列化这些 hidden。
   * 「每天（清空）」= 不写任何星期值（与原定时解析一致）。
   */
  const holders = new Set();
  root.querySelectorAll('.cbi-value[data-name^="sub_week_"]').forEach((cv) => holders.add(cv));
  root.querySelectorAll('[id*="sub_week_"]').forEach((item) => {
    const box = item.matches('.cbi-dropdown, select') ? item : (item.querySelector('.cbi-dropdown, select'));
    if (box) holders.add(box.closest('.cbi-value') || box.parentNode);
  });

  holders.forEach((cv) => {
    if (!cv || cv.dataset.hpWeekPicker === '1') return;
    const name = cv.getAttribute('data-name') || '';
    if (!name.startsWith('sub_week_')) {
      const guess = (cv.querySelector('[name*="sub_week_"]') || {}).name || '';
      if (!guess.includes('sub_week_')) return;
    }
    const optName = name.startsWith('sub_week_') ? name :
      ((cv.querySelector('[name*="sub_week_"]') || {}).name || '').replace(/\[\]$/, '');
    if (!optName) return;

    cv.dataset.hpWeekPicker = '1';

    /* 读出现有值：优先 UCI，其次控件实例，再次已有 hidden */
    let initial = [];
    try {
      const sid = cv.getAttribute('data-section-id') || 'subscription';
      initial = toList(uci.get('homeproxy', sid, optName));
    } catch (e) { }
    if (!initial.length) {
      const box = cv.querySelector('.cbi-dropdown');
      if (box) {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') initial = toList(inst.getValue());
        } catch (e) { }
      }
    }
    if (!initial.length) {
      initial = Array.from(cv.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]'))
        .map((i) => i.value).filter(Boolean);
    }

    const field = cv.querySelector('.cbi-value-field') || cv;
    /* 彻底隐藏原 MultiValue / 下拉 / 多选，避免任何重绘路径 */
    field.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((el) => {
      el.style.setProperty('display', 'none', 'important');
      el.setAttribute('aria-hidden', 'true');
    });

    /* 独立隐藏域容器：表单提交只认这些 input */
    let hidWrap = field.querySelector('.hp-week-hiddens');
    if (!hidWrap) {
      hidWrap = document.createElement('div');
      hidWrap.className = 'hp-week-hiddens';
      hidWrap.style.display = 'none';
      field.appendChild(hidWrap);
    }

    const state = new Set(initial);
    const chips = [];

    const writeHiddens = () => {
      hidWrap.replaceChildren();
      /* 清掉字段里其它同名 hidden，避免重复 */
      field.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]').forEach((n) => {
        if (!hidWrap.contains(n)) n.remove();
      });
      const ordered = DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      ordered.forEach((v) => {
        const inp = document.createElement('input');
        inp.type = 'hidden';
        inp.name = optName;
        inp.value = v;
        hidWrap.appendChild(inp);
      });
      try {
        const sid = cv.getAttribute('data-section-id') || 'subscription';
        uci.set('homeproxy', sid, optName, ordered.length ? ordered : null);
      } catch (e) { }
    };

    const syncChips = () => {
      chips.forEach((c) => c.el.classList.toggle('on', state.has(c.v)));
    };

    const picker = document.createElement('div');
    picker.className = 'hp-week-picker';
    DAY_OPTS.forEach((o) => {
      const chip = document.createElement('button');
      chip.type = 'button';
      chip.className = 'hp-week-chip';
      chip.textContent = o.t;
      chip.addEventListener('click', (ev) => {
        ev.preventDefault();
        ev.stopPropagation();
        if (state.has(o.v)) state.delete(o.v); else state.add(o.v);
        writeHiddens();
        syncChips();
      });
      picker.appendChild(chip);
      chips.push({ v: o.v, el: chip });
    });
    const all = document.createElement('button');
    all.type = 'button';
    all.className = 'hp-week-chip all';
    all.textContent = '每天（清空）';
    all.addEventListener('click', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      state.clear();
      writeHiddens();
      syncChips();
    });
    picker.appendChild(all);

    /* 插在字段最前，不碰原控件实例 */
    field.insertBefore(picker, field.firstChild);
    writeHiddens();
    syncChips();
    const hookValue = () => {
      const val = () => DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      cv.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((box) => {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') inst.getValue = val;
        } catch (e) { }
      });
    };
    hookValue();
  });
}

/* HP_SUB_NODE_DELETE_V1：批量选择条改成可重挂（节点表格是切标签时才渲染的，原来只在 attach 时试一次、
 * 那时一行都没有就永远不出现）；另外把「订阅已删除的孤儿节点」单独分成一个范围，方便一键清掉。 */
function attachBatchSelector(root, config, map) {
  /* HP_SUB_NODE_DELETE_V1.1：只认 node 类型的行。订阅设置那一节的行同样带 data-section-id，
   * 不过滤的话操作条会被塞进订阅标签里，节点这边只剩勾选框、看不到删除按钮（实机已证实）。 */
  const nodeIds = new Set();
  try { uci.sections(config, 'node', (sec) => nodeIds.add(sec['.name'])); } catch (e) { }
  const rows = Array.from(root.querySelectorAll('tr[data-section-id]')).filter((r) => nodeIds.has(r.getAttribute('data-section-id')));
  if (!rows.length) return;
  if (rows.every((r) => r.querySelector('.hp-node-checkbox-cell'))) return;
  const oldBar = root.querySelector('.hp-node-batchbar');
  if (oldBar) oldBar.remove();
  const css = document.createElement('style');
  css.textContent = `.hp-node-batchbar{display:flex;flex-wrap:wrap;gap:7px;align-items:center;margin:8px 0 12px}.hp-node-batchbar button{cursor:pointer}.hp-node-batchbar .hp-count{font-weight:800;margin-left:auto}.hp-node-check{width:16px;height:16px;cursor:pointer}.hp-node-checkbox-cell{width:32px;text-align:center}.hp-grp-hide{display:none !important}.hp-node-scope{min-width:220px;max-width:100%}`;
  root.appendChild(css);
  const bar = document.createElement('div');
  bar.className = 'hp-node-batchbar';
  const count = document.createElement('span');
  count.className = 'hp-count';
  function button(label, action, style) {
    const el = document.createElement('button');
    el.type = 'button';
    el.className = 'cbi-button ' + (style || '');
    el.textContent = label;
    el.addEventListener('click', action);
    bar.appendChild(el);
    return el;
  }
  const boxes = new Map();
  let lastIndex = -1;
  let scope = '';
  const subs = Array.isArray(window.__hpSubInfo) ? window.__hpSubInfo : [];
  const known = new Set(subs.map((i) => i.hash));
  const groupOf = (id) => {
    let g = '';
    try { g = uci.get(config, id, 'grouphash') || ''; } catch (e) { }
    if (g && known.has(g)) return g;
    return g ? '_orphan' : '_manual';
  };
  const inScope = (id) => scope === '' || groupOf(id) === scope;
  const scopeSel = document.createElement('select');
  scopeSel.className = 'hp-node-scope';
  const addOpt = (value, text) => { const o = document.createElement('option'); o.value = value; o.textContent = text; scopeSel.appendChild(o); };
  const gcount = Object.create(null);
  rows.forEach((row) => { const g = groupOf(row.getAttribute('data-section-id')); gcount[g] = (gcount[g] || 0) + 1; });
  addOpt('', '范围：全部节点（' + rows.length + '）');
  addOpt('_manual', '范围：手动添加（' + (gcount._manual || 0) + '）');
  if (gcount._orphan) addOpt('_orphan', '范围：孤儿节点（订阅已删除）（' + gcount._orphan + '）');
  subs.forEach((i) => addOpt(i.hash, '范围：订阅 ' + i.title + '（' + (gcount[i.hash] || 0) + '）'));
  bar.appendChild(scopeSel);
  function applyScope() {
    rows.forEach((row) => {
      const hide = !inScope(row.getAttribute('data-section-id'));
      row.classList.toggle('hp-grp-hide', hide);
      if (hide) row.style.setProperty('display', 'none', 'important'); else row.style.removeProperty('display');
    });
    updateCount();
  }
  scopeSel.addEventListener('change', () => { scope = scopeSel.value; applyScope(); });
  function updateCount() {
    const n = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).length;
    count.textContent = '已选 ' + n + ' 个节点（当前范围）';
  }
  const tables = new Set();
  rows.forEach((row, index) => {
    const id = row.getAttribute('data-section-id');
    if (!id || boxes.has(id)) return;
    const cell = document.createElement('td');
    cell.className = 'hp-node-checkbox-cell';
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.className = 'hp-node-check';
    box.setAttribute('aria-label', '选择节点 ' + id);
    box.addEventListener('click', (event) => {
      if (event.shiftKey && lastIndex >= 0) {
        const start = Math.min(lastIndex, index), end = Math.max(lastIndex, index);
        for (let i = start; i <= end; i++) {
          const item = boxes.get(rows[i].getAttribute('data-section-id'));
          if (item) item.checked = box.checked;
        }
      }
      lastIndex = index;
      updateCount();
    });
    cell.appendChild(box);
    row.insertBefore(cell, row.firstChild);
    boxes.set(id, box);
    const table = row.closest('table');
    if (table) tables.add(table);
  });
  for (const table of tables) {
    const header = table.querySelector('thead tr');
    if (header && !header.querySelector('.hp-node-checkbox-cell')) {
      const th = document.createElement('th');
      th.className = 'hp-node-checkbox-cell';
      header.insertBefore(th, header.firstChild);
    }
  }
  button('全选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = true; }); updateCount(); });
  button('反选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = !box.checked; }); updateCount(); });
  button('清空', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = false; }); updateCount(); });
  button('删除选中', () => {
    const ids = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).map(([id]) => id);
    if (!ids.length || !confirm('确定删除选中的 ' + ids.length + ' 个节点？')) return;
    for (const id of ids) uci.remove(config, id);
    map.save(null, true).then(() => ui.changes.apply(true)).catch((err) => {
      hpNotify(E('p', '批量删除失败：' + err));
    });
  }, 'cbi-button-reset');
  bar.appendChild(count);
  updateCount();
  const firstTable = rows[0].closest('table');
  const section = (firstTable && firstTable.closest('.cbi-section')) || (firstTable && firstTable.parentNode) || root;
  section.insertBefore(bar, firstTable || section.firstChild);
}

function attach(root, config, map) {
  if (!root) return;
  if (map) hpCurrentMap = map;
  hpShowQueuedNotice();
  if (map && !map._hpSubscriptionSchedulerWrapped) {
    const originalSave = map.save;
    map.save = function(cb, silent) {
      return originalSave.call(this, cb, silent).then((result) =>
        fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh').then(() => result));
    };
    map._hpSubscriptionSchedulerWrapped = true;
  }
  /* m.render() 已完成后挂接一次即可；移除重复的 600ms/2s 全表扫描。 */
  attachWeekPickers(root);
  if (!window.__hpWeekWatch && window.MutationObserver) {
    window.__hpWeekWatch = true;
    let busy = false;
    const run = () => {
      if (busy) return;
      const rows = document.querySelectorAll('.cbi-value[data-name^="sub_week_"]');
      if (!rows.length) return;
      busy = true;
      try {
        let need = false;
        rows.forEach((cv) => {
          if (!cv.querySelector('.hp-week-picker')) {
            if (cv.dataset.hpWeekPicker === '1') delete cv.dataset.hpWeekPicker;
            need = true;
          } else {
            cv.querySelectorAll('.cbi-dropdown, select[multiple]').forEach((el) => {
              if (el.style.display !== 'none') el.style.setProperty('display', 'none', 'important');
            });
          }
        });
        if (need) attachWeekPickers(document);
      } catch (e) {
        console.error('[homeproxy-ui] 星期选择', e);
      }
      busy = false;
    };
    let queued = false;
    new MutationObserver(() => { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; run(); }); }).observe(document.body, { childList: true, subtree: true });
  }
  attachBatchSelector(root, config, map);
  /* HP_SUB_NODE_DELETE_V1：节点表格随标签切换重新渲染，批量选择条要跟着补挂（和星期选择器同款做法） */
  if (!window.__hpBatchWatch && window.MutationObserver) {
    window.__hpBatchWatch = true;
    let bq = false;
    new MutationObserver(() => {
      if (bq) return;
      bq = true;
      requestAnimationFrame(() => { bq = false; try { attachBatchSelector(root, config, map); } catch (e) { } });
    }).observe(document.body, { childList: true, subtree: true });
  }
}

return baseclass.extend({ addSubscriptionControls, attach, startAllUpdate, installLinkImport });
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-score.js <<'__HP_EOF__'
'use strict';
'require baseclass';
/* Kept as a compatibility module because existing client.js imports it. */
return baseclass.extend({ attach: function() {} });
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-theme.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require rpc';
'require uci';
/* HomeProxy UI clean: one style authority; native LuCI control behaviour is untouched. */
const HP_LAYER_VERSION='lee-20261223.2';
const HP_THEME_CSS = `
:root{--hp-bg:#f0ecf4;--hp-card:#fff;--hp-wash:#f4f0f5;--hp-ink:#29213a;--hp-muted:#51465a;--hp-line:#b7a9bf;--hp-accent:#9d5500;--hp-focus:#663b83;--hp-ok:#08774d;--hp-rainbow-1:#df9d19;--hp-rainbow-2:#24aab9;--hp-rainbow-3:#ad7ed4;--hp-rainbow-4:#db70a9;--hp-rainbow-5:#659add;--hp-rainbow-6:#46a782}
:root[data-hp-mode="teal"]{--hp-bg:#201a2a;--hp-card:#30263b;--hp-wash:#40334a;--hp-ink:#faf2e8;--hp-muted:#e1d7e4;--hp-line:#a895ad;--hp-accent:#ffd185;--hp-focus:#f6c56f;--hp-ok:#9af0bb;--hp-rainbow-1:#f3c568;--hp-rainbow-2:#65d0dc;--hp-rainbow-3:#c39bef;--hp-rainbow-4:#f69cca;--hp-rainbow-5:#8cbcff;--hp-rainbow-6:#75d8aa}
#maincontent #view .hp-layer-version{display:inline-block;margin:6px 0;padding:4px 14px;border:1.5px solid var(--hp-rainbow-6);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);font-weight:700}
#maincontent #view{color:var(--hp-ink);background:var(--hp-bg);font-family:system-ui,-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;line-height:1.5}
/* No left/right blank: content fills the main area edge to edge on every page. */
html body #maincontent{margin-inline:0!important;padding-inline:0!important;max-width:none!important;width:auto!important;box-sizing:border-box}
html body #maincontent #view{margin-inline:0!important;padding-inline:0!important;max-width:none!important;width:100%!important;box-sizing:border-box}
#maincontent #view :is(.cbi-map,.cbi-map-tabbed,.cbi-section,#status_bar,#service_status,#hp-cardboard,#hp-cards-toolbar,.hp-netq,.hp-score,.hp-us){margin-inline:0;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-map,#maincontent #view .cbi-section{min-width:0;max-width:100%;box-sizing:border-box}
/* Section titles are capsules on every page, not full-width theme bars covering the card top. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend){display:inline-block!important;margin:0 0 8px!important;width:fit-content!important;max-width:100%!important;box-sizing:border-box;padding:4px 14px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash);line-height:1.5;overflow-wrap:anywhere}
#maincontent #view :is(h2,h3,h4,legend){color:var(--hp-ink);text-shadow:none}
/* Card rounded top stays whole: nothing square sits over it. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section){overflow:visible;border-radius:22px}
#maincontent #view .cbi-map-descr,#maincontent #view .cbi-section-descr,#maincontent #view .cbi-value-description,#maincontent #view .cbi-tab-descr{color:var(--hp-muted);font-size:14px;font-weight:400;line-height:1.5;white-space:normal;overflow-wrap:anywhere}
#maincontent #view .cbi-value{min-width:0;box-sizing:border-box;margin:0;padding:8px 0}
#maincontent #view .cbi-value-field{min-width:0}
/* Color the outer cards independently without touching layout or page background. */
#maincontent #view #hp-cardboard>.hp-cardwrap{--hp-rim:var(--hp-rainbow-1);border:1px solid var(--hp-rim);border-radius:22px;box-shadow:0 2px 8px #0000000d}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+2){--hp-rim:var(--hp-rainbow-2)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+3){--hp-rim:var(--hp-rainbow-3)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+4){--hp-rim:var(--hp-rainbow-4)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+5){--hp-rim:var(--hp-rainbow-5)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n){--hp-rim:var(--hp-rainbow-6)}
#maincontent #view #hp-cards-toolbar{border:1px solid var(--hp-rainbow-3);border-radius:20px}
/* Native non-card pages (nodes, server and subscription) retain their DOM. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section){box-sizing:border-box;border:1px solid var(--hp-rainbow-3);border-radius:22px;padding:10px;margin-block:8px}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):nth-of-type(3n+1){border-color:var(--hp-rainbow-2)}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):nth-of-type(3n+2){border-color:var(--hp-rainbow-4)}
/* One border per interactive item: table cells are layout only, not giant pills. */
#maincontent #view table.cbi-section-table{border-collapse:separate;border-spacing:0 4px}
#maincontent #view .cbi-section-table-row>:is(td,.td):not(.cbi-section-actions){border:0;border-radius:0;box-shadow:none;padding:6px 8px;background:transparent}
#maincontent #view .cbi-section-table-row>:is(td,.td) :is(.cbi-dropdown,.cbi-button){max-width:100%}
/* No grey wash when hovering a table row (theme default), real and div-grid tables. */
#maincontent #view table :is(tr,.tr):hover,#maincontent #view .cbi-section-table :is(.tr,tr):hover,#maincontent #view table :is(tr,.tr):hover>:is(td,.td,th,.th){background:transparent!important;box-shadow:none!important}
/* Node page: checkbox, subscription tabs and right edge stay inside the section. */
#maincontent #view :is(.cbi-map,.cbi-map-tabbed,.cbi-section){max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-tabmenu{max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-tabmenu>li{flex:0 0 auto;min-width:0;max-width:100%}
#maincontent #view .cbi-tabmenu>li>a{box-sizing:border-box;max-width:100%;white-space:normal;overflow:visible;text-overflow:clip;overflow-wrap:anywhere}
#maincontent #view table.cbi-section-table:has(.hp-node-checkbox-cell){width:100%;max-width:100%;margin-inline:0;box-sizing:border-box}
#maincontent #view table.cbi-section-table:has(.hp-node-checkbox-cell) :is(th,td){min-width:0;overflow-wrap:anywhere}
#maincontent #view table.cbi-section-table :is(th,td).hp-node-checkbox-cell{width:42px;min-width:42px;box-sizing:border-box;padding-inline:10px 4px;text-align:center}
#maincontent #view .hp-node-check{margin:0;vertical-align:middle}
#maincontent #view .hp-node-batchbar{max-width:100%;box-sizing:border-box}
#maincontent #view .hp-node-batchbar .hp-node-scope{flex:1 1 220px;min-width:0;max-width:100%;box-sizing:border-box}
#maincontent #view .hp-node-batchbar .hp-count{max-width:100%;overflow-wrap:anywhere}
/* Node name and label are CFIP-style capsules on every row: thin six-colour
   outline, pale gradient wash, fit-content pill, text wraps inside. */
#maincontent #view .hp-node-capsule{display:inline-block;max-width:100%;box-sizing:border-box;padding:4px 12px;border:1.5px solid var(--hp-cap,var(--hp-rainbow-3));border-radius:999px;background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));color:var(--hp-ink);font-weight:600;line-height:1.45;text-align:left;overflow-wrap:anywhere;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view .hp-node-capsule.hp-cap-1{--hp-cap:var(--hp-rainbow-1)}
#maincontent #view .hp-node-capsule.hp-cap-2{--hp-cap:var(--hp-rainbow-2)}
#maincontent #view .hp-node-capsule.hp-cap-3{--hp-cap:var(--hp-rainbow-3)}
#maincontent #view .hp-node-capsule.hp-cap-4{--hp-cap:var(--hp-rainbow-4)}
#maincontent #view .hp-node-capsule.hp-cap-5{--hp-cap:var(--hp-rainbow-5)}
#maincontent #view .hp-node-capsule.hp-cap-6{--hp-cap:var(--hp-rainbow-6)}
#maincontent #view .cbi-page-actions{max-width:100%;box-sizing:border-box;flex-wrap:wrap;margin-inline:0}
/* Text labels keep native sizing/position and use soft, accessible pill outlines. */
#maincontent #view .cbi-value-title{color:var(--hp-ink);font-weight:600;box-sizing:border-box;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;padding:4px 12px;background:var(--hp-wash);overflow-wrap:anywhere;flex:0 1 auto;max-width:100%;text-align:left}
#maincontent #view #hp-cardboard :is(h2,h3,h4){box-sizing:border-box;width:fit-content;max-width:100%;padding:4px 12px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash)}
#maincontent #view :is(#status_bar,#service_status){background:var(--hp-card);color:var(--hp-ink);border:1px solid var(--hp-rainbow-6);border-radius:20px;padding:10px}
#maincontent #view #service_status [style*="green"]{color:#08723f!important}
#maincontent #view #service_status [style*="red"]{color:#a51f2a!important}
:root[data-hp-mode="teal"] #maincontent #view #service_status [style*="green"]{color:#92eab4!important}
:root[data-hp-mode="teal"] #maincontent #view #service_status [style*="red"]{color:#ff3b30!important}
/* Inputs and dropdowns remain native controls; only their frame is restyled. */
#maincontent #view :is(input:not([type=checkbox]):not([type=radio]):not([type=hidden]),textarea,select){max-width:100%;box-sizing:border-box;background:var(--hp-card);color:var(--hp-ink);border:1px solid var(--hp-rim,var(--hp-rainbow-2));border-radius:999px}
#maincontent #view textarea{border-radius:18px}
#maincontent #view .cbi-value-field :is(input[type=text],input[type=password],input[type=number],select,textarea){width:min(100%,30rem);min-height:36px;padding:6px 12px}
#maincontent #view .cbi-value-field .cbi-dropdown:not(.cbi-button){min-width:0;max-width:100%;width:min(100%,30rem)}
#maincontent #view :is(input,textarea,select,button,.cbi-dropdown):focus-visible{outline:3px solid var(--hp-focus);outline-offset:2px}
#maincontent #view .cbi-dropdown:not(.cbi-button){background:var(--hp-card);border:1px solid var(--hp-rim,var(--hp-rainbow-2));border-radius:999px;color:var(--hp-ink)}
#maincontent #view .cbi-dropdown>ul>li{color:var(--hp-ink)}
#maincontent #view .cbi-dropdown[open]>ul.dropdown{background:var(--hp-card);border-color:var(--hp-line);box-shadow:0 8px 20px #0005}
#maincontent #view .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:var(--hp-wash);color:var(--hp-ink)}
#maincontent #view .cbi-dropdown[open]{z-index:10}
#maincontent #view .hp-cardwrap:has(.cbi-dropdown[open]){z-index:20}
/* Tab and button pills: different thin colored outlines, active state is clear. */
#maincontent #view :is(.cbi-button,button){color:var(--hp-ink);background:var(--hp-wash);border:1px solid var(--hp-rainbow-3);border-radius:999px;min-height:34px;cursor:pointer}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown){background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));padding:6px 14px;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+1){border-color:var(--hp-rainbow-2)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+2){border-color:var(--hp-rainbow-4)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+3){border-color:var(--hp-rainbow-1)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+4){border-color:var(--hp-rainbow-5)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+5){border-color:var(--hp-rainbow-6)}
#maincontent #view :is(.cbi-button,button):not(:disabled):hover{border-color:var(--hp-focus);box-shadow:inset 0 1px 0 #ffffff33,0 3px 9px #0000002a}
#maincontent #view :is(.cbi-button,button):disabled{opacity:.65;cursor:not-allowed}
#maincontent #view .cbi-tabmenu{display:flex;flex-wrap:wrap;gap:6px;padding:0;list-style:none}
#maincontent #view .cbi-tabmenu>li>a{display:block;padding:8px 14px;border:1px solid var(--hp-rainbow-3);border-radius:999px;color:var(--hp-ink);background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));text-decoration:none;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+1)>a{border-color:var(--hp-rainbow-1)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+2)>a{border-color:var(--hp-rainbow-2)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+3)>a{border-color:var(--hp-rainbow-3)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+4)>a{border-color:var(--hp-rainbow-4)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+5)>a{border-color:var(--hp-rainbow-5)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n)>a{border-color:var(--hp-rainbow-6)}
#maincontent #view .cbi-tabmenu>li:is(.cbi-tab,.active)>a{background:linear-gradient(120deg,#53ccdb,#ef9cc9);color:#242035}
#maincontent #view .cbi-dynlist{display:flex;flex-wrap:wrap;gap:8px;max-width:100%}
#maincontent #view .cbi-dynlist>.item{min-width:0;max-width:100%;box-sizing:border-box;overflow-wrap:anywhere;border:1px solid var(--hp-rim,var(--hp-rainbow-5));border-radius:999px}
#maincontent #view table{max-width:100%}
/* Preserve the existing selector and status card behavior while matching their frames. */
#maincontent #view :is(.hp-netq,.hp-score,.hp-us){border-width:1px;border-radius:22px}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node){border-width:1px;border-style:solid;border-color:var(--hp-rainbow-2);border-radius:18px;background:var(--hp-card);color:var(--hp-ink)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+1),#maincontent #view .hp-us .hp-us-node:nth-child(6n+1){border-color:var(--hp-rainbow-1)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+2),#maincontent #view .hp-us .hp-us-node:nth-child(6n+2){border-color:var(--hp-rainbow-2)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+3),#maincontent #view .hp-us .hp-us-node:nth-child(6n+3){border-color:var(--hp-rainbow-3)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+4),#maincontent #view .hp-us .hp-us-node:nth-child(6n+4){border-color:var(--hp-rainbow-4)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+5),#maincontent #view .hp-us .hp-us-node:nth-child(6n+5){border-color:var(--hp-rainbow-5)}
#maincontent #view .hp-us :is(.hp-us-node,.hp-us-tag,.hp-us-stats){border-radius:999px}
#maincontent #view .hp-us :is(.hp-us-group.on,.hp-us-node.sel),#maincontent #view .hp-us :is(.hp-us-group:hover,.hp-us-node:hover){background:var(--hp-wash);color:var(--hp-ink)}
#maincontent #view .hp-us .hp-us-group.on{box-shadow:inset 0 0 0 1px var(--hp-rainbow-6)}
:root[data-hp-mode="teal"] #maincontent #view .hp-us :is(.hp-us-allcard .hp-us-group-name,.hp-us-group-warn){color:#ffd185}
html body #maincontent #view .hp-us button.hp-us-cardbtn{border-width:1px!important}
#hp-mode-toggle{display:inline-flex;align-items:center;gap:8px;margin:6px 0;padding:6px 12px;min-height:36px;background:var(--hp-card);border:1px solid var(--hp-rainbow-3);border-radius:999px;color:var(--hp-ink);cursor:pointer}
#hp-mode-toggle .sw{display:inline-block;width:32px;height:18px;border-radius:10px;background:var(--hp-line);position:relative}
#hp-mode-toggle .knob{position:absolute;left:2px;top:2px;width:14px;height:14px;border-radius:50%;background:#fff}
:root[data-hp-mode="teal"] #hp-mode-toggle .knob{left:16px}
@media(max-width:760px){#maincontent #view .cbi-value-title,#maincontent #view .cbi-value-field{max-width:100%;box-sizing:border-box}}
/* Keep LuCI description icons inside the description, not over the title. */
#maincontent #view .cbi-value-description:not(:empty){display:block;width:auto;position:relative;box-sizing:border-box;margin:8px 0 0;padding:5px 10px 5px 30px;min-width:0;max-width:100%;overflow:visible;-webkit-mask:none;mask:none;border:1px solid var(--hp-line);border-radius:14px;background:var(--hp-wash);overflow-wrap:anywhere}
#maincontent #view .cbi-value-description:not(:empty)::before{position:absolute;left:9px;top:calc(5px + .25em);margin:0;width:1em;height:1em}
/* Large multiline editors need modest corners so first-line text is inside. */
html body #maincontent #view textarea{border-radius:14px!important;padding:12px 14px!important;box-sizing:border-box;line-height:1.5}
/* Compact help indicator without turning it into an oversized button. */
html body :is(#maincontent #view,.modal) .cbi-value :is(.hp-compact-info,.hp35-info){position:static!important;float:none!important;transform:none!important;display:inline-flex!important;vertical-align:middle;align-items:center;justify-content:center;box-sizing:border-box;width:26px!important;min-width:26px!important;max-width:26px!important;height:26px!important;min-height:26px!important;margin:0 0 0 8px!important;padding:0!important;border:1px solid var(--hp-rainbow-2)!important;border-radius:50%!important;box-shadow:none!important;background:var(--hp-card)!important;color:var(--hp-ink)!important;font-size:14px!important;line-height:1!important;flex:0 0 26px}
:is(#maincontent #view,.modal) .cbi-value-title:has(>.hp-compact-label-text),:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){display:flex;align-items:center;gap:8px;white-space:normal;padding:0;border:0;background:transparent;width:100%;max-width:100%;min-width:0;box-sizing:border-box}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-info-wrap{display:contents}
:is(#maincontent #view,.modal) .hp-compact-label-text{display:inline-block;box-sizing:border-box;min-width:0;max-width:none;flex:1 1 auto;padding:4px 12px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash);overflow-wrap:anywhere}
#maincontent #view .hp-netq .hp-netq-card{padding:8px 10px;min-height:52px}
#maincontent #view .hp-netq .hp-ico{width:26px;height:26px}
#maincontent #view .hp-netq .hp-mid{gap:3px}
#maincontent #view .hp-netq .hp-dots{gap:2px}
#maincontent #view .hp-netq .hp-dots i{width:6px;height:6px;min-width:6px}
#maincontent #view .hp-netq .hp-val b{font-size:15px}
/* Readable help is laid out after the control, not as a floating overlay. */
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container){display:block}
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container)>.cbi-value-title{display:inline-block;max-width:100%;text-align:left}
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container)>.cbi-value-field{display:block;margin:8px 0 0;max-width:100%}
#maincontent #view .cbi-value-field>div:has(>.cbi-tooltip-container){display:flex!important;flex-wrap:wrap;align-items:center;gap:8px;max-width:100%;width:100%}
#maincontent #view .cbi-value{height:auto!important}
#maincontent #view :is(.cbi-value-description,.cbi-tooltip-container,.cbi-tooltip){position:static!important;float:none!important;clear:both}
#maincontent #view .cbi-value-field>div>.cbi-value-description{flex:0 0 100%;min-width:0;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-value-field>div>.cbi-tooltip-container{display:block;flex:0 0 100%;min-width:0;max-width:100%;box-sizing:border-box;cursor:default;line-height:1.5}
#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{display:block;position:static;inset:auto;opacity:1;visibility:visible;white-space:normal;overflow-wrap:anywhere;box-sizing:border-box;width:auto;max-width:100%;overflow:visible;-webkit-mask:none;mask:none;margin-top:4px;padding:6px 10px;border:1px solid var(--hp-line);border-radius:14px;box-shadow:none;background:var(--hp-wash);color:var(--hp-muted);font-size:13px;transition:none}
/* Container-relative columns, rather than viewport width, protect narrow cards. */
#maincontent #view .hp-netq,#maincontent #view .hp-score{container-type:inline-size;min-width:0}
#maincontent #view .hp-score-row{display:grid;grid-template-columns:auto minmax(0,1fr) auto;align-items:center;column-gap:8px;row-gap:3px}
#maincontent #view .hp-score-row .nm{min-width:0;overflow-wrap:anywhere;word-break:normal}
#maincontent #view .hp-score-row .meta{grid-column:2 / -1;min-width:0;white-space:normal;overflow-wrap:anywhere}
#maincontent #view .hp-netq .hp-netq-pw{grid-template-columns:repeat(auto-fit,minmax(min(170px,100%),1fr))}
#maincontent #view .hp-netq .hp-netq-exits{grid-template-columns:repeat(auto-fit,minmax(min(220px,100%),1fr))}
#maincontent #view .hp-netq .hp-mid{flex:1 1 auto;min-width:0}
#maincontent #view .hp-netq .hp-mid strong{overflow-wrap:anywhere;word-break:normal;min-width:0}
#maincontent #view .hp-netq .hp-val{flex:0 0 auto;margin-left:auto;padding:2px 8px}
#maincontent #view .hp-netq .hp-netq-pw{grid-template-columns:repeat(auto-fit,minmax(min(200px,100%),1fr))}
@container (max-width: 520px){#maincontent #view .hp-score-rows{grid-template-columns:minmax(0,1fr)}}
/* One frame only on every page: outer card/section keeps its thin line,
   every inner container (status, netq, score, selector, nested section,
   description, tooltip, table cell) loses border, shadow and wash.
   Interactive capsules (input, dropdown, button, tab, label, title,
   dynamic item, node capsule) keep their single pill frame. */
#maincontent #view :is(#status_bar,#service_status,#hp-cards-toolbar,.hp-netq,.hp-score,.hp-us,.cbi-section-node,.cbi-tabcontainer,fieldset),.modal :is(.cbi-section,.cbi-section-node,fieldset){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view :is(.hp-cardwrap,.cbi-section) :is(.cbi-section,.cbi-map,.cbi-map-tabbed){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view :is(#status_bar,#service_status){padding:0}
#maincontent #view :is(.cbi-value,.hp-score-row,.hp-netq details,.hp-netq-path,.hp-netq-feedback,.hp-netq-summary,.hp-us-usage,.hp-us-stats){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view .cbi-value-description:not(:empty),#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{border:0;background:transparent}
#maincontent #view table :is(th,td),#maincontent #view hr{border:0!important;box-shadow:none!important}
/* Bullet capsules are back: a coloured dot leads every pill. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend)::before,#maincontent #view #hp-cardboard :is(h2,h3,h4)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-4)}
#maincontent #view .cbi-value-title:not(:has(.hp-compact-label-text))::before,:is(#maincontent #view,.modal) .hp-compact-label-text::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-2)}
#maincontent #view .hp-node-capsule::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-cap,var(--hp-rainbow-3))}
#maincontent #view .cbi-tabmenu>li>a::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-1)}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(.hp-netq-card):not(#hp-mode-toggle):not(.hp-compact-info):not(.vt-help)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-5)}
#maincontent #view .cbi-dynlist>.item::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-6)}
/* Latency is a bullet capsule in three colours only:
   green up to 120ms, amber up to 400ms, red above 400ms. */
#maincontent #view .hp-lat{transition:none!important;animation:none!important;display:inline-flex;align-items:center;gap:6px;padding:1px 10px;border:1.5px solid currentColor;border-radius:999px;background:var(--hp-card);font-weight:800;line-height:1.45;white-space:nowrap}
#maincontent #view .hp-lat::before{content:"●";font-size:.62em}
#maincontent #view .hp-lat-g{color:#08774d}
#maincontent #view .hp-lat-w{color:#b26a00}
#maincontent #view .hp-lat-b{color:#c81e2b}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-g{color:#7ce8a8}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-w{color:#ffd375}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-b{color:#ff3b30}
#maincontent #view .hp-netq .hp-val,#maincontent #view .hp-netq-card>span:has(>b:is(.good,.warn,.bad,.blue,.muted)){display:inline-flex;align-items:center;gap:5px;padding:2px 12px;border:1.5px solid currentColor;border-radius:999px;background:var(--hp-card);white-space:nowrap}
#maincontent #view .hp-netq .hp-val::before,#maincontent #view .hp-netq-card>span:has(>b:is(.good,.warn,.bad,.blue,.muted))::before{content:"●";font-size:.62em}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.good){color:#08774d}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b:is(.warn,.blue)){color:#b26a00}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.bad){color:#c81e2b}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.muted){color:var(--hp-muted)}
#maincontent #view .hp-val b.blue{color:#b26a00}
:root[data-hp-mode="teal"] #maincontent #view .hp-val b.blue{color:#ffd375}
/* Gradient card design (lee spec): purple-to-teal gradient background,
   orange gradient theme, primary text gold, secondary text yellow,
   gradient titles, card shadow with smooth hover micro-interactions.
   Light is a true light gradient with dark text; teal (dark) keeps the deep purple-teal gradient with gold text — visibly two colours. */
:root{--hp-bg:linear-gradient(135deg,#f8f4ff 0%,#e9f2ff 55%,#dff7ee 135%);--hp-card:linear-gradient(150deg,#fffffff2,#f0e9ffe6);--hp-wash:linear-gradient(150deg,#fff8ea,#ece4ff);--hp-ink:#2b2140;--hp-muted:#5a4a72;--hp-line:#8a6fc9aa;--hp-accent:#c25e00;--hp-focus:#e67a00;--hp-ok:#08774d;--hp-field:linear-gradient(150deg,#ffffff,#f6f1ff);--hp-menu:linear-gradient(160deg,#ffffff,#f0e9ff)}
:root[data-hp-mode="teal"]{--hp-bg:linear-gradient(135deg,#6d4fb8 0%,#3f3566 55%,#1f9d78 135%);--hp-card:linear-gradient(150deg,#4c3f78e0,#372e5ad9);--hp-wash:linear-gradient(150deg,#584a86d9,#2f2752d9);--hp-ink:#ffd452;--hp-muted:#ffe9a8;--hp-line:#ffd4527a;--hp-accent:#ffb347;--hp-focus:#ff9000;--hp-ok:#7ce8a8;--hp-field:linear-gradient(150deg,#4a3f73e6,#372e5ae6);--hp-menu:linear-gradient(160deg,#584a86,#372e5a)}
html body #maincontent{background:var(--hp-bg);background-attachment:fixed}
#maincontent #view{background:transparent;color:var(--hp-ink)}
#maincontent #view :is(.cbi-map-descr,.cbi-section-descr,.cbi-value-description,.cbi-tab-descr,.cbi-tooltip){color:var(--hp-muted)}
#maincontent #view ::placeholder{color:var(--hp-muted);opacity:.75}
/* Cards: gradient fill, soft shadow, lift on hover. Dragging/editing excluded. */
#maincontent #view #hp-cardboard>.hp-cardwrap,#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section),#maincontent #view :is(.hp-netq,.hp-score,.hp-us){background:var(--hp-card)!important;border:1px solid var(--hp-line);border-radius:22px;box-shadow:0 10px 28px #00000040,inset 0 1px 0 #ffffff2e;transition:transform .25s ease,box-shadow .25s ease,border-color .25s ease}
#maincontent #view #hp-cardboard:not(.editing)>.hp-cardwrap:not(.hp-dragging):hover,#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 16px 36px #00000055,0 0 0 1px #ff900055,inset 0 1px 0 #ffffff40}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node){background:var(--hp-wash);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .22s ease,box-shadow .22s ease,border-color .22s ease}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node):hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 12px 26px #0000004d,0 0 0 1px #ff900055}
/* Gradient text on titles; capsule fill kept as second background layer. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend),#maincontent #view #hp-cardboard :is(h2,h3,h4){background-image:linear-gradient(90deg,#ff9000,#ffb347,#ffd452),var(--hp-wash);-webkit-background-clip:text,padding-box;background-clip:text,padding-box;color:transparent;-webkit-text-fill-color:transparent;border-color:#ffb34799;box-shadow:0 4px 14px #00000038,inset 0 1px 0 #ffffff2e}
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend)::before,#maincontent #view #hp-cardboard :is(h2,h3,h4)::before{-webkit-text-fill-color:var(--hp-rainbow-4)}
#maincontent #view h1{background:linear-gradient(90deg,#ff9000,#ffb347,#ffd452);-webkit-background-clip:text;background-clip:text;color:transparent;-webkit-text-fill-color:transparent}
/* Capsules, buttons and tabs: gradient fill, gold text, smooth micro-interactions. */
#maincontent #view :is(.cbi-value-title,.hp-compact-label-text,.hp-node-capsule,.cbi-dynlist>.item){background:var(--hp-wash);color:var(--hp-ink);box-shadow:0 4px 14px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown),#maincontent #view .cbi-tabmenu>li>a{background:var(--hp-wash);color:var(--hp-ink);transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease,background .2s ease}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(:disabled):hover,#maincontent #view .cbi-tabmenu>li>a:hover{transform:translateY(-1px);border-color:#ffb347;box-shadow:0 8px 20px #0000004d,0 0 0 1px #ff900055,inset 0 1px 0 #ffffff40}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(:disabled):active{transform:scale(.98)}
#maincontent #view .cbi-tabmenu>li:is(.cbi-tab,.active)>a{background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;border-color:#ffd452;box-shadow:0 8px 22px #ff90004d,inset 0 1px 0 #ffffff66}
#maincontent #view :is(input:not([type=checkbox]):not([type=radio]):not([type=hidden]),textarea,select),#maincontent #view .cbi-dropdown:not(.cbi-button){background:var(--hp-field);color:var(--hp-ink);transition:border-color .2s ease,box-shadow .2s ease}
#maincontent #view :is(input,textarea,select,.cbi-dropdown):focus{border-color:#ffb347;box-shadow:0 0 0 3px #ff900055}
#maincontent #view .cbi-dropdown[open]>ul.dropdown{background:var(--hp-menu);border-color:#ffb34799;box-shadow:0 14px 32px #00000066}
#maincontent #view .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400}
#hp-mode-toggle{background:var(--hp-wash);color:var(--hp-ink);box-shadow:0 4px 14px #00000038;transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}
#hp-mode-toggle:hover{transform:translateY(-1px);border-color:#ffb347}
#hp-mode-toggle .knob{transition:left .25s ease;background:linear-gradient(145deg,#ffd452,#ff9000)}
/* Mode toggle: knob left = light, right = dark; the current word is
   highlighted as an orange pill, the other word dimmed, so the knob
   position and the label always agree at a glance. */
#hp-mode-toggle .lb{display:inline-flex;align-items:center;gap:2px}
#hp-mode-toggle .lb :is(.hp-mode-light,.hp-mode-dark){padding:2px 9px;border-radius:999px;opacity:.5;font-weight:600;transition:opacity .2s ease,background .2s ease,color .2s ease}
#hp-mode-toggle .lb .hp-mode-sep{opacity:.45}
:root:not([data-hp-mode="teal"]) #hp-mode-toggle .lb .hp-mode-light,:root[data-hp-mode="teal"] #hp-mode-toggle .lb .hp-mode-dark{opacity:1;font-weight:900;background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;box-shadow:0 3px 10px #ff900055,inset 0 1px 0 #ffffff66}
#hp-mode-toggle .sw{border:1px solid #ffb34788;box-shadow:inset 0 1px 4px #00000055}
/* Netq/score follow the same gradient, gold primary, yellow secondary. */
#maincontent #view .hp-netq{color:var(--hp-ink)}
#maincontent #view .hp-netq :is(h3,.hp-netq-group,summary,.hp-netq-ip){color:var(--hp-ink)}
#maincontent #view .hp-netq :is(small,.hp-netq-note,.hp-netq-feedback,.hp-netq-summary,.hp-netq-path,.hp-netq-detail){color:var(--hp-muted)}
#maincontent #view .hp-netq :is(.hp-netq-path,button,a.hp-netq-btn){background:var(--hp-wash);color:var(--hp-ink);border-color:var(--hp-line)}
#maincontent #view .hp-netq .hp-netq-card{background:var(--hp-wash);color:var(--hp-ink);border-color:var(--hp-line);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .22s ease,box-shadow .22s ease,border-color .22s ease}
#maincontent #view .hp-netq .hp-netq-card:hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 12px 26px #0000004d,0 0 0 1px #ff900055}
#maincontent #view .hp-netq .hp-netq-card.selected{background:linear-gradient(140deg,#ff9000cc,#ffb347b3);color:#3a2400;border-color:#ffd452}
#maincontent #view :is(.hp-score,.hp-us){color:var(--hp-ink)}
#maincontent #view .hp-lat,#maincontent #view .hp-netq .hp-val{background:var(--hp-field)}
@media (prefers-reduced-motion:reduce){#maincontent #view *,#maincontent #view *::before,#maincontent #view *::after{transition:none!important}}
/* Status lines form one gradient capsule (running state + current node). */
#maincontent #view #status_bar{align-items:center;overflow:visible!important;height:auto!important;max-height:none!important}
#maincontent #view #service_status{flex:0 1 auto!important;width:fit-content;max-width:100%;box-sizing:border-box;padding:14px 22px!important;border:1.5px solid #ffb347!important;border-radius:999px;background:var(--hp-wash)!important;box-shadow:0 8px 22px #00000040,inset 0 1px 0 #ffffff2e;color:var(--hp-ink);line-height:1.75;overflow:visible!important;height:auto!important;max-height:none!important;overflow-wrap:anywhere;transition:transform .22s ease,box-shadow .22s ease}
#maincontent #view #service_status *{line-height:1.75!important;overflow:visible!important}
#maincontent #view #service_status:hover{transform:translateY(-1px);box-shadow:0 12px 28px #0000004d,0 0 0 1px #ff900055}
#maincontent #view #service_status [style*="green"]{color:#7ce8a8!important}
#maincontent #view #service_status [style*="red"]{color:#ff3b30!important}
/* Explanation never overlaps the next control: every row and field grows
   to fit its description, description stays in flow under the control. */
#maincontent #view .cbi-value{height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important;align-items:flex-start}
#maincontent #view .cbi-value-field,#maincontent #view .cbi-value-field>div{height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important}
#maincontent #view :is(.cbi-value-description,.cbi-tooltip-container,.cbi-tooltip){position:static!important;float:none!important;clear:both!important;height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important;transform:none!important}
#maincontent #view .cbi-value>.cbi-value-description{flex:0 0 100%;width:100%;box-sizing:border-box}
#maincontent #view .cbi-value-title:has(.hp-compact-info){min-width:0}
#maincontent #view .hp-compact-label-text{display:flex;align-items:center;gap:8px;min-width:0;overflow-wrap:anywhere}
#maincontent #view .hp-compact-label-text .hp-compact-info{margin-left:auto!important}
/* Routing-rules table: compact fixed columns, no wide blank gaps,
   actions stay inside the card. Class set by hpMarkNodeCapsules. */
#maincontent #view table.hp-rule-table{table-layout:fixed;width:100%;max-width:100%}
#maincontent #view table.hp-rule-table :is(th,td){min-width:0;overflow-wrap:anywhere;box-sizing:border-box}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(1){width:20%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(2){width:8%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(3){width:24%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(4){width:24%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(5){width:24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr{display:flex;width:100%;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td){min-width:0;overflow-wrap:anywhere;box-sizing:border-box}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(1){flex:0 0 20%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(2){flex:0 0 8%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(3){flex:0 0 24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(4){flex:0 0 24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(5){flex:0 0 24%}
#maincontent #view .hp-rule-table .cbi-section-actions{white-space:normal}
#maincontent #view .hp-rule-table .cbi-section-actions :is(.cbi-button,button){margin:2px}
/* Real-device fixes: light and dark must be visibly two colours on every
   surface (theme/other layers must not repaint light purple), latency red
   is true red (never pink), save bar stays in flow and never covers
   content, alternating/hover row grey is gone. */
html:not([data-hp-mode="teal"]) body,html:not([data-hp-mode="teal"]) body #maincontent{background:linear-gradient(135deg,#f8f4ff 0%,#e9f2ff 55%,#dff7ee 135%)!important;background-attachment:fixed!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view{background:transparent!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view :is(#hp-cardboard>.hp-cardwrap,.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section,.hp-netq,.hp-score,.hp-us){background:linear-gradient(150deg,#ffffff,#f0e9ff)!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view :is(.cbi-value-title,.hp-compact-label-text,.hp-node-capsule,.cbi-dynlist>.item,.cbi-tabmenu>li>a,#service_status){background:linear-gradient(150deg,#fff8ea,#ece4ff)!important;color:#2b2140!important}
html[data-hp-mode="teal"] body,html[data-hp-mode="teal"] body #maincontent{background:linear-gradient(135deg,#6d4fb8 0%,#3f3566 55%,#1f9d78 135%)!important;background-attachment:fixed!important;color:#ffd452!important}
#maincontent #view .hp-lat-b{color:#ff3b30!important;-webkit-text-fill-color:#ff3b30!important}
html:not([data-hp-mode="teal"]) #maincontent #view .hp-lat-b{color:#c81e2b!important;-webkit-text-fill-color:#c81e2b!important}
#maincontent #view .hp-netq :is(.bad,b.bad),#maincontent #view .hp-netq-card .bad{color:#ff3b30!important;-webkit-text-fill-color:#ff3b30!important}
html:not([data-hp-mode="teal"]) #maincontent #view .hp-netq :is(.bad,b.bad),html:not([data-hp-mode="teal"]) #maincontent #view .hp-netq-card .bad{color:#c81e2b!important;-webkit-text-fill-color:#c81e2b!important}
#maincontent #view .hp-lat{-webkit-text-fill-color:currentColor}
#maincontent #view .cbi-page-actions{position:static!important;inset:auto!important;float:none!important;clear:both!important;z-index:auto!important;margin:14px 0 8px!important;padding:8px 0!important;background:transparent!important;box-shadow:none!important;transform:none!important}
#maincontent #view{padding-bottom:28px!important}
#maincontent #view table :is(tr,.tr):nth-child(even),#maincontent #view .cbi-section-table :is(.tr,tr):nth-child(even),#maincontent #view table :is(tr,.tr):nth-child(even)>:is(td,.td,th,.th),#maincontent #view .cbi-section-table :is(.tr,tr):nth-child(even)>:is(td,.td,th,.th),#maincontent #view table :is(tr,.tr):hover,#maincontent #view .cbi-section-table :is(.tr,tr):hover,#maincontent #view table :is(tr,.tr):hover>:is(td,.td,th,.th){background:transparent!important;background-color:transparent!important;box-shadow:none!important}
/* Status two lines are bullet capsules themselves; the outer status box
   carries no frame, latency capsule stands without parentheses. */
#maincontent #view #service_status{border:0!important;background:transparent!important;box-shadow:none!important;padding:2px 0!important;border-radius:0!important;display:flex;flex-direction:column;align-items:flex-start;gap:7px}
#maincontent #view #service_status:hover{transform:none;box-shadow:none!important}
#maincontent #view #service_status .hp-status-line{display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap;width:fit-content;max-width:100%;box-sizing:border-box;padding:7px 16px;border:1.5px solid #ffb347;border-radius:999px;background:var(--hp-wash);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;line-height:1.55;overflow-wrap:anywhere}
#maincontent #view #service_status .hp-status-line::before{content:"●";font-size:.62em;color:#2ebf91;flex:none}
#maincontent #view #service_status .hp-status-line:nth-child(2){border-color:#7ce8a8}
#maincontent #view #service_status .hp-status-line:nth-child(2)::before{color:#ffb347}
html:not([data-hp-mode="teal"]) #maincontent #view #service_status .hp-status-line{background:linear-gradient(150deg,#fff8ea,#ece4ff)!important;color:#2b2140!important}
/* Info icon sits outside the label capsule on every page, never on its edge. */
:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){display:flex!important;align-items:center;gap:8px}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-label-text{flex:0 1 auto!important;width:fit-content;max-width:calc(100% - 42px)}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-info{flex:0 0 26px!important;margin:0!important;position:static!important}
:is(#maincontent #view,.modal) .hp-compact-label-text .hp-compact-info{margin-left:8px!important}
/* Bullet stays at the capsule's left end, info icon outside on the right:
   the label capsule is a left-packed inline-flex, its bullet ::before is
   order:-1 flex:none (never pushed right by auto margins), and any info
   icon still inside is not margin-left:auto. Title row packs left. */
:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){justify-content:flex-start!important}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-label-text{display:inline-flex!important;align-items:center;justify-content:flex-start!important;gap:7px}
:is(#maincontent #view,.modal) .hp-compact-label-text::before{order:-1;flex:0 0 auto;margin:0!important}
:is(#maincontent #view,.modal) .hp-compact-label-text .hp-compact-info{margin-left:0!important;order:99;flex:0 0 26px!important}
:is(#maincontent #view,.modal) .cbi-value-title:not(:has(.hp-compact-label-text))::before{flex:0 0 auto}
/* Every dropdown option is an aligned bullet capsule: same left edge,
   same padding, thin border, full radius; selected/hover keeps the
   orange gradient inside the capsule, never a square block. */
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown{display:flex;flex-direction:column;gap:6px;padding:8px;box-sizing:border-box}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li{display:flex;align-items:center;gap:8px;margin:0!important;padding:7px 16px!important;border:1.5px solid var(--hp-line);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);box-sizing:border-box;line-height:1.45;text-align:left;overflow-wrap:anywhere}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li::before{content:"●";font-size:.62em;flex:0 0 auto;color:var(--hp-rainbow-2)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+2)::before{color:var(--hp-rainbow-3)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+3)::before{color:var(--hp-rainbow-4)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+4)::before{color:var(--hp-rainbow-5)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+5)::before{color:var(--hp-rainbow-6)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n)::before{color:var(--hp-rainbow-1)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:linear-gradient(120deg,#ff9000,#ffb347)!important;border-color:#ffd452;color:#3a2400!important}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li>input{flex:1 1 auto;min-width:0;background:transparent!important;border:0!important;box-shadow:none!important;padding:0!important;color:inherit}

/* Page navigation and in-page tabs: the outer LuCI #tabmenu is not in #view.
   Scope to pages that actually load this HomeProxy theme. Do not move links. */
html.hp-homeproxy-page body :is(#tabmenu,#vt-tabs) {display:block; width:100%!important; max-width:none!important; margin:0 0 6px!important; padding:0!important; text-align:left!important; background:transparent!important; border:0!important; box-shadow:none!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) {display:flex!important; flex-direction:row!important; flex-wrap:wrap!important; justify-content:flex-start!important; align-items:center!important; width:100%!important; max-width:100%!important; gap:6px!important; margin:6px 0!important; padding:0!important; list-style:none!important; background:transparent!important; border:0!important; box-shadow:none!important; text-align:left!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li {display:block!important; float:none!important; flex:0 0 auto!important; width:auto!important; min-width:0!important; max-width:100%!important; height:auto!important; margin:0!important; padding:0!important; background:transparent!important; border:0!important; box-shadow:none!important; line-height:normal!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a) {display:inline-flex!important; flex:0 0 auto!important; align-items:center!important; justify-content:flex-start!important; box-sizing:border-box!important; width:auto!important; max-width:100%!important; height:auto!important; gap:7px!important; margin:0!important; padding:6px 14px!important; border:1px solid var(--hp-rainbow-3)!important; border-radius:999px!important; background:var(--hp-wash)!important; color:var(--hp-ink)!important; font-weight:700!important; line-height:1.45!important; text-decoration:none!important; text-align:left!important; white-space:normal!important; overflow-wrap:anywhere; box-shadow:inset 0 1px 0 #ffffff2e,0 2px 6px #00000020!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+1)>a {border-color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+2)>a {border-color:var(--hp-rainbow-2)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+3)>a {border-color:var(--hp-rainbow-3)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+4)>a {border-color:var(--hp-rainbow-4)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+5)>a {border-color:var(--hp-rainbow-5)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n)>a {border-color:var(--hp-rainbow-6)!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a)::before {content:"●"!important; display:inline-block!important; flex:none!important; margin:0!important; padding:0!important; font-size:.62em!important; color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:is(.cbi-tab,.active,.selected)>a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a:is(.active,.selected,[aria-selected=true],[aria-current=page]) {background:linear-gradient(120deg,#ff9000,#ffb347)!important; color:#3a2400!important; border-color:#ffd452!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:is(.cbi-tab,.active,.selected)>a::before {color:#3a2400!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a):focus-visible {outline:2px solid var(--hp-focus)!important;outline-offset:2px}
/* Vantage page tabs are direct links, not list items. */
html.hp-homeproxy-page body #vt-tabs[hidden]{display:none!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+1){border-color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+2){border-color:var(--hp-rainbow-2)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+3){border-color:var(--hp-rainbow-3)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+4){border-color:var(--hp-rainbow-4)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a[aria-current=page]{background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;border-color:#ffd452!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a[aria-current=page]::before{color:#3a2400!important}
/* Vantage places its help button beside the field as a sibling of the label.
   Give it a real grid column; never move it away from the theme event handlers. */
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) {display:grid!important;grid-template-columns:minmax(0,calc(var(--label-w,180px) - 34px)) 26px minmax(0,1fr)!important;column-gap:8px!important;align-items:start!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-title {grid-row:1!important;grid-column:1!important;min-width:0!important;max-width:100%!important;padding-right:12px!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-field {grid-row:1!important;grid-column:3!important;min-width:0!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help:not([hidden]) {grid-row:1!important;grid-column:2!important;justify-self:start!important;align-self:start!important;display:inline-flex!important;align-items:center!important;justify-content:center!important;width:26px!important;min-width:26px!important;max-width:26px!important;height:26px!important;min-height:26px!important;margin:3px 0 0!important;padding:0!important;border:1px solid var(--hp-rainbow-2)!important;border-radius:50%!important;background:var(--hp-card)!important;box-shadow:none!important;transform:none!important;color:var(--hp-ink)!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help::before{content:none!important;display:none!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help[hidden]{display:none!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help svg{width:16px!important;height:16px!important;flex:none!important}
@media(max-width:720px){
 html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) {grid-template-columns:minmax(0,1fr) 26px!important;row-gap:6px!important}
 html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-field {display:block!important;grid-row:2!important;grid-column:1 / -1!important}
}
/* Save bar stays in document flow, at the right edge; do not cover controls. */
html.hp-homeproxy-page body #maincontent #view .cbi-page-actions {display:flex!important;justify-content:flex-end!important;width:fit-content!important;max-width:100%!important;margin:14px 0 8px auto!important;position:static!important;float:none!important;clear:both!important}
html.hp-homeproxy-page body #maincontent #view .cbi-page-actions > *,html.hp-homeproxy-page body #maincontent #view .cbi-page-actions > form > * {flex:0 1 auto!important}
/* Small screens: keep a wide native node table inside its own horizontal
   scroller, without hiding an open dropdown menu. */
@media(max-width:720px){
 html.hp-homeproxy-page body #maincontent #view .cbi-section-node:has(> table.cbi-section-table:not(.hp-rule-table)):not(:has(.cbi-dropdown[open])) {max-width:100%!important;overflow-x:auto!important;overscroll-behavior-x:contain}
}
/* Rule-table capsules have a consistent compact width within each column,
   not a full-column outline. Only visible controls are sized, not their menus. */
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th) {text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(1)> .hp-node-capsule {width:min(100%,10rem)!important;text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(3) > :is(.cbi-dropdown,select,.hp-node-capsule),html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td):nth-child(3) > .cbi-value-field > :is(.cbi-dropdown,select) {width:min(100%,14rem)!important;min-width:0!important;max-width:100%!important;text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(4) > :is(.cbi-dropdown,select,.hp-node-capsule),html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td):nth-child(4) > .cbi-value-field > :is(.cbi-dropdown,select) {width:min(100%,12rem)!important;min-width:0!important;max-width:100%!important;text-align:left!important}
/* Vantage tables bleed into card padding by default; HomeProxy removes that
   card padding, so cancel the negative margin rather than clipping labels. */
html.hp-homeproxy-page body #maincontent #view :is(.cbi-section > .table,.cbi-section > div > .table,.cbi-tblsection > .table,.cbi-value > .table) {width:100%!important;max-width:100%!important;margin-left:0!important;margin-right:0!important;box-sizing:border-box}
html.hp-homeproxy-page body #maincontent #view .cbi-section-table :is(.tr,tr)>:is(.td,td,.th,th):first-child {padding-left:8px!important}
/* A compact left-aligned popup; retain LuCI's selected/checkbox behaviour. */
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown {align-items:flex-start!important;justify-content:flex-start!important;text-align:left!important}
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li {align-self:flex-start!important;justify-content:flex-start!important;width:fit-content!important;max-width:100%!important;min-width:0!important;text-align:left!important;white-space:normal!important}
/* Preserve real radio and multiple-selection checkboxes. */
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li>form{flex:none!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(td,.td) .cbi-dropdown:not([open]) ul:not(.dropdown)>li[display] {white-space:normal!important;overflow:visible!important;text-overflow:clip!important;overflow-wrap:anywhere!important;height:auto!important;max-height:none!important}
/* High-specificity light-mode rule used to paint over the selected tab. */
html.hp-homeproxy-page:not([data-hp-mode="teal"]) body #maincontent #view .cbi-tabmenu > li:is(.cbi-tab,.active,.selected) > a,
html.hp-homeproxy-page[data-hp-mode="teal"] body #maincontent #view .cbi-tabmenu > li:is(.cbi-tab,.active,.selected) > a {background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;-webkit-text-fill-color:#3a2400!important;border-color:#c26f00!important;box-shadow:0 2px 8px #c26f0055!important}
/* HP_VANTAGE_TAB_AND_NODE_SHADOW_V4: light-mode overrides must not paint active tabs back to pale. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-tabmenu > li.cbi-tab > a,
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-tabmenu > li.active > a {background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;-webkit-text-fill-color:#3a2400!important;border-color:#c26f00!important;box-shadow:0 2px 6px #c26f0033!important}
/* Clipped row shadows coalesce into rectangular bands in the scrollable node picker. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list {background:transparent!important;box-shadow:none!important}
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list .hp-us-node,
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list .hp-us-node:hover {box-shadow:none!important;transition-property:background,border-color,color!important;transform:none!important}
/* HP_STATUS_RECT_AND_ACTION_FRAME: keep the pills, not their square parent layers. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view #service_status {background:transparent!important;background-image:none!important;border:0!important;box-shadow:none!important;backdrop-filter:none!important;-webkit-backdrop-filter:none!important}
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-page-actions {background:transparent!important;background-image:none!important;border:0!important;box-shadow:none!important;backdrop-filter:none!important;-webkit-backdrop-filter:none!important}
/* Sections containing several controls are layout containers, not giant capsules.
   Individual draggable cards retain their own outlines and their saved geometry. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section) {border:0!important; background:transparent!important; box-shadow:none!important; border-radius:0!important; padding-inline:0!important; transform:none!important}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):hover {box-shadow:none!important; transform:none!important}
#maincontent #view h1{display:inline-block;width:fit-content;max-width:100%;box-sizing:border-box;margin:6px 0;padding:6px 18px;border:1.5px solid #ffb347;border-radius:999px;background:var(--hp-wash);box-shadow:0 6px 18px #00000030,inset 0 1px 0 #ffffff2e}
#maincontent #view :is(.cbi-map-descr,.cbi-section-descr,.cbi-tab-descr){display:block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-2);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view .cbi-value-description:not(:empty),#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{border:1.5px solid var(--hp-rainbow-5);border-radius:22px;background:var(--hp-wash);box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view :is(.cbi-section,.cbi-map,.cbi-map-tabbed)>p,#maincontent #view summary{display:inline-block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-6);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere}
#maincontent #view .hp-node-capsule{font-variant-numeric:tabular-nums}
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note,.hp-netq-detail){display:block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-4);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
html:not([data-hp-mode="teal"]) #maincontent #view :is(h1,.cbi-map-descr,.cbi-section-descr,.cbi-tab-descr,.cbi-value-description:not(:empty)){background:linear-gradient(150deg,#fff8ea,#ece4ff)!important}
/* Speed-test explanation lines are capsules too: the de-frame rule above
   strips them with !important, so re-assert the capsule with !important. */
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note,.hp-netq-detail){display:block!important;box-sizing:border-box;width:fit-content!important;max-width:100%!important;margin:6px 0!important;padding:7px 16px!important;border:1.5px solid var(--hp-rainbow-4)!important;border-radius:22px!important;background:var(--hp-wash)!important;color:var(--hp-muted)!important;line-height:1.55!important;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e!important}
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-4)}
#maincontent #view .hp-netq details>summary{display:inline-block!important;width:fit-content!important;max-width:100%!important;padding:7px 16px!important;border:1.5px solid var(--hp-rainbow-6)!important;border-radius:999px!important;background:var(--hp-wash)!important;color:var(--hp-muted)!important}
#maincontent #view .hp-main-mode{display:inline-flex;align-items:center;gap:7px;margin:6px 0 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-1);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);font-weight:700;cursor:pointer;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view .hp-main-mode::before{content:"●";font-size:.62em;color:var(--hp-rainbow-1)}
#maincontent #view .hp-main-mode .hp-mm-on{background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;border-radius:999px;padding:1px 10px}
/* HP_SIDEBAR_CLEAN_V2: 侧边栏不显示节点页表单标签的下拉选项（节点/订阅(...) 列表）；仅隐藏 .vt-form-parent 内的子菜单与展开箭头，保留 Vantage 页面子菜单 */
html.hp-homeproxy-page .vt-form-parent .vt-nav-tabs,html.hp-homeproxy-page .vt-form-parent .vt-nav-expand{display:none!important}
`;
const HP_I18N = {
	'The modern ImmortalWrt proxy platform for ARM64/AMD64. Powered by Hiddify-Core': 'ImmortalWrt 代理平台，Powered by Hiddify-Core',
	'为 ARM64/AMD64 设计的现代 ImmortalWrt 代理平台。 Powered by Hiddify-Core': 'ImmortalWrt 代理平台，Powered by Hiddify-Core',
	'HomeProxy': 'HomeProxy 代理', 'Edit nodes': '节点设置', 'Nodes': '节点', 'Node': '节点',
	'Client settings': '客户端设置', 'Node settings': '节点设置', 'Server settings': '服务器设置', 'Service status': '服务状态',
	'Routing Settings': '路由设置', 'DNS Settings': 'DNS 设置', 'Routing Rules': '分流规则', 'Dashboard': '仪表盘',
	'Access Control': '访问控制', 'Tailscale': 'Tailscale 组网', 'Subscriptions': '订阅', 'Interface Control': '接口控制',
	'LAN IP Policy': '局域网 IP 策略', 'WAN IP Policy': '广域网 IP 策略', 'Proxy Domain List': '代理域名列表', 'Direct Domain List': '直连域名列表',
	'Main node': '主节点', 'Disable': '关闭', 'URLTest': '自动测速', 'Test interval': '测速间隔', 'Test tolerance': '测速容差',
	'DNS server': 'DNS 服务器', 'China DNS server': '国内 DNS 服务器', 'DNS server (fallback)': 'DNS 服务器（备用）',
	'China DNS server (fallback)': '国内 DNS 服务器（备用）', 'DNS fallback strategy': 'DNS 备用策略', 'DNS fallback timeout': 'DNS 备用超时',
	'Routing mode': '路由模式', 'Bypass mainland China': '绕过中国大陆', 'Global': '全局', 'Routing ports': '路由端口',
	'All ports': '所有端口', 'Proxy mode': '代理模式', 'TCP/IP stack': 'TCP/IP 协议栈', 'Bypass China traffic': '绕过中国流量',
	'Reject QUIC to non-China': '拒绝非中国 QUIC', 'IPv6 support': 'IPv6 支持', 'Routing rule': '分流规则', 'Add a routing rule': '添加分流规则',
	'Enable': '启用', 'Service': '服务', 'Service name': '服务名称', 'Custom': '自定义', 'Custom rule type': '自定义规则类型',
	'Domain list': '域名列表', 'Custom domains': '自定义域名', 'Direct': '直连', 'Reject': '拒绝', 'Same as main node': '同主节点',
	'Separate URLTest': '独立自动测速', 'Interrupt existing connections': '中断现有连接', 'Listen port': '监听端口', 'API secret': 'API 密钥',
	'Open dashboard': '打开仪表盘', 'Listen interfaces': '监听接口', 'Bind interface': '绑定接口', 'Proxy filter mode': '代理过滤模式',
	'Proxy listed only': '仅代理列表内', 'Proxy all except listed': '代理除列表外全部', 'Direct IPv4 IP-s': '直连 IPv4 地址', 'Direct IPv6 IP-s': '直连 IPv6 地址',
	'Proxy IPv4 IP-s': '代理 IPv4 地址', 'Proxy IPv6 IP-s': '代理 IPv6 地址', 'Direct MAC-s': '直连 MAC 地址', 'Proxy MAC-s': '代理 MAC 地址',
	'Gaming mode IPv4 IP-s': '游戏模式 IPv4 地址', 'Gaming mode IPv6 IP-s': '游戏模式 IPv6 地址', 'Gaming mode MAC-s': '游戏模式 MAC 地址',
	'Global proxy IPv4 IP-s': '全局代理 IPv4 地址', 'Global proxy IPv6 IP-s': '全局代理 IPv6 地址', 'Global proxy MAC-s': '全局代理 MAC 地址',
	'Enable Tailscale': '启用 Tailscale', 'Authentication key': '认证密钥', 'Login status': '登录状态', 'Control server': '控制服务器',
	'Hostname': '主机名', 'Accept routes': '接受路由', 'Exit node': '出口节点', 'Advertised routes': '通告路由', 'Advertise as exit node': '通告为出口节点',
	'Allow LAN access with exit node': '出口节点时允许访问局域网',
	'Apply': '应用', 'Applied': '已应用', 'Label': '名称', 'Type': '类型', 'Address': '地址', 'Port': '端口', 'Username': '用户名', 'Password': '密码',
	'Add a node': '添加节点', 'Import share links': '导入分享链接', 'Import': '导入', 'Cancel': '取消', 'Save': '保存', 'Save & Apply': '保存并应用',
	'Reset': '重置', 'Add': '添加', 'Delete': '删除', 'Edit': '编辑', 'Dismiss': '关闭', 'Close': '关闭',
	'Daily GeoIP refresh time. Subscription updates are configured independently for each URL below.': '每日 GeoIP 刷新时间。订阅更新在下方按每个订阅地址分别设置。', 'Auto update': '自动更新', 'Geodata update time': '地理数据更新时间', 'Update via proxy': '通过代理更新', 'Subscription URL-s': '订阅地址',
	'Filter nodes': '过滤节点', 'Blacklist mode': '黑名单模式', 'Whitelist mode': '白名单模式', 'Filter keywords': '过滤关键词',
	'User-Agent': '用户代理(UA)', 'Allow insecure': '允许不安全连接', 'Default packet encoding': '默认包编码',
	'Save subscriptions settings': '保存订阅设置', 'Save current settings': '保存当前设置', 'Update nodes from subscriptions': '从订阅更新节点',
	'Remove all nodes from subscriptions': '移除所有订阅节点', 'No subscription available': '没有可用订阅', 'No subscription node': '没有订阅节点',
	'Transport': '传输方式', 'TLS': 'TLS 加密', 'TLS SNI': 'TLS SNI', 'TLS ALPN': 'TLS ALPN', 'Multiplex': '多路复用', 'Path': '路径', 'Host': '主机',
	'None': '无', 'none': '无', 'default': '默认', 'Default': '默认', 'auto': '自动', 'Collecting data...': '正在收集数据……',
	'RUNNING': '运行中', 'NOT RUNNING': '未运行', 'Current node': '当前节点',
	'YouTube': '油管视频', 'GitHub': '代码托管', 'Telegram': '电报', 'Twitter/X': '推特/X', 'TikTok': '抖音国际版',
	'Cloudflare': '奈飞与CF网络', 'Google': '谷歌', 'Selector': '选择组', 'URLTest': '自动测速', 'Fallback': '故障转移',
	'LoadBalance': '负载均衡', 'Load Balance': '负载均衡', 'Relay': '中继', 'Custom rule': '自定义规则',
	'Unsaved Changes': '未保存的更改', 'Changes': '更改', 'Configuration': '配置'
};

const HP_SKIP_TAGS = { SCRIPT: 1, STYLE: 1, TEXTAREA: 1, INPUT: 1, CODE: 1, PRE: 1 };

function hpTranslate(root) {
	if (!root || !document.createTreeWalker) return;
	const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
	const nodes = [];
	while (walker.nextNode()) nodes.push(walker.currentNode);

	nodes.forEach((n) => {
		const p = n.parentNode;
		if (!p || HP_SKIP_TAGS[p.nodeName] || (p.closest && p.closest('.hp-rule-custom-name,.hp-rule-table li[data-value=\"custom\"]'))) return;
		const raw = n.nodeValue;
		if (!raw) return;
		const t = raw.trim();
		if (!t || !Object.prototype.hasOwnProperty.call(HP_I18N, t)) return;
		n.nodeValue = raw.replace(t, HP_I18N[t]);
	});

	root.querySelectorAll('input[type=button], input[type=submit]').forEach((b) => {
		const v = (b.value || '').trim();
		if (Object.prototype.hasOwnProperty.call(HP_I18N, v)) b.value = HP_I18N[v];
	});
}

const HP_MODE_KEY='hp-theme-mode';
function hpSetMode(mode){document.documentElement.dataset.hpMode=mode;try{localStorage.setItem(HP_MODE_KEY,mode)}catch(e){} const b=document.getElementById('hp-mode-toggle');if(b){b.setAttribute('aria-checked',String(mode==='teal'));const tip=mode==='teal'?'当前深色，点击切换浅色':'当前浅色，点击切换深色';b.title=tip;b.setAttribute('aria-label',tip);const lb=b.querySelector('.lb');if(lb&&!lb.querySelector('.hp-mode-light'))lb.innerHTML='<span class="hp-mode-light">浅色</span><span class="hp-mode-sep">/</span><span class="hp-mode-dark">深色</span>'}}
function hpBuildToggle(){if(!document.body)return;let b=document.getElementById('hp-mode-toggle');if(!b){b=document.createElement('button');b.type='button';b.id='hp-mode-toggle';b.setAttribute('role','switch');b.innerHTML='<span class="lb"></span><span class="sw" aria-hidden="true"><span class="knob"></span></span>';b.addEventListener('click',()=>hpSetMode(document.documentElement.dataset.hpMode==='teal'?'blue':'teal'));}
 const host=document.querySelector('#status_bar')||document.querySelector('#view .cbi-map')||document.querySelector('#view');if(host&&!b.isConnected)host.prepend(b);hpSetMode(document.documentElement.dataset.hpMode||'teal');}
function hpMarkInfo(root){
	if(!root||!root.querySelectorAll)return;
	const roots=[root];
	document.querySelectorAll('.modal,#modal_overlay').forEach((m)=>{if(m!==root&&!(root.contains&&root.contains(m)))roots.push(m)});
	roots.forEach((r)=>{
		if(!r.querySelectorAll)return;
		r.querySelectorAll('.cbi-value-title').forEach((label)=>{
			let icon=null;
			label.querySelectorAll('button,span,i,a,div,svg').forEach((n)=>{
				const text=(n.textContent||'').trim();
				const cls=(n.className&&n.className.baseVal!==undefined)?n.className.baseVal:(n.className||'');
				const hint=cls+' '+((n.getAttribute&&n.getAttribute('title'))||'')+' '+((n.getAttribute&&n.getAttribute('aria-label'))||'');
				if(/^(?:\u24d8|\u2139\ufe0f?|i)$/.test(text)||/info|help|tooltip/i.test(hint)||(n.tagName==='svg'&&!text))icon=n;
			});
			if(!icon)return;
			icon.classList.add('hp-compact-info');
			let unit=icon;
			while(unit.parentNode&&unit.parentNode!==label)unit=unit.parentNode;
			if(unit!==icon&&unit.parentNode===label)unit.classList.add('hp-compact-info-wrap');
			const existing=label.querySelector(':scope > .hp-compact-label-text');
			if(existing){
				/* Icon nested inside the capsule: unit climbs to the capsule
				   itself, so move the icon (not the capsule) out to the right. */
				if(existing.contains(icon)&&icon!==existing&&(icon.parentNode!==label||icon!==existing.nextSibling))label.insertBefore(icon,existing.nextSibling);
				else if(unit!==existing&&existing.contains(unit)&&(unit.parentNode!==label||unit!==existing.nextSibling))label.insertBefore(unit,existing.nextSibling);
				else if(unit.parentNode===label&&unit!==existing&&unit!==existing.nextSibling)label.insertBefore(unit,existing.nextSibling);
				return;
			}
			const nodes=Array.from(label.childNodes).filter((t)=>t!==unit&&!(t.nodeType===1&&t.contains&&t.contains(icon))&&((t.nodeType===3&&t.nodeValue.trim())||(t.nodeType===1&&!t.classList.contains('hp-compact-info')&&!/^(?:INPUT|SELECT|TEXTAREA|BUTTON)$/.test(t.tagName))));
			if(nodes.length){const span=document.createElement('span');span.className='hp-compact-label-text';label.insertBefore(span,nodes[0]);nodes.forEach((t)=>span.appendChild(t));if(unit.parentNode===label)label.insertBefore(unit,span.nextSibling);}
		});
		r.querySelectorAll('.cbi-value :is(button,span,i,a)').forEach((n)=>{
			if(n.children.length||n.closest('.cbi-value-title'))return;
			const text=(n.textContent||'').trim();
			if(!/^(?:\u24d8|\u2139\ufe0f?|i)$/.test(text))return;
			if(!(n.tagName==='BUTTON'||n.getAttribute('role')==='button'||n.classList.contains('hp35-info')||/info|help|tooltip/i.test(n.className||'')))return;
			n.classList.add('hp-compact-info');
		});
	});
}
function hpMarkNodeCapsules(root){
	if(!root||!root.querySelectorAll)return;
	root.querySelectorAll('.cbi-section-table').forEach((table)=>{
		const head=table.querySelector('thead tr')||table.querySelector(':scope > .tr');
		if(!head)return;
		const heads=Array.from(head.children).map((c)=>(c.textContent||'').trim());
		let nameCol=heads.findIndex((t)=>t==='名称'||t==='节点名称'||t==='Name');
		let labelCol=heads.findIndex((t)=>t==='卷标'||t==='标签'||t==='Label');
		const serviceCol=heads.findIndex((t)=>t==='服务'||t==='Service');
		if((nameCol<0||labelCol<0)&&table.querySelector('.hp-node-checkbox-cell')){
			if(nameCol<0)nameCol=1;if(labelCol<0)labelCol=3;
		}
		if(serviceCol>=0)table.classList.add('hp-rule-table');
		const HP_SVC_CN={YouTube:'油管视频',GitHub:'代码托管',Telegram:'电报','Twitter/X':'推特/X',TikTok:'抖音国际版',Cloudflare:'奈飞与CF网络',Google:'谷歌',Custom:'自定义规则'};
		const cnService=(cell,rowName)=>{if(!cell)return;const rn=(HP_SVC_CN[rowName]||rowName||'').replace(/规则集$/,'');const seen=new Set();const hid=cell.querySelector('input[type=hidden]');const hv=hid?hid.value:null;cell.querySelectorAll('li,option').forEach((li)=>{const t=(li.textContent||'').trim();const val=li.getAttribute&&(li.getAttribute('data-value')||li.getAttribute('value'));const sel=(li.hasAttribute&&li.hasAttribute('selected'))||li.selected||(li.classList&&li.classList.contains('selected'))||(hv!=null&&val===hv);if((t==='Custom'||t==='自定义规则')&&rn&&sel)li.textContent=rn;else if(HP_SVC_CN[t]&&t!=='Custom')li.textContent=HP_SVC_CN[t];else if(/规则集$/.test(t))li.textContent=t.replace(/规则集$/,'');const key=(t==='Custom'||t==='自定义规则')?'自定义规则':(val||(li.textContent||'').trim());if(key){if(seen.has(key)&&!sel){li.style.display='none';li.setAttribute('aria-hidden','true')}else seen.add(key)}});const walker=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT,null);const texts=[];while(walker.nextNode())texts.push(walker.currentNode);texts.forEach((n)=>{if(n.parentNode&&n.parentNode.closest&&n.parentNode.closest('li,option'))return;const t=(n.nodeValue||'').trim();if((t==='Custom'||t==='自定义规则')&&rn)n.nodeValue=n.nodeValue.replace(t,rn);else if(HP_SVC_CN[t]&&t!=='Custom')n.nodeValue=n.nodeValue.replace(t,HP_SVC_CN[t]);else if(/规则集$/.test(t))n.nodeValue=n.nodeValue.replace(/规则集(\s*)$/,'$1')});};
		const wrap=(cell,kind,n)=>{
			if(!cell||cell.querySelector(':scope > .hp-node-capsule'))return;
			if(cell.querySelector('input,select,textarea,button,a,.cbi-dropdown,.hp-lat,.hp-node-capsule'))return;
			if(!(cell.textContent||'').trim())return;
			if(kind==='name'&&serviceCol>=0){const w=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT,null);let tn;while(tn=w.nextNode())tn.nodeValue=tn.nodeValue.replace(/规则集(\s*)$/,'$1');}
			const span=document.createElement('span');
			span.className='hp-node-capsule hp-node-'+kind+'-capsule hp-cap-'+(n%6+1);
			while(cell.firstChild)span.appendChild(cell.firstChild);
			cell.appendChild(span);
		};
		Array.from(head.children).forEach((cell,c)=>wrap(cell,c===nameCol?'name':c===labelCol?'label':'head',c));
		table.querySelectorAll('tbody tr, tr[data-section-id], :scope > .tr').forEach((row,i)=>{
			if(row===head||!row.children.length)return;
			Array.from(row.children).forEach((cell,c)=>{
				if(c===serviceCol)return;
				wrap(cell,c===nameCol?'name':c===labelCol?'label':'cell',i+c);
			});
			if(serviceCol>=0) {
                const nameCell=nameCol>=0?row.children[nameCol]:null, service=row.children[serviceCol];
                const sid=row.getAttribute('data-section-id')||row.getAttribute('data-sid');
                let sec=null;
                try { if(sid && typeof uci!=='undefined' && uci && typeof uci.get==='function') sec=uci.get('homeproxy',sid); } catch(e) {}
                const hidden=service&&service.querySelector('input[type=hidden]');
                const select=service&&service.querySelector('select');
                const source=hidden ? hidden.value : select ? select.value : sec&&sec.source;
                const custom=sec&&sec['.type']==='app_rule'&&source==='custom' ? String(sec.custom_service_name||'').trim() : '';
                const nameEl=nameCell&&(nameCell.querySelector(':scope > .hp-node-capsule')||nameCell);
                if(nameEl && !nameEl.querySelector('a,button,input,select,textarea,.cbi-dropdown') && sec && sec['.type']==='app_rule') {
                  if(!nameEl.hasAttribute('data-hp-rule-original')) nameEl.setAttribute('data-hp-rule-original',(nameEl.textContent||'').trim());
                  const desired=custom||nameEl.getAttribute('data-hp-rule-original');
                  nameEl.classList.toggle('hp-rule-custom-name',!!custom);
                  if(desired && nameEl.textContent!==desired) nameEl.textContent=desired;
                }
                const rowName=nameCell?(nameCell.textContent||'').trim():'';
                cnService(service,custom||rowName);
                if(service && sec && sec['.type']==='app_rule') {
                  service.querySelectorAll('li[data-value="custom"], option[value="custom"]').forEach(el=>{
                    const desired=custom||'自定义规则';
                    if(el.textContent!==desired) el.textContent=desired;
                  });
                }
              }
		});
	});
}

function hpMarkLatency(root){
	if(!root||!root.querySelectorAll||!document.createTreeWalker)return;
	const walker=document.createTreeWalker(root,NodeFilter.SHOW_TEXT,null);
	const nodes=[];
	while(walker.nextNode())nodes.push(walker.currentNode);
	nodes.forEach((n)=>{
		const p=n.parentNode;
		if(!p||HP_SKIP_TAGS[p.nodeName])return;
		if(p.closest&&p.closest('.hp-lat,.hp-netq-card,.hp-netq-detail,script,style,textarea,input,code,pre'))return;
		const raw=n.nodeValue||'';
		if(!/\d+(?:\.\d+)?\s*ms\b/.test(raw))return;
		const frag=document.createDocumentFragment();
		let last=0,m;
		const re=/(\d+(?:\.\d+)?)\s*ms\b/g;
		while((m=re.exec(raw))){
			if(m.index>last)frag.appendChild(document.createTextNode(raw.slice(last,m.index)));
			const v=parseFloat(m[1]);
			const span=document.createElement('span');
			span.className='hp-lat '+(v<=120?'hp-lat-g':v<=400?'hp-lat-w':'hp-lat-b');
			span.textContent=m[1]+'ms';
			frag.appendChild(span);
			last=m.index+m[0].length;
		}
		if(last<raw.length)frag.appendChild(document.createTextNode(raw.slice(last)));
		p.replaceChild(frag,n);
	});
}
function hpMarkStatus(root){
	const st=(root&&root.querySelector&&root.querySelector('#service_status'))||document.getElementById('service_status');
	if(!st)return;
	/* Latency capsule stands alone: drop the parentheses around it. */
	st.querySelectorAll('.hp-lat').forEach((lat)=>{
		const strip=(dir)=>{
			let n=lat;
			while(n&&n!==st){
				let sib=dir<0?n.previousSibling:n.nextSibling;
				while(sib){
					if(sib.nodeType===3){
						const before=sib.nodeValue;
						sib.nodeValue=dir<0?before.replace(/[(（]\s*$/,''):before.replace(/^\s*[)）]/,'');
						if(sib.nodeValue!==before)return;
						if(before.trim())return;
					}else if(sib.nodeType===1){
						const t=(sib.textContent||'').trim();
						if(t===(dir<0?'(':' )').trim()||t===(dir<0?'（':'）')){sib.remove();return;}
						if(t)return;
					}
					sib=dir<0?sib.previousSibling:sib.nextSibling;
				}
				n=n.parentNode;
			}
		};
		strip(-1);strip(1);
	});
	if(st.querySelector(':scope > .hp-status-line'))return;
	const groups=[];let cur=[];
	Array.from(st.childNodes).forEach((n)=>{
		if(n.nodeName==='BR'){groups.push(cur);cur=[];n.remove();return;}
		if(n.nodeType===1&&/^(DIV|P)$/.test(n.nodeName)){if(cur.length){groups.push(cur);cur=[];}groups.push([n]);return;}
		cur.push(n);
	});
	if(cur.length)groups.push(cur);
	groups.forEach((g)=>{
		if(!g.some((n)=>(n.textContent||'').trim()))return;
		if(g.length===1&&g[0].nodeType===1&&/^(DIV|P)$/.test(g[0].nodeName)){g[0].classList.add('hp-status-line');return;}
		const span=document.createElement('span');
		span.className='hp-status-line';
		st.insertBefore(span,g[0]);
		g.forEach((n)=>span.appendChild(n));
	});
}
function hpLogText(clearBtn){
	let scope=clearBtn;
	for(let i=0;i<8&&scope;i++){
		const fields=scope.querySelectorAll?Array.from(scope.querySelectorAll('textarea,pre,code')):[];
		const field=fields.filter((n)=>{
			if(n===clearBtn||!(clearBtn.compareDocumentPosition(n)&4))return false;
			const between=Array.from(scope.querySelectorAll('button,input[type=button],input[type=submit]')).some((b)=>b!==clearBtn&&/^(清空日志|Clean log|Clear log)$/i.test(String(b.value||b.textContent||'').trim())&&(clearBtn.compareDocumentPosition(b)&4)&&(b.compareDocumentPosition(n)&4));
			return !between;
		}).sort((a,b)=>String(b.value||b.textContent||'').length-String(a.value||a.textContent||'').length)[0];
		if(field)return String(field.value!=null?field.value:field.textContent||'');
		scope=scope.parentElement;
	}
	return '';
}
function hpLogButtons(root){
	root.querySelectorAll('button,input[type=button],input[type=submit]').forEach((clearBtn)=>{
		const label=String(clearBtn.value||clearBtn.textContent||'').trim();
		if(!/^(清空日志|Clean log|Clear log)$/i.test(label)||clearBtn.dataset.hpLogTools)return;
		clearBtn.dataset.hpLogTools='1';
		const headings=Array.from(root.querySelectorAll('h2,h3,h4,legend')).filter((h)=>h.compareDocumentPosition(clearBtn)&4);
		const title=(headings[headings.length-1]?.textContent||'HomeProxy 日志').trim();
		const make=(text,action)=>{
			const b=document.createElement('button');
			b.type='button';b.className='cbi-button hp-log-tool';b.textContent=text;
			b.addEventListener('click',async()=>{
				const textValue=hpLogText(clearBtn);
				if(action==='download'){
					const a=document.createElement('a');
					a.href=URL.createObjectURL(new Blob([textValue],{type:'text/plain;charset=utf-8'}));
					a.download=title.replace(/[\\/:*?"<>|]+/g,'-')+'.log';
					document.body.appendChild(a);a.click();a.remove();
					setTimeout(()=>URL.revokeObjectURL(a.href),1000);
				}else{
					try{await navigator.clipboard.writeText(textValue);}
					catch(e){
						const t=document.createElement('textarea');
						t.value=textValue;t.style.position='fixed';t.style.opacity='0';
						document.body.appendChild(t);t.select();document.execCommand('copy');t.remove();
					}
					b.textContent='已复制';setTimeout(()=>{b.textContent='复制日志';},1200);
				}
			});
			return b;
		};
		clearBtn.after(make('复制日志','copy'));
		clearBtn.after(make('下载日志','download'));
	});
}
function hpVersionBadge(root){const host=root.id==='view'?root:document.getElementById('view');if(!host)return;let b=host.querySelector('#hp-layer-version');const t='● HomeProxy 界面 '+HP_LAYER_VERSION+' 已生效';if(!b){b=document.createElement('div');b.id='hp-layer-version';b.className='hp-layer-version';host.insertBefore(b,host.firstChild)}if(b.textContent!==t)b.textContent=t}
const hpUciGet=rpc.declare({object:'uci',method:'get',params:['config','section','option'],expect:{value:''}});
const hpUciSet=rpc.declare({object:'uci',method:'set',params:['config','section','values']});
const hpUciCommit=rpc.declare({object:'uci',method:'commit',params:['config']});
function hpMainMode(root){
 const row=root.querySelector('.cbi-value[data-name="main_node"]')||root.querySelector('[id*="cbi-homeproxy-config-main_node"]');
 if(!row||row.querySelector('#hp-main-mode'))return;
 const b=document.createElement('button');b.type='button';b.id='hp-main-mode';b.className='hp-main-mode';
 let manual=false;
 const paint=()=>{b.innerHTML='主节点 <span class="'+(manual?'':'hp-mm-on')+'">自动测速</span>/<span class="'+(manual?'hp-mm-on':'')+'">手动选择</span>';b.title=manual?'当前手动：主组是选择组，在分组面板点选节点不被自动切换；点击改回自动测速':'当前自动：主组自动测速选最快；点击改手动选择';b.setAttribute('aria-label',b.title)};
 paint();
 hpUciGet('homeproxy','config','hp_main_manual').then((v)=>{manual=String(v)==='1';paint()}).catch(()=>{});
 b.addEventListener('click',()=>{manual=!manual;paint();hpUciSet('homeproxy','config',{hp_main_manual:manual?'1':'0'}).then(()=>hpUciCommit('homeproxy')).then(()=>{b.title='已保存，点「保存并应用」后生效';}).catch(()=>{manual=!manual;paint();b.title='保存失败，请重试'})});
 (row.querySelector('.cbi-value-field')||row).appendChild(b);
}
/* HP_CN_NEVER_CORE_UI_V1: bypass_china_ip is fixed on in bypass_mainland_china mode;
   replace the old description and lock the checkbox so the UI does not mislead. */
/* HP_CN_NEVER_CORE_UI_V1: bypass_china_ip is fixed on in bypass_mainland_china mode;
 * lock the checkbox and explain why on both Chinese and English pages.
 * HP_BYPASS_LOCK_CHECK_V1: mark the row data-hp-bypass-lock=locked|missing for self-check. */
function hpBypassText(root){
 if(!root||!root.querySelector)return;
 let row=root.querySelector('.cbi-value[data-name="bypass_china_ip"],#cbi-homeproxy-config-bypass_china_ip')
   ||root.querySelector('[data-name="bypass_china_ip"]');
 let inp=root.querySelector('input[id$="bypass_china_ip"],input[name="cbid.homeproxy.config.bypass_china_ip"]');
 if(!row&&inp&&inp.closest)row=inp.closest('.cbi-value');
 if(!inp&&row)inp=row.querySelector('input[type=checkbox],input[id*="bypass_china_ip"]');
 if(!row&&!inp)return;
 if(row)row.setAttribute('data-hp-bypass-lock',inp?'locked':'missing');
 if(!inp){
  if(window.console&&console.warn)console.warn('[homeproxy-theme] bypass_china_ip row found but checkbox missing; lock not applied');
  return;
 }
 if(inp.type!=='checkbox'&&inp.tagName!=='INPUT')return;
 if(!inp.checked)inp.checked=true;
 if(!inp.disabled)inp.disabled=true;
 if(!row&&inp.closest)row=inp.closest('.cbi-value');
 if(!row)return;
 const zh=/[\u4e00-\u9fff]/.test((row.textContent||'')+(document.documentElement&&document.documentElement.lang||''))||/^zh/i.test(document.documentElement&&document.documentElement.lang||'');
 const t=zh?'绕过中国大陆模式下固定开启：防火墙始终直连国内 IPv4/IPv6，此开关不能再关闭。':'Fixed on in Bypass mainland China mode: the firewall always bypasses mainland IPv4/IPv6 traffic; this switch can no longer be turned off.';
 let desc=row.querySelector('.cbi-value-description');
 if(!desc){desc=document.createElement('div');desc.className='cbi-value-description';(row.querySelector('.cbi-value-field')||row).appendChild(desc);}
 if(desc.textContent!==t)desc.textContent=t;
}
function hpRefresh(root){if(!root||!root.querySelectorAll)return;hpVersionBadge(root);hpTranslate(root);hpBypassText(root);hpMarkInfo(root);hpMarkNodeCapsules(root);hpMarkLatency(root);hpMarkStatus(root);hpLogButtons(root);hpMainMode(root);hpBuildToggle()}
function hpInstall(){
 if(!window.__hpRuleDisplayChange){window.__hpRuleDisplayChange=true;document.addEventListener('cbi-dropdown-change',ev=>{if(ev.target && ev.target.closest && ev.target.closest('.hp-rule-table'))requestAnimationFrame(()=>hpMarkNodeCapsules(document.getElementById('view')));});}
 document.documentElement.classList.add('hp-homeproxy-page');if(!document.getElementById('hp-theme-css')){const s=document.createElement('style');s.id='hp-theme-css';s.textContent=HP_THEME_CSS;document.head.appendChild(s)}let mode='teal';try{const saved=localStorage.getItem(HP_MODE_KEY);if(saved==='blue'||saved==='teal')mode=saved}catch(e){}document.documentElement.dataset.hpMode=mode;
 if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',()=>hpRefresh(document.getElementById('view')||document.body),{once:true});else hpRefresh(document.getElementById('view')||document.body);
 if(window.__hpCleanThemeObserver&&typeof window.__hpCleanThemeObserver.disconnect==='function')window.__hpCleanThemeObserver.disconnect();
 if(!window.__hpCleanThemeObserverV2&&window.MutationObserver){let pending=false,hiddenPending=false;const schedule=()=>{if(document.hidden){hiddenPending=true;return;}if(pending)return;pending=true;const run=()=>{pending=false;if(document.hidden){hiddenPending=true;return;}const v=document.getElementById('view');if(v)hpRefresh(v)};if(window.requestAnimationFrame)requestAnimationFrame(run);else setTimeout(run,0)};window.__hpCleanThemeObserverV2=new MutationObserver(records=>{const v=document.getElementById('view');const relevant=records.some(r=>{const t=r.target;if(v&&(t===v||v.contains(t)))return true;if(t.nodeType===1&&t.closest&&t.closest('.modal,#modal_overlay'))return true;return Array.from(r.addedNodes).concat(Array.from(r.removedNodes)).some(n=>n.nodeType===1&&((v&&(n===v||n.contains(v)))||(n.matches&&n.matches('.modal,#modal_overlay'))||(n.querySelector&&n.querySelector('.modal,#modal_overlay'))))});if(relevant)schedule()});window.__hpCleanThemeObserverV2.observe(document.documentElement,{childList:true,subtree:true});document.addEventListener('visibilitychange',()=>{if(!document.hidden&&hiddenPending){hiddenPending=false;schedule()}})}}
hpInstall();
return baseclass.extend({apply:hpInstall,init:hpInstall,inject:hpInstall,install:hpInstall,render:hpInstall,refresh:hpRefresh,translate:hpTranslate});
__HP_EOF__
hp_put /www/luci-static/custom-layer/homeproxy-urltest-selector.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require uci';
'require dom';
'require fs';

/*
 * HomeProxy 节点选择器（统一界面）
 *  - 自动测速（主节点）：订阅组卡片（每组可设取用数量）+ 节点双栏，沿用 hp_urltest_* 稳定抽样
 *  - 故障转移 / 负载均衡（主节点）以及路由节点弹窗里的三种节点列表：同样的卡片 + 双栏，直接写回原控件
 *  操作：点卡片 = 整组加入/移除；左栏点击 = 加入；右栏点击 = 移除；Shift+点击 = 连选；▲ = 上移
 */

const ST = { config: 'homeproxy', hashFn: null, proxyNodes: {}, root: null, pool: null, timer: null, started: false, health: {}, renders: [] };

/* HP_PICK_SMART_V1：重复节点 / 出口在中国的节点。
 *   重复 = 别名/名称、所属订阅组（项目）连同全部配置都完全相同（hpDupKey）。
 *   lee 纠正（2026-12-14）：9 个域名用在几十个项目里，已用别名名称区分，
 *   不同别名不是重复：一键入选不跳过，卡片不显示「与其它组相同」警告。
 *   hpTunKey 只作每日实测健康记录指纹，不再作重复判定。
 *   中国 = 名字带 (CN) / [CN] / 🇨🇳 / CN 开头，或每日实测记录（/etc/homeproxy/tunnel-health.json）7 天内测出出口在中国。 */
const HP_CN_RE = /\([Cc][Nn]\)|（CN）|\[CN\]|🇨🇳|^[ \t]*CN([ \t_|-]|$)/;
function hpTunKey(s) {
  const k = [];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.' || n === 'label' || n === 'grouphash') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    v = String(v == null ? '' : v);
    if (n === 'masque_link') v = v.replace(/#.*$/, '');
    k.push(n + '=' + v);
  });
  return k.join('&');
}
function hpDupKey(s, label, groupTitle) {
  const k = [ 'label=' + String(label || (s && s.label) || ''), 'group=' + String(groupTitle || ''), 'grouphash=' + String((s && s.grouphash) || '') ];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    /* masque_link 的 #别名也算进去，不截掉 */
    k.push(n + '=' + String(v == null ? '' : v));
  });
  return k.join('&');
}
function hpFp(str) {
  let h = 5381;
  const b = (typeof TextEncoder !== 'undefined') ? new TextEncoder().encode(str) : Array.from(unescape(encodeURIComponent(str))).map((c) => c.charCodeAt(0));
  for (let i = 0; i < b.length; i++) h = (h * 33 + b[i]) % 4294967296;
  return ('0000000' + h.toString(16)).slice(-8);
}
/* 官方 WARP 端点（162.159.192-207.x / 188.114.96-99.x / 2606:4700:… / *.cloudflareclient.com）直连：
 * Cloudflare 按连进来的宽带给出口 IP 标归属地 → 从国内直连出口就显示中国（AI 网站会拒绝）。
 * 经中转（韩国 211.47…、各国 IPv6 …a29f:c602 这类）或带前置 detour 的不算，出口跟中转所在地走。 */
function hpWarpDirect(s, tun) {
  if (!tun || !s) return false;
  let host = '', detour = !!s.detour;
  const link = String(s.masque_link || '');
  if (link) {
    const m = /^[a-z0-9+.-]+:\/\/(\[[^\]]+\]|[^:\/?#]+)/i.exec(link);
    if (m) host = m[1];
    if (/[?&](detour|dialer[-_]proxy)=/i.test(link)) detour = true;
  } else if (s.masque_json) {
    let o = null;
    try { o = JSON.parse(s.masque_json); } catch (e) { }
    if (o) {
      if (/openvpn/.test(String(o.type || ''))) return false;
      if (o.detour) detour = true;
      const dv = (o.masque && o.masque.device) || o.device || {};
      const pe = Array.isArray(o.peers) && o.peers[0] ? o.peers[0] : {};
      host = String(o.server || pe.address || pe.server || dv.endpoint_v4 || dv.endpoint_v6 || '').replace(/:[0-9]+$/, '');
    }
  }
  if (!host) host = String(s.address || s.server || '');
  if (detour) return false;
  host = host.replace(/^\[|\]$/g, '').toLowerCase();
  const v4 = /^(\d+)\.(\d+)\.(\d+)\.\d+$/.exec(host);
  if (v4) {
    const a = +v4[1], b = +v4[2], c = +v4[3];
    return (a === 162 && b === 159 && c >= 192 && c <= 207) || (a === 188 && b === 114 && c >= 96 && c <= 99);
  }
  return /^2606:4700:/.test(host) || /(^|\.)cloudflareclient\.com$/.test(host);
}
function hpCnWhy(n) {
  if (!n || n.key == null) return '';
  if (HP_CN_RE.test(n.label || '') || HP_CN_RE.test(n.rawLabel || '')) return '名字带 CN';
  const h = ST.health ? ST.health[n.id] : null;
  if (h && h.s === 'cn' && (!h.k || h.k === n.fp) && (Date.now() / 1000 - (+h.t || 0)) < 7 * 86400) return '每日实测：出口在中国';
  if (n.warpCn) return '官方 WARP 端点直连：出口 IP 归属地跟着你的宽带显示中国，AI 网站会拒绝（经中转的不算）';
  return '';
}
function hpIsCn(n) { return !!hpCnWhy(n); }
function hpLoadHealth() {
  if (ST.healthLoading) return;
  ST.healthLoading = true;
  try {
    fs.read('/etc/homeproxy/tunnel-health.json').then((t) => {
      let j = null;
      try { j = JSON.parse(t || '{}'); } catch (e) { }
      if (j && typeof j === 'object') {
        ST.health = j;
        ST.healthN = Object.keys(j).length;
        ST.renders = ST.renders.filter((r) => r.root.isConnected);
        ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } });
      }
    }).catch(() => { ST.healthFail = true; ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } }); });
  } catch (e) { ST.healthFail = true; }
}

/* HP_REAL_TYPE：sing-box JSON 订阅里的节点（vless / openvpn / wireguard …）在 HomeProxy 里统一存成 masque 类型
 * （masque_json 原样透传给核心），界面上换成真实协议显示；隧道判断与生成器 hp_node_is_endpoint 一致。 */
const HP_TUN_TYPES = { wireguard: 1, warp: 1, tailscale: 1, 'masque-client': 1, awg: 1, amneziawg: 1, 'openvpn-client': 1, 'openvpn-server': 1 };
function hpInnerType(s) {
  if (!s || s.type !== 'masque') return '';
  if (s.masque_json) {
    try { const o = JSON.parse(s.masque_json); if (o && o.type) return String(o.type); } catch (e) { }
    return '';
  }
  return 'masque-link';
}
function hpRealType(s) {
  const t = String((s && s.type) || '');
  if (t !== 'masque') return t;
  const x = hpInnerType(s);
  if (x === 'openvpn-client' || x === 'openvpn-server') return 'openvpn';
  if (x === 'masque-client' || x === 'masque-link' || !x) return 'masque';
  if (x === 'awg') return 'amneziawg';
  return x;
}
function hpIsTunnel(s) {
  if (!s) return false;
  if (s.type === 'wireguard') return true;
  if (s.type !== 'masque') return false;
  const x = hpInnerType(s);
  /* masque:// 链接 / 旧版字段：大多是 WARP 的 MASQUE，生成时是 warp 端点 */
  return x === 'masque-link' || !!HP_TUN_TYPES[x];
}
function hpFixLabel(label, s) {
  const t = hpRealType(s);
  const str = String(label == null ? '' : label);
  return (t && t !== 'masque' && str.indexOf('[masque] ') === 0) ? '[' + t + '] ' + str.slice(9) : str;
}
/* client.js 生成 proxy_nodes 之后、建表单之前调用：下拉框（主节点 / 分流规则节点）也显示真实协议 */
function fixNodeLabels(proxyNodes, config) {
  try {
    if (!proxyNodes) return;
    uci.sections(config || 'homeproxy', 'node', (s) => {
      const id = s['.name'];
      if (proxyNodes[id] != null) proxyNodes[id] = hpFixLabel(proxyNodes[id], s);
    });
  } catch (e) { console.error('[homeproxy-ui] fixNodeLabels', e); }
}
const LIST_OPT_RE = /^((main_)?(urltest|fallback|balancer)_nodes|hp_ovpn_g[1-3]_bak)$/;  /* HP_OVPN_BAK_PICKER：测速组备用节点也用卡片/双栏选择器 */
const TITLE_RE = /(URLTest|Fallback|Balancer|自动测速|故障转移|负载均衡).*(nodes|节点)/i;
const MAX_ROWS = 300;
const KIND_NAME = { urltest: '自动测速', fallback: '故障转移', balancer: '负载均衡', backup: '备用' };

function toArr(v) {
  return Array.isArray(v) ? v.slice() : ((v != null && v !== '') ? [ v ] : []);
}

function listValue(config, section, option) {
  return toArr(uci.get(config, section, option));
}

function el(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = text;
  return node;
}

/* 节点名拆分：[vless] 协议高亮 + 「优选域名/优选IP」小徽标（只改显示，不改数据） */
function buildLabel(label) {
  const box = el('span', 'hp-us-label');
  let rest = String(label == null ? '' : label);
  const m1 = rest.match(/^\[([^\]]{1,16})\]\s*/);
  if (m1) {
    box.appendChild(el('span', 'hp-us-proto', m1[1]));
    rest = rest.slice(m1[0].length);
  }
  const m2 = rest.match(/^(优选域名|优选IP|优选ip|优选)\s+/);
  if (m2) {
    box.appendChild(el('span', 'hp-us-badge', m2[1]));
    rest = rest.slice(m2[0].length);
  }
  box.appendChild(document.createTextNode(rest));
  return box;
}

function injectCss() {
  if (document.getElementById('hp-us-css')) return;
  const style = el('style');
  style.id = 'hp-us-css';
  style.textContent = `
.hp-us{margin:6px 0 12px;padding:0;color:inherit;width:100%;max-width:100%;box-sizing:border-box}
.hp-us *{box-sizing:border-box}
.hp-us details{border:0 !important;background:transparent !important;box-shadow:none !important}
.hp-us summary{cursor:pointer;font-weight:800;padding:8px 0;list-style:none}
.hp-us summary::-webkit-details-marker{display:none}
.hp-us summary:before{content:'▸';display:inline-block;margin-right:8px;transition:transform .15s}
.hp-us details[open] summary:before{transform:rotate(90deg)}
.hp-us-help{opacity:.8;font-size:.92em;margin:2px 0 10px;line-height:1.5}
.hp-us-groups{display:grid !important;grid-template-columns:repeat(auto-fill,minmax(min(230px,100%),1fr));gap:8px;margin:8px 0 12px;align-items:stretch !important}
.hp-us-group{display:flex !important;flex-direction:column;gap:4px;padding:8px 10px;border:1px solid var(--border-color,#8886);border-radius:10px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none;height:100% !important;min-height:0 !important;align-self:stretch !important;box-sizing:border-box}
.hp-us-group:hover{border-color:var(--primary-color,#16a085)}
.hp-us-group.on{border:2px solid var(--primary-color,#16a085);background:color-mix(in srgb,var(--primary-color,#16a085) 12%,var(--background-color,#fff))}
.hp-us-group-name{display:block;font-weight:700;font-size:15px !important;white-space:normal;word-break:normal;overflow-wrap:anywhere;line-height:1.3}
.hp-us-group-sub{display:block;opacity:.85;font-size:13px !important;line-height:1.35}
.hp-us-take{display:flex !important;align-items:center;gap:6px;font-size:.88em}
.hp-us-take input{width:72px !important;min-width:0 !important;max-width:72px !important;margin:0 !important;padding:4px 6px !important;height:auto !important}
.hp-us-toolbar{display:flex !important;flex-wrap:wrap;gap:8px;align-items:center;margin:10px 0}
.hp-us-toolbar input,.hp-us-toolbar select{width:auto !important;max-width:100%;margin:0 !important}
.hp-us-search{flex:1 1 220px;min-width:150px}
.hp-us-filter{flex:0 1 220px;min-width:150px}
.hp-us-btn{margin:0 !important;cursor:pointer}
.hp-us-btn[disabled]{opacity:.5;cursor:default}
.hp-us-columns{display:grid !important;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:14px}
.hp-us-pane{min-width:0;padding:4px 0}
.hp-us-pane h4{margin:0 0 8px;font-size:1em;font-weight:800}
.hp-us-list{display:flex !important;flex-direction:column;gap:5px;max-height:340px;overflow:auto;padding:0;margin:0}
.hp-us-node{display:flex !important;align-items:center;gap:8px;padding:7px 10px;border:1px solid var(--border-color,#8885);border-radius:8px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none}
.hp-us-node:hover{border-color:var(--primary-color,#16a085);background:var(--hover-bg,rgba(128,128,128,.12))}
.hp-us-node.sel{border-color:var(--primary-color,#16a085)}
.hp-us-label{flex:1;min-width:0;overflow-wrap:anywhere}
.hp-us-tag{font-size:.78em;opacity:.7;white-space:nowrap;max-width:40%;overflow:hidden;text-overflow:ellipsis}
.hp-us-pos{font-size:.78em;font-weight:800;opacity:.8}
.hp-us-act{font-weight:800;padding:0 6px;border-radius:5px}
.hp-us-act:hover{background:rgba(128,128,128,.25)}
.hp-us-empty{opacity:.65;padding:10px}
.hp-us-more{opacity:.7;padding:6px 10px;font-size:.88em}
.hp-us-stats{font-weight:800;margin:12px 0 4px;padding:10px 12px;border-radius:8px;background:var(--background-color-high,#8881)}
.hp-us-foot{font-size:.86em;opacity:.72;margin-top:6px}
.hp-us-err{color:#fff;background:#c0392b;padding:8px 12px;border-radius:8px;margin:6px 0;font-size:.92em}
.hp-us-usage{display:flex !important;flex-wrap:wrap;align-items:center;gap:8px 12px;margin:4px 0 10px;padding:9px 14px;border:2px solid #f08c00;border-radius:12px;background:#fff8ec !important;color:#4a2a00 !important;line-height:1.5}
.hp-us-usage-k{font-size:.82em;font-weight:800;padding:2px 10px;border-radius:999px;background:#f08c00;color:#fff !important}
.hp-us-usage-v{font-size:1.12em;font-weight:900;color:#a33f00 !important}
.hp-us-usage-n{font-size:.88em;font-weight:600;color:#6b4a1f !important}
.hp-us-group.cur{outline:3px solid #f08c00;outline-offset:1px}
.hp-us-allcard .hp-us-group-name{color:#a33f00}
.hp-us-group-warn{color:#b35c00;opacity:1 !important;font-weight:700}
.hp-us-cardbtn{align-self:flex-start;margin:auto 0 0 !important;-webkit-text-fill-color:#fff !important;padding:5px 16px !important;font-size:14px !important;font-weight:800 !important;border:2px solid #0b5fa5 !important;border-radius:999px !important;background:#0b5fa5 !important;color:#fff !important;text-shadow:none !important;opacity:1 !important;cursor:pointer;line-height:1.3 !important;height:auto !important;min-height:0 !important}
.hp-us-cardbtn:hover{background:#084a82 !important;border-color:#084a82 !important;color:#fff !important}
.hp-us-cardbtn.off{border-color:#b42318 !important;background:#b42318 !important;color:#fff !important}
.hp-us-cardbtn.off:hover{background:#8f1d13 !important;border-color:#8f1d13 !important}
html body #maincontent #view .hp-us button.hp-us-cardbtn,html body #maincontent #view .hp-us button.hp-us-cardbtn.off{color:#fff !important;-webkit-text-fill-color:#fff !important;text-shadow:none !important;opacity:1 !important}
.hp-us-flag{font-size:.74em;font-weight:800;padding:0 6px;border-radius:6px;border:1px solid;white-space:nowrap}
.hp-us-flag.cn{color:#c92a2a;border-color:#e03131;background:#fff5f5}
.hp-us-flag.dup{color:#b35c00;border-color:#f08c00;background:#fff8ec}
@media(max-width:760px){.hp-us-columns{grid-template-columns:1fr}.hp-us-list{max-height:240px}}
`;
  document.head.appendChild(style);
}

/* 读取订阅组与全部节点 */
function loadData() {
  const config = ST.config;
  const groups = [];
  const byHash = Object.create(null);
  for (const raw of listValue(config, 'subscription', 'subscription_url')) {
    try {
      const url = new URL(raw);
      const base = String(raw).replace(/#.*$/, '');
      let title = url.hostname;
      if (url.hash) {
        try { title = decodeURIComponent(url.hash.slice(1)) || url.hostname; } catch (e) { title = url.hash.slice(1) || url.hostname; }
      }
      const hash = ST.hashFn(base);
      if (byHash[hash]) continue;
      const g = { hash, key: hash, title, ids: [], url: base };
      groups.push(g);
      byHash[hash] = g;
    } catch (e) { }
  }
  const manual = { hash: '', key: '_manual', title: '手动添加', ids: [] };
  const nodes = [];
  const byId = Object.create(null);
  uci.sections(config, 'node', (s) => {
    const id = s['.name'];
    const label = hpFixLabel(ST.proxyNodes[id] || s.label || s.address || id, s);
    const g = (s.grouphash && byHash[s.grouphash]) ? byHash[s.grouphash] : manual;
    const key = hpDupKey(s, label, g.title);
    const tun = hpIsTunnel(s);
    const n = { id, label: String(label), rawLabel: String(s.label || ''), type: hpRealType(s), tun, group: g, key, fp: hpFp(hpTunKey(s)), dup: false, warpCn: hpWarpDirect(s, tun) };
    nodes.push(n);
    byId[id] = n;
    g.ids.push(id);
  });
  /* 名称/项目/配置全都相同的节点才算重复：第一个正常，后面的标「重复」；不同别名不标 */
  const firstKey = Object.create(null);
  nodes.forEach((n) => { if (firstKey[n.key]) { n.dup = true; n.dupOf = firstKey[n.key]; } else firstKey[n.key] = n.id; });
  /* 卡片名：订阅链接没写备注时标题只是域名（9 组域名用在几十个项目里分不清），
     用组内节点名最常见的前缀当名字，域名退到后面小字 */
  groups.forEach((g) => {
    if (!g.ids.length) return;
    const cnt = {};
    g.ids.forEach((id) => {
      const l = String((byId[id] || {}).label || '').replace(/^\[[^\]]+\]\s*/, '');
      const m = /^([^\s_\-·|]+)/.exec(l);
      if (m && m[1].length >= 2 && !/^\d+$/.test(m[1])) cnt[m[1]] = (cnt[m[1]] || 0) + 1;
    });
    let best = '', bn = 0;
    Object.keys(cnt).forEach((k) => { if (cnt[k] > bn) { bn = cnt[k]; best = k; } });
    if (best && bn >= Math.max(2, g.ids.length / 3) && g.title.indexOf(best) < 0)
      g.title = best + ' · ' + g.title;
  });
  /* 同名订阅（例如同一个转换站的 H2 / H3 两个链接）：卡片名后面补上区别 */
  const byTitle = Object.create(null);
  groups.forEach((g) => { (byTitle[g.title] = byTitle[g.title] || []).push(g); });
  Object.keys(byTitle).forEach((t) => {
    const set = byTitle[t];
    if (set.length < 2) return;
    const qs = set.map((g) => { try { return new URL(g.url).searchParams; } catch (e) { return new URLSearchParams(''); } });
    const allKeys = new Set();
    qs.forEach((q) => q.forEach((v, k) => allKeys.add(k)));
    const diffKeys = Array.from(allKeys).filter((k) => new Set(qs.map((q) => q.get(k))).size > 1);
    set.forEach((g, i) => {
      let h2 = 0, h3 = 0;
      g.ids.forEach((id) => { const l = byId[id] ? byId[id].label : ''; if (/(^|[^0-9A-Za-z])H2([^0-9A-Za-z]|$)/.test(l)) h2++; if (/(^|[^0-9A-Za-z])H3([^0-9A-Za-z]|$)/.test(l)) h3++; });
      let hint = '';
      if (h2 > h3) hint = 'H2 · TCP';
      else if (h3 > h2) hint = 'H3 · QUIC';
      if (!hint && diffKeys.length)
        hint = diffKeys.slice(0, 2).map((k) => { const v = qs[i].get(k); return v == null ? '无 ' + k : k + '=' + String(v).slice(0, 12); }).join(' ');
      g.title = t + ' · ' + (hint || '#' + (i + 1));
    });
  });
  return { groups, manual, nodes, byId };
}

/*
 * 把已选节点写回原来的列表控件。
 * 不用 setValue：它会逐个重新添加，每添加一个就触发一轮表单检查，节点多时要卡好几秒。
 * 这里一次性替换隐藏控件里的条目，只触发一次变更事件。
 */
function writeList(inst, box, arr, labelOf) {
  const addItem = Array.from(box.children).find((c) => c.classList && c.classList.contains('add-item'));
  if (!addItem) {
    inst.setValue(arr);
    return;
  }
  Array.from(box.children).forEach((c) => {
    if (c.classList && c.classList.contains('item')) box.removeChild(c);
  });
  const name = (inst.options && inst.options.name) || box.id || '';
  const frag = document.createDocumentFragment();
  const seen = new Set();
  arr.forEach((v) => {
    if (v == null || v === '' || seen.has(v)) return;
    seen.add(v);
    const item = el('div', 'item');
    item.appendChild(el('span', '', labelOf ? labelOf(v) : v));
    const hid = document.createElement('input');
    hid.type = 'hidden';
    hid.name = name;
    hid.value = v;
    item.appendChild(hid);
    frag.appendChild(item);
  });
  box.insertBefore(frag, addItem);
  try {
    box.dispatchEvent(new CustomEvent('cbi-dynlist-change', { bubbles: true, detail: { instance: inst, element: box } }));
  } catch (e) { }
}

/* 通用界面：卡片 + 双栏。适配器 ad 决定“选了什么、怎么保存” */
function buildUI(data, ad) {
  const st = { q: '', gf: '', lastL: -1, lastR: -1 };
  const ghost = (id) => ({ id, label: id + '（节点已不存在）', type: '', group: data.manual });
  const nodeOf = (id) => data.byId[id] || ghost(id);

  const root = el('section', 'hp-us' + (ad.pool ? ' hp-urltest-selector' : ''));
  const details = el('details');
  details.open = true;
  details.appendChild(el('summary', '', (ad.usage ? ad.usage + ' — ' : '') + ad.title));
  if (ad.usage) {
    const ub = el('div', 'hp-us-usage');
    ub.appendChild(el('span', 'hp-us-usage-k', '用于'));
    ub.appendChild(el('span', 'hp-us-usage-v', ad.usage));
    if (ad.usageNote) ub.appendChild(el('span', 'hp-us-usage-n', ad.usageNote));
    details.appendChild(ub);
  }
  details.appendChild(el('div', 'hp-us-help', ad.help + ' 卡片：点卡片＝只看这一组；卡片上的「一键入选」＝整组加入（只去掉名称和配置都完全相同的、出口在中国的；同域名不同别名/项目不算重复，不跳过）。'));

  const cards = el('div', 'hp-us-groups');
  details.appendChild(cards);

  const toolbar = el('div', 'hp-us-toolbar');
  const search = el('input', 'hp-us-search');
  search.type = 'search';
  search.placeholder = '搜索节点名称 / 类型 / 订阅组';
  search.setAttribute('autocomplete', 'off');
  const filter = el('select', 'hp-us-filter');
  const optAll = el('option', '', '全部订阅组 / 手动节点');
  optAll.value = '';
  filter.appendChild(optAll);
  ad.groups().forEach((g) => {
    const o = el('option', '', g.title);
    o.value = g.key;
    filter.appendChild(o);
  });
  const btnAdd = el('button', 'cbi-button cbi-button-action hp-us-btn', '全部加入');
  btnAdd.type = 'button';
  const btnDel = el('button', 'cbi-button hp-us-btn', '全部移除');
  btnDel.type = 'button';
  const btnClear = el('button', 'cbi-button cbi-button-negative hp-us-btn', '清空已选');
  btnClear.type = 'button';
  filter.style.setProperty('display', 'none', 'important');	/* 订阅组筛选改成点卡片 */
  const btnCn = el('button', 'cbi-button cbi-button-negative hp-us-btn', '移除中国出口');
  btnCn.type = 'button';
  btnCn.title = '把已选里标「中国出口」的全部移除（以前选进来的也会清掉）';
  btnCn.addEventListener('click', () => { ad.remove(ad.selected().filter((id) => data.byId[id] && hpIsCn(data.byId[id]))); render(); });
  toolbar.append(search, filter, btnAdd, btnDel, btnCn, btnClear);
  details.appendChild(toolbar);

  const columns = el('div', 'hp-us-columns');
  const left = el('div', 'hp-us-pane');
  const leftTitle = el('h4', '', '可选节点 · 点击加入（Shift 连选）');
  const leftList = el('div', 'hp-us-list');
  left.append(leftTitle, leftList);
  const right = el('div', 'hp-us-pane');
  const rightTitle = el('h4', '', '已选节点 · 点击移除（Shift 连选）');
  const rightList = el('div', 'hp-us-list');
  right.append(rightTitle, rightList);
  columns.append(left, right);
  details.appendChild(columns);

  const stats = el('div', 'hp-us-stats');
  details.appendChild(stats);
  /* HP_EP_CAP：已选的 MASQUE / WARP / WireGuard / OpenVPN 隧道节点太多时提示（生成配置时每组只启用 3 个）；vless 等普通节点不算 */
  const tunWarn = el('div', 'hp-us-tunwarn', '');
  tunWarn.style.cssText = 'display:none;margin:8px 0 2px;padding:7px 12px;border:2px solid #f5a524;border-radius:12px;background:rgba(245,165,36,.12);font-weight:600;line-height:1.5';
  details.appendChild(tunWarn);
  /* HP_TUN_CAP_UI：隧道类节点上限输入框，写 homeproxy.config.hp_tunnel_cap（0 = 不限，默认 3），点页面底部“保存并应用”生效 */
  const capBox = el('div', 'hp-us-tuncap', '');
  capBox.style.cssText = 'display:none;margin:8px 0 2px;padding:8px 12px;border:2px solid rgba(80,160,255,.55);border-radius:12px;background:rgba(80,160,255,.10);line-height:1.6;font-weight:600;white-space:pre-wrap';
  const capInfo = el('div', '', '');
  const capRow = el('div', '', '');
  capRow.style.cssText = 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:6px';
  const capLabel = el('span', '', '每个使用处最多启用的隧道节点数：');
  const capInput = document.createElement('input');
  capInput.type = 'number';
  capInput.min = '0';
  capInput.max = '99';
  capInput.step = '1';
  capInput.style.cssText = 'width:90px;padding:4px 8px;border-radius:8px;border:2px solid rgba(80,160,255,.6)';
  const capCur = uci.get(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap');
  capInput.value = /^[0-9]+$/.test(String(capCur == null ? '' : capCur)) ? String(capCur) : '3';
  const capHint = el('span', '', '（0 = 不限；改完点页面底部“保存并应用”）');
  capInput.addEventListener('change', () => {
    let v = parseInt(capInput.value, 10);
    if (!(v >= 0)) v = 3;
    if (v > 99) v = 99;
    capInput.value = String(v);
    uci.set(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap', String(v));
    capHint.textContent = '（已记下 ' + v + '，点页面底部“保存并应用”后生效' + ((v === 0 || v > 8) ? '；256MB 内存的路由器不建议超过 8，0 = 不限容易拖垮' : '') + '）';
    render();
  });
  capRow.append(capLabel, capInput, capHint);
  capBox.append(capInfo, capRow);
  details.appendChild(capBox);
  details.appendChild(el('div', 'hp-us-foot', ad.foot));
  root.appendChild(details);

  let leftShown = [];
  let rightShown = [];
  let leftAll = [];
  let rightAll = [];
  let posMap = new Map();
  let leftSkip = { dup: 0, cn: 0 };
  /* 一键入选：去掉出口在中国的、和已选 / 本次已挑的名称+项目+配置全相同的；不同别名不跳过 */
  const smartPick = (ids) => {
    const selKeys = new Set(ad.selected().map((id) => (data.byId[id] || {}).key).filter((k) => k != null));
    const out = [], skip = { dup: 0, cn: 0 };
    ids.forEach((id) => {
      const n = data.byId[id];
      if (!n) return;
      if (hpIsCn(n)) { skip.cn++; return; }
      if (selKeys.has(n.key)) { skip.dup++; return; }
      selKeys.add(n.key);
      out.push(id);
    });
    return { ids: out, skip };
  };
  const skipText = (k) => (k.dup || k.cn) ? '（去掉' + (k.dup ? ' 重复 ' + k.dup : '') + (k.cn ? ' 中国 ' + k.cn : '') + '）' : '';

  const matches = (n) => {
    if (st.gf && n.group.key !== st.gf) return false;
    if (!st.q) return true;
    return (n.label + ' ' + n.id + ' ' + n.type + ' ' + n.group.title).toLowerCase().indexOf(st.q) >= 0;
  };

  function fillList(listEl, items, side, emptyText) {
    const top = listEl.scrollTop;
    listEl.replaceChildren();
    if (!items.length) {
      listEl.appendChild(el('div', 'hp-us-empty', emptyText));
      return [];
    }
    const shown = items.slice(0, MAX_ROWS);
    shown.forEach((n, idx) => {
      const row = el('div', 'hp-us-node' + (side === 'R' ? ' sel' : ''));
      row.setAttribute('role', 'button');
      row.setAttribute('tabindex', '0');
      row.title = '[' + (n.type || '') + '] ' + n.group.title + ' ' + n.label;
      if (side === 'R' && ad.order) row.appendChild(el('span', 'hp-us-pos', '#' + (posMap.get(n.id) || 0)));
      row.appendChild(buildLabel(n.label));
      const why = hpCnWhy(n);
      if (why) { const f = el('span', 'hp-us-flag cn', '中国出口'); f.title = why; row.appendChild(f); row.title += '\n中国出口：' + why; }
      if (n.dup) { const f = el('span', 'hp-us-flag dup', '与已选同配置'); f.title = '和 ' + ((data.byId[n.dupOf] || {}).label || '另一个节点') + ' 名称、所属项目和配置都完全相同，一键入选会自动跳过'; row.appendChild(f); }
      row.appendChild(el('span', 'hp-us-tag', n.group.title));
      if (side === 'R' && ad.order) {
        const up = el('span', 'hp-us-act', '▲');
        up.title = '上移一位（故障转移按顺序尝试）';
        up.addEventListener('click', (ev) => { ev.stopPropagation(); ad.moveUp(n.id); render(); });
        row.appendChild(up);
      }
      row.appendChild(el('span', 'hp-us-act', side === 'R' ? '' : '＋'));
      const act = (ev) => {
        const lastKey = side === 'R' ? 'lastR' : 'lastL';
        let ids = [ n.id ];
        if (ev && ev.shiftKey && st[lastKey] >= 0 && st[lastKey] < shown.length) {
          const a = Math.min(st[lastKey], idx), b = Math.max(st[lastKey], idx);
          ids = shown.slice(a, b + 1).map((x) => x.id);
        }
        if (side === 'R') ad.remove(ids); else ad.add(ids);
        st[lastKey] = idx;
        render();
      };
      row.addEventListener('click', act);
      row.addEventListener('keydown', (ev) => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); act(ev); } });
      listEl.appendChild(row);
    });
    if (items.length > MAX_ROWS)
      listEl.appendChild(el('div', 'hp-us-more', '还有 ' + (items.length - MAX_ROWS) + ' 个没显示，请搜索或选订阅组缩小范围'));
    listEl.scrollTop = top;
    return shown;
  }

  function render() {
    cards.replaceChildren();
    if (!ad.groups().length) cards.appendChild(el('div', 'hp-us-empty', '没有订阅组：只有在「订阅」页保存了订阅链接，这里才会出现订阅组卡片；手动添加的节点请在下面的节点列表里选择。'));
    if (ad.groups().length) {
      const allCard = el('div', 'hp-us-group hp-us-allcard' + (st.gf ? '' : ' cur'));
      allCard.setAttribute('role', 'button');
      allCard.setAttribute('tabindex', '0');
      allCard.appendChild(el('span', 'hp-us-group-name', '全部订阅组'));
      allCard.appendChild(el('span', 'hp-us-group-sub', '共 ' + data.nodes.length + ' 个节点' + (st.gf ? '　点这里看全部' : '　正在看全部')));
      const actAll = () => { st.gf = ''; filter.value = ''; st.lastL = st.lastR = -1; render(); };
      allCard.addEventListener('click', actAll);
      allCard.addEventListener('keydown', (ev) => { if (ev.target === allCard && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); actAll(); } });
      cards.appendChild(allCard);
    }
    ad.groups().forEach((g) => {
      const stt = ad.groupState(g);
      const card = el('div', 'hp-us-group' + (stt.on ? ' on' : '') + (st.gf === g.key ? ' cur' : ''));
      card.setAttribute('role', 'button');
      card.setAttribute('tabindex', '0');
      card.title = g.title + '（点卡片＝只看这一组的节点）';
      card.appendChild(el('span', 'hp-us-group-name', g.title));
      card.appendChild(el('span', 'hp-us-group-sub', stt.sub));
      const nd = g.ids.filter((id) => data.byId[id] && data.byId[id].dup).length;
      const nc = g.ids.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
      if (nd || nc) card.appendChild(el('span', 'hp-us-group-sub hp-us-group-warn', (nd ? '与其它组名称和配置都完全相同 ' + nd + ' 个（一键入选自动跳过，不重复加）' : '') + (nc ? ' 中国出口 ' + nc + ' 个' : '')));
      const take = ad.takeInput ? ad.takeInput(g) : null;
      if (take) card.appendChild(take);
      const btn = el('button', 'cbi-button hp-us-cardbtn' + (stt.on ? ' off' : ''), stt.on ? '整组移出' : '一键入选');
      btn.type = 'button';
      btn.addEventListener('click', (ev) => {
        ev.stopPropagation();
        if (ad.pool) ad.toggleGroup(g);
        else if (stt.on) ad.remove(g.ids);
        else ad.add(smartPick(g.ids).ids);
        render();
      });
      card.appendChild(btn);
      const act = () => { st.gf = (st.gf === g.key) ? '' : g.key; filter.value = st.gf; st.lastL = st.lastR = -1; render(); };
      card.addEventListener('click', act);
      card.addEventListener('keydown', (ev) => { if (ev.target === card && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); act(); } });
      cards.appendChild(card);
    });

    const sel = ad.selected();
    const selSet = new Set(sel);
    posMap = new Map(sel.map((id, i) => [ id, i + 1 ]));
    leftAll = data.nodes.filter((n) => !selSet.has(n.id) && matches(n));
    rightAll = sel.map(nodeOf).filter(matches);
    leftShown = fillList(leftList, leftAll, 'L', data.nodes.length ? '没有可加入的节点（已全部选中，或被搜索条件过滤）' : '还没有任何节点，请先在“节点设置”里更新订阅');
    rightShown = fillList(rightList, rightAll, 'R', sel.length ? '没有匹配的已选节点' : '尚未选择节点：左边点一下就加入');
    leftTitle.textContent = '可选节点 · 点击加入（' + leftAll.length + '）';
    rightTitle.textContent = '已选节点 · 点击移除（' + rightAll.length + '）';
    const sp = smartPick(leftAll.map((n) => n.id));
    leftSkip = sp.skip;
    btnAdd.textContent = '一键入选（' + sp.ids.length + '）' + skipText(sp.skip);
    btnAdd.title = '把左栏当前列出的节点全部加入；出口在中国的、和已选配置完全相同的自动去掉（想要它们可以在左栏单独点）';
    btnAdd.disabled = !sp.ids.length;
    btnDel.textContent = '全部移除（' + rightAll.length + '）';
    btnDel.disabled = !rightAll.length;
    btnClear.disabled = !sel.length;
    const selCn = sel.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
    stats.textContent = ad.stats() + (selCn ? '　｜　⚠ 已选里有 ' + selCn + ' 个中国出口（右栏标红，点一下移除；或点下面「移除中国出口」）' : '') +
      '　｜　实测记录：' + (ST.healthN == null ? (ST.healthFail ? '读不到（只按名字 / 官方 WARP 判断）' : '读取中') : ST.healthN + ' 条');
    btnCn.textContent = '移除中国出口（' + selCn + '）';
    btnCn.disabled = !selCn;
    btnCn.style.display = selCn ? '' : 'none';
    const tun = sel.filter((id) => !!(nodeOf(id) || {}).tun).length;
    const capN = parseInt(capInput.value, 10);
    const capShow = isNaN(capN) ? 3 : capN;
    const capAll = data.nodes.filter((n) => n.tun).length;
    capBox.style.display = capAll ? '' : 'none';
    capInfo.textContent = '隧道类节点（有数量限制）= MASQUE / WARP / WireGuard / OpenVPN（列表里按真实协议显示为 [masque] [warp] [wireguard] [openvpn]）。\nvless / vmess / trojan / shadowsocks / hysteria2 / tuic / anytls / socks 等普通代理节点不受限制，全部启用。每个使用处（主节点组、每条分流规则的组）各自最多启用 ' + (capShow ? capShow + ' 个' : '不限') + '；当前全部节点里共有 ' + capAll + ' 个隧道类节点，本组已选 ' + tun + ' 个。';
    if (capShow > 0 && tun > capShow) {
      tunWarn.textContent = '⚠ 已选节点里有 ' + tun + ' 个隧道类节点（MASQUE / WARP / WireGuard / OpenVPN；不是订阅被限制，vless 等普通节点全部启用）：每个在用的节点组只启用 ' + capShow + ' 个（RT-AC42U 只有 256MB 内存，每个隧道都常驻一条连接；上限在上面的输入框改）。不是盲选：先去掉完全重复的，名字带 (CN) 或实测出口在中国的直接排除，再按测速挑最快的；每天凌晨 4 点把全部隧道节点分批实测一遍（HomeProxy 照常运行），组合变了才重启换上测得通且最快的。';
      tunWarn.style.display = '';
    } else tunWarn.style.display = 'none';
  }

  ad.rerender = render;
  search.addEventListener('input', () => { st.q = search.value.trim().toLowerCase(); st.lastL = st.lastR = -1; render(); });
  filter.addEventListener('change', () => { st.gf = filter.value; st.lastL = st.lastR = -1; render(); });
  btnAdd.addEventListener('click', () => { ad.add(smartPick(leftAll.map((n) => n.id)).ids); render(); });
  ST.renders.push({ root, fn: render });
  btnDel.addEventListener('click', () => { ad.remove(rightAll.map((n) => n.id)); render(); });
  btnClear.addEventListener('click', () => { ad.clear(); render(); });
  render();
  return root;
}

/* 自动测速：订阅组 + 手动节点 + 排除节点（沿用 hp_urltest_* 选项，由生成器稳定抽样） */
function poolAdapter(data, mirror) {
  const config = ST.config;
  const hashFn = ST.hashFn;
  const groups = data.groups;
  const knownIds = new Set(data.nodes.map((n) => n.id));
  const enabled = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
  const selectedGroups = new Set(listValue(config, 'config', 'hp_urltest_groups').filter((h) => groups.some((g) => g.hash === h)));
  const manualNodes = new Set(listValue(config, 'config', 'hp_urltest_manual_nodes').filter((id) => knownIds.has(id)));
  const excludedNodes = new Set(listValue(config, 'config', 'hp_urltest_excluded_nodes').filter((id) => knownIds.has(id)));
  const groupCounts = Object.create(null);
  for (const entry of listValue(config, 'config', 'hp_urltest_group_counts')) {
    const parts = String(entry).split('=');
    const count = parseInt(parts[1], 10);
    if (parts[0] && Number.isFinite(count) && count > 0) groupCounts[parts[0]] = count;
  }
  if (!enabled) {
    const legacy = Object.create(null);
    for (const id of listValue(config, 'config', 'main_urltest_nodes')) {
      const n = data.byId[id];
      if (!n) continue;
      if (n.group.hash) {
        selectedGroups.add(n.group.hash);
        legacy[n.group.hash] = (legacy[n.group.hash] || 0) + 1;
      } else manualNodes.add(id);
    }
    Object.keys(legacy).forEach((h) => { if (!groupCounts[h]) groupCounts[h] = legacy[h]; });
  }

  const setList = (option, values) => uci.set(config, 'config', option, values.length ? values : null);

  function stableSample(group, count) {
    const ranked = group.ids.map((id) => ({ id, rank: hashFn(group.hash + ':' + id) }))
      .sort((a, b) => a.rank.localeCompare(b.rank) || a.id.localeCompare(b.id));
    return ranked.slice(0, count).filter((x) => !excludedNodes.has(x.id)).map((x) => x.id);
  }

  function takeOf(g) {
    return Math.max(1, g.ids.length || 1);
  }

  function effective() {
    const groupNodes = new Set();
    for (const g of groups) {
      if (!selectedGroups.has(g.hash)) continue;
      stableSample(g, takeOf(g)).forEach((id) => groupNodes.add(id));
    }
    const merged = [];
    const seen = new Set();
    for (const id of manualNodes) {
      if (knownIds.has(id) && !excludedNodes.has(id) && !seen.has(id)) { merged.push(id); seen.add(id); }
    }
    for (const id of groupNodes) if (!seen.has(id)) { merged.push(id); seen.add(id); }
    return { groupNodes, merged };
  }

  function persist(enableSelector) {
    const already = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
    if (enableSelector !== false || already || selectedGroups.size || manualNodes.size || excludedNodes.size)
      uci.set(config, 'config', 'hp_urltest_selector_enabled', '1');
    setList('hp_urltest_groups', Array.from(selectedGroups));
    setList('hp_urltest_manual_nodes', Array.from(manualNodes));
    setList('hp_urltest_excluded_nodes', Array.from(excludedNodes));
    setList('hp_urltest_group_counts', groups.map((g) => g.hash + '=999999'));
    syncMirror();
  }

  /* 原来的“URLTest 节点”列表是必填项；把当前实际选中的节点同步进去，保存时才不会报“不能为空”。生成器会用自己算出的列表覆盖它。 */
  function syncMirror() {
    if (!mirror) return;
    try {
      writeList(mirror.inst, mirror.box, effective().merged, (id) => (data.byId[id] ? data.byId[id].label : id));
    } catch (e) {
      console.error('[homeproxy-ui] 同步原 URLTest 节点列表失败', e);
    }
  }

  const ad = {
    pool: true,
    order: false,
    usage: '主节点 · 自动测速组（main-out）',
    usageNote: '所有没被分流规则单独指定的流量都走这里',
    title: '自动测速 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或取消（手动导入的节点在「手动添加」组）；左栏点击节点加入，右栏点击节点移除；Shift+点击连选。结果进入实际生成的 main-out 测速组。',
    foot: '修改后用页面底部“保存并应用”提交。订阅抽样按订阅组与节点 ID 的稳定哈希排序，订阅更新后尽量保持原有抽样成员。',
    groups: () => groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: () => effective().merged,
    add(ids) {
      ids.forEach((id) => { manualNodes.add(id); excludedNodes.delete(id); });
      persist();
    },
    remove(ids) {
      const gn = effective().groupNodes;
      ids.forEach((id) => {
        manualNodes.delete(id);
        if (gn.has(id)) excludedNodes.add(id);
      });
      persist();
    },
    groupState(g) {
      const merged = new Set(effective().merged);
      const n = g.ids.filter((id) => merged.has(id)).length;
      const on = g.hash ? selectedGroups.has(g.hash) : (g.ids.length > 0 && n === g.ids.length);
      return { on, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      if (!g.hash) {
        const all = g.ids.length > 0 && g.ids.every((id) => manualNodes.has(id) && !excludedNodes.has(id));
        g.ids.forEach((id) => { if (all) manualNodes.delete(id); else { manualNodes.add(id); excludedNodes.delete(id); } });
      } else if (selectedGroups.has(g.hash)) {
        selectedGroups.delete(g.hash);
      } else {
        selectedGroups.add(g.hash);
        g.ids.forEach((id) => excludedNodes.delete(id));
      }
      persist();
    },
    takeInput: null,
    clear() {
      selectedGroups.clear();
      manualNodes.clear();
      excludedNodes.clear();
      persist();
    },
    moveUp() { },
    syncMirror,
    stats() {
      const e = effective();
      const manualOnly = Array.from(manualNodes).filter((id) => !e.groupNodes.has(id) && knownIds.has(id) && !excludedNodes.has(id)).length;
      return '实际参与测速：' + e.merged.length + ' 个　｜　订阅组抽样：' + e.groupNodes.size + ' 个　｜　单独节点：' + manualOnly + ' 个';
    }
  };
  return ad;
}

/* 故障转移 / 负载均衡 / 路由节点里的节点列表：直接读写原来的列表控件 */
function listAdapter(data, inst, box, kind, ctx) {
  ctx = ctx || {};
  /* HP_OVPN_BAK_SAVE：测速组备用节点直接读写 uci（hp_ovpn_gN_bak），表单保存时原控件不再写（client.js 里 write/remove 已置空），
     这样表单重画、切换开关后已选的不会丢 */
  const direct = (kind === 'backup' && ctx.name);
  let state = (direct ? toArr(uci.get(ST.config, 'config', ctx.name)) : toArr(inst.getValue())).filter((v) => v != null && v !== '');
  const cur = () => state;
  const commit = (arr) => {
    state = arr;
    if (direct) uci.set(ST.config, 'config', ctx.name, arr.length ? arr.slice() : null);
    try { writeList(inst, box, arr, (id) => (data.byId[id] ? data.byId[id].label : id)); } catch (e) { if (!direct) throw e; }
  };
  const ad = {
    pool: false,
    order: true,
    usage: ctx.usage || '',
    usageNote: ctx.note || '',
    title: KIND_NAME[kind] + '节点 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或移除；左栏点击节点加入，右栏点击节点移除；Shift+点击连选；▲ 上移' +
      (kind === 'fallback' ? '（故障转移按从上到下的顺序尝试）。' : '。'),
    foot: '修改后用页面底部“保存并应用”提交。',
    groups: () => data.groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: cur,
    add(ids) {
      const a = cur();
      const s = new Set(a);
      ids.forEach((id) => { if (!s.has(id)) { a.push(id); s.add(id); } });
      commit(a);
    },
    remove(ids) {
      const d = new Set(ids);
      commit(cur().filter((id) => !d.has(id)));
    },
    groupState(g) {
      const s = new Set(cur());
      const n = g.ids.filter((id) => s.has(id)).length;
      const selKeys = new Set(cur().map((id) => (data.byId[id] || {}).key));
      const want = g.ids.filter((id) => { const x = data.byId[id]; return x && !hpIsCn(x) && !s.has(id) && !selKeys.has(x.key); }).length;
      return { on: n > 0 && want === 0, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      const s = new Set(cur());
      if (g.ids.length && g.ids.every((id) => s.has(id))) ad.remove(g.ids); else ad.add(g.ids);
    },
    takeInput: null,
    clear() { commit([]); },
    moveUp(id) {
      const a = cur();
      const i = a.indexOf(id);
      if (i > 0) { const t = a[i - 1]; a[i - 1] = a[i]; a[i] = t; commit(a); }
    },
    stats() { return '已选 ' + cur().length + ' 个节点（共 ' + data.nodes.length + ' 个）'; }
  };
  return ad;
}

function kindOf(name, cv) {
  if (/^hp_ovpn_g[1-3]_bak$/.test(name || '')) return 'backup';
  let m = /(urltest|fallback|balancer)_nodes$/.exec(name || '');
  if (m) return m[1];
  const t = cv.querySelector('.cbi-value-title');
  const text = t ? (t.textContent || '') : '';
  if (/URLTest|自动测速/i.test(text)) return 'urltest';
  if (/Fallback|故障转移/i.test(text)) return 'fallback';
  return 'balancer';
}

/* HP_PICK_USAGE：醒目标出这个选择器是给谁用的（主节点 / 哪条分流规则 / 哪个测速组的备用） */
const HP_RULE_SRC = { openai: 'OpenAI', gemini: 'Gemini', claude: 'Claude', ai: 'AI', youtube: 'YouTube', netflix: 'Netflix', google: 'Google', github: 'GitHub',
  telegram: 'Telegram', twitter: 'Twitter / X', x: 'X', tiktok: 'TikTok', spotify: 'Spotify', disney: 'Disney+', microsoft: 'Microsoft', apple: 'Apple', steam: 'Steam' };
function usageOf(cv, name, kind) {
  const KN = { urltest: '自动测速组', fallback: '故障转移组', balancer: '负载均衡组', backup: '备用节点' };
  let m = /^hp_ovpn_g([1-3])_bak$/.exec(name || '');
  if (m) {
    const gn = uci.get(ST.config, 'config', 'hp_ovpn_g' + m[1] + '_name') || [ '家宽', '视频', '双跳' ][+m[1] - 1];
    return { usage: 'OpenVPN 测速组 ' + m[1] + '「' + gn + '」的备用节点', note: '分流规则选了「OpenVPN 自动测速组-' + gn + '」时：这里和本组一起测速选快的 → 两组都判死才退回主节点' };
  }
  if (/^main_/.test(name || '')) return { usage: '主节点 · ' + (KN[kind] || ''), note: '所有没被分流规则单独指定的流量都走这里' };
  const id = String(cv.id || '');
  m = /^cbi-[^-]+-(.+)-(urltest|fallback|balancer)_nodes$/.exec(id);
  const sid = m ? m[1] : '';
  const sec = sid ? uci.get(ST.config, sid) : null;
  if (sec && sec['.type'] === 'app_rule') {
    const src = String(sec.source || '');
    const nm = src === 'custom' ? (String(sec.custom_service_name || '').trim() || '自定义') : (HP_RULE_SRC[src] || src || sid);
    return { usage: '分流规则「' + nm + '」· ' + (KN[kind] || ''), note: '只有命中这条规则的流量走这里' };
  }
  if (sec && sec['.type'] === 'routing_node')
    return { usage: '路由节点「' + (sec.label || sid) + '」· ' + (KN[kind] || ''), note: '' };
  return { usage: (sid ? '「' + sid + '」· ' : '') + (KN[kind] || ''), note: '' };
}

function enhance(cv, data) {
  if (cv.getAttribute('data-hp-picker')) return false;
  const box = cv.querySelector('.cbi-dynlist') || cv.querySelector('.cbi-dropdown');
  if (!box) return false;
  const inst = dom.findClassInstance(box);
  if (!inst || typeof inst.getValue !== 'function' || typeof inst.setValue !== 'function')
    throw new Error('找不到节点列表控件实例');
  cv.setAttribute('data-hp-picker', '1');
  const name = cv.getAttribute('data-name') || '';
  const kind = kindOf(name, cv);
  const u = usageOf(cv, name, kind);
  const ui = buildUI(data, listAdapter(data, inst, box, kind, { name, usage: u.usage, note: u.note }));
  box.style.setProperty('display', 'none', 'important');
  box.parentNode.insertBefore(ui, box.nextSibling);
  return true;
}

function mainNodeValue() {
  const scopes = [ ST.root, document ];
  for (const scope of scopes) {
    if (!scope || !scope.querySelector) continue;
    const cv = scope.querySelector('.cbi-value[data-name="main_node"]') || scope.querySelector('[id*="cbi-homeproxy-config-main_node"]');
    if (!cv) continue;
    const sel = cv.querySelector('select');
    if (sel) return sel.value;
    const dd = cv.querySelector('.cbi-dropdown');
    if (dd) {
      const inst = dom.findClassInstance(dd);
      if (inst && typeof inst.getValue === 'function') {
        const v = inst.getValue();
        return Array.isArray(v) ? v[0] : v;
      }
    }
    const hid = cv.querySelector('input[type="hidden"]');
    if (hid) return hid.value;
  }
  return null;
}

function syncPool() {
  if (!ST.pool) return;
  const v = mainNodeValue();
  ST.pool.style.display = (v == null || v === 'urltest') ? '' : 'none';
}

function showErr(cv, e) {
  cv.setAttribute('data-hp-picker', 'err');
  console.error('[homeproxy-ui] 节点选择器', e);
  const msg = el('div', 'hp-us-err', '节点选择器出错：' + (e && e.message ? e.message : e) + '（已保留原控件）');
  cv.insertBefore(msg, cv.firstChild);
}

function scan() {
  if (typeof ST.hashFn !== 'function') return;
  try {
    buildPool(ST.root && ST.root.isConnected ? ST.root : document);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器（重建）', e);
  }
  const found = new Set();
  [ ST.root, document ].forEach((scope) => {
    if (scope && scope.querySelectorAll) scope.querySelectorAll('.cbi-value').forEach((cv) => found.add(cv));
  });
  let data = null;
  found.forEach((cv) => {
    if (cv.getAttribute('data-hp-picker')) return;
    const name = cv.getAttribute('data-name') || '';
    if (name === 'main_urltest_nodes') return;
    let ok = LIST_OPT_RE.test(name);
    if (!ok && !name) {
      const t = cv.querySelector('.cbi-value-title');
      ok = !!t && TITLE_RE.test(t.textContent || '');
    }
    if (!ok || !cv.querySelector('.cbi-dynlist, .cbi-dropdown')) return;
    try {
      if (!data) data = loadData();
      enhance(cv, data);
    } catch (e) {
      showErr(cv, e);
    }
  });
  syncPool();
}

function scheduleScan() {
  if (ST.timer) return;
  ST.timer = setTimeout(() => { ST.timer = null; scan(); }, 150);
}

function buildPool(root) {
  /* HP_POOL_REBUILD: 保存/应用后 LuCI 会重画整张表单，原始“URLTest 节点”行会重新出现；
     只要还有未接管的原始行就重建卡片选择器（之前只在首次 attach 时建一次，要刷新页面才恢复）。 */
  const rawRow = (() => {
    const l = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') || root.querySelector('[data-name="main_urltest_nodes"]') || root.querySelector('[id*="main_urltest_nodes"]');
    return l ? (l.closest('.cbi-value') || l.parentElement) : null;
  })();
  if (!rawRow || rawRow.getAttribute('data-hp-picker')) return;
  if (ST.pool && ST.pool.isConnected) ST.pool.remove();
  root.querySelectorAll('.hp-urltest-selector').forEach((n) => n.remove());
  const oldList = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') ||
    root.querySelector('[data-name="main_urltest_nodes"]') ||
    root.querySelector('[id*="main_urltest_nodes"]');
  if (!oldList) return;
  const oldRow = oldList.closest('.cbi-value') || oldList.parentElement;
  oldRow.setAttribute('data-hp-picker', 'pool');
  const data = loadData();
  let mirror = null;
  const oldBox = oldRow.querySelector('.cbi-dynlist');
  if (oldBox) {
    const oldInst = dom.findClassInstance(oldBox);
    if (oldInst && typeof oldInst.setValue === 'function') mirror = { inst: oldInst, box: oldBox };
  }
  const ad = poolAdapter(data, mirror);
  const ui = buildUI(data, ad);
  if (ad.syncMirror) ad.syncMirror();
  oldRow.style.setProperty('display', 'none', 'important');
  ST.pool = ui;
  if (oldRow.parentNode) oldRow.parentNode.insertBefore(ui, oldRow);
  else root.appendChild(ui);
}

function attach(root, config, map, proxyNodes, hashFn) {
  if (!root || typeof hashFn !== 'function') return;
  ST.config = config || 'homeproxy';
  ST.hashFn = hashFn;
  ST.proxyNodes = proxyNodes || {};
  ST.root = root;
  injectCss();
  hpLoadHealth();
  try {
    buildPool(root);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器', e);
    try { const r = root.querySelector('[data-name="main_urltest_nodes"]'); if (r) showErr(r, e); } catch (e2) { }
  }
  scan();
  if (!ST.started) {
    ST.started = true;
    if (window.MutationObserver)
      new MutationObserver(scheduleScan).observe(document.body, { childList: true, subtree: true });
    document.addEventListener('widget-change', syncPool, true);
    document.addEventListener('change', syncPool, true);
  }
}

return baseclass.extend({ attach, fixNodeLabels });
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-cards.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require fs';
/* HP_CARDS_V1 客户端页卡片自定义排版：拖动排序/调宽/隐藏，布局存路由器 */
const SCRIPT = '/etc/homeproxy/scripts/hp-cards.sh';
const LSKEY = 'hp-cards-layout-v22'; /* HP_REBUILD_V22 OpenVPN/VPN own independent card, ignore v21 layout */
const CSS = `
#hp-cards-toolbar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;margin:0 0 12px;padding:8px;border:1px solid var(--hp-line);border-radius:10px;background:var(--hp-card);color:var(--hp-ink)}
#hp-cards-toolbar .hp-cards-title{font-weight:700}
#hp-cards-toolbar .hp-cards-status{font-size:13px;color:var(--hp-muted)}
#hp-cardboard{display:block;position:relative;width:100%;min-width:0;box-sizing:border-box;margin-bottom:12px}
#hp-cardboard .hp-cardwrap{position:absolute;box-sizing:border-box;min-width:0;padding:12px;border:1px solid var(--hp-line);border-radius:12px;background:var(--hp-card);color:var(--hp-ink);overflow:visible}
#hp-cardboard .hp-cardwrap>*:not(.hp-cardbar){max-width:100%;box-sizing:border-box}
#hp-cardboard .hp-cardbar{display:none}
#hp-cardboard.editing .hp-cardbar{display:flex;flex-wrap:wrap;align-items:center;gap:6px;margin:0 0 10px;padding:6px;border-bottom:1px solid var(--hp-line)}
#hp-cardboard.editing .hp-cardwrap{outline:2px dashed var(--hp-line);outline-offset:2px}
#hp-cardboard .hp-cardbar .hp-cardname{font-weight:700}
#hp-cardboard .hp-cardbar .hp-drag{cursor:grab;touch-action:none;user-select:none}
#hp-cardboard .hp-cardwrap.hp-card-hidden{display:none}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden{display:block;opacity:.8}
#hp-cardboard.editing .hp-cardwrap.hp-card-hidden>*:not(.hp-cardbar){display:none}
#hp-cardboard .hp-ghost,#hp-cardboard .hp-card-ph{position:absolute;pointer-events:none;border:2px dashed var(--hp-focus);border-radius:12px;box-sizing:border-box}
#hp-cardboard .hp-cardwrap.hp-dragging{z-index:30;box-shadow:0 8px 24px #0005}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card){min-width:0;max-width:100%}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card)>h4{margin:0 0 8px}
#hp-cardboard :is(.hp-grp-card,.hp-ovpn-card) .cbi-value{min-width:0}
#view .cbi-value.hp-collapsed>.cbi-value-field,#view .cbi-value.hp-collapsed>.cbi-value-description{display:none}
.hp-collapse-btn{margin-left:8px}
.hp-score-rows{max-height:430px;overflow:auto}
`;
function el(tag, cls, text) { const n = document.createElement(tag); if (cls) n.className = cls; if (text != null) n.textContent = text; if (tag === 'button') n.type = 'button'; return n; }
function sid(s) { return String(s || '').toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 48) || 'card'; }
function attach(root) {
  if (!root || root.querySelector('#hp-cardboard')) return;
  if (!document.getElementById('hp-cards-css')) {
    const st = el('style'); st.id = 'hp-cards-css'; st.textContent = CSS;
    (document.head || document.documentElement).appendChild(st);
  }
  const toolbar = el('div'); toolbar.id = 'hp-cards-toolbar';
  const title = el('span', 'hp-cards-title', '卡片排版');
  const btnEdit = el('button', null, '自定义排版');
  const btnDone = el('button', 'hp-cards-done', '完成并保存');
  const btnCancel = el('button', null, '取消');
  const btnReset = el('button', null, '复位');
  const status = el('span', 'hp-cards-status', '点「自定义排版」每个功能组独立卡片全可拖可缩放自动接合，说明跟随对应组');
  btnDone.style.display = 'none'; btnCancel.style.display = 'none'; btnReset.style.display = 'none';
  toolbar.append(title, btnEdit, btnDone, btnCancel, btnReset, status);
  const board = el('div'); board.id = 'hp-cardboard';
  /* 片头只出现一次且在最前：把 map 的 h2+说明搬到 view 顶部一行，重复的藏掉 */
  (function headline() {
    const heads = Array.prototype.slice.call(root.querySelectorAll('.cbi-map > h2, .cbi-map > .cbi-map-descr, #view > h2'));
    if (!heads.length) return;
    let bar = root.querySelector('#hp-headline');
    if (!bar) { bar = el('div'); bar.id = 'hp-headline'; }
    const seen = {};
    heads.forEach(h => {
      const key = h.tagName + ':' + (h.textContent || '').trim();
      if (seen[key]) { h.classList.add('hp-dup-head'); return; }
      seen[key] = 1; bar.appendChild(h);
    });
    if (root.firstElementChild !== bar) root.insertBefore(bar, root.firstChild);
  })();
  const map = root.querySelector('.cbi-map');
  if (map) {
    /* 标题片头（h2+说明）永远在最前：工具栏/卡片板插到片头之后、第一个分区之前 */
    const anchor = map.querySelector(':scope > .cbi-section, :scope > .cbi-page-actions');
    if (anchor) { map.insertBefore(toolbar, anchor); map.insertBefore(board, anchor); }
    else { map.appendChild(toolbar); map.appendChild(board); }
    const hl = root.querySelector('#hp-headline');
    if (hl && hl.nextSibling !== toolbar && toolbar.parentElement === map) { /* board stays in map, headline already first */ }
  } else { root.insertBefore(board, root.firstChild); root.insertBefore(toolbar, board); }

  let state = { order: [], hidden: {}, span: {}, col: {}, pos: {} }; /* HP_REBUILD_V9 free pos */
  let defaults = [];
  let editing = false, snapshot = null, subSnapshot = null, applying = false, saveWhere = '路由器';
  let layoutTimer = null;
  const sizeObserver = window.ResizeObserver ? new ResizeObserver(() => { if (!dragId && !layoutTimer) layoutTimer = setTimeout(() => { layoutTimer = null; applyLayout(); }, 80); }) : null;
  let tabSel = root.__hpActiveTab || null, tabMenuEl = null; /* keep selection across redraw */
  const TABKEY = 'hp-client-tab:' + location.pathname;
  try { if(!tabSel)tabSel=sessionStorage.getItem(TABKEY)||null; } catch(e) {}
  const wraps = () => Array.prototype.slice.call(board.querySelectorAll(':scope > .hp-cardwrap'));
  const clone = (s) => JSON.parse(JSON.stringify(s));
  function serialize() {
    const o = wraps().map(w => w.dataset.cardId);
    const h = o.filter(id => state.hidden[id]);
    const w = o.filter(id => state.span[id]).map(id => id + '=' + state.span[id]);
    const c = o.filter(id => state.col[id] != null).map(id => id + '=' + state.col[id]);
    const pp = o.filter(id => state.pos && state.pos[id]).map(id => id + '=' + Math.round(state.pos[id].x*1000) + '_' + Math.round(state.pos[id].y));
    return 'v22;o:' + o.join(',') + ';h:' + h.join(',') + ';w:' + w.join(',') + ';c:' + c.join(',') + ';p:' + pp.join(',');
  }
  function parse(s) {
    const out = { order: [], hidden: {}, span: {}, col: {}, pos: {} };
    if (!/^v22;/.test(String(s || ''))) return out; /* V22 ignore old layout where VPN rows were split */
    String(s || '').slice(4).split(';').forEach(part => {
      const i = part.indexOf(':'); if (i < 0) return;
      const k = part.slice(0, i), v = part.slice(i + 1);
      if (!v) return;
      if (k === 'o') out.order = v.split(',').filter(Boolean);
      if (k === 'h') v.split(',').filter(Boolean).forEach(id => { out.hidden[id] = 1; });
      if (k === 'w') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 1 && n <= 4) out.span[a[0]] = n; });
      if (k === 'p') v.split(',').forEach(p2 => { const a = p2.split('='); const b = (a[1]||'').split('_'); if (a[0] && b.length===2) out.pos[a[0]] = { x: parseInt(b[0],10)/1000, y: parseInt(b[1],10) }; });
      if (k === 'c') v.split(',').forEach(p => { const a = p.split('='); const n = parseInt(a[1], 10); if (a[0] && n >= 0 && n <= 3) out.col[a[0]] = n; });
    });
    return out;
  }
  function refreshBars() {
    wraps().forEach((w, i) => {
      w.dataset.locked = '';
      w.dataset.span = String(state.span[w.dataset.cardId] || 4);
      w.classList.toggle('hp-card-hidden', !!state.hidden[w.dataset.cardId]);
      const hb = w.querySelector('.hp-hidebtn');
      if (hb) hb.textContent = state.hidden[w.dataset.cardId] ? '显示' : '隐藏';
      const wb = w.querySelector('.hp-widthval');
      if (wb) wb.textContent = '宽 ' + (state.span[w.dataset.cardId] || 4) + '/4 · 列 ' + (((lastRects[w.dataset.cardId]||{}).c!=null?lastRects[w.dataset.cardId].c:(state.col[w.dataset.cardId]||0))+1);
    });
  }
  function colsNow(){ const bw=board.clientWidth||root.clientWidth||1200; return bw>1100?4:bw>700?2:1; }
  function pack(items,cols,gap){ /* Vantage layout.pack: column bottoms, stretch short column */
    const bottoms=Array(cols).fill(0),rects={};
    items.forEach(it=>{ const w=Math.max(1,Math.min(cols,it.w|0));
      /* HP_REBUILD_V31: no explicit column -> best-fit column (shortest bottom),
         half cards pair up two-column instead of all stacking left, right blank */
      let at=it.c;
      if(at==null||at<0){ at=0; let best=Infinity;
        for(let c0=0;c0<=cols-w;c0++){ let t=0; for(let i=c0;i<c0+w;i++)t=Math.max(t,bottoms[i]);
          if(t<best){best=t;at=c0;} } }
      else at=Math.max(0,Math.min(cols-w,at|0));
      let top=0;
      for(let i=at;i<at+w;i++) top=Math.max(top,bottoms[i]);
      rects[it.id]={c:at,w:w,top:top,h:Math.max(0,it.h||0),oh:Math.max(0,it.h||0)};
      for(let i=at;i<at+w;i++){bottoms[i]=top+rects[it.id].h+gap;} });
    return {rects:rects,height:Math.max(0,Math.max.apply(null,bottoms.concat([0]))-gap)};
  }
  let lastRects={}, dragId=null;
  const observedPools = new WeakSet();
  function applyLayout(){
    const list=wraps(), rank=w=>{const oi=state.order.indexOf(w.dataset.cardId); if(oi>=0)return oi;
      if(w.dataset.cardId==='headline')return -1; const di=defaults.indexOf(w.dataset.cardId); return 1000+(di>=0?di:999);};
    const sorted=list.slice().sort((a,b)=>rank(a)-rank(b));
    if(sorted.some((w,i)=>w!==list[i])){applying=true;sorted.forEach(w=>board.appendChild(w));applying=false;}
    const cols=colsNow(),gap=12,bw=board.clientWidth||root.clientWidth||1200,step=(bw+gap)/cols;
    /* HP_REBUILD_V31: tab click filters cards to that tab (rows were extracted
       from tab panels into the board, so native panel toggling looked dead).
       Untagged cards (headline/mainfront/netq/score) always show; if no tagged
       card matches the selected key (attribute mismatch) fail open, show all. */
    const tabOk=w=>{ if(!tabSel)return true;
      if(w.dataset.hpTab==='__form__'){ const c=tabMenuEl&&tabMenuEl._hpContainer;
        const pn=c?Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).find(x=>x.dataset.tab===tabSel||x.dataset.tabTitle===tabSel):null;
        return !!(pn&&pn.querySelector('table,.cbi-section-table,button,input,select,textarea')); }
      if(!w.dataset.hpTab&&!w.dataset.hpTabTitle)return true;
      return w.dataset.hpTab===tabSel||w.dataset.hpTabTitle===tabSel; };
    const anyTabMatch=!!(tabSel && tabMenuEl && tabMenuEl._hpContainer && Array.from(tabMenuEl._hpContainer.querySelectorAll('[data-tab]')).some(p=>!(p.parentElement && p.parentElement.closest('[data-tab]')) && (p.dataset.tab===tabSel||p.dataset.tabTitle===tabSel))) || sorted.some(w=>w.dataset.hpTab&&w.dataset.hpTab!=='__form__'&&tabOk(w));
    const inactive = w => {
      /* The URLTest picker intentionally hides its original LuCI row and
         inserts the usable selector beside it. Do not hide the whole card. */
      const pool = w.querySelector(':scope > .hp-urltest-selector');
      if (pool) {
        if (sizeObserver && !observedPools.has(pool)) { sizeObserver.observe(pool); observedPools.add(pool); }
        return pool.style.display === 'none';
      }
      const row = w.querySelector(':scope > .cbi-value');
      if (row && (row.classList.contains('hidden') || row.style.display === 'none')) return true;
      const group = w.querySelector(':scope > .hp-grp-card');
      if (group) {
        const rows = Array.from(group.querySelectorAll('.cbi-value'));
        if (rows.length && rows.every(r => r.classList.contains('hidden') || r.style.display === 'none')) return true;
      }
      const section = w.querySelector(':scope > .cbi-section');
      return !!(section && !section.querySelector('input:not([type=hidden]),select,textarea,button,table,.cbi-section-table,.cbi-section-create'));
    };
    const shown=sorted.filter(w=>!inactive(w)&&(editing||!state.hidden[w.dataset.cardId])&&(!tabSel||!anyTabMatch||tabOk(w)));
    shown.forEach(w=>{const id=w.dataset.cardId,span=Math.min(cols,state.span[id]||4);
      w.style.width=(span*step-gap)+'px'; w.style.height='auto'; w.style.display='';});
    sorted.filter(w=>!shown.includes(w)).forEach(w=>{w.style.display='none';});
    const items=shown.map(w=>({id:w.dataset.cardId,c:state.col[w.dataset.cardId]==null?-1:Math.min(cols-Math.min(cols,state.span[w.dataset.cardId]||4),Math.round(state.col[w.dataset.cardId]*cols/4)),w:Math.min(cols,state.span[w.dataset.cardId]||4),h:w.offsetHeight})); /* V31 auto column unless dragged */
    const p=pack(items,cols,gap); lastRects=p.rects; board.style.height=p.height+'px';
    /* HP_REBUILD_V11 pack auto-join no holes; drag target sets order/col */
    shown.forEach(w=>{const r=p.rects[w.dataset.cardId]; if(!r||w.dataset.cardId===dragId)return;
      w.style.left=(r.c*step)+'px'; w.style.top=r.top+'px'; w.style.height=r.h+'px'; w.style.width=(r.w*step-gap)+'px'; /* V13/V31 stretch fill width+height, no hole/right blank */});
    refreshBars();
  }
  function syncOrder() { state.order = wraps().map(w => w.dataset.cardId); }
  function move(w, dir) {
    const list = wraps(), i = list.indexOf(w), j = i + dir;
    if (j < 0 || j >= list.length) return;
    if (dir < 0) board.insertBefore(w, list[j]); else board.insertBefore(list[j], w);
    syncOrder(); applyLayout();
  }
  function startDrag(ev,w){ /* Vantage dragMove: pointer -> column + target, live repack, ghost */
    if(!editing||(ev.button!=null&&ev.button!==0))return; ev.preventDefault();
    const id=w.dataset.cardId,rect=w.getBoundingClientRect(),br0=board.getBoundingClientRect();
    const gx=ev.clientX-rect.left,gy=ev.clientY-rect.top; dragId=id;
    const ghost=el('div','hp-ghost'); board.appendChild(ghost);
    w.classList.add('hp-dragging'); w.style.width=rect.width+'px'; w.style.left=(rect.left-board.getBoundingClientRect().left)+'px'; w.style.top=(rect.top-board.getBoundingClientRect().top)+'px';
    const onMove=e=>{ const br=board.getBoundingClientRect(),cols=colsNow(),gap=12,step=(br.width+gap)/cols;
      const span=Math.min(cols,state.span[id]||4);
      const maxX=Math.max(0,br.width-(span*step-gap));
      const x=Math.max(0,Math.min(maxX,e.clientX-br.left-gx)),y=Math.max(0,e.clientY-br.top-gy);
      w.style.left=x+'px'; w.style.top=y+'px';
      if (cols > 1 && span < cols) state.col[id]=Math.max(0,Math.min(4-(state.span[id]||4),Math.round(x/step)*(4/cols))); /* HP_COL_FIX_V2: preserve desktop column when a medium/mobile card spans the whole visible grid */
      state.pos=state.pos||{}; state.pos[id]={x:Math.max(0,Math.min(1,x/br.width)),y:Math.max(0,y)}; /* V9 no track snap */
      const px=e.clientX-br.left,py=e.clientY-br.top; let target=null,after=false;
      wraps().forEach(c=>{ if(c===w||state.hidden[c.dataset.cardId])return; const r=lastRects[c.dataset.cardId]; if(!r)return;
        const rx=r.c*step,rw=r.w*step-gap;
        if(px>=rx&&px<=rx+rw&&py>=r.top&&py<=r.top+r.h){target=c;after=py>r.top+r.h/2;} });
      if(target){ const list=wraps(),from=list.indexOf(w); board.removeChild(w);
        const ref=after?target.nextSibling:target; board.insertBefore(w,ref); syncOrder(); }
      applyLayout(); const r=lastRects[id];
      if(r){ghost.style.left=(r.c*step)+'px';ghost.style.top=r.top+'px';ghost.style.width=(r.w*step-gap)+'px';ghost.style.height=r.h+'px';}
      if(e.clientY<64)window.scrollBy(0,-8); else if(e.clientY>window.innerHeight-64)window.scrollBy(0,8);
    };
    const onUp=()=>{ document.removeEventListener('pointermove',onMove);document.removeEventListener('pointerup',onUp);document.removeEventListener('pointercancel',onUp);
      ghost.remove(); dragId=null; w.classList.remove('hp-dragging'); syncOrder(); applyLayout(); };
    document.addEventListener('pointermove',onMove);document.addEventListener('pointerup',onUp);document.addEventListener('pointercancel',onUp);
  }

  function subId(n){ if(n.dataset.hpSubId)return n.dataset.hpSubId;
    const base=n.dataset.name||n.id||((n.querySelector('.cbi-value-title')||n).textContent||'').trim().slice(0,40);
    let h=0; for(let i=0;i<base.length;i++)h=(h*31+base.charCodeAt(i))>>>0;
    n.dataset.hpSubId='s'+h.toString(36); return n.dataset.hpSubId; }
  function subParentKey(n, legacy){
    const w=n.closest('.hp-cardwrap'), parent=n.parentElement, base=(w?w.dataset.cardId:'root')+'/'+(parent?parent.className:'');
    if(legacy || !parent)return base;
    const parts=[];let p=parent;
    while(p && p!==w && p!==root){
      const siblings=p.parentElement?Array.from(p.parentElement.children).filter(x=>x.tagName===p.tagName):[];
      parts.push(p.tagName.toLowerCase()+':'+(p.id||p.dataset.tab||p.dataset.sectionId||siblings.indexOf(p)));
      p=p.parentElement;
    }
    return base+'/'+parts.reverse().join('/');
  }
  function subGroups(){
    const groups=new Map();root.querySelectorAll('.hp-subdrag').forEach(n=>{if(!groups.has(n.parentElement))groups.set(n.parentElement,[]);groups.get(n.parentElement).push(n);});return groups;
  }
  function saveSub(){try{
    const map={};subGroups().forEach(nodes=>{if(nodes.length)map[subParentKey(nodes[0])]=nodes.map(subId);});
    localStorage.setItem('hp-sub-order-v5',JSON.stringify(map));
  }catch(e){}}
  function restoreSub(){try{
    const map=JSON.parse(localStorage.getItem('hp-sub-order-v5')||'{}'), groups=subGroups(), counts={};
    groups.forEach(nodes=>{if(nodes.length){const k=subParentKey(nodes[0],true);counts[k]=(counts[k]||0)+1;}});
    groups.forEach((nodes,parent)=>{if(nodes.length<2)return;
      const key=subParentKey(nodes[0]),old=subParentKey(nodes[0],true),order=map[key] || (counts[old]===1?map[old]:null);
      if(!Array.isArray(order))return;
      const arranged=[];order.forEach(id=>{const n=nodes.find(x=>subId(x)===id && !arranged.includes(x));if(n)arranged.push(n);});
      nodes.forEach(n=>{if(!arranged.includes(n))arranged.push(n);});
      if(arranged.every((n,i)=>n===nodes[i]))return;
      const markers=nodes.map(()=>document.createComment('hp-order'));
      nodes.forEach((n,i)=>parent.replaceChild(markers[i],n));
      markers.forEach((m,i)=>parent.replaceChild(arranged[i],m));
    });
  }catch(e){}}
  function subDrag(node){ /* small cards/capsules: drag within flex group, placeholder auto-splices */
    if(node.dataset.hpSub)return; node.dataset.hpSub='1'; node.classList.add('hp-subdrag');
    node.addEventListener('pointerdown',ev=>{ if(!editing||(ev.button!=null&&ev.button!==0))return;
      const control=ev.target.closest('input,select,textarea,a,button,.cbi-dropdown,[role=button],[role=combobox]');
      if(control && control!==node)return;
      ev.preventDefault(); ev.stopPropagation(); const originalParent=node.parentElement, originalNext=node.nextSibling;
      const originalNodes=Array.from(originalParent.children).filter(n=>n.classList.contains('hp-subdrag'));
      const markers=originalNodes.map(n=>{const m=document.createComment('hp-order-slot'); originalParent.insertBefore(m,n); return m;});
      const r=node.getBoundingClientRect(),ph=el('div','hp-sub-ph');
      ph.style.width=r.width+'px';ph.style.height=r.height+'px'; node.parentElement.insertBefore(ph,node);
      const dx=ev.clientX-r.left,dy=ev.clientY-r.top;
      Object.assign(node.style,{position:'fixed',left:r.left+'px',top:r.top+'px',width:r.width+'px',zIndex:10001,pointerEvents:'none'});
      const mv=e=>{node.style.left=(e.clientX-dx)+'px';node.style.top=(e.clientY-dy)+'px';
        const under=document.elementFromPoint(e.clientX,e.clientY);
        const t=under&&under.closest?under.closest('.hp-subdrag'):null;
        if(t&&t!==node&&t.parentElement===ph.parentElement){const tr=t.getBoundingClientRect();
          const after=e.clientX>tr.left+tr.width/2||e.clientY>tr.top+tr.height/2;
          t.parentElement.insertBefore(ph,after?t.nextSibling:t);} };
      const up=(e)=>{document.removeEventListener('pointermove',mv);document.removeEventListener('pointerup',up);document.removeEventListener('pointercancel',up);
        if(e.type==='pointercancel' && originalParent.isConnected) originalParent.insertBefore(node,originalNext && originalNext.parentNode===originalParent?originalNext:null); else ph.parentElement.insertBefore(node,ph);ph.remove();
        const ordered=e.type==='pointercancel' ? originalNodes : Array.from(originalParent.children).filter(n=>originalNodes.includes(n));
        ordered.forEach(n=>n.remove()); markers.forEach((m,i)=>{if(ordered[i])m.replaceWith(ordered[i]);else m.remove();});
        ['position','left','top','width','zIndex','pointerEvents'].forEach(k=>node.style[k]=''); applyLayout();};
      document.addEventListener('pointermove',mv);document.addEventListener('pointerup',up);document.addEventListener('pointercancel',up); });
  }
  function tabKeysOf(node){ /* outermost [data-tab] panel = the main tab this row came from */
    let pn=node&&node.closest?node.closest('[data-tab]'):null,last=null;
    while(pn){ last=pn; pn=pn.parentElement?pn.parentElement.closest('[data-tab]'):null; }
    return last?[last.dataset.tab||'',last.dataset.tabTitle||'']:['','']; }
  function tabLiKey(li,menu){ const a=li.querySelector(':scope > a');
    const k=(a&&a.dataset&&(a.dataset.tab||a.dataset.tabTitle))||li.dataset.tab||li.dataset.tabTitle||'';
    if(k)return k;
    const c=menu._hpContainer; if(!c)return '';
    const panels=Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).filter(x=>!(x.parentElement&&x.parentElement.closest('[data-tab]')));
    const lis=Array.prototype.slice.call(menu.querySelectorAll(':scope > li'));
    const pn=panels[lis.indexOf(li)]; return pn?(pn.dataset.tab||pn.dataset.tabTitle||''):''; }
  function selectTab(menu,key,apply){ tabSel=key; root.__hpActiveTab=key; try { sessionStorage.setItem(TABKEY,key); } catch(e) {}
    Array.prototype.slice.call(menu.querySelectorAll(':scope > li')).forEach(li=>{
      const on=tabLiKey(li,menu)===key;
      li.classList.toggle('cbi-tab',on); li.classList.toggle('active',on); li.classList.toggle('cbi-tab-disabled',!on); });
    const c=menu._hpContainer;
    if(c)Array.prototype.slice.call(c.querySelectorAll('[data-tab]')).forEach(pn=>{
      if(pn.parentElement&&pn.parentElement.closest('[data-tab]'))return;
      const on=pn.dataset.tab===key||pn.dataset.tabTitle===key;
      const was=pn.getAttribute('data-tab-active')==='true';
      pn.setAttribute('data-tab-active',on?'true':'false'); pn.style.display=on?'':'none';
      if(on&&!was)pn.dispatchEvent(new CustomEvent('cbi-tab-active',{detail:{tab:pn.dataset.tab}})); });
    if(apply!==false)applyLayout(); }
  function bindTabMenu(){ /* V31: tab bar lives outside the board, board never covers/intercepts it */
    const menu=root.querySelector('.cbi-section-node-tabbed ul.cbi-tabmenu, .cbi-section ul.cbi-tabmenu, ul.cbi-tabmenu');
    if(!menu)return; tabMenuEl=menu;
    if(!menu._hpContainer)menu._hpContainer=menu.closest('.cbi-section-node-tabbed,.cbi-section')||menu.parentElement;
    if(board.parentElement&&menu.nextSibling!==board)board.parentElement.insertBefore(menu,board);
    menu.classList.add('hp-tabbar');
    if(!menu.dataset.hpTabBound){ menu.dataset.hpTabBound='1';
      menu.addEventListener('click',ev=>{ const li=ev.target.closest?ev.target.closest('li'):null;
        if(!li||!menu.contains(li))return; const key=tabLiKey(li,menu); if(!key)return;
        ev.preventDefault(); selectTab(menu,key); }); }
    const lis=Array.prototype.slice.call(menu.querySelectorAll(':scope > li'));
    const wanted=tabSel&&lis.find(li=>tabLiKey(li,menu)===tabSel);
    const cur=wanted||lis.find(li=>li.classList.contains('cbi-tab')||li.classList.contains('active'))||lis[0];
    if(cur)selectTab(menu,tabLiKey(cur,menu),false); }
  function nestedKey(menu){
    const group=menu.nextElementSibling;
    if(!group||!group.querySelector('[data-tab]'))return '';
    const sec=group.getAttribute('data-section-id')||group.id||'';
    return sec+'|'+Array.from(menu.querySelectorAll(':scope > li[data-tab]')).map(li=>li.dataset.tab).join(',');
  }
  const NESTKEY='hp-client-subtabs:'+location.pathname;
  if(!root.__hpNestedTabs){try{root.__hpNestedTabs=JSON.parse(sessionStorage.getItem(NESTKEY)||'{}')}catch(e){root.__hpNestedTabs={}}}
  if(!root.__hpNestedTabCapture){root.__hpNestedTabCapture=true;root.addEventListener('click',ev=>{
    const li=ev.target.closest&&ev.target.closest('.cbi-tabmenu:not(.hp-tabbar)>li[data-tab]');
    if(!li||!root.contains(li))return;
    const k=nestedKey(li.parentElement);if(!k)return;root.__hpNestedTabs[k]=li.dataset.tab;
    try{sessionStorage.setItem(NESTKEY,JSON.stringify(root.__hpNestedTabs))}catch(e){}
  },true)}
  function restoreNested(){root.querySelectorAll('.cbi-tabmenu:not(.hp-tabbar)').forEach(menu=>{
    const k=nestedKey(menu),want=k&&root.__hpNestedTabs[k];if(!want)return;
    const li=Array.from(menu.querySelectorAll(':scope > li[data-tab]')).find(n=>n.dataset.tab===want);
    if(li&&!li.classList.contains('cbi-tab')){const link=li.querySelector(':scope > a');if(link)link.click()}
  })}
  function wrapCard(node, id, name, tab, tabTitle) {
    const w = el('div', 'hp-cardwrap'); w.dataset.cardId = id; w.dataset.hpTab = tab || ''; w.dataset.hpTabTitle = tabTitle || ''; /* V31 */
    const section = node.closest('[data-section-id]'); if (section) w.dataset.sectionId = section.dataset.sectionId;
    const bar = el('div', 'hp-cardbar');
    const handle = el('button', 'hp-drag', '⠿ 拖动');
    handle.title = '按住拖动排序';
    handle.addEventListener('pointerdown', ev => startDrag(ev, w));
    const up = el('button', null, '↑'); up.title = '上移';
    const down = el('button', null, '↓'); down.title = '下移';
    const narrower = el('button', null, '宽−');
    const wider = el('button', null, '宽＋');
    const widthVal = el('span', 'hp-widthval', '宽 4/4');
    const hide = el('button', 'hp-hidebtn', '隐藏');
    up.addEventListener('click', ev => { ev.preventDefault(); move(w, -1); });
    down.addEventListener('click', ev => { ev.preventDefault(); move(w, 1); });
    narrower.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.max(1, (state.span[id] || 4) - 1); applyLayout(); });
    wider.addEventListener('click', ev => { ev.preventDefault(); state.span[id] = Math.min(4, (state.span[id] || 4) + 1); applyLayout(); });
    hide.addEventListener('click', ev => { ev.preventDefault(); if (state.hidden[id]) delete state.hidden[id]; else state.hidden[id] = 1; applyLayout(); });
    bar.append(handle, el('span', 'hp-cardname', name), up, down, narrower, widthVal, wider, hide);
    w.appendChild(bar);
    board.appendChild(w);
    w.appendChild(node);
    if (sizeObserver) sizeObserver.observe(node);
    return w;
  }
  function pageFixes() {
    /* DNS 行左对齐 + 海外 DNS 为空提示 */
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      const name = row.dataset.name || '';
      if (name !== 'dns_server' && name !== 'china_dns_server') return;
      row.classList.add('hp-dns-row');
      const field = row.querySelector('.cbi-value-field');
      if (!field || field.querySelector('.hp-dns-warn')) return;
      const items = field.querySelectorAll('.cbi-dynlist > .item, input[type="hidden"][value]');
      const has = Array.prototype.some.call(items, n => (n.value || n.textContent || '').trim());
      if (!has) field.appendChild(el('span', 'hp-dns-warn', (name === 'dns_server' ? '海外 DNS 为空' : '国内 DNS 为空') + '：保存前请选一个，或重装层脚本自动补默认'));
    });

  }
  function collapseDefaultOff() {
    pageFixes();
    /* OpenVPN 测速组 1/2/3 关着时，整组行收起只留开关行+展开箭头 */
    [1, 2, 3].forEach(i => {
      const onRow = root.querySelector('.cbi-value[data-name="hp_ovpn_g' + i + '_on"]');
      if (!onRow) return;
      const cb = onRow.querySelector('input[type="checkbox"]');
      const rows = Array.prototype.slice.call(root.querySelectorAll('.cbi-value[data-name^="hp_ovpn_g' + i + '_"]')).filter(r => r !== onRow);
      const apply = () => { const off = cb && !cb.checked; rows.forEach(r => { r.style.display = off && !onRow.dataset.hpExpanded ? 'none' : ''; }); };
      if (!onRow.dataset.hpCollapse) {
        onRow.dataset.hpCollapse = '1';
        const titleEl = onRow.querySelector('.cbi-value-field') || onRow.querySelector('.cbi-value-title') || onRow;
        const btn = el('button', 'hp-collapse-btn', '▸ 展开');
        btn.addEventListener('click', ev => { ev.preventDefault(); onRow.dataset.hpExpanded = onRow.dataset.hpExpanded ? '' : '1'; btn.textContent = onRow.dataset.hpExpanded ? '▾ 收起' : '▸ 展开'; apply(); });
        titleEl.appendChild(btn);
        if (cb) cb.addEventListener('change', apply);
      }
      apply();
    });
    root.querySelectorAll('.cbi-value[data-name]').forEach(row => {
      if (row.dataset.hpCollapse) return;
      const name = row.dataset.name || '';
      const cb = row.querySelector('input[type="checkbox"]');
      if (!cb || cb.checked) return;
      const text = row.textContent || '';
      if (name !== 'hp_ovpn_refill' && name !== 'hp_ovpn_groups' && text.indexOf('默认关') < 0) return;
      row.dataset.hpCollapse = '1';
      row.classList.add('hp-collapsed');
      const titleEl = row.querySelector('.cbi-value-field') || row.querySelector('.cbi-value-title') || row;
      const btn = el('button', 'hp-collapse-btn', '▸ 展开');
      btn.addEventListener('click', ev => {
        ev.preventDefault();
        const on = row.classList.toggle('hp-collapsed');
        btn.textContent = on ? '▸ 展开' : '▾ 收起';
      });
      titleEl.appendChild(btn);
      cb.addEventListener('change', () => {
        if (cb.checked) { row.classList.remove('hp-collapsed'); btn.textContent = '▾ 收起'; }
      });
    });
  }
  function collect() {
    if (!root.contains(board)) return;
    root.querySelectorAll('*').forEach(e=>{if(e.children.length===0&&/vundefined/.test(e.textContent||''))e.textContent=e.textContent.replace(/vundefined/g,'未安装/未检测');});
    /* HP_REBUILD_V13 collect mainfront/headline even in editing */
    collapseDefaultOff();
    /* HP_REBUILD_V2: status + theme toggle move into headline card (movable, first) */
    const hl0 = root.querySelector('#hp-headline');
    if (hl0) ['#status_bar', '#hp-mode-toggle'].forEach(sel => {
      const n = root.querySelector(sel);
      if (n && !hl0.contains(n)) hl0.appendChild(n);
    });
    /* HP_REBUILD_V2: OpenVPN four rows = independent sub-card inside its tab */
    if (!root.querySelector('.hp-ovpn-card')) {
      const names = ['hp_ovpn_auto_interval', 'hp_ovpn_auto_tolerance', 'hp_ovpn_relay', 'hp_ovpn_front_exclude'];
      const rows = names.map(n => root.querySelector('.cbi-value[data-name="' + n + '"]')).filter(Boolean);
      if (rows.length && rows[0].parentElement) {
        const card = el('div', 'hp-ovpn-card');
        card.appendChild(el('h4', null, 'OpenVPN · VPN 独立组'));
        rows[0].parentElement.insertBefore(card, rows[0]);
        const section = rows[0].closest('[data-section-id]'); const tab = tabKeysOf(rows[0])[0];
        rows.forEach(r => { const rs = r.closest('[data-section-id]');
          if ((rs ? rs.dataset.sectionId : '') === (section ? section.dataset.sectionId : '') && tabKeysOf(r)[0] === tab) card.appendChild(r); });
      }
    }
    /* HP_REBUILD_V22: OpenVPN/VPN = ONE independent group card, fully separate from
       main node and routing groups. Sweep EVERY VPN row: hp_ovpn_* (auto/refill/groups
       1-3 on/name/sub/kw/bak), tunnel rows hp_front_ and hp_tunnel_ (front interval,
       tunnel fail count, cap) and any row titled OpenVPN/隧道/测速组 N. Runs even after
       the card entered the board so late-rendered rows still join the same card. */
    (function ovpnGroup() {
      const card = root.querySelector('.hp-ovpn-card');
      if (!card) return;
      const cardSection = card.closest('[data-section-id]') || card.closest('.hp-cardwrap[data-section-id]');
      const cardSectionId = cardSection && cardSection.dataset.sectionId;
      const cardTab = card.closest('.hp-cardwrap') ? card.closest('.hp-cardwrap').dataset.hpTab : tabKeysOf(card)[0];
      const h = card.querySelector(':scope > h4');
      if (h) h.textContent = 'OpenVPN · VPN 独立组';
      const isVpn = row => {
        const nm = row.dataset.name || '';
        if (/^(hp_ovpn_|hp_front_|hp_tunnel_|_hp_ovpn_)/.test(nm)) return true;
        const t = row.querySelector('.cbi-value-title');
        const title = ((t ? t.textContent : '') || '').replace(/▸ 展开|▾ 收起/g, '').trim();
        return /OpenVPN|隧道节点|隧道前置/.test(title) || /^测速组 [1-3][：:]/.test(title) || /^多个 OpenVPN/.test(title);
      };
      root.querySelectorAll('.cbi-section .cbi-value').forEach(row => {
        if (row.closest('.modal,.hp-ovpn-card,.hp-us,table') || row.querySelector('.cbi-section,table,[data-tab]') || (row.parentElement && row.parentElement.closest('.cbi-value'))) return;
        if (!isVpn(row)) return;
        const section = row.closest('[data-section-id]'); const tab = row.closest('.hp-cardwrap') ? row.closest('.hp-cardwrap').dataset.hpTab : tabKeysOf(row)[0];
        if ((section && section.dataset.sectionId || '') !== (cardSectionId || '') || (tab || '') !== (cardTab || '')) return;
        const wrap = row.closest('#hp-cardboard .hp-cardwrap');
        card.appendChild(row);
        if (wrap && !wrap.querySelector('.cbi-value')) wrap.remove(); /* late row had own fn card: drop empty shell */
      });
    })();
    /* HP_REBUILD_V21: routing functional groups = own cards. Tabbed form rows live inside
       .cbi-section-node, which V19 excluded, so the whole routing group never split. */
    (function groupify() {
      const GROUPS = [
        { id: 'grp-route', name: '路由方式组', re: /^(routing_port|proxy_mode|bypass_china|reject_quic|ipv6_support|ipv6|clash_panel.*|hp_clash.*)$/, tre: /^(路由端口|代理模式|绕过中国流量|拒绝非大陆 QUIC|IPv6 支持|Clash 面板.*)$/ },
        { id: 'grp-test', name: '自动测速组', re: /(^|_)urltest_(interval|tolerance|idle_timeout)$/, tre: /^(测试间隔|测试容差)$/ },
        { id: 'grp-failover', name: '故障转移组', re: /(^|_)(urltest_failover|fallback_nodes|blacklist_timeout)$/, tre: /^(Failover 模式|故障转移节点|黑名单超时)$/ },
        { id: 'grp-balance', name: '负载均衡组', re: /(^|_)balancer_(nodes|strategy)$/, tre: /^(负载均衡节点|策略)$/ }
      ];
      const rows = Array.prototype.slice.call(root.querySelectorAll('.cbi-section .cbi-value')).filter(row =>
        !row.closest('#hp-cardboard,.modal,#hp-mainfront,.hp-ovpn-card,.hp-grp-card,.hp-netq,.hp-score,.hp-us,table') && !row.querySelector('.cbi-section,table,[data-tab]') && !(row.parentElement && row.parentElement.closest('.cbi-value')));
      const bucket = {}; let lastGrp = null, lastScope = null;
      rows.forEach(row => {
        const t = row.querySelector('.cbi-value-title');
        const title = ((t ? t.textContent : '') || '').replace(/▸ 展开|▾ 收起/g, '').trim();
        const nm = row.dataset.name || '';
        const sec = row.closest('[data-section-id]'); const tab = tabKeysOf(row)[0];
        const scope = (sec ? sec.dataset.sectionId : '') + '|' + tab;
        let g = GROUPS.find(x => x.re.test(nm) || x.tre.test(title));
        if (!g && (/interrupt/.test(nm) || title === '中断现有连接') && lastGrp && scope === lastScope) g = lastGrp;
        if (!g) return;
        lastGrp = g; lastScope = scope;
        const key = g.id + '|' + scope;
        (bucket[key] = bucket[key] || { g, rows: [], scope }).rows.push(row);
      });
      Object.keys(bucket).forEach(key => {
        const b = bucket[key], id = b.g.id;
        let card = Array.from(root.querySelectorAll('.hp-grp-card[data-grp]')).find(c => c.dataset.grp === id && c.dataset.hpScope === b.scope);
        if (card && card.closest('#hp-cardboard')) return;
        if (!card) {
          card = el('div', 'hp-grp-card'); card.dataset.grp = id; card.dataset.hpScope = b.scope;
          card.appendChild(el('h4', null, b.g.name));
          if (b.rows[0].parentElement) b.rows[0].parentElement.insertBefore(card, b.rows[0]);
        }
        b.rows.forEach(r => card.appendChild(r));
      });
    })();
    const actions = root.querySelector('.cbi-page-actions');
    if (actions && root.lastElementChild !== actions) root.appendChild(actions);
    if (applying) return;
    const found = [];
    const add = (node, id, name, rank, tabOverride) => { if (!node) return;
      const owner = node.closest('#hp-cardboard .hp-cardwrap');
      if (owner && (!(id === 'netq' || id === 'score') || owner.dataset.cardId === id)) return;
      const tk=tabOverride?[tabOverride,'']:tabKeysOf(node);
      found.push({ node, id, name, rank, tab: tk[0], tabTitle: tk[1] }); };
    add(root.querySelector('#hp-headline'), 'headline', '片头 · 状态与主题', -1);
    add(root.querySelector('#hp-mainfront'), 'mainfront', '主要开关', 0);
    add(root.querySelector('.hp-netq'), 'netq', '网络质量测速', 1);
    add(root.querySelector('.hp-score'), 'score', '综合评分排行', 2);
    [['grp-route','路由方式组',5],['grp-test','自动测速组',6],['grp-failover','故障转移组',7],['grp-balance','负载均衡组',8]].forEach(a => {
      root.querySelectorAll('.hp-grp-card[data-grp="' + a[0] + '"]').forEach((card, i) => add(card, i ? a[0] + '-' + sid(card.dataset.hpScope) : a[0], a[1], a[2]));
      if (!state.span[a[0]]) state.span[a[0]] = 2; /* V21 group half width, pack auto-join */
    });
    add(root.querySelector('.hp-ovpn-card'), 'ovpn', 'OpenVPN · VPN 独立组', 9); if(!state.span.ovpn)state.span.ovpn=2; /* V22 VPN whole group full width default, resizable */
    if (!state.span.headline) state.span.headline=4; if (!state.span.mainfront) state.span.mainfront=4;
    if (!state.span.score) state.span.score = 2; /* V13 default half, pack fills beside headline */
    if (!state.span.netq) state.span.netq = 2; /* V13 netq+score side by side, no hole */
    /* HP_REBUILD_V21: remaining function rows = own cards; tabbed rows are inside
       .cbi-section-node so it must NOT be excluded (that kept routing whole in V19/V20) */
    let fnN = 0;
    root.querySelectorAll('.cbi-section .cbi-value').forEach(row => {
      if (row.closest('#hp-cardboard,.modal,#hp-mainfront,.hp-ovpn-card,.hp-grp-card,.hp-netq,.hp-score,.hp-us,table')) return;
      if (row.querySelector('.cbi-section,table,[data-tab]') || (row.parentElement && row.parentElement.closest('.cbi-value'))) return;
      /* VPN rows from another section/tab remain separate rather than being silently dropped. */
      const t = row.querySelector('.cbi-value-title');
      const nm = ((t ? t.textContent : '') || row.dataset.name || '功能').replace(/▸ 展开|▾ 收起/g, '').trim().slice(0, 28) || '功能';
      const fid = 'fn-' + sid(row.dataset.name || nm);
      fnN++;
      add(row, fid, nm, 20 + fnN);
      if (!state.span[fid]) state.span[fid] = (row.dataset.name === 'main_urltest_nodes' || row.querySelector('textarea')) ? 4 : 2;
    });
    let secN = 0;
    root.querySelectorAll('.cbi-section').forEach(sec => {
      if (sec.closest('#hp-cardboard,#hp-headline,#hp-mainfront,.modal')) return;
      if (sec.closest('[data-tab]') && !sec.querySelector(':scope > ul.cbi-tabmenu')) return;
      if (sec.parentElement && sec.parentElement.closest('.cbi-section')) return;
      if (!sec.querySelector('.cbi-section-node, table')) {
        if (sec.textContent.trim() || sec.querySelector('input,select,textarea,button')) add(sec, 'sec-' + sid(sec.id || 'content'), '状态或设置', 10);
        return;
      }
      if (sec.querySelector(':scope > ul.cbi-tabmenu') || sec.classList.contains('cbi-section-node-tabbed')) {
        add(sec, 'form', '规则表格', 10, '__form__'); if (!state.span.form) state.span.form = 4; return; /* V31 form card shows only on tabs with leftover table/controls */
      }
      const h = sec.querySelector(':scope > h3, :scope > legend');
      const name = h ? (h.textContent || '').trim().slice(0, 24) : '';
      secN++;
      let nm = name;
      if (!nm) { const t = sec.querySelector('.cbi-tabmenu > li > a, .cbi-value-title'); nm = t ? (t.textContent || '').trim().slice(0, 24) : ''; }
      const sidv='sec-' + sid(sec.id || nm || ('s' + secN)); add(sec, sidv, nm || ('设置分区 ' + secN), 10 + secN); if(!state.span[sidv])state.span[sidv]=4; if(state.col[sidv]==null)state.col[sidv]=0; /* V17 section full width no left blank */
    });
    found.sort((a, b) => a.rank - b.rank);
    let changed = false;
    const used = {};
    wraps().forEach(w => { used[w.dataset.cardId] = 1; });
    found.forEach(f => {
      let id = f.id, n = 2;
      while (used[id]) id = f.id + '-' + (n++);
      used[id] = 1;
      wrapCard(f.node, id, f.name, f.tab, f.tabTitle);
      if (defaults.indexOf(id) < 0) defaults.push(id);
      changed = true;
    });
    /* HP_REBUILD_V5 subdivide: tab panels + OpenVPN as own cards; capsules sub-drag */
    bindTabMenu(); /* HP_REBUILD_V31 tab bar out of board + click switching */
    root.querySelectorAll('#hp-mainfront .hp-front-row, #hp-mainfront .hp-main-card, .hp-ovpn-card .cbi-value, .hp-grp-card .cbi-value, .cbi-dynlist > .item, .hp-netq-card, .hp-score-row, .hp-main-card, .cbi-section > h3, .cbi-section-node').forEach(subDrag); if (!editing) restoreSub(); /* Restore only outside editing */
    if (true) { /* HP_REBUILD_V5 always repack */
      const rankOf = (id) => id === 'headline' ? -5 : id === 'mainfront' ? -4 : id === 'fn-enabled' ? -3 : id === 'fn-main-node' ? -2 : id === 'fn-routing-mode' ? -1 : id === 'netq' ? 1 : id === 'score' ? 2 : 10 + defaults.indexOf(id);
      defaults.sort((a, b) => rankOf(a) - rankOf(b));
      applyLayout();
    }
  }
  function setEditing(on) {
    editing = on;
    board.classList.toggle('editing', on);
    btnEdit.style.display = on ? 'none' : '';
    btnDone.style.display = on ? '' : 'none';
    btnCancel.style.display = on ? '' : 'none';
    btnReset.style.display = on ? '' : 'none';
    refreshBars(); applyLayout();
  }
  btnEdit.addEventListener('click', ev => {
    ev.preventDefault(); collect(); snapshot = clone(state); syncOrder(); snapshot.order = state.order.slice();
    subSnapshot = subGroups();
    setEditing(true);
    status.textContent = '每个功能组独立卡片全可拖，宽−/宽＋缩放，自动接合，点「完成并保存」存到' + saveWhere;
  });
  btnCancel.addEventListener('click', ev => {
    ev.preventDefault();
    if (snapshot) { state = clone(snapshot); }
    if (subSnapshot) subSnapshot.forEach((nodes, parent) => {
      const wanted = nodes.filter(n => n.parentElement === parent);
      const current = Array.from(parent.children).filter(n => wanted.includes(n));
      const positions = current.map(n => { const m = document.createComment('hp-order'); parent.replaceChild(m, n); return m; });
      positions.forEach((m, i) => parent.replaceChild(wanted[i], m));
    });
    setEditing(false); applyLayout(); status.textContent = '已取消，未保存改动';
  });
  btnReset.addEventListener('click', ev => {
    ev.preventDefault();
    state = { order: defaults.slice(), hidden: {}, span: {}, col: {}, pos: {} };
    snapshot = clone(state); applyLayout();
    fs.exec(SCRIPT, ['reset']).then(r => { if (!r || r.code !== 0) throw new Error('reset failed');
      try { localStorage.removeItem(LSKEY); } catch (e) {}
      saveWhere = '路由器'; status.textContent = '已复位为默认排版（布局存路由器）'; })
      .catch(() => { let stored = false; try { localStorage.setItem(LSKEY, serialize()); stored = true; } catch (e) {}
        saveWhere = '浏览器'; status.textContent = stored ? '路由器复位失败，默认排版已存当前浏览器' : '复位未能保存，路由器和浏览器均不可用'; });
  });
  btnDone.addEventListener('click', ev => {
    ev.preventDefault(); syncOrder(); saveSub();
    const data = serialize();
    fs.exec(SCRIPT, ['set', data]).then(r => { if (!r || r.code !== 0) throw new Error('save failed');
      saveWhere = '路由器';
      try { localStorage.removeItem(LSKEY); } catch (e) {}
      setEditing(false); status.textContent = '布局已保存到路由器，刷新和换浏览器都保持';
    }).catch(() => {
      saveWhere = '浏览器';
      let stored = false; try { localStorage.setItem(LSKEY, data); stored = true; } catch (e) {}
      setEditing(false); status.textContent = stored ? '路由器保存失败，布局已存当前浏览器' : '布局保存失败，路由器和浏览器均不可用';
    });
  });
  collect();
  restoreNested();
  fs.exec(SCRIPT, ['get']).then(r => {
    if (!r || r.code !== 0) throw new Error('load failed');
    const data = String(r.stdout || '').trim();
    let ls = ''; try { ls = localStorage.getItem(LSKEY) || ''; } catch (e) {}
    if (!editing && ls) { state = parse(ls); saveWhere = '浏览器'; }
    else if (!editing && data) { state = parse(data); saveWhere = '路由器'; }
    collect(); applyLayout();
  }).catch(() => {
    try { const ls = localStorage.getItem(LSKEY); if (!editing && ls) { state = parse(ls); saveWhere = '浏览器'; } } catch (e) {}
    collect(); applyLayout();
  });
  let collectQ = false;
  const collectSoon = () => {
    if (collectQ) return; collectQ = true;
    setTimeout(() => { collectQ = false; try { collect(); } catch (e) {} }, 150);
  };
  let rootObserver = null, depObserver = null;
  const onResize = () => { if (!editing && root.contains(board)) applyLayout(); };
  if (window.MutationObserver) {
    rootObserver = new MutationObserver(records => {
      if (!root.contains(board)) {
        rootObserver.disconnect(); if (depObserver) depObserver.disconnect();
        if (sizeObserver) sizeObserver.disconnect(); window.removeEventListener('resize', onResize);
        const extras = [board.querySelector('.hp-netq'), board.querySelector('.hp-score')].filter(Boolean);
        for (const r of records) for (const n of r.removedNodes || []) {
          if (n.nodeType === 1 && n.tagName === 'STYLE' && /\.hp-score/.test(n.textContent || '')) root.appendChild(n);
        }
        extras.forEach(n => root.appendChild(n));
        attach(root); return;
      }
      if (applying) return; /* V13 late mainfront collect */
      for (const r of records) {
        if (r.target && r.target.closest && r.target.closest('#hp-cardboard,#hp-cards-toolbar')) continue;
        for (const n of r.addedNodes || []) {
          if (n.nodeType === 1 && n.id !== 'hp-cardboard' && !(n.closest && n.closest('#hp-cardboard')) &&
              ((n.matches && n.matches('#hp-mainfront,.hp-netq,.hp-score,.cbi-section,.cbi-value')) ||
               (n.querySelector && n.querySelector('#hp-mainfront,.hp-netq,.hp-score,.cbi-section,.cbi-value')))) { collectSoon(); return; }
        }
      }
    });
    rootObserver.observe(root, { childList: true, subtree: true });
  }
  [100,400,1200,3000,6000].forEach(t => setTimeout(collectSoon, t)); /* HP_REBUILD_V15 late mainfront force collect */
  if (window.MutationObserver) {
    let depTimer = null;
    depObserver = new MutationObserver(records => { if (!records.some(r => r.target.matches && r.target.matches('.cbi-value,.hp-urltest-selector'))) return;
      if (!depTimer) depTimer = setTimeout(() => { depTimer = null; applyLayout(); }, 50);
    }); depObserver.observe(board, {subtree:true,attributes:true,attributeFilter:['class','style']});
  }
  window.addEventListener('resize', onResize);
}
return baseclass.extend({ attach: attach });
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-fastdeps.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require form';
'require dom';
'require ui';
'require rpc';
'require request';
const M = form.Map.prototype;
if (!M.__hpFastDeps) {
	M.__hpFastDeps = true;
	const origFind = M.findElements, origCheck = M.checkDepends;
	const ATTRS = { 'data-field': 1, 'data-section-id': 1, 'id': 1 };

	M.findElements = function(...args) {
		const idx = this.__hpIdx;
		if (idx && args.length == 2 && ATTRS[args[0]] && (args[0] != 'id' || String(args[1]).indexOf('cbid.') == 0))
			return idx[args[0]].get(String(args[1])) || [];
		return origFind.apply(this, args);
	};

	M.checkDepends = function(ev, n) {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function')
			return origCheck.call(this, ev, n);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a in ATTRS) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origCheck.call(this, ev, n); }
		finally { this.__hpIdx = null; }
	};
}

if (!M.__hpFastDepsV2) {
M.__hpFastDepsV2 = true;
const origLookup = M.lookupOption;
M.lookupOption = function(name, section_id, config_name) {
		const idx = this.__hpIdx;
		if (!idx || typeof name != 'string') return origLookup.call(this, name, section_id, config_name);
		/* 与原版相同的结果，只是不用 String.format，并直接查索引 */
		const id = (name.indexOf('.') > -1) ? 'cbid.' + name : 'cbid.' + (config_name == null ? this.config : config_name) + '.' + section_id + '.' + name;
		const lk = idx.lk || (idx.lk = new Map());
		if (lk.has(id)) return lk.get(id);
		const list = idx['data-field'].get(id);
		const elem = list ? list[0] : null;
		const inst = elem ? dom.findClassInstance(elem) : null;
		const r = (inst instanceof form.AbstractValue) ? [ inst, id.split(/\./)[2] ] : null;
		lk.set(id, r);
		return r;
	};
const AV = form.AbstractValue && form.AbstractValue.prototype;
if (AV && typeof AV.cbid == 'function') {
		const origCbid = AV.cbid;
		AV.cbid = function(section_id) {
			if (section_id == null || section_id === '') return origCbid.call(this, section_id);
			const cfg = this.uciconfig || (this.section && this.section.uciconfig) || (this.map && this.map.config);
			let c = this.__hpCbidC;
			if (!c || c.cfg !== cfg || c.opt !== this.option) c = this.__hpCbidC = { cfg: cfg, opt: this.option, m: new Map() };
			let v = c.m.get(section_id);
			if (v === undefined) { v = origCbid.call(this, section_id); c.m.set(section_id, v); }
			return v;
		};
	}
const TS = form.TableSection && form.TableSection.prototype;
if (TS && typeof TS.stabilizeActionColumnWidth == 'function') {
		TS.stabilizeActionColumnWidth = function(tableEl) {
			if (!tableEl || !tableEl.querySelector) return;
			const divs = tableEl.querySelectorAll('td.cbi-section-actions > div');
			let max = 0;
			for (let i = 0; i < divs.length && i < 40; i++) max = Math.max(max, divs[i].offsetWidth || 0);
			const saved = parseInt(tableEl.dataset.actionColWidth || '0', 10) || 0;
			if (max <= 0 && saved > 0) max = saved;
			if (max <= 0) return;
			tableEl.dataset.actionColWidth = String(max);
			tableEl.style.setProperty('--hp-actw', max + 'px');
			tableEl.classList.add('hp-actw');
			if (!tableEl.__actionColResizeAttached) {
				tableEl.__actionColResizeAttached = true;
				window.addEventListener('resize', () => { delete tableEl.dataset.actionColWidth; this.stabilizeActionColumnWidth(tableEl); });
			}
		};
	}
if (!document.getElementById('hp-fastdeps-css')) {
		const st = document.createElement('style');
		st.id = 'hp-fastdeps-css';
		st.textContent = [
			'table.hp-actw th.cbi-section-actions,table.hp-actw td.cbi-section-actions{min-width:var(--hp-actw);width:var(--hp-actw)}',
			/* 节点卡片：屏幕外的卡片跳过排版/绘制（Ctrl+F 仍可搜索），几千个节点首屏排版从秒级降到毫秒级 */
			'#view tbody.hp-nodes>tr.hp-ncard{content-visibility:auto;contain-intrinsic-size:auto 76px}',
			'#view .cbi-value-field,#view .cbi-dynlist,#view .cbi-section,#view .cbi-map{min-width:0;max-width:100%}',
			'#view .cbi-dynlist>.item{max-width:100%;min-width:0;overflow:hidden;box-sizing:border-box}',
			'#view .cbi-dynlist>.item>span{display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}',
			'#view .cbi-value-field input[type=text],#view .cbi-value-field input[type=password],#view .cbi-dynlist .add-item input{max-width:100%;min-width:0;text-overflow:ellipsis}',
			'#view textarea{max-width:100%;box-sizing:border-box;word-break:break-all}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st);
	}
if (!document.getElementById('hp-dlwrap-css')) {
		const st2 = document.createElement('style');
		st2.id = 'hp-dlwrap-css';
		st2.textContent = [
			'html body #view .cbi-dynlist{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.item>span{display:block !important;flex:0 1 auto !important;min-width:0 !important;max-width:100% !important;overflow:hidden !important;text-overflow:ellipsis !important;white-space:nowrap !important;cursor:pointer}',
			'html body #view .cbi-dynlist>.item.hp-wrap{border-radius:16px !important;height:auto !important}',
			'html body #view .cbi-dynlist>.item.hp-wrap>span{white-space:normal !important;word-break:break-all !important;overflow-wrap:anywhere !important;text-overflow:clip !important;line-height:1.45}',
			'html body #view .cbi-dynlist>.add-item{max-width:min(100%, var(--hp-dlmax,calc(100vw - 340px))) !important;min-width:0 !important}',
			'html body #view .cbi-dynlist>.add-item>input{min-width:0 !important;text-overflow:ellipsis}'
		].join('\n');
		(document.head || document.documentElement).appendChild(st2);
	}
const hpClampDyn = () => {
		const vw = document.documentElement.clientWidth || window.innerWidth || 0;
		if (!vw) return;
		document.querySelectorAll('#view .cbi-dynlist').forEach((dl) => {
			/* 隐藏标签页里的列表量不到位置（left=0），先跳过，切到该标签时再算 */
			if (!dl.offsetParent || !dl.getBoundingClientRect().width) return;
			const left = dl.getBoundingClientRect().left + (window.scrollX || 0) - (document.documentElement.scrollLeft || 0);
			const max = Math.max(180, Math.floor(vw - Math.max(0, left) - 28));
			if (dl.__hpMax !== max) { dl.__hpMax = max; dl.style.setProperty('--hp-dlmax', max + 'px'); }
		});
	};
let hpClampQ = false;
const hpClampSoon = () => { if (hpClampQ) return; hpClampQ = true; requestAnimationFrame(() => { hpClampQ = false; try { hpClampDyn(); } catch (e) {} }); };
window.addEventListener('resize', hpClampSoon, { passive: true });
document.addEventListener('click', (ev) => { if (ev.target && ev.target.closest && ev.target.closest('.cbi-tabmenu')) setTimeout(hpClampSoon, 50); }, true);
document.addEventListener('cbi-dynlist-change', hpClampSoon, true);
const hpWatchView = () => {
		const v = document.getElementById('view');
		if (!v || v.__hpDlWatch || !window.MutationObserver) return;
		v.__hpDlWatch = true;
		new MutationObserver(hpClampSoon).observe(v, { childList: true, subtree: true });
		hpClampSoon();
	};
if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', hpWatchView); else hpWatchView();
setTimeout(hpWatchView, 800);
document.addEventListener('click', (ev) => {
		const it = ev.target && ev.target.closest && ev.target.closest('#view .cbi-dynlist>.item');
		const sp = it && it.querySelector(':scope>span');
		if (!sp) return;
		/* 右侧 ✕ 区域交给原版删除 */
		const aw = parseFloat(getComputedStyle(it, '::after').width) || 44;
		if (it.getBoundingClientRect().right - ev.clientX <= aw) return;
		if (!it.classList.contains('hp-wrap') && sp.scrollWidth <= sp.clientWidth + 1) return;
		it.classList.toggle('hp-wrap');
	}, true);
}

if (!M.__hpSaveIdx) {
	M.__hpSaveIdx = true;
	const origParse = M.parse;
	M.parse = function() {
		if (this.__hpIdx || !this.root || typeof this.root.querySelectorAll != 'function') return origParse.apply(this, arguments);
		const idx = { 'data-field': new Map(), 'data-section-id': new Map(), 'id': new Map() };
		this.root.querySelectorAll('[data-field],[data-section-id],[id^="cbid."]').forEach((el) => {
			for (const a of [ 'data-field', 'data-section-id', 'id' ]) {
				const v = el.getAttribute(a);
				if (v == null) continue;
				const list = idx[a].get(v);
				if (list) list.push(el); else idx[a].set(v, [ el ]);
			}
		});
		this.__hpIdx = idx;
		try { return origParse.apply(this, arguments); }
		finally { this.__hpIdx = null; }
	};
}

if (!window.__hpBgRaf && typeof window.requestAnimationFrame === 'function' && typeof MessageChannel === 'function') {
	window.__hpBgRaf = true;
	const origRaf = window.requestAnimationFrame.bind(window);
	const origCancel = window.cancelAnimationFrame ? window.cancelAnimationFrame.bind(window) : () => {};
	const pend = new Map();
	const mq = [];
	let mc = null, winT = 0, winN = 0;
	const drain = () => { const l = mq.splice(0); for (const f of l) { try { f(); } catch (e) { console.error(e); } } };
	const kick = (run) => {
		const n = Date.now();
		if (n - winT > 1000) { winT = n; winN = 0; }
		if (++winN > 30) { setTimeout(run, 250); return; }
		mq.push(run);
		if (!mc) { mc = new MessageChannel(); mc.port1.onmessage = drain; }
		mc.port2.postMessage(0);
	};
	window.requestAnimationFrame = function(cb) {
		let done = false, id = 0;
		const run = (ts) => {
			if (done) return;
			done = true; pend.delete(id);
			cb(typeof ts === 'number' ? ts : (window.performance ? performance.now() : Date.now()));
		};
		id = origRaf(run);
		pend.set(id, { run: run, stop: () => { done = true; } });
		if (document.hidden) kick(run);
		return id;
	};
	window.cancelAnimationFrame = function(id) {
		const p = pend.get(id);
		if (p) { p.stop(); pend.delete(id); }
		return origCancel(id);
	};
	/* 刚排上队、还没等到画面刷新就切走的，切走那一刻立即补发 */
	document.addEventListener('visibilitychange', () => {
		if (!document.hidden) return;
		for (const p of Array.from(pend.values())) kick(p.run);
	});
}

if (!ui.changes.__hpBgApply) {
	ui.changes.__hpBgApply = true;
	const KEY = 'hp-bg-apply';
	const callChanges = rpc.declare({ object: 'uci', method: 'changes', expect: { changes: {} } });
	const callSvc = rpc.declare({ object: 'service', method: 'list', params: [ 'name' ], expect: { '': {} } });
	const origApply = ui.changes.apply;

	const svcState = () => L.resolveDefault(callSvc('homeproxy'), {}).then((res) => {
		const inst = (res && res.homeproxy && res.homeproxy.instances) || {};
		const pids = [], names = [];
		let running = false;
		for (const n in inst) { names.push(n); if (inst[n].running) { running = true; if (inst[n].pid) pids.push(inst[n].pid); } }
		return { running: running, pids: pids.sort().join(','), names: names };
	});

	let box = null, hideT = null, shownAt = 0, shownKind = '';
	const hm = () => { const d = new Date(); return ('0' + d.getHours()).slice(-2) + ':' + ('0' + d.getMinutes()).slice(-2); };
	const toast = (text, kind, sticky) => {
		shownAt = Date.now(); shownKind = kind || 'info';
		if (!box || !box.isConnected) {
			box = document.createElement('div');
			box.id = 'hp-bgapply-toast';
			box.setAttribute('role', 'status');
			box.style.cssText = 'position:fixed;right:18px;bottom:18px;z-index:100000;max-width:min(420px,calc(100vw - 36px));padding:12px 38px 12px 14px;border-radius:14px;font-size:14px;line-height:1.5;white-space:pre-line;box-shadow:0 8px 28px rgba(8,40,90,.28);color:#0b2545;background:#fff;border:1px solid #cfe0f5;transition:opacity .2s';
			const x = document.createElement('span');
			x.textContent = '×';
			x.style.cssText = 'position:absolute;right:10px;top:6px;cursor:pointer;font-size:18px;opacity:.6';
			x.onclick = () => { box.remove(); };
			box.appendChild(x);
			box.appendChild(document.createElement('div'));
			document.body.appendChild(box);
		}
		const colors = { info: [ '#fff', '#cfe0f5' ], done: [ '#eefaf1', '#9ad3a8' ], error: [ '#fff1f0', '#f0a29b' ], warn: [ '#fff8e6', '#f2cf7a' ] }[kind || 'info'];
		box.style.background = colors[0]; box.style.borderColor = colors[1];
		box.lastChild.textContent = text;
		clearTimeout(hideT);
		if (!sticky) hideT = setTimeout(() => { if (box) box.remove(); }, 8000);
	};

	let timer = null, job = null;
	const finish = () => { clearTimeout(timer); timer = null; job = null; try { sessionStorage.removeItem(KEY); } catch (e) {} };
	const poll = () => {
		if (!job) return;
		clearTimeout(timer);
		const sec = Math.round((Date.now() - job.t0) / 1000), tReq = Date.now();
		svcState().then((st) => {
			if (!job) return;
			/* 标签页被浏览器冻结时，查询会卡在半路，回来才返回：这时「用时」不准，改说「离开期间已完成」 */
			const late = Date.now() - tReq > 15000;
			if (st.running && st.pids && st.pids !== job.pid0) {
				toast(late ? '✓ HomeProxy 早已应用完成，服务在运行（在你离开这个页面期间完成，现在 ' + hm() + '）。'
					: '✓ HomeProxy 配置已应用，服务已重启并在运行（用时 ' + sec + ' 秒，' + hm() + ' 完成）。', 'done');
				return finish();
			}
			if (st.running && (sec >= 45 || late)) {
				toast('✓ HomeProxy 配置已应用，服务在运行（' + hm() + '）。', 'done');
				return finish();
			}
			if (!st.running && !st.names.length && sec >= 30 && !job.wasRunning) {
				toast('配置已应用（HomeProxy 当前未启用/未运行）。', 'done');
				return finish();
			}
			if (sec >= 300) {
				toast('配置已写入路由器，但 HomeProxy 5 分钟内没有恢复运行。\n请到「服务状态」查看日志（节点很多时生成配置会比较慢）。', 'warn', true);
				return finish();
			}
			toast('配置已保存并提交，HomeProxy 正在后台应用/重启…（' + sec + ' 秒）\n可以切到别的页面，回来会自动更新状态。', 'info', true);
			timer = setTimeout(poll, sec < 20 ? 2000 : 4000);
		});
	};
	const start = (j) => { job = j; try { sessionStorage.setItem(KEY, JSON.stringify(j)); } catch (e) {} timer = setTimeout(poll, 3000); };
	document.addEventListener('visibilitychange', () => {
		if (document.hidden) return;
		if (job) return poll();
		/* 已经完成的提示别一直挂着：切回来时超过 15 秒的「已完成」直接收起 */
		if (box && box.isConnected && shownKind === 'done' && Date.now() - shownAt > 15000) box.remove();
	});
	window.addEventListener('focus', () => { if (job) poll(); });
	/* 页面被刷新/被浏览器丢弃后重新打开：接着显示上一次后台应用的结果 */
	try {
		const prev = JSON.parse(sessionStorage.getItem(KEY) || 'null');
		if (prev && Date.now() - prev.t0 < 300000) setTimeout(() => start(prev), 500);
		else sessionStorage.removeItem(KEY);
	} catch (e) {}

	ui.changes.apply = function(checked) {
		const self = this, args = arguments;
		return L.resolveDefault(callChanges(), null).then((changes) => {
			const configs = changes ? Object.keys(changes).filter((c) => Array.isArray(changes[c]) ? changes[c].length : true) : null;
			if (!configs || !configs.length || configs.some((c) => c !== 'homeproxy'))
				return origApply.apply(self, args);
			return svcState().then((st0) => {
				toast('正在提交 HomeProxy 配置…', 'info', true);
				return request.request(L.url('admin/uci', 'apply_unchecked'), {
					method: 'post', timeout: 60000,
					query: { sid: L.env.sessionid, token: L.env.token }
				}).then((r) => {
					if (r.status !== 204 && r.status !== 200) throw new Error('HTTP ' + r.status);
					try { ui.hideModal(); } catch (e) {}
					try { ui.changes.changes = {}; ui.changes.setIndicator(0); } catch (e) {}
					document.dispatchEvent(new CustomEvent('uci-applied'));
					start({ t0: Date.now(), pid0: st0.pids, wasRunning: st0.running });
					toast('配置已保存并提交，HomeProxy 正在后台应用/重启…\n可以切到别的页面，回来会自动更新状态。', 'info', true);
				});
			}).catch((err) => {
				toast('后台应用失败：' + (err && err.message || err) + '\n改用原版应用流程…', 'error');
				return origApply.apply(self, args);
			});
		});
	};
}

if (!M.__hpKeepScroll) {
	M.__hpKeepScroll = true;
	const se = () => document.scrollingElement || document.documentElement;
	const origRC = M.renderContents;
	M.renderContents = function() {
		const live = this.root && this.root.isConnected;
		const y = live ? se().scrollTop : 0;
		const h = live ? se().scrollHeight : 0;
		if (live && y > 0) document.body.style.minHeight = h + 'px';
		return origRC.apply(this, arguments).then((node) => {
			if (live && y > 0) {
				requestAnimationFrame(() => {
					se().scrollTop = y;
					document.body.style.minHeight = '';
					se().scrollTop = Math.min(y, se().scrollHeight);
				});
			}
			return node;
		}, (err) => { document.body.style.minHeight = ''; throw err; });
	};

	const KEY = 'hp-scroll:' + location.pathname;
	const save = () => { try { sessionStorage.setItem(KEY, JSON.stringify({ y: se().scrollTop, t: Date.now() })); } catch (e) {} };
	window.addEventListener('beforeunload', save);
	window.addEventListener('pagehide', save);
	let saved = null;
	try { saved = JSON.parse(sessionStorage.getItem(KEY) || 'null'); sessionStorage.removeItem(KEY); } catch (e) {}
	if (saved && saved.y > 0 && Date.now() - saved.t < 180000) {
		try { history.scrollRestoration = 'manual'; } catch (e) {}
		let tries = 0;
		const restore = () => {
			const ready = !document.querySelector('#view .spinning') && document.querySelector('#view .cbi-map');
			if (ready && se().scrollHeight >= saved.y + window.innerHeight * 0.5) { se().scrollTop = saved.y; return; }
			if (ready && tries > 20) { se().scrollTop = saved.y; return; }
			if (++tries < 150) setTimeout(restore, 100);
		};
		setTimeout(restore, 50);
	}
}

if (!window.__hpV26Hook && /homeproxy/.test(location.pathname)) {
	window.__hpV26Hook = 1;
	let hpV26Reason = '';
	const hpV26Find = (o) => {
		if (!o || typeof o !== 'object') return '';
		if (typeof o.result === 'boolean' && typeof o.reason === 'string' && o.reason) return o.reason;
		for (const k in o) { const r = hpV26Find(o[k]); if (r) return r; }
		return '';
	};
	const hpV26Annotate = () => {
		try {
			if (!hpV26Reason) return;
			const labels = document.querySelectorAll('#view *');
			for (const el of labels) {
				if (el.children.length || (el.textContent || '').trim() !== '谷歌') continue;
				let row = el;
				for (let i = 0; i < 6 && row.parentElement; i++) {
					row = row.parentElement;
					if (/通过|未通过|失败/.test(row.textContent || '') && /检查/.test(row.textContent || '')) break;
				}
				if (!row || !/检查/.test(row.textContent || '')) continue;
				let tag = row.querySelector('.hp-v26-reason');
				if (!tag) {
					tag = document.createElement('span');
					tag.className = 'hp-v26-reason';
					tag.style.cssText = 'margin-left:8px;font-weight:800;color:#d92d20;-webkit-text-fill-color:#d92d20';
					row.appendChild(tag);
				}
				if (tag.textContent !== hpV26Reason) tag.textContent = hpV26Reason;
				return;
			}
		} catch (e) {}
	};
	try {
		const hpV26Fetch = window.fetch;
		if (hpV26Fetch) window.fetch = function () {
			const pr = hpV26Fetch.apply(this, arguments);
			try {
				pr.then((r) => {
					try {
						r.clone().text().then((t) => {
							try {
								if (t.indexOf('reason') < 0) return;
								const found = hpV26Find(JSON.parse(t));
								if (found) { hpV26Reason = found; hpV26Annotate(); setTimeout(hpV26Annotate, 300); }
							} catch (e) {}
						});
					} catch (e) {}
				});
			} catch (e) {}
			return pr;
		};
	} catch (e) {}
	try {
		new MutationObserver(() => hpV26Annotate()).observe(document.documentElement, { childList: true, subtree: true, characterData: true });
	} catch (e) {}
}


/* HP_DOMAIN_VALUE_CHECK_V2: the four domain lists accept one full hostname
   per line. This wraps the existing LuCI validator; files are never altered
   automatically. Reject short keywords because the generator uses substring
   matches and even one letter could otherwise affect unrelated traffic. */
if (form.TextValue && !form.TextValue.prototype.__hpDomainValueCheckV2) {
  const proto=form.TextValue.prototype, oldValidator=proto.getValidator;
  const opts=['_proxy_domain_list','_direct_domain_list','_proxy_ipv4_domain_list','_direct_ipv4_domain_list'];
  function fullDomain(v) {
    if (v.length>253 || !/^[A-Za-z0-9.-]+$/.test(v)) return false;
    const parts=v.split('.');
    if (parts.length<2) return false;
    for (const part of parts)
      if (!part || part.length>63 || !/^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$/.test(part)) return false;
    const tld=parts[parts.length-1];
    return tld.length>=2 && /^[A-Za-z][A-Za-z0-9-]*[A-Za-z0-9]$/.test(tld);
  }
  proto.getValidator=function(section_id) {
    const original=oldValidator.call(this,section_id);
    if (!this.map || this.map.config !== 'homeproxy' || opts.indexOf(this.option)<0) return original;
    return function(value) {
      const lines=String(value||'').split(/\r?\n/);
      for (let i=0;i<lines.length;i++) {
        const v=lines[i].trim();
        if (v && !fullDomain(v)) return '第 '+(i+1)+' 行不是完整域名。请每行填写一个域名，例如 example.com；不能填单个字母、数字或 IP 地址。';
      }
      return original(value);
    };
  };
  /* Validate before Map.parse() starts any write, even when a textarea never
     received keyup/blur or a saved tab is currently hidden. */
  const oldParse=M.parse;
  M.parse=function(...args) {
    if (this.config === 'homeproxy' && this.root && this.root.querySelectorAll) {
      for (const option of opts) {
        const rows=this.root.querySelectorAll('[data-name="'+option+'"]');
        for (const row of rows) {
          const field=row.querySelector('textarea'); if(!field || field.disabled) continue;
          const lines=String(field.value||'').split(/\r?\n/);
          for(let i=0;i<lines.length;i++) {
            const v=lines[i].trim();
            if(v && !fullDomain(v)) {
              const names={'_proxy_domain_list':'代理域名列表','_direct_domain_list':'直连域名列表','_proxy_ipv4_domain_list':'代理仅 IPv4 域名','_direct_ipv4_domain_list':'直连仅 IPv4 域名'};
              const msg=names[option]+'第 '+(i+1)+' 行不是完整域名，请填写如 example.com，不能填写单个字母、数字或 IP 地址。';
              field.classList.add('cbi-input-invalid');field.setAttribute('data-tooltip',msg);field.setAttribute('data-tooltip-style','error');
              return Promise.reject(new TypeError(msg));
            }
          }
        }
      }
    }
    return oldParse.apply(this,args);
  };
  proto.__hpDomainValueCheckV2=true;
}

return baseclass.extend({});
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-netq.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require fs';
'require poll';

/* Client page only. Aliyun strictly direct; Google/GitHub/YouTube probe
 * their real URLs through the current outbound SOCKS (one HEAD each, at
 * most 3 Worker requests per manual round). Manual only like Passwall:
 * page open does not auto-probe; status poll only reads cached results. */
const SCRIPT='/etc/homeproxy/scripts/hp-netq.sh';
const SITES=[['aliyun','阿里云'],['google','Google'],['github','GitHub'],['youtube','YouTube']];
const ICON={
 aliyun:['#f76e05','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M4 7l5-2v14l-5-2zm16 0l-5-2v14l5-2zM9 11h6v2H9z"/></svg>'],
 google:['#fff','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#4285f4" d="M21.6 12.2c0-.7-.1-1.4-.2-2H12v3.9h5.4a4.6 4.6 0 0 1-2 3v2.6h3.2c1.9-1.8 3-4.4 3-7.5z"/><path fill="#34a853" d="M12 22c2.7 0 5-.9 6.6-2.4l-3.2-2.6c-.9.6-2 1-3.4 1a6 6 0 0 1-5.7-4.1H3.1v2.6A10 10 0 0 0 12 22z"/><path fill="#fbbc05" d="M6.3 13.9a6 6 0 0 1 0-3.8V7.5H3.1a10 10 0 0 0 0 9z"/><path fill="#ea4335" d="M12 6c1.5 0 2.9.5 3.9 1.5l2.9-2.9A10 10 0 0 0 3.1 7.5l3.2 2.6A6 6 0 0 1 12 6z"/></svg>'],
 github:['#24292f','<svg viewBox="0 0 24 24" width="24" height="24"><path fill="#fff" d="M12 2a10 10 0 0 0-3.2 19.5c.5.1.7-.2.7-.5v-1.7c-2.8.6-3.4-1.2-3.4-1.2a2.7 2.7 0 0 0-1.1-1.5c-.9-.6.1-.6.1-.6a2.1 2.1 0 0 1 1.6 1 2.2 2.2 0 0 0 3 .9 2.2 2.2 0 0 1 .6-1.4c-2.2-.3-4.6-1.1-4.6-5a3.9 3.9 0 0 1 1-2.7 3.6 3.6 0 0 1 .1-2.6s.8-.3 2.8 1a9.4 9.4 0 0 1 5 0c2-1.3 2.8-1 2.8-1a3.6 3.6 0 0 1 .1 2.6 3.9 3.9 0 0 1 1 2.7c0 3.9-2.4 4.7-4.6 5a2.4 2.4 0 0 1 .7 1.9V21c0 .3.2.6.7.5A10 10 0 0 0 12 2z"/></svg>'],
 youtube:['#ff0000','<svg viewBox="0 0 24 24" width="24" height="24"><rect x="2" y="5" width="20" height="14" rx="4" fill="#fff" opacity=".22"/><path fill="#fff" d="M10 8.5v7l6-3.5z"/></svg>']
};
function el(tag,cls,text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!=null)n.textContent=text;return n;}
const CSS=`
.hp-netq{margin:14px 0 20px;padding:16px;min-width:0;border:1px solid #88bde5;border-radius:22px;background:linear-gradient(145deg,#ffffffb8,#d8ebfc86);box-shadow:inset 0 1px 1px #fff,0 5px 0 #739fbb22,0 8px 18px #275e8420;color:#203951}
.hp-netq *{box-sizing:border-box}.hp-netq-head{display:flex;align-items:center;flex-wrap:wrap;gap:10px;margin-bottom:12px}.hp-netq-head h3{font-size:15px;margin:0 auto 0 0;color:#166aab}.hp-netq button,.hp-netq a.hp-netq-btn,.hp-netq-path{font:inherit;border:1px solid #409cdd;border-radius:999px;padding:7px 16px;background:linear-gradient(#f8fcff,#d5eafa);color:#176ca9;box-shadow:inset 0 1px 1px #fff,0 3px 5px #22639429;text-decoration:none}.hp-netq button,.hp-netq a.hp-netq-btn{cursor:pointer;font-size:12px;font-weight:600}.hp-netq button:focus-visible,.hp-netq a.hp-netq-btn:focus-visible{outline:2px solid #ed9a2b;outline-offset:3px}.hp-netq-head label{font-size:12px;display:flex;gap:5px;align-items:center}
.hp-netq-path{display:block;font-size:12px;margin:10px 0;overflow-wrap:anywhere;line-height:1.7}.hp-netq-group{font-size:12px;color:#337cad;font-weight:600;margin:14px 4px 8px}.hp-netq-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(170px,1fr));gap:10px}.hp-netq .hp-netq-card{display:flex;min-width:0;min-height:72px;align-items:center;justify-content:space-between;gap:8px;border-radius:999px;padding:12px 18px;text-align:left;border:1px solid #81b4df;background:linear-gradient(145deg,#f9fcff,#cfe4f6);box-shadow:inset 0 1px 2px #fff,0 4px 0 #789fbb35,0 7px 12px #285b8020;color:inherit}.hp-netq .hp-netq-card.selected{border-color:#009d98;background:linear-gradient(140deg,#e8fff9,#9edfd4);box-shadow:inset 0 1px 2px #fff,0 4px 0 #008c7650,0 8px 14px #00847730}.hp-netq-card>span{min-width:0}.hp-netq-card strong{overflow-wrap:anywhere;font-size:13px}.hp-netq-card small{display:block;font-size:10px;color:#627b8b;margin-top:4px}.hp-netq-card b{font-size:19px;white-space:nowrap}.hp-netq-card i{font-style:normal;font-size:11px;margin-left:3px}.hp-netq-card .good{color:#009e7c}.hp-netq-card .warn{color:#c58117}.hp-netq-card .bad{color:#df4767}.hp-netq-card .muted{color:#71869a;font-size:12px}.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}.hp-netq-exits .hp-netq-card{flex-wrap:wrap}.hp-netq-ip{font-size:14px;font-weight:700;overflow-wrap:anywhere;flex:1 0 100%;font-family:monospace;color:#2571a6}.hp-netq-feedback,.hp-netq-summary{font-size:12px;line-height:1.7;margin:10px 4px;overflow-wrap:anywhere}.hp-netq details{margin-top:15px;border-top:1px solid #7aa6bd55;padding-top:10px;font-size:12px;line-height:1.8}.hp-netq summary{cursor:pointer;color:#237fb1}.hp-netq-detail{margin-top:8px;white-space:pre-wrap;overflow-wrap:anywhere;font-family:inherit}.hp-netq .hp-netq-note{color:#5b7689}.hp-netq button:disabled{opacity:.6;cursor:wait}
html[data-hp-mode="teal"] .hp-netq{background:linear-gradient(145deg,#073f43,#075e57);border-color:#6fcab3;color:#ecfff7}html[data-hp-mode="teal"] .hp-netq .hp-netq-card{background:linear-gradient(145deg,#0c595b,#087665);border-color:#6fcab3;color:#edfff8}html[data-hp-mode="teal"] .hp-netq .hp-netq-card.selected{background:linear-gradient(145deg,#168d78,#26a68c)}html[data-hp-mode="teal"] .hp-netq .hp-netq-path,html[data-hp-mode="teal"] .hp-netq a.hp-netq-btn,html[data-hp-mode="teal"] .hp-netq button{background:#07584d;color:#c7fff1;border-color:#6fcab3}html[data-hp-mode="teal"] .hp-netq h3,html[data-hp-mode="teal"] .hp-netq .hp-netq-group,html[data-hp-mode="teal"] .hp-netq summary,html[data-hp-mode="teal"] .hp-netq .hp-netq-ip{color:#c3f8ee}html[data-hp-mode="teal"] .hp-netq .good{color:#6dffc2}html[data-hp-mode="teal"] .hp-netq .warn{color:#ffd375}html[data-hp-mode="teal"] .hp-netq .bad{color:#ff3b30}html[data-hp-mode="teal"] .hp-netq small,html[data-hp-mode="teal"] .hp-netq .hp-netq-note,html[data-hp-mode="teal"] .hp-netq .muted{color:#c1dbd4}
@media(max-width:600px){.hp-netq{padding:12px}.hp-netq-grid{grid-template-columns:repeat(2,minmax(0,1fr));gap:8px}.hp-netq .hp-netq-exits{grid-template-columns:1fr}.hp-netq .hp-netq-card{padding:10px;gap:5px}.hp-netq-card b{font-size:17px}.hp-netq-head{align-items:flex-start}.hp-netq-head h3{flex-basis:100%}}
`;
const FLAG_SVG={
CN:'<rect width="30" height="20" fill="#de2910"/><polygon points="6,3 7.2,6.6 11,6.6 8,8.8 9.1,12.4 6,10.2 2.9,12.4 4,8.8 1,6.6 4.8,6.6" fill="#ffde00"/>',
HK:'<rect width="30" height="20" fill="#de2910"/><circle cx="15" cy="10" r="4.6" fill="#fff"/>',
TW:'<rect width="30" height="20" fill="#fe0000"/><rect width="15" height="10" fill="#000095"/><circle cx="7.5" cy="5" r="3" fill="#fff"/>',
JP:'<rect width="30" height="20" fill="#fff"/><circle cx="15" cy="10" r="6" fill="#bc002d"/>',
SG:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="10" fill="#ef3340"/><circle cx="7" cy="5" r="3.2" fill="#fff"/><circle cx="8.3" cy="5" r="3" fill="#ef3340"/>',
KR:'<rect width="30" height="20" fill="#fff"/><path d="M9 10a6 6 0 0 1 12 0z" fill="#cd2e3a"/><path d="M9 10a6 6 0 0 0 12 0z" fill="#0047a0"/><path d="M3 3h5M3 5h5M22 15h5M22 17h5" stroke="#000" stroke-width="1"/>',
US:'<rect width="30" height="20" fill="#fff"/><path d="M0 1.5h30M0 4.6h30M0 7.7h30M0 10.8h30M0 13.9h30M0 17h30M0 20h30" stroke="#b22234" stroke-width="1.54"/><rect width="13" height="10.8" fill="#3c3b6e"/>',
GB:'<rect width="30" height="20" fill="#012169"/><path d="M0 0L30 20M30 0L0 20" stroke="#fff" stroke-width="4"/><path d="M0 0L30 20M30 0L0 20" stroke="#c8102e" stroke-width="1.6"/><path d="M15 0V20M0 10H30" stroke="#fff" stroke-width="6"/><path d="M15 0V20M0 10H30" stroke="#c8102e" stroke-width="3.6"/>',
DE:'<rect width="30" height="20" fill="#ffce00"/><rect width="30" height="6.7" fill="#000"/><rect y="6.7" width="30" height="6.7" fill="#dd0000"/>',
FR:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#0055a4"/><rect x="20" width="10" height="20" fill="#ef4135"/>',
NL:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ae1c28"/><rect y="13.3" width="30" height="6.7" fill="#21468b"/>',
RU:'<rect width="30" height="20" fill="#fff"/><rect y="6.7" width="30" height="6.7" fill="#0039a6"/><rect y="13.3" width="30" height="6.7" fill="#d52b1e"/>',
CA:'<rect width="30" height="20" fill="#fff"/><rect width="7.5" height="20" fill="#d52b1e"/><rect x="22.5" width="7.5" height="20" fill="#d52b1e"/><path d="M15 4l1.6 4 3-1-1 4.5 2 .5-4.6 4.2.4 2.8h-2.8l.4-2.8-4.6-4.2 2-.5-1-4.5 3 1z" fill="#d52b1e"/>',
AU:'<rect width="30" height="20" fill="#00008b"/><circle cx="22" cy="13" r="2.2" fill="#fff"/><circle cx="22" cy="5" r="1.2" fill="#fff"/><circle cx="26" cy="9" r="1.2" fill="#fff"/><path d="M0 0h13v8H0z" fill="#012169"/><path d="M0 0L13 8M13 0L0 8" stroke="#fff" stroke-width="1.6"/><path d="M6.5 0V8M0 4H13" stroke="#c8102e" stroke-width="2"/>',
IN:'<rect width="30" height="20" fill="#fff"/><rect width="30" height="6.7" fill="#ff9933"/><rect y="13.3" width="30" height="6.7" fill="#138808"/><circle cx="15" cy="10" r="2.4" fill="none" stroke="#000080" stroke-width=".8"/>',
IT:'<rect width="30" height="20" fill="#fff"/><rect width="10" height="20" fill="#009246"/><rect x="20" width="10" height="20" fill="#ce2b37"/>',
ES:'<rect width="30" height="20" fill="#aa151b"/><rect y="5" width="30" height="10" fill="#f1bf00"/>',
VN:'<rect width="30" height="20" fill="#da251d"/><polygon points="15,4 16.8,9 22,9 17.8,12 19.4,17 15,14 10.6,17 12.2,12 8,9 13.2,9" fill="#ff0"/>',
TH:'<rect width="30" height="20" fill="#a51931"/><rect y="3.3" width="30" height="13.4" fill="#f4f5f8"/><rect y="6.7" width="30" height="6.6" fill="#2d2a4a"/>',
MY:'<rect width="30" height="20" fill="#cc0001"/><path d="M0 2.9h30M0 8.6h30M0 14.3h30" stroke="#fff" stroke-width="1.4"/><rect width="15" height="11" fill="#010066"/><circle cx="6.4" cy="5.5" r="3" fill="#fc0"/>',
BR:'<rect width="30" height="20" fill="#009c3b"/><polygon points="15,2.5 27,10 15,17.5 3,10" fill="#ffdf00"/><circle cx="15" cy="10" r="4" fill="#002776"/>',
TR:'<rect width="30" height="20" fill="#e30a17"/><circle cx="11" cy="10" r="4.6" fill="#fff"/><circle cx="12.3" cy="10" r="3.7" fill="#e30a17"/>'
};
function flag(code){
 const c=String(code||'').toUpperCase(),w=el('span','hp-flag');
 if(FLAG_SVG[c]){w.innerHTML='<svg viewBox="0 0 30 20" width="24" height="16" role="img" aria-label="'+c+'">'+FLAG_SVG[c]+'</svg>';}
 else w.textContent=/^[A-Z]{2}$/.test(c)?c:'—';
 if(!FLAG_SVG[c])w.classList.add('code');
 return w;
}
const CSS2=`
.hp-netq .hp-netq-ip{display:flex;align-items:center;gap:6px;flex-wrap:wrap;width:100%;font-size:12px;overflow-wrap:anywhere;font-variant-numeric:tabular-nums}
.hp-flag{display:inline-flex;align-items:center;line-height:0}.hp-flag svg{border-radius:3px;box-shadow:0 0 0 1px #0003}
.hp-flag.code{font:700 11px/1 ui-monospace,monospace;padding:3px 6px;border-radius:999px;background:#2d86d229;border:1px solid #2d86d266}
.hp-netq-card.hp-site{display:flex;align-items:center;gap:10px;text-align:left}
.hp-ico{flex:none;width:28px;height:28px;border-radius:8px;color:#fff;font:700 12px/28px system-ui,sans-serif;text-align:center;overflow:hidden;display:inline-flex;align-items:center;justify-content:center}.hp-ico svg{display:block;width:24px;height:24px}
.hp-mid{flex:1;min-width:0;display:flex;flex-direction:column;gap:4px}.hp-netq .hp-mid strong{font-size:14px;white-space:normal;overflow-wrap:anywhere;line-height:1.15}
.hp-grp{font-size:11px;line-height:1.3;color:#2b6f9e;white-space:normal;overflow:visible;text-overflow:clip;overflow-wrap:anywhere;word-break:normal}
html[data-hp-mode="teal"] .hp-grp{color:#a8f0df}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(215px,1fr))}
.hp-netq .hp-dots{display:flex;gap:3px}.hp-netq .hp-dots i{display:block;flex:none;width:8px;height:8px;min-width:8px;border-radius:50%;background:#d5dde6;font-size:0;padding:0;margin:0}.hp-netq .hp-dots i.g{background:#1f9d62}.hp-netq .hp-dots i.w{background:#e79a0c}.hp-netq .hp-dots i.b,.hp-netq .hp-dots i.f{background:#e5484d}
.hp-netq .hp-val{flex:none;display:flex;align-items:baseline;gap:2px;font-variant-numeric:tabular-nums}.hp-netq .hp-val b{font-size:17px}.hp-netq .hp-val i{font-style:normal;font-size:11px;opacity:.75;width:auto;height:auto}
.hp-val b.good{color:#0a9d58}.hp-val b.blue{color:#2d6cdf}.hp-val b.warn{color:#c98a0a}.hp-val b.bad{color:#e5484d}.hp-val b.muted{color:#7a8794}
/* HP_LAYOUT_FIX: netq full width outside status_bar; toggle stays in status row; sidebar-proof */
.hp-netq{width:100%;max-width:100%;flex:1 1 100%;clear:both;box-sizing:border-box}
#status_bar{display:flex;flex-wrap:wrap;align-items:center;gap:8px;width:100%;box-sizing:border-box}
#status_bar #service_status{flex:1 1 auto;min-width:0}
#hp-mode-toggle.hp-instatus,#hp-mode-toggle.hp-fixed{position:static!important;float:none!important;transform:none!important;flex:none!important;margin:0 0 0 auto!important}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(auto-fit,minmax(min(300px,100%),1fr))}
.hp-netq .hp-netq-grid{grid-template-columns:repeat(auto-fit,minmax(min(215px,100%),1fr))}
.hp-netq{margin-bottom:16px}.hp-netq .hp-netq-note{padding-bottom:0;margin-bottom:0}
html body #maincontent{padding-bottom:24px}
/* HP_PASSWALL4: Passwall status 4 cards in one row (Aliyun/Google/GitHub/YouTube) */
.hp-netq .hp-netq-pw{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px}
.hp-netq .hp-netq-cn,.hp-netq .hp-netq-fg{display:contents}
.hp-netq .hp-netq-exits{grid-template-columns:repeat(2,minmax(0,1fr))}
.hp-netq .hp-netq-card{min-height:56px;padding:8px 12px}.hp-netq .hp-ico{width:28px;height:28px}
@media(max-width:899px){.hp-netq .hp-netq-pw{grid-template-columns:repeat(2,minmax(0,1fr))}}
@media(max-width:560px){.hp-netq .hp-netq-pw,.hp-netq .hp-netq-exits{grid-template-columns:1fr}}
.hp-netq .hp-netq-card{height:100%}
/* 出口卡：自适应圆角边框（不再椭圆）、内容自动置中、字体醒目 */
.hp-netq .hp-netq-exits .hp-netq-card{border-radius:22px;justify-content:center;align-items:center;text-align:center;padding:14px 18px;min-height:0;height:auto;width:100%}
.hp-netq .hp-netq-exits .hp-netq-card>span:first-child{display:flex;flex-direction:column;align-items:center;text-align:center;min-width:0}
.hp-netq .hp-netq-exits .hp-netq-card strong{font-size:17px;font-weight:900;line-height:1.3}
.hp-netq .hp-netq-exits .hp-netq-card small{font-size:13px;font-weight:700;line-height:1.45}
.hp-netq .hp-netq-exits .hp-netq-card .hp-exit-note{font-size:12px;font-weight:700;opacity:.85;line-height:1.4}
.hp-netq .hp-netq-exits .hp-netq-card b{font-size:24px;font-weight:900}
.hp-netq .hp-netq-exits .hp-netq-ip{justify-content:center;text-align:center;font-size:15px;font-weight:800}
.hp-netq .hp-netq-exits .hp-netq-ip b{font-size:21px;font-weight:900;letter-spacing:.02em}
`;
function attach(root){
 if(!root||root.querySelector('.hp-netq'))return;
 if(!document.getElementById('hp-netq-css')){const style=el('style');style.id='hp-netq-css';style.textContent=CSS+CSS2;document.head.appendChild(style);}
 const box=el('section','hp-netq');box.setAttribute('aria-label','HomeProxy 实时网络质量检测');
 const head=el('div','hp-netq-head'),title=el('h3','','网络质量 · Passwall同款4站真延迟（海外经当前出站·每轮最多扣3次）'),start=el('button','','立即全量测速'),dash=el('a','hp-netq-btn','分组面板 (:9096)');
 start.type='button';dash.target='_blank';dash.rel='noopener noreferrer';
 dash.href='http://'+(window.location.hostname||'10.0.0.1')+':9096/dashboard/#/groups';
 const autoLb=el('label','hp-netq-auto'),autoCk=document.createElement('input');
 autoCk.type='checkbox';autoLb.style.cssText='display:inline-flex;align-items:center;gap:6px;font-weight:700;cursor:pointer;margin:0 8px';
 let autoOn=true;try{autoOn=localStorage.getItem('hp-netq-auto')!=='0';}catch(e){}
 autoCk.checked=autoOn;autoLb.append(autoCk,document.createTextNode('自动测速'));
 autoLb.title='勾选：打开本页后约每 60 秒自动测一轮；不勾选：只在点「立即全量测速」时才测';
 autoCk.addEventListener('change',()=>{autoOn=autoCk.checked;try{localStorage.setItem('hp-netq-auto',autoOn?'1':'0');}catch(e){}if(autoOn)tick();});
 head.append(title,start,autoLb,dash); /* HP_UI_FIX: no 30s auto-refresh checkbox, manual only */
 const feedback=el('div','hp-netq-feedback','正在读取核心状态与当前出站真测路径…');feedback.setAttribute('role','status');
 const path=el('div','hp-netq-path','正在读取主出站与海外测速路径…'),summary=el('p','hp-netq-summary');
 const exits=el('div','hp-netq-grid hp-netq-exits'),cn=el('div','hp-netq-cn'),fg=el('div','hp-netq-fg'),pw=el('div','hp-netq-pw');pw.append(cn,fg);
 const details=el('details'),detailTitle=el('summary','','检测详情 / 海外测速路径与请求额度口径'),detail=el('pre','hp-netq-detail');
 const note=el('p','hp-netq-note','Passwall 状态页同款 4 张卡：阿里云（国内直连）+ Google/GitHub/YouTube（海外经当前出站 SOCKS 真测），每张真测自己的实际地址，代表当前出口真通。海外每站只发 1 个 HEAD、不重试，每轮最多扣 3 次 10W 请求额度（当前节点不是 CF Worker 时不扣）。勾选「自动测速」时，打开客户端页约每 60 秒测一次，不勾选则只在手动点击时测；离开或关闭后不再发起新一轮，正在运行的一轮最长约 30 秒结束。延迟按 Passwall 算法：HEAD 请求，延迟=首字节时间-握手完成时间，握手另列。');
 details.append(detailTitle,detail,note);
 const fgTitle=el('div','hp-netq-group','Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）');
 box.append(head,feedback,path,exits,summary,fgTitle,pw,details);
 const stEl=root.querySelector('#status_bar')||root.querySelector('#service_status');const anchor=(stEl&&stEl.closest&&stEl.closest('#hp-mainfront'))||stEl;if(anchor)anchor.after(box);else root.prepend(box); /* HP_LAYOUT_FIX: netq outside status_bar; status merged into mainfront panel, netq after panel */
 let data={},selected='',lastSig='',reading=false,pending=false,lastStart=0,autoTried=false;
 function siteCard(r,isOverseas){
  const c=el('button','hp-netq-card hp-site'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const ic=ICON[r.id]||['#657080',String(r.name||'?').slice(0,1)],badge=el('span','hp-ico');if(String(ic[1]).startsWith('<svg'))badge.innerHTML=ic[1];else badge.textContent=ic[1];badge.style.background=ic[0];
  const stale=r.checked&&data.now-r.checked>540,valid=r.ms!=null&&Number.isFinite(Number(r.ms));
  const dots=el('span','hp-dots'),hist=(r.history||[]).slice(-8);
  for(let k=0;k<8;k++){const h=hist[k],d=el('i',!h?'e':h.state!=='pass'?'f':Number(h.ms)<=120?'g':Number(h.ms)<=400?'w':'b');d.title=h?(h.state==='pass'?h.ms+' ms':'失败'):'未取得样本';dots.appendChild(d);}
  const mid=el('span','hp-mid'),nm=el('strong','',r.name);
  const grpText=isOverseas?'':'强制直连'; /* HP_REBUILD_V2 PassWall style: overseas icon+latency+dots only */
  const grp=el('span','hp-grp',grpText+(r.via&&r.via!==r.outbound?' → '+r.via:''));
  mid.append(nm,grp,dots);
  const level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  const word={restricted:'受限',http:'HTTP '+r.status,timeout:'超时',failed:'失败',unknown:'待测',invalid:'无效'}[r.state];
  const val=el('span','hp-val');if(r.state==='pass'&&valid){val.append(el('b',level,String(r.ms)),el('i','','ms'));}else val.append(el('b',level,word||'待测'));
  if(r.state==='restricted'&&valid)val.append(el('i','',' '+r.ms+'ms'));
  c.append(badge,mid,val);
  c.title=(stale?'历史样本\n':'')+(r.group?'测速分组：'+r.group+(r.outbound?' ('+r.outbound+')':'')+'\n':'')+(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 const ZH_LOC={CN:'中国',HK:'中国香港',TW:'中国台湾',JP:'日本',SG:'新加坡',KR:'韩国',US:'美国',GB:'英国',DE:'德国',FR:'法国',NL:'荷兰',RU:'俄罗斯',CA:'加拿大',AU:'澳大利亚',IN:'印度',IT:'意大利',ES:'西班牙',VN:'越南',TH:'泰国',MY:'马来西亚',BR:'巴西',TR:'土耳其',FI:'芬兰',SE:'瑞典',CH:'瑞士',PL:'波兰',ID:'印度尼西亚',PH:'菲律宾',AE:'阿联酋',ZA:'南非',MX:'墨西哥',AR:'阿根廷',CL:'智利',NZ:'新西兰',IE:'爱尔兰',AT:'奥地利',BE:'比利时',DK:'丹麦',NO:'挪威',PT:'葡萄牙',CZ:'捷克',RO:'罗马尼亚',UA:'乌克兰',IL:'以色列',EG:'埃及',NG:'尼日利亚',KE:'肯尼亚',PK:'巴基斯坦',BD:'孟加拉国',LK:'斯里兰卡',MM:'缅甸',KH:'柬埔寨',LA:'老挝',MO:'中国澳门'};
 const ZH_CITY={Singapore:'新加坡',Tokyo:'东京',Osaka:'大阪',Seoul:'首尔','Hong Kong':'中国香港',Taipei:'台北',Frankfurt:'法兰克福',London:'伦敦',Paris:'巴黎',Amsterdam:'阿姆斯特丹',Helsinki:'赫尔辛基',Sydney:'悉尼',Mumbai:'孟买',Bangkok:'曼谷','Kuala Lumpur':'吉隆坡',Jakarta:'雅加达',Manila:'马尼拉',Hanoi:'河内','Ho Chi Minh City':'胡志明市',Toronto:'多伦多',Vancouver:'温哥华',Chicago:'芝加哥',Dallas:'达拉斯',Seattle:'西雅图',Denver:'丹佛',Atlanta:'亚特兰大',Miami:'迈阿密',Phoenix:'凤凰城',Ashburn:'阿什本','Los Angeles':'洛杉矶','San Jose':'圣何塞','New York':'纽约',Zurich:'苏黎世',Stockholm:'斯德哥尔摩',Warsaw:'华沙',Milan:'米兰',Madrid:'马德里',Vienna:'维也纳',Brussels:'布鲁塞尔',Copenhagen:'哥本哈根',Oslo:'奥斯陆',Lisbon:'里斯本',Prague:'布拉格',Bucharest:'布加勒斯特',Kyiv:'基辅',Istanbul:'伊斯坦布尔',Dubai:'迪拜',Johannesburg:'约翰内斯堡','Sao Paulo':'圣保罗','São Paulo':'圣保罗',Santiago:'圣地亚哥',Auckland:'奥克兰',Dublin:'都柏林'};
 function zhPlace(loc,colo){const c=ZH_LOC[String(loc||'').toUpperCase()]||'';let city=colo?String(colo).trim():'';if(city&&!/[一-鿿]/.test(city))city=ZH_CITY[city]||'';if(c&&city&&city!==c)return c+' · '+city;return c||city;}
 function cleanOrg(o){return String(o||'').replace(/\bAS\d+\b/gi,'').replace(/^\s*[·\-–—]\s*/,'').replace(/\s*[·\-–—]\s*$/,'').replace(/\s{2,}/g,' ').trim();}
 function card(r,isExit){
  const c=el('button','hp-netq-card'+(selected===r.id?' selected':''));c.type='button';c.dataset.site=r.id;c.setAttribute('aria-pressed',String(selected===r.id));
  const left=el('span'),orgZh=cleanOrg(r.org),placeZh=zhPlace(r.loc,r.colo),status={pass:'实测可达'+(orgZh?' · '+(r.dc===true?'机房地址 · ':r.dc===false?'非机房 · ':'')+orgZh:(placeZh?' · '+placeZh:'')),restricted:'网站受限 · HTTP '+r.status,http:'HTTP '+r.status,timeout:'超时',failed:'连接失败',unknown:'待实测',invalid:'出口回显无效'}[r.state]||'待实测';
  const stale=r.checked&&data.now-r.checked>540;
  const nameParts=String(r.name||'').match(/^(.+?)\s*[（(]([^）)]+)[）)]\s*$/);
  left.append(el('strong','',nameParts?nameParts[1]:r.name));
  if(nameParts)left.append(el('small','hp-exit-note',nameParts[2]));
  left.append(el('small','',(stale?'历史 · ':'')+status));
  const value=el('span'),valid=r.ms!=null&&Number.isFinite(Number(r.ms)),level=stale?'muted':r.state==='pass'?(r.ms<=120?'good':r.ms<=400?'warn':'bad'):r.state==='unknown'?'muted':'bad';
  value.append(el('b',level,valid?String(r.ms):'—'),el('i','','ms'));c.append(left,value);
  if(isExit){const ipb=el('span','hp-netq-ip');if(r.ip){if(r.loc)ipb.append(flag(r.loc));if(placeZh)ipb.append(el('span','',placeZh));ipb.append(el('b','',r.ip));}else ipb.textContent=r.state==='unknown'?'出口 IP 待实测':'出口 IP 未取到：'+(r.reason||'检测失败');c.append(ipb);}
  c.title=cleanOrg(r.reason||'等待检测')+'\n'+(r.url||'')+(r.checked?'\n'+new Date(r.checked*1000).toLocaleString():'');
  c.addEventListener('click',()=>{selected=r.id;box.querySelectorAll('[data-site]').forEach(n=>{n.classList.toggle('selected',n.dataset.site===selected);n.setAttribute('aria-pressed',String(n.dataset.site===selected));});});return c;
 }
 function draw(){
  /* A round takes at most ~30s; never let the measuring state stick. */
  if(pending&&lastStart&&Date.now()-lastStart>45000)pending=false;
  if(!pending&&!data.running&&/^(正在实测|已启动|正在实时|刚刚已发起)/.test(feedback.textContent||''))feedback.textContent='';
  start.disabled=pending||!!data.running;
  const measure=data.measure||{};
  const node=data.node||{};
  const s=JSON.stringify([data.direct,data.proxy,data.exits,node,data.measure,data.summary,data.ready,data.reason,data.running,pending,(data.direct||[]).concat(data.proxy||[],data.exits||[]).map(r=>!!r.checked&&data.now-r.checked>540)]);
  if(s===lastSig)return;lastSig=s;
  start.textContent=(pending||data.running)?'正在全量实测…':'立即全量测速（海外经当前出站·每轮最多扣3次）';
  fgTitle.textContent='Passwall同款连通检测 · 阿里云直连 / Google·GitHub·YouTube 经当前出站（每轮最多扣3次10W）';
  /* 面板端口 = 核心 api 服务端口（默认 9096）。node.port 是只听本机的 Clash API（面板端口 +1），局域网打不开，不能当面板地址 */
  const dsh=data.dash||{},dport=dsh.port||9096;dash.href='http://'+(window.location.hostname||'10.0.0.1')+':'+dport+'/dashboard/#/groups';
  if(data.dash&&(!dsh.lan||!dsh.ui)){dash.textContent='分组面板未开放';dash.title='核心的面板服务现在只听本机：路由器上没有面板文件 /etc/homeproxy/dashboard/index.html。到「HomeProxy → 客户端设置 → 面板」下载/更新面板并重启 HomeProxy 后，用 :'+dport+' 打开（:'+(dport+1)+' 是只给本机用的 Clash API，局域网本来就打不开）';}
  else{dash.textContent='分组面板 (:'+dport+')';dash.title='新标签页打开核心自带的分组面板';}
  path.textContent=node.ok?'全局默认出站：'+node.tag+(node.server&&node.server!=='动态分组调度'?' · 服务器 '+node.server+(node.port_num?':'+node.port_num:''):'')+' · 协议 '+node.protocol+' · 海外测速：'+(measure.label||'Passwall同款经当前出站真测（每轮最多扣3次10W）'):'代理核心状态：'+(node.reason||'等待读取');
  summary.textContent=/未找到|公共隧道/.test(data.summary||data.reason||'')?'旧测速结果已作废，点「立即全量测速」经当前出站重测（每轮最多扣3次10W）':(data.ready?(data.summary||'打开页面自动检测，约每60秒一轮；也可手动检测'):(data.reason||'检测路径尚未就绪'));
  const direct=data.direct||SITES.slice(0,1).map(t=>({id:t[0],name:t[1],state:'unknown'})),proxy=data.proxy||SITES.slice(1).map(t=>({id:t[0],name:t[1],state:'unknown'}));
  cn.replaceChildren(...direct.map(r=>siteCard(r,false)));fg.replaceChildren(...proxy.map(r=>siteCard(r,true)));
  exits.replaceChildren(...(data.exits||[{id:'exit-direct',name:'国内直连出口',state:'unknown'},{id:'exit-proxy',name:'公共直连出口（回显不经出站，不扣10W）',state:'unknown'}]).map(r=>card(r,true)));
  detail.textContent=direct.concat(proxy,data.exits||[]).map(r=>{if(/未找到|公共隧道/.test((r.group||'')+(r.reason||''))){r=Object.assign({},r,{group:'Passwall同款经当前出站真测',reason:'旧结果已作废，重新测速'});}return (r.name||r.id)+(r.group?' ['+r.group+']':'')+' · '+(r.checked?new Date(r.checked*1000).toLocaleString():'未测')+' · '+(r.ms==null?'—':r.ms)+' ms · '+(r.reason||'')+'\n'+(r.url||'')+'\n历史：'+(r.history||[]).map(h=>(h.state==='pass'?h.ms+' ms':h.state)+' @ '+new Date(h.checked*1000).toLocaleTimeString()).join(' / ');}).join('\n\n');
 }
 function read(){
  if(reading)return Promise.resolve();reading=true;
  return fs.exec(SCRIPT,['status']).then(r=>{if(r.code)throw Error('检测脚本退出码 '+r.code+(r.stderr?'：'+String(r.stderr).trim().slice(0,160):''));const next=JSON.parse(r.stdout||'{}');if(!next||next.schema!==1)throw Error('结果格式异常');data=next;if(!data.running)pending=false;draw();/* 页面可见时自动检测；页面关闭后不再启动新一轮 */}).catch((e)=>{if(pending&&lastStart&&Date.now()-lastStart>45000){pending=false;draw();}const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent=(n==='PermissionError'||/permission|denied|access/i.test(m))?'读取状态失败：当前登录会话没有执行检测脚本的权限（会话是加入检测功能之前登录的）。请在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant 后刷新页面，或退出 LuCI 重新登录。':(n==='NotFoundError'||/not ?found|no such/i.test(m))?'读取状态失败：找不到检测脚本 /etc/homeproxy/scripts/hp-netq.sh，请重新运行一次 homeproxy-ui-layer.sh install。':(/timeout|timed out/i.test(m))?'读取状态超时：路由器忙（核心刚启动或订阅更新中），稍后会自动重试。':'读取状态失败：'+m;}).finally(()=>{reading=false;});
 }
 function run(){
  if(pending||data.running)return Promise.resolve();
  if(!data.ready){feedback.textContent=data.reason||'HomeProxy 核心尚未就绪，请先启动 HomeProxy。';return Promise.resolve();}
  pending=true;lastStart=Date.now();draw();feedback.textContent='正在实测阿里云（直连）+ 海外 3 站（经当前出站真测，本轮最多扣3次10W）+ 两路出口 IP…';
  return fs.exec(SCRIPT,['start']).then(r=>{feedback.textContent=(r.stdout||'已启动实时全量测速').trim();return read();}).catch((e)=>{pending=false;draw();const m=String(e&&e.message||e||''),n=String(e&&e.name||'');feedback.textContent='请求测速失败（未改动节点和分流规则）：'+((n==='PermissionError'||/permission|denied|access/i.test(m))?'当前登录会话没有启动检测脚本的权限，请退出 LuCI 重新登录，或在路由器执行 sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh regrant':(/timeout|timed out/i.test(m))?'路由器响应超时，稍后再试':(n?n+'：':'')+m);});
 }
 start.addEventListener('click',run);
 /* Visible client page only: start once ready, then at most once per minute.
    The router enforces a shared lock across tabs. No new request after detach. */
 function tick(){
  if(!box.isConnected || document.hidden) return Promise.resolve();
  return read().then(()=>{
   if(autoOn && box.isConnected && !document.hidden && data.ready && !data.running && !pending && Date.now()-lastStart>=60000) return run();
  });
 }
 draw();tick();
 poll.add(tick,3);
}
return baseclass.extend({attach:attach});
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-node-extras.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require form';
'require fs';
'require uci';
'require ui';
'require dom';
'require rpc';

/* HP_IMPORT_SUB_FIX_V1 HP_IMPORT_SUB_FIX_V2: import share links / subscription update robustness */
const hpCallUciCommit = rpc.declare({ object: 'uci', method: 'commit', params: [ 'config' ], reject: true });
let hpCurrentMap = null;
const HP_NOTICE_KEY = 'hp-node-notice';

function hpErrText(err) {
  if (!err) return '未知错误';
  if (typeof err === 'string') return err;
  return err.message || String(err);
}

/* Persist pending UI edits (e.g. a just-typed subscription URL) and commit them, because the
   background updater only reads the committed /etc/config/homeproxy. Only the options of the
   subscription section are parsed: map.save() would parse and re-render every node grid, which
   froze the browser for tens of seconds with a few hundred nodes. */
function hpParseSubscriptionOptions() {
  const map = hpCurrentMap;
  if (!map || !Array.isArray(map.children)) return Promise.resolve();
  const sec = map.children.filter((c) => c && c.section === 'subscription')[0];
  if (!sec || !Array.isArray(sec.children)) return Promise.resolve();
  const tasks = [];
  for (const opt of sec.children) {
    if (!opt || opt.subsection || opt instanceof form.Button || typeof opt.parse !== 'function') continue;
    try { tasks.push(Promise.resolve(opt.parse('subscription'))); } catch (e) { tasks.push(Promise.reject(e)); }
  }
  return Promise.all(tasks);
}

/* HP_UCI_CHUNK_V1: LuCI 把同一帧里的 RPC 合并成一个 POST 发给 uhttpd 的 /ubus，uhttpd 对单个 POST 有 64KB
   上限（超过直接断开连接 → ERR_CONNECTION_RESET / 「No related RPC reply」）。「移除全部订阅的节点」
   「删除选中」一次几百个 uci delete 正好超过。这里接管 uci.save()：
   - 大批量删除整个节点：交给路由器本地一次 uci batch 删除并提交（几百个也只要一两秒）；
   - 其余 RPC 分批发送，每批不超过 24KB / 40 个，一批完成再发下一批；
   - 重发时「节点已不存在」不算失败，避免半途失败后再也保存不了。 */
const HP_BATCH_BYTES = 24000, HP_BATCH_MAX = 40, HP_SERVER_RM_MIN = 20;
const HP_RM_SCRIPT = '/etc/homeproxy/scripts/start_subscription_update.sh';

function hpRunBatches(jobs) {
  const out = new Array(jobs.length);
  let i = 0;
  const next = () => {
    if (i >= jobs.length) return Promise.resolve(out);
    const start = i;
    let bytes = 0;
    while (i < jobs.length && i - start < HP_BATCH_MAX && (i === start || bytes + jobs[i].size <= HP_BATCH_BYTES)) {
      bytes += jobs[i].size;
      i++;
    }
    return Promise.all(jobs.slice(start, i).map((j, k) => j.run().then((r) => { out[start + k] = r; }))).then(next);
  };
  return next();
}

function hpNotFound(err) {
  return /ubus code 4\b|Resource not found|Not found/i.test(hpErrText(err));
}

/* 整节删除的 node 节点 ≥ 20 个时，交给路由器本地删除并提交；脚本不支持（旧版）时返回 false，走 RPC 分批。 */
function hpServerRemoveNodes(self, conf) {
  const st = self.state;
  const d = st.deletes[conf], v = st.values[conf] || {}, n = st.creates[conf] || {};
  if (!d) return Promise.resolve(false);
  const sids = Object.keys(d).filter((sid) => d[sid] === true && !n[sid] && v[sid] && v[sid]['.type'] === 'node' && /^[A-Za-z0-9_]+$/.test(sid));
  if (sids.length < HP_SERVER_RM_MIN) return Promise.resolve(false);
  const parts = [];
  for (let i = 0; i < sids.length; i += 200) parts.push(sids.slice(i, i + 200)); /* rpcd file exec 最多 254 个参数 */
  let ok = true;
  return parts.reduce((p, part) => p.then(() => {
    if (!ok) return;
    return L.resolveDefault(fs.exec(HP_RM_SCRIPT, [ '--remove-nodes' ].concat(part)), null).then((res) => {
      if (!res || res.code !== 0 || !/^removed \d+/.test(String(res.stdout || ''))) { ok = false; return; }
      for (const sid of part) { delete d[sid]; delete v[sid]; }
    });
  }), Promise.resolve()).then(() => {
    if (!Object.keys(d).length) delete st.deletes[conf];
    return ok;
  });
}

function hpChunkedSave() {
  const self = this, st = this.state;
  return hpServerRemoveNodes(self, 'homeproxy').then(() => {
    const jobs = [], snew = [], pkgs = {};
    const sz = (o) => 140 + JSON.stringify(o).length;
    for (const conf in st.deletes) {
      for (const sid in st.deletes[conf]) {
        const o = st.deletes[conf][sid];
        const opts = (o === true) ? null : Object.keys(o);
        jobs.push({ size: sz([ conf, sid, opts ]), run: () => self.callDelete(conf, sid, opts).catch((e) => hpNotFound(e) ? null : Promise.reject(e)) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.creates) {
      for (const sid in st.creates[conf]) {
        const sec = st.creates[conf][sid];
        const p = { type: null, name: null, values: {} };
        for (const k in sec) {
          if (k == '.type') p.type = sec[k];
          else if (k == '.create') p.name = sec[k];
          else if (k.charAt(0) != '.') p.values[k] = sec[k];
        }
        snew.push([ sec, jobs.length ]);
        jobs.push({ size: sz(p), run: () => self.callAdd(conf, p.type, p.name, p.values) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.changes) {
      for (const sid in st.changes[conf]) {
        const vals = st.changes[conf][sid];
        jobs.push({ size: sz([ conf, sid, vals ]), run: () => self.callSet(conf, sid, vals) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.reorder) pkgs[conf] = true;
    /* 本地删除已提交、页面上没有别的待保存修改时也要重新载入，让节点列表与路由器一致 */
    if (!Object.keys(pkgs).length && self.loaded && self.loaded.homeproxy) pkgs.homeproxy = true;
    return hpRunBatches(jobs).then((res) => {
      for (const [ sec, idx ] of snew) sec['.name'] = res[idx];
      return self.reorderSections();
    }).then(() => {
      const list = Object.keys(pkgs);
      self.unload(list);
      return self.load(list);
    });
  });
}

if (!uci.__hpChunkedSave) {
  uci.__hpChunkedSave = true;
  uci.save = hpChunkedSave;
}

/* HP_COMMIT_LIGHT_V1: 「只更新此订阅」前的保存/提交。
   原来固定走 uci.save() + uci.commit：uci.save() 结束时会把整个 homeproxy 配置（几百个节点时近 1MB）
   重新 uci get 一遍，还会和同一帧里的其它请求（读日志等）合并成一个批量 RPC，路由器回不出合法的
   JSON 数组时 LuCI 只报「No related RPC reply」。现在：
   - 页面和会话里都没有待保存的修改 → 不保存、不提交，直接去更新；
   - 只有选项修改/删除 → 只发这几个 set/delete，不重新载入整个配置；
   - 新建节点（导入分享链接）等其它情况才用 uci.save()；
   - 每一步网络类失败自动重试一次，错误里写清楚是哪一步。 */
const hpCallUciChanges = rpc.declare({ object: 'uci', method: 'changes', params: [ 'config' ], expect: { '': {} } });

function hpPendingKinds(conf) {
  const st = uci.state || {};
  const has = (k) => !!(st[k] && st[k][conf] && Object.keys(st[k][conf]).length);
  return { creates: has('creates'), changes: has('changes'), deletes: has('deletes'), reorder: has('reorder') };
}

function hpRetryable(err) {
  return /No related RPC reply|timed out|timeout|XHR|HTTP error|aborted|Failed to fetch|NetworkError/i.test(hpErrText(err));
}

function hpStep(name, fn) {
  const run = (left) => Promise.resolve().then(fn).catch((err) => {
    if (left > 0 && hpRetryable(err))
      return new Promise((r) => setTimeout(r, 1500)).then(() => run(left - 1));
    const e = new Error(name + '：' + hpErrText(err));
    e.hpStep = name;
    throw e;
  });
  return run(1);
}

/* 只发选项级 set/delete，然后把结果并入本地缓存，省掉 uci.save() 的整份重新载入。 */
function hpLightSave(conf) {
  const st = uci.state;
  const c = Object.assign({}, st.changes[conf] || {});
  const d = Object.assign({}, st.deletes[conf] || {});
  const tasks = [];
  for (const sid in d)
    tasks.push(d[sid] === true ? uci.callDelete(conf, sid, null) : uci.callDelete(conf, sid, Object.keys(d[sid])));
  for (const sid in c)
    tasks.push(uci.callSet(conf, sid, c[sid]));
  return Promise.all(tasks).then(() => {
    const v = st.values[conf] || {};
    for (const sid in d) {
      if (d[sid] === true) delete v[sid];
      else if (v[sid]) for (const o in d[sid]) delete v[sid][o];
    }
    for (const sid in c) {
      if (!v[sid]) continue;
      for (const o in c[sid]) {
        if (c[sid][o] == null) delete v[sid][o];
        else v[sid][o] = c[sid][o];
      }
    }
    if (st.changes[conf]) for (const sid in c) delete st.changes[conf][sid];
    if (st.deletes[conf]) for (const sid in d) delete st.deletes[conf][sid];
  });
}

function hpCommitConfig() {
  const conf = 'homeproxy';
  let local = false;
  return hpParseSubscriptionOptions().catch((err) => {
    throw new Error('页面上有字段未通过校验（比如订阅地址格式不对），请先修正：' + hpErrText(err));
  }).then(() => {
    const k = hpPendingKinds(conf);
    local = k.creates || k.changes || k.deletes || k.reorder;
    if (!local) return null;
    if (k.creates || k.reorder || k.deletes) return hpStep('保存修改', () => uci.save());
    return hpStep('保存修改', () => hpLightSave(conf));
  }).then(() => L.resolveDefault(hpCallUciChanges(conf), null)).then((res) => {
    /* 会话里确认没有未提交的修改：不提交（查询失败/回复异常时照常提交） */
    const pending = res && res.changes;
    if (!local && Array.isArray(pending) && !pending.length) return null;
    return hpStep('提交配置', () => hpCallUciCommit(conf));
  }).catch((err) => {
    if (err && /未通过校验/.test(err.message || '')) throw err;
    console.error('[homeproxy-ui] commit', err);
    throw new Error('写入配置失败：' + hpErrText(err));
  }).then(() => L.resolveDefault(fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh'), null)).then(() => {
    try { return Promise.resolve(ui.changes.init()).catch(() => null); } catch (e) { return null; }
  });
}

/* Toasts pinned to the bottom-right of the viewport: visible wherever the page is scrolled. */
function hpToastBox() {
  let box = document.getElementById('hp-toast-box');
  if (!box) {
    box = E('div', { id: 'hp-toast-box', style: 'position:fixed;right:18px;bottom:18px;z-index:30000;display:flex;flex-direction:column;align-items:flex-end;gap:8px;max-width:min(480px,calc(100vw - 36px));max-height:70vh;overflow:auto;pointer-events:none' });
    document.body.appendChild(box);
  }
  /* Stay above the sticky 保存/应用/复位 bar so it remains clickable. */
  const bar = document.querySelector('.cbi-page-actions');
  if (bar) {
    const r = bar.getBoundingClientRect();
    const fixed = /fixed|sticky/.test(getComputedStyle(bar).position) && r.top < window.innerHeight && r.bottom > 0;
    box.style.bottom = (fixed ? Math.max(18, Math.round(window.innerHeight - r.top) + 10) : 18) + 'px';
  }
  return box;
}

const HP_TOAST_COLORS = { info: '#1a73e8', done: '#1e8e3e', error: '#d93025' };

function hpNotify(content, kind, timeout) {
  const text = (content && content.textContent != null) ? content.textContent : String(content == null ? '' : content);
  if (!kind) kind = /失败|错误|超时|无法/.test(text) ? 'error' : 'info';
  const body = E('div', { style: 'flex:1;min-width:0;white-space:pre-wrap;word-break:break-word' }, [ content ]);
  const toast = E('div', { class: 'hp-toast', style: 'pointer-events:auto;display:flex;gap:10px;align-items:flex-start;padding:10px 12px;border-radius:12px;box-shadow:0 8px 28px rgba(0,40,90,.28);background:rgba(255,255,255,.98);color:#0b2545;font-size:13px;line-height:1.55;font-weight:600;border-left:5px solid ' + HP_TOAST_COLORS[kind] });
  const close = E('button', { type: 'button', title: '关闭', style: 'flex:none;border:0;background:transparent;font-size:18px;line-height:1;cursor:pointer;color:#5f6b7a;padding:0 2px', click: () => toast.remove() }, '×');
  toast.appendChild(body);
  toast.appendChild(close);
  hpToastBox().appendChild(toast);
  if (timeout === undefined) timeout = kind === 'error' ? 0 : 12000;
  let timer = timeout ? setTimeout(() => toast.remove(), timeout) : null;
  return {
    toast,
    update(newContent, newKind, newTimeout) {
      body.textContent = '';
      body.appendChild(typeof newContent === 'string' ? document.createTextNode(newContent) : newContent);
      if (newKind) toast.style.borderLeftColor = HP_TOAST_COLORS[newKind] || HP_TOAST_COLORS.info;
      if (timer) { clearTimeout(timer); timer = null; }
      if (newTimeout) timer = setTimeout(() => toast.remove(), newTimeout);
    }
  };
}

/* Status line directly under the button that was clicked. */
function hpInline(btn) {
  if (!btn || !btn.closest) return null;
  const field = btn.closest('.cbi-value-field') || btn.parentNode;
  if (!field) return null;
  let line = field.querySelector('.hp-inline-status');
  if (!line) {
    line = E('div', { class: 'hp-inline-status', style: 'margin-top:6px;font-size:13px;font-weight:700;white-space:pre-wrap;word-break:break-word' });
    field.appendChild(line);
  }
  return line;
}

/* Turn updater log lines into short Chinese explanations. */
function hpHumanize(line) {
  line = String(line || '').replace(/^.*\[SUBSCRIBE\]\s*/, '').trim();
  if (!line) return '';
  let m = line.match(/^(.*?)Failed to fetch resources from (\S+):\s+(.*)$/);
  if (m) m = [ m[0], m[2], m[3], m[1] ];
  if (m) {
    let host = m[1];
    try { host = new URL(m[1]).hostname; } catch (e) { }
    const d = m[2];
    let why = '连接失败';
    if (/exit status 4\b/.test(d)) why = '直连不通（网络/DNS 被阻断或超时）';
    else if (/exit status 5\b/.test(d)) why = 'SSL 证书校验失败';
    else if (/exit status 8\b/.test(d)) why = '服务器返回错误（地址失效或需要 token）';
    else if (/exit status 6\b/.test(d)) why = '需要认证';
    if (/127\.0\.0\.1:5330|over proxy 127\.0\.0\.1/.test(d)) why += '；走本地代理也失败（HomeProxy 未运行或代理节点不可用）';
    return (m[3] || '') + '拉取失败 ' + host + '：' + why;
  }
  if ((m = line.match(/^Successfully fetched (\d+) nodes of total (\d+) from (\S+?)\.?$/))) {
    let host = m[3];
    try { host = new URL(m[3]).hostname; } catch (e) { }
    return '已获取 ' + host + '：' + m[1] + ' 个节点（原始 ' + m[2] + ' 条）';
  }
  if ((m = line.match(/^(\d+) nodes added, (\d+) removed, (\d+) modified/))) return '新增 ' + m[1] + '，删除 ' + m[2] + '，修改 ' + m[3];
  if (/no valid node found/i.test(line)) return '没有拿到可用节点，原有节点已保留';
  if (/^Update failed; no valid subscription node was fetched/.test(line)) return '没有拿到可用节点，原有节点已保留，HomeProxy 未重启';
  if (/^Successfully updated subscriptions/.test(line)) return '订阅更新完成';
  if (/restart deferred/.test(line)) return '节点已保存；队列里的订阅全部更新完后统一重启一次 HomeProxy（只断一次网，配置没变就不重启）';
  if (/^Restarting service once/.test(line)) return '正在统一重启 HomeProxy（全部订阅只重启这一次）…';
  if (/^HomeProxy restarted after subscription updates/.test(line)) return 'HomeProxy 已统一重启';
  if (/^Restarting service/.test(line)) return '正在重启 HomeProxy…';
  if (/do not affect the running configuration/.test(line)) return '订阅变化没有影响正在使用的配置，HomeProxy 未重启（没有断网）';
  if ((m = line.match(/^Main proxy fetch failed .*retrying/))) return '经主代理拉取失败，1.5 秒后重试…';
  if (/^Subscription fetched through existing main proxy/.test(line)) return '订阅已通过现有主代理组拉取';
  if ((m = line.match(/^Direct fetch failed .*retrying/))) return '直连失败，1.5 秒后重试…';
  if ((m = line.match(/^Direct retry failed .*local mixed proxy/))) return '直连重试失败，改走本地代理…';
  if ((m = line.match(/^Adding node: (.*)\.$/))) return '新增节点：' + m[1];
  if ((m = line.match(/^Removing node: (.*)\.$/))) return '移除节点：' + m[1];
  if ((m = line.match(/^Skipping duplicate endpoint.*: (.*)\.$/))) return '跳过重复节点：' + m[1];
  if ((m = line.match(/^Skipping blacklist node: (.*)\.$/))) return '按关键词过滤：' + m[1];
  if ((m = line.match(/^Skipping endpoint already owned by another subscription: (.*?)\.?$/))) return '与其他订阅重复，跳过：' + m[1];
  return line;
}

function hpHumanizeAll(text) {
  return String(text || '').split('\n').map(hpHumanize).filter(Boolean)
    .filter((v, i, a) => a.indexOf(v) === i).join('\n');
}

function hpSetInline(line, text, kind) {
  if (!line) return;
  line.textContent = text;
  line.style.color = HP_TOAST_COLORS[kind] || HP_TOAST_COLORS.info;
}

function hpQueueNotice(text) {
  try { sessionStorage.setItem(HP_NOTICE_KEY, text); } catch (e) { }
}

function hpShowQueuedNotice() {
  let text = null;
  try { text = sessionStorage.getItem(HP_NOTICE_KEY); sessionStorage.removeItem(HP_NOTICE_KEY); } catch (e) { }
  if (text)
    hpNotify(text, /失败|无法解析/.test(text) ? 'error' : 'done', 20000);
}

/* Split pasted text into share links: one per line, several per line separated by
   whitespace, or a base64-encoded subscription blob. Raw spaces inside a #label are kept. */
function hpSplitLinks(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '').trim();
  if (!raw) return [];
  const scheme = /[a-z][a-z0-9+.-]*:\/\//i;
  let lines = raw.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
  if (!lines.some((l) => scheme.test(l))) {
    try {
      let b = raw.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
      while (b.length % 4) b += '=';
      const bin = atob(b);
      const decoded = new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
      if (scheme.test(decoded))
        lines = decoded.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
    } catch (e) { }
  }
  const out = [];
  for (const line of lines)
    for (const part of line.split(/\s+(?=[a-z][a-z0-9+.-]*:\/\/)/i))
      if (part.trim()) out.push(part.trim());
  return out.filter((v, i, a) => a.indexOf(v) === i);
}

/* A literal '%' or broken escape in the #label made decodeURIComponent() throw and
   silently abort the whole import in the original handler. */
function hpSanitizeLink(link) {
  const i = link.indexOf('#');
  if (i < 0) return link;
  const frag = link.slice(i + 1);
  try { decodeURIComponent(frag); return link; } catch (e) { }
  return link.slice(0, i + 1) + encodeURIComponent(frag);
}

function hpNodeKey(c) {
  /* HP_DUP_ALIAS_V1：别名/名称算进键，同域名不同项目不算重复、不跳过 */
  return [ c.label || '', c.type, c.address, c.port, c.uuid || c.password || '', c.ws_path || c.http_path || c.grpc_servicename || '',
    c.ws_host || c.httpupgrade_host || '', c.tls_sni || '', c.masque_link || '' ].map((v) => Array.isArray(v) ? v.join(',') : (v == null ? '' : String(v))).join('|');
}

function installLinkImport(ss, config, features, parseShareLink, md5) {
  ss.handleLinkImport = function() {
    const textarea = new ui.Textarea('', { rows: 10, placeholder: 'vless://…  vmess://…  ss://…  trojan://…  hysteria2://…（每行一条，也可粘贴 base64 订阅内容）' });
    const status = E('div', { class: 'hp-import-status', style: 'margin:.6em 0;white-space:pre-wrap;font-weight:600' });
    const setStatus = (text, bad) => {
      status.textContent = text || '';
      status.style.color = bad ? '#d93025' : '';
    };
    let busy = false;

    const doImport = () => {
      if (busy) return;
      const links = hpSplitLinks(textarea.getValue());
      if (!links.length) {
        setStatus('没有输入内容。', true);
        return;
      }
      busy = true;
      setStatus('正在解析 ' + links.length + ' 条链接…');
      const allowInsecure = uci.get(config, 'subscription', 'allow_insecure');
      const packetEncoding = uci.get(config, 'subscription', 'packet_encoding');
      const existingKeys = new Set();
      uci.sections(config, 'node', (n) => existingKeys.add(hpNodeKey(n)));
      let added = 0, duplicate = 0;
      const failed = [];

      links.forEach((link, idx) => {
        let cfg = null;
        try {
          cfg = parseShareLink(hpSanitizeLink(link), features);
        } catch (e) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：' + hpErrText(e));
          return;
        }
        if (!cfg) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：不支持的协议或格式');
          return;
        }
        if (!cfg.label) cfg.label = (cfg.address || 'node') + ':' + (cfg.port || '');
        if (cfg.tls === '1' && allowInsecure === '1') cfg.tls_insecure = '1';
        if ([ 'vless', 'vmess' ].includes(cfg.type)) cfg.packet_encoding = packetEncoding;
        const key = hpNodeKey(cfg);
        if (existingKeys.has(key)) { duplicate++; return; }
        /* Same label used to overwrite an existing node (md5(label) collision): suffix it instead. */
        const base = cfg.label;
        let n = 2, sid = md5(cfg.label);
        while (uci.get(config, sid)) {
          cfg.label = base + ' (' + (n++) + ')';
          sid = md5(cfg.label);
        }
        sid = uci.add(config, 'node', sid);
        Object.keys(cfg).forEach((k) => {
          if (cfg[k] != null && cfg[k] !== '') uci.set(config, sid, k, cfg[k]);
        });
        existingKeys.add(key);
        added++;
      });

      const summary = '新增 ' + added + ' 个节点' + (duplicate ? '，跳过重复 ' + duplicate + ' 个' : '') +
        (failed.length ? '，无法解析 ' + failed.length + ' 条' : '') + '（共 ' + links.length + ' 条）。';
      const failText = failed.length ? '\n' + failed.slice(0, 8).join('\n') + (failed.length > 8 ? '\n…' : '') : '';
      if (!added) {
        busy = false;
        setStatus((duplicate && !failed.length ? '这些节点都已存在，没有新增。' : '没有可导入的节点：') + summary + failText, !duplicate || failed.length);
        return;
      }
      setStatus(summary + '\n正在保存到路由器…');
      return hpCommitConfig(false).then(() => {
        setStatus(summary + '\n已保存，正在刷新页面…');
        hpQueueNotice('导入分享链接：' + summary + failText);
        location.reload();
      }).catch((err) => {
        busy = false;
        console.error('[homeproxy-ui] import', err);
        setStatus('导入失败：' + hpErrText(err) + '\n' + summary + failText, true);
      });
    };

    ui.showModal(_('Import share links'), [
      E('p', _('Support Hysteria, Shadowsocks, Trojan, v2rayN (VMess), and XTLS (VLESS) online configuration delivery standard.')),
      textarea.render(),
      status,
      E('div', { class: 'right' }, [
        E('button', { class: 'btn', click: ui.hideModal }, [ _('Cancel') ]), ' ',
        E('button', { class: 'btn cbi-button-action', click: ui.createHandlerFn(this, doImport) }, [ _('Import') ])
      ])
    ]);
  };
}

function hpReadLastLogLine(skip) {
  return L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    const lines = String(log || '').trim().split('\n').slice(skip || 0).filter((l) => l.indexOf('[SUBSCRIBE]') >= 0);
    return lines.length ? lines[lines.length - 1].replace(/^.*\[SUBSCRIBE\]\s*/, '') : '';
  });
}

const HP_ACTIVE_NOTES = {};

/* Returns true (and flashes the existing toast) when this job is already running. */
function hpAlreadyRunning(title) {
  const n = HP_ACTIVE_NOTES[title];
  if (!n || !n.toast.toast.isConnected) return false;
  const el = n.toast.toast;
  el.animate && el.animate([ { transform: 'scale(1)' }, { transform: 'scale(1.04)' }, { transform: 'scale(1)' } ], { duration: 350 });
  if (!el.parentNode) hpToastBox().appendChild(el);
  return true;
}

function hpReloadButton() {
  return E('button', { type: 'button', class: 'btn cbi-button cbi-button-apply', style: 'margin-top:6px', click: () => location.reload() }, '刷新页面查看新节点');
}

function hpProgressNote(title, anchor) {
  const toast = hpNotify(title + '：正在保存并提交…', 'info', 0);
  const inline = hpInline(anchor);
  hpSetInline(inline, '正在保存并提交…', 'info');
  const t0 = Date.now();
  const note = { skip: 0, toast };
  HP_ACTIVE_NOTES[title] = note;
  if (anchor && anchor.classList) anchor.classList.add('spinning');
  note.ready = L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    note.skip = String(log || '').trim().split('\n').length;
  });
  return Object.assign(note, {
    log: () => hpReadLastLogLine(note.skip),
    info: (text) => {
      toast.update(title + '：' + text, 'info');
      hpSetInline(inline, text, 'info');
    },
    set: (state, extra) => {
      const sec = Math.round((Date.now() - t0) / 1000);
      const t = state + '（已用 ' + sec + ' 秒）' + (extra ? ' — ' + hpHumanize(extra) : '');
      toast.update(title + '：' + t, 'info');
      hpSetInline(inline, t, 'info');
    },
    done: (text, kind, offerReload) => {
      kind = kind || (/失败|超时/.test(text) ? 'error' : 'done');
      text = hpHumanizeAll(text);
      if (HP_ACTIVE_NOTES[title] === note) delete HP_ACTIVE_NOTES[title];
      if (anchor && anchor.classList) anchor.classList.remove('spinning');
      if (offerReload) {
        toast.update(E('div', {}, [ E('div', {}, title + '：' + text), hpReloadButton() ]), kind, 0);
        if (inline) { hpSetInline(inline, text, kind); inline.appendChild(E('div', {}, hpReloadButton())); }
      } else {
        toast.update(title + '：' + text, kind, kind === 'error' ? 0 : 15000);
        hpSetInline(inline, text, kind);
      }
    }
  });
}

function addSubscriptionControls(section, subinfo) {
  window.__hpSubInfo = (subinfo || []).map((i) => ({ hash: i.hash, title: i.title }));
  for (const info of subinfo) {
    const update = section.taboption('subscription', form.Button, '_update_sub_' + info.hash,
      '更新订阅：' + info.title);
    update.inputstyle = 'apply';
    update.inputtitle = function() {
      let count = 0;
      uci.sections('homeproxy', 'node', (node) => {
        if (node.grouphash === info.hash) count++;
      });
      return '只更新此订阅（当前 ' + count + ' 个节点）';
    };
    update.onclick = function(ev) {
      const anchor = (ev && (ev.currentTarget || ev.target)) || document.activeElement;
      if (hpAlreadyRunning('订阅「' + info.title + '」')) return;
      const note = hpProgressNote('订阅「' + info.title + '」', anchor);
      return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate(info.hash, note)).then((res) => {
        if (res.code !== 0) {
          note.done('启动失败：' + (res.stderr || res.stdout || '未知错误'), 'error');
          return;
        }
        watchUpdate(info.hash, info.title, note);
      }).catch((err) => {
        note.done('启动失败：' + hpErrText(err), 'error');
      });
    };

    const week = section.taboption('subscription', form.MultiValue, 'sub_week_' + info.hash,
      '「' + info.title + '」更新星期',
      '点选更新日期；一个都不选 = 每天。只有填写下面的「几点」才会自动更新。');
    week.value('1', '周一');
    week.value('2', '周二');
    week.value('3', '周三');
    week.value('4', '周四');
    week.value('5', '周五');
    week.value('6', '周六');
    week.value('0', '周日');
    week.rmempty = true;
    week.depends('auto_update', '1');
    /* 界面由独立星期按钮接管，不再使用原生 MultiValue 下拉重绘 */
    week.modalonly = false;

    const hours = section.taboption('subscription', form.Value, 'sub_hours_' + info.hash,
      '「' + info.title + '」更新时间（几点）',
      '填 0-23 的整点，多个用英文逗号隔开，例如 3 或 3,15；留空 = 此订阅不自动更新。');
    hours.placeholder = '留空 = 不自动更新';
    hours.rmempty = true;
    hours.depends('auto_update', '1');
    hours.validate = function(_section_id, value) {
      if (!value) return true;
      if (!/^\d{1,2}(\s*,\s*\d{1,2})*$/.test(value.trim()))
        return '请填 0-23 的整点，多个用英文逗号隔开';
      for (const hour of value.split(',')) {
        const n = parseInt(hour.trim(), 10);
        if (n < 0 || n > 23) return '小时必须在 0-23 之间';
      }
      return true;
    };
  }
}

/* HP_START_RECOVER_V1：「启动更新」请求超时 / 被浏览器中断（路由器忙时常见）时，后台往往已经排上队。
   先查后台状态：排队中 / 更新中，或刚刚（这次点击之后）已经出了结果 → 当作启动成功，接着显示进度；
   查不到这次的任务 → 自动再发一次启动（脚本不会重复排队）；再失败才显示「启动失败」。 */
function hpStartUpdate(hash, note) {
  const START = '/etc/homeproxy/scripts/start_subscription_update.sh';
  const t0 = Date.now();
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const check = (left) => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash, 'age' ]).then((res) => {
    const lines = String(res.stdout || '').trim().split('\n');
    const st = lines[0] || '';
    const am = lines.map((l) => l.match(/^@age (\d+)$/)).filter(Boolean)[0];
    const age = am ? +am[1] : Infinity;
    const since = Math.ceil((Date.now() - t0) / 1000) + 5;
    if (st === 'queued' || st === 'running') return true;
    if ((st === 'done' || st === 'error') && age <= since) return true;
    if (left > 0) return wait(3000).then(() => check(left - 1));
    return false;
  }, () => (left > 0) ? wait(3000).then(() => check(left - 1)) : false);
  return fs.exec(START, [ hash ]).catch((err) => {
    if (!hpRetryable(err)) throw err;
    if (note) note.info('启动请求没有及时回应（路由器较忙），正在查看后台是否已经开始…');
    return check(2).then((ok) => {
      if (ok) return { code: 0, stdout: 'queued', recovered: true };
      if (note) note.info('后台还没收到任务，正在重新发送启动请求…');
      return fs.exec(START, [ hash ]).catch((err2) => {
        if (!hpRetryable(err2)) throw err2;
        return check(3).then((ok2) => {
          if (ok2) return { code: 0, stdout: 'queued', recovered: true };
          throw new Error(hpErrText(err2) + '（已重试 1 次；请稍后再点一次，已经排队的任务不会重复）');
        });
      });
    });
  });
}

function waitForUpdate(hash, note) {
  return new Promise((resolve, reject) => {
    let attempts = 0;
    const poll = () => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const state = output.split('\n')[0] || '';
      if (state === 'running' || state === 'queued' || state === 'idle') {
        if (note) note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 900) return setTimeout(poll, 2000);
        return reject(new Error('订阅更新状态等待超时（后台任务可能仍在运行）'));
      }
      if (state === 'done') return resolve(output);
      if (state === 'busy') return reject(new Error('另一个订阅正在更新'));
      if (state === 'error') return reject(new Error(output.split('\n').slice(1).join(' ')));
      if (attempts++ >= 900) return reject(new Error('订阅更新状态等待超时'));
      setTimeout(poll, 2000);
    }).catch((err) => {
      /* 单次读取失败（rpcd 繁忙/连接被断）不终止等待 */
      if (attempts++ < 900) return setTimeout(poll, 3000);
      reject(err);
    });
    setTimeout(poll, 1200);
  });
}

function startAllUpdate() {
  if (hpAlreadyRunning('更新全部订阅')) return Promise.resolve();
  const note = hpProgressNote('更新全部订阅', document.activeElement);
  return note.ready.then(() => hpCommitConfig()).then(() => hpStartUpdate('all', note)).then((res) => {
    if (res.code !== 0) throw new Error(res.stderr || res.stdout || '无法启动后台更新');
    return waitForUpdate('all', note);
  }).then((out) => {
    const summary = String(out || '').split('\n').slice(1).filter(Boolean).join('\n');
    if (note && /restart deferred/.test(String(out || ''))) { hpFollowRestart(note, out); return out; }
    if (note) note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
    return out;
  }, (err) => {
    if (note) note.done('失败：' + hpErrText(err));
    throw err;
  });
}

/* HP_DEFER_RESTART: one clear result line from the updater log ("成功：获取…新增…删除…修改…"). */
function hpResultLine(raw) {
  const t = String(raw || '');
  let fetched = 0, total = 0, any = false;
  t.replace(/Successfully fetched (\d+) nodes of total (\d+)/g, (_m, a, b) => { fetched += +a; total += +b; any = true; return ''; });
  const c = t.match(/(\d+) nodes added, (\d+) removed(?:, (\d+) modified)?/);
  if (!c) return '✅ 更新成功';
  return '✅ 更新成功：' + (any ? '获取 ' + fetched + ' 个节点（原始 ' + total + ' 条），' : '') +
    '新增 ' + c[1] + '，删除 ' + c[2] + '，修改 ' + (c[3] || 0);
}

/* After a queued subscription finishes: show its result at once, then follow the single batch restart. */
function hpFollowRestart(note, raw) {
  let n = 0;
  const res = hpResultLine(raw);
  const poll = () => fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ 'restart' ]).then((r) => {
    const lines = String(r.stdout || '').trim().split('\n');
    const st = lines.shift() || '';
    const msg = lines.join(' ');
    if (st === 'queued' || st === 'running') {
      note.info(res + '\n' + (st === 'queued' ? '⏳ 节点已保存，等队列里其余订阅完成后统一重启一次（没断网）' : '🔄 ' + (msg || '正在统一重启 HomeProxy…')));
      if (n++ < 600) return setTimeout(poll, 3000);
      return note.done(res + '\n统一重启状态等待超时；后台仍会继续。');
    }
    note.done(res + '\n' + (msg || '已应用'), 'done', true);
  }).catch(() => { if (n++ < 600) setTimeout(poll, 4000); else note.done(res + '\n读取统一重启状态失败'); });
  poll();
}

function watchUpdate(hash, title, note) {
  let attempts = 0;
  note = note || hpProgressNote('订阅「' + title + '」');
  const poll = () => {
    fs.exec('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const lines = output.split('\n');
      const state = lines.shift() || '';
      if (state === 'running' || state === 'idle' || state === 'queued') {
        note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 450) setTimeout(poll, 2000);
        else note.done('状态等待超时；后台任务可能仍在运行。');
        return;
      }
      if (state === 'done') {
        if (/restart deferred/.test(output)) return hpFollowRestart(note, output);
        if (/nodes added/.test(output)) return note.done(hpResultLine(output) + '\n节点没有变化，HomeProxy 未重启（没有断网）', 'done', false);
        const summary = lines.filter(Boolean).map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => !/^Skipping /.test(l)).slice(-4).join('\n');
        note.done('完成。' + (summary ? '\n' + summary : ''), 'done', true);
      } else if (state === 'error') {
        note.done('❌ 更新失败（原有节点已保留，HomeProxy 未重启）：' + lines.map((l) => l.replace(/^.*\[SUBSCRIBE\]\s*/, '')).filter((l) => l && !/^Skipping /.test(l)).slice(-3).join('\n'), 'error');
      } else if (state === 'busy') {
        note.done('另一个订阅正在更新，请稍后再试。', 'error');
      } else if (attempts++ < 180) {
        setTimeout(poll, 2000);
      } else {
        note.done('订阅更新状态等待超时；后台任务可能仍在运行。', 'error');
      }
    }).catch((err) => {
      if (attempts++ < 180) setTimeout(poll, 2000);
      else note.done('读取订阅更新状态失败：' + err, 'error');
    });
  };
  setTimeout(poll, 1200);
}

function attachWeekPickers(root) {
  const DAY_OPTS = [
    { v: '1', t: '周一' }, { v: '2', t: '周二' }, { v: '3', t: '周三' },
    { v: '4', t: '周四' }, { v: '5', t: '周五' }, { v: '6', t: '周六' }, { v: '0', t: '周日' }
  ];
  const toList = (v) => {
    if (Array.isArray(v)) return v.map(String).filter(Boolean);
    if (v == null || v === '') return [];
    return String(v).split(/[\s,]+/).filter(Boolean);
  };

  /*
   * 星期选择：不再调用 MultiValue/下拉的 setValue（会触发整控件重绘卡死）。
   * 只维护隐藏 input[name=...] 列表 + uci 缓存；保存时表单照常序列化这些 hidden。
   * 「每天（清空）」= 不写任何星期值（与原定时解析一致）。
   */
  const holders = new Set();
  root.querySelectorAll('.cbi-value[data-name^="sub_week_"]').forEach((cv) => holders.add(cv));
  root.querySelectorAll('[id*="sub_week_"]').forEach((item) => {
    const box = item.matches('.cbi-dropdown, select') ? item : (item.querySelector('.cbi-dropdown, select'));
    if (box) holders.add(box.closest('.cbi-value') || box.parentNode);
  });

  holders.forEach((cv) => {
    if (!cv || cv.dataset.hpWeekPicker === '1') return;
    const name = cv.getAttribute('data-name') || '';
    if (!name.startsWith('sub_week_')) {
      const guess = (cv.querySelector('[name*="sub_week_"]') || {}).name || '';
      if (!guess.includes('sub_week_')) return;
    }
    const optName = name.startsWith('sub_week_') ? name :
      ((cv.querySelector('[name*="sub_week_"]') || {}).name || '').replace(/\[\]$/, '');
    if (!optName) return;

    cv.dataset.hpWeekPicker = '1';

    /* 读出现有值：优先 UCI，其次控件实例，再次已有 hidden */
    let initial = [];
    try {
      const sid = cv.getAttribute('data-section-id') || 'subscription';
      initial = toList(uci.get('homeproxy', sid, optName));
    } catch (e) { }
    if (!initial.length) {
      const box = cv.querySelector('.cbi-dropdown');
      if (box) {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') initial = toList(inst.getValue());
        } catch (e) { }
      }
    }
    if (!initial.length) {
      initial = Array.from(cv.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]'))
        .map((i) => i.value).filter(Boolean);
    }

    const field = cv.querySelector('.cbi-value-field') || cv;
    /* 彻底隐藏原 MultiValue / 下拉 / 多选，避免任何重绘路径 */
    field.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((el) => {
      el.style.setProperty('display', 'none', 'important');
      el.setAttribute('aria-hidden', 'true');
    });

    /* 独立隐藏域容器：表单提交只认这些 input */
    let hidWrap = field.querySelector('.hp-week-hiddens');
    if (!hidWrap) {
      hidWrap = document.createElement('div');
      hidWrap.className = 'hp-week-hiddens';
      hidWrap.style.display = 'none';
      field.appendChild(hidWrap);
    }

    const state = new Set(initial);
    const chips = [];

    const writeHiddens = () => {
      hidWrap.replaceChildren();
      /* 清掉字段里其它同名 hidden，避免重复 */
      field.querySelectorAll('input[type="hidden"][name="' + optName + '"], input[type="hidden"][name="' + optName + '[]"]').forEach((n) => {
        if (!hidWrap.contains(n)) n.remove();
      });
      const ordered = DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      ordered.forEach((v) => {
        const inp = document.createElement('input');
        inp.type = 'hidden';
        inp.name = optName;
        inp.value = v;
        hidWrap.appendChild(inp);
      });
      try {
        const sid = cv.getAttribute('data-section-id') || 'subscription';
        uci.set('homeproxy', sid, optName, ordered.length ? ordered : null);
      } catch (e) { }
    };

    const syncChips = () => {
      chips.forEach((c) => c.el.classList.toggle('on', state.has(c.v)));
    };

    const picker = document.createElement('div');
    picker.className = 'hp-week-picker';
    DAY_OPTS.forEach((o) => {
      const chip = document.createElement('button');
      chip.type = 'button';
      chip.className = 'hp-week-chip';
      chip.textContent = o.t;
      chip.addEventListener('click', (ev) => {
        ev.preventDefault();
        ev.stopPropagation();
        if (state.has(o.v)) state.delete(o.v); else state.add(o.v);
        writeHiddens();
        syncChips();
      });
      picker.appendChild(chip);
      chips.push({ v: o.v, el: chip });
    });
    const all = document.createElement('button');
    all.type = 'button';
    all.className = 'hp-week-chip all';
    all.textContent = '每天（清空）';
    all.addEventListener('click', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      state.clear();
      writeHiddens();
      syncChips();
    });
    picker.appendChild(all);

    /* 插在字段最前，不碰原控件实例 */
    field.insertBefore(picker, field.firstChild);
    writeHiddens();
    syncChips();
    const hookValue = () => {
      const val = () => DAY_OPTS.map((o) => o.v).filter((v) => state.has(v));
      cv.querySelectorAll('.cbi-dropdown, select[multiple], .cbi-dynlist').forEach((box) => {
        try {
          const inst = dom.findClassInstance(box);
          if (inst && typeof inst.getValue === 'function') inst.getValue = val;
        } catch (e) { }
      });
    };
    hookValue();
  });
}

/* HP_SUB_NODE_DELETE_V1：批量选择条改成可重挂（节点表格是切标签时才渲染的，原来只在 attach 时试一次、
 * 那时一行都没有就永远不出现）；另外把「订阅已删除的孤儿节点」单独分成一个范围，方便一键清掉。 */
function attachBatchSelector(root, config, map) {
  /* HP_SUB_NODE_DELETE_V1.1：只认 node 类型的行。订阅设置那一节的行同样带 data-section-id，
   * 不过滤的话操作条会被塞进订阅标签里，节点这边只剩勾选框、看不到删除按钮（实机已证实）。 */
  const nodeIds = new Set();
  try { uci.sections(config, 'node', (sec) => nodeIds.add(sec['.name'])); } catch (e) { }
  const rows = Array.from(root.querySelectorAll('tr[data-section-id]')).filter((r) => nodeIds.has(r.getAttribute('data-section-id')));
  if (!rows.length) return;
  if (rows.every((r) => r.querySelector('.hp-node-checkbox-cell'))) return;
  const oldBar = root.querySelector('.hp-node-batchbar');
  if (oldBar) oldBar.remove();
  const css = document.createElement('style');
  css.textContent = `.hp-node-batchbar{display:flex;flex-wrap:wrap;gap:7px;align-items:center;margin:8px 0 12px}.hp-node-batchbar button{cursor:pointer}.hp-node-batchbar .hp-count{font-weight:800;margin-left:auto}.hp-node-check{width:16px;height:16px;cursor:pointer}.hp-node-checkbox-cell{width:32px;text-align:center}.hp-grp-hide{display:none !important}.hp-node-scope{min-width:220px;max-width:100%}`;
  root.appendChild(css);
  const bar = document.createElement('div');
  bar.className = 'hp-node-batchbar';
  const count = document.createElement('span');
  count.className = 'hp-count';
  function button(label, action, style) {
    const el = document.createElement('button');
    el.type = 'button';
    el.className = 'cbi-button ' + (style || '');
    el.textContent = label;
    el.addEventListener('click', action);
    bar.appendChild(el);
    return el;
  }
  const boxes = new Map();
  let lastIndex = -1;
  let scope = '';
  const subs = Array.isArray(window.__hpSubInfo) ? window.__hpSubInfo : [];
  const known = new Set(subs.map((i) => i.hash));
  const groupOf = (id) => {
    let g = '';
    try { g = uci.get(config, id, 'grouphash') || ''; } catch (e) { }
    if (g && known.has(g)) return g;
    return g ? '_orphan' : '_manual';
  };
  const inScope = (id) => scope === '' || groupOf(id) === scope;
  const scopeSel = document.createElement('select');
  scopeSel.className = 'hp-node-scope';
  const addOpt = (value, text) => { const o = document.createElement('option'); o.value = value; o.textContent = text; scopeSel.appendChild(o); };
  const gcount = Object.create(null);
  rows.forEach((row) => { const g = groupOf(row.getAttribute('data-section-id')); gcount[g] = (gcount[g] || 0) + 1; });
  addOpt('', '范围：全部节点（' + rows.length + '）');
  addOpt('_manual', '范围：手动添加（' + (gcount._manual || 0) + '）');
  if (gcount._orphan) addOpt('_orphan', '范围：孤儿节点（订阅已删除）（' + gcount._orphan + '）');
  subs.forEach((i) => addOpt(i.hash, '范围：订阅 ' + i.title + '（' + (gcount[i.hash] || 0) + '）'));
  bar.appendChild(scopeSel);
  function applyScope() {
    rows.forEach((row) => {
      const hide = !inScope(row.getAttribute('data-section-id'));
      row.classList.toggle('hp-grp-hide', hide);
      if (hide) row.style.setProperty('display', 'none', 'important'); else row.style.removeProperty('display');
    });
    updateCount();
  }
  scopeSel.addEventListener('change', () => { scope = scopeSel.value; applyScope(); });
  function updateCount() {
    const n = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).length;
    count.textContent = '已选 ' + n + ' 个节点（当前范围）';
  }
  const tables = new Set();
  rows.forEach((row, index) => {
    const id = row.getAttribute('data-section-id');
    if (!id || boxes.has(id)) return;
    const cell = document.createElement('td');
    cell.className = 'hp-node-checkbox-cell';
    const box = document.createElement('input');
    box.type = 'checkbox';
    box.className = 'hp-node-check';
    box.setAttribute('aria-label', '选择节点 ' + id);
    box.addEventListener('click', (event) => {
      if (event.shiftKey && lastIndex >= 0) {
        const start = Math.min(lastIndex, index), end = Math.max(lastIndex, index);
        for (let i = start; i <= end; i++) {
          const item = boxes.get(rows[i].getAttribute('data-section-id'));
          if (item) item.checked = box.checked;
        }
      }
      lastIndex = index;
      updateCount();
    });
    cell.appendChild(box);
    row.insertBefore(cell, row.firstChild);
    boxes.set(id, box);
    const table = row.closest('table');
    if (table) tables.add(table);
  });
  for (const table of tables) {
    const header = table.querySelector('thead tr');
    if (header && !header.querySelector('.hp-node-checkbox-cell')) {
      const th = document.createElement('th');
      th.className = 'hp-node-checkbox-cell';
      header.insertBefore(th, header.firstChild);
    }
  }
  button('全选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = true; }); updateCount(); });
  button('反选', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = !box.checked; }); updateCount(); });
  button('清空', () => { boxes.forEach((box, id) => { if (inScope(id)) box.checked = false; }); updateCount(); });
  button('删除选中', () => {
    const ids = Array.from(boxes.entries()).filter(([id, box]) => box.checked && inScope(id)).map(([id]) => id);
    if (!ids.length || !confirm('确定删除选中的 ' + ids.length + ' 个节点？')) return;
    for (const id of ids) uci.remove(config, id);
    map.save(null, true).then(() => ui.changes.apply(true)).catch((err) => {
      hpNotify(E('p', '批量删除失败：' + err));
    });
  }, 'cbi-button-reset');
  bar.appendChild(count);
  updateCount();
  const firstTable = rows[0].closest('table');
  const section = (firstTable && firstTable.closest('.cbi-section')) || (firstTable && firstTable.parentNode) || root;
  section.insertBefore(bar, firstTable || section.firstChild);
}

function attach(root, config, map) {
  if (!root) return;
  if (map) hpCurrentMap = map;
  hpShowQueuedNotice();
  if (map && !map._hpSubscriptionSchedulerWrapped) {
    const originalSave = map.save;
    map.save = function(cb, silent) {
      return originalSave.call(this, cb, silent).then((result) =>
        fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh').then(() => result));
    };
    map._hpSubscriptionSchedulerWrapped = true;
  }
  /* m.render() 已完成后挂接一次即可；移除重复的 600ms/2s 全表扫描。 */
  attachWeekPickers(root);
  if (!window.__hpWeekWatch && window.MutationObserver) {
    window.__hpWeekWatch = true;
    let busy = false;
    const run = () => {
      if (busy) return;
      const rows = document.querySelectorAll('.cbi-value[data-name^="sub_week_"]');
      if (!rows.length) return;
      busy = true;
      try {
        let need = false;
        rows.forEach((cv) => {
          if (!cv.querySelector('.hp-week-picker')) {
            if (cv.dataset.hpWeekPicker === '1') delete cv.dataset.hpWeekPicker;
            need = true;
          } else {
            cv.querySelectorAll('.cbi-dropdown, select[multiple]').forEach((el) => {
              if (el.style.display !== 'none') el.style.setProperty('display', 'none', 'important');
            });
          }
        });
        if (need) attachWeekPickers(document);
      } catch (e) {
        console.error('[homeproxy-ui] 星期选择', e);
      }
      busy = false;
    };
    let queued = false;
    new MutationObserver(() => { if (queued) return; queued = true; requestAnimationFrame(() => { queued = false; run(); }); }).observe(document.body, { childList: true, subtree: true });
  }
  attachBatchSelector(root, config, map);
  /* HP_SUB_NODE_DELETE_V1：节点表格随标签切换重新渲染，批量选择条要跟着补挂（和星期选择器同款做法） */
  if (!window.__hpBatchWatch && window.MutationObserver) {
    window.__hpBatchWatch = true;
    let bq = false;
    new MutationObserver(() => {
      if (bq) return;
      bq = true;
      requestAnimationFrame(() => { bq = false; try { attachBatchSelector(root, config, map); } catch (e) { } });
    }).observe(document.body, { childList: true, subtree: true });
  }
}

return baseclass.extend({ addSubscriptionControls, attach, startAllUpdate, installLinkImport });
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-score.js <<'__HP_EOF__'
'use strict';
'require baseclass';
/* Kept as a compatibility module because existing client.js imports it. */
return baseclass.extend({ attach: function() {} });
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-theme.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require rpc';
'require uci';
/* HomeProxy UI clean: one style authority; native LuCI control behaviour is untouched. */
const HP_LAYER_VERSION='lee-20261223.2';
const HP_THEME_CSS = `
:root{--hp-bg:#f0ecf4;--hp-card:#fff;--hp-wash:#f4f0f5;--hp-ink:#29213a;--hp-muted:#51465a;--hp-line:#b7a9bf;--hp-accent:#9d5500;--hp-focus:#663b83;--hp-ok:#08774d;--hp-rainbow-1:#df9d19;--hp-rainbow-2:#24aab9;--hp-rainbow-3:#ad7ed4;--hp-rainbow-4:#db70a9;--hp-rainbow-5:#659add;--hp-rainbow-6:#46a782}
:root[data-hp-mode="teal"]{--hp-bg:#201a2a;--hp-card:#30263b;--hp-wash:#40334a;--hp-ink:#faf2e8;--hp-muted:#e1d7e4;--hp-line:#a895ad;--hp-accent:#ffd185;--hp-focus:#f6c56f;--hp-ok:#9af0bb;--hp-rainbow-1:#f3c568;--hp-rainbow-2:#65d0dc;--hp-rainbow-3:#c39bef;--hp-rainbow-4:#f69cca;--hp-rainbow-5:#8cbcff;--hp-rainbow-6:#75d8aa}
#maincontent #view .hp-layer-version{display:inline-block;margin:6px 0;padding:4px 14px;border:1.5px solid var(--hp-rainbow-6);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);font-weight:700}
#maincontent #view{color:var(--hp-ink);background:var(--hp-bg);font-family:system-ui,-apple-system,"PingFang SC","Microsoft YaHei",sans-serif;line-height:1.5}
/* No left/right blank: content fills the main area edge to edge on every page. */
html body #maincontent{margin-inline:0!important;padding-inline:0!important;max-width:none!important;width:auto!important;box-sizing:border-box}
html body #maincontent #view{margin-inline:0!important;padding-inline:0!important;max-width:none!important;width:100%!important;box-sizing:border-box}
#maincontent #view :is(.cbi-map,.cbi-map-tabbed,.cbi-section,#status_bar,#service_status,#hp-cardboard,#hp-cards-toolbar,.hp-netq,.hp-score,.hp-us){margin-inline:0;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-map,#maincontent #view .cbi-section{min-width:0;max-width:100%;box-sizing:border-box}
/* Section titles are capsules on every page, not full-width theme bars covering the card top. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend){display:inline-block!important;margin:0 0 8px!important;width:fit-content!important;max-width:100%!important;box-sizing:border-box;padding:4px 14px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash);line-height:1.5;overflow-wrap:anywhere}
#maincontent #view :is(h2,h3,h4,legend){color:var(--hp-ink);text-shadow:none}
/* Card rounded top stays whole: nothing square sits over it. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section){overflow:visible;border-radius:22px}
#maincontent #view .cbi-map-descr,#maincontent #view .cbi-section-descr,#maincontent #view .cbi-value-description,#maincontent #view .cbi-tab-descr{color:var(--hp-muted);font-size:14px;font-weight:400;line-height:1.5;white-space:normal;overflow-wrap:anywhere}
#maincontent #view .cbi-value{min-width:0;box-sizing:border-box;margin:0;padding:8px 0}
#maincontent #view .cbi-value-field{min-width:0}
/* Color the outer cards independently without touching layout or page background. */
#maincontent #view #hp-cardboard>.hp-cardwrap{--hp-rim:var(--hp-rainbow-1);border:1px solid var(--hp-rim);border-radius:22px;box-shadow:0 2px 8px #0000000d}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+2){--hp-rim:var(--hp-rainbow-2)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+3){--hp-rim:var(--hp-rainbow-3)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+4){--hp-rim:var(--hp-rainbow-4)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n+5){--hp-rim:var(--hp-rainbow-5)}
#maincontent #view #hp-cardboard>.hp-cardwrap:nth-child(6n){--hp-rim:var(--hp-rainbow-6)}
#maincontent #view #hp-cards-toolbar{border:1px solid var(--hp-rainbow-3);border-radius:20px}
/* Native non-card pages (nodes, server and subscription) retain their DOM. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section){box-sizing:border-box;border:1px solid var(--hp-rainbow-3);border-radius:22px;padding:10px;margin-block:8px}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):nth-of-type(3n+1){border-color:var(--hp-rainbow-2)}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):nth-of-type(3n+2){border-color:var(--hp-rainbow-4)}
/* One border per interactive item: table cells are layout only, not giant pills. */
#maincontent #view table.cbi-section-table{border-collapse:separate;border-spacing:0 4px}
#maincontent #view .cbi-section-table-row>:is(td,.td):not(.cbi-section-actions){border:0;border-radius:0;box-shadow:none;padding:6px 8px;background:transparent}
#maincontent #view .cbi-section-table-row>:is(td,.td) :is(.cbi-dropdown,.cbi-button){max-width:100%}
/* No grey wash when hovering a table row (theme default), real and div-grid tables. */
#maincontent #view table :is(tr,.tr):hover,#maincontent #view .cbi-section-table :is(.tr,tr):hover,#maincontent #view table :is(tr,.tr):hover>:is(td,.td,th,.th){background:transparent!important;box-shadow:none!important}
/* Node page: checkbox, subscription tabs and right edge stay inside the section. */
#maincontent #view :is(.cbi-map,.cbi-map-tabbed,.cbi-section){max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-tabmenu{max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-tabmenu>li{flex:0 0 auto;min-width:0;max-width:100%}
#maincontent #view .cbi-tabmenu>li>a{box-sizing:border-box;max-width:100%;white-space:normal;overflow:visible;text-overflow:clip;overflow-wrap:anywhere}
#maincontent #view table.cbi-section-table:has(.hp-node-checkbox-cell){width:100%;max-width:100%;margin-inline:0;box-sizing:border-box}
#maincontent #view table.cbi-section-table:has(.hp-node-checkbox-cell) :is(th,td){min-width:0;overflow-wrap:anywhere}
#maincontent #view table.cbi-section-table :is(th,td).hp-node-checkbox-cell{width:42px;min-width:42px;box-sizing:border-box;padding-inline:10px 4px;text-align:center}
#maincontent #view .hp-node-check{margin:0;vertical-align:middle}
#maincontent #view .hp-node-batchbar{max-width:100%;box-sizing:border-box}
#maincontent #view .hp-node-batchbar .hp-node-scope{flex:1 1 220px;min-width:0;max-width:100%;box-sizing:border-box}
#maincontent #view .hp-node-batchbar .hp-count{max-width:100%;overflow-wrap:anywhere}
/* Node name and label are CFIP-style capsules on every row: thin six-colour
   outline, pale gradient wash, fit-content pill, text wraps inside. */
#maincontent #view .hp-node-capsule{display:inline-block;max-width:100%;box-sizing:border-box;padding:4px 12px;border:1.5px solid var(--hp-cap,var(--hp-rainbow-3));border-radius:999px;background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));color:var(--hp-ink);font-weight:600;line-height:1.45;text-align:left;overflow-wrap:anywhere;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view .hp-node-capsule.hp-cap-1{--hp-cap:var(--hp-rainbow-1)}
#maincontent #view .hp-node-capsule.hp-cap-2{--hp-cap:var(--hp-rainbow-2)}
#maincontent #view .hp-node-capsule.hp-cap-3{--hp-cap:var(--hp-rainbow-3)}
#maincontent #view .hp-node-capsule.hp-cap-4{--hp-cap:var(--hp-rainbow-4)}
#maincontent #view .hp-node-capsule.hp-cap-5{--hp-cap:var(--hp-rainbow-5)}
#maincontent #view .hp-node-capsule.hp-cap-6{--hp-cap:var(--hp-rainbow-6)}
#maincontent #view .cbi-page-actions{max-width:100%;box-sizing:border-box;flex-wrap:wrap;margin-inline:0}
/* Text labels keep native sizing/position and use soft, accessible pill outlines. */
#maincontent #view .cbi-value-title{color:var(--hp-ink);font-weight:600;box-sizing:border-box;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;padding:4px 12px;background:var(--hp-wash);overflow-wrap:anywhere;flex:0 1 auto;max-width:100%;text-align:left}
#maincontent #view #hp-cardboard :is(h2,h3,h4){box-sizing:border-box;width:fit-content;max-width:100%;padding:4px 12px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash)}
#maincontent #view :is(#status_bar,#service_status){background:var(--hp-card);color:var(--hp-ink);border:1px solid var(--hp-rainbow-6);border-radius:20px;padding:10px}
#maincontent #view #service_status [style*="green"]{color:#08723f!important}
#maincontent #view #service_status [style*="red"]{color:#a51f2a!important}
:root[data-hp-mode="teal"] #maincontent #view #service_status [style*="green"]{color:#92eab4!important}
:root[data-hp-mode="teal"] #maincontent #view #service_status [style*="red"]{color:#ff3b30!important}
/* Inputs and dropdowns remain native controls; only their frame is restyled. */
#maincontent #view :is(input:not([type=checkbox]):not([type=radio]):not([type=hidden]),textarea,select){max-width:100%;box-sizing:border-box;background:var(--hp-card);color:var(--hp-ink);border:1px solid var(--hp-rim,var(--hp-rainbow-2));border-radius:999px}
#maincontent #view textarea{border-radius:18px}
#maincontent #view .cbi-value-field :is(input[type=text],input[type=password],input[type=number],select,textarea){width:min(100%,30rem);min-height:36px;padding:6px 12px}
#maincontent #view .cbi-value-field .cbi-dropdown:not(.cbi-button){min-width:0;max-width:100%;width:min(100%,30rem)}
#maincontent #view :is(input,textarea,select,button,.cbi-dropdown):focus-visible{outline:3px solid var(--hp-focus);outline-offset:2px}
#maincontent #view .cbi-dropdown:not(.cbi-button){background:var(--hp-card);border:1px solid var(--hp-rim,var(--hp-rainbow-2));border-radius:999px;color:var(--hp-ink)}
#maincontent #view .cbi-dropdown>ul>li{color:var(--hp-ink)}
#maincontent #view .cbi-dropdown[open]>ul.dropdown{background:var(--hp-card);border-color:var(--hp-line);box-shadow:0 8px 20px #0005}
#maincontent #view .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:var(--hp-wash);color:var(--hp-ink)}
#maincontent #view .cbi-dropdown[open]{z-index:10}
#maincontent #view .hp-cardwrap:has(.cbi-dropdown[open]){z-index:20}
/* Tab and button pills: different thin colored outlines, active state is clear. */
#maincontent #view :is(.cbi-button,button){color:var(--hp-ink);background:var(--hp-wash);border:1px solid var(--hp-rainbow-3);border-radius:999px;min-height:34px;cursor:pointer}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown){background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));padding:6px 14px;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+1){border-color:var(--hp-rainbow-2)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+2){border-color:var(--hp-rainbow-4)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+3){border-color:var(--hp-rainbow-1)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+4){border-color:var(--hp-rainbow-5)}
#maincontent #view :is(.cbi-button,button):nth-of-type(6n+5){border-color:var(--hp-rainbow-6)}
#maincontent #view :is(.cbi-button,button):not(:disabled):hover{border-color:var(--hp-focus);box-shadow:inset 0 1px 0 #ffffff33,0 3px 9px #0000002a}
#maincontent #view :is(.cbi-button,button):disabled{opacity:.65;cursor:not-allowed}
#maincontent #view .cbi-tabmenu{display:flex;flex-wrap:wrap;gap:6px;padding:0;list-style:none}
#maincontent #view .cbi-tabmenu>li>a{display:block;padding:8px 14px;border:1px solid var(--hp-rainbow-3);border-radius:999px;color:var(--hp-ink);background:linear-gradient(160deg,var(--hp-card),var(--hp-wash));text-decoration:none;box-shadow:inset 0 1px 0 #ffffff33,0 2px 5px #00000018}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+1)>a{border-color:var(--hp-rainbow-1)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+2)>a{border-color:var(--hp-rainbow-2)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+3)>a{border-color:var(--hp-rainbow-3)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+4)>a{border-color:var(--hp-rainbow-4)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n+5)>a{border-color:var(--hp-rainbow-5)}
#maincontent #view .cbi-tabmenu>li:nth-child(6n)>a{border-color:var(--hp-rainbow-6)}
#maincontent #view .cbi-tabmenu>li:is(.cbi-tab,.active)>a{background:linear-gradient(120deg,#53ccdb,#ef9cc9);color:#242035}
#maincontent #view .cbi-dynlist{display:flex;flex-wrap:wrap;gap:8px;max-width:100%}
#maincontent #view .cbi-dynlist>.item{min-width:0;max-width:100%;box-sizing:border-box;overflow-wrap:anywhere;border:1px solid var(--hp-rim,var(--hp-rainbow-5));border-radius:999px}
#maincontent #view table{max-width:100%}
/* Preserve the existing selector and status card behavior while matching their frames. */
#maincontent #view :is(.hp-netq,.hp-score,.hp-us){border-width:1px;border-radius:22px}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node){border-width:1px;border-style:solid;border-color:var(--hp-rainbow-2);border-radius:18px;background:var(--hp-card);color:var(--hp-ink)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+1),#maincontent #view .hp-us .hp-us-node:nth-child(6n+1){border-color:var(--hp-rainbow-1)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+2),#maincontent #view .hp-us .hp-us-node:nth-child(6n+2){border-color:var(--hp-rainbow-2)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+3),#maincontent #view .hp-us .hp-us-node:nth-child(6n+3){border-color:var(--hp-rainbow-3)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+4),#maincontent #view .hp-us .hp-us-node:nth-child(6n+4){border-color:var(--hp-rainbow-4)}
#maincontent #view .hp-us .hp-us-group:nth-child(6n+5),#maincontent #view .hp-us .hp-us-node:nth-child(6n+5){border-color:var(--hp-rainbow-5)}
#maincontent #view .hp-us :is(.hp-us-node,.hp-us-tag,.hp-us-stats){border-radius:999px}
#maincontent #view .hp-us :is(.hp-us-group.on,.hp-us-node.sel),#maincontent #view .hp-us :is(.hp-us-group:hover,.hp-us-node:hover){background:var(--hp-wash);color:var(--hp-ink)}
#maincontent #view .hp-us .hp-us-group.on{box-shadow:inset 0 0 0 1px var(--hp-rainbow-6)}
:root[data-hp-mode="teal"] #maincontent #view .hp-us :is(.hp-us-allcard .hp-us-group-name,.hp-us-group-warn){color:#ffd185}
html body #maincontent #view .hp-us button.hp-us-cardbtn{border-width:1px!important}
#hp-mode-toggle{display:inline-flex;align-items:center;gap:8px;margin:6px 0;padding:6px 12px;min-height:36px;background:var(--hp-card);border:1px solid var(--hp-rainbow-3);border-radius:999px;color:var(--hp-ink);cursor:pointer}
#hp-mode-toggle .sw{display:inline-block;width:32px;height:18px;border-radius:10px;background:var(--hp-line);position:relative}
#hp-mode-toggle .knob{position:absolute;left:2px;top:2px;width:14px;height:14px;border-radius:50%;background:#fff}
:root[data-hp-mode="teal"] #hp-mode-toggle .knob{left:16px}
@media(max-width:760px){#maincontent #view .cbi-value-title,#maincontent #view .cbi-value-field{max-width:100%;box-sizing:border-box}}
/* Keep LuCI description icons inside the description, not over the title. */
#maincontent #view .cbi-value-description:not(:empty){display:block;width:auto;position:relative;box-sizing:border-box;margin:8px 0 0;padding:5px 10px 5px 30px;min-width:0;max-width:100%;overflow:visible;-webkit-mask:none;mask:none;border:1px solid var(--hp-line);border-radius:14px;background:var(--hp-wash);overflow-wrap:anywhere}
#maincontent #view .cbi-value-description:not(:empty)::before{position:absolute;left:9px;top:calc(5px + .25em);margin:0;width:1em;height:1em}
/* Large multiline editors need modest corners so first-line text is inside. */
html body #maincontent #view textarea{border-radius:14px!important;padding:12px 14px!important;box-sizing:border-box;line-height:1.5}
/* Compact help indicator without turning it into an oversized button. */
html body :is(#maincontent #view,.modal) .cbi-value :is(.hp-compact-info,.hp35-info){position:static!important;float:none!important;transform:none!important;display:inline-flex!important;vertical-align:middle;align-items:center;justify-content:center;box-sizing:border-box;width:26px!important;min-width:26px!important;max-width:26px!important;height:26px!important;min-height:26px!important;margin:0 0 0 8px!important;padding:0!important;border:1px solid var(--hp-rainbow-2)!important;border-radius:50%!important;box-shadow:none!important;background:var(--hp-card)!important;color:var(--hp-ink)!important;font-size:14px!important;line-height:1!important;flex:0 0 26px}
:is(#maincontent #view,.modal) .cbi-value-title:has(>.hp-compact-label-text),:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){display:flex;align-items:center;gap:8px;white-space:normal;padding:0;border:0;background:transparent;width:100%;max-width:100%;min-width:0;box-sizing:border-box}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-info-wrap{display:contents}
:is(#maincontent #view,.modal) .hp-compact-label-text{display:inline-block;box-sizing:border-box;min-width:0;max-width:none;flex:1 1 auto;padding:4px 12px;border:1px solid var(--hp-rim,var(--hp-rainbow-3));border-radius:999px;background:var(--hp-wash);overflow-wrap:anywhere}
#maincontent #view .hp-netq .hp-netq-card{padding:8px 10px;min-height:52px}
#maincontent #view .hp-netq .hp-ico{width:26px;height:26px}
#maincontent #view .hp-netq .hp-mid{gap:3px}
#maincontent #view .hp-netq .hp-dots{gap:2px}
#maincontent #view .hp-netq .hp-dots i{width:6px;height:6px;min-width:6px}
#maincontent #view .hp-netq .hp-val b{font-size:15px}
/* Readable help is laid out after the control, not as a floating overlay. */
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container){display:block}
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container)>.cbi-value-title{display:inline-block;max-width:100%;text-align:left}
#maincontent #view .cbi-value:has(>.cbi-value-field .cbi-tooltip-container)>.cbi-value-field{display:block;margin:8px 0 0;max-width:100%}
#maincontent #view .cbi-value-field>div:has(>.cbi-tooltip-container){display:flex!important;flex-wrap:wrap;align-items:center;gap:8px;max-width:100%;width:100%}
#maincontent #view .cbi-value{height:auto!important}
#maincontent #view :is(.cbi-value-description,.cbi-tooltip-container,.cbi-tooltip){position:static!important;float:none!important;clear:both}
#maincontent #view .cbi-value-field>div>.cbi-value-description{flex:0 0 100%;min-width:0;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-value-field>div>.cbi-tooltip-container{display:block;flex:0 0 100%;min-width:0;max-width:100%;box-sizing:border-box;cursor:default;line-height:1.5}
#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{display:block;position:static;inset:auto;opacity:1;visibility:visible;white-space:normal;overflow-wrap:anywhere;box-sizing:border-box;width:auto;max-width:100%;overflow:visible;-webkit-mask:none;mask:none;margin-top:4px;padding:6px 10px;border:1px solid var(--hp-line);border-radius:14px;box-shadow:none;background:var(--hp-wash);color:var(--hp-muted);font-size:13px;transition:none}
/* Container-relative columns, rather than viewport width, protect narrow cards. */
#maincontent #view .hp-netq,#maincontent #view .hp-score{container-type:inline-size;min-width:0}
#maincontent #view .hp-score-row{display:grid;grid-template-columns:auto minmax(0,1fr) auto;align-items:center;column-gap:8px;row-gap:3px}
#maincontent #view .hp-score-row .nm{min-width:0;overflow-wrap:anywhere;word-break:normal}
#maincontent #view .hp-score-row .meta{grid-column:2 / -1;min-width:0;white-space:normal;overflow-wrap:anywhere}
#maincontent #view .hp-netq .hp-netq-pw{grid-template-columns:repeat(auto-fit,minmax(min(170px,100%),1fr))}
#maincontent #view .hp-netq .hp-netq-exits{grid-template-columns:repeat(auto-fit,minmax(min(220px,100%),1fr))}
#maincontent #view .hp-netq .hp-mid{flex:1 1 auto;min-width:0}
#maincontent #view .hp-netq .hp-mid strong{overflow-wrap:anywhere;word-break:normal;min-width:0}
#maincontent #view .hp-netq .hp-val{flex:0 0 auto;margin-left:auto;padding:2px 8px}
#maincontent #view .hp-netq .hp-netq-pw{grid-template-columns:repeat(auto-fit,minmax(min(200px,100%),1fr))}
@container (max-width: 520px){#maincontent #view .hp-score-rows{grid-template-columns:minmax(0,1fr)}}
/* One frame only on every page: outer card/section keeps its thin line,
   every inner container (status, netq, score, selector, nested section,
   description, tooltip, table cell) loses border, shadow and wash.
   Interactive capsules (input, dropdown, button, tab, label, title,
   dynamic item, node capsule) keep their single pill frame. */
#maincontent #view :is(#status_bar,#service_status,#hp-cards-toolbar,.hp-netq,.hp-score,.hp-us,.cbi-section-node,.cbi-tabcontainer,fieldset),.modal :is(.cbi-section,.cbi-section-node,fieldset){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view :is(.hp-cardwrap,.cbi-section) :is(.cbi-section,.cbi-map,.cbi-map-tabbed){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view :is(#status_bar,#service_status){padding:0}
#maincontent #view :is(.cbi-value,.hp-score-row,.hp-netq details,.hp-netq-path,.hp-netq-feedback,.hp-netq-summary,.hp-us-usage,.hp-us-stats){border:0!important;box-shadow:none!important;background:transparent!important}
#maincontent #view .cbi-value-description:not(:empty),#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{border:0;background:transparent}
#maincontent #view table :is(th,td),#maincontent #view hr{border:0!important;box-shadow:none!important}
/* Bullet capsules are back: a coloured dot leads every pill. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend)::before,#maincontent #view #hp-cardboard :is(h2,h3,h4)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-4)}
#maincontent #view .cbi-value-title:not(:has(.hp-compact-label-text))::before,:is(#maincontent #view,.modal) .hp-compact-label-text::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-2)}
#maincontent #view .hp-node-capsule::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-cap,var(--hp-rainbow-3))}
#maincontent #view .cbi-tabmenu>li>a::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-1)}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(.hp-netq-card):not(#hp-mode-toggle):not(.hp-compact-info):not(.vt-help)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-5)}
#maincontent #view .cbi-dynlist>.item::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-6)}
/* Latency is a bullet capsule in three colours only:
   green up to 120ms, amber up to 400ms, red above 400ms. */
#maincontent #view .hp-lat{transition:none!important;animation:none!important;display:inline-flex;align-items:center;gap:6px;padding:1px 10px;border:1.5px solid currentColor;border-radius:999px;background:var(--hp-card);font-weight:800;line-height:1.45;white-space:nowrap}
#maincontent #view .hp-lat::before{content:"●";font-size:.62em}
#maincontent #view .hp-lat-g{color:#08774d}
#maincontent #view .hp-lat-w{color:#b26a00}
#maincontent #view .hp-lat-b{color:#c81e2b}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-g{color:#7ce8a8}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-w{color:#ffd375}
:root[data-hp-mode="teal"] #maincontent #view .hp-lat-b{color:#ff3b30}
#maincontent #view .hp-netq .hp-val,#maincontent #view .hp-netq-card>span:has(>b:is(.good,.warn,.bad,.blue,.muted)){display:inline-flex;align-items:center;gap:5px;padding:2px 12px;border:1.5px solid currentColor;border-radius:999px;background:var(--hp-card);white-space:nowrap}
#maincontent #view .hp-netq .hp-val::before,#maincontent #view .hp-netq-card>span:has(>b:is(.good,.warn,.bad,.blue,.muted))::before{content:"●";font-size:.62em}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.good){color:#08774d}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b:is(.warn,.blue)){color:#b26a00}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.bad){color:#c81e2b}
#maincontent #view .hp-netq :is(.hp-val,span):has(>b.muted){color:var(--hp-muted)}
#maincontent #view .hp-val b.blue{color:#b26a00}
:root[data-hp-mode="teal"] #maincontent #view .hp-val b.blue{color:#ffd375}
/* Gradient card design (lee spec): purple-to-teal gradient background,
   orange gradient theme, primary text gold, secondary text yellow,
   gradient titles, card shadow with smooth hover micro-interactions.
   Light is a true light gradient with dark text; teal (dark) keeps the deep purple-teal gradient with gold text — visibly two colours. */
:root{--hp-bg:linear-gradient(135deg,#f8f4ff 0%,#e9f2ff 55%,#dff7ee 135%);--hp-card:linear-gradient(150deg,#fffffff2,#f0e9ffe6);--hp-wash:linear-gradient(150deg,#fff8ea,#ece4ff);--hp-ink:#2b2140;--hp-muted:#5a4a72;--hp-line:#8a6fc9aa;--hp-accent:#c25e00;--hp-focus:#e67a00;--hp-ok:#08774d;--hp-field:linear-gradient(150deg,#ffffff,#f6f1ff);--hp-menu:linear-gradient(160deg,#ffffff,#f0e9ff)}
:root[data-hp-mode="teal"]{--hp-bg:linear-gradient(135deg,#6d4fb8 0%,#3f3566 55%,#1f9d78 135%);--hp-card:linear-gradient(150deg,#4c3f78e0,#372e5ad9);--hp-wash:linear-gradient(150deg,#584a86d9,#2f2752d9);--hp-ink:#ffd452;--hp-muted:#ffe9a8;--hp-line:#ffd4527a;--hp-accent:#ffb347;--hp-focus:#ff9000;--hp-ok:#7ce8a8;--hp-field:linear-gradient(150deg,#4a3f73e6,#372e5ae6);--hp-menu:linear-gradient(160deg,#584a86,#372e5a)}
html body #maincontent{background:var(--hp-bg);background-attachment:fixed}
#maincontent #view{background:transparent;color:var(--hp-ink)}
#maincontent #view :is(.cbi-map-descr,.cbi-section-descr,.cbi-value-description,.cbi-tab-descr,.cbi-tooltip){color:var(--hp-muted)}
#maincontent #view ::placeholder{color:var(--hp-muted);opacity:.75}
/* Cards: gradient fill, soft shadow, lift on hover. Dragging/editing excluded. */
#maincontent #view #hp-cardboard>.hp-cardwrap,#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section),#maincontent #view :is(.hp-netq,.hp-score,.hp-us){background:var(--hp-card)!important;border:1px solid var(--hp-line);border-radius:22px;box-shadow:0 10px 28px #00000040,inset 0 1px 0 #ffffff2e;transition:transform .25s ease,box-shadow .25s ease,border-color .25s ease}
#maincontent #view #hp-cardboard:not(.editing)>.hp-cardwrap:not(.hp-dragging):hover,#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 16px 36px #00000055,0 0 0 1px #ff900055,inset 0 1px 0 #ffffff40}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node){background:var(--hp-wash);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .22s ease,box-shadow .22s ease,border-color .22s ease}
#maincontent #view .hp-us :is(.hp-us-group,.hp-us-node):hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 12px 26px #0000004d,0 0 0 1px #ff900055}
/* Gradient text on titles; capsule fill kept as second background layer. */
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend),#maincontent #view #hp-cardboard :is(h2,h3,h4){background-image:linear-gradient(90deg,#ff9000,#ffb347,#ffd452),var(--hp-wash);-webkit-background-clip:text,padding-box;background-clip:text,padding-box;color:transparent;-webkit-text-fill-color:transparent;border-color:#ffb34799;box-shadow:0 4px 14px #00000038,inset 0 1px 0 #ffffff2e}
html body :is(#maincontent #view,.modal) :is(.cbi-section,.cbi-section-node,fieldset)>:is(h2,h3,h4,legend)::before,#maincontent #view #hp-cardboard :is(h2,h3,h4)::before{-webkit-text-fill-color:var(--hp-rainbow-4)}
#maincontent #view h1{background:linear-gradient(90deg,#ff9000,#ffb347,#ffd452);-webkit-background-clip:text;background-clip:text;color:transparent;-webkit-text-fill-color:transparent}
/* Capsules, buttons and tabs: gradient fill, gold text, smooth micro-interactions. */
#maincontent #view :is(.cbi-value-title,.hp-compact-label-text,.hp-node-capsule,.cbi-dynlist>.item){background:var(--hp-wash);color:var(--hp-ink);box-shadow:0 4px 14px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown),#maincontent #view .cbi-tabmenu>li>a{background:var(--hp-wash);color:var(--hp-ink);transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease,background .2s ease}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(:disabled):hover,#maincontent #view .cbi-tabmenu>li>a:hover{transform:translateY(-1px);border-color:#ffb347;box-shadow:0 8px 20px #0000004d,0 0 0 1px #ff900055,inset 0 1px 0 #ffffff40}
#maincontent #view :is(.cbi-button,button):not(.cbi-dropdown):not(:disabled):active{transform:scale(.98)}
#maincontent #view .cbi-tabmenu>li:is(.cbi-tab,.active)>a{background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;border-color:#ffd452;box-shadow:0 8px 22px #ff90004d,inset 0 1px 0 #ffffff66}
#maincontent #view :is(input:not([type=checkbox]):not([type=radio]):not([type=hidden]),textarea,select),#maincontent #view .cbi-dropdown:not(.cbi-button){background:var(--hp-field);color:var(--hp-ink);transition:border-color .2s ease,box-shadow .2s ease}
#maincontent #view :is(input,textarea,select,.cbi-dropdown):focus{border-color:#ffb347;box-shadow:0 0 0 3px #ff900055}
#maincontent #view .cbi-dropdown[open]>ul.dropdown{background:var(--hp-menu);border-color:#ffb34799;box-shadow:0 14px 32px #00000066}
#maincontent #view .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400}
#hp-mode-toggle{background:var(--hp-wash);color:var(--hp-ink);box-shadow:0 4px 14px #00000038;transition:transform .2s ease,box-shadow .2s ease,border-color .2s ease}
#hp-mode-toggle:hover{transform:translateY(-1px);border-color:#ffb347}
#hp-mode-toggle .knob{transition:left .25s ease;background:linear-gradient(145deg,#ffd452,#ff9000)}
/* Mode toggle: knob left = light, right = dark; the current word is
   highlighted as an orange pill, the other word dimmed, so the knob
   position and the label always agree at a glance. */
#hp-mode-toggle .lb{display:inline-flex;align-items:center;gap:2px}
#hp-mode-toggle .lb :is(.hp-mode-light,.hp-mode-dark){padding:2px 9px;border-radius:999px;opacity:.5;font-weight:600;transition:opacity .2s ease,background .2s ease,color .2s ease}
#hp-mode-toggle .lb .hp-mode-sep{opacity:.45}
:root:not([data-hp-mode="teal"]) #hp-mode-toggle .lb .hp-mode-light,:root[data-hp-mode="teal"] #hp-mode-toggle .lb .hp-mode-dark{opacity:1;font-weight:900;background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;box-shadow:0 3px 10px #ff900055,inset 0 1px 0 #ffffff66}
#hp-mode-toggle .sw{border:1px solid #ffb34788;box-shadow:inset 0 1px 4px #00000055}
/* Netq/score follow the same gradient, gold primary, yellow secondary. */
#maincontent #view .hp-netq{color:var(--hp-ink)}
#maincontent #view .hp-netq :is(h3,.hp-netq-group,summary,.hp-netq-ip){color:var(--hp-ink)}
#maincontent #view .hp-netq :is(small,.hp-netq-note,.hp-netq-feedback,.hp-netq-summary,.hp-netq-path,.hp-netq-detail){color:var(--hp-muted)}
#maincontent #view .hp-netq :is(.hp-netq-path,button,a.hp-netq-btn){background:var(--hp-wash);color:var(--hp-ink);border-color:var(--hp-line)}
#maincontent #view .hp-netq .hp-netq-card{background:var(--hp-wash);color:var(--hp-ink);border-color:var(--hp-line);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;transition:transform .22s ease,box-shadow .22s ease,border-color .22s ease}
#maincontent #view .hp-netq .hp-netq-card:hover{transform:translateY(-2px);border-color:#ffb347;box-shadow:0 12px 26px #0000004d,0 0 0 1px #ff900055}
#maincontent #view .hp-netq .hp-netq-card.selected{background:linear-gradient(140deg,#ff9000cc,#ffb347b3);color:#3a2400;border-color:#ffd452}
#maincontent #view :is(.hp-score,.hp-us){color:var(--hp-ink)}
#maincontent #view .hp-lat,#maincontent #view .hp-netq .hp-val{background:var(--hp-field)}
@media (prefers-reduced-motion:reduce){#maincontent #view *,#maincontent #view *::before,#maincontent #view *::after{transition:none!important}}
/* Status lines form one gradient capsule (running state + current node). */
#maincontent #view #status_bar{align-items:center;overflow:visible!important;height:auto!important;max-height:none!important}
#maincontent #view #service_status{flex:0 1 auto!important;width:fit-content;max-width:100%;box-sizing:border-box;padding:14px 22px!important;border:1.5px solid #ffb347!important;border-radius:999px;background:var(--hp-wash)!important;box-shadow:0 8px 22px #00000040,inset 0 1px 0 #ffffff2e;color:var(--hp-ink);line-height:1.75;overflow:visible!important;height:auto!important;max-height:none!important;overflow-wrap:anywhere;transition:transform .22s ease,box-shadow .22s ease}
#maincontent #view #service_status *{line-height:1.75!important;overflow:visible!important}
#maincontent #view #service_status:hover{transform:translateY(-1px);box-shadow:0 12px 28px #0000004d,0 0 0 1px #ff900055}
#maincontent #view #service_status [style*="green"]{color:#7ce8a8!important}
#maincontent #view #service_status [style*="red"]{color:#ff3b30!important}
/* Explanation never overlaps the next control: every row and field grows
   to fit its description, description stays in flow under the control. */
#maincontent #view .cbi-value{height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important;align-items:flex-start}
#maincontent #view .cbi-value-field,#maincontent #view .cbi-value-field>div{height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important}
#maincontent #view :is(.cbi-value-description,.cbi-tooltip-container,.cbi-tooltip){position:static!important;float:none!important;clear:both!important;height:auto!important;max-height:none!important;min-height:0!important;overflow:visible!important;transform:none!important}
#maincontent #view .cbi-value>.cbi-value-description{flex:0 0 100%;width:100%;box-sizing:border-box}
#maincontent #view .cbi-value-title:has(.hp-compact-info){min-width:0}
#maincontent #view .hp-compact-label-text{display:flex;align-items:center;gap:8px;min-width:0;overflow-wrap:anywhere}
#maincontent #view .hp-compact-label-text .hp-compact-info{margin-left:auto!important}
/* Routing-rules table: compact fixed columns, no wide blank gaps,
   actions stay inside the card. Class set by hpMarkNodeCapsules. */
#maincontent #view table.hp-rule-table{table-layout:fixed;width:100%;max-width:100%}
#maincontent #view table.hp-rule-table :is(th,td){min-width:0;overflow-wrap:anywhere;box-sizing:border-box}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(1){width:20%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(2){width:8%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(3){width:24%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(4){width:24%}
#maincontent #view table.hp-rule-table :is(th,td):nth-child(5){width:24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr{display:flex;width:100%;max-width:100%;box-sizing:border-box}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td){min-width:0;overflow-wrap:anywhere;box-sizing:border-box}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(1){flex:0 0 20%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(2){flex:0 0 8%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(3){flex:0 0 24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(4){flex:0 0 24%}
#maincontent #view .cbi-section-table.hp-rule-table>.tr>:is(.th,.td):nth-child(5){flex:0 0 24%}
#maincontent #view .hp-rule-table .cbi-section-actions{white-space:normal}
#maincontent #view .hp-rule-table .cbi-section-actions :is(.cbi-button,button){margin:2px}
/* Real-device fixes: light and dark must be visibly two colours on every
   surface (theme/other layers must not repaint light purple), latency red
   is true red (never pink), save bar stays in flow and never covers
   content, alternating/hover row grey is gone. */
html:not([data-hp-mode="teal"]) body,html:not([data-hp-mode="teal"]) body #maincontent{background:linear-gradient(135deg,#f8f4ff 0%,#e9f2ff 55%,#dff7ee 135%)!important;background-attachment:fixed!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view{background:transparent!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view :is(#hp-cardboard>.hp-cardwrap,.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section,.hp-netq,.hp-score,.hp-us){background:linear-gradient(150deg,#ffffff,#f0e9ff)!important;color:#2b2140!important}
html:not([data-hp-mode="teal"]) #maincontent #view :is(.cbi-value-title,.hp-compact-label-text,.hp-node-capsule,.cbi-dynlist>.item,.cbi-tabmenu>li>a,#service_status){background:linear-gradient(150deg,#fff8ea,#ece4ff)!important;color:#2b2140!important}
html[data-hp-mode="teal"] body,html[data-hp-mode="teal"] body #maincontent{background:linear-gradient(135deg,#6d4fb8 0%,#3f3566 55%,#1f9d78 135%)!important;background-attachment:fixed!important;color:#ffd452!important}
#maincontent #view .hp-lat-b{color:#ff3b30!important;-webkit-text-fill-color:#ff3b30!important}
html:not([data-hp-mode="teal"]) #maincontent #view .hp-lat-b{color:#c81e2b!important;-webkit-text-fill-color:#c81e2b!important}
#maincontent #view .hp-netq :is(.bad,b.bad),#maincontent #view .hp-netq-card .bad{color:#ff3b30!important;-webkit-text-fill-color:#ff3b30!important}
html:not([data-hp-mode="teal"]) #maincontent #view .hp-netq :is(.bad,b.bad),html:not([data-hp-mode="teal"]) #maincontent #view .hp-netq-card .bad{color:#c81e2b!important;-webkit-text-fill-color:#c81e2b!important}
#maincontent #view .hp-lat{-webkit-text-fill-color:currentColor}
#maincontent #view .cbi-page-actions{position:static!important;inset:auto!important;float:none!important;clear:both!important;z-index:auto!important;margin:14px 0 8px!important;padding:8px 0!important;background:transparent!important;box-shadow:none!important;transform:none!important}
#maincontent #view{padding-bottom:28px!important}
#maincontent #view table :is(tr,.tr):nth-child(even),#maincontent #view .cbi-section-table :is(.tr,tr):nth-child(even),#maincontent #view table :is(tr,.tr):nth-child(even)>:is(td,.td,th,.th),#maincontent #view .cbi-section-table :is(.tr,tr):nth-child(even)>:is(td,.td,th,.th),#maincontent #view table :is(tr,.tr):hover,#maincontent #view .cbi-section-table :is(.tr,tr):hover,#maincontent #view table :is(tr,.tr):hover>:is(td,.td,th,.th){background:transparent!important;background-color:transparent!important;box-shadow:none!important}
/* Status two lines are bullet capsules themselves; the outer status box
   carries no frame, latency capsule stands without parentheses. */
#maincontent #view #service_status{border:0!important;background:transparent!important;box-shadow:none!important;padding:2px 0!important;border-radius:0!important;display:flex;flex-direction:column;align-items:flex-start;gap:7px}
#maincontent #view #service_status:hover{transform:none;box-shadow:none!important}
#maincontent #view #service_status .hp-status-line{display:inline-flex;align-items:center;gap:8px;flex-wrap:wrap;width:fit-content;max-width:100%;box-sizing:border-box;padding:7px 16px;border:1.5px solid #ffb347;border-radius:999px;background:var(--hp-wash);box-shadow:0 6px 18px #00000038,inset 0 1px 0 #ffffff2e;line-height:1.55;overflow-wrap:anywhere}
#maincontent #view #service_status .hp-status-line::before{content:"●";font-size:.62em;color:#2ebf91;flex:none}
#maincontent #view #service_status .hp-status-line:nth-child(2){border-color:#7ce8a8}
#maincontent #view #service_status .hp-status-line:nth-child(2)::before{color:#ffb347}
html:not([data-hp-mode="teal"]) #maincontent #view #service_status .hp-status-line{background:linear-gradient(150deg,#fff8ea,#ece4ff)!important;color:#2b2140!important}
/* Info icon sits outside the label capsule on every page, never on its edge. */
:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){display:flex!important;align-items:center;gap:8px}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-label-text{flex:0 1 auto!important;width:fit-content;max-width:calc(100% - 42px)}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-info{flex:0 0 26px!important;margin:0!important;position:static!important}
:is(#maincontent #view,.modal) .hp-compact-label-text .hp-compact-info{margin-left:8px!important}
/* Bullet stays at the capsule's left end, info icon outside on the right:
   the label capsule is a left-packed inline-flex, its bullet ::before is
   order:-1 flex:none (never pushed right by auto margins), and any info
   icon still inside is not margin-left:auto. Title row packs left. */
:is(#maincontent #view,.modal) .cbi-value-title:has(.hp-compact-info){justify-content:flex-start!important}
:is(#maincontent #view,.modal) .cbi-value-title .hp-compact-label-text{display:inline-flex!important;align-items:center;justify-content:flex-start!important;gap:7px}
:is(#maincontent #view,.modal) .hp-compact-label-text::before{order:-1;flex:0 0 auto;margin:0!important}
:is(#maincontent #view,.modal) .hp-compact-label-text .hp-compact-info{margin-left:0!important;order:99;flex:0 0 26px!important}
:is(#maincontent #view,.modal) .cbi-value-title:not(:has(.hp-compact-label-text))::before{flex:0 0 auto}
/* Every dropdown option is an aligned bullet capsule: same left edge,
   same padding, thin border, full radius; selected/hover keeps the
   orange gradient inside the capsule, never a square block. */
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown{display:flex;flex-direction:column;gap:6px;padding:8px;box-sizing:border-box}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li{display:flex;align-items:center;gap:8px;margin:0!important;padding:7px 16px!important;border:1.5px solid var(--hp-line);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);box-sizing:border-box;line-height:1.45;text-align:left;overflow-wrap:anywhere}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li::before{content:"●";font-size:.62em;flex:0 0 auto;color:var(--hp-rainbow-2)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+2)::before{color:var(--hp-rainbow-3)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+3)::before{color:var(--hp-rainbow-4)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+4)::before{color:var(--hp-rainbow-5)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n+5)::before{color:var(--hp-rainbow-6)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:nth-child(6n)::before{color:var(--hp-rainbow-1)}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li:is(:hover,.focus,[selected]){background:linear-gradient(120deg,#ff9000,#ffb347)!important;border-color:#ffd452;color:#3a2400!important}
html body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li>input{flex:1 1 auto;min-width:0;background:transparent!important;border:0!important;box-shadow:none!important;padding:0!important;color:inherit}

/* Page navigation and in-page tabs: the outer LuCI #tabmenu is not in #view.
   Scope to pages that actually load this HomeProxy theme. Do not move links. */
html.hp-homeproxy-page body :is(#tabmenu,#vt-tabs) {display:block; width:100%!important; max-width:none!important; margin:0 0 6px!important; padding:0!important; text-align:left!important; background:transparent!important; border:0!important; box-shadow:none!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) {display:flex!important; flex-direction:row!important; flex-wrap:wrap!important; justify-content:flex-start!important; align-items:center!important; width:100%!important; max-width:100%!important; gap:6px!important; margin:6px 0!important; padding:0!important; list-style:none!important; background:transparent!important; border:0!important; box-shadow:none!important; text-align:left!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li {display:block!important; float:none!important; flex:0 0 auto!important; width:auto!important; min-width:0!important; max-width:100%!important; height:auto!important; margin:0!important; padding:0!important; background:transparent!important; border:0!important; box-shadow:none!important; line-height:normal!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a) {display:inline-flex!important; flex:0 0 auto!important; align-items:center!important; justify-content:flex-start!important; box-sizing:border-box!important; width:auto!important; max-width:100%!important; height:auto!important; gap:7px!important; margin:0!important; padding:6px 14px!important; border:1px solid var(--hp-rainbow-3)!important; border-radius:999px!important; background:var(--hp-wash)!important; color:var(--hp-ink)!important; font-weight:700!important; line-height:1.45!important; text-decoration:none!important; text-align:left!important; white-space:normal!important; overflow-wrap:anywhere; box-shadow:inset 0 1px 0 #ffffff2e,0 2px 6px #00000020!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+1)>a {border-color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+2)>a {border-color:var(--hp-rainbow-2)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+3)>a {border-color:var(--hp-rainbow-3)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+4)>a {border-color:var(--hp-rainbow-4)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n+5)>a {border-color:var(--hp-rainbow-5)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:nth-child(6n)>a {border-color:var(--hp-rainbow-6)!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a)::before {content:"●"!important; display:inline-block!important; flex:none!important; margin:0!important; padding:0!important; font-size:.62em!important; color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:is(.cbi-tab,.active,.selected)>a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a:is(.active,.selected,[aria-selected=true],[aria-current=page]) {background:linear-gradient(120deg,#ff9000,#ffb347)!important; color:#3a2400!important; border-color:#ffd452!important}
html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li:is(.cbi-tab,.active,.selected)>a::before {color:#3a2400!important}
:is(html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > li > a,html.hp-homeproxy-page body :is(#tabmenu > ul,#vt-tabs > .vt-pagetabs,#view .cbi-tabmenu,#view .tabs,#view [role=tablist]) > a):focus-visible {outline:2px solid var(--hp-focus)!important;outline-offset:2px}
/* Vantage page tabs are direct links, not list items. */
html.hp-homeproxy-page body #vt-tabs[hidden]{display:none!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+1){border-color:var(--hp-rainbow-1)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+2){border-color:var(--hp-rainbow-2)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+3){border-color:var(--hp-rainbow-3)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a:nth-child(6n+4){border-color:var(--hp-rainbow-4)!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a[aria-current=page]{background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;border-color:#ffd452!important}
html.hp-homeproxy-page body #vt-tabs > .vt-pagetabs > a[aria-current=page]::before{color:#3a2400!important}
/* Vantage places its help button beside the field as a sibling of the label.
   Give it a real grid column; never move it away from the theme event handlers. */
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) {display:grid!important;grid-template-columns:minmax(0,calc(var(--label-w,180px) - 34px)) 26px minmax(0,1fr)!important;column-gap:8px!important;align-items:start!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-title {grid-row:1!important;grid-column:1!important;min-width:0!important;max-width:100%!important;padding-right:12px!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-field {grid-row:1!important;grid-column:3!important;min-width:0!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help:not([hidden]) {grid-row:1!important;grid-column:2!important;justify-self:start!important;align-self:start!important;display:inline-flex!important;align-items:center!important;justify-content:center!important;width:26px!important;min-width:26px!important;max-width:26px!important;height:26px!important;min-height:26px!important;margin:3px 0 0!important;padding:0!important;border:1px solid var(--hp-rainbow-2)!important;border-radius:50%!important;background:var(--hp-card)!important;box-shadow:none!important;transform:none!important;color:var(--hp-ink)!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help::before{content:none!important;display:none!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help[hidden]{display:none!important}
html.hp-homeproxy-page body #maincontent #view .cbi-value > .vt-help svg{width:16px!important;height:16px!important;flex:none!important}
@media(max-width:720px){
 html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) {grid-template-columns:minmax(0,1fr) 26px!important;row-gap:6px!important}
 html.hp-homeproxy-page body #maincontent #view .cbi-value:has(> .vt-help:not([hidden])) > .cbi-value-field {display:block!important;grid-row:2!important;grid-column:1 / -1!important}
}
/* Save bar stays in document flow, at the right edge; do not cover controls. */
html.hp-homeproxy-page body #maincontent #view .cbi-page-actions {display:flex!important;justify-content:flex-end!important;width:fit-content!important;max-width:100%!important;margin:14px 0 8px auto!important;position:static!important;float:none!important;clear:both!important}
html.hp-homeproxy-page body #maincontent #view .cbi-page-actions > *,html.hp-homeproxy-page body #maincontent #view .cbi-page-actions > form > * {flex:0 1 auto!important}
/* Small screens: keep a wide native node table inside its own horizontal
   scroller, without hiding an open dropdown menu. */
@media(max-width:720px){
 html.hp-homeproxy-page body #maincontent #view .cbi-section-node:has(> table.cbi-section-table:not(.hp-rule-table)):not(:has(.cbi-dropdown[open])) {max-width:100%!important;overflow-x:auto!important;overscroll-behavior-x:contain}
}
/* Rule-table capsules have a consistent compact width within each column,
   not a full-column outline. Only visible controls are sized, not their menus. */
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th) {text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(1)> .hp-node-capsule {width:min(100%,10rem)!important;text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(3) > :is(.cbi-dropdown,select,.hp-node-capsule),html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td):nth-child(3) > .cbi-value-field > :is(.cbi-dropdown,select) {width:min(100%,14rem)!important;min-width:0!important;max-width:100%!important;text-align:left!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td,th,.th):nth-child(4) > :is(.cbi-dropdown,select,.hp-node-capsule),html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(tr,.tr)>:is(td,.td):nth-child(4) > .cbi-value-field > :is(.cbi-dropdown,select) {width:min(100%,12rem)!important;min-width:0!important;max-width:100%!important;text-align:left!important}
/* Vantage tables bleed into card padding by default; HomeProxy removes that
   card padding, so cancel the negative margin rather than clipping labels. */
html.hp-homeproxy-page body #maincontent #view :is(.cbi-section > .table,.cbi-section > div > .table,.cbi-tblsection > .table,.cbi-value > .table) {width:100%!important;max-width:100%!important;margin-left:0!important;margin-right:0!important;box-sizing:border-box}
html.hp-homeproxy-page body #maincontent #view .cbi-section-table :is(.tr,tr)>:is(.td,td,.th,th):first-child {padding-left:8px!important}
/* A compact left-aligned popup; retain LuCI's selected/checkbox behaviour. */
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown {align-items:flex-start!important;justify-content:flex-start!important;text-align:left!important}
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li {align-self:flex-start!important;justify-content:flex-start!important;width:fit-content!important;max-width:100%!important;min-width:0!important;text-align:left!important;white-space:normal!important}
/* Preserve real radio and multiple-selection checkboxes. */
html.hp-homeproxy-page body :is(#maincontent #view,.modal) .cbi-dropdown[open]>ul.dropdown>li>form{flex:none!important}
html.hp-homeproxy-page body #maincontent #view .hp-rule-table :is(td,.td) .cbi-dropdown:not([open]) ul:not(.dropdown)>li[display] {white-space:normal!important;overflow:visible!important;text-overflow:clip!important;overflow-wrap:anywhere!important;height:auto!important;max-height:none!important}
/* High-specificity light-mode rule used to paint over the selected tab. */
html.hp-homeproxy-page:not([data-hp-mode="teal"]) body #maincontent #view .cbi-tabmenu > li:is(.cbi-tab,.active,.selected) > a,
html.hp-homeproxy-page[data-hp-mode="teal"] body #maincontent #view .cbi-tabmenu > li:is(.cbi-tab,.active,.selected) > a {background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;-webkit-text-fill-color:#3a2400!important;border-color:#c26f00!important;box-shadow:0 2px 8px #c26f0055!important}
/* HP_VANTAGE_TAB_AND_NODE_SHADOW_V4: light-mode overrides must not paint active tabs back to pale. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-tabmenu > li.cbi-tab > a,
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-tabmenu > li.active > a {background:linear-gradient(120deg,#ff9000,#ffb347)!important;color:#3a2400!important;-webkit-text-fill-color:#3a2400!important;border-color:#c26f00!important;box-shadow:0 2px 6px #c26f0033!important}
/* Clipped row shadows coalesce into rectangular bands in the scrollable node picker. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list {background:transparent!important;box-shadow:none!important}
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list .hp-us-node,
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .hp-us .hp-us-list .hp-us-node:hover {box-shadow:none!important;transition-property:background,border-color,color!important;transform:none!important}
/* HP_STATUS_RECT_AND_ACTION_FRAME: keep the pills, not their square parent layers. */
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view #service_status {background:transparent!important;background-image:none!important;border:0!important;box-shadow:none!important;backdrop-filter:none!important;-webkit-backdrop-filter:none!important}
html.hp-homeproxy-page body #maincontent#maincontent#maincontent #view .cbi-page-actions {background:transparent!important;background-image:none!important;border:0!important;box-shadow:none!important;backdrop-filter:none!important;-webkit-backdrop-filter:none!important}
/* Sections containing several controls are layout containers, not giant capsules.
   Individual draggable cards retain their own outlines and their saved geometry. */
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section) {border:0!important; background:transparent!important; box-shadow:none!important; border-radius:0!important; padding-inline:0!important; transform:none!important}
#maincontent #view :is(.cbi-map>.cbi-section:not(#status_bar),.cbi-map-tabbed>.cbi-section):hover {box-shadow:none!important; transform:none!important}
#maincontent #view h1{display:inline-block;width:fit-content;max-width:100%;box-sizing:border-box;margin:6px 0;padding:6px 18px;border:1.5px solid #ffb347;border-radius:999px;background:var(--hp-wash);box-shadow:0 6px 18px #00000030,inset 0 1px 0 #ffffff2e}
#maincontent #view :is(.cbi-map-descr,.cbi-section-descr,.cbi-tab-descr){display:block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-2);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view .cbi-value-description:not(:empty),#maincontent #view .cbi-value-field>div>.cbi-tooltip-container>.cbi-tooltip{border:1.5px solid var(--hp-rainbow-5);border-radius:22px;background:var(--hp-wash);box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view :is(.cbi-section,.cbi-map,.cbi-map-tabbed)>p,#maincontent #view summary{display:inline-block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-6);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere}
#maincontent #view .hp-node-capsule{font-variant-numeric:tabular-nums}
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note,.hp-netq-detail){display:block;box-sizing:border-box;width:fit-content;max-width:100%;margin:6px 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-4);border-radius:22px;background:var(--hp-wash);color:var(--hp-muted);line-height:1.55;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
html:not([data-hp-mode="teal"]) #maincontent #view :is(h1,.cbi-map-descr,.cbi-section-descr,.cbi-tab-descr,.cbi-value-description:not(:empty)){background:linear-gradient(150deg,#fff8ea,#ece4ff)!important}
/* Speed-test explanation lines are capsules too: the de-frame rule above
   strips them with !important, so re-assert the capsule with !important. */
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note,.hp-netq-detail){display:block!important;box-sizing:border-box;width:fit-content!important;max-width:100%!important;margin:6px 0!important;padding:7px 16px!important;border:1.5px solid var(--hp-rainbow-4)!important;border-radius:22px!important;background:var(--hp-wash)!important;color:var(--hp-muted)!important;line-height:1.55!important;overflow-wrap:anywhere;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e!important}
#maincontent #view .hp-netq :is(.hp-netq-feedback,.hp-netq-path,.hp-netq-summary,.hp-netq-group,.hp-netq-note)::before{content:"●";font-size:.62em;margin-right:7px;vertical-align:.18em;color:var(--hp-rainbow-4)}
#maincontent #view .hp-netq details>summary{display:inline-block!important;width:fit-content!important;max-width:100%!important;padding:7px 16px!important;border:1.5px solid var(--hp-rainbow-6)!important;border-radius:999px!important;background:var(--hp-wash)!important;color:var(--hp-muted)!important}
#maincontent #view .hp-main-mode{display:inline-flex;align-items:center;gap:7px;margin:6px 0 0;padding:7px 16px;border:1.5px solid var(--hp-rainbow-1);border-radius:999px;background:var(--hp-wash);color:var(--hp-ink);font-weight:700;cursor:pointer;box-shadow:0 4px 14px #00000026,inset 0 1px 0 #ffffff2e}
#maincontent #view .hp-main-mode::before{content:"●";font-size:.62em;color:var(--hp-rainbow-1)}
#maincontent #view .hp-main-mode .hp-mm-on{background:linear-gradient(120deg,#ff9000,#ffb347);color:#3a2400;border-radius:999px;padding:1px 10px}
/* HP_SIDEBAR_CLEAN_V2: 侧边栏不显示节点页表单标签的下拉选项（节点/订阅(...) 列表）；仅隐藏 .vt-form-parent 内的子菜单与展开箭头，保留 Vantage 页面子菜单 */
html.hp-homeproxy-page .vt-form-parent .vt-nav-tabs,html.hp-homeproxy-page .vt-form-parent .vt-nav-expand{display:none!important}
`;
const HP_I18N = {
	'The modern ImmortalWrt proxy platform for ARM64/AMD64. Powered by Hiddify-Core': 'ImmortalWrt 代理平台，Powered by Hiddify-Core',
	'为 ARM64/AMD64 设计的现代 ImmortalWrt 代理平台。 Powered by Hiddify-Core': 'ImmortalWrt 代理平台，Powered by Hiddify-Core',
	'HomeProxy': 'HomeProxy 代理', 'Edit nodes': '节点设置', 'Nodes': '节点', 'Node': '节点',
	'Client settings': '客户端设置', 'Node settings': '节点设置', 'Server settings': '服务器设置', 'Service status': '服务状态',
	'Routing Settings': '路由设置', 'DNS Settings': 'DNS 设置', 'Routing Rules': '分流规则', 'Dashboard': '仪表盘',
	'Access Control': '访问控制', 'Tailscale': 'Tailscale 组网', 'Subscriptions': '订阅', 'Interface Control': '接口控制',
	'LAN IP Policy': '局域网 IP 策略', 'WAN IP Policy': '广域网 IP 策略', 'Proxy Domain List': '代理域名列表', 'Direct Domain List': '直连域名列表',
	'Main node': '主节点', 'Disable': '关闭', 'URLTest': '自动测速', 'Test interval': '测速间隔', 'Test tolerance': '测速容差',
	'DNS server': 'DNS 服务器', 'China DNS server': '国内 DNS 服务器', 'DNS server (fallback)': 'DNS 服务器（备用）',
	'China DNS server (fallback)': '国内 DNS 服务器（备用）', 'DNS fallback strategy': 'DNS 备用策略', 'DNS fallback timeout': 'DNS 备用超时',
	'Routing mode': '路由模式', 'Bypass mainland China': '绕过中国大陆', 'Global': '全局', 'Routing ports': '路由端口',
	'All ports': '所有端口', 'Proxy mode': '代理模式', 'TCP/IP stack': 'TCP/IP 协议栈', 'Bypass China traffic': '绕过中国流量',
	'Reject QUIC to non-China': '拒绝非中国 QUIC', 'IPv6 support': 'IPv6 支持', 'Routing rule': '分流规则', 'Add a routing rule': '添加分流规则',
	'Enable': '启用', 'Service': '服务', 'Service name': '服务名称', 'Custom': '自定义', 'Custom rule type': '自定义规则类型',
	'Domain list': '域名列表', 'Custom domains': '自定义域名', 'Direct': '直连', 'Reject': '拒绝', 'Same as main node': '同主节点',
	'Separate URLTest': '独立自动测速', 'Interrupt existing connections': '中断现有连接', 'Listen port': '监听端口', 'API secret': 'API 密钥',
	'Open dashboard': '打开仪表盘', 'Listen interfaces': '监听接口', 'Bind interface': '绑定接口', 'Proxy filter mode': '代理过滤模式',
	'Proxy listed only': '仅代理列表内', 'Proxy all except listed': '代理除列表外全部', 'Direct IPv4 IP-s': '直连 IPv4 地址', 'Direct IPv6 IP-s': '直连 IPv6 地址',
	'Proxy IPv4 IP-s': '代理 IPv4 地址', 'Proxy IPv6 IP-s': '代理 IPv6 地址', 'Direct MAC-s': '直连 MAC 地址', 'Proxy MAC-s': '代理 MAC 地址',
	'Gaming mode IPv4 IP-s': '游戏模式 IPv4 地址', 'Gaming mode IPv6 IP-s': '游戏模式 IPv6 地址', 'Gaming mode MAC-s': '游戏模式 MAC 地址',
	'Global proxy IPv4 IP-s': '全局代理 IPv4 地址', 'Global proxy IPv6 IP-s': '全局代理 IPv6 地址', 'Global proxy MAC-s': '全局代理 MAC 地址',
	'Enable Tailscale': '启用 Tailscale', 'Authentication key': '认证密钥', 'Login status': '登录状态', 'Control server': '控制服务器',
	'Hostname': '主机名', 'Accept routes': '接受路由', 'Exit node': '出口节点', 'Advertised routes': '通告路由', 'Advertise as exit node': '通告为出口节点',
	'Allow LAN access with exit node': '出口节点时允许访问局域网',
	'Apply': '应用', 'Applied': '已应用', 'Label': '名称', 'Type': '类型', 'Address': '地址', 'Port': '端口', 'Username': '用户名', 'Password': '密码',
	'Add a node': '添加节点', 'Import share links': '导入分享链接', 'Import': '导入', 'Cancel': '取消', 'Save': '保存', 'Save & Apply': '保存并应用',
	'Reset': '重置', 'Add': '添加', 'Delete': '删除', 'Edit': '编辑', 'Dismiss': '关闭', 'Close': '关闭',
	'Daily GeoIP refresh time. Subscription updates are configured independently for each URL below.': '每日 GeoIP 刷新时间。订阅更新在下方按每个订阅地址分别设置。', 'Auto update': '自动更新', 'Geodata update time': '地理数据更新时间', 'Update via proxy': '通过代理更新', 'Subscription URL-s': '订阅地址',
	'Filter nodes': '过滤节点', 'Blacklist mode': '黑名单模式', 'Whitelist mode': '白名单模式', 'Filter keywords': '过滤关键词',
	'User-Agent': '用户代理(UA)', 'Allow insecure': '允许不安全连接', 'Default packet encoding': '默认包编码',
	'Save subscriptions settings': '保存订阅设置', 'Save current settings': '保存当前设置', 'Update nodes from subscriptions': '从订阅更新节点',
	'Remove all nodes from subscriptions': '移除所有订阅节点', 'No subscription available': '没有可用订阅', 'No subscription node': '没有订阅节点',
	'Transport': '传输方式', 'TLS': 'TLS 加密', 'TLS SNI': 'TLS SNI', 'TLS ALPN': 'TLS ALPN', 'Multiplex': '多路复用', 'Path': '路径', 'Host': '主机',
	'None': '无', 'none': '无', 'default': '默认', 'Default': '默认', 'auto': '自动', 'Collecting data...': '正在收集数据……',
	'RUNNING': '运行中', 'NOT RUNNING': '未运行', 'Current node': '当前节点',
	'YouTube': '油管视频', 'GitHub': '代码托管', 'Telegram': '电报', 'Twitter/X': '推特/X', 'TikTok': '抖音国际版',
	'Cloudflare': '奈飞与CF网络', 'Google': '谷歌', 'Selector': '选择组', 'URLTest': '自动测速', 'Fallback': '故障转移',
	'LoadBalance': '负载均衡', 'Load Balance': '负载均衡', 'Relay': '中继', 'Custom rule': '自定义规则',
	'Unsaved Changes': '未保存的更改', 'Changes': '更改', 'Configuration': '配置'
};

const HP_SKIP_TAGS = { SCRIPT: 1, STYLE: 1, TEXTAREA: 1, INPUT: 1, CODE: 1, PRE: 1 };

function hpTranslate(root) {
	if (!root || !document.createTreeWalker) return;
	const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, null);
	const nodes = [];
	while (walker.nextNode()) nodes.push(walker.currentNode);

	nodes.forEach((n) => {
		const p = n.parentNode;
		if (!p || HP_SKIP_TAGS[p.nodeName] || (p.closest && p.closest('.hp-rule-custom-name,.hp-rule-table li[data-value=\"custom\"]'))) return;
		const raw = n.nodeValue;
		if (!raw) return;
		const t = raw.trim();
		if (!t || !Object.prototype.hasOwnProperty.call(HP_I18N, t)) return;
		n.nodeValue = raw.replace(t, HP_I18N[t]);
	});

	root.querySelectorAll('input[type=button], input[type=submit]').forEach((b) => {
		const v = (b.value || '').trim();
		if (Object.prototype.hasOwnProperty.call(HP_I18N, v)) b.value = HP_I18N[v];
	});
}

const HP_MODE_KEY='hp-theme-mode';
function hpSetMode(mode){document.documentElement.dataset.hpMode=mode;try{localStorage.setItem(HP_MODE_KEY,mode)}catch(e){} const b=document.getElementById('hp-mode-toggle');if(b){b.setAttribute('aria-checked',String(mode==='teal'));const tip=mode==='teal'?'当前深色，点击切换浅色':'当前浅色，点击切换深色';b.title=tip;b.setAttribute('aria-label',tip);const lb=b.querySelector('.lb');if(lb&&!lb.querySelector('.hp-mode-light'))lb.innerHTML='<span class="hp-mode-light">浅色</span><span class="hp-mode-sep">/</span><span class="hp-mode-dark">深色</span>'}}
function hpBuildToggle(){if(!document.body)return;let b=document.getElementById('hp-mode-toggle');if(!b){b=document.createElement('button');b.type='button';b.id='hp-mode-toggle';b.setAttribute('role','switch');b.innerHTML='<span class="lb"></span><span class="sw" aria-hidden="true"><span class="knob"></span></span>';b.addEventListener('click',()=>hpSetMode(document.documentElement.dataset.hpMode==='teal'?'blue':'teal'));}
 const host=document.querySelector('#status_bar')||document.querySelector('#view .cbi-map')||document.querySelector('#view');if(host&&!b.isConnected)host.prepend(b);hpSetMode(document.documentElement.dataset.hpMode||'teal');}
function hpMarkInfo(root){
	if(!root||!root.querySelectorAll)return;
	const roots=[root];
	document.querySelectorAll('.modal,#modal_overlay').forEach((m)=>{if(m!==root&&!(root.contains&&root.contains(m)))roots.push(m)});
	roots.forEach((r)=>{
		if(!r.querySelectorAll)return;
		r.querySelectorAll('.cbi-value-title').forEach((label)=>{
			let icon=null;
			label.querySelectorAll('button,span,i,a,div,svg').forEach((n)=>{
				const text=(n.textContent||'').trim();
				const cls=(n.className&&n.className.baseVal!==undefined)?n.className.baseVal:(n.className||'');
				const hint=cls+' '+((n.getAttribute&&n.getAttribute('title'))||'')+' '+((n.getAttribute&&n.getAttribute('aria-label'))||'');
				if(/^(?:\u24d8|\u2139\ufe0f?|i)$/.test(text)||/info|help|tooltip/i.test(hint)||(n.tagName==='svg'&&!text))icon=n;
			});
			if(!icon)return;
			icon.classList.add('hp-compact-info');
			let unit=icon;
			while(unit.parentNode&&unit.parentNode!==label)unit=unit.parentNode;
			if(unit!==icon&&unit.parentNode===label)unit.classList.add('hp-compact-info-wrap');
			const existing=label.querySelector(':scope > .hp-compact-label-text');
			if(existing){
				/* Icon nested inside the capsule: unit climbs to the capsule
				   itself, so move the icon (not the capsule) out to the right. */
				if(existing.contains(icon)&&icon!==existing&&(icon.parentNode!==label||icon!==existing.nextSibling))label.insertBefore(icon,existing.nextSibling);
				else if(unit!==existing&&existing.contains(unit)&&(unit.parentNode!==label||unit!==existing.nextSibling))label.insertBefore(unit,existing.nextSibling);
				else if(unit.parentNode===label&&unit!==existing&&unit!==existing.nextSibling)label.insertBefore(unit,existing.nextSibling);
				return;
			}
			const nodes=Array.from(label.childNodes).filter((t)=>t!==unit&&!(t.nodeType===1&&t.contains&&t.contains(icon))&&((t.nodeType===3&&t.nodeValue.trim())||(t.nodeType===1&&!t.classList.contains('hp-compact-info')&&!/^(?:INPUT|SELECT|TEXTAREA|BUTTON)$/.test(t.tagName))));
			if(nodes.length){const span=document.createElement('span');span.className='hp-compact-label-text';label.insertBefore(span,nodes[0]);nodes.forEach((t)=>span.appendChild(t));if(unit.parentNode===label)label.insertBefore(unit,span.nextSibling);}
		});
		r.querySelectorAll('.cbi-value :is(button,span,i,a)').forEach((n)=>{
			if(n.children.length||n.closest('.cbi-value-title'))return;
			const text=(n.textContent||'').trim();
			if(!/^(?:\u24d8|\u2139\ufe0f?|i)$/.test(text))return;
			if(!(n.tagName==='BUTTON'||n.getAttribute('role')==='button'||n.classList.contains('hp35-info')||/info|help|tooltip/i.test(n.className||'')))return;
			n.classList.add('hp-compact-info');
		});
	});
}
function hpMarkNodeCapsules(root){
	if(!root||!root.querySelectorAll)return;
	root.querySelectorAll('.cbi-section-table').forEach((table)=>{
		const head=table.querySelector('thead tr')||table.querySelector(':scope > .tr');
		if(!head)return;
		const heads=Array.from(head.children).map((c)=>(c.textContent||'').trim());
		let nameCol=heads.findIndex((t)=>t==='名称'||t==='节点名称'||t==='Name');
		let labelCol=heads.findIndex((t)=>t==='卷标'||t==='标签'||t==='Label');
		const serviceCol=heads.findIndex((t)=>t==='服务'||t==='Service');
		if((nameCol<0||labelCol<0)&&table.querySelector('.hp-node-checkbox-cell')){
			if(nameCol<0)nameCol=1;if(labelCol<0)labelCol=3;
		}
		if(serviceCol>=0)table.classList.add('hp-rule-table');
		const HP_SVC_CN={YouTube:'油管视频',GitHub:'代码托管',Telegram:'电报','Twitter/X':'推特/X',TikTok:'抖音国际版',Cloudflare:'奈飞与CF网络',Google:'谷歌',Custom:'自定义规则'};
		const cnService=(cell,rowName)=>{if(!cell)return;const rn=(HP_SVC_CN[rowName]||rowName||'').replace(/规则集$/,'');const seen=new Set();const hid=cell.querySelector('input[type=hidden]');const hv=hid?hid.value:null;cell.querySelectorAll('li,option').forEach((li)=>{const t=(li.textContent||'').trim();const val=li.getAttribute&&(li.getAttribute('data-value')||li.getAttribute('value'));const sel=(li.hasAttribute&&li.hasAttribute('selected'))||li.selected||(li.classList&&li.classList.contains('selected'))||(hv!=null&&val===hv);if((t==='Custom'||t==='自定义规则')&&rn&&sel)li.textContent=rn;else if(HP_SVC_CN[t]&&t!=='Custom')li.textContent=HP_SVC_CN[t];else if(/规则集$/.test(t))li.textContent=t.replace(/规则集$/,'');const key=(t==='Custom'||t==='自定义规则')?'自定义规则':(val||(li.textContent||'').trim());if(key){if(seen.has(key)&&!sel){li.style.display='none';li.setAttribute('aria-hidden','true')}else seen.add(key)}});const walker=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT,null);const texts=[];while(walker.nextNode())texts.push(walker.currentNode);texts.forEach((n)=>{if(n.parentNode&&n.parentNode.closest&&n.parentNode.closest('li,option'))return;const t=(n.nodeValue||'').trim();if((t==='Custom'||t==='自定义规则')&&rn)n.nodeValue=n.nodeValue.replace(t,rn);else if(HP_SVC_CN[t]&&t!=='Custom')n.nodeValue=n.nodeValue.replace(t,HP_SVC_CN[t]);else if(/规则集$/.test(t))n.nodeValue=n.nodeValue.replace(/规则集(\s*)$/,'$1')});};
		const wrap=(cell,kind,n)=>{
			if(!cell||cell.querySelector(':scope > .hp-node-capsule'))return;
			if(cell.querySelector('input,select,textarea,button,a,.cbi-dropdown,.hp-lat,.hp-node-capsule'))return;
			if(!(cell.textContent||'').trim())return;
			if(kind==='name'&&serviceCol>=0){const w=document.createTreeWalker(cell,NodeFilter.SHOW_TEXT,null);let tn;while(tn=w.nextNode())tn.nodeValue=tn.nodeValue.replace(/规则集(\s*)$/,'$1');}
			const span=document.createElement('span');
			span.className='hp-node-capsule hp-node-'+kind+'-capsule hp-cap-'+(n%6+1);
			while(cell.firstChild)span.appendChild(cell.firstChild);
			cell.appendChild(span);
		};
		Array.from(head.children).forEach((cell,c)=>wrap(cell,c===nameCol?'name':c===labelCol?'label':'head',c));
		table.querySelectorAll('tbody tr, tr[data-section-id], :scope > .tr').forEach((row,i)=>{
			if(row===head||!row.children.length)return;
			Array.from(row.children).forEach((cell,c)=>{
				if(c===serviceCol)return;
				wrap(cell,c===nameCol?'name':c===labelCol?'label':'cell',i+c);
			});
			if(serviceCol>=0) {
                const nameCell=nameCol>=0?row.children[nameCol]:null, service=row.children[serviceCol];
                const sid=row.getAttribute('data-section-id')||row.getAttribute('data-sid');
                let sec=null;
                try { if(sid && typeof uci!=='undefined' && uci && typeof uci.get==='function') sec=uci.get('homeproxy',sid); } catch(e) {}
                const hidden=service&&service.querySelector('input[type=hidden]');
                const select=service&&service.querySelector('select');
                const source=hidden ? hidden.value : select ? select.value : sec&&sec.source;
                const custom=sec&&sec['.type']==='app_rule'&&source==='custom' ? String(sec.custom_service_name||'').trim() : '';
                const nameEl=nameCell&&(nameCell.querySelector(':scope > .hp-node-capsule')||nameCell);
                if(nameEl && !nameEl.querySelector('a,button,input,select,textarea,.cbi-dropdown') && sec && sec['.type']==='app_rule') {
                  if(!nameEl.hasAttribute('data-hp-rule-original')) nameEl.setAttribute('data-hp-rule-original',(nameEl.textContent||'').trim());
                  const desired=custom||nameEl.getAttribute('data-hp-rule-original');
                  nameEl.classList.toggle('hp-rule-custom-name',!!custom);
                  if(desired && nameEl.textContent!==desired) nameEl.textContent=desired;
                }
                const rowName=nameCell?(nameCell.textContent||'').trim():'';
                cnService(service,custom||rowName);
                if(service && sec && sec['.type']==='app_rule') {
                  service.querySelectorAll('li[data-value="custom"], option[value="custom"]').forEach(el=>{
                    const desired=custom||'自定义规则';
                    if(el.textContent!==desired) el.textContent=desired;
                  });
                }
              }
		});
	});
}

function hpMarkLatency(root){
	if(!root||!root.querySelectorAll||!document.createTreeWalker)return;
	const walker=document.createTreeWalker(root,NodeFilter.SHOW_TEXT,null);
	const nodes=[];
	while(walker.nextNode())nodes.push(walker.currentNode);
	nodes.forEach((n)=>{
		const p=n.parentNode;
		if(!p||HP_SKIP_TAGS[p.nodeName])return;
		if(p.closest&&p.closest('.hp-lat,.hp-netq-card,.hp-netq-detail,script,style,textarea,input,code,pre'))return;
		const raw=n.nodeValue||'';
		if(!/\d+(?:\.\d+)?\s*ms\b/.test(raw))return;
		const frag=document.createDocumentFragment();
		let last=0,m;
		const re=/(\d+(?:\.\d+)?)\s*ms\b/g;
		while((m=re.exec(raw))){
			if(m.index>last)frag.appendChild(document.createTextNode(raw.slice(last,m.index)));
			const v=parseFloat(m[1]);
			const span=document.createElement('span');
			span.className='hp-lat '+(v<=120?'hp-lat-g':v<=400?'hp-lat-w':'hp-lat-b');
			span.textContent=m[1]+'ms';
			frag.appendChild(span);
			last=m.index+m[0].length;
		}
		if(last<raw.length)frag.appendChild(document.createTextNode(raw.slice(last)));
		p.replaceChild(frag,n);
	});
}
function hpMarkStatus(root){
	const st=(root&&root.querySelector&&root.querySelector('#service_status'))||document.getElementById('service_status');
	if(!st)return;
	/* Latency capsule stands alone: drop the parentheses around it. */
	st.querySelectorAll('.hp-lat').forEach((lat)=>{
		const strip=(dir)=>{
			let n=lat;
			while(n&&n!==st){
				let sib=dir<0?n.previousSibling:n.nextSibling;
				while(sib){
					if(sib.nodeType===3){
						const before=sib.nodeValue;
						sib.nodeValue=dir<0?before.replace(/[(（]\s*$/,''):before.replace(/^\s*[)）]/,'');
						if(sib.nodeValue!==before)return;
						if(before.trim())return;
					}else if(sib.nodeType===1){
						const t=(sib.textContent||'').trim();
						if(t===(dir<0?'(':' )').trim()||t===(dir<0?'（':'）')){sib.remove();return;}
						if(t)return;
					}
					sib=dir<0?sib.previousSibling:sib.nextSibling;
				}
				n=n.parentNode;
			}
		};
		strip(-1);strip(1);
	});
	if(st.querySelector(':scope > .hp-status-line'))return;
	const groups=[];let cur=[];
	Array.from(st.childNodes).forEach((n)=>{
		if(n.nodeName==='BR'){groups.push(cur);cur=[];n.remove();return;}
		if(n.nodeType===1&&/^(DIV|P)$/.test(n.nodeName)){if(cur.length){groups.push(cur);cur=[];}groups.push([n]);return;}
		cur.push(n);
	});
	if(cur.length)groups.push(cur);
	groups.forEach((g)=>{
		if(!g.some((n)=>(n.textContent||'').trim()))return;
		if(g.length===1&&g[0].nodeType===1&&/^(DIV|P)$/.test(g[0].nodeName)){g[0].classList.add('hp-status-line');return;}
		const span=document.createElement('span');
		span.className='hp-status-line';
		st.insertBefore(span,g[0]);
		g.forEach((n)=>span.appendChild(n));
	});
}
function hpLogText(clearBtn){
	let scope=clearBtn;
	for(let i=0;i<8&&scope;i++){
		const fields=scope.querySelectorAll?Array.from(scope.querySelectorAll('textarea,pre,code')):[];
		const field=fields.filter((n)=>{
			if(n===clearBtn||!(clearBtn.compareDocumentPosition(n)&4))return false;
			const between=Array.from(scope.querySelectorAll('button,input[type=button],input[type=submit]')).some((b)=>b!==clearBtn&&/^(清空日志|Clean log|Clear log)$/i.test(String(b.value||b.textContent||'').trim())&&(clearBtn.compareDocumentPosition(b)&4)&&(b.compareDocumentPosition(n)&4));
			return !between;
		}).sort((a,b)=>String(b.value||b.textContent||'').length-String(a.value||a.textContent||'').length)[0];
		if(field)return String(field.value!=null?field.value:field.textContent||'');
		scope=scope.parentElement;
	}
	return '';
}
function hpLogButtons(root){
	root.querySelectorAll('button,input[type=button],input[type=submit]').forEach((clearBtn)=>{
		const label=String(clearBtn.value||clearBtn.textContent||'').trim();
		if(!/^(清空日志|Clean log|Clear log)$/i.test(label)||clearBtn.dataset.hpLogTools)return;
		clearBtn.dataset.hpLogTools='1';
		const headings=Array.from(root.querySelectorAll('h2,h3,h4,legend')).filter((h)=>h.compareDocumentPosition(clearBtn)&4);
		const title=(headings[headings.length-1]?.textContent||'HomeProxy 日志').trim();
		const make=(text,action)=>{
			const b=document.createElement('button');
			b.type='button';b.className='cbi-button hp-log-tool';b.textContent=text;
			b.addEventListener('click',async()=>{
				const textValue=hpLogText(clearBtn);
				if(action==='download'){
					const a=document.createElement('a');
					a.href=URL.createObjectURL(new Blob([textValue],{type:'text/plain;charset=utf-8'}));
					a.download=title.replace(/[\\/:*?"<>|]+/g,'-')+'.log';
					document.body.appendChild(a);a.click();a.remove();
					setTimeout(()=>URL.revokeObjectURL(a.href),1000);
				}else{
					try{await navigator.clipboard.writeText(textValue);}
					catch(e){
						const t=document.createElement('textarea');
						t.value=textValue;t.style.position='fixed';t.style.opacity='0';
						document.body.appendChild(t);t.select();document.execCommand('copy');t.remove();
					}
					b.textContent='已复制';setTimeout(()=>{b.textContent='复制日志';},1200);
				}
			});
			return b;
		};
		clearBtn.after(make('复制日志','copy'));
		clearBtn.after(make('下载日志','download'));
	});
}
function hpVersionBadge(root){const host=root.id==='view'?root:document.getElementById('view');if(!host)return;let b=host.querySelector('#hp-layer-version');const t='● HomeProxy 界面 '+HP_LAYER_VERSION+' 已生效';if(!b){b=document.createElement('div');b.id='hp-layer-version';b.className='hp-layer-version';host.insertBefore(b,host.firstChild)}if(b.textContent!==t)b.textContent=t}
const hpUciGet=rpc.declare({object:'uci',method:'get',params:['config','section','option'],expect:{value:''}});
const hpUciSet=rpc.declare({object:'uci',method:'set',params:['config','section','values']});
const hpUciCommit=rpc.declare({object:'uci',method:'commit',params:['config']});
function hpMainMode(root){
 const row=root.querySelector('.cbi-value[data-name="main_node"]')||root.querySelector('[id*="cbi-homeproxy-config-main_node"]');
 if(!row||row.querySelector('#hp-main-mode'))return;
 const b=document.createElement('button');b.type='button';b.id='hp-main-mode';b.className='hp-main-mode';
 let manual=false;
 const paint=()=>{b.innerHTML='主节点 <span class="'+(manual?'':'hp-mm-on')+'">自动测速</span>/<span class="'+(manual?'hp-mm-on':'')+'">手动选择</span>';b.title=manual?'当前手动：主组是选择组，在分组面板点选节点不被自动切换；点击改回自动测速':'当前自动：主组自动测速选最快；点击改手动选择';b.setAttribute('aria-label',b.title)};
 paint();
 hpUciGet('homeproxy','config','hp_main_manual').then((v)=>{manual=String(v)==='1';paint()}).catch(()=>{});
 b.addEventListener('click',()=>{manual=!manual;paint();hpUciSet('homeproxy','config',{hp_main_manual:manual?'1':'0'}).then(()=>hpUciCommit('homeproxy')).then(()=>{b.title='已保存，点「保存并应用」后生效';}).catch(()=>{manual=!manual;paint();b.title='保存失败，请重试'})});
 (row.querySelector('.cbi-value-field')||row).appendChild(b);
}
/* HP_CN_NEVER_CORE_UI_V1: bypass_china_ip is fixed on in bypass_mainland_china mode;
   replace the old description and lock the checkbox so the UI does not mislead. */
/* HP_CN_NEVER_CORE_UI_V1: bypass_china_ip is fixed on in bypass_mainland_china mode;
 * lock the checkbox and explain why on both Chinese and English pages.
 * HP_BYPASS_LOCK_CHECK_V1: mark the row data-hp-bypass-lock=locked|missing for self-check. */
function hpBypassText(root){
 if(!root||!root.querySelector)return;
 let row=root.querySelector('.cbi-value[data-name="bypass_china_ip"],#cbi-homeproxy-config-bypass_china_ip')
   ||root.querySelector('[data-name="bypass_china_ip"]');
 let inp=root.querySelector('input[id$="bypass_china_ip"],input[name="cbid.homeproxy.config.bypass_china_ip"]');
 if(!row&&inp&&inp.closest)row=inp.closest('.cbi-value');
 if(!inp&&row)inp=row.querySelector('input[type=checkbox],input[id*="bypass_china_ip"]');
 if(!row&&!inp)return;
 if(row)row.setAttribute('data-hp-bypass-lock',inp?'locked':'missing');
 if(!inp){
  if(window.console&&console.warn)console.warn('[homeproxy-theme] bypass_china_ip row found but checkbox missing; lock not applied');
  return;
 }
 if(inp.type!=='checkbox'&&inp.tagName!=='INPUT')return;
 if(!inp.checked)inp.checked=true;
 if(!inp.disabled)inp.disabled=true;
 if(!row&&inp.closest)row=inp.closest('.cbi-value');
 if(!row)return;
 const zh=/[\u4e00-\u9fff]/.test((row.textContent||'')+(document.documentElement&&document.documentElement.lang||''))||/^zh/i.test(document.documentElement&&document.documentElement.lang||'');
 const t=zh?'绕过中国大陆模式下固定开启：防火墙始终直连国内 IPv4/IPv6，此开关不能再关闭。':'Fixed on in Bypass mainland China mode: the firewall always bypasses mainland IPv4/IPv6 traffic; this switch can no longer be turned off.';
 let desc=row.querySelector('.cbi-value-description');
 if(!desc){desc=document.createElement('div');desc.className='cbi-value-description';(row.querySelector('.cbi-value-field')||row).appendChild(desc);}
 if(desc.textContent!==t)desc.textContent=t;
}
function hpRefresh(root){if(!root||!root.querySelectorAll)return;hpVersionBadge(root);hpTranslate(root);hpBypassText(root);hpMarkInfo(root);hpMarkNodeCapsules(root);hpMarkLatency(root);hpMarkStatus(root);hpLogButtons(root);hpMainMode(root);hpBuildToggle()}
function hpInstall(){
 if(!window.__hpRuleDisplayChange){window.__hpRuleDisplayChange=true;document.addEventListener('cbi-dropdown-change',ev=>{if(ev.target && ev.target.closest && ev.target.closest('.hp-rule-table'))requestAnimationFrame(()=>hpMarkNodeCapsules(document.getElementById('view')));});}
 document.documentElement.classList.add('hp-homeproxy-page');if(!document.getElementById('hp-theme-css')){const s=document.createElement('style');s.id='hp-theme-css';s.textContent=HP_THEME_CSS;document.head.appendChild(s)}let mode='teal';try{const saved=localStorage.getItem(HP_MODE_KEY);if(saved==='blue'||saved==='teal')mode=saved}catch(e){}document.documentElement.dataset.hpMode=mode;
 if(document.readyState==='loading')document.addEventListener('DOMContentLoaded',()=>hpRefresh(document.getElementById('view')||document.body),{once:true});else hpRefresh(document.getElementById('view')||document.body);
 if(window.__hpCleanThemeObserver&&typeof window.__hpCleanThemeObserver.disconnect==='function')window.__hpCleanThemeObserver.disconnect();
 if(!window.__hpCleanThemeObserverV2&&window.MutationObserver){let pending=false,hiddenPending=false;const schedule=()=>{if(document.hidden){hiddenPending=true;return;}if(pending)return;pending=true;const run=()=>{pending=false;if(document.hidden){hiddenPending=true;return;}const v=document.getElementById('view');if(v)hpRefresh(v)};if(window.requestAnimationFrame)requestAnimationFrame(run);else setTimeout(run,0)};window.__hpCleanThemeObserverV2=new MutationObserver(records=>{const v=document.getElementById('view');const relevant=records.some(r=>{const t=r.target;if(v&&(t===v||v.contains(t)))return true;if(t.nodeType===1&&t.closest&&t.closest('.modal,#modal_overlay'))return true;return Array.from(r.addedNodes).concat(Array.from(r.removedNodes)).some(n=>n.nodeType===1&&((v&&(n===v||n.contains(v)))||(n.matches&&n.matches('.modal,#modal_overlay'))||(n.querySelector&&n.querySelector('.modal,#modal_overlay'))))});if(relevant)schedule()});window.__hpCleanThemeObserverV2.observe(document.documentElement,{childList:true,subtree:true});document.addEventListener('visibilitychange',()=>{if(!document.hidden&&hiddenPending){hiddenPending=false;schedule()}})}}
hpInstall();
return baseclass.extend({apply:hpInstall,init:hpInstall,inject:hpInstall,install:hpInstall,render:hpInstall,refresh:hpRefresh,translate:hpTranslate});
__HP_EOF__
hp_put /www/luci-static/resources/homeproxy-urltest-selector.js <<'__HP_EOF__'
'use strict';
'require baseclass';
'require uci';
'require dom';
'require fs';

/*
 * HomeProxy 节点选择器（统一界面）
 *  - 自动测速（主节点）：订阅组卡片（每组可设取用数量）+ 节点双栏，沿用 hp_urltest_* 稳定抽样
 *  - 故障转移 / 负载均衡（主节点）以及路由节点弹窗里的三种节点列表：同样的卡片 + 双栏，直接写回原控件
 *  操作：点卡片 = 整组加入/移除；左栏点击 = 加入；右栏点击 = 移除；Shift+点击 = 连选；▲ = 上移
 */

const ST = { config: 'homeproxy', hashFn: null, proxyNodes: {}, root: null, pool: null, timer: null, started: false, health: {}, renders: [] };

/* HP_PICK_SMART_V1：重复节点 / 出口在中国的节点。
 *   重复 = 别名/名称、所属订阅组（项目）连同全部配置都完全相同（hpDupKey）。
 *   lee 纠正（2026-12-14）：9 个域名用在几十个项目里，已用别名名称区分，
 *   不同别名不是重复：一键入选不跳过，卡片不显示「与其它组相同」警告。
 *   hpTunKey 只作每日实测健康记录指纹，不再作重复判定。
 *   中国 = 名字带 (CN) / [CN] / 🇨🇳 / CN 开头，或每日实测记录（/etc/homeproxy/tunnel-health.json）7 天内测出出口在中国。 */
const HP_CN_RE = /\([Cc][Nn]\)|（CN）|\[CN\]|🇨🇳|^[ \t]*CN([ \t_|-]|$)/;
function hpTunKey(s) {
  const k = [];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.' || n === 'label' || n === 'grouphash') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    v = String(v == null ? '' : v);
    if (n === 'masque_link') v = v.replace(/#.*$/, '');
    k.push(n + '=' + v);
  });
  return k.join('&');
}
function hpDupKey(s, label, groupTitle) {
  const k = [ 'label=' + String(label || (s && s.label) || ''), 'group=' + String(groupTitle || ''), 'grouphash=' + String((s && s.grouphash) || '') ];
  Object.keys(s || {}).sort().forEach((n) => {
    if (n.charAt(0) === '.') return;
    let v = s[n];
    if (Array.isArray(v)) v = v.join(',');
    /* masque_link 的 #别名也算进去，不截掉 */
    k.push(n + '=' + String(v == null ? '' : v));
  });
  return k.join('&');
}
function hpFp(str) {
  let h = 5381;
  const b = (typeof TextEncoder !== 'undefined') ? new TextEncoder().encode(str) : Array.from(unescape(encodeURIComponent(str))).map((c) => c.charCodeAt(0));
  for (let i = 0; i < b.length; i++) h = (h * 33 + b[i]) % 4294967296;
  return ('0000000' + h.toString(16)).slice(-8);
}
/* 官方 WARP 端点（162.159.192-207.x / 188.114.96-99.x / 2606:4700:… / *.cloudflareclient.com）直连：
 * Cloudflare 按连进来的宽带给出口 IP 标归属地 → 从国内直连出口就显示中国（AI 网站会拒绝）。
 * 经中转（韩国 211.47…、各国 IPv6 …a29f:c602 这类）或带前置 detour 的不算，出口跟中转所在地走。 */
function hpWarpDirect(s, tun) {
  if (!tun || !s) return false;
  let host = '', detour = !!s.detour;
  const link = String(s.masque_link || '');
  if (link) {
    const m = /^[a-z0-9+.-]+:\/\/(\[[^\]]+\]|[^:\/?#]+)/i.exec(link);
    if (m) host = m[1];
    if (/[?&](detour|dialer[-_]proxy)=/i.test(link)) detour = true;
  } else if (s.masque_json) {
    let o = null;
    try { o = JSON.parse(s.masque_json); } catch (e) { }
    if (o) {
      if (/openvpn/.test(String(o.type || ''))) return false;
      if (o.detour) detour = true;
      const dv = (o.masque && o.masque.device) || o.device || {};
      const pe = Array.isArray(o.peers) && o.peers[0] ? o.peers[0] : {};
      host = String(o.server || pe.address || pe.server || dv.endpoint_v4 || dv.endpoint_v6 || '').replace(/:[0-9]+$/, '');
    }
  }
  if (!host) host = String(s.address || s.server || '');
  if (detour) return false;
  host = host.replace(/^\[|\]$/g, '').toLowerCase();
  const v4 = /^(\d+)\.(\d+)\.(\d+)\.\d+$/.exec(host);
  if (v4) {
    const a = +v4[1], b = +v4[2], c = +v4[3];
    return (a === 162 && b === 159 && c >= 192 && c <= 207) || (a === 188 && b === 114 && c >= 96 && c <= 99);
  }
  return /^2606:4700:/.test(host) || /(^|\.)cloudflareclient\.com$/.test(host);
}
function hpCnWhy(n) {
  if (!n || n.key == null) return '';
  if (HP_CN_RE.test(n.label || '') || HP_CN_RE.test(n.rawLabel || '')) return '名字带 CN';
  const h = ST.health ? ST.health[n.id] : null;
  if (h && h.s === 'cn' && (!h.k || h.k === n.fp) && (Date.now() / 1000 - (+h.t || 0)) < 7 * 86400) return '每日实测：出口在中国';
  if (n.warpCn) return '官方 WARP 端点直连：出口 IP 归属地跟着你的宽带显示中国，AI 网站会拒绝（经中转的不算）';
  return '';
}
function hpIsCn(n) { return !!hpCnWhy(n); }
function hpLoadHealth() {
  if (ST.healthLoading) return;
  ST.healthLoading = true;
  try {
    fs.read('/etc/homeproxy/tunnel-health.json').then((t) => {
      let j = null;
      try { j = JSON.parse(t || '{}'); } catch (e) { }
      if (j && typeof j === 'object') {
        ST.health = j;
        ST.healthN = Object.keys(j).length;
        ST.renders = ST.renders.filter((r) => r.root.isConnected);
        ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } });
      }
    }).catch(() => { ST.healthFail = true; ST.renders.forEach((r) => { try { r.fn(); } catch (e) { } }); });
  } catch (e) { ST.healthFail = true; }
}

/* HP_REAL_TYPE：sing-box JSON 订阅里的节点（vless / openvpn / wireguard …）在 HomeProxy 里统一存成 masque 类型
 * （masque_json 原样透传给核心），界面上换成真实协议显示；隧道判断与生成器 hp_node_is_endpoint 一致。 */
const HP_TUN_TYPES = { wireguard: 1, warp: 1, tailscale: 1, 'masque-client': 1, awg: 1, amneziawg: 1, 'openvpn-client': 1, 'openvpn-server': 1 };
function hpInnerType(s) {
  if (!s || s.type !== 'masque') return '';
  if (s.masque_json) {
    try { const o = JSON.parse(s.masque_json); if (o && o.type) return String(o.type); } catch (e) { }
    return '';
  }
  return 'masque-link';
}
function hpRealType(s) {
  const t = String((s && s.type) || '');
  if (t !== 'masque') return t;
  const x = hpInnerType(s);
  if (x === 'openvpn-client' || x === 'openvpn-server') return 'openvpn';
  if (x === 'masque-client' || x === 'masque-link' || !x) return 'masque';
  if (x === 'awg') return 'amneziawg';
  return x;
}
function hpIsTunnel(s) {
  if (!s) return false;
  if (s.type === 'wireguard') return true;
  if (s.type !== 'masque') return false;
  const x = hpInnerType(s);
  /* masque:// 链接 / 旧版字段：大多是 WARP 的 MASQUE，生成时是 warp 端点 */
  return x === 'masque-link' || !!HP_TUN_TYPES[x];
}
function hpFixLabel(label, s) {
  const t = hpRealType(s);
  const str = String(label == null ? '' : label);
  return (t && t !== 'masque' && str.indexOf('[masque] ') === 0) ? '[' + t + '] ' + str.slice(9) : str;
}
/* client.js 生成 proxy_nodes 之后、建表单之前调用：下拉框（主节点 / 分流规则节点）也显示真实协议 */
function fixNodeLabels(proxyNodes, config) {
  try {
    if (!proxyNodes) return;
    uci.sections(config || 'homeproxy', 'node', (s) => {
      const id = s['.name'];
      if (proxyNodes[id] != null) proxyNodes[id] = hpFixLabel(proxyNodes[id], s);
    });
  } catch (e) { console.error('[homeproxy-ui] fixNodeLabels', e); }
}
const LIST_OPT_RE = /^((main_)?(urltest|fallback|balancer)_nodes|hp_ovpn_g[1-3]_bak)$/;  /* HP_OVPN_BAK_PICKER：测速组备用节点也用卡片/双栏选择器 */
const TITLE_RE = /(URLTest|Fallback|Balancer|自动测速|故障转移|负载均衡).*(nodes|节点)/i;
const MAX_ROWS = 300;
const KIND_NAME = { urltest: '自动测速', fallback: '故障转移', balancer: '负载均衡', backup: '备用' };

function toArr(v) {
  return Array.isArray(v) ? v.slice() : ((v != null && v !== '') ? [ v ] : []);
}

function listValue(config, section, option) {
  return toArr(uci.get(config, section, option));
}

function el(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text != null) node.textContent = text;
  return node;
}

/* 节点名拆分：[vless] 协议高亮 + 「优选域名/优选IP」小徽标（只改显示，不改数据） */
function buildLabel(label) {
  const box = el('span', 'hp-us-label');
  let rest = String(label == null ? '' : label);
  const m1 = rest.match(/^\[([^\]]{1,16})\]\s*/);
  if (m1) {
    box.appendChild(el('span', 'hp-us-proto', m1[1]));
    rest = rest.slice(m1[0].length);
  }
  const m2 = rest.match(/^(优选域名|优选IP|优选ip|优选)\s+/);
  if (m2) {
    box.appendChild(el('span', 'hp-us-badge', m2[1]));
    rest = rest.slice(m2[0].length);
  }
  box.appendChild(document.createTextNode(rest));
  return box;
}

function injectCss() {
  if (document.getElementById('hp-us-css')) return;
  const style = el('style');
  style.id = 'hp-us-css';
  style.textContent = `
.hp-us{margin:6px 0 12px;padding:0;color:inherit;width:100%;max-width:100%;box-sizing:border-box}
.hp-us *{box-sizing:border-box}
.hp-us details{border:0 !important;background:transparent !important;box-shadow:none !important}
.hp-us summary{cursor:pointer;font-weight:800;padding:8px 0;list-style:none}
.hp-us summary::-webkit-details-marker{display:none}
.hp-us summary:before{content:'▸';display:inline-block;margin-right:8px;transition:transform .15s}
.hp-us details[open] summary:before{transform:rotate(90deg)}
.hp-us-help{opacity:.8;font-size:.92em;margin:2px 0 10px;line-height:1.5}
.hp-us-groups{display:grid !important;grid-template-columns:repeat(auto-fill,minmax(min(230px,100%),1fr));gap:8px;margin:8px 0 12px;align-items:stretch !important}
.hp-us-group{display:flex !important;flex-direction:column;gap:4px;padding:8px 10px;border:1px solid var(--border-color,#8886);border-radius:10px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none;height:100% !important;min-height:0 !important;align-self:stretch !important;box-sizing:border-box}
.hp-us-group:hover{border-color:var(--primary-color,#16a085)}
.hp-us-group.on{border:2px solid var(--primary-color,#16a085);background:color-mix(in srgb,var(--primary-color,#16a085) 12%,var(--background-color,#fff))}
.hp-us-group-name{display:block;font-weight:700;font-size:15px !important;white-space:normal;word-break:normal;overflow-wrap:anywhere;line-height:1.3}
.hp-us-group-sub{display:block;opacity:.85;font-size:13px !important;line-height:1.35}
.hp-us-take{display:flex !important;align-items:center;gap:6px;font-size:.88em}
.hp-us-take input{width:72px !important;min-width:0 !important;max-width:72px !important;margin:0 !important;padding:4px 6px !important;height:auto !important}
.hp-us-toolbar{display:flex !important;flex-wrap:wrap;gap:8px;align-items:center;margin:10px 0}
.hp-us-toolbar input,.hp-us-toolbar select{width:auto !important;max-width:100%;margin:0 !important}
.hp-us-search{flex:1 1 220px;min-width:150px}
.hp-us-filter{flex:0 1 220px;min-width:150px}
.hp-us-btn{margin:0 !important;cursor:pointer}
.hp-us-btn[disabled]{opacity:.5;cursor:default}
.hp-us-columns{display:grid !important;grid-template-columns:minmax(0,1fr) minmax(0,1fr);gap:14px}
.hp-us-pane{min-width:0;padding:4px 0}
.hp-us-pane h4{margin:0 0 8px;font-size:1em;font-weight:800}
.hp-us-list{display:flex !important;flex-direction:column;gap:5px;max-height:340px;overflow:auto;padding:0;margin:0}
.hp-us-node{display:flex !important;align-items:center;gap:8px;padding:7px 10px;border:1px solid var(--border-color,#8885);border-radius:8px;background:var(--background-color,#fff);color:inherit;cursor:pointer;min-width:0;user-select:none}
.hp-us-node:hover{border-color:var(--primary-color,#16a085);background:var(--hover-bg,rgba(128,128,128,.12))}
.hp-us-node.sel{border-color:var(--primary-color,#16a085)}
.hp-us-label{flex:1;min-width:0;overflow-wrap:anywhere}
.hp-us-tag{font-size:.78em;opacity:.7;white-space:nowrap;max-width:40%;overflow:hidden;text-overflow:ellipsis}
.hp-us-pos{font-size:.78em;font-weight:800;opacity:.8}
.hp-us-act{font-weight:800;padding:0 6px;border-radius:5px}
.hp-us-act:hover{background:rgba(128,128,128,.25)}
.hp-us-empty{opacity:.65;padding:10px}
.hp-us-more{opacity:.7;padding:6px 10px;font-size:.88em}
.hp-us-stats{font-weight:800;margin:12px 0 4px;padding:10px 12px;border-radius:8px;background:var(--background-color-high,#8881)}
.hp-us-foot{font-size:.86em;opacity:.72;margin-top:6px}
.hp-us-err{color:#fff;background:#c0392b;padding:8px 12px;border-radius:8px;margin:6px 0;font-size:.92em}
.hp-us-usage{display:flex !important;flex-wrap:wrap;align-items:center;gap:8px 12px;margin:4px 0 10px;padding:9px 14px;border:2px solid #f08c00;border-radius:12px;background:#fff8ec !important;color:#4a2a00 !important;line-height:1.5}
.hp-us-usage-k{font-size:.82em;font-weight:800;padding:2px 10px;border-radius:999px;background:#f08c00;color:#fff !important}
.hp-us-usage-v{font-size:1.12em;font-weight:900;color:#a33f00 !important}
.hp-us-usage-n{font-size:.88em;font-weight:600;color:#6b4a1f !important}
.hp-us-group.cur{outline:3px solid #f08c00;outline-offset:1px}
.hp-us-allcard .hp-us-group-name{color:#a33f00}
.hp-us-group-warn{color:#b35c00;opacity:1 !important;font-weight:700}
.hp-us-cardbtn{align-self:flex-start;margin:auto 0 0 !important;-webkit-text-fill-color:#fff !important;padding:5px 16px !important;font-size:14px !important;font-weight:800 !important;border:2px solid #0b5fa5 !important;border-radius:999px !important;background:#0b5fa5 !important;color:#fff !important;text-shadow:none !important;opacity:1 !important;cursor:pointer;line-height:1.3 !important;height:auto !important;min-height:0 !important}
.hp-us-cardbtn:hover{background:#084a82 !important;border-color:#084a82 !important;color:#fff !important}
.hp-us-cardbtn.off{border-color:#b42318 !important;background:#b42318 !important;color:#fff !important}
.hp-us-cardbtn.off:hover{background:#8f1d13 !important;border-color:#8f1d13 !important}
html body #maincontent #view .hp-us button.hp-us-cardbtn,html body #maincontent #view .hp-us button.hp-us-cardbtn.off{color:#fff !important;-webkit-text-fill-color:#fff !important;text-shadow:none !important;opacity:1 !important}
.hp-us-flag{font-size:.74em;font-weight:800;padding:0 6px;border-radius:6px;border:1px solid;white-space:nowrap}
.hp-us-flag.cn{color:#c92a2a;border-color:#e03131;background:#fff5f5}
.hp-us-flag.dup{color:#b35c00;border-color:#f08c00;background:#fff8ec}
@media(max-width:760px){.hp-us-columns{grid-template-columns:1fr}.hp-us-list{max-height:240px}}
`;
  document.head.appendChild(style);
}

/* 读取订阅组与全部节点 */
function loadData() {
  const config = ST.config;
  const groups = [];
  const byHash = Object.create(null);
  for (const raw of listValue(config, 'subscription', 'subscription_url')) {
    try {
      const url = new URL(raw);
      const base = String(raw).replace(/#.*$/, '');
      let title = url.hostname;
      if (url.hash) {
        try { title = decodeURIComponent(url.hash.slice(1)) || url.hostname; } catch (e) { title = url.hash.slice(1) || url.hostname; }
      }
      const hash = ST.hashFn(base);
      if (byHash[hash]) continue;
      const g = { hash, key: hash, title, ids: [], url: base };
      groups.push(g);
      byHash[hash] = g;
    } catch (e) { }
  }
  const manual = { hash: '', key: '_manual', title: '手动添加', ids: [] };
  const nodes = [];
  const byId = Object.create(null);
  uci.sections(config, 'node', (s) => {
    const id = s['.name'];
    const label = hpFixLabel(ST.proxyNodes[id] || s.label || s.address || id, s);
    const g = (s.grouphash && byHash[s.grouphash]) ? byHash[s.grouphash] : manual;
    const key = hpDupKey(s, label, g.title);
    const tun = hpIsTunnel(s);
    const n = { id, label: String(label), rawLabel: String(s.label || ''), type: hpRealType(s), tun, group: g, key, fp: hpFp(hpTunKey(s)), dup: false, warpCn: hpWarpDirect(s, tun) };
    nodes.push(n);
    byId[id] = n;
    g.ids.push(id);
  });
  /* 名称/项目/配置全都相同的节点才算重复：第一个正常，后面的标「重复」；不同别名不标 */
  const firstKey = Object.create(null);
  nodes.forEach((n) => { if (firstKey[n.key]) { n.dup = true; n.dupOf = firstKey[n.key]; } else firstKey[n.key] = n.id; });
  /* 卡片名：订阅链接没写备注时标题只是域名（9 组域名用在几十个项目里分不清），
     用组内节点名最常见的前缀当名字，域名退到后面小字 */
  groups.forEach((g) => {
    if (!g.ids.length) return;
    const cnt = {};
    g.ids.forEach((id) => {
      const l = String((byId[id] || {}).label || '').replace(/^\[[^\]]+\]\s*/, '');
      const m = /^([^\s_\-·|]+)/.exec(l);
      if (m && m[1].length >= 2 && !/^\d+$/.test(m[1])) cnt[m[1]] = (cnt[m[1]] || 0) + 1;
    });
    let best = '', bn = 0;
    Object.keys(cnt).forEach((k) => { if (cnt[k] > bn) { bn = cnt[k]; best = k; } });
    if (best && bn >= Math.max(2, g.ids.length / 3) && g.title.indexOf(best) < 0)
      g.title = best + ' · ' + g.title;
  });
  /* 同名订阅（例如同一个转换站的 H2 / H3 两个链接）：卡片名后面补上区别 */
  const byTitle = Object.create(null);
  groups.forEach((g) => { (byTitle[g.title] = byTitle[g.title] || []).push(g); });
  Object.keys(byTitle).forEach((t) => {
    const set = byTitle[t];
    if (set.length < 2) return;
    const qs = set.map((g) => { try { return new URL(g.url).searchParams; } catch (e) { return new URLSearchParams(''); } });
    const allKeys = new Set();
    qs.forEach((q) => q.forEach((v, k) => allKeys.add(k)));
    const diffKeys = Array.from(allKeys).filter((k) => new Set(qs.map((q) => q.get(k))).size > 1);
    set.forEach((g, i) => {
      let h2 = 0, h3 = 0;
      g.ids.forEach((id) => { const l = byId[id] ? byId[id].label : ''; if (/(^|[^0-9A-Za-z])H2([^0-9A-Za-z]|$)/.test(l)) h2++; if (/(^|[^0-9A-Za-z])H3([^0-9A-Za-z]|$)/.test(l)) h3++; });
      let hint = '';
      if (h2 > h3) hint = 'H2 · TCP';
      else if (h3 > h2) hint = 'H3 · QUIC';
      if (!hint && diffKeys.length)
        hint = diffKeys.slice(0, 2).map((k) => { const v = qs[i].get(k); return v == null ? '无 ' + k : k + '=' + String(v).slice(0, 12); }).join(' ');
      g.title = t + ' · ' + (hint || '#' + (i + 1));
    });
  });
  return { groups, manual, nodes, byId };
}

/*
 * 把已选节点写回原来的列表控件。
 * 不用 setValue：它会逐个重新添加，每添加一个就触发一轮表单检查，节点多时要卡好几秒。
 * 这里一次性替换隐藏控件里的条目，只触发一次变更事件。
 */
function writeList(inst, box, arr, labelOf) {
  const addItem = Array.from(box.children).find((c) => c.classList && c.classList.contains('add-item'));
  if (!addItem) {
    inst.setValue(arr);
    return;
  }
  Array.from(box.children).forEach((c) => {
    if (c.classList && c.classList.contains('item')) box.removeChild(c);
  });
  const name = (inst.options && inst.options.name) || box.id || '';
  const frag = document.createDocumentFragment();
  const seen = new Set();
  arr.forEach((v) => {
    if (v == null || v === '' || seen.has(v)) return;
    seen.add(v);
    const item = el('div', 'item');
    item.appendChild(el('span', '', labelOf ? labelOf(v) : v));
    const hid = document.createElement('input');
    hid.type = 'hidden';
    hid.name = name;
    hid.value = v;
    item.appendChild(hid);
    frag.appendChild(item);
  });
  box.insertBefore(frag, addItem);
  try {
    box.dispatchEvent(new CustomEvent('cbi-dynlist-change', { bubbles: true, detail: { instance: inst, element: box } }));
  } catch (e) { }
}

/* 通用界面：卡片 + 双栏。适配器 ad 决定“选了什么、怎么保存” */
function buildUI(data, ad) {
  const st = { q: '', gf: '', lastL: -1, lastR: -1 };
  const ghost = (id) => ({ id, label: id + '（节点已不存在）', type: '', group: data.manual });
  const nodeOf = (id) => data.byId[id] || ghost(id);

  const root = el('section', 'hp-us' + (ad.pool ? ' hp-urltest-selector' : ''));
  const details = el('details');
  details.open = true;
  details.appendChild(el('summary', '', (ad.usage ? ad.usage + ' — ' : '') + ad.title));
  if (ad.usage) {
    const ub = el('div', 'hp-us-usage');
    ub.appendChild(el('span', 'hp-us-usage-k', '用于'));
    ub.appendChild(el('span', 'hp-us-usage-v', ad.usage));
    if (ad.usageNote) ub.appendChild(el('span', 'hp-us-usage-n', ad.usageNote));
    details.appendChild(ub);
  }
  details.appendChild(el('div', 'hp-us-help', ad.help + ' 卡片：点卡片＝只看这一组；卡片上的「一键入选」＝整组加入（只去掉名称和配置都完全相同的、出口在中国的；同域名不同别名/项目不算重复，不跳过）。'));

  const cards = el('div', 'hp-us-groups');
  details.appendChild(cards);

  const toolbar = el('div', 'hp-us-toolbar');
  const search = el('input', 'hp-us-search');
  search.type = 'search';
  search.placeholder = '搜索节点名称 / 类型 / 订阅组';
  search.setAttribute('autocomplete', 'off');
  const filter = el('select', 'hp-us-filter');
  const optAll = el('option', '', '全部订阅组 / 手动节点');
  optAll.value = '';
  filter.appendChild(optAll);
  ad.groups().forEach((g) => {
    const o = el('option', '', g.title);
    o.value = g.key;
    filter.appendChild(o);
  });
  const btnAdd = el('button', 'cbi-button cbi-button-action hp-us-btn', '全部加入');
  btnAdd.type = 'button';
  const btnDel = el('button', 'cbi-button hp-us-btn', '全部移除');
  btnDel.type = 'button';
  const btnClear = el('button', 'cbi-button cbi-button-negative hp-us-btn', '清空已选');
  btnClear.type = 'button';
  filter.style.setProperty('display', 'none', 'important');	/* 订阅组筛选改成点卡片 */
  const btnCn = el('button', 'cbi-button cbi-button-negative hp-us-btn', '移除中国出口');
  btnCn.type = 'button';
  btnCn.title = '把已选里标「中国出口」的全部移除（以前选进来的也会清掉）';
  btnCn.addEventListener('click', () => { ad.remove(ad.selected().filter((id) => data.byId[id] && hpIsCn(data.byId[id]))); render(); });
  toolbar.append(search, filter, btnAdd, btnDel, btnCn, btnClear);
  details.appendChild(toolbar);

  const columns = el('div', 'hp-us-columns');
  const left = el('div', 'hp-us-pane');
  const leftTitle = el('h4', '', '可选节点 · 点击加入（Shift 连选）');
  const leftList = el('div', 'hp-us-list');
  left.append(leftTitle, leftList);
  const right = el('div', 'hp-us-pane');
  const rightTitle = el('h4', '', '已选节点 · 点击移除（Shift 连选）');
  const rightList = el('div', 'hp-us-list');
  right.append(rightTitle, rightList);
  columns.append(left, right);
  details.appendChild(columns);

  const stats = el('div', 'hp-us-stats');
  details.appendChild(stats);
  /* HP_EP_CAP：已选的 MASQUE / WARP / WireGuard / OpenVPN 隧道节点太多时提示（生成配置时每组只启用 3 个）；vless 等普通节点不算 */
  const tunWarn = el('div', 'hp-us-tunwarn', '');
  tunWarn.style.cssText = 'display:none;margin:8px 0 2px;padding:7px 12px;border:2px solid #f5a524;border-radius:12px;background:rgba(245,165,36,.12);font-weight:600;line-height:1.5';
  details.appendChild(tunWarn);
  /* HP_TUN_CAP_UI：隧道类节点上限输入框，写 homeproxy.config.hp_tunnel_cap（0 = 不限，默认 3），点页面底部“保存并应用”生效 */
  const capBox = el('div', 'hp-us-tuncap', '');
  capBox.style.cssText = 'display:none;margin:8px 0 2px;padding:8px 12px;border:2px solid rgba(80,160,255,.55);border-radius:12px;background:rgba(80,160,255,.10);line-height:1.6;font-weight:600;white-space:pre-wrap';
  const capInfo = el('div', '', '');
  const capRow = el('div', '', '');
  capRow.style.cssText = 'display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:6px';
  const capLabel = el('span', '', '每个使用处最多启用的隧道节点数：');
  const capInput = document.createElement('input');
  capInput.type = 'number';
  capInput.min = '0';
  capInput.max = '99';
  capInput.step = '1';
  capInput.style.cssText = 'width:90px;padding:4px 8px;border-radius:8px;border:2px solid rgba(80,160,255,.6)';
  const capCur = uci.get(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap');
  capInput.value = /^[0-9]+$/.test(String(capCur == null ? '' : capCur)) ? String(capCur) : '3';
  const capHint = el('span', '', '（0 = 不限；改完点页面底部“保存并应用”）');
  capInput.addEventListener('change', () => {
    let v = parseInt(capInput.value, 10);
    if (!(v >= 0)) v = 3;
    if (v > 99) v = 99;
    capInput.value = String(v);
    uci.set(ST.config || 'homeproxy', 'config', 'hp_tunnel_cap', String(v));
    capHint.textContent = '（已记下 ' + v + '，点页面底部“保存并应用”后生效' + ((v === 0 || v > 8) ? '；256MB 内存的路由器不建议超过 8，0 = 不限容易拖垮' : '') + '）';
    render();
  });
  capRow.append(capLabel, capInput, capHint);
  capBox.append(capInfo, capRow);
  details.appendChild(capBox);
  details.appendChild(el('div', 'hp-us-foot', ad.foot));
  root.appendChild(details);

  let leftShown = [];
  let rightShown = [];
  let leftAll = [];
  let rightAll = [];
  let posMap = new Map();
  let leftSkip = { dup: 0, cn: 0 };
  /* 一键入选：去掉出口在中国的、和已选 / 本次已挑的名称+项目+配置全相同的；不同别名不跳过 */
  const smartPick = (ids) => {
    const selKeys = new Set(ad.selected().map((id) => (data.byId[id] || {}).key).filter((k) => k != null));
    const out = [], skip = { dup: 0, cn: 0 };
    ids.forEach((id) => {
      const n = data.byId[id];
      if (!n) return;
      if (hpIsCn(n)) { skip.cn++; return; }
      if (selKeys.has(n.key)) { skip.dup++; return; }
      selKeys.add(n.key);
      out.push(id);
    });
    return { ids: out, skip };
  };
  const skipText = (k) => (k.dup || k.cn) ? '（去掉' + (k.dup ? ' 重复 ' + k.dup : '') + (k.cn ? ' 中国 ' + k.cn : '') + '）' : '';

  const matches = (n) => {
    if (st.gf && n.group.key !== st.gf) return false;
    if (!st.q) return true;
    return (n.label + ' ' + n.id + ' ' + n.type + ' ' + n.group.title).toLowerCase().indexOf(st.q) >= 0;
  };

  function fillList(listEl, items, side, emptyText) {
    const top = listEl.scrollTop;
    listEl.replaceChildren();
    if (!items.length) {
      listEl.appendChild(el('div', 'hp-us-empty', emptyText));
      return [];
    }
    const shown = items.slice(0, MAX_ROWS);
    shown.forEach((n, idx) => {
      const row = el('div', 'hp-us-node' + (side === 'R' ? ' sel' : ''));
      row.setAttribute('role', 'button');
      row.setAttribute('tabindex', '0');
      row.title = '[' + (n.type || '') + '] ' + n.group.title + ' ' + n.label;
      if (side === 'R' && ad.order) row.appendChild(el('span', 'hp-us-pos', '#' + (posMap.get(n.id) || 0)));
      row.appendChild(buildLabel(n.label));
      const why = hpCnWhy(n);
      if (why) { const f = el('span', 'hp-us-flag cn', '中国出口'); f.title = why; row.appendChild(f); row.title += '\n中国出口：' + why; }
      if (n.dup) { const f = el('span', 'hp-us-flag dup', '与已选同配置'); f.title = '和 ' + ((data.byId[n.dupOf] || {}).label || '另一个节点') + ' 名称、所属项目和配置都完全相同，一键入选会自动跳过'; row.appendChild(f); }
      row.appendChild(el('span', 'hp-us-tag', n.group.title));
      if (side === 'R' && ad.order) {
        const up = el('span', 'hp-us-act', '▲');
        up.title = '上移一位（故障转移按顺序尝试）';
        up.addEventListener('click', (ev) => { ev.stopPropagation(); ad.moveUp(n.id); render(); });
        row.appendChild(up);
      }
      row.appendChild(el('span', 'hp-us-act', side === 'R' ? '' : '＋'));
      const act = (ev) => {
        const lastKey = side === 'R' ? 'lastR' : 'lastL';
        let ids = [ n.id ];
        if (ev && ev.shiftKey && st[lastKey] >= 0 && st[lastKey] < shown.length) {
          const a = Math.min(st[lastKey], idx), b = Math.max(st[lastKey], idx);
          ids = shown.slice(a, b + 1).map((x) => x.id);
        }
        if (side === 'R') ad.remove(ids); else ad.add(ids);
        st[lastKey] = idx;
        render();
      };
      row.addEventListener('click', act);
      row.addEventListener('keydown', (ev) => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); act(ev); } });
      listEl.appendChild(row);
    });
    if (items.length > MAX_ROWS)
      listEl.appendChild(el('div', 'hp-us-more', '还有 ' + (items.length - MAX_ROWS) + ' 个没显示，请搜索或选订阅组缩小范围'));
    listEl.scrollTop = top;
    return shown;
  }

  function render() {
    cards.replaceChildren();
    if (!ad.groups().length) cards.appendChild(el('div', 'hp-us-empty', '没有订阅组：只有在「订阅」页保存了订阅链接，这里才会出现订阅组卡片；手动添加的节点请在下面的节点列表里选择。'));
    if (ad.groups().length) {
      const allCard = el('div', 'hp-us-group hp-us-allcard' + (st.gf ? '' : ' cur'));
      allCard.setAttribute('role', 'button');
      allCard.setAttribute('tabindex', '0');
      allCard.appendChild(el('span', 'hp-us-group-name', '全部订阅组'));
      allCard.appendChild(el('span', 'hp-us-group-sub', '共 ' + data.nodes.length + ' 个节点' + (st.gf ? '　点这里看全部' : '　正在看全部')));
      const actAll = () => { st.gf = ''; filter.value = ''; st.lastL = st.lastR = -1; render(); };
      allCard.addEventListener('click', actAll);
      allCard.addEventListener('keydown', (ev) => { if (ev.target === allCard && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); actAll(); } });
      cards.appendChild(allCard);
    }
    ad.groups().forEach((g) => {
      const stt = ad.groupState(g);
      const card = el('div', 'hp-us-group' + (stt.on ? ' on' : '') + (st.gf === g.key ? ' cur' : ''));
      card.setAttribute('role', 'button');
      card.setAttribute('tabindex', '0');
      card.title = g.title + '（点卡片＝只看这一组的节点）';
      card.appendChild(el('span', 'hp-us-group-name', g.title));
      card.appendChild(el('span', 'hp-us-group-sub', stt.sub));
      const nd = g.ids.filter((id) => data.byId[id] && data.byId[id].dup).length;
      const nc = g.ids.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
      if (nd || nc) card.appendChild(el('span', 'hp-us-group-sub hp-us-group-warn', (nd ? '与其它组名称和配置都完全相同 ' + nd + ' 个（一键入选自动跳过，不重复加）' : '') + (nc ? ' 中国出口 ' + nc + ' 个' : '')));
      const take = ad.takeInput ? ad.takeInput(g) : null;
      if (take) card.appendChild(take);
      const btn = el('button', 'cbi-button hp-us-cardbtn' + (stt.on ? ' off' : ''), stt.on ? '整组移出' : '一键入选');
      btn.type = 'button';
      btn.addEventListener('click', (ev) => {
        ev.stopPropagation();
        if (ad.pool) ad.toggleGroup(g);
        else if (stt.on) ad.remove(g.ids);
        else ad.add(smartPick(g.ids).ids);
        render();
      });
      card.appendChild(btn);
      const act = () => { st.gf = (st.gf === g.key) ? '' : g.key; filter.value = st.gf; st.lastL = st.lastR = -1; render(); };
      card.addEventListener('click', act);
      card.addEventListener('keydown', (ev) => { if (ev.target === card && (ev.key === 'Enter' || ev.key === ' ')) { ev.preventDefault(); act(); } });
      cards.appendChild(card);
    });

    const sel = ad.selected();
    const selSet = new Set(sel);
    posMap = new Map(sel.map((id, i) => [ id, i + 1 ]));
    leftAll = data.nodes.filter((n) => !selSet.has(n.id) && matches(n));
    rightAll = sel.map(nodeOf).filter(matches);
    leftShown = fillList(leftList, leftAll, 'L', data.nodes.length ? '没有可加入的节点（已全部选中，或被搜索条件过滤）' : '还没有任何节点，请先在“节点设置”里更新订阅');
    rightShown = fillList(rightList, rightAll, 'R', sel.length ? '没有匹配的已选节点' : '尚未选择节点：左边点一下就加入');
    leftTitle.textContent = '可选节点 · 点击加入（' + leftAll.length + '）';
    rightTitle.textContent = '已选节点 · 点击移除（' + rightAll.length + '）';
    const sp = smartPick(leftAll.map((n) => n.id));
    leftSkip = sp.skip;
    btnAdd.textContent = '一键入选（' + sp.ids.length + '）' + skipText(sp.skip);
    btnAdd.title = '把左栏当前列出的节点全部加入；出口在中国的、和已选配置完全相同的自动去掉（想要它们可以在左栏单独点）';
    btnAdd.disabled = !sp.ids.length;
    btnDel.textContent = '全部移除（' + rightAll.length + '）';
    btnDel.disabled = !rightAll.length;
    btnClear.disabled = !sel.length;
    const selCn = sel.filter((id) => data.byId[id] && hpIsCn(data.byId[id])).length;
    stats.textContent = ad.stats() + (selCn ? '　｜　⚠ 已选里有 ' + selCn + ' 个中国出口（右栏标红，点一下移除；或点下面「移除中国出口」）' : '') +
      '　｜　实测记录：' + (ST.healthN == null ? (ST.healthFail ? '读不到（只按名字 / 官方 WARP 判断）' : '读取中') : ST.healthN + ' 条');
    btnCn.textContent = '移除中国出口（' + selCn + '）';
    btnCn.disabled = !selCn;
    btnCn.style.display = selCn ? '' : 'none';
    const tun = sel.filter((id) => !!(nodeOf(id) || {}).tun).length;
    const capN = parseInt(capInput.value, 10);
    const capShow = isNaN(capN) ? 3 : capN;
    const capAll = data.nodes.filter((n) => n.tun).length;
    capBox.style.display = capAll ? '' : 'none';
    capInfo.textContent = '隧道类节点（有数量限制）= MASQUE / WARP / WireGuard / OpenVPN（列表里按真实协议显示为 [masque] [warp] [wireguard] [openvpn]）。\nvless / vmess / trojan / shadowsocks / hysteria2 / tuic / anytls / socks 等普通代理节点不受限制，全部启用。每个使用处（主节点组、每条分流规则的组）各自最多启用 ' + (capShow ? capShow + ' 个' : '不限') + '；当前全部节点里共有 ' + capAll + ' 个隧道类节点，本组已选 ' + tun + ' 个。';
    if (capShow > 0 && tun > capShow) {
      tunWarn.textContent = '⚠ 已选节点里有 ' + tun + ' 个隧道类节点（MASQUE / WARP / WireGuard / OpenVPN；不是订阅被限制，vless 等普通节点全部启用）：每个在用的节点组只启用 ' + capShow + ' 个（RT-AC42U 只有 256MB 内存，每个隧道都常驻一条连接；上限在上面的输入框改）。不是盲选：先去掉完全重复的，名字带 (CN) 或实测出口在中国的直接排除，再按测速挑最快的；每天凌晨 4 点把全部隧道节点分批实测一遍（HomeProxy 照常运行），组合变了才重启换上测得通且最快的。';
      tunWarn.style.display = '';
    } else tunWarn.style.display = 'none';
  }

  ad.rerender = render;
  search.addEventListener('input', () => { st.q = search.value.trim().toLowerCase(); st.lastL = st.lastR = -1; render(); });
  filter.addEventListener('change', () => { st.gf = filter.value; st.lastL = st.lastR = -1; render(); });
  btnAdd.addEventListener('click', () => { ad.add(smartPick(leftAll.map((n) => n.id)).ids); render(); });
  ST.renders.push({ root, fn: render });
  btnDel.addEventListener('click', () => { ad.remove(rightAll.map((n) => n.id)); render(); });
  btnClear.addEventListener('click', () => { ad.clear(); render(); });
  render();
  return root;
}

/* 自动测速：订阅组 + 手动节点 + 排除节点（沿用 hp_urltest_* 选项，由生成器稳定抽样） */
function poolAdapter(data, mirror) {
  const config = ST.config;
  const hashFn = ST.hashFn;
  const groups = data.groups;
  const knownIds = new Set(data.nodes.map((n) => n.id));
  const enabled = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
  const selectedGroups = new Set(listValue(config, 'config', 'hp_urltest_groups').filter((h) => groups.some((g) => g.hash === h)));
  const manualNodes = new Set(listValue(config, 'config', 'hp_urltest_manual_nodes').filter((id) => knownIds.has(id)));
  const excludedNodes = new Set(listValue(config, 'config', 'hp_urltest_excluded_nodes').filter((id) => knownIds.has(id)));
  const groupCounts = Object.create(null);
  for (const entry of listValue(config, 'config', 'hp_urltest_group_counts')) {
    const parts = String(entry).split('=');
    const count = parseInt(parts[1], 10);
    if (parts[0] && Number.isFinite(count) && count > 0) groupCounts[parts[0]] = count;
  }
  if (!enabled) {
    const legacy = Object.create(null);
    for (const id of listValue(config, 'config', 'main_urltest_nodes')) {
      const n = data.byId[id];
      if (!n) continue;
      if (n.group.hash) {
        selectedGroups.add(n.group.hash);
        legacy[n.group.hash] = (legacy[n.group.hash] || 0) + 1;
      } else manualNodes.add(id);
    }
    Object.keys(legacy).forEach((h) => { if (!groupCounts[h]) groupCounts[h] = legacy[h]; });
  }

  const setList = (option, values) => uci.set(config, 'config', option, values.length ? values : null);

  function stableSample(group, count) {
    const ranked = group.ids.map((id) => ({ id, rank: hashFn(group.hash + ':' + id) }))
      .sort((a, b) => a.rank.localeCompare(b.rank) || a.id.localeCompare(b.id));
    return ranked.slice(0, count).filter((x) => !excludedNodes.has(x.id)).map((x) => x.id);
  }

  function takeOf(g) {
    return Math.max(1, g.ids.length || 1);
  }

  function effective() {
    const groupNodes = new Set();
    for (const g of groups) {
      if (!selectedGroups.has(g.hash)) continue;
      stableSample(g, takeOf(g)).forEach((id) => groupNodes.add(id));
    }
    const merged = [];
    const seen = new Set();
    for (const id of manualNodes) {
      if (knownIds.has(id) && !excludedNodes.has(id) && !seen.has(id)) { merged.push(id); seen.add(id); }
    }
    for (const id of groupNodes) if (!seen.has(id)) { merged.push(id); seen.add(id); }
    return { groupNodes, merged };
  }

  function persist(enableSelector) {
    const already = uci.get(config, 'config', 'hp_urltest_selector_enabled') === '1';
    if (enableSelector !== false || already || selectedGroups.size || manualNodes.size || excludedNodes.size)
      uci.set(config, 'config', 'hp_urltest_selector_enabled', '1');
    setList('hp_urltest_groups', Array.from(selectedGroups));
    setList('hp_urltest_manual_nodes', Array.from(manualNodes));
    setList('hp_urltest_excluded_nodes', Array.from(excludedNodes));
    setList('hp_urltest_group_counts', groups.map((g) => g.hash + '=999999'));
    syncMirror();
  }

  /* 原来的“URLTest 节点”列表是必填项；把当前实际选中的节点同步进去，保存时才不会报“不能为空”。生成器会用自己算出的列表覆盖它。 */
  function syncMirror() {
    if (!mirror) return;
    try {
      writeList(mirror.inst, mirror.box, effective().merged, (id) => (data.byId[id] ? data.byId[id].label : id));
    } catch (e) {
      console.error('[homeproxy-ui] 同步原 URLTest 节点列表失败', e);
    }
  }

  const ad = {
    pool: true,
    order: false,
    usage: '主节点 · 自动测速组（main-out）',
    usageNote: '所有没被分流规则单独指定的流量都走这里',
    title: '自动测速 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或取消（手动导入的节点在「手动添加」组）；左栏点击节点加入，右栏点击节点移除；Shift+点击连选。结果进入实际生成的 main-out 测速组。',
    foot: '修改后用页面底部“保存并应用”提交。订阅抽样按订阅组与节点 ID 的稳定哈希排序，订阅更新后尽量保持原有抽样成员。',
    groups: () => groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: () => effective().merged,
    add(ids) {
      ids.forEach((id) => { manualNodes.add(id); excludedNodes.delete(id); });
      persist();
    },
    remove(ids) {
      const gn = effective().groupNodes;
      ids.forEach((id) => {
        manualNodes.delete(id);
        if (gn.has(id)) excludedNodes.add(id);
      });
      persist();
    },
    groupState(g) {
      const merged = new Set(effective().merged);
      const n = g.ids.filter((id) => merged.has(id)).length;
      const on = g.hash ? selectedGroups.has(g.hash) : (g.ids.length > 0 && n === g.ids.length);
      return { on, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      if (!g.hash) {
        const all = g.ids.length > 0 && g.ids.every((id) => manualNodes.has(id) && !excludedNodes.has(id));
        g.ids.forEach((id) => { if (all) manualNodes.delete(id); else { manualNodes.add(id); excludedNodes.delete(id); } });
      } else if (selectedGroups.has(g.hash)) {
        selectedGroups.delete(g.hash);
      } else {
        selectedGroups.add(g.hash);
        g.ids.forEach((id) => excludedNodes.delete(id));
      }
      persist();
    },
    takeInput: null,
    clear() {
      selectedGroups.clear();
      manualNodes.clear();
      excludedNodes.clear();
      persist();
    },
    moveUp() { },
    syncMirror,
    stats() {
      const e = effective();
      const manualOnly = Array.from(manualNodes).filter((id) => !e.groupNodes.has(id) && knownIds.has(id) && !excludedNodes.has(id)).length;
      return '实际参与测速：' + e.merged.length + ' 个　｜　订阅组抽样：' + e.groupNodes.size + ' 个　｜　单独节点：' + manualOnly + ' 个';
    }
  };
  return ad;
}

/* 故障转移 / 负载均衡 / 路由节点里的节点列表：直接读写原来的列表控件 */
function listAdapter(data, inst, box, kind, ctx) {
  ctx = ctx || {};
  /* HP_OVPN_BAK_SAVE：测速组备用节点直接读写 uci（hp_ovpn_gN_bak），表单保存时原控件不再写（client.js 里 write/remove 已置空），
     这样表单重画、切换开关后已选的不会丢 */
  const direct = (kind === 'backup' && ctx.name);
  let state = (direct ? toArr(uci.get(ST.config, 'config', ctx.name)) : toArr(inst.getValue())).filter((v) => v != null && v !== '');
  const cur = () => state;
  const commit = (arr) => {
    state = arr;
    if (direct) uci.set(ST.config, 'config', ctx.name, arr.length ? arr.slice() : null);
    try { writeList(inst, box, arr, (id) => (data.byId[id] ? data.byId[id].label : id)); } catch (e) { if (!direct) throw e; }
  };
  const ad = {
    pool: false,
    order: true,
    usage: ctx.usage || '',
    usageNote: ctx.note || '',
    title: KIND_NAME[kind] + '节点 · 订阅组卡片 / 节点双栏选择器',
    help: '点订阅组卡片＝整组加入或移除；左栏点击节点加入，右栏点击节点移除；Shift+点击连选；▲ 上移' +
      (kind === 'fallback' ? '（故障转移按从上到下的顺序尝试）。' : '。'),
    foot: '修改后用页面底部“保存并应用”提交。',
    groups: () => data.groups.concat(data.manual.ids.length ? [ data.manual ] : []),
    selected: cur,
    add(ids) {
      const a = cur();
      const s = new Set(a);
      ids.forEach((id) => { if (!s.has(id)) { a.push(id); s.add(id); } });
      commit(a);
    },
    remove(ids) {
      const d = new Set(ids);
      commit(cur().filter((id) => !d.has(id)));
    },
    groupState(g) {
      const s = new Set(cur());
      const n = g.ids.filter((id) => s.has(id)).length;
      const selKeys = new Set(cur().map((id) => (data.byId[id] || {}).key));
      const want = g.ids.filter((id) => { const x = data.byId[id]; return x && !hpIsCn(x) && !s.has(id) && !selKeys.has(x.key); }).length;
      return { on: n > 0 && want === 0, sub: '已选 ' + n + ' / ' + g.ids.length + ' 个节点' };
    },
    toggleGroup(g) {
      const s = new Set(cur());
      if (g.ids.length && g.ids.every((id) => s.has(id))) ad.remove(g.ids); else ad.add(g.ids);
    },
    takeInput: null,
    clear() { commit([]); },
    moveUp(id) {
      const a = cur();
      const i = a.indexOf(id);
      if (i > 0) { const t = a[i - 1]; a[i - 1] = a[i]; a[i] = t; commit(a); }
    },
    stats() { return '已选 ' + cur().length + ' 个节点（共 ' + data.nodes.length + ' 个）'; }
  };
  return ad;
}

function kindOf(name, cv) {
  if (/^hp_ovpn_g[1-3]_bak$/.test(name || '')) return 'backup';
  let m = /(urltest|fallback|balancer)_nodes$/.exec(name || '');
  if (m) return m[1];
  const t = cv.querySelector('.cbi-value-title');
  const text = t ? (t.textContent || '') : '';
  if (/URLTest|自动测速/i.test(text)) return 'urltest';
  if (/Fallback|故障转移/i.test(text)) return 'fallback';
  return 'balancer';
}

/* HP_PICK_USAGE：醒目标出这个选择器是给谁用的（主节点 / 哪条分流规则 / 哪个测速组的备用） */
const HP_RULE_SRC = { openai: 'OpenAI', gemini: 'Gemini', claude: 'Claude', ai: 'AI', youtube: 'YouTube', netflix: 'Netflix', google: 'Google', github: 'GitHub',
  telegram: 'Telegram', twitter: 'Twitter / X', x: 'X', tiktok: 'TikTok', spotify: 'Spotify', disney: 'Disney+', microsoft: 'Microsoft', apple: 'Apple', steam: 'Steam' };
function usageOf(cv, name, kind) {
  const KN = { urltest: '自动测速组', fallback: '故障转移组', balancer: '负载均衡组', backup: '备用节点' };
  let m = /^hp_ovpn_g([1-3])_bak$/.exec(name || '');
  if (m) {
    const gn = uci.get(ST.config, 'config', 'hp_ovpn_g' + m[1] + '_name') || [ '家宽', '视频', '双跳' ][+m[1] - 1];
    return { usage: 'OpenVPN 测速组 ' + m[1] + '「' + gn + '」的备用节点', note: '分流规则选了「OpenVPN 自动测速组-' + gn + '」时：这里和本组一起测速选快的 → 两组都判死才退回主节点' };
  }
  if (/^main_/.test(name || '')) return { usage: '主节点 · ' + (KN[kind] || ''), note: '所有没被分流规则单独指定的流量都走这里' };
  const id = String(cv.id || '');
  m = /^cbi-[^-]+-(.+)-(urltest|fallback|balancer)_nodes$/.exec(id);
  const sid = m ? m[1] : '';
  const sec = sid ? uci.get(ST.config, sid) : null;
  if (sec && sec['.type'] === 'app_rule') {
    const src = String(sec.source || '');
    const nm = src === 'custom' ? (String(sec.custom_service_name || '').trim() || '自定义') : (HP_RULE_SRC[src] || src || sid);
    return { usage: '分流规则「' + nm + '」· ' + (KN[kind] || ''), note: '只有命中这条规则的流量走这里' };
  }
  if (sec && sec['.type'] === 'routing_node')
    return { usage: '路由节点「' + (sec.label || sid) + '」· ' + (KN[kind] || ''), note: '' };
  return { usage: (sid ? '「' + sid + '」· ' : '') + (KN[kind] || ''), note: '' };
}

function enhance(cv, data) {
  if (cv.getAttribute('data-hp-picker')) return false;
  const box = cv.querySelector('.cbi-dynlist') || cv.querySelector('.cbi-dropdown');
  if (!box) return false;
  const inst = dom.findClassInstance(box);
  if (!inst || typeof inst.getValue !== 'function' || typeof inst.setValue !== 'function')
    throw new Error('找不到节点列表控件实例');
  cv.setAttribute('data-hp-picker', '1');
  const name = cv.getAttribute('data-name') || '';
  const kind = kindOf(name, cv);
  const u = usageOf(cv, name, kind);
  const ui = buildUI(data, listAdapter(data, inst, box, kind, { name, usage: u.usage, note: u.note }));
  box.style.setProperty('display', 'none', 'important');
  box.parentNode.insertBefore(ui, box.nextSibling);
  return true;
}

function mainNodeValue() {
  const scopes = [ ST.root, document ];
  for (const scope of scopes) {
    if (!scope || !scope.querySelector) continue;
    const cv = scope.querySelector('.cbi-value[data-name="main_node"]') || scope.querySelector('[id*="cbi-homeproxy-config-main_node"]');
    if (!cv) continue;
    const sel = cv.querySelector('select');
    if (sel) return sel.value;
    const dd = cv.querySelector('.cbi-dropdown');
    if (dd) {
      const inst = dom.findClassInstance(dd);
      if (inst && typeof inst.getValue === 'function') {
        const v = inst.getValue();
        return Array.isArray(v) ? v[0] : v;
      }
    }
    const hid = cv.querySelector('input[type="hidden"]');
    if (hid) return hid.value;
  }
  return null;
}

function syncPool() {
  if (!ST.pool) return;
  const v = mainNodeValue();
  ST.pool.style.display = (v == null || v === 'urltest') ? '' : 'none';
}

function showErr(cv, e) {
  cv.setAttribute('data-hp-picker', 'err');
  console.error('[homeproxy-ui] 节点选择器', e);
  const msg = el('div', 'hp-us-err', '节点选择器出错：' + (e && e.message ? e.message : e) + '（已保留原控件）');
  cv.insertBefore(msg, cv.firstChild);
}

function scan() {
  if (typeof ST.hashFn !== 'function') return;
  try {
    buildPool(ST.root && ST.root.isConnected ? ST.root : document);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器（重建）', e);
  }
  const found = new Set();
  [ ST.root, document ].forEach((scope) => {
    if (scope && scope.querySelectorAll) scope.querySelectorAll('.cbi-value').forEach((cv) => found.add(cv));
  });
  let data = null;
  found.forEach((cv) => {
    if (cv.getAttribute('data-hp-picker')) return;
    const name = cv.getAttribute('data-name') || '';
    if (name === 'main_urltest_nodes') return;
    let ok = LIST_OPT_RE.test(name);
    if (!ok && !name) {
      const t = cv.querySelector('.cbi-value-title');
      ok = !!t && TITLE_RE.test(t.textContent || '');
    }
    if (!ok || !cv.querySelector('.cbi-dynlist, .cbi-dropdown')) return;
    try {
      if (!data) data = loadData();
      enhance(cv, data);
    } catch (e) {
      showErr(cv, e);
    }
  });
  syncPool();
}

function scheduleScan() {
  if (ST.timer) return;
  ST.timer = setTimeout(() => { ST.timer = null; scan(); }, 150);
}

function buildPool(root) {
  /* HP_POOL_REBUILD: 保存/应用后 LuCI 会重画整张表单，原始“URLTest 节点”行会重新出现；
     只要还有未接管的原始行就重建卡片选择器（之前只在首次 attach 时建一次，要刷新页面才恢复）。 */
  const rawRow = (() => {
    const l = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') || root.querySelector('[data-name="main_urltest_nodes"]') || root.querySelector('[id*="main_urltest_nodes"]');
    return l ? (l.closest('.cbi-value') || l.parentElement) : null;
  })();
  if (!rawRow || rawRow.getAttribute('data-hp-picker')) return;
  if (ST.pool && ST.pool.isConnected) ST.pool.remove();
  root.querySelectorAll('.hp-urltest-selector').forEach((n) => n.remove());
  const oldList = root.querySelector('#cbi-homeproxy-config-main_urltest_nodes') ||
    root.querySelector('[data-name="main_urltest_nodes"]') ||
    root.querySelector('[id*="main_urltest_nodes"]');
  if (!oldList) return;
  const oldRow = oldList.closest('.cbi-value') || oldList.parentElement;
  oldRow.setAttribute('data-hp-picker', 'pool');
  const data = loadData();
  let mirror = null;
  const oldBox = oldRow.querySelector('.cbi-dynlist');
  if (oldBox) {
    const oldInst = dom.findClassInstance(oldBox);
    if (oldInst && typeof oldInst.setValue === 'function') mirror = { inst: oldInst, box: oldBox };
  }
  const ad = poolAdapter(data, mirror);
  const ui = buildUI(data, ad);
  if (ad.syncMirror) ad.syncMirror();
  oldRow.style.setProperty('display', 'none', 'important');
  ST.pool = ui;
  if (oldRow.parentNode) oldRow.parentNode.insertBefore(ui, oldRow);
  else root.appendChild(ui);
}

function attach(root, config, map, proxyNodes, hashFn) {
  if (!root || typeof hashFn !== 'function') return;
  ST.config = config || 'homeproxy';
  ST.hashFn = hashFn;
  ST.proxyNodes = proxyNodes || {};
  ST.root = root;
  injectCss();
  hpLoadHealth();
  try {
    buildPool(root);
  } catch (e) {
    console.error('[homeproxy-ui] 自动测速选择器', e);
    try { const r = root.querySelector('[data-name="main_urltest_nodes"]'); if (r) showErr(r, e); } catch (e2) { }
  }
  scan();
  if (!ST.started) {
    ST.started = true;
    if (window.MutationObserver)
      new MutationObserver(scheduleScan).observe(document.body, { childList: true, subtree: true });
    document.addEventListener('widget-change', syncPool, true);
    document.addEventListener('change', syncPool, true);
  }
}

return baseclass.extend({ attach, fixNodeLabels });
__HP_EOF__
}

hp_patches() {
hp_diff /etc/homeproxy/scripts/firewall_post.ut <<'__HP_EOF__'
@@ -53,0 +54,51 @@
+/* HP_CN_IP_MANUAL_V1 HP_CN_IP_MANUAL_V2 HP_CN_IP_MANUAL_V3 HP_CN_MANUAL_WIDTH_V1 HP_CN_SET_SAFE_V2
+ * China lists are validated before they reach nft: one bad row would make the
+ * whole fw4 transaction fail. Each row must be a real address of the wanted
+ * family with a prefix in range; host bits are cleared. Over-broad prefixes are
+ * skipped (manual list: IPv4 </8, IPv6 </16; generated lists: IPv4 </8,
+ * IPv6 </12), so 0.0.0.0/0 or ::/0 can never bypass the proxy for everything.
+ * A missing or empty china_ip6.txt gives an empty set, never a broken reload. */
+function hp_cidr(line, fam, minbits) {
+	line = trim(line);
+	if (!length(line) || substr(line, 0, 1) === '#' || !match(line, /^[0-9A-Fa-f:.]+\/[0-9]+$/))
+		return null;
+	let parts = split(line, '/'), addr = iptoarr(parts[0]), bits = int(parts[1]);
+	if (!addr || length(addr) !== ((fam === 6) ? 16 : 4))
+		return null;
+	if (bits < minbits || bits > ((fam === 6) ? 128 : 32))
+		return null;
+	for (let i = 0; i < length(addr); i++) {
+		let rem = bits - i * 8;
+		addr[i] &= (rem >= 8) ? 255 : ((rem <= 0) ? 0 : ((255 << (8 - rem)) & 255));
+	}
+	return arrtoip(addr) + '/' + bits;
+}
+
+function hp_read(path) {
+	let txt = null;
+	try { txt = readfile(path); } catch (e) {}
+	return txt || '';
+}
+
+function hp_cidr_list(txt, fam, minbits) {
+	let res = [], seen = {};
+	for (let line in split(txt, /[\r\n]+/)) {
+		let cidr = hp_cidr(line, fam, minbits);
+		if (cidr && !seen[cidr]) {
+			seen[cidr] = true;
+			push(res, cidr);
+		}
+	}
+	return res;
+}
+
+const hp_manual_txt = hp_read(resources_dir + '/china_ip_manual.txt');
+const hp_cn_manual = {
+	v4: hp_cidr_list(hp_manual_txt, 4, 8),
+	v6: hp_cidr_list(hp_manual_txt, 6, 16)
+};
+const hp_cn_lists = {
+	v4: hp_cidr_list(hp_read(resources_dir + '/china_ip4.txt'), 4, 8),
+	v6: hp_cidr_list(hp_read(resources_dir + '/china_ip6.txt'), 6, 12)
+};
+
@@ -66,3 +117,3 @@
- * bypass_china_ip: the firewall returns mainland China IPs before the core sees
- * them. When off, all traffic enters the core, which splits China traffic with
- * its rule sets.
+ * HP_CN_NEVER_CORE_V1: in bypass_mainland_china mode the firewall always returns
+ * mainland IPv4/IPv6 before the core. Mainland IPv6 direct traffic must never
+ * enter the core (core direct-out would use the router's own address).
@@ -72,2 +123,3 @@
-const bypass_cn_ip = (routing_mode === 'bypass_mainland_china') &&
-      (uci.get(cfgname, 'config', 'bypass_china_ip') !== '0');
+/* HP_CN_IP_RULE_PRIORITY_V2: China destination return precedes forced-proxy source rules. */
+/* HP_CN_NEVER_CORE_V1: ignore the legacy bypass_china_ip switch in bypass mode. */
+const bypass_cn_ip = (routing_mode === 'bypass_mainland_china');
@@ -117,0 +170,58 @@
+/* HP_WAN_PROXY_NODE_AUTO_V1: literal node server addresses belong to
+ * homeproxy_wan_proxy_addr_v4/v6. A node can sit inside a mainland CIDR (seen
+ * with MASQUE nodes in 103.192.208.0/21); without this, traffic to the node
+ * would hit the mainland return and bypass the proxy. The wan_proxy rule runs
+ * before the mainland return in every chain, so the sets need no subtraction.
+ * Domain nodes are handled by the dnsmasq nftset lists, not here. */
+function hp_ip_family(value) {
+	if (type(value) !== 'string')
+		return 0;
+	value = trim(value);
+	if (length(value) > 1 && substr(value, 0, 1) === '[' && substr(value, length(value) - 1) === ']')
+		value = substr(value, 1, length(value) - 2);
+	let addr = iptoarr(value);
+	if (!addr)
+		return 0;
+	if (length(addr) === 4)
+		return 4;
+	if (length(addr) === 16)
+		return 6;
+	return 0;
+}
+
+const hp_node_addr = { v4: [], v6: [] }, hp_node_addr_seen = {};
+function hp_node_addr_add(value) {
+	let fam = hp_ip_family(value);
+	if (!fam)
+		return;
+	let key = fam + ':' + value;
+	if (hp_node_addr_seen[key])
+		return;
+	hp_node_addr_seen[key] = true;
+	push((fam === 6) ? hp_node_addr.v6 : hp_node_addr.v4, value);
+}
+
+uci.foreach(cfgname, 'node', function (node) {
+	if (isEmpty(node.type))
+		return;
+	hp_node_addr_add(node.address);
+	/* sing-box JSON nodes keep the server inside masque_json */
+	if (length(node.masque_json)) {
+		let obj = null;
+		try { obj = json(node.masque_json); } catch (e) { obj = null; }
+		if (obj && type(obj.server) === 'string')
+			hp_node_addr_add(obj.server);
+	}
+});
+
+function hp_addr_union(manual, auto) {
+	let out = [];
+	for (let list in [ manual, auto ])
+		for (let addr in list || [])
+			push(out, addr);
+	return uniq(out);
+}
+
+const hp_wan_proxy_v4 = hp_addr_union(control_info.wan_proxy_ipv4_ips, hp_node_addr.v4);
+const hp_wan_proxy_v6 = hp_addr_union(control_info.wan_proxy_ipv6_ips, hp_node_addr.v6);
+
@@ -177,0 +288 @@
+	{% if (length(hp_cn_lists.v4) || length(hp_cn_manual.v4)): /* HP_CN_SET_SAFE_V2: an empty "elements = { }" is an nft syntax error */ %}
@@ -179 +290 @@
-		{% for (let cnip4 in split(trim(readfile(resources_dir + '/china_ip4.txt')), /[\r\n]/)): %}
+		{% for (let cnip4 in hp_cn_lists.v4): %}
@@ -181,0 +293,3 @@
+		{% for (let hp_cidr in hp_cn_manual.v4): /* HP_CN_IP_MANUAL_V2 china_ip_manual.txt */ %}
+		{{ hp_cidr }},
+		{% endfor %}
@@ -182,0 +297 @@
+	{% endif %}
@@ -188,0 +304 @@
+	{% if (length(hp_cn_lists.v6) || length(hp_cn_manual.v6)): /* HP_CN_SET_SAFE_V2: an empty "elements = { }" is an nft syntax error */ %}
@@ -190 +306 @@
-		{% for (let cnip6 in split(trim(readfile(resources_dir + '/china_ip6.txt')), /[\r\n]/)): %}
+		{% for (let cnip6 in hp_cn_lists.v6): %}
@@ -192,0 +309,3 @@
+		{% for (let hp_cidr in hp_cn_manual.v6): /* HP_CN_IP_MANUAL_V2 china_ip_manual.txt */ %}
+		{{ hp_cidr }},
+		{% endfor %}
@@ -193,0 +313 @@
+	{% endif %}
@@ -203,2 +323,2 @@
-{% if (control_info.wan_proxy_ipv4_ips): %}
-	elements = { {{ join(', ', control_info.wan_proxy_ipv4_ips) }} }
+{% if (length(hp_wan_proxy_v4)): /* HP_WAN_PROXY_NODE_AUTO_V1 */ %}
+	elements = { {{ join(', ', hp_wan_proxy_v4) }} }
@@ -213,2 +333,2 @@
-{% if (control_info.wan_proxy_ipv6_ips): %}
-	elements = { {{ join(', ', control_info.wan_proxy_ipv6_ips) }} }
+{% if (length(hp_wan_proxy_v6)): /* HP_WAN_PROXY_NODE_AUTO_V1 */ %}
+	elements = { {{ join(', ', hp_wan_proxy_v6) }} }
@@ -250 +370,2 @@
-{% if ((dns_redirect === '1') && (dns_hijacked !== '1')): %}
+{% if (dns_redirect === '1'): %}
+{# HP_IPV6_DNS_V1: IPv6 DNS always hijacked; IPv4 only if fw4 dns_redirect is off #}
@@ -254,2 +375,5 @@
-	meta nfproto { ipv4, ipv6 } meta l4proto { tcp, udp } th dport 53 counter redirect to :{{ dns_port }} comment "!{{ cfgname }}: DNS hijack"
-{% endif /* dns_hijacked */ %}
+	meta nfproto ipv6 meta l4proto { tcp, udp } th dport 53 counter redirect to :{{ dns_port }} comment "!{{ cfgname }}: IPv6 DNS hijack"
+	{% if (dns_hijacked !== '1'): %}
+	meta nfproto ipv4 meta l4proto { tcp, udp } th dport 53 counter redirect to :{{ dns_port }} comment "!{{ cfgname }}: DNS hijack"
+	{% endif /* dns_hijacked ipv4 */ %}
+{% endif /* HP_IPV6_DNS_V1 */ %}
@@ -321,0 +446,2 @@
+	{# HP_NFT_ORDER_V3: the router's own addresses (incl. global IPv6 in relay/PD mode) never enter the core #}
+	fib daddr type local counter return
@@ -326,0 +453,11 @@
+{# HP_CN_IP_RULE_PRIORITY_V2: China destination bypass precedes forced-proxy source rules. #}
+	ip daddr @homeproxy_wan_direct_addr_v4 counter return
+	{% if (ipv6_support === '1'): %}
+	ip6 daddr @homeproxy_wan_direct_addr_v6 counter return
+	{% endif /* ipv6_support */ %}
+	{% if (bypass_cn_ip): %}
+	ip daddr @homeproxy_mainland_addr_v4 counter return
+	{% if (ipv6_support === '1'): %}
+	ip6 daddr @homeproxy_mainland_addr_v6 counter return
+	{% endif /* ipv6_support */ %}
+	{% endif /* bypass_cn_ip */ %}
@@ -337,4 +473,0 @@
-	ip daddr @homeproxy_wan_direct_addr_v4 counter return
-	{% if (ipv6_support === '1'): %}
-	ip6 daddr @homeproxy_wan_direct_addr_v6 counter return
-	{% endif /* ipv6_support */ %}
@@ -342,6 +474,0 @@
-	{% if (bypass_cn_ip): %}
-	ip daddr @homeproxy_mainland_addr_v4 counter return
-	{% if (ipv6_support === '1'): %}
-	ip6 daddr @homeproxy_mainland_addr_v6 counter return
-	{% endif /* ipv6_support */ %}
-	{% endif /* bypass_cn_ip */ %}
@@ -391,0 +519,2 @@
+	{# HP_NFT_ORDER_V3: reply packets of connections the router/LAN accepted (router DNS/WireGuard replies, IPv6 relay inbound) are never diverted #}
+	ct direction reply counter return
@@ -437,0 +567,2 @@
+	{# HP_NFT_ORDER_V3: the router's own addresses (incl. global IPv6 in relay/PD mode) never enter the core #}
+	fib daddr type local counter return
@@ -442,0 +574,11 @@
+{# HP_CN_IP_RULE_PRIORITY_V2: China destination bypass precedes forced-proxy source rules. #}
+	ip daddr @homeproxy_wan_direct_addr_v4 counter return
+	{% if (ipv6_support === '1'): %}
+	ip6 daddr @homeproxy_wan_direct_addr_v6 counter return
+	{% endif /* ipv6_support */ %}
+	{% if (bypass_cn_ip): %}
+	ip daddr @homeproxy_mainland_addr_v4 counter return
+	{% if (ipv6_support === '1'): %}
+	ip6 daddr @homeproxy_mainland_addr_v6 counter return
+	{% endif /* ipv6_support */ %}
+	{% endif /* bypass_cn_ip */ %}
@@ -453,4 +594,0 @@
-	ip daddr @homeproxy_wan_direct_addr_v4 counter return
-	{% if (ipv6_support === '1'): %}
-	ip6 daddr @homeproxy_wan_direct_addr_v6 counter return
-	{% endif /* ipv6_support */ %}
@@ -458,6 +595,0 @@
-	{% if (bypass_cn_ip): %}
-	ip daddr @homeproxy_mainland_addr_v4 counter return
-	{% if (ipv6_support === '1'): %}
-	ip6 daddr @homeproxy_mainland_addr_v6 counter return
-	{% endif /* ipv6_support */ %}
-	{% endif /* bypass_cn_ip */ %}
@@ -488,0 +621,2 @@
+	{# HP_NFT_ORDER_V3: reply packets of connections the router/LAN accepted (router DNS/WireGuard replies, IPv6 relay inbound) are never diverted #}
+	ct direction reply counter return
@@ -502,0 +637,2 @@
+	{# HP_NFT_ORDER_V3: the router's own addresses (incl. global IPv6 in relay/PD mode) never enter the core #}
+	fib daddr type local counter return
@@ -580,0 +717,2 @@
+	{# HP_NFT_ORDER_V3: reply packets of connections the router/LAN accepted (router DNS/WireGuard replies, IPv6 relay inbound) are never diverted #}
+	ct direction reply counter return
@@ -596,0 +735,2 @@
+	{# HP_NFT_ORDER_V3: the router's own addresses (incl. global IPv6 in relay/PD mode) never enter the core #}
+	fib daddr type local counter return
@@ -602,10 +742 @@
-	{% if (!isEmpty(control_info.lan_global_proxy_ipv4_ips)): %}
-	ip saddr {{ array_to_nftarr(control_info.lan_global_proxy_ipv4_ips) }} counter goto homeproxy_mangle_tun_mark
-	{% endif /* lan_global_proxy_ipv4_ips */ %}
-	{% for (let ipv6 in control_info.lan_global_proxy_ipv6_ips): %}
-	ip6 saddr {{ resolve_ipv6(ipv6) }} counter goto homeproxy_mangle_tun_mark
-	{% endfor /* lan_global_proxy_ipv6_ips */ %}
-	{% if (!isEmpty(control_info.lan_global_proxy_mac_addrs)): %}
-	ether saddr {{ array_to_nftarr(control_info.lan_global_proxy_mac_addrs) }} counter goto homeproxy_mangle_tun_mark
-	{% endif /* lan_global_proxy_mac_addrs */ %}
-
+{# HP_CN_IP_RULE_PRIORITY_V2: China destination bypass precedes forced-proxy source rules. #}
@@ -618 +748,0 @@
-
@@ -624,0 +755,11 @@
+	{% if (!isEmpty(control_info.lan_global_proxy_ipv4_ips)): %}
+	ip saddr {{ array_to_nftarr(control_info.lan_global_proxy_ipv4_ips) }} counter goto homeproxy_mangle_tun_mark
+	{% endif /* lan_global_proxy_ipv4_ips */ %}
+	{% for (let ipv6 in control_info.lan_global_proxy_ipv6_ips): %}
+	ip6 saddr {{ resolve_ipv6(ipv6) }} counter goto homeproxy_mangle_tun_mark
+	{% endfor /* lan_global_proxy_ipv6_ips */ %}
+	{% if (!isEmpty(control_info.lan_global_proxy_mac_addrs)): %}
+	ether saddr {{ array_to_nftarr(control_info.lan_global_proxy_mac_addrs) }} counter goto homeproxy_mangle_tun_mark
+	{% endif /* lan_global_proxy_mac_addrs */ %}
+
+
__HP_EOF__
hp_diff /etc/homeproxy/scripts/generate_client.uc <<'__HP_EOF__'
__HP_EOF__
hp_diff /etc/homeproxy/scripts/homeproxy.uc <<'__HP_EOF__'
@@ -76 +76 @@
-	const output = executeCommand(`/usr/bin/wget -qO- --user-agent ${shellQuote(ua)} --timeout=10 ${shellQuote(url)}`) || {};
+	const output = executeCommand(`/usr/bin/wget -qO- --user-agent ${shellQuote(ua)} --timeout=10 --tries=1 ${shellQuote(url)}`) || {};
@@ -78,0 +79,42 @@
+/* Return wget body and exit status separately; keep the original wGET API intact. */
+export function wGETResult(url, ua, timeout) {
+	if (!url || type(url) !== 'string')
+		return { content: null, error: 'invalid URL' };
+	if (!ua)
+		ua = 'Wget/1.21 (HomeProxy, like v2rayN)';
+	if (!timeout || int(timeout) < 1)
+		timeout = 10;
+	const output = executeCommand(`/usr/bin/wget -qO- --user-agent ${shellQuote(ua)} --timeout=${int(timeout)} --tries=1 ${shellQuote(url)}`);
+	if (!output)
+		return { content: null, error: 'wget execution failed' };
+	if (output.exitcode !== 0)
+		return { content: null, error: trim(output.stderr || '') || sprintf('wget exit status %d', output.exitcode) };
+	if (output.binary)
+		return { content: null, error: 'subscription response is binary' };
+	const content = trim(output.stdout || '');
+	if (!length(content))
+		return { content: null, error: 'empty subscription response' };
+	return { content, error: null };
+};
+/* HP_ECH_V1 PEM validation: ECH config list has its own markers, isValidPEM would reject it */
+function hp_validate_pem(content, beg, end) {
+	if (isEmpty(content))
+		return false;
+	const lines = split(trim(content), /\r?\n/);
+	let start = false, i;
+	for (i = 0; i < length(lines); i++) {
+		if (match(lines[i], beg))
+			start = true;
+		else if (start && !b64dec(lines[i]) && length(lines[i]) !== 64)
+			break;
+	}
+	if (!start || i < length(lines) - 1 || !match(lines[i], end))
+		return false;
+	return true;
+};
+export function isValidECHConfig(content) {
+	return hp_validate_pem(content,
+		/^-----BEGIN ECH CONFIGS-----$/,
+		/^-----END ECH CONFIGS-----$/);
+};
+/* HP_ECH_V1 end */
@@ -190 +232 @@
-		if (isEmpty(node) || node in ['main-out', 'urltest', 'fallback', 'balancer', 'direct-out', 'reject-out', 'tailscale'])
+		if (isEmpty(node) || node in ['main-out', 'urltest', 'fallback', 'balancer', 'direct-out', 'reject-out', 'tailscale', 'hp-ovpn-auto', 'hp-ovpn-auto-1', 'hp-ovpn-auto-2', 'hp-ovpn-auto-3', 'hp-score-out'])
__HP_EOF__
hp_diff /etc/homeproxy/scripts/update_crond.sh <<'__HP_EOF__'
@@ -12 +11,0 @@
-"$SCRIPTS_DIR"/update_subscriptions.sh
__HP_EOF__
hp_diff /etc/homeproxy/scripts/update_resources.sh <<'__HP_EOF__'
__HP_EOF__
hp_diff /etc/homeproxy/scripts/update_subscriptions.uc <<'__HP_EOF__'
__HP_EOF__
hp_diff /etc/init.d/homeproxy <<'__HP_EOF__'
__HP_EOF__
hp_diff /usr/share/rpcd/acl.d/luci-app-homeproxy.json <<'__HP_EOF__'
@@ -6 +6 @@
-				"/etc/homeproxy/scripts/update_subscriptions.sh": [ "exec" ],
+"/etc/homeproxy/scripts/update_subscriptions.uc": [ "exec" ], "/etc/homeproxy/scripts/start_subscription_update.sh": [ "exec" ], "/etc/homeproxy/scripts/subscription_update_status.sh": [ "exec" ], "/etc/homeproxy/scripts/update_subscription_schedule.sh": [ "exec" ], "/etc/homeproxy/scripts/update_subscriptions.sh": [ "exec" ],
@@ -19 +19 @@
-				"/tmp/homeproxy_certificate.tmp": [ "write" ]
+				"/tmp/homeproxy_cert_server_publickey.tmp": [ "write" ], "/tmp/homeproxy_cert_server_privatekey.tmp": [ "write" ], "/tmp/homeproxy_cert_client_ca.tmp": [ "write" ], "/tmp/homeproxy_cert_client_ech_conf.tmp": [ "write" ]
__HP_EOF__
hp_diff /usr/share/rpcd/ucode/luci.homeproxy <<'__HP_EOF__'
__HP_EOF__
hp_diff /www/luci-static/resources/homeproxy.js <<'__HP_EOF__'
@@ -7 +7 @@
-else if(node!=='main-out'&&node!=='direct-out'&&node!=='reject-out'&&node!=='tailscale'&&!available[node]){uci.set(uciconfig,cfg['.name'],'node','main-out');changed=true;}});return changed;},shadowsocks_encrypt_length:{'aes-128-gcm':0,'aes-192-gcm':0,'aes-256-gcm':0,'chacha20-ietf-poly1305':0,'xchacha20-ietf-poly1305':0,'2022-blake3-aes-128-gcm':16,'2022-blake3-aes-256-gcm':32,'2022-blake3-chacha20-poly1305':32},shadowsocks_encrypt_methods:['none','aes-128-gcm','aes-192-gcm','aes-256-gcm','chacha20-ietf-poly1305','xchacha20-ietf-poly1305','2022-blake3-aes-128-gcm','2022-blake3-aes-256-gcm','2022-blake3-chacha20-poly1305'],tls_cipher_suites:['TLS_RSA_WITH_AES_128_CBC_SHA','TLS_RSA_WITH_AES_256_CBC_SHA','TLS_RSA_WITH_AES_128_GCM_SHA256','TLS_RSA_WITH_AES_256_GCM_SHA384','TLS_AES_128_GCM_SHA256','TLS_AES_256_GCM_SHA384','TLS_CHACHA20_POLY1305_SHA256','TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA','TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA','TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA','TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA','TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256','TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384','TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256','TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384','TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256','TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256'],tls_versions:['1.0','1.1','1.2','1.3'],CBIStaticList:form.DynamicList.extend({__name__:'CBI.StaticList',renderWidget:function(){let dl=form.DynamicList.prototype.renderWidget.apply(this,arguments);dl.querySelector('.add-item ul > li[data-value="-"]')?.remove();return dl;}}),calcStringMD5(e){let h=(a,b)=>{let c,d,e,f,g;c=a&2147483648;d=b&2147483648;e=a&1073741824;f=b&1073741824;g=(a&1073741823)+(b&1073741823);return e&f?g^2147483648^c^d:e|f?g&1073741824?g^3221225472^c^d:g^1073741824^c^d:g^c^d;},k=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b&c|~b&d,e),g)))<<f|a>>>32-f,b),l=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b&d|c&~d,e),g)))<<f|a>>>32-f,b),m=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b^c^d,e),g)))<<f|a>>>32-f,b),n=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(c^(b|~d),e),g)))<<f|a>>>32-f,b),p=a=>{let b='',d='';for(let c=0;c<=3;c++)d=a>>>8*c&255,d='0'+d.toString(16),b+=d.substr(d.length-2,2);return b;};let f=[],q,r,s,t,a,b,c,d;e=(()=>{e=e.replace(/\r\n/g,'\n');let b='';for(let d=0;d<e.length;d++){let c=e.charCodeAt(d);b+=c<128?String.fromCharCode(c):c<2048?String.fromCharCode(c>>6|192)+String.fromCharCode(c&63|128):String.fromCharCode(c>>12|224)+String.fromCharCode(c>>6&63|128)+String.fromCharCode(c&63|128);}
+else if(node!=='main-out'&&node!=='direct-out'&&node!=='reject-out'&&node!=='tailscale'&&node!=='hp-ovpn-auto'&&!/^hp-ovpn-auto-[0-9]$/.test(node)&&!available[node]){uci.set(uciconfig,cfg['.name'],'node','main-out');changed=true;}});return changed;},shadowsocks_encrypt_length:{'aes-128-gcm':0,'aes-192-gcm':0,'aes-256-gcm':0,'chacha20-ietf-poly1305':0,'xchacha20-ietf-poly1305':0,'2022-blake3-aes-128-gcm':16,'2022-blake3-aes-256-gcm':32,'2022-blake3-chacha20-poly1305':32},shadowsocks_encrypt_methods:['none','aes-128-gcm','aes-192-gcm','aes-256-gcm','chacha20-ietf-poly1305','xchacha20-ietf-poly1305','2022-blake3-aes-128-gcm','2022-blake3-aes-256-gcm','2022-blake3-chacha20-poly1305'],tls_cipher_suites:['TLS_RSA_WITH_AES_128_CBC_SHA','TLS_RSA_WITH_AES_256_CBC_SHA','TLS_RSA_WITH_AES_128_GCM_SHA256','TLS_RSA_WITH_AES_256_GCM_SHA384','TLS_AES_128_GCM_SHA256','TLS_AES_256_GCM_SHA384','TLS_CHACHA20_POLY1305_SHA256','TLS_ECDHE_ECDSA_WITH_AES_128_CBC_SHA','TLS_ECDHE_ECDSA_WITH_AES_256_CBC_SHA','TLS_ECDHE_RSA_WITH_AES_128_CBC_SHA','TLS_ECDHE_RSA_WITH_AES_256_CBC_SHA','TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256','TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384','TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256','TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384','TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256','TLS_ECDHE_RSA_WITH_CHACHA20_POLY1305_SHA256'],tls_versions:['1.0','1.1','1.2','1.3'],CBIStaticList:form.DynamicList.extend({__name__:'CBI.StaticList',renderWidget:function(){let dl=form.DynamicList.prototype.renderWidget.apply(this,arguments);dl.querySelector('.add-item ul > li[data-value="-"]')?.remove();return dl;}}),calcStringMD5(e){let h=(a,b)=>{let c,d,e,f,g;c=a&2147483648;d=b&2147483648;e=a&1073741824;f=b&1073741824;g=(a&1073741823)+(b&1073741823);return e&f?g^2147483648^c^d:e|f?g&1073741824?g^3221225472^c^d:g^1073741824^c^d:g^c^d;},k=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b&c|~b&d,e),g)))<<f|a>>>32-f,b),l=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b&d|c&~d,e),g)))<<f|a>>>32-f,b),m=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(b^c^d,e),g)))<<f|a>>>32-f,b),n=(a,b,c,d,e,f,g)=>h((a=h(a,h(h(c^(b|~d),e),g)))<<f|a>>>32-f,b),p=a=>{let b='',d='';for(let c=0;c<=3;c++)d=a>>>8*c&255,d='0'+d.toString(16),b+=d.substr(d.length-2,2);return b;};let f=[],q,r,s,t,a,b,c,d;e=(()=>{e=e.replace(/\r\n/g,'\n');let b='';for(let d=0;d<e.length;d++){let c=e.charCodeAt(d);b+=c<128?String.fromCharCode(c):c<2048?String.fromCharCode(c>>6|192)+String.fromCharCode(c&63|128):String.fromCharCode(c>>12|224)+String.fromCharCode(c>>6&63|128)+String.fromCharCode(c&63|128);}
@@ -12 +12 @@
-byteArr=crypto.getRandomValues(new Uint8Array(length));switch(type){case'base64':return btoa(String.fromCharCode.apply(null,byteArr));case'hex':return Array.from(byteArr,(byte)=>(byte&255).toString(16).padStart(2,'0')).join('');case'uuid':return([1e7]+-1e3+-4e3+-8e3+-1e11).replace(/[018]/g,(c)=>(c^crypto.getRandomValues(new Uint8Array(1))[0]&15>>c/4).toString(16));default:return null;};},loadDefaultLabel(uciconfig,ucisection){let label=uci.get(uciconfig,ucisection,'label');if(label){return label;}else{uci.set(uciconfig,ucisection,'label',ucisection);return ucisection;}},loadModalTitle(title,addtitle,uciconfig,ucisection){let label=uci.get(uciconfig,ucisection,'label');return label?title+' 禄 '+label:addtitle;},renderSectionAdd(section,extra_class){let el=form.GridSection.prototype.renderSectionAdd.apply(section,[extra_class]),nameEl=el.querySelector('.cbi-section-create-name');ui.addValidator(nameEl,'uciname',true,(v)=>{let button=el.querySelector('.cbi-section-create > .cbi-button-add');let uciconfig=section.uciconfig||section.map.config;if(!v){button.disabled=true;return true;}else if(uci.get(uciconfig,v)){button.disabled=true;return _('Expecting: %s').format(_('unique UCI identifier'));}else{button.disabled=null;return true;}},'blur','keyup');return el;},uploadCertificate(_option,type,filename,ev){const callWriteCertificate=rpc.declare({object:'luci.homeproxy',method:'certificate_write',params:['filename'],expect:{'':{}}});return ui.uploadFile('/tmp/homeproxy_certificate.tmp',ev.target).then(L.bind((_btn,res)=>{return L.resolveDefault(callWriteCertificate(filename),{}).then((ret)=>{if(ret.result===true)
+byteArr=crypto.getRandomValues(new Uint8Array(length));switch(type){case'base64':return btoa(String.fromCharCode.apply(null,byteArr));case'hex':return Array.from(byteArr,(byte)=>(byte&255).toString(16).padStart(2,'0')).join('');case'uuid':return([1e7]+-1e3+-4e3+-8e3+-1e11).replace(/[018]/g,(c)=>(c^crypto.getRandomValues(new Uint8Array(1))[0]&15>>c/4).toString(16));default:return null;};},loadDefaultLabel(uciconfig,ucisection){let label=uci.get(uciconfig,ucisection,'label');if(label){return label;}else{uci.set(uciconfig,ucisection,'label',ucisection);return ucisection;}},loadModalTitle(title,addtitle,uciconfig,ucisection){let label=uci.get(uciconfig,ucisection,'label');return label?title+' 禄 '+label:addtitle;},renderSectionAdd(section,extra_class){let el=form.GridSection.prototype.renderSectionAdd.apply(section,[extra_class]),nameEl=el.querySelector('.cbi-section-create-name');ui.addValidator(nameEl,'uciname',true,(v)=>{let button=el.querySelector('.cbi-section-create > .cbi-button-add');let uciconfig=section.uciconfig||section.map.config;if(!v){button.disabled=true;return true;}else if(uci.get(uciconfig,v)){button.disabled=true;return _('Expecting: %s').format(_('unique UCI identifier'));}else{button.disabled=null;return true;}},'blur','keyup');return el;},uploadCertificate(_option,type,filename,ev){const callWriteCertificate=rpc.declare({object:'luci.homeproxy',method:'certificate_write',params:['filename'],expect:{'':{}}});return ui.uploadFile('/tmp/homeproxy_cert_' + filename + '.tmp',ev.target).then(L.bind((_btn,res)=>{return L.resolveDefault(callWriteCertificate(filename),{}).then((ret)=>{if(ret.result===true)
__HP_EOF__
hp_diff /www/luci-static/resources/view/homeproxy/client.js <<'__HP_EOF__'
__HP_EOF__
hp_diff /www/luci-static/resources/view/homeproxy/node.js <<'__HP_EOF__'
__HP_EOF__
hp_diff /www/luci-static/resources/view/homeproxy/server.js <<'__HP_EOF__'
@@ -1 +1 @@
-'use strict';'require form';'require poll';'require rpc';'require uci';'require ui';'require view';'require homeproxy as hp';'require tools.widgets as widgets';const callServiceList=rpc.declare({object:'service',method:'list',params:['name'],expect:{'':{}}});const CBIGenValue=form.Value.extend({__name__:'CBI.GenValue',renderWidget(){let node=form.Value.prototype.renderWidget.apply(this,arguments);if(!this.password)
+'use strict';'require form';'require poll';'require rpc';'require uci';'require ui';'require view';'require homeproxy-theme';'require homeproxy-fastdeps';'require homeproxy as hp';'require tools.widgets as widgets';const callServiceList=rpc.declare({object:'service',method:'list',params:['name'],expect:{'':{}}});const CBIGenValue=form.Value.extend({__name__:'CBI.GenValue',renderWidget(){let node=form.Value.prototype.renderWidget.apply(this,arguments);if(!this.password)
__HP_EOF__
hp_diff /www/luci-static/resources/view/homeproxy/status.js <<'__HP_EOF__'
__HP_EOF__
}
# <<< HP-LAYER-GENERATED <<<

case "${1:-install}" in
  install|ui-fix|repair) install ;;
  boot) boot ;;
  verify) hp_verify || { say "不一致：$HP_BAD"; exit 1; } ;;
  status|check) status ;;
  cn-status) hp_cn_report ;;
  device-check) device_check ;;
  why) shift; hp_why "$@" ;;
  seed-rules) hp_seed_files; hp_seed_exported_apps; hp_ensure_muse_rule; rm -rf "$WORK" ;;
  seed-lists) hp_seed_files; rm -rf "$WORK" ;;
  ensure-muse) shift; hp_ensure_muse_rule "${1:-full}" ;;
  ensure-muse-pool) hp_ensure_muse_rule --pool-only ;;
  regrant) hp_session_regrant ;;
  off|uninstall) off ;;
  *) echo '用法：homeproxy-ui-layer.sh [install|status|cn-status|device-check|why|verify|boot|seed-rules|seed-lists|ensure-muse|ensure-muse-pool|regrant|off]'; exit 2 ;;
esac
