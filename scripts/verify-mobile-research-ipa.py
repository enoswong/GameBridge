#!/usr/bin/env python3
"""Inspect a locally produced research IPA; no signing or distribution."""
import hashlib
import plistlib
import struct
import sys
import zipfile

BUNDLE = "org.enostudio.gamebridge.research"
ROOT = "Payload/Madeira.app/"
# Exact Git blob identities from prepare-mobile-cjk-fonts.sh.
LANGUAGE_BLOBS = {
    "fonts-ja/NotoSansCJKsc-Regular.otf": "dc15562470b4f842321894787a0d066879ccff8b",
    "fonts-ja/NotoSansCJKhk-Regular.otf": "e28d5f1e78db9039ee432a78d31b566dc3a00d27",
    "fonts-ja/LICENSE-NotoSansCJK-OFL.txt": "d952d62c065f3f35fb83a173496e90b21525aef3",
    "nls/c_850.nls": "7b8fcaee181db36c3dc85eb89490b8cb8c1a22b1",
    "nls/c_10000.nls": "80f8055857aa3e8b1ac96f686f92f745482918fd",
}
PROBE = "gamebridge-probes/GameBridge-native-smoke-x64.exe"



def require(condition, message):
    if not condition:
        raise ValueError(message)


def pe_machine(archive, name):
    with archive.open(ROOT + name) as f:
        header = f.read(64)
        require(len(header) == 64 and header[:2] == b"MZ", "missing PE header: " + name)
        offset = struct.unpack_from("<I", header, 60)[0]
        require(64 <= offset <= 1024 * 1024, "invalid PE offset: " + name)
        f.seek(offset)
        pe = f.read(6)
        require(len(pe) == 6 and pe[:4] == b"PE\0\0", "invalid PE signature: " + name)
        return struct.unpack_from("<H", pe, 4)[0]


def require_arm64_executable(archive, name):
    with archive.open(name) as f:
        header = f.read(32)
    require(len(header) == 32, "truncated Mach-O header: " + name)
    magic, cpu, _, filetype, _, _, _, _ = struct.unpack("<8I", header)
    require(magic == 0xfeedfacf and cpu == 0x0100000c and filetype == 2,
            "not a thin arm64 Mach-O executable: " + name)


def verify(path, probe_source=None):
    with zipfile.ZipFile(path) as archive:
        names = archive.namelist()
        require(len(names) == len(set(names)), "duplicate ZIP entries")
        require(archive.testzip() is None, "damaged IPA")
        info = plistlib.loads(archive.read(ROOT + "Info.plist"))
        require(info.get("CFBundleIdentifier") == BUNDLE, "incorrect app identity")
        require(set(info.get("UIDeviceFamily", [])) == {1, 2}, "iPhone/iPad target missing")
        require(info.get("CFBundleDisplayName") == "GameBridge Research", "incorrect display name")
        schemes = [scheme for item in info.get("CFBundleURLTypes", [])
                   for scheme in item.get("CFBundleURLSchemes", [])]
        require("gamebridge-research" in schemes and "madeira" not in schemes, "incorrect callback scheme")
        executable = info["CFBundleExecutable"]
        require_arm64_executable(archive, ROOT + executable)
        require(pe_machine(archive, "arm64ec-windows/xtajit64.dll") in {0xa641, 0x8664},
                "missing x64 translation module")
        require(ROOT + "aarch64-windows/xtajit.dll" in names, "missing WoW64 translation module")
        require(pe_machine(archive, "aarch64-windows/xtajit.dll") == 0xaa64,
                "incorrect WoW64 translation module architecture")
        require(pe_machine(archive, "i386-windows/ntdll.dll") == 0x14c, "missing x86 guest runtime")
        for extension in ("JITHelper", "MemoryHost"):
            folder = ROOT + "PlugIns/Madeira" + extension + ".appex/"
            ext = plistlib.loads(archive.read(folder + "Info.plist"))
            require(ext.get("CFBundleIdentifier") == BUNDLE + "." + extension,
                    "extension identity mismatch: " + extension)
            require_arm64_executable(archive, folder + ext["CFBundleExecutable"])
        for name in names:
            if name.startswith(ROOT + "PlugIns/") and name.endswith(".appex/Info.plist"):
                ext = plistlib.loads(archive.read(name))
                require(ext["CFBundleIdentifier"].startswith(BUNDLE + "."), "extension identity mismatch")
        require(ROOT + "prefix-template.tar.gz" in names, "missing Windows prefix template")
        for name, expected in LANGUAGE_BLOBS.items():
            require(ROOT + name in names, "missing language resource: " + name)
            entry = archive.getinfo(ROOT + name)
            require(0 < entry.file_size <= 20_000_000, "invalid language resource size: " + name)
            digest = hashlib.sha1(b"blob " + str(entry.file_size).encode("ascii") + b"\0")
            with archive.open(entry) as stream:
                for chunk in iter(lambda: stream.read(65536), b""):
                    digest.update(chunk)
            require(digest.hexdigest() == expected, "language resource digest mismatch: " + name)
        require(ROOT + PROBE in names, "missing native probe")
        require(pe_machine(archive, PROBE) == 0x8664, "incorrect native probe architecture")
        if probe_source is not None:
            with open(probe_source, "rb") as stream:
                expected_probe = hashlib.file_digest(stream, "sha256").hexdigest()
            with archive.open(ROOT + PROBE) as stream:
                actual_probe = hashlib.file_digest(stream, "sha256").hexdigest()
            require(actual_probe == expected_probe, "bundled native probe differs from build output")
    with open(path, "rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    print("Research IPA structure verified (not a device or signing test). SHA256:", digest)


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3):
        sys.exit("Usage: verify-mobile-research-ipa.py IPA [BUILT_PROBE]")
    verify(sys.argv[1], sys.argv[2] if len(sys.argv) == 3 else None)
