package main

import (
	"strings"
	"unicode"
)

// WARP 导入节点分类（lee 定版 2027-01-01）：
// 「CN 的 WARP 当前置，不是 CN 的 WARP 可以直连」。
// noon 等订阅全是 WARP 节点，CN 出口（如 104.28.230.173、loc=CN、warp=on）
// 是 Cloudflare 机房出口，不是家宽，绝不能进家宽出口组冒充家宽。
//
// 分类口径：
//   - CN WARP：role=front，只作 VPNGate 家宽前置候选，不进 homeip-auto-out /
//     homeip-out 出口组，不写 HomeProxy 主节点段，不能切成主节点。
//   - 非 CN WARP：role=exit，可直连当出口节点保留，标注 WARP 直连出口
//     （机房出口，如实标注，不冒充住宅家宽）。
//   - 国家判不出：role=unknown，标注国家未知，同样不进自动出口组
//     （未知不等于非 CN，不能假装；手动切主节点仍可，出口真伪由 verify 判）。
//
// 实现：CN/未知 WARP 的 tag 用 homeip-warp- 前缀，generate_client.uc 的
// homeip_merge 本就排除该前缀进出口组（内置 WARP 前置同一规则），不用改生成器逻辑。

const (
	warpRoleFront   = "front"   // CN WARP：只作前置
	warpRoleExit    = "exit"    // 非 CN WARP：可直连出口
	warpRoleUnknown = "unknown" // WARP 国家未知：不进自动组
)

// isWarpType 判断端点类型是否 WARP 类隧道（WG/MASQUE/AmneziaWG 等）。
// OpenVPN 落地不是 WARP；普通 outbound（vless 等）也不是。
func isWarpType(t string) bool {
	switch strings.ToLower(strings.TrimSpace(t)) {
	case "wireguard", "warp", "masque", "masque-client", "awg", "amneziawg":
		return true
	}
	return false
}

// classifyWarpNode 对导入节点做 WARP 分类。非 WARP 类返回 isWarp=false。
// 国家判定只用节点名/colo/服务器名里明示的信息（纯净度源没有国家字段），
// 判不出就是未知，不猜、不假装。
func classifyWarpNode(label, server string, obj map[string]any) (isWarp bool, country, role string) {
	t, _ := obj["type"].(string)
	if !isWarpType(t) {
		return false, "", ""
	}
	country = countryFromLabel(label)
	if country == "" {
		country = countryFromLabel(server)
	}
	if country == "" {
		// 扫对象里明示字段（name/colo/loc/region/country/server 等嵌套字符串）
		country = countryFromObj(obj)
	}
	switch {
	case country == "CN":
		role = warpRoleFront
	case country != "":
		role = warpRoleExit
	default:
		role = warpRoleUnknown
	}
	return true, country, role
}

// warpRoleLabel 给节点名加的如实标注后缀。
func warpRoleLabel(country, role string) string {
	switch role {
	case warpRoleFront:
		return "（CN WARP·只作前置）"
	case warpRoleExit:
		return "（" + country + " WARP·直连出口）"
	case warpRoleUnknown:
		return "（WARP·国家未知，未进自动组）"
	}
	return ""
}

// isExitCandidate 判断节点能否进出口候选（verify/测速/自动切换）：
// CN WARP 前置与国家未知 WARP 都不在 homeip-out 组里，不能选。
func isExitCandidate(n NodeMeta) bool {
	return n.Role != warpRoleFront && n.Role != warpRoleUnknown
}

// 内置 WARP 前置 tag（buildFreeNodesSelect 用 names.make("warp","front") 生成，
// 重名时带 -2/-3 后缀）。导入 CN 前置 tag 是 homeip-warp-cnfront-*，
// 不能与内置前置混淆：warp_detour 只作用于内置前置。
func isBuiltinWarpFrontTag(tag string) bool {
	if tag == "homeip-warp-front" {
		return true
	}
	rest, ok := strings.CutPrefix(tag, "homeip-warp-front-")
	if !ok || rest == "" {
		return false
	}
	for _, r := range rest {
		if r < '0' || r > '9' {
			return false
		}
	}
	return true
}

