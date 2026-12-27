#!/usr/bin/perl
# CFIP overlay 02: Telegram / Pushplus summary after run or heal.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "function ranges_for(C, fam) {\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_NOTIFY: Telegram / Pushplus summary after run or heal */
function ov_notify_text(C, kind, rc) {
	let lines = ['cfip ' + kind + (rc == 0 ? ' 完成' : ' 失败/未全部成功') + '（' + C.profile_isp + ' ' + C.profile_region + '）'];
	let j = {};
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	if (type(j) == 'object' && j) {
		for (let d in j.dns || []) {
			let ips = [];
			for (let ip in d.v4 || []) push(ips, ip);
			for (let ip in d.v6 || []) push(ips, '[' + ip + ']');
			if (length(ips)) push(lines, d.name + ': ' + join(', ', ips));
		}
	}
	return join('\n', lines);
}
function ov_notify(C, kind, rc) {
	if (!flag(C.notify_on, false)) return;
	let msg = ov_notify_text(C, kind, rc);
	let tgt = trim('' + (C.notify_tg_token || '')), chat = trim('' + (C.notify_tg_chat || ''));
	if (tgt != '' && chat != '') {
		if (!match(tgt, /^[0-9]+:[A-Za-z0-9_-]+$/) || !match(chat, /^(-?[0-9]+|@[A-Za-z0-9_]+)$/)) {
			log('通知｜Telegram 参数格式无效，已跳过');
		} else {
			let out = sh('curl -fsS -m 10 --get ' + sq('https://api.telegram.org/bot' + tgt + '/sendMessage') +
				' --data-urlencode ' + sq('chat_id=' + chat) + ' --data-urlencode ' + sq('text=' + msg) + ' >/dev/null 2>&1 && echo OK');
			log('通知｜Telegram：' + (index(out, 'OK') >= 0 ? '已发送' : '发送失败'));
		}
	}
	let pp = trim('' + (C.notify_pushplus_token || ''));
	if (pp != '') {
		if (!match(pp, /^[A-Za-z0-9_-]+$/)) {
			log('通知｜Pushplus token 格式无效，已跳过');
		} else {
			let body = sprintf('%J', { token: pp, title: 'cfip ' + kind, content: msg, template: 'txt' });
			writefile(TMP + '/notify_pp.json', body);
			let out = sh('curl -fsS -m 10 -X POST ' + sq('https://www.pushplus.plus/send') +
				' -H ' + sq('Content-Type: application/json') + ' --data-binary @' + sq(TMP + '/notify_pp.json') + ' >/dev/null 2>&1 && echo OK');
			unlink(TMP + '/notify_pp.json');
			log('通知｜Pushplus：' + (index(out, 'OK') >= 0 ? '已发送' : '发送失败'));
		}
	}
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "02-notify: dispatch anchor not found\n" unless $nr == 1;

my $run_old = "\t\tif (kind == 'run') rc = run();\n";
my $run_new = "\t\tif (kind == 'run') { rc = run(); try { ov_notify(loadcfg(), 'run', rc); } catch (e) { log('通知发送异常: ' + e); } }\n";
my $nh = ($s =~ s/\Q$run_old\E/$run_new/);
die "02-notify: run hook anchor not found\n" unless $nh == 1;

my $heal_old = "\t\telse if (kind == 'heal') rc = cmd_heal();\n";
my $heal_new = "\t\telse if (kind == 'heal') { rc = cmd_heal(); try { ov_notify(loadcfg(), 'heal', rc); } catch (e) { log('通知发送异常: ' + e); } }\n";
my $nh2 = ($s =~ s/\Q$heal_old\E/$heal_new/);
die "02-notify: heal hook anchor not found\n" unless $nh2 == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
