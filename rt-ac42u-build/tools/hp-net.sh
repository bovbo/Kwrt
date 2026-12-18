#!/bin/sh
# HomeProxy 断网诊断：显示“运行中”但国内外全断时，找出原因。
# 用法：sh /tmp/hp-net.sh            只检查，不改任何东西（结果同时存到 /tmp/hp-net.txt）
#       sh /tmp/hp-net.sh stop       临时停掉 HomeProxy，先恢复国内直连上网
RUN=/var/run/homeproxy
CFG=$RUN/hiddify-core-c.json
OUT=/tmp/hp-net.txt

if [ "$1" = stop ]; then
  /etc/init.d/homeproxy stop
  echo "已停止 HomeProxy：国内网站应恢复（国外需要代理，暂时上不了）。修好后执行 /etc/init.d/homeproxy start"
  exit 0
fi

main() {
echo "================ HomeProxy 断网诊断 $(date '+%F %T') ================"

echo
echo "【1】路由器负载 / 内存"
echo "  负载：$(cut -d' ' -f1-3 /proc/loadavg)（4 核，持续 >4 表示 CPU 被占满）"
MA=$(awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo)
MT=$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo)
echo "  内存：可用 ${MA:-?} MB / 共 ${MT:-?} MB"
PID=$(pidof hiddify-core 2>/dev/null | awk '{print $1}')
if [ -n "$PID" ]; then
  RSS=$(awk '/^VmRSS:/{print int($2/1024)}' /proc/$PID/status 2>/dev/null)
  THR=$(awk '/^Threads:/{print $2}' /proc/$PID/status 2>/dev/null)
  CPU=$(top -bn1 2>/dev/null | awk -v p="$PID" '$1==p{for(i=1;i<=NF;i++) if($i ~ /%$/){c=$i} print c; exit}')
  echo "  hiddify-core：PID $PID，内存 ${RSS:-?} MB，线程 ${THR:-?}，CPU ${CPU:-?}"
else
  echo "  hiddify-core：没有在运行"
