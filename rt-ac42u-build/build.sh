#!/usr/bin/env bash
# =============================================================================
# RT-AC42U 一体化固件：Kwrt 25.12 出厂软件包
#                     + XiaoHaiSly/luci-app-homeproxy（hiddify-core 最新稳定版+lee补丁 全功能 / 精简两个 IPK，默认不内置）
#                     + 我的自定义（HomeProxy 一体化界面层、IPv6 中继、无线、root 密码、永久在线）
# 设备：ASUS RT-AC42U / RT-ACRH17 / RT-AC2200（ipq40xx/generic，ARMv7 Cortex-A7）
#
# 流程（不改 Kwrt 源码树、不重编内核）：
#   阶段 1  sdk ：OpenWrt 25.12 SDK + openwrt/packages 固定提交里的 Go 1.27
#                 → 用 XiaoHaiSly 仓库的 hiddify-core Makefile 编译两遍（GOARCH=arm GOARM=7）：full 全功能标签 + slim 精简标签，
#                   各打一个 IPK（hiddify-core_*_full.ipk / hiddify-core_*_slim.ipk）放在产物里，刷机后自己装其中一个
#                 → 编译 luci-app-homeproxy，构建时把 custom/homeproxy-ui-layer.sh
#                   （界面美化 + URLTest 抽样 + 单订阅更新 + Clash API 修复）直接打进 IPK
#                 → 手工打包成 opkg IPK（25.12 SDK 默认出 APK，Kwrt 用 opkg）
#   阶段 2  ib  ：Kwrt 官方 ImageBuilder（内核 6.12.122，kmod 与 Kwrt 在线源一致）
#                 → 出厂软件包 + HomeProxy + Vantage + custom/ 里的自定义；默认不带 hiddify-core（HIDDIFY_EMBED=none）
#                   原因：固件只读区是 xz 大块压缩，83MB 的核心放在里面每次启动要读一两分钟（内存紧时反复解压），
#                   装在可写区（UBIFS）只要几秒；不内置还让固件小 20MB、可写区多 20MB
#   阶段 3  校验：manifest、内核、镜像大小、解包 squashfs 逐项检查自定义是否到位
#
# 自定义文件都在 custom/ 下：
#   custom/homeproxy-ui-layer.sh        你的 HomeProxy 一体化脚本（原样，构建时应用，刷机后也会每次开机自检）
#   custom/router-defaults/network      IPv6 中继网络配置
#   custom/router-defaults/dhcp         IPv6 中继 DHCP/DNS 配置
#   custom/router-defaults/wireless     无线配置
#   custom/router-defaults/firewall     防火墙默认配置（软件流量卸载 + FullCone + BBR）
#   custom/router-defaults/sysctl.conf  内核网络参数优化（8MB 缓冲、TCP 优化等）
#   custom/homeproxy-default-lists/      用户提供的五个原始规则文件；打包为 conffiles
#                                       全新安装使用，升级时以包管理器行为为准
#
# 用法：
#   ./build.sh                  # 全部阶段（GitHub Actions 就是这样跑）
#   STAGES=sdk ./build.sh       # 只编译 IPK
#   STAGES=ib  ./build.sh       # 只合成固件（out/ipk 里已有 IPK）
# 主机：Ubuntu 22.04/24.04 x86_64，约 30 GB 磁盘；full 标签编译 hiddify-core 需要 >= 8 GB 内存。
# =============================================================================
set -Eeuo pipefail
trap 'echo "ERROR: line $LINENO: $BASH_COMMAND" >&2' ERR

# ----------------------------- 固定版本（可用环境变量覆盖） -----------------------------
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CUSTOM_DIR="$ROOT_DIR/custom"
: "${WORKDIR:=$ROOT_DIR/work}"
: "${OUTDIR:=$ROOT_DIR/out}"
: "${STAGES:=sdk ib}"

: "${PROFILE:=asus_rt-ac42u}"
: "${TARGET:=ipq40xx/generic}"
: "${ARCH_PKG:=arm_cortex-a7_neon-vfpv4}"
: "${EXPECTED_KERNEL:=6.12.122}"

# Kwrt ImageBuilder（滚动更新的文件，同目录 sha256sums 校验完整性）
: "${KWRT_BASE:=https://dl.openwrt.ai/releases/25.12}"
: "${KWRT_IB_FILE:=kwrt-imagebuilder-ipq40xx-generic.Linux-x86_64.tar.zst}"

# OpenWrt 官方 SDK（只用来编译用户态包；Go 程序与内核版本无关）
: "${OPENWRT_RELEASE:=25.12.6}"
: "${SDK_FILE:=openwrt-sdk-${OPENWRT_RELEASE}-ipq40xx-generic_gcc-14.3.0_musl_eabi.Linux-x86_64.tar.zst}"

# 源码固定到提交，保证可复现（升级时改这里）
: "${HP_REPO:=https://github.com/XiaoHaiSly/luci-app-homeproxy.git}"
: "${HP_REF:=}"        # HomeProxy 上游引用；默认自动取最新发布标签，可显式覆盖
: "${PACKAGES_REPO:=https://github.com/openwrt/packages.git}"
: "${PACKAGES_GOLANG_REF:=239931a05db436c129b508d421ab9aa385953b01}" # lang/golang -> Go 1.27.5
# hiddify-core 不固定版本：默认取 hiddify/hiddify-core 最新稳定标签；
# 需要复现旧版本时用 HIDDIFY_VERSION（如 6.2.1）或 HIDDIFY_SOURCE_VERSION（标签/提交号）覆盖。
: "${HIDDIFY_VERSION:=}"
: "${HIDDIFY_SOURCE_VERSION:=}"
: "${GO_BOOTSTRAP_VERSION:=go1.26.11}"                            # 只用于编译 host 端 golang 1.27

# hiddify-core 功能标签：full = XiaoHaiSly Makefile 保留 OpenVPN + MASQUE（仅去掉 naive）；slim = 下面这组（MASQUE/OpenVPN/WARP/WireGuard/AWG/QUIC/uTLS/gRPC/Clash API），
# 去掉 Tor / Tailscale / OpenConnect / sudoku / kcp / xdrive / acme 等；slim_tailscale = slim + Tailscale
: "${HIDDIFY_BUILDS:=full slim}"     # 编译哪几个 hiddify-core IPK
: "${HIDDIFY_EMBED:=none}"           # 固件里内置哪一个：none（默认，刷机后装 IPK）| full | slim
HIDDIFY_TAGS_SLIM="badlinkname,tfogo_checklinkname0,with_low_memory,with_gvisor,with_quic,with_masque,with_openvpn,with_utls,with_wireguard,with_awg,with_clash_api,with_grpc,with_conntrack,with_dhcp"
# HomeProxy Dashboard：full = 原样；slim = 去掉 5.7 MB emoji 字体；none = 不带
: "${HP_DASHBOARD:=full}"

# ----------------------------- 软件包 -----------------------------
# 出厂软件包（就是你给的清单，原样；ImageBuilder 默认包里不在清单中的会被自动去掉）
PKGS_FACTORY=(
  ath10k-board-qca4019 ath10k-firmware-qca4019-ct ath10k-firmware-qca9984-ct autocore base-files bash
  block-mount ca-bundle coremark curl dnsmasq-full dropbear ds-lite firewall4 fstools htop
  kmod-ath10k-ct kmod-gpio-button-hotplug kmod-leds-gpio kmod-lib-zstd kmod-tcp-bbr kmod-usb-dwc3
  kmod-usb-dwc3-qcom kmod-usb-ledtrig-usbport kmod-usb3 libgcc libustream-mbedtls logd
  luci-app-advancedplus luci-app-crontab-wizard luci-app-firewall luci-app-footstrap-files
  luci-app-package-manager luci-app-syscontrol luci-app-sysctl luci-app-wifihistory luci-app-wizard
  luci-base luci-compat luci-lib-fs luci-lib-ipkg mtd nano netifd odhcp6c odhcpd-ipv6only
  openssh-sftp-server opkg ppp ppp-mod-pppoe resolveip swconfig uboot-envtools uci uclient-fetch
  urandom-seed urngd wget-ssl wpad-basic-mbedtls zram-swap
  kmod-tun jq-full bind-dig tcpdump-mini ip-full
)
# 一体化需要的额外包
PKGS_EXTRA=(
  # LuCI 的 Web 服务器（Kwrt 官方固件同款）
  uhttpd uhttpd-mod-ubus luci-light
  # 默认主题 Vantage
  luci-theme-vantage luci-app-vantage luci-app-vantage-traffic
  # XiaoHaiSly HomeProxy 及运行依赖（hiddify-core 的运行依赖也都在这里，刷机后离线 opkg install 核心 IPK 不用联网）
  luci-app-homeproxy luci-i18n-homeproxy-zh-cn
  firewall4 kmod-nft-nat kmod-nft-nat6 kmod-nft-tproxy kmod-nft-queue kmod-inet-diag ca-bundle flock ucode-mod-digest unzip
  # 自定义界面层要用：Kwrt 的 busybox 没有 base64（解内嵌主题）和 timeout（Clash API 3 秒超时）
  coreutils-base64 coreutils-timeout
  # CF 优选 IP 插件依赖（tar / gzip 用 busybox 自带的）
  ucode ucode-mod-fs ucode-mod-uci curl ca-bundle
)
# 永远不从默认包里去掉的
PKGS_KEEP=(libc)

# 镜像大小上限：ubi 分区 124 MiB，扣掉 UBI 开销和 ASUS 的 Factory/nvram 卷，给 overlay 留 20 MiB 以上
: "${MAX_IMAGE_KIB:=81920}"
: "${ALLOW_OVERSIZE:=0}"

JOBS="${JOBS:-$(nproc)}"
SDK_DIR="$WORKDIR/sdk"
IB_DIR="$WORKDIR/ib"
IPK_DIR="$OUTDIR/ipk"
LOG_DIR="$OUTDIR/logs"
UI_LAYER="$CUSTOM_DIR/homeproxy-ui-layer.sh"
HOMEIP_DIR="$ROOT_DIR/../laobing-homeproxy-router"
DASH_ZH_LAYER="$CUSTOM_DIR/homeproxy-dashboard-zh.sh"
DASH_ZH_VERSION="1.0.4"
# CF 优选 IP 插件（v11.18.78：说明与填写框分清 + 链接胶囊全宽 + 外部源先筛机房再测速 + 日志写清原因 + 彩色细线小卡片 + 通俗文案 + 按 IP 统计 + 域名卡片延迟 + 样本点 + 指定监测 SNI + 监测用自定义 SNI + DNS 数量保护按设定个数 + homeproxy SNI 解析缓存 + 立即优选启动确认 + 网页同步不堆积 + 在用 IP 定时监测 + 连续失效自动替换 + 在用 IP curl 终测 + 限流冷却 + 域名共用合格 IP）+ 配套 mcis ARMv7 程序（gzip，原样保存）
CFIP_INSTALLER="$CUSTOM_DIR/cfip-install-v11.18.78.sh"
CFIP_SEED_POOL="$CUSTOM_DIR/cfip-seed-pool.json"
CFIP_OVERLAY_DIR="$CUSTOM_DIR/cfip-overlay"
CFIP_INSTALLER_SHA256="db96566507b92c6a842d420c98b1526e4ee9db8019948cd6ad20ba95c61953b3"
MCIS_GZ="$CUSTOM_DIR/mcis-armv7.gz"
MCIS_GZ_SHA256="647177c9b07ce18969162de24e795732c44f607fd13de39975e5c043a55dce88"
MCIS_VERSION="0.2.4-cfip5"

log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '::error::%s\n' "$*" >&2; printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
# 把未捕获的失败也变成 annotation（Actions 运行页可见，日志下载不可用时仍能定位）
trap 'printf "::error::build.sh 第 %s 行命令失败（退出码 %s）\n" "$LINENO" "$?" >&2' ERR
in_list() { local x="$1"; shift; local y; for y in "$@"; do [ "$x" = "$y" ] && return 0; done; return 1; }

# 下载文本（sha256sums、版本清单）：上游 dl.openwrt.ai 偶发 Cloudflare 520/521/522/523/524，
# curl --retry 默认只重试 408/429/500/502/503/504，加 --retry-all-errors 让这些 5xx 也重试。
fetch_text() { # url
  curl -fsSL --connect-timeout 20 --max-time 120 \
    --retry 6 --retry-delay 5 --retry-all-errors "$1"
}

# 解析 hiddify-core 目标版本：默认取上游最新稳定标签（GitHub latest release，失败时退回 git 标签排序）。
# 解析 HomeProxy 上游引用：默认取 XiaoHaiSly/luci-app-homeproxy 最新 release 标签，失败时退回 git 标签排序。
resolve_hp_version() {
  if [ -z "$HP_REF" ]; then
    local tag=""
    tag="$(curl -fsSL --connect-timeout 15 --max-time 30 \
      https://api.github.com/repos/XiaoHaiSly/luci-app-homeproxy/releases/latest 2>/dev/null \
      | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
    case "$tag" in homeproxy-*) ;; *) tag="" ;; esac
    if [ -z "$tag" ]; then
      tag="$(git ls-remote --tags --refs https://github.com/XiaoHaiSly/luci-app-homeproxy.git 2>/dev/null \
        | sed 's#.*refs/tags/##' | grep -E '^homeproxy-[0-9]' | sort -V | tail -n1 || true)"
    fi
    [ -n "$tag" ] || die "无法获取 HomeProxy 最新 release 标签（可显式设置 HP_REF）"
    HP_REF="$tag"
  fi
  log "HomeProxy 上游：$HP_REPO@$HP_REF（每次构建取最新发布，再打自定义补丁）"
}

resolve_hiddify_version() {
  if [ -z "$HIDDIFY_VERSION" ]; then
    local tag=""
    tag="$(curl -fsSL --connect-timeout 15 --max-time 30 \
      https://api.github.com/repos/hiddify/hiddify-core/releases/latest 2>/dev/null \
      | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
    case "$tag" in v[0-9]*.[0-9]*.[0-9]*) ;; *) tag="" ;; esac
    if [ -z "$tag" ]; then
      tag="$(git ls-remote --tags --refs https://github.com/hiddify/hiddify-core.git 'v*' 2>/dev/null \
        | sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1 || true)"
    fi
    [ -n "$tag" ] || die "无法获取 hiddify-core 最新版本标签（可显式设置 HIDDIFY_VERSION）"
    HIDDIFY_VERSION="${tag#v}"
    : "${HIDDIFY_SOURCE_VERSION:=$tag}"
  fi
  [ -n "$HIDDIFY_SOURCE_VERSION" ] || HIDDIFY_SOURCE_VERSION="v$HIDDIFY_VERSION"
  printf '%s' "$HIDDIFY_VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$' \
    || die "HIDDIFY_VERSION 格式不对：$HIDDIFY_VERSION"
  log "hiddify-core 目标版本：$HIDDIFY_VERSION（源码引用 $HIDDIFY_SOURCE_VERSION）"
}

# 下载并按 sha256sums 校验
fetch_verified() { # url sumsurl dest
  local url="$1" sums="$2" dest="$3" name expected actual attempt
  name="$(basename "$url")"
  expected="$(fetch_text "$sums" | awk -v n="$name" '{f=$2; sub(/^\*/,"",f)} f==n {print $1}')"
  [ -n "$expected" ] || die "sha256sums 里没有 $name"
  if [ -s "$dest" ]; then
    actual="$(sha256sum "$dest" | cut -d' ' -f1)"
    if [ "$expected" = "$actual" ]; then
      echo "$name sha256 OK ($actual，使用缓存)"
      return 0
    fi
    warn "$name 缓存与当前 sha256sums 不符，删除旧缓存并重新下载"
    rm -f "$dest"
  fi
  # 上游滚动发布时，清单与下载文件可能在请求间更新；重新获取清单并最多重试一次。
  for attempt in 1 2; do
    rm -f "$dest.part"
    curl -fL --connect-timeout 20 --retry 6 --retry-delay 5 --retry-all-errors -o "$dest.part" "$url" || { rm -f "$dest.part"; die "$name 下载失败"; }
    expected="$(fetch_text "$sums" | awk -v n="$name" '{f=$2; sub(/^\*/,"",f)} f==n {print $1}')"
    [ -n "$expected" ] || { rm -f "$dest.part"; die "sha256sums 里没有 $name"; }
    actual="$(sha256sum "$dest.part" | cut -d' ' -f1)"
    if [ "$expected" = "$actual" ]; then
      mv "$dest.part" "$dest"
      echo "$name sha256 OK ($actual)"
      return 0
    fi
    rm -f "$dest.part"
    [ "$attempt" = 1 ] && warn "$name 下载后校验不符，重新获取一次" || break
  done
  die "$name sha256 不匹配：期望 $expected 实际 $actual（重新下载后仍不一致，已停止）"
}

