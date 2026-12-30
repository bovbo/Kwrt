package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func buildOpenVPNConfig(source, remote string, port int, authFile, tunName string) (string, error) {
	if !isValidNodeIP(remote) || port < 1 || port > 65535 || !validTunName(tunName) {
		return "", errors.New("OpenVPN remote 地址、端口或 TUN 名称无效")
	}
	if len(source) > 512*1024 {
		return "", errors.New("VPNGate OpenVPN 配置超过 512 KiB")
	}

	// VPNGate profiles are untrusted. Keep only one CA PEM block and
	// explicitly reviewed TLS/crypto directives. All executable hooks,
	// config includes, route changes, and proxy directives are discarded.
	allowed := make(map[string]string)
	var caLines []string
	inCA, sawCA, closedCA := false, false, false
	for _, line := range strings.Split(strings.ReplaceAll(source, "\r\n", "\n"), "\n") {
		trimmed := strings.TrimSpace(line)
		if inCA {
			if trimmed == "</ca>" {
				inCA, closedCA = false, true
				continue
			}
			if strings.ContainsAny(trimmed, "<>") || strings.ContainsRune(trimmed, 0) {
				return "", errors.New("VPNGate CA 内嵌证书块格式无效")
			}
			caLines = append(caLines, trimmed)
			continue
		}
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, ";") {
			continue
		}
		if trimmed == "<ca>" {
			if sawCA { return "", errors.New("VPNGate 配置包含多个 CA 证书块") }
			sawCA, inCA = true, true
			continue
		}
		if strings.HasPrefix(trimmed, "<") || strings.HasPrefix(trimmed, "</") {
			return "", errors.New("VPNGate 配置包含非白名单内嵌块")
		}
		fields := strings.Fields(trimmed)
		if len(fields) != 2 { continue }
		name, value := fields[0], fields[1]
		switch name {
		case "auth":
			if value == "SHA1" || value == "SHA256" || value == "SHA384" || value == "SHA512" {
				allowed[name] = value
			}
		case "cipher", "data-ciphers":
			if len(value) <= 128 && safeCipherList(value) { allowed[name] = value }
		case "tls-version-min":
			if value == "1.0" || value == "1.1" || value == "1.2" || value == "1.3" {
				allowed[name] = value
			}
		}
	}
	if inCA || !sawCA || !closedCA {
		return "", errors.New("VPNGate 配置缺少完整 CA 证书块")
	}
	ca := strings.Join(caLines, "\n")
	if !strings.Contains(ca, "-----BEGIN CERTIFICATE-----") ||
		!strings.Contains(ca, "-----END CERTIFICATE-----") {
		return "", errors.New("VPNGate CA 证书 PEM 内容无效")
	}

	header := fmt.Sprintf(`client
dev %s
proto tcp-client
remote %s %d tcp-client
nobind
persist-key
persist-tun
auth-user-pass %s
auth-nocache
auth-retry none
connect-retry 2 1
connect-retry-max 2
resolv-retry 0
route-nopull
pull-filter ignore "redirect-gateway"
connect-timeout 8
tun-mtu 1200
mssfix 1160
verb 3
mute 20
remote-cert-tls server
`, tunName, remote, port, authFile)

	var safeOptions []string
	for _, name := range []string{"cipher", "data-ciphers", "auth", "tls-version-min"} {
		if value, ok := allowed[name]; ok { safeOptions = append(safeOptions, name+" "+value) }
	}
	safeOptions = append(safeOptions, "<ca>", ca, "</ca>")
	return header + strings.Join(safeOptions, "\n") + "\n", nil
}

func validTunName(name string) bool {
	if len(name) == 0 || len(name) > 15 { return false }
	for _, r := range name {
		if !(r >= 'a' && r <= 'z') && !(r >= 'A' && r <= 'Z') &&
			!(r >= '0' && r <= '9') && r != '_' && r != '-' { return false }
	}
	return true
}

func safeCipherList(value string) bool {
	if value == "" { return false }
	for _, r := range value {
		if !(r >= 'A' && r <= 'Z') && !(r >= 'a' && r <= 'z') &&
			!(r >= '0' && r <= '9') && r != '_' && r != '-' && r != ':' && r != ',' {
			return false
		}
	}
	return true
}

