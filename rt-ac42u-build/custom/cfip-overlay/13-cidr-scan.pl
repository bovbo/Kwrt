#!/usr/bin/perl
# CFIP overlay 13: custom ASN CIDR scan ranges appended to the scan scope.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_CIDR: append custom ASN CIDR ranges (IPv4 / IPv6 mixed) to scan scope */
function ov_custom_cidrs(C, fam, ranges) {
	let raw = trim('' + (C.scan_cidrs || ''));
	if (raw == '') return ranges;
	let seen = {}, out = [];
	for (let c in ranges) if (!exists(seen, c)) { seen[c] = true; push(out, c); }
	let added = 0;
	for (let c in split(replace(raw, /[^0-9a-fA-F:.\/]+/g, ' '), ' ')) {
		if (c == '') continue;
		let v6 = index(c, ':') >= 0;
		if ((fam == 'v6') != v6) continue;
		if (!match(c, /^[0-9a-fA-F:.]+(\/[0-9]{1,3})?$/)) continue;
		if (!exists(seen, c)) { seen[c] = true; push(out, c); added++; }
	}
	if (added) log('lee 叠加：追加 ' + added + ' 个自定义 ASN/CIDR 网段（' + fam + '）');
	return out;
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "13-cidr-scan: dispatch anchor not found\n" unless $nr == 1;

my $o1 = "\tif (C.scope != 'all') return ov_expand24(C, fam, off);\n";
my $n1 = "\tif (C.scope != 'all') return ov_custom_cidrs(C, fam, ov_expand24(C, fam, off));\n";
my $c1 = ($s =~ s/\Q$o1\E/$n1/);
die "13-cidr-scan: scope anchor not found\n" unless $c1 == 1;

my $o2 = "\treturn ov_expand24(C, fam, out);\n";
my $n2 = "\treturn ov_custom_cidrs(C, fam, ov_expand24(C, fam, out));\n";
my $c2 = ($s =~ s/\Q$o2\E/$n2/);
die "13-cidr-scan: return anchor not found\n" unless $c2 == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
