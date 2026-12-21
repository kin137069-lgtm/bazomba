// metal_texture.mm — textures / cubes / volumes / surfaces for the native
// Metal backend (Phase 1 resources: real texture upload).
//
// Upload discipline (fix-7 leak plug): LockRect allocates a CPU staging
// buffer; UnlockRect creates the MTLTexture on first unlock
// (MTLStorageModeShared for sampled textures) and pushes the bytes in
// with replaceRegion, then FREEs the staging buffer. No persistent CPU
// shadow copy is kept for D3DPOOL_MANAGED 2D/cube textures.
// EXCEPTION (s11 fix, 2026-12-09): VOLUME textures keep a persistent CPU
// shadow (MetalTexture::volumeShadow). LockBox returns a pointer into it
// and UnlockBox uploads from it WITHOUT freeing it — D3D9 MANAGED lock
// semantics (a lock returns the texture's current contents). Without the
// shadow, RB_PatchModelLighting's partial 4x4x4-block writes left the rest
// of the 1 MB model-lighting volume as heap garbage, which the shader
// squared into rainbow colours. See LockBox below.
//
// DXT fallback: DXT1/3/5 bytes are NOT valid ASTC — they are CPU-decoded
// with the tree's ios_decode_bc (src/ios/ios_bc_decode.{h,cpp}, already
// used by r_image.cpp / r_image_load_obj.cpp) to BGRA8 and uploaded as
// MTLPixelFormatBGRA8Unorm. All shipped textures are pre-transcoded to
// ASTC, so this path is rare, but it is correct, not garbage. DXT2 is
// treated as BC2 and DXT4 as BC3 (the premultiplied-alpha distinction is
// lost; neither format arrives per the Phase 0 census).
//
// Luminance expansion (2026-12-09, Zombies texture round): D3D9 samples
// L8 as (L,L,L,1) and A8L8 as (L,L,L,A), but Metal has no luminance
// format that replicates — R8Unorm samples as (L,0,0,1) and RG8Unorm as
// (L,A,0,1). So L8/A8L8 are CPU-expanded to BGRA8 on upload (same pattern
// as DXT/R8G8B8) and the texture is created as BGRA8Unorm. Without this
// the primary lightmap (*lightmap0_primary, L8) sampled as .rgb is
// red-only on every lit world surface — the Shangri-La rainbow. A8 is
// NOT expanded: Metal A8Unorm already samples as (0,0,0,A), matching D3D.
//
// sRGB: the facade stores no sRGB flag at CreateTexture time, and the
// per-sampler D3DSAMP_SRGBTEXTURE state is applied at draw time, so
// textures are created with the _LDR variant (ASTC_4x4_LDR, BGRA8Unorm).
// If a texture ever needs sRGB sampling, the format must be chosen at
// creation — open question for the draws/shader agent, NOT silently
// changed here.
//
// Owns the format-mapping helpers declared in metal_internal.h:
//   Metal_PixelFormatForD3D / Metal_FormatIsDepth / Metal_FormatIsCompressed
//   / Metal_FormatBlockBytes / Metal_RowPitchForLevel.
// Also defines Metal_TextureEnsureGPU (declared locally by its callers in
// metal_device.mm / metal_target.mm): creates the MTLTexture for a
// texture that was never locked (e.g. the INTZ depth texture, or a
// render-target texture the engine renders into without locking).

#include <windows.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <vector>

#include "metal_internal.h"
#include <ios/ios_log10.h> // LOG10 ten systems
bool Metal_WaitCompletedBounded191(id<MTLCommandBuffer> cb, const char *what); // FREEZE191
#include "../ios_bc_decode.h"
#include <gfx_d3d/r_material.h> // GfxImage (whiteprobe pixel read)
#include <gfx_d3d/r_image.h> // MAPTYPE_2D (whiteprobe pixel read)

// PROBES1 P8 (metalsum): counters owned by this file (externs in
// metal_internal.h). RT assigns happen in metal_target.mm; the
// subtraction lives in ~MetalSurface below. Staging also counts the
// readback buffer (alloc in metal_target.mm, free in ~MetalSurface).
std::atomic<uint64_t> g_metalMemTexBytes{0};
std::atomic<unsigned> g_metalMemTexCount{0};
std::atomic<uint64_t> g_metalMemRtBytes{0};
std::atomic<unsigned> g_metalMemRtCount{0};
std::atomic<uint64_t> g_metalMemStagingBytes{0};

namespace {

// MAKEFOURCC('I','N','T','Z') — depth-as-texture (also in metal_factory.mm).
constexpr D3DFORMAT kFormatINTZ = (D3DFORMAT)1515474505;

bool Metal_IsDXTFormat(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_DXT1:
    case D3DFMT_DXT2:
    case D3DFMT_DXT3:
    case D3DFMT_DXT4:
    case D3DFMT_DXT5:
        return true;
    default:
        return false;
    }
}

// Bytes per pixel for uncompressed formats (0 = compressed / unknown).
unsigned Metal_BytesPerPixel(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_A8:
    case D3DFMT_L8:
        return 1;
    case D3DFMT_R5G6B5:
    case D3DFMT_X1R5G5B5:
    case D3DFMT_A1R5G5B5:
    case D3DFMT_A4R4G4B4:
    case D3DFMT_X4R4G4B4:
    case D3DFMT_A8L8:
    case D3DFMT_R16F:
    case D3DFMT_L16:
    case D3DFMT_D16:
        return 2;
    case D3DFMT_R8G8B8:
        return 3;
    case D3DFMT_A8R8G8B8:
    case D3DFMT_X8R8G8B8:
    case D3DFMT_A8B8G8R8:
    case D3DFMT_X8B8G8R8:
    case D3DFMT_A2B10G10R10:
    case D3DFMT_A2R10G10B10:
    case D3DFMT_R32F:
    case D3DFMT_G16R16:
    case D3DFMT_G16R16F:
    case D3DFMT_D24S8:
    case D3DFMT_D24X8:
    case D3DFMT_D24FS8:
        return 4;
    case D3DFMT_A16B16G16R16:
    case D3DFMT_A16B16G16R16F:
    case D3DFMT_G32R32F:
        return 8;
    case D3DFMT_A32B32G32R32F:
        return 16;
    default:
        return 0;
    }
}

// The Metal format the texture is actually created with. For DXT and
// R8G8B8 this is NOT Metal_PixelFormatForD3D's raw mapping — those
// formats are converted on upload (DXT -> BGRA8 via ios_decode_bc,
// R8G8B8 -> BGRA8 with A=255) and the texture holds the converted data.
// L8/A8L8 are likewise expanded to BGRA8 on upload (D3D replicates
// luminance to RGB; Metal R8/RG8 does not), so they also create BGRA8.
MTLPixelFormat Metal_EffectivePixelFormat(D3DFORMAT fmt)
{
    if (Metal_IsDXTFormat(fmt))
        return MTLPixelFormatBGRA8Unorm; // decoded upload format (see above)
    if (fmt == D3DFMT_R8G8B8)
        return MTLPixelFormatBGRA8Unorm; // expanded on upload, A=255
    if (fmt == D3DFMT_L8 || fmt == D3DFMT_A8L8)
        return MTLPixelFormatBGRA8Unorm; // expanded on upload, L replicated to RGB
    return Metal_PixelFormatForD3D(fmt, false);
}

// Lazily-created shared command queue for the (rare) blit path used when
// uploading into a Private-storage texture (render targets / depth).
// Single device in practice; recreated if the device pointer changes.
id<MTLCommandQueue> s_uploadQueue = nil;
id<MTLDevice> s_uploadQueueDevice = nil;

id<MTLCommandQueue> Metal_UploadQueue(id<MTLDevice> device)
{
    if (!device)
        return nil;
    if (!s_uploadQueue || s_uploadQueueDevice != device) {
        s_uploadQueue = [device newCommandQueue];
        s_uploadQueueDevice = device;
    }
    return s_uploadQueue;
}

} // namespace

// Destructors declared in metal_internal.h: free ONLY the CPU staging
// mallocs. MTL objects are ARC-released when the struct is deleted
// (nxDestroy deletes the struct).
MetalTexture::~MetalTexture()
{
    IOS_Log10TexDestroy(this, countedTexBytes); // LOG10b
    // P8: subtract exactly what this texture added (0 for aliases).
    if (countedTexBytes) {
        g_metalMemTexBytes.fetch_sub(countedTexBytes, std::memory_order_relaxed);
        g_metalMemTexCount.fetch_sub(1, std::memory_order_relaxed);
        countedTexBytes = 0;
    }
    // P8 staging: a still-locked staging buffer and the volume shadow
    // may alias — count each live allocation once, mirroring the
    // free-once logic below. volumeShadowSize is stale when a calloc
    // failed (pointer null), hence the pointer guard.
    if (staging && staging != volumeShadow)
        g_metalMemStagingBytes.fetch_sub(stagingSize, std::memory_order_relaxed);
    if (volumeShadow)
        g_metalMemStagingBytes.fetch_sub(volumeShadowSize, std::memory_order_relaxed);
    // staging and volumeShadow may alias (destroy-while-locked on a
    // volume): free each pointer at most once.
    if (staging != volumeShadow)
        std::free(staging);
    staging = nullptr;
    stagingSize = 0;
    std::free(volumeShadow);
    volumeShadow = nullptr;
    volumeShadowSize = 0;
}