var countryNamesCN = []struct {
	name string
	code string
}{
	{"中国大陆", "CN"}, {"中国", "CN"}, {"大陆", "CN"},
	{"香港", "HK"}, {"台湾", "TW"}, {"日本", "JP"}, {"韩国", "KR"},
	{"新加坡", "SG"}, {"美国", "US"}, {"加拿大", "CA"}, {"英国", "GB"},
	{"德国", "DE"}, {"法国", "FR"}, {"荷兰", "NL"}, {"澳大利亚", "AU"},
	{"澳洲", "AU"}, {"新西兰", "NZ"}, {"越南", "VN"}, {"泰国", "TH"},
	{"马来西亚", "MY"}, {"印度尼西亚", "ID"}, {"印尼", "ID"},
	{"菲律宾", "PH"}, {"印度", "IN"}, {"罗马尼亚", "RO"}, {"俄罗斯", "RU"},
	{"芬兰", "FI"}, {"瑞典", "SE"}, {"瑞士", "CH"}, {"西班牙", "ES"},
	{"意大利", "IT"}, {"波兰", "PL"}, {"土耳其", "TR"}, {"巴西", "BR"},
	{"墨西哥", "MX"}, {"阿根廷", "AR"}, {"智利", "CL"}, {"南非", "ZA"},
	{"阿联酋", "AE"}, {"以色列", "IL"}, {"乌克兰", "UA"}, {"捷克", "CZ"},
	{"奥地利", "AT"}, {"比利时", "BE"}, {"丹麦", "DK"}, {"挪威", "NO"},
	{"爱尔兰", "IE"}, {"葡萄牙", "PT"}, {"希腊", "GR"}, {"匈牙利", "HU"},
}

// 常见国家代码（节点名里的 JP/KR/US 等 token）。
var countryCodes = map[string]bool{
	"CN": true, "HK": true, "TW": true, "JP": true, "KR": true, "SG": true,
	"US": true, "CA": true, "GB": true, "UK": true, "DE": true, "FR": true,
	"NL": true, "AU": true, "NZ": true, "VN": true, "TH": true, "MY": true,
	"ID": true, "PH": true, "IN": true, "RO": true, "RU": true, "FI": true,
	"SE": true, "CH": true, "ES": true, "IT": true, "PL": true, "TR": true,
	"BR": true, "MX": true, "AR": true, "CL": true, "ZA": true, "AE": true,
	"IL": true, "UA": true, "CZ": true, "AT": true, "BE": true, "DK": true,
	"NO": true, "IE": true, "PT": true, "GR": true, "HU": true, "MO": true,
}

// Cloudflare colo 代码 → 国家（节点名/服务器名里明示 colo 时用）。
var coloCountry = map[string]string{
	"PVG": "CN", "PEK": "CN", "CAN": "CN", "SZX": "CN", "CTU": "CN",
	"HGH": "CN", "NKG": "CN", "XIY": "CN", "CKG": "CN", "WUH": "CN",
	"HKG": "HK", "TPE": "TW", "NRT": "JP", "KIX": "JP", "ICN": "KR",
	"SIN": "SG", "BKK": "TH", "KUL": "MY", "CGK": "ID", "MNL": "PH",
	"HAN": "VN", "SGN": "VN", "DEL": "IN", "BOM": "IN", "SYD": "AU",
	"MEL": "AU", "AKL": "NZ", "LHR": "GB", "FRA": "DE", "CDG": "FR",
	"AMS": "NL", "ZRH": "CH", "ARN": "SE", "HEL": "FI", "MAD": "ES",
	"MXP": "IT", "WAW": "PL", "OTP": "RO", "IST": "TR", "DXB": "AE",
	"LAX": "US", "SJC": "US", "SEA": "US", "ORD": "US", "DFW": "US",
	"IAD": "US", "EWR": "US", "MIA": "US", "ATL": "US", "DEN": "US",
	"PHX": "US", "YYZ": "CA", "YVR": "CA", "GRU": "BR", "MEX": "MX",
	"TSN": "CN", "DLC": "CN", "TAO": "CN", "CSX": "CN", "KMG": "CN",
	"FOC": "CN", "XMN": "CN", "SHE": "CN", "HRB": "CN", "URC": "CN",
	"KHH": "TW", "PUS": "KR", "NGO": "JP", "FUK": "JP", "CTS": "JP",
	"PEN": "MY", "DPS": "ID", "CEB": "PH", "DAD": "VN", "PNH": "KH",
	"RGN": "MM", "DAC": "BD", "CMB": "LK", "KTM": "NP", "PER": "AU",
	"BNE": "AU", "WLG": "NZ", "MAN": "GB", "DUB": "IE", "BRU": "BE",
	"CPH": "DK", "OSL": "NO", "VIE": "AT", "PRG": "CZ", "BUD": "HU",
	"LIS": "PT", "ATH": "GR", "SOF": "BG", "ZAG": "HR", "RIX": "LV",
	"TLL": "EE", "VNO": "LT", "KEF": "IS", "TLV": "IL", "DOH": "QA",
	"JNB": "ZA", "CAI": "EG", "LOS": "NG", "NBO": "KE", "SCL": "CL",
	"EZE": "AR", "BOG": "CO", "LIM": "PE", "PTY": "PA", "SJO": "CR",
}

