#!/usr/bin/env python3
"""Part 4: patch homeproxy-ui-layer.sh — robust share-link import and subscription updates."""
import pathlib, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
LAYER = ROOT / 'homeproxy-ui-layer.sh'
FIX_JS = (pathlib.Path(__file__).resolve().parent / 'import-sub-fix.js').read_text()

s = LAYER.read_text()
if 'HP_IMPORT_SUB_FIX_V1' in s:
    print('already patched'); sys.exit(0)

BEGIN = "  cat > \"$WORK/homeproxy-node-extras.js\" <<'__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__'\n"
END = "\n__HP_PAYLOAD_HOMEPROXY_NODE_EXTRAS_JS__\n"
a = s.index(BEGIN) + len(BEGIN)
b = s.index(END, a)
js = s[a:b]

def rep(old, new, count=1):
    global js
    n = js.count(old)
    if n != count:
        sys.exit(f'anchor count {n} != {count}: {old[:70]!r}')
    js = js.replace(old, new)

rep("'require dom';\n", "'require dom';\n'require rpc';\n")

# per-subscription button: commit pending edits first, then queue, with a live progress line
rep("""    update.onclick = function() {
      return fs.exec_direct('/etc/homeproxy/scripts/start_subscription_update.sh', [ info.hash ]).then((res) => {
        if (res.code !== 0) {
          ui.addNotification(null, E('p', '启动订阅更新失败：' + (res.stderr || res.stdout || '未知错误')));
          return;
        }
        ui.addNotification(null, E('p', '已加入后台更新队列：「' + info.title + '」更新；页面可继续操作，完成后会单独通知结果。'));
        watchUpdate(info.hash, info.title);
      }).catch((err) => {
        ui.addNotification(null, E('p', '启动订阅更新失败：' + err));
      });
    };""",
"""    update.onclick = function() {
      return hpCommitConfig(true).then(() =>
        fs.exec_direct('/etc/homeproxy/scripts/start_subscription_update.sh', [ info.hash ])).then((res) => {
        if (res.code !== 0) {
          ui.addNotification(null, E('p', '启动订阅更新失败：' + (res.stderr || res.stdout || '未知错误')));
          return;
        }
        watchUpdate(info.hash, info.title);
      }).catch((err) => {
        ui.addNotification(null, E('p', '启动订阅更新失败：' + hpErrText(err)));
      });
    };""")

# update-all wait loop: queued is a normal state; 30 min ceiling; progress text
rep("""function waitForUpdate(hash) {
  return new Promise((resolve, reject) => {
    let attempts = 0;
    const poll = () => fs.exec_direct('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const state = output.split('\\n')[0] || '';
      if (state === 'running') {
        if (attempts++ < 180) return setTimeout(poll, 2000);
        return reject(new Error('订阅更新状态等待超时'));
      }""",
"""function waitForUpdate(hash, note) {
  return new Promise((resolve, reject) => {
    let attempts = 0;
    const poll = () => fs.exec_direct('/etc/homeproxy/scripts/subscription_update_status.sh', [ hash ]).then((res) => {
      const output = String(res.stdout || '').trim();
      const state = output.split('\\n')[0] || '';
      if (state === 'running' || state === 'queued' || state === 'idle') {
        if (note) note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 900) return setTimeout(poll, 2000);
        return reject(new Error('订阅更新状态等待超时（后台任务可能仍在运行）'));
      }""")
rep("""      if (attempts++ >= 180) return reject(new Error('订阅更新状态等待超时'));""",
    """      if (attempts++ >= 900) return reject(new Error('订阅更新状态等待超时'));""")

rep("""function startAllUpdate() {
  return fs.exec_direct('/etc/homeproxy/scripts/start_subscription_update.sh', [ 'all' ]).then((res) => {
    if (res.code !== 0) throw new Error(res.stderr || res.stdout || '无法启动后台更新');
    return waitForUpdate('all');
  });
}""",
"""function startAllUpdate() {
  let note = null;
  return hpCommitConfig(true).then(() => {
    note = hpProgressNote('更新全部订阅');
    return fs.exec_direct('/etc/homeproxy/scripts/start_subscription_update.sh', [ 'all' ]);
  }).then((res) => {
    if (res.code !== 0) throw new Error(res.stderr || res.stdout || '无法启动后台更新');
    return waitForUpdate('all', note);
  }).then((out) => {
    const summary = String(out || '').split('\\n').slice(1).filter(Boolean).join('\\n');
    hpQueueNotice('全部订阅更新完成。' + (summary ? '\\n' + summary : ''));
    if (note) note.done('完成，正在刷新页面…');
    return out;
  }, (err) => {
    if (note) note.done('失败：' + hpErrText(err));
    throw err;
  });
}""")

