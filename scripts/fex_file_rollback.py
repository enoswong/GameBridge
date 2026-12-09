#!/usr/bin/env python3
"""Rollback ordinary files in an isolated research workspace, never installed or signed apps."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile

FILES = ("xtajit64.dll", "xtajit.dll")


def digest(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected regular file")
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def atomic_copy(source, target):
    fd, name = tempfile.mkstemp(dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as out, source.open("rb") as inp:
            shutil.copyfileobj(inp, out)
            out.flush()
            os.fsync(out.fileno())
        shutil.copymode(source, name)
        os.replace(name, target)
    finally:
        if os.path.exists(name):
            os.unlink(name)


class Rollback:
    """Caller owns an isolated directory and must ensure no running engine or concurrent writer."""
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        marker = self.root / ".gamebridge-research-fixture"
        if marker.is_symlink() or not marker.is_file():
            raise ValueError("isolated research fixture required")
        self.backup = self.root / ".rollback"

    def prepare(self):
        self.backup.mkdir(mode=0o700)
        record = {}
        for name in FILES:
            source = self.root / name
            expected = digest(source)
            atomic_copy(source, self.backup / name)
            if digest(self.backup / name) != expected:
                raise ValueError("backup mismatch")
            record[name] = expected
        journal = self.backup / "journal.json"
        with journal.open("x") as stream:
            json.dump(record, stream, sort_keys=True)
            stream.flush()
            os.fsync(stream.fileno())
        return record

    def restore(self):
        journal = self.backup / "journal.json"
        if self.backup.is_symlink() or journal.is_symlink():
            raise ValueError("linked journal")
        record = json.loads(journal.read_text())
        if set(record) != set(FILES):
            raise ValueError("invalid journal")
        for name in FILES:
            if digest(self.backup / name) != record[name]:
                raise ValueError("corrupt backup")
            if (self.root / name).is_symlink():
                raise ValueError("linked destination")
        for name in FILES:
            atomic_copy(self.backup / name, self.root / name)
        if any(digest(self.root / name) != record[name] for name in FILES):
            raise ValueError("restore mismatch")
        # Retain journal and backups for audit; repeated restore is safe.
        return record


def main():
    """Host-only bridge for an isolated research coordinator; never run inside iOS."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("prepare", "restore", "verify"))
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    rollback = Rollback(args.root)
    if args.operation == "verify":
        journal = rollback.backup / "journal.json"
        if rollback.backup.is_symlink() or journal.is_symlink():
            raise ValueError("linked journal")
        record = json.loads(journal.read_text())
        if set(record) != set(FILES):
            raise ValueError("invalid journal")
        for name in FILES:
            if digest(rollback.backup / name) != record[name]:
                raise ValueError("corrupt backup")
            if digest(rollback.root / name) != record[name]:
                raise ValueError("baseline mismatch")
    else:
        record = getattr(rollback, args.operation)()
    print(json.dumps(record, sort_keys=True))


if __name__ == "__main__":
    main()
