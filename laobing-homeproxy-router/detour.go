package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// warp_detour 自动回退：
// 订阅刷新后 HomeProxy 节点标签会变，写死的 warp_detour 找不到目标，WARP 端点就断。
// 这里在刷新时和每次校验/测速前检查当前 detour 是否仍存在且可达；
// 不存在或探测失败时，从当前 HomeProxy 普通节点（非 homeip、非分组，避免回环）
// 里自动挑一个可达的节点作为 WARP 的前置出站，写回片段并重载 HomeProxy。

// WARP MASQUE 要连 cloudflareaccess.com:443，普通节点延迟通不代表它能转发这条隧道
// （实测部分 Cloudflare Worker 节点 1011 拒绝非 HTTP 目标）。所以用 cloudflareaccess.com
// 的 trace 做探测，能通才说明这个节点可作 WARP 前置。
const warpProbeURL = "https://cloudflareaccess.com/cdn-cgi/trace"

type clashProxyInfo struct {
	Type    string   `json:"type"`
	Now     string   `json:"now"`
	All     []string `json:"all"`
	History []struct {
		Delay int    `json:"delay"`
		Error string `json:"error"`
	} `json:"history"`
}

// homeproxyDetourCandidates 从 `uci show homeproxy` 输出里列出可用作 WARP 前置的
// 外部节点标签：只取 type=node（排除 homeip_ 段、type=homeip 与分组），避免回环。
// hiddify-core 里的 outbound tag 就是节点的 label。
func homeproxyDetourCandidates(uciShow string) []string {
	secs := parseUCIShow(uciShow)
	seen := map[string]bool{}
	var out []string
	for sec, s := range secs {
		if s == nil || s.Type != "node" {
			continue
		}
		if strings.HasPrefix(sec, homeipSectionPrefix) || s.Opts["type"] == homeipManagedType || s.Opts["homeip_tag"] != "" {
			continue
		}
		tag := strings.TrimSpace(s.Opts["label"])
		if tag == "" {
			tag = sec
		}
		if tag == "" || strings.HasPrefix(tag, "homeip-") || seen[tag] {
			continue
		}
		seen[tag] = true
		out = append(out, tag)
	}
	sort.Strings(out)
	return out
}

// homeproxyNodeAddresses 返回 标签 -> 服务器地址（IPv4/域名），用于匹配纯净度源。
func homeproxyNodeAddresses(uciShow string) map[string]string {
	secs := parseUCIShow(uciShow)
	m := map[string]string{}
	for sec, s := range secs {
		if s == nil || s.Type != "node" {
			continue
		}
		if strings.HasPrefix(sec, homeipSectionPrefix) || s.Opts["type"] == homeipManagedType || s.Opts["homeip_tag"] != "" {
			continue
		}
		tag := strings.TrimSpace(s.Opts["label"])
		if tag == "" {
			tag = sec
		}
		addr := strings.TrimSpace(s.Opts["address"])
		if addr == "" {
			addr = strings.TrimSpace(s.Opts["server"])
		}
		if tag != "" && addr != "" {
			m[tag] = addr
		}
	}
	return m
}

// homeproxyNodeTypes 返回 标签 -> 节点类型（hysteria2/vless/...），用于挑选候选时
// 优先非 CDN WS 类节点（实测多数 vless-over-CDN 节点能上网但转发不了 MASQUE）。
func homeproxyNodeTypes(uciShow string) map[string]string {
	secs := parseUCIShow(uciShow)
	m := map[string]string{}
	for sec, s := range secs {
		if s == nil || s.Type != "node" {
			continue
		}
		if strings.HasPrefix(sec, homeipSectionPrefix) || s.Opts["type"] == homeipManagedType || s.Opts["homeip_tag"] != "" {
			continue
		}
		tag := strings.TrimSpace(s.Opts["label"])
		if tag == "" {
			tag = sec
		}
		m[tag] = strings.ToLower(s.Opts["type"])
	}
	return m
}

