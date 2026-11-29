#!/usr/bin/env python3
"""Verify actual COFF builds and imports; never execute Windows guests on the host."""
import pathlib
import struct
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


def imports(data):
    pe = struct.unpack_from("<I", data, 60)[0]
    count = struct.unpack_from("<H", data, pe + 6)[0]
    size = struct.unpack_from("<H", data, pe + 20)[0]
    opt = pe + 24
    magic = struct.unpack_from("<H", data, opt)[0]
    is64 = magic == 0x20B
    directory = opt + (112 if is64 else 96)
    sections = []
    for index in range(count):
        section = opt + size + 40 * index
        _, va, raw_size, raw = struct.unpack_from("<4I", data, section + 8)
        sections.append((va, raw_size, raw))

    def offset(rva):
        for va, raw_size, raw in sections:
            if va <= rva < va + raw_size:
                return raw + rva - va
        raise ValueError("RVA outside file-backed sections")

    def string(rva):
        start = offset(rva)
        return data[start:data.index(b"\0", start)].decode("ascii")

    descriptor = offset(struct.unpack_from("<I", data, directory + 8)[0])
    result = {}
    width = 8 if is64 else 4
    while True:
        lookup, _, _, dll, first = struct.unpack_from("<5I", data, descriptor)
        if not any((lookup, dll, first)):
            break
        thunk = offset(lookup or first)
        symbols = set()
        while True:
            name = int.from_bytes(data[thunk:thunk+width], "little")
            if not name:
                break
            if name >> (width * 8 - 1):
                raise ValueError("Unexpected ordinal import")
            symbols.add(string(name + 2))
            thunk += width
        result[string(dll).lower()] = symbols
        descriptor += 20
    return result


class ProtectionProbeTests(unittest.TestCase):
    def test_build_and_import_both_architectures(self):
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            for out in (first, second):
                subprocess.run(["bash", str(ROOT / "scripts/build-mobile-cpu-probes.sh"), out], check=True)
            for arch, machine, magic in (("x86", 0x14C, 0x10B), ("x64", 0x8664, 0x20B)):
                with self.subTest(arch=arch):
                    name = f"GameBridge-cpu-protection-{arch}.exe"
                    data = pathlib.Path(first, name).read_bytes()
                    self.assertEqual(data, pathlib.Path(second, name).read_bytes())
                    self.assertEqual(data[:2], b"MZ")
                    pe = struct.unpack_from("<I", data, 60)[0]
                    self.assertEqual(data[pe:pe+4], b"PE\0\0")
                    self.assertEqual(struct.unpack_from("<H", data, pe+4)[0], machine)
                    self.assertEqual(struct.unpack_from("<H", data, pe+24)[0], magic)
                    self.assertEqual(struct.unpack_from("<H", data, pe+24+68)[0], 2)
                    self.assertEqual(imports(data), {
                        "kernel32.dll": {"ExitProcess", "VirtualAlloc", "VirtualFree", "VirtualProtect"},
                        "user32.dll": {"MessageBoxW"},
                    })
                    for label in ("PASS", "FAIL"):
                        self.assertIn(("GameBridge CPU PROTECTION " + label).encode("utf-16le"), data)


if __name__ == "__main__":
    unittest.main()
