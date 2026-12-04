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
    if [ "$((now-last))" -lt 180 ]; then echo '180 秒限频，保留已有检测结果'; exit 0; fi
    if ! mkdir "$D/lock" 2>/dev/null; then
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      case "$pid" in ''|*[!0-9]*) echo '检测启动中；若长期不恢复请清理 /tmp/homeproxy-netq/lock'; exit 0 ;; esac
      if kill -0 "$pid" 2>/dev/null; then echo '本批正在检测'; exit 0; fi
      # Serialize stale-lock recovery and recheck liveness before replacing it.
      mkdir "$D/reaping" 2>/dev/null || { echo '检测锁正在恢复'; exit 0; }
      pid=$(cat "$D/lock/pid" 2>/dev/null || echo '')
      case "$pid" in ''|*[!0-9]*) rmdir "$D/reaping"; echo '检测启动中'; exit 0 ;; esac
      if kill -0 "$pid" 2>/dev/null; then rmdir "$D/reaping"; echo '本批正在检测'; exit 0; fi
      if mv "$D/lock" "$D/stale.$$" 2>/dev/null; then rm -f "$D/stale.$$/pid"; rmdir "$D/stale.$$" 2>/dev/null || :; fi
      mkdir "$D/lock" 2>/dev/null || { rmdir "$D/reaping"; echo '本批正在检测'; exit 0; }
      rmdir "$D/reaping"
    fi
    # Recheck after owning the lock: two simultaneous requests must not probe twice.
    last=$(cat "$D/last-start" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ "$((now-last))" -lt 180 ]; then rmdir "$D/lock"; echo '180 秒限频'; exit 0; fi
    date +%s > "$D/last-start"
    /etc/homeproxy/scripts/hp-netq-worker.sh >"$D/worker.log" 2>&1 &
    echo '已开始：国内直连、海外经当前主节点；本批轮询两个海外站点并实测两路出口 IP。'
    ;;
  *) echo '用法：hp-netq.sh [status|start]' >&2; exit 2 ;;
esac
