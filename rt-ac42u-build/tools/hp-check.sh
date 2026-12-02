#!/bin/sh
# HomeProxy 界面层检查脚本（RT-AC42U / Kwrt）
# 用法：  sh /tmp/hp-check.sh          只检查，不改任何东西
#         sh /tmp/hp-check.sh fix      检查 + 修复：若 /tmp/homeproxy-ui-layer.sh 是新版就安装它，并刷新浏览器缓存键
LAYER=/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh
TMPL=/tmp/homeproxy-ui-layer.sh
CL=/www/luci-static/custom-layer
RES=/www/luci-static/resources
V=$RES/view/homeproxy
S=/etc/homeproxy/scripts
OK=0; BAD=0
R=/var/run/homeproxy

sha() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }
has() { grep -Fq -- "$2" "$1" 2>/dev/null; }
chk() { # 文件 标记 说明
  if has "$1" "$2"; then echo "  [✓] $3"; OK=$((OK+1)); else echo "  [✗] $3    （$1 里没有 $2）"; BAD=$((BAD+1)); fi
}
mtime() { date -r "$1" +%s 2>/dev/null || echo 0; }
hms() { date -d "@$1" '+%m-%d %H:%M:%S' 2>/dev/null || echo "$1"; }

echo "================ HomeProxy 界面层检查 $(date '+%F %T') ================"
. /etc/openwrt_release 2>/dev/null
echo "固件：${DISTRIB_DESCRIPTION:-未知}    开机：$(uptime | sed 's/.*up \([^,]*\),.*/\1/')"
DB=/lib/apk/db/installed; [ -f "$DB" ] || DB=/usr/lib/opkg/status
echo "软件包数据库最后变动（刷机 / 装包 / 本脚本 fix）：$(hms "$(mtime "$DB")")"

echo
echo "【1】界面层安装文件"
if [ -f "$LAYER" ]; then
  echo "  已安装副本：$LAYER"
else
  echo "  [✗] 找不到 $LAYER（固件里没有界面层？）"; BAD=$((BAD+1))
fi
if [ -f "$TMPL" ] && [ -f "$LAYER" ]; then
  if cmp -s "$TMPL" "$LAYER"; then echo "  /tmp 里的 homeproxy-ui-layer.sh 与已安装的相同（无需重装）"
  else echo "  /tmp 里的 homeproxy-ui-layer.sh 和已安装的不同 → fix 时会安装它"; NEWTMPL=1; fi
fi
echo "  上次开机界面层日志：$(head -c 200 /tmp/homeproxy-ui-layer.boot.log 2>/dev/null | tr '\n' ' ')"

