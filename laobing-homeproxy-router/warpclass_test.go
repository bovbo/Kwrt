package main

import (
	"strings"
	"testing"
)

func TestCountryFromLabel(t *testing.T) {
	cases := []struct{ in, want string }{
		{"CN住宅-1", "CN"},
		{"中国 WARP", "CN"},
		{"🇨🇳 CN-01", "CN"},
		{"WARP PVG 01", "CN"},
		{"JP住宅-1", "JP"},
		{"日本节点", "JP"},
		{"🇯🇵 Tokyo", "JP"},
		{"KR住宅-1", "KR"},
		{"US住宅-1", "US"},
		{"RO住宅-1", "RO"},
		{"VN住宅-1", "VN"},
		{"AmneziaWG-1", ""},
		{"WG载体", ""},
		{"MASQUE载体", ""},
		{"engage.cloudflareclient.com", ""},
		{"100.8.85.22", ""},
		{"", ""},
	}
	for _, c := range cases {
		if got := countryFromLabel(c.in); got != c.want {
			t.Errorf("countryFromLabel(%q)=%q, want %q", c.in, got, c.want)
		}
	}
}

func TestClassifyWarpNode(t *testing.T) {
	wg := map[string]any{"type": "wireguard"}
	if isWarp, cc, role := classifyWarpNode("CN住宅-1", "1.2.3.4", wg); !isWarp || cc != "CN" || role != warpRoleFront {
		t.Fatalf("CN wg: %v %q %q", isWarp, cc, role)
	}
	if isWarp, cc, role := classifyWarpNode("JP住宅-1", "1.2.3.4", map[string]any{"type": "warp"}); !isWarp || cc != "JP" || role != warpRoleExit {
		t.Fatalf("JP warp: %v %q %q", isWarp, cc, role)
	}
	if isWarp, cc, role := classifyWarpNode("AmneziaWG-1", "engage.cloudflareclient.com", map[string]any{"type": "awg"}); !isWarp || cc != "" || role != warpRoleUnknown {
		t.Fatalf("unknown awg: %v %q %q", isWarp, cc, role)
	}
	if isWarp, _, _ := classifyWarpNode("CN落地", "1.2.3.4", map[string]any{"type": "openvpn-client"}); isWarp {
		t.Fatal("openvpn 落地不是 WARP 类")
	}
	if isWarp, _, _ := classifyWarpNode("CN vless", "1.2.3.4", map[string]any{"type": "vless"}); isWarp {
		t.Fatal("vless 不是 WARP 类")
	}
}

// CN/非 CN/未知三类混合订阅：CN 只作前置（homeip-warp- 前缀进出口组、
// 不写 UCI 主节点段），非 CN 直连进组标注，国家未知不进自动组。
func TestWarpClassMixedImport(t *testing.T) {
	body := `{"endpoints":[` +
		`{"type":"wireguard","tag":"CN住宅-1","server":"104.28.230.173","server_port":2408,"address":["172.16.0.2/32"],"private_key":"k","peers":[]},` +
		`{"type":"wireguard","tag":"JP住宅-1","server":"147.192.109.104","server_port":1216,"address":["172.16.0.2/32"],"private_key":"k","peers":[]},` +
		`{"type":"awg","tag":"AmneziaWG-1","server":"engage.cloudflareclient.com","server_port":2408,"address":["172.16.0.2/32"],"private_key":"k","peers":[]},` +
		`{"type":"openvpn-client","tag":"家宽落地","server":"203.0.113.10","server_port":1646}` +
		`]}`
	names := newTagNamer()
	frag := &Fragment{Nodes: []NodeMeta{}}
	added, skipped, err := buildSubscription(body, "test", "import", names, frag)
	if err != nil || added != 4 || skipped != 0 {
		t.Fatalf("added=%d skipped=%d err=%v", added, skipped, err)
	}
	byLabel := map[string]NodeMeta{}
	for _, n := range frag.Nodes {
		byLabel[n.Label] = n
	}
	cn, ok := byLabel["CN住宅-1（CN WARP·只作前置）"]
	if !ok || cn.Role != warpRoleFront || cn.Country != "CN" || !cn.Warp {
		t.Fatalf("CN node wrong: %+v labels=%v", cn, byLabel)
	}
	if !strings.HasPrefix(cn.Tag, "homeip-warp-cnfront-") {
		t.Fatalf("CN tag %q 应 homeip-warp-cnfront- 前缀（生成器排除进出口组）", cn.Tag)
	}
	jp, ok := byLabel["JP住宅-1（JP WARP·直连出口）"]
	if !ok || jp.Role != warpRoleExit || jp.Country != "JP" {
		t.Fatalf("JP node wrong: %+v", jp)
	}
	if strings.HasPrefix(jp.Tag, "homeip-warp-") {
		t.Fatalf("非 CN WARP tag %q 不应被生成器排除", jp.Tag)
	}
	unk, ok := byLabel["AmneziaWG-1（WARP·国家未知，未进自动组）"]
	if !ok || unk.Role != warpRoleUnknown || unk.Country != "" {
		t.Fatalf("unknown node wrong: %+v", unk)
	}
	if !strings.HasPrefix(unk.Tag, "homeip-warp-unknown-") {
		t.Fatalf("unknown tag %q 应 homeip-warp-unknown- 前缀", unk.Tag)
	}
	// 来源写清三类
	joined := strings.Join(frag.Sources, "\n")
	if !strings.Contains(joined, "WARP 分类：CN 前置 1 个") ||
		!strings.Contains(joined, "非 CN 直连出口 1 个") ||
		!strings.Contains(joined, "国家未知 1 个") {
		t.Fatalf("sources 缺 WARP 分类: %v", frag.Sources)
	}
	// UCI：CN 前置不写主节点段，非 CN/未知写且带 role
	desired := homeipDesiredSections(frag)
	if len(desired) != 3 {
		t.Fatalf("desired sections=%d, want 3（CN 前置不写）: %v", len(desired), desired)
	}
	for sec, opts := range desired {
		if opts["homeip_tag"] == cn.Tag {
			t.Fatalf("CN 前置进了 UCI 段 %s", sec)
		}
		if opts["homeip_tag"] == jp.Tag && opts["homeip_role"] != warpRoleExit {
			t.Fatalf("JP 段 role wrong: %v", opts)
		}
	}
	// 出口候选：只有 JP + 家宽落地
	cands := orderHomeipNodes(defaultConfig(), frag.Nodes)
	if len(cands) != 2 {
		t.Fatalf("exit candidates=%d, want 2: %+v", len(cands), cands)
	}
	for _, c := range cands {
		if c.Tag == cn.Tag || c.Tag == unk.Tag {
			t.Fatalf("前置/未知进了出口候选: %+v", c)
		}
	}
	// verify 选台永不选前置/未知
	cfg := defaultConfig()
	cfg.VerifyNode = cn.Tag
	if picked, ok := pickVerifyNode(cfg, frag); !ok || picked.Tag == cn.Tag || picked.Tag == unk.Tag {
		t.Fatalf("pickVerifyNode picked %+v ok=%v", picked, ok)
	}
}

