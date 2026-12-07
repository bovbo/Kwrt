#!/usr/bin/env python3
"""CF 优选 IP v11.18.14：在 v11.18.13 安装包（../cfip-install.sh）上叠加，原地重写安装包。

用法：python3 patch_v18_14.py [cfip-install.sh]（已是 v11.18.14 时自动跳过）

实时域名监测详情改成「彩色细线小卡片」，字更清楚：
- 「Cloudflare 上的 DNS 记录」「路由器现在查到的」两行 IP 改成小卡片（IPv4 蓝框 / IPv6 紫框；不在 DNS 记录里的旧 IP 橙色虚线框）。
- 每个 IP 卡片：IP 小卡片 + 状态胶囊（绿=通 / 红=不通 / 灰=未测），每个测试 SNI 一行小卡片，右侧显示延迟或结果。
- 去掉灰底渐变和灰色小字，统一 12px 深色字，兼容暗色主题。
"""
import base64
import io
import re
import sys
import tarfile
from pathlib import Path

OLD_VER = 'v11.18.13-2026.12.07'
NEW_VER = 'v11.18.14-2026.12.07'


def once(s, a, b, what):
    n = s.count(a)
    if n != 1:
        raise SystemExit('锚点数量 %d（%s）：%s' % (n, what, a[:100]))
    return s.replace(a, b, 1)



def rep_all(s, pairs, what):
    for a, b in pairs:
        if a not in s:
            raise SystemExit('找不到（%s）：%s' % (what, a[:80]))
        s = s.replace(a, b)
    return s


def patch_backend(s):
    return s


OLD_NOTE = "                focus.push(E('p',{'class':'cfip-note'},'Cloudflare 上的 DNS 记录：'+((chosen.written||[]).join('、')||'无')+' ｜ 路由器现在查到的：'+((chosen.addresses||[]).join('、')||'未解析到')));\n"
NEW_NOTE = """                var wrIps=chosen.written||[],adIps=chosen.addresses||[];
                var ipChip=function(ip,cls){return E('span',{'class':'cfip-ipchip '+(ip.indexOf(':')>=0?'v6':'v4')+(cls?' '+cls:''),'title':cls==='old'?'不在 DNS 记录里，多为旧缓存':(ip.indexOf(':')>=0?'IPv6':'IPv4')},ip);};
                var oldN=adIps.filter(function(ip){return wrIps.indexOf(ip)<0;}).length;
                focus.push(E('div',{'class':'cfip-iprow'},[E('span',{'class':'cfip-iprow-t'},'Cloudflare 上的 DNS 记录 '+wrIps.length+' 个')].concat(wrIps.length?wrIps.map(function(ip){return ipChip(ip,'');}):[E('span',{'class':'cfip-ipchip none'},'无')])));
                focus.push(E('div',{'class':'cfip-iprow'},[E('span',{'class':'cfip-iprow-t'},'路由器现在查到的 '+adIps.length+' 个')].concat(adIps.length?adIps.map(function(ip){return ipChip(ip,wrIps.indexOf(ip)<0?'old':'');}):[E('span',{'class':'cfip-ipchip none'},'未查到')]).concat(oldN?[E('span',{'class':'cfip-iprow-tip'},'橙色虚线 = 不在 DNS 记录里（'+oldN+' 个，多为路由器 DNS 旧缓存）')]:[])));
"""

OLD_CARD_A = "                    var desc=chHosts.map(function(host){\n"
OLD_CARD_B = "                        E('small',{},desc||'等待测试')\n                    ]);\n"
NEW_CARD = """                    var st=good?'pass':(rr.some(function(v){return v.state!=='skip';})?'fail':'wait');
                    var sniRows=chHosts.map(function(host){
                        var r=rr.filter(function(v){return v.host===host;})[0];
                        var c=!r?'wait':r.state==='pass'?'pass':r.state==='skip'?'skip':'fail';
                        var t=!r?'待测':r.state==='pass'?((r.ms!=null?r.ms+' ms':'通')+(r.colo?' · '+r.colo:'')):r.state==='skip'?'未测':'不通';
                        return E('span',{'class':'cfip-snichip '+c},[E('i',{},host),E('em',{},t)]);
                    });
                    return E('div',{'class':'cfip-domain-ip '+st},[
                        E('div',{'class':'cfip-dip-head'},[
                            E('span',{'class':'cfip-ipchip '+(ip.indexOf(':')>=0?'v6':'v4')+(wrIps.indexOf(ip)<0?' old':'')},ip),
                            E('span',{'class':'cfip-dip-st '+st},good?('✓ 通'+(bestR?' '+bestR.ms+' ms'+(bestR.colo?' · '+bestR.colo:''):'')):st==='fail'?'✗ 不通 / 超时':'… 本轮未测')
                        ]),
                        E('div',{'class':'cfip-dip-sni'},sniRows.length?sniRows:[E('span',{'class':'cfip-snichip wait'},[E('i',{},'测试 SNI'),E('em',{},'待测')])])
                    ]);
"""

