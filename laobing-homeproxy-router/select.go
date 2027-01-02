package main

import (
	"fmt"
	"sort"
	"strings"
)

// 选台：原本地双跳订阅（hp-chain）的「选台脑子」并入 homeip。
// 双跳订阅机制本身退役（同一池 VPNGate 台不再建两套节点抢隧道/内存），
// 前置只留 WARP 一条；稳定榜算法与 lee 现行设置迁到 select_* 一个入口。
//
// 稳定榜（与 hp_chain_sub.uc stable_score/stable_list 同口径）：
// 运行时长（封顶 30 天）45% + 纯净度 35% + 速度（封顶 500Mbps）20%，
// 在线人数超过 150 的按比例扣分。入榜门槛：运行 >= min_up 天、
// 速度 >= 20Mbps、纯净 >= min_clean（未知纯净按 50 算，与旧版一致）；
// 满足天数的不够时放宽到 1 天、再到不限天数（仍按综合分排）。
// 同一 /24 网段最多 per24 台。
//
// 模式：
//   add（默认，lee 现行）：稳定榜先占一半名额（12 台占 6），
//     其余按纯净度·速度竞争补满；稳定名额内仍按稳定分排。
//   only：只要稳定榜（台最少、最省内存），凑不满也不拿别的台补。
//   off：关稳定榜，保持纯净度·速度竞争排序。
//
// 国家/最高风险/只要纯净住宅是偏好过滤：筛出的台排前面，
// 凑不满名额时用其余台补位（only 模式除外），保证 12 台规格不被筛没。
// 认证失败临时拉黑的台沉到候选最后（不删，实在没台时仍可补位）。

const stableMinSpeed = 20_000_000 // 稳定榜速度门槛 20Mbps（旧版同值）

// stableScore 稳定分 0-100：时长45 + 纯净35 + 速度20 - 在线人数扣分。
func stableScore(n FreeNode) float64 {
	upDays := float64(n.UptimeMs) / 86400000
	if upDays > 30 {
		upDays = 30
	}
	clean := 50 // 未知纯净按 50（旧版 clean_v(x,50)）
	if n.CleanKnown {
		clean = n.Clean
	}
	spMbps := float64(n.Speed) / 1_000_000
	if spMbps > 500 {
		spMbps = 500
	}
	v := 45*(upDays/30) + 35*(float64(clean)/100) + 20*(spMbps/500)
	if n.Sessions > 150 {
		v -= float64(n.Sessions-150) / 20
	}
	return v
}

// stableQuota add 模式稳定榜先占的名额：一半（12 台占 6，与旧版每榜取 6 对齐）。
func stableQuota(limit int) int {
	if limit < 1 {
		return 0
	}
	return (limit + 1) / 2
}

func selectCountries(cfg Config) map[string]bool {
	out := map[string]bool{}
	for _, c := range strings.FieldsFunc(cfg.SelectCountries, func(r rune) bool {
		return r == ',' || r == ' ' || r == ';'
	}) {
		if c = strings.ToUpper(strings.TrimSpace(c)); len(c) == 2 {
			out[c] = true
		}
	}
	return out
}

// selectPreferred 国家/最高风险/只要纯净住宅偏好过滤。
func selectPreferred(n FreeNode, cfg Config, countries map[string]bool) bool {
	if len(countries) > 0 && !countries[strings.ToUpper(n.CountryShort)] {
		return false
	}
	if cfg.SelectMaxRisk >= 0 {
		// 风险 = 100-纯净度；纯净未知按 50（风险 50）
		clean := 50
		if n.CleanKnown {
			clean = n.Clean
		}
		if 100-clean > cfg.SelectMaxRisk {
			return false
		}
	}
	if cfg.SelectCleanOnly {
		if n.ResidentialKnown && !n.Residential {
			return false
		}
		if !n.CleanKnown || n.Clean < 50 {
			return false
		}
	}
	return true
}

