package main

import (
	"context"
	"encoding/json"
	"fmt"
	"math"
	"os"
	"sort"
	"strings"
	"time"
)

// nodePurityTier 返回 NodeMeta 的纯净度档位（0-4，越大越优先）。
func nodePurityTier(n NodeMeta) int {
	if n.Residential != nil && !*n.Residential {
		return 0
	}
	if n.Clean != nil {
		switch {
		case *n.Clean >= 80:
			return 4
		case *n.Clean >= 50:
			return 3
		default:
			return 1
		}
	}
	if n.Residential != nil && *n.Residential {
		return 4
	}
	return 2
}

// healthDecayScore 把健康记录转成随时间衰减的分数：
// 越新、延迟越低、历史成功越多，分数越高；失败和认证失败会显著降分。
func healthDecayScore(rec NodeHealthRecord) float64 {
	if !rec.OK && rec.Fails == 0 {
		return -10
	}
	age := time.Hour
	if t, err := time.Parse(time.RFC3339, rec.ProbedAt); err == nil {
		age = time.Since(t)
		if age < 0 {
			age = 0
		}
	}
	decay := math.Exp(-age.Seconds() / 3600) // 1 小时衰减到约 0.37
	score := 10 * decay
	if rec.DelayMs > 0 {
		score += 1000 / float64(rec.DelayMs+100)
	}
	if rec.UDPKnown && rec.UDP {
		score += 3
	}
	if rec.AuthFailed {
		score -= 20
	}
	score -= float64(rec.Fails) * 2
	if rec.PurityTier > 0 {
		score += float64(rec.PurityTier)
	}
	return score
}

// authBlacklisted 判断节点是否因认证失败被临时拉黑（默认 30 分钟）。
func authBlacklisted(cfg Config, tag string) bool {
	p := loadHealthProfile(cfg)
	rec, ok := p.Nodes[tag]
	if !ok || !rec.AuthFailed || rec.AuthAt == "" {
		return false
	}
	t, err := time.Parse(time.RFC3339, rec.AuthAt)
	if err != nil {
		return false
	}
	return time.Since(t) < 30*time.Minute
}

func isAuthError(err error) bool {
	if err == nil {
		return false
	}
	s := strings.ToLower(err.Error())
	return strings.Contains(s, "auth") || strings.Contains(s, "authentication") || strings.Contains(s, "认证")
}

// hiddifyLogPath 是 HomeProxy 核心日志；Clash API 对 OpenVPN 认证失败只回笼统错误。
// 核心在 debug 级别才写 "authentication failed"/"AUTH_FAILED"，generate_client.uc 补丁
// 在 homeip 片段存在时自动把核心日志级别提升到 debug（不用改 HomeProxy 的 log_level）；
// 这里按节点标签匹配最近 5 分钟的日志行。
var hiddifyLogPath = "/var/run/homeproxy/hiddify-core-c.log"

func authFailureInHiddifyLog(tag string) bool {
	if tag == "" {
		return false
	}
	b, err := os.ReadFile(hiddifyLogPath)
	if err != nil || len(b) == 0 {
		return false
	}
	if len(b) > 256*1024 {
		b = b[len(b)-256*1024:]
	}
	now := time.Now()
	for _, line := range strings.Split(string(b), "\n") {
		ls := strings.ToLower(line)
		if !strings.Contains(ls, "authentication failed") && !strings.Contains(ls, "auth_failed") {
			continue
		}
		if !strings.Contains(line, tag) {
			continue
		}
		f := strings.Fields(line)
		if len(f) >= 3 {
			if t, err := time.ParseInLocation("2006-01-02 15:04:05", f[1]+" "+f[2], time.Local); err == nil && now.Sub(t) > 5*time.Minute {
				continue
			}
		}
		return true
	}
	return false
}

// isAuthErrorForNode 综合错误文本与核心日志判断节点认证失败。
func isAuthErrorForNode(err error, tag string) bool {
	return isAuthError(err) || authFailureInHiddifyLog(tag)
}

// recordAuthFailure 记录认证失败并加入临时黑名单。
func recordAuthFailure(cfg Config, tag string) {
	p := loadHealthProfile(cfg)
	rec := p.Nodes[tag]
	rec.Tag = tag
	rec.OK = false
	rec.AuthFailed = true
	rec.AuthAt = time.Now().Format(time.RFC3339)
	rec.Fails++
	rec.ProbedAt = rec.AuthAt
	p.Nodes[tag] = rec
	saveHealthProfile(cfg, p)
}

