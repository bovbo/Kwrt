package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"time"
)

// Check 是一项子校验结果。整体 OK 要求所有未跳过的子项都通过。
type Check struct {
	Name    string `json:"name"`
	OK      bool   `json:"ok"`
	Skipped bool   `json:"skipped,omitempty"`
	Warn    bool   `json:"warn,omitempty"`
	Detail  string `json:"detail"`
}

// VerifyStatus 是端到端出口校验结果：不看进程是否启动，只看经 homeip 真实节点
// （WARP + OpenVPN/订阅节点）拿到的真实出口，并检查 TCP/UDP/IPv6 与大陆直连路径。
type VerifyStatus struct {
	CheckedAt string  `json:"checked_at"`
	OK        bool    `json:"ok"`
	Node      string  `json:"node,omitempty"`
	Via       string  `json:"via"`
	LocalIP   string  `json:"local_ip,omitempty"`
	ExitIP    string  `json:"exit_ip,omitempty"`
	ExitLoc   string  `json:"exit_loc,omitempty"`
	Warp      string  `json:"warp,omitempty"`
	Colo      string  `json:"colo,omitempty"`
	LatencyMs int     `json:"latency_ms,omitempty"`
	Checks    []Check `json:"checks,omitempty"`
	Error     string  `json:"error,omitempty"`
}

var traceURLs = []string{
	"https://1.1.1.1/cdn-cgi/trace",
	"https://www.cloudflare.com/cdn-cgi/trace",
}

const traceURLv6 = "https://[2606:4700:4700::1111]/cdn-cgi/trace"

const maxVerifyNodeAttempts = 3

func verifyAttemptLimit(candidateCount int) int {
	if candidateCount < maxVerifyNodeAttempts {
		return candidateCount
	}
	return maxVerifyNodeAttempts
}

// checkLabel 把校验项标识名转成页面显示的中文名，标识本身（Name）不变。
func checkLabel(name string) string {
	switch name {
	case "node_select":
		return "选节点"
	case "tcp_exit":
		return "TCP 出口"
	case "udp_exit":
		return "UDP 出口"
	case "ipv6_exit":
		return "IPv6 出口"
	case "cn_direct_route":
		return "大陆直连路由"
	case "firewall_homeproxy":
		return "HomeProxy 防火墙"
	}
	return name
}

func fetchTraceURL(client *http.Client, u string) (map[string]string, error) {
	resp, err := client.Get(u)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 16<<10))
	if resp.StatusCode >= 400 {
		return nil, fmt.Errorf("trace 返回 HTTP %d", resp.StatusCode)
	}
	out := map[string]string{}
	sc := bufio.NewScanner(strings.NewReader(string(body)))
	for sc.Scan() {
		line := sc.Text()
		if i := strings.Index(line, "="); i > 0 {
			out[line[:i]] = line[i+1:]
		}
	}
	if out["ip"] == "" {
		return nil, fmt.Errorf("trace 没有 ip 字段")
	}
	return out, nil
}

func fetchTrace(client *http.Client) (map[string]string, error) {
	var lastErr error
	for _, u := range traceURLs {
		tr, err := fetchTraceURL(client, u)
		if err == nil {
			return tr, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = fmt.Errorf("trace 失败")
	}
	return nil, lastErr
}

func directClient(timeout time.Duration) *http.Client {
	return &http.Client{Timeout: timeout, Transport: &http.Transport{Proxy: nil}}
}

// globalIPv6 返回本机第一个全局 IPv6 地址（用于源地址路由选择）。
func globalIPv6() string {
	out, err := exec.Command("ip", "-6", "addr", "show", "scope", "global").CombinedOutput()
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(out), string(rune(10))) {
		f := strings.Fields(line)
		if len(f) >= 2 && f[0] == "inet6" {
			ip := strings.Split(f[1], "/")[0]
			if net.ParseIP(ip) != nil {
				return ip
			}
		}
	}
	return ""
}