fi
TMPU=$(df -m /tmp 2>/dev/null | awk 'NR==2{print $3}')
echo "  /tmp（占内存）已用：${TMPU:-?} MB；最大的几个："
du -s /tmp/* /var/run/homeproxy/* 2>/dev/null | sort -rn | head -n 4 | awk '{printf "      %6.1f MB  %s\n", $1/1024, $2}'
echo "  占内存最多的进程："
for p in /proc/[0-9]*; do r=$(awk '/^VmRSS:/{print $2}' $p/status 2>/dev/null); [ -n "$r" ] && echo "$r $(cat $p/comm 2>/dev/null)"; done | sort -rn | head -n 4 | awk '{printf "      %6.1f MB  %s\n", $1/1024, $2}'
OOM=$( (logread 2>/dev/null; dmesg 2>/dev/null) | grep -iE 'out of memory|oom-kill|killed process' | tail -n 3)
[ -n "$OOM" ] && { echo "  [!] 发生过内存不足杀进程："; echo "$OOM" | sed 's/^/      /'; }

echo
echo "【2】节点设置（UCI）"
ucode -e '
  import { cursor } from "uci";
  const u = cursor();
  const g = (o) => u.get("homeproxy", "config", o);
  let total = 0, tun = 0, bygrp = {}, names = {};
  u.foreach("homeproxy", "subscription", (s) => {});
  u.foreach("homeproxy", "node", (n) => {
    total++;
    const t = (n.type === "masque" || n.type === "wireguard");
    if (t) tun++;
    const h = n.grouphash || "(手动)";
    if (!bygrp[h]) bygrp[h] = { n: 0, t: 0 };
    bygrp[h].n++; if (t) bygrp[h].t++;
  });
  const lst = (v) => (type(v) === "array") ? v : (v ? split(v, " ") : []);
  const sel = lst(g("hp_urltest_groups")), manual = lst(g("hp_urltest_manual_nodes")), urlt = lst(g("main_urltest_nodes"));
  let selTun = 0, selAll = 0;
  for (let h in sel) if (bygrp[h]) { selTun += bygrp[h].t; selAll += bygrp[h].n; }
  for (let id in manual) { const n = u.get_all("homeproxy", id) || {}; selAll++; if (n.type === "masque" || n.type === "wireguard") selTun++; }
  printf("  节点共 %d 个，其中 MASQUE/WARP/WireGuard 隧道节点 %d 个\n", total, tun);
  printf("  主节点：%s；卡片选择器：%s\n", g("main_node") || "未设置", g("hp_urltest_selector_enabled") === "1" ? "开" : "关");
  if (g("main_node") === "urltest" || g("hp_urltest_selector_enabled") === "1") {
    if (g("hp_urltest_selector_enabled") === "1")
      printf("  自动测速组（按卡片）：选了 %d 个订阅组 + %d 个单独节点 → 约 %d 个节点，其中隧道节点 %d 个\n", length(sel), length(manual), selAll, selTun);
    else {
      let t = 0; for (let id in urlt) { const n = u.get_all("homeproxy", id) || {}; if (n.type === "masque" || n.type === "wireguard") t++; }
      printf("  自动测速组：%d 个节点，其中隧道节点 %d 个\n", length(urlt), t);
    }
  }
  printf("  隧道节点上限 hp_tunnel_cap：%s\n", g("hp_tunnel_cap") ?? "未设置（默认 3）");
  printf("TUNSEL=%d\n", selTun);
  printf("MAINNODE=%s\n", g("main_node") || "nil");
' 2>&1 | tee /tmp/hp-net.uci | grep -v '^TUNSEL=\|^MAINNODE='
if grep -q 'HP_EP_PICK2 end' /etc/homeproxy/scripts/generate_client.uc 2>/dev/null; then
  echo "  [✓] 已装隧道节点智能挑选（去重、排除 CN 出口、按测速挑，每组最多 3 个；每天 4 点全量实测）"
else
  echo "  [✗] 还没装新版隧道节点挑选（HP_EP_PICK）——请先运行：sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh install"
fi

echo
echo "【3】生成的核心配置（$CFG）"
GEN_TMP=
if [ ! -f "$CFG" ] && [ -f /etc/homeproxy/scripts/generate_client.uc ]; then
  # 服务停止时配置文件会被删掉：临时生成一份用来分析（不启动服务），分析完删除
  echo "  服务没在运行，临时生成一份配置来分析（不会启动服务）..."
  mkdir -p "$RUN"
  T0=$(date +%s)
  # 临时生成会往日志 / 隧道映射文件里写东西：先存一份，生成完放回去，免得误导
  cp -p "$RUN/homeproxy.log" /tmp/hp-net.log.bak 2>/dev/null
  cp -p "$RUN/hp-tunnels.json" /tmp/hp-net.tun.bak 2>/dev/null
  ( cd /etc/homeproxy/scripts && ucode -S generate_client.uc >/dev/null 2>/tmp/hp-net.gen.err )
  T1=$(date +%s)
  [ -f /tmp/hp-net.log.bak ] && cat /tmp/hp-net.log.bak > "$RUN/homeproxy.log" && rm -f /tmp/hp-net.log.bak
  if [ -f /tmp/hp-net.tun.bak ]; then mv /tmp/hp-net.tun.bak "$RUN/hp-tunnels.json"; else rm -f "$RUN/hp-tunnels.json"; fi
  echo "  生成配置用时：$((T1 - T0)) 秒（每次启动 / 重启都要先花这个时间）"
  [ -s /tmp/hp-net.gen.err ] && tail -n 3 /tmp/hp-net.gen.err | cut -c1-200 | sed 's/^/  生成器输出：/'
  GEN_TMP=1
fi
if [ -f "$CFG" ] && command -v ucode >/dev/null 2>&1; then
  ucode -e '
    import { readfile } from "fs";
    let c = json(readfile(ARGV[0]));
    let cnt = (list) => { let m = {}; for (let o in (list || [])) m[o.type] = (m[o.type] || 0) + 1; return m; };
    const ob = c.outbounds || [], ep = c.endpoints || [];
    printf("  出站 %d 个：%J\n", length(ob), cnt(ob));
    printf("  端点 %d 个：%J\n", length(ep), cnt(ep));
    let tun = {}, scan = 0, v6 = 0;
    for (let o in ep) {
      tun[o.tag] = true;
      if (o.scanner && o.scanner.enabled !== false) scan++;
      if (o.type === "warp" && o.scanner == null) scan++;
      const d = (o.masque && o.masque.device) || o.device || {};
      if (d.endpoint_v6 || index(o.server || "", ":") >= 0) v6++;
    }
    for (let o in ob) if (o.type === "masque" || o.type === "wireguard") tun[o.tag] = true;
    printf("  常驻隧道（MASQUE/WARP/WireGuard）共 %d 个；其中开了端点扫描 %d 个，IPv6 端点 %d 个\n", length(keys(tun)), scan, v6);
    for (let g in ob) {
      if (!(g.type in { urltest: 1, fallback: 1, balancer: 1, selector: 1 })) continue;
      let n = 0;
      for (let t in (g.outbounds || [])) if (tun[t]) n++;
      printf("  组 %-22s %-8s 成员 %3d 个，其中隧道 %3d 个\n", g.tag, g.type, length(g.outbounds || []), n);
    }
    let nomark = [];
    for (let o in ob) if (o.type in { direct: 1, vless: 1, vmess: 1, trojan: 1, shadowsocks: 1, hysteria2: 1, tuic: 1 } && o.routing_mark == null) push(nomark, o.tag);
    if (c.route && c.route.default_mark == null && length(nomark))
      printf("  [!] 有 %d 个出站没有 routing_mark（可能回环）：%s\n", length(nomark), join(", ", slice(nomark, 0, 5)));
    for (let s in ((c.dns || {}).servers || []))
      printf("  DNS %-18s %-6s %s %s\n", s.tag || "", s.type || "", s.server || s.address || "", s.detour ? ("经 " + s.detour) : "");
    const api = (c.experimental || {}).clash_api || {};
    if (api.external_controller) printf("CLASH_API=%s\n", api.external_controller);
    printf("TUNNELS=%d\n", length(keys(tun)));
  ' "$CFG" 2>&1 | tee /tmp/hp-net.cfg | grep -v '^CLASH_API=\|^TUNNELS='
else
  echo "  找不到配置文件或 ucode"
fi
TUN=$(sed -n 's/^TUNNELS=//p' /tmp/hp-net.cfg 2>/dev/null); TUN=${TUN:-0}
TUNSEL=$(sed -n 's/^TUNSEL=//p' /tmp/hp-net.uci 2>/dev/null); TUNSEL=${TUNSEL:-0}
MAINNODE=$(sed -n 's/^MAINNODE=//p' /tmp/hp-net.uci 2>/dev/null)
[ -n "$GEN_TMP" ] && ! pidof hiddify-core >/dev/null 2>&1 && rm -f "$CFG"
API=$(sed -n 's/^CLASH_API=//p' /tmp/hp-net.cfg 2>/dev/null)

echo
echo "【4】服务启动耗时（最近几次）"
grep -E '\[DAEMON\] (Service stopped|hiddify-core .* started|Reloading)|隧道节点|主节点是|启动耗时|\[GUARD\]|\[SCAN\]' $RUN/homeproxy.log 2>/dev/null | tail -n 16 | sed 's/^/  /'
if [ -s /etc/homeproxy/tunnel-health.json ] && command -v ucode >/dev/null 2>&1; then
  echo "  隧道节点测速记录（/etc/homeproxy/tunnel-health.json）："
  ucode -e '
    import { readfile } from "fs"; import { cursor } from "uci";
    const u = cursor(); u.load("homeproxy");
    let h = {}; try { h = json(readfile("/etc/homeproxy/tunnel-health.json")) || {}; } catch (e) {}
    let on = {}; try { on = (json(readfile("/var/run/homeproxy/hp-tunnels.json")) || {}).tags || {}; } catch (e) {}
    let act = {}; for (let t, id in on) act[id] = true;
    let g = 0, b = 0, c = 0, rows = [];
    for (let id, r in h) {
      if (r.s === "good") g++; else if (r.s === "cn") c++; else b++;
      push(rows, [ r.s === "good" ? 0 : (r.s === "cn" ? 2 : 1), +r.d || 0, id, r ]);
    }
    sort(rows, (x, y) => (x[0] - y[0]) || (x[1] - y[1]));
    let shown = 0;
    for (let x in rows) {
      const id = x[2], r = x[3];
      if (!act[id] && shown >= 12) continue;
      shown++;
      const lb = u.get("homeproxy", id, "label") || id;
      printf("      %s %-28s %s%s\n", r.s === "good" ? "✓" : "✗", lb,
        r.s === "good" ? (r.d + " ms" + (r.loc ? " 出口 " + r.loc : "")) : (r.s === "cn" ? "出口在中国（已排除）" : "测不通"),
        act[id] ? "  ← 当前启用" : "");
    }
    printf("      合计（含重复节点）：测得通 %d，测不通 %d，出口在中国 %d\n", g, b, c);
  ' 2>/dev/null | head -n 30
fi
GPID=$(cat $RUN/hp-guard.pid 2>/dev/null)
if [ -n "$GPID" ] && [ -d /proc/$GPID ]; then
  if [ -d $RUN/failopen ]; then
    FO=1; echo "  直连保护：正在生效（核心没响应，已暂时撤掉接管：国内正常、外网不通），已持续 $(( $(date +%s) - $(cat $RUN/failopen/since 2>/dev/null || date +%s) )) 秒"
  else
    echo "  直连保护：在运行，核心正常（处于代理状态）"
  fi
elif grep -q HP_FAILOPEN /etc/init.d/homeproxy 2>/dev/null; then
  echo "  直连保护：已安装，当前没在运行（HomeProxy 没启动，或 hp_failopen=0）"
else
  echo "  直连保护：没安装（请装新版界面层）"
fi

echo
echo "【5】连通性"
t_dns() { nslookup "$1" "$2" 2>/dev/null | awk '/^Name:/{f=1} f&&/^Address/{print $NF; exit}'; }
for s in 127.0.0.1 223.5.5.5; do
  R=$(t_dns www.baidu.com $s); echo "  DNS www.baidu.com @ $s → ${R:-失败/超时}"
done
R=$(t_dns www.google.com 127.0.0.1); echo "  DNS www.google.com @ 127.0.0.1 → ${R:-失败/超时}"
for u in http://www.baidu.com http://www.gstatic.com/generate_204; do
  if wget -q -T 6 -O /dev/null "$u" 2>/dev/null; then echo "  路由器访问 $u → 通"; else echo "  路由器访问 $u → 不通"; fi
done
if [ -n "$API" ]; then
  if wget -q -T 5 -O /dev/null "http://$(echo "$API" | sed 's/^0\.0\.0\.0/127.0.0.1/;s/^\[::\]/127.0.0.1/')/version" 2>/dev/null; then
    echo "  仪表盘接口 $API → 有响应"
  else
    echo "  仪表盘接口 $API → 无响应（核心卡住时仪表盘会白屏）"
  fi
fi

echo
echo "【6】核心日志最后 8 行"
tail -n 8 $RUN/hiddify-core-c.log 2>/dev/null | cut -c1-220 | sed 's/^/  /'

echo
echo "================ 结论 ================"
LOAD1=$(cut -d' ' -f1 /proc/loadavg | cut -d. -f1)
BAD=0
if [ "$FO" = 1 ]; then
  BAD=1
  echo "! 直连保护正在生效：hiddify-core 的 DNS 没响应，所以暂时只有国内能上。看上面【1】的内存 / 负载和【6】核心日志找原因。"
fi
if [ "$MAINNODE" = nil ]; then
  BAD=1
  echo "✗ 主节点是「禁用」(nil)：HomeProxy 客户端根本不会启动（点启动 / 重启也是马上停住，日志里原来什么都不写）。"
  echo "  处理：LuCI「客户端设置」→ 主节点选 自动测速（或某个节点）→ 保存并应用；"
  echo "        或命令行：uci set homeproxy.config.main_node=urltest && uci commit homeproxy && /etc/init.d/homeproxy restart"
fi
if [ "$TUN" -gt 3 ]; then
  BAD=1
  echo "✗ 配置里有 $TUN 个 MASQUE/WARP/WireGuard 隧道节点，服务启动后全部同时常驻（每个一条 QUIC 连接 + 一套用户态网络栈），"
  echo "  RT-AC42U 扛不住：服务显示“运行中”，但 DNS 和所有连接都超时，国内外全断，仪表盘白屏。"
  echo "  处理：装新版界面层（每组最多启用 3 个隧道节点，可用 uci set homeproxy.config.hp_tunnel_cap=N 调整），"
  echo "        或在「客户端设置」的订阅组卡片里取消 MASQUE 订阅组，只手动挑几个 MASQUE 节点；然后保存并应用。"
fi
if [ "$TUN" -le 3 ] && [ "$TUNSEL" -gt 3 ] && ! grep -q 'HP_EP_PICK2 end' /etc/homeproxy/scripts/generate_client.uc 2>/dev/null; then
  BAD=1
  echo "✗ 自动测速组按卡片选进了 $TUNSEL 个 MASQUE/WARP 隧道节点，且还没装限流：启动后会同时跑 $TUNSEL 条隧道，把路由器拖垮。"
  echo "  处理：sh /tmp/hp-check.sh fix（装新版并重启），或先在卡片里取消 MASQUE 订阅组。"
fi
if [ -n "$MA" ] && [ "$MA" -lt 25 ]; then BAD=1; echo "✗ 可用内存只剩 ${MA} MB，核心在内存不足里挣扎。"; fi
if [ -n "$LOAD1" ] && [ "$LOAD1" -ge 6 ]; then BAD=1; echo "✗ CPU 负载 $LOAD1，长期占满。"; fi
if [ "$BAD" = 0 ]; then
  echo "没发现隧道节点过多 / 内存 / CPU 问题。请把上面全部输出（或 /tmp/hp-net.txt）发给我继续查。"
fi
echo "临时恢复国内上网：sh $0 stop"
}

main 2>&1 | tee "$OUT"