func TestJudgeTCPExitWarp(t *testing.T) {
	// CN WARP 机房出口不算家宽通过
	chk := judgeTCPExit("104.28.230.173", "CN", "on", "PVG", "1.2.3.4", 100)
	if chk.OK || !strings.Contains(chk.Detail, "CN WARP 机房出口") {
		t.Fatalf("CN warp should fail: %+v", chk)
	}
	// 非 CN WARP 直连：通过但如实标注 WARP 出口
	chk = judgeTCPExit("104.28.1.1", "JP", "on", "NRT", "1.2.3.4", 100)
	if !chk.OK || !strings.Contains(chk.Detail, "WARP 直连出口") || !strings.Contains(chk.Detail, "不是住宅家宽") {
		t.Fatalf("JP warp should pass labelled: %+v", chk)
	}
	// 家宽 warp=off 正常通过
	chk = judgeTCPExit("219.100.37.244", "JP", "off", "NRT", "1.2.3.4", 3309)
	if !chk.OK {
		t.Fatalf("home exit should pass: %+v", chk)
	}
	// CN warp=off 仍失败
	if chk = judgeTCPExit("1.2.3.5", "CN", "off", "PVG", "1.2.3.4", 10); chk.OK {
		t.Fatalf("CN non-warp should fail: %+v", chk)
	}
	// 出口=直连失败
	if chk = judgeTCPExit("1.2.3.4", "JP", "off", "NRT", "1.2.3.4", 10); chk.OK {
		t.Fatalf("same as local should fail: %+v", chk)
	}
}

func TestBuiltinWarpFrontTag(t *testing.T) {
	for tag, want := range map[string]bool{
		"homeip-warp-front":             true,
		"homeip-warp-front-2":           true,
		"homeip-warp-cnfront-CN":        false,
		"homeip-warp-cnfront-1":         false,
		"homeip-warp-unknown-AmneziaWG": false,
		"homeip-import-JP":              false,
	} {
		if got := isBuiltinWarpFrontTag(tag); got != want {
			t.Errorf("isBuiltinWarpFrontTag(%q)=%v, want %v", tag, got, want)
		}
	}
	// warp_detour 只套内置前置，不套导入 CN 前置
	frag := &Fragment{Endpoints: []map[string]any{
		{"tag": "homeip-warp-front", "type": "warp"},
		{"tag": "homeip-warp-cnfront-CN", "type": "wireguard"},
	}}
	applyWarpDetour(frag, "node-a")
	if frag.Endpoints[0]["detour"] != "node-a" {
		t.Fatalf("builtin front detour not applied: %v", frag.Endpoints[0])
	}
	if _, has := frag.Endpoints[1]["detour"]; has {
		t.Fatalf("CN front 不应被 warp_detour 套层: %v", frag.Endpoints[1])
	}
	if !fragHasWarp(frag) {
		t.Fatal("fragHasWarp should see builtin front")
	}
	onlyCN := &Fragment{Endpoints: []map[string]any{{"tag": "homeip-warp-cnfront-CN", "type": "wireguard"}}}
	if fragHasWarp(onlyCN) {
		t.Fatal("只有 CN 前置时 fragHasWarp 应为 false（内置前置不在）")
	}
}

func TestCountryFromLabelExpanded(t *testing.T) {
	cases := map[string]string{
		"WARP-Tokyo-01": "JP", "warp-shanghai": "CN", "MASQUECN": "CN",
		"WARPJP": "JP", "node-HKG-2": "HK", "Seoul WARP": "KR",
		"warp-01": "", "AmneziaWG-1": "",
	}
	for in, want := range cases {
		if got := countryFromLabel(in); got != want {
			t.Errorf("countryFromLabel(%q)=%q want %q", in, got, want)
		}
	}
	obj := map[string]any{"type": "wireguard", "peers": []any{map[string]any{"endpoint": "jp.example.com:2408"}}, "private_key": "CNsecret"}
	if isWarp, cc, role := classifyWarpNode("WARP-1", "engage.cloudflareclient.com", obj); !isWarp || cc != "JP" || role != warpRoleExit {
		t.Fatalf("obj scan: %v %q %q", isWarp, cc, role)
	}
}
