  # HP_MASQUE_SUPPORT: WARP MASQUE client nodes. hiddify-core is built with_masque, but HomeProxy
  # could neither read MASQUE subscriptions (Xray JSON outbounds / masque:// links) nor generate
  # them. Nodes become type "masque" and are emitted as hiddify `warp` endpoints in mode masque
  # with the subscription's enrolled device (same mapping as hiddify's ray2sing).
  cat > "$WORK/masque-patch.uc" <<'__HP_MASQUE_PATCH__'
'use strict';
import { readfile, writefile } from 'fs';

const W = ARGV[0];
function die(msg) { warn('masque-patch: ' + msg + '\n'); exit(1); }
function count(s, a) { return length(split(s, a)) - 1; }
function snip(name) {
	const t = readfile(W + '/' + name);
	if (t == null) die('missing snippet ' + name);
	return t;
}
/* edits: [ anchor, text, mode ] ; mode = before | after | replace */
function patch(file, marker, edits) {
	const p = W + '/' + file;
	let s = readfile(p);
	if (s == null) die('cannot read ' + file);
	if (index(s, marker) >= 0) { print(file + ': already patched\n'); return; }
	for (let e in edits) {
		const n = count(s, e[0]);
		if (n != 1) die(file + ': anchor found ' + n + 'x: ' + substr(e[0], 0, 70));
		let rep = e[1];
		if (e[2] === 'before') rep = e[1] + e[0];
		else if (e[2] === 'after') rep = e[0] + e[1];
		s = join(rep, split(s, e[0]));
	}
	if (index(s, marker) < 0) die(file + ': marker missing after patch');
	writefile(p, s);
	print(file + ': patched\n');
}

patch('update_subscriptions.uc', 'HP_MASQUE_SUPPORT', [
	[ 'function parse_uri(uri) {\n', snip('masque-sub-helpers.txt'), 'before' ],
	[ "\tif (type(uri) === 'string' && match(trim(uri), /^ss:\\/\\//i))\n", snip('masque-sub-dispatch.txt'), 'before' ],
	[ "\t\t\t\tif (type(parsed.servers) === 'array')\n\t\t\t\t\tnodes = parsed.servers;\n",
	  "\t\t\t\telse if (type(parsed.outbounds) === 'array')\n\t\t\t\t\tnodes = hp_xray_outbound_nodes(parsed.outbounds);\n", 'after' ],
	[ '|socks4a?|socks5h?|http|https):', '|socks4a?|socks5h?|http|https|masque):', 'replace' ]
]);

patch('generate_client.uc', 'HP_MASQUE_SUPPORT', [
	[ 'function generate_endpoint(node) {\n', snip('masque-gen-endpoint.txt'), 'before' ],
	[ 'function generate_endpoint(node) {\n',
	  "function generate_endpoint(node) {\n\tif (type(node) === 'object' && node.type === 'masque')\n\t\treturn hp_masque_endpoint(node);\n", 'replace' ],
	[ "if (main_node_cfg.type === 'wireguard') {", "if (main_node_cfg.type === 'wireguard' || main_node_cfg.type === 'masque') {", 'replace' ],
	[ "if (group_node.type === 'wireguard') {", "if (group_node.type === 'wireguard' || group_node.type === 'masque') {", 'replace' ],
	[ "if (cfg.type === 'wireguard')\n", "if (cfg.type === 'wireguard' || cfg.type === 'masque')\n", 'replace' ]
]);

patch('node.js', 'masque_private_key', [
	[ "o.value('wireguard',_('WireGuard'));", "o.value('masque','WARP MASQUE');", 'after' ],
	[ "o=s.option(form.Flag,'multiplex',_('Multiplex'));", snip('masque-node-ui.txt'), 'before' ]
]);
__HP_MASQUE_PATCH__

  cat > "$WORK/masque-sub-helpers.txt" <<'__HP_MASQUE_SUB_HELPERS__'
