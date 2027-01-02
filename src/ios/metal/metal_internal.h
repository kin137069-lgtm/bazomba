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

#include <atomic>
#include <cstdint>
#include <mutex>
#include <new>
#include <type_traits>
#include <unordered_map>
#include <vector>

// The D3D9 facade (kisak_d3d9 namespace when NX_DXVK is defined — it MUST
// stay defined for Metal builds, see DESIGN.md §7).
// NOTE: do NOT define NX_DXVK_BRIDGE here. d3d9.h suppresses its
// `using namespace kisak_d3d9;` when that macro is defined (bridge
// convention — the bridge qualifies names explicitly), and this backend
// uses the D3D9 names unqualified, like the engine. Defining it broke the
// Phase 1 CI build (run 47963392878): every D3DFORMAT/IDirect3D* use in
// this header was an unknown type.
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
// OCCQ: real occlusion queries via MTLRenderPassDescriptor
// visibilityResultBuffer (counting mode). Kill switch: flip to 0 and
// ship +OCCQOFF — restores the always-visible stub + sun rect fallback.
#define METAL_OCCLUSION_QUERIES 1
struct MetalQuery;
struct MetalDeviceState {
    id<MTLDevice> device = nil;              // == layer.device (reused, not created)
    id<MTLCommandQueue> queue = nil;
    CAMetalLayer *layer = nil;               // borrowed from BO1View (not retained by us)
    id<CAMetalDrawable> drawable = nil;      // current frame's drawable (nil outside Present)
    id<MTLCommandBuffer> cmdBuf = nil;       // current frame's command buffer
    id<MTLRenderCommandEncoder> encoder = nil; // current render pass encoder (nil between passes)
    // ENCODE192: shared blit encoder on the frame command buffer.
    // Consecutive blits (resolve/depth-copy/edge paint) batch into
    // one encoder instead of interleaving blit/render/blit; ended by
    // Metal_EndRenderPass / Metal_BeginRenderPass / readback / Present.
    id<MTLBlitCommandEncoder> blitEncoder = nil;
    // ENCODE192: attachments the open render encoder was begun with,
    // so an EndScene-deferred encoder is only reused when the next
    // draw targets exactly the same surfaces/textures.
    IDirect3DSurface9 *encoderRT = nullptr;
    IDirect3DSurface9 *encoderDS = nullptr;
    id<MTLTexture> encoderColorTex = nil;
    id<MTLTexture> encoderDepthTex = nil;
    bool encoderDeferredEnd = false; // EndScene kept the pass open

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
    bool defaultsDone = false;               // FPS189: no per-draw hash-set lookup
    DWORD samplerState[20][32];              // [sampler][D3DSAMP_*]
    IDirect3DBaseTexture9 *boundTexture[20] = {}; // 16 PS + 4 VS samplers
    IDirect3DVertexBuffer9 *streamSource[4] = {};
    unsigned streamOffset[4] = {};
    unsigned streamStride[4] = {};
    IDirect3DIndexBuffer9 *indexBuffer = nullptr;
    IDirect3DVertexDeclaration9 *vertexDecl = nullptr;
    IDirect3DVertexShader9 *vertexShader = nullptr;
    IDirect3DPixelShader9 *pixelShader = nullptr;
    // PIPEKEY: identities captured at Set time (facade provably live);
    // pipeline key never dereferences a possibly-dangling facade.
    uint64_t vsIdentity = 0, psIdentity = 0, declIdentity = 0;
    uint32_t vsCompiled = 0, psCompiled = 0;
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
    bool firstBackbufferPass = true;         // linefix (N): true until the first
                                             // backbuffer pass of the frame begins;
                                             // reset in Metal_EndFrameBookkeeping

    // Current pipeline (cached; rebuilt when VS/PS/decl/RT/state changes).
    id<MTLRenderPipelineState> pipeline = nil;
    uint64_t pipelineKey = 0;                // hash of the pipeline inputs

    // Depth-stencil state cache (derived from render states).
    id<MTLDepthStencilState> depthStencilState = nil;
    uint64_t depthStencilKey = 0;

