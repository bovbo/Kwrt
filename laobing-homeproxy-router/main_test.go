package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

func seedBody(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("seed.csv")
	if err != nil {
		t.Skip("seed.csv 不在，跳过")
	}
	return string(b)
}

func TestVPNGateParseAndBuildEndpoints(t *testing.T) {
	body := seedBody(t)
	nodes, err := parseVPNGateCSV(body)
	if err != nil || len(nodes) < 10 {
		t.Fatalf("parseVPNGateCSV: %v, n=%d", err, len(nodes))
	}
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if err := buildFree(body, "seed.csv", names, frag, 3, true); err != nil {
		t.Fatalf("buildFree: %v", err)
	}
	if len(frag.Nodes) != 3 {
		t.Fatalf("want 3 nodes, got %d", len(frag.Nodes))
	}
	if len(frag.Endpoints) != 4 {
		t.Fatalf("want warp + 3 openvpn endpoints, got %d", len(frag.Endpoints))
	}
	warp := frag.Endpoints[0]
	if warp["type"] != "warp" || warp["mode"] != "masque" {
		t.Fatalf("warp endpoint wrong: %v", warp)
	}
	ep := frag.Endpoints[1]
	if ep["type"] != "openvpn-client" || ep["detour"] != warp["tag"] {
		t.Fatalf("openvpn endpoint wrong type/detour: %v", ep["type"])
	}
	if ep["username"] != "vpn" || ep["password"] != "vpn" {
		t.Fatalf("VPNGate credentials must default to vpn/vpn")
	}
	tls, _ := ep["tls"].(map[string]any)
	if s, _ := tls["certificate"].(string); !strings.Contains(s, "BEGIN CERTIFICATE") {
		t.Fatalf("missing inline CA")
	}
	if s, _ := tls["client_key"].(string); !strings.Contains(s, "PRIVATE KEY") {
		t.Fatalf("missing inline client key")
	}
	if ep["network"] != "tcp" || ep["server_port"] != 443 {
		t.Fatalf("expected tcp/443, got %v/%v", ep["network"], ep["server_port"])
	}
}

func TestFreeNodesRequireWarp(t *testing.T) {
	body := seedBody(t)
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if err := buildFree(body, "seed.csv", names, frag, 1, false); err == nil {
		t.Fatal("buildFree must refuse direct (no WARP) VPNGate nodes")
	}
	if len(frag.Endpoints) != 0 || len(frag.Nodes) != 0 {
		t.Fatalf("refused build must not add tunnels: %+v", frag)
	}
	n, _ := parseVPNGateCSV(body)
	if _, ok, err := buildOpenVPNEndpoint(n[0], "homeip-free-test", ""); err == nil || ok {
		t.Fatal("buildOpenVPNEndpoint must refuse empty warpTag")
	}
}

func TestVPNGateSourcesAreHTTPSOnly(t *testing.T) {
	for _, src := range vpngateSources {
		if !strings.HasPrefix(src, "https://") {
			t.Fatalf("insecure VPNGate source present: %s", src)
		}
	}
	if _, _, err := fetchRankNodes(context.Background(), "http://example.com/api/servers"); err == nil {
		t.Fatal("rank_url must reject plain HTTP")
	}
}

func TestParseOVPNDedupesCiphers(t *testing.T) {
	o := parseOVPN("client\nproto tcp\nremote 1.2.3.4 443\ndata-ciphers AES-256-GCM:AES-128-GCM:AES-256-GCM:aes-128-gcm\n")
	if len(o.DataCiphers) != 2 || o.DataCiphers[0] != "AES-256-GCM" || o.DataCiphers[1] != "AES-128-GCM" {
		t.Fatalf("data ciphers not deduped: %v", o.DataCiphers)
	}
}

