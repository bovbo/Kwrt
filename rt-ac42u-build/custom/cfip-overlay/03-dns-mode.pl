#!/usr/bin/perl
# CFIP overlay 03: multi-IP DNS mode (single/multi + max_records cap).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_DNS_MODE: single record or top-N records, capped by max_records */
function ov_dns_want(C, fam) {
	let n = fam == 'v6' ? int(num(C.v6_count, 4)) : int(num(C.v4_count, 4));
	if (n < 1) n = 1;
	if (lc('' + (C.dns_mode || 'multi')) == 'single') return 1;
	let mx = int(num(C.max_records, 0));
	if (mx > 0 && n > mx) n = mx;
	return n;
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "03-dns-mode: dispatch anchor not found\n" unless $nr == 1;

my $old = "\t\tlet wantn = { v4: int(num(C.v4_count, 4)), v6: int(num(C.v6_count, 4)) };\n";
my $new = "\t\tlet wantn = { v4: ov_dns_want(C, 'v4'), v6: ov_dns_want(C, 'v6') };\n";
my $nw = ($s =~ s/\Q$old\E/$new/);
die "03-dns-mode: wantn anchor not found\n" unless $nw == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