func isCDNProxyType(t string) bool {
	// 用户节点类型不作为 WARP 前置的排除条件：CDN/WS 节点也可能转发 MASQUE，
	// 是否可用由真实 probe 决定，避免把“绝对能用”的 vmess-ws 等节点误杀。
	return false
}

// detourLoopRisk 判断一个 Clash 代理是否会造成 WARP 回环：
// homeip-* 节点本身，或成员里含 homeip-* 节点的分组（如 main-out）。
func detourLoopRisk(tag string, p clashProxyInfo) bool {
	if strings.HasPrefix(tag, "homeip-") {
		return true
	}
	for _, m := range p.All {
		if strings.HasPrefix(m, "homeip-") {
			return true
		}
	}
	return false
}

// detourHealthy 取最近一次健康延迟（失败/65535 不算）。
func detourHealthy(p clashProxyInfo) (int, bool) {
	if len(p.History) == 0 {
		return 0, false
	}
	h := p.History[len(p.History)-1]
	if h.Error != "" || h.Delay <= 0 || h.Delay >= 60000 {
		return 0, false
	}
	return h.Delay, true
}

// detourClearlyFaster 判断候选是否明显快于当前前置：至少快 100ms 且不超过
// 当前的一半。门槛防抖——差几十毫秒不值得重载 HomeProxy 换前置来回跳。
func detourClearlyFaster(current, cand int) bool {
	return cand > 0 && current-cand >= 100 && cand*2 <= current
}

// probeFasterDetour 在非 CDN 候选里找明显快于当前前置的节点：
// 先用 Clash 历史延迟筛（历史都不明显更快的直接跳过，不逐个探测），
// 再对最快的至多 4 个做真实 warpProbeURL 探测，返回探测最快且明显更快的。
// 没有返回空。当前前置本身不在候选里。
func probeFasterDetour(uciShow string, proxies map[string]clashProxyInfo, probe func(tag string) (int, error), currentTag string, currentDelay int) (string, int) {
	if probe == nil || proxies == nil || currentDelay <= 0 {
		return "", 0
	}
	cands := homeproxyDetourCandidates(uciShow)
	types := homeproxyNodeTypes(uciShow)
	type cand struct {
		tag   string
		delay int
	}
	var list []cand
	for _, t := range cands {
		if t == currentTag || isCDNProxyType(types[t]) || !detourExists(t, cands, proxies) {
			continue
		}
		if d, ok := detourHealthy(proxies[t]); ok && detourClearlyFaster(currentDelay, d) {
			list = append(list, cand{t, d})
		}
	}
	sort.Slice(list, func(i, j int) bool { return list[i].delay < list[j].delay })
	best, bestDelay := "", 0
	for i, c := range list {
		if i >= 8 {
			break
		}
		if d, err := probe(c.tag); err == nil && detourClearlyFaster(currentDelay, d) && (best == "" || d < bestDelay) {
			best, bestDelay = c.tag, d
		}
	}
	return best, bestDelay
}

