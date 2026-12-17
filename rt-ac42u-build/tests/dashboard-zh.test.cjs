'use strict';
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const assert = require('node:assert/strict');
const { JSDOM } = require('jsdom');

const root = path.resolve(__dirname, '..');
const source = fs.readFileSync(path.join(root, 'custom', 'homeproxy-dashboard-zh.sh'), 'utf8');
const match = source.match(/cat > "\$T\/dashboard-display-zh\.js" <<'JAVASCRIPT'\n([\s\S]*?)\nJAVASCRIPT/);
assert.ok(match, 'Dashboard translation JavaScript heredoc exists');
const script = match[1];

const names = {
  tokens: {
    'main-out': '主节点',
    'Google': '谷歌服务',
    'YouTube': '油管视频',
    'google': '谷歌服务',
    'youtube': '油管视频',
    'Running': '运行中'
  },
  outbounds: {
    'main-out': '主节点',
    'app-Muse AI-hp_muse-out': 'Muse AI',
    'app-google-out': '谷歌专用组',
    'app-Name+(测试)-section-out': '带特殊字符的自定义服务'
  }
};

async function createDashboard() {
  const dom = new JSDOM(`<!doctype html><html><body>
    <div id="root">
      <p id="generic">Running</p>
      <p id="google-label">Google</p>
      <p id="youtube-label">YouTube</p>
      <a id="link-label" href="https://example.com/">Google</a>
      <p id="url">https://www.google.com/youtube</p>
      <p id="domain">youtube.com</p>
      <p id="path">https://example.com/app-google-out</p>
      <p id="main-combined">main-out URLTest 117 ms</p>
      <p id="combined">app-google-out URLTest 117 ms</p>
      <p id="muse-combined">app-Muse AI-hp_muse-out URLTest 88 ms</p>
      <p id="special">app-Name+(测试)-section-out</p>
      <p id="not-boundary">prefix-app-google-out</p>
      <p id="suffix-boundary">app-google-out.example.com</p>
      <p id="slash-boundary">app-google-out/path</p>
      <div class="node-name"><span id="node-name">google</span></div>
      <div class="proxy-name"><span id="proxy-name">app-google-out</span></div>
      <button class="GroupsView_groupItem__a1b2c" title="Google"><span class="GroupsView_itemTag__a1b2c" id="real-node-name">Google</span><span class="GroupsView_itemMeta__a1b2c" id="group-ui-meta">Running</span></button>
      <div class="GroupsView_itemMenuTag__a1b2c" id="menu-node-name">YouTube</div>
      <pre id="raw">google app-google-out</pre>
      <input id="input" value="google">
      <textarea id="textarea">youtube</textarea>
    </div>
  </body></html>`, {
    url: 'http://router/dashboard/',
    runScripts: 'outside-only',
    pretendToBeVisual: true
  });
  async function waitFor(pred, timeoutMs = 2000) {
    const deadline = Date.now() + timeoutMs;
    while (!pred()) {
      if (Date.now() > deadline) throw new Error('Timed out waiting for dashboard translation');
      await new Promise(resolve => setTimeout(resolve, 10));
    }
  }
  dom.waitFor = waitFor;
  dom.window.setInterval = () => 0;
  dom.window.fetch = async () => ({ ok: true, json: async () => names });
  dom.window.requestAnimationFrame = (cb) => dom.window.setTimeout(cb, 0);
  dom.window.eval(script);
  await waitFor(() => dom.window.document.querySelector('#generic').textContent === '运行中');
  return dom;
}

test('generic labels match exact text only; URLs, domains and paths are unchanged', async () => {
  const dom = await createDashboard();
  const d = dom.window.document;
  assert.equal(d.querySelector('#generic').textContent, '运行中');
  assert.equal(d.querySelector('#google-label').textContent, '谷歌服务');
  assert.equal(d.querySelector('#youtube-label').textContent, '油管视频');
  assert.equal(d.querySelector('#link-label').textContent, '谷歌服务');
  assert.equal(d.querySelector('#url').textContent, 'https://www.google.com/youtube');
  assert.equal(d.querySelector('#domain').textContent, 'youtube.com');
  assert.equal(d.querySelector('#path').textContent, 'https://example.com/app-google-out');
  dom.window.close();
});

test('outbound tags use restricted boundaries and escape custom regex characters', async () => {
  const dom = await createDashboard();
  const d = dom.window.document;
  assert.equal(d.querySelector('#main-combined').textContent, '主节点 URLTest 117 ms');
  assert.equal(d.querySelector('#combined').textContent, '谷歌专用组 URLTest 117 ms');
  assert.equal(d.querySelector('#muse-combined').textContent, 'Muse AI URLTest 88 ms');
  assert.equal(d.querySelector('#special').textContent, '带特殊字符的自定义服务');
  assert.equal(d.querySelector('#not-boundary').textContent, 'prefix-app-google-out');
  assert.equal(d.querySelector('#suffix-boundary').textContent, 'app-google-out.example.com');
  assert.equal(d.querySelector('#slash-boundary').textContent, 'app-google-out/path');
  dom.window.close();
});

test('node labels, preformatted text, input values and textarea values are preserved', async () => {
  const dom = await createDashboard();
  const d = dom.window.document;
  assert.equal(d.querySelector('#node-name').textContent, 'google');
  assert.equal(d.querySelector('#proxy-name').textContent, 'app-google-out');
  assert.equal(d.querySelector('#real-node-name').textContent, 'Google');
  assert.equal(d.querySelector('#group-ui-meta').textContent, '运行中');
  assert.equal(d.querySelector('#menu-node-name').textContent, 'YouTube');
  assert.equal(d.querySelector('#raw').textContent, 'google app-google-out');
  assert.equal(d.querySelector('#input').value, 'google');
  assert.equal(d.querySelector('#textarea').value, 'youtube');
  dom.window.close();
});

test('dynamic UI labels and outbound tags are translated after insertion', async () => {
  const dom = await createDashboard();
  const d = dom.window.document;
  const generic = d.createElement('span');
  generic.textContent = 'Running';
  const outbound = d.createElement('span');
  outbound.textContent = 'app-google-out';
  d.querySelector('#root').append(generic, outbound);
  await dom.waitFor(() => generic.textContent === '运行中' && outbound.textContent === '谷歌专用组');
  assert.equal(generic.textContent, '运行中');
  assert.equal(outbound.textContent, '谷歌专用组');
  dom.window.close();
});

test('Ucode generator uses Ucode match/lc and mirrors the real outbound tag scheme', () => {
  assert.match(source, /match\(source, \/ai\.\*ipv4\|ipv4\.\*ai\/i\)/);
  assert.match(source, /defaults\[lc\(source\)\]/);
  assert.match(source, /'YouTube':'油管视频'/);
  assert.match(source, /'Google':'谷歌服务'/);
  assert.match(source, /let service = trim\('' \+ \(r\.custom_service_name \|\| ''\)\)/);
  assert.doesNotMatch(source, /\/ai\.\*ipv4\|ipv4\.\*ai\/i\.test\(source\)/);
  assert.doesNotMatch(source, /source\.toLowerCase\(\)/);
  assert.match(source, /'app-' \+ \(source == 'custom' \? \(\(service \|\| 'custom'\) \+ '-' \+ section\) : source\) \+ '-out'/);
});
