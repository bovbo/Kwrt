# 测试

## 构建预检（`build.sh` 每次都会运行）

| 测试 | 内容 |
|---|---|
| `test-ui-layer.py` | 界面层清单、内嵌文件、diff 三者一致；内嵌规则列表与 `custom/homeproxy-default-*` 一致；用 BusyBox 实跑真实文件引擎和 `tools/hp-layer-pack.py`，检查以下几项：逐字节复现（含权限、链接）、重复运行无改动、修复损坏文件、未知上游文件拒绝且不改动任何文件、`off` 完整还原；构建暂存目录只创建缺失的种子文件 |
| `test-resource-fetch.py` | 实际安装的 `update_resources.sh` 下载逻辑（RESFIX11/13），用假 wget 检查以下几项：部分或空下载被拒绝、直连请求不带代理变量、raw.githubusercontent.com 先走 gh-proxy 再走 jsDelivr；主机有 wget 时再测截断的本地 HTTP 响应 |
| `test-muse-rule.py` | 默认规则模板（16 条，sha256 固定）、Muse AI 的 UCI 迁移和排序（模拟 UCI）；设置 `HP_STAGE_DIR`/`UCODE`/`UCODE_LIB` 时再测生成器优先级、22 个域名切分、`hp_ai_core_probe` 开关 |
| `test-cn-ip-firewall.py` | 固件解包后检查 Redirect/TProxy/TUN/OUTPUT 链的中国 IPv4/IPv6 直连顺序，确认 IPv6 默认启用。\n| `test-cn-ip-merge.py` / `test-cn-ip-update-live.py` / `test-cn-schedule.py` | 国内 CIDR 合并器、双源更新器（备份、自定义合并、nft 原子刷新）、每日定时 |
| `test-cn-ip-busybox.py` | 设置 `HP_TEST_BUSYBOX` 时用固件 BusyBox 实跑更新器 |
| router-defaults 校验（`build.sh` 解包阶段） | 检查固件里 network/dhcp/wireless/firewall 默认配置与 `/etc/sysctl.conf` 与 custom 一致，防火墙默认 `flow_offloading=1`、`flow_offloading_hw=0`，首次开机脚本含 `ac42u_optv` 优化标记；`steering_flows=2048`、`rps_sock_flow_entries=8192`；CF 优选参数与优选池（含旧备份池 IP）已预置且不含 API Token；网络档案默认中国电信 / 广西 / 固定宽带 |

## 需要单独准备环境的回归测试

先得到一个安装结果目录，例如：

```sh
python3 tools/hp-layer-pack.py unpack --pristine <上游原版文件树> --out /tmp/hp-stage
```

| 测试 | 需要 |
|---|---|
| `test-ranked-domains.py` | `UCODE`（主机 ucode），测试域名细化优先级代码块 |
| `test-firewall-manual-render.py` | `HP_STAGE_DIR`、`UTPL`（可选 `UCODE_LIB`、`HP_TEST_NFT`），渲染安装后的 `firewall_post.ut`，检查手工国内 CIDR |
| `test-installed-generator.py` | `HP_STAGE_DIR`、`HP_BASELINE_STAGE_DIR`、`UCODE`、`UCODE_LIB`、`HIDDIFY_CORE`，用假 UCI/ubus 运行安装后的生成器，对比两个版本的应用规则顺序、出站和 DNS，检查核心国内兜底和 ECH 防护的位置，并让测试核心实跑生成的 DNS 规则（含 HTTPS 记录置空、走代理域名 AAAA 置空且国内/直连 AAAA 保留、hp_proxy_ipv4_only=0 关闭） |
| `test-node-sets.py` | `HP_STAGE_DIR`、`UCODE`、`UCODE_LIB`，用固件 ucode 实跑安装后的 `hp_node_sets.uc`：节点域名（含 `masque_json.server`）生成 dnsmasq `nftset` 行，去重、校验、按 `ipv6_support` 只加 v6 行；并检查 init 脚本写入 `node_sets.conf`、直连保护把它一起移走 |
| `test-nft-order.py` | `HP_STAGE_DIR`、`UTPL`、`UCODE_LIB`（可选 `HP_TEST_NFT`），渲染 Redirect/TProxy/TUN/OUTPUT 全部组合，检查国内 v4/v6 return 先于每条进核心的规则、本机地址和回程不进核心、IPv6 库为空仍可加载、黑洞文件可放进 fw4 表内；有 nft 时整份加载 |
| `hiddify6-arm-smoke.py` | QEMU 运行 ARM 核心的冒烟测试（Actions 使用） |
| `test-ech-route-core.py` | `HP_SMOKE_ROOT`、`HP_SMOKE_BINARY`，QEMU 实跑 ARM 核心：ClientHello 外层名 `cloudflare-ech.com` 必须按域名走主代理（同一 IP 的其他 SNI 走 IP 规则），HTTPS/SVCB 置空（predefined NOERROR）DNS 规则能被核心加载 |
| `dashboard-zh.test.cjs` / `theme-bypass.test.cjs` | `npm test`，Dashboard 中文显示层、LuCI 绕过中国流量锁定（无需 jsdom） |
| `tools/check-rule-lists.mjs` | `node` 或 `bun`，检查默认规则列表重复、被覆盖条目、过宽关键字和非法 CIDR；构建预检和 CI `precheck` 任务都会运行 |

这些测试不能代替真机验证：真实 UCI/ubus、远程规则更新、ARM 路由器网络和 sysupgrade 行为仍需在设备上确认。
