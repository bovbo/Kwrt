# HomeIP Router：VPNGate 免费家宽出口

本组件将 Windows 版云上老兵的免费 VPNGate 出口流程移植到 Kwrt + XiaoHaiSly HomeProxy。

## 保留与移植的功能
- VPNGate 六来源并发获取、CSV 解析、节点列表缓存、端口优先级和 /24 分散。
- WARP 前置：使用固定版本 usque，以 HTTP/2 MASQUE 建立 WARP SOCKS；WARP 不可用时自动回退 OpenVPN 直连。
- OpenVPN：使用路由器原生 openvpn-openssl 建立独立 TUN，不接管系统默认路由。
- 自动换台：按节点状态逐台尝试，AUTH_FAILED 按连接阶段加入 30 分钟黑名单。
- 真实出口验活：只有 OpenVPN 完成握手且经 HomeIP SOCKS 实测出口 IPv4 后才报告连接成功。
- HomeProxy：注册本机 SOCKS5 节点 HomeIP · VPNGate 家宽（127.0.0.1:10888），由 HomeProxy 管理主节点、URLTest、故障转移和分流。
- LuCI：在 HomeProxy 子页面显示节点、连接状态、实际出口与日志。

## 明确排除
- VPS 配对、面板 Token、服务器端出口切换 API。
- Windows 托盘、Windows 注册表系统代理、Wintun 和 Mihomo。
- Windows 内嵌 seed.csv（约 1.3 MiB）；路由器只保存最后一次成功获取的节点 CSV 和 WARP 配置。

## 网络隔离
HomeIP 仅建立自己的 TUN hip0、路由表 4242 和 fwmark 4242。只有 HomeIP 本机 SOCKS 的出站连接被标记并送入该路由表；不添加系统默认路由，不修改 LAN/WAN 默认路由，不添加 IPv6 默认路由，不关闭 IPv6。HomeProxy 原有中国 IPv4/IPv6 直连规则保持不变。

## 构建与持久化
build-homeip.sh 使用 Go 1.27.5 交叉编译 homeipd 和固定版本 usque，输出 ARMv7 homeip IPK。持久化数据位于 /etc/homeip，已加入 /lib/upgrade/keep.d/homeip，sysupgrade 时保留。
