#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2023-2025 ImmortalWrt.org
 */

'use strict';
import { md5 } from 'digest';

import { readfile, writefile } from 'fs';
import { isnan } from 'math';
import { connect } from 'ubus';
import { cursor } from 'uci';

import {
	isEmpty, normalizeList, parseURL, parseHeaderList, rangeValue, strToBool, strToInt, strToTime,
	removeBlankAttrs, validation, xhttpPadding, strToDuration, HP_DIR, RUN_DIR
} from 'homeproxy';

const ubus = connect();

/* const features = ubus.call('luci.homeproxy', 'core_get_features') || {}; */

/* UCI config start */
const uci = cursor();

const uciconfig = 'homeproxy';
uci.load(uciconfig);

const uciinfra = 'infra',
      ucimain = 'config',
      ucicontrol = 'control',
      ucitalscale = 'tailscale';

const ucinode = 'node';
const uciapprule = 'app_rule';

/* Rule sets used by the application based routing rules */
const app_rule_urls = {
	youtube: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/youtube.srs'
	},
	tiktok: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/tiktok.srs'
	},
	telegram: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/telegram.srs',
		ip: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/telegram.srs'
	},
	twitter: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/twitter.srs',
		ip: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/twitter.srs'
	},
	google: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/google.srs',
		ip: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/google.srs'
	},
	cloudflare: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cloudflare.srs',
		ip: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cloudflare.srs'
	},
	github: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/github.srs'
	},
	ai_noncn: {
		domain: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/category-ai-!cn.srs'
	}
};

let routing_mode = uci.get(uciconfig, ucimain, 'routing_mode') || 'bypass_mainland_china';
/* custom, gfwlist and proxy_mainland_china were removed, migrate_config.uc rewrites them */
if (routing_mode in ['custom', 'gfwlist', 'proxy_mainland_china'])
	routing_mode = 'bypass_mainland_china';

/*
 * HP_CN_NEVER_CORE_V1: in bypass_mainland_china mode the firewall always returns
 * mainland IPv4/IPv6 before the core. Mainland IPv6 direct traffic must never
 * enter the core; the legacy bypass_china_ip switch is ignored.
 */
/* HP_CN_NEVER_CORE_V1: ignore the legacy bypass_china_ip switch in bypass mode. */
const bypass_china_ip = (routing_mode === 'bypass_mainland_china');

let wan_dns = ubus.call('network.interface', 'status', {'interface': 'wan'})?.['dns-server']?.[0];
if (!wan_dns)
	wan_dns = (routing_mode === 'global') ? '8.8.8.8' : '223.5.5.5';

const dns_port = uci.get(uciconfig, uciinfra, 'dns_port') || '5333';

const dns_fallback_strategy = uci.get(uciconfig, ucimain, 'dns_fallback_strategy') || 'parallel';

/*
 * The configured servers are one group, there is no separate primary and
 * fallback: the strategy decides how the members are queried.
 */
function add_dns_server(list, addr) {
	if (isEmpty(addr) || type(addr) !== 'string')
		return;

	if (addr === 'wan')
		addr = wan_dns;

	if (isEmpty(addr) || addr in list)
		return;

	push(list, addr);
}

function dns_server_list(option) {
	let list = [];

	for (let addr in normalizeList(uci.get(uciconfig, ucimain, option)))
		add_dns_server(list, addr);

	return list;
}

const ntp_server = uci.get(uciconfig, uciinfra, 'ntp_server') || 'time.apple.com';

const ipv6_support = uci.get(uciconfig, ucimain, 'ipv6_support') || '0';

let main_node, dns_server, china_dns_server,
    dns_default_strategy, direct_domain_list, proxy_domain_list, direct_ipv4_domain_list, proxy_ipv4_domain_list;

main_node = uci.get(uciconfig, ucimain, 'main_node') || 'nil';

/* a stale reference (deleted node) must not break the configuration */
if (!isEmpty(main_node) && main_node !== 'urltest' && main_node !== 'fallback' &&
    main_node !== 'balancer' && type(uci.get_all(uciconfig, main_node)) !== 'object')
	main_node = 'nil';

let main_urltest_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_urltest_nodes'));
const hp_selector_enabled = uci.get(uciconfig, ucimain, 'hp_urltest_selector_enabled') === '1';
if (hp_selector_enabled) {
  const hp_selected_groups = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_groups'));
  const hp_manual_nodes = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_manual_nodes'));
  const hp_excluded_nodes = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_excluded_nodes'));
  const hp_group_counts = normalizeList(uci.get(uciconfig, ucimain, 'hp_urltest_group_counts'));
  const hp_group_set = {}, hp_excluded_set = {}, hp_candidates = {};
  for (let hash in hp_selected_groups)
    hp_group_set[hash] = true;
  for (let id in hp_excluded_nodes)
    hp_excluded_set[id] = true;
  uci.foreach(uciconfig, ucinode, (cfg) => {
    const hash = cfg.grouphash;
    if (!hash || !hp_group_set[hash] || isEmpty(cfg.type))
      return;
    if (!hp_candidates[hash])
      hp_candidates[hash] = [];
    push(hp_candidates[hash], { id: cfg['.name'], rank: md5(hash + ':' + cfg['.name']) });
  });
  const hp_effective_nodes = [], hp_seen_nodes = {};
  for (let id in hp_manual_nodes) {
    const cfg = uci.get_all(uciconfig, id) || {};
    if (!isEmpty(cfg.type) && !hp_excluded_set[id] && !hp_seen_nodes[id]) {
      push(hp_effective_nodes, id);
      hp_seen_nodes[id] = true;
    }
  }
  for (let hash in hp_selected_groups) {
    const take = 999999;
    const candidates = hp_candidates[hash] || [], ranked = [];
    for (let candidate in candidates) {
      let insert_at = length(ranked);
      for (let j = 0; j < length(ranked); j++) {
        if (candidate.rank < ranked[j].rank) {
          insert_at = j;
          break;
        }
      }
      push(ranked, candidate);
      for (let j = length(ranked) - 1; j > insert_at; j--)
        ranked[j] = ranked[j - 1];
      ranked[insert_at] = candidate;
    }
    let considered = 0;
    for (let candidate in ranked) {
      if (considered >= take)
        break;
      considered++;
      const id = candidate.id;
      if (hp_excluded_set[id] || hp_seen_nodes[id])
        continue;
      push(hp_effective_nodes, id);
      hp_seen_nodes[id] = true;
    }
  }
  main_urltest_nodes = hp_effective_nodes;
}

/* a group without members cannot be generated */
if (main_node === 'urltest' && !length(main_urltest_nodes))
	main_node = 'nil';

let main_fallback_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_fallback_nodes'));

if (main_node === 'fallback' && !length(main_fallback_nodes))
	main_node = 'nil';

let main_balancer_nodes = normalizeList(uci.get(uciconfig, ucimain, 'main_balancer_nodes'));

if (main_node === 'balancer' && !length(main_balancer_nodes))
	main_node = 'nil';

dns_server = dns_server_list('dns_server');
if (!length(dns_server) && !isEmpty(wan_dns))
	dns_server = [ wan_dns ];

if (routing_mode === 'bypass_mainland_china') {
	china_dns_server = dns_server_list('china_dns_server');
	if (!length(china_dns_server) && !isEmpty(wan_dns))
		china_dns_server = [ wan_dns ];
}
dns_default_strategy = (ipv6_support !== '1') ? 'ipv4_only' : null;

direct_domain_list = trim(readfile(HP_DIR + '/resources/direct_list.txt'));
if (direct_domain_list)
	direct_domain_list = split(direct_domain_list, /[\r\n]/);
if (type(direct_domain_list) === 'array') direct_domain_list = filter(map(direct_domain_list, (d) => trim(d)), (d) => length(d)); /* HP_LIST_FILTER */

proxy_domain_list = trim(readfile(HP_DIR + '/resources/proxy_list.txt'));
if (proxy_domain_list)
	proxy_domain_list = split(proxy_domain_list, /[\r\n]/);
if (type(proxy_domain_list) === 'array') proxy_domain_list = filter(map(proxy_domain_list, (d) => trim(d)), (d) => length(d)); /* HP_LIST_FILTER */

/* HP ipv4-only domain list load */
direct_ipv4_domain_list = trim(readfile(HP_DIR + '/resources/direct_ipv4_domain_list.txt') || '');
if (direct_ipv4_domain_list)
  direct_ipv4_domain_list = split(direct_ipv4_domain_list, /[\r\n]/);
if (type(direct_ipv4_domain_list) === 'array') direct_ipv4_domain_list = filter(map(direct_ipv4_domain_list, (d) => trim(d)), (d) => length(d)); /* HP_LIST_FILTER */

proxy_ipv4_domain_list = trim(readfile(HP_DIR + '/resources/proxy_ipv4_domain_list.txt') || '');
if (proxy_ipv4_domain_list)
  proxy_ipv4_domain_list = split(proxy_ipv4_domain_list, /[\r\n]/);
if (type(proxy_ipv4_domain_list) === 'array') proxy_ipv4_domain_list = filter(map(proxy_ipv4_domain_list, (d) => trim(d)), (d) => length(d)); /* HP_LIST_FILTER */
const proxy_mode = uci.get(uciconfig, ucimain, 'proxy_mode') || 'redirect_tproxy',
      default_interface = uci.get(uciconfig, ucicontrol, 'bind_interface');

const mixed_port = uci.get(uciconfig, uciinfra, 'mixed_port') || '5330';

let self_mark, redirect_port, tproxy_port, tun_name,
    tun_addr4, tun_addr6, tun_mtu, udp_timeout;

udp_timeout = uci.get(uciconfig, uciinfra, 'udp_timeout');

/*
 * Every mode needs the mark: the sockets sing-box creates for its own
 * outbounds (proxy nodes, direct, endpoints) carry it, so the redirect and
 * TUN rules never capture the traffic a second time. Without it a pure TUN
 * setup loops its own connections back into the tun.
 */
self_mark = uci.get(uciconfig, 'infra', 'self_mark') || '100';

if (match(proxy_mode, /redirect/))
	redirect_port = uci.get(uciconfig, 'infra', 'redirect_port') || '5331';
if (match(proxy_mode, /tproxy/))
	tproxy_port = uci.get(uciconfig, 'infra', 'tproxy_port') || '5332';
if (match(proxy_mode, /tun/)) {
	tun_name = uci.get(uciconfig, uciinfra, 'tun_name') || 'singtun0';
	tun_addr4 = uci.get(uciconfig, uciinfra, 'tun_addr4') || '172.19.0.1/30';
	tun_addr6 = uci.get(uciconfig, uciinfra, 'tun_addr6') || 'fdfe:dcba:9876::1/126';
	tun_mtu = uci.get(uciconfig, uciinfra, 'tun_mtu') || '9000';
}

const log_level = uci.get(uciconfig, ucimain, 'log_level') || 'warn';

/* The bundled sing-box dashboard is served by the core itself */
const dashboard_path = HP_DIR + '/dashboard';
const dashboard_enabled = !isEmpty(readfile(dashboard_path + '/index.html')),
      dashboard_port = strToInt(uci.get(uciconfig, ucimain, 'dashboard_port')) || 9096,
      dashboard_secret = uci.get(uciconfig, ucimain, 'dashboard_secret');

/*
 * Tailscale endpoint (sing-box >= 1.14). The endpoint works on its own, a main
 * node is not required: the router simply joins the tailnet and the traffic of
 * the tailnet peers is left untouched by the proxy.
 */
const tailscale_tag = 'tailscale-out';
const tailscale_enabled = uci.get(uciconfig, ucitalscale, 'enabled') === '1';
const tailscale_auth_key = uci.get(uciconfig, ucitalscale, 'auth_key');
const tailscale_control_url = uci.get(uciconfig, ucitalscale, 'control_url');
const tailscale_hostname = uci.get(uciconfig, ucitalscale, 'hostname');
const tailscale_accept_routes = uci.get(uciconfig, ucitalscale, 'accept_routes') === '1';
const tailscale_exit_node = uci.get(uciconfig, ucitalscale, 'exit_node');
const tailscale_exit_node_allow_lan_access =
	uci.get(uciconfig, ucitalscale, 'exit_node_allow_lan_access') === '1';
const tailscale_advertise_routes = normalizeList(uci.get(uciconfig, ucitalscale, 'advertise_routes'));
const tailscale_listen_port = uci.get(uciconfig, ucitalscale, 'listen_port');

let tailscale_advertise_exit_node = uci.get(uciconfig, ucitalscale, 'advertise_exit_node') === '1';

/* A node cannot use an exit node and advertise itself as one at the same time,
   keep the service running and drop the advertisement instead of failing. */
if (tailscale_enabled && !isEmpty(tailscale_exit_node) && tailscale_advertise_exit_node) {
	warn('Tailscale: an exit node cannot be used and advertised at the same time, disabling the advertisement.\n');
	tailscale_advertise_exit_node = false;
}
/* UCI config end */

/*
 * Outbound tags are derived from the node labels (with a numeric suffix when
 * labels collide) so the dashboard and the API show readable node names
 * instead of internal section ids.
 */
const reserved_out_tags = {
	'direct-out': true,
	'block-out': true,
	'main-out': true,
	'tailscale-out': true
};
const node_out_tags = {};

uci.foreach(uciconfig, ucinode, (cfg) => {
	const base = trim(cfg.label || '') || cfg['.name'];
	let tag = base, suffix = 2;

	while (reserved_out_tags[tag])
		tag = `${base} (${suffix++})`;

	reserved_out_tags[tag] = true;
	node_out_tags[cfg['.name']] = tag;
});

function node_out_tag(id) {
	return node_out_tags[id] || ('cfg-' + id + '-out');
}

/*
 * The main outbound keeps the well-known tag for the groups, a single main
 * node is referenced by its label based tag.
 */
let main_out_tag = (isEmpty(main_node) || main_node === 'urltest' || main_node === 'fallback' ||
	main_node === 'balancer') ? 'main-out' : node_out_tag(main_node);

/* Config helper start */
/*
 * A positive number that may hold a fraction. Empty or invalid is dropped so
 * that the default of the core applies instead of an invalid value.
 */
function strToFloat(str) {
	if (isEmpty(str))
		return null;

	const val = +str;

	return (isnan(val) || val <= 0) ? null : val;
}

function parse_port(strport) {
	if (type(strport) !== 'array' || isEmpty(strport))
		return null;

	let ports = [];
	for (let i in strport)
		push(ports, int(i));

	return ports;

}

