// ios_geomem.cpp — geometry-buffer memory tracker + settings/mode log (fix-3).
// See ios_geomem.h for why. iOS only.

#include "ios_geomem.h"
#include "ios_diag.h"

#include <universal/dvar.h>

#include <string.h>
#include <stdio.h>
#include <malloc/malloc.h> //347 retained residency relief

// ---------------------------------------------------------------------------
// Geometry buffer tracking (side table: pointer -> size).
//
// Static buffers are created once per level (world + models) and freed on
// level unload. The free functions only get the pointer, not the size, so
// we keep a small table mapping pointer -> size. 8192 entries is far more
// than the number of live static buffers (a level has hundreds, not
// thousands); if it ever fills, new buffers are still created, they just
// are not counted (the totals stay a lower bound, never wrong in the
// other direction).
// ---------------------------------------------------------------------------

#define IOS_GEOMEM_MAX_ENTRIES 8192

typedef struct {
    void *ptr;
    int bytes;
    int kind; // 0 = vertex buffer, 1 = index buffer
} IOS_GeomEntry;

static IOS_GeomEntry s_geomEntries[IOS_GEOMEM_MAX_ENTRIES];
static int s_geomEntryCount = 0;
static long long s_geomVBBytes = 0;
static long long s_geomIBBytes = 0;
static int s_geomVBCount = 0;
static int s_geomIBCount = 0;

static void IOS_GeomTrack(void *ptr, int bytes, int kind) {
    if (!ptr || bytes <= 0)
        return;
    if (s_geomEntryCount >= IOS_GEOMEM_MAX_ENTRIES)
        return;
    // Do not double-count the same pointer (defensive; alloc should be unique).
    for (int i = 0; i < s_geomEntryCount; i++) {
        if (s_geomEntries[i].ptr == ptr)
            return;
    }
    s_geomEntries[s_geomEntryCount].ptr = ptr;
    s_geomEntries[s_geomEntryCount].bytes = bytes;
    s_geomEntries[s_geomEntryCount].kind = kind;
    s_geomEntryCount++;
    if (kind == 0) {
        s_geomVBBytes += bytes;
        s_geomVBCount++;
    } else {
        s_geomIBBytes += bytes;
        s_geomIBCount++;
    }
}

static void IOS_GeomUntrack(void *ptr, int kind) {
    if (!ptr)
        return;
    for (int i = 0; i < s_geomEntryCount; i++) {
        if (s_geomEntries[i].ptr == ptr && s_geomEntries[i].kind == kind) {
            int bytes = s_geomEntries[i].bytes;
            if (kind == 0) {
                s_geomVBBytes -= bytes;
                s_geomVBCount--;
            } else {
                s_geomIBBytes -= bytes;
                s_geomIBCount--;
            }
            // Remove by swapping the last entry in (order does not matter).
            s_geomEntryCount--;
            if (i != s_geomEntryCount)
                s_geomEntries[i] = s_geomEntries[s_geomEntryCount];
            return;
        }
    }
    // Unknown pointer: nothing to do (buffer was created before tracking
    // started, or the table was full when it was created).
}

void IOS_GeomTrackVB(void *vb, int bytes) { IOS_GeomTrack(vb, bytes, 0); }
void IOS_GeomTrackIB(void *ib, int bytes) { IOS_GeomTrack(ib, bytes, 1); }
void IOS_GeomUntrackVB(void *vb) { IOS_GeomUntrack(vb, 0); }
void IOS_GeomUntrackIB(void *ib) { IOS_GeomUntrack(ib, 1); }

void IOS_GeomMemSummary(void) {
    double vbMB = (double)s_geomVBBytes / (1024.0 * 1024.0);
    double ibMB = (double)s_geomIBBytes / (1024.0 * 1024.0);
    double totalMB = vbMB + ibMB;
    IOS_DiagNote("geomem: vb=%.1f MB (%d buffers) ib=%.1f MB (%d buffers) total=%.1f MB",
                vbMB, s_geomVBCount, ibMB, s_geomIBCount, totalMB);
}

// ---------------------------------------------------------------------------
// Settings + mode log.
// Reads the dvars by name (robust: no header dependency on the SP/MP
// split). Logs one line so the log alone tells the reader what was played
// and with which settings.
// ---------------------------------------------------------------------------

static const char *IOS_DvarString(const char *name, const char *fallback) {
    // Existence check only — never dereference the dvar struct (the
    // decompiled dvar_s layout is not reliable; reading .current.string
    // directly crashed fix-3 with a bad pointer). The value comes from
    // the engine's own getter, which handles the lookup and type.
    if (!Dvar_FindVar(name))
        return fallback;
    const char *s = Dvar_GetString(name);
    return s ? s : fallback;
}

static int IOS_DvarInt(const char *name, int fallback) {
    if (!Dvar_FindVar(name))
        return fallback;
    return Dvar_GetInt(name);
}

static int IOS_DvarBool(const char *name, int fallback) {
    if (!Dvar_FindVar(name))
        return fallback;
    return Dvar_GetBool(name) ? 1 : 0;
}

