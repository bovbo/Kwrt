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
	proxies, raw, eps, skipped := parseSubscriptionText(text)
	if len(raw) != 0 || len(eps) != 0 || skipped != 0 || len(proxies) != 4 {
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
	proxies, raw, eps, skipped := parseSubscriptionText(body)
	if len(proxies) != 0 || len(raw) != 1 || len(eps) != 0 || skipped != 0 {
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
	// 普通 outbound 不是隧道：隧道占满 3 条也不截它
	if len(frag.Endpoints) != 3 || len(frag.Outbounds) != 1 {
		t.Fatalf("endpoints=%d outbounds=%d, want 3/1 (普通节点不限)", len(frag.Endpoints), len(frag.Outbounds))
	}
	if len(frag.Nodes) != 4 {
		t.Fatalf("nodes=%d, want 4 (a,b,c,panel-x)", len(frag.Nodes))
	}
	// 普通 outbound 全部保留；只有隧道类计入上限
	frag = &Fragment{
		Endpoints: []map[string]any{{"tag": "a"}, {"tag": "b"}, {"tag": "c"}},
		Outbounds: []map[string]any{{"tag": "panel-x"}, {"tag": "import-y"}},
		Nodes:     []NodeMeta{{Tag: "a"}, {Tag: "b"}, {Tag: "c"}, {Tag: "panel-x"}, {Tag: "import-y"}},
	}
	capFragmentTunnels(frag, 4)
	if len(frag.Endpoints) != 3 || len(frag.Outbounds) != 2 || len(frag.Nodes) != 5 {
		t.Fatalf("ordinary outbounds must not be capped: endpoints=%d outbounds=%d nodes=%d, want 3/2/5",
			len(frag.Endpoints), len(frag.Outbounds), len(frag.Nodes))
	}
	if countTunnels(frag) != 3 {
		t.Fatalf("countTunnels=%d, want 3 (只数隧道类)", countTunnels(frag))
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
	if len(frag.Endpoints) != 2 || len(frag.Outbounds) != 2 {
		t.Fatalf("endpoints=%d outbounds=%d, want 2/2 (普通 outbound 不截)", len(frag.Endpoints), len(frag.Outbounds))
	}
	if len(frag.Nodes) != 3 || frag.Nodes[0].Tag != "ep1" {
		t.Fatalf("nodes must match kept objects, got %+v", frag.Nodes)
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
	// lee 定版：vless/trojan/hy2 等普通节点不是隧道，不受 max_tunnels 限制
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
	capFragmentTunnels(frag, 1)
	if len(frag.Outbounds) != 3 || len(frag.Nodes) != 3 {
		t.Fatalf("普通节点被隧道上限截断: outbounds=%d nodes=%d, want 3/3", len(frag.Outbounds), len(frag.Nodes))
	}
	if countTunnels(frag) != 0 {
		t.Fatalf("countTunnels=%d, want 0", countTunnels(frag))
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

func TestPurityParseAndSort(t *testing.T) {
	// gate 模板形态：countries -> nodes，住宅/机房 + SSTP 成功
	gate := []byte(`{"schema_version":1,"countries":{"KR":{"code":"KR","nodes":[
		{"host":"a.opengw.net","ip":"1.2.3.4","status":"success","success":true,"residential":"residential","exit":{"is_datacenter":false}},
		{"host":"b.opengw.net","ip":"5.6.7.8","status":"success","success":true,"residential":"datacenter","exit":{"is_datacenter":true}}
	]}}}`)
	info, err := parsePurityJSON(gate)
	if err != nil || len(info) != 2 {
		t.Fatalf("gate purity parse: %v %v", err, info)
	}
	if !info["1.2.3.4"].Residential || !info["1.2.3.4"].SSTPOK {
		t.Fatalf("residential not parsed: %+v", info["1.2.3.4"])
	}
	if !info["5.6.7.8"].ResidentialKnown || info["5.6.7.8"].Residential {
		t.Fatalf("datacenter not parsed: %+v", info["5.6.7.8"])
	}
	// ono 扁平形态：clean 纯净度分
	ono := []byte(`{"nodes":[{"ip":"9.9.9.9","clean":92,"residential":true,"success":true},{"ip":"8.8.8.8","purity":30}]}`)
	info2, err := parsePurityJSON(ono)
	if err != nil || !info2["9.9.9.9"].CleanKnown || info2["9.9.9.9"].Clean != 92 {
		t.Fatalf("ono purity parse: %v %v", err, info2)
	}
	// 排序：干净住宅 > 未知 > 已知机房；同档速度快者优先；纯净度源没有的台不消失
	nodes := []FreeNode{
		{IP: "5.6.7.8", Port: 443, Score: 999999, Speed: 999999},
		{IP: "2.2.2.2", Port: 443, Score: 500000, Speed: 500000},
		{IP: "1.2.3.4", Port: 443, Score: 100, Speed: 100},
		{IP: "9.9.9.9", Port: 443, Score: 50, Speed: 50},
	}
	merged := map[string]purityInfo{}
	for ip, v := range info {
		merged[ip] = v
	}
	for ip, v := range info2 {
		merged[ip] = v
	}
	if hit := applyPurity(nodes, merged); hit != 3 {
		t.Fatalf("applyPurity hit=%d want 3", hit)
	}
	ordered := orderFreeNodes(nodes, 0)
	if len(ordered) != 4 {
		t.Fatalf("purity merge must not add/drop nodes: %d", len(ordered))
	}
	// 1.2.3.4 与 9.9.9.9 同为干净档，SSTP 都通，速度 100>50 在前；
	// 未知 2.2.2.2 居中；已知机房 5.6.7.8 即使速度最高也最后
	want := []string{"1.2.3.4", "9.9.9.9", "2.2.2.2", "5.6.7.8"}
	for i, ip := range want {
		if ordered[i].IP != ip {
			t.Fatalf("purity order[%d]=%s want %s (all=%v)", i, ordered[i].IP, ip, ordered)
		}
	}
	// 无纯净度信号时退回速度排序
	plain := []FreeNode{{IP: "1.1.1.1", Port: 443, Speed: 10}, {IP: "2.2.2.2", Port: 443, Speed: 99}}
	if got := orderFreeNodes(plain, 0); got[0].IP != "2.2.2.2" {
		t.Fatalf("speed order fallback wrong: %v", got)
	}
	if _, err := parsePurityJSON([]byte(`{"nodes":[]}`)); err == nil {
		t.Fatal("empty purity must fail")
	}
}

func TestPurityConfigDefaults(t *testing.T) {
	cfg := defaultConfig()
	if len(cfg.PurityURLs) != 2 {
		t.Fatalf("default purity urls: %v", cfg.PurityURLs)
	}
	for _, u := range cfg.PurityURLs {
		if len(u) < 8 || u[:8] != "https://" {
			t.Fatalf("purity url must be https: %s", u)
		}
	}
}

func TestPurityBeatsPort443(t *testing.T) {
	nodes := []FreeNode{
		{IP: "1.1.1.1", Port: 443, Clean: 40, CleanKnown: true, ResidentialKnown: true, Speed: 999},
		{IP: "2.2.2.2", Port: 995, Clean: 100, CleanKnown: true, ResidentialKnown: true, Residential: true, Speed: 10},
	}
	if got := orderFreeNodes(nodes, 0); got[0].IP != "2.2.2.2" {
		t.Fatalf("clean residential non-443 must beat datacenter 443: %v", got)
	}
}

func TestRefreshRetryDelayAndDefaults(t *testing.T) {
	if refreshRetryDelay(1) != 30*time.Second || refreshRetryDelay(3) != 120*time.Second || refreshRetryDelay(99) != 30*time.Minute {
		t.Fatalf("backoff wrong: %v %v %v", refreshRetryDelay(1), refreshRetryDelay(3), refreshRetryDelay(99))
	}
	cfg := defaultConfig()
	if cfg.MaxFreeNodes != 12 || cfg.MaxTunnels != 13 {
		t.Fatalf("defaults %d/%d want 12/13", cfg.MaxFreeNodes, cfg.MaxTunnels)
	}
	for _, p := range []string{"router/homeproxy/generate_client.uc", "router/homeproxy/generate_client.uc.patch"} {
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(b), "if (!match(ep.tag, /^homeip-warp-/))") {
			t.Fatalf("%s missing warp member exclusion", p)
		}
	}
}

// lee 定版口径模拟：隧道总数 = 免费家宽 + WARP 前置 1 条 + 导入隧道类；
// 普通节点（单链接/sing-box JSON/base64 里的 vless 等）不限量。
func TestTunnelQuotaMixedImport(t *testing.T) {
	// 免费家宽 2 台 + WARP 前置 = 3 条隧道
	frag := &Fragment{Nodes: []NodeMeta{}}
	frag.Endpoints = append(frag.Endpoints,
		map[string]any{"tag": "homeip-warp-front", "type": "warp"},
		map[string]any{"tag": "homeip-free-JP-1", "type": "openvpn-client", "detour": "homeip-warp-front"},
		map[string]any{"tag": "homeip-free-JP-2", "type": "openvpn-client", "detour": "homeip-warp-front"})
	frag.Nodes = append(frag.Nodes,
		NodeMeta{Tag: "homeip-free-JP-1", Kind: "free"},
		NodeMeta{Tag: "homeip-free-JP-2", Kind: "free"})
	// 导入混合订阅：YAML 含 wg/masque/openvpn 隧道 + vless/ss/hy2 普通节点
	names := newTagNamer()
	names.used["homeip-warp-front"] = true
	added, _, err := buildSubscription(clashYAMLSample, "test", "import", names, frag)
	if err != nil || added != 6 {
		t.Fatalf("buildSubscription added=%d err=%v", added, err)
	}
	// 再导入一批普通单节点链接
	links := strings.Join([]string{
		"vless://11111111-2222-3333-4444-555555555555@a.example.com:443?security=tls#L1",
		"vmess://eyJ2IjogIjIiLCAicHMiOiAiTDIiLCAiYWRkIjogImIuZXhhbXBsZS5jb20iLCAicG9ydCI6ICI0NDMiLCAiaWQiOiAiMTExMTExMTEtMjIyMi0zMzMzLTQ0NDQtNTU1NTU1NTU1NTU1IiwgImFpZCI6ICIwIiwgIm5ldCI6ICJ0Y3AiLCAidGxzIjogInRscyJ9",
		"tuic://11111111-2222-3333-4444-555555555555:pw@c.example.com:443?sni=c.example.com#L3",
		"anytls://pw@d.example.com:443?sni=d.example.com#L4",
		"ss://YWVzLTI1Ni1nY206cHcxMjM=@e.example.com:8388#L5",
		"trojan://pw123@f.example.com:443?sni=f.example.com#L6",
		"socks5://user:pw@g.example.com:1080#L7",
		"hy2://pw123@h.example.com:443?sni=h.example.com#L8",
	}, "\n")
	added2, _, err := buildSubscription(links, "test", "import", names, frag)
	if err != nil || added2 != 8 {
		t.Fatalf("buildSubscription links added=%d err=%v", added2, err)
	}
	// sing-box JSON：1 条 wireguard 隧道 + 普通 vless（经 wg 前置）
	singbox := `{"outbounds":[{"type":"vless","tag":"sb1","server":"a.example.com","server_port":443,"uuid":"u","detour":"wg1"}],` +
		`"endpoints":[{"type":"wireguard","tag":"wg1","address":["172.16.0.2/32"],"private_key":"k","peers":[]}]}`
	added3, _, err := buildSubscription(singbox, "test", "import", names, frag)
	if err != nil || added3 != 2 {
		t.Fatalf("buildSubscription singbox added=%d err=%v", added3, err)
	}
	ordinaryBefore := 0
	for _, ob := range frag.Outbounds {
		if !isTunnelObj(ob, false) {
			ordinaryBefore++
		}
	}
	// 上限 5 条隧道：免费2+WARP1+导入隧道2，其余导入隧道截断；普通节点一个不少
	capFragmentTunnels(frag, 5)
	if got := countTunnels(frag); got != 5 {
		t.Fatalf("countTunnels=%d, want 5", got)
	}
	ordinaryAfter := 0
	for _, ob := range frag.Outbounds {
		if !isTunnelObj(ob, false) {
			ordinaryAfter++
		}
	}
	// sing-box vless 依赖的 wg 隧道在截断顺序靠后被截掉，该节点 fail-closed
	// 一并去掉（不留悬空 detour）；其余普通节点全部保留
	if ordinaryAfter != ordinaryBefore-1 {
		t.Fatalf("普通节点被截: before=%d after=%d, want 只少依赖被截隧道的 1 个", ordinaryBefore, ordinaryAfter)
	}
	kept := map[string]bool{}
	for _, ep := range frag.Endpoints {
		kept[ep["tag"].(string)] = true
	}
	for _, ob := range frag.Outbounds {
		kept[ob["tag"].(string)] = true
		if d, _ := ob["detour"].(string); d != "" && !kept[d] {
			t.Fatalf("dangling detour after cap: %v", ob)
		}
	}
	for _, n := range frag.Nodes {
		if !kept[n.Tag] {
			t.Fatalf("node %q has no kept object", n.Tag)
		}
	}
}
