// metal_device.mm — IDirect3DDevice9 for the native Metal backend (Phase 1
// skeleton: every method defined, returning D3D_OK / sensible defaults; no
// GPU work is encoded yet — the draws agent fills in the draw/state paths).
//
// Also owns: Metal_DeviceState() (the accessor declared in metal_internal.h),
// IDirect3DResource9::{SetPriority,PreLoad},
// IDirect3DVertexDeclaration9::GetDeclaration, and the creation-parameters
// map behind GetCreationParameters (MetalDeviceState has no field for them).

#include <windows.h>

#include <algorithm>
#include <cstring>
#include <mutex>
#include <unordered_map>
#include <unordered_set>

#include "metal_internal.h"

namespace kisak_d3d9 {
// Device-caps filler (defined in metal_factory.mm).
void Metal_FillDeviceCaps(UINT adapter, D3DCAPS9 *caps);
} // namespace kisak_d3d9

// Present agent (defined in metal_present.mm).
HRESULT Metal_Present(MetalDeviceState *state);

// The texture set lives in metal_factory.mm; this forward declaration keeps
// the shared-contract header change to the coordinator-authorized items only.
std::unordered_set<const void *> &Metal_TextureSet();

namespace {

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

} // namespace

void Metal_StoreCreationParams(MetalDeviceState *state, const D3DDEVICE_CREATION_PARAMETERS &params)
{
    std::lock_guard<std::mutex> lock(s_creationParamsMutex);
    s_creationParams[state] = params;
}

MetalDeviceState *Metal_DeviceState(IDirect3DDevice9 *device)
{
    return Metal_Unwrap<MetalDeviceState>(device);
}

namespace kisak_d3d9 {

// ---------------------------------------------------------------------------
// IDirect3DResource9 (shared by textures / buffers / surfaces)
// ---------------------------------------------------------------------------
DWORD IDirect3DResource9::SetPriority(DWORD priority)
{
    (void)priority;
    return 0; // Phase 1 stub: priority is a hint; nothing evicts yet.
}

void IDirect3DResource9::PreLoad()
{
    // Phase 1 stub: hint only, nothing to preload yet.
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
    return D3D_OK; // Phase 1 stub: no device loss on Metal.
}

UINT IDirect3DDevice9::GetAvailableTextureMem()
{
    return 2u * 1024u * 1024u * 1024u; // Phase 1 stub: budgeting only.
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
    // Phase 1 stub: update the backbuffer size/format; drawable-dependent
    // state is recreated by the present agent on the next Present.
    state->backBufferWidth = pp->BackBufferWidth ? pp->BackBufferWidth : state->backBufferWidth;
    state->backBufferHeight = pp->BackBufferHeight ? pp->BackBufferHeight : state->backBufferHeight;
    state->backBufferFormat = pp->BackBufferFormat != D3DFMT_UNKNOWN ? pp->BackBufferFormat : state->backBufferFormat;
    state->presentationInterval = pp->PresentationInterval;
    state->windowed = pp->Windowed != FALSE;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::Present(const RECT *srcRect, const RECT *dstRect, HWND destWindowOverride, const void *dirtyRegion)
{
    (void)srcRect; (void)dstRect; (void)destWindowOverride; (void)dirtyRegion;
    // Phase 1 stub: device Present has zero live call sites (the only live
    // present is swap-chain Present, rb_backend.cpp:4884) — delegate to the
    // present agent, which is also a D3D_OK stub for now.
    return Metal_Present(Metal_DeviceState(this));
}

HRESULT IDirect3DDevice9::GetSwapChain(UINT swapChainIndex, IDirect3DSwapChain9 **swapChain)
{
    if (swapChainIndex != 0 || !swapChain)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    MetalSwapChain *native = new(std::nothrow) MetalSwapChain;
    if (!native)
        return E_OUTOFMEMORY;
    native->state = state;
    native->width = state->backBufferWidth;
    native->height = state->backBufferHeight;
    native->backbuffer.format = state->backBufferFormat;
    native->backbuffer.width = state->backBufferWidth;
    native->backbuffer.height = state->backBufferHeight;
    // Phase 1 stub: backbuffer.tex is nil until the present agent wires
    // the drawable texture in (metal_present.mm).
    return Metal_Wrap(native, swapChain);
}

HRESULT IDirect3DDevice9::GetBackBuffer(UINT swapChainIndex, UINT backBuffer, D3DBACKBUFFER_TYPE type, IDirect3DSurface9 **surface)
{
    (void)type;
    if (swapChainIndex != 0 || backBuffer != 0 || !surface)
        return D3DERR_INVALIDCALL;
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = state->backBufferFormat;
    native->width = state->backBufferWidth;
    native->height = state->backBufferHeight;
    // Phase 1 stub: tex is nil — the present agent will return the
    // drawable texture here (metal_present.mm).
    return Metal_Wrap(native, surface);
}

void IDirect3DDevice9::SetGammaRamp(UINT swapChainIndex, DWORD flags, const D3DGAMMARAMP *ramp)
{
    (void)swapChainIndex; (void)flags; (void)ramp;
    // Phase 1 stub: no gamma-ramp path on iOS.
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
    return Metal_Wrap(native, ib);
}

HRESULT IDirect3DDevice9::CreateRenderTarget(UINT width, UINT height, D3DFORMAT format, D3DMULTISAMPLE_TYPE multiSample,
                                             DWORD multiSampleQuality, BOOL lockable, IDirect3DSurface9 **surface, HANDLE *sharedHandle)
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
    // Phase 1 stub: tex is nil — the resources agent creates the
    // MTLTexture here (metal_target.mm).
    return Metal_Wrap(native, surface);
}

HRESULT IDirect3DDevice9::CreateDepthStencilSurface(UINT width, UINT height, D3DFORMAT format, D3DMULTISAMPLE_TYPE multiSample,
                                                    DWORD multiSampleQuality, BOOL discard, IDirect3DSurface9 **surface, HANDLE *sharedHandle)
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
    // Phase 1 stub: tex is nil — the resources agent creates the
    // MTLTexture here (metal_target.mm).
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
    // Phase 1 stub: tex is nil — the resources agent creates the
    // MTLTexture here (metal_target.mm).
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
    // Phase 1 stub: vertexDesc stays nil — the draws agent builds the
    // MTLVertexDescriptor from the element array.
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
    native->version = function[0] & 0xFFFF; // 0x0300 for SM3
    native->bytecode = function; // borrowed from loadDef (not owned)
    native->bytecodeSize = 0;    // unknown here — the shader agent walks
                                 // the token stream to END to size it.
    // Phase 1 stub: not compiled yet (Metal_CompileShader, metal_shader.mm).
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
    native->version = function[0] & 0xFFFF; // 0x0300 for SM3
    native->bytecode = function; // borrowed from loadDef (not owned)
    native->bytecodeSize = 0;    // unknown here — see CreateVertexShader.
    // Phase 1 stub: not compiled yet (Metal_CompileShader, metal_shader.mm).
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
    return Metal_Wrap(native, query);
}

