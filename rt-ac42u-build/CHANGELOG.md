# 更新说明

## lee-20261227.49（2027-01-02，WARP noon 前置 / AI 入组 / 自动住宅健康轮转）

- `hp_chain_sub.uc`：AmneziaWG/WireGuard peers + AWG option 转换；noon MASQUE 链接转 warp 端点；前置 YAML 落地节点（dialer-proxy）与前置端点分离；协议轮转保证 AWG/MASQUE 混入；hp_cy_flow 冒号分割修正。
- `generate_client.uc`：隧道前置候选并入 front endpoints；生成器自动把 WARP 前置加入 `app-ai_noncn-out`；自动住宅出口经 `hp_ep_cap` 按测速记录只留测得通/待测并登记 hp-tunnels；新增 `RESIDENT_ROTATE` 让 hp_guard 重载剔出测不通节点。
- 真机 .49：noon 106 节点（64 AWG + 42 MASQUE）接入；隧道前置 11（3 dongtai + 8 WARP）；AI 组加入 8 个 WARP 前置；自动住宅出口 6 个（2 个已测通、4 个待淘汰）；Clash API 测试 7 个 WARP 延迟 1.3-2.0s；hp-score 正在探测并自动切换。

## lee-20261227.48（2027-01-02，修复住宅自动出口组）

- 真机 .47 住宅自动出口整组缺失根因：生成器只认 detour=`🚀 节点选择` 的 WARP 落地，本地双跳订阅的 12 个住宅 OpenVPN 端点（detour=`CF_PRE`）从未进入自动组，导致无 `⚡ 自动住宅出口`、`🏠 住宅优先出口`、`🏠 落地选择`、`🏠 AI 直连优先出口`，AI 规则仍直连 `app-ai_noncn-out`。
- 生成器新增 `HP_CHAIN_RESIDENT_EXIT_V1`：收集标签含「住宅」的链式端点（12 个），保持 `on_demand=false` 常驻，自动组引用 12 个端点；补齐门控 fallback[自动住宅组, main-out]、落地选择 default 门控、主流量 final=落地选择、AI 门控 fallback[app-ai_noncn-out, 自动住宅组]。`HP_CHAIN_DETOUR` 继续把端点 detour 指到「隧道前置」（同订阅 3 个前置）。
- 真机 .48 热替换（3 个文件更新）验证：配置有 12 个 OpenVPN 端点、5 个目标组；`ucode -c`、层 verify 通过；住宅节点出口实测 JP（稳定#1 延迟 807–1239 ms、出口 IP 187.15.134.19 / 210.132.182.60），主流量 trace loc=JP，AI 直连组探活约 241 ms，代理 gstatic 204、Gemini 302。
- 同步清理旧 .44 备份、/tmp 旧脚本日志与旧 homeip 残留（/etc/config/homeip、/etc/homeip、/tmp/homeip、/var/run/homeip、/usr/libexec/homeip、dashboard 备份、generate_client.uc.homeip.orig），overlay 可用空间 21.0→24.1 MiB。

## lee-20261227.47（2027-01-02，AI 直连优先 + 预检语法门修正）

- AI 服务组（hp_ai_noncn）改走「🏠 AI 直连优先出口」fallback[`app-ai_noncn-out`, `⚡ 自动住宅出口`]：先用 Gemini/ChatGPT/Muse 海外 AI 探活通过的直连组，能连就直连；风险或不支持时回退住宅家宽出口。主流量门控与管理组不变。
- 预检语法门 `check-ucode-syntax.py` 不再读取 `.warp-work` 旧生成器：从界面层 `hp_diff` 还原上游生成器并核对清单 sha256，再按 build.sh 打 HomeIP generator 补丁，最后检查实际安装文件；`update_subscriptions.uc` 同样按层目标还原并核对。
- 回归测试版本断言更新到 `.47`。

## lee-20261227.39-.46（2027-01-02，说明截断/类型/仪表盘修复链）

- .39-.41 说明全宽不截断尝试；.40 清除旧 HomeIP 家宽页面/菜单残留 7 个文件；.42 修 SIP008 标记误判（hp-chain 首节点 ss 前置把 12 台 OpenVPN 落地冲成假 shadowsocks），类型列 nowrap 一行显示。真机 .42 装机+订阅更新后落地 12 台 openvpn、出口 loc=JP warp=off，可用内存约 22MB 偏紧。
- .43 仪表盘延迟黄色改亮黄 #ffd452 与红色分开；说明展开只点一次防回折。
- .44 说明移到字段下方全宽+样式强制刷新，真机已装机，说明长文仍有 3 处截断带「显示完整帮助」。
- .45 删展开按钮（错误：全文在按钮闭包不在 DOM）；.46 改回只点一次展开并隐藏按钮。对比旧分支 work/arena-dual-urltest-final 与 ac42u-hiddify-6：旧版说明短未触发截断，非旧版已修复。
- 状态：.44 已装机；.46 已做好存档（回归存档独立文件+索引）未装机，说明截断修复待真机验证。noon 前置未写入 UCI，定时更新长期效果与国内直连复测未验。固件内置 homeipd 未同步删除，等 lee 定。

## lee-20261227.38（2027-01-02，单核心回归：本地双跳恢复，删 homeipd）

- lee 真机删除 homeipd（内存爆 OOM 杀核心），回归单 hiddify-core。恢复本地双跳订阅生成器 hp_chain_sub.uc 与 127.0.0.1/hp-chain 调用，订阅地址只写 http://127.0.0.1/hp-chain 按面板 hp_chain_* 设置挑落地，地址 list=/cc=/n=/max= 以地址为准，每榜前 n 名重复只建一次。
- 数据源合并：boat 主池（速度/稳定优先）+ nmxx0/ono/mi99 三纯净源 data.json 只 JP,KR 作纯净信号按 IP 求交加分；cc 默认 JP,KR 硬过滤凑不够不混别国；落地总数封顶 12（max 参数，硬上限 12）防 256MB 爆内存；前置缓存不存订阅全地址防令牌落盘，noon 前置只写路由器 UCI。
- 页面统一：OpenVPN 卡改「家宽 · OpenVPN 统一组」全宽；hp_chain 设置保留接回生成器。
- 本地实跑生成器（四源真实拉取）：12 台全 JP/KR、纯净信号命中、封顶截断生效；cc=KR&max=3 覆盖正确。层引擎三路径（全新/重复0改动/损坏修复/未知上游拒绝）与 homeip/warp 测试 PASS。未推送、未装真机，明天直装验证。

## lee-20261227.36（2027-01-01，精简一体化：双跳/旧 homeip 层退役）

- 删除本地双跳订阅生成器 `hp_chain_sub.uc`（1619 行）与旧 homeip 层文件（`homeip.sh`/`homeip.uc`/旧家宽页等 7 个文件），界面层 20198 行/1,199,487B → 17896 行/1,093,186B。家宽统一走 homeip-router 的 homeipd + HomeIP 家宽页（稳定榜选台、YAML 订阅已并入），界面层不再内置第二套家宽实现。
- 旧订阅地址 `127.0.0.1/hp-chain` 更新时明确报错并保留旧节点，提示删除入口；不再建 `homeproxy.hp_chain` UCI 段。安装时只清理旧层独有残留文件，不动新 homeipd 的 `/etc/init.d/homeip` 与 menu/acl。
- 新增 `homeproxy-ui-layer.sh unify-check`：一体化自检界面层版本、homeipd 是否安装、旧文件是否删净、配置里是否还有 hp-chain 入口、generate 是否含 homeip_merge。
- 修复清单里 generate_client.uc 目标 sha256 与内嵌 diff 实际生成结果不一致（fresh 安装会 fail-closed）：以 pristine 上游（homeproxy-2026.12.26-r1 ipk，14/14 patch 原版哈希全对）重打包。
- 保留：WARP 住宅落地/emit-slim/AI 住宅优先门控/分流/only-IPv4（HP_CHAIN_DETOUR 块内住宅逻辑未动）。未做（二期）：OpenVPN 独立组与节点页 hp_chain_* 选项、generate 内 HP_HOMEIP 旧注入段的外科摘除——与住宅块交织，需真机基线对齐后单独一版。
- 本地模拟：fresh 安装、重复安装（0 文件变更）、verify、unify-check 均过；未推送、未装真机。

## lee-20261227.35（2026-12-30，HomeIP 多隧道 WARP 强制前置）

- 保留最多 3 个独立 OpenVPN outbound（每台独立 tag、独立连接状态），每个 outbound 必须设置 WARP carrier detour；WARP carrier 缺失时拒绝注入，不再清除 detour 直连。
- 删除 connect 的直连回退阶段；旧 nodes.json 的 direct 标记不再生效。无 WARP 前置时不会把 VPNGate 节点直连到 WAN。
- 默认及自定义 VPNGate 清单源仅允许 HTTPS，去掉官方 HTTP 镜像；增加 HomeIP 回归测试并纳入 Actions fast precheck。
- 静态检查通过后由 Actions 继续执行 SDK/ImageBuilder 完整构建；真机握手与多隧道稳定性仍需路由器验证。

## lee-20261227.34（2026-12-30，homeip 家宽常驻预连）

- 真机 .33 家宽已注入（配置 6 处）但 connect 两阶段 18 台全死，核心日志全是 `context deadline exceeded`：家宽 endpoint `on_demand=true` 按需临时握手，OpenVPN TCP 经载体/直连握手慢（上游 Windows 实测约 25 秒起隧道），urltest 探活 deadline 先到判死。住宅自动组常驻预连能活，家宽改同口径：homeip.uc 发出 `on_demand=false`，生成器注入时再强制一次（旧 nodes.json 也常驻）；同时只发 3 台、隧道上限 36 不变。
- homeip.uc 解析对齐住宅口径：证书改行数组（pem_lines），补 `comp-lzo→compression_lzo`、`data-ciphers` 去重、`remote-cert-tls`、`key-direction`、`tls-crypt-v2`、`tun-mtu`、ping/ping-restart，`handshake_window` 默认 60s。旧版这些全丢弃，VPNGate 配置带 comp-lzo 时数据面不匹配也会挂死超时。
- connect 验活轮询 30 秒放宽到 60 秒等常驻握手完成再判死（活了立即 break，死台一批最多 60 秒）；.33 六源竞速按 PID 杀、出口验证最多两次不动。国内直连与 nftables 不动，零新内核。本地测试 PASS，真机待终端验证。

## lee-20261227.33（2026-12-30，homeip 修慢）

- 拉清单六源竞速改记 PID 按 PID 杀：旧版 `kill %1…%6` 在非交互 sh 里杀不掉，wait 硬等最慢源跑满（上限 15 秒，直连拦了再经代理一轮约 30 秒）。子 shell 收 TERM 连带杀正在跑的 curl，不留孤儿。本地行为模拟：一源 1 秒出、五源睡 20 秒，.32 等满 20 秒、.33 候选 2 秒返回且慢源杀净。
- 验活出口验证每批窗口最多两次（首次见家宽活 + 窗口末尾），两次 curl 上限 8 秒降到 3 秒；旧版活了但出口没通时每轮套跑，一批最坏拖约 2 分钟。
- 只动 homeip.sh：.32 独立注入、国内 IPv4/IPv6 直连、隧道上限 36、两阶段试连台数、30 秒判死都不动。本地 dash 模拟 PASS，路由器 busybox ash 真机待终端验证。

## lee-20261227.32（2026-12-29，homeip 独立注入）

- 真机 .31 家宽仍 0 台根因：家宽整段嵌在 WARP 落地块内，订阅住宅落地丢失时整段不执行、零日志。家宽段移出独立：入口无条件打「家宽注入检查」日志（开关/nodes.json台数/dial/WARP落地数），开关统一读 homeip.config.enabled（旧 hp_homeip=0 仍可关）；WARP 在时家宽进 ⚡自动住宅出口统一组，WARP 不在时直连（有载体经载体）自建同名自动组/住宅优先/落地选择并接主流量与 AI 回退，各自独立又统一出口。
- connect 验活轮询 60 秒缩到 30 秒（5 秒一查），出口验活超时 15 秒缩到 8 秒，死台不拖时间。
- 国内直连与 nftables 不动，零新内核。本地测试 PASS，真机待终端验证。

## lee-20261227.31（2026-12-29，homeip 注入预留与 dial 保存修复）

- 真机 .30 connect 两阶段全死根因：家宽 endpoint 排隧道预算最后，被载体 12+住宅常驻占满 36 后逐台静默跳过，生成配置里家宽 0 台、9097 无家宽 tag，验活自然全死。生成器改先读 nodes.json 算家宽预留台数，载体自动优选与住宅常驻发出时给家宽留位（手动选中不占预留、优先照发）；注入日志报实际注入数与跳过原因（预算满/重复或无效），nodes.json 读取失败、无载体组、无自动住宅组未注入全部明说，不再静默、不再假报打算发的台数。
- `/etc/config/homeip` 从未预置、没有 config 段时 `uci set` 直接失败被 `-q` 吞掉：dial 存不上，阶段2直连实际仍用 WARP 前置试，status 拨号模式永远 WARP 前置。homeip.sh 入口与 set_cfg 先 ensure_cfg 建文件与 config 段，dial/enabled/cap/cc 真能存；connect 拉清单后写 updated_at（旧版只 update 写，status 上次更新永远从未）。
- 国内直连与 nftables 不动，零新内核。本地测试 PASS，真机待终端验证 connect 两阶段与家宽实际注入。

## lee-20261227.30（2026-12-29，homeip 验活防假通过）

- connect/verify 验活改查家宽节点本身：Clash API 9097 里发出家宽 tag 的 urltest 延迟为正数才算活，出口 IP 再与活台对 /24 佐证。旧版只经 5330 查出口，家宽全死回退载体时出口照样通、会假报「已连上」（与直连谷歌假通过同性质），已根治；verify 明说出口是回退的、不算家宽连上。
- last.txt 记真正活的那台（旧版记试连名单首台，窗口 offset>0 时记错台）；试连窗口到名单尾停、不取模绕回重复试前几台，名单比上限短时 connect 到尾即停。connect 每窗口最多轮询约 60 秒等 urltest 首测。
- 国内直连与 nftables 不动，零新内核。本地模拟：家宽全死+出口通判死、第二台活选对台记 last；真机待终端验证。

## lee-20261227.29（2026-12-29，homeip ucode 语法修复）

- 真机 .28 connect 报 Syntax error：homeip.uc pem_block 用了 JS 的 `new RegExp`，ucode 不支持。改字符串查找（index/substr）取 ca/cert/key/tls-crypt/tls-auth 块；全文件扫 JS 语法无其他处。ucode 语法门扩到 homeip.uc payload，防再犯。

## lee-20261227.28（2026-12-29，homeip 还原 laobing 上游）

- 读上游 v0.6.15 源码（app/nodes.go + main.go 两阶段）还原口径：六源原样（官方 + zjh012600.github.io 镜像等）并行竞速先到者胜、直连全拦改经主代理组拉、缓存兜底；评分降序底序、点选/上次连通排第一、443 端口优先、同 /24 打散、AUTH 黑名单沉底不删、只试 proto tcp。
- 一键连接两阶段：阶段1 WARP 前置拨号（detour 🚀节点选择）试 10 台，整阶段不通回退阶段2 直连拨号试 8 台（无 WARP 前置也是家宽出口，生成器 dial=direct 不设 detour）；同时只发 3 台，换台轮转试连窗口，真出口验活以经核心出口 IP + generate_204 为准，连通记 last.txt 下次排第一。
- LuCI 家宽节点页：一键连接/换下一批台按钮、评分/端口列、按评分排序、试连第 N 台状态；上限标签改 1–3，优先国家空=按评分。国内直连与 nftables 不动，零新内核。

## lee-20261227.27（2026-12-29，homeip 混合方案）

- 家宽上限改 3（最多3条隧道，endpoint注入零新内核）、一键连接自动换台回退（健康门）、导入链接多协议解析（vless/vmess/hy2/tuic/anytls/ss/trojan/socks5/订阅）、真连接测速（经核心generate_204计时）、国内直连不动。

## lee-20261227.26（2026-12-29，隧道总数硬上限）

- lee 要求必须限制同时运行隧道数量：`hp_tunnel_total_cap` 默认 36、面板可调（0=不限逃生口），载体+住宅+家宽共用预算、已发 endpoints 计入，优先级手动选中>自动优选>常驻>家宽，超限截断不发。生成日志报隧道总数/上限。

## lee-20261227.25（2026-12-29，homeip 第二版：节点浏览器合并）

- 合并 boat VPNGate 节点浏览器浏览筛选进 LuCI「家宽节点」页：全量节点浏览（本地清单 browse.json 前 200，不依赖在线 Worker）、国家下拉筛选、延迟/速度/国家排序、搜索、一键加入自动组（pin 优先注入，/etc/homeip/pinned.txt）、黑名单按钮。
- 解析器 HP_HOMEIP_V2：pinned 节点最优先选中，输出 browse.json（host/ip/国家/延迟/速度/pinned/selected）；homeip.sh 新增 pin/unpin，立即重选并重生成 HomeProxy 配置。自动组总量仍 ≤24，国内直连与 nftables 不动。

