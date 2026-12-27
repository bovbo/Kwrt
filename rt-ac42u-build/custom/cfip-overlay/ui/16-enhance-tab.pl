#!/usr/bin/perl
# CFIP overlay UI 16: add a "增强选项（15 项）" tab to the CFIP LuCI page.
# Usage: perl 16-enhance-tab.pl <main.js>
use strict;
use warnings;

my $f = shift or die "usage: $0 <main.js>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "\t\ts.tab('adv', '高级参数');\n";
my $block = <<'JS';
		/* LEE_CFIP_OVERLAY_UI: manual switches for the 15 overlay features (E1-E15) */
		s.tab('enh', '增强选项（15 项）');
		o = s.taboption('enh', form.DummyValue, '_enh_intro', '增强功能说明');
		o.rawhtml = true;
		o.cfgvalue = function () {
			return '<p>这 15 项是叠加在官方 CF 优选 IP 上的增强功能，由构建补丁加入后端，仍保持零边缘脚本模式。下面的开关和参数可手动选择，保存并应用后生效；默认值与固件自带配置一致。</p>'
				+ '<ul>'
				+ '<li>E1 Scoped API Token：优先用最小权限 Token 写 DNS。</li>'
				+ '<li>E2 通知：优选/自愈结束后推送摘要。</li>'
				+ '<li>E3 DNS 记录模式：每条域名写 1 条或多条（受上限约束）。</li>'
				+ '<li>E4 GitHub 同步：用 Contents API 提交结果摘要。</li>'
				+ '<li>E5 TLS 感知健康检查：监测阶段追加指定 SNI。</li>'
				+ '<li>E6 探测/下载分离：探测只走 /cdn-cgi/trace，不下载字节。</li>'
				+ '<li>E7 /24 网段展开：把在用 IPv4 的 /24 加入扫描范围。</li>'
				+ '<li>E8 1034 死 IP 过滤：写 DNS 前直连 trace 剔除死 IP。</li>'
				+ '<li>E9 多流并行下载：终测并行流数 1–16。</li>'
				+ '<li>E10 自适应测量：off / shadow / guarded。</li>'
				+ '<li>E11 Rill Shadow：记录入选过 DNS 的 IP 作为小幅加分。</li>'
				+ '<li>E12 ProxyIP / 媒体解锁探测：优选后直连探测解锁情况。</li>'
				+ '<li>E13 ASN CIDR 精准扫描：追加自定义网段。</li>'
				+ '<li>E14 众测面板上报：优选后上报结果摘要。</li>'
				+ '<li>E15 cgroup v2 强制直连旁路：扫描进程走独立 cgroup 直连。</li>'
				+ '</ul>';
		};
		o = s.taboption('enh', form.Value, 'api_token_scoped', 'E1 Scoped API Token（可选，优先于主 Token）', 'Cloudflare API Token，只授予「区域 → DNS → 编辑」最小权限。非空时写 DNS 优先用它；留空则回退基本设置里的主 Token。');
		o.password = true;
		o.placeholder = '留空 = 用主 Token';
		o = s.taboption('enh', form.Flag, 'notify_on', 'E2 优选结束后发送通知', '优选或自动替换结束后，把结果摘要推送到 Telegram 或 Pushplus。Token 留空就不发。默认关闭。');
		o.default = '0'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'notify_tg_token', 'E2 Telegram Bot Token', 'Telegram 机器人 Token，例如 123456:ABC...。留空不启用 Telegram 通知。');
		o.password = true;
		o = s.taboption('enh', form.Value, 'notify_tg_chat', 'E2 Telegram Chat ID', '接收通知的会话 ID（用户、群组或频道）。');
		o = s.taboption('enh', form.Value, 'notify_pushplus_token', 'E2 Pushplus Token', 'Pushplus 推送 Token。留空不启用 Pushplus 通知。');
		o.password = true;
		o = s.taboption('enh', form.ListValue, 'dns_mode', 'E3 DNS 记录模式', 'single：每个域名只写 1 条记录；multi：按基本设置里的 IPv4 / IPv6 个数写多条，并受右侧「最多写几条」上限约束。默认 multi。');
		o.value('multi', 'multi（按个数写多条，默认）');
		o.value('single', 'single（每个域名只写 1 条）');
		o.default = 'multi';
		o = s.taboption('enh', form.Value, 'max_records', 'E3 每个域名最多写几条记录', 'multi 模式下的记录数上限。例如 IPv4 个数是 4、这里填 2，就只写 2 条 A 记录。默认 4。');
		o.datatype = 'range(1,10)';
		o.default = '4'; o.placeholder = '4';
		o = s.taboption('enh', form.Flag, 'gh_sync', 'E4 同步结果到 GitHub', '优选完成后，用 GitHub Contents API 把结果摘要提交到指定仓库文件（按文件 sha 自动去重）。需要填 Token 和仓库。默认关闭。');
		o.default = '0'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'gh_token', 'E4 GitHub Token', '具有 contents 写权限的 GitHub 个人访问令牌。留空不同步。');
		o.password = true;
		o = s.taboption('enh', form.Value, 'gh_repo', 'E4 GitHub 仓库', '格式 owner/repo，例如 maoii/cfip-data。');
		o.placeholder = 'owner/repo';
		o = s.taboption('enh', form.Value, 'gh_branch', 'E4 GitHub 分支', '提交到哪个分支。默认 main。');
		o.default = 'main'; o.placeholder = 'main';
		o = s.taboption('enh', form.Value, 'gh_path', 'E4 GitHub 文件路径', '仓库内的文件路径。默认 cfip/last.json。');
		o.default = 'cfip/last.json'; o.placeholder = 'cfip/last.json';
		o = s.taboption('enh', form.Value, 'mon_tls_sni', 'E5 TLS 监测 SNI', '域名监测阶段额外追加的 TLS SNI（ClientHello），继续走 mcis 严格校验。默认 cloudflare.com。');
		o.default = 'cloudflare.com'; o.placeholder = 'cloudflare.com';
		o = s.taboption('enh', form.Flag, 'probe_separation', 'E6 探测/下载分离管道', '开启：探测只访问 probe_host 的 /cdn-cgi/trace（不下载字节），测速下载只走 speed.cloudflare.com。关闭：退回旧行为。默认开启。');
		o.default = '1'; o.rmempty = false;
		o = s.taboption('enh', form.Flag, 'expand24', 'E7 /24 网段展开', '开启：把正在使用的 IPv4 地址所在 /24 加入扫描范围，不启用 WebSocket，死 IP 由严格校验剔除。只在扫描范围为「官方+全网段」时生效。默认开启。');
		o.default = '1'; o.rmempty = false;
		o = s.taboption('enh', form.Flag, 'trace_reject_1034', 'E8 过滤 1034 死 IP', '开启：写 DNS 前对候选 IP 直连访问 /cdn-cgi/trace，剔除 error 1034 / 无效响应的死 IP。默认开启。');
		o.default = '1'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'stream_cap', 'E9 多流下载上限（1–16 流）', '终测并行下载流数的上限，实际流数取「终选候选下载并发连接数」和这里的较小值。默认 16。');
		o.datatype = 'range(1,16)';
		o.default = '16'; o.placeholder = '16';
		o = s.taboption('enh', form.ListValue, 'adaptive_mode', 'E10 自适应测量模式', 'off：关闭，按全部字段计分；shadow：只用测速前字段（延迟/TLS 等），不计速度和稳定性；guarded：需要完整证据才计分。默认 guarded。');
		o.value('guarded', 'guarded（需完整证据才计分，默认）');
		o.value('shadow', 'shadow（只用测速前字段）');
		o.value('off', 'off（关闭）');
		o.default = 'guarded';
		o = s.taboption('enh', form.Flag, 'rill_on', 'E11 Rill Shadow 候选学习', '开启：记录入选过 DNS 的 IP，作为排序的小幅辅助信号（最多 +5%），不绕过安全校验。默认开启。');
		o.default = '1'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'rill_max', 'E11 Rill 学习记录条数上限', '最多保存多少个历史入选 IP。默认 200。');
		o.datatype = 'range(10,2000)';
		o.default = '200'; o.placeholder = '200';
		o = s.taboption('enh', form.Flag, 'unlock_on', 'E12 ProxyIP / 媒体解锁探测', '开启：优选结束后对 DNS 在用 IP 直连探测 YouTube / Netflix 等解锁情况，结果写入 /etc/cfip/unlock.json。默认关闭。');
		o.default = '0'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'unlock_targets', 'E12 解锁探测目标', '逗号分隔的探测项：youtube,netflix,disney,tiktok,chatgpt,gemini。');
		o.default = 'youtube,netflix,disney,tiktok,chatgpt,gemini';
		o.placeholder = 'youtube,netflix,disney,tiktok,chatgpt,gemini';
		o = s.taboption('enh', form.Value, 'scan_cidrs', 'E13 ASN CIDR 精准扫描网段', '逗号或空格分隔的自定义网段，可混合 IPv4 / IPv6（例如 104.16.0.0/13, 2606:4700::/32），追加到扫描范围。留空不追加。');
		o.placeholder = '104.16.0.0/13, 2606:4700::/32';
		o = s.taboption('enh', form.Flag, 'panel_upload', 'E14 众测面板上报', '开启：优选完成后把结果摘要 POST 到社区聚合面板。需要填面板地址。默认关闭。');
		o.default = '0'; o.rmempty = false;
		o = s.taboption('enh', form.Value, 'panel_url', 'E14 众测面板地址', '接收结果的完整 https 地址。');
		o.placeholder = 'https://panel.example.com/api/report';
		o = s.taboption('enh', form.Value, 'panel_token', 'E14 众测面板 Token（可选）', '面板要求鉴权时填写，作为 Bearer Token 发送。留空不带鉴权头。');
		o.password = true;
		o = s.taboption('enh', form.ListValue, 'bypass_mode', 'E15 直连旁路模式', 'auto / cgroup：优先用 cgroup v2 + nftables + ip rule 让扫描进程直连，不可用或自检失败时回退 SO_MARK 标记放行；mark：只用 SO_MARK。默认 auto。');
		o.value('auto', 'auto（cgroup v2，失败回退 SO_MARK，默认）');
		o.value('cgroup', 'cgroup（仅 cgroup v2，失败回退 SO_MARK）');
		o.value('mark', 'mark（只用 SO_MARK）');
		o.default = 'auto';