// LOCKFIX: surface-lock map lives further down (kisak_d3d9 anon ns);
// forward-declared here so the destructor can erase a pending entry.
namespace kisak_d3d9 {
namespace {
struct SurfaceLock {
    void *bits;
    size_t size;
    unsigned pitch;
    bool owned;
};
extern std::unordered_map<MetalSurface *, SurfaceLock> s_surfaceLocks;
extern std::mutex s_surfaceLocksMutex;
} // namespace
} // namespace kisak_d3d9

MetalSurface::~MetalSurface()
{
    {
        std::lock_guard<std::mutex> lock(kisak_d3d9::s_surfaceLocksMutex);
        auto it = kisak_d3d9::s_surfaceLocks.find(this);
        if (it != kisak_d3d9::s_surfaceLocks.end()) {
            if (it->second.owned) {
                // P8: owned lock staging was counted at LockRect malloc
                // (owned=false aliases readbackBits, counted below).
                g_metalMemStagingBytes.fetch_sub(it->second.size,
                                                 std::memory_order_relaxed);
                std::free(it->second.bits);
            }
            kisak_d3d9::s_surfaceLocks.erase(it);
        }
    }
    // P8: subtract exactly what this surface added (0 for parent-
    // linked/view/backbuffer surfaces — countedRtBytes is set only
    // in Metal_InitSurfaceTexture).
    if (countedRtBytes) {
        g_metalMemRtBytes.fetch_sub(countedRtBytes, std::memory_order_relaxed);
        g_metalMemRtCount.fetch_sub(1, std::memory_order_relaxed);
        countedRtBytes = 0;
    }
    if (readbackBits) // P8: persistent readback counts as staging
        g_metalMemStagingBytes.fetch_sub(readbackSize, std::memory_order_relaxed);
    std::free(readbackBits);
    readbackBits = nullptr;
    readbackSize = 0;
    readbackPitch = 0;
}

// ---------------------------------------------------------------------------
// Format mapping (global scope — declared in metal_internal.h)
// ---------------------------------------------------------------------------
MTLPixelFormat Metal_PixelFormatForD3D(D3DFORMAT fmt, bool srgb)
{
    switch (fmt) {
    case D3DFMT_A8R8G8B8:
    case D3DFMT_X8R8G8B8:
        return srgb ? MTLPixelFormatBGRA8Unorm_sRGB : MTLPixelFormatBGRA8Unorm;
    case D3DFMT_A8B8G8R8:
    case D3DFMT_X8B8G8R8:
        return srgb ? MTLPixelFormatRGBA8Unorm_sRGB : MTLPixelFormatRGBA8Unorm;
    case D3DFMT_R8G8B8:
        // No 24-bit RGB in Metal; expanded to BGRA8 on upload (A=255).
        // The staging pitch stays the D3D w*3 pitch.
        return MTLPixelFormatBGRA8Unorm;
    case D3DFMT_R5G6B5:
        return MTLPixelFormatB5G6R5Unorm;
    case D3DFMT_X1R5G5B5:
    case D3DFMT_A1R5G5B5:
        return MTLPixelFormatBGR5A1Unorm;
    case D3DFMT_A4R4G4B4:
        return MTLPixelFormatABGR4Unorm;
    case D3DFMT_A8:
        return MTLPixelFormatA8Unorm;
    case D3DFMT_L8:
        return MTLPixelFormatR8Unorm;
    case D3DFMT_A8L8:
        return MTLPixelFormatRG8Unorm;
    case D3DFMT_L16:
        return MTLPixelFormatR16Unorm;
    case D3DFMT_A16B16G16R16:
        return MTLPixelFormatRGBA16Unorm;
    case D3DFMT_A16B16G16R16F:
        return MTLPixelFormatRGBA16Float;
    case D3DFMT_R16F:
        return MTLPixelFormatR16Float;
    case D3DFMT_G16R16F:
        return MTLPixelFormatRG16Float;
    case D3DFMT_G16R16:
        // fix: the built-in $g16r16 texture is a 1x1 D3DFMT_G16R16.
        // Without this case the format mapped to Invalid and the
        // pitch (via Metal_BytesPerPixel, also missing G16R16) was 0,
        // so the engine asserted dstPitch >= srcStride (0 < 4) and the
        // first-frame IPA died 1 s after launch. G16R16 is two 16-bit
        // unorm channels = RG16Unorm, 4 bytes/pixel.
        return MTLPixelFormatRG16Unorm;
    case D3DFMT_R32F:
        return MTLPixelFormatR32Float;
    case D3DFMT_G32R32F:
        return MTLPixelFormatRG32Float;
    case D3DFMT_A32B32G32R32F:
        return MTLPixelFormatRGBA32Float;
    case D3DFMT_DXT1:
    case D3DFMT_DXT2:
    case D3DFMT_DXT3:
    case D3DFMT_DXT4:
    case D3DFMT_DXT5:
        // DXT bytes are NOT valid ASTC and are never uploaded as such.
        // They are CPU-decoded to BGRA8 at UnlockRect (ios_decode_bc),
        // so the Metal format the bytes end up in is BGRA8Unorm.
        return MTLPixelFormatBGRA8Unorm;
    case D3DFMT_ASTC4X4:
        return srgb ? MTLPixelFormatASTC_4x4_sRGB : MTLPixelFormatASTC_4x4_LDR;
    case D3DFMT_D16:
    case D3DFMT_D16_LOCKABLE:
        return MTLPixelFormatDepth16Unorm;
    case D3DFMT_D24S8:
    case D3DFMT_D24X8:
        return MTLPixelFormatDepth32Float_Stencil8;
    case D3DFMT_D24FS8:
        return MTLPixelFormatDepth32Float_Stencil8;
    case D3DFMT_D32:
    case D3DFMT_D32F_LOCKABLE:
        return MTLPixelFormatDepth32Float;
    case kFormatINTZ:
        return MTLPixelFormatDepth32Float;
    default:
        return MTLPixelFormatInvalid;
    }
}

bool Metal_FormatIsDepth(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_D16:
    case D3DFMT_D16_LOCKABLE:
    case D3DFMT_D32:
    case D3DFMT_D32F_LOCKABLE:
    case D3DFMT_D15S1:
    case D3DFMT_D24S8:
    case D3DFMT_D24X8:
    case D3DFMT_D24X4S4:
    case D3DFMT_D24FS8:
    case kFormatINTZ:
        return true;
    default:
        return false;
    }
}

bool Metal_FormatIsCompressed(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_DXT1:
    case D3DFMT_DXT2:
    case D3DFMT_DXT3:
    case D3DFMT_DXT4:
    case D3DFMT_DXT5:
    case D3DFMT_ASTC4X4:
        return true;
    default:
        return false;
    }
}

unsigned Metal_FormatBlockBytes(D3DFORMAT fmt)
{
    switch (fmt) {
    case D3DFMT_DXT1:
        return 8;
    case D3DFMT_DXT2:
    case D3DFMT_DXT3:
    case D3DFMT_DXT4:
    case D3DFMT_DXT5:
    case D3DFMT_ASTC4X4:
        return 16;
    default:
        return 0;
    }
}

unsigned Metal_RowPitchForLevel(D3DFORMAT fmt, unsigned w)
{
    if (Metal_FormatIsCompressed(fmt)) {
        const unsigned blocks = (w + 3) / 4;
        return std::max(1u, blocks) * Metal_FormatBlockBytes(fmt);
    }
    return w * Metal_BytesPerPixel(fmt);
}