## lee-20261227.24（2026-12-29，homeip 家宽节点第一版）

- 新项目 homeip（借 laobing-homeip 思路自写，零新内核、无 VPS 配对）：独立服务 `/etc/init.d/homeip` + `/usr/libexec/homeip/`，六源轮换经主代理拉 VPNGate 清单，解析排序（优先国家默认 JP,KR、ping 升序）、黑名单 `/etc/homeip/blacklist.txt`、临时 `/tmp/homeip`、缓存兜底。
- 节点以 OpenVPN endpoint 注入 HomeProxy「⚡ 自动住宅出口」，detour 改写 🚀节点选择（WARP 前置拨号）；上限 `hp_homeip_cap` 默认 12（最大 24），自动组总量仍 ≤24，家宽占位、WARP 住宅补其余。无载体组不注入。
- LuCI 中文页「家宽节点」：列表/国家筛选/启用/上限/优先国家/更新清单/出口验活（经核心查出口 IP）；测速切换复用 urltest/selector。国内直连与 nftables 不动。

## lee-20261227.23（2026-12-28，关键组密探根治上游假死）

- 真机根因：上游 MASQUE_H2-5 真死，探活间隔 48m 滞后拖死住宅全组 65535。关键组 main-out/⚡自动选择/⚡自动住宅出口改 5-10m 错峰密探、idle 30m 不停、tolerance 50、中断现有连接快速切换；其余组保持 45-70m 省 CPU。

## lee-20261227.22（2026-12-28，修 .21 门控变量作用域）

- 修复 `.21` 的 `HP_GATE_NO_SHARED_PROBE_V1` 在共享测速循环里读取 `hp_warp_gate_tag` / `hp_ai_gate_tag` 报 `Reference error: access to undeclared variable` 导致配置生成失败、核心停跑：两个 tag 改为顶层声明，CHAIN_DETOUR 块内只赋值。门控保持 fallback 2 成员，载体 12 / 自动组 24 / 落地 24 不变。

## lee-20261227.21（2026-12-28，健康门不被共享测速展开；载体12/自动组24/落地24）

- 真机发现「🏠 AI 住宅优先出口」被 HP_SHARED_PROBE_V1 展开成 selector 12 成员、默认固定日本住宅-1：门成员含普通代理组 app-ai_noncn-out，非纯隧道，零额度共享测速把 fallback 展平，住宅全死不自动回退。修：主门与 AI 门按 tag 排除共享测速候选，保持 fallback[⚡自动住宅出口, 回退组] 2 成员；成员组各自测速不变。
- lee 定版尺寸：载体自动组上限 12、自动住宅组 24、落地常驻 24（住宅常驻默认 8→24，面板默认同步 24；已填值不覆盖）。endpoints 约 36。
- 端到端回退（杀住宅切载体/AI 组、恢复切回）待真机验证。

## lee-20261227.20（2026-12-28，无感流畅定版：endpoints 只发优选+选中+常驻）

- lee 定版无感流畅优先。真机 .19 排查：130 个 endpoints（awg64+warp42+openvpn24）常驻握手保活+多层转发，核心 71–88% CPU、负载约 5.0；探活 46–51m 不密，调上限/间隔无效（上限只截自动组名单，载体先全量发出）。
- 生成逻辑改：载体只发自动优选（上限默认 12）+当前手动选中（主节点/已被分流引用），其余不发不常驻；落地只发住宅常驻+当前选中，自动住宅组即已发常驻。面板节点列表仍全量可见，选为主/分流节点后下次生成即发出；选择器只列已发出的。
- 住宅常驻默认 4→8（载体 106→12 省下的预算补住宅池，面板已填值不覆盖）；hp_warp_resident=0 时自动组 24 全发，hp_warp_carrier_cap=0 时载体全发（手动全量逃生口保留）。
- 模拟 endpoints：130 → 约 20（载体 12 + 住宅常驻 8，另加当前选中若不在优选内）。真机负载待复测。

## lee-20261227.19（2026-12-28，fallback 字段/四项常显真因/降载）

- 真机 .18 体检：AI 门控组 Invalid，核心 6.2.1 报 unknown field blacklist_timeout。去掉全部 6 处生成点（住宅门/AI 门/OpenVPN 两组 + 上游主节点/分流 fallback 同病），fallback 按序试、恢复自动切回不变。
- 四输入框仍不显示真因：常显区与自动测速池同在 cards 卡片 wrap 内，池隐藏时 cards 整卡隐藏。cards 改为 wrap 含常显区不藏；selector 常显区丢失时重建。两份 payload 同步。
- 降载（真机负载 5.5、核心 67% CPU）：载体自动组上限默认 24→12、住宅常驻默认 8→4（面板已填值不覆盖）、住宅探活 10m→30m、载体/前置/OpenVPN 组探活 30m→60m、闲置组 idle_timeout 30m 停探。

## lee-20261227.18（2026-12-28，住宅四项设置常显）

- 真机 .17 复查四输入框仍无：四项只挂在自动测速池卡片内，主节点非自动测速时 syncPool 整池隐藏。改为四项只在主节点池生成并移到池外「住宅落地设置」常显区（两份 payload 同步），主节点切手动也不藏。

## lee-20261227.17（2026-12-28，AI 住宅不通回退指定 AI 组）

- AI 服务组 app-ai_noncn-out 不再被住宅改写删除；新建「🏠 AI 住宅优先出口」fallback[⚡自动住宅出口, app-ai_noncn-out] blacklist 45s，AI 规则指向它。住宅全死回退 lee 指定 AI 节点组，不再回退未实测的 WARP 载体组。主流量门控不变；AI 组不存在/main/direct 时维持现状。

## lee-20261227.16（2026-12-28，修面板住宅输入框隐藏）

- 住宅落地总开关/优先国家/载体自动组上限/住宅常驻数四项复制 capBox 样式带 display:none 且从不解除，面板永远看不到；改为复制时去掉 display:none（两份 payload 同步）。

## lee-20261227.15（2026-12-28，修 hp_warp_cc ucode 方法调用）

- generate_client.uc hp_warp_cc 解析由 .split/.map/.filter 方法调用改为 ucode 全局函数 filter(map(split(...)))；真机 .13 曾因此 Reference error 配置生成失败。

## lee-20261227.14（2026-12-28，muse-rule stage 测试同步 arena）

- test-muse-rule.py 两处断言同步 .10 arena.ai 入 Muse 专组（muse-domains-route 恒含 muse.ai+arena.ai，22 域名用例期望 23）；生成器功能不变。修 run 52215039727 QEMU stage 失败。

## lee-20261227.13（2026-12-28，编译校验标记同步）

- build.sh 界面层校验 HP_AI_DOMAINS_V4 同步为 V5（arena/muse 专组已升 V5，功能不变），修 run 52155979390 校验失败。

## lee-20261227.12（2026-12-28，一次性收尾优化）

- 面板新增住宅落地总开关（`hp_warp_landing`，默认开）。
- 安装时停用旧 `hp_residential_health.sh` guard（改名保留），fallback 门控接管防打架。
- 住宅 urltest 10 分钟/tolerance 50/interrupt，fallback blacklist 45 秒，假死恢复更快。

## lee-20261227.11（2026-12-28，无感流畅优化）

- 载体自动组上限默认 24（UCI `hp_warp_carrier_cap`，0=全量）：按测速记录优选、AWG/MASQUE_H2/H3 轮转保底各协议；手动节点选择保留全部载体。
- 住宅自动组仍 24（日韩优先补满），常驻仅优先国家前 8（UCI `hp_warp_resident`，0=全常驻），其余 on_demand 选中唤醒。
- urltest 探活间隔拉长错峰 45–70 分钟、idle 120 分钟；fallback 健康门控保留。
- 面板新增载体上限/住宅常驻数输入框。

## lee-20261227.10（2026-12-28，arena.ai 分到 Muse AI 专组）

- arena.ai 及子域改走 Muse AI 专组（与 muse.ai 同组，DNS+路由双优先于 AI 服务住宅改写/AI_仅IPV4/CF 直连）；住宅日本出口被 Cloudflare 拦截。无 Muse 组时回退 AI 服务组。

## lee-20261227.9（2026-12-28，住宅自动出口日韩优先）

- 新增 UCI `hp_warp_cc`（默认 `JP,KR`，空=全部原排序）：自动住宅出口指定国家住宅优先全取，不足按原排序补其他住宅到 24，常驻范围同步；订阅仍全量导入，手动落地选择保留全部。
- 面板新增「住宅自动出口优先国家」输入框（中文说明，保存并应用生效）。

## lee-20261227.8（2026-12-28，探活 DNS 循环依赖修复）

- 新增独立 `probe-dns`（8.8.8.8+1.1.1.1 TCP，detour 🚀 节点选择载体）：探活域名（gstatic/google/youtube/cp.cloudflare）解析不再走 main-dns（其 detour 为 main-out/住宅门控，urltest 探活先要解析、解析又等探活选出口，循环依赖致 empty result 全体 65535 假死）。
- 探活域名 reject AAAA（query_type 28/64/65）强制 IPv4，避免住宅 block_ipv6 拒拨。
- 无节点选择（无 WARP）时回退 main-dns，不生成悬空引用；probe-dns 已存在不重复添加。

## lee-20261227.7（2026-12-28，住宅健康门控 + 探活错峰）

- 健康门控回退：新增 fallback 组「🏠 住宅优先出口」=[⚡ 自动住宅出口, 🚀 节点选择]，🏠 落地选择默认与 AI 服务规则改走门控组。住宅通永远走住宅（fallback 按序，不像 urltest 混组按延迟选载体）；住宅全死拨号失败自动切节点选择，blacklist 2 分钟后重试住宅、恢复自动切回。主出口不再走死链。
- 探活错峰：全部 urltest 组间隔按组名错峰 30–44 分钟（原统一 30 分钟同步探活），idle 90 分钟，减轻 RT-AC42U/DNS 同步风暴与 65535 假死。
- 探活 DNS：www.gstatic.com/www.google.com/www.youtube.com/cp.cloudflare.com 解析直走 main-dns，不经国内 evaluate 链，避免国内解析空结果拖死全体探活。
- 握手分批：核心 OpenVPN 端点无延迟启动字段，未硬改；24 常驻保留，靠探活错峰+门控兜底。面板断开统计：现有 sing-box 面板无断开次数数据源，本版不做。

## lee-20261227.6（2026-12-28，合并 hp_chain 映射与 ping 兜底）

- 以 feature `02965515` 为基吸收对方路由器侧改动：`hp_chain_sub.uc` 两条 OpenVPN 路径补 `tls-crypt-v2` 映射（Clash YAML 与 .ovpn 解析）与 ping/ping-restart 映射；`update_subscriptions.uc` ping 改为订阅值映射、缺失兜底 10s/60s，不写死覆盖。
- on_demand 口径统一：仅自动住宅组 24 个常驻，其余落地（含 hp_chain）保持按需，不全关。
- 对方 .5 未推仓库（rules 仍 `5c834485`），按描述在 feature 侧实现；层号升 `.6` 避开两边 .3/.5，manifest/theme 哈希同步，diff 保持 `-U0`。
- test-warp-residential 断言适配并入 test-warp-selector。

## lee-20261227.3（2026-12-27，去除 OpenVPN 本机中转、住宅落地常驻）

- lee 真机验证：面板「OpenVPN 前置本机中转」没开、24 个住宅落地仍全 65535ms，同一订阅在 FlClash 客户端住宅 OpenVPN 全活（139–397ms）。按 lee 指令全部去除冲突层，只保证 WARP 订阅链路与上游一致：删除 `HP_OVPN_RELAY_V1` 本机 socks 中转整段、面板 `hp_ovpn_relay`/`hp_ovpn_front_exclude` 开关与卡片行引用（核心已打 `HP_OVPN_DEADLINE` 补丁，detour 直连前置；只保留 `auth_retry=nointeract` 默认）。
- 落地 detour 改回上游 `dialer-proxy` 原值 `🚀 节点选择`（selector，默认 `⚡ 自动选择`），不再改写到 urltest 组。
- `⚡ 自动住宅出口` 固定 24 个住宅落地改为常驻连接（`on_demand=false`，如 FlClash），不再 24 路按需并发握手被探活判死；其余落地保持按需。24 条常驻隧道占内存，真机需盯可用内存。
- OpenVPN 导入补字段映射：`ping`→`ping_interval`、`ping-restart`→`ping_restart`、`tls-crypt-v2`→`tls.control_wrap.type=tls_crypt_v2`（sing-box openvpn-client 选项均支持）。
- 界面层版本升到 `lee-20261227.3`；清单哈希同步：`generate_client.uc` `cf1bde4b…`、`update_subscriptions.uc` `060d2b37…`、`client.js` 目标 `9d63dcbf…`、cards `77766094…`、theme `b019bd09…`。真机住宅是否通待验证。
- 修复 CI run 52129223523 界面层应用失败：`generate_client.uc`/`update_subscriptions.uc` 内嵌 diff 误用带 context 的格式（引擎只认 `-U0`，context 行直接判补丁应用失败），重新生成 `-U0` diff；`client.js` 清单目标哈希误算为无尾换行版 `df1ffa1b…`，引擎生成结果带尾换行，改为 `9d63dcbf…`。上游仍为 `homeproxy-2026.12.26-r1`，原版哈希全部复现无漂移；本地完整 stage 模拟 fresh install（55 文件）/repeat（0 更新）/verify 全过。

## lee-20261227.2（2026-12-27，住宅自动出口与 AI 组两跳链）

- WARP 审查补丁（未发布）：🚀节点选择/⚡自动选择 载体全量启用（AmneziaWG/MASQUE_H2/MASQUE_H3 全部进组，不再被 `hp_tunnel_cap` 按测速记录挤掉，完全重复与 CN 出口仍排除）；⚡自动住宅出口 固定取排序前 24 个住宅落地，机房落地只在 🏠落地选择 手动选；AI 组/主出口改写保持默认开（lee 2026-12-27 决定还原 opt-in，显式 `hp_warp_landing=0` 才关闭）；界面层清单同步上游 `homeproxy-2026.12.26-r1` 的 `client.js`（新版 LuCI Hosts 兼容块）。
- 修复载体全量改动误删 `generate_client.uc` 中主出口改写 `if (hp_warp_on && hp_main_auto && config.route)` 的闭合大括号（CI run 52102820508 stage 测试 `Muse AI 独立出口 stage 测试失败`，生成器语法错误 `Expecting '}'`）；恢复大括号并同步界面层 diff 与清单哈希（`generate_client.uc` 目标 `b73521adca591e62f0d4401a399df3ea43dc522947339452c6b11d5c5f50dc0b`）。
- CI precheck 新增 ucode 语法门（`HP_UCODE_SYNTAX_GATE_V1`）：现编 host ucode（pin `c26214c6`）对 `generate_client.uc`/`update_subscriptions.uc` 做 parse-only 校验（import 用自动生成 stub 满足），语法错误在 precheck 直接失败，不再等 build stage 才爆。
- 修复 `HP_CHAIN_DETOUR_V1` 在上游把空 `config.endpoints` 归一化为 `null` 之后又重建为 `[]`，无端点配置（`main_node=nil`）与上游原版不再逐字节一致（CI run 52105521236 stage 测试 `安装后生成器/DNS loopback stage 测试失败`，断言 `run(db)==run(db,scripts=baseline)`）；写 `hiddify-core-c.json` 前恢复空 endpoints 归一化，同步界面层 diff 与清单哈希（`generate_client.uc` 目标 `0bdccd2982177a47306d7050dbb1636a49d783a1e827bb18c70848fd82a3f0aa`）。

- `generate_client.uc` 新增 `⚡ 自动住宅出口` URLTest 组，自动选择 24 个住宅落地节点（`https://www.gstatic.com/generate_204`，30 分钟间隔）；所有落地节点经 `⚡ 自动选择`（WARP 载体）形成两跳链。
- AI 服务规则改走 `⚡ 自动住宅出口`，移除重复的 `app-ai_noncn-out` 组；`🏠 落地选择` 默认选 `⚡ 自动住宅出口`，其成员顺序为 `⚡ 自动住宅出口` → `🚀 节点选择` → 24 个具体落地节点。
- HomeProxy 节点列表可直接选择具体落地节点作为主节点；主节点为 URLTest/故障转移/负载均衡且未显式关闭 `hp_warp_landing` 时，主流量出口使用 `🏠 落地选择`。
- 修复 OpenVPN 落地 endpoint 泄漏内部字段 `hp_landing_cc`（`hp_masque_node` 清理 `hp_*` 字段，`hp_masque_from_object` 跳过该字段），避免核心报 `unknown field "hp_landing_cc"`。
- 界面层版本升到 `lee-20261227.2`，清单目标哈希同步更新：`generate_client.uc` 为 `cf634a922740fcf6c56cedd3804df56cdf787ff787893b82c0c06a10004e6c23`，`update_subscriptions.uc` 为 `3f2efdb1a70c56c1a013e880b81f0beb3625e64ee2a146c6aa835749f13a84c3`，两个 `homeproxy-theme.js` 副本为 `3a73f1e8fa8aa5e5ae7b78cfd4ab29d75a344b35833ba4d0308a2c65d7be91cc`。

