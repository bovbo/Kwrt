#!/usr/bin/env node
// Rule-list hygiene check (HP_RULE_CHECK_V1).
// Fails on duplicate entries, entries already covered by a broader rule in the
// same file, malformed lines and malformed / over-broad CIDRs.
// Works with Node.js and Bun.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const LIST_DIR = path.join(ROOT, 'custom', 'homeproxy-default-lists');
const SUFFIX_LISTS = ['direct_ipv4_domain_list.txt', 'proxy_ipv4_domain_list.txt', 'direct_list.txt', 'proxy_list.txt'];
const CUSTOMSITE = 'customsite.txt';
const MANUAL_CIDR = 'china_ip_manual.txt';

const errors = [];
const warnings = [];
const stats = [];
const err = (file, line, msg) => errors.push(`${file}:${line}: ${msg}`);
const warn = (file, line, msg) => warnings.push(`${file}:${line}: ${msg}`);
const covered = (parent, child) => child === parent || child.endsWith('.' + parent);

function readLines(file) {
  return fs.readFileSync(path.join(LIST_DIR, file), 'utf8').split(/\r?\n/)
    .map((text, i) => ({ text, no: i + 1 }));
}

function normalizeName(raw) {
  return raw.trim().replace(/^\.+/, '').toLowerCase();
}

function checkSuffixList(file) {
  const seen = new Map();
  let count = 0;
  for (const { text, no } of readLines(file)) {
    const raw = text.trim();
    if (!raw || raw.startsWith('#')) continue;
    count++;
    if (/[=\s]/.test(raw)) { err(file, no, `not a plain domain suffix: ${raw}`); continue; }
    if (raw.startsWith('.')) err(file, no, `leading dot is redundant: ${raw}`);
    const d = normalizeName(raw);
    if (!/^[a-z0-9_-]+(\.[a-z0-9_-]+)*$/.test(d)) { err(file, no, `invalid domain suffix: ${raw}`); continue; }
    if (seen.has(d)) { err(file, no, `duplicate of line ${seen.get(d)}: ${d}`); continue; }
    seen.set(d, no);
  }
  const names = [...seen.keys()].sort();
  for (const d of names) {
    for (const p of names) {
      if (p === d || !covered(p, d)) continue;
      err(file, seen.get(d), `${d} is already covered by ${p} (line ${seen.get(p)})`);
      break;
    }
  }
  stats.push(`${file}: ${count} entries`);
}

function parseCidr(raw) {
  const m = /^([0-9a-fA-F:.]+)\/(\d+)$/.exec(raw);
  if (!m) return null;
  const addr = m[1], plen = Number(m[2]);
  if (addr.includes(':')) {
    const parts = addr.split('::');
    if (parts.length > 2) return null;
    const head = parts[0] ? parts[0].split(':') : [];
    const tail = parts.length === 2 && parts[1] ? parts[1].split(':') : [];
    if (head.length + tail.length > 8) return null;
    const groups = [...head, ...Array(8 - head.length - tail.length).fill('0'), ...tail];
    let value = 0n;
    for (const g of groups) {
      if (!/^[0-9a-fA-F]{1,4}$/.test(g)) return null;
      value = (value << 16n) | BigInt(parseInt(g, 16));
    }
    if (plen < 0 || plen > 128) return null;
    return { family: 6, value, plen, bits: 128 };
  }
  const quads = addr.split('.');
  if (quads.length !== 4) return null;
  let value = 0n;
  for (const q of quads) {
    if (!/^\d{1,3}$/.test(q) || Number(q) > 255) return null;
    value = (value << 8n) | BigInt(Number(q));
  }
  if (plen < 0 || plen > 32) return null;
  return { family: 4, value, plen, bits: 32 };
}

function cidrCovers(parent, child) {
  if (parent.family !== child.family || parent.plen > child.plen) return false;
  const shift = BigInt(parent.bits - parent.plen);
  return (parent.value >> shift) === (child.value >> shift);
}

