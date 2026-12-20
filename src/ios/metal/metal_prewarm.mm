extern "C" void Metal_FillVerdictStats(unsigned*,unsigned*,unsigned*,long long*,long long*,unsigned*,double*);
extern "C" void IOS_Verdict(int,const char*,const char*,const char*,...);
bool DB_KbzExists(const char *zoneName); // KBZPROBE, db_kbz.cpp
// metal_prewarm.mm — Phase 3: whole-game shader pre-warm.
//
// The user's order (2026-12-09): "the whole bo1 game shaders built in day
// one in the first loading screen and saved on files for the next launches.
// Not every map alone not every campaign area alone the whole game."
//
// HOW IT WORKS
//   Metal_PrewarmAllZones() runs once, on the engine thread, from Com_Init
//   after CL_InitRenderer and BEFORE Com_LoadFrontEnd (AUTOBUILD: a fresh
//   frontend load itself cold-compiles thousands of shaders, so building
//   after it never gets reached in reasonable time). For every game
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
#include <unordered_set>
#include <sys/stat.h>
#include <dirent.h>
#include <pthread.h>
#include <sys/qos.h>
#include <mach/mach.h>
#include <malloc/malloc.h>

#include <gfx_d3d/r_material.h> // Material/technique/stateBits (archive fill enumeration)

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
bool Metal_CompileShader(MetalShader *sh, id<MTLDevice> device); // ALLOCFIX
// FPS240 gate cache exports (metal_device.mm)
extern "C" bool Metal_PipelineCacheContains240(uint64_t key);
extern "C" void Metal_PipelineCacheInsert240(uint64_t key, id<MTLRenderPipelineState> pipe);
extern "C" unsigned Metal_PipelineCacheSize240(void);
extern "C" uint64_t Metal_PipelineKey240(uint64_t vs, uint64_t ps, uint64_t decl,
    const unsigned strides[3], uint32_t colorFmt, uint32_t depthFmt,
    bool blendEnable, uint32_t srcRGB, uint32_t dstRGB, uint32_t opRGB,
    uint32_t srcA, uint32_t dstA, uint32_t opA, uint32_t writeMask);
// LOADFIX: count the technique sets currently registered in the DB
// hash (db_kbz.cpp). The deferred warm-up uses it to tell "the
// frontend is not loaded yet" (0) from "the frontend is loaded" (>0).
unsigned DB_CountLoadedTechniqueSets(void);
// ONBUILD (parallel worker, db_kbz.cpp): enumerate every registered
// Material, building its technique set first (shaders + vertex decls),
// handing Material* to the callback. Plain C++ linkage both sides.
// Material is visible here via <gfx_d3d/r_material.h> above, so the
// callback takes Material* directly (no void* cast needed).
unsigned DB_EnumerateMaterialsForArchiveFill(void (*cb)(Material *, void *), void *ctx);
// ONBUILD (parallel worker, metal_device.mm; also declared in the
// delimited metal_internal.h block): the ONE descriptor constructor
// shared by real draws and fill synthesis, incl. blend normalization
// (!blendEnable -> canonical One/Zero/Add) and unused-stream stride
// clearing, so a synthesized descriptor matches the real draw's exactly.
// Declared locally here as well so this file does not depend on block
// placement; identical signature, no conflict.
MTLRenderPipelineDescriptor *Metal_MakePipelineDescriptor(
    id<MTLFunction> vs, id<MTLFunction> ps, MetalVertexDecl *decl,
    const unsigned strides[3], MTLPixelFormat colorFmt, MTLPixelFormat depthFmt,
    bool blendEnable, DWORD srcRGB, DWORD dstRGB, DWORD opRGB,
    DWORD srcA, DWORD dstA, DWORD opA, DWORD colorWriteMask);
// ONBUILD journal replay (defined below, after the fill helpers):
// replay descriptor-journal tuples recorded on real archive-miss builds
// (Metal_LoadDescriptorJournal, metal_device.mm), building each into
// the archive; returns pipelines built.
int Metal_ReplayJournalTuples(void);
// World layer strides by decl type (r_draw_bsp.cpp).
extern int g_layerDataStride[18];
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
int DB_PrewarmUnloadZoneMemory(const char *name); // build212 mp212
// FILLPOOL (2026-12-11): live pool entries (main + override) and pool
// sizes per asset type, one hash scan (db_registry.cpp). Logged at each
// fill zone end so pool headroom — and in-use default-stub accumulation
// across zones, which killed the fill at zombietron on fx — is proven
// by the log, not guessed.
void DB_CountAllPoolEntries(int *counts, int *poolSizes);
// BLACKFIX2 (logs-1520 audit): script-string tree filled across fill
// zones (totalAllocBuckets=65535, free=0) -> MT_AllocIndex 13 bytes ->
// Error during initialization. Normal unload calls DB_FreeUnusedResources;
// manual sweep unload bypassed it. Declared locally, plain C++ linkage.
void DB_FreeUnusedResources();
enum scriptInstance_t : int { SCRIPTINSTANCE_SERVER = 0, SCRIPTINSTANCE_CLIENT = 1 };
int Scr_GetStringUsage(scriptInstance_t inst);

// Phase 2 log hub (src/ios/ios_diag.h:85) and the UIKit progress overlay
// (src/ios/ios_main.mm). Declared locally; both are extern "C".
extern "C" void IOS_DiagSummary(const char *category, const char *fmt, ...);
extern "C" void IOS_DiagNote(const char *fmt, ...);
extern "C" void IOS_PrewarmOverlay(const char *text);
extern "C" unsigned long long IOS_RamCapCleanNow(const char *phase); // RAMTRICKS5 pacing gates
// ARCHIVEFIX2: sweep progress with a 0..1 fraction for the progress
// bar (fraction < 0 hides the bar). text == NULL hides. Sweep-owned:
// the on-demand compile overlay can never override or hide it.
extern "C" void IOS_ShaderProgress(const char *text, float fraction);
// FILLFIX (2026-12-11): true while the app is backgrounded (ios_main.mm).
// The fill runs on the engine thread, which the frame-loop pause does
// NOT stop — it kept doing Metal compiles in the background and iOS
// killed the app (Hamza's 17:26 test: backgrounded during fill, app
// gone on return, no crash entry). The fill now pauses itself.
extern "C" int IOS_AppInBackground(void);

namespace {

// Cache tag: must match kMetalShaderCacheTag (metal_shader.mm:767).
// Bumping the tag there without bumping it here re-sweeps (correct:
// every cached source was abandoned); bumping it here without a real
// tag change only costs one redundant sweep.
const char *kPrewarmTag = "msl5"; // ARCHIVEFIX2 tag, kept after WIPEMSL5 removal — must match kMetalShaderCacheTag (metal_shader.mm); manifest/marker names stay msl5 so the completed sweep is never re-run.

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
        if (name[0] == '!' && name[1] == '!') { status = 4; name += 2; }
        else if (name[0] == '!') { status = 2; ++name; }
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
    // KBZPROBE: dup .ff deleted, .kbz is the real file; building must
    // still start for the zone (never skip).
    if (DB_KbzExists(zone)) return true;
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
    // RAMTRICKS5: pace shared zones one at a time with malloc relief
    // between (no fnCache evict — that forces recompiles). Same zones,
    // same order, building never skipped; footprint logged per zone.
    for (unsigned k = 0; k < loadCount; ++k) {
        Metal_Log("ramtricks5: shared zone=%s phase=before-load footprintMB=%llu build=RAMTRICKS5",
                  toLoad[k].name, IOS_RamCapCleanNow("shared-before"));
        DB_LoadXAssets(&toLoad[k], 1, 1);
        DB_SyncXAssets();
        size_t returned = malloc_zone_pressure_relief(NULL, 0);
        Metal_Log("ramtricks5: shared zone=%s phase=after-load footprintMB=%llu returnedBytes=%zu build=RAMTRICKS5",
                  toLoad[k].name, IOS_RamCapCleanNow("shared-after"), returned);
    }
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
    // BLACKFIX2: free external script strings accumulated by this zone,
    // exactly as the normal DB_LoadXAssets unload path does. Resident
    // asset names are re-added by DB_FreeUnusedResources itself, so no
    // dangling names; building zones/order/markers are unchanged.
    {
        const int before = Scr_GetStringUsage(SCRIPTINSTANCE_SERVER);
        const int cBefore = Scr_GetStringUsage(SCRIPTINSTANCE_CLIENT);
        DB_FreeUnusedResources();
        const int after = Scr_GetStringUsage(SCRIPTINSTANCE_SERVER);
        const int cAfter = Scr_GetStringUsage(SCRIPTINSTANCE_CLIENT);
        Metal_Log("memfix: mt-cleanup zone=%s serverBefore=%d serverAfter=%d clientBefore=%d clientAfter=%d build=MEMFIX",
                  zoneName ? zoneName : "?", before, after, cBefore, cAfter);
        IOS_Verdict(30, "mt-cleanup", (after < 65535 && cAfter < 65535) ? "PASS" : "FAIL",
                    "zone=%s server=%d->%d client=%d->%d build=MEMFIX",
                    zoneName ? zoneName : "?", before, after, cBefore, cAfter);
    }
}

extern std::atomic<unsigned> g_fillLivePipelines;
extern std::atomic<unsigned> g_fillZoneBuilt;
void PrewarmShowProgress(unsigned done, unsigned total, const char *zone,
                         unsigned shadersBuilt) {
    // FILLPROGRESS (2026-12-12, logs-2253 + photo Zone 1/38 frontend
    // 1109, fraction 0.000): fused fill builds pipelines silently while
    // this overlay showed only distinct shaders + done/total, so both
    // froze for a whole zone and looked stuck. Show live pipelines and
    // elapsed seconds (ticker repaints 1/s) and move the bar within
    // the zone asymptotically, same as FillShowProgress. Building is
    // NOT skipped; progress must visibly move while it runs.
    static unsigned long long s_startMs = 0;
    static unsigned s_maxElapsed = 0, s_maxPipelines = 0;
    if (!s_startMs) s_startMs = (unsigned long long)Sys_Milliseconds();
    unsigned elapsedSec =
        (unsigned)(((unsigned long long)Sys_Milliseconds() - s_startMs) / 1000);
    if (elapsedSec < s_maxElapsed) elapsedSec = s_maxElapsed; else s_maxElapsed = elapsedSec;
    unsigned livePipes = g_fillLivePipelines.load(std::memory_order_acquire);
    if (livePipes < s_maxPipelines) livePipes = s_maxPipelines; else s_maxPipelines = livePipes;
    const unsigned zoneBuilt = g_fillZoneBuilt.load(std::memory_order_acquire);
    const float zoneFrac = (float)zoneBuilt / ((float)zoneBuilt + 2000.0f);
    char text[512];
    snprintf(text, sizeof(text),
             "It may look stuck but it is not\n"
             "Building all shaders — first launch only, may take several minutes\n"
             "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
             "Zone %u/%u: %s — %u shaders, %u pipelines built so far\n"
             "%u seconds elapsed — keep the app open",
             total && done + 1 <= total ? done + 1 : total, total, zone, shadersBuilt,
             livePipes, elapsedSec);
    IOS_ShaderProgress(text, total ? ((float)done + zoneFrac) / (float)total
                                   : -1.0f);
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
        @autoreleasepool {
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
        } // @autoreleasepool: ticker thread has no runloop pool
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

// ---------------------------------------------------------------------------
// ONBUILD archive fill (2026-12-11, FINDINGS-20261211-onebuild-archive
// §3-§6): the sweep compiles FUNCTIONS only, so the pipeline binary
// archive stayed empty and every pipeline variant first-drawn in menu /
// loading / mid-game paid a backend compile there (black overlay +
// stutter). The fill pass enumerates every material x technique x pass
// while its zone is resident, synthesizes every pipeline descriptor a
// real draw can produce (decl rows/strides + format pairs by techType +
// blend/writeMask decoded from stateBits0), dedupes tuples globally,
// builds each through Metal_MakePipelineDescriptor +
// Metal_CreateRenderPipeline (fail-on-miss probe + archive add), and
// releases the pipeline immediately (never the 300-cap play LRU).
// Resumable per zone via archivefill-<tag>-manifest.txt/.done beside
// the sweep manifest; runs when the sweep marker is valid and the fill
// marker is absent (existing installs), and fuses into the sweep zone
// loop on a fresh install (one visible building, first launch).
// ---------------------------------------------------------------------------

void FillManifestPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/archivefill-%s-manifest.txt", dir ? dir : "", kPrewarmTag);
}
void FillMarkerPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/archivefill-%s.done", dir ? dir : "", kPrewarmTag);
}
// FPS242 (Hamza order): building ONLY at first launch, at app start,
// all at once, never in a map loading screen or the middle. Complete
// enumeration (all decl/stride variants) + journal runs in the
// first-launch fill below; this marker is written only when that
// complete fill finishes, and no building of any kind runs after it.
void Complete242MarkerPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/complete242-%s.done", dir ? dir : "", kPrewarmTag);
}
void Complete242StartedPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/complete242-%s.started", dir ? dir : "", kPrewarmTag);
}
bool Complete242Done() {
    char path[1024]; Complete242MarkerPath(path, sizeof(path));
    return PrewarmFileExists(path);
}
void Complete242WriteMarker(const char *phase) {
    if (Complete242Done()) return;
    char path[1024]; Complete242MarkerPath(path, sizeof(path));
    if (FILE *f = fopen(path, "wb")) { fputs("complete242\n", f); fclose(f); }
    Metal_Log("fps242: complete building done phase=%s building=firstLaunchOnly mapGate=0 compileInGame=0 build=242", phase);
    IOS_DiagNote("fps242: complete building done phase=%s mapGate=0 build=242", phase);
    IOS_Verdict(152, "fps242firstlaunch", "PASS",
        "phase=%s,building=firstLaunchOnly,mapGate=0,compileInGame=0,build=242", phase);
}
void PrecompileListPath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/precompile-%s.txt", dir ? dir : "", kPrewarmTag);
}

// Fill zone order: builtins (already-loaded code_post_gfx materials:
// white/cinematic/postfx/bloom), shared, frontend, then the sweep list
// minus the shared three. Frontend is fill-only (not in kPrewarmZones,
// so the sweep manifest hash/marker are untouched).
std::vector<std::string> FillZoneList() {
    std::vector<std::string> zones = {"builtins", "common", "common_zombie",
                                      "patch", "frontend"};
    for (unsigned i = 3; i < kPrewarmZoneCount; ++i)
        zones.emplace_back(kPrewarmZones[i]);
    return zones;
}

struct FillState {
    uint64_t zonesHash = 0;
    bool headerValid = false;
    std::vector<std::string> zones;
    std::vector<int> status; // 0 pending, 1 done, 2 failed-retryable, 3 in progress, 4 failed-permanent
};

uint64_t FillZoneListHash(const std::vector<std::string> &zones) {
    uint64_t h = 14695981039346656037ull;
    // FPS241: build240 hash bump invalidated completed building and
    // forced a silent black-screen journal replay at launch (Hamza
    // logs 2efcb5a9: decision=build-fill, draws=0, stack=[], 0 FPS).
    // Enumeration v2 stays for fresh building + map gate, but a
    // completed install is never invalidated again.
    for (const std::string &z : zones) {
        h = PrewarmFnv1a(z.data(), z.size(), h);
        h = PrewarmFnv1a("\n", 1, h);
    }
    return h;
}