## lee-20261227.1（2026-12-27，WARP.yaml 订阅导入与落地链）

- 修复 `update_subscriptions.uc` 内嵌补丁的语法损坏：`/* HP CLASH YAML end *` 未闭合、残留冲突标记 `>>>>>>> ...`，导致订阅更新脚本自 12 月 23 日起无法解析；同步修正 Clash 行内映射解析中 `:]` 字符类导致 `amnezia-wg-option` 键解析失败的问题。
- Clash YAML 导入支持 `peers:` 列表和 `amnezia-wg-option`，生成 hiddify-core 的 `awg` 端点（含 `awg` 参数）；WARP.yaml 中 64 个 AmneziaWG 节点不再被跳过。
- 落地节点（OpenVPN）导入时统一改名并排序：`<国旗> <中文国名>-<住宅|机房>-<序号>`，按国家代码升序 → 住宅先于机房 → 序号数值升序；保留 `hp_landing_cc`。
- `generate_client.uc` 新增 WARP 选择器：`⚡ 自动选择`（WARP 载体，受 `hp_tunnel_cap` 限制）、`🚀 节点选择`（默认 `⚡ 自动选择`）、`🏠 落地选择`（首项 `🚀 节点选择`，之后按排序列出落地节点）；同订阅无 detour 的 WARP/AmneziaWG 端点可作链式前置载体。
- 界面层版本升到 `lee-20261227.1`，清单目标哈希同步更新：`generate_client.uc` 为 `8daf8399add4a715aee60ff2be4683bc23519106092abc7e50ebb4cdef72c5c4`，`update_subscriptions.uc` 为 `c6bff8f2a94d93e1683abdec226a5f8fb586e3c495ca76c4acad30b92b96ce61`。

## lee-20261224.3（2026-12-24，恢复节点域名下划线校验）

- CF 优选 IP 页面新增「增强选项（15 项）」页签：`custom/cfip-overlay/ui/16-enhance-tab.pl` 在构建时把 15 项叠加功能的开关和参数加到 `main.js`，可在页面手动选择，保存并应用后生效；`build.sh` 与 `tests/test-cfip-overlay.sh` 同步应用界面补丁并检查 15 项键名。
- 修复 CFIP 页面下拉选项看不清：原生 `<select>` 选项继承了浅色 `-webkit-text-fill-color`，在浅色选项背景上几乎不可见；界面补丁追加 `cfip-enh-select-options` 样式，把下拉选项改为深色背景和浅色文字，青碧主题同步适配。
- 主题徽标版本改为与界面层一致的 `lee-20261224.3`（`homeproxy-theme.js` 两个副本），同步更新清单哈希为 `cf2cf3d1415f7f11f95aaaf5c2fd801c96aa4f891ae431376580c57d1e4d884c`。
- 新增 `HP_SIDEBAR_CLEAN_V3`：Vantage 侧边栏不再重复显示 HomeProxy 的四个页签（客户端设置 / 节点设置 / 服务器设置 / 服务状态），保留 Vantage 其他页面子菜单。
- 界面层重建时丢失了 `hp_node_sets.uc` 的下划线校验修复：`bad_host.example.com` 被生成 dnsmasq `nftset` 行，导致 CI stage 测试 `test-node-sets.py` 失败。现恢复正则为 `/^[a-z0-9][a-z0-9.-]*$/`，同步更新界面层清单哈希为 `b547b609333fd226ce1d7d71b1f33bad2e4b2ab0b576f6e56ea12979170e1690`，界面层版本升到 `lee-20261224.3`。

## lee-20261224.2（2026-12-24，核心国内直连兜底位置修复）

- 修复 `HP_CN_CORE_FALLBACK_V3` 在界面层重建后丢失的问题：`generate_client.uc` 的国内 IPv4 兜底（`fzxb-cn4` + `manual-cn-ip-v4`）重新放到全部应用分流规则和 `customsite` 规则之后（`hp_fb_at = length(config.route.rules)`，再 `splice` 插入），不再停在 sniff 后的域名规则之后。界面层版本升到 `lee-20261224.2`，清单目标哈希更新为 `82060de9e381ff03741ccb898938ac3900d13d28dd580fa013b31657e43ef3e3`。
- 预检测试 `tests/test-cn-ip-firewall.py`、`tests/test-cn-direct-order.py` 新增断言，要求兜底规则位于规则末尾且不含旧的域名规则截断逻辑，避免再次被界面层重建回退；`tests/test-installed-generator.py` 的 stage 断言（兜底在所有应用规则之后）保持不变。

## lee-20261223.8（2026-12-23，hiddify-core 跟随最新上游）

- HomeProxy 不再固定 hiddify-core 6.1.1：`build.sh` 每次构建先读 `hiddify/hiddify-core` 最新稳定 release 标签（接口失败时退回 `git ls-remote` 标签排序，当前为 v6.2.1），把 XiaoHaiSly `hiddify-core/Makefile` 的 `PKG_VERSION` / `PKG_SOURCE_VERSION` 改写为目标版本后再编译；需要复现旧版时用 `HIDDIFY_VERSION` 或 `HIDDIFY_SOURCE_VERSION` 覆盖。
- 自定义补丁 `custom/hiddify-patches/`（OpenVPN 读超时修正、URLTest 一次性切换 `SelectOutbound`）已核对可干净应用到 v6.2.1 配套的 `hiddify-sing-box` 子模块；构建仍逐个校验补丁 `Applying` 与目标文件，上游改动不兼容时在编译阶段失败。
- 修复上一提交引入的测试缩进错误：`tests/test-installed-generator.py` 的 customsite IP / 中国直连兜底断言原本落在 `for mode` 外层内，会在 `global` 模式也要求 `fzxb-cn4` 兜底规则（CI stage 测试 `StopIteration`）；现改为单独用 `bypass_mainland_china` 配置断言。
- CF 优选 IP 叠加 15 项（CFPilot + Next_Kit 能力、零边缘脚本约束）、`mcis` ARMv7 扫描器与 HomeProxy 界面增强层均保持不变。
- CI 构建日志写入 `out/logs/build-console.log` 并随 artifact 上传，失败时可看到完整 stage 校验输出。
- 修复 `tests/test-nft-order.py` 的 nft 集合解析：`elements = { 1.2.3.4, 103.192.212.176 }` 单行逗号写法原先被当成一个元素；ARM 冒烟测试现在打印实际 hiddify-core 版本。
- 修复 `tests/test-node-sets.py` 的 uci 模拟模块：原先误把 JSON 当文件名传给 `readfile()`，改为直接注入对象字面量。
- 收紧 `hp_node_sets.uc` 域名校验：域名不再允许下划线（`bad_host.example.com` 被跳过），同步更新界面层清单哈希。

## lee-20261223.7（2026-12-23，构建与路由器实测修复）

- 修复 hiddify-core 源码拉取：上游 `hiddify/hiddify-core` 已没有 `v6.1.1` 标签（GitHub tags 只剩 v6.2.x 及更早版本），CI 在 `git checkout v6.1.1` 处失败。确认 `release: version 6.1.1` 提交 `ef629969239f5fbe39dbe6877e41493f957f38ca` 仍在 main 历史且位于 `v6.2.0` 之前，自定义补丁对配套 `hiddify-sing-box` 子模块可干净应用；`build.sh` 新增 `HIDDIFY_SOURCE_COMMIT` 把 `PKG_SOURCE_VERSION` 固定到该提交，`PKG_VERSION` 仍为 6.1.1。
- 修复 15 cgroup v2 旁路在路由器上的无效匹配：实测本机内核（6.12.122）不接受 `socket cgroupv2` / `meta cgroup` 匹配（普通 `meta l4proto tcp` 计数正常，cgroup 规则计数始终 0），且 `cfip-cgroup-bypass` 原先无论匹配是否有效都报告成功。现在 `cfip-cgroup-bypass add` 会从 cgroup 内发一个短 TCP 连接并检查 nft 计数器，未命中则删除 cgroup 规则、ip rule 与空目录，回退 `cfip-bypass` 的 SO_MARK 放行并返回 3；`15-cgroup.pl` 改为先让 helper 自检通过后，再把进程写入 `cgroup.procs`。
- `cfip-cgroup-bypass` 的输出链匹配从只认 `homeproxy*` 扩展为 `homeproxy / openclash / clash / passwall / pw_ / psw / singbox / sing-box / mihomo / v2ray / xray` 前缀的 output 基础链，便于同一套旁路适配其他代理插件；不触碰 fw4 主链。
- CI 预检新增 `tests/test-cfip-overlay.sh`，构建前先验证 01-15 补丁、rootfs 脚本与 ucode 辅助函数顺序。

## lee-20261223.6（2026-12-23，CF 优选叠加：ucode 验证与审查修复）

- ucode 验证：在路由器 ucode 上对解包后的 base 与 01-15 每个累积补丁阶段执行 `ucode -c`，全部通过；进一步用真实 `ucode` 运行 `status` 与辅助函数测试时发现，ucode 按源码顺序解析顶层函数，原先插在文件末尾的 `ov_*` 辅助函数会被更早的函数调用时报未定义。已把全部 `ov_*` 辅助函数移到 `ranges_for` / `score_ent` 之前（依赖的 `flag` / `runhist_load` 已在其前定义），06 改为内联判断不再提前引用 `flag`；测试新增 `tests/check-cfip-ucode-order.pl` 防止回归。
- 修复 03 多 IP 模式：分配阶段（`fams[].count` 与摘要日志）也改用 `ov_dns_want`，`dns_mode single` 或 `max_records` 上限真正作用于分配数量，不再只限制写 DNS 前的数量。
- 修复 08 / 12 直连探测：`CFIP_MARK=... curl` 对 curl 无效，新增 `rootfs/usr/bin/cfip-mark-curl`，在临时 nftables 表里只对目标候选 IP 的 TCP/443 设置 `meta mark`，探测/解锁在 HomeProxy 重定向环境下也走直连；08 遇到旁路不可用时保留候选（不误删），12 回退普通 curl。
- 修复 15 防火墙面重叠：新增 `rootfs/etc/hotplug.d/firewall/99-cfip-cgroup-bypass`，防火墙重载后重新安装 cgroup v2 放行规则（`bypass_mode=mark` 时跳过）；`cfip-cgroup-bypass` 增加标记格式校验、动作校验、`ip rule` 幂等检查，并继续以 SO_MARK 兜底。
- 输入与注入加固：02 校验 Telegram token/chat 与 Pushplus token；04 校验 `gh_token` / `gh_repo` / `gh_branch` / `gh_path` 并拒绝 `..`；14 收紧 `panel_url` / `panel_token` 格式；13 校验 IPv4 每段 0-255、IPv6 字符与前后缀长度；12 过滤解锁结果里的 IP 字符；临时请求文件用后删除。
- 性能：11 Rill 学习把 `/etc/cfip/rill.json` 改为每进程只读取解析一次（`OV_RILL` 缓存），避免 `score_ent` 重复读 Flash。
- 测试与构建检查：`tests/test-cfip-overlay.sh` 与 `build.sh` 增加新脚本、hotplug、分配上限、直连 helper 与 shell 语法检查；preflight 检查新增 hotplug 脚本。

## lee-20261223.5（2026-12-23，CF 优选叠加：基础机制）

- 新增构建期 CFIP 叠加机制：`install_cfip` 在内嵌插件解包后按文件名顺序执行 `custom/cfip-overlay/*.pl`（perl 精确替换，锚点找不到直接失败），并复制 `custom/cfip-overlay/rootfs/` 下的附加文件到固件；`preflight` 检查补丁与脚本语法。新增 `tests/test-cfip-overlay.sh`，在无 ucode 的主机上解包、打补丁并检查配置和源码标记。
- 第一梯队 01：Scoped API Token（`01-scoped-token.pl` + `option api_token_scoped`）。填了 scoped（DNS:Edit 最小权限）token 时 `loadcfg` 优先用它，留空回退全局 `api_token`；不使用 scoped token 时行为不变。
- 第一梯队 02：Telegram / Pushplus 通知（`02-notify.pl` + `notify_on` / `notify_tg_token` / `notify_tg_chat` / `notify_pushplus_token`）。优选和自动替换结束后通过 curl 发送域名与在用 IP 摘要；`notify_on '0'` 或 token 留空时不发送。
- 第一梯队 03：多 IP 模式（`03-dns-mode.pl` + `dns_mode` / `max_records`）。`dns_mode single` 时每个域名只写 1 条记录；`multi` 时仍按 `v4_count` / `v6_count` 分配，但不超过 `max_records` 上限。
- 第一梯队 04：GitHub REST API 同步（`04-gh-sync.pl` + `gh_sync` / `gh_token` / `gh_repo` / `gh_branch` / `gh_path`）。优选结束后把域名、优选池和运行历史摘要经 GitHub Contents API 提交（先读 sha 再 PUT，自动去重）；默认关闭。
- 第一梯队 05：TLS 感知健康检查（`05-tls-monitor.pl` + `mon_tls_sni 'cloudflare.com'`）。监测阶段把指定 SNI 追加到待测主机列表，继续走 mcis `-strict` 的完整 TCP + TLS ClientHello 校验，替代纯 TCP 存活判断；不发起下载或 WebSocket。
- 第二梯队 06：探测/下载分离管道（`06-probe-split.pl` + `probe_separation '1'`）。前段存活与 SNI 校验只走候选 IP 直连到 `probe_host` 的 `/cdn-cgi/trace`（不下载数据）；只有通过筛选的候选才用 `speed.cloudflare.com` 做稳态下载测速，不占用自建/边缘测速源。
- 第二梯队 07：WS 403 三轮 /24 展开的零边缘实现（`07-expand24.pl` + `expand24 '1'`）。不启用受控增强 WebSocket，改为把在用 IPv4 地址所在 /24 加入扫描网段，继续由 mcis `-strict` 的完整 TCP + TLS + 接入检测剔除 403/5xx 死 IP。
- 第二梯队 08：1034 死 IP 过滤（`08-trace1034.pl` + `trace_reject_1034 '1'`）。写 DNS 前对候选做一次带 SO_MARK 的直连 `/cdn-cgi/trace` 校验，返回 error 1034 或缺少 `ip=` / `colo=` 的候选直接剔除，不写入 DNS。
- 第二梯队 09：多流并行下载（`09-multi-stream.pl` + `stream_cap '16'`）。稳态测速与确认测速的并行流数由 `speed_connections` 决定并限制在 1-16 与 `stream_cap` 以内，避免单流 BDP 瓶颈；仍由 cfip-steady-curl 统一记流量账本。
- 第二梯队 10：自适应测量（`10-adaptive.pl` + `adaptive_mode 'guarded'`）。`shadow` 模式只用测速前字段（延迟/TLS/首字节/TCP/SNI），忽略速度与稳定性；`guarded` 模式缺 mbps 或延迟证据时该项得 0 分；`off` 保持原行为。
- 第三梯队 11：Rill Shadow 候选学习（`11-rill.pl` + `rill_on '1'` / `rill_max '200'`）。每次成功后把入选 DNS 的 IP 写入 `/etc/cfip/rill.json`（按次数排序，上限 `rill_max`）；评分时只给历史入选过的 IP 最多 +5% 辅助加分，不改变任何安全校验与准入条件。
- 第三梯队 12：ProxyIP / 媒体解锁探测（`12-unlock.pl` + `rootfs/usr/bin/cfip-unlock` + `unlock_on` / `unlock_targets`）。开启后优选结束用当前 DNS 在用 IP 对 YouTube / Netflix / Disney+ / TikTok / ChatGPT / Gemini 做真实 TLS 直连探测（`curl --resolve`），结果写 `/etc/cfip/unlock.json`；默认关闭，不增加常态请求。
- 第三梯队 13：ASN CIDR 精准扫描（`13-cidr-scan.pl` + `scan_cidrs ''`）。`scan_cidrs` 填逗号/空格分隔的 IPv4/IPv6 CIDR（例如某运营商 ASN 的网段），`ranges_for` 会按地址族校验并追加到扫描范围；留空时保持官方网段范围不变。
- 第三梯队 14：众测面板集成（`14-panel-upload.pl` + `panel_upload` / `panel_url` / `panel_token`）。开启后优选结束把结果摘要（网络档案、DNS 在用 IP、优选池、运行历史）POST 到指定面板，可选 Bearer token；默认关闭。
- 第三梯队 15：cgroup v2 强制直连旁路（`15-cgroup.pl` + `rootfs/usr/bin/cfip-cgroup-bypass` + `bypass_mode 'auto'`）。优选/替换进程启动时把自己加入 `/sys/fs/cgroup/cfip-bypass`，`cfip-cgroup-bypass` 在 HomeProxy 本机出站链头部插入 `socket cgroupv2 level 1 "cfip-bypass" return`，并加 `ip rule fwmark` 直连路由；内核无 cgroup v2 或规则插入失败时自动回退现有 `cfip-bypass` 的 SO_MARK 放行，`bypass_mode 'mark'` 可强制只用旧方式。
<!-- CFIP_OVERLAY_CHANGELOG_END -->

