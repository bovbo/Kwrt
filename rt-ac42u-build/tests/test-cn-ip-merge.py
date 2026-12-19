#!/usr/bin/env python3
"""Regression tests for the BusyBox-awk dual-stack CIDR normalizer/compactor."""

from pathlib import Path
import shutil
import ipaddress
import random
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "rt-ac42u-build/custom/homeproxy-cn-ip-merge.awk"
UPDATER = ROOT / "rt-ac42u-build/custom/homeproxy-cn-ip-update.sh"

def _busybox_awk_has_math() -> bool:
    # Router BusyBox (OpenWrt/Kwrt) is built with FEATURE_AWK_LIBM; some host
    # builds are not, and would fail on the helper's ``2^n`` for unrelated reasons.
    if not shutil.which("busybox"):
        return False
    probe = subprocess.run(["busybox", "awk", "BEGIN { print 2^3 }"], text=True, capture_output=True)
    return probe.returncode == 0 and probe.stdout.strip() == "8"


AWK = (__import__("shlex").split(__import__("os").environ["HP_TEST_AWK"]) if __import__("os").environ.get("HP_TEST_AWK")
       else ["busybox", "awk"] if _busybox_awk_has_math() else ["awk"])


def run_awk(family: int, mode: str, data: str):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", delete=False) as handle:
        handle.write(data)
        name = handle.name
    try:
        return subprocess.run(
            AWK + ["-v", f"family={family}", "-v", f"mode={mode}", "-f", str(HELPER), name],
            text=True,
            capture_output=True,
            check=False,
        )
    finally:
        Path(name).unlink(missing_ok=True)


def merge(family: int, cidrs: list[str]):
    normalized = run_awk(family, "normalize", "\n".join(cidrs) + "\n")
    assert normalized.returncode == 0, normalized.stderr
    records = normalized.stdout.splitlines()
    records.sort()  # merger V3: plain whole-line (bytewise) sort, as BusyBox `sort` does
    compacted = run_awk(family, "compact", "\n".join(records) + "\n")
    assert compacted.returncode == 0, compacted.stderr
    return compacted.stdout.splitlines()


def reference(cidrs):
    nets = sorted({ipaddress.ip_network(c, strict=False) for c in cidrs},
                  key=lambda n: (int(n.network_address), n.prefixlen))
    kept, maxend = [], -1
    for n in nets:
        end = int(n.broadcast_address)
        if end <= maxend:
            continue
        kept.append(n); maxend = end
    return kept


def check_random(family: int, count: int, seed: int):
    rnd = random.Random(seed)
    cidrs = []
    for _ in range(count):
        if family == 4:
            p = rnd.choice([14] + [18, 19, 20, 21, 22, 23] * 3 + [24] * 12 + [32] * 2)
            a = rnd.getrandbits(32) & ~((1 << 8) - 1 if rnd.random() < .5 else 0)
            # cluster into a few /8s so containment really happens
            a = (rnd.choice([1, 36, 58, 101, 112, 183, 223]) << 24) | (a & 0xFFFFFF)
            cidrs.append(f"{ipaddress.IPv4Address(a)}/{p}")
        else:
            p = rnd.choice([22] + [28, 29, 30, 31, 32] * 3 + [36, 40, 44, 48] * 3 + [64, 128])
            a = (rnd.choice([0x240e, 0x2408, 0x2409, 0x2400]) << 112) | (rnd.getrandbits(8) << 104) | rnd.getrandbits(104)
            cidrs.append(f"{ipaddress.IPv6Address(a)}/{p}")
    got = [ipaddress.ip_network(x) for x in merge(family, cidrs)]
    want = reference(cidrs)
    assert sorted(got, key=lambda n: (int(n.network_address), n.prefixlen)) == want, (family, len(got), len(want))
    # no output overlaps (nft interval sets without auto-merge reject overlaps)
    for x, y in zip(want, want[1:]):
        assert int(x.broadcast_address) < int(y.network_address)
    return len(want)


def check_unsorted_fails(family: int, cidrs: list[str]):
    normalized = run_awk(family, "normalize", "\n".join(cidrs) + "\n")
    assert normalized.returncode == 0, normalized.stderr
    records = sorted(normalized.stdout.splitlines(), reverse=True)
    compacted = run_awk(family, "compact", "\n".join(records) + "\n")
    assert compacted.returncode != 0 and "unsorted" in compacted.stderr, compacted


