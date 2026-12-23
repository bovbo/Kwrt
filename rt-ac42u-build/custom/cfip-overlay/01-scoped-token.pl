#!/usr/bin/perl
# CFIP overlay 01: Scoped API Token (DNS:Edit) preferred, fall back to global key.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;
my $old = "    c.strict_probe = '1';\n";
my $new = $old
    . "    /* LEE_CFIP_OVERLAY_SCOPED_TOKEN: prefer scoped DNS:Edit token, fall back to global key */\n"
    . "    if (trim('' + (c.api_token_scoped || '')) != '') c.api_token = trim('' + c.api_token_scoped);\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "01-scoped-token: anchor not found\n" unless $n == 1;
open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
