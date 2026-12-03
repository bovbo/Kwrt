# CFIP 轻量安装包：已有 mcis + curl 稳态终测

安装文件：[`cfip-install.sh`](cfip-install.sh)；直接下载包：[`cfip-install-no-scanner.zip`](cfip-install-no-scanner.zip)。基于 v11.16.10 安装逻辑与已整合的 v11.17.0 功能，不携带任何扫描器二进制。

当前后端版本：`v11.16.10+v11.17.0-mcis-curl-steady-dnsfix1`。

### dnsfix1 修复

实机反馈：Token/Zone 检查通过后，DNS 回读报 `access to undeclared variable cf_req`。已用原生 ucode VM 在旧包上复现。根因是 `dnsread()` 定义在 `cf_req()`、`cferr()`、`acctcc()` 之前；ucode 不按 JavaScript 的函数提升规则绑定这些局部函数，编译通过也不能保证运行时引用正确。

已将 DNS 回读函数移动到这三个依赖之后，并新增原生 VM 回归：旧包必须复现错误，新包实际执行 IPv4/IPv6 回读、去重、成功空数组、API 错误、无响应和缺少 Zone 分支。状态输出、开始日志与结果 JSON 统一使用同一版本常量。构建器现在同时更新 ZIP，避免 ZIP 和脚本不同步。修复不改变 DNS 写入策略、mcis 或用户配置；仍未做真实 Cloudflare API/设备端到端验收。

## 安装

先确认已有 `/usr/bin/mcis`（配套版本 `0.2.4-cfip5`），再下载：

```sh
curl -fL --proto '=https' --tlsv1.2 \
  'https://raw.githubusercontent.com/bovbo/Kwrt/arena/4c4e864e-kwrt/rt-ac42u-build/custom/cfip-no-scanner/cfip-install.sh' \
  -o /tmp/cfip-install.sh
sh /tmp/cfip-install.sh
```

下载成功后才执行，不使用 `curl | sh`。也可以手动上传文件至 `/tmp/cfip-install.sh`。

- 不安装、覆盖或修改已有 `/usr/bin/mcis` 的内容、权限或时间戳。
- 缺少可执行 mcis 时在安装操作之前中止。不自动导入 `/tmp` 下的扫描器。
- 保留 `/etc/config/cfip`。升级后无需重填 Token、域名或已有选项。
- 不修改固件构建入口或完整安装包，也没有附带 `cfip-probe`。
- 运行环境：OpenWrt 的 `ucode` + `ucode-mod-fs`、支持 HTTPS 的 curl、有效 CA 根证书、nftables；不新增 ucode socket/TLS 模块。

## 流程与测速口径

1. **mcis 是唯一扫描器**：继续负责网段搜索、TCP/TLS/trace 严格校验、批量 Host 验证和原有初筛测速。
2. 通过原有筛选后，每个协议最多取 `min(所需 IP 数 × 2, 16)` 个候选，按网段分散取样，**仅这些候选**进入 curl 稳态终测。
3. 每个候选默认 8 个并行 HTTPS/HTTP1.1 连接，分别轮用 `t0`、`t1`、`t2`、`t3.speed.cloudflare.com` 的 `/__down?bytes=...`。`--resolve` 固定候选 IP，同时保留对应域名的 TLS SNI 与证书校验。禁止重定向、显式代理和不安全 TLS；不访问用户 Worker/KV。
4. 所有连接使用同一个单调时钟窗口；**在原连接上**丢弃预热期载荷，之后才统计稳态字节。跨预热/结束边界的 16 KiB 块保守地不计分。TLS/握手慢导致的窗口内等待不会从分母扣掉。
5. 总稳态字节数 ÷ 共同有效窗口得到聚合吞吐，不累加各连接的峰值或 curl 整段平均速度。用此结果替换候选的速度分量，再按现有 v11 综合权重排序，最后执行机房限制和 `/16`（IPv6 `/32`）轮流取优。
6. 载荷直接由 ucode 流式计数，不把测速响应写入内存文件系统；每连接只保留 16 KiB 读取缓冲。`/tmp` 仅保存少量头部、错误和 JSON 统计。

