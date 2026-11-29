/* Standalone Windows x64 Wine/FEX smoke probe. No Steam or network access.
 * Minimal Win64 COM ABI subset checked against the pinned Wine d3d11.idl.
 * Offscreen clear/readback is not a swapchain, shader, FPS or hardware-backend proof.
 */
typedef unsigned short W;
typedef unsigned int U;
typedef long HR;
__declspec(dllimport) void __stdcall ExitProcess(U);
__declspec(dllimport) void *__stdcall LoadLibraryW(const W *);
__declspec(dllimport) void *__stdcall GetProcAddress(void *, const char *);
__declspec(dllimport) int __stdcall MessageBoxW(void *, const W *, const W *, U);
typedef HR (__stdcall *CreateDevice)(void *, int, void *, U, const int *, U, U, void **, int *, void **);
typedef struct { U width, height, mip_levels, array_size, format, sample_count, sample_quality, usage, bind, cpu, misc; } TextureDesc;
typedef struct { void *data; U row_pitch, depth_pitch; } Mapped;
_Static_assert(sizeof(TextureDesc) == 44, "D3D11_TEXTURE2D_DESC ABI");
_Static_assert(sizeof(Mapped) == 16, "D3D11_MAPPED_SUBRESOURCE ABI");
typedef U (__stdcall *Release)(void *);
typedef HR (__stdcall *CreateTexture)(void *, const TextureDesc *, const void *, void **);
typedef HR (__stdcall *CreateView)(void *, void *, const void *, void **);
typedef void (__stdcall *ClearView)(void *, void *, const float *);
typedef void (__stdcall *CopyResource)(void *, void *, void *);
typedef HR (__stdcall *Map)(void *, void *, U, U, U, Mapped *);
typedef void (__stdcall *Unmap)(void *, void *, U);
#define SLOT(obj, n, type) ((type)(*(void ***)(obj))[n])
static void release(void *obj) { if (obj) SLOT(obj, 2, Release)(obj); }
/* Return distinct stage codes. Verify all 64 RGBA8 pixels in two passes
 * to reject a stale readback. Exact 0/1 colors avoid UNORM rounding ambiguity. */
static int readback(void *device, void *context) {
    TextureDesc desc = {8, 8, 1, 1, 28, 1, 0, 0, 0x20, 0, 0};
    void *render = 0, *staging = 0, *view = 0;
    int result = 2;
    if (SLOT(device, 5, CreateTexture)(device, &desc, 0, &render) < 0 || !render) goto done;
    result = 3;
    if (SLOT(device, 9, CreateView)(device, render, 0, &view) < 0 || !view) goto done;
    desc.usage = 3; desc.bind = 0; desc.cpu = 0x20000;
    result = 4;
    if (SLOT(device, 5, CreateTexture)(device, &desc, 0, &staging) < 0 || !staging) goto done;
    for (int pass = 0; pass < 2; ++pass) {
        const float red[4] = {1, 0, 0, 1}, green[4] = {0, 1, 0, 1};
        Mapped mapped = {0, 0, 0};
        SLOT(context, 50, ClearView)(context, view, pass ? green : red);
        SLOT(context, 47, CopyResource)(context, staging, render);
        result = 5;
        if (SLOT(context, 14, Map)(context, staging, 0, 1, 0, &mapped) < 0) goto done;
        int correct = mapped.data && mapped.row_pitch >= 32 && mapped.row_pitch <= 0x100000;
        if (correct) {
            for (U y = 0; y < 8; ++y) {
                const unsigned char *row = (const unsigned char *)mapped.data + y * mapped.row_pitch;
                for (U x = 0; x < 8; ++x) {
                    const unsigned char *p = row + x * 4;
                    if (p[0] != (pass ? 0 : 255) || p[1] != (pass ? 255 : 0) || p[2] != 0 || p[3] != 255) correct = 0;
                }
            }
        }
        SLOT(context, 15, Unmap)(context, staging, 0);
        result = 6;
        if (!correct) goto done;
    }
    result = 0;
done:
    release(view); release(staging); release(render);
    return result;
}
void mainCRTStartup(void) {
    void *device = 0, *context = 0;
    int feature = 0;
    MessageBoxW(0, (const W *)L"Win32 x64 execution reached.\n\n繁體中文測試\n简体中文测试\n\nPress OK to test D3D11.",
                (const W *)L"GameBridge native smoke test v3", 0);
    void *module = LoadLibraryW((const W *)L"d3d11.dll");
    CreateDevice create = module ? (CreateDevice)GetProcAddress(module, "D3D11CreateDevice") : 0;
    HR hr = create ? create(0, 1, 0, 0, 0, 0, 7, &device, &feature, &context) : -1;
    int result = 1;
    if (hr >= 0 && device && context) {
        MessageBoxW(0, (const W *)L"Device created. Press OK to test two offscreen clears and pixel readback.",
                    (const W *)L"GameBridge D3D11 DEVICE PASS", 0);
        result = readback(device, context);
    }
    release(context); release(device);
    const W *messages[] = {
        (const W *)L"Both 8x8 RGBA8 clears and all pixel comparisons passed. Not an FPS or swapchain test.",
        (const W *)L"Device creation failed.",
        (const W *)L"Render texture creation failed.",
        (const W *)L"Render target view creation failed.",
        (const W *)L"Staging texture creation failed.",
        (const W *)L"Readback mapping failed.",
        (const W *)L"Readback pixels did not match."
    };
    MessageBoxW(0, messages[result], result ? (const W *)L"GameBridge D3D11 READBACK FAIL" : (const W *)L"GameBridge D3D11 READBACK PASS", result ? 0x10 : 0);
    ExitProcess((U)result);
}
