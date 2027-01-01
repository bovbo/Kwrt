package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

// Proxy 是导入链接解析后的统一节点表示（口径与 Windows 版 config.go 一致）。
type Proxy struct {
	Name, Type, Server  string
	Port                int
	UUID, Password      string
	Network, Path, Host string
	SNI, Flow           string
	RealityPub, ShortID string
	Up, Down            string
	Security            string
	Fingerprint         string
	PinSHA256           string
	Obfs, ObfsPass      string
	ALPN                string
	Congestion          string
	UDPRelay            string
	Insecure            bool
	AlterID             string
	Cipher              string
	TLS                 bool
	Plugin              string
	PluginMode          string
	PluginHost          string
	PluginPath          string
	PluginTLS           bool
	HttpUpgrade         bool
	Dialer              string // 订阅内部链式前置名字（Clash dialer-proxy），装配时换 tag
}

func jsonStr(m map[string]any, k string) string {
	if v, ok := m[k]; ok && v != nil {
		return fmt.Sprint(v)
	}
	return ""
}

func parseLink(link string) (Proxy, bool) {
	if strings.HasPrefix(link, "vmess://") {
		rest := strings.TrimPrefix(link, "vmess://")
		if i := strings.Index(rest, "#"); i >= 0 {
			rest = rest[:i]
		}
		b, err := decodeB64Loose(rest)
		if err != nil {
			return Proxy{}, false
		}
		var m map[string]any
		if json.Unmarshal(b, &m) != nil {
			return Proxy{}, false
		}
		port, _ := strconv.Atoi(jsonStr(m, "port"))
		if port == 0 {
			port = 443
		}
		alterID := jsonStr(m, "aid")
		if alterID == "" {
			alterID = "0"
		}
		cipher := jsonStr(m, "scy")
		if cipher == "" {
			cipher = "auto"
		}
		net := jsonStr(m, "net")
		if net == "" {
			net = "tcp"
		}
		return Proxy{Name: jsonStr(m, "ps"), Type: "vmess", Server: jsonStr(m, "add"),
			Port: port, UUID: jsonStr(m, "id"), Network: net,
			Path: jsonStr(m, "path"), Host: jsonStr(m, "host"), SNI: jsonStr(m, "sni"),
			AlterID: alterID, Cipher: cipher, TLS: jsonStr(m, "tls") == "tls"}, true
	}
	if strings.HasPrefix(strings.ToLower(link), "ss://") {
		return parseSSLink(link)
	}
	u, err := url.Parse(link)
	if err != nil || u.Host == "" {
		return Proxy{}, false
	}
	port, _ := strconv.Atoi(u.Port())
	name, _ := url.QueryUnescape(u.Fragment)
	q := u.Query()
	p := Proxy{Name: name, Server: u.Hostname(), Port: port,
		Network: q.Get("type"), Path: q.Get("path"), Host: q.Get("host"), SNI: q.Get("sni"),
		Flow: q.Get("flow"), RealityPub: q.Get("pbk"), ShortID: q.Get("sid"),
		Up: q.Get("upmbps"), Down: q.Get("downmbps"),
		Security: q.Get("security"), Fingerprint: q.Get("fp"),
		PinSHA256: q.Get("pinSHA256"), Obfs: q.Get("obfs"), ObfsPass: q.Get("obfs-password"),
		ALPN: q.Get("alpn"), Congestion: q.Get("congestion_control"), UDPRelay: q.Get("udp_relay_mode"),
		Insecure: q.Get("insecure") == "1" || q.Get("allow_insecure") == "1" || q.Get("allowInsecure") == "true"}
	if u.User != nil {
		p.UUID = u.User.Username()
		p.Password, _ = u.User.Password()
		if p.Password == "" {
			p.Password = p.UUID
		}
	}
	if p.SNI == "" {
		p.SNI = q.Get("peer")
	}
	if p.Path == "" {
		p.Path = q.Get("serviceName")
	}
	if q.Get("allowInsecure") == "1" {
		p.Insecure = true
	}
	switch strings.ToLower(u.Scheme) {
	case "vless":
		p.Type = "vless"
	case "hysteria2", "hy2":
		p.Type = "hysteria2"
	case "hysteria":
		p.Type = "hysteria"
		if p.Password == "" {
			p.Password = q.Get("auth")
		}
	case "tuic":
		p.Type = "tuic"
	case "anytls":
		p.Type = "anytls"
	case "trojan":
		p.Type = "trojan"
		p.TLS = true
	case "socks5", "socks":
		p.Type = "socks5"
		if u.User == nil {
			p.UUID, p.Password = "", ""
		}
	case "http", "https":
		p.Type = "http"
		p.TLS = u.Scheme == "https"
		if p.Port == 0 {
			p.Port = 8080
		}
	default:
		return Proxy{}, false
	}
	if p.Port == 0 {
		p.Port = 443
	}
	if p.Name == "" {
		p.Name = p.Type
	}
	return p, true
}

