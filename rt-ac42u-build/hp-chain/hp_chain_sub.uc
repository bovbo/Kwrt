#!/usr/bin/ucode -S
/* HP_CHAIN_SUB_V1: 路由器本地生成「CF 前置 → VPNGate OpenVPN 落地」双跳订阅（替代 fusion worker）
 * 用法: ucode -S hp_chain_sub.uc '<查询串>' <输出文件>
 * 查询串（订阅地址 http://127.0.0.1/hp-chain?... 的 ? 后面）与 UCI homeproxy.hp_chain 同名选项，查询串优先:
 *   list=clean,speed  直接按 boat 网页的排行取前 n 名：clean=纯净度榜 speed=速度榜 ping=延迟榜 score=综合评分榜
 *                     stable=稳定榜（运行时长 45% + 纯净度 35% + 速度 20% 综合打分，运行不足 minup 天的不要，
 *                     同一网段 /24 最多 per24 台——VPNGate 家用电脑节点运行时长多半不到 1 天，纯净 100 的也常常几小时就下线）
 *                     （逗号分隔，默认 clean,speed 两份；两榜重复的节点只建一次，名字里同时标两个名次）
 *                     uptime=在线时长榜（这次连续运行最久的在前）
 *                     list=smart 改用 fusion worker 的分档筛选（拥堵/在线时长/延迟门槛）
 *   maxrisk=30  最高风险值（boat 的 quality.risk，= 100 - 纯净度；30 ≈ 只要纯净 70 以上），对所有榜单生效
 *   面板「节点设置 → 订阅 → 本地双跳订阅：榜单 / 国家 / 每份几名 / 最高风险 / 只要纯净住宅」= list / cc / n / maxrisk / clean 的默认值
 *   （HP_CHAIN_LIST_UI；订阅地址只写 http://127.0.0.1/hp-chain 时全部按面板来；写错的 ?、没值的 list 会被忽略）
 *   cc=JP,KR   国家（空=全部）     n=6       每份榜单取几名(1-30)
 *   clean=1    只要纯净住宅（榜单模式默认 0 不过滤，smart 默认 1）  minspeed=1  最低速度 Mbps（仅 smart）
 *   sort=clean|speed|ping|score（仅 smart）  fn=8      每个前置订阅最多取几个节点
 *   minup=2    稳定榜：最短运行天数（0-60，默认 2）  per24=2  稳定榜：同一 /24 网段最多几台（1-10，默认 2）
 *   minclean=50 稳定榜：最低纯净度（0-100，默认 50；0 = 不限，会选上 219.100.37.x 这类官方节点：极稳但纯净 40、被标记为代理）
 *   stable=off|add|only  稳定榜开关：add=在原有榜单前面加一份稳定榜，only=只用稳定榜（smart 模式不受影响）
 *   前置排除 / 前置更新方式（面板「节点设置 → 订阅」，UCI homeproxy.subscription.hp_chain_front_exclude / hp_chain_front_mode）：
 *     front_exclude=CFAPEX1.3,NZN  名字或地址含这些关键字的前置订阅直接跳过（不下载）
 *     front_mode=auto   手动 / 定时更新重新下载前置，自动补充时按「自动补充：前置用缓存」
 *     front_mode=cache  一直用缓存的前置（优选域名已由 DNS 优选维护，前置不用更新），只拉 boat 列表；没有缓存才下载
 *   OpenVPN 自动补充触发的更新（hp_guard.sh 把订阅哈希写进 /var/run/homeproxy/hp-chain-refill.list）：
 *   前置沿用 /etc/homeproxy/hp-chain/ 里的缓存、不请求前置订阅，只重新拉 VPNGate 列表（面板：路由设置 → 自动补充时前置用缓存）
 *   面板「节点 → 订阅」里的「本地双跳订阅：稳定节点优先」等选项存在 UCI homeproxy.subscription.hp_chain_*，
 *   优先级：订阅地址查询串 > homeproxy.hp_chain.<同名> > 面板选项 > 默认值
 *   front=<URL>（可重复，URL 需编码；也可 名称|URL）
 *   vg=<VPNGate 列表 worker 地址>    fetch=auto|proxy|direct
 */
import * as fs from 'fs';

let uci = null;
try { uci = require('uci').cursor(); } catch (e) { uci = null; }

const OUT = ARGV[1] || '/var/run/homeproxy/hp-chain.json';
const CACHE_DIR = getenv('HPC_CACHE') || '/etc/homeproxy/hp-chain';
const TMP_DIR = getenv('HPC_TMP') || '/var/run/homeproxy/hp-chain.d';
const UA_BROWSER = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36';
const UA_SINGBOX = 'sing-box/1.12.0 (HomeProxy)';
const DEF_VG = 'https://boat.gigi-3e5.workers.dev';
const VG_CSV = 'https://www.vpngate.net/api/iphone/';
const GROUP_CF = 'CF_PRE', GROUP_VG = 'VG_AUTO';
const MAIL_PORTS = { '25': 1, '465': 1, '587': 1, '995': 1 };
const FRONT_TYPES = { vless: 1, vmess: 1, trojan: 1, shadowsocks: 1, hysteria2: 1, hysteria: 1, tuic: 1, anytls: 1 };
const COUNTRY_CN = {
	JP: '日本', US: '美国', KR: '韩国', TW: '台湾', HK: '香港', SG: '新加坡', GB: '英国', DE: '德国', FR: '法国',
	CA: '加拿大', AU: '澳大利亚', NL: '荷兰', RU: '俄罗斯', IN: '印度', BR: '巴西', VN: '越南', TH: '泰国',
	ID: '印度尼西亚', MY: '马来西亚', PH: '菲律宾', TR: '土耳其', IT: '意大利', ES: '西班牙', SE: '瑞典',
	CH: '瑞士', PL: '波兰', UA: '乌克兰', RO: '罗马尼亚', AR: '阿根廷', MX: '墨西哥', CL: '智利', ZA: '南非',
	KH: '柬埔寨', LA: '老挝', MN: '蒙古', KZ: '哈萨克斯坦', IR: '伊朗', IL: '以色列', AE: '阿联酋', EG: '埃及'
};

function log(msg) {
	warn('[hp-chain] ' + msg + '\n');
}

function unesc(s) {
	s = replace(s || '', /\+/g, ' ');
	return replace(s, /%([0-9A-Fa-f]{2})/g, (m, h) => chr(hex(h)));
}

/* ---------- 参数 ---------- */
let Q = {}, QFRONT = [];
for (let kv in split(replace(ARGV[0] || '', /\?/g, '&'), '&')) {
	if (!length(kv)) continue;
	const j = index(kv, '=');
	const k = lc(trim(unesc(j < 0 ? kv : substr(kv, 0, j))));
	if (!length(k)) continue;
	const v = trim(unesc(j < 0 ? '' : substr(kv, j + 1)));
	if (k === 'front' || k === 'f') { if (length(v)) push(QFRONT, v); }
	else Q[k] = v;
}
function opt(k, def) {
	if (length(Q[k])) return Q[k];
	if (uci) {
		const v = uci.get('homeproxy', 'hp_chain', k);
		if (type(v) === 'string' && length(v)) return v;
	}
	return def;
}
/* 面板选项（homeproxy.subscription.hp_chain_<k>）作为默认值 */
function popt(k, def) {
	if (uci) {
		const v = uci.get('homeproxy', 'subscription', 'hp_chain_' + k);
		if (type(v) === 'string' && length(v)) def = v;
	}
	return opt(k, def);
}
function clamp_int(v, lo, hi, def) {
	const n = int(v);
	if (type(n) !== 'int' || (n === 0 && trim('' + v) !== '0')) return def;
	return n < lo ? lo : (n > hi ? hi : n);
}