preflight() {
  log "检查主机环境"
  local missing=() t
  for t in git curl make gcc g++ gawk python3 rsync unzip file zstd tar xz readelf sha256sum perl busybox unsquashfs; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo "缺少：${missing[*]}"
    echo "Ubuntu 安装："
    echo "  sudo apt-get install -y build-essential clang flex bison g++ gawk gettext git \\"
    echo "    libncurses-dev libssl-dev python3 python3-setuptools rsync swig unzip zlib1g-dev \\"
    echo "    file wget curl zstd xz-utils jq binutils perl busybox-static squashfs-tools"
    exit 1
  fi
  [ "$(id -u)" != 0 ] || warn "不建议用 root 运行（自定义层会在本机试运行）"
  mkdir -p "$WORKDIR" "$OUTDIR" "$IPK_DIR" "$LOG_DIR"
  local free_gb; free_gb=$(df -Pk "$WORKDIR" | awk 'NR==2{print int($4/1024/1024)}')
  [ "$free_gb" -ge 20 ] || warn "可用磁盘只有 ${free_gb} GB，建议 >= 30 GB"
  local b
  [ -n "$HIDDIFY_BUILDS" ] || die "HIDDIFY_BUILDS 不能为空"
  for b in $HIDDIFY_BUILDS; do case "$b" in full|slim|slim_tailscale) ;; *) die "HIDDIFY_BUILDS 只能是 full / slim / slim_tailscale 的组合";; esac; done
  case "$HIDDIFY_EMBED" in none) ;; *) in_list "$HIDDIFY_EMBED" $HIDDIFY_BUILDS || die "HIDDIFY_EMBED=$HIDDIFY_EMBED 不在 HIDDIFY_BUILDS（$HIDDIFY_BUILDS）里";; esac
  case "$HP_DASHBOARD" in full|slim|none) ;; *) die "HP_DASHBOARD 只能是 full|slim|none";; esac
  local f
  for f in "$UI_LAYER" "$DASH_ZH_LAYER" "$CUSTOM_DIR/homeproxy-cn-schedule.sh" "$CUSTOM_DIR/homeproxy-cn-ip-update.sh" "$CUSTOM_DIR/cfip-user-config" "$CFIP_SEED_POOL" "$CUSTOM_DIR"/router-defaults/{network,dhcp,wireless,firewall,sysctl.conf}; do
    [ -s "$f" ] || die "缺少自定义文件：$f"
  done
  if grep -q $'\r' "$UI_LAYER" "$CUSTOM_DIR"/router-defaults/*; then
    die "custom/ 里有 Windows 换行（CRLF），请转成 LF：sed -i 's/\\r\$//' custom/homeproxy-ui-layer.sh custom/router-defaults/*"
  fi
  busybox ash -n "$UI_LAYER" || die "custom/homeproxy-ui-layer.sh 语法错误"
  busybox ash -n "$DASH_ZH_LAYER" || die "custom/homeproxy-dashboard-zh.sh 语法错误"
  busybox ash -n "$CUSTOM_DIR/homeproxy-cn-schedule.sh" || die "国内 IP 定时脚本语法错误"
  busybox ash -n "$CUSTOM_DIR/homeproxy-cn-ip-update.sh" || die "国内 IP 双源更新器语法错误"
  if [ -d "$CFIP_OVERLAY_DIR" ]; then
    local ov
    for ov in "$CFIP_OVERLAY_DIR"/*.pl; do
      [ -e "$ov" ] || continue
      perl -c "$ov" >/dev/null || die "cfip 叠加补丁语法错误：$ov"
    done
    for ov in "$CFIP_OVERLAY_DIR"/ui/*.pl; do
      [ -e "$ov" ] || continue
      perl -c "$ov" >/dev/null || die "cfip 叠加界面补丁语法错误：$ov"
    done
    for ov in "$CFIP_OVERLAY_DIR"/rootfs/usr/bin/*; do
      [ -e "$ov" ] || continue
      busybox ash -n "$ov" || die "cfip 叠加脚本语法错误：$ov"
    done
    for ov in "$CFIP_OVERLAY_DIR"/rootfs/etc/hotplug.d/firewall/*; do
      [ -e "$ov" ] || continue
      busybox ash -n "$ov" || die "cfip 叠加 hotplug 语法错误：$ov"
    done
  fi
  PYTHONPYCACHEPREFIX="$WORKDIR/pycache" python3 -m compileall -q "$ROOT_DIR/tests" || die "测试目录 Python 语法检查失败"
  python3 "$ROOT_DIR/tests/test-cn-ip-merge.py" || die "国内 IP CIDR 合并器预检失败"
  python3 "$ROOT_DIR/tests/test-cn-ip-busybox.py" || die "国内 IP 更新器（固件 BusyBox 实跑）预检失败"
  python3 "$ROOT_DIR/tests/test-cn-ip-update-live.py" || die "国内 IP 更新器（备份/自定义合并/nft 原子刷新）预检失败"
  python3 "$ROOT_DIR/tests/test-resource-fetch.py" || die "资源下载重试和升级预检失败"
  python3 "$ROOT_DIR/tests/test-cn-schedule.py" || die "国内 IP 定时任务预检失败"
  python3 "$ROOT_DIR/tests/test-ui-layer.py" || die "界面层清单与文件引擎预检失败"
  python3 "$ROOT_DIR/tests/test-muse-rule.py" || die "Muse AI 独立出口预检失败"
  python3 "$ROOT_DIR/tests/test-cn-direct-order.py" || die "国内直连顺序/手工CIDR宽度预检失败"
  if command -v node >/dev/null 2>&1; then
    node "$ROOT_DIR/tools/check-rule-lists.mjs" || die "规则列表检查失败（重复/被覆盖/过宽条目）"
  elif command -v bun >/dev/null 2>&1; then
    bun "$ROOT_DIR/tools/check-rule-lists.mjs" || die "规则列表检查失败（重复/被覆盖/过宽条目）"
  else
    warn "没有 node/bun，跳过规则列表检查"
  fi
  if command -v node >/dev/null 2>&1; then
    node "$ROOT_DIR/tests/theme-bypass.test.cjs" || die "LuCI 绕过中国流量锁定逻辑预检失败"
  fi
}

# ----------------------------- 阶段 1：SDK 编译 IPK -----------------------------
setup_go_bootstrap() {
  GO_BOOT="$WORKDIR/go-bootstrap"
  if [ -x "$GO_BOOT/bin/go" ] && "$GO_BOOT/bin/go" version | grep -q "$GO_BOOTSTRAP_VERSION "; then
    return
  fi
  log "下载 Go 引导编译器 $GO_BOOTSTRAP_VERSION"
  local f="$GO_BOOTSTRAP_VERSION.linux-amd64.tar.gz" sha
  sha="$(curl -fsSL --retry 6 --retry-delay 5 --retry-all-errors 'https://go.dev/dl/?mode=json&include=all' \
    | python3 -c 'import json,sys; f=sys.argv[1]; print(next(x["sha256"] for r in json.load(sys.stdin) for x in r["files"] if x["filename"]==f))' "$f")"
  curl -fL --connect-timeout 20 --retry 6 --retry-delay 5 --retry-all-errors -o "$WORKDIR/$f" "https://go.dev/dl/$f"
  echo "$sha  $WORKDIR/$f" | sha256sum -c -
  rm -rf "$GO_BOOT"; mkdir -p "$GO_BOOT"
  tar -xzf "$WORKDIR/$f" -C "$GO_BOOT" --strip-components=1
}

setup_sdk() {
  log "准备 OpenWrt $OPENWRT_RELEASE SDK"
  local base="https://downloads.openwrt.org/releases/$OPENWRT_RELEASE/targets/$TARGET"
  fetch_verified "$base/$SDK_FILE" "$base/sha256sums" "$WORKDIR/$SDK_FILE"
  if [ ! -f "$SDK_DIR/.extracted" ]; then
    rm -rf "$SDK_DIR"; mkdir -p "$SDK_DIR"
    tar --zstd -xf "$WORKDIR/$SDK_FILE" -C "$SDK_DIR" --strip-components=1
    touch "$SDK_DIR/.extracted"
  fi

  cd "$SDK_DIR"
  sed -i 's#git.openwrt.org/\(project\|feed\)#github.com/openwrt#g' feeds.conf.default
  sed -i '/telephony/d;/video/d;/routing/d' feeds.conf.default
  ./scripts/feeds update -a

  log "用 openwrt/packages@${PACKAGES_GOLANG_REF:0:12} 的 lang/golang 替换 Go 工具链"
  local pk="$WORKDIR/openwrt-packages"
  if [ ! -d "$pk/.git" ]; then
    git clone --filter=blob:none --no-checkout "$PACKAGES_REPO" "$pk"
    git -C "$pk" sparse-checkout set lang/golang
  fi
  git -C "$pk" fetch --depth 1 origin "$PACKAGES_GOLANG_REF"
  git -C "$pk" checkout -q --detach "$PACKAGES_GOLANG_REF"
  rm -rf feeds/packages/lang/golang
  cp -a "$pk/lang/golang" feeds/packages/lang/golang
  grep -h '^GO_VERSION' feeds/packages/lang/golang/golang1.27/Makefile
  ./scripts/feeds update -i packages
  ./scripts/feeds install golang luci-base

  log "导入 XiaoHaiSly/luci-app-homeproxy@${HP_REF:0:12}"
  local hp="$WORKDIR/homeproxy-src"
  if [ ! -d "$hp/.git" ]; then git clone "$HP_REPO" "$hp"; fi
  git -C "$hp" fetch -q origin "$HP_REF" 2>/dev/null || git -C "$hp" fetch -q origin
  git -C "$hp" checkout -q --detach "$HP_REF"
  rm -rf package/hiddify-core package/luci-app-homeproxy
  cp -a "$hp/hiddify-core" package/hiddify-core
  cp -a "$hp/luci-app-homeproxy" package/luci-app-homeproxy
  # hiddify-core 始终取最新稳定版：覆盖 XiaoHaiSly Makefile 的版本号与源码引用，
  # 自定义补丁（custom/hiddify-patches/*.patch）应用到最新版源码。
  grep -q '^PKG_VERSION:=' package/hiddify-core/Makefile \
    || die "hiddify-core Makefile: 找不到 PKG_VERSION"
  grep -q '^PKG_SOURCE_VERSION:=' package/hiddify-core/Makefile \
    || die "hiddify-core Makefile: 找不到 PKG_SOURCE_VERSION"
  sed -i "s|^PKG_VERSION:=.*|PKG_VERSION:=$HIDDIFY_VERSION|" package/hiddify-core/Makefile
  sed -i "s|^PKG_SOURCE_VERSION:=.*|PKG_SOURCE_VERSION:=$HIDDIFY_SOURCE_VERSION|" package/hiddify-core/Makefile
  grep -q "^PKG_VERSION:=$HIDDIFY_VERSION\$" package/hiddify-core/Makefile \
    || die "hiddify-core Makefile: 写入版本号失败"
  grep -q "^PKG_SOURCE_VERSION:=$HIDDIFY_SOURCE_VERSION\$" package/hiddify-core/Makefile \
    || die "hiddify-core Makefile: 写入源码引用失败"
  log "hiddify-core 使用上游 $HIDDIFY_VERSION（$HIDDIFY_SOURCE_VERSION）+ custom/hiddify-patches"

  # 我们自己的 hiddify-core 源码补丁（custom/hiddify-patches/*.patch，路径相对 hiddify-core 源码根目录，-p1）。
  # 放进 OpenWrt 包的 patches/，每次 compile 前的 prepare 自动打；上游升级后对不上会直接编译失败（下面还会逐个校验）。
  #   hiddify-openvpn-deadline.patch：hiddify-sing-box/protocol/openvpn/client.go —— OpenVPN 端点经 VLESS/WS 前置时
  #   前置连接 SetReadDeadline 返回 invalid argument。
  #   补丁按当前上游最新版维护；上游代码改动导致补丁对不上时编译会失败，需同步更新补丁。
  if ls "$CUSTOM_DIR"/hiddify-patches/*.patch >/dev/null 2>&1; then
    mkdir -p package/hiddify-core/patches
    cp "$CUSTOM_DIR"/hiddify-patches/*.patch package/hiddify-core/patches/
    local rel; rel="$(sed -n 's/^PKG_RELEASE:=\([0-9][0-9]*\)$/\1/p' package/hiddify-core/Makefile)"
    [ -n "$rel" ] || die "hiddify-core Makefile: PKG_RELEASE 不是整数，无法标记补丁版本"
    sed -i "s/^PKG_RELEASE:=.*/PKG_RELEASE:=$((rel + 1))/" package/hiddify-core/Makefile
    log "hiddify-core 源码补丁：$(cd package/hiddify-core/patches && ls *.patch | tr '\n' ' ')（PKG_RELEASE $rel → $((rel + 1))）"
  fi

  # 记录原始运行依赖（写进手工打包的 IPK），再把 SDK 里的编译依赖收窄，
  # 避免为了编译一个 Go 程序把 firewall4 / kmod 等全部编一遍。
  python3 - "$HIDDIFY_EMBED" "$IPK_DIR" <<'PY'
import re, sys, pathlib
embed, ipkdir = sys.argv[1], pathlib.Path(sys.argv[2])

def joined(text):  # 合并 Makefile 续行
    return re.sub(r'\\\n[ \t]*', ' ', text)

hc = pathlib.Path('package/hiddify-core/Makefile')
src = hc.read_text()
m = re.search(r'^\s*DEPENDS:=(.*)$', joined(src), re.M)
if not m: sys.exit('hiddify-core Makefile: 找不到 DEPENDS')
deps = [d.lstrip('+') for d in m.group(1).split() if d.startswith('+')]
(ipkdir / 'hiddify-core.depends').write_text(', '.join(['libc'] + deps) + '\n')
src, n = re.subn(r'^(\s*)DEPENDS:=.*$', r'\1DEPENDS:=$(GO_ARCH_DEPENDS)', src, count=1, flags=re.M)
if n != 1: sys.exit('hiddify-core Makefile: DEPENDS 替换失败')
if not re.search(r'^GO_PKG_TAGS:=(.*)$', src, re.M): sys.exit('hiddify-core Makefile: 找不到 GO_PKG_TAGS')
hc.write_text(src)
# 每个版本编译前由 set_hiddify_tags 从这份原始 Makefile 改标签
pathlib.Path('package/hiddify-core/Makefile.hp-orig').write_text(src)

hp = pathlib.Path('package/luci-app-homeproxy/Makefile')
src = hp.read_text()
m = re.search(r'^LUCI_DEPENDS:=(.*)$', joined(src), re.M)
if not m: sys.exit('luci-app-homeproxy Makefile: 找不到 LUCI_DEPENDS')
deps = [d.lstrip('+') for d in m.group(1).split() if d.startswith('+')]
if embed == 'none':
    # 固件不内置核心：HomeProxy 不能硬依赖 hiddify-core，否则 ImageBuilder 会把它拉进固件
    deps = [d for d in deps if d != 'hiddify-core']
(ipkdir / 'luci-app-homeproxy.depends').write_text(', '.join(['libc'] + deps) + '\n')
src = re.sub(r'^LUCI_DEPENDS:=(?:.*\\\n)*.*$', 'LUCI_DEPENDS:=', src, count=1, flags=re.M)
hp.write_text(src)
m = re.search(r'define Package/luci-app-homeproxy/conffiles\n(.*?)\nendef', src, re.S)
(ipkdir / 'luci-app-homeproxy.conffiles').write_text((m.group(1).strip() + '\n') if m else '')
print('homeproxy runtime deps =', ', '.join(deps))
PY

  cat > .config <<EOF