// resolveWarpDetour 选择 WARP 端点要用的 detour：
//  1. 配置的 warp_detour 存在且探测可达 -> 原样使用（warp_detour_prefer_fast
//     开时例外：明显慢于候选/上次生效值就改选更快的，芬兰台只作兜底）；
//  2. 配置值为空、找不到或探测失败，且 warp_detour_auto=1 -> 从候选节点里
//     按最近延迟排序，逐个探测（最多 6 个，每个 3 秒），选第一个可达的；
//  3. Clash API 不可用（无法探测）时，配置值存在就保留；否则按最近延迟选，
//     没有历史数据就返回空，不盲目切换。
//
// probe 为 nil 表示无法探测。返回 (选中的 detour, 中文说明)。
func resolveWarpDetour(cfg Config, uciShow string, proxies map[string]clashProxyInfo, probe func(tag string) (int, error), prev string) (string, string) {
	configured := strings.TrimSpace(cfg.WarpDetour)
	auto := cfg.WarpDetourAuto
	cands := homeproxyDetourCandidates(uciShow)

	exists := func(tag string) bool {
		if tag == "" || strings.HasPrefix(tag, "homeip-") {
			return false
		}
		if proxies != nil {
			p, ok := proxies[tag]
			return ok && !detourLoopRisk(tag, p)
		}
		for _, c := range cands {
			if c == tag {
				return true
			}
		}
		return false
	}

	probedFail := map[string]bool{}
	if configured != "" && exists(configured) {
		if probe == nil {
			return configured, ""
		}
		if d, err := probe(configured); err == nil {
			if auto && cfg.WarpDetourPreferFast {
				// 上次生效值明显更快时先以它为基准，避免自动选出的近台
				// 被慢的配置值（芬兰台）抢回去；再看有没有更快的候选。
				baseTag, baseDelay := configured, d
				types := homeproxyNodeTypes(uciShow)
				if prev != "" && prev != configured && exists(prev) && !isCDNProxyType(types[prev]) {
					if pd, perr := probe(prev); perr == nil && detourClearlyFaster(d, pd) {
						baseTag, baseDelay = prev, pd
					}
				}
				if faster, fd := probeFasterDetour(uciShow, proxies, probe, baseTag, baseDelay); faster != "" {
					return faster, fmt.Sprintf("配置的节点 %s 探测 %dms，改选明显更快的 %s（%dms）", configured, d, faster, fd)
				}
				if baseTag != configured {
					return baseTag, fmt.Sprintf("配置的节点 %s 探测 %dms，沿用明显更快的当前节点 %s（%dms）", configured, d, baseTag, baseDelay)
				}
			}
			return configured, fmt.Sprintf("配置的节点可达（%dms）", d)
		}
		probedFail[configured] = true
		if !auto {
			return configured, "配置的节点当前探测失败，未开启自动回退，保留原配置"
		}
	} else if configured != "" && !auto {
		return configured, "配置的节点不在当前 HomeProxy 节点列表中，未开启自动回退"
	}

	if !auto {
		return "", ""
	}

	// 自动挑选只考虑非 CDN WS 类节点（实测 vless/vmess/trojan-over-CDN 多数能上网
	// 但转发不了 MASQUE）。用户显式配置的 warp_detour 在上面的分支已直接被尊重。
	types := homeproxyNodeTypes(uciShow)

	// 当前生效的 detour 还在、协议合适且可达时优先沿用，避免每次刷新来回换。
	if prev != "" && exists(prev) && !isCDNProxyType(types[prev]) {
		if probe == nil {
			return prev, "Clash API 暂不可用，沿用上次的节点"
		}
		if d, err := probe(prev); err == nil {
			if cfg.WarpDetourPreferFast {
				if faster, fd := probeFasterDetour(uciShow, proxies, probe, prev, d); faster != "" {
					return faster, fmt.Sprintf("当前节点 %s 探测 %dms，改选明显更快的 %s（%dms）", prev, d, faster, fd)
				}
			}
			return prev, fmt.Sprintf("沿用当前可达节点（%dms）", d)
		}
		probedFail[prev] = true
	}

	type cand struct {
		tag   string
		delay int
		known bool
	}
	seen := map[string]bool{}
	var list []cand
	add := func(tag string) {
		if tag == "" || seen[tag] || probedFail[tag] || !exists(tag) || isCDNProxyType(types[tag]) {
			return
		}
		seen[tag] = true
		c := cand{tag: tag}
		if proxies != nil {
			if d, ok := detourHealthy(proxies[tag]); ok {
				c.delay, c.known = d, true
			}
		}
		list = append(list, c)
	}
	add(prev)
	for _, t := range cands {
		add(t)
	}
	if len(list) == 0 {
		if configured != "" {
			return configured, "没有可用作 WARP 前置的 HomeProxy 节点，保留原配置"
		}
		return "", "没有可用作 WARP 前置的 HomeProxy 节点"
	}
	hp := loadHealthProfile(cfg)
	sort.SliceStable(list, func(i, j int) bool {
		pi, pj := detourCandidatePriority(hp, list[i].tag), detourCandidatePriority(hp, list[j].tag)
		if pi != pj {
			return pi > pj
		}
		if list[i].known != list[j].known {
			return list[i].known
		}
		if list[i].known && list[i].delay != list[j].delay {
			return list[i].delay < list[j].delay
		}
		return list[i].tag < list[j].tag
	})
	if probe == nil {
		if prev != "" && exists(prev) && !isCDNProxyType(types[prev]) {
			return prev, "Clash API 暂不可用，沿用上次的节点"
		}
		for _, c := range list {
			if c.known {
				return c.tag, fmt.Sprintf("Clash API 暂不可用，按最近延迟选择（%dms）", c.delay)
			}
		}
		if configured != "" {
			return configured, "Clash API 暂不可用，保留原配置"
		}
		return "", "Clash API 暂不可用，无法自动选择"
	}
	for i, c := range list {
		if i >= 12 {
			break
		}
		if d, err := probe(c.tag); err == nil {
			return c.tag, fmt.Sprintf("自动选择可达节点（%dms）", d)
		}
	}
	for _, c := range list {
		if c.known {
			return c.tag, "自动探测全部失败，按最近延迟选择"
		}
	}
	if configured != "" {
		return configured, "自动选择失败，保留原配置"
	}
	return list[0].tag, "自动探测全部失败，使用候选 " + list[0].tag
}

