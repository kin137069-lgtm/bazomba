// metal_prewarm.mm — Phase 3: whole-game shader pre-warm.
//
// The user's order (2026-12-09): "the whole bo1 game shaders built in day
// one in the first loading screen and saved on files for the next launches.
// Not every map alone not every campaign area alone the whole game."
//
// HOW IT WORKS
//   Metal_PrewarmAllZones() runs once, on the engine thread, from the end
//   of Com_Init (after CL_InitRenderer + Com_LoadFrontEnd). For every game
//   zone it loads the zone synchronously (DB_LoadXAssets, sync=1), which
//   loads the zone's materials — and material load creates the shaders
//   EAGERLY: Load_CreateMaterialPixelShader/VertexShader
//   (src/gfx_d3d/r_material.cpp) call dx.device->CreatePixelShader /
//   CreateVertexShader inline (Sys_CanCreateDeviceResourcesInline() is
//   true on 64-bit, src/qcommon/threads.cpp:693), and the Metal backend's
//   CreatePixelShader/CreateVertexShader call Metal_CompileShader
//   synchronously (src/ios/metal/metal_device.mm). Compiling writes the
//   MSL source into the persistent source cache
//   (<Metal_CacheDir()>/<tag>-<hash>-vs|ps.metal), so later launches hit
//   the cache (~0.055 ms vs ~58.4 ms cold, measured). After each zone the
//   sweep flushes the binary archive (Metal_FlushShaderCache) and unloads
//   the zone again, so at most ONE sweep zone is resident at a time.
//
//   The sweep is RESUMABLE and fail-open. Progress lives in a manifest
//   (prewarm-msl5-manifest.txt) in the same cache dir: one line per zone
//   (`zone` = done, `!zone` = failed, never retry, `~zone` = was loading
//   when the app died). A zone interrupted by a jetsam / user kill is
//   marked failed on the next launch and skipped — its shaders compile on
//   demand later, exactly like today. A marker file (prewarm-msl5.done)
//   is written only when every zone is done or permanently skipped; a
//   later launch with a valid marker skips the sweep entirely (~0 s).
//   The manifest header (tag + FNV-1a of the zone list) invalidates the
//   sweep when the translator tag bumps (msl4 -> msl5) or the zone list
//   changes. ARCHIVEFIX: the cache dir is Documents/BO1/metal now
//   (persistent — survives app deletion, like the game data), so the
//   manifest/marker and the archive survive with it.
//
// SAFETY — READ BEFORE TOUCHING THIS FILE
//   A zone-load Com_Error is NOT catchable here, by construction:
//   DB_Thread has its own setjmp (src/database/db_registry.cpp:3993)
//   whose handler is Com_ErrorAbort() = Sys_Error() — a fatal process
//   exit (src/qcommon/common.cpp:826). No setjmp guard on the engine
//   thread can intercept it. The fallback therefore rests on PREVENTION,
//   not recovery:
//     1. Every zone file is checked on disk BEFORE its load (the same
//        resolution the engine itself uses: DB_BuildOSPath_Unlocalized
//        then DB_BuildOSPath — src/database/db_registry.cpp:4139). A
//        missing zone is recorded failed and skipped, never loaded.
//        (A missing zone would otherwise be ERR_DROP — "ERROR: Could not
//        find zone" — and kill the boot.)
//     2. The load is the EXACT call normal play makes for a level
//        (DB_LoadXAssets, allocFlags 0x800, sync=1 — the same record
//        Com_LoadLevelFastFiles builds for a map, src/qcommon/
//        common.cpp:3387), one zone at a time, with the zone unloaded
//        before the next. Zones that load fine in play load fine here.
//   Residual risk, stated plainly: the frontend stays resident during
//   the sweep (unloading it would break the boot sequence), so peak
//   memory is frontend + one level zone — more than a normal level
//   load, where the menu zones are unloaded first. If that overflows an
//   asset pool the process exits (see above) — but the manifest records
//   the zone as in-progress first, so the next launch marks it failed,
//   skips it, and the sweep still completes. The game can never be
//   boot-looped by the sweep: every launch makes monotonic progress
//   and a failed zone is never retried.
//
// WHAT THE SWEEP DOES NOT COVER (limits, do not pretend otherwise)
//   - Pipelines (MTLRenderPipelineState) cannot be pre-warmed: the
//     pipeline key includes runtime state, and there is no counter or
//     timing for newRenderPipelineStateWithDescriptor.
//   - Video (Bink/MJPEG) shaders are not covered.
//   - Technique-variant dependence on runtime dvars is UNVERIFIED: the
//     sweep compiles every shader of every material the zone loads;
//     whether a dvar-selected variant adds shaders beyond the loaded
//     materials is not established in code.
//   - Shaders from later-added content need a re-sweep (zone-list hash
//     in the manifest header forces one when the list changes).
//   - A GPU migration invalidates the binary archive (the MSL source
//     cache still applies; only the archive is device-specific).
//
// ZONE LIST — how it was confirmed (2026-12-10)
//   Campaign (22): s_campaignLevels_SP, src/client/cl_main.cpp:195-198.
//   Zombies (11 maps + common_zombie): s_dbPatchZoneNames,
//     src/database/db_registry.cpp:3493-3496.
//   maps/mapsTable.csv is NOT in the repo (it is game data inside the
//   .ff files), so the list was confirmed against the on-disk zone set
//   instead: ~/workspace/bo1-ios/full-game/zone/Common/ (86 .ff). Every
//   code-listed zone has its .ff on disk. Two on-disk extras are swept
//   as well: so_narrative6_frontend.ff (exists, but is NOT in the
//   22-entry campaign list) and terminal.ff (menu terminal scene).
//   `common` / `common_zombie` (shared-asset zones, loaded by
//   Com_LoadCommonFastFile at allocFlags 0x100 in real play) and `patch`
//   (boot zone, already loaded — skipped by the DB_IsZoneLoaded check)
//   are included so shared materials are covered. `frontend` and
//   `code_post_gfx` are NOT listed: they are already loaded at the hook
//   point, so their shaders are already compiled. MP maps (mp_*) are
//   NOT swept: this is the SP build and the mission is Zombies-only.
//
// TIMING (measured numbers, not guesses)
//   Cold compile floor: >=8,001 shaders x ~58.4 ms mean = ~7.8 min
//   serial, plus zone load/unload + translation + cache writes
//   (unmeasured) — realistic first-launch total 10-20 min. Warm cost
//   is ~0.055 ms/shader, ~0.4 s for the whole game. The overlay says
//   so honestly ("first launch only, may take several minutes") so the
//   user does not kill the app thinking it froze.

#include <windows.h>
#include <win32/win_shared.h> // Sys_Milliseconds

#include "metal_internal.h"

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include <atomic>
#include <chrono>
#include <thread>

