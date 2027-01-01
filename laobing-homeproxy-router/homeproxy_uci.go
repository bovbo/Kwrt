package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"sort"
	"strconv"
	"strings"
	"time"
)

// HomeProxy 节点管理：homeipd 把片段里的每个 homeip 节点写成
// /etc/config/homeproxy 里的 `config node 'homeip_xxx'` 段（type=homeip、
// homeip_tag=<片段 tag>）。generate_client.uc 看到 homeip_tag 就把该节点映射到
// 片段里的真实 outbound / endpoint，因此 HomeProxy 的节点列表、主节点下拉框、
// URLTest / 故障转移列表都能直接选到 homeip 节点，不改 HomeProxy 主界面。
//
// 这里只通过 `uci` 命令批量写入，并且只增删改自己写的前缀段。

const (
	homeipSectionPrefix = "homeip_"
	homeipManagedType   = "homeip"
)

// NodeSection 返回节点在 /etc/config/homeproxy 中的段名（稳定、只含 [A-Za-z0-9_]）。
func NodeSection(tag string) string {
	t := strings.TrimPrefix(tag, "homeip-")
	var b strings.Builder
	b.WriteString(homeipSectionPrefix)
	for _, r := range t {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9':
			b.WriteRune(r)
		default:
			b.WriteByte('_')
		}
	}
	s := b.String()
	if len(s) > 60 {
		s = strings.TrimRight(s[:60], "_")
	}
	if s == homeipSectionPrefix {
		s += "node"
	}
	return s
}

func uciQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// uciSection 是 `uci show homeproxy` 解析出来的一个段。
type uciSection struct {
	Type string
	Opts map[string]string
}

// parseUCIShow 解析 `uci show homeproxy` 的输出：
//
//	homeproxy.config=homeproxy
//	homeproxy.config.main_node='urltest'
//	homeproxy.homeip_free_jp_1=node
//	homeproxy.homeip_free_jp_1.label='免费家宽 JP 1.2.3.4'
func parseUCIShow(out string) map[string]*uciSection {
	res := map[string]*uciSection{}
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || !strings.HasPrefix(line, "homeproxy.") {
			continue
		}
		eq := strings.Index(line, "=")
		if eq < 0 {
			continue
		}
		lhs, val := line[:eq], unquoteUCI(line[eq+1:])
		parts := strings.Split(lhs, ".")
		sec := parts[1]
		s := res[sec]
		if len(parts) == 2 {
			if s == nil {
				s = &uciSection{Opts: map[string]string{}}
				res[sec] = s
			}
			s.Type = val
			continue
		}
		if len(parts) == 3 {
			if s == nil {
				s = &uciSection{Opts: map[string]string{}}
				res[sec] = s
			}
			// 列表项在 uci show 里一行一项，用空格拼起来
			if old, ok := s.Opts[parts[2]]; ok && old != "" {
				s.Opts[parts[2]] = old + " " + val
			} else {
				s.Opts[parts[2]] = val
			}
		}
	}
	return res
}

// homeipDesiredSections 把片段节点转成期望写入 UCI 的段与字段。
func homeipDesiredSections(frag *Fragment) map[string]map[string]string {
	out := map[string]map[string]string{}
	used := map[string]bool{}
	for _, n := range frag.Nodes {
		// CN WARP 只作前置：不写主节点段，不能被选成主节点/进出口组冒充家宽
		if n.Role == warpRoleFront {
			continue
		}
		base := NodeSection(n.Tag)
		sec := base
		for i := 2; used[sec]; i++ {
			suffix := "_" + strconv.Itoa(i)
			b := base
			if len(b)+len(suffix) > 60 {
				b = b[:60-len(suffix)]
			}
			sec = b + suffix
		}
		used[sec] = true
		opts := map[string]string{
			"type":        homeipManagedType,
			"label":       n.Label,
			"homeip_tag":  n.Tag,
			"homeip_kind": n.Kind,
		}
		if n.Country != "" {
			opts["country"] = n.Country
		}
		if n.Role != "" {
			opts["homeip_role"] = n.Role
		}
		if n.Server != "" {
			opts["address"] = n.Server
		}
		if n.Port > 0 {
			opts["port"] = strconv.Itoa(n.Port)
		}
		out[sec] = opts
	}
	return out
}

