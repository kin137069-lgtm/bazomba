// metal_texture.mm — textures / cubes / volumes / surfaces for the native
// Metal backend (Phase 1 skeleton: format mapping + Lock/Unlock discipline
// with malloc'd staging that is dropped on Unlock, per the fix-7 leak plug;
// no MTLTexture is created yet — the resources agent does the upload).
//
// Owns the format-mapping helpers declared in metal_internal.h:
//   Metal_PixelFormatForD3D / Metal_FormatIsDepth / Metal_FormatIsCompressed
//   / Metal_FormatBlockBytes / Metal_RowPitchForLevel.

#include <windows.h>

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <unordered_map>

#include "metal_internal.h"

namespace {

// MAKEFOURCC('I','N','T','Z') — depth-as-texture (also in metal_factory.mm).
constexpr D3DFORMAT kFormatINTZ = (D3DFORMAT)1515474505;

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

} // namespace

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
        // No 24-bit RGB in Metal; the resources agent expands to BGRA8 on
        // upload (the staging pitch stays the D3D w*3 pitch).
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
        // Un-transcoded BC never arrives (build-time ASTC transcode), but
        // if it does, the block size matches ASTC 4x4; the bytes are NOT
        // valid ASTC, so this is a size placeholder only — the resources
        // agent must CPU-decode these to RGBA8. Logged loudly.
        Metal_Log("format %u (DXT) mapped to ASTC_4x4 size placeholder — CPU decode needed", unsigned(fmt));
        return MTLPixelFormatASTC_4x4_LDR;
    case D3DFMT_ASTC4X4:
        return srgb ? MTLPixelFormatASTC_4x4_sRGB : MTLPixelFormatASTC_4x4_LDR;
    case D3DFMT_D16:
    case D3DFMT_D16_LOCKABLE:
        return MTLPixelFormatDepth16Unorm;
    case D3DFMT_D24S8:
    case D3DFMT_D24X8:
        return MTLPixelFormatDepth24Unorm_Stencil8;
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

// Surface locks: MetalSurface has no CPU staging fields (shared-contract
// header), so locked surface buffers live in this map until UnlockRect.
// NOTE: a surface destroyed while locked leaks its staging buffer — the
// engine always unlocks before releasing, so this is a Phase 1 caveat,
// not a live path.
struct SurfaceLock {
    void *bits;
    size_t size;
    unsigned pitch;
};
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
    tex->staging = bits;
    tex->stagingLevel = level;
    tex->stagingFace = face;
    tex->stagingSize = size;
    tex->stagingRowPitch = pitch;
    *outPitch = pitch;
    *outBits = bits;
    return D3D_OK;
}

void Metal_TextureUnlock(MetalTexture *tex)
{
    // Phase 1 stub: drop the staging buffer (fix-7 leak plug — no
    // persistent CPU shadow copy for MANAGED textures). The resources
    // agent uploads the bytes into the MTLTexture here.
    std::free(tex->staging);
    tex->staging = nullptr;
    tex->stagingSize = 0;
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
    {
        std::lock_guard<std::mutex> lock(s_surfaceLocksMutex);
        if (s_surfaceLocks.count(surf)) {
            std::free(bits);
            return D3DERR_INVALIDCALL; // already locked
        }
        s_surfaceLocks[surf] = SurfaceLock{bits, size, pitch};
    }
    lockedRect->Pitch = (INT)pitch;
    lockedRect->pBits = bits;
    return D3D_OK;
}

HRESULT IDirect3DSurface9::UnlockRect()
{
    MetalSurface *surf = Metal_Unwrap<MetalSurface>(this);
    if (!surf)
        return D3DERR_INVALIDCALL;
    std::lock_guard<std::mutex> lock(s_surfaceLocksMutex);
    auto it = s_surfaceLocks.find(surf);
    if (it == s_surfaceLocks.end())
        return D3DERR_INVALIDCALL; // not locked
    std::free(it->second.bits);
    s_surfaceLocks.erase(it);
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
    desc->Usage = 0; // not stored on MetalSurface (Phase 1 stub)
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
        // defensive only.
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
    Metal_TextureUnlock(tex);
    return D3D_OK;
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
    // Phase 1 stub: tex is nil — the resources agent links this surface
    // to the texture's MTLTexture level.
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
    return D3D_OK; // Phase 1 stub.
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
    Metal_TextureUnlock(tex);
    return D3D_OK;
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
    *surface = nullptr;
    // Phase 1 stub: declared, never called (DESIGN §1b). D3D_OK with a null
    // surface; the resources agent wires it to the cube face slice.
    static bool logged = false;
    if (!logged) {
        logged = true;
        Metal_Log("GetCubeMapSurface: Phase 1 stub (face=%d level=%u)", (int)face, level);
    }
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DVolumeTexture9
// ---------------------------------------------------------------------------
HRESULT IDirect3DVolumeTexture9::LockBox(UINT level, D3DLOCKED_BOX *lockedBox, const D3DBOX *box, DWORD flags)
{
    (void)box; (void)flags;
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
    void *bits = std::malloc(size ? size : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    tex->staging = bits;
    tex->stagingLevel = level;
    tex->stagingFace = 0;
    tex->stagingSize = size;
    tex->stagingRowPitch = rowPitch;
    lockedBox->RowPitch = (INT)rowPitch;
    lockedBox->SlicePitch = (INT)slicePitch;
    lockedBox->pBits = bits;
    return D3D_OK;
}

HRESULT IDirect3DVolumeTexture9::UnlockBox(UINT level)
{
    MetalTexture *tex = Metal_Unwrap<MetalTexture>(this);
    if (!tex || !tex->staging || tex->stagingLevel != level)
        return D3DERR_INVALIDCALL;
    Metal_TextureUnlock(tex);
    return D3D_OK;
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