const CC_LIST = (() => {
	let out = [], seen = {};
	for (let c in split(uc(popt('cc', '')), /[ ,;|\/，、]+/))
		if (match(c, /^[A-Z][A-Z]$/) && !seen[c]) { seen[c] = 1; push(out, c); }
	return slice(out, 0, 12);
})();
const N = clamp_int(popt('n', '6'), 1, 30, 6);
const RANK_KEYS = { clean: '纯净', speed: '速度', ping: '延迟', score: '评分', stable: '稳定', uptime: '在线' };
const RANK_ALIAS = { online: 'uptime', up: 'uptime', '在线': 'uptime', '纯净': 'clean', '速度': 'speed', '延迟': 'ping', '评分': 'score', '稳定': 'stable' };
const MAX_RISK = (() => {
	const v = trim('' + popt('maxrisk', ''));
	return length(v) ? clamp_int(v, 0, 100, -1) : -1;
})();
const MIN_UP_DAYS = clamp_int(popt('minup', '2'), 0, 60, 2);
const PER24 = clamp_int(popt('per24', '2'), 1, 10, 2);
const MIN_CLEAN = clamp_int(popt('minclean', '50'), 0, 100, 50);
const STABLE_MODE = (() => {
	const v = lc(popt('stable', 'off'));
	return (v in [ 'add', '1', 'on', 'yes', 'true' ]) ? 'add' : ((v === 'only') ? 'only' : 'off');
})();
const LISTS = (() => {
	let out = [], seen = {};
	const parse = (str) => {
		for (let k in split(lc(str || ''), /[ ,;|\/+，、]+/)) {
			k = RANK_ALIAS[k] || k;
			if ((RANK_KEYS[k] || k === 'smart') && !seen[k]) { seen[k] = 1; push(out, k); }
		}
	};
	parse(popt('list', 'clean,speed'));
	/* 订阅地址把榜单写成了 sort=score,clean（sort 本来只给 smart 用）：没给出有效 list 时按 sort 当榜单 */
	if (!length(Q.list) && length(Q.sort) && !(out[0] === 'smart')) {
		const keep = out; out = []; seen = {};
		parse(Q.sort);
		if (!length(out)) out = keep;
	}
	if (!length(out)) out = [ 'clean', 'speed' ];
	/* 面板「稳定节点优先」：only = 只用稳定榜；add = 稳定榜放最前，再接原来的榜单（smart 模式不改） */
	if (out[0] !== 'smart') {
		if (STABLE_MODE === 'only') out = [ 'stable' ];
		else if (STABLE_MODE === 'add') out = [ 'stable', ...filter(out, (k) => k !== 'stable') ];
	}
	return out;
})();
const SMART = (LISTS[0] === 'smart');
const CLEAN = !(popt('clean', SMART ? '1' : '0') in [ '0', 'false', 'no', 'off' ]);
const MIN_SPEED = clamp_int(opt('minspeed', '1'), 0, 1000, 1);
const SORT = (opt('sort', 'clean') in [ 'clean', 'speed', 'ping', 'score' ]) ? opt('sort', 'clean') : 'clean';
const FRONT_N = clamp_int(opt('fn', '8'), 1, 16, 8);
/* 前置总数上限：不管填多少个前置订阅，最终只放这么多个前置节点（轮流从各订阅取），内存不会随订阅数增长 */
const FRONT_TOTAL = clamp_int(opt('ft', '16'), 1, 16, 16);
const MAX_SOURCES = 20;
const FETCH = (opt('fetch', 'auto') in [ 'auto', 'proxy', 'direct' ]) ? opt('fetch', 'auto') : 'auto';
const VG_BASE = replace(opt('vg', DEF_VG), /\/+$/, '');
const MIXED = uci ? (uci.get('homeproxy', 'infra', 'mixed_port') || '5330') : '5330';

let FRONT_SRC = length(QFRONT) ? QFRONT : [];
if (!length(FRONT_SRC) && uci) {
	const l = uci.get('homeproxy', 'hp_chain', 'front');
	if (type(l) === 'array') FRONT_SRC = l;
	else if (type(l) === 'string' && length(l)) FRONT_SRC = [ l ];
}

/* ---------- 下载：先走本机代理（HomeProxy 混合端口），再直连 ---------- */
function sq(s) {
	return "'" + replace('' + s, /'/g, "'\\''") + "'";
}
const HAS_CURL = system('command -v curl >/dev/null 2>&1') === 0;
let FETCH_NET_FAIL = false;
function fetch_to(url, ua, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsSL --compressed --connect-timeout 8 --max-time ${maxt} -A ${sq(ua)} -o ${sq(out)}`;
		if (px) push(tries, [ 'proxy', `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --user-agent ${sq(ua)} --timeout=${maxt} --tries=1`;
		if (px) push(tries, [ 'proxy', `http_proxy=${sq('http://127.0.0.1:' + MIXED)} https_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}` ]);
		if (dr) push(tries, [ 'direct', `${base} ${sq(url)}` ]);
	}
	/* HP_CHAIN_FRONT_FMT：记下这次是不是连服务器都没连上（curl 6/7/28/35/52/56），连不上就不必再换格式/UA 重试 */
	FETCH_NET_FAIL = true;
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t[1] + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) { FETCH_NET_FAIL = false; return t[0]; }
		if (!HAS_CURL || !(rc in [ 6, 7, 28, 35, 52, 56 ])) FETCH_NET_FAIL = false;
	}
	fs.unlink(out);
	return null;
}
/* HP_CHAIN_IPQ：POST（ip-api 批量查询用） */
function post_to(url, body_file, out, maxt) {
	let tries = [];
	const px = (FETCH !== 'direct'), dr = (FETCH !== 'proxy');
	if (HAS_CURL) {
		const base = `curl -fsS --connect-timeout 8 --max-time ${maxt} -H 'Content-Type: application/json' --data-binary @${sq(body_file)} -o ${sq(out)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `${base} -x ${sq('socks5h://127.0.0.1:' + MIXED)} ${sq(url)}`);
	} else {
		const base = `/usr/bin/wget -q -O ${sq(out)} --timeout=${maxt} --post-file=${sq(body_file)}`;
		if (dr) push(tries, `${base} ${sq(url)}`);
		if (px) push(tries, `http_proxy=${sq('http://127.0.0.1:' + MIXED)} ${base} ${sq(url)}`);
	}
	for (let t in tries) {
		fs.unlink(out);
		const rc = system(t + ' 2>/dev/null');
		const st = fs.stat(out);
		if (rc === 0 && st && st.size > 0) return true;
	}
	fs.unlink(out);
	return false;
}

function readjson(path) {
	const s = fs.readfile(path);
	if (!s) return null;
	let j = null;
	try { j = json(s); } catch (e) { j = null; }
	return j;
}

function save_cache(name, obj) {
	const path = CACHE_DIR + '/' + name;
	const s = sprintf('%J', obj);
	if (fs.readfile(path) === s) return;
	fs.writefile(path + '.tmp', s);
	fs.rename(path + '.tmp', path);
}

/* ---------- 前置（CFPilot / CFNext 等 sing-box JSON 订阅） ---------- */
const INFO_RE = /📊|已用|剩余|流量|到期|过期|套餐|官网|重置|expire|traffic/i;

