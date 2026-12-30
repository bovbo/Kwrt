package main

import (
	"fmt"
	"net/netip"
	"os/exec"
	"sort"
	"strings"
)

const homeProxyGroupID = "homeip_vpngate_group"

type homeProxyNode struct { id, ip, label string; port int }

func homeProxyNodeID(ip string) string {
	addr, err := netip.ParseAddr(ip)
	if err != nil || !addr.Is4() { return "" }
	return "homeip_vg_" + strings.ReplaceAll(addr.String(), ".", "_")
}

func uciRun(args ...string) (string, error) {
	full := append([]string{"-q"}, args...)
	out, err := exec.Command("uci", full...).CombinedOutput()
	if err != nil { return strings.TrimSpace(string(out)), fmt.Errorf("uci %s: %s: %w", strings.Join(args, " "), strings.TrimSpace(string(out)), err) }
	return strings.TrimSpace(string(out)), nil
}

func uciSet(path, value string) error { _, err := uciRun("set", path+"="+value); return err }
func uciDelete(path string) { _, _ = uciRun("delete", path) }
func uciDelList(path, value string) { _, _ = uciRun("del_list", path+"="+value) }
func uciAddList(path, value string) error { _, err := uciRun("add_list", path+"="+value); return err }

func (m *Manager) syncHomeProxyNodes() error {
	m.homeProxyMu.Lock()
	defer m.homeProxyMu.Unlock()

	m.mu.Lock()
	children := make(map[string]*Manager, len(m.sessions))
	for ip, child := range m.sessions { children[ip] = child }
	m.mu.Unlock()

	active := make([]homeProxyNode, 0, len(children))
	for ip, child := range children {
		child.mu.Lock()
		connected, port, node := child.connected, child.cfg.SocksPort, child.current
		child.mu.Unlock()
		if !connected || port < 1 || port > 65535 { continue }
		id := homeProxyNodeID(ip)
		if id == "" { continue }
		active = append(active, homeProxyNode{id:id, ip:ip, label:"HomeIP · "+strings.TrimSpace(node.CountryShort)+" · "+ip, port:port})
	}
	sort.Slice(active, func(i,j int) bool { return active[i].ip < active[j].ip })

	out, err := uciRun("show", "homeproxy")
	if err != nil { return fmt.Errorf("读取 HomeProxy UCI 配置失败：%w", err) }
	staleIDs := make(map[string]bool)
	for _, line := range strings.Split(out, "\n") {
		parts := strings.SplitN(strings.TrimSpace(line), "=", 2)
		if len(parts) != 2 || !strings.HasPrefix(parts[0], "homeproxy.") { continue }
		section := strings.TrimPrefix(parts[0], "homeproxy.")
		if strings.Contains(section, ".") { continue }
		if section == "homeip_free" || strings.HasPrefix(section, "homeip_vg_") { staleIDs[section] = true }
	}
	for id := range staleIDs {
		uciDelete("homeproxy."+id)
		uciDelList("homeproxy.config.main_urltest_nodes", id)
		uciDelList("homeproxy."+homeProxyGroupID+".urltest_nodes", id)
	}
	uciDelete("homeproxy."+homeProxyGroupID)

	for _, node := range active {
		if err := uciSet("homeproxy."+node.id, "node"); err != nil { return err }
		for key, value := range map[string]string{
			"type":"socks", "label":node.label, "address":"127.0.0.1",
			"port":fmt.Sprint(node.port), "socks_version":"5", "udp_over_tcp":"0",
		} {
			if err := uciSet("homeproxy."+node.id+"."+key, value); err != nil { return err }
		}
	}

	routingMode, _ := uciRun("get", "homeproxy.config.routing_mode")
	if len(active) > 0 && routingMode == "custom" {
		if err := uciSet("homeproxy."+homeProxyGroupID, "routing_node"); err != nil { return err }
		for key, value := range map[string]string{
			"label":"HomeIP · VPNGate 自动测速", "enabled":"1", "node":"urltest",
			"urltest_url":"https://www.gstatic.com/generate_204",
			"urltest_interval":"180", "urltest_tolerance":"50",
		} {
			if err := uciSet("homeproxy."+homeProxyGroupID+"."+key, value); err != nil { return err }
		}
		for _, node := range active {
			if err := uciAddList("homeproxy."+homeProxyGroupID+".urltest_nodes", node.id); err != nil { return err }
		}
	} else {
		// In normal routing modes HomeProxy exposes its main URLTest member
		// list. Preserve existing user nodes and append HomeIP members.
		for _, node := range active {
			uciDelList("homeproxy.config.main_urltest_nodes", node.id)
			if err := uciAddList("homeproxy.config.main_urltest_nodes", node.id); err != nil { return err }
		}
	}
	if _, err := uciRun("commit", "homeproxy"); err != nil { return fmt.Errorf("提交 HomeProxy 节点配置失败：%w", err) }
	return nil
}

func (m *Manager) cleanupHomeProxyNodes() error { return m.syncHomeProxyNodes() }
