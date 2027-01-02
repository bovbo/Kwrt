#!/bin/sh
# HomeProxy built-in dashboard Chinese display layer.
# Display-only: never changes proxy tags, selections, routing, or core configuration.
set -eu

DASH=${DASH:-/etc/homeproxy/dashboard}
INDEX="$DASH/index.html"
MODE=${1:---check}
case "$MODE" in --check|--apply) ;; *) echo '用法: sh homeproxy-dashboard-zh.sh --check|--apply' >&2; exit 2 ;; esac
[ -d "$DASH" ] && [ ! -L "$DASH" ] && [ -f "$INDEX" ] && [ ! -L "$INDEX" ] || { echo '找不到正常的内置面板入口，未修改。' >&2; exit 1; }
command -v ucode >/dev/null || { echo '找不到 ucode，未修改。' >&2; exit 1; }
[ "$(grep -c '</body>' "$INDEX" || true)" = 1 ] || { echo '面板入口格式不匹配，未修改。' >&2; exit 1; }
LANG_ORIGINAL=$(grep -Fc 'var stored = localStorage.getItem("sing-box-dashboard.language");' "$INDEX" || true)
LANG_ZH=$(grep -Fc 'var stored = "zh-Hans";' "$INDEX" || true)
LANG_DEFAULT=$(grep -Fc 'var lang = "zh-Hans";' "$INDEX" || true)
LANG_DEFAULT_EN=$(grep -Fc 'var lang = "en";' "$INDEX" || true)
[ "$LANG_ORIGINAL" = 1 ] || [ "$LANG_ZH" = 1 ] || { echo 'Dashboard 原生语言设置锚点不匹配，未修改。' >&2; exit 1; }
[ "$LANG_DEFAULT" = 1 ] || [ "$LANG_DEFAULT_EN" = 1 ] || { echo 'Dashboard 默认语言锚点不匹配，未修改。' >&2; exit 1; }
for F in "$DASH/dashboard-display-zh.js" "$DASH/dashboard-display-zh-names.json"; do
  [ ! -L "$F" ] || { echo '目标文件是符号链接，未修改。' >&2; exit 1; }
done

