// metal_target.mm — render targets / depth stencil / StretchRect /
// readback / INTZ depth-copy for the native Metal backend (Phase 1
// resources: real RT/depth handling).
//
// Cross-module entry points defined here (the draws agent declares them
// locally in metal_device.mm and calls them from the device-method
// stubs there — the device methods themselves live in metal_device.mm,
// which this file must not edit):
//   void Metal_InitSurfaceTexture(MetalSurface *surf, id<MTLDevice> device);
//   HRESULT Metal_StretchRect(MetalDeviceState *state,
//       kisak_d3d9::IDirect3DSurface9 *src, const RECT *srcRect,
//       kisak_d3d9::IDirect3DSurface9 *dst, const RECT *dstRect,
//       kisak_d3d9::D3DTEXTUREFILTERTYPE filter);
//   HRESULT Metal_GetRenderTargetData(MetalDeviceState *state,
//       kisak_d3d9::IDirect3DSurface9 *renderTarget,
//       kisak_d3d9::IDirect3DSurface9 *destSurface);
//   void Metal_BeginRenderPass(MetalDeviceState *state,
//                              const MetalClearParams *clear); // null = no clear
//   void Metal_EndRenderPass(MetalDeviceState *state);
//   void Metal_ResolveDepthCopy(MetalDeviceState *state);
//   id<MTLTexture> Metal_DepthCopyTexture(MetalDeviceState *state);
//
// StretchRect backbuffer case (2026-12-08): R_Resolve(SAVED_SCREEN) in the
// frontend menu copies the current render target into an image. When the
// menu renders, that render target IS the backbuffer — whose surface is a
// PLACEHOLDER with tex == nil by design (metal_present.mm); the real
// texture is the CAMetalLayer drawable, resolved at draw time. The old
// StretchRect returned D3DERR_INVALIDCALL on the nil tex, and the engine
// treats any StretchRect failure as fatal (Com_Error ERR_FATAL), so the
// app died on every 'briefing' menu close. Metal_StretchRect now resolves
// a nil-tex surface to its real texture (backbuffer -> drawable, parent
// texture -> ensure GPU, standalone -> create now) before blitting, and
// logs the src/dst formats, sizes and the failure reason on every error
// path so a future failure names itself.
//
// INTZ / RESZ design (DESIGN.md §4):
//   The engine creates a depth texture with FourCC INTZ and samples the
//   depth buffer (R_RENDERTARGET_FLOAT_Z). R_ResolveIntZ_PC() early-returns
//   on DXVK — the current iOS build never resolves depth; it samples the
//   live depth texture directly. A native port cannot copy that behaviour:
//   Metal forbids sampling a depth texture bound as the depth attachment
//   in the same pass, and forbids a texture being both render-target and
//   shader-read in one pass.
//   Fix implemented here: Metal_ResolveDepthCopy copies the current depth
//   attachment into a separate shader-readable depth texture (same format
//   and size, usage shaderRead only) via a blit encoder, and
//   Metal_DepthCopyTexture returns that copy for binding.
//   CONTRACT (draws agent): call Metal_ResolveDepthCopy between the lit
//   pass and the first post-FX pass that samples depth (DoF, distortion,
//   god-rays), and bind the COPIED texture from Metal_DepthCopyTexture —
//   never the live depth attachment — in the depth-sampling shaders.
//   The copy texture lives in a file-static here, keyed by
//   (device, width, height, pixelFormat); one copy texture per size.
//   The nvintz technique variants (80-114) exist precisely because
//   shadows interact with the IntZ path — killing IntZ changes which
//   variants are valid; decide from the census + a shadow test scene
//   whether to remap them to non-nvintz counterparts or keep them fed
//   by the copy pass.
//
// StretchRect note (DXVK lesson): the engine's resolves are hot, and
// DXVK needed a preferFbColorCopy patch for them — a draw-based resolve
// is preferable long-term. This file implements the blit-encoder copy
// first (correct for same-format, same-size copies); if profiling shows
// the blit resolves on the hot path, replace them with a fullscreen-quad
// draw resolve in the draws agent, not here.

extern "C" void Metal_Log13PassBegin263(void *encPtr); // LOG13a/14e logging only, encCacheFix263 UNDONE issue6g
extern "C" void IOS_Log13Event(unsigned idx, unsigned long long v); // LOG13
extern "C" void IOS_Log14RtShape(unsigned,unsigned,unsigned); // LOG14f
#include <windows.h>
#include <ios/ios_log10.h> // LOG15 tvLink audit

#include <algorithm>
#include <cstdlib>
#include <cstring>

#include "metal_internal.h"
bool Metal_WaitCompletedBounded191(id<MTLCommandBuffer> cb, const char *what); // FREEZE191
extern "C" void IOS_BgCounterInc(int);

// Cross-module helpers (defined elsewhere; declared here for the
// StretchRect surface resolution below):
//   Metal_BackbufferSurface ......... metal_present.mm (placeholder surface)
//   Metal_EnsureDrawableTexture ..... metal_device.mm (current drawable)
//   Metal_TextureEnsureGPU .......... metal_texture.mm (create a texture's GPU texture)
MetalSurface *Metal_BackbufferSurface(MetalDeviceState *state);
extern "C" int IOS_AppInBackground(void); // BGRETURN (ios_main.mm)
id<MTLTexture> Metal_EnsureDrawableTexture(MetalDeviceState *state);
void Metal_ConsumeFrameSlotForCommit(MetalDeviceState *state, id<MTLCommandBuffer> cb); // PHASE190
bool Metal_TextureEnsureGPU(MetalTexture *tex);
// Defined below in this file (forward-declared for the resolver helper).
void Metal_InitSurfaceTexture(MetalSurface *surf, id<MTLDevice> device);

