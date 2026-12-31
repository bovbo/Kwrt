package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"
)

// DelayResult 是一台 homeip 节点的真实延时测速结果。
// 测速方法：把 homeip-out 选到这台节点，再经 homeip-check-in 入站发一次真实
// HTTP 请求，请求会穿过 WARP + OpenVPN/订阅节点，所以延迟包含整条家宽链路。
type DelayResult struct {
	Tag     string `json:"tag"`
	Label   string `json:"label"`
	Kind    string `json:"kind"`
	Country string `json:"country,omitempty"`
	DelayMs int    `json:"delay_ms"`
	OK      bool   `json:"ok"`
	Error   string `json:"error,omitempty"`
}

// SpeedStatus 是最近一次测速调度结果，写入 /var/run/homeip/speed.json。
type SpeedStatus struct {
	At         string        `json:"at"`
	URL        string        `json:"url"`
	Node       string        `json:"node,omitempty"`
	SwitchedTo string        `json:"switched_to,omitempty"`
	Best       string        `json:"best,omitempty"`
	Results    []DelayResult `json:"results"`
	Error      string        `json:"error,omitempty"`
}

// speedtestFallbackURLs 是主测速 URL 失败后的备用目标（返回 2xx/3xx 即通）。
// cp.cloudflare.com 偶尔对某些家宽出口返回 403，换 gstatic/1.1.1.1 trace 再测。
var speedtestFallbackURLs = []string{
	"https://www.gstatic.com/generate_204",
	"https://1.1.1.1/cdn-cgi/trace",
}

// probeAnyURL 依次请求主 URL 与备用 URL，任一成功即通过；返回最后一条错误。
func probeAnyURL(client *http.Client, urls ...string) error {
	var lastErr error
	seen := map[string]bool{}
	for _, u := range urls {
		if u == "" || seen[u] {
			continue
		}
		seen[u] = true
		if err := probeURL(client, u); err == nil {
			return nil
		} else {
			lastErr = err
		}
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("没有测速目标")
	}
	return lastErr
}

func probeURL(client *http.Client, u string) error {
	req, err := http.NewRequest(http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "LaobingHomeIP-Router/"+version)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	resp.Body.Close()
	if resp.StatusCode >= 400 {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return nil
}

// runSpeedtest 逐台经真实节点测速，选出最快可用节点：
//   - 把 homeip-out（select 组）切到最快节点，供 homeip-check-in / 后续请求使用；
//   - auto_switch 开启且 HomeProxy 主节点当前就是 homeip 节点时，把主节点切到最快那台。
//
// 串行测速，避免同时在 256MB 内存的路由器上拉起多条 WARP+OpenVPN 连接。
func runSpeedtest(cfg Config) (*SpeedStatus, error) {
	frag := &Fragment{}
	if b, err := os.ReadFile(cfg.FragmentPath()); err != nil {
		return nil, fmt.Errorf("读取节点片段失败（先刷新节点）: %v", err)
	} else if err := json.Unmarshal(b, frag); err != nil {
		return nil, fmt.Errorf("节点片段损坏: %v", err)
	}
	if len(frag.Nodes) == 0 {
		return nil, fmt.Errorf("片段里没有节点")
	}
	info, err := loadHomeproxyInfo()
	if err != nil {
		return nil, err
	}
	_ = ensureHomeproxyRunning(10 * time.Second)
	_ = waitForClashAPI(info, 15*time.Second)
	checkPort := info.checkPort()
	if cfg.VerifyPort > 0 {
		checkPort = cfg.VerifyPort
	}
	testURL := cfg.SpeedtestURL
	if testURL == "" {
		testURL = "https://cp.cloudflare.com/generate_204"
	}
	sp := &SpeedStatus{At: time.Now().Format(time.RFC3339), URL: testURL, Results: []DelayResult{}}

	bestIdx := -1
	for _, n := range frag.Nodes {
		r := DelayResult{Tag: n.Tag, Label: n.Label, Kind: n.Kind, Country: n.Country}
		if err := clashSelect(info, "homeip-out", n.Tag); err != nil {
			r.Error = "选择节点失败: " + err.Error()
			sp.Results = append(sp.Results, r)
			continue
		}
		client := proxyClient(checkPort, 8*time.Second)
		start := time.Now()
		if err := probeAnyURL(client, append([]string{testURL}, speedtestFallbackURLs...)...); err != nil {
			r.Error = err.Error()
		} else {
			r.OK = true
			r.DelayMs = int(time.Since(start).Milliseconds())
			if bestIdx < 0 || r.DelayMs < sp.Results[bestIdx].DelayMs {
				bestIdx = len(sp.Results)
			}
		}
		sp.Results = append(sp.Results, r)
	}

	if bestIdx >= 0 {
		sp.Best = sp.Results[bestIdx].Tag
		// 让 homeip-out 停在最快节点（校验入站与手动使用都走它）
		if err := clashSelect(info, "homeip-out", sp.Best); err != nil && sp.Error == "" {
			sp.Error = "恢复选择最快节点失败: " + err.Error()
		}
		// 自动调度：主节点当前是 homeip 节点时，切到最快那台
		if cfg.AutoSwitch && strings.HasPrefix(info.MainNode, homeipSectionPrefix) {
			bestSec := NodeSection(sp.Best)
			if info.MainNode != bestSec {
				if err := switchMainNode(bestSec, cfg); err != nil {
					sp.Error = "切换 HomeProxy 主节点失败: " + err.Error()
				} else {
					sp.SwitchedTo = sp.Best
				}
			}
		}
	} else {
		sp.Error = "所有节点测速都失败"
		// 全部失败时不要把 homeip-out 留在最后一台坏节点上，交回自动测速组
		_ = clashSelect(info, "homeip-out", "homeip-auto-out")
	}

	if err := writeJSONAtomic(cfg.SpeedPath(), sp); err != nil {
		return sp, err
	}
	if sp.Best == "" {
		return sp, fmt.Errorf("%s", sp.Error)
	}
	return sp, nil
}
