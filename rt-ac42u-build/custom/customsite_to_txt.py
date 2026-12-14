#!/usr/bin/env python3
"""Convert custom/customsite.json into the line format read by generate_client.uc.

Input : {"version": 1, "rules": [{"domain": [...]}, {"domain_suffix": [...]},
        {"domain_keyword": [...]}, {"domain_regex": [...]}, {"ip_cidr": [...]}]}
Output: one "<type>=<value>" line per entry, empty file when nothing is valid.
"""
import json
import sys

KINDS = ("domain", "domain_suffix", "domain_keyword", "domain_regex", "ip_cidr")


def main(src, dst):
    try:
        with open(src, encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception as exc:  # noqa: BLE001 - build must not die on a bad list
        print("customsite: cannot parse %s (%s), installing an empty list" % (src, exc))
        open(dst, "w", encoding="utf-8").close()
        return 0
    groups = data.get("rules") if isinstance(data, dict) else None
    if not isinstance(groups, list):
        print("customsite: unexpected structure, installing an empty list")
        open(dst, "w", encoding="utf-8").close()
        return 0
    lines = []
    for group in groups:
        if not isinstance(group, dict):
            continue
        for kind in KINDS:
            for value in group.get(kind) or []:
                value = str(value).strip()
                if not value or value.startswith("#"):
                    continue
                lines.append("%s=%s" % (kind, value))
    with open(dst, "w", encoding="utf-8") as fh:
        if lines:
            fh.write("\n".join(lines) + "\n")
    counts = {k: sum(1 for line in lines if line.startswith(k + "=")) for k in KINDS}
    print("customsite rules: %s total %d" % (counts, len(lines)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1], sys.argv[2]))