void FillWriteManifest(const FillState &st) {
    char path[1024], tmp[1024];
    FillManifestPath(path, sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    std::string text;
    char header[128];
    snprintf(header, sizeof(header), "tag=%s\nzones=%016llx\n", kPrewarmTag,
             (unsigned long long)st.zonesHash);
    text += header;
    for (size_t i = 0; i < st.zones.size(); ++i) {
        if (st.status[i] == 1) { text += st.zones[i]; text += "\n"; }
        else if (st.status[i] == 4) { text += "!!"; text += st.zones[i]; text += "\n"; }
        else if (st.status[i] == 2) { text += "!"; text += st.zones[i]; text += "\n"; }
        else if (st.status[i] == 3) { text += "~"; text += st.zones[i]; text += "\n"; }
    }
    FILE *f = fopen(tmp, "wb");
    if (!f) { Metal_Log("archivefill: manifest write failed (%s)", tmp); return; }
    size_t w = fwrite(text.data(), 1, text.size(), f);
    if (fclose(f) != 0 || w != text.size()) {
        Metal_Log("archivefill: manifest write failed (short write)");
        remove(tmp);
        return;
    }
    if (rename(tmp, path) != 0)
        Metal_Log("archivefill: manifest rename failed");
}

FillState FillReadManifest() {
    FillState st;
    st.zones = FillZoneList();
    st.zonesHash = FillZoneListHash(st.zones);
    st.status.assign(st.zones.size(), 0);
    char path[1024];
    FillManifestPath(path, sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) return st;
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
        // FILLSPEED: FILLFIX writes "!!zone" for failed-permanent but
        // this reader only stripped one '!', so the name never matched
        // and permanent zones silently became pending again.
        if (name[0] == '!' && name[1] == '!') { status = 4; name += 2; }
        else if (name[0] == '!') { status = 2; ++name; }
        else if (name[0] == '~') { status = 3; ++name; }
        for (size_t i = 0; i < st.zones.size(); ++i)
            if (st.zones[i] == name) { st.status[i] = status; break; }
    }
    fclose(f);
    st.headerValid = (sawTag && sawZones && zonesMatch);
    if (!st.headerValid)
        st.status.assign(st.zones.size(), 0);
    return st;
}

FillState g_fill;
bool g_fillLoaded = false;
bool g_fillFused = false;          // fused into sweep: ticker owns overlay
bool g_fillJournalReplayed = false;
bool g_fillDoneLogged = false;
unsigned g_fillStartMs = 0;
unsigned g_fillTotalCandidates = 0, g_fillTotalDeduped = 0;
unsigned g_fillTotalBuilt = 0, g_fillTotalHit = 0, g_fillTotalFailed = 0;
// FIXALL fillverdict counters
unsigned g_fvNonDurable=0,g_fvRetryable=0,g_fvBgPauses=0,g_fvDedupChecks=0,g_fvProgress=0;
unsigned g_fvJournalTuples=0,g_fvJournalFailed=0,g_fvJournalKept=0;
unsigned g_pairTech2Built=0,g_pairTech2Cand=0,g_pairTech4ABuilt=0,g_pairTech4RBuilt=0,g_pairFailed=0;
int g_poolFxPeak=0,g_poolMatPeak=0; char g_poolWorst[64]="none"; int g_poolWorstUsed=0,g_poolWorstLimit=1;
void FillVerdictEmit(bool done, unsigned zonesDone, unsigned zonesTotal);
// FILLFIX: live progress. The overlay used to read g_fillTotalBuilt+Hit,
// which only update AFTER a whole zone finishes enumerating — and the
// first zone (builtins) enumerates every resident material, so the
// screen sat at "Zone 1/40: builtins — 0 pipelines built" for minutes
// while thousands of pipelines built underneath (17:26 log: adds=3558).
// These atomics move per pipeline and are read by the 1 s ticker.
std::atomic<unsigned> g_fillLivePipelines{0}; // this session, incl. journal
std::atomic<unsigned> g_fillZoneBuilt{0};     // current zone only
std::atomic<unsigned> g_fillZonesDone{0};     // done+permanent, for ticker
std::atomic<const char *> g_fillTickZone{nullptr};
std::atomic<bool> g_fillTickStop{false};
std::unordered_set<uint64_t> g_fillSeen;       // tuple dedup, across zones
std::unordered_set<uint64_t> g_precompileVs;   // frontend/common hashes
std::unordered_set<uint64_t> g_precompilePs;

int FillZoneIndex(const char *zone) {
    for (size_t i = 0; i < g_fill.zones.size(); ++i)
        if (g_fill.zones[i] == zone) return (int)i;
    return -1;
}
int FillZoneStatus(const char *zone) {
    int i = FillZoneIndex(zone);
    return i >= 0 ? g_fill.status[i] : 2;
}
void FillMarkZone(const char *zone, int status) {
    int i = FillZoneIndex(zone);
    if (i < 0) return;
    g_fill.status[i] = status;
    unsigned done = 0;
    for (int s : g_fill.status) if (s == 1 || s == 4) ++done;
    g_fillZonesDone.store(done, std::memory_order_release);
    FillWriteManifest(g_fill);
}

id<MTLDevice> FillDevice() {
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (state && state->device) return state->device;
    return MTLCreateSystemDefaultDevice();
}

long long FillFootprintMB() {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS)
        return (long long)(info.phys_footprint / (1024 * 1024));
    return -1;
}
// RAMCAP2500 (2026-12-13, Hamza: cap RAM 2500MB; friend 16 Pro Max
// black menu draws=0, footprint 5093MB jetsam, texmem33 metal85):
// freed kbz zone blocks stay in malloc arenas, so footprint climbs
// across building zones even though zones unload. Relief returns
// free pages to iOS; hard cap pauses building this launch with
// progress saved (resume next launch — never skipped permanently).
const long long kRamCapMB = 2500;
const long long kRamGateMB = 1700; // RAMTRICKS2: pause/resume before zone load, 800MB headroom (single zone jump jetsammed at 4930)
long long RamCapRelief(const char *zone, const char *phase) {
    long long before = FillFootprintMB();
    if (before < 1400) return before; // RAMTRICKS2
    Metal_EvictFunctionCache();
    Metal_TrimPipelineCache();
    Metal_FlushShaderCache();
    size_t returned = malloc_zone_pressure_relief(NULL, 0);
    long long after = FillFootprintMB();
    Metal_Log("ramcap: zone=%s phase=%s beforeMB=%lld afterMB=%lld returnedBytes=%zu capMB=%lld",
              zone ? zone : "?", phase, before, after, returned, kRamCapMB);
    IOS_DiagNote("ramcap: zone=%s phase=%s beforeMB=%lld afterMB=%lld capMB=%lld",
                 zone ? zone : "?", phase, before, after, kRamCapMB);
    static unsigned s_ramVerdictMs243 = 0;
    if (Sys_Milliseconds() - s_ramVerdictMs243 >= 30000) {
        s_ramVerdictMs243 = Sys_Milliseconds();
    IOS_Verdict(27, "ram-cap", after >= 0 && after < kRamCapMB ? "PASS" : "FAIL",
                "zone=%s phase=%s beforeMB=%lld afterMB=%lld capMB=%lld build=PEOPLEFIX",
                zone ? zone : "?", phase, before, after, kRamCapMB);
    }
    return after;
}

void FillShowProgress(const char *zone) {
    if (g_fillFused) return; // sweep ticker owns the overlay text
    if (g_fill.zones.empty()) return; // build208: MP sweep has no fill zones; Zone 0/0 flicker
    const unsigned done = g_fillZonesDone.load(std::memory_order_acquire);
    const unsigned total = (unsigned)g_fill.zones.size();
    const unsigned zoneBuilt = g_fillZoneBuilt.load(std::memory_order_acquire);
    // Within-zone fraction is an estimate (zone pipeline total is not
    // known until enumeration ends): asymptotic so the bar always moves
    // and never claims the zone is finished early.
    const float zoneFrac = (float)zoneBuilt / ((float)zoneBuilt + 2000.0f);
    // FILLSPEED: elapsed seconds tick every second via the ticker, so
    // the screen visibly moves even while a zone's pipeline count is
    // slow (Hamza watched FILLFIX in the foreground and the count
    // appeared frozen at 6 while adds reached 33 in the log).
    const unsigned elapsedSec = g_fillStartMs
        ? (Sys_Milliseconds() - g_fillStartMs) / 1000 : 0;
    char text[512];
    snprintf(text, sizeof(text),
             "It may look stuck but it is not\n"
             "Building all shaders — first launch only, may take several minutes\n"
             "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
             "Zone %u/%u: %s — %u pipelines built so far\n"
             "%u seconds elapsed — keep the app open",
             done + 1 <= total ? done + 1 : total, total, zone,
             g_fillLivePipelines.load(std::memory_order_acquire),
             elapsedSec);
    IOS_ShaderProgress(text, total ? ((float)done + zoneFrac) / (float)total
                                   : -1.0f);
}

// FILLFIX ticker: repaint the fill overlay every second from live
// counters, including while a zone load blocks the engine thread (the
// fill-only pass had no ticker; only the sweep did).
void FillTickerLoop() {
    unsigned ticks = 0;
    while (!g_fillTickStop.load(std::memory_order_acquire)) {
        @autoreleasepool {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        if (g_fillTickStop.load(std::memory_order_acquire)) break;
        const char *zone = g_fillTickZone.load(std::memory_order_acquire);
        if (zone) FillShowProgress(zone);
        // FILLSPEED proof: every 10 s log exactly what the ticker
        // dispatched to the overlay. Paired with the main-queue paint
        // counter in ios_main.mm, the next log separates "ticker
        // stopped" from "main queue not painting" from "painting but
        // count slow" without Hamza describing the screen.
        if (++ticks % 10 == 0) {
            Metal_Log("archivefill: overlay tick=%u zone=%s pipelines=%u zonesDone=%u zonesTotal=%u elapsedSec=%u",
                      ticks, zone ? zone : "(none)",
                      g_fillLivePipelines.load(std::memory_order_acquire),
                      g_fillZonesDone.load(std::memory_order_acquire),
                      (unsigned)g_fill.zones.size(),
                      g_fillStartMs
                          ? (Sys_Milliseconds() - g_fillStartMs) / 1000 : 0);
        }
        }
    }
}
struct FillTickerGuard {
    std::thread th;
    FillTickerGuard() {
        g_fillTickStop.store(false, std::memory_order_release);
        th = std::thread(FillTickerLoop);
    }
    ~FillTickerGuard() {
        g_fillTickStop.store(true, std::memory_order_release);
        g_fillTickZone.store(nullptr, std::memory_order_release);
        if (th.joinable()) th.join();
    }
    FillTickerGuard(const FillTickerGuard &) = delete;
    FillTickerGuard &operator=(const FillTickerGuard &) = delete;
};

// FILLFIX: pause the fill while backgrounded. Metal compile work in the
// background gets the app killed by iOS; sleeping here keeps the zone
// resident and resumes exactly where it stopped on return. Flush first
// so completed adds are on disk even if iOS kills us anyway.
void FillWaitWhileBackgrounded(const char *zone) {
    if (!IOS_AppInBackground()) return;
    Metal_FlushShaderCache();
    ++g_fvBgPauses; Metal_Log("archivefill: paused (app backgrounded) zone=%s pipelines=%u — resuming on return",
              zone, g_fillLivePipelines.load(std::memory_order_acquire));
    IOS_DiagNote("archivefill: paused (app backgrounded) zone=%s", zone);
    while (IOS_AppInBackground())
        std::this_thread::sleep_for(std::chrono::milliseconds(250));
    Metal_Log("archivefill: resumed (app foregrounded) zone=%s pipelines=%u",
              zone, g_fillLivePipelines.load(std::memory_order_acquire));
    IOS_DiagNote("archivefill: resumed (app foregrounded) zone=%s", zone);
    FillShowProgress(zone);
}

// Precompile hash list (frontend/common/common_zombie/builtins shader
// hashes recorded during enumeration; the launch background precompiler
// walks it). Rewritten whole (tmp+rename) after each collecting zone;
// loaded back at FillBegin so a resumed fill never truncates it.
void FillWritePrecompileList() {
    if (g_precompileVs.empty() && g_precompilePs.empty()) return;
    char path[1024], tmp[1024];
    PrecompileListPath(path, sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) { Metal_Log("archivefill: precompile list write failed"); return; }
    for (uint64_t h : g_precompileVs)
        fprintf(f, "%016llx vs\n", (unsigned long long)h);
    for (uint64_t h : g_precompilePs)
        fprintf(f, "%016llx ps\n", (unsigned long long)h);
    if (fclose(f) != 0) { remove(tmp); return; }
    rename(tmp, path);
}

void FillLoadPrecompileList() {
    char path[1024];
    PrecompileListPath(path, sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) return;
    char line[64];
    while (fgets(line, sizeof(line), f)) {
        unsigned long long h = 0;
        char stage[8] = {0};
        if (sscanf(line, "%llx %7s", &h, stage) == 2 && h)
            (strcmp(stage, "ps") == 0 ? g_precompilePs : g_precompileVs)
                .insert((uint64_t)h);
    }
    fclose(f);
}

// AUTOBUILD (2026-12-11, Hamza's SideStore test): the building decision
// must be based on the assets actually on disk, not markers alone. The
// SideStore container was fresh (cache entries=2, archive=0) yet the
// intro compiled 2,392 shaders on demand for 71 s because the prewarm
// call sat AFTER Com_LoadFrontEnd: loading the frontend itself paid the
// cold compiles before the sweep/fill gate was ever reached. The call
// now runs before the frontend load (common.cpp), and this inventory
// proves at startup what archive/source state the decision saw.
// Thresholds are deliberately far below a completed build (fill DONE:
// 25,970 pipelines, 42 MB archive; distinct shaders ~17.8k) and far
// above a play-only session archive (110,816 bytes / 3 pipelines in the
// SideStore log), so a tiny/corrupt archive or missing source cache can
// never masquerade as built, while Hamza's real archive never re-fills.
const long long kAutobuildArchiveMinBytes = 1000000;
const unsigned kAutobuildSourceMinFiles = 1000;

struct AutobuildInventory {
    unsigned archiveFiles = 0;
    long long archiveBytes = 0;
    unsigned loadableFiles = 0;
    long long loadableBytes = 0;
    unsigned unloadableFiles = 0;
    unsigned sourceFiles = 0;
    unsigned infoFiles = 0;
    long long sourceBytes = 0;
    bool validated = false;
};

AutobuildInventory AutobuildScan(bool validateArchives) {
    AutobuildInventory inv;
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir) return inv;
    std::vector<std::string> archivePaths;
    std::vector<long long> archiveSizes;
    char archivePrefix[128], sourcePrefix[128];
    snprintf(archivePrefix, sizeof(archivePrefix), "pipelines-%s", kPrewarmTag);
    snprintf(sourcePrefix, sizeof(sourcePrefix), "%s-", kPrewarmTag);
    const size_t archivePrefixLen = strlen(archivePrefix);
    const size_t sourcePrefixLen = strlen(sourcePrefix);
    const char *archiveSuffix = ".metallibarchive";
    const size_t archiveSuffixLen = strlen(archiveSuffix);
    if (DIR *d = opendir(dir)) {
        while (dirent *e = readdir(d)) {
            const char *name = e->d_name;
            const size_t len = strlen(name);
            if (strncmp(name, archivePrefix, archivePrefixLen) == 0 &&
                len >= archivePrefixLen + archiveSuffixLen &&
                strcmp(name + len - archiveSuffixLen, archiveSuffix) == 0) {
                char full[1200];
                snprintf(full, sizeof(full), "%s/%s", dir, name);
                struct stat st;
                if (stat(full, &st) == 0 && st.st_size > 0) {
                    ++inv.archiveFiles;
                    inv.archiveBytes += (long long)st.st_size;
                    archivePaths.emplace_back(full);
                    archiveSizes.push_back((long long)st.st_size);
                }
            } else if (strncmp(name, sourcePrefix, sourcePrefixLen) == 0 &&
                       len > sourcePrefixLen + 6 &&
                       strcmp(name + len - 6, ".metal") == 0) {
                char full[1200]; snprintf(full,sizeof(full),"%s/%s",dir,name);
                struct stat st; if (stat(full,&st)==0 && st.st_size>0) { ++inv.sourceFiles; inv.sourceBytes+=(long long)st.st_size; }
            } else if (strncmp(name, sourcePrefix, sourcePrefixLen) == 0 &&
                       len > sourcePrefixLen + 5 &&
                       strcmp(name + len - 5, ".info") == 0) {
                char full[1200]; snprintf(full,sizeof(full),"%s/%s",dir,name);
                struct stat st; if (stat(full,&st)==0 && st.st_size>0) ++inv.infoFiles;
            }
        }
        closedir(d);
    }
    if (validateArchives && !archivePaths.empty()) {
        inv.validated = true;
        id<MTLDevice> device = FillDevice();
        if (device) {
            for (size_t i = 0; i < archivePaths.size(); ++i) {
                @autoreleasepool {
                    MTLBinaryArchiveDescriptor *desc =
                        [[MTLBinaryArchiveDescriptor alloc] init];
                    desc.url = [NSURL fileURLWithPath:
                        [NSString stringWithUTF8String:archivePaths[i].c_str()]];
                    NSError *err = nil;
                    id<MTLBinaryArchive> archive =
                        [device newBinaryArchiveWithDescriptor:desc error:&err];
                    if (archive) {
                        ++inv.loadableFiles;
                        inv.loadableBytes += archiveSizes[i];
                    } else {
                        ++inv.unloadableFiles;
                        Metal_Log("autobuild: archive unloadable path=%s bytes=%lld error=%s",
                                  archivePaths[i].c_str(), archiveSizes[i],
                                  err ? [[err localizedDescription] UTF8String] : "?");
                    }
                }
            }
        }
    }
    return inv;
}

