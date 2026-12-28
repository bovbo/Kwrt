use strict;
use warnings;
use Digest::SHA qw(sha256_hex);

my $sh = 'rt-ac42u-build/custom/homeproxy-ui-layer.sh';
open(my $in, '<', $sh) or die $!;
binmode($in);
local $/;
my $text = <$in>;
close($in);
binmode(STDOUT, ':encoding(UTF-8)');

sub read_file {
	my ($file) = @_;
	open(my $f, '<', $file) or die $!;
	binmode($f);
	local $/;
	my $d = <$f>;
	close($f);
	return $d;
}

sub load_diff {
	my ($file) = @_;
	my $d = read_file($file);
	$d =~ s/^--- .*?\n\+\+\+ .*?\n//;
	$d =~ s/\n+\z//;
	return $d;
}

for my $pair (
	['generate_client', '.warp-work/generate_client.diff'],
	['update_subscriptions', '.warp-work/update_subscriptions.diff'],
) {
	my ($name, $dfile) = @$pair;
	my $body = load_diff($dfile);
	my $marker = "hp_diff /etc/homeproxy/scripts/$name.uc <<'__HP_EOF__'";
	my $re = quotemeta($marker) . "\n.*?\n__HP_EOF__";
	my $count = ($text =~ s/$re/$marker\n$body\n__HP_EOF__/s);
	die "block not replaced: $name ($count)\n" unless $count == 1;
}

my %hashes = (
	'generate_client.uc' => sha256_hex(read_file('.warp-work/generate_client.uc')),
	'update_subscriptions.uc' => sha256_hex(read_file('.warp-work/update_subscriptions.uc')),
);
for my $name (keys %hashes) {
	my $re = '(patch 755 \/etc\/homeproxy\/scripts\/' . quotemeta($name) . ' [0-9a-f]{64} )[0-9a-f]{64}';
	my $count = ($text =~ s/$re/${1}$hashes{$name}/);
	die "manifest not replaced: $name ($count)\n" unless $count == 1;
}

$text =~ s/lee-20261227\.16/lee-20261227.17/g;

for my $path (
	'/www/luci-static/custom-layer/homeproxy-theme.js',
	'/www/luci-static/resources/homeproxy-theme.js',
) {
	my $q = quotemeta($path);
	my $count = 0;
	my $hash;
	$text =~ s/(hp_put $q <<'__HP_EOF__'\n)(.*?)(\n__HP_EOF__\n)/$1.$2.$3/se;
	if ($text =~ /hp_put $q <<'__HP_EOF__'\n(.*?)\n__HP_EOF__\n/s) {
		$hash = sha256_hex($1 . "\n");
		$count = ($text =~ s/(new 644 $q - )[0-9a-f]{64}/${1}$hash/);
	}
	die "theme hash not replaced: $path ($count)\n" unless $count == 1;
	print "theme $path sha256=$hash\n";
}

print "generate_client.uc sha256=$hashes{'generate_client.uc'}\n";
print "update_subscriptions.uc sha256=$hashes{'update_subscriptions.uc'}\n";

open(my $out, '>', $sh) or die $!;
binmode($out);
print $out $text;
close($out);
print "ok\n";
