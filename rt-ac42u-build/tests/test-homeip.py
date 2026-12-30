#!/usr/bin/env python3
"""homeip .35 WARP-only 多隧道断言（承 .32 独立注入）：服务/注入/LuCI 文件齐全，生成器注入标记与上限纪律。"""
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
uc = hp_layer.payload('/usr/libexec/homeip/homeip.uc')
assert 'zjh012600.github.io/laobing-homeip/vpngate.csv' in sh and '127.0.0.1:5330' in sh and 'blacklist.txt' in sh
assert 'WARP 前置' in sh and '不允许直连回退' in sh and '阶段2/2·直连回退' not in sh and 'for _phase in warp; do' in sh and 'connect)' in sh and 'rotate)' in sh
assert 'http://www.vpngate.net' not in sh and 'https://www.vpngate.net' in sh
assert 'https://*) echo "$_u"' in sh
assert "const dial = 'warp'" in uc and 'const try_max = 10' in uc and 'dial_raw' not in uc
assert 'HP_HOMEIP_V4' in uc and 'pinned.txt' in uc and 'browse.json' in uc and "username: 'vpn'" in uc and 'block_ipv6: true' in uc
assert 'diversify' in uc and 'authblacklist.txt' in uc and 'last.txt' in uc and 'try_max' in uc and 'score' in uc
assert 'if (cap > 3) cap = 3' in uc and "type: 'openvpn-client'" in uc
assert "ep.tag = '🏠 家宽-'" in uc and 'server: remote, server_port: port' in uc  # 每台独立 OpenVPN outbound
diff = hp_layer.diff('/etc/homeproxy/scripts/generate_client.uc')
assert 'HP_HOMEIP_V6' in diff and 'hp_homeip_cap' in diff and '/tmp/homeip/nodes.json' in diff
assert 'hp_homeip_dial' in diff and 'hp_homeip_inject(hp_warp_carrier_tag)' in diff
assert '拒绝直连注入家宽节点' in diff and 'if (!length(detour_tag))' in diff
assert 'ep.detour = detour_tag' in diff and 'else delete ep.detour' not in diff
assert 'hp_hi_detour = hp_warp_carrier_tag' in diff and "hj.dial === 'direct'" not in diff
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
assert 'hp_homeip_inject' in diff and '实际注入' in diff and 'skip_budget' in diff  # 报实际数+跳过原因
assert 'nodes.json 读取/解析失败' in diff and 'WARP 前置无载体组，拒绝直连注入' in diff  # 无载体 fail-closed
assert hp_layer.text().count('lee-20261227.35') == 3
assert '家宽注入检查' in diff and "uci.get('homeip', 'config', 'enabled')" in diff  # .32 入口无条件日志+开关统一
assert '家宽独立出口已接主流量' in diff and 'hp_homeip_inject(hp_hi_detour)' in diff  # WARP不在也注入自建统一组
assert diff.index('家宽注入检查') < diff.index('if (length(hp_warp_landings))')  # 读取在WARP落地块外
assert 'sleep 5; _w=$((_w+1))' in sh and 'sleep 10; _w' not in sh  # 验活轮询30s封顶
assert 'kill $_pids' in sh and 'kill %1 %2' not in sh  # .33 竞速按 PID 杀，非交互 sh 杀得掉
assert 'curl -fsS -m 3' in sh and '_verified' in sh  # .33 出口验证每窗口最多两次、curl 上限 3s
assert 'on_demand: false' in uc and 'on_demand: true' not in uc  # .34 家宽常驻预连
assert 'ep.on_demand = false' in diff  # 生成器强制，旧 nodes.json 也常驻
assert 'pem_lines' in uc and 'compression_lzo' in uc and 'tls_crypt_v2' in uc  # 住宅口径参数
assert 'handshake_window' in uc and 'key-direction' in uc and 'data-ciphers' in uc
assert 'while [ $_w -lt 12 ]' in sh  # 验活等握手 60s
print('PASS homeip .35: resident preconnect, HTTPS-only sources, WARP-only detour, no direct fallback')
