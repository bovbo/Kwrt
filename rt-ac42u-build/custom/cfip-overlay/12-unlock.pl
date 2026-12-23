#!/usr/bin/perl
# CFIP overlay 12: ProxyIP / media unlock probe hook (calls /usr/bin/cfip-unlock after run).
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_UNLOCK: optional ProxyIP / media unlock probe after run */
function ov_unlock_run(C, rc) {
	if (!flag(C.unlock_on, false)) return;
	if (!stat('/usr/bin/cfip-unlock')) return;
	let out = trim(sh(sq('/usr/bin/cfip-unlock') + ' 2>&1'));
	log('媒体解锁探测：' + (out || '已执行'));
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "12-unlock: dispatch anchor not found\n" unless $nr == 1;

my $old = "try { ov_rill_learn(loadcfg(), rc); } catch (e) { log('Rill 学习异常: ' + e); } }";
my $new = "try { ov_rill_learn(loadcfg(), rc); } catch (e) { log('Rill 学习异常: ' + e); } try { ov_unlock_run(loadcfg(), rc); } catch (e) { log('媒体解锁探测异常: ' + e); } }";
my $n = ($s =~ s/\Q$old\E/$new/);
die "12-unlock: run hook anchor not found\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
