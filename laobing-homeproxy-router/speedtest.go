package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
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
	// WarmupMs 是预热（冷连接，含 OpenVPN 握手/AUTH 重试）耗时，与热连接
	// DelayMs 分开报，避免把建连时间冒充节点延迟。ProbeURL 是预热胜出的
	// 测速目标，计时只测它，不再把失败目标的耗时算进延迟。
	WarmupMs int    `json:"warmup_ms,omitempty"`
	ProbeURL string `json:"probe_url,omitempty"`
	OK       bool   `json:"ok"`
	Error    string `json:"error,omitempty"`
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
	_, err := probeAnyURLWinner(client, 0, urls...)
	return err
}

// probeAnyURLWinner 同 probeAnyURL，但返回胜出的 URL：测速预热用它记住哪个
// 目标通，计时只测那一个，失败目标的耗时不再算进延迟。
// timeout>0 时每个目标单独限时（共用同一 client 复用连接）。
func probeAnyURLWinner(client *http.Client, timeout time.Duration, urls ...string) (string, error) {
	var lastErr error
	seen := map[string]bool{}
	for _, u := range urls {
		if u == "" || seen[u] {
			continue
		}
		seen[u] = true
		if err := probeURLTimeout(client, u, timeout); err == nil {
			return u, nil
		} else {
			lastErr = err
		}
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("没有测速目标")
	}
	return "", lastErr
}

// probeAnyURLWinnerBudget applies one total deadline across all candidate URLs.
func probeAnyURLWinnerBudget(client *http.Client, budget time.Duration, urls ...string) (string, error) {
	if budget <= 0 {
		return probeAnyURLWinner(client, 0, urls...)
	}
	ctx, cancel := context.WithTimeout(context.Background(), budget)
	defer cancel()
	var lastErr error
	seen := map[string]bool{}
	for _, u := range urls {
		if u == "" || seen[u] {
			continue
		}
		seen[u] = true
		if err := probeURLWithContext(ctx, client, u); err == nil {
			return u, nil
		} else {
			lastErr = err
			if ctx.Err() != nil {
				return "", ctx.Err()
			}
		}
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("没有测速目标")
	}
	return "", lastErr
}

// speedtestCandidateLimit caps real probes based on available memory.
func speedtestCandidateLimit(availMB int) int {
	if availMB > 0 && availMB < 12 {
		return 2
	}
	return 3
}

// speedtestCandidateWindow keeps the highest-ranked node and rotates the rest
// in ten-minute slots so lower-ranked nodes are not permanently starved.
func speedtestCandidateWindow(nodes []NodeMeta, limit int, at time.Time) []NodeMeta {
	if len(nodes) == 0 || limit <= 0 {
		return nil
	}
	if len(nodes) <= limit {
		return append([]NodeMeta(nil), nodes...)
	}
	if limit == 1 {
		idx := int(at.Unix()/600) % len(nodes)
		return []NodeMeta{nodes[idx]}
	}
	out := []NodeMeta{nodes[0]}
	rest := nodes[1:]
	width := limit - 1
	slots := (len(rest) + width - 1) / width
	slot := int(at.Unix()/600) % slots
	start := slot * width
	for i := 0; i < width && len(out) < limit; i++ {
		out = append(out, rest[(start+i)%len(rest)])
	}
	return out
}

// verifyMainPath 切换主节点后经 HomeProxy mixed 入站（主流量路径）复验：
// 重载期间核心短暂不可用，重试几轮再判死。失败由调用方回滚原主节点。
func verifyMainPath(info homeproxyInfo, testURL string) error {
	port := info.MixedPort
	if port <= 0 {
		port = 5330
	}
	var lastErr error
	urls := append([]string{testURL}, speedtestFallbackURLs...)
	for i := 0; i < 3; i++ {
		if i > 0 {
			time.Sleep(1 * time.Second)
		}
		if _, err := probeAnyURLWinnerBudget(proxyClient(port, 7*time.Second), 6*time.Second, urls...); err == nil {
			return nil
		} else {
			lastErr = err
		}
	}
	return lastErr
}

func probeURL(client *http.Client, u string) error {
	return probeURLTimeout(client, u, 0)
}

func probeURLTimeout(client *http.Client, u string, timeout time.Duration) error {
	ctx := context.Background()
	if timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, timeout)
		defer cancel()
	}
	return probeURLWithContext(ctx, client, u)
}