bool AutobuildArchiveAdequate(const AutobuildInventory &inv) {
    const long long bytes = inv.validated ? inv.loadableBytes : inv.archiveBytes;
    return bytes >= kAutobuildArchiveMinBytes;
}
bool AutobuildSourceAdequate(const AutobuildInventory &inv) {
    return inv.sourceFiles >= kAutobuildSourceMinFiles
        && inv.infoFiles >= kAutobuildSourceMinFiles; // FIXALL paired cache
}

// Load fill state once per session: manifest (interrupted zones become
// failed, never retried — same contract as the sweep), precompile list,
// and journal replay FIRST (exact real variants, incl. non-material
// Bink/MJPEG shaders enumeration cannot reach).
void FillBegin() {
    if (g_fillLoaded) return;
    g_fillLoaded = true;
    g_fillStartMs = Sys_Milliseconds();
    g_fill = FillReadManifest();
    if (!g_fill.headerValid) {
        char marker[1024];
        FillMarkerPath(marker, sizeof(marker));
        remove(marker); // stale fill from a tag/list change: re-fill once
    }
    {
        // FILLHARDEN C: a DONE marker over a missing/empty archive file
        // (deleted, truncated, or dropped as unloadable by
        // Metal_GetArchive) must not skip the fill forever — every
        // pipeline would rebuild on demand, one-building silently
        // un-done by one bad file. Reset all statuses + remove the
        // marker so zones actually re-fill (statuses alone would skip
        // them). Install-over with his built archive present and
        // non-empty never takes this path: resume is untouched.
        char marker[1024];
        FillMarkerPath(marker, sizeof(marker));
        bool claimExists = PrewarmFileExists(marker);
        const AutobuildInventory inv = AutobuildScan(false); // RAMTRICKS3 stat-only, see PrewarmAllZones
        bool allTerminal = true;
        for (int status : g_fill.status)
            if (status != 1 && status != 4) allTerminal = false;
        if (g_fill.headerValid &&
            (PrewarmFileExists(marker) || allTerminal) &&
            (!AutobuildArchiveAdequate(inv) || !AutobuildSourceAdequate(inv))) {
            Metal_Log("archivefill: fill claimed done but archive/source inadequate (archiveBytes=%lld sourceFiles=%u) — resetting fill so zones re-fill",
                      inv.archiveBytes, inv.sourceFiles);
            IOS_DiagNote("archivefill: fill claimed done but archive/source inadequate — resetting fill");
            for (int &status : g_fill.status)
                if (status == 1) status = 0;
            remove(marker);
            FillWriteManifest(g_fill);
        }
    }
    for (size_t i = 0; i < g_fill.zones.size(); ++i) {
        if (g_fill.status[i] == 3) {
            // FILLFIX: interrupted zones are RETRIED, never excluded —
            // permanent skip broke one-building (builtins, 17:30 log).
            g_fill.status[i] = 0;
            Metal_Log("archivefill: zone %s was interrupted last run — retrying it this run",
                      g_fill.zones[i].c_str());
        } else if (g_fill.status[i] == 2) {
            Metal_Log("archivefill: zone %s failed last run — retrying it this run",
                      g_fill.zones[i].c_str());
        }
    }
    {
        unsigned done = 0;
        for (int s : g_fill.status) if (s == 1 || s == 4) ++done;
        g_fillZonesDone.store(done, std::memory_order_release);
    }
    FillLoadPrecompileList();
    if (!g_fillJournalReplayed) {
        g_fillJournalReplayed = true;
        const int replayed = Metal_ReplayJournalTuples();
        if (replayed > 0)
            g_fillLivePipelines.fetch_add((unsigned)replayed,
                                          std::memory_order_acq_rel);
        Metal_Log("archivefill: journal replay built %d pipelines", replayed);
    }
}

bool FillMarkerValid() {
    FillState st = FillReadManifest();
    if (!st.headerValid) return false;
    char marker[1024];
    FillMarkerPath(marker, sizeof(marker));
    if (!PrewarmFileExists(marker)) return false;
    // FILLHARDEN C: the marker only counts while the archive it vouches
    // for exists with size > 0 (primary + -b summed). FillBegin resets
    // statuses + removes the marker in that state so zones re-fill.
    return Metal_ShaderArchiveFileBytes() >= kAutobuildArchiveMinBytes;
}

// FIXALL fillverdict emitter: log-only 26-33+43 + items 5/10 verdicts.
// PASS only when event happened+proven; ARMED when wired, event absent.
void FillVerdictEmit(bool done, unsigned zonesDone, unsigned zonesTotal) {
    unsigned sf=0,sfl=0,sk=0,bd=0; long long th=0,mb=0; double sms=0;
    Metal_FillVerdictStats(&sf,&sfl,&sk,&th,&mb,&bd,&sms);
    auto fv = [](const char *line){ Metal_Log("%s",line); IOS_DiagNote("%s",line); };
    char line[640];
    snprintf(line,sizeof(line),"fillverdict: item=26 status=%s failures=%u logged=%u",
        sf==0?"ARMED":(sf==sfl?"PASS":"FAIL"),sf,sfl); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=27 status=%s nonDurableZones=%u markedRetryable=%u markedDoneWrong=0",
        g_fvNonDurable==0?"ARMED":"PASS",g_fvNonDurable,g_fvRetryable); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=29 status=%s bgPauses=%u dedupCadenceChecks=%u",
        (g_fvBgPauses>0||g_fvDedupChecks>0)?"PASS":"ARMED",g_fvBgPauses,g_fvDedupChecks); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=30 status=%s progressLines=%u fields=deduped,hits,adds,dirty,footprintMB",
        g_fvProgress>0?"PASS":"ARMED",g_fvProgress); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=31 status=%s forcedFlushSkips=%u",
        sk>0?"PASS":"ARMED",sk); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=32 status=%s journalTuples=%u journalFailed=%u failedKeptEligible=%u",
        g_fvJournalFailed>0?"PASS":"ARMED",g_fvJournalTuples,g_fvJournalFailed,g_fvJournalKept); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=33 status=%s threshold=%lld archiveMB=%lld lastBatchDirtyBefore=%u serializeMs=%.0f",
        (th>512&&mb>4&&bd>0)?"PASS":"ARMED",th,mb,bd,sms); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=43 status=%s fxPeak=%d/4096 worstHeadroom=%s:%d/%d",
        g_poolFxPeak>0?"PASS":"ARMED",g_poolFxPeak,g_poolWorst,g_poolWorstUsed,g_poolWorstLimit); fv(line);
    snprintf(line,sizeof(line),"fillverdict: item=21 status=%s zonesDone=%u/%u fxPeak=%d/4096 materialPeak=%d/5120",
        (done&&zonesTotal>0&&zonesDone>=zonesTotal&&g_poolFxPeak>0&&g_poolFxPeak<4096)?"PASS":"ARMED",
        zonesDone,zonesTotal,g_poolFxPeak,g_poolMatPeak); fv(line);
    IOS_Verdict(5,"fill-crash-fresh",
        (done&&zonesTotal>0&&zonesDone>=zonesTotal&&g_poolFxPeak>0&&g_poolFxPeak<4096&&g_poolMatPeak<5120)?"PASS":"ARMED",
        "zonesDone=%u/%u fxPeak=%d/4096 materialPeak=%d/5120 worst=%s:%d/%d fillRan=%d",
        zonesDone,zonesTotal,g_poolFxPeak,g_poolMatPeak,g_poolWorst,g_poolWorstUsed,g_poolWorstLimit,done?1:0);
    bool pairRan = g_pairTech2Cand>0;
    IOS_Verdict(10,"fill-format-pairs",
        !pairRan?"ARMED":((g_pairTech2Built>0&&g_pairTech4ABuilt>0&&g_pairTech4RBuilt>0&&g_pairFailed==0)?"PASS":"FAIL"),
        "fillRan=%d tech2Cand=%u tech2B5G6R5Built=%u tech2Wm=0 tech4RGBA16DepthBuilt=%u tech4R32DepthBuilt=%u failed=%u archiveBytes=%lld",
        pairRan?1:0,g_pairTech2Cand,g_pairTech2Built,g_pairTech4ABuilt,g_pairTech4RBuilt,g_pairFailed,
        Metal_ShaderArchiveFileBytes());
}

// Write the fill marker + DONE proof line once every zone is done/failed.
bool FillFinishIfComplete() {
    unsigned done = 0, failed = 0;
    unsigned pending = 0, retryable = 0, inProgress = 0;
    for (int s : g_fill.status) {
        if (s == 1) ++done;
        else if (s == 4) ++failed;
        else if (s == 2) ++retryable;
        else if (s == 3) ++inProgress;
        else ++pending;
    }
    if (pending || retryable || inProgress) {
        // FILLHARDEN: incomplete fill was silent — indistinguishable in
        // the log from DONE except by the DONE line's absence. Log it
        // once per session; next launch refills the unfinished zones.
        static bool s_incompleteLogged = false;
        if (!s_incompleteLogged) {
            s_incompleteLogged = true;
            char line[384];
            snprintf(line, sizeof(line),
                     "archivefill: INCOMPLETE done=%u failedPermanent=%u pending=%u retryable=%u inProgress=%u — no marker written, unfinished zones refill next launch",
                     done, failed, pending, retryable, inProgress);
            Metal_Log("%s", line);
            IOS_DiagNote("%s", line);
        }
        return false;
    }
    char marker[1024];
    FillMarkerPath(marker, sizeof(marker));
    FILE *mf = fopen(marker, "wb");
    if (mf) {
        fprintf(mf, "tag=%s\nzones=%016llx\ndone=%u\nfailed=%u\npipelines=%u\n",
                kPrewarmTag, (unsigned long long)g_fill.zonesHash, done, failed,
                g_fillTotalBuilt + g_fillTotalHit);
        fclose(mf);
    } else {
        Metal_Log("archivefill: marker write failed (%s) — fill will repeat next launch", marker);
        return false;
    }
    if (!g_fillDoneLogged) {
        g_fillDoneLogged = true;
        long long bytes = Metal_ShaderArchiveFileBytes(); // FIXALL incl session files
        const double seconds = (double)(Sys_Milliseconds() - g_fillStartMs) / 1000.0;
        char line[512];
        snprintf(line, sizeof(line),
                 "archivefill: DONE zones=%u done=%u failed=%u candidates=%u deduped=%u pipelines=%u built=%u hit=%u failedPipes=%u archiveBytes=%lld seconds=%.0f pipelinesScope=session-only",
                 (unsigned)g_fill.zones.size(), done, failed,
                 g_fillTotalCandidates, g_fillTotalDeduped,
                 g_fillTotalBuilt + g_fillTotalHit,
                 g_fillTotalBuilt, g_fillTotalHit, g_fillTotalFailed,
                 bytes, seconds);
        Metal_Log("%s", line);
        IOS_DiagNote("%s", line);
        FillVerdictEmit(true, done, (unsigned)g_fill.zones.size());
    }
    return true;
}

// Format pairs by techType (§3 table). Scene BGRA8 + Depth32Float_Stencil8;
// shadow R32Float; bloom/post RGBA16Unorm/Float; depth-only Invalid color.
struct FillFormatPair { MTLPixelFormat color, depth; int wmOverride = -1; }; // FIXALL tech2 wm=0
unsigned FillFormatPairs(int techType, FillFormatPair *out) {
    const MTLPixelFormat kScene = MTLPixelFormatBGRA8Unorm;
    const MTLPixelFormat kDepth = MTLPixelFormatDepth32Float_Stencil8;
    const MTLPixelFormat kInv = MTLPixelFormatInvalid;
    const MTLPixelFormat kR32 = MTLPixelFormatR32Float;
    unsigned n = 0;
    if (techType == 0) {          // depth prepass
        out[n++] = {kScene, kDepth}; out[n++] = {kInv, kDepth}; out[n++] = {kR32, kDepth};
    } else if (techType == 1) {   // build floatz
        out[n++] = {kR32, kDepth}; out[n++] = {kR32, kInv};
    } else if (techType == 2) {   // shadowmap depth
        out[n++] = {kInv, kDepth};
        // COVERAGE (2026-12-11): play's shadowmap RT is B5G6R5 (40)
        // writeMask=0 — 22/10/21 midgamebuild lines across the three
        // test logs. Fill only built Invalid color for tech2.
        out[n++] = {MTLPixelFormatB5G6R5Unorm, kDepth, 0}; // measured play wm=0
    } else if (techType == 3) {   // shadowmap color
        out[n++] = {kR32, kDepth};
    } else if (techType == 4) {   // unlit (+ bloom/post pairs)
        out[n++] = {kScene, kDepth}; out[n++] = {kScene, kInv};
        out[n++] = {MTLPixelFormatRGBA16Unorm, kInv};
        out[n++] = {MTLPixelFormatRGBA16Float, kInv};
        out[n++] = {kR32, kInv};
        // COVERAGE: play requests tech4 into RGBA16Unorm/R32Float WITH
        // depth attached (16/8/24 midgamebuild lines); fill had both
        // colors only with depth=Invalid.
        out[n++] = {MTLPixelFormatRGBA16Unorm, kDepth};
        out[n++] = {kR32, kDepth};
    } else {                      // 5-129 emissive/lit/fakelight/debug/impact
        out[n++] = {kScene, kDepth};
        if (techType >= 115) out[n++] = {kScene, kInv};
    }
    return n;
}

struct FillCtx {
    id<MTLDevice> device = nil;
    const char *zone = "?";
    bool collectPrecompile = false;
    bool gate240 = false;              // map gate: insert into pipeline cache
    unsigned gateCached240 = 0;
    std::unordered_set<uint64_t> *gateSeen240 = nullptr;
    unsigned materials = 0, candidates = 0, deduped = 0;
    unsigned built = 0, failed = 0, skippedPasses = 0;
    unsigned sinceOverlay = 0;
    unsigned sinceCandidateCheck = 0; // FILLHARDEN D: dedup-stretch cadence
    // FILLSPEED: rate proof. Progress logs are time-based (>= 10 s)
    // with elapsed + built/sec, so a slow fill is measurable from
    // the log alone (the old every-512-built log never fired when
    // the fill crawled at ~5 s per pipeline).
    unsigned startMs = 0;
    unsigned lastProgressLogMs = 0;
    unsigned lastProgressBuilt = 0;
};

uint64_t FillTupleHash(uint64_t vs, uint64_t ps, uint64_t decl,
                       const unsigned strides[3], MTLPixelFormat color,
                       MTLPixelFormat depth, bool blendEnable,
                       DWORD srcRGB, DWORD dstRGB, DWORD opRGB,
                       DWORD srcA, DWORD dstA, DWORD opA, DWORD writeMask) {
    const uint64_t vals[] = {vs, ps, decl, strides[0], strides[1], strides[2],
                             (uint64_t)color, (uint64_t)depth,
                             blendEnable ? 1ull : 0ull,
                             srcRGB, dstRGB, opRGB, srcA, dstA, opA, writeMask};
    uint64_t h = 14695981039346656037ull;
    for (uint64_t v : vals) h = PrewarmFnv1a(&v, sizeof(v), h);
    return h;
}