/* HP_CHAIN_FRONT_FMT：前置订阅给的是 Clash / Mihomo YAML 时也能用（解析器与订阅导入共用同一份） */
function urlencode(v) {
	v = '' + v;
	let o = '';
	for (let i = 0; i < length(v); i++) {
		const c = ord(v, i);
		if ((c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 95 || c == 126) o += chr(c);
		else o += sprintf('%%%02X', c);
	}
	return o;
}
/* HP CLASH YAML parser (hp-chain copy) */
/* HP_CLASH_YAML_V1：Clash / Mihomo YAML 订阅（如 CFNext 家宽 /woo/sub/clash）→ HomeProxy 节点。
 * 只解析 proxies / proxy-groups 两段（外加带 & 锚点的段落）；
 * vless/vmess/trojan/ss/hysteria2/tuic 转成分享链接走原来的解析器（skip-cert-verify 另外补上），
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
				if (d !== ':' || pos + 1 >= n || match(substr(s, pos + 1, 1), /[ \t,}\]]/)) break;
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
/* 单个 Clash 代理 → { link } 或 { obj }；不支持返回 { skip: 原因 } */
function hp_cy_proxy(p) {
	const t = lc(hp_cy_s(p.type)), name = hp_cy_s(p.name), host = hp_cy_host(p.server), port = int(p.port || 0);
	if (!length(name) || !length(hp_cy_s(p.server)) || port < 1 || port > 65535)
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
		const cert = hp_cy_pem(p.cert), key = hp_cy_pem(p.key), tc = hp_cy_pem(p['tls-crypt']), ta = hp_cy_pem(p['tls-auth']);
		if (length(cert)) tls.client_certificate = cert;
		if (length(key)) tls.client_key = key;
		if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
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
		if (!length(hp_cy_s(p['private-key'])) || !length(hp_cy_s(p['public-key'])) || !length(addr))
			return { skip: 'wireguard missing keys/ip' };
		let peer = { address: hp_cy_s(p.server), port: port, public_key: hp_cy_s(p['public-key']),
			allowed_ips: (type(p['allowed-ips']) === 'array') ? p['allowed-ips'] : [ '0.0.0.0/0', '::/0' ] };
		if (p['pre-shared-key']) peer.pre_shared_key = hp_cy_s(p['pre-shared-key']);
		if (type(p.reserved) === 'array') peer.reserved = p.reserved;
		let ep = { type: 'wireguard', tag: name, address: addr, private_key: hp_cy_s(p['private-key']), peers: [ peer ] };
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
	return { skip: 'unsupported type ' + t };
}
/* 转换整份订阅：返回 { config: {outbounds, endpoints}（给 hp_mq_expand）, nodes: 链接节点, stats } */
function hp_cy_convert(text, opts) {
	opts = opts || {};
	const y = hp_cy_parse(text);
	let nodes = [], outbounds = [], endpoints = [], names = {}, groups = {}, st = { links: 0, objs: 0, skipped: 0, chained: 0 };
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
		if (r.obj.type in [ 'openvpn-client', 'wireguard' ]) push(endpoints, r.obj);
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
		push(outbounds, { type: 'urltest', tag: gname, outbounds: members });
	}
	return { config: { outbounds: outbounds, endpoints: endpoints }, nodes: nodes, stats: st, providers: y.providers,
		proxies: length(y.proxies), groups: length(y.groups) };
}
/* HP CLASH YAML parser end (hp-chain copy) */

/* 前置订阅依次尝试的「地址 + UA」：sing-box JSON → Clash YAML → v2rayN 分享链接 → 浏览器；
 * 面板「本地双跳订阅：前置格式回退」关掉时只试前三种（旧行为） */
const UA_CLASH = 'clash.meta/1.19.0 mihomo/1.19.0';
const UA_V2RAYN = 'v2rayN/6.45';
const UA_ROCKET = 'Shadowrocket/2070 CFNetwork/1410.0.3 Darwin/22.6.0';
const FRONT_FALLBACK = !(lc('' + popt('front_fallback', '1')) in [ '0', 'off', 'no', 'false' ]);
const FRONT_UA = trim('' + popt('front_ua', ''));
function front_url_variant(u) {
	/* CFPilot 订阅给的是 ?target=clash，改成 sing-box JSON；CFNext /sub/clash → /sub/singbox */
	let v = replace(u, /([?&])target=[^&]*/, '$1target=singbox');
	if (v === u) v = replace(u, /\/sub\/clash(\?|$)/, '/sub/singbox$1');
	return v;
}

function front_tries(src, meta) {
	let out = [], seen = {};
	const add = (u, ua, why) => { if (length(u) && length(ua) && !seen[u + '|' + ua]) { seen[u + '|' + ua] = 1; push(out, [ u, ua, why ]); } };
	if (FRONT_FALLBACK && type(meta) === 'object' && length(meta.url) && length(meta.ua)) add(meta.url, meta.ua, '上次成功的方式');
	if (length(FRONT_UA)) add(src, FRONT_UA, '自定义 UA');
	add(front_url_variant(src), UA_SINGBOX, 'sing-box');
	add(src, UA_SINGBOX, 'sing-box');
	add(src, UA_V2RAYN, 'v2rayN');
	if (FRONT_FALLBACK) {
		add(src, UA_CLASH, 'Clash');
		const cv = replace(src, /([?&])target=[^&]*/, '$1target=clash');
		if (cv !== src) add(cv, UA_CLASH, 'Clash');
		const bv = replace(src, /([?&])target=[^&]*/, '$1target=v2ray');
		if (bv !== src) add(bv, UA_V2RAYN, 'v2rayN');
		add(src, UA_ROCKET, 'Shadowrocket');
		add(src, UA_BROWSER, '浏览器');
	}
	return out;
}