# per-subscription watcher: progress line, queued state, 15 min ceiling
rep("""function watchUpdate(hash, title) {
  let attempts = 0;
  const poll = () => {""",
"""function watchUpdate(hash, title) {
  let attempts = 0;
  const note = hpProgressNote('订阅「' + title + '」');
  const poll = () => {""")
rep("""      if (state === 'running' || state === 'idle') {
        if (attempts++ < 180) setTimeout(poll, 2000);
        else ui.addNotification(null, E('p', '订阅更新状态等待超时；后台任务可能仍在运行。'));
        return;
      }
      if (state === 'done') {""",
"""      if (state === 'running' || state === 'idle' || state === 'queued') {
        note.log().then((l) => note.set(state === 'queued' ? '排队中' : '更新中', l));
        if (attempts++ < 450) setTimeout(poll, 2000);
        else note.done('状态等待超时；后台任务可能仍在运行。');
        return;
      }
      if (state === 'done') {
        note.done('完成。');""")
rep("""      } else if (state === 'error') {
        ui.addNotification(null, E('p', '订阅「' + title + '」更新失败：' + lines.join(' ')));""",
"""      } else if (state === 'error') {
        note.done('失败。');
        ui.addNotification(null, E('p', '订阅「' + title + '」更新失败：' + lines.join(' ')));""")

rep("""function attach(root, config, map) {
  if (!root) return;
""", """function attach(root, config, map) {
  if (!root) return;
  if (map) hpCurrentMap = map;
  hpShowQueuedNotice();
""")

rep("function addSubscriptionControls(section, subinfo) {", FIX_JS + "\nfunction addSubscriptionControls(section, subinfo) {")
rep("return baseclass.extend({ addSubscriptionControls, attach, startAllUpdate });",
    "return baseclass.extend({ addSubscriptionControls, attach, startAllUpdate, installLinkImport });")

s = s[:a] + js + s[b:]

# ---- node.js patches (inside install(), next to the existing hpNodeExtras.attach hook) ----
ANCHOR = """  if ! grep -Fq 'hpNodeExtras.attach(root, data[0], m);' "$WORK/node.js"; then"""
NODE_PATCH = r"""  # Part 4: replace the silent-failing share-link importer; tolerate duplicate / invalid subscription URLs.
  if ! grep -Fq 'hpNodeExtras.installLinkImport(' "$WORK/node.js"; then
    insert_before_regex "$WORK/node.js" "ss\.renderSectionAdd[[:space:]]*=[[:space:]]*function" 'hpNodeExtras.installLinkImport(ss, data[0], features, parseShareLink, hp.calcStringMD5);' || fail 'node.js 的导入分享链接接管点不匹配'
  fi
  if grep -Fq 'const url=new URL(suburl);' "$WORK/node.js"; then
    replace_once "$WORK/node.js" 'const url=new URL(suburl);' 'let url;try{url=new URL(suburl);}catch(e){continue;}' || fail 'node.js 订阅 URL 容错替换失败'
  elif grep -Fq 'const url = new URL(suburl);' "$WORK/node.js"; then
    replace_once "$WORK/node.js" 'const url = new URL(suburl);' 'let url; try { url = new URL(suburl); } catch (e) { continue; }' || fail 'node.js 订阅 URL 容错替换失败'
  fi
  if grep -Fq "subinfo.push({'hash':urlhash,'title':title});" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "subinfo.push({'hash':urlhash,'title':title});" "if(!subinfo.some((i)=>i.hash===urlhash))subinfo.push({'hash':urlhash,'title':title});" || fail 'node.js 重复订阅去重替换失败'
  elif grep -Fq "subinfo.push({ 'hash': urlhash, 'title': title });" "$WORK/node.js"; then
    replace_once "$WORK/node.js" "subinfo.push({ 'hash': urlhash, 'title': title });" "if (!subinfo.some((i) => i.hash === urlhash)) subinfo.push({ 'hash': urlhash, 'title': title });" || fail 'node.js 重复订阅去重替换失败'
  fi
"""
assert s.count(ANCHOR) == 1, 'install anchor'
s = s.replace(ANCHOR, NODE_PATCH + ANCHOR)

VERIFY = """  grep -Fq 'hpNodeExtras.attach(root, data[0], m);' "$WORK/node.js" || fail 'node.js 批量节点控件校验失败'\n"""
assert s.count(VERIFY) == 1, 'verify anchor'
s = s.replace(VERIFY, VERIFY + """  grep -Fq 'hpNodeExtras.installLinkImport(' "$WORK/node.js" || fail 'node.js 导入分享链接接管校验失败'\n""")

LAYER.write_text(s)
print('patched OK')
