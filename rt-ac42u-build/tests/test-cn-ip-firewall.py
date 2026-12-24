#!/usr/bin/env python3
"""Regression checks for dual-stack China bypass and core route precedence."""
import os
import re
from pathlib import Path

root = Path(os.environ.get("HP_STAGE_DIR", ""))
assert root.is_dir(), "HP_STAGE_DIR must point to the staged HomeProxy root"
tpl = root / "etc/homeproxy/scripts/firewall_post.ut"
assert tpl.is_file(), f"missing {tpl}"
src = tpl.read_text(encoding="utf-8")

assert "HP_CN_IP_RULE_PRIORITY_V2" in src, "firewall direct-return priority marker missing"
assert "HP_CN_IP_MANUAL_V3" in src, "manual CIDR policy version marker missing"
# HP_CN_SET_SAFE_V2: one validator for manual and generated lists (behaviour is
# exercised by test-nft-order.py; here only the policy constants are pinned).
assert "HP_CN_SET_SAFE_V2" in src and "if (bits < minbits || bits > ((fam === 6) ? 128 : 32))" in src
assert "v4: hp_cidr_list(hp_manual_txt, 4, 8)" in src and "v6: hp_cidr_list(hp_manual_txt, 6, 16)" in src, "firewall template must skip over-broad manual CIDRs (IPv4 </8, IPv6 </16)"
assert "hp_cidr_list(hp_read(resources_dir + '/china_ip4.txt'), 4, 8)" in src and "hp_cidr_list(hp_read(resources_dir + '/china_ip6.txt'), 6, 12)" in src
assert "hp_bits < 1" not in src, "firewall template must not fall back to /0-only rejection"
assert "Broad prefixes (/1-/7 IPv4, /1-/15 IPv6) are valid here" not in src
# HP_CN_NEVER_CORE_V1: in bypass mode mainland IPv4/IPv6 always return at the
# firewall; the legacy bypass_china_ip UCI switch no longer disables it.
assert "HP_CN_NEVER_CORE_V1" in src
assert "const bypass_cn_ip = (routing_mode === 'bypass_mainland_china');" in src
assert "const bypass_cn_ip" in src and "bypass_china_ip" not in src.split("const bypass_cn_ip", 1)[1].split("\n", 1)[0]
assert "set homeproxy_mainland_addr_v4" in src
assert "set homeproxy_mainland_addr_v6" in src
assert "hp_cn_lists.v4" in src and "hp_cn_lists.v6" in src, "dual-stack China lists must load via the safe parser"

manual = root / "etc/homeproxy/resources/china_ip_manual.txt"
assert manual.is_file() and "HP_CN_IP_MANUAL_V3" in manual.read_text(encoding="utf-8"), "manual CIDR seed missing"

cfg_path = root / "etc/config/homeproxy"
assert cfg_path.is_file(), f"missing {cfg_path}"
cfg = cfg_path.read_text(encoding="utf-8")
assert "option routing_mode 'bypass_mainland_china'" in cfg
assert "option bypass_china_ip '1'" in cfg
assert "option ipv6_support '1'" in cfg, "factory profile must keep IPv6 enabled"

def chain_body(name):
    pattern = r"(?ms)^chain " + re.escape(name) + r" {\n(.*?)^}"
    match = re.search(pattern, src)
    assert match, f"missing firewall chain {name}"
    return match.group(1)

v4 = "ip daddr @homeproxy_mainland_addr_v4 counter return"
v6 = "ip6 daddr @homeproxy_mainland_addr_v6 counter return"
proxy_endpoint_v4 = "ip daddr @homeproxy_wan_proxy_addr_v4"
local_v4 = "ip daddr @homeproxy_local_addr_v4"
next_proxy = {
    "homeproxy_redirect": "counter goto homeproxy_redirect_proxy_port",
    "homeproxy_mangle_prerouting": "counter goto homeproxy_mangle_tproxy_port",
    "homeproxy_mangle_output": "counter goto homeproxy_mangle_mark",
    "homeproxy_mangle_tun": "counter goto homeproxy_mangle_tun_mark",
}
forced_source = {
    "homeproxy_redirect": "lan_global_proxy_ipv4_ips",
    "homeproxy_mangle_prerouting": "lan_global_proxy_ipv4_ips",
    "homeproxy_mangle_tun": "lan_global_proxy_ipv4_ips",
}
for name, proxy_marker in next_proxy.items():
    body = chain_body(name)
    assert "HP_NFT_FAMILY_ORDER_V1" in body, f"{name}: family-grouped direct marker missing"
    if "@homeproxy_wan_direct_addr_v4" not in body:
        continue
    assert body.count(v4) == 1 and body.count(v6) == 1, f"{name}: direct IPv4/IPv6 return count changed"
    # Each family has its own bypass guard, and IPv6 stays guarded by ipv6_support.
    v4_at, v6_at = body.index(v4), body.index(v6)
    v4_guard = body.rfind("{% if (bypass_cn_ip): %}", 0, v4_at)
    assert v4_guard >= 0 and body.index("{% endif /* bypass_cn_ip */ %}", v4_guard) > v4_at, f"{name}: China IPv4 guard not closed around return"
    v6_guard = body.rfind("{% if (bypass_cn_ip): %}", 0, v6_at)
    assert v6_guard >= 0 and body.index("{% endif /* bypass_cn_ip */ %}", v6_guard) > v6_at, f"{name}: China IPv6 guard missing"
    v6_mode = body.rfind("{% if (ipv6_support === '1'): %}", 0, v6_at)
    assert v6_mode >= 0 and body.index("{% endif /* ipv6_support */ %}", v6_mode) > v6_at, f"{name}: IPv6 return not guarded by IPv6 mode"
    assert body.index(proxy_endpoint_v4) < body.index("@homeproxy_wan_direct_addr_v4") < v4_at, f"{name}: proxy endpoint and wan_direct IPv4 must precede China IPv4"
    assert body.index(local_v4) < v4_at, f"{name}: local destination exception must stay before China bypass"
    # HP_NFT_FAMILY_ORDER_V1: explicit direct IPv4 is grouped before explicit direct IPv6.
    assert body.index("@homeproxy_wan_direct_addr_v4") < body.index("@homeproxy_wan_direct_addr_v6") < v6_at, f"{name}: IPv4 direct block must precede IPv6 direct block"
    assert v4_at < body.index("@homeproxy_wan_direct_addr_v6"), f"{name}: China IPv4 must be in the IPv4 block"
    assert v4_at < v6_at, f"{name}: IPv4 direct block must precede IPv6 direct block"
    assert v6_at < body.rindex(proxy_marker), f"{name}: China IPv6 bypass is too late; divert follows direct rules"
    if name in forced_source:
        assert v4_at < body.index(forced_source[name]), f"{name}: forced-proxy source policy precedes China bypass"
        assert v6_at < body.index(forced_source[name]), f"{name}: forced-proxy source policy precedes China bypass"
    if name == "homeproxy_mangle_tun":
        assert "array_to_nftarr(control_info.wan_direct_ipv4_ips)" not in body and "array_to_nftarr(control_info.wan_direct_ipv6_ips)" not in body, "TUN must use wan_direct sets, not inline lists"
        assert "@homeproxy_wan_direct_addr_v4" in body and "@homeproxy_wan_direct_addr_v6" in body
    print(f"PASS {name}: IPv4 direct block before IPv6 direct block; China IPv4/IPv6 return before forced-proxy fallback")