func (m *Manager) tryNode(ctx context.Context, n Node) (string, error) {
	// Every VPNGate endpoint is reached through the shared verified WARP SOCKS.
	m.stopForwarder()
	port, err := m.startForwarder(ctx, n.IP, n.Port)
	if err != nil { return "", fmt.Errorf("WARP 本地 TCP 转发器启动失败：%w", err) }

	authPath := filepath.Join(m.cfg.RunDir, "auth.txt")
	if err := os.WriteFile(authPath, []byte("vpn\nvpn\n"), 0600); err != nil { return "", err }
	configText, err := buildOpenVPNConfig(n.OpenVPNConfig, "127.0.0.1", port, authPath, m.cfg.TunName)
	if err != nil { return "", err }
	configPath := filepath.Join(m.cfg.RunDir, "openvpn.conf")
	if err := os.WriteFile(configPath, []byte(configText), 0600); err != nil { return "", err }
	logPath := filepath.Join(m.cfg.RunDir, "openvpn.log")
	logFile, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil { return "", err }
	cmd := exec.Command(m.cfg.OpenVPN, "--config", configPath)
	cmd.Stdout, cmd.Stderr = logFile, logFile
	if err := cmd.Start(); err != nil { _ = logFile.Close(); return "", err }
	_ = logFile.Close()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait(); close(done) }()

	deadline := time.NewTimer(35*time.Second)
	ticker := time.NewTicker(350*time.Millisecond)
	defer deadline.Stop()
	defer ticker.Stop()
	initialized := false
	for !initialized {
		select {
		case <-ctx.Done():
			_ = cmd.Process.Kill()
			<-done
			return "", ctx.Err()
		case err := <-done:
			return "", fmt.Errorf("OpenVPN 进程提前退出：%v；%s", err, tailFile(logPath, 16))
		case <-deadline.C:
			_ = cmd.Process.Kill()
			<-done
			return "", fmt.Errorf("OpenVPN 35 秒内未完成握手；%s", tailFile(logPath, 16))
		case <-ticker.C:
			logText := readFile(logPath)
			if strings.Contains(logText, "AUTH_FAILED") { _ = cmd.Process.Kill(); <-done; return "", errors.New("AUTH_FAILED") }
			if strings.Contains(logText, "Initialization Sequence Completed") { initialized = true }
		}
	}

	if err := m.installPolicyRoute(); err != nil {
		_ = cmd.Process.Kill()
		<-done
		return "", fmt.Errorf("家宽 TUN 策略路由安装失败：%w", err)
	}
	if err := m.startHomeProxySOCKS(); err != nil {
		_ = cmd.Process.Kill()
		<-done
		m.removePolicyRoute()
		return "", err
	}
	exitIP, err := m.probeHomeIP(ctx)
	if err != nil {
		_ = cmd.Process.Kill()
		<-done
		m.stopSOCKS()
		m.removePolicyRoute()
		return "", fmt.Errorf("隧道已建立但真实出口验活失败：%w", err)
	}
	m.mu.Lock()
	m.openvpn = &managedProcess{cmd: cmd.Process, done: done}
	m.connected = true
	m.connecting = false
	m.current = n
	m.exitIP = exitIP
	m.mode = "warp"
	m.mu.Unlock()
	go m.watchOpenVPN(cmd.Process, done)
	return exitIP, nil
}

func (m *Manager) watchOpenVPN(process *os.Process, done <-chan error) {
	err := <-done
	m.mu.Lock()
	ours := m.openvpn != nil && m.openvpn.cmd == process
	if ours {
		m.openvpn = nil
		m.connected = false
		m.exitIP = ""
		m.current = Node{}
		m.mode = ""
		m.lastError = fmt.Sprintf("OpenVPN 隧道意外退出：%v", err)
	}
	callback, ip := m.onDisconnected, m.sessionIP
	m.mu.Unlock()
	if ours {
		m.note("OpenVPN 隧道退出，关闭 SOCKS 与策略路由：%v", err)
		m.stopSOCKS()
		m.removePolicyRoute()
		if callback != nil { callback(ip, m) }
	}
}

