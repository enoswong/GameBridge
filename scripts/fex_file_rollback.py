#!/usr/bin/env python3
"""Rollback ordinary files in an isolated research workspace, never installed or signed apps."""
import argparse
from contextlib import contextmanager
import ctypes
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
import sys
import uuid

FILES = ("xtajit64.dll", "xtajit.dll")
LOCK_NAME = ".gamebridge-rollback.lock"
PREPARE_PREFIX = ".gamebridge-rollback-prepare-"
WRITE_PREFIX = ".gamebridge-rollback-write-"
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


def atomic_copy(source, target, *, staged=False, sync_parent=False):
    if staged:
        # Recognizable exclusive temporary name for interrupted rollback writes.
        name = target.parent / (WRITE_PREFIX + str(uuid.uuid4()) + ".tmp")
        fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    else:
        fd, name = tempfile.mkstemp(dir=target.parent)
    try:
        with os.fdopen(fd, "wb") as out, source.open("rb") as inp:
            shutil.copyfileobj(inp, out)
            out.flush()
            os.fsync(out.fileno())
        shutil.copymode(source, name)
        os.replace(name, target)
        if sync_parent:
            directory = _open_directory(target.parent)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def _matches_uuid(name, prefix, suffix=""):
    if not name.startswith(prefix) or not name.endswith(suffix):
        return False
    token = name[len(prefix):len(name) - len(suffix)]
    try:
        return len(token) == 36 and str(uuid.UUID(token)) == token.lower()
    except ValueError:
        return False


def _open_directory(path, dir_fd=None):
    return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dir_fd)


def _rename_exclusive(parent, source, target):
    """Never fall back to replacement rename on an unsupported platform."""
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        function = getattr(libc, "renameatx_np", None)
        flags = 0x00000004  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        function = getattr(libc, "renameat2", None)
        flags = 1  # RENAME_NOREPLACE
    else:
        function = None
    if function is None:
        raise OSError(errno.ENOTSUP, "exclusive directory rename unavailable")
    function.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                         ctypes.c_char_p, ctypes.c_uint]
    function.restype = ctypes.c_int
    if function(parent, os.fsencode(source), parent, os.fsencode(target), flags) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), target)


def _bounded_entries(directory, budget):
    names = []
    with os.scandir(directory) as entries:
        while budget[0] > 0:
            budget[0] -= 1
            entry = next(entries, None)
            if entry is None:
                return names, True
            names.append(entry.name)
    return names, False


def _same_directory(parent, name, directory):
    try:
        current = os.stat(name, dir_fd=parent, follow_symlinks=False)
        opened = os.fstat(directory)
        return (stat.S_ISDIR(current.st_mode)
                and (current.st_dev, current.st_ino) == (opened.st_dev, opened.st_ino))
    except FileNotFoundError:
        return False


def _ordinary_entry(directory, name):
    info = os.stat(name, dir_fd=directory, follow_symlinks=False)
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1


def _validate_dll_sources(directory):
    # Caller holds the fixture lock. Validate both sources before publication or cleanup.
    for name in FILES:
        if not _ordinary_entry(directory, name):
            raise ValueError("expected regular file with a single hard link: " + name)


def _validate_backup_dlls(backup):
    directory = _open_directory(backup)
    try:
        _validate_dll_sources(directory)
    finally:
        os.close(directory)


def _remove_stage(parent, name, budget, owned=None):
    if not _matches_uuid(name, PREPARE_PREFIX):
        return
    try:
        directory = _open_directory(name, dir_fd=parent)
    except OSError:
        return
    try:
        if owned is not None and not _same_directory(parent, name, owned):
            return
        names, complete = _bounded_entries(directory, budget)
        if not complete:
            return
        # Inspect all entries before unlinking any; unknown content preserves the stage.
        for entry in names:
            if not (entry in (*FILES, "journal.json")
                    or _matches_uuid(entry, WRITE_PREFIX, ".tmp")):
                return
            if not _ordinary_entry(directory, entry):
                return
        if not _same_directory(parent, name, directory):
            return
        for entry in names:
            os.unlink(entry, dir_fd=directory)
        os.fsync(directory)
        os.rmdir(name, dir_fd=parent)
        os.fsync(parent)
    finally:
        os.close(directory)


def _clean_old_stages(parent):
    # One shared budget across the root and all candidate stage directories.
    budget = [4096]
    names, _ = _bounded_entries(parent, budget)
    processed = 0
    for name in names:
        if processed >= 128 or budget[0] <= 0:
            break
        if _matches_uuid(name, PREPARE_PREFIX):
            processed += 1
            _remove_stage(parent, name, budget)


