package main

import (
	"context"
	_ "embed"
	"encoding/base64"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"
)

// VPNGate 免费家宽节点清单：HTTPS 来源竞速（拒绝 HTTPS 降级重定向）。
// 上游 laobing-homeip-windows 还有一个 HTTP 官方接口作最后兜底：
// 只在全部 HTTPS 来源失败后才试这一个写死的地址，不参与竞速。
var vpngateSources = []string{
	"https://www.vpngate.net/api/iphone/",
	"https://zjh012600.github.io/laobing-homeip/vpngate.csv",
	"https://cdn.jsdelivr.net/gh/zjh012600/laobing-homeip@main/mirror/vpngate.csv",
	"https://ghfast.top/https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
}

var vpngateHTTPFallback = "http://www.vpngate.net/api/iphone/"

// 内置种子清单快照（上游 laobing v0.6.7 同法）：在线源全拉不到时兜底照样试连。
// 快照 2026-12-27 镜像。
//
//go:embed seed.csv
var seedCSV string

const seedSnapshotDate = "2026-12-27"

// noHTTPSDowngrade 拒绝 VPNGate 请求被重定向到非 HTTPS 地址。
func noHTTPSDowngrade(req *http.Request, via []*http.Request) error {
	if req.URL.Scheme != "https" {
		return errors.New("拒绝 VPNGate 来源 HTTPS 降级重定向")
	}
	if len(via) >= 4 {
		return http.ErrUseLastResponse
	}
	return nil
}

type FreeNode struct {
	Host, IP, Country, CountryShort string
	Score                           int64
	Ping                            int   // ms，0=未知
	Speed                           int64 // VPNGate 测速值，0=未知
	Port                            int
	ProtoTCP                        bool
	UptimeMs                        int64 // 这次连续运行毫秒（稳定榜主信号，0=未知）
	Sessions                        int   // 当前在线人数（0=未知，>150 稳定分扣分）
	OvpnB64                         string
	// 纯净度信号（boat quality / ono·mi99 data.json 按 IP 叠加，只影响排序）
	Clean            int
	CleanKnown       bool
	Residential      bool
	ResidentialKnown bool
	SSTPOK           bool // SSTP 检测站实测通（不等于 OpenVPN 通，只作排序信号）
}

func fetchVPNGateCSV(ctx context.Context, cachePath string) (string, string, error) {
	if cachePath != "" {
		if b, err := os.ReadFile(cachePath); err == nil && len(b) > 10000 {
			if ns, err := parseVPNGateCSV(string(b)); err == nil && len(ns) >= 10 {
				return string(b), "本地缓存", nil
			}
		}
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	type res struct {
		body string
		src  string
		err  error
	}
	ch := make(chan res, len(vpngateSources))
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: noHTTPSDowngrade}
	for _, src := range vpngateSources {
		go func(src string) {
			if !strings.HasPrefix(src, "https://") {
				ch <- res{err: fmt.Errorf("%s 不是 HTTPS 来源", src)}
				return
			}
			req, err := http.NewRequestWithContext(ctx, "GET", src, nil)
			if err != nil {
				ch <- res{err: err}
				return
			}
			req.Header.Set("User-Agent", "HiddifyNext")
			resp, err := client.Do(req)
			if err != nil {
				ch <- res{err: err}
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode < 200 || resp.StatusCode >= 300 {
				ch <- res{err: fmt.Errorf("%s: HTTP %d", src, resp.StatusCode)}
				return
			}
			b, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
			if err != nil {
				ch <- res{err: err}
				return
			}
			ns, perr := parseVPNGateCSV(string(b))
			if perr != nil || len(ns) < 5 {
				ch <- res{err: fmt.Errorf("%s 解析失败", src)}
				return
			}
			ch <- res{body: string(b), src: src}
		}(src)
	}
	var lastErr error
	for range vpngateSources {
		r := <-ch
		if r.err == nil {
			if cachePath != "" {
				tmp := cachePath + ".tmp"
				if os.WriteFile(tmp, []byte(r.body), 0o600) == nil {
					if os.Rename(tmp, cachePath) != nil {
						_ = os.Remove(tmp)
					}
				} else {
					_ = os.Remove(tmp)
				}
			}
			return r.body, r.src, nil
		}
		lastErr = r.err
	}
	// 全部 HTTPS 来源失败：试上游的 HTTP 官方接口兜底（写死地址，只此一个）。
	if body, err := fetchVPNGateHTTPFallback(ctx); err == nil {
		if cachePath != "" {
			tmp := cachePath + ".tmp"
			if os.WriteFile(tmp, []byte(body), 0o600) == nil {
				if os.Rename(tmp, cachePath) != nil {
					_ = os.Remove(tmp)
				}
			} else {
				_ = os.Remove(tmp)
			}
		}
		return body, vpngateHTTPFallback, nil
	} else {
		lastErr = err
	}
	// 在线源全失败：回退内置种子清单照样试连，不硬失败。
	if ns, err := parseVPNGateCSV(seedCSV); err == nil && len(ns) >= 10 {
		return seedCSV, "内置清单快照 " + seedSnapshotDate + "（在线没拉到，先用内置的照样试连）", nil
	}
	return "", "", fmt.Errorf("免费节点清单拉取失败：所有来源都不通（%s）", shortErrCN(lastErr))
}

// fetchVPNGateHTTPFallback 拉取 HTTP 兜底清单；重定向只允许升到同主机 HTTPS。
func fetchVPNGateHTTPFallback(ctx context.Context) (string, error) {
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if req.URL.Host != "www.vpngate.net" || (req.URL.Scheme != "http" && req.URL.Scheme != "https") {
			return errors.New("拒绝 VPNGate HTTP 兜底重定向到其它地址")
		}
		if len(via) >= 4 {
			return http.ErrUseLastResponse
		}
		return nil
	}}
	req, err := http.NewRequestWithContext(ctx, "GET", vpngateHTTPFallback, nil)
	if err != nil {
		return "", err
	}
	req.Header.Set("User-Agent", "HiddifyNext")
	resp, err := client.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return "", fmt.Errorf("%s: HTTP %d", vpngateHTTPFallback, resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return "", err
	}
	ns, perr := parseVPNGateCSV(string(b))
	if perr != nil || len(ns) < 5 {
		return "", fmt.Errorf("%s 解析失败", vpngateHTTPFallback)
	}
	return string(b), nil
}

