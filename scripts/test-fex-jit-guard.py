#!/usr/bin/env python3
"""Compile the pinned guard handler with a minimal ABI double; no device claims."""
import pathlib
import subprocess
import sys
import tempfile

header = pathlib.Path(sys.argv[1]).read_text()
start = header.index("namespace FEX::Windows::JITGuardPage {")
body = header[start:]
prelude = r'''
#include <cstdint>
#include <cstdio>
namespace FEXCore {
namespace Utils { constexpr uintptr_t FEX_PAGE_SIZE = 4096; }
namespace Core {
struct InternalThreadState { uintptr_t JITGuardPage; int RestartJump; int JITGuardOverflowArgument; };
}
namespace UncheckedLongJump {
static unsigned calls;
void ManuallyLoadJumpBuf(int, int, uint64_t*, __uint128_t*, uint64_t*) { ++calls; }
}
}
'''
main = r'''
int main() {
    struct Case { uintptr_t guard, address; bool expected; };
    Case cases[] = {{0,0,false},{0,1,false},{0,4095,false},{0,4096,false},
                    {0x1000,0xfff,false},{0x1000,0x1000,true},{0x1000,0x1fff,true},
                    {0x1000,0x2000,false}};
    unsigned failures = 0;
    for (const auto& test : cases) {
        FEXCore::Core::InternalThreadState thread{test.guard,0,0};
        uint64_t gprs[32]{}, pc{};
        __uint128_t fprs[32]{};
        FEXCore::UncheckedLongJump::calls = 0;
        bool result = FEX::Windows::JITGuardPage::HandleJITGuardPage(
            &thread, reinterpret_cast<void*>(test.address), gprs, fprs, &pc);
        if (result != test.expected || FEXCore::UncheckedLongJump::calls != unsigned(test.expected)) ++failures;
    }
    std::printf("%u/8 cases passed\n", 8-failures);
    return failures ? 1 : 0;
}
'''
with tempfile.TemporaryDirectory() as directory:
    source = pathlib.Path(directory, "guard.cpp")
    exe = pathlib.Path(directory, "guard")
    source.write_text(prelude + body + main)
    subprocess.run(["c++", "-std=c++17", "-Wall", "-Wextra", "-Werror", str(source), "-o", str(exe)], check=True)
    sys.exit(subprocess.run([str(exe)]).returncode)
