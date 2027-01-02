#!/usr/bin/env python3
"""HP_UCODE_SYNTAX_GATE_V1: parse-only syntax check for the two HomeProxy
ucode scripts shipped via the UI layer (.warp-work/generate_client.uc and
.warp-work/update_subscriptions.uc, byte-identical to the layer targets).

Why: CI 52102820508 failed only in the build stage because a deleted closing
brace made generate_client.uc unparseable; precheck static assertions never
parsed ucode. This gate compiles each file to bytecode with `ucode -c`
without executing it. Imports are satisfied by generated stub modules that
export exactly the imported names, so no router libraries are needed.

Usage: check-ucode-syntax.py [file.uc ...]   (default: the two layer targets)
Env:   UCODE=/path/to/ucode                  (default: ucode from PATH)
"""
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
DEFAULT_FILES = [
    os.path.join(ROOT, ".warp-work", "generate_client.uc"),
    os.path.join(ROOT, ".warp-work", "update_subscriptions.uc"),
]
IMPORT_RE = re.compile(
    r"import\s+(?:\*\s+as\s+\w+|\{([^}]*)\}|\w+)\s+from\s+['\"]([^'\"]+)['\"]",
    re.S,
)


def collect_imports(path):
    """Return {module: {exported_name, ...}} for one ucode source file."""
    with open(path, encoding="utf-8", errors="replace") as fh:
        src = fh.read()
    modules = {}
    for names, module in IMPORT_RE.findall(src):
        bucket = modules.setdefault(module, set())
        for item in names.split(","):
            item = item.strip()
            if not item:
                continue
            # `import { foo as bar }` needs the module to export `foo`.
            bucket.add(item.split()[0])
    return modules


def write_stubs(modules, stub_dir):
    for module, names in modules.items():
        rel = module.replace(".", "/") + ".uc"
        dest = os.path.join(stub_dir, rel)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        lines = [f"const {name} = null;" for name in sorted(names)]
        if names:
            lines.append("export { " + ", ".join(sorted(names)) + " };")
        with open(dest, "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")


def extract_homeip_uc(dest):
    """homeip.uc 只存在于 layer payload（真机 .28 new RegExp Syntax error
    就是它漏过语法门）；抽出到临时文件一并 parse 检查。"""
    layer = os.path.join(ROOT, "rt-ac42u-build", "custom", "homeproxy-ui-layer.sh")
    with open(layer, encoding="utf-8") as fh:
        s = fh.read()
    head = "hp_put /usr/libexec/homeip/homeip.uc <<'__HP_EOF__'\n"
    if head not in s:
        return None  # .36 起旧 homeip.uc 已删，无可抽
    rest = s[s.index(head) + len(head):]
    payload = rest[:rest.index("\n__HP_EOF__\n") + 1]
    with open(dest, "w", encoding="utf-8") as fh:
        fh.write(payload)
    return dest


def main(argv):
    files = argv[1:] or DEFAULT_FILES
    ucode = os.environ.get("UCODE", "ucode")
    modules = {}
    for path in files:
        for module, names in collect_imports(path).items():
            modules.setdefault(module, set()).update(names)
    failed = False
    with tempfile.TemporaryDirectory(prefix="hp-ucode-stubs-") as stub_dir:
        if not argv[1:]:
            _hp = extract_homeip_uc(os.path.join(stub_dir, "homeip.uc"))
        if _hp:
            files = files + [_hp]
            for module, names in collect_imports(files[-1]).items():
                modules.setdefault(module, set()).update(names)
        write_stubs(modules, stub_dir)
        for path in files:
            proc = subprocess.run(
                [ucode, "-L", stub_dir, "-c", "-o", os.devnull, path],
                capture_output=True, text=True,
            )
            if proc.returncode != 0:
                failed = True
                print(f"UCODE SYNTAX FAIL: {path}", file=sys.stderr)
                sys.stderr.write(proc.stderr or proc.stdout)
            else:
                print(f"ucode syntax OK: {path}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