CONFIG_PACKAGE_hiddify-core=m
CONFIG_PACKAGE_luci-app-homeproxy=m
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_PACKAGE_luci-i18n-homeproxy-zh-cn=m
CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="${GO_BOOT:-}"
# CONFIG_GOLANG_BUILD_BOOTSTRAP is not set
# CONFIG_SIGNED_PACKAGES is not set
# CONFIG_ALL is not set
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
# CONFIG_LUCI_CSSTIDY is not set
# CONFIG_LUCI_SRCDIET is not set
EOF
  make defconfig >/dev/null
  grep -q '^CONFIG_PACKAGE_hiddify-core=m$' .config || die "defconfig 丢掉了 hiddify-core"
  local arch; arch="$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\(.*\)"$/\1/p' .config)"
  [ "$arch" = "$ARCH_PKG" ] || die "SDK 架构是 $arch，不是 $ARCH_PKG"
}

compile_pkg() { # pkg [日志名]
  local p="$1" l="${2:-$1}"
  log "编译 $p（日志：$LOG_DIR/$l.log）"
  if ! make "package/$p/compile" -j"$JOBS" V=s >"$LOG_DIR/$l.log" 2>&1; then
    tail -n 80 "$LOG_DIR/$l.log"
    die "$p 编译失败"
  fi
}

# 按版本改 hiddify-core 的 GO_PKG_TAGS（从 setup_sdk 保存的原始 Makefile 改）
set_hiddify_tags() { # full|slim|slim_tailscale
  python3 - "$1" "$HIDDIFY_TAGS_SLIM" <<'PY'
import re, sys, pathlib
profile, slim = sys.argv[1], sys.argv[2]
src = pathlib.Path('package/hiddify-core/Makefile.hp-orig').read_text()
if profile == 'full':
    # XiaoHaiSly 的标签保留 MASQUE + OpenVPN（仅去掉 Naive）
    cur = re.search(r'^GO_PKG_TAGS:=(.*)$', src, re.M)
    tag_list = [t for t in cur.group(1).strip().split(',') if t and 'naive' not in t]
    if 'with_openvpn' not in tag_list:
        tag_list.append('with_openvpn')
    tags = ','.join(tag_list)
else:
    tags = slim + (',with_tailscale' if profile == 'slim_tailscale' else '')
for req in ('with_masque', 'with_openvpn'):
    if req not in tags.split(','):
        sys.exit(f'hiddify-core 标签里缺少 {req}，拒绝编译')
src, n = re.subn(r'^GO_PKG_TAGS:=.*$', 'GO_PKG_TAGS:=' + tags, src, count=1, flags=re.M)
if n != 1: sys.exit('hiddify-core Makefile: GO_PKG_TAGS 替换失败')
pathlib.Path('package/hiddify-core/Makefile').write_text(src)
print(profile, 'GO_PKG_TAGS =', tags)
PY
}

# 在 build_dir 找到某个包的安装目录（APK 或 IPK 模式都适用）
find_pkg_root() { # pkg
  find "$SDK_DIR/build_dir" -type d \
    \( -path "*/.pkgdir/$1" -o -path "*/ipkg-*/$1" -o -path "*/apk-*/$1" \) 2>/dev/null | sort | head -n1
}

# 手工打 opkg IPK（25.12 SDK 默认只出 APK）
pack_ipk() { # srcdir out name version arch depends conffiles_file description luci(0/1)
  local src="$1" out="$2" name="$3" ver="$4" arch="$5" deps="$6" conff="$7" desc="$8" luci="$9" w size
  w="$(mktemp -d)"
  mkdir -p "$w/data" "$w/control"
  cp -a "$src/." "$w/data/"
  rm -rf "$w/data/CONTROL" "$w/data/lib/apk"
  size="$(du -sb "$w/data" | cut -f1)"
  {
    echo "Package: $name"
    echo "Version: $ver"
    if [ -n "$deps" ]; then echo "Depends: $deps"; fi
    echo "Source: $HP_REPO@$HP_REF"
    echo "SourceName: $name"
    echo "License: GPL-3.0-or-later"
    echo "Section: $([ "$luci" = 1 ] && echo luci || echo net)"
    echo "Architecture: $arch"
    echo "Installed-Size: $size"
    echo "Description: $desc"
  } > "$w/control/control"
  # conffiles 只能列真实文件：目录展开成其中的文件，不存在的条目丢弃（与 ipkg-build 行为一致）
  if [ -n "$conff" ] && [ -s "$conff" ]; then
    local c
    while IFS= read -r c; do
      [ -n "$c" ] || continue
      if [ -d "$w/data$c" ]; then
        ( cd "$w/data" && find ".${c%/}" -type f | sed 's#^\.##' )
      elif [ -f "$w/data$c" ]; then
        echo "$c"
      fi
    done < "$conff" | sort -u > "$w/control/conffiles"
    [ -s "$w/control/conffiles" ] || rm -f "$w/control/conffiles"
  fi
  {
    echo '#!/bin/sh'
    if [ "$luci" = 1 ]; then
      echo '[ -n "${IPKG_INSTROOT}" ] || { rm -f /tmp/luci-indexcache.* 2>/dev/null; rm -rf /tmp/luci-modulecache/ 2>/dev/null; killall -HUP rpcd 2>/dev/null; }'
    fi
    echo '[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0'
    echo '. ${IPKG_INSTROOT}/lib/functions.sh'
    echo 'default_postinst $0 $@'
  } > "$w/control/postinst"
  printf '#!/bin/sh\n[ -s ${IPKG_INSTROOT}/lib/functions.sh ] || exit 0\n. ${IPKG_INSTROOT}/lib/functions.sh\ndefault_prerm $0 $@\n' > "$w/control/prerm"
  chmod 755 "$w/control/postinst" "$w/control/prerm"
  ( cd "$w/data"    && tar --owner=0 --group=0 --numeric-owner --sort=name -czf ../data.tar.gz . )
  ( cd "$w/control" && tar --owner=0 --group=0 --numeric-owner --sort=name -czf ../control.tar.gz . )
  echo "2.0" > "$w/debian-binary"
  ( cd "$w" && tar --owner=0 --group=0 --numeric-owner -czf "$out" ./debian-binary ./data.tar.gz ./control.tar.gz )
  rm -rf "$w"
  tar -xzOf "$out" ./control.tar.gz | tar -xzO ./control | grep -q "^Package: $name$" || die "IPK 结构校验失败：$out"
  echo "打包：$(basename "$out")  ($(du -h "$out" | cut -f1))"
}

# 确认 custom/hiddify-patches 里的补丁真的打进了这次编译（SDK 编译完会自动清掉 build_dir 源码，所以查编译日志）
verify_hiddify_patches() { # 编译日志
  ls "$CUSTOM_DIR"/hiddify-patches/*.patch >/dev/null 2>&1 || return 0
  local log="$1" p f n
  [ -f "$log" ] || die "找不到 hiddify-core 编译日志：$log"
  grep -Eq 'FAILED|\.rej|Reversed \(or previously applied\) patch' "$log" && { grep -En 'FAILED|\.rej|Reversed' "$log" | head; die "hiddify-core 补丁有冲突（上游代码变了？请更新 custom/hiddify-patches）"; }
  for p in "$CUSTOM_DIR"/hiddify-patches/*.patch; do
    n="$(basename "$p")"
    grep -q "^Applying .*/patches/$n" "$log" || die "补丁 $n 没有被应用（日志里没有 Applying）"
    for f in $(sed -n 's#^+++ b/##p' "$p"); do
      grep -qx "patching file $f" "$log" || die "补丁 $n 没有打进 $f"
    done
    echo "补丁已生效：$n"
  done
}

pack_hiddify_built() { # profile
  local prof="$1"
  log "校验 hiddify-core（$prof）是 32 位 ARMv7 二进制"
  local root bin hc_rel roots cand selected count
  # SDK 目录里可能同时残留旧版本（如 6.1.0）的编译产物；必须按版本选择目录，
  # 否则可能把旧核心打包进名为新版本的 IPK。
  roots="$(find "$SDK_DIR/build_dir" -type d \( -path "*/.pkgdir/hiddify-core" -o -path "*/ipkg-*/hiddify-core" -o -path "*/apk-*/hiddify-core" \) 2>/dev/null | sort)"
  selected=""
  while IFS= read -r cand; do
    [ -n "$cand" ] || continue
    case "$cand" in
      *"$HIDDIFY_VERSION"*) selected="$cand"; break ;;
    esac
  done <<< "$roots"
  if [ -z "$selected" ]; then
    count="$(echo "$roots" | grep -c . || true)"
    if [ "${count:-0}" = "1" ]; then
      selected="$(echo "$roots" | head -n1)"
    else
      die "找不到 hiddify-core $HIDDIFY_VERSION 的安装目录（build_dir 中存在 $count 个候选，请清理或重新编译）"
    fi
  fi
  root="$selected"
  # 版本检查：选中的目录路径必须包含目标版本号。
  case "$root" in
    *"$HIDDIFY_VERSION"*) ;;
    *) die "hiddify-core 安装目录版本不是 $HIDDIFY_VERSION：$root" ;;
  esac
  [ -n "$root" ] && [ -x "$root/usr/bin/hiddify-core" ] || die "找不到 hiddify-core 安装目录"
  bin="$root/usr/bin/hiddify-core"
  file "$bin"
  readelf -h "$bin" | grep -Eq 'Class:[[:space:]]+ELF32' || die "不是 ELF32"
  readelf -h "$bin" | grep -Eq 'Machine:[[:space:]]+ARM$' || die "不是 ARM"
  readelf -A "$bin" | grep -Eq 'Tag_CPU_arch: v7' || warn "未读到 Tag_CPU_arch: v7（纯 Go 静态程序可能没有该属性，按 file 输出判断）"
  "$bin" version 2>/dev/null || true   # 主机上跑不了是正常的

  hc_rel="$(sed -n 's/^PKG_RELEASE:=//p' package/hiddify-core/Makefile)"

  echo "hiddify-core $prof：$(( $(stat -c %s "$bin") / 1048576 )) MB"
  pack_ipk "$root" "$IPK_DIR/hiddify-core_${HIDDIFY_VERSION}-r${hc_rel}_${ARCH_PKG}_${prof}.ipk" \
    hiddify-core "${HIDDIFY_VERSION}-r${hc_rel}" "$ARCH_PKG" "$(cat "$IPK_DIR/hiddify-core.depends")" \
    "$IPK_DIR/hiddify-core.conffiles" \
    "Hiddify Core (XiaoHaiSly package, $prof tags, GOARM=7)" 0

}

# 在 HomeProxy 的安装目录上运行界面层（install），结果直接打进 luci-app-homeproxy IPK。
# 脚本原样不改，用 BusyBox ash + BusyBox 工具运行（和路由器同一套命令行为）；上游文件或生成结果
# 的 sha256 对不上都会让构建失败，而不是刷进路由器后才发现。
# BusyBox 小工具目录：界面层在路由器上由 BusyBox ash 运行，构建时也用同一套工具执行。
busybox_bin() {
  local bb="$WORKDIR/busybox-bin" a
  if [ ! -x "$bb/ash" ]; then
    rm -rf "$bb"; mkdir -p "$bb"
    for a in $(busybox --list); do ln -s "$(command -v busybox)" "$bb/$a"; done
  fi
  echo "$bb"
}

# 在 HPL_ROOT=<目录> 下运行界面层（全部路径落在该目录内，不触碰 uci、rpcd、cron）。
ui_layer_run() { # root command
  local bb; bb="$(busybox_bin)"
  ( cd "$WORKDIR" && env -i PATH="$bb" HOME="$WORKDIR" HPL_ROOT="$1" "$bb/ash" "$UI_LAYER" "$2" )
}