func (m *Manager) startForwarder(_ context.Context, targetIP string, targetPort int) (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil { return 0, err }
	m.mu.Lock()
	m.forwarder = ln
	if m.forwarderConns == nil { m.forwarderConns = make(map[net.Conn]struct{}) }
	m.mu.Unlock()
	go func() {
		for {
			in, err := ln.Accept()
			if err != nil { return }
			m.mu.Lock()
			if m.forwarder != ln {
				m.mu.Unlock()
				_ = in.Close()
				continue
			}
			m.forwarderConns[in] = struct{}{}
			m.mu.Unlock()
			go func(client net.Conn) {
				defer client.Close()
				defer func() {
					m.mu.Lock()
					delete(m.forwarderConns, client)
					m.mu.Unlock()
				}()
				dialCtx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
				defer cancel()
				upstream, err := socksDial(dialCtx, net.JoinHostPort("127.0.0.1", fmt.Sprint(m.cfg.WarpPort)), net.JoinHostPort(targetIP, strconv.Itoa(targetPort)))
				if err != nil { m.note("WARP 转发到 %s:%d 失败：%v", targetIP, targetPort, err); return }
				defer upstream.Close()
				bridge(client, upstream)
			}(in)
		}
	}()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func (m *Manager) stopForwarder() {
	m.mu.Lock()
	ln := m.forwarder
	m.forwarder = nil
	conns := make([]net.Conn, 0, len(m.forwarderConns))
	for conn := range m.forwarderConns { conns = append(conns, conn) }
	m.forwarderConns = make(map[net.Conn]struct{})
	m.mu.Unlock()
	if ln != nil { _ = ln.Close() }
	for _, conn := range conns { _ = conn.Close() }
}

func (m *Manager) installPolicyRoute() error {
	m.removePolicyRoute()
	// Refuse to overwrite a default route owned by another service.
	existing, err := exec.Command(m.cfg.IP, "route", "show", "table", strconv.Itoa(m.cfg.Table), "default").CombinedOutput()
	if err != nil {
		return fmt.Errorf("读取 HomeIP 路由表 %d 失败：%s", m.cfg.Table, strings.TrimSpace(string(existing)))
	}
	if strings.TrimSpace(string(existing)) != "" {
		return fmt.Errorf("策略路由表 %d 已有默认路由，拒绝覆盖：%s", m.cfg.Table, strings.TrimSpace(string(existing)))
	}
	if err := runIP(m.cfg, "route", "add", "default", "dev", m.cfg.TunName, "table", strconv.Itoa(m.cfg.Table)); err != nil {
		return fmt.Errorf("添加 table %d 默认路由：%w", m.cfg.Table, err)
	}
	if err := runIP(m.cfg, "rule", "add", "fwmark", strconv.Itoa(m.cfg.Mark), "table", strconv.Itoa(m.cfg.Table), "priority", strconv.Itoa(m.cfg.Priority)); err != nil {
		m.removePolicyRoute()
		return fmt.Errorf("添加 fwmark 策略规则：%w", err)
	}
	out, err := exec.Command(m.cfg.IP, "route", "get", "1.1.1.1", "mark", strconv.Itoa(m.cfg.Mark)).CombinedOutput()
	if err != nil || !strings.Contains(string(out), "dev "+m.cfg.TunName) {
		m.removePolicyRoute()
		return fmt.Errorf("fwmark 回读不指向 %s：%s", m.cfg.TunName, strings.TrimSpace(string(out)))
	}
	return nil
}

func (m *Manager) removePolicyRoute() {
	_ = exec.Command(m.cfg.IP, "rule", "del", "fwmark", strconv.Itoa(m.cfg.Mark), "table", strconv.Itoa(m.cfg.Table), "priority", strconv.Itoa(m.cfg.Priority)).Run()
	// Delete only the route installed by HomeIP; never flush other table entries.
	_ = exec.Command(m.cfg.IP, "route", "del", "default", "dev", m.cfg.TunName, "table", strconv.Itoa(m.cfg.Table)).Run()
}

func runIP(cfg Config, args ...string) error {
	out, err := exec.Command(cfg.IP, args...).CombinedOutput()
	if err != nil { return fmt.Errorf("ip %s: %s: %w", strings.Join(args, " "), strings.TrimSpace(string(out)), err) }
	return nil
}

func (m *Manager) startHomeProxySOCKS() error {
	ln, err := net.Listen("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(m.cfg.SocksPort)))
	if err != nil { return fmt.Errorf("HomeProxy SOCKS 端口监听失败：%w", err) }
	m.mu.Lock()
	m.socksListener = ln
	if m.socksConns == nil { m.socksConns = make(map[net.Conn]struct{}) }
	m.mu.Unlock()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil { return }
			m.mu.Lock()
			if m.socksListener != ln {
				m.mu.Unlock()
				_ = conn.Close()
				continue
			}
			m.socksConns[conn] = struct{}{}
			m.socksWG.Add(1)
			m.mu.Unlock()
			go func(client net.Conn) {
				defer m.socksWG.Done()
				defer client.Close()
				defer func() {
					m.mu.Lock()
					delete(m.socksConns, client)
					m.mu.Unlock()
				}()
				m.handleSOCKS(client)
			}(conn)
		}
	}()
	return nil
}

