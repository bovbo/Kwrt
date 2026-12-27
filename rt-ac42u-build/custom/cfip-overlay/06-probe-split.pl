#!/usr/bin/perl
# CFIP overlay 06: probe/download separation (probe via probe_host /cdn-cgi/trace, download via speed.cloudflare.com).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $old = "    c.strict_probe = '1';\n";
my $new = $old
    . "    /* LEE_CFIP_OVERLAY_PROBE_SPLIT: probe host stays on the zero-download trace probe; download host stays separate */\n"
    . "    let ov_ps = trim('' + (c.probe_separation == null ? '' : c.probe_separation));\n"
    . "    if (ov_ps == '' || ov_ps == '1' || ov_ps == 'true' || ov_ps == 'on' || ov_ps == 'yes' || ov_ps == 'TRUE' || ov_ps == 'ON' || ov_ps == 'YES') {\n"
    . "        c.strict_probe = '1'; c.dl_guard = '1';\n"
    . "        if (!c.host || c.host == c.probe_host) c.host = 'speed.cloudflare.com';\n"
    . "    }\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "06-probe-split: anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
