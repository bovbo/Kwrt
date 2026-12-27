#!/usr/bin/perl
# CFIP overlay 15: join a dedicated cgroup v2 for direct bypass (auto/fallback to SO_MARK).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "function ranges_for(C, fam) {\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_CGROUP: move the scan process into a dedicated cgroup v2 for direct bypass */
function ov_cgroup_join(C, kind) {
	let mode = lc(trim('' + (C.bypass_mode || 'auto')));
	if (mode == 'mark' || kind == 'latencyrun' || kind == 'netqrun') return;
	if (!stat('/sys/fs/cgroup/cgroup.controllers')) return;
	if (!stat('/usr/bin/cfip-cgroup-bypass')) return;
	/* helper installs and self-tests the rule; exit 3 means it fell back to SO_MARK */
	let rc = system(sq('/usr/bin/cfip-cgroup-bypass') + ' ' + sq(C.mark || '0x2024') + ' add >/dev/null 2>&1');
	if (rc != 0 || !stat('/sys/fs/cgroup/cfip-bypass')) return;
	writefile('/sys/fs/cgroup/cfip-bypass/cgroup.procs', readlink('/proc/self') + '\n');
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "15-cgroup: dispatch anchor not found\n" unless $nr == 1;

my $old = "\tlet rc = 1;\n\ttry {\n\t\tif (kind != 'latencyrun' && kind != 'netqrun' && kind != 'heal') live_init(kind, loadcfg());\n";
my $new = "\tlet rc = 1;\n\ttry {\n\t\t/* LEE_CFIP_OVERLAY_CGROUP: join dedicated cgroup v2 when bypass_mode enables it */\n\t\ttry { ov_cgroup_join(loadcfg(), kind); } catch (e) { log('cgroup 放行跳过: ' + e); }\n\t\tif (kind != 'latencyrun' && kind != 'netqrun' && kind != 'heal') live_init(kind, loadcfg());\n";
my $n = ($s =~ s/\Q$old\E/$new/);
die "15-cgroup: engine anchor not found\n" unless $n == 1;

my $sold = "\t\t\t\tif (!match(C.mark, /^(0x0+|0+)\$/) && stat('/usr/bin/cfip-bypass')) system(sq('/usr/bin/cfip-bypass') + ' ' + sq(C.mark) + ' >/dev/null 2>&1');\n";
my $snew = $sold
    . "\t\t\t\t\t/* LEE_CFIP_OVERLAY_CGROUP: keep cgroup v2 bypass rule installed as well */\n"
    . "\t\t\t\t\tif (lc('' + (C.bypass_mode || 'auto')) != 'mark' && stat('/usr/bin/cfip-cgroup-bypass')) system(sq('/usr/bin/cfip-cgroup-bypass') + ' ' + sq(C.mark) + ' add >/dev/null 2>&1');\n";
my $ns = ($s =~ s/\Q$sold\E/$snew/);
die "15-cgroup: sched anchor not found\n" unless $ns == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