## lee-20261223.4（2026-12-23，界面层 lee-20261223.3）

- CF 优选 IP 叠加方案落地（`custom/cfip-user-config`）：保留 CFPilot（xmwengxing/CFPilot）和 Next_Kit（PAICNI/Next_Kit）两套仓库的能力，把配置锁定为**零边缘脚本模式**：
  - 探针只用 `probe_host` 的 SNI/主机名（TLS SNI + HTTP Host），不要求部署 Workers/边缘探针脚本；`ws_mode 'off'` 时不发起 WebSocket 升级，不消耗 Workers 10W 免费请求额度。cfip v11.18.78 启动加载时也会强制 `ws_mode=off` 并清空 `ws_path` / `probe_path` / `dl_url`。
  - 显式写入 `strict_probe '1'`（mcis 严格校验 TCP/TLS 握手）、`dl_guard '1'`（公开测速地址连续超时回退 `speed.cloudflare.com`）、`ext_via_proxy '1'`（名单拉取可走代理，探测和测速走候选 IP 直连）。
  - 已与 cfip 源码核对：稳态测速（`speed_connections=8`、`speed_duration_ms=6000`、丢弃前 `speed_warmup_ms=1000`）、HTTP 403/429 限流提示与退避（`dl_block_wait=90`、`dl_block_retry=2`）、按实际接收数据量计时、测量数据不进结果只排序等行为都在 v11.18.78 插件内生效。
- `build.sh` 新增固件检查：`cfip-user-config` 必须保留 `ws_mode 'off'`、`strict_probe '1'`、`ext_via_proxy '1'` 和非空 `probe_host`，且不得设置非空的 `dl_url` / `ws_path` / `probe_path`；内嵌 cfip 程序必须含强制零边缘的赋值。

## lee-20261223.3（2026-12-23，界面层 lee-20261223.3）

- 内容过滤规则优先于国内直连兜底（`HP_CN_CORE_FALLBACK_V3`，`generate_client.uc`）：核心的国内 IPv4 兜底（`fzxb-cn4` + `manual-cn-ip-v4`）从紧跟 `sniff` 之后移到全部应用分流规则和 `customsite` 规则之后。这样带 IP 规则集的代理/拒绝规则（Cloudflare、Google、Telegram、Twitter、广告拒绝等）命中国内集合内的 IP 时先按规则处理，未被任何规则命中的国内 IPv4 才直连兜底；核心仍不生成国内 IPv6 直连。
- 防火墙国内直连优先于强制代理源规则（`HP_CN_IP_RULE_PRIORITY_V2`，`firewall_post.ut`）：Redirect、TProxy、TUN、OUTPUT 四条决策链里，国内目的地 return（`wan_direct` → 国内 IPv4/IPv6）排在强制代理源规则（`lan_global_proxy_*`）之前；`wan_proxy` 仍排在最前，节点地址和节点域名进入该集合后不会被国内直连放行；IPv6 规则始终由 `ipv6_support=1` 守卫。
- 测试：`test-cn-ip-firewall.py`、`test-nft-order.py`、`test-installed-generator.py` 改为检查兜底规则位于全部应用规则和 customsite 规则之后、国内直连 return 先于强制代理源规则、每个地址族内 `wan_direct` 先于国内直连。

## lee-20261223.2（2026-12-23，界面层 lee-20261223.2）

- 域名节点进代理集合（`HP_NODE_DOMAIN_SETS_V1`）：新增 `/etc/homeproxy/scripts/hp_node_sets.uc`，`homeproxy` 服务启动时把所有已配置节点的域名（`address` 及 `masque_json.server`，去掉重复、大小写归一、去掉末尾点和 `:端口`，跳过字面 IP、无 `type` 的节、单段名和非法字符）生成 dnsmasq `nftset=` 行，写进单独的 `node_sets.conf`（每轮重写，不累积重复行；走直连保护时和 `redirect-dns.conf`、`proxy_list.conf` 一起移走和放回）。dnsmasq 解析这些域名时把地址动态加入 `homeproxy_wan_proxy_addr_v4/v6`，配合上面的 `wan_proxy` 先于国内 `return` 的规则顺序，节点域名解析到国内段时也不会被误直连。IPv6 行只在 `ipv6_support=1` 时生成；权限只在 `bypass_mainland_china` / `global` 且启用了 DNS 转发时写入；不输出 `server=` 行，避免节点域名走核心 DNS 形成启动环路。走直连保护时 `proxy_list.conf` 整体移走和放回，这些行随之生效和暂停。
- 节点地址自动进代理集合（`HP_WAN_PROXY_NODE_AUTO_V1`，`firewall_post.ut`）：把所有已配置节点的字面 IPv4/IPv6 服务器地址（含 sing-box JSON 节点 `masque_json` 里的 `server`）加入 `homeproxy_wan_proxy_addr_v4/v6`，并与手工 `wan_proxy_*` 合并去重。实测 2 个 MASQUE 节点 `103.192.212.176` 落在中国 IPv4 集合 `103.192.208.0/21` 内，原来会被防火墙当国内地址直连；现在访问节点本身一律走代理。`wan_proxy` 规则在每条链里都排在国内 `return` 之前，所以国内集合不需要做差集。域名节点仍交给 dnsmasq 的 nftset 列表，不在这一步解析。
- 测试：`tests/test-nft-order.py` 的 UCI 替身现在支持节点节，新增断言覆盖字面 IPv4、`masque_json` 服务器、IPv6、去重，以及无 `type` 的配置和域名节点不进入集合。

## lee-20261221.3（2026-12-21，界面层 lee-20261221.3）

- 核心与内存：hiddify-core 升级到 6.1.1（HP_REF 38118b3f），删除已过时的 tailscale magicsock 补丁；HomeProxy 核心内存上限从默认 105 MiB 调整到 64 MiB（GOMEMLIMIT=64MiB），隧道测速脚本同步 64 MiB；列表种子版本升到 2026-12-21.2，`huobi.com` 加入代理 IPv4 域名列表。
- LuCI 侧边栏清理（`HP_SIDEBAR_CLEAN_V2`）：Vantage 主题会把节点页的表单标签（节点 / 订阅(...) 列表）画在侧边栏形成下拉项；HomeProxy 页面仅隐藏 `.vt-form-parent` 内的 `.vt-nav-tabs` 和展开箭头，保留 Vantage 页面子菜单与展开箭头，页内标签照常使用。
- ImageBuilder：去掉上游 IB Makefile 对不存在的 `luci-i18n-base-zh-cn` 的强制安装，消除 opkg 警告；overlay 剩余空间估算改为按 sysupgrade tar 的 kernel/root 实际大小和 RT-AC42U UBI/UBIFS 布局（963 可用 LEB，kernel 存两份）计算，默认固件约 77 MiB。

## lee-20261221.2（2026-12-21，界面层 lee-20261221.2）

**真机反馈：装了 lee-20261221.1，ECH 防护却没生效**

- 根因：安装只更新了生成器，没有重新生成核心配置。提示里让用户「在 HomeProxy 中保存并应用」，但 UCI 没改时 LuCI 根本不会触发 reload，核心继续用装 layer 之前的旧配置。用户手动删 `/etc/homeproxy/cache-gen` 并重启后，`why` 显示 ECH 外层名出口从 CN 变成 JP，huavod.com trace 变为 `loc=JP sni=plaintext`。
- 修复（`HP_INSTALL_RELOAD_V1`）：安装时如果 `generate_client.uc`、`homeproxy.uc` 或 `/etc/init.d/homeproxy` 有变化且核心在运行，自动执行一次 `/etc/init.d/homeproxy reload`。生成器的 md5 在缓存 key 里，会重新生成；运行配置没变时不重启。
- `why` 新增两项：生成器比运行配置新时提示执行 reload；显示 `hp_proxy_ipv4_only`。AAAA 为空时说明「走代理的域名只给 IPv4，属正常」。

**gemini.google.com、muse.ai 经路由器打不开（面板显示命中正确的组，但连接 0 B 后消失）**

- 根因：透明代理时，核心交给节点的是浏览器连接的 IP，不是 sniff 到的域名（hiddify-core 6.1.0 实测，旧的 `sniff_override_destination` 已被移除）。双栈电脑优先用 IPv6，而用户自建的 Cloudflare Worker VLESS 节点连不上 IPv6 目标。真机 curl 对照：经 mixed 入口交域名 200，交 IPv4 200，交 IPv6 `TLS handshake failure`。v2rayN 走系统代理，交的是域名，所以正常。
- 修复（`HP_PROXY_V4_ONLY_V1`，`generate_client.uc`）：凡是 DNS 规则会经代理服务器解析的名字（服务器 detour 不是 `direct-out`：main-dns 相关规则、分流规则自带的 DNS、非国内结果的兜底 evaluate/respond、走代理的 final），AAAA 查询都返回空的 NOERROR。客户端改用 IPv4，节点拿到的就是 IPv4 目标。国内和直连域名照旧走 china-dns / default-dns，AAAA 不受影响；全局 IPv6、防火墙国内 IPv6 直连都不变。
  - `homeproxy.config.hp_proxy_ipv4_only='0'` 关闭；未设置或为 `1` 时开启；`ipv6_support` 不为 1 时本来就只有 IPv4，不生成。
- `HP_DNS_STRIP_NODROP_V1`：只去掉某些记录类型的 DNS 规则（query_type 都在 AAAA/SVCB/HTTPS 内，包括 ECH 防护和两个仅 IPv4 名单）从 `reject` 改为 `predefined` 空 NOERROR。sing-box 的 DNS reject 在 30 秒内触发 50 次后会改成静默丢弃，而这些规则每次打开网页都会命中，客户端会卡在等 DNS 超时。广告拦截的 reject（不带 query_type）不变。

**其他**

- huavod.com 首页 Cloudflare 显示 "you have been blocked"、trace 却是 `loc=JP`：站点屏蔽了「海外视频组」当前节点的出口 IP（151.145.78.30），与路由器分流无关，要在该组换节点。

**CI**

- `tests/test-installed-generator.py`：
  - 默认开启时，所有 `route → main-dns` 规则前都有 AAAA 置空规则，末尾有兜底置空。
  - 真实核心里：代理域名的 AAAA 为空、A 正常；国内和直连域名的 AAAA 保留；非国内兜底结果的 AAAA 为空。
  - `hp_proxy_ipv4_only=0` 时 AAAA 全部保留；`ipv6_support=0` 时不生成。
  - 不再有只去记录类型的 `reject`，广告 reject 保留；HTTPS 查询返回空 NOERROR，不再是 REFUSED。
- `tests/test-ech-route-core.py` 改用 `predefined` 规则验证核心能加载。build.sh 静态检查新增 `HP_PROXY_V4_ONLY_V1`、`HP_DNS_STRIP_NODROP_V1`。

## lee-20261221.1（2026-12-21，界面层 lee-20261221.1）

**海外视频站被判成直连（huavod.com / huaren.live 显示中国国旗、视频加载失败）**

- 根因：这两个站在 Cloudflare 上，DNS 发布了 HTTPS 记录，其中带 ECH 配置（外层名 `cloudflare-ech.com`）。浏览器开启安全 DNS 或内置解析器拿到 HTTPS 记录后，会用 ECH 发起 TLS，ClientHello 里只有外层名 `cloudflare-ech.com`。核心 sniff 看到的就是这个名字，「海外视频」等域名规则都匹配不上；而默认模板的「奈飞与CF网络」规则是直连，geosite cloudflare 本身包含 `cloudflare-ech.com`，geoip cloudflare 也覆盖这些 IP，于是连接从国内直连出去，网站看到中国 IP。v2rayN 走系统 HTTP 代理，浏览器把真实域名交给代理，不经过 sniff，所以分流正常。
- 修复（`HP_ECH_GUARD_V1`，`generate_client.uc`）：
  - DNS：所有域名的 HTTPS/SVCB 记录（类型 65/64）一律拒答。使用路由器 DNS 的设备拿不到 ECH 配置，TLS 会带真实 SNI，域名规则照常生效。
  - 路由：sniff 之后紧接一条 `cloudflare-ech.com` → 主节点（「保持与主节点一致」的出口），排在所有直连规则之前（CF 直连、国内兜底、customsite）。浏览器自带 DoH 时仍可能用 ECH，这类连接改走主代理，不会再直连。
  - `homeproxy.config.hp_ech_guard='0'` 关闭以上两项；未设置或为 `1` 时开启。
- `okhuaren.com`（华人直播的视频 CDN，`cdn2.okhuaren.com`）加入代理仅 IPv4 名单和海外视频域名集合。
- 默认列表版本 `HP_LIST_SEED_VERSION` 升到 `2026-12-21.1`：未改过的 `proxy_ipv4_domain_list.txt` 直接换新；改过的按三方合并，用户新增的条目保留。

**新增诊断命令 `why`（`HP_WHY_V1`，只读）**

- `sh homeproxy-ui-layer.sh why [域名...]`（默认查 huavod.com、huaren.live、cdn2.okhuaren.com）。会列出：核心是否在运行，是否处于直连保护（failopen）或断网保护（failclosed），fw4_post.nft 是否为空，已加载的 HomeProxy nft 规则数，运行配置是否已带 ECH 防护；每个域名在核心 DNS 的 A/AAAA 记录，以及每个 IP 命中哪个 nft 集合（强制代理 / 国内 / 直连）。对 Cloudflare 站点还会经本机 mixed 入口访问 `/cdn-cgi/trace`，看核心规则下的出口 `loc=`；最后从 Clash API 列出与这些域名或 `cloudflare-ech.com` 匹配的当前连接，显示实际出口和命中的规则。
- 不用先安装：把新的 `homeproxy-ui-layer.sh` 放到 `/tmp` 直接运行 `why`，也能诊断当前固件。

**CI**

- 修复 Actions precheck 失败：`proxy_ipv4_domain_list.txt` 第 183 行 `olevod.com` 与第 14 行重复（规则列表检查报 ERROR）。内嵌 seed 同步修改。
- 新增 stage 测试 `tests/test-ech-route-core.py`：QEMU 实跑 ARM 核心，ClientHello 外层名为 `cloudflare-ech.com` 的连接必须按域名走主代理，同一 IP 上其他 SNI 的连接走 IP 规则；同时验证 HTTPS/SVCB 拒答规则能被核心加载。build.sh 已接入。
- `tests/test-installed-generator.py`：生成的完整 DNS 规则在真实核心里对 HTTPS 查询返回 REFUSED（基线版本照常转发）；ECH 路由规则位于 sniff 之后、所有直连规则之前；`hp_ech_guard=0` 时两条规则都不生成；海外视频集合包含 `okhuaren.com`。
- 本地验证：规则列表检查、8 项快速预检、dashboard 测试 5/5、theme-bypass，以及 stage 测试（cn-ip-firewall、ranked、fw-manual、Muse、installed-generator、nft-order、busybox、ech-route-core、smoke）全部通过；完整固件编译通过。真机结果见 lee-20261221.2。

## 清理后续优化（2026-12-20，未发布，界面层 lee-20261220.2）

- 四核分流补全：`network.globals.steering_flows` 128 → 2048，`/etc/sysctl.conf` 增加 `net.core.rps_sock_flow_entries=8192`。eth0 的 4 个 rx 队列由 `packet_steering=2` 分别绑定到 CPU0–3（rps_cpus 1/2/4/8），但 RFS 流表原来为 0、每队列只有 128 个流；补全后每队列 2048 个流。不需要额外脚本，直接把 rps_cpus 写成 `f` 会让 4 个队列都跑到 4 个核上，反而互相争抢。
- CF 优选 IP 固化进固件：`custom/cfip-user-config` 更新为路由器当前全部参数（API Token 全部留空），新增 `custom/cfip-seed-pool.json` 预置优选池，构建时安装到 `/etc/config/cfip` 和 `/etc/cfip/pool.json`。扫描时间 `run_hours` 从 `8,20` 改为 `4,16,20`：晚高峰按路由器本地时间 19–23 点统计，4:17、16:17 落在非高峰，20:17 落在晚高峰内，这样晚高峰、非高峰两个分段才能都积累样本（原 `8,20` 的 8:17 落在非高峰、20:17 落在晚高峰，改动后仍保留这两个时段的数据）；`/etc/cfip/pool.json` 合并旧备份优选池（63 个历史 IP + 2 个新 IP，共 65 个）。网络档案改为真实可选值：运营商（默认中国电信）、地区（默认广西）、接入方式（默认固定宽带），优先按中国电信广西学习采样；解包校验确认无 `cfat_` Token。
- CF 优选 IP 设置页配色修正（`HP_CFIP_COMBO_V1`，内嵌插件包 `cfip.tgz` 重打包，安装脚本 sha256 更新）：网络档案下拉框是 LuCI Combobox（`div.cbi-dropdown` + `ul.dropdown` + `li`），深色主题下弹出列表成黑块（旧规则 `#1e1e1e` 底）、选中行发白、黄色字看不清。根因有两个：① 末尾追加的样式注入代码 `HP_CFIP_V78` / `HP_CFIP_COMBO_V1` 写在 `return view.extend({...})` 之后，模块加载时永远不执行；已移到 `return` 之前。② 旧规则给下拉框设了 `#1e1e1e` 黑底和 `-webkit-text-fill-color:#ffe08a` 黄色字，已改为主题变量并同步覆盖 `-webkit-text-fill-color`。下拉字段、弹出列表、悬停行、选中行、自定义输入框现在都使用当前主题变量（深色：深蓝底 + 浅色字，选中行琥珀底深色字；青碧：深绿底 + 浅青字，选中行青色底深色字）。
- Actions run 50617109697（`80abb0f`）已成功。

