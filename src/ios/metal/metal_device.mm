// metal_device.mm — IDirect3DDevice9 for the native Metal backend.
extern "C" void IOS_Crumb200(int,int);
//
// Real draws + state + swapchain wiring (impl-draws-present agent,
// DESIGN.md §1a, §4, §5, §6). The state cache recorded by the Phase 1
// skeleton is kept; the setters now invalidate the cached pipeline when
// they change pipeline inputs (pipelineKey = 0 is the dirty marker — a
// real key is never 0, keys are FNV-1a hashes OR-ed with 1).
//
// Cross-module contracts (declared locally here; implemented elsewhere):
//   - Metal_CompileShader(sh, device) ......... metal_shader.mm
//     (2-arg form; verified present in the working tree, along with
//     vertex_main/fragment_main and [[buffer(30)]]/[[buffer(29)]] —
//     the binding contract below matches the translator's header.)
//   - Metal_InitSurfaceTexture(surf, device) .. metal_target.mm
//   - Metal_BeginRenderPass(state, clear) ..... metal_target.mm
//     (takes MetalClearParams*; null = no clear, load existing. The
//     struct is defined identically here and in metal_target.mm —
//     keep the two definitions in sync.)
//   - Metal_EndRenderPass(state) .............. metal_target.mm
//   - Metal_ResolveDepthCopy(state) ........... metal_target.mm
//   - Metal_DepthCopyTexture(state) ........... metal_target.mm
//   - Metal_TextureEnsureGPU(tex) ............. metal_texture.mm
//   - Metal_StretchRect / Metal_GetRenderTargetData (state, ...)
//                                               metal_target.mm
//   - Metal_SetDrawableSize(state) ............ metal_present.mm
//   - Metal_BackbufferSurface(state) .......... metal_present.mm
//
// Binding contract (must match the shaders agent's translator):
//   - Vertex buffers (streams 0-2) .......... [[buffer(0..2)]]
//   - Per-draw uniforms (halfPixel/alphaTest)  [[buffer(3)]] (both stages)
//     struct shader_uniforms { float2 halfPixel; int alphaTestFunc;
//                              float alphaRef; };  // 16 B, from the
//     translator's header: halfPixel = (-1/W, 1/H) of the viewport,
//     alphaTestFunc = ALPHATESTENABLE ? ALPHAFUNC : 0, alphaRef =
//     (ALPHAREF & 0xFF) / 255.0f. Bound from the constant ring.
//   - Vertex-shader constants ............... [[buffer(30)]]
//   - Pixel-shader constants ................ [[buffer(29)]]
//   - Pixel textures/samplers ............... [[texture/sampler(0..15)]]
//   - Vertex textures/samplers .............. [[texture/sampler(16..19)]]
//   Vertex attribute locations come from NX_ShaderAttribLocation
//   (copied from src/nx/nx_d3d9_shader.cpp — same table the shaders
//   agent uses). The vertex descriptor's buffer indices (streams 0-2)
//   share the function-argument index space with the constants, so
//   constants live at 30/31, above the stream count.
//   D3D front faces are clockwise: the encoder gets
//   frontFacingWinding = Clockwise (no Y-flip anywhere in this port).
//   Viewport/scissor origins are top-left in both D3D9 and Metal.

#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <dlfcn.h>
#include <list>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

#include "metal_internal.h"
#include "dropcause245.h" // build 245 cause logging only
#include "flight267.h" // build 267 flight recorder, logging only
#include "../filetex272.h" // build 272 tex fingerprints, logging only
#include "../drawpres273.h" // build 273 draw/present census, logging only
extern "C" void Metal_Encode192Counts(unsigned*,unsigned*,unsigned*,unsigned*,unsigned*,unsigned*); // DROP245
#include <ios/ios_diag.h> // Phase 2: IOS_DiagSummary (both-log 1/s summaries)

#include <gfx_d3d/r_rendertarget.h> // gfxRenderTargets (bloomdiag MIP3 dump)
unsigned int Sys_Milliseconds(); // ZOMTRANS pres timestamp (win_shared.h decl, C++ linkage)
extern int g_iosZomtransActive, g_iosZomtransPresOk, g_iosZomtransPresMs;
extern float g_iosZomtransPresR, g_iosZomtransPresG, g_iosZomtransPresB;
#include <sys/stat.h>

namespace kisak_d3d9 {
// Device-caps filler (defined in metal_factory.mm).
void Metal_FillDeviceCaps(UINT adapter, D3DCAPS9 *caps);
} // namespace kisak_d3d9

// Present agent (defined in metal_present.mm).
HRESULT Metal_Present(MetalDeviceState *state);

// Present helpers (defined in metal_present.mm).
void Metal_SetDrawableSize(MetalDeviceState *state);
MetalSurface *Metal_BackbufferSurface(MetalDeviceState *state);

// The texture set lives in metal_factory.mm; this forward declaration keeps
// the shared-contract header change to the coordinator-authorized items only.
std::unordered_set<const void *> &Metal_TextureSet();

// --- Cross-module entry points (see the file header for owners) --------
bool Metal_CompileShader(MetalShader *sh, id<MTLDevice> device);
unsigned Metal_ShaderTokenCount(const DWORD *tok); // fps239 hash without compiling
// Phase 2: clamped bloom constants, defined in rb_postfx.cpp
// (RB_SetBloomConstants stores them; the per-compile Metal_Log in
// metal_shader.mm cannot see them). Declared here, not in a header,
// so no file outside the phase-2 set is touched.
void RB_GetBloomDiagConsts(float *bpClamped, float *c123, float *c128, float *c129);
void Metal_InitSurfaceTexture(MetalSurface *surf, id<MTLDevice> device);
void Metal_ResolveDepthCopy(MetalDeviceState *state);
id<MTLTexture> Metal_DepthCopyTexture(MetalDeviceState *state);
bool Metal_TextureEnsureGPU(MetalTexture *tex);
void Metal_EndRenderPass(MetalDeviceState *state);
bool Metal_PaintBackbufferEdge(MetalDeviceState *state); // metal_target.mm: bottom-line edge repaint (6h round)
extern "C" void Metal_Encode192PassReuseInc(void); // ENCODE192
HRESULT Metal_StretchRect(MetalDeviceState *state, kisak_d3d9::IDirect3DSurface9 *src, const RECT *srcRect,
                          kisak_d3d9::IDirect3DSurface9 *dst, const RECT *dstRect,
                          kisak_d3d9::D3DTEXTUREFILTERTYPE filter);
HRESULT Metal_GetRenderTargetData(MetalDeviceState *state, kisak_d3d9::IDirect3DSurface9 *renderTarget,
                                  kisak_d3d9::IDirect3DSurface9 *destSurface);

// Render-pass clear parameters. MUST match the definition in
// metal_target.mm exactly (same members, same order) — the two files
// share the type across translation units.
struct MetalClearParams {
    bool clearColor = false;
    float clearColorValue[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    bool clearDepth = false;
    float clearDepthValue = 1.0f;
    bool clearStencil = false;
    uint32_t clearStencilValue = 0;
};

void Metal_BeginRenderPass(MetalDeviceState *state, const MetalClearParams *clear);

// One-build archive fill (§9): map/context for the midgamebuild log,
// read by dvar name only, never dereference the dvar_s — same local-
// declaration pattern as ios_diag.mm (this TU does not include dvar.h).
struct dvar_s;
const dvar_s *Dvar_FindVar(const char *dvarName);
const char *Dvar_GetString(const char *dvarName);
double Dvar_GetFloat(const char *dvarName); // CRASHFIX: r_gamma is float
bool Dvar_GetBool(const char *dvarName);
// fix-11 (ios_diag.mm): entity counts from the game; total <= 0 while a
// map is still loading (lifesum state derivation, ios_diag.mm ~716).
extern "C" void IOS_DiagEntityCounts(int *totalOut, int *actorsOut);

// PROBES1 P8 (metalsum): counters owned by this file (externs in
// metal_internal.h). Buf assigns happen in metal_buffer.mm and the
// fan/UP scratch below; const ring + pipeline/sampler caches here.
std::atomic<uint64_t> g_metalMemBufBytes{0};
std::atomic<unsigned> g_metalMemBufCount{0};
std::atomic<uint64_t> g_metalMemConstBytes{0};
std::atomic<unsigned> g_metalMemPipeCount{0};
std::atomic<unsigned> g_metalMemPipeEvicted{0};
std::atomic<unsigned> g_metalMemSamplerCount{0};

namespace {

// Defined below in this file (in this same unnamed namespace, second
// block); forward-declared here so Metal_NoteDrawTarget (mip2probe
// draw-time capture, below) can resolve bindings before its definition.
// NOTE: this must live in the unnamed namespace, NOT at global scope —
// a global-scope declaration creates a second overload and makes the
// calls in Metal_BindTexturesAndSamplers ambiguous (CI 48471968667).
id<MTLTexture> Metal_TextureForBinding(MetalDeviceState *state, IDirect3DBaseTexture9 *handle, int slot313 = -1);

// ---------------------------------------------------------------------------
// Constants (see the file header for the binding contract)
// ---------------------------------------------------------------------------
constexpr unsigned kVSConstBufferIndex = 30; // [[buffer(30)]] — VS float4 consts
constexpr unsigned kPSConstBufferIndex = 29; // [[buffer(29)]] — PS float4 consts
// NOTE: Metal buffer indices are 0..30; 31 was out of bounds and made
// every constant-using pixel shader fail to compile ('buffer' attribute
// parameter is out of bounds). 29 is free (streams 0..2, uniforms 3,
// VS consts 30) and adjacent to the VS constants.
constexpr unsigned kConstRingSlots = 3;      // one slot per frame in flight
// 8 MB per slot. The old 1 MB slot overflowed ~1400x per 60 frames on
// Shangri-La (TEXCOORD9 session, frames 3540-4740), allocating a
// transient MTLBuffer per overflow. The transient path binds correct
// values, but under memory pressure the allocation can fail and the
// shader then reads stale constants (wrong view-projection -> black
// world). 8 MB kills the overflow storm outright (24 MB max for 3
// slots, ~1% of footprint). A transient buffer is still allocated if
// a frame ever overflows it, and the frame summary logs the count.
constexpr size_t kConstRingSize = 8 * 1024 * 1024;
// PIPECACHE (2026-12-11): cap 300 was a Phase-1 guess. Measured
// 2026-12-11 Cuba session: pipeEvict=44899 pipeMiss=45199, fps
// 30.5->12.5 in the thrash window (~150 archive-hit PSO creations
// per frame). Temple-session distinct keys <= 964. Cap 1536 fits a
// whole map session; worst-case RAM at ~8 KB/PSO ~= +10 MB over the
// old cap (~3% of worst observed avail 374 MB), likely ~2-3 MB.
// Memory warning trims back to 300 (Metal_TrimPipelineCache).
constexpr unsigned kPipelineCacheCap = 8192; // FPS240 gate caches whole resident map set before gameplay; 2048 evicted gate pipelines
constexpr unsigned kPipelineCacheTrimCap = 2048; // glitch323: fix321 3072 undone exactly
constexpr unsigned kSamplerCacheCap = 128;
// D3DVERTEXTEXTURESAMPLER0..3 are stages 257..260 (D3D9 standard; the
// null backend hardcodes NX_VTX_SAMPLER_STAGE0 = 257). The facade header
// does not define the macro, so the literal is used (mapped to
// boundTexture/samplerState slots 16..19).
constexpr DWORD kVertexSamplerStage0 = 257;
// POINTSIZE render-state magic that triggers the INTZ depth resolve
// (R_ResolveIntZ_PC's dummy POINTLIST draws).
constexpr DWORD kIntzPointSizeMagic = 0x7fa05000;

// ---------------------------------------------------------------------------
// Attribute locations — copied verbatim from NX_ShaderAttribLocation
// (src/nx/nx_d3d9_shader.cpp:310-322). The shaders agent's translator
// uses the same table; the MTLVertexDescriptor attribute indices MUST
// match these locations.
// ---------------------------------------------------------------------------
int Metal_ShaderAttribLocation(int usage, int usageIndex)
{
    switch (usage) {
    case D3DDECLUSAGE_POSITION:
    case D3DDECLUSAGE_POSITIONT:    return usageIndex == 0 ? 0 : -1;
    case D3DDECLUSAGE_BLENDWEIGHT:  return usageIndex == 0 ? 1 : -1;
    case D3DDECLUSAGE_BLENDINDICES: return usageIndex == 0 ? 2 : -1;
    case D3DDECLUSAGE_NORMAL:       return usageIndex == 0 ? 3 : -1;
    case D3DDECLUSAGE_TANGENT:      return usageIndex == 0 ? 4 : -1;
    case D3DDECLUSAGE_COLOR:        return usageIndex <= 1 ? 5 + usageIndex : -1; // COLOR0..1 -> 5,6
    case D3DDECLUSAGE_TEXCOORD:     return usageIndex <= 8 ? 7 + usageIndex : -1; // TEXCOORD0..8 -> 7..15
    default:                        return -1;
    }
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------
uint64_t Metal_Fnv1a(const void *data, size_t len, uint64_t hash = 1469598103934665603ull)
{
    const uint8_t *p = static_cast<const uint8_t *>(data);
    for (size_t i = 0; i < len; ++i) {
        hash ^= p[i];
        hash *= 1099511628211ull;
    }
    return hash;
}

float Metal_FloatBits(DWORD v)
{
    float f = 0.0f;
    std::memcpy(&f, &v, sizeof(f));
    return f;
}

DWORD Metal_BitsOfFloat(float f)
{
    DWORD v = 0;
    std::memcpy(&v, &f, sizeof(v));
    return v;
}

// D3DVERTEXELEMENT9 type -> (Metal vertex format, byte size).
// Only FLOAT4/D3DCOLOR/UBYTE4/FLOAT2/UBYTE4N/FLOAT16_2 occur per DESIGN
// §1b; the rest are mapped defensively so the descriptor stays valid.
bool Metal_DeclTypeInfo(D3DDECLTYPE type, MTLVertexFormat *format, unsigned *size)
{
    switch (type) {
    case D3DDECLTYPE_FLOAT1:    *format = MTLVertexFormatFloat;             *size = 4;  return true;
    case D3DDECLTYPE_FLOAT2:    *format = MTLVertexFormatFloat2;            *size = 8;  return true;
    case D3DDECLTYPE_FLOAT3:    *format = MTLVertexFormatFloat3;            *size = 12; return true;
    case D3DDECLTYPE_FLOAT4:    *format = MTLVertexFormatFloat4;            *size = 16; return true;
    case D3DDECLTYPE_D3DCOLOR:  *format = MTLVertexFormatUChar4Normalized;  *size = 4;  return true;
    case D3DDECLTYPE_UBYTE4:    *format = MTLVertexFormatUChar4;            *size = 4;  return true;
    case D3DDECLTYPE_SHORT2:    *format = MTLVertexFormatShort2;            *size = 4;  return true;
    case D3DDECLTYPE_SHORT4:    *format = MTLVertexFormatShort4;            *size = 8;  return true;
    case D3DDECLTYPE_UBYTE4N:   *format = MTLVertexFormatUChar4Normalized;  *size = 4;  return true;
    case D3DDECLTYPE_SHORT2N:   *format = MTLVertexFormatShort2Normalized;  *size = 4;  return true;
    case D3DDECLTYPE_SHORT4N:   *format = MTLVertexFormatShort4Normalized;  *size = 8;  return true;
    case D3DDECLTYPE_USHORT2N:  *format = MTLVertexFormatUShort2Normalized; *size = 4;  return true;
    case D3DDECLTYPE_USHORT4N:  *format = MTLVertexFormatUShort4Normalized; *size = 8;  return true;
    case D3DDECLTYPE_FLOAT16_2: *format = MTLVertexFormatHalf2;             *size = 4;  return true;
    case D3DDECLTYPE_FLOAT16_4: *format = MTLVertexFormatHalf4;             *size = 8;  return true;
    default: return false; // UDEC3/DEC3N/UNUSED have no Metal format.
    }
}

// NOTE on D3DCOLOR: in memory it is BGRA order, and UChar4Normalized
// presents the components in memory order (B,G,R,A). D3D9 presents a
// D3DCOLOR attribute to the shader as float4(R,G,B,A), so the shaders
// agent's translator must account for the swizzle (the GL path got it
// free via GL_BGRA; Metal has no BGRA vertex format). This file only
// maps the format — it cannot fix the order. See the report.
// NOTE on component counts: the translator declares every vertex input
// as float4, while the descriptor uses the native D3D sizes (FLOAT2 ->
// Float2, FLOAT16_2 -> Half2, ...), exactly like the null backend's
// nxDeclTypeToGl. Metal fills the missing components with (0,0,0,1),
// as GL does — the formats below are the correct ones, not 4-component
// formats (a Float4 format would read the wrong stride).

MTLBlendFactor Metal_BlendFactor(DWORD d3d)
{
    switch (d3d) {
    case D3DBLEND_ZERO:           return MTLBlendFactorZero;
    case D3DBLEND_ONE:            return MTLBlendFactorOne;
    case D3DBLEND_SRCCOLOR:       return MTLBlendFactorSourceColor;
    case D3DBLEND_INVSRCCOLOR:    return MTLBlendFactorOneMinusSourceColor;
    case D3DBLEND_SRCALPHA:       return MTLBlendFactorSourceAlpha;
    case D3DBLEND_INVSRCALPHA:    return MTLBlendFactorOneMinusSourceAlpha;
    case D3DBLEND_DESTALPHA:      return MTLBlendFactorDestinationAlpha;
    case D3DBLEND_INVDESTALPHA:   return MTLBlendFactorOneMinusDestinationAlpha;
    case D3DBLEND_DESTCOLOR:      return MTLBlendFactorDestinationColor;
    case D3DBLEND_INVDESTCOLOR:   return MTLBlendFactorOneMinusDestinationColor;
    case D3DBLEND_SRCALPHASAT:    return MTLBlendFactorSourceAlphaSaturated;
    case D3DBLEND_BLENDFACTOR:    return MTLBlendFactorBlendColor;
    case D3DBLEND_INVBLENDFACTOR: return MTLBlendFactorOneMinusBlendColor;
    default:                      return MTLBlendFactorOne;
    }
}

MTLBlendOperation Metal_BlendOp(DWORD d3d)
{
    switch (d3d) {
    case D3DBLENDOP_ADD:         return MTLBlendOperationAdd;
    case D3DBLENDOP_SUBTRACT:    return MTLBlendOperationSubtract;
    case D3DBLENDOP_REVSUBTRACT: return MTLBlendOperationReverseSubtract;
    case D3DBLENDOP_MIN:         return MTLBlendOperationMin;
    case D3DBLENDOP_MAX:         return MTLBlendOperationMax;
    default:                     return MTLBlendOperationAdd;
    }
}

MTLCompareFunction Metal_CompareFunc(DWORD d3d)
{
    switch (d3d) {
    case D3DCMP_NEVER:        return MTLCompareFunctionNever;
    case D3DCMP_LESS:         return MTLCompareFunctionLess;
    case D3DCMP_EQUAL:        return MTLCompareFunctionEqual;
    case D3DCMP_LESSEQUAL:    return MTLCompareFunctionLessEqual;
    case D3DCMP_GREATER:      return MTLCompareFunctionGreater;
    case D3DCMP_NOTEQUAL:     return MTLCompareFunctionNotEqual;
    case D3DCMP_GREATEREQUAL: return MTLCompareFunctionGreaterEqual;
    case D3DCMP_ALWAYS:       return MTLCompareFunctionAlways;
    default:                  return MTLCompareFunctionLessEqual;
    }
}

MTLStencilOperation Metal_StencilOp(DWORD d3d)
{
    switch (d3d) {
    case D3DSTENCILOP_KEEP:    return MTLStencilOperationKeep;
    case D3DSTENCILOP_ZERO:    return MTLStencilOperationZero;
    case D3DSTENCILOP_REPLACE: return MTLStencilOperationReplace;
    case D3DSTENCILOP_INCRSAT: return MTLStencilOperationIncrementClamp;
    case D3DSTENCILOP_DECRSAT: return MTLStencilOperationDecrementClamp;
    case D3DSTENCILOP_INVERT:  return MTLStencilOperationInvert;
    case D3DSTENCILOP_INCR:    return MTLStencilOperationIncrementWrap;
    case D3DSTENCILOP_DECR:    return MTLStencilOperationDecrementWrap;
    default:                   return MTLStencilOperationKeep;
    }
}

bool Metal_FormatHasStencil(MTLPixelFormat fmt)
{
    // iOS has no Depth24Unorm_Stencil8 (macOS-only); the only depth+stencil
    // format is Depth32Float_Stencil8.
    return fmt == MTLPixelFormatDepth32Float_Stencil8;
}

// Full mip-chain count for levels==0 (D3D: 0 means "complete chain").
unsigned Metal_FullMipLevels(unsigned w, unsigned h)
{
    unsigned levels = 1;
    while (w > 1 || h > 1) {
        if (w > 1)
            w >>= 1;
        if (h > 1)
            h >>= 1;
        ++levels;
    }
    return levels;
}

// Creation parameters, keyed by device state (see metal_factory.mm
// CreateDevice). NOTE: entries are never erased — the app creates its
// device once and never destroys it, so the map holds at most a couple of
// entries for the process lifetime. If device destruction ever becomes
// real, erase here from the device's Release path.
std::unordered_map<MetalDeviceState *, D3DDEVICE_CREATION_PARAMETERS> s_creationParams;
std::mutex s_creationParamsMutex;

bool Metal_LoadCreationParams(MetalDeviceState *state, D3DDEVICE_CREATION_PARAMETERS *params)
{
    std::lock_guard<std::mutex> lock(s_creationParamsMutex);
    auto it = s_creationParams.find(state);
    if (it == s_creationParams.end())
        return false;
    *params = it->second;
    return true;
}

// ---------------------------------------------------------------------------
// File-static per-device/per-frame state (single device in practice)
// ---------------------------------------------------------------------------
// Pipeline cache: FNV-1a key -> pipeline state, LRU, cap 300. A nil value
// is a cached build FAILURE (skip the draw quietly after the first log).
struct MetalPipelineCacheEntry {
    id<MTLRenderPipelineState> pipeline = nil;
    std::list<uint64_t>::iterator lruIt;
};
std::unordered_map<uint64_t, MetalPipelineCacheEntry> s_pipelineCache;
std::list<uint64_t> s_pipelineLRU;
unsigned s_pipelineDistinctKeys = 0; // PIPECACHE: never-seen keys inserted
std::atomic<bool> s_pipeTrimPending{false}; // PIPECACHE memwarn trim
std::atomic<unsigned> s_presentedFrames{0}; // BGRETURN presented count
std::atomic<bool> s_invalidateDrawablePending{false}; // BGRETURN
// Sampler cache: hash of the sampler-state words -> sampler state.
std::unordered_map<uint64_t, id<MTLSamplerState>> s_samplerCache;

// Constant ring: 3 x 256 KB shared buffers, one slot per frame in flight.
// The slot advances in Metal_EndFrameBookkeeping (called from Present).
id<MTLBuffer> s_constRing[kConstRingSlots] = {};
unsigned s_constRingSlot = 0;
size_t s_constRingCursor[kConstRingSlots] = {};
unsigned s_constEpoch = 0; // bumped when the ring slot advances
// Per-stage dirty register range since the last upload (min > max = empty).
// Used only to decide whether [0, maxConst] changed (see
// Metal_UploadConstants) — NOT as the upload range itself.
unsigned s_vsDirtyMin = 256, s_vsDirtyMax = 0;
unsigned s_psDirtyMin = 256, s_psDirtyMax = 0;
// Last binding per stage (for the re-bind when nothing in [0, maxConst]
// changed): the buffer (ring slot or transient overflow buffer), the
// offset within it, and the maxConst it covers.
id<MTLBuffer> s_vsLastBuf = nil, s_psLastBuf = nil;
NSUInteger s_vsLastOffset = 0, s_psLastOffset = 0;
unsigned s_vsLastMaxConst = 0, s_psLastMaxConst = 0;
bool s_vsOffsetValid = false, s_psOffsetValid = false;
unsigned s_vsOffsetEpoch = 0, s_psOffsetEpoch = 0;
unsigned s_constOverflowCount = 0;

// Per-draw shader uniforms (translator's `shader_uniforms`, 16 B, bound
// at [[buffer(3)]] for both stages — see Metal_BindShaderUniforms).
// Last uploaded values, for the no-change re-bind.
struct Metal_ShaderUniforms {
    float halfPixelX, halfPixelY;
    int32_t alphaTestFunc;
    float alphaRef;
};
static_assert(sizeof(Metal_ShaderUniforms) == 16, "shader_uniforms must be 16 bytes");
uint8_t s_uniformsBytes[16] = {};
NSUInteger s_uniformsLastOffset = 0;
bool s_uniformsOffsetValid = false;
unsigned s_uniformsOffsetEpoch = 0;

// 1x1 white fallback texture (never bind nil — Metal validation fails).
id<MTLTexture> s_fallbackTex = nil;
// 1x1 neutral-s14 fallback texture (lightdiag2 diagnostic): RGBA8 bytes
// {8, 8, 0, 255}. The secondaryB (G16R16) is a SCALE, not a colour: the
// engine stores value/31.875 as 16-bit and the shader multiplies the
// sampled value by 31.875 to recover it. 31.875 = 255/8 exactly, so byte
// 8 recovers scale 1.0 exactly (8/255 x 31.875 = 1.0). White (255) would
// recover scale 31.875 — the maximum. R = G = 8 makes this swap-proof
// (the real s14 has an R<->G swap on Metal, but swapping two equal
// values is the identity). B = 0, A = 255 mimics a real RG16Unorm
// texture's sampling exactly.
id<MTLTexture> s_fallbackNeutralS14 = nil;
// 1x1 neutral-s13 fallback texture (lightdiag3 diagnostic): RGBA8 bytes
// {64, 128, 64, 255} = (0.25, 0.5, 0.25). See Metal_FallbackNeutralS13
// below for why this is the neutral secondary: it makes the shader's
// reconstructed light balanced white.
id<MTLTexture> s_fallbackNeutralS13 = nil;
// Scratch buffers for fan conversion (DrawPrimitive) and UP draws.
id<MTLBuffer> s_fanIndexBuf = nil;
unsigned s_fanIndexCap = 0; // indices
id<MTLBuffer> s_upScratchBuf = nil;
unsigned s_upScratchCap = 0; // bytes

// Pending Clear() — applied by the next BeginRenderPass whose targets
// match the ones recorded here, or by Present if no draw follows.
bool s_pendingClearValid = false;
MetalClearParams s_pendingClearParams;
IDirect3DSurface9 *s_pendingClearRT = nullptr;
IDirect3DSurface9 *s_pendingClearDS = nullptr;

// BOUNDFIX (FINDINGS-20261211-1332 §6 + 1602 §2.2): every facade-pointer
// bound-state slot holds an owning ref (AddRef on bind, Release on
// replace), so a bound object cannot be freed under the slot and its
// facade address cannot be reused while bound — equality fast-paths
// become sound and dangling derefs impossible. Counters prove it on
// device: boundSame >> boundRepl (hot path is one pointer compare, no
// mutex), danglingTex must stay 0, pipeAba must stay 0.
std::atomic<unsigned> s_boundReplace{0};
std::atomic<unsigned> s_boundSame{0};
std::atomic<unsigned> s_danglingTex{0};
// TEX268 (build 268, log-system, LOGGING ONLY): texture-glitch
// recorder. Every fallback bind in Metal_TextureForBinding was
// previously logged first-8/once only, with no totals and no
// map/window tie, so a white/black texture glitch in Hamza's photo
// could not be matched to its reason or rate. These counters count
// EVERY fallback by reason (relaxed atomics, no IO/alloc/lock on
// the bind path; the resolved-binding cache means this runs only on
// cache misses). The diag tick emits one tex268 line per 5 s window
// in which any counter moved, with map/context + deltas + totals.
// Fallback behaviour itself is byte-identical: same texture bound
// in every branch as before.
std::atomic<unsigned> s_tex268NullWhite{0}, s_tex268NeverUploaded{0},
    s_tex268NoGPU{0}, s_tex268DepthNoCopy{0}, s_tex268Feedback{0};
std::atomic<unsigned> s_nullSlot313[16]; // fix313 null-slot histogram
extern "C" void Metal_NullSlot313Counts(unsigned out[16]) { if(!out) return; for(int i=0;i<16;++i) out[i]=s_nullSlot313[i].load(std::memory_order_relaxed); }
std::atomic<unsigned> s_tex268LastFmt{0}, s_tex268LastW{0},
    s_tex268LastH{0};
// TEXFP272 (build 272, log-system, LOGGING ONLY): fallback fingerprint
// table. tex268 counts reasons; this fixed 64-slot table (atomic key
// claim, no alloc/lock/IO) records WHICH texture shape keeps falling
// back: reason+format+size+levels+faces+rt/ds, handle hash only for
// dangling (never dereferenced). Overflow counted, never evicted, so
// distinct is a floor. Fallback binding itself is unchanged.
static std::atomic<uint64_t> s_fp272Key[64], s_fp272Count[64];
static std::atomic<unsigned> s_fp272Reason[64], s_fp272Fmt[64],
    s_fp272W[64], s_fp272H[64], s_fp272Levels[64];
static std::atomic<uint64_t> s_fp272Total{0}, s_fp272Distinct{0},
    s_fp272Overflow{0};
static void TexFp272Note(unsigned reason, unsigned fmt, unsigned w,
                         unsigned h, unsigned levels, unsigned faces,
                         int rt, int ds, uint64_t handleHash) {
    s_fp272Total.fetch_add(1, std::memory_order_relaxed);
    uint64_t key = TexFp272Key(reason, fmt, w, h, levels, faces, rt, ds,
                               handleHash);
    for (unsigned i = 0; i < 64; ++i) {
        unsigned idx = (unsigned)((key + i) & 63u);
        uint64_t cur = s_fp272Key[idx].load(std::memory_order_relaxed);
        if (cur == key) {
            s_fp272Count[idx].fetch_add(1, std::memory_order_relaxed);
            return;
        }
        if (cur == 0 && s_fp272Key[idx].compare_exchange_strong(
                            cur, key, std::memory_order_relaxed)) {
            s_fp272Reason[idx].store(reason, std::memory_order_relaxed);
            s_fp272Fmt[idx].store(fmt, std::memory_order_relaxed);
            s_fp272W[idx].store(w, std::memory_order_relaxed);
            s_fp272H[idx].store(h, std::memory_order_relaxed);
            s_fp272Levels[idx].store(levels, std::memory_order_relaxed);
            s_fp272Count[idx].fetch_add(1, std::memory_order_relaxed);
            s_fp272Distinct.fetch_add(1, std::memory_order_relaxed);
            return;
        }
    }
    s_fp272Overflow.fetch_add(1, std::memory_order_relaxed);
}
extern "C" void Metal_TexFp272Counts(uint64_t out[9]) {
    if (!out) return;
    out[0] = s_fp272Total.load(std::memory_order_relaxed);
    out[1] = s_fp272Distinct.load(std::memory_order_relaxed);
    out[2] = s_fp272Overflow.load(std::memory_order_relaxed);
    unsigned top = 0; uint64_t topCount = 0;
    for (unsigned i = 0; i < 64; ++i) {
        uint64_t c = s_fp272Count[i].load(std::memory_order_relaxed);
        if (c > topCount) { topCount = c; top = i; }
    }
    out[3] = topCount;
    out[4] = s_fp272Reason[top].load(std::memory_order_relaxed);
    out[5] = s_fp272Fmt[top].load(std::memory_order_relaxed);
    out[6] = s_fp272W[top].load(std::memory_order_relaxed);
    out[7] = s_fp272H[top].load(std::memory_order_relaxed);
    out[8] = s_fp272Levels[top].load(std::memory_order_relaxed);
}
// DRAW273+PRES273 (build 273, LOGGING ONLY): relaxed atomics only.
static std::atomic<uint64_t> s_d273[19];
static void Draw273NoteFrame(unsigned draws,unsigned dip,unsigned prim,
 unsigned primUp,unsigned skipped,unsigned bb,unsigned off,unsigned scene,
 unsigned missile,unsigned cmdBufs){
 auto A=[](int i,uint64_t v){s_d273[i].fetch_add(v,std::memory_order_relaxed);};
 A(0,1);A(1,draws);A(2,dip);A(3,prim);A(4,primUp);A(5,skipped);A(6,bb);
 A(7,off);A(8,scene);A(9,missile);A(10,cmdBufs);A(11,draws?0:1);
 A(12+Draw273Bucket(draws),1);
 if(draws>s_d273[17].load(std::memory_order_relaxed))
  s_d273[17].store(draws,std::memory_order_relaxed);}
extern "C" void Metal_Draw273Counts(uint64_t out[18]){
 if(!out)return; for(int i=0;i<18;++i)out[i]=s_d273[i].load(std::memory_order_relaxed);}
static std::atomic<uint64_t> s_p273[13];
static void Pres273Add(int i,uint64_t v=1){s_p273[i].fetch_add(v,std::memory_order_relaxed);}
extern "C" void Metal_Pres273Counts(uint64_t out[13]){
 if(!out)return; for(int i=0;i<13;++i)out[i]=s_p273[i].load(std::memory_order_relaxed);}
extern "C" void Metal_Tex268Counts(unsigned out[8]) {
    if (!out) return;
    out[0] = s_danglingTex.load(std::memory_order_relaxed);
    out[1] = s_tex268NullWhite.load(std::memory_order_relaxed);
    out[2] = s_tex268NeverUploaded.load(std::memory_order_relaxed);
    out[3] = s_tex268NoGPU.load(std::memory_order_relaxed);
    out[4] = s_tex268DepthNoCopy.load(std::memory_order_relaxed);
    out[5] = s_tex268Feedback.load(std::memory_order_relaxed);
    out[6] = s_tex268LastFmt.load(std::memory_order_relaxed);
    out[7] = (s_tex268LastW.load(std::memory_order_relaxed) << 16) |
             (s_tex268LastH.load(std::memory_order_relaxed) & 0xFFFFu);
}

template <typename T>
void Metal_BindSlot(T *&slot, T *next)
{
    if (slot == next) {
        s_boundSame.fetch_add(1, std::memory_order_relaxed);
        return; // sound: the slot's own ref keeps the address un-reused
    }
    if (next)
        next->AddRef(); // ref first: next may alias old's owner chain
    T *old = slot;
    slot = next;
    s_boundReplace.fetch_add(1, std::memory_order_relaxed);
    if (old)
        old->Release(); // after the store; may nxDestroy the old native
}

// BOUNDFIX pending-clear: the stored RT/DS hold refs (taken in Clear).
// This helper owns valid-flag + releases; CALL TIMING carries the
// ordering rule (1602 §2.2c): consumption sites call it only AFTER
// Metal_BeginRenderPass has taken the textures into the descriptor
// (EnsureRenderPass) or after the Begin+End pair (PresentPassSetup);
// Reset and Clear-overwrite call it for the replaced pair.
void Metal_ClearPendingClear()
{
    IDirect3DSurface9 *rt = s_pendingClearRT;
    IDirect3DSurface9 *ds = s_pendingClearDS;
    s_pendingClearValid = false;
    s_pendingClearRT = nullptr;
    s_pendingClearDS = nullptr;
    if (rt)
        rt->Release();
    if (ds)
        ds->Release();
}

// Frame bookkeeping (diag log every 60 frames).
unsigned s_frameIndex = 0;
unsigned s_frameDraws = 0;
unsigned s_frameSkipped = 0;
// Draw-submission diagnostic (black-screen investigation): counts of
// D3D9 draw CALLS (before any early return) vs draws actually encoded,
// command buffers committed at Present, and draws split by render
// target (backbuffer vs offscreen, with the last offscreen RT's format
// and size). If dipCalls >> draws, the backend is dropping draws; if
// draws go offscreen and never reach the backbuffer, the resolve is
// the bug; if cmdBufs is 0 while draws > 0, nothing is committed.
unsigned s_frameDipCalls = 0;
unsigned s_frameDrawPrimCalls = 0;
unsigned s_frameDrawPrimUpCalls = 0;
unsigned s_frameCmdBufsCommitted = 0;
unsigned s_frameDrawsBackbuffer = 0;
unsigned s_frameDrawsOffscreen = 0;
// Black-gap snapshot (6h round): per-frame draw count for the frame just
// ended; snapshotted in Metal_EndFrameBookkeeping before the reset.
unsigned s_lastFrameDraws = 0;
// viewprobe (6h round): per-RT draw counts for the frame — draws into
// the main-view SCENE RT (rt=3) vs the missile-cam RT (rt=22). The
// backend cannot observe per-view camera/PVS data, only which RT a draw
// targeted, so these counts + the RT means below are the probe.
unsigned s_frameDrawsScene = 0;
unsigned s_frameDrawsMissileCam = 0;
// mip2probe (6h round): textures actually bound (PS samplers 0..15,
// resolved to MTLTexture) during the MIP2 draw of the frame just ended,
// captured at draw time in Metal_NoteDrawTarget. s_mip2DrawSeen=false
// means no draw targeted MIP2 this frame.
id<MTLTexture> s_mip2DrawBoundTex[16] = {};
bool s_mip2DrawSeen = false;
// bloomdraw (PROBES1 P5, DIAGNOSTIC ONLY): bound state at the MIP2
// (bloom resample) draw — effective viewport, VS c0/c1, sampler-0
// DWORDs — captured in Metal_NoteDrawTarget, emitted beside mip2probe
// in bookkeeping. Last-draw-wins; s_bloomDrawCount says how many MIP2
// draws the frame actually had ("one per frame" was only a comment).
unsigned s_bloomDrawCount = 0;
unsigned s_bloomVp[4] = {}; // effective x,y,w,h (viewportSet ? viewport : RT size)
bool s_bloomVpSet = false;
unsigned s_bloomRtW = 0, s_bloomRtH = 0;
float s_bloomVsC0[4] = {}, s_bloomVsC1[4] = {};
unsigned s_bloomSamp0[5] = {}; // ADDRESSU, ADDRESSV, MAG, MIN, MIP filter
// BLOOMPROBE delta (1432 §5 remainder): scissor + render-state words +
// sampler0 lodBias/aniso + bound slot0 tex dims, same capture point.
int s_bloomScissor[4] = {}; // left, top, right, bottom
unsigned s_bloomScissorTest = 0;
unsigned s_bloomRs[11] = {}; // ALPHABLEND/SRC/DEST/COLORWRITE/ZEN/ZFUNC/STENCIL/ATEST/AFUNC/AREF/CULL
unsigned s_bloomLodBiasBits = 0, s_bloomMaxAniso = 0;
unsigned s_bloomTex0W = 0, s_bloomTex0H = 0, s_bloomTex0Levels = 0, s_bloomTex0Fmt = 0;
// PROBES1 P2/P3: last-ended-frame counters for IOS_MetalFrameSnapshot.
unsigned s_snapFrame = 0, s_snapDraws = 0, s_snapBB = 0, s_snapOff = 0;
unsigned s_snapHadBBPass = 0, s_snapPendClear = 0;
unsigned s_snapMainViewDraws = 0, s_snapMissileViewDraws = 0;
unsigned s_snapPostfxDraws = 0, s_snapMissileTexProxyDraws = 0;
// PROBES1 P3: current-frame counters (reset in bookkeeping with the rest).
unsigned s_frameMainViewDraws = 0, s_frameMissileViewDraws = 0;
unsigned s_framePostfxDraws = 0, s_frameMissileTexProxyDraws = 0;
int s_probeCurrentView = 0; // 0 none, 1 main, 2 missile (P3)
int s_probePhase = 0;       // 0 normal, 1 postfx (P3)
// PROBES1 P3 (shocksum): last SAVED_SCREEN mean/max read (Patch 3e),
// filled in the bookkeeping probe block, read via IOS_MetalFrameSnapshot.
float s_savedMean[3] = {0, 0, 0};
float s_savedMax = 0;
bool s_savedOk = false;
unsigned s_savedFrame = 0;
int s_savedReadDue = 0; // FLASHPROBE2: forced saved-screen reads left
// FIXALL presented probe (items 4 flash / 14 hit)
int s_presentedDue = 0, s_presentedItem = 0, s_presentedReadFrames = 0;
// VIDFIX3 probe globals (ui_atoms / rb_postfx / cg_visionsets)
extern "C" unsigned g_iosCineDrawCount;
extern "C" int g_iosCineQuadFull;
extern "C" float g_iosCineQuadW, g_iosCineQuadH;
extern "C" float g_iosExposure, g_iosExposureTarget;
extern "C" int g_iosExposureVolume, g_iosXpoLoaded;
extern "C" char g_iosXpoMap[64];
extern "C" char g_iosVisionName[64];
extern "C" int g_iosVisionChannel;
float s_presentedMaxWhite = 0, s_presentedMaxMean = 0;
unsigned s_hitSigDraws = 0, s_hitVbCol = 0; char s_hitMap[64] = "?";
unsigned s_hitBlendEn = 0, s_hitBlendSrc = 0, s_hitBlendDst = 0; // measured at veil DIP
// HITONLY (FINDINGS-0312 s3/s4.2): track peak sigAlpha/vbCol per
// flash; verdict at flash END (alpha<0.05 after any alpha>=0.10, so
// weak hits verdict too) or 1s after peak. Veil colour/cap in
// cg_draw_indicators.cpp untouched: (0.85,0.05,0.05) cap 0.28.
bool s_hitActive = false;
float s_hitPeakAlpha = 0; unsigned s_hitPeakVbCol = 0;
unsigned s_hitPeakSigDraws = 0, s_hitPeakBlendEn = 0, s_hitPeakBlendSrc = 0, s_hitPeakBlendDst = 0;
char s_hitPeakMap[64] = "?"; double s_hitPeakTime = 0; unsigned s_hitPeakFrame = 0;
float s_hitVerdictPeakAlpha = 0; const char *s_hitVerdictEnd = "?";
// HITSTOCK presented-frame verdict: sample retained presented frame
// every bookkeeping frame while a hit flash is active; track the
// darkest presented mean + its RGB. Verdict PASS/FAIL is on what was
// actually presented, never on veil alpha alone (alpha0.149 PASSed
// while Hamza still saw black, logs-0340).
float s_hitPresMinMean = 1e9f, s_hitPresMinRGB[3] = {0,0,0};
unsigned s_hitPresSamples = 0, s_hitPresDarkFrames = 0;
float s_hitVerdictPresMin = -1, s_hitVerdictPresRGB[3] = {0,0,0};
unsigned s_hitVerdictPresSamples = 0, s_hitVerdictPresDark = 0;
// HITCENSUS: deduped small-backbuffer-draw census for hit window.
struct HitCensusEntry { char mat[48]; int tech; unsigned prims; unsigned blendEn, src, dst, cw, vbCol, vpW, vpH, count, firstFrame; int path; float cov, bx0, by0, bx1, by1; };
HitCensusEntry s_hitCensus[48]; unsigned s_hitCensusCount = 0, s_hitCensusOverflow = 0;
float s_hitCensusBlackA = 0;
unsigned s_hitFeedbackDraws = 0, s_hitVerdictFeedback = 0; // HITFBKILL
void Metal_HitCensusNote(MetalDeviceState*, int, unsigned, unsigned, int);
extern "C" void IOS_ProbeRequestPresentedRead(int frames, int item);
void Metal_HitVerdictTrigger(const char *endReason) {
    if (!s_hitActive) return;
    s_hitSigDraws = s_hitPeakSigDraws; s_hitVbCol = s_hitPeakVbCol;
    s_hitBlendEn = s_hitPeakBlendEn; s_hitBlendSrc = s_hitPeakBlendSrc;
    s_hitBlendDst = s_hitPeakBlendDst;
    snprintf(s_hitMap, sizeof(s_hitMap), "%s", s_hitPeakMap);
    s_hitVerdictPeakAlpha = s_hitPeakAlpha; s_hitVerdictEnd = endReason;
    s_hitVerdictPresMin = s_hitPresSamples ? s_hitPresMinMean : -1;
    s_hitVerdictPresRGB[0] = s_hitPresMinRGB[0];
    s_hitVerdictPresRGB[1] = s_hitPresMinRGB[1];
    s_hitVerdictPresRGB[2] = s_hitPresMinRGB[2];
    s_hitVerdictPresSamples = s_hitPresSamples;
    s_hitVerdictFeedback = s_hitFeedbackDraws;
    s_hitVerdictPresDark = s_hitPresDarkFrames;
    s_hitPresMinMean = 1e9f; s_hitPresSamples = 0; s_hitPresDarkFrames = 0;
    s_hitActive = false; s_hitPeakAlpha = 0; s_hitPeakVbCol = 0;
    for (unsigned ci = 0; ci < s_hitCensusCount; ++ci) {
        HitCensusEntry &e = s_hitCensus[ci];
        IOS_DiagNote("hitcensus: mat=%s tech=%d path=%d prims=%u count=%u firstFrame=%u blendEn=%u src%u/dst%u cw=0x%x vbCol=0x%08x vp=%ux%u cov=%.3f bbox=(%.1f,%.1f)-(%.1f,%.1f)",
                     e.mat, e.tech, e.path, e.prims, e.count, e.firstFrame, e.blendEn, e.src, e.dst, e.cw, e.vbCol, e.vpW, e.vpH, e.cov, e.bx0, e.by0, e.bx1, e.by1);
        printf("hitcensus: mat=%s tech=%d path=%d prims=%u count=%u blendEn=%u src%u/dst%u vbCol=0x%08x cov=%.3f bbox=(%.1f,%.1f)-(%.1f,%.1f)\n",
               e.mat, e.tech, e.path, e.prims, e.count, e.blendEn, e.src, e.dst, e.vbCol, e.cov, e.bx0, e.by0, e.bx1, e.by1); fflush(stdout);
    }
    IOS_DiagNote("hitcensus: total=%u overflow=%u blackAlphaMax=%.3f", s_hitCensusCount, s_hitCensusOverflow, s_hitCensusBlackA);
    printf("hitcensus: total=%u overflow=%u blackAlphaMax=%.3f\n", s_hitCensusCount, s_hitCensusOverflow, s_hitCensusBlackA); fflush(stdout);
    IOS_ProbeRequestPresentedRead(1, 14); // scene read + verdict next bookkeeping
}
// VIDFIX1 white-flash envelope episode (vidA): authored fullscreen
// white fade held alpha=1 for up to ~3.8s; FLASHSLEW capped rate only.
struct FlashEpisode {
    bool active = false, spent = false, readOk = false, cine = false;
    float presMeanPrev = -1, presMeanFirst = -1, presJumpMax = 0, presMeanMax = 0;
    unsigned presSamples = 0;
    double start = 0, lastSeen = 0, lastUpdate = 0, holdStart = 0;
    double fullWhiteMs = 0, authoredHoldMs = 0;
    float presented = 0, target = 0, coverage = 0, peak = 0, maxWhiteFrac = 0;
    int phase = 0; // 0 ramp, 1 hold, 2 decay/spent
    unsigned consecWhite = 0, maxConsecWhite = 0, frames = 0;
    char map[64] = "?"; char ctx[16] = "?"; char readWhy[32] = "none"; char readRt[16] = "none";
    char mat323[64] = "?"; unsigned frame323 = 0; // glitch323 logging only
};
FlashEpisode s_flash;
void Metal_FlashEmitVerdict(const char *endReason) {
    if (!s_flash.active) return;
    double now = CFAbsoluteTimeGetCurrent();
    // FLASHCINE strict presented: flash = abrupt jump. Old build
    // presented 0.877 at cuba loading start (black backing ->
    // authored y=230 cinematic frame, no fade-in). PASS needs
    // sampled presented frames, first mean <=0.35, no jump >0.25.
    // ENCODE192: sampling is first + every 4th frame now.
    bool pass = s_flash.readOk && s_flash.presSamples >= 3
        && s_flash.presMeanFirst >= 0 && s_flash.presMeanFirst <= 0.35f
        && s_flash.presJumpMax <= 0.25f
        && (s_flash.cine || (s_flash.fullWhiteMs <= 400.0 && s_flash.maxConsecWhite <= 15));
    IOS_Verdict(4, "white-flash", pass ? "PASS" : "FAIL",
        "map=%s context=%s cine=%d coverage=%.3f episodeMs=%.0f fullWhiteMs=%.0f maxWhiteFrac=%.3f consecWhiteFrames=%u peakPresented=%.3f authoredHoldMs=%.0f frames=%u presSamples=%u presFirst=%.3f presMax=%.3f presJumpMax=%.3f end=%s readRt=%s readOk=%d why=%s",
        s_flash.map, s_flash.ctx, s_flash.cine ? 1 : 0, s_flash.coverage,
        (now - s_flash.start) * 1000.0, s_flash.fullWhiteMs, s_flash.maxWhiteFrac,
        s_flash.maxConsecWhite, s_flash.peak, s_flash.authoredHoldMs, s_flash.frames,
        s_flash.presSamples, s_flash.presMeanFirst, s_flash.presMeanMax,
        s_flash.presJumpMax,
        endReason, s_flash.readRt, s_flash.readOk ? 1 : 0, s_flash.readWhy);
    IOS_DiagNote("glitch323: kind=white-black-smear map=%s context=%s mat=%s cine=%d target=%.3f presented=%.3f coverage=%.3f authoredHoldMs=%.0f fullWhiteMs=%.0f presFirst=%.3f presMax=%.3f presJumpMax=%.3f maxWhiteFrac=%.3f frame=%u end=%s readRt=%s readOk=%d build=323",
        s_flash.map, s_flash.ctx, s_flash.mat323, s_flash.cine?1:0, s_flash.target, s_flash.presented, s_flash.coverage, s_flash.authoredHoldMs, s_flash.fullWhiteMs, s_flash.presMeanFirst, s_flash.presMeanMax, s_flash.presJumpMax, s_flash.maxWhiteFrac, s_flash.frame323, endReason, s_flash.readRt, s_flash.readOk?1:0);
    s_flash = FlashEpisode();
}
unsigned s_replayBuildsTotal = 0; double s_replayMsTotal = 0;
std::atomic<unsigned> s_midNewKey{0}, s_midEvicted{0}; // DIPS202: bg finish increments
// PROBES1 P7 (skydraw): engine arm, backend DIP consume.
int s_skyArmTech = -1, s_skyArmPass = 0, s_skyArmDecl = 0;
char s_skyArmMat[64] = ""; // FLASHPROBE2: armed skybox material name
bool s_skyArmed = false;
unsigned s_skyArmFrame = 0;
// Phase 2 (shadersum): shader-compile counters. Metal_CompileShader
// itself logs per compile from metal_shader.mm (outside the phase-2
// file set, so that line is NOT touched here); these counters are
// incremented at the only two call sites in this file
// (CreateVertexShader / CreatePixelShader, which every compile flows
// through) and emitted as one shadersum: line per second from
// Metal_EndFrameBookkeeping + as session totals from
// Metal_DiagSessionTotals. Hit/miss split and the slowest hash live
// only inside Metal_CompileShader, so shadersum reports stage
// (vs/ps) instead of hash — see the report for the follow-up.
// Pipeline LRU evictions are counted in Metal_PipelineCacheInsert
// (cap 300); the shader-source-cache LRU lives in metal_shader.mm
// and is NOT counted here.
unsigned s_shaderCompiled = 0;
unsigned s_shaderFailed = 0;
double s_shaderTotalMs = 0.0;
double s_shaderSlowestMs = 0.0;
const char *s_shaderSlowestStage = "vs";
unsigned s_pipelineEvicted = 0;
unsigned s_lastOffscreenFmt = 0;
unsigned s_lastOffscreenW = 0;
unsigned s_lastOffscreenH = 0;

// Texture-summary diagnostics (log-style round, 2026-12-09): the
// decisive texture facts in ONE grep-able line, logged only when the
// lightmap binding changes (or when the UV range first becomes known),
// never repeated unchanged. texsum carries: s12/s13/s14 fmt+size,
// substitution status, lightmap UV range, cumulative draws.
bool s_uvDiagReady = false;
float s_uvLmuMin[2] = {0, 0}, s_uvLmuMax[2] = {0, 0};
// texsum subst= is SUNFIX+BLOOMKILL+DOFKILL in this build: every texture
// substitution from the bloom hunt has been removed — the real diffuse,
// real lightmaps, real env cube and real model-lighting volume are
// bound. The c19 sun specular zero is re-applied (scope-blur fix) and
// the sun visibility uses the engine's no-query path with the sight
// trace removed (rect area only). Bloom is killed code-level in
// RB_BloomLDR (nx_bloom was never registered on iOS) and DOF defaults
// off on iOS (Switch precedent).
// Fog is NOT off in this build — the fogdiag2 r_fog_disable 1 +set
// never took effect, and fog is exonerated for the near wash on the
// washlog evidence (fogF=0.0038 at 2 m), not on a disable test. See
// Metal_TexSumSubst.
bool s_texSumUvPending = false;
unsigned long long s_totalDraws = 0;
// Last lightmap binding printed by texsum/binddiag (fmt,W,H per slot;
// fmt 0 = unbound). Change detection for the "log once per change" rule.
unsigned s_texSumLastFmt[3] = {0, 0, 0};
unsigned s_texSumLastW[3] = {0, 0, 0};
unsigned s_texSumLastH[3] = {0, 0, 0};
bool s_texSumFirst = true;

// Classify a just-encoded draw by its render target. Backbuffer = no
// RT set, or the RT is the backbuffer placeholder surface.
void Metal_NoteDrawTarget(MetalDeviceState *state)
{
    // PROBES1 P3: count first, classify second — main-view draws take
    // the backbuffer early-return below (SCENE shares the placeholder
    // surface), so counting after classification would miss them.
    // postfxDraws includes the bloom chain (inside RB_ProcessPostEffects).
    if (s_probeCurrentView == 1)
        ++s_frameMainViewDraws;
    else if (s_probeCurrentView == 2)
        ++s_frameMissileViewDraws;
    if (s_probePhase == 1)
        ++s_framePostfxDraws;
    {
        GfxImage *mcImg = gfxRenderTargets[R_RENDERTARGET_MISSILE_CAM].image;
        IDirect3DBaseTexture9 *mcTex = mcImg ? mcImg->texture.basemap : nullptr;
        if (mcTex) {
            for (unsigned i = 0; i < 16; ++i) {
                if (state->boundTexture[i] == mcTex) {
                    ++s_frameMissileTexProxyDraws;
                    break;
                }
            }
        }
    }
    if (!state->renderTarget) {
        ++s_frameDrawsBackbuffer;
        return;
    }
    MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
    MetalSurface *bb = Metal_BackbufferSurface(state);
    if (!rt || rt == bb) {
        ++s_frameDrawsBackbuffer;
        return;
    }
    ++s_frameDrawsOffscreen;
    s_lastOffscreenFmt = rt->format;
    s_lastOffscreenW = rt->width;
    s_lastOffscreenH = rt->height;
    // viewprobe (6h round): per-RT draw counts — main view (SCENE, rt=3)
    // vs missile-cam view (MISSILE_CAM, rt=22). Pointer identity against
    // the engine's RT table; the backend sees RTs, not views/cameras.
    if (state->renderTarget == gfxRenderTargets[R_RENDERTARGET_SCENE].surface.color)
        ++s_frameDrawsScene;
    else if (state->renderTarget == gfxRenderTargets[R_RENDERTARGET_MISSILE_CAM].surface.color)
        ++s_frameDrawsMissileCam;
    // mip2probe (6h round): capture the textures actually bound during a
    // draw into MIP2, resolved to MTLTexture (the shader reads the
    // resolved texture, including fallback substitution). One MIP2 draw
    // per frame; the snapshot is logged in EndFrameBookkeeping.
    else if (state->renderTarget == gfxRenderTargets[R_RENDERTARGET_BLOOM_MIP2].surface.color) {
        for (unsigned i = 0; i < 16; ++i) // fix313 probe must not pollute null-slot counter (s9/s10 ~2/frame proven)
            s_mip2DrawBoundTex[i] = state->boundTexture[i] ? Metal_TextureForBinding(state, state->boundTexture[i], (int)i) : nil;
        s_mip2DrawSeen = true;
        // bloomdraw (P5): capture the bound state of this draw. The
        // effective viewport mirrors Metal_SetupDrawState (viewportSet
        // ? viewport : full RT) — logging the raw viewport would
        // falsely convict a stale/zero rect the GPU never used.
        ++s_bloomDrawCount;
        s_bloomVpSet = state->viewportSet;
        s_bloomRtW = rt->width;
        s_bloomRtH = rt->height;
        s_bloomVp[0] = state->viewportSet ? (unsigned)state->viewport.X : 0u;
        s_bloomVp[1] = state->viewportSet ? (unsigned)state->viewport.Y : 0u;
        s_bloomVp[2] = state->viewportSet ? (unsigned)state->viewport.Width : rt->width;
        s_bloomVp[3] = state->viewportSet ? (unsigned)state->viewport.Height : rt->height;
        for (unsigned i = 0; i < 4; ++i) {
            s_bloomVsC0[i] = state->vsConst[0][i];
            s_bloomVsC1[i] = state->vsConst[1][i];
        }
        s_bloomSamp0[0] = (unsigned)state->samplerState[0][D3DSAMP_ADDRESSU];
        s_bloomSamp0[1] = (unsigned)state->samplerState[0][D3DSAMP_ADDRESSV];
        s_bloomSamp0[2] = (unsigned)state->samplerState[0][D3DSAMP_MAGFILTER];
        s_bloomSamp0[3] = (unsigned)state->samplerState[0][D3DSAMP_MINFILTER];
        s_bloomSamp0[4] = (unsigned)state->samplerState[0][D3DSAMP_MIPFILTER];
        // BLOOMPROBE delta: log-only snapshot, no state touched.
        s_bloomScissor[0] = (int)state->scissor.left;
        s_bloomScissor[1] = (int)state->scissor.top;
        s_bloomScissor[2] = (int)state->scissor.right;
        s_bloomScissor[3] = (int)state->scissor.bottom;
        s_bloomScissorTest = (unsigned)state->renderState[D3DRS_SCISSORTESTENABLE];
        s_bloomRs[0] = (unsigned)state->renderState[D3DRS_ALPHABLENDENABLE];
        s_bloomRs[1] = (unsigned)state->renderState[D3DRS_SRCBLEND];
        s_bloomRs[2] = (unsigned)state->renderState[D3DRS_DESTBLEND];
        s_bloomRs[3] = (unsigned)state->renderState[D3DRS_COLORWRITEENABLE];
        s_bloomRs[4] = (unsigned)state->renderState[D3DRS_ZENABLE];
        s_bloomRs[5] = (unsigned)state->renderState[D3DRS_ZFUNC];
        s_bloomRs[6] = (unsigned)state->renderState[D3DRS_STENCILENABLE];
        s_bloomRs[7] = (unsigned)state->renderState[D3DRS_ALPHATESTENABLE];
        s_bloomRs[8] = (unsigned)state->renderState[D3DRS_ALPHAFUNC];
        s_bloomRs[9] = (unsigned)state->renderState[D3DRS_ALPHAREF];
        s_bloomRs[10] = (unsigned)state->renderState[D3DRS_CULLMODE];
        s_bloomLodBiasBits = (unsigned)state->samplerState[0][D3DSAMP_MIPMAPLODBIAS];
        s_bloomMaxAniso = (unsigned)state->samplerState[0][D3DSAMP_MAXANISOTROPY];
        id<MTLTexture> tex0 = s_mip2DrawBoundTex[0];
        s_bloomTex0W = tex0 ? (unsigned)tex0.width : 0;
        s_bloomTex0H = tex0 ? (unsigned)tex0.height : 0;
        s_bloomTex0Levels = tex0 ? (unsigned)tex0.mipmapLevelCount : 0;
        s_bloomTex0Fmt = tex0 ? (unsigned)tex0.pixelFormat : 0;
    }
}

// PROBES1 (P6/P7): fill IOSMetalDrawSnapshot from the current device
// state. Helper lives in this anonymous namespace (Metal_TextureForBinding
// is declared here); the extern "C" wrapper is at global scope below.
static bool Metal_FillDrawSnapshot(IOSMetalDrawSnapshot *out)
{
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (!state || !out)
        return false;
    memset(out, 0, sizeof(*out));
    out->srcBlend = (unsigned)state->renderState[D3DRS_SRCBLEND];
    out->dstBlend = (unsigned)state->renderState[D3DRS_DESTBLEND];
    out->streamStride0 = state->streamStride[0];
    out->streamOffset0 = state->streamOffset[0];
    memcpy(out->vsConst, state->vsConst, sizeof(out->vsConst));
    memcpy(out->psConst, state->psConst, sizeof(out->psConst));
    static const unsigned kSampIdx[6] = {1, 2, 3, 5, 6, 7}; // ADDRESSU/V/W, MAG/MIN/MIP
    for (unsigned i = 0; i < 5; ++i) {
        id<MTLTexture> tex = Metal_TextureForBinding(state, state->boundTexture[i], (int)i);
        if (tex) {
            out->tex[i].w = (unsigned)tex.width;
            out->tex[i].h = (unsigned)tex.height;
            out->tex[i].levels = (unsigned)tex.mipmapLevelCount;
            out->tex[i].fmt = (unsigned)tex.pixelFormat;
            out->tex[i].type = (unsigned)tex.textureType;
            out->tex[i].arrayLen = (unsigned)tex.arrayLength;
        }
        for (unsigned s = 0; s < 6; ++s)
            out->tex[i].samp[s] = (unsigned)state->samplerState[i][kSampIdx[s]];
    }
    return true;
}
bool s_frameHadPass = false;
bool s_frameWaitDone = false; // render thread only: a frame slot was waited on
// PHASE190 freeze accounting (item76): every wait must be matched by
// exactly one signal, on Present, Reset, query-flush and readback paths.
unsigned s_phase190Waits = 0, s_phase190Signals = 0;
unsigned s_phase190Recoveries = 0, s_phase190Consumed = 0;
static std::atomic<unsigned> s_pres368[12]{}; //368 pres368 storage (see counts fn below)
static void Pres368Max(unsigned i,unsigned v){unsigned c=s_pres368[i].load(std::memory_order_relaxed);
 while(v>c&&!s_pres368[i].compare_exchange_weak(c,v,std::memory_order_relaxed)){}}
// FREEZE191: present backlog accounting. Hamza build190 Vorkuta logs:
// rendered=53 presented=1 dropped=52 in one second, then rendered=0
// forever, no phase190 slot timeout in 20s, and 54 presented handlers
// flushed after resign/becomeActive. Presents were queueing far ahead
// of the compositor until the engine blocked unbounded. Cap the lag.
std::atomic<unsigned> s_presentCommits191{0};
std::atomic<unsigned> s_nc262Gated{0}; // nc262
extern "C" unsigned Metal_Nc262Gated(void){ return s_nc262Gated.load(std::memory_order_acquire); }
std::atomic<unsigned> s_freeze191Recoveries{0};
// scopelog (M): last halfPixel uniform written by
// Metal_BindShaderUniforms (expect 0,0 after the half-pixel fix).
// Read by the Metal scopelog line in Metal_EndFrameBookkeeping.
float s_lastHalfPixelX = 0.0f;
float s_lastHalfPixelY = 0.0f;

// Single cached swap chain (the app creates one device).
MetalSwapChain *s_swapChain = nullptr;

void Metal_InvalidatePipeline(MetalDeviceState *state)
{
    // 0 is the dirty marker: a real key is never 0 (FNV-1a OR-ed with 1).
    state->pipelineKey = 0;
    state->depthStencilKey = 0;
}

// ENCODE192 split invalidation: SetRenderState used to zero BOTH
// keys on ANY change, so the next draw recomputed both keys + map
// lookups even when nothing pipeline/DS-relevant changed (cull,
// stencil ref, depth bias, blend factor, scissor, alpha test are
// encoder/uniform state, re-applied per draw regardless). Only the
// states below feed Metal_PipelineKey / Metal_DepthStencilKey
// (verified against both key builders + Metal_BuildPipeline).
unsigned s_encode192RsSkip = 0;
extern "C" unsigned Metal_Encode192RsSkip(void) { return s_encode192RsSkip; }
static bool Metal_RsFeedsPipeline(unsigned idx)
{
    switch (idx) {
    case D3DRS_ALPHABLENDENABLE: case D3DRS_SRCBLEND:
    case D3DRS_DESTBLEND: case D3DRS_BLENDOP:
    case D3DRS_SEPARATEALPHABLENDENABLE: case D3DRS_SRCBLENDALPHA:
    case D3DRS_DESTBLENDALPHA: case D3DRS_BLENDOPALPHA:
    case D3DRS_COLORWRITEENABLE:
        return true;
    default:
        return false;
    }
}
static bool Metal_RsFeedsDepthStencil(unsigned idx)
{
    switch (idx) {
    case D3DRS_ZENABLE: case D3DRS_ZFUNC: case D3DRS_ZWRITEENABLE:
    case D3DRS_STENCILENABLE: case D3DRS_STENCILFUNC:
    case D3DRS_STENCILFAIL: case D3DRS_STENCILZFAIL:
    case D3DRS_STENCILPASS: case D3DRS_STENCILMASK:
    case D3DRS_STENCILWRITEMASK: case D3DRS_TWOSIDEDSTENCILMODE:
    case D3DRS_CCW_STENCILFUNC: case D3DRS_CCW_STENCILFAIL:
    case D3DRS_CCW_STENCILZFAIL: case D3DRS_CCW_STENCILPASS:
        return true;
    default:
        return false;
    }
}

// D3D9 default render states (spec defaults — the skeleton's
// renderState[] starts zeroed, which is wrong for e.g. ZWRITEENABLE).
// Applied once per device, before the first draw; the engine's
// R_SetInitialContextState overrides the ones it cares about via
// SetRenderState afterwards.
void Metal_EnsureStateDefaults(MetalDeviceState *state)
{
    if (!state || state->defaultsDone)
        return;
    state->defaultsDone = true;
    DWORD *rs = state->renderState;
    rs[D3DRS_ZENABLE] = D3DZB_TRUE;
    rs[D3DRS_FILLMODE] = D3DFILL_SOLID;
    rs[D3DRS_ZWRITEENABLE] = TRUE;
    rs[D3DRS_SRCBLEND] = D3DBLEND_ONE;
    rs[D3DRS_DESTBLEND] = D3DBLEND_ZERO;
    rs[D3DRS_CULLMODE] = D3DCULL_CCW;
    rs[D3DRS_ZFUNC] = D3DCMP_LESSEQUAL;
    rs[D3DRS_ALPHAFUNC] = D3DCMP_ALWAYS;
    rs[D3DRS_STENCILFAIL] = D3DSTENCILOP_KEEP;
    rs[D3DRS_STENCILZFAIL] = D3DSTENCILOP_KEEP;
    rs[D3DRS_STENCILPASS] = D3DSTENCILOP_KEEP;
    rs[D3DRS_STENCILFUNC] = D3DCMP_ALWAYS;
    rs[D3DRS_STENCILMASK] = 0xFFFFFFFFu;
    rs[D3DRS_STENCILWRITEMASK] = 0xFFFFFFFFu;
    rs[D3DRS_CCW_STENCILFAIL] = D3DSTENCILOP_KEEP;
    rs[D3DRS_CCW_STENCILZFAIL] = D3DSTENCILOP_KEEP;
    rs[D3DRS_CCW_STENCILPASS] = D3DSTENCILOP_KEEP;
    rs[D3DRS_CCW_STENCILFUNC] = D3DCMP_ALWAYS;
    rs[D3DRS_COLORWRITEENABLE] = 0xFu;
    rs[D3DRS_COLORWRITEENABLE1] = 0xFu;
    rs[D3DRS_COLORWRITEENABLE2] = 0xFu;
    rs[D3DRS_COLORWRITEENABLE3] = 0xFu;
    rs[D3DRS_BLENDOP] = D3DBLENDOP_ADD;
    rs[D3DRS_BLENDOPALPHA] = D3DBLENDOP_ADD;
    rs[D3DRS_SRCBLENDALPHA] = D3DBLEND_ONE;
    rs[D3DRS_DESTBLENDALPHA] = D3DBLEND_ZERO;
    rs[D3DRS_BLENDFACTOR] = 0xFFFFFFFFu;
    rs[D3DRS_POINTSIZE] = Metal_BitsOfFloat(1.0f);
    rs[D3DRS_POINTSIZE_MIN] = Metal_BitsOfFloat(1.0f);
    rs[D3DRS_POINTSIZE_MAX] = Metal_BitsOfFloat(64.0f);
}

} // namespace

// Build Q (linefix3): whether a backbuffer pass ran this frame. Defined
// here at GLOBAL scope (not inside the anonymous namespace above) so
// metal_target.mm can set it via the extern in metal_internal.h; the
// Present gate reads it and EndFrameBookkeeping clears it.
bool s_frameHadBackbufferPass = false;

// Called from Metal_Present (metal_present.mm) after each commit.
// Defined here at global scope (not inside the anonymous namespace
// above) so metal_present.mm can link to it; the counter itself lives
// in the anonymous namespace with the other frame counters.
void Metal_NotePresentCommit(void)
{
    ++s_frameCmdBufsCommitted;
}

namespace {

// Forward declaration (defined with the draw-state helpers below).
void Metal_RenderTargetSize(MetalDeviceState *state, unsigned *w, unsigned *h);
// Forward declaration (defined below): builds decl->vertexDesc from
// decl->elements/count. Used by Metal_BuildVertexDeclFromElements
// (journal replay, global scope below) as well as CreateVertexDeclaration.
void Metal_BuildVertexDescriptor(MetalVertexDecl *decl);

// ---------------------------------------------------------------------------
// Pipeline key + cache
// ---------------------------------------------------------------------------
// Key fields (per the brief): VS ptr, PS ptr, decl ptr, RT pixel format,
// depth pixel format, blend enable/src/dst + separate-alpha state, depth
// write/test func, stencil state, cull mode, fill mode, scissor enable.
// Cull/fill/scissor are encoder state in Metal, not pipeline state, but
// they are folded into the key anyway (harmless: only extra lookups).
// PIPEKEY: content identity for compiled shaders, never-reused unique
// id for uncompiled/failed (nil entries stay per-object; a freed
// object's entry can never false-hit a reused address).
uint64_t Metal_ShaderIdentity(const MetalShader *sh, uint32_t *compiledOut)
{
    if (!sh) { *compiledOut = 0; return 0; }
    if (sh->compiled && sh->function && sh->contentHash) {
        *compiledOut = 1;
        return sh->contentHash;
    }
    *compiledOut = 0;
    return sh->uniqueId;
}
std::atomic<uint64_t> s_nextShaderId{1};
unsigned s_pipeHits = 0, s_pipeMisses = 0, s_pipeNilHits = 0, s_pipeAbaGuard = 0;
unsigned s_fps189DeclHits = 0, s_fps189TexHits = 0, s_fps189SampHits = 0;
// LOGSYS cause counters defined at global scope below (extern in
// metal_internal.h; defining them in this anonymous namespace made
// every use ambiguous).
uint64_t s_worstFrameUs = 0;
double s_launchTime = 0;
// LOGSYS midgamebuild reason: keys ever inserted this session.
std::unordered_set<uint64_t> s_seenPipeKeys;
const char *s_currentBuildReason = "new-key";

// PIPECACHE (2026-12-11): the key is now exactly descriptor identity.
// The old key also folded in z/stencil/cull/fill/scissor (encoder /
// depth-stencil state, NOT pipeline state), unnormalized blend
// factors (stale when blend disabled or separate-alpha off), raw
// stream strides, device and compiled flags — the same descriptor
// under many keys evicted itself from the 300-cap cache (measured
// pipeEvict=44899 in one Cuba session). Fields below mirror
// Metal_MakePipelineDescriptor exactly: vs/ps/decl content identity,
// EFFECTIVE strides, normalized color format, depth format, blend
// normalized as the descriptor builder does (disabled -> One/Zero/
// Add; separate-alpha off -> alpha := RGB), writeMask.
struct Metal_PipelineKeyData {
    uint64_t vs, ps, decl;
    uint32_t rtFormat, depthFormat;
    uint32_t streamStride0, streamStride1, streamStride2;
    uint32_t blendEnable, srcBlend, dstBlend, blendOp;
    uint32_t srcBlendAlpha, dstBlendAlpha, blendOpAlpha;
    uint32_t colorWriteMask;
};

// Key from normalized descriptor fields — shared by the live path
// (Metal_PipelineKey) and journal replay into the cache, so a
// replayed tuple lands under exactly the key play will request.
// Callers pass blend already alpha-resolved; disabled blend is
// canonicalized here, matching Metal_NormalizeBlend.
// FPS189: splitmix-style field mixing replaces byte-at-a-time FNV
// over 60-80 byte key structs on every draw. Cache-local identity
// only; journal tuples store fields and recompute through here.
static inline uint64_t Metal_Mix64(uint64_t h, uint64_t v) {
    uint64_t z = h + v + 0x9e3779b97f4a7c15ull;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}
uint64_t Metal_PipelineKeyFromFields(uint64_t vs, uint64_t ps, uint64_t decl,
                                     const unsigned strides[3],
                                     uint32_t colorFmt, uint32_t depthFmt,
                                     bool blendEnable,
                                     uint32_t srcRGB, uint32_t dstRGB, uint32_t opRGB,
                                     uint32_t srcA, uint32_t dstA, uint32_t opA,
                                     uint32_t writeMask)
{
    Metal_PipelineKeyData d;
    std::memset(&d, 0, sizeof(d)); // padding bytes must not affect the hash
    d.vs = vs; d.ps = ps; d.decl = decl;
    d.streamStride0 = strides[0];
    d.streamStride1 = strides[1];
    d.streamStride2 = strides[2];
    // Depth format in the colour slot = depth-only pass (descriptor
    // builder normalizes it to Invalid — mirror that here).
    if (colorFmt == (uint32_t)MTLPixelFormatDepth16Unorm ||
        colorFmt == (uint32_t)MTLPixelFormatDepth32Float ||
        colorFmt == (uint32_t)MTLPixelFormatDepth32Float_Stencil8)
        colorFmt = (uint32_t)MTLPixelFormatInvalid;
    d.rtFormat = colorFmt;
    d.depthFormat = depthFmt;
    d.blendEnable = blendEnable ? 1u : 0u;
    if (!blendEnable) {
        srcRGB = D3DBLEND_ONE; dstRGB = D3DBLEND_ZERO; opRGB = D3DBLENDOP_ADD;
        srcA = D3DBLEND_ONE; dstA = D3DBLEND_ZERO; opA = D3DBLENDOP_ADD;
    }
    d.srcBlend = srcRGB; d.dstBlend = dstRGB; d.blendOp = opRGB;
    d.srcBlendAlpha = srcA; d.dstBlendAlpha = dstA; d.blendOpAlpha = opA;
    d.colorWriteMask = writeMask;
    uint64_t h = 1469598103934665603ull;
    h = Metal_Mix64(h, d.vs); h = Metal_Mix64(h, d.ps); h = Metal_Mix64(h, d.decl);
    h = Metal_Mix64(h, ((uint64_t)d.rtFormat << 32) | d.depthFormat);
    h = Metal_Mix64(h, ((uint64_t)d.streamStride0 << 42) ^ ((uint64_t)d.streamStride1 << 21) ^ d.streamStride2);
    h = Metal_Mix64(h, ((uint64_t)d.blendEnable << 56) ^ ((uint64_t)d.srcBlend << 42) ^ ((uint64_t)d.dstBlend << 28) ^ ((uint64_t)d.blendOp << 14) ^ d.colorWriteMask);
    h = Metal_Mix64(h, ((uint64_t)d.srcBlendAlpha << 42) ^ ((uint64_t)d.dstBlendAlpha << 28) ^ ((uint64_t)d.blendOpAlpha << 14));
    return h | 1ull; // 0 is the dirty marker
}

uint64_t Metal_PipelineKey(MetalDeviceState *state)
{
    const DWORD *rs = state->renderState;
    // Effective strides (mirror Metal_EffectiveStrides): live stride
    // wins when both live and decl-summed are non-zero; a stride no
    // attribute references is cleared.
    unsigned strides[3] = {state->streamStride[0], state->streamStride[1],
                           state->streamStride[2]};
    MetalVertexDecl *decl = state->vertexDecl
        ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    if (decl && decl->vertexDesc) {
        ++s_fps189DeclHits;
        for (unsigned sIdx = 0; sIdx < 3; ++sIdx) {
            const unsigned summed = decl->summedStride[sIdx];
            unsigned eff = (strides[sIdx] && summed) ? strides[sIdx] : summed;
            if (eff && !(decl->attrStreamMask & (1u << sIdx))) eff = 0;
            strides[sIdx] = eff;
        }
    }
    uint32_t rtFormat = 0, depthFormat = 0;
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt)
            rtFormat = (uint32_t)Metal_PixelFormatForD3D(rt->format, false);
    }
    if (rtFormat == 0) {
        // No RT set, or the backbuffer placeholder: the drawable format
        // (same resolution Metal_BuildPipeline applies).
        rtFormat = (uint32_t)(state->layer ? state->layer.pixelFormat
                                           : MTLPixelFormatBGRA8Unorm);
    }
    if (state->depthStencil) {
        MetalSurface *ds = Metal_Unwrap<MetalSurface>(state->depthStencil);
        if (ds)
            depthFormat = (uint32_t)Metal_PixelFormatForD3D(ds->format, false);
    }
    const bool blendEnable = rs[D3DRS_ALPHABLENDENABLE] != 0;
    uint32_t srcRGB = rs[D3DRS_SRCBLEND], dstRGB = rs[D3DRS_DESTBLEND],
             opRGB = rs[D3DRS_BLENDOP];
    uint32_t srcA = srcRGB, dstA = dstRGB, opA = opRGB;
    if (rs[D3DRS_SEPARATEALPHABLENDENABLE]) {
        srcA = rs[D3DRS_SRCBLENDALPHA];
        dstA = rs[D3DRS_DESTBLENDALPHA];
        opA = rs[D3DRS_BLENDOPALPHA];
    }
    return Metal_PipelineKeyFromFields(
        state->vsIdentity, state->psIdentity, state->declIdentity,
        strides, rtFormat, depthFormat, blendEnable,
        srcRGB, dstRGB, opRGB, srcA, dstA, opA,
        rs[D3DRS_COLORWRITEENABLE]);
}

uint64_t Metal_DepthStencilKey(MetalDeviceState *state)
{
    struct KeyData {
        uint32_t zEnable, zFunc, zWrite;
        uint32_t stencilEnable, func, fail, zfail, pass, mask, writeMask;
        uint32_t twoSided, ccwFunc, ccwFail, ccwZFail, ccwPass;
    } d;
    std::memset(&d, 0, sizeof(d)); // padding bytes must not affect the hash
    const DWORD *rs = state->renderState;
    d.zEnable = rs[D3DRS_ZENABLE];
    d.zFunc = rs[D3DRS_ZFUNC];
    d.zWrite = rs[D3DRS_ZWRITEENABLE];
    d.stencilEnable = rs[D3DRS_STENCILENABLE];
    d.func = rs[D3DRS_STENCILFUNC];
    d.fail = rs[D3DRS_STENCILFAIL];
    d.zfail = rs[D3DRS_STENCILZFAIL];
    d.pass = rs[D3DRS_STENCILPASS];
    d.mask = rs[D3DRS_STENCILMASK];
    d.writeMask = rs[D3DRS_STENCILWRITEMASK];
    d.twoSided = rs[D3DRS_TWOSIDEDSTENCILMODE];
    d.ccwFunc = rs[D3DRS_CCW_STENCILFUNC];
    d.ccwFail = rs[D3DRS_CCW_STENCILFAIL];
    d.ccwZFail = rs[D3DRS_CCW_STENCILZFAIL];
    d.ccwPass = rs[D3DRS_CCW_STENCILPASS];
    uint64_t h = 1469598103934665603ull;
    h = Metal_Mix64(h, ((uint64_t)d.zEnable << 42) ^ ((uint64_t)d.zFunc << 28) ^ ((uint64_t)d.zWrite << 14) ^ d.stencilEnable);
    h = Metal_Mix64(h, ((uint64_t)d.func << 42) ^ ((uint64_t)d.fail << 28) ^ ((uint64_t)d.zfail << 14) ^ d.pass);
    h = Metal_Mix64(h, ((uint64_t)d.mask << 32) | d.writeMask);
    h = Metal_Mix64(h, ((uint64_t)d.twoSided << 56) ^ ((uint64_t)d.ccwFunc << 42) ^ ((uint64_t)d.ccwFail << 28) ^ ((uint64_t)d.ccwZFail << 14) ^ d.ccwPass);
    return h | 1ull;
}

void Metal_PipelineCacheInsert(uint64_t key, id<MTLRenderPipelineState> pipeline)
{
    auto it = s_pipelineCache.find(key);
    if (it != s_pipelineCache.end()) {
        it->second.pipeline = pipeline;
        s_pipelineLRU.splice(s_pipelineLRU.begin(), s_pipelineLRU, it->second.lruIt);
        return;
    }
    ++s_pipelineDistinctKeys; // PIPECACHE: working-set proof
    s_seenPipeKeys.insert(key); // LOGSYS
    s_pipelineLRU.push_front(key);
    MetalPipelineCacheEntry entry;
    entry.pipeline = pipeline;
    entry.lruIt = s_pipelineLRU.begin();
    s_pipelineCache.emplace(key, entry);
    g_metalMemPipeCount.fetch_add(1, std::memory_order_relaxed); // P8
    while (s_pipelineCache.size() > kPipelineCacheCap) { // FOV173: 768 thrashed Temple (distinct 1764, evict 996)
        const uint64_t victim = s_pipelineLRU.back();
        s_pipelineLRU.pop_back();
        s_pipelineCache.erase(victim);
        ++s_pipelineEvicted; // Phase 2 (shadersum): pipeline LRU evictions
        g_metalMemPipeCount.fetch_sub(1, std::memory_order_relaxed); // P8
        g_metalMemPipeEvicted.fetch_add(1, std::memory_order_relaxed); // P8
    }
}

// FPS240 gate exports (metal_prewarm.mm enumeration inserts into cache).
extern "C" uint64_t Metal_PipelineKey240(uint64_t vs, uint64_t ps, uint64_t decl,
    const unsigned strides[3], uint32_t colorFmt, uint32_t depthFmt,
    bool blendEnable, uint32_t srcRGB, uint32_t dstRGB, uint32_t opRGB,
    uint32_t srcA, uint32_t dstA, uint32_t opA, uint32_t writeMask) {
    return Metal_PipelineKeyFromFields(vs, ps, decl, strides, colorFmt,
        depthFmt, blendEnable, srcRGB, dstRGB, opRGB, srcA, dstA, opA, writeMask);
}
extern "C" bool Metal_PipelineCacheContains240(uint64_t key) {
    return s_pipelineCache.find(key) != s_pipelineCache.end();
}
extern "C" void Metal_PipelineCacheInsert240(uint64_t key, id<MTLRenderPipelineState> pipe) {
    Metal_PipelineCacheInsert(key, pipe);
}
extern "C" unsigned Metal_PipelineCacheSize240(void) {
    return (unsigned)s_pipelineCache.size();
}

// Phase 2: session shader totals, called by IOS_DiagSessionEnd
// (ios_diag.mm) via the global-scope Metal_DiagSessionTotals below.
// ios-diag only — the session is ending, so a kisakblack line would be
// redundant. Counters are session totals; "so far" because
// backgrounding is not a true session end (the app may resume and
// compile more). NOTE: this MUST be named *Impl — a definition here
// would live in the unnamed namespace (internal linkage) and the
// linker could not see it from ios_diag.o (CI 48472698202).
void Metal_DiagSessionTotalsImpl(void) {
    MetalShaderCompileStats st;
    Metal_GetShaderCompileStats(&st);
    IOS_DiagNote("shadersum: session compiled=%u archive=%u miss=%u distinct=%u fail=%u totalMs=%.1f slowestMs=%.1f slowestStage=%s pipeEvict=%u pipelines=%zu pipeDistinct=%u pipeCap=%u pipeHit=%u pipeMiss=%u pipeNil=%u pipeAba=%u fnCacheHits=%u fnCacheEvicts=%u fnCacheSize=%u fnCacheVerifyFail=%u fnCachePeak=%u boundRepl=%u boundSame=%u danglingTex=%u archiveAddMs=%.0f midgameBuilds=%u (totals so far)",
                 s_shaderCompiled, st.archiveHits, st.archiveMisses, st.distinct, s_shaderFailed, s_shaderTotalMs,
                 s_shaderSlowestMs, s_shaderSlowestStage,
                 s_pipelineEvicted, s_pipelineCache.size(),
                 s_pipelineDistinctKeys, kPipelineCacheCap,
                 s_pipeHits, s_pipeMisses, s_pipeNilHits, s_pipeAbaGuard,
                 st.fnCacheHits, st.fnCacheEvicts, st.fnCacheSize,
                 st.fnCacheVerifyFails, st.fnCachePeak,
                 s_boundReplace.load(std::memory_order_relaxed),
                 s_boundSame.load(std::memory_order_relaxed),
                 s_danglingTex.load(std::memory_order_relaxed),
                 st.archiveAddMs,
                 Metal_MidgameBuildCount());
}

} // namespace

// ===========================================================================
// One-build archive fill (2026-12-11, FINDINGS-20261211-onebuild-archive.md
// §2/§5.3/§8.1/§9): shared pipeline-descriptor construction, descriptor
// journal, midgamebuild log. Global scope (declared in metal_internal.h);
// the anonymous-namespace helpers above (Metal_BlendFactor, Metal_Fnv1a,
// Metal_FormatHasStencil, Metal_BuildVertexDescriptor) are visible here.
// ===========================================================================
namespace {

// Journal file tag: MUST match kMetalShaderCacheTag (metal_shader.mm) /
// kPrewarmTag (metal_prewarm.mm) — a tag bump orphans the old journal
// with the rest of the old shader data, which is the intent.
const char *kMetalJournalTag = "msl5";

std::atomic<bool> s_archiveFillActive{false};
// ALLOCFIX (2026-12-13): eager compile of every code-zone shader
// (813 objects / 486 libraries) during menu load is the allocation
// churn that jetsams iPhone 16 (5517 MB, draws=0, tex 33, metal 85);
// fnCache eviction then recompiles them. Outside building, defer
// compile to first pipeline use; building/fill stays eager.
std::atomic<unsigned> s_lazyDeferred{0}, s_compiledOnUse{0}, s_eagerCompiled{0};
std::atomic<unsigned> s_midgameBuilds{0};
//366 lag365 per-draw counters undone exact: proof obtained in 365,
//gate kept, atomics removed. Stub keeps diag linking, reports zero.
extern "C" void Metal_Lag365Counts(unsigned*o){for(int i=0;i<4;i++)o[i]=0;}
// DROP245: last midgamebuild material (rare; small mutex, log only).
static std::mutex s_lastMidMat245Mutex;
static char s_lastMidMat245[96] = "none";

// Effective layout strides for a descriptor: live stride wins when both
// live and the decl's summed stride are non-zero; otherwise the summed
// stride stands; a stride no attribute references is cleared (VDESCFIX
// — Metal aborts on a layout stride for an unused buffer index). This
// is the exact pre-extraction Metal_BuildPipeline rule, shared by
// Metal_MakePipelineDescriptor and the journal tuple builder so the
// journaled strides are the descriptor's strides.
void Metal_EffectiveStrides(MetalVertexDecl *decl, const unsigned strides[3],
                            unsigned effective[3])
{
    for (unsigned s = 0; s < 3; ++s) {
        const unsigned summed = decl->summedStride[s];
        unsigned eff = (strides[s] && summed) ? strides[s] : summed;
        if (eff && !(decl->attrStreamMask & (1u << s))) eff = 0;
        effective[s] = eff;
    }
}

// Depth format in the colour slot means a depth-only pass: no colour
// attachment. Shared by descriptor construction + journal tuple.
MTLPixelFormat Metal_NormalizedColorFormat(MTLPixelFormat colorFmt)
{
    if (colorFmt == MTLPixelFormatDepth16Unorm ||
        colorFmt == MTLPixelFormatDepth32Float ||
        colorFmt == MTLPixelFormatDepth32Float_Stencil8)
        return MTLPixelFormatInvalid;
    return colorFmt;
}

// Blend canonicalization (§2 trap 1): blending disabled -> canonical
// One/Zero/Add for RGB and alpha, whatever stale factors the caller
// passed. Shared by descriptor construction + journal tuple.
void Metal_NormalizeBlend(bool blendEnable, DWORD *srcRGB, DWORD *dstRGB, DWORD *opRGB,
                          DWORD *srcA, DWORD *dstA, DWORD *opA)
{
    if (blendEnable)
        return;
    *srcRGB = D3DBLEND_ONE;
    *dstRGB = D3DBLEND_ZERO;
    *opRGB = D3DBLENDOP_ADD;
    *srcA = D3DBLEND_ONE;
    *dstA = D3DBLEND_ZERO;
    *opA = D3DBLENDOP_ADD;
}

void Metal_CopyJournalName(char *dst, size_t dstSize, const char *src)
{
    if (!src || !src[0])
        src = "?";
    std::snprintf(dst, dstSize, "%s", src);
    // Journal lines are space-separated key=value; names must not
    // contain spaces (material/map names normally don't).
    for (char *p = dst; *p; ++p)
        if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')
            *p = '_';
}

// Map name + §9 context, derived exactly like the lifesum state in
// ios_diag.mm: mapname dvar empty/"?"/"frontend" (or a Bink movie
// playing over the menu) = menu; map set but no entities yet =
// loading; otherwise game. There is no context global to read.
} // namespace (FIXALL: exported)
extern "C"
void Metal_CurrentMapAndContext(char *mapOut, size_t mapOutSize, const char **contextOut)
{
    const char *map = "?";
    if (Dvar_FindVar("mapname")) {
        const char *m = Dvar_GetString("mapname");
        if (m && m[0])
            map = m;
    }
    Metal_CopyJournalName(mapOut, mapOutSize, map);
    bool movie = false;
    if (Dvar_FindVar("com_movieIsPlaying"))
        movie = Dvar_GetBool("com_movieIsPlaying");
    if (movie || std::strcmp(map, "?") == 0 || std::strcmp(map, "frontend") == 0) {
        *contextOut = "menu";
        return;
    }
    int totalEnt = 0, actors = 0;
    IOS_DiagEntityCounts(&totalEnt, &actors);
    *contextOut = (totalEnt <= 0) ? "loading" : "game";
}
namespace {

// --- Descriptor journal (§5.3) -------------------------------------------
// Line format documented in metal_internal.h. Dedup set is loaded from
// the file on first use; appends happen under the same mutex.
std::mutex s_journalMutex;
std::unordered_set<uint64_t> s_journalSeen;
bool s_journalLoaded = false;

bool Metal_JournalPath(char *out, size_t outSize)
{
    const char *dir = Metal_CacheDir();
    if (!dir || !dir[0])
        return false;
    std::snprintf(out, outSize, "%s/journal-%s.txt", dir, kMetalJournalTag);
    return true;
}

// Dedup identity of a normalized tuple: every descriptor field (decl
// via contentHash + element count; material/tech/pass/map are
// provenance, not identity, and are excluded).
uint64_t Metal_JournalTupleHash(const MetalJournalTuple &t)
{
    uint64_t h = Metal_Fnv1a(&t.vsHash, sizeof(t.vsHash));
    h = Metal_Fnv1a(&t.psHash, sizeof(t.psHash), h);
    h = Metal_Fnv1a(&t.declHash, sizeof(t.declHash), h);
    h = Metal_Fnv1a(&t.declCount, sizeof(t.declCount), h);
    h = Metal_Fnv1a(t.strides, sizeof(t.strides), h);
    h = Metal_Fnv1a(&t.colorFmt, sizeof(t.colorFmt), h);
    h = Metal_Fnv1a(&t.depthFmt, sizeof(t.depthFmt), h);
    const uint32_t blendEnable = t.blendEnable ? 1 : 0;
    h = Metal_Fnv1a(&blendEnable, sizeof(blendEnable), h);
    const DWORD blend[6] = {t.srcRGB, t.dstRGB, t.opRGB, t.srcA, t.dstA, t.opA};
    h = Metal_Fnv1a(blend, sizeof(blend), h);
    h = Metal_Fnv1a(&t.writeMask, sizeof(t.writeMask), h);
    return h;
}

bool Metal_ParseJournalLine(const char *line, MetalJournalTuple *out)
{
    MetalJournalTuple t;
    unsigned long long vs = 0, ps = 0, decl = 0;
    unsigned s0 = 0, s1 = 0, s2 = 0, color = 0, depth = 0, writeMask = 0;
    unsigned blendEn = 0, srcRGB = 0, dstRGB = 0, opRGB = 0, srcA = 0, dstA = 0, opA = 0;
    int tech = -1, pass = -1;
    char material[64] = {}, map[64] = {};
    // elems= is parsed separately below; locate it first because its
    // value contains ';' and ',' but no spaces.
    const char *elems = std::strstr(line, "elems=");
    if (!elems)
        return false;
    elems += 6;
    unsigned elemCount = 0;
    if (std::sscanf(elems, "%u:", &elemCount) != 1 || elemCount > 64)
        return false;
    const char *p = std::strchr(elems, ':');
    if (!p)
        return false;
    ++p;
    for (unsigned i = 0; i < elemCount; ++i) {
        unsigned stream, offset, type, method, usage, usageIndex;
        int consumed = 0;
        if (std::sscanf(p, "%u,%u,%u,%u,%u,%u;%n", &stream, &offset, &type,
                        &method, &usage, &usageIndex, &consumed) != 6)
            return false;
        t.declElements[i].Stream = (WORD)stream;
        t.declElements[i].Offset = (WORD)offset;
        t.declElements[i].Type = (BYTE)type;
        t.declElements[i].Method = (BYTE)method;
        t.declElements[i].Usage = (BYTE)usage;
        t.declElements[i].UsageIndex = (BYTE)usageIndex;
        p += consumed;
    }
    t.declCount = elemCount;
    if (std::sscanf(line,
                    "v1 vs=%llx ps=%llx decl=%llx %*s strides=%u,%u,%u color=%u depth=%u "
                    "blend=%u,%u,%u,%u,%u,%u,%u writeMask=%u tech=%d pass=%d material=%63s map=%63s",
                    &vs, &ps, &decl, &s0, &s1, &s2, &color, &depth,
                    &blendEn, &srcRGB, &dstRGB, &opRGB, &srcA, &dstA, &opA,
                    &writeMask, &tech, &pass, material, map) != 20)
        return false;
    t.vsHash = vs;
    t.psHash = ps;
    t.declHash = decl;
    t.strides[0] = s0;
    t.strides[1] = s1;
    t.strides[2] = s2;
    t.colorFmt = color;
    t.depthFmt = depth;
    t.blendEnable = blendEn != 0;
    t.srcRGB = srcRGB;
    t.dstRGB = dstRGB;
    t.opRGB = opRGB;
    t.srcA = srcA;
    t.dstA = dstA;
    t.opA = opA;
    t.writeMask = writeMask;
    t.techType = tech;
    t.passIndex = pass;
    Metal_CopyJournalName(t.material, sizeof(t.material), material);
    Metal_CopyJournalName(t.map, sizeof(t.map), map);
    *out = t;
    return true;
}

// Caller holds s_journalMutex.
void Metal_LoadJournalSeenLocked(void)
{
    if (s_journalLoaded)
        return;
    s_journalLoaded = true;
    char path[1024];
    if (!Metal_JournalPath(path, sizeof(path)))
        return;
    FILE *f = std::fopen(path, "r");
    if (!f)
        return;
    char line[8192];
    while (std::fgets(line, sizeof(line), f)) {
        MetalJournalTuple t;
        if (Metal_ParseJournalLine(line, &t))
            s_journalSeen.insert(Metal_JournalTupleHash(t));
    }
    std::fclose(f);
}

// Append a normalized tuple if not already journaled. Returns true when
// this tuple was newly written.
bool Metal_JournalAppend(const MetalJournalTuple &t)
{
    std::lock_guard<std::mutex> lock(s_journalMutex);
    Metal_LoadJournalSeenLocked();
    if (!s_journalSeen.insert(Metal_JournalTupleHash(t)).second)
        return false;
    char path[1024];
    if (!Metal_JournalPath(path, sizeof(path)))
        return false;
    FILE *f = std::fopen(path, "a");
    if (!f) {
        Metal_Log("journal: cannot open %s for append", path);
        return false;
    }
    std::fprintf(f, "v1 vs=%016llx ps=%016llx decl=%016llx elems=%u:",
                 (unsigned long long)t.vsHash, (unsigned long long)t.psHash,
                 (unsigned long long)t.declHash, t.declCount);
    for (unsigned i = 0; i < t.declCount; ++i) {
        const D3DVERTEXELEMENT9 &e = t.declElements[i];
        std::fprintf(f, "%u,%u,%u,%u,%u,%u;", (unsigned)e.Stream, (unsigned)e.Offset,
                     (unsigned)e.Type, (unsigned)e.Method, (unsigned)e.Usage,
                     (unsigned)e.UsageIndex);
    }
    std::fprintf(f,
                 " strides=%u,%u,%u color=%u depth=%u blend=%u,%u,%u,%u,%u,%u,%u "
                 "writeMask=%u tech=%d pass=%d material=%s map=%s\n",
                 t.strides[0], t.strides[1], t.strides[2], t.colorFmt, t.depthFmt,
                 t.blendEnable ? 1u : 0u, (unsigned)t.srcRGB, (unsigned)t.dstRGB,
                 (unsigned)t.opRGB, (unsigned)t.srcA, (unsigned)t.dstA,
                 (unsigned)t.opA, (unsigned)t.writeMask, t.techType, t.passIndex,
                 t.material, t.map);
    std::fclose(f);
    return true;
}

} // namespace

void Metal_LazyShaderStats(unsigned *d, unsigned *u, unsigned *e){ if(d)*d=s_lazyDeferred.load(std::memory_order_relaxed); if(u)*u=s_compiledOnUse.load(std::memory_order_relaxed); if(e)*e=s_eagerCompiled.load(std::memory_order_relaxed); }
void Metal_SetArchiveFillActive(bool active)
{
    s_archiveFillActive.store(active, std::memory_order_release);
}

bool Metal_ArchiveFillActive(void)
{
    return s_archiveFillActive.load(std::memory_order_acquire);
}

unsigned Metal_MidgameBuildCount(void)
{
    return s_midgameBuilds.load(std::memory_order_acquire);
}

void Metal_BuildVertexDeclFromElements(MetalVertexDecl *decl,
                                       const D3DVERTEXELEMENT9 *elements,
                                       unsigned count)
{
    if (!decl)
        return;
    if (count > 64)
        count = 64;
    for (unsigned i = 0; i < count; ++i)
        decl->elements[i] = elements[i];
    decl->count = count;
    // Same contentHash as CreateVertexDeclaration (Method excluded).
    uint64_t h = Metal_Fnv1a(&count, sizeof(count));
    for (unsigned i = 0; i < count; ++i) {
        const D3DVERTEXELEMENT9 &e = decl->elements[i];
        h = Metal_Fnv1a(&e.Stream, sizeof(e.Stream), h);
        h = Metal_Fnv1a(&e.Offset, sizeof(e.Offset), h);
        h = Metal_Fnv1a(&e.Type, sizeof(e.Type), h);
        h = Metal_Fnv1a(&e.Usage, sizeof(e.Usage), h);
        h = Metal_Fnv1a(&e.UsageIndex, sizeof(e.UsageIndex), h);
    }
    decl->contentHash = h ? h : 1;
    Metal_BuildVertexDescriptor(decl);
}

int Metal_LoadDescriptorJournal(MetalJournalTuple **out)
{
    if (!out)
        return 0;
    *out = nullptr;
    char path[1024];
    if (!Metal_JournalPath(path, sizeof(path)))
        return 0;
    FILE *f = std::fopen(path, "r");
    if (!f)
        return 0;
    MetalJournalTuple *tuples = nullptr;
    int count = 0, capacity = 0;
    char line[8192];
    while (std::fgets(line, sizeof(line), f)) {
        MetalJournalTuple t;
        if (!Metal_ParseJournalLine(line, &t))
            continue;
        if (count == capacity) {
            capacity = capacity ? capacity * 2 : 64;
            MetalJournalTuple *grown = static_cast<MetalJournalTuple *>(
                std::realloc(tuples, sizeof(MetalJournalTuple) * (size_t)capacity));
            if (!grown) {
                std::free(tuples);
                std::fclose(f);
                return 0;
            }
            tuples = grown;
        }
        tuples[count++] = t;
    }
    std::fclose(f);
    *out = tuples;
    return count;
}

MTLRenderPipelineDescriptor *Metal_MakePipelineDescriptor(
    id<MTLFunction> vs, id<MTLFunction> ps, MetalVertexDecl *decl,
    const unsigned strides[3], MTLPixelFormat colorFmt, MTLPixelFormat depthFmt,
    bool blendEnable, DWORD srcRGB, DWORD dstRGB, DWORD opRGB,
    DWORD srcA, DWORD dstA, DWORD opA, DWORD colorWriteMask)
{
    if (!vs || !ps || !decl || !decl->vertexDesc)
        return nil;
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vs;
    desc.fragmentFunction = ps;
    // Vertex descriptor: a COPY of the declaration's descriptor with the
    // layout strides replaced by the caller's strides (real path: live
    // SetStreamSource strides; synthesis: \u00a73 draw-class triple).
    //
    // WHY: Metal_BuildVertexDescriptor computes each stream's stride as
    // the SUM of its declaration elements' sizes. But the engine builds
    // each material's declaration from a per-material routing SUBSET
    // (Material_LoadPassVertexDecl: only the fields that shader reads),
    // while the vertex buffer still holds FULL vertices at the
    // SetStreamSource stride (world 44, model 32, ...). Whenever the
    // routing omits a field \u2014 e.g. a depth-prepass/shadow VS that reads
    // position only \u2014 the summed stride is SMALLER than the real vertex
    // size, so Metal reads every vertex after the first from the wrong
    // bytes: vertices drift, triangles stretch into long streaks across
    // the screen, colours smear. That is the garbled scene on the
    // drawdiag IPA (logs 2026-12-09 00:44: dip == encoded, cmdBufs=1,
    // bb=2081, constOverflow=0, geometry 27.1 MB \u2014 everything reaches
    // the drawable, only the vertex stepping is wrong).
    //
    // D3D9 semantics: the stride is the SetStreamSource stride, period;
    // the declaration only carries formats/offsets. The copy keeps the
    // shared descriptor untouched (it is also read by
    // Metal_BindVertexBuffers for the base offset).
    MTLVertexDescriptor *vd = [decl->vertexDesc copy];
    unsigned effective[3];
    Metal_EffectiveStrides(decl, strides, effective);
    for (unsigned s = 0; s < 3; ++s) {
        const unsigned live = strides[s];
        const unsigned summed = decl->summedStride[s];
        if (live && !summed) {
            // VDESCFIX: the live SetStreamSource stride is STALE \u2014 the
            // declaration has no attributes on this stream, so setting a
            // layout stride would make the descriptor invalid: Metal
            // aborts in newSerializedDescriptor ("None of the attributes
            // set bufferIndex to N, but MTLVertexDescriptor set buffer
            // layout[N].stride(...)"). This killed zombie_cosmodrome in
            // the sun shadow map draw (19:57:16, SIGABRT): stream 2 had
            // a stale live stride of 4 but no stream-2 attributes, because
            // SetStreamSource strides persist across draws (the engine
            // never clears a stream it stops using) while the shadow VS
            // reads position only. Leave the stride unset (0) \u2014 no vertex
            // data is read from this stream \u2014 and log it once per
            // (decl, stream) so the next log names the exact decl.
            static std::unordered_set<uint64_t> loggedVdesc;
            const uint64_t vkey = ((uint64_t)(uintptr_t)decl << 3) | s;
            if (loggedVdesc.insert(vkey).second) {
                Metal_Log("render: VDESCFAIL decl %p stream %u liveStride=%u summed=0 \u2014 stale SetStreamSource stride, layout stride NOT set (no attributes on this stream)",
                          (const void *)decl, s, live);
            }
        }
        // Diagnostic: prove the mismatch on device, once per decl.
        if (live && summed && live != summed) {
            static std::unordered_set<const void *> loggedDecls;
            if (loggedDecls.insert((const void *)decl).second) {
                Metal_Log("stride: decl %p stream %u summed=%u live=%u \u2014 using live SetStreamSource stride",
                          (const void *)decl, s, summed, live);
            }
        }
        // VDESCFIX safety net (in Metal_EffectiveStrides): a layout
        // stride no attribute references is cleared, so no path can
        // build an invalid descriptor.
        if ((summed || live) && effective[s] == 0 && summed) {
            Metal_Log("render: VDESCFAIL decl %p stream %u stride=%u \u2014 no attribute uses bufferIndex %u, clearing layout stride",
                      (const void *)decl, s, summed, s);
        }
        vd.layouts[s].stride = effective[s];
        if (effective[s]) {
            vd.layouts[s].stepFunction = MTLVertexStepFunctionPerVertex;
            vd.layouts[s].stepRate = 1;
        }
    }
    desc.vertexDescriptor = vd;
    // Colour attachment (depth format in the colour slot = depth-only
    // pass, normalized to Invalid; Invalid input stays Invalid).
    desc.colorAttachments[0].pixelFormat = Metal_NormalizedColorFormat(colorFmt);
    // Depth / stencil attachment formats.
    if (depthFmt != MTLPixelFormatInvalid) {
        desc.depthAttachmentPixelFormat = depthFmt;
        if (Metal_FormatHasStencil(depthFmt))
            desc.stencilAttachmentPixelFormat = depthFmt;
    }
    // Blend, canonicalized when disabled (\u00a72 trap 1) so the descriptor
    // is a pure function of the material pass, not of draw history.
    Metal_NormalizeBlend(blendEnable, &srcRGB, &dstRGB, &opRGB, &srcA, &dstA, &opA);
    MTLRenderPipelineColorAttachmentDescriptor *attach = desc.colorAttachments[0];
    attach.blendingEnabled = blendEnable;
    attach.sourceRGBBlendFactor = Metal_BlendFactor(srcRGB);
    attach.destinationRGBBlendFactor = Metal_BlendFactor(dstRGB);
    attach.rgbBlendOperation = Metal_BlendOp(opRGB);
    attach.sourceAlphaBlendFactor = Metal_BlendFactor(srcA);
    attach.destinationAlphaBlendFactor = Metal_BlendFactor(dstA);
    attach.alphaBlendOperation = Metal_BlendOp(opA);
    MTLColorWriteMask mask = 0;
    if (colorWriteMask & 1) mask |= MTLColorWriteMaskRed;
    if (colorWriteMask & 2) mask |= MTLColorWriteMaskGreen;
    if (colorWriteMask & 4) mask |= MTLColorWriteMaskBlue;
    if (colorWriteMask & 8) mask |= MTLColorWriteMaskAlpha;
    attach.writeMask = mask;
    return desc;
}

namespace {

// DIPS202 (build 202, item 95): synchronous pipeline creation on the
// draw path is the proven remaining dip. Build 201 Vorkuta log:
// worst frames 378.4/158.4/132.5/98.8ms exactly equal pipeBuildMs
// with 70/22/18/67 new pipelines in that second (191 midgamebuilds
// in the session, ~0.4-5ms each, bursting when an effect/material
// first appears). In game context a cache miss now captures the
// descriptor (retains shader functions) and creates the pipeline on
// a background queue; draws for that key skip until ready (a few
// frames of pop-in for that material instead of a 100-378ms hitch).
// Menu/loading/replay/fill keep the exact synchronous path.
struct MetalPipeJob202 {
    MTLRenderPipelineDescriptor *desc = nil;
    id<MTLDevice> device = nil;
    MetalJournalTuple tuple = {};
    int declType = 0;
    char reason[24] = "new-key";
    char context[16] = "game";
};
std::atomic<uint64_t> g_shaderOnUseUs203{0};
static std::atomic<unsigned> s_pipeConc203{0}, s_pipeMaxConc203{0}, s_pipeMaxPend203{0};
static std::atomic<unsigned> s_pipeAsyncQ202{0}, s_pipeAsyncReady202{0},
    s_pipeAsyncSkip202{0}, s_pipeAsyncPending202{0};
extern "C" void Metal_Dips202Counts(unsigned *q, unsigned *ready,
                                    unsigned *skip, unsigned *pending) {
    if (q) *q = s_pipeAsyncQ202.load(std::memory_order_relaxed);
    if (ready) *ready = s_pipeAsyncReady202.load(std::memory_order_relaxed);
    if (skip) *skip = s_pipeAsyncSkip202.load(std::memory_order_relaxed);
    if (pending) *pending = s_pipeAsyncPending202.load(std::memory_order_relaxed);
}
extern "C" void Metal_Dips203Counts(unsigned *maxConc, unsigned *maxPend) {
    if (maxConc) *maxConc = s_pipeMaxConc203.load(std::memory_order_relaxed);
    if (maxPend) *maxPend = s_pipeMaxPend203.load(std::memory_order_relaxed);
}
static std::mutex s_pipeAsyncMutex202;
static std::unordered_set<uint64_t> s_pipePending202;
static std::unordered_map<uint64_t, id<MTLRenderPipelineState>> s_pipeDone202;
static std::atomic<unsigned> s_pipeDoneCount240{0}; // FPS240/FPS258 drain gate
// LOG333 ten new cheap aiming systems, counters only, summary 1/10s:
// a missGame b skipPending c queueFull d drainInserted e buildMsTot
// f buildMsMax g pendMax h concMax i readyDelta j skipDelta.
static std::atomic<unsigned> s_l333[10];
static std::atomic<unsigned long long> s_l333BuildUs{0};
// LOG335: log334 per-draw strstr hook removed in 335 (light fixed/smooth, corona zen0 authored, hook ran on millions of draws/10s). log335 systems are summary-derived in G330SummaryMaybe, zero per-draw cost.

// FPS239 (build 239, item 149): ONE bounded compile lane shared by
// async draw pipelines, journal replay and shader precompile. The
// 238 temple log proved the old shape: replay's 8ms slice checked
// its budget only AFTER building one archive-miss pipeline, and one
// build costs ~100ms, so Zombies ran 6-14fps (frameMs 80-167) for
// as long as replay had tuples, on any device. Nothing that can
// compile may run on the engine/render thread in game context now.
static dispatch_semaphore_t Metal_CompileLane239(void) {
    // FIX319: lane 2->4 + user-initiated QoS below. Build318 log:
    // 156 midgame builds 100-170ms each, maxPend174, 35246 skipped
    // draws behind 2 utility lanes; archiveAddMs already fixed 318.
    static dispatch_semaphore_t sem = dispatch_semaphore_create(4);
    return sem;
}
static std::atomic<unsigned> s_replayPending239{0}, s_replayBuilt239{0},
    s_replayFailed239{0}, s_shaderBg239{0}, s_shaderBgSkip239{0};
static std::mutex s_shaderBgMutex239;
static std::unordered_set<uint64_t> s_shaderBgPending239, s_shaderBgDone239,
    s_shaderBgFailed239;

static bool Metal_MakePipeJob202(MetalDeviceState *state, MetalPipeJob202 &job)
{
    MetalShader *vs = state->vertexShader ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
    MetalShader *ps = state->pixelShader ? Metal_Unwrap<MetalShader>(state->pixelShader) : nullptr;
    MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    if (!vs || !vs->compiled || !vs->function) {
        Metal_Log("pipeline: no compiled vertex shader (vs=%p compiled=%d), skipping draw",
                  (void *)vs, vs ? (int)vs->compiled : 0);
        return false;
    }
    if (!ps || !ps->compiled || !ps->function) {
        Metal_Log("pipeline: no compiled pixel shader (ps=%p compiled=%d), skipping draw",
                  (void *)ps, ps ? (int)ps->compiled : 0);
        return false;
    }
    if (!decl || !decl->vertexDesc) {
        Metal_Log("pipeline: no vertex declaration, skipping draw");
        return false;
    }
    const DWORD *rs = state->renderState;
    if (rs[D3DRS_FILLMODE] == D3DFILL_WIREFRAME || rs[D3DRS_FILLMODE] == D3DFILL_POINT) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("pipeline: wireframe/point fill has no Metal equivalent \u2014 rendering solid (debug-only techniques)");
        }
    }
    MTLPixelFormat colorFmt = MTLPixelFormatInvalid;
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt)
            colorFmt = Metal_PixelFormatForD3D(rt->format, false);
    }
    if (colorFmt == MTLPixelFormatInvalid)
        colorFmt = state->layer ? state->layer.pixelFormat : MTLPixelFormatBGRA8Unorm;
    MTLPixelFormat depthFmt = MTLPixelFormatInvalid;
    if (state->depthStencil) {
        MetalSurface *ds = Metal_Unwrap<MetalSurface>(state->depthStencil);
        if (ds)
            depthFmt = Metal_PixelFormatForD3D(ds->format, false);
    }
    const bool blendEnable = rs[D3DRS_ALPHABLENDENABLE] != 0;
    DWORD srcRGB = rs[D3DRS_SRCBLEND], dstRGB = rs[D3DRS_DESTBLEND], opRGB = rs[D3DRS_BLENDOP];
    DWORD srcA = srcRGB, dstA = dstRGB, opA = opRGB;
    if (rs[D3DRS_SEPARATEALPHABLENDENABLE]) {
        srcA = rs[D3DRS_SRCBLENDALPHA];
        dstA = rs[D3DRS_DESTBLENDALPHA];
        opA = rs[D3DRS_BLENDOPALPHA];
    }
    const unsigned strides[3] = {state->streamStride[0], state->streamStride[1],
                                 state->streamStride[2]};
    MTLRenderPipelineDescriptor *desc = Metal_MakePipelineDescriptor(
        vs->function, ps->function, decl, strides, colorFmt, depthFmt,
        blendEnable, srcRGB, dstRGB, opRGB, srcA, dstA, opA,
        rs[D3DRS_COLORWRITEENABLE]);
    if (!desc)
        return false;
    id<MTLBinaryArchive> shaderArchive = Metal_GetShaderArchive(state->device);
    if (shaderArchive) desc.binaryArchives = @[ shaderArchive ];
    job.desc = desc;
    job.device = state->device;
    MetalJournalTuple &tuple = job.tuple;
    tuple.vsHash = vs->contentHash;
    tuple.psHash = ps->contentHash;
    tuple.declHash = decl->contentHash;
    tuple.declCount = decl->count <= 64 ? decl->count : 64;
    for (unsigned i = 0; i < tuple.declCount; ++i)
        tuple.declElements[i] = decl->elements[i];
    Metal_EffectiveStrides(decl, strides, tuple.strides);
    tuple.colorFmt = (uint32_t)Metal_NormalizedColorFormat(colorFmt);
    tuple.depthFmt = (uint32_t)depthFmt;
    tuple.blendEnable = blendEnable;
    tuple.srcRGB = srcRGB; tuple.dstRGB = dstRGB; tuple.opRGB = opRGB;
    tuple.srcA = srcA; tuple.dstA = dstA; tuple.opA = opA;
    Metal_NormalizeBlend(blendEnable, &tuple.srcRGB, &tuple.dstRGB, &tuple.opRGB,
                         &tuple.srcA, &tuple.dstA, &tuple.opA);
    tuple.writeMask = rs[D3DRS_COLORWRITEENABLE];
    tuple.techType = g_metalCurrentTechType;
    tuple.passIndex = g_metalCurrentPassIndex;
    Metal_CopyJournalName(tuple.material, sizeof(tuple.material),
                          g_metalCurrentMaterialName);
    const char *context = "game";
    Metal_CurrentMapAndContext(tuple.map, sizeof(tuple.map), &context);
    std::snprintf(job.context, sizeof(job.context), "%s", context);
    job.declType = g_metalCurrentVertDeclType;
    std::snprintf(job.reason, sizeof(job.reason), "%s", s_currentBuildReason);
    return true;
}

static void Metal_FinishPipeJob202(const MetalPipeJob202 &job,
                                   id<MTLRenderPipelineState> pipeline,
                                   double buildMs, uint64_t key,
                                   const MetalShaderCompileStats &statsBefore,
                                   const MetalShaderCompileStats &statsAfter,
                                   NSError *error)
{
    if (!pipeline) {
        Metal_Log("pipeline: build failed for key %llu: %s", (unsigned long long)key,
                  error ? [[error localizedDescription] UTF8String] : "unknown error");
        return;
    }
    const MetalJournalTuple &tuple = job.tuple;
    // DIPS203: journal every tuple (dedup inside), archive hits too,
    // so replay prewarms new-area pipelines next launch instead of
    // rediscovering them mid-fight.
    Metal_JournalAppend(tuple);
    if (statsAfter.archiveMisses <= statsBefore.archiveMisses)
        return;
    if (!Metal_ArchiveFillActive()) {
        IOS_LogsysCount(3);
        if (!strcmp(job.reason,"evicted-repeat")) s_midEvicted.fetch_add(1, std::memory_order_relaxed);
        else s_midNewKey.fetch_add(1, std::memory_order_relaxed);
        const unsigned n = s_midgameBuilds.fetch_add(1, std::memory_order_acq_rel) + 1;
        { std::lock_guard<std::mutex> lk245(s_lastMidMat245Mutex);
          snprintf(s_lastMidMat245, sizeof(s_lastMidMat245), "%s",
                   tuple.material ? tuple.material : "none"); } // DROP245
        Metal_Log("midgamebuild: n=%u kind=pipeline material=%s tech=%d pass=%d map=%s "
                  "vs=%016llx ps=%016llx decl=%016llx declType=%d strides=%u,%u,%u color=%u depth=%u "
                  "blend=%u,%u,%u,%u blendA=%u,%u,%u writeMask=%u ms=%.1f context=%s reason=%s",
                  n, tuple.material, tuple.techType, tuple.passIndex, tuple.map,
                  (unsigned long long)tuple.vsHash, (unsigned long long)tuple.psHash,
                  (unsigned long long)tuple.declHash,
                  job.declType,
                  tuple.strides[0], tuple.strides[1], tuple.strides[2],
                  tuple.colorFmt, tuple.depthFmt,
                  tuple.blendEnable ? 1u : 0u, (unsigned)tuple.srcRGB,
                  (unsigned)tuple.dstRGB, (unsigned)tuple.opRGB,
                  (unsigned)tuple.srcA, (unsigned)tuple.dstA,
                  (unsigned)tuple.opA,
                  (unsigned)tuple.writeMask, buildMs, job.context,
                  job.reason);
    }
}

id<MTLRenderPipelineState> Metal_BuildPipeline(MetalDeviceState *state, uint64_t key)
{
    MetalPipeJob202 job;
    if (!Metal_MakePipeJob202(state, job))
        return nil;
    MetalShaderCompileStats statsBefore, statsAfter;
    Metal_GetShaderCompileStats(&statsBefore);
    const double buildT0 = CFAbsoluteTimeGetCurrent();
    NSError *error = nil;
    id<MTLRenderPipelineState> pipeline = Metal_CreateRenderPipeline(job.device, job.desc, &error);
    const double buildMs = (CFAbsoluteTimeGetCurrent() - buildT0) * 1000.0;
    Metal_GetShaderCompileStats(&statsAfter);
    Metal_FinishPipeJob202(job, pipeline, buildMs, key, statsBefore, statsAfter, error);
    return pipeline;
}

// Returns: 1 ready (inserted), 0 pending (skip draw), -1 not async.
static int Metal_AsyncPipe202(MetalDeviceState *state, uint64_t key)
{
    {
        std::lock_guard<std::mutex> lock(s_pipeAsyncMutex202);
        auto done = s_pipeDone202.find(key);
        if (done != s_pipeDone202.end()) {
            id<MTLRenderPipelineState> pipe = done->second;
            s_pipeDone202.erase(done);
            Metal_PipelineCacheInsert(key, pipe);
            state->pipeline = pipe;
            state->pipelineKey = key;
            return pipe != nil ? 1 : 0;
        }
        if (s_pipePending202.count(key)) {
            s_l333[1].fetch_add(1,std::memory_order_relaxed);
            s_pipeAsyncSkip202.fetch_add(1, std::memory_order_relaxed);
            return 0;
        }
        if (s_pipePending202.size() >= 256) {
            s_l333[2].fetch_add(1,std::memory_order_relaxed);
            // FPS239: queue full in game = skip draw, NEVER the old
            // synchronous fallback (one build ~100ms = one 10fps frame).
            char qmap[64]; const char *qctx = "menu";
            Metal_CurrentMapAndContext(qmap, sizeof(qmap), &qctx);
            if (strcmp(qctx, "game") == 0 && !Metal_ArchiveFillActive()) {
                s_pipeAsyncSkip202.fetch_add(1, std::memory_order_relaxed);
                return 0;
            }
            return -1;
        }
    }
    char map[64]; const char *context = "menu";
    Metal_CurrentMapAndContext(map, sizeof(map), &context);
    // FPS243: a gameplay pipeline miss builds OFF the frame thread
    // (async lane below) and the draw returns when ready. Build240/241
    // skipped it forever + IOS_Verdict/JournalAppend per miss:
    // 308084 skipped draws, white holes/blue geometry, 22fps log spam
    // (Hamza photos/logs 1978b3d8). Building screen stays first-launch
    // only (242); this is no building screen, no frame-thread compile.
    static std::atomic<unsigned> s_miss243{0};
    if (strcmp(context, "game") == 0 && !Metal_ArchiveFillActive()) {
        const unsigned n243 = s_miss243.fetch_add(1, std::memory_order_relaxed) + 1;
        if (n243 == 1 || (n243 % 500) == 0) {
            IOS_DiagNote("fps243: missAsync=%u map=%s material=%s syncCompile=0 build=243",
                         n243, map, g_metalCurrentMaterialName ? g_metalCurrentMaterialName : "?");
            IOS_Verdict(153, "fps243visual", "ARMED",
                "missAsync=%u,map=%s,skipForever=0,verdictSpam=0,building=firstLaunchOnly,build=243", n243, map);
        }
    }
    if (strcmp(context, "game") != 0 || Metal_ArchiveFillActive())
        return -1;
    MetalPipeJob202 job;
    if (!Metal_MakePipeJob202(state, job)) {
        // Bad shader/decl: cache nil synchronously exactly as before.
        Metal_PipelineCacheInsert(key, nil);
        state->pipeline = nil;
        state->pipelineKey = key;
        return 0;
    }
    {
        std::lock_guard<std::mutex> lock(s_pipeAsyncMutex202);
        if (s_pipePending202.count(key)) {
            s_pipeAsyncSkip202.fetch_add(1, std::memory_order_relaxed);
            return 0;
        }
        s_pipePending202.insert(key);
    }
    s_l333[0].fetch_add(1,std::memory_order_relaxed);
    s_pipeAsyncQ202.fetch_add(1, std::memory_order_relaxed);
    unsigned pend203 = s_pipeAsyncPending202.fetch_add(1, std::memory_order_relaxed) + 1;
    unsigned prevPend203 = s_pipeMaxPend203.load(std::memory_order_relaxed);
    while (pend203 > prevPend203 &&
           !s_pipeMaxPend203.compare_exchange_weak(prevPend203, pend203)) {}
    s_pipeAsyncSkip202.fetch_add(1, std::memory_order_relaxed);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            // FIX319: at most 4 concurrent compiles, user-initiated QoS
            // so a new-area burst cannot steal frame CPU (FPS252).
            dispatch_semaphore_wait(Metal_CompileLane239(), DISPATCH_TIME_FOREVER);
            unsigned conc203 = s_pipeConc203.fetch_add(1, std::memory_order_relaxed) + 1;
            unsigned prevMax203 = s_pipeMaxConc203.load(std::memory_order_relaxed);
            while (conc203 > prevMax203 &&
                   !s_pipeMaxConc203.compare_exchange_weak(prevMax203, conc203)) {}
            MetalShaderCompileStats statsBefore, statsAfter;
            Metal_GetShaderCompileStats(&statsBefore);
            const double buildT0 = CFAbsoluteTimeGetCurrent();
            NSError *error = nil;
            id<MTLRenderPipelineState> pipeline =
                Metal_CreateRenderPipeline(job.device, job.desc, &error);
            const double buildMs = (CFAbsoluteTimeGetCurrent() - buildT0) * 1000.0;
            Metal_GetShaderCompileStats(&statsAfter);
            s_l333BuildUs.fetch_add((unsigned long long)(buildMs*1000.0),std::memory_order_relaxed);
            { unsigned b333=(unsigned)buildMs; unsigned c333=s_l333[5].load(std::memory_order_relaxed);
              while(b333>c333 && !s_l333[5].compare_exchange_weak(c333,b333,std::memory_order_relaxed)){} }
            Metal_FinishPipeJob202(job, pipeline, buildMs, key,
                                   statsBefore, statsAfter, error);
            {
                std::lock_guard<std::mutex> lock(s_pipeAsyncMutex202);
                s_pipePending202.erase(key);
                s_pipeDone202[key] = pipeline;
                s_pipeDoneCount240.fetch_add(1, std::memory_order_release);
            }
            s_pipeAsyncPending202.fetch_sub(1, std::memory_order_relaxed);
            s_pipeAsyncReady202.fetch_add(1, std::memory_order_relaxed);
            s_pipeConc203.fetch_sub(1, std::memory_order_relaxed);
            dispatch_semaphore_signal(Metal_CompileLane239());
        }
    });
    return 0;
}

bool Metal_EnsurePipeline(MetalDeviceState *state)
{
    // DIPS203 drain, FPS240 gated: no mutex on empty done map
    // (was lock per draw, ~3700/frame in sumpf log).
    if (s_pipeDoneCount240.load(std::memory_order_acquire) > 0) {
        std::lock_guard<std::mutex> lock(s_pipeAsyncMutex202);
        int drained203 = 0;
        for (auto it = s_pipeDone202.begin();
             it != s_pipeDone202.end() && drained203 < 16;) {
            Metal_PipelineCacheInsert(it->first, it->second);
            it = s_pipeDone202.erase(it);
            ++drained203; s_l333[3].fetch_add(1,std::memory_order_relaxed);
        }
        if (drained203)
            s_pipeDoneCount240.fetch_sub((unsigned)drained203, std::memory_order_acq_rel);
    }
    // ALLOCFIX: compile deferred shaders on first use, before the
    // pipeline key (contentHash identity) is computed.
    if (state && state->device) {
        MetalShader *lvs = state->vertexShader ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
        MetalShader *lps = state->pixelShader ? Metal_Unwrap<MetalShader>(state->pixelShader) : nullptr;
        // DIPS203/DROPLOG203: time synchronous shader compile-on-use
        // (new-area first use) so drop lines can name it as cause.
        // Build 234 item141 drop234: first play of a new map compiled
        // hundreds of shaders synchronously on first use (Hamza Nacht
        // start drop; log compiledOnUse=682, first game second 56.9fps).
        // In game context budget sync shader compile to 2ms per 16ms
        // window; draws needing an uncompiled shader skip (pop-in,
        // same trade as dips202 async pipelines) and retry next frame.
        // Menu/loading keep synchronous compile exactly.
        {
            //365 lag365: hamza363 Cuba median37fps draws3.5-9.3k entities903.
            //Metal_CurrentMapAndContext loops ALL entities + 4 dvar finds and
            //ran on EVERY draw here, even compiled-shader pipe hits:
            //~5.4M entity checks/frame. game234 is only used for an
            //uncompiled shader, so compute it only then, cached per frame.
            //Exact behaviour: same game234 value for every uncompiled draw
            //in the frame; compiled draws never read it. Undo if lag worse.
            static unsigned s_lag365Frame=0xffffffffu; static bool s_lag365Game=false;
            static char s_lag365Map[64]="?";
            const bool need365=(lvs&&!lvs->compiled&&!lvs->compileFailed&&lvs->bytecode)||(lps&&!lps->compiled&&!lps->compileFailed&&lps->bytecode);
            if(need365&&s_lag365Frame!=s_frameIndex){
                s_lag365Frame=s_frameIndex;
                const char *ctx234 = "menu";
                Metal_CurrentMapAndContext(s_lag365Map, sizeof(s_lag365Map), &ctx234);
                s_lag365Game = strcmp(ctx234, "game") == 0 && !Metal_ArchiveFillActive();
            }
            const char *map234 = s_lag365Map;
            const bool game234 = s_lag365Game;
            MetalShader *sh234[2] = { lvs, lps };
            for (int i234 = 0; i234 < 2; ++i234) {
                MetalShader *sh = sh234[i234];
                if (!sh || sh->compiled || sh->compileFailed || !sh->bytecode) continue;
                if (game234) {
                    // FPS239: NEVER compile a shader synchronously in
                    // game. drop234's 2ms budget could not preempt a
                    // single ~50-170ms compile (238 photo: "Compiled
                    // 57 shaders" over 6fps Zombies). Hash is cheap;
                    // precompile by hash on the bounded lane (thread-
                    // safe, outside g_shaderMutex), skip this draw
                    // (pop-in), and once done the sync path below is
                    // a fn-cache hit. Only a hash with no cached
                    // source (never swept by building) falls through
                    // to one synchronous compile, logged.
                    const unsigned tc239 = Metal_ShaderTokenCount(sh->bytecode);
                    if (!tc239) { sh->compileFailed = true; return false; }
                    uint64_t h239 = Metal_Fnv1a(sh->bytecode, tc239 * sizeof(DWORD));
                    const uint8_t stage239 = sh->isPixel ? 1 : 0;
                    h239 = Metal_Fnv1a(&stage239, 1, h239);
                    bool done239 = false, failed239 = false, queue239 = false;
                    {
                        std::lock_guard<std::mutex> lock(s_shaderBgMutex239);
                        done239 = s_shaderBgDone239.count(h239) != 0;
                        failed239 = s_shaderBgFailed239.count(h239) != 0;
                        if (!done239 && !failed239 &&
                            !s_shaderBgPending239.count(h239)) {
                            s_shaderBgPending239.insert(h239);
                            queue239 = true;
                        }
                    }
                    if (!done239 && !failed239) {
                        if (queue239) {
                            id<MTLDevice> dev239 = state->device;
                            const bool pix239 = sh->isPixel;
                            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                @autoreleasepool {
                                    dispatch_semaphore_wait(Metal_CompileLane239(), DISPATCH_TIME_FOREVER);
                                    const bool ok239 = Metal_PrecompileShaderHash(h239, pix239, dev239);
                                    dispatch_semaphore_signal(Metal_CompileLane239());
                                    std::lock_guard<std::mutex> lock(s_shaderBgMutex239);
                                    s_shaderBgPending239.erase(h239);
                                    if (ok239) s_shaderBgDone239.insert(h239);
                                    else s_shaderBgFailed239.insert(h239);
                                }
                            });
                            const unsigned n239 = s_shaderBg239.fetch_add(1, std::memory_order_relaxed) + 1;
                            if (n239 == 1 || (n239 % 100) == 0)
                                IOS_DiagNote("fps239: shaderBgQueued=%u map=%s syncGameCompiles=0 build=243", n239, map234);
                        }
                        s_shaderBgSkip239.fetch_add(1, std::memory_order_relaxed);
                        return false;
                    }
                    if (failed239) {
                        // delay312 (build 312): Hamza Kino logs proved
                        // shaderNoCachedSource=100 in game -- each fell
                        // through to a SYNCHRONOUS compile on the frame
                        // thread (fps=7, frameMs=199). Never sync-compile
                        // in game: copy the bytecode now (small memcpy),
                        // compile the copy on the bounded lane (inserts
                        // fn-cache + writes source cache), skip this
                        // draw; next use is a fn-cache hit. If that bg
                        // compile truly fails the same compile would
                        // fail sync too, so the draw stays skipped.
                        static std::atomic<unsigned> s_noSrc312{0};
                        static std::unordered_set<uint64_t> s_delay312Tried;
                        bool queue312 = false;
                        {
                            std::lock_guard<std::mutex> lock(s_shaderBgMutex239);
                            if (!s_delay312Tried.count(h239) &&
                                !s_shaderBgPending239.count(h239)) {
                                s_delay312Tried.insert(h239);
                                s_shaderBgFailed239.erase(h239);
                                s_shaderBgPending239.insert(h239);
                                queue312 = true;
                            }
                        }
                        if (queue312) {
                            DWORD *copy312 = (DWORD *)malloc(tc239 * sizeof(DWORD));
                            if (copy312) {
                                memcpy(copy312, sh->bytecode, tc239 * sizeof(DWORD));
                                id<MTLDevice> dev312 = state->device;
                                const bool pix312 = sh->isPixel;
                                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                    @autoreleasepool {
                                        dispatch_semaphore_wait(Metal_CompileLane239(), DISPATCH_TIME_FOREVER);
                                        MetalShader *tmp312 = new MetalShader();
                                        tmp312->isPixel = pix312;
                                        tmp312->bytecode = copy312;
                                        tmp312->bytecodeSize = tc239;
                                        const bool ok312 = Metal_CompileShader(tmp312, dev312);
                                        Metal_FreeShader(tmp312);
                                        delete tmp312;
                                        dispatch_semaphore_signal(Metal_CompileLane239());
                                        std::lock_guard<std::mutex> lock(s_shaderBgMutex239);
                                        s_shaderBgPending239.erase(h239);
                                        if (ok312) s_shaderBgDone239.insert(h239);
                                        else s_shaderBgFailed239.insert(h239);
                                    }
                                });
                                const unsigned n312 = s_noSrc312.fetch_add(1, std::memory_order_relaxed) + 1;
                                if (n312 == 1 || (n312 % 100) == 0)
                                    IOS_DiagNote("delay312: shaderNoCachedSourceBgQueued=%u map=%s syncGameCompiles=0 build=312", n312, map234);
                            } else {
                                std::lock_guard<std::mutex> lock(s_shaderBgMutex239);
                                s_shaderBgPending239.erase(h239);
                                s_shaderBgFailed239.insert(h239);
                            }
                        }
                        s_shaderBgSkip239.fetch_add(1, std::memory_order_relaxed);
                        return false;
                    }
                }
                double t203 = CFAbsoluteTimeGetCurrent();
                if (Metal_CompileShader(sh, state->device)) ++s_compiledOnUse;
                const double dt234 = CFAbsoluteTimeGetCurrent() - t203;
                g_shaderOnUseUs203.fetch_add((uint64_t)(dt234 * 1e6),
                    std::memory_order_relaxed);
            }
        }
    }
    // PIPECACHE: memory-warning trim, performed here on the render
    // thread (the cache's owner) down to the old 300 cap.
    if (s_pipeTrimPending.load(std::memory_order_relaxed) &&
        s_pipeTrimPending.exchange(false, std::memory_order_acq_rel)) {
        unsigned trimmed = 0;
        while (s_pipelineCache.size() > kPipelineCacheTrimCap) {
            const uint64_t victim = s_pipelineLRU.back();
            s_pipelineLRU.pop_back();
            s_pipelineCache.erase(victim);
            ++s_pipelineEvicted;
            ++trimmed;
            g_metalMemPipeCount.fetch_sub(1, std::memory_order_relaxed);
            g_metalMemPipeEvicted.fetch_add(1, std::memory_order_relaxed);
        }
        if (trimmed)
            Metal_Log("pipecache: memwarn trim evicted %u, %zu remain (cap %u)",
                      trimmed, s_pipelineCache.size(), kPipelineCacheCap);
        // The bound pipeline may have been evicted; force re-lookup.
        if (state) {
            state->pipeline = nil;
            state->pipelineKey = 0;
        }
    }
    // ENCODE192 fast path: key still valid means no pipeline input
    // changed since it was computed (every input invalidates on
    // change: VS/PS/decl, RT/DS, blend/write states, stream
    // strides, Reset, memwarn trim above). Skip key recompute.
    if (state->pipelineKey != 0 && state->pipeline != nil) {
        ++s_pipeHits;
        return true;
    }
    const uint64_t key = Metal_PipelineKey(state);
    if (key == state->pipelineKey && state->pipeline != nil) {
        ++s_pipeHits;
        return true;
    }
    auto it = s_pipelineCache.find(key);
    if (it != s_pipelineCache.end()) {
        // Cache hit — including a cached nil (failed build): skip quietly.
        state->pipeline = it->second.pipeline;
        state->pipelineKey = key;
        if (it->second.pipeline != nil) {
            ++s_pipeHits;
            // PIPECACHE: O(1) LRU touch (was O(cap) list remove).
            s_pipelineLRU.splice(s_pipelineLRU.begin(), s_pipelineLRU,
                                 it->second.lruIt);
            return true;
        }
        ++s_pipeNilHits;
        return false;
    }
    ++s_pipeMisses;
    s_currentBuildReason =
        s_seenPipeKeys.count(key) ? "evicted-repeat" : "new-key";
    // DIPS202: game-context miss builds in background, draw skips
    // until ready; menu/loading keep synchronous build below.
    {
        const int async202 = Metal_AsyncPipe202(state, key);
        if (async202 == 1)
            return true;
        if (async202 == 0)
            return false;
    }
    const double buildT0 = CFAbsoluteTimeGetCurrent();
    IOS_Crumb200(7, (int)(key & 0xffff));
    id<MTLRenderPipelineState> pipeline = Metal_BuildPipeline(state, key);
    IOS_Crumb200(8, (int)((CFAbsoluteTimeGetCurrent() - buildT0) * 1000.0));
    g_logPipeBuildUs.fetch_add(
        (uint64_t)((CFAbsoluteTimeGetCurrent() - buildT0) * 1000000.0),
        std::memory_order_relaxed);
    Metal_PipelineCacheInsert(key, pipeline);
    state->pipeline = pipeline;
    state->pipelineKey = key;
    return pipeline != nil;
}

// COVERAGE (2026-12-11): journal replay into the pipeline CACHE on
// map change. Measured: fill DONE 40/40 yet 378-989 midgamebuilds
// per session — archive adds were not lookup-visible in-session and
// decayed across sessions (SESSIONARCHIVE fixes persistence), and
// journal replay only ran inside fill, which is skipped once DONE.
// Residue tuples are exact real descriptors; building them during
// loading (this runs after Com_Frame returns, on the engine thread,
// no overlay) into the cache under the normalized key makes them
// invisible in play even if archive persistence fails again.
// Distinct residue measured 412-708 tuples at 0.74-1.04 ms mean
// build ~= 0.3-0.7 s during loading, less on archive hits.
// ZOMBIE201 (build 201, item 92): journal replay time-sliced.
// Build 200 temple log proved the freeze: replay ran the whole tuple
// loop synchronously on the engine thread after Com_Frame at pregame
// (rendered=0, pipeSize 598->819, dDistinct climbing, pipeBuildMs=0,
// no journalreplay completion line). Archive-miss tuples cost ~100ms
// each, so ~479 builds froze the comic >12s. Now: 8ms budget per
// call, resume next frame; every tuple still builds, nothing skipped,
// pregame keeps presenting. Start/progress logs + counters exposed.
static std::atomic<unsigned> s_replay201Active{0};
static std::atomic<unsigned> s_replay201Idx{0};
static std::atomic<unsigned> s_replay201Total{0};
static std::atomic<unsigned> s_replay201Slices{0};
extern "C" void Metal_Replay201Counts(unsigned *active, unsigned *idx,
                                      unsigned *total, unsigned *slices) {
    if (active) *active = s_replay201Active.load(std::memory_order_relaxed);
    if (idx) *idx = s_replay201Idx.load(std::memory_order_relaxed);
    if (total) *total = s_replay201Total.load(std::memory_order_relaxed);
    if (slices) *slices = s_replay201Slices.load(std::memory_order_relaxed);
}
extern "C" void Metal_PrebuildGate240(const char *map);
extern "C" void IOS_ShaderProgress(const char *text, float fraction);
void Metal_MaybeJournalReplayImpl(void)
{
    // FPS242 (Hamza order): NO building in a map loading screen or
    // the middle, ever. Complete building runs only at first launch,
    // at app start, all at once (metal_prewarm.mm complete242).
    // FPS243: gameplay miss builds off frame thread and returns;
    // never skipped forever, never frame-thread compile.
    static bool s_logged242 = false;
    if (!s_logged242) {
        s_logged242 = true;
        IOS_DiagNote("fps243: mapGate=0 building=firstLaunchOnly missAsync=1 build=243");
        IOS_Verdict(152, "fps242firstlaunch", "ARMED",
            "mapGate=0,building=firstLaunchOnly,compileInGame=0,build=242");
    }
    return;
}

id<MTLDepthStencilState> Metal_BuildDepthStencilState(MetalDeviceState *state)
{
    const DWORD *rs = state->renderState;
    MTLDepthStencilDescriptor *desc = [[MTLDepthStencilDescriptor alloc] init];
    desc.depthCompareFunction = (rs[D3DRS_ZENABLE] == 0) ? MTLCompareFunctionAlways
                                                         : Metal_CompareFunc(rs[D3DRS_ZFUNC]);
    desc.depthWriteEnabled = rs[D3DRS_ZWRITEENABLE] != 0;
    if (rs[D3DRS_STENCILENABLE]) {
        MTLStencilDescriptor *front = [[MTLStencilDescriptor alloc] init];
        front.stencilCompareFunction = Metal_CompareFunc(rs[D3DRS_STENCILFUNC]);
        front.stencilFailureOperation = Metal_StencilOp(rs[D3DRS_STENCILFAIL]);
        front.depthFailureOperation = Metal_StencilOp(rs[D3DRS_STENCILZFAIL]);
        front.depthStencilPassOperation = Metal_StencilOp(rs[D3DRS_STENCILPASS]);
        front.readMask = (uint32_t)rs[D3DRS_STENCILMASK];
        front.writeMask = (uint32_t)rs[D3DRS_STENCILWRITEMASK];
        desc.frontFaceStencil = front;
        MTLStencilDescriptor *back = [[MTLStencilDescriptor alloc] init];
        if (rs[D3DRS_TWOSIDEDSTENCILMODE]) {
            back.stencilCompareFunction = Metal_CompareFunc(rs[D3DRS_CCW_STENCILFUNC]);
            back.stencilFailureOperation = Metal_StencilOp(rs[D3DRS_CCW_STENCILFAIL]);
            back.depthFailureOperation = Metal_StencilOp(rs[D3DRS_CCW_STENCILZFAIL]);
            back.depthStencilPassOperation = Metal_StencilOp(rs[D3DRS_CCW_STENCILPASS]);
        } else {
            back.stencilCompareFunction = front.stencilCompareFunction;
            back.stencilFailureOperation = front.stencilFailureOperation;
            back.depthFailureOperation = front.depthFailureOperation;
            back.depthStencilPassOperation = front.depthStencilPassOperation;
        }
        back.readMask = front.readMask;
        back.writeMask = front.writeMask;
        desc.backFaceStencil = back;
    }
    return [state->device newDepthStencilStateWithDescriptor:desc];
}

bool Metal_EnsureDepthStencil(MetalDeviceState *state)
{
    // ENCODE192: fast path + key-map cache. Before, only the last
    // key was cached, so toggling back to an earlier DS combo
    // rebuilt the descriptor + driver object on the draw path.
    if (state->depthStencilKey != 0 && state->depthStencilState != nil)
        return true;
    const uint64_t key = Metal_DepthStencilKey(state);
    if (key == state->depthStencilKey && state->depthStencilState != nil)
        return true;
    static std::unordered_map<uint64_t, id<MTLDepthStencilState>> s_dsCache;
    auto it = s_dsCache.find(key);
    if (it != s_dsCache.end()) {
        state->depthStencilState = it->second;
        state->depthStencilKey = key;
        return true;
    }
    id<MTLDepthStencilState> ds = Metal_BuildDepthStencilState(state);
    if (!ds)
        return false;
    if (s_dsCache.size() >= 256)
        s_dsCache.clear(); // DS combos are few; full clear is cheapest
    s_dsCache.emplace(key, ds);
    state->depthStencilState = ds;
    state->depthStencilKey = key;
    return true;
}

// ---------------------------------------------------------------------------
// Samplers
// ---------------------------------------------------------------------------
id<MTLSamplerState> Metal_SamplerFor(MetalDeviceState *state, unsigned slot)
{
    const DWORD *ss = state->samplerState[slot];
    struct SamplerKeyData {
        uint32_t mag, min, mip, addrU, addrV, addrW, aniso, lodBiasBits, border;
    } kd;
    std::memset(&kd, 0, sizeof(kd)); // padding bytes must not affect the hash
    kd.mag = ss[D3DSAMP_MAGFILTER];
    kd.min = ss[D3DSAMP_MINFILTER];
    kd.mip = ss[D3DSAMP_MIPFILTER];
    kd.addrU = ss[D3DSAMP_ADDRESSU];
    kd.addrV = ss[D3DSAMP_ADDRESSV];
    kd.addrW = ss[D3DSAMP_ADDRESSW];
    kd.aniso = ss[D3DSAMP_MAXANISOTROPY];
    kd.lodBiasBits = ss[D3DSAMP_MIPMAPLODBIAS];
    kd.border = ss[D3DSAMP_BORDERCOLOR];
    const uint64_t key = Metal_Fnv1a(&kd, sizeof(kd)) | 1ull;
    auto it = s_samplerCache.find(key);
    if (it != s_samplerCache.end())
        return it->second;
    MTLSamplerDescriptor *desc = [[MTLSamplerDescriptor alloc] init];
    desc.normalizedCoordinates = YES;
    auto magFilter = [](DWORD f) {
        return (f == D3DTEXF_POINT) ? MTLSamplerMinMagFilterNearest : MTLSamplerMinMagFilterLinear;
    };
    desc.magFilter = magFilter(kd.mag);
    desc.minFilter = magFilter(kd.min);
    switch (kd.mip) {
    case D3DTEXF_NONE:   desc.mipFilter = MTLSamplerMipFilterNotMipmapped; break;
    case D3DTEXF_POINT:  desc.mipFilter = MTLSamplerMipFilterNearest; break;
    default:             desc.mipFilter = MTLSamplerMipFilterLinear; break;
    }
    auto addressMode = [](DWORD a) {
        switch (a) {
        case D3DTADDRESS_WRAP:   return MTLSamplerAddressModeRepeat;
        case D3DTADDRESS_MIRROR: return MTLSamplerAddressModeMirrorRepeat;
        case D3DTADDRESS_CLAMP:  return MTLSamplerAddressModeClampToEdge;
        case D3DTADDRESS_BORDER: return MTLSamplerAddressModeClampToBorderColor;
        case D3DTADDRESS_MIRRORONCE: {
            static bool logged = false;
            if (!logged) {
                logged = true;
                Metal_Log("sampler: MIRRORONCE has no Metal equivalent — using MirrorRepeat");
            }
            return MTLSamplerAddressModeMirrorRepeat;
        }
        default: return MTLSamplerAddressModeRepeat;
        }
    };
    desc.sAddressMode = addressMode(kd.addrU);
    desc.tAddressMode = addressMode(kd.addrV);
    desc.rAddressMode = addressMode(kd.addrW);
    // Sampler defaults (D3D9 spec): WRAP addressing, POINT mag/min/mip,
    // anisotropy 1, lod bias 0, border 0 — the state cache starts zeroed,
    // which already matches POINT/WRAP/0; clamp anisotropy to the device
    // range when set.
    desc.maxAnisotropy = (NSUInteger)std::max(1u, std::min(kd.aniso ? kd.aniso : 1u, 16u));
    desc.lodBias = Metal_FloatBits(kd.lodBiasBits);
    if (kd.border == 0x00000000u)
        desc.borderColor = MTLSamplerBorderColorTransparentBlack;
    else if (kd.border == 0xFFFFFFFFu)
        desc.borderColor = MTLSamplerBorderColorOpaqueWhite;
    else
        desc.borderColor = MTLSamplerBorderColorOpaqueBlack;
    id<MTLSamplerState> sampler = [state->device newSamplerStateWithDescriptor:desc];
    if (!sampler)
        return nil;
    if (s_samplerCache.size() >= kSamplerCacheCap) {
        s_samplerCache.clear(); // sampler states are few; a full clear is cheapest
        g_metalMemSamplerCount.store(0, std::memory_order_relaxed); // P8
    }
    s_samplerCache.emplace(key, sampler);
    g_metalMemSamplerCount.fetch_add(1, std::memory_order_relaxed); // P8
    return sampler;
}

// ---------------------------------------------------------------------------
// Fallback texture + texture binding
// ---------------------------------------------------------------------------
id<MTLTexture> Metal_FallbackTexture(MetalDeviceState *state)
{
    if (s_fallbackTex)
        return s_fallbackTex;
    if (!state->device)
        return nil;
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2D;
    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.width = 1;
    desc.height = 1;
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [state->device newTextureWithDescriptor:desc];
    if (!tex)
        return nil;
    const uint8_t white[4] = {255, 255, 255, 255};
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:white bytesPerRow:4];
    tex.label = @"MetalFallbackWhite";
    s_fallbackTex = tex;
    return tex;
}

// Neutral-s14 fallback texture (lightdiag2 diagnostic): 1x1 RGBA8Unorm
// with bytes {8, 8, 0, 255}. See the s_fallbackNeutralS14 comment above:
// byte 8 recovers secondaryB scale 1.0 exactly (8/255 x 31.875 = 1.0).
// R = G makes it immune to the s14 R<->G channel swap; B = 0, A = 255
// mimic a real RG16Unorm texture's sampling on all four channels.
id<MTLTexture> Metal_FallbackNeutralS14(MetalDeviceState *state)
{
    if (s_fallbackNeutralS14)
        return s_fallbackNeutralS14;
    if (!state->device)
        return nil;
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2D;
    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.width = 1;
    desc.height = 1;
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [state->device newTextureWithDescriptor:desc];
    if (!tex)
        return nil;
    const uint8_t neutral[4] = {8, 8, 0, 255};
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:neutral bytesPerRow:4];
    tex.label = @"MetalFallbackNeutralS14";
    s_fallbackNeutralS14 = tex;
    return tex;
}

// Neutral-s13 fallback texture (lightdiag3 diagnostic): 1x1 RGBA8Unorm
// with bytes {64, 128, 64, 255}, i.e. (0.25, 0.5, 0.25). Worker 1
// disassembled the real [11] LIT_SUN shader and proved white s13 is
// NOT neutral: the shader reconstructs the light's green channel as
// (1 - s13.r - s13.b), so white s13 (r=b=1) forces green to -1 for any
// positive s14 scale — that, not the s14 scale, is what makes the hue
// magenta (the _sat then clips it to (1,0,1)). (0.25, 0.5, 0.25) makes
// the reconstructed light balanced white: R = 4*0.25*S = S, G =
// 2*S*(1-0.25-0.25) = S, B = S. The G channel (0.5) is also the
// direction weight (r3 = G*4-2 = 0, neutral direction). So s13 neutral
// (0.25,0.5,0.25) + s14 neutral (scale 1.0) + s12 white gives a
// spatially uniform, sane, AND hue-neutral light. Lightdiag2 (s13
// white + s14 neutral) would still be magenta — that is why this build
// supersedes it before delivery.
id<MTLTexture> Metal_FallbackNeutralS13(MetalDeviceState *state)
{
    if (s_fallbackNeutralS13)
        return s_fallbackNeutralS13;
    if (!state->device)
        return nil;
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2D;
    desc.pixelFormat = MTLPixelFormatRGBA8Unorm;
    desc.width = 1;
    desc.height = 1;
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex = [state->device newTextureWithDescriptor:desc];
    if (!tex)
        return nil;
    const uint8_t neutral[4] = {64, 128, 64, 255};
    [tex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:neutral bytesPerRow:4];
    tex.label = @"MetalFallbackNeutralS13";
    s_fallbackNeutralS13 = tex;
    return tex;
}

// Resolve the MTLTexture to bind for one sampler slot.
//   - A texture never uploaded yet gets Metal_TextureEnsureGPU (covers
//     the INTZ depth texture, which is never locked).
//   - A texture whose tex IS the current depth attachment is the live
//     depth buffer: sampling it in this pass is forbidden, so bind the
//     depth COPY from Metal_DepthCopyTexture instead (nil on the very
//     first frame -> fallback). Shadow maps are NOT substituted: their
//     tex differs from the current depth attachment.
//   - A texture whose tex IS the current colour target is a feedback
//     loop (the engine normally unbinds it first): bind the fallback.
id<MTLTexture> Metal_TextureForBinding(MetalDeviceState *state, IDirect3DBaseTexture9 *handle, int slot313)
{
    id<MTLTexture> fallback = Metal_FallbackTexture(state);
    // VDESCFIX/DANGLING: SetTexture stores the raw facade pointer with no
    // AddRef, so a texture released after being bound leaves a DANGLING
    // handle in boundTexture[]. Unwrapping it (handle->nxNative) reads
    // freed memory → garbage → SIGSEGV (19:15:25, spot shadow map draw,
    // fault 0xa7a63ce260909673). Check the live-texture set FIRST
    // (pointer-value comparison under the registry mutex, no dereference
    // — safe for a dangling pointer) and return the fallback + log
    // instead of crashing. Every D3D9-created texture is in the set
    // (inserted at CreateTexture/Volume/Cube, erased at Release when the
    // refcount hits 0), so a non-null handle missing from the set is
    // provably freed, not merely unregistered.
    if (handle) {
        bool live = false;
        {
            std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
            live = Metal_TextureSet().count((const void *)handle) != 0;
        }
        if (!live) {
            // BOUNDFIX proof counter: with AddRef-on-bind this must
            // never fire for a bound slot; count every occurrence, not
            // just the logged first-per-address.
            s_danglingTex.fetch_add(1, std::memory_order_relaxed);
            TexFp272Note(1,0,0,0,0,0,0,0,(uint64_t)(uintptr_t)handle); // TEXFP272
            static std::unordered_set<const void *> loggedDangling;
            if (loggedDangling.insert((const void *)handle).second) {
                Metal_Log("render: DANGLING texture handle %p not in live set — fallback bound (was freed after SetTexture, no AddRef)",
                          (const void *)handle);
            }
            return fallback;
        }
    }
    MetalTexture *mt = handle ? Metal_Unwrap<MetalTexture>(handle) : nullptr;
    if (!mt) {
        s_tex268NullWhite.fetch_add(1, std::memory_order_relaxed); // TEX268 null SLOT (fix313: ~2/frame at 60fps in 312 logs = unused sampler slots, not vanishing)
        if (slot313 >= 0 && slot313 < 16) s_nullSlot313[slot313].fetch_add(1, std::memory_order_relaxed);
        TexFp272Note(2,0,0,0,0,0,0,0,0); // TEXFP272
        // White-flash diagnostic (6h round): a NULL handle binds the
        // white fallback SILENTLY. Log the first 8 occurrences, then
        // return the fallback exactly as today. Do NOT change the
        // fallback to black — that would mask real missing-texture bugs.
        static int n = 0;
        if (n < 8) {
            ++n;
            Metal_Log("texture: bound NULL handle (white fallback) slot");
        }
        return fallback;
    }
    if (!mt->tex) {
        s_tex268NeverUploaded.fetch_add(1, std::memory_order_relaxed); // TEX268
        TexFp272Note(3,unsigned(mt->format),mt->width,mt->height,mt->levels,mt->faces,mt->isRenderTarget?1:0,mt->isDepthStencil?1:0,0); // TEXFP272
        s_tex268LastFmt.store(unsigned(mt->format), std::memory_order_relaxed);
        s_tex268LastW.store(mt->width, std::memory_order_relaxed);
        s_tex268LastH.store(mt->height, std::memory_order_relaxed);
        // C-probe (black-screen diagnostic): a texture bound before its
        // first upload gets an EMPTY texture from EnsureGPU and samples
        // black, silently. Log the first 8 such binds (format/size/
        // levels/render-target flag) — if this never fires during the
        // world draws, every bound world texture was uploaded via
        // unlock and hypothesis C is fully ruled out.
        static int neverUploadedLogged = 0;
        if (neverUploadedLogged < 8) {
            ++neverUploadedLogged;
            Metal_Log("texture: bound NEVER-UPLOADED texture fmt=%u %ux%u levels=%u rt=%d — empty black texture bound",
                      unsigned(mt->format), mt->width, mt->height, mt->levels, (int)mt->isRenderTarget);
        }
        if (!Metal_TextureEnsureGPU(mt) || !mt->tex) {
            s_tex268NoGPU.fetch_add(1, std::memory_order_relaxed); // TEX268
            TexFp272Note(4,unsigned(mt->format),mt->width,mt->height,mt->levels,mt->faces,mt->isRenderTarget?1:0,mt->isDepthStencil?1:0,0); // TEXFP272
            static bool logged = false;
            if (!logged) {
                logged = true;
                Metal_Log("texture: no GPU texture for a bound texture (format %u), using fallback",
                          unsigned(mt->format));
            }
            return fallback;
        }
    }
    if (state->depthStencil) {
        MetalSurface *ds = Metal_Unwrap<MetalSurface>(state->depthStencil);
        if (ds && ds->tex && mt->tex == ds->tex) {
            // Live depth attachment — bind the copy, never the attachment.
            id<MTLTexture> copy = Metal_DepthCopyTexture(state);
            if (copy)
                return copy;
            s_tex268DepthNoCopy.fetch_add(1, std::memory_order_relaxed); // TEX268
            TexFp272Note(5,unsigned(mt->format),mt->width,mt->height,mt->levels,mt->faces,mt->isRenderTarget?1:0,mt->isDepthStencil?1:0,0); // TEXFP272
            return fallback; // no copy yet (very first frame)
        }
    }
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt && rt->tex && mt->tex == rt->tex) {
            s_tex268Feedback.fetch_add(1, std::memory_order_relaxed); // TEX268
            TexFp272Note(6,unsigned(mt->format),mt->width,mt->height,mt->levels,mt->faces,mt->isRenderTarget?1:0,mt->isDepthStencil?1:0,0); // TEXFP272
            static bool logged = false;
            if (!logged) {
                logged = true;
                Metal_Log("texture: bound texture is the current render target — feedback guard, using fallback");
            }
            return fallback;
        }
    }
    return mt->tex;
}

// LAG178: Temple fps1s showed 24-30 FPS at 4500-6600 draws, lagCause=
// gpu-draws, dMiss~0: per-draw encoder re-binding (20 texture+sampler
// slots + pipeline/depth/viewport/scissor) dominated. Encoder state
// persists within a pass, so cache last-applied per encoder and skip
// unchanged binds. Cache resets whenever the encoder object changes
// (new pass). Texture key includes RT/DS because feedback/depth-copy
// guards in Metal_TextureForBinding depend on them.
static __weak id<MTLRenderCommandEncoder> s_encCacheEnc = nil;
static void *s_texKeyHandle[20] = {};
static void *s_texKeyRT = nullptr, *s_texKeyDS = nullptr;
static __strong id<MTLTexture> s_texBound[20];
static __strong id<MTLSamplerState> s_sampBound[20];
static bool s_texCacheValid = false;
// FPS189 resolved-binding cache. Identity resolutions only: depth-copy
// and feedback-fallback results are never cached, so those guards stay
// exact. A hit still verifies handle + RT/DS handles + RT/DS textures
// + the source MTLTexture, so upload recreation cannot go stale. This
// removes a registry mutex + hash-set lookup and a sampler hash-map
// lookup from every used slot of every draw (Cuba: ~6600 draws/frame).
static void *s_texResolvedHandle[20] = {};
static void *s_texResolvedRT[20] = {};
static void *s_texResolvedDS[20] = {};
static __strong id<MTLTexture> s_texResolved[20];
static __strong id<MTLTexture> s_texResolvedRTTex[20];
static __strong id<MTLTexture> s_texResolvedDSTex[20];
static DWORD s_sampWords[20][9] = {};
static bool s_sampWordsValid[20] = {};
// FPS188: log-proven CPU submission cost (Cuba 6600 draws/frame,
// only ~175k tris, 30 FPS; high-end theater median 30 at 1421 draws).
// Cache every unchanged encoder bind and skip shader-unused slots.
static unsigned s_fps188SlotsSkipped = 0, s_fps188BindsSkipped = 0;
static __strong id<MTLBuffer> s_bufBound[34];
static NSUInteger s_bufOffBound[34] = {};
static bool s_bufValid[34] = {};
static int s_visModeBound = -1; static NSUInteger s_visOffBound = 0;
// PHASE190: query END sets Disabled directly; invalidate the cache so
// the next counting draw re-issues its mode instead of trusting stale.
static void Metal_InvalidateVisibilityCacheImpl(void) { s_visModeBound = -1; }
static void Metal_BindBufferCached(id<MTLRenderCommandEncoder> enc, bool vertex, id<MTLBuffer> buf, NSUInteger off, NSUInteger idx) {
    unsigned slot = (vertex ? 0 : 17) + (unsigned)idx; // VS 0..16, FS 17..33 (idx<=16 used: 0,1,2,3,29,30 -> FS29/30 exceed; handled below)
    if (idx > 16) slot = vertex ? 16 : 33; // const buffers: one slot per stage (only idx 30 VS / 29 FS)
    if (s_bufValid[slot] && s_bufBound[slot] == buf && s_bufOffBound[slot] == off) { ++s_fps188BindsSkipped; return; }
    if (vertex) [enc setVertexBuffer:buf offset:off atIndex:idx];
    else [enc setFragmentBuffer:buf offset:off atIndex:idx];
    s_bufBound[slot] = buf; s_bufOffBound[slot] = off; s_bufValid[slot] = true;
}
static void Metal_EncCacheCheck(id<MTLRenderCommandEncoder> enc) {
    if (enc != s_encCacheEnc) {
        s_encCacheEnc = enc;
        s_texCacheValid = false;
        for (unsigned i = 0; i < 20; ++i) { s_texBound[i] = nil; s_sampBound[i] = nil; s_texKeyHandle[i] = nullptr; }
        for (unsigned i = 0; i < 34; ++i) { s_bufBound[i] = nil; s_bufValid[i] = false; }
        s_visModeBound = -1;
    }
}
void Metal_BindTexturesAndSamplers(MetalDeviceState *state)
{
    id<MTLRenderCommandEncoder> enc = state->encoder;
    Metal_EncCacheCheck(enc);
    (void)s_texKeyRT; (void)s_texKeyDS;
    MetalShader *fpsPs = state->pixelShader ? Metal_Unwrap<MetalShader>(state->pixelShader) : nullptr;
    MetalShader *fpsVs = state->vertexShader ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
    const uint32_t fpsMask = (fpsPs ? (fpsPs->samplerMask & 0xFFFFu) : 0xFFFFu) |
                             (fpsVs ? ((fpsVs->samplerMask & 0xFu) << 16) : 0xF0000u);
    MetalSurface *rtSurf = state->renderTarget ? Metal_Unwrap<MetalSurface>(state->renderTarget) : nullptr;
    MetalSurface *dsSurf = state->depthStencil ? Metal_Unwrap<MetalSurface>(state->depthStencil) : nullptr;
    id<MTLTexture> rtTex = rtSurf ? rtSurf->tex : nil;
    id<MTLTexture> dsTex = dsSurf ? dsSurf->tex : nil;
    static const unsigned kSampWordIdx[9] = {
        D3DSAMP_MAGFILTER, D3DSAMP_MINFILTER, D3DSAMP_MIPFILTER,
        D3DSAMP_ADDRESSU, D3DSAMP_ADDRESSV, D3DSAMP_ADDRESSW,
        D3DSAMP_MAXANISOTROPY, D3DSAMP_MIPMAPLODBIAS, D3DSAMP_BORDERCOLOR
    };
    for (unsigned i = 0; i < 20; ++i) {
        if (!(fpsMask & (1u << i))) { ++s_fps188SlotsSkipped; continue; }
        IDirect3DBaseTexture9 *handle = state->boundTexture[i];
        id<MTLTexture> tex = nil;
        // Bound slots hold a ref (BOUNDFIX BindSlot is the only writer),
        // so unwrapping a bound handle on a cache hit is safe.
        if (handle && s_texResolved[i] &&
            s_texResolvedHandle[i] == (void *)handle &&
            s_texResolvedRT[i] == (void *)state->renderTarget &&
            s_texResolvedDS[i] == (void *)state->depthStencil &&
            s_texResolvedRTTex[i] == rtTex && s_texResolvedDSTex[i] == dsTex) {
            MetalTexture *mt = Metal_Unwrap<MetalTexture>(handle);
            if (mt && mt->tex && mt->tex == s_texResolved[i]) {
                tex = s_texResolved[i];
                ++s_fps189TexHits;
            }
        }
        if (!tex) {
            tex = Metal_TextureForBinding(state, handle, (int)i);
            // Cache identity resolutions only. A non-fallback result
            // proves the handle was live; depth-copy/feedback results
            // (tex != mt->tex) stay uncached and re-resolve every draw.
            bool cached = false;
            if (handle && tex && tex != Metal_FallbackTexture(state)) {
                MetalTexture *mt = Metal_Unwrap<MetalTexture>(handle);
                if (mt && mt->tex == tex) {
                    s_texResolvedHandle[i] = (void *)handle;
                    s_texResolvedRT[i] = (void *)state->renderTarget;
                    s_texResolvedDS[i] = (void *)state->depthStencil;
                    s_texResolved[i] = tex;
                    s_texResolvedRTTex[i] = rtTex;
                    s_texResolvedDSTex[i] = dsTex;
                    cached = true;
                }
            }
            if (!cached) {
                s_texResolvedHandle[i] = nullptr;
                s_texResolved[i] = nil;
            }
        }
        if (tex != s_texBound[i]) {
            if (i < 16) [enc setFragmentTexture:tex atIndex:i];
            else [enc setVertexTexture:tex atIndex:i];
            s_texBound[i] = tex;
        }
        s_texKeyHandle[i] = (void *)handle;
        DWORD words[9];
        for (unsigned w = 0; w < 9; ++w) words[w] = state->samplerState[i][kSampWordIdx[w]];
        id<MTLSamplerState> sampler = nil;
        if (s_sampWordsValid[i] && s_sampBound[i] &&
            std::memcmp(s_sampWords[i], words, sizeof(words)) == 0) {
            sampler = s_sampBound[i];
            ++s_fps189SampHits;
        } else {
            sampler = Metal_SamplerFor(state, i);
            if (sampler) {
                std::memcpy(s_sampWords[i], words, sizeof(words));
                s_sampWordsValid[i] = true;
            }
        }
        if (sampler && sampler != s_sampBound[i]) {
            if (i < 16) [enc setFragmentSamplerState:sampler atIndex:i];
            else [enc setVertexSamplerState:sampler atIndex:i];
            s_sampBound[i] = sampler;
        }
    }
    s_texKeyRT = (void *)state->renderTarget;
    s_texKeyDS = (void *)state->depthStencil;
    s_texCacheValid = true;
}

// ---------------------------------------------------------------------------
// Constants — the hot path (census: ~84 KB/frame, ~2,700 calls/frame).
// Ring of 3 x 8 MB shared buffers, one slot per frame in flight.
//
// The MSL declares constants as POINTERS (constant float4 *vsc
// [[buffer(30)]] / *psc [[buffer(29)]]), so the bound buffer MUST
// contain registers [0, maxConst] starting at the bound offset — the
// shader indexes vsc[N] by absolute register number. A dirty-range
// sub-buffer would shift every index and read the wrong registers.
// So each upload copies [0, maxConst] from the persistent register
// file (state->vsConst/psConst), sized from the current shader's
// sh->maxConst as (maxConst+1)*16 B (4 KB when relative addressing is
// used, maxConst == 255). When the shader reads no constants the
// upload is a single 16-byte register (harmless to bind anyway).
// The dirty range (tracked in Set*ShaderConstantF) only decides
// WHETHER an upload is needed: no upload when the version has not
// moved, or when every write since the last upload landed above the
// current maxConst, or when the previous binding already covers the
// current maxConst with unchanged values — otherwise the previous
// ring offset is re-bound with no copy at all.
// Ring offsets are 16-byte aligned (float4 alignment). If a frame ever
// overflows the 1 MB slot, a transient shared buffer is allocated for
// that upload (counted in the frame summary) instead of corrupting
// in-flight draws.
// ---------------------------------------------------------------------------
// CONST195 counters (fps1s): set/same writes, uploads, KB, reuses.
static std::atomic<unsigned> s_constSet195{0}, s_constSame195{0};
static std::atomic<unsigned> s_constUp195{0}, s_constReuse195{0};
static std::atomic<unsigned long long> s_constBytes195{0};
extern "C" void Metal_Const195Counts(unsigned *set,unsigned *same,unsigned *up,unsigned *kb,unsigned *reuse){
    *set=s_constSet195.load(std::memory_order_relaxed);
    *same=s_constSame195.load(std::memory_order_relaxed);
    *up=s_constUp195.load(std::memory_order_relaxed);
    *kb=(unsigned)(s_constBytes195.load(std::memory_order_relaxed)/1024);
    *reuse=s_constReuse195.load(std::memory_order_relaxed);
}
void Metal_UploadConstants(MetalDeviceState *state, bool isVS)
{
    id<MTLRenderCommandEncoder> enc = state->encoder;
    const unsigned version = isVS ? state->vsConstVersion : state->psConstVersion;
    const unsigned uploadedVersion = isVS ? state->vsConstUploadedVersion : state->psConstUploadedVersion;
    unsigned &dirtyMin = isVS ? s_vsDirtyMin : s_psDirtyMin;
    unsigned &dirtyMax = isVS ? s_vsDirtyMax : s_psDirtyMax;
    __strong id<MTLBuffer> &lastBuf = isVS ? s_vsLastBuf : s_psLastBuf;
    NSUInteger &lastOffset = isVS ? s_vsLastOffset : s_psLastOffset;
    unsigned &lastMaxConst = isVS ? s_vsLastMaxConst : s_psLastMaxConst;
    bool &offsetValid = isVS ? s_vsOffsetValid : s_psOffsetValid;
    unsigned &offsetEpoch = isVS ? s_vsOffsetEpoch : s_psOffsetEpoch;
    const float (*consts)[4] = isVS ? state->vsConst : state->psConst;
    const NSUInteger bufferIndex = isVS ? kVSConstBufferIndex : kPSConstBufferIndex;

    // Highest register the CURRENT shader reads (translator reflection;
    // 255 when relative addressing is used). The draw was already gated
    // on a compiled shader by EnsurePipeline, so this is valid here.
    MetalShader *sh = nullptr;
    if (isVS && state->vertexShader)
        sh = Metal_Unwrap<MetalShader>(state->vertexShader);
    else if (!isVS && state->pixelShader)
        sh = Metal_Unwrap<MetalShader>(state->pixelShader);
    const unsigned curMax = sh ? sh->maxConst : 255;

    auto bind = [&](id<MTLBuffer> buf, NSUInteger offset) {
        Metal_BindBufferCached(enc, isVS, buf, offset, bufferIndex);
    };

    // Re-bind the previous offset when it already holds the current
    // values of [0, curMax]: the binding is valid for this frame, it
    // covers curMax, and nothing in [0, curMax] changed since the last
    // upload (either the version never moved, or every write since
    // then landed above curMax).
    if (offsetValid && offsetEpoch == s_constEpoch && curMax <= lastMaxConst &&
        (version == uploadedVersion || dirtyMin > curMax)) {
        s_constReuse195.fetch_add(1,std::memory_order_relaxed);
        bind(lastBuf, lastOffset);
        return;
    }
    // Upload [0, curMax] from the persistent register file.
    const size_t bytes = (size_t)(curMax + 1) * 16;
    s_constUp195.fetch_add(1,std::memory_order_relaxed);
    s_constBytes195.fetch_add(bytes,std::memory_order_relaxed);
    size_t cursor = (s_constRingCursor[s_constRingSlot] + 15) & ~(size_t)15;
    if (cursor + bytes > kConstRingSize) {
        // Overflow: transient shared buffer for this upload only.
        ++s_constOverflowCount;
        id<MTLBuffer> tmp = [state->device newBufferWithBytes:&consts[0][0]
                                                         length:bytes
                                                        options:MTLResourceStorageModeShared];
        if (!tmp)
            return; // nothing bound; the shader reads stale constants
        tmp.label = isVS ? @"MetalConstOverflowVS" : @"MetalConstOverflowPS";
        bind(tmp, 0);
        lastBuf = tmp;
        lastOffset = 0;
        lastMaxConst = curMax;
        // The transient is a separate allocation (kept alive in lastBuf),
        // so it can be re-bound like a ring offset within this frame.
        offsetValid = true;
        offsetEpoch = s_constEpoch;
    } else {
        if (!s_constRing[s_constRingSlot]) {
            s_constRing[s_constRingSlot] = [state->device newBufferWithLength:kConstRingSize
                                                                      options:MTLResourceStorageModeShared];
            if (!s_constRing[s_constRingSlot])
                return;
            s_constRing[s_constRingSlot].label = @"MetalConstRing";
            g_metalMemConstBytes.fetch_add(
                (uint64_t)s_constRing[s_constRingSlot].allocatedSize,
                std::memory_order_relaxed); // P8: once per slot (nil-guarded)
        }
        uint8_t *dst = (uint8_t *)[s_constRing[s_constRingSlot] contents] + cursor;
        std::memcpy(dst, &consts[0][0], bytes);
        bind(s_constRing[s_constRingSlot], cursor);
        lastBuf = s_constRing[s_constRingSlot];
        lastOffset = cursor;
        lastMaxConst = curMax;
        offsetValid = true;
        offsetEpoch = s_constEpoch;
        s_constRingCursor[s_constRingSlot] = cursor + bytes;
    }
    if (isVS)
        state->vsConstUploadedVersion = version;
    else
        state->psConstUploadedVersion = version;
    dirtyMin = 256;
    dirtyMax = 0;
}

// Per-draw shader uniforms — the translator's `shader_uniforms` struct
// (16 B), bound at [[buffer(3)]] for BOTH stages on every draw:
//   halfPixel     = (-1/W, 1/H) of the viewport (null backend's
//                   nxHalfPixel value; the sign is unverified on Metal
//                   — the device test can flip it without touching the
//                   translator, since it lives in this uniform).
//   alphaTestFunc = D3DRS_ALPHATESTENABLE ? D3DRS_ALPHAFUNC : 0
//   alphaRef      = (D3DRS_ALPHAREF & 0xFF) / 255.0f
// The 16 bytes go through the same constant ring as the VS/PS consts
// (a single shared buffer would be a race: the CPU runs ahead of the
// GPU within a frame and would overwrite values an earlier draw has
// not consumed yet). When the 16 bytes are unchanged since the last
// draw, the previous ring offset is re-bound with no copy.
void Metal_BindShaderUniforms(MetalDeviceState *state)
{
    id<MTLRenderCommandEncoder> enc = state->encoder;
    unsigned rtW = 0, rtH = 0;
    Metal_RenderTargetSize(state, &rtW, &rtH);
    const float w = state->viewportSet ? (float)state->viewport.Width : (float)rtW;
    const float h = state->viewportSet ? (float)state->viewport.Height : (float)rtH;
    Metal_ShaderUniforms u;
    // bloomfix (N): half-pixel REVERT — the scopelog (M) zero was
    // refuted on device: the bottom line stayed (same warm edge,
    // pixel-proven) and the picture went measurably softer
    // (sharpness ~half the bloomkill build). The D3D9 offset is
    // NEEDED for sharp texel-centre sampling; zeroing it misaligns
    // every sample by half a texel. Restore the original
    // (-1/W, +1/H) offset — the value Campaign played correctly
    // with (stride test, bar scene right). The line's real cause is
    // the game's 2D projection (-0.5 px shift) + the backbuffer
    // never being cleared; that is fixed on the clear side in
    // Metal_BeginRenderPass (linefix, metal_target.mm), not here.
    // Do NOT flip the sign (+1/W,-1/H) and do NOT delete the
    // epilogue (that would need an msl tag bump and a full
    // shader-cache retranslate).
    u.halfPixelX = (w != 0.0f) ? (-1.0f / w) : 0.0f;
    u.halfPixelY = (h != 0.0f) ? (1.0f / h) : 0.0f;
    s_lastHalfPixelX = u.halfPixelX;
    s_lastHalfPixelY = u.halfPixelY;
    // bloomfix (N): one-time halfPixel proof (expect -0.0012,0.0027 at 812x375 — the restored offset).
    {
        static bool s_halfPixelLogged = false;
        if ( !s_halfPixelLogged )
        {
            s_halfPixelLogged = true;
            Metal_Log("scopelog: halfPixel=(%.4f,%.4f)", u.halfPixelX, u.halfPixelY);
        }
    }
    u.alphaTestFunc = (state->renderState[D3DRS_ALPHATESTENABLE] != 0)
                          ? (int32_t)state->renderState[D3DRS_ALPHAFUNC]
                          : 0;
    u.alphaRef = (float)(state->renderState[D3DRS_ALPHAREF] & 0xFF) / 255.0f;
    // Unchanged since the last draw: re-bind, no copy.
    if (s_uniformsOffsetValid && s_uniformsOffsetEpoch == s_constEpoch &&
        std::memcmp(s_uniformsBytes, &u, sizeof(u)) == 0) {
        Metal_BindBufferCached(enc, true, s_constRing[s_constRingSlot], s_uniformsLastOffset, 3);
        Metal_BindBufferCached(enc, false, s_constRing[s_constRingSlot], s_uniformsLastOffset, 3);
        return;
    }
    size_t cursor = (s_constRingCursor[s_constRingSlot] + 15) & ~(size_t)15;
    id<MTLBuffer> buf = nil;
    NSUInteger offset = 0;
    if (cursor + sizeof(u) <= kConstRingSize) {
        if (!s_constRing[s_constRingSlot]) {
            s_constRing[s_constRingSlot] = [state->device newBufferWithLength:kConstRingSize
                                                                      options:MTLResourceStorageModeShared];
            if (!s_constRing[s_constRingSlot])
                return;
            s_constRing[s_constRingSlot].label = @"MetalConstRing";
            g_metalMemConstBytes.fetch_add(
                (uint64_t)s_constRing[s_constRingSlot].allocatedSize,
                std::memory_order_relaxed); // P8: once per slot (nil-guarded)
        }
        uint8_t *dst = (uint8_t *)[s_constRing[s_constRingSlot] contents] + cursor;
        std::memcpy(dst, &u, sizeof(u));
        buf = s_constRing[s_constRingSlot];
        offset = cursor;
        s_constRingCursor[s_constRingSlot] = cursor + sizeof(u);
        s_uniformsLastOffset = offset;
        s_uniformsOffsetValid = true;
        s_uniformsOffsetEpoch = s_constEpoch;
    } else {
        // Ring overflow: transient buffer (counted with the const
        // overflows in the frame summary).
        ++s_constOverflowCount;
        id<MTLBuffer> tmp = [state->device newBufferWithBytes:&u
                                                         length:sizeof(u)
                                                        options:MTLResourceStorageModeShared];
        if (!tmp)
            return;
        tmp.label = @"MetalUniformsOverflow";
        buf = tmp;
        offset = 0;
        s_uniformsOffsetValid = false;
    }
    std::memcpy(s_uniformsBytes, &u, sizeof(u));
    Metal_BindBufferCached(enc, true, buf, offset, 3);
    Metal_BindBufferCached(enc, false, buf, offset, 3);
}

// ---------------------------------------------------------------------------
// Vertex buffers
// ---------------------------------------------------------------------------
// Streams used by the current declaration (bitmask over streams 0..2).
unsigned Metal_DeclStreamMask(MetalVertexDecl *decl)
{
    return decl ? decl->streamMask : 0;
}

// Bind streamSource buffers for streams 0..2. startVertex (DrawPrimitive)
// is folded into the buffer offset (stride from the declaration when
// available, else the SetStreamSource stride).
bool Metal_BindVertexBuffers(MetalDeviceState *state, UINT startVertex)
{
    id<MTLRenderCommandEncoder> enc = state->encoder;
    MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    const unsigned usedMask = Metal_DeclStreamMask(decl);
    // Decl strides per stream (from the vertex descriptor layouts).
    unsigned declStride[3] = {0, 0, 0};
    if (decl) {
        for (unsigned s = 0; s < 3; ++s) declStride[s] = decl->summedStride[s];
    }
    for (unsigned s = 0; s < 3; ++s) {
        if (!(usedMask & (1u << s)))
            continue;
        IDirect3DVertexBuffer9 *vb = state->streamSource[s];
        MetalBuffer *mb = vb ? Metal_Unwrap<MetalBuffer>(vb) : nullptr;
        if (!mb || !mb->buf) {
            static bool logged = false;
            if (!logged) {
                logged = true;
                Metal_Log("draw: no GPU buffer for vertex stream %u, skipping draw", s);
            }
            return false;
        }
        // The base offset for startVertex must step by the LIVE
        // SetStreamSource stride, not the declaration's summed element
        // sizes (see the note in Metal_BuildPipeline: the routing is a
        // per-material subset, so the sum can be smaller than the real
        // vertex size). Fall back to the summed stride only when the
        // engine never called SetStreamSource for this stream.
        const unsigned stride = state->streamStride[s] ? state->streamStride[s] : declStride[s];
        const NSUInteger offset = (NSUInteger)state->streamOffset[s] + (NSUInteger)startVertex * stride;
        Metal_BindBufferCached(enc, true, mb->buf, offset, s);

        // uvdiag: log the world-vertex TEXCOORD0 range once (stride 44 =
        // GfxWorldVertex). TEXCOORD0 is a float4 at offset 20: .xy =
        // diffuse UV, .zw = lightmap UV. If .zw is garbage (huge/NaN/
        // far out of range) while .xy is sane, the lightmap UV is wrong.
        // If both are sane, the UV reaching the shader is fine and the
        // rainbow is in the texture content or the sampling.
        if (s == 0 && stride == 44) {
            static bool uvDiagLogged = false;
            if (!uvDiagLogged) {
                const uint8_t *base = (const uint8_t *)[mb->buf contents];
                const NSUInteger bufLen = [mb->buf length];
                if (base && bufLen > 0) {
                    float lmuMin[2] = {1e30f, 1e30f}, lmuMax[2] = {-1e30f, -1e30f};
                    float duMin[2] = {1e30f, 1e30f}, duMax[2] = {-1e30f, -1e30f};
                    float firstTC[4] = {0, 0, 0, 0};
                    unsigned n = 0;
                    for (unsigned vi = 0; vi < 64; ++vi) {
                        NSUInteger vo = offset + (NSUInteger)vi * stride + 20;
                        if (vo + 16 > bufLen)
                            break;
                        const float *tc = (const float *)(base + vo);
                        if (vi == 0) {
                            firstTC[0] = tc[0]; firstTC[1] = tc[1];
                            firstTC[2] = tc[2]; firstTC[3] = tc[3];
                        }
                        for (int c = 0; c < 2; ++c) {
                            if (tc[c] < duMin[c]) duMin[c] = tc[c];
                            if (tc[c] > duMax[c]) duMax[c] = tc[c];
                            if (tc[2 + c] < lmuMin[c]) lmuMin[c] = tc[2 + c];
                            if (tc[2 + c] > lmuMax[c]) lmuMax[c] = tc[2 + c];
                        }
                        ++n;
                    }
                    if (n > 0) {
                        uvDiagLogged = true;
                        // Cache the range for texsum (end-of-frame summary).
                        s_uvLmuMin[0] = lmuMin[0]; s_uvLmuMin[1] = lmuMin[1];
                        s_uvLmuMax[0] = lmuMax[0]; s_uvLmuMax[1] = lmuMax[1];
                        s_uvDiagReady = true;
                        s_texSumUvPending = true;
                        Metal_Log("uvdiag: world vtx stride=44 n=%u firstTC0=(%.4f,%.4f,%.4f,%.4f) diffuseUV x[%.4f,%.4f] y[%.4f,%.4f] lmapUV u[%.4f,%.4f] v[%.4f,%.4f]",
                                  n, firstTC[0], firstTC[1], firstTC[2], firstTC[3],
                                  duMin[0], duMax[0], duMin[1], duMax[1],
                                  lmuMin[0], lmuMax[0], lmuMin[1], lmuMax[1]);
                    }
                }
            }
        }
    }
    return true;
}

} // namespace

// Phase 2: global-scope entry point for IOS_DiagSessionEnd
// (ios_diag.mm). The implementation above lives in the unnamed
// namespace (internal linkage); this wrapper is the externally
// visible symbol. Named *Impl above so the two do not collide.
extern "C" void Metal_Fps188Counts(unsigned *slots, unsigned *binds) { *slots = s_fps188SlotsSkipped; *binds = s_fps188BindsSkipped; }
void Metal_InvalidateVisibilityCache(void) { Metal_InvalidateVisibilityCacheImpl(); }
extern "C" void Metal_Fps189Counts(unsigned *tex, unsigned *samp, unsigned *decl) { *tex = s_fps189TexHits; *samp = s_fps189SampHits; *decl = s_fps189DeclHits; }
void Metal_DiagSessionTotals(void)
{
    Metal_DiagSessionTotalsImpl();
}

// LOGSYS cause counters (global scope; extern in metal_internal.h).
std::atomic<uint64_t> g_logPresentWaitUs{0};
std::atomic<uint64_t> g_logSerializeUsTotal{0};
std::atomic<uint64_t> g_logPipeBuildUs{0};
// DROP245 (build 245, Hamza: cause logging, not the fix): split of
// the present wait + per-cause drop counts. Logging only — these
// counters never feed any rendering/FPS decision.
std::atomic<uint64_t> g_logFrameSlotWaitUs245{0};
std::atomic<uint64_t> g_logDrawableWaitUs245{0};
static std::atomic<unsigned> s_dropCause245Counts[6] = {};
static std::atomic<unsigned> s_dropCause245Total{0};
static std::atomic<unsigned> s_cineDraws245{0};
static std::atomic<double> s_cineLastDraw245{0};
extern "C" void Metal_CineDraw245(unsigned *count, double *lastAgeSec) {
    if (count) *count = s_cineDraws245.load(std::memory_order_relaxed);
    double t = s_cineLastDraw245.load(std::memory_order_relaxed);
    if (lastAgeSec) *lastAgeSec = t > 0 ? CFAbsoluteTimeGetCurrent() - t : -1;
}
static std::atomic<uint64_t> s_dropCause245WorstUnexplainedUs{0};
extern "C" void Metal_DropCause245Counts(unsigned out[6], unsigned *total,
                                         double *worstUnexplainedMs) {
    if (out) for (int i = 0; i < 6; i++)
        out[i] = s_dropCause245Counts[i].load(std::memory_order_relaxed);
    if (total) *total = s_dropCause245Total.load(std::memory_order_relaxed);
    if (worstUnexplainedMs) *worstUnexplainedMs =
        s_dropCause245WorstUnexplainedUs.load(std::memory_order_relaxed) / 1000.0;
}


// LOGSYS: pipeline cache counts for the diag tick deltas.
void Metal_GetPipelineCacheCounts(unsigned *hit, unsigned *miss,
                                  unsigned *evict, unsigned *distinct,
                                  unsigned *size, unsigned *cap)
{
    *hit = s_pipeHits;
    *miss = s_pipeMisses;
    *evict = g_metalMemPipeEvicted.load(std::memory_order_relaxed);
    *distinct = s_pipelineDistinctKeys;
    *size = (unsigned)s_pipelineCache.size();
    *cap = kPipelineCacheCap;
}

// LOGSYS sessionsum: one line at background/terminate with the whole
// session's proof numbers, so a log tail alone tells the story.
void Metal_SessionSummaryLog(const char *event)
{
    MetalShaderCompileStats st;
    Metal_GetShaderCompileStats(&st);
    const double now = CFAbsoluteTimeGetCurrent();
    char sessLine[1024];
    { extern char g_sessionArchivePath[1024];
      struct stat sst; long long sessBytes = (g_sessionArchivePath[0] && stat(g_sessionArchivePath,&sst)==0) ? (long long)sst.st_size : -1;
      const char *base = strrchr(g_sessionArchivePath,'/'); base = base ? base+1 : g_sessionArchivePath;
      snprintf(sessLine, sizeof(sessLine), "sessionsum: sessionFile=%s sessionBytes=%lld dirty=%u replayBuilds=%u replayMs=%.0f midNewKey=%u midEvicted=%u",
               base[0]?base:"none", sessBytes, st.archiveDirty, s_replayBuildsTotal, s_replayMsTotal, s_midNewKey.load(std::memory_order_relaxed), s_midEvicted.load(std::memory_order_relaxed));
      Metal_Log("%s", sessLine); IOS_DiagNote("%s", sessLine); }
    IOS_LogsysCount(4);
    char sumLine[1400];
    unsigned dc245[6]; unsigned dcTotal245 = 0; double dcWorst245 = 0;
    Metal_DropCause245Counts(dc245, &dcTotal245, &dcWorst245);
    snprintf(sumLine, sizeof(sumLine), "sessionsum: event=%s uptimeSec=%.0f frames=%u presented=%u worstFrameMs=%.0f pipeHit=%u pipeMiss=%u pipeEvict=%u pipeDistinct=%u pipeSize=%zu pipeCap=%u archiveHits=%u archiveMisses=%u archiveAdds=%u archiveAddMs=%.0f serializeMs=%.0f presentWaitMs=%.0f midgameBuilds=%u archiveBytes=%lld dropCause245Total=%u dcSlot=%u dcDrawable=%u dcPipe=%u dcShader=%u dcSerialize=%u dcUnexplained=%u dcWorstUnexplainedMs=%.1f loggingOnly=1 fix=0 build=245",
              event,
              s_launchTime ? now - s_launchTime : 0.0,
              s_frameIndex, Metal_GetPresentedFrameCount(),
              s_worstFrameUs / 1000.0,
              s_pipeHits, s_pipeMisses,
              g_metalMemPipeEvicted.load(std::memory_order_relaxed),
              s_pipelineDistinctKeys, s_pipelineCache.size(),
              kPipelineCacheCap,
              st.archiveHits, st.archiveMisses, st.archiveAdds,
              st.archiveAddMs,
              g_logSerializeUsTotal.load(std::memory_order_relaxed) / 1000.0,
              g_logPresentWaitUs.load(std::memory_order_relaxed) / 1000.0,
              s_midgameBuilds.load(std::memory_order_relaxed),
              Metal_ShaderArchiveFileBytes(),
              dcTotal245, dc245[0], dc245[1], dc245[2], dc245[3],
              dc245[4], dc245[5], dcWorst245);
    Metal_Log("%s", sumLine); IOS_DiagNote("%s", sumLine);
    { unsigned lc[5]; IOS_LogsysGet(lc);
      double worstMs = s_worstFrameUs / 1000.0;
      IOS_Verdict(12, "logsys",
        (lc[0]>0 && lc[2]>0 && lc[4]>0 && worstMs < 5000) ? "PASS" : "ARMED",
        "framespike=%u,bgtimeline=%u,pipecache=%u,midgamebuild=%u,sessionsum=%u,worstFrameMs=%.0f,bgExcludedFromWorst=1,bothLogs=1,replayMs=%.0f",
        lc[0],lc[1],lc[2],lc[3],lc[4],worstMs,s_replayMsTotal); }
}

// LOGSYS/UI3DSUM: HW viewport actually issued to Metal.
extern "C" void IOS_MetalHWViewport(unsigned *x, unsigned *y,
                                    unsigned *w, unsigned *h)
{
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (state && state->viewportSet) {
        *x = (unsigned)state->viewport.X;
        *y = (unsigned)state->viewport.Y;
        *w = (unsigned)state->viewport.Width;
        *h = (unsigned)state->viewport.Height;
    } else {
        *x = *y = *w = *h = 0;
    }
}

// COVERAGE: extern-C entry for win_main's per-frame hook.
extern "C" void Metal_MaybeJournalReplay(void)
{
    Metal_MaybeJournalReplayImpl();
}

// ---------------------------------------------------------------------------
// Cross-file helpers (defined here, used by metal_present.mm)
// ---------------------------------------------------------------------------
// Frame-latency semaphore (mirror d3d9.maxFrameLatency=1). The wait
// happens exactly once per frame, BEFORE the drawable is acquired
// (Metal_EnsureDrawableTexture). s_frameWaitDone is render-thread-only:
// set by the wait, cleared by Metal_EndFrameBookkeeping / Reset. The
// completion handler only signals the semaphore — it never touches the
// flag, so there is no cross-thread race on it.
void Metal_WaitForFrameSlot(MetalDeviceState *state)
{
    if (!state || !state->frameSemaphore || s_frameWaitDone)
        return;
    // Build R (slotlog): time the wait. In build Q the game fell to ~1 FPS
    // after a background/foreground transition with every frame taking
    // ~1000 ms — if the wait is the 1 s, this line proves it; if the wait
    // is instant, the 1 s lives elsewhere (present/draw/game logic).
    double t0 = CFAbsoluteTimeGetCurrent();
    // PHASE190: bounded wait with logged recovery. Logs froze at
    // Vorkuta frame 1063 (40 FPS -> 0, sound/diag alive, present
    // stopped): a lost completion signal must never wait forever.
    // A 5 s timeout is far beyond the worst measured frame (1981 ms);
    // replenish the lost slot once per timeout and wait again.
    while (dispatch_semaphore_wait(state->frameSemaphore,
               dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC)) != 0) {
        ++s_phase190Recoveries;
        Metal_Log("phase190: frame slot wait timeout frame=%u recoveries=%u waits=%u signals=%u — replenishing lost slot",
                  s_frameIndex, s_phase190Recoveries, s_phase190Waits, s_phase190Signals);
        IOS_Verdict(76, "phase190", "FAIL",
            "frameSlotTimeout=1 frame=%u recoveries=%u waits=%u signals=%u build=190",
            s_frameIndex, s_phase190Recoveries, s_phase190Waits, s_phase190Signals);
        dispatch_semaphore_signal(state->frameSemaphore);
    }
    ++s_phase190Waits;
    double waitMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    s_pres368[7].fetch_add((unsigned)waitMs,std::memory_order_relaxed); Pres368Max(8,(unsigned)waitMs); //368
    g_logPresentWaitUs.fetch_add((uint64_t)(waitMs * 1000.0),
                                 std::memory_order_relaxed); // LOGSYS
    g_logFrameSlotWaitUs245.fetch_add((uint64_t)(waitMs * 1000.0),
                                      std::memory_order_relaxed); // DROP245
    if (waitMs > 100.0) {
        Metal_Log("frameslot: wait took %.0f ms frame=%u (slot starved — completion lost/delayed?)",
                  waitMs, s_frameIndex);
    }
    s_frameWaitDone = true;
}

// Unconditional signal — completion-handler use only (one signal per
// frame, attached to the command buffer Present commits).
void Metal_SignalFrameSlot(MetalDeviceState *state)
{
    if (!state || !state->frameSemaphore)
        return;
    ++s_phase190Signals;
    dispatch_semaphore_signal(state->frameSemaphore);
}

// PHASE190: a non-Present path (occlusion flush, readback, Reset) that
// commits the waited frame's command buffer takes ownership of its
// signal and clears the wait flag, so Present cannot signal it twice
// and a later draw waits for a fresh slot instead of leaking this one.
extern "C" void Gpu275Note(double,double,int); // build 275 gpu275, logging only
void Metal_ConsumeFrameSlotForCommit(MetalDeviceState *state, id<MTLCommandBuffer> cb)
{
    if (!state || !cb || !s_frameWaitDone)
        return;
    ++s_phase190Consumed;
    // CRASH193: addCompletedHandler after commit asserts in Metal
    // (build191 startup crash). Only attach pre-commit; if this
    // buffer was already committed, signal directly instead.
    if (cb.status < MTLCommandBufferStatusCommitted) {
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            Gpu275Note(done.GPUStartTime,done.GPUEndTime,done.error?1:0);
            Metal_SignalFrameSlot(state);
        }];
    } else {
        Metal_SignalFrameSlot(state);
    }
    s_frameWaitDone = false;
}

// FREEZE195: presentLag baseline is 3-7 even at healthy 60 FPS
// (build193 logs), so lag alone must never trigger a skip/wait.
// Staleness is time since the last presented handler fired.
static std::atomic<double> s_lastPresented195{0};
extern "C" double Metal_PresentStale195(void){
    double t=s_lastPresented195.load(std::memory_order_acquire);
    return t>0 ? CFAbsoluteTimeGetCurrent()-t : 0;
}
//345 lag345: dropped presents behind overlay permanently inflate
//commits-presented (Hamza344 lag~2250, pace327 bound every menu frame).
//Rebase baseline on becomeActive; pace327 trigger/target/bound untouched.
static std::atomic<unsigned> s_lagBase345{0};
static std::atomic<unsigned> s_lagRebases345{0};
static std::atomic<unsigned> s_lag366[6]{{0},{0},{0},{0},{0},{0}}; // rebases,paceBound,paceFrames,handlerMs,lagBefore,lagAfter
extern "C" void Metal_Lag366Counts(unsigned*o){for(int i=0;i<6;i++)o[i]=s_lag366[i].load(std::memory_order_relaxed);}
extern "C" unsigned Metal_PresentLag191(void); //368 fwd
//368 pres368 logging only, no behaviour change. Hamza367: rendered~60
//presented0 8-10s, lag219->465 zombie / 49->589 campaign, ESC touch0.
//Code audit: gate-on cannot do this (nc262 paces 100ms, no presentDrawable
//so lag flat); semaphore wait bounded 5s+replenish, signal per completion;
//cached drawable cleared every Present. Lag growth proves presentDrawable
//issued, presented handler not firing, nextDrawable still succeeding =
//compositor-side stall; present-skip proven harmful REVERT196, so no
//watchdog/guessed recovery. Discriminator names exact stuck state:
//calls/handlers/gatedBg/gatedInactive/ndNil/ndWaitTotMs/ndMaxMs/
//slotWaitTotMs/slotWaitMaxMs/waits/signals/recoveries/episodes/
//episodeMaxDs/lastEpisodeDs/handlerAgeMs/gatePacked(bg,inactive,
//frameWaitDone,drawableCached)/lagEff/callsSinceHandler.
// s_pres368 storage fwd-declared above: calls,handlers,gBg,gInact,ndNil,ndTotMs,ndMaxMs,slotTotMs,slotMaxMs,episodes,epMaxDs,lastEpDs
static std::atomic<double> s_pres368LastHandler{0},s_pres368EpStart{0};
static std::atomic<unsigned> s_pres368CallsSinceHandler{0};
extern "C" void Metal_Pres368Counts(unsigned*o){
 for(int i=0;i<12;i++)o[i]=s_pres368[i].load(std::memory_order_relaxed);
 o[12]=s_phase190Waits;o[13]=s_phase190Signals;o[14]=s_phase190Recoveries;
 double lh=s_pres368LastHandler.load(std::memory_order_relaxed);
 o[15]=lh>0?(unsigned)((CFAbsoluteTimeGetCurrent()-lh)*1000.0):0;
 MetalDeviceState*st=Metal_GetCurrentDeviceState();
 o[16]=(IOS_AppInBackground()?1:0)|(IOS_AppInactive262()?2:0)|(s_frameWaitDone?4:0)|((st&&st->drawable)?8:0);
 o[17]=Metal_PresentLag191();o[18]=s_pres368CallsSinceHandler.load(std::memory_order_relaxed);}
//368 blue368 metal-side last-draw state snapshot (stored fields only).
static std::atomic<int> s_blue368Metal[10]{}; // zEn,zWrite,zFunc,scissorTest,vpX,vpY,vpW,vpH,scR,scB
extern "C" void Metal_Blue368MetalState(int*o){for(int i=0;i<10;i++)o[i]=s_blue368Metal[i].load(std::memory_order_relaxed);}
//371 beam371 logging only, replaces undone white370. Hamza370 Video86/photo:
//white striped beams temple 60FPS, sky garbage17 then clean, maxLog10=28.
//Count sky samples/garbage/clean/maxLog/lastFrame/lastGarbage/skyDraws/
//garbageFrames + last garbage material. No behaviour change, no guess.
static std::atomic<unsigned> s_beam371[8]{}; static char s_beam371Mat[64]="";
extern "C" void Metal_Beam371Counts(unsigned*o,char*m,int n){for(int i=0;i<8;i++)o[i]=s_beam371[i].load(std::memory_order_relaxed); if(m&&n>0)snprintf(m,(size_t)n,"%s",s_beam371Mat);}
static unsigned Metal_PresentLagRaw345(void){
    unsigned c = s_presentCommits191.load(std::memory_order_acquire);
    unsigned p = s_presentedFrames.load(std::memory_order_acquire);
    return c > p ? c - p : 0;
}
extern "C" unsigned Metal_PresentLag191(void)
{
    unsigned raw = Metal_PresentLagRaw345();
    unsigned base = s_lagBase345.load(std::memory_order_acquire);
    return raw > base ? raw - base : 0;
}
extern "C" unsigned Metal_RebasePresentLag345(void){
    unsigned raw = Metal_PresentLagRaw345();
    s_lagBase345.store(raw, std::memory_order_release);
    s_lagRebases345.fetch_add(1, std::memory_order_acq_rel);
    return raw;
}
extern "C" void Metal_Lag345Counts(unsigned*out){ // raw,base,effective,rebases,gated,paceBound,paceFrames
    out[0]=Metal_PresentLagRaw345(); out[1]=s_lagBase345.load(std::memory_order_acquire);
    out[2]=Metal_PresentLag191(); out[3]=s_lagRebases345.load(std::memory_order_acquire);
    out[4]=Metal_Nc262Gated(); out[5]=0; out[6]=0; }
extern "C" void Metal_NotePresentCommit191(void)
{
    s_presentCommits191.fetch_add(1, std::memory_order_acq_rel);
}
// GLITCH330 logging only, no behavior change. Build329 logs: dark
// patches still present (=327), tex dangling/feedback/depthNoCopy/
// neverUploaded deltas 0, film gradeApplied=0, exposure on target,
// but presentLag stuck 568-569 after 568 presentDrawable commits
// whose presented handlers never fired (cinematic/loading + game
// dropped-present episodes), so pace327 waits 17ms every frontend
// frame forever. Discriminate real queue vs cumulative dropped
// presents: aggregate present outcomes, handler delay, nextDrawable
// wait/nil/bg-skip, summary 1/10s with map/context and lag delta.
static std::atomic<unsigned> s_g330PresentCall{0}, s_g330BgSkip{0},
    s_g330NoDrawable{0}, s_g330Handler{0}, s_g330NdNil{0};
static std::atomic<unsigned long long> s_g330HandlerUs{0}, s_g330NdUs{0};
static std::atomic<unsigned> s_g330HandlerMaxUs{0}, s_g330NdMaxUs{0};
// LOG332 ten new cheap systems, counters only, summary 1/10s:
// a handler>33ms b handler>100ms c ndWait>16ms d ndWait>50ms
// e lag>=8 frames f lagMax g paceBoundHit h paceFrames
// i frameSlotWaitMs j drawableReuse. Build331 logs: glitch still
// in menu, 36s frontend only, Continue never reached, archive
// adds=0 so fix331 never engaged; fix331 undone whole in 332.
static std::atomic<unsigned> s_l332[10];
static void G330Max(std::atomic<unsigned> &a, unsigned v){
    unsigned cur=a.load(std::memory_order_relaxed);
    while(v>cur && !a.compare_exchange_weak(cur,v,std::memory_order_relaxed)){}
}
extern "C" void Metal_Glitch330NotePresent(int outcome){
    if(outcome==0){ s_g330PresentCall.fetch_add(1,std::memory_order_relaxed);
      s_pres368[0].fetch_add(1,std::memory_order_relaxed);
      unsigned csh=s_pres368CallsSinceHandler.fetch_add(1,std::memory_order_relaxed)+1;
      double lh=s_pres368LastHandler.load(std::memory_order_relaxed); double now368=CFAbsoluteTimeGetCurrent();
      if(!lh) s_pres368LastHandler.store(now368,std::memory_order_relaxed);
      else if(now368-lh>2.0&&csh>30&&s_pres368EpStart.load(std::memory_order_relaxed)==0){
        s_pres368EpStart.store(lh,std::memory_order_relaxed);
        s_pres368[9].fetch_add(1,std::memory_order_relaxed);} }
    else if(outcome==1) s_g330BgSkip.fetch_add(1,std::memory_order_relaxed);
    else s_g330NoDrawable.fetch_add(1,std::memory_order_relaxed);
}
extern "C" void Metal_Glitch330NoteHandler(double commitTime){
    double ms=(CFAbsoluteTimeGetCurrent()-commitTime)*1000.0;
    if(ms<0) ms=0;
    unsigned us=(unsigned)(ms*1000.0);
    s_lag366[3].store((unsigned)ms,std::memory_order_relaxed); //366 handler age
    { double now368=CFAbsoluteTimeGetCurrent(); double es=s_pres368EpStart.exchange(0,std::memory_order_relaxed);
      if(es>0){ unsigned ds=(unsigned)((now368-es)*10.0);
        s_pres368[11].store(ds,std::memory_order_relaxed); Pres368Max(10,ds); }
      s_pres368LastHandler.store(now368,std::memory_order_relaxed);
      s_pres368CallsSinceHandler.store(0,std::memory_order_relaxed);
      s_pres368[1].fetch_add(1,std::memory_order_relaxed); }
    s_g330Handler.fetch_add(1,std::memory_order_relaxed);
    if(ms>33) s_l332[0].fetch_add(1,std::memory_order_relaxed);
    if(ms>100) s_l332[1].fetch_add(1,std::memory_order_relaxed);
    s_g330HandlerUs.fetch_add(us,std::memory_order_relaxed);
    G330Max(s_g330HandlerMaxUs,us);
}
static void G330NoteNd(double ms,bool nilDrawable){
    s_pres368[5].fetch_add((unsigned)ms,std::memory_order_relaxed);
    Pres368Max(6,(unsigned)ms); if(nilDrawable)s_pres368[4].fetch_add(1,std::memory_order_relaxed);
    unsigned us=(unsigned)(ms*1000.0);
    s_g330NdUs.fetch_add(us,std::memory_order_relaxed);
    G330Max(s_g330NdMaxUs,us);
    if(nilDrawable) s_g330NdNil.fetch_add(1,std::memory_order_relaxed);
    if(ms>16) s_l332[2].fetch_add(1,std::memory_order_relaxed);
    if(ms>50) s_l332[3].fetch_add(1,std::memory_order_relaxed);
}
static void G330SummaryMaybe(){
    { unsigned l332lag=Metal_PresentLag191();
      if(l332lag>=8) s_l332[4].fetch_add(1,std::memory_order_relaxed);
      G330Max(s_l332[5],l332lag); }
    static double s_last=0; static unsigned s_lastLag=0,s_lastCall=0,s_lastHandler=0;
    static unsigned s_last332[10]={};
    double now=CFAbsoluteTimeGetCurrent();
    if(s_last && now-s_last<10.0) return;
    char map[64]; const char *ctx="";
    Metal_CurrentMapAndContext(map,sizeof(map),&ctx);
    unsigned lag=Metal_PresentLag191();
    unsigned call=s_g330PresentCall.load(std::memory_order_relaxed);
    unsigned handler=s_g330Handler.load(std::memory_order_relaxed);
    unsigned long long hus=s_g330HandlerUs.exchange(0,std::memory_order_relaxed);
    unsigned hmax=s_g330HandlerMaxUs.exchange(0,std::memory_order_relaxed);
    unsigned long long ndus=s_g330NdUs.exchange(0,std::memory_order_relaxed);
    unsigned ndmax=s_g330NdMaxUs.exchange(0,std::memory_order_relaxed);
    unsigned hd=handler-s_lastHandler;
    Metal_Log("glitch330: map=%s context=%s lag=%u lagDelta10s=%d presentCallDelta=%u handlerDelta=%u handlerAvgMs=%.2f handlerMaxMs=%.1f ndWaitTotMs=%.1f ndMaxMs=%.1f ndNil=%u bgSkip=%u noDrawable=%u stale195=%.2f loggingOnly=1 fix=0 build=330",
        map,ctx?ctx:"?",lag,(int)lag-(int)s_lastLag,call-s_lastCall,hd,
        hd?(double)hus/hd/1000.0:0.0,hmax/1000.0,ndus/1000.0,ndmax/1000.0,
        s_g330NdNil.load(std::memory_order_relaxed),
        s_g330BgSkip.load(std::memory_order_relaxed),
        s_g330NoDrawable.load(std::memory_order_relaxed),
        Metal_PresentStale195());
    { unsigned c332[10]; for(int i=0;i<10;i++) c332[i]=s_l332[i].load(std::memory_order_relaxed);
      Metal_Log("log332: map=%s context=%s aHandler33=%u bHandler100=%u cNd16=%u dNd50=%u eLagGe8=%u fLagMax=%u gPaceBound=%u hPaceFrames=%u iSlotWaitMs=%u jDrawableReuse=%u loggingOnly=1 fix=0 build=332",
        map,ctx?ctx:"?",c332[0]-s_last332[0],c332[1]-s_last332[1],
        c332[2]-s_last332[2],c332[3]-s_last332[3],c332[4]-s_last332[4],
        c332[5],c332[6]-s_last332[6],c332[7]-s_last332[7],
        c332[8]-s_last332[8],c332[9]-s_last332[9]);
      for(int i=0;i<10;i++) s_last332[i]=c332[i];
      s_l332[5].store(0,std::memory_order_relaxed); }
    { static unsigned s_last333[10]={}; static unsigned long long s_last333Us=0;
      unsigned c333[10]; for(int i=0;i<10;i++) c333[i]=s_l333[i].load(std::memory_order_relaxed);
      unsigned long long bus=s_l333BuildUs.load(std::memory_order_relaxed);
      Metal_Log("log333: map=%s context=%s aMissGame=%u bSkipPending=%u cQueueFull=%u dDrainInserted=%u eBuildMsTot=%llu fBuildMsMax=%u gPendMax=%u hConcMax=%u iReady=%u jSkip=%u fix333=1 build=333",
        map,ctx?ctx:"?",c333[0]-s_last333[0],c333[1]-s_last333[1],c333[2]-s_last333[2],
        c333[3]-s_last333[3],(bus-s_last333Us)/1000,c333[5],
        s_pipeMaxPend203.load(std::memory_order_relaxed),
        s_pipeMaxConc203.load(std::memory_order_relaxed),
        s_pipeAsyncReady202.load(std::memory_order_relaxed),
        s_pipeAsyncSkip202.load(std::memory_order_relaxed));
      for(int i=0;i<10;i++) s_last333[i]=c333[i];
      s_last333Us=bus; s_l333[5].store(0,std::memory_order_relaxed); }
    { // LOG335 ten new cheap summary-derived systems, zero per-draw cost:
      // a lagOffset b lagGrowth c handlerPerPresent d ndWaitPerPresent
      // e paceBoundRatioPct f missPer100Present g skipPendPer100Present
      // h buildMsPerMiss i handlerMaxOverAvgPct j presentsPerSec
      unsigned cd=call-s_lastCall; unsigned missD=s_l333[0].load(std::memory_order_relaxed);
      static unsigned s_lastMiss335=0,s_lastSkip335=0; static unsigned long long s_lastBus335=0;
      unsigned skipD=s_l333[1].load(std::memory_order_relaxed);
      unsigned long long bus335=s_l333BuildUs.load(std::memory_order_relaxed);
      unsigned paceB=s_l332[6].load(std::memory_order_relaxed), paceF=s_l332[7].load(std::memory_order_relaxed);
      static unsigned s_lastPaceB335=0,s_lastPaceF335=0;
      double hAvg=hd?(double)hus/hd/1000.0:0.0;
      Metal_Log("log335: map=%s context=%s aLagOffset=%u bLagGrowth=%d cHandlerPerPresent=%.2f dNdWaitPerPresentMs=%.2f ePaceBoundPct=%u fMissPer100=%u gSkipPendPer100=%u hBuildMsPerMiss=%llu iHandlerMaxOverAvgPct=%u jPresentPerSec=%.1f loggingOnly=1 log334HookRemoved=1 fix333Kept=1 build=335",
        map,ctx?ctx:"?",lag,(int)lag-(int)s_lastLag,cd?(double)hd/cd:0.0,
        cd?(double)ndus/cd/1000.0:0.0,
        (paceF-s_lastPaceF335)?(paceB-s_lastPaceB335)*100/(paceF-s_lastPaceF335):0,
        cd?(missD-s_lastMiss335)*100/cd:0, cd?(skipD-s_lastSkip335)*100/cd:0,
        (missD-s_lastMiss335)?(bus335-s_lastBus335)/1000/(missD-s_lastMiss335):0,
        hAvg>0?(unsigned)((hmax/1000.0)/hAvg*100.0):0, cd/10.0);
      s_lastMiss335=missD; s_lastSkip335=skipD; s_lastBus335=bus335;
      s_lastPaceB335=paceB; s_lastPaceF335=paceF; }
    s_last=now; s_lastLag=lag; s_lastCall=call; s_lastHandler=handler;
}
// FREEZE191: bounded replacement for waitUntilCompleted. A GPU buffer
// that never completes must not freeze the engine thread forever;
// log item77 and return so the frame can proceed/drop.
bool Metal_WaitCompletedBounded191(id<MTLCommandBuffer> cb, const char *what)
{
    if (!cb) return false;
    if (cb.status == MTLCommandBufferStatusCompleted) return true;
    if (cb.status == MTLCommandBufferStatusError) return false;
    // CRASH193: every caller commits BEFORE calling this, and
    // addCompletedHandler after commit is a Metal assertion
    // (build191 crashed at startup in Metal_ReadImageFirstPixel:
    // "Completed handler provided after commit call"). Never attach
    // a handler to a committed buffer: poll status, bounded 3s.
    if (cb.status >= MTLCommandBufferStatusCommitted) {
        const double start = CFAbsoluteTimeGetCurrent();
        while (CFAbsoluteTimeGetCurrent() - start < 3.0) {
            MTLCommandBufferStatus st = cb.status;
            if (st == MTLCommandBufferStatusCompleted) return true;
            if (st == MTLCommandBufferStatusError) return false;
            struct timespec ts{0, 200000}; // 0.2ms
            nanosleep(&ts, nullptr);
        }
    } else {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            (void)done; dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3LL * NSEC_PER_SEC)) == 0)
            return cb.status != MTLCommandBufferStatusError;
    }
    ++s_freeze191Recoveries;
    Metal_Log("freeze191: waitUntilCompleted timeout what=%s status=%ld recoveries=%u presentLag=%u",
              what ? what : "?", (long)cb.status,
              s_freeze191Recoveries.load(), Metal_PresentLag191());
    IOS_Verdict(77, "freeze191", "FAIL",
        "waitTimeout=1 what=%s recoveries=%u presentLag=%u crash193=1 build=193",
        what ? what : "?", s_freeze191Recoveries.load(), Metal_PresentLag191());
    return false;
}
// FREEZE191 watchdog unstick (diag thread): replenish frame slots and
// invalidate the drawable so a blocked acquire/wait can proceed.
extern "C" void Metal_Freeze191Unstick(void)
{
    ++s_freeze191Recoveries;
    s_invalidateDrawablePending.store(true, std::memory_order_release);
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (state && state->frameSemaphore) {
        dispatch_semaphore_signal(state->frameSemaphore);
        dispatch_semaphore_signal(state->frameSemaphore);
        dispatch_semaphore_signal(state->frameSemaphore);
    }
    Metal_Log("freeze191: watchdog unstick recoveries=%u presentLag=%u",
              s_freeze191Recoveries.load(), Metal_PresentLag191());
}
// FREEZE194: stage heartbeat + thread stack capture. Build193 logs
// proved waits=signals and presentLag stuck at 7: GPU finished, the
// compositor stopped presenting, engine blocked acquiring/presenting.
// Stage names the last engine step; stacks name the exact block.
static std::atomic<int> s_stage194{0};
static std::atomic<double> s_stage194Time{0};
static std::atomic<unsigned> s_presentSkip194{0};
extern "C" void IOS_Crumb200(int,int);
extern "C" void Metal_Stage194(int stage){
    s_stage194.store(stage,std::memory_order_release);
    s_stage194Time.store(CFAbsoluteTimeGetCurrent(),std::memory_order_release);
}
extern "C" void Metal_Freeze194Info(int *stage,double *ageSec,unsigned *skips){
    *stage=s_stage194.load(std::memory_order_acquire);
    double t=s_stage194Time.load(std::memory_order_acquire);
    *ageSec=t>0?CFAbsoluteTimeGetCurrent()-t:0;
    *skips=s_presentSkip194.load(std::memory_order_acquire);
}
extern "C" void Metal_NotePresentSkip194(void){ s_presentSkip194.fetch_add(1,std::memory_order_acq_rel); }
extern "C" unsigned Metal_PresentSkip194(void){ return s_presentSkip194.load(std::memory_order_acquire); }
extern "C" void Metal_Freeze194Stacks(void){
#if defined(__arm64__)
    // FREEZE195 safe capture: collect pc/lr ONLY while suspended (no
    // dladdr/snprintf/log/malloc under suspension — a suspended thread
    // may hold those locks), validate the fp chain, resume, then
    // symbolicate. Check suspend return; never resume unsuspended.
    struct Cap195 { unsigned idx; uintptr_t pc; uintptr_t lr[8]; int n; };
    Cap195 caps[64]; int ncap=0;
    thread_act_array_t threads=nullptr; mach_msg_type_number_t count=0;
    if(task_threads(mach_task_self(),&threads,&count)!=KERN_SUCCESS) return;
    mach_port_t self=mach_thread_self();
    for(mach_msg_type_number_t i=0;i<count && ncap<64;i++){
        if(threads[i]==self) continue;
        if(thread_suspend(threads[i])!=KERN_SUCCESS) continue;
        arm_thread_state64_t st; mach_msg_type_number_t sc=ARM_THREAD_STATE64_COUNT;
        if(thread_get_state(threads[i],ARM_THREAD_STATE64,(thread_state_t)&st,&sc)==KERN_SUCCESS){
            Cap195 &c=caps[ncap]; c.idx=(unsigned)i; c.pc=(uintptr_t)st.__pc; c.n=0;
            uintptr_t fp=(uintptr_t)st.__fp;
            for(int fr=0;fr<8;fr++){
                if(!fp || (fp&15) || fp<0x100000000ULL || fp>0x800000000000ULL) break;
                uintptr_t *frame=(uintptr_t*)fp;
                uintptr_t next=frame[0]; uintptr_t lr=frame[1];
                if(!lr) break;
                c.lr[c.n++]=lr;
                if(next<=fp) break;
                fp=next;
            }
            ncap++;
        }
        thread_resume(threads[i]);
    }
    mach_port_deallocate(mach_task_self(),self);
    for(mach_msg_type_number_t i=0;i<count;i++) mach_port_deallocate(mach_task_self(),threads[i]);
    vm_deallocate(mach_task_self(),(vm_address_t)threads,count*sizeof(thread_act_t));
    for(int i=0;i<ncap;i++){
        char buf[1024];
        int off=snprintf(buf,sizeof(buf),"freeze195: thread %u pc=0x%lx",caps[i].idx,(unsigned long)caps[i].pc);
        Dl_info di; if(dladdr((void*)caps[i].pc,&di)&&di.dli_sname) off+=snprintf(buf+off,sizeof(buf)-off," %s",di.dli_sname);
        for(int fr=0;fr<caps[i].n && off<(int)sizeof(buf)-80;fr++){
            off+=snprintf(buf+off,sizeof(buf)-off," <-0x%lx",(unsigned long)caps[i].lr[fr]);
            if(dladdr((void*)caps[i].lr[fr],&di)&&di.dli_sname) off+=snprintf(buf+off,sizeof(buf)-off," %s",di.dli_sname);
        }
        Metal_Log("%s",buf);
    }
#endif
}
extern "C" void Metal_Phase190Counts(unsigned *waits, unsigned *signals,
                                     unsigned *recoveries, unsigned *consumed)
{
    *waits = s_phase190Waits; *signals = s_phase190Signals;
    *recoveries = s_phase190Recoveries; *consumed = s_phase190Consumed;
}

bool Metal_FrameSlotWaited()
{
    return s_frameWaitDone;
}

// Acquire this frame's drawable (lazy: at the first draw of the frame
// that targets the backbuffer, or in Present if no draw happened).
// Waits for the frame slot first, so a blocked frame never holds a
// drawable. Returns the drawable texture, or nil (logged once).
id<MTLTexture> Metal_EnsureDrawableTexture(MetalDeviceState *state)
{
    Pres273Add(0); // build 273 logging only
    G330SummaryMaybe(); // glitch330 logging only
    if (!state || !state->layer) { Pres273Add(1); return nil; }
    // BGRETURN (2026-12-11): never acquire/present while backgrounded.
    // An in-flight frame hitting background used to call nextDrawable
    // occluded: pool drawables held by the compositor, ~1 s timeout,
    // nil, repeat = exactly 1 fps. Returning nil here takes the
    // existing balance path in Present (commit without present,
    // semaphore signalled). Logged once per background episode.
    {
        static bool s_bgGateLogged = false;
        if (IOS_AppInBackground() || IOS_AppInactive262()) { // nc262
            Pres273Add(IOS_AppInBackground() ? 3 : 4); // build 273
            s_pres368[IOS_AppInBackground()?2:3].fetch_add(1,std::memory_order_relaxed); //368
            if (IOS_AppInactive262() && !IOS_AppInBackground()) {
                s_nc262Gated.fetch_add(1, std::memory_order_acq_rel);
                // nc262: pace dropped frames instead of the uncapped
                // render seen foreground-inactive. fix320 (build319
                // logs): 16ms still rendered 56fps presented=0 for
                // 5s in frontend while inactive, wasting thermal
                // budget; pace occluded frames to ~10/s. Active
                // foreground path untouched, NC return latency
                // bounded by this 100ms.
                struct timespec ts262{0, 100000000};
                nanosleep(&ts262, nullptr);
            }
            IOS_BgCounterInc(2);
            if (!s_bgGateLogged) {
                s_bgGateLogged = true;
                Metal_Log("present: background gate — drawable acquire skipped frame=%u",
                          s_frameIndex);
            }
            return nil;
        }
        s_bgGateLogged = false;
    }
    // BGRETURN: foreground drawable invalidation is render-thread
    // owned now (atomic flag from WillEnterForeground), consumed
    // between frames before acquire — no cross-thread nil race.
    if (s_invalidateDrawablePending.exchange(false, std::memory_order_acq_rel))
        state->drawable = nil;
    if (state->drawable) { Pres273Add(2); s_l332[9].fetch_add(1,std::memory_order_relaxed); return state->drawable.texture; }
    // FREEZE191: never let nextDrawable block unbounded on an empty pool.
    if (!state->layer.allowsNextDrawableTimeout)
        state->layer.allowsNextDrawableTimeout = YES;
    if (state->layer.maximumDrawableCount < 3)
        state->layer.maximumDrawableCount = 3;
    IOS_Crumb200(5, 0);
    // PACE327 (pace2 proven v1.2.4, issue5p): pace263 lag<=2
    // bound50ms fixed the seated-guy glitch (Hamza confirmed) but
    // serialized the menu to frameMs=50.0 presentFps=20, pace wait
    // 40.8ms lag3->2, presentWait only 0.8/s. Lag baseline is 3-7
    // even healthy. So pace only when queue deep (lag>=4), target
    // lag<=3, bound one vsync (17ms), then proceed anyway
    // (non-blocking): never sleep a whole frame away. Frontend
    // only; gameplay/loading/pool/semaphore/panel untouched.
    // fps263 constant cache undone/absent, gradeRamp absent.
    // If seated-guy glitch returns, undo pace327 exactly (red line).
    {
        char paceMap[64]; const char *paceCtx = "";
        Metal_CurrentMapAndContext(paceMap, sizeof(paceMap), &paceCtx);
        if (paceCtx && std::strcmp(paceCtx, "menu") == 0) {
            //366 lag366: Hamza365 menu lag223 paceBound100% wait17ms every
            //frame, handlerDelta=presentDelta handlerAvg27-44ms ndWait~0.
            //Frame semaphore3+drawable pool3 means lag>8 cannot be a real
            //queue; it is cumulative dropped presents. Reuse lag345 rebase
            //only then; pace327 trigger/target/bound exact for lag4-8.
            unsigned paceLag0 = Metal_PresentLag191();
            if(paceLag0>8){
                s_lag366[4].store(paceLag0,std::memory_order_relaxed);
                Metal_RebasePresentLag345();
                s_lag366[0].fetch_add(1,std::memory_order_relaxed);
                paceLag0=Metal_PresentLag191();
                s_lag366[5].store(paceLag0,std::memory_order_relaxed);
            }
            if (paceLag0 >= 4) {
                double paceT0 = CFAbsoluteTimeGetCurrent();
                while (Metal_PresentLag191() > 3 &&
                       CFAbsoluteTimeGetCurrent() - paceT0 < 0.017) {
                    struct timespec ts327{0, 500000};
                    nanosleep(&ts327, nullptr);
                }
                static std::atomic<unsigned> s_pace327{0};
                static std::atomic<unsigned long long> s_pace327WaitUs{0};
                double paceWaitMs =
                    (CFAbsoluteTimeGetCurrent() - paceT0) * 1000.0;
                unsigned paceN =
                    s_pace327.fetch_add(1, std::memory_order_acq_rel) + 1;
                s_l332[7].fetch_add(1,std::memory_order_relaxed); s_lag366[2].fetch_add(1,std::memory_order_relaxed);
                if(paceWaitMs>=16.5){s_l332[6].fetch_add(1,std::memory_order_relaxed);s_lag366[1].fetch_add(1,std::memory_order_relaxed);}
                unsigned long long paceWaitTotUs = s_pace327WaitUs.fetch_add(
                    (unsigned long long)(paceWaitMs * 1000.0),
                    std::memory_order_acq_rel) +
                    (unsigned long long)(paceWaitMs * 1000.0);
                if ((paceN % 100) == 1) {
                    IOS_Verdict(289, "pace327", "ARMED",
                        "pace327=1 pace2ProvenV124=1 frontendOnly=1 "
                        "lagBefore=%u lagAfter=%u waitMs=%.1f "
                        "boundMs=17 triggerLag=4 targetLag=3 "
                        "paceFrames=%u paceWaitTotMs=%llu "
                        "fps263Absent=1 gradeRampAbsent=1 picsGovern=1 "
                        "build=327",
                        paceLag0, Metal_PresentLag191(), paceWaitMs,
                        paceN, paceWaitTotUs / 1000);
                }
            }
        }
    }
    Metal_Stage194(3); { double t332=CFAbsoluteTimeGetCurrent();
      Metal_WaitForFrameSlot(state);
      s_l332[8].fetch_add((unsigned)((CFAbsoluteTimeGetCurrent()-t332)*1000.0),std::memory_order_relaxed); }
    Metal_Stage194(4);
    IOS_Crumb200(6, 0); IOS_Crumb200(3, 0);
    // 1FPS proof (FINDINGS-20261211-1fps-stall): time drawable acquisition;
    // a ~1 s block here was the prime suspect and was previously untimed.
    Pres273Add(5); // build 273 logging only
    double ndStart = CFAbsoluteTimeGetCurrent();
    id<CAMetalDrawable> drawable = [state->layer nextDrawable];
    IOS_Crumb200(4, drawable ? 1 : 0);
    double ndMs = (CFAbsoluteTimeGetCurrent() - ndStart) * 1000.0;
    G330NoteNd(ndMs, drawable==nil); // glitch330 logging only
    g_logPresentWaitUs.fetch_add((uint64_t)(ndMs * 1000.0),
                                 std::memory_order_relaxed); // LOGSYS
    g_logDrawableWaitUs245.fetch_add((uint64_t)(ndMs * 1000.0),
                                     std::memory_order_relaxed); // DROP245
    { uint64_t us273=(uint64_t)(ndMs*1000.0); Pres273Add(7,us273);
      if(us273>s_p273[8].load(std::memory_order_relaxed))
       s_p273[8].store(us273,std::memory_order_relaxed);
      if(ndMs>8)Pres273Add(9); if(ndMs>16)Pres273Add(10);
      if(ndMs>50)Pres273Add(11); if(ndMs>250)Pres273Add(12); }
    if (ndMs > 250.0) IOS_NoteNextDrawableSlow();
    if (ndMs > 50.0) {
        static double s_lastNdLog = 0;
        double ndNow = CFAbsoluteTimeGetCurrent();
        if (ndNow - s_lastNdLog >= 1.0) {
            s_lastNdLog = ndNow;
            Metal_Log("present: nextDrawable took %.0f ms frame=%u maxDrawables=%lu timeout=%d (throttled 1/s)",
                      ndMs, s_frameIndex,
                      (unsigned long)state->layer.maximumDrawableCount,
                      (int)state->layer.allowsNextDrawableTimeout);
        }
    }
    if (!drawable) { Pres273Add(6); // build 273 logging only
        // Build Q: throttled (1/sec) instead of once-only, so repeat resume
        // failures show up in the log instead of going silent.
        static double s_lastNilLog = 0;
        double now = CFAbsoluteTimeGetCurrent();
        if (now - s_lastNilLog >= 1.0) {
            s_lastNilLog = now;
            Metal_Log("lifecycle: nextDrawable=nil frame=%u (throttled 1/s)", s_frameIndex);
        }
        return nil;
    }
    state->drawable = drawable;
    if (s_swapChain)
        s_swapChain->backbuffer.tex = drawable.texture;
    return drawable.texture;
}

// Present-time pass setup (called from Metal_Present after any active
// encoder is ended):
//   - a pending Clear() with no following draw to the same targets is
//     applied now via a begin+end pass;
//   - a frame with no pass at all still presents a black frame so the
//     app does not stall (the pass is forced onto the backbuffer).
void Metal_PresentPassSetup(MetalDeviceState *state)
{
    if (!state)
        return;
    // LOGSYS framespike: worst frames with cause tags, diffed from
    // cumulative counters since last present. >50 ms only, max 1/s,
    // suppressed count carried. Proves whether a hitch was pipeline
    // builds, archive adds, serialize, evictions, or present wait —
    // or none of them (game logic / GPU).
    {
        static double s_lastPresent = 0;
        static unsigned s_lastMiss = 0, s_lastEvict = 0;
        static uint64_t s_lastBuildUs = 0, s_lastAddUs = 0;
        static uint64_t s_lastSerUs = 0, s_lastWaitUs = 0;
        static double s_lastSpikeLog = 0;
        static unsigned s_suppressed = 0;
        static double s_suppWorstMs = 0, s_suppBuildMs = 0, s_suppWaitMs = 0;
        static double s_lastReplayMsTotal = 0;
        const double now = CFAbsoluteTimeGetCurrent();
        if (s_launchTime == 0) s_launchTime = now;
        MetalShaderCompileStats lst;
        Metal_GetShaderCompileStats(&lst);
        const uint64_t addUs = (uint64_t)(lst.archiveAddMs * 1000.0);
        const uint64_t buildUs = g_logPipeBuildUs.load(std::memory_order_relaxed);
        const uint64_t serUs = g_logSerializeUsTotal.load(std::memory_order_relaxed);
        const uint64_t waitUs = g_logPresentWaitUs.load(std::memory_order_relaxed);
        const unsigned evict = g_metalMemPipeEvicted.load(std::memory_order_relaxed);
        if (s_lastPresent > 0) {
            const double frameMs = (now - s_lastPresent) * 1000.0;
            // FIXALL item12: bg-spanning interval is not a frame
            if (frameMs < 5000.0 && !IOS_AppInBackground()
                && (uint64_t)(frameMs * 1000.0) > s_worstFrameUs)
                s_worstFrameUs = (uint64_t)(frameMs * 1000.0);
            if (frameMs > 50.0 && !Metal_ArchiveFillActive()) {
                if (now - s_lastSpikeLog >= 1.0) {
                    char map[64]; const char *ctx = "menu";
                    Metal_CurrentMapAndContext(map, sizeof(map), &ctx);
                    IOS_LogsysCount(0);
                    DropCause245Phases phSpike245;
                    phSpike245.presentWaitMs = (waitUs - s_lastWaitUs) / 1000.0;
                    phSpike245.pipeBuildMs = (buildUs - s_lastBuildUs) / 1000.0;
                    phSpike245.serializeMs = (serUs - s_lastSerUs) / 1000.0;
                    phSpike245.archiveAddMs = (addUs - s_lastAddUs) / 1000.0;
                    DropCause245Result rcSpike245 =
                        DropCause245Classify(frameMs, phSpike245);
                    Metal_Log("framespike: frame=%u ms=%.0f map=%s context=%s pipeBuilds=%u buildMs=%.1f archiveAddMs=%.1f serializeMs=%.1f evicts=%u presentWaitMs=%.1f suppressed=%u suppWorstMs=%.0f suppBuildMs=%.1f suppWaitMs=%.1f replayMs=%.0f cause245=%s measuredMs=%.1f unexplainedMs=%.1f loggingOnly=1 build=245",
                              s_frameIndex, frameMs, map, ctx,
                              s_pipeMisses - s_lastMiss,
                              (buildUs - s_lastBuildUs) / 1000.0,
                              (addUs - s_lastAddUs) / 1000.0,
                              (serUs - s_lastSerUs) / 1000.0,
                              evict - s_lastEvict,
                              (waitUs - s_lastWaitUs) / 1000.0,
                              s_suppressed, s_suppWorstMs, s_suppBuildMs, s_suppWaitMs,
                              s_replayMsTotal - s_lastReplayMsTotal,
                              rcSpike245.cause, rcSpike245.measuredMs,
                              rcSpike245.unexplainedMs);
                    s_lastSpikeLog = now;
                    s_suppressed = 0; s_suppWorstMs = 0; s_suppBuildMs = 0; s_suppWaitMs = 0;
                } else {
                    ++s_suppressed;
                    if (frameMs > s_suppWorstMs) s_suppWorstMs = frameMs;
                    s_suppBuildMs += (buildUs - s_lastBuildUs) / 1000.0;
                    s_suppWaitMs += (waitUs - s_lastWaitUs) / 1000.0;
                }
            }
        }
        s_lastPresent = now;
        s_lastMiss = s_pipeMisses;
        s_lastEvict = evict;
        s_lastBuildUs = buildUs;
        s_lastAddUs = addUs;
        s_lastSerUs = serUs;
        s_lastWaitUs = waitUs;
        s_lastReplayMsTotal = s_replayMsTotal;
    }
    Metal_DrainDeferredReleases(); // BOUNDFIX: parent refs, once per frame
    // linefix2 (O): a null stored RT is ambiguous — a scene-RT clear
    // issued while the backend still held null (previous frame's
    // target) must not match the backbuffer pass (whose renderTarget
    // is also null), or the scene clear suppresses the black synthesis
    // and the line survives. Require a non-null stored RT; genuine
    // backbuffer clears issued with null RT are still covered because
    // the synthesis fires black (SCR_ClearScreen is black).
    if (s_pendingClearValid && s_pendingClearRT != nullptr &&
        s_pendingClearRT == state->renderTarget &&
        s_pendingClearDS == state->depthStencil) {
        MetalClearParams params = s_pendingClearParams;
        MetalSurface *bb = Metal_BackbufferSurface(state);
        if (!state->renderTarget ||
            (state->renderTarget && Metal_Unwrap<MetalSurface>(state->renderTarget) == bb)) {
            if (!Metal_EnsureDrawableTexture(state)) {
                Metal_ClearPendingClear(); // BOUNDFIX: dropped clear drops refs
                return;
            }
        }
        Metal_BeginRenderPass(state, &params);
        Metal_EndRenderPass(state);
        Metal_ClearPendingClear(); // BOUNDFIX: release after Begin+End
        s_frameHadPass = true;
        return;
    }
    // Build Q (linefix3): a pending clear for a DIFFERENT (offscreen) RT
    // must still be applied — to its stored RT/DS — instead of being
    // dropped. The black transition frame is drawn into offscreen scene
    // RTs, not the drawable, so a scene-RT clear that never matches the
    // backbuffer would otherwise leave the scene RT's last row/col
    // stale (the bottom line). Temporarily switch to the stored RT/DS,
    // begin+end a pass, restore.
    if (s_pendingClearValid && s_pendingClearRT != nullptr) {
        MetalClearParams params = s_pendingClearParams;
        IDirect3DSurface9 *savedRT = state->renderTarget;
        IDirect3DSurface9 *savedDS = state->depthStencil;
        // BOUNDFIX (1602 §2.2c): direct swap, NOT BindSlot — the slot
        // refs stay with savedRT/savedDS; the pending-clear refs cover
        // the temporary targets until released after Begin+End below.
        state->renderTarget = s_pendingClearRT;
        state->depthStencil = s_pendingClearDS;
        Metal_BeginRenderPass(state, &params);
        Metal_EndRenderPass(state);
        state->renderTarget = savedRT;
        state->depthStencil = savedDS;
        Metal_ClearPendingClear();
        s_frameHadPass = true;
        // Fall through: the black-drawable synthesis below still runs if
        // no backbuffer pass happened this frame.
    }
    // Build Q (linefix3): gate on the BACKBUFFER pass, not any pass.
    // s_frameHadPass is set by any pass including offscreen ones, so on
    // exactly the transition frames that need it (offscreen pass ran, no
    // backbuffer pass ran) the old gate suppressed the black synthesis.
    if (!s_frameHadBackbufferPass) {
        if (!Metal_EnsureDrawableTexture(state))
            return;
        IDirect3DSurface9 *savedRT = state->renderTarget;
        state->renderTarget = nullptr; // force the pass onto the drawable
        MetalClearParams black;
        black.clearColor = true;
        black.clearColorValue[0] = 0.0f;
        black.clearColorValue[1] = 0.0f;
        black.clearColorValue[2] = 0.0f;
        black.clearColorValue[3] = 1.0f;
        Metal_BeginRenderPass(state, &black);
        Metal_EndRenderPass(state);
        state->renderTarget = savedRT;
        s_frameHadPass = true;
    } else {
        // Bottom-line fix (6h round): a backbuffer pass DID run, so the
        // black synthesis above cannot help — the first-backbuffer-pass
        // clear ran too early (before the 3D draws repainted the edge)
        // and the postfx quad misses the last row/col. Repaint the edge
        // from its neighbour now, after all draws, before present. Fail
        // safe inside: if the blit cannot run (framebufferOnly), it logs
        // and present continues without the paint.
        Metal_PaintBackbufferEdge(state);
    }
    // NOTE (build Q, L10): the Present-time pass state (hadPass/hadBBPass/
    // pendClear) is logged in the per-second scopelog summary below, not
    // here — logging it per Present would spam the log at ~30/sec.
}

// End-of-frame bookkeeping (called from Metal_Present after commit):
// advance the constant ring, reset per-frame counters, drop any
// un-applied pending clear, and log a one-line frame summary every
// 60 frames (once per second at 60 fps — the 600-frame interval never
// surfaced in device logs).
// texsum subst= string: which substitutions/fixes are active in this
// build. SUNFIX+BLOOMKILL+DOFKILL now — the bloomkill (L) fix build:
// the c19 sun specular zero is re-applied (scope-blur fix, proven by
// the fogdiag2 A/B), the sun visibility uses the engine's no-query path
// with the sight trace removed (rect area only — the trace always hit
// through the sealed map, so lastVis was always 0), bloom is BACK ON
// with the breakpoint floor in RB_SetBloomConstants (bloomfix (N):
// the scopelog proved the temple's breakpoint ~0.16 was far below
// the engine's 1.0 default, so most of the scene bloomed — the
// brown wash; the floor clamps it to 1.0 and the kill guards are
// narrowed to NX-only), DOF is forced off on iOS at the
// point of use in R_SetDepthOfField plus a startup force after the
// config exec (the bloomkill default change alone did not take — the
// saved config.cfg overrides it with `seta r_dof_enable "1"`), the
// half-pixel uniform is RESTORED to the original (-1/W, +1/H) offset
// (the scopelog zero was refuted on device: the line stayed and the
// picture went softer), the bottom line is fixed on the clear side
// in Metal_BeginRenderPass (the game's 2D projection shifts every
// fullscreen quad by -0.5 px and the backbuffer was never cleared,
// so the last row/column kept stale warm content — the first
// backbuffer pass of the frame now synthesises a black clear),
// and a per-second scopelog reports the scope/DOF state, the bloom
// values, the film curve, and the Metal viewport/backbuffer state,
// plus a bloomfix: line proving the breakpoint clamp and a headlog:
// line for the Campaign black-faces diagnostic.
// The fogdiag2 (J)
// r_fog_disable 1 diagnostic is removed — it never took effect (the
// fogdiag proof lines showed r_fog_disable=0, fogSettings COPIED), and
// the washlog instead proves fogF=0.0038 at 2 m, i.e. fog contributes
// ~0.4% at near range and cannot be the near-wash cause; that washlog
// evidence (not the disable test) is what exonerates fog for the near
// wash. Every substitution from the bloom hunt (lightdiag3, diffwhite,
// envcube, probediag, s11diag, bloomcube) is removed — the real diffuse,
// real lightmaps, real env cube and real model-lighting volume are
// bound. This string is a hardcoded build label, NOT proof — it proves
// nothing by itself; the sunfix:/sunvis: log lines are the proof.
// Kept as a function so texsum's format stays stable. Non-static so
// the washlog in rb_fog.cpp can print it (extern declaration there).
const char *Metal_TexSumSubst()
{
    // Build Q: LINEFIX2 -> LINEFIX3 (pending-clear survival + backbuffer
    // Present gate), HEADLOG -> HEADLOG2 (lt/sm + skipped), new tags
    // LIFECYCLE (quit/resume/audio/line lifecycle log), CARCTL (car
    // diagnostic + car controls), PROMPT (button-prompt substitution).
    // 6h round: BLOOMRES removed (build Y proved the replacement
    // produces a fully black MIP2 — stock resampleFinal restored, the
    // MIP2 cause is still under investigation via mip2probe:); new
    // tags RUNBIND (Campaign L3 binding + verification log), UNGATE
    // (online menu PatchEntry ungating), EDGEPAINT (bottom-line blit,
    // framebufferOnly=NO), DIAGSUM (IOS_DiagSummary hub + *sum lines),
    // PREWARM (first-launch whole-game shader sweep).
    // PATHFIX (2026-12-10): pre-warm singleton world save/restore +
    // DANGLING path guard (SIGSEGV 20:05:06 in Path_NearestNodeNotCrossPlanes).
    // WHITEFIX (2026-12-10): marker-valid warm-up builds the frontend's +
    // builtin materials' shaders at startup (2121 on-demand compiles,
    // 64.6 s, white screen on a marker-valid launch), and the MSL
    // reflection is cached to disk so a source-cache hit no longer
    // re-runs the D3D9->MSL translation.
    // ARCHIVEFIX (2026-12-10): shader cache + binary archive + pre-warm
    // manifest moved to Documents/BO1/metal (persistent — survives app
    // deletion, like the game data); serialize-throttle overflow fixed
    // (time_point::min() init wrapped negative so the throttle never
    // opened and the archive was never written); tag bumped to msl4 so
    // the sweep rebuilds once in the new location; archive hit/miss
    // logging + flush on background added.
    return "SCOPELOG+BLOOMFIX3+DOFKILL+LINEFIX3+HEADLOG2+HITLOG+BLOOMDIAG+FLASHPROBE+LIFECYCLE+CARCTL+PROMPT+FRAMESLOT3+SNDPAUSE+SLOTLOG+GLOWFIX+STREAKOFF+PROMPT2+QUITFIX+LINEPROBE2+BLOOMDIAG2+PROMPT3+GLOWFIX2+PROMPT4+FILMLOG+RUNBIND+UNGATE+EDGEPAINT+DIAGSUM+PREWARM+COPYDRAIN+PRINTSAFE+TICKER+XMODEL2K+XGLOBFIX+SHARP2+FPSCAP+EDITMOVE+UNLOADFIX+FPSCAPFIX+UNLOADFIX2+UNLOADFIX3+XANIM10K+POOLS6+MAPENTS32+TEXSUMFIX+SWEEPUNLOAD+LINKFIX+INSTALLDET+FREEFIX+OVERRIDEFIX+VDESCFIX+PATHFIX+WHITEFIX+AUDITFIX+LOADFIX+ARCHIVEFIX+ARCHIVEFIX2+WIPEMSL5+SHADERPROGRESS+FIXA+S14SWAP+CENSUSFIX+POOLFIX+SHADERMEM+LOCKFIX+PIPEKEY+WIPEOFF+POSTSWEEP+ONEBUILD+NOWATCHDOG+PROBES1+OCCQ+DEDUPHARDEN+BOUNDFIX+BLOOMPROBE+FILLFIX+FILLSPEED+FILLPAINT+FILLHARDEN+FILLPOOL+FPSFREE+BGRETURN+PIPECACHE+SESSIONARCHIVE+COVERAGE+BLOOMVP+LOGSYS+HITVEIL+SHOCKBURST+UI3DSUM+SKYSAMP+AUTOBUILD+MAGENTABAND+MAGENTA2+STRETCHBG+RUNPROBE+HITVEIL2+GLOWOFF+GLOWOFF2+DATAINV+ERRPOP+GLOWCENT+GLOWCENT2+GLOWCONST+GLOWAPPLY+HITVEIL3+GLOWAPPLY2+HITVEIL4+GLOWSWEEP+HITVEIL5+UI3DWIN+READBACK2+GLOWTUNE2+LOGHDR+SUNCAP+FLASHPROBE2+GLOWSHIFT+GLOWSHIFT2+GLOWSHIFT3+MENUDARK+HITVEIL6+ONLINEGLOW+TEXTSHARP+MENUVIEW+MENUGRADE+FIXALL+REGRESSFIX+HITRED+FLASHSLEW+SKYDISC+VIDFIX1+SAFE2+VIDFIX3+HITONLY+CRASHFIX+HITGREEN+HITSTOCK+AUDITREVERT+GLOWALIGN+HITADD+HITHEALTH+HITGB+HITKILL+HITCENSUS+HITCENSUS2+HITALL+HITFBKILL+FLASHGATE+COMPAREPROBE2+FLASHCINE+ONLINESINGLE+ZOMCENSUS+ZOMSETTLED+STREAKSKIP2+ZOMTRANS+ZOMCOLOUR+RUNLATCH2+STREAK4+CORONATEST+LAYOUTEXPORT+GLOWDOWN+STRINGTAN+AIMSPEC+AIMRED+LAGFIX+STRINGSHIFT+SHARE1";
}

// bloomdiag (O): MIP3-content dump. Once per second, at end of frame,
// read BLOOM_MIP3 (pre-remap, never overwritten after the convolution),
// BLOOM_MIP3_PING and BLOOM_MIP3_PONG and log mean RGB + max per RT.
// PING mean ~= MIP3 mean (bright) -> the remap passes the scene
// on-device (expected; confirms the wash mechanism). PING mean ~= 0 ->
// the remap thresholds on-device, contradicting the shader math ->
// next suspect is the Metal translator's LOG/EXP/_sat handling or the
// constant routing. The PING/MIP3 ratio measures the true remap+blur
// gain, which sets the fix's gain factor for the next round (the
// downsample-chain gain is the one number not pinned from code alone:
// 0.53x vs ~0.125x, both consistent with the wash).
// The RTs are D3DFMT_A16B16G16R16 (UNORM16, 8 B/px -> RGBA16Unorm, so
// each pixel is uint16_t[4] = {R,G,B,A}); no half-float conversion is
// needed. The readback uses Metal_GetRenderTargetData (the proven path:
// blit into a staging texture, commit+wait, copy into the dest
// surface's persistent readbackBits) and LockRect to read it. The dest
// is a single persistent 1x1 container surface — GetRenderTargetData
// sizes readbackBits from the SOURCE, so the dest's own size/format
// are never used, and no GPU texture is allocated for it. Each
// readback does a GPU sync (waitUntilCompleted), so this costs a brief
// hitch once per second; it is a diagnostic, not a shipping path.
static IDirect3DSurface9 *Metal_BloomDiagDestSurface(MetalDeviceState *state)
{
    static IDirect3DSurface9 *s_dest = nullptr;
    if (s_dest)
        return s_dest;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return nullptr;
    native->format = D3DFMT_A16B16G16R16;
    native->width = 1;
    native->height = 1;
    native->isDepth = false;
    native->device = state ? state->device : nil;
    native->usage = 0;
    // No GPU texture: the dest is a readback container only.
    if (Metal_Wrap(native, &s_dest) != S_OK)
    {
        // BOUNDFIX sweep: Wrap already deleted native on failure.
        s_dest = nullptr;
        return nullptr;
    }
    return s_dest;
}

// Reads one bloom RT and returns mean RGB (0-1) + max (0-1) + size.
// Returns false when the RT has no surface or the readback fails.
// Phase 2: failReason names the failure (NULL_TEX / UNSUPPORTED_FMT /
// BLIT_FAIL / LOCK_FAIL / ...) so a FAIL line can never again be
// misread as "black content" — RESOLVED_SCENE FAIL means its format
// is not A16, not that the scene is black. Nullable; set to "none"
// on success.
static bool Metal_BloomDiagReadRT(MetalDeviceState *state, int rtId,
                                  float &meanR, float &meanG, float &meanB, float &maxV,
                                  unsigned &w, unsigned &h,
                                  const char **failReason,
                                  // BLOOMPROBE: nullable alpha/quadrant outs
                                  float *alphaMean = nullptr,
                                  float *alphaMax = nullptr,
                                  float *quadMax = nullptr, // [TL,TR,BL,BR]
                                  // GLOWCENT: [centX, centY, bboxMaxX, bboxMaxY,
                                  // centTX, centTY] normalized 0-1; centroid
                                  // luma-weighted, bbox = max x/y with
                                  // luma > 0.02, centT = centroid of only
                                  // luma > 0.02 pixels (separates remap
                                  // thresholding from geometry shift).
                                  float *centBBox = nullptr,
                                  // GLOWAPPLY2: D3D format out + optional
                                  // 128x64 normalized luma grid (block
                                  // means) for RESOLVED-vs-SCENE diff
                                  // centroid (glow-only pixels).
                                  unsigned *fmtOut = nullptr,
                                  float *lumaGrid = nullptr,
                                  bool centSweep = false, // GLOWSWEEP: centBBox[6..13]
                                  float *whiteFrac = nullptr, // FIXALL presented
                                  float *seamCols = nullptr, // VIDFIX3 [seam512,seam1024,ctrl512,ctrl1024]
                                  float *redRows254 = nullptr) // red254 [16 mean red-excess bands, 16 hot-frac bands]
{
    meanR = meanG = meanB = maxV = 0.0f;
    if (whiteFrac) *whiteFrac = 0.0f;
    if (seamCols) seamCols[0] = seamCols[1] = seamCols[2] = seamCols[3] = -1.0f;
    if (redRows254) for (int i254 = 0; i254 < 32; ++i254) redRows254[i254] = 0.0f;
    if (alphaMean) *alphaMean = 0.0f;
    if (alphaMax) *alphaMax = 0.0f;
    if (quadMax) quadMax[0] = quadMax[1] = quadMax[2] = quadMax[3] = 0.0f;
    if (centBBox) centBBox[0] = centBBox[1] = centBBox[2] = centBBox[3] = centBBox[4] = centBBox[5] = 0.0f;
    w = h = 0;
    if (failReason)
        *failReason = "none";
    if (rtId < 0 || rtId >= R_RENDERTARGET_COUNT) {
        if (failReason) *failReason = "BAD_RTID";
        return false;
    }
    IDirect3DSurface9 *rtSurf = gfxRenderTargets[rtId].surface.color;
    if (!rtSurf) {
        if (failReason) *failReason = "NULL_SURFACE";
        return false;
    }
    MetalSurface *srcSurf = Metal_Unwrap<MetalSurface>(rtSurf);
    // FIXALL SCENE readback: SCENE surface is backbuffer placeholder
    // (tex nil by design, drawable nil after Present). Retained
    // swapchain tex is the presented frame; read via temp surface so
    // placeholder tex stays nil (next frame never renders into it).
    if (srcSurf && !srcSurf->tex && rtId == R_RENDERTARGET_SCENE
        && s_swapChain && s_swapChain->backbuffer.tex) {
        static MetalSurface *s_sceneTemp = nullptr;
        static IDirect3DSurface9 *s_sceneTempWrap = nullptr;
        if (!s_sceneTemp) {
            s_sceneTemp = new(std::nothrow) MetalSurface;
            if (s_sceneTemp && Metal_Wrap(s_sceneTemp, &s_sceneTempWrap) != S_OK) {
                s_sceneTemp = nullptr; s_sceneTempWrap = nullptr;
            }
        }
        if (s_sceneTemp && s_sceneTempWrap) {
            s_sceneTemp->tex = s_swapChain->backbuffer.tex;
            s_sceneTemp->format = state ? state->backBufferFormat : D3DFMT_A8R8G8B8;
            s_sceneTemp->width = (unsigned)s_sceneTemp->tex.width;
            s_sceneTemp->height = (unsigned)s_sceneTemp->tex.height;
            s_sceneTemp->isDepth = false;
            s_sceneTemp->device = state ? state->device : nil;
            srcSurf = s_sceneTemp; rtSurf = s_sceneTempWrap;
        }
    }
    if (!srcSurf || !srcSurf->tex) {
        if (failReason) *failReason = (rtId == R_RENDERTARGET_SCENE) ? "NULL_TEX_NO_PRESENTED" : "NULL_TEX";
        return false;
    }
    // GLOWAPPLY2: tex dims win — SCENE's surface is the backbuffer
    // placeholder (1624x750 fields, drawable-sized tex); reading the
    // field dims would crop the presented image top-left.
    w = srcSurf->tex ? (unsigned)srcSurf->tex.width : srcSurf->width;
    h = srcSurf->tex ? (unsigned)srcSurf->tex.height : srcSurf->height;
    if (fmtOut) *fmtOut = (unsigned)srcSurf->format;
    if (w == 0 || h == 0) {
        if (failReason) *failReason = "ZERO_SIZE";
        return false;
    }
    // GLOWAPPLY2: RESOLVED/SCENE are 8-bit (backbuffer format), not
    // A16 — the A16-only gate made glowapply blind (logs-2207
    // UNSUPPORTED_FMT). GetRenderTargetData is format-agnostic
    // (staging copy in source format); decode by kind here.
    // 0=A16 unorm RGBA16, 1=A16F half RGBA16F, 2=BGRA8, 3=RGBA8
    // (byte orders per Metal_PixelFormatForD3D).
    int fmtKind = -1;
    switch (srcSurf->format) {
    case D3DFMT_A16B16G16R16:  fmtKind = 0; break;
    case D3DFMT_A16B16G16R16F: fmtKind = 1; break;
    case D3DFMT_A8R8G8B8:
    case D3DFMT_X8R8G8B8:      fmtKind = 2; break;
    case D3DFMT_A8B8G8R8:
    case D3DFMT_X8B8G8R8:      fmtKind = 3; break;
    default: break;
    }
    if (fmtKind < 0) {
        if (failReason) *failReason = "UNSUPPORTED_FMT";
        return false;
    }
    IDirect3DSurface9 *destSurf = Metal_BloomDiagDestSurface(state);
    if (!destSurf) {
        if (failReason) *failReason = "NO_DEST";
        return false;
    }
    if (Metal_GetRenderTargetData(state, rtSurf, destSurf) != D3D_OK) {
        if (failReason) *failReason = "BLIT_FAIL";
        return false;
    }
    D3DLOCKED_RECT locked = {};
    if (destSurf->LockRect(&locked, nullptr, 0) != D3D_OK) {
        if (failReason) *failReason = "LOCK_FAIL";
        return false;
    }
    const unsigned char *bits = (const unsigned char *)locked.pBits;
    const unsigned pitch = (unsigned)locked.Pitch;
    double sumR = 0.0, sumG = 0.0, sumB = 0.0, maxD = 0.0;
    double sumA = 0.0, maxA = 0.0, quadD[4] = {0.0, 0.0, 0.0, 0.0}; // BLOOMPROBE
    double centW = 0.0, centX = 0.0, centY = 0.0; // GLOWCENT
    double centTW = 0.0, centTX = 0.0, centTY = 0.0; // GLOWCENT2
    double swW[4]={0,0,0,0}, swX[4]={0,0,0,0}, swY[4]={0,0,0,0}; // GLOWSWEEP thr .005/.01/.04/.08
    unsigned bboxX = 0, bboxY = 0;
    // ENCODE192: stride-sample large targets (SCENE 1624x750 =
    // 1.22M px full CPU scan per readback, during firefights).
    // Means/whiteFrac are coarse thresholds; max becomes sampled
    // max. Seam bands and the luma grid keep the exact full scan.
    const unsigned scanStep =
        ((uint64_t)w * h > 600000 && !seamCols && !lumaGrid) ? 2u : 1u;
    double count = 0.0;
    // VIDFIX3 seam bands: luma sums in 32px bands either side of
    // x=512 / x=1024 (seam) and x=384 / x=896 (controls).
    double seamSum[8] = {0,0,0,0,0,0,0,0}; unsigned seamN[8] = {0,0,0,0,0,0,0,0};
    // red254: 16 horizontal bands, signed red excess r-max(g,b) mean
    // + hot frac (excess>0.2). A thin red string raises its band's
    // hot frac (~2/47 rows) even when the mean is diluted.
    double redBandSum[16] = {}; double redBandN[16] = {}; double redBandHot[16] = {};
    if (lumaGrid) memset(lumaGrid, 0, 128 * 64 * sizeof(float));
    auto halfToFloat = [](unsigned short v) -> double {
        unsigned sign = (v >> 15) & 1, exp = (v >> 10) & 0x1F, frac = v & 0x3FF;
        double f = exp == 0 ? (frac / 1024.0) * 0.00006103515625
                 : exp == 31 ? (frac ? 0.0 : 65504.0)
                 : (1.0 + frac / 1024.0) * exp2((double)((int)exp - 15));
        return sign ? -f : f;
    };
    for (unsigned y = 0; y < h; y += scanStep)
    {
        const unsigned char *rowB = bits + (size_t)y * pitch;
        for (unsigned x = 0; x < w; x += scanStep)
        {
            count += 1.0;
            double r, g, b, a;
            if (fmtKind <= 1) {
                const unsigned short *px = (const unsigned short *)rowB + (size_t)x * 4;
                if (fmtKind == 0) {
                    r = px[0] / 65535.0; g = px[1] / 65535.0;
                    b = px[2] / 65535.0; a = px[3] / 65535.0;
                } else {
                    r = halfToFloat(px[0]); g = halfToFloat(px[1]);
                    b = halfToFloat(px[2]); a = halfToFloat(px[3]);
                }
            } else {
                const unsigned char *px = rowB + (size_t)x * 4;
                if (fmtKind == 2) { b = px[0] / 255.0; g = px[1] / 255.0; r = px[2] / 255.0; }
                else              { r = px[0] / 255.0; g = px[1] / 255.0; b = px[2] / 255.0; }
                a = px[3] / 255.0;
            }
            if (lumaGrid) {
                unsigned gx = (unsigned)((uint64_t)x * 128 / w), gy = (unsigned)((uint64_t)y * 64 / h);
                lumaGrid[gy * 128 + gx] += (float)(0.299 * r + 0.587 * g + 0.114 * b);
            }
            sumR += r; sumG += g; sumB += b; sumA += a;
            if (redRows254) {
                unsigned band254 = (unsigned)((uint64_t)y * 16 / h);
                if (band254 > 15) band254 = 15;
                double excess254 = r - (g > b ? g : b);
                redBandSum[band254] += excess254;
                redBandN[band254] += 1.0;
                if (excess254 > 0.2) redBandHot[band254] += 1.0;
            }
            if (seamCols) {
                const double lumaS = 0.299 * r + 0.587 * g + 0.114 * b;
                const int edges[4] = {512, 1024, 384, 896};
                for (int ei = 0; ei < 4; ++ei) {
                    if ((int)x >= edges[ei] - 32 && (int)x < edges[ei]) { seamSum[ei*2] += lumaS; ++seamN[ei*2]; }
                    else if ((int)x >= edges[ei] && (int)x < edges[ei] + 32) { seamSum[ei*2+1] += lumaS; ++seamN[ei*2+1]; }
                }
            }
            if (whiteFrac && r > 0.9 && g > 0.9 && b > 0.9) *whiteFrac += 1.0f;
            if (r > maxD) maxD = r;
            if (g > maxD) maxD = g;
            if (b > maxD) maxD = b;
            if (a > maxA) maxA = a;
            const unsigned quad = (y >= h / 2 ? 2u : 0u) + (x >= w / 2 ? 1u : 0u);
            const double pxMax = r > g ? (r > b ? r : b) : (g > b ? g : b);
            if (pxMax > quadD[quad]) quadD[quad] = pxMax;
            if (centBBox) { // GLOWCENT
                const double luma = 0.299 * r + 0.587 * g + 0.114 * b;
                centW += luma;
                centX += luma * (x + 0.5);
                centY += luma * (y + 0.5);
                if (centSweep) { const double th[4]={0.005,0.01,0.04,0.08};
                    for (int ti=0;ti<4;++ti) if (luma>th[ti]){swW[ti]+=luma;swX[ti]+=luma*(x+0.5);swY[ti]+=luma*(y+0.5);} }
                if (luma > 0.02) {
                    if (x > bboxX) bboxX = x;
                    if (y > bboxY) bboxY = y;
                    centTW += luma;
                    centTX += luma * (x + 0.5);
                    centTY += luma * (y + 0.5);
                }
            }
        }
    }
    destSurf->UnlockRect();
    if (seamCols) {
        auto bandDiff = [&](int ei) -> float {
            if (!seamN[ei*2] || !seamN[ei*2+1]) return -1.0f;
            double d = seamSum[ei*2] / seamN[ei*2] - seamSum[ei*2+1] / seamN[ei*2+1];
            return (float)(d < 0 ? -d : d);
        };
        seamCols[0] = bandDiff(0); seamCols[1] = bandDiff(1);
        seamCols[2] = bandDiff(2); seamCols[3] = bandDiff(3);
    }
    if (redRows254) for (int i254 = 0; i254 < 16; ++i254) {
        redRows254[i254] = redBandN[i254] ? (float)(redBandSum[i254] / redBandN[i254]) : 0.0f;
        redRows254[16 + i254] = redBandN[i254] ? (float)(redBandHot[i254] / redBandN[i254]) : 0.0f;
    }
    if (whiteFrac) *whiteFrac = (float)(*whiteFrac / count);
    meanR = (float)(sumR / count);
    meanG = (float)(sumG / count);
    meanB = (float)(sumB / count);
    maxV = (float)maxD;
    if (alphaMean) *alphaMean = (float)(sumA / count);
    if (alphaMax) *alphaMax = (float)maxA;
    if (quadMax)
        for (unsigned i = 0; i < 4; ++i) quadMax[i] = (float)quadD[i];
    if (centBBox && centW > 0.0) { // GLOWCENT
        centBBox[0] = (float)(centX / centW / w);
        centBBox[1] = (float)(centY / centW / h);
        centBBox[2] = (float)((bboxX + 1) / (double)w);
        centBBox[3] = (float)((bboxY + 1) / (double)h);
        if (centTW > 0.0) {
            centBBox[4] = (float)(centTX / centTW / w);
            centBBox[5] = (float)(centTY / centTW / h);
        }
        if (centSweep) for (int ti=0;ti<4;++ti) if (swW[ti]>0.0) {
            centBBox[6+ti*2]=(float)(swX[ti]/swW[ti]/w);
            centBBox[7+ti*2]=(float)(swY[ti]/swW[ti]/h);
        }
    }
    if (lumaGrid) { // block sums -> block means (approx edge blocks)
        double per = count / (128.0 * 64.0);
        if (per > 0) for (int i = 0; i < 128 * 64; ++i) lumaGrid[i] = (float)(lumaGrid[i] / per);
    }
    return true;
}

// READBACK2: shared format kind for the probe readers below, same set
// Metal_BloomDiagReadRT decodes since GLOWAPPLY2 (0=A16 unorm,
// 1=A16F half, 2=BGRA8 A8/X8R8G8B8, 3=RGBA8 A8/X8B8G8R8; -1 =
// unsupported). Metal_LineProbe / Metal_ViewProbeMeanRT /
// Metal_ProbeMeanMaxRT each gated on A16+A8R8G8B8 only, so an X8 or
// ABGR or A16F target read as UNREADABLE/FAIL while bloomsum read the
// same RT fine — same blindness class, narrower gate. Log-only.
static int Metal_ProbeFmtKind(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_A16B16G16R16:  return 0;
    case D3DFMT_A16B16G16R16F: return 1;
    case D3DFMT_A8R8G8B8:
    case D3DFMT_X8R8G8B8:      return 2;
    case D3DFMT_A8B8G8R8:
    case D3DFMT_X8B8G8R8:      return 3;
    default:                   return -1;
    }
}

static double Metal_ProbeHalfToFloat(unsigned short v)
{
    unsigned sign = (v >> 15) & 1, exp = (v >> 10) & 0x1F, frac = v & 0x3FF;
    double f = exp == 0 ? (frac / 1024.0) * 0.00006103515625
             : exp == 31 ? (frac ? 0.0 : 65504.0)
             : (1.0 + frac / 1024.0) * exp2((double)((int)exp - 15));
    return sign ? -f : f;
}

// Decode one probe pixel (kind from Metal_ProbeFmtKind) to RGB 0-1.
static void Metal_ProbeDecodeRGB(int kind, const unsigned char *bits,
                                 unsigned pitch, unsigned x, unsigned y,
                                 double &r, double &g, double &b)
{
    if (kind <= 1) {
        const unsigned short *row = (const unsigned short *)(bits + (size_t)y * pitch);
        const unsigned short *px = row + (size_t)x * 4;
        if (kind == 0) {
            r = px[0] / 65535.0; g = px[1] / 65535.0; b = px[2] / 65535.0;
        } else {
            r = Metal_ProbeHalfToFloat(px[0]);
            g = Metal_ProbeHalfToFloat(px[1]);
            b = Metal_ProbeHalfToFloat(px[2]);
        }
    } else {
        const unsigned char *px = bits + (size_t)y * pitch + (size_t)x * 4;
        if (kind == 2) { b = px[0] / 255.0; g = px[1] / 255.0; r = px[2] / 255.0; }
        else           { r = px[0] / 255.0; g = px[1] / 255.0; b = px[2] / 255.0; }
    }
}

// Build Q (lineprobe, L12): read the SCENE (frame-buffer) RT's last row +
// last column and the ADJACENT row/col (h-2 / w-2) controls, as luma, and
// log the verdict. The edge that is stale lives in the composited source
// RT (lineprobe reads RESOLVED_SCENE on fallback; the drawable itself is
// framebufferOnly=NO since the 6h round, but the probe keeps reading the
// composited source RT). Runs 1/sec (every 30 frames, alongside bloomdiag) in
// Metal_EndFrameBookkeeping. verdict=CLEAN with lastRow/lastCol ~=
// ctrlRowH2/ctrlColW2 proves the line is gone; verdict=LINE proves it is
// not. (Build N reference: last-row luma 79.7 vs row-3 18.5; last-col
// 54.8 vs col-3 8.9.) 6h round: controls moved from row/col 3 to the
// adjacent row/col — a 1px edge defect cannot be distinguished from a
// scene brightness gradient 3px away. usedResolved reports the RT
// actually read (SCENE, or RESOLVED_SCENE on fallback) — never hardcoded.
static bool Metal_LineProbe(MetalDeviceState *state, unsigned frame,
                            float &lastRowMean, float &lastRowMax,
                            float &lastColMean, float &lastColMax,
                            float &ctrlRowH2, float &ctrlColW2,
                            unsigned &w, unsigned &h,
                            bool &usedResolved)
{
    lastRowMean = lastRowMax = lastColMean = lastColMax = 0.0f;
    ctrlRowH2 = ctrlColW2 = 0.0f;
    w = h = 0;
    usedResolved = false;
    // Build U: the SCENE RT could not be read in any build Q/R/S test
    // (lineprobe logged 0 times) while bloomdiag read the bloom RTs
    // fine. The SCENE RT's format is not A8/A16, or its texture is
    // null at probe time. Fall back to the RESOLVED_SCENE RT (the same
    // composited frame, resolved) when SCENE cannot be read, and log
    // the SCENE RT's format/width/height once per second on failure so
    // the next log names the exact reason instead of failing silently.
    IDirect3DSurface9 *rtSurf = gfxRenderTargets[R_RENDERTARGET_SCENE].surface.color;
    MetalSurface *srcSurf = rtSurf ? Metal_Unwrap<MetalSurface>(rtSurf) : nullptr;
    // READBACK2: tex dims win (GLOWAPPLY2: SCENE field dims crop the
    // drawable-sized tex) and the format gate is the shared probe set.
    bool sceneUsable = rtSurf && srcSurf && srcSurf->tex
        && srcSurf->tex.width >= 8 && srcSurf->tex.height >= 8
        && Metal_ProbeFmtKind(srcSurf->format) >= 0;
    if (!sceneUsable)
    {
        static double s_lineprobeFailLastSec = 0.0;
        double nowSec = CFAbsoluteTimeGetCurrent();
        if (nowSec - s_lineprobeFailLastSec >= 1.0)
        {
            s_lineprobeFailLastSec = nowSec;
            Metal_Log("lineprobe: SCENE unreadable fmt=%u %ux%u tex=%d -> trying RESOLVED_SCENE",
                      srcSurf ? (unsigned)srcSurf->format : 0u,
                      srcSurf ? srcSurf->width : 0u,
                      srcSurf ? srcSurf->height : 0u,
                      (srcSurf && srcSurf->tex) ? 1 : 0);
        }
        rtSurf = gfxRenderTargets[R_RENDERTARGET_RESOLVED_SCENE].surface.color;
        srcSurf = rtSurf ? Metal_Unwrap<MetalSurface>(rtSurf) : nullptr;
        if (!rtSurf || !srcSurf || !srcSurf->tex)
            return false;
        if (srcSurf->tex.width < 8 || srcSurf->tex.height < 8)
            return false;
        if (Metal_ProbeFmtKind(srcSurf->format) < 0)
            return false;
        usedResolved = true;
    }
    w = (unsigned)srcSurf->tex.width;
    h = (unsigned)srcSurf->tex.height;
    // Dest surface per format kind (created once, cached).
    static IDirect3DSurface9 *s_destByKind[4] = {};
    IDirect3DSurface9 *destSurf = nullptr;
    int fmtKind = Metal_ProbeFmtKind(srcSurf->format);
    if (fmtKind < 0)
        return false;
    IDirect3DSurface9 **slot = &s_destByKind[fmtKind];
    if (!*slot) {
        MetalSurface *native = new(std::nothrow) MetalSurface;
        if (!native)
            return false;
        native->format = srcSurf->format;
        native->width = 1;
        native->height = 1;
        native->isDepth = false;
        native->device = state ? state->device : nil;
        native->usage = 0;
        if (Metal_Wrap(native, slot) != S_OK) {
            // BOUNDFIX sweep: Wrap already deleted native on failure.
            *slot = nullptr;
            return false;
        }
    }
    destSurf = *slot;
    if (Metal_GetRenderTargetData(state, rtSurf, destSurf) != D3D_OK)
        return false;
    D3DLOCKED_RECT locked = {};
    if (destSurf->LockRect(&locked, nullptr, 0) != D3D_OK)
        return false;
    const unsigned char *bits = (const unsigned char *)locked.pBits;
    const unsigned pitch = (unsigned)locked.Pitch;
    // Luma of a pixel at (x,y), decoded by format kind (READBACK2).
    auto lumaAt = [&](unsigned x, unsigned y) -> double {
        double r, g, b;
        Metal_ProbeDecodeRGB(fmtKind, bits, pitch, x, y, r, g, b);
        return 0.299 * r + 0.587 * g + 0.114 * b;
    };
    // Controls are the ADJACENT row/col (h-2 / w-2), not row/col 3: a 1px
    // edge defect is invisible against a row 3px away when the scene has
    // a brightness gradient. Adjacent controls distinguish "the edge
    // differs from its immediate neighbour" from "the scene is bright".
    double sumRow = 0.0, maxRow = 0.0, sumCol = 0.0, maxCol = 0.0;
    double sumRH2 = 0.0, sumCW2 = 0.0;
    const unsigned lastY = h - 1, lastX = w - 1;
    for (unsigned x = 0; x < w; ++x) {
        double v = lumaAt(x, lastY);
        sumRow += v;
        if (v > maxRow) maxRow = v;
        sumRH2 += lumaAt(x, h - 2);
    }
    for (unsigned y = 0; y < h; ++y) {
        double v = lumaAt(lastX, y);
        sumCol += v;
        if (v > maxCol) maxCol = v;
        sumCW2 += lumaAt(w - 2, y);
    }
    destSurf->UnlockRect();
    lastRowMean = (float)(sumRow / w);
    lastRowMax = (float)maxRow;
    lastColMean = (float)(sumCol / h);
    lastColMax = (float)maxCol;
    ctrlRowH2 = (float)(sumRH2 / w);
    ctrlColW2 = (float)(sumCW2 / h);
    (void)frame;
    return true;
}

// viewprobe (6h round): mean RGB over the full interior of one RT, same
// readback idiom as the lineprobe (GetRenderTargetData into a cached 1x1
// dest surface of matching format, then LockRect). Returns false when the
// RT has no surface, no texture, an unsupported format, or the readback
// fails. Only A8R8G8B8 and A16B16G16R16 are supported (the bloom RTs are
// A16; SCENE / RESOLVED_SCENE / MISSILE_CAM are A8 or A16).
static bool Metal_ViewProbeMeanRT(MetalDeviceState *state, int rtId,
                                  float &meanR, float &meanG, float &meanB,
                                  unsigned &w, unsigned &h)
{
    meanR = meanG = meanB = 0.0f;
    w = h = 0;
    if (rtId < 0 || rtId >= R_RENDERTARGET_COUNT)
        return false;
    IDirect3DSurface9 *rtSurf = gfxRenderTargets[rtId].surface.color;
    if (!rtSurf)
        return false;
    MetalSurface *srcSurf = Metal_Unwrap<MetalSurface>(rtSurf);
    if (!srcSurf || !srcSurf->tex)
        return false;
    w = (unsigned)srcSurf->tex.width;   // READBACK2: tex dims win
    h = (unsigned)srcSurf->tex.height;
    if (w == 0 || h == 0)
        return false;
    int fmtKind = Metal_ProbeFmtKind(srcSurf->format);
    if (fmtKind < 0)
        return false;
    // Dest surface per format kind (created once, cached).
    // Separate statics from the lineprobe's — same pattern, own slots.
    static IDirect3DSurface9 *s_vpDestByKind[4] = {};
    IDirect3DSurface9 **slot = &s_vpDestByKind[fmtKind];
    if (!*slot) {
        MetalSurface *native = new(std::nothrow) MetalSurface;
        if (!native)
            return false;
        native->format = srcSurf->format;
        native->width = 1;
        native->height = 1;
        native->isDepth = false;
        native->device = state ? state->device : nil;
        native->usage = 0;
        if (Metal_Wrap(native, slot) != S_OK) {
            // BOUNDFIX sweep: Wrap already deleted native on failure.
            *slot = nullptr;
            return false;
        }
    }
    IDirect3DSurface9 *destSurf = *slot;
    if (Metal_GetRenderTargetData(state, rtSurf, destSurf) != D3D_OK)
        return false;
    D3DLOCKED_RECT locked = {};
    if (destSurf->LockRect(&locked, nullptr, 0) != D3D_OK)
        return false;
    const unsigned char *bits = (const unsigned char *)locked.pBits;
    const unsigned pitch = (unsigned)locked.Pitch;
    double sumR = 0.0, sumG = 0.0, sumB = 0.0;
    const double count = (double)w * (double)h;
    for (unsigned y = 0; y < h; ++y) {
        for (unsigned x = 0; x < w; ++x) {
            double r, g, b;
            Metal_ProbeDecodeRGB(fmtKind, bits, pitch, x, y, r, g, b);
            sumR += r; sumG += g; sumB += b;
        }
    }
    destSurf->UnlockRect();
    meanR = (float)(sumR / count);
    meanG = (float)(sumG / count);
    meanB = (float)(sumB / count);
    return true;
}

// PROBES1 P3 (shocksum): mean RGB + max luma over the full interior
// of one RT. Same readback idiom as Metal_ViewProbeMeanRT above
// (GetRenderTargetData into a cached 1x1 dest surface of matching
// format, then LockRect) with its OWN dest statics, plus max luma
// (Metal_LineProbe weights). Returns false on any failure; outputs
// are zeroed first, so ok=0 can never pose as a black RT. Only
// A8R8G8B8 and A16B16G16R16 are supported.
static bool Metal_ProbeMeanMaxRT(MetalDeviceState *state, int rtId,
                                 float &meanR, float &meanG, float &meanB,
                                 float &maxLuma,
                                 unsigned &w, unsigned &h)
{
    meanR = meanG = meanB = 0.0f;
    maxLuma = 0.0f;
    w = h = 0;
    if (rtId < 0 || rtId >= R_RENDERTARGET_COUNT)
        return false;
    IDirect3DSurface9 *rtSurf = gfxRenderTargets[rtId].surface.color;
    if (!rtSurf)
        return false;
    MetalSurface *srcSurf = Metal_Unwrap<MetalSurface>(rtSurf);
    if (!srcSurf || !srcSurf->tex)
        return false;
    w = (unsigned)srcSurf->tex.width;   // READBACK2: tex dims win
    h = (unsigned)srcSurf->tex.height;
    if (w == 0 || h == 0)
        return false;
    int fmtKind = Metal_ProbeFmtKind(srcSurf->format);
    if (fmtKind < 0)
        return false;
    static IDirect3DSurface9 *s_pmDestByKind[4] = {};
    IDirect3DSurface9 **slot = &s_pmDestByKind[fmtKind];
    if (!*slot) {
        MetalSurface *native = new(std::nothrow) MetalSurface;
        if (!native)
            return false;
        native->format = srcSurf->format;
        native->width = 1;
        native->height = 1;
        native->isDepth = false;
        native->device = state ? state->device : nil;
        native->usage = 0;
        if (Metal_Wrap(native, slot) != S_OK) {
            // BOUNDFIX sweep: Wrap already deleted native on failure.
            *slot = nullptr;
            return false;
        }
    }
    IDirect3DSurface9 *destSurf = *slot;
    if (Metal_GetRenderTargetData(state, rtSurf, destSurf) != D3D_OK)
        return false;
    D3DLOCKED_RECT locked = {};
    if (destSurf->LockRect(&locked, nullptr, 0) != D3D_OK)
        return false;
    const unsigned char *bits = (const unsigned char *)locked.pBits;
    const unsigned pitch = (unsigned)locked.Pitch;
    double sumR = 0.0, sumG = 0.0, sumB = 0.0, maxL = 0.0;
    const double count = (double)w * (double)h;
    for (unsigned y = 0; y < h; ++y) {
        for (unsigned x = 0; x < w; ++x) {
            double r, g, b;
            Metal_ProbeDecodeRGB(fmtKind, bits, pitch, x, y, r, g, b);
            sumR += r; sumG += g; sumB += b;
            double luma = 0.299 * r + 0.587 * g + 0.114 * b;
            if (luma > maxL)
                maxL = luma;
        }
    }
    destSurf->UnlockRect();
    meanR = (float)(sumR / count);
    meanG = (float)(sumG / count);
    meanB = (float)(sumB / count);
    maxLuma = (float)maxL;
    return true;
}

void Metal_EndFrameBookkeeping(MetalDeviceState *state)
{
    s_constRingSlot = (s_constRingSlot + 1) % kConstRingSlots;
    s_constRingCursor[s_constRingSlot] = 0;
    ++s_constEpoch; // invalidates all ring offsets from the old slot
    s_vsOffsetValid = false;
    s_psOffsetValid = false;
    s_uniformsOffsetValid = false;
    ++s_frameIndex;
    // ZOMTRANS: presented SCENE readback while zombie-menu transition
    // active (flag from ui_shared), throttled 100ms, log-only globals.
    // Guard: >15s continuous active (stale flag after leaving menu)
    // pauses readback until flag toggles off/on; presAge stays honest.
    {
        static int s_zomLastMs = 0, s_zomActiveSinceMs = 0;
        if (!g_iosZomtransActive) s_zomActiveSinceMs = 0;
        else {
        const int zomNow = (int)Sys_Milliseconds();
        if (!s_zomActiveSinceMs) s_zomActiveSinceMs = zomNow;
        if (zomNow - s_zomActiveSinceMs < 15000 && zomNow - s_zomLastMs >= 100) {
            s_zomLastMs = zomNow;
            float zr = 0, zg = 0, zb = 0, zmax = 0; unsigned zw = 0, zh = 0;
            const char *zwhy = "none";
            const bool zok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE,
                                                   zr, zg, zb, zmax, zw, zh, &zwhy);
            g_iosZomtransPresOk = zok ? 1 : 0;
            if (zok) { g_iosZomtransPresR = zr; g_iosZomtransPresG = zg; g_iosZomtransPresB = zb; }
            g_iosZomtransPresMs = zomNow;
        }
        }
    }
    if (s_frameIndex % 60 == 0) {
        Metal_Log("frame %u: draws=%u skipped=%u pipelines=%zu constOverflow=%u",
                  s_frameIndex, s_frameDraws, s_frameSkipped,
                  s_pipelineCache.size(), s_constOverflowCount);
        // Draw-submission diagnostic: dip/dp/dup = D3D9 draw CALLS
        // reaching the backend; cmdBufs = command buffers committed at
        // Present; bb/off = encoded draws by render target (offscreen
        // RT format WxH is the last offscreen target seen).
        Metal_Log("drawdiag %u: dip=%u dp=%u dup=%u encoded=%u skipped=%u cmdBufs=%u bb=%u off=%u offRT=fmt%u %ux%u",
                  s_frameIndex, s_frameDipCalls, s_frameDrawPrimCalls, s_frameDrawPrimUpCalls,
                  s_frameDraws, s_frameSkipped, s_frameCmdBufsCommitted,
                  s_frameDrawsBackbuffer, s_frameDrawsOffscreen,
                  s_lastOffscreenFmt, s_lastOffscreenW, s_lastOffscreenH);
        // scopelog (M): Metal-side viewport/backbuffer state — the
        // discriminator for the round-start bottom line (and the
        // background/foreground drawable-size problem). Every 60
        // frames (~2s at 30fps); the engine scopelog is per-second,
        // correlated by the kisakblack timestamp. viewport = the
        // D3D9 viewport the engine set; bb = the drawable-backed
        // backbuffer surface; layer = the CAMetalLayer drawableSize
        // and contentsScale (the two writers disagree on this build
        // — 812x375 vs 1624x750 — so both are logged); halfPixel =
        // the uniform actually written (expect 0,0 after the fix);
        // hadPass = a render pass ran this frame (drawable touched);
        // hadBBPass = a BACKBUFFER pass ran (build Q linefix3 gate);
        // pendClear = a clear is still pending (not applied);
        // scissor = the D3D9 scissor rect + enable (build Q, L11).
        {
            MetalSurface *bb = state ? Metal_BackbufferSurface(state) : nullptr;
            unsigned bbW = bb ? bb->width : 0, bbH = bb ? bb->height : 0;
            float layerW = (state && state->layer) ? (float)state->layer.drawableSize.width : 0.0f;
            float layerH = (state && state->layer) ? (float)state->layer.drawableSize.height : 0.0f;
            float layerScale = (state && state->layer) ? (float)state->layer.contentsScale : 0.0f;
            Metal_Log("scopelog: metal viewport=%ux%u set=%d bb=%ux%u cfg=%ux%u layer=%.0fx%.0f scale=%.2f halfPixel=(%.4f,%.4f) draws=%u hadPass=%d hadBBPass=%d pendClear=%d scissor=%d,%d,%dx%d",
                      state ? state->viewport.Width : 0, state ? state->viewport.Height : 0,
                      state ? (int)state->viewportSet : 0,
                      bbW, bbH,
                      state ? state->backBufferWidth : 0, state ? state->backBufferHeight : 0,
                      layerW, layerH, layerScale,
                      s_lastHalfPixelX, s_lastHalfPixelY,
                      s_frameDraws, (int)s_frameHadPass, (int)s_frameHadBackbufferPass, (int)s_pendingClearValid,
                      state ? (int)state->scissor.left : 0, state ? (int)state->scissor.top : 0,
                      state ? (int)(state->scissor.right - state->scissor.left) : 0,
                      state ? (int)(state->scissor.bottom - state->scissor.top) : 0);
        }
        // Binding diagnostic (Zombies texture round, 2026-12-09):
        // log what is actually bound to each PS sampler slot — but
        // ONLY when the lightmap binding (s12/s13/s14 fmt+size)
        // CHANGES, or the first time (log-style round: never repeat
        // an unchanged fact hundreds of times). usage is the
        // D3DUSAGE_* flags from creation (0 = static,
        // 1 = RENDERTARGET, 2 = DEPTHSTENCIL, 512 = DYNAMIC); it
        // distinguishes render targets / dynamic textures from
        // static ones. Slots 12/13/14 are the lightmaps
        // (primary, secondary R5G6B5, secondaryB G16R16); slot 0 is
        // the diffuse. Unbound slots are omitted. The sample is
        // end-of-frame, so slot 0 shows the last-bound texture (often
        // UI), while 12-14 retain the last world surface's lightmaps.
        // D3D format numbers: L8=50, A8L8=51, R5G6B5=23, G16R16=34,
        // A8R8G8B8=21, DXT1=827611204, DXT5=894720068,
        // ASTC4X4=1129599809 (MAKEFOURCC values).
        // texsum (same trigger): the decisive texture facts in ONE
        // line — s12/s13/s14 fmt+size, substitution status (OFF now —
        // all diagnostics removed, real textures bound), lightmap
        // UV range (from uvdiag, "unknown" until it fires), cumulative
        // draws. Grep "texsum" for the whole story.
        {
            unsigned lmFmt[3] = {0, 0, 0}, lmW[3] = {0, 0, 0}, lmH[3] = {0, 0, 0};
            for (unsigned k = 0; k < 3; ++k) {
                IDirect3DBaseTexture9 *handle = state ? state->boundTexture[12 + k] : nullptr;
                // BOUNDFIX defence: slot holds a ref now, but keep the
                // live-set check before unwrapping in diagnostics.
                bool live = false;
                if (handle) {
                    std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
                    live = Metal_TextureSet().count((const void *)handle) != 0;
                }
                MetalTexture *mt = live ? Metal_Unwrap<MetalTexture>(handle) : nullptr;
                if (mt) { lmFmt[k] = unsigned(mt->format); lmW[k] = mt->width; lmH[k] = mt->height; }
            }
            bool lmChanged = s_texSumFirst;
            for (unsigned k = 0; k < 3 && !lmChanged; ++k)
                lmChanged = (lmFmt[k] != s_texSumLastFmt[k] || lmW[k] != s_texSumLastW[k] || lmH[k] != s_texSumLastH[k]);
            if (lmChanged || s_texSumUvPending) {
                s_texSumFirst = false;
                s_texSumUvPending = false;
                for (unsigned k = 0; k < 3; ++k) {
                    s_texSumLastFmt[k] = lmFmt[k]; s_texSumLastW[k] = lmW[k]; s_texSumLastH[k] = lmH[k];
                }
                char bindBuf[1024];
                size_t bindLen = 0;
                bindLen += (size_t)snprintf(bindBuf + bindLen, sizeof(bindBuf) - bindLen,
                                            "binddiag %u:", s_frameIndex);
                for (unsigned i = 0; i < 16 && state; ++i) {
                    IDirect3DBaseTexture9 *handle = state->boundTexture[i];
                    bool live = false;
                    if (handle) {
                        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
                        live = Metal_TextureSet().count((const void *)handle) != 0;
                    }
                    MetalTexture *mt = live ? Metal_Unwrap<MetalTexture>(handle) : nullptr;
                    if (!mt)
                        continue;
                    bindLen += (size_t)snprintf(bindBuf + bindLen, sizeof(bindBuf) - bindLen,
                                                " s%u:fmt%u %ux%ux%u usage%u", i, unsigned(mt->format),
                                                mt->width, mt->height, mt->levels, unsigned(mt->usage));
                    // Volume depth is invisible in the WxHxlevels print
                    // (s11 is 256x256x4 but prints as 256x256x1); log it
                    // so a volume texture is recognisable in binddiag.
                    if (mt->depth > 1)
                        bindLen += (size_t)snprintf(bindBuf + bindLen, sizeof(bindBuf) - bindLen,
                                                    " d%u", mt->depth);
                    if (bindLen >= sizeof(bindBuf) - 64)
                        break;
                }
                Metal_Log("%s", bindBuf);
                // texsum: one line, all decisive texture facts.
                if (s_uvDiagReady) {
                    Metal_Log("texsum: s12=fmt%u %ux%u s13=fmt%u %ux%u s14=fmt%u %ux%u subst=%s uv=u[%.4f,%.4f] v[%.4f,%.4f] draws=%llu",
                              lmFmt[0], lmW[0], lmH[0], lmFmt[1], lmW[1], lmH[1], lmFmt[2], lmW[2], lmH[2],
                              Metal_TexSumSubst(),
                              s_uvLmuMin[0], s_uvLmuMax[0], s_uvLmuMin[1], s_uvLmuMax[1],
                              s_totalDraws);
                } else {
                    Metal_Log("texsum: s12=fmt%u %ux%u s13=fmt%u %ux%u s14=fmt%u %ux%u subst=%s uv=unknown draws=%llu",
                              lmFmt[0], lmW[0], lmH[0], lmFmt[1], lmW[1], lmH[1], lmFmt[2], lmW[2], lmH[2],
                              Metal_TexSumSubst(),
                              s_totalDraws);
                }
            }
        }
    }
    // Build 254 item173 red254 LOGGING ONLY (NEVER GUESS, no renderer
    // change; 252 logging undone): red strings quitting Campaign are
    // unproven -- streakSkipped=1 frontend, cs/postfx constants
    // identical pre/post, corona 0, bloom RTs cleared/rebuilt; only
    // delta missile/TV view draws +300, tris double, and the 900-frame
    // bloomsum missed post-quit entirely. Force a bounded red
    // row-profile (16 bands: mean red-excess per-mille + hot-frac
    // per-mille) of RESOLVED vs bloom output (PONG, the apply input)
    // vs presented SCENE every ~60 frames for the first 10s after
    // frontend (re)entry only. Strings in RESOLVED = scene/sprites;
    // only in PONG = bloom chain; only in presented = apply/present.
    {
        static bool s_red254WasFrontend = false;
        static unsigned s_red254EntryMs = 0;
        static unsigned s_red254LastFrame = 0;
        static bool s_red254VerdictDone = false;
        const char *mn254 = Dvar_GetString("mapname");
        bool fe254 = mn254 && strcmp(mn254, "frontend") == 0;
        unsigned now254 = Sys_Milliseconds();
        if (fe254 && !s_red254WasFrontend) {
            s_red254EntryMs = 0;
            s_red254LastFrame = 0;
            s_red254VerdictDone = false;
        }
        if (fe254 && s_red254EntryMs == 0 && s_frameDraws > 1000)
            s_red254EntryMs = now254;
        s_red254WasFrontend = fe254;
        if (fe254 && s_red254EntryMs != 0 && now254 - s_red254EntryMs <= 10000
            && (s_red254LastFrame == 0
                || s_frameIndex - s_red254LastFrame >= 60)) {
            s_red254LastFrame = s_frameIndex;
            struct Red254RT { int id; const char *name; };
            const Red254RT rts254[3] = {
                { R_RENDERTARGET_RESOLVED_SCENE, "RESOLVED" },
                { R_RENDERTARGET_BLOOM_MIP3_PONG, "PONG" },
                { R_RENDERTARGET_SCENE, "PRESENTED" },
            };
            for (int k254 = 0; k254 < 3; ++k254) {
                float rr254 = 0, rg254 = 0, rb254 = 0, rmax254 = 0;
                unsigned rw254 = 0, rh254 = 0;
                const char *rwhy254 = "none";
                float rows254[32] = {};
                bool rok254 = Metal_BloomDiagReadRT(
                    state, rts254[k254].id, rr254, rg254, rb254, rmax254,
                    rw254, rh254, &rwhy254, nullptr, nullptr, nullptr,
                    nullptr, nullptr, nullptr, false, nullptr, nullptr,
                    rows254);
                char bands254[256] = {}; int off254 = 0;
                char hot254[256] = {}; int hoff254 = 0;
                int maxBand254 = 0; float maxHot254 = 0.0f;
                for (int b254 = 0; b254 < 16; ++b254) {
                    off254 += snprintf(bands254 + off254,
                        sizeof(bands254) - off254, "%s%d", b254 ? "," : "",
                        (int)(rows254[b254] * 1000.0f));
                    hoff254 += snprintf(hot254 + hoff254,
                        sizeof(hot254) - hoff254, "%s%d", b254 ? "," : "",
                        (int)(rows254[16 + b254] * 1000.0f));
                    if (rows254[16 + b254] > maxHot254) {
                        maxHot254 = rows254[16 + b254]; maxBand254 = b254;
                    }
                    if (off254 > 220 || hoff254 > 220) break;
                }
                IOS_DiagNote("red254: rt=%s ok=%d why=%s %ux%u mean=(%.3f,%.3f,%.3f) max=%.3f ageMs=%u frame=%u draws=%u maxHotBand=%d maxHotPermille=%d excessPermille=[%s] hotPermille=[%s] loggingOnly=1 fix=0 build=254",
                    rts254[k254].name, rok254 ? 1 : 0, rwhy254, rw254, rh254,
                    rr254, rg254, rb254, rmax254, now254 - s_red254EntryMs,
                    s_frameIndex, s_frameDraws, maxBand254,
                    (int)(maxHot254 * 1000.0f), bands254, hot254);
            }
            if (!s_red254VerdictDone) {
                s_red254VerdictDone = true;
                IOS_Verdict(173, "red254", "ARMED",
                    "rowProfile=RESOLVED/PONG/PRESENTED bands=16 cadenceFrames=60 windowMs=10000 menuSceneDrawsGt1000=1 spriteCensus=frontend missileMatCensus=frontend loggingOnly=1 fix=0 build=254");
            }
        }
    }
    // bloomdiag (O): LAGFIX 2026-12-12: was %30 frames, ~7 RT readbacks
    // each GPU-sync waitUntilCompleted; framespike ~90ms every 60f
    // pipeBuilds=0 presentWait=0 in logs1815. Throttled %300 (~10s);
    // verdicts still emit, no quality/render change.
    if (s_frameIndex % 900 == 0) // ENCODE192: was %300, 7 GPU-sync readbacks
    {
        float m3r = 0.0f, m3g = 0.0f, m3b = 0.0f, m3max = 0.0f, pgr = 0.0f, pgg = 0.0f, pgb = 0.0f, pgmax = 0.0f,
              por = 0.0f, pog = 0.0f, pob = 0.0f, pomax = 0.0f;
        unsigned m3w = 0, m3h = 0, pgw = 0, pgh = 0, pow = 0, poh = 0;
        // Phase 2: bloomdiag + bloomdiag2 folded into ONE bloomsum:
        // line (both logs, 1/s) carrying every RT's mean/max, the
        // read-failure reason per RT (a FAIL is UNSUPPORTED_FMT, not
        // black content), the clamped bloom constants from the engine
        // (bpClamped/c128/c129 — the scopelog bloom line only has the
        // raw vision bp), and a stage verdict. Two lines/session-second
        // become one; no numbers are lost.
        const char *m3why = "none", *pgwhy = "none", *powhy = "none";
        float m3cPre[14] = {}; float m3q[4] = {0,0,0,0}; bool m3ok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_BLOOM_MIP3, m3r, m3g, m3b, m3max, m3w, m3h, &m3why, nullptr, nullptr, m3q, m3cPre, nullptr, nullptr, true);
        float pgq[4] = {0, 0, 0, 0}; // MAGENTA2 bandprobe
        float pgc[14] = {}, poc[14] = {}; // GLOWCENT
        bool pgok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_BLOOM_MIP3_PING, pgr, pgg, pgb, pgmax, pgw, pgh, &pgwhy, nullptr, nullptr, pgq, pgc, nullptr, nullptr, true);
        bool pook = Metal_BloomDiagReadRT(state, R_RENDERTARGET_BLOOM_MIP3_PONG, por, pog, pob, pomax, pow, poh, &powhy, nullptr, nullptr, nullptr, poc, nullptr, nullptr, true);
        float bpClamped[4] = {0, 0, 0, 0}, bc123 = 0, bc128 = 0, bc129 = 0;
        RB_GetBloomDiagConsts(bpClamped, &bc123, &bc128, &bc129);
        // Build V (bloomdiag2): the bloom buffer is ~0.001 (no glow) even
        // though the scene has content (lineprobe SCENE mean ~0.23). The
        // remap constants cannot be the cause — the remap input (MIP3)
        // is already ~0.007, so the downsample chain is outputting
        // ~black. Read MIP1 and MIP2 too, to pinpoint which downsample
        // stage is broken: MIP1 black = the first downsample
        // (bloomDownsampleLDR) is broken; MIP1 ok but MIP2 black = the
        // resample is broken; MIP1/MIP2 ok but MIP3 black = the
        // convolution is broken. Also read the RESOLVED_SCENE (the
        // downsample's input) — if it is black while SCENE has content,
        // the resolve is broken instead.
        float m1r = 0.0f, m1g = 0.0f, m1b = 0.0f, m1max = 0.0f,
              m2r = 0.0f, m2g = 0.0f, m2b = 0.0f, m2max = 0.0f,
              rsr = 0.0f, rsg = 0.0f, rsb = 0.0f, rsmax = 0.0f;
        unsigned m1w = 0, m1h = 0, m2w = 0, m2h = 0, rsw = 0, rsh = 0;
        const char *m1why = "none", *m2why = "none", *rswhy = "none";
        float m1aMean = 0, m1aMax = 0, m1q[4] = {0, 0, 0, 0}; // BLOOMPROBE
        float m2aMean = 0, m2aMax = 0, m2q[4] = {0, 0, 0, 0};
        float m1c[6] = {0,0,0,0,0,0}, m2c[6] = {0,0,0,0,0,0}; // GLOWCENT
        bool m1ok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_BLOOM_MIP1, m1r, m1g, m1b, m1max, m1w, m1h, &m1why, &m1aMean, &m1aMax, m1q, m1c);
        bool m2ok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_BLOOM_MIP2, m2r, m2g, m2b, m2max, m2w, m2h, &m2why, &m2aMean, &m2aMax, m2q, m2c);
        float rsc[6] = {0,0,0,0,0,0}, bac[6] = {0,0,0,0,0,0}; // GLOWAPPLY
        float bar = 0, bag = 0, bab = 0, bamax = 0; unsigned baw = 0, bah = 0;
        const char *bawhy = "none";
        // GLOWAPPLY2: BLOOM_APPLIED is NX-only (creation + renderBloom-
        // ToTexture both #ifdef KISAK_NX; iOS defines KISAK_IOS) — it
        // is always NULL here and apply writes to SCENE. Read SCENE
        // (presented drawable contents) + luma grids for the diff
        // centroid: glow-only pixels = SCENE-RESOLVED > 0.02.
        static float s_rsGrid[128 * 64], s_scGrid[128 * 64];
        unsigned rsFmt = 0, scFmt = 0;
        bool rsok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_RESOLVED_SCENE, rsr, rsg, rsb, rsmax, rsw, rsh, &rswhy, nullptr, nullptr, nullptr, rsc, &rsFmt, s_rsGrid);
        float baWhite = 0;
        bool baok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE, bar, bag, bab, bamax, baw, bah, &bawhy, nullptr, nullptr, nullptr, bac, &scFmt, s_scGrid, false, &baWhite);
        float diffCentX = 0, diffCentY = 0, diffMean = 0;
        if (rsok && baok) {
            double dw = 0, dx = 0, dy = 0, dsum = 0;
            for (int gy = 0; gy < 64; ++gy)
                for (int gx = 0; gx < 128; ++gx) {
                    double d = (double)s_scGrid[gy * 128 + gx] - s_rsGrid[gy * 128 + gx];
                    dsum += d;
                    if (d > 0.02) { dw += d; dx += d * (gx + 0.5) / 128.0; dy += d * (gy + 0.5) / 64.0; }
                }
            diffMean = (float)(dsum / (128.0 * 64.0));
            if (dw > 0) { diffCentX = (float)(dx / dw); diffCentY = (float)(dy / dw); }
        }
        // Phase 2 (bloomsum): one line joining all six RT reads +
        // the clamped constants + the stage verdict. A stage counts
        // as black only when its read SUCCEEDED and max < 0.005; an
        // unreadable RT is a readFail, never a black stage.
        {
            // READBACK2: BLOOM_OK must never pose on a failed read —
            // the old default did exactly that (findings 2026-12-11
            // 22:02 §6: 264 UNSUPPORTED_FMT lines, verdict vacuous).
            const char *verdict = "BLOOM_OK";
            // LOGHDR: saturated magenta MIP1 (briefing frames, vision
            // consts zero) verdict'd BLOOM_OK — same vacuous-verdict
            // class READBACK2 killed for failed reads. Log-only.
            if (m1ok && m1r > 0.9f && m1g < 0.1f && m1b > 0.9f) verdict = "MAGENTA";
            else if (m1ok && m1max < 0.005f) verdict = "STAGE_MIP1";
            else if (m2ok && m2max < 0.005f) verdict = "STAGE_MIP2";
            else if (m3ok && m3max < 0.005f) verdict = "STAGE_MIP3";
            else if (m1ok && m2ok && m3ok && m3max < 0.01f) verdict = "BLOOM_DEAD";
            else if (!m1ok || !m2ok || !m3ok) verdict = "READFAIL";
            const char *readFail = "none";
            if (strcmp(m1why, "none") != 0) readFail = m1why;
            else if (strcmp(m2why, "none") != 0) readFail = m2why;
            else if (strcmp(m3why, "none") != 0) readFail = m3why;
            else if (strcmp(pgwhy, "none") != 0) readFail = pgwhy;
            else if (strcmp(powhy, "none") != 0) readFail = powhy;
            else if (strcmp(rswhy, "none") != 0) readFail = rswhy;
            IOS_DiagSummary("bloom",
                "bloomsum: frame=%u MIP1 %s %ux%u mean=(%.5f,%.5f,%.5f) max=%.3f a1=(%.5f,%.3f) q1=(%.3f,%.3f,%.3f,%.3f) MIP2 %s %ux%u mean=(%.5f,%.5f,%.5f) max=%.3f a2=(%.5f,%.3f) q2=(%.3f,%.3f,%.3f,%.3f) MIP3 %s %ux%u mean=(%.3f,%.3f,%.3f) max=%.3f PING %s mean=(%.3f,%.3f,%.3f) max=%.3f PONG %s mean=(%.3f,%.3f,%.3f) max=%.3f RESOLVED %s mean=(%.3f,%.3f,%.3f) max=%.3f bpClamped=(%.3f,%.3f,%.3f,%.3f) c123=%.3f c128=%.3f c129=%.3f streak=OFF verdict=%s readFail=%s bandprobe pingQ=(%.3f,%.3f,%.3f,%.3f)",
                s_frameIndex,
                m1ok ? "ok" : "FAIL", m1w, m1h, m1r, m1g, m1b, m1max,
                m1aMean, m1aMax, m1q[0], m1q[1], m1q[2], m1q[3],
                m2ok ? "ok" : "FAIL", m2w, m2h, m2r, m2g, m2b, m2max,
                m2aMean, m2aMax, m2q[0], m2q[1], m2q[2], m2q[3],
                m3ok ? "ok" : "FAIL", m3w, m3h, m3r, m3g, m3b, m3max,
                pgok ? "ok" : "FAIL", pgr, pgg, pgb, pgmax,
                pook ? "ok" : "FAIL", por, pog, pob, pomax,
                rsok ? "ok" : "FAIL", rsr, rsg, rsb, rsmax,
                bpClamped[0], bpClamped[1], bpClamped[2], bpClamped[3],
                bc123, bc128, bc129, verdict, readFail, pgq[0], pgq[1], pgq[2], pgq[3]);
            // GLOWCENT (glow round 3): per-stage luma centroid + bright
            // bbox, normalized. The stage where cent/bbox ratios jump
            // toward top-left is where the glow shift enters; equal
            // ratios across stages put the shift in apply/composite.
            IOS_DiagSummary("glowcent",
                "glowcent: frame=%u MIP1 cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) MIP2 cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) MIP3 %ux%u cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) q3=(%.3f,%.3f,%.3f,%.3f) PING %ux%u cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) PONG %ux%u cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) sweepY005_01_02_04_08 MIP3=(%.3f,%.3f,%.3f,%.3f,%.3f) PING=(%.3f,%.3f,%.3f,%.3f,%.3f) PONG=(%.3f,%.3f,%.3f,%.3f,%.3f) sweepX MIP3=(%.3f,%.3f,%.3f) PING=(%.3f,%.3f,%.3f)",
                s_frameIndex,
                m1c[0], m1c[1], m1c[4], m1c[5], m1c[2], m1c[3],
                m2c[0], m2c[1], m2c[4], m2c[5], m2c[2], m2c[3],
                m3w, m3h, m3cPre[0], m3cPre[1], m3cPre[4], m3cPre[5], m3cPre[2], m3cPre[3],
                m3q[0], m3q[1], m3q[2], m3q[3],
                pgw, pgh, pgc[0], pgc[1], pgc[4], pgc[5], pgc[2], pgc[3],
                pow, poh, poc[0], poc[1], poc[4], poc[5], poc[2], poc[3],
                m3cPre[7], m3cPre[9], m3cPre[5], m3cPre[11], m3cPre[13],
                pgc[7], pgc[9], pgc[5], pgc[11], pgc[13],
                poc[7], poc[9], poc[5], poc[11], poc[13],
                m3cPre[6], m3cPre[10], m3cPre[12], pgc[6], pgc[10], pgc[12]);
            // GLOWAPPLY (glow round 6): every bloom constant verified
            // stock-consistent in logs-2202 (blur taps symmetric per
            // axis, smooth diagonal symmetric, remap formulas exact,
            // expansion material never drawn). Remaining split:
            // apply/composite vs present. RESOLVED centroid is the
            // scene truth; BLOOM_APPLIED centroid after apply. Equal
            // centT => shift is present/perception; jumped centT =>
            // apply sampling.
            // GLOWAPPLY2 reading (one menu log decides): RESOLVED
            // centT = bright-scene truth; PONG centT (glowcent line)
            // shifted vs it => shift inside bloom chain; PONG aligned
            // but diffCent (glow-only pixels in presented SCENE)
            // shifted => apply sampling; diffCent aligned with PONG
            // => present/perception. SCENE mean ~ RESOLVED mean
            // validates the presented-drawable read.
            IOS_DiagSummary("glowapply",
                "glowapply2: frame=%u RESOLVED %s %ux%u fmt=%u mean=(%.3f,%.3f,%.3f) cent=(%.4f,%.4f) centT=(%.4f,%.4f) bbox=(%.4f,%.4f) SCENE %s %ux%u fmt=%u mean=(%.3f,%.3f,%.3f) cent=(%.4f,%.4f) centT=(%.4f,%.4f) diffCent=(%.4f,%.4f) diffMean=%.4f pongCentT=(%.4f,%.4f) why=%s/%s",
                s_frameIndex,
                rsok ? "ok" : "FAIL", rsw, rsh, rsFmt, rsr, rsg, rsb, rsc[0], rsc[1], rsc[4], rsc[5], rsc[2], rsc[3],
                baok ? "ok" : "FAIL", baw, bah, scFmt, bar, bag, bab, bac[0], bac[1], bac[4], bac[5],
                diffCentX, diffCentY, diffMean, poc[4], poc[5],
                rswhy, bawhy);
            { // FIXALL items 2/18 verdicts (photo decides PASS; log = ARMED/FAIL)
                static unsigned s_lastMenuVerdictFrame = 0;
                char vmap[64]; const char *vctx = "menu";
                Metal_CurrentMapAndContext(vmap, sizeof(vmap), &vctx);
                if (!strcmp(vctx, "menu") && s_frameIndex - s_lastMenuVerdictFrame >= 900) {
                    s_lastMenuVerdictFrame = s_frameIndex;
                    float c130[4]={0,0,0,0},c135[4]={0,0,0,0},c136[4]={0,0,0,0};
                    void RB_GetBloomDiagConsts2(float*,float*,float*);
                    RB_GetBloomDiagConsts2(c130,c135,c136);
                    IOS_Verdict(2, "bloom-pc", !baok ? "FAIL" : ((pgr+pgg+pgb)/3.0f >= 0.004f ? "PASS" : "ARMED"),
                        "pingMean=(%.3f,%.3f,%.3f) pingMax=%.3f sceneMean=(%.3f,%.3f,%.3f) resolvedMean=(%.3f,%.3f,%.3f) diffMean=%.4f c130=(%.4f,%.4f,%.4f,%.4f) c135=(%.3f,%.3f,%.3f) c136=(%.3f,%.3f,%.3f) loGainX=0.6 pingMeanAvg>=0.004 sceneWhy=%s photo=pending pcBar=0.375 pcShaft=0.177 pcTopR=0.513",
                        pgr,pgg,pgb,pgmax,bar,bag,bab,rsr,rsg,rsb,diffMean,
                        c130[0],c130[1],c130[2],c130[3],c135[0],c135[1],c135[2],c136[0],c136[1],c136[2],bawhy);
                    // VIDFIX1: frontend-only count (cumulative all-map
                    // frac could never pass after gameplay, vidB).
                    extern int g_iosGradeApplied, g_iosGradeLatched;
                    extern unsigned g_iosGradeFrontendFrames, g_iosGradeFrontendApplied;
                    float gfrac = g_iosGradeFrontendFrames ? (float)g_iosGradeFrontendApplied/(float)g_iosGradeFrontendFrames : 0.0f;
                    float sceneMeanAvg = (bar + bag + bab) / 3.0f;
                    float pcMeanAvg = (0.179f + 0.192f + 0.177f) / 3.0f;
                    IOS_Verdict(18, "menugrade",
                        (gfrac > 0.95f && fabsf(sceneMeanAvg - pcMeanAvg) <= 0.02f) ? "PASS" : "FAIL",
                        "map=%s latched=%d gradeApplied=%d gradeFracFrontend=%.3f gradeFrontend=%u/%u grade=(1.00,1.00,1.00) lift=0.06 sceneMean=(%.3f,%.3f,%.3f) sceneMeanAvg=%.3f pcWhole=(0.179,0.192,0.177) pcMeanAvg=%.3f photo=pending",
                        vmap, g_iosGradeLatched, g_iosGradeApplied, gfrac,
                        g_iosGradeFrontendApplied, g_iosGradeFrontendFrames,
                        bar, bag, bab, sceneMeanAvg, pcMeanAvg);
                }
            }
            { // VIDFIX1 item3 presented verdict (vidB): glow displacement
              // measured on presented SCENE (diff vs RESOLVED) vs PONG
              // bloom centroid. Offset ~41x40px = glowshift leak FAIL;
              // aligned = PASS; no bloom diff = ARMED (nothing to judge).
                static unsigned s_lastSkyVerdictFrame = 0;
                char smap2[64]; const char *sctx2 = "menu";
                Metal_CurrentMapAndContext(smap2, sizeof(smap2), &sctx2);
                if (strcmp(sctx2, "menu") != 0 && s_frameIndex - s_lastSkyVerdictFrame >= 900) {
                    s_lastSkyVerdictFrame = s_frameIndex;
                    extern int g_iosGlowShiftOn, g_iosGlowTuneOn;
                    float offX = diffCentX - poc[4], offY = diffCentY - poc[5];
                    const char *res = (!baok || !rsok) ? "FAIL"
                        : (diffMean <= 0.0005f ? "ARMED"
                        : (fabsf(offX) <= 0.01f && fabsf(offY) <= 0.01f && !g_iosGlowShiftOn && !g_iosGlowTuneOn) ? "PASS" : "FAIL");
                    IOS_Verdict(3, "white-sky", res,
                        "map=%s context=%s glowshift=%s glowtune=%s presentedWhiteFrac=%.4f sceneMean=(%.3f,%.3f,%.3f) resolvedMean=(%.3f,%.3f,%.3f) diffMean=%.4f diffCent=(%.4f,%.4f) pongCentT=(%.4f,%.4f) glowOffset=(%.4f,%.4f) pingMean=%.4f photoStreaks=pending why=%s/%s",
                        smap2, sctx2, g_iosGlowShiftOn ? "frontend" : "off",
                        g_iosGlowTuneOn ? "frontend" : "off", baWhite, bar, bag, bab,
                        rsr, rsg, rsb, diffMean, diffCentX, diffCentY, poc[4], poc[5],
                        offX, offY, (pgr + pgg + pgb) / 3.0f, bawhy, rswhy);
                }
            }
            // Phase 2 (blacksum): the black-screen verdict — resolve
            // ran + draws happened + scene mean ~0 means BLACK. The
            // RESOLVED_SCENE mean is the downsample's input, read
            // above; draws is this frame's draw count (reset at the
            // end of this function, so still live here).
            float sceneMean = (rsr + rsg + rsb) / 3.0f;
            // READBACK2: !rsok logged verdict=OK on sceneMean=0 —
            // a failed read posing as a healthy scene. READFAIL +
            // why names it; OK/BLACK now require a real read.
            IOS_DiagSummary("black",
                "blacksum: frame=%u sceneMean=%.3f draws=%u resolve=%d verdict=%s why=%s",
                s_frameIndex, sceneMean, s_frameDraws, rsok ? 1 : 0,
                !rsok ? "READFAIL" : (sceneMean < 0.001f ? "BLACK" : "OK"),
                rswhy);
            // Phase 2 (shadersum): per-second compile totals from the
            // call-site counters (see s_shaderCompiled). Hit/miss and
            // slowest-hash are not visible at the call sites — see the
            // report. Emitted only when a compile happened since the
            // last emit, so a quiet session stays quiet.
            static unsigned s_shaderSumLastEmitted = 0;
            if (s_shaderCompiled != s_shaderSumLastEmitted) {
                s_shaderSumLastEmitted = s_shaderCompiled;
                MetalShaderCompileStats st;
                Metal_GetShaderCompileStats(&st);
                IOS_DiagSummary("shader",
                    "shadersum: compiled=%u archive=%u miss=%u distinct=%u fail=%u totalMs=%.1f slowestMs=%.1f slowestStage=%s pipeEvict=%u pipelines=%zu pipeDistinct=%u pipeCap=%u constOverflow=%u pipeHit=%u pipeMiss=%u pipeNil=%u pipeAba=%u fnCacheHits=%u fnCacheEvicts=%u fnCacheSize=%u fnCacheVerifyFail=%u fnCachePeak=%u boundRepl=%u boundSame=%u danglingTex=%u archiveAddMs=%.0f midgameBuilds=%u",
                    s_shaderCompiled, st.archiveHits, st.archiveMisses, st.distinct, s_shaderFailed, s_shaderTotalMs,
                    s_shaderSlowestMs, s_shaderSlowestStage,
                    s_pipelineEvicted, s_pipelineCache.size(),
                    s_pipelineDistinctKeys, kPipelineCacheCap,
                    s_constOverflowCount,
                    s_pipeHits, s_pipeMisses, s_pipeNilHits, s_pipeAbaGuard,
                    st.fnCacheHits, st.fnCacheEvicts, st.fnCacheSize,
                    st.fnCacheVerifyFails, st.fnCachePeak,
                    s_boundReplace.load(std::memory_order_relaxed),
                    s_boundSame.load(std::memory_order_relaxed),
                    s_danglingTex.load(std::memory_order_relaxed),
                    st.archiveAddMs,
                    Metal_MidgameBuildCount());
            }
        }
        // Build Q (lineprobe, L12): the SCENE RT's last row/col vs the
        // ADJACENT row/col (h-2/w-2) controls. verdict=CLEAN proves the
        // bottom line is gone; verdict=LINE proves it is not. Also mirror
        // it into ios-diag.log via IOS_DiagNote so the parent can verify
        // from ios-diag.log alone. 6h round: srcRT is the RT actually
        // read (SCENE vs RESOLVED_SCENE, never hardcoded); BLACK
        // (all 0.000 — black/loading frames) is vacuous and must never
        // log CLEAN; unreadable frames log UNREADABLE, never CLEAN.
        float lrMean = 0, lrMax = 0, lcMean = 0, lcMax = 0, cRH2 = 0, cCW2 = 0;
        unsigned lw = 0, lh = 0;
        bool usedResolved = false;
        if (Metal_LineProbe(state, s_frameIndex, lrMean, lrMax, lcMean, lcMax, cRH2, cCW2, lw, lh, usedResolved)) {
            bool allBlack = (lrMean < 0.001f && lcMean < 0.001f && cRH2 < 0.001f && cCW2 < 0.001f);
            bool line = (lrMean > cRH2 * 2.0f + 0.02f) || (lcMean > cCW2 * 2.0f + 0.02f);
            const char *verdict = allBlack ? "BLACK" : (line ? "LINE" : "CLEAN");
            const char *srcRT = usedResolved ? "RESOLVED_SCENE" : "SCENE";
            // Phase 2 (linesum): the verdict line goes through the
            // summary hub (both logs, 1/s) instead of two separate
            // emits. Tag renamed lineprobe: -> linesum:; the 1/s
            // "SCENE unreadable" notice above keeps the lineprobe:
            // tag. BLACK/UNREADABLE never log CLEAN (phase 1 fix).
            IOS_DiagSummary("lineprobe",
                "linesum: frame=%u srcRT=%s %ux%u lastRow mean=%.3f max=%.3f lastCol mean=%.3f max=%.3f ctrlRowH2=%.3f ctrlColW2=%.3f verdict=%s",
                s_frameIndex, srcRT, lw, lh, lrMean, lrMax, lcMean, lcMax, cRH2, cCW2, verdict);
        } else {
            Metal_Log("lineprobe: frame=%u UNREADABLE (SCENE and RESOLVED_SCENE both unreadable)", s_frameIndex);
            IOS_DiagNote("lineprobe: frame=%u UNREADABLE (SCENE and RESOLVED_SCENE both unreadable)", s_frameIndex);
        }
        // mip2probe (6h round, DIAGNOSTIC ONLY): pointer identity of the
        // MIP1 surface texture vs the MIP1 image texture, plus the texture
        // actually bound at sampler 0 during this frame's MIP2 draw (and
        // which sampler slot, if any, held the MIP1 image texture).
        // Build Y proof: MIP2 works in runs 1-2, then flips to exactly
        // 0.000 at the scene change into the frontend cinematic and stays
        // there — scene-dependent, not structural. H1 (MIP2 samples an
        // empty MIP1 image while the surface is live) is proven iff the
        // pointers differ in failing frames and match in working frames.
        // No shader or RT setup is changed here.
        {
            id<MTLTexture> mip1SurfTex = nil;
            id<MTLTexture> mip1ImgTex = nil;
            IDirect3DSurface9 *m1Surf = gfxRenderTargets[R_RENDERTARGET_BLOOM_MIP1].surface.color;
            MetalSurface *m1SurfNative = m1Surf ? Metal_Unwrap<MetalSurface>(m1Surf) : nullptr;
            if (m1SurfNative)
                mip1SurfTex = m1SurfNative->tex;
            GfxImage *m1Img = gfxRenderTargets[R_RENDERTARGET_BLOOM_MIP1].image;
            MetalTexture *m1ImgNative = (m1Img && m1Img->texture.basemap)
                ? Metal_Unwrap<MetalTexture>(m1Img->texture.basemap) : nullptr;
            if (m1ImgNative)
                mip1ImgTex = m1ImgNative->tex;
            int matchSlot = -1;
            if (mip1ImgTex) {
                for (unsigned i = 0; i < 16; ++i) {
                    if (s_mip2DrawBoundTex[i] == mip1ImgTex) { matchSlot = (int)i; break; }
                }
            }
            // Phase 2: same line, through the summary hub (both logs,
            // 1/s). Text unchanged.
            IOS_DiagSummary("mip2probe",
                "mip2probe: mip1surf=%p mip1img=%p same=%d mip2draw=%d slot0=%p matchSlot=%d",
                      (__bridge const void *)mip1SurfTex, (__bridge const void *)mip1ImgTex,
                      (mip1SurfTex && mip1SurfTex == mip1ImgTex) ? 1 : 0,
                      s_mip2DrawSeen ? 1 : 0,
                      (__bridge const void *)(s_mip2DrawSeen ? s_mip2DrawBoundTex[0] : nil),
                      matchSlot);
            // bloomdraw (PROBES1 P5): bound state at the MIP2 resample
            // draw (captured in Metal_NoteDrawTarget). draws=0 means no
            // MIP2 draw this frame and the scalars are last-seen —
            // only draws>=1 lines carry the verdict. slot0 vs mip1img
            // is the binding check; vp/vsC encode the resample
            // geometry (expect MIP2-sized vp, not scene/MIP1-sized).
            IOS_DiagSummary("bloomdraw",
                "bloomdraw: frame=%u draws=%u vp=(%u,%u %ux%u) vpSet=%d rt=%ux%u vsC0=(%.6f %.6f %.6f %.6f) vsC1=(%.6f %.6f %.6f %.6f) slot0=%p mip1img=%p same=%d samp0=addr%u/%u mag%u min%u mip%u scissor=(%d,%d,%d,%d) scTest=%u rs=blend%u src%u dst%u cw%u zen%u zfunc%u sten%u atest%u afunc%u aref%u cull%u lodBiasBits=0x%08x maxAniso=%u tex0=%ux%u lv%u fmt%u",
                s_frameIndex, s_bloomDrawCount,
                s_bloomVp[0], s_bloomVp[1], s_bloomVp[2], s_bloomVp[3],
                s_bloomVpSet ? 1 : 0, s_bloomRtW, s_bloomRtH,
                s_bloomVsC0[0], s_bloomVsC0[1], s_bloomVsC0[2], s_bloomVsC0[3],
                s_bloomVsC1[0], s_bloomVsC1[1], s_bloomVsC1[2], s_bloomVsC1[3],
                (__bridge const void *)(s_mip2DrawSeen ? s_mip2DrawBoundTex[0] : nil),
                (__bridge const void *)mip1ImgTex,
                (mip1ImgTex && s_mip2DrawSeen && s_mip2DrawBoundTex[0] == mip1ImgTex) ? 1 : 0,
                s_bloomSamp0[0], s_bloomSamp0[1], s_bloomSamp0[2],
                s_bloomSamp0[3], s_bloomSamp0[4],
                s_bloomScissor[0], s_bloomScissor[1], s_bloomScissor[2],
                s_bloomScissor[3], s_bloomScissorTest,
                s_bloomRs[0], s_bloomRs[1], s_bloomRs[2], s_bloomRs[3],
                s_bloomRs[4], s_bloomRs[5], s_bloomRs[6], s_bloomRs[7],
                s_bloomRs[8], s_bloomRs[9], s_bloomRs[10],
                s_bloomLodBiasBits, s_bloomMaxAniso,
                s_bloomTex0W, s_bloomTex0H, s_bloomTex0Levels, s_bloomTex0Fmt);
        }
        // viewprobe (6h round, DIAGNOSTIC ONLY): per-view draw counts
        // (main view rt=3 vs missile-cam rt=22, counted in
        // Metal_NoteDrawTarget) + mean RGB over the full MISSILE_CAM RT
        // interior and over SCENE / RESOLVED_SCENE. Interrogation chain:
        // the chair scene renders ONLY into rt=22, extraCam=MISSILE_CAM
        // is set but never consumed, no $missilecam material shows rt=22,
        // main-view draw volume collapses ~40-50% at interrogation start.
        // If drawsMissile stays high while drawsScene collapses and the
        // missile RT is bright while SCENE is black, the main view is
        // culling/degenerate (candidate A/B) rather than the scene being
        // unrendered. Per-view camera/PVS data is NOT observable from the
        // backend — only per-RT draw counts + RT means, which is what
        // this logs. No fix is applied here.
        {
            float scR = 0, scG = 0, scB = 0, mcR = 0, mcG = 0, mcB = 0, rsR = 0, rsG = 0, rsB = 0;
            unsigned scW = 0, scH = 0, mcW = 0, mcH = 0, rsW = 0, rsH = 0;
            bool scOk = Metal_ViewProbeMeanRT(state, R_RENDERTARGET_SCENE, scR, scG, scB, scW, scH);
            bool mcOk = Metal_ViewProbeMeanRT(state, R_RENDERTARGET_MISSILE_CAM, mcR, mcG, mcB, mcW, mcH);
            bool rsOk = Metal_ViewProbeMeanRT(state, R_RENDERTARGET_RESOLVED_SCENE, rsR, rsG, rsB, rsW, rsH);
            // Phase 2: same line, through the summary hub (both logs,
            // 1/s). Text unchanged.
            IOS_DiagSummary("viewprobe",
                "viewprobe: frame=%u drawsScene=%u drawsMissile=%u bb=%u off=%u scene %s %ux%u mean=(%.3f,%.3f,%.3f) missile %s %ux%u mean=(%.3f,%.3f,%.3f) resolved %s %ux%u mean=(%.3f,%.3f,%.3f)",
                      s_frameIndex, s_frameDrawsScene, s_frameDrawsMissileCam,
                      s_frameDrawsBackbuffer, s_frameDrawsOffscreen,
                      scOk ? "ok" : "FAIL", scW, scH, scR, scG, scB,
                      mcOk ? "ok" : "FAIL", mcW, mcH, mcR, mcG, mcB,
                      rsOk ? "ok" : "FAIL", rsW, rsH, rsR, rsG, rsB);
        }
    }
    // PROBES1 P3 (shocksum): SAVED_SCREEN mean/max for the
    // shellshock overlay discrimination. ok=0 = unreadable, never
    // black. Stashed for IOS_MetalFrameSnapshot; the shocksum emit
    // (rb_postfx.cpp) labels staleness via savedFrame. Read
    // unconditionally on the %30 cadence so the value already exists
    // when a shock starts. FLASHPROBE2: IOS_ProbeRequestSavedRead
    // forces this read (only this read — not the whole %30
    // bloomsum/viewprobe block above) for the first frames after a
    // shock enable edge, when the flash window actually is.
    if (s_frameIndex % 900 == 0 || s_savedReadDue > 0) // ENCODE192 // LAGFIX throttle, forced reads kept
    {
        if (s_savedReadDue > 0)
            --s_savedReadDue;
        float svR = 0, svG = 0, svB = 0, svMax = 0;
        unsigned svW = 0, svH = 0;
        bool svOk = Metal_ProbeMeanMaxRT(state, R_RENDERTARGET_SAVED_SCREEN,
                                         svR, svG, svB, svMax, svW, svH);
        s_savedMean[0] = svR; s_savedMean[1] = svG; s_savedMean[2] = svB;
        s_savedMax = svMax;
        s_savedOk = svOk;
        s_savedFrame = s_frameIndex;
    }
    // VIDFIX1 item4: sample presented backbuffer whiteFrac every frame
    // of a fade episode (FRAME_BUFFER, fallback retained-swapchain
    // SCENE read); verdict at episode end. PASS fullWhiteMs<=400 and
    // consecWhiteFrames<=15 -- measured, can FAIL (0236 would: ~3800).
    if (s_flash.active) {
        float fr=0,fg=0,fb=0,fmax=0,fwhite=0; unsigned fw=0,fh=0;
        const char *fwhy = "none";
        // FLASHCINE: sample presented only first 2s of cine episode
        // (flash window); end checks below run regardless.
        // ENCODE192: was a GPU-sync readback EVERY frame of a fade
        // episode (up to 2/frame with fallback). Sample first +
        // every 4th frame; verdict windows are >=0.5s.
        bool sampleDue = (!s_flash.cine || CFAbsoluteTimeGetCurrent() - s_flash.start <= 2.0)
            && (s_flash.presSamples == 0 || (s_frameIndex % 120) == 0); // SURA213
        bool fok = sampleDue && Metal_BloomDiagReadRT(state, R_RENDERTARGET_FRAME_BUFFER, fr,fg,fb,fmax,fw,fh,&fwhy,
                                         nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,false,&fwhite);
        const char *rtUsed = "FRAME_BUFFER";
        if (sampleDue && !fok) {
            fok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE, fr,fg,fb,fmax,fw,fh,&fwhy,
                                        nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,false,&fwhite);
            rtUsed = "SCENE-presented";
        }
        if (fok) s_flash.readOk = true; // sticky: one good read proves sampling
        snprintf(s_flash.readWhy, sizeof(s_flash.readWhy), "%s", fwhy ? fwhy : "?");
        snprintf(s_flash.readRt, sizeof(s_flash.readRt), "%s", rtUsed);
        if (fok) {
            float fmean = (fr + fg + fb) / 3.0f;
            if (s_flash.presMeanFirst < 0) s_flash.presMeanFirst = fmean;
            if (s_flash.presMeanPrev >= 0) {
                float jump = fabsf(fmean - s_flash.presMeanPrev);
                if (jump > s_flash.presJumpMax) s_flash.presJumpMax = jump;
            }
            s_flash.presMeanPrev = fmean;
            if (fmean > s_flash.presMeanMax) s_flash.presMeanMax = fmean;
            ++s_flash.presSamples;
            if (fwhite > s_flash.maxWhiteFrac) s_flash.maxWhiteFrac = fwhite;
            if (fwhite > 0.8f) { if (++s_flash.consecWhite > s_flash.maxConsecWhite) s_flash.maxConsecWhite = s_flash.consecWhite; }
            else s_flash.consecWhite = 0;
        }
        double fnow = CFAbsoluteTimeGetCurrent();
        if (fnow - s_flash.lastSeen > 1.5)
            Metal_FlashEmitVerdict("absent>1.5s");
        else if (s_flash.target < 0.05f && s_flash.presented < 0.05f)
            Metal_FlashEmitVerdict("authored-fade-out");
        else if (s_flash.spent && s_flash.presented <= 0.001f && s_flash.target > 0.5f
                 && fnow - s_flash.lastSeen > 0.5)
            Metal_FlashEmitVerdict("envelope-spent");
    }
    // HITSTOCK: presented-frame sampling while hit flash active.
    // SCENE read = retained swapchain presented frame (see
    // Metal_BloomDiagReadRT). Dark frame = presented mean < 0.05.
    // ENCODE192: was a GPU-sync readback EVERY frame while hit
    // flash active — exactly during firefights. First + every 4th.
    if (s_hitActive && s_hitPresSamples == 0) { // SURA213: was every 16th frame = ~7.5 GPU-sync RT readbacks/s at 120Hz while hit, retriggered per zombie hit; once/episode pure-win, verdict sample kept
        float hr=0,hg=0,hb=0,hmax=0; unsigned hw=0,hh=0;
        const char *hwhy = "none";
        if (Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE, hr,hg,hb,hmax,hw,hh,&hwhy,
                                  nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,false,nullptr)) {
            float hmean = (hr+hg+hb)/3.0f;
            ++s_hitPresSamples;
            if (hmean < 0.05f) ++s_hitPresDarkFrames;
            if (hmean < s_hitPresMinMean) {
                s_hitPresMinMean = hmean;
                s_hitPresMinRGB[0] = hr; s_hitPresMinRGB[1] = hg; s_hitPresMinRGB[2] = hb;
            }
        }
    }
    // HITONLY: flash never drew a decay tail below 0.05 (or damage
    // sustained) -> verdict 1s after peak instead of never.
    if (s_hitActive && CFAbsoluteTimeGetCurrent() - s_hitPeakTime >= 1.0)
        Metal_HitVerdictTrigger("peak+1s");
    // FIXALL presented probe: flashframe (shock, log-only) / hit RB (item14)
    if (s_presentedDue > 0) {
        --s_presentedDue; ++s_presentedReadFrames;
        float pr=0,pg=0,pb=0,pmax=0,pwhite=0; unsigned pw=0,ph=0;
        const char *pwhy = "none";
        bool pok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE, pr,pg,pb,pmax,pw,ph,&pwhy,
                                         nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,false,&pwhite);
        float pmean = (pr+pg+pb)/3.0f;
        if (pok) {
            if (pwhite > s_presentedMaxWhite) s_presentedMaxWhite = pwhite;
            if (pmean > s_presentedMaxMean) s_presentedMaxMean = pmean;
        }
        if (s_presentedItem == 4) {
            char fmap[64]; const char *fctx="menu"; Metal_CurrentMapAndContext(fmap,sizeof(fmap),&fctx);
            int movie = 0; if (Dvar_FindVar("com_movieIsPlaying")) movie = Dvar_GetBool("com_movieIsPlaying") ? 1 : 0;
            IOS_DiagNote("flashframe: frame=%u ok=%d mean=(%.3f,%.3f,%.3f) whiteFrac=%.3f max=%.3f movie=%d map=%s why=%s",
                         s_frameIndex, pok?1:0, pr,pg,pb,pwhite,pmax,movie,fmap,pwhy);
            printf("flashframe: frame=%u ok=%d mean=(%.3f,%.3f,%.3f) whiteFrac=%.3f max=%.3f movie=%d map=%s why=%s\n",
                   s_frameIndex, pok?1:0, pr,pg,pb,pwhite,pmax,movie,fmap,pwhy); fflush(stdout);
        }
        if (s_presentedDue == 0) {
            if (s_presentedItem == 4)
                // VIDFIX1: shock-window verdict retired (blind: SCENE
                // read, armed on shock; PASSed 0.2s before a 33-frame
                // full-white hold). Item4 verdict is the fade-episode
                // backbuffer verdict above. Log-only here.
                IOS_DiagNote("shockflash: frames=%u maxWhiteFrac=%.3f maxMean=%.3f savedMean=(%.3f,%.3f,%.3f) why=%s verdict=episode-item4",
                    s_presentedReadFrames, s_presentedMaxWhite, s_presentedMaxMean,
                    s_savedMean[0],s_savedMean[1],s_savedMean[2],pwhy);
            else if (s_presentedItem == 14) {
                // HITONLY hit verdict: flash-end, peak alpha (weak
                // hits included), translucency criteria, R range
                // pattern, measured blend from veil DIP (not literal).
                // predRB is evidence ONLY: scene read is AFTER the
                // veil blended, so pred double-counts it (FINDINGS
                // s3) and could FAIL a correct veil on a red scene.
                float va = ((s_hitVbCol>>24)&0xff)/255.0f;
                float vr = ((s_hitVbCol>>16)&0xff)/255.0f;
                float vg = ((s_hitVbCol>>8)&0xff)/255.0f;
                float vb = (s_hitVbCol&0xff)/255.0f;
                float predR = va*vr + (1-va)*pr, predG = va*vg + (1-va)*pg, predB = va*vb + (1-va)*pb;
                float predRB = predB > 0.001f ? predR/predB : 0.0f;
                unsigned rB = (s_hitVbCol>>16)&0xff, gB = (s_hitVbCol>>8)&0xff, bB = s_hitVbCol&0xff;
                int pattern = (rB >= 0x28 && rB <= 0x40 && gB <= 0x08 && bB <= 0x08); // stock (0.2,0,0)
                float retained = 1.0f - va; // HITCENSUS: kill removed, stock veil
                // HITGB strict presented verdict: G/B retention >=0.60
                // (alpha<=0.40), presented min mean>=0.08 and min G/B
                // >=0.04 -- logs-1236 stock (retained 0.298, G 0.023)
                // FAILs this; weak PASS criteria retired.
                // HITFBKILL: stock veil retained=0.298 is old-good
                // (logs-1358-old veil identical); PASS is presented
                // frame + zero feedbackblend draws, not alpha cap.
                int pass = pok && s_hitSigDraws==1 && pattern
                           && s_hitBlendEn && s_hitBlendSrc == 5 && s_hitBlendDst == 6
                           && s_hitVerdictFeedback == 0
                           && s_hitVerdictPresSamples > 0
                           && s_hitVerdictPresDark == 0
                           && s_hitVerdictPresMin >= 0.08f
                           && s_hitVerdictPresRGB[1] >= 0.04f
                           && s_hitVerdictPresRGB[2] >= 0.04f;
                IOS_Verdict(14, "hit-veil", pass ? "PASS" : "FAIL",
                    "map=%s vbCol=0x%08x alpha=%.3f peakAlpha=%.3f end=%s retained=%.3f sigDrawsFrame=%u blendEn=%u blend=src%u/dst%u pattern=%d presMinMean=%.3f presMinRGB=(%.3f,%.3f,%.3f) presSamples=%u presDarkFrames=%u sceneMean=(%.3f,%.3f,%.3f) predMean=(%.3f,%.3f,%.3f) predRB=%.2f killed=0 census=%u censusBlackA=%.3f censusOverflow=%u feedbackDraws=%u why=%s",
                    s_hitMap, s_hitVbCol, va, s_hitVerdictPeakAlpha, s_hitVerdictEnd, retained, s_hitSigDraws,
                    s_hitBlendEn, s_hitBlendSrc, s_hitBlendDst, pattern,
                    s_hitVerdictPresMin, s_hitVerdictPresRGB[0], s_hitVerdictPresRGB[1], s_hitVerdictPresRGB[2],
                    s_hitVerdictPresSamples, s_hitVerdictPresDark,
                    pr,pg,pb,predR,predG,predB,predRB,s_hitCensusCount,s_hitCensusBlackA,s_hitCensusOverflow,s_hitVerdictFeedback,pwhy);
            }
        }
    }
    // VIDFIX3 (log-only): bink seam episode (item22), exposure
    // (item26), interrogation window (item27). See FINDINGS-0302.
    {
        double vnow = CFAbsoluteTimeGetCurrent();
        // --- item22: backbuffer column discontinuity episode ---
        static unsigned s_seamLastCount = 0; static double s_seamLastCine = 0;
        static bool s_seamActive = false; static double s_seamStart = 0;
        static unsigned s_seamSamples = 0;
        static float s_seam512 = -1, s_seam1024 = -1, s_ctrl512 = -1, s_ctrl1024 = -1;
        static int s_seamQuadFull = -1; static unsigned s_seamW = 0;
        if (g_iosCineDrawCount != s_seamLastCount) {
            s_seamLastCount = g_iosCineDrawCount; s_seamLastCine = vnow;
            if (!s_seamActive) {
                s_seamActive = true; s_seamStart = vnow; s_seamSamples = 0;
                s_seam512 = s_seam1024 = s_ctrl512 = s_ctrl1024 = -1;
                s_seamQuadFull = -1; s_seamW = 0;
            }
            if (g_iosCineQuadFull >= 0) s_seamQuadFull = g_iosCineQuadFull;
        }
        if (s_seamActive && vnow - s_seamLastCine < 2.0 && s_frameIndex % 15 == 0) {
            float sr=0,sg=0,sb=0,smax=0,scols[4]; unsigned sw=0,sh=0;
            const char *swhy = "none";
            if (Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE, sr,sg,sb,smax,sw,sh,&swhy,
                                      nullptr,nullptr,nullptr,nullptr,nullptr,nullptr,false,nullptr,scols)
                && (sr+sg+sb)/3.0f > 0.01f) {
                ++s_seamSamples; s_seamW = sw;
                if (scols[0] > s_seam512) s_seam512 = scols[0];
                if (scols[1] > s_seam1024) s_seam1024 = scols[1];
                if (scols[2] > s_ctrl512) s_ctrl512 = scols[2];
                if (scols[3] > s_ctrl1024) s_ctrl1024 = scols[3];
            }
        }
        if (s_seamActive && vnow - s_seamLastCine > 2.0) {
            s_seamActive = false;
            float thr512 = 0.04f > 3.0f*s_ctrl512 ? 0.04f : 3.0f*s_ctrl512;
            float thr1024 = 0.04f > 3.0f*s_ctrl1024 ? 0.04f : 3.0f*s_ctrl1024;
            bool seamBad = (s_seam512 > thr512) || (s_seam1024 > thr1024);
            const char *res = (s_seamQuadFull == 0 || seamBad) ? "FAIL"
                            : (s_seamSamples >= 3 && (s_seam512 >= 0 || s_seam1024 >= 0)
                               ? "PASS" : "ARMED");
            IOS_Verdict(22, "bink-seam", res,
                "quadFull=%d quad=(%.0fx%.0f) drawableW=%u samples=%u seam512=%.4f ctrl384=%.4f thr512=%.4f seam1024=%.4f ctrl896=%.4f thr1024=%.4f episodeSec=%.1f note=eyes-govern",
                s_seamQuadFull, g_iosCineQuadW, g_iosCineQuadH, s_seamW,
                s_seamSamples, s_seam512, s_ctrl512, thr512,
                s_seam1024, s_ctrl1024, thr1024, vnow - s_seamStart);
        }
        // --- items 26/27: per-map timers at ~2Hz check ---
        if (s_frameIndex % 30 == 0) {
            static char s_vMap[64] = ""; static double s_vMapSince = 0;
            static bool s_expDone = false, s_intDone = false;
            static float s_intMaxResolved = 0; static unsigned s_intMaxDraws = 0;
            static double s_intLastLog = 0;
            char vmap[64]; const char *vctx = "menu";
            Metal_CurrentMapAndContext(vmap, sizeof(vmap), &vctx);
            if (strcmp(vmap, s_vMap) != 0) {
                snprintf(s_vMap, sizeof(s_vMap), "%s", vmap);
                s_vMapSince = vnow; s_expDone = false; s_intDone = false;
                s_intMaxResolved = 0; s_intMaxDraws = 0; s_intLastLog = 0;
            }
            double mapAge = vnow - s_vMapSince;
            bool frontend = (!vmap[0] || !strcmp(vmap, "frontend") || !strcmp(vmap, "?"));
            if (!frontend && !s_expDone && mapAge >= 3.0) {
                s_expDone = true;
                float dev = g_iosExposureTarget > 0.001f
                    ? fabsf(g_iosExposure - g_iosExposureTarget) / g_iosExposureTarget : 9.0f;
                bool mapMatch = g_iosXpoMap[0] && (strstr(vmap, g_iosXpoMap) || strstr(g_iosXpoMap, vmap));
                const char *res = (g_iosXpoLoaded < 0 || !mapMatch || dev > 0.10f) ? "FAIL"
                                : (g_iosXpoLoaded == 1 ? "PASS" : "ARMED");
                IOS_Verdict(26, "exposure", res,
                    "map=%s xpoLoaded=%d xpoMap=%s mapMatch=%d exposure=%.3f target=%.3f dev=%.3f volume=%d mapAge=%.1f note=default+within=ARMED-intent-unproven",
                    vmap, g_iosXpoLoaded, g_iosXpoMap[0] ? g_iosXpoMap : "(none)",
                    mapMatch ? 1 : 0, g_iosExposure, g_iosExposureTarget, dev,
                    g_iosExposureVolume, mapAge);
            }
            if (!frontend && strstr(vmap, "cuba") && mapAge <= 20.0) {
                if (s_frameDraws > s_intMaxDraws) s_intMaxDraws = s_frameDraws;
                if (vnow - s_intLastLog >= 1.0) {
                    s_intLastLog = vnow;
                    float rr=0,rg2=0,rb2=0,rmax=0,pr2=0,pg2=0,pb2=0,pmax2=0;
                    unsigned rw=0,rh=0,pw2=0,ph2=0; const char *rwhy="none", *pwhy2="none";
                    bool rok = Metal_BloomDiagReadRT(state, R_RENDERTARGET_RESOLVED_SCENE,
                                   rr,rg2,rb2,rmax,rw,rh,&rwhy);
                    bool pok2 = Metal_BloomDiagReadRT(state, R_RENDERTARGET_SCENE,
                                   pr2,pg2,pb2,pmax2,pw2,ph2,&pwhy2);
                    float resMean = (rr+rg2+rb2)/3.0f, presMean = (pr2+pg2+pb2)/3.0f;
                    if (rok && mapAge >= 2.0 && resMean > s_intMaxResolved)
                        s_intMaxResolved = resMean;
                    IOS_DiagNote("interrogation: t=%.1f map=%s draws=%u resolvedMean=%.3f resolvedOk=%d presentedMean=%.3f presentedOk=%d vision=%s channel=%d exposure=%.3f expTarget=%.3f",
                                 mapAge, vmap, s_frameDraws, resMean, rok?1:0,
                                 presMean, pok2?1:0,
                                 g_iosVisionName[0] ? g_iosVisionName : "(none)",
                                 g_iosVisionChannel, g_iosExposure, g_iosExposureTarget);
                    if (!s_intDone && mapAge >= 15.0) {
                        s_intDone = true;
                        float dev2 = g_iosExposureTarget > 0.001f
                            ? fabsf(g_iosExposure - g_iosExposureTarget) / g_iosExposureTarget : 9.0f;
                        bool authored = s_intMaxDraws >= 500 && dev2 <= 0.10f
                                        && g_iosVisionName[0] != 0;
                        bool pass = s_intMaxResolved >= 0.08f || authored;
                        IOS_Verdict(27, "interrogation-dark", pass ? "PASS" : "FAIL",
                            "map=%s maxResolvedMean=%.3f maxDraws=%u vision=%s channel=%d exposure=%.3f target=%.3f dev=%.3f authoredDarkProven=%d note=resolved>=0.08-or-authored",
                            vmap, s_intMaxResolved, s_intMaxDraws,
                            g_iosVisionName[0] ? g_iosVisionName : "(none)",
                            g_iosVisionChannel, g_iosExposure,
                            g_iosExposureTarget, dev2, authored ? 1 : 0);
                    }
                }
            }
        }
    }
    s_totalDraws += s_frameDraws; // cumulative draws for texsum
    s_lastFrameDraws = s_frameDraws; // black-gap snapshot (6h round): keep
                                     // the ended frame's draw count for
                                     // Metal_GetLastFrameDraws (ios_main.mm).
    // PROBES1 P2/P3: snapshot before reset (same discipline as
    // s_lastFrameDraws above).
    s_snapFrame = s_frameIndex;
    s_snapDraws = s_frameDraws;
    s_snapBB = s_frameDrawsBackbuffer;
    s_snapOff = s_frameDrawsOffscreen;
    s_snapHadBBPass = s_frameHadBackbufferPass ? 1 : 0;
    s_snapPendClear = s_pendingClearValid ? 1 : 0;
    s_snapMainViewDraws = s_frameMainViewDraws;
    s_snapMissileViewDraws = s_frameMissileViewDraws;
    s_snapPostfxDraws = s_framePostfxDraws;
    s_snapMissileTexProxyDraws = s_frameMissileTexProxyDraws;
    Draw273NoteFrame(s_frameDraws,s_frameDipCalls,s_frameDrawPrimCalls,
        s_frameDrawPrimUpCalls,s_frameSkipped,s_frameDrawsBackbuffer,
        s_frameDrawsOffscreen,s_frameDrawsScene,s_frameDrawsMissileCam,
        s_frameCmdBufsCommitted); // build 273 logging only
    s_frameDraws = 0;
    s_frameSkipped = 0;
    s_constOverflowCount = 0;
    s_frameDipCalls = 0;
    s_frameDrawPrimCalls = 0;
    s_frameDrawPrimUpCalls = 0;
    s_frameCmdBufsCommitted = 0;
    s_frameDrawsBackbuffer = 0;
    s_frameDrawsOffscreen = 0;
    s_frameDrawsScene = 0;
    s_frameDrawsMissileCam = 0;
    s_mip2DrawSeen = false; // mip2probe: re-arm for next frame
    s_bloomDrawCount = 0; // bloomdraw (P5): per-frame MIP2 draw count
    s_frameMainViewDraws = 0; // PROBES1 P3 resets
    s_frameMissileViewDraws = 0;
    s_framePostfxDraws = 0;
    s_frameMissileTexProxyDraws = 0;
    s_skyArmed = false; // PROBES1 P7: arm never survives the frame
    s_frameHadPass = false;
    s_frameHadBackbufferPass = false; // build Q (linefix3): re-arm for next frame
    s_frameWaitDone = false;
    // Build Q (linefix3): do NOT drop a pending clear here. A Clear() issued
    // for an offscreen scene RT with no following draw to that RT in the
    // same frame must survive to the next frame's first pass to the same RT
    // (Metal_EnsureRenderPass applies it) or to Present (which now applies
    // it to its stored RT). Dropping it left the scene RT's last row/col
    // stale — the bottom line.
    // linefix (N): re-arm the first-backbuffer-pass black clear for
    // the next frame (see Metal_BeginRenderPass).
    if (state)
        state->firstBackbufferPass = true;
}

void Metal_StoreCreationParams(MetalDeviceState *state, const D3DDEVICE_CREATION_PARAMETERS &params)
{
    std::lock_guard<std::mutex> lock(s_creationParamsMutex);
    s_creationParams[state] = params;
}

MetalDeviceState *Metal_DeviceState(IDirect3DDevice9 *device)
{
    return Metal_Unwrap<MetalDeviceState>(device);
}

// Build Q: current device state for the UIKit side. Set once at CreateDevice
// (metal_factory.mm); the app creates one device, so one slot is enough.
namespace {
MetalDeviceState *s_currentDeviceState = nullptr;
} // namespace

MetalDeviceState *Metal_GetCurrentDeviceState(void)
{
    return s_currentDeviceState;
}

void Metal_SetCurrentDeviceState(MetalDeviceState *state)
{
    s_currentDeviceState = state;
}

// Build Q: drop the current frame's drawable so the first post-resume frame
// acquires a fresh one instead of presenting into a stale drawable.
void Metal_InvalidateDrawable(void)
{
    // BGRETURN: flag only — the render thread drops the drawable in
    // Metal_EnsureDrawableTexture between frames. Directly nil-ing
    // from the UIKit thread raced live draws (see ios_main.mm).
    s_invalidateDrawablePending.store(true, std::memory_order_release);
}

void Metal_TrimPipelineCache(void)
{
    s_pipeTrimPending.store(true, std::memory_order_release);
}

unsigned Metal_GetPresentedFrameCount(void)
{
    return s_presentedFrames.load(std::memory_order_acquire);
}

// BGRETURN: called from the drawable's presented handler
// (metal_present.mm) — counts frames the compositor actually took.
static std::atomic<unsigned> s_dropTotal203{0}, s_dropCoalesced203{0};
extern "C" void Metal_Drop203Counts(unsigned *total, unsigned *coalesced) {
    if (total) *total = s_dropTotal203.load(std::memory_order_relaxed);
    if (coalesced) *coalesced = s_dropCoalesced203.load(std::memory_order_relaxed);
}
// FLIGHT267: ring + counters. Touched only from
// Metal_NoteFramePresented (same thread assumption the existing
// unguarded s_last*203 statics already make); counters atomic so
// the diag tick can read them from its own thread.
static Flight267Ring s_flight267;
static std::atomic<unsigned> s_flightSpikes267{0}, s_flightDumps267{0},
                             s_flightSuppressed267{0};
extern "C" void Metal_Flight267Counts(unsigned *spikes, unsigned *dumps,
                                      unsigned *suppressed) {
    if (spikes) *spikes = s_flightSpikes267.load(std::memory_order_relaxed);
    if (dumps) *dumps = s_flightDumps267.load(std::memory_order_relaxed);
    if (suppressed)
        *suppressed = s_flightSuppressed267.load(std::memory_order_relaxed);
}
//371 fps371 cheap ring: every presented interval ms stored 1024 ring,
//histogram buckets, summary only 10s. No per-ms printing, no behaviour.
static std::atomic<unsigned> s_fps371[16]{}; //n,sumMs,maxMs,lastMs,le8,le17,le25,le33,le50,le100,le250,gt250,ringHead,ringFull,minMs,spike50
static unsigned short s_fps371Ring[1024]={0};
extern "C" void Metal_Fps371Counts(unsigned*o){for(int i=0;i<16;i++)o[i]=s_fps371[i].load(std::memory_order_relaxed);}
extern "C" void IOS_Input271Presented(void); // build 271 logging only
void Metal_NoteFramePresented(void)
{
    IOS_Input271Presented(); // input271 logging only
    s_presentedFrames.fetch_add(1, std::memory_order_acq_rel);
    double now203 = CFAbsoluteTimeGetCurrent();
    s_lastPresented195.store(now203, std::memory_order_release);
    // DROPLOG203 (Hamza: log every drop frame and why): presented
    // interval over 25ms is a dropped frame at 60Hz. Classify from
    // counter deltas since the previous presented frame. At most
    // 10 lines/sec; extra drops coalesce into the next line count.
    static double s_lastPres203 = 0, s_lastLog203 = 0;
    static unsigned s_lastQ203 = 0, s_lastComp203 = 0;
    static uint64_t s_lastBuildUs203 = 0, s_lastWaitUs203 = 0,
                    s_lastShaderUs203 = 0;
    // DROP245 deltas (logging only).
    static uint64_t s_lastSlotUs245 = 0, s_lastDrawUs245 = 0,
                    s_lastSerUs245 = 0, s_lastAddUs245 = 0;
    static unsigned s_lastMid245 = 0, s_lastPass245 = 0, s_lastBlit245 = 0;
    double intervalMs = s_lastPres203 ? (now203 - s_lastPres203) * 1000.0 : 0;
    if(intervalMs>0){ unsigned ms371=intervalMs>65535?65535:(unsigned)(intervalMs+0.5);
      unsigned h371=s_fps371[12].fetch_add(1,std::memory_order_relaxed); s_fps371Ring[h371&1023]=(unsigned short)ms371;
      if(h371>=1024)s_fps371[13].store(1,std::memory_order_relaxed);
      s_fps371[0].fetch_add(1,std::memory_order_relaxed); s_fps371[1].fetch_add(ms371,std::memory_order_relaxed);
      s_fps371[3].store(ms371,std::memory_order_relaxed);
      unsigned mx371=s_fps371[2].load(std::memory_order_relaxed); if(ms371>mx371)s_fps371[2].store(ms371,std::memory_order_relaxed);
      unsigned mn371=s_fps371[14].load(std::memory_order_relaxed); if(!mn371||ms371<mn371)s_fps371[14].store(ms371,std::memory_order_relaxed);
      int b371=ms371<=8?4:ms371<=17?5:ms371<=25?6:ms371<=33?7:ms371<=50?8:ms371<=100?9:ms371<=250?10:11;
      s_fps371[b371].fetch_add(1,std::memory_order_relaxed);
      if(ms371>50)s_fps371[15].fetch_add(1,std::memory_order_relaxed); }
    unsigned q203 = s_pipeAsyncQ202.load(std::memory_order_relaxed);
    unsigned comp203 = s_compiledOnUse.load(std::memory_order_relaxed);
    uint64_t buildUs203 = g_logPipeBuildUs.load(std::memory_order_relaxed);
    uint64_t waitUs203 = g_logPresentWaitUs.load(std::memory_order_relaxed);
    uint64_t shaderUs203 = g_shaderOnUseUs203.load(std::memory_order_relaxed);
    uint64_t slotUs245 = g_logFrameSlotWaitUs245.load(std::memory_order_relaxed);
    uint64_t drawUs245 = g_logDrawableWaitUs245.load(std::memory_order_relaxed);
    uint64_t serUs245 = g_logSerializeUsTotal.load(std::memory_order_relaxed);
    uint64_t addUs245 = Metal_ArchiveAddUs245();
    // FLIGHT267 push: every presented frame, stores only (no IO,
    // no alloc, no lock). Thermal/footprint cached at 1 Hz so the
    // frame path never calls into NSProcessInfo per frame.
    {
        static double s_flightCacheAt267 = 0, s_flightDumpAt267 = 0;
        static int s_flightThermal267 = -1;
        static unsigned s_flightFootprint267 = 0;
        if (now203 - s_flightCacheAt267 >= 1.0) {
            s_flightCacheAt267 = now203;
            s_flightThermal267 =
                (int)[NSProcessInfo processInfo].thermalState;
            unsigned long long fp267 = 0, av267 = 0, cp267 = 0;
            IOS_DiagMemSnapshot245(&fp267, &av267, &cp267);
            s_flightFootprint267 = (unsigned)fp267;
        }
        if (intervalMs > 0) {
            Flight267Sample fs267;
            fs267.intervalMs = (float)intervalMs;
            fs267.draws = s_lastFrameDraws;
            fs267.asyncPend =
                s_pipeAsyncPending202.load(std::memory_order_relaxed);
            fs267.pipeMs = (buildUs203 - s_lastBuildUs203) / 1000.0f;
            fs267.shaderMs = (shaderUs203 - s_lastShaderUs203) / 1000.0f;
            fs267.waitMs = (waitUs203 - s_lastWaitUs203) / 1000.0f;
            fs267.thermal = s_flightThermal267;
            fs267.footprintMB = s_flightFootprint267;
            s_flight267.Push(fs267);
            if (intervalMs > 50.0 && intervalMs <= 2000.0) {
                s_flightSpikes267.fetch_add(1, std::memory_order_relaxed);
                if (now203 - s_flightDumpAt267 < 10.0) {
                    s_flightSuppressed267.fetch_add(
                        1, std::memory_order_relaxed);
                } else {
                    s_flightDumpAt267 = now203;
                    s_flightDumps267.fetch_add(1,
                                               std::memory_order_relaxed);
                    Flight267Summary sum267 = s_flight267.SummarizePrior();
                    char seq267[96] = "";
                    unsigned total267 = s_flight267.Count();
                    unsigned from267 = total267 > 13 ? total267 - 13 : 0;
                    for (unsigned i267 = from267; i267 + 1 < total267;
                         ++i267) {
                        char one267[16];
                        snprintf(one267, sizeof(one267), "%s%d",
                                 i267 > from267 ? "," : "",
                                 (int)(s_flight267.At(i267).intervalMs +
                                       0.5f));
                        strncat(seq267, one267,
                                sizeof(seq267) - strlen(seq267) - 1);
                    }
                    char map267[64] = "?"; const char *ctx267 = "menu";
                    Metal_CurrentMapAndContext(map267, sizeof(map267),
                                               &ctx267);
                    IOS_DiagNote(
                        "flight267: spikeMs=%.1f shape=%s map=%s context=%s "
                        "priorFrames=%u priorMeanMs=%.1f priorP95Ms=%.1f "
                        "priorMaxMs=%.1f firstHalfMs=%.1f secondHalfMs=%.1f "
                        "drawsMax=%u asyncPendMax=%u pipeSumMs=%.0f "
                        "shaderSumMs=%.0f waitSumMs=%.0f thermalMin=%d "
                        "thermalMax=%d thermalHot=%u footprintDeltaMB=%d "
                        "last12Ms=%s spikes=%u dumps=%u suppressed=%u "
                        "loggingOnly=1 fix=0 build=267",
                        intervalMs, sum267.shape, map267, ctx267,
                        sum267.count, sum267.meanMs, sum267.p95Ms,
                        sum267.maxMs, sum267.firstHalfMeanMs,
                        sum267.secondHalfMeanMs, sum267.drawsMax,
                        sum267.asyncPendMax, sum267.pipeSumMs,
                        sum267.shaderSumMs, sum267.waitSumMs,
                        sum267.thermalMin, sum267.thermalMax,
                        sum267.thermalHotCount, sum267.footprintDeltaMB,
                        seq267,
                        s_flightSpikes267.load(std::memory_order_relaxed),
                        s_flightDumps267.load(std::memory_order_relaxed),
                        s_flightSuppressed267.load(
                            std::memory_order_relaxed));
                }
            }
        }
    }
    unsigned mid245 = s_midgameBuilds.load(std::memory_order_relaxed);
    unsigned pass245 = 0, blit245 = 0, encDummy245 = 0;
    Metal_Encode192Counts(&pass245, &blit245, &encDummy245, &encDummy245,
                          &encDummy245, &encDummy245);
    if (intervalMs > 25.0 && s_lastPres203) {
        unsigned total203 = s_dropTotal203.fetch_add(1, std::memory_order_relaxed) + 1;
        if (now203 - s_lastLog203 < 1.0) { // fix315: drop log 1/s not 10/s
            s_dropCoalesced203.fetch_add(1, std::memory_order_relaxed);
        } else {
            s_lastLog203 = now203;
            double shaderMs = (shaderUs203 - s_lastShaderUs203) / 1000.0;
            double pipeMs = (buildUs203 - s_lastBuildUs203) / 1000.0;
            double waitMs = (waitUs203 - s_lastWaitUs203) / 1000.0;
            unsigned dQ = q203 - s_lastQ203, dComp = comp203 - s_lastComp203;
            int thermal203 = (int)[NSProcessInfo processInfo].thermalState;
            int low203 = [NSProcessInfo processInfo].lowPowerModeEnabled ? 1 : 0;
            char map203[64] = "?"; const char *ctx203 = "menu";
            Metal_CurrentMapAndContext(map203, sizeof(map203), &ctx203);
            const char *cause203 = "cpu-or-gpu-frame-cost";
            if (shaderMs > 4.0) cause203 = "shader-compile-on-use";
            else if (pipeMs > 4.0) cause203 = "pipeline-build-sync";
            else if (dQ > 0) cause203 = "new-area-pipeline-async";
            else if (waitMs > intervalMs * 0.5) cause203 = "present-wait";
            else if (thermal203 >= 2) cause203 = "thermal-throttle";
            else if (low203) cause203 = "low-power-mode";
            else if (s_lastFrameDraws > 4000) cause203 = "gpu-draws-new-area";
            IOS_DiagNote("dropframe203: n=%u intervalMs=%.1f missedVsync=%d "
                "cause=%s map=%s context=%s draws=%u asyncQDelta=%u asyncPend=%u "
                "shaderCompileDelta=%u shaderMs=%.1f pipeBuildMs=%.1f "
                "presentWaitMs=%.1f thermal=%d lowPower=%d coalesced=%u build=206",
                total203, intervalMs, (int)(intervalMs / 16.7) - 1, cause203,
                map203, ctx203, s_lastFrameDraws, dQ,
                s_pipeAsyncPending202.load(std::memory_order_relaxed),
                dComp, shaderMs, pipeMs, waitMs, thermal203, low203,
                s_dropCoalesced203.load(std::memory_order_relaxed));
            // DROP245 (build 245, cause logging ONLY, no fix): same
            // interval, measured phases only. draws/asyncQ/thermal/
            // memory are fields, never causes. archiveAddMs is a
            // sub-field of pipeBuildMs (not double counted).
            DropCause245Phases ph245;
            ph245.frameSlotWaitMs = (slotUs245 - s_lastSlotUs245) / 1000.0;
            ph245.drawableWaitMs = (drawUs245 - s_lastDrawUs245) / 1000.0;
            ph245.pipeBuildMs = pipeMs;
            ph245.shaderMs = shaderMs;
            ph245.serializeMs = (serUs245 - s_lastSerUs245) / 1000.0;
            ph245.archiveAddMs = (addUs245 - s_lastAddUs245) / 1000.0;
            DropCause245Result rc245 =
                DropCause245Classify(intervalMs, ph245);
            s_dropCause245Counts[rc245.causeIndex].fetch_add(
                1, std::memory_order_relaxed);
            unsigned total245 = s_dropCause245Total.fetch_add(
                1, std::memory_order_relaxed) + 1;
            uint64_t unexpUs245 = (uint64_t)(rc245.unexplainedMs * 1000.0);
            uint64_t worst245 =
                s_dropCause245WorstUnexplainedUs.load(std::memory_order_relaxed);
            while (unexpUs245 > worst245 &&
                   !s_dropCause245WorstUnexplainedUs.compare_exchange_weak(
                       worst245, unexpUs245, std::memory_order_relaxed)) {}
            unsigned long long fp245 = 0, av245 = 0, cp245 = 0;
            IOS_DiagMemSnapshot245(&fp245, &av245, &cp245);
            char lastMid245[96];
            { std::lock_guard<std::mutex> lk245(s_lastMidMat245Mutex);
              snprintf(lastMid245, sizeof(lastMid245), "%s", s_lastMidMat245); }
            IOS_DiagNote("dropcause245: n=%u intervalMs=%.1f missedVsync=%d "
                "cause=%s measuredMs=%.1f unexplainedMs=%.1f map=%s context=%s "
                "draws=%u passes=%u blits=%u frameSlotWaitMs=%.1f "
                "drawableWaitMs=%.1f presentWaitMs=%.1f pipeBuildMs=%.1f "
                "archiveAddInPipeMs=%.1f shaderMs=%.1f serializeMs=%.1f "
                "asyncQDelta=%u asyncPend=%u newPipeKeys=%u lastMidMat=%s "
                "footprintMB=%llu availMB=%llu compressedMB=%llu "
                "thermal=%d lowPower=%d coalesced=%u loggingOnly=1 fix=0 build=245",
                total245, intervalMs, (int)(intervalMs / 16.7) - 1,
                rc245.cause, rc245.measuredMs, rc245.unexplainedMs,
                map203, ctx203, s_lastFrameDraws,
                pass245 - s_lastPass245, blit245 - s_lastBlit245,
                ph245.frameSlotWaitMs, ph245.drawableWaitMs, waitMs,
                pipeMs, ph245.archiveAddMs, shaderMs, ph245.serializeMs,
                dQ, s_pipeAsyncPending202.load(std::memory_order_relaxed),
                mid245 - s_lastMid245, lastMid245, fp245, av245, cp245,
                thermal203, low203,
                s_dropCoalesced203.load(std::memory_order_relaxed));
        }
    }
    s_lastPres203 = now203; s_lastQ203 = q203; s_lastComp203 = comp203;
    s_lastBuildUs203 = buildUs203; s_lastWaitUs203 = waitUs203;
    s_lastShaderUs203 = shaderUs203;
    s_lastSlotUs245 = slotUs245; s_lastDrawUs245 = drawUs245;
    s_lastSerUs245 = serUs245; s_lastAddUs245 = addUs245;
    s_lastMid245 = mid245; s_lastPass245 = pass245; s_lastBlit245 = blit245;
}

unsigned Metal_GetFrameIndex(void)
{
    return s_frameIndex;
}

// Black-gap snapshot (6h round): per-frame draw count for the frame just
// ended, snapshotted in Metal_EndFrameBookkeeping before the counters
// reset. Declared in metal_internal.h; called from IOS_UpdateButtonVisibility.
unsigned Metal_GetLastFrameDraws(void)
{
    return s_lastFrameDraws;
}

// PROBES1 wrappers (global scope; anon-ns statics/helpers above are
// visible in this TU — same pattern as Metal_GetLastFrameDraws).
extern "C" int IOS_MetalDrawSnapshot(IOSMetalDrawSnapshot *out)
{
    return Metal_FillDrawSnapshot(out) ? 1 : 0;
}
extern "C" void IOS_MetalFrameSnapshot(IOSMetalFrameSnapshot *out)
{
    if (!out)
        return;
    out->frame = s_snapFrame;
    out->draws = s_snapDraws;
    out->bb = s_snapBB;
    out->off = s_snapOff;
    out->hadBBPass = s_snapHadBBPass;
    out->pendClear = s_snapPendClear;
    out->mainViewDraws = s_snapMainViewDraws;
    out->missileViewDraws = s_snapMissileViewDraws;
    out->postfxDraws = s_snapPostfxDraws;
    out->missileTexProxyDraws = s_snapMissileTexProxyDraws;
    out->savedOk = s_savedOk ? 1 : 0;
    out->savedFrame = s_savedFrame;
    out->savedMean[0] = s_savedMean[0];
    out->savedMean[1] = s_savedMean[1];
    out->savedMean[2] = s_savedMean[2];
    out->savedMax = s_savedMax;
}
extern "C" void IOS_ProbeSetCurrentView(int view) { s_probeCurrentView = view; }
extern "C" void IOS_ProbeSetPhase(int phase) { s_probePhase = phase; }
extern "C" void IOS_MetalAppliedBlend(unsigned int *src, unsigned int *dst)
{
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (src)
        *src = state ? (unsigned)state->renderState[D3DRS_SRCBLEND] : 0;
    if (dst)
        *dst = state ? (unsigned)state->renderState[D3DRS_DESTBLEND] : 0;
}
extern "C" void IOS_ProbeArmSkyDraw(int techType, int passIndex, int vertDeclType, const char *matName)
{
    s_skyArmTech = techType;
    s_skyArmPass = passIndex;
    s_skyArmDecl = vertDeclType;
    // FLASHPROBE2: copy (bounded) — the name pointer is zone-owned
    // and may not outlive the arm; mat= in skydraw1 names the draw.
    snprintf(s_skyArmMat, sizeof(s_skyArmMat), "%s", matName ? matName : "");
    s_skyArmFrame = s_frameIndex;
    s_skyArmed = true;
}
extern "C" void IOS_ProbeRequestSavedRead(int frames)
{
    if (frames > s_savedReadDue)
        s_savedReadDue = frames;
}
extern "C" void IOS_ProbeRequestPresentedRead(int frames, int item)
{
    if (frames > s_presentedDue) {
        s_presentedDue = frames; s_presentedItem = item;
        s_presentedReadFrames = 0; s_presentedMaxWhite = 0; s_presentedMaxMean = 0;
    }
}

// PROBES1 P8 (metalsum): snapshot every counter (relaxed atomics;
// diagnostic only). Archive numbers reuse the existing
// g_pipelineArchive* counters (Metal_GetArchiveCounts) — one truth.
void Metal_GetMemStats(MetalMemStats *out)
{
    if (!out)
        return;
    out->texBytes = g_metalMemTexBytes.load(std::memory_order_relaxed);
    out->texCount = g_metalMemTexCount.load(std::memory_order_relaxed);
    out->rtBytes = g_metalMemRtBytes.load(std::memory_order_relaxed);
    out->rtCount = g_metalMemRtCount.load(std::memory_order_relaxed);
    out->bufBytes = g_metalMemBufBytes.load(std::memory_order_relaxed);
    out->bufCount = g_metalMemBufCount.load(std::memory_order_relaxed);
    out->constBytes = g_metalMemConstBytes.load(std::memory_order_relaxed);
    out->pipeCount = g_metalMemPipeCount.load(std::memory_order_relaxed);
    out->pipeEvicted = g_metalMemPipeEvicted.load(std::memory_order_relaxed);
    out->samplerCount = g_metalMemSamplerCount.load(std::memory_order_relaxed);
    out->libCount = g_metalMemLibCount.load(std::memory_order_relaxed);
    out->fnCacheCount = g_metalMemFnCacheCount.load(std::memory_order_relaxed);
    out->boundRepl = s_boundReplace.load(std::memory_order_relaxed); // BOUNDFIX
    out->boundSame = s_boundSame.load(std::memory_order_relaxed);
    out->danglingTex = s_danglingTex.load(std::memory_order_relaxed);
    out->fnCacheVerifyFails = Metal_FnCacheVerifyFails(); // DEDUPHARDEN
    Metal_GetArchiveCounts(&out->archiveHits, &out->archiveMisses,
                           &out->archiveAdds, &out->archiveAddFails);
    out->archiveFileBytes = Metal_ShaderArchiveFileBytes();
    out->cpuShaderBytes = g_metalMemCpuShaderBytes.load(std::memory_order_relaxed);
    out->stagingBytes = g_metalMemStagingBytes.load(std::memory_order_relaxed);
}

namespace {

// Build the MTLVertexDescriptor from the D3DVERTEXELEMENT9 array:
// attribute index = NX_ShaderAttribLocation(usage, usageIndex), buffer
// index = stream, offset = element Offset; per-stream stride = sum of
// the element sizes on that stream — a FALLBACK ONLY. The real stride
// is the live SetStreamSource stride (Metal_BuildPipeline overrides
// the layout stride from state->streamStride at pipeline creation, and
// Metal_BindVertexBuffers steps the base offset by it): the engine
// builds each material's declaration from a per-material routing
// subset, so the sum can be smaller than the vertex size (world 44,
// model 32). Streams 0-2 only (DESIGN §1b).
void Metal_BuildVertexDescriptor(MetalVertexDecl *decl)
{
    MTLVertexDescriptor *vd = [[MTLVertexDescriptor alloc] init];
    unsigned stride[3] = {0, 0, 0};
    decl->streamMask = 0;
    decl->attrStreamMask = 0;
    decl->summedStride[0] = decl->summedStride[1] = decl->summedStride[2] = 0;
    static bool loggedSkip = false;
    for (unsigned i = 0; i < decl->count; ++i) {
        const D3DVERTEXELEMENT9 &e = decl->elements[i];
        if (e.Stream < 3) decl->streamMask |= (1u << e.Stream);
        if (e.Stream > 2) {
            if (!loggedSkip) {
                loggedSkip = true;
                Metal_Log("decl: element stream %u > 2, skipping (streams 0-2 only)", e.Stream);
            }
            continue;
        }
        MTLVertexFormat format = MTLVertexFormatInvalid;
        unsigned size = 0;
        if (!Metal_DeclTypeInfo((D3DDECLTYPE)e.Type, &format, &size)) {
            if (!loggedSkip) {
                loggedSkip = true;
                Metal_Log("decl: no Metal format for D3DDECLTYPE %u, skipping element", e.Type);
            }
            continue;
        }
        const int loc = Metal_ShaderAttribLocation(e.Usage, e.UsageIndex);
        if (loc < 0) {
            if (!loggedSkip) {
                loggedSkip = true;
                Metal_Log("decl: no attribute location for usage %u index %u, skipping element",
                          e.Usage, e.UsageIndex);
            }
            continue;
        }
        vd.attributes[loc].format = format;
        vd.attributes[loc].offset = e.Offset;
        vd.attributes[loc].bufferIndex = e.Stream;
        decl->attrStreamMask |= (1u << e.Stream);
        stride[e.Stream] += size;
    }
    for (unsigned s = 0; s < 3; ++s) {
        decl->summedStride[s] = stride[s];
        if (stride[s] > 0) {
            vd.layouts[s].stride = stride[s];
            vd.layouts[s].stepFunction = MTLVertexStepFunctionPerVertex;
            vd.layouts[s].stepRate = 1;
        }
    }
    decl->vertexDesc = vd;
}

// Current render-target dimensions (for the default viewport / scissor
// clamp). Falls back to the backbuffer size.
void Metal_RenderTargetSize(MetalDeviceState *state, unsigned *w, unsigned *h)
{
    *w = state->backBufferWidth;
    *h = state->backBufferHeight;
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt && rt->width > 0 && rt->height > 0) {
            *w = rt->width;
            *h = rt->height;
        }
    }
}

// Ensure a render pass encoder is active for the current (colour, depth)
// pair. Lazily initialises RT/depth textures, acquires the drawable for
// a backbuffer pass, and hands a pending Clear() to the pass that
// follows it. Returns false when no encoder could be created (the draw
// must be skipped).
bool Metal_EnsureRenderPass(MetalDeviceState *state)
{
    if (!state)
        return false;
    if (state->encoder) {
        if (!state->encoderDeferredEnd)
            return true;
        // ENCODE192: EndScene kept this pass open. Reuse it only when
        // the next draw targets exactly the same surfaces/textures
        // and no pending clear is waiting for these targets (Clear
        // hard-ends, so a matching pending clear cannot exist here;
        // checked anyway). Any mismatch hard-ends and begins fresh
        // below — never draw into the wrong pass.
        MetalSurface *curRT = state->renderTarget
            ? Metal_Unwrap<MetalSurface>(state->renderTarget) : nullptr;
        MetalSurface *curDS = state->depthStencil
            ? Metal_Unwrap<MetalSurface>(state->depthStencil) : nullptr;
        id<MTLTexture> curColor = curRT ? curRT->tex : nil;
        if (!curColor && state->drawable)
            curColor = state->drawable.texture;
        id<MTLTexture> curDepth = curDS ? curDS->tex : nil;
        bool pendingClearHere = s_pendingClearValid &&
            s_pendingClearRT == state->renderTarget &&
            s_pendingClearDS == state->depthStencil;
        if (!pendingClearHere &&
            state->encoderRT == state->renderTarget &&
            state->encoderDS == state->depthStencil &&
            state->encoderColorTex == curColor &&
            state->encoderDepthTex == curDepth) {
            state->encoderDeferredEnd = false;
            Metal_Encode192PassReuseInc();
            return true;
        }
        Metal_EndRenderPass(state);
    }
    MetalSurface *bb = Metal_BackbufferSurface(state);
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt && rt != bb && !rt->tex) {
            Metal_InitSurfaceTexture(rt, state->device);
            if (!rt->tex) {
                static bool logged = false;
                if (!logged) {
                    logged = true;
                    Metal_Log("pass: render target has no GPU texture — drawing to the drawable instead");
                }
            }
        }
    }
    if (state->depthStencil) {
        MetalSurface *ds = Metal_Unwrap<MetalSurface>(state->depthStencil);
        if (ds && !ds->tex)
            Metal_InitSurfaceTexture(ds, state->device);
    }
    // Backbuffer pass: the drawable must exist before BeginRenderPass
    // (it only falls back to drawable.texture when one is already set).
    if (!state->renderTarget ||
        (state->renderTarget && Metal_Unwrap<MetalSurface>(state->renderTarget) == bb)) {
        if (!Metal_EnsureDrawableTexture(state))
            return false;
    }
    const MetalClearParams *clear = nullptr;
    MetalClearParams params;
    // linefix2 (O): see Metal_PresentPassSetup — a null stored RT is
    // ambiguous and must not match (the backbuffer's renderTarget is
    // also null, so null == null would apply a scene-RT clear to the
    // backbuffer pass and suppress the black synthesis).
    bool pendingMatched = false;
    if (s_pendingClearValid && s_pendingClearRT != nullptr &&
        s_pendingClearRT == state->renderTarget &&
        s_pendingClearDS == state->depthStencil) {
        params = s_pendingClearParams;
        clear = &params;
        pendingMatched = true;
    }
    Metal_BeginRenderPass(state, clear);
    // BOUNDFIX: release only now — Begin has taken the attachment
    // textures into the descriptor (or failed trying; clear is spent
    // either way, matching the old valid=false-before-Begin drop).
    if (pendingMatched)
        Metal_ClearPendingClear();
    if (!state->encoder)
        return false;
    s_frameHadPass = true;
    return true;
}

// Full per-draw setup: pass + pipeline + depth-stencil + encoder state
// (cull/winding/depth-bias/blend-color/viewport/scissor) + constants +
// textures/samplers. Returns false when the draw must be skipped
// (counted in s_frameSkipped by the caller). The first failure of each
// step is logged once per session so the log names the blocker instead
// of silently counting skips.
bool Metal_SetupDrawState(MetalDeviceState *state)
{
    if (!state)
        return false;
    Metal_EnsureStateDefaults(state);
    if (!Metal_EnsureRenderPass(state)) {
        static bool loggedPass = false;
        if (!loggedPass) {
            loggedPass = true;
            Metal_Log("draw: skipping draws — no render pass (no render target / no drawable)");
        }
        ++s_frameSkipped;
        return false;
    }
    { //368 blue368 last-draw state, stored fields only, no behaviour
      s_blue368Metal[0].store((int)state->renderState[D3DRS_ZENABLE],std::memory_order_relaxed);
      s_blue368Metal[1].store((int)state->renderState[D3DRS_ZWRITEENABLE],std::memory_order_relaxed);
      s_blue368Metal[2].store((int)state->renderState[D3DRS_ZFUNC],std::memory_order_relaxed);
      s_blue368Metal[3].store((int)state->renderState[D3DRS_SCISSORTESTENABLE],std::memory_order_relaxed);
      s_blue368Metal[4].store(state->viewportSet?(int)state->viewport.X:0,std::memory_order_relaxed);
      s_blue368Metal[5].store(state->viewportSet?(int)state->viewport.Y:0,std::memory_order_relaxed);
      s_blue368Metal[6].store(state->viewportSet?(int)state->viewport.Width:0,std::memory_order_relaxed);
      s_blue368Metal[7].store(state->viewportSet?(int)state->viewport.Height:0,std::memory_order_relaxed);
      s_blue368Metal[8].store((int)state->scissor.right,std::memory_order_relaxed);
      s_blue368Metal[9].store((int)state->scissor.bottom,std::memory_order_relaxed); }
    if (!Metal_EnsurePipeline(state)) {
        static bool loggedPipeline = false;
        if (!loggedPipeline) {
            loggedPipeline = true;
            Metal_Log("draw: skipping draws — no pipeline (shader failed to compile or no vertex declaration; see earlier pipeline: logs)");
        }
        ++s_frameSkipped;
        return false;
    }
    if (!Metal_EnsureDepthStencil(state)) {
        static bool loggedDepthStencil = false;
        if (!loggedDepthStencil) {
            loggedDepthStencil = true;
            Metal_Log("draw: skipping draws — depth-stencil state could not be created");
        }
        ++s_frameSkipped;
        return false;
    }
    const DWORD *rs = state->renderState;
    id<MTLRenderCommandEncoder> enc = state->encoder;
    // LAG178 encoder-state cache (see Metal_BindTexturesAndSamplers).
    Metal_EncCacheCheck(enc);
    static __strong id<MTLRenderPipelineState> s_lastPipe;
    static __strong id<MTLDepthStencilState> s_lastDS;
    static uint32_t s_lastStencilRef = 0xFFFFFFFFu;
    static int s_lastCull = -1;
    static DWORD s_lastBias = 0xFFFFFFFFu, s_lastSlope = 0xFFFFFFFFu;
    static bool s_windingSet = false;
    if (!s_texCacheValid) { s_lastPipe = nil; s_lastDS = nil; s_lastStencilRef = 0xFFFFFFFFu; s_lastCull = -1; s_lastBias = s_lastSlope = 0xFFFFFFFFu; s_windingSet = false; }
    if (state->pipeline != s_lastPipe) { [enc setRenderPipelineState:state->pipeline]; s_lastPipe = state->pipeline; }
    if (state->depthStencilState != s_lastDS) { [enc setDepthStencilState:state->depthStencilState]; s_lastDS = state->depthStencilState; }
    // OCCQ: set the visibility mode explicitly on EVERY draw — counting
    // into the innermost open query's slot, Disabled otherwise. Always-set
    // kills the stale-mode class (missed END, pass switch, encoder
    // recreated mid-query) at one encoder call per draw. A skipped draw
    // encodes nothing, so its count stays 0 (occluded-safe).
    if (state->visBuffer && state->visBufferInPass) {
        if (state->openQueryDepth > 0) {
            NSUInteger visOff = (NSUInteger)state->openQuerySlot[state->openQueryDepth - 1] * 8;
            if (s_visModeBound != 1 || s_visOffBound != visOff) {
                [enc setVisibilityResultMode:MTLVisibilityResultModeCounting offset:visOff];
                s_visModeBound = 1; s_visOffBound = visOff;
            } else ++s_fps188BindsSkipped;
            // OCCQ proof: first 8 counting draws name the depth state the
            // query materials actually run with (zEnable=0 would mean the
            // $additive technique lacks DEPTHTEST_DISABLE in game data).
            static unsigned s_occqDrawLogs = 0;
            if (s_occqDrawLogs < 8) {
                ++s_occqDrawLogs;
                Metal_Log("occlusion: query draw #%u zEnable=%u zFunc=%u stencil=%u",
                          s_occqDrawLogs, (unsigned)rs[D3DRS_ZENABLE],
                          (unsigned)rs[D3DRS_ZFUNC], (unsigned)rs[D3DRS_STENCILENABLE]);
            }
        } else if (s_visModeBound != 0) {
            [enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            s_visModeBound = 0; s_visOffBound = 0;
        } else ++s_fps188BindsSkipped;
    }
    if ((uint32_t)rs[D3DRS_STENCILREF] != s_lastStencilRef) {
        s_lastStencilRef = (uint32_t)rs[D3DRS_STENCILREF];
        [enc setStencilReferenceValue:s_lastStencilRef];
    }
    // D3D front faces are clockwise; Metal's default winding is
    // counter-clockwise, so set it explicitly (no Y-flip anywhere).
    if (!s_windingSet) { [enc setFrontFacingWinding:MTLWindingClockwise]; s_windingSet = true; }
    const DWORD cull = rs[D3DRS_CULLMODE];
    if ((int)cull != s_lastCull) {
        s_lastCull = (int)cull;
        [enc setCullMode:(cull == D3DCULL_NONE) ? MTLCullModeNone
                         : (cull == D3DCULL_CW) ? MTLCullModeFront
                                                : MTLCullModeBack];
    }
    const float depthBias = Metal_FloatBits(rs[D3DRS_DEPTHBIAS]);
    const float slopeBias = Metal_FloatBits(rs[D3DRS_SLOPESCALEDEPTHBIAS]);
    // GLOWOFF: encoder state persists across draws in a pass. Setting
    // depth bias / scissor only when non-default leaves the previous
    // draw's values live for later draws in the same pass (D3D9 has
    // explicit enable bits; Metal does not). Always set both.
    if (rs[D3DRS_DEPTHBIAS] != s_lastBias || rs[D3DRS_SLOPESCALEDEPTHBIAS] != s_lastSlope) {
        s_lastBias = rs[D3DRS_DEPTHBIAS]; s_lastSlope = rs[D3DRS_SLOPESCALEDEPTHBIAS];
        [enc setDepthBias:depthBias slopeScale:slopeBias clamp:0.0f];
    }
    // Blend colour (BLENDFACTOR): only when a blend factor is actually used.
    if (rs[D3DRS_SRCBLEND] == D3DBLEND_BLENDFACTOR || rs[D3DRS_DESTBLEND] == D3DBLEND_BLENDFACTOR ||
        rs[D3DRS_SRCBLENDALPHA] == D3DBLEND_BLENDFACTOR ||
        rs[D3DRS_DESTBLENDALPHA] == D3DBLEND_BLENDFACTOR) {
        const DWORD bf = rs[D3DRS_BLENDFACTOR];
        [enc setBlendColorRed:((bf >> 16) & 0xFF) / 255.0f
                        green:((bf >> 8) & 0xFF) / 255.0f
                         blue:(bf & 0xFF) / 255.0f
                        alpha:((bf >> 24) & 0xFF) / 255.0f];
    }
    // Viewport (Metal origin is top-left like D3D9 — set directly).
    unsigned rtW = 0, rtH = 0;
    Metal_RenderTargetSize(state, &rtW, &rtH);
    MTLViewport vp;
    if (state->viewportSet) {
        vp.originX = state->viewport.X;
        vp.originY = state->viewport.Y;
        vp.width = state->viewport.Width;
        vp.height = state->viewport.Height;
        vp.znear = state->viewport.MinZ;
        vp.zfar = state->viewport.MaxZ;
    } else {
        vp.originX = 0.0;
        vp.originY = 0.0;
        vp.width = rtW;
        vp.height = rtH;
        vp.znear = 0.0;
        vp.zfar = 1.0;
    }
    {
        static MTLViewport s_lastVp = {}; static bool s_vpValid = false;
        if (!s_texCacheValid) s_vpValid = false;
        if (!s_vpValid || memcmp(&vp, &s_lastVp, sizeof(vp)) != 0) {
            [enc setViewport:vp]; s_lastVp = vp; s_vpValid = true;
        }
    }
    // B-probe (black-screen diagnostic): once per 60-frame window, on
    // the first draw, log the viewport + VS maxConst + the first VS
    // constant rows actually bound. A sane full-screen viewport with
    // non-degenerate constants closes hypothesis B (viewport/matrix);
    // a zero viewport or all-zero constants names the fault.
    if (s_frameIndex % 60 == 0 && s_frameDraws == 0) {
        MetalShader *probeVs = state->vertexShader ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
        Metal_Log("B-probe: vp=(%.0f,%.0f %.0fx%.0f z %.3f..%.3f) vsMax=%u vsC0=(%g %g %g %g) vsC1=(%g %g %g %g)",
                  vp.originX, vp.originY, vp.width, vp.height, vp.znear, vp.zfar,
                  probeVs ? probeVs->maxConst : 999u,
                  state->vsConst[0][0], state->vsConst[0][1], state->vsConst[0][2], state->vsConst[0][3],
                  state->vsConst[1][0], state->vsConst[1][1], state->vsConst[1][2], state->vsConst[1][3]);
    }
    // Scissor: always set. When SCISSORTESTENABLE is off, D3D9 means
    // no clipping, but a Metal encoder keeps the last scissor rect
    // set in this pass — a stale rect from an earlier draw would
    // silently clip later draws (fullscreen post/bloom quads in a
    // shared pass) to that rect. Off = full target rect.
    {
        long x0 = 0, y0 = 0, x1 = (long)rtW, y1 = (long)rtH;
        if (rs[D3DRS_SCISSORTESTENABLE]) {
            x0 = std::max(0l, (long)state->scissor.left);
            y0 = std::max(0l, (long)state->scissor.top);
            x1 = std::max(x0, std::min((long)rtW, (long)state->scissor.right));
            y1 = std::max(y0, std::min((long)rtH, (long)state->scissor.bottom));
        }
        MTLScissorRect sr;
        sr.x = (NSUInteger)x0;
        sr.y = (NSUInteger)y0;
        sr.width = (NSUInteger)(x1 - x0);
        sr.height = (NSUInteger)(y1 - y0);
        static MTLScissorRect s_lastSr = {}; static bool s_srValid = false;
        if (!s_texCacheValid) s_srValid = false;
        if (!s_srValid || memcmp(&sr, &s_lastSr, sizeof(sr)) != 0) {
            [enc setScissorRect:sr]; s_lastSr = sr; s_srValid = true;
        }
    }
    Metal_UploadConstants(state, true);  // VS consts -> [[buffer(30)]]
    Metal_UploadConstants(state, false); // PS consts -> [[buffer(29)]]
    Metal_BindShaderUniforms(state);     // uniforms -> [[buffer(3)]] (both stages)
    Metal_BindTexturesAndSamplers(state);
    return true;
}

} // namespace

namespace kisak_d3d9 {

// ---------------------------------------------------------------------------
// IDirect3DResource9 (shared by textures / buffers / surfaces)
// ---------------------------------------------------------------------------
DWORD IDirect3DResource9::SetPriority(DWORD priority)
{
    (void)priority;
    return 0; // Priority is a hint; nothing evicts.
}

void IDirect3DResource9::PreLoad()
{
    // Hint only; nothing to preload.
}

// ---------------------------------------------------------------------------
// IDirect3DVertexDeclaration9
// ---------------------------------------------------------------------------
HRESULT IDirect3DVertexDeclaration9::GetDeclaration(D3DVERTEXELEMENT9 *decl, UINT *numElements)
{
    MetalVertexDecl *native = Metal_Unwrap<MetalVertexDecl>(this);
    if (!native || !numElements)
        return D3DERR_INVALIDCALL;
    if (decl)
        std::memcpy(decl, native->elements, native->count * sizeof(D3DVERTEXELEMENT9));
    *numElements = native->count;
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — device state
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::TestCooperativeLevel()
{
    return D3D_OK; // No device loss on Metal.
}

UINT IDirect3DDevice9::GetAvailableTextureMem()
{
    return 2u * 1024u * 1024u * 1024u; // Budgeting only.
}

HRESULT IDirect3DDevice9::GetDeviceCaps(D3DCAPS9 *caps)
{
    if (!caps)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    UINT adapter = 0;
    if (state) {
        D3DDEVICE_CREATION_PARAMETERS params = {};
        if (Metal_LoadCreationParams(state, &params))
            adapter = params.AdapterOrdinal;
    }
    Metal_FillDeviceCaps(adapter, caps);
    return D3D_OK;
}

HRESULT IDirect3DDevice9::GetCreationParameters(D3DDEVICE_CREATION_PARAMETERS *params)
{
    if (!params)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    if (!Metal_LoadCreationParams(state, params))
        return D3DERR_INVALIDCALL;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::Reset(D3DPRESENT_PARAMETERS *pp)
{
    if (!pp)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    Metal_EndRenderPass(state);
    // Abandon any uncommitted command buffer (mode-change boundary):
    // commit it so a frame-slot wait from this frame is balanced by its
    // completion handler. (Reset runs between frames, so this is normally
    // a no-op — cmdBuf is nil after Present.)
    if (state->cmdBuf) {
        Metal_ConsumeFrameSlotForCommit(state, state->cmdBuf); // PHASE190
        [state->cmdBuf commit];
        state->cmdBuf = nil;
    } else if (Metal_FrameSlotWaited()) {
        // PHASE190: waited slot with no command buffer was cleared
        // without a signal — three such leaks froze the last frame.
        Metal_SignalFrameSlot(state);
    }
    state->drawable = nil;
    state->backBufferWidth = pp->BackBufferWidth ? pp->BackBufferWidth : state->backBufferWidth;
    state->backBufferHeight = pp->BackBufferHeight ? pp->BackBufferHeight : state->backBufferHeight;
    state->backBufferFormat = pp->BackBufferFormat != D3DFMT_UNKNOWN ? pp->BackBufferFormat : state->backBufferFormat;
    state->presentationInterval = pp->PresentationInterval;
    state->windowed = pp->Windowed != FALSE;
    // Pin the drawable to the render size (fix-17 finding: the layer
    // defaulted to 2436x1125 physical while the swapchain was 812x375,
    // which rendered zoomed/cropped). The layer then upscales to the
    // screen, matching the DXVK behaviour.
    Metal_SetDrawableSize(state);
    Metal_InvalidatePipeline(state);
    Metal_ClearPendingClear(); // BOUNDFIX: drop pending refs too
    s_frameHadPass = false;
    s_frameWaitDone = false;
    s_vsOffsetValid = false;
    s_psOffsetValid = false;
    s_uniformsOffsetValid = false;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::Present(const RECT *srcRect, const RECT *dstRect, HWND destWindowOverride, const void *dirtyRegion)
{
    (void)srcRect; (void)dstRect; (void)destWindowOverride; (void)dirtyRegion;
    // Device Present has zero live call sites (the only live present is
    // swap-chain Present, rb_backend.cpp:4884) — delegate to the present
    // agent.
    return Metal_Present(Metal_DeviceState(this));
}

HRESULT IDirect3DDevice9::GetSwapChain(UINT swapChainIndex, IDirect3DSwapChain9 **swapChain)
{
    if (swapChainIndex != 0 || !swapChain)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    // One swap chain per device (file-static); Metal_Wrap returns the
    // existing handle (with a ref bump) on repeat calls.
    if (!s_swapChain) {
        s_swapChain = new(std::nothrow) MetalSwapChain;
        if (!s_swapChain)
            return E_OUTOFMEMORY;
        s_swapChain->state = state;
    }
    s_swapChain->width = state->backBufferWidth;
    s_swapChain->height = state->backBufferHeight;
    s_swapChain->backbuffer.format = state->backBufferFormat;
    s_swapChain->backbuffer.width = state->backBufferWidth;
    s_swapChain->backbuffer.height = state->backBufferHeight;
    HRESULT hr = Metal_Wrap(s_swapChain, swapChain);
    if (hr == S_OK)
        Metal_TakeImmortalRefOnce(s_swapChain, *swapChain); // BOUNDFIX
    return hr;
}

HRESULT IDirect3DDevice9::GetBackBuffer(UINT swapChainIndex, UINT backBuffer, D3DBACKBUFFER_TYPE type, IDirect3DSurface9 **surface)
{
    (void)type;
    if (swapChainIndex != 0 || backBuffer != 0 || !surface)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    // Placeholder surface (tex stays nil): the render pass's colour
    // attachment is the drawable texture, acquired lazily at the first
    // draw of the frame (or in Present if no draw happened).
    MetalSurface *native = Metal_BackbufferSurface(state);
    if (!native)
        return E_OUTOFMEMORY;
    HRESULT hr = Metal_Wrap(native, surface);
    if (hr == S_OK)
        Metal_TakeImmortalRefOnce(native, *surface); // BOUNDFIX singleton
    return hr;
}

void IDirect3DDevice9::SetGammaRamp(UINT swapChainIndex, DWORD flags, const D3DGAMMARAMP *ramp)
{
    (void)swapChainIndex; (void)flags;
    // No gamma-ramp path on iOS. VIDFIX3 item25 (log-only, gamma
    // REFUTED as wash cause FINDINGS-0302-gammafilm: r_gamma=1 ->
    // identity ramp -> no-op changes zero pixels). PASS = identity
    // (no-op correct today); ARMED = non-identity ramp ignored
    // (brightness slider would do nothing — completeness fix only).
    static int s_lastIdentity = -1;
    int identity = 1; unsigned maxDev = 0;
    if (ramp) {
        for (int i = 0; i < 256; ++i) {
            unsigned want = (unsigned)(257 * i);
            unsigned d0 = ramp->red[i] > want ? ramp->red[i] - want : want - ramp->red[i];
            unsigned d1 = ramp->green[i] > want ? ramp->green[i] - want : want - ramp->green[i];
            unsigned d2 = ramp->blue[i] > want ? ramp->blue[i] - want : want - ramp->blue[i];
            if (d0 > maxDev) maxDev = d0;
            if (d1 > maxDev) maxDev = d1;
            if (d2 > maxDev) maxDev = d2;
        }
        identity = maxDev <= 257 ? 1 : 0;
    }
    if (identity != s_lastIdentity) {
        s_lastIdentity = identity;
        // CRASHFIX: r_gamma is DVAR_TYPE_FLOAT (r_dvars.cpp RegisterFloat);
        // Dvar_GetString asserted type==STRING/ENUM -> SIGTRAP at launch
        // (logs-0318). Read it as float.
        double rg = Dvar_GetFloat("r_gamma");
        IOS_Verdict(25, "gamma-film", identity ? "PASS" : "ARMED",
            "r_gamma=%.3f identity=%d maxDev=%u lutApplied=0 crashfix=float-read note=identity=noop-correct;nonidentity=slider-ignored",
            rg, identity, maxDev);
        IOS_Verdict(29, "gamma-crash", "PASS",
            "evidence=SetGammaRamp survived r_gamma=%.3f identity=%d", rg, identity);
    }
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — creation
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::CreateTexture(UINT width, UINT height, UINT levels, DWORD usage, D3DFORMAT format,
                                        D3DPOOL pool, IDirect3DTexture9 **texture, HANDLE *sharedHandle)
{
    (void)sharedHandle;
    if (!texture || width == 0 || height == 0)
        return D3DERR_INVALIDCALL;
    MetalTexture *native = new(std::nothrow) MetalTexture;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = width;
    native->height = height;
    native->depth = 1;
    native->levels = levels ? levels : Metal_FullMipLevels(width, height);
    native->faces = 1;
    native->usage = usage;
    native->pool = pool;
    native->isRenderTarget = (usage & D3DUSAGE_RENDERTARGET) != 0;
    native->isDepthStencil = (usage & D3DUSAGE_DEPTHSTENCIL) != 0;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    // Diagnostic (Zombies lightmap format, 2026-12-09): log once per
    // unique (format, W, H) for textures >= 256px in either dimension.
    // Key question: is an L8 (fmt50) 1024x1024 / 1024x2048 / 2048x2048
    // texture EVER created? If yes, the primary lightmap IS L8 and the
    // binddiag s12=fmt21 needs re-interpretation; if no, the primary
    // lightmap is genuinely A8R8G8B8 and the L8 theory is wrong.
    // D3D format numbers: L8=50, A8L8=51, R5G6B5=23, G16R16=34,
    // A8R8G8B8=21, DXT1=827611204, DXT5=894720068, ASTC4X4=1129599809.
    if (width >= 256 || height >= 256) {
        static std::mutex texCreateLogMutex;
        static std::unordered_set<uint64_t> texCreateLogged;
        const uint64_t key = (uint64_t(uint32_t(format)) << 32) |
                             (uint64_t(width) << 16) | uint64_t(height);
        std::lock_guard<std::mutex> lock(texCreateLogMutex);
        if (texCreateLogged.insert(key).second) {
            Metal_Log("texcreate fmt%u %ux%u", unsigned(format), width, height);
        }
    }
    HRESULT hr = Metal_Wrap(native, texture);
    if (SUCCEEDED(hr)) {
        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
        Metal_TextureSet().insert(*texture);
    }
    return hr;
}

HRESULT IDirect3DDevice9::CreateVolumeTexture(UINT width, UINT height, UINT depth, UINT levels, DWORD usage,
                                              D3DFORMAT format, D3DPOOL pool, IDirect3DVolumeTexture9 **texture, HANDLE *sharedHandle)
{
    (void)sharedHandle;
    if (!texture || width == 0 || height == 0 || depth == 0)
        return D3DERR_INVALIDCALL;
    MetalTexture *native = new(std::nothrow) MetalTexture;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = width;
    native->height = height;
    native->depth = depth;
    native->levels = levels ? levels : Metal_FullMipLevels(width, std::max(height, depth));
    native->faces = 1;
    native->usage = usage;
    native->pool = pool;
    native->isRenderTarget = (usage & D3DUSAGE_RENDERTARGET) != 0;
    native->isDepthStencil = (usage & D3DUSAGE_DEPTHSTENCIL) != 0;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    HRESULT hr = Metal_Wrap(native, texture);
    if (SUCCEEDED(hr)) {
        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
        Metal_TextureSet().insert(*texture);
    }
    return hr;
}

HRESULT IDirect3DDevice9::CreateCubeTexture(UINT edgeLength, UINT levels, DWORD usage, D3DFORMAT format,
                                            D3DPOOL pool, IDirect3DCubeTexture9 **texture, HANDLE *sharedHandle)
{
    (void)sharedHandle;
    if (!texture || edgeLength == 0)
        return D3DERR_INVALIDCALL;
    MetalTexture *native = new(std::nothrow) MetalTexture;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = edgeLength;
    native->height = edgeLength;
    native->depth = 6;
    native->levels = levels ? levels : Metal_FullMipLevels(edgeLength, edgeLength);
    native->faces = 6;
    native->usage = usage;
    native->pool = pool;
    native->isRenderTarget = (usage & D3DUSAGE_RENDERTARGET) != 0;
    native->isDepthStencil = (usage & D3DUSAGE_DEPTHSTENCIL) != 0;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    HRESULT hr = Metal_Wrap(native, texture);
    if (SUCCEEDED(hr)) {
        std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
        Metal_TextureSet().insert(*texture);
    }
    return hr;
}

HRESULT IDirect3DDevice9::CreateVertexBuffer(UINT length, DWORD usage, DWORD fvf, D3DPOOL pool,
                                             IDirect3DVertexBuffer9 **vb, HANDLE *sharedHandle)
{
    (void)fvf; (void)sharedHandle;
    if (!vb || length == 0)
        return D3DERR_INVALIDCALL;
    MetalBuffer *native = new(std::nothrow) MetalBuffer;
    if (!native)
        return E_OUTOFMEMORY;
    native->length = length;
    native->usage = usage;
    native->format = D3DFMT_VERTEXDATA;
    native->dynamic = (usage & D3DUSAGE_DYNAMIC) != 0;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    return Metal_Wrap(native, vb);
}

HRESULT IDirect3DDevice9::CreateIndexBuffer(UINT length, DWORD usage, D3DFORMAT format, D3DPOOL pool,
                                            IDirect3DIndexBuffer9 **ib, HANDLE *sharedHandle)
{
    (void)sharedHandle;
    if (!ib || length == 0)
        return D3DERR_INVALIDCALL;
    MetalBuffer *native = new(std::nothrow) MetalBuffer;
    if (!native)
        return E_OUTOFMEMORY;
    native->length = length;
    native->usage = usage;
    native->format = format;
    native->dynamic = (usage & D3DUSAGE_DYNAMIC) != 0;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    return Metal_Wrap(native, ib);
}

HRESULT IDirect3DDevice9::CreateRenderTarget(UINT width, UINT height, D3DFORMAT format, D3DMULTISAMPLE_TYPE multiSample,
                                             DWORD multiSampleQuality, int lockable, IDirect3DSurface9 **surface, HANDLE *sharedHandle)
{
    (void)multiSample; (void)multiSampleQuality; (void)lockable; (void)sharedHandle;
    if (!surface || width == 0 || height == 0)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = width;
    native->height = height;
    native->isDepth = Metal_FormatIsDepth(format);
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    native->usage = D3DUSAGE_RENDERTARGET;
    Metal_InitSurfaceTexture(native, native->device);
    return Metal_Wrap(native, surface);
}

HRESULT IDirect3DDevice9::CreateDepthStencilSurface(UINT width, UINT height, D3DFORMAT format, D3DMULTISAMPLE_TYPE multiSample,
                                                    DWORD multiSampleQuality, int discard, IDirect3DSurface9 **surface, HANDLE *sharedHandle)
{
    (void)multiSample; (void)multiSampleQuality; (void)discard; (void)sharedHandle;
    if (!surface || width == 0 || height == 0)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = width;
    native->height = height;
    native->isDepth = true;
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    native->usage = D3DUSAGE_DEPTHSTENCIL;
    Metal_InitSurfaceTexture(native, native->device);
    return Metal_Wrap(native, surface);
}

HRESULT IDirect3DDevice9::CreateOffscreenPlainSurface(UINT width, UINT height, D3DFORMAT format, D3DPOOL pool,
                                                      IDirect3DSurface9 **surface, HANDLE *sharedHandle)
{
    (void)pool; (void)sharedHandle;
    if (!surface || width == 0 || height == 0)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = format;
    native->width = width;
    native->height = height;
    native->isDepth = Metal_FormatIsDepth(format);
    native->device = Metal_DeviceState(this) ? Metal_DeviceState(this)->device : nil;
    native->usage = 0; // no D3DUSAGE_* for offscreen plain surfaces
    Metal_InitSurfaceTexture(native, native->device);
    return Metal_Wrap(native, surface);
}

HRESULT IDirect3DDevice9::CreateVertexDeclaration(const D3DVERTEXELEMENT9 *elements, IDirect3DVertexDeclaration9 **decl)
{
    if (!decl || !elements)
        return D3DERR_INVALIDCALL;
    MetalVertexDecl *native = new(std::nothrow) MetalVertexDecl;
    if (!native)
        return E_OUTOFMEMORY;
    unsigned count = 0;
    while (count < 64) {
        const D3DVERTEXELEMENT9 &e = elements[count];
        if (e.Stream == 0xFF && e.Type == D3DDECLTYPE_UNUSED)
            break;
        native->elements[count] = e;
        ++count;
    }
    native->count = count;
    {
        uint64_t h = Metal_Fnv1a(&count, sizeof(count));
        for (unsigned i = 0; i < count; ++i) {
            const D3DVERTEXELEMENT9 &e = native->elements[i];
            h = Metal_Fnv1a(&e.Stream, sizeof(e.Stream), h);
            h = Metal_Fnv1a(&e.Offset, sizeof(e.Offset), h);
            h = Metal_Fnv1a(&e.Type, sizeof(e.Type), h);
            h = Metal_Fnv1a(&e.Usage, sizeof(e.Usage), h);
            h = Metal_Fnv1a(&e.UsageIndex, sizeof(e.UsageIndex), h);
        }
        native->contentHash = h ? h : 1;
    }
    Metal_BuildVertexDescriptor(native);
    return Metal_Wrap(native, decl);
}

HRESULT IDirect3DDevice9::CreateVertexShader(const DWORD *function, IDirect3DVertexShader9 **shader)
{
    if (!shader || !function)
        return D3DERR_INVALIDCALL;
    MetalShader *native = new(std::nothrow) MetalShader;
    if (!native)
        return E_OUTOFMEMORY;
    native->isPixel = false;
    native->uniqueId = s_nextShaderId.fetch_add(1, std::memory_order_relaxed);
    native->version = function[0] & 0xFFFF; // 0x0300 for SM3
    native->bytecode = function; // borrowed from loadDef (not owned)
    native->bytecodeSize = 0;    // unknown here — the shader agent walks
                                 // the token stream to END to size it.
    MetalDeviceState *state = Metal_DeviceState(this);
    // ALLOCFIX: outside building/fill, do not compile at load time.
    if (!Metal_ArchiveFillActive()) { ++s_lazyDeferred; return Metal_Wrap(native, shader); }
    ++s_eagerCompiled;
    // Phase 2 (shadersum): time the compile at the call site — the
    // per-compile shadercompile: line lives in metal_shader.mm
    // (outside the phase-2 file set), so the totals are counted here.
    double vsT0 = CFAbsoluteTimeGetCurrent();
    bool vsOk = Metal_CompileShader(native, state ? state->device : nil);
    double vsMs = (CFAbsoluteTimeGetCurrent() - vsT0) * 1000.0;
    ++s_shaderCompiled;
    s_shaderTotalMs += vsMs;
    if (vsMs > s_shaderSlowestMs) { s_shaderSlowestMs = vsMs; s_shaderSlowestStage = "vs"; }
    if (!vsOk) {
        ++s_shaderFailed;
        native->compileFailed = true;
        Metal_Log("CreateVertexShader: compile FAILED (version %04x, bytecode %p) — draws with it are skipped",
                  native->version, (const void *)function);
    }
    return Metal_Wrap(native, shader);
}

HRESULT IDirect3DDevice9::CreatePixelShader(const DWORD *function, IDirect3DPixelShader9 **shader)
{
    if (!shader || !function)
        return D3DERR_INVALIDCALL;
    MetalShader *native = new(std::nothrow) MetalShader;
    if (!native)
        return E_OUTOFMEMORY;
    native->isPixel = true;
    native->uniqueId = s_nextShaderId.fetch_add(1, std::memory_order_relaxed);
    native->version = function[0] & 0xFFFF; // 0x0300 for SM3
    native->bytecode = function; // borrowed from loadDef (not owned)
    native->bytecodeSize = 0;    // unknown here — see CreateVertexShader.
    MetalDeviceState *state = Metal_DeviceState(this);
    // ALLOCFIX: outside building/fill, do not compile at load time.
    if (!Metal_ArchiveFillActive()) { ++s_lazyDeferred; return Metal_Wrap(native, shader); }
    ++s_eagerCompiled;
    // Phase 2 (shadersum): time the compile at the call site (see
    // CreateVertexShader above for why the totals live here).
    double psT0 = CFAbsoluteTimeGetCurrent();
    bool psOk = Metal_CompileShader(native, state ? state->device : nil);
    double psMs = (CFAbsoluteTimeGetCurrent() - psT0) * 1000.0;
    ++s_shaderCompiled;
    s_shaderTotalMs += psMs;
    if (psMs > s_shaderSlowestMs) { s_shaderSlowestMs = psMs; s_shaderSlowestStage = "ps"; }
    if (!psOk) {
        ++s_shaderFailed;
        native->compileFailed = true;
        Metal_Log("CreatePixelShader: compile FAILED (version %04x, bytecode %p) — draws with it are skipped",
                  native->version, (const void *)function);
    }
    return Metal_Wrap(native, shader);
}

HRESULT IDirect3DDevice9::CreateQuery(D3DQUERYTYPE type, IDirect3DQuery9 **query)
{
    if (!query)
        return D3DERR_INVALIDCALL;
    MetalQuery *native = new(std::nothrow) MetalQuery;
    if (!native)
        return E_OUTOFMEMORY;
    native->type = type;
    native->state = Metal_DeviceState(this);
#if METAL_OCCLUSION_QUERIES
    // OCCQ: create the visibility buffer at the first occlusion query
    // (r_init allocates sun queries before the calibration clear pass, so
    // the descriptor already carries it). Failure latches visBufferFailed
    // — hundreds of corona/superflare queries must not retry/log. Tests
    // the macro directly, not the ready-aware enabled() (circular).
    MetalDeviceState *state = native->state;
    if (type == D3DQUERYTYPE_OCCLUSION && state && state->device &&
        !state->visBuffer && !state->visBufferFailed) {
        const NSUInteger len = (NSUInteger)MetalDeviceState::kVisSlots * 8;
        id<MTLBuffer> buf = [state->device newBufferWithLength:len
                                                       options:MTLResourceStorageModeShared];
        if (buf && buf.contents) {
            buf.label = @"MetalVisResults";
            memset(buf.contents, 0, (size_t)len);
            state->visBuffer = buf;
            Metal_Log("occlusion: visibility buffer ready slots=%u",
                      (unsigned)MetalDeviceState::kVisSlots);
        } else {
            state->visBufferFailed = true;
            Metal_Log("occlusion: visibility buffer creation FAILED — always-visible stub stays");
        }
    }
#endif
    HRESULT hr = Metal_Wrap(native, query);
    if (hr == S_OK)
        native->facade = *query; // BOUNDFIX: open-query stack ref target
    return hr;
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — copies / readback
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::UpdateSurface(IDirect3DSurface9 *src, const RECT *srcRect, IDirect3DSurface9 *dst, const POINT *dstPoint)
{
    (void)src; (void)srcRect; (void)dst; (void)dstPoint;
    return D3D_OK; // No live UpdateSurface path needs a real copy yet.
}

HRESULT IDirect3DDevice9::UpdateTexture(IDirect3DBaseTexture9 *src, IDirect3DBaseTexture9 *dst)
{
    (void)src; (void)dst;
    return D3D_OK; // No live UpdateTexture path needs a real copy yet.
}

HRESULT IDirect3DDevice9::GetRenderTargetData(IDirect3DSurface9 *renderTarget, IDirect3DSurface9 *destSurface)
{
    // Real GPU->CPU blit path (metal_target.mm). NOTE: it may commit
    // state->cmdBuf and set it to nil (flush before readback) — the next
    // BeginRenderPass / Present creates a fresh command buffer.
    return Metal_GetRenderTargetData(Metal_DeviceState(this), renderTarget, destSurface);
}

HRESULT IDirect3DDevice9::StretchRect(IDirect3DSurface9 *src, const RECT *srcRect, IDirect3DSurface9 *dst,
                                      const RECT *dstRect, D3DTEXTUREFILTERTYPE filter)
{
    // Blit-encoder copy (metal_target.mm). Same-format, same-size only;
    // a scaled copy returns D3DERR_INVALIDCALL (the draw-based resolve
    // replaces it if profiling shows the blit on the hot path).
    return Metal_StretchRect(Metal_DeviceState(this), src, srcRect, dst, dstRect, filter);
}

HRESULT IDirect3DDevice9::ColorFill(IDirect3DSurface9 *surface, const RECT *rect, D3DCOLOR color)
{
    (void)surface; (void)rect; (void)color;
    // Declared, never called (DESIGN §1b).
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — render targets / scene
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::SetRenderTarget(DWORD renderTargetIndex, IDirect3DSurface9 *renderTarget)
{
    if (renderTargetIndex != 0)
        return D3DERR_INVALIDCALL; // No MRT (index always 0).
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    Metal_DrainDeferredReleases(); // BOUNDFIX
    if (state->renderTarget == renderTarget) {
        s_boundSame.fetch_add(1, std::memory_order_relaxed);
        return D3D_OK; // No change — no pass split. Sound: slot holds a ref.
    }
    // A GetSurfaceLevel surface whose parent texture was never uploaded
    // gets its GPU texture now (INTZ depth texture path).
    if (renderTarget) {
        MetalSurface *surf = Metal_Unwrap<MetalSurface>(renderTarget);
        if (surf && surf->parentTexture && !surf->tex)
            Metal_TextureEnsureGPU(surf->parentTexture);
    }
    // BOUNDFIX: AddRef new, store, end pass, invalidate, Release old
    // LAST (old must outlive EndRenderPass; not the plain BindSlot).
    if (renderTarget)
        renderTarget->AddRef();
    IDirect3DSurface9 *oldRT = state->renderTarget;
    state->renderTarget = renderTarget;
    s_boundReplace.fetch_add(1, std::memory_order_relaxed);
    // A render-pass change splits the frame (required by Metal): end the
    // current encoder; the next draw begins a new pass. The pipeline
    // depends on the RT format, so it is invalidated too.
    Metal_EndRenderPass(state);
    Metal_InvalidatePipeline(state);
    if (oldRT)
        oldRT->Release();
    return D3D_OK;
}

HRESULT IDirect3DDevice9::GetRenderTarget(DWORD renderTargetIndex, IDirect3DSurface9 **renderTarget)
{
    if (renderTargetIndex != 0 || !renderTarget)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    *renderTarget = state->renderTarget;
    if (*renderTarget)
        (*renderTarget)->AddRef();
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetDepthStencilSurface(IDirect3DSurface9 *depthStencil)
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    Metal_DrainDeferredReleases(); // BOUNDFIX
    if (state->depthStencil == depthStencil) {
        s_boundSame.fetch_add(1, std::memory_order_relaxed);
        return D3D_OK; // No change — no pass split. Sound: slot holds a ref.
    }
    if (depthStencil) {
        MetalSurface *surf = Metal_Unwrap<MetalSurface>(depthStencil);
        if (surf && surf->parentTexture && !surf->tex)
            Metal_TextureEnsureGPU(surf->parentTexture);
    }
    if (depthStencil)
        depthStencil->AddRef(); // BOUNDFIX: release old after EndRenderPass
    IDirect3DSurface9 *oldDS = state->depthStencil;
    state->depthStencil = depthStencil;
    s_boundReplace.fetch_add(1, std::memory_order_relaxed);
    Metal_EndRenderPass(state);
    Metal_InvalidatePipeline(state);
    if (oldDS)
        oldDS->Release();
    return D3D_OK;
}

HRESULT IDirect3DDevice9::GetDepthStencilSurface(IDirect3DSurface9 **depthStencil)
{
    if (!depthStencil)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    *depthStencil = state->depthStencil;
    if (*depthStencil)
        (*depthStencil)->AddRef();
    return D3D_OK;
}

HRESULT IDirect3DDevice9::BeginScene()
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    Metal_EnsureStateDefaults(state);
    state->inScene = true;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::EndScene()
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    state->inScene = false;
    // ENCODE192: keep the pass open across EndScene/BeginScene when
    // the next draw reuses the same attachments (per-view splits
    // flushed tile memory + re-encoded a pass every view). Hard
    // ends still happen on SetRenderTarget/SetDepthStencil/Clear/
    // blit/readback/Present/Reset/query-flush, and EnsureRenderPass
    // validates the attachments before reusing.
    if (state->encoder)
        state->encoderDeferredEnd = true;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::Clear(DWORD count, const D3DRECT *rects, DWORD flags, D3DCOLOR color, float z, DWORD stencil)
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    if (count > 0 && rects) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("Clear: rect clears are treated as a full clear (no scissor-rect clear path)");
        }
    }
    // Stash the clear for the next BeginRenderPass whose targets match
    // the ones current here (see Metal_EnsureRenderPass); if no draw
    // follows before Present, Present applies it. The current encoder
    // is ended so the next pass starts clean.
    s_pendingClearParams.clearColor = (flags & D3DCLEAR_TARGET) != 0;
    s_pendingClearParams.clearColorValue[0] = ((color >> 16) & 0xFF) / 255.0f; // R
    s_pendingClearParams.clearColorValue[1] = ((color >> 8) & 0xFF) / 255.0f;  // G
    s_pendingClearParams.clearColorValue[2] = (color & 0xFF) / 255.0f;         // B
    s_pendingClearParams.clearColorValue[3] = ((color >> 24) & 0xFF) / 255.0f; // A
    s_pendingClearParams.clearDepth = (flags & D3DCLEAR_ZBUFFER) != 0;
    s_pendingClearParams.clearDepthValue = z;
    s_pendingClearParams.clearStencil = (flags & D3DCLEAR_STENCIL) != 0;
    s_pendingClearParams.clearStencilValue = stencil;
    // BOUNDFIX: pending pair holds refs. AddRef the new pair BEFORE
    // releasing the replaced unconsumed pair (same-pointer re-Clear
    // must not transiently drop to the slot ref alone... it would be
    // safe, but this order is safe unconditionally).
    IDirect3DSurface9 *newRT = state->renderTarget;
    IDirect3DSurface9 *newDS = state->depthStencil;
    if (newRT)
        newRT->AddRef();
    if (newDS)
        newDS->AddRef();
    Metal_ClearPendingClear();
    s_pendingClearRT = newRT;
    s_pendingClearDS = newDS;
    s_pendingClearValid = true;
    Metal_EndRenderPass(state);
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetViewport(const D3DVIEWPORT9 *viewport)
{
    if (!viewport)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    state->viewport = *viewport;
    state->viewportSet = true;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::GetViewport(D3DVIEWPORT9 *viewport)
{
    if (!viewport)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    if (state->viewportSet) {
        *viewport = state->viewport;
        return D3D_OK;
    }
    viewport->X = 0;
    viewport->Y = 0;
    viewport->Width = state->backBufferWidth;
    viewport->Height = state->backBufferHeight;
    viewport->MinZ = 0.0f;
    viewport->MaxZ = 1.0f;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetRenderState(D3DRENDERSTATETYPE state, DWORD value)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    const unsigned idx = (unsigned)state;
    if (idx < 256 && s->renderState[idx] != value) {
        s->renderState[idx] = value;
        // ENCODE192: invalidate only the key this state feeds.
        bool pipe = Metal_RsFeedsPipeline(idx);
        bool ds = Metal_RsFeedsDepthStencil(idx);
        if (pipe) s->pipelineKey = 0;
        if (ds) s->depthStencilKey = 0;
        if (!pipe && !ds) ++s_encode192RsSkip;
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::GetRenderState(D3DRENDERSTATETYPE state, DWORD *value)
{
    if (!value)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    const unsigned idx = (unsigned)state;
    *value = (idx < 256) ? s->renderState[idx] : 0;
    return D3D_OK;
}

// Map a SetTexture / SetSamplerState stage to a boundTexture slot:
// 0..15 are pixel samplers; D3DVERTEXTEXTURESAMPLER0..3 (stages
// 257..260) are vertex samplers 16..19. Anything else is dropped.
unsigned Metal_TextureSlot(DWORD stage)
{
    if (stage < 16)
        return stage;
    if (stage >= kVertexSamplerStage0 && stage < kVertexSamplerStage0 + 4)
        return 16 + (stage - kVertexSamplerStage0);
    return 0xFFFFFFFFu;
}

HRESULT IDirect3DDevice9::SetTexture(DWORD stage, IDirect3DBaseTexture9 *texture)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    const unsigned slot = Metal_TextureSlot(stage);
    if (slot < 20) {
        Metal_BindSlot(s->boundTexture[slot], texture); // BOUNDFIX
        return D3D_OK;
    }
    static bool logged = false;
    if (!logged) {
        logged = true;
        Metal_Log("SetTexture: stage %u is not a pixel/vertex sampler slot, dropped", stage);
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetTextureStageState(DWORD stage, D3DTEXTURESTAGESTATETYPE type, DWORD value)
{
    (void)stage; (void)type; (void)value;
    return D3D_OK; // Fixed-function stage state is unused.
}

HRESULT IDirect3DDevice9::SetSamplerState(DWORD sampler, D3DSAMPLERSTATETYPE type, DWORD value)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    const unsigned slot = Metal_TextureSlot(sampler);
    if (slot < 20 && (unsigned)type < 32) {
        s->samplerState[slot][(unsigned)type] = value;
        return D3D_OK;
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetScissorRect(const RECT *rect)
{
    if (!rect)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    s->scissor = *rect;
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — draws
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::DrawPrimitive(D3DPRIMITIVETYPE type, UINT startVertex, UINT primitiveCount)
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    ++s_frameDrawPrimCalls; // diag: calls reaching the backend (before any early return)
    if (type != D3DPT_TRIANGLEFAN) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawPrimitive: primitive type %d is not TRIANGLEFAN, skipping", (int)type);
        }
        return D3D_OK;
    }
    if (primitiveCount == 0)
        return D3D_OK;
    Metal_HitCensusNote(state, (INT)startVertex, 0, primitiveCount, 1);
    // TRIANGLEFAN (MJPEG video quad only): convert the fan to a triangle
    // list in a scratch index buffer — triangles (0,i,i+1) for
    // i = 1..primitiveCount, i.e. primitiveCount*3 indices.
    const unsigned indexCount = primitiveCount * 3;
    if (indexCount > s_fanIndexCap) {
        id<MTLBuffer> buf = [state->device newBufferWithLength:(NSUInteger)indexCount * 2
                                                       options:MTLResourceStorageModeShared];
        if (!buf)
            return D3D_OK;
        buf.label = @"MetalFanIndex";
        if (s_fanIndexBuf) // P8: replaced scratch leaves the total
            g_metalMemBufBytes.fetch_sub((uint64_t)s_fanIndexBuf.allocatedSize,
                                         std::memory_order_relaxed);
        g_metalMemBufBytes.fetch_add((uint64_t)buf.allocatedSize,
                                     std::memory_order_relaxed); // P8
        s_fanIndexBuf = buf;
        s_fanIndexCap = indexCount;
    }
    uint16_t *indices = (uint16_t *)[s_fanIndexBuf contents];
    for (unsigned i = 1; i <= primitiveCount; ++i) {
        indices[(i - 1) * 3 + 0] = 0;
        indices[(i - 1) * 3 + 1] = (uint16_t)i;
        indices[(i - 1) * 3 + 2] = (uint16_t)(i + 1);
    }
    if (!Metal_SetupDrawState(state))
        return D3D_OK;
    if (!Metal_BindVertexBuffers(state, startVertex)) {
        ++s_frameSkipped;
        return D3D_OK;
    }
    [state->encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                               indexCount:indexCount
                                indexType:MTLIndexTypeUInt16
                              indexBuffer:s_fanIndexBuf
                        indexBufferOffset:0
                            instanceCount:1
                               baseVertex:0
                               baseInstance:0];
    ++s_frameDraws;
    // HITVEIL4 sweep (same class): decl carries COLOR but the bound
    // VS never reads it (reflection) — colour silently dropped.
    // Once per material+tech, capped set; log-only.
    {
        MetalVertexDecl *swDecl = state->vertexDecl
            ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
        MetalShader *swVs = state->vertexShader
            ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
        if (swDecl && swVs && swVs->compiled && !swVs->colorIn
            && g_metalCurrentMaterialName) {
            bool declHasColor = false;
            for (unsigned i = 0; i < swDecl->count && i < 64; ++i)
                if (swDecl->elements[i].Usage == D3DDECLUSAGE_COLOR) { declHasColor = true; break; }
            if (declHasColor) {
                static std::unordered_set<uint64_t> s_colorDropSeen;
                uint64_t key = Metal_Fnv1a(g_metalCurrentMaterialName,
                                           strlen(g_metalCurrentMaterialName));
                key = Metal_Fnv1a(&g_metalCurrentTechType, sizeof(g_metalCurrentTechType), key);
                if (s_colorDropSeen.size() < 256 && s_colorDropSeen.insert(key).second)
                    IOS_DiagSummary("colordrop",
                        "colordrop: mat=%s tech=%d declHasColor=1 vsColorIn=0 frame=%u",
                        g_metalCurrentMaterialName, g_metalCurrentTechType, s_frameIndex);
            }
        }
    }
    Metal_NoteDrawTarget(state);
    return D3D_OK;
}

// VIDFIX1 white-flash envelope (vidA): coverage-gated, time-based.
// Ramp 3/s, hold peak <=0.25s, decay 3/s, latch spent while authored
// target >0.5; re-arm target<0.05 or absent >1.5s. Authored fade-out
// followed immediately (presented=min(envelope,target)). Clone DIP
// verts into scratch VB ring, bind clone for this draw only; shared
// dynamic VB never mutated. Called BEFORE drawIndexedPrimitives.
static void Metal_FlashEnvelopePrepare(MetalDeviceState *state, INT baseVertexIndex,
                                       UINT startIndex, UINT primCount) {
    // FLASHCINE (logs-1428 proven): white flash is NOT a white fade
    // quad (zero flashenv, compareprobe only cinematic) nor clear:
    // cuba_load frame1 yMean=230 neutral, cinematic quad fullscreen
    // tech4 blend src5/dst6 over black backing, presented 0.877 vs
    // resolved 0.185 draws=6 -- authored near-white first frame
    // appearing in one frame after black/fallback planes = flash.
    // Fix: same envelope, cinematic quad alpha ramps in 3/s
    // (~333ms fade-in), then stays authored. Revert rule: if eyes
    // still flash, remove cinematic from this gate, no stacking.
    const bool isCine = g_metalCurrentMaterialName
        && strcmp(g_metalCurrentMaterialName, "cinematic") == 0;
    if (isCine) { // CUTEXIT245 logging only: cinematic picture drawn
        s_cineDraws245.fetch_add(1, std::memory_order_relaxed);
        s_cineLastDraw245.store(CFAbsoluteTimeGetCurrent(),
                                std::memory_order_relaxed);
    }
    if (g_metalCurrentTechType != 4 || !g_metalCurrentMaterialName
        || (!isCine && strcmp(g_metalCurrentMaterialName, "white") != 0)
        || primCount < 2 || primCount > 4
        || (state->renderTarget
            && Metal_Unwrap<MetalSurface>(state->renderTarget) != Metal_BackbufferSurface(state))
        || !state->viewportSet
        || state->viewport.Width * 2 < state->backBufferWidth)
        return;
    MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    int colOff = -1, posOff = -1, posType = -1;
    if (decl) for (unsigned i = 0; i < decl->count && i < 64; ++i) {
        const D3DVERTEXELEMENT9 &e = decl->elements[i];
        if (e.Stream != 0) continue;
        if (e.Usage == D3DDECLUSAGE_COLOR && colOff < 0) colOff = e.Offset;
        if ((e.Usage == D3DDECLUSAGE_POSITION || e.Usage == D3DDECLUSAGE_POSITIONT) && posOff < 0) {
            posOff = e.Offset; posType = e.Type;
        }
    }
    if (colOff < 0 || posOff < 0 || !state->streamSource[0] || !state->streamStride[0])
        return;
    MetalBuffer *vb = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
    if (!vb || !vb->buf || !vb->buf.contents) return;
    MetalBuffer *ib = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
    unsigned stride = state->streamStride[0];
    unsigned vcount = primCount * 3;
    unsigned whiteVerts = 0, whiteCol = 0;
    unsigned minVert = 0xffffffffu, maxVert = 0;
    float minX = 1e30f, maxX = -1e30f, minY = 1e30f, maxY = -1e30f;
    for (unsigned vi = 0; vi < vcount; ++vi) {
        unsigned vertIdx = vi;
        if (ib && ib->buf && ib->buf.contents) {
            size_t ioff = ((size_t)startIndex + vi) * 2;
            if (ioff + 2 > ib->buf.length) return;
            unsigned short idx; memcpy(&idx, (const char*)ib->buf.contents + ioff, 2);
            vertIdx = idx;
        }
        unsigned absVert = (unsigned)((baseVertexIndex > 0 ? baseVertexIndex : 0) + (int)vertIdx);
        size_t base = (size_t)state->streamOffset[0] + (size_t)absVert * stride;
        if (base + stride > vb->buf.length) return;
        unsigned c; memcpy(&c, (const char*)vb->buf.contents + base + colOff, 4);
        if ((c & 0x00ffffffu) != 0x00ffffffu || ((c >> 24) & 0xff) == 0) continue;
        ++whiteVerts; whiteCol = c;
        if (absVert < minVert) minVert = absVert;
        if (absVert > maxVert) maxVert = absVert;
        if (posType == D3DDECLTYPE_FLOAT2 || posType == D3DDECLTYPE_FLOAT3 || posType == D3DDECLTYPE_FLOAT4) {
            float xy[2]; memcpy(xy, (const char*)vb->buf.contents + base + posOff, 8);
            if (xy[0] < minX) minX = xy[0]; if (xy[0] > maxX) maxX = xy[0];
            if (xy[1] < minY) minY = xy[1]; if (xy[1] > maxY) maxY = xy[1];
        }
    }
    if (whiteVerts < 3) return;
    float target = ((whiteCol >> 24) & 0xff) / 255.0f;
    // Coverage from POSITION bbox: pixel-space (tess 2D) or NDC.
    float coverage = 0;
    float bw = maxX - minX, bh = maxY - minY;
    if (bw > 0 && bh > 0) {
        if (minX >= -2.5f && maxX <= 2.5f && minY >= -2.5f && maxY <= 2.5f) {
            if (minX <= 0 && maxX >= 0 && minY <= 0 && maxY >= 0)
                coverage = fminf(bw / 2.0f, 1.0f) * fminf(bh / 2.0f, 1.0f);
        } else {
            float vpW = state->viewport.Width ? (float)state->viewport.Width : (float)state->backBufferWidth;
            float vpH = state->viewport.Height ? (float)state->viewport.Height : (float)state->backBufferHeight;
            if (vpW > 0 && vpH > 0 && minX <= vpW * 0.5f && maxX >= vpW * 0.5f
                && minY <= vpH * 0.5f && maxY >= vpH * 0.5f)
                coverage = fminf(bw / vpW, 1.0f) * fminf(bh / vpH, 1.0f);
            // FLASHGATE: authored fade quad arrives in 640x480 virtual
            // UI coords vs 1624x750 viewport -> coverage ~0.25, envelope
            // never entered (zero flashenv lines in all logs). Normalize
            // against virtual space too; UI strips (h~26) cannot pass.
            if (bw > 576.0f && bh > 432.0f && bw < 900.0f && bh < 700.0f)
                coverage = fmaxf(coverage, fminf(bw / 640.0f, 1.0f) * fminf(bh / 480.0f, 1.0f));
        }
    }
    double now = CFAbsoluteTimeGetCurrent();
    if (coverage <= 0.9f) {
        static double s_flashQuadLog = 0;
        if (now - s_flashQuadLog >= 1.0) {
            s_flashQuadLog = now;
            IOS_DiagNote("flashquad: coverage=%.3f prims=%u target=%.3f bbox=(%.1f,%.1f)-(%.1f,%.1f) gated=0 log-only",
                         coverage, primCount, target, minX, minY, maxX, maxY);
        }
        return;
    }
    if (s_flash.active && now - s_flash.lastSeen > 1.5)
        Metal_FlashEmitVerdict("absent>1.5s-before-new");
    if (!s_flash.active) {
        s_flash = FlashEpisode();
        s_flash.active = true; s_flash.cine = isCine;
        s_flash.start = now; s_flash.lastUpdate = now;
        snprintf(s_flash.mat323, sizeof(s_flash.mat323), "%s", g_metalCurrentMaterialName ? g_metalCurrentMaterialName : "?"); s_flash.frame323 = s_frameIndex;
        const char *ctx = "menu";
        Metal_CurrentMapAndContext(s_flash.map, sizeof(s_flash.map), &ctx);
        snprintf(s_flash.ctx, sizeof(s_flash.ctx), "%s", ctx);
    }
    double dt = now - s_flash.lastUpdate;
    if (dt < 0) dt = 0; if (dt > 10.0) dt = 10.0;
    if (s_flash.presented >= 0.99f) s_flash.fullWhiteMs += dt * 1000.0;
    if (target > 0.5f) s_flash.authoredHoldMs += dt * 1000.0;
    float peakTarget = fminf(target, 1.0f);
    if (isCine) {
        // Ramp-in only: never decay/spent (would black the video).
        s_flash.presented = fminf(peakTarget, s_flash.presented + 3.0f * (float)dt);
        s_flash.phase = s_flash.presented >= peakTarget - 0.0001f ? 1 : 0;
    } else if (target < 0.05f) {
        s_flash.presented = fminf(s_flash.presented, target);
        s_flash.spent = false; s_flash.phase = 0;
    } else if (s_flash.spent) {
        s_flash.phase = 2;
        s_flash.presented = fmaxf(0.0f, s_flash.presented - 3.0f * (float)dt);
    } else if (s_flash.phase == 1) {
        if (now - s_flash.holdStart >= 0.25) {
            s_flash.phase = 2; s_flash.spent = true;
            s_flash.presented = fmaxf(0.0f, s_flash.presented - 3.0f * (float)dt);
        }
    } else {
        s_flash.presented = fminf(peakTarget, s_flash.presented + 3.0f * (float)dt);
        if (s_flash.presented >= peakTarget - 0.0001f && target > 0.5f) {
            s_flash.phase = 1; s_flash.holdStart = now;
        }
    }
    if (s_flash.presented > target) s_flash.presented = target; // authored fade-out immediate
    if (s_flash.presented > s_flash.peak) s_flash.peak = s_flash.presented;
    s_flash.target = target; s_flash.coverage = coverage;
    s_flash.lastSeen = now; s_flash.lastUpdate = now; ++s_flash.frames;
    // ENCODE192: was an unthrottled diag file write every frame of
    // a flash/cinematic episode on the render thread.
    if (isCine && (s_frameIndex % 120) == 0) // fix313 flashenv throttle, no duplicate white+cine pair
        IOS_DiagNote("flashenv: frame=%u cine=%d target=%.3f presented=%.3f coverage=%.3f phase=%d spent=%d fullWhiteMs=%.0f",
                     s_frameIndex, isCine ? 1 : 0, target, s_flash.presented, coverage, s_flash.phase,
                     s_flash.spent ? 1 : 0, s_flash.fullWhiteMs);
    unsigned presentedA = (unsigned)(s_flash.presented * 255.0f + 0.5f);
    if (presentedA == ((whiteCol >> 24) & 0xff)) return;
    // Scratch clone: dest offset = absVert*stride, bind offset 0.
    size_t bytes = (size_t)(maxVert + 1) * stride;
    if (bytes == 0 || bytes > 8 * 1024 * 1024) {
        IOS_DiagNote("flashenv: scratch too big bytes=%zu presented=authored", bytes);
        return;
    }
    static id<MTLBuffer> s_scratch[4] = {nil, nil, nil, nil};
    static size_t s_scratchCap[4] = {0, 0, 0, 0};
    static unsigned s_scratchIdx = 0;
    unsigned slot = (s_scratchIdx++) & 3;
    if (!s_scratch[slot] || s_scratchCap[slot] < bytes) {
        id<MTLBuffer> buf = [state->device newBufferWithLength:bytes
                                                       options:MTLResourceStorageModeShared];
        if (!buf) return;
        buf.label = @"MetalFlashScratch";
        s_scratch[slot] = buf; s_scratchCap[slot] = bytes;
    }
    char *dst = (char*)s_scratch[slot].contents;
    const char *src = (const char*)vb->buf.contents;
    for (unsigned vi = 0; vi < vcount; ++vi) {
        unsigned vertIdx = vi;
        if (ib && ib->buf && ib->buf.contents) {
            size_t ioff = ((size_t)startIndex + vi) * 2;
            unsigned short idx; memcpy(&idx, (const char*)ib->buf.contents + ioff, 2);
            vertIdx = idx;
        }
        unsigned absVert = (unsigned)((baseVertexIndex > 0 ? baseVertexIndex : 0) + (int)vertIdx);
        size_t srcOff = (size_t)state->streamOffset[0] + (size_t)absVert * stride;
        size_t dstOff = (size_t)absVert * stride;
        memcpy(dst + dstOff, src + srcOff, stride);
        unsigned c; memcpy(&c, dst + dstOff + colOff, 4);
        if ((c & 0x00ffffffu) == 0x00ffffffu) {
            c = (presentedA << 24) | 0x00ffffffu;
            memcpy(dst + dstOff + colOff, &c, 4);
        }
    }
    Metal_EncCacheCheck(state->encoder); Metal_BindBufferCached(state->encoder, true, s_scratch[slot], 0, 0); // PHASE190
}

// HITADD (logs-0421 presented frame): stock veil alpha 0.702,
// SRCALPHA/INVSRCALPHA deletes 70% of scene; presented min RGB
// (0.167,0.026,0.028) = dark red/black, cannot see. Alpha caps
// failed Hamza eyes and were reverted. Single change: veil draw
// blend dst INVSRCALPHA -> ONE (additive): adds alpha*0.2 red,
// scene retained 100%, never darkens. If his eyes say not fixed,
// dst returns to INVSRCALPHA (revert rule).
static bool Metal_HitVeilSignature(MetalDeviceState *state, INT baseVertexIndex,
                                   UINT startIndex, UINT primCount) {
    if (g_metalCurrentTechType != 4 || !g_metalCurrentMaterialName
        || strcmp(g_metalCurrentMaterialName, "white") != 0
        || primCount < 2 || primCount > 4
        || (state->renderTarget
            && Metal_Unwrap<MetalSurface>(state->renderTarget) != Metal_BackbufferSurface(state))
        || !state->viewportSet
        || state->viewport.Width * 2 < state->backBufferWidth)
        return false;
    if (state->renderState[D3DRS_SRCBLEND] != D3DBLEND_SRCALPHA
        || state->renderState[D3DRS_DESTBLEND] != D3DBLEND_INVSRCALPHA)
        return false;
    MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    int colOff = -1;
    if (decl) for (unsigned i = 0; i < decl->count && i < 64; ++i)
        if (decl->elements[i].Usage == D3DDECLUSAGE_COLOR) { colOff = decl->elements[i].Offset; break; }
    if (colOff < 0 || !state->streamSource[0] || !state->streamStride[0]) return false;
    MetalBuffer *vb = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
    if (!vb || !vb->buf || !vb->buf.contents) return false;
    MetalBuffer *ib = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
    unsigned sig = 0;
    for (unsigned vi = 0; vi < primCount * 3; ++vi) {
        unsigned vertIdx = vi;
        if (ib && ib->buf && ib->buf.contents) {
            size_t ioff = ((size_t)startIndex + vi) * 2;
            if (ioff + 2 > ib->buf.length) break;
            unsigned short idx; memcpy(&idx, (const char*)ib->buf.contents + ioff, 2);
            vertIdx = idx;
        }
        size_t off = (size_t)state->streamOffset[0]
            + (size_t)((baseVertexIndex > 0 ? baseVertexIndex : 0) + vertIdx) * state->streamStride[0]
            + (size_t)colOff;
        if (off + 4 > vb->buf.length) break;
        unsigned c; memcpy(&c, (const char *)vb->buf.contents + off, 4);
        unsigned A=(c>>24)&0xff, R=(c>>16)&0xff, G=(c>>8)&0xff, B=c&0xff;
        if (A > 0 && R >= 0x28 && R <= 0x40 && G <= 0x08 && B <= 0x08) ++sig;
    }
    return sig >= 3;
}

// HITCENSUS (probe-decisive, NOT a fix claim): logs-1302 veil kill
// PASSed grey presMin 0.09 yet Hamza eyes say hit still dark ->
// another fullscreen draw darkens neutrally (black quad vbCol
// 0xff000000/0x4d000000 seen white-tech4 prims=2 in temple).
// Census ALL small backbuffer draws (any mat/tech/blend, DIP +
// DrawPrimitive fan + UP strip) while hit active / 2s after peak,
// deduped, emitted at verdict. Shellshock blur/flash, vision film,
// frame overlay, fades all land here if they draw.
} // namespace kisak_d3d9
namespace {
void Metal_HitCensusNote(MetalDeviceState *state, INT baseVertexIndex,
                                UINT startIndex, UINT primCount, int path) {
    if (primCount == 0 || primCount > 8) return;
    if (!s_hitActive && CFAbsoluteTimeGetCurrent() - s_hitPeakTime > 2.0) return;
    if (state->renderTarget
        && Metal_Unwrap<MetalSurface>(state->renderTarget) != Metal_BackbufferSurface(state))
        return;
    unsigned vbCol = 0xDEADBEEF;
    if (path == 0) {
        MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
        int colOff = -1;
        if (decl) for (unsigned i = 0; i < decl->count && i < 64; ++i)
            if (decl->elements[i].Usage == D3DDECLUSAGE_COLOR) { colOff = decl->elements[i].Offset; break; }
        if (colOff >= 0 && state->streamSource[0] && state->streamStride[0]) {
            MetalBuffer *vb = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
            MetalBuffer *ib = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
            unsigned vertIdx = 0;
            if (ib && ib->buf && ib->buf.contents && ((size_t)startIndex * 2) + 2 <= ib->buf.length) {
                unsigned short idx; memcpy(&idx, (const char*)ib->buf.contents + (size_t)startIndex * 2, 2);
                vertIdx = idx;
            }
            if (vb && vb->buf && vb->buf.contents) {
                size_t off = (size_t)state->streamOffset[0]
                    + (size_t)((baseVertexIndex > 0 ? baseVertexIndex : 0) + vertIdx) * state->streamStride[0]
                    + (size_t)colOff;
                if (off + 4 <= vb->buf.length) memcpy(&vbCol, (const char*)vb->buf.contents + off, 4);
            }
        }
    }
    // HITCENSUS2 (logs-1322): census DID run (ios-diag 98 lines) but
    // prims<=8 captured world geometry, 48-cap filled before HUD,
    // veil never listed, overflow 1358. Filter to fullscreen-ish
    // coverage via POSITION bbox; keep hit mats regardless.
    float cov = 0, bx0 = 0, by0 = 0, bx1 = 0, by1 = 0;
    if (path == 0) {
        MetalVertexDecl *decl2 = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
        int posOff = -1;
        if (decl2) for (unsigned i = 0; i < decl2->count && i < 64; ++i)
            if (decl2->elements[i].Usage == D3DDECLUSAGE_POSITION) { posOff = decl2->elements[i].Offset; break; }
        if (posOff >= 0 && state->streamSource[0] && state->streamStride[0]) {
            MetalBuffer *vb2 = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
            MetalBuffer *ib2 = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
            if (vb2 && vb2->buf && vb2->buf.contents) {
                bool first = true;
                unsigned nv = primCount * 3; if (nv > 24) nv = 24;
                for (unsigned vi = 0; vi < nv; ++vi) {
                    unsigned vertIdx = vi;
                    if (ib2 && ib2->buf && ib2->buf.contents) {
                        size_t ioff = ((size_t)startIndex + vi) * 2;
                        if (ioff + 2 > ib2->buf.length) break;
                        unsigned short idx; memcpy(&idx, (const char*)ib2->buf.contents + ioff, 2);
                        vertIdx = idx;
                    }
                    size_t off = (size_t)state->streamOffset[0]
                        + (size_t)((baseVertexIndex > 0 ? baseVertexIndex : 0) + vertIdx) * state->streamStride[0]
                        + (size_t)posOff;
                    if (off + 8 > vb2->buf.length) break;
                    float xy[2]; memcpy(xy, (const char*)vb2->buf.contents + off, 8);
                    if (first) { bx0 = bx1 = xy[0]; by0 = by1 = xy[1]; first = false; }
                    else { if (xy[0]<bx0)bx0=xy[0]; if (xy[0]>bx1)bx1=xy[0]; if (xy[1]<by0)by0=xy[1]; if (xy[1]>by1)by1=xy[1]; }
                }
                float vw = state->viewportSet ? (float)state->viewport.Width : 0;
                float vh = state->viewportSet ? (float)state->viewport.Height : 0;
                if (vw > 0 && vh > 0) {
                    float bw = bx1 - bx0, bh = by1 - by0;
                    if (bw <= 4.0f && bh <= 4.0f) cov = (bw * 0.5f) * (bh * 0.5f); // NDC
                    else cov = (bw / vw) * (bh / vh); // screen coords
                }
            }
        }
    }
    const char *mat = g_metalCurrentMaterialName ? g_metalCurrentMaterialName : "?";
    if (!strcmp(mat, "feedbackblend")) ++s_hitFeedbackDraws; // HITFBKILL
    bool hitMat = !strcmp(mat, "white") || !strcmp(mat, "hit_direction");
    if (path == 0 && cov < 0.20f && !hitMat) return;
    if (path != 0 && g_metalCurrentTechType != 4 && !hitMat) return;
    unsigned src = unsigned(state->renderState[D3DRS_SRCBLEND]);
    unsigned dst = unsigned(state->renderState[D3DRS_DESTBLEND]);
    for (unsigned i = 0; i < s_hitCensusCount; ++i) {
        HitCensusEntry &e = s_hitCensus[i];
        if (e.tech == g_metalCurrentTechType && e.prims == primCount && e.path == path
            && e.src == src && e.dst == dst && e.vbCol == vbCol && !strcmp(e.mat, mat)) {
            ++e.count; return;
        }
    }
    if (s_hitCensusCount >= 48) { ++s_hitCensusOverflow; return; }
    HitCensusEntry &e = s_hitCensus[s_hitCensusCount++];
    snprintf(e.mat, sizeof(e.mat), "%s", mat);
    e.tech = g_metalCurrentTechType; e.prims = primCount; e.path = path;
    e.blendEn = unsigned(state->renderState[D3DRS_ALPHABLENDENABLE]);
    e.src = src; e.dst = dst;
    e.cw = unsigned(state->renderState[D3DRS_COLORWRITEENABLE]);
    e.vbCol = vbCol;
    e.vpW = state->viewportSet ? (unsigned)state->viewport.Width : 0;
    e.vpH = state->viewportSet ? (unsigned)state->viewport.Height : 0;
    e.count = 1; e.firstFrame = s_frameIndex; e.cov = cov; e.bx0 = bx0; e.by0 = by0; e.bx1 = bx1; e.by1 = by1;
    unsigned A=(vbCol>>24)&0xff, R=(vbCol>>16)&0xff, G=(vbCol>>8)&0xff, B=vbCol&0xff;
    if (vbCol != 0xDEADBEEF && R <= 0x10 && G <= 0x10 && B <= 0x10 && A > 0) {
        float a = A / 255.0f;
        if (a > s_hitCensusBlackA) s_hitCensusBlackA = a;
    }
}

} // namespace
namespace kisak_d3d9 {
HRESULT IDirect3DDevice9::DrawIndexedPrimitive(D3DPRIMITIVETYPE type, INT baseVertexIndex, UINT minVertexIndex,
                                               UINT numVertices, UINT startIndex, UINT primCount)
{
    (void)minVertexIndex; (void)numVertices; // validation hints only
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    ++s_frameDipCalls; // diag: calls reaching the backend (before any early return)
    if (type != D3DPT_TRIANGLELIST) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawIndexedPrimitive: primitive type %d is not TRIANGLELIST, skipping", (int)type);
        }
        return D3D_OK;
    }
    if (primCount == 0)
        return D3D_OK;
    // The single funnel (R_DrawSurfs -> R_DrawIndexedPrimitive): always
    // TRIANGLELIST, 16-bit indices.
    // HITCENSUS: HITKILL didn't work (logs-1302 PASS grey presMin
    // 0.09, eyes govern) -> kill removed, stock veil draws again.
    // Census every small backbuffer draw in the hit window instead.
    Metal_HitCensusNote(state, baseVertexIndex, startIndex, primCount, 0);
    (void)Metal_HitVeilSignature;
    if (!Metal_SetupDrawState(state))
        return D3D_OK;
    if (!Metal_BindVertexBuffers(state, 0)) {
        ++s_frameSkipped;
        return D3D_OK;
    }
    MetalBuffer *ib = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
    if (!ib || !ib->buf) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawIndexedPrimitive: no GPU index buffer, skipping draw");
        }
        ++s_frameSkipped;
        return D3D_OK;
    }
    Metal_FlashEnvelopePrepare(state, baseVertexIndex, startIndex, primCount); // FLASHGATE re-enable, virtual-coords coverage
    [state->encoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                               indexCount:(NSUInteger)primCount * 3
                                indexType:MTLIndexTypeUInt16
                              indexBuffer:ib->buf
                        indexBufferOffset:(NSUInteger)startIndex * 2
                            instanceCount:1
                               baseVertex:(NSInteger)baseVertexIndex
                               baseInstance:0];
    ++s_frameDraws;
    // PROBES1 P7 (skydraw): consume an armed skybox probe on the
    // first DIP after the arm, same frame only. <=1/s. Log-only.
    if (s_skyArmed) {
        s_skyArmed = false;
        s_beam371[6].fetch_add(1,std::memory_order_relaxed);
        { IOSMetalDrawSnapshot snap371; if(s_skyArmFrame==s_frameIndex && IOS_MetalDrawSnapshot(&snap371)){
            double m371=0; for(int r371=0;r371<4;r371++){double a371=fabs((double)snap371.vsConst[22][r371]); if(a371>m371)m371=a371; a371=fabs((double)snap371.vsConst[56][r371]); if(a371>m371)m371=a371;}
            unsigned g371=(m371>1e6||!isfinite(m371))?1:0; //372 zero constants are legit, tiny-max false garbage in 370/371 removed
            s_beam371[0].fetch_add(1,std::memory_order_relaxed);
            s_beam371[g371?1:2].fetch_add(1,std::memory_order_relaxed);
            unsigned l371=m371>1?(unsigned)log10(m371):0; unsigned p371=s_beam371[3].load(std::memory_order_relaxed);
            if(l371>p371)s_beam371[3].store(l371,std::memory_order_relaxed);
            s_beam371[4].store(s_frameIndex,std::memory_order_relaxed); s_beam371[5].store(g371,std::memory_order_relaxed);
            if(g371){s_beam371[7].fetch_add(1,std::memory_order_relaxed); snprintf(s_beam371Mat,sizeof(s_beam371Mat),"%s",s_skyArmMat);} } }
        static double s_skyLastEmit = 0;
        double skyNow = CFAbsoluteTimeGetCurrent();
        if (s_skyArmFrame == s_frameIndex && skyNow - s_skyLastEmit >= 1.0) {
            s_skyLastEmit = skyNow;
            IOSMetalDrawSnapshot snap;
            if (IOS_MetalDrawSnapshot(&snap)) {
                IOS_DiagSummary("skydraw",
                    "skydraw1: frame=%u mat=%s tech=%d pass=%d decl=%d stride=%u off=%u baseVertex=%d startIndex=%u idx=%u effBase=%u vsC0=(%.4g,%.4g,%.4g,%.4g) vsC1=(%.4g,%.4g,%.4g,%.4g) vsC2=(%.4g,%.4g,%.4g,%.4g) vsC3=(%.4g,%.4g,%.4g,%.4g) vsC22=(%.4g,%.4g,%.4g,%.4g) vsC23=(%.4g,%.4g,%.4g,%.4g) vsC36=(%.4g,%.4g,%.4g,%.4g) vsC37=(%.4g,%.4g,%.4g,%.4g) vsC56=(%.4g,%.4g,%.4g,%.4g) vsC64=(%.4g,%.4g,%.4g,%.4g) vsC65=(%.4g,%.4g,%.4g,%.4g) vsC66=(%.4g,%.4g,%.4g,%.4g) vsC67=(%.4g,%.4g,%.4g,%.4g)",
                    s_frameIndex, s_skyArmMat, s_skyArmTech, s_skyArmPass, s_skyArmDecl,
                    snap.streamStride0, snap.streamOffset0,
                    (int)baseVertexIndex, (unsigned)startIndex,
                    (unsigned)primCount * 3u,
                    snap.streamOffset0 + (unsigned)(baseVertexIndex > 0 ? baseVertexIndex : 0) * snap.streamStride0,
                    snap.vsConst[0][0], snap.vsConst[0][1], snap.vsConst[0][2], snap.vsConst[0][3],
                    snap.vsConst[1][0], snap.vsConst[1][1], snap.vsConst[1][2], snap.vsConst[1][3],
                    snap.vsConst[2][0], snap.vsConst[2][1], snap.vsConst[2][2], snap.vsConst[2][3],
                    snap.vsConst[3][0], snap.vsConst[3][1], snap.vsConst[3][2], snap.vsConst[3][3],
                    snap.vsConst[22][0], snap.vsConst[22][1], snap.vsConst[22][2], snap.vsConst[22][3],
                    snap.vsConst[23][0], snap.vsConst[23][1], snap.vsConst[23][2], snap.vsConst[23][3],
                    snap.vsConst[36][0], snap.vsConst[36][1], snap.vsConst[36][2], snap.vsConst[36][3],
                    snap.vsConst[37][0], snap.vsConst[37][1], snap.vsConst[37][2], snap.vsConst[37][3],
                    snap.vsConst[56][0], snap.vsConst[56][1], snap.vsConst[56][2], snap.vsConst[56][3],
                    snap.vsConst[64][0], snap.vsConst[64][1], snap.vsConst[64][2], snap.vsConst[64][3],
                    snap.vsConst[65][0], snap.vsConst[65][1], snap.vsConst[65][2], snap.vsConst[65][3],
                    snap.vsConst[66][0], snap.vsConst[66][1], snap.vsConst[66][2], snap.vsConst[66][3],
                    snap.vsConst[67][0], snap.vsConst[67][1], snap.vsConst[67][2], snap.vsConst[67][3]);
                IOS_DiagSummary("skydraw2",
                    "skydraw2: frame=%u s0ptr=%p rt=%ux%u vp=%ux%u psC5=(%.4g,%.4g,%.4g,%.4g) psC6=(%.4g,%.4g,%.4g,%.4g) psC10=(%.4g,%.4g,%.4g,%.4g) psC11=(%.4g,%.4g,%.4g,%.4g) s0=%ux%u fmt=%u type=%u lv=%u samp=(%u,%u,%u,%u,%u,%u) s1=%ux%u fmt=%u type=%u lv=%u samp=(%u,%u,%u,%u,%u,%u) s2=%ux%u fmt=%u type=%u lv=%u samp=(%u,%u,%u,%u,%u,%u) s3=%ux%u fmt=%u type=%u lv=%u samp=(%u,%u,%u,%u,%u,%u) s4=%ux%u fmt=%u type=%u lv=%u samp=(%u,%u,%u,%u,%u,%u)",
                    s_frameIndex, (const void*)state->boundTexture[0],
                    state->backBufferWidth, state->backBufferHeight,
                    state->viewportSet ? (unsigned)state->viewport.Width : 0,
                    state->viewportSet ? (unsigned)state->viewport.Height : 0,
                    snap.psConst[5][0], snap.psConst[5][1], snap.psConst[5][2], snap.psConst[5][3],
                    snap.psConst[6][0], snap.psConst[6][1], snap.psConst[6][2], snap.psConst[6][3],
                    snap.psConst[10][0], snap.psConst[10][1], snap.psConst[10][2], snap.psConst[10][3],
                    snap.psConst[11][0], snap.psConst[11][1], snap.psConst[11][2], snap.psConst[11][3],
                    snap.tex[0].w, snap.tex[0].h, snap.tex[0].fmt, snap.tex[0].type, snap.tex[0].levels,
                    snap.tex[0].samp[0], snap.tex[0].samp[1], snap.tex[0].samp[2], snap.tex[0].samp[3], snap.tex[0].samp[4], snap.tex[0].samp[5],
                    snap.tex[1].w, snap.tex[1].h, snap.tex[1].fmt, snap.tex[1].type, snap.tex[1].levels,
                    snap.tex[1].samp[0], snap.tex[1].samp[1], snap.tex[1].samp[2], snap.tex[1].samp[3], snap.tex[1].samp[4], snap.tex[1].samp[5],
                    snap.tex[2].w, snap.tex[2].h, snap.tex[2].fmt, snap.tex[2].type, snap.tex[2].levels,
                    snap.tex[2].samp[0], snap.tex[2].samp[1], snap.tex[2].samp[2], snap.tex[2].samp[3], snap.tex[2].samp[4], snap.tex[2].samp[5],
                    snap.tex[3].w, snap.tex[3].h, snap.tex[3].fmt, snap.tex[3].type, snap.tex[3].levels,
                    snap.tex[3].samp[0], snap.tex[3].samp[1], snap.tex[3].samp[2], snap.tex[3].samp[3], snap.tex[3].samp[4], snap.tex[3].samp[5],
                    snap.tex[4].w, snap.tex[4].h, snap.tex[4].fmt, snap.tex[4].type, snap.tex[4].levels,
                    snap.tex[4].samp[0], snap.tex[4].samp[1], snap.tex[4].samp[2], snap.tex[4].samp[3], snap.tex[4].samp[4], snap.tex[4].samp[5]);
                // SKYSAMP probe (item 16, log-only): HW bound texture
                // identity per slot at the sky draw. Measured wrong-
                // but-live bindings (16x16 cube, scene RT in s1);
                // identity+dims here vs authored sky textures proves
                // stale-slot vs wrong-texture.
                IOS_DiagSummary("skysamp",
                    "skysamp: frame=%u s0=%p s1=%p s2=%p s3=%p s4=%p",
                    s_frameIndex,
                    (const void *)state->boundTexture[0],
                    (const void *)state->boundTexture[1],
                    (const void *)state->boundTexture[2],
                    (const void *)state->boundTexture[3],
                    (const void *)state->boundTexture[4]);
                { char smap[64]; const char *sctx="menu"; Metal_CurrentMapAndContext(smap,sizeof(smap),&sctx);
                  IOS_DiagSummary("skyevidence",
                    "map=%s context=%s mat=%s tech=%d s0=%ux%u fmt=%u s0ptr=%p vsC36=(%.4g,%.4g,%.4g,%.4g) psC10=%.4g psC20=(%.4g,%.4g,%.4g,%.4g) psC21=(%.4g,%.4g,%.4g,%.4g) psC22=(%.4g,%.4g,%.4g,%.4g) psC23=(%.4g,%.4g,%.4g,%.4g) photoStreaks=pending",
                    smap, sctx, s_skyArmMat, s_skyArmTech, snap.tex[0].w, snap.tex[0].h, snap.tex[0].fmt,
                    (const void*)state->boundTexture[0],
                    snap.vsConst[36][0],snap.vsConst[36][1],snap.vsConst[36][2],snap.vsConst[36][3],
                    snap.psConst[10][0],
                    snap.psConst[20][0],snap.psConst[20][1],snap.psConst[20][2],snap.psConst[20][3],
                    snap.psConst[21][0],snap.psConst[21][1],snap.psConst[21][2],snap.psConst[21][3],
                    snap.psConst[22][0],snap.psConst[22][1],snap.psConst[22][2],snap.psConst[22][3],
                    snap.psConst[23][0],snap.psConst[23][1],snap.psConst[23][2],snap.psConst[23][3]); }
            }
        }
    }
    // HITVEIL2 probe (log-only, FINDINGS-20261211-1932 \u00a71.5): at draw
    // time, white material + tech4 + fullscreen quad \u2014 log what is
    // actually bound in s0. s0 != 1x1 $white => stale-slot binding is
    // the gray-veil cause; s0 == 1x1 => binding exonerated, loss is
    // varying/post. 1/s. No behaviour change.
    // HITVEIL4: primCount==2 never saw the veil (flashprobe squares
    // batch into the same DIP, primCount>=4; the logged 1024x1024
    // UI3D quad was a menu quad). Gate >=2; rt dims/primCount in the
    // line separate veil (backbuffer rt) from menu UI3D.
    // HITVEIL5: logged draws were menu UI3D (rt 1024x1024), never
    // veil. Veil is HUD 2D onto backbuffer: require RT identity.
    if (g_metalCurrentTechType == 4 && g_metalCurrentMaterialName
        && !strcmp(g_metalCurrentMaterialName, "white")
        && primCount >= 2
        && (!state->renderTarget
            || Metal_Unwrap<MetalSurface>(state->renderTarget) == Metal_BackbufferSurface(state))
        && state->viewportSet
        && state->viewport.Width * 2 >= state->backBufferWidth) {
        // HITVEIL6 (log-only, FINDINGS-20261212-0002-hitveil): scan DIP
        // vertices for veil signature (A>0,R!=0,G=B=0) outside throttle;
        // count signature verts + gated draws/frame. Double-apply or
        // missing veil decides item 51.
        {
            static unsigned s_hv6Frame = 0, s_hv6Draws = 0;
            if (s_hv6Frame != s_frameIndex) { s_hv6Frame = s_frameIndex; s_hv6Draws = 0; }
            // HITVEIL7: count signature draws only (was every gated draw)
            MetalVertexDecl *hv6Decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
            int hv6Off = -1;
            if (hv6Decl) for (unsigned i = 0; i < hv6Decl->count && i < 64; ++i)
                if (hv6Decl->elements[i].Usage == D3DDECLUSAGE_COLOR) { hv6Off = hv6Decl->elements[i].Offset; break; }
            if (hv6Off >= 0 && state->streamSource[0] && state->streamStride[0]) {
                MetalBuffer *vb6 = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
                if (vb6 && vb6->buf && vb6->buf.contents) {
                    unsigned sigVerts = 0; unsigned sigCol = 0; int firstVert = -1;
                    unsigned vcount = (unsigned)primCount * 3; if (vcount > 256) vcount = 256;
                    // HITVEIL7 index-aware: read indices + baseVertex
                    MetalBuffer *ib6 = state->indexBuffer ? Metal_Unwrap<MetalBuffer>(state->indexBuffer) : nullptr;
                    for (unsigned vi = 0; vi < vcount; ++vi) {
                        unsigned vertIdx = vi;
                        if (ib6 && ib6->buf && ib6->buf.contents) {
                            size_t ioff = ((size_t)startIndex + vi) * 2;
                            if (ioff + 2 > ib6->buf.length) break;
                            unsigned short idx; memcpy(&idx, (const char*)ib6->buf.contents + ioff, 2);
                            vertIdx = idx;
                        }
                        size_t off = (size_t)state->streamOffset[0]
                            + (size_t)((baseVertexIndex > 0 ? baseVertexIndex : 0) + vertIdx) * state->streamStride[0]
                            + (size_t)hv6Off;
                        if (off + 4 > vb6->buf.length) break;
                        unsigned c; memcpy(&c, (const char *)vb6->buf.contents + off, 4);
                        unsigned A=(c>>24)&0xff, R=(c>>16)&0xff, G=(c>>8)&0xff, B=c&0xff;
                        if (A > 0 && R >= 0x28 && R <= 0x40 && G <= 0x08 && B <= 0x08) { ++sigVerts; sigCol = c; if (firstVert < 0) firstVert = (int)vi; } // HITSTOCK veil (0.2,0,0) R=0x33
                    }
                    if (sigVerts) {
                        ++s_hv6Draws;
                        { char hmap[64]; const char *hctx="menu"; Metal_CurrentMapAndContext(hmap,sizeof(hmap),&hctx);
                          float sigAlpha = ((sigCol>>24)&0xff)/255.0f;
                          // HITONLY: arm at alpha>=0.10 (weak hits
                          // too), keep the peak frame's evidence,
                          // verdict when alpha falls below 0.05.
                          if (strcmp(hmap,"frontend")!=0 && strcmp(hmap,"?")!=0) {
                              if (sigAlpha >= 0.10f && (!s_hitActive || sigAlpha > s_hitPeakAlpha)) {
                                  if (!s_hitActive) { s_hitCensusCount = 0; s_hitCensusOverflow = 0; s_hitCensusBlackA = 0; s_hitFeedbackDraws = 0; }
                                  s_hitActive = true;
                                  s_hitPeakAlpha = sigAlpha; s_hitPeakVbCol = sigCol;
                                  s_hitPeakSigDraws = s_hv6Draws;
                                  s_hitPeakBlendEn = unsigned(state->renderState[D3DRS_ALPHABLENDENABLE]);
                                  s_hitPeakBlendSrc = unsigned(state->renderState[D3DRS_SRCBLEND]);
                                  s_hitPeakBlendDst = unsigned(state->renderState[D3DRS_DESTBLEND]);
                                  snprintf(s_hitPeakMap, sizeof(s_hitPeakMap), "%s", hmap);
                                  s_hitPeakTime = CFAbsoluteTimeGetCurrent();
                                  s_hitPeakFrame = s_frameIndex;
                              } else if (s_hitActive && s_frameIndex == s_hitPeakFrame) {
                                  s_hitPeakSigDraws = s_hv6Draws; // 2nd sig draw same peak frame counts
                              } else if (sigAlpha < 0.05f && s_hitActive) {
                                  Metal_HitVerdictTrigger("flash-end");
                              }
                          } }
                        IOS_DiagSummary("hitveil6",
                            "hitveil7: frame=%u prims=%u veilVert=%d sigVerts=%u vbCol=0x%08x drawsFrame=%u cw=0x%x blendEn=%u src%u/dst%u",
                            s_frameIndex, (unsigned)primCount, firstVert, sigVerts, sigCol, s_hv6Draws,
                            (unsigned)state->renderState[D3DRS_COLORWRITEENABLE],
                            unsigned(state->renderState[D3DRS_ALPHABLENDENABLE]),
                            unsigned(state->renderState[D3DRS_SRCBLEND]),
                            unsigned(state->renderState[D3DRS_DESTBLEND]));
                    }
                    // VIDFIX1: FLASHSLEW in-place VB slew removed;
                    // envelope+scratch VB in Metal_FlashEnvelopePrepare (pre-draw).
                }
            }
        }
        static double s_hitveil2LastEmit = 0;
        double hvNow = CFAbsoluteTimeGetCurrent();
        if (hvNow - s_hitveil2LastEmit >= 1.0) {
            s_hitveil2LastEmit = hvNow;
            id<MTLTexture> s0 = Metal_TextureForBinding(state, state->boundTexture[0], 0);
            MetalSurface *rt = state->renderTarget
                ? Metal_Unwrap<MetalSurface>(state->renderTarget) : nullptr;
            // HITVEIL3: decl colour element + shader colour plumbing.
            // Packed/tess/blend/$white all proven correct, RGB still
            // zeroed with alpha blending. Decisive split: decl has
            // no COLOR element / VS MSL never reads aColor0 / PS MSL
            // never reads colour varying => plumbing drop; all
            // present => varying value itself (byte order/format).
            MetalVertexDecl *hvDecl = state->vertexDecl
                ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
            MetalShader *hvVs = state->vertexShader
                ? Metal_Unwrap<MetalShader>(state->vertexShader) : nullptr;
            MetalShader *hvPs = state->pixelShader
                ? Metal_Unwrap<MetalShader>(state->pixelShader) : nullptr;
            int hvColStream = -1, hvColOff = -1, hvColType = -1, hvColIdx = -1;
            if (hvDecl) {
                for (unsigned i = 0; i < hvDecl->count && i < 64; ++i) {
                    const D3DVERTEXELEMENT9 &e = hvDecl->elements[i];
                    if (e.Usage == D3DDECLUSAGE_COLOR) {
                        hvColStream = e.Stream; hvColOff = e.Offset;
                        hvColType = e.Type; hvColIdx = e.UsageIndex;
                        break;
                    }
                }
            }
            // HITVEIL4: hitveil3 read mslSource, freed after compile
            // (SHADERMEM) — always 0, blind. Reflection flags are
            // captured at translate time instead. vbCol = actual
            // vertex-buffer colour dword at the colour attribute
            // (tess->VB proof); cw = colour write mask; drawsFrame
            // counts white-tech4 fullscreen draws this frame
            // (double-apply check).
            static unsigned s_hvFrame = 0, s_hvDraws = 0;
            if (s_hvFrame != s_frameIndex) { s_hvFrame = s_frameIndex; s_hvDraws = 0; }
            ++s_hvDraws;
            unsigned vbCol = 0xDEADBEEF;
            if (hvColOff >= 0 && state->streamSource[0]) {
                MetalBuffer *vb = Metal_Unwrap<MetalBuffer>(state->streamSource[0]);
                if (vb && vb->buf && vb->buf.contents) {
                    size_t off = (size_t)state->streamOffset[0]
                        + (size_t)(baseVertexIndex > 0 ? baseVertexIndex : 0) * state->streamStride[0]
                        + (size_t)hvColOff;
                    if (off + 4 <= vb->buf.length)
                        memcpy(&vbCol, (const char *)vb->buf.contents + off, 4);
                }
            }
            IOS_DiagSummary("hitveil4",
                "hitveil5: frame=%u prims=%u declCount=%u colStream=%d colOff=%d colType=%d colIdx=%d vsColorIn=%d vsColorOut=%d psColorIn=%d stride0=%u vbCol=0x%08x cw=0x%x drawsFrame=%u",
                s_frameIndex, (unsigned)primCount, hvDecl ? hvDecl->count : 0u,
                hvColStream, hvColOff, hvColType, hvColIdx,
                (hvVs && hvVs->colorIn) ? 1 : 0,
                (hvVs && hvVs->colorOut) ? 1 : 0,
                (hvPs && hvPs->colorIn) ? 1 : 0,
                state->streamStride[0], vbCol,
                (unsigned)state->renderState[D3DRS_COLORWRITEENABLE],
                s_hvDraws);
            IOS_DiagSummary("hitveil2",
                "hitveil2: frame=%u s0=%p s0tex=%p %lux%lu fmt=%u type=%u lv=%u rt=%p %ux%u fmt=%u blendEn=%u src%u/dst%u vsId=%llu psId=%llu vp=%lux%lu",
                s_frameIndex,
                (const void *)state->boundTexture[0],
                s0 ? (__bridge const void *)s0 : nullptr,
                s0 ? (unsigned long)s0.width : 0UL,
                s0 ? (unsigned long)s0.height : 0UL,
                s0 ? unsigned(s0.pixelFormat) : 0u,
                s0 ? unsigned(s0.textureType) : 0u,
                s0 ? unsigned(s0.mipmapLevelCount) : 0u,
                (const void *)state->renderTarget,
                rt ? rt->width : 0u, rt ? rt->height : 0u,
                rt ? unsigned(rt->format) : 0u,
                unsigned(state->renderState[D3DRS_ALPHABLENDENABLE]),
                unsigned(state->renderState[D3DRS_SRCBLEND]),
                unsigned(state->renderState[D3DRS_DESTBLEND]),
                (unsigned long long)state->vsIdentity,
                (unsigned long long)state->psIdentity,
                (unsigned long)state->viewport.Width,
                (unsigned long)state->viewport.Height);
        }
    }
    Metal_NoteDrawTarget(state);
    return D3D_OK;
}

HRESULT IDirect3DDevice9::DrawPrimitiveUP(D3DPRIMITIVETYPE type, UINT primitiveCount, const void *vertexData, UINT vertexStreamStride)
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    ++s_frameDrawPrimUpCalls; // diag: calls reaching the backend (before any early return)
    // INTZ depth-resolve trigger: a POINTLIST draw with the POINTSIZE
    // magic 0x7fa05000 is not a draw at all — it tells the backend to
    // copy the live depth buffer into the shader-readable depth-copy
    // texture (R_ResolveIntZ_PC's dummy draws). Do NOT draw.
    if (type == D3DPT_POINTLIST && state->renderState[D3DRS_POINTSIZE] == kIntzPointSizeMagic) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawPrimitiveUP: INTZ resolve trigger (POINTSIZE 0x7fa05000) — Metal_ResolveDepthCopy");
        }
        Metal_ResolveDepthCopy(state);
        return D3D_OK;
    }
    if (type != D3DPT_TRIANGLESTRIP && type != D3DPT_POINTLIST) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawPrimitiveUP: primitive type %d is not TRIANGLESTRIP/POINTLIST, skipping", (int)type);
        }
        return D3D_OK;
    }
    if (primitiveCount == 0 || !vertexData || vertexStreamStride == 0)
        return D3D_OK;
    Metal_HitCensusNote(state, 0, 0, primitiveCount, 2);
    // TRIANGLESTRIP (Bink) / POINTLIST: upload the CPU vertex data to a
    // scratch shared buffer and draw non-indexed. Vertex count is
    // primitiveCount+2 for a strip, primitiveCount for points.
    const unsigned vertexCount = (type == D3DPT_TRIANGLESTRIP) ? primitiveCount + 2 : primitiveCount;
    const size_t bytes = (size_t)vertexCount * vertexStreamStride;
    if (bytes > s_upScratchCap) {
        id<MTLBuffer> buf = [state->device newBufferWithLength:bytes
                                                       options:MTLResourceStorageModeShared];
        if (!buf)
            return D3D_OK;
        buf.label = @"MetalUPSscratch";
        if (s_upScratchBuf) // P8: replaced scratch leaves the total
            g_metalMemBufBytes.fetch_sub((uint64_t)s_upScratchBuf.allocatedSize,
                                         std::memory_order_relaxed);
        g_metalMemBufBytes.fetch_add((uint64_t)buf.allocatedSize,
                                     std::memory_order_relaxed); // P8
        s_upScratchBuf = buf;
        s_upScratchCap = (unsigned)bytes;
    }
    std::memcpy([s_upScratchBuf contents], vertexData, bytes);
    if (!Metal_SetupDrawState(state))
        return D3D_OK;
    // Stream 0 is the scratch buffer; streams 1..2 (if the decl uses
    // them) come from the bound stream sources. The pipeline's vertex
    // descriptor strides come from the declaration — the UP stride
    // parameter must match the decl stride (Bink's decl does).
    id<MTLRenderCommandEncoder> enc = state->encoder;
    Metal_EncCacheCheck(enc); Metal_BindBufferCached(enc, true, s_upScratchBuf, 0, 0); // PHASE190
    MetalVertexDecl *decl = state->vertexDecl ? Metal_Unwrap<MetalVertexDecl>(state->vertexDecl) : nullptr;
    const unsigned usedMask = Metal_DeclStreamMask(decl);
    for (unsigned s = 1; s < 3; ++s) {
        if (!(usedMask & (1u << s)))
            continue;
        MetalBuffer *mb = state->streamSource[s] ? Metal_Unwrap<MetalBuffer>(state->streamSource[s]) : nullptr;
        if (!mb || !mb->buf) {
            ++s_frameSkipped;
            return D3D_OK;
        }
        Metal_BindBufferCached(enc, true, mb->buf, (NSUInteger)state->streamOffset[s], s); // PHASE190
    }
    if (type == D3DPT_TRIANGLESTRIP) {
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                vertexStart:0
                vertexCount:vertexCount];
    } else {
        // POINTLIST (non-INTZ): Metal has no encoder point-size API —
        // point size comes from the vertex shader ([[point_size]]), so
        // the translator owns it.
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("DrawPrimitiveUP: POINTLIST point size is shader-side ([[point_size]]) — drawing with translator size");
        }
        [enc drawPrimitives:MTLPrimitiveTypePoint
                vertexStart:0
                vertexCount:vertexCount];
    }
    ++s_frameDraws;
    Metal_NoteDrawTarget(state);
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetVertexDeclaration(IDirect3DVertexDeclaration9 *decl)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    {
        MetalVertexDecl *nd = decl ? Metal_Unwrap<MetalVertexDecl>(decl) : nullptr;
        const uint64_t id = nd ? nd->contentHash : 0;
        if (s->vertexDecl != decl || s->declIdentity != id) {
            if (s->vertexDecl == decl && s->declIdentity != id) ++s_pipeAbaGuard;
            // BOUNDFIX+PIPEKEY merge (1602 §2.2b): BindSlot refs only on
            // pointer change; identity capture + invalidate run exactly
            // as before, never skipped by a same-pointer early return.
            Metal_BindSlot(s->vertexDecl, decl);
            s->declIdentity = id;
            Metal_InvalidatePipeline(s);
        } else {
            s_boundSame.fetch_add(1, std::memory_order_relaxed);
        }
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetFVF(DWORD fvf)
{
    (void)fvf;
    return D3D_OK; // The engine uses declarations, not FVF.
}

HRESULT IDirect3DDevice9::SetVertexShader(IDirect3DVertexShader9 *shader)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    {
        uint32_t comp = 0;
        const uint64_t id = Metal_ShaderIdentity(
            shader ? Metal_Unwrap<MetalShader>(shader) : nullptr, &comp);
        if (s->vertexShader != shader || s->vsIdentity != id || s->vsCompiled != comp) {
            if (s->vertexShader == shader && shader && s->vsIdentity != id) {
                ++s_pipeAbaGuard;
                Metal_Log("pipeline: PIPEKEY aba-guard vs addr=%p oldId=%llx newId=%llx",
                          (void *)shader, (unsigned long long)s->vsIdentity,
                          (unsigned long long)id);
            }
            Metal_BindSlot(s->vertexShader, shader); // BOUNDFIX+PIPEKEY merge
            s->vsIdentity = id;
            s->vsCompiled = comp;
            Metal_InvalidatePipeline(s);
        } else {
            s_boundSame.fetch_add(1, std::memory_order_relaxed);
        }
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetVertexShaderConstantF(UINT startRegister, const float *data, UINT vector4fCount)
{
    if (!data)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (startRegister >= 256)
        return D3D_OK; // Nothing in range.
    const UINT count = std::min(vector4fCount, 256u - startRegister);
    if (count == 0) return D3D_OK;
    s_constSet195.fetch_add(1,std::memory_order_relaxed);
    // CONST195: identical rewrite must not move the version or dirty
    // the range — it forced a full [0,curMax] re-upload per draw.
    if (std::memcmp(&s->vsConst[startRegister][0], data, count * 4 * sizeof(float)) == 0) {
        s_constSame195.fetch_add(1,std::memory_order_relaxed);
        return D3D_OK;
    }
    std::memcpy(&s->vsConst[startRegister][0], data, count * 4 * sizeof(float));
    // Dirty range for the next upload (reset on upload).
    if (startRegister < s_vsDirtyMin)
        s_vsDirtyMin = startRegister;
    if (startRegister + count - 1 > s_vsDirtyMax)
        s_vsDirtyMax = startRegister + count - 1;
    ++s->vsConstVersion;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetPixelShader(IDirect3DPixelShader9 *shader)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    {
        uint32_t comp = 0;
        const uint64_t id = Metal_ShaderIdentity(
            shader ? Metal_Unwrap<MetalShader>(shader) : nullptr, &comp);
        if (s->pixelShader != shader || s->psIdentity != id || s->psCompiled != comp) {
            if (s->pixelShader == shader && shader && s->psIdentity != id) {
                ++s_pipeAbaGuard;
                Metal_Log("pipeline: PIPEKEY aba-guard ps addr=%p oldId=%llx newId=%llx",
                          (void *)shader, (unsigned long long)s->psIdentity,
                          (unsigned long long)id);
            }
            Metal_BindSlot(s->pixelShader, shader); // BOUNDFIX+PIPEKEY merge
            s->psIdentity = id;
            s->psCompiled = comp;
            Metal_InvalidatePipeline(s);
        } else {
            s_boundSame.fetch_add(1, std::memory_order_relaxed);
        }
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetPixelShaderConstantF(UINT startRegister, const float *data, UINT vector4fCount)
{
    if (!data)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (startRegister >= 256)
        return D3D_OK; // Nothing in range.
    const UINT count = std::min(vector4fCount, 256u - startRegister);
    if (count == 0) return D3D_OK;
    s_constSet195.fetch_add(1,std::memory_order_relaxed);
    // CONST195: identical rewrite must not move the version or dirty
    // the range — it forced a full [0,curMax] re-upload per draw.
    if (std::memcmp(&s->psConst[startRegister][0], data, count * 4 * sizeof(float)) == 0) {
        s_constSame195.fetch_add(1,std::memory_order_relaxed);
        return D3D_OK;
    }
    std::memcpy(&s->psConst[startRegister][0], data, count * 4 * sizeof(float));
    if (startRegister < s_psDirtyMin)
        s_psDirtyMin = startRegister;
    if (startRegister + count - 1 > s_psDirtyMax)
        s_psDirtyMax = startRegister + count - 1;
    ++s->psConstVersion;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetStreamSource(UINT streamNumber, IDirect3DVertexBuffer9 *vb, UINT offsetInBytes, UINT stride)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (streamNumber < 4) {
        Metal_BindSlot(s->streamSource[streamNumber], vb); // BOUNDFIX
        s->streamOffset[streamNumber] = offsetInBytes;
        // ENCODE192 trap: stream strides feed the pipeline key but
        // SetStreamSource never invalidated — per-draw key recompute
        // caught stride changes. With the EnsurePipeline fast path,
        // a stride change on streams 0..2 must zero the key here or
        // a wrong-stride pipeline is reused (stretched geometry).
        if (streamNumber < 3 && s->streamStride[streamNumber] != stride)
            s->pipelineKey = 0;
        s->streamStride[streamNumber] = stride;
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetIndices(IDirect3DIndexBuffer9 *ib)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    Metal_BindSlot(s->indexBuffer, ib); // BOUNDFIX
    return D3D_OK;
}

HRESULT IDirect3DDevice9::EvictManagedResources()
{
    return D3D_OK; // Nothing is kept resident.
}

} // namespace kisak_d3d9
