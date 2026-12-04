#!/usr/bin/env python3
"""Embed the auditable netq sources in the existing single-file UI installer."""
from pathlib import Path
import json
HERE=Path(__file__).resolve().parent
TARGET=HERE.parent/'homeproxy-ui-layer.sh'
START='# HP_NETQ_EMBED_BEGIN\n'
END='# HP_NETQ_EMBED_END\n'

def main():
    s=TARGET.read_text()
    if START in s:
        a=s.index(START);b=s.index(END,a)+len(END);s=s[:a]+s[b:]
    else:
        s=s.replace('  write_embedded_theme "$WORK/homeproxy-theme.js" || fail "内嵌主题解码失败"',
                    '  hp_netq_payloads\n  write_embedded_theme "$WORK/homeproxy-theme.js" || fail "内嵌主题解码失败"',1)
        s=s.replace('  # Commit patched sources only after preflight passed.',
                    '  hp_netq_stage\n\n  # Commit patched sources only after preflight passed.',1)
        s=s.replace('  patch_exec_acl\n', '  patch_exec_acl\n  hp_netq_install\n',1)
        s=s.replace('if grep -Fq "\'require homeproxy-fastdeps\';" "$V/node.js"',
                    'if [ -x "$S/hp-netq.sh" ] &&\n     grep -Fq \'hpNetq.attach(node)\' "$V/client.js" &&\n     grep -Fq "\'require homeproxy-fastdeps\';" "$V/node.js"',1)
        s=s.replace('off() {\n','off() {\n  rm -f /usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json "$RESOURCE/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq.uc"\n',1)
    cleanup='  rm -f "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json" "$RESOURCE/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq.uc"\n'
    s=s.replace('  rm -f /usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json "$RESOURCE/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq.uc"\n','')
    s=s.replace('off() {\n'+cleanup,'off() {\n')
    guard="  [ -d \"$BACKUP\" ] || fail '找不到 feature-original 备份目录，拒绝盲目回滚。'\n"
    if guard+cleanup not in s:
        assert s.count(guard)==1
        s=s.replace(guard,guard+cleanup)
    old_prereq='  # HP_NETQ_PREREQUISITES: fail before touching installed files.\n  for bin in curl timeout ucode; do command -v "$bin" >/dev/null 2>&1 || fail "网络检测依赖缺失：$bin"; done\n'
    new_prereq='  # HP_NETQ_PREREQUISITES: fail before touching installed files on live router.\n  if [ -z "${HPL_ROOT:-}" ]; then for bin in curl timeout ucode; do command -v "$bin" >/dev/null 2>&1 || fail "网络检测依赖缺失：$bin"; done; fi\n'
    if old_prereq in s:
        s=s.replace(old_prereq,new_prereq,1)
    elif '# HP_NETQ_PREREQUISITES' not in s:
        s=s.replace('install() {\n', 'install() {\n'+new_prereq,1)
    block=START+'hp_netq_payloads() {\n'
    for src,out in [('netq.uc','hp-netq.uc'),('netq.sh','hp-netq.sh'),('worker.sh','hp-netq-worker.sh'),('netq.js','homeproxy-netq.js'),('generator.uc','hp-netq-generator.txt')]:
        delim='__HP_NETQ_'+src.upper().replace('.','_')+'__'
        block+=f'  cat > "$WORK/{out}" <<\'{delim}\'\n'+(HERE/src).read_text()+delim+'\n'
    acl={'luci-app-homeproxy':{'description':'HomeProxy fixed-path network checks',
         'read':{'file':{'/etc/homeproxy/scripts/hp-netq.sh status':['exec']}},
         'write':{'file':{'/etc/homeproxy/scripts/hp-netq.sh start':['exec']}}}}
    # rpcd file.exec ACL matches command + arguments, keep read-only sessions passive.
    block+='  cat > "$WORK/hp-netq-acl.json" <<\'__HP_NETQ_ACL__\'\n'+json.dumps(acl,ensure_ascii=False,indent=2)+'\n__HP_NETQ_ACL__\n}\n'
    block+='''hp_netq_stage() {
  if ! grep -Fq "'require homeproxy-netq as hpNetq';" "$WORK/client.js"; then
    replace_once "$WORK/client.js" "'require homeproxy as hp';" "'require homeproxy as hp';'require homeproxy-netq as hpNetq';" || fail 'HomeProxy 检测模块依赖插入失败'
  fi
  if ! grep -Fq 'hpNetq.attach(node);' "$WORK/client.js"; then
    insert_after_regex "$WORK/client.js" "return m\\.render\\(\\)\\.then\\([^{}]*=>[[:space:]]*\\{" ' hpNetq.attach(node);' || fail 'HomeProxy 检测区插入失败'
  fi
  if ! grep -Fq 'HP_NETQ_PATH_V1' "$WORK/generate_client.uc"; then
    insert_before_file "$WORK/generate_client.uc" "system('mkdir -p ' + RUN_DIR);" "$WORK/hp-netq-generator.txt" || fail 'HomeProxy 专用入口生成器锚点不匹配'
  fi
  for f in hp-netq.sh hp-netq-worker.sh; do sh -n "$WORK/$f" || fail 'HomeProxy 检测脚本预检失败'; done
  if command -v ucode >/dev/null 2>&1; then
    ucode -c -o "$WORK/hp-netq.ucb" "$WORK/hp-netq.uc" || fail 'HomeProxy 检测 ucode 预检失败'
    ucode -L "$WORK" -c -o "$WORK/hp-netq-generator.ucb" "$WORK/generate_client.uc" || fail 'HomeProxy 生成器 ucode 预检失败'
    rm -f "$WORK/hp-netq.ucb" "$WORK/hp-netq-generator.ucb"
  fi
}
hp_netq_install() {
  cp "$WORK/hp-netq.uc" "$HP_SCRIPT/hp-netq.uc"
  cp "$WORK/hp-netq.sh" "$HP_SCRIPT/hp-netq.sh"
  cp "$WORK/hp-netq-worker.sh" "$HP_SCRIPT/hp-netq-worker.sh"
  chmod 0755 "$HP_SCRIPT/hp-netq.uc" "$HP_SCRIPT/hp-netq.sh" "$HP_SCRIPT/hp-netq-worker.sh"
  cp "$WORK/homeproxy-netq.js" "$CUSTOM/homeproxy-netq.js"
  ln -sf '../custom-layer/homeproxy-netq.js' "$RESOURCE/homeproxy-netq.js"
  mkdir -p "${HPL_ROOT:-}/usr/share/rpcd/acl.d"
  cp "$WORK/hp-netq-acl.json" "${HPL_ROOT:-}/usr/share/rpcd/acl.d/luci-app-homeproxy-netq.json"
  [ ! -x /etc/init.d/rpcd ] || /etc/init.d/rpcd restart >/dev/null 2>&1 || true
  say 'HomeProxy 网络检测已安装：国内直连 / 海外当前主节点 / 两路实测出口 IP；默认不主动检测。'
  say '请手动重启一次 HomeProxy 载入仅本机监听的检测入口；未自动重启核心，未修改 UCI 节点、订阅或用户分流规则。'
}
'''+END
    anchor='case "${1:-install}" in\n';assert s.count(anchor)==1
    s=s.replace(anchor,block+anchor)
    TARGET.write_text(s)
if __name__=='__main__':main()
