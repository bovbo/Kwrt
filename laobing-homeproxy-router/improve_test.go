package main

import (
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"
)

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
	if !preScreenUsable(fmt.Errorf("HTTP 504 Timeout")) {
		t.Fatal("timeout must fall back to a real request")
	}
	if !preScreenUsable(fmt.Errorf("context deadline exceeded")) {
		t.Fatal("deadline must fall back to a real request")
	}
	if preScreenUsable(fmt.Errorf("authentication failed")) {
		t.Fatal("explicit authentication failures must remain excluded")
	}
}
func TestMemoryDegradeCap(t *testing.T) {
	cases := []struct{ max, avail, want int }{
		{13, 33, 0}, // RT-AC42U 正常可用，12 台家宽不被砍
		{13, 20, 0},
		{13, 19, 0}, // 手动台数优先，正常负载不砍
		{13, 12, 0},
		{13, 11, 6},
		{13, 7, 2},
		{3, 33, 0},
		{3, 11, 0},
		{3, 7, 2},
		{2, 5, 0},
		{13, 0, 0}, // 读不到内存不降级
		{0, 11, 6}, // 不限也要保命
		{0, 19, 0},
		{0, 33, 0},
	}
	for _, c := range cases {
		if got := memoryDegradeCap(c.max, c.avail); got != c.want {
			t.Errorf("memoryDegradeCap(%d,%d)=%d want %d", c.max, c.avail, got, c.want)
		}
	}
}

func TestIsAuthErrorStringPrecision(t *testing.T) {
	cases := []struct {
		input string
		want  bool
	}{
		{"OpenVPN endpoint: AUTH_FAILED", true},
		{"authentication failed", true},
		{"authentication error", true},
		{"HTTP/1.1 403 Forbidden", true},
		{"status=401", true},
		{"invalid credentials", true},
		{"用户名或密码错误", true},
		{"SSR auth_chain_a: network error", false},
		{"authoritative DNS returned an error", false},
		{"authentication handshake timeout", false},
		{"proxy node auth_chain_a: failed to connect", false},
		{"HTTP 4010 endpoint timeout", false},
		{"dial tcp 127.0.0.1:4030: connect failed", false},
		{"request to 127.0.0.1:403 failed", false},
	}
	for _, tc := range cases {
		if got := isAuthErrorString(tc.input); got != tc.want {
			t.Errorf("isAuthErrorString(%q) = %v, want %v", tc.input, got, tc.want)
		}
	}
}
