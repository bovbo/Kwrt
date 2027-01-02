# 云上老兵·家宽 路由端（HomeProxy + Hiddify Core）

把 Windows 版 [laobing-homeip-windows](https://github.com/zjh012600/laobing-homeip-windows) 的业务逻辑搬到 OpenWrt / Kwrt 路由端：
**homeipd** 只做节点发现、订阅导入、刷新、测速调度与真实出口校验，代理全部交给现有
**HomeProxy**（[XiaoHaiSly/luci-app-homeproxy](https://github.com/XiaoHaiSly/luci-app-homeproxy)）+ **hiddify-core**
（[bovbo/Kwrt](https://github.com/bovbo/Kwrt) ac42u-hiddify-6 / RT-AC42U，256 MB 内存）。不引入 mihomo，也不额外装 usque/openvpn 二进制。

> 精度说明：本项目在开发机（Windows）上编译、跑单测、离线生成配置；2026-12-30 已在真实 RT-AC42U（Kwrt 25.12.7）上装过一次，
> procd 服务、LuCI 后端、HomeProxy 生成、真实出口校验已有真机结果（见「真机验证结果」一节）。
> 仍未验证或仍失败的项在第「未验证」一节逐项列出。

## 上游职责

| 上游 | 职责 | 本项目怎么用 |
| --- | --- | --- |
| `laobing-homeip-windows` | 家宽节点获取、WARP、配对、出口切换业务逻辑 | 移植 VPNGate 五源拉取/排序、.ovpn 解析、链接与订阅解析、配对面板换出口接口；断线保护与测速口径改为路由端端到端校验 |
| `XiaoHaiSly/luci-app-homeproxy` | 节点、订阅、分流、URLTest、故障转移、LuCI 界面 | 不改 HomeProxy 界面文件；只给 `generate_client.uc` 打补丁（6 处，见 `.patch`） |
| `hiddify-core` | ARM 路由端代理执行（openvpn-client / warp 端点、TUN、转发） | 原生 OpenWrt 包独立安装，不重复打包；免费家宽直接用它的 `warp` + `openvpn-client` 端点 |
| `bovbo/Kwrt` | 固件集成、交叉编译、GitHub Actions | 产物为静态二进制 + 安装脚本 + OpenWrt 包 Makefile；`.github/workflows/build.yml` 做测试、LuCI 资产检查、交叉编译和 QEMU 冒烟 |

## 架构与数据流

```
LuCI · HomeProxy 中文管理界面（节点/订阅/分流/URLTest/故障转移）  ← 不改主界面
        │ /etc/config/homeproxy（homeipd 写入 homeip_xxx 节点段，type=homeip）
        ▼
HomeProxy generate_client.uc（homeip 补丁）
  ├─ 读取 /var/run/homeip/profile.json（tmpfs，homeipd 生成）
  ├─ homeip_tag 节点 → 直接使用片段里的 outbound / endpoint（不按 type 生成）
  ├─ 合并 endpoints: WARP + VPNGate openvpn-client；outbounds: 配对/导入订阅节点
  ├─ 生成 homeip-auto-out (urltest) / homeip-out (select)
  ├─ 生成 homeip-check-in（127.0.0.1:mixed_port+9，固定路由到 homeip-out，仅供校验）
  └─ main-out 是 urltest/fallback/balancer 且未含 homeip 节点时追加 homeip-out
        │ 生成 /var/run/homeproxy/hiddify-core-c.json
        ▼
hiddify-core（HomeProxy 启动，唯一代理内核）
        │
        ▼
Kwrt 防火墙 / nftables（原样不动）

homeipd（procd 服务）
  ├─ 定时拉 VPNGate 清单（五源 HTTPS 竞速）→ 解析 .ovpn → 写 tmpfs 片段
  ├─ 定时拉配对订阅（可选）与导入订阅（可选）
  ├─ 片段变更 → 同步 /etc/config/homeproxy 的 homeip 节点 → 重载正在运行的 HomeProxy
  ├─ 定时真实延迟测速（经每台 homeip 节点发真实 HTTP 请求）→ 选最快 → 调度
  └─ 定时端到端出口校验（TCP/UDP/IPv6/大陆直连）→ 写 /var/run/homeip/status.json
```

### HomeProxy 节点管理

- homeipd 把片段里每个节点写成 `/etc/config/homeproxy` 的 `config node 'homeip_xxx'` 段：
  `type='homeip'`、`label`、`homeip_tag`（指向片段 tag）、`homeip_kind`、`country`、`address`、`port`。
- 只增删改 `homeip_` 前缀的段，其他 HomeProxy 节点、分流、DNS 配置不碰。节点被删除时同时清理
  `main_urltest_nodes` / `main_fallback_nodes` / `main_balancer_nodes` 里对它的引用；若 `main_node` 指向它则改为 `nil`。
- `generate_client.uc` 补丁让这些段直接映射到片段里的真实 outbound/endpoint，所以：
  - HomeProxy 节点页能看到这些节点（类型显示为 `homeip`）；
  - 主节点下拉框、URLTest / 故障转移 / 负载均衡列表可以选它们；
  - 用 `homeipd switch -node <标签|段名>` 或在 HomeIP 页面点「切换为主节点」即可切换并重载 HomeProxy。
- 用 `uci show` 比对再做 `uci batch` 写入，内容没变时不 commit、不重载。

### 免费家宽出口（无需 VPS）

- WARP 前置：hiddify-core 原生 `warp` 端点，`mode: masque`、`vhttp: h2`。一个片段只建一个 WARP 端点，所有免费家宽节点共用它作为前置出口（WARP 算 1 条隧道；多建 WARP 只会多占内存和隧道名额，不增加出口）。
- 家宽节点：VPNGate `.ovpn` 转 `openvpn-client` 端点，内联 CA/cert/key/tls-auth、`vpn/vpn`、`data_ciphers`/`auth`、
  `mtu 1200`/`mss_fix 1160`，`detour` 指向 WARP 端点。
- 节点来源：优先拉取 VPNGate 节点浏览器排行源（`rank_url`，默认 `https://boat.gigi-3e5.workers.dev/api/servers`），失败自动回退 VPNGate 五源；
  排行源没有协议/端口字段，从返回的 `configDataBase64` 里的 `.ovpn` 解析，按 score 降序。
  所有清单源只允许 HTTPS（拒绝 HTTP 明文和 HTTPS 降级重定向）；节点 IP 必须是 IPv4 并去重，内联配置限制 512 KiB。
- **WARP 强制前置**：免费家宽节点不能直连；`warp_front=0` 或 `max_tunnels=1`（放不下 WARP + 1 台 VPNGate）时会跳过免费家宽并记错，
  `--no-warp` 已禁用。`.ovpn` 只映射白名单字段，校验 IPv4、端口、CA 证书 PEM、客户端证书/私钥和 tls 密钥块，`data-ciphers` 去重。
- **WARP 前置出口（`warp_detour`，可选）**：留空时 WARP 端点直连 Cloudflare MASQUE。部分宽带直接访问 `cloudflareaccess.com` / MASQUE 地址会超时，
  这时把 `warp_detour` 设为一个已可用的 HomeProxy 节点标签或分组名（例如 `option warp_detour 'FI-Hetzner_Online'`），WARP 端点就会经它出站。
  不要填包含 homeip 节点的组（例如主节点为 urltest 时的 `main-out`），否则会形成回环。openvpn-client 端点保留 `auth_retry=nointeract`，
  避免 VPNGate 偶发 AUTH_FAILED 后端点永久不可用。
- 默认最多 `max_free_nodes` 台（默认 12），且隧道类受 `max_tunnels` 约束（默认 13，0 = 不限制）。
  隧道口径（lee 定版）：隧道总数 = 免费家宽台数 + WARP 前置 1 条 + 导入节点中的隧道类
  （wireguard/masque/openvpn endpoints）；vless/vmess/hy2/tuic/anytls/ss/trojan/socks5 等普通
  outbound（含 sing-box JSON、base64 订阅里的）不是隧道，不占额度、不限量、不会被截断。
  所有来源合并后只把隧道类硬性截断到 `max_tunnels`，同时按保留对象的 tag 重建节点列表，
  被截掉的隧道不会在节点列表/HomeProxy UCI 中留下孤儿节点；依赖被截隧道的节点直接丢弃
  （fail-closed，不改直连、不留悬空 detour）。
  `homeipd status` 的 `active_tunnels` 只数隧道类，确保不超上限（RAM 256MB 可控）。
- **内存保护**：刷新时若 `MemAvailable < 48MB`，本次片段自动把同时运行隧道上限降到 12 条（WARP + 11 台免费节点），
  节点列表与 HomeProxy 节点段同步重建；只影响本次片段，不修改 `/etc/config/homeip` 的 `max_tunnels`，内存恢复后下次刷新自动恢复原上限。
- **选台（稳定榜）**：原本地双跳订阅的稳定榜并入 homeip（双跳订阅机制退役，前置只留 WARP）。
  稳定分 = 运行时长（封顶30天）45% + 纯净度 35% + 速度（封顶500Mbps）20%，在线人数>150 扣分；
  `select_stable_mode=add`（默认）稳定榜先占一半名额、其余纯净·速度补满，`only` 只用稳定榜，`off` 关。
  设置在 HomeIP 页「选台设置」或 UCI `select_*`（最短天数/最低纯净/同网段上限/国家/最高风险/只要纯净住宅），
  默认值即原双跳设置（追加/2天/纯净50/同网段2），旧 UCI 没有这些行也按默认生效。
- **纯净度与并发预筛**：纯净度源（ono/mi99）按 IP 叠加到候选排序；WARP 前置候选（HomeProxy 节点）也按纯净度档位 + 健康衰减分排序。
  speedtest/verify 先用 Clash API 并行预筛候选（内存紧张时并发 2，否则 4），预筛超时/认证失败的节点不再进入串行实测。

### 配对订阅（可选）与导入订阅

- `pairing_url` 留空即不访问面板、不占内存；填入自家面板短链则拉取并转成 outbounds，`panel_country` 可开机切面板出口。
- `subscription_urls` 可加多条：节点链接、整串 base64、sing-box JSON（`outbounds`+`endpoints`）、Clash/Mihomo YAML（`proxies` 段，含 wireguard/masque/openvpn 转 endpoints、普通协议转 outbounds、`dialer-proxy` 链式前置按订阅内名字/组名解析，解析不到前置的节点跳过不留悬空 detour）。导入的隧道类与免费家宽共用 `max_tunnels` 额度，普通节点不限量；隧道截断会在来源里明说。
- **WARP 节点分类（lee 定版）**：导入 WARP 类节点（wireguard/masque/AmneziaWG 等）按出口国家分类——
  CN 的只作 VPNGate 家宽前置候选（tag `homeip-warp-cnfront-*`，不进 `homeip-auto-out`/`homeip-out` 出口组、
  不写主节点段、不能切成主节点，CN 出口是 Cloudflare 机房出口不是家宽）；非 CN 的可直连当出口保留，
  标注「WARP·直连出口」；国家判不出的标注未知、同样不进自动组（未知不等于非 CN，不假装），
  手动切主节点仍可。国家判定用节点名/colo/服务器名里明示的信息（国旗、中文/英文国名、国家代码、colo），
  纯净度源没有国家字段，判不出就是未知。来源行写清三类数量，页面节点表标注前置/直连/未知。
- 面板换出口 CLI：`homeipd exit-list -u <短链>`、`homeipd exit-switch -u <短链> -country JP`。

### 真实延迟测速与调度

- `speedtest`（定时 `speedtest_interval`，默认 600 秒，也可在 LuCI 点「真实延迟测速」）：
  - 先按纯净度档位 + 健康衰减分排序，并用 Clash API 并行预筛候选，跳过认证黑名单与预筛失败节点；
  - 逐台把 `homeip-out` 选到通过的节点，再经 `homeip-check-in` 请求 `speedtest_url`（默认 `https://cp.cloudflare.com/generate_204`）；
  - 请求真实穿过 WARP + OpenVPN/订阅节点，延迟包含整条家宽链路；失败记原因；
  - 预筛并发执行，真正建连测速仍串行，避免同时在 256 MB 路由器上拉起多条隧道；
  - 测完把 `homeip-out` 停在最快节点（供校验和外部使用）；`auto_switch=1` 且 HomeProxy 主节点当前是
    homeip 节点时，自动把主节点切到最快那台并重载。结果写 `/var/run/homeip/speed.json`，`homeipd status` 可见。
- 若 HomeProxy 主节点是 URLTest/故障转移，则由 HomeProxy 自己的测速与故障转移选节点。

### 断线保护：经真实节点端到端校验

`homeipd verify`（定时 `verify_interval`，默认 300 秒）不再只比较直连出口 IP：

1. 选节点：候选先按纯净度 + 健康画像排序并并行预筛；`verify_node` 指定 > 最近测速最快 > 纯净度/健康最优节点；
   认证失败节点临时拉黑 30 分钟并自动换下一台候选；通过 Clash API 把 `homeip-out` 组选到选定节点。
   OpenVPN 认证失败只写在 hiddify-core 的 debug 日志里：`generate_client.uc` 补丁在 `/var/run/homeip/profile.json` 存在时
   自动把生成配置的核心日志级别提升为 `debug`，用户不需要改 HomeProxy 的 `log_level`（HomeProxy 的 `clean_log.sh` 把日志限制在约 50KB）。
2. **TCP 出口**：经 `homeip-check-in`（`127.0.0.1:5339`，规则固定路由到 `homeip-out`）请求 `cdn-cgi/trace`，取真实出口 IP/loc/warp/colo；
   请求失败、出口 IP 等于直连出口、或 loc=CN 都判失败；CN + warp=on 明说「CN WARP 机房出口，
   不算家宽通过，只能当前置」；非 CN + warp=on 通过但如实标注「WARP 直连出口，是机房出口不是住宅家宽」。
   CN WARP 前置与国家未知 WARP 永不作校验/测速/自动切换候选。
3. **UDP 出口**：经同一入站做 SOCKS5 UDP ASSOCIATE，向 `1.1.1.1:53` 发 DNS A 查询，校验事务 ID、rcode 与应答记录。
4. **IPv6 出口**：本机有 IPv6 时，经节点请求 `https://[2606:4700:4700::1111]/cdn-cgi/trace`，必须拿到 IPv6 出口且与直连 IPv6 不同；
   被回退成 IPv4 或与直连 IPv6 相同都判失败。本机无 IPv6 时该子项标记「跳过」。
5. **大陆直连路由**：用 `ip route get 223.5.5.5` 与 `ip -6 route get 2400:3200::1` 检查 CN IPv4/IPv6 路由不落在 HomeProxy tun
   （`infra.tun_name`，默认 `singtun0`）；CN IPv6 被路由进 tun 判泄漏失败，没有 IPv6 路由时该子项只记录。
6. **防火墙**：`nft list ruleset` 里必须存在 HomeProxy 表，否则判失败。

说明与局限：
- 第 5 项只检查路由器自身的主路由表；**LAN 客户端经防火墙透明代理时的大陆直连**由 HomeProxy 的 nft 规则决定，本项目不修改它，
  真正完整的泄漏验证需要在 LAN 客户端上分别用 TCP/UDP/IPv6 访问大陆目标实测。
- `homeip-check-in` 只监听 127.0.0.1，不接收 LAN 流量。
- Clash API 端口默认 `dashboard_port+1`（9097），密钥取 `config.dashboard_secret`。
- `speedtest_url`、`cdn-cgi/trace` 需要路由器能访问；访问不到会判失败（并不代表代理本身一定不可用）。

## 精简中文 LuCI 页面

新增独立页面 **服务 → HomeProxy → HomeIP 家宽**，不改 HomeProxy 主界面文件：

- 显示：节点数、HomeProxy 当前主节点、同步开关、节点来源、最近测速最快节点、真实出口与逐项校验结果；
- 节点表格：节点名、来源（VPNGate 免费家宽/配对订阅/导入订阅）、国家、服务器、真实延迟、是否当前主节点；
- 操作：「刷新节点」「立刻校验」「真实延迟测速」「切换为主节点」「诊断」（显示 HomeProxy 状态、内存、健康画像与最近错误）。

文件：`router/luci-app-homeip/`（rpcd ucode 后端 `luci.homeip`、menu.d、acl.d、JS 视图），安装脚本和 Makefile 都会装进固件。

## RT-AC42U 约束对照

| 约束 | 实现 |
| --- | --- |
| 不引入 Mihomo 常驻 | 没有 mihomo/usque/openvpn 外部进程；只用 HomeProxy 的 hiddify-core |
| hiddify-core 独立安装不重复打包 | 本包只装 `/usr/bin/homeipd`、init、UCI、HomeProxy 补丁、LuCI 页面；依赖 `hiddify-core`、`luci-base` |
| 大文件不进 SquashFS | 不内嵌 VPNGate 清单；清单缓存、片段、状态、测速结果都在 `/var/run/homeip`（tmpfs）；持久配置只有 `/etc/config/homeip` |
| 大陆 IPv4/IPv6 直连 | 不修改 HomeProxy 的 DNS/分流/防火墙；新增校验入站只走 127.0.0.1 并有高优先级规则；大陆规则仍是 geosite-cn / geoip-cn 直连 |
| WARP/OpenVPN 路由不破坏 nftables | 不新增路由表、nft 规则或网卡；WARP 与 OpenVPN 都是 hiddify-core 内部 endpoint |
| 断线保护验证真实出口 | 见上：经真实节点做 TCP/UDP/IPv6 出口校验 + 大陆直连路由检查 + HomeProxy nft 表检查 |

## 构建

```sh
go vet ./... && go test ./...

GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o homeipd-linux-armv7 .
```

6 个架构：amd64、arm64、armv7、mipsle、mips、riscv64。GitHub Actions 还会检查 LuCI JSON/JS/脚本语法，并用 QEMU 跑 `-version` 冒烟。

## 安装到 Kwrt（RT-AC42U）

前置：已安装 XiaoHaiSly 版 `luci-app-homeproxy` 及其 `hiddify-core`，并且该 hiddify-core 带 `with_openvpn`、`with_masque` 构建标签。

```sh
# 把 dist/laobing-homeproxy-router-0.1.0/ 整个目录用 scp 传到路由器 /tmp/
cd /tmp/laobing-homeproxy-router-0.1.0
sh install.sh                 # 自动按 uname -m 选二进制；--uninstall 卸载并还原 HomeProxy 脚本
```

或在 OpenWrt SDK 中把 `router/Makefile` 作为包 `homeip` 编译。安装脚本会备份原 `generate_client.uc` 到 `generate_client.uc.homeip.orig`，
不改 HomeProxy 的防火墙、DNS 与 UCI 主配置。

`install.sh` 同时支持发布包扁平目录和仓库 `router/` 目录（自动识别 `files/`、`homeproxy/`）：
- `HOMEIPD_BIN=/path/to/homeipd` 可显式指定二进制；不指定时依次找当前目录、仓库上级目录的 `homeipd-linux-<arch>` / `homeipd`；
- 重复执行安全：保留已有 `/etc/config/homeip`，已是补丁版时保留原备份，上游新版被强制替换前会先备份；
- `generate_client.uc.patch` 的路径相对项目根 `router/homeproxy/`，CI 在 `router/homeproxy/` 下用 `.orig` + patch 生成并逐字节比对 `generate_client.uc`。

安装前会比对路由器上的 `generate_client.uc` 与随包上游基线 `generate_client.uc.orig`：
- 相同或已带 homeip 补丁：直接安装；
- 不一致（HomeProxy 升级过）：默认停止安装，避免用旧基线覆盖新版脚本；确认兼容后可用 `HOMEIP_FORCE=1 sh install.sh`；
- `sh install.sh --uninstall` 会同时删除 `/etc/config/homeproxy` 里所有 `homeip_` 段、清理主节点/URLTest/故障转移/负载均衡引用，并重载 HomeProxy。

运行期保护：`homeipd` 每次写 HomeProxy 节点前确认已安装的 `generate_client.uc` 含 `homeip_merge`；
若 HomeProxy 包升级把脚本覆盖了，会跳过写入并在刷新结果/日志里报错，提示重装补丁，不会把坏节点推进 HomeProxy。

### 配置（/etc/config/homeip 常用项）

`enabled`、`include_free`、`warp_front`、`warp_detour`、`warp_detour_auto`、`max_free_nodes`、`max_tunnels`、`rank_url`、`refresh_hours`、`verify_interval`、`speedtest_interval`、
`speedtest_url`、`auto_switch`、`homeproxy_uci`、`verify_node`、`check_port`、`proxy_mixed_port`、`pairing_url`、
`subscription_urls`、`homeproxy_reload`、`panel_country`、`tmp_dir`。

```sh
/etc/init.d/homeip restart
homeipd status                 # 节点、来源、主节点、测速、校验状态（JSON）
homeipd verify                 # 立刻端到端校验一次
homeipd speedtest              # 立刻测速并调度
homeipd switch -node <标签或段名>
homeipd refresh                # 立刻刷新节点、写 HomeProxy 节点并重载
logread -e homeip              # 日志
```

## 已做的验证（本机）

- `go vet ./...`、`go test ./...` 通过；单测覆盖：VPNGate/.ovpn/链接解析、`.ovpn` 字段映射、
  `NodeSection`、`uci show` 解析、`/etc/config/homeproxy` 批处理脚本生成与幂等、不触碰非 homeip 节点、
  HomeProxy 信息解析（端口 5339/9097）、DNS 查询构造、隧道上限换算与硬截断（endpoints + 订阅 outbounds 统一计量、
  截断后节点列表一致、缺失 detour 端点丢弃）、节点浏览器排行源 JSON 解析与排序、VPNGate 仅 HTTPS、
  无 WARP 拒绝生成直连节点、.ovpn 字段校验与 `data-ciphers` 去重、非法/重复排行节点过滤。
- 交叉编译 6 个架构静态二进制成功；`install.sh`、`homeip.init` 通过 `sh -n`；LuCI 菜单/ACL JSON 通过解析；
  LuCI JS 通过 Bun 语法打包检查。
- 用 `seed.csv` 离线生成片段：1 个 `warp` 端点 + 每节点 1 个 `openvpn-client` 端点；`homeipd status` 能看到
  `node_list` 的段名（如 `homeip_free_JP_219_100_37_85`）、服务器与端口。
- `generate_client.uc.patch` 已按 RT-AC42U 当前 Kwrt（12.23.2026）HomeProxy 的 `generate_client.uc`（143337 字节，md5 `54f01954bbaf5d251155fc9f57344a61`）重做基线：
  7 个 hunk，随包 `generate_client.uc.orig` 打补丁后与 `generate_client.uc` 逐字节一致（CI 也做这项检查）。
  补丁相对原版增加了对 `homeip_tag` 节点的跳过（含固件版 HP_CHAIN_DETOUR 节点扫描循环）、`selector` 组、带 detour 的端点不写 `routing_mark`。
- 刷新时片段内容变化会触发重载，不变不重载；SIGHUP 重读配置后会重建所有定时器；启动后约 20 秒先校验一次、45 秒先测速一次。

## 真机最小冒烟步骤（RT-AC42U / Kwrt）

把发布包传到路由器后执行脚本（或按下面手动逐条跑）；每步看什么结果：

```sh
cd /tmp/laobing-homeproxy-router-0.1.0
sh smoke.sh .
```

`smoke.sh` 会先跑一遍 `install.sh`，再依次检查 7 步并打印 PASS/FAIL/WARN。手动等价步骤：

1. **安装**：`sh install.sh` → 退出码 0；`/usr/bin/homeipd`、`/etc/init.d/homeip`、`/etc/config/homeip`、
   `/etc/homeproxy/scripts/generate_client.uc`（含 `homeip_merge`）和 LuCI 4 个文件都存在。
2. **服务 / run**：`/etc/init.d/homeip restart && pidof homeipd` → 有 PID；`logread -e homeip | tail -20` 应看到
   `节点片段已更新：N 个节点`，没有 `HomeProxy 生成脚本没有补丁` / `写入 HomeProxy 节点` 错误。
3. **status**：`homeipd status` → JSON 里 `nodes > 0`、`node_list` 非空、`active_tunnels <= config.max_tunnels`、
   `config.max_tunnels` 是配置的上限（默认 3）、`sources` 有来源记录。
4. **refresh**：`homeipd refresh` → 输出 `ok: N 个节点 -> /var/run/homeip/profile.json` 且退出码 0；
   离线时失败但旧片段会保留。
5. **verify**：`homeipd verify` → 退出码 0，JSON `"ok": true`，`checks` 里 `tcp_exit`、`udp_exit`、`cn_direct_route`、
   `firewall_homeproxy` 为 `ok`（无 IPv6 时 `ipv6_exit` 显示 `skipped` 属正常）；`exit_ip` 不能等于直连出口 IP。
6. **ucode 语法**：`ucode -c /etc/homeproxy/scripts/generate_client.uc` 与
   `ucode -c /usr/share/rpcd/ucode/luci.homeip` → 都退出码 0、无报错输出。
7. **LuCI 后端**：`/etc/init.d/rpcd restart && ubus call luci.homeip status` → 返回 `"ok": true` 的 JSON；
   `uci show homeproxy | grep -c '^homeproxy\.homeip_.*=node'` 应等于 `homeipd status` 的 `nodes`；
   再在 LuCI 打开「服务 → HomeProxy → HomeIP 家宽」，确认节点表、来源、按钮都渲染。

## 真机验证结果（RT-AC42U / Kwrt 25.12.7，2026-12-30）

按下面第 7 步在路由器上实际执行过（先卸载 `feature/homeip-vpngate` 的旧实现并备份，备份在路由器 `/tmp/homeip-backup.tar.gz`）：

- `install.sh`、procd 服务 `homeipd`、`/var/run/homeip/profile.json`、`/etc/config/homeproxy` 的 `homeip_*` 节点段写入与清理正常；
- `ucode -c` 检查 `generate_client.uc` 与 `luci.homeip` 均退出 0；`ubus call luci.homeip status` 返回 JSON；
- HomeProxy 生成的 `/var/run/homeproxy/hiddify-core-c.json` 含 `homeip-warp-front`、两台 `homeip-free-*` openvpn-client 端点、
  `homeip-auto-out`、`homeip-out`（原先把 type 写成 `select` 被 hiddify-core 6.2.1 判为 unknown outbound type，已改为 `selector`）、
  `homeip-check-in`（127.0.0.1:5339）和第一条 `homeip-check-in → homeip-out` 规则，hiddify-core 6.2.1 能正常加载；
- `homeipd verify`：`node_select` 通过（Clash API 9097 选中节点生效）；配置 `warp_detour='FI-Hetzner_Online'` 后 WARP 端点连通，
  一台 VPNGate 节点 TCP 出口校验通过（`exit_ip=219.100.37.245`，JP/NRT，延迟约 7 秒，`warp=off`）；`cn_direct_route`、`firewall_homeproxy` 通过；
- 这台宽带直连 Cloudflare MASQUE（`cloudflareaccess.com` / 162.159.198.2:443）超时，必须用 `warp_detour`；
  VPNGate 免费服务器经常 `AUTH_FAILED`（`auth_retry` 已改 `nointeract`），同一批节点不是每次都能连上。
- **WARP 前置自动回退**：`warp_detour` 留空 + `warp_detour_auto=1` 时，刷新订阅后节点标签变化，
  `homeipd refresh` 会自动从 HomeProxy 普通节点（排除 homeip_/分组/CDN 类 vless/vmess/trojan）里挑一个可达前置，
  逐个写片段、重载 HomeProxy、用 Clash API `/proxies/homeip-warp-front/delay` 实测 WARP 路径（最多 3 次真实尝试），
  超时类错误重试到 45 秒、明确错误快速失败；`doVerify`/`doSpeedtest` 前也会先 `ensureWarpDetour`。
  真机已验证：自动选中 `FI-Hetzner_Online`（hysteria2）并 `WARP 前置说明：自动选择并实测通过`，Clash delay 694–2800 ms。
- **UDP 出口**：真机确认不是 mixed 入站 UDP 转发问题。部分 VPNGate 服务器只转发 TCP（同一节点 TCP 出口正常、
  UDP DNS 超时），支持 UDP 的节点两者都通过。已把 `udp_exit` 调整为警告（warn），不再让整体 verify 失败；
  `Check` 结构新增 `warn` 字段，LuCI 显示「警告」。
- **真实延迟测速**：`homeipd speedtest` 真机跑通，最好节点 `homeip-free-JP-115.179.206.241`（约 4.2–4.8 s）；
  坏节点 `115.179.206.241`/`115.179.206.241` 连接被重置时测速失败并记录原因；全部失败时把 `homeip-out` 切回 `homeip-auto-out`。
  测速 URL 失败后自动回退 `https://www.gstatic.com/generate_204`、`https://1.1.1.1/cdn-cgi/trace`。
- **自动切换主节点**：`homeipd switch -node homeip-free-JP-115.179.206.241` → 50 s 后 `homeipd speedtest` → `main_node` 自动变为
  `homeip_free_JP_219_100_37_53`（随后已恢复 `urltest`）。
- **LuCI 页面**：在浏览器打开「服务 → HomeProxy → HomeIP 家宽」渲染正常：WARP 表单（指定节点标签 + 自动回退复选框 + 保存按钮）、
  状态、来源、2 台节点表、延迟、★最快、切换按钮；已逐个点「刷新节点」「立刻校验」「真实延迟测速」「切换为主节点」「保存 WARP 前置」，
  通知与状态均更新；`真实出口：` 不再显示 `[object HTMLElement]`。
- **auth_retry=nointeract**：生成的 `/var/run/homeproxy/hiddify-core-c.json` openvpn-client 端点含 `"auth_retry": "nointeract"`。

## 真机验证结果（2026-12-31 补充）

- **内存保护**：路由器可用内存约 36–41MB；临时用 tmpfs 占 16MB 使 `MemAvailable=22MB` 后执行 `homeipd refresh`，
  片段自动截到 12 条隧道（1 WARP + 11 free），`sources` 写明「内存可用 22MB 低于 48MB，已自动把同时运行隧道降级到 12 条」，
  `status.nodes=11`、`active_tunnels=12` 与 `/etc/config/homeproxy` 的 11 个 `homeip_free_*` 段一致；`max_tunnels` 配置仍为 13（未被永久改写）。
- **LuCI 诊断**：真实浏览器登录后点「诊断」，首次因 ACL 未放行 `diag` 返回 `Access denied`；补上 `luci-app-homeip` ACL 的 `diag` 后重试成功，
  通知显示「HomeProxy=运行中 · 内存可用 23/234 MB（内存紧张） · 健康记录 24 条 · 主节点 urltest」。
- **LAN 客户端检查**：`router/lan-check.sh http://10.0.0.1:5330` 在 LAN 主机（10.0.0.223）实测：
  直连大陆 IPv4/IPv6 `www.baidu.com` 均 HTTP 200，大陆 IPv4 223.5.5.5 已连通；经 5330 代理 IPv4 `www.google.com` 204、
  出口 IP `132.243.30.210`，代理 IPv6 `ipv6.google.com` 204。
- **认证失败拉黑与换候选**：临时把 profile 第一台 OpenVPN 节点的用户名/密码改错，hiddify-core（debug 日志）出现
  `session ... failed; retrying in 1s: authentication failed`；`homeipd verify` 写入 `health.json`：
  `"error": "AUTH_FAILED: ..."`、`"auth_failed": true`、`"auth_at": "2026-12-31T09:39:08Z"`，自动跳过该节点并切到
  `homeip-free-KR-220.118.39.41` 校验通过（出口 KR）；随后 `homeipd speedtest` 对该节点输出「认证失败临时拉黑，跳过」，
  `best` 为 `homeip-free-KR-220.118.39.41`。测试后已还原 profile、health 与 HomeProxy log_level。

- **认证失败检测不依赖手动 debug**：`generate_client.uc` 补丁在 homeip 片段存在时自动把生成配置的核心日志级别设为 `debug`
  （HomeProxy UCI 的 `log_level` 仍为 `warn`，日志由 `clean_log.sh` 限制在约 50KB）。真机再次改错节点凭据后，`homeipd verify`
  写入 `"auth_failed": true`、`"auth_at"` 并切到 `homeip-free-JP-111.96.156.52` 校验通过；`lan-check.sh` 改用多目标查询出口 IP，
  连通性通过但 IP 查询失败时明确提示「不算出口失败」。

## 与 homeproxy-ui-layer 共存

如果路由器装过 `homeproxy-ui-layer`（如 `lee-20261227.35`），它的清单会管理
`generate_client.uc`、`/etc/init.d/homeip`、`/usr/libexec/homeip/*`、`luci-app-homeip` 的菜单/ACL 和旧版
`view/homeip/homeip.js`。开机自检发现哈希不一致时会把这些文件重装成旧版，覆盖 homeip 补丁和页面。
处理：备份后从该脚本的生成清单（`hp_manifest`）删除这 7 行，再执行 `install.sh`；否则每次重启都会回到旧版。

## 未验证（需要在 RT-AC42U 真机确认）

- **内存占用**：未采集 hiddify-core 与 homeipd 的 RSS；真机可用内存常在 30–45MB，建议用 `free` / `/proc/<pid>/status` 观察。
- **路由器 IPv6 直连出口**：路由器有全局 IPv6 地址但 `curl -6` 海外 trace 仍失败，`verify` 的 `ipv6_exit` 仍标记跳过；
  LAN 客户端直连大陆 IPv6 正常，经代理（main-out）IPv6 可用，但经 homeip 节点（5339）测 IPv6 未通过，需运营商/节点侧进一步确认。
- **节点不支持 IPv6**：真机日志显示经 homeip 节点访问 IPv6 报 `outbound/openvpn-client[...]: missing IPv6 local address`，
  原因是 VPNGate OpenVPN 端点没有 IPv6 本地地址（服务端不提供 IPv6）；LAN 经 5330（main-out）可走 IPv6 出口（`api6.ipify.org` 返回代理 IPv6），
  经 homeip 节点（5339）不能。路由器直连 IPv6 可用（大陆 IPv6、ping 国外地址正常），但本机 DNS 对部分域名不返回 AAAA、部分海外 IPv6 TCP 超时，
  因此 `verify` 的 `ipv6_exit` 仍可能跳过。
- 路由器离线时无法拉 VPNGate 五源；可放一份 CSV 到 `/tmp` 后 `homeipd refresh -csv /tmp/vpngate.csv`。

## 与 feature/homeip-vpngate 的对比

`feature/homeip-vpngate` 的 `rt-ac42u-build/custom/homeip`（.36）是另一套独立实现：

- 它打包 `usque`、调用原生 `openvpn`，自建 TUN `hip0–hip2`、路由表/fwmark/优先级、独立 SOCKS5 端口（10888–10890），再把 SOCKS 节点注册进 HomeProxy；
- 自带 18089 HTTP API 和节点浏览/勾选/连接界面，init 用 START=99，持久化用 `/etc/homeip` 和 keep.d；
- 本次已把其 .35 的安全/可靠性优化合并到本项目：VPNGate 清单仅 HTTPS 并拒绝降级重定向、免费家宽强制 WARP 前置（无 WARP 不直连、缺失 detour 端点直接丢弃）、`.ovpn` 内联证书/私钥/端口/IP 校验、`data-ciphers` 去重、节点 IP 去重、缓存原子写入和回归单测。

本项目仍保持原架构：不打包额外二进制，直接用 hiddify-core 原生 `warp`/`openvpn-client` 端点；每个节点写入 HomeProxy UCI（`type=homeip`）；
校验用专用入站做真实节点端到端多协议校验；`install.sh`/`smoke.sh` 面向本包布局。两套实现互不兼容，不要同时安装。

## 许可证

GPL-3.0（与源项目一致）。HomeProxy、hiddify-core、VPNGate 数据各归其原许可证。
