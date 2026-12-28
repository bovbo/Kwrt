# RT-AC42U 一体化固件：Kwrt 25.12 + XiaoHaiSly HomeProxy + Hiddify Core 6.1.0 + 中文 Dashboard

一次构建，一个固件，刷完即用。修改记录见 [CHANGELOG.md](CHANGELOG.md)。

| 项目 | 值 |
|---|---|
| 设备 | ASUS RT-AC42U / RT-ACRH17 / RT-AC2200（`asus_rt-ac42u`） |
| Target / 架构 | `ipq40xx/generic` / `arm_cortex-a7_neon-vfpv4`（GOARCH=arm GOARM=7） |
| 内核 | 6.12.122（Kwrt 官方 ImageBuilder 自带，构建时校验 kmod 版本） |
| 包格式 | opkg IPK（OpenWrt 25.12.6 SDK 编译，手工打包） |
| 软件包 | 你的**出厂软件包清单**（原样）+ uhttpd/luci-light + Vantage + coreutils-base64/timeout + ucode-mod-uci |
| HomeProxy | [XiaoHaiSly/luci-app-homeproxy](https://github.com/XiaoHaiSly/luci-app-homeproxy) 固定提交 `a1705ddf`（`build.sh` 的 `HP_REF`），构建时集成界面层 `lee-20261218.23` 和 Dashboard 中文显示层 1.0.4 |
| Hiddify Core | v6.1.0 + `custom/hiddify-patches`；用 XiaoHaiSly 仓库的 `hiddify-core/Makefile` 和 Go 1.27.4 编译，输出 `_full` / `_slim` 两个 IPK；默认不内置，刷机后按需安装 |
| HomeIP 家宽出口 | 新增独立 HomeIP ARMv7 IPK：VPNGate + WARP/usque 5.0.0 + OpenVPN；嵌入 HomeProxy 子页面；SOCKS5 127.0.0.1:10888；不含 VPS 配对，不带第二套代理核心 |
| CF 优选 IP | v11.18.78 插件（LuCI：服务 → CF 优选 IP）+ mcis 0.2.4-cfip5（ARMv7），开机即用 |
| 其他自定义 | IPv6 中继、无线、root 密码 root、永久在线 |

## 目录
```
rt-ac42u-build/
├── build.sh                         # 唯一的构建脚本（本地和 GitHub Actions 都用它）
├── CHANGELOG.md                     # 修改记录
├── custom/                          # 我的自定义，改这里就行
│   ├── homeproxy-ui-layer.sh        # HomeProxy 界面层（界面、生成器、订阅、RPC 等全部修改）
│   ├── homeproxy-dashboard-zh.sh    # 内置 Dashboard 中文显示层（只改显示文本，不改代理 tag）
│   ├── homeproxy-cn-ip-update.sh    # 国内 IPv4/IPv6 CIDR 双源更新器（+ homeproxy-cn-ip-merge.awk 合并器）
│   ├── homeproxy-cn-schedule.sh     # 每天 04:23 更新国内 CIDR
│   ├── homeproxy-default-app-rules  # 全新安装导入的 16 条分流规则（不含节点 ID）
│   ├── homeproxy-default-lists/     # 五个规则列表 + 手工国内 CIDR（conffiles）
│   ├── hiddify-patches/             # hiddify-core 源码补丁（只适配 6.1.0）
│   ├── homeip/                       # VPNGate/WARP/OpenVPN 路由端服务、LuCI 子页、ARMv7 IPK 构建和测试
│   ├── cfip-install-v11.18.78.sh    # CF 优选 IP 一键安装脚本（内嵌插件包已加网络档案预设，构建时从里面取插件包）
│   ├── cfip-user-config             # CF 优选 IP 预置参数（API Token 留空）
│   ├── cfip-seed-pool.json          # CF 优选 IP 预置优选池
│   ├── mcis-armv7.gz                # mcis 0.2.4-cfip5 ARMv7 程序（sha256 固定在 build.sh）
│   └── router-defaults/             # network（IPv6 中继）/ dhcp / wireless / firewall（软件流量卸载等）/ sysctl.conf（内核参数优化）
├── docs/本地双跳订阅-使用说明.md
├── tests/                           # 构建预检与回归测试（见 tests/README.md）
└── tools/
    ├── hp-layer-pack.py             # 重新生成界面层的内嵌文件和补丁
    ├── hp-net.sh                    # 路由器上的断网诊断
    └── hp-core-try.sh               # 临时试用另一个 hiddify-core（重启还原）
```
GitHub Actions 工作流在仓库的 `.github/workflows/rt-ac42u-kwrt-homeproxy.yml`（默认分支 `25.12` 上运行，检出本分支构建）。

## 流程
```
阶段 1：OpenWrt 25.12.6 SDK
  XiaoHaiSly@a1705ddf ─┬─ hiddify-core/Makefile ── Go 1.27.4 ──▶ hiddify-core_6.1.0_arm_cortex-a7_neon-vfpv4_{full,slim}.ipk
                      └─ luci-app-homeproxy ──┐
  custom/homeip/ ───────┴─ Go 1.27.5 + usque v5.0.0 ──▶ homeip_0.1.0-r1_arm_cortex-a7_neon-vfpv4.ipk
  custom/homeproxy-ui-layer.sh install ───────┬──▶ HomeProxy 界面层（sha256 校验后打进 IPK）
  custom/homeproxy-dashboard-zh.sh ────────────┴──▶ Dashboard 中文脚本 + START=99 开机服务

阶段 2：Kwrt ImageBuilder（6.12.122）
  出厂软件包 + HomeProxy（不含 hiddify-core）+ Vantage + custom/router-defaults + 永久在线
  + CF 优选 IP（从 cfip-install.sh 解出插件）+ /usr/bin/mcis
  make image PROFILE=asus_rt-ac42u

阶段 3：校验
  manifest 逐包核对 → 解开 squashfs 逐项检查（含界面层文件 sha256）
  → out/firmware/kwrt-ipq40xx-generic-asus_rt-ac42u-squashfs-sysupgrade.bin
```

## 自定义是怎么进固件的
| 你的要求 | 固件里的实现 |
|---|---|
| HomeProxy LuCI 界面美化与修复 | 构建时以 `HPL_ROOT=<暂存目录>` 运行 `homeproxy-ui-layer.sh install`，结果直接打进 `luci-app-homeproxy` IPK；脚本本身和开机自检服务一并安装（见下文「界面层」）。 |
| 内置 Dashboard 中文显示 | `homeproxy-dashboard-zh.sh` 与 `dashboard-display-zh.js` 随 IPK 打包；`S99homeproxy-dashboard-zh` 在开机后将 Dashboard 自身的 `sing-box-dashboard.language` 持久化为 `zh-Hans`，再读取 UCI `homeproxy.app_rule` 生成动态代理组名称映射。这样 React 应用内部也使用上游简体中文词典。只改变显示，不修改代理 tag、API 请求、节点选择、路由或核心配置；脚本幂等，规则名称变化后下次开机自动刷新。 |
| Muse AI 独立出口 | 默认规则 `hp_muse`（`muse.ai`）排在通用 AI 之前；生成器在 `proxy_ipv4_domain_list` 之前插入 `muse-domains-route`，固定单节点或独立测速组都真正生效，且不改全局 IPv6；主节点为 URLTest 时，首次启动/重载自动复制一次节点池（`ensure-muse-pool`），用户自选的节点或测速池不会被覆盖。 |
| 国内双栈 CIDR | `homeproxy-cn-ip-update.sh 4/6` 每次都从 IPCIDR-CHINA + Sukka 新鲜源重建并去重/去包含（可选合并 `china_ip4_custom.txt` / `china_ip6_custom.txt`），首次替换前备份一次 `china_ipN.before-fresh-merge.bak`，成功后用单个 `nft -f` 事务原子刷新运行中的 `homeproxy_mainland_addr_v4/v6`（含 `china_ip_manual.txt`）；`S99homeproxy-cn-schedule` 保证每天 04:23 运行一次。`china_ip_manual.txt` 为用户手工维护文件（conffile，不被自动更新覆盖），防火墙每次渲染只读取一次，空行/注释/无效或过宽（IPv4 小于 /8、IPv6 小于 /16）的条目会被跳过。 |
| 应用分流 DNS 优先级 | 应用分流规则的域名 DNS 解析排在通用代理域名列表之前（`HP_APP_DNS_ORDER_V1`），保持 A/AAAA 双栈行为。 |
| IPv6 中继 | `custom/router-defaults/network`、`dhcp` 首次开机写入 `/etc/config/` |
| 内置无线 | `custom/router-defaults/wireless` 首次开机写入 |
| 转发与内核优化 | `custom/router-defaults/firewall`（软件流量卸载、FullCone、BBR）首次开机写入；`custom/router-defaults/sysctl.conf` 作为镜像的 `/etc/sysctl.conf`（8MB 收发缓冲、TCP 优化），旧路由器升级时首次开机脚本自动补上（标记 `ac42u_optv=1`，只做一次） |
| 默认密码 root | 首次开机 `passwd root`（Kwrt 自己的默认设置也是 root） |
| 永久在线 | `luci.sauth.sessiontime=2147483`（rpcd 计时器上限约 24.8 天，每次打开 LuCI 都会重新计时）；Kwrt 的 LuCI 本身就发持久 Cookie；`/etc/init.d/ac42u-rpcd-sessions` 让 rpcd 把会话存到闪存上的 `/etc/rpcd/sessions`。重启、rpcd 重载、保留配置升级之后都不用重新登录。不需要改 rpcd 源码。 |
| 默认主题 Vantage | 每次开机确认 `luci.main.mediaurlbase=/luci-static/vantage` |
| HomeProxy 界面按理想图例 | 内嵌主题 v25：冰川蓝 = 淡蓝磨砂卡片 + 深色字（默认），极光青 = 深祖母绿 + 青色光晕，页面右侧开关一键切换（浏览器记住选择）。状态胶囊只包住“HomeProxy (hiddify-core v6.1.0) 运行中”，当前节点在下一行；分区标签是分段胶囊组；订阅组卡片是厚玻璃块（选中发蓝光）；全部加入 = 青色、全部移除 = 玻璃、清空已选 = 鲑红。版本号按核心自带的 `v` 前缀显示，描述为中文。 |
| CF 优选 IP 插件 | 构建时从 `custom/cfip-install-v11.18.78.sh` 解出内嵌的插件包放进固件（和在路由器上执行安装脚本得到的文件一样）；`/etc/config/cfip` 来自 `custom/cfip-user-config`（全部参数，API Token 留空），`/etc/cfip/pool.json` 来自 `custom/cfip-seed-pool.json`（合并旧备份优选池，共 65 个 IP）；网络档案（运营商/地区/接入方式）为下拉选项，默认中国电信 / 广西 / 固定宽带，下拉列表配色跟随页面主题（`HP_CFIP_COMBO_V1`）；扫描时间为 `4,16,20`（路由器本地时间 20:17 在 19–23 点晚高峰内）；`/usr/bin/mcis` 来自 `custom/mcis-armv7.gz`；服务开机自启（定时守护 + 20 秒后补 HomeProxy 放行规则，防火墙重载时 hotplug 自动补回）；首次开机脚本 `zzzz-cfip` 预填 6 个外部优选源（和安装脚本一样，只做一次）。依赖 ucode / ucode-mod-fs / curl / ca-bundle / coreutils-base64 都在固件里。 |

“首次开机”的意思：第一次刷这个固件时写入（标记 `system.@system[0].ac42u_custom=1`）。之后保留配置升级，**不会**再覆盖你在 LuCI 里改过的网络、无线和密码。
如果想重新套用 custom 里的配置：
```sh
uci delete system.@system[0].ac42u_custom; uci commit system
sh /rom/etc/uci-defaults/zzzz-ac42u-custom
reboot
```

## HomeIP · VPNGate 免费家宽出口

HomeIP 以独立路由端守护进程接入 HomeProxy，不移植 Windows 托盘、注册表、Wintun 或 Mihomo。路由器端只保留以下功能：

- VPNGate 免费节点清单：六个来源并行拉取，解析 TCP/OpenVPN 节点；直连没有新鲜清单时，改经已验活的 WARP SOCKS 再拉一次；缓存写入 /etc/homeip/nodes.csv，重启后可继续使用。
- WARP 前置：首次连接时用 usque 注册设备并保存 /etc/homeip/warp.json；使用 MASQUE-H2 SOCKS 前置，通过 Cloudflare trace 确认 warp=on/plus 后才开始优先尝试 WARP 通道。
- OpenVPN 自动连接：WARP 通道优先，失败后回退直连；优先选择上次成功节点，443 端口节点优先并按 /24 分散；每台必须完成握手和真实出口 IPv4 验活，不把进程启动误报为连接成功。
- 连接成功后，HomeProxy UCI 自动注册 HomeIP · VPNGate 家宽 SOCKS5 节点（127.0.0.1:10888）。在本页连接成功后，到 HomeProxy → 节点设置 / 客户端设置将该节点选为主节点，或加入 URLTest / 故障转移组，再保存并应用。
- 管理 API 只监听 127.0.0.1:18089；状态、节点、连接/断开和最近日志通过 HomeProxy 子页面展示。

**路由隔离：** HomeIP 的 SOCKS 出站套接字使用专属 SO_MARK=4242，只通过独立策略路由表 4242 指向 hip0。不会替换路由器主默认路由，也不接管 HomeProxy 的 100/101/102 路由标记。HomeIP 的 VPNGate/OpenVPN 数据通道是 IPv4；IPv6 目标不会被偷偷送进家宽隧道，路由器现有 IPv6 中继及 HomeProxy 国内 IPv4/IPv6 直连保护不改动。

**明确不移植：** VPS 配对、面板 API、VPS 切换出口、Windows 系统代理、Wintun、Mihomo，以及重复实现的通用机场订阅导入。订阅仍由 HomeProxy 原生管理。为节省 NAND / overlay，不把 Windows 版约 1.3 MB 的 seed.csv 快照塞进固件；第一次使用优先在线拉取，成功后缓存到 /etc/homeip。

**CI：** .github/workflows/homeip-armv7-validation.yml 单独验证 Go 单元测试、go vet、HomeProxy/LuCI 文件、ARMv7 ELF32 交叉编译和 QEMU Cortex-A7 冒烟，并上传 HomeIP IPK。它不改变原有主固件工作流的手动触发方式。

## 界面层（`custom/homeproxy-ui-layer.sh`）

一个 BusyBox ash 脚本，包含对 HomeProxy 的全部修改：
- 新增文件逐字节内嵌（`hp_payloads`）。
- 对上游文件的修改是 `-U0` diff（`hp_patches`）。
- `hp_manifest` 记录每个文件的权限、上游原版 sha256 和目标 sha256。

安装规则：
- 只对 sha256 匹配的上游原版打补丁；全部结果在临时目录生成并校验通过后才写入，否则不改动任何文件。
- 上游原版备份在 `/etc/homeproxy/custom-layer/feature-original/`。
- 规则列表等用户文件只在缺失时创建。

适用场景：编译时打进 IPK、在已装界面层的路由器上重复运行、在纯上游 `luci-app-homeproxy` 上一键安装。

```sh
sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh status    # 文件校验 + 计划任务 + Clash API
sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh install   # 安装 / 修复（默认命令，可重复运行）
sh /usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh off       # 还原上游原版文件
```

开机时 `/etc/init.d/homeproxy-ui-layer` 运行 `boot`：
- 文件全部一致时只检查 Muse AI 规则、补齐计划任务（`#hp-tunscan` 每日隧道测速、`#hp-score` 共用测速组探测）、补会话权限。
- 有文件不一致时（例如 HomeProxy 被升级覆盖）自动重装。

### 修改界面层
生成区不要手工编辑。用 `tools/hp-layer-pack.py`（需要 busybox 和 diff）：
```sh
P=work/sdk/build_dir/target-*/luci-app-homeproxy/.pkgdir/luci-app-homeproxy   # SDK 编出的上游原版文件树
python3 tools/hp-layer-pack.py unpack --pristine $P --out /tmp/hp-target   # 得到安装结果
#   …在 /tmp/hp-target 里修改文件…
python3 tools/hp-layer-pack.py pack --pristine $P --target /tmp/hp-target  # 写回 custom/homeproxy-ui-layer.sh
python3 tests/test-ui-layer.py
```
脚本头部、文件引擎和路由器运行时函数（Muse 规则、默认规则导入、会话权限、status/off）在生成区之外，可以直接修改。
升级 `HP_REF` 后，如果上游文件变了，构建会在「界面层应用失败」处停止。此时把旧的目标文件树按新的上游原版调整后重新 `pack`。
改完后更新 `HP_LAYER_VERSION`，并在 CHANGELOG.md 记一笔。

## 构建
### GitHub Actions（推荐）
推送**不会**自动构建；需要编译时手动：Actions → “RT-AC42U Kwrt + HomeProxy（Hiddify 6 核心独立安装）” → Run workflow（需要发布就勾选 `publish_release`）。

当前工作流配置：`HIDDIFY_BUILDS=slim`、`HIDDIFY_EMBED=none`、`HP_DASHBOARD=full`，即：
- 只编译 slim 版独立核心 IPK。
- 固件不内置核心。
- Dashboard 使用原生简体中文词典和中文显示层。

### 本地
```bash
sudo apt-get install -y build-essential clang flex bison g++ gawk gettext git \
  libncurses-dev libssl-dev python3 python3-setuptools rsync swig unzip zlib1g-dev \
  file wget curl zstd xz-utils jq binutils perl busybox-static squashfs-tools qemu-user-static
./build.sh                # 全部阶段
STAGES=ib ./build.sh      # 只改了 custom/router-defaults 时，重新合成固件即可
```
- 改了 `custom/homeproxy-ui-layer.sh` 就要重跑 `sdk` 阶段（界面层是打进 IPK 的）；hiddify-core 已经编译过时会直接复用。
- 换新版 CF 优选 IP / mcis：替换 `custom/cfip-install-v11.18.78.sh` / `custom/mcis-armv7.gz`，同时改 `build.sh` 里的 `CFIP_INSTALLER_SHA256` / `MCIS_GZ_SHA256` / `MCIS_VERSION`，然后 `STAGES=ib` 即可。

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
RT-AC42U 只有 234 MB 内存，核心 83 MB，同一个精简版程序的实测：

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
没装核心时 HomeProxy 不会启动，日志写明怎么装。恢复出厂设置会清掉可写区，需要重新装一次。

## 可调参数（环境变量，一般不用动）
| 变量 | 默认 | 说明 |
|---|---|---|
| `HIDDIFY_BUILDS` | `full slim` | 编译哪几个核心 IPK：`full`=XiaoHaiSly Makefile 标签（保留 OpenVPN + MASQUE，只去掉 Naive）；`slim`=MASQUE/WARP/WireGuard/AWG/QUIC/uTLS/gRPC/Clash API（去掉 Tor/Tailscale/OpenConnect/sudoku/kcp/xdrive/acme 等）；`slim_tailscale`=slim+Tailscale |
| `HIDDIFY_EMBED` | `none` | 固件内置哪一个：`none`（刷机后装 IPK，启动快）/`full`/`slim`（内置，开机即用但启动要两分钟） |
| `HP_DASHBOARD` | `full` | `full`/`slim`（去掉 5.7 MB emoji 字体）/`none` |
| `HP_REF` / `PACKAGES_GOLANG_REF` | 固定提交 | 升级 HomeProxy / Go 时修改 |
| `EXPECTED_KERNEL` | `6.12.122` | Kwrt 升级内核后确认并修改 |
| `MAX_IMAGE_KIB` | `81920` | 镜像上限 |

## 注意
- **内存是瓶颈**：只有 256 MB。规则集多、连接多时注意 `free -m`，zram-swap 已包含在出厂包里。
- 仓库如果是公开的，`custom/router-defaults/wireless` 里的 Wi-Fi 密码和 `network` 里的 DUID 别人也能看到；CF 优选 IP 预置的域名和 Zone ID 也一样（API Token 未内置）。
- Kwrt 源里也有一个 `luci-app-homeproxy`（sing-box 版，版本号 `27.x`）。opkg 认为 XiaoHaiSly 版的 `20261123` 更高，`opkg upgrade` 不会把它替换掉。