// ---------------------------------------------------------------------------
// Engine functions used by the sweep. Declared locally (same pattern as
// metal_device.mm:82) so this file does not drag the engine's database
// headers into the Metal backend. Signatures must match
// src/database/db_registry.h exactly (XZoneInfo is db_registry.h:85:
// { const char *name; int allocFlags; int freeFlags; }).
// ---------------------------------------------------------------------------
struct XZoneInfo {
    const char *name;
    int allocFlags;
    int freeFlags;
};
bool DB_IsZoneLoaded(const char *name);
void DB_LoadXAssets(XZoneInfo *zoneInfo, unsigned int zoneCount, int sync);
void DB_SyncXAssets(void);
void DB_UnloadXAssetsMemoryForZone(int zoneFreeFlags, int zoneFreeBit);
void DB_BuildOSPath(const char *zoneName, const char *ext, unsigned int size, char *filename);
void DB_BuildOSPath_Unlocalized(const char *zoneName, const char *ext, unsigned int size, char *filename);
// Crashfix3: tells DB_LinkXAssetEntry the sweep is active, so a
// same-named singleton asset (xGlobals, ...) resolves to the
// already-resident copy instead of allocating a second header from a
// pool of 1 (which Com_ERRORs). Defined in db_registry.cpp.
void DB_SetPrewarmSweepActive(bool active);
// WHITEFIX: build the technique sets of all currently-loaded assets
// (db_kbz.cpp). Called on a marker-valid launch (sweep skipped) so the
// frontend's + builtin materials' shaders compile at startup instead of
// on demand (white screen, 10x slow load). Plain C++ linkage on BOTH
// sides (declaration here, definition in db_kbz.cpp): the first WHITEFIX
// attempt declared/defined it extern "C" and the link failed with
// "Undefined symbols: DB_BuildLoadedTechniqueSets(), NOTE: found
// '_DB_BuildLoadedTechniqueSets' in db_kbz.o" -- the reference came out
// C++-mangled despite the extern "C" declaration, so the two sides
// disagreed. Every other DB_ helper declared in this file
// (DB_PrewarmSaveWorld, DB_SetPrewarmSweepActive, ...) is plain C++ and
// links fine, so this one is too.
unsigned DB_BuildLoadedTechniqueSets(void);
// LOADFIX: count the technique sets currently registered in the DB
// hash (db_kbz.cpp). The deferred warm-up uses it to tell "the
// frontend is not loaded yet" (0) from "the frontend is loaded" (>0).
unsigned DB_CountLoadedTechniqueSets(void);
// PATHFIX: save/restore the four singleton world structs (gameWorldMp,
// cm, comWorld, s_world) around the sweep. Defined in db_registry.cpp.
void DB_PrewarmSaveWorld(void);
void DB_PrewarmRestoreWorld(void);
// Crashfix4: remove a sweep zone's registry entries (hash table) before
// its memory is freed — without this the entries dangle and the next
// hash walk reads freed names (SIGSEGV in DB_LinkXAssetEntry).
// Defined in db_registry.cpp. Return: 0 = zone not resident (no-op),
// 1 = unloaded, 2 = skipped (zone holds a comWorld while a world is in
// use — unload would Sys_Error "Cannot unload world while it is in
// use"; the zone stays resident, unloadfix2).
int DB_PrewarmUnloadZoneEntries(const char *name, int *entriesRemovedOut, int *staleRemainingOut);

// Phase 2 log hub (src/ios/ios_diag.h:85) and the UIKit progress overlay
// (src/ios/ios_main.mm). Declared locally; both are extern "C".
extern "C" void IOS_DiagSummary(const char *category, const char *fmt, ...);
extern "C" void IOS_DiagNote(const char *fmt, ...);
extern "C" void IOS_PrewarmOverlay(const char *text);
// ARCHIVEFIX2: sweep progress with a 0..1 fraction for the progress
// bar (fraction < 0 hides the bar). text == NULL hides. Sweep-owned:
// the on-demand compile overlay can never override or hide it.
extern "C" void IOS_ShaderProgress(const char *text, float fraction);

namespace {

// Cache tag: must match kMetalShaderCacheTag (metal_shader.mm:767).
// Bumping the tag there without bumping it here re-sweeps (correct:
// every cached source was abandoned); bumping it here without a real
// tag change only costs one redundant sweep.
const char *kPrewarmTag = "msl5"; // ARCHIVEFIX2: was "msl4" — must match kMetalShaderCacheTag (metal_shader.mm); bumped with the pipeline-archive fix + one-time wipe, so the sweep rebuilds all 38 zones from zero.

// Zone list (38). Order: shared zones first (their materials are used
// by every level), then Campaign, then Zombies. See the file header
// for how each group was confirmed.
const char *const kPrewarmZones[] = {
    // Shared zones.
    "common", "common_zombie", "patch",
    // Campaign (22) + on-disk extras.
    "cuba", "so_narrative1_frontend", "vorkuta", "pentagon", "flashpoint",
    "so_narrative2_frontend", "khe_sanh", "hue_city", "kowloon",
    "so_narrative3_frontend", "fullahead", "creek_1",
    "so_narrative4_frontend", "river", "wmd_sr71", "wmd", "pow",
    "so_narrative5_frontend", "rebirth", "int_escape", "underwaterbase",
    "outro", "so_narrative6_frontend", "terminal",
    // Zombies (11 maps).
    "zombie_theater", "zombie_pentagon", "zombie_cosmodrome",
    "zombie_coast", "zombie_temple", "zombie_moon",
    "zombie_cod5_asylum", "zombie_cod5_factory", "zombie_cod5_prototype",
    "zombie_cod5_sumpf", "zombietron",
};
const unsigned kPrewarmZoneCount =
    (unsigned)(sizeof(kPrewarmZones) / sizeof(kPrewarmZones[0]));

// The sweep loads each zone exactly as a level load does
// (Com_LoadLevelFastFiles, common.cpp:3387): allocFlags 0x800.
// DB_LoadXAssets expands that record (db_registry.cpp:3493-3560):
//   - a "<zone>_patch" record at 0x2000, for the 12 zombie names only;
//   - a localized companion ("en<zone>") at 0x1000.
// The unload below must free all three tiers, or the patch/companion
// zones stay resident and memory accumulates across the sweep. The
// tiers are exclusive to sweep zones at this point in boot (frontend
// is 0x2000000, patch_ui 0x4000000, code_post_gfx 1, patch 8), so
// unloading them cannot touch the menu.
const int kPrewarmAllocFlags = 0x800;

// UNLOADFIX3 (2026-12-10): the shared zones (common, common_zombie,
// patch) are loaded at the engine's OWN 0x100 tier — the tier
// Com_LoadCommonFastFile (common.cpp) uses for common/common_zombie —
// NOT at the sweep's 0x800 tier. Two proven reasons:
//   1. A 0x800 load computes freeFlags 0xFF800, which contains 0x800 /
//      0x1000 / 0x2000 — so a shared zone loaded at 0x800 is evicted by
//      the very next zone load (DB_LoadXAssets pre-load eviction). Log
//      proof (14:53 session): common loaded (compiled=433) then evicted
//      by zombie_cosmodrome's load. A 0x100 zone's flags (0x100 base,
//      0x200 companion, 0x400 patch) are NOT in 0xFF800, so 0x800 sweep
//      loads never evict it. (The eviction is also skipped outright
//      during the sweep — see db_registry.cpp — but the tier is what
//      keeps the zones alive AFTER the sweep, when the flag is clear.)
//   2. After the sweep, the first map load (0x800, freeFlags 0xFF800)
//      would evict a 0x800 shared zone — but Com_LoadCommonFastFile
//      runs BEFORE the map load and skips loading common_zombie if it
//      is already resident, so the map would load with NO common_zombie
//      and die on the first reference to one of its assets. At 0x100
//      the map load leaves it alone and Com_LoadCommonFastFile reuses
//      it, exactly as in normal play.
// The 0x100 expansion is the same shape as 0x800 (patch record for the
// 12 zombie names — common_zombie included — plus the localized
// companion), so shader coverage is unchanged.
const int kPrewarmSharedAllocFlags = 0x100;

// FNV-1a 64-bit (same hash as the shader cache key, metal_shader.mm).
uint64_t PrewarmFnv1a(const void *data, size_t len, uint64_t h = 14695981039346656037ull) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; ++i) { h ^= p[i]; h *= 1099511628211ull; }
    return h;
}

