package main

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// 验活只标注不删台：refresh 单轮，无补位函数
// 慢订阅并行拉：两条各 400ms，并行总时长应明显小于串行 800ms
func TestFetchRefreshInputsParallelSubs(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(400 * time.Millisecond)
		_, _ = w.Write([]byte("vless://x@example.com:443#n"))
	}))
	defer srv.Close()
	cfg := defaultConfig()
	cfg.IncludeFree = false
	cfg.PairingURL = ""
	cfg.SubscriptionURLs = []string{srv.URL, srv.URL}
	timing := &refreshTiming{start: time.Now()}
	start := time.Now()
	in := fetchRefreshInputs(cfg, "", timing)
	elapsed := time.Since(start)
	if len(in.subs) != 2 {
		t.Fatalf("subs=%d", len(in.subs))
	}
	for _, s := range in.subs {
		if s.err != nil || s.body == "" {
			t.Fatalf("sub err=%v body=%q", s.err, s.body)
		}
	}
	if elapsed > 700*time.Millisecond {
		t.Fatalf("订阅未并行：%v", elapsed)
	}
	if !strings.Contains(timing.summary(), "订阅") {
		t.Fatalf("耗时来源缺订阅段：%s", timing.summary())
	}
}

// detour 失败冷却 roundtrip
func TestDetourCooldown(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	if _, ok := loadDetourCooldown(cfg); ok {
		t.Fatal("无冷却文件不应命中")
	}
	saveDetourCooldown(cfg, "FI-Hetzner_Online", "自动回退失败：HTTP 503")
	cd, ok := loadDetourCooldown(cfg)
	if !ok || cd.Tag != "FI-Hetzner_Online" {
		t.Fatalf("冷却未生效：%+v %v", cd, ok)
	}
}
