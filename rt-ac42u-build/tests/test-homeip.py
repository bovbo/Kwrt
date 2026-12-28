#!/usr/bin/env python3
"""homeip 第二版断言：服务/注入/LuCI 文件齐全，生成器注入标记与上限纪律。"""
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
assert 'vpngate.net/api/iphone' in sh and '127.0.0.1:5330' in sh and 'blacklist.txt' in sh
uc = hp_layer.payload('/usr/libexec/homeip/homeip.uc')
assert 'HP_HOMEIP_V2' in uc and 'pinned.txt' in uc and 'browse.json' in uc and "username: 'vpn'" in uc and 'block_ipv6: true' in uc
diff = hp_layer.diff('/etc/homeproxy/scripts/generate_client.uc')
assert 'HP_HOMEIP_V1' in diff and 'hp_homeip_cap' in diff and '/tmp/homeip/nodes.json' in diff
assert 'ep.detour = hp_warp_carrier_tag' in diff
assert '24 - length(hp_homeip_eps)' in diff  # 自动组总量 ≤24
view = hp_layer.payload('/www/luci-static/resources/view/homeip/homeip.js')
assert '家宽节点' in view and '出口验活' in view and '节点浏览' in view and '一键加入自动组' in view and '全部国家' in view
assert hp_layer.text().count('lee-20261227.27') == 3
print('PASS homeip v3: service/inject/luci files, cap discipline, version x3')
