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
assert "if (hp_bits < (hp_v6 ? 16 : 8) || hp_bits > (hp_v6 ? 128 : 32))" in src, "firewall template must skip over-broad manual CIDRs (IPv4 </8, IPv6 </16)"
assert "hp_bits < 1" not in src, "firewall template must not fall back to /0-only rejection"
assert "Broad prefixes (/1-/7 IPv4, /1-/15 IPv6) are valid here" not in src
assert "const bypass_cn_ip = (routing_mode === 'bypass_mainland_china')" in src
assert "uci.get(cfgname, 'config', 'bypass_china_ip') !== '0'" in src
assert "set homeproxy_mainland_addr_v4" in src
assert "set homeproxy_mainland_addr_v6" in src
assert "'/china_ip' + hp_fam + '.txt'" in src and "hp_cn_lists.v4" in src and "hp_cn_lists.v6" in src, "dual-stack China lists must load via the safe parser"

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
    start = body.find("{% if (bypass_cn_ip): %}")
    end = body.find("{% endif /* bypass_cn_ip */ %}", start)
    assert start >= 0 and end > start, f"{name}: bypass conditional missing"
    block = body[start:end]
    assert v4 in block and v6 in block, f"{name}: dual-stack return missing"
    assert "ipv6_support === '1'" in block, f"{name}: IPv6 return not guarded by IPv6 mode"
    assert body.index(proxy_endpoint_v4) < body.index(v4), f"{name}: proxy endpoint exception must stay before China bypass"
    assert body.index(local_v4) < body.index(v4), f"{name}: local destination exception must stay before China bypass"
    assert body.index(v4) < body.rindex(proxy_marker), f"{name}: China IPv4 bypass is too late"
    assert body.index(v6) < body.rindex(proxy_marker), f"{name}: China IPv6 bypass is too late"
    if name in forced_source:
        assert body.index(v4) < body.index(forced_source[name]), f"{name}: forced-proxy source policy precedes China bypass"
        assert body.index(v6) < body.index(forced_source[name]), f"{name}: forced-proxy source policy precedes China bypass"
    print(f"PASS {name}: China IPv4/IPv6 direct return before forced-proxy fallback")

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
manual_block = gsrc[gsrc.index("const hp_cn_manual_cidrs = []"):gsrc.index("rule_set_defined('manual-cn-ip')")]
assert "if (hp_bits < (hp_v6 ? 16 : 8) || hp_bits > (hp_v6 ? 128 : 32))" in manual_block, "generator manual-cn-ip must skip over-broad CIDRs (IPv4 </8, IPv6 </16)"
assert manual_block.index("hp_bits < (hp_v6 ? 16 : 8)") < manual_block.index("push(hp_cn_manual_cidrs"), "width guard must run before manual CIDRs are collected"
assert "accepted and bypasses" not in gsrc, "generator must not accept over-broad manual CIDRs"
assert "hp_bits < 1" not in manual_block, "generator must not fall back to /0-only rejection"

upd = root / "etc/homeproxy/scripts/update_resources.sh"
assert upd.is_file()
usrc = upd.read_text(encoding="utf-8")
assert "homeproxy-cn-ip-update.sh 4" in usrc
assert "homeproxy-cn-ip-update.sh 6" in usrc
print("PASS OUTPUT hooks, IPv4/IPv6 bypass precedence and core routing precedence; IPv6 stays enabled")
