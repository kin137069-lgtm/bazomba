// metal_present.mm — swap chain + presentation for the native Metal backend.
//
// Real path (DESIGN.md §5): GetSwapChain(0) / GetBackBuffer(0,0,MONO)
// return handles wrapping the CAMetalLayer's current drawable texture;
// Present -> [layer nextDrawable], encode the frame into
// drawable.texture, [commandBuffer presentDrawable:], commit. Vsync is
// FIFO (implicit in the drawable pipeline). FPSFREE: com_maxfps 0,
// no engine cap; presentation is panel-vsync-bound. Frame latency mirrors d3d9.maxFrameLatency=1 — a 1-deep in-flight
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

#include <chrono>
#include <ctime>
#include <dispatch/dispatch.h>

#include "metal_internal.h"
extern "C" void IOS_BgCounterInc(int);

// Draws agent (defined in metal_device.mm).
void Metal_WaitForFrameSlot(MetalDeviceState *state);
void Metal_SignalFrameSlot(MetalDeviceState *state);
void Metal_ConsumeFrameSlotForCommit(MetalDeviceState *state, id<MTLCommandBuffer> cb);
bool Metal_FrameSlotWaited();
void Metal_PresentPassSetup(MetalDeviceState *state);
void Metal_EndFrameBookkeeping(MetalDeviceState *state);
void Metal_NoteFramePresented(void); // BGRETURN (metal_device.mm)
extern "C" unsigned Metal_PresentLag191(void);
extern "C" void Metal_NotePresentCommit191(void);
extern "C" void Metal_Stage194(int);
extern "C" void Metal_NotePresentSkip194(void);
extern "C" unsigned Metal_PresentSkip194(void);
extern "C" int IOS_AppInBackground(void); // BGRETURN (ios_main.mm)
id<MTLTexture> Metal_EnsureDrawableTexture(MetalDeviceState *state);
// Build Q: screen size in points (ios_main.mm) — the contentsScale is
// backBufferWidth / screenPointsWidth.
extern "C" void IOS_ScreenSize(int *width, int *height);
// Render-pass agent (defined in metal_target.mm).
void Metal_EndRenderPass(MetalDeviceState *state);

