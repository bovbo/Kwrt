#!/usr/bin/env python3
"""Push local commits fc002499 + 16ea01b5 to bovbo/Kwrt feature branch via
Git Data API. Base: remote feature head 3a4d68c0 (tree == local c26a3a78).
Each commit recreated with identical author/committer/message; tree SHA must
equal local tree; ref PATCH force=false after re-checking remote head."""
import base64, json, subprocess, sys, urllib.request, urllib.error
sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request, read_json_response

REPO = "/repos/bovbo/Kwrt"
FEATURE = "feature/muse-ai-dedicated-egress"
EXPECT_FEATURE = "3a4d68c06ee6a51b065b150d056df383602d9358"
CLONE = "/home/hatch/workspace/goals/kwrt/hidden_files/warp-review-20261227"
COMMITS = ["fc002499ea261ce94ebfa2d5860c6ba68c63cafc",
           subprocess.check_output(["git", "-C", CLONE, "rev-parse", "HEAD"], text=True).strip()]

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        raise RuntimeError("redirect refused")

def call(method, path, payload=None):
    url = "https://api.github.com" + path
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "Muse-custom-github",
        "Content-Type": "application/json",
    })
    add_surrogate_to_request(req, "custom.github", allowed_hosts=["api.github.com"])
    try:
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=60) as resp:
            return read_json_response(resp)
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        print(f"HTTP {e.code} {method} {path}: {body[:1000]}")
        sys.exit(1)

def git(*args, binary=False):
    out = subprocess.check_output(["git", "-C", CLONE, *args])
    return out if binary else out.decode().strip()

def ident_of(raw, key):
    for line in raw.splitlines():
        if line.startswith(key + " "):
            rest = line[len(key) + 1:]
            name, rest = rest.rsplit(" <", 1)
            email, rest = rest.split("> ", 1)
            ts, tz = rest.split()
            import datetime
            dt = datetime.datetime.fromtimestamp(int(ts), datetime.timezone.utc)
            return {"name": name, "email": email,
                    "date": dt.strftime("%Y-%m-%dT%H:%M:%SZ")}
    raise ValueError(key)

head = call("GET", f"{REPO}/git/ref/heads/{FEATURE}")["object"]["sha"]
print("remote feature:", head)
assert head == EXPECT_FEATURE, "feature head moved, stop"
base_tree = call("GET", f"{REPO}/git/commits/{head}")["tree"]["sha"]
assert base_tree == git("rev-parse", "c26a3a78^{tree}"), "base tree mismatch"
parent = head
for local in COMMITS:
    parent_local = git("rev-parse", f"{local}^")
    changed = git("diff", "--name-status", parent_local, local).splitlines()
    entries = []
    for line in changed:
        status, path = line.split("\t", 1)
        if status == "D":
            entries.append({"path": path, "mode": "100644", "type": "blob", "sha": None})
            continue
        content = git("show", f"{local}:{path}", binary=True)
        blob = call("POST", f"{REPO}/git/blobs", {
            "content": base64.b64encode(content).decode(), "encoding": "base64"})
        local_blob = git("rev-parse", f"{local}:{path}")
        assert blob["sha"] == local_blob, (path, blob["sha"], local_blob)
        mode = git("ls-tree", local, path).split()[0]
        entries.append({"path": path, "mode": mode, "type": "blob", "sha": blob["sha"]})
    tree = call("POST", f"{REPO}/git/trees", {"base_tree": base_tree, "tree": entries})
    local_tree = git("rev-parse", f"{local}^{{tree}}")
    print(local[:8], "tree", tree["sha"])
    assert tree["sha"] == local_tree, (tree["sha"], local_tree)
    raw = git("cat-file", "commit", local)
    message = raw.split("\n\n", 1)[1]
    commit = call("POST", f"{REPO}/git/commits", {
        "message": message, "tree": tree["sha"], "parents": [parent],
        "author": ident_of(raw, "author"), "committer": ident_of(raw, "committer")})
    print(local[:8], "-> remote commit", commit["sha"])
    parent = commit["sha"]
    base_tree = tree["sha"]

head2 = call("GET", f"{REPO}/git/ref/heads/{FEATURE}")["object"]["sha"]
assert head2 == EXPECT_FEATURE, "feature head moved during push, stop"
call("PATCH", f"{REPO}/git/refs/heads/{FEATURE}", {"sha": parent, "force": False})
final = call("GET", f"{REPO}/git/ref/heads/{FEATURE}")["object"]["sha"]
print("remote feature now:", final)
assert final == parent
print("PUSH_OK", parent)