func TestBuildOpenVPNEndpointValidatesConfig(t *testing.T) {
	good := "client\nproto tcp\nremote 1.2.3.4 443\n<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</ca>\n"
	mk := func(cfg string) FreeNode {
		return FreeNode{IP: "1.2.3.4", OvpnB64: base64.StdEncoding.EncodeToString([]byte(cfg))}
	}
	if _, ok, err := buildOpenVPNEndpoint(mk(good), "homeip-free-x", "homeip-warp-front"); err != nil || !ok {
		t.Fatalf("valid config rejected: ok=%v err=%v", ok, err)
	}
	for _, bad := range []string{
		"client\nproto tcp\nremote 1.2.3.4 443\n",
		"client\nproto tcp\nremote 1.2.3.4 443\n<ca>\nnot a cert\n</ca>\n",
		good + "<cert>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</cert>\n",
	} {
		if _, ok, err := buildOpenVPNEndpoint(mk(bad), "homeip-free-x", "homeip-warp-front"); err == nil || ok {
			t.Fatalf("bad config accepted: %q", bad)
		}
	}
	badIP := mk(good)
	badIP.IP = "2001:db8::1"
	if _, ok, err := buildOpenVPNEndpoint(badIP, "homeip-free-x", "homeip-warp-front"); err == nil || ok {
		t.Fatal("IPv6 node IP must be rejected")
	}
}

func TestParseLinksToOutbounds(t *testing.T) {
	text := strings.Join([]string{
		"vless://11111111-2222-3333-4444-555555555555@example.com:443?security=reality&sni=apple.com&fp=chrome&pbk=abc123&sid=abcd&flow=xtls-rprx-vision&type=tcp#VLESS",
		"trojan://pass123@trojan.example.com:443?sni=trojan.example.com&type=ws&path=%2Fws#Trojan",
		"hy2://pw123@hy2.example.com:443?sni=hy2.example.com&insecure=1#Hy2",
		"ss://YWVzLTI1Ni1nY206cGFzcw==@ss.example.com:8388#SS",
	}, "\n")
	proxies, raw, skipped := parseSubscriptionText(text)
	if len(raw) != 0 || skipped != 0 || len(proxies) != 4 {
		t.Fatalf("parse: proxies=%d raw=%d skipped=%d", len(proxies), len(raw), skipped)
	}
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if _, _, err := buildSubscription(text, "test", "import", names, frag); err != nil {
		t.Fatalf("buildSubscription: %v", err)
	}
	if len(frag.Outbounds) != 4 {
		t.Fatalf("want 4 outbounds, got %d", len(frag.Outbounds))
	}
	vless := frag.Outbounds[0]
	if vless["type"] != "vless" || vless["flow"] != "xtls-rprx-vision" {
		t.Fatalf("vless wrong: %v", vless)
	}
	tls := vless["tls"].(map[string]any)
	if tls["reality"] == nil || tls["utls"] == nil {
		t.Fatalf("vless reality/utls missing")
	}
	ss := frag.Outbounds[3]
	if ss["type"] != "shadowsocks" || ss["method"] != "aes-256-gcm" {
		t.Fatalf("ss wrong: %v", ss)
	}
}

func TestSingBoxJSONSubscription(t *testing.T) {
	body := `{"outbounds":[{"type":"direct","tag":"direct"},{"type":"vless","tag":"n1","server":"a.example.com","server_port":443,"uuid":"u"},{"type":"selector","tag":"s","outbounds":["n1"]}]}`
	proxies, raw, skipped := parseSubscriptionText(body)
	if len(proxies) != 0 || len(raw) != 1 || skipped != 0 {
		t.Fatalf("proxies=%d raw=%d skipped=%d", len(proxies), len(raw), skipped)
	}
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if _, _, err := buildSubscription(body, "test", "panel", names, frag); err != nil {
		t.Fatalf("buildSubscription: %v", err)
	}
	if len(frag.Outbounds) != 1 || frag.Outbounds[0]["tag"] != "homeip-panel-n1" {
		t.Fatalf("unexpected outbounds: %v", frag.Outbounds)
	}
}

func TestTagUniqueAndASCII(t *testing.T) {
	n := newTagNamer()
	a := n.make("import", "家宽VLESS")
	b := n.make("import", "家宽VLESS")
	if a == b || !strings.HasPrefix(a, "homeip-import-") || strings.Contains(a, "--") {
		t.Fatalf("bad tags: %q %q", a, b)
	}
}

