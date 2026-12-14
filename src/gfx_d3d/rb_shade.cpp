#include "rb_shade.h"
#include "r_dvars.h"
#include "rb_logfile.h"
#include "rb_pixelcost.h"
#include "r_state.h"
#include "r_shade.h"
#include <ios/ios_diag.h> // PROBES1 P6: IOS_DiagNote + metal snapshot
#include <string.h>       // PROBES1 P6: strstr (font gate)

void __cdecl RB_ClearPixelShader()
{
    if ( gfxCmdBufState.pixelShader )
        R_HW_SetPixelShader(gfxCmdBufState.prim.device, 0);
    gfxCmdBufState.pixelShader = 0;
}

void __cdecl R_HW_SetPixelShader(IDirect3DDevice9 *device, const MaterialPixelShader *mtlShader)
{
    HRESULT v2; // eax
    const char *v3; // eax
    int hr; // [esp+8h] [ebp-4h]

    if ( !device
        && !Assert_MyHandler("c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_setstate_d3d.h", 662, 0, "%s", "device") )
    {
        __debugbreak();
    }
    if ( r_logFile && r_logFile->current.integer )
        RB_LogPrint("device->SetPixelShader( mtlShader ? mtlShader->prog.ps : 0 )\n");
    if ( mtlShader )
        v2 = device->SetPixelShader(mtlShader->prog.ps);
    else
        v2 = device->SetPixelShader(0);
    hr = v2;
    if ( hr < 0 )
    {
        ++g_disableRendering;
        v3 = R_ErrorDescription(hr);
        Com_Error(
            ERR_FATAL,
            "c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_setstate_d3d.h (%i) device->SetPixelShader( mtlShader ? mtlShader->p"
            "rog.ps : 0 ) failed: %s\n",
            663,
            v3);
    }
}

void __cdecl RB_ClearVertexShader()
{
    if ( gfxCmdBufState.vertexShader )
        R_HW_SetVertexShader(gfxCmdBufState.prim.device, 0);
    gfxCmdBufState.vertexShader = 0;
}

void __cdecl R_HW_SetVertexShader(IDirect3DDevice9 *device, const MaterialVertexShader *mtlShader)
{
    HRESULT v2; // eax
    const char *v3; // eax
    int hr; // [esp+8h] [ebp-4h]

    if ( !device
        && !Assert_MyHandler("c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_setstate_d3d.h", 669, 0, "%s", "device") )
    {
        __debugbreak();
    }
    if ( r_logFile && r_logFile->current.integer )
        RB_LogPrint("device->SetVertexShader( mtlShader ? mtlShader->prog.vs : 0 )\n");
    if ( mtlShader )
        v2 = device->SetVertexShader(mtlShader->prog.vs);
    else
        v2 = device->SetVertexShader(0);
    hr = v2;
    if ( hr < 0 )
    {
        ++g_disableRendering;
        v3 = R_ErrorDescription(hr);
        Com_Error(
            ERR_FATAL,
            "c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_setstate_d3d.h (%i) device->SetVertexShader( mtlShader ? mtlShader->"
            "prog.vs : 0 ) failed: %s\n",
            670,
            v3);
    }
}

void __cdecl RB_ClearVertexDecl()
{
    if ( gfxCmdBufState.prim.vertexDecl )
        R_SetVertexDecl(&gfxCmdBufState.prim, 0);
    if ( gfxCmdBufState.prim.vertexDecl )
    {
        if ( !Assert_MyHandler(
                        "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                        58,
                        1,
                        "%s",
                        "gfxCmdBufState.prim.vertexDecl == NULL") )
            __debugbreak();
    }
}

