package main

import (
	"encoding/base64"
	"fmt"
	"net/netip"
	"strconv"
	"strings"
)

// OVPNConfig 是 .ovpn 里路由端 OpenVPN 客户端需要的部分。
// 映射口径与 hiddify/ray2sing 的 ParseOVPN 和 hiddify-sing-box openvpn-client 端点一致。
type OVPNConfig struct {
	Host         string
	Port         int
	Proto        string
	Cipher       string
	DataCiphers  []string
	DataFallback string
	Auth         string
	RemoteTLS    string
	CA           string
	Cert         string
	Key          string
	WrapType     string // tls_auth / tls_crypt / tls_crypt_v2
	WrapKey      string
	WrapDir      string // server / client
	Username     string
	Password     string
	CompLZO      string
	Compression  string
	Raw          string
}

// parseOVPN 解析 .ovpn 文本。只做路由端需要的字段，内联证书/密钥原样保留。
func parseOVPN(profile string) OVPNConfig {
	o := OVPNConfig{Port: 0, Proto: "udp"}
	blocks := map[string]string{}
	var blockName string
	var blockLines []string
	var keyDirection, tlsAuthDir string
	closeBlock := func() {
		if blockName != "" {
			blocks[blockName] = strings.Join(blockLines, "\n")
		}
		blockName, blockLines = "", nil
	}
	for _, raw := range strings.Split(strings.ReplaceAll(profile, "\r", ""), "\n") {
		line := strings.TrimSpace(strings.TrimPrefix(raw, "\ufeff"))
		if blockName != "" {
			lower := strings.ToLower(line)
			end := "</" + blockName + ">"
			if i := strings.Index(lower, end); i >= 0 {
				content := strings.TrimSpace(line[:i])
				if content != "" {
					blockLines = append(blockLines, content)
				}
				closeBlock()
				continue
			}
			if line != "" {
				blockLines = append(blockLines, line)
			}
			continue
		}
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if strings.HasPrefix(line, "<") && !strings.HasPrefix(line, "</") {
			if end := strings.Index(line, ">"); end > 1 {
				name := strings.ToLower(strings.TrimSpace(line[1:end]))
				rest := strings.TrimSpace(line[end+1:])
				if rest != "" && (rest[0] == '#' || rest[0] == ';') {
					rest = ""
				}
				if strings.Contains(strings.ToLower(rest), "</"+name+">") {
					// 单行块
					i := strings.Index(strings.ToLower(rest), "</"+name+">")
					blocks[name] = strings.TrimSpace(rest[:i])
					continue
				}
				blockName = name
				blockLines = nil
				if rest != "" {
					blockLines = append(blockLines, rest)
				}
				continue
			}
		}
		fields := ovpnFields(line)
		if len(fields) == 0 {
			continue
		}
		d := strings.ToLower(strings.TrimPrefix(fields[0], "--"))
		args := fields[1:]
		arg := func(i int) string {
			if i < len(args) {
				return args[i]
			}
			return ""
		}
		switch d {
		case "remote":
			if o.Host == "" {
				o.Host = arg(0)
				if p, err := strconv.Atoi(arg(1)); err == nil && p > 0 && p < 65536 {
					o.Port = p
				}
				if n := ovpnNetwork(arg(2)); n != "" {
					o.Proto = n
				}
			}
		case "port", "rport":
			if p, err := strconv.Atoi(arg(0)); err == nil && p > 0 && p < 65536 && o.Port == 0 {
				o.Port = p
			}
		case "proto":
			if n := ovpnNetwork(arg(0)); n != "" {
				o.Proto = n
			}
		case "cipher":
			o.Cipher = strings.ToUpper(arg(0))
		case "data-ciphers", "ncp-ciphers":
			seen := map[string]bool{}
			for _, c := range strings.Split(arg(0), ":") {
				c = strings.ToUpper(strings.TrimSpace(c))
				if c != "" && safeCipherName(c) && !seen[c] {
					seen[c] = true
					o.DataCiphers = append(o.DataCiphers, c)
				}
			}
		case "data-ciphers-fallback":
			o.DataFallback = strings.ToUpper(arg(0))
		case "auth":
			o.Auth = strings.ToUpper(arg(0))
		case "tls-auth":
			o.WrapType = "tls_auth"
			tlsAuthDir = ovpnLastDirection(args)
		case "tls-crypt":
			o.WrapType = "tls_crypt"
		case "tls-crypt-v2":
			o.WrapType = "tls_crypt_v2"
		case "key-direction":
			keyDirection = arg(0)
		case "remote-cert-tls":
			o.RemoteTLS = arg(0)
		case "comp-lzo":
			if arg(0) == "" || arg(0) == "adaptive" {
				o.CompLZO = "adaptive"
			} else {
				o.CompLZO = arg(0)
			}
		case "compress":
			if arg(0) == "" {
				o.Compression = "stub"
			} else {
				o.Compression = arg(0)
			}
		}
	}
	closeBlock()
	o.Host = cleanHost(o.Host)
	o.CA = blocks["ca"]
	o.Cert = blocks["cert"]
	o.Key = blocks["key"]
	if o.WrapKey = blocks["tls-crypt-v2"]; o.WrapKey != "" {
		o.WrapType = "tls_crypt_v2"
	} else if o.WrapKey = blocks["tls-crypt"]; o.WrapKey != "" {
		o.WrapType = "tls_crypt"
	} else if o.WrapKey = blocks["tls-auth"]; o.WrapKey != "" {
		o.WrapType = "tls_auth"
	}
	if o.WrapType == "tls_auth" {
		o.WrapDir = ovpnDirection(tlsAuthDir)
		if o.WrapDir == "" {
			o.WrapDir = ovpnDirection(keyDirection)
		}
	}
	if lines := strings.Split(blocks["auth-user-pass"], "\n"); len(lines) >= 2 {
		o.Username = strings.TrimSpace(lines[0])
		o.Password = strings.TrimSpace(lines[1])
	}
	o.Raw = profile
	return o
}

