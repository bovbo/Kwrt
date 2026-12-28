package main

import (
	"context"
	"encoding/base64"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

var vpnGateSources = []string{
	"https://www.vpngate.net/api/iphone/",
	"https://zjh012600.github.io/laobing-homeip/vpngate.csv",
	"https://cdn.jsdelivr.net/gh/zjh012600/laobing-homeip@main/mirror/vpngate.csv",
	"https://ghfast.top/https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
}

type Node struct {
	Host string `json:"host"`
	IP string `json:"ip"`
	Country string `json:"country"`
	CountryShort string `json:"country_short"`
	Score int64 `json:"score"`
	Ping int64 `json:"ping"`
	Speed int64 `json:"speed"`
	Sessions int `json:"sessions"`
	Port int `json:"port"`
	TCP bool `json:"tcp"`
	OpenVPNConfig string `json:"-"`
}



// fetchNodesViaWarp mirrors the Windows client fallback: when direct VPNGate
// sources are blocked, fetch the same CSV feeds through the verified WARP SOCKS.
func (m *Manager) fetchNodesViaWarp(ctx context.Context, force bool) ([]Node, string, error) {
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			proxyAddr := net.JoinHostPort("127.0.0.1", strconv.Itoa(m.cfg.WarpPort))
			return socksDial(ctx, proxyAddr, address)
		},
	}
	defer transport.CloseIdleConnections()
	nodes, source, err := m.fetchNodesWithTransport(ctx, force, transport)
	if err != nil {
		return nil, "", err
	}
	return nodes, source + "（经 WARP）", nil
}

func (m *Manager) fetchNodesWithTransport(ctx context.Context, force bool, transport *http.Transport) ([]Node, string, error) {
	if transport == nil {
		return nil, "", errors.New("VPNGate 节点清单必须通过 WARP 获取；拒绝直连")
	}
	m.mu.Lock()
	if !force && len(m.nodes) > 0 && time.Since(m.nodesAt) < 10*time.Minute {
		nodes, src := append([]Node(nil), m.nodes...), m.nodesSource
		m.mu.Unlock()
		return nodes, src, nil
	}
	m.mu.Unlock()

	type result struct {
		nodes []Node
		source string
		body string
		err error
	}
	results := make(chan result, len(vpnGateSources))
	reqCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	client := &http.Client{
		Timeout: 12 * time.Second,
		Transport: transport,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if req.URL.Scheme != "https" {
				return errors.New("拒绝 VPNGate 节点源 HTTPS 降级重定向")
			}
			if len(via) >= 4 { return http.ErrUseLastResponse }
			return nil
		},
	}
	for _, source := range vpnGateSources {
		go func(source string) {
			req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, source, nil)
			if err != nil {
				results <- result{err: err}
				return
			}
			req.Header.Set("User-Agent", "HomeIP-Router/"+daemonVersion)
			resp, err := client.Do(req)
			if err != nil {
				results <- result{err: err}
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode < 200 || resp.StatusCode >= 300 {
				results <- result{err: fmt.Errorf("%s: HTTP %d", source, resp.StatusCode)}
				return
			}
			body, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
			if err != nil {
				results <- result{err: err}
				return
			}
			nodes, err := parseVPNGateCSV(string(body))
			if err != nil || len(nodes) < 5 {
				if err == nil {
					err = errors.New("节点少于 5 台")
				}
				results <- result{err: fmt.Errorf("%s: %w", source, err)}
				return
			}
			results <- result{nodes: nodes, source: source, body: string(body)}
		}(source)
	}

	var lastErr error
	for range vpnGateSources {
		select {
		case <-ctx.Done():
			return nil, "", ctx.Err()
		case result := <-results:
			if result.err == nil {
				cancel()
				m.mu.Lock()
				m.nodes, m.nodesAt, m.nodesSource = append([]Node(nil), result.nodes...), time.Now(), result.source
				m.mu.Unlock()
				if err := os.MkdirAll(m.cfg.StateDir, 0700); err == nil {
					tmp := filepath.Join(m.cfg.StateDir, "nodes.csv.tmp")
					if os.WriteFile(tmp, []byte(result.body), 0600) == nil {
						_ = os.Rename(tmp, filepath.Join(m.cfg.StateDir, "nodes.csv"))
					}
				}
				return result.nodes, result.source, nil
			}
			lastErr = result.err
		}
	}

	if b, err := os.ReadFile(filepath.Join(m.cfg.StateDir, "nodes.csv")); err == nil && len(b) > 10000 {
		if cached, perr := parseVPNGateCSV(string(b)); perr == nil && len(cached) >= 5 {
			fi, _ := os.Stat(filepath.Join(m.cfg.StateDir, "nodes.csv"))
			age := "本地缓存"
			if fi != nil && time.Since(fi.ModTime()) > time.Hour {
				age = fmt.Sprintf("本地缓存（%d 小时前）", int(time.Since(fi.ModTime()).Hours()))
			}
			m.mu.Lock()
			m.nodes, m.nodesAt, m.nodesSource = cached, time.Now(), age
			m.mu.Unlock()
			return cached, age, nil
		}
	}
	if lastErr == nil {
		lastErr = errors.New("所有 VPNGate 来源均失败")
	}
	return nil, "", lastErr
}

