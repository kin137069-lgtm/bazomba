#include "ui_atoms.h"
#include <gfx_d3d/r_material.h>
#include <client_mp/cl_cgame_mp.h>
#include <client/cl_main.h>
#include <universal/com_memory.h>
#include <universal/q_shared.h>
#include <database/db_file_load.h>
#include "ui_shared.h"
#include <qcommon/common.h>
#ifdef KISAK_64BIT
#include <client/client.h>
#include <gfx_d3d/r_cinematic.h>
#include <bgame/bg_misc.h>
#endif

extern "C" void IOS_Verdict(int,const char*,const char*,const char*,...); // VIDFIX2
extern "C" void IOS_DiagNote(const char*,...); // COMPAREPROBE2 dual-emit
#ifdef KISAK_IOS
// VIDFIX3: cinematic quad state for the backbuffer seam episode
// (metal_device item22) + briefing census gate (rb_shade).
extern "C" unsigned g_iosCineDrawCount = 0;
extern "C" int g_iosCineQuadFull = -1;
extern "C" float g_iosCineQuadW = 0.0f, g_iosCineQuadH = 0.0f;
extern "C" int g_iosBinkColorRange, g_iosBinkConverted, g_iosBinkFrameFmt;
#endif
void __cdecl UI_DrawHandlePic(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float w,
                float h,
                int horzAlign,
                int vertAlign,
                const float *color,
                Material *material)
{
    float t0; // [esp+30h] [ebp-10h]
    float t1; // [esp+34h] [ebp-Ch]
    float s1; // [esp+38h] [ebp-8h]
    float s0; // [esp+3Ch] [ebp-4h]

#ifdef KISAK_64BIT
    if ( material && sharedUiInfo.loadingScreen
        && (!R_Cinematic_IsStarted() || !cg_cinematicFullscreen->current.enabled)
        && CL_GetLocalClientConnectionState(0) < CA_ACTIVE
        && !strcmp(Material_GetName(material), "cinematic") )
    {
        material = sharedUiInfo.loadingScreen;
    }
#endif

    if ( w >= 0.0 )
    {
        s0 = 0.0f;
        s1 = 1.0f;
    }
    else
    {
        //LODWORD(w) ^= _mask__NegFloat_;
        w = -w;
        s0 = 1.0f;
        s1 = 0.0f;
    }
    if ( h >= 0.0 )
    {
        t0 = 0.0f;
        t1 = 1.0f;
    }
    else
    {
        //LODWORD(h) ^= _mask__NegFloat_;
        h = -h;
        t0 = 1.0f;
        t1 = 0.0f;
    }
#ifdef KISAK_IOS
    // VIDFIX2 bink-seam/intro-wash probe (video 0:14-0:27 seam at
    // drawable x~1024, 3:50/5:58 seam x~512, green/white Bink;
    // FINDINGS-0232-binkwidth: quad fills width, seam is inside it,
    // owner unknown, no rect/dims ever logged). Log the cinematic
    // item rect+aligns once per distinct rect; verdict PASS only
    // when the quad is full virtual width (640, align 4) — eyes
    // still govern the seam itself.
    if (material && !strcmp(Material_GetName(material), "cinematic")) {
        ++g_iosCineDrawCount; // VIDFIX3 briefing-episode heartbeat
        g_iosCineQuadFull = (w >= 639.0f && horzAlign == 4) ? 1 : 0;
        g_iosCineQuadW = w; g_iosCineQuadH = h;
        static float sx=-9999, sy=0, sw=0, sh=0; static int sha=-1, sva=-1;
        static int s_rangeLogged = -999;
        if (x!=sx || y!=sy || w!=sw || h!=sh || horzAlign!=sha || vertAlign!=sva
            || g_iosBinkColorRange != s_rangeLogged) {
            sx=x; sy=y; sw=w; sh=h; sha=horzAlign; sva=vertAlign;
            s_rangeLogged = g_iosBinkColorRange;
            int full = g_iosCineQuadFull;
            // VIDFIX3: quad-only PASS was an invalid measure (seam is
            // INSIDE a full quad). PASS/FAIL now comes from the
            // backbuffer column discontinuity at episode end
            // (metal_device); here FAIL only on a non-full quad.
            IOS_Verdict(22, "bink-seam", full ? "ARMED" : "FAIL",
                "quad=(%.1f,%.1f,%.1f,%.1f) align=(%d,%d) fullWidth=%d verdict=backbuffer-seam512/1024-episode",
                x, y, w, h, horzAlign, vertAlign, full);
            // VIDFIX3 item24: PASS needs range logged; converted=1
            // with washed frames names the range patch as next fix.
            // Wash itself stays eyes (never PASS from log alone when
            // conversion fired).
            IOS_Verdict(24, "intro-wash",
                !full ? "FAIL" : (g_iosBinkColorRange < 0 ? "ARMED"
                                  : (g_iosBinkConverted ? "ARMED" : "PASS")),
                "quad=(%.1f,%.1f,%.1f,%.1f) align=(%d,%d) colorRange=%d converted=%d frameFmt=%d note=converted1+washed-eyes=range-patch-next",
                x, y, w, h, horzAlign, vertAlign,
                g_iosBinkColorRange, g_iosBinkConverted, g_iosBinkFrameFmt);
        }
    }
#endif
    // COMPAREPROBE log-only, identical old/Metal: white fullscreen draws
    if (material && color && w > 300.0f && h > 200.0f) {
        const char *mn = Material_GetName(material);
        if (mn && (!strcmp(mn, "white") || color[0] > 0.9f)) {
            static int s_cpWhite = 0;
            if ((s_cpWhite++ % 300) /*tex311 throttle log volume*/ == 0) {
                Com_Printf(14, "compareprobe-white: mat=%s x=%.1f y=%.1f w=%.1f h=%.1f align=%d/%d col=(%.3f,%.3f,%.3f,%.3f)\n",
                           mn, x, y, w, h, horzAlign, vertAlign, color[0], color[1], color[2], color[3]);
                IOS_DiagNote("compareprobe-white: mat=%s x=%.1f y=%.1f w=%.1f h=%.1f align=%d/%d col=(%.3f,%.3f,%.3f,%.3f)",
                           mn, x, y, w, h, horzAlign, vertAlign, color[0], color[1], color[2], color[3]);
            }
        }
    }
    CL_DrawStretchPic(scrPlace, x, y, w, h, horzAlign, vertAlign, s0, t0, s1, t1, color, material);
}