func (m *Manager) stopSOCKS() {
	m.mu.Lock()
	ln := m.socksListener
	m.socksListener = nil
	conns := make([]net.Conn, 0, len(m.socksConns))
	for conn := range m.socksConns { conns = append(conns, conn) }
	m.socksConns = make(map[net.Conn]struct{})
	m.mu.Unlock()
	if ln != nil { _ = ln.Close() }
	// Close active streams and UDP ASSOCIATE control channels before
	// removing the HomeIP policy route; wait until their upstream sockets
	// and UDP relays have also been closed.
	for _, conn := range conns { _ = conn.Close() }
	m.socksWG.Wait()
}

func (m *Manager) probeHomeIP(ctx context.Context) (string, error) {
	dial := func(ctx context.Context, network, address string) (net.Conn, error) {
		return socksDial(ctx, net.JoinHostPort("127.0.0.1", strconv.Itoa(m.cfg.SocksPort)), address)
	}
	transport := &http.Transport{DialContext: dial, TLSHandshakeTimeout: 8*time.Second}
	client := &http.Client{Transport: transport, Timeout: 12*time.Second}
	defer transport.CloseIdleConnections()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://api.ipify.org", nil)
	resp, err := client.Do(req)
	if err != nil { return "", err }
	defer resp.Body.Close()
	b, err := io.ReadAll(io.LimitReader(resp.Body, 128))
	if err != nil { return "", err }
	ip := strings.TrimSpace(string(b))
	if net.ParseIP(ip) == nil { return "", fmt.Errorf("出口响应不是 IP：%q", ip) }
	return ip, nil
}

func (m *Manager) stopTunnel() {
	m.stopSOCKS()
	m.stopForwarder()
	m.removePolicyRoute()
	m.mu.Lock()
	proc := m.openvpn
	m.openvpn = nil
	m.connected = false
	m.exitIP = ""
	m.current = Node{}
	m.mode = ""
	m.mu.Unlock()
	if proc != nil && proc.cmd != nil {
		_ = proc.cmd.Kill()
		select { case <-proc.done: case <-time.After(2*time.Second): }
	}
}

func tailFile(path string, lines int) string {
	text := readFile(path)
	all := strings.Split(strings.TrimSpace(text), "\n")
	if len(all) > lines { all = all[len(all)-lines:] }
	return strings.Join(all, " | ")
}

func markControl(mark int) func(string, string, syscall.RawConn) error {
	return func(_, _ string, raw syscall.RawConn) error {
		var sockErr error
		if err := raw.Control(func(fd uintptr) {
			sockErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, 36, mark) // Linux SO_MARK
		}); err != nil { return err }
		return sockErr
	}
}

func markedDialer(mark int) *net.Dialer {
	return &net.Dialer{Timeout: 10*time.Second, Control: markControl(mark)}
}