func TestEffectiveFreePlan(t *testing.T) {
	cases := []struct {
		maxFree, maxTunnels int
		warp                bool
		wantFree            int
		wantWarp            bool
	}{
		{10, 0, true, 10, true},
		{10, 0, false, 0, false},
		{10, 3, true, 2, true},
		{10, 2, true, 1, true},
		{10, 1, true, 0, false},
		{10, 1, false, 0, false},
		{10, 5, false, 0, false},
		{3, 10, true, 3, true},
		{0, 3, true, 1, true},
	}
	for _, c := range cases {
		fl, uw := effectiveFreePlan(c.maxFree, c.maxTunnels, c.warp)
		if fl != c.wantFree || uw != c.wantWarp {
			t.Errorf("maxFree=%d maxTunnels=%d warp=%v => free=%d warp=%v, want %d/%v",
				c.maxFree, c.maxTunnels, c.warp, fl, uw, c.wantFree, c.wantWarp)
		}
	}
}

func TestCapFragmentTunnels(t *testing.T) {
	frag := &Fragment{
		Endpoints: []map[string]any{{"tag": "a"}, {"tag": "b"}, {"tag": "c"}},
		Outbounds: []map[string]any{{"tag": "panel-x"}},
		Nodes:     []NodeMeta{{Tag: "a"}, {Tag: "b"}, {Tag: "c"}, {Tag: "panel-x"}},
	}
	capFragmentTunnels(frag, 3)
	if len(frag.Endpoints) != 3 || len(frag.Outbounds) != 0 {
		t.Fatalf("endpoints=%d outbounds=%d, want 3/0", len(frag.Endpoints), len(frag.Outbounds))
	}
	if len(frag.Nodes) != 3 {
		t.Fatalf("nodes=%d, want 3 (a,b,c)", len(frag.Nodes))
	}
	for _, n := range frag.Nodes {
		if n.Tag == "panel-x" {
			t.Fatalf("capped outbound's node must be removed")
		}
	}
	// endpoints+outbounds 合计截断：保留 outbound 时保留它的节点
	frag = &Fragment{
		Endpoints: []map[string]any{{"tag": "a"}, {"tag": "b"}, {"tag": "c"}},
		Outbounds: []map[string]any{{"tag": "panel-x"}, {"tag": "import-y"}},
		Nodes:     []NodeMeta{{Tag: "a"}, {Tag: "b"}, {Tag: "c"}, {Tag: "panel-x"}, {Tag: "import-y"}},
	}
	capFragmentTunnels(frag, 4)
	if len(frag.Endpoints) != 3 || len(frag.Outbounds) != 1 || len(frag.Nodes) != 4 {
		t.Fatalf("total cap wrong: endpoints=%d outbounds=%d nodes=%d, want 3/1/4",
			len(frag.Endpoints), len(frag.Outbounds), len(frag.Nodes))
	}
	if frag.Outbounds[0]["tag"] != "panel-x" || frag.Nodes[3].Tag != "panel-x" {
		t.Fatalf("unexpected kept outbound/nodes: %v %v", frag.Outbounds, frag.Nodes)
	}
	// max<=0 或未超上限不改动
	frag2 := &Fragment{Endpoints: []map[string]any{{"tag": "a"}}, Nodes: []NodeMeta{{Tag: "a"}}}
	capFragmentTunnels(frag2, 0)
	capFragmentTunnels(frag2, 5)
	if len(frag2.Endpoints) != 1 || len(frag2.Nodes) != 1 {
		t.Fatalf("no-op cap changed fragment: %+v", frag2)
	}
}

