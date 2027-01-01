package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"testing"
)

// 订阅拉取失败必须保留上次导入节点，绝不清空（真机 fix10 只剩免费台）。
func TestRefreshKeepsImportsWhenSubscriptionFails(t *testing.T) {
	dir := t.TempDir()
	oldCache := profileCachePath
	profileCachePath = filepath.Join(dir, "profile-cache.json")
	defer func() { profileCachePath = oldCache }()

	cfg := defaultConfig()
	cfg.TmpDir = dir
	cfg.IncludeFree = false
	cfg.HomeproxyUCI = false
	cfg.HomeproxyReload = false
	cfg.MaxTunnels = 13

	prev := Fragment{
		Nodes: []NodeMeta{
			{Tag: "homeip-import-a", Kind: "import", Label: "A"},
			{Tag: "homeip-import-b", Kind: "import", Label: "B"},
			{Tag: "homeip-free-JP-1.1.1.1", Kind: "free", Label: "free"},
		},
		Outbounds: []map[string]any{
			{"tag": "homeip-import-a", "type": "vless", "detour": "homeip-import-front"},
			{"tag": "homeip-import-front", "type": "socks"},
			{"tag": "homeip-import-b", "type": "trojan"},
		},
		Endpoints: []map[string]any{
			{"tag": "homeip-free-JP-1.1.1.1", "type": "openvpn-client"},
		},
	}
	b, _ := json.Marshal(prev)
	if err := os.WriteFile(cfg.FragmentPath(), b, 0o600); err != nil {
		t.Fatal(err)
	}

	in := &refreshInputs{subs: []subBody{
		{url: "https://example.com/sub", kind: "import", err: fmt.Errorf("订阅拉取失败")},
	}}
	frag, err := refreshOnce(cfg, "", nil, in)
	if err == nil {
		t.Fatal("订阅失败应返回部分失败错误")
	}
	if len(frag.Nodes) != 2 {
		t.Fatalf("导入节点应保留 2 个，实际 %d: %+v", len(frag.Nodes), frag.Nodes)
	}
	tags := map[string]bool{}
	for _, ob := range frag.Outbounds {
		tags[ob["tag"].(string)] = true
	}
	if !tags["homeip-import-a"] || !tags["homeip-import-b"] || !tags["homeip-import-front"] {
		t.Fatalf("outbound 及 detour 依赖应一并保留: %v", tags)
	}
	if len(frag.Endpoints) != 0 {
		t.Fatalf("免费台 endpoint 不应带回: %v", frag.Endpoints)
	}
}

// 纯净度缓存合并保存：新表无分不得冲掉旧缓存的好分。
func TestPurityCacheMergeKeepsOldClean(t *testing.T) {
	old := purityCacheFile
	purityCacheFile = filepath.Join(t.TempDir(), "purity.json")
	defer func() { purityCacheFile = old }()
	cfg := defaultConfig()
	savePurityCache(cfg, map[string]purityInfo{
		"1.2.3.4": {Clean: 100, CleanKnown: true, Residential: true, ResidentialKnown: true},
	})
	// 下一次拉到的表只有 SSTP 状态、无纯净分
	savePurityCache(cfg, map[string]purityInfo{
		"1.2.3.4": {SSTPOK: true},
		"5.6.7.8": {Clean: 55, CleanKnown: true},
	})
	m := loadPurityCache(cfg)
	if m["1.2.3.4"].Clean != 100 || !m["1.2.3.4"].CleanKnown || !m["1.2.3.4"].SSTPOK {
		t.Fatalf("旧纯净分被冲掉: %+v", m["1.2.3.4"])
	}
	if m["5.6.7.8"].Clean != 55 {
		t.Fatalf("新条目没存入: %+v", m)
	}
	// 空表不覆盖
	savePurityCache(cfg, map[string]purityInfo{})
	if len(loadPurityCache(cfg)) != 2 {
		t.Fatal("空表覆盖了缓存")
	}
}

func TestIsClash503(t *testing.T) {
	if !isClash503(fmt.Errorf("HTTP 503 {\"message\":\"An error occurred in the delay test\"}")) {
		t.Fatal("503 应识别")
	}
	if isClash503(fmt.Errorf("HTTP 404 not found")) || isClash503(nil) {
		t.Fatal("非 503 不应识别")
	}
}
