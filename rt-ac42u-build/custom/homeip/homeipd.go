// HomeIP router daemon: VPNGate -> (optional WARP/MASQUE) -> OpenVPN TUN.
// Exposes a loopback SOCKS5 outbound for XiaoHaiSly HomeProxy/Hiddify Core.
// No VPS pairing, Windows APIs, Mihomo, or system-wide default-route changes.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

const daemonVersion = "0.2.1"

const maxHomeIPTunnels = 3

type Config struct {
	Listen string
	StateDir string
	RunDir string
	OpenVPN string
	Usque string
	IP string
	TunName string
	Table int
	Mark int
	Priority int
	WarpPort int
	SocksPort int
	MaxTunnels int
}

type Manager struct {
	cfg Config
	mu sync.Mutex
	warpMu sync.Mutex
	homeProxyMu sync.Mutex
	connected bool
	connecting bool
	warpReady bool
	mode string
	current Node
	exitIP string
	lastError string
	logs []string
	connectCancel context.CancelFunc
	openvpn *managedProcess
	usque *managedProcess
	forwarder net.Listener
	forwarderConns map[net.Conn]struct{}
	socksListener net.Listener
	socksConns map[net.Conn]struct{}
	socksWG sync.WaitGroup
	sessions map[string]*Manager
	sessionIP string
	onDisconnected func(string, *Manager)
	nodes []Node
	nodesAt time.Time
	nodesSource string
	blacklist map[string]time.Time
}

type managedProcess struct {
	cmd *os.Process
	done <-chan error
}

func main() {
	cfg := Config{}
	flag.StringVar(&cfg.Listen, "listen", "127.0.0.1:18089", "local HTTP API listen address")
	flag.StringVar(&cfg.StateDir, "state-dir", "/etc/homeip", "persistent state directory")
	flag.StringVar(&cfg.RunDir, "run-dir", "/var/run/homeip", "runtime directory")
	flag.StringVar(&cfg.OpenVPN, "openvpn", "/usr/sbin/openvpn", "OpenVPN executable")
	flag.StringVar(&cfg.Usque, "usque", "/usr/bin/usque", "usque executable")
	flag.StringVar(&cfg.IP, "ip", "ip", "iproute2 executable")
	flag.StringVar(&cfg.TunName, "tun", "hip0", "OpenVPN TUN interface name")
	flag.IntVar(&cfg.Table, "table", 4242, "dedicated HomeIP policy routing table")
	flag.IntVar(&cfg.Mark, "mark", 4242, "HomeIP-only SO_MARK / fwmark base")
	flag.IntVar(&cfg.Priority, "priority", 1060, "HomeIP policy rule priority base")
	flag.IntVar(&cfg.WarpPort, "warp-port", 10809, "local WARP SOCKS port")
	flag.IntVar(&cfg.SocksPort, "socks-port", 10888, "HomeProxy SOCKS port base")
	flag.IntVar(&cfg.MaxTunnels, "max-tunnels", maxHomeIPTunnels, "maximum independent VPNGate tunnels")
	showVersion := flag.Bool("version", false, "print version and exit")
	flag.Parse()
	if *showVersion {
		fmt.Printf("homeipd %s (linux/armv7 target)\n", daemonVersion)
		return
	}
	if err := os.MkdirAll(cfg.StateDir, 0700); err != nil {
		log.Fatalf("state directory: %v", err)
	}
	if err := os.MkdirAll(cfg.RunDir, 0700); err != nil {
		log.Fatalf("runtime directory: %v", err)
	}
	m := NewManager(cfg)
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	if err := m.Serve(ctx); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatalf("homeipd: %v", err)
	}
}

