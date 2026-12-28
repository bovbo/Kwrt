#!/usr/bin/env python3
"""WARP selector regression (lee 2026-12-27): carriers full (AWG/H2/H3 not
squeezed out by hp_tunnel_cap), auto residential exit fixed at 24 residential
landings, datacenter landings manual-only, landing default-on (lee restored opt-in). Static checks on
the layer-embedded generate_client.uc diff."""
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
layer = (ROOT / 'custom/homeproxy-ui-layer.sh').read_text(encoding='utf-8')
a = layer.index('hp_diff /etc/homeproxy/scripts/generate_client.uc')
b = layer.index('hp_diff /etc/homeproxy/scripts/homeproxy.uc', a + 1)
added = '\n'.join(l[1:] for l in layer[a:b].splitlines() if l.startswith('+'))

# carriers: full mode only at the WARP carrier call site; other groups keep cap
assert "hp_ep_cap(raw_c, 'WARP 节点选择（WARP 载体）', true)" in added
assert added.count(', true)') >= 1 and 'function hp_ep_cap(list, where, full)' in added
assert 'const max = (full || hp_scan_all || !hp_ep_cap_max)' in added
assert 'const allow = full || hp_scan_all' in added
for capped in ("hp_ep_cap(main_urltest_nodes, '主节点自动测速组')",
               "hp_ep_cap(main_fallback_nodes, '主节点故障转移组')",
               "hp_ep_cap(main_balancer_nodes, '主节点负载均衡组')",
               "hp_ep_cap(hp_vnl_raw(list), '分流规则节点组')"):
    assert capped in added, capped
# dedup + CN exclusion stay in front of the full path
assert 'if (seen_key[key])' in added and 'hp_tun_cn_label(cfg.label)' in added

# auto exit: residential only, first 24 after sort; manual selector keeps all
assert 'if (x.kind === 0)' in added
# .24 homeip 占位后自动组总量仍 ≤24（hp_auto_cap = 24 - 家宽数）
assert 'length(auto_tags) < hp_auto_cap' in added and '24 - length(hp_homeip_eps)' in added
assert 'outbounds: auto_tags' in added
assert 'outbounds: land_tags' not in added
assert 'for (let t in land_tags) push(mem, t);' in added
assert 'res_total > length(auto_tags)' in added  # truncation log

# lee 2026-12-27: opt-in restored to default-on; explicit 0 disables
assert "hp_warp_landing') !== '0'" in added
assert "hp_warp_landing') === '1'" not in added
assert 'hp_warp_on && length(auto_tags)' in added
assert 'hp_warp_on && hp_main_auto' in added

# lee 2026-12-27 23:09: relay removed, detour = selector, auto residential resident
assert 'HP_OVPN_RELAY_V1' not in layer and 'hp-ovr-in-' not in layer and 'hp_ovpn_relay' not in layer
assert 'OpenVPN本机中转' not in layer and 'hp_ovpn_front_exclude' not in layer
assert 'it.detour = hp_warp_carrier_tag' in added
assert 'it.detour = hp_warp_auto_tag' not in added
assert 'index(resident_tags, it.tag) >= 0) it.on_demand = false' in added
u = layer.index('hp_diff /etc/homeproxy/scripts/update_subscriptions.uc')
uadded = '\n'.join(l[1:] for l in layer[u:].splitlines() if l.startswith('+'))
assert "type: 'tls_crypt_v2'" in uadded
assert 'ep.ping_interval' in uadded and 'ep.ping_restart' in uadded


# merged from rules test-warp-residential (lee 2026-12-28): rename refs, WG
# branches agree, nil identity, hp_chain ping/tls-crypt-v2, ping fallback
assert 'renamed[x.orig] = x.p.name' in uadded and 'renamed[hp_cy_s(m)]' in uadded
assert 'hp_cy_peer' in uadded and uadded.count('persistent_keepalive_interval') >= 1  # unified peer builder
assert 'config.endpoints = null' in added
assert ": 10) + 's'" in uadded and ": 60) + 's'" in uadded  # ping fallback, not hardcoded override
hc = layer[layer.index('hp_put /etc/homeproxy/scripts/hp_chain_sub.uc'):]
hc = hc[:hc.index('\n__HP_EOF__')]
assert hc.count("type: 'tls_crypt_v2'") == 2, 'hp_chain both paths need tls-crypt-v2'
assert "'tls-crypt-v2': 'tls_crypt_v2'" in hc and 'tls-crypt-v2|tls-crypt' in hc
assert hc.count('ep.ping_interval') == 2 and hc.count('ep.ping_restart') == 2
assert 'on_demand: false' not in hc, 'hp_chain landings stay on-demand; only auto group resident'
assert layer.count('lee-20261227.28') >= 3
assert 'HP_CRITICAL_PROBE_V1' in layer
assert layer.count('HP_WARP_SETTINGS_UI_V18') == 4 and layer.count('hp-warp-settings') >= 4 and 'lee-20261227.11' not in layer
# lee 2026-12-28 health gate: fallback[auto residential, carrier selector],
# residential priority kept (not urltest-mixed), AI + landing default via gate
assert "type: 'fallback', tag: hp_warp_gate_tag" in added
assert 'outbounds: [ hp_warp_land_auto_tag, hp_warp_carrier_tag ]' in added
assert 'blacklist_timeout' not in added, 'core 6.2.1 rejects blacklist_timeout (AI gate Invalid on device)'
assert 'HP_WARP_LANDING_UI' in layer and 'hp_residential_health.sh.disabled-by-layer' in layer
assert "interval: '30m', tolerance: 50, idle_timeout: '30m'" in added
assert 'HP_AI_GATE_V1' in added and "hp_uniq_out_tag('🏠 AI 住宅优先出口')" in added
assert "outbounds: [ hp_warp_land_auto_tag, 'app-ai_noncn-out' ]" in added, 'AI gate must fall back to lee designated AI group, not carrier'
assert 'r.outbound = hp_ai_gate_tag' in added
assert "delete emitted_tags['app-ai_noncn-out']" not in added, 'AI group must not be deleted'
assert 'default: length(auto_tags) ? hp_warp_gate_tag' in added
# probe stagger + probe DNS direct to main-dns
assert 'HP_PROBE_STAGGER_V1' in added and '45 + (hp_uti_h % 26)' in added
assert 'HP_PROBE_DNS_V2' in added and "'www.gstatic.com'" in added
assert "push_dns_group('probe-dns', [ '8.8.8.8', '1.1.1.1' ], 'tcp', hp_warp_carrier_tag, 'ipv4_only')" in added
assert 'query_type: [28, 64, 65], action: \'reject\'' in added
assert "hp_probe_srv = 'main-dns'" in added, 'no carrier selector must fall back to main-dns, no dangling probe-dns'