// loadDetourContext 读取当前 HomeProxy 的 UCI 节点与 Clash API 代理状态。
// 任一不可用时返回的 probe 为 nil，resolveWarpDetour 会走保守分支。
func loadDetourContext() (uciShow string, proxies map[string]clashProxyInfo, probe func(tag string) (int, error)) {
	uciShow, _ = uciShowHomeproxy()
	info, err := loadHomeproxyInfo()
	if err != nil {
		return
	}
	p, err := clashProxies(info)
	if err != nil {
		return
	}
	proxies = p
	probe = func(tag string) (int, error) {
		return clashDelay(info, tag, warpProbeURL, 3000)
	}
	return
}

func clashProxies(info homeproxyInfo) (map[string]clashProxyInfo, error) {
	code, b, err := clashRequest(info, http.MethodGet, "/proxies", nil)
	if err != nil {
		return nil, err
	}
	if code >= 400 {
		return nil, fmt.Errorf("读取 Clash API 代理列表失败（HTTP %d）", code)
	}
	var d struct {
		Proxies map[string]clashProxyInfo `json:"proxies"`
	}
	if err := json.Unmarshal(b, &d); err != nil {
		return nil, fmt.Errorf("解析 Clash API 代理列表失败：%s", shortErrCN(err))
	}
	if len(d.Proxies) == 0 {
		return nil, fmt.Errorf("Clash API 代理列表为空")
	}
	return d.Proxies, nil
}

// fragHasWarp 只认内置 WARP 前置；导入 CN WARP 前置（homeip-warp-cnfront-*）
// 不是内置前置，不能让 warp_detour 逻辑误以为内置前置还在。
func fragHasWarp(frag *Fragment) bool {
	if frag == nil {
		return false
	}
	for _, ep := range frag.Endpoints {
		if t, _ := ep["tag"].(string); isBuiltinWarpFrontTag(t) {
			return true
		}
	}
	return false
}

func warpDetourOf(frag *Fragment) string {
	if frag == nil {
		return ""
	}
	for _, ep := range frag.Endpoints {
		if t, _ := ep["tag"].(string); isBuiltinWarpFrontTag(t) {
			d, _ := ep["detour"].(string)
			return d
		}
	}
	return ""
}

// detourExists 判断候选标签在当前 HomeProxy 里存在且不会造成回环。
func detourExists(tag string, cands []string, proxies map[string]clashProxyInfo) bool {
	if tag == "" || strings.HasPrefix(tag, "homeip-") {
		return false
	}
	if proxies != nil {
		p, ok := proxies[tag]
		return ok && !detourLoopRisk(tag, p)
	}
	for _, c := range cands {
		if c == tag {
			return true
		}
	}
	return false
}