- 固件默认转发优化（`router-defaults/firewall`、`router-defaults/sysctl.conf`、首次开机脚本标记 `ac42u_optv=1`）：
  - 防火墙默认开启软件流量卸载（`flow_offloading=1`），保留 `flow_offloading_hw=0`（ipq40xx 没有硬件卸载驱动）、`fullcone=1`、`fullcone6=0`、`tcpcca=bbr`。真机验证：开启后已转发的直连连接在 nft flowtable 中卸载，代理连接仍走核心；8 线程 DeepSeek 下载由约 535 Mbps 回到约 850 Mbps，与最佳 908 Mbps 同一水平。
  - 内核参数（`/etc/sysctl.conf`）：`rmem_max/wmem_max` 从 2 MB 提到 8 MB，`tcp_rmem` 上限 6 MB、`tcp_wmem` 上限 4 MB，`netdev_max_backlog=4096`，`tcp_slow_start_after_idle=0`；保留 `conntrack_max=65536`、`swappiness=10`、`tcp_fastopen=3` 和 BBR。原 2 MB 缓冲在 1 Gbps、约 20 ms RTT 下接近 BDP 上限。
  - 首次开机脚本对旧路由器补写上述设置一次（`system.@system[0].ac42u_optv=1`），之后保留用户修改；新刷固件直接带优化后的防火墙和 `/etc/sysctl.conf`。
  - 审计结果：packet_steering=2、steering_flows=128、CPU performance、BBR + fq_codel、IPv4/IPv6 转发、conntrack 65536 均已合理；`fullcone=1` 只开 IPv4（IPv6 不需要 NAT）；`dhcp` 里的 `min_ttl=3600` 不是 dnsmasq 识别的选项名（实际是 `min_cache_ttl`），无效果，未改。

- 默认列表升级刷新（`HP_LIST_SEED_REFRESH_V1`，`HP_LIST_SEED_VERSION=2026-12-20.1`）：
  - 界面层记录每个默认列表的上次种子 sha256 和种子副本；版本变化时，未修改过的列表（含旧版默认内容）直接换成新默认列表；用户改过的列表按旧种子做三方合并，清理掉的条目会被去掉，用户自己新增的条目保留，改前文件备份为 `seed-lists/<文件名>.user.bak`。
  - 只剩缺失文件才创建的旧行为只用于构建暂存目录；真机 `boot` 会检查种子版本，版本不符时自动重新执行安装刷新。
  - 旧版默认应用分流模板（sha256 `a1592c53…`）也按「未修改的旧默认」直接替换为新版 16 条模板，不按用户改过文件追加合并。
- 规则列表自动检查（`tools/check-rule-lists.mjs`）：检查重复条目、被同文件父后缀/关键字/更大 CIDR 覆盖的条目、带前导点、非法域名/正则/CIDR、主机位未清零；短关键字给出警告。构建预检和 Actions 快速预检都会运行。`customsite.txt` 顺手删除 18 条已被同文件 `domain_suffix` 或 `domain_keyword` 覆盖的条目（`www.dushe0{2,3,4}.com`、QQ/Apple 子域、`www.bungie.net`；分流结果不变），252 行。
- 真机自检命令 `homeproxy-ui-layer.sh device-check`（`HP_DEVICE_CHECK_V1`）：逐项报告并返回结果，包括防火墙模板/核心生成器标记、nft 国内 IPv4/IPv6 集合是否已加载且非空、运行配置的直连路由是否只用 IPv4-only 兜底（不含 `geoip-cn`/`geoip-cn6`/`fzxb-cn6` 直连）、LuCI 主题是否带绕过中国流量锁定逻辑。
- LuCI 绕过中国流量锁定更稳：`hpBypassText` 同时支持 `data-name`、复选框 id 后缀、`name` 多种选择器；锁定成功后给所在行标记 `data-hp-bypass-lock="locked"`，找不到复选框但找到行时标记 `missing` 并在控制台警告。新增 `tests/theme-bypass.test.cjs` 覆盖中英文、两种选择器和缺失复选框。
- CI 拆分快速预检任务 `precheck`：先运行语法检查、规则列表检查、界面层/合并器/定时/Muse 等快速测试和 Dashboard 测试，通过后才启动约 15 分钟的 SDK/ImageBuilder 构建，失败时能更早看到原因。

## 分流规则清理（2026-12-20，未发布）

- 国内 IPv6 强制不进核心（`HP_CN_NEVER_CORE_V1`，`HP_CN_CORE_FALLBACK_V2`）：
  - 防火墙模板：`bypass_mainland_china` 模式下国内 IPv4/IPv6 的 nft `return` 与集合定义改为固定生效，不再被旧的 `bypass_china_ip` 开关关闭。国内 IPv6 直连流量在防火墙直接返回，不再进入核心走核心的 `direct-out`（会用路由器自己的 IPv6 地址，导致网页打不开）。
  - 核心生成器：同样忽略旧开关（不再生成核心内国内直连规则，避免核心再直连 IPv6）；只有在 nft 集合失效、国内 IPv4 仍漏进核心时，才按 `fzxb-cn4` 和手写 IPv4 网段（新的 `manual-cn-ip-v4`）直连兜底。核心兜底不再匹配 IPv6，漏进核心的国内 IPv6 走主代理，不会被核心直连弄坏。
  - `homeproxy-ui-layer.sh cn-status`：`bypass_china_ip=0` 不再算未保护；集合为空时提示 IPv4 由 `fzxb-cn4` 兜底、IPv6 进核心走代理。
  - 同步更新 `firewall_post.ut` / `generate_client.uc` 的清单目标 sha256，更新 `tests/test-cn-ip-firewall.py`、`tests/test-nft-order.py`、`tests/test-installed-generator.py` 的断言。未真机验证。
  - LuCI 说明同步（`HP_CN_NEVER_CORE_UI_V1`，`homeproxy-theme.js` 运行时修正，不改上游压缩后的 `client.js`）：客户端设置 → 路由设置 → 「绕过中国流量」的说明改为「绕过中国大陆模式下固定开启：防火墙始终直连国内 IPv4/IPv6，此开关不能再关闭。」（英文界面同步英文说明），开关固定勾选并禁用，避免界面误导；同步更新清单中 `homeproxy-theme.js` 的 sha256。
- `custom/homeproxy-default-lists/customsite.txt`（并同步内嵌 seed）：
  - 删除过宽的 `domain_keyword=fast`（会让所有含 `fast` 的域名直连，如 fastly.net）；`fast.com` 已由 `domain_suffix=fast.com` 覆盖。
  - `domain_keyword=time` 改为 `domain_regex=^time[.-]`（只匹配 time.windows.com、time.apple.com、time.nist.gov、time-*-g.nist.gov 等 NTP 主机）；原关键字会让 nytimes.com、times.com、runtime 等所有含 `time` 的域名直连。
  - 删除 6 条带前导点的重复 `domain_suffix=.xxx`（已有不带点的同名条目），以及 32 条与 `domain_suffix` 完全重复的 `domain=` 条目。
- `custom/homeproxy-default-lists/proxy_ipv4_domain_list.txt`（并同步内嵌 seed）：删除 3 条已被父后缀覆盖的子域（`grok.x.com` < `x.com`；`new.olevod.com`、`www.olevod.com` < `olevod.com`），分流结果不变。
- 第二轮清理（同日）：
  - `customsite.txt` 再删 78 行：删除 19 条被 `domain_suffix=cn` 覆盖的 `.cn` 子后缀（如 `360.cn`、`doh.360.cn`、`music.migu.cn`）；删除 16 条被同文件父后缀覆盖的子后缀（如 `www.qq.com` < `qq.com`、`music.163.com` < `163.com`、`api.gitee.com` < `gitee.com`）；删除 33 条已由 `domain_keyword` 覆盖的后缀（如 `epicgames.com` 及 Epic 各服务域由 `epicgames` 覆盖、`speedtest.net` 由 `speedtest` 覆盖、`gitee.io` 由 `gitee` 覆盖），以及 1 条被关键字覆盖的精确域名 `www.zzzb1253.app`；删除 9 个被更大网段覆盖的 `ip_cidr`（`172.97.57.0/24`、`172.97.59.0/24` < `172.97.56.0/22`；6 个 `205.209.x.0/24` < `205.209.16.0/21`；`199.38.213.97/32` < `199.38.212.0/22`）。全部仍由同一文件里更宽或等价的规则命中直连，分流结果不变；`www.bungie.net` 特意保留（`proxy_ipv4_domain_list.txt` 有 `bungie.net`，需要更具体的直连后缀覆盖它）。
  - `direct_ipv4_domain_list.txt`（并同步内嵌 seed）删除 23 条被本列表父后缀覆盖的子域（Epic 各服务域、`api.joox.com`、`market.xiaomi.com`、`play.sportsteam368.com`、各 `www.` 前缀条目），这些列表按 `domain_suffix` 生成规则，分流结果不变。
- 只改规则列表种子数据，未改界面层引擎、默认分流模板、DNS/防火墙代码；`HP_LAYER_VERSION` 未变。seed 只在文件缺失时写入，已有路由器需要手工同步列表或在 LuCI 里删掉这些条目才会生效。

## Run #76 后续修复（2026-12-19）

- 修复黑洞生成器对 CIDR 列表的规范化：在去重排序前剔除空白 token，统一形成无前导/尾随空格的列表，避免产生 nft 非法的 `elements = { , ... , }`。
- 修复全模式 stage 测试引用黑洞文件的旧目录：统一使用由 `HP_BLACKHOLE_ROOT` 派生的 `inc_path`，确保 include 指向实际生成文件。
- 增加黑洞生成器有效双栈输出断言，检查 IPv4/IPv6 集合准确内容、重复 CIDR 去重及首尾无空 token；真实 nft include 加载校验仍保留。
- Run #76 已证明 72 组国内 IPv4/IPv6 全模式规则顺序、国内列表、空/缺失 IPv6 集合及临时根目录隔离均通过；失败发生在黑洞集合文本含空 token及测试 include 指向旧路径。本修复涵盖这两个独立缺陷。
- 本轮涉及固件黑洞生成器和测试代码；国内直连规则顺序与 IPv6 开关行为不变。完整 CI 尚待复跑，未将其标记为通过。
- 同步更新内嵌 `hp_blackhole.sh` 的 manifest SHA-256（由 `hp_layer.payload()` 对完整 UTF-8 heredoc 正文重算），修复 Run #79 的界面层预检清单不一致。Run #79 在该预检处失败，尚未进入 nft stage。

## Run #75 回归修正（2026-12-19）

- 修复全模式 nft stage 测试的黑洞生成器路径隔离：测试改用 `HP_BLACKHOLE_ROOT` 构造完整临时 `/etc/homeproxy/resources` 与 `/etc/nftables.d` 布局，不再对已变更的 shell 路径字面量做失效替换，避免 CI runner 尝试写入系统 `/etc`。
- 仅 mock 生成器前置的 `nft -c` 检查；生成的黑洞 include 仍由真实 nft 在可用 network namespace 中加载校验。72 组 IPv4/IPv6 全模式规则渲染、顺序及集合断言不变；namespace 不可用时仅跳过内核加载。
- 本次只修改测试与更新说明，不改固件运行时代码、国内 IPv4/IPv6 直连规则或 IPv6 配置。

## lee-20261219.8（2026-12-19）

**黑洞迁移 fail-closed 修复**

- 迁移旧版 `hp-blackhole.nft` 前备份原文件；新版生成器缺失、执行失败、生成空文件或仍输出顶层 `table` 时，恢复并保留旧文件，直接报告错误，不再静默删除黑洞保护文件。
- 迁移结果必须非空、没有顶层 `table` 且包含 `chain hp_blackhole_fwd`；通过校验后才清理备份并执行 `fw4 reload`。重载失败明确返回错误，并保留已生成的新格式文件。
- 黑洞生成器在原子替换前执行 `nft -c -f` 检查完整候选配置；遇到无效 IPv4/IPv6 CIDR 时丢弃整份中国地址 allowlist，退回只放行回包及私有/本机目的地址、其余转发全部 drop 的保守配置。保守配置仍未通过验证时，原文件不变。
- Run #73（commit 577aae8）：dashboard 和双栈 CIDR 预检通过；迁移失败分支已证实旧文件原样恢复且未执行 fw4 reload。首次 Actions 失败原因是测试断言使用了与实际错误提示不同的文案；已修正，并补充独立非法 IPv6 CIDR 与 fw4 reload 失败回归测试。
- 首次 Run #73 未进入 SDK / ImageBuilder / Hiddify full + slim 构建阶段；后续 Actions 必须重新跑完整矩阵，不能把预检通过当成固件编译通过。

## lee-20261219.7（2026-12-19）

在 .6 基础上审查并修复。

**国内 IPv4/IPv6 直连（不进核心）**

- 修复 IPv6 库为空时防火墙整份加载失败。china_ip6.txt 缺失或为空时，.6 的模板会生成 `elements = { }`，这是 nft 语法错误，导致 fw4 重载失败，HomeProxy 的全部规则都加载不上。现在列表为空时不写 elements，集合照常建立，IPv6 国内 return 规则也保留（HP_CN_SET_SAFE_V2）。
- 国内列表在进入 nft 前逐行校验：地址族必须对应、前缀在范围内、主机位清零。手工列表 IPv4 </8、IPv6 </16 跳过；生成的列表 IPv4 </8、IPv6 </12 跳过。一行坏数据不会再让整个防火墙事务失败。
- 规则顺序补强（HP_NFT_ORDER_V3），覆盖 Redirect、TProxy、TUN 和路由器 OUTPUT 四种模式：
  - 发往路由器自身地址的流量一律不进核心（`fib daddr type local`）。IPv6 中继/PD 模式下路由器的公网 IPv6 也包括在内。
  - 回程方向的包不进核心（`ct direction reply`）。这修复了端口转发到 LAN 主机时，回包被送进核心的问题。
- IPv6 更新失败时，保留上一份有效集合；更新器发现运行中的集合已被清空（例如防火墙重载时列表文件为空），即使列表没变也会整份重新写入，不会一直空着等下次变化（HP_CN_LIVE_GUARD_V1）。
- 核心兜底（HP_CN_CORE_FALLBACK_V1）：防火墙国内直连开启时，如果 nft 集合为空或过期，国内 IP 仍可能进入核心。现在核心在 sniff 之后、在 Muse/直连/代理列表等纯域名规则之后、在所有规则集类应用规则之前，按 geoip-cn 和手工列表把国内 IP 直连。代理列表域名（dnsmasq 会把它们放进 wan_proxy 集合）和访问控制里的强制代理目的地址不受影响。geoip-cn 原本就为 DNS 分流加载，不新增下载。
- 新命令 `homeproxy-ui-layer.sh cn-status`，`status` 里也有这一段：按运行中的 nft 集合分别报告 IPv4/IPv6 是否真正生效；集合为空或不存在都报告为「未保护」，不按规则文本判断。
- 风险 4 复核（IPv6 中继）：LAN 转发只在监听接口上接管；WAN 回程、从 WAN 主动进来的连接、ICMPv6/ND 都不进核心；路由器自身流量走 OUTPUT 链，同样国内先 return。

**fail-closed 黑洞**

- `/etc/nftables.d/*.nft` 会被 fw4 include 到自己的 `table inet fw4 { }` 内部。.6 及更早版本的黑洞文件自己又写了一层 `table`，HomeProxy 停止后任何一次防火墙重载都会失败。现在改为表内格式（HP_BLACKHOLE_FW4_V2），文件改为原子写入；界面层在 install 和开机时会把旧格式文件改写或删除。
- 放行列表补上 127/8、100.64/10，以及回程方向（IPv6 中继模式下 LAN 主机是公网地址，只按目的地址放行会挡掉国内 IPv6 服务器的回包）。

**Muse AI / 通用 AI**