void __cdecl R_SetVertexDecl(GfxCmdBufPrimState *primState, const MaterialVertexDeclaration *vertexDecl)
{
    const char *v2; // eax
    IDirect3DVertexDeclaration9 *v3; // [esp+0h] [ebp-14h]
    int hr; // [esp+8h] [ebp-Ch]
    IDirect3DDevice9 *device; // [esp+10h] [ebp-4h]

    if ( vertexDecl )
        v3 = vertexDecl->routing.decl[primState->vertDeclType];
    else
        v3 = 0;
    if ( primState->vertexDecl != v3 )
    {
        device = primState->device;
        if ( !primState->device
            && !Assert_MyHandler("c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_state.h", 1949, 0, "%s", "device") )
        {
            __debugbreak();
        }
        if ( v3 )
        {
            if ( r_logFile && r_logFile->current.integer )
                RB_LogPrint("device->SetVertexDeclaration( decl )\n");
            //hr = ((int (__thiscall *)(IDirect3DDevice9 *, IDirect3DDevice9 *, IDirect3DVertexDeclaration9 *))device->SetVertexDeclaration)(
            //             device,
            //             device,
            //             v3);
            hr = device->SetVertexDeclaration(v3);
            if ( hr < 0 )
            {
                ++g_disableRendering;
                v2 = R_ErrorDescription(hr);
                Com_Error(
                    ERR_FATAL,
                    "c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_state.h (%i) device->SetVertexDeclaration( decl ) failed: %s\n",
                    1953,
                    v2);
            }
        }
        primState->vertexDecl = v3;
    }
}

void __cdecl R_BeginPixMaterial(GfxCmdBufState *state)
{
    const MaterialTechnique *technique; // [esp+0h] [ebp-14h]
    const Material *material; // [esp+4h] [ebp-10h]

    if ( r_pix_material->current.enabled )
    {
        material = state->material;
        technique = state->technique;
        if ( state->pixMaterial != material )
        {
            if ( state->pixTechnique )
            {
                //PIXEndNamedEvent();
                state->pixTechnique = 0;
            }
            //if ( state->pixMaterial )
                //PIXEndNamedEvent();
            //PIXBeginNamedEvent(-1, material->info.name); // KISAKTODO: Tracy runtime start/stop zones
        }
        if ( state->pixTechnique != technique )
        {
            //if ( state->pixTechnique )
            //    PIXEndNamedEvent();
            //PIXBeginNamedEvent(-1, technique->name); // KISAKTODO: Tracy runtime start/stop zones
        }
        state->pixMaterial = material;
        state->pixTechnique = technique;
    }
    else
    {
        state->pixMaterial = 0;
        state->pixTechnique = 0;
    }
}

void __cdecl R_EndPixMaterial(GfxCmdBufState *state)
{
    if ( !state->pixCombine )
        R_EndPixMaterialInternal(state);
}

void __cdecl R_EndPixMaterialInternal(GfxCmdBufState *state)
{
    //if ( state->pixTechnique )
    //    PIXEndNamedEvent();
    //if ( state->pixMaterial )
    //    PIXEndNamedEvent();
    state->pixTechnique = 0;
    state->pixMaterial = 0;
}

void __cdecl R_SetPixPrimarySortKey(GfxCmdBufState *state, unsigned int primarySortKey)
{
    if ( state->pixPrimarySortKey != primarySortKey )
    {
        R_EndPixMaterialInternal(state);
        state->pixPrimarySortKey = primarySortKey;
        // DIPS202 (FPS251): discarded va("key: %d") vsnprintf deleted;
        // PIXSetMarker was commented out, string was thrown away.
    }
}

void __cdecl R_BeginPixMaterials(GfxCmdBufState *state)
{
    if ( state->pixCombine
        && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 187, 0, "%s", "!state->pixCombine") )
    {
        __debugbreak();
    }
    if ( state->pixMaterial
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    188,
                    0,
                    "%s",
                    "!state->pixMaterial") )
    {
        __debugbreak();
    }
    if ( state->pixTechnique
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    189,
                    0,
                    "%s",
                    "!state->pixTechnique") )
    {
        __debugbreak();
    }
    state->pixCombine = 1;
    state->pixPrimarySortKey = -1;
}

void __cdecl R_EndPixMaterials(GfxCmdBufState *state)
{
    if ( !state->pixCombine
        && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 197, 0, "%s", "state->pixCombine") )
    {
        __debugbreak();
    }
    //if ( state->pixTechnique )
    //    PIXEndNamedEvent();
    //if ( state->pixMaterial )
    //    PIXEndNamedEvent();
    state->pixTechnique = 0;
    state->pixMaterial = 0;
    state->pixCombine = 0;
}

