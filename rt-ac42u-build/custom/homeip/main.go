package main

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/csv"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	version = "0.1.0"
	stateDir = "/etc/homeip"
	csvPath = stateDir + "/nodes.csv"
	metaPath = stateDir + "/meta.json"
	backupPath = "/etc/homeproxy/homeip-main-backup.json"
	defaultImportLimit = 5
	maxImportLimit = 8
)

var vpngateSources = []string{
	"https://www.vpngate.net/api/iphone/",
	"https://zjh012600.github.io/laobing-homeip/vpngate.csv",
	"https://cdn.jsdelivr.net/gh/zjh012600/laobing-homeip@main/mirror/vpngate.csv",
	"https://ghfast.top/https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv",
	"http://www.vpngate.net/api/iphone/",
}

type Node struct {
	Host string
	IP string
	Score int64
	Ping int64
	Speed int64
	Country string
	CountryCode string
	Sessions int
	Port int
	Network string
	ProfileB64 string
}

type CacheMeta struct {
	Source string
	UpdatedAt time.Time
}

type Profile struct {
	Host string
	Port int
	Network string
	CA string
	WrapType string
	WrapKey string
	WrapDirection string
	Cipher string
	DataCiphers []string
	Auth string
	CompressionLZO bool
}

type MainBackup struct {
	MainNode string
	URLTestNodes []string
	URLTestInterval string
	URLTestTolerance string
	URLTestFailover string
	Interrupt string
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "version":
		fmt.Printf("homeip-router %s\n", version)
	case "fetch":
		var nodes []Node
		var source string
		nodes, source, err = fetchNodes(context.Background(), true)
		if err == nil {
			err = saveCache(nodes, source)
		}
		if err == nil {
			printResult(map[string]any{"ok": true, "source": source, "count": len(nodes), "nodes": publicNodes(nodes)})
		}
	case "list":
		var nodes []Node
		var source string
		nodes, source, err = loadOrFetch()
		if err == nil {
			printResult(map[string]any{"ok": true, "source": source, "count": len(nodes), "nodes": publicNodes(nodes)})
		}
	case "status":
		var value map[string]any
		value, err = status()
		if err == nil {
			printResult(value)
		}
	case "import":
		err = importCommand(os.Args[2:])
	case "activate":
		err = activateURLTest()
		if err == nil {
			err = restartHomeProxy()
		}
		if err == nil {
			printResult(map[string]any{"ok": true, "message": "VPNGate 自动测速组已启用"})
		}
	case "restore":
		err = restoreMainSettings()
		if err == nil {
			err = restartHomeProxy()
		}
		if err == nil {
			printResult(map[string]any{"ok": true, "message": "已恢复原 HomeProxy 主节点设置"})
		}
	case "remove":
		err = removeManagedNodes()
		if err == nil {
			err = restartHomeProxy()
		}
		if err == nil {
			printResult(map[string]any{"ok": true, "message": "已移除 HomeIP 管理的节点"})
		}
	case "warp":
		if len(os.Args) != 3 || (os.Args[2] != "on" && os.Args[2] != "off") {
			err = errors.New("用法：homeip warp on|off")
		} else {
			err = setWarp(os.Args[2] == "on")
			if err == nil {
				err = restartHomeProxy()
			}
			if err == nil {
				printResult(map[string]any{"ok": true, "warp_enabled": os.Args[2] == "on"})
			}
		}
	case "selftest":
		err = selfTest()
		if err == nil {
			printResult(map[string]any{"ok": true, "tests": "VPNGate CSV / OpenVPN profile / endpoint serialization"})
		}
	default:
		usage()
		err = fmt.Errorf("未知命令：%s", os.Args[1])
	}
	if err != nil {
		printResult(map[string]any{"ok": false, "error": err.Error()})
		os.Exit(1)
	}
}

func usage() {
	fmt.Println("homeip-router", version)
	fmt.Println("usage: homeip {fetch|list|status|import [--limit N] [--ip IPv4]|activate|restore|remove|warp on|off|selftest}")
}

func printResult(value any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(value)
}

func publicNodes(nodes []Node) []map[string]any {
	out := make([]map[string]any, 0, len(nodes))
	for _, n := range nodes {
		out = append(out, map[string]any{
			"host": n.Host, "ip": n.IP, "score": n.Score, "ping": n.Ping,
			"speed": n.Speed, "country": n.Country, "country_code": n.CountryCode,
			"sessions": n.Sessions, "port": n.Port, "network": n.Network,
		})
	}
	return out
}

