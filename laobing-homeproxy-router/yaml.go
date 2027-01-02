package main

// Clash / Mihomo YAML 订阅解析（标准库手写子集，不引入外部依赖：
// OpenWrt 包只拷贝 *.go + go.mod，外部 YAML 库会让固件编译断掉）。
// 支持订阅里实际出现的写法：块映射/列表（含无缩进列表）、flow 映射/列表、
// 单/双引号、块标量 | >、注释、锚点/别名/合并键。不支持的写法按跳过计数，
// 不猜、不生成半成品节点。

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
)

// importedNode 是订阅里解析出的一个待装配节点（outbound 或 endpoint）。
// Dialer 是订阅内部的链式前置名字（Clash dialer-proxy / sing-box detour），
// 装配时换成 homeip 自己的 tag；解析不到就跳过该节点，绝不留悬空 detour。
type importedNode struct {
	Label  string
	Server string
	Port   int
	Obj    map[string]any
	Dialer string
}

// ---------- YAML 子集解析 ----------

type yamlLine struct {
	indent int
	text   string
}

type yamlParser struct {
	lines   []yamlLine
	anchors map[string]any
}

func parseYAMLSubset(body string) (any, error) {
	body = strings.ReplaceAll(body, "\r\n", "\n")
	var lines []yamlLine
	for _, raw := range strings.Split(body, "\n") {
		raw = strings.ReplaceAll(raw, "\t", "  ")
		trimmed := strings.TrimRight(raw, " ")
		text := strings.TrimLeft(trimmed, " ")
		lines = append(lines, yamlLine{indent: len(trimmed) - len(text), text: text})
	}
	p := &yamlParser{lines: lines, anchors: map[string]any{}}
	v, _ := p.parseBlock(0, 0)
	if v == nil {
		return nil, fmt.Errorf("YAML 解析为空")
	}
	return v, nil
}

func (p *yamlParser) skipBlank(i int) int {
	for i < len(p.lines) {
		t := strings.TrimSpace(p.lines[i].text)
		if t == "" || strings.HasPrefix(t, "#") || t == "---" || t == "..." {
			i++
			continue
		}
		break
	}
	return i
}

// parseBlock 从第 i 行起解析一个块（映射/列表/标量），返回其值与下一行号。
func (p *yamlParser) parseBlock(i, minIndent int) (any, int) {
	i = p.skipBlank(i)
	if i >= len(p.lines) || p.lines[i].indent < minIndent {
		return nil, i
	}
	indent := p.lines[i].indent
	text := p.lines[i].text
	if text == "-" || strings.HasPrefix(text, "- ") {
		return p.parseList(i, indent)
	}
	if _, _, ok := splitYAMLKey(text); ok {
		return p.parseMap(i, indent)
	}
	// 单行标量（可能是 flow）
	v, next := p.parseInlineValue(i, indent, text)
	return v, next
}

func (p *yamlParser) parseList(i, indent int) (any, int) {
	var out []any
	for {
		i = p.skipBlank(i)
		if i >= len(p.lines) || p.lines[i].indent != indent {
			return out, i
		}
		text := p.lines[i].text
		if text != "-" && !strings.HasPrefix(text, "- ") {
			return out, i
		}
		rest := strings.TrimSpace(strings.TrimPrefix(text, "-"))
		if rest == "" {
			v, next := p.parseBlock(i+1, indent+1)
			out = append(out, v)
			i = next
			continue
		}
		// 把 "- key: val" 的第一项改写成虚拟行，交给块解析，
		// 后续同缩进的键自然并入同一映射；下一列表项缩进更小会自动停。
		saved := p.lines[i]
		p.lines[i] = yamlLine{indent: indent + 2, text: rest}
		v, next := p.parseBlock(i, indent+2)
		p.lines[i] = saved
		out = append(out, v)
		i = next
	}
}