function checkCidrs(file, entries, label) {
  const parsed = [];
  for (const { raw, no } of entries) {
    const net = parseCidr(raw);
    if (!net) { err(file, no, `invalid CIDR: ${raw}`); continue; }
    const min = net.family === 6 ? 16 : 8;
    if (net.plen < min) warn(file, no, `over-broad CIDR is skipped at runtime (/${net.plen}): ${raw}`);
    const hostMask = (1n << BigInt(net.bits - net.plen)) - 1n;
    if ((net.value & hostMask) !== 0n) err(file, no, `host bits are set: ${raw}`);
    parsed.push({ ...net, raw, no });
  }
  for (let i = 0; i < parsed.length; i++) {
    for (let j = 0; j < parsed.length; j++) {
      if (i === j) continue;
      const a = parsed[i], b = parsed[j];
      if (a.raw === b.raw) {
        if (j < i) err(file, a.no, `duplicate of line ${b.no}: ${a.raw}`);
      } else if (cidrCovers(a, b)) {
        err(file, b.no, `${b.raw} is already covered by ${a.raw} (line ${a.no})`);
      }
    }
  }
  stats.push(`${file}: ${label}${entries.length} CIDRs`);
}

function checkCustomsite() {
  const file = CUSTOMSITE;
  const domains = new Map(), suffixes = new Map(), keywords = new Map(), regexes = new Map(), cidrs = new Map();
  const lines = new Map();
  let count = 0;
  for (const { text, no } of readLines(file)) {
    const raw = text.trim();
    if (!raw || raw.startsWith('#')) continue;
    count++;
    if (lines.has(raw)) { err(file, no, `duplicate of line ${lines.get(raw)}: ${raw}`); continue; }
    lines.set(raw, no);
    const eq = raw.indexOf('=');
    if (eq < 0) { err(file, no, `not key=value: ${raw}`); continue; }
    const key = raw.slice(0, eq).trim(), value = raw.slice(eq + 1).trim();
    if (!value) { err(file, no, `empty value: ${raw}`); continue; }
    if (key === 'domain' || key === 'domain_suffix') {
      const d = normalizeName(value);
      if (value.startsWith('.')) err(file, no, `leading dot is redundant: ${raw}`);
      if (!/^[a-z0-9_-]+(\.[a-z0-9_-]+)*$/.test(d)) { err(file, no, `invalid domain: ${raw}`); continue; }
      (key === 'domain' ? domains : suffixes).set(d, no);
    } else if (key === 'domain_keyword') {
      if (keywords.has(value)) { err(file, no, `duplicate keyword of line ${keywords.get(value)}: ${raw}`); continue; }
      if (value.length < 5) warn(file, no, `short keyword matches many domains: ${raw}`);
      keywords.set(value, no);
    } else if (key === 'domain_regex') {
      try { new RegExp(value); } catch (e) { err(file, no, `invalid regex: ${raw}`); continue; }
      regexes.set(value, no);
    } else if (key === 'ip_cidr') {
      if (!cidrs.has(value)) cidrs.set(value, []);
      cidrs.get(value).push({ raw: value, no });
    } else {
      err(file, no, `unknown rule key: ${key}`);
    }
  }
  for (const [d, no] of domains) {
    for (const [s, sno] of suffixes) if (covered(s, d)) { err(file, no, `domain=${d} is covered by domain_suffix=${s} (line ${sno})`); break; }
    for (const [k, kno] of keywords) if (d.includes(k)) { err(file, no, `domain=${d} is covered by domain_keyword=${k} (line ${kno})`); break; }
  }
  for (const [s, no] of suffixes) {
    for (const [p, pno] of suffixes) if (p !== s && covered(p, s)) { err(file, no, `domain_suffix=${s} is covered by domain_suffix=${p} (line ${pno})`); break; }
    for (const [k, kno] of keywords) if (s.includes(k)) { err(file, no, `domain_suffix=${s} is covered by domain_keyword=${k} (line ${kno})`); break; }
  }
  checkCidrs(file, [...cidrs.values()].flat(), `${count} entries, `);
  stats.push(`${file}: ${count} entries (${domains.size} domain, ${suffixes.size} suffix, ${keywords.size} keyword, ${regexes.size} regex, ${[...cidrs.values()].reduce((n, a) => n + a.length, 0)} ip_cidr)`);
}

function checkManualCidr() {
  const file = MANUAL_CIDR;
  const entries = [];
  for (const { text, no } of readLines(file)) {
    const raw = text.trim();
    if (!raw || raw.startsWith('#')) continue;
    entries.push({ raw, no });
  }
  checkCidrs(file, entries, '');
}

for (const file of SUFFIX_LISTS) checkSuffixList(file);
checkCustomsite();
checkManualCidr();

for (const s of stats) console.log('  ' + s);
for (const w of warnings) console.warn('WARN ' + w);
if (errors.length) {
  for (const e of errors) console.error('ERROR ' + e);
  console.error(`rule-list check FAILED: ${errors.length} error(s), ${warnings.length} warning(s)`);
  process.exit(1);
}
console.log(`rule-list check PASS: 0 errors, ${warnings.length} warning(s)`);
