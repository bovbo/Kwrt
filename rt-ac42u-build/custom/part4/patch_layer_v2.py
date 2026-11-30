#!/usr/bin/env python3
"""Part 4 v2: no full-page re-render on subscription update (page freeze), toasts that follow
the viewport and inline status next to the clicked button."""
import pathlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
LAYER = ROOT / 'homeproxy-ui-layer.sh'
FIXJS = pathlib.Path(__file__).resolve().parent / 'import-sub-fix.js'

s = LAYER.read_text()
if 'HP_IMPORT_SUB_FIX_V2' in s:
    print('already v2'); sys.exit(0)

BEGIN = "  cat > \"$WORK/homeproxy-node-extras.js\" <<'__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__'\n"
END = "\n__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__\n"
a = s.index(BEGIN) + len(BEGIN)
b = s.index(END, a)
js = s[a:b]

def rep(old, new, count=1, where=None):
    global js
    n = js.count(old)
    if n != count:
        sys.exit(f'anchor count {n} != {count}: {old[:80]!r}')
    js = js.replace(old, new)

rep('/* HP_IMPORT_SUB_FIX_V1: import share links / subscription update robustness */',
    '/* HP_IMPORT_SUB_FIX_V1 HP_IMPORT_SUB_FIX_V2: import share links / subscription update robustness */')

# --- commit without map.save(): map.save() parses + re-renders every node grid (35 s main-thread freeze)
old_commit = js[js.index('/* Persist pending UI edits'):js.index('function hpQueueNotice(text)')]
new_commit = r"""/* Persist pending UI edits (e.g. a just-typed subscription URL) and commit them, because the
   background updater only reads the committed /etc/config/homeproxy. Only the options of the
   subscription section are parsed: map.save() would parse and re-render every node grid, which
   froze the browser for tens of seconds with a few hundred nodes. */
function hpParseSubscriptionOptions() {
  const map = hpCurrentMap;
  if (!map || !Array.isArray(map.children)) return Promise.resolve();
  const sec = map.children.filter((c) => c && c.section === 'subscription')[0];
  if (!sec || !Array.isArray(sec.children)) return Promise.resolve();
  const tasks = [];
  for (const opt of sec.children) {
    if (!opt || opt.subsection || opt instanceof form.Button || typeof opt.parse !== 'function') continue;
    try { tasks.push(Promise.resolve(opt.parse('subscription'))); } catch (e) { tasks.push(Promise.reject(e)); }
  }
  return Promise.all(tasks);
}

function hpCommitConfig() {
  return hpParseSubscriptionOptions().catch((err) => {
    throw new Error('页面上有字段未通过校验（比如订阅地址格式不对），请先修正：' + hpErrText(err));
  }).then(() => uci.save()).then(() => hpCallUciCommit('homeproxy')).catch((err) => {
    if (err && /未通过校验/.test(err.message || '')) throw err;
    throw new Error('写入配置失败：' + hpErrText(err));
  }).then(() => L.resolveDefault(fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh'), null)).then(() => {
    try { return Promise.resolve(ui.changes.init()).catch(() => null); } catch (e) { return null; }
  });
}

/* Toasts pinned to the bottom-right of the viewport: visible wherever the page is scrolled. */
function hpToastBox() {
  let box = document.getElementById('hp-toast-box');
  if (!box) {
    box = E('div', { id: 'hp-toast-box', style: 'position:fixed;right:18px;bottom:18px;z-index:30000;display:flex;flex-direction:column;align-items:flex-end;gap:8px;max-width:min(480px,calc(100vw - 36px));max-height:70vh;overflow:auto;pointer-events:none' });
    document.body.appendChild(box);
  }
  return box;
}

const HP_TOAST_COLORS = { info: '#1a73e8', done: '#1e8e3e', error: '#d93025' };

function hpNotify(content, kind, timeout) {
  const text = (content && content.textContent != null) ? content.textContent : String(content == null ? '' : content);
  if (!kind) kind = /失败|错误|超时|无法/.test(text) ? 'error' : 'info';
  const body = E('div', { style: 'flex:1;min-width:0;white-space:pre-wrap;word-break:break-word' }, [ content ]);
  const toast = E('div', { class: 'hp-toast', style: 'pointer-events:auto;display:flex;gap:10px;align-items:flex-start;padding:10px 12px;border-radius:12px;box-shadow:0 8px 28px rgba(0,40,90,.28);background:rgba(255,255,255,.98);color:#0b2545;font-size:13px;line-height:1.55;font-weight:600;border-left:5px solid ' + HP_TOAST_COLORS[kind] });
  const close = E('button', { type: 'button', title: '关闭', style: 'flex:none;border:0;background:transparent;font-size:18px;line-height:1;cursor:pointer;color:#5f6b7a;padding:0 2px', click: () => toast.remove() }, '×');
  toast.appendChild(body);
  toast.appendChild(close);
  hpToastBox().appendChild(toast);
  if (timeout === undefined) timeout = kind === 'error' ? 0 : 12000;
  let timer = timeout ? setTimeout(() => toast.remove(), timeout) : null;
  return {
    toast,
    update(newContent, newKind, newTimeout) {
      body.textContent = '';
      body.appendChild(typeof newContent === 'string' ? document.createTextNode(newContent) : newContent);
      if (newKind) toast.style.borderLeftColor = HP_TOAST_COLORS[newKind] || HP_TOAST_COLORS.info;
      if (timer) { clearTimeout(timer); timer = null; }
      if (newTimeout) timer = setTimeout(() => toast.remove(), newTimeout);
    }
  };
}

/* Status line directly under the button that was clicked. */
function hpInline(btn) {
  if (!btn || !btn.closest) return null;
  const field = btn.closest('.cbi-value-field') || btn.parentNode;
  if (!field) return null;
  let line = field.querySelector('.hp-inline-status');
  if (!line) {
    line = E('div', { class: 'hp-inline-status', style: 'margin-top:6px;font-size:13px;font-weight:700;white-space:pre-wrap;word-break:break-word' });
    field.appendChild(line);
  }
  return line;
}

function hpSetInline(line, text, kind) {
  if (!line) return;
  line.textContent = text;
  line.style.color = HP_TOAST_COLORS[kind] || HP_TOAST_COLORS.info;
}

"""
js = js.replace(old_commit, new_commit)