- 修复 Muse 域名被拆错。ucode（musl）正则方括号里的 `\s` 是字母 s，`/[\s,;]+/` 会把 `skiv.com` 拆成 `kiv.com`，把 `muse.ai` 拆成 `mu` 和 `e.ai`，Muse 专用分流因此匹配错误。已改为 `/[ \t\r\n,;]+/`（HP_MUSE_SPLIT_V2）。
- 自定义域名规则改为按任意空白切分（HP_CUSTOM_DOMAINS_WS_V1）。ensure-muse 之前写的是空格分隔的一整行，被当成一个带空格的关键词。现在 ensure-muse 改为一行一个（与 LuCI 和默认规则一致），旧格式也能正确识别。22 个去重域名不变。
- 修复 AI/Muse 自动测速实际没有生效的问题。.23 的零额度测速（HP_NO_QUOTA_PROBE）会把主节点组以外的 URLTest 组都改成 selector，Gemini+Arena(+Muse) 双地址测速和 Muse 的 muse.ai 测速因此被删掉。新增 `homeproxy.config.hp_ai_core_probe`（HP_AI_CORE_PROBE_V1）：
  - 未设置或为 1 时，这两组保留核心 URLTest，经节点实测。如果节点走 Worker，会消耗少量额度。
  - 设为 0 时，这两组回到零额度 selector。
  - 不写入 UCI，只在读取时按缺省值处理。
- Muse 独立 URLTest 节点池、规则优先级不变。

**测试与编译**

- 新增 tests/test-nft-order.py，已接入 build.sh 的 stage 测试。它在固件 ARM utpl 上渲染 72 种组合（Redirect/TProxy/TUN/OUTPUT × IPv6 × 国内直连开关 × 3 种访问控制 × Tailscale），检查以下内容，有主机 nft 时还会把每份结果真实加载：
  - 每条进核心的规则之前都有国内 v4/v6 return；
  - 本机地址和回程方向不进核心；
  - IPv6 库为空或缺失时仍能加载；
  - 黑洞文件可以放进 fw4 表内。
- test-muse-rule：
  - 新增回归：22 个域名以换行、空格、CRLF 分隔都完整保留；
  - 新增 hp_ai_core_probe 开关测试；
  - 去掉写死的作者本机路径。
- test-installed-generator：
  - 路由比较改为比较「应用规则顺序和出口、final、出站、规则集标签」，不再要求整份路由与上游一致（界面层本来就会加网络质量入站、细化列表规则和国内兜底）；
  - 加核心兜底的位置断言。
- 核心 DNS loopback 测试改为等核心真正监听端口后再发查询（qemu 下 0.6 秒不够）。
- 国内 IP 更新器测试加「集合被清空后补写」：真实 nft 和 BusyBox 版本各一项。
- test-cn-ip-firewall 和 test-cn-direct-order 同步到新的代码形态与标记；build.sh 安装校验加上新标记。
- 内核校验值 EXPECTED_KERNEL 改为 6.12.122：Kwrt 25.12 ImageBuilder 已滚动到 6.12.122（kmod 由同一 IB 和在线源提供），不改的话编译在 ImageBuilder 阶段就会停止。SDK、hiddify-core、仪表盘版本都没变。
- build.sh 传给 BusyBox 测试的 qemu-arm-static 改为绝对路径（测试只把 BusyBox applet 放进 PATH，.6 的写法在 CI 里会找不到 qemu）。
- 本地已通过：主机预检 8 项，以及 CI 等价的 stage 测试 8 项（qemu ARM ucode/utpl/busybox/hiddify-core + 真实 nft 1.1.3 加载）；本地完整编译（仅 HIDDIFY_BUILDS=slim；CI workflow 为 full + slim，不能视为相同矩阵）BUILD_EXIT=0，镜像 25780 KiB。尚未真机验证。

## lee-20261219.6（2026-12-19）

- 修复编译阻断：e1d093f 改 generate_client.uc 内嵌 diff 注释时手工重算的清单目标 sha256（ab0cc257…）与 diff 实际生成结果不符，CI 在界面层应用阶段以「生成结果 sha256 不符」停止。已用上游原版（HP_REF a1705dd，sha256 1ee880be…）+ 内嵌 diff 按 layer 同款 awk 重演核对，清单改为实际生成哈希 2c48172f…；全清单重演（14 个 patch、32 个 new）除 5 个 LuCI 构建期压缩的 JS 外全部一致。diff 内容本身未改，分流/测速逻辑不变。

- 修复 build.sh 默认 UCI 规则模板 SHA-256 与仓库实际规则文件不一致（d3e8… → 57aa…，与 UI 层校验、test-muse-rule 三处一致），消除 SDK 打包前校验阻断。
- 未接入 CI 的测试全部接入：test-ranked-domains、test-firewall-manual-render、test-muse-rule、test-installed-generator（含 DNS loopback）、test-cn-ip-busybox、hiddify6-arm-smoke 在 build.sh stage_verify 里用固件 rootfs 的 ARM ucode/utpl/busybox/hiddify-core 经 qemu-user 实跑；保存上游未打补丁 generator baseline，并在解包时抽取 /lib 供 QEMU 加载 ARM musl；workflow 安装 qemu-user-static 并设 HP_REQUIRE_STAGE_TESTS=1 强制执行，缺失直接失败不静默跳过。test-cn-ip-busybox 在 preflight 无条件调用（无固件 busybox 时自跳过，实跑在 stage）。
- Muse 探测方向定版并加断言：Muse 探测可套到通用 AI 自动测速，但通用 AI 自动测速并行探测 Gemini、Arena、Muse；通用 AI 的 Gemini/Arena 不进入 Muse 专用组，Muse 专用组仅探测 https://muse.ai/。
- 本轮修改测试、编译脚本及 UI layer 中的 URLTest 探针隔离逻辑；未修改默认分流规则模板、节点配置或 Hiddify 内核源码，generate_client.uc manifest SHA-256 已按重演结果同步（见上）；尚未编译、未真机验证。

## lee-20261219.5（2026-12-19）

- 修复 .4 构建阻断：核心生成器 generate_client.uc 的 manual-cn-ip 解析此前仍接受 IPv4 /1–/7、IPv6 /1–/15（只警告不跳过），与“全部入口统一跳过过宽条目”不一致；现与防火墙模板一致，IPv4 </8、IPv6 </16 一律跳过并记录日志，bypass_china_ip=0 由核心分流时宽网段不再被当中国地址直连。清单中 generate_client.uc 目标 sha256 已同步重算（上游原版不变）。
- 同步回归测试到新策略：test-cn-ip-update-live.py 改为断言更新器拒绝过宽手工条目（/7、/15、/0 不进 nft 集合，日志为 rejected over-broad）；test-cn-ip-firewall.py 删除 .3“宽前缀接受”断言，改查防火墙模板与核心生成器两处宽度守卫；test-cn-direct-order.py 改为逐入口验证（防火墙模板、核心 manual-cn-ip、customsite ip_cidr、fail-closed blackhole、更新器 live 刷新与 custom 合并各自在所属段内检查），堵住“防火墙正确、核心仍接受而测试通过”的盲点。未编译、未真机验证。

## lee-20261219.4（2026-12-19）

- 合并各分支新功能到 muse-ai 专用分支（feature/muse-ai-dedicated-egress）并以该分支为准：含 .2 通用 AI 双地址（Gemini+Arena）自动测速、Muse AI 独立规则/独立测速池（22 个去重域名）、.3 中国 IPv4/IPv6 直连优先级（Redirect/TProxy/TUN/OUTPUT 中国目的 return 先于强制代理源规则）。
- 加强 china_ip_manual.txt 过宽条目处理：IPv4 </8、IPv6 </16 一律跳过（取代 .3 的接受+警告），覆盖防火墙模板、核心 manual-cn-ip、customsite ip_cidr、fail-closed blackhole 与中国列表合并全部入口，0.0.0.0/0、::/0 不得让全网直连或黑洞变全放行。
- IPv6 地址集为空/文件缺失时安全解析为空集，不中断防火墙重载、不误报已保护；更新失败保留最后一份有效地址集，双栈集合与各自更新入口保留。新增回归测试 test-cn-direct-order.py。未编译、未真机验证。

## lee-20261219.3（2026-12-19）

- 修正中国 IPv4/IPv6 直连优先级：防火墙 Redirect、TProxy、TUN 链将中国目的地址 return 提前到 LAN 全局代理设备的源 IP/MAC 强制代理规则之前；保留核心自身 mark、代理服务器目标 IP、Tailscale 和本机地址等防环/端点例外。
- 修正核心路由生成顺序：当关闭防火墙中国 IP 旁路、由 Hiddify 核心自行分流时，代理服务器目标地址仍优先走核心；中国 GeoIP、fzxb 和手工 CIDR 直连规则提前于 LAN 源 MAC/IP 强制代理，显式代理域名规则仍优先。
- `china_ip_manual.txt` 接受 IPv4 `/1-/32`、IPv6 `/1-/128`；`/0` 明确拒绝。IPv4 短于 `/8`、IPv6 短于 `/16` 的宽前缀仍可用，但更新日志会记录警告；地址/前缀无效时记录拒绝原因。
- CIDR 合并器同步拒绝默认路由 `0.0.0.0/0` 和 `::/0`，避免源文件或自定义列表把全网加入中国直连集合。扩展双栈宽前缀、默认路由拒绝、防火墙链优先级和核心路由顺序回归检查。

RT-AC42U Kwrt + HomeProxy（Hiddify 6）固件的全部修改记录，最新的在前。
版本号即界面层版本 `lee-YYYYMMDD.N`（`custom/homeproxy-ui-layer.sh` 里的 `HP_LAYER_VERSION`）。
迭代修复说明只写在这里；README 只描述当前状态，代码注释只说明代码本身。

## lee-20261219.2（2026-12-19）

- 通用 AI 自动测速组改为 Gemini（主 URL）+ Arena（第二 URL）双地址并行探测；Hiddify 6 URLTest 任一地址成功即保留节点，两个地址均失败才判不可用，后续周期继续重测。
- Muse AI 保留独立的 22 域名分流规则和独立测速池，不再使用 Muse 域名作为通用 AI 健康探测地址。
- 固件验证新增双栈防火墙回归检查：Redirect、TProxy、TUN 和路由器 OUTPUT 链均检查中国 IPv4/IPv6 直连优先级，并核对双栈 CIDR 更新器接入。

## lee-20261219.1（2026-12-19）

- 内置默认列表补充：代理域名列表 3 条（`luna-tv-three-ashy.vercel.app`、`lunatv-rouge.vercel.app`、`calm-moon.netlify.app`），直连域名列表 4 条（`moon.bo88.eu.org`、`libretv-dyd.pages.dev`、`ve.bo88.eu.org`、`kvideo.heimao.eu.org`）。设备上已有的列表文件（包括空文件）不会被覆盖。
- 客户端页「网络质量」卡片新增「自动测速」勾选框：勾选时打开页面后约每 60 秒测一轮（原有行为，默认勾选）；不勾选则只在点「立即全量测速」时测。选择保存在浏览器本地，不影响路由器后台的计划任务。

## lee-20261218.23（2026-12-18）界面层重写、版本对齐、仓库清理

### 界面层重写（`custom/homeproxy-ui-layer.sh`）

- 从 17,822 行 / 986 KB 重写为约 14,500 行 / 793 KB。旧脚本是逐轮叠加的补丁：同一文件被几十个函数按锚点反复插入、删除、替换，还带着修旧版本状态的迁移代码；新脚本每个文件只有一份最终内容。
- 新结构：
  - 新增文件逐字节内嵌（`hp_payloads`）。
  - 对上游文件的修改以 `-U0` unified diff 内嵌（`hp_patches`）。
  - `hp_manifest` 列出每个文件的权限、上游原版 sha256 和目标 sha256。
  - 只对 sha256 完全匹配的上游原版打补丁；全部结果先在临时目录生成并核对 sha256，任何一处不符都不写入。
  - 写入时只替换内容有变化的文件，原子 `mv`；上游原版备份在 `feature-original/`。
- 生成区由新增的 `tools/hp-layer-pack.py` 根据「上游原版文件树 → 目标文件树」生成：`unpack` 得到安装结果，改完后 `pack` 写回。
- 删除的旧代码：
  - 修 .21 及更早状态的迁移：`hp_ipv4_v3_migrate`；`hp_ovpn_g*_backup` → `_bak` 的 UCI 迁移；`hp_init_v20` / `v21` / `fast2` / `guard` / `failclosed_upgrade` 叠加层；旧克隆组清理；短测速间隔抬高；时间戳备份清理（`clean`）。
  - 从未被调用的死代码：`hp_seed_app_rules`、`hp_normalize_app_rules`、`hp_dedupe_app_rules`、`hp_seed_dns_defaults`、`hp_default_rules_install`，共约 33 KB。其中「国内直连 / IPv6 缺失补 1」不需要这段代码：上游默认配置本来就是 `bypass_china_ip=1`、`ipv6_support=1`，防火墙模板在缺省时也按开启处理。
  - 已失效的 `hp_ipv4_priority_fix` 和 `ipv4-priority` 命令。
  - `ui_fix`、`style-fix`、`detail-ui` 这些局部更新路径，以及 `ui_fix` 往 Dashboard `index.html` 注入旧中文脚本的做法。中文显示统一由 `homeproxy-dashboard-zh.sh` 负责。
  - Clash API 超时修复（RPC 已是 3 秒）。
- 编译产物与 .22 逐字节一致，只有以下几处是有意修正：
  1. `update_crond.sh`、`generate_client.uc` 恢复可执行权限。.22 把这两个文件改成了 644，而 cron 是直接执行 `update_crond.sh` 的，结果报「Permission denied」，资源自动更新一直没有运行。
  2. rpcd ACL 预置证书上传用的 4 个 tmp 路径。.22 固件的前端已经改为按文件名上传，但 ACL 只有在路由器上手动重装时才会补上，所以刷完固件后上传证书或 ECH 配置会被拒绝。
  3. Muse 测速组首次克隆钩子（`HP_MUSE_POOL_SEED`）并入界面层的 `init.d/homeproxy` 补丁，build.sh 不再单独修改该文件。结果与 .22 固件逐字节相同。
  4. 隧道每日测速（`#hp-tunscan`）和共用测速组探测（`#hp-score`）的计划任务改由安装和开机自检补齐，软件包不再附带 `/etc/crontabs/root`，以免 IPK 升级覆盖用户的 crontab。.22 固件里缺少 `#hp-score`，共用测速组从不探测，现在已补上。
- 开机自检（`/etc/init.d/homeproxy-ui-layer` → `homeproxy-ui-layer.sh boot`）：
  - 旧版用 30 多条 grep 标记判断是否装好，新版改为核对全部受管文件的 sha256。
  - 文件一致时只做 Muse 检查、补计划任务、补会话权限；不一致才重装。
- 修复 .22 的两个安装失败：
  - 在纯上游 IPK 的路由器上执行 `install` 会失败：RPC 预检引用了还没更新的 `homeproxy.uc`。
  - 在 .22 固件上再次执行 `install` 会失败：资源下载 wget 路径校验不通过，导致开机自检的补装路径实际上不可用。
  - .23 在这两种情况下都能装完，重复运行时不改动任何文件。
- 命令：`install`（默认）、`status`、`verify`、`boot`、`seed-rules`、`seed-lists`、`ensure-muse`、`ensure-muse-pool`、`regrant`、`off`。`ui-fix`、`repair` 等同于 `install`。
- 支持范围：编译时在暂存目录应用、在 .22 路由器上重复运行、在纯上游 IPK 上一键安装。不再修复 .21 及更早版本留下的状态。

### 编译

- `HP_REF` 改为 `a1705ddf62435252998bb8a676ceab752e2d2878`（上游已把 hiddify-core 升到 6.1.0），删除把 5.9.15 改写成 6.1.0 的特判。
- build.sh 直接以 `HPL_ROOT=<暂存目录>` 运行界面层，不再用 python 改写路径变量和锚点。
- 打包 IPK 前再校验一次界面层文件；固件解包校验新增「界面层文件 sha256 全部一致」。
- 删除 RPC 字面量逐字节比较：每个产物都已按 sha256 校验，这项比较是多余的。
- `build-info.txt` 里 CF 优选 IP 的历次改动说明移到本文件。
- 其余版本不变：Kwrt SDK / OpenWrt 25.12.6、hiddify-core 6.1.0、Go 1.27.4、内核 6.12.121、Dashboard 中文层 1.0.4、CF 优选 IP v11.18.78、mcis 0.2.4-cfip5。

### 测试

- 新增 `tests/test-ui-layer.py`（构建预检），用 BusyBox 实跑真实引擎和打包工具，检查：
  - 清单、内嵌文件、diff 三者一致。
  - 内嵌的规则列表与 `custom/homeproxy-default-*` 一致。
  - 在合成文件树上逐字节复现目标、重复运行无改动、损坏文件能修复、未知上游文件拒绝且不改动任何文件、`off` 能完整还原。
- `test-resource-fetch.py` 改为测试实际安装的 RESFIX11/13 下载逻辑。旧版测的是早已被替换掉的内嵌片段。
- `test-ranked-domains.py`、`test-muse-rule.py` 改从新结构取代码。`test-firewall-manual-render.py` 改为渲染实际安装的模板。
- 删除 `test-app-dns-order.py`：它测试的 awk 改写过程已经不存在，生成器行为仍由 `test-installed-generator.py` 覆盖。新增 `tests/hp_layer.py`（读取内嵌内容的辅助模块）和 `tests/README.md`。

