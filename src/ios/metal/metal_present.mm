// metal_present.mm — swap chain + presentation for the native Metal backend
// (Phase 1 skeleton: Present returns D3D_OK, GetBackBuffer returns a surface
// wrapping a nil texture; no drawable is acquired yet).
//
// Real path (impl-draws-present agent, DESIGN.md §5): GetSwapChain(0) /
// GetBackBuffer(0,0,MONO) return handles wrapping the CAMetalLayer's current
// drawable texture; Present -> [layer nextDrawable], encode the frame into
// drawable.texture, [commandBuffer presentDrawable:], commit. Vsync is FIFO
// (implicit in the drawable pipeline) + the engine's com_maxfps 30 cap.
// Frame latency mirrors d3d9.maxFrameLatency=1 — a 1-deep in-flight
// MTLCommandBuffer semaphore (MetalDeviceState::frameSemaphore).
// Open question (§5): drawableSize is never set in code (defaults from
// bounds x contentsScale, likely 2436x1125 physical) while
// IOS_DisplayRenderSize hardcodes 812x375 even in Sharp mode — verify the
// real drawable size from a diag geometry: line before choosing between
// rendering 1624x750 into an intermediate + blit/scale to the drawable, or
// sizing the drawable to the backbuffer.

#include <windows.h>

#include "metal_internal.h"

// Present one frame. Phase 1 stub: D3D_OK, no drawable acquired.
HRESULT Metal_Present(MetalDeviceState *state)
{
    (void)state;
    return D3D_OK;
}

namespace kisak_d3d9 {

// ---------------------------------------------------------------------------
// IDirect3DSwapChain9
// ---------------------------------------------------------------------------
HRESULT IDirect3DSwapChain9::Present(const RECT *srcRect, const RECT *dstRect, HWND destWindowOverride,
                                     const void *dirtyRegion, DWORD flags)
{
    (void)srcRect; (void)dstRect; (void)destWindowOverride; (void)dirtyRegion; (void)flags;
    // Phase 1 stub: the only live present (rb_backend.cpp:4884) lands here
    // every frame — D3D_OK keeps the frame loop turning with no GPU work.
    MetalSwapChain *sc = Metal_Unwrap<MetalSwapChain>(this);
    return Metal_Present(sc ? sc->state : nullptr);
}

HRESULT IDirect3DSwapChain9::GetBackBuffer(UINT backBuffer, D3DBACKBUFFER_TYPE type, IDirect3DSurface9 **surface)
{
    (void)type;
    if (!surface || backBuffer != 0)
        return D3DERR_INVALIDCALL;
    MetalSwapChain *sc = Metal_Unwrap<MetalSwapChain>(this);
    if (!sc || !sc->state)
        return D3DERR_INVALIDCALL;
    MetalSurface *native = new(std::nothrow) MetalSurface;
    if (!native)
        return E_OUTOFMEMORY;
    native->format = sc->state->backBufferFormat;
    native->width = sc->width;
    native->height = sc->height;
    // Phase 1 stub: tex is nil — the present agent returns the drawable
    // texture here. Logged once so a stray call is visible in the log.
    static bool logged = false;
    if (!logged) {
        logged = true;
        Metal_Log("swapchain GetBackBuffer: Phase 1 stub (nil texture)");
    }
    return Metal_Wrap(native, surface);
}

} // namespace kisak_d3d9
