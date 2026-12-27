#!/usr/bin/perl
# CFIP overlay 11: Rill shadow candidate learner (bounded auxiliary ranking signal).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "function score_ent(C, e) {\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_RILL: learn candidates that reached DNS from past runs (shadow signal only) */
let OV_RILL = null;
function ov_rill_load() {
	if (OV_RILL !== null) return OV_RILL;
	OV_RILL = {};
	try {
		let j = json(readfile(DIR + '/rill.json') || '{}');
		if (type(j) == 'object' && j) OV_RILL = j;
	} catch (e) {}
	return OV_RILL;
}
function ov_rill_learn(C, rc) {
	if (!flag(C.rill_on, true) || rc != 0) return;
	let j = {};
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	let rj = ov_rill_load();
	if (type(rj) != 'object' || !rj) rj = {};
	let ips = {};
	if (type(rj.ips) == 'object' && rj.ips) ips = rj.ips;
	let n = 0;
	for (let d in (j && j.dns) || []) for (let fam in ['v4', 'v6']) for (let ip in d[fam] || []) {
		ips[ip] = int(ips[ip] || 0) + 1;
		n++;
	}
	let keys_ = sort(keys(ips), (a, b) => ips[b] - ips[a]);
	let mx = int(num(C.rill_max, 200));
	if (mx < 10) mx = 10;
	let out = {};
	for (let k = 0; k < length(keys_) && k < mx; k++) out[keys_[k]] = ips[keys_[k]];
	rj.updated = time(); rj.ips = out; rj.count = length(keys(out));
	writefile(DIR + '/rill.json', sprintf('%J', rj));
	OV_RILL = rj;
	if (n) log('Rill 候选学习：本轮记录 ' + n + ' 个在用 IP，累计 ' + rj.count + ' 个（只作排序辅助信号）');
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "11-rill: dispatch anchor not found\n" unless $nr == 1;

my $old = "\treturn tot > 0 ? acc / tot : 0;\n";
my $new = <<'UC';
	let ov_base = tot > 0 ? acc / tot : 0;
	/* LEE_CFIP_OVERLAY_RILL: bounded shadow learner bonus (max +5%), never bypasses safety */
	let ov_rw = 0;
	try {
		let rj = ov_rill_load();
		if (rj && rj.ips && rj.ips[e.ip] != null) ov_rw = clamp01(int(rj.ips[e.ip]) / 10.0);
	} catch (err) {}
	return clamp01(ov_base * (1 + 0.05 * ov_rw));
UC
my $n = ($s =~ s/\Q$old\E/$new/);
die "11-rill: score anchor not found\n" unless $n == 1;

my $hook_old = "try { ov_ghsync(loadcfg(), rc); } catch (e) { log('GitHub 同步异常: ' + e); } }";
my $hook_new = "try { ov_ghsync(loadcfg(), rc); } catch (e) { log('GitHub 同步异常: ' + e); } try { ov_rill_learn(loadcfg(), rc); } catch (e) { log('Rill 学习异常: ' + e); } }";
my $nh = ($s =~ s/\Q$hook_old\E/$hook_new/);
die "11-rill: run hook anchor not found\n" unless $nh == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