// warpDetourPlan 给出按优先级排列的候选 detour：resolve 选中的（prefer_fast
// 时是明显更快的台，必须排第一做真实验证，不能让慢的配置值先实测通过抢回）、
// 配置值、上次生效值、其他普通节点（按最近健康延迟从快到慢，没有历史数据的
// 排后）。只包含当前存在的节点。
func warpDetourPlan(cfg Config, uciShow string, proxies map[string]clashProxyInfo, prev, skip, first string) []string {
	cands := homeproxyDetourCandidates(uciShow)
	types := homeproxyNodeTypes(uciShow)
	var plan []string
	seen := map[string]bool{}
	add := func(tag string) {
		if tag == skip || tag == "" || seen[tag] || !detourExists(tag, cands, proxies) {
			return
		}
		// 自动回退只尝试非 CDN WS 类节点，避免选中转发不了 MASQUE 的节点
		if isCDNProxyType(types[tag]) {
			return
		}
		seen[tag] = true
		plan = append(plan, tag)
	}
	add(first)
	add(strings.TrimSpace(cfg.WarpDetour))
	add(prev)
	type cand struct {
		tag   string
		delay int
		known bool
	}
	var rest []cand
	for _, t := range cands {
		if t == skip || seen[t] || !detourExists(t, cands, proxies) || isCDNProxyType(types[t]) {
			continue
		}
		c := cand{tag: t}
		if proxies != nil {
			if d, ok := detourHealthy(proxies[t]); ok {
				c.delay, c.known = d, true
			}
		}
		rest = append(rest, c)
	}
	hp := loadHealthProfile(cfg)
	sort.SliceStable(rest, func(i, j int) bool {
		pi, pj := detourCandidatePriority(hp, rest[i].tag), detourCandidatePriority(hp, rest[j].tag)
		if pi != pj {
			return pi > pj
		}
		if rest[i].known != rest[j].known {
			return rest[i].known
		}
		if rest[i].known && rest[i].delay != rest[j].delay {
			return rest[i].delay < rest[j].delay
		}
		return rest[i].tag < rest[j].tag
	})
	for _, c := range rest {
		plan = append(plan, c.tag)
	}
	return plan
}

// tryWarpPath 实际经 homeip-check-in 走一次 WARP 端点，确认选中 detour 真能建立
// MASQUE 隧道并访问外网。普通 HTTP 探测通过（如部分 Cloudflare Worker 节点）不代表
// 能转发 MASQUE，所以回退时要用真实流量验证。
func tryWarpPath(cfg Config) error {
	info, err := loadHomeproxyInfo()
	if err != nil {
		return err
	}
	// 先等 Clash API 起来（重载中会 connection refused）
	deadline := time.Now().Add(10 * time.Second)
	for {
		if _, err := clashProxies(info); err == nil {
			break
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("等待 HomeProxy Clash API 超时")
		}
		time.Sleep(time.Second)
	}
	// WARP 隧道在重载后建立需要时间：超时类错误持续重试到 45 秒；
	// 明确失败（证书不对、节点拒绝、未就绪等）则立即返回。
	deadline = time.Now().Add(20 * time.Second)
	var lastErr error
	for {
		_, err := clashDelay(info, "homeip-warp-front", "https://www.gstatic.com/generate_204", 6000)
		if err == nil {
			return nil
		}
		lastErr = err
		msg := strings.ToLower(err.Error())
		transient := strings.Contains(msg, "timeout") || strings.Contains(msg, "deadline") || strings.Contains(msg, "not ready") || strings.Contains(msg, "connection refused") || strings.Contains(msg, "未就绪") || strings.Contains(msg, "超时") || strings.Contains(msg, "连接被拒绝")
		if !transient || time.Now().After(deadline) {
			return fmt.Errorf("WARP 端点实测失败：%s", shortErrCN(lastErr))
		}
		time.Sleep(2 * time.Second)
	}
}

