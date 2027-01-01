package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

const version = "0.1.0"

type NodeMeta struct {
	Tag         string   `json:"tag"`
	Kind        string   `json:"kind"` // free / panel / import
	Label       string   `json:"label"`
	Country     string   `json:"country,omitempty"`
	Server      string   `json:"server,omitempty"`
	Port        int      `json:"port,omitempty"`
	Clean       *int     `json:"clean,omitempty"`        // 纯净度 0-100，未知不输出
	Residential *bool    `json:"residential,omitempty"`  // 住宅/机房，未知不输出
	UptimeDays  *float64 `json:"uptime_days,omitempty"`  // 连续运行天数，未知不输出
	StableScore *float64 `json:"stable_score,omitempty"` // 稳定分 0-100，未知不输出
	Alive       *bool    `json:"alive,omitempty"`        // 刷新验活结果，未验不输出
	AliveNote   string   `json:"alive_note,omitempty"`   // 验活说明（延迟/失败原因/未验原因）
}

// Fragment 是 homeipd 写给 HomeProxy 的临时片段（/var/run/homeip/profile.json）。
// HomeProxy 的 generate_client.uc 会把它并入生成的 hiddify-core 配置。
type Fragment struct {
	GeneratedAt string           `json:"generated_at"`
	Version     string           `json:"version"`
	Sources     []string         `json:"sources,omitempty"`
	Nodes       []NodeMeta       `json:"nodes"`
	Endpoints   []map[string]any `json:"endpoints,omitempty"`
	Outbounds   []map[string]any `json:"outbounds,omitempty"`
	// WARP 前置实际使用的 detour（配置的 warp_detour 失效时会自动改选）
	WarpDetour     string `json:"warp_detour,omitempty"`
	WarpDetourNote string `json:"warp_detour_note,omitempty"`
}

type tagNamer struct {
	used map[string]bool
}

func newTagNamer() *tagNamer { return &tagNamer{used: map[string]bool{}} }

var nonTagChars = regexp.MustCompile(`[^A-Za-z0-9._-]+`)

func (t *tagNamer) make(kind, label string) string {
	san := strings.Trim(nonTagChars.ReplaceAllString(label, "-"), "-")
	if san == "" {
		san = "node"
	}
	if len(san) > 40 {
		san = strings.Trim(san[:40], "-")
	}
	base := "homeip-" + kind + "-" + san
	if len(base) > 56 {
		base = strings.Trim(base[:56], "-")
	}
	tag := base
	for n := 2; t.used[tag]; n++ {
		tag = fmt.Sprintf("%s-%d", base, n)
	}
	t.used[tag] = true
	return tag
}

func atoiSafe(s string) int {
	n, _ := strconv.Atoi(strings.TrimSpace(s))
	return n
}

// effectiveFreePlan 把 max_tunnels 换算成免费家宽计划：
// WARP 端点算 1 条隧道，每台 VPNGate openvpn-client 端点算 1 条隧道。
// WARP 前置是强制项：max_tunnels<=0 表示不限制；上限为 1 时没有空间容纳
// 「WARP + VPNGate」，返回 0 台而不是直连；warp_front=0 同样返回 0 台。
func effectiveFreePlan(maxFree, maxTunnels int, warpFront bool) (freeLimit int, useWarp bool) {
	if maxFree < 1 {
		maxFree = 1
	}
	if !warpFront {
		return 0, false
	}
	if maxTunnels <= 0 {
		return maxFree, true
	}
	if maxTunnels < 2 {
		return 0, false
	}
	freeLimit = maxFree
	if maxTunnels-1 < freeLimit {
		freeLimit = maxTunnels - 1
	}
	if freeLimit < 1 {
		freeLimit = 0
	}
	return freeLimit, true
}

// isTunnelObj 判断一个片段对象是否算隧道（lee 定版 2027-01-01）：
// 隧道 = 免费家宽 OpenVPN + WARP 前置 + 导入的 wireguard/masque/openvpn
// endpoints；普通 outbound（vless/vmess/hy2/tuic/anytls/ss/trojan/socks5
// 等，含 sing-box JSON / base64 订阅里的）不是隧道，不受隧道上限限制。
// endpoints 段本身就是隧道段；outbounds 段里若混有隧道类型也按隧道计。
func isTunnelObj(obj map[string]any, endpoint bool) bool {
	if endpoint {
		return true
	}
	t, _ := obj["type"].(string)
	switch strings.ToLower(strings.TrimSpace(t)) {
	case "wireguard", "masque", "warp", "openvpn", "openvpn-client", "tailscale", "amneziawg", "awg":
		return true
	}
	return false
}

