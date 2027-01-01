package main

import (
	"crypto/tls"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// 面板出口切换（VPS 配对功能，可选）：与 Windows 版同一接口
// GET <base>/app/<token>/exit-nodes  POST <base>/app/<token>/switch {"country":"JP"}
// 没有 VPS、不填 pairing_url 时不会用到这些代码路径。
func panelHTTP(method, url, body string) ([]byte, error) {
	do := func(insecure bool) ([]byte, error) {
		var rd io.Reader
		if body != "" {
			rd = strings.NewReader(body)
		}
		req, err := http.NewRequest(method, url, rd)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "LaobingHomeIP-Router/"+version)
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		tr := &http.Transport{Proxy: nil}
		if insecure {
			tr.TLSClientConfig = &tls.Config{InsecureSkipVerify: true}
		}
		client := &http.Client{Timeout: 20 * time.Second, Transport: tr}
		resp, err := client.Do(req)
		if err != nil {
			return nil, err
		}
		defer resp.Body.Close()
		b, _ := io.ReadAll(resp.Body)
		if resp.StatusCode >= 400 {
			return nil, fmt.Errorf("HTTP %d %s", resp.StatusCode, strings.TrimSpace(string(b)))
		}
		return b, nil
	}
	b, err := do(false)
	if err != nil {
		return do(true)
	}
	return b, nil
}

func fetchExitNodes(pairURL string) (map[string]any, error) {
	base, token, ok := panelBaseToken(pairURL)
	if !ok {
		return nil, fmt.Errorf("不是自家面板配对短链（形如 https://host/s/<token>）")
	}
	b, err := panelHTTP("GET", base+"/app/"+token+"/exit-nodes", "")
	if err != nil {
		return nil, fmt.Errorf("出口清单拉取失败：%s", shortErrCN(err))
	}
	var d map[string]any
	if json.Unmarshal(b, &d) != nil {
		return nil, fmt.Errorf("面板返回看不懂")
	}
	return d, nil
}

func switchExit(pairURL, country, nodeID string) (map[string]any, error) {
	base, token, ok := panelBaseToken(pairURL)
	if !ok {
		return nil, fmt.Errorf("不是自家面板配对短链（形如 https://host/s/<token>）")
	}
	payload := map[string]string{}
	if nodeID != "" {
		payload["node_id"] = nodeID
	} else {
		payload["country"] = country
	}
	raw, _ := json.Marshal(payload)
	b, err := panelHTTP("POST", base+"/app/"+token+"/switch", string(raw))
	if err != nil {
		return nil, fmt.Errorf("切换请求失败：%s", shortErrCN(err))
	}
	var d map[string]any
	if json.Unmarshal(b, &d) != nil || d == nil {
		d = map[string]any{}
	}
	return d, nil
}
