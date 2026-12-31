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

# Over-broad manual/custom CIDRs skipped at EVERY entry point (IPv4 </8,
# IPv6 </16). Each entry is checked inside its own section: a correct guard
# in the firewall must not mask a missing guard in the core generator.
def section(start, ends):
    a = layer.index(start)
    b = min(layer.index(e, a + 1) for e in ends)
    return layer[a:b]

def added_lines(sec):
    return '\n'.join(l[1:] for l in sec.splitlines() if l.startswith('+'))

WIDTH = 'bits < (v6 ? 16 : 8) || bits > (v6 ? 128 : 32)'
# 1. firewall template (firewall_post.ut diff): one validator, manual min /8 and /16
fw_sec = section('hp_diff /etc/homeproxy/scripts/firewall_post.ut',
                 ['hp_diff /etc/homeproxy/scripts/generate_client.uc'])
fw_added = added_lines(fw_sec)
assert 'if (bits < minbits || bits > ((fam === 6) ? 128 : 32))' in fw_added, 'firewall width guard missing'
assert 'v4: hp_cidr_list(hp_manual_txt, 4, 8)' in fw_added and 'v6: hp_cidr_list(hp_manual_txt, 6, 16)' in fw_added, 'firewall manual width guard missing'
assert 'bits < 1' not in fw_added, 'firewall must not fall back to /0-only rejection'
# 2. core generator (generate_client.uc diff): manual-cn-ip parse skips
#    over-broad BEFORE collecting, never warn-and-accept
gen_sec = section('hp_diff /etc/homeproxy/scripts/generate_client.uc',
                  ['hp_diff /etc/homeproxy/scripts/homeproxy.uc'])
gen_added = added_lines(gen_sec)
mb = gen_added[gen_added.index('function hp_cn_manual_cidr_list()'):
               gen_added.index('hp_cn_manual_cache = res;')]
assert WIDTH in mb, 'generator manual-cn-ip width guard missing'
assert mb.index(WIDTH) < mb.index('push(res, line)'), \
    'generator width guard must run before manual CIDRs are collected'
assert 'continue' in mb[mb.index(WIDTH):mb.index('push(res, line)')], \
    'generator over-broad manual CIDR must be skipped with continue'
assert 'accepted and bypasses' not in gen_added, 'generator must not accept over-broad manual CIDRs'
assert 'bits < 1' not in mb, 'generator must not fall back to /0-only rejection'
# core safety net + Muse split + AI core probe switch
assert 'HP_CN_CORE_FALLBACK_V1' in gen_added and 'HP_CN_CORE_FALLBACK_V3' in gen_added and 'HP_MUSE_SPLIT_V2' in gen_added and 'HP_AI_CORE_PROBE_V1' in gen_added
assert 'const hp_fb_at = length(config.route.rules);' in gen_added, 'core fallback must be placed at the end (after all app/customsite rules)'
assert '/[\\s,;]+/' not in gen_added, 'musl regex: \\s inside [] is the letter s'
# 3. customsite ip_cidr (same generator diff, own block)
cs = gen_added[gen_added.index("cs_type === 'ip_cidr'"):]
cs = cs[:cs.index('push(cs_set[cs_type]')]
assert 'cs_bits < ((index(cs_value' in cs and '? 16 : 8)' in cs and 'continue' in cs, \
    'customsite ip_cidr width guard missing'
# 4. fail-closed blackhole payload: awk filters keep only /8+ v4, /16+ v6
bh = section('hp_put /etc/homeproxy/scripts/hp_blackhole.sh',
             ['hp_put /etc/homeproxy/scripts/hp_deferred_restart.sh'])
assert '$2+0>=8' in bh and '$2+0>=16' in bh, 'blackhole width guard missing'
assert 'HP_BLACKHOLE_FW4_V2' in bh and 'echo "table ' not in bh, 'blackhole must be fw4 table-scoped (no nested table)'
# 5. cn-ip updater: live manual refresh rejects, custom merge drops over-broad
assert 'rejected over-broad manual IPv%d CIDR' in cn_update, 'updater manual width guard missing'
assert 'bits < ((family == 4) ? 8 : 16)' in cn_update
assert 'minbits' in cn_update and 'p[2] + 0 < minbits' in cn_update, 'updater custom width guard missing'
assert 'broad manual IPv%d CIDR accepted' not in cn_update
assert 'CIDR accepted' not in cn_update
assert 'IPv4 </8, IPv6 </16' in manual

# Firewall diff: China return precedes forced-proxy source rules (all modes)
fw = layer[layer.index('hp_diff /etc/homeproxy/scripts/firewall_post.ut'):]
fw = fw[:fw.index('hp_diff /etc/homeproxy/scripts/generate_client.uc')]
assert 'homeproxy_mainland_addr_v4' in fw and 'homeproxy_mainland_addr_v6' in fw
# empty/missing china lists -> empty set, no trim(readfile) crash
assert 'HP_CN_SET_SAFE_V2' in fw and 'hp_cn_lists.v6' in fw and 'hp_cn_lists.v4' in fw
assert 'HP_NFT_ORDER_V3' in fw and 'fib daddr type local counter return' in fw and 'ct direction reply counter return' in fw
added = '\n'.join(l for l in fw.splitlines() if l.startswith('+'))
assert "split(trim(readfile(resources_dir + '/china_ip6.txt'))" not in added
assert "split(trim(readfile(resources_dir + '/china_ip4.txt'))" not in added

# Muse: 22 deduped domains, independent pool, muse.ai probe
m = re.search(r"_muse_domains='([a-z0-9.\- ]+)'", layer)
doms = m.group(1).split()
assert len(doms) == 22 and len(set(doms)) == 22, doms
assert 'hp_own_pool=1' in layer and 'HP_MUSE_PROBE_V1' in layer
assert "delete o.urls; o.url = 'https://muse.ai/'" in layer
# Generic AI: dual-address probe retained
assert 'HP_AI_DUAL_PROBE_V1' in layer and 'HP_AI_MUSE_PROBE_V1' in layer
assert "o.urls = [ AI_PROBE_SECONDARY, 'https://muse.ai/' ];" in layer
assert 'https://gemini.google.com/app' in layer and 'https://chatgpt.com/' in layer
print('PASS cn-direct-first, manual width guards, empty v6 set, Muse-only probe isolation, generic AI Gemini + Arena + Muse')
