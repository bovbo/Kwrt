package main

import (
	"context"
	"encoding/base64"
	"net"
	"strings"
	"testing"
	"time"
)

func TestParseVPNGateCSVAndNodeFilter(t *testing.T) {
	config := "client\nproto tcp\nremote 198.51.100.10 443\n<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</ca>\n"
	encoded := base64.StdEncoding.EncodeToString([]byte(config))
	csv := "#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions, uptime, totalUsers, totalTraffic, logType, operator, message, OpenVPN_ConfigData_Base64\n" +
		"Tokyo,198.51.100.10,900,20,1000000,Japan,JP,10,1,2,3,4,5,ok," + encoded + "\n"
	nodes, err := parseVPNGateCSV(csv)
	if err != nil { t.Fatal(err) }
	if len(nodes) != 1 || nodes[0].Port != 443 || !nodes[0].TCP { t.Fatalf("unexpected node: %#v", nodes) }
}

func TestParseVPNGateCSVRejectsUDP(t *testing.T) {
	udp := base64.StdEncoding.EncodeToString([]byte("client\nproto udp\nremote 198.51.100.11 1194\n"))
	csv := "#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions, uptime, totalUsers, totalTraffic, logType, operator, message, OpenVPN_ConfigData_Base64\n" +
		"UDP,198.51.100.11,900,20,1000000,Japan,JP,10,1,2,3,4,5,ok," + udp + "\n"
	if _, err := parseVPNGateCSV(csv); err == nil { t.Fatal("expected no eligible nodes") }
}

func TestVPNGateSourcesAreHTTPSOnly(t *testing.T) {
	for _, source := range vpnGateSources {
		if !strings.HasPrefix(source, "https://") {
			t.Fatalf("insecure VPNGate source is present: %s", source)
		}
	}
}

func TestFetchNodesRejectsDirectTransport(t *testing.T) {
	m := NewManager(Config{StateDir: t.TempDir()})
	if _, _, err := m.fetchNodesWithTransport(context.Background(), true, nil); err == nil {
		t.Fatal("expected direct node-source transport to be rejected")
	}
}

func TestOrderNodesSelectedAndSpread(t *testing.T) {
	nodes := []Node{
		{IP:"198.51.100.1", Port:443, Score:100},
		{IP:"198.51.100.2", Port:443, Score:99},
		{IP:"198.51.101.1", Port:443, Score:90},
		{IP:"198.51.102.1", Port:1194, Score:80},
	}
	ordered, found := orderNodes(nodes, "198.51.100.2", "")
	if !found || ordered[0].IP != "198.51.100.2" { t.Fatalf("selected node not first: %#v", ordered) }
	if len(ordered) != len(nodes) { t.Fatalf("node count changed: %d", len(ordered)) }
}

func TestBuildOpenVPNConfigUsesAllowlist(t *testing.T) {
	input := "client\nproto tcp\nremote 198.51.100.2 443\nredirect-gateway def1\nroute 0.0.0.0 0.0.0.0\n" +
		"plugin /tmp/evil.so\nconfig /tmp/evil.conf\nscript-security 2\nup /tmp/evil.sh\n" +
		"remote-cert-tls server\ncipher AES-128-CBC\nauth SHA1\n" +
		"<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</ca>\n"
	out, err := buildOpenVPNConfig(input, "127.0.0.1", 24000, "/var/run/homeip/auth.txt", "hip0")
	if err != nil { t.Fatal(err) }
	for _, forbidden := range []string{"redirect-gateway def1", "route 0.0.0.0", "plugin ", "config /tmp", "script-security", "up /tmp", "remote 198.51.100.2"} {
		if strings.Contains(out, forbidden) { t.Fatalf("config retained forbidden directive %q: %s", forbidden, out) }
	}
	for _, wanted := range []string{"dev hip0", "remote 127.0.0.1 24000 tcp-client", "route-nopull", "auth-user-pass /var/run/homeip/auth.txt", "cipher AES-128-CBC", "auth SHA1", "<ca>"} {
		if !strings.Contains(out, wanted) { t.Fatalf("config missing %q: %s", wanted, out) }
	}
}

func TestBuildOpenVPNConfigRejectsUnknownInlineBlock(t *testing.T) {
	input := "client\nproto tcp\nremote 198.51.100.2 443\n<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</ca>\n<tls-crypt>\nEVIL\n</tls-crypt>\n"
	if _, err := buildOpenVPNConfig(input, "127.0.0.1", 24000, "/tmp/auth", "hip0"); err == nil {
		t.Fatal("expected non-whitelisted inline block to be rejected")
	}
}

func TestBuildOpenVPNConfigRejectsMalformedCA(t *testing.T) {
	input := "client\nproto tcp\nremote 198.51.100.2 443\n<ca>\nnot a certificate\n</ca>\n"
	if _, err := buildOpenVPNConfig(input, "127.0.0.1", 24000, "/tmp/auth", "hip0"); err == nil {
		t.Fatal("expected invalid CA PEM to be rejected")
	}
}