/* ---- 分享链接（edgetunnel / CFnew 等默认给 base64 链接列表）→ sing-box 出站 ---- */
function qs_parse(q) {
	let o = {};
	for (let kv in split(q || '', '&')) {
		if (!length(kv)) continue;
		const j = index(kv, '=');
		o[lc(unesc(j < 0 ? kv : substr(kv, 0, j)))] = unesc(j < 0 ? '' : substr(kv, j + 1));
	}
	return o;
}
function b64any(s) {
	s = replace(replace(trim(s || ''), /-/g, '+'), /_/g, '/');
	s = replace(s, /[^A-Za-z0-9+\/=]/g, '');
	while (length(s) % 4) s += '=';
	let r = null;
	try { r = b64dec(s); } catch (e) { r = null; }
	return r;
}
function ws_path(o, path) {
	path = path || '/';
	/* edgetunnel 风格 /?ed=2560 → sing-box 早期数据 */
	const m = match(path, /^(.*)[?&]ed=([0-9]+)(.*)$/);
	if (m) {
		o.transport.max_early_data = int(m[2]);
		o.transport.early_data_header_name = 'Sec-WebSocket-Protocol';
		path = m[1] + m[3];
		path = replace(path, /\?$/, '');
		if (!length(path)) path = '/';
	}
	o.transport.path = path;
}
function apply_stream(o, p, host_default) {
	const net = lc(p.type || p.net || 'tcp');
	const sec = lc(p.security || p.tls || '');
	const host = p.host || '';
	if (net === 'ws') {
		o.transport = { type: 'ws' };
		ws_path(o, p.path);
		if (length(host)) o.transport.headers = { Host: host };
	} else if (net === 'grpc') {
		o.transport = { type: 'grpc', service_name: p.servicename || p.path || '' };
	} else if (net === 'httpupgrade') {
		o.transport = { type: 'httpupgrade', path: p.path || '/' };
		if (length(host)) o.transport.host = host;
	} else if (net !== 'tcp' && net !== '' && net !== 'none')
		return false; /* xhttp / kcp 等 sing-box 不支持的传输，跳过 */
	if (sec === 'tls' || sec === 'reality') {
		o.tls = { enabled: true, server_name: p.sni || p.peer || host || host_default };
		if (p.allowinsecure in [ '1', 'true' ] || p.insecure in [ '1', 'true' ]) o.tls.insecure = true;
		if (length(p.alpn)) o.tls.alpn = split(p.alpn, ',');
		o.tls.utls = { enabled: true, fingerprint: length(p.fp) ? p.fp : 'chrome' };
		if (sec === 'reality') {
			if (!length(p.pbk)) return false;
			o.tls.reality = { enabled: true, public_key: p.pbk, short_id: p.sid || '' };
		}
	}
	return true;
}
function host_port(hp) {
	let m = match(hp, /^\[([^\]]+)\]:([0-9]+)$/) || match(hp, /^([^:\/]+):([0-9]+)$/);
	return m ? [ m[1], int(m[2]) ] : null;
}
function link_to_outbound(l) {
	l = trim(l);
	let m = match(l, /^(vless|trojan):\/\/([^@]+)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { type: kind, tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1] };
		if (kind === 'vless') {
			o.uuid = unesc(m[2]);
			if (length(p.flow)) o.flow = p.flow;
		} else {
			o.password = unesc(m[2]);
			if (!length(p.security)) p.security = 'tls';
		}
		return apply_stream(o, p, hp[0]) ? o : null;
	}
	m = match(l, /^ss:\/\/([^#]+)(#(.*))?$/i);
	if (m) {
		let body = m[1], q = '';
		const qi = index(body, '?');
		if (qi >= 0) { q = substr(body, qi + 1); body = substr(body, 0, qi); }
		body = replace(body, /\/+$/, '');
		let ui = null, hp = null;
		const at = rindex(body, '@');
		if (at >= 0) {
			ui = unesc(substr(body, 0, at));
			if (index(ui, ':') < 0) ui = b64any(ui) || '';
			hp = host_port(substr(body, at + 1));
		} else {
			const d = b64any(body) || '';
			const a2 = rindex(d, '@');
			if (a2 >= 0) { ui = substr(d, 0, a2); hp = host_port(substr(d, a2 + 1)); }
		}
		const c = index(ui || '', ':');
		if (!hp || c <= 0) return null;
		if (length(qs_parse(q).plugin)) return null; /* 插件（obfs/v2ray-plugin）前置不支持 */
		return { type: 'shadowsocks', tag: length(m[3]) ? trim(unesc(m[3])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			method: substr(ui, 0, c), password: substr(ui, c + 1) };
	}
	m = match(l, /^(hysteria2|hy2|tuic|anytls):\/\/([^@]*)@([^?#\/]+)\/?(\?[^#]*)?(#(.*))?$/i);
	if (m) {
		const hp = host_port(m[3]);
		if (!hp) return null;
		const p = qs_parse(substr(m[4] || '', 1));
		const kind = lc(m[1]);
		let o = { tag: length(m[6]) ? trim(unesc(m[6])) : (hp[0] + ':' + hp[1]), server: hp[0], server_port: hp[1],
			tls: { enabled: true, server_name: p.sni || p.peer || hp[0], alpn: length(p.alpn) ? split(p.alpn, ',') : [ 'h3' ] } };
		if (p.insecure in [ '1', 'true' ] || p.allowinsecure in [ '1', 'true' ]) o.tls.insecure = true;
		const ui = unesc(m[2]);
		if (kind === 'anytls') {
			o.type = 'anytls'; o.password = ui;
			if (!length(p.alpn)) delete o.tls.alpn;
		} else if (kind === 'tuic') {
			const c = index(ui, ':');
			if (c <= 0) return null;
			o.type = 'tuic'; o.uuid = substr(ui, 0, c); o.password = substr(ui, c + 1);
			o.congestion_control = p.congestion_control || 'bbr';
		} else {
			o.type = 'hysteria2'; o.password = ui;
			if (length(p.obfs)) o.obfs = { type: p.obfs, password: p['obfs-password'] || '' };
		}
		return o;
	}
	m = match(l, /^vmess:\/\/(.+)$/i);
	if (m) {
		let j = null;
		try { j = json(b64any(m[1]) || ''); } catch (e) { j = null; }
		if (type(j) !== 'object' || !length(j.add) || !j.port || !length(j.id)) return null;
		let o = { type: 'vmess', tag: j.ps || (j.add + ':' + j.port), server: j.add, server_port: int(j.port), uuid: j.id,
		          security: j.scy || 'auto', alter_id: int(j.aid || 0) };
		const p = { type: j.net, security: (j.tls === 'tls') ? 'tls' : '', host: j.host, path: j.path, sni: j.sni, alpn: j.alpn, fp: j.fp,
		            servicename: j.path, allowinsecure: '' + (j.allowInsecure ?? '') };
		return apply_stream(o, p, j.add) ? o : null;
	}
	return null;
}
function parse_links(body) {
	let text = body;
	if (!match(text, /:\/\//)) text = b64any(text) || '';
	let out = [];
	for (let l in split(text, /\r\n|\r|\n/)) {
		if (!match(l, /^(vless|vmess|trojan|ss|hysteria2|hy2|tuic|anytls):\/\//i)) continue;
		const o = link_to_outbound(l);
		if (o && !match(o.tag || '', INFO_RE)) push(out, o);
	}
	return out;
}

let PARSE_FMT = '';
function parse_front_yaml(raw) {
	let out = [];
	const y = hp_cy_parse(raw);
	for (let p in y.proxies) {
		if (type(p) !== 'object' || match('' + (p.name || ''), INFO_RE)) continue;
		const r = hp_cy_proxy(p);
		if (!r.link) continue;
		const o = link_to_outbound(r.link);
		if (!o) continue;
		if (r.insecure && type(o.tls) === 'object') o.tls.insecure = true;
		push(out, o);
	}
	return out;
}
function parse_front(path) {
	const raw = fs.readfile(path);
	PARSE_FMT = '';
	if (!raw) return null;
	let j = null;
	if (match(raw, /^[ \t\r\n]*[{\[]/)) {
		try { j = json(raw); } catch (e) { j = null; }
	}
	if (type(j) !== 'object' || type(j.outbounds) !== 'array') {
		if (j === null && hp_cy_is_yaml(raw)) {
			let l = null;
			try { l = parse_front_yaml(raw); } catch (e) { l = null; }
			if (length(l)) PARSE_FMT = 'Clash YAML';
			return length(l) ? l : null;
		}
		const l = (j === null && !match(raw, /^[ \t\r\n]*(proxies:|port:|mixed-port:|#|<)/i)) ? parse_links(raw) : [];
		if (length(l)) PARSE_FMT = match(raw, /:\/\//) ? '分享链接' : '分享链接(Base64)';
		return length(l) ? l : null;
	}
	PARSE_FMT = 'sing-box JSON';
	let out = [];
	for (let o in j.outbounds) {
		if (type(o) !== 'object' || !FRONT_TYPES[o.type] || !length(o.server) || !o.server_port) continue;
		if (match(o.tag || '', INFO_RE)) continue;
		delete o.detour;
		delete o.routing_mark;
		push(out, o);
	}
	return out;
}

let front_outbounds = [], front_tags = [], used = { [GROUP_CF]: 1, [GROUP_VG]: 1, 'PROXY': 1, 'direct': 1 };
function uniq_tag(base) {
	let t = base, i = 2;
	while (used[t]) t = base + ' #' + i++;
	used[t] = 1;
	return t;
}

/* HP_CHAIN_REFILL_CACHE：这次是不是 OpenVPN 自动补充触发的（输出文件名 hp-chain-<订阅哈希>.json） */
const REFILL_LIST = getenv('HPC_REFILL_LIST') || '/var/run/homeproxy/hp-chain-refill.list';
const REFILL = (() => {
	const m = match(OUT, /hp-chain-([0-9a-f]{32})\.json$/);
	const st = fs.stat(REFILL_LIST);
	/* 超过 15 分钟的标记作废（那次更新没跑成），免得之后手动更新也误用缓存 */
	if (st && time() - st.mtime > 900) { fs.unlink(REFILL_LIST); return false; }
	const raw = fs.readfile(REFILL_LIST);
	if (!m || !raw) return false;
	let hit = false, rest = [];
	for (let l in split(raw, '\n')) {
		l = trim(l);
		if (!length(l)) continue;
		if (l === m[1]) hit = true; else push(rest, l);
	}
	if (!hit) return false;
	if (length(rest)) fs.writefile(REFILL_LIST, join('\n', rest) + '\n');
	else fs.unlink(REFILL_LIST);
	return true;
})();
if (REFILL) log('OpenVPN 自动补充：前置沿用缓存（不请求前置订阅），只重新拉 VPNGate 列表');
/* HP_CHAIN_FRONT_OPTS */
const FRONT_CACHE_MODE = (lc(popt('front_mode', 'auto')) === 'cache');
if (FRONT_CACHE_MODE && !REFILL) log('前置更新方式：一直用缓存（只拉 boat / VPNGate 列表；没有缓存的前置才下载）');
const FRONT_EXCL = filter(map(split(lc(popt('front_exclude', '')), /[ ,;|，、]+/), (x) => trim(x)), (x) => length(x));
function front_excluded(name, src) {
	const n = lc(name), u = lc(src);
	for (let k in FRONT_EXCL)
		if (index(n, k) >= 0 || index(u, k) >= 0) return k;
	return null;
}
function shash(str) {
	let h = 5381;
	for (let i = 0; i < length(str); i++) h = ((h * 33) ^ ord(str, i)) & 0x7fffffff;
	return sprintf('%08x', h);
}
function front_meta(src) {
	const c = readjson(CACHE_DIR + '/front-' + shash(src) + '.json');
	return (type(c) === 'object' && c.src === src) ? c : null;
}
function front_cache(i, src) {
	for (let f in [ 'front-' + shash(src) + '.json', 'front' + i + '.json' ]) {
		const c = readjson(CACHE_DIR + '/' + f);
		if (type(c) === 'object' && c.src === src && length(c.list)) return c.list;
	}
	return null;
}

let per_front = [];
fs.mkdir(TMP_DIR);
fs.mkdir(CACHE_DIR);
const T0 = time();
for (let i = 0; i < length(FRONT_SRC) && i < MAX_SOURCES; i++) {
	let src = trim(FRONT_SRC[i]), name = '';
	const bar = index(src, '|');
	if (bar > 0 && !match(substr(src, 0, bar), /^https?:/)) { name = trim(substr(src, 0, bar)); src = trim(substr(src, bar + 1)); }
	if (!match(src, /^https?:\/\//)) continue;
	if (!length(name)) {
		const m = match(src, /^https?:\/\/([^\/.:]+)/);
		name = m ? m[1] : ('前置' + (i + 1));
	}
	const ex = front_excluded(name, src);
	if (ex) { log(sprintf('前置 %s 已排除（关键字 %s），不下载', name, ex)); continue; }
	const tmp = TMP_DIR + '/front' + i + '.json';
	let list = null;
	if (REFILL || FRONT_CACHE_MODE) {
		const c = front_cache(i, src);
		if (c) {
			push(per_front, { name: name, list: c });
			continue;
		}
	}
	/* 订阅很多时控制总耗时（HomeProxy 单次更新 420 秒超时），超时的直接用缓存 */
	const meta = front_meta(src);
	const tries = (time() - T0 > 200) ? [] : front_tries(src, meta);
	const TS = time();
	let ok_t = null, got_fmt = [];
	for (let t in tries) {
		/* 单个前置最多花 90 秒；连服务器都连不上就不再换格式重试 */
		if (time() - TS > 90 || time() - T0 > 240) break;
		const how = fetch_to(t[0], t[1], tmp, 25);
		if (how) {
			list = parse_front(tmp);
			if (length(list)) {
				ok_t = t;
				log(sprintf('前置 %s: %d 个节点 (%s，%s，%s)', name, length(list), PARSE_FMT, t[2], how));
				break;
			}
			push(got_fmt, t[2]);
		} else if (FETCH_NET_FAIL) {
			log(sprintf('前置 %s 连不上服务器，不再换格式重试', name));
			break;
		}
		list = null;
	}
	if (!length(list) && length(got_fmt))
		log(sprintf('前置 %s 能下载但认不出节点（试过：%s）', name, join('、', got_fmt)));
	fs.unlink(tmp);
	if (length(list)) {
		list = slice(list, 0, FRONT_N);
		save_cache('front-' + shash(src) + '.json', { src: src, list: list, url: ok_t[0], ua: ok_t[1] });
	} else {
		const c = front_cache(i, src);
		if (c) {
			list = c;
			log(sprintf('前置 %s 下载失败，沿用上次的 %d 个节点', name, length(list)));
		} else
			log(sprintf('前置 %s 下载失败，且没有缓存', name));
	}
	if (length(list)) push(per_front, { name: name, list: list });
}
/* 各前置轮流排、总数不超过 FRONT_TOTAL：生成器只取前 16 个前置节点做测速，保证每个前置订阅都有份 */
for (let k = 0; k < FRONT_N; k++)
	for (let pf in per_front) {
		if (k >= length(pf.list) || length(front_tags) >= FRONT_TOTAL) continue;
		let o = pf.list[k];
		o.tag = uniq_tag(pf.name + ' ' + (o.tag || (o.server + ':' + o.server_port)));
		push(front_outbounds, o);
		push(front_tags, o.tag);
	}
per_front = null;

/* ---------- VPNGate 列表 ---------- */
function parse_ovpn(raw) {
	let r = { proto: null, dev: null, auth_user_pass: false };
	let block = null, bl = [];
	const tags = { ca: 'ca', cert: 'cert', key: 'key', 'tls-crypt': 'tls_crypt', 'tls-auth': 'tls_auth' };
	for (let line in split(raw || '', /\r\n|\r|\n/)) {
		const t = trim(line), tl = lc(t);
		let m = match(tl, /^<(\/?)(ca|cert|key|tls-crypt|tls-auth)>$/);
		if (m) {
			if (m[1] === '') { block = tags[m[2]]; bl = []; }
			else { r[tags[m[2]]] = trim(join('\n', bl)); block = null; }
			continue;
		}
		if (block) { push(bl, replace(line, /\r$/, '')); continue; }
		if (!length(t) || substr(t, 0, 1) === '#' || substr(t, 0, 1) === ';') continue;
		const parts = split(t, /[ \t]+/);
		const dir = lc(parts[0]);
		const args = trim(substr(t, length(parts[0])));
		if (dir === 'remote') {
			if (parts[1] && !r.host) r.host = parts[1];
			if (parts[2] && !r.port) r.port = parts[2];
			if (parts[3] && !r.proto) r.proto = match(lc(parts[3]), /^tcp/) ? 'tcp' : (match(lc(parts[3]), /^udp/) ? 'udp' : null);
		} else if (dir === 'proto') {
			const p = lc(parts[1] || '');
			if (match(p, /^tcp/)) r.proto = 'tcp'; else if (match(p, /^udp/)) r.proto = 'udp';
		} else if (dir === 'port') {
			if (!r.port && parts[1]) r.port = parts[1];
		} else if (dir === 'cipher') r.cipher = args;
		else if (dir === 'data-ciphers') {
			r.data_ciphers = filter(map(split(args, ':'), (x) => trim(x)), (x) => length(x));
			if (!r.cipher && length(r.data_ciphers)) r.cipher = r.data_ciphers[0];
		} else if (dir === 'remote-cert-tls') r.remote_cert_tls = lc(parts[1] || '');
		else if (dir === 'auth') r.auth = args;
		else if (dir === 'comp-lzo') r.comp_lzo = length(args) ? args : 'yes';
		else if (dir === 'dev' || dir === 'dev-type') {
			const d = lc(args);
			if (match(d, /^tun/)) r.dev = 'tun'; else if (match(d, /^tap/)) r.dev = 'tap';
		} else if (dir === 'key-direction') r.key_direction = args;
		else if (dir === 'auth-user-pass') r.auth_user_pass = true;
		else if (dir === 'tun-mtu' || dir === 'link-mtu') { if (!r.mtu && parts[1]) r.mtu = parts[1]; }
		else if (dir === 'ping') r.ping = parts[1];
		else if (dir === 'ping-restart') r.ping_restart = parts[1];
		else if (dir === 'keepalive') { if (parts[1]) r.ping = parts[1]; if (parts[2]) r.ping_restart = parts[2]; }
	}
	return r;
}

function num(v) {
	const n = +v;
	return (type(n) in [ 'int', 'double' ] && n == n) ? n : 0;
}

/* 只保留 TCP、带 CA、非 tap、无需账号密码的配置，解析后立即丢掉 base64 原文 */
function take_server(pool, s, b64) {
	if (!length(b64)) return;
	let raw = null;
	try { raw = b64dec(replace(b64, /[^A-Za-z0-9+\/=]/g, '')); } catch (e) { raw = null; }
	if (!raw) return;
	const p = parse_ovpn(raw);
	if (p.proto !== 'tcp' || p.dev === 'tap' || p.auth_user_pass) return;
	if (!p.ca || index(p.ca, 'BEGIN CERTIFICATE') < 0) return;
	p.host = replace(p.host || s.ip || '', /[^A-Za-z0-9._:\-]/g, '');
	if (!length(p.host)) return;
	const q = (type(s.quality) === 'object') ? s.quality : null;
	push(pool, {
		idx: length(pool),
		ip: '' + (s.ip || ''), cc: uc('' + (s.countryShort || '')), country: '' + (s.countryLong || ''),
		score: num(s.score), ping: num(s.ping), speed: num(s.speed), sessions: (s.numSessions == null || s.numSessions === '') ? 999 : num(s.numSessions),
		uptime: num(s.uptime),
		q: q ? { proxy: !!q.proxy, hosting: !!q.hosting, clean: (q.clean == null || q.clean === '') ? null : num(q.clean), risk: (q.risk == null || q.risk === '') ? null : num(q.risk) } : null,
		p: p
	});
}

function load_vg_json(path, pool) {
	const j = readjson(path);
	const list = (type(j) === 'array') ? j : ((type(j) === 'object' && type(j.servers) === 'array' && !j.error) ? j.servers : null);
	if (!list) return false;
	for (let s in list)
		if (type(s) === 'object') take_server(pool, s, s.configDataBase64);
	return true;
}

/* vpngate.net 官方 CSV：#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,…,OpenVPN_ConfigData_Base64 */
function load_vg_csv(path, pool) {
	const fd = fs.open(path, 'r');
	if (!fd) return false;
	let got = false, line;
	while ((line = fd.read('line')) != null && length(line)) {
		line = trim(line);
		if (!length(line) || substr(line, 0, 1) === '*' || substr(line, 0, 1) === '#') continue;
		const f = split(line, ',');
		if (length(f) < 15) continue;
		take_server(pool, {
			ip: f[1], score: f[2], ping: f[3], speed: f[4], countryLong: f[5], countryShort: f[6],
			numSessions: f[7], uptime: f[8]
		}, f[length(f) - 1]);
		got = true;
	}
	fd.close();
	return got;
}

/* HP_CHAIN_IPQ：本机用 ip-api 给 VPNGate 服务器画像（boat 列表不通、改用 vpngate.net 官方列表时没有纯净度数据）。
 * ip-api 把所有 VPNGate 出口都标成 proxy，区分度主要靠：机房（hosting）、运营商名字是不是云/机房/VPN 公司、是否移动网络。
 * 打分（与 boat 的纯净度大致对齐）：100 起；ip-api 标代理 −15；机房 −50（名字也像机房再 −20）；
 * 名字像机房 −35；VPN 运营方（SoftEther 等）−45；移动网络 −5。结果缓存在 hp-chain/ipq.json（默认 3 天）。
 * 面板「本地双跳订阅：本机纯净度检测」：auto = 只给没有纯净度的服务器补；always = 全部用本机结果；off = 关。 */
const IPQ_MODE = (() => { const v = lc('' + popt('ipq', 'auto')); return (v in [ 'off', '0', 'no' ]) ? 'off' : ((v === 'always') ? 'always' : 'auto'); })();
const IPQ_DAYS = clamp_int(popt('ipq_days', '3'), 1, 30, 3);
const IPQ_MAX = 300;
const IPQ_DC_RE = /cloud|hosting|host|server|data ?cent|datacenter|vps|colo|idc|xserver|sakura|conoha|gmo|amazon|aws|google|microsoft|azure|oracle|ovh|hetzner|digitalocean|linode|akamai|vultr|choopa|contabo|leaseweb|m247|alibaba|aliyun|tencent|huawei cloud|kamatera|hostinger|ionos|scaleway|cdn77|datacamp|zenlayer/i;
const IPQ_VPN_RE = /softether|nobori|vpngate|vpn|proxy|tor exit/i;
function ipq_score(r) {
	const t = ((r.isp || '') + ' ' + (r.org || '') + ' ' + (r.as || ''));
	let c = 100;
	const vpn = !!match(t, IPQ_VPN_RE), dc = !!match(t, IPQ_DC_RE);
	if (r.proxy) c -= 15;
	if (r.hosting) c -= dc ? 70 : 50;
	else if (dc) c -= 35;
	if (vpn) c -= 45;
	if (r.mobile) c -= 5;
	c = (c < 0) ? 0 : ((c > 100) ? 100 : c);
	return { proxy: vpn, hosting: !!r.hosting || dc, clean: c, risk: 100 - c, isp: substr('' + (r.isp || r.org || ''), 0, 40), src: 'ip-api' };
}
function ipq_profile(pool) {
	if (IPQ_MODE === 'off' || !length(pool)) return;
	/* 不拖慢订阅更新：整次更新已经花了 4 分钟以上就不查了，查询本身最多约 1 分钟 */
	if (time() - T0 > 240) { log('本机纯净度检测：这次更新已经用时太长，跳过'); return; }
	const IT0 = time();
	const need = filter(pool, (x) => length(x.ip) && match(x.ip, /^[0-9.]+$/) && (IPQ_MODE === 'always' || !x.q || x.q.clean === null));
	if (!length(need)) return;
	const cpath = CACHE_DIR + '/ipq.json';
	let cache = readjson(cpath);
	if (type(cache) !== 'object') cache = {};
	const now = time(), ttl = IPQ_DAYS * 86400;
	let ask = [], seen = {};
	/* 先查所选国家、运行久、速度快的（查询次数有限：每次最多 3 批 × 100 个） */
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pri = sort([ ...need ], (a, b) => ((length(CC_LIST) ? (ccs[b.cc] ? 1 : 0) - (ccs[a.cc] ? 1 : 0) : 0)) || (b.uptime - a.uptime) || (b.speed - a.speed));
	for (let x in pri) {
		const c = cache[x.ip];
		if ((type(c) === 'array' && now - c[0] < ttl) || seen[x.ip]) continue;
		seen[x.ip] = 1;
		if (length(ask) < IPQ_MAX) push(ask, x.ip);
	}
	let asked = 0, got = 0;
	const FIELDS = 'status,query,countryCode,isp,org,as,mobile,proxy,hosting';
	const put = (r) => {
		if (type(r) !== 'object' || r.status !== 'success' || !length(r.query)) return;
		cache[r.query] = [ now, !!r.proxy, !!r.hosting, !!r.mobile, substr('' + (r.isp || ''), 0, 40), substr('' + (r.org || ''), 0, 40), substr('' + (r.as || ''), 0, 60) ];
		got++;
	};
	const body = TMP_DIR + '/ipq.req', out = TMP_DIR + '/ipq.res';
	let batch_ok = true;
	for (let i = 0; i < length(ask); i += 100) {
		if (time() - IT0 > 45) break;
		const part = slice(ask, i, i + 100);
		fs.writefile(body, sprintf('%J', part));
		asked += length(part);
		if (post_to('http://ip-api.com/batch?fields=' + FIELDS, body, out, 20)) {
			const res = readjson(out);
			if (type(res) === 'array') for (let r in res) put(r);
			else batch_ok = false;
		} else batch_ok = false;
		if (!batch_ok) break;
	}
	/* 批量接口不通时退回单个查询（最多 30 个，ip-api 免费版每分钟 45 次） */
	if (!batch_ok) {
		let n = 0, miss = 0;
		for (let ip in ask) {
			if (n >= 30 || miss >= 3 || time() - IT0 > 60) break;
			if (type(cache[ip]) === 'array' && now - cache[ip][0] < ttl) continue;
			n++;
			const g0 = got;
			if (fetch_to('http://ip-api.com/json/' + ip + '?fields=' + FIELDS, UA_BROWSER, out, 10)) put(readjson(out));
			miss = (got > g0) ? 0 : miss + 1;
		}
	}
	fs.unlink(body);
	fs.unlink(out);
	let used = 0, hit = 0;
	for (let x in need) {
		const c = cache[x.ip];
		if (type(c) !== 'array') continue;
		x.q = ipq_score({ proxy: c[1], hosting: c[2], mobile: c[3], isp: c[4], org: c[5], as: c[6] });
		used++;
	}
	hit = used - got;
	if (got) {
		/* 只留 30 天内、最多 3000 条，免得缓存越写越大 */
		let ks = filter(keys(cache), (k) => type(cache[k]) === 'array' && now - cache[k][0] < 30 * 86400);
		if (length(ks) > 3000) ks = slice(sort(ks, (a, b) => cache[b][0] - cache[a][0]), 0, 3000);
		let nc = {};
		for (let k in ks) nc[k] = cache[k];
		save_cache('ipq.json', nc);
	}
	log(sprintf('本机纯净度检测（ip-api，%s）：%d 个服务器有了纯净度（新查 %d、缓存 %d）%s', (IPQ_MODE === 'always') ? '全部重测' : '只补缺的',
		used, got, (hit > 0) ? hit : 0, (asked && !got) ? '；ip-api 没有回应，这次没有纯净度的服务器按其它指标排' : ''));
}

function clean_v(x, fb) {
	return (x.q && x.q.clean !== null) ? x.q.clean : fb;
}
function is_mail(x) {
	return MAIL_PORTS['' + (x.p.port || '')] ? 1 : 0;
}
function sort_nodes(list, mode, fb) {
	const ping_v = (x) => x.ping > 0 ? x.ping : 99999;
	const keys = {
		speed: [ (a, b) => b.speed - a.speed, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ],
		ping: [ (a, b) => ping_v(a) - ping_v(b), (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => b.score - a.score ],
		score: [ (a, b) => b.score - a.score, (a, b) => is_mail(a) - is_mail(b), (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => a.sessions - b.sessions, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.speed - a.speed ],
		clean: [ (a, b) => clean_v(b, fb) - clean_v(a, fb), (a, b) => is_mail(a) - is_mail(b), (a, b) => a.sessions - b.sessions, (a, b) => b.speed - a.speed, (a, b) => ping_v(a) - ping_v(b), (a, b) => b.score - a.score ]
	}[mode] || [];
	return sort([ ...list ], (a, b) => {
		for (let f in keys) {
			const d = f(a, b);
			if (d) return d < 0 ? -1 : 1;
		}
		return 0;
	});
}

function select_nodes(pool) {
	let out = [], seen_ip = {}, seen_ep = {};
	const strict = (s) => {
		if (!CLEAN) return true;
		return !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50);
	};
	const append = (target, list, limit) => {
		for (let s in list) {
			if (length(target) >= limit) break;
			const ep = s.p.host + ':' + (s.p.port || '1194');
			if ((length(s.ip) && seen_ip[s.ip]) || seen_ep[ep]) continue;
			if (length(s.ip)) seen_ip[s.ip] = 1;
			seen_ep[ep] = 1;
			push(target, s);
		}
	};
	const fill = (target, limit, in_cc, has_cc) => {
		append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 50 && s.uptime >= 1800000 &&
			s.speed >= (MIN_SPEED > 10 ? MIN_SPEED : 10) * 1000000 && s.ping > 0 && s.ping <= 150), SORT, -1), limit);
		if (length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && strict(s) && s.sessions <= 80 &&
				(MIN_SPEED <= 0 || s.speed >= MIN_SPEED * 1000000)), SORT, -1), limit);
		if (has_cc && length(target) < limit)
			append(target, sort_nodes(filter(pool, (s) => in_cc(s) && !(s.q && s.q.clean !== null && s.q.clean < 30)), SORT, 40), limit);
	};
	if (length(CC_LIST) > 1) {
		const per = int((N + length(CC_LIST) - 1) / length(CC_LIST)) || 1;
		let lists = [];
		for (let c in CC_LIST) {
			let l = [];
			fill(l, per, (s) => s.cc === c, true);
			push(lists, l);
		}
		/* 按国家轮流取：JP, KR, JP, KR … */
		for (let k = 0; k < per && length(out) < N; k++)
			for (let l in lists)
				if (k < length(l) && length(out) < N) push(out, l[k]);
	} else {
		const ccs = {};
		for (let c in CC_LIST) ccs[c] = 1;
		fill(out, N, (s) => !length(CC_LIST) || ccs[s.cc], length(CC_LIST) > 0);
	}
	/* 所选国家凑不够时，用全球纯净节点、再用任意 TCP 节点补位（与 fusion worker 相同） */
	if (length(out) < N)
		append(out, sort_nodes(filter(pool, (s) => !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)), 'clean', -1), N);
	if (length(out) < N)
		append(out, sort_nodes(pool, 'clean', 50), N);
	return out;
}

/* 榜单模式：和 boat 网页一样，按单一指标排序（同分保持列表原顺序），只按国家/纯净开关过滤；
 * OpenVPN UDP 节点没法套 CF 前置（前置只转 TCP），在 take_server 里已经去掉 */
/* 稳定榜：运行时长（封顶 30 天）45% + 纯净度 35% + 速度（封顶 500Mbps）20%，在线人数超过 150 的按比例扣分。
 * VPNGate 的 uptime 是这台服务器这次连续运行了多久（毫秒），是“会不会突然下线”最直接的指标。 */
function stable_score(x) {
	const up = x.uptime / 86400000, sp = x.speed / 1000000, cl = clean_v(x, 50);
	let v = 45 * (up > 30 ? 1 : up / 30) + 35 * (cl / 100) + 20 * (sp > 500 ? 1 : sp / 500);
	if (x.sessions > 150 && x.sessions < 999) v -= (x.sessions - 150) / 20;
	return v;
}
function stable_list(pool) {
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	const pass = (x, up) => (!length(CC_LIST) || ccs[x.cc]) &&
		(!CLEAN || !!(x.q && !x.q.proxy && !x.q.hosting && x.q.clean !== null && x.q.clean >= 50)) &&
		x.uptime >= up * 86400000 && x.speed >= 20000000 && clean_v(x, 50) >= MIN_CLEAN;
	let l = filter(pool, (x) => pass(x, MIN_UP_DAYS));
	/* 满足天数的不够 n 个时放宽到 1 天，再不够就不限天数（仍按综合分排） */
	if (length(l) < N) l = filter(pool, (x) => pass(x, MIN_UP_DAYS > 1 ? 1 : 0));
	if (length(l) < N) l = filter(pool, (x) => pass(x, 0));
	for (let x in l) x.st = stable_score(x);
	l = sort(l, (a, b) => (b.st - a.st) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {}, net = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		const m = match(x.ip || '', /^([0-9]+\.[0-9]+\.[0-9]+)\./);
		const n24 = m ? m[1] : x.ip;
		if (length(n24) && (net[n24] || 0) >= PER24) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		if (length(n24)) net[n24] = (net[n24] || 0) + 1;
		push(out, x);
	}
	return out;
}

function rank_list(pool, key) {
	if (key === 'stable')
		return stable_list(pool);
	const ccs = {};
	for (let c in CC_LIST) ccs[c] = 1;
	let l = filter(pool, (s) => (!length(CC_LIST) || ccs[s.cc]) &&
		(!CLEAN || !!(s.q && !s.q.proxy && !s.q.hosting && s.q.clean !== null && s.q.clean >= 50)));
	const v = (x) => (key === 'clean') ? clean_v(x, 0) : ((key === 'ping') ? (x.ping > 0 ? -x.ping : -99999) : (+x[key] || 0));
	l = sort(l, (a, b) => (v(b) - v(a)) || (a.idx - b.idx));
	let out = [], seen_ip = {}, seen_ep = {};
	for (let x in l) {
		if (length(out) >= N) break;
		const ep = x.p.host + ':' + (x.p.port || '1194');
		if ((length(x.ip) && seen_ip[x.ip]) || seen_ep[ep]) continue;
		if (length(x.ip)) seen_ip[x.ip] = 1;
		seen_ep[ep] = 1;
		push(out, x);
	}
	return out;
}

function pem_lines(v) {
	if (!v) return [];
	return filter(map(split(v, /\r\n|\r|\n/), (l) => replace(trim(l), /[[:cntrl:]]/g, '')), (l) => length(l));
}
function flag(cc) {
	if (!match(cc || '', /^[A-Z][A-Z]$/)) return '🌐';
	return chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 0) - 65) + chr(0xF0, 0x9F, 0x87, 0xA6 + ord(cc, 1) - 65);
}

function build_endpoint(s, ranks) {
	const p = s.p;
	const port = int(match('' + (p.port || ''), /[0-9]+/)?.[0] || 0);
	if (port < 1 || port > 65535) return null;
	const ca = pem_lines(p.ca);
	if (!length(ca)) return null;
	const fallback = substr(trim(p.cipher || ''), 0, 40) || 'AES-128-CBC';
	let ciphers = [], seen = {};
	for (let c in [ ...(p.data_ciphers || []), fallback, 'AES-256-GCM', 'AES-128-GCM', 'CHACHA20-POLY1305', 'AES-128-CBC' ]) {
		c = substr(trim(c), 0, 40);
		if (length(c) && !seen[c]) { seen[c] = 1; push(ciphers, c); }
	}
	let tls = { certificate: ca, certificate_profile: 'legacy', remote_certificate_tls: (p.remote_cert_tls === 'server') ? 'server' : 'none' };
	const cert = pem_lines(p.cert), key = pem_lines(p.key), tc = pem_lines(p.tls_crypt), ta = pem_lines(p.tls_auth);
	if (length(cert)) tls.client_certificate = cert;
	if (length(key)) tls.client_key = key;
	if (length(tc)) tls.control_wrap = { type: 'tls_crypt', key: tc };
	else if (length(ta)) {
		tls.control_wrap = { type: 'tls_auth', key: ta };
		const kd = lc(trim(p.key_direction || ''));
		if (kd === '0' || kd === 'server') tls.control_wrap.direction = 'server';
		else if (kd === '1' || kd === 'client') tls.control_wrap.direction = 'client';
	}
	const cs = clean_v(s, null);
	const place = COUNTRY_CN[s.cc] || s.country || s.cc || '未知';
	const kind = (cs !== null && cs >= 50 && s.q && !s.q.proxy && !s.q.hosting) ? '纯净住宅' : 'VPNGate';
	const ctag = (cs === null) ? '纯净未知' : sprintf('纯净%d', int(cs));
	const name = uniq_tag(length(ranks) ?
		sprintf('%s %s %s-%s [%s]', join(' ', ranks), flag(s.cc), place, kind, ctag) :
		sprintf('%s %s-%s [%s]', flag(s.cc), place, kind, ctag));
	let ep = {
		type: 'openvpn-client', tag: name, mode: 'tls', network: 'tcp',
		server: p.host, server_port: port, detour: GROUP_CF,
		on_demand: true, block_ipv6: true, auth_retry: 'nointeract',
		data_ciphers: ciphers, data_ciphers_fallback: fallback,
		auth: substr(trim(p.auth || ''), 0, 24) || 'SHA1',
		tls: tls
	};
	if (p.comp_lzo) {
		const c = lc(substr(trim(p.comp_lzo), 0, 16));
		ep.compression_lzo = (c in [ 'none', 'no', 'yes', 'adaptive', 'asym', 'disabled', 'off' ]) ? c : 'yes';
	}
	const mtu = int(p.mtu || 0), ping = int(p.ping || 0), pr = int(p.ping_restart || 0);
	if (mtu >= 576 && mtu <= 9000) ep.mtu = mtu;
	if (ping > 0 && ping <= 3600) ep.ping_interval = ping + 's';
	if (pr > 0 && pr <= 86400) ep.ping_restart = pr + 's';
	return ep;
}

let endpoints = [];
{
	let pool = [], src = null;
	const tmp = TMP_DIR + '/vg.dat';
	if (length(VG_BASE) && fetch_to(VG_BASE + '/api/servers', UA_BROWSER, tmp, 45) && load_vg_json(tmp, pool) && length(pool))
		src = 'worker';
	if (!src) {
		pool = [];
		if (fetch_to(VG_CSV, UA_BROWSER, tmp, 60) && load_vg_csv(tmp, pool) && length(pool))
			src = 'vpngate.net';
	}
	fs.unlink(tmp);
	if (src) {
		log(sprintf('VPNGate 列表来自 %s：可用 TCP 配置 %d 个', src, length(pool)));
		try { ipq_profile(pool); } catch (e) { log('本机纯净度检测出错，跳过：' + e); }
		/* HP_CHAIN_MAXRISK：最高风险值（没有纯净度数据的 vpngate.net 列表不过滤） */
		if (MAX_RISK >= 0) {
			const risk = (x) => !x.q ? null : ((x.q.risk !== null) ? x.q.risk : ((x.q.clean !== null) ? 100 - x.q.clean : null));
			const kept = filter(pool, (x) => risk(x) === null || risk(x) <= MAX_RISK);
			if (length(kept)) {
				log(sprintf('最高风险 %d：留下 %d 个（去掉 %d 个）', MAX_RISK, length(kept), length(pool) - length(kept)));
				pool = kept;
				for (let i = 0; i < length(pool); i++) pool[i].idx = i;
			} else
				log(sprintf('最高风险 %d：一个都不剩，忽略这个条件', MAX_RISK));
		}
		if (SMART) {
			for (let s in select_nodes(pool)) {
				const ep = build_endpoint(s, null);
				if (ep) push(endpoints, ep);
			}
		} else {
			/* 两份（或多份）榜单合并：同一台服务器只建一个端点，名字里列出它在各榜的名次 */
			const icon = { clean: '🧼', speed: '⚡', ping: '📶', score: '🏆', stable: '🛡', uptime: '⏱' };
			let order = [], ranks = {};
			for (let k in LISTS) {
				let r = 1;
				for (let x in rank_list(pool, k)) {
					if (!ranks[x.idx]) { ranks[x.idx] = []; push(order, x); }
					push(ranks[x.idx], sprintf('%s%s#%d', icon[k], RANK_KEYS[k], r++));
				}
			}
			for (let x in order) {
				const ep = build_endpoint(x, ranks[x.idx]);
				if (ep) push(endpoints, ep);
			}
			log(sprintf('榜单 %s：每份前 %d 名，合并去重后 %d 个落地', join('+', LISTS), N, length(endpoints)));
		}
		pool = null;
		if (length(endpoints)) save_cache('vg.json', { key: sprintf('%J', [ LISTS, CC_LIST, N, CLEAN, MIN_SPEED, SORT, MIN_UP_DAYS, PER24, MIN_CLEAN ]), list: endpoints });
	}
	if (!length(endpoints)) {
		const c = readjson(CACHE_DIR + '/vg.json');
		if (type(c) === 'object' && length(c.list)) {
			endpoints = c.list;
			for (let e in endpoints) used[e.tag] = 1;
			log(sprintf('VPNGate 列表下载失败，沿用上次的 %d 个落地节点', length(endpoints)));
		} else
			log('VPNGate 列表下载失败，且没有缓存（boat worker 和 vpngate.net 在国内都要走代理：请确认 HomeProxy 正在运行、主节点可用，再点更新）');
	}
}

if (!length(endpoints) && !length(front_outbounds)) {
	log('前置和落地全部失败，不输出订阅（HomeProxy 会保留现有节点）');
	exit(1);
}

let ep_tags = map(endpoints, (e) => e.tag);
let outbounds = [ ...front_outbounds ];
if (length(front_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_CF, outbounds: front_tags, url: 'https://www.gstatic.com/generate_204', interval: '3m', tolerance: 80 });
else
	for (let e in endpoints) delete e.detour;
if (length(ep_tags))
	push(outbounds, { type: 'urltest', tag: GROUP_VG, outbounds: ep_tags, url: 'https://www.gstatic.com/generate_204', interval: '5m', tolerance: 150 });
push(outbounds, { type: 'selector', tag: 'PROXY', outbounds: filter([ length(ep_tags) ? GROUP_VG : null, length(front_tags) ? GROUP_CF : null ], (x) => x) });
push(outbounds, { type: 'direct', tag: 'direct' });

const s = sprintf('%J', { outbounds: outbounds, endpoints: endpoints });
fs.writefile(OUT + '.tmp', s);
fs.rename(OUT + '.tmp', OUT);
log(sprintf('已生成：前置 %d 个，落地 %d 个 → %s', length(front_tags), length(ep_tags), OUT));
exit(0);
