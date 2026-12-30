package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const version = "0.1.0"

type NodeMeta struct {
	Tag     string `json:"tag"`
	Kind    string `json:"kind"` // free / panel / import
	Label   string `json:"label"`
	Country string `json:"country,omitempty"`
	Server  string `json:"server,omitempty"`
	Port    int    `json:"port,omitempty"`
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
// max_tunnels<=0 表示不限制（保持原行为）；上限为 1 时关掉 WARP，只留 1 台直连。
func effectiveFreePlan(maxFree, maxTunnels int, warpFront bool) (freeLimit int, useWarp bool) {
	if maxFree < 1 {
		maxFree = 1
	}
	if maxTunnels <= 0 {
		return maxFree, warpFront
	}
	useWarp = warpFront && maxTunnels >= 2
	freeLimit = maxFree
	if useWarp {
		if maxTunnels-1 < freeLimit {
			freeLimit = maxTunnels - 1
		}
	} else if maxTunnels < freeLimit {
		freeLimit = maxTunnels
	}
	if freeLimit < 1 {
		freeLimit = 1
	}
	return freeLimit, useWarp
}

// capFragmentTunnels 硬性限制同时运行的隧道数量：
// endpoints（WARP + 免费 openvpn-client）与 outbounds（配对/导入订阅）都算 1 条。
// 超出时保留前 max 条并删除其余隧道，再按保留隧道的 tag 重建节点列表，
// 保证片段里的 endpoints / outbounds / nodes 与 HomeProxy UCI 段一致。
func capFragmentTunnels(frag *Fragment, max int) {
	if frag == nil || max <= 0 {
		return
	}
	keptEndpoints := frag.Endpoints
	keptOutbounds := frag.Outbounds
	if len(keptEndpoints) >= max {
		keptEndpoints = keptEndpoints[:max]
		keptOutbounds = nil
	} else if keep := max - len(keptEndpoints); len(keptOutbounds) > keep {
		keptOutbounds = keptOutbounds[:keep]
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

	// 保留下来的端点不能引用已被截掉的 detour（WARP 等），否则 hiddify-core
	// 会因找不到目标而拒绝配置；清掉 detour 让端点直连。
	for _, ep := range keptEndpoints {
		if d, _ := ep["detour"].(string); d != "" && !keptTags[d] {
			delete(ep, "detour")
			if ep["type"] == "openvpn-client" {
				ep["mtu"] = 1400
				ep["mss_fix"] = 1360
			}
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

// buildFreeNodes 免费家宽：WARP 端点（MASQUE/H2）+ 每台 VPNGate 节点一个 openvpn-client 端点。
func buildFreeNodes(nodes []FreeNode, src string, names *tagNamer, frag *Fragment, freeLimit int, useWarp bool) (int, error) {
	// 先按端口/网段排序全部候选，再逐台解析，直到真正加入 freeLimit 台为止；
	// 坏配置只跳过自己，不会占掉名额。
	nodes = orderFreeNodes(nodes, 0)
	if len(nodes) == 0 {
		return 0, fmt.Errorf("清单里没有可用节点")
	}
	warpTag := ""
	if useWarp {
		warpTag = names.make("warp", "front")
		frag.Endpoints = append(frag.Endpoints, warpEndpoint(warpTag))
	}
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
		frag.Nodes = append(frag.Nodes, NodeMeta{Tag: tag, Kind: "free",
			Label: fmt.Sprintf("免费家宽 %s %s", cc, n.IP), Country: cc, Server: n.IP, Port: port})
		added++
	}
	if added == 0 {
		return 0, fmt.Errorf("清单节点全部解析失败")
	}
	label := fmt.Sprintf("VPNGate %d 台", added)
	if useWarp {
		label += " + WARP(MASQUE/H2)"
	}
	frag.Sources = append(frag.Sources, label+" 来源 "+src)
	return added, nil
}

// buildSubscription 配对订阅或导入订阅：解析成 sing-box outbounds。
func buildSubscription(body, srcURL, kind string, names *tagNamer, frag *Fragment) (added int, skipped int, err error) {
	proxies, rawOutbounds, skipped := parseSubscriptionText(body)
	if len(proxies) == 0 && len(rawOutbounds) == 0 {
		if strings.Contains(body, "proxies:") {
			return 0, skipped, fmt.Errorf("这是 Clash YAML 订阅，路由端只解析节点链接或 sing-box JSON（HomeProxy 界面可直接导入 Clash 订阅）")
		}
		return 0, skipped, fmt.Errorf("订阅里没认出节点")
	}
	for i, p := range proxies {
		name := p.Name
		if name == "" {
			name = fmt.Sprintf("%s-%d", p.Type, i+1)
		}
		tag := names.make(kind, name)
		o := proxyToOutbound(p, tag)
		if o == nil {
			skipped++
			continue
		}
		frag.Outbounds = append(frag.Outbounds, o)
		frag.Nodes = append(frag.Nodes, NodeMeta{Tag: tag, Kind: kind, Label: name, Server: p.Server, Port: p.Port})
		added++
	}
	for i, raw := range rawOutbounds {
		label := jsonStr(raw, "tag")
		if label == "" {
			label = fmt.Sprintf("%v-%d", raw["type"], i+1)
		}
		tag := names.make(kind, label)
		o := make(map[string]any, len(raw))
		for k, v := range raw {
			o[k] = v
		}
		o["tag"] = tag
		frag.Outbounds = append(frag.Outbounds, o)
		frag.Nodes = append(frag.Nodes, NodeMeta{Tag: tag, Kind: kind, Label: label, Server: jsonStr(raw, "server"), Port: atoiSafe(jsonStr(raw, "server_port"))})
		added++
	}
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
func refresh(cfg Config, csvOverride string) (*Fragment, error) {
	names := newTagNamer()
	frag := &Fragment{GeneratedAt: time.Now().Format(time.RFC3339), Version: version, Nodes: []NodeMeta{}}
	var errs []string
	ctx := context.Background()
	if cfg.IncludeFree {
		freeLimit, useWarp := effectiveFreePlan(cfg.MaxFreeNodes, cfg.MaxTunnels, cfg.WarpFront)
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
		if nodes != nil {
			if _, err := buildFreeNodes(nodes, src, names, frag, freeLimit, useWarp); err != nil {
				errs = append(errs, "免费家宽: "+err.Error())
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
	capFragmentTunnels(frag, cfg.MaxTunnels)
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
	}
	if len(errs) > 0 {
		return frag, fmt.Errorf("部分来源失败：%s", strings.Join(errs, "；"))
	}
	return frag, nil
}

// reloadHomeproxy 只在 HomeProxy 正在运行时重载；没装/没运行不算错误。
func reloadHomeproxy() error {
	if fi, err := os.Stat("/etc/init.d/homeproxy"); err != nil || fi.IsDir() {
		return nil
	}
	if exec.Command("/etc/init.d/homeproxy", "running").Run() != nil {
		return nil
	}
	if out, err := exec.Command("/etc/init.d/homeproxy", "reload").CombinedOutput(); err != nil {
		return fmt.Errorf("%v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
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