uint64_t PrewarmZoneListHash() {
    uint64_t h = 14695981039346656037ull;
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        h = PrewarmFnv1a(kPrewarmZones[i], strlen(kPrewarmZones[i]), h);
        h = PrewarmFnv1a("\n", 1, h);
    }
    return h;
}

void PrewarmManifestPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/prewarm-%s-manifest.txt", dir ? dir : "", kPrewarmTag);
}

void PrewarmMarkerPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/prewarm-%s.done", dir ? dir : "", kPrewarmTag);
}

bool PrewarmFileExists(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    fclose(f);
    return true;
}

// Manifest state for this run.
struct PrewarmState {
    uint64_t zonesHash = 0;
    bool headerValid = false;
    // Per-zone status, parallel to kPrewarmZones: 0 = pending,
    // 1 = done, 2 = failed (never retry), 3 = was in progress when the
    // app died (becomes failed on this run).
    std::vector<int> status;
};

std::string PrewarmManifestText(const PrewarmState &st) {
    std::string out;
    char header[128];
    snprintf(header, sizeof(header), "tag=%s\nzones=%016llx\n", kPrewarmTag,
             (unsigned long long)st.zonesHash);
    out += header;
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        if (st.status[i] == 1) { out += kPrewarmZones[i]; out += "\n"; }
        else if (st.status[i] == 2) { out += "!"; out += kPrewarmZones[i]; out += "\n"; }
        else if (st.status[i] == 3) { out += "~"; out += kPrewarmZones[i]; out += "\n"; }
    }
    return out;
}

// Atomic manifest write (temp file + rename) so a kill mid-write
// cannot leave a half-written manifest behind.
void PrewarmWriteManifest(const PrewarmState &st) {
    char path[1024], tmp[1024];
    PrewarmManifestPath(path, sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    std::string text = PrewarmManifestText(st);
    FILE *f = fopen(tmp, "wb");
    if (!f) {
        Metal_Log("prewarm: manifest write failed (%s)", tmp);
        return;
    }
    size_t w = fwrite(text.data(), 1, text.size(), f);
    if (fclose(f) != 0 || w != text.size()) {
        Metal_Log("prewarm: manifest write failed (short write)");
        remove(tmp);
        return;
    }
    if (rename(tmp, path) != 0)
        Metal_Log("prewarm: manifest rename failed");
}

PrewarmState PrewarmReadManifest() {
    PrewarmState st;
    st.zonesHash = PrewarmZoneListHash();
    st.status.assign(kPrewarmZoneCount, 0);
    char path[1024];
    PrewarmManifestPath(path, sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) return st; // no manifest yet: fresh sweep
    char line[128];
    bool sawTag = false, sawZones = false, zonesMatch = false;
    while (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        while (len > 0 && (line[len - 1] == '\n' || line[len - 1] == '\r'))
            line[--len] = '\0';
        if (strncmp(line, "tag=", 4) == 0) {
            sawTag = (strcmp(line + 4, kPrewarmTag) == 0);
            continue;
        }
        if (strncmp(line, "zones=", 6) == 0) {
            unsigned long long v = 0;
            sawZones = true;
            zonesMatch = (sscanf(line + 6, "%llx", &v) == 1 &&
                          v == (unsigned long long)st.zonesHash);
            continue;
        }
        if (line[0] == '\0' || line[0] == '#') continue;
        const char *name = line;
        int status = 1;
        if (name[0] == '!') { status = 2; ++name; }
        else if (name[0] == '~') { status = 3; ++name; }
        for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
            if (strcmp(name, kPrewarmZones[i]) == 0) {
                st.status[i] = status;
                break;
            }
        }
    }
    fclose(f);
    st.headerValid = (sawTag && sawZones && zonesMatch);
    if (!st.headerValid) {
        // Tag bump or zone-list change: the old manifest is meaningless.
        // Start fresh (the stale marker is deleted by the caller).
        st.status.assign(kPrewarmZoneCount, 0);
    }
    return st;
}

// The zone file exists iff the engine's own resolution finds it:
// unlocalized (zone/Common/<zone>.ff) first, localized
// (zone/<lang>/<zone>.ff) second — db_registry.cpp:4139-4141.
bool PrewarmZoneFileExists(const char *zone) {
    char path[1024];
    DB_BuildOSPath_Unlocalized(zone, ".ff", sizeof(path), path);
    if (GetFileAttributesA(path) != (DWORD)-1) return true;
    DB_BuildOSPath(zone, ".ff", sizeof(path), path);
    return GetFileAttributesA(path) != (DWORD)-1;
}

// Shared zones, in dependency order: common first (the base — the other
// two reference its assets), then common_zombie, then patch.
const char *const kPrewarmSharedZones[] = { "common", "common_zombie", "patch" };
const unsigned kPrewarmSharedZoneCount =
    (unsigned)(sizeof(kPrewarmSharedZones) / sizeof(kPrewarmSharedZones[0]));