// countTunnels 只数隧道类（status 的 active_tunnels 用同一口径）。
func countTunnels(frag *Fragment) int {
	if frag == nil {
		return 0
	}
	n := 0
	for _, ep := range frag.Endpoints {
		if isTunnelObj(ep, true) {
			n++
		}
	}
	for _, ob := range frag.Outbounds {
		if isTunnelObj(ob, false) {
			n++
		}
	}
	return n
}

// capFragmentTunnels 硬性限制同时运行的隧道数量，只截隧道类：
// 免费家宽 + WARP 前置 + 导入隧道 endpoints 合计不超过 max；
// 普通 outbound 全部保留，不占额度、不截断。
// 截断后按保留对象的 tag 重建节点列表，保证 endpoints / outbounds /
// nodes 与 HomeProxy UCI 段一致。
// 有任何一条保留对象的 detour 目标已被截掉时，直接丢弃该对象而不是改成
// 直连（WARP 强制前置，fail-closed）；普通节点本身不限量，但它依赖的
// 隧道前置被截掉时不能留悬空 detour。
func capFragmentTunnels(frag *Fragment, max int) {
	if frag == nil || max <= 0 {
		return
	}
	budget := max
	keptEndpoints := make([]map[string]any, 0, len(frag.Endpoints))
	for _, ep := range frag.Endpoints {
		if isTunnelObj(ep, true) {
			if budget <= 0 {
				continue
			}
			budget--
		}
		keptEndpoints = append(keptEndpoints, ep)
	}
	keptOutbounds := make([]map[string]any, 0, len(frag.Outbounds))
	for _, ob := range frag.Outbounds {
		if isTunnelObj(ob, false) {
			if budget <= 0 {
				continue
			}
			budget--
		}
		keptOutbounds = append(keptOutbounds, ob)
	}

	// detour 目标不在保留对象里就丢弃（fail-closed），迭代到稳定，
	// 链式依赖（A→B→被截的 C）也不能留悬空；唯一例外是 WARP 端点
	// 的 warp_detour 指向外部 HomeProxy 节点/组（非 homeip-* 标签）。
	for {
		keptTags := map[string]bool{}
		for _, ep := range keptEndpoints {
			if t := tunnelTag(ep); t != "" {
				keptTags[t] = true
			}
		}
		for _, ob := range keptOutbounds {
			if t := tunnelTag(ob); t != "" {
				keptTags[t] = true
			}
		}
		missingDetour := func(obj map[string]any) bool {
			d, _ := obj["detour"].(string)
			if d == "" || keptTags[d] {
				return false
			}
			if t := tunnelTag(obj); strings.HasPrefix(t, "homeip-warp-") && !strings.HasPrefix(d, "homeip-") {
				return false
			}
			return true
		}
		validEndpoints := make([]map[string]any, 0, len(keptEndpoints))
		for _, ep := range keptEndpoints {
			if !missingDetour(ep) {
				validEndpoints = append(validEndpoints, ep)
			}
		}
		validOutbounds := make([]map[string]any, 0, len(keptOutbounds))
		for _, ob := range keptOutbounds {
			if !missingDetour(ob) {
				validOutbounds = append(validOutbounds, ob)
			}
		}
		if len(validEndpoints) == len(keptEndpoints) && len(validOutbounds) == len(keptOutbounds) {
			break
		}
		keptEndpoints, keptOutbounds = validEndpoints, validOutbounds
	}

	keptTags := map[string]bool{}
	for _, ep := range keptEndpoints {
		if t := tunnelTag(ep); t != "" {
			keptTags[t] = true
		}
	}
	for _, ob := range keptOutbounds {
		if t := tunnelTag(ob); t != "" {
			keptTags[t] = true
		}
	}
	keptNodes := make([]NodeMeta, 0, len(frag.Nodes))
	seen := map[string]bool{}
	for _, n := range frag.Nodes {
		if !keptTags[n.Tag] || seen[n.Tag] {
			continue
		}
		seen[n.Tag] = true
		keptNodes = append(keptNodes, n)
	}
	frag.Endpoints = keptEndpoints
	frag.Outbounds = keptOutbounds
	frag.Nodes = keptNodes
}

