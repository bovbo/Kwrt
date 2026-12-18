#!/usr/bin/env python3
"""Maintain the generated section of custom/homeproxy-ui-layer.sh.

  unpack --pristine DIR --out DIR
      Copy the pristine luci-app-homeproxy package tree to DIR and run the layer
      on it exactly as build.sh does (BusyBox ash, HPL_ROOT=DIR). DIR is then
      the installed result; edit files there to make changes.

  pack --pristine DIR --target DIR
      Regenerate hp_manifest / hp_payloads / hp_patches from the difference
      between the pristine tree and the edited target tree, and write them into
      the layer between the HP-LAYER-GENERATED markers.

The pristine tree is the luci-app-homeproxy package root the SDK builds from
HP_REF (build_dir/.../.pkgdir/luci-app-homeproxy), before build.sh adds
anything. Typical change: unpack, edit, pack, then unpack again and compare.
"""
import argparse, hashlib, os, shutil, stat, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
LAYER = HERE.parent / 'custom' / 'homeproxy-ui-layer.sh'
BEGIN = '# >>> HP-LAYER-GENERATED >>>\n'
END = '# <<< HP-LAYER-GENERATED <<<\n'
EOF_TAG = '__HP_EOF__'
# Files that belong to the router's user data: created only when missing.
SEED_DIR = 'etc/homeproxy/resources/'
# Created by the layer itself at install time; never packed.
SKIP = ('etc/homeproxy/custom-layer/feature-original/',
        'usr/libexec/homeproxy-custom-layer/homeproxy-ui-layer.sh')


def sha(p):
    return hashlib.sha256(Path(p).read_bytes()).hexdigest()


def tree(root):
    out = {}
    for dp, dns, fns in os.walk(root):
        for n in dns + fns:
            p = Path(dp) / n
            if p.is_dir() and not p.is_symlink():
                continue
            out[str(p.relative_to(root))] = p
    return out


def text_lines(path, what):
    data = Path(path).read_bytes()
    if b'\r' in data or b'\0' in data:
        sys.exit(f'{what}: CR/NUL bytes are not supported')
    return data.decode('utf-8')


def payload(rel, path):
    body = text_lines(path, rel)
    if body and not body.endswith('\n'):
        sys.exit(f'{rel}: new file must end with a newline')
    if (EOF_TAG + '\n') in ('\n' + body) or body.startswith(EOF_TAG + '\n'):
        sys.exit(f'{rel}: contains the heredoc terminator {EOF_TAG}')
    return f"hp_put /{rel} <<'{EOF_TAG}'\n{body}{EOF_TAG}\n"


def udiff(rel, a, b):
    old = text_lines(a, rel)
    new = text_lines(b, rel)
    if new and not new.endswith('\n'):
        sys.exit(f'{rel}: patched file must end with a newline')
    with tempfile.TemporaryDirectory() as t:
        pa, pb = Path(t, 'a'), Path(t, 'b')
        # The applier reads lines with awk, so a missing final newline on the
        # pristine side is equivalent to having one.
        pa.write_text(old if old.endswith('\n') or not old else old + '\n', encoding='utf-8')
        pb.write_text(new, encoding='utf-8')
        r = subprocess.run(['diff', '-U0', str(pa), str(pb)], capture_output=True, text=True)
    if r.returncode not in (0, 1):
        sys.exit(f'{rel}: diff failed: {r.stderr}')
    lines = r.stdout.splitlines(keepends=True)[2:] if r.stdout else []
    body = ''.join(lines)
    if any(l.startswith('\\') for l in lines):
        sys.exit(f'{rel}: unexpected "no newline" marker in diff')
    return f"hp_diff /{rel} <<'{EOF_TAG}'\n{body}{EOF_TAG}\n"


def mode(p):
    return '%04o' % stat.S_IMODE(os.lstat(p).st_mode)


def pack(pristine, target, layer):
    P, T = tree(pristine), tree(target)
    missing = sorted(k for k in P if k not in T)
    if missing:
        sys.exit('target lacks pristine files (the layer never deletes): ' + ', '.join(missing))
    manifest, payloads, patches = [], [], []
    for rel in sorted(T):
        if rel.startswith(SKIP):
            continue
        t = T[rel]
        if t.is_symlink():
            if rel in P and P[rel].is_symlink() and os.readlink(P[rel]) == os.readlink(t):
                continue
            manifest.append(f'link - /{rel} {os.readlink(t)} -')
            continue
        if rel not in P:
            if rel.startswith(SEED_DIR):
                manifest.append(f'seed {mode(t)} /{rel} - -')
            else:
                manifest.append(f'new {mode(t)} /{rel} - {sha(t)}')
            payloads.append(payload(rel, t))
            continue
        p = P[rel]
        if p.read_bytes() == t.read_bytes() and mode(p) == mode(t):
            continue
        manifest.append(f'patch {mode(t)} /{rel} {sha(p)} {sha(t)}')
        patches.append(udiff(rel, p, t))
    gen = (BEGIN +
           '# 由 tools/hp-layer-pack.py 根据上游原版与目标文件树生成，请勿手工修改。\n'
           "hp_manifest() {\n  cat <<'__HP_MANIFEST__'\n" + '\n'.join(manifest) + '\n__HP_MANIFEST__\n}\n\n'
           'hp_payloads() {\n' + ''.join(payloads) + '}\n\n'
           'hp_patches() {\n' + ''.join(patches) + '}\n' + END)
    s = Path(layer).read_text(encoding='utf-8')
    if s.count(BEGIN) != 1 or s.count(END) != 1:
        sys.exit('layer: generated-section markers missing or duplicated')
    a, b = s.index(BEGIN), s.index(END) + len(END)
    Path(layer).write_text(s[:a] + gen + s[b:], encoding='utf-8')
    kinds = {}
    for m in manifest:
        kinds[m.split()[0]] = kinds.get(m.split()[0], 0) + 1
    print(f'packed {layer}: ' + ', '.join(f'{k}={v}' for k, v in sorted(kinds.items())))


def unpack(pristine, out, layer):
    out = Path(out)
    if out.exists():
        shutil.rmtree(out)
    shutil.copytree(pristine, out, symlinks=True)
    bb = shutil.which('busybox')
    if not bb:
        sys.exit('busybox is required (the router runs BusyBox ash)')
    with tempfile.TemporaryDirectory() as t:
        bin_dir = Path(t, 'bin'); bin_dir.mkdir()
        for a in subprocess.run([bb, '--list'], capture_output=True, text=True, check=True).stdout.split():
            os.symlink(bb, bin_dir / a)
        env = {'PATH': str(bin_dir), 'HOME': t, 'HPL_ROOT': str(out.resolve())}
        r = subprocess.run([str(bin_dir / 'ash'), str(Path(layer).resolve()), 'install'],
                           env=env, cwd=t, capture_output=True, text=True)
    sys.stdout.write(r.stdout); sys.stderr.write(r.stderr)
    if r.returncode:
        sys.exit(r.returncode)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('cmd', choices=['pack', 'unpack'])
    ap.add_argument('--pristine', required=True)
    ap.add_argument('--target')
    ap.add_argument('--out')
    ap.add_argument('--layer', default=str(LAYER))
    a = ap.parse_args()
    if a.cmd == 'pack':
        pack(a.pristine, a.target or sys.exit('--target required'), a.layer)
    else:
        unpack(a.pristine, a.out or sys.exit('--out required'), a.layer)


if __name__ == '__main__':
    main()