umask 077
T=$(mktemp -d /tmp/hp-dashboard-zh.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT HUP INT TERM
cp -p "$INDEX" "$T/original-index.html"

cat > "$T/names.uc" <<'UCODE'
'use strict';
import { cursor } from 'uci';
const c = cursor();

/* Dashboard group/tag names: map visible labels only; internal IDs remain untouched. */
const base = {
  'main-out':'主节点',
  'hp-shared-probe-groups':'共用测速组',
  'hp-score-out':'综合评分组',
  'direct-out':'直连',
  'block-out':'拒绝',
  'youtube':'油管视频',
  'YouTube':'油管视频',
  'Google':'谷歌服务',
  'ai_noncn':'AI 服务',
  'github':'代码托管',
  'google':'谷歌服务',
  'telegram':'电报',
  'twitter':'推特 / X',
  'tiktok':'TikTok（抖音国际版）',
  'cloudflare':'奈飞与 CF 网络',
  'custom':'自定义服务',

  'Proxies':'代理',
  'Proxy':'代理',
  'Proxy Group':'代理组',
  'Select Group':'选择代理组',
  'GLOBAL':'全局',
  'Global':'全局',
  'DIRECT':'直连',
  'REJECT':'拒绝',
  'Auto':'自动选择',
  'Automatic':'自动选择',
  'Fallback':'故障转移',
  'Load Balance':'负载均衡',
  'Load Balancing':'负载均衡',
  'URLTest':'自动测速',
  'URL Test':'自动测速',
  'Rules':'规则',
  'Rule':'规则',
  'Outbound':'出站',
  'Outbounds':'出站列表',
  'Inbound':'入站',
  'Inbounds':'入站列表',
  'Routing':'路由',
  'DNS':'域名解析',
  'Proxy Mode':'代理模式',
  'Global Mode':'全局模式',
  'Rule Mode':'规则模式',
  'Bypass':'绕过',
  'Tun Mode':'TUN 模式',
  'System Proxy':'系统代理',
  'Transparent Proxy':'透明代理',
  'Test':'测试',
  'Test Delay':'测试延迟',
  'Sort by Delay':'按延迟排序',
  'Country':'国家/地区',
  'Region':'地区',
  'Server':'服务器',
  'Port':'端口',
  'Protocol':'协议',
  'Encryption':'加密方式',
  'Transport':'传输方式',
  'TLS':'TLS 加密',
  'Reality':'Reality',
  'WebSocket':'WebSocket',
  'Shadowsocks':'影梭',
  'Trojan':'Trojan 协议',
  'Hysteria':'Hysteria 协议',
  'Hysteria2':'Hysteria2 协议',
  'TUIC':'TUIC 协议',
  'WireGuard':'WireGuard',
  'OpenVPN':'OpenVPN',
  'MASQUE':'MASQUE',
  'Tailscale':'Tailscale',
  'WARP':'WARP',
  'Connections':'连接',
  'Connection':'连接',
  'Dashboard':'仪表盘',
  'Overview':'总览',
  'Logs':'日志',
  'Traffic':'流量',
  'Settings':'设置',
  'Close':'关闭',
  'Delay':'延迟',
  'Latency':'延迟',
  'Refresh':'刷新',
  'Upload':'上传',
  'Download':'下载',
  'Memory':'内存',
  'Uptime':'运行时间',
  'Version':'版本',
  'Unknown':'未知',
  'Unavailable':'不可用',
  'No Data':'暂无数据',
  'Health Check':'健康检查',
  'Node':'节点',
  'Nodes':'节点',
  'Name':'名称',
  'Type':'类型',
  'Status':'状态',
  'Connected':'已连接',
  'Disconnected':'未连接',
  'Testing':'测速中',
  'Running':'运行中',
  'Stopped':'已停止',
  'Error':'错误',
  'Enabled':'已启用',
  'Disabled':'已禁用',
  'Search':'搜索',
  'Filter':'筛选',
  'All':'全部',
  'Sort':'排序',
  'Ascending':'升序',
  'Descending':'降序',
  'Select':'选择',
  'Selector':'手动选择',
  'selector':'手动选择',
  'urltest':'自动测速',
  'Cancel':'取消',
  'Confirm':'确认',
  'Save':'保存',
  'Apply':'应用',
  'Reset':'重置',
  'Clear':'清空',
  'Delete':'删除',
  'Add':'添加',
  'Remove':'移除',
  'Pause':'暂停',
  'Resume':'继续',
  'Retry':'重试',
  'Auto Refresh':'自动刷新'
};

const defaults = {
  'youtube':'油管视频',
  'ai_noncn':'AI 服务',
  'ai_ipv4':'AI 仅 IPv4',
  'ai_only_ipv4':'AI 仅 IPv4',
  'noncn':'非中国大陆',
  'non_cn':'非中国大陆',
  'github':'代码托管',
  'google':'谷歌服务',
  'telegram':'Telegram',
  'twitter':'Twitter / X',
  'tiktok':'TikTok',
  'cloudflare':'奈飞与 CF 网络',
  'custom':'自定义服务'
};

let seen = {};
let outbounds = {
  'main-out': '主节点',
  'direct-out': '直连',
  'block-out': '拒绝',
  'dns-out': 'DNS 出站'
};
c.foreach('homeproxy', 'app_rule', function(r) {
  let source = trim('' + (r.source || ''));
  let section = trim('' + (r['.name'] || ''));
  if (!source || !section) return;
  let service = trim('' + (r.custom_service_name || ''));
  let label = source == 'custom' ? service : trim('' + (r.label || ''));
  if (!label || label == source) {
    if (match(source, /ai.*ipv4|ipv4.*ai/i)) label = 'AI 仅 IPv4';
    else label = defaults[lc(source)] || source;
  }
  let tag = 'app-' + (source == 'custom' ? ((service || 'custom') + '-' + section) : source) + '-out';
  if (seen[tag] && outbounds[tag] != label) {
    outbounds[tag] = '应用服务';
    return;
  }
  if (!seen[tag]) {
    outbounds[tag] = label;
    seen[tag] = true;
  }
});
print(sprintf('%J', { tokens: base, outbounds: outbounds }));
UCODE

ucode -S "$T/names.uc" > "$T/names.json" || { echo '无法读取规则名称，未修改。' >&2; exit 1; }
[ -s "$T/names.json" ] || { echo '规则名称为空，未修改。' >&2; exit 1; }
if command -v jsonfilter >/dev/null 2>&1; then
  jsonfilter -i "$T/names.json" -e '@' >/dev/null || { echo '名称数据无效，未修改。' >&2; exit 1; }
fi

cat > "$T/dashboard-display-zh.js" <<'JAVASCRIPT'
/* Chinese display labels only. Internal proxy IDs, URLs, node names and user input remain unchanged. */
(function () {
  'use strict';
  var tokens = Object.create(null), outbounds = Object.create(null), root = null;
  var pending = false, queue = [];

  function escapeRegExp(value) {
    return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
  }

  function protectedNode(el) {
    if (!el || !el.closest) return false;
    return !!el.closest(
      'script,style,textarea,input,code,pre,[contenteditable="true"],' +
      '[data-node-name],[data-proxy-name],[data-testid*="node"],[data-testid*="proxy"],' +
      '.node-name,.proxy-name,.proxy-node-name,.node-label,.proxy-label,' +
      '[class*="node-name"],[class*="proxy-name"],[class*="node-item"],[class*="proxy-item"],' +
      '[class*="node-card"],[class*="proxy-card"],[class*="itemTag"],[class*="itemMenuTag"]'
    );
  }

  function translateToken(original) {
    var trimmed = original.trim();
    if (!trimmed) return original;
    if (Object.prototype.hasOwnProperty.call(tokens, trimmed))
      return original.replace(trimmed, tokens[trimmed]);

    var translated = original;
    Object.keys(outbounds).sort(function (a, b) { return b.length - a.length; }).forEach(function (key) {
      if (!key || typeof outbounds[key] !== 'string') return;
      /* Only match an entire generated outbound tag. Dot, slash, @, ?, =, %, hyphen
         and underscore are NOT boundaries: URLs, domains, paths and node IDs stay intact. */
      var pattern = new RegExp(
        '(^|\\s|\\[|\\(|\\{|<|,|:|;)' + escapeRegExp(key) + '(?=$|\\s|\\]|\\}|>|\\)|,|;|:|!)',
        'g'
      );
      translated = translated.replace(pattern, function (_, prefix) {
        return prefix + outbounds[key];
      });
    });
    return translated;
  }

  function fixText(node) {
    if (!node || node.nodeType !== 3 || !node.parentElement || protectedNode(node.parentElement)) return;
    var original = node.nodeValue || '';
    if (!original.trim()) return;
    /* Group cards expose the raw node tag in both the text and button title. */
    var titleOwner = node.parentElement.closest('[title]');
    if (titleOwner && (titleOwner.getAttribute('title') || '').trim() === original.trim()) return;
    var translated = translateToken(original);
    if (translated !== original) node.nodeValue = translated;
  }

  function scanNode(node) {
    if (!node) return;
    if (node.nodeType === 3) { fixText(node); return; }
    if (node.nodeType !== 1 && node.nodeType !== 9 && node.nodeType !== 11) return;
    if (node.nodeType === 1 && protectedNode(node)) return;
    var walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
    while (walker.nextNode()) fixText(walker.currentNode);
  }

  function flush() {
    pending = false;
    var work = queue;
    queue = [];
    for (var i = 0; i < work.length; i++) scanNode(work[i]);
  }

  function schedule(records) {
    if (records) {
      for (var i = 0; i < records.length; i++) {
        var record = records[i];
        if (record.type === 'characterData') queue.push(record.target);
        else for (var j = 0; j < record.addedNodes.length; j++) queue.push(record.addedNodes[j]);
      }
    } else if (root) queue.push(root);
    if (pending || !queue.length) return;
    pending = true;
    (window.requestAnimationFrame || function (fn) { return setTimeout(fn, 16); })(flush);
  }

  function validStringMap(value) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) return false;
    return Object.keys(value).every(function (key) {
      return !!key && typeof value[key] === 'string';
    });
  }

  function hpDelayColor() {
    if (document.getElementById('hp-delay-color')) return;
    var st = document.createElement('style');
    st.id = 'hp-delay-color';
    st.textContent = ':root{--warning:#ffd452!important;--color-warning:#ffd452!important}' +
      '[class*="bg-amber-"],[class*="bg-orange-"],[class*="bg-yellow-"],[class*="bg-warning"]{background-color:#ffd452!important}' +
      '[class*="text-amber-"],[class*="text-orange-"],[class*="text-yellow-"],[class*="text-warning"]{color:#b8860b!important}' +
      '[class*="border-amber-"],[class*="border-orange-"],[class*="border-yellow-"]{border-color:#ffd452!important}';
    (document.head || document.documentElement).appendChild(st);
  }

  function init() {
    hpDelayColor();
    root = document.getElementById('root');
    if (!root) return;
    scanNode(root);
    var observer = new MutationObserver(schedule);
    observer.observe(root, { childList:true, characterData:true, subtree:true });
    fetch('./dashboard-display-zh-names.json', { cache:'no-store' }).then(function (response) {
      if (!response.ok) throw new Error('name map unavailable');
      return response.json();
    }).then(function (data) {
      if (!data || !validStringMap(data.tokens) || !validStringMap(data.outbounds))
        throw new Error('invalid name map');
      tokens = data.tokens;
      outbounds = data.outbounds;
      schedule();
    }).catch(function () {
      /* An unavailable or malformed optional map must never break the Dashboard. */
    });
  }

  if (document.readyState === 'loading')
    document.addEventListener('DOMContentLoaded', init, {once:true});
  else
    init();
})();
JAVASCRIPT
sed 's@var lang = "en";@var lang = "zh-Hans";@; s@var stored = localStorage.getItem("sing-box-dashboard.language");@localStorage.setItem("sing-box-dashboard.language","zh-Hans"); var stored = "zh-Hans";@; s@<script id="hp-dashboard-display-zh"[^<]*</script>@@g; s@</body>@<script id="hp-dashboard-display-zh" src="./dashboard-display-zh.js?v=9"></script></body>@' "$T/original-index.html" > "$T/index.html"
[ "$(grep -c 'id="hp-dashboard-display-zh"' "$T/index.html" || true)" = 1 ] || { echo '面板入口生成异常，未修改。' >&2; exit 1; }