// applyWarpDetour 让 WARP 端点经已有 HomeProxy 节点/组出站（例如网络直连
// Cloudflare MASQUE 被阻断时，用 warp_detour 指定一个可用节点）。
func applyWarpDetour(frag *Fragment, detour string) {
	detour = strings.TrimSpace(detour)
	if frag == nil || detour == "" {
		return
	}
	for _, ep := range frag.Endpoints {
		if t, _ := ep["tag"].(string); strings.HasPrefix(t, "homeip-warp-") {
			ep["detour"] = detour
		}
	}
}

func tunnelTag(obj map[string]any) string {
	if obj == nil {
		return ""
	}
	s, _ := obj["tag"].(string)
	return strings.TrimSpace(s)
}

// buildFree 是 CSV 包装，解析后交给 buildFreeNodes。
func buildFree(csvBody string, src string, names *tagNamer, frag *Fragment, freeLimit int, useWarp bool) error {
	nodes, err := parseVPNGateCSV(csvBody)
	if err != nil {
		return err
	}
	_, err = buildFreeNodes(nodes, src, names, frag, freeLimit, useWarp)
	return err
}

// buildFreeNodes 免费家宽（默认选台设置）：WARP 端点 + 每台 VPNGate 一个 openvpn-client 端点。
func buildFreeNodes(nodes []FreeNode, src string, names *tagNamer, frag *Fragment, freeLimit int, useWarp bool) (int, error) {
	return buildFreeNodesSelect(nodes, src, names, frag, freeLimit, useWarp, defaultConfig())
}

// buildFreeNodesSelect 同上，选台按 cfg 的 select_* 设置（稳定榜/国家/风险等）。
func buildFreeNodesSelect(nodes []FreeNode, src string, names *tagNamer, frag *Fragment, freeLimit int, useWarp bool, cfg Config) (int, error) {
	if !useWarp {
		return 0, fmt.Errorf("WARP 前置是免费家宽必需项，拒绝直连 VPNGate")
	}
	if freeLimit < 1 {
		return 0, fmt.Errorf("免费家宽名额为 0（max_tunnels 至少为 2 才能容纳 WARP + 1 台 VPNGate）")
	}
	// 先按选台设置排全部候选（稳定榜/纯净/速度竞争），再逐台解析，
	// 直到真正加入 freeLimit 台为止；坏配置只跳过自己，不会占掉名额。
	nodes = selectFreeNodes(nodes, cfg, freeLimit)
	if len(nodes) == 0 {
		return 0, fmt.Errorf("清单里没有可用节点")
	}
	warpTag := names.make("warp", "front")
	frag.Endpoints = append(frag.Endpoints, warpEndpoint(warpTag))
	added := 0
	for _, n := range nodes {
		if freeLimit > 0 && added >= freeLimit {
			break
		}
		cc := strings.ToUpper(n.CountryShort)
		if cc == "" {
			cc = "XX"
		}
		tag := names.make("free", cc+"-"+n.IP)
		ep, ok, err := buildOpenVPNEndpoint(n, tag, warpTag)
		if err != nil || !ok {
			continue
		}
		frag.Endpoints = append(frag.Endpoints, ep)
		port := n.Port
		if o, ok := ep["openvpn"].(map[string]any); ok {
			if ts, ok := o["server_port"].(int); ok && ts > 0 {
				port = ts
			}
		}
		meta := NodeMeta{Tag: tag, Kind: "free",
			Label: fmt.Sprintf("免费家宽 %s %s", cc, n.IP), Country: cc, Server: n.IP, Port: port}
		if n.CleanKnown {
			clean := n.Clean
			meta.Clean = &clean
			meta.Label += fmt.Sprintf(" 纯净%d", clean)
		}
		if n.ResidentialKnown {
			res := n.Residential
			meta.Residential = &res
			if res {
				meta.Label += " 住宅"
			} else {
				meta.Label += " 机房"
			}
		}
		if n.UptimeMs > 0 {
			days := float64(n.UptimeMs) / 86400000
			meta.UptimeDays = &days
			score := stableScore(n)
			meta.StableScore = &score
		}
		frag.Nodes = append(frag.Nodes, meta)
		added++
	}
	if added == 0 {
		return 0, fmt.Errorf("清单节点全部解析失败")
	}
	frag.Sources = append(frag.Sources, selectSummary(cfg, freeLimit))
	label := fmt.Sprintf("VPNGate %d 台", added)
	if useWarp {
		label += " + WARP(MASQUE/H2)"
	}
	frag.Sources = append(frag.Sources, label+" 来源 "+src)
	return added, nil
}

