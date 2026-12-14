// metal_factory.mm — Direct3DCreate9 + IDirect3D9 for the native Metal backend.
//
// Owns: the handle registry (Metal_Registry/Metal_RegistryMutex, declared in
// metal_internal.h), the texture set behind NX_D3D_IsTexture, IUnknown9Like
// AddRef/Release, the device-caps table, Direct3DCreate9, D3DPERF_* no-ops.
//
// Pattern: the DXVK bridge (src/nx/dxvk/d3d9_bridge.cpp) — a facade object
// (IDirect3D9 etc.) holds nxNative pointing at a plain Metal struct and
// nxReferences counting; the native structs have NO native refcount, so
// AddRef only does ++nxReferences and Release only does --nxReferences,
// erasing the registry entry and calling nxDestroy on zero. nxDestroy
// (set by Metal_Wrap) deletes both the facade handle and the native struct.
// Never call native->AddRef/Release — no such method exists on a Metal struct.

#include <windows.h>

#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <dispatch/dispatch.h>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

#include "metal_internal.h"
#include "nx_renderer_build.h"

// IOS_MetalLayer() — the BO1View CAMetalLayer (src/ios/ios_main.mm).
extern "C" void *IOS_MetalLayer(void);

// Creation parameters, stored at CreateDevice time for GetCreationParameters.
// MetalDeviceState has no field for them (shared-contract header), so they
// live in a map owned by metal_device.mm.
void Metal_StoreCreationParams(MetalDeviceState *state, const D3DDEVICE_CREATION_PARAMETERS &params);

// The engine's loading hint (cl_scrn_mp.cpp references it under KISAK_NX,
// which is not defined on iOS, so nothing in this build reads it — but the
// DXVK bridge defined it, and defining it here costs one line and keeps any
// future reference linking).
volatile bool g_nxLoadingHint = false;

// ---------------------------------------------------------------------------
// Registry (declared in metal_internal.h) + texture set.
// The texture set is guarded by the same mutex as the registry.
// ---------------------------------------------------------------------------
std::unordered_map<void *, IUnknown9Like *> &Metal_Registry()
{
    static std::unordered_map<void *, IUnknown9Like *> registry;
    return registry;
}

std::mutex &Metal_RegistryMutex()
{
    static std::mutex mutex;
    return mutex;
}

std::unordered_set<const void *> &Metal_TextureSet()
{
    static std::unordered_set<const void *> textures;
    return textures;
}

// BOUNDFIX deferred release: handles queued from nxDestroy / Wrap-OOM
// (both under the registry mutex, where a nested Release would deadlock
// on the non-recursive mutex). Own mutex; lock order is always
// registry -> deferred (queue) and deferred released before any Release
// (drain), so no reverse ordering exists.
namespace {
std::mutex &Metal_DeferredMutex()
{
    static std::mutex mutex;
    return mutex;
}
std::vector<IUnknown9Like *> &Metal_DeferredQueue()
{
    static std::vector<IUnknown9Like *> queue;
    return queue;
}
} // namespace

void Metal_QueueDeferredRelease(IUnknown9Like *handle)
{
    if (!handle)
        return;
    std::lock_guard<std::mutex> lock(Metal_DeferredMutex());
    Metal_DeferredQueue().push_back(handle);
}

void Metal_DrainDeferredReleases(void)
{
    // Loop: a drained Release can queue further handles (surface ->
    // parent chain). Each Release strictly drops a refcount, so this
    // terminates; the cap is a belt-and-braces bound, leftovers drain
    // at the next call site.
    for (unsigned round = 0; round < 64; ++round) {
        std::vector<IUnknown9Like *> batch;
        {
            std::lock_guard<std::mutex> lock(Metal_DeferredMutex());
            if (Metal_DeferredQueue().empty())
                return;
            batch.swap(Metal_DeferredQueue());
        }
        for (IUnknown9Like *handle : batch)
            handle->Release();
    }
}

// BOUNDFIX singleton immortal ref: exactly one extra AddRef per native,
// ever (backbuffer placeholder + swap chain). The set is keyed by native
// pointer and never erased — the natives themselves are immortal
// file-statics, so the key can never be reused by another object.
void Metal_TakeImmortalRefOnce(void *native, IUnknown9Like *handle)
{
    if (!native || !handle)
        return;
    static std::unordered_set<void *> immortal;
    {
        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
        if (!immortal.insert(native).second)
            return;
    }
    handle->AddRef();
}