assert "hp_warp_cc" in added and "'JP,KR'" in added
assert 'index(hp_warp_cc, r.cc) >= 0' in added
assert 'hp_warp_cc' in layer and '住宅自动出口优先国家' in layer
assert layer.count("replace('display:none;','')") == 6  # 住宅开关/国家/载体上限/常驻数两份 payload 不得隐藏
# lee 2026-12-28 arena.ai -> Muse AI dedicated group (residential exit CF-blocked)
assert "hp_muse_domains = [ 'muse.ai', 'arena.ai' ]" in added
assert 'HP_AI_DOMAINS_V5' in added
assert "if (!hp_muse_out && hp_ai_domains_out" in added, 'arena AI fallback only without Muse group'
assert "domain_suffix: [ 'arena.ai' ]" in added
print('PASS test-warp-selector')

# lee 2026-12-28 smooth: carrier cap 24 protocol round-robin, resident 8
assert 'HP_WARP_CARRIER_CAP_V1' in added and "hp_warp_carrier_cap" in added
assert 'outbounds: auto_car_tags' in added and 'buckets[pr][round].t' in added
assert 'HP_WARP_RESIDENT_V1' in added and "hp_warp_resident" in added
assert 'hp_warp_carrier_cap' in layer and '载体自动组上限' in layer
assert 'hp_warp_resident' in layer and '住宅常驻数' in layer

# lee 2026-12-28 .19 load cut + warp settings card-wrap visibility
assert layer.count('HP_WARP_SETTINGS_UI_V19') == 4
assert ': 12;' in added and 'hp_res_cap' in added and ': 24;' in added and 'const hp_front_iv = 60;' in added
assert added.count("idle_timeout: '30m'") >= 5
print('PASS .19 assertions')

# lee 2026-12-28 .20 emit-slim: endpoints only auto-picked + selected + resident
assert added.count('HP_WARP_EMIT_SLIM_V1') == 2
assert 'index(auto_car_tags, m.t) < 0 && !hp_sel' in added
assert 'index(resident_tags, y.t) >= 0 || hp_sel' in added
assert 'const t = ensure_node_emitted(id);' not in added.split('HP_WARP_EMIT_SLIM_V1')[0].split('car_all_tags')[-1]
print('PASS .20 emit-slim assertions')

# lee 2026-12-28 .21 gate shape: health gates stay fallback 2-member,
# never expanded by shared probe; sizes carrier12/auto24/landing24
assert 'HP_GATE_NO_SHARED_PROBE_V1' in added
assert 't == hp_warp_gate_tag' in added and 't == hp_ai_gate_tag' in added
assert "hp_ai_gate_tag = ''," in added or "hp_ai_gate_tag = ''" in added
assert "['住宅常驻数（默认 24" in layer and "'hp_warp_resident','24'" in layer
assert "['载体自动组上限（默认 12" in layer
print('PASS .21 gate assertions')

# lee 2026-12-28 .22: gate tags declared at top level (fix ucode undeclared variable)
assert '\nlet hp_warp_gate_tag = \'\', hp_ai_gate_tag = \'\';' in added
assert "let hp_warp_carrier_tag = '', hp_warp_auto_tag = '', hp_warp_landing_tag = '', hp_warp_land_auto_tag = '';" in added
print('PASS .22 gate scope assertions')

# lee 2026-12-29 .26 tunnel total hard cap
assert 'HP_TUNNEL_TOTAL_CAP_V1' in added and 'hp_tunnel_total_cap' in added and ': 36;' in added
assert 'hp_tunnel_total_cap' in layer and '同时运行隧道总数硬上限' in layer
assert layer.count('hp_tunnel_total_cap') >= 4
print('PASS .26 tunnel total cap assertions')
