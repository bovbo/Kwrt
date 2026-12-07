#!/bin/sh
# 修复「只更新此订阅 / 更新全部订阅」报「写入配置失败：No related RPC reply」
# 只改 /www/luci-static/custom-layer/homeproxy-node-extras.js（先备份到 /tmp/homeproxy-node-extras.js.bak），
# 不重启 rpcd / HomeProxy，不动 /etc/config/homeproxy。可重复执行（已打过会提示并退出）。
set -e
F=/www/luci-static/custom-layer/homeproxy-node-extras.js
[ -f "$F" ] || { echo "找不到 $F"; exit 1; }
if grep -Fq 'HP_COMMIT_LIGHT_V1' "$F"; then echo '已经是新版（HP_COMMIT_LIGHT_V1），无需再打'; exit 0; fi
n1=$(grep -c '^function hpCommitConfig() {$' "$F" || true)
n2=$(grep -c '^/\* Toasts pinned' "$F" || true)
n3=$(grep -cF "  L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {" "$F" || true)
n4=$(grep -cF "return hpCommitConfig().then(() =>" "$F" || true)
[ "$n1" = 1 ] && [ "$n2" = 1 ] && [ "$n3" = 1 ] && [ "$n4" = 2 ] || { echo "文件内容和预期不符（$n1/$n2/$n3/$n4），未修改"; exit 1; }
cp -p "$F" /tmp/homeproxy-node-extras.js.bak
B=/tmp/hp-commit-light.block
cat > "$B" <<'__HP_BLOCK__'
/* HP_COMMIT_LIGHT_V1: 「只更新此订阅」前的保存/提交。
   原来固定走 uci.save() + uci.commit：uci.save() 结束时会把整个 homeproxy 配置（几百个节点时近 1MB）
   重新 uci get 一遍，还会和同一帧里的其它请求（读日志等）合并成一个批量 RPC，路由器回不出合法的
   JSON 数组时 LuCI 只报「No related RPC reply」。现在：
   - 页面和会话里都没有待保存的修改 → 不保存、不提交，直接去更新；
   - 只有选项修改/删除 → 只发这几个 set/delete，不重新载入整个配置；
   - 新建节点（导入分享链接）等其它情况才用 uci.save()；
   - 每一步网络类失败自动重试一次，错误里写清楚是哪一步。 */
const hpCallUciChanges = rpc.declare({ object: 'uci', method: 'changes', params: [ 'config' ], expect: { '': {} } });

function hpPendingKinds(conf) {
  const st = uci.state || {};
  const has = (k) => !!(st[k] && st[k][conf] && Object.keys(st[k][conf]).length);
  return { creates: has('creates'), changes: has('changes'), deletes: has('deletes'), reorder: has('reorder') };
}

function hpRetryable(err) {
  return /No related RPC reply|timed out|timeout|XHR|HTTP error|aborted|Failed to fetch|NetworkError/i.test(hpErrText(err));
}

function hpStep(name, fn) {
  const run = (left) => Promise.resolve().then(fn).catch((err) => {
    if (left > 0 && hpRetryable(err))
      return new Promise((r) => setTimeout(r, 1500)).then(() => run(left - 1));
    const e = new Error(name + '：' + hpErrText(err));
    e.hpStep = name;
    throw e;
  });
  return run(1);
}