// directClientV6 绑定本机全局 IPv6 源地址直连，适配源地址默认路由。
func directClientV6(timeout time.Duration) *http.Client {
	addr := globalIPv6()
	if addr == "" {
		return directClient(timeout)
	}
	d := &net.Dialer{Timeout: timeout, LocalAddr: &net.TCPAddr{IP: net.ParseIP(addr)}}
	return &http.Client{Timeout: timeout, Transport: &http.Transport{Proxy: nil, DialContext: d.DialContext}}
}

func proxyClient(port int, timeout time.Duration) *http.Client {
	pu := &url.URL{Scheme: "http", Host: fmt.Sprintf("127.0.0.1:%d", port)}
	return &http.Client{Timeout: timeout, Transport: &http.Transport{Proxy: http.ProxyURL(pu)}}
}

// pickVerifyNode 选择校验节点：verify_node 配置 > 最近测速最快 > 片段第一个节点。
// CN WARP 前置与国家未知 WARP 不在出口组里，永不作校验出口（配置指定也不行）。
func pickVerifyNode(cfg Config, frag *Fragment) (NodeMeta, bool) {
	var cands []NodeMeta
	for _, n := range frag.Nodes {
		if isExitCandidate(n) {
			cands = append(cands, n)
		}
	}
	if len(cands) == 0 {
		return NodeMeta{}, false
	}
	if cfg.VerifyNode != "" {
		for _, n := range cands {
			if n.Tag == cfg.VerifyNode || NodeSection(n.Tag) == cfg.VerifyNode {
				return n, true
			}
		}
	}
	if b, err := os.ReadFile(cfg.SpeedPath()); err == nil {
		var sp SpeedStatus
		if json.Unmarshal(b, &sp) == nil && sp.Best != "" {
			for _, n := range cands {
				if n.Tag == sp.Best {
					return n, true
				}
			}
		}
	}
	// 没有指定节点时：按纯净度档位 + 健康画像选择，避免只看第一台
	best := cands[0]
	bestScore := float64(nodePurityTier(best))*10000 + healthDecayScore(loadHealthProfile(cfg).Nodes[best.Tag])*10
	for _, n := range cands[1:] {
		if authBlacklisted(cfg, n.Tag) {
			continue
		}
		score := float64(nodePurityTier(n))*10000 + healthDecayScore(loadHealthProfile(cfg).Nodes[n.Tag])*10
		if score > bestScore {
			bestScore = score
			best = n
		}
	}
	return best, true
}

