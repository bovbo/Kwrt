#!/bin/sh
# fix-ovpn-relay.sh — 路由器热修：OpenVPN(VPNGate) 端点经 VLESS 前置全部连不上
# 原因：hiddify-core 的 openvpn-client 依赖 SetReadDeadline，VLESS/WS 连接不支持 → “use of closed network connection”
# 处理：生成器里给 OpenVPN 端点加本机 socks 中转（127.0.0.1:5350+），并排除只放行 443 的前置（默认 CFAPEX1.6），
#      AUTH_FAILED 自动重试（auth_retry=nointeract）。
# 用法：sh /tmp/fix-ovpn-relay.sh        回滚：sh /tmp/fix-ovpn-relay.sh undo
set -e
G=/etc/homeproxy/scripts/generate_client.uc
BAK=/etc/homeproxy/scripts/generate_client.uc.bak-ovr
CFG=/var/run/homeproxy/hiddify-core-c.json
[ -f "$G" ] || { echo "找不到 $G"; exit 1; }
if [ "$1" = undo ]; then
  [ -f "$BAK" ] || { echo "没有备份 $BAK"; exit 1; }
  cp "$BAK" "$G"; /etc/init.d/homeproxy restart; echo "已回滚并重启"; exit 0
fi
grep -Fq "system('mkdir -p ' + RUN_DIR);" "$G" || { echo "生成器锚点不匹配，未修改"; exit 1; }
[ -f "$BAK" ] || cp "$G" "$BAK"
B=/tmp/hp-ovpn-relay.txt
cat > "$B" <<'__HP_OVPN_RELAY__'
/* HP_OVPN_RELAY_V1: hiddify-core 的 openvpn-client（sing-openvpn）握手和保活都靠 SetReadDeadline；
 * VLESS/WS 这类前置连接调用 SetReadDeadline 直接返回 invalid argument → 刚发完 TLS 就
 * “use of closed network connection”，所有 OpenVPN 端点都连不上。
 * 处理：每个前置目标开一个仅本机的 socks 中转（socks 出站拿到的是普通 TCP 连接，支持读超时），
 * 端点 detour 改走这个中转，中转入站再按规则交给原来的前置（组）。
 * 前置是测速组时，中转改用去掉“只放行 443”前置（默认按名字 CFAPEX1.6 排除）的新组。
 * 另外：VPNGate 偶发 AUTH_FAILED 时默认 auth_retry=none 会把端点永久停掉 → 默认改成 nointeract（自动重试）。 */
