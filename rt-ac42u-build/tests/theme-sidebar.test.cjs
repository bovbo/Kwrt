'use strict';
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');
const layer = fs.readFileSync(path.join(__dirname, '..', 'custom', 'homeproxy-ui-layer.sh'), 'utf8');
const m = layer.match(/\/\* HP_SIDEBAR_CLEAN_V2:[^\n]*\*\/\n([^\n]+)/);
assert(m, 'sidebar CSS missing');
const html = `<html class="hp-homeproxy-page"><head><style>${m[1]}</style></head><body>
<li id="page"><div class="vt-nav-row"><button id="page-arrow" class="vt-nav-expand"></button></div>
<ul id="page-list" class="vt-nav-tabs"><li class="vt-form-parent"><div class="vt-nav-row">
<a id="page-link">Node page</a><button id="form-arrow" class="vt-nav-expand"></button></div>
<ul id="form-list" class="vt-nav-tabs"><li>Node tab</li></ul></li></ul></li>
<div id="content"><div id="content-tabs" class="vt-nav-tabs">in-page tabs</div></div>
</body></html>`;
const dom = new JSDOM(html), doc = dom.window.document;
const display = id => dom.window.getComputedStyle(doc.getElementById(id)).display;
for (const id of ['page-arrow', 'page-list', 'page-link', 'content-tabs']) assert.notEqual(display(id), 'none', `${id} must stay visible`);
for (const id of ['form-arrow', 'form-list']) assert.equal(display(id), 'none', `${id} must be hidden`);
doc.documentElement.classList.remove('hp-homeproxy-page');
for (const id of ['form-arrow', 'form-list']) assert.notEqual(display(id), 'none', `${id} must be unaffected outside HomeProxy`);
console.log('PASS sidebar: form tabs hidden; page submenus, arrows, content and other pages preserved');
