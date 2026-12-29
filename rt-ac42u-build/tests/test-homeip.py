#!/usr/bin/env python3
"""homeip .31 注入预留/dial保存断言（承 .30 验活防假通过）：服务/注入/LuCI 文件齐全，生成器注入标记与上限纪律。"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer

rows = {p: (k, m, a, b) for k, m, p, a, b in hp_layer.manifest()}
for path in ['/etc/init.d/homeip', '/usr/libexec/homeip/homeip.sh', '/usr/libexec/homeip/homeip.uc',
             '/usr/share/luci/menu.d/luci-app-homeip.json', '/usr/share/rpcd/acl.d/luci-app-homeip.json',
             '/www/luci-static/resources/view/homeip/homeip.js']:
    assert path in rows and rows[path][0] == 'new', path
sh = hp_layer.payload('/usr/libexec/homeip/homeip.sh')
assert 'zjh012600.github.io/laobing-homeip/vpngate.csv' in sh and '127.0.0.1:5330' in sh and 'blacklist.txt' in sh
assert '阶段1/2·WARP前置' in sh and '阶段2/2·直连回退' in sh and 'connect)' in sh and 'rotate)' in sh
uc = hp_layer.payload('/usr/libexec/homeip/homeip.uc')
assert 'HP_HOMEIP_V4' in uc and 'pinned.txt' in uc and 'browse.json' in uc and "username: 'vpn'" in uc and 'block_ipv6: true' in uc
assert 'diversify' in uc and 'authblacklist.txt' in uc and 'last.txt' in uc and 'try_max' in uc and 'score' in uc
diff = hp_layer.diff('/etc/homeproxy/scripts/generate_client.uc')
assert 'HP_HOMEIP_V5' in diff and 'hp_homeip_cap' in diff and '/tmp/homeip/nodes.json' in diff
assert 'hp_homeip_dial' in diff and 'delete ep.detour' in diff and 'ep.detour = hp_warp_carrier_tag' in diff
assert '24 - length(hp_homeip_eps)' in diff  # 自动组总量 ≤24
view = hp_layer.payload('/www/luci-static/resources/view/homeip/homeip.js')
assert '家宽节点' in view and '出口验活' in view and '节点浏览' in view and '一键连接' in view and '全部国家' in view and '按评分排序' in view
assert 'new RegExp' not in uc and not __import__('re').search(r'\bnew\s+\w', uc)  # ucode 无 new（真机 .28 Syntax error）
assert 'index(conf, open)' in uc  # pem_block 字符串查找
assert 'homeip_alive' in sh and '9097/proxies' in sh and 'jsonfilter' in sh  # .30 查家宽本身延迟
assert 'exit_matches' in sh and 'echo "$_node_ip" > "$ETC/last.txt"' in sh  # last 记活台不是名单首台
assert 'head -1' not in sh.split('connect)')[1].split('rotate)')[0]  # 旧假通过/记错台路径已除
assert '(offset + i) % length(try_list)' not in uc and 'offset + i < length(try_list)' in uc  # 窗口不绕回
assert 'ensure_cfg' in sh and 'uci -q set homeip.config=homeip' in sh  # .31 config 段不存在先建，dial 才存得上
assert sh.count('date +%s > "$DIR/updated_at"') == 2  # update+connect 都写，status 不再永远从未
assert 'hp_homeip_reserve' in diff and 'hp_tot_room_reserve' in diff  # .31 家宽预算预留
assert diff.count('hp_sel ? hp_tot_room() : hp_tot_room_reserve()') == 2  # 载体+常驻让位、手动优先
assert 'hp_homeip_injected' in diff and '实际注入' in diff and 'hp_homeip_skip_budget' in diff  # 报实际数+跳过原因
assert 'nodes.json 读取/解析失败' in diff and '未注入' in diff  # 读取失败/无载体不再静默
assert hp_layer.text().count('lee-20261227.31') == 3
print('PASS homeip .31: budget reserve, ensure_cfg dial save, actual injected log, version x3')