// buildSubscription 配对订阅或导入订阅：解析成 sing-box outbounds + endpoints。
// 链式前置（dialer-proxy/detour）按订阅内名字解析成 homeip tag；
// 解析不到前置的节点直接跳过，绝不生成悬空 detour 拖垮整个 HomeProxy 配置。
func buildSubscription(body, srcURL, kind string, names *tagNamer, frag *Fragment) (added int, skipped int, err error) {
	proxies, rawOutbounds, rawEndpoints, skipped := parseSubscriptionText(body)
	if len(proxies) == 0 && len(rawOutbounds) == 0 && len(rawEndpoints) == 0 {
		if strings.Contains(body, "proxies:") {
			if skipped == 0 {
				return 0, skipped, fmt.Errorf("认出 Clash/Mihomo YAML，但 proxies 段里没有节点（只有分组/规则或节点在 proxy-providers 里，homeip 不解析）")
			}
			return 0, skipped, fmt.Errorf("认出 Clash/Mihomo YAML，但里面的节点类型都不支持或字段不全（跳过 %d）", skipped)
		}
		return 0, skipped, fmt.Errorf("订阅里没认出节点")
	}
	// 第一遍：给每个节点发 tag 并登记名字→tag，供链式前置解析
	labelTag := map[string]string{}
	proxyTags := make([]string, len(proxies))
	for i, p := range proxies {
		name := p.Name
		if name == "" {
			name = fmt.Sprintf("%s-%d", p.Type, i+1)
		}
		proxyTags[i] = names.make(kind, name)
		if _, exists := labelTag[name]; !exists {
			labelTag[name] = proxyTags[i]
		}
	}
	assignTags := func(nodes []importedNode) []string {
		tags := make([]string, len(nodes))
		for i, n := range nodes {
			label := n.Label
			if label == "" {
				label = fmt.Sprintf("%v-%d", n.Obj["type"], i+1)
			}
			tags[i] = names.make(kind, label)
			if _, exists := labelTag[label]; !exists {
				labelTag[label] = tags[i]
			}
		}
		return tags
	}
	outboundTags := assignTags(rawOutbounds)
	endpointTags := assignTags(rawEndpoints)
	// 前置解析：名字在订阅内才算数；指向自己或找不到都跳过该节点
	resolveDetour := func(dialer, selfTag string) (string, bool) {
		if dialer == "" {
			return "", true
		}
		tag, ok := labelTag[dialer]
		if !ok || tag == selfTag {
			return "", false
		}
		return tag, true
	}
	for i, p := range proxies {
		name := p.Name
		if name == "" {
			name = fmt.Sprintf("%s-%d", p.Type, i+1)
		}
		o := proxyToOutbound(p, proxyTags[i])
		if o == nil {
			skipped++
			continue
		}
		if detour, ok := resolveDetour(p.Dialer, proxyTags[i]); ok {
			if detour != "" {
				o["detour"] = detour
			}
		} else {
			skipped++
			continue
		}
		frag.Outbounds = append(frag.Outbounds, o)
		frag.Nodes = append(frag.Nodes, NodeMeta{Tag: proxyTags[i], Kind: kind, Label: name, Server: p.Server, Port: p.Port})
		added++
	}
	addRaw := func(nodes []importedNode, tags []string, isEndpoint bool) {
		for i, n := range nodes {
			label := n.Label
			if label == "" {
				label = fmt.Sprintf("%v-%d", n.Obj["type"], i+1)
			}
			detour, ok := resolveDetour(n.Dialer, tags[i])
			if !ok {
				skipped++
				continue
			}
			o := make(map[string]any, len(n.Obj)+2)
			for k, v := range n.Obj {
				o[k] = v
			}
			o["tag"] = tags[i]
			if detour != "" {
				o["detour"] = detour
			}
			if isEndpoint {
				frag.Endpoints = append(frag.Endpoints, o)
			} else {
				frag.Outbounds = append(frag.Outbounds, o)
			}
			frag.Nodes = append(frag.Nodes, NodeMeta{Tag: tags[i], Kind: kind, Label: label, Server: n.Server, Port: n.Port})
			added++
		}
	}
	addRaw(rawEndpoints, endpointTags, true)
	addRaw(rawOutbounds, outboundTags, false)
	if added > 0 {
		frag.Sources = append(frag.Sources, fmt.Sprintf("%s 节点 %d 个（跳过 %d）来源 %s", kind, added, skipped, srcURL))
	}
	return added, skipped, nil
}