rep("""  if (text)
    ui.addNotification(null, E('pre', { style: 'white-space:pre-wrap;margin:0' }, text), 'info');""",
    """  if (text)
    hpNotify(text, /失败|无法解析/.test(text) ? 'error' : 'done', 20000);""")

old_note = js[js.index('function hpProgressNote(title) {'):js.index('function addSubscriptionControls(section, subinfo) {')]
new_note = r"""function hpProgressNote(title, anchor) {
  const toast = hpNotify(title + '：正在保存并提交…', 'info', 0);
  const inline = hpInline(anchor);
  hpSetInline(inline, '正在保存并提交…', 'info');
  const t0 = Date.now();
  const note = { skip: 0 };
  L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    note.skip = String(log || '').trim().split('\n').length;
  });
  return Object.assign(note, {
    log: () => hpReadLastLogLine(note.skip),
    set: (state, extra) => {
      const sec = Math.round((Date.now() - t0) / 1000);
      const t = state + '（已用 ' + sec + ' 秒）' + (extra ? ' — ' + extra : '');
      toast.update(title + '：' + t, 'info');
      hpSetInline(inline, t, 'info');
    },
    done: (text, kind) => {
      kind = kind || (/失败|超时/.test(text) ? 'error' : 'done');
      toast.update(title + '：' + text, kind, kind === 'error' ? 0 : 15000);
      hpSetInline(inline, text, kind);
    }
  });
}

"""
js = js.replace(old_note, new_note)

# per-subscription button: inline + toast from the clicked button
rep("""    update.onclick = function() {
      return hpCommitConfig(true).then(() =>""",
    """    update.onclick = function(ev) {
      const anchor = (ev && (ev.currentTarget || ev.target)) || document.activeElement;
      const note = hpProgressNote('订阅「' + info.title + '」', anchor);
      return hpCommitConfig().then(() =>""")
rep("""        if (res.code !== 0) {
          ui.addNotification(null, E('p', '启动订阅更新失败：' + (res.stderr || res.stdout || '未知错误')));
          return;
        }
        watchUpdate(info.hash, info.title);
      }).catch((err) => {
        ui.addNotification(null, E('p', '启动订阅更新失败：' + hpErrText(err)));
      });""",
    """        if (res.code !== 0) {
          note.done('启动失败：' + (res.stderr || res.stdout || '未知错误'), 'error');
          return;
        }
        watchUpdate(info.hash, info.title, note);
      }).catch((err) => {
        note.done('启动失败：' + hpErrText(err), 'error');
      });""")

rep("""function startAllUpdate() {
  let note = null;
  return hpCommitConfig(true).then(() => {
    note = hpProgressNote('更新全部订阅');
    return""",
    """function startAllUpdate() {
  const note = hpProgressNote('更新全部订阅', document.activeElement);
  return hpCommitConfig().then(() => {
    return""")

rep("""function watchUpdate(hash, title) {
  let attempts = 0;
  const note = hpProgressNote('订阅「' + title + '」');""",
    """function watchUpdate(hash, title, note) {
  let attempts = 0;
  note = note || hpProgressNote('订阅「' + title + '」');""")

# results of a single-subscription update: put the summary into the same toast, no page-top notice
rep("""      if (state === 'done') {
        note.done('完成。');
        const summary = lines.filter(Boolean).join('\\n');
        const box = E('div', {}, [
          E('p', {}, '订阅「' + title + '」更新完成。'),
          summary ? E('pre', { style: 'white-space:pre-wrap;max-height:14em;overflow:auto' }, summary) : ''
        ]);
        ui.addNotification(null, box);""",
    """      if (state === 'done') {
        const summary = lines.filter(Boolean).map((l) => l.replace(/^.*\\[SUBSCRIBE\\]\\s*/, '')).slice(-4).join('\\n');
        note.done('完成，刷新本页可看到最新节点。' + (summary ? '\\n' + summary : ''), 'done');""")
rep("""      } else if (state === 'error') {
        note.done('失败。');
        ui.addNotification(null, E('p', '订阅「' + title + '」更新失败：' + lines.join(' ')));""",
    """      } else if (state === 'error') {
        note.done('失败：' + lines.map((l) => l.replace(/^.*\\[SUBSCRIBE\\]\\s*/, '')).filter(Boolean).slice(-3).join('\\n'), 'error');""")

# every remaining page-top notification of this module becomes a toast
js = js.replace('ui.addNotification(null, ', 'hpNotify(')

s = s[:a] + js + s[b:]

# the layer later swaps the per-subscription reload for a notice; keep that notice a toast too
old_r = """\"ui.addNotification(null, E('p', '节点数据已更新；查看最新节点时请手动刷新本页。'));\""""
if old_r in s:
    s = s.replace(old_r, """\"/* reload skipped: later queued jobs may still be running */\"""")

LAYER.write_text(s)

# keep the readable copy of the fix in sync
FIXJS.write_text(js[js.index('/* HP_IMPORT_SUB_FIX_V1'):js.index('function addSubscriptionControls(section, subinfo) {')])
print('v2 patched OK')