func (p *yamlParser) parseMap(i, indent int) (any, int) {
	out := map[string]any{}
	for {
		i = p.skipBlank(i)
		if i >= len(p.lines) || p.lines[i].indent != indent {
			return out, i
		}
		key, rest, ok := splitYAMLKey(p.lines[i].text)
		if !ok {
			return out, i
		}
		rest = strings.TrimSpace(rest)
		var v any
		var next int
		switch {
		case rest == "":
			// 嵌套块；列表允许与键同缩进（Clash 常见无缩进列表）
			j := p.skipBlank(i + 1)
			if j < len(p.lines) && p.lines[j].indent == indent &&
				(p.lines[j].text == "-" || strings.HasPrefix(p.lines[j].text, "- ")) {
				v, next = p.parseList(j, indent)
			} else {
				v, next = p.parseBlock(i+1, indent+1)
			}
		case isBlockScalarHeader(rest):
			v, next = p.parseBlockScalar(i+1, indent, rest)
		default:
			v, next = p.parseInlineValue(i, indent, rest)
		}
		if key == "<<" {
			if m, ok := v.(map[string]any); ok {
				for k, mv := range m {
					if _, exists := out[k]; !exists {
						out[k] = mv
					}
				}
			}
		} else {
			out[key] = v
		}
		i = next
	}
}

func isBlockScalarHeader(s string) bool {
	if s == "" || (s[0] != '|' && s[0] != '>') {
		return false
	}
	rest := strings.TrimSpace(s[1:])
	rest = strings.Trim(rest, "+-0123456789")
	return rest == "" || strings.HasPrefix(rest, "#")
}

func (p *yamlParser) parseBlockScalar(i, parentIndent int, header string) (any, int) {
	folded := strings.HasPrefix(header, ">")
	keep := strings.Contains(header, "+")
	strip := strings.Contains(header, "-")
	var raw []yamlLine
	for i < len(p.lines) {
		ln := p.lines[i]
		if strings.TrimSpace(ln.text) != "" && ln.indent <= parentIndent {
			break
		}
		raw = append(raw, ln)
		i++
	}
	// 去掉尾部空行（keep 时保留一个换行语义即可）
	for len(raw) > 0 && strings.TrimSpace(raw[len(raw)-1].text) == "" {
		raw = raw[:len(raw)-1]
	}
	if len(raw) == 0 {
		return "", i
	}
	base := -1
	for _, ln := range raw {
		if strings.TrimSpace(ln.text) != "" && (base < 0 || ln.indent < base) {
			base = ln.indent
		}
	}
	var parts []string
	for _, ln := range raw {
		if strings.TrimSpace(ln.text) == "" {
			parts = append(parts, "")
			continue
		}
		pad := ln.indent - base
		if pad < 0 {
			pad = 0
		}
		parts = append(parts, strings.Repeat(" ", pad)+ln.text)
	}
	var s string
	if folded {
		s = strings.Join(parts, " ")
		s = strings.ReplaceAll(s, "  ", "\n")
	} else {
		s = strings.Join(parts, "\n")
	}
	if !strip {
		s += "\n"
	}
	_ = keep
	return s, i
}

// parseInlineValue 解析行内值；flow/引号未闭合时向后吞行拼接。
func (p *yamlParser) parseInlineValue(i, indent int, text string) (any, int) {
	s := text
	next := i + 1
	for !inlineBalanced(s) && next < len(p.lines) {
		s += " " + strings.TrimSpace(p.lines[next].text)
		next++
	}
	return p.parseScalar(s), next
}

func inlineBalanced(s string) bool {
	depth := 0
	var quote byte
	for i := 0; i < len(s); i++ {
		c := s[i]
		if quote == '"' {
			if c == '\\' {
				i++
			} else if c == '"' {
				quote = 0
			}
			continue
		}
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '[', '{':
			depth++
		case ']', '}':
			depth--
		}
	}
	return depth <= 0 && quote == 0
}

