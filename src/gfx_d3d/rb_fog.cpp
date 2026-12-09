#include "rb_fog.h"
#include "r_dvars.h"
#include "r_scene.h"
#include "r_state.h"
#include <cmath>
#include <qcommon/common.h>
#include <win32/win_shared.h>

#ifdef KISAK_IOS
// fogdiag2 (J): the texsum subst string lives in the Metal layer
// (metal_device.mm); the washlog below prints it so a washlog line
// can be matched to a build/screenshot without cross-referencing.
extern const char *Metal_TexSumSubst(void);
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
        if ( nowMs - s_washlogLastMs >= 1000 )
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
            pitchDeg = -asinf(fwd[2]) * (180.0f / 3.14159265f);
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

