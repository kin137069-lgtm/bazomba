// metal_present.mm — swap chain + presentation for the native Metal backend.
//
// Real path (DESIGN.md §5): GetSwapChain(0) / GetBackBuffer(0,0,MONO)
// return handles wrapping the CAMetalLayer's current drawable texture;
// Present -> [layer nextDrawable], encode the frame into
// drawable.texture, [commandBuffer presentDrawable:], commit. Vsync is
// FIFO (implicit in the drawable pipeline) + the engine's com_maxfps 30
// cap. Frame latency mirrors d3d9.maxFrameLatency=1 — a 1-deep in-flight
// MTLCommandBuffer semaphore (MetalDeviceState::frameSemaphore); the
// wait happens exactly once per frame, BEFORE the drawable is acquired
// (Metal_WaitForFrameSlot in metal_device.mm), and the completion
// handler of the command buffer Present commits signals it.
//
// Backbuffer design: the backbuffer surface is a PLACEHOLDER (tex stays
// nil, cached once per device by Metal_BackbufferSurface). The render
// pass's colour attachment is the drawable texture, acquired lazily at
// the first draw of the frame that targets the backbuffer (or in Present
// if no draw happened). drawableSize is pinned to the backbuffer size
// (fix-17 finding: the CAMetalLayer drawableSize was never set, so it
// defaulted to bounds x contentsScale — 2436x1125 physical on the
// 11 Pro — while the swapchain was 812x375, rendering zoomed/cropped).
// On this branch IOS_DisplayRenderSize is the 812x375 stub — the pp
// backbuffer size is used (812x375 Native; Sharp 1624x750 comes later
// with the fix-17 merge). The layer then upscales the drawable to the
// screen, matching the DXVK behaviour.

#include <windows.h>

#include <dispatch/dispatch.h>

#include "metal_internal.h"

// Draws agent (defined in metal_device.mm).
void Metal_WaitForFrameSlot(MetalDeviceState *state);
void Metal_SignalFrameSlot(MetalDeviceState *state);
bool Metal_FrameSlotWaited();
void Metal_PresentPassSetup(MetalDeviceState *state);
void Metal_EndFrameBookkeeping(MetalDeviceState *state);
id<MTLTexture> Metal_EnsureDrawableTexture(MetalDeviceState *state);
// Render-pass agent (defined in metal_target.mm).
void Metal_EndRenderPass(MetalDeviceState *state);

namespace {

// The one cached backbuffer placeholder surface (tex stays nil — see the
// file header). The app creates one device, so one surface is enough;
// Reset syncs its size/format from the device state.
MetalSurface *s_backbufferSurface = nullptr;
// Last drawableSize applied to the layer (guard: setting it every frame
// would reallocate the drawable backing store each time).
unsigned s_lastDrawableW = 0, s_lastDrawableH = 0;

} // namespace

// Pin the CAMetalLayer drawableSize to the render (backbuffer) size.
// Called from Present and Reset (CreateDevice lives in metal_factory.mm
// and does not set it — the first Present pins it).
void Metal_SetDrawableSize(MetalDeviceState *state)
{
    if (!state || !state->layer)
        return;
    const unsigned w = state->backBufferWidth;
    const unsigned h = state->backBufferHeight;
    if (w == s_lastDrawableW && h == s_lastDrawableH)
        return;
    state->layer.drawableSize = CGSizeMake(w, h);
    s_lastDrawableW = w;
    s_lastDrawableH = h;
    Metal_Log("present: drawableSize pinned to %ux%u", w, h);
}

// The backbuffer placeholder surface for a device: created once, then
// synced to the device's backbuffer size/format on every call (Reset
// changes them). tex stays nil — the drawable texture is resolved at
// draw/present time (see the file header).
MetalSurface *Metal_BackbufferSurface(MetalDeviceState *state)
{
    if (!state)
        return nullptr;
    if (!s_backbufferSurface) {
        s_backbufferSurface = new(std::nothrow) MetalSurface;
        if (!s_backbufferSurface)
            return nullptr;
    }
    s_backbufferSurface->device = state->device;
    s_backbufferSurface->format = state->backBufferFormat;
    s_backbufferSurface->width = state->backBufferWidth;
    s_backbufferSurface->height = state->backBufferHeight;
    s_backbufferSurface->isDepth = false;
    return s_backbufferSurface;
}

// Present one frame.
HRESULT Metal_Present(MetalDeviceState *state)
{
    if (!state)
        return D3D_OK;
    Metal_SetDrawableSize(state);
    if (state->encoder)
        Metal_EndRenderPass(state);
    // Pending Clear() with no following draw, or a frame with no pass
    // at all (black frame so the app does not stall).
    Metal_PresentPassSetup(state);
    if (!state->queue)
        return D3D_OK;
    // Acquire the drawable (waits for the frame slot first, if the
    // frame has not waited yet).
    id<MTLTexture> drawableTex = Metal_EnsureDrawableTexture(state);
    const bool waited = Metal_FrameSlotWaited();
    if (!drawableTex || !state->drawable) {
        // No drawable: commit any encoded work so the frame-slot wait
        // is balanced by its completion handler, then give up the frame.
        if (state->cmdBuf) {
            if (waited) {
                [state->cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                    (void)cb;
                    Metal_SignalFrameSlot(state);
                }];
            }
            [state->cmdBuf commit];
            Metal_NotePresentCommit(); // drawdiag: command buffer committed
            state->cmdBuf = nil;
        } else if (waited) {
            Metal_SignalFrameSlot(state);
        }
        Metal_EndFrameBookkeeping(state);
        return D3D_OK;
    }
    if (!state->cmdBuf) {
        state->cmdBuf = [state->queue commandBuffer];
        if (!state->cmdBuf) {
            if (waited)
                Metal_SignalFrameSlot(state);
            Metal_EndFrameBookkeeping(state);
            return D3D_OK;
        }
        state->cmdBuf.label = @"MetalFrame";
    }
    // One signal per frame, attached to the command buffer committed
    // here. The handler only signals the semaphore — it never touches
    // the wait flag (see metal_device.mm).
    if (waited) {
        [state->cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            (void)cb;
            Metal_SignalFrameSlot(state);
        }];
    }
    [state->cmdBuf presentDrawable:state->drawable];
    [state->cmdBuf commit];
    Metal_NotePresentCommit(); // drawdiag: command buffer committed
    state->cmdBuf = nil;
    state->drawable = nil;
    Metal_EndFrameBookkeeping(state);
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
    // The only live present (rb_backend.cpp:4884) lands here every frame.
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
    // Same placeholder surface as the device's GetBackBuffer (tex stays
    // nil; the drawable texture is resolved at draw/present time).
    MetalSurface *native = Metal_BackbufferSurface(sc->state);
    if (!native)
        return E_OUTOFMEMORY;
    return Metal_Wrap(native, surface);
}

} // namespace kisak_d3d9