func TestStopSOCKSClosesAcceptedConnections(t *testing.T) {
	m := NewManager(Config{SocksPort: 0})
	if err := m.startHomeProxySOCKS(); err != nil { t.Fatal(err) }
	m.mu.Lock()
	addr := m.socksListener.Addr().String()
	m.mu.Unlock()
	client, err := net.DialTimeout("tcp", addr, time.Second)
	if err != nil { t.Fatal(err) }
	defer client.Close()
	deadline := time.Now().Add(time.Second)
	for {
		m.mu.Lock()
		accepted := len(m.socksConns)
		m.mu.Unlock()
		if accepted > 0 { break }
		if time.Now().After(deadline) { t.Fatal("SOCKS connection was not accepted") }
		time.Sleep(5 * time.Millisecond)
	}
	m.stopSOCKS()
	_ = client.SetReadDeadline(time.Now().Add(time.Second))
	var b [1]byte
	if _, err := client.Read(b[:]); err == nil {
		t.Fatal("accepted SOCKS connection remained open after stopSOCKS")
	}
}

func TestStatusReportsOnlyConnectedTunnelsAsConnected(t *testing.T) {
	parent := NewManager(Config{SocksPort: 10888, MaxTunnels: 3})
	child := NewManager(Config{SocksPort: 10888})
	child.current = Node{IP: "198.51.100.10"}
	parent.sessions["198.51.100.10"] = child
	status := parent.status()
	if status["connected"] != false || status["state"] != "connecting" {
		t.Fatalf("connecting tunnel must not be reported connected: %#v", status)
	}
	child.connected = true
	child.exitIP = "198.51.100.20"
	status = parent.status()
	if status["connected"] != true || status["state"] != "connected" {
		t.Fatalf("connected tunnel not reflected in status: %#v", status)
	}
}

func TestTunnelConfigSlotsAreIsolated(t *testing.T) {
	base := Config{RunDir:"/var/run/homeip", Table:4242, Mark:4242, Priority:1060, SocksPort:10888}
	seenTun, seenTable, seenMark, seenPriority, seenPort := map[string]bool{}, map[int]bool{}, map[int]bool{}, map[int]bool{}, map[int]bool{}
	for slot:=0; slot<maxHomeIPTunnels; slot++ {
		ip := "198.51.100." + string(rune('1'+slot))
		cfg, err := tunnelConfigForSlot(base, slot, ip)
		if err != nil { t.Fatal(err) }
		if seenTun[cfg.TunName] || seenTable[cfg.Table] || seenMark[cfg.Mark] || seenPriority[cfg.Priority] || seenPort[cfg.SocksPort] {
			t.Fatalf("slot %d reuses another tunnel resource: %#v", slot, cfg)
		}
		seenTun[cfg.TunName]=true; seenTable[cfg.Table]=true; seenMark[cfg.Mark]=true
		seenPriority[cfg.Priority]=true; seenPort[cfg.SocksPort]=true
	}
	if _,err:=tunnelConfigForSlot(base,maxHomeIPTunnels,"198.51.100.20"); err==nil { t.Fatal("slot above configured maximum must be rejected") }
}

func TestHomeProxyNodeIDUsesStableIPv4Identity(t *testing.T) {
	if got:=homeProxyNodeID("198.51.100.23"); got!="homeip_vg_198_51_100_23" { t.Fatalf("unexpected node section id: %s", got) }
	if got:=homeProxyNodeID("2001:db8::1"); got!="" { t.Fatalf("IPv6 node IP must not be accepted: %s", got) }
}

func TestParseSocksUDPAndZeroBindPort(t *testing.T) {
	packet := []byte{0, 0, 0, 1, 198, 51, 100, 5, 0x01, 0xbb, 1, 2, 3}
	host, port, payload, err := parseSocksUDP(packet)
	if err != nil { t.Fatal(err) }
	if host != "198.51.100.5" || port != 443 || string(payload) != string([]byte{1, 2, 3}) {
		t.Fatalf("unexpected SOCKS UDP packet: %s %d %v", host, port, payload)
	}
	if _, _, _, err := parseSocksUDP([]byte{0, 0, 1, 1}); err == nil {
		t.Fatal("fragmented SOCKS UDP packet must be rejected")
	}
	bindHost, bindPort, err := readSocksAddress(strings.NewReader(string([]byte{127, 0, 0, 1, 0, 0})), 1)
	if err != nil { t.Fatal(err) }
	if bindHost != "127.0.0.1" || bindPort != 0 {
		t.Fatalf("UDP ASSOCIATE zero bind port must be accepted: %s:%d", bindHost, bindPort)
	}
}
