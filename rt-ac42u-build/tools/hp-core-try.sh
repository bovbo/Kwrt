#!/bin/sh
# 临时试用另一个 hiddify-core（不刷机、不改只读分区，重启路由器自动还原）
#   试用：sh /tmp/hp-core-try.sh /tmp/hiddify-core_5.9.15-r1_arm_cortex-a7_neon-vfpv4_slim.ipk
#   或者电脑上先用 7-Zip 取出 usr/bin/hiddify-core，直接传到 /root/hiddify-core.try，再：sh /tmp/hp-core-try.sh /root/hiddify-core.try
#   还原：sh /tmp/hp-core-try.sh undo
#   状态：sh /tmp/hp-core-try.sh status
# 做法：把 IPK 里的程序解到 /root（闪存 overlay，不占内存），bind 挂到 /usr/bin/hiddify-core 上，重启 HomeProxy。
set -u
BIN=/usr/bin/hiddify-core
DST=/root/hiddify-core.try
W=/tmp/hp-core-try
LOG=/var/run/homeproxy/homeproxy.log
NEED='with_masque with_utls with_clash_api'   # 你的节点：masque / vless(ws, reality) / vmess / ss / anytls

mounted() { grep -q " $BIN " /proc/mounts; }
mem() { awk '/^MemAvailable:/{print int($2/1024)}' /proc/meminfo; }
wait_ready() { # $1 = restart / start
  n0=$(wc -l < "$LOG" 2>/dev/null || echo 0); t0=$(date +%s)
  /etc/init.d/homeproxy "$1" >/dev/null 2>&1
  echo "  已$([ "$1" = start ] && echo 启动 || echo 重启) HomeProxy，等核心就绪（最多 5 分钟，期间国内照常）…"
  while [ $(( $(date +%s) - t0 )) -lt 300 ]; do
    sleep 5
    if tail -n +"$((n0 + 1))" "$LOG" 2>/dev/null | grep -q '\[GUARD\].*\(就绪\|恢复\|没在运行\)'; then break; fi
  done
  echo "  用时约 $(( $(date +%s) - t0 )) 秒；直连保护日志："
  tail -n +"$((n0 + 1))" "$LOG" 2>/dev/null | grep -E '\[GUARD\]|started|启动耗时' | tail -n 6 | sed 's/^/    /'
  echo "  可用内存 $(mem) MB；核心进程：$(pidof hiddify-core)"
}

case "${1:-}" in
undo)
  if mounted; then umount "$BIN" && echo "已卸下试用程序，恢复固件自带的 hiddify-core。"; else echo "当前没有在试用。"; fi
  rm -f "$DST"
  wait_ready restart
  exit 0 ;;
status)
  if mounted; then echo "正在试用：$DST（$(du -h "$DST" | cut -f1)）"; else echo "用的是固件自带程序"; fi
  "$BIN" version 2>/dev/null | sed -n '1p;/^Tags/p'
  exit 0 ;;
''|-h|--help) sed -n '2,6p' "$0"; exit 0 ;;
esac

IPK=$1
[ -f "$IPK" ] || { echo "找不到 $IPK"; exit 1; }
case "$IPK" in *.apk) echo "这是 apk 包（Kwrt 用 opkg 的 .ipk），请用 .ipk 那个。"; exit 1 ;; esac
rm -rf "$W"; mkdir -p "$W/d/usr/bin"
if [ "$(head -c 4 "$IPK" | tail -c 3)" = ELF ]; then
  echo "【1】直接用程序文件 $IPK"
  mounted && [ "$IPK" = "$DST" ] && umount "$BIN"
  [ "$IPK" = "$DST" ] || { mv "$IPK" "$DST" 2>/dev/null || cp "$IPK" "$DST"; rm -f "$IPK"; }
  ln -s "$DST" "$W/d/usr/bin/hiddify-core"
elif tar -xzf "$IPK" -C "$W" 2>/dev/null && [ -f "$W/data.tar.gz" ]; then :
elif (cd "$W" && ar x "$IPK" 2>/dev/null) && [ -f "$W/data.tar.gz" ]; then :
else echo "  解不开（不是 tar.gz / ar 格式的 ipk）"; rm -rf "$W"; exit 1; fi
tar -xzf "$W/data.tar.gz" -C "$W/d" 2>/dev/null
[ -f "$W/d/usr/bin/hiddify-core" ] || { echo "  包里没有 usr/bin/hiddify-core"; rm -rf "$W"; exit 1; }
SZ=$(( $(wc -c < "$W/d/usr/bin/hiddify-core") / 1024 ))
[ -L "$W/d/usr/bin/hiddify-core" ] && SZ=0 && SZ=$(( $(wc -c < "$DST") / 1024 ))
echo "  程序 $(( SZ / 1024 )) MB（固件自带的是 $(( $(wc -c 2>/dev/null < /rom$BIN || wc -c < $BIN) / 1048576 )) MB）"
if head -c 4096 "$W/d/usr/bin/hiddify-core" | grep -q 'UPX!'; then
  echo "  [!] 这是 UPX 压缩版：每次启动先把整个程序解压进内存（不能像普通程序那样按需读、内存紧时丢弃），"
  echo "      234MB 的路由器上通常更吃内存。建议先试不带 upx 的版本做对比。"
fi
AV=$(df -k /overlay 2>/dev/null | awk 'NR==2{print $4}')
mounted && umount "$BIN"
if [ ! -L "$W/d/usr/bin/hiddify-core" ]; then
  [ -n "$AV" ] && [ "$AV" -lt $((SZ + 4096)) ] && { echo "  overlay 剩 $((AV / 1024)) MB，放不下"; rm -rf "$W"; exit 1; }
  cp "$W/d/usr/bin/hiddify-core" "$DST" && rm -f "$IPK"
fi
chmod 755 "$DST"; sync
rm -rf "$W"

echo "【2】功能标签"
V=$("$DST" version 2>&1)
echo "$V" | sed -n '1p;/^Tags/p' | sed 's/^/  /'
miss=
for t in $NEED; do echo "$V" | grep -q "$t" || miss="$miss $t"; done
if [ -n "$miss" ]; then
  echo "  [✗] 缺少你的节点要用的标签：$miss —— 换上会起不来，不试用。"
  rm -f "$DST"; exit 1
fi
echo "  [✓] masque / uTLS(Reality) / Clash API 都有；vless / vmess / ss / anytls / ws 不需要额外标签"

echo "【3】冷启动加载时间：先停 HomeProxy（这几分钟全屋直连，国内照常），清掉页缓存，和刚开机一样从闪存读"
/etc/init.d/homeproxy stop >/dev/null 2>&1; sleep 2
sync; echo 3 > /proc/sys/vm/drop_caches
s=$(date +%s); "$DST" version >/dev/null 2>&1; echo "  试用程序 version：$(( $(date +%s) - s )) 秒（固件自带的刚才测是 261 秒）"

echo "【4】换上并启动 HomeProxy"
mount --bind "$DST" "$BIN" || { echo "  bind 挂载失败，按原程序启动"; /etc/init.d/homeproxy start; exit 1; }
wait_ready start
echo
echo "觉得不行随时还原：sh $0 undo    （重启路由器也会自动还原）"