// verifyExit 经 homeip 真实节点做端到端出口校验：
//  1. 用 Clash API 把 homeip-out 选到指定 homeip 节点；
//  2. 经 homeip-check-in（127.0.0.1:mixed_port+9，规则固定路由到 homeip-out）:
//     TCP HTTPS trace 出口必须与直连不同；SOCKS5 UDP DNS 必须可用；IPv6 可用时
//     必须走 IPv6 出口且与直连 IPv6 不同；
//  3. 大陆直连不泄漏：CN IPv4/IPv6 路由不得进 HomeProxy tun；规则里存在 HomeProxy
//     防火墙表（真实 LAN 侧直连需在客户端实测，见 README）。
func verifyExit(cfg Config) VerifyStatus {
	info, _ := loadHomeproxyInfo() // uci 不可用时仍用默认端口
	_ = ensureHomeproxyRunning(10 * time.Second)
	_ = waitForClashAPI(info, 15*time.Second)
	checkPort := info.checkPort()
	if cfg.VerifyPort > 0 {
		checkPort = cfg.VerifyPort
	}
	via := fmt.Sprintf("127.0.0.1:%d", checkPort)
	st := VerifyStatus{CheckedAt: time.Now().Format(time.RFC3339), Via: via}

	frag := &Fragment{}
	if b, err := os.ReadFile(cfg.FragmentPath()); err == nil {
		_ = json.Unmarshal(b, frag)
	}
	node, ok := pickVerifyNode(cfg, frag)
	fail := func(err string) VerifyStatus {
		st.OK = false
		st.Error = err
		return st
	}
	if !ok {
		return fail("没有可用的 homeip 出口节点（片段为空，或只有 CN WARP 前置/国家未知 WARP，先刷新节点）")
	}
	st.Node = node.Tag

	// 1. 按顺序选节点（verify_node/最快/第一台，失败再换下一台，最多 3 台）。
	// VPNGate 免费节点经常未就绪（认证超时/连接重置），换一台再判，
	// 避免把“节点没连上”误判成 UDP 转发或出口问题。
	pc := proxyClient(checkPort, 8*time.Second)
	// 并行预筛全部候选并写入健康画像；真实流量校验只跑预筛可用（通过或 API 不认识）的节点。
	ordered := []NodeMeta{node}
	for _, n := range orderHomeipNodes(cfg, frag.Nodes) {
		if n.Tag != node.Tag {
			ordered = append(ordered, n)
		}
	}
	// 只预筛前 6 台候选（实际最多试 3 台），不为用不上的台白等
	screen := ordered
	if len(screen) > 6 {
		screen = screen[:6]
	}
	_, preErrs := preScreenHomeipNodes(cfg, info, screen, traceURLs[0], 7000)
	usable := 0
	nonAuth := 0
	for _, n := range screen {
		if authBlacklisted(cfg, n.Tag) {
			continue
		}
		nonAuth++
		if perr, ok := preErrs[n.Tag]; !ok || preScreenUsable(perr) {
			usable++
		}
	}
	prescreenAllDead := nonAuth > 0 && usable == 0
	var picked NodeMeta
	var tcpErr error
	selected := false
	triedCandidates := 0
	for _, cand := range ordered {
		if triedCandidates >= verifyAttemptLimit(len(ordered)) {
			break
		}
		// 认证黑名单不跳过 TCP 复核，给误判节点重新验证的机会。
		if perr, ok := preErrs[cand.Tag]; ok && !preScreenUsable(perr) && !prescreenAllDead {
			tcpErr = fmt.Errorf("节点 %s 并行预筛失败：%s", cand.Tag, shortErrCN(perr))
			continue
		}
		triedCandidates++
		if err := clashSelect(info, "homeip-out", cand.Tag); err != nil {
			tcpErr = fmt.Errorf("无法经 Clash API 选中节点：%s", shortErrCN(err))
			continue
		}
		selected = true
		start := time.Now()
		tr, err := fetchTrace(pc)
		if err != nil {
			tcpErr = err
			recordNodeHealth(cfg, cand.Tag, 0, err)
			if isAuthErrorForNode(err, cand.Tag) {
				recordAuthFailure(cfg, cand.Tag)
			}
			continue
		}
		recordNodeHealth(cfg, cand.Tag, int(time.Since(start).Milliseconds()), nil)
		picked = cand
		st.Node = cand.Tag
		st.LatencyMs = int(time.Since(start).Milliseconds())
		st.ExitIP, st.ExitLoc, st.Warp, st.Colo = tr["ip"], tr["loc"], tr["warp"], tr["colo"]
		break
	}
	if !selected {
		if tcpErr == nil {
			tcpErr = fmt.Errorf("没有通过并行预筛的候选节点")
		}
		st.Checks = append(st.Checks, Check{Name: "node_select", OK: false, Detail: shortErrCN(tcpErr)})
		return fail(shortErrCN(tcpErr))
	}
	if picked.Tag != "" {
		st.Checks = append(st.Checks, Check{Name: "node_select", OK: true, Detail: picked.Tag})
	} else {
		st.Checks = append(st.Checks, Check{Name: "node_select", OK: true,
			Detail: fmt.Sprintf("%s 未就绪（已尝试 %d 台）", node.Tag, triedCandidates)})
	}

	// 2. 直连出口（基线）
	if tr, err := fetchTrace(directClient(8 * time.Second)); err == nil {
		st.LocalIP = tr["ip"]
	}

	// 3. TCP：经真实节点 HTTPS trace
	tcpOK := picked.Tag != ""
	if !tcpOK {
		st.Checks = append(st.Checks, Check{Name: "tcp_exit", OK: false,
			Detail: fmt.Sprintf("尝试 %d 台节点均取不到出口：%s", verifyAttemptLimit(len(ordered)), shortErrCN(tcpErr))})
	} else {
		chk := judgeTCPExit(st.ExitIP, st.ExitLoc, st.Warp, st.Colo, st.LocalIP, st.LatencyMs)
		tcpOK = chk.OK
		st.Checks = append(st.Checks, chk)
	}

	// 4. UDP：经节点 SOCKS5 UDP 转发 DNS 查询。
	// 节点根本没连上时不做 UDP 判定（真机实测：节点可用时 TCP/UDP 同时通过,
	// 节点未就绪时两者同时失败，不是 mixed 入站 UDP 转发问题）。
	if picked.Tag == "" {
		st.Checks = append(st.Checks, Check{Name: "udp_exit", Skipped: true, OK: true,
			Detail: "节点未就绪，跳过 UDP 校验（先修复节点/前置）"})
	} else {
		uc := checkUDPExit(checkPort, tcpOK, socks5UDPDNS)
		st.Checks = append(st.Checks, uc)
		recordNodeUDP(cfg, picked.Tag, uc.OK && !uc.Warn && !uc.Skipped)
	}

	// 5. IPv6：本机有 IPv6 时，经节点必须拿到 IPv6 出口且与直连 IPv6 不同
	localV6 := ""
	if tr6, err := fetchTraceURL(directClientV6(6*time.Second), traceURLv6); err == nil && strings.Contains(tr6["ip"], ":") {
		localV6 = tr6["ip"]
	}
	if localV6 == "" {
		detail := "本机没有可用 IPv6 出口，跳过 IPv6 出口对比（IPv6 直连路径另由路由检查覆盖）"
		if globalIPv6() != "" {
			detail = "路由器有全局 IPv6 地址，但直连 IPv6 trace 不可用（本机 DNS 不下发 AAAA 或海外 IPv6 受限），跳过 IPv6 出口对比"
		}
		st.Checks = append(st.Checks, Check{Name: "ipv6_exit", Skipped: true, OK: true, Detail: detail})
	} else {
		tr6, err := fetchTraceURL(pc, traceURLv6)
		switch {
		case err != nil:
			st.Checks = append(st.Checks, Check{Name: "ipv6_exit", OK: false, Detail: "本机有 IPv6（" + localV6 + "），但经节点 IPv6 失败：" + shortErrCN(err)})
		case !strings.Contains(tr6["ip"], ":"):
			st.Checks = append(st.Checks, Check{Name: "ipv6_exit", OK: false,
				Detail: "本机有 IPv6，但经节点被回退成 IPv4 出口 " + tr6["ip"]})
		case tr6["ip"] == localV6:
			st.Checks = append(st.Checks, Check{Name: "ipv6_exit", OK: false,
				Detail: "IPv6 出口与直连 IPv6 相同（" + localV6 + "），IPv6 未走节点"})
		default:
			st.Checks = append(st.Checks, Check{Name: "ipv6_exit", OK: true,
				Detail: fmt.Sprintf("IPv6 出口 %s（直连 %s）", tr6["ip"], localV6)})
		}
	}

	// 6. 大陆直连：CN IPv4/IPv6 路由不能进 HomeProxy tun
	st.Checks = append(st.Checks, checkCNDirect(info, cfg))

	// 7. 防火墙：确认 HomeProxy 的 nft 表存在
	st.Checks = append(st.Checks, checkNftTable(info))

	allOK := tcpOK
	for _, c := range st.Checks {
		if !c.Skipped && !c.Warn && !c.OK {
			allOK = false
		}
	}
	if !allOK {
		for _, c := range st.Checks {
			if !c.Skipped && !c.Warn && !c.OK {
				return fail(checkLabel(c.Name) + "：" + c.Detail)
			}
		}
		return fail("出口校验未通过")
	}
	st.OK = true
	return st
}