void __cdecl RB_SetTessTechnique(const Material *material, unsigned __int8 techType)
{
    if ( !material
        && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 319, 0, "%s", "material") )
    {
        __debugbreak();
    }
    if ( gfxCmdBufState.origMaterial != material || gfxCmdBufState.origTechType != techType )
    {
        if ( tess.indexCount )
            RB_EndTessSurface();
        RB_BeginSurface(material, techType);
    }
}

void __cdecl RB_BeginSurface(const Material *material, unsigned __int8 techType)
{
    const char *v2; // eax
    const char *v3; // eax

    if ( tess.indexCount
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    336,
                    0,
                    "%s\n\t(tess.indexCount) = %i",
                    "(tess.indexCount == 0)",
                    tess.indexCount) )
    {
        __debugbreak();
    }
    if ( tess.vertexCount
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    337,
                    0,
                    "%s\n\t(tess.vertexCount) = %i",
                    "(tess.vertexCount == 0)",
                    tess.vertexCount) )
    {
        __debugbreak();
    }
    if ( !material
        && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 339, 0, "%s", "material") )
    {
        __debugbreak();
    }
    if ( gfxCmdBufState.prim.primStats
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    341,
                    0,
                    "%s",
                    "!gfxCmdBufState.prim.primStats") )
    {
        __debugbreak();
    }
    if ( r_logFile->current.integer )
    {
        v2 = RB_LogTechniqueType(techType);
        v3 = va("---------- RB_BeginSurface( %s, %s )\n", material->info.name, v2);
        RB_LogPrint(v3);
    }
    tess.firstVertex = 0;
    tess.lastVertex = 0;
    gfxCmdBufState.material = material;
    gfxCmdBufState.techType = techType;
    gfxCmdBufState.prim.vertDeclType = VERTDECL_GENERIC;
    gfxCmdBufState.origMaterial = material;
    gfxCmdBufState.origTechType = techType;
    if ( pixelCostMode > GFX_PIXEL_COST_MODE_MEASURE_MSEC )
    {
        gfxCmdBufState.material = R_PixelCost_GetAccumulationMaterial(material);
        gfxCmdBufState.techType = 4;
    }
    gfxCmdBufState.technique = Material_GetTechnique(gfxCmdBufState.material, gfxCmdBufState.techType);
    if ( !gfxCmdBufState.technique
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    370,
                    0,
                    "%s",
                    "gfxCmdBufState.technique") )
    {
        __debugbreak();
    }
}

void __cdecl RB_EndTessSurface()
{
    RB_EndSurfacePrologue();
    RB_DrawTessSurface();
    RB_EndSurfaceEpilogue();
}

GfxPrimStats *RB_EndSurfacePrologue()
{
    GfxPrimStats *result; // eax

    if ( !gfxCmdBufState.material
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    375,
                    0,
                    "%s",
                    "gfxCmdBufState.material") )
    {
        __debugbreak();
    }
    tess.finishedFilling = 1;
    if ( !gfxCmdBufState.prim.primStats
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    382,
                    0,
                    "%s",
                    "gfxCmdBufState.prim.primStats") )
    {
        __debugbreak();
    }
    gfxCmdBufState.prim.primStats->dynamicIndexCount += tess.indexCount;
    result = gfxCmdBufState.prim.primStats;
    gfxCmdBufState.prim.primStats->dynamicVertexCount += tess.vertexCount;
    return result;
}

void RB_EndSurfaceEpilogue()
{
    if ( tess.vertexCount
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    390,
                    0,
                    "%s",
                    "tess.vertexCount == 0") )
    {
        __debugbreak();
    }
    if ( tess.indexCount
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    391,
                    0,
                    "%s",
                    "tess.indexCount == 0") )
    {
        __debugbreak();
    }
    gfxCmdBufState.prim.primStats = 0;
    tess.finishedFilling = 0;
}