    // OCCQ: occlusion visibility results (uint64 slots, ring-allocated;
    // 8192 slots / <=83 issues per frame = ~98-frame reuse vs 3 command
    // buffers in flight, so a slot is never re-zeroed while counting).
    static constexpr uint32_t kVisSlots = 8192;
    id<MTLBuffer> visBuffer = nil;           // shared-storage result buffer
    uint32_t visSlotNext = 0;                // ring cursor, wraps at kVisSlots
    MetalQuery *openQuery[4] = {};           // BEGIN/END stack (nesting: pixel-cost)
    uint32_t openQuerySlot[4] = {};
    unsigned openQueryDepth = 0;
    bool visBufferInPass = false;            // current pass descriptor carries visBuffer
    bool visBufferFailed = false;            // creation failed once; never retry/log again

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
    // Persistent CPU shadow for VOLUME textures only (s11 fix, 2026-12-09):
    // LockBox returns a pointer into this buffer and UnlockBox uploads
    // from it WITHOUT freeing it, so a later lock sees the preserved
    // contents — D3D9 MANAGED semantics. Without it, RB_PatchModelLighting's
    // partial 4x4x4-block writes left the rest of the 1 MB model-lighting
    // volume as heap garbage, which the shader squared into rainbow
    // colours (probediag convicted s11). Single buffer keyed by
    // (level, size): the only volume the engine partially updates is the
    // model-lighting volume (level 0, 1 level); every other volume is
    // fully written on each lock (image load), so reallocating on a
    // level change is safe. calloc'd (zero = black light, not garbage).
    void *volumeShadow = nullptr;
    size_t volumeShadowSize = 0;
    unsigned volumeShadowLevel = 0;
    // For render-target / depth textures the MTLTexture is created at
    // CreateTexture time (not lazily); for sampled textures it is created
    // on first UnlockRect once the format/dimensions are known.
    bool gpuCreated = false;
    // Device that owns the MTLTexture (filled by the draws agent's
    // CreateTexture/CreateVolumeTexture/CreateCubeTexture from
    // Metal_DeviceState(this)->device; UnlockRect falls back to
    // MTLCreateSystemDefaultDevice() if still nil). ARC owns the
    // MTLTexture itself; this pointer is borrowed, not retained by us
    // beyond the ARC reference the texture holds.
    id<MTLDevice> device = nil;
    // Destructor frees a still-locked staging buffer (destroy-while-
    // locked); defined in metal_texture.mm. Never frees the MTLTexture
    // (ARC releases it when the struct is deleted).
    // PROBES1 P8 (metalsum): bytes this texture contributed to
    // g_metalMemTexBytes (set in Metal_CreateGPUTexture, subtracted
    // in ~MetalTexture). 0 for stack/view aliases — never derive the
    // subtraction from tex.allocatedSize (tmp alias underflow).
    uint64_t countedTexBytes = 0;
    ~MetalTexture();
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
    // Device that owns tex (filled by the draws agent's
    // CreateRenderTarget/CreateDepthStencilSurface/
    // CreateOffscreenPlainSurface from Metal_DeviceState(this)->device).
    // Borrowed pointer; the MTLTexture holds the ARC reference.
    id<MTLDevice> device = nil;
    DWORD usage = 0; // D3DUSAGE_* from creation (0 if not recorded)
    // Persistent CPU readback buffer written by Metal_GetRenderTargetData
    // (metal_target.mm). LockRect returns this buffer (not a fresh malloc)
    // while it exists, so screenshots/readback survive UnlockRect.
    // Freed by the destructor below.
    void *readbackBits = nullptr;
    size_t readbackSize = 0;
    unsigned readbackPitch = 0;
    // Parent texture for surfaces from GetSurfaceLevel/GetCubeMapSurface
    // (non-owning; the parent texture outlives the surface in engine use).
    // UnlockRect uploads surface staging into the parent at this
    // level/face. Null for standalone surfaces.
    MetalTexture *parentTexture = nullptr;
    // BOUNDFIX: owning ref on the parent texture FACADE (GetSurfaceLevel/
    // GetCubeMapSurface AddRef `this`). Released via the deferred-release
    // queue from nxDestroy/Wrap-OOM — never directly there, because both
    // run under the registry mutex and Release re-takes it (deadlock).
    // Null for standalone/diag/backbuffer surfaces.
    IDirect3DBaseTexture9 *parentHandle = nullptr;
    unsigned parentLevel = 0, parentFace = 0;
    // Destructor frees readbackBits only; MTL objects are ARC-released.
    // Defined in metal_texture.mm.
    // PROBES1 P8 (metalsum): bytes this surface contributed to
    // g_metalMemRtBytes (set ONLY in Metal_InitSurfaceTexture,
    // subtracted in ~MetalSurface). 0 for parent-linked surfaces,
    // views and the backbuffer placeholder (drawable texture).
    uint64_t countedRtBytes = 0;
    ~MetalSurface();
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
    // Device that owns the ring buffers (filled by the draws agent's
    // CreateVertexBuffer/CreateIndexBuffer from
    // Metal_DeviceState(this)->device; Lock falls back to
    // MTLCreateSystemDefaultDevice() if still nil). Borrowed pointer.
    // NOTE: lockPtr aliases ring-buffer storage (never malloc'd) and
    // the MTLBuffers are ARC-released.
    id<MTLDevice> device = nil;
    // PROBES1 P8 (metalsum): bytes/slots this buffer contributed to
    // g_metalMemBufBytes/Count (added at each ring/static assign,
    // subtracted by ~MetalBuffer). The buf alias of a ring slot is
    // never counted separately.
    uint64_t countedBufBytes = 0;
    unsigned countedBufSlots = 0;
    ~MetalBuffer(); // PROBES1 P8: counter subtraction only (metal_buffer.mm)
};