func writeJSONAtomic(path string, v any) error {
	if err := os.MkdirAll(dirOf(path), 0o755); err != nil {
		return err
	}
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, append(b, '\n'), 0o600); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

func dirOf(p string) string {
	if i := strings.LastIndex(p, "/"); i > 0 {
		return p[:i]
	}
	return "."
}

// refresh 组合免费家宽 + 配对 + 导入订阅，写片段并按需重载 HomeProxy。
// refresh 刷新并验活：死免费台排除后补位重刷（最多 3 轮，候选池实际扩大到约 3 倍），
// 导入死节点沉底标注。验不了（核心没起/CSV 模式）就标注未验，不假装可用。
func refresh(cfg Config, csvOverride string) (*Fragment, error) {
	exclude := map[string]bool{}
	var frag *Fragment
	var err error
	for round := 0; round < 3; round++ {
		frag, err = refreshOnce(cfg, csvOverride, exclude)
		if frag == nil || len(frag.Nodes) == 0 || csvOverride != "" {
			return frag, err
		}
		deadFree := verifyFragmentAlive(cfg, frag)
		if len(deadFree) == 0 || round == 2 {
			break
		}
		for _, ip := range deadFree {
			exclude[ip] = true
		}
		log.Printf("刷新验活: %d 台免费家宽不通，排除补位重刷（第 %d 轮）", len(deadFree), round+2)
	}
	if frag != nil && len(frag.Nodes) > 0 && csvOverride == "" {
		// 验活标注/排序写回片段并同步
		if werr := writeJSONAtomic(cfg.FragmentPath(), frag); werr == nil && cfg.HomeproxyUCI {
			if changed, serr := syncHomeproxyNodes(frag, cfg); serr == nil && changed && cfg.HomeproxyReload {
				_ = reloadHomeproxy()
				_ = waitForHomeproxyReady(cfg, 40*time.Second)
			}
		}
	}
	return frag, err
}

// verifyFragmentAlive 经 Clash API 并行验活片段节点，标注 Alive 并按
// 活 > 未验 > 死排序；返回死的免费台 IP（供补位排除）。
func verifyFragmentAlive(cfg Config, frag *Fragment) []string {
	info, ierr := loadHomeproxyInfo()
	if ierr != nil || !homeproxyRunning() {
		for i := range frag.Nodes {
			frag.Nodes[i].AliveNote = "未验活（HomeProxy 核心未运行）"
		}
		frag.Sources = append(frag.Sources, "刷新验活跳过：HomeProxy 核心未运行，节点未验活")
		return nil
	}
	_ = waitForClashAPI(info, 15*time.Second)
	testURL := cfg.SpeedtestURL
	if testURL == "" {
		testURL = "https://cp.cloudflare.com/generate_204"
	}
	// 10s 上限：死节点快失败，不拖长刷新；活台握手慢的靠补位轮次兜底
	res, errs := preScreenHomeipNodes(cfg, info, frag.Nodes, testURL, 10000)
	var deadFree []string
	alive, dead := 0, 0
	for i := range frag.Nodes {
		n := &frag.Nodes[i]
		if d, ok := res[n.Tag]; ok {
			t := true
			n.Alive = &t
			n.AliveNote = fmt.Sprintf("验活通过 %dms", d)
			alive++
		} else if e, ok := errs[n.Tag]; ok && !preScreenUsable(e) {
			f := false
			n.Alive = &f
			n.AliveNote = "验活失败: " + e.Error()
			dead++
			if n.Kind == "free" && n.Server != "" {
				deadFree = append(deadFree, n.Server)
			}
		} else {
			n.AliveNote = "未验活（测速接口不认识该节点）"
		}
	}
	sortNodesByAlive(frag)
	frag.Sources = append(frag.Sources, fmt.Sprintf("刷新验活：活 %d 台、死 %d 台（死的沉底，免费死台已排除补位）", alive, dead))
	return deadFree
}