// recordNodeUDP 更新节点的 UDP 转发能力画像。
func recordNodeUDP(cfg Config, tag string, ok bool) {
	p := loadHealthProfile(cfg)
	rec := p.Nodes[tag]
	rec.Tag = tag
	rec.UDPKnown = true
	rec.UDP = ok
	p.Nodes[tag] = rec
	saveHealthProfile(cfg, p)
}

// bestSpeedResult 选择最优节点：先看纯净度档位，再看认证黑名单/失败、UDP 能力，最后看延迟。
func bestSpeedResult(cfg Config, nodes []NodeMeta, results []DelayResult) int {
	meta := map[string]NodeMeta{}
	for _, n := range nodes {
		meta[n.Tag] = n
	}
	p := loadHealthProfile(cfg)
	best := -1
	bestScore := math.Inf(-1)
	for i, r := range results {
		if !r.OK {
			continue
		}
		if authBlacklisted(cfg, r.Tag) {
			continue
		}
		n := meta[r.Tag]
		score := float64(nodePurityTier(n))*10000 - float64(r.DelayMs)
		rec := p.Nodes[r.Tag]
		score += healthDecayScore(rec) * 10
		if rec.UDPKnown && rec.UDP {
			score += 5000
		}
		if score > bestScore {
			bestScore = score
			best = i
		}
	}
	return best
}

// readMemInfoMB 读取可用内存（MB），用于限流保护。
func readMemInfoMB() (total, avail int) {
	b, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return 0, 0
	}
	for _, line := range strings.Split(string(b), "\n") {
		var v int
		if _, err := fmt.Sscanf(line, "MemTotal: %d kB", &v); err == nil {
			total = v / 1024
		}
		if _, err := fmt.Sscanf(line, "MemAvailable: %d kB", &v); err == nil {
			avail = v / 1024
		}
	}
	return total, avail
}

// 内存保护：可用内存低于 48MB 时把同时运行的隧道降到 12 条（WARP + 11 台免费节点）。
// 只影响本次片段与 HomeProxy 同步，不改 /etc/config/homeip 的 max_tunnels。
const (
	memoryPressureThresholdMB = 48
	memoryPressureTunnelCap   = 12
)

// memoryPressure 在可用内存很低时返回 true，用于自动降级并发/跳过高成本探测。
func memoryPressure() bool {
	_, avail := readMemInfoMB()
	return avail > 0 && avail < memoryPressureThresholdMB
}

// memoryPressureTunnelLimit 返回内存紧张时应采用的隧道上限。
// 配置为 0（不限）或大于 12 时降到 12；本来就小于等于 12 时保持不变。
func memoryPressureTunnelLimit(availMB, configured int) (int, bool) {
	if availMB <= 0 || availMB >= memoryPressureThresholdMB {
		return configured, false
	}
	if configured == 0 || configured > memoryPressureTunnelCap {
		return memoryPressureTunnelCap, true
	}
	return configured, false
}

// purityInfoTier 把纯净度源记录转成档位（大者优先）：
// 4=干净住宅/高分 3=一般 2=未知 1=机房或低纯净。
func purityInfoTier(info purityInfo) int {
	if info.ResidentialKnown && !info.Residential {
		return 1
	}
	if info.CleanKnown {
		switch {
		case info.Clean >= 80:
			return 4
		case info.Clean >= 50:
			return 3
		default:
			return 1
		}
	}
	if info.ResidentialKnown && info.Residential {
		return 4
	}
	return 2
}

// recordNodePurityTier 把纯净度档位写进健康画像，供后续候选排序复用。
func recordNodePurityTier(cfg Config, tag string, tier int) {
	if tag == "" || tier <= 0 {
		return
	}
	p := loadHealthProfile(cfg)
	rec, ok := p.Nodes[tag]
	if !ok {
		rec.Tag = tag
	}
	if rec.PurityTier == tier {
		return
	}
	rec.PurityTier = tier
	p.Nodes[tag] = rec
	saveHealthProfile(cfg, p)
}

