#!/usr/bin/env python3
"""Regression: China IPv4/IPv6 direct-first in every proxy mode, over-broad
manual CIDRs skipped at every entry point, empty china_ip6 set safe, Muse
22-domain independent urltest probing muse.ai, generic AI dual-address
(Gemini+Arena) probe. Static layer checks; device nft order still needs
on-router verification."""
from pathlib import Path
import re
ROOT = Path(__file__).resolve().parents[1]
layer = (ROOT / 'custom/homeproxy-ui-layer.sh').read_text(encoding='utf-8')
cn_update = (ROOT / 'custom/homeproxy-cn-ip-update.sh').read_text(encoding='utf-8')
manual = (ROOT / 'custom/homeproxy-default-lists/china_ip_manual.txt').read_text(encoding='utf-8')

# Over-broad manual/custom CIDRs skipped everywhere (IPv4 </8, IPv6 </16)
assert layer.count('HP_CN_MANUAL_WIDTH_V1') >= 4, 'firewall+generator+customsite+blackhole width guards'
assert 'HP_CN_MANUAL_WIDTH_V1' in cn_update, 'cn custom width guard'
assert 'hp_bits < (hp_v6 ? 16 : 8)' in layer, 'manual width guard'
assert 'broad manual IPv%d CIDR accepted' not in cn_update
assert 'IPv4 </8, IPv6 </16' in manual

# Firewall diff: China return precedes forced-proxy source rules (all modes)
fw = layer[layer.index('hp_diff /etc/homeproxy/scripts/firewall_post.ut'):]
fw = fw[:fw.index('hp_diff /etc/homeproxy/scripts/generate_client.uc')]
assert fw.count('HP_CN_IP_RULE_PRIORITY_V2') >= 3, fw.count('HP_CN_IP_RULE_PRIORITY_V2')
assert 'homeproxy_mainland_addr_v4' in fw and 'homeproxy_mainland_addr_v6' in fw
# empty/missing china lists -> empty set, no trim(readfile) crash
assert 'HP_CN_SET_SAFE_V1' in fw and 'hp_cn_lists.v6' in fw and 'hp_cn_lists.v4' in fw
added = '\n'.join(l for l in fw.splitlines() if l.startswith('+'))
assert "split(trim(readfile(resources_dir + '/china_ip6.txt'))" not in added
assert "split(trim(readfile(resources_dir + '/china_ip4.txt'))" not in added

# Muse: 22 deduped domains, independent pool, muse.ai probe
m = re.search(r"custom_domains=([a-z0-9.\- ]+)'", layer)
doms = m.group(1).split()
assert len(doms) == 22 and len(set(doms)) == 22, doms
assert 'hp_own_pool=1' in layer and 'HP_MUSE_PROBE_V1' in layer
assert "o.url = 'https://muse.ai/'" in layer
# Generic AI: dual-address probe retained
assert 'HP_AI_DUAL_PROBE_V1' in layer
assert 'https://gemini.google.com/app' in layer and 'https://arena.ai/' in layer
print('PASS cn-direct-first, manual width guards, empty v6 set, Muse 22 domains + muse.ai probe, AI dual probe')