func safeCipherName(name string) bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for _, r := range name {
		if !(r >= 'A' && r <= 'Z') && !(r >= 'a' && r <= 'z') &&
			!(r >= '0' && r <= '9') && r != '-' && r != '_' {
			return false
		}
	}
	return true
}

func validPEMBlock(s, marker string) bool {
	return strings.Contains(s, "-----BEGIN "+marker+"-----") &&
		strings.Contains(s, "-----END "+marker+"-----")
}

func validPrivateKeyBlock(s string) bool {
	return (strings.Contains(s, "-----BEGIN PRIVATE KEY-----") ||
		strings.Contains(s, "-----BEGIN RSA PRIVATE KEY-----") ||
		strings.Contains(s, "-----BEGIN EC PRIVATE KEY-----")) &&
		(strings.Contains(s, "-----END PRIVATE KEY-----") ||
			strings.Contains(s, "-----END RSA PRIVATE KEY-----") ||
			strings.Contains(s, "-----END EC PRIVATE KEY-----"))
}

func cleanHost(h string) string {
	h = strings.TrimSpace(h)
	if i := strings.Index(h, " "); i > 0 {
		h = h[:i]
	}
	return h
}

func ovpnFields(line string) []string {
	var out []string
	var cur strings.Builder
	quoted, has := false, false
	for _, r := range line {
		switch {
		case r == '"':
			quoted, has = !quoted, true
		case (r == ' ' || r == '\t') && !quoted:
			if has {
				out = append(out, cur.String())
				cur.Reset()
				has = false
			}
		default:
			cur.WriteRune(r)
			has = true
		}
	}
	if has {
		out = append(out, cur.String())
	}
	return out
}

func ovpnNetwork(proto string) string {
	proto = strings.TrimSuffix(strings.ToLower(proto), "-client")
	switch proto {
	case "udp", "udp4", "udp6", "tcp", "tcp4", "tcp6":
		return proto
	}
	return ""
}

func ovpnLastDirection(args []string) string {
	if n := len(args); n > 0 && (args[n-1] == "0" || args[n-1] == "1") {
		return args[n-1]
	}
	return ""
}

func ovpnDirection(d string) string {
	switch d {
	case "0":
		return "server"
	case "1":
		return "client"
	}
	return ""
}