func TestCapFragmentTunnelsConsistency(t *testing.T) {
	// 无 tag 的端点、重复节点、孤儿节点、被截掉 detour 的端点都要处理好
	frag := &Fragment{
		Endpoints: []map[string]any{
			{"tag": "warp", "type": "warp"},
			{"tag": "ep1", "type": "openvpn-client", "detour": "warp"},
			{"type": "openvpn-client", "detour": "warp"},
			{"tag": "ep3", "type": "openvpn-client", "detour": "warp"},
		},
		Outbounds: []map[string]any{{"tag": "ob1"}, {"tag": "ob2"}},
		Nodes: []NodeMeta{
			{Tag: "ep1"}, {Tag: "ep3"}, {Tag: "ep1"},
			{Tag: "ob1"}, {Tag: "ob2"}, {Tag: "orphan"},
		},
	}
	capFragmentTunnels(frag, 2)
	if len(frag.Endpoints) != 2 || len(frag.Outbounds) != 0 {
		t.Fatalf("endpoints=%d outbounds=%d, want 2/0", len(frag.Endpoints), len(frag.Outbounds))
	}
	if len(frag.Nodes) != 1 || frag.Nodes[0].Tag != "ep1" {
		t.Fatalf("nodes must match kept tunnels only, got %+v", frag.Nodes)
	}
	if frag.Endpoints[1]["detour"] != "warp" {
		t.Fatalf("kept endpoint lost valid detour: %v", frag.Endpoints[1])
	}

	// max=1：WARP 被保留、openvpn 端点被截掉；不留下孤儿节点
	frag = &Fragment{
		Endpoints: []map[string]any{
			{"tag": "warp", "type": "warp"},
			{"tag": "ep1", "type": "openvpn-client", "detour": "warp"},
		},
		Nodes: []NodeMeta{{Tag: "ep1"}},
	}
	capFragmentTunnels(frag, 1)
	if len(frag.Endpoints) != 1 || len(frag.Nodes) != 0 {
		t.Fatalf("warp-only cap wrong: endpoints=%d nodes=%d", len(frag.Endpoints), len(frag.Nodes))
	}

	// 截掉 WARP 但保留依赖它的端点时，必须丢弃该端点（不能改成直连）
	frag = &Fragment{
		Endpoints: []map[string]any{
			{"tag": "ep1", "type": "openvpn-client", "detour": "warp"},
			{"tag": "warp", "type": "warp"},
		},
		Nodes: []NodeMeta{{Tag: "ep1"}},
	}
	capFragmentTunnels(frag, 1)
	if len(frag.Endpoints) != 0 || len(frag.Nodes) != 0 {
		t.Fatalf("endpoint with missing detour must be dropped fail-closed: %+v", frag)
	}
}

func TestCapFragmentTunnelsSubscriptionOutbounds(t *testing.T) {
	// 导入订阅的 outbound 也受 max_tunnels 限制
	body := strings.Join([]string{
		"vless://11111111-2222-3333-4444-555555555555@a.example.com:443?security=tls#A",
		"trojan://pass123@b.example.com:443?sni=b.example.com#B",
		"hy2://pw123@c.example.com:443?sni=c.example.com#C",
	}, "\n")
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, _, err := buildSubscription(body, "test", "import", names, frag)
	if err != nil || added != 3 {
		t.Fatalf("buildSubscription: added=%d err=%v", added, err)
	}
	capFragmentTunnels(frag, 2)
	if len(frag.Outbounds) != 2 || len(frag.Nodes) != 2 {
		t.Fatalf("outbounds=%d nodes=%d, want 2/2", len(frag.Outbounds), len(frag.Nodes))
	}
	kept := map[string]bool{}
	for _, o := range frag.Outbounds {
		kept[o["tag"].(string)] = true
	}
	for _, n := range frag.Nodes {
		if !kept[n.Tag] {
			t.Fatalf("node %q has no kept outbound", n.Tag)
		}
	}
}

func TestBuildFreeNodes(t *testing.T) {
	nodes, err := parseVPNGateCSV(seedBody(t))
	if err != nil || len(nodes) < 5 {
		t.Fatalf("parse VPNGate: %v n=%d", err, len(nodes))
	}
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, err := buildFreeNodes(nodes, "seed.csv", names, frag, 2, true)
	if err != nil {
		t.Fatalf("buildFreeNodes: %v", err)
	}
	if added != 2 || len(frag.Nodes) != 2 || len(frag.Endpoints) != 3 {
		t.Fatalf("added=%d nodes=%d endpoints=%d", added, len(frag.Nodes), len(frag.Endpoints))
	}
	// max_tunnels=2 + warp: 1 warp + 1 free = 2 endpoints
	fl, uw := effectiveFreePlan(10, 2, true)
	names2 := newTagNamer()
	frag2 := &Fragment{Nodes: []NodeMeta{}}
	if _, err := buildFreeNodes(nodes, "seed.csv", names2, frag2, fl, uw); err != nil {
		t.Fatal(err)
	}
	if len(frag2.Endpoints) != 2 || len(frag2.Nodes) != 1 {
		t.Fatalf("plan max_tunnels=2: endpoints=%d nodes=%d, want 2/1", len(frag2.Endpoints), len(frag2.Nodes))
	}
}