func (m *Manager) handleSOCKS(client net.Conn) {
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(30 * time.Second))
	header := make([]byte, 2)
	if _, err := io.ReadFull(client, header); err != nil || header[0] != 5 || header[1] == 0 {
		return
	}
	methods := make([]byte, int(header[1]))
	if _, err := io.ReadFull(client, methods); err != nil {
		return
	}
	noAuth := false
	for _, method := range methods {
		if method == 0 { noAuth = true; break }
	}
	if !noAuth {
		_, _ = client.Write([]byte{5, 255})
		return
	}
	if _, err := client.Write([]byte{5, 0}); err != nil { return }

	req := make([]byte, 4)
	if _, err := io.ReadFull(client, req); err != nil || req[0] != 5 || req[2] != 0 {
		return
	}
	switch req[1] {
	case 1:
		host, port, err := readSocksAddress(client, req[3])
		if err != nil { socksReply(client, 8); return }
		m.handleSOCKSConnect(client, host, port)
	case 3:
		// Consume the client's requested bind address; this implementation
		// binds the UDP relay on loopback because HomeProxy is local-only.
		if _, _, err := readSocksAddress(client, req[3]); err != nil {
			socksReply(client, 8)
			return
		}
		m.handleSOCKSUDP(client)
	default:
		socksReply(client, 7)
	}
}

func readSocksAddress(r io.Reader, atyp byte) (string, int, error) {
	var host string
	switch atyp {
	case 1:
		b := make([]byte, 4)
		if _, err := io.ReadFull(r, b); err != nil { return "", 0, err }
		host = net.IP(b).String()
	case 3:
		n := []byte{0}
		if _, err := io.ReadFull(r, n); err != nil { return "", 0, err }
		b := make([]byte, int(n[0]))
		if _, err := io.ReadFull(r, b); err != nil { return "", 0, err }
		host = string(b)
	case 4:
		b := make([]byte, 16)
		if _, err := io.ReadFull(r, b); err != nil { return "", 0, err }
		host = net.IP(b).String()
	default:
		return "", 0, errors.New("unknown SOCKS address type")
	}
	p := make([]byte, 2)
	if _, err := io.ReadFull(r, p); err != nil { return "", 0, err }
	port := int(p[0])<<8 | int(p[1])
	if port < 0 || port > 65535 { return "", 0, errors.New("invalid SOCKS port") }
	return host, port, nil
}

func socksReply(w io.Writer, code byte) {
	_, _ = w.Write([]byte{5, code, 0, 1, 0, 0, 0, 0, 0, 0})
}

func (m *Manager) handleSOCKSConnect(client net.Conn, host string, port int) {
	if port == 0 { socksReply(client, 8); return }
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	targetIP, err := m.resolveIPv4(ctx, host)
	if err != nil {
		socksReply(client, 4)
		return
	}
	upstream, err := markedDialer(m.cfg.Mark).DialContext(ctx, "tcp", net.JoinHostPort(targetIP.String(), strconv.Itoa(port)))
	if err != nil {
		socksReply(client, 5)
		return
	}
	defer upstream.Close()
	_ = client.SetDeadline(time.Time{})
	_, _ = client.Write([]byte{5, 0, 0, 1, 127, 0, 0, 1, 0, 0})
	bridge(client, upstream)
}

func (m *Manager) resolveIPv4(ctx context.Context, host string) (net.IP, error) {
	if ip := net.ParseIP(host); ip != nil {
		if ip.To4() == nil { return nil, errors.New("IPv6 destinations are not carried by the VPNGate IPv4 tunnel") }
		return ip.To4(), nil
	}
	resolver := &net.Resolver{
		PreferGo: true,
		StrictErrors: true,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return markedDialer(m.cfg.Mark).DialContext(ctx, network, "1.1.1.1:53")
		},
	}
	ips, err := resolver.LookupIP(ctx, "ip4", host)
	if err != nil || len(ips) == 0 {
		if err == nil { err = errors.New("no IPv4 address") }
		return nil, err
	}
	return ips[0].To4(), nil
}

