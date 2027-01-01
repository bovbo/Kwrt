package main

import (
	"bufio"
	"os"
	"strconv"
	"strings"
)

// Config 对应路由端 UCI 配置 /etc/config/homeip。
// 临时数据（节点缓存、生成的片段、状态）全部放 tmpfs，不写 SquashFS。
type Config struct {
	Enabled           bool
	IncludeFree       bool     // 免费 VPNGate 家宽 + WARP
	WarpFront         bool     // WARP 前置（hiddify-core 原生 warp 端点 MASQUE/H2）
	WarpDetour        string   // 可选：WARP 端点经哪个已有 HomeProxy 节点/组出站（留空=直连 Cloudflare）
	WarpDetourAuto    bool     // warp_detour 找不到或不可达时，自动从 HomeProxy 节点里选一个可达的前置
	MaxFreeNodes      int      // 一个片段里最多放多少台免费节点（定版默认 12）
	MaxTunnels        int      // 同时运行的隧道上限（0 = 不限制；只算隧道类：免费家宽 + WARP 前置 1 条 + 导入 wireguard/masque/openvpn，普通 outbound 不限）
	RankURL           string   // 节点浏览器排行源 URL（留空关闭，失败回退 VPNGate 六源）
	PurityURLs        []string // 纯净度源 data.json（ono/mi99，只作选台排序信号；空=关闭）
	RefreshHours      int      // 免费清单刷新间隔（小时）
	VerifyInterval    int      // 真实出口校验间隔（秒，0 关闭）
	ProxyHost         string   // HomeProxy mixed 入站地址
	ProxyMixedPort    int      // HomeProxy mixed 入站端口（默认 5330）
	PairingURL        string   // 自家面板配对订阅链接（可选，没有 VPS 留空）
	SubscriptionURLs  []string
	HomeproxyReload   bool   // 片段更新后重载正在运行的 HomeProxy
	PanelCountry      string // 启动时让面板把出口切到该国（可选）
	TmpDir            string // /var/run/homeip（tmpfs）
	HomeproxyUCI      bool   // 把 homeip 节点同步进 /etc/config/homeproxy（HomeProxy 节点管理）
	AutoSwitch        bool   // 真实延迟测速后，自动把 HomeProxy 主节点切到最快的 homeip 节点（旧开关）
	AutoSwitchMode    string // homeip_only（默认，主节点已是 homeip 才切）/ always（测速后切最快 homeip）/ off
	SpeedtestInterval int    // 真实延迟测速调度间隔（秒，0 关闭）
	SpeedtestURL      string // 测速 URL（经 homeip 真实节点请求，返回 2xx/3xx 即通）
	VerifyNode        string // 出口校验/测速指定的节点标签（空则用最近测速最快或第一个节点）
	VerifyPort        int    // 校验用本地 mixed 入站端口（0 = HomeProxy mixed_port + 9）

	WarpDetourPreferFast bool // 前置明显慢于候选（≥100ms 且候选≤一半）时改选更快的，防芬兰绕行；需 warp_detour_auto

	// 选台设置（原本地双跳订阅 hp_chain_* 迁入，设置只留 homeip 一个入口）
	SelectStableMode string // off=关 / add=追加稳定榜放最前（默认）/ only=只用稳定榜
	SelectMinUpDays  int    // 稳定榜最短连续运行天数（默认 2，不够自动放宽到 1 天、再到不限）
	SelectMinClean   int    // 稳定榜最低纯净度（默认 50，0=不限；挡筑波官方台这类纯净40被标代理的）
	SelectPer24      int    // 稳定榜同一 /24 网段最多几台（默认 2）
	SelectCountries  string // 国家过滤，两位代码逗号分隔如 JP,KR（空=不限，凑不够用全球补位）
	SelectMaxRisk    int    // 最高风险值（=100-纯净度；-1=不限，0=只要纯净100）
	SelectCleanOnly  bool   // 只要纯净住宅（没被标代理/机房且纯净>=50）
}