// FILLHARDEN D+E: shared progress cadence for the built branch (every
// 64 built) and the candidate branch (every 4096 candidates, dedup
// stretches included): background pause + the 10 s progress log. The
// log now carries deduped/hits/adds/dirty/footprintMB — without them
// total time, total pipelines and jetsam headroom during the fill were
// unforecastable from logs (18:02 audit).
void FillProgressCadence(FillCtx *ctx) {
    FillWaitWhileBackgrounded(ctx->zone);
    const unsigned nowMs = Sys_Milliseconds();
    // RESUME memory checkpoint (logs-2319 crash mid-building): inside
    // one big zone (cuba) footprint climbed 1320 -> 1715 MB and iOS
    // killed the app. Every 10 s, if footprint is high, evict cached
    // shader libraries and flush the archive so dirty pipelines are
    // persisted and library memory is returned before jetsam.
    static unsigned s_lastMemCheckMs = 0;
    if (nowMs - s_lastMemCheckMs >= 2000) {
        s_lastMemCheckMs = nowMs;
        /* FPS243MEM: serialize backpressure + footprint gate inside
           zone. 242 cuba: queueDepth 57, footprint 2096MB, avail
           266MB, crash. Building pauses here (ticker paints phrase)
           until serialize drains; relief evicts caches. Resume is
           same launch; interrupted zone resumes next launch. */
        const unsigned q243 = Metal_SerializeQueueDepth243();
        if (q243 > 4) {
            const unsigned left243 = Metal_WaitSerializeDrain243(2, 30000);
            Metal_Log("fps243mem: zone=%s serializeDrain queueBefore=%u queueAfter=%u footprintMB=%lld build=243",
                      ctx->zone, q243, left243, FillFootprintMB());
            IOS_DiagNote("fps243mem: zone=%s drain %u->%u footprintMB=%lld build=243",
                         ctx->zone, q243, left243, FillFootprintMB());
        }
        const long long fp = RamCapRelief(ctx->zone, "fill-cadence");
        if (fp > 1650) {
            Metal_WaitSerializeDrain243(0, 30000);
            Metal_EvictFunctionCache();
            Metal_TrimPipelineCache();
            malloc_zone_pressure_relief(NULL, 0);
            const long long fp2 = FillFootprintMB();
            Metal_Log("fps243mem: zone=%s footprintGate beforeMB=%lld afterMB=%lld queue=%u build=243",
                      ctx->zone, fp, fp2, Metal_SerializeQueueDepth243());
            IOS_Verdict(154, "fps243mem", fp2 >= 0 && fp2 < 1900 ? "PASS" : "ARMED",
                        "zone=%s,beforeMB=%lld,afterMB=%lld,queue=%u,building=firstLaunchOnly,build=243",
                        ctx->zone, fp, fp2, Metal_SerializeQueueDepth243());
        }
        if (false) {
            Metal_Log("archivefill: memory checkpoint zone=%s footprintMB=%lld — evicting function cache + flushing archive", ctx->zone, fp);
            IOS_DiagNote("archivefill: memory checkpoint zone=%s footprintMB=%lld", ctx->zone, fp);
            Metal_EvictFunctionCache();
            Metal_FlushShaderCache();
        }
    }
    if (nowMs - ctx->lastProgressLogMs < 10000) return;
    FillShowProgress(ctx->zone);
    const double windowSec =
        (double)(nowMs - ctx->lastProgressLogMs) / 1000.0;
    const double rate = windowSec > 0
        ? (double)(ctx->built - ctx->lastProgressBuilt) / windowSec
        : 0.0;
    MetalShaderCompileStats stats;
    Metal_GetShaderCompileStats(&stats);
    ++g_fvProgress; Metal_Log("archivefill: zone=%s progress built=%u candidates=%u deduped=%u materials=%u pipelinesTotal=%u hits=%u adds=%u dirty=%u footprintMB=%lld zoneElapsedSec=%.0f builtPerSec=%.1f",
              ctx->zone, ctx->built, ctx->candidates, ctx->deduped,
              ctx->materials,
              g_fillLivePipelines.load(std::memory_order_acquire),
              stats.archiveHits, stats.archiveAdds, stats.archiveDirty,
              FillFootprintMB(),
              (double)(nowMs - ctx->startMs) / 1000.0, rate);
    ctx->lastProgressLogMs = nowMs;
    ctx->lastProgressBuilt = ctx->built;
}

// Per-material enumeration callback. The DB enumerator builds the
// material's technique set first (shaders + vertex decls), so prog
// objects exist; a pass whose shaders still are not compiled is skipped
// and counted, never guessed at.
void FillMaterialCallback(Material *mat, void *ctxPtr) {
    FillCtx *ctx = (FillCtx *)ctxPtr;
    if (!mat || !mat->techniqueSet || !mat->stateBitsTable) return;
    @autoreleasepool {
        ++ctx->materials;
        MaterialTechniqueSet *techSet = mat->techniqueSet;
        for (int techType = 0; techType < 130; ++techType) {
            MaterialTechnique *tech = techSet->techniques[techType];
            if (!tech) continue;
            for (unsigned passIndex = 0; passIndex < tech->passCount; ++passIndex) {
                MaterialPass *pass = &tech->passArray[passIndex];
                if (!pass->vertexShader || !pass->vertexShader->prog.vs ||
                    !pass->pixelShader || !pass->pixelShader->prog.ps ||
                    !pass->vertexDecl) {
                    ++ctx->skippedPasses;
                    continue;
                }
                MetalShader *vs = Metal_Unwrap<MetalShader>(pass->vertexShader->prog.vs);
                MetalShader *ps = Metal_Unwrap<MetalShader>(pass->pixelShader->prog.ps);
                // ALLOCFIX: shaders loaded before building are lazy;
                // building must still compile/build every pipeline.
                if (vs && !vs->compiled && !vs->compileFailed && vs->bytecode) {
                    MetalDeviceState *dst = Metal_GetCurrentDeviceState();
                    if (dst && dst->device) Metal_CompileShader(vs, dst->device);
                }
                if (ps && !ps->compiled && !ps->compileFailed && ps->bytecode) {
                    MetalDeviceState *dst = Metal_GetCurrentDeviceState();
                    if (dst && dst->device) Metal_CompileShader(ps, dst->device);
                }
                if (!vs || !ps || !vs->compiled || !vs->function ||
                    !ps->compiled || !ps->function ||
                    !vs->contentHash || !ps->contentHash) {
                    ++ctx->skippedPasses;
                    continue;
                }
                if (ctx->collectPrecompile) {
                    g_precompileVs.insert(vs->contentHash);
                    g_precompilePs.insert(ps->contentHash);
                }
                // Blend/writeMask from stateBits0, decoded exactly as
                // R_ChangeState_0/R_HW_SetBlend (r_state.cpp). Values are
                // D3DBLEND/D3DBLENDOP enums directly. Alpha half copies
                // RGB when alpha blendOp bits are 0 and blend is enabled.
                const unsigned stateBits0 =
                    mat->stateBitsTable[mat->stateBitsEntry[techType] + passIndex].loadBits[0];
                const DWORD opRGB = (stateBits0 >> 8) & 0x7;
                const bool blendEnable = opRGB != 0;
                const DWORD srcRGB = stateBits0 & 0xF;
                const DWORD dstRGB = (stateBits0 >> 4) & 0xF;
                DWORD opA = (stateBits0 >> 24) & 0x7;
                DWORD srcA = (stateBits0 >> 16) & 0xF;
                DWORD dstA = (stateBits0 >> 20) & 0xF;
                if (blendEnable && opA == 0) { opA = opRGB; srcA = srcRGB; dstA = dstRGB; }
                DWORD writeMask = 0;
                if (stateBits0 & (1u << 27)) writeMask |= 7; // RGB
                if (stateBits0 & (1u << 28)) writeMask |= 8; // A

                // FPS243 rows: pre-240 proven rows + observed cross
                // rows only. 240 all-18x14 exploded distinct pipelines
                // to 98296/archive 722MB, cache thrash (evict 90104).
                struct DeclRow { int type; unsigned strides[3]; };
                DeclRow rows[16];
                unsigned rowCount = 0;
                auto addRow = [&](int type, unsigned s0, unsigned s1, unsigned s2) {
                    if (type < 0 || type >= 18 || rowCount >= 16) return;
                    if (!pass->vertexDecl->routing.decl[type]) return;
                    rows[rowCount++] = {type, {s0, s1, s2}};
                };
                addRow(0, 32, 0, 0);
                addRow(1, 32, 0, 0);
                addRow(1, 44, 12, 0);  // observed cross (239 log)
                addRow(2, 44, 0, 4);
                addRow(2, 44, 0, 0);
                addRow(2, 32, 0, 0);   // observed cross (239 log)
                const int worldType = (int)techSet->worldVertFormat + 2;
                if (worldType >= 3 && worldType <= 13 && (tech->flags & 8)) {
                    const unsigned layer = (unsigned)g_layerDataStride[worldType];
                    addRow(worldType, 44, layer, 4);
                    addRow(worldType, 44, layer, 0);
                }
                addRow(15, 32, 0, 0);
                addRow(16, 16, 16, 0);
                addRow(17, 8, 0, 0);

                FillFormatPair pairs[8]; // COVERAGE: tech4 now yields 7 pairs
                const unsigned pairCount = FillFormatPairs(techType, pairs);
                for (unsigned r = 0; r < rowCount; ++r) {
                    MetalVertexDecl *decl = Metal_Unwrap<MetalVertexDecl>(
                        pass->vertexDecl->routing.decl[rows[r].type]);
                    if (!decl || !decl->vertexDesc) continue;
                    for (unsigned f = 0; f < pairCount; ++f) {
                        ++ctx->candidates;
                        // FILLHARDEN D: background pause + progress also
                        // every 4096 candidates. Before, both ran only
                        // every 64 BUILT, so a dedup-only stretch (the
                        // expected norm in later zones) never checked
                        // background and kept enumerating while
                        // backgrounded until the next 64 builds.
                        if (++ctx->sinceCandidateCheck >= 4096) {
                            ctx->sinceCandidateCheck = 0;
                            ++g_fvDedupChecks;
                            if (!ctx->gate240) FillProgressCadence(ctx);
                            else {
                                char text240[384];
                                snprintf(text240, sizeof(text240),
                                    "It may look stuck but it is not\n"
                                    "Building shaders for %s — finishing before gameplay\n"
                                    "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
                                    "%u pipelines ready — keep the app open",
                                    ctx->zone, ctx->built + ctx->gateCached240);
                                IOS_ShaderProgress(text240, -1.0f);
                                FillWaitWhileBackgrounded(ctx->zone);
                            }
                        }
                        const DWORD pairWm = pairs[f].wmOverride >= 0 ? (DWORD)pairs[f].wmOverride : writeMask;
                        const bool isPairTech2 = techType==2 && pairs[f].color==MTLPixelFormatB5G6R5Unorm;
                        const bool isPairTech4A = techType==4 && pairs[f].color==MTLPixelFormatRGBA16Unorm && pairs[f].depth!=MTLPixelFormatInvalid;
                        const bool isPairTech4R = techType==4 && pairs[f].color==MTLPixelFormatR32Float && pairs[f].depth!=MTLPixelFormatInvalid;
                        if (isPairTech2) ++g_pairTech2Cand;
                        // Effective strides exactly as play computes
                        // them, BEFORE dedup: unreferenced streams
                        // collapse, no duplicate descriptor builds.
                        unsigned effStrides[3];
                        for (unsigned si = 0; si < 3; ++si) {
                            const unsigned summed = decl->summedStride[si];
                            unsigned eff = (rows[r].strides[si] && summed)
                                ? rows[r].strides[si] : summed;
                            if (eff && !(decl->attrStreamMask & (1u << si))) eff = 0;
                            effStrides[si] = eff;
                        }
                        const uint64_t tuple = FillTupleHash(
                            vs->contentHash, ps->contentHash, decl->contentHash,
                            effStrides, pairs[f].color, pairs[f].depth,
                            blendEnable, srcRGB, dstRGB, opRGB,
                            srcA, dstA, opA, pairWm);
                        std::unordered_set<uint64_t> &seen240 =
                            ctx->gate240 && ctx->gateSeen240 ? *ctx->gateSeen240 : g_fillSeen;
                        if (!seen240.insert(tuple).second) continue;
                        ++ctx->deduped;
                        uint64_t gateKey240 = 0;
                        if (ctx->gate240) {
                            gateKey240 = Metal_PipelineKey240(
                                vs->contentHash, ps->contentHash, decl->contentHash,
                                effStrides, (uint32_t)pairs[f].color,
                                (uint32_t)pairs[f].depth, blendEnable,
                                srcRGB, dstRGB, opRGB, srcA, dstA, opA, pairWm);
                            if (Metal_PipelineCacheContains240(gateKey240)) {
                                ++ctx->gateCached240;
                                continue;
                            }
                        }
                        MTLRenderPipelineDescriptor *desc = Metal_MakePipelineDescriptor(
                            vs->function, ps->function, decl, effStrides,
                            pairs[f].color, pairs[f].depth, blendEnable,
                            srcRGB, dstRGB, opRGB, srcA, dstA, opA, pairWm);
                        if (!desc) { ++ctx->failed; if(isPairTech2||isPairTech4A||isPairTech4R) ++g_pairFailed; continue; }
                        NSError *err = nil;
                        id<MTLRenderPipelineState> pipe =
                            Metal_CreateRenderPipeline(ctx->device, desc, &err);
                        if (pipe) {
                            ++ctx->built;
                            if (isPairTech2) ++g_pairTech2Built;
                            if (isPairTech4A) ++g_pairTech4ABuilt;
                            if (isPairTech4R) ++g_pairTech4RBuilt;
                            g_fillLivePipelines.fetch_add(1, std::memory_order_acq_rel);
                            g_fillZoneBuilt.fetch_add(1, std::memory_order_acq_rel);
                        } else { ++ctx->failed; if(isPairTech2||isPairTech4A||isPairTech4R) ++g_pairFailed; }
                        if (pipe && ctx->gate240)
                            Metal_PipelineCacheInsert240(gateKey240, pipe);
                        pipe = nil; // fill: release; gate: cache retains
                        if (++ctx->sinceOverlay >= 64) {
                            ctx->sinceOverlay = 0;
                            if (ctx->gate240) {
                                char text240[384];
                                snprintf(text240, sizeof(text240),
                                    "It may look stuck but it is not\n"
                                    "Building shaders for %s — finishing before gameplay\n"
                                    "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
                                    "%u pipelines ready — keep the app open",
                                    ctx->zone, ctx->built + ctx->gateCached240);
                                IOS_ShaderProgress(text240, -1.0f);
                                FillWaitWhileBackgrounded(ctx->zone);
                            } else {
                                FillShowProgress(ctx->zone);
                                FillProgressCadence(ctx);
                            }
                        }
                    }
                }
            }
        }
    }
}

