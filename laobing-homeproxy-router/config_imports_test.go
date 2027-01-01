package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestSubscriptionBackupRestoresAfterUCICleared(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(dir, "homeip")
	// 模拟页面保存后 subscription_urls 被清
	os.WriteFile(cfgPath, []byte("config homeip 'main'\n\toption enabled '1'\n"), 0o600)
	backup := filepath.Join(dir, "imports.txt")
	os.WriteFile(backup, []byte("https://example.com/sub?token=x\nhttps://example.com/sub?token=x\n"), 0o600)
	old := importsBackupPath
	importsBackupPath = backup
	defer func() { importsBackupPath = old }()
	cfg, err := loadConfig(cfgPath)
	if err != nil {
		t.Fatal(err)
	}
	if len(cfg.SubscriptionURLs) != 1 {
		t.Fatalf("订阅应从备份恢复 1 条，实际 %v", cfg.SubscriptionURLs)
	}
}

func TestPurityCacheRoundTrip(t *testing.T) {
	old := purityCacheFile
	purityCacheFile = filepath.Join(t.TempDir(), "purity.json")
	defer func() { purityCacheFile = old }()
	cfg := defaultConfig()
	cfg.TmpDir = t.TempDir()
	savePurityCache(cfg, map[string]purityInfo{"1.2.3.4": {Clean: 90, CleanKnown: true, Residential: true, ResidentialKnown: true}})
	m := loadPurityCache(cfg)
	if m["1.2.3.4"].Clean != 90 || !m["1.2.3.4"].Residential {
		t.Fatalf("缓存往返失败 %+v", m)
	}
}