// buildHomeproxyUCIScript 生成幂等的 uci batch 脚本；没有变化时返回空串。
// 只处理 homeip_ 前缀的段，其他 HomeProxy 节点与配置一律不碰。
func buildHomeproxyUCIScript(cur map[string]*uciSection, frag *Fragment) string {
	desired := homeipDesiredSections(frag)
	var lines []string

	var existing []string
	for sec, s := range cur {
		if strings.HasPrefix(sec, homeipSectionPrefix) && (s.Type == "node" || s.Opts["homeip_tag"] != "") {
			existing = append(existing, sec)
		}
	}
	sort.Strings(existing)

	cfg := cur["config"]
	mainNode := ""
	if cfg != nil {
		mainNode = cfg.Opts["main_node"]
	}

	for _, sec := range existing {
		if _, ok := desired[sec]; ok {
			continue
		}
		lines = append(lines, "delete homeproxy."+sec)
		// 清掉对已删除节点的引用，避免 HomeProxy 生成坏配置
		for _, list := range []string{"main_urltest_nodes", "main_fallback_nodes", "main_balancer_nodes"} {
			if hasListValue(cur, "config", list, sec) {
				lines = append(lines, fmt.Sprintf("del_list homeproxy.config.%s=%s", list, uciQuote(sec)))
			}
		}
		if mainNode == sec {
			// 主节点被轮换删掉时改指 urltest 自动组，绝不留 nil 静默无出口
			lines = append(lines, "set homeproxy.config.main_node="+uciQuote("urltest"))
			mainNode = "urltest"
		}
	}

	managed := []string{"type", "label", "homeip_tag", "homeip_kind", "homeip_role", "country", "address", "port"}
	secs := make([]string, 0, len(desired))
	for sec := range desired {
		secs = append(secs, sec)
	}
	sort.Strings(secs)
	for _, sec := range secs {
		opts := desired[sec]
		curSec := cur[sec]
		if curSec == nil || curSec.Type != "node" {
			lines = append(lines, fmt.Sprintf("set homeproxy.%s=node", sec))
			curSec = &uciSection{Type: "node", Opts: map[string]string{}}
		}
		var keys []string
		for k := range opts {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			if curSec.Opts[k] != opts[k] {
				lines = append(lines, fmt.Sprintf("set homeproxy.%s.%s=%s", sec, k, uciQuote(opts[k])))
			}
		}
		for _, k := range managed {
			if _, want := opts[k]; want {
				continue
			}
			if _, has := curSec.Opts[k]; has {
				lines = append(lines, fmt.Sprintf("delete homeproxy.%s.%s", sec, k))
			}
		}
	}

	if len(lines) == 0 {
		return ""
	}
	lines = append(lines, "commit homeproxy")
	return strings.Join(lines, "\n") + "\n"
}

func hasListValue(cur map[string]*uciSection, sec, key, val string) bool {
	s := cur[sec]
	if s == nil {
		return false
	}
	for _, part := range strings.Fields(s.Opts[key]) {
		if unquoteUCI(part) == val {
			return true
		}
	}
	return false
}

// homeproxyScriptPath 是 HomeProxy 生成 hiddify-core 配置的脚本。
// 测试里可以替换成临时文件。
var homeproxyScriptPath = "/etc/homeproxy/scripts/generate_client.uc"

// homeproxyPatchInstalled 确认正在用的 generate_client.uc 带 homeip 补丁。
// HomeProxy 包升级会覆盖这个脚本；这时若还往 /etc/config/homeproxy 写
// type=homeip 的节点，上游脚本会把它当成未知节点生成坏配置，所以必须先拦住。
func homeproxyPatchInstalled() error {
	b, err := os.ReadFile(homeproxyScriptPath)
	if err != nil {
		return fmt.Errorf("读取 %s 失败：%s", homeproxyScriptPath, shortErrCN(err))
	}
	if !bytes.Contains(b, []byte("homeip_merge")) {
		return fmt.Errorf("HomeProxy generate_client.uc 没有 homeip 补丁（HomeProxy 升级覆盖了？请重新运行 install.sh），已跳过写入 HomeProxy 节点")
	}
	return nil
}

func uciShowHomeproxy() (string, error) {
	out, err := exec.Command("uci", "-q", "show", "homeproxy").Output()
	if err != nil {
		return "", fmt.Errorf("读取 uci show homeproxy 失败：%s", shortErrCN(err))
	}
	return string(out), nil
}

func uciRunBatch(script string) error {
	if strings.TrimSpace(script) == "" {
		return nil
	}
	cmd := exec.Command("uci", "batch")
	cmd.Stdin = strings.NewReader(script)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("应用 HomeProxy 配置失败：%s", shortErrCN(err))
	}
	return nil
}

// syncHomeproxyNodes 把片段节点写入 /etc/config/homeproxy，返回是否有变化。
func syncHomeproxyNodes(frag *Fragment, cfg Config) (bool, error) {
	out, err := uciShowHomeproxy()
	if err != nil {
		return false, err
	}
	script := buildHomeproxyUCIScript(parseUCIShow(out), frag)
	if script == "" {
		return false, nil
	}
	if err := uciRunBatch(script); err != nil {
		return false, err
	}
	return true, nil
}

// ---- HomeProxy 读取与 Clash API（真实延迟 / 出口校验 / 节点切换都走它） ----

type homeproxyInfo struct {
	MainNode      string
	URLTestNodes  []string
	DashboardPort int
	Secret        string
	MixedPort     int
	TunName       string
}

