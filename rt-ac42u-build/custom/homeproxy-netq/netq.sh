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
    echo '已启动全量实时真连接测速：国内 4 站强制直连 + 海外 6 站按各自专用分组经核心 Clash API 并发实测 + 两路出口 IP。'
    ;;
  *) echo '用法：hp-netq.sh [status|start]' >&2; exit 2 ;;
esac