### 仓库清理（只动 `rt-ac42u-build/`）

- 删除 `custom/cfip-no-scanner/`（v18 补丁脚本和旧版 v11.18.0 安装器）和 `custom/part4/`。
- 删除 `custom/homeproxy-netq/`：内容已落后于界面层内嵌版本，构建也不使用。
- 删除 `hp-chain/` 下的诊断、修复脚本和过期的 `hp_chain_sub.uc`。使用说明移到 `docs/本地双跳订阅-使用说明.md`。
- 删除过期的工作流副本 `rt-ac42u-kwrt-homeproxy.yml`，以仓库 `.github/workflows/` 中的为准。
- 删除 `tools/hp-check.sh`：它按旧标记检查，当前版本有 7 项会误报「没装上」；改用 `homeproxy-ui-layer.sh status`（逐文件 sha256 校验）。`tools/hp-net.sh` 的提示同步修改。
- 4 份分散的 `CHANGELOG-*.md` 和 README 里的历次修复记录合并到本文件。

## lee-20261218.22（2026-12-18，`008da1a`）国内 IP 库更新卡住、RPC 修复

- 根因：
  - BusyBox `sort` 不支持 `-t` / `-k`，也没有 `comm`，合并器出错。
  - 异步启动器的 `exit 2` 与「正在更新」冲突，第二梯队镜像从未启动。
  - .21 的 RPC 行级补丁让 `exit_code` 未声明。
- 修复：
  - 合并器 V3 只用普通整行排序，差量刷新改用 awk。
  - 锁改用 `flock`。
  - 第一梯队全部失败时立即回落到镜像（`HP_RESFIX13`）。
  - RPC 资源更新方法整段替换（`HP_RESFIX13_RPC`），返回码：0 成功、2 正在更新、3 已是最新、1 失败（原因取日志最后一行）。
- 真机：检查更新正常，IPv4 4048 条、IPv6 约 1242 条已进 nft。

## lee-20261218.21（2026-12-18，`41cd9c7`）国内直连、IPv6 DNS、Muse V4、资源更新

- 国内 IPv4 / IPv6 全部由防火墙直连，不进核心（`bypass_china_ip` 缺失时补开，显式值不覆盖）。
- IPv6 DNS 强制劫持到本地 dnsmasq → 核心 DNS，修复运营商 IPv6 DNS 污染的 AAAA 落入国内集合后直连绕过核心的问题（gemini / reuters SSL 错误）。
- muse.ai 独立出口 V4：DNS 和路由都优先于仅 IPv4 名单、直连名单与通用 AI 规则，走 Muse AI 组。
- 资源更新：
  - gh-proxy 竞速下载（直连 + http 代理，首个成功即终止其余请求）。
  - 修正 Sukka 镜像。
  - RPC 版本 / 状态归一，并改为异步更新轮询；`status.js` 显示本地时间和明确的成功文案。
  - nft 增量刷新；合并器 V2。

## 2026-12-17（`c43df21`，Actions #68 成功）手工国内 CIDR、Muse 优先级、国内 IP 实时刷新

- `firewall_post.ut` `HP_CN_IP_MANUAL_V2`：
  - 每次渲染只解析一次 `china_ip_manual.txt`（V1 放在循环里且没有展开 `fw4.parse_subnet()` 的数组，手工 CIDR 从未生效）。
  - 跳过注释、无效和过宽（IPv4 小于 /8、IPv6 小于 /16）的条目。
- Muse AI：`muse-domains-route` 插在 `proxy-ipv4-domain` 和 `ai_noncn` 之前；主节点为 URLTest 时首次启动或重载复制一次节点池。
- `homeproxy-cn-ip-update.sh`（`HP_CN_IP_LIVE_V1`）：
  - 可选合并 `china_ipN_custom.txt`，首次替换前备份一次。
  - 用单个 `nft -f` 事务原子刷新运行中的集合。
  - 每天 04:23 由 `S99homeproxy-cn-schedule` 运行。
- 资源下载防截断；BusyBox wget 兼容（`HP_FETCH_WGET_V1`）；应用分流 DNS 优先级（`HP_APP_DNS_ORDER_V1`）。
- Dashboard 中文层 1.0.4：组合组标题中的 main-out / direct-out / block-out / dns-out 也翻译。

## 2026.12.17.16-rc3 — Hiddify 6.1.0 验证脚本修复

### 本轮改动

- 保留并整合已确认有效的 HomeProxy LuCI 性能、DOM 刷新和卡片布局补丁（界面层版本 `lee-20261217.16`）。
- 新增 `custom/homeproxy-dashboard-zh.sh`：构建时随 `luci-app-homeproxy` IPK 打包。
- 新增 `ucode-mod-uci` 运行依赖；设备启动时由 `homeproxy-dashboard-zh` 服务读取 `homeproxy.app_rule`，生成当前设备实际使用的显示名称映射。
- Dashboard 在应用模块加载前，将其自身的 `sing-box-dashboard.language` 持久化为 `zh-Hans`，确保 React 内部语言状态也使用上游简体中文词典（不仅修改 HTML `lang`）；原生词典覆盖导航、设置和状态文案。额外显示映射补齐动态代理组与应用规则名称。观察器按变更节点增量扫描，不在每次 DOM 更新时全量遍历页面。
- 覆盖常见代理组、控制项、状态文案、路由/DNS/传输协议词汇，以及 YouTube、AI、GitHub、Google 等应用规则显示名；用户配置的自定义服务显示名优先。同一应用组出现冲突标签时回退到中文通用名。
- 内部代理 tag、UCI section、API 请求、节点配置、选择状态、分流规则、路由和 Hiddify Core 配置均不修改。
- `--apply` 支持幂等检查；内容未变化时不重复写入或创建备份。
- `HP_DASHBOARD=none` 时不打包 Dashboard 中文层。

### 构建集成

- `build.sh` 在 HomeProxy 安装目录暂存阶段安装中文脚本和 `START=99` 启动服务。
- 固件解包验证增加中文脚本、init 服务及启动链接检查。
- `build-info.txt` 记录中文层版本和 SHA256。
- `rt-ac42u-build/README.md` 已更新集成说明和目录结构。

### 验证状态

- 已完成：对固定的 XiaoHaiSly HomeProxy 上游提交核对 Dashboard 入口（`zh-Hans` 语言初始化、`#root` 容器）；确认上游 JS bundle 内置简体中文词典；检查脚本、构建集成和固件校验路径。
- 已加入 GitHub Actions 构建前测试：Bash / BusyBox ash 语法检查、模拟 UCI 生成器的 `--check` / `--apply` / 重复执行幂等测试，以及 Dashboard JavaScript 的 `node --check`。
- 待完成：Actions 实际执行上述测试、真实 ucode/UCI 设备运行、完整 SDK + ImageBuilder 编译和固件解包校验。
- **当前仍是候选版本，不是已验证可刷版本。** 只有 Actions 全流程成功并确认产物中的 Dashboard 中文文件、启动服务和原有 HomeProxy 修复均通过校验，才可标记构建通过。

### 2026-12-17：GitHub Actions #66 失败定位与修复

- #66 的 SDK 编译和 ImageBuilder 固件生成步骤均成功；Hiddify Core 产物为 `hiddify-core_6.1.0-r2_arm_cortex-a7_neon-vfpv4_slim.ipk`，`file` 确认为 32 位 ARM EABI5。
- #66 的失败发生在独立核心 QEMU 验证步骤：工作流仍硬编码 `grep -q '6.0.0'`，而核心已升级为 6.1.0，`set -e` 因版本匹配失败退出；不是 Go 编译错误。
- 工作流现从 `HIDDIFY_VERSION` 的 `build.sh` 固定配置读取预期版本，并同时核对 `hiddify-core` / `hiddify-sing-box` 版本；QEMU 测试成功提示也改为使用实际预期版本，不再显示过期的 6.0.0。
- 防火墙检查现在只将 firewall4 / nftables 依赖错误判为防火墙阻断；Kwrt ImageBuilder 另有 `luci-i18n-base-zh-cn` 缺包警告，单独标为语言包警告，不再错误归类成防火墙故障。该基础 LuCI 翻译包是否需要单独补齐，仍需独立验证。
- **修复已推送到 `25.12` 工作流分支和 `ac42u-hiddify-6` 构建源码分支；尚未重新运行 Actions。** 在新的完整运行通过 QEMU smoke test、防火墙依赖检查和产物校验之前，不能标记构建成功。

## 2026-12-17 Dashboard 中文显示整合

- 新增 `custom/homeproxy-dashboard-zh.sh`，随 `luci-app-homeproxy` IPK 一起打包，不再要求刷机后手工复制脚本。
- 新增 `ucode-mod-uci` 运行依赖；设备启动时由 `/etc/init.d/homeproxy-dashboard-zh`（START=99）读取实际的 `homeproxy.app_rule`，生成 `dashboard-display-zh-names.json`。
- 注入的前端脚本只处理 Dashboard 根节点内的可见文本节点；MutationObserver 只扫描新增或变更的节点，避免每次页面更新都全量遍历。
- 覆盖常见代理组、协议/状态/操作文案，以及 YouTube、AI、GitHub、Google 等应用规则名称。自定义服务名优先使用 UCI 中配置的显示名。
- **显示层与内部标识分离**：不改配置 section、出站 tag、API URL、节点名称原始值、选择状态、分流规则或路由。`HP_DASHBOARD=none` 时明确跳过该功能。
- 启动脚本具备重复执行检查；只有面板入口或映射内容发生变化时才备份并写入，避免每次开机重复产生备份。
- 本轮提交完成后仍需以 GitHub Actions 的完整 SDK + ImageBuilder 工作流结果为最终编译验证；Actions 未成功前保持候选状态。

## 2026.12.16.14 — RPC 语法修复候选

- 修复 `.13` 固件中 BusyBox awk 在替换连接检查代码时错误解释反斜杠，导致 `luci.homeproxy` 语法错误、RPC 对象未注册、客户端设置页面无法加载的问题。新安装、旧版修复与重复安装均从文件按原样读取代码。
- 构建阶段逐字比较 RPC 连接检查代码与内嵌模板；不一致即停止构建。这是针对此问题的完整性检查，不是对所有 ucode 的语法或运行时验证。
- 设备定点修复后 RPC 对象已注册，用户确认客户端页面可以打开；尚未验证新固件的设备刷入、升级配置保留和代理协议联通。
- `.13` 的五列表、脱敏的 15 条规则、CFIP 设置及 Hiddify 6.1.0 核心单独安装方案保持不变。导入节点后须重新为 13 个测速组选择节点。

## 2026.12.16.13 — 待构建候选

相对于 `.12`：

- 新固件及安装脚本包含用户提供的 15 条已启用应用规则：广告拒绝、Cloudflare 直连，其余 13 条保留各自的测速组设置。已移除全部测速节点 ID；保留用户授权公开的规则集网址和域名。导入自己的节点后，需要为每个测速组重新选择节点。测速组无有效节点时，生成器回退至主节点；这并不保证 IPv4 或代理可用。
- 仅在配置没有任何应用规则时尝试初始化模板；已有规则不由该导入逻辑覆盖。规则模板发生变化、节名冲突或 UCI 有待提交改动时拒绝自动导入。独立脚本安装流程仍有其他 UCI 设置步骤，不能据此推断其会保留所有未提交编辑。
- 四个域名列表按域名后缀而非任意字符串包含匹配；customsite 的 domain、domain_suffix 与这四个列表按更具体域名优先，完全相同域名代理优先。customsite 的关键词、正则和 IP 保留原规则位置，不参与域名具体度排序；其他较早规则仍可能抢先匹配。DNS 和路由规则的位置及具体生效仍取决于完整配置。
- 其余 `.12` 的五文件不覆盖逻辑、CFIP v11.18.78、界面修复及 Hiddify 6.1.0 单独安装方案保留。CF 域名、Zone ID、规则网址及域名在公开源码和固件中可提取；Token 未内置。

已在本地执行真实 UCI 模板合并、已有规则/冲突/待提交编辑保护、BusyBox 暂存安装与重装、真实 ucode 编译及模拟 UCI 的完整生成器测试。未在设备验证实际启动、规则编辑保存、升级备份恢复、协议连通或 CFIP API；完整固件需另行 Actions 构建验证。内置规则有空测速组时，LuCI 编辑可能要求先选择节点。不能将本地测试视为实际设备可刷证明。

## 2026.12.16.12-rc1 — 候选构建

- HomeProxy 上游固定到 `00a6d960f447360d95cb04776e6114202b0bd2dd`；其默认核心版本为 5.9.15，构建时按用户选择改用 Hiddify Core 6.1.0。
- 保留 OpenVPN 前置连接和测速组增强；Tailscale 使用 6.1 上游的 32 位默认类型实现，附带源代码锚点检查。MASQUE、OpenVPN、WireGuard 和 AWG 标签保留；full 含 Tailscale，slim 不含 Tailscale。
- HomeProxy 界面 `lee-20261216.12`：七个公开 JS 模块固定为 0644，修复 403；构建暂存路径隔离。
- 内置五个上传的列表；已有文件（包括空文件）在脚本初始化时不覆盖。软件包声明 conffiles，但具体升级/系统备份行为仍需实测。
- 四列表和 customsite 的确定域名规则按匹配字面量长度降序，长度相同时代理优先；同向同长度时 IPv4-only 优先。DNS 和路由共同排序；customsite 正则和 IP 网段保留原位置。关键词保持原有包含匹配，不等同于精确域名匹配；其他更靠前规则仍可能先命中。
- 集成 CF 优选 IP v11.18.78 及用户提供的域名、Zone ID 和参数。API Token 为空，需在设备上自行填写。**源码和固件可提取这些域名与 Zone ID，不能视为私密。**
- 固件默认不内置核心；full/slim 核心 IPK 另行安装。无可用节点时不能保证代理可用。

本候选已做本地语法、模拟生成器、规则优先级和静态安装测试；完整固件编译结果以 Actions 为准，设备实测、升级保留、协议联通和截图中所有规则的精确复现仍待验证。不要将候选构建视为已经验证可刷的正式版。

## 2026-12-05 合并与增强（ac42u-build + ac42u-fix + arena 全量合并）
- **hiddify-core 双核心启用 `with_openvpn` + `with_masque`**：`_slim.ipk` 与 `_full.ipk` 均编译原生 `openvpn-client` 端点与 `MASQUE/WARP` 支持，配合 `fusion-sub-worker` 的 `/singbox` 订阅即可一键导入 `CFPilot (VLESS+WS+ECH) → VPNGate (OpenVPN 住宅落地)` 链式叠加协议，生成器自动装配前置 `hp-front-*` 测速组并规避 `detour` 与 `routing_mark` 冲突，同时纳入 256MB 内存每组最多 3 条隧道保护。
- **HomeProxy 实时网络质量检测重构（`hp-netq`）**：
  - 国内 4 站（百度 / 腾讯 QQ / 淘宝 / 京东）及国内直连出口强制走 `china-dns` / 大陆 DNS + WAN 直连，修复代理解析污染、QQ `HTTP 501` 与直连出口误显示 `LAX` 的问题。
  - 海外 6 站（Google / YouTube / GitHub / ChatGPT / Claude / Cloudflare）改为与内置 sing-box 面板（`:9096/dashboard/#/groups`）一致的核心 Clash API `/proxies/<专用组>/delay` 并发实时真连接测速，自动对应各自专用分流组（如 `油管视频`、`代码托管`、`AI 服务 (非大陆)`、`奈飞与CF网络` 的独立负载均衡组、独立测速组、链式隧道或主节点），去除 180 秒锁定与 3 站轮转。
- **CF 优选 IP 升级至 v11.18.6（`sni-trace-v2`）**：修复安装脚本 heredoc 截断问题；新增对全部优选域名「已写入 DNS 的在用 IP + 实时解析 IP」配对 HomeProxy 对应节点真实 TLS SNI 的全量并发真连接实测（TCP + TLS + `/cdn-cgi/trace`）。

## 2026-12-01 合并（ac42u-fix 补丁 + 之前的修复，一个分支）
`ac42u-fix.patch` 是从较早的 78233929 做的，缺少之后的导入/订阅修复；这次三方合并成一份界面层：
- **保留补丁的**：fastdeps 索引、滚动保持、订阅队列 V3、开机就绪即跳过、uhttpd/rpcd 参数、规则 4、MASQUE（`masque_link`/`masque_json` 节点，masque:// / Xray / Throne JSON）。
- **补回之前的**：导入分享链接逐条容错（`HP_IMPORT_SUB_FIX_V2`）、按钮旁/右下角跟随视口的状态提示（不再 `location.reload()` 跳回页头）、`wget --tries=1`（死链不再卡 9 分钟）、残留锁自愈 + 15 分钟看门狗、**hiddify-core 版本/特性缓存**。
- 旧的 `HP_MASQUE_SUPPORT`（awk 版）去掉，统一用补丁的 MASQUE；补丁本身兼容旧字段（masque_private_key …）的节点。