func probeURLWithContext(ctx context.Context, client *http.Client, u string) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return err
	}
	req.Header.Set("User-Agent", "LaobingHomeIP-Router/"+version)
	resp, err := client.Do(req)
	if err != nil {
		return err
	}
	// 读完（限量）再关，连接才能回池复用；直接 Close 会让计时那次又是冷连接。
	_, readErr := io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
	resp.Body.Close()
	if ctx.Err() != nil {
		return ctx.Err()
	}
	if readErr != nil {
		return readErr
	}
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
		return nil, fmt.Errorf("读取节点片段失败（先刷新节点）：%s", shortErrCN(err))
	} else if err := json.Unmarshal(b, frag); err != nil {
		return nil, fmt.Errorf("节点片段损坏：%s", shortErrCN(err))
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

	// 每轮只实测 2–3 台候选，避免低内存路由器被全量预筛/预热拖慢。
	// 排序第一的节点每轮保留，其余节点按 10 分钟时间片轮换，最终覆盖全部候选。
	allOrdered := orderHomeipNodes(cfg, frag.Nodes)
	_, availMB := readMemInfoMB()
	ordered := speedtestCandidateWindow(allOrdered, speedtestCandidateLimit(availMB), time.Now())
	_, preErrs := preScreenHomeipNodes(cfg, info, ordered, testURL, 7000)
	// 预筛全军覆没多半是测速接口/握手挤兑，不等于节点全死：
	// 此时忽略预筛，当前轮候选照样串行真实测速兜底，避免误报“所有节点都失败”
	usable := 0
	nonAuth := 0
	for _, n := range ordered {
		if authBlacklisted(cfg, n.Tag) {
			continue
		}
		nonAuth++
		if perr, ok := preErrs[n.Tag]; !ok || preScreenUsable(perr) {
			usable++
		}
	}
	prescreenAllDead := nonAuth > 0 && usable == 0
	bestIdx := -1
	for _, n := range ordered {
		r := DelayResult{Tag: n.Tag, Label: n.Label, Kind: n.Kind, Country: n.Country}
		// 认证黑名单只作排序降权，不跳过真实测速：被误判的节点必须有机会被重新测到并清黑。
		if perr, ok := preErrs[n.Tag]; ok && !preScreenUsable(perr) && !prescreenAllDead {
			r.Error = "并行预筛失败：" + shortErrCN(perr)
			sp.Results = append(sp.Results, r)
			continue
		}
		if err := clashSelect(info, "homeip-out", n.Tag); err != nil {
			r.Error = "选择节点失败：" + shortErrCN(err)
			sp.Results = append(sp.Results, r)
			continue
		}
		// 切换后给 OpenVPN/WARP 隧道一点建立时间，避免把“握手未完成”误判为死节点。
		time.Sleep(1 * time.Second)
		// 预热一次不计入 DelayMs：OpenVPN 握手/AUTH_FAILED 重试（auth_retry=nointeract）
		// 的时间不能算进延迟，更不能因此误杀活节点。预热失败才判死。
		// 预热与计时共用同一 client（连接复用），计时只测预热胜出的 URL，
		// 失败目标的耗时不再叠进延迟；冷耗时单独记 WarmupMs。
		// 仍串行逐台：homeip-out 是单个 selector，并行测会互相切节点。
		client := proxyClient(checkPort, 9*time.Second)
		warmStart := time.Now()
		var winner string
		var err error
		// 每轮主/备用 URL 共用 8 秒预算；最多重试一轮，避免超时按 URL 数量倍增。
		for attempt := 0; attempt < 2; attempt++ {
			if attempt > 0 {
				time.Sleep(1 * time.Second)
			}
			winner, err = probeAnyURLWinnerBudget(client, 8*time.Second, append([]string{testURL}, speedtestFallbackURLs...)...)
			if err == nil {
				break
			}
		}
		r.WarmupMs = int(time.Since(warmStart).Milliseconds())
		if err != nil {
			r.Error = "预热失败：" + shortErrCN(err)
			recordNodeHealth(cfg, n.Tag, 0, err)
			if isAuthErrorForNode(err, n.Tag) {
				recordAuthFailure(cfg, n.Tag)
			}
			sp.Results = append(sp.Results, r)
			continue
		}
		r.ProbeURL = winner
		start := time.Now()
		if err := probeURLTimeout(client, winner, 5*time.Second); err != nil {
			r.Error = shortErrCN(err)
		} else {
			r.OK = true
			r.DelayMs = int(time.Since(start).Milliseconds())
			recordNodeHealth(cfg, n.Tag, r.DelayMs, nil)
			if !memoryPressure() {
				_, uerr := socks5UDPDNS(fmt.Sprintf("127.0.0.1:%d", checkPort), "1.1.1.1:53", "example.com", 2*time.Second)
				recordNodeUDP(cfg, n.Tag, uerr == nil)
			}
		}
		sp.Results = append(sp.Results, r)
	}
	// Keep every node visible: nodes outside this time slice are explicitly marked
	// as not tested, not failed, so UI state cannot be mistaken for a health result.
	tested := make(map[string]bool, len(sp.Results))
	for _, r := range sp.Results {
		tested[r.Tag] = true
	}
	for _, n := range allOrdered {
		if !tested[n.Tag] {
			sp.Results = append(sp.Results, DelayResult{Tag: n.Tag, Label: n.Label, Kind: n.Kind, Country: n.Country, Error: "本轮未测速（按 10 分钟轮换）"})
		}
	}

	bestIdx = bestSpeedResult(cfg, frag.Nodes, sp.Results)
	if bestIdx >= 0 {
		sp.Best = sp.Results[bestIdx].Tag
		// 让 homeip-out 停在最快节点（校验入站与手动使用都走它）
		if err := clashSelect(info, "homeip-out", sp.Best); err != nil && sp.Error == "" {
			sp.Error = "恢复选择最快节点失败：" + shortErrCN(err)
		}
		// 自动调度：主节点当前是 homeip 节点时，切到最快那台
		if shouldAutoSwitch(cfg.effectiveAutoSwitchMode(), info.MainNode) {
			bestSec := NodeSection(sp.Best)
			if info.MainNode != bestSec {
				prev := info.MainNode
				if err := switchMainNode(bestSec, cfg); err != nil {
					sp.Error = "切换 HomeProxy 主节点失败：" + shortErrCN(err)
				} else if err := verifyMainPath(info, testURL); err != nil {
					// 切完经主流量路径复验不通：回滚原主节点，不留坏出口
					_ = switchMainNode(prev, cfg)
					sp.Error = "切换后主路径复验失败，已回滚原主节点 " + prev + "：" + shortErrCN(err)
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
