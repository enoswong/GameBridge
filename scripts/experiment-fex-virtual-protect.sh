#!/usr/bin/env bash
# Opt-in experiments only. Close Xcode and stop all builds before rebuilding.
set -euo pipefail
[[ ( $# == 2 || $# == 3 ) && ( "$1" == --check || "$1" == --rebuild ) ]] || {
    echo "Usage: $0 --check|--rebuild MADEIRA_WORKSPACE [protect|guard|both]" >&2; exit 2;
}
mode="$1"
variant="${3:-protect}"
case "$variant" in protect|guard|both) ;; *) echo "Unknown FEX variant" >&2; exit 2 ;; esac
root="$(cd "$(dirname "$0")/.." && pwd)"
workspace="$(cd "$2" && pwd -P)"
fex="$workspace/FEX"
[[ -d "$fex/.git" || -f "$fex/.git" ]]
[[ "$(git -C "$workspace" rev-parse HEAD)" == fbad430410b4075192166172447c859714726de9 ]]
[[ "$(git -C "$fex" rev-parse HEAD)" == 1dc6ed4932bd231df1c53dd7b8043ffdee0ac34a ]]
[[ "$(git -C "$fex" rev-parse --show-toplevel)" == "$(cd "$fex" && pwd -P)" ]]
relatives=(FEXCore/include/FEXCore/Utils/AllocatorHooks.h Source/Windows/Common/JITGuardPage.h)
patches=(0001-win32-virtual-protect-contract.patch 0002-jit-guard-null-state.patch)
tests=(test-fex-virtual-protect.py test-fex-jit-guard.py)
selected=(0 0)
case "$variant" in protect) selected=(1 0) ;; guard) selected=(0 1) ;; both) selected=(1 1) ;; esac
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
for i in 0 1; do
    relative="${relatives[$i]}"
    header="$fex/$relative"
    [[ -f "$header" && ! -L "$header" ]]
    git -C "$fex" diff --cached --quiet HEAD -- "$relative"
    mkdir -p "$temp/original/$(dirname "$relative")" "$temp/patched/$(dirname "$relative")"
    git -C "$fex" show "HEAD:$relative" > "$temp/original/$relative"
    cp "$temp/original/$relative" "$temp/patched/$relative"
    patch="$root/mobile/fex-experiments/${patches[$i]}"
    (cd "$temp/patched" && git apply --check "$patch" && git apply "$patch")
    if [[ "${selected[$i]}" == 1 ]]; then
        if ! cmp -s "$header" "$temp/original/$relative" && ! cmp -s "$header" "$temp/patched/$relative"; then
            echo "Conflicting local FEX header: $relative" >&2; exit 1
        fi
        python3 "$root/scripts/${tests[$i]}" "$temp/patched/$relative"
    elif ! cmp -s "$header" "$temp/original/$relative"; then
        echo "Unselected experiment or local edit present: $relative. Use a clean baseline workspace." >&2
        exit 1
    fi
done
[[ "$mode" == --rebuild ]] || { echo "Pinned FEX $variant experiment preflight passed; workspace unchanged."; exit 0; }
[[ "$(uname -s)" == Darwin ]] || { echo "Native rebuild requires macOS." >&2; exit 1; }
arm64ec="$workspace/app/Madeira/arm64ec-windows/xtajit64.dll"
wow64="$workspace/app/Madeira/aarch64-windows/xtajit.dll"
for dll in "$arm64ec" "$wow64"; do [[ -s "$dll" && ! -L "$dll" ]]; done
backup="$(mktemp -d "$HOME/GameBridge-fex-experiment-backup.XXXXXXXX")"
for relative in "${relatives[@]}"; do
    mkdir -p "$backup/$(dirname "$relative")"
    cp -p "$fex/$relative" "$backup/$relative"
done
cp -p "$arm64ec" "$backup/xtajit64.dll"
cp -p "$wow64" "$backup/xtajit.dll"
printf '%s\n' "$variant" > "$backup/variant.txt"
restore=1
cleanup() {
    status=$?
    trap - EXIT
    if [[ "$restore" == 1 ]]; then
        set +e
        failed=0
        for relative in "${relatives[@]}"; do
            cp -p "$backup/$relative" "$fex/$relative" || failed=1
            touch "$fex/$relative" || failed=1
        done
        cp -p "$backup/xtajit64.dll" "$arm64ec" || failed=1
        cp -p "$backup/xtajit.dll" "$wow64" || failed=1
        if [[ "$failed" == 0 ]]; then
            echo "Previous FEX modules and two headers restored." >&2
        else
            echo "ROLLBACK INCOMPLETE; recover from $backup before building the app." >&2
            status=1
        fi
    fi
    rm -rf "$temp"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for i in 0 1; do
    [[ "${selected[$i]}" == 1 ]] || continue
    relative="${relatives[$i]}"
    if cmp -s "$fex/$relative" "$temp/original/$relative"; then
        git -C "$fex" apply "$root/mobile/fex-experiments/${patches[$i]}"
    fi
    cmp "$fex/$relative" "$temp/patched/$relative"
done
bash "$workspace/build/fex-arm64ec/build.sh" 2>&1 | tee "$backup/arm64ec.log"
bash "$workspace/build/fex-wow64/build.sh" 2>&1 | tee "$backup/wow64.log"
# Detect accidental overwrite by upstream build-time patches.
for i in 0 1; do
    relative="${relatives[$i]}"
    expected=original
    [[ "${selected[$i]}" == 0 ]] || expected=patched
    cmp "$fex/$relative" "$temp/$expected/$relative"
done
python3 - "$arm64ec" "$wow64" <<'PY'
import pathlib, struct, sys
for filename, allowed in zip(sys.argv[1:], ({0xa641, 0x8664}, {0xaa64})):
    data = pathlib.Path(filename).read_bytes()
    assert data[:2] == b'MZ', filename
    offset = struct.unpack_from('<I', data, 0x3c)[0]
    assert data[offset:offset+4] == b'PE\0\0', filename
    assert struct.unpack_from('<H', data, offset+4)[0] in allowed, filename
PY
shasum -a 256 "$arm64ec" "$wow64" > "$backup/output-sha256.txt"
restore=0
echo "Experimental $variant modules rebuilt; backup: $backup"
echo "Not device validation. Rebuild the existing signed app in Xcode and test separately."