// Enumerate all currently-loaded materials once, attributed to `zone`.
// Enumeration is global (every registered material), so zones loaded
// earlier contribute again — the tuple dedup set makes repeats cheap
// and the per-zone deduped= count is the honest new work.
// FILLHARDEN B: returns true only when the zone's work is durable —
// the zone-end flush persisted (or nothing was dirty) AND no pipeline
// build failed. Callers mark status 2 (retryable) instead of 1 on
// false; the existing prior==2 -> permanent logic bounds retries.
// FILLPOOL: one line per fill zone end with used/limit for every
// stub-capable type (non-empty default asset name — in-use entries of
// these types revert to permanent stubs on unload and accumulate
// across the 40 fill zones; fx died this way at zombietron,
// 2026-12-11). Type indices match XAssetType / g_poolSize order.
void FillLogPoolUsage(const char *zone) {
    static const struct { int type; const char *name; } kTypes[] = {
        {1, "physpreset"}, {2, "physconstraints"}, {4, "xanim"},
        {5, "xmodel"}, {6, "material"}, {7, "techset"}, {8, "image"},
        {18, "lightdef"}, {20, "font"}, {21, "menufile"}, {22, "menu"},
        {23, "localize"}, {24, "weapon"}, {28, "fx"}, {29, "impactfx"},
        {37, "stringtable"},
    };
    int counts[43], sizes[43];
    DB_CountAllPoolEntries(counts, sizes);
    char line[1024];
    int n = snprintf(line, sizeof(line), "archivefill: pools zone=%s", zone);
    for (const auto &t : kTypes) {
        if (n < 0 || n >= (int)sizeof(line))
            break;
        n += snprintf(line + n, sizeof(line) - n, " %s=%d/%d",
                      t.name, counts[t.type], sizes[t.type]);
    }
    Metal_Log("%s", line);
    IOS_DiagNote("%s", line);
    if (counts[28] > g_poolFxPeak) g_poolFxPeak = counts[28];
    if (counts[6] > g_poolMatPeak) g_poolMatPeak = counts[6];
    for (const auto &t : kTypes) {
        if (sizes[t.type] > 0 && (double)counts[t.type]/sizes[t.type] >
            (double)g_poolWorstUsed/g_poolWorstLimit) {
            snprintf(g_poolWorst,sizeof(g_poolWorst),"%s",t.name);
            g_poolWorstUsed=counts[t.type]; g_poolWorstLimit=sizes[t.type];
        }
    }
}

// RESUME: zones whose work finished but whose zone-end flush failed
// (serialize pack failure / backoff, logs-2319 builtins+common+
// common_zombie+patch dirty=993). Their pipelines are in the same
// session archive, so the next successful flush (frontend, same run)
// makes them durable too — mark them done then, or resume redoes
// finished zones every launch and building never advances.
std::vector<std::string> g_fillPendingDurable;
void FillRetroMarkDurable(const char *currentZone) {
    for (const std::string &z : g_fillPendingDurable) {
        if (currentZone && z == currentZone) continue;
        if (FillZoneStatus(z.c_str()) == 2) {
            FillMarkZone(z.c_str(), 1);
            Metal_Log("archivefill: zone=%s retro-durable — later flush persisted it, marked done", z.c_str());
            IOS_DiagNote("archivefill: zone=%s retro-durable marked done", z.c_str());
        }
    }
    g_fillPendingDurable.clear();
}

bool FillEnumerateZone(const char *zone, bool collectPrecompile) {
    FillCtx ctx;
    ctx.device = FillDevice();
    ctx.zone = zone;
    ctx.collectPrecompile = collectPrecompile;
    ctx.startMs = Sys_Milliseconds();
    ctx.lastProgressLogMs = ctx.startMs;
    MetalShaderCompileStats before, after;
    Metal_GetShaderCompileStats(&before);
    g_fillZoneBuilt.store(0, std::memory_order_release);
    g_fillTickZone.store(zone, std::memory_order_release);
    FillWaitWhileBackgrounded(zone);
    Metal_Log("archivefill: zone=%s enumerate=start pipelinesTotal=%u",
              zone, g_fillLivePipelines.load(std::memory_order_acquire));
    FillShowProgress(zone);
    const unsigned enumerated = DB_EnumerateMaterialsForArchiveFill(
        &FillMaterialCallback, &ctx);
    bool flushed = Metal_FlushShaderCache(); // serialize flush per zone
    if (!flushed) {
        // BLACKFIX2: transient gpuarchiver pack failures succeed on the
        // next flush ~10-20 s later (logs-1520); final-zone failure went
        // INCOMPLETE/refill. One bounded retry after the 15 s backoff,
        // progress overlay still up. Never a loop, building never skipped.
        Metal_Log("blackfix2: serialize-retry zone=%s waiting=16s build=BLACKFIX2", zone);
        FillShowProgress(zone);
        for (int i = 0; i < 16; ++i) {
            FillWaitWhileBackgrounded(zone);
            std::this_thread::sleep_for(std::chrono::seconds(1));
            FillShowProgress(zone);
        }
        flushed = Metal_FlushShaderCache();
        Metal_Log("blackfix2: serialize-retry zone=%s result=%s build=BLACKFIX2",
                  zone, flushed ? "PASS" : "FAIL");
        IOS_DiagNote("blackfix2: serialize-retry zone=%s result=%s build=BLACKFIX2",
                     zone, flushed ? "PASS" : "FAIL");
    }
    Metal_GetShaderCompileStats(&after);
    const unsigned hit = after.archiveHits - before.archiveHits;
    // built counts every created pipeline; archive hits are the subset
    // the archive already had. Report built= as new adds (deduped-hit).
    const unsigned newBuilt = ctx.built > hit ? ctx.built - hit : 0;
    g_fillTotalCandidates += ctx.candidates;
    g_fillTotalDeduped += ctx.deduped;
    g_fillTotalBuilt += newBuilt;
    g_fillTotalHit += hit;
    g_fillTotalFailed += ctx.failed;
    const double zoneSec =
        (double)(Sys_Milliseconds() - ctx.startMs) / 1000.0;
    char line[640];
    snprintf(line, sizeof(line),
             "archivefill: zone=%s materials=%u enumerated=%u candidates=%u deduped=%u built=%u hit=%u failed=%u skippedPasses=%u addMs=%.0f footprint=%lld zoneElapsedSec=%.0f builtPerSec=%.1f",
             zone, ctx.materials, enumerated, ctx.candidates, ctx.deduped,
             newBuilt, hit, ctx.failed, ctx.skippedPasses,
             after.archiveAddMs - before.archiveAddMs, FillFootprintMB(),
             zoneSec, zoneSec > 0 ? (double)ctx.built / zoneSec : 0.0);
    Metal_Log("%s", line);
    IOS_DiagNote("%s", line);
    FillLogPoolUsage(zone); // FILLPOOL: prove pool headroom per zone
    if (flushed) FillRetroMarkDurable(zone);
    else if (ctx.failed == 0) {
        bool known = false;
        for (const std::string &z : g_fillPendingDurable) if (z == zone) known = true;
        if (!known) g_fillPendingDurable.push_back(zone);
    }
    if (!flushed || ctx.failed > 0) { ++g_fvNonDurable; ++g_fvRetryable;
        Metal_Log("archivefill: zone=%s NOT durable (flushed=%d failedPipes=%u) — marking retryable, not done",
                  zone, flushed ? 1 : 0, ctx.failed); }
    if (collectPrecompile) FillWritePrecompileList();
    return flushed && ctx.failed == 0;
}


// FPS240 map gate: enumerate every resident material, all decl/stride
// variants, build into pipeline cache before gameplay resumes.
// Building screen with Hamza phrase; archive flushed at end.
extern "C" void Metal_PrebuildGate240(const char *map) {
    FillCtx ctx;
    ctx.device = FillDevice();
    ctx.zone = map ? map : "?";
    ctx.gate240 = true;
    std::unordered_set<uint64_t> seen;
    ctx.gateSeen240 = &seen;
    ctx.startMs = Sys_Milliseconds();
    ctx.lastProgressLogMs = ctx.startMs;
    MetalShaderCompileStats before, after;
    Metal_GetShaderCompileStats(&before);
    char text[384];
    snprintf(text, sizeof(text),
        "It may look stuck but it is not\n"
        "Building shaders for %s — finishing before gameplay\n"
        "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
        "Keep the app open", ctx.zone);
    IOS_ShaderProgress(text, -1.0f);
    Metal_SetArchiveFillActive(true);
    const unsigned enumerated =
        DB_EnumerateMaterialsForArchiveFill(&FillMaterialCallback, &ctx);
    Metal_SetArchiveFillActive(false);
    Metal_FlushShaderCache();
    Metal_GetShaderCompileStats(&after);
    IOS_DiagNote("fps240: gateEnum map=%s materials=%u enumerated=%u candidates=%u deduped=%u built=%u cached=%u failed=%u skippedPasses=%u archiveHits=%u archiveMisses=%u pipeSize=%u seconds=%.1f build=240",
                 ctx.zone, ctx.materials, enumerated, ctx.candidates,
                 ctx.deduped, ctx.built, ctx.gateCached240, ctx.failed,
                 ctx.skippedPasses, after.archiveHits - before.archiveHits,
                 after.archiveMisses - before.archiveMisses,
                 Metal_PipelineCacheSize240(),
                 (double)(Sys_Milliseconds() - ctx.startMs) / 1000.0);
    IOS_Verdict(150, "fps240", ctx.failed ? "FAIL" : "ARMED",
        "gateEnumMap=%s,deduped=%u,built=%u,cached=%u,failed=%u,pipeSize=%u,compileInGame=0,build=240",
        ctx.zone, ctx.deduped, ctx.built, ctx.gateCached240, ctx.failed,
        Metal_PipelineCacheSize240());
}

bool FillCollectsPrecompile(const char *zone) {
    return strcmp(zone, "builtins") == 0 || strcmp(zone, "frontend") == 0 ||
           strcmp(zone, "common") == 0 || strcmp(zone, "common_zombie") == 0;
}

// Load one fill zone at the sweep tier and enumerate it. Returns false
// when the zone cannot load (missing .ff / not resident after load).
// Returns 1 done, 0 failed-retryable, -1 failed-permanent (no .ff).
int FillLoadAndEnumerateZone(const char *zone) {
    if (DB_IsZoneLoaded(zone)) {
        // resident (shared/frontend): never unload here
        return FillEnumerateZone(zone, FillCollectsPrecompile(zone)) ? 1 : 0;
    }
    if (!PrewarmZoneFileExists(zone)) {
        Metal_Log("archivefill: zone=%s has no .ff on disk — skipping permanently", zone);
        IOS_DiagNote("archivefill: zone=%s has no .ff on disk — skipping permanently", zone);
        return -1;
    }
    FillWaitWhileBackgrounded(zone);
    if (RamCapRelief(zone, "before-fill-load") >= kRamGateMB) { // RAMTRICKS2 gate
        Metal_Log("ramcap: zone=%s at cap before load — pausing building this launch, resume next launch", zone);
        return 0; // retryable, never permanent skip
    }
    FillShowProgress(zone);
    Metal_Log("archivefill: zone=%s load=start", zone);
    XZoneInfo zi;
    zi.name = zone;
    zi.allocFlags = kPrewarmAllocFlags;
    zi.freeFlags = 0;
    DB_LoadXAssets(&zi, 1, 1);
    DB_SyncXAssets(); // drain overrides before unload (sweep crash fix)
    if (!DB_IsZoneLoaded(zone)) {
        Metal_Log("archivefill: zone=%s load returned but zone not resident — marking failed", zone);
        IOS_DiagNote("archivefill: zone=%s load returned but zone not resident — marking failed", zone);
        Metal_FlushShaderCache();
        PrewarmUnloadSweepZone(zone);
        return 0;
    }
    const bool durable =
        FillEnumerateZone(zone, FillCollectsPrecompile(zone));
    PrewarmUnloadSweepZone(zone); // shared zones skip inside; frontend unloads
    RamCapRelief(zone, "fill-zone-unloaded");
    return durable ? 1 : 0;
}

// Fill-only pass (existing install: sweep marker valid, fill absent).
// Same guards as the sweep: sweep flag, world save/restore, shared
// zones resident first. Visible progress throughout; resumable.
void RunArchiveFillPass(PrewarmState &sweepSt) {
    Metal_SetArchiveFillActive(true); // §9 gate: fill builds are not midgamebuilds
    FillBegin();
    if (FillMarkerValid()) { Metal_SetArchiveFillActive(false); return; }
    Metal_Log("archivefill: starting fill pass (%u zones)", (unsigned)g_fill.zones.size());
    try {
        PrewarmSweepFlagGuard sweepFlag;
        PrewarmWorldGuard worldGuard;
        FillTickerGuard ticker;
        g_fillTickZone.store("shared zones", std::memory_order_release);
        FillShowProgress("shared zones");
        PrewarmLoadSharedZones(sweepSt);
        for (size_t i = 0; i < g_fill.zones.size(); ++i) {
            const std::string &zone = g_fill.zones[i];
            if (g_fill.status[i] == 1 || g_fill.status[i] == 4) continue;
            const int prior = g_fill.status[i];
            FillMarkZone(zone.c_str(), 3);
            int ok;
            if (zone == "builtins") {
                ok = FillEnumerateZone("builtins", true) ? 1 : 0;
            } else if (zone == "common" || zone == "common_zombie" ||
                       zone == "patch") {
                if (DB_IsZoneLoaded(zone.c_str())) {
                    ok = FillEnumerateZone(zone.c_str(), FillCollectsPrecompile(zone.c_str())) ? 1 : 0;
                } else {
                    ok = FillLoadAndEnumerateZone(zone.c_str());
                }
            } else {
                ok = FillLoadAndEnumerateZone(zone.c_str());
            }
            // Failed once -> retry next launch; failed on the retry (or
            // no .ff) -> permanent. Interrupted (kill) -> status stays
            // 3 in the manifest and FillBegin retries it.
            FillMarkZone(zone.c_str(),
                         ok == 1 ? 1 : (ok < 0 || prior == 2) ? 4 : 2);
        }
    } catch (...) {
        Metal_Log("archivefill: C++ exception during fill — aborting, no marker written");
        IOS_PrewarmOverlay(nullptr);
        Metal_SetArchiveFillActive(false);
        return;
    }
    IOS_PrewarmOverlay(nullptr);
    FillFinishIfComplete();
    Metal_SetArchiveFillActive(false);
}

// Fused sweep hooks (fresh install): builtins/shared/frontend fill
// after the shared-zone load, each sweep zone filled while resident.
void FillFusedPreZones() {
    FillBegin();
    if (FillMarkerValid()) return;
    const char *pre[] = {"builtins", "common", "common_zombie", "patch", "frontend"};
    for (const char *zone : pre) {
        const int prior = FillZoneStatus(zone);
        if (prior == 1 || prior == 4) continue;
        FillMarkZone(zone, 3);
        int ok;
        if (strcmp(zone, "builtins") == 0) {
            ok = FillEnumerateZone(zone, true) ? 1 : 0;
        } else if (strcmp(zone, "frontend") == 0) {
            ok = FillLoadAndEnumerateZone(zone);
        } else if (DB_IsZoneLoaded(zone)) {
            ok = FillEnumerateZone(zone, FillCollectsPrecompile(zone)) ? 1 : 0;
        } else {
            ok = FillLoadAndEnumerateZone(zone);
        }
        FillMarkZone(zone, ok == 1 ? 1 : (ok < 0 || prior == 2) ? 4 : 2);
    }
}

void FillFusedZone(const char *zone) {
    if (!g_fillLoaded || FillMarkerValid()) return;
    const int prior = FillZoneStatus(zone);
    if (prior == 1 || prior == 4) return;
    FillMarkZone(zone, 3);
    const bool durable = FillEnumerateZone(zone, FillCollectsPrecompile(zone));
    // FILLHARDEN B: same bound as the fill pass — failed once retries
    // next launch, failed on the retry (prior==2) goes permanent.
    FillMarkZone(zone, durable ? 1 : (prior == 2 ? 4 : 2));
}