def _clean_write_temporaries(directory):
    # Each directory gets its own bounded scan and removal budget.
    names, _ = _bounded_entries(directory, [4096])
    removed = 0
    for name in names:
        if removed >= 128:
            break
        if _matches_uuid(name, WRITE_PREFIX, ".tmp") and _ordinary_entry(directory, name):
            os.unlink(name, dir_fd=directory)
            removed += 1
    if removed:
        os.fsync(directory)


def _clean_prepare_temporaries(parent):
    # Caller holds the fixture lock. A missing or non-directory backup is not opened.
    _clean_write_temporaries(parent)
    try:
        info = os.stat(".rollback", dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        return
    if not stat.S_ISDIR(info.st_mode):
        return
    backup = _open_directory(".rollback", dir_fd=parent)
    try:
        _clean_write_temporaries(backup)
    finally:
        os.close(backup)


def _clean_restore_temporaries(root):
    parent = _open_directory(root)
    try:
        # Open the real backup directory before deleting anything; never follow a link.
        backup = _open_directory(".rollback", dir_fd=parent)
        try:
            _clean_write_temporaries(parent)
            _clean_write_temporaries(backup)
        finally:
            os.close(backup)
    finally:
        os.close(parent)


def _read_backup_journal(backup):
    # Caller holds the fixture lock. Never open a non-regular journal (including FIFOs).
    if backup.is_symlink():
        raise ValueError("linked journal")
    journal = backup / "journal.json"
    info = journal.lstat()
    if stat.S_ISLNK(info.st_mode):
        raise ValueError("linked journal")
    if not stat.S_ISREG(info.st_mode):
        raise ValueError("expected regular journal")
    return json.loads(journal.read_text())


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
        parent = _open_directory(self.root)
        try:
            _clean_prepare_temporaries(parent)
            _clean_old_stages(parent)
            try:
                os.stat(".rollback", dir_fd=parent, follow_symlinks=False)
            except FileNotFoundError:
                pass
            else:
                raise FileExistsError(errno.EEXIST, "backup already exists", str(self.backup))
            _validate_dll_sources(parent)
            name = PREPARE_PREFIX + str(uuid.uuid4())
            os.mkdir(name, mode=0o700, dir_fd=parent)
            directory = _open_directory(name, dir_fd=parent)
            published = False
            try:
                record = self._write_staged_backup(self.root / name)
                names, complete = _bounded_entries(directory, [4096])
                if (not complete or set(names) != set((*FILES, "journal.json"))
                        or not all(_ordinary_entry(directory, entry) for entry in names)
                        or not _same_directory(parent, name, directory)):
                    raise ValueError("unsafe staging directory")
                os.fsync(directory)
                _rename_exclusive(parent, name, ".rollback")
                published = True
                os.fsync(parent)
                return record
            finally:
                try:
                    if not published:
                        _remove_stage(parent, name, [4096], owned=directory)
                finally:
                    os.close(directory)
        finally:
            os.close(parent)

    def _write_staged_backup(self, stage):
        record = {}
        for name in FILES:
            source = self.root / name
            expected = digest(source)
            atomic_copy(source, stage / name, staged=True)
            if digest(stage / name) != expected:
                raise ValueError("backup mismatch")
            record[name] = expected
        journal = stage / "journal.json"
        with journal.open("x") as stream:
            json.dump(record, stream, sort_keys=True)
            stream.flush()
            os.fsync(stream.fileno())
        if json.loads(journal.read_text()) != record:
            raise ValueError("journal mismatch")
        return record

    def restore(self):
        with self._exclusive_lock():
            return self._restore_locked()

    def _restore_locked(self):
        record = _read_backup_journal(self.backup)
        if set(record) != set(FILES):
            raise ValueError("invalid journal")
        _validate_backup_dlls(self.backup)
        for name in FILES:
            if digest(self.backup / name) != record[name]:
                raise ValueError("corrupt backup")
        # Validate every destination before cleanup or the first replacement.
        for name in FILES:
            try:
                info = (self.root / name).lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISLNK(info.st_mode):
                raise ValueError("linked destination")
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("expected regular destination: " + name)
        _clean_restore_temporaries(self.root)
        for name in FILES:
            atomic_copy(self.backup / name, self.root / name, staged=True, sync_parent=True)
        if any(digest(self.root / name) != record[name] for name in FILES):
            raise ValueError("restore mismatch")
        # Retain journal and backups for audit; repeated restore is safe.
        return record


    def verify(self):
        with self._exclusive_lock():
            record = _read_backup_journal(self.backup)
            if set(record) != set(FILES):
                raise ValueError("invalid journal")
            _validate_backup_dlls(self.backup)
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