func parseVPNGateCSV(text string) ([]Node, error) {
	lines := make([]string, 0)
	for _, line := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		if strings.TrimSpace(line) == "" || strings.HasPrefix(line, "*") { continue }
		lines = append(lines, strings.TrimPrefix(line, "#"))
	}
	reader := csv.NewReader(strings.NewReader(strings.Join(lines, "\n")))
	reader.FieldsPerRecord = -1
	reader.LazyQuotes = true
	records, err := reader.ReadAll()
	if err != nil || len(records) < 2 { return nil, errors.New("VPNGate CSV 无效或为空") }

	seen := make(map[string]bool)
	nodes := make([]Node, 0, len(records)-1)
	for _, row := range records[1:] {
		if len(row) < 15 { continue }
		ip := strings.TrimSpace(row[1])
		addr, err := netip.ParseAddr(ip)
		if err != nil || !addr.Is4() || seen[ip] { continue }
		configBytes, err := base64.StdEncoding.DecodeString(strings.TrimSpace(row[14]))
		if err != nil || len(configBytes) == 0 || len(configBytes) > 512*1024 { continue }
		config := string(configBytes)
		port := openVPNRemotePort(config)
		if port == 0 || !hasTCPProto(config) { continue }
		score, _ := strconv.ParseInt(strings.TrimSpace(row[2]), 10, 64)
		ping, _ := strconv.ParseInt(strings.TrimSpace(row[3]), 10, 64)
		speed, _ := strconv.ParseInt(strings.TrimSpace(row[4]), 10, 64)
		sessions, _ := strconv.Atoi(strings.TrimSpace(row[7]))
		nodes = append(nodes, Node{
			Host: strings.TrimSpace(row[0]), IP: ip, Score: score, Ping: ping,
			Speed: speed, Country: strings.TrimSpace(row[5]), CountryShort: strings.TrimSpace(row[6]),
			Sessions: sessions, Port: port, TCP: true, OpenVPNConfig: config,
		})
		seen[ip] = true
	}
	if len(nodes) == 0 { return nil, errors.New("VPNGate CSV 中没有可用 TCP/OpenVPN 节点") }
	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Score > nodes[j].Score })
	return nodes, nil
}

func openVPNRemotePort(config string) int {
	for _, line := range strings.Split(config, "\n") {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) >= 2 && fields[0] == "remote" {
			if len(fields) >= 3 {
				p, _ := strconv.Atoi(fields[2])
				if p > 0 && p <= 65535 { return p }
			}
			return 443
		}
	}
	return 0
}

func hasTCPProto(config string) bool {
	for _, line := range strings.Split(config, "\n") {
		fields := strings.Fields(strings.TrimSpace(line))
		if len(fields) >= 2 && fields[0] == "proto" {
			return fields[1] == "tcp" || fields[1] == "tcp-client"
		}
	}
	return false
}

func orderNodes(nodes []Node, selectedIP, lastIP string) ([]Node, bool) {
	preferred := selectedIP
	if preferred == "" { preferred = lastIP }
	var port443, other []Node
	for _, n := range nodes {
		if n.Port == 443 { port443 = append(port443, n) } else { other = append(other, n) }
	}
	result := append(diversifyNodes(port443), diversifyNodes(other)...)
	if preferred == "" { return result, false }
	for i, node := range result {
		if node.IP == preferred {
			out := []Node{node}
			out = append(out, result[:i]...)
			out = append(out, result[i+1:]...)
			return out, true
		}
	}
	return result, false
}

func diversifyNodes(nodes []Node) []Node {
	seen := make(map[string]bool)
	first, rest := make([]Node, 0, len(nodes)), make([]Node, 0, len(nodes))
	for _, n := range nodes {
		parts := strings.Split(n.IP, ".")
		subnet := n.IP
		if len(parts) == 4 { subnet = strings.Join(parts[:3], ".") }
		if seen[subnet] { rest = append(rest, n) } else { seen[subnet] = true; first = append(first, n) }
	}
	return append(first, rest...)
}

func isValidNodeIP(ip string) bool {
	addr, err := netip.ParseAddr(ip)
	return err == nil && addr.Is4()
}