func parseSSLink(link string) (Proxy, bool) {
	rest := link[len("ss://"):]
	name := ""
	if i := strings.Index(rest, "#"); i >= 0 {
		name, _ = url.QueryUnescape(rest[i+1:])
		rest = rest[:i]
	}
	plugin := ""
	if i := strings.Index(rest, "?"); i >= 0 {
		plugin = rest[i+1:]
		rest = rest[:i]
	}
	rest = strings.TrimSuffix(rest, "/")
	var method, password, hostport string
	if at := strings.LastIndex(rest, "@"); at >= 0 {
		userinfo, hp := rest[:at], rest[at+1:]
		hostport = hp
		if strings.Contains(userinfo, ":") {
			parts := strings.SplitN(userinfo, ":", 2)
			method = parts[0]
			password, _ = url.QueryUnescape(parts[1])
		} else {
			dec, err := decodeB64Loose(userinfo)
			if err != nil {
				return Proxy{}, false
			}
			parts := strings.SplitN(string(dec), ":", 2)
			if len(parts) != 2 {
				return Proxy{}, false
			}
			method, password = parts[0], parts[1]
		}
	} else {
		dec, err := decodeB64Loose(rest)
		if err != nil {
			return Proxy{}, false
		}
		s := string(dec)
		at := strings.LastIndex(s, "@")
		if at < 0 {
			return Proxy{}, false
		}
		parts := strings.SplitN(s[:at], ":", 2)
		if len(parts) != 2 {
			return Proxy{}, false
		}
		method, password, hostport = parts[0], parts[1], s[at+1:]
	}
	host, portStr, err := splitHostPortLoose(hostport)
	if err != nil || host == "" {
		return Proxy{}, false
	}
	port, _ := strconv.Atoi(portStr)
	if port == 0 {
		return Proxy{}, false
	}
	p := Proxy{Name: name, Type: "ss", Server: host, Port: port, Cipher: method, Password: password}
	if plugin != "" {
		q, _ := url.ParseQuery(plugin)
		segs := strings.Split(q.Get("plugin"), ";")
		if len(segs) > 0 {
			p.Plugin = segs[0]
			if p.Plugin == "obfs-local" {
				p.Plugin = "obfs"
			}
			for _, seg := range segs[1:] {
				kv := strings.SplitN(seg, "=", 2)
				v := ""
				if len(kv) == 2 {
					v = kv[1]
				}
				switch kv[0] {
				case "obfs", "mode":
					p.PluginMode = v
				case "obfs-host", "host":
					p.PluginHost = v
				case "path":
					p.PluginPath = v
				case "tls":
					p.PluginTLS = true
				}
			}
		}
	}
	if p.Name == "" {
		p.Name = "ss"
	}
	return p, true
}

func decodeB64Loose(s string) ([]byte, error) {
	s = strings.TrimSpace(s)
	for _, enc := range []*base64.Encoding{
		base64.RawURLEncoding, base64.URLEncoding,
		base64.RawStdEncoding, base64.StdEncoding,
	} {
		if b, err := enc.DecodeString(strings.TrimRight(s, "=")); err == nil {
			return b, nil
		}
		if b, err := enc.DecodeString(s); err == nil {
			return b, nil
		}
	}
	return nil, fmt.Errorf("base64 解不开")
}

func splitHostPortLoose(hp string) (string, string, error) {
	hp = strings.TrimSuffix(hp, "/")
	if strings.HasPrefix(hp, "[") {
		end := strings.Index(hp, "]")
		if end < 0 || end+1 >= len(hp) || hp[end+1] != ':' {
			return "", "", fmt.Errorf("地址格式不对")
		}
		return hp[1:end], hp[end+2:], nil
	}
	i := strings.LastIndex(hp, ":")
	if i < 0 {
		return "", "", fmt.Errorf("地址缺端口")
	}
	return hp[:i], hp[i+1:], nil
}

var nodeSchemes = []string{
	"vless://", "vmess://", "hysteria2://", "hy2://", "hysteria://",
	"tuic://", "anytls://", "ss://", "trojan://", "socks5://", "socks://",
}

