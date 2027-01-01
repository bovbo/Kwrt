package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

// 纯净度多源（ono / mi99 等 VPN Gate SSTP 检测站）：
// 这些站测的是 SSTP 通不通 + 出口住宅/机房/纯净度，不是 OpenVPN 可用性，
// 所以只把 data.json 当选台排序信号叠到现有 VPNGate 清单上（按 IP 对台），
// 绝不当节点订阅导入：清单里没有的台不会凭空出现，SSTP 通也不等于 OpenVPN 通。
// 拉不到纯净度源不算失败，退回原来的速度/评分排序。

type purityInfo struct {
	Clean            int  `json:"clean"`
	CleanKnown       bool `json:"clean_known"`
	Residential      bool `json:"residential"`
	ResidentialKnown bool `json:"residential_known"`
	SSTPOK           bool `json:"sstp_ok"`
}

// defaultPurityURLs 是 lee 指定的纯净度源（ono 新版页面明示 data.json；
// mi99 同套检测站）。可用 UCI list purity_urls 覆盖，设空关闭。
var defaultPurityURLs = []string{
	"https://ono.liboo.cc.cd/data.json",
	"https://mi99.boxo.eu.org/data.json",
}

func purityNumber(v any) (int, bool) {
	switch x := v.(type) {
	case float64:
		return int(x), true
	case string:
		n, err := strconv.Atoi(strings.TrimSpace(strings.TrimSuffix(x, "%")))
		return n, err == nil
	}
	return 0, false
}

func purityBool(v any) (bool, bool) {
	switch x := v.(type) {
	case bool:
		return x, true
	case string:
		switch strings.ToLower(strings.TrimSpace(x)) {
		case "true", "1", "yes", "residential", "success", "ok":
			return true, true
		case "false", "0", "no", "datacenter", "hosting", "proxy", "failed", "fail":
			return false, true
		}
	}
	return false, false
}

// parsePurityJSON 兼容两种形态：
//  1. gate 模板 data.json：countries{JP:{nodes:[{ip,residential,success,exit{is_datacenter}}]}}
//  2. ono 新版/扁平形态：nodes|servers|results 数组，带 clean/purity 纯净度分。
//
// 用递归找带 ip 的对象，不绑死字段层级；同一 IP 多条记录合并取最优。
func parsePurityJSON(data []byte) (map[string]purityInfo, error) {
	var root any
	if err := json.Unmarshal(data, &root); err != nil {
		return nil, fmt.Errorf("纯净度 JSON 解析失败：%s", shortErrCN(err))
	}
	out := map[string]purityInfo{}
	var walk func(v any)
	walk = func(v any) {
		switch x := v.(type) {
		case map[string]any:
			if ipRaw, ok := x["ip"]; ok {
				if ip, ok := ipRaw.(string); ok && validIPv4(strings.TrimSpace(ip)) {
					ip = strings.TrimSpace(ip)
					info := out[ip]
					mergePurityRecord(&info, x)
					out[ip] = info
				}
			}
			for _, child := range x {
				walk(child)
			}
		case []any:
			for _, child := range x {
				walk(child)
			}
		}
	}
	walk(root)
	if len(out) == 0 {
		return nil, fmt.Errorf("纯净度数据里没有带 IP 的节点记录")
	}
	return out, nil
}

func mergePurityRecord(info *purityInfo, rec map[string]any) {
	for _, key := range []string{"clean", "purity", "purity_score", "clean_score", "cleanliness"} {
		if n, ok := purityNumber(rec[key]); ok && n >= 0 && n <= 100 {
			if !info.CleanKnown || n > info.Clean {
				info.Clean = n
			}
			info.CleanKnown = true
		}
	}
	if q, ok := rec["quality"].(map[string]any); ok {
		mergePurityRecord(info, q)
	}
	if b, ok := purityBool(rec["residential"]); ok {
		info.ResidentialKnown = true
		if b {
			info.Residential = true
		}
	}
	for _, key := range []string{"kind", "type", "category", "residential_type"} {
		if s, ok := rec[key].(string); ok {
			ls := strings.ToLower(s)
			switch {
			case strings.Contains(ls, "residential") || strings.Contains(s, "住宅") || strings.Contains(s, "运营商"):
				info.ResidentialKnown = true
				info.Residential = true
			case strings.Contains(ls, "hosting") || strings.Contains(ls, "datacenter") ||
				strings.Contains(ls, "proxy") || strings.Contains(s, "机房"):
				info.ResidentialKnown = true
			}
		}
	}
	if b, ok := purityBool(rec["hosting"]); ok && b {
		info.ResidentialKnown = true
	}
	if b, ok := purityBool(rec["proxy"]); ok && b {
		info.ResidentialKnown = true
	}
	if exit, ok := rec["exit"].(map[string]any); ok {
		if b, ok := purityBool(exit["is_datacenter"]); ok {
			info.ResidentialKnown = true
			if !b {
				info.Residential = true
			}
		}
	}
	if b, ok := purityBool(rec["is_datacenter"]); ok {
		info.ResidentialKnown = true
		if !b {
			info.Residential = true
		}
	}
	if b, ok := purityBool(rec["success"]); ok && b {
		info.SSTPOK = true
	}
	if s, ok := rec["status"].(string); ok {
		switch strings.ToLower(strings.TrimSpace(s)) {
		case "success", "ok", "available", "可用":
			info.SSTPOK = true
		}
	}
}