// applyWarpDetourWithFallback 选择 WARP detour：
// 配置值/上次生效值仍可用时直接沿用；失效时按候选顺序逐个写回、重载 HomeProxy、
// 实测 WARP 路径，第一个实测通过的保留，避免选中“能上网但不能转发 MASQUE”的节点。
func applyWarpDetourWithFallback(cfg Config, frag *Fragment, prev, skip string) (string, string) {
	uciShow, proxies, probe := loadDetourContext()
	updateDetourPurity(cfg, uciShow)
	configured := strings.TrimSpace(cfg.WarpDetour)
	chosen, note := resolveWarpDetour(cfg, uciShow, proxies, probe, prev)
	apply := func(tag, note string) (string, string) {
		applyWarpDetour(frag, tag)
		frag.WarpDetour = tag
		frag.WarpDetourNote = note
		return tag, note
	}
	if !cfg.WarpDetourAuto || chosen == "" {
		return apply(chosen, note)
	}
	// 稳定的情况：配置值仍在且探测可达；或沿用了上次生效值（含 prefer_fast
	// 时当前台明显快于配置值，不重载、不抢回）。
	stable := skip == "" && ((configured != "" && chosen == configured) || (prev != "" && chosen == prev))
	if stable {
		return apply(chosen, note)
	}
	// 需要回退/换更快前置：按候选顺序逐个做真实 WARP 连通性验证（最多 4 个）。
	plan := warpDetourPlan(cfg, uciShow, proxies, prev, skip, chosen)
	// 并行探测所有候选，记录健康画像，优先使用探测通过的节点
	probeResults, probeErrors, passed := probeCandidates(probe, plan, 4)
	for _, t := range plan {
		if d, ok := probeResults[t]; ok {
			recordNodeHealth(cfg, t, d, nil)
		} else {
			recordNodeHealth(cfg, t, 0, probeErrors[t])
		}
	}
	candidates := plan
	if len(passed) > 0 {
		candidates = passed
	}
	tries := 0
	probes := 0
	lastCand := ""
	var lastErr error
	for _, cand := range candidates {
		if tries >= 4 || probes >= 12 {
			break
		}
		if probe != nil {
			probes++
			if _, err := probe(cand); err != nil {
				lastErr = err
				continue
			}
		}
		tries++
		apply(cand, "候选检测中")
		lastCand = cand
		if err := writeJSONAtomic(cfg.FragmentPath(), frag); err != nil {
			lastErr = err
			lastCand = ""
			continue
		}
		if !cfg.HomeproxyReload {
			// 不重载就测不了真实路径，直接采用探测通过的候选
			return apply(cand, fmt.Sprintf("自动选择可达节点（候选 %s）", cand))
		}
		if err := reloadHomeproxy(); err != nil {
			lastErr = err
			continue
		}
		if err := tryWarpPath(cfg); err != nil {
			lastErr = err
			continue
		}
		_, note := apply(cand, fmt.Sprintf("自动选择并实测通过（候选 %s）", cand))
		_ = writeJSONAtomic(cfg.FragmentPath(), frag)
		return cand, note
	}
	// 全部用户节点候选未通过实测：最后尝试直连 Cloudflare（不依赖用户节点），
	// 作为 WARP 前置的保底路径，避免所有节点都因 detour 失效而不可用。
	savedLastErr := lastErr
	apply("", "直连检测中")
	if err := writeJSONAtomic(cfg.FragmentPath(), frag); err == nil {
		if !cfg.HomeproxyReload {
			return apply("", "自动选择直连 Cloudflare")
		}
		if rerr := reloadHomeproxy(); rerr == nil {
			terr := tryWarpPath(cfg)
			if terr == nil {
				_, note := apply("", "自动选择直连 Cloudflare")
				_ = writeJSONAtomic(cfg.FragmentPath(), frag)
				return "", note
			}
			lastErr = terr
		} else {
			lastErr = rerr
		}
	}
	// 直连也失败：恢复原配置值，如实记录失败原因。
	if lastCand != "" {
		if savedLastErr == nil {
			savedLastErr = fmt.Errorf("没有可用候选")
		}
		return apply(lastCand, fmt.Sprintf("自动回退未通过实测（%s），暂时保留候选 %s", shortErrCN(savedLastErr), lastCand))
	}
	if lastErr != nil {
		return apply(configured, "自动回退失败："+shortErrCN(lastErr))
	}
	return apply(configured, "自动回退失败：没有可用候选")
}