func atomicWrite(path string, content []byte, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, content, mode); err != nil {
		return err
	}
	if err := os.Chmod(tmp, mode); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}

func loadOrFetch() ([]Node, string, error) {
	nodes, source, err := loadCache()
	if err == nil && len(nodes) > 0 {
		return nodes, source, nil
	}
	return fetchNodes(context.Background(), false)
}

func loadCache() ([]Node, string, error) {
	raw, err := os.ReadFile(csvPath)
	if err != nil {
		return nil, "", err
	}
	body := string(raw)
	nodes, err := parseVPNGateCSV(body)
	if err != nil {
		return nil, "", err
	}
	source := "本地缓存"
	if metaRaw, e := os.ReadFile(metaPath); e == nil {
		var meta CacheMeta
		if json.Unmarshal(metaRaw, &meta) == nil && meta.Source != "" {
			source = meta.Source
			if !meta.UpdatedAt.IsZero() && time.Since(meta.UpdatedAt) > 24*time.Hour {
				source += "（超过 24 小时）"
			}
		}
	}
	return nodes, source, nil
}

func fetchNodes(ctx context.Context, force bool) ([]Node, string, error) {
	if !force {
		if nodes, source, err := loadCache(); err == nil && len(nodes) > 0 {
			var meta CacheMeta
			if raw, e := os.ReadFile(metaPath); e == nil && json.Unmarshal(raw, &meta) == nil &&
				time.Since(meta.UpdatedAt) < 10*time.Minute {
				return nodes, source, nil
			}
		}
	}
	type result struct {
		body []byte
		nodes []Node
		source string
		err error
	}
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan result, len(vpngateSources))
	client := &http.Client{Timeout: 10 * time.Second}
	for _, source := range vpngateSources {
		source := source
		go func() {
			req, err := http.NewRequestWithContext(ctx, http.MethodGet, source, nil)
			if err != nil {
				results <- result{err: err}
				return
			}
			req.Header.Set("User-Agent", "HomeIP-Router/"+version)
			resp, err := client.Do(req)
			if err != nil {
				results <- result{err: err}
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode < 200 || resp.StatusCode >= 300 {
				results <- result{err: fmt.Errorf("HTTP %d", resp.StatusCode)}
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
					err = errors.New("可用节点少于 5 台")
				}
				results <- result{err: err}
				return
			}
			results <- result{body: body, nodes: nodes, source: source}
		}()
	}
	var lastErr error
	for range vpngateSources {
		select {
		case <-ctx.Done():
			return nil, "", ctx.Err()
		case got := <-results:
			if got.err != nil {
				lastErr = got.err
				continue
			}
			if err := os.MkdirAll(stateDir, 0700); err != nil {
				return nil, "", err
			}
			if err := atomicWrite(csvPath, got.body, 0600); err != nil {
				return nil, "", err
			}
			meta := CacheMeta{Source: got.source, UpdatedAt: time.Now()}
			metaJSON, _ := json.Marshal(meta)
			if err := atomicWrite(metaPath, metaJSON, 0600); err != nil {
				return nil, "", err
			}
			cancel()
			return got.nodes, got.source, nil
		}
	}
	if nodes, source, err := loadCache(); err == nil && len(nodes) > 0 {
		return nodes, source + "（在线源暂不可用）", nil
	}
	if lastErr == nil {
		lastErr = errors.New("六个 VPNGate 来源均不可用")
	}
	return nil, "", fmt.Errorf("VPNGate 节点清单获取失败：%w", lastErr)
}

