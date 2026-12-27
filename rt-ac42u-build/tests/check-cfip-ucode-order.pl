#!/usr/bin/perl
# Verify that every overlay helper function (ov_*) is defined before its first
# reference. ucode resolves top-level bindings in source order, so a helper
# called from an earlier function fails at runtime even if `ucode -c` passes.
use strict;
use warnings;
my $f = shift or die "usage: $0 <patched cfip>\n";
local $/;
open my $h, '<:raw', $f or die "open $f: $!\n";
my $s = <$h>;
close $h;
my @names = ($s =~ /^function\s+(ov_[A-Za-z0-9_]+)\s*\(/mg);
die "no overlay helper functions found in $f\n" unless @names;
for my $n (@names) {
    my $def = index($s, "function $n(");
    my $first = index($s, "$n(");
    die "overlay helper $n is referenced before its definition\n" if $def < 0 || $first < $def + 9;
}
print "ucode helper order OK (" . scalar(@names) . " functions)\n";