CSS_ANCHOR = ".cfip-page .cfip-form-v2 .cbi-value { flex-wrap:wrap; }\\n"
CSS = (
    ".cfip-page .cfip-iprow { display:flex; flex-wrap:wrap; align-items:center; gap:6px; margin:7px 0; }\\n"
    ".cfip-page .cfip-iprow-t { font-size:12.5px; font-weight:700; color:var(--cfip-ink); margin-right:4px; }\\n"
    ".cfip-page .cfip-iprow-tip { font-size:12px; font-weight:600; color:#b56a00; }\\n"
    ".cfip-page .cfip-ipchip { display:inline-block; max-width:100%; font:600 12px/1.55 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace; color:var(--cfip-ink); background:var(--cfip-card); border:1px solid #2d86d2; border-radius:7px; padding:1px 7px; overflow-wrap:anywhere; }\\n"
    ".cfip-page .cfip-ipchip.v6 { border-color:#8f5bd0; }\\n"
    ".cfip-page .cfip-ipchip.old { border:1px dashed #d99530; }\\n"
    ".cfip-page .cfip-ipchip.none { border-color:#9aa7b4; font-family:inherit; }\\n"
    ".cfip-page .cfip-domain-ip { background:var(--cfip-card) !important; border:1px solid #9ab6d0 !important; box-shadow:none !important; padding:8px 9px !important; }\\n"
    ".cfip-page .cfip-domain-ip.pass { border-color:#1fa388 !important; }\\n"
    ".cfip-page .cfip-domain-ip.fail { border-color:#e0484d !important; }\\n"
    ".cfip-page .cfip-domain-ip > * { font-size:12px !important; line-height:1.5 !important; color:var(--cfip-ink); }\\n"
    ".cfip-page .cfip-dip-head { display:flex !important; flex-wrap:wrap; align-items:center; gap:6px; margin-bottom:7px; }\\n"
    ".cfip-page .cfip-dip-st { font-size:12px; font-weight:700; border:1px solid #9aa7b4; border-radius:999px; padding:0 8px; color:var(--cfip-ink); white-space:nowrap; }\\n"
    ".cfip-page .cfip-dip-st.pass { border-color:#1fa388; color:#0e8a55; }\\n"
    ".cfip-page .cfip-dip-st.fail { border-color:#e0484d; color:#d0343a; }\\n"
    ".cfip-page .cfip-dip-sni { display:flex !important; flex-direction:column; gap:4px; }\\n"
    ".cfip-page .cfip-snichip { display:flex; justify-content:space-between; align-items:center; gap:8px; border:1px solid #9ab6d0; border-left-width:3px; border-radius:6px; padding:1px 7px; font-size:12px; line-height:1.6; color:var(--cfip-ink); background:var(--cfip-card); }\\n"
    ".cfip-page .cfip-snichip i { font-style:normal; font-weight:500; min-width:0; overflow-wrap:anywhere; }\\n"
    ".cfip-page .cfip-snichip em { font-style:normal; font-weight:700; white-space:nowrap; }\\n"
    ".cfip-page .cfip-snichip.pass { border-color:#1fa388; }\\n"
    ".cfip-page .cfip-snichip.pass em { color:#0e8a55; }\\n"
    ".cfip-page .cfip-snichip.fail { border-color:#e0484d; }\\n"
    ".cfip-page .cfip-snichip.fail em { color:#d0343a; }\\n"
    ".cfip-page .cfip-snichip.wait em { color:#2d86d2; }\\n"
    ".cfip-page .cfip-snichip.skip { border-style:dashed; border-color:#9aa7b4; }\\n"
)


def patch_ui(s):
    s = once(s, OLD_NOTE, NEW_NOTE, 'ip rows')
    a = s.index(OLD_CARD_A)
    b = s.index(OLD_CARD_B, a) + len(OLD_CARD_B)
    s = s[:a] + NEW_CARD + s[b:]
    s = once(s, CSS_ANCHOR, CSS + CSS_ANCHOR, 'css chips')
    return s



def main():
    path = Path(sys.argv[1] if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / 'cfip-install.sh')
    inst = path.read_text(encoding='utf-8')
    if NEW_VER in inst:
        print('已经是 ' + NEW_VER + '，跳过'); return
    m = re.search(r"cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n", inst, re.S)
    if not m:
        raise SystemExit('找不到安装包里的 base64 段')
    raw = base64.b64decode(m.group(1))
    src = tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz')
    out = io.BytesIO()
    dst = tarfile.open(fileobj=out, mode='w:gz', format=tarfile.GNU_FORMAT)
    seen = set()
    for ti in src.getmembers():
        data = src.extractfile(ti).read() if ti.isfile() else None
        if data is not None:
            name = ti.name.lstrip('./')
            txt = None
            if name in ('usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js'):
                txt = data.decode('utf-8')
                txt = patch_backend(txt) if name == 'usr/bin/cfip' else patch_ui(txt)
                seen.add(name)
            if OLD_VER.encode() in data or txt is not None:
                txt = (txt if txt is not None else data.decode('utf-8')).replace(OLD_VER, NEW_VER)
                data = txt.encode('utf-8')
            ti.size = len(data)
            dst.addfile(ti, io.BytesIO(data))
        else:
            dst.addfile(ti)
    dst.close()
    if seen != {'usr/bin/cfip', 'www/luci-static/resources/view/cfip/main.js'}:
        raise SystemExit('安装包里缺少要打补丁的文件：' + repr(seen))
    b64 = base64.encodebytes(out.getvalue()).decode('ascii').rstrip('\n')
    inst = inst[:m.start(1)] + b64 + inst[m.end(1):]
    inst = inst.replace(OLD_VER, NEW_VER).replace('v11.18.13', 'v11.18.14')
    path.write_text(inst, encoding='utf-8')
    print('已生成 ' + NEW_VER + ' → ' + str(path))


if __name__ == '__main__':
    main()