function parse_dnsserver(server_addr, default_protocol) {
	if (isEmpty(server_addr))
		return null;

	if (!match(server_addr, /:\/\//))
		server_addr = (default_protocol || 'udp') + '://' + (validation('ip6addr', server_addr) ? `[${server_addr}]` : server_addr);
	server_addr = parseURL(server_addr);

	return {
		type: server_addr.protocol,
		server: server_addr.hostname,
		server_port: strToInt(server_addr.port),
		path: (server_addr.pathname !== '/') ? server_addr.pathname : null,
	}
}


/*
 * The core rejects max_connections together with max_concurrency; keep the
 * range based one (the more expressive of the two) and drop the other.
 */
function normalize_xmux(xmux) {
	if (!xmux)
		return null;

	if (!isEmpty(xmux.max_concurrency) && !isEmpty(xmux.max_connections))
		xmux.max_connections = null;

	return xmux;
}

/* HP MASQUE helper start: masque:// 链接 / sing-box JSON → hiddify-core 出站或 WARP 端点（照 hiddify ray2sing MasqueLinkSingbox 移植） */
const hp_mq_endpoint_types = { 'wireguard': true, 'warp': true, 'tailscale': true, 'masque-client': true, 'awg': true, 'amneziawg': true, 'openvpn-client': true, 'openvpn-server': true };
const hp_chain_meta = {};

function hp_mq_unesc(s) {
	return replace(s || '', /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

function hp_mq_bool(v, def) {
	v = lc(trim(v || ''));
	if (v in { 'true': 1, '1': 1, 'yes': 1, 'on': 1 }) return true;
	if (v in { 'false': 1, '0': 1, 'no': 1, 'off': 1 }) return false;
	return def;
}

function hp_mq_int(v) {
	const n = int(trim(v || ''));
	return (type(n) === 'int' && n > 0) ? n : null;
}

/* Go badoption.Duration：纯数字按秒，否则原样（如 5s、1m） */
function hp_mq_dur(v) {
	v = trim(v || '');
	if (!length(v)) return null;
	if (match(v, /^[0-9]+(\.[0-9]+)?$/)) return (+v > 0) ? v + 's' : null;
	return v;
}

function hp_mq_list(v) {
	let out = [];
	for (let i in split(v || '', ','))
		if (length(trim(i))) push(out, trim(i));
	return length(out) ? out : null;
}

function hp_mq_is6(e) {
	e = e || '';
	return (substr(e, 0, 1) === '[') || (match(e, /^[0-9A-Fa-f:.]+$/) && match(e, /:.*:/)) ? true : false;
}

function hp_mq_ip4_int(a) {
	const m = match(a, /^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$/);
	if (!m) return null;
	return ((+m[1]) * 16777216) + ((+m[2]) * 65536) + ((+m[3]) * 256) + (+m[4]);
}

/* cloudflare.IsWARPHost：WARP 网段，或 *.cloudflareclient.com */
function hp_mq_is_warp_host(host) {
	host = lc(trim(host || ''));
	if (!length(host)) return false;
	let m = match(host, /^\[([^\]]+)\](:[0-9]+)?$/);
	if (m) host = m[1];
	else if (!hp_mq_is6(host)) {
		m = match(host, /^([^:]+):[0-9]+$/);
		if (m) host = m[1];
	}
	const v4 = hp_mq_ip4_int(host);
	if (v4 !== null) {
		for (let p in [ ['162.159.192.0', 21], ['188.114.96.0', 20], ['8.6.112.0', 24], ['8.34.70.0', 24], ['8.34.146.0', 24],
		                ['8.35.211.0', 24], ['8.39.125.0', 24], ['8.39.204.0', 24], ['8.39.214.0', 24], ['8.47.69.0', 24] ]) {
			const size = 2 ** (32 - p[1]), base = hp_mq_ip4_int(p[0]);
			if (v4 >= base && v4 < base + size) return true;
		}
		return false;
	}
	if (hp_mq_is6(host)) {
		for (let p in [ '2606:4700:100:', '2606:4700:d0:', '2606:4700:102:', '2606:4700:103:', '2606:4700:104:' ])
			if (substr(host, 0, length(p)) === p) return true;
		return false;
	}
	host = replace(host, /\.$/, '');
	return host === 'cloudflareclient.com' || substr(host, -21) === '.cloudflareclient.com';
}

/* 去掉空值，等同 Go 的 omitempty */
function hp_mq_clean(v) {
	if (type(v) === 'object') {
		let o = {};
		for (let k in v) {
			const c = hp_mq_clean(v[k]);
			if (c === null || c === '' || (type(c) === 'array' && !length(c)) || (type(c) === 'object' && !length(keys(c))))
				continue;
			o[k] = c;
		}
		return o;
	}
	if (type(v) === 'array')
		return map(v, (e) => hp_mq_clean(e));
	return v;
}

function hp_masque_link(link, tag) {
	link = trim(link || '');
	if (lc(substr(link, 0, 9)) !== 'masque://') return null;

	let rest = substr(link, 9), name = '', query = '';
	let i = index(rest, '#');
	if (i >= 0) { name = hp_mq_unesc(substr(rest, i + 1)); rest = substr(rest, 0, i); }
	i = index(rest, '?');
	if (i >= 0) { query = substr(rest, i + 1); rest = substr(rest, 0, i); }
	rest = replace(rest, /\/+$/, '');

	let p = {};
	for (let kv in split(query, '&')) {
		if (!length(kv)) continue;
		const j = index(kv, '=');
		const k = lc(replace(trim(hp_mq_unesc(j < 0 ? kv : substr(kv, 0, j))), /[_-]/g, ''));
		const v = hp_mq_unesc(j < 0 ? '' : substr(kv, j + 1));
		p[k] = (k in p) ? p[k] + ',' + v : v;
	}
	const param = function(...ks) {
		for (let k in ks) {
			k = lc(replace(k, /[_-]/g, ''));
			if (k in p) return p[k];
		}
		return '';
	};

	let key = '', is_key_link = false, user = '', hostport = rest;
	const at = rindex(rest, '@');
	if (at > 0) {
		if (param('key', 'private_key') === '') { key = trim(hp_mq_unesc(substr(rest, 0, at))); is_key_link = true; }
		else user = hp_mq_unesc(substr(rest, 0, at));
		hostport = substr(rest, at + 1);
	} else if (at === 0)
		hostport = substr(rest, 1);

	let host = hostport, port = 443, m = match(hostport, /^\[([^\]]+)\](:([0-9]+))?$/);
	if (m) { host = m[1]; if (m[3]) port = +m[3]; }
	else if (!hp_mq_is6(hostport)) {
		m = match(hostport, /^([^:]*):([0-9]+)$/);
		if (m) { host = m[1]; port = +m[2]; }
	}

	const host_is_addr = (hp_mq_ip4_int(host) !== null) || hp_mq_is6(host) || index(host, '.') >= 0;
	const host_is_endpoint = !is_key_link && user === '' && param('endpoint', 'endpoint6') === '' && host_is_addr;
	let id = user;
	if (id === '' && !is_key_link && !host_is_endpoint) id = host;

	let device = {
		id: id,
		private_key: param('key', 'private_key'),
		endpoint_public_key: param('peer', 'endpoint_public_key', 'public_key'),
		ipv4: param('addr', 'ipv4'),
		ipv6: param('addr6', 'ipv6_addr'),
		endpoint_h2_v4: param('cfdef', 'endpoint_h2'),
		license: param('license')
	};
	for (let e in [ param('endpoint'), param('endpoint6') ]) {
		if (!length(e)) continue;
		if (hp_mq_is6(e)) device.endpoint_v6 = e; else device.endpoint_v4 = e;
	}
	if (length(device.endpoint_h2_v4) && hp_mq_is6(device.endpoint_h2_v4)) {
		device.endpoint_h2_v6 = device.endpoint_h2_v4;
		device.endpoint_h2_v4 = '';
	}

	let insecure = hp_mq_bool(param('insecure', 'masque_insecure'), false);
	if (is_key_link || host_is_endpoint) {
		if (is_key_link) device.private_key = key;
		const ep = hp_mq_is6(host) ? ('[' + host + ']:' + port) : (host + ':' + port);
		if (hp_mq_is6(host)) device.endpoint_v6 = ep; else device.endpoint_v4 = ep;
		for (let a in (hp_mq_list(param('address', 'ip')) || [])) {
			a = replace(a, /\/[0-9]+$/, '');
			if (hp_mq_ip4_int(a) !== null && !length(device.ipv4)) device.ipv4 = a;
			else if (hp_mq_is6(a) && !length(device.ipv6)) device.ipv6 = a;
		}
		if (!length(device.ipv4) && !length(device.ipv6)) device.ipv4 = '172.16.0.2';
		if (is_key_link) insecure = hp_mq_bool(param('insecure', 'allow_insecure'), true);
		name = replace(name, /\+/g, ' ');
	}

	let tls = {
		insecure: insecure,
		cipher_suites: hp_mq_list(param('cipher_suites')),
		curve_preferences: hp_mq_list(param('curve_preferences')),
		certificate_public_key_sha256: hp_mq_list(param('pin', 'pinned_peer_public_key_sha256', 'certificate_public_key_sha256')),
		fragment: (param('split') !== '' || param('packets') !== '' || hp_mq_bool(param('fragment'), false)) ? true : null,
		fragment_fallback_delay: hp_mq_dur(param('fragment_fallback_delay')),
		record_fragment: hp_mq_bool(param('record_fragment'), false) || null,
		kernel_tx: hp_mq_bool(param('kernel_tx'), false) || null,
		kernel_rx: hp_mq_bool(param('kernel_rx'), false) || null
	};
	const ech = replace(param('ech', 'ech_config_list'), / /g, '+');
	if (length(ech)) tls.ech = { enabled: true, config: [ ech ] };

	let vhttp = lc(param('vhttp', 'transport'));
	if (!length(vhttp) && hp_mq_bool(param('h2'), false)) vhttp = 'h2';
	if (!(vhttp in { 'h2': 1, 'h3': 1, 'auto': 1 })) vhttp = null;
	/* HP_MASQUE_H2_ENDPOINT_V2: H2 uses distinct endpoint fields in hiddify-core. */
	if (vhttp === 'h2' && (is_key_link || host_is_endpoint)) {
		if (length(device.endpoint_v4) && !length(device.endpoint_h2_v4)) device.endpoint_h2_v4 = device.endpoint_v4;
		if (length(device.endpoint_v6) && !length(device.endpoint_h2_v6)) device.endpoint_h2_v6 = device.endpoint_v6;
	}

	const scanner = {
		enabled: hp_mq_bool(param('scanner', 'scan'), true),
		count: hp_mq_int(param('scan_count')),
		concurrency: hp_mq_int(param('scan_concurrency')),
		max_rtt: hp_mq_dur(param('max_rtt', 'scan_max_rtt')),
		timeout: hp_mq_dur(param('scan_timeout'))
	};
	const server_name = param('sni', 'masque_sni', 'server_name');
	const common = {
		use_ipv6: hp_mq_bool(param('ipv6', 'use_ipv6', 'masque_ipv6'), false) || null,
		udp_keepalive_period: hp_mq_dur(param('udp_keepalive_period', 'keepalive', 'keep_alive_period')),
		udp_initial_packet_size: hp_mq_int(param('udp_initial_packet_size')),
		reconnect_delay: hp_mq_dur(param('reconnect_delay')),
		vhttp: vhttp,
		server_name: server_name
	};

	let is_warp = !length(server_name) || hp_mq_is_warp_host(server_name);
	for (let e in [ device.endpoint_v4, device.endpoint_v6, device.endpoint_h2_v4, device.endpoint_h2_v6 ])
		if (length(e) && hp_mq_is_warp_host(e)) is_warp = true;

	let out;
	if (is_warp) {
		/* WARP 的 MASQUE：warp 端点 mode=masque（能自动注册/更换设备） */
		out = {
			type: 'warp', tag: tag || name || 'MASQUE',
			unique_identifier: length(id) ? id : null,
			mode: 'masque',
			mtu: hp_mq_int(param('mtu')) || 1280,
			udp_timeout: hp_mq_dur(param('udp_timeout')),
			scanner: scanner,
			profile: { license: device.license },
			masque: { enabled: true, tls: tls, use_ipv6: common.use_ipv6, udp_keepalive_period: common.udp_keepalive_period,
			          udp_initial_packet_size: common.udp_initial_packet_size, reconnect_delay: common.reconnect_delay,
			          vhttp: common.vhttp, server_name: common.server_name }
		};
		if (length(device.private_key))
			out.masque.device = device;
		else if (!scanner.enabled) {
			for (let e in [ device.endpoint_v4, device.endpoint_v6, device.endpoint_h2_v4, device.endpoint_h2_v6 ]) {
				if (!length(e)) continue;
				let mm = match(e, /^\[?([^\]]+?)\]?:([0-9]+)$/);
				if (mm && !(hp_mq_is6(e) && substr(e, 0, 1) !== '[')) { out.server = mm[1]; out.server_port = +mm[2]; }
				else { out.server = replace(e, /^\[|\]$/g, ''); out.server_port = 443; }
				break;
			}
		}
	} else {
		if (!length(device.private_key)) {
			warn('homeproxy: masque link to a non-WARP server has no device key, ignoring it.\n');
			return null;
		}
		out = { type: 'masque', tag: tag || name || 'MASQUE', device: device, tls: tls,
		        udp_timeout: hp_mq_dur(param('udp_timeout')), mtu: hp_mq_int(param('mtu')),
		        unique_identifier: length(id) ? id : null, scanner: scanner };
		for (let k in common) out[k] = common[k];
	}
	return hp_mq_clean(out);
}

/* 兼容旧版 HP_MASQUE_SUPPORT 的结构化字段（masque_private_key / masque_peer_public_key / masque_sni …）：拼成 masque:// 链接再统一转换 */
function hp_mq_fields_link(node) {
	const esc = (v) => replace(replace(replace(replace(replace(replace('' + v, '%', '%25'), '&', '%26'), '#', '%23'), '=', '%3D'), '?', '%3F'), ' ', '%20');
	const host = node.address || '';
	const q = [ 'key=' + esc(node.masque_private_key), 'scanner=0' ];
	const add = (k, v) => { if (v != null && length('' + v)) push(q, k + '=' + esc(v)); };
	add('peer', node.masque_peer_public_key);
	add('addr', node.masque_ipv4);
	add('addr6', node.masque_ipv6);
	add('sni', node.masque_sni);
	add('vhttp', node.masque_vhttp);
	add('mtu', node.masque_mtu);
	if (node.masque_insecure === '1') add('insecure', '1');
	return 'masque://' + (hp_mq_is6(host) ? '[' + host + ']' : host) + ':' + (node.port || '443') + '?' + join('&', q);
}

/* 节点 → 出站/端点对象；masque_json 原样透传（订阅里的 sing-box JSON），masque_link 现场转换 */
function hp_masque_node(node, tag) {
	let obj = null;
	if (length(node.masque_json)) {
		try { obj = json(node.masque_json); } catch (e) { obj = null; }
		if (type(obj) !== 'object') {
			warn(`homeproxy: node ${node['.name']} has an invalid MASQUE JSON, ignoring it.\n`);
			return null;
		}
	} else if (length(node.masque_link))
		obj = hp_masque_link(node.masque_link, tag);
	else if (length(node.masque_private_key))
		obj = hp_masque_link(hp_mq_fields_link(node), tag);
	if (type(obj) !== 'object') {
		/* 无效节点：给一个连不通的出站，流量失败而不是绕过代理直连 */
		warn(`homeproxy: MASQUE node ${node['.name']} could not be converted, it will not pass traffic.\n`);
		return { type: 'socks', tag: tag, server: '127.0.0.1', server_port: 9 };
	}
	obj.tag = tag;
	const is_group_detour = obj.hp_detour_group === '1' || obj.hp_detour_group === true;
	/* Internal import markers (hp_*) must never reach the core JSON. */
	for (let k in keys(obj))
		if (substr(k, 0, 3) === 'hp_') delete obj[k];
	if (obj.detour === '') delete obj.detour;
	if (length(obj.detour) && tag !== 'probe') {
		hp_chain_meta[tag] = {
			node_id: node['.name'] || '',
			grouphash: node.grouphash || '',
			detour: obj.detour,
			group_detour: is_group_detour
		};
		delete obj.routing_mark;
	} else if (obj.routing_mark == null && length(self_mark)) {
		obj.routing_mark = int(self_mark);
	}
	return obj;
}

function hp_node_is_endpoint(node) {
	if (type(node) !== 'object') return false;
	if (node.type === 'wireguard') return true;
	if (node.type !== 'masque') return false;
	const o = hp_masque_node(node, 'probe');
	/* 只看类型，不改动 node */
	return (type(o) === 'object' && hp_mq_endpoint_types[o.type]) ? true : false;
}
/* HP MASQUE helper end */
function generate_endpoint(node) {
	/* HP MASQUE hook */
	if (type(node) === 'object' && node.type === 'masque')
		return hp_masque_node(node, node_out_tag(node['.name']));
	if (type(node) !== 'object' || isEmpty(node))
		return null;

	const endpoint = {
		type: node.type,
		tag: node_out_tag(node['.name']),
		address: node.wireguard_local_address,
		mtu: strToInt(node.wireguard_mtu),
		private_key: node.wireguard_private_key,
		peers: (node.type === 'wireguard') ? [
			{
				address: node.address,
				port: strToInt(node.port),
				allowed_ips: [
					'0.0.0.0/0',
					'::/0'
				],
				persistent_keepalive_interval: strToInt(node.wireguard_persistent_keepalive_interval),
				public_key: node.wireguard_peer_public_key,
				pre_shared_key: node.wireguard_pre_shared_key,
				reserved: parse_port(node.wireguard_reserved),
			}
		] : null,
		system: (node.type === 'wireguard') ? false : null,
		tcp_fast_open: strToBool(node.tcp_fast_open),
		tcp_multi_path: strToBool(node.tcp_multi_path),
		udp_fragment: strToBool(node.udp_fragment)
	};

	return endpoint;
}

/*
 * The core rejects a "Host" entry inside the XHTTP header list (the host is a
 * dedicated option), and the header/cookie uplink data placements as well as
 * the GET uplink method are only valid in packet-up mode.
 */
function xhttp_headers(list) {
	const headers = parseHeaderList(list);
	if (!headers)
		return null;

	for (let name in headers)
		if (match(name, /^host$/i)) {
			warn(`homeproxy: the "Host" header belongs to the XHTTP host field, dropping it from the header list.\n`);
			delete headers[name];
		}

	return isEmpty(headers) ? null : headers;
}

function xhttp_uplink_data_placement(value, packet_up) {
	if (isEmpty(value))
		return null;

	if (!packet_up && (value === 'header' || value === 'cookie')) {
		warn(`homeproxy: uplink data placement "${value}" requires the packet-up mode, ignoring it.\n`);
		return null;
	}

	return value;
}

function xhttp_uplink_method(value, packet_up) {
	if (isEmpty(value))
		return null;

	if (!packet_up && match(value, /^get$/i)) {
		warn('homeproxy: the GET uplink method requires the packet-up mode, ignoring it.\n');
		return null;
	}

	return value;
}

function generate_outbound(node) {
	/* HP MASQUE hook */
	if (type(node) === 'object' && node.type === 'masque')
		return hp_masque_node(node, node_out_tag(node['.name']));
	if (type(node) !== 'object' || isEmpty(node))
		return null;

	const is_hysteria1 = (node.type === 'hysteria'),
	      is_hysteria2 = (node.type === 'hysteria2');

	/* hysteria v1 refuses to start without a declared bandwidth */
	const hysteria1_up = strToInt(node.hysteria_up_mbps),
	      hysteria1_down = strToInt(node.hysteria_down_mbps);

	if (is_hysteria1 && (!hysteria1_up || !hysteria1_down))
		warn('homeproxy: hysteria requires the upload and download speed, falling back to 100 Mbps.\n');

	/* The realm takes over the server discovery, so the static address is dropped */
	let hysteria_realm = is_hysteria2 && (node.hysteria2_realm === '1');

	if (hysteria_realm && (isEmpty(node.hysteria2_realm_server_url) ||
	    isEmpty(node.hysteria2_realm_id) || isEmpty(normalizeList(node.hysteria2_realm_stun_servers)))) {
		warn('homeproxy: the hysteria2 realm needs a server URL, a realm ID and at least one STUN server, ignoring it.\n');
		hysteria_realm = false;
	}

	const tls_reality_on = (node.tls === '1' && node.tls_reality === '1'),
	      tls_spoof_host = (node.tls === '1' && !tls_reality_on && !isEmpty(node.tls_spoof)) ?
		node.tls_spoof : null;

	if (node.tls === '1' && isEmpty(node.tls_spoof) && !isEmpty(node.tls_spoof_method))
		warn('homeproxy: the TLS spoof method requires a spoof host, ignoring it.\n');
	if (tls_reality_on && !isEmpty(node.tls_spoof))
		warn('homeproxy: TLS spoof is not supported together with REALITY, ignoring it.\n');
	if (tls_reality_on && isEmpty(node.tls_utls))
		warn('homeproxy: REALITY requires uTLS, falling back to the chrome fingerprint.\n');

	/*
	 * ClientHello tricks: a mixed case server name needs nothing else, the
	 * padding extension replaces the one of a fixed uTLS fingerprint and is
	 * refused with the random fingerprints. REALITY builds its own ClientHello.
	 */
	const tls_tricks_sni = (node.tls === '1' && !tls_reality_on) ?
		strToBool(node.tls_tricks_mixedcase) : null;

	let tls_tricks_padding = (node.tls === '1' && !tls_reality_on) ? node.tls_tricks_padding : null;

	if (!isEmpty(tls_tricks_padding) && (isEmpty(node.tls_utls) ||
	    node.tls_utls === 'random' || node.tls_utls === 'randomized')) {
		warn('homeproxy: the ClientHello padding needs a fixed uTLS fingerprint, ignoring it.\n');
		tls_tricks_padding = null;
	}

	const is_xhttp = (node.transport === 'xhttp'),
	      xhttp_packet_up = is_xhttp && (node.xhttp_mode === 'packet-up');

	const outbound = {
		type: node.type,
		tag: node_out_tag(node['.name']),
		routing_mark: strToInt(self_mark),

		server: hysteria_realm ? null : node.address,
		server_port: hysteria_realm ? null : strToInt(node.port),
		/* Hysteria(2) */
		server_ports: hysteria_realm ? null : node.hysteria_hopping_port,

		username: (node.type !== 'ssh') ? node.username : null,
		user: (node.type === 'ssh') ? node.username : null,
		password: node.password,

		/* Direct */
		override_address: node.override_address,
		override_port: strToInt(node.override_port),
		proxy_protocol: strToInt(node.proxy_protocol),
		/* AnyTLS */
		idle_session_check_interval: strToTime(node.anytls_idle_session_check_interval),
		idle_session_timeout: strToTime(node.anytls_idle_session_timeout),
		min_idle_session: strToInt(node.anytls_min_idle_session),
		/* Hysteria (2) */
		hop_interval: strToTime(node.hysteria_hop_interval),
		hop_interval_max: is_hysteria2 ? strToTime(node.hysteria2_hop_interval_max) : null,
		up_mbps: (is_hysteria1 && !hysteria1_up) ? 100 : strToInt(node.hysteria_up_mbps),
		down_mbps: (is_hysteria1 && !hysteria1_down) ? 100 : strToInt(node.hysteria_down_mbps),
		/* v1 takes a plain string, v2 takes { type, password } */
		obfs: is_hysteria1 ? (node.hysteria_obfs_password || null) :
			((is_hysteria2 && !isEmpty(node.hysteria_obfs_type)) ? {
				type: node.hysteria_obfs_type,
				password: node.hysteria_obfs_password
			} : null),
		auth: (is_hysteria1 && node.hysteria_auth_type === 'base64') ? node.hysteria_auth_payload : null,
		auth_str: (is_hysteria1 && node.hysteria_auth_type === 'string') ? node.hysteria_auth_payload : null,
		recv_window_conn: is_hysteria1 ? strToInt(node.hysteria_recv_window_conn) : null,
		recv_window: is_hysteria1 ? strToInt(node.hysteria_revc_window) : null,
		disable_mtu_discovery: is_hysteria1 ? strToBool(node.hysteria_disable_mtu_discovery) : null,
		/* Hysteria2 only */
		bbr_profile: is_hysteria2 ? (node.hysteria2_bbr_profile || null) : null,
		brutal_debug: is_hysteria2 ? strToBool(node.hysteria2_brutal_debug) : null,
		disable_chrome_parrot: is_hysteria2 ? strToBool(node.hysteria2_disable_chrome_parrot) : null,
		realm: hysteria_realm ? {
			server_url: node.hysteria2_realm_server_url,
			token: node.hysteria2_realm_token,
			realm_id: node.hysteria2_realm_id,
			stun_servers: normalizeList(node.hysteria2_realm_stun_servers),
			ip_version: strToInt(node.hysteria2_realm_ip_version),
			port_mapping: strToBool(node.hysteria2_realm_port_mapping) ? {
				enabled: true,
				timeout: strToTime(node.hysteria2_realm_port_mapping_timeout),
				lifetime: strToTime(node.hysteria2_realm_port_mapping_lifetime)
			} : null
		} : null,
		/* Shadowsocks */
		method: node.shadowsocks_encrypt_method,
		plugin: node.shadowsocks_plugin,
		plugin_opts: node.shadowsocks_plugin_opts,
		/* ShadowTLS / Socks */
		version: (node.type === 'shadowtls') ? strToInt(node.shadowtls_version) : ((node.type === 'socks') ? node.socks_version : null),
		/* SSH */
		client_version: node.ssh_client_version,
		host_key: node.ssh_host_key,
		host_key_algorithms: node.ssh_host_key_algo,
		private_key: node.ssh_priv_key,
		private_key_passphrase: node.ssh_priv_key_pp,
		/* Tuic */
		uuid: node.uuid,
		congestion_control: node.tuic_congestion_control,
		udp_relay_mode: node.tuic_udp_relay_mode,
		udp_over_stream: strToBool(node.tuic_udp_over_stream),
		zero_rtt_handshake: strToBool(node.tuic_enable_zero_rtt),
		heartbeat: strToTime(node.tuic_heartbeat),
		/* VLESS / VMess */
		flow: node.vless_flow,
		encryption: (node.type === 'vless') ? node.vless_encryption : null,
		alter_id: strToInt(node.vmess_alterid),
		security: node.vmess_encrypt,
		global_padding: strToBool(node.vmess_global_padding),
		authenticated_length: strToBool(node.vmess_authenticated_length),
		packet_encoding: node.packet_encoding,

		multiplex: (node.multiplex === '1') ? {
			enabled: true,
			protocol: node.multiplex_protocol,
			max_connections: strToInt(node.multiplex_max_connections),
			min_streams: strToInt(node.multiplex_min_streams),
			max_streams: strToInt(node.multiplex_max_streams),
			padding: strToBool(node.multiplex_padding),
			brutal: (node.multiplex_brutal === '1') ? {
				enabled: true,
				up_mbps: strToInt(node.multiplex_brutal_up),
				down_mbps: strToInt(node.multiplex_brutal_down)
			} : null
		} : null,
		tls: (node.tls === '1') ? {
			enabled: true,
			server_name: node.tls_sni,
			insecure: strToBool(node.tls_insecure),
			alpn: node.tls_alpn,
			min_version: node.tls_min_version,
			max_version: node.tls_max_version,
			cipher_suites: node.tls_cipher_suites,
			certificate_path: node.tls_cert_path,
			fragment: strToBool(node.tls_fragment),
			fragment_fallback_delay: strToBool(node.tls_fragment) ?
				strToDuration(node.tls_fragment_fallback_delay) : null,
			record_fragment: strToBool(node.tls_record_fragment),
			spoof: tls_spoof_host,
			spoof_method: (tls_spoof_host && !isEmpty(node.tls_spoof_method)) ?
				node.tls_spoof_method : null,
			ech: (node.tls_ech === '1') ? {
				enabled: true,
				config: node.tls_ech_config,
				config_path: node.tls_ech_config_path
			} : null,
			utls: (!isEmpty(node.tls_utls) || tls_reality_on) ? {
				enabled: true,
				fingerprint: isEmpty(node.tls_utls) ? 'chrome' : node.tls_utls
			} : null,
			reality: (node.tls_reality === '1') ? {
				enabled: true,
				public_key: node.tls_reality_public_key,
				short_id: node.tls_reality_short_id
			} : null,
			tls_tricks: (tls_tricks_sni || !isEmpty(tls_tricks_padding)) ? {
				mixedcase_sni: tls_tricks_sni,
				padding_mode: (!isEmpty(tls_tricks_padding)) ? 'random' : null,
				padding_size: tls_tricks_padding
			} : null
		} : null,
		transport: !isEmpty(node.transport) ? {
			type: node.transport,
			host: node.http_host || node.httpupgrade_host || node.xhttp_host,
			path: node.http_path || node.ws_path || node.xhttp_path,
			headers: node.ws_host ? {
				Host: node.ws_host
			} : (is_xhttp ? xhttp_headers(node.xhttp_headers) : null),
			method: (node.transport === 'http') ? node.http_method : null,
			max_early_data: strToInt(node.websocket_early_data),
			early_data_header_name: node.websocket_early_data_header,
			service_name: node.grpc_servicename,
			idle_timeout: strToTime(node.http_idle_timeout),
			ping_timeout: strToTime(node.http_ping_timeout),
			permit_without_stream: strToBool(node.grpc_permit_without_stream),

			mode: is_xhttp ? (node.xhttp_mode || null) : null,
			domain_strategy: is_xhttp ? (node.xhttp_domain_strategy || null) : null,
			x_padding_bytes: is_xhttp ? xhttpPadding(node.xhttp_padding_bytes) : null,
			no_grpc_header: is_xhttp ? strToBool(node.xhttp_no_grpc_header) : null,
			sc_max_each_post_bytes: is_xhttp ? rangeValue(node.xhttp_sc_max_each_post_bytes) : null,
			sc_min_posts_interval_ms: is_xhttp ? rangeValue(node.xhttp_sc_min_posts_interval_ms) : null,
			sc_max_buffered_posts: is_xhttp ? strToInt(node.xhttp_sc_max_buffered_posts) : null,
			sc_stream_up_server_secs: is_xhttp ? rangeValue(node.xhttp_sc_stream_up_server_secs) : null,
			no_sse_header: is_xhttp ? strToBool(node.xhttp_no_sse_header) : null,
			uplink_http_method: is_xhttp ? xhttp_uplink_method(node.xhttp_method, xhttp_packet_up) : null,

			x_padding_obfs_mode: is_xhttp ? strToBool(node.xhttp_x_padding_obfs_mode) : null,
			x_padding_placement: is_xhttp ? (node.xhttp_x_padding_placement || null) : null,
			x_padding_key: is_xhttp ? (node.xhttp_x_padding_key || null) : null,
			x_padding_header: is_xhttp ? (node.xhttp_x_padding_header || null) : null,
			x_padding_method: is_xhttp ? (node.xhttp_x_padding_method || null) : null,

			session_placement: is_xhttp ? (node.xhttp_session_placement || null) : null,
			session_key: is_xhttp ? (node.xhttp_session_key || null) : null,

			seq_placement: is_xhttp ? (node.xhttp_seq_placement || null) : null,
			seq_key: is_xhttp ? (node.xhttp_seq_key || null) : null,

			uplink_data_placement: is_xhttp ? xhttp_uplink_data_placement(node.xhttp_uplink_data_placement, xhttp_packet_up) : null,
			uplink_data_key: is_xhttp ? (node.xhttp_uplink_data_key || null) : null,
			uplink_chunk_size: is_xhttp ? strToInt(node.xhttp_uplink_chunk_size) : null,

			download: (is_xhttp && (node.xhttp_download_host || node.xhttp_download_path || node.xhttp_download_server)) ? {
				host: node.xhttp_download_host || null,
				path: node.xhttp_download_path || null,
				headers: xhttp_headers(node.xhttp_download_headers),
				domain_strategy: node.xhttp_download_domain_strategy || null,
				x_padding_bytes: xhttpPadding(node.xhttp_download_padding_bytes || node.xhttp_padding_bytes),
				uplink_http_method: xhttp_uplink_method(node.xhttp_download_method, xhttp_packet_up),
				no_grpc_header: strToBool(node.xhttp_download_no_grpc_header),
				no_sse_header: strToBool(node.xhttp_download_no_sse_header),
				sc_max_each_post_bytes: rangeValue(node.xhttp_download_sc_max_each_post_bytes),
				sc_min_posts_interval_ms: rangeValue(node.xhttp_download_sc_min_posts_interval_ms),
				sc_max_buffered_posts: strToInt(node.xhttp_download_sc_max_buffered_posts),
				sc_stream_up_server_secs: rangeValue(node.xhttp_download_sc_stream_up_server_secs),

				x_padding_obfs_mode: strToBool(node.xhttp_download_x_padding_obfs_mode),
				x_padding_placement: node.xhttp_download_x_padding_placement || null,
				x_padding_key: node.xhttp_download_x_padding_key || null,
				x_padding_header: node.xhttp_download_x_padding_header || null,
				x_padding_method: node.xhttp_download_x_padding_method || null,

				session_placement: node.xhttp_download_session_placement || null,
				session_key: node.xhttp_download_session_key || null,

				seq_placement: node.xhttp_download_seq_placement || null,
				seq_key: node.xhttp_download_seq_key || null,

				uplink_data_placement: xhttp_uplink_data_placement(node.xhttp_download_uplink_data_placement, xhttp_packet_up),
				uplink_data_key: node.xhttp_download_uplink_data_key || null,
				uplink_chunk_size: strToInt(node.xhttp_download_uplink_chunk_size),

				xmux: (node.xhttp_download_xmux_max_concurrency || node.xhttp_download_xmux_max_connections ||
					node.xhttp_download_xmux_c_max_reuse_times || node.xhttp_download_xmux_h_max_request_times ||
					node.xhttp_download_xmux_h_max_reusable_secs || node.xhttp_download_xmux_h_keep_alive_period) ? normalize_xmux({
					max_concurrency: node.xhttp_download_xmux_max_concurrency,
					max_connections: rangeValue(node.xhttp_download_xmux_max_connections),
					c_max_reuse_times: rangeValue(node.xhttp_download_xmux_c_max_reuse_times),
					h_max_request_times: node.xhttp_download_xmux_h_max_request_times,
					h_max_reusable_secs: node.xhttp_download_xmux_h_max_reusable_secs,
					h_keep_alive_period: strToInt(node.xhttp_download_xmux_h_keep_alive_period)
				}) : null,

				/* hiddify-core's xhttp download leg always dials its own
				   server, an empty one is not inherited from the main leg */
				server: node.xhttp_download_server || node.address,
				server_port: strToInt(node.xhttp_download_server_port) || strToInt(node.port),
				tls: (node.xhttp_download_tls === '1') ? {
					enabled: true,
					server_name: node.xhttp_download_tls_server_name,
					alpn: node.xhttp_download_tls_alpn,
					insecure: strToBool(node.xhttp_download_tls_insecure)
				} : null,
				detour: node.xhttp_download_detour || null
			} : null,

			xmux: is_xhttp ? normalize_xmux({
				max_concurrency: node.xhttp_xmux_max_concurrency,
				max_connections: rangeValue(node.xhttp_xmux_max_connections),
				c_max_reuse_times: rangeValue(node.xhttp_xmux_c_max_reuse_times),
				h_max_request_times: node.xhttp_xmux_h_max_request_times,
				h_max_reusable_secs: node.xhttp_xmux_h_max_reusable_secs,
				h_keep_alive_period: strToInt(node.xhttp_xmux_h_keep_alive_period)
			}) : null
		} : null,
		udp_over_tcp: (node.udp_over_tcp === '1') ? {
			enabled: true,
			version: strToInt(node.udp_over_tcp_version)
		} : null,
		tcp_fast_open: strToBool(node.tcp_fast_open),
		tcp_multi_path: strToBool(node.tcp_multi_path),
		udp_fragment: strToBool(node.udp_fragment)
	};

	return outbound;
}



/* Config helper end */

const config = {};

function outbound_tag_defined(tag) {
	for (let out in (config.outbounds || []))
		if (out && out.tag === tag)
			return true;

	for (let ep in (config.endpoints || []))
		if (ep && ep.tag === tag)
			return true;

	return false;
}

/* Log */
config.log = {
	disabled: false,
	level: log_level,
	output: RUN_DIR + '/hiddify-core-c.log',
	timestamp: true
};

/* NTP */
if (!isEmpty(ntp_server))
	config.ntp = {
		enabled: true,
		server: ntp_server,
		detour: 'direct-out',
		domain_resolver: 'default-dns',
	};

let hp_app_dns_rules = [];
/* DNS start */
/* Default settings */
config.dns = {
	servers: [
		{
			tag: 'default-dns',
			type: 'udp',
			server: wan_dns,
			detour: self_mark ? 'direct-out' : null
		},
		{
			tag: 'system-dns',
			type: 'local',
			detour: self_mark ? 'direct-out' : null
		}
	],
	rules: [],
	strategy: dns_default_strategy,
	client_subnet: null
};

/* The configured servers are one group, the strategy decides how they are queried */
function push_dns_group(tag, server_list, default_protocol, detour, resolver_strategy) {
	const base = {
		domain_resolver: {
			server: 'default-dns',
			strategy: resolver_strategy
		},
		detour: detour
	};

	if (!length(server_list))
		return;

	/* a single server needs no group around it */
	if (length(server_list) === 1) {
		push(config.dns.servers, {
			tag,
			...base,
			...parse_dnsserver(server_list[0], default_protocol)
		});
		return;
	}

	const member_tags = [];
	let member_idx = 0;

	for (let addr in server_list) {
		const member_tag = `${tag}-${member_idx}`;
		member_idx++;

		push(config.dns.servers, {
			tag: member_tag,
			...base,
			...parse_dnsserver(addr, default_protocol)
		});
		push(member_tags, member_tag);
	}

	/* hiddify-core uses the "group" transport instead of the legacy
	   "fallback" one, the strategy is expressed through "mode" */
	push(config.dns.servers, {
		tag,
		type: 'group',
		servers: member_tags,
		mode: dns_fallback_strategy
	});
}

if (tailscale_enabled) {
	/* MagicDNS: the tailscale DNS server only answers tailnet hosts, the rule
	   has to be evaluated before every other DNS rule */
	push(config.dns.servers, {
		type: 'tailscale',
		tag: 'tailscale-dns',
		endpoint: tailscale_tag
	});
	push(config.dns.rules, {
		preferred_by: 'tailscale-dns',
		action: 'route',
		server: 'tailscale-dns'
	});

	/* the endpoint also works without a proxy node */
	if (isEmpty(main_node))
		config.dns.final = 'default-dns';
}

if (!isEmpty(main_node)) {
	/* Main DNS */
	push_dns_group('main-dns', dns_server, 'tcp', main_out_tag,
		(ipv6_support !== '1') ? 'ipv4_only' : null);
	config.dns.final = 'main-dns';
  /* HP_PROXY_IPV4_DNS_V3 仅IPv4域名：必须在兜底 evaluate/respond 之前，否则 AAAA 先被回答、reject 轮不到。 */
  if (length(proxy_ipv4_domain_list)) {
    push(config.dns.rules, {
      rule_set: 'proxy-ipv4-domain',
      query_type: [28, 64, 65],
      action: 'reject'
    });
    push(config.dns.rules, {
      rule_set: 'proxy-ipv4-domain',
      action: 'route',
      server: 'main-dns',
    });
  }
  if (length(direct_ipv4_domain_list)) {
    push(config.dns.rules, {
      rule_set: 'direct-ipv4-domain',
      query_type: [28, 64, 65],
      action: 'reject'
    });
    push(config.dns.rules, {
      rule_set: 'direct-ipv4-domain',
      action: 'route',
      server: (routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns',
    });
  }
  /* HP_PROXY_IPV4_DNS_V3_END */

	if (length(direct_domain_list))
		push(config.dns.rules, {
			rule_set: 'direct-domain',
			action: 'route',
			server: (routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns'
		});

	/* Filter out SVCB/HTTPS queries for "exquisite" Apple devices */
	if (length(proxy_domain_list))
		push(config.dns.rules, {
			rule_set: 'proxy-domain',
			query_type: [64, 65],
			action: 'reject'
		});

	push(config.dns.rules, { _hp_app_dns_anchor: true });
	if (routing_mode === 'bypass_mainland_china') {
		push_dns_group('china-dns', china_dns_server, 'udp',
			self_mark ? 'direct-out' : null, 'prefer_ipv6');

		if (length(proxy_domain_list))
			push(config.dns.rules, {
				rule_set: 'proxy-domain',
				action: 'route',
				server: 'main-dns'
			});

		push(config.dns.rules, {
			rule_set: 'geosite-cn',
			action: 'route',
			server: 'china-dns'
		});

		/* Known foreign domains are answered by the remote resolver at once */
		push(config.dns.rules, {
			rule_set: 'geosite-noncn',
			action: 'route',
			server: 'main-dns'
		});

		/*
		 * Unknown domains: ask the China resolver first, and fall back to the
		 * remote one when the answer is an error or points outside China, so a
		 * poisoned answer never reaches an app. The accepted answer is returned
		 * from the evaluated response, so it costs no second query.
		 */
		push(config.dns.rules, {
			query_type: [ 1, 28 ],
			action: 'evaluate',
			server: 'china-dns',
			tag: 'cn-answer',
			timeout: '3s'
		});
		push(config.dns.rules, {
			query_type: [ 1, 28 ],
			match_response: 'cn-answer',
			response_rcode: 'NOERROR',
			invert: true,
			action: 'evaluate',
			server: 'main-dns',
			tag: 'fallback-rcode'
		});
		push(config.dns.rules, {
			query_type: [ 1, 28 ],
			match_response: 'cn-answer',
			rule_set: 'geoip-cn',
			invert: true,
			action: 'evaluate',
			server: 'main-dns',
			tag: 'fallback-ip'
		});
		push(config.dns.rules, {
			match_response: 'fallback-rcode',
			action: 'respond'
		});
		push(config.dns.rules, {
			match_response: 'fallback-ip',
			action: 'respond'
		});
		push(config.dns.rules, {
			match_response: 'cn-answer',
			action: 'respond'
		});
	}
}

/* DNS end */

/* Inbound start */
config.inbounds = [];

push(config.inbounds, {
	type: 'direct',
	tag: 'dns-in',
	listen: '::',
	listen_port: int(dns_port)
});

push(config.inbounds, {
	type: 'mixed',
	tag: 'mixed-in',
	listen: '::',
	listen_port: int(mixed_port),
	udp_timeout: strToTime(udp_timeout),
	set_system_proxy: false
});

if (match(proxy_mode, /redirect/))
	push(config.inbounds, {
		type: 'redirect',
		tag: 'redirect-in',

		listen: '::',
		listen_port: int(redirect_port)
	});
if (match(proxy_mode, /tproxy/) && !isEmpty(tproxy_port))
	push(config.inbounds, {
		type: 'tproxy',
		tag: 'tproxy-in',

		listen: '::',
		listen_port: int(tproxy_port),
		network: 'udp',
		udp_timeout: strToTime(udp_timeout)
	});
if (match(proxy_mode, /tun/))
	push(config.inbounds, {
		type: 'tun',
		tag: 'tun-in',

		interface_name: tun_name,
		address: (ipv6_support === '1') ? [tun_addr4, tun_addr6] : [tun_addr4],
		mtu: strToInt(tun_mtu),
		auto_route: false,
		udp_timeout: strToTime(udp_timeout)
	});
/* Inbound end */

/* Outbound start */
config.endpoints = [];

/* Tailscale endpoint */
if (tailscale_enabled)
	push(config.endpoints, {
		type: 'tailscale',
		tag: tailscale_tag,
		/* Talk to the coordination server and the peers directly: the
		   transparent proxy would otherwise intercept these connections and
		   the node never reaches the login state. */
		routing_mark: strToInt(self_mark),
		/* Resolve the coordination server with the WAN resolver instead of the
		   mainland one, which may answer with an unreachable address. */
		domain_resolver: {
			server: 'default-dns',
			strategy: dns_default_strategy
		},
		state_directory: HP_DIR + '/tailscale',
		taildrop_directory: HP_DIR + '/tailscale/taildrop',
		auth_key: tailscale_auth_key,
		control_url: tailscale_control_url,
		hostname: tailscale_hostname,
		accept_routes: tailscale_accept_routes,
		exit_node: tailscale_exit_node,
		exit_node_allow_lan_access: !isEmpty(tailscale_exit_node) ?
			tailscale_exit_node_allow_lan_access : null,
		advertise_routes: length(tailscale_advertise_routes) ? tailscale_advertise_routes : null,
		advertise_exit_node: tailscale_advertise_exit_node,
		listen_port: strToInt(tailscale_listen_port)
	});

/* Default outbounds */
config.outbounds = [
	{
		type: 'direct',
		tag: 'direct-out',
		routing_mark: strToInt(self_mark)
	},
	{
		type: 'block',
		tag: 'block-out'
	}
];

/* HP_EP_PICK2：MASQUE / WARP / WireGuard 节点每个都是常驻隧道（QUIC 连接 + 用户态网络栈），服务启动时全部建立。
 * 测速组 / 分流节点组里放几十上百个，会把路由器 CPU / 内存拖垮：服务显示“运行中”，但 DNS 和所有连接都超时（国内外全断）。
 * 每个在用的组最多启用 N 个（默认 3：RT-AC42U 只有 256MB 内存；homeproxy.config.hp_tunnel_cap 可改，0 = 不限）。
 * 不是盲选“前 N 个”：先去掉完全相同的重复节点，再按测速记录挑——上次测得通的优先（延迟低的在前），没测过的其次，
 * 测不通的排最后（失败超过 24 小时重新给机会）。测速记录由直连保护 hp_guard.sh 在核心运行时从 Clash API 读取，
 * 存在 /etc/homeproxy/tunnel-health.json。名字带 (CN) / [CN] / 🇨🇳 的、或每日测速测出出口在中国的隧道节点直接排除。
 * 每天凌晨 hp_tunnel_scan.sh 会把所有候选隧道节点分批全部实测一遍（hp_scan_all=1 时这里不限量、也不排除测不通的）。 */
const hp_ep_cap_max = (() => {
	const v = uci.get(uciconfig, ucimain, 'hp_tunnel_cap');
	return (v != null && match('' + v, /^[0-9]+$/)) ? +v : 3;
})();
const hp_tun_health = (() => {
	try {
		const j = json(readfile(HP_DIR + '/tunnel-health.json') || '{}');
		return (type(j) === 'object') ? j : {};
	} catch (e) {
		return {};
	}
})();
const hp_tun_now = time();
/* HP_OVPN_STABLE_PICK：同一测速状态里，本地双跳订阅「🛡稳定」榜的节点先占名额（面板：路由设置 → 隧道节点优先放稳定榜节点） */
const hp_tun_prefer_stable = (uci.get(uciconfig, ucimain, 'hp_ovpn_prefer_stable') !== '0');
const hp_scan_all = uci.get(uciconfig, ucimain, 'hp_scan_all') === '1';
function hp_tun_cn_label(l) {
	return !!match('' + (l || ''), /\([Cc][Nn]\)|（CN）|\[CN\]|🇨🇳|^[ \t]*CN([ \t_|-]|$)/);
}
const hp_tun_state = { tags: {}, spare: {}, keys: {} };
/* 节点指纹：订阅更新后同一个节点 ID 可能换成了别的服务器（VPNGate 名次一变就会这样），旧测速记录不能再套用。
 * 记录里带指纹 k，配置变了指纹就对不上 → 当成没测过。hp_tunnel_health.uc / hp_tunnel_scan.uc 用同样的算法。 */
function hp_tun_fp(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++)
		h = (h * 33 + ord(str, i)) % 4294967296;
	return sprintf('%08x', h);
}
function hp_tun_rec(id, fp) {
	const h = hp_tun_health[id];
	return (type(h) === 'object' && (!length(h.k) || h.k === fp)) ? h : {};
}
const hp_ep_cap_seen = {};
function hp_ep_cap_log(msg) {
	try {
		const t = localtime();
		const fh = require('fs').open(RUN_DIR + '/homeproxy.log', 'a');
		if (fh) {
			fh.write(sprintf('%04d-%02d-%02d %02d:%02d:%02d [DAEMON] %s\n', t.year, t.mon, t.mday, t.hour, t.min, t.sec, msg));
			fh.close();
		}
	} catch (e) {}
	warn('homeproxy: ' + msg + '\n');
}
function hp_tun_rank(h) {
	if (type(h) !== 'object' || !length(h.s))
		return 1;
	if (h.s === 'good')
		return 0;
	if (h.s === 'bad' && hp_tun_now - (+h.t || 0) > 86400)
		return 1;
	return (h.s === 'bad') ? 2 : 1;
}
function hp_tun_key(cfg) {
	let k = [];
	for (let n in sort(keys(cfg))) {
		if (substr(n, 0, 1) === '.' || n === 'label' || n === 'grouphash')
			continue;
		let v = cfg[n];
		if (type(v) === 'array')
			v = join(',', v);
		if (n === 'masque_link')
			v = replace('' + v, /#.*$/, '');
		push(k, n + '=' + v);
	}
	return join('&', k);
}
/* full=true（仅 WARP 载体组）：全量启用，不按测速记录/上限截断；完全重复去重与 CN 出口排除仍保留。 */
function hp_ep_cap(list, where, full) {
	if (type(list) !== 'array')
		return list;
	let tun = [], seen_key = {}, dup = {}, ndup = 0, idx = 0, ncn = 0;
	for (let id in list) {
		const cfg = uci.get_all(uciconfig, id) || {};
		if (!hp_node_is_endpoint(cfg))
			continue;
		const key = hp_tun_key(cfg), fp = hp_tun_fp(key);
		hp_tun_state.keys[id] = fp;
		const hc = hp_tun_rec(id, fp);
		if (hp_tun_cn_label(cfg.label) ||
		    (!hp_scan_all && hc.s === 'cn' && hp_tun_now - (+hc.t || 0) < 7 * 86400)) {
			dup[id] = true;
			ncn++;
			continue;
		}
		if (seen_key[key]) {
			dup[id] = true;
			ndup++;
			continue;
		}
		seen_key[key] = true;
		push(tun, { id: id, r: hp_tun_rank(hc), d: +hc.d || 99999, i: idx++,
			p: (hp_tun_prefer_stable && match('' + (cfg.label || ''), /稳定#[0-9]/)) ? 0 : 1 });
	}
	if (!length(tun) && !ndup && !ncn)
		return list;
	sort(tun, (a, b) => (a.r - b.r) || (a.p - b.p) || ((a.r === 0) ? (a.d - b.d) : 0) || (a.i - b.i));
	const max = (full || hp_scan_all || !hp_ep_cap_max) ? length(tun) : hp_ep_cap_max;
	/* 测不通的不占名额：有测得通 / 没测过的、或组里还有别的（非隧道）节点时，测不通的一个都不启用；
	   只有组里除此之外什么都没有时才留 1 个，免得整个组变空 */
	let others = 0;
	for (let id in list) {
		const c = uci.get_all(uciconfig, id) || {};
		if (c.type && !hp_node_is_endpoint(c))
			others++;
	}
	let usable = 0;
	for (let x in tun) if (x.r < 2) usable++;
	let keep = {}, cnt = [ 0, 0, 0 ], spare = 0, n = 0;
	for (let j = 0; j < length(tun); j++) {
		const allow = full || hp_scan_all || tun[j].r < 2 || (!usable && !others && n === 0);
		if (n < max && allow) {
			keep[tun[j].id] = true;
			cnt[tun[j].r]++;
			n++;
			hp_tun_state.tags[node_out_tag(tun[j].id)] = tun[j].id;
		} else if (tun[j].r < 2)
			spare++;
	}
	hp_tun_state.spare[where] = full ? 0 : spare;
	let out = [];
	for (let id in list) {
		if (dup[id])
			continue;
		const cfg = uci.get_all(uciconfig, id) || {};
		if (hp_node_is_endpoint(cfg) && !keep[id])
			continue;
		push(out, id);
	}
	try {
		writefile(RUN_DIR + '/hp-tunnels.json', sprintf('%J', hp_tun_state));
	} catch (e) {}
	const skipped = length(tun) - (cnt[0] + cnt[1] + cnt[2]);
	if ((skipped || ndup || ncn) && !hp_ep_cap_seen[where] && !hp_scan_all) {
		hp_ep_cap_seen[where] = true;
		hp_ep_cap_log(full
			? sprintf('%s：%d 个 MASQUE/WARP/WireGuard/OpenVPN 隧道节点全量启用 %d 个（完全重复的 %d 个已去掉，出口在中国 / 名字带 CN 的 %d 个已排除），不按测速记录截断。',
				where, length(tun), cnt[0] + cnt[1] + cnt[2], ndup, ncn)
			: sprintf('%s：%d 个 MASQUE/WARP/WireGuard/OpenVPN 隧道节点（完全重复的 %d 个已去掉，出口在中国 / 名字带 CN 的 %d 个已排除），按测速记录启用 %d 个：测得通 %d、没测过 %d、测不通 %d；其余 %d 个跳过（上限 hp_tunnel_cap=%d）。',
				where, length(tun), ndup, ncn, cnt[0] + cnt[1] + cnt[2], cnt[0], cnt[1], cnt[2], skipped, hp_ep_cap_max));
	}
	return out;
}
if (main_node === 'urltest')
	main_urltest_nodes = hp_ep_cap(main_urltest_nodes, '主节点自动测速组');
else if (main_node === 'fallback')
	main_fallback_nodes = hp_ep_cap(main_fallback_nodes, '主节点故障转移组');
else if (main_node === 'balancer')
	main_balancer_nodes = hp_ep_cap(main_balancer_nodes, '主节点负载均衡组');
/* HP_EP_PICK2 end */

/* Main outbounds */
if (!isEmpty(main_node)) {
	let group_nodes = [];

	if (main_node === 'urltest') {
		const main_urltest_interval = uci.get(uciconfig, ucimain, 'main_urltest_interval');
		const main_urltest_tolerance = uci.get(uciconfig, ucimain, 'main_urltest_tolerance');

		push(config.outbounds, {
			type: 'urltest',
			tag: 'main-out',
			outbounds: map(main_urltest_nodes, (k) => node_out_tag(k)),
			interval: strToTime(main_urltest_interval),
			tolerance: strToInt(main_urltest_tolerance),
			/* keep the selected node until it fails instead of always picking the fastest */
			mode: strToBool(uci.get(uciconfig, ucimain, 'main_urltest_failover')) ? 'failover' : null,
			interrupt_exist_connections: strToBool(uci.get(uciconfig, ucimain, 'main_urltest_interrupt_exist_connections')),
			idle_timeout: (strToInt(main_urltest_interval) > 1800) ? `${main_urltest_interval * 2}s` : null,
		});
		group_nodes = main_urltest_nodes;
	} else if (main_node === 'fallback') {
		/* the members are dialed in order, the first that connects is used */
		push(config.outbounds, {
			type: 'fallback',
			tag: 'main-out',
			outbounds: map(main_fallback_nodes, (k) => node_out_tag(k))
		});
		group_nodes = main_fallback_nodes;
	} else if (main_node === 'balancer') {
		/*
		 * The members and their delays come from the background monitoring, the
		 * group keeps no test schedule of its own.
		 */
		push(config.outbounds, {
			type: 'balancer',
			tag: 'main-out',
			outbounds: map(main_balancer_nodes, (k) => node_out_tag(k)),
			strategy: uci.get(uciconfig, ucimain, 'main_balancer_strategy') || 'round-robin',
			interrupt_exist_connections: strToBool(uci.get(uciconfig, ucimain, 'main_balancer_interrupt_exist_connections'))
		});
		group_nodes = main_balancer_nodes;
	} else {
		const main_node_cfg = uci.get_all(uciconfig, main_node) || {};
		if (hp_node_is_endpoint(main_node_cfg)) {
			push(config.endpoints, generate_endpoint(main_node_cfg));
			config.endpoints[length(config.endpoints)-1].tag = main_out_tag;
		} else {
			push(config.outbounds, generate_outbound(main_node_cfg));
			config.outbounds[length(config.outbounds)-1].tag = main_out_tag;
		}
	}

	for (let i in group_nodes) {
		const group_node = uci.get_all(uciconfig, i) || {};

		/* a node may already be emitted (main node, app rules) */
		if (isEmpty(group_node.type) || outbound_tag_defined(node_out_tag(i)))
			continue;

		if (hp_node_is_endpoint(group_node)) {
			push(config.endpoints, generate_endpoint(group_node));
			config.endpoints[length(config.endpoints)-1].tag = node_out_tag(i);
		} else {
			push(config.outbounds, generate_outbound(group_node));
			config.outbounds[length(config.outbounds)-1].tag = node_out_tag(i);
		}
	}
}

/* Outbound end */

/* Application routing helper start */

/*
 * The access control lists end up as ip_cidr / source_ip_cidr in the core
 * configuration. A single invalid entry makes sing-box reject the whole
 * configuration, and the service then fails to start with a generic error, so
 * every entry is validated first (cidr4/cidr6 also accept a bare address).
 * The syntax is narrowed as well: ubox accepts a few forms the core does not,
 * like a trailing slash without a prefix length.
 */
function valid_ip_list(values) {
	let valid = [];

	for (let value in values) {
		const addr = trim(value);
		if (isEmpty(addr))
			continue;

		if (match(addr, /^[0-9a-fA-F:.]+(\/[0-9]{1,3})?$/) &&
		    (validation('cidr4', addr) || validation('cidr6', addr))) {
			push(valid, addr);
			continue;
		}

		warn(`homeproxy: ignoring the invalid address "${addr}" of the access control lists.\n`);
	}

	return valid;
}

function rule_set_defined(tag) {
	for (let rs in config.route.rule_set)
		if (rs.tag === tag)
			return true;

	return false;
}

function add_node_outbound(id) {
	if (isEmpty(id) || outbound_tag_defined(node_out_tag(id)))
		return;

	const cfg = uci.get_all(uciconfig, id) || {};
	if (isEmpty(cfg.type))
		return;

	if (hp_node_is_endpoint(cfg))
		push(config.endpoints, generate_endpoint(cfg));
	else
		push(config.outbounds, generate_outbound(cfg));
}

function hp_vnl_raw(list) {
	let nodes = [];

	for (let id in normalizeList(list)) {
		const cfg = uci.get_all(uciconfig, id);

		if (!isEmpty(id) && type(cfg) === 'object' && !isEmpty(cfg.type) && !(id in nodes))
			push(nodes, id);
	}

	return nodes;
}

/* HP_EP_CAP：分流规则的测速 / 故障转移 / 负载均衡组同样限制隧道节点数量 */
function valid_node_list(list) {
	return hp_ep_cap(hp_vnl_raw(list), '分流规则节点组');
}

/* HP_OVPN_AUTO_V1：分流规则的节点选「OpenVPN 自动测速组」（node=hp-ovpn-auto）时，生成配置那一刻现场收集
 * 全部 OpenVPN 节点（订阅更新增删节点后自动同步，不用改 uci），几条规则共用一个测速组 hp-ovpn-auto-ut。
 * 面板选项：
 *   规则里「OpenVPN 全部不可用时退回主节点」hp_ovpn_fallback（默认开）：开 → 用 hp-ovpn-auto-out = 故障转移[测速组, 主节点]；
 *   客户端设置 → 路由设置：hp_ovpn_auto_interval 测速间隔（秒，统一 1800=30 分钟，旧短间隔不再生效）、hp_ovpn_auto_tolerance 容差（毫秒，默认 150）。
 * 主节点 main-out 永远不放 OpenVPN 节点（订阅拉取另走本机混合入口经主代理组）。节点仍经 hp_ep_cap 去重 / 排除 CN / 限量。
 * 每次生成都在 /var/run/homeproxy/homeproxy.log 写一行结果（找到几个、启用几个、或为什么退回主节点）。 */
let hp_ovpn_auto_ut = null;
/* Clash 面板「组」里显示的中文组名（hp-netq / set-ovpn-auto-rules.sh 也按这两个名字找） */
const HP_OVPN_UT_TAG = 'OpenVPN自动测速组', HP_OVPN_OUT_TAG = 'OpenVPN故障转移组';
function hp_ovpn_auto_ids() {
	let ids = [];
	uci.foreach(uciconfig, ucinode, (n) => {
		if (n.type !== 'masque')
			return;
		const o = hp_masque_node(n, 'probe');
		if (type(o) === 'object' && o.type === 'openvpn-client')
			push(ids, n['.name']);
	});
	return ids;
}
function hp_ovpn_auto_outbound(cfg) {
	if (hp_ovpn_auto_ut == null) {
		const all = hp_ovpn_auto_ids();
		hp_tun_state.ovpn = HP_OVPN_UT_TAG;	/* 自动补充（hp_tunnel_health.uc）按这个组名检查 */
		const ids = hp_ep_cap(hp_vnl_raw(all), '分流规则 OpenVPN 自动测速组');
		if (!length(ids)) {
			hp_ovpn_auto_ut = '';
			hp_ep_cap_log(length(all) ?
				sprintf('分流规则 OpenVPN 自动测速组：%d 个 OpenVPN 节点全部被排除（重复 / 出口在中国 / 名字带 CN，详见上一行），用到它的规则改走主节点。', length(all)) :
				'分流规则 OpenVPN 自动测速组：当前没有 OpenVPN 节点，用到它的规则改走主节点。');
		} else {
			hp_ovpn_auto_ut = HP_OVPN_UT_TAG;
			const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
			if (!outbound_tag_defined(hp_ovpn_auto_ut))
				push(config.outbounds, {
					type: 'urltest',
					tag: hp_ovpn_auto_ut,
					outbounds: map(ids, (k) => node_out_tag(k)),
					url: 'https://www.google.com/generate_204',
					interval: '60m', idle_timeout: '30m' /* HP_URLTEST_INTERVAL_60M */,
					tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
				});
			for (let id in ids)
				add_node_outbound(id);
			hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组：找到 %d 个 OpenVPN 节点，启用 %d 个（组名：%s）。', length(all), length(ids), HP_OVPN_UT_TAG));
		}
	}
	if (!length(hp_ovpn_auto_ut))
		return main_out_tag;
	if (cfg.hp_ovpn_fallback === '0')
		return hp_ovpn_auto_ut;
	if (!outbound_tag_defined(HP_OVPN_OUT_TAG))
		push(config.outbounds, {
			type: 'fallback',
			tag: HP_OVPN_OUT_TAG,
			outbounds: [ hp_ovpn_auto_ut, main_out_tag ]
		});
	return HP_OVPN_OUT_TAG;
}
/* HP_OVPN_GRP_V1：按内容分开的 OpenVPN 测速组（面板：客户端设置 → 路由设置 →「多个 OpenVPN 自动测速组」）。
 * 分流规则节点选 hp-ovpn-auto-1/2/3 → 各自的测速组「OpenVPN自动测速组-名称」（规则开了退回主节点时外面再套「OpenVPN故障转移组-名称」）。
 * 每组按「订阅」（节点的 grouphash）或「名称关键字」（节点名里含有）挑 OpenVPN 节点；
 * 两样都没填的组 = 其它组没挑走的 OpenVPN 节点（默认「家宽」就是这样：视频、双跳挑剩下的）。关键字填 - 表示不按关键字。
 * 组关掉、或一个节点都没挑到时，这条规则改用原来的「OpenVPN 自动测速组」（全部 OpenVPN 节点），不会断。
 * 每组单独受「隧道节点上限」限制；节点都是用到才连（on_demand），没被选中的组不建。 */
const HP_OVPN_GRP_DEF = [ null, { name: '家宽', kw: '' }, { name: '视频', kw: 'YT YouTube 油管 视频' }, { name: '双跳', kw: '纯净# 速度# 稳定# 在线# 评分# 延迟#' } ];
let hp_ovpn_grp_ut = {}, hp_ovpn_grp_tags = {}, hp_ovpn_all_ids = null;
function hp_ovpn_grp_conf(i) {
	const g = (k) => uci.get(uciconfig, ucimain, 'hp_ovpn_g' + i + '_' + k);
	const on = (uci.get(uciconfig, ucimain, 'hp_ovpn_groups') !== '0') && (g('on') !== '0');
	const name = trim('' + (g('name') || '')) || HP_OVPN_GRP_DEF[i].name;
	let subs = g('sub');
	subs = (type(subs) === 'array') ? subs : (length(subs) ? split('' + subs, /[ ,]+/) : []);
	let kwv = g('kw');
	if (kwv == null) kwv = HP_OVPN_GRP_DEF[i].kw;
	const kw = filter(split(lc('' + kwv), /[ ,，、;|]+/), (x) => length(x) && x !== '-');
	let sm = {};
	for (let h in subs) if (match(h, /^[0-9a-f]{32}$/)) sm[h] = true;
	return { i: i, on: on, name: name, subs: sm, kw: kw, filt: (length(keys(sm)) > 0 || length(kw) > 0) };
}
function hp_ovpn_grp_hit(c, n) {
	if (c.subs[n.gh]) return true;
	for (let k in c.kw) if (index(n.lb, k) >= 0) return true;
	return false;
}
function hp_ovpn_grp_pick(i) {
	if (hp_ovpn_all_ids == null) hp_ovpn_all_ids = hp_ovpn_auto_ids();
	const confs = map([ 1, 2, 3 ], (k) => hp_ovpn_grp_conf(k)), c = confs[i - 1];
	let out = [];
	for (let id in hp_ovpn_all_ids) {
		const n = { lb: lc('' + (uci.get(uciconfig, id, 'label') || '')), gh: '' + (uci.get(uciconfig, id, 'grouphash') || '') };
		if (c.filt) {
			if (hp_ovpn_grp_hit(c, n)) push(out, id);
			continue;
		}
		let taken = false;
		for (let o in confs) if (o.i !== i && o.on && o.filt && hp_ovpn_grp_hit(o, n)) { taken = true; break; }
		if (!taken) push(out, id);
	}
	return out;
}
/* HP_OVPN_BAK_V1：每个测速组可以单独选「备用节点」（路由设置 → 测速组 N：备用节点，hp_ovpn_gN_bak，可选任意节点，例如 MASQUE / WARP）。
 * 备用节点自成一个自动测速组「OpenVPN备用节点组-名称」。HP_OVPN_BAK_UT_V1 起：主组和备用组一起测速选快的
 * （「OpenVPN主备测速组-名称」），两个组都判死才退主节点（规则开了「退回主节点」时）；规则关了退回主节点
 * 就只在主组 + 备用组之间选快的。没选备用节点 = 照旧。 */
let hp_ovpn_bak_ut = {};
const HP_OVPN_BAK_TAG = 'OpenVPN备用节点组';
function hp_ovpn_bak_outbound(i) {
	if (hp_ovpn_bak_ut[i] != null)
		return hp_ovpn_bak_ut[i];
	hp_ovpn_bak_ut[i] = '';
	let bak = uci.get(uciconfig, ucimain, 'hp_ovpn_g' + i + '_bak');
	bak = (type(bak) === 'array') ? bak : (length(bak) ? split('' + bak, /[ ,]+/) : []);
	let want = [];
	for (let id in bak) {
		const cfg = uci.get_all(uciconfig, id);
		if (type(cfg) === 'object' && cfg['.type'] === ucinode && cfg.enabled !== '0')
			push(want, id);
	}
	if (!length(want))
		return '';
	const c = hp_ovpn_grp_conf(i), where = '分流规则 OpenVPN 自动测速组-' + c.name + ' 备用节点';
	const ids = hp_ep_cap(hp_vnl_raw(want), where);
	if (!length(ids)) {
		hp_ep_cap_log(sprintf('%s：选了 %d 个备用节点但全部被排除（重复 / 出口在中国 / 不可用），这一组挂了只能退回主节点。', where, length(want)));
		return '';
	}
	let tag = HP_OVPN_BAK_TAG + '-' + c.name;
	if (outbound_tag_defined(tag)) tag += i;
	const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
	push(config.outbounds, {
		type: 'urltest',
		tag: tag,
		outbounds: map(ids, (k) => node_out_tag(k)),
		url: 'https://www.gstatic.com/generate_204',
		interval: '60m', idle_timeout: '30m' /* HP_URLTEST_INTERVAL_60M */,
		tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
	});
	for (let id in ids)
		add_node_outbound(id);
	hp_ovpn_bak_ut[i] = tag;
	hp_ep_cap_log(sprintf('%s：选了 %d 个，启用 %d 个（组名：%s）。这一组的 OpenVPN 全挂了先切到它们。', where, length(want), length(ids), tag));
	return tag;
}
function hp_ovpn_grp_outbound(cfg) {
	const i = +substr(cfg.node, 13);
	if (!(i >= 1 && i <= 3))
		return hp_ovpn_auto_outbound(cfg);
	if (hp_ovpn_grp_ut[i] == null) {
		const c = hp_ovpn_grp_conf(i);
		hp_ovpn_grp_ut[i] = '';
		if (!c.on)
			hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：已关，用到它的规则改用全部 OpenVPN 节点的测速组。', c.name));
		else {
			const picked = hp_ovpn_grp_pick(i), where = '分流规则 OpenVPN 自动测速组-' + c.name;
			const ids = length(picked) ? hp_ep_cap(hp_vnl_raw(picked), where) : [];
			if (!length(ids))
				hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：%s，用到它的规则改用全部 OpenVPN 节点的测速组。', c.name,
					length(picked) ? sprintf('挑到 %d 个但全部被排除（重复 / 出口在中国）', length(picked)) :
					(c.filt ? '按订阅 / 关键字一个 OpenVPN 节点都没挑到' : '其它组挑剩下的 OpenVPN 节点一个都没有')));
			else {
				let tag = HP_OVPN_UT_TAG + '-' + c.name;
				if (hp_ovpn_grp_tags[tag] || outbound_tag_defined(tag)) tag += i;
				hp_ovpn_grp_tags[tag] = i;
				const iv = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
				push(config.outbounds, {
					type: 'urltest',
					tag: tag,
					outbounds: map(ids, (k) => node_out_tag(k)),
					url: 'https://www.youtube.com/generate_204',
					interval: '60m', idle_timeout: '30m' /* HP_URLTEST_INTERVAL_60M */,
					tolerance: match('' + (tl || ''), /^[0-9]+$/) ? +tl : 150
				});
				for (let id in ids)
					add_node_outbound(id);
				if (type(hp_tun_state.ovpn_groups) !== 'array') hp_tun_state.ovpn_groups = [];
				push(hp_tun_state.ovpn_groups, { tag: tag, where: where });	/* 自动补充按组分别检查 */
				try { writefile(RUN_DIR + '/hp-tunnels.json', sprintf('%J', hp_tun_state)); } catch (e) {}
				hp_ovpn_grp_ut[i] = tag;
				hp_ep_cap_log(sprintf('分流规则 OpenVPN 自动测速组-%s：%s挑到 %d 个 OpenVPN 节点，启用 %d 个（组名：%s）。', c.name,
					c.filt ? '' : '（其它组挑剩下的）', length(picked), length(ids), tag));
			}
		}
	}
	const ut = hp_ovpn_grp_ut[i];
	if (!length(ut))
		return hp_ovpn_auto_outbound(cfg);
	const bk = hp_ovpn_bak_outbound(i), nomain = (cfg.hp_ovpn_fallback === '0');
	if (nomain && !length(bk))
		return ut;
	/* HP_OVPN_BAK_UT_V1：选了备用节点时，主组和备用组先一起测速选快的（组名「OpenVPN主备测速组-名称」，
	 * 备用从全灭替补变轮换主力）；两个组都判死，才轮到外层故障转移退主节点。没选备用 = 照旧。
	 * 比的是两个组各自当前选中节点的延迟（组测自己的成员，外层不混编节点），容差沿用测速组容差压来回跳。 */
	let head = ut;
	if (length(bk)) {
		const pt = 'OpenVPN主备测速组' + substr(ut, length(HP_OVPN_UT_TAG));
		if (!outbound_tag_defined(pt)) {
			const iv2 = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_interval'), tl2 = uci.get(uciconfig, ucimain, 'hp_ovpn_auto_tolerance');
			push(config.outbounds, {
				type: 'urltest',
				tag: pt,
				outbounds: [ ut, bk ],
				url: 'https://cp.cloudflare.com/generate_204',
				interval: '60m', idle_timeout: '30m' /* HP_URLTEST_INTERVAL_60M */,
				tolerance: match('' + (tl2 || ''), /^[0-9]+$/) ? +tl2 : 150
			});
			hp_ep_cap_log(sprintf('%s 与备用组一起测速选快的（组名：%s）。', ut, pt));
		}
		head = pt;
		if (nomain)
			return head;
	}
	const ft = HP_OVPN_OUT_TAG + substr(ut, length(HP_OVPN_UT_TAG));
	if (!outbound_tag_defined(ft)) {
		push(config.outbounds, {
			type: 'fallback',
			tag: ft,
			outbounds: [ head, main_out_tag ]
		});
	}
	return ft;
}
/* HP_OVPN_AUTO end */

/* HP_RULE_SEL_V1：分流规则的节点选了「OpenVPN 自动测速组」（含 -家宽 / -视频 / -双跳）时，Clash 面板里给这条规则一张自己的卡片
 * 「规则·规则名」（selector）：卡片里第一个是原来的自动组（默认就用它：自动选最快、挂了切备用），后面直接是这条规则能用的
 * 节点（测速组的 OpenVPN 节点、备用节点、规则里另外挑的节点），各自显示延迟；点某个节点 = 这条规则固定用它，点回第一个恢复自动。
 * 不多建测速组、不多测速。手动选的记在缓存文件里，重启 / 更新订阅后还在。路由设置 →「Clash 面板按规则显示」（hp_rule_sel，'0' = 关）。 */
const HP_RULE_SEL_NAMES = { youtube: '油管视频', ai_noncn: 'AI 服务（非大陆）', github: '代码托管', cloudflare: '奈飞与CF网络', google: '谷歌', telegram: 'Telegram', twitter: 'Twitter/X', tiktok: 'TikTok' };
let hp_rule_sel_used = {};
/* 节点的标签名（reserved_out_tags，生成开始时就把所有节点的名字占好了）也要避开：不然后面才加进来的同名节点会被当成已存在 */
function hp_rule_sel_taken(t) {
	return !!(reserved_out_tags[t] || outbound_tag_defined(t));
}
function hp_rule_sel_want(cfg) {
	if (cfg.hp_rule_sel_skip || uci.get(uciconfig, ucimain, 'hp_rule_sel') === '0')
		return false;
	return !!match(cfg.node || '', /^hp-ovpn-auto(-[1-3])?$/);
}
/* 规则名：面板里填的名称；名称就是节点 ID（LuCI 自动填的 v / g / YouTube 这种）时用服务的中文名 */
function hp_rule_sel_name(cfg) {
	let name = trim('' + (cfg.label || ''));
	if (name === cfg['.name'] && (cfg.source !== 'custom' || length(trim('' + (cfg.custom_service_name || '')))))
		name = '';
	if (!length(name))
		name = (cfg.source === 'custom') ? trim('' + (cfg.custom_service_name || '')) : (HP_RULE_SEL_NAMES[cfg.source] || '');
	return length(name) ? name : cfg['.name'];
}
function hp_rule_sel_find(tag) {
	for (let o in config.outbounds)
		if (o && o.tag === tag)
			return o;
	return null;
}
/* 把自动组摊开成节点：故障转移组 → 测速组 / 备用组 → 节点（main-out 不摊开） */
function hp_rule_sel_flat(tag, out, depth) {
	if (tag === main_out_tag || depth > 3)
		return;
	const o = hp_rule_sel_find(tag);
	if (o && type(o.outbounds) === 'array' && index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
		for (let m in o.outbounds)
			hp_rule_sel_flat(m, out, depth + 1);
		return;
	}
	if (depth > 0 && index(out, tag) < 0)
		push(out, tag);
}
let hp_rule_sel_alias_tag = {};
function hp_rule_sel_alias(name, target) {
	if (hp_rule_sel_alias_tag[name] != null)
		return hp_rule_sel_alias_tag[name];
	let tag = name;
	if (hp_rule_sel_taken(tag))
		tag = name + '（规则切换）';
	if (hp_rule_sel_taken(tag))
		tag = '';
	else
		push(config.outbounds, { type: 'selector', tag, outbounds: [ target ], default: target });
	hp_rule_sel_alias_tag[name] = tag;
	return tag;
}
/* orig = 原来的组（钩子里递归 app_rule_outbound 算出来再传进来：ucode 不能引用后面才定义的函数） */
function hp_rule_sel_outbound(cfg, orig) {
	const name = hp_rule_sel_name(cfg);
	let tag = '规则·' + name;
	if (hp_rule_sel_used[tag] || hp_rule_sel_taken(tag))
		tag += '-' + cfg['.name'];
	if (hp_rule_sel_used[tag] || hp_rule_sel_taken(tag))
		return orig;
	hp_rule_sel_used[tag] = true;
	let opts = [ orig ];
	hp_rule_sel_flat(orig, opts, 0);
	/* 规则里另外挑的节点（编辑规则 →「切换组备选节点」，可不填） */
	if (length(cfg.urltest_nodes))
		for (let id in valid_node_list(cfg.urltest_nodes)) {
			add_node_outbound(id);
			const t = node_out_tag(id);
			if (index(opts, t) < 0 && outbound_tag_defined(t))
				push(opts, t);
		}
	/* 最后一个：保持与主节点一致（main-out）。不放直连：这些规则是要翻墙的网站，误点直连会打不开、露出本地 IP */
	if (orig !== main_out_tag) {
		const a = hp_rule_sel_alias('保持与主节点一致', main_out_tag);
		push(opts, length(a) ? a : main_out_tag);
	}
	push(config.outbounds, {
		type: 'selector',
		tag: tag,
		outbounds: opts,
		default: orig,
		interrupt_exist_connections: true
	});
	return tag;
}
/* HP_RULE_SEL end */

function app_rule_label(cfg) {
	if (cfg.source !== 'custom')
		return cfg.source;

	const name = trim(cfg.custom_service_name || '') || 'custom';
	return name + '-' + cfg['.name'];
}

/* Resolve the outbound an application rule should use */
function app_rule_outbound(cfg) {
	if (hp_rule_sel_want(cfg)) return hp_rule_sel_outbound(cfg, app_rule_outbound({ ...cfg, hp_rule_sel_skip: true })); /* HP_RULE_SEL_HOOK */
	if (match(cfg.node || '', /^hp-ovpn-auto-[0-9]$/)) return hp_ovpn_grp_outbound(cfg); /* HP_OVPN_GRP_HOOK */
	if (cfg.node === 'hp-ovpn-auto') return hp_ovpn_auto_outbound(cfg); /* HP_OVPN_AUTO_HOOK */
	const node = cfg.node || 'main-out';

	switch (node) {
	case 'main-out':
		return main_out_tag;
	case 'direct-out':
		return 'direct-out';
	case 'reject-out':
		return 'block-out';
	case 'tailscale':
		/* the endpoint is optional, fall back to the main node when it is off */
		return tailscale_enabled ? tailscale_tag : main_out_tag;
	case 'urltest': {
		const nodes = valid_node_list(cfg.urltest_nodes);

		if (!length(nodes))
			return main_out_tag;

		const tag = 'app-' + app_rule_label(cfg) + '-out';

		if (!outbound_tag_defined(tag)) {
			push(config.outbounds, {
				type: 'urltest',
				tag,
				outbounds: map(nodes, (k) => node_out_tag(k)),
				interval: strToTime(cfg.urltest_interval || '120'),
				idle_timeout: '30m',
				tolerance: strToInt(cfg.urltest_tolerance),
				interrupt_exist_connections: strToBool(cfg.urltest_interrupt_exist_connections),
				mode: strToBool(cfg.urltest_failover) ? 'failover' : null
			});
		}

		for (let id in nodes)
			add_node_outbound(id);

		return tag;
	}
	case 'fallback': {
		const nodes = valid_node_list(cfg.fallback_nodes);

		if (!length(nodes))
			return main_out_tag;

		const tag = 'app-' + app_rule_label(cfg) + '-out';

		if (!outbound_tag_defined(tag)) {
			push(config.outbounds, {
				type: 'fallback',
				tag,
				outbounds: map(nodes, (k) => node_out_tag(k))
			});
		}

		for (let id in nodes)
			add_node_outbound(id);

		return tag;
	}
	case 'balancer': {
		const nodes = valid_node_list(cfg.balancer_nodes);

		if (!length(nodes))
			return main_out_tag;

		const tag = 'app-' + app_rule_label(cfg) + '-out';

		if (!outbound_tag_defined(tag)) {
			push(config.outbounds, {
				type: 'balancer',
				tag,
				outbounds: map(nodes, (k) => node_out_tag(k)),
				strategy: cfg.balancer_strategy || 'round-robin',
				interrupt_exist_connections: strToBool(cfg.balancer_interrupt_exist_connections)
			});
		}

		for (let id in nodes)
			add_node_outbound(id);

		return tag;
	}
	default:
		const node_cfg = uci.get_all(uciconfig, node);

		if (type(node_cfg) === 'object' && !isEmpty(node_cfg.type)) {
			add_node_outbound(node);
			return node_out_tag(node);
		}

		return main_out_tag;
	}
}
/* Application routing helper end */

/* Routing rules start */
/* Default settings */
config.route = {
	rules: [
		{
			inbound: 'dns-in',
			action: 'hijack-dns'
		},
		{
			action: 'sniff'
		}
	],
	rule_set: [],
	auto_detect_interface: isEmpty(default_interface) ? true : null,
	default_interface: default_interface
};

/*
 * An IPv6 connection through a server that turns out not to carry IPv6 is
 * carried over IPv4 inside the connection, so the app never sees it fail.
 */
if (ipv6_support === '1')
	config.route.ipv6_fallback = true;

/* Avoid DNS loop, china-dns only exists with a main node */
config.route.default_domain_resolver = {
	action: 'route',
	server: (!isEmpty(main_node) && routing_mode === 'bypass_mainland_china') ?
		'china-dns' : 'default-dns',
	strategy: (ipv6_support !== '1') ? 'prefer_ipv4' : null
};

/* Tailscale routing: traffic coming from the tailnet is never re-proxied, and
   the connections that belong to the tailnet (MagicDNS names and peer
   addresses) are sent to the endpoint before any other rule can claim them. */
if (tailscale_enabled) {
	push(config.route.rules, {
		inbound: tailscale_tag,
		action: 'route',
		outbound: 'direct-out'
	});
	push(config.route.rules, {
		preferred_by: tailscale_tag,
		action: 'route',
		outbound: tailscale_tag
	});

	/* the endpoint also works without a proxy node */
	if (isEmpty(main_node))
		config.route.final = 'direct-out';
}

/* Routing rules */
  /* HP_PROXY_IPV4_ROUTE_V3 四个域名列表：用户显式列入，优先于分流规则与 CF 直连。
     直连_仅IPv4/代理_仅IPv4/代理域名列表在此统一出口；直连域名列表由上游紧随其后
     （direct-domain → direct-out，同样在分流规则之前）。
     上游 proxy-domain 路由原本在分流规则之后且仅 bypass_mainland_china&&!bypass_china_ip
     时才生成，CF 直连会先抢走代理列表域名——迁移时删掉那块，这里提前生成。
     全部守 main_node：rule_set 定义在 main_node 块内，无主节点时引用未定义集会报错，
     且无主节点时 final 本就是 direct-out。 */
  if (!isEmpty(main_node) && length(proxy_ipv4_domain_list))
    push(config.route.rules, {
      rule_set: 'proxy-ipv4-domain',
      action: 'route',
      outbound: main_out_tag
    });
  if (!isEmpty(main_node) && length(direct_ipv4_domain_list))
    push(config.route.rules, {
      rule_set: 'direct-ipv4-domain',
      action: 'route',
      outbound: 'direct-out'
    });
  if (!isEmpty(main_node) && length(proxy_domain_list))
    push(config.route.rules, {
      rule_set: 'proxy-domain',
      action: 'route',
      outbound: main_out_tag
    });
  /* HP_PROXY_IPV4_ROUTE_V3_END */
/* HP_CN_IP_MANUAL_V3 HP_CN_MANUAL_WIDTH_V1: china_ip_manual.txt for the core; same
   guard as the firewall (IPv4 </8, IPv6 </16 and malformed rows skipped). */
let hp_cn_manual_cache = null;
function hp_cn_manual_cidr_list() {
	if (hp_cn_manual_cache !== null)
		return hp_cn_manual_cache;
	let txt = '', res = [];
	try {
		txt = readfile(HP_DIR + '/resources/china_ip_manual.txt') || '';
	} catch (e) {}
	for (let raw in split(txt, /[\r\n]+/)) {
		const line = trim(raw), parts = split(line, '/');
		if (isEmpty(line) || match(line, /^#/))
			continue;
		if (length(parts) !== 2 || !match(parts[1], /^[0-9]+$/) ||
		    !match(parts[0], /^[0-9A-Fa-f:.]+$/) ||
		    !(validation('cidr4', line) || validation('cidr6', line))) {
			warn(`homeproxy: ignoring invalid manual China CIDR "${line}".\n`);
			continue;
		}
		const bits = int(parts[1]), v6 = index(parts[0], ':') >= 0;
		if (bits < (v6 ? 16 : 8) || bits > (v6 ? 128 : 32)) {
			warn(`homeproxy: ignoring over-broad manual China CIDR "${line}" (IPv4 </8, IPv6 </16 skipped).\n`);
			continue;
		}
		if (index(res, line) < 0)
			push(res, line);
	}
	hp_cn_manual_cache = res;
	return res;
}

if (!isEmpty(main_node)) {

	/* Direct list */
	if (length(direct_domain_list))
		push(config.route.rules, {
			rule_set: 'direct-domain',
			action: 'route',
			outbound: 'direct-out'
		});

	config.route.final = main_out_tag;

	/* Rule set */
	/* Direct list */
	if (length(direct_domain_list))
		push(config.route.rule_set, {
			type: 'inline',
			tag: 'direct-domain',
			rules: [
				{
					domain_keyword: direct_domain_list,
				}
			]
		});

	/* Proxy list */
	if (length(proxy_domain_list))
		push(config.route.rule_set, {
			type: 'inline',
			tag: 'proxy-domain',
			rules: [
				{
					domain_keyword: proxy_domain_list,
				}
			]
		});

	

  /* HP ipv4-only route sets */
  if (length(proxy_ipv4_domain_list))
    push(config.route.rule_set, {
      type: 'inline',
      tag: 'proxy-ipv4-domain',
      rules: [ { domain_keyword: proxy_ipv4_domain_list } ]
    });

  if (length(direct_ipv4_domain_list))
    push(config.route.rule_set, {
      type: 'inline',
      tag: 'direct-ipv4-domain',
      rules: [ { domain_keyword: direct_ipv4_domain_list } ]
    });
/* Application based routing rules */
	uci.foreach(uciconfig, uciapprule, (cfg) => {
		if (cfg.enabled !== '1' || isEmpty(cfg.source))
			return;

		const outbound = app_rule_outbound(cfg);
		const base_tag = 'app-rule-' + app_rule_label(cfg);
		let domain_tags = [], all_tags = [];

		const add_remote = (tag, format, url) => {
			if (rule_set_defined(tag))
				return;

			push(config.route.rule_set, {
				type: 'remote',
				tag,
				format,
				url,
				update_interval: '1d' /* HP_RULESET_UPDATE_1D 每日更新 */
			});
		};

		if (cfg.source === 'custom') {
			const mode = cfg.custom_mode || 'url_domain';

			if (mode === 'domains') {
				let domains = [];

				/* HP_CUSTOM_DOMAINS_WS_V1: one per line, but any whitespace separates (older
				   ensure-muse wrote one space-separated line; a domain never contains blanks) */
				for (let d in split(trim(cfg.custom_domains || ''), /[ \t\r\n]+/)) {
					d = trim(d);
					if (!isEmpty(d))
						push(domains, d);
				}

				if (!length(domains))
					return;

				if (!rule_set_defined(base_tag))
					push(config.route.rule_set, {
						type: 'inline',
						tag: base_tag,
						rules: [ { domain_keyword: domains } ]
					});

				all_tags = [ base_tag ];
			} else {
				const format = (cfg.custom_format === 'source') ? 'source' : 'binary';
				let idx = 0;

				if (mode !== 'url_ip')
					for (let url in normalizeList(cfg.custom_url)) {
						if (isEmpty(url))
							continue;

						const tag = `${base_tag}-domain-${idx++}`;
						push(domain_tags, tag);
						push(all_tags, tag);
						add_remote(tag, format, url);
					}

				idx = 0;
				if (mode !== 'url_domain')
					for (let url in normalizeList(cfg.custom_url_ip)) {
						if (isEmpty(url))
							continue;

						const tag = `${base_tag}-ip-${idx++}`;
						push(all_tags, tag);
						add_remote(tag, format, url);
					}
			}
		} else {
			const urls = app_rule_urls[cfg.source];

			if (isEmpty(urls))
				return;

			if (!isEmpty(urls.domain)) {
				const tag = base_tag + '-domain';
				push(domain_tags, tag);
				push(all_tags, tag);
				add_remote(tag, 'binary', urls.domain);
			}

			if (!isEmpty(urls.ip)) {
				const tag = base_tag + '-ip';
				push(all_tags, tag);
				add_remote(tag, 'binary', urls.ip);
			}
		}

		
		/* HP_RULESET_V2 merge-enhance: QuixoticHeart srs attached to an existing
		   rule (builtin AI/TikTok, custom video/ads) via hp_rs_url list, gated by
		   hp_rs_enabled=1. Same outbound/DNS handling as the host rule; no
		   separate app_rule entry. */
		if (cfg.hp_rs_enabled === '1') {
			let hp_rs_idx = 0;
			for (let hp_rs_url in normalizeList(cfg.hp_rs_url)) {
				if (isEmpty(hp_rs_url))
					continue;
				const hp_rs_tag = `${base_tag}-hp-rs-${hp_rs_idx++}`;
				push(domain_tags, hp_rs_tag);
				push(all_tags, hp_rs_tag);
				add_remote(hp_rs_tag, 'binary', hp_rs_url);
			}
		}
if (!length(all_tags))
			return;

		push(config.route.rules, {
			rule_set: all_tags,
			action: 'route',
			outbound
		});

		/* Let the corresponding DNS server resolve these domains */
		if (cfg.source === 'custom' && (cfg.custom_mode || 'url_domain') === 'domains' && index(domain_tags, base_tag) < 0)
			push(domain_tags, base_tag);
		if (!length(domain_tags))
			return;

		if (outbound === 'block-out')
			push(hp_app_dns_rules, {
				rule_set: domain_tags,
				action: 'reject'
			});
		else
			push(hp_app_dns_rules, {
				rule_set: domain_tags,
				action: 'route',
				server: (outbound === 'direct-out') ?
					((routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns') : 'main-dns'
			});
	});

	if (routing_mode === 'bypass_mainland_china') {
		push(config.route.rule_set, {
			type: 'remote',
			tag: 'geoip-cn',
			format: 'binary',
			url: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geoip/cn.srs'
		});
		push(config.route.rule_set, {
			type: 'remote',
			tag: 'geosite-cn',
			format: 'binary',
			url: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/cn.srs'
		});
		push(config.route.rule_set, {
			type: 'remote',
			tag: 'geosite-noncn',
			format: 'binary',
			url: 'https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@sing/geo/geosite/geolocation-!cn.srs'
		});

		/*
		 * The firewall no longer returns China IPs, the core has to split the
		 * traffic. Order matters: the forced proxy entries first, then China
		 * domains and China IPs go direct, everything else falls to the main node.
		 */
  /* HP_CN_IP_RULESET_V1: fzxb geo-rules (sing-box 1.14+), auto-refresh daily. */
  if (!rule_set_defined('fzxb-cn4'))
    push(config.route.rule_set, {
      type: 'remote',
      tag: 'fzxb-cn4',
      format: 'binary',
      url: 'https://raw.githubusercontent.com/fzxb/geo-rules/rule-set/ip/cn4.srs',
      update_interval: '1d'
    });
  if (!rule_set_defined('fzxb-cn6'))
    push(config.route.rule_set, {
      type: 'remote',
      tag: 'fzxb-cn6',
      format: 'binary',
      url: 'https://raw.githubusercontent.com/fzxb/geo-rules/rule-set/ip/cn6.srs',
      update_interval: '1d'
    });

  const hp_cn_direct_rule_sets = [ 'geosite-cn', 'geoip-cn', 'fzxb-cn4', 'fzxb-cn6' ];
  const hp_cn_manual_cidrs = hp_cn_manual_cidr_list();
  if (length(hp_cn_manual_cidrs)) {
    if (!rule_set_defined('manual-cn-ip'))
      push(config.route.rule_set, {
        type: 'inline',
        tag: 'manual-cn-ip',
        rules: [ { ip_cidr: hp_cn_manual_cidrs } ]
      });
    push(hp_cn_direct_rule_sets, 'manual-cn-ip');
  }
		if (!bypass_china_ip) {
			/* proxy destinations of the access control tab: the firewall sends them
			   to the core regardless of the China IP list */
			const force_dst = valid_ip_list([
				...normalizeList(uci.get(uciconfig, ucicontrol, 'wan_proxy_ipv4_ips')),
				...normalizeList(uci.get(uciconfig, ucicontrol, 'wan_proxy_ipv6_ips'))
			]);
			if (length(force_dst))
				push(config.route.rules, {
					ip_cidr: force_dst,
					action: 'route',
					outbound: main_out_tag
				});

			/* HP_CN_ROUTE_ORDER_V2: keep proxy endpoints above; China IP direct before forced source-MAC/IP proxy. */
			push(config.route.rules, {
				rule_set: hp_cn_direct_rule_sets,
				action: 'route',
				outbound: 'direct-out'
			});
			/* global proxy devices by MAC: the core resolves the device from the
			   neighbor table (or the DHCP leases) on its own, no IP mapping */
			const force_mac = filter(
				normalizeList(uci.get(uciconfig, ucicontrol, 'lan_global_proxy_mac_addrs')),
				(v) => (type(v) === 'string' && !isEmpty(trim(v)))
			);
			if (length(force_mac))
				push(config.route.rules, {
					source_mac_address: force_mac,
					action: 'route',
					outbound: main_out_tag
				});

			/* global proxy devices by IP */
			const force_src = valid_ip_list([
				...normalizeList(uci.get(uciconfig, ucicontrol, 'lan_global_proxy_ipv4_ips')),
				...normalizeList(uci.get(uciconfig, ucicontrol, 'lan_global_proxy_ipv6_ips'))
			]);
			if (length(force_src))
				push(config.route.rules, {
					source_ip_cidr: force_src,
					action: 'route',
					outbound: main_out_tag
				});


		}
	}

	if (isEmpty(config.route.rule_set))
		config.route.rule_set = null;
}

/* HP_AI_DOMAINS_V5: muse.ai + arena.ai (incl. subdomains) via hp_muse dedicated
   egress FIRST (dual-stack DNS+route, before proxy-ipv4-domain/proxy-domain/
   direct lists, ai_noncn & AI residential rewrite; arena residential exit is
   Cloudflare-blocked); huaren.live / huavod.com via foreign-video rule. */
let hp_muse_out = null, hp_muse_domains = [ 'muse.ai', 'arena.ai' ];
let hp_ai_domains_out = null;
let hp_video_domains_out = null;
uci.foreach(uciconfig, uciapprule, (cfg) => {
	if (!hp_muse_out && cfg.enabled === '1' && (cfg['.name'] === 'hp_muse' || (cfg.source === 'custom' && trim(cfg.custom_service_name || '') === 'Muse AI'))) {
		hp_muse_out = app_rule_outbound(cfg);
		let hp_cd = cfg.custom_domains;
		if (type(hp_cd) === 'array') hp_cd = join(' ', hp_cd);
		if (type(hp_cd) === 'string')
			for (let d in split(hp_cd, /[ \t\r\n,;]+/)) { /* HP_MUSE_SPLIT_V2: musl regcomp has no \s inside [] (it split on the letter s) */
				d = lc(trim(d));
				if (!isEmpty(d) && index(hp_muse_domains, d) < 0)
					push(hp_muse_domains, d);
			}
	}
	if (!hp_ai_domains_out && cfg.enabled === '1' && cfg.source === 'ai_noncn')
		hp_ai_domains_out = app_rule_outbound(cfg);
	if (!hp_video_domains_out && cfg.enabled === '1' && type(cfg.custom_service_name) === 'string' && (index(cfg.custom_service_name, '国外视频') >= 0 || index(cfg.custom_service_name, '海外视频') >= 0))
		hp_video_domains_out = app_rule_outbound(cfg);
});
let hp_domains_new = [];
if (hp_muse_out && outbound_tag_defined(hp_muse_out)) {
	if (!config.route.rule_set) config.route.rule_set = [];
	if (!rule_set_defined('muse-domains-route'))
		push(config.route.rule_set, { type: 'inline', tag: 'muse-domains-route', rules: [ { domain_suffix: hp_muse_domains } ] });
	push(hp_domains_new, { rule_set: 'muse-domains-route', action: 'route', outbound: hp_muse_out });
	/* DNS 也必须优先于仅IPv4名单：否则 muse.ai 在名单里时 AAAA 先被 reject、
	   解析走主组 DNS，独立出口只剩半截。代理出口用 main-dns 双栈解析。 */
	if (config.dns && type(config.dns.rules) === 'array') {
		let hp_muse_dns_r = (hp_muse_out === 'block-out') ?
			{ rule_set: 'muse-domains-route', action: 'reject' } :
			{ rule_set: 'muse-domains-route', action: 'route',
			  server: (hp_muse_out === 'direct-out') ?
				((routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns') : 'main-dns' };
		let hp_muse_dns_at = length(config.dns.rules);
		for (let hp_di = 0; hp_di < length(config.dns.rules); hp_di++) {
			let hp_drs = config.dns.rules[hp_di].rule_set;
			if (hp_drs === 'proxy-ipv4-domain' || hp_drs === 'direct-ipv4-domain' ||
			    (type(hp_drs) === 'array' && (index(hp_drs, 'proxy-ipv4-domain') >= 0 || index(hp_drs, 'direct-ipv4-domain') >= 0))) {
				hp_muse_dns_at = hp_di; break;
			}
		}
		let hp_new_dns = [];
		for (let hp_di = 0; hp_di < length(config.dns.rules); hp_di++) {
			if (hp_di === hp_muse_dns_at) push(hp_new_dns, hp_muse_dns_r);
			push(hp_new_dns, config.dns.rules[hp_di]);
		}
		if (hp_muse_dns_at >= length(config.dns.rules)) push(hp_new_dns, hp_muse_dns_r);
		config.dns.rules = hp_new_dns;
	}
}
if (!hp_muse_out && hp_ai_domains_out && hp_ai_domains_out !== 'direct-out' && hp_ai_domains_out !== 'block-out' && outbound_tag_defined(hp_ai_domains_out)) {
	if (!config.route.rule_set) config.route.rule_set = [];
	if (!rule_set_defined('ai-domains-proxy'))
		push(config.route.rule_set, { type: 'inline', tag: 'ai-domains-proxy', rules: [ { domain_suffix: [ 'arena.ai' ] } ] });
	push(hp_domains_new, { rule_set: 'ai-domains-proxy', ip_version: 4, action: 'route', outbound: hp_ai_domains_out });
}
if (hp_video_domains_out && hp_video_domains_out !== 'direct-out' && hp_video_domains_out !== 'block-out' && outbound_tag_defined(hp_video_domains_out)) {
	if (!config.route.rule_set) config.route.rule_set = [];
	if (!rule_set_defined('video-domains-proxy'))
		push(config.route.rule_set, { type: 'inline', tag: 'video-domains-proxy', rules: [ { domain_suffix: [ 'huaren.live', 'huavod.com', 'huarenyingshi.com', 'huarenyingyuan.net', 'huarenlivewebsite.top', 'okokserver.com', 'hhmage.com', 'iyf.pro', 'olehdtv.com', 'oulehdtv.com', 'olelive.com', 'olevod.com', 'carnicpokily.com', 'okhuaren.com' ] } ] });
	push(hp_domains_new, { rule_set: 'video-domains-proxy', ip_version: 4, action: 'route', outbound: hp_video_domains_out });
}
if (length(hp_domains_new)) {
	/* 插在代理仅IPv4/直连仅IPv4/代理名单/直连名单/通用AI/CF直连之前 */
	let hp_ai_at = length(config.route.rules);
	for (let hp_ai_i = 0; hp_ai_i < length(config.route.rules); hp_ai_i++) {
		let hp_ai_rs = config.route.rules[hp_ai_i].rule_set;
		if (type(hp_ai_rs) === 'string') hp_ai_rs = [ hp_ai_rs ];
		let hp_ai_hit = false;
		if (type(hp_ai_rs) === 'array')
			for (let hp_ai_t in hp_ai_rs)
				if (hp_ai_t === 'proxy-ipv4-domain' || hp_ai_t === 'direct-ipv4-domain' || hp_ai_t === 'proxy-domain' || hp_ai_t === 'direct-domain' || index(hp_ai_t, 'app-rule-Muse AI-') === 0 || index(hp_ai_t, 'app-rule-ai_noncn') === 0 || index(hp_ai_t, 'app-rule-AI') === 0 || index(hp_ai_t, 'app-rule-cloudflare') === 0)
					hp_ai_hit = true;
		if (hp_ai_hit) { hp_ai_at = hp_ai_i; break; }
	}
	let hp_ai_rules = [];
	for (let hp_ai_i = 0; hp_ai_i < length(config.route.rules); hp_ai_i++) {
		if (hp_ai_i === hp_ai_at)
			for (let hp_domains_r in hp_domains_new) push(hp_ai_rules, hp_domains_r);
		push(hp_ai_rules, config.route.rules[hp_ai_i]);
	}
	if (hp_ai_at >= length(config.route.rules))
		for (let hp_domains_r in hp_domains_new) push(hp_ai_rules, hp_domains_r);
	config.route.rules = hp_ai_rules;
}
/* HP_AI_DOMAINS_V5 end */
/* HP_AI_DUAL_PROBE_V1: Hiddify URLTest tests url + urls concurrently; any success keeps a node healthy.
 * A node blocked by every configured probe URL fails this round and is re-tested on the next interval.
 * Muse is allowed in generic AI probes; the Muse-only outbound stays restricted to muse.ai.
 */
/* HP_AI_CORE_PROBE_V1: tags of the AI / Muse URLTest groups. With
   homeproxy.config.hp_ai_core_probe unset or '1' they keep the core URLTest
   (probe through the node: Gemini + ChatGPT + Muse / muse.ai) and are left out of
   the zero-quota selector conversion below; '0' puts them back under it. */
let hp_core_probe_tags = {};
const hp_ai_core_probe = (uci.get(uciconfig, ucimain, 'hp_ai_core_probe') !== '0');
;(function () {
	if (!config.outbounds) return;
	const AI_PROBE_PRIMARY = 'https://gemini.google.com/app';
	const AI_PROBE_SECONDARY = 'https://chatgpt.com/';
	for (let o in config.outbounds) {
		if (!o || o.type !== 'urltest' || type(o.tag) !== 'string') continue;
		const t = o.tag;
		const is_ai = (index(t, 'ai_noncn') >= 0) || (index(t, 'AI服务') >= 0) ||
			(index(t, 'AI 服务') >= 0) || (index(t, 'AI_仅IPV4') >= 0) ||
			(index(t, 'app-rule-AI') >= 0) || (index(t, 'app-rule-ai') >= 0);
		if (index(t, 'Muse AI') >= 0 || (hp_muse_out && t === hp_muse_out)) { delete o.urls; o.url = 'https://muse.ai/'; hp_core_probe_tags[t] = true; continue; } /* HP_MUSE_PROBE_V1: Muse independent pool probes muse.ai */
		if (!is_ai) continue;
		o.url = AI_PROBE_PRIMARY;
		o.urls = [ AI_PROBE_SECONDARY, 'https://muse.ai/' ]; /* HP_AI_MUSE_PROBE_V1: generic AI may also probe Muse */
		hp_core_probe_tags[t] = true;
		try {
			hp_ep_cap_log(sprintf('AI 多 URL 并行测速：%s → %s + %s + Muse', t, AI_PROBE_PRIMARY, AI_PROBE_SECONDARY));
		} catch (e) {}
	}
})();
/* HP_AI_DUAL_PROBE_V1 end */
/* HP_CUSTOMSITE_V1: user direct rules from /etc/homeproxy/resources/customsite.txt.
 * One entry per line: "<type>=<value>" with type one of domain, domain_suffix,
 * domain_keyword, domain_regex, ip_cidr. A bare line (no "=") is treated as an
 * exact domain. Domain entries are merged into one inline rule-set routed to
 * direct-out; ip_cidr entries become one inline ip rule. The file is optional:
 * missing or empty leaves routing untouched. */
if (!config.route.rule_set) config.route.rule_set = [];
if (!config.route.rules) config.route.rules = [];
let cs_set = { domain: [], domain_suffix: [], domain_keyword: [], domain_regex: [], ip_cidr: [] };
try {
	for (let cs_line in split(readfile(HP_DIR + '/resources/customsite.txt') || '', '\n')) {
		cs_line = trim(cs_line);
		if (isEmpty(cs_line) || index(cs_line, '#') == 0)
			continue;
		const cs_eq = index(cs_line, '=');
		if (cs_eq <= 0) {
			if (cs_set.domain.length < 1000) push(cs_set.domain, cs_line);
			continue;
		}
		const cs_type = lc(trim(substr(cs_line, 0, cs_eq)));
		const cs_value = trim(substr(cs_line, cs_eq + 1));
		if (cs_value && cs_set[cs_type]) {
			if (cs_type === 'ip_cidr') { /* HP_CN_MANUAL_WIDTH_V1 */
				const cs_p = split(cs_value, '/'), cs_bits = int(cs_p[1] || (index(cs_value, ':') >= 0 ? 128 : 32));
				if (cs_bits < ((index(cs_value, ':') >= 0) ? 16 : 8)) continue;
			}
			push(cs_set[cs_type], cs_value);
		}
	}
} catch (e) { cs_set = { domain: [], domain_suffix: [], domain_keyword: [], domain_regex: [], ip_cidr: [] }; }
if (length(cs_set.domain) || length(cs_set.domain_suffix) || length(cs_set.domain_keyword) || length(cs_set.domain_regex)) {
	let cs_rules = [];
	if (length(cs_set.domain)) push(cs_rules, { domain: cs_set.domain });
	if (length(cs_set.domain_suffix)) push(cs_rules, { domain_suffix: cs_set.domain_suffix });
	if (length(cs_set.domain_keyword)) push(cs_rules, { domain_keyword: cs_set.domain_keyword });
	if (length(cs_set.domain_regex)) push(cs_rules, { domain_regex: cs_set.domain_regex });
	if (!rule_set_defined('customsite-direct')) {
		push(config.route.rule_set, { type: 'inline', tag: 'customsite-direct', rules: cs_rules });
		push(config.route.rules, { rule_set: 'customsite-direct', action: 'route', outbound: 'direct-out' });
	}
}
if (length(cs_set.ip_cidr))
	push(config.route.rules, { ip_cidr: cs_set.ip_cidr, action: 'route', outbound: 'direct-out' });
/* HP_CUSTOMSITE_V1 end */
/* HP_RANKED_DOMAINS_V1: more-specific domain and suffix entries first; identical domains prefer proxy.
 * customsite keyword, regex and IP stay in the original customsite rule. */
if (!isEmpty(main_node)) {
  let hp_ranked = [];
  function hp_rank_add(list, kind, proxy, only4) {
    if (type(list) != 'array') return;
    for (let val in list) {
      if (type(val) != 'string') continue;
      val = lc(trim(val));
      if (length(val)) push(hp_ranked, {value: val, kind: kind, proxy: proxy, only4: only4, ordinal: length(hp_ranked)});
    }
  }
  hp_rank_add(proxy_ipv4_domain_list, 'domain_suffix', true, true);
  hp_rank_add(direct_ipv4_domain_list, 'domain_suffix', false, true);
  hp_rank_add(proxy_domain_list, 'domain_suffix', true, false);
  hp_rank_add(direct_domain_list, 'domain_suffix', false, false);
  hp_rank_add(cs_set.domain, 'domain', false, false);
  hp_rank_add(cs_set.domain_suffix, 'domain_suffix', false, false);
  sort(hp_ranked, (a,b) => (length(b.value)-length(a.value)) || (a.value < b.value ? -1 : a.value > b.value ? 1 : 0) || ((b.proxy ? 1 : 0)-(a.proxy ? 1 : 0)) || ((b.only4 ? 1 : 0)-(a.only4 ? 1 : 0)) || (a.ordinal-b.ordinal));
  let hp_groups = [];
  for (let e in hp_ranked) {
    let g = length(hp_groups) ? hp_groups[length(hp_groups)-1] : null;
    if (!g || g.n != length(e.value) || g.kind != e.kind || g.proxy != e.proxy || g.only4 != e.only4) {
      g = {n: length(e.value), kind: e.kind, proxy: e.proxy, only4: e.only4, values: []};
      push(hp_groups, g);
    }
    push(g.values, e.value);
  }
  let hp_route_ranked = [], hp_dns_ranked = [];
  for (let g in hp_groups) {
    let rr = {action: 'route', outbound: g.proxy ? main_out_tag : 'direct-out'};
    rr[g.kind] = g.values;
    push(hp_route_ranked, rr);
    if (g.only4 || g.proxy) {
      let reject = {query_type: g.only4 ? [28, 64, 65] : [64, 65], action: 'reject'};
      reject[g.kind] = g.values;
      push(hp_dns_ranked, reject);
    }
    let dr = {action: 'route', server: g.proxy ? 'main-dns' : ((routing_mode === 'bypass_mainland_china') ? 'china-dns' : 'default-dns')};
    dr[g.kind] = g.values;
    push(hp_dns_ranked, dr);
  }
  let hp_old_tags = ['proxy-ipv4-domain', 'direct-ipv4-domain', 'proxy-domain', 'direct-domain'];
  function hp_old_list_rule(r) {
    if (type(r.rule_set) == 'string') return index(hp_old_tags, r.rule_set) >= 0;
    // Never remove a compound rule containing unrelated rule sets.
    if (type(r.rule_set) == 'array' && length(r.rule_set) == 1)
      return index(hp_old_tags, r.rule_set[0]) >= 0;
    return false;
  }
  if (config.route && type(config.route.rules) == 'array') {
    let old = config.route.rules, updated = [], inserted = false;
    for (let r in old) {
      if (hp_old_list_rule(r)) {
        if (!inserted) { for (let x in hp_route_ranked) push(updated, x); inserted = true; }
        continue;
      }
      if (!inserted && r.rule_set == 'customsite-direct') {
        for (let x in hp_route_ranked) push(updated, x);
        inserted = true;
      }
      push(updated, r);
    }
    config.route.rules = updated;
  }
  if (config.dns && type(config.dns.rules) == 'array') {
    let old = config.dns.rules, updated = [], inserted = false;
    for (let r in old) {
      if (hp_old_list_rule(r)) {
        if (!inserted) { for (let x in hp_dns_ranked) push(updated, x); inserted = true; }
        continue;
      }
      push(updated, r);
    }
    config.dns.rules = updated;
  }
}
/* HP_RANKED_DOMAINS_V1_END */
/* HP_APP_DNS_ORDER_V1_BEGIN */
if (!isEmpty(main_node)) {
  let hp_ordered_dns = [], hp_dns_anchors = 0;
  for (let r in config.dns.rules) {
    if (r._hp_app_dns_anchor === true) {
      hp_dns_anchors++;
      for (let a in hp_app_dns_rules) push(hp_ordered_dns, a);
    } else push(hp_ordered_dns, r);
  }
  if (hp_dns_anchors !== 1) die('HP_APP_DNS_ORDER: missing or duplicate anchor');
  config.dns.rules = hp_ordered_dns;
}
/* HP_APP_DNS_ORDER_V1_END */
/* Routing rules end */

/* Normalize empty collections */
if (config.endpoints && isEmpty(config.endpoints))
	config.endpoints = null;
if (config.route.rule_set && isEmpty(config.route.rule_set))
	config.route.rule_set = null;
if (config.dns.rules && isEmpty(config.dns.rules))
	config.dns.rules = null;

/*
 * Remote rule-sets download through the main outbound. They share one HTTP
 * client instead of carrying an inline one each: the inline option is the
 * replacement of "download_detour", which is deprecated since sing-box 1.14,
 * and an undefined default client is deprecated as well.
 */
if (config.route.rule_set && outbound_tag_defined(main_out_tag)) {
	config.http_clients = [
		{
			tag: 'rule-set-client',
			detour: main_out_tag
		}
	];
	config.route.default_http_client = 'rule-set-client';
}

/* Experimental start */
/*
 * The cache file keeps the DNS cache (and the API state, once a clash api is
 * configured) across restarts, so it is stored in /etc instead of the runtime
 * directory which is wiped on every reboot.
 */
config.experimental = {
	cache_file: {
		enabled: true,
		path: HP_DIR + '/cache/cache.db',
		store_dns: true
	}
};
/* Unified delay measuring (dns + tcp + tls + request) for all outbounds */
if (!isEmpty(main_node))
	config.experimental.unified_delay = {
		enabled: true
	};

/*
 * Learn the IPv6 capability of every server from its URL test, so the first
 * IPv6 connection does not have to wait for the fallback to kick in.
 */
if (ipv6_support === '1')
	config.experimental.monitoring = {
		verify_ipv6: true
	};
/*
 * Clash API: the LuCI page reads the current node delay from it. It always
 * listens on the dashboard port plus one, on the loopback interface only.
 */
config.experimental.clash_api = {
	external_controller: `127.0.0.1:${dashboard_port + 1}`,
	secret: dashboard_secret
};
/* Experimental end */

/* API service: serves the dashboard and answers the API queries, the Tailscale
   login state is queried through it as well */
const api_console_enabled = dashboard_enabled || main_node === 'urltest' ||
	main_node === 'fallback' || main_node === 'balancer' || tailscale_enabled;

if (api_console_enabled)
	config.services = [
		{
			type: 'api',
			tag: 'api-dashboard',
			/* only expose it on the network when the dashboard is enabled */
			listen: dashboard_enabled ? '::' : '127.0.0.1',
			listen_port: dashboard_port,
			secret: dashboard_secret,
			dashboard: dashboard_enabled ? {
				enabled: true,
				path: dashboard_path
			} : null
		}
	];
/* API service end */

/* HP_GATE_NO_SHARED_PROBE_V1 lee 2026-12-28：门控组 tag 必须在顶层声明，
 * 下面的零额度共享测速循环要用；放在 CHAIN_DETOUR 块内会报 undeclared variable。 */
let hp_warp_gate_tag = '', hp_ai_gate_tag = '';
/* HP_CHAIN_DETOUR_V1: wire front-proxy detour for stacked OpenVPN / Sing-box chained nodes */
{
	config.outbounds = config.outbounds || [];
	config.endpoints = config.endpoints || [];
	let emitted_tags = {}, main_members = {};
	for (let o in config.outbounds) {
		if (o && length(o.tag)) emitted_tags[o.tag] = true;
		if (o && o.tag === 'main-out' && type(o.outbounds) === 'array')
			for (let m in o.outbounds) main_members[m] = true;
	}
	for (let e in config.endpoints)
		if (e && length(e.tag)) emitted_tags[e.tag] = true;

	let label_to_id = {}, gh_fronts = {}, gh_eps = {}, all_fronts = [];
	const hp_ep_detour = function(ncfg) {
		if (type(ncfg.masque_json) === 'string' && length(ncfg.masque_json)) {
			let mj = null;
			try { mj = json(ncfg.masque_json); } catch (e) { mj = null; }
			if (type(mj) === 'object') return length(mj.detour) ? ('' + mj.detour) : '';
		}
		return length(ncfg.detour) ? ('' + ncfg.detour) : '';
	};
	uci.foreach(uciconfig, ucinode, (ncfg) => {
		const nid = ncfg['.name'];
		if (length(ncfg.label)) label_to_id[ncfg.label] = nid;
		const gh = ncfg.grouphash || 'manual';
		if (hp_node_is_endpoint(ncfg)) {
			/* HP_WARP_EP_CARRIER_V1: 同订阅里没有 detour 的端点（WARP/AmneziaWG/MASQUE）也能当链式前置载体 */
			if (length(hp_ep_detour(ncfg))) return;
			gh_eps[gh] = gh_eps[gh] || [];
			push(gh_eps[gh], nid);
			return;
		}
		if (ncfg.type === 'masque' && length(ncfg.masque_json)) {
			let mj = null;
			try { mj = json(ncfg.masque_json); } catch (e) { mj = null; }
			if (!mj || length(mj.detour)) return;
		}
		gh_fronts[gh] = gh_fronts[gh] || [];
		push(gh_fronts[gh], nid);
		push(all_fronts, nid);
	});

	let built_front_groups = {}, hp_front_names = {}, hp_front_n = 0;
	/* HP_FRONT_IV / HP_URLTEST_INTERVAL_30M：隧道前置测速统一 30 分钟、空闲 60 分钟停测；
	 * 旧 UCI 里填的短间隔不再生效（省 CF 请求额度），idle_timeout 必须 ≥ interval。 */
	const hp_front_iv = 60;
	/* 组名用中文（Clash 面板「组」里直接显示）：全部订阅共用的叫「隧道前置-全部订阅」，按订阅分的依次叫「隧道前置」「隧道前置2」… */
	const hp_front_tag = function(key) {
		if (!hp_front_names[key])
			hp_front_names[key] = (key === 'any') ? '隧道前置-全部订阅' : ('隧道前置' + (hp_front_n++ ? hp_front_n : ''));
		return hp_front_names[key];
	};
	const ensure_node_emitted = function(nid) {
		const ntag = node_out_tag(nid);
		if (!emitted_tags[ntag]) {
			const ncfg = uci.get_all(uciconfig, nid);
			if (ncfg) {
				const gen = hp_node_is_endpoint(ncfg) ? generate_endpoint(ncfg) : generate_outbound(ncfg);
				if (gen) {
					if (hp_node_is_endpoint(ncfg)) push(config.endpoints, gen);
					else push(config.outbounds, gen);
					emitted_tags[ntag] = true;
				}
			}
		}
		return emitted_tags[ntag] ? ntag : null;
	};

	/* HP_WARP_SELECTOR_V1: WARP.yaml 订阅的「🚀 节点选择」（WARP 载体）和「🏠 落地选择」
	 * 落地默认首项「🚀 节点选择」= 不套落地；其余落地按国家代码 → 住宅先于机房 → 序号数值排序。 */
	let hp_warp_carrier_tag = '', hp_warp_auto_tag = '', hp_warp_landing_tag = '', hp_warp_land_auto_tag = '';
	let hp_warp_landings = [];
	uci.foreach(uciconfig, ucinode, (ncfg) => {
		if (!hp_node_is_endpoint(ncfg) || hp_ep_detour(ncfg) !== '🚀 节点选择') return;
		const lbl = '' + (ncfg.label || '');
		let kind = 1, num = 0, cc = '' + (ncfg.hp_landing_cc || '');
		const m = match(lbl, /-(住宅|机房)-([0-9]+)$/);
		if (m) { kind = (m[1] === '住宅') ? 0 : 1; num = int(m[2]); }
		if (!length(cc) && ord(lbl, 0) === 0xF0 && ord(lbl, 1) === 0x9F && ord(lbl, 2) === 0x87 &&
		    ord(lbl, 4) === 0xF0 && ord(lbl, 5) === 0x9F && ord(lbl, 6) === 0x87) {
			const b3 = ord(lbl, 3), b7 = ord(lbl, 7);
			if (b3 >= 0xA6 && b3 <= 0xBF && b7 >= 0xA6 && b7 <= 0xBF)
				cc = chr(65 + b3 - 0xA6) + chr(65 + b7 - 0xA6);
		}
		push(hp_warp_landings, { id: ncfg['.name'], gh: ncfg.grouphash || 'manual', cc: cc, kind: kind, num: num, label: lbl });
	});
	const hp_uniq_out_tag = function(base) {
		let t = base, n = 2;
		while (emitted_tags[t] || outbound_tag_defined(t)) t = base + ' ' + (n++);
		return t;
	};
	/* lee 2026-12-27 决定还原默认开：有落地即改 AI 服务组与主流量出口，
	 * 显式 hp_warp_landing=0 才关闭。 */
	const hp_warp_on = uci.get(uciconfig, 'config', 'hp_warp_landing') !== '0';
	/* HP_HOMEIP_V6 lee 2026-12-29 .32：家宽独立注入，不再嵌在 WARP 落地块里。
	 * 真机 .31 订阅住宅落地丢失（hp_warp_landings 空）时家宽整段不执行、
	 * 配置 0 台零日志。家宽与住宅各自独立、统一出口：WARP 在时家宽进
	 * ⚡自动住宅出口统一组；WARP 不在时家宽直连自建同名组接主出口。
	 * 开关统一读 homeip.config.enabled（LuCI 家宽页同一个），旧 hp_homeip=0
	 * 仍可关。入口无条件打一行检查日志，任何一层拦下都能定位。 */
	let hp_homeip_on = true;
	try { if (uci.get('homeip', 'config', 'enabled') === '0') hp_homeip_on = false; } catch (e) {}
	if (uci.get(uciconfig, 'config', 'hp_homeip') === '0') hp_homeip_on = false;
	let hp_homeip_eps = [], hp_homeip_dial = 'warp', hp_homeip_tags = [];
	if (hp_homeip_on) {
		try {
			const hj = json(readfile('/tmp/homeip/nodes.json') || '{}');
			if (hj && type(hj.nodes) === 'array') hp_homeip_eps = hj.nodes;
			/* HomeIP 固定 WARP 前置；忽略旧 nodes.json 中残留的 direct 标记。 */
		} catch (e) {
			hp_homeip_eps = [];
			hp_ep_cap_log('🏠 家宽 nodes.json 读取/解析失败，本次不注入家宽节点。');
		}
	}
	const hp_homeip_cap_raw = uci.get(uciconfig, 'config', 'hp_homeip_cap');
	let hp_homeip_cap = (hp_homeip_cap_raw != null && match('' + hp_homeip_cap_raw, /^[0-9]+$/)) ? +hp_homeip_cap_raw : 3;
	if (hp_homeip_cap > 3) hp_homeip_cap = 3;
	if (length(hp_homeip_eps) > hp_homeip_cap) hp_homeip_eps = slice(hp_homeip_eps, 0, hp_homeip_cap);
	const hp_homeip_reserve = length(hp_homeip_eps);
	hp_ep_cap_log(sprintf('🏠 家宽注入检查：开关=%s nodes.json=%d台 dial=%s WARP落地=%d', hp_homeip_on ? '开' : '关', length(hp_homeip_eps), hp_homeip_dial, length(hp_warp_landings)));
	/* HP_TUNNEL_TOTAL_CAP_V1 隧道总数硬上限与家宽预留外提，WARP 块与家宽独立段共用同一预算。 */
	const hp_tot_raw = uci.get(uciconfig, 'config', 'hp_tunnel_total_cap');
	const hp_tot_cap = (hp_tot_raw != null && match('' + hp_tot_raw, /^[0-9]+$/)) ? +hp_tot_raw : 36;
	let hp_tot_used = length(config.endpoints || []);
	const hp_tot_room = () => hp_tot_cap === 0 || hp_tot_used < hp_tot_cap;
	const hp_tot_room_reserve = () => hp_tot_cap === 0 || hp_tot_used < hp_tot_cap - hp_homeip_reserve;
	const hp_homeip_inject = function(detour_tag) {
		let injected = 0, skip_budget = 0, skip_dup = 0;
		if (!length(detour_tag)) {
			hp_ep_cap_log('🏠 WARP 前置载体不存在，拒绝直连注入家宽节点；请先恢复 🚀节点选择。');
			return 0;
		}
		for (let ep in hp_homeip_eps) {
			if (!ep || type(ep) !== 'object' || !length(ep.tag || '') || emitted_tags[ep.tag]) { skip_dup++; continue; }
			if (!hp_tot_room()) { skip_budget++; continue; }
			delete ep.hp_homeip;
			ep.on_demand = false; /* .34 家宽常驻预连，旧 nodes.json 也强制 */
			ep.detour = detour_tag;
			if (!length(config.endpoints)) config.endpoints = [];
			push(config.endpoints, ep);
			emitted_tags[ep.tag] = true;
			push(hp_homeip_tags, ep.tag);
			hp_tot_used = length(config.endpoints || []);
			injected++;
		}
		if (length(hp_homeip_eps)) hp_ep_cap_log(sprintf('🏠 家宽节点实际注入 %d/%d 个（VPNGate，%s），跳过：预算满 %d、重复或无效 %d。', injected, length(hp_homeip_eps), length(detour_tag) ? '经 🚀节点选择 WARP 前置拨号' : '直连拨号，无 WARP 前置也是家宽出口', skip_budget, skip_dup));
		return injected;
	};
	if (length(hp_warp_landings)) {
		sort(hp_warp_landings, (a, b) => (a.cc < b.cc ? -1 : (a.cc > b.cc ? 1 : 0)) || (a.kind - b.kind) || (a.num - b.num) ||
			(a.label < b.label ? -1 : (a.label > b.label ? 1 : 0)));
		/* 载体与落地必须同订阅：取落地最多的订阅为 WARP 订阅，其余订阅的落地不进自动组
		 * （detour 仍由下面 HP_CHAIN_DETOUR 改写到载体选择器，可手动用）。 */
		let gh_cnt = {}, wgh = hp_warp_landings[0].gh;
		for (let x in hp_warp_landings) {
			gh_cnt[x.gh] = (gh_cnt[x.gh] || 0) + 1;
			if (gh_cnt[x.gh] > gh_cnt[wgh]) wgh = x.gh;
		}
		hp_warp_landings = filter(hp_warp_landings, (x) => x.gh === wgh);
		/* 载体只认同订阅无 detour 端点；普通节点（gh_fronts/all_fronts）不是端点，
		 * 混进来只会被下面过滤掉，是死分支。 */
		let raw_c = gh_eps[wgh] || [];
		if (!length(raw_c)) for (let gh in keys(gh_eps)) raw_c = [ ...raw_c, ...gh_eps[gh] ];
		/* lee 2026-12-27：WARP 载体全量（AWG/H2/H3 全部进组全量扫描测），不再被 hp_tunnel_cap 挤掉任何协议。 */
		const car_ids = length(raw_c) ? hp_ep_cap(raw_c, 'WARP 节点选择（WARP 载体）', true) : [];
		let car_tags = [], car_meta = [], car_all_tags = [];
		for (let id in car_ids) {
			const cfg = uci.get_all(uciconfig, id) || {};
			if (!hp_node_is_endpoint(cfg)) continue;
			const t = node_out_tag(id);
			if (index(car_all_tags, t) < 0) {
				push(car_all_tags, t);
				const lbl = '' + (cfg.label || t);
				const proto = match(lbl, /AmneziaWG/i) ? 'AWG' : (match(lbl, /MASQUE_H2/i) ? 'H2' : (match(lbl, /MASQUE_H3/i) ? 'H3' : ('' + (cfg.type || 'other'))));
				const hc = hp_tun_rec(id, hp_tun_state.keys[id] || '');
				push(car_meta, { t: t, id: id, proto: proto, r: hp_tun_rank(hc), d: +hc.d || 99999, i: length(car_meta) });
			}
		}
		/* HP_WARP_CARRIER_CAP_V1 lee 2026-12-28 无感流畅：⚡自动选择上限默认24
		 * (hp_warp_carrier_cap，0=全量)，按测速记录优选、AWG/H2/H3 轮转保底各协议；
		 * 🚀节点选择手动仍保留全部载体。实际同时只用1条载体，其余待命测速白烧CPU。 */
		const hp_car_cap_raw = uci.get(uciconfig, 'config', 'hp_warp_carrier_cap');
		const hp_car_cap = (hp_car_cap_raw != null && match('' + hp_car_cap_raw, /^[0-9]+$/)) ? +hp_car_cap_raw : 12;
		let auto_car_tags = car_all_tags;
		if (hp_car_cap > 0 && length(car_meta) > hp_car_cap) {
			let buckets = {}, protos = [];
			for (let m in car_meta) { if (!buckets[m.proto]) { buckets[m.proto] = []; push(protos, m.proto); } push(buckets[m.proto], m); }
			for (let pr in protos) sort(buckets[pr], (a, b) => (a.r - b.r) || ((a.r === 0) ? (a.d - b.d) : 0) || (a.i - b.i));
			auto_car_tags = [];
			for (let round = 0; length(auto_car_tags) < hp_car_cap; round++) {
				let progressed = false;
				for (let pr in protos) {
					if (length(auto_car_tags) >= hp_car_cap) break;
					if (round < length(buckets[pr])) { push(auto_car_tags, buckets[pr][round].t); progressed = true; }
				}
				if (!progressed) break;
			}
			hp_ep_cap_log(sprintf('⚡ 自动选择：载体共 %d 个，自动组上限 %d 个（测速优选、AWG/H2/H3 轮转保底），面板列表保留全部。', length(car_all_tags), length(auto_car_tags)));
		}
		/* HP_WARP_EMIT_SLIM_V1 lee 2026-12-28 无感流畅定版：endpoints 只发自动优选+当前手动选中
		 * （主节点/已被分流引用），其余载体不发不常驻；面板列表仍全量，选为主/分流节点后下次生成发出。
		 * 真机 130 个 endpoints 常驻核心 83% CPU，上限只截自动组名单减不了常驻。 */
		for (let pass = 0; pass < 2; pass++)
			for (let m in car_meta) {
				const hp_sel = m.id === main_node || emitted_tags[m.t];
				if ((pass === 0) !== !!hp_sel) continue;
				if (index(auto_car_tags, m.t) < 0 && !hp_sel) continue;
				if (!emitted_tags[m.t] && !(hp_sel ? hp_tot_room() : hp_tot_room_reserve())) continue;
				const t = ensure_node_emitted(m.id);
				if (t && index(car_tags, t) < 0) { push(car_tags, t); hp_tot_used = length(config.endpoints || []); }
			}
		auto_car_tags = filter(auto_car_tags, (t) => index(car_tags, t) >= 0);
		if (length(car_all_tags)) hp_ep_cap_log(sprintf('载体 endpoints 只发 %d/%d 个（自动优选+当前选中），其余不常驻。', length(car_tags), length(car_all_tags)));
		if (length(car_tags)) {
			hp_warp_auto_tag = hp_uniq_out_tag('⚡ 自动选择');
			push(config.outbounds, {
				type: 'urltest', tag: hp_warp_auto_tag, outbounds: auto_car_tags,
				url: 'https://www.gstatic.com/generate_204', interval: hp_front_iv + 'm', tolerance: 80, idle_timeout: '60m'
			});
			emitted_tags[hp_warp_auto_tag] = true;
			hp_warp_carrier_tag = hp_uniq_out_tag('🚀 节点选择');
			let mem = [ hp_warp_auto_tag ];
			for (let t in car_tags) push(mem, t);
			push(config.outbounds, {
				type: 'selector', tag: hp_warp_carrier_tag, outbounds: mem,
				default: hp_warp_auto_tag, interrupt_exist_connections: true
			});
			emitted_tags[hp_warp_carrier_tag] = true;
			/* 载体全量进 ⚡自动选择/🚀节点选择；落地节点本身不进入载体组 */
		}
		let land_tags = [], auto_tags = [], res_total = 0, res_list = [];
		/* lee 2026-12-28：hp_warp_cc 指定国家优先（默认 JP,KR，空=全部原排序），
		 * 指定国家住宅全取优先，不足按原排序补其他住宅到 24。 */
		const hp_warp_cc_raw = uci.get(uciconfig, 'config', 'hp_warp_cc');
		const hp_warp_cc = filter(map(split(hp_warp_cc_raw == null ? 'JP,KR' : hp_warp_cc_raw, ','), (c) => trim(uc(c))), (c) => length(c));
		let land_all = [];
		if (length(hp_warp_carrier_tag)) {
			for (let x in hp_warp_landings) {
				const t = node_out_tag(x.id);
				let seen_l = false; for (let y in land_all) if (y.t === t) seen_l = true;
				if (!seen_l) push(land_all, { t: t, id: x.id, kind: x.kind, cc: x.cc });
				/* lee 2026-12-27：自动组固定 24 个住宅落地（排序后前 24），机房不进自动组、只留手动选。 */
				if (x.kind === 0) {
					res_total++;
					let seen_r=false; for (let r0 in res_list) if (r0.t===t) seen_r=true; if (!seen_r) push(res_list, { t: t, id: x.id, cc: x.cc });
				}
			}
		}
		/* HP_HOMEIP_V6：家宽已独立先读并预留（见 HP_HOMEIP_V6 独立段）；
		 * dial=warp 无载体组时不注入并明说，不再静默清空。自动组总量仍 ≤24，
		 * dial=direct 不设 detour 直连拨号（无 WARP 前置也是家宽出口）。 */
		if (!length(hp_warp_carrier_tag) && length(hp_homeip_eps))
			hp_ep_cap_log(sprintf('🏠 家宽 %d 台：WARP 前置无载体组，拒绝直连注入；节点保持未启用。', length(hp_homeip_eps)));
		const hp_auto_cap = 24 - length(hp_homeip_eps);
		for (let pass = 0; pass < 2 && length(auto_tags) < hp_auto_cap; pass++)
			for (let r in res_list) {
				if (length(auto_tags) >= hp_auto_cap) break;
				const pref = !length(hp_warp_cc) || index(hp_warp_cc, r.cc) >= 0;
				if ((pass === 0) === pref && index(auto_tags, r.t) < 0) push(auto_tags, r.t);
			}
		if (length(auto_tags))
			hp_ep_cap_log(sprintf('⚡ 自动住宅出口：优先国家 %s，自动组 %d 个（指定国家优先、不足补满 24）。',
				length(hp_warp_cc) ? join(',', hp_warp_cc) : '全部', length(auto_tags)));
		if (length(hp_warp_carrier_tag) && length(land_all)) {
			/* 固定 24 个住宅落地的自动测速组：自动切到当前可用的最快住宅落地，AI 服务规则也走它；
			 * 无住宅落地时不建自动组，🏠落地选择 默认 🚀节点选择。 */
			if (length(auto_tags) || length(hp_homeip_eps)) {
				/* lee 2026-12-27：自动组 24 个住宅常驻（on_demand=false，如 FlClash 常驻隧道），
				 * 不再 24 路按需并发握手被探活判死；其余落地保持 on_demand。24 条常驻
				 * OpenVPN 隧道占内存，真机盯可用内存（刷机时 43MB）。 */
				/* HP_WARP_RESIDENT_V1：自动组仍24，常驻仅优先国家前N（默认8，
				 * hp_warp_resident，0=全常驻），其余 on_demand 选中唤醒，降握手/保活CPU。 */
				const hp_res_raw = uci.get(uciconfig, 'config', 'hp_warp_resident');
				const hp_res_cap = (hp_res_raw != null && match('' + hp_res_raw, /^[0-9]+$/)) ? +hp_res_raw : 24; /* lee 2026-12-28 定版：载体12/自动组24/落地24 */
				let resident_tags = [];
				if (hp_res_cap === 0) resident_tags = auto_tags;
				else {
					for (let t in auto_tags) {
						if (length(resident_tags) >= hp_res_cap) break;
						let cc = ''; for (let r in res_list) if (r.t === t) cc = r.cc;
						if (!length(hp_warp_cc) || index(hp_warp_cc, cc) >= 0) push(resident_tags, t);
					}
					for (let t in auto_tags) { if (length(resident_tags) >= hp_res_cap) break; if (index(resident_tags, t) < 0) push(resident_tags, t); }
				}
				/* HP_WARP_EMIT_SLIM_V1：落地只发住宅常驻+当前选中，其余不发；自动住宅组即已发常驻
				 * （hp_warp_resident=0 时自动组 24 全发）。载体省下的预算常驻默认恢复 8。 */
				for (let pass = 0; pass < 2; pass++)
				 for (let y in land_all) {
					const hp_sel = y.id === main_node || emitted_tags[y.t];
					if ((pass === 0) !== !!hp_sel) continue;
					if (index(resident_tags, y.t) >= 0 || hp_sel) {
						if (!emitted_tags[y.t] && !(hp_sel ? hp_tot_room() : hp_tot_room_reserve())) continue;
						const t = ensure_node_emitted(y.id);
						if (!t) continue;
						hp_tot_used = length(config.endpoints || []);
						for (let it in [ ...config.endpoints, ...config.outbounds ])
							if (it && it.tag === t) { it.detour = hp_warp_carrier_tag; break; }
						if (index(land_tags, t) < 0) push(land_tags, t);
					}
				 }
				auto_tags = filter(auto_tags, (t) => index(land_tags, t) >= 0);
				resident_tags = filter(resident_tags, (t) => index(land_tags, t) >= 0);
			/* HP_HOMEIP_V6：家宽进统一自动组+落地选择（WARP 在时）。 */
			hp_homeip_inject(hp_warp_carrier_tag);
			for (let t in hp_homeip_tags) { push(auto_tags, t); push(land_tags, t); }
				hp_ep_cap_log(sprintf('隧道总数 %d/%s（硬上限 hp_tunnel_total_cap，手动>家宽预留>自动>常驻截断）。', length(config.endpoints || []), hp_tot_cap ? ('' + hp_tot_cap) : '不限'));
				hp_ep_cap_log(sprintf('落地 endpoints 只发 %d/%d 个（住宅常驻+当前选中），其余不常驻。', length(land_tags), length(land_all)));
				for (let it in config.endpoints)
					if (it && index(resident_tags, it.tag) >= 0) it.on_demand = false;
				hp_ep_cap_log(sprintf('⚡ 自动住宅出口：自动组 %d 个，常驻 %d 个（优先国家前 %d），其余按需唤醒。', length(auto_tags), length(resident_tags), hp_res_cap));
				hp_warp_land_auto_tag = hp_uniq_out_tag('⚡ 自动住宅出口');
				push(config.outbounds, {
					type: 'urltest', tag: hp_warp_land_auto_tag, outbounds: auto_tags,
					url: 'https://www.gstatic.com/generate_204', interval: '30m', tolerance: 50, idle_timeout: '30m', interrupt_exist_connections: true
				});
				emitted_tags[hp_warp_land_auto_tag] = true;
				/* HP_WARP_GATE_V1 健康门控：fallback[住宅自动组, 🚀节点选择]。
				 * 住宅优先不变（fallback 按序试，住宅通就永远走住宅，不像 urltest 混组
				 * 按延迟选载体）；住宅全死拨号失败才切节点选择，拨号失败切备用、恢复自动切回，
				 * 恢复自动切回。主出口/AI 走门控组，不再走死链。 */
				hp_warp_gate_tag = hp_uniq_out_tag('🏠 住宅优先出口');
				push(config.outbounds, {
					type: 'fallback', tag: hp_warp_gate_tag,
					outbounds: [ hp_warp_land_auto_tag, hp_warp_carrier_tag ]
				});
				emitted_tags[hp_warp_gate_tag] = true;
				if (res_total > length(auto_tags))
					hp_ep_cap_log(sprintf('⚡ 自动住宅出口：住宅落地共 %d 个，自动组固定取排序前 %d 个，其余 %d 个住宅与全部机房落地只在「🏠 落地选择」手动选。',
						res_total, length(auto_tags), res_total - length(auto_tags)));
			}
			/* 无住宅自动组时仍发当前选中落地，落地选择不消失。 */
			if (!length(auto_tags))
				for (let y in land_all)
					if (y.id === main_node || emitted_tags[y.t]) {
						const t = ensure_node_emitted(y.id);
						if (!t) continue;
						for (let it in [ ...config.endpoints, ...config.outbounds ])
							if (it && it.tag === t) { it.detour = hp_warp_carrier_tag; break; }
						if (index(land_tags, t) < 0) push(land_tags, t);
					}
			hp_warp_landing_tag = hp_uniq_out_tag('🏠 落地选择');
			let mem = length(auto_tags) ? [ hp_warp_gate_tag, hp_warp_land_auto_tag, hp_warp_carrier_tag ] : [ hp_warp_carrier_tag ];
			for (let t in land_tags) push(mem, t);
			push(config.outbounds, {
				type: 'selector', tag: hp_warp_landing_tag, outbounds: mem,
				default: length(auto_tags) ? hp_warp_gate_tag : hp_warp_carrier_tag, interrupt_exist_connections: true
			});
			emitted_tags[hp_warp_landing_tag] = true;
			/* HP_PROBE_DNS_V2：探活域名 DNS 走独立 probe-dns（8.8.8.8+1.1.1.1 TCP，
			 * detour 🚀节点选择载体），不走 main-dns——main-dns 的 detour 是 main-out/
			 * 住宅门控，urltest 探活先要解析 gstatic、解析又要等探活选出口，循环依赖
			 * 致 empty result 全体 65535 假死。reject AAAA 强制 IPv4（住宅 block_ipv6，
			 * AAAA 先答会让探活拨 IPv6 被拒）。无节点选择（无 WARP）回退 main-dns，
			 * 不生成悬空引用。只限公共探活域名。 */
			if (config.dns && type(config.dns.rules) === 'array' && type(config.dns.servers) === 'array') {
				let hp_probe_srv = '';
				if (length(hp_warp_carrier_tag) && emitted_tags[hp_warp_carrier_tag]) {
					let hp_has_probe_dns = false;
					for (let srv in config.dns.servers) if (srv && srv.tag === 'probe-dns') hp_has_probe_dns = true;
					if (!hp_has_probe_dns)
						push_dns_group('probe-dns', [ '8.8.8.8', '1.1.1.1' ], 'tcp', hp_warp_carrier_tag, 'ipv4_only');
					hp_probe_srv = 'probe-dns';
				} else {
					for (let srv in config.dns.servers) if (srv && srv.tag === 'main-dns') hp_probe_srv = 'main-dns';
				}
				if (length(hp_probe_srv))
					config.dns.rules = [
						{ domain: [ 'www.gstatic.com', 'www.google.com', 'www.youtube.com', 'cp.cloudflare.com' ], query_type: [28, 64, 65], action: 'reject' },
						{ domain: [ 'www.gstatic.com', 'www.google.com', 'www.youtube.com', 'cp.cloudflare.com' ], action: 'route', server: hp_probe_srv },
						...config.dns.rules ];
			}
			/* HP_AI_GATE_V1 AI 服务（hp_ai_noncn）直连优先：先用海外 AI 探活
			 * 通过的 app-ai_noncn-out；风险或不支持时回退住宅家宽出口。
			 * 主流量门控不变。AI 组不存在或是
			 * main/direct 时维持现状，不建悬空/直连门控。 */
			if (hp_warp_on && length(auto_tags) && emitted_tags['app-ai_noncn-out'] && type(config.route?.rules) === 'array') {
				let hp_ai_out = null;
				for (let o in config.outbounds)
					if (o && o.tag === 'app-ai_noncn-out') hp_ai_out = o;
				let hp_ai_hits = 0;
				for (let r in config.route.rules)
					if (r && r.outbound === 'app-ai_noncn-out') hp_ai_hits++;
				if (hp_ai_hits && hp_ai_out && hp_ai_out.type !== 'direct' &&
				    hp_ai_out.tag !== 'main-out' && hp_ai_out.tag !== 'direct-out') {
					hp_ai_gate_tag = hp_uniq_out_tag('🏠 AI 直连优先出口');
					push(config.outbounds, {
						type: 'fallback', tag: hp_ai_gate_tag,
						outbounds: [ 'app-ai_noncn-out', hp_warp_land_auto_tag ]
					});
					emitted_tags[hp_ai_gate_tag] = true;
					for (let r in config.route.rules)
						if (r && r.outbound === 'app-ai_noncn-out') r.outbound = hp_ai_gate_tag;
					hp_ep_cap_log(sprintf('AI 服务组改用「%s」（AI 可直连优先，失败回退住宅 %d 个）。', hp_ai_gate_tag, length(auto_tags)));
				}
			}
			hp_ep_cap_log(sprintf('WARP 落地选择：载体 %d 个（%s），落地 %d 个（住宅 %d），自动组 %s（%d 个）；「%s」首项 %s。',
				length(car_tags), hp_warp_carrier_tag, length(land_tags), res_total, hp_warp_land_auto_tag || '无', length(auto_tags), hp_warp_landing_tag, length(auto_tags) ? hp_warp_land_auto_tag : hp_warp_carrier_tag));
			/* 主节点是自动测速/故障转移/负载均衡时，主流量走自动住宅出口。
			 * 在 HomeProxy 选具体落地节点作为主节点时 main_node 是节点 ID，保留该选择不被覆盖。 */
			const hp_main_auto = (main_node === 'urltest' || main_node === 'fallback' || main_node === 'balancer');
			if (hp_warp_on && hp_main_auto && config.route) {
				config.route.final = hp_warp_landing_tag;
				hp_ep_cap_log(sprintf('主流量出口已切到「%s」（默认首项「%s」；hp_warp_landing=0 可关闭）。',
					hp_warp_landing_tag, length(auto_tags) ? hp_warp_land_auto_tag : hp_warp_carrier_tag));
			}
		}
	}

	/* HP_HOMEIP_V6 独立段：WARP 落地/载体不在（或自动组没建成）时家宽照样
	 * 注入——仅允许经 WARP 载体拨号；无载体时拒绝注入，绝不直连。自建 ⚡自动住宅出口/
	 * 🏠住宅优先出口/🏠落地选择统一出口并接主流量（主节点自动模式时），
	 * AI 组存在时同样住宅优先回退指定 AI 组。不依赖住宅落地存亡。 */
	if (length(hp_homeip_eps) && !length(hp_homeip_tags)) {
		const hp_hi_detour = hp_warp_carrier_tag;
		hp_homeip_inject(hp_hi_detour);
		if (length(hp_homeip_tags)) {
			if (!length(hp_warp_land_auto_tag)) {
				hp_warp_land_auto_tag = hp_uniq_out_tag('⚡ 自动住宅出口');
				push(config.outbounds, {
					type: 'urltest', tag: hp_warp_land_auto_tag, outbounds: hp_homeip_tags,
					url: 'https://www.gstatic.com/generate_204', interval: '30m', tolerance: 50, idle_timeout: '30m', interrupt_exist_connections: true
				});
				emitted_tags[hp_warp_land_auto_tag] = true;
			}
			if (!length(hp_warp_gate_tag)) {
				hp_warp_gate_tag = hp_uniq_out_tag('🏠 住宅优先出口');
				push(config.outbounds, {
					type: 'fallback', tag: hp_warp_gate_tag,
					outbounds: length(hp_warp_carrier_tag) ? [ hp_warp_land_auto_tag, hp_warp_carrier_tag ] : [ hp_warp_land_auto_tag, 'direct-out' ]
				});
				emitted_tags[hp_warp_gate_tag] = true;
			}
			if (!length(hp_warp_landing_tag)) {
				hp_warp_landing_tag = hp_uniq_out_tag('🏠 落地选择');
				let mem = [ hp_warp_gate_tag, hp_warp_land_auto_tag ];
				if (length(hp_warp_carrier_tag)) push(mem, hp_warp_carrier_tag);
				for (let t in hp_homeip_tags) push(mem, t);
				push(config.outbounds, {
					type: 'selector', tag: hp_warp_landing_tag, outbounds: mem,
					default: hp_warp_gate_tag, interrupt_exist_connections: true
				});
				emitted_tags[hp_warp_landing_tag] = true;
			}
			if (hp_warp_on && (main_node === 'urltest' || main_node === 'fallback' || main_node === 'balancer') && config.route) {
				config.route.final = hp_warp_landing_tag;
				hp_ep_cap_log(sprintf('🏠 家宽独立出口已接主流量：「%s」（默认「%s」）。', hp_warp_landing_tag, hp_warp_gate_tag));
			}
			if (hp_warp_on && !length(hp_ai_gate_tag) && emitted_tags['app-ai_noncn-out'] && type(config.route?.rules) === 'array') {
				let hp_ai_hits = 0;
				for (let r in config.route.rules)
					if (r && r.outbound === 'app-ai_noncn-out') hp_ai_hits++;
				if (hp_ai_hits) {
					hp_ai_gate_tag = hp_uniq_out_tag('🏠 AI 直连优先出口');
					push(config.outbounds, {
						type: 'fallback', tag: hp_ai_gate_tag,
						outbounds: [ 'app-ai_noncn-out', hp_warp_land_auto_tag ]
					});
					emitted_tags[hp_ai_gate_tag] = true;
					for (let r in config.route.rules)
						if (r && r.outbound === 'app-ai_noncn-out') r.outbound = hp_ai_gate_tag;
					hp_ep_cap_log(sprintf('AI 服务组改用「%s」（AI 可直连优先，失败回退住宅家宽）。', hp_ai_gate_tag));
				}
			}
		}
	}
	/* HP_CHAIN_RESIDENT_EXIT_V1：本地双跳订阅的住宅落地（OpenVPN 端点，detour 为
	 * CF_PRE 等链式前置组）只被 HP_CHAIN_DETOUR 改写前置，从未进入 ⚡ 自动住宅出口、
	 * 🏠 住宅优先出口、🏠 落地选择 与 AI 直连优先回退组，真机 .47 住宅自动出口整组缺失。
	 * 收齐标签含「住宅」的链式端点，补齐自动组/门控/落地选择/主流量/AI 回退。 */
	if (!length(hp_warp_land_auto_tag) && !length(hp_homeip_tags) && hp_warp_on) {
		let hp_cr_eps = [];
		const hp_cr_ccs = { '日本': 'JP', '韩国': 'KR', '美国': 'US', '台湾': 'TW', '香港': 'HK', '新加坡': 'SG',
			'英国': 'GB', '德国': 'DE', '法国': 'FR', '加拿大': 'CA', '澳大利亚': 'AU', '荷兰': 'NL',
			'俄罗斯': 'RU', '印度': 'IN', '巴西': 'BR', '越南': 'VN', '泰国': 'TH', '阿根廷': 'AR', '罗马尼亚': 'RO' };
		uci.foreach(uciconfig, ucinode, (ncfg) => {
			if (!hp_node_is_endpoint(ncfg)) return;
			const d = hp_ep_detour(ncfg);
			if (!length(d) || d === '🚀 节点选择') return;
			const lbl = '' + (ncfg.label || '');
			if (!match(lbl, /住宅/)) return;
			let cc = '';
			const ln = length(lbl);
			for (let i = 0; i + 7 < ln; i++) {
				if (ord(lbl, i) === 0xF0 && ord(lbl, i + 1) === 0x9F && ord(lbl, i + 2) === 0x87 &&
				    ord(lbl, i + 4) === 0xF0 && ord(lbl, i + 5) === 0x9F && ord(lbl, i + 6) === 0x87) {
					const b3 = ord(lbl, i + 3), b7 = ord(lbl, i + 7);
					if (b3 >= 0xA6 && b3 <= 0xBF && b7 >= 0xA6 && b7 <= 0xBF) {
						cc = chr(65 + b3 - 0xA6) + chr(65 + b7 - 0xA6);
						break;
					}
				}
			}
			if (!length(cc)) for (let nm in keys(hp_cr_ccs))
				if (index(lbl, nm) >= 0) { cc = hp_cr_ccs[nm]; break; }
			push(hp_cr_eps, { id: ncfg['.name'], t: node_out_tag(ncfg['.name']), cc: cc, lbl: lbl });
		});
		/* HP_CHAIN_RESIDENT_HEALTH_V1：经 hp_ep_cap 按测速记录筛选，只启用测得通 / 待测的住宅
		 * 落地（测不通的排最后并跳过），数量受 hp_tunnel_cap 限制；同时把端点登记进
		 * hp-tunnels.json，hp_tunnel_health / hp_tunnel_scan 会持续记录健康状态。 */
		let hp_cr_ids = map(hp_cr_eps, (x) => x.id);
		let hp_cr_pick = length(hp_cr_ids) ? hp_ep_cap(hp_cr_ids, '自动住宅出口', false) : [];
		let hp_cr_tags = [];
		for (let id in hp_cr_pick) {
			if (length(hp_cr_tags) >= 24) break;
			if (!hp_tot_room()) continue;
			const t = ensure_node_emitted(id);
			if (t && index(hp_cr_tags, t) < 0) { push(hp_cr_tags, t); hp_tot_used = length(config.endpoints || []); }
		}
		for (let it in config.endpoints)
			if (it && index(hp_cr_tags, it.tag) >= 0) it.on_demand = false;
		if (length(hp_cr_tags)) {
			hp_warp_land_auto_tag = hp_uniq_out_tag('⚡ 自动住宅出口');
			push(config.outbounds, {
				type: 'urltest', tag: hp_warp_land_auto_tag, outbounds: hp_cr_tags,
				url: 'https://www.gstatic.com/generate_204', interval: '30m', tolerance: 50,
				idle_timeout: '30m', interrupt_exist_connections: true
			});
			emitted_tags[hp_warp_land_auto_tag] = true;
			const hp_cr_fb = length(hp_warp_carrier_tag) ? hp_warp_carrier_tag : (emitted_tags['main-out'] ? 'main-out' : 'direct-out');
			hp_warp_gate_tag = hp_uniq_out_tag('🏠 住宅优先出口');
			push(config.outbounds, {
				type: 'fallback', tag: hp_warp_gate_tag,
				outbounds: [ hp_warp_land_auto_tag, hp_cr_fb ]
			});
			emitted_tags[hp_warp_gate_tag] = true;
			hp_warp_landing_tag = hp_uniq_out_tag('🏠 落地选择');
			let hp_cr_mem = [ hp_warp_gate_tag, hp_warp_land_auto_tag ];
			if (length(hp_warp_carrier_tag)) push(hp_cr_mem, hp_warp_carrier_tag);
			push(config.outbounds, {
				type: 'selector', tag: hp_warp_landing_tag, outbounds: hp_cr_mem,
				default: hp_warp_gate_tag, interrupt_exist_connections: true
			});
			emitted_tags[hp_warp_landing_tag] = true;
			hp_ep_cap_log(sprintf('⚡ 自动住宅出口：本地双跳住宅落地 %d 个（%s），「%s」默认「%s」。',
				length(hp_cr_tags), join(',', slice(map(hp_cr_eps, (x) => x.cc), 0, 4)), hp_warp_landing_tag, hp_warp_gate_tag));
			if ((main_node === 'urltest' || main_node === 'fallback' || main_node === 'balancer') && config.route) {
				config.route.final = hp_warp_landing_tag;
				hp_ep_cap_log(sprintf('主流量出口已切到「%s」（默认首项「%s」）。', hp_warp_landing_tag, hp_warp_gate_tag));
			}
			if (emitted_tags['app-ai_noncn-out'] && type(config.route?.rules) === 'array') {
				let hp_ai_hits = 0;
				for (let r in config.route.rules)
					if (r && r.outbound === 'app-ai_noncn-out') hp_ai_hits++;
				if (hp_ai_hits) {
					hp_ai_gate_tag = hp_uniq_out_tag('🏠 AI 直连优先出口');
					push(config.outbounds, {
						type: 'fallback', tag: hp_ai_gate_tag,
						outbounds: [ 'app-ai_noncn-out', hp_warp_land_auto_tag ]
					});
					emitted_tags[hp_ai_gate_tag] = true;
					for (let r in config.route.rules)
						if (r && r.outbound === 'app-ai_noncn-out') r.outbound = hp_ai_gate_tag;
					hp_ep_cap_log(sprintf('AI 服务组改用「%s」（AI 可直连优先，失败回退住宅 %d 个）。', hp_ai_gate_tag, length(hp_cr_tags)));
				}
			}
		}
	}
	if (length(keys(hp_chain_meta)))
	for (let item in [ ...config.endpoints, ...config.outbounds ]) {
		if (!item || !length(item.detour)) continue;
		delete item.routing_mark;
		if (emitted_tags[item.detour] && item.detour !== item.tag) continue;
		if (label_to_id[item.detour]) {
			const t = ensure_node_emitted(label_to_id[item.detour]);
			if (t && t !== item.tag) { item.detour = t; continue; }
		}
		if (length(hp_warp_carrier_tag) && item.detour === '🚀 节点选择') { item.detour = hp_warp_carrier_tag; continue; }
		const meta = hp_chain_meta[item.tag] || {};
		const gh = meta.grouphash || 'auto';
		/* HP_CHAIN_WARP_FRONT_V1：同一订阅的无 detour 端点（WARP AmneziaWG/WireGuard/MASQUE）
		 * 也并进「隧道前置」候选，与普通前置一起测速选优。 */
		let cand_ids = [];
		for (let fi in (gh_fronts[gh] || [])) push(cand_ids, fi);
		for (let ei in (gh_eps[gh] || [])) push(cand_ids, ei);
		let fg_key = length(gh_fronts[gh] || []) ? gh : (length(cand_ids) ? ('ep:' + gh) : 'any');
		if (!length(cand_ids)) cand_ids = all_fronts;
		if (length(cand_ids)) {
			const fg_tag = hp_front_tag(fg_key);
			if (!built_front_groups[fg_tag]) {
				let ftags = [];
				for (let j = 0; j < length(cand_ids) && length(ftags) < 16; j++) {
					const t = ensure_node_emitted(cand_ids[j]);
					if (t && t !== item.tag) push(ftags, t);
				}
				if (length(ftags)) {
					push(config.outbounds, {
						type: 'urltest',
						tag: fg_tag,
						outbounds: ftags,
						url: 'https://www.google.com/generate_204',
						interval: hp_front_iv + 'm',
						tolerance: 80,
						idle_timeout: '60m'
					});
					emitted_tags[fg_tag] = true;
					built_front_groups[fg_tag] = true;
				}
			}
			if (emitted_tags[fg_tag]) { item.detour = fg_tag; continue; }
		}
		if (emitted_tags['main-out'] && item.tag !== 'main-out' && !main_members[item.tag]) {
			item.detour = 'main-out';
			continue;
		}
		delete item.detour;
		if (length(self_mark)) item.routing_mark = int(self_mark);
	}
	/* HP_CHAIN_WARP_AI_V1：把进入「隧道前置」的 WARP 端点（AmneziaWG / WireGuard / MASQUE）
	 * 也加入 app-ai_noncn-out（AI 服务·非大陆组），由核心 AI 探活（Gemini/ChatGPT/Muse）
	 * 选出真能过 AI 的节点；住宅出口回退逻辑不变。 */
	let hp_wai_grp = null;
	for (let o in config.outbounds)
		if (o && o.tag === 'app-ai_noncn-out' && type(o.outbounds) === 'array') { hp_wai_grp = o; break; }
	if (hp_wai_grp) {
		let hp_wai_front = {};
		for (let o in config.outbounds)
			if (o && type(o.tag) === 'string' && index(o.tag, '隧道前置') === 0 && type(o.outbounds) === 'array')
				for (let m in o.outbounds) hp_wai_front[m] = true;
		let hp_wai_types = { wireguard: 1, awg: 1, amneziawg: 1, warp: 1, masque: 1, 'masque-client': 1 };
		let hp_wai_added = 0;
		for (let e in config.endpoints)
			if (e && hp_wai_types[e.type] && hp_wai_front[e.tag] && index(hp_wai_grp.outbounds, e.tag) < 0) {
				push(hp_wai_grp.outbounds, e.tag);
				hp_wai_added++;
			}
		if (hp_wai_added)
			hp_ep_cap_log(sprintf('AI 服务组加入 WARP 前置 %d 个（AmneziaWG/WireGuard/MASQUE），由 AI 探活选优。', hp_wai_added));
	}
}
/* HP_CHAIN_DETOUR end */
/* lee 2026-12-27：HP_OVPN_RELAY 本机 socks 中转整段去除（面板开关没开住宅仍全死，
 * 与 FlClash 直连 detour 不一致）；核心已打 HP_OVPN_DEADLINE 补丁，detour 直连前置。
 * 只保留 auth_retry 默认：VPNGate 偶发 AUTH_FAILED 时默认 none 会把端点永久停掉。 */
if (type(config.endpoints) == 'array')
	for (let e in config.endpoints)
		if (e && e.type == 'openvpn-client' && !length(e.auth_retry)) e.auth_retry = 'nointeract';
/* HP_NETQ_PATH_V1: loopback-only measurement inbounds, forced before all
 * split rules. hp-netq-direct -> direct-out (Aliyun, china-dns).
 * hp-netq-proxy -> current proxy outbound (lee 2026-12-15: Google/GitHub/
 * YouTube real-site via current outbound SOCKS, one request each, at most
 * 3 Worker/KV requests per manual round). route.final may be direct-out
 * in bypass mode while split rules still proxy overseas sites; then use
 * main-out, otherwise the check inbound never exists and Google always
 * fails although overseas sites open (lee 2026-12-16). */
let hp_netq_out = null;
if (config.route && config.route.final && config.route.final != 'direct-out' && config.route.final != 'block-out')
 hp_netq_out = config.route.final;
else
 for (let o in config.outbounds || [])
  if (o.tag == 'main-out' || o.tag == 'hp-score-out') { hp_netq_out = o.tag; if (o.tag == 'main-out') break; }
if (hp_netq_out) {
 let used={},tags={};
 for (let i in config.inbounds || []) { used[i.listen_port]=true; tags[i.tag]=true; }
 config.inbounds=config.inbounds || [];
 if (!tags['hp-netq-direct']) {
  let port=5341;
  while (used[port]) port++;
  used[port]=true;
  push(config.inbounds,{type:'mixed',tag:'hp-netq-direct',listen:'127.0.0.1',listen_port:port});
  config.route.rules=[{inbound:'hp-netq-direct',action:'route',outbound:'direct-out'},...(config.route.rules || [])];
  if (config.dns) {
   let has_cn=false;
   for (let srv in config.dns.servers || []) if (srv.tag == 'china-dns') has_cn=true;
   config.dns.rules=[{inbound:'hp-netq-direct',action:'route',server:has_cn?'china-dns':'default-dns'},...(config.dns.rules || [])];
  }
 }
 if (!tags['hp-netq-proxy']) {
  let port=5342;
  while (used[port]) port++;
  used[port]=true;
  push(config.inbounds,{type:'mixed',tag:'hp-netq-proxy',listen:'127.0.0.1',listen_port:port});
  config.route.rules=[{inbound:'hp-netq-proxy',action:'route',outbound:hp_netq_out},...(config.route.rules || [])];
  if (config.dns) {
   let has_def=false;
   for (let srv in config.dns.servers || []) if (srv.tag == 'default-dns') has_def=true;
   if (has_def) config.dns.rules=[{inbound:'hp-netq-proxy',action:'route',server:'default-dns'},...(config.dns.rules || [])];
  }
 }
}
/* HP_NETQ_PATH end */
/* HP_SCORE_V1: removed score selector; shared probe backend remains. */
/* HP_SCORE_V1 end */
/* HP_URLTEST_INTERVAL_30M: every generated urltest group probes every 30m, idle 60m.
 * Covers main-out / UDP main / app-rule / custom groups from upstream (UCI default 180s)
 * plus layer-built front/OpenVPN/placeholder groups; old short UCI values cannot win. */
if (config.outbounds) {
 for (let hp_uti_o in config.outbounds) {
  if (hp_uti_o && hp_uti_o.type == 'urltest') {
   /* HP_PROBE_STAGGER_V1：各组间隔按组名错峰 30-44m，避免整点数百节点同步探活
      压垮 RT-AC42U/DNS 造成 65535 假死；idle 90m ≥ 间隔。 */
   let hp_uti_h = 0;
   for (let hp_uti_i = 0; hp_uti_i < length(hp_uti_o.tag || ''); hp_uti_i++) hp_uti_h += ord(hp_uti_o.tag, hp_uti_i);
   /* HP_CRITICAL_PROBE_V1 .23：关键组 5-10m 错峰密探，上游死亡快速切换；
      其余组 45-70m 省 CPU。idle 均 ≥ 间隔不停探。 */
   if (hp_uti_o.tag == 'main-out' || hp_uti_o.tag == '⚡ 自动选择' || hp_uti_o.tag == '⚡ 自动住宅出口') {
    hp_uti_o.interval = (5 + (hp_uti_h % 6)) + 'm';
    hp_uti_o.idle_timeout = '30m';
    hp_uti_o.tolerance = 50;
    hp_uti_o.interrupt_exist_connections = true;
   } else {
    hp_uti_o.interval = (45 + (hp_uti_h % 26)) + 'm'; /* HP_PROBE_STAGGER_V2 45-70m */
    hp_uti_o.idle_timeout = '120m';
   }
  }
 }
}
/* HP_URLTEST_INTERVAL_30M end */
/* HP_SHARED_PROBE_V1: downward-compatible shared probing. Groups keep ALL
 * their nodes (extra nodes are not dropped); identical nodes are probed once.
 * Core urltest groups cannot share results, so big groups (>=24 leaves) that
 * overlap another big group become selectors listed in the marker selector
 * hp-shared-probe-groups. The score backend probes the union once per 30min
 * round and switches each selector to the best node inside its own pool.
 * HP_NO_QUOTA_PROBE: core urltest sends HTTP through the node, which spends
 * lee's Worker quota. Every urltest/fallback/balancer group that is not
 * provably tunnel-only (MASQUE/WARP/WireGuard/OpenVPN chain with no ordinary
 * proxy detour) becomes a selector; the backend ranks leaves by direct TCP
 * zero-edge public generate_204 + actual-SNI trace (no WS/proxy request, quota 0). Tunnel-only
 * groups keep urltest because probing through them cannot invoke a Worker.
 * Rule references/order and direct/block/reject are untouched. */
if (config.outbounds && config.route) {
 let hp_sp_tags = {};
 for (let hp_sp_o in config.outbounds) if (hp_sp_o && hp_sp_o.tag) hp_sp_tags[hp_sp_o.tag] = hp_sp_o;
 for (let hp_sp_e in config.endpoints || []) if (hp_sp_e && hp_sp_e.tag) hp_sp_tags[hp_sp_e.tag] = hp_sp_e;
 let hp_sp_flat_list; hp_sp_flat_list = function(tag, out, set, depth, seen) {
  let o = hp_sp_tags[tag];
  if (o && depth < 5 && type(o.outbounds) == 'array' &&
      index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
   if (seen[tag]) return;
   seen[tag] = true;
   for (let m in o.outbounds) hp_sp_flat_list(m, out, set, depth + 1, seen);
   delete seen[tag];
   return;
  }
  if (!set[tag]) { set[tag] = true; push(out, tag); }
 };
 let hp_sp_tunnel = { warp:true, masque:true, 'masque-client':true, wireguard:true, awg:true,
  amneziawg:true, 'openvpn-client':true, 'openvpn-server':true };
 let hp_sp_safe; hp_sp_safe = function(tag, seen) {
  if (!tag || seen[tag]) return false;
  let o = hp_sp_tags[tag]; if (!o) return false;
  seen[tag] = true;
  let ok = false;
  if (!length(o.detour || '') || hp_sp_safe(o.detour, seen)) {
   if (hp_sp_tunnel[o.type]) ok = true;
   else if (type(o.outbounds) == 'array' && length(o.outbounds) &&
            index([ 'urltest', 'fallback', 'balancer', 'selector' ], o.type) >= 0) {
    ok = true;
    for (let m in o.outbounds) if (!hp_sp_safe(m, seen)) { ok = false; break; }
   }
  }
  delete seen[tag];
  return ok;
 };
 let hp_sp_cands = [];
 for (let hp_sp_o in config.outbounds) {
  if (!hp_sp_o || index([ 'urltest', 'fallback', 'balancer' ], hp_sp_o.type) < 0 ||
      type(hp_sp_o.outbounds) != 'array' || !length(hp_sp_o.outbounds))
   continue;
  let t = hp_sp_o.tag;
  if (t == 'hp-score-out' || t == 'hp-shared-probe-groups') continue;
  /* HP_GATE_NO_SHARED_PROBE_V1 lee 2026-12-28：健康门 fallback[住宅自动组, 回退组]
     不得被零额度共享测速展开成 selector——展开后默认固定单个住宅、住宅全死
     不自动回退 AI 组/载体。门组保持 fallback 2 成员，成员组各自测速。 */
  if ((length(hp_warp_gate_tag) && t == hp_warp_gate_tag) ||
      (length(hp_ai_gate_tag) && t == hp_ai_gate_tag)) continue;
  /* HP_MAIN_MANUAL: 自动(默认)=main-out 保留核心原生 urltest 测速选优;
     手动(hp_main_manual=1)=main-out 改 selector 且不进共用测速名单,
     分组面板点选的节点不被后台自动切换。其余组仍零额度 selector。 */
  let hp_main_manual = false;
  try { hp_main_manual = (uci.get(uciconfig, ucimain, 'hp_main_manual') == '1'); } catch (e) { }
  if (t == 'main-out' && !hp_main_manual) continue;
  if (hp_sp_safe(t, {})) continue; /* 纯隧道组：经它测速不进 Worker，保留原测速 */
  if (hp_ai_core_probe && hp_core_probe_tags[t]) continue; /* HP_AI_CORE_PROBE_V1：AI/Muse 组保留核心 URLTest（hp_ai_core_probe=0 改回零额度） */
  let leaves = [], set = {};
  hp_sp_flat_list(t, leaves, set, 0, {});
  let real = filter(leaves, function(m) { return m != 'direct-out' && m != 'block-out' && m != 'reject-out'; });
  if (length(real))
   push(hp_sp_cands, { tag: t, obj: hp_sp_o, leaves: leaves, set: set, n: length(real) });
 }
 /* 从多到少排：大组先测，它测过的节点后面各组跳过不重复 */
 sort(hp_sp_cands, function(a, b) { return b.n - a.n; });
 let hp_sp_part = hp_sp_cands;
 if (length(hp_sp_part)) {
  let hp_sp_seen = {}, hp_sp_union = 0, hp_sp_desc = [];
  for (let hp_sp_c in hp_sp_part) {
   let hp_sp_new = 0;
   for (let m in hp_sp_c.leaves)
    if (m != 'direct-out' && m != 'block-out' && m != 'reject-out' && !hp_sp_seen[m]) {
     hp_sp_seen[m] = true; hp_sp_new++; hp_sp_union++;
    }
   push(hp_sp_desc, hp_sp_c.tag + ' ' + hp_sp_c.n + '个(新测' + hp_sp_new + ')');
   /* 改 selector：成员=自己全部节点（展开嵌套组，保证最优节点能被选中），
      默认保留原默认（还在池里时），否则第一个节点 */
   let hp_sp_def = hp_sp_c.obj.default;
   if (!hp_sp_def || !hp_sp_c.set[hp_sp_def]) hp_sp_def = hp_sp_c.leaves[0];
   hp_sp_c.obj.type = 'selector';
   hp_sp_c.obj.outbounds = hp_sp_c.leaves;
   hp_sp_c.obj.default = hp_sp_def;
   hp_sp_c.obj.interrupt_exist_connections = false;
   delete hp_sp_c.obj.url;
   delete hp_sp_c.obj.interval;
   delete hp_sp_c.obj.idle_timeout;
   delete hp_sp_c.obj.tolerance;
  }
  if (!hp_sp_tags['hp-shared-probe-groups']) {
   let hp_sp_names = [];
   for (let hp_sp_c in hp_sp_part) if (hp_sp_c.tag != 'main-out') push(hp_sp_names, hp_sp_c.tag);
   if (length(hp_sp_names))
    push(config.outbounds, { type: 'selector', tag: 'hp-shared-probe-groups',
     outbounds: hp_sp_names, default: hp_sp_names[0], interrupt_exist_connections: false });
  }
  try {
   hp_ep_cap_log(sprintf('零额度测速：各组从多到少去重（%s），节点按优选域名/SNI 分组、源 IP 去重，只测公共 generate_204 + 实际 SNI TLS/trace（不发 WS/代理请求、扣额度 0）；每组节点全保留、按共享结果在自己池里选最优，纯隧道组保留原测速（不进 Worker）。',
    join('、', hp_sp_desc), hp_sp_union));
  } catch (e) { }
 }
}
/* HP_SHARED_PROBE_V1 end */
/* HP_CN_CORE_FALLBACK_V1 HP_CN_CORE_FALLBACK_V2 HP_CN_CORE_FALLBACK_V3: with the
   firewall China bypass on, mainland IPv4/IPv6 destinations normally never reach
   the core. If a mainland IPv4 still does (empty or stale nft set), send it direct
   only after every app rule (proxy/reject content filters) and the customsite
   rules, so higher-priority Cloudflare/Google/Telegram/Twitter IP rules win over
   the China direct fallback. Mainland IPv6 is intentionally NOT matched here: a
   core direct-out would use the router's own IPv6 address and break the page, so a
   leaked IPv6 instead goes to the main proxy. Forced proxy destinations (access
   control wan_proxy_*) are excluded so they keep their normal routing. fzxb-cn4 is
   IPv4-only and already loaded for the bypass-off split, so this adds no download. */
if (routing_mode === 'bypass_mainland_china' && bypass_china_ip &&
    type(config.route?.rules) === 'array') {
	let hp_fb_sets = [];
	if (rule_set_defined('fzxb-cn4'))
		push(hp_fb_sets, 'fzxb-cn4');
	const hp_fb_manual = filter(hp_cn_manual_cidr_list(), (c) => index(c, ':') < 0);
	if (length(hp_fb_manual)) {
		if (!rule_set_defined('manual-cn-ip-v4'))
			push(config.route.rule_set, { type: 'inline', tag: 'manual-cn-ip-v4', rules: [ { ip_cidr: hp_fb_manual } ] });
		push(hp_fb_sets, 'manual-cn-ip-v4');
	}
	const hp_fb_force = valid_ip_list([
		...normalizeList(uci.get(uciconfig, ucicontrol, 'wan_proxy_ipv4_ips')),
		...normalizeList(uci.get(uciconfig, ucicontrol, 'wan_proxy_ipv6_ips'))
	]);
	const hp_fb_rule = length(hp_fb_force) ?
		{ type: 'logical', mode: 'and', rules: [ { rule_set: hp_fb_sets }, { ip_cidr: hp_fb_force, invert: true } ],
		  action: 'route', outbound: 'direct-out' } :
		{ rule_set: hp_fb_sets, action: 'route', outbound: 'direct-out' };
	/* HP_CN_CORE_FALLBACK_V3: append after all app rules and customsite rules; only
	   a leaked mainland IPv4 that matched none of them goes direct. */
	const hp_fb_at = length(config.route.rules);
	if (length(hp_fb_sets))
		splice(config.route.rules, hp_fb_at, 0, hp_fb_rule);
}
/* HP_CN_CORE_FALLBACK_V1 HP_CN_CORE_FALLBACK_V2 end */
/* HP_ECH_GUARD_V1: Cloudflare ECH hides the real site name. The browser sends the
   outer name cloudflare-ech.com in the ClientHello, so sniff sees that instead of
   e.g. huavod.com; no domain rule matches and the connection falls through to the
   Cloudflare app rule (geosite cloudflare lists cloudflare-ech.com, geoip cloudflare
   covers the IP), which is often direct-out: the site sees a mainland IP.
   1) DNS: HTTPS/SVCB (type 65/64) queries get an empty NOERROR answer for every
      name, so browsers that use the router DNS never get an ECH config and send the
      real SNI. predefined, not reject: reject turns into a silent drop after 50 hits
      in 30 s, and every page load asks type 65, so clients would wait for timeouts.
   2) Route: browsers with their own DoH can still use ECH; cloudflare-ech.com goes
      to the main proxy right after sniff, never direct.
   homeproxy.config.hp_ech_guard='0' turns both off (unset or '1' = on). */
if (!isEmpty(main_node) && uci.get(uciconfig, ucimain, 'hp_ech_guard') !== '0') {
	if (type(config.route?.rules) === 'array' && outbound_tag_defined(main_out_tag)) {
		let hp_ech_at = 0;
		for (let hp_i = 0; hp_i < length(config.route.rules); hp_i++) {
			const hp_r = config.route.rules[hp_i];
			if (hp_r.action === 'sniff' || hp_r.action === 'hijack-dns' || hp_r.inbound)
				hp_ech_at = hp_i + 1;
			else
				break;
		}
		splice(config.route.rules, hp_ech_at, 0,
			{ domain: [ 'cloudflare-ech.com' ], action: 'route', outbound: main_out_tag });
	}
	if (type(config.dns?.rules) === 'array') {
		let hp_ech_dns_at = 0;
		for (let hp_i = 0; hp_i < length(config.dns.rules); hp_i++)
			if (config.dns.rules[hp_i].inbound) hp_ech_dns_at = hp_i + 1; else break;
		splice(config.dns.rules, hp_ech_dns_at, 0, { query_type: [ 64, 65 ], action: 'predefined', rcode: 'NOERROR' });
	}
}
/* HP_ECH_GUARD_V1 end */
/* HP_PROXY_V4_ONLY_V1: proxied foreign names resolve to IPv4 only.
   With transparent proxy the core forwards the IP the client connected to, not the
   sniffed name; a dual-stack client prefers IPv6, and many proxy nodes (Cloudflare
   Worker VLESS among them) cannot reach IPv6 targets: the connection stays at 0 B.
   Every AAAA query that the DNS rules would answer through a proxied server (detour
   is not direct-out: main-dns, per-rule group DNS, the non-China fallback and the
   proxied final) gets an empty NOERROR answer instead, so the client uses IPv4 and
   the node gets an IPv4 target. China and direct names keep AAAA: their rules route
   to china-dns / default-dns and stay untouched; global IPv6 and the firewall China
   IPv6 bypass are unchanged.
   homeproxy.config.hp_proxy_ipv4_only='0' turns it off (unset or '1' = on). */
if (!isEmpty(main_node) && ipv6_support === '1' && type(config.dns?.rules) === 'array' &&
    uci.get(uciconfig, ucimain, 'hp_proxy_ipv4_only') !== '0') {
	const hp_v4_srv = {};
	for (let hp_s in (config.dns.servers || []))
		if (hp_s?.tag) hp_v4_srv[hp_s.tag] = hp_s;
	let hp_v4_px = null;
	hp_v4_px = (tag, depth) => {
		const hp_s = hp_v4_srv[tag];
		if (!hp_s || depth > 3)
			return false;
		if (hp_s.type === 'group') {
			for (let hp_m in (hp_s.servers || []))
				if (hp_v4_px(hp_m, depth + 1))
					return true;
			return false;
		}
		return !!hp_s.detour && hp_s.detour !== 'direct-out';
	};
	const hp_v4_has28 = (r) => (type(r.query_type) !== 'array') || (index(r.query_type, 28) >= 0) || (index(r.query_type, 'AAAA') >= 0);
	const hp_v4_blank = (r) => {
		const hp_o = {};
		for (let hp_k in r)
			if (!(hp_k in [ 'action', 'server', 'strategy', 'disable_cache', 'disable_optimistic_cache',
			                'rewrite_ttl', 'timeout', 'client_subnet', 'remove_client_subnet',
			                'speculative', 'race', 'query_type', 'tag' ]))
				hp_o[hp_k] = r[hp_k];
		hp_o.query_type = [ 28 ];
		hp_o.action = 'predefined';
		hp_o.rcode = 'NOERROR';
		return hp_o;
	};
	const hp_v4_eval = {};
	const hp_v4_out = [];
	for (let hp_r in config.dns.rules) {
		if (hp_r?.action === 'evaluate' && hp_r.tag)
			hp_v4_eval[hp_r.tag] = hp_v4_px(hp_r.server, 0);
		const hp_route = (!hp_r?.action || hp_r.action === 'route') && hp_r?.server && hp_v4_px(hp_r.server, 0);
		const hp_resp = hp_r?.action === 'respond' && type(hp_r.match_response) === 'string' && hp_v4_eval[hp_r.match_response];
		if ((hp_route || hp_resp) && !hp_r.invert && hp_v4_has28(hp_r))
			push(hp_v4_out, hp_v4_blank(hp_r));
		push(hp_v4_out, hp_r);
	}
	if (hp_v4_px(config.dns.final, 0))
		push(hp_v4_out, { query_type: [ 28 ], action: 'predefined', rcode: 'NOERROR' });
	config.dns.rules = hp_v4_out;
}
/* HP_PROXY_V4_ONLY_V1 end */
/* HP_DNS_STRIP_NODROP_V1: rules that only strip record types (query_type within
   AAAA / SVCB / HTTPS, e.g. the IPv4-only lists) answer empty NOERROR instead of
   reject. A DNS reject silently drops queries after 50 hits in 30 s, and these
   rules are hit on every page load, so clients would wait for DNS timeouts.
   Ad-block rejects (no query_type) are left alone. */
if (type(config.dns?.rules) === 'array')
	for (let hp_r in config.dns.rules) {
		if (hp_r?.action !== 'reject' || hp_r.invert || type(hp_r.query_type) !== 'array' || !length(hp_r.query_type))
			continue;
		let hp_strip = true;
		for (let hp_q in hp_r.query_type)
			if (!(hp_q in [ 28, 64, 65, 'AAAA', 'SVCB', 'HTTPS' ]))
				hp_strip = false;
		if (hp_strip) {
			delete hp_r.method;
			delete hp_r.no_drop;
			hp_r.action = 'predefined';
			hp_r.rcode = 'NOERROR';
		}
	}
/* HP_DNS_STRIP_NODROP_V1 end */
/* HP_CHAIN_DETOUR_V1 re-created config.endpoints after upstream normalized an
 * empty list to null; restore that normalization so a no-endpoint config stays
 * byte-identical to pristine upstream. */
if (config.endpoints && isEmpty(config.endpoints))
	config.endpoints = null;
system('mkdir -p ' + RUN_DIR);
writefile(RUN_DIR + '/hiddify-core-c.json', sprintf('%.J\n', removeBlankAttrs(config)));
