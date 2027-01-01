package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"
)

const defaultConfigPath = "/etc/config/homeip"

func main() {
	log.SetFlags(log.LstdFlags)
	log.SetPrefix("homeip: ")
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	cmd := os.Args[1]
	args := os.Args[2:]
	var err error
	switch cmd {
	case "run":
		err = cmdRun(args)
	case "refresh":
		err = cmdRefresh(args)
	case "free":
		err = cmdFree(args)
	case "sub":
		err = cmdSub(args)
	case "verify":
		err = cmdVerify(args)
	case "speedtest":
		err = cmdSpeedtest(args)
	case "switch":
		err = cmdSwitch(args)
	case "status":
		err = cmdStatus(args)
	case "diag":
		err = cmdDiag(args)
	case "exit-list":
		err = cmdExitList(args)
	case "exit-switch":
		err = cmdExitSwitch(args)
	case "version", "-v", "--version":
		fmt.Println("homeipd", version)
	case "help", "-h", "--help":
		usage()
	default:
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "homeip:", err)
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprintf(os.Stderr, `homeipd %s — 云上老兵·家宽 路由端服务（HomeProxy + hiddify-core）

命令:
  run     [-c 配置]                     守护进程：定时刷新节点 + 校验真实出口
  refresh [-c 配置] [-csv 文件]         立即刷新一次片段并重载 HomeProxy
  free    [--csv 文件] [-out 文件] [-limit N] [-max-tunnels N]
                                        只用 VPNGate 免费家宽生成片段（必须经 WARP 前置，离线可测）
  sub     (-u 订阅链接 | -i 文本文件 | -text 文本) [-out 文件] [--kind panel|import]
                                        把配对/导入订阅转成片段
  verify  [-c 配置]                     经 homeip 真实节点端到端校验出口（TCP/UDP/IPv6/大陆直连）
  speedtest [-c 配置]                   经 homeip 真实节点逐台测速，选最快并调度
  switch  [-c 配置] -node 节点标签|段名   把 HomeProxy 主节点切到指定 homeip 节点（urltest 可切回 URLTest）
  status  [-c 配置]                     查看状态、节点、测速与片段摘要
  diag    [-c 配置]                     诊断：HomeProxy 状态、内存、健康画像、最近错误
  exit-list   -u 配对短链               列出面板可换出口（VPS 配对功能，可选）
  exit-switch -u 配对短链 [-country JP | -node 节点ID]
`, version)
}

func flagCfg(fs *flag.FlagSet) *string {
	return fs.String("c", defaultConfigPath, "配置文件路径")
}