// ensureWarpDetour 在运行时检查 WARP 端点当前的 detour 是否仍可用。
// 失效（订阅刷新改标签、节点挂了）时自动重选、实测、写回片段并重载 HomeProxy。
// warp_detour_prefer_fast 开时，当前台可达但明显慢于候选也会换（resolve 里
// 以当前台为基准比，换不动就原样返回，不重载）。
// 返回 (当前生效的 detour, 是否做了修改)。
func ensureWarpDetour(cfg Config) (string, bool) {
	if !cfg.WarpFront {
		return "", false
	}
	frag := &Fragment{}
	b, err := os.ReadFile(cfg.FragmentPath())
	if err != nil || json.Unmarshal(b, frag) != nil || !fragHasWarp(frag) {
		return "", false
	}
	cur := warpDetourOf(frag)
	uciShow, proxies, probe := loadDetourContext()
	if proxies == nil {
		return cur, false
	}
	cands := homeproxyDetourCandidates(uciShow)
	if !detourExists(cur, cands, proxies) {
		if !cfg.WarpDetourAuto {
			return cur, false
		}
	} else if probe != nil {
		if _, err := probe(cur); err == nil && !(cfg.WarpDetourAuto && cfg.WarpDetourPreferFast) {
			return cur, false
		}
	}
	prev := frag.WarpDetour
	if prev == "" {
		prev = cur
	}
	chosen, note := applyWarpDetourWithFallback(cfg, frag, prev, "")
	if chosen == "" || chosen == cur {
		return cur, false
	}
	if err := writeJSONAtomic(cfg.FragmentPath(), frag); err != nil {
		log.Printf("写回 WARP detour 失败：%s", shortErrCN(err))
		return cur, false
	}
	log.Printf("WARP 前置 detour 已自动切换：%q -> %q（%s）", cur, chosen, note)
	return chosen, true
}

// ensureWarpDetourForce 在出口校验失败时调用：实测当前 WARP 路径（经 WARP 端点
// 发一次真实请求），确实不可用就跳过当前 detour，强制换候选并实测。
// 返回是否切换成功。
var lastWarpForceAttempt time.Time

const warpForceCooldown = 30 * time.Minute

func ensureWarpDetourForce(cfg Config) bool {
	if !cfg.WarpFront || !cfg.WarpDetourAuto {
		return false
	}
	if !lastWarpForceAttempt.IsZero() && time.Since(lastWarpForceAttempt) < warpForceCooldown {
		return false
	}
	frag := &Fragment{}
	b, err := os.ReadFile(cfg.FragmentPath())
	if err != nil || json.Unmarshal(b, frag) != nil || !fragHasWarp(frag) {
		return false
	}
	cur := warpDetourOf(frag)
	if cur != "" && tryWarpPath(cfg) == nil {
		return false
	}
	lastWarpForceAttempt = time.Now()
	prev := frag.WarpDetour
	if prev == cur {
		prev = ""
	}
	chosen, note := applyWarpDetourWithFallback(cfg, frag, prev, cur)
	if chosen == "" || chosen == cur {
		return false
	}
	if err := writeJSONAtomic(cfg.FragmentPath(), frag); err != nil {
		log.Printf("写回 WARP detour 失败：%s", shortErrCN(err))
		return false
	}
	log.Printf("WARP 前置 detour 实测不可用，已切换：%q -> %q（%s）", cur, chosen, note)
	return true
}