void __cdecl UI_DrawHandlePicRotated(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float w,
                float h,
                int horzAlign,
                int vertAlign,
                const float *color,
                float angle,
                Material *material)
{
    float t0; // [esp+2Ch] [ebp-10h]
    float t1; // [esp+30h] [ebp-Ch]
    float s1; // [esp+34h] [ebp-8h]
    float s0; // [esp+38h] [ebp-4h]

    if ( w >= 0.0 )
    {
        s0 = 0.0f;
        s1 = 1.0f;
    }
    else
    {
        //LODWORD(w) ^= _mask__NegFloat_;
        w = -w;
        s0 = 1.0f;
        s1 = 0.0f;
    }
    if ( h >= 0.0 )
    {
        t0 = 0.0f;
        t1 = 1.0f;
    }
    else
    {
        //LODWORD(h) ^= _mask__NegFloat_;
        h = -h;
        t0 = 1.0f;
        t1 = 0.0f;
    }
    ScrPlace_ApplyRect(scrPlace, &x, &y, &w, &h, horzAlign, vertAlign);
    CL_DrawStretchPicPhysicalRotateXY(x, y, w, h, s0, t0, s1, t1, angle, color, material);
}

void __cdecl UI_DrawHandlePicFramed(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float w,
                float h,
                int horzAlign,
                int vertAlign,
                float frameSize,
                float frameTexSize,
                int frameSides,
                const float *color,
                Material *material)
{
    float thicknessW; // [esp+28h] [ebp-8h]
    float thicknessH; // [esp+2Ch] [ebp-4h]

    ScrPlace_ApplyRect(scrPlace, &x, &y, &w, &h, horzAlign, vertAlign);
    thicknessW = ScrPlace_ApplyW(scrPlace, frameSize, horzAlign);
    thicknessH = ScrPlace_ApplyH(scrPlace, frameSize, vertAlign);
    CL_DrawFramedPicPhysical(
        x,
        y,
        w,
        h,
        frameSize,
        (float)(thicknessH / thicknessW) * frameSize,
        frameTexSize,
        frameSides,
        color,
        material);
}

