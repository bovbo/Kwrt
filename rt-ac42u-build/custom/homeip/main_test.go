package main

import (
	"encoding/base64"
	"testing"
)

func TestProfileParser(t *testing.T) {
	text := "<ca>\n-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n</ca>\nremote 192.0.2.8 443 tcp-client\nproto tcp-client\ncipher AES-128-CBC\nauth SHA1\n"
	got, err := parseOpenVPNProfile(text)
	if err != nil {
		t.Fatal(err)
	}
	if got.Host != "192.0.2.8" || got.Port != 443 || got.Network != "tcp" || got.CA == "" {
		t.Fatalf("unexpected profile: %+v", got)
	}
}

func TestCSVParserAndPortPriority(t *testing.T) {
	profile := "<ca>\n-----BEGIN CERTIFICATE-----\nZmFrZQ==\n-----END CERTIFICATE-----\n</ca>\nremote 192.0.2.8 443 tcp-client\n"
	encoded := base64.StdEncoding.EncodeToString([]byte(profile))
	csvText := "*vpn_servers\n#HostName,IP,Score,Ping,Speed,CountryLong,CountryShort,NumVpnSessions,Uptime,TotalUsers,TotalTraffic,LogType,Operator,Message,OpenVPN_ConfigData_Base64\n" +
		"one,192.0.2.8,100,10,1000,Test,US,1,0,0,0,0,Test,\"quoted, message\"," + encoded + "\n*\n"
	nodes, err := parseVPNGateCSV(csvText)
	if err != nil {
		t.Fatal(err)
	}
	if len(nodes) != 1 || nodes[0].Port != 443 || nodes[0].Network != "tcp" {
		t.Fatalf("unexpected nodes: %+v", nodes)
	}
}

func TestRejectExternalCA(t *testing.T) {
	if _, err := parseOpenVPNProfile("remote 192.0.2.8 1194\nca ca.crt\n"); err == nil {
		t.Fatal("external CA path must be rejected")
	}
}

func TestRejectExternalWrapKey(t *testing.T) {
	if _, err := parseOpenVPNProfile("<ca>\nX\n</ca>\nremote 192.0.2.8 1194\ntls-auth ta.key 1\n"); err == nil {
		t.Fatal("external control-wrap key must be rejected")
	}
}