// judgeTCPExit 判定真实出口（lee 定版）：
//   - 出口与直连相同：节点未生效，失败。
//   - CN + warp=on：CN WARP 机房出口，不算家宽通过，只能当前置，失败。
//   - CN + warp=off：不像家宽出口，失败。
//   - 非 CN + warp=on：WARP 直连出口，通过但如实标注是 WARP 机房出口、非住宅家宽。
//   - 非 CN + warp=off：家宽/落地出口，通过。
func judgeTCPExit(exitIP, loc, warp, colo, localIP string, latencyMs int) Check {
	warpOn := strings.EqualFold(strings.TrimSpace(warp), "on")
	switch {
	case localIP != "" && exitIP == localIP:
		return Check{Name: "tcp_exit", OK: false,
			Detail: "出口 IP 与直连相同（" + exitIP + "），节点未生效"}
	case strings.EqualFold(loc, "CN") && warpOn:
		return Check{Name: "tcp_exit", OK: false,
			Detail: fmt.Sprintf("出口 %s (CN, warp=on, colo=%s) 是 CN WARP 机房出口，不算家宽通过；CN WARP 只能作 VPNGate 前置", exitIP, colo)}
	case strings.EqualFold(loc, "CN"):
		return Check{Name: "tcp_exit", OK: false,
			Detail: "出口定位为 CN（" + exitIP + "），不像家宽出口"}
	case warpOn:
		return Check{Name: "tcp_exit", OK: true,
			Detail: fmt.Sprintf("WARP 直连出口 %s (%s, warp=on, colo=%s) 延迟 %dms；是 WARP 机房出口，不是住宅家宽", exitIP, loc, colo, latencyMs)}
	default:
		return Check{Name: "tcp_exit", OK: true,
			Detail: fmt.Sprintf("出口 %s (%s, warp=%s, colo=%s) 延迟 %dms", exitIP, loc, warp, colo, latencyMs)}
	}
}