// UDP ASSOCIATE is implemented so Hiddify Core's SOCKS outbound can carry
// QUIC/DNS datagrams as well as TCP. Every upstream UDP socket receives the
// same SO_MARK as TCP and therefore uses only the HomeIP policy table.
func (m *Manager) handleSOCKSUDP(control net.Conn) {
	relay, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil { socksReply(control, 1); return }
	defer relay.Close()
	addr := relay.LocalAddr().(*net.UDPAddr)
	reply := []byte{5, 0, 0, 1, 127, 0, 0, 1, byte(addr.Port >> 8), byte(addr.Port)}
	if _, err := control.Write(reply); err != nil { return }
	_ = control.SetDeadline(time.Time{})

	controlClosed := make(chan struct{})
	go func() {
		var b [1]byte
		_, _ = control.Read(b[:])
		close(controlClosed)
	}()

	peer, _ := control.RemoteAddr().(*net.TCPAddr)
	if peer == nil { return }
	peerIP := peer.IP
	type udpTarget struct { conn net.Conn; ip net.IP; port int }
	targets := make(map[string]udpTarget)
	defer func() {
		for _, t := range targets { _ = t.conn.Close() }
	}()

	buf := make([]byte, 65535)
	for {
		_ = relay.SetReadDeadline(time.Now().Add(1 * time.Second))
		n, source, err := relay.ReadFromUDP(buf)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				select { case <-controlClosed: return; default: continue }
			}
			return
		}
		if !source.IP.Equal(peerIP) || n < 10 || buf[0] != 0 || buf[1] != 0 || buf[2] != 0 {
			continue
		}
		host, port, payload, err := parseSocksUDP(buf[:n])
		if err != nil { continue }
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		ip, err := m.resolveIPv4(ctx, host)
		cancel()
		if err != nil { continue }
		key := net.JoinHostPort(ip.String(), strconv.Itoa(port))
		target, exists := targets[key]
		if !exists {
			conn, err := markedDialer(m.cfg.Mark).DialContext(context.Background(), "udp", key)
			if err != nil { continue }
			target = udpTarget{conn: conn, ip: ip, port: port}
			targets[key] = target
			go func(t udpTarget, destination *net.UDPAddr) {
				response := make([]byte, 65535)
				for {
					n, err := t.conn.Read(response)
					if err != nil { return }
					packet := make([]byte, 0, 10+n)
					packet = append(packet, 0, 0, 0, 1)
					packet = append(packet, t.ip.To4()...)
					packet = append(packet, byte(t.port>>8), byte(t.port))
					packet = append(packet, response[:n]...)
					_, _ = relay.WriteToUDP(packet, destination)
				}
			}(target, source)
		}
		_, _ = target.conn.Write(payload)
	}
}

func parseSocksUDP(packet []byte) (string, int, []byte, error) {
	if len(packet) < 4 || packet[0] != 0 || packet[1] != 0 || packet[2] != 0 {
		return "", 0, nil, errors.New("invalid SOCKS UDP header")
	}
	pos := 4
	var host string
	switch packet[3] {
	case 1:
		if len(packet) < pos+4+2 { return "", 0, nil, errors.New("truncated IPv4 address") }
		host = net.IP(packet[pos:pos+4]).String()
		pos += 4
	case 3:
		if len(packet) < pos+1 { return "", 0, nil, errors.New("truncated domain length") }
		n := int(packet[pos]); pos++
		if len(packet) < pos+n+2 { return "", 0, nil, errors.New("truncated domain address") }
		host = string(packet[pos:pos+n]); pos += n
	case 4:
		return "", 0, nil, errors.New("IPv6 is not routed through the IPv4-only VPNGate tunnel")
	default:
		return "", 0, nil, errors.New("unsupported SOCKS UDP address type")
	}
	port := int(packet[pos])<<8 | int(packet[pos+1])
	pos += 2
	if port == 0 { return "", 0, nil, errors.New("invalid UDP destination port") }
	return host, port, packet[pos:], nil
}

func bridge(a, b net.Conn) {
	done := make(chan struct{}, 2)
	go func() { _, _ = io.Copy(b, a); _ = b.Close(); done <- struct{}{} }()
	go func() { _, _ = io.Copy(a, b); _ = a.Close(); done <- struct{}{} }()
	<-done
}

func (m *Manager) stopAll() {
	m.mu.Lock()
	cancel := m.connectCancel
	m.connectCancel = nil
	m.mu.Unlock()
	if cancel != nil { cancel() }
	m.stopSessions()
	m.stopWarp()
	m.mu.Lock()
	m.warpReady = false
	m.connecting = false
	m.mu.Unlock()
}

func readFile(path string) string {
	b, _ := os.ReadFile(path)
	return string(b)
}
