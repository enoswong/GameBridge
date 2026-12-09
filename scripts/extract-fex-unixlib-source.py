#!/usr/bin/env python3
"""Collect actual pinned UnixLib source as evidence; no inferred dispatch slots or cache activation."""
import hashlib
import json
import pathlib
import subprocess
import sys

REVISION = "1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a"


def extract(root):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(root), *args])
    git("cat-file", "-e", REVISION + "^{commit}")
    paths = git("ls-tree", "-r", "--name-only", REVISION).decode().splitlines()
    selected = [p for p in paths if p.startswith("Source/Windows/") and
                ("unixlib" in p.lower() or p.endswith("/Module.cpp"))]
    if not selected:
        raise ValueError("missing Windows UnixLib sources")
    records = []
    for path in selected:
        data = git("show", REVISION + ":" + path)
        lines = data.decode("utf-8").splitlines()
        hits = [{"line": i + 1, "text": line} for i, line in enumerate(lines)
                if any(token in line.lower() for token in
                       ("unixlib", "unix_call", "mapfile", "getpid", "dispatch", "enum", "static_assert"))]
        records.append({"path": path, "sha256": hashlib.sha256(data).hexdigest(), "lines": hits})
    return {"revision": REVISION, "sources": records, "slot_numbers_inferred": False,
            "persistent_cache_enabled": False}


if __name__ == "__main__":
    print(json.dumps(extract(pathlib.Path(sys.argv[1])), indent=2))