func defaultConfig() Config {
	return Config{
		Enabled:              true,
		IncludeFree:          true,
		WarpFront:            true,
		WarpDetourAuto:       true,
		WarpDetourPreferFast: true,
		MaxFreeNodes:         12,
		MaxTunnels:           13, // 12 台家宽 + 1 条 WARP 前置
		RankURL:              "https://boat.gigi-3e5.workers.dev/api/servers",
		PurityURLs:           append([]string(nil), defaultPurityURLs...),
		RefreshHours:         6,
		VerifyInterval:       300,
		ProxyHost:            "127.0.0.1",
		ProxyMixedPort:       5330,
		HomeproxyReload:      true,
		TmpDir:               "/var/run/homeip",
		HomeproxyUCI:         true,
		AutoSwitch:           true,
		SpeedtestInterval:    600,
		SpeedtestURL:         "https://cp.cloudflare.com/generate_204",
		// lee 现行双跳设置迁移默认值：追加稳定榜、最短2天、最低纯净50、同网段最多2
		SelectStableMode: "add",
		SelectMinUpDays:  2,
		SelectMinClean:   50,
		SelectPer24:      2,
		SelectMaxRisk:    -1,
	}
}

func (c Config) FragmentPath() string { return c.TmpDir + "/profile.json" }
func (c Config) StatusPath() string   { return c.TmpDir + "/status.json" }
func (c Config) CachePath() string    { return c.TmpDir + "/nodes.csv" }
func (c Config) SpeedPath() string    { return c.TmpDir + "/speed.json" }
func (c Config) HealthPath() string   { return c.TmpDir + "/health.json" }

// CheckPort 是 generate_client.uc 里 homeip-check-in 的监听端口（mixed_port + 9）。
func (c Config) CheckPort() int {
	if c.VerifyPort > 0 {
		return c.VerifyPort
	}
	return c.ProxyMixedPort + 9
}

func unquoteUCI(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && (s[0] == '\'' || s[0] == '"') && s[len(s)-1] == s[0] {
		return s[1 : len(s)-1]
	}
	return s
}

