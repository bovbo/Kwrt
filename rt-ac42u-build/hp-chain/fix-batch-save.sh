#!/bin/sh
# 修复：删除/保存大量节点时报「No related RPC reply」（浏览器控制台 /ubus ERR_CONNECTION_RESET）
# 原因：LuCI 把几百个 uci delete 合成一个 POST，超过 uhttpd /ubus 的 64KB 上限，连接被直接断开。
# 本补丁（需先打过 fix-commit-rpc.sh）：
#   1) homeproxy-node-extras.js：接管 uci.save()，大批量删节点交给路由器本地 uci batch，其余 RPC 每批 ≤40 个分批发；
#   2) start_subscription_update.sh：增加 --remove-nodes 模式（只删 type=node 的节，删完 uci commit）。
# 不重启 rpcd / HomeProxy。备份：/tmp/homeproxy-node-extras.js.bak2、/tmp/start_subscription_update.sh.bak
set -e
F=/www/luci-static/custom-layer/homeproxy-node-extras.js
S=/etc/homeproxy/scripts/start_subscription_update.sh
[ -f "$F" ] && [ -f "$S" ] || { echo "找不到 $F 或 $S"; exit 1; }
grep -Fq 'HP_COMMIT_LIGHT_V1' "$F" || { echo '请先运行 fix-commit-rpc.sh'; exit 1; }
T=/tmp/hp-fix2.$$
mkdir -p "$T"

if grep -Fq 'HP_UCI_CHUNK_V1' "$F"; then
  echo 'homeproxy-node-extras.js 已是新版，跳过'
else
  [ "$(grep -c '^/\* HP_COMMIT_LIGHT_V1:' "$F")" = 1 ] || { echo 'node-extras 锚点不符，未修改'; exit 1; }
  [ "$(grep -cF "    if (k.creates || k.reorder) return hpStep('保存修改', () => uci.save());" "$F")" = 1 ] || { echo 'node-extras 保存分支锚点不符，未修改'; exit 1; }
  cat > "$T/block.js" <<'__HP_CHUNK_BLOCK__'
/* HP_UCI_CHUNK_V1: LuCI 把同一帧里的 RPC 合并成一个 POST 发给 uhttpd 的 /ubus，uhttpd 对单个 POST 有 64KB
   上限（超过直接断开连接 → ERR_CONNECTION_RESET / 「No related RPC reply」）。「移除全部订阅的节点」
   「删除选中」一次几百个 uci delete 正好超过。这里接管 uci.save()：
   - 大批量删除整个节点：交给路由器本地一次 uci batch 删除并提交（几百个也只要一两秒）；
   - 其余 RPC 分批发送，每批不超过 24KB / 40 个，一批完成再发下一批；
   - 重发时「节点已不存在」不算失败，避免半途失败后再也保存不了。 */
const HP_BATCH_BYTES = 24000, HP_BATCH_MAX = 40, HP_SERVER_RM_MIN = 20;
const HP_RM_SCRIPT = '/etc/homeproxy/scripts/start_subscription_update.sh';

function hpRunBatches(jobs) {
  const out = new Array(jobs.length);
  let i = 0;
  const next = () => {
    if (i >= jobs.length) return Promise.resolve(out);
    const start = i;
    let bytes = 0;
    while (i < jobs.length && i - start < HP_BATCH_MAX && (i === start || bytes + jobs[i].size <= HP_BATCH_BYTES)) {
      bytes += jobs[i].size;
      i++;
    }
    return Promise.all(jobs.slice(start, i).map((j, k) => j.run().then((r) => { out[start + k] = r; }))).then(next);
  };
  return next();
}

function hpNotFound(err) {
  return /ubus code 4\b|Resource not found|Not found/i.test(hpErrText(err));
}

/* 整节删除的 node 节点 ≥ 20 个时，交给路由器本地删除并提交；脚本不支持（旧版）时返回 false，走 RPC 分批。 */
function hpServerRemoveNodes(self, conf) {
  const st = self.state;
  const d = st.deletes[conf], v = st.values[conf] || {}, n = st.creates[conf] || {};
  if (!d) return Promise.resolve(false);
  const sids = Object.keys(d).filter((sid) => d[sid] === true && !n[sid] && v[sid] && v[sid]['.type'] === 'node' && /^[A-Za-z0-9_]+$/.test(sid));
  if (sids.length < HP_SERVER_RM_MIN) return Promise.resolve(false);
  const parts = [];
  for (let i = 0; i < sids.length; i += 200) parts.push(sids.slice(i, i + 200)); /* rpcd file exec 最多 254 个参数 */
  let ok = true;
  return parts.reduce((p, part) => p.then(() => {
    if (!ok) return;
    return L.resolveDefault(fs.exec(HP_RM_SCRIPT, [ '--remove-nodes' ].concat(part)), null).then((res) => {
      if (!res || res.code !== 0 || !/^removed \d+/.test(String(res.stdout || ''))) { ok = false; return; }
      for (const sid of part) { delete d[sid]; delete v[sid]; }
    });
  }), Promise.resolve()).then(() => {
    if (!Object.keys(d).length) delete st.deletes[conf];
    return ok;
  });
}

