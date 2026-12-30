package main

import (
	"context"
	"encoding/base64"
	"encoding/csv"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

// VPNGate 免费家宽节点清单：与 Windows 版同六个来源，先到先得。
var vpngateSources = []string{
	"https://www.vpngate.net/api/iphone/",
	"https://zjh012600.github.io/laobing-homeip/vpngate.csv",
	"https://cdn.jsdelivr.net/gh/zjh012600/laobing-homeip@main/mirror/vpngate.csv",
	"https://ghfast.top/https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"http://www.vpngate.net/api/iphone/",
}

type FreeNode struct {
	Host, IP, Country, CountryShort string
	Score                           int64
	Port                            int
	ProtoTCP                        bool
	OvpnB64                         string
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
	client := &http.Client{Timeout: 10 * time.Second}
	for _, src := range vpngateSources {
		go func(src string) {
			req, _ := http.NewRequestWithContext(ctx, "GET", src, nil)
			req.Header.Set("User-Agent", "HiddifyNext")
			resp, err := client.Do(req)
			if err != nil {
				ch <- res{err: err}
				return
			}
			b, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
			resp.Body.Close()
			ns, perr := parseVPNGateCSV(string(b))
			if perr != nil || len(ns) < 10 {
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
			if cachePath != "" && os.WriteFile(cachePath, []byte(r.body), 0o600) != nil {
				// 缓存写不进不影响使用
			}
			return r.body, r.src, nil
		}
		lastErr = r.err
	}
	return "", "", fmt.Errorf("免费节点清单拉取失败：六个来源都不通（%v）", lastErr)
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
	for _, rec := range recs[1:] {
		if len(rec) < 15 {
			continue
		}
		score, _ := strconv.ParseInt(rec[2], 10, 64)
		n := FreeNode{Host: rec[0], IP: rec[1], Score: score,
			Country: rec[5], CountryShort: rec[6], OvpnB64: rec[14]}
		if cfg, err := base64.StdEncoding.DecodeString(strings.TrimSpace(rec[14])); err == nil {
			ov := parseOVPN(string(cfg))
			n.Port = ov.Port
			n.ProtoTCP = strings.HasPrefix(ov.Proto, "tcp")
		}
		if n.IP == "" || n.OvpnB64 == "" {
			continue
		}
		nodes = append(nodes, n)
	}
	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Score > nodes[j].Score })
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
		return nil, fmt.Errorf("节点浏览器 JSON 解析失败: %v", err)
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
	for _, s := range r.Servers {
		if s.IP == "" || s.ConfigDataBase64 == "" {
			continue
		}
		n := FreeNode{Host: s.HostName, IP: s.IP, Country: s.CountryLong,
			CountryShort: s.CountryShort, Score: s.Score, OvpnB64: s.ConfigDataBase64}
		if cfg, err := base64.StdEncoding.DecodeString(strings.TrimSpace(s.ConfigDataBase64)); err == nil {
			ov := parseOVPN(string(cfg))
			n.Port = ov.Port
			n.ProtoTCP = strings.HasPrefix(ov.Proto, "tcp")
		}
		nodes = append(nodes, n)
	}
	if len(nodes) == 0 {
		return nil, fmt.Errorf("节点浏览器没有可用节点")
	}
	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Score > nodes[j].Score })
	return nodes, nil
}

func fetchRankNodes(ctx context.Context, url string) ([]FreeNode, string, error) {
	if strings.TrimSpace(url) == "" {
		return nil, "", fmt.Errorf("rank_url 为空")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	client := &http.Client{Timeout: 25 * time.Second}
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

// orderFreeNodes 与 Windows 版同口径：443 端口优先，其次按 /24 打散。
func orderFreeNodes(nodes []FreeNode, limit int) []FreeNode {
	var p443, other []FreeNode
	for _, n := range nodes {
		if n.Port == 443 || n.Port == 0 {
			p443 = append(p443, n)
		} else {
			other = append(other, n)
		}
	}
	all := append(diversifyNodes(p443), diversifyNodes(other)...)
	if limit > 0 && len(all) > limit {
		all = all[:limit]
	}
	return all
}