// udpDNSTargets 是 UDP 校验依次尝试的 DNS 目标：单目标被节点侧挡住不等于 UDP 不通。
var udpDNSTargets = []string{"1.1.1.1:53", "8.8.8.8:53", "9.9.9.9:53"}

// checkUDPExit 经节点 SOCKS5 UDP 逐个目标发 DNS 查询，任一成功即通过并写明目标。
// 全部失败时：TCP 出口已证明家宽链路通的，记警告不判死（VPNGate 节点可能
// 不转发 UDP，是节点能力问题）；TCP 也不通的才算真失败。probe 可注入便于测试。
func checkUDPExit(checkPort int, tcpOK bool, probe func(proxyAddr, dnsServer, domain string, timeout time.Duration) ([]byte, error)) Check {
	addr := fmt.Sprintf("127.0.0.1:%d", checkPort)
	var errs []string
	for _, target := range udpDNSTargets {
		if _, err := probe(addr, target, "example.com", 4*time.Second); err == nil {
			return Check{Name: "udp_exit", OK: true,
				Detail: "经节点 SOCKS5 UDP DNS 查询成功（" + target + "）"}
		} else {
			errs = append(errs, target+"："+shortErrCN(err))
		}
	}
	detail := "经节点 UDP 三个目标都不通（" + strings.Join(errs, "；") + "）"
	if tcpOK {
		return Check{Name: "udp_exit", OK: false, Warn: true,
			Detail: "TCP 出口正常，" + detail + "，该 VPNGate 节点可能不转发 UDP，TCP 出口仍可用"}
	}
	return Check{Name: "udp_exit", OK: false, Detail: detail}
}