void __cdecl UI_DrawLoadBar(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float w,
                float h,
                int horzAlign,
                int vertAlign,
                const float *color,
                Material *material)
{
    double v9; // st7
    float percentDone; // [esp+3Ch] [ebp-10h]

    if ( useFastFile->current.enabled )
        v9 = ((double (__cdecl *)(double (__cdecl *)()))UI_LoadBarProgress_FastFile)(UI_LoadBarProgress_FastFile);
    else
        v9 = ((double (__cdecl *)(double (__cdecl *)()))UI_LoadBarProgress_LoadObj)(UI_LoadBarProgress_LoadObj);
    percentDone = v9;
    CL_DrawStretchPic(
        scrPlace,
        x,
        y,
        w * percentDone,
        h,
        horzAlign,
        vertAlign,
        0.0,
        0.0,
        percentDone,
        1.0,
        color,
        material);
}

double __cdecl UI_LoadBarProgress_LoadObj()
{
    float v2; // [esp+4h] [ebp-8h]
    float v3; // [esp+8h] [ebp-4h]

    if ( com_expectedHunkUsage <= 0 )
        return 0.0;
    v2 = (float)com_expectedHunkUsage;
    v3 = (float)Hunk_Used() / v2;
    if ( (float)(v3 - 1.0) < 0.0 )
        return v3;
    else
        return 1.0f;
}

double __cdecl UI_LoadBarProgress_FastFile()
{
    return DB_GetLoadedFraction();
}

void __cdecl UI_FillRectPhysical(float x, float y, float width, float height, const float *color)
{
    if ( sharedUiInfo.assets.whiteMaterial )
        CL_DrawStretchPicPhysical(x, y, width, height, 0.0, 0.0, 0.0, 0.0, color, sharedUiInfo.assets.whiteMaterial);
}

void __cdecl UI_FillRect(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float width,
                float height,
                int horzAlign,
                int vertAlign,
                const float *color)
{
    if ( sharedUiInfo.assets.whiteMaterial )
        CL_DrawStretchPic(
            scrPlace,
            x,
            y,
            width,
            height,
            horzAlign,
            vertAlign,
            0.0,
            0.0,
            0.0,
            0.0,
            color,
            sharedUiInfo.assets.whiteMaterial);
}

void __cdecl UI_DrawSpinner(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float width,
                float height,
                int horzAlign,
                int vertAlign,
                const float *color)
{
    CL_DrawSpinner(scrPlace, x, y, width, height, horzAlign, vertAlign, color);
}

void __cdecl UI_DrawSpinnerLoadbar(
                const ScreenPlacement *scrPlace,
                float x,
                float y,
                float width,
                float height,
                int horzAlign,
                int vertAlign,
                const float *color)
{
    double v8; // st7
    float percentDone; // [esp+28h] [ebp-4h]

    if ( useFastFile->current.enabled )
        v8 = ((double (__cdecl *)(double (__cdecl *)()))UI_LoadBarProgress_FastFile)(UI_LoadBarProgress_FastFile);
    else
        v8 = ((double (__cdecl *)(double (__cdecl *)()))UI_LoadBarProgress_LoadObj)(UI_LoadBarProgress_LoadObj);
    percentDone = v8;
    CL_DrawSpinnerLoadbar(scrPlace, x, y, width, height, horzAlign, vertAlign, color, percentDone);
}