// sortNodesByAlive 活 > 未验 > 死，同档保持原顺序。
func sortNodesByAlive(frag *Fragment) {
	rank := func(n NodeMeta) int {
		if n.Alive == nil {
			return 1
		}
		if *n.Alive {
			return 0
		}
		return 2
	}
	sort.SliceStable(frag.Nodes, func(i, j int) bool { return rank(frag.Nodes[i]) < rank(frag.Nodes[j]) })
}

func refreshOnce(cfg Config, csvOverride string, excludeIPs map[string]bool) (*Fragment, error) {
	names := newTagNamer()
	frag := &Fragment{GeneratedAt: time.Now().Format(time.RFC3339), Version: version, Nodes: []NodeMeta{}}
	var errs []string
	ctx := context.Background()
	if cfg.IncludeFree {
		freeLimit, useWarp := effectiveFreePlan(cfg.MaxFreeNodes, cfg.MaxTunnels, cfg.WarpFront)
		if !useWarp || freeLimit < 1 {
			if !cfg.WarpFront {
				errs = append(errs, "免费家宽: warp_front=0，WARP 前置是必需项，拒绝直连 VPNGate，已跳过免费家宽")
			} else {
				errs = append(errs, "免费家宽: max_tunnels 至少为 2 才能容纳 WARP 前置 + 1 台 VPNGate，已跳过免费家宽")
			}
		} else {
			var nodes []FreeNode
			src := ""
			if csvOverride != "" {
				b, err := os.ReadFile(csvOverride)
				if err != nil {
					errs = append(errs, "读取 CSV 失败: "+err.Error())
				} else if ns, perr := parseVPNGateCSV(string(b)); perr != nil {
					errs = append(errs, "解析 CSV 失败: "+perr.Error())
				} else {
					nodes, src = ns, csvOverride
				}
			} else {
				// 优先节点浏览器排行源，失败回退 VPNGate 六源；两者都失败才记错
				var rankErr error
				if cfg.RankURL != "" {
					if ns, s, err := fetchRankNodes(ctx, cfg.RankURL); err == nil {
						nodes, src = ns, s
					} else {
						rankErr = err
					}
				}
				if nodes == nil {
					b, s, err := fetchVPNGateCSV(ctx, cfg.CachePath())
					if err != nil {
						if rankErr != nil {
							errs = append(errs, "节点浏览器: "+rankErr.Error())
						}
						errs = append(errs, err.Error())
					} else if ns, perr := parseVPNGateCSV(b); perr != nil {
						if rankErr != nil {
							errs = append(errs, "节点浏览器: "+rankErr.Error())
						}
						errs = append(errs, "解析 CSV 失败: "+perr.Error())
					} else {
						nodes, src = ns, s
					}
				}
			}
			if nodes != nil && len(excludeIPs) > 0 {
				kept := nodes[:0]
				for _, n := range nodes {
					if !excludeIPs[n.IP] {
						kept = append(kept, n)
					}
				}
				nodes = kept
			}
			if nodes != nil {
				// 纯净度多源竞争：ono/mi99 data.json 只叠排序信号，拉不到退回速度排序，不记硬错误
				if len(cfg.PurityURLs) > 0 && csvOverride == "" {
					if purity, used, perr := fetchPurity(ctx, cfg.PurityURLs); perr == nil {
						savePurityCache(cfg, purity)
						hit := applyPurity(nodes, purity)
						frag.Sources = append(frag.Sources, fmt.Sprintf("纯净度排序命中 %d/%d 台（来源 %s）", hit, len(nodes), strings.Join(used, " ")))
					} else if cached := loadPurityCache(cfg); len(cached) > 0 {
						hit := applyPurity(nodes, cached)
						frag.Sources = append(frag.Sources, fmt.Sprintf("纯净度源拉不到，用上次缓存命中 %d/%d 台（%s）", hit, len(nodes), perr.Error()))
					} else {
						frag.Sources = append(frag.Sources, "纯净度源不可用，已按速度/评分排序（"+perr.Error()+"）")
					}
				}
				if _, err := buildFreeNodesSelect(nodes, src, names, frag, freeLimit, useWarp, cfg); err != nil {
					errs = append(errs, "免费家宽: "+err.Error())
				} else if fragHasWarp(frag) {
					// 配置的 warp_detour 可能因订阅刷新改了标签而失效；自动回退到可达节点
					prev := ""
					if b, err := os.ReadFile(cfg.FragmentPath()); err == nil {
						old := Fragment{}
						if json.Unmarshal(b, &old) == nil {
							prev = old.WarpDetour
							if prev == "" {
								prev = warpDetourOf(&old)
							}
						}
					}
					chosen, note := applyWarpDetourWithFallback(cfg, frag, prev, "")
					if note != "" {
						log.Printf("WARP 前置 detour=%q：%s", chosen, note)
					}
				}
			}
		}
	}
	if cfg.PairingURL != "" {
		body, err := fetchSubscription(cfg.PairingURL)
		if err != nil {
			errs = append(errs, "配对订阅: "+err.Error())
		} else if n, sk, err := buildSubscription(body, cfg.PairingURL, "panel", names, frag); err != nil {
			errs = append(errs, "配对订阅: "+err.Error())
		} else if n > 0 {
			_ = sk
		}
	}
	for _, u := range cfg.SubscriptionURLs {
		body, err := fetchSubscription(u)
		if err != nil {
			errs = append(errs, "导入订阅: "+err.Error())
			continue
		}
		if _, _, err := buildSubscription(body, u, "import", names, frag); err != nil {
			errs = append(errs, "导入订阅: "+err.Error())
		}
	}
	nodesBeforeCap := len(frag.Nodes)
	tunnelsBeforeCap := countTunnels(frag)
	capFragmentTunnels(frag, cfg.MaxTunnels)
	_, availMB := readMemInfoMB()
	if capN := memoryDegradeCap(cfg.MaxTunnels, availMB); capN > 0 {
		capFragmentTunnels(frag, capN)
		frag.Sources = append(frag.Sources, fmt.Sprintf("内存可用仅 %dMB，已自动把同时运行隧道降级到 %d 条（只降隧道类，普通节点不限）", availMB, capN))
	}
	if dropped := nodesBeforeCap - len(frag.Nodes); dropped > 0 {
		// 只截隧道类（免费家宽 + WARP 前置 + 导入 wireguard/masque/openvpn），
		// 普通节点不限量；截断必须明说，不能装作全导入了
		tunnelDropped := tunnelsBeforeCap - countTunnels(frag)
		msg := fmt.Sprintf("隧道上限 %d 条，本次截断 %d 条隧道（隧道 = 免费家宽 + WARP 前置 1 条 + 导入隧道类；普通节点 vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 不限量、不截断。要留导入隧道请调大 max_tunnels 或减少免费台数）", cfg.MaxTunnels, tunnelDropped)
		if dropped > tunnelDropped {
			msg += fmt.Sprintf("；另有 %d 个节点因依赖的隧道前置被截断而一并去掉（不能留悬空 detour）", dropped-tunnelDropped)
		}
		frag.Sources = append(frag.Sources, msg)
	}
	if len(frag.Nodes) == 0 {
		// 全部失败：保留旧片段，避免 HomeProxy 被重载成空节点
		if b, err := os.ReadFile(cfg.FragmentPath()); err == nil && len(b) > 0 {
			return frag, fmt.Errorf("本次刷新没有拿到节点，已保留旧片段：%s", strings.Join(errs, "；"))
		}
		return frag, fmt.Errorf("没有拿到任何节点：%s", strings.Join(errs, "；"))
	}
	oldFrag, _ := os.ReadFile(cfg.FragmentPath())
	if err := writeJSONAtomic(cfg.FragmentPath(), frag); err != nil {
		return frag, err
	}
	newFrag, _ := os.ReadFile(cfg.FragmentPath())
	fragChanged := !bytes.Equal(oldFrag, newFrag)
	needReload := false
	if cfg.HomeproxyUCI {
		if err := homeproxyPatchInstalled(); err != nil {
			errs = append(errs, err.Error())
		} else if changed, err := syncHomeproxyNodes(frag, cfg); err != nil {
			errs = append(errs, "写入 HomeProxy 节点: "+err.Error())
		} else if changed {
			needReload = true
		}
	}
	if cfg.HomeproxyReload && (needReload || fragChanged) {
		if err := reloadHomeproxy(); err != nil {
			errs = append(errs, "重载 HomeProxy: "+err.Error())
		}
		if err := waitForHomeproxyReady(cfg, 40*time.Second); err != nil {
			errs = append(errs, "HomeProxy 就绪等待: "+err.Error())
		}
	}
	if len(errs) > 0 {
		return frag, fmt.Errorf("部分来源失败：%s", strings.Join(errs, "；"))
	}
	return frag, nil
}

