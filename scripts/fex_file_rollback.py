#!/usr/bin/env python3
"""Rollback ordinary files in an isolated research workspace, never installed or signed apps."""
import argparse
from contextlib import contextmanager
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile
import stat
import threading

FILES = ("xtajit64.dll", "xtajit.dll")
LOCK_NAME = ".gamebridge-rollback.lock"
_registry_lock = threading.Lock()
_held_roots = set()


class ConcurrentWriterError(RuntimeError):
    """Another cooperating operation holds the research fixture lock."""



def digest(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected regular file")
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(chunk)
    return checksum.hexdigest()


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
    """Caller must stop the engine and exclude writers that ignore the shared lock."""
    def __init__(self, root):
        self.root = Path(root).resolve(strict=True)
        self.backup = self.root / ".rollback"
        self._validate_root()

    def _validate_root(self):
        marker = self.root / ".gamebridge-research-fixture"
        if marker.is_symlink() or not marker.is_file():
            raise ValueError("isolated research fixture required")

    @contextmanager
    def _exclusive_lock(self):
        self._validate_root()
        with _registry_lock:
            if self.root in _held_roots:
                raise ConcurrentWriterError("concurrent writer: research fixture locked")
            _held_roots.add(self.root)
        try:
            lock = self.root / LOCK_NAME
            try:
                before = lock.lstat()
            except FileNotFoundError:
                before = None
            if before is not None and (not stat.S_ISREG(before.st_mode) or before.st_nlink != 1):
                raise ValueError("unsafe lock file")
            # Fail closed on platforms without O_NOFOLLOW rather than follow a raced link.
            if not hasattr(os, "O_NOFOLLOW"):
                raise RuntimeError("safe research lock requires O_NOFOLLOW")
            flags = os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
            flags |= getattr(os, "O_CLOEXEC", 0)
            try:
                descriptor = os.open(lock, flags, 0o600)
            except OSError as error:
                if error.errno == errno.ELOOP:
                    raise ValueError("unsafe lock file") from error
                raise
            try:
                info = os.fstat(descriptor)
                current = lock.lstat()
                if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                        or not stat.S_ISREG(current.st_mode) or current.st_nlink != 1
                        or (info.st_dev, info.st_ino) != (current.st_dev, current.st_ino)):
                    raise ValueError("unsafe lock file")
                try:
                    fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except OSError as error:
                    if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN):
                        raise ConcurrentWriterError("concurrent writer: research fixture locked") from error
                    raise
                try:
                    self._validate_root()
                    yield
                finally:
                    fcntl.flock(descriptor, fcntl.LOCK_UN)
            finally:
                os.close(descriptor)
        finally:
            with _registry_lock:
                _held_roots.remove(self.root)

    def prepare(self):
        with self._exclusive_lock():
            return self._prepare_locked()

    def _prepare_locked(self):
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
        with self._exclusive_lock():
            return self._restore_locked()

    def _restore_locked(self):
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


    def verify(self):
        with self._exclusive_lock():
            journal = self.backup / "journal.json"
            if self.backup.is_symlink() or journal.is_symlink():
                raise ValueError("linked journal")
            record = json.loads(journal.read_text())
            if set(record) != set(FILES):
                raise ValueError("invalid journal")
            for name in FILES:
                if digest(self.backup / name) != record[name]:
                    raise ValueError("corrupt backup")
                if digest(self.root / name) != record[name]:
                    raise ValueError("baseline mismatch")
            return record


def main():
    """Host-only bridge for an isolated research coordinator; never run inside iOS."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("prepare", "restore", "verify"))
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    rollback = Rollback(args.root)
    record = getattr(rollback, args.operation)()
    print(json.dumps(record, sort_keys=True))


if __name__ == "__main__":
    main()