function hpChunkedSave() {
  const self = this, st = this.state;
  return hpServerRemoveNodes(self, 'homeproxy').then(() => {
    const jobs = [], snew = [], pkgs = {};
    const sz = (o) => 140 + JSON.stringify(o).length;
    for (const conf in st.deletes) {
      for (const sid in st.deletes[conf]) {
        const o = st.deletes[conf][sid];
        const opts = (o === true) ? null : Object.keys(o);
        jobs.push({ size: sz([ conf, sid, opts ]), run: () => self.callDelete(conf, sid, opts).catch((e) => hpNotFound(e) ? null : Promise.reject(e)) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.creates) {
      for (const sid in st.creates[conf]) {
        const sec = st.creates[conf][sid];
        const p = { type: null, name: null, values: {} };
        for (const k in sec) {
          if (k == '.type') p.type = sec[k];
          else if (k == '.create') p.name = sec[k];
          else if (k.charAt(0) != '.') p.values[k] = sec[k];
        }
        snew.push([ sec, jobs.length ]);
        jobs.push({ size: sz(p), run: () => self.callAdd(conf, p.type, p.name, p.values) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.changes) {
      for (const sid in st.changes[conf]) {
        const vals = st.changes[conf][sid];
        jobs.push({ size: sz([ conf, sid, vals ]), run: () => self.callSet(conf, sid, vals) });
      }
      pkgs[conf] = true;
    }
    for (const conf in st.reorder) pkgs[conf] = true;
    /* 本地删除已提交、页面上没有别的待保存修改时也要重新载入，让节点列表与路由器一致 */
    if (!Object.keys(pkgs).length && self.loaded && self.loaded.homeproxy) pkgs.homeproxy = true;
    return hpRunBatches(jobs).then((res) => {
      for (const [ sec, idx ] of snew) sec['.name'] = res[idx];
      return self.reorderSections();
    }).then(() => {
      const list = Object.keys(pkgs);
      self.unload(list);
      return self.load(list);
    });
  });
}

if (!uci.__hpChunkedSave) {
  uci.__hpChunkedSave = true;
  uci.save = hpChunkedSave;
}

__HP_CHUNK_BLOCK__
  awk -v B="$T/block.js" '
    /^\/\* HP_COMMIT_LIGHT_V1:/ { while ((getline l < B) > 0) print l }
    index($0, "    if (k.creates || k.reorder) return hpStep(") == 1 { sub(/k\.creates \|\| k\.reorder\)/, "k.creates || k.reorder || k.deletes)") }
    { print }
  ' "$F" > "$T/ne.js"
  if [ "$(grep -c 'HP_UCI_CHUNK_V1' "$T/ne.js")" = 1 ] && [ "$(grep -c 'k.creates || k.reorder || k.deletes' "$T/ne.js")" = 1 ] && [ "$(grep -c '^  uci.save = hpChunkedSave;' "$T/ne.js")" = 1 ]; then
    cp -p "$F" /tmp/homeproxy-node-extras.js.bak2
    cat "$T/ne.js" > "$F"
    echo 'homeproxy-node-extras.js 已更新'
  else
    rm -rf "$T"; echo 'node-extras 校验失败，未修改'; exit 1
  fi
fi

if grep -Fq 'HP_REMOVE_NODES_V1' "$S"; then
  echo 'start_subscription_update.sh 已是新版，跳过'
else
  [ "$(grep -c '^# HP_WORKER_LAUNCHER_V3$' "$S")" = 1 ] || { rm -rf "$T"; echo 'start_subscription_update.sh 锚点不符，未修改（页面仍可用，只是大批量删除走分批 RPC，较慢）'; exit 1; }
  cat > "$T/rm.sh" <<'__HP_RM_BLOCK__'
# HP_REMOVE_NODES_V1: 网页批量删节点时由这里一次 uci batch 删除并提交（几百个 RPC 会超过 uhttpd 64KB 上限）。
if [ "${1:-}" = "--remove-nodes" ]; then
  shift
  mkdir -p /var/run/homeproxy
  RL=/var/run/homeproxy/hp-remove-nodes.$$
  uci -q show homeproxy | sed -n "s/^homeproxy\.\([A-Za-z0-9_]*\)=node$/\1/p" > "$RL.all"
  : > "$RL.batch"
  rn=0
  for s in "$@"; do
    case "$s" in ''|*[!A-Za-z0-9_]*) continue ;; esac
    grep -Fxq "$s" "$RL.all" || continue
    echo "delete homeproxy.$s" >> "$RL.batch"
    rn=$((rn + 1))
  done
  rrc=0
  if [ "$rn" -gt 0 ]; then
    uci batch < "$RL.batch" >/dev/null 2>&1 && uci commit homeproxy || rrc=1
  fi
  rm -f "$RL.all" "$RL.batch"
  [ "$rrc" = 0 ] || { echo remove-failed >&2; exit 1; }
  echo "removed $rn"
  exit 0
fi
__HP_RM_BLOCK__
  awk -v B="$T/rm.sh" '{ print } /^# HP_WORKER_LAUNCHER_V3$/ { while ((getline l < B) > 0) print l }' "$S" > "$T/ssu.sh"
  if sh -n "$T/ssu.sh" && [ "$(grep -c 'HP_REMOVE_NODES_V1' "$T/ssu.sh")" = 1 ]; then
    cp -p "$S" /tmp/start_subscription_update.sh.bak
    cat "$T/ssu.sh" > "$S"
    chmod 0755 "$S"
    echo 'start_subscription_update.sh 已更新'
  else
    rm -rf "$T"; echo 'start_subscription_update.sh 校验失败，未修改'; exit 1
  fi
fi
rm -rf "$T"
echo '完成。浏览器 Ctrl+F5 强制刷新 HomeProxy 节点页（先刷新，丢掉之前卡住的未保存删除）再操作。'
