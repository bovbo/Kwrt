package main

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestNodeSection(t *testing.T) {
	if got := NodeSection("homeip-free-JP-1.2.3.4"); got != "homeip_free_JP_1_2_3_4" {
		t.Fatalf("got %q", got)
	}
	if got := NodeSection("homeip-panel-节点 A"); got != "homeip_panel____A" {
		t.Fatalf("got %q", got)
	}
	if got := NodeSection("homeip-"); got != "homeip_node" {
		t.Fatalf("got %q", got)
	}
}

const sampleShow = `homeproxy.config=homeproxy
homeproxy.config.main_node='homeip_free_old'
homeproxy.config.main_urltest_nodes='homeip_free_old'
homeproxy.config.main_urltest_nodes='homeproxy_user'
homeproxy.infra=homeproxy
homeproxy.infra.mixed_port='5330'
homeproxy.infra.tun_name='singtun0'
homeproxy.homeip_free_old=node
homeproxy.homeip_free_old.label='旧节点'
homeproxy.homeip_free_old.type='homeip'
homeproxy.homeip_free_old.homeip_tag='homeip-free-old'
homeproxy.node1=node
homeproxy.node1.type='vless'
`

func TestBuildHomeproxyUCIScript(t *testing.T) {
	cur := parseUCIShow(sampleShow)
	frag := &Fragment{Nodes: []NodeMeta{
		{Tag: "homeip-free-JP-1.2.3.4", Kind: "free", Label: "免费家宽 JP 1.2.3.4", Country: "JP", Server: "1.2.3.4", Port: 443},
	}}
	script := buildHomeproxyUCIScript(cur, frag)
	for _, want := range []string{
		"delete homeproxy.homeip_free_old",
		"del_list homeproxy.config.main_urltest_nodes='homeip_free_old'",
		"set homeproxy.config.main_node='urltest'",
		"set homeproxy.homeip_free_JP_1_2_3_4=node",
		"set homeproxy.homeip_free_JP_1_2_3_4.homeip_tag='homeip-free-JP-1.2.3.4'",
		"set homeproxy.homeip_free_JP_1_2_3_4.type='homeip'",
		"set homeproxy.homeip_free_JP_1_2_3_4.address='1.2.3.4'",
		"set homeproxy.homeip_free_JP_1_2_3_4.port='443'",
		"commit homeproxy",
	} {
		if !strings.Contains(script, want) {
			t.Errorf("script missing %q:\n%s", want, script)
		}
	}
	if strings.Contains(script, "homeproxy.node1") {
		t.Errorf("script must not touch non-homeip node:\n%s", script)
	}

	// 幂等：把期望字段写回后再生成，应无变化
	cur2 := parseUCIShow(sampleShow)
	cur2["config"].Opts["main_node"] = "urltest"
	cur2["config"].Opts["main_urltest_nodes"] = "homeproxy_user"
	delete(cur2, "homeip_free_old")
	cur2["homeip_free_JP_1_2_3_4"] = &uciSection{Type: "node", Opts: map[string]string{
		"type": "homeip", "label": "免费家宽 JP 1.2.3.4", "homeip_tag": "homeip-free-JP-1.2.3.4",
		"homeip_kind": "free", "country": "JP", "address": "1.2.3.4", "port": "443",
	}}
	if s := buildHomeproxyUCIScript(cur2, frag); s != "" {
		t.Fatalf("expected no change, got:\n%s", s)
	}
}

func TestHomeipDesiredSectionsDuplicateSuffix(t *testing.T) {
	frag := &Fragment{Nodes: []NodeMeta{
		{Tag: "homeip-free-JP-1.2.3.4", Kind: "free", Label: "a"},
		{Tag: "homeip-free-JP-1_2_3_4", Kind: "free", Label: "b"},
		{Tag: "homeip-free-JP-1-2-3-4", Kind: "free", Label: "c"},
	}}
	got := homeipDesiredSections(frag)
	for _, want := range []string{"homeip_free_JP_1_2_3_4", "homeip_free_JP_1_2_3_4_2", "homeip_free_JP_1_2_3_4_3"} {
		if got[want] == nil {
			t.Fatalf("missing section %q, got %v", want, got)
		}
	}
}

func TestHomeproxyPatchInstalled(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "generate_client.uc")
	old := homeproxyScriptPath
	homeproxyScriptPath = p
	defer func() { homeproxyScriptPath = old }()

	if err := os.WriteFile(p, []byte("function generate() {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := homeproxyPatchInstalled(); err == nil {
		t.Fatal("unpatched script must be rejected")
	}
	if err := os.WriteFile(p, []byte("function homeip_merge() {}\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := homeproxyPatchInstalled(); err != nil {
		t.Fatalf("patched script rejected: %v", err)
	}
	homeproxyScriptPath = filepath.Join(dir, "missing.uc")
	if err := homeproxyPatchInstalled(); err == nil {
		t.Fatal("missing script must be rejected")
	}
}

func TestParseHomeproxyInfo(t *testing.T) {
	info := parseHomeproxyInfo(sampleShow)
	if info.MainNode != "homeip_free_old" {
		t.Fatalf("main node %q", info.MainNode)
	}
	if len(info.URLTestNodes) != 2 || info.URLTestNodes[1] != "homeproxy_user" {
		t.Fatalf("urltest nodes %v", info.URLTestNodes)
	}
	if info.MixedPort != 5330 || info.checkPort() != 5339 || info.clashPort() != 9097 {
		t.Fatalf("ports: %+v", info)
	}
}

func TestBuildDNSQueryA(t *testing.T) {
	q, txid, err := buildDNSQueryA("example.com")
	if err != nil {
		t.Fatal(err)
	}
	if binary.BigEndian.Uint16(q[:2]) != txid || len(q) < 20 {
		t.Fatalf("bad query txid/len: %v", q)
	}
	if q[12] != 7 || string(q[13:20]) != "example" {
		t.Fatalf("bad qname: %v", q)
	}
}