namespace kisak_d3d9 {
namespace {

// ---------------------------------------------------------------------------
// Upload internals (file-local)
// ---------------------------------------------------------------------------

// Create the MTLTexture for a texture that has none yet. Sampled textures
// use Shared storage so replaceRegion is cheap; render-target / depth
// textures use Private storage (depth textures MUST be Private on iOS).
// Callers: UnlockRect/UnlockBox (first unlock) and Metal_TextureEnsureGPU
// (textures never locked, e.g. INTZ depth, RT textures).
// Declared here for the facade methods below; the global
// Metal_TextureEnsureGPU wraps it for cross-module callers.
bool Metal_CreateGPUTexture(MetalTexture *tex)
{
    if (tex->tex)
        return true;
    id<MTLDevice> device = tex->device;
    if (!device) {
        // Draws agent fills tex->device at CreateTexture time; fall back
        // to the system default device (same physical GPU on iOS) so an
        // unfilled field degrades to working instead of crashing.
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("MetalTexture: device field unset at upload, using MTLCreateSystemDefaultDevice() fallback");
        }
        device = MTLCreateSystemDefaultDevice();
        if (!device)
            return false;
        tex->device = device;
    }
    const MTLPixelFormat fmt = Metal_EffectivePixelFormat(tex->format);
    if (fmt == MTLPixelFormatInvalid) {
        Metal_Log("MetalTexture: no Metal format for D3D format %u (%ux%u)", unsigned(tex->format), tex->width, tex->height);
        return false;
    }
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    if (tex->faces == 6) {
        desc.textureType = MTLTextureTypeCube;
    } else if (tex->depth > 1) {
        desc.textureType = MTLTextureType3D;
    } else {
        desc.textureType = MTLTextureType2D;
    }
    desc.pixelFormat = fmt;
    desc.width = std::max(1u, tex->width);
    desc.height = std::max(1u, tex->height);
    // Cube textures (faces == 6) MUST have depth 1 in Metal — the 6 faces
    // are implied by MTLTextureTypeCube. Setting depth=6 fails validation
    // ("MTLTextureDescriptor requests a depth of 6 but the texture type
    // MTLTextureTypeCube requires that depth is 1") and aborts the app
    // (SIGABRT in Metal_CreateGPUTexture, first seen 2026-12-08 ~19:29
    // loading frontend.kbz). Only 3D textures take a depth > 1.
    if (tex->faces != 6 && tex->depth > 1)
        desc.depth = tex->depth;
    desc.mipmapLevelCount = std::max(1u, tex->levels);
    desc.usage = MTLTextureUsageShaderRead;
    const bool isTarget = tex->isRenderTarget || tex->isDepthStencil || Metal_FormatIsDepth(tex->format);
    if (isTarget)
        desc.usage |= MTLTextureUsageRenderTarget;
    // Depth textures must be Private on iOS; RT colour textures are
    // Private too (GPU-only — CPU writes go through the blit path in
    // Metal_UploadRegion). Sampled textures stay Shared for cheap
    // replaceRegion uploads.
    desc.storageMode = isTarget ? MTLStorageModePrivate : MTLStorageModeShared;
    desc.cpuCacheMode = MTLCPUCacheModeDefaultCache;
    id<MTLTexture> mtl = [device newTextureWithDescriptor:desc];
    if (!mtl) {
        Metal_Log("MetalTexture: newTextureWithDescriptor failed for D3D format %u (%ux%u levels=%u)", unsigned(tex->format), tex->width, tex->height, tex->levels);
        return false;
    }
    tex->tex = mtl;
    tex->gpuCreated = true;
    // P8: count once, at the assign that makes the texture live
    // (Metal_CreateGPUTexture early-returns when tex->tex is set).
    tex->countedTexBytes = (uint64_t)mtl.allocatedSize;
    g_metalMemTexBytes.fetch_add(tex->countedTexBytes, std::memory_order_relaxed);
    g_metalMemTexCount.fetch_add(1, std::memory_order_relaxed);
    IOS_Log10TexCreate(tex, tex->width, tex->height, (unsigned)tex->format, tex->countedTexBytes); // LOG10a/b
    return true;
}

// Convert one 2D slice of D3D staging bytes into upload-ready bytes.
// Returns the pointer to upload (== src when no conversion) and sets
// outPitch / outBytesPerImage. *outTemp is malloc'd converted data when
// non-null (caller frees it); null when no conversion was needed.
// w/h are this mip level's dimensions; srcRowPitch is the staging pitch.
const void *Metal_PrepareSliceBytes(D3DFORMAT fmt, const void *src, unsigned w, unsigned h,
                                    unsigned srcRowPitch, unsigned *outPitch,
                                    size_t *outBytesPerImage, void **outTemp)
{
    *outTemp = nullptr;
    if (Metal_IsDXTFormat(fmt)) {
        // DXT -> BGRA8 via the tree's BC decoder (ios_decode_bc).
        const int bcFormat = (fmt == D3DFMT_DXT1) ? IOS_BC1
                             : (fmt == D3DFMT_DXT3) ? IOS_BC2 : IOS_BC3;
        uint8_t *decoded = (uint8_t *)std::malloc((size_t)w * h * 4);
        if (!decoded)
            return nullptr;
        ios_decode_bc((const uint8_t *)src, w, h, bcFormat, decoded);
        *outTemp = decoded;
        *outPitch = w * 4;
        *outBytesPerImage = (size_t)w * h * 4;
        return decoded;
    }
    if (fmt == D3DFMT_R8G8B8) {
        // 24-bit BGR -> BGRA8, A=255.
        uint8_t *expanded = (uint8_t *)std::malloc((size_t)w * h * 4);
        if (!expanded)
            return nullptr;
        const uint8_t *s = (const uint8_t *)src;
        uint8_t *d = expanded;
        for (unsigned i = 0; i < w * h; ++i) {
            d[0] = s[0];
            d[1] = s[1];
            d[2] = s[2];
            d[3] = 255;
            s += 3;
            d += 4;
        }
        *outTemp = expanded;
        *outPitch = w * 4;
        *outBytesPerImage = (size_t)w * h * 4;
        return expanded;
    }
    if (fmt == D3DFMT_L8) {
        // Luminance -> BGRA8, replicating L to RGB (D3D9 samples L8 as
        // (L,L,L,1); Metal R8Unorm would give (L,0,0,1)). Rows are read
        // at srcRowPitch so a padded staging pitch stays correct.
        uint8_t *expanded = (uint8_t *)std::malloc((size_t)w * h * 4);
        if (!expanded)
            return nullptr;
        const uint8_t *s = (const uint8_t *)src;
        uint8_t *d = expanded;
        for (unsigned y = 0; y < h; ++y) {
            const uint8_t *row = s + (size_t)y * srcRowPitch;
            for (unsigned x = 0; x < w; ++x) {
                const uint8_t l = row[x];
                d[0] = l;
                d[1] = l;
                d[2] = l;
                d[3] = 255;
                d += 4;
            }
        }
        *outTemp = expanded;
        *outPitch = w * 4;
        *outBytesPerImage = (size_t)w * h * 4;
        return expanded;
    }
    if (fmt == D3DFMT_A8L8) {
        // (L,A) pairs -> BGRA8 (L,L,L,A). D3D9 samples A8L8 as
        // (L,L,L,A); Metal RG8Unorm would give (L,A,0,1).
        uint8_t *expanded = (uint8_t *)std::malloc((size_t)w * h * 4);
        if (!expanded)
            return nullptr;
        const uint8_t *s = (const uint8_t *)src;
        uint8_t *d = expanded;
        for (unsigned y = 0; y < h; ++y) {
            const uint8_t *row = s + (size_t)y * srcRowPitch;
            for (unsigned x = 0; x < w; ++x) {
                const uint8_t l = row[2 * x];
                const uint8_t a = row[2 * x + 1];
                d[0] = l;
                d[1] = l;
                d[2] = l;
                d[3] = a;
                d += 4;
            }
        }
        *outTemp = expanded;
        *outPitch = w * 4;
        *outBytesPerImage = (size_t)w * h * 4;
        return expanded;
    }
    if (fmt == D3DFMT_G16R16 || fmt == D3DFMT_G16R16F) {
        // S14SWAP: D3D G16R16 stores G low / R high; Metal RG16 stores
        // R low / G high. Swap each 32-bit word's halves on upload
        // (upload-only path; RT G16R16 is GPU-written in Metal order).
        uint8_t *swapped = (uint8_t *)std::malloc((size_t)w * h * 4);
        if (!swapped)
            return nullptr;
        const uint8_t *s = (const uint8_t *)src;
        uint32_t *d = (uint32_t *)swapped;
        for (unsigned y = 0; y < h; ++y) {
            const uint32_t *row = (const uint32_t *)(s + (size_t)y * srcRowPitch);
            for (unsigned x = 0; x < w; ++x) {
                const uint32_t v = row[x];
                *d++ = (v << 16) | (v >> 16);
            }
        }
        static bool s_g16Logged = false;
        if (!s_g16Logged) {
            s_g16Logged = true;
            Metal_Log("g16r16: swapped %ux%u (s14 lightmap channel order)", w, h);
        }
        *outTemp = swapped;
        *outPitch = w * 4;
        *outBytesPerImage = (size_t)w * h * 4;
        return swapped;
    }
    if (Metal_FormatIsCompressed(fmt)) {
        const unsigned blockRows = std::max(1u, (h + 3) / 4);
        *outPitch = srcRowPitch;
        *outBytesPerImage = (size_t)srcRowPitch * blockRows;
        return src;
    }
    *outPitch = srcRowPitch;
    *outBytesPerImage = (size_t)srcRowPitch * h;
    return src;
}

// Push one slice (2D level, cube face, or one z-slice of a 3D level) into
// an existing MTLTexture. Shared textures take replaceRegion directly;
// Private textures (RT/depth) take a temp shared texture + blit copy,
// committed synchronously (rare path — RT/depth textures are not
// CPU-uploaded in the hot path).
static bool Metal_UploadRegionInner(MetalTexture *tex, unsigned level, unsigned slice,
                        unsigned w, unsigned h, unsigned z, unsigned depth,
                        const void *bytes, unsigned rowPitch, size_t bytesPerImage,
                        unsigned ox = 0, unsigned oy = 0)
{
    id<MTLTexture> dst = tex->tex;
    if (!dst || !bytes)
        return false;
    if (dst.storageMode == MTLStorageModeShared) {
        [dst replaceRegion:MTLRegionMake3D(ox, oy, z, w, h, depth)
             mipmapLevel:level
                   slice:slice
               withBytes:bytes
             bytesPerRow:rowPitch
           bytesPerImage:bytesPerImage];
        return true;
    }
    // Private target: stage through a temp shared texture, then blit.
    id<MTLDevice> device = tex->device;
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = dst.textureType;
    desc.pixelFormat = dst.pixelFormat;
    desc.width = std::max(1u, w);
    desc.height = std::max(1u, h);
    if (dst.textureType == MTLTextureType3D)
        desc.depth = std::max(1u, depth);
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tmp = [device newTextureWithDescriptor:desc];
    if (!tmp)
        return false;
    [tmp replaceRegion:MTLRegionMake3D(0, 0, 0, w, h, depth)
         mipmapLevel:0
               slice:0
           withBytes:bytes
         bytesPerRow:rowPitch
       bytesPerImage:bytesPerImage];
    id<MTLCommandQueue> queue = Metal_UploadQueue(device);
    if (!queue)
        return false;
    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
    if (!cmdBuf)
        return false;
    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    [blit copyFromTexture:tmp
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, depth)
                toTexture:dst
         destinationSlice:slice
         destinationLevel:level
        destinationOrigin:MTLOriginMake(ox, oy, z)];
    [blit endEncoding];
    [cmdBuf commit];
    Metal_WaitCompletedBounded191(cmdBuf, "upload");
    return true;
}