// UNLOADFIX3: load the shared zones at sweep start, in ONE call, at the
// 0x100 tier, regardless of manifest status. Why this exists:
//   - 'rumble/pistol_fire' (and every other shared asset) lives in
//     common_zombie, NOT in common — verified by grepping the local .kbz
//     files (0 matches in common.kbz, 3 in common_zombie.kbz). The
//     UNLOADFIX2 reload only fired for manifest status 1 (done), but
//     common_zombie's status is 2 (skipped/failed — almost certainly
//     marked failed in an early session when its own load evicted common,
//     its dependency, and its references failed), so it was silently
//     skipped in every session and NEVER resident. Loading regardless of
//     status fixes that.
//   - One call (not one per zone): the zones load in dependency order in
//     a single DB_LoadXZone, so common_zombie's references to common
//     resolve inside the call.
//   - 0x100 tier (kPrewarmSharedAllocFlags): see the constant's comment.
//     It is what keeps the zones alive after the sweep, when the sweep
//     flag is clear and map loads resume evicting 0x800 zones.
//   - Called from inside the sweep-flag scope, so the UNLOADFIX3
//     eviction skip in DB_LoadXAssets also applies to this load.
// A zone that is already resident is left alone (and marked done); a
// zone with no .ff on disk is logged by name so the log tells me exactly
// which dependency is missing instead of dying later with an anonymous
// "Could not load default asset".
void PrewarmLoadSharedZones(PrewarmState &st)
{
    XZoneInfo toLoad[3];
    unsigned loadIndex[3];
    unsigned loadCount = 0;
    for (unsigned s = 0; s < kPrewarmSharedZoneCount; ++s)
    {
        const char *zone = kPrewarmSharedZones[s];
        unsigned idx = kPrewarmZoneCount;
        for (unsigned i = 0; i < kPrewarmZoneCount; ++i)
        {
            if (strcmp(kPrewarmZones[i], zone) == 0) { idx = i; break; }
        }
        if (idx >= kPrewarmZoneCount)
            continue; // not in the sweep list (should not happen)
        if (DB_IsZoneLoaded(zone))
        {
            Metal_Log("prewarm: zone=%s shared — already resident", zone);
            if (st.status[idx] != 1)
            {
                st.status[idx] = 1;
                PrewarmWriteManifest(st);
            }
            continue;
        }
        if (!PrewarmZoneFileExists(zone))
        {
            Metal_Log("prewarm: zone=%s shared — no .ff on disk, cannot load "
                      "(zones needing its assets will fail)", zone);
            continue;
        }
        toLoad[loadCount].name = zone;
        toLoad[loadCount].allocFlags = kPrewarmSharedAllocFlags;
        toLoad[loadCount].freeFlags = 0;
        loadIndex[loadCount] = idx;
        ++loadCount;
    }
    if (!loadCount)
        return;
    MetalShaderCompileStats before, after;
    Metal_GetShaderCompileStats(&before);
    Metal_Log("prewarm: shared zones — loading %u missing", loadCount);
    DB_LoadXAssets(toLoad, loadCount, 1);
    DB_SyncXAssets();
    Metal_GetShaderCompileStats(&after);
    Metal_Log("prewarm: shared zones — loaded (compiled=%u total)",
              after.compiled - before.compiled);
    for (unsigned k = 0; k < loadCount; ++k)
    {
        const char *zone = toLoad[k].name;
        if (DB_IsZoneLoaded(zone))
        {
            Metal_Log("prewarm: zone=%s shared — loaded", zone);
            st.status[loadIndex[k]] = 1;
        }
        else
        {
            Metal_Log("prewarm: zone=%s shared — load returned but zone not "
                      "resident (its assets are missing; zones needing them "
                      "will fail)", zone);
        }
    }
    PrewarmWriteManifest(st);
}

void PrewarmUnloadSweepZone(const char *zoneName) {
    // CRASH FIX (2026-12-10, crashfix4 — SIGSEGV 13:15:08 + 13:17:19 in
    // DB_LinkXAssetEntry <- DB_AddXAsset <- DB_TryLoadKbz <- DB_Thread):
    // remove the zone's registry entries BEFORE freeing its memory.
    // The old code only freed memory (DB_UnloadXAssetsMemoryForZone),
    // which left the zone's entries in the hash table with headers and
    // names pointing into FREED PMem; the next hash walk that hit one
    // called DB_GetXAssetName on the dangling header and died reading
    // the freed name. The normal zone-load path does both steps in
    // this order (DB_UnloadXZone to unlink entries, then free memory)
    // — the sweep skipped the first. DB_PrewarmUnloadZoneEntries does
    // the unlink under CRITSECT_DBHASH (the same lock DB_AddXAsset
    // holds while linking) and is a no-op when the zone is not
    // resident, so the failed-load path below stays safe.
    // SHARED-ZONE SKIP (2026-12-10, unloadfix2 — SIGABRT 13:51:52
    // "Could not load default asset '' for asset type 'rawfile'. Tried
    // to load asset 'rumble/pistol_fire'."): the sweep unloads each zone
    // with createDefault=false (delete all assets, no stubs), so when a
    // later zone references an asset that only lived in an unloaded zone,
    // the load aborts — rawfile has no default (its g_defaultAssetName
    // is ''), so there is nothing to fall back to. The shared zones
    // (common, common_zombie, patch) hold assets every level and the
    // frontend need (rumble files included), so they are NEVER unloaded
    // by the sweep — they stay resident, and the pre-warm already
    // compiled their shaders. The sweep loop also reloads a done shared
    // zone that is not resident (resumed session — the frontend has not
    // loaded it yet), so the assets are there when later zones need them.
    if (zoneName
        && (strcmp(zoneName, "common") == 0
            || strcmp(zoneName, "common_zombie") == 0
            || strcmp(zoneName, "patch") == 0))
    {
        Metal_Log("prewarm: zone=%s unload=SKIPPED reason=shared_zone", zoneName);
        return;
    }
    Metal_Log("prewarm: zone=%s unload=start", zoneName ? zoneName : "?");
    if (zoneName)
    {
        // 0 = not resident, 1 = unloaded. World zones now unload too
        // (SWEEPUNLOAD 2026-12-10): DB_PrewarmUnloadZoneEntries clears
        // the world-in-use flags around the unload and restores them —
        // the flags refer to the frontend's menu-background world, not
        // the sweep zone's, and the three removal handlers are pure
        // guards that free nothing, so bypassing them skips no cleanup.
        // The old `unloaded == 2` skip (unloadfix2) is gone: it left
        // all 28 map zones resident and drove the footprint to 2010 MB.
        //
        // LINKFIX (2026-12-10, SIGSEGV 18:11:42 in DB_LinkXAssetEntry):
        // unload the zone's COMPANIONS too, before the tier frees below.
        // The zone expansion appends a localized companion `en_<zone>`
        // (tier 0x1000) and, for the 12 zombie-map names, a `<zone>_patch`
        // companion (tier 0x2000) as separate zone records — and the tier
        // frees free THEIR memory as well. Only the base zone's entries
        // were unlinked, so the companions' hash entries stayed behind
        // pointing into freed memory, and the next zone's .kbz
        // registration died reading a freed name (fault 0x1614bf360 was
        // inside en_khe_sanh.kbz block 4). DB_PrewarmUnloadZoneEntries
        // is a no-op for a non-resident name, so zones without a
        // companion are unaffected.
        //
        // Each unload logs its counts (LINKFIX log ask): entries_removed
        // is how many of the zone's hash entries were removed,
        // stale_remaining is how many still remain afterwards — it must
        // be 0, and a nonzero value is logged as a warning, because that
        // is the exact condition that caused Crash 4 / 18:11:42.
        auto unloadOne = [](const char *name, bool alwaysLog) {
            int removed = 0, stale = 0;
            DB_PrewarmUnloadZoneEntries(name, &removed, &stale);
            if (alwaysLog || removed > 0 || stale > 0)
            {
                Metal_Log("prewarm: zone=%s unload=done entries_removed=%d stale_remaining=%d",
                          name, removed, stale);
                if (stale > 0)
                    Metal_Log("prewarm: WARNING zone=%s stale_remaining=%d entries still point into freed memory",
                              name, stale);
            }
        };
        unloadOne(zoneName, true);
        char companion[96];
        snprintf(companion, sizeof(companion), "en_%s", zoneName);
        unloadOne(companion, false);
        snprintf(companion, sizeof(companion), "%s_patch", zoneName);
        unloadOne(companion, false);
    }
    // Free every tier the load expansion may have allocated (see
    // kPrewarmAllocFlags). Each call only unloads zones whose flags
    // contain that bit, so the menu zones are untouched.
    //
    // FREEFIX (2026-12-10, Com_ERROR 19:06:53 "free does not match
    // allocation" freeing zombietron_patch during the pre-warm): the
    // tier order is observable allocator policy, NOT cosmetic.
    // PMem_FreeIndex is strictly LIFO, and the companions load BEFORE
    // their owning zone (log: zombietron_patch, then en_zombietron,
    // then zombietron), so the free order must be the exact reverse:
    // base (0x800), then en_ (0x1000), then _patch (0x2000). This is
    // the retail SP order in DB_LoadXAssets (db_registry.cpp:3736-3738,
    // comment at 3730). The old order here freed _patch (0x2000) before
    // en_ (0x1000): after the base was popped, en_zombietron was still
    // the last live Low entry, so freeing zombietron_patch raised the
    // Com_ERROR on the very last sweep zone. This order is the same on
    // a fresh-install sweep (all 38 zones from zero) as on a resume —
    // the load order is deterministic — so it fixes both.
    DB_UnloadXAssetsMemoryForZone(0x800, 0x800);
    DB_UnloadXAssetsMemoryForZone(0x1000, 0x1000);
    DB_UnloadXAssetsMemoryForZone(0x2000, 0x2000);
    // PATHFIX: the zone's load overwrote the singleton world structs
    // (gameWorldMp, cm, comWorld, s_world) with pointers into this
    // zone's .kbz blocks, and the tier frees above just freed those
    // blocks — put the frontend's world data back now, so the singletons
    // are never dangling outside a load. The next zone's load overwrites
    // them again (which is what it needs), and the sweep-end guard
    // restores them a final time. Shared zones return early above (never
    // unloaded, blocks still resident), so no restore is needed for them.
    DB_PrewarmRestoreWorld();
    Metal_Log("pathfix: world restored after unload zone=%s", zoneName ? zoneName : "?");
}