| 问题 | 原因 | 修复 |
|---|---|---|
| 客户端设置 `XHR request timed out` | 每次打开页面 rpcd 都现跑一次 `hiddify-core version`（50 MB 程序，路由器上十几秒），rpcd 单线程，期间所有 ubus 请求排队超时 | `core_version_cached.sh`：按程序大小/时间缓存结果，开机服务后台预热；rpcd 不再等 hiddify-core |
| 节点多时仍会“页面无响应” | 索引后剩下的大头：`cbid()`/`lookupOption()` 里的 `String.format`；主题 `hpHeadCards`/`hpCapsules` 每批 DOM 变化都扫描整页所有 a/span/div 并反复强制排版；每行写内联列宽；屏幕外几千张卡片也要排版 | fastdeps V2：cbid 缓存、lookupOption 直接查索引、操作列宽改 CSS 变量、节点卡片 `content-visibility:auto`；主题扫描跳过节点表、对齐每个宽度最多 4 次（`HP_THEME_FAST`） |
| 超长订阅地址/密钥把页面横向撑宽 | 几百字符没有空格，不换行 | 单行省略号，鼠标悬停显示全文 |
| 「保存并应用」后切到别的标签页，5～10 分钟回来还在“正在应用” | 原版是带回滚的应用：页面要在 90 秒内不停发确认，浏览器把后台标签节流/冻结后确认发不出去，回来卡住，甚至改动被回滚；应用完还要整页重载（节点多时很慢） | `HP_BG_APPLY`：只改了 homeproxy 配置时由路由器端直接应用（不依赖页面确认），遮罩立即关闭，右下角提示后台进度，切回标签立即刷新状态，不再整页重载；改了网络等其他配置仍走原版安全流程。保存阶段复用索引（`HP_SAVE_INDEX`） |
| 更新订阅会断网：几十个订阅排队就重启几十次，每次约 1 分 40 秒；提示框停在“正在重启 HomeProxy…”看不到成功/失败 | 每个订阅跑完 `update_subscriptions.uc` 都会 stop/start 一次 | `HP_DEFER_RESTART`：队列 Worker 运行时只写 `restart-pending` 标记；队列清空（再等 8 秒合并连点）后 `hp_deferred_restart.sh` 先重新生成配置，和运行中一致就不重启，否则只重启一次。提示框立即显示 ✅/❌ 结果，再跟踪统一重启。另：Worker 改用纯 sh 看门狗（busybox `timeout` 会让 rpcd file exec 一直挂着）；“移除 N 个节点”改名为“移除全部订阅的节点” |
| 保存/保存并应用后「URLTest 节点」变回原始列表，刷新才好 | 卡片选择器只在首次 attach 时建一次，LuCI 保存后重画表单把它冲掉，MutationObserver 重扫又特意跳过 main_urltest_nodes | `HP_POOL_REBUILD`：重扫时发现未接管的原始行就重建 |
| 超长订阅地址把页面撑到几千像素宽 | 主题把 `.cbi-section-node-tabbed` 设成 `display:table`，表格按内容扩宽，`max-width` 无效 | 改 `display:flow-root`；地址单行省略，点击展开 / 再点收回 |
| 面板要彩色线框 + 3D 立体，每处颜色不同 | — | 保留 bovbo 的 `HP_RAINBOW`（双色线框）与 `HP_DYNLIST_WRAP`（点击展开）；`HP_NEON3D` 补 3D 文字、标题线框、输入框彩线、极光青可读性。修正 HP_DYNLIST_WRAP 在隐藏标签页里量到 left=0 导致限宽 1472px 仍溢出：跳过隐藏列表、切标签重算、`min(100%, …)` |
| 装了热修复“什么都没变” | LuCI 的 `?v=` 缓存键 = 软件包数据库修改时间，热修复不改软件包 → 浏览器一直用旧 JS | `HP_CACHE_BUST`：安装后 `touch` 软件包数据库；另附 `hotfix/hp-check.sh` 逐项检查 / 一键修复 |
| 双线 / 三线框、多余外框、文字重影 | HP_RAINBOW 的线框是 彩线+白缝+彩线 三层 box-shadow；标签栏 / 状态行外面还套了框；3D 文字用多层硬偏移阴影 | `HP_ONELINE`：胶囊 / 卡片 / 按钮 / 徽标 / 面包屑 / 页面标签统一 2px 单线贴边（各自颜色，实心按钮用同色系深一档）；去掉标签栏和状态行外框；文字只留一层柔和阴影；状态页分区标题改紧凑胶囊；极光青下日志标题可读 |
| 显示“运行中”但国内外全断、仪表盘白屏 | 订阅组整组进测速池后，几十上百个 MASQUE/WARP 节点全部生成为常驻端点（每个一条 QUIC 连接 + 一套用户态网络栈），RT-AC42U 被拖垮，DNS 和连接全部超时 | `HP_EP_CAP`：生成配置时每个在用的测速 / 故障转移 / 负载均衡组最多启用 3 个隧道节点（HP_EP_CAP2；RT-AC42U 只有 256MB 内存）（`uci set homeproxy.config.hp_tunnel_cap=N`，0 = 不限），超出写入日志；卡片选择器里选多了会黄框提示；`tools/hp-net.sh` 断网诊断 |
| 面包屑当前页胶囊外多一块白方块 | 主题给外层按钮的悬停 / 展开状态刷白底 | 外层按钮背景透明 |
| 点启动 / 重启后 HomeProxy“一直停住”，日志没任何提示 | 主节点是「禁用」(nil) 时原版启动脚本直接 return 1，不写日志 | `HP_NIL_LOG`：启动脚本写一行“主节点是「禁用」，客户端不启动…”；`hp-net.sh` 也会直接指出 |
| HomeProxy 显示运行中但全屋断网（国内也打不开） | 绕过大陆只在核心正常时有效：DNS 被转给 hiddify-core、LAN 53 端口被劫持到核心；核心卡死 / 崩溃 / 启动慢时国内域名也解析不了 | `HP_FAILOPEN`：`hp_guard.sh` 每 10 秒直接问核心 DNS 一个国内域名；连续 3 次没答（启动阶段 1 次）就撤掉 fw4 接管规则和 dnsmasq 转发 → 等于临时停用，国内照常、外网不通；连续 2 次正常自动切回。日志 `[GUARD]`；`uci set homeproxy.config.hp_failopen=0` 关闭 |
| 隧道节点限流是“盲选前 3 个”，选中的可能不通、跳过的反而能用 | 生成器不知道哪个节点能用 | `HP_EP_PICK`：先去掉完全相同的重复节点；按 `/etc/homeproxy/tunnel-health.json` 排序——测得通（延迟低优先）→ 没测过 → 测不通（24 小时后重新给机会）。`hp_guard.sh` 在核心正常 3 分钟后每分钟从 Clash API 记录测速结果（状态变化才写闪存）；主节点组全部测不通且还有没试过的隧道节点时，自动换一批重启（最多 15 分钟一次，`hp_tunnel_rotate=0` 关闭） |
| 只测启用的 3 个，跳过的从没测过；出口在中国的 WARP 也被选上 | 核心只能测配置里的节点 | `HP_TUN_SCAN`：每天 04:00（cron `#hp-tunscan`）`hp_tunnel_scan.sh` 不停 HomeProxy：把所有在用组里的隧道节点去重后每批 3 个起一个临时小核心（程序文件与运行中的核心共享内存，`GOMEMLIMIT=64MiB`；可用内存低于 `hp_tunnel_scan_minmem`（默认 40MB）就不测，测速中掉到 15MB 立刻杀掉测速核心），经各自本地端口请求 `https://1.1.1.1/cdn-cgi/trace`，记录延迟和出口国家（`loc=`）；出口 CN 的排除 7 天，测不通的不再占名额；按新记录重算每组该启用的 3 个，和正在用的组合不同才重启 HomeProxy，相同就不动。名字带 (CN)/[CN]/🇨🇳 的隧道节点一律排除。手动：`sh /etc/homeproxy/scripts/hp_tunnel_scan.sh now`；关闭：`hp_tunnel_scan=0` |
| 重启一次要好几分钟；装热修复要跑两次 fix | ① 启动脚本 `config_load` 把 600 多个节点整份读进 shell，一次重启读 3 遍；② 每次启动都跑节点清理和 `hiddify-core parse`（多加载一次 80MB 核心）；③ 停止 / 启动 / 直连保护切换 / 切回各重载一次防火墙和 dnsmasq（共 4 次）；④ 任何保存并应用、WAN 重连都完整重启；⑤ 安装脚本 `set -u` 下用了未定义的 `HPL_ROOT` | `HP_FAST_START`：`config_get` 改成 `uci get`；节点清理只在配置改过后跑，parse 不在启动时跑（`hp_check_config=1` 恢复），核心起不来时直连保护把核心报错写进日志；有直连保护时防火墙接管和 DNS 转发等核心 DNS 就绪后一次性生效（核心初始化期间全屋直连，重载只 2 次）；reload 先生成新配置算运行签名，没变不重启；核心软内存上限 `GOMEMLIMIT`（默认物理内存 45%，`hp_core_memlimit=0` 关）；隧道测速记录改为 5 分钟一次；`${HPL_ROOT:-}`；hp-check 不再写死 sha256、fix 后台 reload |
| 状态栏「当前节点」常显示「测速未通过」，延迟不醒目 | 当前节点的延迟只读核心的测速记录：单节点模式核心从不测，分组刚启动 / 刚切换时记录也是空的；而且没测到的结果也缓存 4 秒 | `HP_DELAY_PROBE`：记录为空时 RPC 立刻通过 Clash API 对当前节点测一次（`cp.cloudflare.com/generate_204`，2.5 秒超时，wget 只试 1 次），单节点 / 自动测速 / 故障转移 / 负载均衡都覆盖；没测到延迟不缓存，下次 5 秒轮询马上重试。`HP_NODE_PILL`：当前节点、延迟都是空心渐变描边胶囊（`#be93c5→#7bc6cc`，遮罩挖空的伪元素描边）；节点字色跟延迟（`:has()`，<800ms 绿、<1500ms 黄、其余和测速未通过红）；延迟数字渐变色加粗 + 渐变发光描边（两种主题分别调色） |
| 一次重启要好几分钟 | 原版每次启动加载 3 次核心（parse 检查、运行、查版本），低内存机器上很慢 | `HP_START_TIME`：配置和核心没变时跳过 parse、版本号缓存；日志记录「启动耗时 N 秒：生成配置 / 配置检查 / DNS·路由·进程 / 防火墙」 |
| 改了节点 / 订阅也要等核心重新初始化两分多钟；核心日志是 UTC 时间 | 每次重新应用都停掉核心、重新从闪存加载 80MB 程序；固件没装时区数据库，Go 程序不认 `/etc/TZ` 的 `CST-8` | `HP_HOT_RELOAD`：运行签名里只有核心配置变了时（节点、订阅、隧道组合）发 SIGHUP 让核心原地检查并换上新配置（沙箱里挂载的是文件本身，新内容写回原 inode）；核心拒绝新配置自动改完整重启；订阅统一应用、隧道换组、凌晨测速都走 reload；启动时后台预读核心程序；直连保护启动阶段 2 秒一测并记录耗时分解。`HP_LOCALTIME`：按 `/etc/TZ` 生成最小 TZif 时区文件，以 `TZ=/var/run/homeproxy/localtime` 交给核心（沙箱里一并挂载） |
| 核心启动慢到两分钟、热重载后核心被挤掉；延迟数字颜色看不出好坏 | 隧道测速脚本被意外杀掉时临时核心留成孤儿一直占内存；热重载期间新旧两份配置同时在内存里；延迟数字是固定渐变色 | `HP_HOT_MEM`：可用内存不够（默认核心匿名内存一半 + 40MB，`hp_hot_reload_minmem` 可调）不热重载、改完整重启。测速脚本记录 PID，残留锁 / 孤儿临时核心由下次测速、直连保护（约 30 秒一查）、`hp-check fix` 清理。延迟数字字色跟随延迟状态（绿 / 黄 / 红）。restart 时 cron 与 chown 的无关报错静音 |
| 每次启动、改节点都要等两分钟 | hiddify-core 放在固件只读区（squashfs xz），83 MB 程序在 234 MB 内存上反复解压读取，冷启动 `version` 就要 48 秒～4 分钟 | 固件默认不内置核心（`HIDDIFY_EMBED=none`），编译 `_full` / `_slim` 两个 IPK，刷机后装进可写区（UBIFS）：核心初始化 117 秒 → 6 秒。`HP_NO_CORE`：没装核心时 HomeProxy 不启动、日志写明安装命令；隧道测速也跳过；hp-check 提示核心位置和版本 |

无头 Chromium 实测 2067 个节点（模拟器里的 rpcd）：节点页主线程总阻塞 4.6s→2.3s，最长单次 2.8s→1.8s；加订阅地址 1.35s→0.38s；打字无卡顿。

热修复（不用重刷）：
- `homeproxy-ui-layer.sh` sha256 `e42341261b3f64ca97f32368bb83f16e0684deefb5211e511fab6a186827b556`
- `cfip-install.sh` (v11.18.35) sha256 `c4f91f5546e13103f7a42acda3f775aa20d91817226b5689bdad906aaa6fc6a1`

## 2026-12-01 修复（分支 ac42u-fix）
| 问题 | 原因 | 修复 |
|---|---|---|
| 节点页“正在载入视图…”卡死、浏览器提示页面无响应 | LuCI 表单联动检查每个选项都 querySelectorAll 整个页面，O(节点×选项×DOM)；原版 HomeProxy 就有（965 节点卡 118 秒） | `homeproxy-fastdeps.js`：检查期间建索引查表。实测 325 节点 9.5s→0.7s，965 节点 118s→1.4s，1925 节点 2.9s |
| 点击后弹回页头 | 保存/应用后表单整体重画、或整页刷新，页面高度归零 | 重画前锁高度、画完回到原位置；刷新前记位置、载入后恢复 |
| “更新 N 个订阅”一直转圈 / 只更新此订阅 0 个节点 | 请求被掐断时队列锁残留，Worker 永远等锁；Worker 被杀后状态永远是 running；连点重复入队 | 订阅队列 V3：残留锁 15 秒自动回收、Worker PID 校验、中断自动标记失败/自动重新拉起、防连点、单订阅 7 分钟/全部 30 分钟超时 |
| `/ubus/ ERR_INCOMPLETE_CHUNKED_ENCODING`、`XHR request aborted` | 开机服务每次重装并重启 rpcd；uhttpd 默认 3 并发、60 秒超时 | 开机已就绪即跳过；uhttpd 16 并发/300 秒，rpcd 120 秒 |
| MASQUE 订阅 `No valid node found (json, lines: 0)` | XiaoHaiSly HomeProxy 没有 MASQUE 节点类型，JSON 订阅只认数组/SIP008 | 新增 MASQUE 节点：识别 `masque://`、Xray JSON（`protocol: masque`）、Throne/sing-box JSON（`endpoints` 里 `type: masque`）；生成时 WARP 网段 → `warp` 端点（mode=masque），其他 → `masque` 出站 |
| 规则 4 | 之前 full 标签原样 | 去掉 `with_openvpn`（XiaoHaiSly 标签里本来没有 Naive），缺 `with_masque` 直接构建失败 |

## 2026-11-30 初版验证（本沙箱）
- 你上传的脚本原本是 Windows 换行（CRLF），放进 `custom/` 时已转成 LF，内容没有改动。
- 你的 `homeproxy-ui-layer.sh`：在 XiaoHaiSly@bca5d944 上用 BusyBox ash 执行 `install`，所有锚点都匹配，状态检查全部正常；再执行一次不会产生任何改动（幂等）。
- 完整流程跑通：SDK 编译 → IPK → Kwrt IB → 解包检查（13 项全部 OK）。固件 43,980 KiB，overlay 估计剩约 70 MiB。
  - ImageBuilder 默认包里不在你出厂清单中的，只去掉了 `luci-app-upnp` 和 `luci-app-fan`。
  - manifest 里有 `hiddify-core 6.0.0-r1`、内核 `6.12.118~1-r1`、Vantage 1.2.2。
- 沙箱只有约 2 GB 内存，hiddify-core 只能用 slim 标签测试，所以 `out-sample/` 是 slim 版。full 标签在 GitHub Actions 上编译，固件预计约 50 MB。
- 第二轮（加入理想图例主题 + CF 优选 IP）：重新打包 luci-app-homeproxy（界面层 v25）→ `STAGES=ib`，解包检查 **17 项全部 OK**（新增 4 项 CF 优选 IP 检查）。沙箱测试固件 40,350 KiB（slim hiddify + slim Dashboard）。
- 界面在无头 Chromium 里用模拟的 HomeProxy 页面结构截图核对过两套配色（不是真机 LuCI）。
- **没有上机测试过**。

## 2026-12-24
- HomeProxy UI layer rebuilt against upstream `homeproxy-2026.12.22-r1`; layer version `lee-20261224.1`.
- build.sh no longer skips UI layer or stage verify; HP_SKIP_UI_LAYER removed.
- HomeProxy version resolves to latest GitHub release by default.