bool Metal_UploadRegion(MetalTexture *tex, unsigned level, unsigned slice,
                        unsigned w, unsigned h, unsigned z, unsigned depth,
                        const void *bytes, unsigned rowPitch, size_t bytesPerImage)
{
    const double t0 = CFAbsoluteTimeGetCurrent();
    const bool ok = Metal_UploadRegionInner(tex, level, slice, w, h, z, depth, bytes, rowPitch, bytesPerImage);
    IOS_Log10TexUpload(bytesPerImage, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, ok ? 1 : 0); // LOG10c
    return ok;
}
// VOLDIRTY263 (issue6e): sub-region upload for changed volume blocks.
static bool Metal_UploadRegionXY(MetalTexture *tex, unsigned level,
                        unsigned ox, unsigned oy, unsigned w, unsigned h, unsigned z,
                        const void *bytes, unsigned rowPitch, size_t bytesPerImage)
{
    const double t0 = CFAbsoluteTimeGetCurrent();
    const bool ok = Metal_UploadRegionInner(tex, level, 0, w, h, z, 1, bytes, rowPitch, bytesPerImage, ox, oy);
    IOS_Log10TexUpload(bytesPerImage, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, ok ? 1 : 0); // LOG10c
    IOS_Log12UploadSource(3, bytesPerImage); // LOG12b volume
    return ok;
}


// UPCACHE263 (issue6d): dirty-content cache. Log10 proved ~880 MB/5 s
// re-uploaded in frontend with live textures unchanged (created/destroyed
// ~0). Hash staging bytes (pre-decode) per tex/level/slice; identical
// content already on GPU -> skip decode+replaceRegion. Non-RT only:
// an RT texture can be GPU-written between unlocks, so it never skips.
// Recorded only after a successful upload.
struct UpCacheKey {
    const void *tex; const void *gpu; unsigned level, slice, w, h, pitch, fmt;
    size_t bytes;
    bool operator==(const UpCacheKey &o) const {
        return tex==o.tex && gpu==o.gpu && level==o.level && slice==o.slice &&
               w==o.w && h==o.h && pitch==o.pitch && fmt==o.fmt && bytes==o.bytes;
    }
};
struct UpCacheKeyHash {
    size_t operator()(const UpCacheKey &k) const {
        size_t x = (size_t)k.tex ^ ((size_t)k.gpu << 1) ^ (k.level * 1315423911u) ^
                   (k.slice * 2654435761u) ^ (k.bytes << 3) ^ k.fmt;
        return x ^ (x >> 16);
    }
};
struct UpCacheTok { bool active=false; UpCacheKey key{}; uint64_t h1=0,h2=0; };
std::mutex s_upCacheMu;
std::unordered_map<UpCacheKey, std::pair<uint64_t,uint64_t>, UpCacheKeyHash> s_upCache;
static void UpCacheHash(const void *bytes, size_t n, uint64_t *o1, uint64_t *o2) {
    const uint8_t *p = (const uint8_t *)bytes;
    uint64_t a = 1469598103934665603ull ^ n, b = 1099511628211ull ^ (n << 1);
    size_t i = 0;
    for (; i + 32 <= n; i += 32) {
        uint64_t v0,v1,v2,v3;
        std::memcpy(&v0,p+i,8); std::memcpy(&v1,p+i+8,8);
        std::memcpy(&v2,p+i+16,8); std::memcpy(&v3,p+i+24,8);
        a = (a ^ v0) * 1099511628211ull; a = (a ^ v2) * 1099511628211ull;
        b = (b ^ v1) * 14029467366897019727ull; b = (b ^ v3) * 14029467366897019727ull;
        a ^= a >> 29; b ^= b >> 31;
    }
    for (; i < n; ++i) { a = (a ^ p[i]) * 1099511628211ull; b = (b ^ (p[i] + 0x9e37u)) * 14029467366897019727ull; }
    *o1 = a; *o2 = b;
}
// Returns true on identical-content hit (skip upload). On miss fills tok;
// caller records via UpCacheRecord only after upload succeeds.
static bool UpCacheCheck(MetalTexture *tex, unsigned level, unsigned slice,
                         unsigned w, unsigned h, const void *bytes,
                         unsigned pitch, size_t n, UpCacheTok *tok) {
    IOS_Log11UpSize(n); // LOG11b
    if (!tex || tex->isRenderTarget || (tex->usage & D3DUSAGE_RENDERTARGET) || !tex->tex || !bytes || n == 0)
        return false;
    const double t0 = CFAbsoluteTimeGetCurrent();
    uint64_t h1, h2; UpCacheHash(bytes, n, &h1, &h2);
    const double ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    UpCacheKey key{tex, (__bridge const void *)tex->tex, level, slice, w, h, pitch, (unsigned)tex->format, n};
    bool hit = false;
    {
        std::lock_guard<std::mutex> lk(s_upCacheMu);
        auto it = s_upCache.find(key);
        hit = it != s_upCache.end() && it->second.first == h1 && it->second.second == h2;
    }
    IOS_Log11UpCache(hit ? 1 : 0, n, ms); // LOG11a
    if (!hit && tok) { tok->active = true; tok->key = key; tok->h1 = h1; tok->h2 = h2; }
    return false; // issue6f: upcache behaviour OFF (hit logged only), upload always
}
static void UpCacheRecord(const UpCacheTok &tok) {
    if (!tok.active) return;
    std::lock_guard<std::mutex> lk(s_upCacheMu);
    if (s_upCache.size() < 16384 || s_upCache.count(tok.key))
        s_upCache[tok.key] = {tok.h1, tok.h2};
}

// Upload one locked 2D/cube level (or one z-slice of a volume level) from
// staging bytes. Handles DXT decode / R8G8B8 expansion internally.
bool Metal_UploadSlice(MetalTexture *tex, unsigned level, unsigned face,
                       unsigned w, unsigned h, const void *stagingBytes, unsigned stagingPitch)
{
    const size_t stagingBytesN = Metal_FormatIsCompressed(tex->format)
        ? (size_t)stagingPitch * std::max(1u, (h + 3) / 4)
        : (size_t)stagingPitch * h;
    UpCacheTok tok;
    if (UpCacheCheck(tex, level, face, w, h, stagingBytes, stagingPitch, stagingBytesN, &tok))
        return true; // UPCACHE263 identical content already on GPU
    unsigned pitch = 0;
    size_t bytesPerImage = 0;
    void *temp = nullptr;
    const double decT0 = CFAbsoluteTimeGetCurrent();
    const void *bytes = Metal_PrepareSliceBytes(tex->format, stagingBytes, w, h, stagingPitch,
                                                &pitch, &bytesPerImage, &temp);
    const size_t stagingN = Metal_FormatIsCompressed(tex->format)
        ? (size_t)stagingPitch * std::max(1u, (h + 3) / 4) : (size_t)stagingPitch * h;
    IOS_Log12Decode(stagingN, bytesPerImage, (CFAbsoluteTimeGetCurrent() - decT0) * 1000.0); // LOG12c
    if (!bytes) {
        std::free(temp);
        return false;
    }
    IOS_Log12UploadSource(0, bytesPerImage); // LOG12b slice
    const bool ok = Metal_UploadRegion(tex, level, face, w, h, 0, 1, bytes, pitch, bytesPerImage);
    if (ok) UpCacheRecord(tok); // UPCACHE263
    std::free(temp);
    return ok;
}