namespace {

// 1 FPS stall proof (FINDINGS-20261211-1fps-stall.md): presentDrawable /
// commit and drawable acquisition were untimed, so a ~1 s block inside
// either left no log signature. Time both here; log only >50 ms,
// throttled to 1/s. NOTE: the usual nextDrawable site is
// Metal_EnsureDrawableTexture in metal_device.mm — timing that call
// itself is the integrator's line; the ensure call below covers the
// no-draw/black-frame path where acquisition happens in Present.
void Metal_LogSlowPresent(const char *what, double ms) {
    if (ms <= 50.0) return;
    static std::chrono::steady_clock::time_point s_lastLog{};
    const auto now = std::chrono::steady_clock::now();
    if (now - s_lastLog < std::chrono::seconds(1)) return;
    s_lastLog = now;
    Metal_Log("present: %s took %.0f ms frame=%u", what, ms,
              Metal_GetFrameIndex());
}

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
//
// Build Q (single writer): this is now the ONLY writer of the layer's
// drawableSize AND contentsScale. BO1View layoutSubviews used to write
// drawableSize = render size (1624x750 on Sharp) while this wrote the
// backbuffer size (812x375) — two writers disagreeing, and the guard below
// only compared against its own last write, so once layout flipped the layer
// to 1624 the next Present saw 812 == s_lastDrawableW and returned without
// re-pinning (the layer stayed 1624 until the next layout pass, while the
// engine viewport stayed 812x375 — the black view / orange seam after
// backgrounding, and the bottom line). The guard now compares against the
// layer's CURRENT drawableSize, so a layout flip is corrected on the next
// Present. contentsScale = backBufferWidth / screenPointsWidth: a 812px
// drawable at scale 1.0 fills the 812pt-wide view exactly (the old code
// left contentsScale at 2.0, so an 812px drawable occupied only 406pt).
void Metal_SetDrawableSize(MetalDeviceState *state)
{
    if (!state || !state->layer)
        return;
    const unsigned w = state->backBufferWidth;
    const unsigned h = state->backBufferHeight;
    int sw = 0, sh = 0;
    IOS_ScreenSize(&sw, &sh);
    const CGFloat scale = (sw > 0) ? (CGFloat)w / (CGFloat)sw : 1.0;
    // Guard against the layer's CURRENT size (not a cached last-write):
    // if a layout pass flipped the layer, correct it on the next Present.
    if (state->layer.drawableSize.width == w && state->layer.drawableSize.height == h
        && state->layer.contentsScale == scale)
        return;
    state->layer.drawableSize = CGSizeMake(w, h);
    state->layer.contentsScale = scale;
    s_lastDrawableW = w;
    s_lastDrawableH = h;
    Metal_Log("present: drawableSize pinned to %ux%u scale=%.2f", w, h, (double)scale);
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
static HRESULT Metal_PresentInner(MetalDeviceState *state)
{
    if (!state)
        return D3D_OK;
    Metal_SetDrawableSize(state);
    if (state->encoder)
        Metal_EndRenderPass(state);
    // Pending Clear() with no following draw, or a frame with no pass
    // at all (black frame so the app does not stall).
    Metal_PresentPassSetup(state);
    // ENCODE192: PresentPassSetup may leave the shared blit encoder
    // open (edge paint batching). End it before presentDrawable /
    // commit — no encoder may be open at commit.
    Metal_EndRenderPass(state);
    if (!state->queue) {
        // PHASE190: never abandon a waited frame slot.
        if (Metal_FrameSlotWaited())
            Metal_SignalFrameSlot(state);
        Metal_EndFrameBookkeeping(state);
        return D3D_OK;
    }
    // Acquire the drawable (waits for the frame slot first, if the
    // frame has not waited yet).
    const auto ensureStart = std::chrono::steady_clock::now();
    id<MTLTexture> drawableTex = Metal_EnsureDrawableTexture(state);
    Metal_LogSlowPresent("ensureDrawable",
        std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - ensureStart).count());
    const bool waited = Metal_FrameSlotWaited();
    if (!drawableTex || !state->drawable) {
        // No drawable: commit any encoded work so the frame-slot wait
        // is balanced by its completion handler, then give up the frame.
        if (state->cmdBuf) {
            if (waited) {
                // CRASH193: never addCompletedHandler after commit.
                if (state->cmdBuf.status < MTLCommandBufferStatusCommitted) {
                    [state->cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                        (void)cb;
                        Metal_SignalFrameSlot(state);
                    }];
                } else {
                    Metal_SignalFrameSlot(state);
                }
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
        // CRASH193: never addCompletedHandler after commit.
        if (state->cmdBuf.status < MTLCommandBufferStatusCommitted) {
            [state->cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                (void)cb;
                Metal_SignalFrameSlot(state);
            }];
        } else {
            Metal_SignalFrameSlot(state);
        }
    }
    const auto commitStart = std::chrono::steady_clock::now();
    // BGRETURN: never present while backgrounded (occluded present
    // stalls the drawable pool ~1 s/frame = 1 fps on return). Commit
    // without present; the completion handler still signals the
    // frame slot, so pacing stays balanced.
    if (IOS_AppInBackground()) {
        { IOS_BgCounterInc(3); }
        static bool s_bgPresentLogged = false;
        if (!s_bgPresentLogged) {
            s_bgPresentLogged = true;
            Metal_Log("present: background gate — present skipped, commit only");
        }
    } else {
        // BGRETURN: count frames the compositor actually presents,
        // beside the attempt counter (tick presentFps= vs fps=).
        // FREEZE191: cap present backlog. Build190 logs rendered 53 /
        // presented 1 in a second, then froze; do not queue unbounded
        // presents ahead of the compositor. Bounded 250ms catch-up.
        Metal_Stage194(5);
        // FREEZE194: pool is 3 drawables; lag>3 means compositor
        // stopped presenting (build193 stuck at lag=7 forever).
        // Bounded wait, then skip presentDrawable (commit only) so
        // the engine never blocks on a dead compositor; probe a
        // real present every 60 skips to recover when it returns.
        bool skipPresent194 = false;
        if (Metal_PresentLag191() > 3) {
            const auto lagStart194 = std::chrono::steady_clock::now();
            while (Metal_PresentLag191() > 3 &&
                   std::chrono::duration<double, std::milli>(
                       std::chrono::steady_clock::now() - lagStart194).count() < 100.0) {
                struct timespec ts{0, 1000000};
                nanosleep(&ts, nullptr);
            }
            if (Metal_PresentLag191() > 3 && (Metal_PresentSkip194() % 60) != 59)
                skipPresent194 = true;
        }
        if (skipPresent194) {
            Metal_NotePresentSkip194();
            static double s_lastSkipLog194 = 0;
            double skipNow194 = CFAbsoluteTimeGetCurrent();
            if (skipNow194 - s_lastSkipLog194 >= 1.0) {
                s_lastSkipLog194 = skipNow194;
                Metal_Log("freeze194: present skipped lag=%u skips=%u frame=%u",
                          Metal_PresentLag191(), Metal_PresentSkip194(), Metal_GetFrameIndex());
            }
        } else if (Metal_PresentLag191() > 8) {
            const auto lagStart = std::chrono::steady_clock::now();
            while (Metal_PresentLag191() > 4 &&
                   std::chrono::duration<double, std::milli>(
                       std::chrono::steady_clock::now() - lagStart).count() < 250.0) {
                struct timespec ts{0, 1000000};
                nanosleep(&ts, nullptr);
            }
            static double s_lastLagLog = 0;
            double lagNow = CFAbsoluteTimeGetCurrent();
            if (lagNow - s_lastLagLog >= 1.0) {
                s_lastLagLog = lagNow;
                Metal_Log("freeze191: present backlog lag=%u frame=%u",
                          Metal_PresentLag191(), Metal_GetFrameIndex());
            }
        }
        if (!skipPresent194) {
            Metal_NotePresentCommit191();
            [state->drawable addPresentedHandler:^(id<MTLDrawable> d) {
                (void)d;
                Metal_NoteFramePresented();
            }];
            [state->cmdBuf presentDrawable:state->drawable];
        }
    }
    [state->cmdBuf commit];
    Metal_LogSlowPresent("commit",
        std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - commitStart).count());
    Metal_NotePresentCommit(); // drawdiag: command buffer committed
    state->cmdBuf = nil;
    state->drawable = nil;
    Metal_EndFrameBookkeeping(state);
    return D3D_OK;
}

// POOLFIX: engine thread never returns to a runloop pool; drain
// per-frame autoreleased temporaries here.
HRESULT Metal_Present(MetalDeviceState *state)
{
    @autoreleasepool {
        return Metal_PresentInner(state);
    }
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
    HRESULT hr = Metal_Wrap(native, surface);
    if (hr == S_OK)
        Metal_TakeImmortalRefOnce(native, *surface); // BOUNDFIX singleton
    return hr;
}

} // namespace kisak_d3d9