func cmdRun(args []string) error {
	fs := flag.NewFlagSet("run", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	if !cfg.Enabled {
		log.Println("homeip 未启用（/etc/config/homeip: enabled 0）")
		return nil
	}
	if cfg.PanelCountry != "" && cfg.PairingURL != "" {
		if _, err := switchExit(cfg.PairingURL, cfg.PanelCountry, ""); err != nil {
			log.Printf("启动切换出口国家失败：%s", shortErrCN(err))
		} else {
			log.Printf("已请求面板把出口切到 %s", cfg.PanelCountry)
		}
	}
	doRefresh := func() bool {
		frag, err := refresh(cfg, "")
		if err != nil {
			log.Printf("刷新节点：%s", shortErrCN(err))
			return false
		}
		if frag != nil && len(frag.Nodes) > 0 {
			log.Printf("节点片段已更新：%d 个节点 -> %s", len(frag.Nodes), cfg.FragmentPath())
			return err == nil
		}
		return false
	}
	doVerify := func() {
		ensureWarpDetour(cfg)
		st := verifyExit(cfg)
		if !st.OK && ensureWarpDetourForce(cfg) {
			// WARP 前置实测不可用并已自动换了一个，重新校验一次
			st = verifyExit(cfg)
		}
		if err := saveStatus(cfg, st); err != nil {
			log.Printf("写状态失败：%s", shortErrCN(err))
		}
		if st.OK {
			log.Printf("出口校验通过：本机 %s -> 出口 %s (%s) via %s", st.LocalIP, st.ExitIP, st.ExitLoc, st.Via)
		} else {
			log.Printf("出口校验失败：%s", st.Error)
		}
	}
	doSpeedtest := func() {
		ensureWarpDetour(cfg)
		sp, err := runSpeedtest(cfg)
		if err == nil && (sp == nil || sp.Best == "" || len(sp.Results) == 0) {
			err = fmt.Errorf("没有测到可用节点")
		}
		if err != nil {
			log.Printf("真实延迟测速：%s", shortErrCN(err))
			return
		}
		log.Printf("真实延迟测速完成：最快 %s (%dms)%s", sp.Best, sp.Results[bestResult(sp)].DelayMs, switchedNote(sp))
	}
	refreshFails := 0
	var refreshRetry *time.Timer
	scheduleRefreshRetry := func() {
		if refreshRetry != nil {
			refreshRetry.Stop()
		}
		d := refreshRetryDelay(refreshFails)
		refreshRetry = time.NewTimer(d)
		log.Printf("刷新未成功，%s 后重试（连续失败 %d 次）", d, refreshFails)
	}
	if !doRefresh() {
		refreshFails++
		scheduleRefreshRetry()
	}

	refreshTick := time.NewTicker(time.Duration(cfg.RefreshHours) * time.Hour)
	defer refreshTick.Stop()

	var verifyTick, speedTick *time.Ticker
	var firstVerify, firstSpeed *time.Timer
	var verifyCh, speedCh <-chan time.Time
	setupTimers := func() {
		if verifyTick != nil {
			verifyTick.Stop()
			verifyTick = nil
		}
		if speedTick != nil {
			speedTick.Stop()
			speedTick = nil
		}
		if firstVerify != nil {
			firstVerify.Stop()
			firstVerify = nil
		}
		if firstSpeed != nil {
			firstSpeed.Stop()
			firstSpeed = nil
		}
		verifyCh, speedCh = nil, nil
		if cfg.VerifyInterval > 0 {
			verifyTick = time.NewTicker(time.Duration(cfg.VerifyInterval) * time.Second)
			verifyCh = verifyTick.C
			// 启动后先尽快校验一次，不用等一整个间隔
			firstVerify = time.NewTimer(20 * time.Second)
		}
		if cfg.SpeedtestInterval > 0 {
			speedTick = time.NewTicker(time.Duration(cfg.SpeedtestInterval) * time.Second)
			speedCh = speedTick.C
			firstSpeed = time.NewTimer(45 * time.Second)
		}
	}
	setupTimers()
	defer func() {
		if verifyTick != nil {
			verifyTick.Stop()
		}
		if speedTick != nil {
			speedTick.Stop()
		}
		if firstVerify != nil {
			firstVerify.Stop()
		}
		if firstSpeed != nil {
			firstSpeed.Stop()
		}
	}()

	sig := make(chan os.Signal, 2)
	signal.Notify(sig, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	for {
		var firstVerifyCh, firstSpeedCh, refreshRetryCh <-chan time.Time
		if refreshRetry != nil {
			refreshRetryCh = refreshRetry.C
		}
		if firstVerify != nil {
			firstVerifyCh = firstVerify.C
		}
		if firstSpeed != nil {
			firstSpeedCh = firstSpeed.C
		}
		select {
		case <-refreshTick.C:
			if doRefresh() {
				refreshFails = 0
			} else {
				refreshFails++
				scheduleRefreshRetry()
			}
		case <-refreshRetryCh:
			refreshRetry = nil
			if doRefresh() {
				refreshFails = 0
			} else {
				refreshFails++
				scheduleRefreshRetry()
			}
		case <-firstVerifyCh:
			firstVerify = nil
			doVerify()
		case <-verifyCh:
			doVerify()
		case <-firstSpeedCh:
			firstSpeed = nil
			doSpeedtest()
		case <-speedCh:
			doSpeedtest()
		case s := <-sig:
			if s == syscall.SIGHUP {
				log.Println("收到 SIGHUP，重新加载配置并刷新")
				if c, err := loadConfig(*cfgPath); err == nil {
					cfg = c
					refreshTick.Reset(time.Duration(cfg.RefreshHours) * time.Hour)
					setupTimers()
				} else {
					log.Printf("重新加载配置失败（保留旧配置）：%s", shortErrCN(err))
				}
				if doRefresh() {
					refreshFails = 0
				} else {
					refreshFails++
					scheduleRefreshRetry()
				}
				continue
			}
			log.Println("收到退出信号，停止")
			return nil
		}
	}
}

// refreshRetryDelay 刷新失败退避：30s 起翻倍，上限 30 分钟。
func refreshRetryDelay(fails int) time.Duration {
	if fails < 1 {
		fails = 1
	}
	d := 30 * time.Second
	for i := 1; i < fails && d < 30*time.Minute; i++ {
		d *= 2
	}
	if d > 30*time.Minute {
		d = 30 * time.Minute
	}
	return d
}

func cmdRefresh(args []string) error {
	fs := flag.NewFlagSet("refresh", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	csv := fs.String("csv", "", "用本地 VPNGate CSV 代替在线拉取（测试用）")
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	frag, rerr := refresh(cfg, *csv)
	if frag != nil && len(frag.Nodes) > 0 {
		fmt.Printf("成功：%d 个节点 -> %s\n", len(frag.Nodes), cfg.FragmentPath())
	}
	return rerr
}

func emitFragment(out string, frag *Fragment) error {
	if out == "" || out == "-" {
		b, err := json.MarshalIndent(frag, "", "  ")
		if err != nil {
			return err
		}
		fmt.Println(string(b))
		return nil
	}
	if err := writeJSONAtomic(out, frag); err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "已写入 %s：%d 个节点，%d 个端点，%d 个出站\n",
		out, len(frag.Nodes), len(frag.Endpoints), len(frag.Outbounds))
	return nil
}

func cmdFree(args []string) error {
	fs := flag.NewFlagSet("free", flag.ContinueOnError)
	csv := fs.String("csv", "", "本地 VPNGate CSV 文件（不给则在线拉取）")
	out := fs.String("out", "", "输出片段文件（不给输出到标准输出）")
	limit := fs.Int("limit", 12, "最多免费节点数")
	maxTunnels := fs.Int("max-tunnels", 13, "同时运行的隧道上限（0=不限；隧道 = 免费家宽 + WARP 前置 1 条 + 导入 wireguard/masque/openvpn，普通节点不限）")
	noWarp := fs.Bool("no-warp", false, "已禁用：免费家宽必须经 WARP 前置，不允许直连")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *noWarp {
		return fmt.Errorf("免费家宽必须经 WARP 前置，已禁用 --no-warp（不允许直连 VPNGate）")
	}
	var nodes []FreeNode
	src := ""
	if *csv != "" {
		b, err := os.ReadFile(*csv)
		if err != nil {
			return err
		}
		ns, err := parseVPNGateCSV(string(b))
		if err != nil {
			return err
		}
		nodes, src = ns, *csv
	} else {
		b, s, err := fetchVPNGateCSV(nil, "")
		if err != nil {
			return err
		}
		ns, err := parseVPNGateCSV(b)
		if err != nil {
			return err
		}
		nodes, src = ns, s
	}
	freeLimit, useWarp := effectiveFreePlan(*limit, *maxTunnels, true)
	if !useWarp || freeLimit < 1 {
		return fmt.Errorf("max_tunnels 至少为 2 才能容纳 WARP 前置 + 1 台 VPNGate（当前 %d）", *maxTunnels)
	}
	names := newTagNamer()
	frag := &Fragment{GeneratedAt: time.Now().Format(time.RFC3339), Version: version, Nodes: []NodeMeta{}}
	if _, err := buildFreeNodesSelect(nodes, src, names, frag, freeLimit, useWarp, defaultConfig()); err != nil {
		return err
	}
	capFragmentTunnels(frag, *maxTunnels)
	return emitFragment(*out, frag)
}

func cmdSub(args []string) error {
	fs := flag.NewFlagSet("sub", flag.ContinueOnError)
	urlStr := fs.String("u", "", "订阅链接（配对短链或普通订阅）")
	inFile := fs.String("i", "", "本地文本文件（节点链接/base64/sing-box JSON，可多行）")
	text := fs.String("text", "", "直接给链接/节点文本")
	out := fs.String("out", "", "输出片段文件（不给输出到标准输出）")
	kind := fs.String("kind", "", "节点分组类型 panel/import（默认自动判断）")
	if err := fs.Parse(args); err != nil {
		return err
	}
	body, src := "", ""
	switch {
	case *urlStr != "":
		b, err := fetchSubscription(*urlStr)
		if err != nil {
			return err
		}
		body, src = b, *urlStr
	case *inFile != "":
		b, err := os.ReadFile(*inFile)
		if err != nil {
			return err
		}
		body, src = string(b), *inFile
	case *text != "":
		body, src = *text, "文本"
	default:
		return fmt.Errorf("要给 -u 订阅链接、-i 文件或 -text 文本之一")
	}
	k := *kind
	if k == "" {
		if subLinkRe.MatchString(src) {
			k = "panel"
		} else {
			k = "import"
		}
	}
	names := newTagNamer()
	frag := &Fragment{GeneratedAt: time.Now().Format(time.RFC3339), Version: version, Nodes: []NodeMeta{}}
	if _, _, err := buildSubscription(body, src, k, names, frag); err != nil {
		return err
	}
	return emitFragment(*out, frag)
}

func bestResult(sp *SpeedStatus) int {
	best := 0
	for i, r := range sp.Results {
		if r.OK && (r.DelayMs < sp.Results[best].DelayMs || !sp.Results[best].OK) {
			best = i
		}
	}
	return best
}

func switchedNote(sp *SpeedStatus) string {
	if sp.SwitchedTo != "" {
		return "，已切换 HomeProxy 主节点到 " + sp.SwitchedTo
	}
	return ""
}

func cmdSpeedtest(args []string) error {
	fs := flag.NewFlagSet("speedtest", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	ensureWarpDetour(cfg)
	sp, err := runSpeedtest(cfg)
	b, _ := json.MarshalIndent(sp, "", "  ")
	if sp != nil {
		fmt.Println(string(b))
	}
	return err
}

func cmdSwitch(args []string) error {
	fs := flag.NewFlagSet("switch", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	node := fs.String("node", "", "homeip 节点标签或 /etc/config/homeproxy 段名；urltest/fallback/balancer/nil 也可")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *node == "" {
		return fmt.Errorf("要给 -node 节点标签或段名")
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	target := *node
	switch target {
	case "urltest", "fallback", "balancer", "nil":
	default:
		frag := &Fragment{}
		b, err := os.ReadFile(cfg.FragmentPath())
		if err != nil {
			return fmt.Errorf("读取节点片段失败：%s", shortErrCN(err))
		}
		if err := json.Unmarshal(b, frag); err != nil {
			return fmt.Errorf("节点片段损坏：%s", shortErrCN(err))
		}
		found := ""
		for _, n := range frag.Nodes {
			if n.Tag == target || NodeSection(n.Tag) == target {
				if n.Role == warpRoleFront {
					return fmt.Errorf("节点 %q 是 CN WARP，只作 VPNGate 家宽前置，不能切成主节点出口", n.Label)
				}
				found = NodeSection(n.Tag)
				break
			}
		}
		if found == "" {
			return fmt.Errorf("片段里没有节点 %q", target)
		}
		target = found
	}
	if err := switchMainNode(target, cfg); err != nil {
		return err
	}
	fmt.Printf("已把 HomeProxy 主节点切到 %s 并重载\n", target)
	return nil
}

func cmdVerify(args []string) error {
	fs := flag.NewFlagSet("verify", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	ensureWarpDetour(cfg)
	st := verifyExit(cfg)
	if !st.OK && ensureWarpDetourForce(cfg) {
		st = verifyExit(cfg)
	}
	if err := saveStatus(cfg, st); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(st, "", "  ")
	fmt.Println(string(b))
	if !st.OK {
		return fmt.Errorf("出口校验失败：%s", st.Error)
	}
	return nil
}

func cmdStatus(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	out := map[string]any{"fragment": cfg.FragmentPath(), "status": nil, "nodes": 0,
		"active_tunnels": 0, "sources": []string{}, "node_list": []map[string]any{}, "speed": nil}
	if b, err := os.ReadFile(cfg.StatusPath()); err == nil {
		var st map[string]any
		if json.Unmarshal(b, &st) == nil {
			out["status"] = st
		}
	}
	speed := &SpeedStatus{}
	haveSpeed := false
	if b, err := os.ReadFile(cfg.SpeedPath()); err == nil && json.Unmarshal(b, speed) == nil {
		haveSpeed = len(speed.Results) > 0
		if haveSpeed {
			out["speed"] = speed
		}
	}
	delays := map[string]DelayResult{}
	// 旧测速结果不能盖住刷新后的新节点/新验活：片段比测速新时整批失效，
	// 页面改显示本次验活结果，不再满屏旧「失败」。
	if haveSpeed {
		for _, r := range speed.Results {
			delays[r.Tag] = r
		}
	}
	if b, err := os.ReadFile(cfg.FragmentPath()); err == nil {
		var frag Fragment
		if json.Unmarshal(b, &frag) == nil {
			if haveSpeed && speed.At < frag.GeneratedAt {
				delays = map[string]DelayResult{}
				delete(out, "speed")
			}
			count := map[string]int{}
			info, _ := loadHomeproxyInfo()
			list := make([]map[string]any, 0, len(frag.Nodes))
			for _, n := range frag.Nodes {
				count[n.Kind]++
				sec := NodeSection(n.Tag)
				item := map[string]any{
					"tag": n.Tag, "kind": n.Kind, "label": n.Label, "country": n.Country,
					"server": n.Server, "port": n.Port, "section": sec,
					"delay_ms": 0, "delay_ok": false, "delay_error": "",
					"selected": info.MainNode == sec, "warp": n.Warp, "role": n.Role,
				}
				if n.Clean != nil {
					item["clean"] = *n.Clean
				}
				if n.Residential != nil {
					item["residential"] = *n.Residential
				}
				if n.UptimeDays != nil {
					item["uptime_days"] = *n.UptimeDays
				}
				if n.StableScore != nil {
					item["stable_score"] = *n.StableScore
				}
				if n.Alive != nil {
					item["alive"] = *n.Alive
				}
				if n.AliveNote != "" {
					item["alive_note"] = n.AliveNote
				}
				if d, ok := delays[n.Tag]; ok {
					item["delay_ms"] = d.DelayMs
					item["warmup_ms"] = d.WarmupMs
					item["probe_url"] = d.ProbeURL
					item["delay_ok"] = d.OK
					item["delay_error"] = d.Error
				}
				if haveSpeed && speed.Best == n.Tag {
					item["best"] = true
				}
				list = append(list, item)
			}
			out["nodes"] = len(frag.Nodes)
			out["active_tunnels"] = countTunnels(&frag) // 只数隧道类，普通节点不限量
			out["by_kind"] = count
			out["sources"] = frag.Sources
			out["generated_at"] = frag.GeneratedAt
			out["node_list"] = list
			out["main_node"] = info.MainNode
			out["warp_detour"] = frag.WarpDetour
			out["warp_detour_note"] = frag.WarpDetourNote
		}
	}
	out["config"] = map[string]any{
		"include_free": cfg.IncludeFree, "warp_front": cfg.WarpFront,
		"max_free_nodes": cfg.MaxFreeNodes, "max_tunnels": cfg.MaxTunnels,
		"rank_url_set": cfg.RankURL != "", "rank_url": cfg.RankURL, "refresh_hours": cfg.RefreshHours,
		"purity_urls":     cfg.PurityURLs,
		"verify_interval": cfg.VerifyInterval, "speedtest_interval": cfg.SpeedtestInterval,
		"auto_switch": cfg.AutoSwitch, "auto_switch_mode": cfg.effectiveAutoSwitchMode(), "homeproxy_uci": cfg.HomeproxyUCI,
		"warp_detour": cfg.WarpDetour, "warp_detour_auto": cfg.WarpDetourAuto, "warp_detour_prefer_fast": cfg.WarpDetourPreferFast,
		"pairing_url_set": cfg.PairingURL != "", "subscription_urls": len(cfg.SubscriptionURLs),
		"select_stable_mode": cfg.SelectStableMode, "select_min_up_days": cfg.SelectMinUpDays,
		"select_min_clean": cfg.SelectMinClean, "select_per24": cfg.SelectPer24,
		"select_countries": cfg.SelectCountries, "select_max_risk": cfg.SelectMaxRisk,
		"select_clean_only": cfg.SelectCleanOnly,
		"check_port":        cfg.CheckPort(),
	}
	b, _ := json.MarshalIndent(out, "", "  ")
	fmt.Println(string(b))
	return nil
}

func cmdDiag(args []string) error {
	fs := flag.NewFlagSet("diag", flag.ContinueOnError)
	cfgPath := flagCfg(fs)
	if err := fs.Parse(args); err != nil {
		return err
	}
	cfg, err := loadConfig(*cfgPath)
	if err != nil {
		return err
	}
	b, _ := json.MarshalIndent(diagnosticReport(cfg), "", "  ")
	fmt.Println(string(b))
	return nil
}

func cmdExitList(args []string) error {
	fs := flag.NewFlagSet("exit-list", flag.ContinueOnError)
	u := fs.String("u", "", "配对短链")
	if err := fs.Parse(args); err != nil {
		return err
	}
	d, err := fetchExitNodes(*u)
	if err != nil {
		return err
	}
	b, _ := json.MarshalIndent(d, "", "  ")
	fmt.Println(string(b))
	return nil
}

func cmdExitSwitch(args []string) error {
	fs := flag.NewFlagSet("exit-switch", flag.ContinueOnError)
	u := fs.String("u", "", "配对短链")
	country := fs.String("country", "", "目标国家代码，如 JP")
	nodeID := fs.String("node", "", "目标节点 ID")
	if err := fs.Parse(args); err != nil {
		return err
	}
	d, err := switchExit(*u, *country, *nodeID)
	if err != nil {
		return err
	}
	b, _ := json.MarshalIndent(d, "", "  ")
	fmt.Println(string(b))
	return nil
}