// Surface locks: MetalSurface has no CPU staging fields for locks, so
// locked surface buffers live in this map until UnlockRect. A lock whose
// bits point at the surface's persistent readback buffer (owned=false)
// is NOT freed on unlock — the readback buffer survives for the next
// LockRect. The MetalSurface destructor frees readbackBits, so a surface
// destroyed while locked no longer leaks (Phase 1 caveat fixed).
// (SurfaceLock struct + externs declared above ~MetalSurface, LOCKFIX.)
std::unordered_map<MetalSurface *, SurfaceLock> s_surfaceLocks;
std::mutex s_surfaceLocksMutex;

// Shared lock helper for textures (2D / cube / volume share the staging
// fields on MetalTexture).
HRESULT Metal_TextureLock(MetalTexture *tex, unsigned level, unsigned face, unsigned *outPitch, void **outBits)
{
    const unsigned w = std::max(1u, tex->width >> level);
    const unsigned h = std::max(1u, tex->height >> level);
    const unsigned pitch = Metal_RowPitchForLevel(tex->format, w);
    size_t size;
    if (Metal_FormatIsCompressed(tex->format)) {
        const unsigned blockRows = std::max(1u, (h + 3) / 4);
        size = (size_t)pitch * blockRows;
    } else {
        size = (size_t)pitch * h;
    }
    void *bits = std::malloc(size ? size : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    g_metalMemStagingBytes.fetch_add(size, std::memory_order_relaxed); // P8
    IOS_Log11TexLock(0, 0, size); // LOG11c
    tex->staging = bits;
    tex->stagingLevel = level;
    tex->stagingFace = face;
    tex->stagingSize = size;
    tex->stagingRowPitch = pitch;
    *outPitch = pitch;
    *outBits = bits;
    return D3D_OK;
}

// Upload staging into the GPU texture (creating it on first unlock),
// then free the staging buffer (fix-7 leak plug). Returns D3D_OK on
// success; staging is freed on every path so the texture never stays
// locked after an unlock attempt.
HRESULT Metal_TextureUnlock(MetalTexture *tex)
{
    IOS_Log11TexLock(1, 0, 0); // LOG11c
    const unsigned level = tex->stagingLevel;
    const unsigned face = tex->stagingFace;
    const unsigned w = std::max(1u, tex->width >> level);
    const unsigned h = std::max(1u, tex->height >> level);
    void *staging = tex->staging;
    const unsigned pitch = tex->stagingRowPitch;
    // Clear staging fields first: the texture is unlocked whatever
    // happens below (a failed upload must not wedge the one-lock guard).
    // P8: staging was counted at lock malloc; every path below frees
    // it, so subtract once here. (Volume locks never reach this
    // function — UnlockBox keeps the shadow, counted separately.)
    g_metalMemStagingBytes.fetch_sub(tex->stagingSize, std::memory_order_relaxed);
    tex->staging = nullptr;
    tex->stagingSize = 0;
    tex->stagingRowPitch = 0;
    if (Metal_FormatIsDepth(tex->format)) {
        // Depth textures are never CPU-uploaded; a lock/unlock pair on
        // one is a no-op for the GPU (staging is dropped).
        std::free(staging);
        return D3D_OK;
    }
    if (!Metal_CreateGPUTexture(tex)) {
        std::free(staging);
        return D3DERR_INVALIDCALL;
    }
    const bool ok = Metal_UploadSlice(tex, level, face, w, h, staging, pitch);
    std::free(staging);
    return ok ? D3D_OK : D3DERR_INVALIDCALL;
}

} // namespace

// Close the kisak_d3d9 block opened at the top of this section: without
// this close, the `namespace kisak_d3d9 {` below nests inside it
// (kisak_d3d9::kisak_d3d9), and the IDirect3D* method definitions after
// it fail — the compiler reports "namespace 'kisak_d3d9' does not enclose
// namespace 'IDirect3DSurface9'". The block below must be a fresh
// top-level kisak_d3d9, closed at the end of the file.
} // namespace kisak_d3d9

// Cross-module entry point, defined at GLOBAL scope to match the
// declaration callers use (metal_device.mm:83 declares it at global
// scope). It used to sit inside namespace kisak_d3d9 above, defining
// kisak_d3d9::Metal_TextureEnsureGPU, which the linker could not match
// to the callers' ::Metal_TextureEnsureGPU (run 47984957683).
// Creates the MTLTexture for a texture that was never locked (INTZ depth
// texture, render-target texture the engine renders into without
// locking). Returns false if no Metal format / no device.
bool Metal_TextureEnsureGPU(MetalTexture *tex)
{
    if (!tex)
        return false;
    return kisak_d3d9::Metal_CreateGPUTexture(tex);
}

