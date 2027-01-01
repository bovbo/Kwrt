package main

import (
	"errors"
	"strings"
	"testing"
)

func TestShortErrCN(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"Get \"https://x\": context deadline exceeded", "超时"},
		{"dial tcp 127.0.0.1:9097: connect: connection refused", "连接被拒绝"},
		{"read tcp: connection reset by peer", "连接被重置"},
		{"unexpected EOF", "连接被断开"},
		{"lookup example.com: no such host", "域名解析失败"},
		{"connect: network is unreachable", "网络不可达"},
		{"HTTP 503 service unavailable", "节点未就绪"},
		{"HTTP 404 not found", "接口不认识该节点"},
		{"some unknown english failure", "连接异常"},
		{"验活失败：超时", "验活失败：超时"},
	}
	for _, c := range cases {
		got := shortErrCN(errors.New(c.in))
		if got != c.want {
			t.Errorf("shortErrCN(%q) = %q, want %q", c.in, got, c.want)
		}
	}
	if got := shortErrCN(nil); got != "" {
		t.Errorf("shortErrCN(nil) = %q, want empty", got)
	}
}

func TestCheckLabel(t *testing.T) {
	for _, name := range []string{"node_select", "tcp_exit", "udp_exit", "ipv6_exit", "cn_direct_route", "firewall_homeproxy"} {
		if strings.TrimSpace(checkLabel(name)) == "" || checkLabel(name) == name {
			t.Errorf("checkLabel(%q) should return a Chinese label, got %q", name, checkLabel(name))
		}
	}
}
