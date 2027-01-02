package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func stableNode(ip, cc string, upDays float64, clean int, speedMbps int64) FreeNode {
	return FreeNode{IP: ip, CountryShort: cc, Port: 995, Speed: speedMbps * 1_000_000,
		UptimeMs: int64(upDays * 86400000), Clean: clean, CleanKnown: true,
		ResidentialKnown: true, Residential: clean >= 50}
}

func TestStableScoreAndDefaults(t *testing.T) {
	cfg := defaultConfig()
	if cfg.SelectStableMode != "add" || cfg.SelectMinUpDays != 2 || cfg.SelectMinClean != 50 || cfg.SelectPer24 != 2 || cfg.SelectMaxRisk != -1 {
		t.Fatalf("select defaults (lee migration): %+v", cfg)
	}
	// 筑波官方台形态：运行64天、纯净40、速度612Mbps -> 时长封顶30天
	tsukuba := stableNode("219.100.37.85", "JP", 64, 40, 612)
	want := 45.0 + 35*0.4 + 20.0
	if got := stableScore(tsukuba); got < want-0.01 || got > want+0.01 {
		t.Fatalf("stableScore=%v want %v", got, want)
	}
	// 在线人数>150 扣分
	busy := stableNode("1.1.1.1", "JP", 30, 100, 500)
	busy.Sessions = 250
	if stableScore(busy) != 95 {
		t.Fatalf("sessions penalty: %v want 95", stableScore(busy))
	}
	if stableQuota(12) != 6 || stableQuota(11) != 6 || stableQuota(1) != 1 {
		t.Fatalf("quota wrong")
	}
}

func TestSelectAddStableFirstHalf(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	var nodes []FreeNode
	// 6 台稳定台：运行10天纯净60速度100（纯净档位一般）
	for i := 0; i < 6; i++ {
		nodes = append(nodes, stableNode("10.0."+string(rune('1'+i))+".1", "JP", 10, 60, 100))
	}
	// 6 台纯净100但只运行2小时的新台：竞争序靠前，稳定榜进不去
	for i := 0; i < 6; i++ {
		nodes = append(nodes, stableNode("20.0."+string(rune('1'+i))+".1", "KR", 0.08, 100, 300))
	}
	ordered := selectFreeNodes(nodes, cfg, 12)
	if len(ordered) != 12 {
		t.Fatalf("ordered=%d want 12", len(ordered))
	}
	for i := 0; i < 6; i++ {
		if !strings.HasPrefix(ordered[i].IP, "10.0.") {
			t.Fatalf("add mode first half must be stable nodes, [%d]=%s", i, ordered[i].IP)
		}
	}
	for i := 6; i < 12; i++ {
		if !strings.HasPrefix(ordered[i].IP, "20.0.") {
			t.Fatalf("add mode second half must fill by purity/speed, [%d]=%s", i, ordered[i].IP)
		}
	}
}

func TestSelectMinCleanBlocksTsukuba(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	nodes := []FreeNode{
		stableNode("219.100.37.85", "JP", 64, 40, 612), // 极稳但纯净40
		stableNode("1.2.3.4", "JP", 5, 60, 100),
	}
	cands := stableCandidates(nodes, cfg, map[string]bool{}, 1)
	if len(cands) != 1 || cands[0].IP != "1.2.3.4" {
		t.Fatalf("minclean=50 must block clean40 node: %v", cands)
	}
	cfg.SelectMinClean = 0
	cands = stableCandidates(nodes, cfg, map[string]bool{}, 2)
	if len(cands) != 2 || cands[0].IP != "219.100.37.85" {
		t.Fatalf("minclean=0 must allow tsukuba first: %v", cands)
	}
}

func TestSelectRelaxUptimeAndPer24(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	// 没有运行>=2天的台：放宽到1天再到不限，仍能选
	nodes := []FreeNode{
		stableNode("1.1.1.1", "JP", 0.5, 90, 100),
		stableNode("2.2.2.2", "JP", 0.2, 90, 100),
	}
	cands := stableCandidates(nodes, cfg, map[string]bool{}, 2)
	if len(cands) != 2 || cands[0].IP != "1.1.1.1" {
		t.Fatalf("uptime relax failed: %v", cands)
	}
	// per24=2：同网段第3台不进稳定名额
	same := []FreeNode{
		stableNode("3.3.3.1", "JP", 20, 90, 100),
		stableNode("3.3.3.2", "JP", 19, 90, 100),
		stableNode("3.3.3.3", "JP", 18, 90, 100),
		stableNode("4.4.4.4", "JP", 5, 90, 100),
	}
	picked, _ := takeStable(stableCandidates(same, cfg, map[string]bool{}, 3), 3, cfg.SelectPer24)
	if len(picked) != 3 || picked[2].IP != "4.4.4.4" {
		t.Fatalf("per24 cap failed: %v", picked)
	}
}