// ---------------------------------------------------------------------------
// Render-pass clear parameters (passed to Metal_BeginRenderPass).
// The draws agent's Clear() stashes these and hands them to the next
// BeginRenderPass; a null pointer means "no clear, load existing".
// ---------------------------------------------------------------------------
struct MetalClearParams {
    bool clearColor = false;
    float clearColorValue[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    bool clearDepth = false;
    float clearDepthValue = 1.0f;
    bool clearStencil = false;
    uint32_t clearStencilValue = 0;
};

unsigned s_encode192Passes = 0, s_encode192BlitEnc = 0;
unsigned s_encode192BlitOps = 0, s_encode192BlitReuse = 0;
unsigned s_encode192PassReuse = 0, s_encode192Readbacks = 0;

namespace {

// The depth-copy texture for the INTZ resolve (see header comment).
// One entry: recreated whenever (device, size, format) changes.
struct DepthCopyEntry {
    id<MTLDevice> device = nil;
    id<MTLTexture> tex = nil;
    unsigned width = 0, height = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    uint64_t countedBytes = 0; // P8: contributed to g_metalMemRtBytes
};
DepthCopyEntry s_depthCopy;

// ENCODE192 counters: Hamza photo 2026-12-14 showed Metal warnings
// "high CPU encoding cost" + "high number of interleaved blit command
// encoder and other types of encoders" in Campaign. fps1s carries
// these per second so the next logs prove encoder counts fell.

// End the active render encoder, if any. A blit encoder cannot run
// while a render encoder is active on the same command buffer.
void Metal_EndEncoder(MetalDeviceState *state)
{
    if (state) {
        // OCCQ: the pass that carried visBuffer is over.
        state->visBufferInPass = false;
        state->encoderDeferredEnd = false;
        if (state->encoder) {
            [state->encoder endEncoding];
            state->encoder = nil;
        }
        state->encoderRT = nullptr;
        state->encoderDS = nullptr;
        state->encoderColorTex = nil;
        state->encoderDepthTex = nil;
    }
}

// ENCODE192: end the shared blit encoder, if any.
void Metal_EndBlitEncoder(MetalDeviceState *state)
{
    if (state && state->blitEncoder) {
        [state->blitEncoder endEncoding];
        state->blitEncoder = nil;
    }
}

// ENCODE192: get a blit encoder, batching consecutive blits into ONE
// encoder on the frame command buffer. Ends the render encoder
// first. When the frame buffer exists the blit encoder stays open
// for the next blit (ended by BeginRenderPass/EndRenderPass/
// readback/Present); *own=false. With no frame buffer a fresh
// command buffer is created and *own=true: caller must endEncoding
// + commit it (and must not store it in state->blitEncoder).
id<MTLBlitCommandEncoder> Metal_BlitEncoder192(MetalDeviceState *state, bool *own,
                                               id<MTLCommandBuffer> *outCmdBuf)
{
    *own = false;
    *outCmdBuf = nil;
    if (!state || !state->queue)
        return nil;
    Metal_EndEncoder(state);
    if (state->blitEncoder) {
        ++s_encode192BlitReuse;
        *outCmdBuf = state->cmdBuf;
        return state->blitEncoder;
    }
    id<MTLCommandBuffer> cmdBuf = state->cmdBuf;
    if (!cmdBuf) {
        cmdBuf = [state->queue commandBuffer];
        if (!cmdBuf)
            return nil;
        *own = true;
    }
    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    if (!blit)
        return nil;
    ++s_encode192BlitEnc;
    if (!*own)
        state->blitEncoder = blit;
    *outCmdBuf = cmdBuf;
    return blit;
}

bool Metal_PixelFormatHasStencil(MTLPixelFormat fmt)
{
    // iOS has no Depth24Unorm_Stencil8 (macOS-only); the only depth+stencil
    // format is Depth32Float_Stencil8.
    return fmt == MTLPixelFormatDepth32Float_Stencil8;
}

// Resolve a surface to the MTLTexture a blit should use. A surface can
// legitimately lack a texture for three reasons, and each has a fix:
//   - GetSurfaceLevel surface whose parent was never uploaded: ensure the
//     parent GPU texture (same as SetRenderTarget) and link the surface
//     to it (level 0 shares the texture; deeper levels get a view).
//   - Backbuffer placeholder (tex stays nil by design): the current
//     drawable texture (same as the render pass / draws agent).
//   - Standalone surface never initialised: create its texture now.
// Returns nil only when no texture can be produced; callers log.
id<MTLTexture> Metal_ResolveSurfaceTexture(MetalDeviceState *state, MetalSurface *surf)
{
    if (!surf)
        return nil;
    // tvLink263 (issue6h): a parent-linked RT surface must ALWAYS
    // resolve to the parent image texture the engine samples (TV /
    // missile-cam / UI3D). A stale or orphan surf->tex means draws
    // land in a texture nobody samples and TVs cycle stale sky/
    // static/white. Repair the link instead of trusting it.
    if (surf->parentTexture && surf->parentLevel == 0) {
        if (Metal_TextureEnsureGPU(surf->parentTexture) && surf->parentTexture->tex) {
            if (surf->tex != surf->parentTexture->tex) {
                IOS_Log15Event(surf->tex ? 9 : 0, 1); // LOG15j mismatch / LOG15a link
                surf->tex = surf->parentTexture->tex;
            }
            return surf->tex;
        }
    }
    if (surf->tex)
        return surf->tex;
    if (surf->parentTexture) {
        if (Metal_TextureEnsureGPU(surf->parentTexture) && surf->parentTexture->tex) {
            if (surf->parentLevel == 0) {
                surf->tex = surf->parentTexture->tex;
            } else {
                surf->tex = [surf->parentTexture->tex
                    newTextureViewWithPixelFormat:surf->parentTexture->tex.pixelFormat
                                      textureType:MTLTextureType2D
                                           levels:NSMakeRange(surf->parentLevel, 1)
                                           slices:NSMakeRange(0, surf->parentTexture->faces)];
            }
            return surf->tex;
        }
        return nil;
    }
    if (state && Metal_BackbufferSurface(state) == surf)
        return Metal_EnsureDrawableTexture(state);
    Metal_InitSurfaceTexture(surf, state ? state->device : nil);
    return surf->tex;
}

// One-line surface description for StretchRect diagnostics: the D3D
// format/size the engine sees, plus what the blit will actually use.
void Metal_LogSurface(MetalDeviceState *state, const char *which, MetalSurface *surf, id<MTLTexture> resolved)
{
    if (!surf) {
        Metal_Log("StretchRect: %s surface is null", which);
        return;
    }
    const bool isBackbuffer = state && Metal_BackbufferSurface(state) == surf;
    if (resolved) {
        Metal_Log("StretchRect: %s surf=%p tex=%s fmt=%u %ux%u parent=%d backbuffer=%d resolvedTex fmt=%u %lux%lu",
                  which, (const void *)surf, surf->tex ? "set" : "nil",
                  unsigned(surf->format), surf->width, surf->height,
                  surf->parentTexture ? 1 : 0, isBackbuffer ? 1 : 0,
                  unsigned(resolved.pixelFormat),
                  (unsigned long)resolved.width, (unsigned long)resolved.height);
    } else {
        Metal_Log("StretchRect: %s surf=%p tex=%s fmt=%u %ux%u parent=%d backbuffer=%d resolvedTex=nil",
                  which, (const void *)surf, surf->tex ? "set" : "nil",
                  unsigned(surf->format), surf->width, surf->height,
                  surf->parentTexture ? 1 : 0, isBackbuffer ? 1 : 0);
    }
}

} // namespace

// ---------------------------------------------------------------------------
// Render-target / depth texture creation
// ---------------------------------------------------------------------------
// Create the MTLTexture for a surface (called by the draws agent's
// CreateRenderTarget / CreateDepthStencilSurface /
// CreateOffscreenPlainSurface after filling surf->device, or lazily here
// from the passed device). RT colour textures and depth textures use
// Private storage (depth textures MUST be Private on iOS) with
// renderTarget|shaderRead usage, so the texture can later be sampled
// (the engine unbinds an RT before sampling it — its own feedback-loop
// guard). Offscreen plain surfaces get the same treatment; CPU writes
// to them go through the surface-lock upload path in metal_texture.mm.
void Metal_InitSurfaceTexture(MetalSurface *surf, id<MTLDevice> device)
{
    if (!surf || surf->tex)
        return;
    if (!device)
        device = surf->device;
    if (!device) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("Metal_InitSurfaceTexture: no device for %ux%u surface", surf->width, surf->height);
        }
        return;
    }
    const MTLPixelFormat fmt = Metal_PixelFormatForD3D(surf->format, false);
    if (fmt == MTLPixelFormatInvalid) {
        Metal_Log("Metal_InitSurfaceTexture: no Metal format for D3D format %u (%ux%u)",
                  unsigned(surf->format), surf->width, surf->height);
        return;
    }
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2D;
    desc.pixelFormat = fmt;
    desc.width = std::max(1u, surf->width);
    desc.height = std::max(1u, surf->height);
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    desc.storageMode = MTLStorageModePrivate;
    desc.cpuCacheMode = MTLCPUCacheModeDefaultCache;
    id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
    if (!tex) {
        Metal_Log("Metal_InitSurfaceTexture: newTextureWithDescriptor failed for D3D format %u (%ux%u)",
                  unsigned(surf->format), surf->width, surf->height);
        return;
    }
    surf->tex = tex;
    surf->device = device;
    // P8: the ONLY site that sets countedRtBytes — parent-linked,
    // view and backbuffer surfaces stay 0 and never subtract.
    surf->countedRtBytes = (uint64_t)tex.allocatedSize;
    g_metalMemRtBytes.fetch_add(surf->countedRtBytes, std::memory_order_relaxed);
    g_metalMemRtCount.fetch_add(1, std::memory_order_relaxed);
}