// ---------------------------------------------------------------------------
// Logging (mirror the bridge's [nx-dxvk] prefix style, but [nx-metal]).
// ---------------------------------------------------------------------------
void Metal_Log(const char *fmt, ...)
{
    // LOGHDR: texsum line is ~1,163 chars (subst ~1,036 + prefix/uv/
    // draws); buf[1024] truncated the subst tail. Log-only.
    char buf[2048];
    va_list args;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    std::printf("[nx-metal] %s\n", buf);
    fflush(stdout);
}

namespace kisak_d3d9 {

// Native object behind an IDirect3D9 facade handle. No per-factory state
// yet: one adapter (Apple A13), fixed mode table.
struct MetalD3D9 {
};

// Display modes, mirroring src/ios/ios_winuser.cpp's EnumDisplaySettingsA
// table (1280x720, 1920x1080, 812x375) plus the Sharp backbuffer size
// (1624x750) and the Sharp2 backbuffer size (2436x1125, 3x Native —
// the screen's physical pixel resolution on the 11 Pro) the engine can
// ask for. All @ 60 Hz.
namespace {
struct MetalMode {
    UINT w, h, refresh;
};
constexpr MetalMode kMetalModes[] = {
    { 812, 375, 60 },
    { 1624, 750, 60 },
    { 2436, 1125, 60 },
    { 1280, 720, 60 },
    { 1920, 1080, 60 },
};
constexpr unsigned kMetalModeCount = sizeof(kMetalModes) / sizeof(kMetalModes[0]);

// MAKEFOURCC('I','N','T','Z') — the depth-as-texture format the engine
// probes (r_init.cpp, r_rendertarget.cpp). 1515474505 in the decompiled code.
constexpr D3DFORMAT kFormatINTZ = (D3DFORMAT)1515474505;
} // namespace

// ---------------------------------------------------------------------------
// Device caps — the r_caps.cpp gate (src/gfx_d3d/r_caps.cpp).
//
// Values are copied from the Switch null backend's nxFillCaps
// (src/nx/nx_d3d9_null.cpp), which passes the same table: every fatal bit
// check in s_capsCheckBits (Caps2 DYNAMICTEXTURES, Caps3 alpha blend,
// DevCaps HW rasterization + T&L, PrimitiveMiscCaps MASKZ/COLORWRITE/
// BLENDOP/SEPARATEALPHABLEND/culling, ZCmp/SrcBlend/DestBlend/AlphaCmp,
// TextureCaps ALPHA/CUBEMAP/MIPMAP with POW2 + SQUAREONLY CLEAR,
// filter caps, StencilCaps, DevCaps2 STREAMOFFSET, DeclTypes UBYTE4N)
// and every integer check (MaxTextureWidth/Height >= 2048, MaxVolumeExtent
// >= 256, MaxTextureBlendStages/SimultaneousTextures >= 8, MaxStreams >= 1,
// VS/PS >= 2.0 and >= 3.0, MaxVertexShaderConst 256).
//
// NOTE on the VS version integer checks: the decompiled r_caps.cpp bounds
// for offset 196 are [0xFFFD0200, 0xFFFDFFFF] / [0xFFFD0300, 0xFFFDFFFF],
// which a standard D3DVS_VERSION(3,0) = 0xFFFE0300 would exceed. Those
// bounds cannot be genuine: the null backend AND the DXVK build both
// report 0xFFFE0300 and the game boots on both. Treated as a decompilation
// artifact; this table matches the two proven backends.
// ---------------------------------------------------------------------------
void Metal_FillDeviceCaps(UINT adapter, D3DCAPS9 *caps)
{
    std::memset(caps, 0, sizeof(*caps));
    caps->DeviceType = D3DDEVTYPE_HAL;
    caps->AdapterOrdinal = adapter;
    // Every mandatory bit here comes from the s_capsCheckBits table in
    // src/gfx_d3d/r_caps.cpp, whose entries the engine treats as fatal.
    // Offsets in that table map to D3DCAPS9 fields: 12=Caps2, 16=Caps3,
    // 28=DevCaps, 32=PrimitiveMiscCaps, 40=ZCmpCaps, 44/48=Src/DestBlendCaps,
    // 52=AlphaCmpCaps, 60=TextureCaps, 212=DevCaps2, 236=DeclTypes.
    caps->Caps2 = D3DCAPS2_FULLSCREENGAMMA
        | 0x20000000; /* DYNAMICTEXTURES -- fatal without it */
    caps->Caps3 = 0x20 | 0x100;  /* + LINEAR_TO_SRGB_PRESENTATION */
    caps->DevCaps = 0x000C0000 | 0x8000 | 0x10400; /* + HWRASTERIZATION | HWTNL */
    caps->PrimitiveMiscCaps = 0x2    /* MASKZ */
        | 0x70                       /* CULLNONE | CULLCW | CULLCCW */
        | 0x80                       /* COLORWRITEENABLE */
        | 0x800                      /* BLENDOP */
        | 0x20000;                   /* SEPARATEALPHABLEND */
    caps->ZCmpCaps = 0xFF;           /* all comparison modes */
    caps->SrcBlendCaps = 0x3FFF;
    caps->DestBlendCaps = 0x3FFF;
    caps->AlphaCmpCaps = 0xFF;
    caps->DevCaps2 = 0x1;            /* STREAMOFFSET */
    caps->RasterCaps = D3DPRASTERCAPS_SLOPESCALEDEPTHBIAS | D3DPRASTERCAPS_DEPTHBIAS
        | 0x1 /*DITHER*/ | 0x10000 /*ANISOTROPY*/ | 0x100 /*ZTEST*/;
    // 0x2 (POW2) and 0x20 (SQUAREONLY) must stay CLEAR: the engine reads
    // their presence as a restriction and refuses to run.
    caps->TextureCaps = D3DPTEXTURECAPS_MIPCUBEMAP | 0x1 /* PERSPECTIVE */
        | 0x4                        /* ALPHA */
        | 0x800                      /* CUBEMAP */
        | 0x4000                     /* MIPMAP */
        | 0x2000                     /* VOLUMEMAP */
        | 0x100000;                  /* MIPVOLUMEMAP */
    caps->TextureFilterCaps = D3DPTFILTERCAPS_MINFANISOTROPIC | D3DPTFILTERCAPS_MAGFANISOTROPIC
        | 0x100 /*MINFPOINT*/ | 0x200 /*MINFLINEAR*/ | 0x1000000 /*MIPFPOINT*/ | 0x2000000 /*MIPFLINEAR*/
        | 0x10000 /*MAGFPOINT*/ | 0x20000 /*MAGFLINEAR*/;
    caps->CubeTextureFilterCaps = caps->TextureFilterCaps;
    caps->VolumeTextureFilterCaps = caps->TextureFilterCaps;
    caps->TextureAddressCaps = 0x3F;
    caps->VolumeTextureAddressCaps = 0x3F;
    caps->MaxTextureWidth = 8192;
    caps->MaxTextureHeight = 8192;
    caps->MaxVolumeExtent = 2048;
    caps->MaxTextureRepeat = 8192;
    caps->MaxTextureAspectRatio = 8192;
    caps->MaxAnisotropy = 16;
    caps->StencilCaps = 0x1FF;
    caps->TextureOpCaps = 0x3FFFFFF;
    caps->MaxTextureBlendStages = 8;
    caps->MaxSimultaneousTextures = 16; /* 16 PS samplers (null backend: 8) */
    caps->MaxActiveLights = 8;
    caps->MaxUserClipPlanes = 6;
    caps->MaxPointSize = 256.0f;
    caps->MaxPrimitiveCount = 0xFFFFF;
    caps->MaxVertexIndex = 0xFFFFF;
    caps->MaxStreams = 16;
    caps->MaxStreamStride = 508;
    caps->VertexShaderVersion = D3DVS_VERSION(3, 0);
    caps->MaxVertexShaderConst = 256;
    caps->PixelShaderVersion = D3DPS_VERSION(3, 0);
    caps->PixelShader1xMaxValue = 8.0f;
    caps->NumSimultaneousRTs = 4;
    caps->StretchRectFilterCaps = 0x03000300;
    caps->VS20Caps.Caps = 1;
    caps->VS20Caps.DynamicFlowControlDepth = 24;
    caps->VS20Caps.NumTemps = 32;
    caps->VS20Caps.StaticFlowControlDepth = 4;
    caps->PS20Caps.Caps = 0x1F;
    caps->PS20Caps.DynamicFlowControlDepth = 24;
    caps->PS20Caps.NumTemps = 32;
    caps->PS20Caps.StaticFlowControlDepth = 4;
    caps->PS20Caps.NumInstructionSlots = 512;
    caps->VertexTextureFilterCaps = caps->TextureFilterCaps;
    caps->MaxVShaderInstructionsExecuted = 65535;
    caps->MaxPShaderInstructionsExecuted = 65535;
    caps->MaxVertexShader30InstructionSlots = 32768;
    caps->MaxPixelShader30InstructionSlots = 32768;
    caps->DeclTypes = 0x3FF;
    caps->PresentationIntervals = 0x80000001;
}

// ---------------------------------------------------------------------------
// IUnknown9Like — registry pattern (bridge). No native AddRef/Release:
// the Metal structs have no refcount; only nxReferences moves.
// ---------------------------------------------------------------------------
// FPS201 (FPS229): atomic refcount; registry mutex only on zero
// transition. Changed binds paid 2 mutex pairs per draw before.
ULONG IUnknown9Like::AddRef()
{
    return __atomic_add_fetch(&nxReferences, 1, __ATOMIC_ACQ_REL);
}

ULONG IUnknown9Like::Release()
{
    const unsigned refs = __atomic_sub_fetch(&nxReferences, 1, __ATOMIC_ACQ_REL);
    if (!refs) {
        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
        Metal_Registry().erase(nxNative);
        Metal_TextureSet().erase(this);
        nxDestroy(this);
    }
    return refs;
}

// ---------------------------------------------------------------------------
// IDirect3D9
// ---------------------------------------------------------------------------
UINT IDirect3D9::GetAdapterCount()
{
    return 1;
}

HRESULT IDirect3D9::GetAdapterIdentifier(UINT adapter, DWORD flags, D3DADAPTER_IDENTIFIER9 *id)
{
    (void)flags;
    if (adapter != 0 || !id)
        return D3DERR_INVALIDCALL;
    std::memset(id, 0, sizeof(*id));
    std::strncpy(id->Driver, "Metal", sizeof(id->Driver) - 1);
    std::strncpy(id->Description, "Apple A13 GPU", sizeof(id->Description) - 1);
    std::strncpy(id->DeviceName, "Apple A13 GPU", sizeof(id->DeviceName) - 1);
    id->VendorId = 0x106B; // Apple — avoids the ATI (4098) / Intel (32902)
                           // vendor-specific paths in the engine.
    id->DeviceId = 0;
    return D3D_OK;
}

UINT IDirect3D9::GetAdapterModeCount(UINT adapter, D3DFORMAT format)
{
    if (adapter != 0)
        return 0;
    // The engine enumerates with D3DFMT_X8R8G8B8 (R_EnumDisplayModes).
    return (format == D3DFMT_X8R8G8B8 || format == D3DFMT_A8R8G8B8) ? kMetalModeCount : 0;
}

HRESULT IDirect3D9::EnumAdapterModes(UINT adapter, D3DFORMAT format, UINT mode, D3DDISPLAYMODE *displayMode)
{
    if (adapter != 0 || mode >= kMetalModeCount || !displayMode)
        return D3DERR_INVALIDCALL;
    if (format != D3DFMT_X8R8G8B8 && format != D3DFMT_A8R8G8B8)
        return D3DERR_INVALIDCALL;
    displayMode->Width = kMetalModes[mode].w;
    displayMode->Height = kMetalModes[mode].h;
    displayMode->RefreshRate = kMetalModes[mode].refresh;
    displayMode->Format = format;
    return D3D_OK;
}

HRESULT IDirect3D9::GetAdapterDisplayMode(UINT adapter, D3DDISPLAYMODE *mode)
{
    if (adapter != 0 || !mode)
        return D3DERR_INVALIDCALL;
    mode->Width = 812;
    mode->Height = 375;
    mode->RefreshRate = 60;
    mode->Format = D3DFMT_X8R8G8B8;
    return D3D_OK;
}

HRESULT IDirect3D9::CheckDeviceFormat(UINT adapter, D3DDEVTYPE devType, D3DFORMAT adapterFormat,
                                      DWORD usage, D3DRESOURCETYPE rtype, D3DFORMAT checkFormat)
{
    (void)adapter; (void)devType; (void)adapterFormat; (void)usage; (void)rtype;
    // Formats the engine actually probes (r_init.cpp:1088-1126,
    // r_rendertarget.cpp, binklib/dx9rad3d.cpp), plus the transcoded
    // texture formats. Everything else is D3DERR_NOTAVAILABLE.
    //
    // Deliberately REJECTED (the engine has a safe fallback for each):
    //  - D3DFMT_D24FS8: R_GetDepthStencilFormat tries it first, falls back
    //    to D24S8 (75) when rejected.
    //  - MAKEFOURCC('N','U','L','L') (1280070990): the NULL colour render
    //    target; rejected, so the engine uses a real colour target for the
    //    depth prepass (dx.supportsSceneNullRenderTarget stays 0).
    //  - MAKEFOURCC('R','E','S','Z') (1515406674): the ATI resolve; the NX
    //    INTZ path below is used instead.
    switch (checkFormat) {
    case D3DFMT_A8R8G8B8:
    case D3DFMT_X8R8G8B8:
    case D3DFMT_A16B16G16R16F:
    case D3DFMT_R32F:
    case D3DFMT_D24S8:
    case D3DFMT_D24X8:
    case D3DFMT_D16:
    case D3DFMT_ASTC4X4:
    case D3DFMT_DXT1:
    case D3DFMT_DXT3:
    case D3DFMT_DXT5:
    case D3DFMT_L8:
    case D3DFMT_R5G6B5:
    case D3DFMT_A8:
    case kFormatINTZ:
        return D3D_OK;
    default:
        return D3DERR_NOTAVAILABLE;
    }
}

HRESULT IDirect3D9::CheckDepthStencilMatch(UINT adapter, D3DDEVTYPE devType, D3DFORMAT adapterFormat,
                                           D3DFORMAT renderTargetFormat, D3DFORMAT depthStencilFormat)
{
    (void)adapter; (void)devType; (void)adapterFormat;
    const bool rtOk = renderTargetFormat == D3DFMT_A8R8G8B8
        || renderTargetFormat == D3DFMT_X8R8G8B8
        || renderTargetFormat == D3DFMT_A16B16G16R16F;
    const bool dsOk = depthStencilFormat == D3DFMT_D24S8
        || depthStencilFormat == D3DFMT_D24X8
        || depthStencilFormat == D3DFMT_D16;
    return (rtOk && dsOk) ? D3D_OK : D3DERR_NOTAVAILABLE;
}

HRESULT IDirect3D9::CheckDeviceMultiSampleType(UINT adapter, D3DDEVTYPE devType, D3DFORMAT surfaceFormat,
                                               int windowed, D3DMULTISAMPLE_TYPE multiSampleType, DWORD *qualityLevels)
{
    (void)adapter; (void)devType; (void)surfaceFormat; (void)windowed;
    // MSAA is forced off on iOS (DESIGN.md §1b; R_SetupAntiAliasing sets
    // dx.multiSampleType = NONE before this is ever consulted).
    if (qualityLevels)
        *qualityLevels = 0;
    return multiSampleType == D3DMULTISAMPLE_NONE ? D3D_OK : D3DERR_NOTAVAILABLE;
}

HMONITOR IDirect3D9::GetAdapterMonitor(UINT adapter)
{
    (void)adapter;
    // nullptr is safe — verified against the two iOS caller paths:
    //  - R_GetMonitorDimensions (r_init.cpp:531): GetMonitorInfoA ignores
    //    the HMONITOR argument (src/ios/ios_winuser.cpp:338) and always
    //    fills 812x375, so it returns true.
    //  - R_ChooseAdapter (r_init.cpp:1318): R_ChooseMonitor returns
    //    MonitorFromPoint(...) == (HMONITOR)1, so a nullptr here just
    //    skips the match and foundAdapterIndex stays 0 — the same value
    //    a match would return.
    return nullptr;
}

HRESULT IDirect3D9::GetDeviceCaps(UINT adapter, D3DDEVTYPE devType, D3DCAPS9 *caps)
{
    (void)devType;
    if (adapter != 0 || !caps)
        return D3DERR_INVALIDCALL;
    Metal_FillDeviceCaps(adapter, caps);
    return D3D_OK;
}

HRESULT IDirect3D9::CreateDevice(UINT adapter, D3DDEVTYPE devType, HWND focusWindow, DWORD behaviorFlags,
                                 D3DPRESENT_PARAMETERS *pp, IDirect3DDevice9 **device)
{
    if (adapter != 0 || !pp || !device)
        return D3DERR_INVALIDCALL;

    // Reuse the BO1View CAMetalLayer's device (DESIGN.md §5) — never
    // create a second MTLDevice. The layer is created in
    // didFinishLaunchingWithOptions before WinMain is dispatched, so it
    // exists by the time the engine creates its device (verified in
    // src/ios/ios_main.mm: s_gameView is assigned and the window made key
    // before NX_MetalConfigure / WinMain run).
    CAMetalLayer *layer = (__bridge CAMetalLayer *)IOS_MetalLayer();
    if (!layer) {
        Metal_Log("CreateDevice: IOS_MetalLayer() is nil — BO1View was not created before the engine started");
        return D3DERR_INVALIDCALL;
    }
    id<MTLDevice> mtlDevice = layer.device;
    if (!mtlDevice) {
        Metal_Log("CreateDevice: layer has no MTLDevice, falling back to MTLCreateSystemDefaultDevice()");
        mtlDevice = MTLCreateSystemDefaultDevice();
        if (!mtlDevice) {
            Metal_Log("CreateDevice: MTLCreateSystemDefaultDevice() returned nil");
            return D3DERR_INVALIDCALL;
        }
    }
    id<MTLCommandQueue> queue = [mtlDevice newCommandQueue];
    if (!queue) {
        Metal_Log("CreateDevice: [MTLDevice newCommandQueue] returned nil");
        return D3DERR_INVALIDCALL;
    }

    MetalDeviceState *state = new(std::nothrow) MetalDeviceState;
    if (!state)
        return E_OUTOFMEMORY;
    state->device = mtlDevice;
    state->queue = queue;
    state->layer = layer;
    // A zero backbuffer size means "use the window size" (Bink's RAD3D
    // path passes 0x0); fall back to the panel size.
    state->backBufferWidth = pp->BackBufferWidth ? pp->BackBufferWidth : 812;
    state->backBufferHeight = pp->BackBufferHeight ? pp->BackBufferHeight : 375;
    state->backBufferFormat = pp->BackBufferFormat != D3DFMT_UNKNOWN ? pp->BackBufferFormat : D3DFMT_A8R8G8B8;
    state->presentationInterval = pp->PresentationInterval;
    state->windowed = pp->Windowed != FALSE;
    // Frame latency: 3 in-flight command buffers (triple buffering).
    // The ring buffers are all sized for 3 frames in flight (const ring
    // 3 x 256 KB, buffer ring 3 x 8 MB, kRingSlots=3), so 3 is safe.
    // Build R: was 1 (mirroring d3d9.maxFrameLatency=1), which made the
    // whole game FPS-gated on the previous frame's presentation
    // completing — after a background/foreground transition the
    // completion handlers for in-flight frames can be lost or delayed,
    // and with only 1 slot the next frame blocks in WaitForFrameSlot
    // until one fires (~1 s per frame = the 1 FPS stall in build Q).
    // With 3 slots the CPU keeps producing frames on the spare slots
    // and the pipeline re-primes instead of stalling.
    state->frameSemaphore = dispatch_semaphore_create(3);

    IDirect3DDevice9 *handle = nullptr;
    HRESULT hr = Metal_Wrap(state, &handle);
    if (FAILED(hr)) {
        // Metal_Wrap deleted the state on failure; nothing is stored yet.
        return hr;
    }
    D3DDEVICE_CREATION_PARAMETERS params = {};
    params.AdapterOrdinal = adapter;
    params.DeviceType = devType;
    params.hFocusWindow = focusWindow;
    params.BehaviorFlags = behaviorFlags;
    Metal_StoreCreationParams(state, params);

    // Build Q: remember the current device state so the UIKit side
    // (layoutSubviews / foreground handlers) can call Metal_SetDrawableSize
    // without a D3D9 handle.
    Metal_SetCurrentDeviceState(state);

    *device = handle;
    Metal_Log("native D3D9 device ready: %ux%u, format %u, interval %08x",
              state->backBufferWidth, state->backBufferHeight,
              unsigned(state->backBufferFormat), state->presentationInterval);
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// Free functions
// ---------------------------------------------------------------------------
IDirect3D9 *Direct3DCreate9(UINT sdkVersion)
{
    (void)sdkVersion;
    Metal_Log("%s, native ARM64, Metal", NX_RENDERER_LABEL);
    MetalD3D9 *native = new(std::nothrow) MetalD3D9;
    if (!native)
        return nullptr;
    IDirect3D9 *handle = nullptr;
    if (FAILED(Metal_Wrap(native, &handle)))
        return nullptr;
    return handle;
}

int D3DPERF_BeginEvent(D3DCOLOR color, const wchar_t *name)
{
    (void)color; (void)name;
    return 0;
}

int D3DPERF_EndEvent()
{
    return 0;
}

void D3DPERF_SetMarker(D3DCOLOR color, const wchar_t *name)
{
    (void)color; (void)name;
}

} // namespace kisak_d3d9