if (type(config.endpoints) == 'array' && length(config.endpoints)) {
	let hp_ovr_used = {}, hp_ovr_type = {}, hp_ovr_obj = {}, hp_ovr_map = {}, hp_ovr_rules = [], hp_ovr_n = 0, hp_ovr_port = 5350;
	config.inbounds = config.inbounds || [];
	config.outbounds = config.outbounds || [];
	for (let i in config.inbounds) if (i && i.listen_port) hp_ovr_used[i.listen_port] = true;
	for (let o in config.outbounds) if (o && length(o.tag)) { hp_ovr_type[o.tag] = o.type; hp_ovr_obj[o.tag] = o; }
	for (let e in config.endpoints) if (e && length(e.tag)) hp_ovr_type[e.tag] = e.type;
	for (let e in config.endpoints) {
		if (!e || e.type != 'openvpn-client') continue;
		/* VPNGate（SoftEther）偶尔回 AUTH_FAILED，默认 auth_retry=none 会让端点永久停掉，改成自动重试 */
		if (!length(e.auth_retry)) e.auth_retry = 'nointeract';
		if (!length(e.detour)) continue;
		if (!match(e.network || '', /^tcp/)) continue;
		const tgt = e.detour, tt = hp_ovr_type[tgt];
		if (!tt || tt == 'direct' || tt == 'block' || index(tgt, 'hp-ovr-') == 0) continue;
		if (!hp_ovr_map[tgt]) {
			while (hp_ovr_used[hp_ovr_port]) hp_ovr_port++;
			hp_ovr_used[hp_ovr_port] = true;
			const n = hp_ovr_n++;
			push(config.inbounds, { type: 'socks', tag: 'hp-ovr-in-' + n, listen: '127.0.0.1', listen_port: hp_ovr_port });
			let ob = { type: 'socks', tag: 'hp-ovr-' + n, server: '127.0.0.1', server_port: hp_ovr_port, version: '5' };
			if (length(self_mark)) ob.routing_mark = int(self_mark);
			push(config.outbounds, ob);
			/* 前置是测速组时另建一个去掉“只放行 443”前置的组：这类前置（如 CFAPEX1.6）测 gstatic:443 延迟最低、
			 * 会被选中，但 VPNGate 的 995/1959 等端口全被它掐断。测速记录是按节点全局共享的，没法用别的测速地址
			 * 区分，只能按名字排除：uci homeproxy.config.hp_ovpn_front_exclude（空格/逗号分隔，默认 CFAPEX1.6）。 */
			let rt = tgt;
			const g = hp_ovr_obj[tgt];
			if (g && g.type == 'urltest' && type(g.outbounds) == 'array' && length(g.outbounds) > 1) {
				let ex = uci.get(uciconfig, 'config', 'hp_ovpn_front_exclude');
				if (ex == null) ex = 'CFAPEX1.6';
				const pats = filter(split(type(ex) == 'array' ? join(' ', ex) : ('' + ex), /[ ,;|]+/), (x) => length(x));
				const keep = filter(g.outbounds, (t) => {
					for (let x in pats) if (index(lc(t), lc(x)) >= 0) return false;
					return true;
				});
				if (length(keep) && length(keep) < length(g.outbounds)) {
					rt = 'hp-ovr-g-' + n;
					let ng = { ...g, tag: rt, outbounds: keep };
					push(config.outbounds, ng);
				}
			}
			push(hp_ovr_rules, { inbound: 'hp-ovr-in-' + n, action: 'route', outbound: rt });
			hp_ovr_map[tgt] = 'hp-ovr-' + n;
		}
		e.detour = hp_ovr_map[tgt];
		delete e.routing_mark;
	}
	if (length(hp_ovr_rules)) {
		config.route = config.route || {};
		config.route.rules = [ ...hp_ovr_rules, ...(config.route.rules || []) ];
	}
}
/* HP_OVPN_RELAY end */
__HP_OVPN_RELAY__
T=/tmp/gen-ovr.$$
if grep -Fq 'HP_OVPN_RELAY_V1' "$G"; then
  # 已有旧版：整块替换
  awk -v b="$B" '
    index($0, "HP_OVPN_RELAY_V1") && !d { while ((getline l < b) > 0) print l; skip = 1; d = 1; next }
    skip { if (index($0, "HP_OVPN_RELAY end")) skip = 0; next }
    { print }' "$G" > "$T"
else
  awk -v b="$B" '
    !d && index($0, "system(\047mkdir -p \047 + RUN_DIR);") == 1 { while ((getline l < b) > 0) print l; d = 1 }
    { print }' "$G" > "$T"
fi
[ "$(grep -c 'HP_OVPN_RELAY end' "$T")" = 1 ] || { rm -f "$T"; echo "插入失败，未修改"; exit 1; }
cat "$T" > "$G"; rm -f "$T" "$B"
echo "生成器已打补丁，重启 HomeProxy ..."
/etc/init.d/homeproxy restart
sleep 8
if [ -s "$CFG" ] && grep -q '"hp-ovr-in-0"' "$CFG"; then
  echo "OK：配置里已有 OpenVPN 中转："
  grep -o '"hp-ovr-[^"]*"' "$CFG" | sort -u | tr '\n' ' '; echo
  pidof hiddify-core >/dev/null && echo "hiddify-core 运行中" || echo "注意：hiddify-core 没在运行，看 /var/run/homeproxy/homeproxy.log"
elif [ -s "$CFG" ]; then
  echo "配置已生成，但没有 hp-ovr 中转（当前配置里没有经前置的 TCP OpenVPN 端点？）"
else
  echo "配置生成失败 → 自动回滚"; cp "$BAK" "$G"; /etc/init.d/homeproxy restart
  tail -20 /var/run/homeproxy/homeproxy.log 2>/dev/null
fi