// ---------------------------------------------------------------------------
// IDirect3DDevice9 — copies / readback
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::UpdateSurface(IDirect3DSurface9 *src, const RECT *srcRect, IDirect3DSurface9 *dst, const POINT *dstPoint)
{
    (void)src; (void)srcRect; (void)dst; (void)dstPoint;
    return D3D_OK; // Phase 1 stub.
}

HRESULT IDirect3DDevice9::UpdateTexture(IDirect3DBaseTexture9 *src, IDirect3DBaseTexture9 *dst)
{
    (void)src; (void)dst;
    return D3D_OK; // Phase 1 stub.
}

HRESULT IDirect3DDevice9::GetRenderTargetData(IDirect3DSurface9 *renderTarget, IDirect3DSurface9 *destSurface)
{
    (void)renderTarget; (void)destSurface;
    return D3D_OK; // Phase 1 stub: the resources agent adds the real
                   // GPU->CPU blit path (screenshots + readback).
}

HRESULT IDirect3DDevice9::StretchRect(IDirect3DSurface9 *src, const RECT *srcRect, IDirect3DSurface9 *dst,
                                      const RECT *dstRect, D3DTEXTUREFILTERTYPE filter)
{
    (void)src; (void)srcRect; (void)dst; (void)dstRect; (void)filter;
    return D3D_OK; // Phase 1 stub: the resources agent adds the blit /
                   // draw-based resolve (postfx resolves are hot).
}