// ---------------------------------------------------------------------------
// Render passes
// ---------------------------------------------------------------------------
// Begin a render pass against the device state's current (colour, depth)
// pair. Ends any current encoder first; creates a fresh command buffer
// when state->cmdBuf is nil. The colour target comes from
// state->renderTarget (falling back to the current drawable texture when
// the target surface has no texture yet — the backbuffer case); the
// depth target from state->depthStencil. With no colour texture at all
// the function logs and leaves state->encoder nil; draws must check
// that before encoding. Clear values come from `clear` (null = load).
void Metal_BeginRenderPass(MetalDeviceState *state, const MetalClearParams *clear)
{
    if (!state || !state->queue)
        return;
    Metal_EndEncoder(state);
    Metal_EndBlitEncoder(state); // ENCODE192: one encoder at a time
    if (!state->cmdBuf) {
        state->cmdBuf = [state->queue commandBuffer];
        if (!state->cmdBuf)
            return;
        state->cmdBuf.label = @"MetalFrame";
    }
    id<MTLTexture> colorTex = nil;
    bool realRT = false;
    if (state->renderTarget) {
        MetalSurface *rt = Metal_Unwrap<MetalSurface>(state->renderTarget);
        if (rt && rt != Metal_BackbufferSurface(state)) {
            realRT = true;
            colorTex = Metal_ResolveSurfaceTexture(state, rt); // tvLink263
            IOS_Log15Event(6, colorTex ? (unsigned long long)colorTex.width : 0); // LOG15g
        } else if (rt) {
            colorTex = rt->tex;
        }
    }
    if (!colorTex && realRT) {
        // tvLink263: never paint a real RT pass into the drawable;
        // that both corrupts the frame and starves the sampled RT.
        IOS_Log15Event(2, 1); // LOG15c drawable fallback blocked
        Metal_Log("Metal_BeginRenderPass: real RT unresolved, refusing drawable fallback");
        return;
    }
    if (!colorTex && state->drawable)
        colorTex = state->drawable.texture;
    if (!colorTex) {
        Metal_Log("Metal_BeginRenderPass: no colour texture (no render target, no drawable)");
        return;
    }
    // linefix (N): first backbuffer pass of the frame with no
    // pending clear — synthesise a black clear so the pass uses
    // MTLLoadActionClear instead of MTLLoadActionLoad. The game's
    // 2D projection shifts every fullscreen quad by (-0.5,-0.5) px
    // (R_CmdBufSet2D), so the last row/column are never rasterised;
    // on PC a per-frame clear hides the gap, but this backend never
    // clears the backbuffer and Load preserves the recycled
    // drawable's stale content — the warm line on black transition
    // frames. A black clear makes the unpainted edges black.
    // Safe: no pass samples the drawable before the first
    // backbuffer draw of the frame (postfx reads offscreen RTs;
    // SaveScreen/screenshot readbacks happen after the draws).
    // When a pending clear exists, apply it as today. Depth and
    // stencil keep the caller's clear (only the colour is forced).
    const MetalClearParams *colorClear = clear;
    MetalClearParams blackClear;
    bool isBackbuffer = (colorTex && state->drawable && colorTex == state->drawable.texture);
    // Build Q (linefix3): record that a backbuffer pass ran this frame, so
    // Metal_PresentPassSetup can gate the black synthesis on it (not on any
    // pass, which offscreen passes also set).
    if (isBackbuffer)
        s_frameHadBackbufferPass = true;
    if ( isBackbuffer && state->firstBackbufferPass )
    {
        state->firstBackbufferPass = false;
        if ( !colorClear || !colorClear->clearColor )
        {
            blackClear.clearColor = true;
            blackClear.clearColorValue[0] = 0.0f;
            blackClear.clearColorValue[1] = 0.0f;
            blackClear.clearColorValue[2] = 0.0f;
            blackClear.clearColorValue[3] = 1.0f;
            colorClear = &blackClear;
        }
    }
    MTLRenderPassDescriptor *desc = [MTLRenderPassDescriptor renderPassDescriptor];
    // OCCQ: every pass carries the occlusion visibility buffer (nil until
    // the first occlusion CreateQuery / kill switch off — mode stays
    // Disabled then). This is the only render-encoder site in src/ios/.
    desc.visibilityResultBuffer = state->visBuffer;
    desc.colorAttachments[0].texture = colorTex;
    desc.colorAttachments[0].loadAction = (colorClear && colorClear->clearColor) ? MTLLoadActionClear : MTLLoadActionLoad;
    if (colorClear && colorClear->clearColor)
        desc.colorAttachments[0].clearColor = MTLClearColorMake(colorClear->clearColorValue[0], colorClear->clearColorValue[1],
                                                                colorClear->clearColorValue[2], colorClear->clearColorValue[3]);
    desc.colorAttachments[0].storeAction = MTLStoreActionStore;
    if (state->depthStencil) {
        MetalSurface *ds = Metal_Unwrap<MetalSurface>(state->depthStencil);
        if (ds && !ds->tex)
            Metal_ResolveSurfaceTexture(state, ds); // tvLink263
        if (ds && ds->tex) {
            desc.depthAttachment.texture = ds->tex;
            desc.depthAttachment.loadAction = (clear && clear->clearDepth) ? MTLLoadActionClear : MTLLoadActionLoad;
            if (clear && clear->clearDepth)
                desc.depthAttachment.clearDepth = clear->clearDepthValue;
            desc.depthAttachment.storeAction = MTLStoreActionStore;
            if (Metal_PixelFormatHasStencil(ds->tex.pixelFormat)) {
                desc.stencilAttachment.texture = ds->tex;
                desc.stencilAttachment.loadAction = (clear && clear->clearStencil) ? MTLLoadActionClear : MTLLoadActionLoad;
                if (clear && clear->clearStencil)
                    desc.stencilAttachment.clearStencil = clear->clearStencilValue;
                desc.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
    }
    id<MTLRenderCommandEncoder> encoder = [state->cmdBuf renderCommandEncoderWithDescriptor:desc];
    if (!encoder) {
        Metal_Log("Metal_BeginRenderPass: renderCommandEncoderWithDescriptor returned nil");
        return;
    }
    state->encoder = encoder;
    Metal_Log13PassBegin263((__bridge void *)encoder); // LOG13a/14e count only, NO cache reset (encCacheFix263 undone)
    IOS_Log13Event(7, colorTex ? 1 : 0); // LOG13h rt tex switch/pass
    IOS_Log14RtShape(colorTex ? (unsigned)colorTex.width : 0, colorTex ? (unsigned)colorTex.height : 0, colorTex ? (unsigned)colorTex.pixelFormat : 0); // LOG14f
    state->visBufferInPass = state->visBuffer != nil;
    // ENCODE192: remember the exact attachments for EndScene reuse.
    ++s_encode192Passes;
    state->encoderRT = state->renderTarget;
    state->encoderDS = state->depthStencil;
    state->encoderColorTex = colorTex;
    state->encoderDepthTex = desc.depthAttachment.texture;
    state->encoderDeferredEnd = false;
}

// End the current render pass. No-op when no encoder is active. Does
// NOT commit the command buffer — Present owns the commit.
void Metal_EndRenderPass(MetalDeviceState *state)
{
    // ENCODE192: hard end — render AND shared blit encoder. Every
    // commit site (Present/Reset/query flush/readback) goes through
    // here or BeginRenderPass, so no encoder is open at commit.
    Metal_EndEncoder(state);
    Metal_EndBlitEncoder(state);
}

// Bottom-line fix (6h round, linefix3 follow-up): repaint the drawable's
// last row/column from the adjacent row/column. Proven mechanism: the
// first-backbuffer-pass black clear runs TOO EARLY (before the 3D draws
// repaint the edge), and the final postfx quad misses the last row/col
// via the R_CmdBufSet2D -0.5px shift + the VS half-pixel epilogue, so the
// edge keeps pre-postfx 3D pixels (the warm line). A same-texture blit
// replicating row H-2 -> H-1 and col W-2 -> W-1 after all draws is the
// direct repair: it paints exactly the pixels the quad missed, from
// pixels the quad did paint. Called from Metal_PresentPassSetup's
// hadBBPass branch (after every draw, before present).
//   - Fail safe: returns false (no paint, present continues unchanged)
//     when there is no drawable, the texture is under 2px, or the blit
//     cannot be encoded.
//   - framebufferOnly: the drawable is framebufferOnly=NO since the
//     6h round (ios_main.mm), so the blit CAN write it. If the layer is
//     ever flipped back to YES, the guard below detects it via the
//     property and SKIPS the paint (logs, present continues) instead of
//     failing the command buffer.
//   - The blit is encoded into the frame's command buffer (own=false),
//     which Metal_Present commits with presentDrawable, so the paint
//     lands in the presented frame. Corner (W-1,H-1) is written twice
//     (col copy, then row copy) and ends up holding row H-2's pixel.
bool Metal_PaintBackbufferEdge(MetalDeviceState *state)
{
    static double s_edgepaintFailLastSec = 0.0;
    auto logFailThrottled = []() {
        double nowSec = CFAbsoluteTimeGetCurrent();
        if (nowSec - s_edgepaintFailLastSec >= 1.0) {
            s_edgepaintFailLastSec = nowSec;
            Metal_Log("edgepaint: blit failed, framebufferOnly fallback needed");
        }
    };
    if (!state)
        return false;
    id<MTLTexture> tex = Metal_EnsureDrawableTexture(state);
    if (!tex) {
        logFailThrottled();
        return false;
    }
    const unsigned w = (unsigned)tex.width;
    const unsigned h = (unsigned)tex.height;
    if (w < 2 || h < 2) {
        logFailThrottled();
        return false;
    }
    if (tex.framebufferOnly) {
        // A blit into this texture would be rejected by Metal and fail
        // the frame's command buffer — skip the paint, log, present on.
        logFailThrottled();
        return false;
    }
    bool own = false;
    id<MTLCommandBuffer> cmdBuf = nil;
    id<MTLBlitCommandEncoder> blit = Metal_BlitEncoder192(state, &own, &cmdBuf);
    if (!blit) {
        logFailThrottled();
        return false;
    }
    ++s_encode192BlitOps;
    // Column first: (W-2, y) -> (W-1, y) for all y.
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(w - 2, 0, 0)
               sourceSize:MTLSizeMake(1, h, 1)
                toTexture:tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(w - 1, 0, 0)];
    // Row second: (x, H-2) -> (x, H-1) for all x (corner ends as H-2).
    [blit copyFromTexture:tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, h - 2, 0)
               sourceSize:MTLSizeMake(w, 1, 1)
                toTexture:tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, h - 1, 0)];
    if (own) {
        [blit endEncoding];
        [cmdBuf commit];
    }
    return true;
}