// splitYAMLKey 拆 "key: rest"；键可带引号。冒号须在行尾或后跟空格。
func splitYAMLKey(text string) (key, rest string, ok bool) {
	if text == "" {
		return "", "", false
	}
	if text[0] == '"' || text[0] == '\'' {
		q := text[0]
		for i := 1; i < len(text); i++ {
			if q == '"' && text[i] == '\\' {
				i++
				continue
			}
			if text[i] == q {
				if i+1 < len(text) && text[i+1] == ':' &&
					(i+2 == len(text) || text[i+2] == ' ') {
					k, _ := parseYAMLQuoted(text[:i+1])
					return k, strings.TrimSpace(text[i+2:]), true
				}
				return "", "", false
			}
		}
		return "", "", false
	}
	depth := 0
	for i := 0; i < len(text); i++ {
		switch text[i] {
		case '[', '{':
			depth++
		case ']', '}':
			depth--
		case ':':
			if depth == 0 && (i+1 == len(text) || text[i+1] == ' ') {
				k := strings.TrimSpace(text[:i])
				if k == "" || strings.Contains(k, " ") && k != "<<" {
					// 含空格的未引号键在订阅里不存在，多半是普通标量行
					if strings.Contains(k, " ") {
						return "", "", false
					}
				}
				return k, strings.TrimSpace(text[i+1:]), true
			}
		}
	}
	return "", "", false
}