echo
echo "【2】各项修复是否真的装进了路由器"
chk "$S/update_subscriptions.uc"          HP_DEFER_RESTART   '订阅：每个订阅不再各重启一次（更新器）'
chk "$S/subscription_update_worker.sh"     HP_DEFER_RESTART   '订阅：队列跑完统一重启一次（后台 Worker）'
[ -x "$S/hp_deferred_restart.sh" ] && { echo "  [✓] 订阅：统一重启脚本 hp_deferred_restart.sh"; OK=$((OK+1)); } || { echo "  [✗] 订阅：缺少 $S/hp_deferred_restart.sh"; BAD=$((BAD+1)); }
chk "$CL/homeproxy-node-extras.js"         hpFollowRestart    '订阅：提示框显示 ✅成功 / ❌失败 和统一重启进度'
chk "$V/node.js"                           '移除全部订阅的节点' '订阅：“移除 N 个节点”按钮已改名'
chk "$CL/homeproxy-urltest-selector.js"    HP_POOL_REBUILD    '保存后「URLTest 节点」不再变回原始列表'
chk "$CL/homeproxy-fastdeps.js"            HP_DYNLIST_WRAP    '超长订阅地址：单行省略，点击展开'
chk "$CL/homeproxy-fastdeps.js"            'display: flow-root' '超长订阅地址：不再撑出屏幕（根因修复）'
chk "$CL/homeproxy-fastdeps.js"            HP_RAINBOW         '面板：彩色线框（多色）'
chk "$CL/homeproxy-fastdeps.js"            HP_NEON3D          '面板：标题胶囊 / 输入框彩线 / 极光青可读'
chk "$CL/homeproxy-fastdeps.js"            hp-oneline-css     '面板：统一单线贴边、去掉多余外框、文字不重影'
chk "$S/generate_client.uc"                'HP_EP_PICK2 end'  '防断网：每组最多 3 个隧道节点，去重、排除出口在中国 / 名字带 CN 的，按测速挑最快'
chk "$S/hp_tunnel_scan.sh"                 HP_TUN_SCAN        '每天凌晨 4 点全部隧道节点分批实测（不停 HomeProxy），组合变了才重启'
chk /etc/crontabs/root                     '#hp-tunscan'      '每日测速计划任务（凌晨 4 点）'
chk "$S/hp_tunnel_health.uc"               HP_EP_PICK         '隧道节点测速记录 + 全部不通时自动换一批'
chk /etc/init.d/homeproxy                  HP_START_TIME      '启动提速（配置没变不重复检查）+ 日志记录启动耗时'
chk /etc/init.d/homeproxy                  HP_LEAN            '极速启动：配置没变直接复用上次生成的核心配置，清理只在配置变了才跑'
chk /etc/init.d/homeproxy                  HP_FAST_START      '极速启动：不整份读节点、启动前不跑配置检查、核心就绪才接管防火墙/DNS、配置没变的 reload 不重启'
chk /etc/init.d/homeproxy                  HP_HOT_RELOAD      '只改节点时核心 SIGHUP 原地热重载、后台预读核心程序、核心日志本地时间'
chk /etc/init.d/homeproxy                  HP_HOT_MEM         '可用内存不够时不冒险热重载（改完整重启），避免核心被挤掉'
chk /etc/init.d/homeproxy                  HP_NO_CORE         '没装 hiddify-core 时日志说明怎么装（固件不内置核心）'
chk /usr/share/rpcd/ucode/luci.homeproxy   HP_DELAY_PROBE     '当前节点：测速记录为空时立刻测一次延迟，没测到不缓存'
chk $CL/homeproxy-fastdeps.js              HP_NODE_PILL       '当前节点 / 延迟：空心渐变描边胶囊（#be93c5→#7bc6cc），节点字色跟延迟，延迟数字渐变加粗发光'
chk /etc/init.d/homeproxy                  HP_NIL_LOG         '主节点为「禁用」时日志说明原因（不再“一直停住”没提示）'
chk /etc/init.d/homeproxy                  HP_FAILOPEN        '直连保护：核心卡死 / 崩溃 / 启动慢时国内不断网'
chk "$S/hp_guard.sh"                       HP_FAILOPEN        '直连保护脚本 hp_guard.sh'
chk "$CL/homeproxy-fastdeps.js"            HP_BG_APPLY        '保存并应用：后台应用，可切走'
chk "$V/client.js"                         "'require homeproxy-fastdeps'" '客户端页加载了界面层模块'
chk "$V/node.js"                           "'require homeproxy-fastdeps'" '节点页加载了界面层模块'
chk "$S/generate_client.uc"                'HP MASQUE helper start' 'MASQUE 支持'
for f in homeproxy-fastdeps.js homeproxy-node-extras.js homeproxy-urltest-selector.js homeproxy-theme.js; do
  if [ -e "$RES/$f" ] && [ "$(readlink -f "$RES/$f")" = "$(readlink -f "$CL/$f")" ]; then :; else
    echo "  [✗] $RES/$f 没有指向 $CL/$f（浏览器加载的不是新文件）"; BAD=$((BAD+1)); fi
done

echo
echo "【3】浏览器缓存（最常见的“装了但看起来没变”）"
KEY=$(mtime "$DB"); JS=$(mtime "$CL/homeproxy-fastdeps.js")
echo "  LuCI 缓存键时间（软件包数据库）：$(hms "$KEY")"
echo "  界面 JS 文件更新时间：            $(hms "$JS")"
if [ "$JS" -gt "$KEY" ]; then
  echo "  [!] 界面 JS 比缓存键新 → 浏览器很可能还在用旧 JS！运行：sh $0 fix   （或：touch $DB）"
  CACHE_STALE=1