// ---------------------------------------------------------------------------
// StretchRect / GetRenderTargetData (called from the device-method stubs
// in metal_device.mm by the draws agent)
// ---------------------------------------------------------------------------
HRESULT Metal_StretchRect(MetalDeviceState *state, kisak_d3d9::IDirect3DSurface9 *src, const RECT *srcRect,
                          kisak_d3d9::IDirect3DSurface9 *dst, const RECT *dstRect,
                          kisak_d3d9::D3DTEXTUREFILTERTYPE filter)
{
    (void)filter; // blit copy has no filtering; a filtered resolve needs the draw path
    if (!state) {
        Metal_Log("StretchRect: no device state");
        return D3DERR_INVALIDCALL;
    }
    MetalSurface *srcSurf = Metal_Unwrap<MetalSurface>(src);
    MetalSurface *dstSurf = Metal_Unwrap<MetalSurface>(dst);
    if (!srcSurf || !dstSurf) {
        Metal_Log("StretchRect: null surface (src=%p dst=%p)", (const void *)srcSurf, (const void *)dstSurf);
        return D3DERR_INVALIDCALL;
    }
    if (srcSurf->isDepth || dstSurf->isDepth || Metal_FormatIsDepth(srcSurf->format) ||
        Metal_FormatIsDepth(dstSurf->format)) {
        Metal_Log("StretchRect: depth source/destination is illegal for a blit copy");
        Metal_LogSurface(state, "src", srcSurf, srcSurf->tex);
        Metal_LogSurface(state, "dst", dstSurf, dstSurf->tex);
        return D3DERR_INVALIDCALL;
    }
    // STRETCHBG (2026-12-11, logs-2051 tail): backgrounded, the BGRETURN
    // gate skips drawable acquire, draws are skipped (no render pass),
    // then the engine still resolves the backbuffer placeholder into an
    // image. The placeholder has no texture (no presented frame exists
    // to copy), resolution returned nil, StretchRect returned
    // D3DERR_INVALIDCALL, and every engine StretchRect caller treats
    // failure as ERR_FATAL (rb_backend.cpp:1348/1352/1808,
    // rb_postfx.cpp:3175, RB_BlurScreen) — SYS ERROR death on
    // backgrounding. Rule: while backgrounded, a StretchRect touching
    // the backbuffer placeholder (src resolve or dst frame-buffer
    // write) succeeds as a no-op: there is no presented frame to copy
    // into or out of, and the next foreground frame re-resolves from a
    // real drawable. Foreground is untouched: an unresolved texture
    // in the foreground still logs and fails exactly as before.
    if (IOS_AppInBackground()
        && (srcSurf == Metal_BackbufferSurface(state)
            || dstSurf == Metal_BackbufferSurface(state))) {
        static unsigned s_stretchBgSkipped = 0;
        static double s_stretchBgLastLog = 0;
        ++s_stretchBgSkipped; { IOS_BgCounterInc(0); }
        double nowSec = CFAbsoluteTimeGetCurrent();
        if (nowSec - s_stretchBgLastLog >= 1.0) {
            s_stretchBgLastLog = nowSec;
            Metal_Log("stretchbg: skipped-background count=%u srcBB=%d dstBB=%d fmt=%u %ux%u (no presented frame; no-op success)",
                      s_stretchBgSkipped,
                      srcSurf == Metal_BackbufferSurface(state) ? 1 : 0,
                      dstSurf == Metal_BackbufferSurface(state) ? 1 : 0,
                      unsigned(srcSurf->format), srcSurf->width, srcSurf->height);
        }
        return D3D_OK;
    }
    // Resolve each side to the texture the blit should use. A nil tex is
    // legitimate (backbuffer placeholder, never-uploaded parent, fresh
    // standalone surface) and is fixed here, not a failure — the engine
    // treats any StretchRect failure as fatal, so this must succeed for
    // every valid call (see the file header: R_Resolve in the frontend
    // menu copies the backbuffer placeholder into SAVED_SCREEN).
    id<MTLTexture> srcTex = Metal_ResolveSurfaceTexture(state, srcSurf);
    id<MTLTexture> dstTex = Metal_ResolveSurfaceTexture(state, dstSurf);
    if (!srcTex || !dstTex) {
        Metal_Log("StretchRect: could not resolve a texture (srcTex=%s dstTex=%s)",
                  srcTex ? "set" : "nil", dstTex ? "set" : "nil");
        Metal_LogSurface(state, "src", srcSurf, srcTex);
        Metal_LogSurface(state, "dst", dstSurf, dstTex);
        return D3DERR_INVALIDCALL;
    }
    if (srcTex.pixelFormat != dstTex.pixelFormat) {
        Metal_Log("StretchRect: format mismatch (src %u, dst %u) — blit copy needs identical formats",
                  unsigned(srcTex.pixelFormat), unsigned(dstTex.pixelFormat));
        Metal_LogSurface(state, "src", srcSurf, srcTex);
        Metal_LogSurface(state, "dst", dstSurf, dstTex);
        return D3DERR_INVALIDCALL;
    }
    const unsigned srcW = srcRect ? (unsigned)(srcRect->right - srcRect->left) : srcSurf->width;
    const unsigned srcH = srcRect ? (unsigned)(srcRect->bottom - srcRect->top) : srcSurf->height;
    const unsigned dstW = dstRect ? (unsigned)(dstRect->right - dstRect->left) : dstSurf->width;
    const unsigned dstH = dstRect ? (unsigned)(dstRect->bottom - dstRect->top) : dstSurf->height;
    if (srcW != dstW || srcH != dstH) {
        // A blit copy cannot scale. The engine's resolves are same-size
        // copies; a scaled copy needs the draw-based resolve (draws
        // agent) — report it rather than silently copying the wrong rect.
        Metal_Log("StretchRect: size mismatch %ux%u -> %ux%u, blit copy cannot scale", srcW, srcH, dstW, dstH);
        Metal_LogSurface(state, "src", srcSurf, srcTex);
        Metal_LogSurface(state, "dst", dstSurf, dstTex);
        return D3DERR_INVALIDCALL;
    }
    const unsigned srcX = srcRect ? (unsigned)srcRect->left : 0;
    const unsigned srcY = srcRect ? (unsigned)srcRect->top : 0;
    const unsigned dstX = dstRect ? (unsigned)dstRect->left : 0;
    const unsigned dstY = dstRect ? (unsigned)dstRect->top : 0;
    bool own = false;
    id<MTLCommandBuffer> cmdBuf = nil;
    id<MTLBlitCommandEncoder> blit = Metal_BlitEncoder192(state, &own, &cmdBuf);
    if (!blit) {
        Metal_Log("StretchRect: blitCommandEncoder returned nil");
        Metal_LogSurface(state, "src", srcSurf, srcTex);
        Metal_LogSurface(state, "dst", dstSurf, dstTex);
        return D3DERR_INVALIDCALL;
    }
    ++s_encode192BlitOps;
    [blit copyFromTexture:srcTex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(srcX, srcY, 0)
               sourceSize:MTLSizeMake(srcW, srcH, 1)
                toTexture:dstTex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(dstX, dstY, 0)];
    if (own) {
        [blit endEncoding];
        [cmdBuf commit];
    }
    // Black-screen diagnostic: the postfx chain resolves SCENE (= the
    // backbuffer drawable) into RESOLVED_SCENE ~2x/frame and then paints
    // fullscreen quads over the world. If this line never appears during
    // a black map frame, the resolve never runs; if it appears and the
    // screen is still black, the blit copied black or the quads output
    // black — not the target flow.
    // ENCODE192: was printf+fflush on EVERY resolve (~2/frame) on
    // the render thread. Throttle to 1/s with the count carried.
    {
        static unsigned s_stretchOkCount = 0;
        static double s_stretchOkLastLog = 0;
        ++s_stretchOkCount;
        double nowSec = CFAbsoluteTimeGetCurrent();
        if (nowSec - s_stretchOkLastLog >= 1.0) {
            s_stretchOkLastLog = nowSec;
            Metal_Log("StretchRect OK count=%u srcBB=%d fmt %u %ux%u -> fmt %u %ux%u",
                      s_stretchOkCount,
                      (int)(srcSurf == Metal_BackbufferSurface(state)),
                      (unsigned)srcTex.pixelFormat, srcW, srcH,
                      (unsigned)dstTex.pixelFormat, dstW, dstH);
        }
    }
    return D3D_OK;
}

