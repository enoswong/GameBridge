#!/usr/bin/env python3
"""Disabled-cache research model: identity and bounded read-only mapping, never executable."""
import hashlib
import json
import mmap
import os
import stat

FIELDS = ("schema", "fex", "wine", "unixlib_abi", "architecture", "cpu_features",
          "config", "guest_sha256", "relocation_format", "os_build")


def identity(record):
    if set(record) != set(FIELDS):
        raise ValueError("incomplete cache identity")
    if any(not isinstance(record[k], str) or not record[k] or len(record[k]) > 4096 for k in FIELDS):
        raise ValueError("invalid cache identity")
    return hashlib.sha256(json.dumps(record, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def read_fixture(path, offset, length):
    """Owned immutable test fixture only; no concurrent writers or native MapFile ABI."""
    if type(offset) is not int or type(length) is not int or offset < 0 or not 0 < length <= 1048576:
        raise ValueError("invalid bounds")
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or offset > info.st_size or length > info.st_size - offset:
            raise ValueError("outside regular file")
        aligned = offset - offset % mmap.ALLOCATIONGRANULARITY
        delta = offset - aligned
        with mmap.mmap(fd, delta + length, access=mmap.ACCESS_READ, offset=aligned) as region:
            return bytes(region[delta:delta + length])
    finally:
        os.close(fd)


PERSISTENT_CACHE_ENABLED = False
