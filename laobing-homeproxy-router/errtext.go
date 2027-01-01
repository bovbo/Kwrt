package main

import "strings"

// shortErrCN 把底层英文网络/HTTP 报错压成短中文，供页面失败原因与状态显示；
// 专有名词（HTTP、DNS、SOCKS5、HomeProxy 等）保留英文。已经是中文的报错原样保留。
func shortErrCN(err error) string {
	if err == nil {
		return ""
	}
	return shortErrText(err.Error())
}

func shortErrText(s string) string {
	t := strings.TrimSpace(s)
	if t == "" {
		return ""
	}
	// 已经是中文的报错原样保留（即使混有英文关键词/状态码）。
	if hasCN(t) {
		return t
	}
	l := strings.ToLower(t)
	switch {
	case strings.Contains(l, "deadline exceeded") || strings.Contains(l, "timeout"):
		return "超时"
	case strings.Contains(l, "connection refused"):
		return "连接被拒绝"
	case strings.Contains(l, "connection reset") || strings.Contains(l, "reset by peer"):
		return "连接被重置"
	case strings.Contains(l, "eof") || strings.Contains(l, "broken pipe"):
		return "连接被断开"
	case strings.Contains(l, "no such host") || strings.Contains(l, "server misbehaving"):
		return "域名解析失败"
	case strings.Contains(l, "network is unreachable") || strings.Contains(l, "no route to host"):
		return "网络不可达"
	case strings.Contains(l, "x509") || strings.Contains(l, "certificate"):
		return "证书校验失败"
	case isAuthErrorString(t):
		return "认证失败"
	case strings.Contains(l, "http 404") || strings.Contains(l, "not found") || strings.Contains(l, "not exist"):
		return "接口不认识该节点"
	case strings.Contains(l, "http 503"):
		return "节点未就绪"
	case strings.Contains(l, "http 5"):
		return "节点服务异常"
	case strings.Contains(l, "http 4"):
		return "请求被拒绝"
	}
	// 剩下的英文底层报错不整段外露，统一压成短中文。
	return "连接异常"
}

func hasCN(s string) bool {
	for _, r := range s {
		if r >= 0x4e00 && r <= 0x9fff {
			return true
		}
	}
	return false
}