// reloadHomeproxy 重载正在运行的 HomeProxy；没装不算错误。服务掉线时先启动，
// 重载失败或掉线时也尝试拉起，避免刷新把 HomeProxy 留在非活动状态。
func reloadHomeproxy() error {
	if fi, err := os.Stat("/etc/init.d/homeproxy"); err != nil || fi.IsDir() {
		return nil
	}
	if !homeproxyRunning() {
		return startHomeproxy()
	}
	ctx, cancel := context.WithTimeout(context.Background(), 120*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/etc/init.d/homeproxy", "reload")
	out, err := cmd.CombinedOutput()
	if err != nil {
		_ = startHomeproxy()
		return fmt.Errorf("reload HomeProxy 失败: %v: %s", err, strings.TrimSpace(string(out)))
	}
	if err := waitForHomeproxyRunning(30 * time.Second); err != nil {
		_ = startHomeproxy()
		return err
	}
	return nil
}

// homeproxyRunning 检查 HomeProxy 服务是否在运行。
func homeproxyRunning() bool {
	if fi, err := os.Stat("/etc/init.d/homeproxy"); err != nil || fi.IsDir() {
		return false
	}
	return exec.Command("/etc/init.d/homeproxy", "running").Run() == nil
}

// startHomeproxy 启动 HomeProxy 并等待它进入运行状态。
func startHomeproxy() error {
	if fi, err := os.Stat("/etc/init.d/homeproxy"); err != nil || fi.IsDir() {
		return nil
	}
	out, err := exec.Command("/etc/init.d/homeproxy", "start").CombinedOutput()
	if err != nil {
		return fmt.Errorf("start HomeProxy 失败: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return waitForHomeproxyRunning(30 * time.Second)
}

// waitForHomeproxyRunning 等待 HomeProxy 进入运行状态。
func waitForHomeproxyRunning(timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		if homeproxyRunning() {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("等待 HomeProxy 服务启动超时")
		}
		time.Sleep(time.Second)
	}
}

// waitForClashAPI 等待 HomeProxy 的 Clash API 可用。
func waitForClashAPI(info homeproxyInfo, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		if _, err := clashProxies(info); err == nil {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("等待 HomeProxy Clash API 超时")
		}
		time.Sleep(time.Second)
	}
}

// waitForHomeproxyReady 等待 HomeProxy 服务、Clash API 与 homeip-out 组就绪。
func waitForHomeproxyReady(cfg Config, timeout time.Duration) error {
	if err := waitForHomeproxyRunning(timeout); err != nil {
		return err
	}
	info, err := loadHomeproxyInfo()
	if err != nil {
		return err
	}
	if err := waitForClashAPI(info, timeout); err != nil {
		return err
	}
	deadline := time.Now().Add(timeout)
	for {
		proxies, err := clashProxies(info)
		if err == nil {
			if _, ok := proxies["homeip-out"]; ok {
				return nil
			}
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("等待 HomeProxy homeip-out 组就绪超时")
		}
		time.Sleep(time.Second)
	}
}

// panelBaseToken 从自家面板短链 https://host/s/<token> 解析面板地址与令牌。
var subLinkRe = regexp.MustCompile(`^(https?://[^/]+)/s/([A-Za-z0-9_-]{16,64})`)

func panelBaseToken(subURL string) (string, string, bool) {
	m := subLinkRe.FindStringSubmatch(strings.TrimSpace(subURL))
	if m == nil {
		return "", "", false
	}
	return m[1], m[2], true
}

// ensureHomeproxyRunning 确保 HomeProxy 服务正在运行（必要时启动）。
func ensureHomeproxyRunning(timeout time.Duration) error {
	if homeproxyRunning() {
		return nil
	}
	return startHomeproxy()
}
