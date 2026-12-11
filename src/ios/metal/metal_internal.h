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
    unsigned parentLevel = 0, parentFace = 0;
    // Destructor frees readbackBits only; MTL objects are ARC-released.
    // Defined in metal_texture.mm.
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
    // NOTE: no destructor is needed here — lockPtr aliases ring-buffer
    // storage (never malloc'd) and the MTLBuffers are ARC-released.
    id<MTLDevice> device = nil;
};

// Vertex declaration: the D3DVERTEXELEMENT9 array + the Metal vertex
// descriptor derived from it.
struct MetalVertexDecl {
    D3DVERTEXELEMENT9 elements[64];
    unsigned count = 0;
    MTLVertexDescriptor *vertexDesc = nil;   // built at creation
    uint64_t contentHash = 0; // PIPEKEY: FNV over elements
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
    uint64_t contentHash = 0; // PIPEKEY: bytecode+stage hash
    uint64_t uniqueId = 0;    // PIPEKEY: never-reused per-object id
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

// Frees a shader's owned bytecode copy + MSL source (metal_shader.mm).
// Called from the nxDestroy lambda in Metal_Wrap below for MetalShader
// handles only — without it the ~4 KB/shader owned copy leaks on shader
// destroy. Declared here (before Metal_Wrap) because the lambda uses it.
void Metal_FreeShader(MetalShader *sh);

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
    // wraps (the native has no owner besides this handle). Shaders own a
    // malloc'd bytecode copy + MSL source — free those first (MetalShader
    // only; the if constexpr discards the call for every other type).
    handle->nxDestroy = [](IUnknown9Like *p) {
        auto *h = static_cast<Handle *>(p);
        if constexpr (std::is_same_v<Native, MetalShader>)
            Metal_FreeShader(static_cast<MetalShader *>(h->nxNative));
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
// Best-effort; a failure is logged and harmless. The shader pre-warm
// (phase 3) calls this after every zone so the archive survives even
// if the app is killed mid-sweep.
void Metal_FlushShaderCache(void);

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
};
void Metal_GetShaderCompileStats(MetalShaderCompileStats *out);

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

// ARCHIVEFIX2 (metal_shader.mm): one-time wipe of all old shader data
// in Documents/BO1/metal on the first run with the current cache tag
// (Hamza's order). Once per process + once ever (marker file); safe
// to call from every cache-dir entry point.
void Metal_WipeOldShaderDataOnce(void);

// LOADFIX (2026-12-10): deferred frontend warm-up — runs
// DB_BuildLoadedTechniqueSets once, the first time the frontend map is
// actually loaded (the marker-valid warm-up in Metal_PrewarmAllZones
// runs at Com_Init return, before the `map frontend` command has
// executed, so it found 0 technique sets). Called from the WinMain
// frame loop after Com_Frame(); no-op until the warm-up is pending and
// the frontend's technique sets are registered. Implemented in
// metal_prewarm.mm.
extern "C" void Metal_MaybeWarmupFrontend(void);

#endif // BAZOMBA_METAL_INTERNAL_H