// stableCandidates 稳定榜候选（已按稳定分排序、per24 截断前）。
// want 是希望凑到的台数，不够时按旧版放宽天数：min_up -> 1 -> 0；
// only 模式不放宽到 0（运行几小时的新台不是稳定台，凑不满就少台）。
func stableCandidates(nodes []FreeNode, cfg Config, countries map[string]bool, want int) []FreeNode {
	pass := func(n FreeNode, minUpDays int) bool {
		if !selectPreferred(n, cfg, countries) {
			return false
		}
		if n.UptimeMs < int64(minUpDays)*86400000 {
			return false
		}
		if n.Speed < stableMinSpeed {
			return false
		}
		clean := 50
		if n.CleanKnown {
			clean = n.Clean
		}
		return clean >= cfg.SelectMinClean
	}
	levels := []int{cfg.SelectMinUpDays}
	if cfg.SelectMinUpDays > 1 {
		levels = append(levels, 1)
	}
	if cfg.SelectMinUpDays > 0 && cfg.SelectStableMode != "only" {
		levels = append(levels, 0)
	}
	var list []FreeNode
	for _, lv := range levels {
		list = list[:0]
		for _, n := range nodes {
			if pass(n, lv) {
				list = append(list, n)
			}
		}
		if len(list) >= want {
			break
		}
	}
	sort.SliceStable(list, func(i, j int) bool {
		si, sj := stableScore(list[i]), stableScore(list[j])
		if si != sj {
			return si > sj
		}
		return list[i].Speed > list[j].Speed
	})
	return list
}

// takeStable 从稳定榜候选里取 quota 台，同一 /24 最多 per24 台；
// 返回取到的台和剩余候选（坏配置跳过时按序补位用）。
func takeStable(cands []FreeNode, quota, per24 int) (picked, rest []FreeNode) {
	if per24 < 1 {
		per24 = 1
	}
	net := map[string]int{}
	for _, n := range cands {
		k := subnet24(n.IP)
		if len(picked) < quota && net[k] < per24 {
			picked = append(picked, n)
			net[k]++
		} else {
			rest = append(rest, n)
		}
	}
	return picked, rest
}

// selectFreeNodes 返回排好序的全部候选：前面是选中的（limit 台上下），
// 后面是补位顺序。buildFreeNodesSelect 逐台解析，坏配置跳过自动补位。
func selectFreeNodes(nodes []FreeNode, cfg Config, limit int) []FreeNode {
	if limit < 1 {
		limit = len(nodes)
	}
	countries := selectCountries(cfg)

	// 认证拉黑的台沉底：先分开，最后拼回
	var alive, banned []FreeNode
	for _, n := range nodes {
		tag := "homeip-free-" + strings.ToUpper(n.CountryShort) + "-" + n.IP
		if authBlacklisted(cfg, tag) {
			banned = append(banned, n)
		} else {
			alive = append(alive, n)
		}
	}

	// 纯净度·速度竞争序（偏好台在前，其余补位）
	compete := func(pool []FreeNode) []FreeNode {
		var pref, other []FreeNode
		for _, n := range orderFreeNodes(pool, 0) {
			if selectPreferred(n, cfg, countries) {
				pref = append(pref, n)
			} else {
				other = append(other, n)
			}
		}
		return append(pref, other...)
	}

	var ordered []FreeNode
	switch cfg.SelectStableMode {
	case "only":
		cands := stableCandidates(alive, cfg, countries, limit)
		picked, rest := takeStable(cands, limit, cfg.SelectPer24)
		// only 不拿非稳定台补位；rest 是超名额/超网段的稳定台，坏配置时补位；
		// 拉黑台里也只许稳定台排在最后补位
		ordered = append(picked, rest...)
		ordered = append(ordered, stableCandidates(banned, cfg, countries, limit)...)
		return ordered
	case "off":
		ordered = compete(alive)
	default: // add
		quota := stableQuota(limit)
		cands := stableCandidates(alive, cfg, countries, quota)
		picked, _ := takeStable(cands, quota, cfg.SelectPer24)
		pickedIP := map[string]bool{}
		for _, n := range picked {
			pickedIP[n.IP] = true
		}
		var restPool []FreeNode
		for _, n := range alive {
			if !pickedIP[n.IP] {
				restPool = append(restPool, n)
			}
		}
		ordered = append(picked, compete(restPool)...)
	}
	return append(ordered, banned...)
}

// selectSummary 选台说明进片段 sources，页面节点来源里直接可见。
func selectSummary(cfg Config, limit int) string {
	switch cfg.SelectStableMode {
	case "only":
		return fmt.Sprintf("选台：只用稳定榜（运行≥%d天/纯净≥%d/同网段≤%d台，不够放宽天数）",
			cfg.SelectMinUpDays, cfg.SelectMinClean, cfg.SelectPer24)
	case "off":
		return "选台：纯净度·速度竞争（稳定榜关）"
	default:
		return fmt.Sprintf("选台：稳定榜追加放最前（运行≥%d天/纯净≥%d/同网段≤%d台，稳定先占%d台，其余纯净·速度补满）",
			cfg.SelectMinUpDays, cfg.SelectMinClean, cfg.SelectPer24, stableQuota(limit))
	}
}