func (h homeproxyInfo) clashPort() int {
	if h.DashboardPort > 0 {
		return h.DashboardPort + 1
	}
	return 9097
}

func (h homeproxyInfo) checkPort() int {
	if h.MixedPort > 0 {
		return h.MixedPort + 9
	}
	return 5339
}

// parseHomeproxyInfo 从 `uci show homeproxy` 输出里读 Clash API 与运行参数。
func parseHomeproxyInfo(out string) homeproxyInfo {
	secs := parseUCIShow(out)
	info := homeproxyInfo{DashboardPort: 9096, MixedPort: 5330, TunName: "singtun0"}
	if c := secs["config"]; c != nil {
		info.MainNode = c.Opts["main_node"]
		info.URLTestNodes = strings.Fields(c.Opts["main_urltest_nodes"])
		if p, err := strconv.Atoi(c.Opts["dashboard_port"]); err == nil && p > 0 {
			info.DashboardPort = p
		}
		info.Secret = c.Opts["dashboard_secret"]
	}
	if infra := secs["infra"]; infra != nil {
		if p, err := strconv.Atoi(infra.Opts["mixed_port"]); err == nil && p > 0 {
			info.MixedPort = p
		}
		if t := infra.Opts["tun_name"]; t != "" {
			info.TunName = t
		}
	}
	return info
}

func loadHomeproxyInfo() (homeproxyInfo, error) {
	out, err := uciShowHomeproxy()
	if err != nil {
		return homeproxyInfo{DashboardPort: 9096, MixedPort: 5330, TunName: "singtun0"}, err
	}
	return parseHomeproxyInfo(out), nil
}

// clashRequest 访问 hiddify-core 的 Clash API（监听 127.0.0.1:<dashboard_port+1>）。
func clashRequest(info homeproxyInfo, method, path string, body any) (int, []byte, error) {
	var rd io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return 0, nil, err
		}
		rd = bytes.NewReader(b)
	}
	u := fmt.Sprintf("http://127.0.0.1:%d%s", info.clashPort(), path)
	req, err := http.NewRequest(method, u, rd)
	if err != nil {
		return 0, nil, err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if info.Secret != "" {
		req.Header.Set("Authorization", "Bearer "+info.Secret)
	}
	client := &http.Client{Timeout: 20 * time.Second, Transport: &http.Transport{Proxy: nil}}
	resp, err := client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	return resp.StatusCode, b, nil
}

// clashSelect 把 select 组（homeip-out）切到指定节点，之后经 homeip-check-in 的
// 校验流量就会走这台真实节点。
func clashSelect(info homeproxyInfo, group, tag string) error {
	code, b, err := clashRequest(info, http.MethodPut, "/proxies/"+url.PathEscape(group), map[string]string{"name": tag})
	if err != nil {
		return err
	}
	if code >= 400 {
		_ = b
		return fmt.Errorf("Clash API 切换节点失败（HTTP %d）", code)
	}
	return nil
}

// clashDelay 用 Clash API 测单节点延迟（hiddify-core 内部测速，结果单位 ms）。
// 注意：homeip 的免费节点是 openvpn-client 端点，部分版本不会出现在 /proxies
// 列表里，所以主测速路径是经 homeip-check-in 的真实 HTTP 请求；本函数只作补充。
func clashDelay(info homeproxyInfo, tag, testURL string, timeoutMs int) (int, error) {
	q := url.Values{}
	q.Set("timeout", strconv.Itoa(timeoutMs))
	q.Set("url", testURL)
	code, b, err := clashRequest(info, http.MethodGet,
		"/proxies/"+url.PathEscape(tag)+"/delay?"+q.Encode(), nil)
	if err != nil {
		return 0, err
	}
	if code == 404 {
		return 0, fmt.Errorf("接口不认识该节点（HTTP 404）")
	}
	if code == 503 {
		return 0, fmt.Errorf("节点未就绪（HTTP 503）")
	}
	if code >= 400 {
		return 0, fmt.Errorf("测速失败（HTTP %d）", code)
	}
	var d struct {
		Delay int `json:"delay"`
	}
	if json.Unmarshal(b, &d) != nil || d.Delay <= 0 {
		return 0, fmt.Errorf("无法解析节点延迟")
	}
	return d.Delay, nil
}

// switchMainNode 把 HomeProxy 主节点切到指定 homeip 节点段（并重载 HomeProxy）。
// 传空字符串或 "nil" 则关闭主节点。
func switchMainNode(sec string, cfg Config) error {
	if sec == "" {
		sec = "nil"
	}
	script := fmt.Sprintf("set homeproxy.config.main_node=%s\ncommit homeproxy\n", uciQuote(sec))
	if err := uciRunBatch(script); err != nil {
		return err
	}
	if cfg.HomeproxyReload {
		reloadHomeproxy()
	}
	return nil
}