func TestBuildFreeNodesSkipsBadCandidates(t *testing.T) {
	nodes, err := parseVPNGateCSV(seedBody(t))
	if err != nil || len(nodes) < 5 {
		t.Fatalf("parse VPNGate: %v n=%d", err, len(nodes))
	}
	// 坏配置排在第一位（443 端口优先），不能占掉名额
	bad := FreeNode{IP: "9.9.9.9", CountryShort: "XX", Port: 443,
		OvpnB64: base64.StdEncoding.EncodeToString([]byte("remote 9.9.9.9 443\n"))}
	all := append([]FreeNode{bad}, nodes...)
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, err := buildFreeNodes(all, "seed.csv", names, frag, 2, true)
	if err != nil {
		t.Fatalf("buildFreeNodes: %v", err)
	}
	if added != 2 || len(frag.Nodes) != 2 || len(frag.Endpoints) != 3 {
		t.Fatalf("added=%d nodes=%d endpoints=%d, want 2/2/3", added, len(frag.Nodes), len(frag.Endpoints))
	}
	for _, n := range frag.Nodes {
		if n.Server == "9.9.9.9" {
			t.Fatal("bad candidate must be skipped")
		}
	}
}

func TestWarpDetour(t *testing.T) {
	nodes, err := parseVPNGateCSV(seedBody(t))
	if err != nil || len(nodes) < 2 {
		t.Fatalf("parse VPNGate: %v n=%d", err, len(nodes))
	}
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if _, err := buildFreeNodes(nodes, "seed.csv", names, frag, 2, true); err != nil {
		t.Fatal(err)
	}
	applyWarpDetour(frag, "FI-Hetzner_Online")
	if got, _ := frag.Endpoints[0]["detour"].(string); got != "FI-Hetzner_Online" {
		t.Fatalf("warp detour=%q, want FI-Hetzner_Online", got)
	}
	// 外部 detour 不能因为不在片段里就被截断逻辑丢掉
	capFragmentTunnels(frag, 3)
	if len(frag.Endpoints) != 3 {
		t.Fatalf("external detour dropped: endpoints=%d", len(frag.Endpoints))
	}
	// homeip-* 的 detour 目标被截掉时仍必须丢弃（fail-closed）
	frag2 := &Fragment{Nodes: []NodeMeta{}}
	if _, err := buildFreeNodes(nodes, "seed.csv", newTagNamer(), frag2, 2, true); err != nil {
		t.Fatal(err)
	}
	frag2.Endpoints = frag2.Endpoints[:1] // 只剩 WARP，依赖它的 openvpn 端点必须丢弃
	capFragmentTunnels(frag2, 4)
	if len(frag2.Endpoints) != 1 || len(frag2.Nodes) != 0 {
		t.Fatalf("missing local detour kept: endpoints=%d nodes=%d", len(frag2.Endpoints), len(frag2.Nodes))
	}
}