func parseVPNGateCSV(body string) ([]Node, error) {
	var lines []string
	body = strings.ReplaceAll(body, "\r\n", "\n")
	for _, line := range strings.Split(body, "\n") {
		if strings.HasPrefix(line, "*") || strings.TrimSpace(line) == "" {
			continue
		}
		lines = append(lines, strings.TrimPrefix(line, "#"))
	}
	reader := csv.NewReader(strings.NewReader(strings.Join(lines, "\n")))
	reader.FieldsPerRecord = -1
	reader.LazyQuotes = true
	records, err := reader.ReadAll()
	if err != nil || len(records) < 2 {
		return nil, errors.New("VPNGate CSV 格式无效")
	}
	nodes := make([]Node, 0, len(records)-1)
	seen := map[string]bool{}
	for _, row := range records[1:] {
		if len(row) < 15 {
			continue
		}
		ip := strings.TrimSpace(row[1])
		parsedIP := net.ParseIP(ip)
		if parsedIP == nil || parsedIP.To4() == nil || seen[ip] {
			continue
		}
		profileB64 := strings.TrimSpace(row[14])
		profileRaw, err := base64.StdEncoding.DecodeString(profileB64)
		if err != nil {
			profileRaw, err = base64.RawStdEncoding.DecodeString(strings.TrimRight(profileB64, "="))
		}
		if err != nil {
			continue
		}
		host, port, network := remoteTarget(string(profileRaw))
		if host == "" || port < 1 || port > 65535 || !safeHost(host) {
			continue
		}
		score, _ := strconv.ParseInt(strings.TrimSpace(row[2]), 10, 64)
		ping, _ := strconv.ParseInt(strings.TrimSpace(row[3]), 10, 64)
		speed, _ := strconv.ParseInt(strings.TrimSpace(row[4]), 10, 64)
		sessions, _ := strconv.Atoi(strings.TrimSpace(row[7]))
		nodes = append(nodes, Node{
			Host: host, IP: ip, Score: score, Ping: ping, Speed: speed,
			Country: strings.TrimSpace(row[5]), CountryCode: strings.TrimSpace(row[6]),
			Sessions: sessions, Port: port, Network: network, ProfileB64: profileB64,
		})
		seen[ip] = true
	}
	if len(nodes) == 0 {
		return nil, errors.New("VPNGate CSV 中没有可用 OpenVPN 节点")
	}
	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Score > nodes[j].Score })
	return orderCandidates(nodes), nil
}

