#!/usr/bin/perl
# CFIP overlay 10: adaptive measurement modes (off / shadow / guarded).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $old = "\tlet v = [sc_hi(C, e.mbps, cap), sc_lo(C, e.ms, lref), null, null, null, null, (e.sni_pass != null ? sni_score(e.sni_pass, e.sni_total) : null)];\n";
my $new = $old
    . "\t/* LEE_CFIP_OVERLAY_ADAPTIVE: shadow uses pre-speed fields only; guarded requires full audit evidence */\n"
    . "\tlet ov_am = lc(trim('' + (C.adaptive_mode || 'off')));\n"
    . "\tif (ov_am == 'shadow') { v[0] = null; v[4] = null; }\n"
    . "\telse if (ov_am == 'guarded') { if (e.mbps == null || e.ms == null) return 0; }\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "10-adaptive: score_ent anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