// fetchPurity 并发拉全部纯净度源并合并；单个源失败不拖垮整体，
// 全部失败才报错（调用方降级为原排序，不记硬错误）。
func fetchPurity(ctx context.Context, urls []string) (map[string]purityInfo, []string, error) {
	var clean []string
	for _, u := range urls {
		u = strings.TrimSpace(u)
		if u != "" {
			clean = append(clean, u)
		}
	}
	if len(clean) == 0 {
		return nil, nil, fmt.Errorf("纯净度源未配置")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	type res struct {
		url  string
		info map[string]purityInfo
		err  error
	}
	ch := make(chan res, len(clean))
	client := &http.Client{Timeout: 6 * time.Second, CheckRedirect: noHTTPSDowngrade}
	for _, u := range clean {
		go func(u string) {
			if !strings.HasPrefix(u, "https://") {
				ch <- res{url: u, err: fmt.Errorf("纯净度源必须是 HTTPS 地址")}
				return
			}
			req, err := http.NewRequestWithContext(ctx, "GET", u, nil)
			if err != nil {
				ch <- res{url: u, err: err}
				return
			}
			req.Header.Set("User-Agent", "HiddifyNext")
			resp, err := client.Do(req)
			if err != nil {
				// 直连拉不到就经 HomeProxy 本地混合代理重试一次（资源更新多路规则）
				if pu, perr := url.Parse("http://127.0.0.1:5330"); perr == nil {
					pc := &http.Client{Timeout: 12 * time.Second, CheckRedirect: noHTTPSDowngrade,
						Transport: &http.Transport{Proxy: http.ProxyURL(pu)}}
					req2, rerr := http.NewRequestWithContext(ctx, "GET", u, nil)
					if rerr == nil {
						req2.Header.Set("User-Agent", "HiddifyNext")
						resp, err = pc.Do(req2)
					}
				}
			}
			if err != nil {
				ch <- res{url: u, err: err}
				return
			}
			defer resp.Body.Close()
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
			if resp.StatusCode != http.StatusOK {
				ch <- res{url: u, err: fmt.Errorf("纯净度源 HTTP %d", resp.StatusCode)}
				return
			}
			info, err := parsePurityJSON(b)
			ch <- res{url: u, info: info, err: err}
		}(u)
	}
	merged := map[string]purityInfo{}
	var used []string
	var lastErr error
	for range clean {
		r := <-ch
		if r.err != nil {
			lastErr = r.err
			continue
		}
		used = append(used, r.url)
		for ip, info := range r.info {
			cur := merged[ip]
			if info.CleanKnown && (!cur.CleanKnown || info.Clean > cur.Clean) {
				cur.Clean = info.Clean
				cur.CleanKnown = true
			}
			if info.ResidentialKnown {
				cur.ResidentialKnown = true
				if info.Residential {
					cur.Residential = true
				}
			}
			if info.SSTPOK {
				cur.SSTPOK = true
			}
			merged[ip] = cur
		}
	}
	if len(used) == 0 {
		return nil, nil, fmt.Errorf("纯净度源全部拉取失败（%s）", shortErrCN(lastErr))
	}
	sort.Strings(used)
	return merged, used, nil
}

// applyPurity 把纯净度信号按 IP 叠到候选台上，返回命中台数。
// 只改排序字段，不增删台：纯净度源里有、清单里没有的台不会出现。
func applyPurity(nodes []FreeNode, purity map[string]purityInfo) int {
	hit := 0
	for i := range nodes {
		info, ok := purity[nodes[i].IP]
		if !ok {
			continue
		}
		hit++
		if info.CleanKnown && (!nodes[i].CleanKnown || info.Clean > nodes[i].Clean) {
			nodes[i].Clean = info.Clean
			nodes[i].CleanKnown = true
		}
		if info.ResidentialKnown {
			nodes[i].ResidentialKnown = true
			if info.Residential {
				nodes[i].Residential = true
			}
		}
		if info.SSTPOK {
			nodes[i].SSTPOK = true
		}
	}
	return hit
}

// purityTier 纯净度分档（大者优先）：
// 4=干净住宅（纯净度>=80 或明确住宅） 3=一般（50-79）
// 2=未知（没画像，不惩罚也不奖励） 1=低纯净（<50） 0=已知机房/代理
func (n FreeNode) purityTier() int {
	if n.ResidentialKnown && !n.Residential {
		return 0
	}
	if n.CleanKnown {
		switch {
		case n.Clean >= 80:
			return 4
		case n.Clean >= 50:
			return 3
		default:
			return 1
		}
	}
	if n.ResidentialKnown && n.Residential {
		return 4
	}
	return 2
}

// sortFreeNodes 多源竞争排序：纯净度档位优先，其次 SSTP 实测通、443 端口，
// 再速度（Speed 大者优先）、Ping（小者优先，0=未知靠后）、VPNGate Score。
// 443 只作同档优先：经 WARP 前置拨号端口不受本地网络限制，
// 不能让机房 443 台压过干净住宅台（实测 boat 前排干净台多为非 443）。
// 没有纯净度信号时退化为速度/评分排序，与旧行为一致。
func sortFreeNodes(nodes []FreeNode) {
	sort.SliceStable(nodes, func(i, j int) bool {
		a, b := nodes[i], nodes[j]
		if ta, tb := a.purityTier(), b.purityTier(); ta != tb {
			return ta > tb
		}
		if a.CleanKnown && b.CleanKnown && a.Clean != b.Clean {
			return a.Clean > b.Clean
		}
		if a.SSTPOK != b.SSTPOK {
			return a.SSTPOK
		}
		if (a.Port == 443) != (b.Port == 443) {
			return a.Port == 443
		}
		if a.Speed != b.Speed {
			return a.Speed > b.Speed
		}
		if (a.Ping > 0) != (b.Ping > 0) {
			return a.Ping > 0
		}
		if a.Ping > 0 && b.Ping > 0 && a.Ping != b.Ping {
			return a.Ping < b.Ping
		}
		return a.Score > b.Score
	})
}

// 纯净度缓存：源拉不到时用上次成功数据，不让纯净度列整片变空。
// 持久化到 /etc（tmpfs 重启即丢）；变量便于测试改路径。
var purityCacheFile = "/etc/homeip-purity-cache.json"

func purityCachePath(cfg Config) string { return purityCacheFile }

// savePurityCache 合并保存：新数据叠到旧缓存上，绝不整表覆盖。
// 真机纯净度整列空的根源之一：某次拉到的表对当前台无纯净分，
// 整表覆盖把之前的好缓存冲掉，之后拉不到也无缓存可兜底。
func savePurityCache(cfg Config, m map[string]purityInfo) {
	if len(m) == 0 {
		return
	}
	merged := loadPurityCache(cfg)
	if merged == nil {
		merged = map[string]purityInfo{}
	}
	for ip, info := range m {
		cur := merged[ip]
		if info.CleanKnown && (!cur.CleanKnown || info.Clean > cur.Clean) {
			cur.Clean, cur.CleanKnown = info.Clean, true
		}
		if info.ResidentialKnown {
			cur.ResidentialKnown = true
			if info.Residential {
				cur.Residential = true
			}
		}
		if info.SSTPOK {
			cur.SSTPOK = true
		}
		merged[ip] = cur
	}
	if b, err := json.Marshal(merged); err == nil {
		_ = os.WriteFile(purityCachePath(cfg), b, 0o600)
	}
}

func loadPurityCache(cfg Config) map[string]purityInfo {
	b, err := os.ReadFile(purityCachePath(cfg))
	if err != nil {
		return nil
	}
	m := map[string]purityInfo{}
	if json.Unmarshal(b, &m) != nil {
		return nil
	}
	return m
}
