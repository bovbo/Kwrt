#!/bin/sh
# Ensure one daily China CIDR refresh without altering subscription schedules.
set -eu
CRON_FILE=${HP_CN_CRON_FILE:-/etc/crontabs/root}
LOCK=${HP_CN_CRON_LOCK:-/var/run/homeproxy-cn-schedule.lock}
CRON_INIT=${HP_CN_CRON_INIT:-/etc/init.d/cron}
SCRIPT=${HP_CN_UPDATE_SCRIPT:-/etc/homeproxy/scripts/update_crond.sh}
MARK='#homeproxy_cn_daily_v2'
mkdir -p "$(dirname "$CRON_FILE")" "$(dirname "$LOCK")"
[ ! -L "$CRON_FILE" ] && [ ! -L "$LOCK" ] || exit 1
exec 200>"$LOCK"
flock -n 200 >/dev/null 2>&1 || exit 0
[ ! -e "$CRON_FILE" ] || [ -f "$CRON_FILE" ] || exit 1
if [ -f "$CRON_FILE" ] && grep -Fq "$MARK" "$CRON_FILE"; then exit 0; fi
T=$(mktemp "${CRON_FILE}.hp-cn.XXXXXX") || exit 1
trap 'rm -f "$T"' EXIT HUP INT TERM
[ ! -f "$CRON_FILE" ] || cat "$CRON_FILE" > "$T"
# A separating newline is harmless even when the original already ended in one.
printf '\n23 4 * * * %s >/dev/null 2>&1 %s\n' "$SCRIPT" "$MARK" >> "$T"
chmod 0600 "$T"
mv -f "$T" "$CRON_FILE"
if [ -x "$CRON_INIT" ]; then "$CRON_INIT" reload >/dev/null 2>&1 || "$CRON_INIT" restart >/dev/null 2>&1 || :; fi