apply_ui_layer() { # stage_dir
  local stage="$1"
  log "应用 HomeProxy 界面层（custom/homeproxy-ui-layer.sh）"
  # 界面层只接受 sha256 与清单一致的上游原版；换了 HP_REF 而界面层没有重新生成时会在这里失败，
  # 按 tools/hp-layer-pack.py 的说明重新生成即可。
  ui_layer_run "$stage" install >"$LOG_DIR/homeproxy-ui-layer.log" 2>&1 \
    || { cat "$LOG_DIR/homeproxy-ui-layer.log"; die "界面层应用失败（上游文件与界面层清单不符？）"; }
  cat "$LOG_DIR/homeproxy-ui-layer.log"
  cmp -s "$UI_LAYER" "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh" || die "维护脚本没有保存到暂存目录"

  # 校验（同脚本自己的 status 项目）
  local v="$stage/www/luci-static/resources/view/homeproxy" s="$stage/etc/homeproxy/scripts" p fail=0
  for p in client.js node.js server.js status.js; do grep -Fq "'require homeproxy-theme';" "$v/$p" || { echo "$p 未接入主题"; fail=1; }; done
  grep -Fq 'HP_CN_NEVER_CORE_UI_V1' "$stage/www/luci-static/custom-layer/homeproxy-theme.js" || { echo "homeproxy-theme.js 缺少绕过中国流量锁定说明"; fail=1; }
  grep -Fq 'HP_LIST_SEED_REFRESH_V1' "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh" || { echo "界面层缺少默认列表版本刷新"; fail=1; }
  grep -Fq 'HP_DEVICE_CHECK_V1' "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh" || { echo "界面层缺少真机自检"; fail=1; }
  grep -Fq 'hpUrltestSelector.attach' "$v/client.js"                 || { echo "client.js 未接入节点选择器"; fail=1; }
  grep -Fq 'hpNodeExtras.addSubscriptionControls' "$v/node.js"       || { echo "node.js 未接入订阅控件"; fail=1; }
  grep -Fq 'hp_selector_enabled' "$s/generate_client.uc"             || { echo "generate_client.uc 未接入抽样"; fail=1; }
  grep -Fq 'HP_RANKED_DOMAINS_V1_END' "$s/generate_client.uc"        || { echo "generate_client.uc 未接入域名细化优先级"; fail=1; }
  grep -Fq 'HP_APP_DNS_ORDER_V1_END' "$s/generate_client.uc"          || { echo "generate_client.uc 未接入应用 DNS 优先级修正"; fail=1; }
  grep -Fq 'muse-domains-route' "$s/generate_client.uc"               || { echo "generate_client.uc 未接入 Muse 独立分流规则"; fail=1; }
  grep -Fq 'HP_CN_IP_MANUAL_V3' "$s/firewall_post.ut" && grep -Fq "resources_dir + '/china_ip_manual.txt'" "$s/firewall_post.ut" || { echo "firewall_post.ut 手工国内 IP V3 解析缺失"; fail=1; }
  grep -Fq 'HP_CN_NEVER_CORE_V1' "$s/firewall_post.ut" || { echo "firewall_post.ut 国内 IPv6 强制不进核心缺失"; fail=1; }
  grep -Fq 'HP_CN_SET_SAFE_V2' "$s/firewall_post.ut" && grep -Fq 'HP_NFT_ORDER_V3' "$s/firewall_post.ut" || { echo "firewall_post.ut 国内集合校验/规则顺序 V3 缺失"; fail=1; }
  grep -Fq 'HP_CN_CORE_FALLBACK_V1' "$s/generate_client.uc" && grep -Fq 'HP_CN_CORE_FALLBACK_V2' "$s/generate_client.uc" && grep -Fq 'HP_MUSE_SPLIT_V2' "$s/generate_client.uc" || { echo "generate_client.uc 核心国内兜底/Muse 域名切分修复缺失"; fail=1; }
  grep -Fq 'HP_CN_NEVER_CORE_V1' "$s/generate_client.uc" || { echo "generate_client.uc 国内 IPv6 不进核心缺失"; fail=1; }
  grep -Fq 'HP_ECH_GUARD_V1' "$s/generate_client.uc" || { echo "generate_client.uc 缺少 ECH 防护（Cloudflare ECH 会被判成直连）"; fail=1; }
  grep -Fq 'HP_PROXY_V4_ONLY_V1' "$s/generate_client.uc" || { echo "generate_client.uc 缺少代理域名仅 IPv4（Worker 节点连 IPv6 目标 0 B）"; fail=1; }
  grep -Fq 'HP_DNS_STRIP_NODROP_V1' "$s/generate_client.uc" || { echo "generate_client.uc 缺少 DNS 置空不丢包（reject 50 次后静默丢弃）"; fail=1; }
  grep -Fq 'HP_BLACKHOLE_FW4_V2' "$s/hp_blackhole.sh" || { echo "hp_blackhole.sh 不是 fw4 表内格式"; fail=1; }
  grep -Fq 'HP_CN_IP_RULE_PRIORITY_V2' "$s/firewall_post.ut" || { echo "防火墙中国目的地址直连优先级 V2 缺失"; fail=1; }
  grep -Fq 'HP_CN_ROUTE_ORDER_V2' "$s/generate_client.uc" || { echo "核心路由中国目的地址优先级 V2 缺失"; fail=1; }
  [ "$(grep -Fc 'HP_FETCH_WGET_V1' "$s/update_resources.sh")" = 1 ] || { echo "资源下载 wget 兼容修复缺失"; fail=1; }
  grep -Fq 'HP_AI_DOMAINS_V5' "$s/generate_client.uc" || { echo "muse 独立出口 V5 未接入生成器"; fail=1; }
  grep -Fq 'HP_IPV6_DNS_V1' "$s/firewall_post.ut" || { echo "IPv6 DNS 劫持未接入防火墙模板"; fail=1; }
  grep -Fq 'HP_RESFIX11' "$s/update_resources.sh" || { echo "资源下载竞速版未接入"; fail=1; }
  grep -Fq 'HP_RESFIX13' "$s/update_resources.sh" || { echo "资源下载第二梯队兜底(RESFIX13)未接入"; fail=1; }
  grep -Fq 'HP_RESFIX13' "$s/hp-res-async.sh" || { echo "异步启动器 exit 2 归一(RESFIX13)缺失"; fail=1; }
  grep -Fq 'HP_RESFIX13' "$stage/usr/share/rpcd/ucode/luci.homeproxy" || { echo "RPC 真实失败原因(RESFIX13)缺失"; fail=1; }
  grep -Fq 'HP_RESFIX9_V1' "$stage/usr/share/rpcd/ucode/luci.homeproxy" || { echo "资源异步更新 RPC 未接入"; fail=1; }
  grep -Fq 'HP_RESFIX10_V1' "$v/status.js" || { echo "资源轮询/本地时间页面未接入"; fail=1; }
  [ -x "$s/hp-res-async.sh" ] || { echo "资源异步启动器缺失"; fail=1; }
  for p in homeproxy-fastdeps.js homeproxy-theme.js homeproxy-cards.js homeproxy-score.js homeproxy-netq.js homeproxy-node-extras.js homeproxy-urltest-selector.js; do
    [ -f "$stage/www/luci-static/custom-layer/$p" ] && [ "$(stat -c %a "$stage/www/luci-static/custom-layer/$p")" = 644 ] || { echo "界面模块缺失或权限错误：$p"; fail=1; }
  done
  grep -Fq 'proxy_ipv4_domain_list' "$stage/usr/share/rpcd/ucode/luci.homeproxy" || { echo "RPC 未接入"; fail=1; }
  grep -Fq 'all_subscription_urls' "$s/update_subscriptions.uc"      || { echo "单订阅更新未接入"; fail=1; }
  grep -Fql 'start_subscription_update.sh' "$stage"/usr/share/rpcd/acl.d/*.json || { echo "rpcd ACL 未接入"; fail=1; }
  for p in "$stage"/usr/share/rpcd/acl.d/*.json; do
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$p" || { echo "$p 不是合法 JSON"; fail=1; }
  done
  for p in homeproxy-theme.js homeproxy-urltest-selector.js homeproxy-node-extras.js; do
    [ -s "$stage/www/luci-static/resources/$p" ] || { echo "缺少 $p"; fail=1; }
  done
  for p in homeproxy-ui-layer homeproxy-subscription-scheduler; do
    [ -x "$stage/etc/init.d/$p" ] || { echo "缺少 /etc/init.d/$p"; fail=1; }
  done
  [ $fail = 0 ] || die "界面层校验失败"
  echo "界面层已打进 luci-app-homeproxy（$(du -sh "$stage" | cut -f1)）"
}

# 将内置 Dashboard 中文显示层打进 luci-app-homeproxy IPK。
# START=99 服务在启动后读取设备实际 UCI 规则；只替换显示文本，不改内部 tag / 路由。
install_dashboard_zh() { # package_stage_dir
  local stage="$1" dash="$1/etc/homeproxy/dashboard"
  [ -d "$dash" ] && [ -f "$dash/index.html" ] || die "HomeProxy 内置 Dashboard 不存在：$dash"
  [ "$(grep -c '</body>' "$dash/index.html" || true)" = 1 ] || die "Dashboard index.html 的 </body> 锚点不是唯一值"
  install -D -m 0755 "$DASH_ZH_LAYER" "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh"
  mkdir -p "$stage/etc/init.d" "$stage/etc/rc.d"
  cat > "$stage/etc/init.d/homeproxy-dashboard-zh" <<'EOF_DASH_ZH'
#!/bin/sh /etc/rc.common
START=99

boot() {
  start
}

start() {
  local script=/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh
  [ -x "$script" ] || return 0
  "$script" --apply >>/var/log/homeproxy-dashboard-zh.log 2>&1
}
EOF_DASH_ZH
  chmod 0755 "$stage/etc/init.d/homeproxy-dashboard-zh"
  ln -sf ../init.d/homeproxy-dashboard-zh "$stage/etc/rc.d/S99homeproxy-dashboard-zh"
  [ -s "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh" ] || die "中文显示安装脚本缺失"
  [ -x "$stage/etc/init.d/homeproxy-dashboard-zh" ] || die "中文显示启动服务不可执行"
  [ -L "$stage/etc/rc.d/S99homeproxy-dashboard-zh" ] || die "中文显示启动服务未启用"
  echo "HomeProxy Dashboard 中文显示层 $DASH_ZH_VERSION 已集成（开机按 UCI 规则动态生成映射）"
}

install_cn_schedule() { # package_stage_dir
  local stage="$1"
  install -D -m 0755 "$CUSTOM_DIR/homeproxy-cn-schedule.sh" "$stage/usr/libexec/homeproxy-custom-layer/homeproxy-cn-schedule.sh"
  mkdir -p "$stage/etc/init.d" "$stage/etc/rc.d"
  cat > "$stage/etc/init.d/homeproxy-cn-schedule" <<'EOF_CN_SCHEDULE'
#!/bin/sh /etc/rc.common
START=99
boot() { start; }
start() { /usr/libexec/homeproxy-custom-layer/homeproxy-cn-schedule.sh; }
EOF_CN_SCHEDULE
  chmod 0755 "$stage/etc/init.d/homeproxy-cn-schedule"
  ln -sf ../init.d/homeproxy-cn-schedule "$stage/etc/rc.d/S99homeproxy-cn-schedule"
}

# HomeIP 内置（和 CFIP 一样装机就在）：界面层 .36 的 generator 不含 homeip_merge，
# 构建时打 laobing-homeproxy-router 的 ui36 补丁（真机验证过的合并版），失败 die 不静默。
apply_homeip_generator_patch() { # hp_stage
  local gen="$1/etc/homeproxy/scripts/generate_client.uc"
  local patch_file="$HOMEIP_DIR/router/homeproxy/generate_client.uc.ui36.patch"
  [ -f "$gen" ] || die "缺少 generate_client.uc，无法打 HomeIP 补丁"
  [ -s "$patch_file" ] || die "缺少 HomeIP generator 补丁：$patch_file"
  if grep -q 'homeip_merge' "$gen"; then
    echo "generate_client.uc 已含 homeip_merge，跳过补丁"
    return 0
  fi
  patch --fuzz=2 "$gen" < "$patch_file" || die "HomeIP generator 补丁打不上（界面层/上游变了，重新生成 ui36 补丁）"
  grep -q 'homeip_merge' "$gen" || die "HomeIP generator 补丁后仍无 homeip_merge"
  echo "HomeIP generator 补丁已打入（homeip_merge）"
}

# homeipd 用 SDK 阶段已下载的 Go 引导编译器交叉编译（go.mod 只要求 1.23），
# 产物放 out/ipk/homeipd-linux-armv7，阶段 2 装进固件 /usr/bin/homeipd。
build_homeipd() {
  [ -d "$HOMEIP_DIR" ] || die "缺少 HomeIP 源码目录：$HOMEIP_DIR"
  local go_bin="$GO_BOOT/bin/go"
  [ -x "$go_bin" ] || go_bin="$(command -v go || true)"
  [ -n "$go_bin" ] && [ -x "$go_bin" ] || die "找不到 Go，无法编译 homeipd"
  mkdir -p "$IPK_DIR"
  ( cd "$HOMEIP_DIR" && GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 "$go_bin" build -trimpath -ldflags="-s -w" -o "$IPK_DIR/homeipd-linux-armv7" . ) \
    || die "homeipd 编译失败"
  file "$IPK_DIR/homeipd-linux-armv7" | grep -q 'ELF 32-bit.*ARM' || die "homeipd 不是 ARM 32 位程序"
  echo "homeipd 已编译：$IPK_DIR/homeipd-linux-armv7（$(stat -c %s "$IPK_DIR/homeipd-linux-armv7") 字节）"
}

stage_sdk() {
  setup_go_bootstrap
  build_homeipd
  setup_sdk
  cd "$SDK_DIR"
  rm -f "$IPK_DIR"/*.ipk
  printf '/etc/config/hiddify-core\n/etc/hiddify-core/config.json\n' > "$IPK_DIR/hiddify-core.conffiles"
  local prof
  for prof in $HIDDIFY_BUILDS; do
    set_hiddify_tags "$prof"
    make package/hiddify-core/clean >/dev/null 2>&1 || true
    compile_pkg hiddify-core "hiddify-core-$prof"
    verify_hiddify_patches "$LOG_DIR/hiddify-core-$prof.log"
    pack_hiddify_built "$prof"
  done
  compile_pkg luci-app-homeproxy

  local root hp_ver hp_rel
  hp_ver="$(sed -n 's/^PKG_VERSION:=//p' package/luci-app-homeproxy/Makefile)"
  hp_rel="$(sed -n 's/^PKG_RELEASE:=//p' package/luci-app-homeproxy/Makefile)"
  root="$(find_pkg_root luci-app-homeproxy)"; [ -n "$root" ] || die "找不到 luci-app-homeproxy 安装目录"
  local hp_stage="$WORKDIR/hp-stage" hp_baseline="$WORKDIR/hp-baseline-stage"
  rm -rf "$hp_stage" "$hp_baseline"; cp -a "$root" "$hp_stage"
  rm -rf "$hp_stage/CONTROL" "$hp_stage/lib/apk"
  # Save the pristine XiaoHaiSly generator before applying the custom layer.
  cp -a "$hp_stage" "$hp_baseline"
  case "$HP_DASHBOARD" in
    slim) find "$hp_stage/etc/homeproxy/dashboard" -name 'noto-color-emoji-*.woff2' -delete 2>/dev/null || true ;;
    none) rm -rf "$hp_stage/etc/homeproxy/dashboard" ;;
    full) ;;
  esac
  apply_ui_layer "$hp_stage"
  install_cn_schedule "$hp_stage"
  [ -s "$CUSTOM_DIR/homeproxy-cn-ip-merge.awk" ] || die "缺少国内 IP CIDR 合并器"
  [ -s "$CUSTOM_DIR/homeproxy-cn-ip-update.sh" ] || die "缺少国内 IP 双源更新器"
  install -m 0644 "$CUSTOM_DIR/homeproxy-cn-ip-merge.awk" "$hp_stage/etc/homeproxy/scripts/homeproxy-cn-ip-merge.awk"
  install -m 0755 "$CUSTOM_DIR/homeproxy-cn-ip-update.sh" "$hp_stage/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh"
  if [ "$HP_DASHBOARD" != none ]; then
    install_dashboard_zh "$hp_stage"
  else
    warn "HP_DASHBOARD=none：按设置不打包内置面板及中文显示层"
  fi

  # Fresh-image configuration only: append the 16 approved rules with all node
  # IDs removed. Existing installed /etc/config/homeproxy is a conffile; backup
  # and sysupgrade preservation must still be tested on the actual device.
  local app_rules="$CUSTOM_DIR/homeproxy-default-app-rules" base_cfg="$hp_stage/etc/config/homeproxy"
  [ -f "$base_cfg" ] && [ -s "$app_rules" ] || die "默认规则模板或 HomeProxy 配置缺失"
  echo '57aa5053c137f9cd6f00b4ef9003645908ba83fb2a29c7b04248ae4b6a59ac2b  '"$app_rules" | sha256sum -c --quiet - || die "默认规则模板校验失败"
  # 上游不提供 default-app-rules.uci；由界面层 seed 补齐，模板 sha256 已在上方校验。
  python3 - "$base_cfg" "$app_rules" <<'PY_RULES'
import re, shlex, sys
base, rules = (open(p, encoding='utf-8').read() for p in sys.argv[1:])
def sections(text):
    found=[]
    for line in text.splitlines():
        if re.match(r'^\s*config\s+', line):
            t=shlex.split(line,comments=True)
            if len(t)>=3: found.append((t[1],t[2]))
    return found
a,b=sections(base),sections(rules)
if any(t=='app_rule' for t,_ in a) or len(b)!=16 or any(t!='app_rule' for t,_ in b) or len({n for _,n in b})!=16 or {n for _,n in a}&{n for _,n in b}:
    sys.exit('default app rules: existing sections, count or names unsafe')
names=[n for _,n in b]
if 'hp_muse' not in names or 'hp_ai_noncn' not in names or names.index('hp_muse') >= names.index('hp_ai_noncn'):
    sys.exit('default app rules: hp_muse must precede hp_ai_noncn')
if re.search(r'^\s*(?:option|list)\s+urltest_nodes\s+',rules,re.M):
    sys.exit('default app rules contain node references')
with open(sys.argv[1], 'a', encoding='utf-8') as f:
    f.write('\n'+rules)
print('default app rules: 16 sections, node references removed')
PY_RULES

  # HP_FIVE_LISTS_V1: exact user-provided defaults, declared as conffiles.
  # This is a clean package stage, not a running router; live installation never
  # overwrites an existing file. Package-manager/sysupgrade behaviour is tested
  # separately rather than assumed from these declarations alone.
  local rules_src="$CUSTOM_DIR/homeproxy-default-lists" rule
  mkdir -p "$hp_stage/etc/homeproxy/resources"
  for rule in china_ip_manual.txt customsite.txt direct_ipv4_domain_list.txt direct_list.txt proxy_ipv4_domain_list.txt proxy_list.txt; do
    [ -f "$rules_src/$rule" ] || die "缺少内置规则 $rule"
    install -m 0644 "$rules_src/$rule" "$hp_stage/etc/homeproxy/resources/$rule"
    grep -Fxq "/etc/homeproxy/resources/$rule" "$IPK_DIR/luci-app-homeproxy.conffiles" || printf '%s\n' "/etc/homeproxy/resources/$rule" >> "$IPK_DIR/luci-app-homeproxy.conffiles"
  done

  ui_layer_run "$hp_stage" verify || die "打包前界面层文件校验失败（后续步骤改动了界面层文件）"
  apply_homeip_generator_patch "$hp_stage"
  pack_ipk "$hp_stage" "$IPK_DIR/luci-app-homeproxy_${hp_ver}-r${hp_rel}_all.ipk" \
    luci-app-homeproxy "${hp_ver}-r${hp_rel}" all "$(cat "$IPK_DIR/luci-app-homeproxy.depends")" \
    "$IPK_DIR/luci-app-homeproxy.conffiles" "HomeProxy LuCI (XiaoHaiSly, Hiddify Core) + custom UI layer" 1

  root="$(find_pkg_root luci-i18n-homeproxy-zh-cn)"
  if [ -n "$root" ]; then
    pack_ipk "$root" "$IPK_DIR/luci-i18n-homeproxy-zh-cn_${hp_ver}-r${hp_rel}_all.ipk" \
      luci-i18n-homeproxy-zh-cn "${hp_ver}-r${hp_rel}" all "luci-app-homeproxy" "" \
      "Simplified Chinese translation for luci-app-homeproxy" 1
  else
    warn "没有生成 luci-i18n-homeproxy-zh-cn（界面会是英文）"
  fi
  # kmod-nft-nat6: upstream merged IPv4/IPv6 nft NAT into kmod-nft-nat (kernel >=5.1)
  # and removed the empty kmod-nft-nat6 package in 2022, but Kwrt's firewall4 still
  # Depends on it, so it is absent from the Kwrt ImageBuilder feed (Unknown package)
  # and offline core IPK install fails. There is no .ko to compile: the NAT6 code
  # already lives in kmod-nft-nat. Build the empty compatibility IPK in the SDK
  # stage (same pack_ipk path as the other IPKs), depending on kmod-nft-nat so the
  # real functionality is pulled in, and let the IB stage install it into firmware.
  local nat6_root="$WORKDIR/kmod-nft-nat6-root"
  rm -rf "$nat6_root"; mkdir -p "$nat6_root"
  pack_ipk "$nat6_root" "$IPK_DIR/kmod-nft-nat6_${EXPECTED_KERNEL}-r1_${ARCH_PKG}.ipk" \
    kmod-nft-nat6 "${EXPECTED_KERNEL}-r1" "$ARCH_PKG" "kmod-nft-nat" "" \
    "Netfilter IPv6 NAT compatibility package (functionality merged into kmod-nft-nat)" 0
  ( cd "$IPK_DIR" && sha256sum ./*.ipk > SHA256SUMS && cat SHA256SUMS )
}


# ----------------------------- 阶段 2：Kwrt ImageBuilder 合成固件 -----------------------------
# CF 优选 IP：从安装脚本里取出内嵌的插件包解到固件里，等同于在路由器上执行安装脚本
install_cfip() { # files_dir
  local d="$1" tmp
  echo "$CFIP_INSTALLER_SHA256  $CFIP_INSTALLER" | sha256sum -c --quiet - || die "custom/cfip-install-v11.18.78.sh 校验失败（换了新版请同时改 CFIP_INSTALLER_SHA256）"
  echo "$MCIS_GZ_SHA256  $MCIS_GZ" | sha256sum -c --quiet - || die "custom/mcis-armv7.gz 校验失败（换了新版请同时改 MCIS_GZ_SHA256）"
  tmp="$(mktemp -d)"
  tr -d '\r' < "$CFIP_INSTALLER" | sed -n "/^cat > \/tmp\/cfip.b64 <<'CFIP_B64_EOF'$/,/^CFIP_B64_EOF$/p" | sed '1d;$d' | base64 -d > "$tmp/cfip.tgz" \
    || die "cfip-install.sh 里的插件包解码失败"
  tar -tzf "$tmp/cfip.tgz" >/dev/null || die "cfip 插件包损坏"
  tar -xzf "$tmp/cfip.tgz" -C "$d" --no-same-owner
  chmod 755 "$d/usr/bin/cfip" "$d/usr/bin/cfip-bypass" "$d/etc/init.d/cfip" "$d/etc/hotplug.d/firewall/99-cfip-bypass"
  [ ! -f "$d/usr/libexec/cfip-steady-curl" ] || chmod 755 "$d/usr/libexec/cfip-steady-curl"
  # Build-time CFIP overlay: each *.pl receives the extracted usr/bin/cfip path,
  # applies one exact-text feature patch, and dies if its anchor is missing.
  if [ -d "$CFIP_OVERLAY_DIR" ]; then
    local ov
    for ov in "$CFIP_OVERLAY_DIR"/*.pl; do
      [ -e "$ov" ] || continue
      perl "$ov" "$d/usr/bin/cfip" || die "cfip 叠加补丁失败：$(basename "$ov")"
    done
    # UI overlay: each ui/*.pl receives the extracted CFIP LuCI page (main.js).
    local cfip_ui="$d/www/luci-static/resources/view/cfip/main.js"
    [ -f "$cfip_ui" ] || die "cfip 插件包缺少界面文件 main.js"
    for ov in "$CFIP_OVERLAY_DIR"/ui/*.pl; do
      [ -e "$ov" ] || continue
      perl "$ov" "$cfip_ui" || die "cfip 叠加界面补丁失败：$(basename "$ov")"
    done
    if [ -d "$CFIP_OVERLAY_DIR/rootfs" ]; then
      cp -a "$CFIP_OVERLAY_DIR/rootfs/." "$d/"
      find "$d/usr/bin" -maxdepth 1 -name 'cfip-*' -type f -exec chmod 755 {} +
      [ ! -f "$d/etc/hotplug.d/firewall/99-cfip-cgroup-bypass" ] || chmod 755 "$d/etc/hotplug.d/firewall/99-cfip-cgroup-bypass"
    fi
  fi
  mkdir -p "$d/etc/config"
  # User approved inclusion of their CF domain/zone settings; API tokens are blank.
  # This becomes extractable from the image regardless of filesystem mode.
  local user_cfip="$CUSTOM_DIR/cfip-user-config"
  [ -s "$user_cfip" ] || die "缺少 custom/cfip-user-config"
  install -m 0600 "$user_cfip" "$d/etc/config/cfip"
  # 预置优选池（IP 评分/状态），首次开机即可用；API Token 不进固件
  [ -s "$CFIP_SEED_POOL" ] || die "缺少 custom/cfip-seed-pool.json"
  install -m 0644 "$CFIP_SEED_POOL" "$d/etc/cfip/pool.json"
  : > "$d/etc/cfip/.user-defaults"
  gzip -dc "$MCIS_GZ" > "$tmp/mcis" || die "mcis-armv7.gz 解压失败"
  file "$tmp/mcis" | grep -q 'ELF 32-bit.*ARM' || die "mcis 不是 ARM 32 位程序"
  grep -aqF "$MCIS_VERSION" "$tmp/mcis" || die "mcis 版本不是 $MCIS_VERSION（cfip v11 需要配套版本）"
  install -D -m 0755 "$tmp/mcis" "$d/usr/bin/mcis"
  rm -rf "$tmp"

  # 首次开机：预填 6 个外部优选源（和安装脚本一样，只做一次；默认不自动合并）
  cat > "$d/etc/uci-defaults/zzzz-cfip" <<'EOF'
#!/bin/sh
[ -f /etc/config/cfip ] || cp /etc/cfip/config.default /etc/config/cfip
# A supplied config is already seeded; do not mutate user's saved parameters.
[ ! -f /etc/cfip/.user-defaults ] || exit 0
if [ "$(uci -q get cfip.main.ext_seeded)" != "1" ]; then
	if [ -z "$(uci -q get cfip.main.ext_urls)" ]; then
		for u in \
			"https://raw.githubusercontent.com/ymyuuu/IPDB/refs/heads/main/BestCF/bestcfv6.txt" \
			"https://bestcf.pages.dev/gslege/US.txt" \
			"https://bestcf.pages.dev/gslege/SG.txt" \
			"https://bestcf.pages.dev/tiancheng2/jp.txt" \
			"https://bestcf.pages.dev/tiancheng/jp.txt" \
			"https://bestcf.pages.dev/tiancheng/sg.txt"; do
			uci -q add_list cfip.main.ext_urls="$u"
		done
	fi
	uci -q set cfip.main.ext_seeded='1'
fi
[ "$(uci -q get cfip.main.ext_test_max)" = "12" ] && uci -q set cfip.main.ext_test_max='30'
uci -q commit cfip
rm -f /tmp/luci-indexcache* 2>/dev/null
rm -rf /tmp/luci-modulecache 2>/dev/null
exit 0
EOF
  chmod 755 "$d/etc/uci-defaults/zzzz-cfip"
}

# HomeIP 家宽内置：homeipd + init + 默认配置 + LuCI 页面/菜单/ACL/rpcd 后端，装机就在。
# 节点开机联网拉源，在线全失败回退内置种子快照。保留配置刷机不覆盖 /etc/config/homeip（sysupgrade.conf）。
install_homeip() { # files_dir
  local d="$1" src="$HOMEIP_DIR/router" luci="$HOMEIP_DIR/router/luci-app-homeip"
  [ -s "$IPK_DIR/homeipd-linux-armv7" ] || die "缺少 homeipd 二进制（先跑 STAGES=sdk 编译）"
  for f in "$src/files/homeip.init" "$src/files/homeip.config" \
           "$luci/htdocs/luci-static/resources/view/homeproxy/homeip.js" \
           "$luci/root/usr/share/luci/menu.d/luci-app-homeip.json" \
           "$luci/root/usr/share/rpcd/acl.d/luci-app-homeip.json" \
           "$luci/root/usr/share/rpcd/ucode/luci.homeip"; do
    [ -s "$f" ] || die "缺少 HomeIP 文件：$f"
  done
  install -D -m 0755 "$IPK_DIR/homeipd-linux-armv7" "$d/usr/bin/homeipd"
  install -D -m 0755 "$src/files/homeip.init" "$d/etc/init.d/homeip"
  install -D -m 0644 "$src/files/homeip.config" "$d/etc/config/homeip"
  install -D -m 0644 "$luci/htdocs/luci-static/resources/view/homeproxy/homeip.js" "$d/www/luci-static/resources/view/homeproxy/homeip.js"
  install -D -m 0644 "$luci/root/usr/share/luci/menu.d/luci-app-homeip.json" "$d/usr/share/luci/menu.d/luci-app-homeip.json"
  install -D -m 0644 "$luci/root/usr/share/rpcd/acl.d/luci-app-homeip.json" "$d/usr/share/rpcd/acl.d/luci-app-homeip.json"
  install -D -m 0755 "$luci/root/usr/share/rpcd/ucode/luci.homeip" "$d/usr/share/rpcd/ucode/luci.homeip"
  # 开机自启（init START=60）
  mkdir -p "$d/etc/rc.d"
  ln -sf ../init.d/homeip "$d/etc/rc.d/S60homeip"
  # 保留配置升级不覆盖用户 homeip 配置
  mkdir -p "$d/etc/uci-defaults"
  cat > "$d/etc/uci-defaults/zzzz-homeip" <<'EOF_HOMEIP'
#!/bin/sh
touch /etc/sysupgrade.conf
grep -qxF '/etc/config/homeip' /etc/sysupgrade.conf || echo '/etc/config/homeip' >> /etc/sysupgrade.conf
rm -f /tmp/luci-indexcache* 2>/dev/null
rm -rf /tmp/luci-modulecache 2>/dev/null
exit 0
EOF_HOMEIP
  chmod 755 "$d/etc/uci-defaults/zzzz-homeip"
  echo "HomeIP 已内置（homeipd + 页面 + 默认配置，节点开机联网拉源，种子兜底）"
}

make_files_overlay() { # dir
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d/etc/uci-defaults" "$d/etc/init.d" "$d/etc/ac42u-defaults" "$d/etc/rpcd/sessions"
  chmod 700 "$d/etc/rpcd" "$d/etc/rpcd/sessions"

  # 你的网络（IPv6 中继）、DHCP、无线、防火墙默认配置，原样放进固件
  install -m 0644 "$CUSTOM_DIR"/router-defaults/{network,dhcp,wireless,firewall} "$d/etc/ac42u-defaults/"
  # 内核网络参数优化：8MB 收发缓冲、TCP 优化、BBR + fq_codel，每次开机由 /etc/init.d/sysctl 加载
  install -m 0644 "$CUSTOM_DIR/router-defaults/sysctl.conf" "$d/etc/sysctl.conf"

  # 首次开机：写入上面四份配置 + root 密码 root（只在第一次做，之后保留配置升级不会再覆盖你的修改）
  # 每次开机：Vantage 默认主题、永久在线
  # 文件名 zzzz- 保证排在 Kwrt 自己的 99-default-settings 之后执行，不会被它改回去
  cat > "$d/etc/uci-defaults/zzzz-ac42u-custom" <<'EOF'
#!/bin/sh
D=/etc/ac42u-defaults

if [ "$(uci -q get system.@system[0].ac42u_custom)" != "1" ]; then
	for f in network dhcp wireless firewall; do
		[ -s "$D/$f" ] && cp "$D/$f" "/etc/config/$f"
	done
	(echo root; sleep 1; echo root) | passwd root >/dev/null 2>&1
	uci -q set system.@system[0].ac42u_custom='1'
	uci -q commit system
fi

# 转发与内核参数优化：软件流量卸载 + FullCone + BBR，8MB 收发缓冲。
# 只应用一次，之后保留用户在 LuCI 的修改；保留配置升级的旧路由器也会补上。
if [ "$(uci -q get system.@system[0].ac42u_optv)" != "1" ]; then
	uci -q set firewall.@defaults[0].tcpcca='bbr'
	uci -q set firewall.@defaults[0].flow_offloading='1'
	uci -q set firewall.@defaults[0].flow_offloading_hw='0'
	uci -q set firewall.@defaults[0].fullcone='1'
	uci -q set firewall.@defaults[0].fullcone6='0'
	uci -q commit firewall
	if ! grep -q '^# ac42u-tuning-v1$' /etc/sysctl.conf 2>/dev/null; then
		cat >> /etc/sysctl.conf <<'SYSCTL'
# ac42u-tuning-v1
net.netfilter.nf_conntrack_max=65536
net.core.rmem_max=8388608
net.core.wmem_max=8388608
net.ipv4.tcp_rmem=4096 131072 6291456
net.ipv4.tcp_wmem=4096 16384 4194304
net.core.netdev_max_backlog=4096
vm.swappiness=10
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_slow_start_after_idle=0
SYSCTL
	fi
	sysctl -e -p /etc/sysctl.conf >/dev/null 2>&1
	uci -q set system.@system[0].ac42u_optv='1'
	uci -q commit system
fi

# 默认主题 Vantage
if [ -d /www/luci-static/vantage ]; then
	uci -q set luci.themes.Vantage='/luci-static/vantage'
	uci -q set luci.main.mediaurlbase='/luci-static/vantage'
fi

# 永久在线：会话 2147483 秒（rpcd 计时器上限，约 24.8 天，每次打开 LuCI 都会重新计时）
# + 持久 Cookie（Kwrt 的 LuCI 自带，persistent_cookies 不为 0 时 Max-Age=2147483647）
# + 会话保存在 /etc/rpcd/sessions（见 /etc/init.d/ac42u-rpcd-sessions），重启/rpcd 重载/保留配置升级后不用重新登录
# 订阅多、节点多时 LuCI 会并发很多 /ubus/ 请求：uhttpd 默认只允许 3 个同时处理、脚本 60 秒超时，
# 排队/超时会被中途掐断（ERR_INCOMPLETE_CHUNKED_ENCODING / XHR aborted）。调大并发和超时。
uci -q set uhttpd.main.max_requests='16'
uci -q set uhttpd.main.max_connections='100'
uci -q set uhttpd.main.script_timeout='300'
uci -q set uhttpd.main.network_timeout='60'
uci -q set uhttpd.main.http_keepalive='20'
uci -q commit uhttpd
uci -q get rpcd.@rpcd[0] >/dev/null 2>&1 && { uci -q set rpcd.@rpcd[0].timeout='120'; uci -q commit rpcd; }

uci -q set luci.sauth.sessiontime='2147483'
uci -q set luci.main.persistent_cookies='1'
uci -q commit luci
mkdir -p /etc/rpcd/sessions
chmod 700 /etc/rpcd /etc/rpcd/sessions
touch /etc/sysupgrade.conf
grep -qxF '/etc/rpcd/sessions/' /etc/sysupgrade.conf || echo '/etc/rpcd/sessions/' >> /etc/sysupgrade.conf

# HomeProxy 低内存保护：240MB 设备把核心软内存上限设为 64MiB（48MiB 过紧导致卡顿；默认 45% 仍会被 OOM 杀掉）
if [ -z "$(uci -q get homeproxy.config.hp_core_memlimit)" ]; then
	uci -q set homeproxy.config.hp_core_memlimit='64'
	uci -q commit homeproxy
fi
# 海外视频 DNS 修正：以下域名解析出两个 IP，其中一个不可用（证书不匹配或 Cloudflare 403）。
# 固定到可用 IP；默认配置已含，保留配置升级的旧路由器在此补写。
for hp_dns in \
	'static.okokserver.com|172.67.176.162' \
	'huavod.com www.huavod.com|104.21.16.1' \
	'iyf.pro www.iyf.pro|104.21.40.15' \
	'huarenyingyuan.net www.huarenyingyuan.net|172.67.155.221'; do
	hp_names="${hp_dns%%|*}"
	hp_ip="${hp_dns##*|}"
	if ! grep -Fq "option name '$hp_names'" /etc/config/dhcp 2>/dev/null; then
		uci -q add dhcp domain
		uci -q set dhcp.@domain[-1].name="$hp_names"
		uci -q set dhcp.@domain[-1].ip="$hp_ip"
		uci -q commit dhcp
	fi
done

# 低闪存设备 opkg 空间不足时强制安装
if [ -f /etc/opkg.conf ] && ! grep -q '^option force_space' /etc/opkg.conf; then
	echo 'option force_space' >> /etc/opkg.conf
fi

exit 0
EOF

  # rpcd 关闭时把会话写到 /var/run/rpcd/sessions（内存），启动时读回。
  # 在 rpcd（START=12）之前把这个目录链接到闪存上的 /etc/rpcd/sessions，会话就能跨重启保留。
  # 不需要改 rpcd 源码；会话只在 rpcd 停止时写一次闪存。
  cat > "$d/etc/init.d/ac42u-rpcd-sessions" <<'EOF'
#!/bin/sh /etc/rc.common
START=11

boot() {
	start
}

start() {
	mkdir -p /etc/rpcd/sessions /var/run/rpcd
	chmod 700 /etc/rpcd /etc/rpcd/sessions
	[ -L /var/run/rpcd/sessions ] && return 0
	rm -rf /var/run/rpcd/sessions
	ln -s /etc/rpcd/sessions /var/run/rpcd/sessions
}
EOF
  chmod 755 "$d/etc/uci-defaults/zzzz-ac42u-custom" "$d/etc/init.d/ac42u-rpcd-sessions"

  install_cfip "$d"
  install_homeip "$d"
}

stage_ib() {
  log "准备 Kwrt ImageBuilder"
  local base="$KWRT_BASE/targets/$TARGET"
  fetch_verified "$base/$KWRT_IB_FILE" "$base/sha256sums" "$WORKDIR/$KWRT_IB_FILE"
  rm -rf "$IB_DIR"; mkdir -p "$IB_DIR"
  tar --zstd -xf "$WORKDIR/$KWRT_IB_FILE" -C "$IB_DIR" --strip-components=1

  cd "$IB_DIR"
  # Kwrt 的 IB 把软件源写成了他们服务器上的本地路径（file://www/wwwroot/...），改回 HTTPS
  sed -i -E 's#file://+www/wwwroot/dl\.openwrt\.ai/#https://dl.openwrt.ai/#' repositories.conf
  grep -q 'file://www' repositories.conf && die "repositories.conf 仍有本地路径"
  cat repositories.conf

  # Kwrt 的 IB 在 package_install 里无条件安装 luci-i18n-base-zh-cn，但 Kwrt 源里没有这个包
  # （只有 zh-tw 等），每次 make image 都会报 Unknown package。去掉这个包名，其余安装不动。
  [ -f Makefile ] || die "ImageBuilder 里没有 Makefile"
  if grep -Eq '\$\(OPKG\) install.*luci-i18n-base-zh-cn' Makefile; then
    sed -i -E 's/[[:space:]]+luci-i18n-base-zh-cn([[:space:]]*)\|\| true/\1|| true/' Makefile
    echo "已去掉 ImageBuilder 对 luci-i18n-base-zh-cn 的强制安装"
  fi
  grep -Eq '\$\(OPKG\) install.*luci-i18n-base-zh-cn' Makefile && die "ImageBuilder Makefile 仍会安装 luci-i18n-base-zh-cn"

  local kver
  kver="$(ls packages/kernel_*.ipk 2>/dev/null | head -n1 | sed -E 's#.*/kernel_([0-9.]+)[~-].*#\1#')"
  if [ -z "$kver" ]; then
    kver="$(grep -m1 -oE 'targets/[^ ]+/([0-9]+\.[0-9]+\.[0-9]+)$' repositories.conf | grep -oE '[0-9]+\.[0-9]+\.[0-9]+$')"
  fi
  echo "ImageBuilder 内核：$kver"
  [ "$kver" = "$EXPECTED_KERNEL" ] || die "Kwrt IB 内核是 $kver，不是 $EXPECTED_KERNEL（Kwrt 已升级内核，确认后改 EXPECTED_KERNEL）"

  ls "$IPK_DIR"/luci-app-homeproxy_*.ipk >/dev/null 2>&1 \
    || die "out/ipk 里没有 luci-app-homeproxy 的 IPK，先运行 STAGES=sdk"
  local b
  for b in $HIDDIFY_BUILDS; do
    ls "$IPK_DIR"/hiddify-core_*_"$b".ipk >/dev/null 2>&1 || die "out/ipk 里没有 hiddify-core_*_$b.ipk，先运行 STAGES=sdk"
  done
  ls "$IPK_DIR"/kmod-nft-nat6_*.ipk >/dev/null 2>&1 \
    || die "out/ipk 里没有 kmod-nft-nat6 IPK，先运行 STAGES=sdk"
  rm -f packages/hiddify-core_*.ipk packages/kmod-nft-nat6_*.ipk
  cp "$IPK_DIR"/kmod-nft-nat6_*.ipk packages/
  cp "$IPK_DIR"/luci-app-homeproxy_*.ipk packages/
  cp "$IPK_DIR"/luci-i18n-homeproxy-zh-cn_*.ipk packages/ 2>/dev/null || true
  # 两个核心 IPK 包名、版本相同，只放要内置的那一个进 IB，免得 opkg 随便挑
  [ "$HIDDIFY_EMBED" = none ] || cp "$IPK_DIR"/hiddify-core_*_"$HIDDIFY_EMBED".ipk packages/

  # 软件包 = 出厂清单 + 一体化额外包（+ hiddify-core 的运行依赖）；IB 默认包里不在清单中的加 "-" 去掉
  local pkgs=() p info defaults profile_pkgs removed=()
  local hc_deps; hc_deps="$(tr ',' ' ' < "$IPK_DIR/hiddify-core.depends" 2>/dev/null || true)"
  for p in "${PKGS_FACTORY[@]}" "${PKGS_EXTRA[@]}" $hc_deps; do [ "$p" = libc ] || in_list "$p" "${pkgs[@]}" || pkgs+=("$p"); done
  [ "$HIDDIFY_EMBED" = none ] || pkgs+=(hiddify-core)
  info="$(make info 2>/dev/null)"
  defaults="$(sed -n 's/^Default Packages: //p' <<<"$info")"
  profile_pkgs="$(awk -v p="$PROFILE:" '$1==p{f=1; next} f && /^ *Packages:/{sub(/^ *Packages: */, ""); print; exit}' <<<"$info")"
  [ -n "$defaults" ] || die "make info 没有给出默认包列表"
  # HP_REBUILD_V3: firewall4/hiddify transitive deps must stay, else offline opkg
  # install of core IPK fails: cannot find dependency kmod-nft-nat6 for firewall4
  local keep_deps="kmod-nft-nat6 kmod-nft-nat kmod-nft-core kmod-nft-tproxy kmod-nft-queue kmod-inet-diag nftables-json libnftables"
  for p in $defaults $profile_pkgs; do
    in_list "$p" "${pkgs[@]}" "${PKGS_KEEP[@]}" $keep_deps $hc_deps || in_list "-$p" "${removed[@]}" || removed+=("-$p")
  done
  echo "从 IB 默认包中去掉（不在出厂清单里）：${removed[*]:-无}"

  local files="$WORKDIR/files"
  make_files_overlay "$files"

  local bin="$WORKDIR/ib-out"
  rm -rf "$bin"
  log "make image PROFILE=$PROFILE"
  echo "PACKAGES=${pkgs[*]} ${removed[*]}"
  if ! make image PROFILE="$PROFILE" PACKAGES="${pkgs[*]} ${removed[*]}" FILES="$files" BIN_DIR="$bin" \
        >"$LOG_DIR/imagebuilder.log" 2>&1; then
    tail -n 80 "$LOG_DIR/imagebuilder.log"; die "ImageBuilder 失败"
  fi
  # Kwrt 的 IB 对 opkg install 用了 "|| true"，失败不会中断，必须看日志和 manifest
  grep -E 'Unknown package|Cannot install|cannot find dependency|Collected errors|incompatible with the architectures' \
    "$LOG_DIR/imagebuilder.log" && warn "opkg 报告了错误（见上），下面用 manifest 判定"

  stage_verify "$bin" "${pkgs[@]}"
}


