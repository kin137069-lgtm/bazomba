#include "rb_fog.h"
#include "r_dvars.h"
#include "r_scene.h"
#include "r_state.h"
#include "rb_postfx.h"
#include <cmath>
#include <qcommon/common.h>
#include <win32/win_shared.h>

#ifdef KISAK_IOS
// fogdiag2 (J): the texsum subst string lives in the Metal layer
// (metal_device.mm); the washlog below prints it so a washlog line
// can be matched to a build/screenshot without cross-referencing.
extern const char *Metal_TexSumSubst(void);
float g_iosLastYaw = 0, g_iosLastPitch = 0; // FIXALL menuview verdict
#endif

void    R_SetFrameFog(GfxCmdBufInput *input, const GfxViewInfo *viewInfo)
{
    float parms2[4]; // [esp+34h] [ebp-68h] BYREF
    float fog_maxDensity; // [esp+44h] [ebp-58h]
    float fog_density; // [esp+48h] [ebp-54h]
    float viewerZ; // [esp+4Ch] [ebp-50h]
    float fogColorVec[5]; // [esp+50h] [ebp-4Ch] BYREF
    float parms[4]; // [esp+64h] [ebp-38h] BYREF
    float endAng; // [esp+74h] [ebp-28h]
    float startAng; // [esp+7Ch] [ebp-20h]
    float slopeAng; // [esp+84h] [ebp-18h]
    const GfxFog *fog; // [esp+88h] [ebp-14h]
    const GfxBackEndData *data; // [esp+8Ch] [ebp-10h]
    //_UNKNOWN *v26; // [esp+90h] [ebp-Ch]
    //GfxCmdBufInput *inputa; // [esp+94h] [ebp-8h]
    //int vars0; // [esp+9Ch] [ebp+0h]
    //
    //v26 = a1;
    //inputa = (GfxCmdBufInput *)vars0;

    // (fogdiag2) hoisted: the fog settings are read up front so the
    // diagnostic log lines below can use them in either branch.
    data = input->data;
    iassert(data);
    fog = &data->fogSettings;

#ifdef KISAK_IOS
    // fogdiag2 (J) retest: one-time proof of the FOG/FOG2 constants the
    // shader receives. When r_fog_disable is on, R_UpdateFrameFog
    // zeroes frontEndDataOut->fogSettings, so density==0 here and
    // FOG/FOG2 go to (0,0,0,0) — fog off. (The first call may be the
    // menu, but the zeroed/live state is the same in any map when the
    // disable is on, because the settings are zeroed, not copied.)
    {
        static bool s_fogdiagFOGLogged = false;
        if ( !s_fogdiagFOGLogged )
        {
            s_fogdiagFOGLogged = true;
            Com_Printf(14, "fogdiag: FOG/FOG2 %s (r_fog=%d r_fog_disable=%d fogDensity=%g)\n",
                       (!r_fog->current.enabled || fog->density == 0.0f) ? "zeroed" : "live",
                       r_fog->current.enabled, r_fog_disable->current.enabled, fog->density);
        }
    }
    // washlog (J): per-second brown-wash correlation log (user order
    // 2026-12-09 ~19:07 — "Build a log that tell you this"). One line
    // per second, kisakblack, tag washlog:. Camera pos/yaw/pitch, sun
    // dir, view-vs-sun angle, c18/c19 actually in use, fog settings,
    // a ground-spec proxy, and the texsum subst string, so a line can
    // be matched to a screenshot by camera/time. Read-only
    // instrumentation — it changes no rendering, so it cannot affect
    // the fog verdict.
    {
        static unsigned int s_washlogLastMs = 0;
        unsigned int nowMs = Sys_Milliseconds();
        if ( nowMs - s_washlogLastMs >= 10000 )
        {
            const float *origin = viewInfo->cullViewInfo.viewParms.origin;
            const float *fwd = viewInfo->cullViewInfo.viewParms.axis[0];
            const GfxLight *sun = &input->data->sunLight;
            float yawDeg, pitchDeg, sunLen, sunDirX, sunDirY, sunDirZ;
            float dot, sunAngDeg, hx, hy, hz, hLen, specProxy, c19mag, fogF;
            s_washlogLastMs = nowMs;
            // yaw/pitch from the forward vector (CoD convention:
            // forward = (cos p * cos y, cos p * sin y, -sin p)).
            yawDeg = atan2f(fwd[1], fwd[0]) * (180.0f / 3.14159265f);
            { extern float g_iosLastYaw, g_iosLastPitch; g_iosLastYaw = yawDeg; }
            pitchDeg = -asinf(fwd[2]) * (180.0f / 3.14159265f);
            g_iosLastPitch = pitchDeg;
            sunLen = sqrtf(sun->dir[0] * sun->dir[0] + sun->dir[1] * sun->dir[1] + sun->dir[2] * sun->dir[2]);
            sunDirX = sunLen > 0.0f ? sun->dir[0] / sunLen : 0.0f;
            sunDirY = sunLen > 0.0f ? sun->dir[1] / sunLen : 0.0f;
            sunDirZ = sunLen > 0.0f ? sun->dir[2] / sunLen : 0.0f;
            dot = fwd[0] * sunDirX + fwd[1] * sunDirY + fwd[2] * sunDirZ;
            if ( dot > 1.0f ) dot = 1.0f;
            if ( dot < -1.0f ) dot = -1.0f;
            sunAngDeg = acosf(dot) * (180.0f / 3.14159265f);
            // Ground-spec proxy: Blinn half-vector for a horizontal
            // ground normal (0,0,1), gloss 64, times |c19|. Rough
            // indicator only — it rises when the camera looks toward
            // the sun and the spec lobe can fire at the camera.
            // bloomkill (L): read the CONSTANT ARRAY, not the BSP sun
            // struct — the shader receives input->consts, and the c19
            // zero is written there (r_scene.cpp:2174, KISAK_IOS).
            // The old read (sun->specularColor, the map's real value)
            // printed c19=(12.13,6.39,2.77) even with the zero in
            // effect, which made the washlog misleading.
            hx = sunDirX - fwd[0];
            hy = sunDirY - fwd[1];
            hz = sunDirZ - fwd[2];
            hLen = sqrtf(hx * hx + hy * hy + hz * hz);
            specProxy = 0.0f;
            if ( hLen > 0.0f && hz > 0.0f )
            {
                c19mag = sqrtf(input->consts[CONST_SRC_CODE_SUN_SPECULAR][0] * input->consts[CONST_SRC_CODE_SUN_SPECULAR][0] + input->consts[CONST_SRC_CODE_SUN_SPECULAR][1] * input->consts[CONST_SRC_CODE_SUN_SPECULAR][1] + input->consts[CONST_SRC_CODE_SUN_SPECULAR][2] * input->consts[CONST_SRC_CODE_SUN_SPECULAR][2]);
                specProxy = powf(hz / hLen, 64.0f) * c19mag;
            }
            // Fog factor at 2 m (near wash distance), simple exp
            // model: fogF = 1 - exp(-density * 2). ~0 at near range
            // for the map's density — that is the point (fog cannot
            // wash the near ground). 0 when fog is off or density 0.
            fogF = 0.0f;
            if ( r_fog->current.enabled && fog->density > 0.0f )
                fogF = 1.0f - expf(-fog->density * 2.0f);
            Com_Printf(14, "washlog: t=%.1f pos=(%.1f,%.1f,%.1f) yaw=%.1f pitch=%.1f sunDir=(%.3f,%.3f,%.3f) sunAng=%.1f c18=(%.2f,%.2f,%.2f) c19=(%.2f,%.2f,%.2f) fogDens=%g fogStart=%g fogColor=(%.2f,%.2f,%.2f) fogF=%.4f specProxy=%.3f subst=%s\n",
                       nowMs / 1000.0f,
                       origin[0], origin[1], origin[2],
                       yawDeg, pitchDeg,
                       sunDirX, sunDirY, sunDirZ, sunAngDeg,
                       // bloomkill (L): c18/c19 from the constant
                       // array (what the shader actually receives),
                       // not the BSP sun struct — see the specProxy
                       // note above. Expect c19=(0.00,0.00,0.00).
                       input->consts[CONST_SRC_CODE_SUN_DIFFUSE][0], input->consts[CONST_SRC_CODE_SUN_DIFFUSE][1], input->consts[CONST_SRC_CODE_SUN_DIFFUSE][2],
                       input->consts[CONST_SRC_CODE_SUN_SPECULAR][0], input->consts[CONST_SRC_CODE_SUN_SPECULAR][1], input->consts[CONST_SRC_CODE_SUN_SPECULAR][2],
                       fog->density, fog->fogStart,
                       fog->color[0], fog->color[1], fog->color[2],
                       fogF, specProxy, Metal_TexSumSubst());
        }
    }
    // scopelog (M): per-second scope + bloom diagnostic (user order
    // 2026-12-09 ~20:39 — "Make a log that give you everything about
    // tge scoop and bloom"). One set of lines per second, kisakblack,
    // tag scopelog:. The scope/DOF line (is DOF running, what are the
    // DOF values, is r_dof_enable actually 0), the bloom lines (the
    // viewInfo->bloom values — the discriminator between (A) map
    // vision values and (B) a Metal remap error), and the film line.
    // Plus a transition line the moment the DOF-running signal flips
    // (the renderer-side proxy for scope on/off — there is no ADS
    // flag in the renderer structs, so BG_UsingSniperScope /
    // fWeaponPosFrac / adsRequested / weapon name / overlayReticle /
    // adsDofStart/End and the vision name are cgame-side and are NOT
    // logged here; the renderer-side proxy covers the blur question).
    // Read-only instrumentation — it changes no rendering.
    // Note: the bloomkill goto apply skips RB_SetBloomConstants, so
    // the derived consts[121]-[136] are stale under the kill — these
    // lines log viewInfo->bloom (kill-independent, the discriminator).
    {
        static unsigned int s_scopelogLastMs = 0;
        static int s_scopeDofFXPrev = -1;
        unsigned int nowMs = Sys_Milliseconds();
        int dofFX = RB_UsingDepthOfFieldFX(viewInfo) ? 1 : 0;
        // Transition line — unthrottled, so the parent sees exactly
        // when the blur starts/stops.
        if ( s_scopeDofFXPrev != -1 && dofFX != s_scopeDofFXPrev )
        {
            Com_Printf(14, "scopelog: TRANSITION dofFX %d->%d t=%.1f vm=%.2f/%.2f nearBlur=%.2f farBlur=%.2f\n",
                       s_scopeDofFXPrev, dofFX, nowMs / 1000.0f,
                       viewInfo->dof.viewModelStart, viewInfo->dof.viewModelEnd,
                       viewInfo->dof.nearBlur, viewInfo->dof.farBlur);
        }
        s_scopeDofFXPrev = dofFX;
        if ( nowMs - s_scopelogLastMs >= 10000 )
        {
            const GfxBloom *bloom = &viewInfo->bloom;
            const GfxFilm *film = &viewInfo->film;
            s_scopelogLastMs = nowMs;
            Com_Printf(14, "scopelog: t=%.1f scope dofFX=%d dofEn=%d dofTweak=%d vm=%.2f/%.2f near=%.2f/%.2f/%.2f far=%.2f/%.2f/%.2f bias=%.3f\n",
                       nowMs / 1000.0f,
                       dofFX,
                       r_dof_enable->current.enabled ? 1 : 0,
                       r_dof_tweak->current.enabled ? 1 : 0,
                       viewInfo->dof.viewModelStart, viewInfo->dof.viewModelEnd,
                       viewInfo->dof.nearStart, viewInfo->dof.nearEnd, viewInfo->dof.nearBlur,
                       viewInfo->dof.farStart, viewInfo->dof.farEnd, viewInfo->dof.farBlur,
                       r_dof_bias->current.value);
            Com_Printf(14, "scopelog: t=%.1f bloom cs=(%.3g,%.3g,%.3g,%.3g) ts=(%.3g,%.3g,%.3g,%.3g) bp=(%.3g,%.3g,%.3g,%.3g) tw=(%.3g,%.3g,%.3g,%.3g) expCtl=(%.3g,%.3g,%.3g,%.3g) expW=(%.3g,%.3g,%.3g,%.3g) expSrc=%d blurR=%.3g persist=%.3g tweaks=%d\n",
                       nowMs / 1000.0f,
                       bloom->bloomColorScale[0], bloom->bloomColorScale[1], bloom->bloomColorScale[2], bloom->bloomColorScale[3],
                       bloom->bloomTintScale[0], bloom->bloomTintScale[1], bloom->bloomTintScale[2], bloom->bloomTintScale[3],
                       bloom->bloomCurveBreakpoint[0], bloom->bloomCurveBreakpoint[1], bloom->bloomCurveBreakpoint[2], bloom->bloomCurveBreakpoint[3],
                       bloom->bloomTintWeights[0], bloom->bloomTintWeights[1], bloom->bloomTintWeights[2], bloom->bloomTintWeights[3],
                       bloom->bloomExpansionControl[0], bloom->bloomExpansionControl[1], bloom->bloomExpansionControl[2], bloom->bloomExpansionControl[3],
                       bloom->bloomExpansionWeights[0], bloom->bloomExpansionWeights[1], bloom->bloomExpansionWeights[2], bloom->bloomExpansionWeights[3],
                       bloom->bloomExpansionSource, bloom->bloomBlurRadius, bloom->bloomPersistence,
                       r_bloomTweaks->current.enabled ? 1 : 0);
            // bloomdiag (O): streak tints/levels were unlogged; the
            // streak pass overwrites consts[135]/[136] (the apply reads
            // only postFxControl0..2, the remap only 0..8, so the
            // overwrite cannot be the wash — but the values were never
            // on the record, and the next round needs them to rule the
            // streak path out completely).
            Com_Printf(14, "scopelog: t=%.1f streak xTint=(%.3g,%.3g,%.3g) xInner=(%.3g,%.3g,%.3g) xOuter=(%.3g,%.3g,%.3g) xLv0=(%.3g,%.3g,%.3g,%.3g) xLv1=(%.3g,%.3g,%.3g,%.3g) yTint=(%.3g,%.3g,%.3g) yInner=(%.3g,%.3g,%.3g) yOuter=(%.3g,%.3g,%.3g) yLv0=(%.3g,%.3g,%.3g,%.3g) yLv1=(%.3g,%.3g,%.3g,%.3g)\n",
                       nowMs / 1000.0f,
                       bloom->bloomStreakXTint[0], bloom->bloomStreakXTint[1], bloom->bloomStreakXTint[2],
                       bloom->bloomStreakXInnerTint[0], bloom->bloomStreakXInnerTint[1], bloom->bloomStreakXInnerTint[2],
                       bloom->bloomStreakXOuterTint[0], bloom->bloomStreakXOuterTint[1], bloom->bloomStreakXOuterTint[2],
                       bloom->bloomStreakXLevels0[0], bloom->bloomStreakXLevels0[1], bloom->bloomStreakXLevels0[2], bloom->bloomStreakXLevels0[3],
                       bloom->bloomStreakXLevels1[0], bloom->bloomStreakXLevels1[1], bloom->bloomStreakXLevels1[2], bloom->bloomStreakXLevels1[3],
                       bloom->bloomStreakYTint[0], bloom->bloomStreakYTint[1], bloom->bloomStreakYTint[2],
                       bloom->bloomStreakYInnerTint[0], bloom->bloomStreakYInnerTint[1], bloom->bloomStreakYInnerTint[2],
                       bloom->bloomStreakYOuterTint[0], bloom->bloomStreakYOuterTint[1], bloom->bloomStreakYOuterTint[2],
                       bloom->bloomStreakYLevels0[0], bloom->bloomStreakYLevels0[1], bloom->bloomStreakYLevels0[2], bloom->bloomStreakYLevels0[3],
                       bloom->bloomStreakYLevels1[0], bloom->bloomStreakYLevels1[1], bloom->bloomStreakYLevels1[2], bloom->bloomStreakYLevels1[3]);
            Com_Printf(14, "scopelog: t=%.1f bloomCurve loBlk=(%.3g,%.3g,%.3g,%.3g) loGam=(%.3g,%.3g,%.3g,%.3g) loWht=(%.3g,%.3g,%.3g,%.3g) loRBlk=(%.3g,%.3g,%.3g,%.3g) loRWht=(%.3g,%.3g,%.3g,%.3g) hiBlk=(%.3g,%.3g,%.3g,%.3g) hiGam=(%.3g,%.3g,%.3g,%.3g) hiWht=(%.3g,%.3g,%.3g,%.3g) hiRBlk=(%.3g,%.3g,%.3g,%.3g) hiRWht=(%.3g,%.3g,%.3g,%.3g)\n",
                       nowMs / 1000.0f,
                       bloom->bloomCurveLoBlack[0], bloom->bloomCurveLoBlack[1], bloom->bloomCurveLoBlack[2], bloom->bloomCurveLoBlack[3],
                       bloom->bloomCurveLoGamma[0], bloom->bloomCurveLoGamma[1], bloom->bloomCurveLoGamma[2], bloom->bloomCurveLoGamma[3],
                       bloom->bloomCurveLoWhite[0], bloom->bloomCurveLoWhite[1], bloom->bloomCurveLoWhite[2], bloom->bloomCurveLoWhite[3],
                       bloom->bloomCurveLoRemapBlack[0], bloom->bloomCurveLoRemapBlack[1], bloom->bloomCurveLoRemapBlack[2], bloom->bloomCurveLoRemapBlack[3],
                       bloom->bloomCurveLoRemapWhite[0], bloom->bloomCurveLoRemapWhite[1], bloom->bloomCurveLoRemapWhite[2], bloom->bloomCurveLoRemapWhite[3],
                       bloom->bloomCurveHiBlack[0], bloom->bloomCurveHiBlack[1], bloom->bloomCurveHiBlack[2], bloom->bloomCurveHiBlack[3],
                       bloom->bloomCurveHiGamma[0], bloom->bloomCurveHiGamma[1], bloom->bloomCurveHiGamma[2], bloom->bloomCurveHiGamma[3],
                       bloom->bloomCurveHiWhite[0], bloom->bloomCurveHiWhite[1], bloom->bloomCurveHiWhite[2], bloom->bloomCurveHiWhite[3],
                       bloom->bloomCurveHiRemapBlack[0], bloom->bloomCurveHiRemapBlack[1], bloom->bloomCurveHiRemapBlack[2], bloom->bloomCurveHiRemapBlack[3],
                       bloom->bloomCurveHiRemapWhite[0], bloom->bloomCurveHiRemapWhite[1], bloom->bloomCurveHiRemapWhite[2], bloom->bloomCurveHiRemapWhite[3]);
            Com_Printf(14, "scopelog: t=%.1f film en=%d mid=%.2f/%.2f darkF=%.2f lightF=%.2f bleach=(%.2f,%.2f,%.2f) temp=(%.2f,%.2f,%.2f) hue=(%.2f,%.2f,%.2f) sat=(%.2f,%.2f,%.2f) darkT=(%.2f,%.2f,%.2f) midT=(%.2f,%.2f,%.2f) lightT=(%.2f,%.2f,%.2f) contrast=(%.2f,%.2f,%.2f) lut=%.2f sCurve=%g shoulder=%.3g linear=%.3g/%.3g toe=%.3g/%.3g/%.3g\n",
                       nowMs / 1000.0f,
                       film->enabled ? 1 : 0,
                       film->filmMidStart, film->filmMidEnd,
                       film->filmDarkFeather, film->filmLightFeather,
                       film->filmBleach[0], film->filmBleach[1], film->filmBleach[2],
                       film->filmColorTemp[0], film->filmColorTemp[1], film->filmColorTemp[2],
                       film->filmHue[0], film->filmHue[1], film->filmHue[2],
                       film->filmSaturation[0], film->filmSaturation[1], film->filmSaturation[2],
                       film->filmDarkTint[0], film->filmDarkTint[1], film->filmDarkTint[2],
                       film->filmMidTint[0], film->filmMidTint[1], film->filmMidTint[2],
                       film->filmLightTint[0], film->filmLightTint[1], film->filmLightTint[2],
                       film->filmContrast[0], film->filmContrast[1], film->filmContrast[2],
                       film->filmLut, film->sCurveEnable,
                       film->sCurveShoulderStrength,
                       film->sCurveLinearStrength, film->sCurveLinearAngle,
                       film->sCurveToeStrength, film->sCurveToeNumerator, film->sCurveToeDenominator);
        }
    }
#endif

    if (r_fog->current.enabled)
    {
        R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_SUN_FOG_COLOR, data->fogSettings.sunFogColor);
        R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_SUN_FOG_DIR, data->fogSettings.sunFogDir);
        slopeAng = 1.0e7;
        startAng = cos(data->fogSettings.sunFogStartAng * 0.017453292);
        endAng = cos(data->fogSettings.sunFogEndAng * 0.017453292);

        if ((startAng - endAng) != 0.0)
            slopeAng = 1.0 / (startAng - endAng);

        parms[0] = (-(endAng)) * slopeAng;
        parms[1] = slopeAng;
        parms[2] = 0.0f;
        parms[3] = 0.0f;
        R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_SUN_FOG, parms);
        fogColorVec[0] = fog->color[0];
        fogColorVec[1] = fog->color[1];
        fogColorVec[2] = fog->color[2];
        fogColorVec[3] = fog->color[3];
        R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_FOG_COLOR, fogColorVec);
        viewerZ = viewInfo->cullViewInfo.viewParms.origin[2] - fog->baseHeight;
        fog_density = fog->density;
        fog_maxDensity = fog->maxDensity;
        if (fog_density == 0.0)
        {
            R_SetInputCodeConstant(input, CONST_SRC_CODE_FOG, 0.0, 0.0, 0.0, 0.0);
            R_SetInputCodeConstant(input, CONST_SRC_CODE_FOG2, 0.0, 0.0, 0.0, 0.0);
        }
        else
        {
            memset(&parms2[1], 0, 12);

            if (fog_maxDensity > (100.0 * fog_density))
                fog_maxDensity = 100.0 * fog_density;
            if (fog_density > fog_maxDensity)
                fog_maxDensity = fog_density;

            parms[0] = log((float)(fog_density / fog_maxDensity)) - (float)((float)(fog->heightDensity * viewerZ) * log(2.0));
            if (parms[0] >= 0.0)
            {
                parms2[0] = parms[0] + 1.0;
            }
            else
            {
                parms2[0] = exp(parms[0]);
            }

            parms[1] = -fog_maxDensity;
            parms[2] = fog_density * fog->fogStart;
            parms[3] = -fog->heightDensity * log(2.0);

            if (fog->heightDensity > 0.0)
            {
                parms[1] *= log(2.0);
            }
            R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_FOG, parms);
            R_SetInputCodeConstantFromVec4(input, CONST_SRC_CODE_FOG2, parms2);
        }
    }
    else
    {
        R_SetInputCodeConstant(input, CONST_SRC_CODE_FOG, 0.0, 0.0, 0.0, 0.0);
        R_SetInputCodeConstant(input, CONST_SRC_CODE_FOG2, 0.0, 0.0, 0.0, 0.0);
    }
}

