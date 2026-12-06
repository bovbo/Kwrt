#!/bin/sh
# Internal job runner; NOT listed in browser file.exec ACL.
umask 077
D=/tmp/homeproxy-netq
[ -d "$D/lock" ] || exit 1
echo $$ > "$D/lock/pid"
trap 'rm -f "$D/lock/pid"; rmdir "$D/lock" 2>/dev/null || :' EXIT
timeout 30 ucode /etc/homeproxy/scripts/hp-netq.uc run
