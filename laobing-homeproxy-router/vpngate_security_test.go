package main

import (
	"net/http"
	"net/url"
	"strings"
	"testing"
)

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