echo '检查通过：原生简体中文语言锁定、中文映射、UCI 规则读取及面板入口生成均正常。'
[ "$MODE" = --apply ] || { echo '仅检查，未修改持久文件。'; exit 0; }

cmp -s "$T/original-index.html" "$INDEX" || { echo '检查期间面板入口被修改，已停止。' >&2; exit 1; }
if cmp -s "$T/index.html" "$INDEX" &&
   cmp -s "$T/dashboard-display-zh.js" "$DASH/dashboard-display-zh.js" 2>/dev/null &&
   cmp -s "$T/names.json" "$DASH/dashboard-display-zh-names.json" 2>/dev/null; then
  echo '中文显示层已是最新版本，无需重复写入。'
  exit 0
fi

B=$(mktemp -d "$(dirname "$DASH")/dashboard-zh-backup.XXXXXX") || { echo '无法创建备份，未修改。' >&2; exit 1; }
cp -p "$INDEX" "$B/index.html"
for F in dashboard-display-zh.js dashboard-display-zh-names.json; do
  [ ! -f "$DASH/$F" ] || cp -p "$DASH/$F" "$B/$F"
done

for F in dashboard-display-zh.js dashboard-display-zh-names.json index.html; do
  case "$F" in
    dashboard-display-zh-names.json) SRC="$T/names.json" ;;
    *) SRC="$T/$F" ;;
  esac
  N=$(mktemp "$DASH/.hp-zh.XXXXXX") || { echo "暂存失败，备份位于 $B" >&2; exit 1; }
  cat "$SRC" > "$N"
  chmod 0644 "$N"
  mv -f "$N" "$DASH/$F"
done

echo "中文显示已安装，原文件备份：$B"
echo '请强制刷新内置面板。未修改规则、节点、核心配置或后台服务。'
echo '以后修改规则名称后，可再次执行本脚本 --apply 更新显示名称。'