// Vertex declaration: the D3DVERTEXELEMENT9 array + the Metal vertex
// descriptor derived from it.
struct MetalVertexDecl {
    D3DVERTEXELEMENT9 elements[64];
    unsigned count = 0;
    MTLVertexDescriptor *vertexDesc = nil;   // built at creation
    uint64_t contentHash = 0; // PIPEKEY: FNV over elements
    // FPS189: derived once in Metal_BuildVertexDescriptor. The draw
    // path used to re-read MTLVertexDescriptor layouts/attributes
    // (93 ObjC descriptor accesses) on every draw.
    unsigned summedStride[3] = {0, 0, 0};
    unsigned streamMask = 0;     // streams named by any element
    unsigned attrStreamMask = 0; // streams referenced by an attribute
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
    // HITVEIL4: colour plumbing captured at translate time (mslSource
    // is freed after compile by SHADERMEM, so draw-time strstr probes
    // always read 0 — hitveil3 was blind). VS: reads COLOR attr /
    // writes COLOR varying; PS: reads COLOR varying.
    bool colorIn = false;
    bool colorOut = false;
    unsigned unknownOps = 0;                 // skipped opcodes (correctness canary)
    bool compiled = false;
    bool compileFailed = false;
    uint64_t contentHash = 0; // PIPEKEY: bytecode+stage hash
    uint64_t uniqueId = 0;    // PIPEKEY: never-reused per-object id
    // PROBES1 P8 (metalsum): CPU bytes this shader contributed to
    // g_metalMemCpuShaderBytes (owned bytecode copy + mslSource),
    // kept exact by Metal_SyncShaderCpuCountLocked (metal_shader.mm).
    uint64_t countedCpuBytes = 0;
    // PROBES1 P8: 0 = no live library held, 1 = counted in
    // g_metalMemLibCount. (No archive-function kind: ARCHIVEFIX2 has
    // no per-shader archive retrieval; archive numbers come from the
    // existing g_pipelineArchive* counters, never duplicated.)
    int countedLibKind = 0;
};

