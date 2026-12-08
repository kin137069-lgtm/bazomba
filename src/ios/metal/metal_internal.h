// metal_internal.h — shared internal state for the native Metal renderer.
//
// This header is the coordination contract for the Metal backend. It defines
// the Metal-side objects that back the D3D9 facade classes in
// src/ios/compat/d3d9.h. The facade classes themselves carry no data (plain
// C++ classes, no COM vtables); each facade object's `nxNative` pointer
// (IUnknown9Like, defined under NX_DXVK) points at one of the structs below.
// The facade method bodies (metal_*.mm) cast `this->nxNative` to the right
// struct and operate on it — the same pattern as the DXVK bridge
// (src/nx/dxvk/d3d9_bridge.cpp `wrap`/`unwrap`).
//
// RULES:
// - This header is included ONLY from .mm files (Objective-C++). It uses
//   Metal / Foundation types directly. Do not include it from a .cpp file.
// - Implementers own their .mm files (see DESIGN.md §11) and MUST NOT edit
//   this header without the coordinator's agreement — it is the shared
//   contract. If a struct needs a new field, ask first (or add it and say
//   so in your report so the coordinator can reconcile).
// - All Metal objects are created on the render thread except where noted.
//   The device state is protected by a mutex for main-thread access
//   (Present is called from the render thread; the layer/device are owned
//   by UIKit on the main thread).

#ifndef BAZOMBA_METAL_INTERNAL_H
#define BAZOMBA_METAL_INTERNAL_H

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include <cstdint>
#include <mutex>
#include <new>
#include <type_traits>
#include <unordered_map>
#include <vector>

// The D3D9 facade (kisak_d3d9 namespace when NX_DXVK is defined — it MUST
// stay defined for Metal builds, see DESIGN.md §7).
#define NX_DXVK_BRIDGE
#include "../compat/d3d9.h"

// ---------------------------------------------------------------------------
// Format mapping (metal_texture.mm owns the implementation; declared here so
// other modules can map formats without duplicating the table).
// ---------------------------------------------------------------------------
MTLPixelFormat Metal_PixelFormatForD3D(D3DFORMAT fmt, bool srgb);
bool Metal_FormatIsDepth(D3DFORMAT fmt);
bool Metal_FormatIsCompressed(D3DFORMAT fmt);
// Bytes per 4x4 block for compressed formats (ASTC/DXT: 16; DXT1: 8).
unsigned Metal_FormatBlockBytes(D3DFORMAT fmt);
// Row pitch in bytes for a mip level of width w (compressed: blocks).
unsigned Metal_RowPitchForLevel(D3DFORMAT fmt, unsigned w);

// ---------------------------------------------------------------------------
// Device state — one per IDirect3DDevice9. Owns the Metal objects and the
// D3D9 state cache. Created by IDirect3D9::CreateDevice, destroyed by the
// device's Release (last ref).
// ---------------------------------------------------------------------------
struct MetalDeviceState {
    id<MTLDevice> device = nil;              // == layer.device (reused, not created)
    id<MTLCommandQueue> queue = nil;
    CAMetalLayer *layer = nil;               // borrowed from BO1View (not retained by us)
    id<CAMetalDrawable> drawable = nil;      // current frame's drawable (nil outside Present)
    id<MTLCommandBuffer> cmdBuf = nil;       // current frame's command buffer
    id<MTLRenderCommandEncoder> encoder = nil; // current render pass encoder (nil between passes)

    // Presentation parameters (from CreateDevice / Reset).
    unsigned backBufferWidth = 812;
    unsigned backBufferHeight = 375;
    D3DFORMAT backBufferFormat = D3DFMT_A8R8G8B8;
    unsigned presentationInterval = 1;       // 1 = vsync, 0x80000000 = immediate
    bool windowed = true;

    // Frame latency: max in-flight command buffers (mirror
    // d3d9.maxFrameLatency=1). A dispatch semaphore the Present path waits on.
    dispatch_semaphore_t frameSemaphore = nullptr;

