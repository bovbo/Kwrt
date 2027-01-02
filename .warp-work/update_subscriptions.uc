#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2023 ImmortalWrt.org
 */

'use strict';

import { md5 } from 'digest';
import { open } from 'fs';
import { connect } from 'ubus';
import { cursor } from 'uci';

import { urldecode, urlencode } from 'luci.http';

import {
	wGETResult, decodeBase64Str, getTime, isEmpty, parseURL,
	reconcileUrltestNodes, validation, executeCommand, shellQuote, HP_DIR, RUN_DIR
} from 'homeproxy';

import { apply_xhttp_extra, parse_object_node, parse_clash_yaml } from 'subscription_formats';

/* UCI config start */
const uci = cursor();

const uciconfig = 'homeproxy';
uci.load(uciconfig);

const ucimain = 'config',
      ucinode = 'node',
      ucisubscription = 'subscription';

const allow_insecure = uci.get(uciconfig, ucisubscription, 'allow_insecure') || '0',
      filter_mode = uci.get(uciconfig, ucisubscription, 'filter_nodes') || 'disabled',
      filter_keywords = uci.get(uciconfig, ucisubscription, 'filter_keywords') || [],
      packet_encoding = uci.get(uciconfig, ucisubscription, 'packet_encoding') || 'xudp',
      all_subscription_urls = uci.get(uciconfig, ucisubscription, 'subscription_url') || [],
      user_agent = uci.get(uciconfig, ucisubscription, 'user_agent'),
      via_proxy = uci.get(uciconfig, ucisubscription, 'update_via_proxy') || '0';