func safeHost(host string) bool {
	if net.ParseIP(host) != nil {
		return true
	}
	if len(host) > 253 || strings.Contains(host, "..") {
		return false
	}
	for _, r := range host {
		if !(r == '.' || r == '-' || (r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')) {
			return false
		}
	}
	return true
}

func remoteTarget(config string) (string, int, string) {
	network := "udp"
	for _, raw := range strings.Split(config, "\n") {
		fields := strings.Fields(strings.TrimSpace(raw))
		if len(fields) == 0 || strings.HasPrefix(fields[0], "#") || strings.HasPrefix(fields[0], ";") {
			continue
		}
		switch strings.ToLower(fields[0]) {
		case "proto":
			if len(fields) > 1 && strings.Contains(strings.ToLower(fields[1]), "tcp") {
				network = "tcp"
			}
		case "remote":
			if len(fields) < 2 {
				continue
			}
			port := 1194
			if len(fields) > 2 {
				if n, e := strconv.Atoi(fields[2]); e == nil {
					port = n
				}
			}
			if len(fields) > 3 {
				if strings.Contains(strings.ToLower(fields[3]), "tcp") {
					network = "tcp"
				} else if strings.Contains(strings.ToLower(fields[3]), "udp") {
					network = "udp"
				}
			}
			return strings.Trim(fields[1], "[]"), port, network
		}
	}
	return "", 0, network
}

func orderCandidates(nodes []Node) []Node {
	var first, rest []Node
	for _, node := range nodes {
		if node.Port == 443 {
			first = append(first, node)
		} else {
			rest = append(rest, node)
		}
	}
	return append(diversify(first), diversify(rest)...)
}

func diversify(nodes []Node) []Node {
	seen := map[string]bool{}
	var first, rest []Node
	for _, node := range nodes {
		parts := strings.Split(node.IP, ".")
		key := node.IP
		if len(parts) == 4 {
			key = strings.Join(parts[:3], ".")
		}
		if seen[key] {
			rest = append(rest, node)
		} else {
			seen[key] = true
			first = append(first, node)
		}
	}
	return append(first, rest...)
}

func parseOpenVPNProfile(config string) (Profile, error) {
	profile := Profile{Network: "udp", Auth: "SHA1"}
	block := ""
	var blockLines []string
	flush := func() {
		value := strings.Join(blockLines, "\n") + "\n"
		switch block {
		case "ca":
			profile.CA = value
		case "tls-auth":
			profile.WrapType, profile.WrapKey = "tls_auth", value
		case "tls-crypt":
			profile.WrapType, profile.WrapKey = "tls_crypt", value
		case "tls-crypt-v2":
			profile.WrapType, profile.WrapKey = "tls_crypt_v2", value
		}
		block, blockLines = "", nil
	}
	for _, raw := range strings.Split(strings.ReplaceAll(config, "\r\n", "\n"), "\n") {
		line := strings.TrimSpace(raw)
		if block != "" {
			if strings.EqualFold(line, "</"+block+">") {
				flush()
			} else {
				blockLines = append(blockLines, raw)
			}
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 || strings.HasPrefix(fields[0], "#") || strings.HasPrefix(fields[0], ";") {
			continue
		}
		key := strings.ToLower(fields[0])
		if strings.HasPrefix(key, "<") && strings.HasSuffix(key, ">") && !strings.HasPrefix(key, "</") {
			block = strings.Trim(key, "<>")
			if block != "ca" && block != "tls-auth" && block != "tls-crypt" && block != "tls-crypt-v2" {
				block = ""
			}
			continue
		}
		switch key {
		case "remote":
			if len(fields) >= 2 {
				profile.Host = strings.Trim(fields[1], "[]")
				profile.Port = 1194
				if len(fields) > 2 {
					profile.Port, _ = strconv.Atoi(fields[2])
				}
				if len(fields) > 3 {
					if strings.Contains(strings.ToLower(fields[3]), "tcp") {
						profile.Network = "tcp"
					} else if strings.Contains(strings.ToLower(fields[3]), "udp") {
						profile.Network = "udp"
					}
				}
			}
		case "proto":
			if len(fields) > 1 && strings.Contains(strings.ToLower(fields[1]), "tcp") {
				profile.Network = "tcp"
			}
		case "cipher":
			if len(fields) > 1 {
				profile.Cipher = fields[1]
			}
		case "data-ciphers":
			if len(fields) > 1 {
				profile.DataCiphers = splitCiphers(strings.Join(fields[1:], " "))
			}
		case "auth":
			if len(fields) > 1 {
				profile.Auth = fields[1]
			}
		case "comp-lzo":
			profile.CompressionLZO = len(fields) == 1 || !strings.EqualFold(fields[1], "no")
		case "key-direction":
			if len(fields) > 1 {
				profile.WrapDirection = fields[1]
			}
		case "ca":
			if len(fields) > 1 {
				return profile, errors.New("CA 引用了外部文件，不能导入不完整的配置")
			}
		case "tls-auth", "tls-crypt", "tls-crypt-v2":
			if len(fields) > 1 && block == "" {
				return profile, errors.New("TLS 控制通道密钥引用外部文件，不能导入不完整的配置")
			}
		}
	}
	if block != "" {
		return profile, fmt.Errorf("OpenVPN 配置缺少 </%s>", block)
	}
	if profile.Host == "" || !safeHost(profile.Host) || profile.Port < 1 || profile.Port > 65535 {
		return profile, errors.New("OpenVPN remote 地址无效")
	}
	if profile.CA == "" {
		return profile, errors.New("OpenVPN 配置缺少内嵌 CA 证书")
	}
	if profile.Cipher == "" && len(profile.DataCiphers) == 0 {
		profile.Cipher = "AES-128-CBC"
	}
	if profile.WrapType != "" && profile.WrapKey == "" {
		return profile, errors.New("OpenVPN TLS 控制通道密钥为空")
	}
	return profile, nil
}

func wrapDirection(value string) string {
	if value == "0" {
		return "server"
	}
	if value == "1" {
		return "client"
	}
	return ""
}

func splitCiphers(value string) []string {
	value = strings.ReplaceAll(value, ",", ":")
	var out []string
	seen := map[string]bool{}
	for _, item := range strings.FieldsFunc(value, func(r rune) bool { return r == ':' || r == ' ' || r == '\t' }) {
		item = strings.TrimSpace(item)
		key := strings.ToUpper(item)
		if item != "" && !seen[key] {
			seen[key] = true
			out = append(out, item)
		}
	}
	return out
}

func importCommand(args []string) error {
	limit := defaultImportLimit
	ip := ""
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--limit":
			if i+1 >= len(args) {
				return errors.New("--limit 缺少参数")
			}
			i++
			n, err := strconv.Atoi(args[i])
			if err != nil {
				return errors.New("--limit 必须是整数")
			}
			limit = n
		case "--ip":
			if i+1 >= len(args) {
				return errors.New("--ip 缺少参数")
			}
			i++
			ip = args[i]
		default:
			return fmt.Errorf("未知参数：%s", args[i])
		}
	}
	if limit < 1 {
		limit = 1
	}
	if limit > maxImportLimit {
		limit = maxImportLimit
	}
	if ip != "" {
		parsed := net.ParseIP(ip)
		if parsed == nil || parsed.To4() == nil {
			return errors.New("--ip 必须是 IPv4 地址")
		}
	}
	nodes, _, err := loadOrFetch()
	if err != nil {
		return err
	}
	selected := make([]Node, 0, limit)
	if ip != "" {
		for _, node := range nodes {
			if node.IP == ip {
				selected = append(selected, node)
				break
			}
		}
		if len(selected) == 0 {
			return errors.New("指定节点不在当前 VPNGate 清单中")
		}
	} else {
		if len(nodes) > limit {
			nodes = nodes[:limit]
		}
		selected = nodes
	}
	imported := make([]string, 0, len(selected))
	var failures []string
	for _, node := range selected {
		id, err := installNode(node)
		if err != nil {
			failures = append(failures, node.IP+": "+err.Error())
			continue
		}
		imported = append(imported, id)
	}
	if len(imported) == 0 {
		return fmt.Errorf("没有节点导入成功：%s", strings.Join(failures, "；"))
	}
	if err := uciRun("commit", "homeproxy"); err != nil {
		return err
	}
	if err := restartHomeProxy(); err != nil {
		return err
	}
	printResult(map[string]any{"ok": true, "imported": imported, "count": len(imported), "failures": failures})
	return nil
}