/* HP_MASQUE_SUPPORT: WARP MASQUE nodes from Xray JSON outbounds and masque:// links. */
function hp_masque_key(v) {
	return isEmpty(v) ? null : replace(trim(v), / /g, '+');
}

function hp_masque_addrs(list, cfg) {
	if (type(list) !== 'array')
		list = split(list || '', /[ ,]+/);
	for (let a in list) {
		a = trim(split(trim(a || ''), '/')[0] || '');
		if (!length(a))
			continue;
		if (index(a, ':') >= 0) {
			if (!cfg.masque_ipv6)
				cfg.masque_ipv6 = a;
		} else if (!cfg.masque_ipv4)
			cfg.masque_ipv4 = a;
	}
}

function hp_masque_vhttp(v) {
	v = lc(v || '');
	return (v in [ 'h2', 'h3', 'auto' ]) ? v : null;
}

function hp_parse_masque_xray(o) {
	const s = o.settings || {}, ss = o.streamSettings || {};
	const ms = ss.masqueSettings || {};
	const w = ms.warp || ms;
	const t = ss.tlsSettings || {};
	const alpn = (type(t.alpn) === 'array') ? t.alpn[0] : t.alpn;
	const cfg = {
		label: o.tag,
		type: 'masque',
		address: s.address,
		port: s.port ? sprintf('%d', s.port) : '443',
		masque_private_key: hp_masque_key(w.privateKey || w.private_key),
		masque_peer_public_key: hp_masque_key(w.publicKey || w.peerPublicKey || w.endpoint_public_key),
		masque_sni: t.serverName || null,
		masque_vhttp: hp_masque_vhttp(alpn),
		masque_insecure: (t.allowInsecure === true) ? '1' : null,
		masque_mtu: (w.mtu || ms.mtu) ? sprintf('%d', w.mtu || ms.mtu) : null
	};
	hp_masque_addrs(w.address, cfg);
	return cfg;
}

/*
 * masque://<key>@host:port?transport=h3&address=...           (MahsaNG)
 * masque://host:port?privateKey=&publicKey=&ip=&sni=           (most converters)
 * masque://<device id>?key=&peer=&addr=&addr6=&endpoint=&sni=  (hiddify)
 */
function hp_parse_masque_uri(link) {
	let body = substr(link, 9), label = null, query = '', key = null;
	let i = index(body, '#');
	if (i >= 0) { label = urldecode(substr(body, i + 1)); body = substr(body, 0, i); }
	i = index(body, '?');
	if (i >= 0) { query = substr(body, i + 1); body = substr(body, 0, i); }
	body = replace(body, /\/+$/, '');
	i = rindex(body, '@');
	if (i > 0) { key = urldecode(substr(body, 0, i)); body = substr(body, i + 1); }
	const p = {};
	for (let kv in split(query, '&')) {
		if (!length(kv))
			continue;
		const e = index(kv, '=');
		p[e >= 0 ? substr(kv, 0, e) : kv] = (e >= 0) ? urldecode(substr(kv, e + 1)) : '';
	}
	const one = (...names) => { for (let n in names) if (!isEmpty(p[n])) return p[n]; return null; };

	let host = body, port = '443', m;
	if ((m = match(body, /^\[([^\]]+)\](:([0-9]+))?$/)) || (m = match(body, /^([^:]+)(:([0-9]+))?$/))) {
		host = m[1];
		if (m[3]) port = m[3];
	}
	const endpoint = one('endpoint', 'endpoint6');
	if (endpoint && (!key || !match(host, /[.:]/))) {
		if ((m = match(endpoint, /^\[([^\]]+)\](:([0-9]+))?$/)) || (m = match(endpoint, /^([^:]+)(:([0-9]+))?$/)) || (m = [ null, endpoint, null, null ])) {
			host = m[1];
			port = m[3] || '443';
		}
	}
	const transport = one('transport', 'vhttp');
	const cfg = {
		label: label ? replace(label, /\+/g, ' ') : null,
		type: 'masque',
		address: host,
		port: port,
		masque_private_key: hp_masque_key(key || one('privateKey', 'private_key', 'key')),
		masque_peer_public_key: hp_masque_key(one('publicKey', 'peer', 'public_key', 'endpoint_public_key')),
		masque_sni: one('sni', 'server_name', 'masque_sni'),
		masque_vhttp: hp_masque_vhttp(transport || ((p.h2 === '1' || p.h2 === 'true') ? 'h2' : null)),
		masque_insecure: (p.insecure === '1' || p.insecure === 'true') ? '1' : null,
		masque_mtu: one('mtu')
	};
	hp_masque_addrs(one('addr', 'ipv4') || '', cfg);
	hp_masque_addrs(one('addr6', 'ipv6_addr') || '', cfg);
	hp_masque_addrs(one('address', 'ip') || '', cfg);
	return cfg;
}

