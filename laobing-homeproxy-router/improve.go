package main

import (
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

// memoryPressure 在可用内存很低时返回 true，用于自动降级并发/跳过高成本探测。
func memoryPressure() bool {
	_, avail := readMemInfoMB()
	return avail > 0 && avail < 48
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
