#!/usr/bin/perl
# CFIP overlay 14: optional upload of the run summary to a community speed panel.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "function ranges_for(C, fam) {\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_PANEL: optional community panel upload after run */
function ov_panel_upload(C, rc) {
	if (!flag(C.panel_upload, false)) return;
	let url = trim('' + (C.panel_url || ''));
	if (length(url) > 300 || !match(url, /^https?:\/\/[A-Za-z0-9.-]+(:[0-9]{1,5})?(\/[A-Za-z0-9._~:\/?#@!$&()*+,;=%-]*)?$/)) return;
	let tk = trim('' + (C.panel_token || ''));
	if (tk != '' && !match(tk, /^[A-Za-z0-9_.~+=\/-]+$/)) { log('众测面板上传跳过：panel_token 格式无效'); return; }
	let j = {};
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	let payload = { time: time(), ok: rc == 0, isp: C.profile_isp, region: C.profile_region, access: C.profile_access,
		dns: (j && j.dns) || [], pool: (j && j.pool) || [], history: runhist_load() };
	writefile(TMP + '/panel_payload.json', sprintf('%J', payload));
	let hdr = tk != '' ? ' -H ' + sq('Authorization: Bearer ' + tk) : '';
	let out = sh('curl -fsS -m 15 -X POST ' + sq(url) + ' -H ' + sq('Content-Type: application/json') + hdr +
		' --data-binary @' + sq(TMP + '/panel_payload.json') + ' >/dev/null 2>&1 && echo OK');
	unlink(TMP + '/panel_payload.json');
	log('众测面板上传：' + (index(out, 'OK') >= 0 ? '成功' : '失败（检查 panel_url / panel_token / 网络）'));
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "14-panel-upload: dispatch anchor not found\n" unless $nr == 1;

my $old = "try { ov_unlock_run(loadcfg(), rc); } catch (e) { log('媒体解锁探测异常: ' + e); } }";
my $new = "try { ov_unlock_run(loadcfg(), rc); } catch (e) { log('媒体解锁探测异常: ' + e); } try { ov_panel_upload(loadcfg(), rc); } catch (e) { log('众测面板上传异常: ' + e); } }";
my $n = ($s =~ s/\Q$old\E/$new/);
die "14-panel-upload: run hook anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