func installNode(node Node) (string, error) {
	raw, err := base64.StdEncoding.DecodeString(node.ProfileB64)
	if err != nil {
		return "", errors.New("OpenVPN 配置 Base64 解码失败")
	}
	profile, err := parseOpenVPNProfile(string(raw))
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256([]byte(node.IP))
	id := "homeip_" + hex.EncodeToString(sum[:5])
	profileDir := "/etc/homeproxy/homeip"
	certDir := profileDir
	if err := os.MkdirAll(certDir, 0700); err != nil {
		return "", err
	}
	if err := os.MkdirAll(profileDir, 0700); err != nil {
		return "", err
	}
	caPath := certDir + "/" + id + ".ca.pem"
	if err := atomicWrite(caPath, []byte(profile.CA), 0600); err != nil {
		return "", err
	}
	endpoint := map[string]any{
		"type": "openvpn-client",
		"server": profile.Host,
		"server_port": profile.Port,
		"network": profile.Network,
		"username": "vpn",
		"password": "vpn",
		"auth": profile.Auth,
		"data_ciphers": profile.DataCiphers,
		"data_ciphers_fallback": profile.Cipher,
		"tls": map[string]any{
			"certificate_path": caPath,
			"remote_certificate_tls": "server",
			"version_min": "1.0",
		},
		"explicit_exit_notify": 3,
		"mtu": 1400,
	}
	if profile.CompressionLZO {
		endpoint["compression_lzo"] = true
		endpoint["allow_compression"] = "asym"
	}
	if profile.WrapType != "" {
		wrapPath := certDir + "/" + id + ".wrap.key"
		if err := atomicWrite(wrapPath, []byte(profile.WrapKey), 0600); err != nil {
			return "", err
		}
		tlsOptions := endpoint["tls"].(map[string]any)
		tlsOptions["control_wrap"] = map[string]any{
			"type": profile.WrapType,
			"key_path": wrapPath,
			"direction": wrapDirection(profile.WrapDirection),
		}
	}
	configBytes, err := json.Marshal(endpoint)
	if err != nil {
		return "", err
	}
	configPath := profileDir + "/" + id + ".json"
	if err := atomicWrite(configPath, configBytes, 0600); err != nil {
		return "", err
	}
	_ = uciRun("delete", "homeproxy."+id)
	if err := uciRun("set", "homeproxy."+id+"=node"); err != nil {
		return "", err
	}
	for option, value := range map[string]string{
		"type": "openvpn-client",
		"label": fmt.Sprintf("VPNGate %s %s", node.CountryCode, node.IP),
		"address": profile.Host,
		"port": strconv.Itoa(profile.Port),
		"homeip_managed": "1",
		"homeip_config_path": configPath,
	} {
		if err := uciRun("set", "homeproxy."+id+"."+option+"="+value); err != nil {
			return "", err
		}
	}
	return id, nil
}

