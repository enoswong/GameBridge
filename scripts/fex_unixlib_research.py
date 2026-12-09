#!/usr/bin/env python3
"""Offline metadata-only SQLite/ABI fixture; not the upstream FEX database implementation."""
import sqlite3
from fex_cache_research import identity

ABI_CALLS = ("MapFile", "GetPID")


def validate_abi(client, server):
    """Compare ordered call slots and signatures supplied by a future native source audit."""
    if not isinstance(client, list) or client != server:
        raise ValueError("UnixLib ABI mismatch")
    names = [entry[0] for entry in client]
    if len(names) != len(set(names)) or not all(name in names for name in ABI_CALLS):
        raise ValueError("missing or duplicate call")
    if any(len(entry) != 2 or not all(isinstance(v, str) and v for v in entry) for entry in client):
        raise ValueError("invalid call descriptor")
    return True


def metadata_roundtrip(record, changed):
    """In-memory database only; stores identities, never native code or persistent files."""
    with sqlite3.connect(":memory:") as db:
        db.execute("CREATE TABLE identities (key TEXT PRIMARY KEY NOT NULL)")
        db.execute("INSERT INTO identities VALUES (?)", (identity(record),))
        return db.execute("SELECT 1 FROM identities WHERE key = ?", (identity(changed),)).fetchone() is not None