void RB_DrawTessSurface()
{
  GfxViewport scissor; // [esp+0h] [ebp-2Ch] BYREF
  GfxViewport viewport; // [esp+10h] [ebp-1Ch] BYREF
  GfxDrawPrimArgs args; // [esp+20h] [ebp-Ch] BYREF

  if ( !tess.indexCount
    && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 475, 0, "%s", "tess.indexCount") )
  {
    __debugbreak();
  }
  if ( gfxCmdBufSourceState.viewportIsDirty )
  {
    R_GetViewport(&gfxCmdBufSourceState, &viewport);
    R_SetViewport(&gfxCmdBufState, &viewport);
    R_UpdateViewport(&gfxCmdBufSourceState, &viewport);
    if ( R_GetScissor(&gfxCmdBufSourceState, &scissor) )
      R_SetScissor(&gfxCmdBufState, &scissor);
    else
      R_ClearScissor(&gfxCmdBufState);
  }
  args.vertexCount = tess.vertexCount;
  args.triCount = tess.indexCount / 3;
  if ( gfxCmdBufState.prim.vertDeclType
    && !Assert_MyHandler(
          "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
          499,
          1,
          "%s\n\t(gfxCmdBufState.prim.vertDeclType) = %i",
          "(gfxCmdBufState.prim.vertDeclType == VERTDECL_GENERIC)",
          gfxCmdBufState.prim.vertDeclType) )
  {
    __debugbreak();
  }
  args.baseIndex = R_SetIndexData(&gfxCmdBufState.prim, (unsigned char*)tess.indices, tess.indexCount / 3);
  R_DrawTessTechnique(gfxCmdBufContext, &args);
  tess.indexCount = 0;
  tess.vertexCount = 0;
}

