#!/usr/bin/env python3
"""Synthetic structural fixtures only; no actual IPA or guest is executed."""
import importlib.util
import hashlib
import pathlib
import plistlib
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile

script = pathlib.Path(__file__).with_name("verify-mobile-research-ipa.py")
spec = importlib.util.spec_from_file_location("verifier", script)
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


def pe(machine):
    header = bytearray(64)
    header[:2] = b"MZ"
    struct.pack_into("<I", header, 60, 64)
    return header + b"PE\0\0" + struct.pack("<H", machine)


def entries():
    root = verifier.ROOT
    bundle = verifier.BUNDLE
    mach = struct.pack("<8I", 0xfeedfacf, 0x0100000c, 0, 2, 0, 0, 0, 0)
    files = {
        root + "Info.plist": plistlib.dumps({
            "CFBundleIdentifier": bundle, "UIDeviceFamily": [1, 2],
            "CFBundleDisplayName": "GameBridge Research", "CFBundleExecutable": "Madeira",
            "CFBundleURLTypes": [{"CFBundleURLSchemes": ["gamebridge-research"]}]
        }),
        root + "Madeira": mach,
        root + "arm64ec-windows/xtajit64.dll": pe(0xa641),
        root + "aarch64-windows/xtajit.dll": pe(0xaa64),
        root + "i386-windows/ntdll.dll": pe(0x14c),
        root + "prefix-template.tar.gz": b"synthetic",
        root + "gamebridge-probes/GameBridge-native-smoke-x64.exe": pe(0x8664),
        **{root + name: name.encode("ascii") for name in verifier.LANGUAGE_BLOBS}
    }
    for name in ("JITHelper", "MemoryHost"):
        folder = root + "PlugIns/Madeira" + name + ".appex/"
        files[folder + "Info.plist"] = plistlib.dumps({
            "CFBundleIdentifier": bundle + "." + name, "CFBundleExecutable": name
        })
        files[folder + name] = mach
    return files


class StructuralTests(unittest.TestCase):
    def check_files(self, files):
        with tempfile.TemporaryDirectory() as folder:
            path = pathlib.Path(folder) / "fixture.ipa"
            with zipfile.ZipFile(path, "w") as archive:
                for name, data in files.items():
                    archive.writestr(name, data)
            # Synthetic language fixtures, not assertions about the actual upstream blobs.
            expected = {name: hashlib.sha1(
                b"blob " + str(len(name)).encode("ascii") + b"\0" + name.encode("ascii")
            ).hexdigest() for name in verifier.LANGUAGE_BLOBS}
            with patch.object(verifier, "LANGUAGE_BLOBS", expected):
                verifier.verify(path)

    def test_valid_structure(self):
        self.check_files(entries())

    def test_missing_language_resources(self):
        for resource in verifier.LANGUAGE_BLOBS:
            with self.subTest(resource=resource):
                files = entries()
                del files[verifier.ROOT + resource]
                with self.assertRaisesRegex(ValueError, "missing language resource"):
                    self.check_files(files)

    def test_changed_language_resource(self):
        files = entries()
        files[verifier.ROOT + "fonts-ja/NotoSansCJKhk-Regular.otf"] = b"wrong"
        with self.assertRaisesRegex(ValueError, "language resource digest"):
            self.check_files(files)

    def test_wrong_probe_architecture(self):
        files = entries()
        files[verifier.ROOT + "gamebridge-probes/GameBridge-native-smoke-x64.exe"] = pe(0x14c)
        with self.assertRaisesRegex(ValueError, "native probe architecture"):
            self.check_files(files)

    def test_missing_probe(self):
        files = entries()
        del files[verifier.ROOT + "gamebridge-probes/GameBridge-native-smoke-x64.exe"]
        with self.assertRaisesRegex(ValueError, "missing native probe"):
            self.check_files(files)

    def test_missing_jit_helper(self):
        files = entries()
        del files[verifier.ROOT + "PlugIns/MadeiraJITHelper.appex/Info.plist"]
        with self.assertRaises(KeyError):
            self.check_files(files)

    def test_missing_wow64_translation_module(self):
        files = entries()
        del files[verifier.ROOT + "aarch64-windows/xtajit.dll"]
        with self.assertRaisesRegex(ValueError, "missing WoW64"):
            self.check_files(files)

    def test_wrong_wow64_translation_module(self):
        files = entries()
        files[verifier.ROOT + "aarch64-windows/xtajit.dll"] = pe(0x8664)
        with self.assertRaisesRegex(ValueError, "incorrect WoW64"):
            self.check_files(files)

    def test_wrong_x86_architecture(self):
        files = entries()
        files[verifier.ROOT + "i386-windows/ntdll.dll"] = pe(0x8664)
        with self.assertRaisesRegex(ValueError, "missing x86"):
            self.check_files(files)

    def test_truncated_executable(self):
        files = entries()
        files[verifier.ROOT + "Madeira"] = struct.pack("<II", 0xfeedfacf, 0x0100000c)
        with self.assertRaisesRegex(ValueError, "truncated"):
            self.check_files(files)

    def test_extension_identifier_must_match(self):
        files = entries()
        key = verifier.ROOT + "PlugIns/MadeiraMemoryHost.appex/Info.plist"
        info = plistlib.loads(files[key])
        info["CFBundleIdentifier"] = "com.willfaust.madeora.MemoryHost"
        files[key] = plistlib.dumps(info)
        with self.assertRaisesRegex(ValueError, "extension identity"):
            self.check_files(files)


if __name__ == "__main__":
    unittest.main()
