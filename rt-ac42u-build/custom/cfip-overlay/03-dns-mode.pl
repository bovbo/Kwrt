#!/usr/bin/perl
# CFIP overlay 03: multi-IP DNS mode (single/multi + max_records cap).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "function ranges_for(C, fam) {\n";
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

my $fams_old = "\tif (C.use_v4 == '1') push(fams, { name: 'v4', count: int(num(C.v4_count, 4)), ranges: ranges_for(C, 'v4') });\n"
    . "\tif (C.use_v6 == '1') push(fams, { name: 'v6', count: int(num(C.v6_count, 4)), ranges: ranges_for(C, 'v6') });\n";
my $fams_new = "\tif (C.use_v4 == '1') push(fams, { name: 'v4', count: ov_dns_want(C, 'v4'), ranges: ranges_for(C, 'v4') });\n"
    . "\tif (C.use_v6 == '1') push(fams, { name: 'v6', count: ov_dns_want(C, 'v6'), ranges: ranges_for(C, 'v6') });\n";
my $nf = ($s =~ s/\Q$fams_old\E/$fams_new/);
die "03-dns-mode: fams count anchor not found\n" unless $nf == 1;

my $log_old = "join('、', map(targets, (t) => t.name + (t.v4 && t.v6 ? '' : (t.v4 ? '[仅A]' : '[仅AAAA]')))), int(num(C.v4_count, 4))));\n";
my $log_new = "join('、', map(targets, (t) => t.name + (t.v4 && t.v6 ? '' : (t.v4 ? '[仅A]' : '[仅AAAA]')))), ov_dns_want(C, 'v4')));\n";
my $nl = ($s =~ s/\Q$log_old\E/$log_new/);
die "03-dns-mode: summary count anchor not found\n" unless $nl == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
