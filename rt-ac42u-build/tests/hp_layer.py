"""Read the embedded pieces of custom/homeproxy-ui-layer.sh for tests.

The layer embeds new files (hp_put), -U0 diffs against the pristine upstream
files (hp_diff) and a manifest (hp_manifest); see tools/hp-layer-pack.py.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LAYER = ROOT / 'custom' / 'homeproxy-ui-layer.sh'
TAG = '__HP_EOF__'


def text():
    return LAYER.read_text(encoding='utf-8')


def _heredoc(kind, path):
    s = text()
    head = f"{kind} {path} <<'{TAG}'\n"
    assert s.count(head) == 1, f'{kind} {path}: expected exactly one block'
    rest = s[s.index(head) + len(head):]
    if rest.startswith(TAG + '\n'):
        return ''
    return rest[:rest.index('\n' + TAG + '\n') + 1]


def payload(path):
    """Content of an embedded new/seed file."""
    return _heredoc('hp_put', path)


def diff(path):
    """-U0 hunks for a patched upstream file."""
    return _heredoc('hp_diff', path)


def added(path, begin, end):
    """Added lines of `path` from the line containing `begin` to the line containing `end`."""
    plus = [l[1:] for l in diff(path).splitlines() if l.startswith('+')]
    a = next(i for i, l in enumerate(plus) if begin in l)
    b = next(i for i in range(a, len(plus)) if end in plus[i])
    return '\n'.join(plus[a:b + 1]) + '\n'


def function(name):
    """Source of a top-level shell function of the layer (up to the first closing brace line)."""
    s = text()
    head = f'\n{name}() {{\n'
    assert s.count(head) == 1, name
    a = s.index(head) + 1
    return s[a:s.index('\n}\n', a) + 3]


def manifest():
    s = text()
    a = s.index("cat <<'__HP_MANIFEST__'\n") + len("cat <<'__HP_MANIFEST__'\n")
    return [l.split() for l in s[a:s.index('\n__HP_MANIFEST__\n', a)].splitlines()]