JS

my $n = ($s =~ s/\Q$anchor\E/$anchor$block/);
die "16-enhance-tab: tab anchor not found in $f\n" unless $n == 1;

# Readable native <select> option lists on the dark CFIP page.
# The page rule sets -webkit-text-fill-color on <select>, which options inherit,
# so light text landed on the light option background. Force dark options.
my $css = <<'JS';
/* LEE_CFIP_OVERLAY_UI */
;(function () {
	var st = document.createElement('style');
	st.id = 'cfip-enh-select-options';
	st.textContent = ':is(#view,body) .cfip-page.cfip-th select option,'
		+ ':is(#view,body) .cfip-page.cfip-th select optgroup{background-color:#0d1b2e!important;color:#e6f2ff!important;-webkit-text-fill-color:#e6f2ff!important}'
		+ ':is(#view,body) .cfip-page.cfip-th[data-cfip-theme="glacier"] select option,'
		+ ':is(#view,body) .cfip-page.cfip-th[data-cfip-theme="glacier"] select optgroup{background-color:#0d3d38!important;color:#d7f5e9!important;-webkit-text-fill-color:#d7f5e9!important}'
		+ ':is(#view,body) .cfip-page.cfip-th select option:checked,'
		+ ':is(#view,body) .cfip-page.cfip-th[data-cfip-theme="glacier"] select option:checked{background-color:#2563eb!important;color:#ffffff!important;-webkit-text-fill-color:#ffffff!important}';
	document.head.appendChild(st);
})();
JS
my $view_anchor = "\nreturn view.extend({\n";
die "16-enhance-tab: view anchor not found in $f\n" unless index($s, $view_anchor) >= 0;
$s =~ s/\Q$view_anchor\E/\n${css}return view.extend({\n/;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