namespace kisak_d3d9 {
namespace {

// Upload a locked surface's staging into its GPU texture, if it has one:
//  - parent texture (GetSurfaceLevel/GetCubeMapSurface): the parent's
//    level/face, with the same DXT/R8G8B8 conversion as texture unlocks.
//  - standalone surface with tex (RT/depth surface): the surface's own
//    texture at level 0. Depth surfaces are skipped (never CPU-written).
//  - standalone surface without tex (offscreen plain / readback dest):
//    CPU-only, nothing to upload.
void Metal_SurfaceUpload(MetalSurface *surf, void *bits, unsigned pitch)
{
    if (surf->parentTexture) {
        MetalTexture *parent = surf->parentTexture;
        if (Metal_FormatIsDepth(parent->format))
            return;
        if (!Metal_CreateGPUTexture(parent))
            return;
        const unsigned w = surf->width;
        const unsigned h = surf->height;
        const size_t surfBytesN = Metal_FormatIsCompressed(parent->format)
            ? (size_t)pitch * std::max(1u, (h + 3) / 4) : (size_t)pitch * h;
        UpCacheTok tok;
        if (UpCacheCheck(parent, surf->parentLevel, surf->parentFace, w, h, bits, pitch, surfBytesN, &tok))
            return; // UPCACHE263
        unsigned upPitch = 0;
        size_t bytesPerImage = 0;
        void *temp = nullptr;
        const void *bytes = Metal_PrepareSliceBytes(parent->format, bits, w, h, pitch,
                                                    &upPitch, &bytesPerImage, &temp);
        if (!bytes) {
            std::free(temp);
            return;
        }
        IOS_Log12UploadSource(1, bytesPerImage); // LOG12b surfParent
        Metal_UploadRegion(parent, surf->parentLevel, surf->parentFace, w, h, 0, 1,
                           bytes, upPitch, bytesPerImage);
        std::free(temp);
        return;
    }
    if (surf->tex && !surf->isDepth) {
        // Standalone RT surface: upload as a 1-level texture-like target.
        // Build a throwaway MetalTexture view of the surface texture so
        // the Private-storage blit path is reused.
        MetalTexture tmp;
        tmp.tex = surf->tex;
        tmp.format = surf->format;
        tmp.device = surf->device;
        tmp.isRenderTarget = true;
        IOS_Log12UploadSource(2, (size_t)pitch * surf->height); // LOG12b standalone
        Metal_UploadRegion(&tmp, 0, 0, surf->width, surf->height, 0, 1,
                           bits, pitch, (size_t)pitch * surf->height);
    }
}

} // namespace

// ---------------------------------------------------------------------------
// IDirect3DSurface9
// ---------------------------------------------------------------------------
HRESULT IDirect3DSurface9::LockRect(D3DLOCKED_RECT *lockedRect, const RECT *rect, DWORD flags)
{
    (void)rect; (void)flags;
    MetalSurface *surf = Metal_Unwrap<MetalSurface>(this);
    if (!surf || !lockedRect)
        return D3DERR_INVALIDCALL;
    IOS_Log11TexLock(0, 1, 0); // LOG11c
    std::lock_guard<std::mutex> lock(s_surfaceLocksMutex);
    if (s_surfaceLocks.count(surf))
        return D3DERR_INVALIDCALL; // already locked
    if (surf->readbackBits) {
        // Readback destination (Metal_GetRenderTargetData): hand back the
        // persistent buffer; UnlockRect must NOT free it.
        s_surfaceLocks[surf] = SurfaceLock{surf->readbackBits, surf->readbackSize, surf->readbackPitch, false};
        lockedRect->Pitch = (INT)surf->readbackPitch;
        lockedRect->pBits = surf->readbackBits;
        return D3D_OK;
    }
    const unsigned pitch = Metal_RowPitchForLevel(surf->format, surf->width);
    size_t size;
    if (Metal_FormatIsCompressed(surf->format)) {
        const unsigned blockRows = std::max(1u, (surf->height + 3) / 4);
        size = (size_t)pitch * blockRows;
    } else {
        size = (size_t)pitch * surf->height;
    }
    void *bits = std::malloc(size ? size : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    g_metalMemStagingBytes.fetch_add(size, std::memory_order_relaxed); // P8 owned lock
    s_surfaceLocks[surf] = SurfaceLock{bits, size, pitch, true};
    lockedRect->Pitch = (INT)pitch;
    lockedRect->pBits = bits;
    return D3D_OK;
}

HRESULT IDirect3DSurface9::UnlockRect()
{
    MetalSurface *surf = Metal_Unwrap<MetalSurface>(this);
    if (!surf)
        return D3DERR_INVALIDCALL;
    void *bits = nullptr;
    unsigned pitch = 0;
    size_t lockSize = 0; // P8
    bool owned = false;
    {
        std::lock_guard<std::mutex> lock(s_surfaceLocksMutex);
        auto it = s_surfaceLocks.find(surf);
        if (it == s_surfaceLocks.end())
            return D3DERR_INVALIDCALL; // not locked
        bits = it->second.bits;
        pitch = it->second.pitch;
        lockSize = it->second.size; // P8
        owned = it->second.owned;
        s_surfaceLocks.erase(it);
    }
    // A surface with a GPU texture (or a parent texture) takes the CPU
    // writes; a CPU-only surface just drops its staging buffer.
    if (owned)
        Metal_SurfaceUpload(surf, bits, pitch);
    if (owned) {
        g_metalMemStagingBytes.fetch_sub(lockSize, std::memory_order_relaxed); // P8
        std::free(bits);
    }
    return D3D_OK;
}

HRESULT IDirect3DSurface9::GetDesc(D3DSURFACE_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalSurface *surf = Metal_Unwrap<MetalSurface>(this);
    if (!surf)
        return D3DERR_INVALIDCALL;
    desc->Format = surf->format;
    desc->Type = D3DRTYPE_SURFACE;
    desc->Usage = surf->usage;
    desc->Pool = D3DPOOL_DEFAULT;
    desc->MultiSampleType = D3DMULTISAMPLE_NONE;
    desc->MultiSampleQuality = 0;
    desc->Width = surf->width;
    desc->Height = surf->height;
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DBaseTexture9
// ---------------------------------------------------------------------------
DWORD IDirect3DBaseTexture9::GetLevelCount()
{
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    return tex ? tex->levels : 0;
}

// ---------------------------------------------------------------------------
// IDirect3DTexture9
// ---------------------------------------------------------------------------
HRESULT IDirect3DTexture9::LockRect(UINT level, D3DLOCKED_RECT *lockedRect, const RECT *rect, DWORD flags)
{
    (void)flags;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !lockedRect || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    if (tex->staging)
        return D3DERR_INVALIDCALL; // one lock at a time (header discipline)
    unsigned pitch = 0;
    void *bits = nullptr;
    HRESULT hr = Metal_TextureLock(tex, level, 0, &pitch, &bits);
    if (FAILED(hr))
        return hr;
    lockedRect->Pitch = (INT)pitch;
    lockedRect->pBits = bits;
    if (rect && !Metal_FormatIsCompressed(tex->format)) {
        // D3D returns the sub-rect's top-left; pitch stays the full width.
        // The engine locks full levels (rect == nullptr), so this is
        // defensive only. Staging still holds the full level, so the
        // unlock uploads the whole level including the sub-rect writes.
        const unsigned bpp = Metal_BytesPerPixel(tex->format);
        lockedRect->pBits = (BYTE *)bits + (size_t)rect->top * pitch + (size_t)rect->left * bpp;
    }
    return D3D_OK;
}

HRESULT IDirect3DTexture9::UnlockRect(UINT level)
{
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !tex->staging || tex->stagingLevel != level)
        return D3DERR_INVALIDCALL;
    return Metal_TextureUnlock(tex);
}

HRESULT IDirect3DTexture9::GetSurfaceLevel(UINT level, IDirect3DSurface9 **surface)
{
    if (!surface)
        return D3DERR_INVALIDCALL;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = tex->format;
    native->width = std::max(1u, tex->width >> level);
    native->height = std::max(1u, tex->height >> level);
    native->isDepth = Metal_FormatIsDepth(tex->format);
    native->device = tex->device;
    native->usage = tex->usage;
    native->parentTexture = tex;
    native->parentHandle = this; // BOUNDFIX: owning ref, see below
    native->parentLevel = level;
    native->parentFace = 0;
    // Link the surface to the texture's GPU texture. Level 0 shares the
    // texture itself; deeper levels get a 1-level texture view. If the
    // texture was never uploaded, try creating the GPU texture now
    // (uninitialised contents — the engine fills it before sampling).
    // A nil tex here is not fatal: the draws agent calls
    // Metal_TextureEnsureGPU before binding.
    if (!tex->tex)
        Metal_CreateGPUTexture(tex);
    if (tex->tex) {
        if (level == 0) {
            native->tex = tex->tex;
        } else {
            native->tex = [tex->tex newTextureViewWithPixelFormat:tex->tex.pixelFormat
                                                        textureType:MTLTextureType2D
                                                             levels:NSMakeRange(level, 1)
                                                             slices:NSMakeRange(0, tex->faces)];
        }
    }
    // BOUNDFIX: AddRef the parent BEFORE Wrap. On Wrap failure the native
    // is deleted inside Wrap and its cleanup queues parentHandle for
    // deferred release, so this ref is balanced either way — never
    // Release it again here (double-release).
    this->AddRef();
    return Metal_Wrap(native, surface);
}

HRESULT IDirect3DTexture9::GetLevelDesc(UINT level, D3DSURFACE_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    desc->Format = tex->format;
    desc->Type = D3DRTYPE_TEXTURE;
    desc->Usage = tex->usage;
    desc->Pool = tex->pool;
    desc->MultiSampleType = D3DMULTISAMPLE_NONE;
    desc->MultiSampleQuality = 0;
    desc->Width = std::max(1u, tex->width >> level);
    desc->Height = std::max(1u, tex->height >> level);
    return D3D_OK;
}

HRESULT IDirect3DTexture9::AddDirtyRect(const RECT *dirtyRect)
{
    (void)dirtyRect;
    return D3D_OK; // No dirty tracking: every unlock uploads the level.
}

// ---------------------------------------------------------------------------
// IDirect3DCubeTexture9
// ---------------------------------------------------------------------------
HRESULT IDirect3DCubeTexture9::LockRect(D3DCUBEMAP_FACES face, UINT level, D3DLOCKED_RECT *lockedRect, const RECT *rect, DWORD flags)
{
    (void)rect; (void)flags;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !lockedRect || level >= tex->levels || (unsigned)face >= 6)
        return D3DERR_INVALIDCALL;
    if (tex->staging)
        return D3DERR_INVALIDCALL; // one lock at a time (header discipline)
    unsigned pitch = 0;
    void *bits = nullptr;
    HRESULT hr = Metal_TextureLock(tex, level, (unsigned)face, &pitch, &bits);
    if (FAILED(hr))
        return hr;
    lockedRect->Pitch = (INT)pitch;
    lockedRect->pBits = bits;
    return D3D_OK;
}

HRESULT IDirect3DCubeTexture9::UnlockRect(D3DCUBEMAP_FACES face, UINT level)
{
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !tex->staging || tex->stagingLevel != level || tex->stagingFace != (unsigned)face)
        return D3DERR_INVALIDCALL;
    return Metal_TextureUnlock(tex);
}

HRESULT IDirect3DCubeTexture9::GetLevelDesc(UINT level, D3DSURFACE_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    const unsigned edge = std::max(1u, tex->width >> level);
    desc->Format = tex->format;
    desc->Type = D3DRTYPE_CUBETEXTURE;
    desc->Usage = tex->usage;
    desc->Pool = tex->pool;
    desc->MultiSampleType = D3DMULTISAMPLE_NONE;
    desc->MultiSampleQuality = 0;
    desc->Width = edge;
    desc->Height = edge;
    return D3D_OK;
}

HRESULT IDirect3DCubeTexture9::GetCubeMapSurface(D3DCUBEMAP_FACES face, UINT level, IDirect3DSurface9 **surface)
{
    if (!surface)
        return D3DERR_INVALIDCALL;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || level >= tex->levels || (unsigned)face >= 6)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = tex->format;
    const unsigned edge = std::max(1u, tex->width >> level);
    native->width = edge;
    native->height = edge;
    native->isDepth = Metal_FormatIsDepth(tex->format);
    native->device = tex->device;
    native->usage = tex->usage;
    native->parentTexture = tex;
    native->parentHandle = this; // BOUNDFIX: owning ref, see below
    native->parentLevel = level;
    native->parentFace = (unsigned)face;
    if (!tex->tex)
        Metal_CreateGPUTexture(tex);
    if (tex->tex) {
        // One face of one mip as a 2D view.
        native->tex = [tex->tex newTextureViewWithPixelFormat:tex->tex.pixelFormat
                                                    textureType:MTLTextureType2D
                                                         levels:NSMakeRange(level, 1)
                                                         slices:NSMakeRange((unsigned)face, 1)];
    }
    this->AddRef(); // BOUNDFIX: balanced by Wrap-OOM queue / nxDestroy queue
    return Metal_Wrap(native, surface);
}

