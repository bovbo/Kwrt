#!/usr/bin/env python3
"""HP_UCODE_SYNTAX_GATE_V1: parse-only syntax check for the ucode scripts the
build actually installs.

The UI layer is a diff against pristine upstream files. The old gate parsed
.warp-work/generate_client.uc, which is only a stale snapshot and is not what
the router runs. This gate rebuilds the real installed files instead:

  1. apply the layer's -U0 hp_diff to the pristine upstream file;
  2. verify the result matches the layer manifest target sha256;
  3. apply the HomeIP generator patch exactly as build.sh does (generate_client);
  4. compile each result with `ucode -c` (no execution).

Explicit file arguments are still accepted and checked as-is.
Env: UCODE=/path/to/ucode (default: ucode from PATH)
"""
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..")
LAYER = os.path.join(ROOT, "rt-ac42u-build", "custom", "homeproxy-ui-layer.sh")
HOMEIP_GEN_PATCH = os.path.join(
    ROOT, "laobing-homeproxy-router", "router", "homeproxy",
    "generate_client.uc.ui36.patch",
)
DEFAULT_TARGETS = [
    {
        "path": "/etc/homeproxy/scripts/generate_client.uc",
        "pristine": os.path.join(ROOT, ".warp-work", "generate_client.orig.uc"),
        "patch": HOMEIP_GEN_PATCH,
    },
    {
        "path": "/etc/homeproxy/scripts/update_subscriptions.uc",
        "pristine": os.path.join(ROOT, ".warp-work", "update_subscriptions.orig.uc"),
    },
]
IMPORT_RE = re.compile(
    r"import\s+(?:\*\s+as\s+\w+|\{([^}]*)\}|\w+)\s+from\s+['\"]([^'\"]+)['\"]",
    re.S,
)
HUNK_RE = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def layer_text():
    with open(LAYER, encoding="utf-8") as fh:
        return fh.read()


def layer_manifest(text, path):
    head = "cat <<'__HP_MANIFEST__'\n"
    begin = text.index(head) + len(head)
    body = text[begin:text.index("\n__HP_MANIFEST__\n", begin)]
    for line in body.splitlines():
        parts = line.split()
        if len(parts) == 5 and parts[0] == "patch" and parts[2] == path:
            return parts[1], parts[3], parts[4]
    raise RuntimeError(f"layer manifest has no patch entry for {path}")


def layer_diff(text, path):
    head = f"hp_diff {path} <<'__HP_EOF__'\n"
    if text.count(head) != 1:
        raise RuntimeError(f"layer has {text.count(head)} hp_diff blocks for {path}")
    begin = text.index(head) + len(head)
    end = text.index("\n__HP_EOF__\n", begin)
    return text[begin:end]


def apply_udiff(original, diff, path):
    """Apply -U0 hunks the same way the layer's awk hp_apply_diff does."""
    src = original.splitlines()
    out = []
    pos = 0  # 0-based next source line
    lines = diff.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        m = HUNK_RE.match(line)
        if not m:
            raise RuntimeError(f"{path}: unexpected diff line: {line!r}")
        old_start = int(m.group(1))
        old_count = int(m.group(2)) if m.group(2) is not None else 1
        # Layer awk: copy_to(oc == 0 ? os : os - 1)
        target = old_start if old_count == 0 else old_start - 1
        if target < pos or target > len(src):
            raise RuntimeError(
                f"{path}: hunk starts at {line!r} but source position is {pos + 1}"
            )
        out.extend(src[pos:target])
        pos = target
        i += 1
        while i < len(lines) and not lines[i].startswith("@@ "):
            hunk_line = lines[i]
            if hunk_line.startswith("-"):
                if pos >= len(src) or src[pos] != hunk_line[1:]:
                    raise RuntimeError(f"{path}: diff deletion mismatch at line {pos + 1}")
                pos += 1
            elif hunk_line.startswith("+"):
                out.append(hunk_line[1:])
            elif hunk_line.startswith("\\"):
                pass
            else:
                raise RuntimeError(f"{path}: unexpected hunk line: {hunk_line!r}")
            i += 1
    out.extend(src[pos:])
    return "\n".join(out) + "\n"


def reconstruct(spec, workdir, text):
    """Return path to the exact file that will be installed."""
    path = spec["path"]
    _mode, orig_sha, target_sha = layer_manifest(text, path)
    with open(spec["pristine"], encoding="utf-8") as fh:
        original = fh.read()
    if sha256(original.encode("utf-8")) != orig_sha:
        raise RuntimeError(f"{path}: pristine source does not match manifest original sha256")
    patched = apply_udiff(original, layer_diff(text, path), path)
    data = patched.encode("utf-8")
    if sha256(data) != target_sha:
        raise RuntimeError(f"{path}: layer patch result does not match manifest target sha256")
    dest = os.path.join(workdir, os.path.basename(path))
    with open(dest, "wb") as fh:
        fh.write(data)
    patch_file = spec.get("patch")
    if patch_file:
        if b"homeip_merge" not in data:
            patch_exe = shutil.which("patch")
            if not patch_exe:
                raise RuntimeError("patch executable is required to apply HomeIP generator patch")
            with open(patch_file, "rb") as fh:
                proc = subprocess.run(
                    [patch_exe, "--fuzz=2", dest],
                    stdin=fh, capture_output=True, text=True,
                )
            if proc.returncode != 0:
                raise RuntimeError(
                    f"{path}: HomeIP patch failed ({proc.returncode}): "
                    f"{proc.stderr or proc.stdout}"
                )
            with open(dest, "rb") as fh:
                data = fh.read()
            if b"homeip_merge" not in data:
                raise RuntimeError(f"{path}: HomeIP patch applied but homeip_merge is absent")
    print(f"installed target: {path} sha256={sha256(data)}")
    return dest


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


def main(argv):
    ucode = os.environ.get("UCODE", "ucode")
    with tempfile.TemporaryDirectory(prefix="hp-ucode-stubs-") as stub_dir:
        if argv[1:]:
            files = argv[1:]
        else:
            text = layer_text()
            files = [reconstruct(spec, stub_dir, text) for spec in DEFAULT_TARGETS]
        modules = {}
        for path in files:
            for module, names in collect_imports(path).items():
                modules.setdefault(module, set()).update(names)
        write_stubs(modules, stub_dir)
        failed = False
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
