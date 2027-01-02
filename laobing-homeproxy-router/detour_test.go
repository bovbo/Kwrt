package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHomeproxyDetourCandidates(t *testing.T) {
	out := `homeproxy.config=homeproxy
homeproxy.grp=group
homeproxy.grp.label='my-group'
homeproxy.n1=node
homeproxy.n1.label='FI-Hetzner_Online'
homeproxy.n1.type='hysteria2'
homeproxy.n2=node
homeproxy.n2.type='vless'
homeproxy.homeip_free_JP_1=node
homeproxy.homeip_free_JP_1.label='免费家宽 JP 1.2.3.4'
homeproxy.homeip_free_JP_1.type='homeip'
homeproxy.homeip_free_JP_1.homeip_tag='homeip-free-JP-1.2.3.4'
homeproxy.homeip_warp=node
homeproxy.homeip_warp.label='homeip-warp-front'
`
	got := homeproxyDetourCandidates(out)
	if len(got) != 2 || got[0] != "FI-Hetzner_Online" || got[1] != "n2" {
		t.Fatalf("candidates=%v, want [FI-Hetzner_Online n2]", got)
	}
}

func TestResolveWarpDetour(t *testing.T) {
	uci := `homeproxy.config=homeproxy
homeproxy.a=node
homeproxy.a.label='FI-Hetzner_Online'
homeproxy.b=node
homeproxy.b.label='node-b'
homeproxy.c=node
homeproxy.c.label='node-c'
homeproxy.homeip_x=node
homeproxy.homeip_x.label='homeip-free-JP-1.2.3.4'
homeproxy.homeip_x.type='homeip'
`
	mkProxies := func() map[string]clashProxyInfo {
		p := map[string]clashProxyInfo{}
		p["FI-Hetzner_Online"] = clashProxyInfo{Type: "Hysteria2", History: []struct {
			Delay int    `json:"delay"`
			Error string `json:"error"`
		}{{Delay: 120}}}
		p["node-b"] = clashProxyInfo{Type: "VLESS", History: []struct {
			Delay int    `json:"delay"`
			Error string `json:"error"`
		}{{Delay: 80}}}
		p["node-c"] = clashProxyInfo{Type: "VLESS"}
		p["main-out"] = clashProxyInfo{Type: "URLTest", All: []string{"node-b", "homeip-out"}}
		p["homeip-out"] = clashProxyInfo{Type: "Selector", All: []string{"homeip-auto-out"}}
		return p
	}
	// 1. 配置值存在且可达：保持配置值
	cfg := Config{WarpDetour: "FI-Hetzner_Online", WarpDetourAuto: true}
	probe := func(tag string) (int, error) {
		if tag == "node-c" {
			return 0, fmt.Errorf("timeout")
		}
		return 90, nil
	}
	if got, _ := resolveWarpDetour(cfg, uci, mkProxies(), probe, ""); got != "FI-Hetzner_Online" {
		t.Fatalf("configured reachable: got %q", got)
	}

	// 2. 订阅刷新改了标签：配置值不存在，自动选可达节点（跳过探测失败的 node-c）
	cfg.WarpDetour = "FI-Hetzner_Online-renamed"
	if got, note := resolveWarpDetour(cfg, uci, mkProxies(), probe, ""); got != "node-b" {
		t.Fatalf("renamed label fallback: got %q (%s), want node-b", got, note)
	}

	// 3. 配置值存在但探测超时：自动换到可达节点
	cfg.WarpDetour = "FI-Hetzner_Online"
	badProbe := func(tag string) (int, error) {
		if tag == "FI-Hetzner_Online" {
			return 0, fmt.Errorf("timeout")
		}
		return 70, nil
	}
	if got, _ := resolveWarpDetour(cfg, uci, mkProxies(), badProbe, ""); got != "node-b" {
		t.Fatalf("dead configured detour: got %q, want node-b", got)
	}

	// 4. 关闭自动回退：找不到也保留配置值（不擅自切换）
	cfg.WarpDetourAuto = false
	cfg.WarpDetour = "gone"
	if got, _ := resolveWarpDetour(cfg, uci, mkProxies(), probe, ""); got != "gone" {
		t.Fatalf("auto off: got %q, want gone", got)
	}

	// 5. 关闭自动回退且配置为空：不设置 detour（直连）
	cfg.WarpDetour = ""
	if got, _ := resolveWarpDetour(cfg, uci, mkProxies(), probe, ""); got != "" {
		t.Fatalf("auto off, empty: got %q, want empty", got)
	}

	// 6. Clash API 不可用（probe=nil, proxies=nil）：按 UCI 候选 + 上次值保守选择
	cfg.WarpDetourAuto = true
	cfg.WarpDetour = ""
	if got, _ := resolveWarpDetour(cfg, uci, nil, nil, "node-c"); got != "node-c" {
		t.Fatalf("no clash api: got %q, want prev node-c", got)
	}

	// 7. 绝不把 homeip 节点或含 homeip 成员的分组当 detour
	cfg.WarpDetour = "homeip-out"
	noC := mkProxies()
	delete(noC, "node-b")
	if got, note := resolveWarpDetour(cfg, uci, noC, func(tag string) (int, error) { return 0, fmt.Errorf("fail") }, ""); got == "homeip-out" || got == "main-out" {
		t.Fatalf("loop risk chosen: %q (%s)", got, note)
	}
}