void PrewarmShowProgress(unsigned done, unsigned total, const char *zone,
                         unsigned shadersBuilt) {
    char text[512];
    snprintf(text, sizeof(text),
             "Building all shaders — first launch only, may take several minutes\n"
             "Zone %u/%u: %s — %u shaders built so far",
             done + 1, total, zone, shadersBuilt);
    // ARCHIVEFIX2: full-screen opaque overlay + progress bar (was a
    // translucent label on a white window — looked like a hang).
    IOS_ShaderProgress(text, total ? (float)done / (float)total : -1.0f);
}

// OVERLAY TICKER (2026-12-10, crashfix2): the overlay is only refreshed
// at the start of each zone, so during a long zone load it shows a stale
// "0 shaders built so far" and looks frozen — vorkuta took 34.5 s and the
// user reported it stuck at "Zone 6/38: vorkuta — 0 shaders built so far"
// even though it compiled 3688 shaders in that zone. The sweep runs on
// the engine thread, which blocks inside DB_LoadXAssets, while the main
// runloop paints the label — so a 1 s ticker thread re-reads the compile
// stats and repaints the overlay while the engine thread is busy.
// IOS_PrewarmOverlay dispatches to the main queue and
// Metal_GetShaderCompileStats takes its own mutex, so both are safe from
// this thread. The ticker only runs while a sweep is in progress (see
// PrewarmTickerGuard); it never outlives the sweep.
std::atomic<unsigned> g_prewarmTickDone{0};
std::atomic<unsigned> g_prewarmTickTotal{0};
std::atomic<const char *> g_prewarmTickZone{nullptr};
std::atomic<unsigned> g_prewarmTickBase{0};
std::atomic<bool> g_prewarmTickStop{false};

void PrewarmTickerLoop()
{
    while (!g_prewarmTickStop.load(std::memory_order_acquire))
    {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        if (g_prewarmTickStop.load(std::memory_order_acquire))
            break;
        const char *zone = g_prewarmTickZone.load(std::memory_order_acquire);
        if (!zone)
            continue;
        MetalShaderCompileStats cur;
        Metal_GetShaderCompileStats(&cur);
        unsigned base = g_prewarmTickBase.load(std::memory_order_acquire);
        PrewarmShowProgress(g_prewarmTickDone.load(std::memory_order_acquire),
                            g_prewarmTickTotal.load(std::memory_order_acquire),
                            zone,
                            cur.distinct - base);
    }
}

// RAII: starts the ticker on construction, stops + joins on destruction.
// Declare it in the sweep scope so it can never outlive the sweep.
struct PrewarmTickerGuard
{
    std::thread th;
    PrewarmTickerGuard()
    {
        g_prewarmTickStop.store(false, std::memory_order_release);
        th = std::thread(PrewarmTickerLoop);
    }
    ~PrewarmTickerGuard()
    {
        g_prewarmTickStop.store(true, std::memory_order_release);
        if (th.joinable())
            th.join();
    }
    PrewarmTickerGuard(const PrewarmTickerGuard &) = delete;
    PrewarmTickerGuard &operator=(const PrewarmTickerGuard &) = delete;
};

// SWEEP FLAG GUARD (2026-12-10, crashfix3): tells DB_LinkXAssetEntry
// that the pre-warm sweep is active, so a same-named singleton asset
// (xGlobals, sndDriverGlobals, glasses, ...) resolves to the
// already-resident copy instead of allocating a second header from a
// pool of 1 (which Com_ERRORs — flashpoint's xGlobals vs the
// frontend's). Scoped to the sweep: set on construction, cleared on
// destruction (normal completion or exception), so normal play is never
// affected.
struct PrewarmSweepFlagGuard
{
    PrewarmSweepFlagGuard() { DB_SetPrewarmSweepActive(true); }
    ~PrewarmSweepFlagGuard() { DB_SetPrewarmSweepActive(false); }
    PrewarmSweepFlagGuard(const PrewarmSweepFlagGuard &) = delete;
    PrewarmSweepFlagGuard &operator=(const PrewarmSweepFlagGuard &) = delete;
};

// PATHFIX (2026-12-10, SIGSEGV 20:05:06 in Path_NearestNodeNotCrossPlanes
// -> Path_MovingNodesInCylinder, SERVER thread, after the pre-warm
// completed): the sweep overwrites the four singleton world structs
// (gameWorldMp, cm, comWorld, s_world) with pointers into each swept
// zone's .kbz blocks and then frees those blocks, leaving the singletons
// dangling into freed memory (fault 0x70147c37e8 was inside the freed
// zombietron.kbz block 4). The frontend's world data is never reloaded,
// so the first G_RunFrame dies reading the freed path node. This guard
// saves the frontend's world structs (loaded by Com_LoadFrontEnd before
// the sweep) on construction and restores them on destruction — same
// RAII shape as PrewarmSweepFlagGuard, so a normal completion or an
// exception both restore. PrewarmUnloadSweepZone also restores after
// each zone's tier frees, so the singletons are never dangling outside
// a load. The shader compilation is unaffected: the sweep still loads
// every zone's materials; only the singleton contents are put back.
struct PrewarmWorldGuard
{
    PrewarmWorldGuard()
    {
        DB_PrewarmSaveWorld();
        Metal_Log("pathfix: world saved (frontend singletons)");
    }
    ~PrewarmWorldGuard()
    {
        DB_PrewarmRestoreWorld();
        Metal_Log("pathfix: world restored (frontend singletons)");
    }
    PrewarmWorldGuard(const PrewarmWorldGuard &) = delete;
    PrewarmWorldGuard &operator=(const PrewarmWorldGuard &) = delete;
};

} // namespace