// loadConfig 解析 OpenWrt UCI 文件。只认 option / list，够用且无依赖。
func loadConfig(path string) (Config, error) {
	cfg := defaultConfig()
	f, err := os.Open(path)
	if err != nil {
		return cfg, err
	}
	defer f.Close()
	puritySeen := false
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		kind, key := fields[0], fields[1]
		if kind != "option" && kind != "list" {
			continue
		}
		// 值从 key 之后开始，去引号
		idx := strings.Index(line, key)
		val := unquoteUCI(strings.TrimSpace(line[idx+len(key):]))
		switch key {
		case "enabled":
			cfg.Enabled = uciBool(val, cfg.Enabled)
		case "include_free":
			cfg.IncludeFree = uciBool(val, cfg.IncludeFree)
		case "warp_front":
			cfg.WarpFront = uciBool(val, cfg.WarpFront)
		case "warp_detour":
			cfg.WarpDetour = val
		case "warp_detour_auto", "warp_detour_fallback": // fallback 为旧名兼容
			cfg.WarpDetourAuto = uciBool(val, cfg.WarpDetourAuto)
		case "warp_detour_prefer_fast":
			cfg.WarpDetourPreferFast = uciBool(val, cfg.WarpDetourPreferFast)
		case "max_free_nodes":
			if n, err := strconv.Atoi(val); err == nil && n > 0 {
				cfg.MaxFreeNodes = n
			}
		case "max_tunnels":
			if n, err := strconv.Atoi(val); err == nil && n >= 0 {
				cfg.MaxTunnels = n
			}
		case "rank_url":
			cfg.RankURL = val
		case "purity_urls":
			// 第一条 list 覆盖默认源；option purity_urls '' 关闭纯净度并入
			if !puritySeen {
				cfg.PurityURLs = nil
				puritySeen = true
			}
			if val != "" {
				cfg.PurityURLs = append(cfg.PurityURLs, val)
			}
		case "refresh_hours":
			if n, err := strconv.Atoi(val); err == nil && n > 0 {
				cfg.RefreshHours = n
			}
		case "verify_interval":
			if n, err := strconv.Atoi(val); err == nil && n >= 0 {
				cfg.VerifyInterval = n
			}
		case "proxy_host":
			if val != "" {
				cfg.ProxyHost = val
			}
		case "proxy_mixed_port":
			if n, err := strconv.Atoi(val); err == nil && n > 0 {
				cfg.ProxyMixedPort = n
			}
		case "pairing_url":
			cfg.PairingURL = val
		case "subscription_urls":
			if val != "" {
				cfg.SubscriptionURLs = append(cfg.SubscriptionURLs, val)
			}
		case "homeproxy_reload":
			cfg.HomeproxyReload = uciBool(val, cfg.HomeproxyReload)
		case "panel_country":
			cfg.PanelCountry = val
		case "tmp_dir":
			if val != "" {
				cfg.TmpDir = strings.TrimRight(val, "/")
			}
		case "homeproxy_uci":
			cfg.HomeproxyUCI = uciBool(val, cfg.HomeproxyUCI)
		case "auto_switch":
			cfg.AutoSwitch = uciBool(val, cfg.AutoSwitch)
		case "auto_switch_mode":
			switch strings.ToLower(val) {
			case "homeip_only", "always", "off":
				cfg.AutoSwitchMode = strings.ToLower(val)
			}
		case "speedtest_interval":
			if n, err := strconv.Atoi(val); err == nil && n >= 0 {
				cfg.SpeedtestInterval = n
			}
		case "speedtest_url":
			if val != "" {
				cfg.SpeedtestURL = val
			}
		case "verify_node":
			cfg.VerifyNode = val
		case "select_stable_mode":
			switch strings.ToLower(val) {
			case "off", "add", "only":
				cfg.SelectStableMode = strings.ToLower(val)
			}
		case "select_min_up_days":
			if n, err := strconv.Atoi(val); err == nil && n >= 0 && n <= 60 {
				cfg.SelectMinUpDays = n
			}
		case "select_min_clean":
			if n, err := strconv.Atoi(val); err == nil && n >= 0 && n <= 100 {
				cfg.SelectMinClean = n
			}
		case "select_per24":
			if n, err := strconv.Atoi(val); err == nil && n >= 1 && n <= 10 {
				cfg.SelectPer24 = n
			}
		case "select_countries":
			cfg.SelectCountries = strings.ToUpper(val)
		case "select_max_risk":
			if val == "" {
				cfg.SelectMaxRisk = -1
			} else if n, err := strconv.Atoi(val); err == nil && n >= -1 && n <= 100 {
				cfg.SelectMaxRisk = n
			}
		case "select_clean_only":
			cfg.SelectCleanOnly = uciBool(val, cfg.SelectCleanOnly)
		case "check_port":
			if n, err := strconv.Atoi(val); err == nil && n > 0 {
				cfg.VerifyPort = n
			}
		}
	}
	// 订阅链接双写备份：页面保存/配置重写清掉 uci list 时，从备份文件恢复，不丢导入
	if b, err := os.ReadFile(importsBackupPath); err == nil {
		seen := map[string]bool{}
		for _, u := range cfg.SubscriptionURLs {
			seen[u] = true
		}
		for _, line := range strings.Split(string(b), "\n") {
			line = strings.TrimSpace(line)
			if line != "" && !seen[line] {
				cfg.SubscriptionURLs = append(cfg.SubscriptionURLs, line)
				seen[line] = true
			}
		}
	}
	return cfg, sc.Err()
}

// importsBackupPath 导入订阅链接的持久备份（add_import 双写，600 权限，含 token 不进日志）
var importsBackupPath = "/etc/homeip-imports.txt"

// effectiveAutoSwitchMode 决定测速后自动切换语义：
// auto_switch_mode 显式设置优先；否则旧开关 auto_switch=1 等于 homeip_only，0 等于 off。
// 默认 homeip_only：主节点不是 homeip 时不擅自抢主节点，要抢须显式设 always。
func (c Config) effectiveAutoSwitchMode() string {
	if c.AutoSwitchMode != "" {
		return c.AutoSwitchMode
	}
	if c.AutoSwitch {
		return "homeip_only"
	}
	return "off"
}

// shouldAutoSwitch 判断本次测速后是否把主节点切到最快 homeip 节点。
func shouldAutoSwitch(mode, mainNode string) bool {
	switch mode {
	case "always":
		return true
	case "homeip_only":
		return strings.HasPrefix(mainNode, homeipSectionPrefix)
	}
	return false
}

func uciBool(s string, def bool) bool {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "1", "true", "yes", "on":
		return true
	case "0", "false", "no", "off":
		return false
	}
	return def
}