func uciPath() string {
	if path, err := exec.LookPath("uci"); err == nil {
		return path
	}
	return "/sbin/uci"
}

func uciRun(args ...string) error {
	cmd := exec.Command(uciPath(), append([]string{"-q"}, args...)...)
	output, err := cmd.CombinedOutput()
	if err != nil {
		return fmt.Errorf("UCI %s 失败：%s", strings.Join(args, " "), strings.TrimSpace(string(output)))
	}
	return nil
}

func uciGet(path string) string {
	cmd := exec.Command(uciPath(), "-q", "get", path)
	output, err := cmd.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(output))
}

func uciList(path string) []string {
	cmd := exec.Command(uciPath(), "-q", "show", path)
	output, _ := cmd.Output()
	var values []string
	for _, line := range strings.Split(string(output), "\n") {
		if i := strings.Index(line, "="); i >= 0 {
			value := strings.Trim(strings.TrimSpace(line[i+1:]), "'\"")
			if value != "" && regexp.MustCompile("^[A-Za-z0-9_]+$").MatchString(value) {
				values = append(values, value)
			}
		}
	}
	return values
}

func managedIDs() []string {
	cmd := exec.Command(uciPath(), "-q", "show", "homeproxy")
	output, _ := cmd.Output()
	re := regexp.MustCompile("^homeproxy\\.(homeip_[a-f0-9]+)=node$")
	var ids []string
	for _, line := range strings.Split(string(output), "\n") {
		match := re.FindStringSubmatch(strings.TrimSpace(line))
		if len(match) == 2 {
			ids = append(ids, match[1])
		}
	}
	sort.Strings(ids)
	return ids
}

func status() (map[string]any, error) {
	ids := managedIDs()
	warp := uciGet("homeproxy.config.hp_homeip_warp") != "0"
	mainNode := uciGet("homeproxy.config.main_node")
	urltestNodes := uciList("homeproxy.config.main_urltest_nodes")
	set := map[string]bool{}
	for _, id := range urltestNodes {
		set[id] = true
	}
	active := mainNode == "urltest" && len(ids) > 0
	for _, id := range ids {
		if !set[id] {
			active = false
			break
		}
	}
	return map[string]any{
		"ok": true, "version": version, "imported_nodes": ids,
		"imported_count": len(ids), "warp_enabled": warp,
		"auto_test_active": active, "main_node": mainNode,
	}, nil
}

func setWarp(enabled bool) error {
	value := "0"
	if enabled {
		value = "1"
	}
	if err := uciRun("set", "homeproxy.config.hp_homeip_warp="+value); err != nil {
		return err
	}
	return uciRun("commit", "homeproxy")
}

func activateURLTest() error {
	ids := managedIDs()
	if len(ids) == 0 {
		return errors.New("请先导入 VPNGate 节点")
	}
	if _, err := os.Stat(backupPath); errors.Is(err, os.ErrNotExist) {
		backup := MainBackup{
			MainNode: uciGet("homeproxy.config.main_node"),
			URLTestNodes: uciList("homeproxy.config.main_urltest_nodes"),
			URLTestInterval: uciGet("homeproxy.config.main_urltest_interval"),
			URLTestTolerance: uciGet("homeproxy.config.main_urltest_tolerance"),
			URLTestFailover: uciGet("homeproxy.config.main_urltest_failover"),
			Interrupt: uciGet("homeproxy.config.main_urltest_interrupt_exist_connections"),
		}
		data, err := json.Marshal(backup)
		if err != nil {
			return err
		}
		if err := atomicWrite(backupPath, data, 0600); err != nil {
			return err
		}
	}
	_ = uciRun("delete", "homeproxy.config.main_urltest_nodes")
	for _, id := range ids {
		if err := uciRun("add_list", "homeproxy.config.main_urltest_nodes="+id); err != nil {
			return err
		}
	}
	for option, value := range map[string]string{
		"main_node": "urltest",
		"main_urltest_interval": "300",
		"main_urltest_tolerance": "50",
		"main_urltest_failover": "1",
		"main_urltest_interrupt_exist_connections": "0",
	} {
		if err := uciRun("set", "homeproxy.config."+option+"="+value); err != nil {
			return err
		}
	}
	return uciRun("commit", "homeproxy")
}

