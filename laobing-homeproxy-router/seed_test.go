package main

import (
	"context"
	"strings"
	"testing"
)

func TestSeedFallbackWhenOnlineFails(t *testing.T) {
	oldSrc := vpngateSources
	defer func() { vpngateSources = oldSrc }()
	vpngateSources = []string{"https://127.0.0.1:1/vpngate.csv"}
	body, src, err := fetchVPNGateCSV(context.Background(), "")
	if err != nil {
		t.Fatalf("seed fallback failed: %v", err)
	}
	if !strings.Contains(src, "内置清单快照 "+seedSnapshotDate) {
		t.Fatalf("src = %q", src)
	}
	nodes, err := parseVPNGateCSV(body)
	if err != nil || len(nodes) < 10 {
		t.Fatalf("seed nodes = %d err=%v", len(nodes), err)
	}
}
