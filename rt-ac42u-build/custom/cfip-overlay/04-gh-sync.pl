#!/usr/bin/perl
# CFIP overlay 04: GitHub Contents API sync after a successful run (sha-aware PUT).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_GHSYNC: commit result summary through GitHub Contents API */
function ov_ghsync(C, rc) {
	if (!flag(C.gh_sync, false)) return;
	let tk = trim('' + (C.gh_token || '')), repo = trim('' + (C.gh_repo || ''));
	if (tk == '' || index(repo, '/') <= 0) return;
	let branch = trim('' + (C.gh_branch || 'main')), path = trim('' + (C.gh_path || 'cfip/last.json'));
	let api = 'https://api.github.com/repos/' + repo + '/contents/' + path;
	let hdr = ' -H ' + sq('Authorization: Bearer ' + tk) + ' -H ' + sq('Accept: application/vnd.github+json') + ' -H ' + sq('X-GitHub-Api-Version: 2022-11-28');
	let j = {};
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	let slim = { time: time(), ok: rc == 0, dns: (j && j.dns) || [], pool: (j && j.pool) || [], history: runhist_load() };
	writefile(TMP + '/gh_payload.json', sprintf('%J', slim));
	let b64 = trim(sh('base64 -w0 < ' + sq(TMP + '/gh_payload.json') + ' 2>/dev/null'));
	if (b64 == '') { log('GitHub 同步失败：结果文件编码为空'); return; }
	let oldsha = '';
	let cur = sh('curl -fsS -m 12 ' + sq(api + '?ref=' + branch) + hdr + ' 2>/dev/null');
	try { let o = json(cur || '{}'); if (type(o) == 'object' && o && o.sha) oldsha = '' + o.sha; } catch (e) {}
	let body = { message: 'cfip: update ' + path, content: b64, branch: branch };
	if (oldsha != '') body.sha = oldsha;
	writefile(TMP + '/gh_body.json', sprintf('%J', body));
	let out = sh('curl -fsS -m 20 -X PUT ' + sq(api) + hdr + ' -H ' + sq('Content-Type: application/json') + ' --data-binary @' + sq(TMP + '/gh_body.json') + ' >/dev/null 2>&1 && echo OK');
	if (index(out, 'OK') >= 0) log('GitHub 同步成功：' + repo + '/' + path);
	else log('GitHub 同步失败：' + repo + '/' + path + '（请检查 gh_token / gh_repo / 网络）');
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "04-gh-sync: dispatch anchor not found\n" unless $nr == 1;

my $old = "try { ov_notify(loadcfg(), 'run', rc); } catch (e) { log('通知发送异常: ' + e); } }";
my $new = "try { ov_notify(loadcfg(), 'run', rc); } catch (e) { log('通知发送异常: ' + e); } try { ov_ghsync(loadcfg(), rc); } catch (e) { log('GitHub 同步异常: ' + e); } }";
my $nh = ($s =~ s/\Q$old\E/$new/);
die "04-gh-sync: run hook anchor not found\n" unless $nh == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