// PROBES1 P6 (menudraw): per-surface state log for the Online-text
// outline. Deduped by (material, stateBits0, applied blend, slot0);
// font surfaces get a reserved budget (24) so menu navigation cannot
// exhaust the cap before the Online page; other surfaces cap at 8.
// Dedup uses the light blend accessor; the full snapshot (texture
// resolves) is taken only on emit. Log-only, <=34 lines/session.
#ifdef KISAK_IOS
extern "C" unsigned g_iosCineDrawCount; // ui_atoms cinematic heartbeat
// VIDFIX3 briefing draw census (FINDINGS-0302-binkseam s5.2/s5.3):
// while a cinematic item is drawing (briefing/intro), one line per
// distinct draw with vp/scissor/bbox/UV — the seam owner shows a
// 512/1024 edge in one of them. Cinematic draw also dumps code-image
// ptrs+dims (Y/Cr/Cb/A: movie planes vs black/gray fallback) and
// consts[170]/[171] (cinematicBlurBox, hard-zeroed upstream).
// Log-only, cap 12 distinct draws per briefing episode.
static void RB_ProbeBriefingDraw(GfxCmdBufContext context, const GfxDrawPrimArgs *args)
{
    static unsigned s_calls = 0, s_lastCineCount = 0, s_briefingUntil = 0;
    static const void *s_seenMat[12]; static unsigned s_seenBits[12];
    static int s_seenVpW[12]; static unsigned s_seenCount = 0;
    ++s_calls;
    if (g_iosCineDrawCount != s_lastCineCount) {
        if (s_calls > s_briefingUntil + 2000) s_seenCount = 0; // new episode
        s_lastCineCount = g_iosCineDrawCount;
        s_briefingUntil = s_calls + 2000;
    }
    if (s_calls > s_briefingUntil || s_seenCount >= 12) return;
    const Material *mat = context.state->material;
    const char *name = (mat && mat->info.name) ? mat->info.name : "(null)";
    GfxViewport vp = {}, sc = {};
    R_GetViewport(&gfxCmdBufSourceState, &vp);
    int scOn = R_GetScissor(&gfxCmdBufSourceState, &sc) ? 1 : 0;
    const unsigned bits0 = context.state->refStateBits[0];
    for (unsigned i = 0; i < s_seenCount; ++i)
        if (s_seenMat[i] == (const void *)mat && s_seenBits[i] == bits0
            && s_seenVpW[i] == vp.width) return;
    s_seenMat[s_seenCount] = (const void *)mat;
    s_seenBits[s_seenCount] = bits0;
    s_seenVpW[s_seenCount] = vp.width;
    ++s_seenCount;
    float bx0 = 1e9f, by0 = 1e9f, bx1 = -1e9f, by1 = -1e9f;
    float u0 = 1e9f, v0 = 1e9f, u1 = -1e9f, v1 = -1e9f;
    int nv = tess.vertexCount; if (nv > 5450) nv = 5450;
    for (int i = 0; i < nv; ++i) {
        const GfxVertex &vt = tess.verts[i];
        if (vt.xyzw[0] < bx0) bx0 = vt.xyzw[0];
        if (vt.xyzw[0] > bx1) bx1 = vt.xyzw[0];
        if (vt.xyzw[1] < by0) by0 = vt.xyzw[1];
        if (vt.xyzw[1] > by1) by1 = vt.xyzw[1];
        if (vt.texCoord[0] < u0) u0 = vt.texCoord[0];
        if (vt.texCoord[0] > u1) u1 = vt.texCoord[0];
        if (vt.texCoord[1] < v0) v0 = vt.texCoord[1];
        if (vt.texCoord[1] > v1) v1 = vt.texCoord[1];
    }
    IOS_DiagNote("briefdraw: mat=%s vp=(%d,%d,%d,%d) scissorOn=%d scissor=(%d,%d,%d,%d) prims=%u verts=%d bbox=(%.3f,%.3f,%.3f,%.3f) uv=(%.3f,%.3f,%.3f,%.3f) stateBits0=0x%08X",
                 name, vp.x, vp.y, vp.width, vp.height, scOn,
                 sc.x, sc.y, sc.width, sc.height,
                 args ? args->triCount : 0, tess.vertexCount,
                 bx0, by0, bx1, by1, u0, v0, u1, v1, bits0);
    if (!strcmp(name, "cinematic")) {
        const GfxImage *ci[4] = { gfxCmdBufInput.codeImages[0x17],
                                  gfxCmdBufInput.codeImages[0x18],
                                  gfxCmdBufInput.codeImages[0x19],
                                  gfxCmdBufInput.codeImages[0x1A] };
        IOS_DiagNote("cinedraw: Y=%p %ux%u Cr=%p %ux%u Cb=%p %ux%u A=%p %ux%u const170=(%.3f,%.3f,%.3f,%.3f) const171=(%.3f,%.3f,%.3f,%.3f)",
                     (const void *)ci[0], ci[0] ? ci[0]->width : 0, ci[0] ? ci[0]->height : 0,
                     (const void *)ci[1], ci[1] ? ci[1]->width : 0, ci[1] ? ci[1]->height : 0,
                     (const void *)ci[2], ci[2] ? ci[2]->width : 0, ci[2] ? ci[2]->height : 0,
                     (const void *)ci[3], ci[3] ? ci[3]->width : 0, ci[3] ? ci[3]->height : 0,
                     gfxCmdBufSourceState.input.consts[170][0],
                     gfxCmdBufSourceState.input.consts[170][1],
                     gfxCmdBufSourceState.input.consts[170][2],
                     gfxCmdBufSourceState.input.consts[170][3],
                     gfxCmdBufSourceState.input.consts[171][0],
                     gfxCmdBufSourceState.input.consts[171][1],
                     gfxCmdBufSourceState.input.consts[171][2],
                     gfxCmdBufSourceState.input.consts[171][3]);
    }
}
#endif
static void RB_ProbeMenuDraw(GfxCmdBufContext context, unsigned int passIndex)
{
    struct Seen { const void *mat; unsigned int bits0, src, dst; const void *slot0; };
    static Seen s_fontSeen[24];
    static Seen s_otherSeen[8];
    static unsigned s_fontCount = 0, s_otherCount = 0;
    static bool s_fontCapLogged = false, s_otherCapLogged = false;
    // DIPS202 (FPS251): both census caps full = probe retired; return
    // before the per-tess-pass strstr. First census lines unchanged.
    if (s_fontCount >= 24 && s_otherCount >= 8)
        return;
    const Material *mat = context.state->material;
    const char *name = (mat && mat->info.name) ? mat->info.name : "(null)";
    const bool isFont = strstr(name, "font") != nullptr;
    Seen *seen = isFont ? s_fontSeen : s_otherSeen;
    unsigned &count = isFont ? s_fontCount : s_otherCount;
    bool &capLogged = isFont ? s_fontCapLogged : s_otherCapLogged;
    const unsigned cap = isFont ? 24u : 8u;
    if (count >= cap) {
        if (!capLogged) {
            capLogged = true;
            IOS_DiagNote("menudraw: capHit=1 font=%u other=%u (further distinct %s surfaces not logged)",
                         s_fontCount, s_otherCount, isFont ? "font" : "other");
        }
        return;
    }
    const unsigned int bits0 = context.state->refStateBits[0];
    const void *slot0 = (const void *)context.state->samplerTexture[0];
    unsigned int appliedSrc = 0, appliedDst = 0;
    IOS_MetalAppliedBlend(&appliedSrc, &appliedDst);
    for (unsigned i = 0; i < count; ++i) {
        if (seen[i].mat == (const void *)mat && seen[i].bits0 == bits0
            && seen[i].src == appliedSrc && seen[i].dst == appliedDst
            && seen[i].slot0 == slot0)
            return; // already logged this exact state
    }
    seen[count].mat = (const void *)mat;
    seen[count].bits0 = bits0;
    seen[count].src = appliedSrc;
    seen[count].dst = appliedDst;
    seen[count].slot0 = slot0;
    ++count;
    // Full snapshot only now (emit path, <=32 times/session). If it
    // fails, still emit with zeroed tex fields — the blend facts are
    // the point of the probe; snap=0 labels the zeroed fields.
    IOSMetalDrawSnapshot snap = {};
    const int snapOk = IOS_MetalDrawSnapshot(&snap);
    IOS_DiagNote("menudraw: mat=%s tech=%u pass=%u stateBits0=0x%08X authSrc=%u authDst=%u appliedSrc=%u appliedDst=%u slot0ptr=%p slot0=%ux%u fmt=%u type=%u levels=%u font=%d snap=%d",
                 name, (unsigned)context.state->techType, passIndex, bits0,
                 bits0 & 0xFu, (bits0 >> 4) & 0xFu,
                 appliedSrc, appliedDst, slot0,
                 snap.tex[0].w, snap.tex[0].h, snap.tex[0].fmt,
                 snap.tex[0].type, snap.tex[0].levels, isFont ? 1 : 0,
                 snapOk);
}