func TestParseRankJSON(t *testing.T) {
	nodes, err := parseVPNGateCSV(seedBody(t))
	if err != nil || len(nodes) == 0 {
		t.Fatalf("seed parse: %v", err)
	}
	n := nodes[0]
	resp := map[string]any{
		"error": false, "count": 1, "updatedAt": "2026-12-30T00:00:00Z",
		"servers": []any{map[string]any{
			"hostName": n.Host, "ip": n.IP, "score": n.Score,
			"countryLong": n.Country, "countryShort": n.CountryShort,
			"configDataBase64": n.OvpnB64,
		}},
	}
	b, _ := json.Marshal(resp)
	got, err := parseRankJSON(b)
	if err != nil || len(got) != 1 {
		t.Fatalf("parseRankJSON: %v n=%d", err, len(got))
	}
	if got[0].IP != n.IP || got[0].Port != n.Port || got[0].ProtoTCP != n.ProtoTCP {
		t.Fatalf("rank node mismatch: got %+v want ip=%s port=%d tcp=%v", got[0], n.IP, n.Port, n.ProtoTCP)
	}
	// 排序：高分在前
	resp["servers"] = []any{
		map[string]any{"ip": "1.1.1.1", "score": 10, "configDataBase64": n.OvpnB64},
		map[string]any{"ip": "2.2.2.2", "score": 99, "configDataBase64": n.OvpnB64},
	}
	b, _ = json.Marshal(resp)
	got, err = parseRankJSON(b)
	if err != nil || len(got) != 2 || got[0].IP != "2.2.2.2" {
		t.Fatalf("score order wrong: %v %+v", err, got)
	}
	// error=true 应报错
	if _, err := parseRankJSON([]byte(`{"error":true,"servers":[]}`)); err == nil {
		t.Fatal("error=true must fail")
	}
	// 非 IPv4、重复 IP、坏 base64 都要跳过
	resp["servers"] = []any{
		map[string]any{"ip": "2001:db8::1", "score": 99, "configDataBase64": n.OvpnB64},
		map[string]any{"ip": "3.3.3.3", "score": 90, "configDataBase64": n.OvpnB64},
		map[string]any{"ip": "3.3.3.3", "score": 80, "configDataBase64": n.OvpnB64},
		map[string]any{"ip": "4.4.4.4", "score": 70, "configDataBase64": "!!notbase64!!"},
	}
	b, _ = json.Marshal(resp)
	got, err = parseRankJSON(b)
	if err != nil || len(got) != 1 || got[0].IP != "3.3.3.3" {
		t.Fatalf("invalid/duplicate rank entries not filtered: %v %+v", err, got)
	}
}

func TestUCIBool(t *testing.T) {
	if !uciBool("1", false) || uciBool("0", true) || !uciBool("true", false) {
		t.Fatal("uciBool wrong")
	}
}

func TestCheckUDPExit(t *testing.T) {
	fail := func(string, string, string, time.Duration) ([]byte, error) {
		return nil, fmt.Errorf("timeout")
	}
	// TCP 通 + UDP 全失败 = 警告，不判死
	c := checkUDPExit(5339, true, fail)
	if !c.Warn || c.OK {
		t.Fatalf("tcp ok udp fail must downgrade: %+v", c)
	}
	// TCP 不通 + UDP 全失败 = 真失败
	c = checkUDPExit(5339, false, fail)
	if c.Warn || c.OK {
		t.Fatalf("tcp fail udp fail must fail: %+v", c)
	}
	// 第二个目标通即通过并写明目标
	probe := func(_, target, _ string, _ time.Duration) ([]byte, error) {
		if target == "8.8.8.8:53" {
			return []byte{1}, nil
		}
		return nil, fmt.Errorf("timeout")
	}
	c = checkUDPExit(5339, true, probe)
	if !c.OK || c.Warn || !strings.Contains(c.Detail, "8.8.8.8:53") {
		t.Fatalf("second target ok: %+v", c)
	}
}

func TestAutoSwitchMode(t *testing.T) {
	if shouldAutoSwitch("homeip_only", "urltest") {
		t.Fatal("homeip_only must not steal main node")
	}
	if !shouldAutoSwitch("homeip_only", "homeip_free_JP_1") {
		t.Fatal("homeip_only must switch when main is homeip")
	}
	if !shouldAutoSwitch("always", "urltest") {
		t.Fatal("always must switch")
	}
	if shouldAutoSwitch("off", "homeip_free_JP_1") {
		t.Fatal("off must not switch")
	}
	cfg := defaultConfig()
	if cfg.effectiveAutoSwitchMode() != "homeip_only" {
		t.Fatalf("default mode %q", cfg.effectiveAutoSwitchMode())
	}
	cfg.AutoSwitch = false
	if cfg.effectiveAutoSwitchMode() != "off" {
		t.Fatalf("legacy off mode %q", cfg.effectiveAutoSwitchMode())
	}
	cfg.AutoSwitchMode = "always"
	if cfg.effectiveAutoSwitchMode() != "always" {
		t.Fatalf("explicit mode %q", cfg.effectiveAutoSwitchMode())
	}
}
