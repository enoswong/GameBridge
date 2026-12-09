#!/usr/bin/env python3
"""Pinned iOS FEX UnixLib ABI contract; SQLite remains a metadata-only research model."""
import re
import sqlite3
from fex_cache_research import identity

REVISION = "1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a"
# Source/Windows/UnixLib/FEXUnixLib.h and FEXUnixLib.cpp at REVISION.
# None means no parameter structure, not a zero-byte structure.
ABI_CALLS = (
    ("SetHardwareTSOControl", 1),
    ("SetKernelUnalignedAtomicControl", 8),
    ("Madvise", 24),
    ("SetVMAName", 24),
    ("GetSHMStatsVMA", 16),
    ("DeleteSHMStatsFile", None),
)
STRUCTS = (
    "FEXUnixLib_SetHardwareTSOControlArgs",
    "FEXUnixLib_SetKernelUnalignedAtomicControl",
    "FEXUnixLib_Madvise",
    "FEXUnixLib_SetVMAName",
    "FEXUnixLib_GetSHMStatsVMA",
)


def validate_abi(client, server):
    """Both sides must match the fixed contract, not merely each other."""
    for side in (client, server):
        if not isinstance(side, (list, tuple)) or len(side) != len(ABI_CALLS):
            raise ValueError("UnixLib ABI length mismatch")
        for entry, expected in zip(side, ABI_CALLS):
            if (not isinstance(entry, (list, tuple)) or len(entry) != 2
                    or tuple(entry) != expected or type(entry[1]) is not type(expected[1])):
                raise ValueError("UnixLib ABI name, order or size mismatch")
    return True


def parse_source(header, implementation):
    """Strict parser for the pinned declarations; unexpected syntax fails closed."""
    def clean(text):
        return re.sub(r"/\*.*?\*/|//[^\n]*", "", text, flags=re.S)

    def members(text, pattern):
        matches = re.findall(pattern, clean(text), re.S)
        if len(matches) != 1:
            raise ValueError("missing or ambiguous ABI declaration")
        body = matches[0].strip().removesuffix(",")
        result = [part.strip() for part in body.split(",")]
        if not all(re.fullmatch(r"[A-Za-z_]\w*", part) for part in result):
            raise ValueError("unexpected ABI member syntax")
        return result

    names = members(header, r"enum\s+class\s+FEXUnixLibFunctions\s*:\s*uint32_t\s*\{([^{}]*)\}\s*;")
    handlers = members(implementation, r"__wine_unix_call_funcs\s*\[\s*\]\s*=\s*\{([^{}]*)\}\s*;")
    expected = [name for name, _ in ABI_CALLS]
    if names != expected + ["MAX"] or handlers != ["FEXUnixLib_" + n + "Handler" for n in expected]:
        raise ValueError("enum/dispatch mismatch")
    sizes = []
    for structure in STRUCTS:
        matches = re.findall(r"static_assert\s*\(\s*sizeof\s*\(\s*" + structure
                             + r"\s*\)\s*==\s*(\d+)\s*\)\s*;", clean(header))
        if len(matches) != 1:
            raise ValueError("missing or ambiguous structure size: " + structure)
        sizes.append(int(matches[0]))
    if re.search(r"\bstruct\s+FEXUnixLib_DeleteSHMStatsFile\w*\b", clean(header)):
        raise ValueError("unexpected DeleteSHMStatsFile structure")
    compact = re.sub(r"\s+", "", clean(implementation))
    if "static_assert(sizeof(__wine_unix_call_funcs)/sizeof(__wine_unix_call_funcs[0])==ToUnderlying(FEXUnixLibFunctions::MAX));" not in compact:
        raise ValueError("missing dispatch count assertion")
    result = list(zip(names[:-1], sizes + [None]))
    validate_abi(result, ABI_CALLS)
    return result


def metadata_roundtrip(record, changed):
    """In-memory database only; stores identities, never native code or persistent files."""
    with sqlite3.connect(":memory:") as db:
        db.execute("CREATE TABLE identities (key TEXT PRIMARY KEY NOT NULL)")
        db.execute("INSERT INTO identities VALUES (?)", (identity(record),))
        return db.execute("SELECT 1 FROM identities WHERE key = ?", (identity(changed),)).fetchone() is not None
