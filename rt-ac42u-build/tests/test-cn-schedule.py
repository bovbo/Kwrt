#!/usr/bin/env python3
"""Run the production scheduler with BusyBox using an isolated crontab."""
import os, pathlib, subprocess, tempfile
ROOT=pathlib.Path(__file__).resolve().parents[1]
SCRIPT=ROOT/'custom/homeproxy-cn-schedule.sh'
with tempfile.TemporaryDirectory(prefix='hp-cn-cron-') as tmp:
 d=pathlib.Path(tmp); crontab=d/'root'; lock=d/'lock'; cron_init=d/'cron-init'
 cron_init.write_text('#!/bin/sh\nprintf x >> "$HP_CN_TEST_RELOAD_COUNT"\n');cron_init.chmod(0o755)
 env=dict(os.environ,HP_CN_CRON_FILE=str(crontab),HP_CN_CRON_LOCK=str(lock),HP_CN_CRON_INIT=str(cron_init),HP_CN_TEST_RELOAD_COUNT=str(d/'reloads'))
 def apply():return subprocess.run(['busybox','ash',str(SCRIPT)],env=env,capture_output=True,text=True)
 original='1 2 * * * /existing-task #keep-existing' # deliberately no final newline
 crontab.write_text(original)
 result=apply();assert result.returncode==0,(result.stdout,result.stderr)
 output=crontab.read_text();assert original in output and output.count('#homeproxy_cn_daily_v2')==1
 assert '23 4 * * * /etc/homeproxy/scripts/update_crond.sh >/dev/null 2>&1 #homeproxy_cn_daily_v2' in output
 result=apply();assert result.returncode==0 and crontab.read_text()==output
 assert (d/'reloads').read_text()=='x'
 crontab.unlink();(d/'target').write_text('do not alter');crontab.symlink_to(d/'target')
 assert apply().returncode!=0 and (d/'target').read_text()=='do not alter'
 print('PASS CN daily schedule: existing cron preserved, idempotence, reload once, symlink rejected')
