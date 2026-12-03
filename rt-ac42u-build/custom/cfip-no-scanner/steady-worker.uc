#!/usr/bin/ucode
'use strict';
/* A streaming counter, not an IP scanner. One fixed-IP curl connection.
 * Only 16 KiB is buffered; no response body is written to /tmp.
 * Boundary-crossing blocks are discarded rather than credited to steady state. */
import { popen, readfile, unlink } from 'fs';
function sq(s) { return "'" + replace('' + s, "'", "'\\''") + "'"; }
function mono() { let t = clock(true); return t[0] + t[1] / 1000000000.0; }
let ip = ARGV[0], host = ARGV[1], port = +ARGV[2], warm = +ARGV[3] / 1000.0;
let duration = +ARGV[4] / 1000.0, cap = +ARGV[5], meta = ARGV[6], epoch = +ARGV[7];
if (!match(ip || '', /^[0-9a-fA-F:.]+$/) || !match(host || '', /^t[0-3]\.speed\.cloudflare\.com$/) ||
    port < 49152 || port > 65535 || warm < 0 || warm > 9 || duration < 1 || duration > 10 || cap < 1 || cap > 200000000 || !(epoch > 0)) exit(2);
let resolve = host + ':443:' + (index(ip, ':') >= 0 ? '[' + ip + ']' : ip);
let cmd = "curl --silent --show-error --fail --http1.1 --noproxy '*' --proxy '' --proto '=https'" +
    ' --connect-timeout 3 --max-filesize ' + cap + ' --max-time ' + (warm + duration + 3) + ' --local-port ' + port +
    ' --resolve ' + sq(resolve) + ' --dump-header ' + sq(meta + '.headers') +
    ' --write-out ' + sq('%{stderr}CFIP_META %{http_code} %{size_download} %{remote_ip}\n') +
    ' ' + sq('https://' + host + '/__down?bytes=' + cap) + ' 2>' + sq(meta);
/* All workers receive the same monotonic epoch: their measurement windows
 * overlap exactly; summing independent non-overlapping bursts is forbidden. */
let p = popen(cmd, 'r'), total = 0, measured = 0, first = null, previous = null, cutoff = epoch + warm, end = epoch + warm + duration, last = null;
if (!p) exit(1);
while (true) {
    let chunk = p.read(16384), t = mono();
    if (!length(chunk)) { if (first != null) last = t; break; }
    let n = length(chunk); total += n;
    if (first == null) first = t;
    if (previous != null && previous >= cutoff && t <= end) measured += n;
    previous = t; last = t;
    if (t >= end || total >= cap) break;
}
let rc = p.close();
let text = readfile(meta) || '', m = match(text, /CFIP_META ([0-9]+) ([0-9]+) ([^\s]+)/);
let status = m ? +m[1] : 0;
/* Only a length-delimited response can enforce the per-worker payload cap on
 * older router curl versions. The reader also closes at cap as a second guard. */
let headers = readfile(meta + '.headers') || '';
let cl = match(lc(headers), /\r?\ncontent-length:\s*([0-9]+)/);
let bytes = m ? +m[2] : total;
let span = first == null ? 0 : (last < end ? last : end) - cutoff;
if (span < 0) span = 0;
let ok = status == 200 && cl && +cl[1] <= cap && (rc == 0 || rc == 28 || rc == 23) &&
    measured > 0 && span >= (duration < 2 ? duration * 0.5 : 1) && total <= cap;
print(sprintf('%J\n', { ok: !!ok, status: status, bytes: bytes > total ? bytes : total, steady_bytes: measured,
    seconds: span, mbps: ok ? measured * 8.0 / span / 1000000 : 0, host: host, rc: rc,
    cap_limited: total >= cap, error: ok ? '' : '连接失败、HTTP 非 200、载荷不合规或稳态样本不足' }));
unlink(meta); unlink(meta + '.headers');
