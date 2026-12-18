#!/usr/bin/env python3
"""Regression tests for the BusyBox-awk dual-stack CIDR normalizer/compactor."""

from pathlib import Path
import shutil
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


AWK = ["busybox", "awk"] if _busybox_awk_has_math() else ["awk"]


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
    records.sort(key=lambda line: (line.split("|", 2)[1], int(line.split("|", 2)[0])))  # merger V2: sortkey first
    compacted = run_awk(family, "compact", "\n".join(records) + "\n")
    assert compacted.returncode == 0, compacted.stderr
    return compacted.stdout.splitlines()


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
    check_invalid(4, ["010.0.0.0/8"])
    check_invalid(4, ["2001:db8::/32"])
    check_invalid(6, ["2001:db8::/129"])
    check_invalid(6, ["2001:db8:::1/64"])
    check_invalid(6, ["2001:db8:1:/48"])
    check_invalid(6, ["192.0.2.0/24"])

    # Static checks for the two-source update contract. Real network fetches are
    # intentionally left to the router's scheduled updater, not unit tests.
    updater = UPDATER.read_text(encoding="utf-8")
    assert "IPCIDR-CHINA" in updater and "ruleset.skk.moe/List/ip/" in updater
    assert "advertised<minimum || count!=advertised" in updater
    assert 'target="$RESOURCES_DIR/china_ip$family.txt"' in updater
    assert 'mv -f "$stage" "$target"' in updater
    assert 'homeproxy-cn-ip-merge.awk' in updater
    result = subprocess.run(["sh", "-n", str(UPDATER)], check=False)
    assert result.returncode == 0, "shell syntax check failed"

    print(
        f"PASS {AWK!r}: IPv4/IPv6 canonicalisation, duplicate removal, "
        "containment removal, family/prefix validation, source-count guard, "
        "and atomic-updater syntax"
    )


if __name__ == "__main__":
    main()