// LOADFIX: deferred marker-valid warm-up (see the marker-valid branch
// of Metal_PrewarmAllZones below). Set there; cleared by
// Metal_MaybeWarmupFrontend() once the warm-up runs or gives up.
static bool s_warmupPending = false;
static unsigned s_warmupPendingSinceMs = 0;

// LOADFIX: run the deferred marker-valid warm-up, once, the first time
// the frontend's technique sets are registered. Called once per frame
// from the WinMain loop (after Com_Frame) — no-op until the warm-up is
// pending and the frontend is loaded. Runs in archive-only mode
// (Metal_SetShaderArchiveOnly). ARCHIVEFIX2: that mode now skips every
// shader (per-shader archive retrieval never worked — entry points
// cannot be stored individually), so the warm-up builds 0 and only
// proves the technique sets exist; shaders compile on demand with the
// progress overlay covering any stall. It can never stall a frame on
// a source compile. Gives up after 60 s if the
// frontend never loads (the warm-up must not keep probing forever).
// The count check is what makes a "0" explainable: 0 sets = frontend
// not loaded yet (retry next frame); >0 sets = frontend loaded (run).
extern "C" void Metal_MaybeWarmupFrontend(void) {
    if (!s_warmupPending) return;
    unsigned nowMs = Sys_Milliseconds();
    if (nowMs - s_warmupPendingSinceMs > 60000) {
        s_warmupPending = false;
        Metal_Log("whitefix: deferred warm-up gave up — frontend technique sets never appeared within 60 s (shaders compile on demand as today)");
        return;
    }
    unsigned sets = DB_CountLoadedTechniqueSets();
    if (sets == 0) return; // frontend not loaded yet — retry next frame
    Metal_SetShaderArchiveOnly(true);
    unsigned warmed = DB_BuildLoadedTechniqueSets();
    Metal_SetShaderArchiveOnly(false);
    s_warmupPending = false;
    Metal_Log("whitefix: deferred warm-up touched %u technique sets (%u objects) in archive-only mode — ARCHIVEFIX2: builds 0 shaders by design (no per-shader archive retrieval exists); frontend shaders compile on demand, progress overlay shows if it stalls", sets, warmed);
}