func NewManager(cfg Config) *Manager {
	if cfg.TunName == "" { cfg.TunName = "hip0" }
	if cfg.Table == 0 { cfg.Table = 4242 }
	if cfg.Mark == 0 { cfg.Mark = 4242 }
	if cfg.Priority == 0 { cfg.Priority = 1060 }
	if cfg.WarpPort == 0 { cfg.WarpPort = 10809 }
	if cfg.SocksPort == 0 { cfg.SocksPort = 10888 }
	if cfg.MaxTunnels <= 0 || cfg.MaxTunnels > maxHomeIPTunnels { cfg.MaxTunnels = maxHomeIPTunnels }
	return &Manager{
		cfg: cfg,
		blacklist: make(map[string]time.Time),
		forwarderConns: make(map[net.Conn]struct{}),
		socksConns: make(map[net.Conn]struct{}),
		sessions: make(map[string]*Manager),
	}
}

func newTunnelManager(cfg Config, ip string, onExit func(string, *Manager)) *Manager {
	m := NewManager(cfg)
	m.sessions = nil
	m.sessionIP = ip
	m.onDisconnected = onExit
	return m
}

func tunnelConfigForSlot(base Config, slot int, ip string) (Config, error) {
	if slot < 0 || slot >= maxHomeIPTunnels || !isValidNodeIP(ip) {
		return Config{}, errors.New("invalid HomeIP tunnel slot or node IP")
	}
	cfg := base
	cfg.TunName = fmt.Sprintf("hip%d", slot)
	cfg.Table = base.Table + slot
	cfg.Mark = base.Mark + slot
	cfg.Priority = base.Priority + slot
	cfg.SocksPort = base.SocksPort + slot
	cfg.RunDir = filepath.Join(base.RunDir, "sessions", homeProxyNodeID(ip))
	return cfg, nil
}

func (m *Manager) note(format string, args ...any) {
	line := time.Now().Format("15:04:05") + " " + fmt.Sprintf(format, args...)
	log.Print(line)
	m.mu.Lock()
	m.logs = append(m.logs, line)
	if len(m.logs) > 120 {
		m.logs = append([]string(nil), m.logs[len(m.logs)-120:]...)
	}
	m.mu.Unlock()
}

func (m *Manager) status() map[string]any {
	m.mu.Lock()
	logs := append([]string(nil), m.logs...)
	connecting := m.connecting
	warpReady := m.warpReady
	lastError := m.lastError
	socksBase := m.cfg.SocksPort
	sessions := make(map[string]*Manager, len(m.sessions))
	for ip, child := range m.sessions { sessions[ip] = child }
	m.mu.Unlock()

	sessionViews := make([]map[string]any, 0, len(sessions))
	ips := make([]string, 0, len(sessions))
	for ip := range sessions { ips = append(ips, ip) }
	sort.Strings(ips)
	for _, ip := range ips {
		child := sessions[ip]
		child.mu.Lock()
		state := "connecting"
		if child.connected { state = "connected" }
		if child.lastError != "" && !child.connected { state = "failed" }
		entry := map[string]any{
			"ip": ip, "state": state, "connected": child.connected,
			"node": publicNode(child.current), "exit_ip": child.exitIP,
			"socks": fmt.Sprintf("127.0.0.1:%d", child.cfg.SocksPort),
			"tun": child.cfg.TunName, "table": child.cfg.Table, "mark": child.cfg.Mark,
			"last_error": child.lastError,
		}
		childLogs := append([]string(nil), child.logs...)
		child.mu.Unlock()
		sessionViews = append(sessionViews, entry)
		for _, line := range childLogs { logs = append(logs, ip+" "+line) }
	}
	if len(logs) > 120 { logs = logs[len(logs)-120:] }

	state := "disconnected"
	connected := false
	anyConnecting := connecting
	for _, session := range sessionViews {
		if v, ok := session["connected"].(bool); ok && v {
			connected = true
		}
		if session["state"] == "connecting" {
			anyConnecting = true
		}
	}
	if connected {
		state = "connected"
	} else if anyConnecting {
		state = "connecting"
	}
	var current any
	exitIP := ""
	socks := fmt.Sprintf("127.0.0.1:%d", socksBase)
	for _, session := range sessionViews {
		if current == nil || session["connected"] == true {
			current = session["node"]
			exitIP, _ = session["exit_ip"].(string)
			socks, _ = session["socks"].(string)
		}
		if session["connected"] == true {
			break
		}
	}
	return map[string]any{
		"ok": true, "version": daemonVersion, "state": state,
		"connected": connected, "connecting": connecting,
		"warp": warpReady, "mode": "warp",
		"node": current, "exit_ip": exitIP, "socks": socks,
		"sessions": sessionViews, "max_tunnels": m.cfg.MaxTunnels,
		"last_error": lastError, "logs": logs,
	}
}