// fix-10 (better log): the last-known settings, kept at file scope so
// the crash report can name what was being played at the moment of
// death. Updated by IOS_LogSettingsMode below; read by
// IOS_LastSettingsString (signal-safe: plain statics + snprintf only).
static char s_lastMap[64] = "";
static int s_lastZombie = -1;
static int s_lastShadows = -1;
static int s_lastPicmip = -2;
static int s_lastMaxLights = -1;
static char s_lastRes[32] = "";
// fix-22 (cutscene never plays): track whether a movie/cinematic is
// playing (com_movieIsPlaying dvar), so the log shows if a cutscene
// video is actually running or never starts.
static int s_lastMovie = -1;

// fix-10: format the last-known settings into buf (one short phrase),
// for the crash report. Signal-safe. If nothing has been logged yet,
// says so.
void IOS_LastSettingsString(char *buf, size_t size) {
    if (!buf || size == 0)
        return;
    if (s_lastMap[0] == '\0' && s_lastZombie < 0) {
        snprintf(buf, size, "settings: not yet known (crashed before the first settings sample)");
        return;
    }
    snprintf(buf, size, "settings: map=%s mode=%s shadows=%s picmip=%d res=%s sm_maxLights=%d movie=%s",
             s_lastMap[0] ? s_lastMap : "?",
             s_lastZombie ? "Zombies" : "Campaign",
             s_lastShadows ? "on" : "off",
             s_lastPicmip,
             s_lastRes[0] ? s_lastRes : "?",
             s_lastMaxLights,
             s_lastMovie ? "PLAYING" : "no");
}

void IOS_LogSettingsMode(void) {
    // fix-24: the map name comes from "mapname", NOT "sv_mapname".
    // fix-23 read sv_mapname, which is EMPTY during gameplay (67 settings
    // lines across two fix-23 crash logs show map= / map=?), so the
    // ios_freeload trigger never fired and fix-23 freed nothing. The
    // engine sets "mapname" (Dvar_SetStringByName in cl_cgame_mp.cpp and
    // read in cg_scr_main.cpp, splitscreen.cpp, etc). Fall back to
    // sv_mapname if mapname is empty/unset, so either dvar works.
    const char *map = IOS_DvarString("mapname", "?");
    if (map[0] == '\0' || strcmp(map, "?") == 0) {
        map = IOS_DvarString("sv_mapname", "?");
    }
    int zombie = IOS_DvarBool("zombiemode", 0);
    int shadows = IOS_DvarBool("sm_enable", 0);
    int picmip = IOS_DvarInt("r_picmip", -1);
    const char *res = IOS_DvarString("r_mode", "?");
    int maxLights = IOS_DvarInt("sm_maxLights", -1);
    // fix-22: is a movie/cutscene playing right now?
    int movie = IOS_DvarBool("com_movieIsPlaying", 0);
    // Only log when something changed (map, mode, shadows, picmip, movie)
    // — the diag calls this every tick, and logging the same line every
    // 2 s would flood ios-diag.log. First call always logs (last values
    // start unset), so the log has one line per map/settings state.
    if (strcmp(map, s_lastMap) == 0 && zombie == s_lastZombie
        && shadows == s_lastShadows && picmip == s_lastPicmip
        && movie == s_lastMovie) {
        return;
    }
    strncpy(s_lastMap, map, sizeof(s_lastMap) - 1);
    s_lastMap[sizeof(s_lastMap) - 1] = '\0';
    s_lastZombie = zombie;
    s_lastShadows = shadows;
    s_lastPicmip = picmip;
    s_lastMaxLights = maxLights;
    s_lastMovie = movie;
    strncpy(s_lastRes, res, sizeof(s_lastRes) - 1);
    s_lastRes[sizeof(s_lastRes) - 1] = '\0';
    // fix-23 (jetsam): when a real map first loads, enqueue the
    // "ios_freeload" command so the engine (on its own thread) frees the
    // "*_load" loading-screen images. They are dead weight once gameplay
    // starts. Only once per map (s_freeloadDone resets when the map
    // changes to "?" / menu).
    {
        extern void Cbuf_AddText(int localClientNum, const char *text);
        static int s_freeloadDone = 0;
        static char s_freeloadMap[64] = "";
        int isRealMap = (map[0] != '\0' && strcmp(map, "?") != 0);
        if (!isRealMap) {
            s_freeloadDone = 0;
            s_freeloadMap[0] = '\0';
        } else if (!s_freeloadDone || strcmp(map, s_freeloadMap) != 0) {
            s_freeloadDone = 1;
            strncpy(s_freeloadMap, map, sizeof(s_freeloadMap) - 1);
            s_freeloadMap[sizeof(s_freeloadMap) - 1] = '\0';
            Cbuf_AddText(0, "ios_memtrim347 1\n"); //347 retained residency
            { size_t ret347=malloc_zone_pressure_relief(NULL,0);
              IOS_DiagNote("mem347: transition map=%s reliefReturnedBytes=%zu build=347",map,ret347); }
            IOS_DiagNote("mem: map '%s' loaded, enqueued ios_memtrim347 build=347", map);
        }
    }
    IOS_DiagNote("settings: map=%s mode=%s shadows=%s picmip=%d res=%s sm_maxLights=%d movie=%s",
                map, zombie ? "Zombies" : "Campaign",
                shadows ? "on" : "off", picmip, res, maxLights,
                movie ? "PLAYING" : "no");
}