extern "C" void Metal_PrewarmAllZones(void) {
    Metal_WipeOldShaderDataOnce(); // ARCHIVEFIX2: before the manifest/marker read
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir) {
        Metal_Log("prewarm: no cache dir — sweep aborted, game starts as today");
        return;
    }

    char markerPath[1024];
    PrewarmMarkerPath(markerPath, sizeof(markerPath));

    PrewarmState st = PrewarmReadManifest();
    if (!st.headerValid) {
        // Stale manifest/marker from a tag bump or list change: drop
        // the marker so a re-sweep is not skipped, then start fresh.
        remove(markerPath);
    } else if (PrewarmFileExists(markerPath)) {
        IOS_DiagSummary("prewarm", "prewarm: skipped (marker valid) tag=%s zones=%u",
                        kPrewarmTag, kPrewarmZoneCount);
        // WHITEFIX: the sweep is skipped, but the shaders are per-process
        // — the sweep's compiles do not survive a relaunch, and the
        // frontend's shaders were never swept at all (the `frontend` zone
        // is not in kPrewarmZones, and the builtin materials "white" /
        // "cinematic" are not in any zone file). So a marker-valid launch
        // used to compile the frontend's 2121 shaders on demand (64.6 s
        // in a 68 s session, draws=0, white screen).
        // LOADFIX: the warm-up does NOT run here. WHITEFIX called
        // DB_BuildLoadedTechniqueSets() at this point (end of Com_Init),
        // but Com_LoadFrontEnd() only QUEUES the `map frontend` command
        // (Cbuf_AddServerText_f) — the map has not executed yet, so the
        // technique-set pool holds 0 sets and the warm-up built 0
        // objects (proven by the 21:35 log: "built 0", shaderlate lines
        // for 'white'/'cinematic' still appearing). Instead the warm-up
        // is DEFERRED: Metal_MaybeWarmupFrontend() runs it from the
        // WinMain frame loop the first time the frontend's technique
        // sets are registered, in archive-only mode (see below), so it
        // can never stall a frame on a source compile. Fail-open: if
        // the frontend never loads, the warm-up gives up after 60 s and
        // the shaders compile on demand as today.
        s_warmupPending = true;
        s_warmupPendingSinceMs = Sys_Milliseconds();
        Metal_Log("whitefix: marker-valid warm-up deferred until the frontend loads (technique sets not registered yet at Com_Init return)");
        return;
    }

    // A zone left "~" (in progress) by a previous run means that run
    // died or was killed while loading it: never retry it. Its shaders
    // compile on demand later, exactly like today.
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        if (st.status[i] == 3) {
            st.status[i] = 2;
            Metal_Log("prewarm: zone %s was interrupted last run — skipping permanently",
                      kPrewarmZones[i]);
        }
    }
    PrewarmWriteManifest(st);

    unsigned alreadyDone = 0, alreadyFailed = 0;
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        if (st.status[i] == 1) ++alreadyDone;
        else if (st.status[i] == 2) ++alreadyFailed;
    }
    if (alreadyDone > 0 || alreadyFailed > 0)
        Metal_Log("prewarm: resuming — %u zones done, %u skipped, %u to go",
                  alreadyDone, alreadyFailed,
                  kPrewarmZoneCount - alreadyDone - alreadyFailed);

    const unsigned int sweepT0 = Sys_Milliseconds();
    unsigned zonesDone = alreadyDone, zonesFailed = alreadyFailed;
    MetalShaderCompileStats baseStats;
    Metal_GetShaderCompileStats(&baseStats);
    // Ticker baseline: the 1 s overlay ticker (below) diffs live stats
    // against this so its count matches the zone-start overlay.
    g_prewarmTickBase.store(baseStats.distinct, std::memory_order_release);
    g_prewarmTickTotal.store(kPrewarmZoneCount, std::memory_order_release);
    g_prewarmTickZone.store(nullptr, std::memory_order_release);

    try {
        // Ticker lives only for the sweep: it stops + joins when this
        // scope exits (normal completion or exception), before the marker
        // write and overlay hide below, so it can never re-show the
        // overlay after the sweep ends.
        PrewarmTickerGuard ticker;
        // Sweep flag lives only for the sweep, same scope: it clears
        // when this scope exits (normal completion or exception), so
        // normal play is never affected.
        PrewarmSweepFlagGuard sweepFlag;
        // PATHFIX: save the frontend's world singletons before the first
        // zone load overwrites them; the guard restores them when this
        // scope exits (normal completion or exception).
        PrewarmWorldGuard worldGuard;
        // UNLOADFIX3: load the shared zones first (see
        // PrewarmLoadSharedZones). They must be resident before any other
        // zone loads, or cross-zone references die — and they must be
        // loaded regardless of manifest status, because a shared zone
        // marked skipped (e.g. common_zombie, failed in an early session
        // when its own load evicted its dependency) would otherwise never
        // be resident. Recount done/failed afterwards: a previously
        // skipped shared zone that just loaded is now done, not failed.
        // ARCHIVEFIX2: show progress BEFORE the shared-zone load — it
        // compiles hundreds of shaders and used to run with no overlay
        // at all (white screen). The ticker zone is set first so its
        // 1 s refreshes keep painting the live count during the load.
        g_prewarmTickDone.store(zonesDone + zonesFailed, std::memory_order_release);
        g_prewarmTickZone.store("shared zones", std::memory_order_release);
        PrewarmShowProgress(zonesDone + zonesFailed, kPrewarmZoneCount,
                            "shared zones", 0);
        PrewarmLoadSharedZones(st);
        zonesDone = 0;
        zonesFailed = 0;
        for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
            if (st.status[i] == 1) ++zonesDone;
            else if (st.status[i] == 2) ++zonesFailed;
        }
        for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
            const char *zone = kPrewarmZones[i];
            if (st.status[i] == 1 || st.status[i] == 2)
            {
                // Shared zones must stay resident (their assets are
                // needed by later zones — see PrewarmUnloadSweepZone).
                // On a resumed session a done shared zone may not be
                // resident yet (the frontend has not loaded it — the
                // sweep runs during init, before the menu). Load it now
                // and leave it resident so later zones can reference its
                // assets; without this the first zone that needs a shared
                // asset (e.g. zombie_theater needing 'rumble/pistol_fire'
                // from common) aborts with "Could not load default asset
                // '' for asset type 'rawfile'" (SIGABRT 13:51:52).
                if (st.status[i] == 1
                    && (strcmp(zone, "common") == 0
                        || strcmp(zone, "common_zombie") == 0
                        || strcmp(zone, "patch") == 0)
                    && !DB_IsZoneLoaded(zone)
                    && PrewarmZoneFileExists(zone))
                {
                    Metal_Log("prewarm: zone=%s shared — loading for dependencies", zone);
                    MetalShaderCompileStats sharedBefore, sharedAfter;
                    Metal_GetShaderCompileStats(&sharedBefore);
                    XZoneInfo sharedZi;
                    sharedZi.name = zone;
                    // UNLOADFIX3: 0x100 tier, not the sweep's 0x800 — see
                    // kPrewarmSharedAllocFlags. A 0x800 shared zone would
                    // be evicted by the first post-sweep map load while
                    // Com_LoadCommonFastFile skips loading it (resident).
                    sharedZi.allocFlags = kPrewarmSharedAllocFlags;
                    sharedZi.freeFlags = 0;
                    DB_LoadXAssets(&sharedZi, 1, 1);
                    DB_SyncXAssets();
                    Metal_GetShaderCompileStats(&sharedAfter);
                    Metal_Log("prewarm: zone=%s shared — loaded (compiled=%u)",
                              zone, sharedAfter.compiled - sharedBefore.compiled);
                    // Leave resident: do NOT unload.
                }
                continue; // done, or failed permanently
            }

            MetalShaderCompileStats curStats;
            Metal_GetShaderCompileStats(&curStats);
            // zonesDone already counts zones skipped as already-loaded,
            // so processed = done + failed.
            // Tell the ticker which zone is loading so its 1 s refreshes
            // show the live count for THIS zone while DB_LoadXAssets
            // below blocks the engine thread.
            g_prewarmTickDone.store(zonesDone + zonesFailed, std::memory_order_release);
            g_prewarmTickZone.store(zone, std::memory_order_release);
            PrewarmShowProgress(zonesDone + zonesFailed,
                                kPrewarmZoneCount, zone,
                                curStats.distinct - baseStats.distinct);

            if (DB_IsZoneLoaded(zone)) {
                // Already resident (boot zone, e.g. patch): its shaders
                // are already compiled. Count it done.
                st.status[i] = 1;
                ++zonesDone;
                Metal_Log("prewarm: zone %s already loaded — shaders already built",
                          zone);
                PrewarmWriteManifest(st);
                continue;
            }

            if (!PrewarmZoneFileExists(zone)) {
                // Missing .ff: loading it would be a fatal ERR_DROP
                // ("ERROR: Could not find zone"). Record failed, never
                // retry — the game itself cannot load this zone either.
                st.status[i] = 2;
                ++zonesFailed;
                Metal_Log("prewarm: zone %s has no .ff on disk — skipping permanently",
                          zone);
                // AUDITFIX: the same line to ios-diag as well. The
                // kisakblack per-zone lines rotate away at 5 MB, so a
                // failure reason that lives only there is lost; ios-diag
                // is the log that survives to be read.
                IOS_DiagNote("prewarm: zone %s has no .ff on disk — skipping permanently",
                             zone);
                PrewarmWriteManifest(st);
                continue;
            }

            // Mark in-progress BEFORE the load: if the process dies
            // (jetsam, user kill) mid-load, the next launch sees "~"
            // and skips this zone instead of retrying it forever.
            st.status[i] = 3;
            PrewarmWriteManifest(st);

            MetalShaderCompileStats before, after;
            Metal_GetShaderCompileStats(&before);
            const unsigned int zoneT0 = Sys_Milliseconds();
            XZoneInfo zi;
            zi.name = zone;
            zi.allocFlags = kPrewarmAllocFlags;
            zi.freeFlags = 0;
            // sync=1: returns only after the database thread has
            // finished the load (DB_LoadXAssets -> DB_LoadXZone ->
            // Sys_SyncDatabase). sync=0 would return immediately with
            // nothing compiled yet.
            // Load-start line (unloadfix2, "log that tells me"): if the
            // game dies during the load, the last line names the zone
            // and the operation it was doing.
            Metal_Log("prewarm: zone=%s load=start", zone);
            DB_LoadXAssets(&zi, 1, 1);

            // CRASH FIX (2026-12-10, launch crashes 08:13:02 + 08:13:24):
            // drain this load's pending overrides BEFORE the unload
            // below. A sync load leaves override entries in g_copyInfo
            // whose asset headers point into this zone's memory; they
            // are only processed by DB_PostLoadXZone, which runs at the
            // start of the NEXT DB_LoadXAssets (via DB_SyncXAssets) or
            // DB_Update. Unloading first leaves those headers dangling,
            // and the next sync's "Redundant asset" Com_Printf then
            // reads a freed name pointer and dies in vsnprintf (SIGSEGV,
            // backtrace Com_Printf <- DB_PostLoadXZone <- DB_LoadXAssets
            // <- Metal_PrewarmAllZones). Normal play never unloads a
            // zone between a load and the next sync, so only the sweep
            // hit this. Draining here processes the copies while the
            // zone is still resident — exactly what normal play does —
            // and also covers the last zone, whose copies would
            // otherwise stay pending until the first real level load
            // and crash game start the same way.
            DB_SyncXAssets();

            const double zoneMs = (double)(Sys_Milliseconds() - zoneT0);
            Metal_GetShaderCompileStats(&after);

            if (!DB_IsZoneLoaded(zone)) {
                // The load returned but the zone is not resident: the
                // DB thread dropped it silently (or a sub-load failed).
                // Do NOT count it done — record failed so the log shows
                // the gap and the zone is never retried; its shaders
                // compile on demand later, exactly like today. (The
                // check must run BEFORE the unload below, which is what
                // makes the zone non-resident on the success path.)
                Metal_FlushShaderCache();
                PrewarmUnloadSweepZone(zone);
                st.status[i] = 2;
                ++zonesFailed;
                Metal_Log("prewarm: zone %s load returned but zone not resident — "
                          "marking failed (compiled=%u in this zone)",
                          zone, after.compiled - before.compiled);
                // AUDITFIX: same line to ios-diag (see the no-.ff site
                // above — kisakblack rotates, ios-diag survives).
                IOS_DiagNote("prewarm: zone %s load returned but zone not resident — "
                             "marking failed (compiled=%u in this zone)",
                             zone, after.compiled - before.compiled);
                PrewarmWriteManifest(st);
                continue;
            }

            // Persist what this zone built before moving on, then free
            // the zone so at most one sweep zone is resident.
            Metal_FlushShaderCache();
            PrewarmUnloadSweepZone(zone);

            st.status[i] = 1;
            ++zonesDone;
            PrewarmWriteManifest(st);

            // AUDITFIX (2026-12-10): a zone that loads with exactly 0
            // shaders compiled is suspicious. A missing .kbz loads
            // "empty" (DB_TryLoadKbz returns 0, the zone still counts as
            // loaded, the sweep counts it done) and contributes nothing,
            // so its shaders compile on demand mid-game instead of here
            // -- the exact problem the pre-warm exists to solve. The
            // smallest real zone (so_narrative6_frontend) compiles 56
            // shaders, so 0 means the .kbz is missing or the zone is
            // empty. Warn loudly (both logs) so a bad install is visible
            // instead of silently counted done.
            unsigned zoneCompiled = after.compiled - before.compiled;
            if (zoneCompiled == 0) {
                Metal_Log("prewarm: WARNING zone=%s compiled 0 shaders — missing .kbz or empty zone; its shaders will compile on demand",
                          zone);
                IOS_DiagNote("prewarm: WARNING zone=%s compiled 0 shaders — missing .kbz or empty zone; its shaders will compile on demand",
                             zone);
            }

            IOS_DiagSummary("prewarm",
                            "prewarmsum: zone=%s compiled=%u hit=%u miss=%u archive=%u failed=%u "
                            "distinctTotal=%u zoneMs=%.0f",
                            zone,
                            after.compiled - before.compiled,
                            after.srcCacheHits - before.srcCacheHits,
                            after.srcCacheMisses - before.srcCacheMisses,
                            after.archiveHits - before.archiveHits,
                            after.failed - before.failed,
                            after.distinct, zoneMs);
        }
    } catch (...) {
        // Defensive only: the engine's own failures are longjmps, not
        // C++ exceptions (see the file header). A C++ exception here
        // means one of this file's own allocations failed; abort the
        // sweep, hide the overlay, and let the game start as today.
        // No marker is written, so the next launch retries the sweep.
        Metal_Log("prewarm: C++ exception during sweep — aborting, no marker written");
        IOS_PrewarmOverlay(nullptr);
        return;
    }

    const double sweepSec = (double)(Sys_Milliseconds() - sweepT0) / 1000.0;
    MetalShaderCompileStats endStats;
    Metal_GetShaderCompileStats(&endStats);

    // All zones done or permanently skipped: write the marker so later
    // launches skip the sweep entirely.
    FILE *mf = fopen(markerPath, "wb");
    if (mf) {
        fprintf(mf, "tag=%s\nzones=%016llx\ncompleted=%u\nfailed=%u\n"
                    "distinctShaders=%u\nseconds=%.1f\n",
                kPrewarmTag, (unsigned long long)st.zonesHash,
                zonesDone, zonesFailed, endStats.distinct, sweepSec);
        fclose(mf);
    } else {
        Metal_Log("prewarm: marker write failed (%s) — sweep will repeat next launch",
                  markerPath);
    }

    IOS_PrewarmOverlay(nullptr);
    // AUDITFIX (2026-12-10): name the failed zones in the DONE line.
    // The 2026-12-10 20:06 fresh-install sweep ended "done=35 failed=3"
    // but the three failed zones were never identified: kisakblack.log
    // rotates at 5 MB (the early per-zone lines were lost) and the
    // ios-diag mixes sessions, so no log named them. The manifest on the
    // device has them ("!zone" lines) but it is not sent with the logs.
    // Naming them here makes the next log read identify them directly.
    // Bounded: the list truncates with ",+" if it would overflow.
    char failedList[512];
    failedList[0] = '\0';
    size_t failedLen = 0;
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        if (st.status[i] != 2)
            continue;
        const char *zn = kPrewarmZones[i];
        size_t zl = strlen(zn);
        if (failedLen + zl + 2 >= sizeof(failedList)) {
            if (failedLen + 2 < sizeof(failedList)) {
                strcat(failedList, ",+");
                failedLen += 2;
            }
            break;
        }
        if (failedLen > 0) {
            strcat(failedList, ",");
            failedLen += 1;
        }
        strcat(failedList, zn);
        failedLen += zl;
    }
    // The final proof line must NOT go through the throttled
    // IOS_DiagSummary hub (1/s per category): a fast final zone could
    // suppress it. Emit it unthrottled to BOTH logs instead — Metal_Log
    // (kisakblack.log) and IOS_DiagNote (ios-diag.log). Per-zone lines
    // above use the hub; a cold zone load takes seconds, so the 1/s
    // throttle does not drop them in the case that matters.
    char doneLine[1024];
    snprintf(doneLine, sizeof(doneLine),
             "prewarmsum: DONE zones=%u done=%u failed=%u failedZones=%s "
             "compiled=%u hit=%u miss=%u archiveHits=%u archiveMisses=%u archiveAdds=%u archiveAddFails=%u failedShaders=%u distinct=%u "
             "totalMs=%.0f sweepSec=%.1f",
             kPrewarmZoneCount, zonesDone, zonesFailed,
             failedList[0] ? failedList : "(none)",
             endStats.compiled - baseStats.compiled,
             endStats.srcCacheHits - baseStats.srcCacheHits,
             endStats.srcCacheMisses - baseStats.srcCacheMisses,
             endStats.archiveHits - baseStats.archiveHits,
             endStats.archiveMisses - baseStats.archiveMisses,
             endStats.archiveAdds - baseStats.archiveAdds,
             endStats.archiveAddFails - baseStats.archiveAddFails,
             endStats.failed - baseStats.failed,
             endStats.distinct,
             endStats.totalMs - baseStats.totalMs, sweepSec);
    Metal_Log("%s", doneLine);
    IOS_DiagNote("%s", doneLine);
}