func parseYAMLQuoted(s string) (string, bool) {
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		if u, err := strconv.Unquote(s); err == nil {
			return u, true
		}
		// YAML 双引号转义与 Go 不完全一致，手动处理常见项
		r := strings.NewReplacer(`\n`, "\n", `\r`, "\r", `\t`, "\t", `\"`, `"`, `\\`, `\`)
		return r.Replace(s[1 : len(s)-1]), true
	}
	if len(s) >= 2 && s[0] == '\'' && s[len(s)-1] == '\'' {
		return strings.ReplaceAll(s[1:len(s)-1], "''", "'"), true
	}
	return s, false
}

// parseScalar 解析行内标量/flow/锚点/别名。
func (p *yamlParser) parseScalar(s string) any {
	s = strings.TrimSpace(s)
	// 去掉行尾注释（引号/flow 内的 # 不算）
	s = stripYAMLComment(s)
	if s == "" {
		return nil
	}
	if strings.HasPrefix(s, "&") {
		if sp := strings.Index(s, " "); sp > 0 {
			name := s[1:sp]
			v := p.parseScalar(s[sp+1:])
			p.anchors[name] = v
			return v
		}
		return nil
	}
	if strings.HasPrefix(s, "*") {
		return p.anchors[strings.TrimSpace(s[1:])]
	}
	if strings.HasPrefix(s, "!") { // 标签 !!str 等，忽略标签取其后值
		if sp := strings.Index(s, " "); sp > 0 {
			return p.parseScalar(s[sp+1:])
		}
		return nil
	}
	if s[0] == '{' || s[0] == '[' {
		fp := &flowParser{s: s, p: p}
		return fp.parseValue()
	}
	if q, ok := parseYAMLQuoted(s); ok {
		return q
	}
	switch strings.ToLower(s) {
	case "true", "yes", "on":
		return true
	case "false", "no", "off":
		return false
	case "null", "~":
		return nil
	}
	if n, err := strconv.Atoi(s); err == nil {
		return n
	}
	if f, err := strconv.ParseFloat(s, 64); err == nil && strings.ContainsAny(s, ".eE") {
		return f
	}
	return s
}

func stripYAMLComment(s string) string {
	var quote byte
	depth := 0
	for i := 0; i < len(s); i++ {
		c := s[i]
		if quote == '"' {
			if c == '\\' {
				i++
			} else if c == '"' {
				quote = 0
			}
			continue
		}
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			continue
		}
		switch c {
		case '"', '\'':
			quote = c
		case '[', '{':
			depth++
		case ']', '}':
			depth--
		case '#':
			if depth == 0 && i > 0 && s[i-1] == ' ' {
				return strings.TrimSpace(s[:i])
			}
		}
	}
	return s
}

// flowParser 解析 {k: v, ...} / [a, b]。
type flowParser struct {
	s string
	i int
	p *yamlParser
}

func (f *flowParser) skipWS() {
	for f.i < len(f.s) && (f.s[f.i] == ' ' || f.s[f.i] == '\t') {
		f.i++
	}
}

func (f *flowParser) parseValue() any {
	f.skipWS()
	if f.i >= len(f.s) {
		return nil
	}
	switch f.s[f.i] {
	case '{':
		f.i++
		out := map[string]any{}
		for {
			f.skipWS()
			if f.i < len(f.s) && f.s[f.i] == '}' {
				f.i++
				return out
			}
			k := fmt.Sprint(f.parseValue())
			f.skipWS()
			if f.i < len(f.s) && f.s[f.i] == ':' {
				f.i++
			}
			out[k] = f.parseValue()
			f.skipWS()
			if f.i < len(f.s) && f.s[f.i] == ',' {
				f.i++
			}
		}
	case '[':
		f.i++
		var out []any
		for {
			f.skipWS()
			if f.i < len(f.s) && f.s[f.i] == ']' {
				f.i++
				return out
			}
			out = append(out, f.parseValue())
			f.skipWS()
			if f.i < len(f.s) && f.s[f.i] == ',' {
				f.i++
			}
		}
	case '"', '\'':
		q := f.s[f.i]
		start := f.i
		f.i++
		for f.i < len(f.s) {
			if q == '"' && f.s[f.i] == '\\' {
				f.i += 2
				continue
			}
			if f.s[f.i] == q {
				if q == '\'' && f.i+1 < len(f.s) && f.s[f.i+1] == '\'' {
					f.i += 2
					continue
				}
				f.i++
				break
			}
			f.i++
		}
		v, _ := parseYAMLQuoted(f.s[start:f.i])
		return v
	default:
		start := f.i
		for f.i < len(f.s) && !strings.ContainsRune(",}]", rune(f.s[f.i])) {
			// flow 映射里键后跟 ": "，标量到冒号为止（值里的冒号如 URL 不带空格后跟）
			if f.s[f.i] == ':' && f.i+1 < len(f.s) && (f.s[f.i+1] == ' ' || f.s[f.i+1] == ',' || f.s[f.i+1] == '}') {
				break
			}
			f.i++
		}
		return f.p.parseScalar(strings.TrimSpace(f.s[start:f.i]))
	}
}

// ---------- 取值助手 ----------

func yMap(v any) map[string]any {
	m, _ := v.(map[string]any)
	return m
}

func yStr(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k]; ok && v != nil {
			if s := strings.TrimSpace(fmt.Sprint(v)); s != "" {
				return s
			}
		}
	}
	return ""
}

func yInt(m map[string]any, keys ...string) int {
	for _, k := range keys {
		switch v := m[k].(type) {
		case int:
			return v
		case float64:
			return int(v)
		case string:
			if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
				return n
			}
		}
	}
	return 0
}

func yBool(m map[string]any, keys ...string) bool {
	for _, k := range keys {
		switch v := m[k].(type) {
		case bool:
			return v
		case string:
			if v == "true" || v == "1" {
				return true
			}
		}
	}
	return false
}

func yStrList(v any) []string {
	switch t := v.(type) {
	case []any:
		var out []string
		for _, e := range t {
			if e != nil {
				out = append(out, fmt.Sprint(e))
			}
		}
		return out
	case string:
		if t == "" {
			return nil
		}
		return []string{t}
	}
	return nil
}

// ---------- Clash/Mihomo proxies → homeip 节点 ----------

// parseClashYAML 解析 Clash/Mihomo YAML 的 proxies 段。
// ok=false 表示这不是 Clash YAML（没有 proxies 列表），调用方走其它格式。
func parseClashYAML(body string) (proxies []Proxy, endpoints []importedNode, skipped int, ok bool) {
	doc, err := parseYAMLSubset(body)
	if err != nil {
		return nil, nil, 0, false
	}
	root := yMap(doc)
	list, isList := root["proxies"].([]any)
	if !isList {
		return nil, nil, 0, false
	}
	// proxy-groups 只用于把 dialer-proxy 指向的组名解析到组内第一台可用节点
	groups := map[string][]string{}
	if gl, isList := root["proxy-groups"].([]any); isList {
		for _, g := range gl {
			gm := yMap(g)
			if gm == nil {
				continue
			}
			groups[yStr(gm, "name")] = yStrList(gm["proxies"])
		}
	}
	var resolveDialer func(name string, depth int) string
	resolveDialer = func(name string, depth int) string {
		if name == "" || depth > 4 {
			return name
		}
		if members, isGroup := groups[name]; isGroup {
			for _, member := range members {
				if member == "DIRECT" || member == "REJECT" {
					continue
				}
				return resolveDialer(member, depth+1)
			}
			return ""
		}
		return name
	}
	for _, item := range list {
		m := yMap(item)
		if m == nil {
			skipped++
			continue
		}
		dialer := resolveDialer(yStr(m, "dialer-proxy"), 0)
		switch strings.ToLower(yStr(m, "type")) {
		case "wireguard":
			if ep, good := clashWireGuardEndpoint(m); good {
				ep.Dialer = dialer
				endpoints = append(endpoints, ep)
			} else {
				skipped++
			}
		case "masque":
			if ep, good := clashMasqueEndpoint(m); good {
				ep.Dialer = dialer
				endpoints = append(endpoints, ep)
			} else {
				skipped++
			}
		case "openvpn":
			if ep, good := clashOpenVPNEndpoint(m); good {
				ep.Dialer = dialer
				endpoints = append(endpoints, ep)
			} else {
				skipped++
			}
		case "direct", "reject", "dns":
			// 不是节点，不计数
		default:
			if p, good := clashProxy(m); good {
				p.Dialer = dialer
				proxies = append(proxies, p)
			} else {
				skipped++
			}
		}
	}
	// 排序：被 dialer 引用的前置最先，其次带 dialer 的落地，最后其余。
	// 隧道额度截断时先保住「前置+落地」链，而不是按 YAML 顺序全是载体。
	referenced := map[string]bool{}
	for _, ep := range endpoints {
		if ep.Dialer != "" {
			referenced[ep.Dialer] = true
		}
	}
	for _, p := range proxies {
		if p.Dialer != "" {
			referenced[p.Dialer] = true
		}
	}
	rank := func(n importedNode) int {
		switch {
		case referenced[n.Label]:
			return 0
		case n.Dialer != "":
			return 1
		default:
			return 2
		}
	}
	sort.SliceStable(endpoints, func(a, b int) bool { return rank(endpoints[a]) < rank(endpoints[b]) })
	return proxies, endpoints, skipped, true
}

// clashProxy 把 Clash 普通协议节点转成统一 Proxy（再走 proxyToOutbound）。
func clashProxy(m map[string]any) (Proxy, bool) {
	typ := strings.ToLower(yStr(m, "type"))
	p := Proxy{
		Name:     yStr(m, "name"),
		Server:   yStr(m, "server"),
		Port:     yInt(m, "port"),
		UUID:     yStr(m, "uuid"),
		Password: yStr(m, "password"),
		Network:  strings.ToLower(yStr(m, "network")),
		SNI:      yStr(m, "servername", "sni"),
		Flow:     yStr(m, "flow"),
		Insecure: yBool(m, "skip-cert-verify"),
		TLS:      yBool(m, "tls"),
	}
	if p.Server == "" || p.Port <= 0 || p.Port > 65535 {
		return Proxy{}, false
	}
	if ws := yMap(m["ws-opts"]); ws != nil {
		p.Path = yStr(ws, "path")
		if h := yMap(ws["headers"]); h != nil {
			p.Host = yStr(h, "Host", "host")
		}
		if p.Network == "" {
			p.Network = "ws"
		}
	}
	if grpc := yMap(m["grpc-opts"]); grpc != nil {
		p.Path = yStr(grpc, "grpc-service-name")
		if p.Network == "" {
			p.Network = "grpc"
		}
	}
	if h2 := yMap(m["h2-opts"]); h2 != nil {
		p.Path = yStr(h2, "path")
		if hosts := yStrList(h2["host"]); len(hosts) > 0 {
			p.Host = strings.Join(hosts, ",")
		}
		if p.Network == "" {
			p.Network = "h2"
		}
	}
	if reality := yMap(m["reality-opts"]); reality != nil {
		p.RealityPub = yStr(reality, "public-key")
		p.ShortID = yStr(reality, "short-id")
		p.Security = "reality"
		p.TLS = true
	}
	p.Fingerprint = yStr(m, "client-fingerprint", "fingerprint")
	if alpn := yStrList(m["alpn"]); len(alpn) > 0 {
		p.ALPN = strings.Join(alpn, ",")
	}
	switch typ {
	case "vless":
		p.Type = "vless"
		if p.UUID == "" {
			return Proxy{}, false
		}
	case "vmess":
		p.Type = "vmess"
		p.AlterID = strconv.Itoa(yInt(m, "alterId", "alter-id"))
		p.Cipher = yStr(m, "cipher")
		if p.UUID == "" {
			return Proxy{}, false
		}
	case "trojan":
		p.Type = "trojan"
		p.TLS = true
		if p.Password == "" {
			return Proxy{}, false
		}
	case "ss":
		p.Type = "ss"
		p.Cipher = yStr(m, "cipher")
		p.Plugin = yStr(m, "plugin")
		if opts := yMap(m["plugin-opts"]); opts != nil {
			p.PluginMode = yStr(opts, "mode")
			p.PluginHost = yStr(opts, "host")
			p.PluginPath = yStr(opts, "path")
			p.PluginTLS = yBool(opts, "tls")
		}
		if p.Password == "" || p.Cipher == "" {
			return Proxy{}, false
		}
	case "hysteria2", "hy2":
		p.Type = "hysteria2"
		p.Obfs = yStr(m, "obfs")
		p.ObfsPass = yStr(m, "obfs-password")
		p.Up = yStr(m, "up")
		p.Down = yStr(m, "down")
		if p.Password == "" {
			return Proxy{}, false
		}
	case "hysteria":
		p.Type = "hysteria"
		p.Password = yStr(m, "auth-str", "auth")
		p.Obfs = yStr(m, "obfs")
		p.Up = yStr(m, "up")
		p.Down = yStr(m, "down")
	case "tuic":
		p.Type = "tuic"
		p.Congestion = yStr(m, "congestion-controller")
		p.UDPRelay = yStr(m, "udp-relay-mode")
		if p.UUID == "" {
			return Proxy{}, false
		}
	case "anytls":
		p.Type = "anytls"
		if p.Password == "" {
			return Proxy{}, false
		}
	case "socks5", "socks":
		p.Type = "socks5"
		p.UUID = yStr(m, "username")
	case "http":
		p.Type = "http"
		p.UUID = yStr(m, "username")
	default:
		return Proxy{}, false
	}
	if p.Name == "" {
		p.Name = p.Type
	}
	return p, true
}

// clashWireGuardEndpoint：Clash wireguard（含 amnezia-wg-option）→ sing-box wireguard 端点。
// Amnezia 的混淆参数（jc/jmin/...）是客户端侧垃圾包，Cloudflare WARP 服务端不要求，
// hiddify awg 端点字段口径未在真机核过，先按普通 WireGuard 落地，不猜字段。
func clashWireGuardEndpoint(m map[string]any) (importedNode, bool) {
	name := yStr(m, "name")
	priv := yStr(m, "private-key")
	if name == "" || priv == "" {
		return importedNode{}, false
	}
	addr := yStr(m, "ip")
	addrs := []string{}
	if addr != "" {
		if !strings.Contains(addr, "/") {
			addr += "/32"
		}
		addrs = append(addrs, addr)
	}
	if addr6 := yStr(m, "ipv6"); addr6 != "" {
		if !strings.Contains(addr6, "/") {
			addr6 += "/128"
		}
		addrs = append(addrs, addr6)
	}
	if len(addrs) == 0 {
		return importedNode{}, false
	}
	var peers []map[string]any
	server, port := yStr(m, "server"), yInt(m, "port")
	if peerList, isList := m["peers"].([]any); isList {
		for _, item := range peerList {
			pm := yMap(item)
			if pm == nil {
				continue
			}
			peer := map[string]any{
				"address":    yStr(pm, "server"),
				"port":       yInt(pm, "port"),
				"public_key": yStr(pm, "public-key"),
			}
			if v := yStr(pm, "pre-shared-key"); v != "" {
				peer["pre_shared_key"] = v
			}
			if reserved := yStrList(pm["reserved"]); len(reserved) > 0 {
				var nums []int
				for _, r := range reserved {
					nums = append(nums, atoiSafe(r))
				}
				peer["reserved"] = nums
			}
			if allowed := yStrList(pm["allowed-ips"]); len(allowed) > 0 {
				peer["allowed_ips"] = allowed
			} else {
				peer["allowed_ips"] = []string{"0.0.0.0/0", "::/0"}
			}
			if ka := yInt(pm, "persistent-keepalive"); ka > 0 {
				peer["persistent_keepalive_interval"] = ka
			}
			if peer["address"] == "" || peer["public_key"] == "" {
				continue
			}
			peers = append(peers, peer)
			if server == "" {
				server, _ = peer["address"].(string)
				port, _ = peer["port"].(int)
			}
		}
	}
	if len(peers) == 0 && server != "" && yStr(m, "public-key") != "" {
		peer := map[string]any{
			"address":     server,
			"port":        port,
			"public_key":  yStr(m, "public-key"),
			"allowed_ips": []string{"0.0.0.0/0", "::/0"},
		}
		if v := yStr(m, "pre-shared-key"); v != "" {
			peer["pre_shared_key"] = v
		}
		if reserved := yStrList(m["reserved"]); len(reserved) > 0 {
			var nums []int
			for _, r := range reserved {
				nums = append(nums, atoiSafe(r))
			}
			peer["reserved"] = nums
		}
		peers = append(peers, peer)
	}
	if len(peers) == 0 {
		return importedNode{}, false
	}
	obj := map[string]any{
		"type":        "wireguard",
		"address":     addrs,
		"private_key": priv,
		"peers":       peers,
		"system":      false,
	}
	if mtu := yInt(m, "mtu"); mtu > 0 {
		obj["mtu"] = mtu
	}
	return importedNode{Label: name, Server: server, Port: port, Obj: obj}, true
}

// clashMasqueEndpoint：Clash masque → hiddify warp 端点（mode=masque + device），
// 与 generate_client.uc 的 hp_masque_link 同一口径。非 Cloudflare 的走 masque 端点。
func clashMasqueEndpoint(m map[string]any) (importedNode, bool) {
	name := yStr(m, "name")
	server := yStr(m, "server")
	port := yInt(m, "port")
	priv := yStr(m, "private-key")
	if name == "" || server == "" || priv == "" {
		return importedNode{}, false
	}
	if port <= 0 {
		port = 443
	}
	vhttp := strings.ToLower(yStr(m, "network"))
	if vhttp != "h2" && vhttp != "h3" {
		vhttp = "h3"
	}
	sni := yStr(m, "sni", "servername")
	ip := strings.Split(yStr(m, "ip"), "/")[0]
	device := map[string]any{
		"private_key":         priv,
		"endpoint_public_key": yStr(m, "public-key"),
	}
	if ip != "" {
		device["ipv4"] = ip
	}
	endpoint := server
	if strings.Contains(server, ":") && !strings.HasPrefix(server, "[") {
		endpoint = "[" + server + "]"
	}
	endpoint = fmt.Sprintf("%s:%d", endpoint, port)
	if vhttp == "h2" {
		device["endpoint_h2_v4"] = endpoint
	} else {
		device["endpoint_v4"] = endpoint
	}
	isWarp := sni == "" || strings.Contains(strings.ToLower(sni), "cloudflare") ||
		strings.Contains(strings.ToLower(yStr(m, "uri")), "cloudflare")
	mtu := yInt(m, "mtu")
	if mtu <= 0 {
		mtu = 1280
	}
	var obj map[string]any
	if isWarp {
		obj = map[string]any{
			"type":              "warp",
			"mode":              "masque",
			"unique_identifier": name,
			"mtu":               mtu,
			"masque": map[string]any{
				"enabled":     true,
				"vhttp":       vhttp,
				"server_name": sni,
				"device":      device,
			},
		}
	} else {
		obj = map[string]any{
			"type":        "masque",
			"device":      device,
			"vhttp":       vhttp,
			"server_name": sni,
			"mtu":         mtu,
			"tls":         map[string]any{"insecure": yBool(m, "skip-cert-verify")},
		}
	}
	return importedNode{Label: name, Server: server, Port: port, Obj: obj}, true
}

// clashOpenVPNEndpoint：Clash openvpn → hiddify openvpn-client 端点。
// 注意 Clash 的 auth 是 HMAC 摘要算法（SHA1 等），不是用户名；
// username/password 是独立字段。
func clashOpenVPNEndpoint(m map[string]any) (importedNode, bool) {
	name := yStr(m, "name")
	server := yStr(m, "server")
	port := yInt(m, "port")
	ca := yStr(m, "ca")
	if name == "" || server == "" || port <= 0 || ca == "" {
		return importedNode{}, false
	}
	network := "udp"
	if strings.HasPrefix(strings.ToLower(yStr(m, "proto")), "tcp") {
		network = "tcp"
	}
	tls := map[string]any{"certificate": ca}
	if cert := yStr(m, "cert"); cert != "" {
		tls["client_certificate"] = cert
	}
	if key := yStr(m, "key"); key != "" {
		tls["client_key"] = key
	}
	obj := map[string]any{
		"type":        "openvpn-client",
		"server":      server,
		"server_port": port,
		"network":     network,
		"mode":        "tls",
		"auth_retry":  "nointeract",
		"tls":         tls,
	}
	if u := yStr(m, "username"); u != "" {
		obj["username"] = u
		obj["password"] = yStr(m, "password")
	}
	if auth := yStr(m, "auth"); auth != "" {
		obj["auth"] = strings.ToUpper(auth)
	}
	var ciphers []string
	for _, c := range strings.FieldsFunc(yStr(m, "data-ciphers"), func(r rune) bool {
		return r == ':' || r == ','
	}) {
		if c = strings.ToUpper(strings.TrimSpace(c)); c != "" {
			ciphers = append(ciphers, c)
		}
	}
	if len(ciphers) == 0 && yStr(m, "cipher") != "" {
		ciphers = append(ciphers, strings.ToUpper(yStr(m, "cipher")))
	}
	if len(ciphers) > 0 {
		obj["data_ciphers"] = ciphers
		obj["data_ciphers_fallback"] = ciphers[len(ciphers)-1]
	}
	if mtu := yInt(m, "mtu"); mtu > 0 {
		obj["mtu"] = mtu
	}
	return importedNode{Label: name, Server: server, Port: port, Obj: obj}, true
}