// updateDetourPurity 按 IP 把纯净度源匹配到 HomeProxy 节点（WARP 前置候选），
// 写入健康画像的 purity_tier；拉不到纯净度源时静默跳过。
func updateDetourPurity(cfg Config, uciShow string) {
	if len(cfg.PurityURLs) == 0 {
		return
	}
	addrs := homeproxyNodeAddresses(uciShow)
	if len(addrs) == 0 {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	purity, _, err := fetchPurity(ctx, cfg.PurityURLs)
	if err != nil {
		return
	}
	for tag, addr := range addrs {
		info, ok := purity[strings.TrimSpace(addr)]
		if !ok {
			continue
		}
		recordNodePurityTier(cfg, tag, purityInfoTier(info))
	}
}

// detourCandidatePriority 排序 WARP 前置候选：纯净度档位优先，其次健康衰减分。
func detourCandidatePriority(hp NodeHealthProfile, tag string) float64 {
	return float64(hp.Nodes[tag].PurityTier)*1e6 + healthDecayScore(hp.Nodes[tag])*100
}

// sortCandidatesByHealth 按时间衰减健康分排序候选标签。
func sortCandidatesByHealth(cfg Config, tags []string) []string {
	p := loadHealthProfile(cfg)
	out := append([]string(nil), tags...)
	sort.SliceStable(out, func(i, j int) bool {
		return healthDecayScore(p.Nodes[out[i]]) > healthDecayScore(p.Nodes[out[j]])
	})
	return out
}

// orderHomeipNodes 按纯净度档位 + 健康衰减分排序 homeip 候选。
func orderHomeipNodes(cfg Config, nodes []NodeMeta) []NodeMeta {
	p := loadHealthProfile(cfg)
	out := append([]NodeMeta(nil), nodes...)
	sort.SliceStable(out, func(i, j int) bool {
		si := float64(nodePurityTier(out[i]))*1e6 + healthDecayScore(p.Nodes[out[i].Tag])*100
		sj := float64(nodePurityTier(out[j]))*1e6 + healthDecayScore(p.Nodes[out[j].Tag])*100
		return si > sj
	})
	return out
}

// preScreenHomeipNodes 用 Clash API 并行预筛 homeip 候选（不切换 homeip-out），
// 结果写入健康画像。内存紧张时并发降到 2，否则最多 4。
func preScreenHomeipNodes(cfg Config, info homeproxyInfo, nodes []NodeMeta, probeURL string, timeoutMs int) (map[string]int, map[string]error) {
	if len(nodes) == 0 || probeURL == "" {
		return nil, nil
	}
	var tags []string
	for _, n := range nodes {
		if authBlacklisted(cfg, n.Tag) {
			continue
		}
		tags = append(tags, n.Tag)
	}
	if len(tags) == 0 {
		return map[string]int{}, map[string]error{}
	}
	conc := 4
	if memoryPressure() {
		conc = 2
	}
	probe := func(tag string) (int, error) {
		return clashDelay(info, tag, probeURL, timeoutMs)
	}
	res, errs, _ := probeCandidates(probe, tags, conc)
	for _, t := range tags {
		if d, ok := res[t]; ok {
			recordNodeHealth(cfg, t, d, nil)
		} else if e, ok := errs[t]; ok {
			recordNodeHealth(cfg, t, 0, e)
		}
	}
	return res, errs
}

// preScreenUsable 判断预筛结果是否仍应进入真实串行测试：探测成功，
// 或 Clash API 不认识该节点（404/not found，例如部分版本的 openvpn 端点）时
// 退回原路径；明确超时/认证失败则不进入后续测试。
func preScreenUsable(err error) bool {
	if err == nil {
		return true
	}
	s := strings.ToLower(err.Error())
	return strings.Contains(s, "404") || strings.Contains(s, "not found") || strings.Contains(s, "not exist")
}

// diagnosticReport 生成 LuCI 诊断面板所需数据。
func diagnosticReport(cfg Config) map[string]any {
	total, avail := readMemInfoMB()
	hp, _ := loadHomeproxyInfo()
	health := loadHealthProfile(cfg)
	st := map[string]any{}
	if b, err := os.ReadFile(cfg.StatusPath()); err == nil {
		_ = json.Unmarshal(b, &st)
	}
	return map[string]any{
		"homeproxy_running": homeproxyRunning(),
		"main_node":         hp.MainNode,
		"mem_total_mb":      total,
		"mem_avail_mb":      avail,
		"memory_pressure":   memoryPressure(),
		"health":            health,
		"last_status":       st,
	}
}
