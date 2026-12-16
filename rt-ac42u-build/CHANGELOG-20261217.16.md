# 2026.12.17.16-rc3 — Hiddify 6.1.0 验证脚本修复

## 本轮改动

- 保留并整合已确认有效的 HomeProxy LuCI 性能、DOM 刷新和卡片布局补丁（界面层版本 `lee-20261217.16`）。
- 新增 `custom/homeproxy-dashboard-zh.sh`：构建时随 `luci-app-homeproxy` IPK 打包。
- 新增 `ucode-mod-uci` 运行依赖；设备启动时由 `homeproxy-dashboard-zh` 服务读取 `homeproxy.app_rule`，生成当前设备实际使用的显示名称映射。
- Dashboard 在应用模块加载前，将其自身的 `sing-box-dashboard.language` 持久化为 `zh-Hans`，确保 React 内部语言状态也使用上游简体中文词典（不仅修改 HTML `lang`）；原生词典覆盖导航、设置和状态文案。额外显示映射补齐动态代理组与应用规则名称。观察器按变更节点增量扫描，不在每次 DOM 更新时全量遍历页面。
- 覆盖常见代理组、控制项、状态文案、路由/DNS/传输协议词汇，以及 YouTube、AI、GitHub、Google 等应用规则显示名；用户配置的自定义服务显示名优先。同一应用组出现冲突标签时回退到中文通用名。
- 内部代理 tag、UCI section、API 请求、节点配置、选择状态、分流规则、路由和 Hiddify Core 配置均不修改。
- `--apply` 支持幂等检查；内容未变化时不重复写入或创建备份。
- `HP_DASHBOARD=none` 时不打包 Dashboard 中文层。

## 构建集成

- `build.sh` 在 HomeProxy 安装目录暂存阶段安装中文脚本和 `START=99` 启动服务。
- 固件解包验证增加中文脚本、init 服务及启动链接检查。
- `build-info.txt` 记录中文层版本和 SHA256。
- `rt-ac42u-build/README.md` 已更新集成说明和目录结构。

## 验证状态

- 已完成：对固定的 XiaoHaiSly HomeProxy 上游提交核对 Dashboard 入口（`zh-Hans` 语言初始化、`#root` 容器）；确认上游 JS bundle 内置简体中文词典；检查脚本、构建集成和固件校验路径。
- 已加入 GitHub Actions 构建前测试：Bash / BusyBox ash 语法检查、模拟 UCI 生成器的 `--check` / `--apply` / 重复执行幂等测试，以及 Dashboard JavaScript 的 `node --check`。
- 待完成：Actions 实际执行上述测试、真实 ucode/UCI 设备运行、完整 SDK + ImageBuilder 编译和固件解包校验。
- **当前仍是候选版本，不是已验证可刷版本。** 只有 Actions 全流程成功并确认产物中的 Dashboard 中文文件、启动服务和原有 HomeProxy 修复均通过校验，才可标记构建通过。

## 2026-12-17：GitHub Actions #66 失败定位与修复

- #66 的 SDK 编译和 ImageBuilder 固件生成步骤均成功；Hiddify Core 产物为 `hiddify-core_6.1.0-r2_arm_cortex-a7_neon-vfpv4_slim.ipk`，`file` 确认为 32 位 ARM EABI5。
- #66 的失败发生在独立核心 QEMU 验证步骤：工作流仍硬编码 `grep -q '6.0.0'`，而核心已升级为 6.1.0，`set -e` 因版本匹配失败退出；不是 Go 编译错误。
- 工作流现从 `HIDDIFY_VERSION` 的 `build.sh` 固定配置读取预期版本，并同时核对 `hiddify-core` / `hiddify-sing-box` 版本；QEMU 测试成功提示也改为使用实际预期版本，不再显示过期的 6.0.0。
- 防火墙检查现在只将 firewall4 / nftables 依赖错误判为防火墙阻断；Kwrt ImageBuilder 另有 `luci-i18n-base-zh-cn` 缺包警告，单独标为语言包警告，不再错误归类成防火墙故障。该基础 LuCI 翻译包是否需要单独补齐，仍需独立验证。
- **修复已推送到 `25.12` 工作流分支和 `ac42u-hiddify-6` 构建源码分支；尚未重新运行 Actions。** 在新的完整运行通过 QEMU smoke test、防火墙依赖检查和产物校验之前，不能标记构建成功。
