> **候选版本 2026.12.17.16-rc3：** 本轮修复 Hiddify 6.1.0 的 Actions 版本检查；#66 已完成核心编译和固件打包，但验证阶段被旧版号检查误判失败。修复后仍需重新运行完整 Actions，不要视为已通过或可刷正式版。

# RT-AC42U 一体化固件：Kwrt 25.12 + XiaoHaiSly HomeProxy + Hiddify Core 6.1.0+lee补丁 + 中文 Dashboard

一次构建，一个固件，刷完即用。

| 项目 | 值 |
|---|---|
| 设备 | ASUS RT-AC42U / RT-ACRH17 / RT-AC2200（`asus_rt-ac42u`） |
| Target / 架构 | `ipq40xx/generic` / `arm_cortex-a7_neon-vfpv4`（GOARCH=arm GOARM=7） |
| 内核 | 6.12.121（Kwrt 官方 ImageBuilder 自带，构建时校验 kmod 版本） |
| 包格式 | opkg IPK |
| 软件包 | 你的**出厂软件包清单**（原样）+ uhttpd/luci-light + Vantage + coreutils-base64/timeout + ucode-mod-uci |
| HomeProxy | [XiaoHaiSly/luci-app-homeproxy](https://github.com/XiaoHaiSly/luci-app-homeproxy)，固定提交及补丁版本以 `build.sh` 为准；构建时集成界面层和 Dashboard 中文显示层 |
| Hiddify Core | v6.1.0+lee补丁；使用 XiaoHaiSly 仓库的 `hiddify-core/Makefile` 编译，输出 `_full` / `_slim` 两个 IPK；默认不内置，刷机后按需安装 |
| 自定义 | HomeProxy 界面重构 V7（CF 优选 IP v11.18.77 风格：大项小项全可拖自动接合、说明跟随对应项；Passwall 4 站手动点测，海外经当前出站真测每轮最多扣 3 次 10W）、IPv6 中继、无线、root 密码 root、永久在线 |
| CF 优选 IP | v11.18.77 插件（LuCI：服务 → CF 优选 IP）+ mcis 0.2.4-cfip5（ARMv7），开机即用 |

## 目录
```
rt-ac42u-build/
├── build.sh                         # 唯一的构建脚本（本地和 GitHub Actions 都用它）
├── rt-ac42u-kwrt-homeproxy.yml      # 放到 .github/workflows/
└── custom/                          # 我的自定义，改这里就行
    ├── homeproxy-ui-layer.sh        # HomeProxy LuCI 界面美化、性能与 RPC 修复
    ├── homeproxy-dashboard-zh.sh    # 内置 Dashboard 中文显示层（只改显示文本，不改代理 tag）
    ├── cfip-install-v11.18.77.sh    # CF 优选 IP v11.18.77 一键安装脚本（原样，构建时从里面取插件包）
    ├── mcis-armv7.gz                # mcis 0.2.4-cfip5 ARMv7 程序（原样，sha256 固定在 build.sh）
    └── router-defaults/
        ├── network                  # IPv6 中继（wan6 dhcpv6, reqprefix no, 固定 DUID）
        ├── dhcp                     # IPv6 relay（ra/dhcpv6/ndp relay），DNS 设置
        └── wireless                 # ASUS_10_5G / ASUS_10_2G，sae-mixed
```

## 当前构建验证状态（2026-12-17）

- Run #66 的 SDK / HomeProxy / Hiddify Core 6.1.0 编译和 ImageBuilder 固件生成已完成；失败发生在 QEMU 验证步骤的旧版本号检查（工作流仍要求 6.0.0），不是核心编译失败。
- 已修复：验证脚本从 `build.sh` 读取预期版本，并与核心实际输出比较；ARM smoke test 的成功提示也不再写死旧版本。
- 新的完整 Actions 运行尚未完成；在 QEMU smoke test、防火墙依赖检查和产物核验全部通过前，不得标记固件可刷。
- ImageBuilder 日志另有 `luci-i18n-base-zh-cn` 缺包警告。HomeProxy 的简体中文翻译包和 Dashboard `zh-Hans` 显示层已打包；全局 LuCI 基础页面的中文翻译尚未由本轮产物证明，需单独确认。

## 流程
```
阶段 1：OpenWrt 25.12.6 SDK
  XiaoHaiSly@00a6d960 ─┬─ hiddify-core/Makefile ── Go 1.27.4 ──▶ hiddify-core_6.1.0_arm_cortex-a7_neon-vfpv4_{full,slim}.ipk
                      └─ luci-app-homeproxy ──┐
  custom/homeproxy-ui-layer.sh install ───────┬──▶ HomeProxy LuCI 界面层
  custom/homeproxy-dashboard-zh.sh ────────────┴──▶ Dashboard 中文脚本 + START=99 开机服务
        （Dashboard 映射在路由器启动后读取 UCI app_rule 生成；不改内部 tag、API、节点或路由）

阶段 2：Kwrt ImageBuilder（6.12.121）
  出厂软件包 + HomeProxy（不含 hiddify-core）+ Vantage + custom/router-defaults + 永久在线
  + CF 优选 IP（从 cfip-install.sh 解出插件）+ /usr/bin/mcis
  + HomeProxy Dashboard 中文显示层（START=99，开机按实际 UCI 规则生成映射）
  make image PROFILE=asus_rt-ac42u

阶段 3：校验
  manifest 逐包核对 → 解开 squashfs 逐项检查 hiddify-core / 界面层 / 开机服务 / 配置文件 / 永久在线
  → out/firmware/kwrt-ipq40xx-generic-asus_rt-ac42u-squashfs-sysupgrade.bin
```

## 自定义是怎么进固件的
| 你的要求 | 固件里的实现 |
|---|---|
| HomeProxy LuCI 界面美化与修复 | 构建时运行 `homeproxy-ui-layer.sh install`，修改后的 LuCI 文件直接打进 `luci-app-homeproxy` IPK；原脚本及自检服务一并安装。 |
| 内置 Dashboard 中文显示 | `homeproxy-dashboard-zh.sh` 与 `dashboard-display-zh.js` 随 IPK 打包；`S99homeproxy-dashboard-zh` 在开机后将 Dashboard 自身的 `sing-box-dashboard.language` 持久化为 `zh-Hans`，再读取 UCI `homeproxy.app_rule` 生成动态代理组名称映射。这样 React 应用内部也使用上游简体中文词典。只改变显示，不修改代理 tag、API 请求、节点选择、路由或核心配置；脚本幂等，规则名称变化后下次开机自动刷新。 |
| Muse AI 独立出口 | 默认规则 `hp_muse`（`muse.ai`）排在通用 AI 之前；生成器在 `proxy_ipv4_domain_list` 之前插入 `muse-domains-route`，固定单节点或独立测速组都真正生效，且不改全局 IPv6；主节点为 URLTest 时，首次启动/重载自动复制一次节点池（`ensure-muse-pool`），用户自选的节点或测速池不会被覆盖。 |
| 国内双栈 CIDR | `homeproxy-cn-ip-update.sh 4/6` 每次都从 IPCIDR-CHINA + Sukka 新鲜源重建并去重/去包含（可选合并 `china_ip4_custom.txt` / `china_ip6_custom.txt`），首次替换前备份一次 `china_ipN.before-fresh-merge.bak`，成功后用单个 `nft -f` 事务原子刷新运行中的 `homeproxy_mainland_addr_v4/v6`（含 `china_ip_manual.txt`）；`S99homeproxy-cn-schedule` 保证每天 04:23 运行一次。`china_ip_manual.txt` 为用户手工维护文件（conffile，不被自动更新覆盖），防火墙每次渲染只读取一次，空行/注释/无效或过宽（IPv4 小于 /8、IPv6 小于 /16）的条目会被跳过。 |
| 应用分流 DNS 优先级 | 应用分流规则的域名 DNS 解析排在通用代理域名列表之前（`HP_APP_DNS_ORDER_V1`），保持 A/AAAA 双栈行为。 |
| IPv6 中继 | `custom/router-defaults/network`、`dhcp` 首次开机写入 `/etc/config/` |
| 内置无线 | `custom/router-defaults/wireless` 首次开机写入 |
| 默认密码 root | 首次开机 `passwd root`（Kwrt 自己的默认设置也是 root） |
| 永久在线 | `luci.sauth.sessiontime=2147483`（rpcd 计时器上限约 24.8 天，每次打开 LuCI 都会重新计时）；Kwrt 的 LuCI 本身就发持久 Cookie；`/etc/init.d/ac42u-rpcd-sessions` 让 rpcd 把会话存到闪存上的 `/etc/rpcd/sessions`。重启、rpcd 重载、保留配置升级之后都不用重新登录。不需要改 rpcd 源码。 |
| 默认主题 Vantage | 每次开机确认 `luci.main.mediaurlbase=/luci-static/vantage` |
| HomeProxy 界面按理想图例 | 内嵌主题 v25：冰川蓝 = 淡蓝磨砂卡片 + 深色字（默认），极光青 = 深祖母绿 + 青色光晕，页面右侧开关一键切换（浏览器记住选择）。状态胶囊只包住“HomeProxy (hiddify-core v6.1.0) 运行中”，当前节点在下一行；分区标签是分段胶囊组；订阅组卡片是厚玻璃块（选中发蓝光）；全部加入 = 青色、全部移除 = 玻璃、清空已选 = 鲑红。顺带修了版本号显示成 `vv6.1.0` 的问题（官方二进制自己带 v），描述翻成中文。 |
| CF 优选 IP 插件 | 构建时从 `custom/cfip-install-v11.18.77.sh` 解出内嵌的插件包放进固件（和在路由器上执行安装脚本得到的文件一样）；`/etc/config/cfip` 来自 `config.default`；`/usr/bin/mcis` 来自 `custom/mcis-armv7.gz`；服务开机自启（定时守护 + 20 秒后补 HomeProxy 放行规则，防火墙重载时 hotplug 自动补回）；首次开机脚本 `zzzz-cfip` 预填 6 个外部优选源（和安装脚本一样，只做一次）。依赖 ucode / ucode-mod-fs / curl / ca-bundle / coreutils-base64 都在固件里。 |

“首次开机”的意思：第一次刷这个固件时写入（标记 `system.@system[0].ac42u_custom=1`）。之后保留配置升级，**不会**再覆盖你在 LuCI 里改过的网络、无线和密码。
如果想重新套用 custom 里的配置：
```sh
uci delete system.@system[0].ac42u_custom; uci commit system
sh /rom/etc/uci-defaults/zzzz-ac42u-custom
reboot
```

## 构建
### GitHub Actions（推荐）
1. 把 `rt-ac42u-build/` 整个目录放到仓库根目录。
2. 把 `rt-ac42u-kwrt-homeproxy.yml` 放到 `.github/workflows/`。
3. 推送**不会**自动构建（已关闭 push 触发）；需要编译时手动：Actions → “RT-AC42U Kwrt + HomeProxy（Hiddify 6 核心独立安装）” → Run workflow（需要发布就勾选 `publish_release`；GitHub 规定手动按钮只有默认分支里也有这个 yml 时才会出现）。

当前工作流配置：`HIDDIFY_BUILDS=slim`、`HIDDIFY_EMBED=none`、`HP_DASHBOARD=full`，即编译 slim 版独立核心 IPK，固件不内置核心，Dashboard 使用原生简体中文词典和中文显示层。不要把该配置误读为 full 核心或原版英文 Dashboard。

### 本地
```bash
sudo apt-get install -y build-essential clang flex bison g++ gawk gettext git \
  libncurses-dev libssl-dev python3 python3-setuptools rsync swig unzip zlib1g-dev \
  file wget curl zstd xz-utils jq binutils perl busybox-static squashfs-tools qemu-user-static
./build.sh                # 全部阶段
STAGES=ib ./build.sh      # 只改了 custom/router-defaults 时，重新合成固件即可
```
改了 `custom/homeproxy-ui-layer.sh` 就要重跑 `sdk` 阶段（界面层是打进 IPK 的）；hiddify-core 已经编译过时会直接复用。
换新版 CF 优选 IP / mcis：替换 `custom/cfip-install-v11.18.77.sh` / `custom/mcis-armv7.gz`，同时改 `build.sh` 里的 `CFIP_INSTALLER_SHA256` / `MCIS_GZ_SHA256` / `MCIS_VERSION`，然后 `STAGES=ib` 即可。

## 刷机
**已经在跑 Kwrt / OpenWrt：** LuCI → 系统 → 备份/升级 → 上传 `*-squashfs-sysupgrade.bin`。
第一次刷这个固件建议**不保留配置**，这样 custom 里的网络、无线、密码会干净地写入。命令行也可以：`sysupgrade -n /tmp/kwrt-*.bin`。
刷完后：后台 `http://10.0.0.1`，用户 root，密码 root；Wi-Fi `ASUS_10_5G` / `ASUS_10_2G`。

刷之前请先看一下 `ubinfo -a`：不应该有原厂的 `jffs2` 卷，否则 overlay 空间会被它占掉。

**从华硕原厂固件刷入：** 先用救援模式（TFTP）刷 Kwrt 的 `kwrt-ipq40xx-generic-asus_rt-ac42u-initramfs-uImage.itb`（dl.openwrt.ai），删除原厂的 `jffs2` UBI 卷，再 sysupgrade。详见 OpenWrt `target/linux/ipq40xx/image/generic.mk` 中 `Device/asus_rt-ac42u` 上面的说明。

刷完后检查：
```sh
hiddify-core version
sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh status
uci get luci.sauth.sessiontime; ls -l /var/run/rpcd/sessions
df -h /overlay; free -m
```

## 空间
NAND 上的 `ubi` 分区有 124 MiB。sysupgrade 时 rootfs 卷按 squashfs 的实际大小建立，剩下的全部给 `rootfs_data`。`generic.mk` 里的 `IMAGE_SIZE`（19,960 KiB）不限制 NAND sysupgrade 镜像，脚本的上限是 `MAX_IMAGE_KIB=81920`。
### 为什么 hiddify-core 默认不内置
放在 squashfs（xz 压缩）里虽然只占一半闪存，但 xz 是大块压缩：读一页也要解压一整块，内存紧时读过的页被挤掉又要重新解压。
RT-AC42U 只有 234 MB 内存，核心 83 MB，实测（2026-12-02，同一个精简版程序）：

| 程序位置 | 冷启动 `hiddify-core version` | HomeProxy 核心初始化（全屋直连等待） |
|---|---|---|
| squashfs（固件只读区） | 47.7 秒（有核心在跑、内存紧时 4 分 21 秒） | 113–117 秒 |
| overlay（UBIFS，可写区） | **4.0 秒** | **6–7 秒** |

所以默认 `HIDDIFY_EMBED=none`：固件不带核心（小约 20 MB，可写区相应多约 20 MB），刷机后把 IPK 装进可写区。参考大小：

| hiddify-core | 原始大小 | squashfs | overlay (lzo) |
|---|---|---|---|
| full 标签（官方同配置） | 101.6 MB | 26.8 MiB | 53.8 MiB |
| slim | 83.0 MB | 20.3 MiB | 42.5 MiB |

full 标签 + 原版 Dashboard + CF 优选 IP 的固件大约 52 MB，overlay 估计剩约 60 MiB。

## 刷机后安装核心
产物 `ipk/` 里有两个核心：`hiddify-core_6.1.0-r2_arm_cortex-a7_neon-vfpv4_slim.ipk`（推荐，节点类型 vless / vmess / ss / anytls / MASQUE / WARP / WireGuard / Hysteria2 / TUIC / Reality 都支持）和 `_full.ipk`（全功能）。
```sh
# 传到 /tmp 后：
opkg install /tmp/hiddify-core_*_slim.ipk && rm /tmp/hiddify-core_*.ipk
/etc/init.d/homeproxy restart
# 换另一个版本（包名、版本号相同，要加 --force-reinstall）：
opkg install --force-reinstall /tmp/hiddify-core_*_full.ipk
```
没装核心时 HomeProxy 不会启动，日志写明怎么装；`sh /tmp/hp-check.sh` 也会提示。恢复出厂设置会清掉可写区，需要重新装一次。

## 可调参数（环境变量，一般不用动）
| 变量 | 默认 | 说明 |
|---|---|---|
| `HIDDIFY_BUILDS` | `full slim` | 编译哪几个核心 IPK：`full`=XiaoHaiSly Makefile 标签去掉 Naive/OpenVPN；`slim`=MASQUE/WARP/WireGuard/AWG/QUIC/uTLS/gRPC/Clash API（去掉 Tor/Tailscale/OpenConnect/sudoku/kcp/xdrive/acme 等）；`slim_tailscale`=slim+Tailscale |
| `HIDDIFY_EMBED` | `none` | 固件内置哪一个：`none`（刷机后装 IPK，启动快）/`full`/`slim`（内置，开机即用但启动要两分钟） |
| `HP_DASHBOARD` | `full` | `full`/`slim`（去掉 5.7 MB emoji 字体）/`none` |
| `HP_REF` / `PACKAGES_GOLANG_REF` | 固定提交 | 升级 HomeProxy / Go 时修改 |
| `EXPECTED_KERNEL` | `6.12.121` | Kwrt 升级内核后确认并修改 |
| `MAX_IMAGE_KIB` | `81920` | 镜像上限 |

## 已验证（2026-11-30，本沙箱）
- 你上传的脚本原本是 Windows 换行（CRLF），放进 `custom/` 时已转成 LF，内容没有改动。
- 你的 `homeproxy-ui-layer.sh`：在 XiaoHaiSly@bca5d944 上用 BusyBox ash 执行 `install`，所有锚点都匹配，状态检查全部正常；再执行一次不会产生任何改动（幂等）。
- 完整流程跑通：SDK 编译 → IPK → Kwrt IB → 解包检查（13 项全部 OK）。固件 43,980 KiB，overlay 估计剩约 70 MiB。
  - ImageBuilder 默认包里不在你出厂清单中的，只去掉了 `luci-app-upnp` 和 `luci-app-fan`。
  - manifest 里有 `hiddify-core 6.0.0-r1`、内核 `6.12.118~1-r1`、Vantage 1.2.2。
- 沙箱只有约 2 GB 内存，hiddify-core 只能用 slim 标签测试，所以 `out-sample/` 是 slim 版。full 标签在 GitHub Actions 上编译，固件预计约 50 MB。
- 第二轮（加入理想图例主题 + CF 优选 IP）：重新打包 luci-app-homeproxy（界面层 v25）→ `STAGES=ib`，解包检查 **17 项全部 OK**（新增 4 项 CF 优选 IP 检查）。沙箱测试固件 40,350 KiB（slim hiddify + slim Dashboard）。
- 界面在无头 Chromium 里用模拟的 HomeProxy 页面结构截图核对过两套配色（不是真机 LuCI）。
- **没有上机测试过**。

## 2026-12-01 修复（分支 ac42u-fix）
| 问题 | 原因 | 修复 |
|---|---|---|
| 节点页“正在载入视图…”卡死、浏览器提示页面无响应 | LuCI 表单联动检查每个选项都 querySelectorAll 整个页面，O(节点×选项×DOM)；原版 HomeProxy 就有（965 节点卡 118 秒） | `homeproxy-fastdeps.js`：检查期间建索引查表。实测 325 节点 9.5s→0.7s，965 节点 118s→1.4s，1925 节点 2.9s |
| 点击后弹回页头 | 保存/应用后表单整体重画、或整页刷新，页面高度归零 | 重画前锁高度、画完回到原位置；刷新前记位置、载入后恢复 |
| “更新 N 个订阅”一直转圈 / 只更新此订阅 0 个节点 | 请求被掐断时队列锁残留，Worker 永远等锁；Worker 被杀后状态永远是 running；连点重复入队 | 订阅队列 V3：残留锁 15 秒自动回收、Worker PID 校验、中断自动标记失败/自动重新拉起、防连点、单订阅 7 分钟/全部 30 分钟超时 |
| `/ubus/ ERR_INCOMPLETE_CHUNKED_ENCODING`、`XHR request aborted` | 开机服务每次重装并重启 rpcd；uhttpd 默认 3 并发、60 秒超时 | 开机已就绪即跳过；uhttpd 16 并发/300 秒，rpcd 120 秒 |
| MASQUE 订阅 `No valid node found (json, lines: 0)` | XiaoHaiSly HomeProxy 没有 MASQUE 节点类型，JSON 订阅只认数组/SIP008 | 新增 MASQUE 节点：识别 `masque://`、Xray JSON（`protocol: masque`）、Throne/sing-box JSON（`endpoints` 里 `type: masque`）；生成时 WARP 网段 → `warp` 端点（mode=masque），其他 → `masque` 出站 |
| 规则 4 | 之前 full 标签原样 | 去掉 `with_openvpn`（XiaoHaiSly 标签里本来没有 Naive），缺 `with_masque` 直接构建失败 |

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
| 只测启用的 3 个，跳过的从没测过；出口在中国的 WARP 也被选上 | 核心只能测配置里的节点 | `HP_TUN_SCAN`：每天 04:00（cron `#hp-tunscan`）`hp_tunnel_scan.sh` 不停 HomeProxy：把所有在用组里的隧道节点去重后每批 3 个起一个临时小核心（程序文件与运行中的核心共享内存，`GOMEMLIMIT=32MiB`；可用内存低于 `hp_tunnel_scan_minmem`（默认 40MB）就不测，测速中掉到 15MB 立刻杀掉测速核心），经各自本地端口请求 `https://1.1.1.1/cdn-cgi/trace`，记录延迟和出口国家（`loc=`）；出口 CN 的排除 7 天，测不通的不再占名额；按新记录重算每组该启用的 3 个，和正在用的组合不同才重启 HomeProxy，相同就不动。名字带 (CN)/[CN]/🇨🇳 的隧道节点一律排除。手动：`sh /etc/homeproxy/scripts/hp_tunnel_scan.sh now`；关闭：`hp_tunnel_scan=0` |
| 重启一次要好几分钟；装热修复要跑两次 fix | ① 启动脚本 `config_load` 把 600 多个节点整份读进 shell，一次重启读 3 遍；② 每次启动都跑节点清理和 `hiddify-core parse`（多加载一次 80MB 核心）；③ 停止 / 启动 / 直连保护切换 / 切回各重载一次防火墙和 dnsmasq（共 4 次）；④ 任何保存并应用、WAN 重连都完整重启；⑤ 安装脚本 `set -u` 下用了未定义的 `HPL_ROOT` | `HP_FAST_START`：`config_get` 改成 `uci get`；节点清理只在配置改过后跑，parse 不在启动时跑（`hp_check_config=1` 恢复），核心起不来时直连保护把核心报错写进日志；有直连保护时防火墙接管和 DNS 转发等核心 DNS 就绪后一次性生效（核心初始化期间全屋直连，重载只 2 次）；reload 先生成新配置算运行签名，没变不重启；核心软内存上限 `GOMEMLIMIT`（默认物理内存 45%，`hp_core_memlimit=0` 关）；隧道测速记录改为 5 分钟一次；`${HPL_ROOT:-}`；hp-check 不再写死 sha256、fix 后台 reload |
| 状态栏「当前节点」常显示「测速未通过」，延迟不醒目 | 当前节点的延迟只读核心的测速记录：单节点模式核心从不测，分组刚启动 / 刚切换时记录也是空的；而且没测到的结果也缓存 4 秒 | `HP_DELAY_PROBE`：记录为空时 RPC 立刻通过 Clash API 对当前节点测一次（`cp.cloudflare.com/generate_204`，2.5 秒超时，wget 只试 1 次），单节点 / 自动测速 / 故障转移 / 负载均衡都覆盖；没测到延迟不缓存，下次 5 秒轮询马上重试。`HP_NODE_PILL`：当前节点、延迟都是空心渐变描边胶囊（`#be93c5→#7bc6cc`，遮罩挖空的伪元素描边）；节点字色跟延迟（`:has()`，<800ms 绿、<1500ms 黄、其余和测速未通过红）；延迟数字渐变色加粗 + 渐变发光描边（两种主题分别调色） |
| 一次重启要好几分钟 | 原版每次启动加载 3 次核心（parse 检查、运行、查版本），低内存机器上很慢 | `HP_START_TIME`：配置和核心没变时跳过 parse、版本号缓存；日志记录「启动耗时 N 秒：生成配置 / 配置检查 / DNS·路由·进程 / 防火墙」 |
| 改了节点 / 订阅也要等核心重新初始化两分多钟；核心日志是 UTC 时间 | 每次重新应用都停掉核心、重新从闪存加载 80MB 程序；固件没装时区数据库，Go 程序不认 `/etc/TZ` 的 `CST-8` | `HP_HOT_RELOAD`：运行签名里只有核心配置变了时（节点、订阅、隧道组合）发 SIGHUP 让核心原地检查并换上新配置（沙箱里挂载的是文件本身，新内容写回原 inode）；核心拒绝新配置自动改完整重启；订阅统一应用、隧道换组、凌晨测速都走 reload；启动时后台预读核心程序；直连保护启动阶段 2 秒一测并记录耗时分解。`HP_LOCALTIME`：按 `/etc/TZ` 生成最小 TZif 时区文件，以 `TZ=/var/run/homeproxy/localtime` 交给核心（沙箱里一并挂载） |
| 核心启动慢到两分钟、热重载后核心被挤掉；延迟数字颜色看不出好坏 | 隧道测速脚本被意外杀掉时临时核心留成孤儿一直占内存；热重载期间新旧两份配置同时在内存里；延迟数字是固定渐变色 | `HP_HOT_MEM`：可用内存不够（默认核心匿名内存一半 + 40MB，`hp_hot_reload_minmem` 可调）不热重载、改完整重启。测速脚本记录 PID，残留锁 / 孤儿临时核心由下次测速、直连保护（约 30 秒一查）、`hp-check fix` 清理。延迟数字字色跟随延迟状态（绿 / 黄 / 红）。restart 时 cron 与 chown 的无关报错静音 |
| 每次启动、改节点都要等两分钟 | hiddify-core 放在固件只读区（squashfs xz），83 MB 程序在 234 MB 内存上反复解压读取，冷启动 `version` 就要 48 秒～4 分钟 | 固件默认不内置核心（`HIDDIFY_EMBED=none`），编译 `_full` / `_slim` 两个 IPK，刷机后装进可写区（UBIFS）：核心初始化 117 秒 → 6 秒。`HP_NO_CORE`：没装核心时 HomeProxy 不启动、日志写明安装命令；隧道测速也跳过；hp-check 提示核心位置和版本 |

无头 Chromium 实测 2067 个节点（模拟器里的 rpcd）：节点页主线程总阻塞 4.6s→2.3s，最长单次 2.8s→1.8s；加订阅地址 1.35s→0.38s；打字无卡顿。

热修复（不用重刷）：
- `homeproxy-ui-layer.sh` sha256 `9df507faad748162b0ae6275d4f0110fae9da0dc78dec3d34e477b92b6974999`
- `cfip-install.sh` (v11.18.35) sha256 `c4f91f5546e13103f7a42acda3f775aa20d91817226b5689bdad906aaa6fc6a1`

## 2026-12-05 合并与增强（ac42u-build + ac42u-fix + arena 全量合并）
- **hiddify-core 双核心启用 `with_openvpn` + `with_masque`**：`_slim.ipk` 与 `_full.ipk` 均编译原生 `openvpn-client` 端点与 `MASQUE/WARP` 支持，配合 `fusion-sub-worker` 的 `/singbox` 订阅即可一键导入 `CFPilot (VLESS+WS+ECH) → VPNGate (OpenVPN 住宅落地)` 链式叠加协议，生成器自动装配前置 `hp-front-*` 测速组并规避 `detour` 与 `routing_mark` 冲突，同时纳入 256MB 内存每组最多 3 条隧道保护。
- **HomeProxy 实时网络质量检测重构（`hp-netq`）**：
  - 国内 4 站（百度 / 腾讯 QQ / 淘宝 / 京东）及国内直连出口强制走 `china-dns` / 大陆 DNS + WAN 直连，修复代理解析污染、QQ `HTTP 501` 与直连出口误显示 `LAX` 的问题。
  - 海外 6 站（Google / YouTube / GitHub / ChatGPT / Claude / Cloudflare）改为与内置 sing-box 面板（`:9096/dashboard/#/groups`）一致的核心 Clash API `/proxies/<专用组>/delay` 并发实时真连接测速，自动对应各自专用分流组（如 `油管视频`、`代码托管`、`AI 服务 (非大陆)`、`奈飞与CF网络` 的独立负载均衡组、独立测速组、链式隧道或主节点），去除 180 秒锁定与 3 站轮转。
- **CF 优选 IP 升级至 v11.18.6（`sni-trace-v2`）**：修复安装脚本 heredoc 截断问题；新增对全部优选域名「已写入 DNS 的在用 IP + 实时解析 IP」配对 HomeProxy 对应节点真实 TLS SNI 的全量并发真连接实测（TCP + TLS + `/cdn-cgi/trace`）。

## 注意
- **内存是瓶颈**：只有 256 MB。规则集多、连接多时注意 `free -m`，zram-swap 已包含在出厂包里。
- 仓库如果是公开的，`custom/router-defaults/wireless` 里的 Wi-Fi 密码和 `network` 里的 DUID 别人也能看到。这是你要求内置的，这里只是提醒一下。
- 界面层开机自检服务：界面层、加速模块、订阅队列 V3、MASQUE 都已就绪时直接跳过，**不再每次开机重装、重启 rpcd**；只有 HomeProxy 被升级覆盖时才自动补装。
- Kwrt 源里也有一个 `luci-app-homeproxy`（sing-box 版，版本号 `27.x`）。opkg 认为 XiaoHaiSly 版的 `20261123` 更高，`opkg upgrade` 不会把它替换掉。


## 2026-12-17：Dashboard 中文显示整合

- 新增 `custom/homeproxy-dashboard-zh.sh`，随 `luci-app-homeproxy` IPK 一起打包，不再要求刷机后手工复制脚本。
- 新增 `ucode-mod-uci` 运行依赖；设备启动时由 `/etc/init.d/homeproxy-dashboard-zh`（START=99）读取实际的 `homeproxy.app_rule`，生成 `dashboard-display-zh-names.json`。
- 注入的前端脚本只处理 Dashboard 根节点内的可见文本节点；MutationObserver 只扫描新增或变更的节点，避免每次页面更新都全量遍历。
- 覆盖常见代理组、协议/状态/操作文案，以及 YouTube、AI、GitHub、Google 等应用规则名称。自定义服务名优先使用 UCI 中配置的显示名。
- **显示层与内部标识分离**：不改配置 section、出站 tag、API URL、节点名称原始值、选择状态、分流规则或路由。`HP_DASHBOARD=none` 时明确跳过该功能。
- 启动脚本具备重复执行检查；只有面板入口或映射内容发生变化时才备份并写入，避免每次开机重复产生备份。
- 本轮提交完成后仍需以 GitHub Actions 的完整 SDK + ImageBuilder 工作流结果为最终编译验证；Actions 未成功前保持候选状态。