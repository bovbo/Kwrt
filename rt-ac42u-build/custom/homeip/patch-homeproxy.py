#!/usr/bin/env python3
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
generator = root / "etc/homeproxy/scripts/generate_client.uc"
rpc_file = root / "usr/share/rpcd/ucode/luci.homeproxy"
menu_file = root / "usr/share/luci/menu.d/luci-app-homeproxy.json"

for path in (generator, rpc_file, menu_file):
    if not path.is_file():
        raise SystemExit("HomeIP integration: missing " + str(path))

src = generator.read_text(encoding="utf-8")
marker = """function generate_endpoint(node) {
	if (type(node) !== 'object' || isEmpty(node))
		return null;
"""
insert = """function generate_endpoint(node) {
	if (type(node) !== 'object' || isEmpty(node))
		return null;

	/* HP_HOMEIP_OPENVPN_V1: a VPNGate profile is stored as a complete
	   Hiddify openvpn-client endpoint. Keep credentials and certificate paths
	   out of UCI list output; only the profile file is read by the generator. */
	if (node.type === 'openvpn-client' && node.homeip_managed === '1') {
		const raw = !isEmpty(node.homeip_config_path) ? readfile(node.homeip_config_path) : null;
		if (isEmpty(raw)) {
			warn('homeproxy: HomeIP OpenVPN profile is missing for ' + node['.name'] + '.\\\\n');
			return null;
		}
		let homeipEndpoint;
		try {
			homeipEndpoint = json(raw);
		} catch (e) {
			warn('homeproxy: HomeIP OpenVPN profile is invalid for ' + node['.name'] + '.\\\\n');
			return null;
		}
		homeipEndpoint.tag = node_out_tag(node['.name']);
		homeipEndpoint.detour = (uci.get(uciconfig, ucimain, 'hp_homeip_warp') !== '0') ?
			'homeip-warp' : 'direct-out';
		return homeipEndpoint;
	}
"""
if src.count(marker) != 1:
    raise SystemExit("HomeIP integration: generate_endpoint marker count is not 1")
src = src.replace(marker, insert, 1)

endpoint_marker = "config.endpoints = [];\n"
warp_code = """config.endpoints = [];

/* HP_HOMEIP_WARP_V1: one native Hiddify WARP/MASQUE endpoint is shared by
   all imported VPNGate OpenVPN endpoints. No separate usque binary or proxy
   process is installed. Detour keeps the WARP registration outside HomeProxy. */
let hp_homeip_has_nodes = false;
uci.foreach(uciconfig, ucinode, (cfg) => {
	if (cfg.type === 'openvpn-client' && cfg.homeip_managed === '1')
		hp_homeip_has_nodes = true;
});
if (hp_homeip_has_nodes && uci.get(uciconfig, ucimain, 'hp_homeip_warp') !== '0')
	push(config.endpoints, {
		type: 'warp',
		tag: 'homeip-warp',
		mode: 'masque',
		detour: 'direct-out',
		masque: {
			enabled: true,
			vhttp: 'h2'
		}
	});
"""
if src.count(endpoint_marker) != 1:
    raise SystemExit("HomeIP integration: endpoint init marker count is not 1")
src = src.replace(endpoint_marker, warp_code, 1)

src, count_main = src.replace(
    "if (main_node_cfg.type === 'wireguard') {",
    "if (main_node_cfg.type === 'wireguard' || (main_node_cfg.type === 'openvpn-client' && main_node_cfg.homeip_managed === '1')) {"
), src.count("if (main_node_cfg.type === 'wireguard') {")
src, count_group = src.replace(
    "if (group_node.type === 'wireguard') {",
    "if (group_node.type === 'wireguard' || (group_node.type === 'openvpn-client' && group_node.homeip_managed === '1')) {"
), src.count("if (group_node.type === 'wireguard') {")
src, count_extra = src.replace(
    "if (cfg.type === 'wireguard')\n\t\tpush(config.endpoints, generate_endpoint(cfg));",
    "if (cfg.type === 'wireguard' || (cfg.type === 'openvpn-client' && cfg.homeip_managed === '1'))\n\t\tpush(config.endpoints, generate_endpoint(cfg));"
), src.count("if (cfg.type === 'wireguard')\n\t\tpush(config.endpoints, generate_endpoint(cfg));")
if count_main != 1 or count_group != 1 or count_extra != 1:
    raise SystemExit("HomeIP integration: endpoint dispatch markers changed: %s %s %s" % (count_main, count_group, count_extra))
generator.write_text(src, encoding="utf-8")

rpc = rpc_file.read_text(encoding="utf-8")
rpc_marker = "return { 'luci.homeproxy': methods };"
rpc_add = """
/* HP_HOMEIP_RPC_V1: HomeIP is a one-shot helper; it is never a resident daemon. */
function runHomeIP(args) {
	const command = '/usr/bin/homeip ' + args.map((arg) => shellquote(String(arg))).join(' ');
	const fd = popen(command);
	if (!fd)
		return { ok: false, error: '无法启动 HomeIP 路由端程序' };
	let output = fd.read('all');
	fd.close();
	try {
		return json(output);
	} catch (e) {
		return { ok: false, error: trim(output) || 'HomeIP 返回了无效结果' };
	}
}

methods.homeip_state = {
	call: function() { return runHomeIP(['status']); }
};
methods.homeip_nodes = {
	call: function() { return runHomeIP(['list']); }
};
methods.homeip_refresh = {
	call: function() { return runHomeIP(['fetch']); }
};
methods.homeip_import = {
	args: { limit: 'limit', ip: 'ip' },
	call: function(req) {
		let limit = int(req.args?.limit) || 5;
		if (limit < 1 || limit > 8)
			return { ok: false, error: '导入数量只能为 1 到 8 台' };
		const ip = trim(req.args?.ip || '');
		if (length(ip) && !match(ip, /^([0-9]{1,3}\\\\.){3}[0-9]{1,3}$/))
			return { ok: false, error: 'IPv4 地址格式无效' };
		return runHomeIP(length(ip) ? ['import', '--limit', String(limit), '--ip', ip] : ['import', '--limit', String(limit)]);
	}
};
methods.homeip_warp = {
	args: { enabled: 'enabled' },
	call: function(req) {
		return runHomeIP(['warp', req.args?.enabled ? 'on' : 'off']);
	}
};
methods.homeip_activate = {
	call: function() { return runHomeIP(['activate']); }
};
methods.homeip_restore = {
	call: function() { return runHomeIP(['restore']); }
};
methods.homeip_remove = {
	call: function() { return runHomeIP(['remove']); }
};

"""
if rpc.count(rpc_marker) != 1:
    raise SystemExit("HomeIP integration: rpc return marker count is not 1")
rpc = rpc.replace(rpc_marker, rpc_add + rpc_marker, 1)
rpc_file.write_text(rpc, encoding="utf-8")

menu = json.loads(menu_file.read_text(encoding="utf-8"))
menu["admin/services/homeproxy/homeip"] = {
    "title": "VPNGate HomeIP",
    "order": 12,
    "action": {"type": "view", "path": "homeproxy/homeip"}
}
menu_file.write_text(json.dumps(menu, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

for path, marker in (
    (generator, "HP_HOMEIP_OPENVPN_V1"),
    (generator, "HP_HOMEIP_WARP_V1"),
    (rpc_file, "HP_HOMEIP_RPC_V1")
):
    if marker not in path.read_text(encoding="utf-8"):
        raise SystemExit("HomeIP integration: marker verification failed: " + marker)
print("HomeIP HomeProxy patch: OK")
