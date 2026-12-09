#!/usr/bin/env python3
"""Compare four build manifests offline. Hashes are identity checks, not proof of behavior."""
import argparse
import json
import re

VARIANTS = {"baseline": (0, 0), "protect": (1, 0), "guard": (0, 1), "both": (1, 1)}
HASH = re.compile(r"[0-9a-f]{64}")
FIELDS = ("ipa", "xtajit64", "xtajit", "protect_header", "guard_header")


def verify(records):
    if len(records) != 4 or {r.get("variant") for r in records} != set(VARIANTS):
        raise ValueError("exactly one record for each variant required")
    by_variant = {r["variant"]: r for r in records}
    for r in records:
        if not all(HASH.fullmatch(str(r.get(k, ""))) for k in FIELDS):
            raise ValueError("missing digest")
        if not re.fullmatch(r"[0-9a-f]{40}", str(r.get("source_sha", ""))):
            raise ValueError("missing source revision")
        if r.get("fex_revision") != "1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a":
            raise ValueError("unexpected FEX revision")
        if r.get("toolchain") != "Xcode 27.1 / iPhoneOS 27.1 / arm64":
            raise ValueError("unexpected toolchain")
    if len({r["source_sha"] for r in records}) != 1:
        raise ValueError("mixed source revisions")
    for column, key in enumerate(("protect_header", "guard_header")):
        groups = [{by_variant[v][key] for v, flags in VARIANTS.items() if flags[column] == flag}
                  for flag in (0, 1)]
        if any(len(g) != 1 for g in groups) or groups[0] == groups[1]:
            raise ValueError("header variant mismatch: " + key)
    for key in ("ipa", "xtajit64", "xtajit"):
        if len({r[key] for r in records}) != 4:
            raise ValueError("duplicate output identity requires investigation: " + key)
    return {"status": "DISTINCT_IDENTITIES", "device_verified": False}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest")
    args = parser.parse_args()
    with open(args.manifest, encoding="utf-8") as stream:
        print(json.dumps(verify(json.load(stream)), indent=2))
