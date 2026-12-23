#!/usr/bin/perl
# CFIP overlay 05: TLS-aware health check with an explicit SNI (ClientHello) in the monitor pass.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $old = "\tif (!length(fallback_hosts) && domain_valid(C.probe_host)) push(fallback_hosts, lc(C.probe_host));\n";
my $new = $old
    . "\t/* LEE_CFIP_OVERLAY_TLS_MON: TLS-aware health check adds an explicit SNI for the strict ClientHello probe */\n"
    . "\tlet ov_tls_sni = lc(trim('' + (C.mon_tls_sni || '')));\n"
    . "\tif (domain_valid(ov_tls_sni) && index(fallback_hosts, ov_tls_sni) < 0) push(fallback_hosts, ov_tls_sni);\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "05-tls-monitor: anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