func (m *Manager) Serve(ctx context.Context) error {
	if err := m.cleanupHomeProxyNodes(); err != nil {
		m.note("启动时清理旧 HomeProxy 节点失败：%v", err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/api/status", func(w http.ResponseWriter, r *http.Request) { writeJSON(w, m.status()) })
	mux.HandleFunc("/api/nodes", m.handleNodes)
	mux.HandleFunc("/api/connect", m.handleConnect)
	mux.HandleFunc("/api/disconnect", m.handleDisconnect)
	server := &http.Server{Addr: m.cfg.Listen, Handler: mux, ReadHeaderTimeout: 4 * time.Second}
	errCh := make(chan error, 1)
	go func() { errCh <- server.ListenAndServe() }()
	select {
	case <-ctx.Done():
		m.note("收到退出信号，清理 OpenVPN/WARP 与策略路由")
		m.stopAll()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		defer cancel()
		_ = server.Shutdown(shutdownCtx)
		err := <-errCh
		if errors.Is(err, http.ErrServerClosed) { return nil }
		return err
	case err := <-errCh:
		m.stopAll()
		return err
	}
}

func writeJSON(w http.ResponseWriter, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(v)
}

func (m *Manager) handleNodes(w http.ResponseWriter, r *http.Request) {
	force := r.URL.Query().Get("refresh") == "1"
	ctx, cancel := context.WithTimeout(r.Context(), 25*time.Second)
	defer cancel()

	// VPNGate node data is fetched only through a verified WARP SOCKS path.
	if err := m.startWarp(ctx); err != nil {
		m.mu.Lock()
		m.warpReady = false
		m.lastError = err.Error()
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": false, "error": "WARP 前置不可用，拒绝直连获取节点：" + err.Error()})
		return
	}
	m.mu.Lock()
	m.warpReady = true
	m.mu.Unlock()

	nodes, source, err := m.fetchNodesViaWarp(ctx, force)
	if err != nil {
		writeJSON(w, map[string]any{"ok": false, "error": err.Error()})
		return
	}
	out := make([]map[string]any, 0, min(len(nodes), 80))
	for _, n := range nodes {
		out = append(out, publicNode(n))
		if len(out) == 80 { break }
	}
	writeJSON(w, map[string]any{"ok": true, "source": source, "count": len(nodes), "nodes": out})
}

func (m *Manager) handleConnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost { http.Error(w, "method not allowed", http.StatusMethodNotAllowed); return }
	var req struct {
		IP string   `json:"ip"`
		IPs []string `json:"ips"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192)).Decode(&req); err != nil {
		writeJSON(w, map[string]any{"ok": false, "error": "请求格式错误"})
		return
	}
	if len(req.IPs) == 0 && strings.TrimSpace(req.IP) != "" {
		req.IPs = []string{strings.TrimSpace(req.IP)}
	}
	if len(req.IPs) > m.cfg.MaxTunnels {
		writeJSON(w, map[string]any{"ok": false, "error": fmt.Sprintf("最多同时选择 %d 台 VPNGate 节点", m.cfg.MaxTunnels)})
		return
	}
	m.mu.Lock()
	if m.connecting {
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": false, "error": "正在建立独立隧道，请稍候"})
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	m.connectCancel = cancel
	m.connecting = true
	m.lastError = ""
	m.mu.Unlock()
	go func() {
		err := m.connect(ctx, req.IPs)
		cancel()
		m.mu.Lock()
		m.connecting = false
		m.connectCancel = nil
		if err != nil { m.lastError = err.Error() }
		m.mu.Unlock()
		if err != nil { m.note("节点组连接结束：%v", err) }
	}()
	writeJSON(w, map[string]any{"ok": true, "started": true, "max_tunnels": m.cfg.MaxTunnels})
}

func (m *Manager) handleDisconnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost { http.Error(w, "method not allowed", http.StatusMethodNotAllowed); return }
	m.stopAll()
	writeJSON(w, map[string]any{"ok": true})
}

func (m *Manager) connect(ctx context.Context, requestedIPs []string) error {
	m.stopSessions()
	m.mu.Lock()
	m.warpReady = false
	m.mu.Unlock()

	// WARP is mandatory. All candidate front connections use one verified
	// WARP process, while each VPNGate node receives an isolated TUN, policy
	// table, fwmark, rule priority and SOCKS endpoint.
	if err := m.startWarp(ctx); err != nil {
		m.stopWarp()
		return fmt.Errorf("WARP 前置不可用，按 fail-closed 策略拒绝连接：%w", err)
	}
	m.mu.Lock()
	m.warpReady = true
	m.mu.Unlock()

	nodes, source, err := m.fetchNodesViaWarp(ctx, true)
	if err != nil || len(nodes) == 0 {
		m.stopWarp()
		m.mu.Lock(); m.warpReady = false; m.mu.Unlock()
		if err == nil { err = errors.New("VPNGate 清单为空") }
		return fmt.Errorf("经 WARP 获取 VPNGate 节点失败：%w", err)
	}

	ordered, _ := orderNodes(nodes, "", readLastIP(m.cfg.StateDir))
	selected := make([]Node, 0, m.cfg.MaxTunnels)
	if len(requestedIPs) == 0 {
		for _, n := range ordered {
			if len(selected) >= m.cfg.MaxTunnels { break }
			if n.TCP && n.Port > 0 && !m.isBlacklisted(n.IP, true) { selected = append(selected, n) }
		}
	} else {
		byIP := make(map[string]Node, len(nodes))
		for _, n := range nodes { byIP[n.IP] = n }
		seen := make(map[string]bool)
		for _, ip := range requestedIPs {
			ip = strings.TrimSpace(ip)
			if seen[ip] { continue }
			seen[ip] = true
			n, ok := byIP[ip]
			if !ok || !n.TCP || n.Port <= 0 {
				m.note("跳过不可用或已过期的候选节点：%s", ip)
				continue
			}
			selected = append(selected, n)
		}
	}
	if len(selected) == 0 {
		m.stopWarp()
		m.mu.Lock(); m.warpReady = false; m.mu.Unlock()
		return errors.New("没有可建立独立隧道的 VPNGate 候选")
	}
	m.note("经 WARP 获取 %d 台候选；准备并发建立 %d 条独立 OpenVPN/TUN 隧道（上限 %d），来源：%s",
		len(nodes), len(selected), m.cfg.MaxTunnels, source)

	type result struct { ip string; err error }
	results := make(chan result, len(selected))
	for slot, n := range selected {
		slotCfg, cfgErr := tunnelConfigForSlot(m.cfg, slot, n.IP)
		if cfgErr != nil { results <- result{ip:n.IP, err:cfgErr}; continue }
		if err := os.MkdirAll(slotCfg.RunDir, 0700); err != nil {
			results <- result{ip:n.IP, err:err}
			continue
		}
		child := newTunnelManager(slotCfg, n.IP, m.handleSessionExit)
		child.mu.Lock()
		child.connecting = true
		child.current = n
		child.mu.Unlock()
		m.mu.Lock()
		m.sessions[n.IP] = child
		m.mu.Unlock()

		go func(node Node, tunnel *Manager) {
			exitIP, err := tunnel.tryNode(ctx, node)
			if err != nil {
				tunnel.mu.Lock()
				tunnel.connecting = false
				tunnel.lastError = err.Error()
				tunnel.mu.Unlock()
				tunnel.stopTunnel()
				m.removeSession(node.IP, tunnel, false)
				m.note("%s 独立隧道失败：%v", node.IP, err)
				results <- result{ip:node.IP, err:err}
				return
			}
			tunnel.mu.Lock()
			tunnel.connecting = false
			tunnel.connected = true
			tunnel.exitIP = exitIP
			tunnel.current = node
			tunnel.mode = "warp"
			tunnel.mu.Unlock()
			m.note("%s → %s，独立 SOCKS 端口 %d，出口 %s",
				node.Country, node.IP, tunnel.cfg.SocksPort, exitIP)
			results <- result{ip:node.IP}
		}(n, child)
	}

	var failures []string
	successes := 0
	for range selected {
		res := <-results
		if res.err != nil { failures = append(failures, res.ip); continue }
		successes++
	}
	if err := m.syncHomeProxyNodes(); err != nil {
		m.note("HomeProxy 节点同步失败：%v", err)
	}
	if successes == 0 {
		m.stopSessions()
		m.stopWarp()
		m.mu.Lock(); m.warpReady = false; m.mu.Unlock()
		return errors.New("所有独立 WARP → VPNGate 隧道均连接失败")
	}
	if len(failures) > 0 {
		return fmt.Errorf("独立隧道已建立 %d/%d 条；失败节点：%s", successes, len(selected), strings.Join(failures, ", "))
	}
	return nil
}

func (m *Manager) handleSessionExit(ip string, child *Manager) {
	m.removeSession(ip, child, true)
	m.mu.Lock()
	noSessions := len(m.sessions) == 0 && !m.connecting
	if noSessions { m.warpReady = false }
	m.mu.Unlock()
	if noSessions { m.stopWarp() }
	m.note("%s 隧道意外退出，已从 HomeProxy 节点组移除", ip)
}

func (m *Manager) removeSession(ip string, child *Manager, syncNodes bool) {
	m.mu.Lock()
	if current := m.sessions[ip]; current == child { delete(m.sessions, ip) }
	m.mu.Unlock()
	if syncNodes {
		if err := m.syncHomeProxyNodes(); err != nil { m.note("清理 HomeProxy 节点失败：%v", err) }
	}
}

func (m *Manager) stopSessions() {
	m.mu.Lock()
	sessions := m.sessions
	m.sessions = make(map[string]*Manager)
	m.mu.Unlock()
	for _, child := range sessions { child.stopTunnel() }
	if err := m.syncHomeProxyNodes(); err != nil { m.note("清理 HomeProxy 节点失败：%v", err) }
}

func (m *Manager) isBlacklisted(ip string, warp bool) bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	key := ip + "|direct"
	if warp { key = ip + "|warp" }
	exp, ok := m.blacklist[key]
	if !ok { return false }
	if time.Now().After(exp) { delete(m.blacklist, key); return false }
	return true
}

func (m *Manager) blacklistNode(ip string, warp bool) {
	m.mu.Lock()
	key := ip + "|direct"
	if warp { key = ip + "|warp" }
	m.blacklist[key] = time.Now().Add(30*time.Minute)
	m.mu.Unlock()
}

func publicNode(n Node) map[string]any {
	return map[string]any{
		"ip": n.IP, "host": n.Host, "country": n.Country, "country_short": n.CountryShort,
		"score": n.Score, "ping": n.Ping, "speed": n.Speed, "sessions": n.Sessions,
		"port": n.Port, "tcp": n.TCP,
	}
}

func readLastIP(dir string) string {
	b, _ := os.ReadFile(filepath.Join(dir, "last-ip"))
	return strings.TrimSpace(string(b))
}
func writeLastIP(dir, ip string) {
	_ = os.WriteFile(filepath.Join(dir, "last-ip"), []byte(ip+"\n"), 0600)
}