func parseVPNGateCSV(text string) ([]FreeNode, error) {
	var lines []string
	for _, l := range strings.Split(text, "\n") {
		l = strings.TrimRight(l, "\r")
		if strings.HasPrefix(l, "*") || strings.TrimSpace(l) == "" {
			continue
		}
		lines = append(lines, strings.TrimPrefix(l, "#"))
	}
	r := csv.NewReader(strings.NewReader(strings.Join(lines, "\n")))
	r.FieldsPerRecord = -1
	r.LazyQuotes = true
	recs, err := r.ReadAll()
	if err != nil || len(recs) < 2 {
		return nil, fmt.Errorf("csv 空")
	}
	var nodes []FreeNode
	seen := map[string]bool{}
	for _, rec := range recs[1:] {
		if len(rec) < 15 {
			continue
		}
		ip := strings.TrimSpace(rec[1])
		if !validIPv4(ip) || seen[ip] {
			continue
		}
		b64 := strings.TrimSpace(rec[14])
		if b64 == "" || len(b64) > 700*1024 {
			continue
		}
		cfg, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(cfg) == 0 || len(cfg) > 512*1024 {
			continue
		}
		score, _ := strconv.ParseInt(rec[2], 10, 64)
		ping, _ := strconv.Atoi(strings.TrimSpace(rec[3]))
		speed, _ := strconv.ParseInt(strings.TrimSpace(rec[4]), 10, 64)
		sessions, _ := strconv.Atoi(strings.TrimSpace(rec[7]))
		uptime, _ := strconv.ParseInt(strings.TrimSpace(rec[8]), 10, 64)
		n := FreeNode{Host: rec[0], IP: ip, Score: score, Ping: ping, Speed: speed,
			Country: rec[5], CountryShort: rec[6], OvpnB64: b64,
			Sessions: sessions, UptimeMs: uptime}
		ov := parseOVPN(string(cfg))
		n.Port = ov.Port
		n.ProtoTCP = strings.HasPrefix(ov.Proto, "tcp")
		seen[ip] = true
		nodes = append(nodes, n)
	}
	if len(nodes) == 0 {
		return nil, fmt.Errorf("CSV 里没有可用节点")
	}
	sortFreeNodes(nodes)
	return nodes, nil
}

type rankQuality struct {
	Proxy   bool   `json:"proxy"`
	Hosting bool   `json:"hosting"`
	Mobile  bool   `json:"mobile"`
	Kind    string `json:"kind"`
	ISP     string `json:"isp"`
	Risk    int    `json:"risk"`
	Clean   int    `json:"clean"`
	Grade   string `json:"grade"`
}

type rankServer struct {
	HostName         string      `json:"hostName"`
	IP               string      `json:"ip"`
	Score            int64       `json:"score"`
	Ping             int         `json:"ping"`
	Speed            int64       `json:"speed"`
	CountryLong      string      `json:"countryLong"`
	CountryShort     string      `json:"countryShort"`
	NumSessions      int         `json:"numSessions"`
	Uptime           int64       `json:"uptime"`
	TotalUsers       int64       `json:"totalUsers"`
	TotalTraffic     int64       `json:"totalTraffic"`
	LogType          string      `json:"logType"`
	Operator         string      `json:"operator"`
	Message          string      `json:"message"`
	ConfigDataBase64 string      `json:"configDataBase64"`
	Quality          rankQuality `json:"quality"`
}