function hp_masque_finish(cfg) {
	if (isEmpty(cfg))
		return null;
	if (!core_features.with_masque) {
		log(sprintf('Skipping unsupported %s node: %s.', 'masque', cfg.label || cfg.address || 'NULL'));
		log(sprintf('Please rebuild hiddify-core with %s support!', 'MASQUE'));
		return null;
	}
	if (cfg.address)
		cfg.address = replace(cfg.address, /\[|\]/g, '');
	if (isEmpty(cfg.masque_private_key) ||
	    (!validation('host', cfg.address) && !validation('ip6addr', cfg.address)) || !validation('port', cfg.port)) {
		log(sprintf('Skipping invalid %s node: %s.', 'masque', cfg.label || 'NULL'));
		return null;
	}
	if (!cfg.masque_ipv4 && !cfg.masque_ipv6)
		cfg.masque_ipv4 = '172.16.0.2';
	if (!cfg.label)
		cfg.label = (validation('ip6addr', cfg.address) ? `[${cfg.address}]` : cfg.address) + ':' + cfg.port;
	return cfg;
}

function hp_xray_outbound_nodes(outbounds) {
	const nodes = [], skipped = {};
	for (let o in outbounds) {
		if (type(o) !== 'object')
			continue;
		const proto = lc(o.protocol || '');
		if (proto === 'masque') {
			o.nodetype = 'xray-masque';
			push(nodes, o);
		} else if (!(proto in [ 'freedom', 'blackhole', 'dns', 'loopback' ]))
			skipped[proto || 'unknown'] = (skipped[proto || 'unknown'] || 0) + 1;
	}
	for (let k in skipped)
		log(sprintf('Xray JSON: %d %s outbound(s) not supported in Xray JSON form, skipped (use share links instead).', skipped[k], k));
	return nodes;
}

