/* HP_IMPORT_SUB_FIX_V1 HP_IMPORT_SUB_FIX_V2: import share links / subscription update robustness */
const hpCallUciCommit = rpc.declare({ object: 'uci', method: 'commit', params: [ 'config' ], reject: true });
let hpCurrentMap = null;
const HP_NOTICE_KEY = 'hp-node-notice';

function hpErrText(err) {
  if (!err) return '未知错误';
  if (typeof err === 'string') return err;
  return err.message || String(err);
}

/* Persist pending UI edits (e.g. a just-typed subscription URL) and commit them, because the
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

function hpQueueNotice(text) {
  try { sessionStorage.setItem(HP_NOTICE_KEY, text); } catch (e) { }
}

function hpShowQueuedNotice() {
  let text = null;
  try { text = sessionStorage.getItem(HP_NOTICE_KEY); sessionStorage.removeItem(HP_NOTICE_KEY); } catch (e) { }
  if (text)
    hpNotify(text, /失败|无法解析/.test(text) ? 'error' : 'done', 20000);
}

/* Split pasted text into share links: one per line, several per line separated by
   whitespace, or a base64-encoded subscription blob. Raw spaces inside a #label are kept. */
function hpSplitLinks(text) {
  const raw = String(text || '').replace(/^\uFEFF/, '').trim();
  if (!raw) return [];
  const scheme = /[a-z][a-z0-9+.-]*:\/\//i;
  let lines = raw.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
  if (!lines.some((l) => scheme.test(l))) {
    try {
      let b = raw.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
      while (b.length % 4) b += '=';
      const bin = atob(b);
      const decoded = new TextDecoder().decode(Uint8Array.from(bin, (c) => c.charCodeAt(0)));
      if (scheme.test(decoded))
        lines = decoded.split(/\r\n|\r|\n/).map((l) => l.trim()).filter(Boolean);
    } catch (e) { }
  }
  const out = [];
  for (const line of lines)
    for (const part of line.split(/\s+(?=[a-z][a-z0-9+.-]*:\/\/)/i))
      if (part.trim()) out.push(part.trim());
  return out.filter((v, i, a) => a.indexOf(v) === i);
}

/* A literal '%' or broken escape in the #label made decodeURIComponent() throw and
   silently abort the whole import in the original handler. */
function hpSanitizeLink(link) {
  const i = link.indexOf('#');
  if (i < 0) return link;
  const frag = link.slice(i + 1);
  try { decodeURIComponent(frag); return link; } catch (e) { }
  return link.slice(0, i + 1) + encodeURIComponent(frag);
}

function hpNodeKey(c) {
  return [ c.type, c.address, c.port, c.uuid || c.password || '', c.ws_path || c.http_path || c.grpc_servicename || '',
    c.ws_host || c.httpupgrade_host || '', c.tls_sni || '' ].map((v) => Array.isArray(v) ? v.join(',') : (v == null ? '' : String(v))).join('|');
}

function installLinkImport(ss, config, features, parseShareLink, md5) {
  ss.handleLinkImport = function() {
    const textarea = new ui.Textarea('', { rows: 10, placeholder: 'vless://…  vmess://…  ss://…  trojan://…  hysteria2://…（每行一条，也可粘贴 base64 订阅内容）' });
    const status = E('div', { class: 'hp-import-status', style: 'margin:.6em 0;white-space:pre-wrap;font-weight:600' });
    const setStatus = (text, bad) => {
      status.textContent = text || '';
      status.style.color = bad ? '#d93025' : '';
    };
    let busy = false;

    const doImport = () => {
      if (busy) return;
      const links = hpSplitLinks(textarea.getValue());
      if (!links.length) {
        setStatus('没有输入内容。', true);
        return;
      }
      busy = true;
      setStatus('正在解析 ' + links.length + ' 条链接…');
      const allowInsecure = uci.get(config, 'subscription', 'allow_insecure');
      const packetEncoding = uci.get(config, 'subscription', 'packet_encoding');
      const existingKeys = new Set();
      uci.sections(config, 'node', (n) => existingKeys.add(hpNodeKey(n)));
      let added = 0, duplicate = 0;
      const failed = [];

      links.forEach((link, idx) => {
        let cfg = null;
        try {
          cfg = parseShareLink(hpSanitizeLink(link), features);
        } catch (e) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：' + hpErrText(e));
          return;
        }
        if (!cfg) {
          failed.push('#' + (idx + 1) + ' ' + link.slice(0, 48) + '…：不支持的协议或格式');
          return;
        }
        if (!cfg.label) cfg.label = (cfg.address || 'node') + ':' + (cfg.port || '');
        if (cfg.tls === '1' && allowInsecure === '1') cfg.tls_insecure = '1';
        if ([ 'vless', 'vmess' ].includes(cfg.type)) cfg.packet_encoding = packetEncoding;
        const key = hpNodeKey(cfg);
        if (existingKeys.has(key)) { duplicate++; return; }
        /* Same label used to overwrite an existing node (md5(label) collision): suffix it instead. */
        const base = cfg.label;
        let n = 2, sid = md5(cfg.label);
        while (uci.get(config, sid)) {
          cfg.label = base + ' (' + (n++) + ')';
          sid = md5(cfg.label);
        }
        sid = uci.add(config, 'node', sid);
        Object.keys(cfg).forEach((k) => {
          if (cfg[k] != null && cfg[k] !== '') uci.set(config, sid, k, cfg[k]);
        });
        existingKeys.add(key);
        added++;
      });

      const summary = '新增 ' + added + ' 个节点' + (duplicate ? '，跳过重复 ' + duplicate + ' 个' : '') +
        (failed.length ? '，无法解析 ' + failed.length + ' 条' : '') + '（共 ' + links.length + ' 条）。';
      const failText = failed.length ? '\n' + failed.slice(0, 8).join('\n') + (failed.length > 8 ? '\n…' : '') : '';
      if (!added) {
        busy = false;
        setStatus((duplicate && !failed.length ? '这些节点都已存在，没有新增。' : '没有可导入的节点：') + summary + failText, !duplicate || failed.length);
        return;
      }
      setStatus(summary + '\n正在保存到路由器…');
      return hpCommitConfig(false).then(() => {
        setStatus(summary + '\n已保存，正在刷新页面…');
        hpQueueNotice('导入分享链接：' + summary + failText);
        location.reload();
      }).catch((err) => {
        busy = false;
        console.error('[homeproxy-ui] import', err);
        setStatus('导入失败：' + hpErrText(err) + '\n' + summary + failText, true);
      });
    };

    ui.showModal(_('Import share links'), [
      E('p', _('Support Hysteria, Shadowsocks, Trojan, v2rayN (VMess), and XTLS (VLESS) online configuration delivery standard.')),
      textarea.render(),
      status,
      E('div', { class: 'right' }, [
        E('button', { class: 'btn', click: ui.hideModal }, [ _('Cancel') ]), ' ',
        E('button', { class: 'btn cbi-button-action', click: ui.createHandlerFn(this, doImport) }, [ _('Import') ])
      ])
    ]);
  };
}

function hpReadLastLogLine(skip) {
  return L.resolveDefault(fs.read('/var/run/homeproxy/homeproxy.log'), '').then((log) => {
    const lines = String(log || '').trim().split('\n').slice(skip || 0).filter((l) => l.indexOf('[SUBSCRIBE]') >= 0);
    return lines.length ? lines[lines.length - 1].replace(/^.*\[SUBSCRIBE\]\s*/, '') : '';
  });
}

function hpProgressNote(title, anchor) {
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