type rankResponse struct {
	Error     any          `json:"error"`
	UpdatedAt string       `json:"updatedAt"`
	Cached    bool         `json:"cached"`
	Count     int          `json:"count"`
	Servers   []rankServer `json:"servers"`
}

// parseRankJSON 解析 VPNGate 节点浏览器的 /api/servers 返回。
// 协议和端口没有独立字段，从 configDataBase64 里的 .ovpn 解析。
func parseRankJSON(data []byte) ([]FreeNode, error) {
	var r rankResponse
	if err := json.Unmarshal(data, &r); err != nil {
		return nil, fmt.Errorf("节点浏览器 JSON 解析失败：%s", shortErrCN(err))
	}
	switch v := r.Error.(type) {
	case bool:
		if v {
			return nil, fmt.Errorf("节点浏览器返回 error=true")
		}
	case string:
		if v != "" {
			return nil, fmt.Errorf("节点浏览器: %s", v)
		}
	}
	var nodes []FreeNode
	seen := map[string]bool{}
	for _, s := range r.Servers {
		ip := strings.TrimSpace(s.IP)
		b64 := strings.TrimSpace(s.ConfigDataBase64)
		if !validIPv4(ip) || seen[ip] || b64 == "" || len(b64) > 700*1024 {
			continue
		}
		cfg, err := base64.StdEncoding.DecodeString(b64)
		if err != nil || len(cfg) == 0 || len(cfg) > 512*1024 {
			continue
		}
		n := FreeNode{Host: s.HostName, IP: ip, Country: s.CountryLong,
			CountryShort: s.CountryShort, Score: s.Score, Ping: s.Ping, Speed: s.Speed, OvpnB64: b64,
			Sessions: s.NumSessions, UptimeMs: s.Uptime}
		// boat 已带 quality 纯净度画像，之前被丢弃；现在进排序
		if s.Quality.Clean > 0 {
			n.Clean = s.Quality.Clean
			n.CleanKnown = true
		}
		kind := strings.ToLower(s.Quality.Kind)
		switch {
		case s.Quality.Hosting || s.Quality.Proxy || strings.Contains(kind, "hosting") || strings.Contains(kind, "proxy"):
			n.ResidentialKnown = true
		case s.Quality.Mobile || strings.Contains(kind, "residential") || strings.Contains(kind, "mobile"):
			n.ResidentialKnown = true
			n.Residential = true
		}
		ov := parseOVPN(string(cfg))
		n.Port = ov.Port
		n.ProtoTCP = strings.HasPrefix(ov.Proto, "tcp")
		seen[ip] = true
		nodes = append(nodes, n)
	}
	if len(nodes) == 0 {
		return nil, fmt.Errorf("节点浏览器没有可用节点")
	}
	sortFreeNodes(nodes)
	return nodes, nil
}

func fetchRankNodes(ctx context.Context, url string) ([]FreeNode, string, error) {
	url = strings.TrimSpace(url)
	if url == "" {
		return nil, "", fmt.Errorf("rank_url 为空")
	}
	if !strings.HasPrefix(url, "https://") {
		return nil, "", fmt.Errorf("rank_url 必须是 HTTPS 地址")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	client := &http.Client{Timeout: 10 * time.Second, CheckRedirect: noHTTPSDowngrade}
	req, _ := http.NewRequestWithContext(ctx, "GET", url, nil)
	req.Header.Set("User-Agent", "HiddifyNext")
	resp, err := client.Do(req)
	if err != nil {
		return nil, "", err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if resp.StatusCode != http.StatusOK {
		return nil, "", fmt.Errorf("节点浏览器 HTTP %d", resp.StatusCode)
	}
	nodes, err := parseRankJSON(b)
	if err != nil {
		return nil, "", err
	}
	return nodes, url, nil
}

func validIPv4(s string) bool {
	addr, err := netip.ParseAddr(strings.TrimSpace(s))
	return err == nil && addr.Is4()
}

func subnet24(ip string) string {
	parts := strings.Split(ip, ".")
	if len(parts) == 4 {
		return strings.Join(parts[:3], ".")
	}
	return ip
}

// diversifyNodes 按 /24 打散，避免同机房节点占满候选。
func diversifyNodes(nodes []FreeNode) []FreeNode {
	seen := map[string]bool{}
	var first, rest []FreeNode
	for _, n := range nodes {
		k := subnet24(n.IP)
		if seen[k] {
			rest = append(rest, n)
		} else {
			seen[k] = true
			first = append(first, n)
		}
	}
	return append(first, rest...)
}

// orderFreeNodes：纯净度·速度竞争排序后按 /24 打散，避免同网段占满名额。
// 纯净度未知不惩罚（档位居中）；443 只作同档优先，不再整组压过干净台。
func orderFreeNodes(nodes []FreeNode, limit int) []FreeNode {
	sorted := append([]FreeNode(nil), nodes...)
	sortFreeNodes(sorted)
	all := diversifyNodes(sorted)
	if limit > 0 && len(all) > limit {
		all = all[:limit]
	}
	return all
}
