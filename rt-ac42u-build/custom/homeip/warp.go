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
	"time"
)

func (m *Manager) startWarp(ctx context.Context) error {
	m.warpMu.Lock()
	defer m.warpMu.Unlock()

	m.mu.Lock()
	existing := m.usque
	m.mu.Unlock()
	if existing != nil {
		if err := m.probeWarp(ctx); err == nil { return nil }
	}
	if _, err := os.Stat(m.cfg.Usque); err != nil { return errors.New("usque ARMv7 内核未安装") }
	configPath := filepath.Join(m.cfg.StateDir, "warp.json")
	if _, err := os.Stat(configPath); err != nil {
		m.note("首次使用，注册 Cloudflare WARP 设备（需要接受 Cloudflare 使用条款）")
		cmd := exec.CommandContext(ctx, m.cfg.Usque, "--config", configPath, "register", "-n", "homeip-router", "--accept-tos")
		out, err := cmd.CombinedOutput()
		if err != nil { return fmt.Errorf("WARP 注册失败：%v：%s", err, tailText(string(out), 12)) }
		if _, err := os.Stat(configPath); err != nil { return errors.New("WARP 注册完成但没有生成 warp.json") }
	}
	m.stopWarp()
	args := []string{
		"--config", configPath, "socks", "-b", "127.0.0.1",
		"-p", strconv.Itoa(m.cfg.WarpPort),
		"--http2", "--sni-address", "engage.cloudflareclient.com",
		"--no-tunnel-ipv6", "--always-reconnect", "-k", "10s",
		"-d", "9.9.9.9", "-d", "149.112.112.112",
	}
	cmd := exec.Command(m.cfg.Usque, args...)
	logPath := filepath.Join(m.cfg.RunDir, "usque.log")
	f, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0600)
	if err != nil { return err }
	cmd.Stdout, cmd.Stderr = f, f
	if err := cmd.Start(); err != nil { _ = f.Close(); return err }
	_ = f.Close()
	done := make(chan error, 1)
	go func() { done <- cmd.Wait(); close(done) }()
	m.mu.Lock()
	m.usque = &managedProcess{cmd: cmd.Process, done: done}
	m.mu.Unlock()

	deadline := time.Now().Add(20*time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			_ = cmd.Process.Kill()
			<-done
			return ctx.Err()
		case err := <-done:
			m.mu.Lock(); m.usque = nil; m.mu.Unlock()
			return fmt.Errorf("usque 进程提前退出：%v：%s", err, tailFile(logPath, 12))
		default:
		}
		if portOpen(m.cfg.WarpPort) {
			if err := m.probeWarp(ctx); err == nil { return nil }
		}
		time.Sleep(500*time.Millisecond)
	}
	m.stopWarp()
	return fmt.Errorf("WARP 20 秒内未通过 warp=on/plus 验活：%s", tailFile(logPath, 12))
}

func (m *Manager) probeWarp(ctx context.Context) error {
	dial := func(ctx context.Context, network, address string) (net.Conn, error) {
		return socksDial(ctx, net.JoinHostPort("127.0.0.1", strconv.Itoa(m.cfg.WarpPort)), address)
	}
	transport := &http.Transport{DialContext: dial, TLSHandshakeTimeout: 8*time.Second}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 8*time.Second}
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, "https://www.cloudflare.com/cdn-cgi/trace", nil)
	resp, err := client.Do(req)
	if err != nil { return err }
	defer resp.Body.Close()
	buf, readErr := io.ReadAll(io.LimitReader(resp.Body, 8192))
	if readErr != nil { return readErr }
	trace := string(buf)
	if !strings.Contains(trace, "warp=on") && !strings.Contains(trace, "warp=plus") {
		return fmt.Errorf("Cloudflare trace 未确认 WARP：%s", tailText(trace, 3))
	}
	return nil
}

func (m *Manager) stopWarp() {
	m.mu.Lock()
	proc := m.usque
	m.usque = nil
	m.mu.Unlock()
	if proc != nil && proc.cmd != nil {
		_ = proc.cmd.Kill()
		select { case <-proc.done: case <-time.After(2*time.Second): }
	}
}

func portOpen(port int) bool {
	conn, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", strconv.Itoa(port)), 350*time.Millisecond)
	if err != nil { return false }
	_ = conn.Close()
	return true
}

func socksDial(ctx context.Context, proxyAddr, targetAddr string) (net.Conn, error) {
	d := net.Dialer{Timeout: 8*time.Second}
	conn, err := d.DialContext(ctx, "tcp", proxyAddr)
	if err != nil { return nil, err }
	fail := func(e error) (net.Conn, error) { _ = conn.Close(); return nil, e }
	_ = conn.SetDeadline(time.Now().Add(10*time.Second))
	if _, err = conn.Write([]byte{5, 1, 0}); err != nil { return fail(err) }
	reply := make([]byte, 2)
	if _, err = io.ReadFull(conn, reply); err != nil { return fail(err) }
	if reply[0] != 5 || reply[1] != 0 { return fail(errors.New("SOCKS5 上游不支持无认证")) }
	host, portText, err := net.SplitHostPort(targetAddr)
	if err != nil { return fail(err) }
	port, err := strconv.Atoi(portText)
	if err != nil || port < 1 || port > 65535 { return fail(errors.New("SOCKS5 目标端口无效")) }
	request := []byte{5, 1, 0}
	if ip := net.ParseIP(host); ip != nil && ip.To4() != nil {
		request = append(request, 1)
		request = append(request, ip.To4()...)
	} else {
		if len(host) > 255 { return fail(errors.New("SOCKS5 目标域名过长")) }
		request = append(request, 3, byte(len(host)))
		request = append(request, []byte(host)...)
	}
	request = append(request, byte(port>>8), byte(port))
	if _, err = conn.Write(request); err != nil { return fail(err) }
	header := make([]byte, 4)
	if _, err = io.ReadFull(conn, header); err != nil { return fail(err) }
	if header[0] != 5 || header[1] != 0 { return fail(fmt.Errorf("SOCKS5 CONNECT 失败，状态码 %d", header[1])) }
	switch header[3] {
	case 1:
		_, err = io.ReadFull(conn, make([]byte, 4+2))
	case 3:
		n := []byte{0}; if _, err = io.ReadFull(conn, n); err == nil { _, err = io.ReadFull(conn, make([]byte, int(n[0])+2)) }
	case 4:
		_, err = io.ReadFull(conn, make([]byte, 16+2))
	default:
		err = errors.New("SOCKS5 返回未知地址类型")
	}
	if err != nil { return fail(err) }
	_ = conn.SetDeadline(time.Time{})
	return conn, nil
}

func tailText(s string, n int) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	if len(lines) > n { lines = lines[len(lines)-n:] }
	return strings.Join(lines, " | ")
}
