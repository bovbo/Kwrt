#!/usr/bin/env python3
"""从完整 cfip-install.sh 派生不携带、不安装、不覆盖扫描器的轻量安装脚本。"""
import base64
import gzip
import hashlib
import io
from pathlib import Path
import re
import tarfile
import zipfile
from steady_patch import VERSION, DISPLAY_NAME, patch_main, patch_ui
from release_meta import ARCHIVE_NAME, ZIP_DATE, BASE_VERSION

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parent / 'cfip-install.sh'
OUTPUT = HERE / 'cfip-install.sh'


def main():
    if tuple(map(int, BASE_VERSION.split('.'))) >= (11, 18, 0):
        from build_v18 import build
        return build()
    source = SOURCE.read_text()
    pattern = r"^cat > /tmp/cfip\.b64 <<'CFIP_B64_EOF'\n(.*?)\nCFIP_B64_EOF\n"
    matches = list(re.finditer(pattern, source, re.M | re.S))
    assert len(matches) == 1, '内嵌包锚点不唯一'
    match = matches[0]
    raw = base64.b64decode(match[1])
    payload = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(raw), mode='r:gz') as src:
        names = src.getnames()
        assert names.count('usr/bin/mcis') == 1
        assert 'usr/bin/cfip-probe' not in names
        with tarfile.open(fileobj=payload, mode='w') as dst:
            for member in src:
                if member.name == 'usr/bin/mcis':
                    continue
                if member.isfile():
                    data = src.extractfile(member).read()
                    if member.name == 'usr/bin/cfip':
                        data = patch_main(data.decode()).encode()
                    elif member.name == 'www/luci-static/resources/view/cfip/main.js':
                        data = patch_ui(data.decode()).encode()
                    elif member.name == 'usr/share/luci/menu.d/luci-app-cfip.json':
                        pass  # Keep the navigation title exactly CF 优选 IP.
                    member.size = len(data)
                    dst.addfile(member, io.BytesIO(data))
                else:
                    dst.addfile(member)
            for source_name, target in [('steady-curl.sh', 'usr/libexec/cfip-steady-curl'),
                                        ('steady-worker.uc', 'usr/libexec/cfip-steady-worker.uc')]:
                data = (HERE / source_name).read_bytes()
                info = tarfile.TarInfo(target)
                info.size = len(data)
                info.mode = 0o755
                info.mtime = 1796169600
                dst.addfile(info, io.BytesIO(data))
    blob = base64.b64encode(gzip.compress(payload.getvalue(), mtime=0)).decode()
    wrapped = '\n'.join(blob[i:i + 76] for i in range(0, len(blob), 76))
    result = source[:match.start()] + "cat > /tmp/cfip.b64 <<'CFIP_B64_EOF'\n" + wrapped + '\nCFIP_B64_EOF\n' + source[match.end():]
    chmod_line = next(line for line in result.splitlines() if line.startswith('chmod 755 '))
    assert chmod_line.count(' "$R/usr/bin/mcis"') == 1
    result = result.replace(chmod_line, chmod_line.replace(' "$R/usr/bin/mcis"', ''), 1)
    start = result.index('# mcis 程序（ARMv7，0.2.4-cfip5）')
    end = result.index('echo "下一步：', start)
    result = result[:start] + '''echo
echo "== 安装完成（不含扫描器） =="
echo "mcis：使用已有 $R/usr/bin/mcis（未安装、未覆盖、未修改权限）"
echo "要求版本：0.2.4-cfip5；零 Worker 默认模式不调用 Worker/KV。"
echo "新增：终选候选 curl 多连接稳态测速（t0/t1/t2/t3.speed.cloudflare.com），预热载荷不计分。"
''' + result[end:]
    result = result.replace('（mcis 单引擎 · 零 Worker 默认）一键安装', '（不含扫描器 · 使用已有 mcis · 零 Worker 默认）一键安装', 1)
    result = result.replace('（mcis 单引擎 · 零 Worker）安装 ==', '（不含扫描器 · 使用已有 mcis）安装 ==', 1)
    anchor = 'R="${CFIP_ROOT:-}"\n'
    assert result.count(anchor) == 1
    result = result.replace(anchor, anchor + '''# 本包依赖预先安装的 mcis；在任何安装操作前检查，绝不自动导入扫描器。
if [ ! -x "$R/usr/bin/mcis" ]; then
    echo "缺少可执行的 $R/usr/bin/mcis；请先安装 mcis 0.2.4-cfip5，再运行本脚本。"
    exit 1
fi
''', 1)
    refresh = (HERE / 'install-ui-refresh.sh').read_text().replace('__BASE_VERSION__', BASE_VERSION).replace('__BUILD_VERSION__', VERSION)
    cache_anchor = 'rm -f "$R/tmp/luci-indexcache"* 2>/dev/null'
    assert result.count(cache_anchor) == 1
    result = result.replace(cache_anchor, refresh + '\n' + cache_anchor, 1)
    result = result.replace('/etc/init.d/rpcd reload >/dev/null 2>&1', ': # rpcd restarted above to invalidate in-memory menus')
    result = result.replace('echo "== 安装完成（不含扫描器） =="',
                            'echo "== 安装完成（不含扫描器） =="\necho "后端版本：$CFIP_INSTALLED_VERSION"', 1)
    lines = result.splitlines()
    lines[0] = '# ' + DISPLAY_NAME + ' · 不含扫描器 · 保留已有 mcis 与用户配置'
    lines = [('echo \"== ' + DISPLAY_NAME + '（使用已有 mcis）安装 ==\"') if line.startswith('echo \"== CF 优选 IP ') else line for line in lines]
    OUTPUT.write_text('#!/bin/sh\n' + '\n'.join(lines) + '\n')
    OUTPUT.chmod(0o755)
    OUTPUT.with_name(OUTPUT.name + '.sha256').write_text(
        hashlib.sha256(OUTPUT.read_bytes()).hexdigest() + '  ' + OUTPUT.name + '\n')
    with zipfile.ZipFile(HERE / 'cfip-install-no-scanner.zip', 'w', zipfile.ZIP_DEFLATED) as archive:
        info = zipfile.ZipInfo('cfip-install.sh', date_time=ZIP_DATE)
        info.compress_type = zipfile.ZIP_DEFLATED
        info.external_attr = 0o100755 << 16
        archive.writestr(info, OUTPUT.read_bytes())
    dated = HERE / ARCHIVE_NAME
    dated.write_bytes((HERE / 'cfip-install-no-scanner.zip').read_bytes())
    dated.with_suffix('.zip.sha256').write_text(hashlib.sha256(dated.read_bytes()).hexdigest() + '  ' + dated.name + '\n')
    print(f'{OUTPUT}: {OUTPUT.stat().st_size} bytes; {len(names) + 1} payload files')


if __name__ == '__main__':
    main()