    // --- D3D9 state cache (mirrors what the engine set; only re-encode
    // what changed per draw). The engine funnels state through R_HW_*
    // helpers and already skips redundant sets; this cache is the second
    // line of defence and the source of truth for pipeline-state keys.
    DWORD renderState[256];                  // D3DRS_* values (0 = unset)
    DWORD samplerState[20][32];              // [sampler][D3DSAMP_*]
    IDirect3DBaseTexture9 *boundTexture[20] = {}; // 16 PS + 4 VS samplers
    IDirect3DVertexBuffer9 *streamSource[4] = {};
    unsigned streamOffset[4] = {};
    unsigned streamStride[4] = {};
    IDirect3DIndexBuffer9 *indexBuffer = nullptr;
    IDirect3DVertexDeclaration9 *vertexDecl = nullptr;
    IDirect3DVertexShader9 *vertexShader = nullptr;
    IDirect3DPixelShader9 *pixelShader = nullptr;
    float vsConst[256][4];                   // vertex shader constants
    float psConst[256][4];                   // pixel shader constants
    unsigned vsConstVersion = 0;             // bumped on change (upload gating)
    unsigned psConstVersion = 0;
    unsigned vsConstUploadedVersion = 0;     // last version pushed to GPU
    unsigned psConstUploadedVersion = 0;
    IDirect3DSurface9 *renderTarget = nullptr;    // current colour target (index 0)
    IDirect3DSurface9 *depthStencil = nullptr;    // current depth target
    D3DVIEWPORT9 viewport = {};
    bool viewportSet = false;
    RECT scissor = {};
    bool scissorEnabled = false;
    bool inScene = false;                    // between BeginScene/EndScene

    // Current pipeline (cached; rebuilt when VS/PS/decl/RT/state changes).
    id<MTLRenderPipelineState> pipeline = nil;
    uint64_t pipelineKey = 0;                // hash of the pipeline inputs

    // Depth-stencil state cache (derived from render states).
    id<MTLDepthStencilState> depthStencilState = nil;
    uint64_t depthStencilKey = 0;

    std::mutex mutex;                        // guards main-thread access
};

// The device state's owner: the IDirect3DDevice9 facade object's nxNative
// points at a MetalDeviceState. Accessor (defined in metal_device.mm).
MetalDeviceState *Metal_DeviceState(IDirect3DDevice9 *device);

// ---------------------------------------------------------------------------
// Per-object Metal state. Each facade object's nxNative points at one of
// these (allocated by the corresponding Create* method, freed by Release).
// ---------------------------------------------------------------------------

// Texture (2D / cube / volume share the layout; cube faces are separate
// MTLTexture slices of one MTLTexture with type Cube/Array).
struct MetalTexture {
    id<MTLTexture> tex = nil;                // the GPU texture (nil until first UnlockRect for MANAGED)
    D3DFORMAT format = D3DFMT_UNKNOWN;
    unsigned width = 0, height = 0, depth = 0; // depth = 1 for 2D, 6 faces for cube (as array layers)
    unsigned levels = 0;
    unsigned faces = 1;                      // 1 = 2D, 6 = cube
    DWORD usage = 0;
    D3DPOOL pool = D3DPOOL_MANAGED;
    bool isRenderTarget = false;
    bool isDepthStencil = false;
    // Staging for LockRect: per-level CPU buffer, dropped on UnlockRect
    // (fix-7 leak plug — do NOT keep a persistent shadow copy for MANAGED).
    void *staging = nullptr;                 // malloc'd, size = stagingSize
    unsigned stagingLevel = 0;
    unsigned stagingFace = 0;
    size_t stagingSize = 0;
    unsigned stagingRowPitch = 0;
    // For render-target / depth textures the MTLTexture is created at
    // CreateTexture time (not lazily); for sampled textures it is created
    // on first UnlockRect once the format/dimensions are known.
    bool gpuCreated = false;
};

// Surface (render target / depth stencil / offscreen plain). A surface is
// either a standalone MTLTexture or a view into a texture's level.
struct MetalSurface {
    id<MTLTexture> tex = nil;
    D3DFORMAT format = D3DFMT_UNKNOWN;
    unsigned width = 0, height = 0;
    bool isDepth = false;
    // Backing texture for GetRenderTargetData readback (shared storage).
    id<MTLTexture> staging = nil;
};

// Vertex / index buffer. Dynamic buffers use a ring (see metal_buffer.mm).
struct MetalBuffer {
    id<MTLBuffer> buf = nil;                 // current GPU buffer (ring slot for dynamic)
    unsigned length = 0;
    DWORD usage = 0;
    D3DFORMAT format = D3DFMT_UNKNOWN;       // INDEX16 for index buffers
    bool dynamic = false;
    // Ring for dynamic buffers: N slots, cycled on DISCARD.
    static constexpr unsigned kRingSlots = 3;
    id<MTLBuffer> ring[kRingSlots] = {};
    unsigned ringIndex = 0;
    unsigned appendOffset = 0;               // NOOVERWRITE append cursor
    // Lock state.
    void *lockPtr = nullptr;
    unsigned lockOffset = 0, lockSize = 0;
    bool locked = false;
};

// Vertex declaration: the D3DVERTEXELEMENT9 array + the Metal vertex
// descriptor derived from it.
struct MetalVertexDecl {
    D3DVERTEXELEMENT9 elements[64];
    unsigned count = 0;
    MTLVertexDescriptor *vertexDesc = nil;   // built at creation
};