### 默认参数（网页「高级参数」已有对应选项）

| 选项 | 默认值 | 意义 |
| --- | --- | --- |
| `speed_connections` | 8 | 每个候选的连接数，范围 1–16，受资源保护降并发影响 |
| `speed_warmup_ms` | 1000 | 预热时间，不计入速度分子 |
| `speed_duration_ms` | 6000 | 目标稳态窗口，范围 1000–10000 ms |
| `speed_max_mb` | 50 | 每 IP **所有连接合计**的正文载荷上限，包含预热和失败请求 |

达到载荷上限会提前结束，以实际有效窗口计算；至少需要 1 秒样本（1 秒目标窗口允许最低半秒）。高速线路若在预热内耗尽载荷，应在网页上适当增加每 IP 上限，否则该候选会被拒绝，不能拿预热峰值冒充稳态。配置 `skip_speed=1` 时不执行 curl 终测。

原有 `dl_url` 仍用于 mcis 初筛；本次新增的终测固定使用上述四个 Cloudflare 服务域名，不借用自建测速站点的成绩。

## 预算、错误与直连保护

- 每个协议预留 40% 下载预算供最终测速；预留终测时间最多占协议份额的 40%。实际下载仍同时受每 IP 上限、协议剩余额度和协议截止时间限制。
- 预热、失败连接、未计分的边界块均计入下载账本；统计缺失时保守预占对应额度，而不是按零流量处理。账本统计正文载荷，不包含 TCP/TLS/HTTP 头部开销。
- HTTP 403/429 触发下载端点熔断。TLS 失败、非 200、载荷长度异常、连接不足、稳态样本不足或低于最低速度不参与本次 DNS 替换。
- 多连接模式至少要求两条有效连接；设置为一连接时允许单连接结果。失败连接的下载仍计费入账。
- 没有终测合格候选就沿用现有 DNS；不拿未经终测的候选填充。原有「合格不足不缩减在用 DNS 数量」逻辑不变。
- curl 不能直接使用 mcis 的 `SO_MARK`。因此，仅在测速期间建立一个独立 nft route/output 链，匹配**候选 IP + TCP/443 + 本次专用源端口范围**后打已有放行标记，配合 `cfip-bypass` 绕过 HomeProxy；不整体放行该 IP、不修改 HomeProxy 配置。成功、失败、INT/TERM 时删除临时表，目标集合元素 45 秒超时，进程被 SIGKILL 时规则也会自动失效（空表可能留到重启）。
- nft 建立规则失败或标记为零时拒绝测速，避免拿透明代理出口的速度给候选 IP 评分。这里沿用仓库 HomeProxy 的标记放行机制，不承诺兼容其它透明代理规则集。
- `last.json` 的结果条目新增 `speed_source: "curl-steady"` 和 `steady` 实测字段；日志显示有效连接数、实际窗口、预热时间和总载荷，方便设备侧核对。

## 构建与离线验证

```sh
python3 rt-ac42u-build/custom/cfip-no-scanner/build-installer.py
python3 rt-ac42u-build/custom/cfip-no-scanner/test_installer.py
# 有本机原生 ucode / fs 模块时，启用完整 VM 与流式测试：
UCODE=/path/to/ucode UCODE_LIB='/path/to/modules/*.so' \
  python3 rt-ac42u-build/custom/cfip-no-scanner/test_installer.py
```

构建器以同目录上一级的完整 `cfip-install.sh` 为输入，用唯一锚点改造主程序与界面；移除 mcis 二进制，加入两个纯脚本测速组件，再生成确定性 gzip/base64 安装包。

已做离线原生 ucode 编译、预热丢弃与吞吐计算、HTTP/TLS/短样本拒绝、IPv6 SNI、四连接并发、nft 失败拒绝与清理、时间/流量预算和重复安装保护测试。网络与防火墙测试使用桩，不接触真实 DNS、HomeProxy 或外部端点。**尚未在 ARMv7/OpenWrt 实机和这四个公网端点上完成端到端测速验收**；正式跑优选前请先检查设备日志和终测返回情况。