else
  echo "  [✓] 缓存键已更新，重新打开 LuCI 页面就会下载新 JS"
fi

echo
echo "【4】HomeProxy 运行状态"
if ubus call service list '{"name":"homeproxy"}' 2>/dev/null | grep -q '"running": true'; then echo "  HomeProxy：运行中"; else echo "  HomeProxy：未运行"; fi
if [ ! -x /usr/bin/hiddify-core ]; then
  echo "  [!] 没装 hiddify-core 核心程序（固件不内置）：把 hiddify-core_*_slim.ipk 传到 /tmp，运行"
  echo "      opkg install /tmp/hiddify-core_*_slim.ipk && /etc/init.d/homeproxy restart"
elif [ -e /rom/usr/bin/hiddify-core ] && [ ! -e /overlay/upper/usr/bin/hiddify-core ]; then
  echo "  [!] hiddify-core 在只读区（xz 压缩），每次启动要读一两分钟；装一次 ipk 放到可写区可快到几秒"
else
  echo "  hiddify-core：$(/usr/bin/hiddify-core version 2>/dev/null | sed -n 's/^Tags:.*with_tailscale.*/全功能版/p;s/^Tags:.*/精简版/p' | head -n 1)（可写区，启动快）"
fi
MAINPID=$(ubus call service list '{"name":"homeproxy"}' 2>/dev/null | jsonfilter -q -e '@.homeproxy.instances["hiddify-core-c"].pid')
SCANPID=$(cat /var/run/hp-tunnel-scan.lock/pid 2>/dev/null); { [ -n "$SCANPID" ] && kill -0 "$SCANPID" 2>/dev/null; } || SCANPID=
ORPH=
if pidof hiddify-core >/dev/null 2>&1; then
  echo "  hiddify-core 进程："
  for p in $(pidof hiddify-core); do
    rss=$(awk '/^VmRSS:/{print int($2/1024)}' /proc/$p/status 2>/dev/null)
    if grep -q '/tmp/hp-scan/' /proc/$p/cmdline 2>/dev/null; then
      if [ -n "$SCANPID" ]; then echo "    $p 隧道测速临时核心（测速进行中）${rss}MB"; else echo "    $p [!] 测速留下的孤儿临时核心，占 ${rss}MB 内存（会拖慢核心启动；fix 会清掉）"; ORPH="$ORPH $p"; fi
    elif [ "$p" = "$MAINPID" ] || grep -q 'hiddify-core-c.json' /proc/$p/cmdline 2>/dev/null; then echo "    $p 主核心 ${rss}MB"
    else echo "    $p 其他：$(tr '\0' ' ' < /proc/$p/cmdline 2>/dev/null | cut -c1-100) ${rss}MB"; fi
  done
else echo "  hiddify-core 进程：无"; fi
echo "  可用内存：$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo) MB，交换已用：$(awk '/^SwapTotal:/{t=$2}/^SwapFree:/{f=$2}END{print int((t-f)/1024)}' /proc/meminfo) MB"
R=/var/run/homeproxy
[ -f $R/subscription-update.worker.pid ] && echo "  订阅后台 Worker：运行中（PID $(cat $R/subscription-update.worker.pid)）" || echo "  订阅后台 Worker：空闲"
[ -s $R/subscription-update.queue ] && echo "  订阅队列：$(wc -l < $R/subscription-update.queue) 个等待中"
[ -f $R/subscription-update.restart-pending ] && echo "  待统一重启：是（队列跑完后重启一次）"
[ -f $R/subscription-update-restart.status ] && echo "  上次统一重启：$(tr '\n' ' ' < $R/subscription-update-restart.status)"
echo "  最近订阅日志："
grep -E 'SUBSCRIBE\].*(Restart|restart|nodes added|Failed|FATAL|deferred|do not affect)' $R/homeproxy.log 2>/dev/null | tail -n 6 | sed 's/^/    /'