// parseSubscriptionText 认：sing-box JSON(outbounds+endpoints) /
// Clash/Mihomo YAML(proxies) / 节点链接逐行 / 整串 base64（链接或 YAML）。
func parseSubscriptionText(body string) (proxies []Proxy, rawOutbounds, rawEndpoints []importedNode, skipped int) {
	raw := strings.TrimSpace(body)
	if strings.HasPrefix(raw, "{") &&
		(strings.Contains(raw, `"outbounds"`) || strings.Contains(raw, `"endpoints"`)) {
		var doc struct {
			Outbounds []map[string]any `json:"outbounds"`
			Endpoints []map[string]any `json:"endpoints"`
		}
		if json.Unmarshal([]byte(raw), &doc) == nil &&
			(len(doc.Outbounds) > 0 || len(doc.Endpoints) > 0) {
			for _, o := range doc.Outbounds {
				t, _ := o["type"].(string)
				switch t {
				case "vless", "vmess", "trojan", "shadowsocks", "hysteria", "hysteria2", "tuic", "anytls", "socks", "http":
					dialer, _ := o["detour"].(string)
					delete(o, "detour")
					rawOutbounds = append(rawOutbounds, importedNode{
						Label: jsonStr(o, "tag"), Server: jsonStr(o, "server"),
						Port: atoiSafe(jsonStr(o, "server_port")), Obj: o, Dialer: dialer})
				case "direct", "block", "selector", "urltest", "dns":
				default:
					skipped++
				}
			}
			for _, o := range doc.Endpoints {
				t, _ := o["type"].(string)
				switch t {
				case "wireguard", "warp", "masque", "masque-client", "awg", "amneziawg", "openvpn-client":
					dialer, _ := o["detour"].(string)
					delete(o, "detour")
					rawEndpoints = append(rawEndpoints, importedNode{
						Label: jsonStr(o, "tag"), Server: jsonStr(o, "server"),
						Port: atoiSafe(jsonStr(o, "server_port")), Obj: o, Dialer: dialer})
				default:
					skipped++
				}
			}
			return nil, rawOutbounds, rawEndpoints, skipped
		}
	}
	if proxies, endpoints, sk, ok := parseClashYAML(raw); ok {
		return proxies, nil, endpoints, sk
	}
	if !strings.Contains(raw, "://") {
		if dec, err := decodeB64Loose(strings.Join(strings.Fields(raw), "")); err == nil {
			decoded := string(dec)
			if proxies, endpoints, sk, ok := parseClashYAML(decoded); ok {
				return proxies, nil, endpoints, sk
			}
			if strings.Contains(decoded, "://") {
				raw = decoded
			}
		}
	}
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		low := strings.ToLower(line)
		isLink := false
		for _, s := range nodeSchemes {
			if strings.HasPrefix(low, s) {
				isLink = true
				break
			}
		}
		if !isLink && !strings.HasPrefix(low, "http://") && !strings.HasPrefix(low, "https://") {
			continue
		}
		if p, ok := parseLink(line); ok {
			proxies = append(proxies, p)
		} else if strings.Contains(line, "://") {
			skipped++
		}
	}
	return proxies, nil, nil, skipped
}

func fetchSubscription(urlStr string) (string, error) {
	// 外部订阅经 HomeProxy 本地混合代理拉取（不直连，防真实 IP 暴露给订阅站）；
	// 本地地址直连。报错绝不带完整链接，防 token 进状态/日志。
	isLocal := strings.Contains(urlStr, "://127.0.0.1") || strings.Contains(urlStr, "://localhost")
	var client *http.Client
	if isLocal {
		client = &http.Client{Timeout: 10 * time.Second}
	} else if pu, perr := url.Parse("http://127.0.0.1:5330"); perr == nil {
		client = &http.Client{Timeout: 12 * time.Second,
			Transport: &http.Transport{Proxy: http.ProxyURL(pu)}}
	} else {
		client = &http.Client{Timeout: 10 * time.Second}
	}
	var resp *http.Response
	var err error
	for attempt := 0; attempt < 2; attempt++ {
		var req *http.Request
		req, err = http.NewRequest("GET", urlStr, nil)
		if err != nil {
			return "", fmt.Errorf("订阅链接格式不对")
		}
		req.Header.Set("User-Agent", "HiddifyNext")
		resp, err = client.Do(req)
		if err == nil {
			break
		}
	}
	if err != nil {
		return "", fmt.Errorf("订阅拉取失败（经代理重试后仍不通，检查主节点与链接）")
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return "", err
	}
	if resp.StatusCode >= 400 {
		return "", fmt.Errorf("订阅地址返回 HTTP %d", resp.StatusCode)
	}
	return string(b), nil
}