// ---------------------------------------------------------------------------
// IDirect3DVolumeTexture9
// ---------------------------------------------------------------------------
HRESULT IDirect3DVolumeTexture9::LockBox(UINT level, D3DLOCKED_BOX *lockedBox, const D3DBOX *box, DWORD flags)
{
    (void)flags;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !lockedBox || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    if (tex->staging)
        return D3DERR_INVALIDCALL; // one lock at a time (header discipline)
    const unsigned w = std::max(1u, tex->width >> level);
    const unsigned h = std::max(1u, tex->height >> level);
    const unsigned d = std::max(1u, tex->depth >> level);
    const unsigned rowPitch = Metal_RowPitchForLevel(tex->format, w);
    unsigned slicePitch;
    size_t size;
    if (Metal_FormatIsCompressed(tex->format)) {
        const unsigned blockRows = std::max(1u, (h + 3) / 4);
        slicePitch = rowPitch * blockRows;
    } else {
        slicePitch = rowPitch * h;
    }
    size = (size_t)slicePitch * d;
    // s11 fix (2026-12-09): persistent CPU shadow for volume textures.
    // The old code malloc'd a FRESH buffer on every lock and UnlockBox
    // uploaded the whole volume from it and freed it — so a lock did NOT
    // return the texture's current contents (D3D9 MANAGED semantics).
    // RB_PatchModelLighting locks the model-lighting volume and writes
    // only the patched entries' 4x4x4 blocks; every entry NOT in that
    // frame's patch list then read heap garbage as A8R8G8B8 light, which
    // the shader squared into saturated psychedelic colours (statue,
    // foliage, viewmodel gun rainbow; BSP correct). The shadow is
    // calloc'd (zero = black light, deterministic, never garbage) and
    // kept across locks; UnlockBox uploads from it without freeing it.
    // Keyed by (level, size): the only volume the engine partially
    // updates is the model-lighting volume (level 0, 1 level); every
    // other volume is fully written on each lock (image load), so
    // reallocating on a level change is safe.
    if (!tex->volumeShadow || tex->volumeShadowLevel != level || tex->volumeShadowSize != size) {
        if (tex->volumeShadow) // P8: old shadow leaves the total
            g_metalMemStagingBytes.fetch_sub(tex->volumeShadowSize,
                                             std::memory_order_relaxed);
        std::free(tex->volumeShadow);
        tex->volumeShadow = std::calloc(size ? size : 1, 1);
        if (!tex->volumeShadow)
            return E_OUTOFMEMORY;
        g_metalMemStagingBytes.fetch_add(size, std::memory_order_relaxed); // P8
        tex->volumeShadowSize = size;
        tex->volumeShadowLevel = level;
    }
    void *bits = tex->volumeShadow;
    tex->staging = bits;
    tex->stagingLevel = level;
    tex->stagingFace = 0;
    tex->stagingSize = size;
    tex->stagingRowPitch = rowPitch;
    lockedBox->RowPitch = (INT)rowPitch;
    lockedBox->SlicePitch = (INT)slicePitch;
    // D3D9: a sub-box lock returns a pointer to the box origin, with
    // pitches of the whole level. The engine passes box == NULL for
    // volume locks (full-volume lock); honour a non-NULL box anyway
    // for uncompressed formats.
    uint8_t *pBits = (uint8_t *)bits;
    if (box && !Metal_FormatIsCompressed(tex->format)) {
        const unsigned bpp = Metal_BytesPerPixel(tex->format);
        pBits += (size_t)box->Front * slicePitch + (size_t)box->Top * rowPitch + (size_t)box->Left * bpp;
    }
    lockedBox->pBits = pBits;
    return D3D_OK;
}

// VOLDIRTY263 last-uploaded volume shadows (render-thread UnlockBox).
struct VolPrev263 { const void *gpu = nullptr; unsigned level=0,w=0,h=0,d=0,fmt=0;
                    std::vector<uint8_t> bytes; };