assert "chain homeproxy_output_redir" in src and "jump homeproxy_redirect" in src
assert "chain mangle_output" in src and "jump homeproxy_mangle_output" in src
assert "jump homeproxy_mangle_tun" in src

generator = root / "etc/homeproxy/scripts/generate_client.uc"
assert generator.is_file(), f"missing {generator}"
gsrc = generator.read_text(encoding="utf-8")
assert "HP_CN_ROUTE_ORDER_V2" in gsrc, "core China route priority marker missing"
force_dst = gsrc.index("ip_cidr: force_dst")
china_direct = gsrc.index("rule_set: hp_cn_direct_rule_sets", force_dst)
force_mac = gsrc.index("source_mac_address: force_mac", china_direct)
force_src = gsrc.index("source_ip_cidr: force_src", force_mac)
assert force_dst < china_direct < force_mac < force_src, "China direct must precede forced source-MAC/IP proxy routes"
assert gsrc.index("rule_set: 'proxy-domain'") < china_direct, "explicit proxy domain policy must retain priority"
manual_block = gsrc[gsrc.index("function hp_cn_manual_cidr_list()"):gsrc.index("hp_cn_manual_cache = res;")]
assert "if (bits < (v6 ? 16 : 8) || bits > (v6 ? 128 : 32))" in manual_block, "generator manual-cn-ip must skip over-broad CIDRs (IPv4 </8, IPv6 </16)"
assert manual_block.index("bits < (v6 ? 16 : 8)") < manual_block.index("push(res, line)"), "width guard must run before manual CIDRs are collected"
assert gsrc.index("function hp_cn_manual_cidr_list()") < gsrc.index("const hp_cn_manual_cidrs = hp_cn_manual_cidr_list();"), "ucode functions are not hoisted"
# HP_CN_NEVER_CORE_V1: the core generator also ignores the legacy switch.
assert "HP_CN_NEVER_CORE_V1" in gsrc
assert "const bypass_china_ip = (routing_mode === 'bypass_mainland_china');" in gsrc
# HP_CN_CORE_FALLBACK_V2: leaked mainland IPv4 goes direct via the IPv4-only
# fzxb-cn4/manual-v4 sets; mainland IPv6 is never direct-out from the core.
assert "HP_CN_CORE_FALLBACK_V1" in gsrc and "HP_CN_CORE_FALLBACK_V2" in gsrc and "HP_CN_CORE_FALLBACK_V3" in gsrc
assert "rule_set_defined('geoip-cn')" not in gsrc
fb = gsrc[gsrc.index("HP_CN_CORE_FALLBACK_V1"):gsrc.index("HP_CN_CORE_FALLBACK_V1 HP_CN_CORE_FALLBACK_V2 end")]
assert "splice(config.route.rules, hp_fb_at, 0, hp_fb_rule)" in fb, "core fallback must append after app/customsite rules"
assert "'fzxb-cn4'" in fb and "manual-cn-ip-v4" in fb and "geoip-cn" not in fb, "IPv6 China CIDRs must not be sent direct-out by the core fallback"
assert "filter(hp_cn_manual_cidr_list(), (c) => index(c, ':') < 0)" in fb, "core fallback manual CIDRs must be IPv4-only"
assert "accepted and bypasses" not in gsrc, "generator must not accept over-broad manual CIDRs"
assert "bits < 1" not in manual_block, "generator must not fall back to /0-only rejection"

upd = root / "etc/homeproxy/scripts/update_resources.sh"
assert upd.is_file()
usrc = upd.read_text(encoding="utf-8")
assert "homeproxy-cn-ip-update.sh 4" in usrc
assert "homeproxy-cn-ip-update.sh 6" in usrc
print("PASS OUTPUT hooks, IPv4/IPv6 bypass precedence and core routing precedence; IPv6 stays enabled")
