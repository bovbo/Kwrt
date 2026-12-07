#!/bin/sh
# 紧急修复：generate_client.uc 里残留半截旧代码块 → 「access to undeclared variable hp_rs_has_app」，HomeProxy 起不来
F="${1:-/etc/homeproxy/scripts/generate_client.uc}"
[ -f "$F" ] || { echo "找不到 $F"; exit 1; }
n=$(grep -cF 'HP_NETQ_PATH end' "$F")
if [ "$n" -lt 2 ]; then
  echo "结束标记只有 $n 个，不是这种损坏；未改动。请把 grep -n 'hp_rs_\|HP_NETQ_PATH' $F 的输出发给我"
  exit 1
fi
cp -p "$F" /tmp/generate_client.uc.bak
awk -v n="$n" '
  index($0, "HP_NETQ_PATH_V1") { seen = 1 }
  seen && index($0, "HP_NETQ_PATH end") { k++; if (k == 1) { print; drop = 1; next } if (k == n) { drop = 0; next } }
  !drop { print }' /tmp/generate_client.uc.bak > /tmp/generate_client.uc.new || { echo '处理失败，未改动'; exit 1; }
if grep -q 'hp_rs_has_app(r)' /tmp/generate_client.uc.new && ! grep -q '^function hp_rs_has_app' /tmp/generate_client.uc.new; then
  echo '修完仍有残留，未改动；请把文件发给我'; exit 1
fi
cat /tmp/generate_client.uc.new > "$F"
echo "已修复（备份在 /tmp/generate_client.uc.bak），删掉了 $(( $(wc -l < /tmp/generate_client.uc.bak) - $(wc -l < "$F") )) 行残留"