def check_invalid(family: int, cidrs: list[str]):
    result = run_awk(family, "normalize", "\n".join(cidrs) + "\n")
    assert result.returncode != 0, (family, cidrs, result.stdout)


def main():
    assert HELPER.is_file(), f"missing {HELPER}"
    assert UPDATER.is_file(), f"missing {UPDATER}"

    ipv4 = merge(4, [
        "10.1.0.1/16",       # canonicalizes to 10.1.0.0/16
        "10.0.0.0/8",        # contains both following 10/16 entries
        "10.2.0.0/16",
        "192.0.2.128/25",    # contained by the /24 below
        "192.0.2.0/24",
        "192.0.2.0/24",      # duplicate
        "198.51.100.1/24",   # host bits are cleared
        "203.0.113.0/24",
    ])
    assert ipv4 == [
        "10.0.0.0/8",
        "192.0.2.0/24",
        "198.51.100.0/24",
        "203.0.113.0/24",
    ], ipv4

    ipv6 = merge(6, [
        "2001:db8:1::/48",
        "2001:db8::/32",       # contains the /48 above
        "240e:1::/32",
        "240e::/16",           # contains the 240e:1::/32
        "240e:abc::/48",
        "2001:0db8:0002::/48", # canonicalizes and is contained by /32
        "2a00:1::/48",
        "2a00:1::/48",         # duplicate
    ])
    assert ipv6 == [  # merger V2: sortkey-first order
        "2001:db8:0:0:0:0:0:0/32",
        "240e:0:0:0:0:0:0:0/16",
        "2a00:1:0:0:0:0:0:0/48",
    ], ipv6

    check_invalid(4, ["256.1.1.0/24"])
    check_invalid(4, ["192.0.2.0/33"])
    check_invalid(4, ["0.0.0.0/0"])
    check_invalid(4, ["010.0.0.0/8"])
    check_invalid(4, ["2001:db8::/32"])
    check_invalid(6, ["2001:db8::/129"])
    check_invalid(6, ["::/0"])
    check_invalid(6, ["2001:db8:::1/64"])
    check_invalid(6, ["2001:db8:1:/48"])
    check_invalid(6, ["192.0.2.0/24"])

    assert merge(4, ["1.2.3.4/7"]) == ["0.0.0.0/7"]
    assert merge(6, ["2a01::1/15"]) == ["2a00:0:0:0:0:0:0:0/15"]

    n4 = check_random(4, 4000, 1218)
    n6 = check_random(6, 1500, 1219)
    check_unsorted_fails(4, ["1.0.0.0/8", "2.0.0.0/8", "1.2.0.0/16"])
    check_unsorted_fails(6, ["240e::/16", "2408::/16"])

    # Static checks for the two-source update contract. Real network fetches are
    # intentionally left to the router's scheduled updater, not unit tests.
    updater = UPDATER.read_text(encoding="utf-8")
    assert "IPCIDR-CHINA" in updater and "ruleset.skk.moe/List/ip/" in updater
    assert "advertised<minimum || count!=advertised" in updater
    assert 'target="$RESOURCES_DIR/china_ip$family.txt"' in updater
    assert 'mv -f "$stage" "$target"' in updater
    assert 'homeproxy-cn-ip-merge.awk' in updater
    # Router BusyBox: sort has no -t/-k (no FEATURE_SORT_BIG) and there is no comm.
    code = "\n".join(l for l in updater.splitlines() if not l.lstrip().startswith("#"))
    assert not re.search(r"\bsort\b[^\n|]*\s-[tk]", code), "updater uses sort -t/-k"
    assert not re.search(r"\bcomm\b\s+-", code), "updater uses comm"
    result = subprocess.run(["sh", "-n", str(UPDATER)], check=False)
    assert result.returncode == 0, "shell syntax check failed"

    print(
        f"PASS {AWK!r}: IPv4/IPv6 canonicalisation, duplicate removal, "
        "containment removal, family/prefix validation, source-count guard, "
        f"and atomic-updater syntax; random vs ipaddress ok (v4 {n4}, v6 {n6} kept); unsorted input fails closed"
    )


if __name__ == "__main__":
    main()
