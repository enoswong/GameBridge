/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Standalone Win32/Win64 protection contract probe. No executable memory or fault injection. */
typedef unsigned int U;
typedef __SIZE_TYPE__ Size;
typedef unsigned short W;
__declspec(dllimport) void __stdcall ExitProcess(U);
__declspec(dllimport) void *__stdcall VirtualAlloc(void *, Size, U, U);
__declspec(dllimport) int __stdcall VirtualFree(void *, Size, U);
__declspec(dllimport) int __stdcall VirtualProtect(void *, Size, U, U *);
__declspec(dllimport) int __stdcall MessageBoxW(void *, const W *, const W *, U);

static U protection_contract(void) {
    const Size span = 65536;
    volatile unsigned char *p = VirtualAlloc(0, span, 0x3000, 4);
    if (!p) return 1;
    U old = 0, result = 0;
    p[0] = 0x5a;
    p[span - 1] = 0xa5;
    if (!VirtualProtect((void *)p, span, 1, &old) || old != 4) result = 2;
    else if (!VirtualProtect((void *)p, span, 2, &old) || old != 1) result = 3;
    else if (p[0] != 0x5a || p[span - 1] != 0xa5) result = 4;
    else if (!VirtualProtect((void *)p, span, 4, &old) || old != 2) result = 5;
    else {
        p[0] = 0xc3;
        if (p[0] != 0xc3) result = 6;
    }
    if (!VirtualFree((void *)p, 0, 0x8000) && !result) result = 7;
    return result;
}

void mainCRTStartup(void) {
    U result = protection_contract();
    const W *messages[] = {
        (const W *)L"Protection transitions and data preservation passed.",
        (const W *)L"VirtualAlloc failed.",
        (const W *)L"READWRITE to NOACCESS failed.",
        (const W *)L"NOACCESS to READONLY failed.",
        (const W *)L"Data changed after protection transition.",
        (const W *)L"READONLY to READWRITE failed.",
        (const W *)L"Restored memory write failed.",
        (const W *)L"VirtualFree failed."
    };
    MessageBoxW(0, messages[result], result ? (const W *)L"GameBridge CPU PROTECTION FAIL" :
                (const W *)L"GameBridge CPU PROTECTION PASS", result ? 0x10 : 0);
    ExitProcess(result);
}
