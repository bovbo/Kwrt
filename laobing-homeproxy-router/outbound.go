package main

import (
	"strings"
)

// proxyToOutbound 把统一节点转成 hiddify-core / sing-box 的 outbound。
// 字段口径对齐 HomeProxy 的 generate_client.uc 与 sing-box JSON 配置。
func proxyToOutbound(p Proxy, tag string) map[string]any {
	o := map[string]any{
		"tag":         tag,
		"server":      p.Server,
		"server_port": p.Port,
	}
	switch p.Type {
	case "vless":
		o["type"] = "vless"
		o["uuid"] = p.UUID
		if p.Flow != "" {
			o["flow"] = p.Flow
		}
		if tls := buildTLS(p, true); tls != nil {
			o["tls"] = tls
		}
		addTransport(o, p)
	case "vmess":
		o["type"] = "vmess"
		o["uuid"] = p.UUID
		o["security"] = firstNonEmpty(p.Cipher, "auto")
		o["alter_id"] = atoiSafe(firstNonEmpty(p.AlterID, "0"))
		if p.TLS || p.SNI != "" {
			o["tls"] = buildTLS(p, false)
		}
		addTransport(o, p)
	case "trojan":
		o["type"] = "trojan"
		o["password"] = p.Password
		if tls := buildTLS(p, true); tls != nil {
			o["tls"] = tls
		}
		addTransport(o, p)
	case "hysteria2":
		o["type"] = "hysteria2"
		o["password"] = p.Password
		o["tls"] = buildTLS(p, true)
		if p.Obfs != "" {
			o["obfs"] = map[string]any{"type": p.Obfs, "password": p.ObfsPass}
		}
		if n := atoiSafe(p.Up); n > 0 {
			o["up_mbps"] = n
		}
		if n := atoiSafe(p.Down); n > 0 {
			o["down_mbps"] = n
		}
	case "hysteria":
		o["type"] = "hysteria"
		if p.Password != "" {
			o["auth_str"] = p.Password
		}
		o["tls"] = buildTLS(p, true)
		if p.Obfs != "" {
			o["obfs"] = p.Obfs
		}
		up, down := atoiSafe(p.Up), atoiSafe(p.Down)
		if up <= 0 {
			up = 100
		}
		if down <= 0 {
			down = 100
		}
		o["up_mbps"], o["down_mbps"] = up, down
	case "tuic":
		o["type"] = "tuic"
		o["uuid"] = p.UUID
		o["password"] = p.Password
		o["congestion_control"] = firstNonEmpty(p.Congestion, "bbr")
		o["udp_relay_mode"] = firstNonEmpty(p.UDPRelay, "native")
		o["tls"] = buildTLS(p, true)
	case "anytls":
		o["type"] = "anytls"
		o["password"] = p.Password
		o["tls"] = buildTLS(p, true)
	case "ss":
		o["type"] = "shadowsocks"
		o["method"] = firstNonEmpty(p.Cipher, "aes-256-gcm")
		o["password"] = p.Password
		if p.Plugin != "" {
			o["plugin"] = p.Plugin
			var parts []string
			if p.Plugin == "obfs" {
				parts = append(parts, "obfs="+firstNonEmpty(p.PluginMode, "http"))
				if p.PluginHost != "" {
					parts = append(parts, "obfs-host="+p.PluginHost)
				}
			} else {
				if p.PluginMode != "" {
					parts = append(parts, "mode="+p.PluginMode)
				}
				if p.PluginHost != "" {
					parts = append(parts, "host="+p.PluginHost)
				}
				if p.PluginPath != "" {
					parts = append(parts, "path="+p.PluginPath)
				}
				if p.PluginTLS {
					parts = append(parts, "tls")
				}
			}
			if len(parts) > 0 {
				o["plugin_opts"] = strings.Join(parts, ";")
			}
		}
	case "socks5":
		o["type"] = "socks"
		o["version"] = "5"
		if p.UUID != "" {
			o["username"], o["password"] = p.UUID, p.Password
		}
		if p.TLS {
			o["tls"] = buildTLS(p, false)
		}
	case "http":
		o["type"] = "http"
		if p.UUID != "" {
			o["username"], o["password"] = p.UUID, p.Password
		}
		if p.TLS {
			o["tls"] = buildTLS(p, false)
		}
	default:
		return nil
	}
	return o
}

func buildTLS(p Proxy, defaultEnabled bool) map[string]any {
	if !defaultEnabled && !p.TLS && p.SNI == "" {
		return nil
	}
	t := map[string]any{"enabled": true}
	if p.SNI != "" {
		t["server_name"] = p.SNI
	}
	if p.Insecure || p.PinSHA256 != "" {
		t["insecure"] = p.Insecure
	}
	if p.ALPN != "" {
		var alpn []string
		for _, a := range strings.Split(p.ALPN, ",") {
			if a = strings.TrimSpace(a); a != "" {
				alpn = append(alpn, a)
			}
		}
		if len(alpn) > 0 {
			t["alpn"] = alpn
		}
	}
	fp := p.Fingerprint
	reality := p.Security == "reality" || p.RealityPub != ""
	if reality {
		if fp == "" {
			fp = "chrome"
		}
		t["reality"] = map[string]any{
			"enabled":    true,
			"public_key": p.RealityPub,
			"short_id":   p.ShortID,
		}
	}
	if fp != "" {
		t["utls"] = map[string]any{"enabled": true, "fingerprint": fp}
	} else if reality {
		t["utls"] = map[string]any{"enabled": true, "fingerprint": "chrome"}
	}
	return t
}

func addTransport(o map[string]any, p Proxy) {
	network := strings.ToLower(p.Network)
	if network == "" || network == "tcp" {
		return
	}
	if network == "ws" || p.HttpUpgrade || network == "httpupgrade" {
		tr := map[string]any{"type": "ws", "path": firstNonEmpty(p.Path, "/")}
		if p.Host != "" {
			tr["headers"] = map[string]any{"Host": p.Host}
		}
		if p.HttpUpgrade || network == "httpupgrade" {
			tr["type"] = "httpupgrade"
			tr["host"] = p.Host
			delete(tr, "headers")
		}
		o["transport"] = tr
		return
	}
	switch network {
	case "grpc":
		o["transport"] = map[string]any{"type": "grpc", "service_name": p.Path}
	case "http", "h2":
		tr := map[string]any{"type": "http", "path": firstNonEmpty(p.Path, "/")}
		if p.Host != "" {
			tr["host"] = strings.Split(p.Host, ",")
		}
		o["transport"] = tr
	}
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" {
			return v
		}
	}
	return ""
}