// Shader (VS or PS). Holds the translated MSL source + compiled library +
// reflection (from the translator: constMask, samplerMask, samplerDim).
struct MetalShader {
    bool isPixel = false;
    unsigned version = 0;                    // 0x0300 for SM3
    const DWORD *bytecode = nullptr;         // borrowed from loadDef (not owned)
    unsigned bytecodeSize = 0;               // in DWORDs
    // Translator output (filled by metal_shader.mm).
    char *mslSource = nullptr;               // malloc'd, null-terminated
    id<MTLLibrary> library = nil;
    id<MTLFunction> function = nil;
    // Reflection (from NxShaderInfo in the translator).
    uint64_t constMask[8] = {};              // which const registers are read
    uint32_t samplerMask = 0;
    unsigned samplerDim[20] = {};            // 0=unknown, 1=2D, 2=cube, 3=volume
    unsigned maxConst = 0;                   // highest const register referenced
    bool usesRelativeAddressing = false;
    unsigned unknownOps = 0;                 // skipped opcodes (correctness canary)
    bool compiled = false;
    bool compileFailed = false;
};

// Query (EVENT fence or OCCLUSION). Metal has no occlusion queries — see
// DESIGN.md §4. EVENT fences use command-buffer completion handlers.
struct MetalQuery {
    D3DQUERYTYPE type = D3DQUERYTYPE_EVENT;
    bool issued = false;
    bool signalled = false;
    uint64_t result = 0;                     // occlusion pixel count (or 0)
    dispatch_semaphore_t fence = nullptr;    // EVENT: signalled on completion
};

// Swap chain: wraps the CAMetalLayer. The backbuffer surface is a
// MetalSurface whose tex is the current drawable's texture.
struct MetalSwapChain {
    MetalDeviceState *state = nullptr;       // borrowed (owned by the device)
    MetalSurface backbuffer;                 // tex = drawable.texture (set per Present)
    unsigned width = 812, height = 375;
};

// ---------------------------------------------------------------------------
// Helpers (defined in the owning .mm file; declared here for cross-module use).
// ---------------------------------------------------------------------------
// Wrap a Metal-side object in a facade object (bridge pattern). The facade
// object's nxNative is set to `native`; nxDestroy deletes it.
// The registry (native pointer -> facade handle) lives in metal_factory.mm
// and is reached through Metal_Registry()/Metal_RegistryMutex() so this
// header stays the only place that knows the wrap discipline. Metal-side
// objects are plain structs with NO native refcount: AddRef/Release only
// move nxReferences, and on zero Release erases the registry entry and
// calls nxDestroy. Never call native->AddRef/Release — no such method
// exists on a Metal struct.
std::unordered_map<void *, IUnknown9Like *> &Metal_Registry();
std::mutex &Metal_RegistryMutex();

template <typename Native, typename Handle>
inline HRESULT Metal_Wrap(Native *native, Handle **output)
{
    // Adopt the native object (allocated with new by the Create* caller).
    std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
    auto found = Metal_Registry().find(native);
    if (found != Metal_Registry().end()) {
        ++found->second->nxReferences;
        *output = static_cast<Handle *>(found->second);
        return S_OK;
    }
    Handle *handle = new(std::nothrow) Handle;
    if (!handle) {
        // No native Release exists (plain struct) — delete it outright.
        delete native;
        return E_OUTOFMEMORY;
    }
    handle->nxNative = native;
    // nxDestroy deletes both the facade handle and the native struct it
    // wraps (the native has no owner besides this handle).
    handle->nxDestroy = [](IUnknown9Like *p) {
        auto *h = static_cast<Handle *>(p);
        delete static_cast<Native *>(h->nxNative);
        delete h;
    };
#ifdef NX_DXVK
    if constexpr (std::is_same_v<Handle, kisak_d3d9::IDirect3D9>) handle->nxKind = 2;
    else if constexpr (std::is_same_v<Handle, kisak_d3d9::IDirect3DDevice9>) handle->nxKind = 1;
    else handle->nxKind = 0;
#else
    handle->nxKind = 0;
#endif
    try {
        Metal_Registry().emplace(native, handle);
    } catch (const std::bad_alloc &) {
        Metal_Registry().erase(native);
        delete handle;
        delete native;
        return E_OUTOFMEMORY;
    }
    *output = handle;
    return S_OK;
}
// Unwrap: read nxNative from a facade object (null-safe).
template <typename Native, typename Handle>
inline Native *Metal_Unwrap(const Handle *handle)
{
    return handle ? static_cast<Native *>(handle->nxNative) : nullptr;
}

// Logging (mirror the bridge's [nx-dxvk] prefix style, but [nx-metal]).
void Metal_Log(const char *fmt, ...);

// Pipeline cache directory (Application Support/BO1/metal, mirroring the
// DXVK shader-cache location). Created by NX_MetalConfigure.
const char *Metal_CacheDir(void);

#endif // BAZOMBA_METAL_INTERNAL_H