static std::mutex s_volMu263;
static std::unordered_map<const void *, VolPrev263> s_volPrev263;
HRESULT IDirect3DVolumeTexture9::UnlockBox(UINT level)
{
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !tex->staging || tex->stagingLevel != level)
        return D3DERR_INVALIDCALL;
    const unsigned w = std::max(1u, tex->width >> level);
    const unsigned h = std::max(1u, tex->height >> level);
    const unsigned d = std::max(1u, tex->depth >> level);
    void *staging = tex->staging;
    const unsigned rowPitch = tex->stagingRowPitch;
    tex->staging = nullptr;
    tex->stagingSize = 0;
    tex->stagingRowPitch = 0;
    // s11 fix: staging IS the persistent volume shadow — keep it so the
    // next LockBox returns the preserved contents. Free only a
    // non-shadow staging buffer (cannot happen for volumes now, but
    // keep the branch explicit so a future caller change cannot
    // double-free or leak the shadow).
    const bool isShadow = (staging == tex->volumeShadow);
    if (Metal_FormatIsDepth(tex->format)) {
        if (!isShadow)
            std::free(staging);
        return D3D_OK;
    }
    if (!Metal_CreateGPUTexture(tex)) {
        if (!isShadow)
            std::free(staging);
        return D3DERR_INVALIDCALL;
    }
    // Slice pitch in the staging buffer (same formula as LockBox).
    unsigned slicePitch;
    if (Metal_FormatIsCompressed(tex->format)) {
        const unsigned blockRows = std::max(1u, (h + 3) / 4);
        slicePitch = rowPitch * blockRows;
    } else {
        slicePitch = rowPitch * h;
    }
    // VOLDIRTY263 (issue6e): logs proved the model-lighting volume
    // (256x256x4 A8R8G8B8 = 1 MB) re-uploaded WHOLE every frame
    // (4 slices x 256 KB, ~880 uploads/220 MB per 5 s in gameplay,
    // zero tex locks) while RB_PatchModelLighting writes only
    // 4x4x4 blocks. Keep the last-uploaded shadow; upload only
    // changed 4x4 blocks, coalesced into horizontal runs per slice.
    // Full upload on first unlock / GPU texture change / RT /
    // compressed / prepare-converting formats. Exact undo if worse.
    const unsigned bpp263 = Metal_BytesPerPixel(tex->format);
    const bool dirtyEligible = false && !Metal_FormatIsCompressed(tex->format) && bpp263 > 0 && // issue6f volDirty OFF
        !tex->isRenderTarget && !(tex->usage & D3DUSAGE_RENDERTARGET) &&
        tex->format != D3DFMT_R8G8B8 && tex->format != D3DFMT_L8 &&
        tex->format != D3DFMT_A8L8 && tex->format != D3DFMT_G16R16 &&
        tex->format != D3DFMT_G16R16F && !Metal_IsDXTFormat(tex->format);
    if (dirtyEligible) {
        const size_t totalBytes = (size_t)slicePitch * d;
        std::lock_guard<std::mutex> lk(s_volMu263);
        auto it = s_volPrev263.find(tex);
        const bool havePrev = it != s_volPrev263.end() &&
            it->second.gpu == (__bridge const void *)tex->tex &&
            it->second.level == level && it->second.w == w &&
            it->second.h == h && it->second.d == d &&
            it->second.fmt == (unsigned)tex->format &&
            it->second.bytes.size() == totalBytes;
        const unsigned bw = (w + 3) / 4, bh = (h + 3) / 4;
        const unsigned long long totalBlocks = (unsigned long long)bw * bh * d;
        if (havePrev) {
            const double cmpT0 = CFAbsoluteTimeGetCurrent();
            const uint8_t *cur = (const uint8_t *)staging;
            const uint8_t *prev = it->second.bytes.data();
            unsigned long long dirtyBlocks = 0, runs = 0, upBytes = 0;
            bool ok = true;
            for (unsigned z = 0; z < d && ok; ++z) {
                for (unsigned by = 0; by < bh && ok; ++by) {
                    unsigned bx = 0;
                    while (bx < bw && ok) {
                        auto blockDirty = [&](unsigned bxx) {
                            const unsigned x0 = bxx * 4, y0 = by * 4;
                            const unsigned cw = std::min(4u, w - x0);
                            const unsigned ch = std::min(4u, h - y0);
                            for (unsigned yy = 0; yy < ch; ++yy) {
                                const size_t off = (size_t)z * slicePitch +
                                    (size_t)(y0 + yy) * rowPitch + (size_t)x0 * bpp263;
                                if (std::memcmp(cur + off, prev + off, (size_t)cw * bpp263) != 0)
                                    return true;
                            }
                            return false;
                        };
                        if (!blockDirty(bx)) { ++bx; continue; }
                        const unsigned runStart = bx;
                        while (bx < bw && blockDirty(bx)) ++bx;
                        dirtyBlocks += bx - runStart;
                        const unsigned x0 = runStart * 4, y0 = by * 4;
                        const unsigned rw = std::min(w, bx * 4) - x0;
                        const unsigned rh = std::min(4u, h - y0);
                        const uint8_t *src = cur + (size_t)z * slicePitch +
                            (size_t)y0 * rowPitch + (size_t)x0 * bpp263;
                        const size_t runBytes = (size_t)rowPitch * rh;
                        ok = Metal_UploadRegionXY(tex, level, x0, y0, rw, rh, z,
                                                  src, rowPitch, runBytes);
                        ++runs; upBytes += runBytes;
                    }
                }
            }
            const double cmpMs = (CFAbsoluteTimeGetCurrent() - cmpT0) * 1000.0;
            if (ok) {
                std::memcpy(it->second.bytes.data(), staging, totalBytes);
            } else {
                s_volPrev263.erase(it); // force full upload next unlock
            }
            IOS_Log12VolDirty(0, dirtyBlocks, totalBlocks, runs, upBytes,
                totalBytes > upBytes ? totalBytes - upBytes : 0, cmpMs); // LOG12a
            if (!isShadow) std::free(staging);
            return ok ? D3D_OK : D3DERR_INVALIDCALL;
        }
        // No valid prev: fall through to full upload; record after loop.
    }
    // Upload slice by slice (z = slice, depth = 1): DXT volumes decode
    // per slice, and the blit path wants per-slice regions anyway.
    bool ok = true;
    for (unsigned z = 0; z < d && ok; ++z) {
        const void *sliceBytes = (const uint8_t *)staging + (size_t)z * slicePitch;
        unsigned pitch = 0;
        size_t bytesPerImage = 0;
        void *temp = nullptr;
        const void *bytes = Metal_PrepareSliceBytes(tex->format, sliceBytes, w, h, rowPitch,
                                                    &pitch, &bytesPerImage, &temp);
        if (!bytes) {
            std::free(temp);
            ok = false;
            break;
        }
        IOS_Log12UploadSource(3, bytesPerImage); // LOG12b volume full
        ok = Metal_UploadRegion(tex, level, 0, w, h, z, 1, bytes, pitch, bytesPerImage);
        std::free(temp);
    }
    // VOLDIRTY263 record: full upload done; snapshot shadow as prev.
    if (ok && dirtyEligible) {
        std::lock_guard<std::mutex> lk(s_volMu263);
        VolPrev263 &vp = s_volPrev263[tex];
        vp.gpu = (__bridge const void *)tex->tex;
        vp.level = level; vp.w = w; vp.h = h; vp.d = d;
        vp.fmt = (unsigned)tex->format;
        vp.bytes.assign((const uint8_t *)staging,
                        (const uint8_t *)staging + (size_t)slicePitch * d);
        IOS_Log12VolDirty(1, 0, (unsigned long long)((w + 3) / 4) * ((h + 3) / 4) * d,
                          d, (unsigned long long)slicePitch * d, 0, 0); // LOG12a full
    }
    // s11diag (2026-12-09): log the live s11 volume's texel histogram
    // so the real VALUES are visible even though the rendered s11 is
    // neutralised (the bind substitution replaces it at draw time).
    // The lprobe shader squares the sample then multiplies by 31.875,
    // so a texel must be ~0.17 (byte ~44) for sane output; a texel of
    // 0.5 (byte 128) gives a probe term of ~8.0 and saturates the model
    // to white. Mean byte > ~64 means the values are too bright for
    // the shader. The shadow is A8R8G8B8 (D3D layout: bytes [B,G,R,A]
    // per texel). Log the 1st unlock and every 300th thereafter
    // (~every 5 s at 60 fps — RB_PatchModelLighting unlocks every
    // frame); the texsum trigger already proves the bind, this proves
    // the values.
    if (ok && !Metal_FormatIsCompressed(tex->format) && tex->format == D3DFMT_A8R8G8B8 && d > 1) {
        static unsigned s11histUnlocks = 0;
        ++s11histUnlocks;
        if (s11histUnlocks == 1 || s11histUnlocks % 300 == 0) {
            const uint8_t *bytes = (const uint8_t *)staging;
            const size_t texels = (size_t)w * h * d;
            unsigned mn[4] = {255, 255, 255, 255}, mx[4] = {0, 0, 0, 0};
            uint64_t sum[4] = {0, 0, 0, 0};
            for (size_t t = 0; t < texels; ++t) {
                const uint8_t *px = bytes + t * 4;
                // D3D A8R8G8B8 in memory: [B, G, R, A].
                const unsigned ch[4] = {px[2], px[1], px[0], px[3]}; // R, G, B, A
                for (int c = 0; c < 4; ++c) {
                    if (ch[c] < mn[c]) mn[c] = ch[c];
                    if (ch[c] > mx[c]) mx[c] = ch[c];
                    sum[c] += ch[c];
                }
            }
            Metal_Log("s11hist: s11 %ux%ux%u fmt=%u unlock#%u texels=%zu R[%u,%u,%.1f] G[%u,%u,%.1f] B[%u,%u,%.1f] A[%u,%u,%.1f]",
                      w, h, d, unsigned(tex->format), s11histUnlocks, texels,
                      mn[0], mx[0], texels ? (double)sum[0] / texels : 0.0,
                      mn[1], mx[1], texels ? (double)sum[1] / texels : 0.0,
                      mn[2], mx[2], texels ? (double)sum[2] / texels : 0.0,
                      mn[3], mx[3], texels ? (double)sum[3] / texels : 0.0);
        }
    }
    // s11 fix: do NOT free the staging buffer — it is the persistent
    // volume shadow (see LockBox); the next lock must see these bytes.
    if (!isShadow)
        std::free(staging);
    return ok ? D3D_OK : D3DERR_INVALIDCALL;
}

HRESULT IDirect3DVolumeTexture9::GetLevelDesc(UINT level, D3DVOLUME_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || level >= tex->levels)
        return D3DERR_INVALIDCALL;
    desc->Format = tex->format;
    desc->Type = D3DRTYPE_VOLUMETEXTURE;
    desc->Usage = tex->usage;
    desc->Pool = tex->pool;
    desc->Width = std::max(1u, tex->width >> level);
    desc->Height = std::max(1u, tex->height >> level);
    desc->Depth = std::max(1u, tex->depth >> level);
    return D3D_OK;
}

} // namespace kisak_d3d9

// whiteprobe (O): read the first pixel of a GfxImage's level-0 GPU
// texture. The $white image is 1x1 A8R8G8B8 with a known source pixel
// (0xFFFFFFFF from Image_LoadWhite); if the GPU texture holds anything
// else, the upload/translation lost it and the flash quad's tex*colour
// is black. Returns false when the image or its GPU texture is missing
// (never uploaded), the image is not a 2D texture, the pixel format is
// not 8-bit RGBA, or the readback fails. Self-contained: builds its own
// staging texture + command queue from the texture's device, so it can
// be called from cgame/client code without a MetalDeviceState. (The
// blit is a copy, not a draw — it runs outside any render pass and
// does not disturb the frame in flight.)
bool Metal_ReadImageFirstPixel(GfxImage *image, unsigned char outRGBA[4])
{
    if (!image || !outRGBA)
        return false;
    if (image->mapType != MAPTYPE_2D)
        return false;
    if (!image->texture.map)
        return false;
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(image->texture.map);
    if (!tex || !tex->tex)
        return false;
    id<MTLDevice> device = tex->device;
    if (!device)
        device = MTLCreateSystemDefaultDevice();
    if (!device)
        return false;
    const MTLPixelFormat fmt = tex->tex.pixelFormat;
    // Only 8-bit RGBA formats are supported by the probe (the $white
    // image is A8R8G8B8 -> BGRA8Unorm).
    if (fmt != MTLPixelFormatBGRA8Unorm && fmt != MTLPixelFormatBGRA8Unorm_sRGB &&
        fmt != MTLPixelFormatRGBA8Unorm && fmt != MTLPixelFormatRGBA8Unorm_sRGB)
        return false;
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:1 height:1 mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> staging = [device newTextureWithDescriptor:desc];
    if (!staging)
        return false;
    id<MTLCommandQueue> queue = [device newCommandQueue];
    if (!queue)
        return false;
    id<MTLCommandBuffer> cmdBuf = [queue commandBuffer];
    if (!cmdBuf)
        return false;
    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    if (!blit)
        return false;
    [blit copyFromTexture:tex->tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(1, 1, 1)
                toTexture:staging
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cmdBuf commit];
    Metal_WaitCompletedBounded191(cmdBuf, "upload");
    unsigned char px[4] = { 0, 0, 0, 0 };
    [staging getBytes:px bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    if (fmt == MTLPixelFormatBGRA8Unorm || fmt == MTLPixelFormatBGRA8Unorm_sRGB)
    {
        // bytes are B,G,R,A
        outRGBA[0] = px[2];
        outRGBA[1] = px[1];
        outRGBA[2] = px[0];
        outRGBA[3] = px[3];
    }
    else
    {
        // bytes are R,G,B,A
        outRGBA[0] = px[0];
        outRGBA[1] = px[1];
        outRGBA[2] = px[2];
        outRGBA[3] = px[3];
    }
    return true;
}
