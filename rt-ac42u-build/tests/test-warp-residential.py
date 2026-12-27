#!/usr/bin/env python3
"""Static regression checks for the WARP residential auto-exit / carrier patches.

Pins the review fixes:
- ⚡ 自动住宅出口 takes only residential landings (kind 0), sorted, first 24;
  datacenter landings never enter the auto group; 🏠 落地选择 keeps all landings.
- 🚀 节点选择 / ⚡ 自动选择 take every carrier (no hp_tunnel_cap truncation),
  only exact-duplicate dedupe and CN exit exclusion; other groups keep hp_ep_cap.
- hp_warp_landing defaults ON (rewrites AI group + main exit when auto main),
  and hp_warp_landing=0 keeps the original AI group and main exit.
- Carriers come from every subscription that has landings; the dead all_fronts
  fallback is replaced by an endpoint-carrier fallback.
- Landing renames rewrite dialer-proxy / group member references.
- WireGuard single-peer and peers branches agree on allowed-ips fallback and
  persistent-keepalive.
- land_tags are deduplicated.
"""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer  # noqa: E402


def added(path):
    return '\n'.join(l[1:] for l in hp_layer.diff(path).splitlines() if l.startswith('+'))


gen = added('/etc/homeproxy/scripts/generate_client.uc')
upd = added('/etc/homeproxy/scripts/update_subscriptions.uc')

# --- carriers: uncapped helper only dedupes and excludes CN exits ---
assert 'function hp_ep_carriers(list, where)' in gen, 'missing hp_ep_carriers'
fn = gen[gen.index('function hp_ep_carriers(list, where)'):]
fn = fn[:fn.index("if (main_node === 'urltest')")]
assert 'hp_ep_cap_max' not in fn, 'carrier helper must not use hp_tunnel_cap'
assert 'hp_tun_rank' not in fn, 'carrier helper must not drop bad/unmeasured carriers'
assert 'hp_tun_key' in fn and 'seen_key[key]' in fn, 'carrier helper must dedupe exact duplicates'
assert 'hp_tun_cn_label' in fn and "hc.s === 'cn'" in fn, 'carrier helper must exclude CN exits'
assert 'seen_key[key] = true' in fn and 'push(out, id)' in fn
# other groups keep the capped path
assert "main_urltest_nodes = hp_ep_cap(main_urltest_nodes, '主节点自动测速组')" in gen
assert "main_fallback_nodes = hp_ep_cap(main_fallback_nodes, '主节点故障转移组')" in gen
assert "main_balancer_nodes = hp_ep_cap(main_balancer_nodes, '主节点负载均衡组')" in gen
assert 'hp_ep_cap(raw_c' not in gen, 'WARP carrier group must not be capped by hp_ep_cap'

# --- carrier collection: same dominant landing subscription + endpoint fallback ---
car = gen[gen.index('HP_WARP_CARRIER_ALL_V1: 载体与落地必须同订阅'):gen.index('if (length(hp_warp_carrier_tag)) {')]
assert 'const wgh = hp_warp_landings[0].gh' not in gen, 'must not use only the first landing subscription'
assert 'gh_cnt[x.gh] = (gh_cnt[x.gh] || 0) + 1' in car
assert 'if (gh_cnt[x.gh] > gh_cnt[wgh]) wgh = x.gh' in car
assert 'hp_warp_landings = filter(hp_warp_landings, (x) => x.gh === wgh)' in car
assert 'let raw_c = gh_eps[wgh] || [];' in car
assert 'for (let gh in keys(gh_eps)) raw_c = [ ...raw_c, ...gh_eps[gh] ]' in car
assert 'hp_ep_carriers(raw_c' in car
assert 'for (let id in all_fronts)' not in car, 'dead all_fronts fallback must be gone'
assert 'gh_fronts[gh]' not in car, 'regular front nodes are not carriers'

# --- fixed 24 residential landings in auto group; manual selector keeps all ---
land = gen[gen.index('let land_tags = [], res_tags = [], seen_land = {};'):gen.index("if (length(keys(hp_chain_meta)))")]
assert 'seen_land[t]' in land and 'seen_land[t] = true' in land, 'land_tags must be deduplicated'
assert 'if (x.kind === 0) push(res_tags, t)' in land, 'residential filter missing'
assert 'let n_res_all = length(res_tags);' in land
assert 'if (n_res_all > 24)' in land and 'for (let j = 0; j < 24; j++) push(cut, res_tags[j])' in land
assert 'outbounds: res_tags' in land, 'auto group must take residential tags only'
assert 'if (length(res_tags)) {' in land
auto_at = land.index("hp_warp_land_auto_tag = hp_uniq_out_tag('⚡ 自动住宅出口')")
assert land.index('if (length(res_tags)) {') < auto_at, 'no auto group when no residential landing'
sel = land[land.index("hp_warp_landing_tag = hp_uniq_out_tag('🏠 落地选择')"):]
assert 'for (let t in land_tags) push(mem, t)' in sel, 'manual selector must keep all landings'
assert 'default: length(hp_warp_land_auto_tag) ? hp_warp_land_auto_tag : hp_warp_carrier_tag' in sel
assert 'push(mem, hp_warp_carrier_tag)' in sel

# --- opt-in restored to default ON, hp_warp_landing=0 turns it off ---
assert "const hp_warp_landing_on = (uci.get(uciconfig, 'config', 'hp_warp_landing') !== '0');" in land
ai = land[land.index('if (length(hp_warp_land_auto_tag) && hp_warp_landing_on &&'):land.index("hp_ep_cap_log(sprintf('WARP 落地选择")]
assert "r.outbound === 'app-ai_noncn-out'" in ai and 'hp_warp_land_auto_tag' in ai
assert "else if (!hp_warp_landing_on)" in land
main_blk = land[land.index('const hp_main_auto'):]
assert 'hp_main_auto && length(hp_warp_land_auto_tag) && hp_warp_landing_on && config.route' in main_blk
assert 'config.route.final = hp_warp_landing_tag' in main_blk

# --- landing rename keeps references intact ---
assert 'let seq = {}, hp_rename = {};' in upd
assert "const old_name = x.orig;" in upd and 'hp_rename[old_name] = x.p.name' in upd
assert "p['dialer-proxy'] = hp_rename[dp]" in upd
assert 'g.proxies[j] = hp_rename[m]' in upd

# --- WireGuard single-peer and peers branches agree ---
assert upd.count('persistent_keepalive_interval') >= 2, 'persistent-keepalive missing in a WG branch'
assert upd.count("(type(al) === 'array' && length(al)) ? al : [ '0.0.0.0/0', '::/0' ]") >= 2, \
    'empty allowed-ips must fall back in both WG branches'
assert "int(p['persistent-keepalive'] || 0)" in upd, 'single-peer persistent-keepalive dropped'
assert "int(cp['persistent-keepalive'] || p['persistent-keepalive'] || 0)" in upd

# --- no-endpoint config stays identical to pristine upstream ---
assert 'if (config.endpoints && isEmpty(config.endpoints))' in gen
assert 'config.endpoints = null;' in gen

print('PASS WARP residential auto-exit / carrier-group static checks')