HRESULT IDirect3DDevice9::ColorFill(IDirect3DSurface9 *surface, const RECT *rect, D3DCOLOR color)
{
    (void)surface; (void)rect; (void)color;
    // Phase 1 stub: D3D_OK for link safety (DESIGN §1b lists ColorFill as
    // never called; D3DERR_INVALIDCALL would also be defensible).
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
    state->renderTarget = renderTarget;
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
    state->depthStencil = depthStencil;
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
    state->inScene = true;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::EndScene()
{
    MetalDeviceState *state = Metal_DeviceState(this);
    if (!state)
        return D3DERR_INVALIDCALL;
    state->inScene = false;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::Clear(DWORD count, const D3DRECT *rects, DWORD flags, D3DCOLOR color, float z, DWORD stencil)
{
    (void)count; (void)rects; (void)flags; (void)color; (void)z; (void)stencil;
    return D3D_OK; // Phase 1 stub: no render pass is encoded yet.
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
    if (idx < 256)
        s->renderState[idx] = value;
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

HRESULT IDirect3DDevice9::SetTexture(DWORD stage, IDirect3DBaseTexture9 *texture)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (stage < 20)
        s->boundTexture[stage] = texture;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetTextureStageState(DWORD stage, D3DTEXTURESTAGESTATETYPE type, DWORD value)
{
    (void)stage; (void)type; (void)value;
    return D3D_OK; // Phase 1 stub: fixed-function stage state is unused.
}

HRESULT IDirect3DDevice9::SetSamplerState(DWORD sampler, D3DSAMPLERSTATETYPE type, DWORD value)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (sampler < 20 && (unsigned)type < 32)
        s->samplerState[sampler][(unsigned)type] = value;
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
// IDirect3DDevice9 — draws (Phase 1 stubs: no GPU work yet)
// ---------------------------------------------------------------------------
HRESULT IDirect3DDevice9::DrawPrimitive(D3DPRIMITIVETYPE type, UINT startVertex, UINT primitiveCount)
{
    (void)type; (void)startVertex; (void)primitiveCount;
    return D3D_OK; // Phase 1 stub.
}

HRESULT IDirect3DDevice9::DrawIndexedPrimitive(D3DPRIMITIVETYPE type, INT baseVertexIndex, UINT minVertexIndex,
                                               UINT numVertices, UINT startIndex, UINT primCount)
{
    (void)type; (void)baseVertexIndex; (void)minVertexIndex;
    (void)numVertices; (void)startIndex; (void)primCount;
    return D3D_OK; // Phase 1 stub: the draws agent implements the funnel.
}

HRESULT IDirect3DDevice9::DrawPrimitiveUP(D3DPRIMITIVETYPE type, UINT primitiveCount, const void *vertexData, UINT vertexStreamStride)
{
    (void)type; (void)primitiveCount; (void)vertexData; (void)vertexStreamStride;
    return D3D_OK; // Phase 1 stub.
}

HRESULT IDirect3DDevice9::SetVertexDeclaration(IDirect3DVertexDeclaration9 *decl)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    s->vertexDecl = decl;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetFVF(DWORD fvf)
{
    (void)fvf;
    return D3D_OK; // Phase 1 stub: the engine uses declarations, not FVF.
}

HRESULT IDirect3DDevice9::SetVertexShader(IDirect3DVertexShader9 *shader)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    s->vertexShader = shader;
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
    std::memcpy(&s->vsConst[startRegister][0], data, count * 4 * sizeof(float));
    ++s->vsConstVersion;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetPixelShader(IDirect3DPixelShader9 *shader)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    s->pixelShader = shader;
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
    std::memcpy(&s->psConst[startRegister][0], data, count * 4 * sizeof(float));
    ++s->psConstVersion;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetStreamSource(UINT streamNumber, IDirect3DVertexBuffer9 *vb, UINT offsetInBytes, UINT stride)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    if (streamNumber < 4) {
        s->streamSource[streamNumber] = vb;
        s->streamOffset[streamNumber] = offsetInBytes;
        s->streamStride[streamNumber] = stride;
    }
    return D3D_OK;
}

HRESULT IDirect3DDevice9::SetIndices(IDirect3DIndexBuffer9 *ib)
{
    MetalDeviceState *s = Metal_DeviceState(this);
    if (!s)
        return D3DERR_INVALIDCALL;
    s->indexBuffer = ib;
    return D3D_OK;
}

HRESULT IDirect3DDevice9::EvictManagedResources()
{
    return D3D_OK; // Phase 1 stub: nothing is kept resident yet.
}

} // namespace kisak_d3d9
