#!/usr/bin/perl
# CFIP overlay 08: reject dead / error-1034 candidates with a direct /cdn-cgi/trace check before DNS write.
use strict;
use warnings;
my $f = shift or die "usage: $0 <cfip>\n";
local $/;
open my $r, '<:raw', $f or die "open $f: $!\n";
my $s = <$r>;
close $r;

my $anchor = "let cmd = ARGV[0] || 'status';\n";
my $funcs = <<'UC';
/* LEE_CFIP_OVERLAY_TRACE1034: direct trace check rejects error 1034 / dead candidates */
function ov_trace_ok(C, ip) {
	let host = C.probe_host || C.host || 'speed.cloudflare.com';
	let port = '' + (C.probe_port || '443');
	let rip = index(ip, ':') >= 0 ? '[' + ip + ']' : ip;
	let out = sh('CFIP_MARK=' + sq(C.mark) + ' curl -fsS -m 6 --resolve ' + sq(host + ':' + port + ':' + rip) +
		' ' + sq('https://' + host + '/cdn-cgi/trace') + ' 2>/dev/null');
	if (index(lc(out), '1034') >= 0) return false;
	return index(out, 'ip=') >= 0 && index(out, 'colo=') >= 0;
}

UC
my $nr = ($s =~ s/\Q$anchor\E/$funcs$anchor/);
die "08-trace1034: dispatch anchor not found\n" unless $nr == 1;

my $old = <<'UC';
		if (exists(have, r.content)) { log('  DNS 存在重复内容，保留原记录并提示人工检查：' + name); return false; }
		have[r.content] = r.id;
	}
	for (let ip in ips) want[ip] = true;
UC
my $new = <<'UC';
		if (exists(have, r.content)) { log('  DNS 存在重复内容，保留原记录并提示人工检查：' + name); return false; }
		have[r.content] = r.id;
	}
	/* LEE_CFIP_OVERLAY_TRACE1034: drop error-1034 / dead candidates before writing DNS */
	if (flag(C.trace_reject_1034, false)) {
		let alive = [];
		for (let ip in ips) {
			if (ov_trace_ok(C, ip)) push(alive, ip);
			else log('  ✗ ' + ip + ' /cdn-cgi/trace 接入检测失败或 1034，剔除不写 DNS');
		}
		ips = alive;
	}
	for (let ip in ips) want[ip] = true;
UC
my $n = ($s =~ s/\Q$old\E/$new/);
die "08-trace1034: syncdns anchor not found or not unique\n" unless $n == 1;

open my $w, '>:raw', $f or die "write $f: $!\n";
print $w $s;
close $w;
