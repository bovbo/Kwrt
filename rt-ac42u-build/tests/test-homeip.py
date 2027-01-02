#!/usr/bin/env python3
""".38 单核心回归：本地双跳生成器恢复（四源JP/KR合并、封顶12），旧 homeip 层仍退役，homeipd 已删。"""
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer

rows = {p: (k, m, a, b) for k, m, p, a, b in hp_layer.manifest()}
for path in ['/etc/init.d/homeip',
             '/usr/libexec/homeip/homeip.sh', '/usr/libexec/homeip/homeip.uc',
             '/usr/share/luci/menu.d/luci-app-homeip.json', '/usr/share/rpcd/acl.d/luci-app-homeip.json',
             '/www/luci-static/resources/view/homeip/homeip.js']:
    assert path not in rows, f'{path} 应已随 .36 精简删除'
layer = hp_layer.text()
assert 'hp_put /etc/homeproxy/scripts/hp_chain_sub.uc' in layer
assert 'HP_CHAIN_LOCAL' in layer and 'HP_CHAIN_PURE_SRC' in layer and 'HP_CHAIN_CC_HARD' in layer
assert '/etc/homeproxy/scripts/hp_chain_sub.uc' in rows
assert 'hp_unify_check' in layer and 'unify-check' in layer
assert layer.count('lee-20261227.38') == 3
# 住宅落地/门控保留（精简不能整块删 HP_CHAIN_DETOUR）
diff = hp_layer.diff('/etc/homeproxy/scripts/generate_client.uc')
assert 'HP_CHAIN_DETOUR' in diff and 'hp_warp_land_auto_tag' in diff
print('PASS homeip .38: hp-chain restored JP/KR pure-src cap12, old homeip layer retired')
