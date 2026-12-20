#!/usr/bin/env node
// Unit checks for hpBypassText (HP_CN_NEVER_CORE_UI_V1 / HP_BYPASS_LOCK_CHECK_V1).
// Runs with plain Node or Bun; no jsdom needed.
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert');

const layer = fs.readFileSync(path.join(__dirname, '..', 'custom', 'homeproxy-ui-layer.sh'), 'utf8');
const head = "hp_put /www/luci-static/custom-layer/homeproxy-theme.js <<'__HP_EOF__'\n";
const start = layer.indexOf(head);
assert(start >= 0, 'theme payload missing');
const bodyStart = start + head.length;
const bodyEnd = layer.indexOf('\n__HP_EOF__\n', bodyStart) + 1;
const theme = layer.slice(bodyStart, bodyEnd);
const fnStart = theme.indexOf('function hpBypassText(root){');
const fnEnd = theme.indexOf('\nfunction hpRefresh(', fnStart);
assert(fnStart >= 0 && fnEnd > fnStart, 'hpBypassText missing');
const src = theme.slice(fnStart, fnEnd);

class El {
  constructor(tag, attrs = {}, text = '') {
    Object.assign(this, { tagName: tag.toUpperCase(), type: attrs.type || '', checked: !!attrs.checked, disabled: !!attrs.disabled, textContent: text, className: attrs.class || '', attrs, children: [], parent: null });
    for (const [k, v] of Object.entries(attrs)) if (k.startsWith('data-')) this[k] = v;
  }
  setAttribute(k, v) { this.attrs[k] = String(v); }
  getAttribute(k) { return this.attrs[k] ?? null; }
  appendChild(c) { c.parent = this; this.children.push(c); return c; }
  closest(sel) { let p = this; while (p) { if (matches(p, sel)) return p; p = p.parent; } return null; }
  querySelector(sel) { for (const c of this.descendants()) if (matches(c, sel)) return c; return null; }
  descendants() { const out = []; const walk = (n) => { for (const c of n.children) { out.push(c); walk(c); } }; walk(this); return out; }
}

function matchesCompound(el, sel) {
  sel = sel.trim();
  const attrRe = /\[([a-zA-Z0-9_-]+)(\^=|\$=|\*=|=)"?([^"\]]*)"?\]/g;
  let m;
  while ((m = attrRe.exec(sel))) {
    const [, name, op, val] = m;
    const actual = name === 'id' ? (el.attrs.id || '') : name === 'name' ? (el.attrs.name || '') : name === 'data-name' ? (el.attrs['data-name'] || '') : (el.attrs[name] || '');
    if (op === '=' && actual !== val) return false;
    if (op === '$=' && !actual.endsWith(val)) return false;
    if (op === '*=' && !actual.includes(val)) return false;
    if (op === '^=' && !actual.startsWith(val)) return false;
  }
  const withoutAttrs = sel.replace(attrRe, '');
  const classes = [...withoutAttrs.matchAll(/\.([a-zA-Z0-9_-]+)/g)].map((x) => x[1]);
  const idMatch = /#([a-zA-Z0-9_-]+)/.exec(withoutAttrs);
  const tag = (withoutAttrs.match(/^([a-zA-Z][a-zA-Z0-9]*)/) || [])[1];
  if (tag && el.tagName !== tag.toUpperCase()) return false;
  if (idMatch && el.attrs.id !== idMatch[1]) return false;
  for (const c of classes) if (!String(el.className || '').split(/\s+/).includes(c)) return false;
  return true;
}

function matches(el, selector) {
  return selector.split(',').some((s) => matchesCompound(el, s));
}

function makeDoc(lang, row, input) {
  const doc = {
    documentElement: { lang },
    createElement(tag) { return new El(tag); },
    _root: new El('div'),
  };
  if (row) {
    doc._root.appendChild(row);
    if (input) {
      const field = new El('div', { class: 'cbi-value-field' });
      field.appendChild(input);
      row.appendChild(field);
    }
  }
  doc.querySelector = (s) => doc._root.querySelector(s);
  return doc;
}

function run(doc, root) {
  const factory = new Function('window', 'document', src + '\nreturn hpBypassText;');
  const fn = factory({ console: { warn: () => {} } }, doc);
  fn(root);
}

// 1. Row by data-name, checkbox by name: locked, description replaced (zh).
{
  const inp = new El('input', { type: 'checkbox', name: 'cbid.homeproxy.config.bypass_china_ip', id: 'cbi-homeproxy-config-bypass_china_ip', checked: false });
  const row = new El('div', { class: 'cbi-value', 'data-name': 'bypass_china_ip' });
  const desc = new El('div', { class: 'cbi-value-description' }, '旧说明');
  row.appendChild(desc);
  const doc = makeDoc('zh-CN', row, inp);
  run(doc, doc._root);
  assert.strictEqual(inp.checked, true, 'checkbox must be checked');
  assert.strictEqual(inp.disabled, true, 'checkbox must be disabled');
  assert.strictEqual(row.getAttribute('data-hp-bypass-lock'), 'locked');
  assert.ok(desc.textContent.includes('固定开启'), desc.textContent);
  console.log('PASS bypass: data-name row locked, Chinese description replaced');
}

// 2. Row with id cbi-homeproxy-config-bypass_china_ip, English page, input found by id suffix.
{
  const inp = new El('input', { type: 'checkbox', id: 'cbid.homeproxy.config.bypass_china_ip', name: 'cbid.homeproxy.config.bypass_china_ip' });
  const row = new El('div', { class: 'cbi-value', id: 'cbi-homeproxy-config-bypass_china_ip' });
  const doc = makeDoc('en', row, inp);
  run(doc, doc._root);
  assert.strictEqual(inp.checked, true);
  assert.strictEqual(inp.disabled, true);
  assert.strictEqual(row.getAttribute('data-hp-bypass-lock'), 'locked');
  const desc = row.querySelector('.cbi-value-description');
  assert.ok(desc && desc.textContent.includes('Fixed on in Bypass mainland China'), desc && desc.textContent);
  console.log('PASS bypass: id row locked, English description replaced');
}

// 3. Row present but checkbox missing: marked missing and no crash.
{
  const row = new El('div', { class: 'cbi-value', 'data-name': 'bypass_china_ip' });
  const doc = makeDoc('zh-CN', row, null);
  run(doc, doc._root);
  assert.strictEqual(row.getAttribute('data-hp-bypass-lock'), 'missing');
  console.log('PASS bypass: missing checkbox is marked data-hp-bypass-lock=missing');
}

// 4. Unrelated page: untouched, no attribute added.
{
  const doc = makeDoc('en', null, null);
  const row = new El('div', { class: 'cbi-value', 'data-name': 'other' });
  doc._root.appendChild(row);
  run(doc, doc._root);
  assert.strictEqual(row.getAttribute('data-hp-bypass-lock'), null);
  console.log('PASS bypass: unrelated page untouched');
}
