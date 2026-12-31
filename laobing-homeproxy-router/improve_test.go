package main

import (
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"
)

func TestMemoryPressureTunnelLimit(t *testing.T) {
	cases := []struct {
		avail, configured int
		wantLimit         int
		wantDegraded      bool
	}{
		{40, 13, 12, true},
		{40, 0, 12, true},
		{40, 3, 3, false},
		{48, 13, 13, false},
		{100, 13, 13, false},
		{0, 13, 13, false},
	}
	for _, c := range cases {
		got, degraded := memoryPressureTunnelLimit(c.avail, c.configured)
		if got != c.wantLimit || degraded != c.wantDegraded {
			t.Fatalf("avail=%d configured=%d: got (%d,%v), want (%d,%v)",
				c.avail, c.configured, got, degraded, c.wantLimit, c.wantDegraded)
		}
	}
}

func TestMemoryPressureCapKeepsNodesConsistent(t *testing.T) {
	frag := &Fragment{}
	frag.Endpoints = append(frag.Endpoints, warpEndpoint("homeip-warp-front"))
	for i := 0; i < 12; i++ {
		tag := fmt.Sprintf("homeip-free-JP-1.2.3.%d", i+1)
		frag.Endpoints = append(frag.Endpoints, map[string]any{
			"type": "openvpn-client", "tag": tag, "detour": "homeip-warp-front",
		})
		frag.Nodes = append(frag.Nodes, NodeMeta{Tag: tag, Kind: "free"})
	}
	limit, degraded := memoryPressureTunnelLimit(40, 13)
	if !degraded || limit != 12 {
		t.Fatalf("limit=%d degraded=%v", limit, degraded)
	}
	capFragmentTunnels(frag, limit)
	if len(frag.Endpoints) != 12 {
		t.Fatalf("endpoints=%d, want 12", len(frag.Endpoints))
	}
	if len(frag.Nodes) != 11 {
		t.Fatalf("nodes=%d, want 11 (WARP + 11 free)", len(frag.Nodes))
	}
	// 每个保留节点都必须对应保留的隧道标签
	kept := map[string]bool{}
	for _, ep := range frag.Endpoints {
		kept[tunnelTag(ep)] = true
	}
	for _, n := range frag.Nodes {
		if !kept[n.Tag] {
			t.Fatalf("node %s has no kept tunnel", n.Tag)
		}
	}
}

func TestDetourCandidatePriorityPurityFirst(t *testing.T) {
	dir := t.TempDir()
	cfg := Config{TmpDir: dir}
	p := NodeHealthProfile{Nodes: map[string]NodeHealthRecord{
		"fast-dirty": {Tag: "fast-dirty", OK: true, DelayMs: 50, PurityTier: 1},
		"slow-clean": {Tag: "slow-clean", OK: true, DelayMs: 800, PurityTier: 4},
	}}
	b, _ := json.Marshal(p)
	if err := os.WriteFile(cfg.HealthPath(), b, 0o600); err != nil {
		t.Fatal(err)
	}
	hp := loadHealthProfile(cfg)
	if detourCandidatePriority(hp, "slow-clean") <= detourCandidatePriority(hp, "fast-dirty") {
		t.Fatal("higher purity candidate must rank first")
	}
}

func TestAuthFailureFromHiddifyLog(t *testing.T) {
	f, err := os.CreateTemp(t.TempDir(), "hiddify-*.log")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	line := fmt.Sprintf("+0800 %s DEBUG endpoint/openvpn-client[bad-node]: session failed; retrying in 1s: authentication failed\n",
		time.Now().Format("2006-01-02 15:04:05"))
	if _, err := f.WriteString(line); err != nil {
		t.Fatal(err)
	}
	old := hiddifyLogPath
	hiddifyLogPath = f.Name()
	defer func() { hiddifyLogPath = old }()
	if !authFailureInHiddifyLog("bad-node") {
		t.Fatal("auth failure line for bad-node not detected")
	}
	if authFailureInHiddifyLog("other-node") {
		t.Fatal("auth failure must match node tag")
	}
}

func TestPreScreenUsable(t *testing.T) {
	if !preScreenUsable(nil) {
		t.Fatal("nil error must be usable")
	}
	if !preScreenUsable(fmt.Errorf("HTTP 404 resource not found")) {
		t.Fatal("404 must fall back to real test")
	}
	if preScreenUsable(fmt.Errorf("HTTP 504 Timeout")) {
		t.Fatal("timeout must skip")
	}
}
