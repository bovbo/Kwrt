#!/usr/bin/env python3
"""Exercise the actual build.sh package lookup and version guard with stale SDK dirs."""
import os
from pathlib import Path
import re
import subprocess
import tempfile

build = (Path(__file__).resolve().parents[1] / 'build.sh').read_text()
def fn(name):
    m = re.search(r'^' + name + r'\(\) \{[^\n]*\n.*?^\}', build, re.M | re.S)
    assert m, name
    return m.group()
functions = fn('find_pkg_root') + '\n' + fn('hiddify_binary_version_matches')
with tempfile.TemporaryDirectory() as temp:
    sdk = Path(temp) / 'sdk'
    base = sdk / 'build_dir' / 'target-arm'
    for v in ('6.1.0', '6.1.1'):
        (base / f'hiddify-core-{v}' / '.pkgdir' / 'hiddify-core').mkdir(parents=True)
    (base / 'luci-app-homeproxy-2026' / 'ipkg-arm' / 'luci-app-homeproxy').mkdir(parents=True)
    old = Path(temp) / 'old.elf'; new = Path(temp) / 'new.elf'
    # Put lots of data after the matching string: grep -q would close the pipe
    # early and make strings fail with SIGPIPE under set -o pipefail.
    old.write_bytes(b'6.1.0\0' + b'padding-string\0' * 100000)
    new.write_bytes(b'6.1.1\0' + b'padding-string\0' * 100000)
    script = '''set -Eeuo pipefail
''' + functions + '''
[[ $(find_pkg_root hiddify-core 6.1.1) == */hiddify-core-6.1.1/.pkgdir/hiddify-core ]]
[[ $(find_pkg_root hiddify-core 6.1.0) == */hiddify-core-6.1.0/.pkgdir/hiddify-core ]]
[[ -z $(find_pkg_root hiddify-core 9.9.9) ]]
[[ $(find_pkg_root luci-app-homeproxy) == */ipkg-arm/luci-app-homeproxy ]]
hiddify_binary_version_matches "$NEW" 6.1.1
! hiddify_binary_version_matches "$OLD" 6.1.1
! hiddify_binary_version_matches "$NEW" 6.1.10
'''
    subprocess.run(['bash', '-c', script], check=True, env={**os.environ, 'SDK_DIR': str(sdk), 'OLD': str(old), 'NEW': str(new)})
print('PASS package version: stale SDK, version filter, exact match and pipefail/SIGPIPE')
