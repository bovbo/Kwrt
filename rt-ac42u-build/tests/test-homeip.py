#!/usr/bin/env python3
"""HomeIP independent OpenVPN/TUN/SOCKS5 multi-tunnel integration checks."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hp_layer

root = Path(__file__).resolve().parents[1]
src = root / "custom" / "homeip"
rows = {p: (k, m, a, b) for k, m, p, a, b in hp_layer.manifest()}

for path in [
    "/etc/init.d/homeip",
    "/usr/libexec/homeip/homeip.sh",
    "/usr/libexec/homeip/homeip.uc",
    "/usr/share/luci/menu.d/luci-app-homeip.json",
    "/usr/share/rpcd/acl.d/luci-app-homeip.json",
    "/usr/share/rpcd/ucode/luci.homeip",
    "/www/luci-static/resources/view/homeip/homeip.js",
]:
    assert path in rows and rows[path][0] == "new", path

init = hp_layer.payload("/etc/init.d/homeip")
legacy_sh = hp_layer.payload("/usr/libexec/homeip/homeip.sh")
legacy_uc = hp_layer.payload("/usr/libexec/homeip/homeip.uc")
menu = hp_layer.payload("/usr/share/luci/menu.d/luci-app-homeip.json")
acl = hp_layer.payload("/usr/share/rpcd/acl.d/luci-app-homeip.json")
rpc = hp_layer.payload("/usr/share/rpcd/ucode/luci.homeip")
view = hp_layer.payload("/www/luci-static/resources/view/homeip/homeip.js")

assert "/usr/bin/homeipd" in init and "/usr/bin/usque" in init
assert "-max-tunnels 3" in init and "rm -rf /tmp/homeip" in init
assert "homeipd" in legacy_sh and "exit 1" in legacy_sh
assert "legacy parser disabled" in legacy_uc
assert "admin/services/homeproxy/homeip" in menu and '"path": "homeip/homeip"' in menu
for method in ("status", "nodes", "refresh_nodes", "connect", "disconnect"):
    assert method in acl and method in rpc and method in view
assert "127.0.0.1:18089/api/" in rpc
assert "OpenVPN/TUN" in view and "SOCKS5" in view and "10888–10890" in view
assert "主 URLTest" in view and "自定义路由模式" in view

daemon = (src / "homeipd.go").read_text()
openvpn = (src / "openvpn.go").read_text()
nodes = (src / "nodes.go").read_text()
homeproxy = (src / "homeproxy.go").read_text()
tests = (src / "homeip_test.go").read_text()
build_homeip = (src / "build-homeip.sh").read_text()
go_mod = (src / "go.mod").read_text()

assert "const maxHomeIPTunnels = 3" in daemon
assert "func tunnelConfigForSlot" in daemon
for token in ('hip%d', "base.Table + slot", "base.Mark + slot", "base.Priority + slot", "base.SocksPort + slot"):
    assert token in daemon
assert "startWarp" in daemon and "fetchNodesViaWarp" in daemon
assert "SO_MARK" in openvpn and "route-nopull" in openvpn
assert "remote %s %d tcp-client" in openvpn and "proto tcp-client" in openvpn
assert "Every VPNGate endpoint is reached through the shared verified WARP SOCKS" in openvpn
assert "vpnGateSources" in nodes and 'https://' in nodes and 'http://' not in nodes
assert "main_urltest_nodes" in homeproxy and "routing_node" in homeproxy and "homeip_vpngate_group" in homeproxy
assert "TestFetchNodesRejectsDirectTransport" in tests
assert "TestBuildOpenVPNConfigUsesAllowlist" in tests
assert "TestStopSOCKSClosesAcceptedConnections" in tests
assert "TestTunnelConfigSlotsAreIsolated" in tests
assert "TestStatusReportsOnlyConnectedTunnelsAsConnected" in tests
assert "go 1.27.5" in go_mod and "GOARCH=arm GOARM=7" in build_homeip and "CGO_ENABLED=0" in build_homeip
build_script = (root / "build.sh").read_text()
assert "build-homeip.sh" in build_script
assert "2d68f449d38b52d661cf94b31c687e8aacbae1b0" in build_script
assert "openvpn-openssl" in build_script and "homeip-build/stage/usr/bin/homeipd" in build_script
assert "homeip-build/stage/usr/bin/usque" in build_script
assert r"p.write_text(', '.join(deps) + '\n')" in build_script

diff = hp_layer.diff("/etc/homeproxy/scripts/generate_client.uc")
assert "if (!length(detour_tag))" in diff and "拒绝直连注入家宽节点" in diff
assert "ep.detour = detour_tag" in diff and "else delete ep.detour" not in diff
assert hp_layer.text().count("lee-20261230.36") == 3
print("PASS HomeIP 0.2.1: 3 isolated OpenVPN/TUN + policy route + SOCKS5, WARP-only transport, HomeProxy integration")