void __cdecl R_DrawTessTechnique(GfxCmdBufContext context, const GfxDrawPrimArgs *args)
{
    const char *v2; // eax
    const MaterialTechnique *technique; // [esp+0h] [ebp-14h]
    IDirect3DVertexBuffer9 *vb; // [esp+4h] [ebp-10h]
    unsigned int vertexOffset; // [esp+8h] [ebp-Ch]
    bool isPixelCostEnabled; // [esp+Fh] [ebp-5h]
    unsigned int passIndex; // [esp+10h] [ebp-4h]

    if ( (!dx.d3d9 || !dx.device)
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    226,
                    0,
                    "%s",
                    "dx.d3d9 && dx.device") )
    {
        __debugbreak();
    }
    if ( !context.state->material
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    227,
                    0,
                    "%s",
                    "context.state->material") )
    {
        __debugbreak();
    }
    technique = context.state->technique;
    if ( !technique
        && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 247, 0, "%s", "technique") )
    {
        __debugbreak();
    }
    R_BeginPixMaterial(context.state);
    if ( r_logFile->current.integer )
    {
        v2 = va("\n---------- R_DrawTechnique( %s ) ----------\n", technique->name);
        RB_LogPrint(v2);
    }
    isPixelCostEnabled = pixelCostMode != GFX_PIXEL_COST_MODE_OFF;
    if ( pixelCostMode )
        R_PixelCost_BeginSurface(context);
    if ( context.state->prim.vertDeclType
        && !Assert_MyHandler(
                    "C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp",
                    264,
                    1,
                    "%s\n\t(context.state->prim.vertDeclType) = %i",
                    "(context.state->prim.vertDeclType == VERTDECL_GENERIC)",
                    context.state->prim.vertDeclType) )
    {
        __debugbreak();
    }
    R_CheckVertexDataOverflow(32 * tess.vertexCount);
    vertexOffset = R_SetVertexData(context.state, &tess, tess.vertexCount, 32);
    for ( passIndex = 0; passIndex < technique->passCount; ++passIndex )
    {
        R_SetupPass(context, passIndex);
        R_UpdateVertexDecl(context.state);
        R_SetupPassCriticalPixelShaderArgs(context);
        vb = gfxBuf.dynamicVertexBuffer->buffer;
        if ( !vb && !Assert_MyHandler("C:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\rb_shade.cpp", 279, 0, "%s", "vb") )
            __debugbreak();
        R_SetStreamSource(&context.state->prim, vb, vertexOffset, 0x20u);
        R_SetupPassPerObjectArgs(context);
        R_SetupPassPerPrimArgs(context);
#ifdef KISAK_IOS
        RB_ProbeBriefingDraw(context, args); // VIDFIX3 census
#endif
        RB_ProbeMenuDraw(context, passIndex); // PROBES1 P6
        R_DrawIndexedPrimitive(&context.state->prim, args);
    }
    if ( isPixelCostEnabled )
        R_PixelCost_EndSurface(context);
    if ( r_logFile->current.integer )
        RB_LogPrint("\n");
    R_EndPixMaterial(context.state);
}