// ---- 节点健康画像：记录每次探测结果，加速后续刷新的候选排序 ----

type NodeHealthRecord struct {
	Tag        string `json:"tag"`
	DelayMs    int    `json:"delay_ms,omitempty"`
	OK         bool   `json:"ok"`
	Error      string `json:"error,omitempty"`
	ProbedAt   string `json:"probed_at"`
	Fails      int    `json:"fails,omitempty"`
	UDPKnown   bool   `json:"udp_known,omitempty"`
	UDP        bool   `json:"udp,omitempty"`
	AuthFailed bool   `json:"auth_failed,omitempty"`
	AuthAt     string `json:"auth_at,omitempty"`
	PurityTier int    `json:"purity_tier,omitempty"`
}

type NodeHealthProfile struct {
	UpdatedAt string                      `json:"updated_at"`
	Nodes     map[string]NodeHealthRecord `json:"nodes"`
}

func loadHealthProfile(cfg Config) NodeHealthProfile {
	p := NodeHealthProfile{Nodes: map[string]NodeHealthRecord{}}
	b, err := os.ReadFile(cfg.HealthPath())
	if err != nil {
		return p
	}
	_ = json.Unmarshal(b, &p)
	if p.Nodes == nil {
		p.Nodes = map[string]NodeHealthRecord{}
	}
	return p
}

func saveHealthProfile(cfg Config, p NodeHealthProfile) {
	p.UpdatedAt = time.Now().Format(time.RFC3339)
	_ = writeJSONAtomic(cfg.HealthPath(), p)
}

func recordNodeHealth(cfg Config, tag string, delay int, err error) {
	p := loadHealthProfile(cfg)
	rec := p.Nodes[tag]
	rec.Tag = tag
	rec.DelayMs = delay
	rec.OK = err == nil
	rec.ProbedAt = time.Now().Format(time.RFC3339)
	if err != nil {
		rec.Error = shortErrCN(err)
		rec.Fails++
		if isAuthErrorForNode(err, tag) {
			rec.Error = "认证失败：" + shortErrCN(err)
			rec.AuthFailed = true
			rec.AuthAt = rec.ProbedAt
		}
	} else {
		rec.Error = ""
		rec.Fails = 0
		rec.AuthFailed = false
		rec.AuthAt = ""
	}
	p.Nodes[tag] = rec
	saveHealthProfile(cfg, p)
}

// healthFresh 判断一条健康记录是否还新鲜（默认 10 分钟内）。
func healthFresh(rec NodeHealthRecord, ttl time.Duration) bool {
	if rec.ProbedAt == "" {
		return false
	}
	t, err := time.Parse(time.RFC3339, rec.ProbedAt)
	if err != nil {
		return false
	}
	return time.Since(t) <= ttl
}

// probeCandidates 并行探测候选节点，返回探测通过的标签（保持原顺序）。
func probeCandidates(probe func(string) (int, error), tags []string, concurrency int) (map[string]int, map[string]error, []string) {
	if probe == nil {
		// Clash API 不可用：不探测、不 panic，调用方走保守分支
		return map[string]int{}, map[string]error{}, nil
	}
	if concurrency < 1 {
		concurrency = 1
	}
	results := make(map[string]int)
	errors := make(map[string]error)
	var mu sync.Mutex
	var wg sync.WaitGroup
	sem := make(chan struct{}, concurrency)
	for _, t := range tags {
		t := t
		wg.Add(1)
		go func() {
			defer wg.Done()
			sem <- struct{}{}
			defer func() { <-sem }()
			d, err := probe(t)
			mu.Lock()
			if err == nil {
				results[t] = d
			} else {
				errors[t] = err
			}
			mu.Unlock()
		}()
	}
	wg.Wait()
	var passed []string
	for _, t := range tags {
		if _, ok := results[t]; ok {
			passed = append(passed, t)
		}
	}
	return results, errors, passed
}