func TestProbeAnyURLFallback(t *testing.T) {
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		switch r.URL.Path {
		case "/forbidden":
			w.WriteHeader(http.StatusForbidden)
		case "/ok":
			w.WriteHeader(http.StatusNoContent)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()
	client := srv.Client()
	if err := probeAnyURL(client, srv.URL+"/forbidden", srv.URL+"/ok"); err != nil {
		t.Fatalf("fallback URL should pass: %v", err)
	}
	if calls != 2 {
		t.Fatalf("calls=%d, want 2", calls)
	}
	if err := probeAnyURL(client, srv.URL+"/forbidden"); err == nil {
		t.Fatal("403 must fail when no fallback passes")
	}
	// 预热记住胜出 URL，计时只测它
	winner, err := probeAnyURLWinner(client, 0, srv.URL+"/forbidden", srv.URL+"/ok")
	if err != nil || winner != srv.URL+"/ok" {
		t.Fatalf("winner=%q err=%v, want %q", winner, err, srv.URL+"/ok")
	}
}

func TestResolveWarpDetourPreferFast(t *testing.T) {
	uci := `homeproxy.config=homeproxy
homeproxy.a=node
homeproxy.a.label='FI-Hetzner_Online'
homeproxy.a.type='hysteria2'
homeproxy.b=node
homeproxy.b.label='node-b'
homeproxy.b.type='hysteria2'
homeproxy.c=node
homeproxy.c.label='node-c'
homeproxy.c.type='hysteria2'
`
	hist := func(d int) []struct {
		Delay int    `json:"delay"`
		Error string `json:"error"`
	} {
		return []struct {
			Delay int    `json:"delay"`
			Error string `json:"error"`
		}{{Delay: d}}
	}
	proxies := map[string]clashProxyInfo{
		"FI-Hetzner_Online": {Type: "Hysteria2", History: hist(320)},
		"node-b":            {Type: "Hysteria2", History: hist(80)},
		"node-c":            {Type: "Hysteria2"},
	}
	probe := func(tag string) (int, error) {
		switch tag {
		case "FI-Hetzner_Online":
			return 400, nil
		case "node-b":
			return 90, nil
		}
		return 0, fmt.Errorf("timeout")
	}
	// 配置台可达但明显慢：改选更快的
	cfg := Config{WarpDetour: "FI-Hetzner_Online", WarpDetourAuto: true, WarpDetourPreferFast: true}
	if got, note := resolveWarpDetour(cfg, uci, proxies, probe, ""); got != "node-b" {
		t.Fatalf("prefer fast: got %q (%s), want node-b", got, note)
	}
	// 关 prefer_fast：配置台可达就一直用
	cfg.WarpDetourPreferFast = false
	if got, _ := resolveWarpDetour(cfg, uci, proxies, probe, ""); got != "FI-Hetzner_Online" {
		t.Fatalf("prefer fast off: got %q, want FI-Hetzner_Online", got)
	}
	// 候选只快一点点（400->300，不到一半）：不换，防抖
	cfg.WarpDetourPreferFast = true
	slightly := func(tag string) (int, error) {
		if tag == "node-b" {
			return 300, nil
		}
		return probe(tag)
	}
	if got, _ := resolveWarpDetour(cfg, uci, proxies, slightly, ""); got != "FI-Hetzner_Online" {
		t.Fatalf("slightly faster must not switch: got %q", got)
	}
	// 当前生效台明显快于配置台：不被慢配置抢回
	if got, _ := resolveWarpDetour(cfg, uci, proxies, probe, "node-b"); got != "node-b" {
		t.Fatalf("prev faster: got %q, want node-b", got)
	}
	// 配置为空、当前台慢：同样改选更快的
	cfg.WarpDetour = ""
	if got, _ := resolveWarpDetour(cfg, uci, proxies, probe, "FI-Hetzner_Online"); got != "node-b" {
		t.Fatalf("prev slow: got %q, want node-b", got)
	}
	// 实测计划里 resolve 选中的排第一，慢配置只作兜底
	cfg.WarpDetour = "FI-Hetzner_Online"
	plan := warpDetourPlan(cfg, uci, proxies, "FI-Hetzner_Online", "", "node-b")
	if len(plan) == 0 || plan[0] != "node-b" {
		t.Fatalf("plan=%v, want node-b first", plan)
	}
}

func TestProbeCandidatesNilProbe(t *testing.T) {
	r, e, passed := probeCandidates(nil, []string{"a", "b"}, 4)
	if len(r) != 0 || len(e) != 0 || len(passed) != 0 {
		t.Fatalf("nil probe should return empty, got %v %v %v", r, e, passed)
	}
}
