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
	"sync"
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
	Warp        bool     `json:"warp,omitempty"`         // 导入 WARP 类节点（WG/MASQUE/AmneziaWG）
	Role        string   `json:"role,omitempty"`         // WARP 角色：front=CN 只作前置 / exit=非 CN 直连出口 / unknown=国家未知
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
			if t := tunnelTag(obj); isBuiltinWarpFrontTag(t) && !strings.HasPrefix(d, "homeip-") {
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

// applyWarpDetour 让内置 WARP 前置经已有 HomeProxy 节点/组出站（例如网络直连
// Cloudflare MASQUE 被阻断时，用 warp_detour 指定一个可用节点）。
// 只作用于内置前置：导入 CN WARP 前置（homeip-warp-cnfront-*）是直连拨号通道，
// 不能再被 warp_detour 套一层。
func applyWarpDetour(frag *Fragment, detour string) {
	detour = strings.TrimSpace(detour)
	if frag == nil || detour == "" {
		return
	}
	for _, ep := range frag.Endpoints {
		if t, _ := ep["tag"].(string); isBuiltinWarpFrontTag(t) {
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
	frag.Sources = append(frag.Sources, label+" 来源 "+maskSourceURL(src))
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
	// WARP 分类（lee 定版）：CN WARP 只作前置、国家未知不进自动组，
	// 两者的 tag 都用 homeip-warp- 前缀，生成器据此排除进出口组；
	// 非 CN WARP 可直连当出口，正常 tag 进组并如实标注。
	type warpInfo struct {
		isWarp  bool
		country string
		role    string
	}
	classify := func(nodes []importedNode) []warpInfo {
		infos := make([]warpInfo, len(nodes))
		for i, n := range nodes {
			infos[i].isWarp, infos[i].country, infos[i].role = classifyWarpNode(n.Label, n.Server, n.Obj)
		}
		return infos
	}
	outboundWarp := classify(rawOutbounds)
	endpointWarp := classify(rawEndpoints)
	assignTags := func(nodes []importedNode, infos []warpInfo) []string {
		tags := make([]string, len(nodes))
		for i, n := range nodes {
			label := n.Label
			if label == "" {
				label = fmt.Sprintf("%v-%d", n.Obj["type"], i+1)
			}
			switch infos[i].role {
			case warpRoleFront:
				tags[i] = names.make("warp", "cnfront-"+label)
			case warpRoleUnknown:
				tags[i] = names.make("warp", "unknown-"+label)
			default:
				tags[i] = names.make(kind, label)
			}
			if _, exists := labelTag[label]; !exists {
				labelTag[label] = tags[i]
			}
		}
		return tags
	}
	outboundTags := assignTags(rawOutbounds, outboundWarp)
	endpointTags := assignTags(rawEndpoints, endpointWarp)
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
	warpFront, warpExit, warpUnknown := 0, 0, 0
	addRaw := func(nodes []importedNode, tags []string, infos []warpInfo, isEndpoint bool) {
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
			meta := NodeMeta{Tag: tags[i], Kind: kind, Label: label, Server: n.Server, Port: n.Port}
			if infos[i].isWarp {
				meta.Warp = true
				meta.Role = infos[i].role
				meta.Country = infos[i].country
				meta.Label = label + warpRoleLabel(infos[i].country, infos[i].role)
				switch infos[i].role {
				case warpRoleFront:
					warpFront++
				case warpRoleExit:
					warpExit++
				case warpRoleUnknown:
					warpUnknown++
				}
			}
			frag.Nodes = append(frag.Nodes, meta)
			added++
		}
	}
	addRaw(rawEndpoints, endpointTags, endpointWarp, true)
	addRaw(rawOutbounds, outboundTags, outboundWarp, false)
	if added > 0 {
		frag.Sources = append(frag.Sources, fmt.Sprintf("%s 节点 %d 个（跳过 %d）来源 %s", kind, added, skipped, maskSourceURL(srcURL)))
	}
	if warpFront+warpExit+warpUnknown > 0 {
		frag.Sources = append(frag.Sources, fmt.Sprintf(
			"WARP 分类：CN 前置 %d 个（只作 VPNGate 家宽前置候选，不进出口组、不冒充家宽）、非 CN 直连出口 %d 个、国家未知 %d 个（未进自动组，判不出不假装）",
			warpFront, warpExit, warpUnknown))
	}
	return added, skipped, nil
}

// maskSourceURL 来源行打码：只留 scheme://host/path，query 里 token/key/
// secret/password/auth 等值掩码，订阅 token 绝不明文进来源/状态/页面。
var sourceSecretRe = regexp.MustCompile(`(?i)(token|key|secret|password|passwd|auth|access_token|api_key)=[^&\s"']+`)

func maskSourceURL(u string) string {
	return sourceSecretRe.ReplaceAllString(u, "$1=***")
}

func scrubSources(frag *Fragment) {
	for i := range frag.Sources {
		frag.Sources[i] = maskSourceURL(frag.Sources[i])
	}
}

// fragSemanticEqual 比较旧片段与新片段的实质内容（忽略生成时间/来源/说明）。
func fragSemanticEqual(oldJSON []byte, frag *Fragment) bool {
	if len(oldJSON) == 0 {
		return false
	}
	var old Fragment
	if json.Unmarshal(oldJSON, &old) != nil {
		return false
	}
	norm := func(f Fragment) []byte {
		f.GeneratedAt, f.Sources, f.WarpDetourNote = "", nil, ""
		for i := range f.Nodes {
			f.Nodes[i].Alive, f.Nodes[i].AliveNote = nil, ""
		}
		b, _ := json.Marshal(f)
		return b
	}
	return bytes.Equal(norm(old), norm(*frag))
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
// 提速口径（lee 定版：死节点快失败、别浪费接入时间、刷新目标 60 秒内）：
// 拉源/纯净/订阅只拉一次且并行，补位轮次复用同一批输入，不再每轮重拉、
// 重做 detour 回退；验活并发 6、单台 8 秒上限；总时长超预算就先交当前
// 活台结果，不再补位拖长。各阶段耗时写进来源，真机能看哪段慢。
const (
	refreshBudget  = 60 * time.Second
	aliveTimeoutMs = 15000
)

type refreshTiming struct {
	start  time.Time
	stages []string
}

func (t *refreshTiming) add(name string, d time.Duration) {
	t.stages = append(t.stages, fmt.Sprintf("%s %.1fs", name, d.Seconds()))
}

func (t *refreshTiming) summary() string {
	return fmt.Sprintf("刷新耗时：%s，总计 %.1fs（预算 %ds）",
		strings.Join(t.stages, "、"), time.Since(t.start).Seconds(), int(refreshBudget.Seconds()))
}

type subBody struct {
	url, kind, body string
	err             error
}

// refreshInputs 一次刷新只拉一遍的输入，补位轮次全部复用。
type refreshInputs struct {
	nodes      []FreeNode
	src        string
	freeErrs   []string
	purityNote string
	subs       []subBody
	detourDone bool
	detourTag  string
	detourNote string
}

// fetchRefreshInputs 并行拉免费源、纯净度、全部订阅；纯净度拉完叠到节点上。
func fetchRefreshInputs(cfg Config, csvOverride string, timing *refreshTiming) *refreshInputs {
	in := &refreshInputs{}
	ctx := context.Background()
	type purityRes struct {
		m    map[string]purityInfo
		used []string
		err  error
		dur  time.Duration
	}
	purityCh := make(chan purityRes, 1)
	freeCh := make(chan time.Duration, 1)
	subCh := make(chan time.Duration, 1)

	go func() {
		start := time.Now()
		if len(cfg.PurityURLs) == 0 || csvOverride != "" || !cfg.IncludeFree {
			purityCh <- purityRes{dur: 0}
			return
		}
		m, used, err := fetchPurity(ctx, cfg.PurityURLs)
		purityCh <- purityRes{m, used, err, time.Since(start)}
	}()
	go func() {
		start := time.Now()
		defer func() { freeCh <- time.Since(start) }()
		if !cfg.IncludeFree {
			return
		}
		if csvOverride != "" {
			b, err := os.ReadFile(csvOverride)
			if err != nil {
				in.freeErrs = append(in.freeErrs, "读取 CSV 失败："+shortErrCN(err))
			} else if ns, perr := parseVPNGateCSV(string(b)); perr != nil {
				in.freeErrs = append(in.freeErrs, "解析 CSV 失败："+shortErrCN(perr))
			} else {
				in.nodes, in.src = ns, csvOverride
			}
			return
		}
		var rankErr error
		if cfg.RankURL != "" {
			if ns, s, err := fetchRankNodes(ctx, cfg.RankURL); err == nil {
				in.nodes, in.src = ns, s
				return
			} else {
				rankErr = err
			}
		}
		b, s, err := fetchVPNGateCSV(ctx, cfg.CachePath())
		if err != nil {
			if rankErr != nil {
				in.freeErrs = append(in.freeErrs, "节点浏览器："+shortErrCN(rankErr))
			}
			in.freeErrs = append(in.freeErrs, err.Error())
		} else if ns, perr := parseVPNGateCSV(b); perr != nil {
			if rankErr != nil {
				in.freeErrs = append(in.freeErrs, "节点浏览器："+shortErrCN(rankErr))
			}
			in.freeErrs = append(in.freeErrs, "解析 CSV 失败: "+perr.Error())
		} else {
			in.nodes, in.src = ns, s
		}
	}()
	go func() {
		start := time.Now()
		defer func() { subCh <- time.Since(start) }()
		type job struct{ url, kind string }
		var jobs []job
		if cfg.PairingURL != "" {
			jobs = append(jobs, job{cfg.PairingURL, "panel"})
		}
		for _, u := range cfg.SubscriptionURLs {
			jobs = append(jobs, job{u, "import"})
		}
		in.subs = make([]subBody, len(jobs))
		var wg sync.WaitGroup
		for i, j := range jobs {
			wg.Add(1)
			go func(i int, j job) {
				defer wg.Done()
				body, err := fetchSubscription(j.url)
				in.subs[i] = subBody{url: j.url, kind: j.kind, body: body, err: err}
			}(i, j)
		}
		wg.Wait()
	}()

	freeDur := <-freeCh
	pr := <-purityCh
	subDur := <-subCh
	if cfg.IncludeFree {
		timing.add("拉源", freeDur)
	}
	if len(cfg.PurityURLs) > 0 && csvOverride == "" && cfg.IncludeFree {
		timing.add("纯净度", pr.dur)
		if in.nodes != nil {
			// 先叠持久缓存、再叠本次新数据：新表对某台没纯净分时
			// 缓存的分还在，不让纯净度列整片变空。命中按有纯净分计，
			// 只在表里出现但无分不算命中（旧口径把无分也算命中误导）。
			cached := loadPurityCache(cfg)
			if len(cached) > 0 {
				applyPurity(in.nodes, cached)
			}
			if pr.err == nil {
				savePurityCache(cfg, pr.m)
				applyPurity(in.nodes, pr.m)
				in.purityNote = fmt.Sprintf("纯净度命中 %d/%d 台（来源 %s）", countCleanKnown(in.nodes), len(in.nodes), strings.Join(pr.used, " "))
			} else if len(cached) > 0 {
				in.purityNote = fmt.Sprintf("纯净度源拉不到，用上次缓存命中 %d/%d 台（%s）", countCleanKnown(in.nodes), len(in.nodes), shortErrCN(pr.err))
			} else {
				in.purityNote = "纯净度源不可用且无缓存，已按速度/评分排序（" + shortErrCN(pr.err) + "）"
			}
		}
	}
	if len(in.subs) > 0 {
		timing.add("订阅", subDur)
	}
	return in
}

func refresh(cfg Config, csvOverride string) (*Fragment, error) {
	timing := &refreshTiming{start: time.Now()}
	in := fetchRefreshInputs(cfg, csvOverride, timing)
	exclude := map[string]bool{}
	var frag *Fragment
	var err error
	// 验活只排序标注，绝不排除/补位删台（fix8 真机：补位把 14 节点
	// 删到 5 个、刷新 2m2s）。节点全量保留，死的沉底标注。
	buildStart := time.Now()
	frag, err = refreshOnce(cfg, csvOverride, exclude, in)
	timing.add("选台重载", time.Since(buildStart))
	if frag != nil && len(frag.Nodes) > 0 && csvOverride == "" {
		aliveStart := time.Now()
		verifyFragmentAlive(cfg, frag)
		timing.add("验活", time.Since(aliveStart))
	}
	if frag != nil && len(frag.Nodes) > 0 {
		frag.Sources = append(frag.Sources, timing.summary())
		scrubSources(frag)
		if csvOverride == "" {
			if werr := writeJSONAtomic(cfg.FragmentPath(), frag); werr == nil && cfg.HomeproxyUCI {
				if changed, serr := syncHomeproxyNodes(frag, cfg); serr == nil && changed && cfg.HomeproxyReload {
					_ = reloadHomeproxy()
					_ = waitForHomeproxyReady(cfg, 15*time.Second)
				}
			}
		}
	}
	return frag, err
}

// verifyFragmentAlive 经 Clash API 并行验活片段节点，标注 Alive 并按
// 活 > 未验 > 死排序；返回死的免费台 IP（供补位排除）。
// CN WARP 前置不是出口，不验、不占验活时间。
func verifyFragmentAlive(cfg Config, frag *Fragment) []string {
	info, ierr := loadHomeproxyInfo()
	if ierr != nil || !homeproxyRunning() {
		for i := range frag.Nodes {
			frag.Nodes[i].AliveNote = "未验活（HomeProxy 核心未运行）"
		}
		frag.Sources = append(frag.Sources, "刷新验活跳过：HomeProxy 核心未运行，节点未验活")
		return nil
	}
	testURL := cfg.SpeedtestURL
	if testURL == "" {
		testURL = "https://cp.cloudflare.com/generate_204"
	}
	var targets []NodeMeta
	for _, n := range frag.Nodes {
		if n.Role == warpRoleFront {
			continue
		}
		targets = append(targets, n)
	}
	// 与真实测速同口径：预筛 15s（冷 OpenVPN 握手 5-13s，旧 8s 并发
	// 冷测把活台全误判死，真机活 0 死 14 而测速 745ms）。预筛全死时
	// 再串行真实预热复核前 6 台（同 speedtest 兜底），复核活的改判活，
	// 没复核到的标未验活、不当死台排除补位，避免误判驱动补位循环。
	// 核心刚重载时 Clash API 已通但新节点还没加载完，delay 必回 503
	// （真机 fix10：5 台并行预筛 HTTP 503）。先等目标 tag 出现在
	// /proxies 里再测；仍 503 的等 2 秒重试一次，不直接判死。
	_ = waitForClashNodes(info, targets, 15*time.Second)
	res, errs := preScreenHomeipNodes(cfg, info, targets, testURL, aliveTimeoutMs)
	var retry []NodeMeta
	for _, n := range targets {
		if e, ok := errs[n.Tag]; ok && isClash503(e) {
			retry = append(retry, n)
		}
	}
	if len(retry) > 0 {
		time.Sleep(2 * time.Second)
		_ = waitForClashNodes(info, retry, 10*time.Second)
		res2, errs2 := preScreenHomeipNodes(cfg, info, retry, testURL, aliveTimeoutMs)
		for t, d := range res2 {
			res[t] = d
			delete(errs, t)
		}
		for t, e := range errs2 {
			if _, ok := res[t]; !ok {
				errs[t] = e
			}
		}
	}
	// 预筛全失败多半是冷握手并发挤兑/前置未就绪，不等于全死（真机测速
	// 745ms 活台被 8s 并发预筛全判死）。同 speedtest 兜底：串行经
	// homeip-check-in 真实预热复核，至多 3 台、找到 1 台活即停；
	// 没复核到的标未验活，不冒充死台。绝不删台/补位。
	prescreenAllDead := len(targets) > 0 && len(res) == 0
	rechecked := map[string]bool{}
	if prescreenAllDead {
		checkPort := info.checkPort()
		if cfg.VerifyPort > 0 {
			checkPort = cfg.VerifyPort
		}
		tried := 0
		for _, n := range targets {
			if tried >= 3 || len(res) > 0 {
				break
			}
			if !isExitCandidate(n) {
				continue
			}
			tried++
			rechecked[n.Tag] = true
			if err := clashSelect(info, "homeip-out", n.Tag); err != nil {
				errs[n.Tag] = fmt.Errorf("串行复核选择节点失败：%s", shortErrCN(err))
				continue
			}
			start := time.Now()
			client := proxyClient(checkPort, 15*time.Second)
			if _, err := probeAnyURLWinner(client, 15*time.Second, append([]string{testURL}, speedtestFallbackURLs...)...); err == nil {
				res[n.Tag] = int(time.Since(start).Milliseconds())
				delete(errs, n.Tag)
			} else {
				errs[n.Tag] = fmt.Errorf("串行真实预热复核失败：%s", shortErrCN(err))
			}
		}
		if len(res) > 0 {
			_ = clashSelect(info, "homeip-out", "homeip-auto-out")
		}
	}
	var deadFree []string
	alive, dead := 0, 0
	for i := range frag.Nodes {
		n := &frag.Nodes[i]
		if n.Role == warpRoleFront {
			n.AliveNote = "CN WARP 只作前置，不验出口"
			continue
		}
		if d, ok := res[n.Tag]; ok {
			t := true
			n.Alive = &t
			n.AliveNote = fmt.Sprintf("验活通过 %dms", d)
			alive++
		} else if e, ok := errs[n.Tag]; ok && prescreenAllDead && !rechecked[n.Tag] {
			n.AliveNote = "未验活（并发预筛失败待真实测速：" + shortErrCN(e) + "）"
		} else if e, ok := errs[n.Tag]; ok && !preScreenUsable(e) {
			f := false
			n.Alive = &f
			n.AliveNote = "验活失败：" + shortErrCN(e)
			dead++
			if n.Kind == "free" && n.Server != "" {
				deadFree = append(deadFree, n.Server)
			}
		} else {
			n.AliveNote = "未验活（测速接口不认识该节点）"
		}
	}
	sortNodesByAlive(frag)
	frag.Sources = append(frag.Sources, fmt.Sprintf("刷新验活：活 %d 台、死 %d 台（死的沉底标注，不删台）", alive, dead))
	return deadFree
}

// sortNodesByAlive 活 > 未验 > 死，同档保持原顺序；
// CN WARP 前置不是出口，永远沉底，不占页面前排冒充可用出口。
func sortNodesByAlive(frag *Fragment) {
	rank := func(n NodeMeta) int {
		if n.Role == warpRoleFront {
			return 3
		}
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

// detour 失败冷却：回退失败后 10 分钟内刷新直接沿用上次/配置值，
// 不再每轮逐个候选重载实测拖时间（真机 503/504 反复重试的根源）。
type detourCooldown struct {
	Until int64  `json:"until"`
	Tag   string `json:"tag"`
	Note  string `json:"note"`
}

func detourCooldownPath(cfg Config) string { return cfg.TmpDir + "/detour-cooldown.json" }

func loadDetourCooldown(cfg Config) (detourCooldown, bool) {
	var c detourCooldown
	b, err := os.ReadFile(detourCooldownPath(cfg))
	if err != nil || json.Unmarshal(b, &c) != nil {
		return c, false
	}
	return c, time.Now().Unix() < c.Until
}

func saveDetourCooldown(cfg Config, tag, note string) {
	_ = writeJSONAtomic(detourCooldownPath(cfg), detourCooldown{
		Until: time.Now().Add(10 * time.Minute).Unix(), Tag: tag, Note: note})
}

// profileCachePath 上次成功片段的持久缓存（profile.json 在 tmpfs，重启即丢；
// 订阅拉取失败时靠它保留导入节点）。含节点凭据，600 权限、不进日志。
var profileCachePath = "/etc/homeip-profile-cache.json"

func loadPrevFragment(cfg Config) *Fragment {
	for _, p := range []string{cfg.FragmentPath(), profileCachePath} {
		b, err := os.ReadFile(p)
		if err != nil || len(b) == 0 {
			continue
		}
		var f Fragment
		if json.Unmarshal(b, &f) == nil && len(f.Nodes) > 0 {
			return &f
		}
	}
	return nil
}

// carryOverKindNodes 把上次片段里 kind 类节点及其 endpoint/outbound
// （含 detour 依赖闭包）带进新片段，返回带回节点数。
func carryOverKindNodes(cfg Config, kind string, names *tagNamer, frag *Fragment) int {
	prev := loadPrevFragment(cfg)
	if prev == nil {
		return 0
	}
	want := map[string]bool{}
	var nodes []NodeMeta
	for _, n := range prev.Nodes {
		if n.Kind == kind && !names.used[n.Tag] {
			want[n.Tag] = true
			nodes = append(nodes, n)
		}
	}
	if len(nodes) == 0 {
		return 0
	}
	objs := append(append([]map[string]any{}, prev.Endpoints...), prev.Outbounds...)
	byTag := map[string]map[string]any{}
	for _, o := range objs {
		if t, _ := o["tag"].(string); t != "" {
			byTag[t] = o
		}
	}
	// detour 依赖闭包：带回节点的链式前置一并带回，不留悬空 detour
	for changed := true; changed; {
		changed = false
		for t := range want {
			if o, ok := byTag[t]; ok {
				if d, _ := o["detour"].(string); d != "" && !want[d] {
					if _, exists := byTag[d]; exists {
						want[d] = true
						changed = true
					}
				}
			}
		}
	}
	for _, ep := range prev.Endpoints {
		if t, _ := ep["tag"].(string); want[t] {
			frag.Endpoints = append(frag.Endpoints, ep)
		}
	}
	for _, ob := range prev.Outbounds {
		if t, _ := ob["tag"].(string); want[t] {
			frag.Outbounds = append(frag.Outbounds, ob)
		}
	}
	for _, n := range nodes {
		names.used[n.Tag] = true
		n.Alive, n.AliveNote = nil, "上次导入保留（本次订阅拉取失败）"
		frag.Nodes = append(frag.Nodes, n)
	}
	return len(nodes)
}

func countCleanKnown(nodes []FreeNode) int {
	n := 0
	for _, x := range nodes {
		if x.CleanKnown {
			n++
		}
	}
	return n
}

// isClash503 判断 delay 错误是否为核心未就绪的 503。
func isClash503(err error) bool {
	return err != nil && strings.Contains(err.Error(), "HTTP 503")
}

// waitForClashNodes 等目标节点 tag 全部出现在 Clash API /proxies 里
// （核心重载后节点加载完成的标志）；超时返回错误，调用方照常测、
// 靠 503 重试兜底，不阻塞刷新。
func waitForClashNodes(info homeproxyInfo, targets []NodeMeta, timeout time.Duration) error {
	if len(targets) == 0 {
		return nil
	}
	deadline := time.Now().Add(timeout)
	for {
		proxies, err := clashProxies(info)
		if err == nil {
			missing := 0
			for _, n := range targets {
				if _, ok := proxies[n.Tag]; !ok {
					missing++
				}
			}
			if missing == 0 {
				return nil
			}
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("等待 Clash 节点加载超时")
		}
		time.Sleep(250 * time.Millisecond)
	}
}

func refreshOnce(cfg Config, csvOverride string, excludeIPs map[string]bool, in *refreshInputs) (*Fragment, error) {
	names := newTagNamer()
	frag := &Fragment{GeneratedAt: time.Now().Format(time.RFC3339), Version: version, Nodes: []NodeMeta{}}
	var errs []string
	if cfg.IncludeFree {
		freeLimit, useWarp := effectiveFreePlan(cfg.MaxFreeNodes, cfg.MaxTunnels, cfg.WarpFront)
		if !useWarp || freeLimit < 1 {
			if !cfg.WarpFront {
				errs = append(errs, "免费家宽: warp_front=0，WARP 前置是必需项，拒绝直连 VPNGate，已跳过免费家宽")
			} else {
				errs = append(errs, "免费家宽: max_tunnels 至少为 2 才能容纳 WARP 前置 + 1 台 VPNGate，已跳过免费家宽")
			}
		} else {
			errs = append(errs, in.freeErrs...)
			nodes := append([]FreeNode(nil), in.nodes...)
			if len(nodes) > 0 && len(excludeIPs) > 0 {
				kept := nodes[:0]
				for _, n := range nodes {
					if !excludeIPs[n.IP] {
						kept = append(kept, n)
					}
				}
				nodes = kept
			}
			if len(nodes) > 0 {
				if in.purityNote != "" {
					frag.Sources = append(frag.Sources, in.purityNote)
				}
				if _, err := buildFreeNodesSelect(nodes, in.src, names, frag, freeLimit, useWarp, cfg); err != nil {
					errs = append(errs, "免费家宽："+shortErrCN(err))
				} else if fragHasWarp(frag) {
					if in.detourDone {
						// 补位轮次复用首轮 detour 结果，不再回退重试
						applyWarpDetour(frag, in.detourTag)
						frag.WarpDetour = in.detourTag
						frag.WarpDetourNote = in.detourNote
					} else if cd, cooling := loadDetourCooldown(cfg); cooling && cd.Tag != "" {
						applyWarpDetour(frag, cd.Tag)
						frag.WarpDetour = cd.Tag
						frag.WarpDetourNote = "detour 回退失败冷却中，沿用上次 " + cd.Tag + "（" + cd.Note + "）"
						in.detourDone, in.detourTag, in.detourNote = true, cd.Tag, frag.WarpDetourNote
						log.Printf("WARP 前置 detour=%q：%s", cd.Tag, frag.WarpDetourNote)
					} else {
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
						in.detourDone, in.detourTag, in.detourNote = true, chosen, note
						if strings.Contains(note, "失败") || strings.Contains(note, "未通过") {
							saveDetourCooldown(cfg, chosen, note)
						}
						if note != "" {
							log.Printf("WARP 前置 detour=%q：%s", chosen, note)
						}
					}
				}
			}
		}
	}
	// 订阅拉取/解析失败绝不清空导入：该类订阅一条都没成功时，
	// 把上次片段（profile 缓存）里的同类节点连同其 endpoint/outbound
	// 原样保留。真机 fix10：一次拉取失败导入全丢、只剩 6 台免费。
	subOK := map[string]bool{}
	subFail := map[string]bool{}
	for _, s := range in.subs {
		label := "导入订阅"
		if s.kind == "panel" {
			label = "配对订阅"
		}
		if s.err != nil {
			errs = append(errs, label+"："+shortErrCN(s.err))
			subFail[s.kind] = true
			continue
		}
		if _, _, err := buildSubscription(s.body, s.url, s.kind, names, frag); err != nil {
			errs = append(errs, label+"："+shortErrCN(err))
			subFail[s.kind] = true
		} else {
			subOK[s.kind] = true
		}
	}
	for kind := range subFail {
		// 有任一该类订阅失败时，把上次该类节点里缺失的 tag 带回；
		// 已成功拉到的 tag 不会重复（names.used 已占用）。
		if n := carryOverKindNodes(cfg, kind, names, frag); n > 0 {
			label := "导入订阅"
			if kind == "panel" {
				label = "配对订阅"
			}
			frag.Sources = append(frag.Sources, fmt.Sprintf("%s拉取失败，保留上次导入节点 %d 个（下次刷新成功后更新）", label, n))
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
		tunnelDropped := tunnelsBeforeCap - countTunnels(frag)
		msg := fmt.Sprintf("隧道上限 %d 条，本次截断 %d 条隧道（隧道 = 免费家宽 + WARP 前置 1 条 + 导入隧道类；普通节点 vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 不限量、不截断。要留导入隧道请调大 max_tunnels 或减少免费台数）", cfg.MaxTunnels, tunnelDropped)
		if dropped > tunnelDropped {
			msg += fmt.Sprintf("；另有 %d 个节点因依赖的隧道前置被截断而一并去掉（不能留悬空 detour）", dropped-tunnelDropped)
		}
		frag.Sources = append(frag.Sources, msg)
	}
	if len(frag.Nodes) == 0 {
		if b, err := os.ReadFile(cfg.FragmentPath()); err == nil && len(b) > 0 {
			return frag, fmt.Errorf("本次刷新没有拿到节点，已保留旧片段：%s", strings.Join(errs, "；"))
		}
		return frag, fmt.Errorf("没有拿到任何节点：%s", strings.Join(errs, "；"))
	}
	oldFrag, _ := os.ReadFile(cfg.FragmentPath())
	scrubSources(frag)
	if err := writeJSONAtomic(cfg.FragmentPath(), frag); err != nil {
		return frag, err
	}
	if csvOverride == "" {
		if b, merr := json.Marshal(frag); merr == nil {
			_ = os.WriteFile(profileCachePath, b, 0o600)
		}
	}
	// 只比节点/端点/outbound 本体：GeneratedAt/Sources 每轮都变，
	// 按字节比会每轮误判变化、白白重载 HomeProxy（真机选台重载 44.8s 大头）。
	fragChanged := !fragSemanticEqual(oldFrag, frag)
	needReload := false
	if cfg.HomeproxyUCI {
		if err := homeproxyPatchInstalled(); err != nil {
			errs = append(errs, err.Error())
		} else if changed, err := syncHomeproxyNodes(frag, cfg); err != nil {
			errs = append(errs, "写入 HomeProxy 节点："+shortErrCN(err))
		} else if changed {
			needReload = true
		}
	}
	if cfg.HomeproxyReload && (needReload || fragChanged) {
		if err := reloadHomeproxy(); err != nil {
			errs = append(errs, "重载 HomeProxy："+shortErrCN(err))
		}
		if err := waitForHomeproxyReady(cfg, 15*time.Second); err != nil {
			errs = append(errs, "HomeProxy 就绪等待："+shortErrCN(err))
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
		return fmt.Errorf("重载 HomeProxy 失败：%s：%s", shortErrCN(err), strings.TrimSpace(string(out)))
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
		return fmt.Errorf("启动 HomeProxy 失败：%s：%s", shortErrCN(err), strings.TrimSpace(string(out)))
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
		time.Sleep(250 * time.Millisecond)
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
		time.Sleep(250 * time.Millisecond)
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
		time.Sleep(250 * time.Millisecond)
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