void __cdecl R_CheckVertexDataOverflow(int dataSize)
{
    if ( !gfxBuf.dynamicVertexBuffer
        && !Assert_MyHandler(
                    "c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_shade.h",
                    29,
                    0,
                    "%s",
                    "gfxBuf.dynamicVertexBuffer") )
    {
        __debugbreak();
    }
    if ( (dataSize <= 0 || dataSize > gfxBuf.dynamicVertexBuffer->total)
        && !Assert_MyHandler(
                    "c:\\projects_pc\\cod\\codsrc\\src\\gfx_d3d\\r_shade.h",
                    30,
                    0,
                    "%s\n\t(dataSize) = %i",
                    "(dataSize > 0 && dataSize <= gfxBuf.dynamicVertexBuffer->total)",
                    dataSize) )
    {
        __debugbreak();
    }
    if ( dataSize + gfxBuf.dynamicVertexBuffer->used > gfxBuf.dynamicVertexBuffer->total )
        gfxBuf.dynamicVertexBuffer->used = 0;
}

void __cdecl R_SetStreamSource(
                GfxCmdBufPrimState *primState,
                IDirect3DVertexBuffer9 *vb,
                unsigned int vertexOffset,
                unsigned int vertexStride)
{
    if ( primState->streams[0].vb != vb
        || primState->streams[0].offset != vertexOffset
        || primState->streams[0].stride != vertexStride )
    {
        R_ChangeStreamSource(primState, 0, vb, vertexOffset, vertexStride);
    }
    if ( primState->streams[1].vb || primState->streams[1].offset || primState->streams[1].stride )
        R_ChangeStreamSource(primState, 1u, 0, 0, 0);
    if ( primState->streams[2].vb || primState->streams[2].offset || primState->streams[2].stride )
        R_ChangeStreamSource(primState, 2u, 0, 0, 0);
}

void __cdecl RB_TessOverflow()
{
    GfxPrimStats *primStats; // [esp+0h] [ebp-4h]

    primStats = gfxCmdBufState.prim.primStats;
    RB_EndTessSurface();
    RB_BeginSurface(gfxCmdBufState.origMaterial, gfxCmdBufState.origTechType);
    gfxCmdBufState.prim.primStats = primStats;
}