/* 只发选项级 set/delete，然后把结果并入本地缓存，省掉 uci.save() 的整份重新载入。 */
function hpLightSave(conf) {
  const st = uci.state;
  const c = Object.assign({}, st.changes[conf] || {});
  const d = Object.assign({}, st.deletes[conf] || {});
  const tasks = [];
  for (const sid in d)
    tasks.push(d[sid] === true ? uci.callDelete(conf, sid, null) : uci.callDelete(conf, sid, Object.keys(d[sid])));
  for (const sid in c)
    tasks.push(uci.callSet(conf, sid, c[sid]));
  return Promise.all(tasks).then(() => {
    const v = st.values[conf] || {};
    for (const sid in d) {
      if (d[sid] === true) delete v[sid];
      else if (v[sid]) for (const o in d[sid]) delete v[sid][o];
    }
    for (const sid in c) {
      if (!v[sid]) continue;
      for (const o in c[sid]) {
        if (c[sid][o] == null) delete v[sid][o];
        else v[sid][o] = c[sid][o];
      }
    }
    if (st.changes[conf]) for (const sid in c) delete st.changes[conf][sid];
    if (st.deletes[conf]) for (const sid in d) delete st.deletes[conf][sid];
  });
}

function hpCommitConfig() {
  const conf = 'homeproxy';
  let local = false;
  return hpParseSubscriptionOptions().catch((err) => {
    throw new Error('页面上有字段未通过校验（比如订阅地址格式不对），请先修正：' + hpErrText(err));
  }).then(() => {
    const k = hpPendingKinds(conf);
    local = k.creates || k.changes || k.deletes || k.reorder;
    if (!local) return null;
    if (k.creates || k.reorder) return hpStep('保存修改', () => uci.save());
    return hpStep('保存修改', () => hpLightSave(conf));
  }).then(() => L.resolveDefault(hpCallUciChanges(conf), null)).then((res) => {
    /* 会话里确认没有未提交的修改：不提交（查询失败/回复异常时照常提交） */
    const pending = res && res.changes;
    if (!local && Array.isArray(pending) && !pending.length) return null;
    return hpStep('提交配置', () => hpCallUciCommit(conf));
  }).catch((err) => {
    if (err && /未通过校验/.test(err.message || '')) throw err;
    console.error('[homeproxy-ui] commit', err);
    throw new Error('写入配置失败：' + hpErrText(err));
  }).then(() => L.resolveDefault(fs.exec('/etc/homeproxy/scripts/update_subscription_schedule.sh'), null)).then(() => {
    try { return Promise.resolve(ui.changes.init()).catch(() => null); } catch (e) { return null; }
  });
}

__HP_BLOCK__
awk -v B="$B" '
  /^function hpCommitConfig\(\) \{$/ { while ((getline l < B) > 0) print l; skip = 1; next }
  /^\/\* Toasts pinned/ { skip = 0 }
  skip { next }
  index($0, "  L.resolveDefault(fs.read(\x27/var/run/homeproxy/homeproxy.log\x27), \x27\x27).then((log) => {") == 1 {
    sub(/^  L\.resolveDefault/, "  note.ready = L.resolveDefault")
  }
  index($0, "return hpCommitConfig().then(() =>") { sub(/return hpCommitConfig\(\)\.then\(\(\) =>/, "return note.ready.then(() => hpCommitConfig()).then(() =>") }
  { print }
' /tmp/homeproxy-node-extras.js.bak > "$F.new"
rm -f "$B"
if [ "$(grep -c 'HP_COMMIT_LIGHT_V1' "$F.new")" = 1 ] && [ "$(grep -c 'note.ready.then(() => hpCommitConfig())' "$F.new")" = 2 ] &&
   [ "$(grep -c '^  note.ready = L.resolveDefault' "$F.new")" = 1 ] && [ "$(grep -c '^function hpCommitConfig() {$' "$F.new")" = 1 ]; then
  cat "$F.new" > "$F"; rm -f "$F.new"
  rm -rf /tmp/luci-indexcache* /tmp/luci-modulecache 2>/dev/null || true
  echo '已打补丁。浏览器按 Ctrl+F5（手机清缓存）强制刷新 HomeProxy 页面后再点「只更新此订阅」。'
  echo '还原：cp /tmp/homeproxy-node-extras.js.bak /www/luci-static/custom-layer/homeproxy-node-extras.js'
else
  rm -f "$F.new"; echo '校验失败，原文件未改动'; exit 1
fi