// countryFromLabel 从节点名/服务器名里读明示的国家：
// 国旗 emoji、中文国名、英文国名、国家代码 token、colo token、
// 以及「JP住宅-1」这类代码紧贴中文的前缀。读不出返回空（未知）。
func countryFromLabel(s string) string {
	if s == "" {
		return ""
	}
	// 国旗 emoji：两个区域指示符拼成国家代码
	runes := []rune(s)
	for i := 0; i+1 < len(runes); i++ {
		a, b := runes[i], runes[i+1]
		if a >= 0x1F1E6 && a <= 0x1F1FF && b >= 0x1F1E6 && b <= 0x1F1FF {
			code := string([]rune{'A' + (a - 0x1F1E6), 'A' + (b - 0x1F1E6)})
			if countryCodes[code] {
				return normalizeCountryCode(code)
			}
		}
	}
	for _, c := range countryNamesCN {
		if strings.Contains(s, c.name) {
			return c.code
		}
	}
	upper := strings.ToUpper(s)
	for _, en := range []struct{ name, code string }{
		{"CHINA", "CN"}, {"HONG KONG", "HK"}, {"HONGKONG", "HK"},
		{"TAIWAN", "TW"}, {"JAPAN", "JP"}, {"KOREA", "KR"},
		{"SINGAPORE", "SG"}, {"UNITED STATES", "US"}, {"AMERICA", "US"},
		{"CANADA", "CA"}, {"GERMANY", "DE"}, {"FRANCE", "FR"},
		{"NETHERLANDS", "NL"}, {"AUSTRALIA", "AU"}, {"VIETNAM", "VN"},
		{"ROMANIA", "RO"}, {"FINLAND", "FI"},
	} {
		if strings.Contains(upper, en.name) {
			return en.code
		}
	}
	// 代码紧贴中文/数字后缀：「JP住宅-1」「CN-住宅」「US1」
	if len(s) >= 2 {
		prefix := strings.ToUpper(s[:2])
		if countryCodes[prefix] {
			rest := []rune(s[2:])
			if len(rest) == 0 || !unicode.IsLetter(rest[0]) || rest[0] > 127 {
				return normalizeCountryCode(prefix)
			}
		}
	}
	upperNoSpace := strings.ReplaceAll(upper, " ", "")
	for _, c := range cityCountry {
		if strings.Contains(upper, c.name) || strings.Contains(upperNoSpace, strings.ReplaceAll(c.name, " ", "")) {
			return c.code
		}
	}
	// token 匹配：按非字母数字切分，认国家代码与 colo
	for _, tok := range strings.FieldsFunc(upper, func(r rune) bool {
		return !(r >= 'A' && r <= 'Z' || r >= '0' && r <= '9')
	}) {
		if len(tok) == 2 && countryCodes[tok] {
			return normalizeCountryCode(tok)
		}
		if cc, ok := coloCountry[tok]; ok {
			return cc
		}
		// 「WARPJP」「MASQUECN」代码粘在词尾
		if len(tok) > 4 {
			if tail := tok[len(tok)-2:]; countryCodes[tail] &&
				(strings.HasPrefix(tok, "WARP") || strings.HasPrefix(tok, "MASQUE") || strings.HasPrefix(tok, "WG")) {
				return normalizeCountryCode(tail)
			}
		}
		// 「JP1」「CN2」这类代码+数字
		if len(tok) >= 3 && countryCodes[tok[:2]] {
			digits := true
			for _, r := range tok[2:] {
				if r < '0' || r > '9' {
					digits = false
					break
				}
			}
			if digits {
				return normalizeCountryCode(tok[:2])
			}
		}
	}
	return ""
}

