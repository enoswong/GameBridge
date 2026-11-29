#!/usr/bin/env python3
import pathlib
import subprocess
import tempfile
root = pathlib.Path(__file__).resolve().parents[1]
lines = (root / "mobile/patches/0001-steam-first-research.patch").read_text().splitlines()
start = lines.index("+    // BEGIN GameBridge Steam argument policy")
end = lines.index("+    // END GameBridge Steam argument policy")
helper = "\n".join(line[1:] for line in lines[start:end+1])
fixture = r'''
import Foundation
enum Policy {
''' + helper + r'''
}
precondition(Policy.gameBridgeSteamArguments(appID: nil, gpu: false) == " -cef-disable-gpu")
precondition(Policy.gameBridgeSteamArguments(appID: nil, gpu: true) == "")
precondition(Policy.gameBridgeSteamArguments(appID: 570, gpu: false) == " -cef-disable-gpu -silent -applaunch 570")
precondition(Policy.gameBridgeSteamArguments(appID: 570, gpu: true) == " -silent -applaunch 570")
for id in [0, -1, Int(UInt32.max), Int.max] {
    precondition(Policy.gameBridgeSteamArguments(appID: id, gpu: false) == nil)
}
print("8 Steam argument policy assertions passed")
'''
with tempfile.TemporaryDirectory() as folder:
    source = pathlib.Path(folder, "test.swift")
    source.write_text(fixture)
    subprocess.run(["swift", str(source)], check=True)