// checkCNDirect 检查大陆目标不走 HomeProxy tun（IPv4 223.5.5.5 / IPv6 2400:3200::1）。
func checkCNDirect(info homeproxyInfo, cfg Config) Check {
	tun := info.TunName
	if tun == "" {
		tun = "singtun0"
	}
	var details []string
	ok := true

	out, err := exec.Command("ip", "route", "get", "223.5.5.5").CombinedOutput()
	if err != nil {
		ok = false
		details = append(details, "CN IPv4 路由查询失败: "+strings.TrimSpace(string(out)))
	} else if strings.Contains(string(out), "dev "+tun) {
		ok = false
		details = append(details, "CN IPv4 223.5.5.5 被路由进 "+tun+"（泄漏）: "+strings.TrimSpace(string(out)))
	} else {
		details = append(details, "CN IPv4 223.5.5.5 → 直连出口")
	}

	out6, err6 := exec.Command("ip", "-6", "route", "get", "2400:3200::1").CombinedOutput()
	if err6 != nil {
		if src := globalIPv6(); src != "" {
			out6, err6 = exec.Command("ip", "-6", "route", "get", "2400:3200::1", "from", src).CombinedOutput()
		}
	}
	if err6 != nil {
		details = append(details, "无 CN IPv6 路由/未启用 IPv6（跳过）")
	} else if strings.Contains(string(out6), "dev "+tun) {
		ok = false
		details = append(details, "CN IPv6 2400:3200::1 被路由进 "+tun+"（泄漏）: "+strings.TrimSpace(string(out6)))
	} else {
		details = append(details, "CN IPv6 2400:3200::1 → 直连出口")
	}
	return Check{Name: "cn_direct_route", OK: ok, Detail: strings.Join(details, "；")}
}

func checkNftTable(info homeproxyInfo) Check {
	out, err := exec.Command("nft", "list", "ruleset").CombinedOutput()
	if err != nil {
		return Check{Name: "firewall_homeproxy", Skipped: true, OK: true, Detail: "没有 nft 命令，跳过"}
	}
	ruleset := string(out)
	// 不同版本的 HomeProxy 表名可能不同：认表名，也认 tun 网卡名。
	if strings.Contains(ruleset, "homeproxy") || (info.TunName != "" && strings.Contains(ruleset, info.TunName)) {
		return Check{Name: "firewall_homeproxy", OK: true,
			Detail: "nft 规则集里有 HomeProxy 表；真实 LAN 侧大陆直连需在客户端实测"}
	}
	return Check{Name: "firewall_homeproxy", OK: false, Detail: "nft 规则集里没找到 HomeProxy 表，大陆直连分流可能未生效"}
}

