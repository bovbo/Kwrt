package main

import (
	"encoding/base64"
	"strings"
	"testing"
)

// 合成 Clash/Mihomo YAML：覆盖 WG(带 amnezia)/MASQUE/OpenVPN(dialer 指向组)/
// 普通协议/flow/块标量/引号 PEM，不用真实密钥。
const clashYAMLSample = `
mixed-port: 7890
mode: rule
proxies:
  - name: "WG载体"
    type: wireguard
    private-key: d2dwcml2YXRla2V5AAAAAAAAAAAAAAAAAAAAAAAAAAA=
    ip: 172.16.0.2
    peers:
      - server: engage.cloudflareclient.com
        port: 2408
        public-key: d2dwdWJsaWNrZXkAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        reserved: [1, 2, 3]
        allowed-ips: ['0.0.0.0/0', '::/0']
        persistent-keepalive: 25
    amnezia-wg-option: {jc: 5, jmin: 40, jmax: 70, s1: 0, s2: 0, h1: 1, h2: 2, h3: 3, h4: 4}
    mtu: 1280
    udp: true
  - name: MASQUE载体
    type: masque
    server: 162.159.198.1
    port: 443
    network: h2
    uri: https://cloudflareaccess.com
    sni: consumer-masque.cloudflareclient.com
    private-key: bWFzcXVlLXByaXZhdGUta2V5
    public-key: bWFzcXVlLXB1YmxpYy1rZXk=
    ip: 172.16.0.2/32
    congestion-controller: bbr
    ip-stack:
      mode: auto
    mtu: 1280
  - name: 家宽落地
    type: openvpn
    server: 203.0.113.10
    port: 1646
    proto: tcp
    dev: tun
    cipher: "AES-128-CBC"
    data-ciphers: "AES-128-CBC:AES-256-GCM"
    auth: "SHA1"
    ca: "-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----\n"
    cert: |
      -----BEGIN CERTIFICATE-----
      MIIBcert
      -----END CERTIFICATE-----
    key: |
      -----BEGIN PRIVATE KEY-----
      MIIBkey
      -----END PRIVATE KEY-----
    dialer-proxy: 载体组
  - name: VLESS节点
    type: vless
    server: vless.example.com
    port: 443
    uuid: 11111111-2222-3333-4444-555555555555
    network: ws
    tls: true
    servername: vless.example.com
    client-fingerprint: chrome
    ws-opts:
      path: /ws
      headers:
        Host: vless.example.com
  - name: SS节点
    type: ss
    server: ss.example.com
    port: 8388
    cipher: aes-256-gcm
    password: pass123
  - name: HY2节点
    type: hysteria2
    server: hy2.example.com
    port: 443
    password: pw123
    sni: hy2.example.com
    skip-cert-verify: true
  - name: 不支持的
    type: snell
    server: snell.example.com
    port: 443
    psk: x
  - name: 悬空落地
    type: openvpn
    server: 203.0.113.11
    port: 1194
    proto: udp
    ca: "-----BEGIN CERTIFICATE-----\nMIIBfake\n-----END CERTIFICATE-----\n"
    dialer-proxy: 不存在的前置
proxy-groups:
  - name: 载体组
    type: select
    proxies:
      - MASQUE载体
      - WG载体
rules:
  - MATCH,DIRECT
`

func TestClashYAMLSubscription(t *testing.T) {
	proxies, raw, endpoints, skipped := parseSubscriptionText(clashYAMLSample)
	if len(raw) != 0 {
		t.Fatalf("raw outbounds = %d, want 0", len(raw))
	}
	if len(proxies) != 3 {
		t.Fatalf("proxies = %d, want 3 (vless/ss/hy2)", len(proxies))
	}
	if len(endpoints) != 4 {
		t.Fatalf("endpoints = %d, want 4 (wg/masque/openvpn x2)", len(endpoints))
	}
	if skipped != 1 {
		t.Fatalf("skipped = %d, want 1 (snell)", skipped)
	}
	// 被 dialer 引用的前置排最先，带 dialer 的落地其次
	if endpoints[0].Label != "MASQUE载体" {
		t.Fatalf("first endpoint = %q, want MASQUE载体 (dialer target first)", endpoints[0].Label)
	}
	byLabel := map[string]importedNode{}
	for _, ep := range endpoints {
		byLabel[ep.Label] = ep
	}
	wg := byLabel["WG载体"].Obj
	if wg["type"] != "wireguard" || wg["private_key"] == "" {
		t.Fatalf("wg endpoint wrong: %v", wg)
	}
	peers, _ := wg["peers"].([]map[string]any)
	if len(peers) != 1 || peers[0]["address"] != "engage.cloudflareclient.com" || peers[0]["port"] != 2408 {
		t.Fatalf("wg peers wrong: %v", wg["peers"])
	}
	if reserved, _ := peers[0]["reserved"].([]int); len(reserved) != 3 || reserved[0] != 1 {
		t.Fatalf("wg reserved wrong: %v", peers[0]["reserved"])
	}
	masque := byLabel["MASQUE载体"].Obj
	if masque["type"] != "warp" || masque["mode"] != "masque" {
		t.Fatalf("masque endpoint wrong: %v", masque)
	}
	mq, _ := masque["masque"].(map[string]any)
	device, _ := mq["device"].(map[string]any)
	if mq["vhttp"] != "h2" || device["endpoint_h2_v4"] != "162.159.198.1:443" || device["ipv4"] != "172.16.0.2" {
		t.Fatalf("masque device wrong: %v", mq)
	}
	ovpn := byLabel["家宽落地"]
	if ovpn.Dialer != "MASQUE载体" {
		t.Fatalf("openvpn dialer = %q, want MASQUE载体 (group resolved)", ovpn.Dialer)
	}
	if ovpn.Obj["type"] != "openvpn-client" || ovpn.Obj["network"] != "tcp" || ovpn.Obj["auth"] != "SHA1" {
		t.Fatalf("openvpn endpoint wrong: %v", ovpn.Obj)
	}
	tls, _ := ovpn.Obj["tls"].(map[string]any)
	if !strings.Contains(tls["certificate"].(string), "BEGIN CERTIFICATE") ||
		!strings.Contains(tls["client_key"].(string), "BEGIN PRIVATE KEY") {
		t.Fatalf("openvpn tls wrong: %v", tls)
	}
	if ciphers, _ := ovpn.Obj["data_ciphers"].([]string); len(ciphers) != 2 {
		t.Fatalf("openvpn ciphers wrong: %v", ovpn.Obj["data_ciphers"])
	}
	// auth 是摘要算法，不能误当用户名
	if _, hasUser := ovpn.Obj["username"]; hasUser {
		t.Fatalf("openvpn auth misused as username: %v", ovpn.Obj)
	}
}

