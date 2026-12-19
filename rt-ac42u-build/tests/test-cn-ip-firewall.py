#!/usr/bin/env python3
"""Regression checks for dual-stack China bypass before HomeProxy interception."""
import os
import re
from pathlib import Path

root = Path(os.environ.get("HP_STAGE_DIR", ""))
assert root.is_dir(), "HP_STAGE_DIR must point to the staged HomeProxy root"
tpl = root / "etc/homeproxy/scripts/firewall_post.ut"
assert tpl.is_file(), f"missing {tpl}"
src = tpl.read_text(encoding="utf-8")

assert "const bypass_cn_ip = (routing_mode === 'bypass_mainland_china')" in src
assert "uci.get(cfgname, 'config', 'bypass_china_ip') !== '0'" in src
assert "set homeproxy_mainland_addr_v4" in src
assert "set homeproxy_mainland_addr_v6" in src
assert "china_ip4.txt" in src and "china_ip6.txt" in src

cfg_path = root / "etc/config/homeproxy"
assert cfg_path.is_file(), f"missing {cfg_path}"
cfg = cfg_path.read_text(encoding="utf-8")
assert "option routing_mode 'bypass_mainland_china'" in cfg
assert "option bypass_china_ip '1'" in cfg
assert "option ipv6_support '1'" in cfg, "factory profile must keep IPv6 enabled"

def chain_body(name):
    pattern = r"(?ms)^chain " + re.escape(name) + r" [{]" + chr(10) + r"(.*?)^[}]"
    match = re.search(pattern, src)
    assert match, f"missing firewall chain {name}"
    return match.group(1)

v4 = "ip daddr @homeproxy_mainland_addr_v4 counter return"
v6 = "ip6 daddr @homeproxy_mainland_addr_v6 counter return"
next_proxy = {
    "homeproxy_redirect": "counter goto homeproxy_redirect_proxy_port",
    "homeproxy_mangle_prerouting": "counter goto homeproxy_mangle_tproxy_port",
    "homeproxy_mangle_output": "counter goto homeproxy_mangle_mark",
    "homeproxy_mangle_tun": "counter goto homeproxy_mangle_tun_mark",
}
for name, proxy_marker in next_proxy.items():
    body = chain_body(name)
    start = body.find("{% if (bypass_cn_ip): %}")
    end = body.find("{% endif /* bypass_cn_ip */ %}", start)
    assert start >= 0 and end > start, f"{name}: bypass conditional missing"
    block = body[start:end]
    assert v4 in block and v6 in block, f"{name}: dual-stack return missing"
    assert "ipv6_support === '1'" in block, f"{name}: IPv6 return not guarded by IPv6 mode"
    assert body.index(v4) < body.rindex(proxy_marker), f"{name}: IPv4 bypass is too late"
    assert body.index(v6) < body.rindex(proxy_marker), f"{name}: IPv6 bypass is too late"
    print(f"PASS {name}: China IPv4/IPv6 returns before proxy interception")

assert "chain homeproxy_output_redir" in src and "jump homeproxy_redirect" in src
assert "chain mangle_output" in src and "jump homeproxy_mangle_output" in src
assert "jump homeproxy_mangle_tun" in src
upd = root / "etc/homeproxy/scripts/update_resources.sh"
assert upd.is_file()
usrc = upd.read_text(encoding="utf-8")
assert "homeproxy-cn-ip-update.sh 4" in usrc
assert "homeproxy-cn-ip-update.sh 6" in usrc
print("PASS OUTPUT hooks and daily IPv4/IPv6 CIDR update wiring; IPv6 stays enabled")
