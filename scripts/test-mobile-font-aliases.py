#!/usr/bin/env python3
"""Execute the actual overlay font merge function against synthetic Wine registry text."""
import pathlib
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
lines = (root / "mobile/patches/0001-steam-first-research.patch").read_text().splitlines()
start = lines.index("+    // BEGIN GameBridge font registry merge")
end = lines.index("+    // END GameBridge font registry merge")
helper = "\n".join(line[5:] if line.startswith("+    ") else "" for line in lines[start:end+1])
fixture = r'''
import Foundation
let base = "WINE REGISTRY Version 2\n\n[Software\\\\Wine\\\\Fonts\\\\Replacements] 123\n#time=123\n\"Microsoft YaHei\"=\"User Font\"\n\n[Other] 12\n\"Keep\"=\"yes\"\n"
let aliases = ["Microsoft YaHei": "Noto Sans CJK SC", "Microsoft JhengHei": "Noto Sans CJK HK"]
func check(_ condition: @autoclosure () -> Bool) { if !condition() { fatalError("regression assertion failed") } }
let result = gameBridgeMergeFontAliases(base, aliases: aliases)!
check(result.contains("\"Microsoft YaHei\"=\"User Font\""))
check(result.contains("\"Microsoft JhengHei\"=\"Noto Sans CJK HK\""))
check(result.contains("[Other] 12\n\"Keep\"=\"yes\""))
check(gameBridgeMergeFontAliases(result, aliases: aliases) == result)
check(gameBridgeMergeFontAliases("bad", aliases: aliases) == nil)
check(gameBridgeMergeFontAliases(base + "[Software\\\\Wine\\\\Fonts\\\\Replacements] 456\n", aliases: aliases) == nil)
let new = gameBridgeMergeFontAliases("WINE REGISTRY Version 2\n", aliases: aliases)!
check(new.contains("[Software\\\\Wine\\\\Fonts\\\\Replacements]"))
check(gameBridgeMergeFontAliases(new, aliases: aliases) == new)
let mixed = base.replacingOccurrences(of: "Microsoft YaHei", with: "microsoft yahei")
check(!gameBridgeMergeFontAliases(mixed, aliases: aliases)!.contains("\"Microsoft YaHei\"="))
print("9 font registry assertions passed")
'''
with tempfile.TemporaryDirectory() as folder:
    source = pathlib.Path(folder, "test.swift")
    source.write_text(helper + "\n" + fixture)
    subprocess.run(["swift", str(source)], check=True)
