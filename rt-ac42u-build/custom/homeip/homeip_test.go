package main

import (
	"encoding/base64"
	"strings"
	"testing"
)

func TestParseVPNGateCSVAndNodeFilter(t *testing.T) {
	config := "client\nproto tcp\nremote 198.51.100.10 443\n<ca>\nMIIB\n</ca>\n"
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

func TestBuildOpenVPNConfigNeverInstallsDefaultRoute(t *testing.T) {
	input := "client\nproto tcp\nremote 198.51.100.2 443\nredirect-gateway def1\nroute 0.0.0.0 0.0.0.0\n<ca>\nABC\n</ca>\n"
	out, err := buildOpenVPNConfig(input, "127.0.0.1", 24000, "/var/run/homeip/auth.txt")
	if err != nil { t.Fatal(err) }
	for _, forbidden := range []string{"redirect-gateway def1", "route 0.0.0.0", "remote 198.51.100.2"} {
		if strings.Contains(out, forbidden) { t.Fatalf("config retained forbidden directive %q: %s", forbidden, out) }
	}
	for _, wanted := range []string{"dev hip0", "remote 127.0.0.1 24000 tcp-client", "route-nopull", "auth-user-pass /var/run/homeip/auth.txt", "<ca>"} {
		if !strings.Contains(out, wanted) { t.Fatalf("config missing %q: %s", wanted, out) }
	}
}

func TestParseSocksUDPAndZeroBindPort(t *testing.T) {
	packet := []byte{0, 0, 0, 1, 198, 51, 100, 5, 0x01, 0xbb, 1, 2, 3}
	host, port, payload, err := parseSocksUDP(packet)
	if err != nil {
		t.Fatal(err)
	}
	if host != "198.51.100.5" || port != 443 || string(payload) != string([]byte{1, 2, 3}) {
		t.Fatalf("unexpected UDP packet: %s %d %v", host, port, payload)
	}
	if _, _, _, err := parseSocksUDP([]byte{0, 0, 1, 1}); err == nil {
		t.Fatal("fragmented SOCKS UDP packet must be rejected")
	}

	bindHost, bindPort, err := readSocksAddress(strings.NewReader(string([]byte{127, 0, 0, 1, 0, 0})), 1)
	if err != nil {
		t.Fatal(err)
	}
	if bindHost != "127.0.0.1" || bindPort != 0 {
		t.Fatalf("UDP ASSOCIATE zero bind port must be accepted: %s:%d", bindHost, bindPort)
	}
}