HRESULT Metal_GetRenderTargetData(MetalDeviceState *state, kisak_d3d9::IDirect3DSurface9 *renderTarget,
                                  kisak_d3d9::IDirect3DSurface9 *destSurface)
{
    if (!state)
        return D3DERR_INVALIDCALL;
    MetalSurface *srcSurf = Metal_Unwrap<MetalSurface>(renderTarget);
    MetalSurface *dstSurf = Metal_Unwrap<MetalSurface>(destSurface);
    // STRETCHBG class sweep: GetRenderTargetData has a fatal-treated
    // caller (rb_backend.cpp:3129). While backgrounded with the
    // backbuffer placeholder as source there is no presented frame to
    // read back — succeed as a no-op instead of failing fatally.
    // Foreground behaviour unchanged.
    if (srcSurf && IOS_AppInBackground()
        && srcSurf == Metal_BackbufferSurface(state)) {
        static unsigned s_grtdBgSkipped = 0;
        static double s_grtdBgLastLog = 0;
        ++s_grtdBgSkipped; { IOS_BgCounterInc(1); }
        double nowSec = CFAbsoluteTimeGetCurrent();
        if (nowSec - s_grtdBgLastLog >= 1.0) {
            s_grtdBgLastLog = nowSec;
            Metal_Log("stretchbg: GetRenderTargetData skipped-background count=%u (no presented frame; no-op success)",
                      s_grtdBgSkipped);
        }
        return D3D_OK;
    }
    if (!srcSurf || !dstSurf || !srcSurf->tex)
        return D3DERR_INVALIDCALL;
    if (srcSurf->isDepth || Metal_FormatIsDepth(srcSurf->format)) {
        Metal_Log("GetRenderTargetData: depth source is not readable");
        return D3DERR_INVALIDCALL;
    }
    id<MTLDevice> device = srcSurf->device;
    if (!device)
        device = state->device;
    if (!device)
        device = MTLCreateSystemDefaultDevice();
    if (!device || !state->queue)
        return D3DERR_INVALIDCALL;
    const unsigned w = srcSurf->tex.width;
    const unsigned h = srcSurf->tex.height;
    // Staging texture: shared storage so getBytes can read it on the CPU.
    MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
    desc.textureType = MTLTextureType2D;
    desc.pixelFormat = srcSurf->tex.pixelFormat;
    desc.width = w;
    desc.height = h;
    desc.mipmapLevelCount = 1;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    desc.storageMode = MTLStorageModeShared;
    id<MTLTexture> staging = [device newTextureWithDescriptor:desc];
    if (!staging)
        return E_OUTOFMEMORY;
    // Flush: encode the blit into the state's current command buffer
    // when one exists (ordering — the render work that produced the
    // source must execute first), then commit + wait for it. The
    // state's cmdBuf is consumed by this flush and set to nil; the
    // draws agent's BeginRenderPass / Present must create a fresh
    // command buffer when state->cmdBuf is nil.
    Metal_EndEncoder(state);
    Metal_EndBlitEncoder(state); // ENCODE192: commit below needs no open encoder
    ++s_encode192Readbacks;
    id<MTLCommandBuffer> cmdBuf = state->cmdBuf;
    bool own = false;
    if (!cmdBuf) {
        cmdBuf = [state->queue commandBuffer];
        own = true;
    }
    if (!cmdBuf)
        return D3DERR_INVALIDCALL;
    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    if (!blit)
        return D3DERR_INVALIDCALL;
    [blit copyFromTexture:srcSurf->tex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:staging
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    if (!own)
        Metal_ConsumeFrameSlotForCommit(state, cmdBuf); // PHASE190
    [cmdBuf commit];
    if (!own)
        state->cmdBuf = nil;
    Metal_WaitCompletedBounded191(cmdBuf, "readback");
    // Copy into the destination surface's persistent readback buffer.
    // LockRect on the dest surface returns this buffer (not a fresh
    // malloc), so the pixels survive UnlockRect for the engine to read.
    const unsigned pitch = Metal_RowPitchForLevel(srcSurf->format, w);
    const size_t size = (size_t)pitch * h;
    void *bits = std::malloc(size ? size : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    [staging getBytes:bits
          bytesPerRow:pitch
           fromRegion:MTLRegionMake2D(0, 0, w, h)
          mipmapLevel:0];
    // P8: persistent readback counts as staging (free in
    // ~MetalSurface; the owned=false surface-lock alias adds nothing).
    if (dstSurf->readbackBits)
        g_metalMemStagingBytes.fetch_sub(dstSurf->readbackSize,
                                         std::memory_order_relaxed);
    g_metalMemStagingBytes.fetch_add(size, std::memory_order_relaxed);
    std::free(dstSurf->readbackBits);
    dstSurf->readbackBits = bits;
    dstSurf->readbackSize = size;
    dstSurf->readbackPitch = pitch;
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// INTZ depth-copy pass
// ---------------------------------------------------------------------------
// Copy the current depth attachment into the shader-readable depth-copy
// texture (same format/size, usage shaderRead only). Call between the
// lit pass and the first post-FX pass that samples depth. The copy is
// encoded into the state's current command buffer when one exists, else
// a fresh buffer committed immediately — either way it is ordered after
// the depth-producing pass and before any later pass that samples the
// copy. No-op (with a one-time log) when no depth surface is bound.
void Metal_ResolveDepthCopy(MetalDeviceState *state)
{
    if (!state)
        return;
    MetalSurface *ds = state->depthStencil ? Metal_Unwrap<MetalSurface>(state->depthStencil) : nullptr;
    if (!ds || !ds->tex) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("Metal_ResolveDepthCopy: no depth surface bound, nothing to copy");
        }
        return;
    }
    id<MTLTexture> srcTex = ds->tex;
    const unsigned w = (unsigned)srcTex.width;
    const unsigned h = (unsigned)srcTex.height;
    const MTLPixelFormat fmt = srcTex.pixelFormat;
    id<MTLDevice> device = ds->device;
    if (!device)
        device = state->device;
    if (!device || !state->queue)
        return;
    if (!s_depthCopy.tex || s_depthCopy.device != device || s_depthCopy.width != w ||
        s_depthCopy.height != h || s_depthCopy.format != fmt) {
        MTLTextureDescriptor *desc = [[MTLTextureDescriptor alloc] init];
        desc.textureType = MTLTextureType2D;
        desc.pixelFormat = fmt;
        desc.width = w;
        desc.height = h;
        desc.mipmapLevelCount = 1;
        // Shader-read only: this texture is never a render target.
        // ShaderWrite is included so the blit copy destination is
        // unambiguous to validation. The format matches the source
        // exactly so the blit copy is legal (depth blits require
        // identical formats).
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        desc.storageMode = MTLStorageModePrivate;
        id<MTLTexture> copyTex = [device newTextureWithDescriptor:desc];
        if (!copyTex) {
            Metal_Log("Metal_ResolveDepthCopy: could not create depth-copy texture %ux%u fmt %u", w, h, unsigned(fmt));
            return;
        }
        // P8: replaced depth-copy leaves the rt total before the
        // assign releases it; the new one enters it. rtCount is
        // surfaces only, so it does not move here.
        if (s_depthCopy.countedBytes)
            g_metalMemRtBytes.fetch_sub(s_depthCopy.countedBytes,
                                        std::memory_order_relaxed);
        s_depthCopy.countedBytes = (uint64_t)copyTex.allocatedSize;
        g_metalMemRtBytes.fetch_add(s_depthCopy.countedBytes,
                                    std::memory_order_relaxed);
        s_depthCopy.device = device;
        s_depthCopy.tex = copyTex;
        s_depthCopy.width = w;
        s_depthCopy.height = h;
        s_depthCopy.format = fmt;
    }
    bool own = false;
    id<MTLCommandBuffer> cmdBuf = nil;
    id<MTLBlitCommandEncoder> blit = Metal_BlitEncoder192(state, &own, &cmdBuf);
    if (!blit)
        return;
    ++s_encode192BlitOps;
    [blit copyFromTexture:srcTex
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, 1)
                toTexture:s_depthCopy.tex
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    if (own) {
        [blit endEncoding];
        [cmdBuf commit];
    }
}

// The depth-copy texture produced by the last Metal_ResolveDepthCopy
// call (nil if none yet, or if the device does not match). Bind THIS
// texture in depth-sampling shaders — never the live depth attachment.
id<MTLTexture> Metal_DepthCopyTexture(MetalDeviceState *state)
{
    if (!state || !s_depthCopy.tex)
        return nil;
    if (state->device && s_depthCopy.device != state->device)
        return nil;
    return s_depthCopy.tex;
}

// ENCODE192 counters for fps1s (ios_diag.mm).
extern "C" void Metal_Encode192Counts(unsigned *passes, unsigned *blitEnc,
                                      unsigned *blitOps, unsigned *blitReuse,
                                      unsigned *passReuse, unsigned *readbacks)
{
    *passes = s_encode192Passes; *blitEnc = s_encode192BlitEnc;
    *blitOps = s_encode192BlitOps; *blitReuse = s_encode192BlitReuse;
    *passReuse = s_encode192PassReuse; *readbacks = s_encode192Readbacks;
}
extern "C" void Metal_Encode192PassReuseInc(void) { ++s_encode192PassReuse; }
