package main

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"strings"
	"testing"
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

func TestNoWarpHasNoDetour(t *testing.T) {
	body := seedBody(t)
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	if err := buildFree(body, "seed.csv", names, frag, 1, false); err != nil {
		t.Fatalf("buildFree: %v", err)
	}
	if len(frag.Endpoints) != 1 {
		t.Fatalf("no-warp must not add warp endpoint, got %d endpoints", len(frag.Endpoints))
	}
	if _, has := frag.Endpoints[0]["detour"]; has {
		t.Fatalf("direct openvpn endpoint must not have detour")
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
		{10, 0, false, 10, false},
		{10, 3, true, 2, true},
		{10, 2, true, 1, true},
		{10, 1, true, 1, false},
		{10, 1, false, 1, false},
		{10, 5, false, 5, false},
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
		Nodes:     []NodeMeta{{Tag: "a"}, {Tag: "b"}, {Tag: "c"}, {Tag: "panel-x"}},
	}
	capFragmentTunnels(frag, 2)
	if len(frag.Endpoints) != 2 {
		t.Fatalf("endpoints=%d, want 2", len(frag.Endpoints))
	}
	if len(frag.Nodes) != 3 {
		t.Fatalf("nodes=%d, want 3 (a,b,panel-x)", len(frag.Nodes))
	}
	for _, n := range frag.Nodes {
		if n.Tag == "c" {
			t.Fatalf("capped endpoint's node must be removed")
		}
	}
	// max<=0 或未超上限不改动
	frag2 := &Fragment{Endpoints: []map[string]any{{"tag": "a"}}, Nodes: []NodeMeta{{Tag: "a"}}}
	capFragmentTunnels(frag2, 0)
	capFragmentTunnels(frag2, 5)
	if len(frag2.Endpoints) != 1 || len(frag2.Nodes) != 1 {
		t.Fatalf("no-op cap changed fragment: %+v", frag2)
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
	added, err := buildFreeNodes(all, "seed.csv", names, frag, 2, false)
	if err != nil {
		t.Fatalf("buildFreeNodes: %v", err)
	}
	if added != 2 || len(frag.Nodes) != 2 || len(frag.Endpoints) != 2 {
		t.Fatalf("added=%d nodes=%d endpoints=%d, want 2/2/2", added, len(frag.Nodes), len(frag.Endpoints))
	}
	for _, n := range frag.Nodes {
		if n.Server == "9.9.9.9" {
			t.Fatal("bad candidate must be skipped")
		}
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
}

func TestUCIBool(t *testing.T) {
	if !uciBool("1", false) || uciBool("0", true) || !uciBool("true", false) {
		t.Fatal("uciBool wrong")
	}
}