// cityCountry 城市名（英文/拼音）→ 国家，节点名常写城市不写国家。
var cityCountry = []struct{ name, code string }{
	{"SHANGHAI", "CN"}, {"BEIJING", "CN"}, {"GUANGZHOU", "CN"}, {"SHENZHEN", "CN"},
	{"CHENGDU", "CN"}, {"HANGZHOU", "CN"}, {"NANJING", "CN"}, {"WUHAN", "CN"},
	{"HONGKONG", "HK"}, {"HONG KONG", "HK"}, {"TAIPEI", "TW"}, {"TOKYO", "JP"},
	{"OSAKA", "JP"}, {"SEOUL", "KR"}, {"SINGAPORE", "SG"}, {"BANGKOK", "TH"},
	{"KUALA LUMPUR", "MY"}, {"JAKARTA", "ID"}, {"MANILA", "PH"}, {"HANOI", "VN"},
	{"HO CHI MINH", "VN"}, {"MUMBAI", "IN"}, {"DELHI", "IN"}, {"SYDNEY", "AU"},
	{"MELBOURNE", "AU"}, {"AUCKLAND", "NZ"}, {"LONDON", "GB"}, {"FRANKFURT", "DE"},
	{"PARIS", "FR"}, {"AMSTERDAM", "NL"}, {"ZURICH", "CH"}, {"STOCKHOLM", "SE"},
	{"HELSINKI", "FI"}, {"MADRID", "ES"}, {"MILAN", "IT"}, {"WARSAW", "PL"},
	{"BUCHAREST", "RO"}, {"ISTANBUL", "TR"}, {"DUBAI", "AE"}, {"TORONTO", "CA"},
	{"VANCOUVER", "CA"}, {"LOS ANGELES", "US"}, {"SAN JOSE", "US"}, {"SEATTLE", "US"},
	{"CHICAGO", "US"}, {"DALLAS", "US"}, {"ASHBURN", "US"}, {"NEW YORK", "US"},
	{"MIAMI", "US"}, {"ATLANTA", "US"}, {"DENVER", "US"}, {"PHOENIX", "US"},
}

// countryFromObj 递归扫导入对象字符串值里的国家/colo/城市明示信息；
// 跳过密钥类字段，避免把随机串误判成国家代码。
func countryFromObj(v any) string {
	switch x := v.(type) {
	case map[string]any:
		for k, val := range x {
			lk := strings.ToLower(k)
			if strings.Contains(lk, "key") || strings.Contains(lk, "secret") ||
				strings.Contains(lk, "password") || strings.Contains(lk, "uuid") ||
				strings.Contains(lk, "token") {
				continue
			}
			if sv, ok := val.(string); ok {
				if lk == "country" || lk == "loc" || lk == "region" || lk == "colo" {
					if c := countryFromLabel(sv); c != "" {
						return c
					}
					if cc, ok := coloCountry[strings.ToUpper(strings.TrimSpace(sv))]; ok {
						return cc
					}
				}
			}
			if c := countryFromObj(val); c != "" {
				return c
			}
		}
	case []any:
		for _, e := range x {
			if c := countryFromObj(e); c != "" {
				return c
			}
		}
	case string:
		return countryFromLabel(x)
	}
	return ""
}

func normalizeCountryCode(code string) string {
	if code == "UK" {
		return "GB"
	}
	return code
}