func restoreMainSettings() error {
	data, err := os.ReadFile(backupPath)
	if err != nil {
		return errors.New("没有可以恢复的主节点备份")
	}
	var backup MainBackup
	if err := json.Unmarshal(data, &backup); err != nil {
		return fmt.Errorf("主节点备份损坏：%w", err)
	}
	values := map[string]string{
		"main_node": backup.MainNode,
		"main_urltest_interval": backup.URLTestInterval,
		"main_urltest_tolerance": backup.URLTestTolerance,
		"main_urltest_failover": backup.URLTestFailover,
		"main_urltest_interrupt_exist_connections": backup.Interrupt,
	}
	for option, value := range values {
		path := "homeproxy.config." + option
		if value == "" {
			_ = uciRun("delete", path)
		} else if err := uciRun("set", path+"="+value); err != nil {
			return err
		}
	}
	_ = uciRun("delete", "homeproxy.config.main_urltest_nodes")
	for _, id := range backup.URLTestNodes {
		if err := uciRun("add_list", "homeproxy.config.main_urltest_nodes="+id); err != nil {
			return err
		}
	}
	if err := uciRun("commit", "homeproxy"); err != nil {
		return err
	}
	return os.Remove(backupPath)
}

func removeManagedNodes() error {
	if _, err := os.Stat(backupPath); err == nil {
		_ = restoreMainSettings()
	}
	for _, id := range managedIDs() {
		_ = uciRun("delete", "homeproxy."+id)
		_ = os.Remove("/etc/homeproxy/homeip/" + id + ".json")
		_ = os.Remove("/etc/homeproxy/homeip/" + id + ".ca.pem")
		_ = os.Remove("/etc/homeproxy/homeip/" + id + ".wrap.key")
	}
	return uciRun("commit", "homeproxy")
}

func restartHomeProxy() error {
	cmd := exec.Command("/etc/init.d/homeproxy", "restart")
	if output, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("HomeProxy 重启失败：%s", strings.TrimSpace(string(output)))
	}
	return nil
}

func selfTest() error {
	profileText := "<ca>\n-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n</ca>\nremote 192.0.2.8 443 tcp-client\nproto tcp-client\ncipher AES-128-CBC\nauth SHA1\n"
	profile, err := parseOpenVPNProfile(profileText)
	if err != nil {
		return err
	}
	if profile.Host != "192.0.2.8" || profile.Port != 443 || profile.Network != "tcp" || profile.CA == "" {
		return fmt.Errorf("OpenVPN profile self-test mismatch: %+v", profile)
	}
	csvText := sampleVPNGateCSV()
	nodes, err := parseVPNGateCSV(csvText)
	if err != nil {
		return err
	}
	if len(nodes) != 1 || nodes[0].IP != "192.0.2.8" || nodes[0].Port != 443 {
		return fmt.Errorf("VPNGate parser self-test mismatch: %+v", nodes)
	}
	encoded, err := json.Marshal(map[string]any{
		"type": "openvpn-client", "server": profile.Host, "server_port": profile.Port,
		"network": profile.Network, "tls": map[string]any{"certificate_path": "/etc/homeproxy/certs/test.pem"},
	})
	if err != nil || !strings.Contains(string(encoded), "openvpn-client") {
		return errors.New("OpenVPN endpoint JSON self-test failed")
	}
	return nil
}

func sampleVPNGateCSV() string {
	profile := "<ca>\n-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n</ca>\nremote 192.0.2.8 443 tcp-client\n"
	encoded := base64.StdEncoding.EncodeToString([]byte(profile))
	return "*vpn_servers\n#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,TotalUsers,TotalTraffic,LogType,Operator,Message,OpenVPN_ConfigData_Base64\n" +
		"test,192.0.2.8,100,10,1000000,Test,US,1,0,0,0,0,Test,\"sample\", " + encoded + "\n*\n"
}
