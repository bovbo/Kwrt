#!/usr/bin/perl
# CFIP overlay 09: multi-stream download (1-16 streams, explicit cap option).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_STREAM: multi-stream download aggregation (1-16 streams) */
function ov_stream_cap(C) {
	let cap = int(num(C.stream_cap, 16));
	if (cap < 1) cap = 1;
	if (cap > 16) cap = 16;
	let n = int(num(C.speed_connections, 8));
	if (n < 1) n = 1;
	if (n > cap) n = cap;
	return n;
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "09-multi-stream: dispatch anchor not found\n" unless $nr == 1;

my $old = "\tlet count = int(bnum(C.speed_connections, 1, 16, 8) * factor); if (count < 1) count = 1;\n";
my $new = "\tlet count = int(ov_stream_cap(C) * factor); if (count < 1) count = 1; if (count > 16) count = 16;\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "09-multi-stream: count anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