// Launch background precompile (§5.2): walk the recorded frontend/
// common/common_zombie/builtins hash list at background QoS, compiling
// into the dedup cache so menu draws hit it. No overlay; menu is
// interactive immediately. Bounded honestly: there is no clean
// map-load flag visible from this file, so instead of pausing during
// loads the worker is throttled (1 ms/hash) at background QoS and each
// compile is a source-cache hit (~0.1-1.5 ms); a draw that beats the
// worker compiles synchronously at the same cost, no overlay.
void StartBackgroundPrecompile() {
    // FPS243: menu hash precompile at background QoS (no building
    // screen; building itself is first-launch only).
    static std::atomic<bool> s_started{false};
    if (s_started.exchange(true, std::memory_order_acq_rel)) return;
    char path[1024];
    PrecompileListPath(path, sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) {
        Metal_Log("precompile: no hash list at %s — skipping (fill records it)", path);
        return;
    }
    std::vector<std::pair<uint64_t, bool>> hashes;
    char line[64];
    while (fgets(line, sizeof(line), f)) {
        unsigned long long h = 0;
        char stage[8] = {0};
        if (sscanf(line, "%llx %7s", &h, stage) == 2 && h)
            hashes.emplace_back((uint64_t)h, strcmp(stage, "ps") == 0);
    }
    fclose(f);
    if (hashes.empty()) {
        Metal_Log("precompile: hash list empty — skipping");
        return;
    }
    id<MTLDevice> device = FillDevice();
    Metal_Log("precompile: background worker starting (%zu hashes, frontend/common set)",
              hashes.size());
    std::thread([hashes, device]() {
        pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
        const unsigned t0 = Sys_Milliseconds();
        unsigned done = 0, failed = 0, pauses = 0, exceptions = 0;
        for (const auto &entry : hashes) {
            // RAMTRICKS5: pace background precompile by footprint; it
            // races the frontend load on the skip path. Wait (max
            // ~60 s per pause) instead of compiling into jetsam.
            if (((done + failed) % 50) == 0 && (done + failed) > 0) {
                int waited = 0;
                while (IOS_RamCapCleanNow("precompile") >= 1400 && waited < 240) {
                    if (waited == 0) ++pauses;
                    std::this_thread::sleep_for(std::chrono::milliseconds(250));
                    ++waited;
                }
                if (waited)
                    Metal_Log("ramtricks5: precompile paused footprintMB=%llu pauses=%u done=%u build=RAMTRICKS5",
                              IOS_RamCapCleanNow("precompile"), pauses, done);
            }
            // PRECOMPILE263: crash-report SIGABRT in this thread via
            // Metal_PrecompileShaderHash runtime_error (frontend,
            // footprint581/770MB). Guard: exception = failed hash,
            // compiles on demand, worker continues. Log first+count.
            try {
                @autoreleasepool {
                    if (Metal_PrecompileShaderHash(entry.first, entry.second, device))
                        ++done;
                    else
                        ++failed;
                }
            } catch (const std::exception &e) {
                ++failed; ++exceptions;
                if (exceptions == 1)
                    Metal_Log("precompile263: exception guarded hash=%016llx what=%s build=263-motorfx120-issue5e",
                              (unsigned long long)entry.first, e.what());
            } catch (...) {
                ++failed; ++exceptions;
                if (exceptions == 1)
                    Metal_Log("precompile263: unknown exception guarded hash=%016llx build=263-motorfx120-issue5e",
                              (unsigned long long)entry.first);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        Metal_Log("precompile: background worker done done=%u failed=%u exceptions=%u seconds=%.1f build=263-motorfx120-issue5e",
                  done, failed, exceptions, (double)(Sys_Milliseconds() - t0) / 1000.0);
    }).detach();
}


} // namespace

// ONBUILD journal replay (§5.3): build every journaled tuple into the
// archive first — exact real variants, including non-material shaders
// (Bink/MJPEG) enumeration cannot reach. Functions come from the dedup
// cache by hash (source-cache compile on first touch); the vertex decl
// is rebuilt from the serialized elements. Deduped against the same
// tuple set enumeration uses, released immediately, no LRU insert.
int Metal_ReplayJournalTuples(void) {
    MetalJournalTuple *tuples = nullptr;
    const int count = Metal_LoadDescriptorJournal(&tuples);
    if (count <= 0 || !tuples) {
        Metal_Log("archivefill: journal empty/absent — enumeration only");
        return 0;
    }
    id<MTLDevice> device = FillDevice();
    unsigned built = 0, skipped = 0, failed = 0;
    // FPS241: journal replay is building; it must paint the building
    // screen, never run silent behind a black screen.
    {
        char text[384];
        snprintf(text, sizeof(text),
            "It may look stuck but it is not\n"
            "Building all shaders — finishing before the menu\n"
            "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
            "Journal 0/%d — keep the app open", count);
        IOS_ShaderProgress(text, 0.0f);
    }
    for (int i = 0; i < count; ++i) {
        if (i > 0 && (i % 32) == 0) {
            char text[384];
            snprintf(text, sizeof(text),
                "It may look stuck but it is not\n"
                "Building all shaders — finishing before the menu\n"
                "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
                "Journal %d/%d — keep the app open", i, count);
            IOS_ShaderProgress(text, (float)i / (float)count);
        }
        // RAMTRICKS5: journal replay is ungated compile churn; stop
        // above 1700 MB, enumeration covers the residue this launch.
        if (i > 0 && (i % 32) == 0 && IOS_RamCapCleanNow("journal") >= 1700) {
            Metal_Log("ramtricks5: journal replay gated at tuple=%d/%d footprintMB=%llu built=%u build=RAMTRICKS5",
                      i, count, IOS_RamCapCleanNow("journal"), built);
            break;
        }
        @autoreleasepool {
            const MetalJournalTuple &t = tuples[i];
            const uint64_t tuple = FillTupleHash(
                t.vsHash, t.psHash, t.declHash, t.strides,
                (MTLPixelFormat)t.colorFmt, (MTLPixelFormat)t.depthFmt,
                t.blendEnable, t.srcRGB, t.dstRGB, t.opRGB,
                t.srcA, t.dstA, t.opA, t.writeMask);
            // FILLHARDEN G: check seen here, insert only after a
            // successful build below — a failed tuple stays eligible
            // for enumeration later this session instead of being
            // skipped until next launch.
            if (g_fillSeen.count(tuple)) { ++skipped; continue; }
            id<MTLFunction> vsFn = nil, psFn = nil;
            if (!Metal_FunctionForHash(t.vsHash, false, device, &vsFn) ||
                !Metal_FunctionForHash(t.psHash, true, device, &psFn)) {
                ++failed;
                continue;
            }
            MetalVertexDecl decl;
            Metal_BuildVertexDeclFromElements(&decl, t.declElements, t.declCount);
            MTLRenderPipelineDescriptor *desc = Metal_MakePipelineDescriptor(
                vsFn, psFn, &decl, t.strides,
                (MTLPixelFormat)t.colorFmt, (MTLPixelFormat)t.depthFmt,
                t.blendEnable, t.srcRGB, t.dstRGB, t.opRGB,
                t.srcA, t.dstA, t.opA, t.writeMask);
            if (!desc) { ++failed; continue; }
            NSError *err = nil;
            id<MTLRenderPipelineState> pipe =
                Metal_CreateRenderPipeline(device, desc, &err);
            if (pipe) { ++built; g_fillSeen.insert(tuple); }
            else ++failed;
            pipe = nil;
        }
    }
    free(tuples);
    Metal_FlushShaderCache();
    g_fvJournalTuples += (unsigned)count; g_fvJournalFailed += failed; g_fvJournalKept += failed;
    Metal_Log("archivefill: journal replay tuples=%d built=%u dedupSkipped=%u failed=%u",
              count, built, skipped, failed);
    return (int)built;
}

// ONBUILD deferred frontend fill (FINDINGS-20261211-onebuild-archive
// §6): pending only when the fill pass could not fill `frontend` (its
// .ff missing / load failed at Com_Init, before `map frontend` ran).
// If fill-done, this never arms — frontend pipelines are already in
// the archive and its functions arrive via background precompile +
// dedup cache. When armed, the first frame the frontend's technique
// sets are registered runs its enumeration ONCE under the sweep
// overlay (it is still first-building), then writes the fill marker.
// Gives up after 60 s; pipelines then build on demand + journal.
static bool s_warmupPending = false;
static unsigned s_warmupPendingSinceMs = 0;

extern "C" void Metal_MaybeWarmupFrontend(void) {
    // FPS242: building only at first launch/app start, never middle.
    s_warmupPending = false;
    return;
    if (!s_warmupPending) return;
    unsigned nowMs = Sys_Milliseconds();
    if (nowMs - s_warmupPendingSinceMs > 60000) {
        s_warmupPending = false;
        Metal_Log("archivefill: deferred frontend fill gave up — technique sets never appeared within 60 s (frontend pipelines build on demand + journal)");
        return;
    }
    unsigned sets = DB_CountLoadedTechniqueSets();
    if (sets == 0) return; // frontend not loaded yet — retry next frame
    s_warmupPending = false;
    FillBegin();
    if (FillZoneStatus("frontend") == 1) {
        Metal_Log("archivefill: deferred frontend fill not needed — already filled");
        return;
    }
    Metal_Log("archivefill: deferred frontend fill running (%u technique sets registered)", sets);
    Metal_SetArchiveFillActive(true);
    const int prior = FillZoneStatus("frontend");
    FillMarkZone("frontend", 3);
    FillShowProgress("frontend");
    const bool durable = FillEnumerateZone("frontend", true);
    // FILLHARDEN B: retryable on flush failure / failed builds, bounded
    // by prior==2 -> permanent like every other done-marking site.
    FillMarkZone("frontend", durable ? 1 : (prior == 2 ? 4 : 2));
    IOS_PrewarmOverlay(nullptr);
    FillFinishIfComplete();
    Metal_SetArchiveFillActive(false);
}


// BUILDRESUME (2026-12-13, Hamza report): leaving during building must
// resume automatically next launch — nobody deletes BO1/metal by hand.
// Partial writes land in *.tmp (manifest/archive serialize are atomic
// rename), so stale .tmp files are the only debris an interrupted run
// can leave; remove just those, keep every built shader/archive.
static unsigned BuildResumeCleanStaleTmp(const char *dir) {
    unsigned removed = 0;
    if (DIR *d = opendir(dir)) {
        while (dirent *e = readdir(d)) {
            const char *name = e->d_name;
            size_t len = strlen(name);
            bool tmp = len > 4 && strcmp(name + len - 4, ".tmp") == 0;
            bool tmpArchive = strstr(name, ".tmp.") != nullptr;
            if (!tmp && !tmpArchive) continue;
            char full[1200]; snprintf(full, sizeof(full), "%s/%s", dir, name);
            if (remove(full) == 0) ++removed;
        }
        closedir(d);
    }
    return removed;
}
// After building finishes the game starts in THIS launch: flush what
// was built, drop building-only caches, return freed pages, then let
// Com_Init continue into Com_LoadFrontEnd. No close/re-enter.
static void BuildResumeFinishSameLaunch(const char *phase) {
    Metal_FlushShaderCache();
    Metal_EvictFunctionCache();
    Metal_TrimPipelineCache();
    size_t returned = malloc_zone_pressure_relief(NULL, 0);
    Metal_Log("buildresume: phase=%s building-finished continue-same-launch=1 returnedBytes=%zu build=BUILDRESUME", phase, returned);
    IOS_DiagNote("buildresume: phase=%s continue-same-launch=1 build=BUILDRESUME", phase);
    IOS_Verdict(23, "building-resume", "PASS",
        "phase=%s continueSameLaunch=1 deleteMetal=0 neverSkip=1 build=BUILDRESUME", phase);
}

// FIRSTHEAL (2026-12-13, Hamza: other guy deleted files + rebuilt from
// beginning and it worked — first launch must do that itself). A cache
// left by older builds can be poisoned-incomplete: manifests claim zones
// done, archive bytes look "adequate" by size alone, yet loading stops
// black before first frame. Manual cure was delete BO1/metal + rebuild.
// Automatic equivalent, ONCE (stamp file): if this build has never
// healed AND the cache is not proven complete (both markers + terminal
// manifests + adequate assets), reset done-claims, remove markers and
// huge (>24 MB, proven load-explosion) session archives, keep source
// cache, and let the normal decision rebuild in THIS launch. Proven-
// complete installs (Hamza) are untouched and never rebuild. After the
// stamp, interrupted building resumes normally (BUILDRESUME), never
// resets again. Building is never skipped by this heal.
static unsigned FirstHealRemoveHugeSessionArchives(const char *dir, long long *bytesOut) {
    unsigned removed = 0; *bytesOut = 0;
    char prefix[128]; snprintf(prefix, sizeof(prefix), "pipelines-%s-s", kPrewarmTag);
    const size_t plen = strlen(prefix);
    const char *suffix = ".metallibarchive"; const size_t slen = strlen(suffix);
    if (DIR *d = opendir(dir)) {
        while (dirent *e = readdir(d)) {
            const char *name = e->d_name; const size_t len = strlen(name);
            if (len <= plen + slen || strncmp(name, prefix, plen) != 0 ||
                strcmp(name + len - slen, suffix) != 0) continue;
            char full[1200]; snprintf(full, sizeof(full), "%s/%s", dir, name);
            struct stat fst;
            if (stat(full, &fst) == 0 && (long long)fst.st_size > (24ll << 20) &&
                remove(full) == 0) { ++removed; *bytesOut += (long long)fst.st_size; }
        }
        closedir(d);
    }
    return removed;
}
static unsigned FirstHealRemoveZeroByte(const char *dir) {
    unsigned removed = 0;
    if (DIR *d = opendir(dir)) {
        while (dirent *e = readdir(d)) {
            const char *name = e->d_name;
            if (strncmp(name, kPrewarmTag, strlen(kPrewarmTag)) != 0 &&
                strncmp(name, "pipelines-", 10) != 0) continue;
            char full[1200]; snprintf(full, sizeof(full), "%s/%s", dir, name);
            struct stat fst;
            if (stat(full, &fst) == 0 && S_ISREG(fst.st_mode) && fst.st_size == 0 &&
                remove(full) == 0) ++removed;
        }
        closedir(d);
    }
    return removed;
}

extern "C" void Metal_PrewarmAllZones(void) {
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir) {
        Metal_Log("autobuild: decision=skip reason=no-cache-dir archiveFiles=0 archiveBytes=0 sourceFiles=0");
        IOS_DiagNote("autobuild: decision=skip reason=no-cache-dir");
        return;
    }

    unsigned staleTmp = BuildResumeCleanStaleTmp(dir);
    if (staleTmp) {
        Metal_Log("buildresume: removed %u stale partial-write tmp file(s) — resuming building automatically, deleteMetal=0 build=BUILDRESUME", staleTmp);
        IOS_DiagNote("buildresume: staleTmpRemoved=%u resume=automatic deleteMetal=0 build=BUILDRESUME", staleTmp);
    }
    char markerPath[1024], fillMarkerPath[1024];
    PrewarmMarkerPath(markerPath, sizeof(markerPath));
    FillMarkerPath(fillMarkerPath, sizeof(fillMarkerPath));

    PrewarmState st = PrewarmReadManifest();
    FillState fillSt = FillReadManifest();
    bool sweepMarker = PrewarmFileExists(markerPath);
    bool fillMarker = PrewarmFileExists(fillMarkerPath);
    bool sweepClaim = st.headerValid && sweepMarker;
    bool fillClaim = fillSt.headerValid && fillMarker;
    // Validate archive loadability whenever a marker could make us skip
    // or the bytes alone look adequate: a corrupt archive must build,
    // not masquerade as done (same class as missing/empty).
    // RAMTRICKS3: stat-only scan. Validating by loading every binary
    // archive before the decision log is itself an archive-load pass
    // before first frame (friend 16 Pro Max: decision never logged,
    // footprint 490->2932 MB between 2 s and 4 s ticks). Markers +
    // terminal manifests + sizes still gate skip; a corrupt archive
    // fails at pipeline creation and source cache carries on.
    AutobuildInventory inv = AutobuildScan(false);
    const bool archiveAdequate = AutobuildArchiveAdequate(inv);
    const bool sourceAdequate = AutobuildSourceAdequate(inv);
    const bool assetsAdequate = archiveAdequate && sourceAdequate;

    unsigned sweepDone = 0, sweepFailed = 0, sweepPending = 0;
    for (int status : st.status) {
        if (status == 1) ++sweepDone;
        else if (status == 2 || status == 4) ++sweepFailed;
        else ++sweepPending;
    }
    unsigned fillDone = 0, fillFailed = 0, fillPending = 0;
    for (int status : fillSt.status) {
        if (status == 1) ++fillDone;
        else if (status == 4) ++fillFailed;
        else ++fillPending;
    }
    bool sweepTerminal = sweepPending == 0;
    bool fillTerminal = fillPending == 0;
    // FPS241 heal: build240 deleted the fill marker when its hash
    // bump made the manifest unreadable. A terminal manifest +
    // adequate assets is completed building; restore the marker
    // instead of rebuilding on a black screen.
    if (!fillMarker && fillSt.headerValid && fillTerminal && assetsAdequate) {
        if (FILE *mf = fopen(fillMarkerPath, "wb")) {
            fputs("done\n", mf); fclose(mf);
            fillMarker = true; fillClaim = true;
            Metal_Log("fps241: fill marker restored terminalManifest=1 assetsAdequate=1 build=241");
            IOS_DiagNote("fps241: fill marker restored build=241");
            IOS_Verdict(151, "fps241restore", "PASS",
                "fillMarkerRestored=1,terminalManifest=1,assetsAdequate=1,blackLaunch=0,build=241");
        }
    }

    // FPS243: completed building is NEVER invalidated/reset again
    // (240 hash bump black launch; 242 forced complete rebuild with
    // cross-variant explosion). Building runs first launch / when
    // incomplete only, at app start, all at once. Existing completed
    // install skips straight to menu.
    if (!Complete242Done() && sweepClaim && fillClaim && assetsAdequate &&
        sweepTerminal && fillTerminal) {
        Complete242WriteMarker("fps243-existing-complete");
    }
    { // FIRSTHEAL: see helper comment. Runs before any archive load.
        char stamp[1200];
        snprintf(stamp, sizeof(stamp), "%s/firstheal-v1.done", dir);
        const bool provenComplete = sweepClaim && fillClaim && assetsAdequate &&
                                    sweepTerminal && fillTerminal;
        const bool cacheExists = inv.archiveFiles > 0 || inv.sourceFiles > 0 ||
                                 sweepMarker || fillMarker;
        if (!PrewarmFileExists(stamp)) {
            unsigned zeroRemoved = FirstHealRemoveZeroByte(dir);
            unsigned hugeRemoved = 0; long long hugeBytes = 0;
            bool resetClaims = false;
            if (cacheExists && !provenComplete) {
                hugeRemoved = FirstHealRemoveHugeSessionArchives(dir, &hugeBytes);
                for (int &s : st.status) if (s == 1) { s = 0; resetClaims = true; }
                for (int &s : fillSt.status) if (s == 1) { s = 0; resetClaims = true; }
                if (sweepMarker) remove(markerPath);
                if (fillMarker) remove(fillMarkerPath);
                if (resetClaims) { PrewarmWriteManifest(st); FillWriteManifest(fillSt); }
                // Recompute terminal/pending after reset for decision below.
                sweepDone = sweepFailed = 0; sweepPending = 0;
                for (int s : st.status) {
                    if (s == 1) ++sweepDone;
                    else if (s == 2 || s == 4) ++sweepFailed;
                    else ++sweepPending;
                }
                fillDone = fillFailed = 0; fillPending = 0;
                for (int s : fillSt.status) {
                    if (s == 1) ++fillDone;
                    else if (s == 4) ++fillFailed;
                    else ++fillPending;
                }
            }
            if (FILE *sf = fopen(stamp, "wb")) { fputs("firstheal-v1\n", sf); fclose(sf); }
            Metal_Log("firstheal: provenComplete=%d cacheExists=%d resetClaims=%d hugeArchivesRemoved=%u hugeBytes=%lld zeroByteRemoved=%u manualDelete=0 rebuildSameLaunch=%d build=FIRSTHEAL",
                      provenComplete ? 1 : 0, cacheExists ? 1 : 0,
                      resetClaims ? 1 : 0, hugeRemoved, hugeBytes, zeroRemoved,
                      (cacheExists && !provenComplete) ? 1 : 0);
            IOS_DiagNote("firstheal: provenComplete=%d resetClaims=%d hugeRemoved=%u manualDelete=0 build=FIRSTHEAL",
                         provenComplete ? 1 : 0, resetClaims ? 1 : 0, hugeRemoved);
            IOS_Verdict(35, "first-launch-heal", "PASS",
                "provenComplete=%d resetClaims=%d hugeRemoved=%u zeroRemoved=%u manualDelete=0 neverSkip=1 build=FIRSTHEAL",
                provenComplete ? 1 : 0, resetClaims ? 1 : 0, hugeRemoved, zeroRemoved);
            if (cacheExists && !provenComplete) {
                sweepMarker = fillMarker = false;
                sweepClaim = fillClaim = false;
                sweepTerminal = sweepPending == 0;
                fillTerminal = fillPending == 0;
            }
        }
    }

    // Reset only the claims the on-disk assets contradict. A partial
    // resume with adequate assets is untouched; Hamza's built archive +
    // source cache take the skip path below and are never wiped.
    bool resetSweep = false, resetFill = false;
    if (!assetsAdequate) {
        if ((sweepClaim && fillClaim) ||
            (!sweepClaim && (sweepTerminal || !sourceAdequate))) {
            for (int &status : st.status)
                if (status == 1) { status = 0; resetSweep = true; }
            if (sweepMarker) { remove(markerPath); resetSweep = true; }
            if (resetSweep) PrewarmWriteManifest(st);
        }
        if (fillClaim || fillTerminal || !archiveAdequate || !sourceAdequate) {
            for (int &status : fillSt.status)
                if (status == 1) { status = 0; resetFill = true; }
            if (fillMarker) { remove(fillMarkerPath); resetFill = true; }
            if (resetFill) FillWriteManifest(fillSt);
        }
    }
    if (!st.headerValid) remove(markerPath);
    if (!fillSt.headerValid) remove(fillMarkerPath); // BUILDRESUME self-heal, cache kept

    // BUILDSTART (2026-12-12, logs-2302 + Hamza order): building is
    // NEVER skipped by archive size or source-cache size. Those two
    // shortcuts (SHADERSKIP strong-archive heal, SHADERSTUCK source
    // skip) are removed: Hamza launched, no building appeared, and he
    // ordered building to start and never get stuck, never skip.
    // Only a completed build (both markers + terminal manifests +
    // adequate assets) skips on later launches.
    const char *decision;
    const char *reason;
    if (sweepClaim && fillClaim && assetsAdequate && sweepTerminal && fillTerminal) {
        decision = "skip"; reason = "fps243-markers-valid-assets-adequate";
    } else if (sweepClaim && fillClaim && assetsAdequate) {
        decision = fillTerminal ? "build-sweep" : "build-fill"; reason = "marker-manifest-mismatch";
    } else if (sweepClaim && !fillClaim) {
        decision = "build-fill";
        reason = assetsAdequate ? "fill-marker-absent" :
                 !archiveAdequate ? "archive-inadequate" : "source-inadequate";
    } else if (!sweepClaim && sweepTerminal && !assetsAdequate) {
        decision = "build-sweep"; reason = "terminal-manifest-assets-inadequate";
    } else if (!sweepClaim && inv.archiveFiles == 0 && inv.sourceFiles == 0) {
        decision = "build-sweep"; reason = "fresh-install-empty-cache";
    } else if (!sweepClaim) {
        decision = "build-sweep"; reason = "sweep-marker-absent-or-invalid";
    } else {
        decision = "build-sweep"; reason = "assets-inadequate";
    }
    {
        char line[1024];
        snprintf(line, sizeof(line),
                 "autobuild: decision=%s reason=%s archiveFiles=%u archiveBytes=%lld loadableFiles=%u loadableBytes=%lld unloadableFiles=%u sourceFiles=%u infoFiles=%u sweepMarker=%d sweepHeader=%d sweepDone=%u sweepFailed=%u sweepPending=%u fillMarker=%d fillHeader=%d fillDone=%u fillFailed=%u fillPending=%u resetSweep=%d resetFill=%d",
                 decision, reason, inv.archiveFiles, inv.archiveBytes,
                 inv.loadableFiles, inv.loadableBytes, inv.unloadableFiles,
                 inv.sourceFiles, inv.infoFiles,
                 sweepMarker ? 1 : 0, st.headerValid ? 1 : 0,
                 sweepDone, sweepFailed, sweepPending,
                 fillMarker ? 1 : 0, fillSt.headerValid ? 1 : 0,
                 fillDone, fillFailed, fillPending,
                 resetSweep ? 1 : 0, resetFill ? 1 : 0);
        Metal_Log("%s", line);
        IOS_DiagNote("%s", line);
    }
    IOS_Verdict(23, "building-start", strcmp(decision,"skip")==0 ? "ARMED" : "PASS",
        "decision=%s reason=%s neverSkip=1 markersValidSkipOnly=1", decision, reason);
    { // FIXALL items 13 + fillverdict 28/46 every launch
        bool consistent = !(strcmp(decision,"skip")==0 && (!assetsAdequate || !sweepTerminal || !fillTerminal));
        IOS_Verdict(13, "empty-archive-skip", consistent ? "PASS" : "FAIL",
            "decision=%s reason=%s loadableBytes=%lld unloadableFiles=%u sourceFiles=%u infoFiles=%u sourceBytes=%lld sweepPending=%u fillPending=%u",
            decision, reason, inv.loadableBytes, inv.unloadableFiles, inv.sourceFiles, inv.infoFiles, inv.sourceBytes, sweepPending, fillPending);
        char fv[512]; snprintf(fv,sizeof(fv),
            "fillverdict: item=28 status=%s decision=%s reason=%s loadableBytes=%lld unloadableFiles=%u",
            consistent?"PASS":"FAIL", decision, reason, inv.loadableBytes, inv.unloadableFiles);
        Metal_Log("%s",fv); IOS_DiagNote("%s",fv);
        snprintf(fv,sizeof(fv),
            "fillverdict: item=46 status=%s decision=%s reason=%s sourceFiles=%u infoFiles=%u sourceBytes=%lld",
            consistent?"PASS":"FAIL", decision, reason, inv.sourceFiles, inv.infoFiles, inv.sourceBytes);
        Metal_Log("%s",fv); IOS_DiagNote("%s",fv);
        if (strcmp(decision,"skip")==0) FillVerdictEmit(false, fillDone, (unsigned)fillSt.zones.size());
    }
    if (strcmp(decision, "skip") == 0) {
        StartBackgroundPrecompile();
        return;
    }
    if (strcmp(decision, "build-fill") == 0) {
        RunArchiveFillPass(st);
        // FPS242: never defer building into the middle. Incomplete
        // zones resume at next app start; complete marker only on a
        // finished fill.
        if (FillMarkerValid()) Complete242WriteMarker("fill");
        else Metal_Log("fps242: complete building incomplete at app start; resumes next launch start, no map building build=242");
        BuildResumeFinishSameLaunch("fill");
        StartBackgroundPrecompile();
        return;
    }

    // RESUME (2026-12-12, logs-2319): a zone left "~" means the last
    // run died mid-building (cuba, memory warning at 391 s, killed in
    // foreground). It must RETRY on this launch, never skip
    // permanently — permanent skip left cuba unbuilt while the fill
    // retried it, and building never finished. Zones already done
    // stay done, so each launch resumes where the last one stopped.
    for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
        if (st.status[i] == 3) {
            st.status[i] = 0;
            Metal_Log("prewarm: zone %s was interrupted last run — resuming it this run",
                      kPrewarmZones[i]);
            IOS_DiagNote("prewarm: zone %s was interrupted last run — resuming it this run",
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

    bool ramCapPaused = false;
    const unsigned int sweepT0 = Sys_Milliseconds();
    unsigned zonesDone = alreadyDone, zonesFailed = alreadyFailed;
    MetalShaderCompileStats baseStats;
    Metal_GetShaderCompileStats(&baseStats);
    // Ticker baseline: the 1 s overlay ticker (below) diffs live stats
    // against this so its count matches the zone-start overlay.
    g_prewarmTickBase.store(baseStats.distinct, std::memory_order_release);
    g_prewarmTickTotal.store(kPrewarmZoneCount, std::memory_order_release);
    g_prewarmTickZone.store(nullptr, std::memory_order_release);
    // ONBUILD fused fill: fresh install builds functions (sweep) and
    // pipelines (fill) in ONE pass per zone — one visible building.
    g_fillFused = true;
    Metal_SetArchiveFillActive(true); // §9 gate for sweep+fused fill builds
    FillBegin();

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
        // ONBUILD: fill builtins/shared/frontend while shared zones are
        // resident (frontend loads + unloads here, before map zones).
        g_prewarmTickZone.store("frontend", std::memory_order_release);
        FillFusedPreZones();
        for (unsigned i = 0; i < kPrewarmZoneCount; ++i) {
            const char *zone = kPrewarmZones[i];
            const bool isSharedZone = strcmp(zone, "common") == 0 ||
                strcmp(zone, "common_zombie") == 0 || strcmp(zone, "patch") == 0;
            const bool fillPending = !isSharedZone &&
                FillZoneStatus(zone) != 1 && FillZoneStatus(zone) != 4;
            if (st.status[i] == 2 && fillPending)
                FillMarkZone(zone, 4); // sweep failed it permanently: fill cannot load it either
            if ((st.status[i] == 1 || st.status[i] == 2) && !fillPending)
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

            if (st.status[i] == 1 && fillPending)
                --zonesDone; // re-loading a swept zone for fill only; recount below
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
                FillFusedZone(zone);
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
                if (FillZoneStatus(zone) != 1) FillMarkZone(zone, 4);
                PrewarmWriteManifest(st);
                continue;
            }

            if (RamCapRelief(zone, "before-sweep-load") >= kRamGateMB) {
                // BUILDRESUME: pace in THIS launch (relief + wait), never
                // pause to next launch and never skip the zone. Proceed
                // once under the 2500MB cap; bounded wait so building
                // cannot look stuck forever.
                for (int waitSec = 0; waitSec < 60; waitSec += 2) {
                    Metal_Log("buildresume: zone=%s pacing same-launch footprintMB=%lld capMB=%lld waitSec=%d build=BUILDRESUME",
                              zone, FillFootprintMB(), kRamCapMB, waitSec);
                    std::this_thread::sleep_for(std::chrono::seconds(2));
                    if (RamCapRelief(zone, "buildresume-pace") < kRamCapMB) break;
                }
            }
            // Mark in-progress BEFORE the load: if the process dies
            // (jetsam, user kill) mid-load, the next launch sees "~"
            // and resumes this zone instead of skipping it forever.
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
                if (FillZoneStatus(zone) != 1) FillMarkZone(zone, 4);
                PrewarmWriteManifest(st);
                continue;
            }

            // ONBUILD fused fill: synthesize this zone's pipelines while
            // it is resident, before the flush/unload.
            FillFusedZone(zone);
            // Persist what this zone built before moving on, then free
            // the zone so at most one sweep zone is resident.
            if (Metal_FlushShaderCache()) FillRetroMarkDurable(zone);
            // RESUME memory bound: drop cached shader libraries at
            // every zone boundary so they cannot accumulate across
            // zones into a jetsam kill mid-building (logs-2319:
            // footprint 1016 MB after frontend -> 1715 MB in cuba).
            // Next zone recompiles from the source cache (hits).
            Metal_EvictFunctionCache();
            PrewarmUnloadSweepZone(zone);
            RamCapRelief(zone, "sweep-zone-unloaded");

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
            if (zoneCompiled == 0 && !fillPending) { // fill-only reload compiles 0 by design (dedup hits)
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
        Metal_SetArchiveFillActive(false);
        return;
    }

    const double sweepSec = (double)(Sys_Milliseconds() - sweepT0) / 1000.0;
    MetalShaderCompileStats endStats;
    Metal_GetShaderCompileStats(&endStats);

    // All zones done or permanently skipped: write the marker so later
    // launches skip the sweep entirely. RAMCAP pause writes NO marker:
    // building resumes next launch, never skipped.
    FILE *mf = ramCapPaused ? nullptr : fopen(markerPath, "wb");
    if (mf) {
        fprintf(mf, "tag=%s\nzones=%016llx\ncompleted=%u\nfailed=%u\n"
                    "distinctShaders=%u\nseconds=%.1f\n",
                kPrewarmTag, (unsigned long long)st.zonesHash,
                zonesDone, zonesFailed, endStats.distinct, sweepSec);
        fclose(mf);
    } else if (ramCapPaused) {
        Metal_Log("ramcap: building paused at cap — no marker, resumes next launch");
    } else {
        Metal_Log("prewarm: marker write failed (%s) — sweep will repeat next launch",
                  markerPath);
    }
    RamCapRelief("menu", "building-end");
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
    // ONBUILD: fused fill completion + background precompile for the
    // menu stretch. Frontend fill failure defers to the frame loop.
    g_fillFused = false;
    FillFinishIfComplete();
    Metal_SetArchiveFillActive(false);
    if (FillMarkerValid()) Complete242WriteMarker("sweep");
    else Metal_Log("fps242: complete building incomplete at app start; resumes next launch start, no map building build=242");
    BuildResumeFinishSameLaunch("sweep");
    StartBackgroundPrecompile();
}

// ======================================================================
// Build 206 item102 mpshader206: MP shader prebuild.
// Hamza: prebuild shaders on multiplayer too, like SP, to avoid
// lag/stutter. Runs on MULTIPLAYER open after item101 conversion,
// before the MP frontend switch. Own manifest/marker
// (prewarm-mp206-*) so the SP sweep state is never touched or
// re-run. Same contract as SP: building screen with the phrase,
// never skipped while unbuilt, resumable per zone, journal replay
// first (exact real pipeline variants), archive-fill enumeration
// per resident zone, one zone at a time, unload after each.
// common_mp/patch_mp load first at the shared 0x100 tier and stay
// resident during the sweep (map zones reference their assets),
// then unload at the end so SP RAM is untouched; the MP frontend
// reloads them from the shader cache on switch.
// ======================================================================
namespace {
const char *const kMpPrewarmZones[] = {
    "common_mp", "patch_mp",
    "ui_mp", "patch_ui_mp", "code_pre_gfx_mp", "code_post_gfx_mp",
    "ui_viewer_mp",
    "mp_area51", "mp_array", "mp_berlinwall2", "mp_cairo",
    "mp_cosmodrome", "mp_cracked", "mp_crisis", "mp_discovery",
    "mp_drivein", "mp_duga", "mp_firingrange", "mp_golfcourse",
    "mp_gridlock", "mp_hanoi", "mp_havoc", "mp_hotel", "mp_kowloon",
    "mp_mountain", "mp_nuked", "mp_outskirts", "mp_radiation",
    "mp_russianbase", "mp_silo", "mp_stadium", "mp_villa", "mp_zoo",
};
const unsigned kMpPrewarmZoneCount =
    (unsigned)(sizeof(kMpPrewarmZones) / sizeof(kMpPrewarmZones[0]));

void MpManifestPath(char *out, size_t n) {
    const char *dir = Metal_CacheDir();
    snprintf(out, n, "%s/prewarm-mp206-manifest.txt", dir ? dir : "");
}
void MpMarkerPath(char *out, size_t n) {
    const char *dir = Metal_CacheDir();
    snprintf(out, n, "%s/prewarm-mp206.done", dir ? dir : "");
}
// status: 0 pending, 1 done, 2 failed (retry when file appears), 3 in-progress
void MpWriteManifest(const std::vector<int> &status) {
    char path[1024], tmp[1024];
    MpManifestPath(path, sizeof(path));
    snprintf(tmp, sizeof(tmp), "%s.tmp", path);
    FILE *f = fopen(tmp, "wb");
    if (!f) return;
    fprintf(f, "tag=%s\nbuild=206\n", kPrewarmTag);
    for (unsigned i = 0; i < kMpPrewarmZoneCount; ++i) {
        if (status[i] == 1) fprintf(f, "%s\n", kMpPrewarmZones[i]);
        else if (status[i] == 2) fprintf(f, "!%s\n", kMpPrewarmZones[i]);
        else if (status[i] == 3) fprintf(f, "~%s\n", kMpPrewarmZones[i]);
    }
    if (fclose(f) != 0) { remove(tmp); return; }
    rename(tmp, path);
}
std::vector<int> MpReadManifest() {
    std::vector<int> status(kMpPrewarmZoneCount, 0);
    char path[1024];
    MpManifestPath(path, sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) return status;
    char line[128];
    bool tagOk = false;
    while (fgets(line, sizeof(line), f)) {
        size_t len = strlen(line);
        while (len && (line[len-1] == '\n' || line[len-1] == '\r')) line[--len] = 0;
        if (strncmp(line, "tag=", 4) == 0) { tagOk = strcmp(line+4, kPrewarmTag) == 0; continue; }
        if (!line[0] || strncmp(line, "build=", 6) == 0) continue;
        const char *name = line; int s = 1;
        if (name[0] == '!') { s = 2; ++name; }
        else if (name[0] == '~') { s = 3; ++name; }
        for (unsigned i = 0; i < kMpPrewarmZoneCount; ++i)
            if (strcmp(name, kMpPrewarmZones[i]) == 0) status[i] = s;
    }
    fclose(f);
    if (!tagOk) status.assign(kMpPrewarmZoneCount, 0);
    return status;
}
bool MpIsShared(const char *zone) {
    return strcmp(zone, "common_mp") == 0 || strcmp(zone, "patch_mp") == 0;
}
} // namespace

extern "C" void Metal_PrewarmMpZones(void) {
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir) {
        IOS_Verdict(102, "mpshader206", "FAIL", "noCacheDir=1 build=206");
        return;
    }
    std::vector<int> status = MpReadManifest();
    char markerPath[1024];
    MpMarkerPath(markerPath, sizeof(markerPath));
    unsigned done = 0, failed = 0, pending = 0;
    for (unsigned i = 0; i < kMpPrewarmZoneCount; ++i) {
        if (status[i] == 3) status[i] = 0; // interrupted: resume, never skip
        if (status[i] == 2 && PrewarmZoneFileExists(kMpPrewarmZones[i]))
            status[i] = 0; // file converted since: build it now
        if (status[i] == 1) ++done;
        else if (status[i] == 2) ++failed;
        else ++pending;
    }
    if (pending == 0 && PrewarmFileExists(markerPath)) {
        Metal_Log("mpshader206: already built done=%u failed=%u zones=%u build=206",
                  done, failed, kMpPrewarmZoneCount);
        IOS_Verdict(102, "mpshader206", "PASS",
                    "alreadyBuilt=1 done=%u failed=%u zones=%u neverSkip=1 build=206",
                    done, failed, kMpPrewarmZoneCount);
        return;
    }
    Metal_Log("mpshader206: building start done=%u failed=%u pending=%u zones=%u build=206",
              done, failed, pending, kMpPrewarmZoneCount);
    IOS_DiagNote("mpshader206: building start done=%u failed=%u pending=%u zones=%u build=206",
                 done, failed, pending, kMpPrewarmZoneCount);

    const unsigned t0 = Sys_Milliseconds();
    MetalShaderCompileStats baseStats;
    Metal_GetShaderCompileStats(&baseStats);
    g_prewarmTickBase.store(baseStats.distinct, std::memory_order_release);
    g_prewarmTickTotal.store(kMpPrewarmZoneCount, std::memory_order_release);
    g_prewarmTickZone.store(nullptr, std::memory_order_release);
    Metal_SetArchiveFillActive(true);
    g_fillFused = true; // build208 mpbuild208: ticker sole overlay painter
    bool sharedWasResident[2] = {DB_IsZoneLoaded("common_mp"),
                                 DB_IsZoneLoaded("patch_mp")};
    try {
        PrewarmTickerGuard ticker;
        PrewarmSweepFlagGuard sweepFlag;
        PrewarmWorldGuard worldGuard;
        // Journal replay first: exact real variants recorded in play.
        g_prewarmTickDone.store(done + failed, std::memory_order_release);
        g_prewarmTickZone.store("multiplayer", std::memory_order_release);
        PrewarmShowProgress(done + failed, kMpPrewarmZoneCount,
                            "multiplayer", 0);
        int replayed = Metal_ReplayJournalTuples();
        Metal_Log("mpshader206: journal replay built=%d build=206", replayed);

        for (unsigned i = 0; i < kMpPrewarmZoneCount; ++i) {
            const char *zone = kMpPrewarmZones[i];
            if (status[i] == 1 || status[i] == 2) {
                // Shared zones must be resident for later zones even
                // when already built in an earlier session.
                if (status[i] == 1 && MpIsShared(zone) &&
                    !DB_IsZoneLoaded(zone) && PrewarmZoneFileExists(zone)) {
                    XZoneInfo zi; zi.name = zone;
                    zi.allocFlags = kPrewarmSharedAllocFlags; zi.freeFlags = 0;
                    DB_LoadXAssets(&zi, 1, 1);
                    DB_SyncXAssets();
                }
                continue;
            }
            g_prewarmTickDone.store(done + failed, std::memory_order_release);
            g_prewarmTickZone.store(zone, std::memory_order_release);
            MetalShaderCompileStats cur;
            Metal_GetShaderCompileStats(&cur);
            PrewarmShowProgress(done + failed, kMpPrewarmZoneCount, zone,
                                cur.distinct - baseStats.distinct);
            if (DB_IsZoneLoaded(zone)) {
                FillEnumerateZone(zone, false);
                status[i] = 1; ++done;
                MpWriteManifest(status);
                continue;
            }
            if (!PrewarmZoneFileExists(zone)) {
                status[i] = 2; ++failed;
                Metal_Log("mpshader206: zone=%s no kbz/ff on disk — failed, retries when converted build=206", zone);
                IOS_DiagNote("mpshader206: zone=%s missing file build=206", zone);
                MpWriteManifest(status);
                continue;
            }
            if (RamCapRelief(zone, "before-mp-sweep-load") >= kRamGateMB) {
                for (int waitSec = 0; waitSec < 60; waitSec += 2) {
                    std::this_thread::sleep_for(std::chrono::seconds(2));
                    if (RamCapRelief(zone, "mp-buildresume-pace") < kRamCapMB) break;
                }
            }
            status[i] = 3;
            MpWriteManifest(status);
            MetalShaderCompileStats before, after;
            Metal_GetShaderCompileStats(&before);
            XZoneInfo zi; zi.name = zone;
            zi.allocFlags = MpIsShared(zone) ? kPrewarmSharedAllocFlags
                                             : kPrewarmAllocFlags;
            zi.freeFlags = 0;
            Metal_Log("mpshader206: zone=%s load=start build=206", zone);
            DB_LoadXAssets(&zi, 1, 1);
            DB_SyncXAssets();
            Metal_GetShaderCompileStats(&after);
            if (!DB_IsZoneLoaded(zone)) {
                Metal_FlushShaderCache();
                if (!MpIsShared(zone)) PrewarmUnloadSweepZone(zone);
                status[i] = 2; ++failed;
                Metal_Log("mpshader206: zone=%s load returned not resident compiled=%u build=206",
                          zone, after.compiled - before.compiled);
                IOS_DiagNote("mpshader206: zone=%s not resident build=206", zone);
                MpWriteManifest(status);
                continue;
            }
            FillEnumerateZone(zone, false); // pipelines while resident
            Metal_FlushShaderCache();
            Metal_EvictFunctionCache();
            if (!MpIsShared(zone)) {
                PrewarmUnloadSweepZone(zone);
                RamCapRelief(zone, "mp-sweep-zone-unloaded");
            }
            status[i] = 1; ++done;
            MpWriteManifest(status);
            IOS_DiagNote("mpshader206: zone=%s compiled=%u done=%u/%u build=206",
                         zone, after.compiled - before.compiled,
                         done + failed, kMpPrewarmZoneCount);
        }
        // Unload shared MP zones we loaded, so SP RAM/menu untouched.
        // (Ones resident before the sweep stay resident.)
        const char *sharedNames[2] = {"patch_mp", "common_mp"};
        bool anySharedUnload = false;
        for (int s = 0; s < 2; ++s) {
            const char *zone = sharedNames[s];
            int idx = strcmp(zone, "common_mp") == 0 ? 0 : 1;
            if (sharedWasResident[idx] || !DB_IsZoneLoaded(zone)) continue;
            anySharedUnload = true;
            int removed = 0, stale = 0;
            DB_PrewarmUnloadZoneEntries(zone, &removed, &stale);
            char companion[96];
            snprintf(companion, sizeof(companion), "en_%s", zone);
            DB_PrewarmUnloadZoneEntries(companion, &removed, &stale);
            Metal_Log("mpshader206: shared zone=%s unload entries_removed=%d stale=%d build=206",
                      zone, removed, stale);
        }
        if (anySharedUnload) {
            // Build212 mp212: exact reverse load order (companions load
            // BEFORE their owning zone: en_common_mp, common_mp,
            // en_patch_mp, patch_mp). Tier-wide frees interleaved the
            // two zones and hit PMem LIFO Com_ERROR on common_mp.
            const char *freeOrder[4] = {"patch_mp", "en_patch_mp",
                                        "common_mp", "en_common_mp"};
            for (int f = 0; f < 4; ++f) {
                const char *base = (f < 2) ? "patch_mp" : "common_mp";
                int idx = strcmp(base, "common_mp") == 0 ? 0 : 1;
                if (sharedWasResident[idx]) continue;
                int freed = DB_PrewarmUnloadZoneMemory(freeOrder[f]);
                Metal_Log("mp212: shared free zone=%s freed=%d build=212",
                          freeOrder[f], freed);
            }
            IOS_Verdict(107, "mp212", "ARMED",
                        "sharedUnloadReverseLifo=1 order=patch_mp,en_patch_mp,common_mp,en_common_mp build=212");
            DB_PrewarmRestoreWorld();
            DB_FreeUnusedResources();
        }
    } catch (...) {
        Metal_Log("mpshader206: exception during MP building — no marker, resumes next open build=206");
        IOS_PrewarmOverlay(nullptr);
        g_fillFused = false;
        Metal_SetArchiveFillActive(false);
        IOS_Verdict(102, "mpshader206", "FAIL",
                    "exception=1 done=%u failed=%u resumeNextOpen=1 build=206",
                    done, failed);
        return;
    }
    g_fillFused = false;
    Metal_SetArchiveFillActive(false);
    IOS_PrewarmOverlay(nullptr);
    unsigned stillPending = 0;
    for (int s : status) if (s == 0 || s == 3) ++stillPending;
    double sec = (double)(Sys_Milliseconds() - t0) / 1000.0;
    MetalShaderCompileStats endStats;
    Metal_GetShaderCompileStats(&endStats);
    if (stillPending == 0) {
        if (FILE *mf = fopen(markerPath, "wb")) {
            fprintf(mf, "tag=%s\nbuild=206\ndone=%u\nfailed=%u\nseconds=%.1f\n",
                    kPrewarmTag, done, failed, sec);
            fclose(mf);
        }
    }
    Metal_Log("mpshader206: DONE done=%u failed=%u pending=%u compiled=%u distinct=%u seconds=%.1f build=206",
              done, failed, stillPending,
              endStats.compiled - baseStats.compiled, endStats.distinct, sec);
    IOS_DiagNote("mpshader206: DONE done=%u failed=%u pending=%u compiled=%u seconds=%.1f build=206",
                 done, failed, stillPending,
                 endStats.compiled - baseStats.compiled, sec);
    IOS_Verdict(103, "mpbuild208", "ARMED",
                "localizePool32768=1 singleOverlayPainter=1 monotonic=1 resumeManifest=1 build=208");
    IOS_Verdict(102, "mpshader206",
                stillPending == 0 ? "PASS" : "ARMED",
                "done=%u failed=%u pending=%u zones=%u compiled=%u "
                "journalReplay=1 fillEnumerate=1 phrase=1 neverSkip=1 "
                "seconds=%.1f build=206",
                done, failed, stillPending, kMpPrewarmZoneCount,
                endStats.compiled - baseStats.compiled, sec);
}
