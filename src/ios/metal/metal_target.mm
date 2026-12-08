// metal_target.mm — render targets / depth stencil / StretchRect helpers
// for the native Metal backend (Phase 1 skeleton: no-op pass markers only).
//
// INTZ / RESZ design (DESIGN.md §4 — to be implemented next, by the
// resources agent):
//   The engine creates a depth texture with FourCC INTZ and samples the
//   depth buffer (R_RENDERTARGET_FLOAT_Z). R_ResolveIntZ_PC() early-returns
//   on DXVK (if (g_nxIntZDepthBuffer) return;) — the current iOS build never
//   resolves depth; it samples the live depth texture directly. A native
//   port cannot copy that behaviour: Metal forbids sampling a depth texture
//   bound as the depth attachment in the same pass, and forbids a texture
//   being both render-target and shader-read in one pass.
//   Fix: a MTLTexture with depth32Float format, usage = renderTarget |
//   shaderRead, plus an EXPLICIT depth-copy pass between the lit pass and
//   the post-FX passes that sample depth (DoF, distortion, god-rays). The
//   frame must be split into more render passes than the D3D9 code implies.
//   The POINTSIZE = 0x7fa05000 magic-value resolve trigger + the dummy
//   POINTLIST draws + the NVAPI StretchRect resolve path must be recognised
//   and replaced, not transliterated. If INTZ is unavailable the engine
//   falls back to an R32F FLOAT_Z target — the backend reports INTZ as
//   available (CheckDeviceFormat, metal_factory.mm) and implements it, or
//   the fallback path runs (shadows off / tech type 3).
//   The nvintz technique variants (80-114) exist precisely because shadows
//   interact with the IntZ path — killing IntZ changes which variants are
//   valid; decide from the census + a shadow test scene whether to remap
//   them to non-nvintz counterparts or keep them fed by the copy pass.

#include <windows.h>

#include "metal_internal.h"

// Begin a render pass against the device state's current (colour, depth)
// pair. Phase 1 stub: no encoder is created yet.
void Metal_BeginRenderPass(MetalDeviceState *state)
{
    (void)state;
}

// End the current render pass. Phase 1 stub: no encoder is active yet.
void Metal_EndRenderPass(MetalDeviceState *state)
{
    (void)state;
}