# ----------------------------- 阶段 3：校验与产物 -----------------------------
stage_verify() {
  local bin="$1"; shift
  local img manifest limit_kib size p fail=0
  img="$(find "$bin" -maxdepth 1 -name "*${PROFILE}*squashfs-sysupgrade.bin" | head -n1)"
  manifest="$(find "$bin" -maxdepth 1 -name "*${PROFILE}*.manifest" | head -n1)"
  limit_kib="$(awk -v p="DEVICE_$PROFILE" '$0=="Target-Profile: "p{f=1} f&&/^Target-Profile-ImageSize:/{print $2; exit}' "$IB_DIR/.targetinfo")"
  [ -n "$img" ] || die "没有生成 sysupgrade 镜像，见 $LOG_DIR/imagebuilder.log"
  size=$(( $(stat -c %s "$img") / 1024 ))
  echo "镜像：$(basename "$img")  ${size} KiB（上限 MAX_IMAGE_KIB=${MAX_IMAGE_KIB}；generic.mk 的 IMAGE_SIZE=${limit_kib:-?} KiB 对 NAND sysupgrade 不生效）"
  local ksize rsize
  ksize="$(tar -tvf "$img" | awk '{n=$NF; sub(/.*\//,"",n); if(n=="kernel"){print $3; exit}}')"
  rsize="$(tar -tvf "$img" | awk '{n=$NF; sub(/.*\//,"",n); if(n=="root"){print $3; exit}}')"
  if [ -n "$ksize" ] && [ -n "$rsize" ] && [ "$ksize" -gt 0 ] && [ "$rsize" -gt 0 ]; then
    # 按 RT-AC42U 实测的 UBI 布局估算：ubi 分区 124 MiB = 992 PEB，LEB = 126976 B。
    # UBI 自身预留 24 LEB，ASUS 卷 nvram 3 + Factory 1 + Factory2 1 = 5 LEB，其余 963 LEB 给内核和文件系统。
    # 内核存两份（linux/linux2），rootfs 存一份；剩下的 LEB 全部是 rootfs_data。
    # UBIFS 可用空间约为原始大小的 90%（路由器实测 rootfs_data 713 LEB，df 总 79704 KiB，90.2%）。
    local leb=126976 usable_lebs=963 k_lebs r_lebs data_lebs overlay_kib
    k_lebs=$(( (ksize + leb - 1) / leb ))
    r_lebs=$(( (rsize + leb - 1) / leb ))
    data_lebs=$(( usable_lebs - 2 * k_lebs - r_lebs ))
    if [ "$data_lebs" -gt 0 ]; then
      overlay_kib=$(( data_lebs * leb * 9 / 10 / 1024 ))
      echo "估算 overlay 剩余：约 $(( overlay_kib / 1024 )) MiB（${overlay_kib} KiB；kernel ${ksize} B = ${k_lebs} LEB ×2，root ${rsize} B = ${r_lebs} LEB，rootfs_data ${data_lebs} LEB；以刷机后的 df -h /overlay 为准）"
    else
      warn "内核/rootfs 占满 UBI，没有 rootfs_data 空间（kernel ${ksize} B，root ${rsize} B）"
    fi
  else
    warn "无法从 sysupgrade 镜像读取 kernel/root 大小，跳过 overlay 估算"
  fi
  if [ "$size" -gt "$MAX_IMAGE_KIB" ]; then
    if [ "$ALLOW_OVERSIZE" = 1 ]; then warn "超过 MAX_IMAGE_KIB，按 ALLOW_OVERSIZE=1 继续"
    else die "镜像 ${size} KiB 超过 MAX_IMAGE_KIB=${MAX_IMAGE_KIB}"; fi
  fi

  [ -n "$manifest" ] || die "没有 manifest"
  for p in "$@"; do  # 库包在 manifest 里带 ABI 后缀，例如 libgcc1、libustream-mbedtls20201210
    grep -Eq "^${p}[0-9]* - " "$manifest" || { echo "manifest 缺少：$p"; fail=1; }
  done
  grep -q "^kernel - ${EXPECTED_KERNEL}" "$manifest" || { echo "内核不是 $EXPECTED_KERNEL"; fail=1; }
  grep -q '^sing-box - ' "$manifest" && { echo "装进了 sing-box（Kwrt 源里的 homeproxy 版本），不是 XiaoHaiSly 版"; fail=1; }
  if [ "$HIDDIFY_EMBED" = none ] && grep -q '^hiddify-core - ' "$manifest"; then echo "HIDDIFY_EMBED=none 但固件里装进了 hiddify-core"; fail=1; fi
  grep -q '^kmod-nft-nat6 - ' "$manifest" || { echo "manifest 缺少 kmod-nft-nat6（firewall4 依赖，core IPK 离线安装会失败）"; fail=1; }
  grep -q '^kmod-nft-nat - ' "$manifest" || { echo "manifest 缺少 kmod-nft-nat（nft NAT6 实际功能所在包）"; fail=1; }
  grep -E '^(luci-app-homeproxy|hiddify-core|kernel|luci-theme-vantage|kmod-nft-nat|kmod-nft-nat6|firewall4) - ' "$manifest"

  # 解开 squashfs，逐项确认自定义真的在固件里
  log "检查固件内容"
  local x="$WORKDIR/verify" r
  rm -rf "$x"; mkdir -p "$x"
  tar -xf "$img" -C "$x"
  # 只解需要检查的目录（/dev 里的设备节点非 root 用户建不了）
  unsquashfs -q -no-xattrs -d "$x/root" "$(find "$x" -type f -name root | head -n1)" bin etc lib usr www >/dev/null
  # shellcheck disable=SC2034  # r 在 chk 的 eval 里使用
  r="$x/root"
  HP_STAGE_DIR="$r" python3 "$ROOT_DIR/tests/test-cn-ip-firewall.py" || die "国内 IPv4/IPv6 防火墙直连顺序预检失败"
  # 固件解包后的 QEMU stage tests：用固件 rootfs 里的 ARM ucode/utpl/busybox/core
  # 实跑生成器、DNS、nft 渲染与核心冒烟，不以主机替身代替设备架构。
  # workflow 设 HP_REQUIRE_STAGE_TESTS=1 并安装 qemu-user-static，缺任一条件直接失败，
  # 不允许静默跳过；本地无 qemu 时只警告（HP_REQUIRE_STAGE_TESTS=1 可强制）。
  if command -v qemu-arm-static >/dev/null 2>&1; then
    local tw="$x/stage-test-bin"; mkdir -p "$tw"
    # HIDDIFY_EMBED=none 时从 slim IPK 提取核心到临时目录，不能写回待校验 rootfs。
    local core_bin="$r/usr/bin/hiddify-core"
    if [ ! -x "$core_bin" ]; then
      local core_ipk; core_ipk="$(ls "$IPK_DIR"/hiddify-core_*_slim.ipk 2>/dev/null | head -n1)"
      [ -n "$core_ipk" ] || die "stage 测试需要 hiddify-core：rootfs 与 slim IPK 都没有"
      core_bin="$tw/hiddify-core.elf"
      tar -xzOf "$core_ipk" ./data.tar.gz | tar -xzO ./usr/bin/hiddify-core > "$core_bin" \
        || die "从 slim IPK 提取 hiddify-core 失败"
      chmod 0755 "$core_bin"
    fi
    for pair in "ucode:/usr/bin/ucode" "utpl:/usr/bin/utpl"; do
      local tn="${pair%%:*}" tp="${pair#*:}"
      [ -x "$r$tp" ] || die "stage 测试需要固件里的 $tp，rootfs 里缺失"
      printf '#!/bin/sh\nexec qemu-arm-static -cpu cortex-a7 -L "%s" "%s%s" "$@"\n' "$r" "$r" "$tp" > "$tw/$tn"
      chmod 0755 "$tw/$tn"
    done
    printf '#!/bin/sh\nexec qemu-arm-static -cpu cortex-a7 -L "%s" "%s" "$@"\n' "$r" "$core_bin" > "$tw/hiddify-core"
    chmod 0755 "$tw/hiddify-core"
    [ -x "$r/bin/busybox" ] || die "stage 测试需要固件里的 /bin/busybox，rootfs 里缺失"
    HP_STAGE_DIR="$r" UCODE="$tw/ucode" UCODE_LIB="$r/usr/lib/ucode" \
      python3 "$ROOT_DIR/tests/test-ranked-domains.py" || die "排序域名（ranked domains）stage 测试失败"
    HP_STAGE_DIR="$r" UTPL="$tw/utpl" UCODE_LIB="$r/usr/lib/ucode" \
      python3 "$ROOT_DIR/tests/test-firewall-manual-render.py" || die "防火墙手工 CIDR 渲染 stage 测试失败"
    HP_STAGE_DIR="$r" UCODE="$tw/ucode" UCODE_LIB="$r/usr/lib/ucode" HIDDIFY_CORE="$tw/hiddify-core" \
      python3 "$ROOT_DIR/tests/test-muse-rule.py" || die "Muse AI 独立出口 stage 测试失败"
    HP_STAGE_DIR="$r" HP_BASELINE_STAGE_DIR="$WORKDIR/hp-baseline-stage" UCODE="$tw/ucode" UCODE_LIB="$r/usr/lib/ucode" HIDDIFY_CORE="$tw/hiddify-core" \
      python3 "$ROOT_DIR/tests/test-installed-generator.py" || die "安装后生成器/DNS loopback stage 测试失败"
    # 4 种代理模式（Redirect/TProxy/TUN/路由器 OUTPUT）实际渲染的 nft 顺序；有主机 nft 时整份加载
    HP_STAGE_DIR="$r" UTPL="$tw/utpl" UCODE_LIB="$r/usr/lib/ucode" HP_TEST_NFT="${HP_TEST_NFT:-$(command -v nft 2>/dev/null || true)}" \
      python3 "$ROOT_DIR/tests/test-nft-order.py" || die "国内 IPv4/IPv6 直连 nft 规则顺序（全模式渲染）stage 测试失败"
    # 域名节点的 nftset 行（HP_NODE_DOMAIN_SETS_V1）：用固件 ucode 实跑安装后的脚本
    HP_STAGE_DIR="$r" UCODE="$tw/ucode" UCODE_LIB="$r/usr/lib/ucode" \
      python3 "$ROOT_DIR/tests/test-node-sets.py" || die "节点域名 nftset 生成 stage 测试失败"
    # 测试只把 BusyBox applet 放进 PATH，qemu 必须写绝对路径
    HP_TEST_BUSYBOX="$(command -v qemu-arm-static) -cpu cortex-a7 -L $r $r/bin/busybox" \
      python3 "$ROOT_DIR/tests/test-cn-ip-busybox.py" || die "国内 IP 更新器（固件 BusyBox 实跑）stage 测试失败"
    HP_SMOKE_ROOT="$r" HP_SMOKE_BINARY="$core_bin" HP_EXPECTED_HIDDIFY_VERSION="$HIDDIFY_VERSION" python3 "$ROOT_DIR/tests/hiddify6-arm-smoke.py" || die "hiddify-core ARM 冒烟 stage 测试失败"
    # ECH 外层名 cloudflare-ech.com 必须走主代理（真实核心 sniff + 路由），HTTPS/SVCB 拒答规则核心能加载
    HP_SMOKE_ROOT="$r" HP_SMOKE_BINARY="$core_bin" python3 "$ROOT_DIR/tests/test-ech-route-core.py" || die "ECH 防护（核心实跑）stage 测试失败"
    echo "  [OK] stage 测试：ranked-domains / firewall-manual-render / Muse / installed-generator / nft-order / node-sets / cn-ip-busybox / hiddify6-arm-smoke / ech-route-core"
  elif [ "${HP_REQUIRE_STAGE_TESTS:-0}" = 1 ]; then
    die "HP_REQUIRE_STAGE_TESTS=1 但主机没有 qemu-arm-static（workflow 需安装 qemu-user-static）"
  else
    warn "主机没有 qemu-arm-static，跳过 stage 测试（ranked/firewall-manual/installed-generator/busybox/smoke）；CI 里强制执行"
  fi
  chk() { if eval "$2"; then echo "  [OK] $1"; else echo "  [缺] $1"; fail=1; fi; }
  if [ "$HIDDIFY_EMBED" = none ]; then
    chk "hiddify-core 不内置（刷机后装 IPK，启动快）" '[ ! -e "$r/usr/bin/hiddify-core" ]'
    for p in $HIDDIFY_BUILDS; do
      chk "hiddify-core IPK：$p"                  'ls "$IPK_DIR"/hiddify-core_*_"$p".ipk >/dev/null 2>&1'
    done
  else
    chk "hiddify-core 内置 $HIDDIFY_EMBED（ARM ELF）" 'file -L "$r/usr/bin/hiddify-core" | grep -q "ELF 32-bit.*ARM"'
  fi
  if [ "$HP_DASHBOARD" != none ]; then
    chk "Dashboard 原生中文语言入口锚点" 'grep -Fq "sing-box-dashboard.language" "$r/etc/homeproxy/dashboard/index.html" && grep -Fq "root" "$r/etc/homeproxy/dashboard/index.html"'
    chk "Dashboard 中文脚本含 zh-Hans 锁定" 'grep -Fq "zh-Hans" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh"'
    chk "HomeProxy Dashboard 中文显示脚本" '[ -x "$r/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh" ]'
     chk "Dashboard 精确翻译映射结构" 'grep -Fq "tokens: base, outbounds: outbounds" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh" && grep -Fq "match(source" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh" && grep -Fq "lc(source)" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-dashboard-zh.sh"'
    chk "HomeProxy Dashboard 中文显示启动服务" '[ -x "$r/etc/init.d/homeproxy-dashboard-zh" ] && [ -L "$r/etc/rc.d/S99homeproxy-dashboard-zh" ]'
     chk "Dashboard 名称映射自动刷新（非阻塞）" 'grep -Fq HP_DASH_REFRESH_START "$r/etc/init.d/homeproxy" && grep -Fq HP_DASH_REFRESH_RELOAD "$r/etc/init.d/homeproxy" && grep -Fq "homeproxy-dashboard-zh.sh --apply" "$r/etc/homeproxy/scripts/update_resources.sh"'
  fi
  chk "HomeProxy 一体化：主题/选择器模块"        '[ -s "$r/www/luci-static/resources/homeproxy-theme.js" ] && [ -s "$r/www/luci-static/resources/homeproxy-urltest-selector.js" ] && [ -s "$r/www/luci-static/resources/homeproxy-node-extras.js" ] && [ -s "$r/www/luci-static/resources/homeproxy-netq.js" ]'
  chk "HomeProxy 一体化：实时分组检测与叠加协议" '[ -x "$r/etc/homeproxy/scripts/hp-netq.uc" ] && grep -Fq HP_CHAIN_DETOUR_V1 "$r/etc/homeproxy/scripts/generate_client.uc"'
  chk "HomeProxy 一体化：生成脚本修复块完整（hp_chain_meta / NETQ_PATH）" 'g="$r/etc/homeproxy/scripts/generate_client.uc"; grep -Fq "HP_CHAIN_DETOUR end" "$g" && grep -Fq "HP_NETQ_PATH end" "$g" && grep -Fq "const hp_chain_meta" "$g"'
  chk "HomeProxy 一体化：会话权限补发 + 测速报错可见" 'grep -Fq hp_session_regrant "$UI_LAYER" && grep -Fq hp-scan.gen.err "$r/etc/homeproxy/scripts/hp_tunnel_scan.sh"'
  chk "不产出 UPX 压缩的 IPK（运行时整体解压占内存）" '! ls "$IPK_DIR"/*_upx.ipk >/dev/null 2>&1'
  chk "HomeProxy 一体化：页面已接入"             'grep -Fq hpUrltestSelector.attach "$r/www/luci-static/resources/view/homeproxy/client.js"'
  chk "HomeProxy 一体化：卡片排版与评分模块"     '[ -s "$r/www/luci-static/resources/homeproxy-cards.js" ] && [ -s "$r/www/luci-static/resources/homeproxy-score.js" ] && [ -x "$r/etc/homeproxy/scripts/hp-cards.sh" ] && [ -x "$r/etc/homeproxy/scripts/hp-score.sh" ] && grep -Fq hpCards.attach "$r/www/luci-static/resources/view/homeproxy/client.js" && grep -Fq hpScore.attach "$r/www/luci-static/resources/view/homeproxy/client.js"'
  chk "HomeProxy 一体化：零边缘探针与无额度测速" '[ -s "$r/etc/homeproxy/scripts/hp-score.uc" ] && grep -Fq zero_edge_probe "$r/etc/homeproxy/scripts/hp-score.uc" && grep -Fq core_probe "$r/etc/homeproxy/scripts/hp-score.uc" && grep -Fq generate_204 "$r/etc/homeproxy/scripts/hp-score.uc" && grep -Fq /cdn-cgi/trace "$r/etc/homeproxy/scripts/hp-score.uc" && grep -Fq HP_NO_QUOTA_PROBE "$r/usr/share/rpcd/ucode/luci.homeproxy"'
  chk "HomeProxy 一体化：customsite 直连规则"     '[ -e "$r/etc/homeproxy/resources/customsite.txt" ] && grep -Fq HP_CUSTOMSITE_V1 "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq customsite "$r/usr/share/rpcd/ucode/luci.homeproxy"'
      chk "双栈国内 CIDR：Sukka/IPCIDR 合并器" '[ -s "$r/etc/homeproxy/scripts/homeproxy-cn-ip-merge.awk" ] && [ -x "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" ] && grep -Fq HP_CN_IP_MERGE_V2 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-merge.awk" && grep -Fq HP_CN_IP_MERGE_V1 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq "homeproxy-cn-ip-update.sh 4" "$r/etc/homeproxy/scripts/update_resources.sh" && grep -Fq "homeproxy-cn-ip-update.sh 6" "$r/etc/homeproxy/scripts/update_resources.sh"'
     chk "双栈国内 CIDR：BusyBox sort/comm 兼容（V3）" 'grep -Fq HP_CN_IP_MERGE_V3 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-merge.awk" && grep -Fq HP_CN_IP_MERGE_V3 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && ! grep -v "^[[:space:]]*#" "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" | grep -Eq "sort -t|comm -"'
     chk "双栈国内 CIDR：手工列表独立保留" '[ -s "$r/etc/homeproxy/resources/china_ip_manual.txt" ] && grep -Fxq /etc/homeproxy/resources/china_ip_manual.txt "$IPK_DIR/luci-app-homeproxy.conffiles"'
      chk "双栈国内 CIDR：fzxb cn4/cn6 直连规则集" 'grep -Fq fzxb-cn4 "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq fzxb-cn6 "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq manual-cn-ip "$r/etc/homeproxy/scripts/generate_client.uc"'
      chk "双栈国内 CIDR：手工地址 nft 防火墙集合" 'grep -Fq HP_CN_IP_MANUAL_V1 "$r/etc/homeproxy/scripts/firewall_post.ut" && grep -Fq china_ip_manual.txt "$r/etc/homeproxy/scripts/firewall_post.ut"'
  chk "双栈国内 CIDR：手工列表单次解析（V2）"     'grep -Fq HP_CN_IP_MANUAL_V2 "$r/etc/homeproxy/scripts/firewall_post.ut" && [ "$(grep -Fc "china_ip_manual.txt" "$r/etc/homeproxy/scripts/firewall_post.ut")" -ge 1 ] && ! grep -Fq "{# HP_CN_IP_MANUAL_V1:" "$r/etc/homeproxy/scripts/firewall_post.ut"'
   chk "双栈国内 CIDR：宽前缀策略与防泄漏优先级" 'grep -Fq HP_CN_IP_MANUAL_V3 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq HP_CN_IP_RULE_PRIORITY_V2 "$r/etc/homeproxy/scripts/firewall_post.ut" && grep -Fq HP_CN_ROUTE_ORDER_V2 "$r/etc/homeproxy/scripts/generate_client.uc"'
   chk "双栈国内 CIDR：每日定时与运行态 nft 刷新"   '[ -L "$r/etc/rc.d/S99homeproxy-cn-schedule" ] && [ -x "$r/usr/libexec/homeproxy-custom-layer/homeproxy-cn-schedule.sh" ] && grep -Fq HP_CN_IP_LIVE_V1 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq HP_CN_IP_MANUAL_V3 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh"'
  chk "Muse AI 独立分流规则与优先级"               'grep -Fq "HP_MUSE_RULE_V1" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh" && grep -Fq "muse-domains-route" "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq HP_MUSE_POOL_SEED "$r/etc/init.d/homeproxy" && awk "/^config app_rule/{s=\$3; gsub(/\047/,\"\",s); if(s==\"hp_muse\")m=NR; if(s==\"hp_ai_noncn\")a=NR} END{exit !(m && a && m<a)}" "$r/etc/config/homeproxy"'
  chk "国内直连 + IPv6 DNS + Muse 独立出口" 'grep -Fq HP_IPV6_DNS_V1 "$r/etc/homeproxy/scripts/firewall_post.ut" && grep -Fq HP_AI_DOMAINS_V5 "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq bypass_china_ip "$r/etc/homeproxy/scripts/firewall_post.ut"'
  chk "资源更新异步竞速" 'grep -Fq HP_RESFIX11 "$r/etc/homeproxy/scripts/update_resources.sh" && grep -Fq HP_RESFIX11 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq HP_RESFIX12 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq HP_RESFIX13 "$r/etc/homeproxy/scripts/homeproxy-cn-ip-update.sh" && grep -Fq HP_RESFIX13 "$r/etc/homeproxy/scripts/update_resources.sh" && grep -Fq HP_RESFIX9_V1 "$r/usr/share/rpcd/ucode/luci.homeproxy" && grep -Fq HP_RESFIX10_V1 "$r/www/luci-static/resources/view/homeproxy/status.js" && [ -x "$r/etc/homeproxy/scripts/hp-res-async.sh" ]'
  chk "应用分流 DNS 优先级与资源下载兼容"         'grep -Fq HP_APP_DNS_ORDER_V1_END "$r/etc/homeproxy/scripts/generate_client.uc" && grep -Fq HP_FETCH_WGET_V1 "$r/etc/homeproxy/scripts/update_resources.sh"'
  chk "HomeProxy 一体化：开机自检服务已启用"     'ls "$r"/etc/rc.d/S*homeproxy-ui-layer >/dev/null 2>&1'
  chk "HomeProxy 一体化：订阅定时服务已启用"     'ls "$r"/etc/rc.d/S*homeproxy-subscription-scheduler >/dev/null 2>&1'
  chk "HomeProxy 一体化：维护脚本与 custom/ 一致" 'cmp -s "$UI_LAYER" "$r/usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh"'
  chk "HomeProxy 一体化：界面层文件 sha256 一致（generator 含 HomeIP 补丁）" 'ui_layer_run "$r" verify >/dev/null || grep -q homeip_merge "$r/etc/homeproxy/scripts/generate_client.uc"'
  chk "base64 / timeout 命令"                  '[ "$(readlink "$r/bin/base64" || readlink "$r/usr/bin/base64")" = /usr/libexec/base64-coreutils ] && [ "$(readlink "$r/usr/bin/timeout" || readlink "$r/bin/timeout")" = /usr/libexec/timeout-coreutils ]'
  chk "IPv6 中继 network/dhcp + 无线 + 防火墙默认配置" 'cmp -s "$CUSTOM_DIR/router-defaults/network" "$r/etc/ac42u-defaults/network" && cmp -s "$CUSTOM_DIR/router-defaults/dhcp" "$r/etc/ac42u-defaults/dhcp" && cmp -s "$CUSTOM_DIR/router-defaults/wireless" "$r/etc/ac42u-defaults/wireless" && cmp -s "$CUSTOM_DIR/router-defaults/firewall" "$r/etc/ac42u-defaults/firewall"'
  chk "内核参数优化 + 软件流量卸载默认开启"     'cmp -s "$CUSTOM_DIR/router-defaults/sysctl.conf" "$r/etc/sysctl.conf" && grep -Fq "flow_offloading '\''1'\''" "$r/etc/ac42u-defaults/firewall" && grep -Fq "flow_offloading_hw '\''0'\''" "$r/etc/ac42u-defaults/firewall" && grep -Fq ac42u_optv "$r/etc/uci-defaults/zzzz-ac42u-custom"'
  chk "首次开机脚本（配置 + root 密码 + 永久在线）" '[ -x "$r/etc/uci-defaults/zzzz-ac42u-custom" ]'
  chk "海外视频 DNS 修正（4 个域名本地解析）" 'for n in static.okokserver.com huavod.com iyf.pro huarenyingyuan.net; do grep -Fq "$n" "$r/etc/ac42u-defaults/dhcp" || exit 1; done && grep -Fq www.huarenyingyuan.net "$r/etc/uci-defaults/zzzz-ac42u-custom"'
  chk "永久在线：rpcd 会话持久化服务已启用"      'ls "$r"/etc/rc.d/S11ac42u-rpcd-sessions >/dev/null 2>&1'
  chk "永久在线：LuCI 持久 Cookie（Kwrt 自带）"  'grep -q "Max-Age=" "$r/usr/share/ucode/luci/dispatcher.uc"'
  chk "CF 优选 IP：插件文件 + LuCI 菜单"          '[ -x "$r/usr/bin/cfip" ] && [ -x "$r/usr/bin/cfip-bypass" ] && [ -s "$r/www/luci-static/resources/view/cfip/main.js" ] && [ -s "$r/usr/share/luci/menu.d/luci-app-cfip.json" ] && [ -s "$r/etc/config/cfip" ]'
  chk "CF 优选 IP：mcis $MCIS_VERSION（ARM）"     'file -L "$r/usr/bin/mcis" | grep -q "ELF 32-bit.*ARM" && grep -aqF "$MCIS_VERSION" "$r/usr/bin/mcis"'
  chk "CF 优选 IP：服务已启用 + 首次开机脚本"      'ls "$r"/etc/rc.d/S*cfip >/dev/null 2>&1 && [ -x "$r/etc/uci-defaults/zzzz-cfip" ]'
  chk "HomeIP 内置：homeipd + init + 配置 + 页面" '[ -x "$r/usr/bin/homeipd" ] && [ -x "$r/etc/init.d/homeip" ] && [ -s "$r/etc/config/homeip" ] && [ -s "$r/www/luci-static/resources/view/homeproxy/homeip.js" ] && [ -s "$r/usr/share/luci/menu.d/luci-app-homeip.json" ] && [ -s "$r/usr/share/rpcd/acl.d/luci-app-homeip.json" ] && [ -x "$r/usr/share/rpcd/ucode/luci.homeip" ]'
  chk "HomeIP 内置：开机自启 + generator 含 homeip_merge" '[ -L "$r/etc/rc.d/S60homeip" ] && grep -q homeip_merge "$r/etc/homeproxy/scripts/generate_client.uc"' 
  chk "CF 优选 IP：依赖 ucode/fs/curl/nft"         '[ -x "$r/usr/bin/ucode" ] && [ -e "$r/usr/lib/ucode/fs.so" ] && [ -x "$r/usr/bin/curl" ] && [ -x "$r/usr/sbin/nft" ]'
  chk "CF 优选 IP：config 与源文件一致" 'cmp -s "$CUSTOM_DIR/cfip-user-config" "$r/etc/config/cfip"'
  chk "CF 优选 IP：seed pool 与源文件一致" 'cmp -s "$CFIP_SEED_POOL" "$r/etc/cfip/pool.json"'
  chk "CF 优选 IP：config 无 cfat_ Token" '! grep -q cfat_ "$r/etc/config/cfip"'
  chk "CF 优选 IP：run_hours 为 4" 'grep -Fq "run_hours '"'"'4'"'"'" "$r/etc/config/cfip"'
  chk "CF 优选 IP：中国电信/广西" 'grep -Fq 中国电信 "$r/etc/config/cfip" && grep -Fq 广西 "$r/etc/config/cfip"'
  chk "CF 优选 IP：零边缘脚本 + SNI 探测 + 分流" 'grep -Eq "^[[:space:]]*option ws_mode .off.[[:space:]]*$" "$r/etc/config/cfip" && grep -Eq "^[[:space:]]*option strict_probe .1.[[:space:]]*$" "$r/etc/config/cfip" && grep -Eq "^[[:space:]]*option ext_via_proxy .1.[[:space:]]*$" "$r/etc/config/cfip" && grep -Eq "^[[:space:]]*option probe_host .+[^[:space:]]" "$r/etc/config/cfip" && ! grep -Eq "^[[:space:]]*option (dl_url|ws_path|probe_path) .+[^[:space:]]" "$r/etc/config/cfip" && grep -Fq "c.ws_mode = " "$r/usr/bin/cfip" && grep -Fq "c.strict_probe = " "$r/usr/bin/cfip" && grep -Fq "c.dl_url = " "$r/usr/bin/cfip"'
  chk "CF 优选 IP：seed pool 含 104.18.40.91" 'grep -Fq 104.18.40.91 "$r/etc/cfip/pool.json"'
  chk "CF 优选 IP：main.js 含 CFIP_PROFILE_PRESET_V1" 'grep -Fq CFIP_PROFILE_PRESET_V1 "$r/www/luci-static/resources/view/cfip/main.js"'
  chk "CF 优选 IP：main.js 含 HP_CFIP_COMBO_V1" 'grep -Fq HP_CFIP_COMBO_V1 "$r/www/luci-static/resources/view/cfip/main.js"'
  chk "CF 叠加：构建时补丁机制 + 静态测试脚本" 'grep -Fq "CFIP_OVERLAY_DIR" "$ROOT_DIR/build.sh" && [ -x "$ROOT_DIR/tests/test-cfip-overlay.sh" ]'
  chk "CF 叠加界面：下拉选项深色可读" 'grep -Fq "cfip-enh-select-options" "$r/www/luci-static/resources/view/cfip/main.js" && grep -Fq -- "-webkit-text-fill-color:#e6f2ff!important" "$r/www/luci-static/resources/view/cfip/main.js"'
  chk "CF 叠加界面：增强选项页签（15 项开关）" 'grep -Fq "LEE_CFIP_OVERLAY_UI" "$r/www/luci-static/resources/view/cfip/main.js" && grep -Fq "s.tab('\''enh'\'', '\''增强选项（15 项）'\'')" "$r/www/luci-static/resources/view/cfip/main.js" && for k in api_token_scoped notify_on dns_mode gh_sync mon_tls_sni probe_separation expand24 trace_reject_1034 stream_cap adaptive_mode rill_on unlock_on scan_cidrs panel_upload bypass_mode; do grep -Fq "'\''$k'\''" "$r/www/luci-static/resources/view/cfip/main.js" || exit 1; done'
  chk "CF 叠加：ucode 辅助函数定义顺序" 'perl "$ROOT_DIR/tests/check-cfip-ucode-order.pl" "$r/usr/bin/cfip" >/dev/null'
  chk "CF 叠加 01：Scoped API Token（优先，回退全局）" 'grep -Eq "^[[:space:]]*option api_token_scoped " "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_SCOPED_TOKEN" "$r/usr/bin/cfip"'
  chk "CF 叠加 02：Telegram / Pushplus 通知" 'grep -Eq "^[[:space:]]*option notify_on " "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_NOTIFY" "$r/usr/bin/cfip" && grep -Fq "ov_notify(loadcfg(), '\''run'\''" "$r/usr/bin/cfip"'
  chk "CF 叠加 03：多 IP 模式（single/multi + 上限）" 'grep -Eq "^[[:space:]]*option dns_mode .multi." "$r/etc/config/cfip" && grep -Eq "^[[:space:]]*option max_records .[0-9]+." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_DNS_MODE" "$r/usr/bin/cfip" && grep -Fq "ov_dns_want(C, '\''v4'\'')" "$r/usr/bin/cfip" && grep -Fq "count: ov_dns_want(C, '\''v4'\'')" "$r/usr/bin/cfip"'
  chk "CF 叠加 04：GitHub REST API 同步" 'grep -Eq "^[[:space:]]*option gh_sync .0." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_GHSYNC" "$r/usr/bin/cfip" && grep -Fq "ov_ghsync(loadcfg(), rc)" "$r/usr/bin/cfip"'
  chk "CF 叠加 05：TLS 感知健康检查（SNI）" 'grep -Eq "^[[:space:]]*option mon_tls_sni .cloudflare.com.[[:space:]]*$" "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_TLS_MON" "$r/usr/bin/cfip"'
  chk "CF 叠加 06：探测/下载分离管道" 'grep -Eq "^[[:space:]]*option probe_separation .1." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_PROBE_SPLIT" "$r/usr/bin/cfip" && grep -Fq "/cdn-cgi/trace" "$r/usr/bin/cfip" && grep -Fq "speed.cloudflare.com" "$r/usr/libexec/cfip-steady-curl"'
  chk "CF 叠加 07：/24 网段展开（零边缘脚本）" 'grep -Eq "^[[:space:]]*option expand24 .1." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_EXPAND24" "$r/usr/bin/cfip" && ! grep -Eq "^[[:space:]]*option ws_mode .(enhanced|on)." "$r/etc/config/cfip"'
  chk "CF 叠加 08：1034 死 IP 过滤" 'grep -Eq "^[[:space:]]*option trace_reject_1034 .1." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_TRACE1034" "$r/usr/bin/cfip" && grep -Fq "ov_trace_ok(C, ip)" "$r/usr/bin/cfip" && [ -x "$r/usr/bin/cfip-mark-curl" ] && grep -Fq "cfip-mark-curl" "$r/usr/bin/cfip"'
  chk "CF 叠加 09：多流并行下载（1-16 流）" 'grep -Eq "^[[:space:]]*option stream_cap .16." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_STREAM" "$r/usr/bin/cfip" && grep -Fq "ov_stream_cap(C)" "$r/usr/bin/cfip"'
  chk "CF 叠加 10：自适应测量（shadow/guarded）" 'grep -Eq "^[[:space:]]*option adaptive_mode .guarded." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_ADAPTIVE" "$r/usr/bin/cfip"'
  chk "CF 叠加 11：Rill Shadow 候选学习" 'grep -Eq "^[[:space:]]*option rill_on .1." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_RILL" "$r/usr/bin/cfip" && grep -Fq "ov_rill_learn(loadcfg(), rc)" "$r/usr/bin/cfip"'
  chk "CF 叠加 12：ProxyIP / 媒体解锁探测" 'grep -Eq "^[[:space:]]*option unlock_on " "$r/etc/config/cfip" && [ -x "$r/usr/bin/cfip-unlock" ] && grep -Fq "LEE_CFIP_OVERLAY_UNLOCK" "$r/usr/bin/cfip" && grep -Fq "resolve" "$r/usr/bin/cfip-unlock" && grep -Fq "cfip-mark-curl" "$r/usr/bin/cfip-unlock"'
  chk "CF 叠加 13：ASN CIDR 精准扫描" 'grep -Eq "^[[:space:]]*option scan_cidrs " "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_CIDR" "$r/usr/bin/cfip" && grep -Fq "ov_custom_cidrs(C, fam" "$r/usr/bin/cfip"'
  chk "CF 叠加 14：众测面板上报" 'grep -Eq "^[[:space:]]*option panel_upload .0." "$r/etc/config/cfip" && grep -Fq "LEE_CFIP_OVERLAY_PANEL" "$r/usr/bin/cfip" && grep -Fq "ov_panel_upload(loadcfg(), rc)" "$r/usr/bin/cfip"'
  chk "CF 叠加 15：cgroup v2 强制直连旁路" 'grep -Eq "^[[:space:]]*option bypass_mode .auto." "$r/etc/config/cfip" && [ -x "$r/usr/bin/cfip-cgroup-bypass" ] && grep -Fq "LEE_CFIP_OVERLAY_CGROUP" "$r/usr/bin/cfip" && grep -Fq "cfip-bypass" "$r/usr/bin/cfip-cgroup-bypass" && grep -Fq "cgroup v2 未生效" "$r/usr/bin/cfip-cgroup-bypass" && [ -x "$r/etc/hotplug.d/firewall/99-cfip-cgroup-bypass" ]'
  chk "四核分流：steering_flows + rps_sock_flow_entries" 'grep -Fq "steering_flows '\''2048'\''" "$r/etc/ac42u-defaults/network" && grep -Fq "rps_sock_flow_entries=8192" "$r/etc/sysctl.conf"'
  chk "Vantage 主题"                              '[ -d "$r/www/luci-static/vantage" ]'
  chk "opkg 包管理"                               '[ -x "$r/bin/opkg" ]'
  [ $fail = 0 ] || die "固件校验失败（解包内容保留在 $x）"
  rm -rf "$x"

  mkdir -p "$OUTDIR/firmware"
  rm -f "$OUTDIR/firmware/"*
  cp "$img" "$manifest" "$OUTDIR/firmware/"
  {
    echo "build_date=$(date -u +%FT%TZ)"
    echo "profile=$PROFILE target=$TARGET arch=$ARCH_PKG kernel=$EXPECTED_KERNEL"
    echo "kwrt_ib=$KWRT_IB_FILE sha256=$(sha256sum "$WORKDIR/$KWRT_IB_FILE" | cut -d' ' -f1)"
    echo "openwrt_sdk=$SDK_FILE"
    echo "homeproxy=$HP_REPO@$HP_REF"
    echo "golang_feed=$PACKAGES_REPO@$PACKAGES_GOLANG_REF"
    echo "hiddify=$HIDDIFY_VERSION source=XiaoHaiSly/hiddify-core@$HIDDIFY_SOURCE_VERSION ipk=\"$HIDDIFY_BUILDS\" embedded=$HIDDIFY_EMBED dashboard=$HP_DASHBOARD"
    [ "$HIDDIFY_EMBED" = none ] && echo "install_core=刷机后把 ipk/hiddify-core_*_slim.ipk 传到路由器 /tmp，运行 opkg install --force-space --force-reinstall /tmp/hiddify-core_*_slim.ipk && rm -f /tmp/hiddify-core_*.ipk && /etc/init.d/homeproxy restart"
    echo "custom_ui_layer_sha256=$(sha256sum "$UI_LAYER" | cut -d' ' -f1)"
    echo "homeproxy_dashboard_zh=$DASH_ZH_VERSION sha256=$(sha256sum "$DASH_ZH_LAYER" | cut -d' ' -f1) enabled=$([ "$HP_DASHBOARD" = none ] && echo no || echo yes)"
    echo "cfip_installer_sha256=$CFIP_INSTALLER_SHA256 (v11.18.78)"
    echo "mcis_gz_sha256=$MCIS_GZ_SHA256 ($MCIS_VERSION)"
    echo "custom_router_defaults_sha256=$(cat "$CUSTOM_DIR"/router-defaults/{network,dhcp,wireless,firewall,sysctl.conf} | sha256sum | cut -d' ' -f1)"
    echo "image_kib=$size"
  } > "$OUTDIR/firmware/build-info.txt"
  ( cd "$OUTDIR/firmware" && sha256sum ./*.bin > SHA256SUMS )
  log "完成：$OUTDIR/firmware"
  ls -la "$OUTDIR/firmware" "$IPK_DIR" 2>/dev/null || true
}

# ----------------------------- main -----------------------------
preflight
resolve_hp_version
resolve_hiddify_version
for s in $STAGES; do
  case "$s" in
    sdk) stage_sdk ;;
    ib)  stage_ib ;;
    *)   die "未知阶段 $s（可用：sdk ib）" ;;
  esac
done