// Query (EVENT fence or OCCLUSION). OCCQ: occlusion uses the render
// pass visibility result buffer in counting mode (metal_query.mm).
// EVENT fences complete immediately.
struct MetalQuery {
    D3DQUERYTYPE type = D3DQUERYTYPE_EVENT;
    bool issued = false;
    bool signalled = false;
    uint64_t result = 0;                     // occlusion pixel count (or 0)
    dispatch_semaphore_t fence = nullptr;    // EVENT: signalled on completion
    MetalDeviceState *state = nullptr;       // OCCQ borrowed; set in CreateQuery
    uint32_t slot = 0xFFFFFFFFu;             // OCCQ ring slot of current issue
    id<MTLCommandBuffer> queryCmdBuf = nil;  // OCCQ buffer holding END (retained)
    bool resultReady = false;                // OCCQ count latched in result
    double getDataFirstPollMs = 0;           // OCCQ bounded-spin clock
    IDirect3DQuery9 *facade = nullptr;       // BOUNDFIX: set in CreateQuery;
                                             // open-query stack AddRefs it
                                             // on BEGIN, Releases on END-remove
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

// Frees a shader's owned bytecode copy + MSL source (metal_shader.mm).
// Called from the nxDestroy lambda in Metal_Wrap below for MetalShader
// handles only — without it the ~4 KB/shader owned copy leaks on shader
// destroy. Declared here (before Metal_Wrap) because the lambda uses it.
void Metal_FreeShader(MetalShader *sh);

// BOUNDFIX deferred release (metal_factory.mm): queue a facade handle for
// Release OUTSIDE the registry mutex. nxDestroy and Metal_Wrap's OOM paths
// run under that mutex, so a nested Release there would deadlock on the
// non-recursive mutex. Drained at PresentPassSetup/SetRenderTarget/
// SetDepthStencilSurface entry (render thread, no locks held).
void Metal_QueueDeferredRelease(IUnknown9Like *handle);
void Metal_DrainDeferredReleases(void);
// BOUNDFIX singleton immortal ref (metal_factory.mm): one extra AddRef per
// native, ever, so the backbuffer placeholder / swap chain facade can
// never Release to zero and delete the native under its file-static.
void Metal_TakeImmortalRefOnce(void *native, IUnknown9Like *handle);

template <typename Native, typename Handle>
inline HRESULT Metal_Wrap(Native *native, Handle **output)
{
    // Adopt the native object (allocated with new by the Create* caller).
    std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
    auto found = Metal_Registry().find(native);
    if (found != Metal_Registry().end()) {
        __atomic_add_fetch(&found->second->nxReferences, 1, __ATOMIC_ACQ_REL); // FPS201
        *output = static_cast<Handle *>(found->second);
        return S_OK;
    }
    Handle *handle = new(std::nothrow) Handle;
    if (!handle) {
        // No native Release exists (plain struct) — delete it outright.
        // DEDUPHARDEN/BOUNDFIX: run the same owned-resource cleanup as
        // nxDestroy first (shader bytecode/MSL + P8 counts; surface
        // parent ref via the deferred queue — registry mutex is held).
        if constexpr (std::is_same_v<Native, MetalShader>)
            Metal_FreeShader(static_cast<MetalShader *>(native));
        if constexpr (std::is_same_v<Native, MetalSurface>) {
            auto *surf = static_cast<MetalSurface *>(native);
            if (surf->parentHandle)
                Metal_QueueDeferredRelease(surf->parentHandle);
            surf->parentHandle = nullptr;
        }
        delete native;
        return E_OUTOFMEMORY;
    }
    handle->nxNative = native;
    // nxDestroy deletes both the facade handle and the native struct it
    // wraps (the native has no owner besides this handle). Shaders own a
    // malloc'd bytecode copy + MSL source — free those first (MetalShader
    // only; the if constexpr discards the call for every other type).
    handle->nxDestroy = [](IUnknown9Like *p) {
        auto *h = static_cast<Handle *>(p);
        if constexpr (std::is_same_v<Native, MetalShader>)
            Metal_FreeShader(static_cast<MetalShader *>(h->nxNative));
        if constexpr (std::is_same_v<Native, MetalSurface>) {
            // BOUNDFIX: parent ref released deferred — nxDestroy runs
            // under the registry mutex (Release), a direct parent
            // Release here would re-take it and deadlock.
            auto *surf = static_cast<MetalSurface *>(h->nxNative);
            if (surf->parentHandle)
                Metal_QueueDeferredRelease(surf->parentHandle);
            surf->parentHandle = nullptr;
        }
        if constexpr (std::is_same_v<Native, MetalDeviceState>) {
            // BOUNDFIX: slot refs (bound textures/streams/index/decl/
            // shaders/RT/DS + open-query stack) released deferred for
            // the same mutex reason; drained at next Present/Set.
            auto *st = static_cast<MetalDeviceState *>(h->nxNative);
            for (auto *t : st->boundTexture)
                if (t) Metal_QueueDeferredRelease(t);
            for (auto *vb : st->streamSource)
                if (vb) Metal_QueueDeferredRelease(vb);
            if (st->indexBuffer) Metal_QueueDeferredRelease(st->indexBuffer);
            if (st->vertexDecl) Metal_QueueDeferredRelease(st->vertexDecl);
            if (st->vertexShader) Metal_QueueDeferredRelease(st->vertexShader);
            if (st->pixelShader) Metal_QueueDeferredRelease(st->pixelShader);
            if (st->renderTarget) Metal_QueueDeferredRelease(st->renderTarget);
            if (st->depthStencil) Metal_QueueDeferredRelease(st->depthStencil);
            for (unsigned i = 0; i < st->openQueryDepth && i < 4; ++i)
                if (st->openQuery[i] && st->openQuery[i]->facade)
                    Metal_QueueDeferredRelease(st->openQuery[i]->facade);
        }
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
        // DEDUPHARDEN/BOUNDFIX: same cleanup as the handle-OOM path.
        if constexpr (std::is_same_v<Native, MetalShader>)
            Metal_FreeShader(static_cast<MetalShader *>(native));
        if constexpr (std::is_same_v<Native, MetalSurface>) {
            auto *surf = static_cast<MetalSurface *>(native);
            if (surf->parentHandle)
                Metal_QueueDeferredRelease(surf->parentHandle);
            surf->parentHandle = nullptr;
        }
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

// OCCQ: end the current render pass without committing (metal_target.mm;
// GetData's FLUSH path commits the query buffer itself).
void Metal_EndRenderPass(MetalDeviceState *state);
// OCCQ kill switch, ready-aware: 1 only when compiled in AND the
// visibility buffer exists. Engine (rb_sky) reads it to choose the real
// query path vs the rect fallback.
extern "C" int Metal_OcclusionQueriesEnabled(void);

// Build Q: current device state, for the UIKit side (layoutSubviews /
// foreground handlers) to call Metal_SetDrawableSize without a D3D9 handle.
// Stored at CreateDevice time (metal_factory.mm); nullptr before the device
// exists. Also the frame index (for the FPS tick) and the drawable
// invalidator (drop a stale drawable after background/foreground).
MetalDeviceState *Metal_GetCurrentDeviceState(void);
void Metal_SetCurrentDeviceState(MetalDeviceState *state);
void Metal_SetDrawableSize(MetalDeviceState *state);
void Metal_InvalidateDrawable(void);
unsigned Metal_GetFrameIndex(void);
// Black-gap snapshot (6h round): per-frame draw count for the frame just
// ended, snapshotted in Metal_EndFrameBookkeeping before the counters
// reset. Read by IOS_UpdateButtonVisibility (ios_main.mm) with a 500-draw
// threshold — the latch that keeps menu controls hidden on black frames.
unsigned Metal_GetLastFrameDraws(void);
// Build Q (linefix3): set by Metal_BeginRenderPass (metal_target.mm) when a
// backbuffer pass runs; cleared in Metal_EndFrameBookkeeping. The Present
// gate uses this (not s_frameHadPass, which any offscreen pass sets), so
// offscreen-only frames still get the black drawable clear.
extern bool s_frameHadBackbufferPass;
// Build Q (lineprobe): mirror the verdict into ios-diag.log so the parent
// can verify from ios-diag.log alone (ios_diag.h).
extern "C" void IOS_DiagNote(const char *fmt, ...);

// Draw-submission diagnostic counter: called from Metal_Present
// (metal_present.mm) after each command-buffer commit.
void Metal_NotePresentCommit(void);

// Pipeline cache directory (Documents/BO1/metal, next to the game data
// — persistent across app deletion, unlike the old Library/Application
// Support location). Created by NX_MetalConfigure.
const char *Metal_CacheDir(void);

// Force the session binary archive to disk now (metal_shader.mm).
// FILLHARDEN: returns true iff nothing is dirty afterwards (serialize
// succeeded, or there was nothing to write); false when dirty adds are
// still only in memory (serialize failed, or a forced flush was skipped
// by the failure backoff). Zone done-marking gates on this so a zone is
// never marked done over unpersisted pipelines.
bool Metal_FlushShaderCache(void);

// Phase 3 (shader pre-warm): cumulative Metal_CompileShader counters
// (metal_shader.mm). `compiled` counts every compile call (source-cache
// hit or miss); `distinct` counts distinct shader hashes seen this
// session (the true whole-game census — one hash per unique DXBC
// stream, however many materials/zones reference it);
// `srcCacheHits`/`srcCacheMisses` split `compiled`; `failed` counts
// compiles that returned false; `totalMs` is the summed
// newLibraryWithSource time. Updated under the compile mutex; a
// snapshot is diagnostic-only (a torn read skews a number, never
// crashes) — the pre-warm snapshots before/after each zone for its
// per-zone prewarmsum: line.
struct MetalShaderCompileStats {
    unsigned compiled = 0;
    unsigned distinct = 0;
    unsigned srcCacheHits = 0;
    unsigned srcCacheMisses = 0;
    unsigned failed = 0;
    double totalMs = 0.0;
    unsigned archiveHits = 0; // ARCHIVEFIX2: PIPELINES served from the persisted binary archive (fail-on-miss attempt succeeded; backend compile skipped)
    unsigned archiveMisses = 0; // ARCHIVEFIX2: pipeline archive misses (fail-on-miss attempt failed; created normally + added)
    unsigned archiveAdds = 0; // ARCHIVEFIX2: pipelines added via addRenderPipelineFunctionsWithDescriptor
    unsigned archiveAddFails = 0; // ARCHIVEFIX2: archive adds that failed (pipeline itself still created)
    unsigned fnCacheHits = 0; // ONBUILD: hash->function dedup cache hits (source compile skipped)
    unsigned fnCacheEvicts = 0; // ONBUILD: dedup-cache evictions (LRU cap + memory-warning evict-all)
    unsigned fnCacheSize = 0; // ONBUILD: dedup-cache entries resident now (cap 3072)
    unsigned fnCacheVerifyFails = 0; // DEDUPHARDEN: hash2/tokenCount/device mismatches (treated as miss, entry evicted)
    unsigned fnCachePeak = 0; // DEDUPHARDEN: peak retained dedup-cache entries this session (retention counter)
    unsigned archiveDirty = 0; // FILLHARDEN: adds not yet serialized (primary + -b)
    double archiveAddMs = 0.0; // ONBUILD: summed miss-path pipeline create+archive-add ms
    double archiveAddMaxMs = 0.0; // ONBUILD: slowest single miss-path create+add ms
};
void Metal_GetShaderCompileStats(MetalShaderCompileStats *out);

// PROBES1 P8 (metalsum, 2026-12-11): live Metal memory breakdown for
// the map-load climb discriminator. Counters are maintained at the
// alloc/release points in the owning files (never by walking the
// registry at emit time — unsafe) and read relaxed-atomic at emit;
// a torn snapshot skews a number, never crashes. Byte counters use
// MTLResource.allocatedSize captured at assign time and the matching
// per-object counted*Bytes field for subtraction, so views, aliases
// and the drawable never underflow the totals. Pipeline-archive
// hit/miss/add numbers are NOT duplicated here: Metal_GetMemStats
// reads the existing g_pipelineArchive* atomics via
// Metal_GetArchiveCounts (metal_shader.mm).
extern std::atomic<uint64_t> g_metalMemTexBytes;    // metal_texture.mm
extern std::atomic<unsigned> g_metalMemTexCount;    // metal_texture.mm
extern std::atomic<uint64_t> g_metalMemRtBytes;     // metal_texture.mm (assign in metal_target.mm)
extern std::atomic<unsigned> g_metalMemRtCount;     // metal_texture.mm
extern std::atomic<uint64_t> g_metalMemBufBytes;    // metal_device.mm (assigns in metal_buffer.mm + scratch)
extern std::atomic<unsigned> g_metalMemBufCount;    // metal_device.mm (ring/static slots only)
extern std::atomic<uint64_t> g_metalMemConstBytes;  // metal_device.mm (const ring slots)
extern std::atomic<unsigned> g_metalMemPipeCount;   // metal_device.mm
extern std::atomic<unsigned> g_metalMemPipeEvicted; // metal_device.mm (mirror of s_pipelineEvicted)
extern std::atomic<unsigned> g_metalMemSamplerCount;// metal_device.mm
extern std::atomic<unsigned> g_metalMemLibCount;    // metal_shader.mm (live MetalShaders holding a library)
extern std::atomic<unsigned> g_metalMemFnCacheCount;// metal_shader.mm (dedup-cache entries holding libraries)
extern std::atomic<uint64_t> g_metalMemCpuShaderBytes; // metal_shader.mm
extern std::atomic<uint64_t> g_metalMemStagingBytes;   // metal_texture.mm (+ readback in metal_target.mm)
struct MetalMemStats {
    uint64_t texBytes = 0;    unsigned texCount = 0;
    uint64_t rtBytes = 0;     unsigned rtCount = 0;
    uint64_t bufBytes = 0;    unsigned bufCount = 0;
    uint64_t constBytes = 0;
    unsigned pipeCount = 0, pipeEvicted = 0, samplerCount = 0;
    unsigned libCount = 0, fnCacheCount = 0; // libCount = live shader HOLDERS of a library, not distinct libraries (DEDUPHARDEN annotation)
    unsigned boundRepl = 0, boundSame = 0, danglingTex = 0; // BOUNDFIX slot counters
    unsigned fnCacheVerifyFails = 0; // DEDUPHARDEN
    unsigned archiveHits = 0, archiveMisses = 0;
    unsigned archiveAdds = 0, archiveAddFails = 0;
    long long archiveFileBytes = -1; // bytes (both archive files); -1 = none
    uint64_t cpuShaderBytes = 0, stagingBytes = 0;
};
void Metal_GetMemStats(MetalMemStats *out); // metal_device.mm
// Archive file size in bytes, -1 when absent (metal_shader.mm; stat
// only, no g_shaderMutex — the paths are stable after cache-dir setup).
long long Metal_ShaderArchiveFileBytes(void);
// Existing g_pipelineArchive* counters, read relaxed (metal_shader.mm).
void Metal_GetArchiveCounts(unsigned *hits, unsigned *misses,
                            unsigned *adds, unsigned *addFails);
unsigned Metal_FnCacheVerifyFails(void); // DEDUPHARDEN, lock-free

// ONBUILD (2026-12-11, one-build-at-first-launch): hash->function dedup
// cache controls + background precompile entry (metal_shader.mm).
// Metal_EvictFunctionCache drops every cached library/function (memory
// warning); it never blocks the caller on an in-flight compile — if the
// compile mutex is busy it defers to the next compile. Shaders already
// compiled keep their own function references; only the dedup shortcut
// is lost, so eviction can never break a live draw.
void Metal_EvictFunctionCache(void);
// PIPECACHE (2026-12-11): request a pipeline-cache trim to 300
// entries (memory warning). Sets an atomic flag; the render thread
// performs the eviction in Metal_EnsurePipeline. Never blocks.
void Metal_TrimPipelineCache(void);
// RAMCAP2300: emergency-release retained prior binary archives on
// memory warning; logs footprint before/after. Never blocks caller.
void Metal_ReleasePriorArchives2300(const char *reason);
// FPS243MEM building backpressure (metal_shader.mm)
extern "C" unsigned Metal_SerializeQueueDepth243(void);
extern "C" unsigned Metal_WaitSerializeDrain243(unsigned maxDepth, unsigned timeoutMs);
// BGRETURN: presented-frame counter (addPresentedHandler), beside
// Metal_GetFrameIndex (present attempts). Divergence = dropped /
// unpresented frames (the 1 fps proof).
unsigned Metal_GetPresentedFrameCount(void);
// Compile one shader by content hash from the persistent source cache
// into the dedup cache (no MetalShader object needed). Returns true when
// the function is resident afterwards (already cached counts). Used by
// the launch background precompiler (metal_prewarm.mm); safe from a
// worker thread, no overlay, fail-open on a missing source/.info file.
bool Metal_PrecompileShaderHash(uint64_t hash, bool isPixel, id<MTLDevice> device);
// As above, plus hand back the resident MTLFunction (journal replay
// builds pipelines for hashes no loaded material references).
bool Metal_FunctionForHash(uint64_t hash, bool isPixel, id<MTLDevice> device,
                           id<MTLFunction> *outFunction);
// Compile-burst log context ("menu" | "loading" | "game" + map name).
// Set by whoever knows the engine state; default menu/-. The burst
// tracker in metal_shader.mm only reads it for its log line.
void Metal_SetCompileContext(const char *context, const char *mapName);

// LOADFIX (2026-12-10): archive-only mode for the deferred frontend
// warm-up. ARCHIVEFIX2: per-shader archive retrieval does not exist
// (entry points cannot be stored individually), so when set,
// Metal_CompileShader SKIPS every shader (returns false without
// compiling, without marking it failed; it compiles on demand later,
// with the progress overlay if it stalls). The warm-up builds 0 and
// logs so — it can never stall a frame on a source compile.
void Metal_SetShaderArchiveOnly(bool archiveOnly);

// Phase 3 (shader pre-warm): sweep every game zone once, compiling
// each material shader it contains, and persist the MSL source cache
// plus a manifest/marker in the Metal cache dir so later launches skip
// the sweep. Runs on the engine thread from Com_Init (after the
// frontend loads); safe-fails to "game starts exactly as today" on
// any error — a zone that cannot load is recorded failed and never
// retried, and no marker is written until every zone is done.
// Implemented in metal_prewarm.mm.
extern "C" void Metal_PrewarmAllZones(void);

// Session binary archive (metal_shader.mm): the persisted MTLBinaryArchive
// for this device, created in memory when no archive file exists yet or
// loaded from it when one does. Returns nil when unavailable — callers must
// tolerate nil (only set desc.binaryArchives when non-nil).
id<MTLBinaryArchive> Metal_GetShaderArchive(id<MTLDevice> device);

// ARCHIVEFIX2 (metal_shader.mm): create a render pipeline through the
// binary archive — fail-on-binary-archive-miss first attempt when the
// archive was loaded from disk (proven hit/miss counting), normal
// creation + addRenderPipelineFunctionsWithDescriptor on a miss,
// throttled serialize. Metal_BuildPipeline's only creation call.
// Archive failures never fail the pipeline.
id<MTLRenderPipelineState> Metal_CreateRenderPipeline(id<MTLDevice> device,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      NSError **outError);

// LOADFIX (2026-12-10): deferred frontend warm-up — runs
// DB_BuildLoadedTechniqueSets once, the first time the frontend map is
// actually loaded (the marker-valid warm-up in Metal_PrewarmAllZones
// runs at Com_Init return, before the `map frontend` command has
// executed, so it found 0 technique sets). Called from the WinMain
// frame loop after Com_Frame(); no-op until the warm-up is pending and
// the frontend's technique sets are registered. Implemented in
// metal_prewarm.mm.
extern "C" void Metal_MaybeWarmupFrontend(void);

// ===========================================================================
// BEGIN one-build archive-fill block (2026-12-11, FINDINGS-20261211-
// onebuild-archive.md §2/§5.3/§8.1/§8.3/§8.5/§9) — pipeline-descriptor
// extraction + descriptor journal + midgamebuild log. Kept as one
// delimited block at end of file to ease merge with the stats worker's
// edits elsewhere in this header. Implemented in metal_device.mm.
// ===========================================================================

// Shared pipeline-descriptor construction: the ONE place a
// MTLRenderPipelineDescriptor is built, used by real draws
// (Metal_BuildPipeline) and by archive-fill synthesis
// (metal_prewarm.mm), so a synthesized descriptor can never drift from
// the descriptor a real draw of the same pass builds — the binary
// archive matches on exact descriptor equality (§2).
//
// Contract for callers:
// - vs/ps are compiled MTLFunctions; decl is a built MetalVertexDecl
//   (vertexDesc non-nil). Returns nil if any of those is missing.
// - strides[3] are the SetStreamSource strides for streams 0..2 (real
//   path: live streamStride[]; synthesis: the §3 draw-class triple).
//   Inside: a stride is applied only when both it and the decl's summed
//   layout stride are non-zero, and any layout stride no attribute
//   references is cleared (VDESCFIX) — identical to the pre-extraction
//   Metal_BuildPipeline behaviour.
// - colorFmt/depthFmt are MTLPixelFormats. colorFmt == Invalid means
//   "no colour attachment" (depth prepass / shadowmap); it is NOT
//   resolved to the drawable format here (the real path resolves its
//   backbuffer placeholder before calling). A depth format passed as
//   colorFmt is normalized to Invalid inside. depthFmt == Invalid
//   means no depth/stencil attachment; stencil format follows depthFmt
//   when it has stencil.
// - Blend: srcRGB/dstRGB/opRGB/srcA/dstA/opA are D3DBLEND/D3DBLENDOP
//   enum values, with the alpha half ALREADY resolved by the caller
//   (separate-alpha off, or stateBits alpha blendOp == 0, means the
//   caller passes alpha := RGB). Normalization inside: when
//   !blendEnable the factors/ops are written canonical One/Zero/Add
//   for RGB and alpha, so stale render-state history can never split
//   one material pass into two archive descriptors (§2 trap 1).
// - colorWriteMask is the D3D mask (bit0 R, bit1 G, bit2 B, bit3 A).
// The returned descriptor has binaryArchives unset; the caller sets it
// (Metal_GetShaderArchive) before Metal_CreateRenderPipeline.
MTLRenderPipelineDescriptor *Metal_MakePipelineDescriptor(
    id<MTLFunction> vs, id<MTLFunction> ps, MetalVertexDecl *decl,
    const unsigned strides[3], MTLPixelFormat colorFmt, MTLPixelFormat depthFmt,
    bool blendEnable, DWORD srcRGB, DWORD dstRGB, DWORD opRGB,
    DWORD srcA, DWORD dstA, DWORD opA, DWORD colorWriteMask);

// Descriptor journal (§5.3): every archive-miss pipeline build in the
// real path appends its NORMALIZED tuple (post blend canonicalization,
// post depth-format->color-Invalid, effective strides after
// unused-stream clearing) as one line to
// <Metal_CacheDir()>/journal-msl5.txt, deduped against an in-memory set
// loaded from that file on first use. The fill pass replays these
// tuples first — exact real variants, including non-material shaders
// (Bink/MJPEG) enumeration cannot reach.
//
// Journal line format (v1, space-separated key=value, one tuple/line):
//   v1 vs=%016llx ps=%016llx decl=%016llx
//      elems=<count>:<Stream,Offset,Type,Method,Usage,UsageIndex;>...
//      strides=<s0>,<s1>,<s2> color=<MTLPixelFormat> depth=<MTLPixelFormat>
//      blend=<enable>,<srcRGB>,<dstRGB>,<opRGB>,<srcA>,<dstA>,<opA>
//      writeMask=<D3D mask> tech=<int> pass=<int>
//      material=<name, spaces written as '_'> map=<name, ditto>
// vs/ps are MetalShader.contentHash, decl is MetalVertexDecl.contentHash;
// elems carries the full D3DVERTEXELEMENT9 array so replay can rebuild
// the MetalVertexDecl even when no loaded material references it.
// Replaying a tuple = look up MTLFunctions by vsHash/psHash, rebuild a
// MetalVertexDecl from declElements, then Metal_MakePipelineDescriptor
// with the tuple fields verbatim (normalization is idempotent) +
// Metal_CreateRenderPipeline; release the pipeline, do not cache it.
struct MetalJournalTuple {
    uint64_t vsHash = 0;        // MetalShader.contentHash (vertex)
    uint64_t psHash = 0;        // MetalShader.contentHash (pixel)
    uint64_t declHash = 0;      // MetalVertexDecl.contentHash
    uint32_t declCount = 0;     // valid entries in declElements
    D3DVERTEXELEMENT9 declElements[64] = {};
    unsigned strides[3] = {};   // effective strides (post clearing)
    uint32_t colorFmt = 0;      // MTLPixelFormat, post depth->Invalid rule
    uint32_t depthFmt = 0;      // MTLPixelFormat
    bool blendEnable = false;
    DWORD srcRGB = 0, dstRGB = 0, opRGB = 0; // D3DBLEND/D3DBLENDOP, canonical if !blendEnable
    DWORD srcA = 0, dstA = 0, opA = 0;       // resolved alpha half, ditto
    DWORD writeMask = 0;        // D3D colour write mask (bits R,G,B,A)
    int techType = -1;          // technique type at build time (-1 unknown)
    int passIndex = -1;         // pass index at build time (-1 unknown)
    char material[64] = {};     // material name at build time ("?" unknown)
    char map[64] = {};          // mapname dvar at build time ("?" unknown)
};

// Rebuild a MetalVertexDecl from a serialized element array (journal
// replay): copies elements/count, recomputes contentHash exactly as
// CreateVertexDeclaration does, and builds vertexDesc. Caller owns the
// struct (stack or heap; vertexDesc is ARC-retained by the struct
// field). Implemented in metal_device.mm.
void Metal_BuildVertexDeclFromElements(MetalVertexDecl *decl,
                                       const D3DVERTEXELEMENT9 *elements,
                                       unsigned count);

// Load + parse the whole journal. On success returns the tuple count
// (>= 0) and *out points at a malloc'd array of that many tuples the
// CALLER frees with free(). Returns 0 with *out == nullptr when the
// journal does not exist yet / is empty / cannot be read. Malformed
// lines are skipped. Implemented in metal_device.mm.
int Metal_LoadDescriptorJournal(MetalJournalTuple **out);

// Fill/sweep gate for the §9 midgamebuild log: while true, archive-miss
// pipeline builds in the real path still journal but do NOT emit
// midgamebuild lines (builds during first-launch sweep/fill are the
// building itself, not a miss). The prewarm/fill owner MUST bracket its
// sweep/fill with Metal_SetArchiveFillActive(true/false). Default false.
void Metal_SetArchiveFillActive(bool active);
bool Metal_ArchiveFillActive(void);
// ALLOCFIX: lazy shader compile counters (metal_device.mm).
void Metal_LazyShaderStats(unsigned *deferred, unsigned *onUse, unsigned *eager);

// Cumulative midgamebuild pipeline lines emitted this session (§9 n=).
unsigned Metal_MidgameBuildCount(void);

// Current material for §9 logs, written by R_SetupPass (r_shade.cpp
// §8.5: name pointer + ints, no string copy; the pointer is the
// material's own info.name and is only read at log time on the render
// thread). Defined in r_shade.cpp; declared here so metal_device.mm
// can read them. techType/passIndex are -1 until the first R_SetupPass.
extern const char *g_metalCurrentMaterialName;
extern int g_metalCurrentTechType;
extern int g_metalCurrentPassIndex;
extern int g_metalCurrentVertDeclType; // COVERAGE probe
// LOGSYS (2026-12-11, Hamza: logs that prove future fixes alone):
// cumulative cause counters diffed per frame for framespike:.
#include <atomic>
extern std::atomic<uint64_t> g_logPresentWaitUs;
extern std::atomic<uint64_t> g_logSerializeUsTotal;
extern std::atomic<uint64_t> g_logPipeBuildUs;
// DROP245 (build 245, cause logging only): split of present wait.
extern std::atomic<uint64_t> g_logFrameSlotWaitUs245;
extern std::atomic<uint64_t> g_logDrawableWaitUs245;
uint64_t Metal_ArchiveAddUs245(void); // lock-free, metal_shader.mm
extern "C" void Metal_DropCause245Counts(unsigned out[6], unsigned *total,
                                         double *worstUnexplainedMs);
void Metal_GetPipelineCacheCounts(unsigned *hit, unsigned *miss,
                                  unsigned *evict, unsigned *distinct,
                                  unsigned *size, unsigned *cap);
void Metal_SessionSummaryLog(const char *event);
extern "C" int IOS_AppInBackground(void); // BGRETURN (ios_main.mm)
extern "C" int IOS_AppInactive262(void); // nc262
extern "C" int IOS_RenderGate389(void); //389 portrait/geometry render gate
extern "C" void IOS_Gate389Counts(unsigned*out); //389 closes,opens,closed
extern "C" unsigned Metal_Nc262Gated(void); // nc262
extern "C" void IOS_MetalHWViewport(unsigned *x, unsigned *y,
                                    unsigned *w, unsigned *h);
// COVERAGE (2026-12-11): journal replay into the pipeline cache on
// map change (metal_device.mm), called per frame from win_main.
extern "C" void Metal_MaybeJournalReplay(void);

// ===========================================================================
// END one-build archive-fill block
// ===========================================================================

#endif // BAZOMBA_METAL_INTERNAL_H