func TestSelectOnlyAndOff(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	nodes := []FreeNode{
		stableNode("1.1.1.1", "JP", 10, 60, 100),
		stableNode("2.2.2.2", "KR", 0.08, 100, 300), // 新台纯净100
	}
	cfg.SelectStableMode = "only"
	ordered := selectFreeNodes(nodes, cfg, 12)
	if len(ordered) != 1 || ordered[0].IP != "1.1.1.1" {
		t.Fatalf("only mode must not fill with non-stable: %v", ordered)
	}
	cfg.SelectStableMode = "off"
	ordered = selectFreeNodes(nodes, cfg, 12)
	if len(ordered) != 2 || ordered[0].IP != "2.2.2.2" {
		t.Fatalf("off mode purity first: %v", ordered)
	}
}

func TestSelectCountryRiskCleanOnly(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	cfg.SelectStableMode = "off"
	cfg.SelectCountries = "KR"
	nodes := []FreeNode{
		stableNode("1.1.1.1", "JP", 10, 100, 500),
		stableNode("2.2.2.2", "KR", 10, 60, 100),
	}
	if ordered := selectFreeNodes(nodes, cfg, 12); ordered[0].IP != "2.2.2.2" || len(ordered) != 2 {
		t.Fatalf("country preference + fill: %v", ordered)
	}
	cfg.SelectCountries = ""
	cfg.SelectMaxRisk = 0 // 只要纯净100
	if ordered := selectFreeNodes(nodes, cfg, 12); ordered[0].IP != "1.1.1.1" {
		t.Fatalf("maxrisk=0: %v", ordered)
	}
	cfg.SelectMaxRisk = -1
	cfg.SelectCleanOnly = true
	dirty := stableNode("3.3.3.3", "JP", 10, 40, 500)
	if ordered := selectFreeNodes(append(nodes, dirty), cfg, 12); ordered[len(ordered)-1].IP != "3.3.3.3" {
		t.Fatalf("clean only preference: %v", ordered)
	}
}

func TestSelectBlacklistSinks(t *testing.T) {
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	prof := NodeHealthProfile{Nodes: map[string]NodeHealthRecord{
		"homeip-free-JP-1.1.1.1": {AuthFailed: true, AuthAt: time.Now().Format(time.RFC3339)},
	}}
	if err := writeJSONAtomic(cfg.HealthPath(), prof); err != nil {
		t.Fatal(err)
	}
	nodes := []FreeNode{
		stableNode("1.1.1.1", "JP", 20, 100, 500),
		stableNode("2.2.2.2", "JP", 10, 60, 100),
	}
	ordered := selectFreeNodes(nodes, cfg, 12)
	if ordered[0].IP != "2.2.2.2" || ordered[len(ordered)-1].IP != "1.1.1.1" {
		t.Fatalf("blacklisted must sink: %v", ordered)
	}
}

func TestSelectConfigParse(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "homeip")
	err := os.WriteFile(p, []byte("config homeip 'main'\n\toption select_stable_mode 'only'\n\toption select_min_up_days '5'\n\toption select_min_clean '80'\n\toption select_per24 '1'\n\toption select_countries 'jp,kr'\n\toption select_max_risk '30'\n\toption select_clean_only '1'\n"), 0o600)
	if err != nil {
		t.Fatal(err)
	}
	cfg, err := loadConfig(p)
	if err != nil {
		t.Fatal(err)
	}
	if cfg.SelectStableMode != "only" || cfg.SelectMinUpDays != 5 || cfg.SelectMinClean != 80 ||
		cfg.SelectPer24 != 1 || cfg.SelectCountries != "JP,KR" || cfg.SelectMaxRisk != 30 || !cfg.SelectCleanOnly {
		t.Fatalf("select config parse: %+v", cfg)
	}
	// 空 max_risk = 不限
	if err := os.WriteFile(p, []byte("config homeip 'main'\n\toption select_max_risk ''\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, _ = loadConfig(p)
	if cfg.SelectMaxRisk != -1 {
		t.Fatalf("empty max_risk must be unlimited: %d", cfg.SelectMaxRisk)
	}
}
