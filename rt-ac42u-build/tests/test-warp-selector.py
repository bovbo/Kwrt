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
assert 'length(auto_tags) < 24' in added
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
assert 'index(auto_tags, it.tag) >= 0) it.on_demand = false' in added
u = layer.index('hp_diff /etc/homeproxy/scripts/update_subscriptions.uc')
uadded = '\n'.join(l[1:] for l in layer[u:].splitlines() if l.startswith('+'))
assert "type: 'tls_crypt_v2'" in uadded
assert 'ep.ping_interval' in uadded and 'ep.ping_restart' in uadded

print('PASS test-warp-selector')