// socks5UDPDNS 经 SOCKS5 代理（hiddify-core mixed 入站）做一次 UDP DNS 查询，
// 验证 UDP 流量真的能穿过 homeip 节点。返回应答字节。
func socks5UDPDNS(proxyAddr, dnsServer, domain string, timeout time.Duration) ([]byte, error) {
	deadline := time.Now().Add(timeout)
	host, portStr, err := net.SplitHostPort(dnsServer)
	if err != nil {
		return nil, err
	}
	dnsIP := net.ParseIP(host).To4()
	if dnsIP == nil {
		return nil, fmt.Errorf("DNS 服务器不是 IPv4: %s", host)
	}
	dnsPort, _ := net.LookupPort("udp", portStr)

	conn, err := net.DialTimeout("tcp", proxyAddr, timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(deadline)

	// 认证协商：无认证
	if _, err := conn.Write([]byte{5, 1, 0}); err != nil {
		return nil, err
	}
	buf := make([]byte, 262)
	if _, err := io.ReadFull(conn, buf[:2]); err != nil {
		return nil, err
	}
	if buf[0] != 5 || buf[1] != 0 {
		return nil, fmt.Errorf("SOCKS5 无认证协商失败: %v", buf[:2])
	}
	// UDP ASSOCIATE
	if _, err := conn.Write([]byte{5, 3, 0, 1, 0, 0, 0, 0, 0, 0}); err != nil {
		return nil, err
	}
	hdr := make([]byte, 4)
	if _, err := io.ReadFull(conn, hdr); err != nil {
		return nil, err
	}
	if hdr[0] != 5 || hdr[1] != 0 {
		return nil, fmt.Errorf("SOCKS5 UDP ASSOCIATE 失败: rep=%d", hdr[1])
	}
	relayHost := ""
	switch hdr[3] {
	case 1:
		ip := make([]byte, 4)
		if _, err := io.ReadFull(conn, ip); err != nil {
			return nil, err
		}
		relayHost = net.IP(ip).String()
	case 4:
		ip := make([]byte, 16)
		if _, err := io.ReadFull(conn, ip); err != nil {
			return nil, err
		}
		relayHost = net.IP(ip).String()
	case 3:
		l := make([]byte, 1)
		if _, err := io.ReadFull(conn, l); err != nil {
			return nil, err
		}
		name := make([]byte, int(l[0]))
		if _, err := io.ReadFull(conn, name); err != nil {
			return nil, err
		}
		relayHost = string(name)
	default:
		return nil, fmt.Errorf("SOCKS5 UDP 应答地址类型未知: %d", hdr[3])
	}
	relayPort := make([]byte, 2)
	if _, err := io.ReadFull(conn, relayPort); err != nil {
		return nil, err
	}
	rp := int(binary.BigEndian.Uint16(relayPort))
	// relay 地址是 0.0.0.0 时用代理主机地址
	if relayHost == "0.0.0.0" || relayHost == "::" || relayHost == "" {
		relayHost, _, _ = net.SplitHostPort(proxyAddr)
	}
	udp, err := net.DialTimeout("udp", net.JoinHostPort(relayHost, fmt.Sprint(rp)), timeout)
	if err != nil {
		return nil, err
	}
	defer udp.Close()
	_ = udp.SetDeadline(deadline)

	query, txid, err := buildDNSQueryA(domain)
	if err != nil {
		return nil, err
	}
	pkt := append([]byte{0, 0, 0, 1}, dnsIP...)
	pkt = append(pkt, byte(dnsPort>>8), byte(dnsPort))
	pkt = append(pkt, query...)
	if _, err := udp.Write(pkt); err != nil {
		return nil, err
	}
	resp := make([]byte, 1500)
	n, err := udp.Read(resp)
	if err != nil {
		return nil, err
	}
	if n < 10 {
		return nil, fmt.Errorf("UDP 应答太短: %d", n)
	}
	// 跳过 SOCKS5 UDP 头
	off := 3 + 1
	switch resp[3] {
	case 1:
		off += 4
	case 4:
		off += 16
	case 3:
		off += 1 + int(resp[4])
	default:
		return nil, fmt.Errorf("UDP 应答地址类型未知: %d", resp[3])
	}
	off += 2
	if off >= n {
		return nil, fmt.Errorf("UDP 应答头不完整")
	}
	dnsResp := resp[off:n]
	if len(dnsResp) < 12 || binary.BigEndian.Uint16(dnsResp[:2]) != txid {
		return nil, fmt.Errorf("DNS 事务 ID 不匹配")
	}
	if rcode := dnsResp[3] & 0x0f; rcode != 0 {
		return nil, fmt.Errorf("DNS 返回错误码 %d", rcode)
	}
	if binary.BigEndian.Uint16(dnsResp[6:8]) == 0 {
		return nil, fmt.Errorf("DNS 无应答记录")
	}
	return dnsResp, nil
}

func buildDNSQueryA(domain string) ([]byte, uint16, error) {
	if len(domain) == 0 || len(domain) > 200 {
		return nil, 0, fmt.Errorf("域名不合法")
	}
	txid := uint16(time.Now().UnixNano() & 0xffff)
	q := make([]byte, 12, 64)
	binary.BigEndian.PutUint16(q[0:2], txid)
	binary.BigEndian.PutUint16(q[2:4], 0x0100) // RD
	binary.BigEndian.PutUint16(q[4:6], 1)      // QDCOUNT
	for _, label := range strings.Split(strings.TrimSuffix(domain, "."), ".") {
		if len(label) == 0 || len(label) > 63 {
			return nil, 0, fmt.Errorf("域名标签不合法")
		}
		q = append(q, byte(len(label)))
		q = append(q, label...)
	}
	q = append(q, 0, 0, 1, 0, 1) // 结束 + QTYPE A + QCLASS IN
	return q, txid, nil
}

func saveStatus(cfg Config, st VerifyStatus) error {
	return writeJSONAtomic(cfg.StatusPath(), st)
}
