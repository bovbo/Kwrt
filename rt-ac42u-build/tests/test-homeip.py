#!/usr/bin/env python3
""".36 精简一体化：旧双跳生成器与旧 homeip 层退役，家宽统一 homeip-router/homeipd；
界面层只保留 HomeProxy 界面/分流/住宅，unify-check 做一体化自检。"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer

rows = {p: (k, m, a, b) for k, m, p, a, b in hp_layer.manifest()}
for path in ['/etc/homeproxy/scripts/hp_chain_sub.uc', '/etc/init.d/homeip',
             '/usr/libexec/homeip/homeip.sh', '/usr/libexec/homeip/homeip.uc',
             '/usr/share/luci/menu.d/luci-app-homeip.json', '/usr/share/rpcd/acl.d/luci-app-homeip.json',
             '/www/luci-static/resources/view/homeip/homeip.js']:
    assert path not in rows, f'{path} 应已随 .36 精简删除'
layer = hp_layer.text()
assert 'hp_put /etc/homeproxy/scripts/hp_chain_sub.uc' not in layer
assert 'HP_CHAIN_RETIRED' in layer and '本地双跳订阅已退役' in layer
assert 'hp_unify_check' in layer and 'unify-check' in layer
assert layer.count('lee-20261227.36') == 3
# 住宅落地/门控保留（精简不能整块删 HP_CHAIN_DETOUR）
diff = hp_layer.diff('/etc/homeproxy/scripts/generate_client.uc')
assert 'HP_CHAIN_DETOUR' in diff and 'hp_warp_land_auto_tag' in diff
print('PASS homeip .36: hp-chain + old homeip layer retired, residential kept, unify-check present')