if [ "${1:-}" = fix ]; then
  echo
  echo "【修复】"
  for p in $ORPH; do kill "$p" 2>/dev/null && echo "  已清掉测速孤儿核心 PID $p"; done
  [ -n "$ORPH" ] && [ -z "$SCANPID" ] && rm -rf /var/run/hp-tunnel-scan.lock /tmp/hp-scan
  if [ "$BAD" -gt 0 ] || [ -n "${NEWTMPL:-}" ]; then
    if [ -f "$TMPL" ]; then
      echo "  安装 $TMPL → $LAYER ..."
      cp "$TMPL" "$LAYER" && chmod 755 "$LAYER"
      if "$LAYER" install > /tmp/hp-check.install.log 2>&1; then
        tail -n 4 /tmp/hp-check.install.log | sed 's/^/    /'
      else
        echo "  [✗] 安装中途失败（完整输出 /tmp/hp-check.install.log）："
        tail -n 8 /tmp/hp-check.install.log | sed 's/^/    /'
      fi
      # 只在“生成出来的核心配置真的变了”时才重启，并且放到后台：不阻塞、不断网等待
      if ubus call service list '{"name":"homeproxy"}' 2>/dev/null | grep -q '"running": true' && [ -s "$R/hiddify-core-c.json" ]; then
        (
          cp -p "$R/hiddify-core-c.json" "$R/hiddify-core-c.json.hp-prev"
          if ucode -S /etc/homeproxy/scripts/generate_client.uc >/dev/null 2>&1 && cmp -s "$R/hiddify-core-c.json" "$R/hiddify-core-c.json.hp-prev"; then
            rm -f "$R/hiddify-core-c.json.hp-prev"
            echo "$(date '+%F %T') [DAEMON] 界面层更新后配置没变，HomeProxy 未重启" >> "$R/homeproxy.log"
          else
            rm -f "$R/hiddify-core-c.json.hp-prev"
            echo "$(date '+%F %T') [DAEMON] 界面层更新后配置有变，后台重启 HomeProxy" >> "$R/homeproxy.log"
            /etc/init.d/homeproxy restart >/dev/null 2>&1
          fi
        ) >/dev/null 2>&1 &
        echo "  已在后台检查配置：配置没变就不重启；变了才后台重启（国内照常，不用等）。"
      fi
    else
      echo "  [✗] 有修复没装上，但 $TMPL 不存在；请先把 homeproxy-ui-layer.sh 传到 /tmp/ 再运行：sh $0 fix"
    fi
  fi
  touch -c "$DB" 2>/dev/null && echo "  已刷新浏览器缓存键（$DB）"
  rm -f /tmp/luci-indexcache /tmp/luci-indexcache.* 2>/dev/null; rm -rf /tmp/luci-modulecache 2>/dev/null
  echo "  完成。浏览器关掉 LuCI 标签页重新打开即可（手机也行，不必 Ctrl+F5）。"
  echo
  echo "———————— 修复后重新检查 ————————"
  exec sh "$0"
fi

echo
echo "================ 结论 ================"
if [ "$BAD" -gt 0 ]; then
  echo "✗ 有 $BAD 项修复没有装进路由器 → 不是“没修好”，是“没装上”。"
  echo "  做法：把最新 homeproxy-ui-layer.sh 传到 /tmp/，然后运行：sh $0 fix（只需一次）"
  echo "  或者刷 Actions 最新固件（刷完再运行本脚本确认）。"
elif [ -n "${CACHE_STALE:-}" ]; then
  echo "! 修复都装上了，但浏览器还在用旧缓存 → 运行：sh $0 fix ，然后重新打开 LuCI 页面。"
else
  echo "✓ $OK 项全部已安装，缓存键也已更新。"
  echo "  浏览器里确认：打开 HomeProxy 客户端设置页，按 F12 → Console 输入下面这行回车："
  echo "    (document.getElementById('hp-neon3d-css')||{}).textContent.includes('HP_NODE_PILL')"
  echo "  显示 true = 页面已加载最新界面；false = 浏览器仍是旧页面（关掉标签页重开）。"
fi
