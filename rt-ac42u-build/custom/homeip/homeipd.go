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
	"strings"
	"sync"
	"syscall"
	"time"
)

const daemonVersion = "0.1.1"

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
	WarpPort int
	SocksPort int
}

type Manager struct {
	cfg Config
	mu sync.Mutex
	warpMu sync.Mutex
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
	flag.IntVar(&cfg.Mark, "mark", 4242, "HomeIP-only SO_MARK / fwmark value")
	flag.IntVar(&cfg.WarpPort, "warp-port", 10809, "local WARP SOCKS port")
	flag.IntVar(&cfg.SocksPort, "socks-port", 10888, "HomeProxy local SOCKS port")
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
	return &Manager{
		cfg: cfg,
		blacklist: make(map[string]time.Time),
		forwarderConns: make(map[net.Conn]struct{}),
		socksConns: make(map[net.Conn]struct{}),
	}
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
	defer m.mu.Unlock()
	state := "disconnected"
	if m.connecting { state = "connecting" } else if m.connected { state = "connected" }
	logs := append([]string(nil), m.logs...)
	return map[string]any{
		"ok": true, "version": daemonVersion, "state": state,
		"connected": m.connected, "connecting": m.connecting,
		"warp": m.warpReady, "mode": m.mode,
		"node": func() any { if m.current.IP == "" { return nil }; return publicNode(m.current) }(), "exit_ip": m.exitIP,
		"last_error": m.lastError, "socks": fmt.Sprintf("127.0.0.1:%d", m.cfg.SocksPort),
		"logs": logs,
	}
}

func (m *Manager) Serve(ctx context.Context) error {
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
	var req struct { IP string `json:"ip"` }
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, map[string]any{"ok": false, "error": "请求格式错误"})
		return
	}
	m.mu.Lock()
	if m.connecting {
		m.mu.Unlock()
		writeJSON(w, map[string]any{"ok": false, "error": "正在连接，请稍候"})
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	m.connectCancel = cancel
	m.connecting = true
	m.lastError = ""
	m.mu.Unlock()
	go func() {
		err := m.connect(ctx, strings.TrimSpace(req.IP))
		cancel()
		m.mu.Lock()
		m.connecting = false
		m.connectCancel = nil
		if err != nil { m.lastError = err.Error() }
		m.mu.Unlock()
		if err != nil { m.note("连接结束：%v", err) }
	}()
	writeJSON(w, map[string]any{"ok": true, "started": true})
}

func (m *Manager) handleDisconnect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost { http.Error(w, "method not allowed", http.StatusMethodNotAllowed); return }
	m.stopAll()
	writeJSON(w, map[string]any{"ok": true})
}

func (m *Manager) connect(ctx context.Context, selectedIP string) error {
	m.stopTunnel()
	m.mu.Lock()
	m.connected, m.exitIP, m.current, m.mode = false, "", Node{}, ""
	m.warpReady = false
	m.mu.Unlock()

	// WARP is mandatory. Never enter a direct OpenVPN phase if WARP fails.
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
		m.mu.Lock()
		m.warpReady = false
		m.mu.Unlock()
		if err == nil { err = errors.New("VPNGate 清单为空") }
		return fmt.Errorf("经 WARP 获取 VPNGate 节点失败：%w", err)
	}

	nodes, found := orderNodes(nodes, selectedIP, readLastIP(m.cfg.StateDir))
	if selectedIP != "" && !found {
		m.note("点选节点 %s 已不在清单，改为自动选择", selectedIP)
	}
	m.note("VPNGate 清单 %d 台，来源：%s；全部连接强制经 WARP MASQUE-H2", len(nodes), source)

	tried := 0
	for _, n := range nodes {
		if tried >= 10 { break }
		if !n.TCP || n.Port <= 0 { continue }
		if m.isBlacklisted(n.IP, true) && n.IP != selectedIP { continue }
		if err := ctx.Err(); err != nil {
			m.stopTunnel()
			m.stopWarp()
			m.mu.Lock()
			m.warpReady = false
			m.mu.Unlock()
			return err
		}

		tried++
		m.note("经 WARP 试连 %s %s:%d（第 %d/10 台）", n.CountryShort, n.IP, n.Port, tried)
		exitIP, err := m.tryNode(ctx, n, true)
		if err != nil {
			if strings.Contains(strings.ToUpper(err.Error()), "AUTH_FAILED") {
				m.blacklistNode(n.IP, true)
				m.note("%s AUTH_FAILED，30 分钟内跳过重试", n.IP)
			}
			m.note("%s WARP 前置连接失败：%v", n.IP, err)
			m.stopTunnel()
			continue
		}

		m.mu.Lock()
		m.connected, m.exitIP, m.current, m.mode = true, exitIP, n, "warp"
		m.lastError = ""
		m.warpReady = true
		m.mu.Unlock()
		writeLastIP(m.cfg.StateDir, n.IP)
		m.note("WARP → VPNGate 连接成功：%s %s，真实出口 %s；HomeProxy SOCKS 入口 127.0.0.1:%d", n.Country, n.IP, exitIP, m.cfg.SocksPort)
		return nil
	}

	m.stopTunnel()
	m.stopWarp()
	m.mu.Lock()
	m.warpReady = false
	m.mu.Unlock()
	return errors.New("WARP 前置下的 VPNGate 候选均未通过 OpenVPN 建链和真实出口验活；未尝试直连")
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