// buildOpenVPNEndpoint 把一台 VPNGate 节点转成 hiddify-core / sing-box 的
// openvpn-client endpoint。免费家宽必须 detour 到 WARP 前置，warpTag 为空时拒绝生成直连节点。
func buildOpenVPNEndpoint(n FreeNode, tag, warpTag string) (map[string]any, bool, error) {
	if strings.TrimSpace(warpTag) == "" {
		return nil, false, fmt.Errorf("缺少 WARP 前置，拒绝直连 VPNGate")
	}
	b64 := strings.TrimSpace(n.OvpnB64)
	if b64 == "" || len(b64) > 700*1024 {
		return nil, false, fmt.Errorf("配置为空或过大")
	}
	b, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(b) == 0 || len(b) > 512*1024 {
		return nil, false, fmt.Errorf("配置 base64 无效或过大")
	}
	o := parseOVPN(string(b))
	host := n.IP
	if host == "" {
		host = o.Host
	}
	if addr, err := netip.ParseAddr(strings.TrimSpace(host)); err != nil || !addr.Is4() {
		return nil, false, fmt.Errorf("节点地址不是 IPv4")
	}
	port := n.Port
	if port <= 0 {
		port = o.Port
	}
	if port <= 0 || port > 65535 {
		return nil, false, fmt.Errorf("节点端口无效")
	}
	network := "tcp"
	if !strings.HasPrefix(o.Proto, "tcp") {
		network = "udp"
	}
	if !validPEMBlock(o.CA, "CERTIFICATE") {
		return nil, false, fmt.Errorf("没有有效内联 CA 证书")
	}
	if (o.Cert == "") != (o.Key == "") {
		return nil, false, fmt.Errorf("客户端证书和私钥不完整")
	}
	if o.Cert != "" && (!validPEMBlock(o.Cert, "CERTIFICATE") || !validPrivateKeyBlock(o.Key)) {
		return nil, false, fmt.Errorf("客户端证书或私钥格式无效")
	}
	if o.WrapKey != "" && (!strings.Contains(o.WrapKey, "-----BEGIN ") || !strings.Contains(o.WrapKey, "-----END ")) {
		return nil, false, fmt.Errorf("tls 密钥块格式无效")
	}
	tls := map[string]any{}
	if o.CA != "" {
		tls["certificate"] = o.CA
	}
	if o.Cert != "" && o.Key != "" {
		tls["client_certificate"] = o.Cert
		tls["client_key"] = o.Key
	}
	if o.RemoteTLS != "" {
		tls["remote_certificate_tls"] = o.RemoteTLS
	}
	if o.WrapKey != "" {
		cw := map[string]any{"type": o.WrapType, "key": o.WrapKey}
		if o.WrapType == "tls_auth" && o.WrapDir != "" {
			cw["direction"] = o.WrapDir
		}
		tls["control_wrap"] = cw
	}
	ep := map[string]any{
		"type":        "openvpn-client",
		"tag":         tag,
		"server":      host,
		"server_port": port,
		"network":     network,
		"mode":        "tls",
		"username":    "vpn",
		"password":    "vpn",
		"auth_retry":  "nointeract",
		"tls":         tls,
	}
	if o.Username != "" {
		ep["username"] = o.Username
		ep["password"] = o.Password
	}
	ciphers := o.DataCiphers
	if len(ciphers) == 0 && o.Cipher != "" {
		ciphers = append(ciphers, o.Cipher)
	}
	if len(ciphers) > 0 {
		ep["data_ciphers"] = ciphers
	}
	fallback := o.DataFallback
	if fallback == "" && o.Cipher != "" {
		fallback = o.Cipher
	}
	if fallback != "" {
		ep["data_ciphers_fallback"] = fallback
	}
	if o.Auth != "" {
		ep["auth"] = o.Auth
	}
	if o.CompLZO != "" {
		ep["compression_lzo"] = o.CompLZO
	}
	if o.Compression != "" {
		ep["compression"] = o.Compression
	}
	ep["detour"] = warpTag
	ep["mtu"] = 1200
	ep["mss_fix"] = 1160
	return ep, true, nil
}

// warpEndpoint 用 hiddify-core 原生 warp 端点做 WARP 前置（MASQUE over HTTP/2）。
// 与 Windows 版 usque --http2 同一条路：不用额外二进制，也不多一个常驻内核。
func warpEndpoint(tag string) map[string]any {
	return map[string]any{
		"type":              "warp",
		"tag":               tag,
		"mode":              "masque",
		"unique_identifier": tag,
		"masque": map[string]any{
			"enabled": true,
			"vhttp":   "h2",
		},
	}
}