__HP_MASQUE_SUB_HELPERS__

  cat > "$WORK/masque-sub-dispatch.txt" <<'__HP_MASQUE_SUB_DISPATCH__'
	if (type(uri) === 'string' && match(trim(uri), /^masque:\/\//i))
		return hp_masque_finish(hp_parse_masque_uri(trim(uri)));
	if (type(uri) === 'object' && uri.nodetype === 'xray-masque')
		return hp_masque_finish(hp_parse_masque_xray(uri));
__HP_MASQUE_SUB_DISPATCH__

  cat > "$WORK/masque-gen-endpoint.txt" <<'__HP_MASQUE_GEN_ENDPOINT__'
/* HP_MASQUE_SUPPORT: a WARP MASQUE node is a hiddify warp endpoint in masque mode that uses the
 * node's enrolled device and endpoint; the scanner stays off so the chosen endpoint is used. */
function hp_masque_endpoint(node) {
	const v6 = (index(node.address || '', ':') >= 0);
	const ep = (v6 ? '[' + node.address + ']' : node.address) + ':' + (node.port || '443');

	return {
		type: 'warp',
		tag: node_out_tag(node['.name']),
		unique_identifier: 'hp-' + node['.name'],
		mode: 'masque',
		mtu: strToInt(node.masque_mtu) || 1280,
		masque: {
			enabled: true,
			vhttp: node.masque_vhttp || null,
			server_name: node.masque_sni || null,
			use_ipv6: v6 ? true : null,
			tls: (node.masque_insecure === '1') ? { insecure: true } : null,
			device: {
				private_key: node.masque_private_key,
				endpoint_public_key: node.masque_peer_public_key || null,
				ipv4: node.masque_ipv4 || (node.masque_ipv6 ? null : '172.16.0.2'),
				ipv6: node.masque_ipv6 || null,
				endpoint_v4: v6 ? null : ep,
				endpoint_v6: v6 ? ep : null
			}
		}
	};
}

__HP_MASQUE_GEN_ENDPOINT__

  cat > "$WORK/masque-node-ui.txt" <<'__HP_MASQUE_NODE_UI__'
o=s.option(form.Value,'masque_private_key','设备私钥','WARP 设备的 ECDSA 私钥（base64，即 Xray 配置里的 privateKey）。');o.password=true;o.depends('type','masque');o.rmempty=false;o.modalonly=true;o=s.option(form.Value,'masque_peer_public_key','端点公钥','即 Xray 配置里的 publicKey；留空则使用 Cloudflare MASQUE 端点的默认公钥。');o.depends('type','masque');o.modalonly=true;o=s.option(form.Value,'masque_ipv4','隧道 IPv4');o.datatype='ip4addr';o.placeholder='172.16.0.2';o.depends('type','masque');o.modalonly=true;o=s.option(form.Value,'masque_ipv6','隧道 IPv6');o.datatype='ip6addr';o.depends('type','masque');o.modalonly=true;o=s.option(form.Value,'masque_sni','TLS SNI');o.placeholder='consumer-masque.cloudflareclient.com';o.depends('type','masque');o.modalonly=true;o=s.option(form.ListValue,'masque_vhttp','HTTP 版本');o.value('','自动（HTTP/3 优先，失败回落 HTTP/2）');o.value('h3','HTTP/3');o.value('h2','HTTP/2');o.depends('type','masque');o.modalonly=true;o=s.option(form.Value,'masque_mtu','MTU');o.datatype='range(1280,9000)';o.placeholder='1280';o.depends('type','masque');o.modalonly=true;o=s.option(form.Flag,'masque_insecure','跳过证书校验');o.depends('type','masque');o.modalonly=true;
__HP_MASQUE_NODE_UI__

  if command -v ucode >/dev/null 2>&1; then
    ucode "$WORK/masque-patch.uc" "$WORK" || fail 'MASQUE 支持补丁锚点不匹配；未提交任何文件'
    for f in update_subscriptions.uc generate_client.uc; do
      if ! ucode -L "$WORK" -c -o "$WORK/$f.masque.ucb" "$WORK/$f" >"$WORK/masque-preflight.log" 2>&1; then
        cat "$WORK/masque-preflight.log" >&2
        fail "$f 加入 MASQUE 支持后 ucode 编译预检失败；未提交任何文件"
      fi
      rm -f "$WORK/$f.masque.ucb" "$WORK/masque-preflight.log"
    done
  else
    fail '缺少 ucode，无法应用 MASQUE 支持补丁'
  fi
  grep -Fq 'HP_MASQUE_SUPPORT' "$WORK/update_subscriptions.uc" || fail 'MASQUE 订阅解析未进入更新器'
  grep -Fq 'hp_masque_endpoint' "$WORK/generate_client.uc" || fail 'MASQUE 端点未进入生成器'
  grep -Fq 'masque_private_key' "$WORK/node.js" || fail 'MASQUE 节点类型未进入节点页面'