/* UCI config end */
let update_target = '';
try {
  const target_fd = open(`${RUN_DIR}/subscription-update-target`, 'r');
  if (target_fd) {
    update_target = trim(target_fd.read('all'));
    target_fd.close();
  }
} catch (e) { }
let subscription_urls = [];
for (let url in all_subscription_urls) {
  if (!length(update_target) || md5(replace(url, /#.*$/, '')) === update_target)
    push(subscription_urls, url);
}

/* String helper start */
function reserve_label(used, label, fallback) {
	const base = trim(label || '') || fallback;
	let candidate = base, suffix = 2;

	while (used[candidate])
		candidate = `${base} (${suffix++})`;
	used[candidate] = true;

	return candidate;
}

function filter_check(name) {
	if (isEmpty(name) || filter_mode === 'disabled' || isEmpty(filter_keywords))
		return false;

	let ret = false;
	for (let i in filter_keywords) {
		const patten = regexp(i);
		if (match(name, patten))
			ret = true;
	}
	if (filter_mode === 'whitelist')
		ret = !ret;

	return ret;
}
/* String helper end */

/* Common var start */
const node_cache = {},
      node_result = [];
const hp_manual_core = {}, hp_other_core = {}, hp_run_core = {};
let hp_has_duplicate_nodes = false;

const ubus = connect();
const core_features = ubus.call('luci.homeproxy', 'core_get_features', {}) || {};
/* Common var end */

/* Log */
system(`mkdir -p ${RUN_DIR}`);
function log(...args) {
	const logfile = open(`${RUN_DIR}/homeproxy.log`, 'a');
	logfile.write(`${getTime()} [SUBSCRIBE] ${join(' ', args)}\n`);
	logfile.close();
}

function service_action(action) {
	if (getenv('HP_DEFER_RESTART') === '1') { if (action === 'start') { const hpf = open(RUN_DIR + '/subscription-update.restart-pending', 'w'); if (hpf) { hpf.write('' + time()); hpf.close(); } } return 0; } return system([ '/etc/init.d/homeproxy', action ]);
}

/* Map an XHTTP xmux object onto the xhttp_xmux_* UCI options */
function apply_xmux(config, prefix, xmux) {
	if (!xmux)
		return;

	config[`${prefix}_max_concurrency`] = xmux.maxConcurrency || null;
	config[`${prefix}_max_connections`] = xmux.maxConnections || null;
	config[`${prefix}_c_max_reuse_times`] = xmux.cMaxReuseTimes || null;
	config[`${prefix}_h_max_request_times`] = xmux.hMaxRequestTimes || null;
	config[`${prefix}_h_max_reusable_secs`] = xmux.hMaxReusableSecs || null;
	config[`${prefix}_h_keep_alive_period`] = xmux.hKeepAlivePeriod || null;
}

/* HP_SUB_FETCH_PROXY_V1: external subscriptions are fetched through the
 * existing main proxy group (local mixed inbound), with retries. MASQUE
 * subscriptions also go through the proxy. Removing the speed-test clone
 * tunnel never meant subscription direct fetch. Localhost subscriptions
 * (virtual/local files) stay local; direct is only a last resort. */
function hp_sub_mixed_port() {
	let port = '';
	try { port = uci.get(uciconfig, 'infra', 'mixed_port') || uci.get(uciconfig, 'config', 'mixed_port') || ''; } catch (e) { port = ''; }
	port = '' + port;
	return match(port, /^[0-9]+$/) ? port : '5330';
}

function fetch_via_local_proxy(url, ua) {
	const agent = shellQuote(ua || 'Wget/1.21 (HomeProxy, like v2rayN)');
	const target = shellQuote(url);
	const port = hp_sub_mixed_port();
	let output = null;
	if (system('command -v curl >/dev/null 2>&1') === 0) {
		output = executeCommand(`curl -fsSL --connect-timeout 10 --max-time 30 -A ${agent} -x ${shellQuote('socks5h://127.0.0.1:' + port)} ${target}`);
	} else {
		output = executeCommand(`http_proxy=${shellQuote('http://127.0.0.1:' + port)} https_proxy=${shellQuote('http://127.0.0.1:' + port)} /usr/bin/wget -qO- --user-agent ${agent} --timeout=30 --tries=1 ${target}`);
	}
	if (output && output.exitcode === 0 && !output.binary && !isEmpty(output.stdout))
		return { content: trim(output.stdout), error: null };
	let detail = output ? trim(output.stderr || '') : 'proxy command unavailable';
	if (!length(detail) && output)
		detail = sprintf('proxy exit status %d', output.exitcode);
	return { content: null, error: detail || 'main proxy fetch failed' };
}

/* HP_CHAIN_LOCAL start: 订阅地址 http://127.0.0.1/hp-chain?... 不走网络，由路由器本地生成双跳订阅 */
function hp_chain_is_local(url) {
	return match(url || '', /^https?:\/\/(127\.0\.0\.1|localhost)(:[0-9]+)?\/hp-chain\/?(\?.*)?$/) ? true : false;
}

function hp_chain_local(url) {
	const m = match(url, /^https?:\/\/[^\/]+\/hp-chain\/?(\?(.*))?$/);
	const query = (m && m[2]) ? m[2] : '';
	const out = `${RUN_DIR}/hp-chain-${md5(url)}.json`;
	log('Building local chain subscription (CF front + VPNGate OpenVPN) on this router...');
	const r = executeCommand(`ucode -S ${shellQuote(HP_DIR + '/scripts/hp_chain_sub.uc')} ${shellQuote(query)} ${shellQuote(out)}`);
	for (let line in split(trim((r && r.stderr) || ''), '\n'))
		if (length(trim(line))) log(trim(line));
	if (!r || r.exitcode !== 0) {
		system(`rm -f ${shellQuote(out)}`);
		return { content: null, error: sprintf('local chain generator failed (exit %s)', r ? r.exitcode : '?') };
	}
	const fd = open(out, 'r');
	if (!fd)
		return { content: null, error: 'local chain output missing' };
	const content = trim(fd.read('all') || '');
	fd.close();
	system(`rm -f ${shellQuote(out)}`);
	return length(content) ? { content, error: null } : { content: null, error: 'local chain output empty' };
}
/* HP_CHAIN_LOCAL end */
function fetch_subscription(url, ua) {
	if (hp_chain_is_local(url)) return hp_chain_local(url);
	if (match(url || '', /^https?:\/\/(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?\//i)) {
		let local_result = { content: null, error: 'not tried' };
		for (let attempt = 1; attempt <= 3; attempt++) {
			local_result = wGETResult(url, ua, 10);
			if (!isEmpty(local_result.content))
				return local_result;
			if (attempt < 3)
				sleep(1500);
		}
		return { content: null, error: sprintf('local subscription fetch failed after 3 tries: %s', local_result.error || 'unknown error') };
	}
	let result = { content: null, error: 'not tried' };
	for (let attempt = 1; attempt <= 3; attempt++) {
		result = fetch_via_local_proxy(url, ua);
		if (!isEmpty(result.content)) {
			log('Subscription fetched through existing main proxy group.');
			return result;
		}
		if (attempt < 3) {
			log(sprintf('Main proxy fetch failed (%s); retrying through main proxy in 1.5 seconds (%d/3).', result.error || 'unknown error', attempt + 1));
			sleep(1500);
		}
	}
	const proxy_error = result.error || 'unknown error';
	log(sprintf('Main proxy fetch failed after 3 tries (%s); trying direct as last resort.', proxy_error));
	result = wGETResult(url, ua, 10);
	if (!isEmpty(result.content))
		return result;
	return { content: null, error: sprintf('main proxy: %s; direct last resort: %s', proxy_error, result.error || 'unknown error') };
}

function hp_core_value(value) {
	if (value === null)
		return '';
	if (type(value) === 'array')
		return join(',', value);
	return '' + value;
}

/* Endpoint fingerprint: credentials and transport endpoint, never the display name. */
function hp_core_key(config) {
	/* HP_MASQUE_DEDUP_SAFE_V2: conservative exact identity; never collapse different credentials or transport. */
	if (config.type === 'masque' && (length(config.masque_link || '') || length(config.masque_json || ''))) {
		let fields = [];
		for (let k in sort(keys(config))) {
			if (k === 'label' || k === 'grouphash' || substr(k, 0, 1) === '.' || substr(k, 0, 2) === '__') continue;
			let v = config[k];
			if (v === null || v === '' || (type(v) === 'array' && !length(v))) continue;
			if (k === 'masque_link') v = replace('' + v, /#.*$/, '');
			push(fields, [k, v]);
		}
		return md5(sprintf('%J', [ 'hp-masque-identity-v2', fields ]));
	}
	return md5(sprintf('%J', [
		hp_core_value(config.type), hp_core_value(config.address), hp_core_value(config.port),
		hp_core_value(config.uuid), hp_core_value(config.username), hp_core_value(config.password),
		hp_core_value(config.transport), hp_core_value(config.ws_host),
		hp_core_value(config.http_host), hp_core_value(config.httpupgrade_host),
		hp_core_value(config.xhttp_host), hp_core_value(config.ws_path),
		hp_core_value(config.http_path), hp_core_value(config.xhttp_path),
		hp_core_value(config.grpc_servicename), hp_core_value(config.tls_sni),
		hp_core_value(config.shadowsocks_encrypt_method), hp_core_value(config.shadowsocks_plugin),
		hp_core_value(config.shadowsocks_plugin_opts), hp_core_value(config.hysteria_auth_payload),
		hp_core_value(config.hysteria_obfs_password), hp_core_value(config.masque_link), hp_core_value(config.masque_json)
	]));
}
/* Decode subscription Base64 safely (URL-safe alphabet, line wraps and missing padding). */
function hp_decode_subscription_base64(source) {
	if (isEmpty(source))
		return null;

	let compact = replace(trim(source), /[\r\n\t ]+/g, '');
	if (!length(compact) || !match(compact, /^[A-Za-z0-9+/_-]*={0,2}$/))
		return null;

	try {
		return decodeBase64Str(compact);
	} catch (e) {
		return null;
	}
}

function hp_has_subscription_uri(source) {
	return match(source || '', /(^|\n)[ \t]*(masque|vless|vmess|trojan|ss|shadowsocks|hysteria|hysteria2|hy2|tuic|anytls|socks4a?|socks5h?|http|https):\/\//i) != null;
}

/* Convert a VMess JSON share object into the same UCI node shape as vmess://. */
function hp_parse_vmess_json(vmess) {
	if (type(vmess) !== 'object' || vmess.v != '2')
		return null;

	const network = vmess.net || 'tcp';
	if (network in ['kcp', 'quic']) {
		log(sprintf('Skipping unsupported VMess JSON transport: %s.', network));
		return null;
	}

	const config = {
		label: vmess.ps ? urldecode(vmess.ps) : null,
		type: 'vmess',
		address: vmess.add,
		port: '' + vmess.port,
		uuid: vmess.id,
		vmess_alterid: vmess.aid,
		vmess_encrypt: vmess.scy || 'auto',
		vmess_global_padding: '1',
		transport: (network !== 'tcp') ? network : null,
		tls: (vmess.tls === 'tls' || vmess.tls === '1') ? '1' : '0',
		tls_sni: vmess.sni || vmess.host,
		tls_alpn: vmess.alpn ? split(vmess.alpn, ',') : null,
		tls_utls: core_features.with_utls ? vmess.fp : null
	};

	switch (network) {
	case 'grpc':
		config.grpc_servicename = vmess.path;
		break;
	case 'h2':
	case 'tcp':
		if (network === 'h2' || vmess.type === 'http') {
			config.transport = 'http';
			config.http_host = vmess.host ? split(vmess.host, ',') : null;
			config.http_path = vmess.path;
		}
		break;
	case 'httpupgrade':
		config.httpupgrade_host = vmess.host;
		config.http_path = vmess.path;
		break;
	case 'ws':
		config.ws_host = vmess.host;
		config.ws_path = vmess.path;
		if (config.ws_path && match(config.ws_path, /\?ed=/)) {
			config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
			config.websocket_early_data = split(config.ws_path, '?ed=')[1];
			config.ws_path = split(config.ws_path, '?ed=')[0];
		}
		break;
	}

	return config;
}
/* HP dedicated Shadowsocks URI parser: supports SIP002, plain userinfo and legacy whole-payload Base64. */
function hp_ss_decode_component(value) {
	/* Preserve literal '+' while decoding percent escapes. */
	return urldecode(replace(value || '', /\+/g, '%2B'));
}

function hp_parse_shadowsocks_uri(uri, inherited_label) {
	let payload = substr(trim(uri), 5);
	let label = inherited_label || null;
	let query = '';

	const hash_pos = index(payload, '#');
	if (hash_pos >= 0) {
		if (!label)
			label = hp_ss_decode_component(substr(payload, hash_pos + 1));
		payload = substr(payload, 0, hash_pos);
	}

	const query_pos = index(payload, '?');
	if (query_pos >= 0) {
		query = substr(payload, query_pos + 1);
		payload = substr(payload, 0, query_pos);
	}

	let userinfo = '', authority = '';
	const at_pos = rindex(payload, '@');
	if (at_pos >= 0) {
		userinfo = substr(payload, 0, at_pos);
		authority = substr(payload, at_pos + 1);
	} else {
		/* Legacy SS URI: the complete method:password@host:port is Base64 encoded. */
		let whole = hp_decode_subscription_base64(payload);
		if (isEmpty(whole))
			whole = hp_decode_subscription_base64(hp_ss_decode_component(payload));
		if (!isEmpty(whole) && index(whole, '@') >= 0)
			return hp_parse_shadowsocks_uri('ss://' + trim(whole), label);

		log(sprintf('Skipping invalid shadowsocks URI: missing @ separator; label=%s.', label || 'unnamed'));
		return null;
	}

	/* SIP002 encodes method:password in Base64URL userinfo. */
	let credentials = null;
	if (index(userinfo, ':') < 0) {
		credentials = hp_decode_subscription_base64(userinfo);
		if (isEmpty(credentials) && match(userinfo, /%[0-9A-Fa-f]{2}/))
			credentials = hp_decode_subscription_base64(hp_ss_decode_component(userinfo));
	}
	if (isEmpty(credentials))
		credentials = hp_ss_decode_component(userinfo);

	const credential_sep = index(credentials, ':');
	if (credential_sep <= 0) {
		log(sprintf('Skipping invalid shadowsocks URI: missing method/password; label=%s.', label || 'unnamed'));
		return null;
	}

	const method = trim(substr(credentials, 0, credential_sep));
	const password = substr(credentials, credential_sep + 1);
	if (!length(method) || !length(password)) {
		log(sprintf('Skipping invalid shadowsocks URI: empty method/password; label=%s.', label || 'unnamed'));
		return null;
	}

	/* Parse host:port without URL parser userinfo restrictions (Base64 may contain / or =). */
	let hostport = match(authority, /^\[([^\]]+)\]:([0-9]+)$/);
	if (!hostport)
		hostport = match(authority, /^([^:]+):([0-9]+)$/);
	if (!hostport) {
		log(sprintf('Skipping invalid shadowsocks URI: invalid server host:port; label=%s.', label || 'unnamed'));
		return null;
	}

	const address = replace(hostport[1], /\[|\]/g, '');
	const port = hostport[2];
	if ((!validation('host', address) && !validation('ip6addr', address)) || !validation('port', port)) {
		log(sprintf('Skipping invalid shadowsocks URI: invalid server address/port %s:%s; label=%s.', address, port, label || 'unnamed'));
		return null;
	}

	let plugin = null, plugin_opts = null;
	if (query) {
		const parsed_query = parseURL('http://hp-ss.invalid/?' + query) || {};
		const params = parsed_query.searchParams || {};
		if (params.plugin) {
			const plugin_info = split(params.plugin, ';', 2);
			plugin = plugin_info[0];
			if (plugin === 'simple-obfs')
				plugin = 'obfs-local';
			plugin_opts = plugin_info[1];
		}
	}

	if (!label)
		label = (validation('ip6addr', address) ? '[' + address + ']' : address) + ':' + port;

	return {
		label,
		type: 'shadowsocks',
		address,
		port,
		shadowsocks_encrypt_method: method,
		password,
		shadowsocks_plugin: plugin,
		shadowsocks_plugin_opts: plugin_opts
	};
}
/* HP MASQUE subscription start */
const hp_mq_sub_types = {
	'masque': true, 'warp': true, 'masque-client': true,
	'openvpn-client': true, 'wireguard': true, 'awg': true, 'amneziawg': true,
	'vless': true, 'vmess': true, 'trojan': true, 'shadowsocks': true,
	'hysteria2': true, 'hysteria': true, 'tuic': true, 'anytls': true,
	'socks': true, 'http': true
};
function hp_masque_from_link(link) {
	let name = '';
	const h = index(link, '#');
	if (h >= 0) name = urldecode(replace(substr(link, h + 1), /\+/g, ' '));
	let body = split(split(substr(link, 9), '#')[0], '?')[0];
	const at = rindex(body, '@');
	if (at >= 0) body = substr(body, at + 1);
	body = replace(body, /\/+$/, '');
	let m = match(body, /^\[([^\]]+)\](:([0-9]+))?$/) || match(body, /^([^:\/]+)(:([0-9]+))?$/);
	return {
		label: length(name) ? name : (m ? m[1] : 'MASQUE'),
		type: 'masque',
		address: m ? m[1] : null,
		port: (m && m[3]) ? m[3] : '443',
		masque_link: link
	};
}
function hp_masque_from_object(o) {
	let c = {};
	for (let k in o)
		if (k !== 'nodetype' && k !== 'hp_label' && k !== 'hp_landing_cc') c[k] = o[k];
	const dev = (type(c.masque) === 'object' && type(c.masque.device) === 'object') ? c.masque.device :
		((type(c.device) === 'object') ? c.device : {});
	let addr = c.server, port = c.server_port;
	if (!addr && type(c.remotes) === 'array' && length(c.remotes)) {
		const rm = match('' + c.remotes[0], /^\[?([^\]]*?)\]?:([0-9]+)$/);
		if (rm) { addr = rm[1]; port = rm[2]; }
		else addr = '' + c.remotes[0];
	}
	if (!addr) {
		const e = dev.endpoint_v4 || dev.endpoint_v6 || '';
		const m = match(e, /^\[?([^\]]*?)\]?:([0-9]+)$/);
		if (m) { addr = m[1]; port = m[2]; }
		else if (length(e)) addr = e;
	}
	/* HP_WARP_AWG_PEERS_V1: sing-box wireguard / awg 端点把服务器写在 peers 里 */
	if (!addr && type(c.peers) === 'array' && type(c.peers[0]) === 'object') {
		addr = c.peers[0].address;
		if (c.peers[0].port) port = c.peers[0].port;
	}
	return {
		label: o.hp_label || c.tag || 'MASQUE',
		type: 'masque',
		address: addr || null,
		port: port ? ('' + port) : '443',
		masque_json: sprintf('%J', c)
	};
}
/* Xray 格式的 MASQUE 出站 → 等价 masque:// 链接（生成配置时再转成 hiddify-core 的 warp/masque） */
function hp_mq_from_xray(o) {
	if (type(o) !== 'object' || o.protocol !== 'masque') return null;
	const st = (type(o.settings) === 'object') ? o.settings : {};
	const ss = (type(o.streamSettings) === 'object') ? o.streamSettings : {};
	const ms = (type(ss.masqueSettings) === 'object') ? ss.masqueSettings : {};
	const w = (type(ms.warp) === 'object') ? ms.warp : ms;
	const tls = (type(ss.tlsSettings) === 'object') ? ss.tlsSettings : {};
	let host = st.address || st.server || '', port = st.port || st.server_port || 443;
	if (type(st.servers) === 'array' && type(st.servers[0]) === 'object') {
		host = host || st.servers[0].address;
		port = st.servers[0].port || port;
	}
	if (!length(host)) return null;
	const enc = (v) => urlencode('' + v);
	let q = [];
	const pk = w.privateKey || w.private_key || w.secretKey;
	if (length(pk)) push(q, 'privateKey=' + enc(pk));
	const pub = w.publicKey || w.public_key || w.peerPublicKey;
	if (length(pub)) push(q, 'publicKey=' + enc(pub));
	let addrs = w.address || w.addresses || w.localAddress;
	if (type(addrs) === 'string') addrs = split(addrs, ',');
	if (type(addrs) === 'array' && length(addrs)) push(q, 'ip=' + enc(join(',', addrs)));
	if (length(w.id || w.deviceId)) push(q, 'id_hint=' + enc(w.id || w.deviceId));
	if (length(w.license)) push(q, 'license=' + enc(w.license));
	let sni = tls.serverName || tls.server_name || '';
	sni = replace(sni, /^\[([^\]]+)\]\(.*\)$/, '$1');
	if (length(sni)) push(q, 'sni=' + enc(sni));
	const alpn = (type(tls.alpn) === 'array') ? tls.alpn : [];
	if (length(alpn) === 1 && (alpn[0] === 'h3' || alpn[0] === 'h2')) push(q, 'transport=' + alpn[0]);
	if (tls.allowInsecure === true || tls.insecure === true) push(q, 'insecure=1');
	if (length(tls.pinnedPeerCertificatePublicKeySha256 || tls.pinnedPeerPublicKeySha256))
		push(q, 'pin=' + enc(tls.pinnedPeerCertificatePublicKeySha256 || tls.pinnedPeerPublicKeySha256));
	if (w.mtu || ms.mtu) push(q, 'mtu=' + enc(w.mtu || ms.mtu));
	push(q, 'scanner=0');
	if (w.keepAlive || ms.keepAlive) push(q, 'keepalive=' + enc(w.keepAlive || ms.keepAlive));
	const h = (index(host, ':') >= 0 && substr(host, 0, 1) !== '[') ? ('[' + host + ']') : host;
	return 'masque://' + h + ':' + port + '?' + join('&', q) + '#' + enc(o.tag || ('MASQUE ' + host + ':' + port));
}
/* Throne / NekoBox 风格的 sing-box masque 端点（private_key/peer_public_key/http_version 写在顶层）→ masque:// 链接 */
function hp_mq_from_throne(o) {
	if (type(o) !== 'object' || o.type !== 'masque' || type(o.device) === 'object') return null;
	if (!length(o.server) || !(length(o.private_key) || length(o.peer_public_key))) return null;
	const enc = (v) => urlencode('' + v);
	let q = [];
	if (length(o.private_key)) push(q, 'privateKey=' + enc(o.private_key));
	if (length(o.peer_public_key)) push(q, 'publicKey=' + enc(o.peer_public_key));
	let addrs = o.address || o.local_address;
	if (type(addrs) === 'string') addrs = split(addrs, ',');
	if (type(addrs) === 'array' && length(addrs)) push(q, 'ip=' + enc(join(',', addrs)));
	const tls = (type(o.tls) === 'object') ? o.tls : {};
	if (length(tls.server_name)) push(q, 'sni=' + enc(tls.server_name));
	if (tls.insecure === true) push(q, 'insecure=1');
	const hv = '' + (o.http_version ?? '');
	push(q, 'transport=' + ((hv === '2' || lc(hv) === 'h2') ? 'h2' : 'h3'));
	if (o.mtu) push(q, 'mtu=' + enc(o.mtu));
	/* 订阅给的是指定 IP:端口，关掉端点扫描，保证每个节点真的走自己的端点 */
	push(q, 'scanner=0');
	if (o.udp_keepalive_period || o.keepalive) push(q, 'keepalive=' + enc(o.udp_keepalive_period || o.keepalive));
	const host = o.server, port = o.server_port || 443;
	const h = (index(host, ':') >= 0 && substr(host, 0, 1) !== '[') ? ('[' + host + ']') : host;
	return 'masque://' + h + ':' + port + '?' + join('&', q) + '#' + enc(o.tag || ('MASQUE ' + host + ':' + port));
}
/* JSON 订阅：完整配置（outbounds/endpoints）或配置数组里挑出 MASQUE/WARP 对象 */
function hp_mq_expand(parsed, nodes) {
	let out = [];
	const take = function(item, prefix) {
		const xl = hp_mq_from_xray(item) || hp_mq_from_throne(item);
		if (xl) {
			push(out, { nodetype: 'hp_masque_link', link: xl, hp_label: (length(prefix) ? prefix + ' ' : '') + (item.tag || '') });
			return true;
		}
		if (type(item) === 'object' && hp_mq_sub_types[item.type]) {
			item.nodetype = 'hp_singbox';
			if (length(prefix) && length(item.tag)) item.hp_label = prefix + ' ' + item.tag;
			else if (length(prefix)) item.hp_label = prefix;
			push(out, item);
			return true;
		}
		return false;
	};
	const from_config = function(cfg, prefix) {
		let n = 0, group_tags = {};
		if (type(cfg.outbounds) === 'array') {
			for (let g in cfg.outbounds) {
				if (type(g) === 'object' && length(g.tag) &&
				    (g.type === 'selector' || g.type === 'urltest' || g.type === 'fallback' || g.type === 'balancer'))
					group_tags[g.tag] = true;
			}
		}
		for (let list in [ cfg.outbounds, cfg.endpoints ])
			if (type(list) === 'array')
				for (let item in list) {
					if (type(item) === 'object' && length(item.detour) && group_tags[item.detour])
						item.hp_detour_group = '1';
					if (take(item, prefix)) n++;
				}
		return n;
	};
	if (type(parsed) === 'object')
		from_config(parsed, null);
	else if (type(parsed) === 'array') {
		for (let item in parsed) {
			if (type(item) !== 'object') continue;
			if (!take(item, null) && (type(item.outbounds) === 'array' || type(item.endpoints) === 'array'))
				from_config(item, item.remarks || item.tag || null);
		}
	}
	if (!length(out)) return nodes;
	let rest = [];
	for (let n in nodes)
		if (!(type(n) === 'object' && (n.nodetype === 'hp_singbox' || n.nodetype === 'hp_masque_link')))
			if (!(type(n) === 'object' && (type(n.outbounds) === 'array' || hp_mq_sub_types[n.type] || n.protocol === 'masque')))
				push(rest, n);
	for (let n in out) push(rest, n);
	return rest;
}
/* HP MASQUE subscription end */
/* HP CLASH YAML start */
/* HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（如 CFNext 家宽 /woo/sub/clash）→ HomeProxy 节点。
 * 只解析 proxies / proxy-groups 两段（外加带 & 锚点的段落）；
 * vless/vmess/trojan/ss/hysteria2/tuic 转成分享链接走原来的解析器（skip-cert-verify 另外补上），
 * masque 转 masque:// 链接（key/peer/addr/addr6/sni/mtu）走 MASQUE 链接解析（HP_CLASH_YAML_MASQUE_V1）；
 * openvpn / wireguard / socks5 / http 转成 hiddify-core 端点/出站 JSON；dialer-proxy 变成 detour（前置）。 */
function hp_cy_strip(s) {
	let q = '', n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) {
				if (q === "'" && substr(s, i + 1, 1) === "'") { i++; continue; }
				q = '';
			} else if (c === '\\' && q === '"') i++;
		} else if (c === '"' || c === "'") {
			if (i === 0 || match(substr(s, i - 1, 1), /[ \t:,\[{\-]/)) q = c;
		} else if (c === '#' && (i === 0 || match(substr(s, i - 1, 1), /[ \t]/)))
			return rtrim(substr(s, 0, i));
	}
	return rtrim(s);
}
function hp_cy_indent(s) {
	const m = match(s, /^ */);
	return length(m[0]);
}
function hp_cy_unq(s) {
	s = trim(s);
	if (substr(s, 0, 1) === '"' && substr(s, -1) === '"' && length(s) >= 2) {
		let v = null;
		try { v = json(s); } catch (e) { v = null; }
		return (type(v) === 'string') ? v : substr(s, 1, length(s) - 2);
	}
	if (substr(s, 0, 1) === "'" && substr(s, -1) === "'" && length(s) >= 2)
		return replace(substr(s, 1, length(s) - 2), "''", "'");
	return s;
}
/* 找 key 与 value 的分隔冒号（引号外，后面是空格或行尾）；没有返回 -1 */
function hp_cy_colon(s) {
	let q = '', n = length(s), depth = 0;
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') {
			if (c === q) q = '';
			else if (c === '\\' && q === '"') i++;
		} else if ((c === '"' || c === "'") && i === 0) q = c;
		else if (c === '{' || c === '[') depth++;
		else if (c === '}' || c === ']') depth--;
		else if (c === ':' && depth <= 0 && (i + 1 === n || match(substr(s, i + 1, 1), /[ \t]/)))
			return i;
	}
	return -1;
}
function hp_cy_plain(s, anchors) {
	s = trim(s);
	if (s === '' || s === '~' || s === 'null' || s === 'Null' || s === 'NULL') return null;
	if (substr(s, 0, 1) === '*') return anchors[substr(s, 1)];
	if (s === 'true' || s === 'True' || s === 'TRUE') return true;
	if (s === 'false' || s === 'False' || s === 'FALSE') return false;
	if (match(s, /^-?[0-9]+$/) && length(s) < 16) return int(s);
	if (substr(s, 0, 1) === '"' || substr(s, 0, 1) === "'") return hp_cy_unq(s);
	return s;
}
/* 行内 {a: b, c: [d, e]} / [x, y] */
function hp_cy_flow(s, anchors) {
	let pos = 0;
	const n = length(s);
	const ws = function() { while (pos < n && match(substr(s, pos, 1), /[ \t\r\n]/)) pos++; };
	let val;
	const scalar = function(stops) {
		ws();
		const c = substr(s, pos, 1);
		if (c === '"' || c === "'") {
			let st = pos++;
			while (pos < n) {
				const d = substr(s, pos, 1);
				if (d === '\\' && c === '"') { pos += 2; continue; }
				if (d === c) {
					if (c === "'" && substr(s, pos + 1, 1) === "'") { pos += 2; continue; }
					pos++;
					break;
				}
				pos++;
			}
			return hp_cy_unq(substr(s, st, pos - st));
		}
		let st = pos;
		while (pos < n) {
			const d = substr(s, pos, 1);
			if (index(stops, d) >= 0) {
				if (d !== ':' || pos + 1 >= n || match(substr(s, pos + 1, 1), /[ \t,}]/)) break;
			}
			pos++;
		}
		return hp_cy_plain(substr(s, st, pos - st), anchors);
	};
	val = function() {
		ws();
		const c = substr(s, pos, 1);
		if (c === '{') {
			pos++;
			let o = {};
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === '}') { pos++; break; }
				const k = scalar(':,}');
				ws();
				let v = null;
				if (substr(s, pos, 1) === ':') { pos++; v = val(); }
				if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
				else if (k != null) o['' + k] = v;
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === '}') { pos++; break; }
				else if (pos < n && substr(s, pos, 1) !== '}') pos++;
			}
			return o;
		}
		if (c === '[') {
			pos++;
			let a = [];
			while (pos < n) {
				ws();
				if (substr(s, pos, 1) === ']') { pos++; break; }
				push(a, val());
				ws();
				if (substr(s, pos, 1) === ',') pos++;
				else if (substr(s, pos, 1) === ']') { pos++; break; }
				else if (pos < n) pos++;
			}
			return a;
		}
		return scalar(',}]');
	};
	return val();
}
function hp_cy_balanced(s) {
	let q = '', d = 0, n = length(s);
	for (let i = 0; i < n; i++) {
		const c = substr(s, i, 1);
		if (q !== '') { if (c === q) q = ''; else if (c === '\\' && q === '"') i++; }
		else if (c === '"' || c === "'") q = c;
		else if (c === '{' || c === '[') d++;
		else if (c === '}' || c === ']') d--;
	}
	return d <= 0;
}
/* 缩进块解析器：L = 原始行数组（会就地改写列表项的 "- "），st = { i } 当前行号 */
function hp_cy_parser(L, anchors) {
	const N = length(L);
	const skip = function(st) {
		while (st.i < N) {
			const t = trim(L[st.i]);
			if (t === '' || substr(t, 0, 1) === '#' || t === '---') st.i++;
			else break;
		}
	};
	let block;
	/* 值：可能带 &锚点，可能是 | > 块、行内集合、标量，或空（下级缩进块） */
	const value = function(st, raw, ind) {
		let v = trim(raw), anc = null;
		const am = match(v, /^&([^ \t]+)[ \t]*(.*)$/);
		if (am) { anc = am[1]; v = am[2]; }
		let out;
		if (match(v, /^[|>][-+0-9]*$/)) {
			let lines = [], bi = -1;
			while (st.i < N) {
				const r = L[st.i];
				if (trim(r) === '') { push(lines, ''); st.i++; continue; }
				const ri = hp_cy_indent(r);
				if (ri <= ind) break;
				if (bi < 0) bi = ri;
				push(lines, substr(r, (ri < bi) ? ri : bi));
				st.i++;
			}
			while (length(lines) && lines[length(lines) - 1] === '') pop(lines);
			out = join(substr(v, 0, 1) === '>' ? ' ' : '\n', lines);
			if (substr(v, 0, 1) === '|' && index(v, '-') < 0) out += '\n';
		} else if (v === '') {
			skip(st);
			if (st.i < N) {
				const ni = hp_cy_indent(L[st.i]);
				const nt = ltrim(L[st.i]);
				if (ni > ind || (ni === ind && (nt === '-' || substr(nt, 0, 2) === '- ')))
					out = block(st, ni);
				else out = null;
			} else out = null;
		} else if (substr(v, 0, 1) === '{' || substr(v, 0, 1) === '[') {
			while (!hp_cy_balanced(v) && st.i < N) { v += ' ' + hp_cy_strip(trim(L[st.i])); st.i++; }
			out = hp_cy_flow(v, anchors);
		} else
			out = hp_cy_plain(v, anchors);
		if (anc) anchors[anc] = out;
		return out;
	};
	block = function(st, ind) {
		skip(st);
		if (st.i >= N) return null;
		const first = ltrim(L[st.i]);
		if (first === '-' || substr(first, 0, 2) === '- ') {
			let a = [];
			while (st.i < N) {
				skip(st);
				if (st.i >= N) break;
				const r = L[st.i], ri = hp_cy_indent(r), t = ltrim(r);
				if (ri !== ind || !(t === '-' || substr(t, 0, 2) === '- ')) break;
				const rest = substr(t, 1);
				const ci = ind + 1 + hp_cy_indent(rest);
				const content = hp_cy_strip(trim(rest));
				const fc = substr(content, 0, 1);
				if (content === '') { st.i++; push(a, value(st, '', ind)); }
				else if (fc !== '{' && fc !== '[' && fc !== '&' && fc !== '*' && hp_cy_colon(content) > 0) {
					/* "- key: v" → 把 "- " 换成空格，按内容列继续当映射解析 */
					let pad = '';
					for (let k = 0; k < ci; k++) pad += ' ';
					L[st.i] = pad + trim(rest);
					push(a, block(st, ci));
				} else { st.i++; push(a, value(st, content, ind)); }
			}
			return a;
		}
		let o = {};
		while (st.i < N) {
			skip(st);
			if (st.i >= N) break;
			const r = L[st.i], ri = hp_cy_indent(r);
			if (ri !== ind) break;
			const t = hp_cy_strip(trim(r));
			if (substr(t, 0, 2) === '- ' || t === '-') break;
			const c = hp_cy_colon(t);
			st.i++;
			if (c <= 0) continue;
			const k = hp_cy_unq(substr(t, 0, c));
			const v = value(st, substr(t, c + 1), ind);
			if (k === '<<' && type(v) === 'object') { for (let mk in v) if (!(mk in o)) o[mk] = v[mk]; }
			else o[k] = v;
		}
		return o;
	};
	return block;
}
/* 整个文档 → { proxies, groups }；只解析需要的顶层段，单段出错不影响其它段 */
function hp_cy_parse(text) {
	const L = split(replace(text, /\r/g, ''), '\n');
	const N = length(L);
	let anchors = {}, res = { proxies: [], groups: [], providers: 0 };
	let starts = [];
	for (let i = 0; i < N; i++) {
		const r = L[i];
		if (length(r) && !match(r, /^[- \t#]/) && hp_cy_colon(hp_cy_strip(r)) > 0) push(starts, i);
	}
	for (let si = 0; si < length(starts); si++) {
		const a = starts[si], b = (si + 1 < length(starts)) ? starts[si + 1] : N;
		const key = hp_cy_unq(substr(L[a], 0, hp_cy_colon(L[a])));
		if (key === 'proxy-providers') res.providers++;
		let want = (key === 'proxies' || key === 'proxy-groups');
		if (!want) {
			for (let j = a; j < b && !want; j++)
				if (match(L[j], /:[ \t]+&[^ \t]/) || match(L[j], /^[ \t]*-[ \t]+&[^ \t]/)) want = true;
		}
		if (!want) continue;
		let seg = [];
		for (let j = a; j < b; j++) push(seg, L[j]);
		try {
			const doc = hp_cy_parser(seg, anchors)({ i: 0 }, 0);
			if (type(doc) === 'object') {
				if (key === 'proxies' && type(doc.proxies) === 'array') res.proxies = doc.proxies;
				if (key === 'proxy-groups' && type(doc['proxy-groups']) === 'array') res.groups = doc['proxy-groups'];
			}
		} catch (e) {
			log(sprintf('Clash YAML: section "%s" could not be parsed (%s), skipped.', key, e));
		}
	}
	return res;
}
function hp_cy_is_yaml(body) {
	return !!match(body, /(^|\n)(proxies|proxy-groups)[ \t]*:[ \t]*(\r?\n|$)/);
}
function hp_cy_pem(v) {
	if (type(v) !== 'string') return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => trim(l)), (l) => length(l));
}
function hp_cy_s(v) { return (v == null) ? '' : ('' + v); }
function hp_cy_flag(v) { return v === true || v === 'true' || v === 1 || v === '1'; }
/* 生成分享链接需要的 query 串 */
function hp_cy_q(kv) {
	let q = [];
	for (let k in kv)
		if (kv[k] != null && hp_cy_s(kv[k]) !== '') push(q, k + '=' + urlencode(hp_cy_s(kv[k])));
	return length(q) ? ('?' + join('&', q)) : '';
}
function hp_cy_host(h) {
	h = hp_cy_s(h);
	return (index(h, ':') >= 0 && substr(h, 0, 1) !== '[') ? ('[' + h + ']') : h;
}
/* vless/vmess/trojan 共用的传输层参数 */
function hp_cy_transport(p, q) {
	const net = hp_cy_s(p.network) || 'tcp';
	q.type = net;
	if (net === 'ws') {
		const wo = (type(p['ws-opts']) === 'object') ? p['ws-opts'] : {};
		const hd = (type(wo.headers) === 'object') ? wo.headers : {};
		let path = hp_cy_s(wo.path) || '/';
		const ed = int(wo['max-early-data'] || 0);
		if (ed > 0 && index(path, '?ed=') < 0) path += '?ed=' + ed;
		q.path = path;
		q.host = hd.Host || hd.host || null;
	} else if (net === 'grpc') {
		const go = (type(p['grpc-opts']) === 'object') ? p['grpc-opts'] : {};
		q.serviceName = go['grpc-service-name'] || null;
	} else if (net === 'h2' || net === 'http') {
		const ho = (type(p['h2-opts']) === 'object') ? p['h2-opts'] : ((type(p['http-opts']) === 'object') ? p['http-opts'] : {});
		q.type = 'http';
		let host = ho.host;
		if (type(host) === 'array') host = join(',', host);
		let path = ho.path;
		if (type(path) === 'array') path = path[0];
		q.host = host || null;
		q.path = path || null;
	} else if (net === 'httpupgrade') {
		const ho = (type(p['http-upgrade-opts']) === 'object') ? p['http-upgrade-opts'] : ((type(p['ws-opts']) === 'object') ? p['ws-opts'] : {});
		const hd = (type(ho.headers) === 'object') ? ho.headers : {};
		q.path = ho.path || null;
		q.host = ho.host || hd.Host || null;
	} else if (net !== 'tcp') {
		return false;
	}
	return true;
}
function hp_cy_alpn(p) {
	return (type(p.alpn) === 'array') ? join(',', p.alpn) : (p.alpn ? hp_cy_s(p.alpn) : null);
}
/* HP_WARP_LANDING_V1: WARP.yaml Clash 订阅落地节点：国旗 + 中文国名 + 住宅/机房 + 序号 */
const HP_CY_COUNTRY_CN = {
	JP: '日本', US: '美国', KR: '韩国', TW: '台湾', HK: '香港', SG: '新加坡', GB: '英国', DE: '德国', FR: '法国',
	CA: '加拿大', AU: '澳大利亚', NL: '荷兰', RU: '俄罗斯', IN: '印度', BR: '巴西', VN: '越南', TH: '泰国',
	ID: '印度尼西亚', MY: '马来西亚', PH: '菲律宾', TR: '土耳其', IT: '意大利', ES: '西班牙', SE: '瑞典',
	CH: '瑞士', PL: '波兰', UA: '乌克兰', RO: '罗马尼亚', AR: '阿根廷', MX: '墨西哥', CL: '智利', ZA: '南非',
	KH: '柬埔寨', LA: '老挝', MN: '蒙古', KZ: '哈萨克斯坦', IR: '伊朗', IL: '以色列', AE: '阿联酋', EG: '埃及'
};
function hp_cy_flag_emoji(cc) {
	if (!match(cc || '', /^[A-Z][A-Z]$/)) return '🏳️';
	return chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 0) - 65) + chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 1) - 65);
}
/* 认旧格式 JP住宅-1 / KR机房-2 和新格式 🇯🇵 日本-住宅-1；返回 { cc, place, kind, num } 或 null */
function hp_cy_landing_info(name) {
	let cc = '', place = '', kind = '', num = 0;
	let m = match(name, /^([A-Z0-9]{2})(住宅|机房)-([1-9][0-9]*)$/);
	if (m) {
		cc = (m[1] === 'UK') ? 'GB' : m[1];
		kind = m[2];
		num = int(m[3]);
	} else {
		const b0 = ord(name, 0), b1 = ord(name, 1), b2 = ord(name, 2), b3 = ord(name, 3);
		const b4 = ord(name, 4), b5 = ord(name, 5), b6 = ord(name, 6), b7 = ord(name, 7);
		if (b0 === 0xF0 && b1 === 0x9F && b2 === 0x87 && b3 >= 0xA6 && b3 <= 0xBF &&
		    b4 === 0xF0 && b5 === 0x9F && b6 === 0x87 && b7 >= 0xA6 && b7 <= 0xBF) {
			cc = chr(65 + b3 - 0xA6) + chr(65 + b7 - 0xA6);
			const sp = index(name, ' ');
			const rest = (sp >= 0) ? substr(name, sp + 1) : '';
			const m2 = match(rest, /^(.+)-(住宅|机房)-([1-9][0-9]*)$/);
			if (m2) { place = m2[1]; kind = m2[2]; num = int(m2[3]); }
		}
	}
	if (!length(cc) || !length(kind)) return null;
	if (cc === 'UK') cc = 'GB';
	return { cc: cc, place: place || HP_CY_COUNTRY_CN[cc] || cc, kind: kind, num: num, orig: name };
}
function hp_cy_landing_cmp(a, b) {
	return (a.cc < b.cc ? -1 : (a.cc > b.cc ? 1 : 0)) ||
		((a.kind === '住宅' ? 0 : 1) - (b.kind === '住宅' ? 0 : 1)) ||
		(a.num - b.num) || (a.i - b.i);
}
/* 单个 Clash 代理 → { link } 或 { obj }；不支持返回 { skip: 原因 } */
function hp_cy_proxy(p) {
	const t = lc(hp_cy_s(p.type)), name = hp_cy_s(p.name), host = hp_cy_host(p.server), port = int(p.port || 0);
	const has_peers = (t === 'wireguard' && type(p.peers) === 'array' && length(p.peers) > 0);
	if (!length(name) || (!has_peers && !length(hp_cy_s(p.server))) || (!has_peers && (port < 1 || port > 65535)))
		return { skip: 'missing server/port' };
	const frag = '#' + urlencode(name);
	const sni = p.servername || p.sni || null;
	const insecure = hp_cy_flag(p['skip-cert-verify']);
	if (t === 'vless' || t === 'trojan') {
		let q = {};
		if (t === 'vless') q.encryption = 'none';
		const ro = (type(p['reality-opts']) === 'object') ? p['reality-opts'] : null;
		if (ro) { q.security = 'reality'; q.pbk = ro['public-key']; q.sid = ro['short-id']; }
		else q.security = (t === 'trojan' || hp_cy_flag(p.tls)) ? 'tls' : 'none';
		q.sni = sni;
		q.alpn = hp_cy_alpn(p);
		q.fp = p['client-fingerprint'] || null;
		if (t === 'vless') q.flow = p.flow || null;
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const user = (t === 'vless') ? hp_cy_s(p.uuid) : hp_cy_s(p.password);
		if (!length(user)) return { skip: 'missing uuid/password' };
		return { link: t + '://' + urlencode(user) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'vmess') {
		let q = {};
		if (!hp_cy_transport(p, q)) return { skip: 'unsupported network ' + hp_cy_s(p.network) };
		const v = {
			v: '2', ps: name, add: hp_cy_s(p.server), port: '' + port, id: hp_cy_s(p.uuid),
			aid: '' + int(p.alterId || 0), scy: hp_cy_s(p.cipher) || 'auto',
			net: q.type, type: 'none', host: q.host || '', path: q.path || q.serviceName || '',
			tls: hp_cy_flag(p.tls) ? 'tls' : '', sni: sni || '', alpn: hp_cy_alpn(p) || '',
			fp: p['client-fingerprint'] || ''
		};
		for (let k in [ 'host', 'path', 'tls', 'sni', 'alpn', 'fp' ])
			if (v[k] === '') delete v[k];
		return { link: 'vmess://' + b64enc(sprintf('%J', v)), insecure: insecure };
	}
	if (t === 'ss') {
		const method = hp_cy_s(p.cipher), pw = hp_cy_s(p.password);
		if (!length(method) || !length(pw)) return { skip: 'missing cipher/password' };
		let q = {};
		const po = (type(p['plugin-opts']) === 'object') ? p['plugin-opts'] : {};
		if (p.plugin === 'obfs')
			q.plugin = 'obfs-local;obfs=' + hp_cy_s(po.mode || 'http') + (po.host ? (';obfs-host=' + po.host) : '');
		else if (p.plugin === 'v2ray-plugin')
			q.plugin = 'v2ray-plugin;' + (hp_cy_flag(po.tls) ? 'tls;' : '') + 'mode=' + hp_cy_s(po.mode || 'websocket') +
				(po.host ? (';host=' + po.host) : '') + (po.path ? (';path=' + po.path) : '');
		else if (p.plugin) return { skip: 'unsupported ss plugin ' + p.plugin };
		const ui = replace(replace(replace(b64enc(method + ':' + pw), /=+$/, ''), /\+/g, '-'), /\//g, '_');
		return { link: 'ss://' + ui + '@' + host + ':' + port + hp_cy_q(q) + frag };
	}
	if (t === 'hysteria2' || t === 'hy2') {
		const q = { sni: sni, insecure: insecure ? '1' : null, obfs: p.obfs || null, 'obfs-password': p['obfs-password'] || null };
		return { link: 'hysteria2://' + urlencode(hp_cy_s(p.password || p.auth)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'tuic') {
		const q = { sni: sni, alpn: hp_cy_alpn(p), congestion_control: p['congestion-controller'] || null, udp_relay_mode: p['udp-relay-mode'] || null };
		return { link: 'tuic://' + urlencode(hp_cy_s(p.uuid)) + ':' + urlencode(hp_cy_s(p.password)) + '@' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	if (t === 'openvpn') {
		const ca = hp_cy_pem(p.ca);
		if (!length(ca)) return { skip: 'openvpn without ca' };
		const net = lc(hp_cy_s(p.proto || p.network || (hp_cy_flag(p.udp) ? 'udp' : 'tcp')));
		const fallback = substr(trim(hp_cy_s(p.cipher)), 0, 40) || 'AES-128-CBC';
		let ciphers = [], seen = {};
		let dc = p['data-ciphers'] || p.data_ciphers || [];
		if (type(dc) === 'string') dc = split(dc, /[:, ]+/);
		for (let c in [ ...dc, fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
			c = substr(trim(hp_cy_s(c)), 0, 40);
			if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
		}
		let tls = { certificate: ca, certificate_profile: 'legacy',
			remote_certificate_tls: (p['remote-cert-tls'] === 'server') ? 'server' : 'none' };
		const cert = hp_cy_pem(p.cert), key = hp_cy_pem(p.key), tc = hp_cy_pem(p['tls-crypt']), ta = hp_cy_pem(p['tls-auth']), tc2 = hp_cy_pem(p['tls-crypt-v2']);
		if (length(cert)) tls.client_certificate = cert;
		if (length(key)) tls.client_key = key;
		if (length(tc2)) tls.control_wrap = { type: 'tls_crypt_v2', key: tc2 };
		else if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
		else if (length(ta)) {
			tls.control_wrap = { type: 'tls_auth', key: ta };
			const kd = hp_cy_s(p['key-direction']);
			if (kd === '0') tls.control_wrap.direction = 'server';
			else if (kd === '1') tls.control_wrap.direction = 'client';
		}
		let ep = {
			type: 'openvpn-client', tag: name, mode: 'tls', network: (net === 'udp') ? 'udp' : 'tcp',
			server: hp_cy_s(p.server), server_port: port,
			on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
			data_ciphers: ciphers, data_ciphers_fallback: fallback,
			auth: substr(trim(hp_cy_s(p.auth)), 0, 24) || 'SHA1',
			tls: tls
		};
		if (length(hp_cy_s(p.username))) { ep.username = hp_cy_s(p.username); ep.password = hp_cy_s(p.password); }
		const ping = int(p.ping || 0), ping_restart = int(p['ping-restart'] || 0);
		ep.ping_interval = (ping >= 1 && ping <= 3600 ? ping : 10) + 's';
		ep.ping_restart = (ping_restart >= 1 && ping_restart <= 86400 ? ping_restart : 60) + 's';
		const hs = int(p['handshake-timeout'] || p['hand-window'] || 0);
		if (hs >= 5 && hs <= 300) ep.handshake_window = hs + 's';
		const mtu = int(p.mtu || p['tun-mtu'] || 0);
		if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
		if (p['comp-lzo'] != null) {
			const c = lc(hp_cy_s(p['comp-lzo']));
			ep.compression_lzo = (c in [ 'no', 'yes', 'adaptive', 'false', 'true' ]) ? ((c === 'false') ? 'no' : ((c === 'true') ? 'yes' : c)) : 'yes';
		}
		return { obj: ep, udp: (net === 'udp') };
	}
	if (t === 'wireguard') {
		let addr = [];
		if (p.ip) push(addr, index(hp_cy_s(p.ip), '/') >= 0 ? hp_cy_s(p.ip) : (hp_cy_s(p.ip) + '/32'));
		if (p.ipv6) push(addr, index(hp_cy_s(p.ipv6), '/') >= 0 ? hp_cy_s(p.ipv6) : (hp_cy_s(p.ipv6) + '/128'));
		if (!length(hp_cy_s(p['private-key'])) || !length(addr))
			return { skip: 'wireguard missing keys/ip' };
		/* peers 列表（WARP.yaml / AmneziaWG）与顶层 server/public-key 两种写法统一成一份 peer 构造 */
		const hp_cy_peer = function(server, port, pub, psk, allowed, reserved, keepalive) {
			if (!length(server) || port < 1 || port > 65535 || !length(pub)) return null;
			let peer = { address: server, port: port, public_key: pub,
				allowed_ips: (type(allowed) === 'array' && length(allowed)) ? allowed : [ '0.0.0.0/0', '::/0' ] };
			if (length(psk)) peer.pre_shared_key = psk;
			if (type(reserved) === 'array') peer.reserved = reserved;
			if (keepalive > 0) peer.persistent_keepalive_interval = keepalive;
			return peer;
		};
		let peers = [];
		if (has_peers) {
			for (let cp in p.peers) {
				if (type(cp) !== 'object') continue;
				const peer = hp_cy_peer(hp_cy_s(cp.server), int(cp.port || 0), hp_cy_s(cp['public-key']),
					hp_cy_s(cp['pre-shared-key']), cp['allowed-ips'], cp.reserved,
					int(cp['persistent-keepalive'] || p['persistent-keepalive'] || 0));
				if (peer) push(peers, peer);
			}
		} else {
			const peer = hp_cy_peer(hp_cy_s(p.server), port, hp_cy_s(p['public-key']),
				hp_cy_s(p['pre-shared-key']), p['allowed-ips'], p.reserved,
				int(p['persistent-keepalive'] || 0));
			if (peer) push(peers, peer);
		}
		if (!length(peers))
			return { skip: 'wireguard missing peer' };
		let ep = { type: 'wireguard', tag: name, address: addr, private_key: hp_cy_s(p['private-key']), peers: peers };
		const ao = p['amnezia-wg-option'];
		if (type(ao) === 'object' && length(keys(ao))) {
			let awg = {};
			for (let k in [ 'jc', 'jmin', 'jmax', 's1', 's2', 's3', 's4' ]) {
				const v = int(ao[k] || 0);
				if (v) awg[k] = v;
			}
			for (let k in [ 'h1', 'h2', 'h3', 'h4', 'i1', 'i2', 'i3', 'i4', 'i5' ]) {
				const v = hp_cy_s(ao[k] == null ? '' : ao[k]);
				if (length(v)) awg[k] = v;
			}
			if (length(keys(awg))) { ep.type = 'awg'; ep.awg = awg; }
		}
		if (int(p.mtu || 0) >= 576) ep.mtu = int(p.mtu);
		return { obj: ep, udp: true };
	}
	if (t === 'socks5' || t === 'http') {
		const tls = (t === 'http' && hp_cy_flag(p.tls));
		if (!length(hp_cy_s(p['dialer-proxy']))) {
			const ui = length(hp_cy_s(p.username)) ? (urlencode(hp_cy_s(p.username)) + ':' + urlencode(hp_cy_s(p.password)) + '@') : '';
			return { link: ((t === 'socks5') ? 'socks5' : (tls ? 'https' : 'http')) + '://' + ui + host + ':' + port + frag, insecure: insecure };
		}
		let o = { type: (t === 'socks5') ? 'socks' : 'http', tag: name, server: hp_cy_s(p.server), server_port: port };
		if (length(hp_cy_s(p.username))) { o.username = hp_cy_s(p.username); o.password = hp_cy_s(p.password); }
		if (tls) o.tls = { enabled: true, server_name: sni, insecure: insecure };
		return { obj: o };
	}
	/* HP_MASQUE_CLASH_IMPORT_V2: WARP MASQUE nodes only; reject incompatible modes. */
	if (t === 'masque') {
		const net = lc(hp_cy_s(p.network || 'quic'));
		if (!(net in ['quic', 'h3', 'h2'])) return { skip: 'MASQUE network unsupported: ' + net };
		if (length(hp_cy_s(p['dialer-proxy']))) return { skip: 'MASQUE dialer-proxy not supported' };
		if (p.udp === false || p.udp === 'false') return { skip: 'MASQUE udp=false cannot be represented safely' };
		const uri = hp_cy_s(p.uri);
		if (length(uri) && uri !== 'https://cloudflareaccess.com' && uri !== 'https://cloudflareaccess.com/')
			return { skip: 'MASQUE non-default URI not supported' };
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])))
			return { skip: 'MASQUE missing private-key/public-key' };
		let addr = [];
		if (length(hp_cy_s(p.ip))) push(addr, hp_cy_s(p.ip));
		if (length(hp_cy_s(p.ipv6))) push(addr, hp_cy_s(p.ipv6));
		if (!length(addr)) return { skip: 'MASQUE missing tunnel address' };
		const q = { privateKey: p['private-key'], publicKey: p['public-key'], ip: join(',', addr),
		            sni: sni, transport: net === 'h2' ? 'h2' : 'h3', scanner: '0',
		            mtu: p.mtu || null, insecure: insecure ? '1' : null };
		return { link: 'masque://' + host + ':' + port + hp_cy_q(q) + frag, insecure: insecure };
	}
	return { skip: 'unsupported type ' + t };
}
/* 转换整份订阅：返回 { config: {outbounds, endpoints}（给 hp_mq_expand）, nodes: 链接节点, stats } */
function hp_cy_convert(text, opts) {
	opts = opts || {};
	const y = hp_cy_parse(text);
	let nodes = [], outbounds = [], endpoints = [], names = {}, groups = {}, st = { links: 0, objs: 0, skipped: 0, chained: 0 };
	/* HP_WARP_LANDING_V1: 落地节点统一改名并排序（国家代码升序 → 住宅先于机房 → 序号数值升序），WARP 节点保持原顺序在前 */
	let ordered = [], landing = [], renamed = {};
	for (let i = 0; i < length(y.proxies); i++) {
		const p = y.proxies[i];
		if (type(p) !== 'object') continue;
		if (lc(hp_cy_s(p.type)) === 'openvpn') {
			const info = hp_cy_landing_info(hp_cy_s(p.name));
			if (info) { info.p = p; info.i = i; push(landing, info); continue; }
		}
		push(ordered, p);
	}
	if (length(landing)) {
		sort(landing, hp_cy_landing_cmp);
		let seq = {};
		for (let x in landing) {
			const k = x.cc + '|' + x.kind;
			seq[k] = (seq[k] || 0) + 1;
			x.p.name = hp_cy_flag_emoji(x.cc) + ' ' + x.place + '-' + x.kind + '-' + seq[k];
			renamed[x.orig] = x.p.name;
			x.p.hp_landing_cc = x.cc;
			push(ordered, x.p);
		}
		log(sprintf('Clash YAML: normalized %d landing nodes (country code -> residential before datacenter -> numeric index).', length(landing)));
		y.proxies = ordered;
	}
	/* 改名后同步策略组成员引用，否则组里引用的旧名（JP住宅-1）对不上新名 */
	for (let g in y.groups)
		if (type(g) === 'object' && type(g.proxies) === 'array')
			g.proxies = map(g.proxies, (m) => renamed[hp_cy_s(m)] || m);
	for (let g in y.groups)
		if (type(g) === 'object' && length(hp_cy_s(g.name))) groups[hp_cy_s(g.name)] = g;
	for (let p in y.proxies)
		if (type(p) === 'object' && length(hp_cy_s(p.name))) names[hp_cy_s(p.name)] = true;
	for (let p in y.proxies) {
		if (type(p) !== 'object') continue;
		const r = hp_cy_proxy(p);
		const name = hp_cy_s(p.name);
		if (r.skip) {
			log(sprintf('Clash YAML: skipping %s (%s).', name || '?', r.skip));
			st.skipped++;
			continue;
		}
		const dp = hp_cy_s(p['dialer-proxy']);
		if (r.link) {
			if (length(dp)) log(sprintf('Clash YAML: %s uses dialer-proxy %s, which share links cannot carry; imported without it.', name, dp));
			push(nodes, { nodetype: 'hp_clash_uri', link: r.link, insecure: r.insecure ? '1' : '0' });
			st.links++;
			continue;
		}
		if (length(dp)) {
			if (r.udp && !opts.udp_chain) {
				log(sprintf('Clash YAML: skipping UDP node %s behind front %s (fronts usually relay TCP only; enable it in subscription options).', name, dp));
				st.skipped++;
				continue;
			}
			r.obj.detour = dp;
			st.chained++;
		}
		if (length(hp_cy_s(p.hp_landing_cc))) r.obj.hp_landing_cc = hp_cy_s(p.hp_landing_cc);
		if (r.obj.type in [ 'openvpn-client', 'wireguard', 'awg' ]) push(endpoints, r.obj);
		else push(outbounds, r.obj);
		st.objs++;
	}
	/* dialer-proxy 指向的组：放一个同名 urltest 占位，hp_mq_expand 据此标记“前置是组”，
	 * 生成配置时 HP_CHAIN_DETOUR 用本订阅里的普通节点建「隧道前置」测速组。 */
	let used = {};
	for (let list in [ endpoints, outbounds ])
		for (let o in list)
			if (length(o.detour) && groups[o.detour]) used[o.detour] = true;
	for (let gname in used) {
		const g = groups[gname];
		let members = [];
		for (let m in (type(g.proxies) === 'array' ? g.proxies : []))
			if (names[hp_cy_s(m)]) push(members, hp_cy_s(m));
		push(outbounds, { type: 'urltest', tag: gname, outbounds: members, url: 'https://www.google.com/generate_204', interval: '30m', idle_timeout: '60m' });
	}
	return { config: { outbounds: outbounds, endpoints: endpoints }, nodes: nodes, stats: st, providers: y.providers,
		proxies: length(y.proxies), groups: length(y.groups) };
}
/* HP CLASH YAML end */
function parse_uri(uri) {
	/* HP CLASH YAML parse */
	if (type(uri) === 'object' && uri.nodetype === 'hp_clash_uri') {
		const hp_cyc = parse_uri(uri.link);
		if (hp_cyc && uri.insecure === '1' && hp_cyc.tls === '1') hp_cyc.tls_insecure = '1';
		return hp_cyc;
	}
	if (type(uri) === 'string' && match(trim(uri), /^masque:\/\//i))
		return hp_masque_from_link(trim(uri));
	if (type(uri) === 'string' && match(trim(uri), /^ss:\/\//i))
		return hp_parse_shadowsocks_uri(trim(uri));
	let config, url, params;

	if (type(uri) === 'object') {
		if (uri.nodetype === 'sip008') {
			/* https://shadowsocks.org/guide/sip008.html */
			config = {
				label: uri.remarks,
				type: 'shadowsocks',
				address: uri.server,
				port: uri.server_port,
				shadowsocks_encrypt_method: uri.method,
				password: uri.password,
				shadowsocks_plugin: uri.plugin,
				shadowsocks_plugin_opts: uri.plugin_opts
			};
		}
		else if (uri.nodetype === 'hp_singbox') {
			config = hp_masque_from_object(uri);
			if (config && length(uri.hp_landing_cc)) config.hp_landing_cc = uri.hp_landing_cc;
		}
		else if (uri.nodetype === 'hp_masque_link') {
			config = hp_masque_from_link(uri.link);
			if (length(uri.hp_label)) config.label = uri.hp_label;
		}
		else if (uri.v == '2') {
			config = hp_parse_vmess_json(uri);
		}
		else if (uri.nodetype in ['mihomo', 'singbox']) {
			config = parse_object_node(uri, core_features);
			if (!config)
				log(sprintf('Skipping unsupported node: %s.', uri.name || uri.tag || 'NULL'));
		}
} else if (type(uri) === 'string') {
		uri = split(trim(uri), '://');

		switch (uri[0]) {
		case 'anytls':
			/* https://github.com/anytls/anytls-go/blob/v0.0.8/docs/uri_scheme.md */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'anytls',
				address: url.hostname,
				port: url.port,
				password: urldecode(url.username),
				tls: '1',
				tls_sni: params.sni,
				tls_insecure: (params.insecure === '1') ? '1' : '0'
			};

			break;
		case 'http':
		case 'https':
			url = parseURL('http://' + uri[1]) || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'http',
				address: url.hostname,
				port: url.port,
				username: url.username ? urldecode(url.username) : null,
				password: url.password ? urldecode(url.password) : null,
				tls: (uri[0] === 'https') ? '1' : '0'
			};

			break;
		case 'hysteria':
			/* https://github.com/HyNetwork/hysteria/wiki/URI-Scheme */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!core_features.with_quic || (params.protocol && params.protocol !== 'udp')) {
				log(sprintf('Skipping unsupported %s node: %s.', uri[0], urldecode(url.hash) || url.hostname));
				if (!core_features.with_quic)
					log(sprintf('Please rebuild hiddify-core with %s support!', 'QUIC'));

				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'hysteria',
				address: url.hostname,
				port: url.port,
				hysteria_auth_type: params.auth ? 'string' : null,
				hysteria_auth_payload: params.auth,
				hysteria_obfs_password: params.obfsParam,
				hysteria_down_mbps: params.downmbps,
				hysteria_up_mbps: params.upmbps,
				tls: '1',
				tls_insecure: (params.insecure in ['true', '1']) ? '1' : '0',
				tls_sni: params.peer,
				tls_alpn: params.alpn
			};

			break;
		case 'hysteria2':
		case 'hy2':
			/* https://v2.hysteria.network/docs/developers/URI-Scheme/ */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!core_features.with_quic) {
				log(sprintf('Skipping unsupported %s node: %s.', uri[0], urldecode(url.hash) || url.hostname));
				log(sprintf('Please rebuild hiddify-core with %s support!', 'QUIC'));
				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'hysteria2',
				address: url.hostname,
				port: url.port,
				password: url.username ? (
					urldecode(url.username + (url.password ? (':' + url.password) : ''))
				) : null,
				hysteria_obfs_type: params.obfs,
				hysteria_obfs_password: params['obfs-password'],
				tls: '1',
				tls_insecure: (params.insecure === '1') ? '1' : '0',
				tls_sni: params.sni
			};

			break;
		case 'socks':
		case 'socks4':
		case 'socks4a':
		case 'socks5':
		case 'socks5h':
			url = parseURL('http://' + uri[1]) || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'socks',
				address: url.hostname,
				port: url.port,
				username: url.username ? urldecode(url.username) : null,
				password: url.password ? urldecode(url.password) : null,
				socks_version: (match(uri[0], /4/)) ? '4' : '5'
			};

			break;
		case 'ss':
			/* "Lovely" Shadowrocket format */
			const ss_suri = split(uri[1], '#');
			let ss_slabel = '';
			if (length(ss_suri) <= 2) {
				if (length(ss_suri) === 2)
					ss_slabel = '#' + ss_suri[1];
				if (decodeBase64Str(ss_suri[0]))
					uri[1] = decodeBase64Str(ss_suri[0]) + ss_slabel;
			}

			/* Legacy format is not supported, it should be never appeared in modern subscriptions */
			/* https://github.com/shadowsocks/shadowsocks-org/commit/78ca46cd6859a4e9475953ed34a2d301454f579e */

			/* SIP002 format https://shadowsocks.org/guide/sip002.html */
			url = parseURL('http://' + uri[1]) || {};

			let ss_userinfo = {};
			if (url.username && url.password)
				/* User info encoded with URIComponent */
				ss_userinfo = [url.username, urldecode(url.password)];
			else if (url.username)
				/* User info encoded with base64 */
				ss_userinfo = split(decodeBase64Str(urldecode(url.username)), ':', 2);

			let ss_plugin, ss_plugin_opts;
			if (url.search && url.searchParams.plugin) {
				const ss_plugin_info = split(url.searchParams.plugin, ';', 2);
				ss_plugin = ss_plugin_info[0];
				if (ss_plugin === 'simple-obfs')
					/* Fix non-standard plugin name */
					ss_plugin = 'obfs-local';
				ss_plugin_opts = ss_plugin_info[1];
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'shadowsocks',
				address: url.hostname,
				port: url.port,
				shadowsocks_encrypt_method: ss_userinfo[0],
				password: ss_userinfo[1],
				shadowsocks_plugin: ss_plugin,
				shadowsocks_plugin_opts: ss_plugin_opts
			};

			break;
		case 'trojan':
			/* https://p4gefau1t.github.io/trojan-go/developer/url/ */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'trojan',
				address: url.hostname,
				port: url.port,
				password: urldecode(url.username),
				transport: (params.type !== 'tcp') ? params.type : null,
				tls: '1',
				tls_sni: params.sni
			};
			switch(params.type) {
			case 'grpc':
				config.grpc_servicename = params.serviceName;
				break;
			case 'ws':
				config.ws_host = params.host ? urldecode(params.host) : null;
				config.ws_path = params.path ? urldecode(params.path) : null;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			}

			break;
		case 'tuic':
			/* https://github.com/daeuniverse/dae/discussions/182 */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			if (!core_features.with_quic) {
				log(sprintf('Skipping unsupported %s node: %s.', uri[0], urldecode(url.hash) || url.hostname));
				log(sprintf('Please rebuild hiddify-core with %s support!', 'QUIC'));

				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'tuic',
				address: url.hostname,
				port: url.port,
				uuid: url.username,
				password: url.password ? urldecode(url.password) : null,
				tuic_congestion_control: params.congestion_control,
				tuic_udp_relay_mode: params.udp_relay_mode,
				tls: '1',
				tls_sni: params.sni,
				tls_alpn: params.alpn ? split(urldecode(params.alpn), ',') : null,
			};

			break;
		case 'vless':
			/* https://github.com/XTLS/Xray-core/discussions/716 */
			url = parseURL('http://' + uri[1]) || {};
			params = url.searchParams || {};

			/* Unsupported protocol */
			if (params.type === 'kcp') {
				log(sprintf('Skipping sunsupported %s node: %s.', uri[0], urldecode(url.hash) || url.hostname));
				return null;
			} else if (params.type === 'quic' && ((params.quicSecurity && params.quicSecurity !== 'none') || !core_features.with_quic)) {
				log(sprintf('Skipping sunsupported %s node: %s.', uri[0], urldecode(url.hash) || url.hostname));
				if (!core_features.with_quic)
					log(sprintf('Please rebuild hiddify-core with %s support!', 'QUIC'));

				return null;
			}

			config = {
				label: url.hash ? urldecode(url.hash) : null,
				type: 'vless',
				address: url.hostname,
				port: url.port,
				uuid: url.username,
				transport: (params.type !== 'tcp') ? params.type : null,
				tls: (params.security in ['tls', 'xtls', 'reality']) ? '1' : '0',
				tls_sni: params.sni,
				tls_alpn: params.alpn ? split(urldecode(params.alpn), ',') : null,
				tls_reality: (params.security === 'reality') ? '1' : '0',
				tls_reality_public_key: params.pbk ? urldecode(params.pbk) : null,
				tls_reality_short_id: params.sid,
				tls_utls: core_features.with_utls ? params.fp : null,
				vless_flow: (params.security in ['tls', 'reality']) ? params.flow : null,
				vless_encryption: params.encryption || null
			};
			switch(params.type) {
			case 'grpc':
				config.grpc_servicename = params.serviceName;
				break;
			case 'http':
			case 'tcp':
				if (params.type === 'http' || params.headerType === 'http') {
					config.http_host = params.host ? split(urldecode(params.host), ',') : null;
					config.http_path = params.path ? urldecode(params.path) : null;
				}
				break;
			case 'httpupgrade':
				config.httpupgrade_host = params.host ? urldecode(params.host) : null;
				config.http_path = params.path ? urldecode(params.path) : null;
				break;
			case 'ws':
				config.ws_host = params.host ? urldecode(params.host) : null;
				config.ws_path = params.path ? urldecode(params.path) : null;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			case 'xhttp':
			case 'splithttp':
				config.transport = 'xhttp';
				config.xhttp_host = params.host ? urldecode(params.host) : null;
				config.xhttp_path = params.path ? urldecode(params.path) : null;
				config.xhttp_mode = params.mode || null;

				let xhttp_extra = {};
				if (params.extra) {
					try {
						xhttp_extra = json(urldecode(params.extra)) || {};
					} catch (e) {
						xhttp_extra = {};
					}
				}

				apply_xhttp_extra(config, xhttp_extra, params);

				break;
			}

			break;
		case 'vmess':
			/* "Lovely" shadowrocket format */
			if (match(uri, /&/)) {
				log(sprintf('Skipping unsupported %s format.', uri[0]));
				return null;
			}

			/* https://github.com/2dust/v2rayN/wiki/Description-of-VMess-share-link */
			try {
				uri = json(decodeBase64Str(uri[1])) || {};
			} catch(e) {
				log(sprintf('Skipping unsupported %s format.', uri[0]));
				return null;
			}

			if (uri.v != '2') {
				log(sprintf('Skipping unsupported %s format.', uri[0]));
				return null;
			/* Unsupported protocol */
			} else if (uri.net === 'kcp') {
				log(sprintf('Skipping unsupported %s node: %s.', uri[0], uri.ps || uri.add));
				return null;
			} else if (uri.net === 'quic' && ((uri.type && uri.type !== 'none') || uri.path || !core_features.with_quic)) {
				log(sprintf('Skipping unsupported %s node: %s.', uri[0], uri.ps || uri.add));
				if (!core_features.with_quic)
					log(sprintf('Please rebuild hiddify-core with %s support!', 'QUIC'));

				return null;
			}
			/*
			 * https://www.v2fly.org/config/protocols/vmess.html#vmess-md5-%E8%AE%A4%E8%AF%81%E4%BF%A1%E6%81%AF-%E6%B7%98%E6%B1%B0%E6%9C%BA%E5%88%B6
			 * else if (uri.aid && int(uri.aid) !== 0) {
			 * 	log(sprintf('Skipping unsupported %s node: %s.', uri[0], uri.ps || uri.add));
			 * 	return null;
			 * }
			 */

			config = {
				label: uri.ps ? urldecode(uri.ps) : null,
				type: 'vmess',
				address: uri.add,
				port: uri.port,
				uuid: uri.id,
				vmess_alterid: uri.aid,
				vmess_encrypt: uri.scy || 'auto',
				vmess_global_padding: '1',
				transport: (uri.net !== 'tcp') ? uri.net : null,
				tls: (uri.tls === 'tls') ? '1' : '0',
				tls_sni: uri.sni || uri.host,
				tls_alpn: uri.alpn ? split(uri.alpn, ',') : null,
				tls_utls: core_features.with_utls ? uri.fp : null
			};
			switch (uri.net) {
			case 'grpc':
				config.grpc_servicename = uri.path;
				break;
			case 'h2':
			case 'tcp':
				if (uri.net === 'h2' || uri.type === 'http') {
					config.transport = 'http';
					config.http_host = uri.host ? split(uri.host, ',') : null;
					config.http_path = uri.path;
				}
				break;
			case 'httpupgrade':
				config.httpupgrade_host = uri.host;
				config.http_path = uri.path;
				break;
			case 'ws':
				config.ws_host = uri.host;
				config.ws_path = uri.path;
				if (config.ws_path && match(config.ws_path, /\?ed=/)) {
					config.websocket_early_data_header = 'Sec-WebSocket-Protocol';
					config.websocket_early_data = split(config.ws_path, '?ed=')[1];
					config.ws_path = split(config.ws_path, '?ed=')[0];
				}
				break;
			}

			break;
		}
	}

	if (!isEmpty(config)) {
		/* Anti-DPI TLS options, not covered by the standard share link format */
		if (config.tls === '1' && params) {
			if (params.fragment === '1' || params.fragment === 'true')
				config.tls_fragment = '1';
			config.tls_fragment_fallback_delay = params.fragmentFallbackDelay || null;
			if (params.recordFragment === '1' || params.recordFragment === 'true')
				config.tls_record_fragment = '1';
			config.tls_spoof = params.spoof ? urldecode(params.spoof) : null;
			config.tls_spoof_method = params.spoofMethod || null;
		}

		if (config.address)
			config.address = replace(config.address, /\[|\]/g, '');

		if (!validation('host', config.address) || !validation('port', config.port)) {
			log(sprintf('Skipping invalid %s node: %s.', config.type, config.label || 'NULL'));
			return null;
		} else if (!config.label)
			config.label = (validation('ip6addr', config.address) ?
				`[${config.address}]` : config.address) + ':' + config.port;
	}

	return config;
}

/* Accept a plain or base64 body in any of the supported formats */
function extract_nodes(body) {
	function tag(items, nodetype) {
		items = filter(items, (i) => type(i) === 'object');
		for (let i in items)
			i.nodetype = nodetype;
		return items;
	}

	function from_text(text) {
		let data;
		try {
			data = json(text);
		} catch(e) {}

		if (type(data) === 'object') {
			if (type(data.outbounds) === 'array')
				return tag(filter(data.outbounds, (o) => o?.server), 'singbox');
			if (type(data.proxies) === 'array')
				return tag(data.proxies, 'mihomo');
			data = data.servers;
		}
		if (type(data) === 'array') {
			/* A JSON array of share links */
			if (type(data[0]) === 'string')
				return filter(data, (i) => type(i) === 'string');

			if (data[0]?.server && data[0]?.method)
				return tag(data, 'sip008');
			return tag(data, length(filter(data, (i) => type(i) === 'object' && i.server_port)) ? 'singbox' : 'mihomo');
		}

		if (match(text, /(^|\n)proxies:/)) {
			try {
				return tag(parse_clash_yaml(text), 'mihomo');
			} catch(e) {
				log(sprintf('Failed to parse the Clash configuration: %s.', e.message));
				return [];
			}
		}

		return null;
	}

	let nodes = from_text(body);
	if (nodes)
		return nodes;

	if (!match(body, /(^|\n)[a-z0-9]+:\/\//)) {
		body = decodeBase64Str(body);
		if (!body)
			return [];

		nodes = from_text(trim(body));
		if (nodes)
			return nodes;
	}

	return split(trim(replace(body, / /g, '_')), '\n');
}

function main() {
	/* Snapshot manual and other-subscription endpoints for HPDEDUP. */
	uci.foreach(uciconfig, ucinode, (cfg) => {
		const key = hp_core_key(cfg);
		if (!cfg.grouphash)
			hp_manual_core[key] = true;
		else {
			if (!hp_other_core[key])
				hp_other_core[key] = {};
			hp_other_core[key][cfg.grouphash] = true;
		}
	});

	for (let url in subscription_urls) {
		url = replace(url, /#.*$/, '');
		const groupHash = md5(url);
		node_cache[groupHash] = {};
		const label_occurrences = {};

		const fetch_result = fetch_subscription(url, user_agent);
		if (isEmpty(fetch_result.content)) {
			log(sprintf('Failed to fetch resources from %s: %s.', url, fetch_result.error || 'unknown error'));
			continue;
		}
		const res = fetch_result.content;
		let nodes = [], parsed = null, parsed_ok = false;
		let body = trim(res), decoded = null;
		let hp_payload_format = 'plain-text';

		/* First accept direct JSON (array, SIP008 servers, or one VMess JSON node). */
		try {
			parsed = json(body);
			parsed_ok = true;
			hp_payload_format = 'json';
		} catch (e) {
			parsed_ok = false;
		}

		/* Next try URL-safe / wrapped Base64. It may decode to JSON or URI lines. */
		if (!parsed_ok) {
			decoded = hp_decode_subscription_base64(body);
			if (!isEmpty(decoded)) {
				const decoded_body = trim(replace(decoded, /\r/g, ''));
				try {
					parsed = json(decoded_body);
					parsed_ok = true;
					body = decoded_body;
					hp_payload_format = 'base64-json';
				} catch (e) {
					if (hp_has_subscription_uri(decoded_body)) {
						body = decoded_body;
						hp_payload_format = 'base64-uri-list';
					}
				}
			}
		}

		if (parsed_ok) {
			if (type(parsed) === 'array')
				nodes = parsed;
			else if (type(parsed) === 'object') {
				if (type(parsed.servers) === 'array')
					nodes = parsed.servers;
				else if (parsed.v == '2' || (parsed.server && parsed.method))
					nodes = [ parsed ];
				else
					nodes = [];
			}
			else
				nodes = [];
		} else {
			body = replace(body, /\r/g, '');
			if (match(body, /^[ \t]*<(html|!doctype)/i)) {
				log('Subscription response is HTML (possible proxy error or anti-bot page).');
				hp_payload_format = 'html-error-page';
				nodes = [];
			} else if (match(body, /^[ \t]*(proxies|proxy-providers)[ \t]*:/i)) {
				log('Subscription response is Clash/Mihomo YAML (import switch: subscription settings).');
				hp_payload_format = 'clash-yaml-unsupported';
				nodes = [];
			} else {
				hp_payload_format = hp_has_subscription_uri(body) ? 'plain-uri-list' : 'unrecognized-text';
				nodes = split(trim(body), '\n');
			}
		}

		if (type(nodes) !== 'array')
			nodes = [];

		
		/* HP CLASH YAML hook */
		if (!parsed_ok && uci.get(uciconfig, ucisubscription, 'hp_clash_yaml') !== '0' && hp_cy_is_yaml(body)) {
			const hp_cy = hp_cy_convert(body, { udp_chain: uci.get(uciconfig, ucisubscription, 'hp_clash_udp_chain') === '1' });
			log(sprintf('Clash/Mihomo YAML: %d proxies, %d groups -> %d share-link nodes, %d tunnel/JSON nodes (%d via front proxy), %d skipped.',
				hp_cy.proxies, hp_cy.groups, hp_cy.stats.links, hp_cy.stats.objs, hp_cy.stats.chained, hp_cy.stats.skipped));
			if (hp_cy.providers)
				log('Clash YAML: proxy-providers are not downloaded; only the inline proxies are imported.');
			nodes = hp_cy.nodes;
			if (length(hp_cy.config.outbounds) || length(hp_cy.config.endpoints)) {
				parsed = hp_cy.config;
				parsed_ok = true;
			}
			hp_payload_format = 'clash-yaml';
		}
		/* HP MASQUE json */
		nodes = hp_mq_expand(parsed_ok ? parsed : null, nodes);
/* HP_SIP008_GUARD_V1: only true SIP008 entries (no sing-box type/nodetype); hp-chain ss front + OpenVPN endpoints keep hp_singbox, else endpoints become shadowsocks IP:port. */
		for (let hp_n in nodes)
			if (type(hp_n) === 'object' && !hp_n.nodetype && !hp_n.type && hp_n.server && hp_n.method) hp_n.nodetype = 'sip008';
		let count = 0;
		for (let node in nodes) {
			let config;
			if (!isEmpty(node))
				config = parse_uri(node);
			if (isEmpty(config))
				continue;

			
			const hp_key = hp_core_key(config);
			if (hp_manual_core[hp_key])
				log(sprintf('Endpoint matches a manual node; subscription copy is retained: %s.', config.label));
			if (hp_run_core[hp_key]) {
				log(sprintf('Skipping duplicate endpoint already accepted in this update: %s.', config.label));
				hp_has_duplicate_nodes = true;
				node_cache[groupHash]['__hp_duplicate__'] = true;
				continue;
			}
			if (length(update_target) && hp_other_core[hp_key]) {
				let exists_elsewhere = false;
				for (let existing_group in keys(hp_other_core[hp_key]))
					if (existing_group !== groupHash)
						exists_elsewhere = true;
				if (exists_elsewhere) {
					log(sprintf('Skipping endpoint already owned by another subscription: %s.', config.label));
					hp_has_duplicate_nodes = true;
					node_cache[groupHash]['__hp_duplicate__'] = true;
					continue;
				}
			}
const label = config.label;
			config.label = null;
			const confHash = md5(sprintf('%J', config));
			config.label = label;

			if (filter_check(config.label))
				log(sprintf('Skipping blacklist node: %s.', config.label));
			else if (node_cache[groupHash][confHash])
				log(sprintf('Skipping duplicate node: %s.', config.label));
			else {
				const occurrence = (label_occurrences[label] || 0) + 1;
				label_occurrences[label] = occurrence;
				const nameHash = md5(groupHash + ':' + label + (occurrence > 1 ? ':' + occurrence : ''));

				if (node_cache[groupHash][nameHash]) {
					log(sprintf('Skipping duplicate node: %s.', config.label));
					continue;
				}

				if (config.tls === '1' && allow_insecure === '1')
					config.tls_insecure = '1';
				if (config.type in ['vless', 'vmess'])
					config.packet_encoding = packet_encoding;

				config.grouphash = groupHash;
				config.__section_id = nameHash;
				push(node_result, []);
				push(node_result[length(node_result)-1], config);
				node_cache[groupHash][confHash] = config;
				node_cache[groupHash][nameHash] = config;
				hp_run_core[hp_key] = true;

				count++;
			}
		}

		if (count == 0)
			log(sprintf('No valid node found in %s (response format: %s, lines: %s).', url, hp_payload_format, length(nodes)));
		else
			log(sprintf('Successfully fetched %s nodes of total %s from %s.', count, length(nodes), url));
	}

	if (isEmpty(node_result) && !hp_has_duplicate_nodes) {
		log('Failed to update subscriptions: no valid node found.');


		return false;
	}

	/* Keep node labels unique so the UI and the dashboard show distinguishable
	   names: nodes left untouched by this update reserve their labels first,
	   then the fetched nodes get a numeric suffix when their label collides. */
	const used_labels = {
		'direct-out': true,
		'block-out': true,
		'main-out': true,
		'tailscale-out': true
	};
	uci.foreach(uciconfig, ucinode, (cfg) => {
		if (!cfg.grouphash || !node_cache[cfg.grouphash] || length(node_cache[cfg.grouphash]) === 0)
			reserve_label(used_labels, cfg.label, cfg['.name']);
	});
	for (let nodes in node_result)
		map(nodes, (node) => {
			node.label = reserve_label(used_labels, node.label, node.__section_id);
		});

	let added = 0, removed = 0, modified = 0;
	uci.foreach(uciconfig, ucinode, (cfg) => {
		/* Nodes created by the user */
		if (!cfg.grouphash)
			return null;

		
		if (length(update_target) && cfg.grouphash !== update_target)
			return null;
/* Empty object - failed to fetch nodes */
		if (cfg.grouphash in node_cache && length(node_cache[cfg.grouphash]) === 0)
			return null;

		if (!node_cache[cfg.grouphash] || !node_cache[cfg.grouphash][cfg['.name']]) {
			uci.delete(uciconfig, cfg['.name']);
			removed++;

			log(sprintf('Removing node: %s.', cfg.label || cfg['name']));
		} else {
			const refreshed_node = node_cache[cfg.grouphash][cfg['.name']];
			const new_keys = {};
			for (let v in keys(refreshed_node)) {
				if (substr(v, 0, 2) === '__')
					continue;
				new_keys[v] = true;
				const next_value = refreshed_node[v];
				const next_empty = next_value === null || next_value === '' ||
					(type(next_value) in ['array', 'object'] && length(next_value) === 0);
				if (!(v in cfg)) {
					if (!next_empty) {
						uci.set(uciconfig, cfg['.name'], v, next_value);
						modified++;
					}
				} else if (sprintf('%J', cfg[v]) !== sprintf('%J', next_value)) {
					if (next_empty)
						uci.delete(uciconfig, cfg['.name'], v);
					else
						uci.set(uciconfig, cfg['.name'], v, next_value);
					modified++;
				}
			}
			for (let v in keys(cfg)) {
				if (substr(v, 0, 1) === '.' || v in new_keys)
					continue;
				uci.delete(uciconfig, cfg['.name'], v);
				modified++;
			}
			refreshed_node.isExisting = true;
		}
	});
	for (let nodes in node_result)
		map(nodes, (node) => {
			if (node.isExisting)
				return null;

			const nameHash = node.__section_id;
			uci.set(uciconfig, nameHash, 'node');
			map(keys(node), (v) => {
				if (!match(v, /^__/))
					uci.set(uciconfig, nameHash, v, node[v]);
			});

			added++;
			log(sprintf('Adding node: %s.', node.label));
		});
	uci.commit(uciconfig);

	let need_restart = (added > 0 || removed > 0 || modified > 0);

	/* Drop references to nodes that disappeared with this update: the URLTest
	   lists of the main node and of the routing rules, and stale main nodes. */
	const reconcile = reconcileUrltestNodes(uci, uciconfig, log);

	if (reconcile.changed) {
		uci.commit(uciconfig);
		need_restart = true;
	}

	if (need_restart) {
		log((getenv('HP_DEFER_RESTART') === '1') ? 'Changes saved; HomeProxy restart deferred until all queued subscription updates finish.' : 'Restarting service...'); /* HP_DEFER_RESTART */
		service_action('stop');
		service_action('start');
	}

	log(sprintf('%s nodes added, %s removed, %s modified.', added, removed, modified));
	log('Successfully updated subscriptions.');
}

if (length(update_target) && isEmpty(subscription_urls)) {
	log('[FATAL ERROR] Requested subscription group was not found.');
	exit(1);
} else if (!isEmpty(subscription_urls)) {
	try {
		const update_result = call(main);
		if (update_result === false) {
			log('Update failed; no valid subscription node was fetched. Existing nodes were preserved.');
			exit(1);
		}
	} catch(e) {
		log('[FATAL ERROR] An error occurred during updating subscriptions:');
		log(sprintf('%s: %s', e.type || 'Error', e.message || e));
		if (e.stacktrace && length(e.stacktrace))
			log(e.stacktrace[0].context || '');
		log('Update failed; HomeProxy service state was not changed by the fetch phase.');
		exit(1);
	}
}
