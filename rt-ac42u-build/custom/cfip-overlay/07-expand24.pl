#!/usr/bin/perl
# CFIP overlay 07: /24 expansion of DNS-in-use IPv4 addresses, without WebSocket probes.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $old = <<'UC';
function ranges_for(C, fam) {
	let off = readlist(DIR + '/cidr_' + fam + '.txt', fam == 'v4' ? V4_DEFAULT : V6_DEFAULT);
	if (C.scope != 'all') return off;
	let seen = {}, out = [];
	for (let c in off) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	for (let c in readlist(DIR + '/cidr_all_' + fam + '.txt', [])) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	return out;
}
UC
my $new = <<'UC';
/* LEE_CFIP_OVERLAY_EXPAND24: add /24 ranges around DNS-in-use IPv4 addresses (no WebSocket) */
function ov_expand24(C, fam, ranges) {
	if (!flag(C.expand24, false) || fam != 'v4') return ranges;
	let seen = {}, out = [];
	for (let c in ranges) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	let j = {};
	try { j = json(readfile(DIR + '/last.json') || '{}'); } catch (e) {}
	let extra = 0;
	for (let d in (j && j.dns) || []) for (let ip in d.v4 || []) {
		if (!match('' + ip, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/)) continue;
		let p = replace('' + ip, /\.[0-9]+$/, '.0/24');
		if (!exists(seen, p)) { seen[p] = true; push(out, p); extra++; }
	}
	if (extra) log('lee 叠加：/24 展开追加 ' + extra + ' 个在用 IP 所在网段（零边缘脚本，不发 WebSocket）');
	return out;
}
function ranges_for(C, fam) {
	let off = readlist(DIR + '/cidr_' + fam + '.txt', fam == 'v4' ? V4_DEFAULT : V6_DEFAULT);
	if (C.scope != 'all') return ov_expand24(C, fam, off);
	let seen = {}, out = [];
	for (let c in off) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	for (let c in readlist(DIR + '/cidr_all_' + fam + '.txt', [])) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	return ov_expand24(C, fam, out);
}
UC
my $n = ($s =~ s/\Q$old\E/$new/);
die "07-expand24: ranges_for anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
