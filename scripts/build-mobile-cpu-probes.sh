#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Compile independently of the Steam client and native engine.
set -euo pipefail
[[ $# == 1 ]] || { echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd -P)"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
for arch in x86 x64; do
    if [[ "$arch" == x86 ]]; then
        target=i686-pc-windows-msvc
        # COFF symbols use stdcall decoration; actual DLL exports do not.
        printf 'LIBRARY KERNEL32.dll\nEXPORTS\n_ExitProcess@4==ExitProcess\n_VirtualAlloc@16==VirtualAlloc\n_VirtualFree@12==VirtualFree\n_VirtualProtect@16==VirtualProtect\n' > "$temp/kernel32.def"
        printf 'LIBRARY USER32.dll\nEXPORTS\n_MessageBoxW@16==MessageBoxW\n' > "$temp/user32.def"
    else
        target=x86_64-pc-windows-msvc
        printf 'LIBRARY KERNEL32.dll\nEXPORTS\nExitProcess\nVirtualAlloc\nVirtualFree\nVirtualProtect\n' > "$temp/kernel32.def"
        printf 'LIBRARY USER32.dll\nEXPORTS\nMessageBoxW\n' > "$temp/user32.def"
    fi
    lld-link /lib "/machine:$arch" "/def:$temp/kernel32.def" "/out:$temp/kernel32.lib"
    lld-link /lib "/machine:$arch" "/def:$temp/user32.def" "/out:$temp/user32.lib"
    clang --target="$target" -O2 -ffreestanding -fno-stack-protector \
        -c "$root/tests/mobile/cpu-protection-probe.c" -o "$temp/probe.obj"
    name="GameBridge-cpu-protection-$arch.exe"
    lld-link "/machine:$arch" /subsystem:windows /entry:mainCRTStartup /nodefaultlib /timestamp:0 \
        "/out:$temp/$name" "$temp/probe.obj" "$temp/kernel32.lib" "$temp/user32.lib"
    [[ ! -L "$out/$name" ]] || { echo "Refusing linked output" >&2; exit 1; }
    cp "$temp/$name" "$out/$name"
done
