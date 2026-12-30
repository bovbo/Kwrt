# HomeIP Router：VPNGate 免费家宽出口

本组件将 Windows 版云上老兵的免费 VPNGate 出口流程移植到 Kwrt + XiaoHaiSly HomeProxy。

## 保留与移植的功能
- VPNGate 五个 HTTPS 来源并发获取（拒绝 HTTP 明文和 HTTPS 降级重定向）、CSV 解析、节点列表缓存、端口优先级和 /24 分散。
- WARP 前置：使用固定版本 usque，以 HTTP/2 MASQUE 建立 WARP SOCKS；节点清单 HTTPS 请求和所有 OpenVPN 候选连接都必须经 WARP，WARP 不可用或候选全部失败即停止，不允许直连回退。
- OpenVPN：使用路由器原生 openvpn-openssl 建立独立 TUN，不接管系统默认路由。
- 自动换台：按节点状态逐台尝试，AUTH_FAILED 按连接阶段加入 30 分钟黑名单。
- 真实出口验活：只有 OpenVPN 完成握手且经 HomeIP SOCKS 实测出口 IPv4 后才报告连接成功。
- 多节点并发：最多同时启动 3 台候选，每台独立 OpenVPN 进程、TUN（hip0–hip2）、策略路由表（4242–4244）、fwmark（4242–4244）、规则优先级（1060–1062）和 SOCKS5 端口（10888–10890）；WARP usque 前置只运行一份并由各连接共享。
- HomeProxy：每台成功的 VPNGate 隧道会建立独立 UCI SOCKS5 节点，按候选 IP 稳定命名。自定义路由模式创建「HomeIP · VPNGate 自动测速」Routing Node URLTest 组；普通模式把 HomeIP 节点加入主 URLTest 成员列表，不覆盖其他成员。需在 HomeProxy 保存并应用后生效。
- LuCI：在 HomeProxy 子页面显示节点、连接状态、实际出口与日志。

## 明确排除
- VPS 配对、面板 Token、服务器端出口切换 API。
- Windows 托盘、Windows 注册表系统代理、Wintun 和 Mihomo。
- Windows 内嵌 seed.csv（约 1.3 MiB）；路由器只保存最后一次成功获取的节点 CSV 和 WARP 配置。

## 多节点拓扑与资源上限
```text
VPNGate A -> WARP -> OpenVPN/TUN hip0 -> SOCKS 10888 -> HomeProxy node A --┐
VPNGate B -> WARP -> OpenVPN/TUN hip1 -> SOCKS 10889 -> HomeProxy node B --+-> URLTest
VPNGate C -> WARP -> OpenVPN/TUN hip2 -> SOCKS 10890 -> HomeProxy node C --┘
```
同一时刻最多三条隧道；每条拥有独立路由规则及端口。节点意外退出时会关闭该节点的 SOCKS/转发连接、移除该节点路由并从 HomeProxy 组中删除，不影响其他节点。该上限是针对 RT-AC42U 256 MiB RAM 的保护值，仍需真机观察内存与 CPU 峰值。

## OpenVPN 配置安全
VPNGate 提供的 OpenVPN 配置视为不可信输入。仅保留单个合法 CA PEM 证书块，以及经过校验的 `cipher`、`data-ciphers`、`auth`、`tls-version-min` 指令；`plugin`、`config`、脚本钩子、路由和代理指令等一律不透传。断线时关闭 SOCKS 监听器及所有已接受连接，并等待 TCP/UDP 转发处理退出，再删除 HomeIP 策略路由。

## 网络隔离
每台 HomeIP 隧道建立自己的 TUN、路由表和 fwmark。只有对应 HomeIP SOCKS 的出站连接被对应标记并送入该隧道；不添加系统默认路由，不修改 LAN/WAN 默认路由，不添加 IPv6 默认路由，不关闭 IPv6。HomeProxy 原有中国 IPv4/IPv6 直连规则保持不变。

## 构建与持久化
build-homeip.sh 使用 Go 1.27.5 交叉编译 homeipd 和固定版本 usque，输出 ARMv7 homeip IPK。持久化数据位于 /etc/homeip，已加入 /lib/upgrade/keep.d/homeip，sysupgrade 时保留。
