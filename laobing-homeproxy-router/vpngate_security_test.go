package main

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

func TestVPNGateSourcesAreHTTPSOnly(t *testing.T) {
	if len(vpngateSources) == 0 {
		t.Fatal("VPNGate source list is empty")
	}
	for _, raw := range vpngateSources {
		u, err := url.Parse(raw)
		if err != nil {
			t.Errorf("invalid VPNGate source %q: %v", raw, err)
			continue
		}
		if u.Scheme != "https" {
			t.Errorf("VPNGate source must use HTTPS: %q", raw)
		}
	}
}

func TestNoHTTPSDowngrade(t *testing.T) {
	httpReq := &http.Request{URL: &url.URL{Scheme: "http"}}
	if err := noHTTPSDowngrade(httpReq, nil); err == nil || !strings.Contains(err.Error(), "HTTPS") {
		t.Fatalf("HTTP redirect should be rejected, got %v", err)
	}
	httpsReq := &http.Request{URL: &url.URL{Scheme: "https"}}
	if err := noHTTPSDowngrade(httpsReq, nil); err != nil {
		t.Fatalf("HTTPS redirect should be allowed, got %v", err)
	}
}