func TestClashYAMLBuildSubscriptionDetour(t *testing.T) {
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, skipped, err := buildSubscription(clashYAMLSample, "test", "import", names, frag)
	if err != nil {
		t.Fatalf("buildSubscription: %v", err)
	}
	// 3 普通 + wg + masque + 家宽落地 = 6；snell 与悬空落地跳过
	if added != 6 || skipped != 2 {
		t.Fatalf("added=%d skipped=%d, want 6/2", added, skipped)
	}
	if len(frag.Endpoints) != 3 || len(frag.Outbounds) != 3 || len(frag.Nodes) != 6 {
		t.Fatalf("endpoints=%d outbounds=%d nodes=%d, want 3/3/6",
			len(frag.Endpoints), len(frag.Outbounds), len(frag.Nodes))
	}
	tags := map[string]bool{}
	var ovpnDetour string
	for _, ep := range frag.Endpoints {
		tags[ep["tag"].(string)] = true
		if ep["type"] == "openvpn-client" {
			ovpnDetour, _ = ep["detour"].(string)
		}
	}
	if ovpnDetour == "" || !tags[ovpnDetour] {
		t.Fatalf("openvpn detour %q not in endpoints %v", ovpnDetour, tags)
	}
	// 隧道截断时链不能断成悬空：只留 2 条隧道应是前置+落地；
	// 3 个普通节点（vless/ss/hy2）不是隧道，全部保留
	capFragmentTunnels(frag, 2)
	if len(frag.Endpoints) != 2 {
		t.Fatalf("capped endpoints = %d, want 2", len(frag.Endpoints))
	}
	if len(frag.Outbounds) != 3 || len(frag.Nodes) != 5 {
		t.Fatalf("普通节点被截: outbounds=%d nodes=%d, want 3/5", len(frag.Outbounds), len(frag.Nodes))
	}
	if countTunnels(frag) != 2 {
		t.Fatalf("countTunnels=%d, want 2", countTunnels(frag))
	}
	kept := map[string]bool{}
	for _, ep := range frag.Endpoints {
		kept[ep["tag"].(string)] = true
	}
	for _, ep := range frag.Endpoints {
		if d, _ := ep["detour"].(string); d != "" && !kept[d] {
			t.Fatalf("dangling detour after cap: %v", ep)
		}
	}
}

func TestClashYAMLBase64AndIndentless(t *testing.T) {
	yamlText := "proxies:\n- name: A\n  type: trojan\n  server: a.example.com\n  port: 443\n  password: pw\n  sni: a.example.com\n"
	proxies, _, _, skipped := parseSubscriptionText(yamlText)
	if len(proxies) != 1 || skipped != 0 || proxies[0].Type != "trojan" {
		t.Fatalf("indentless list: proxies=%v skipped=%d", proxies, skipped)
	}
	encoded := base64.StdEncoding.EncodeToString([]byte(clashYAMLSample))
	proxies, _, endpoints, _ := parseSubscriptionText(encoded)
	if len(proxies) != 3 || len(endpoints) != 4 {
		t.Fatalf("base64 yaml: proxies=%d endpoints=%d, want 3/4", len(proxies), len(endpoints))
	}
}

func TestSingBoxJSONEndpoints(t *testing.T) {
	body := `{"outbounds":[{"type":"vless","tag":"n1","server":"a.example.com","server_port":443,"uuid":"u","detour":"wg1"}],` +
		`"endpoints":[{"type":"wireguard","tag":"wg1","address":["172.16.0.2/32"],"private_key":"k","peers":[]},` +
		`{"type":"tailscale","tag":"ts1"}]}`
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, skipped, err := buildSubscription(body, "test", "import", names, frag)
	if err != nil {
		t.Fatalf("buildSubscription: %v", err)
	}
	if added != 2 || skipped != 1 || len(frag.Endpoints) != 1 || len(frag.Outbounds) != 1 {
		t.Fatalf("added=%d skipped=%d endpoints=%d outbounds=%d, want 2/1/1/1",
			added, skipped, len(frag.Endpoints), len(frag.Outbounds))
	}
	if frag.Outbounds[0]["detour"] != frag.Endpoints[0]["tag"] {
		t.Fatalf("json detour not resolved: %v vs %v", frag.Outbounds[0], frag.Endpoints[0])
	}
}
