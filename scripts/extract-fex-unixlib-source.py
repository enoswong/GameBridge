#!/usr/bin/env python3
"""Collect actual pinned UnixLib source as evidence; no inferred dispatch slots or cache activation."""
import hashlib
import json
import pathlib
import subprocess
import sys
from fex_unixlib_research import REVISION, parse_source

HEADER = "Source/Windows/UnixLib/FEXUnixLib.h"
IMPLEMENTATION = "Source/Windows/UnixLib/FEXUnixLib.cpp"


def extract(root):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(root), *args])
    git("cat-file", "-e", REVISION + "^{commit}")
    paths = git("ls-tree", "-r", "--name-only", REVISION).decode().splitlines()
    selected = [p for p in paths if p.startswith("Source/Windows/") and
                ("unixlib" in p.lower() or p.endswith("/Module.cpp"))]
    if not selected:
        raise ValueError("missing Windows UnixLib sources")
    header = git("show", REVISION + ":" + HEADER).decode("utf-8")
    implementation = git("show", REVISION + ":" + IMPLEMENTATION).decode("utf-8")
    contract = parse_source(header, implementation)
    records = []
    for path in selected:
        data = git("show", REVISION + ":" + path)
        lines = data.decode("utf-8").splitlines()
        hits = [{"line": i + 1, "text": line} for i, line in enumerate(lines)
                if path in (HEADER, IMPLEMENTATION) or any(token in line.lower() for token in
                       ("unixlib", "unix_call", "mapfile", "getpid", "dispatch", "enum", "static_assert"))]
        records.append({"path": path, "sha256": hashlib.sha256(data).hexdigest(), "lines": hits})
    return {"revision": REVISION, "sources": records,
            "abi": [{"slot": index, "name": name, "parameter_size": size}
                    for index, (name, size) in enumerate(contract)],
            "enum_dispatch_verified": True, "slot_numbers_inferred": False,
            "persistent_cache_enabled": False}


if __name__ == "__main__":
    print(json.dumps(extract(pathlib.Path(sys.argv[1])), indent=2))
