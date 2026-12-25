// Load prelinked 64-bit zones and construct their runtime assets.
#include "db_kbz.h"
#include "db_kbz_storage.h"
#include "db_kbz_weapons.h"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <cstdlib>
#include <algorithm>
#include <utility>
#include <vector>
#include <atomic>
#include <chrono>
#include <bit>
#include <condition_variable>
#include <mutex>
#include <thread>

#include <database/database.h>
#include <bgame/bg_weapons.h>
#include <database/db_assetnames.h>
#include <database/db_registry.h>
#include <qcommon/common.h>
#include <universal/q_shared.h>
#include <universal/com_memory.h>
#include <gfx_d3d/r_material.h>
#include <gfx_d3d/r_image.h>
#include <gfx_d3d/r_init.h>
#include <gfx_d3d/r_dvars.h>
#include <gfx_d3d/rb_resource.h>
#include <gfx_d3d/r_image_load_obj.h>
#include <database/db_file_load.h>
#include <sound/snd_bank.h>
#include <ui/ui_shared.h>
#include <gfx_d3d/r_bsp.h>
#include <gfx_d3d/r_buffers.h>
extern volatile int g_totalSize;
extern volatile unsigned int g_loadedSize;
extern int g_trackLoadProgress;
#include <clientscript/cscr_stringlist.h>
#if defined(__APPLE__)
#include <malloc/malloc.h>
#include <unistd.h>
extern "C" unsigned long long IOS_RamCapCleanNow(const char *phase);
extern "C" void IOS_CampMemMB(unsigned long long*,unsigned long long*);
extern "C" void *IOS_PoolPush(void); extern "C" unsigned IOS_PoolPop(void *); /*MEMFIX*/
#endif


static void kbzProgress(size_t completed, size_t total)
{
    if (!g_trackLoadProgress || total < 0x100000) return;
    constexpr size_t unit = 0x40000;
    if (!completed) {
        g_totalSize = int((total + unit - 1) / unit);
        g_loadedSize = 0;
    } else {
        g_loadedSize = unsigned(completed == total ? (total + unit - 1) / unit : completed / unit);
    }
}

// Zone storage currently attached to an XZone, for DB_KbzOwnsAddress.
static std::mutex s_storageLock;
static std::vector<const KbzStorage *> s_storages;

bool DB_KbzOwnsAddress(const void *address)
{
    const uintptr_t p = reinterpret_cast<uintptr_t>(address);
    std::lock_guard<std::mutex> lock(s_storageLock);
    for (const KbzStorage *storage : s_storages)
        for (unsigned i = 0; i < storage->blockCount; ++i)
        {
            const uintptr_t base = reinterpret_cast<uintptr_t>(storage->blocks[i]);
            if (storage->blocks[i] && p >= base && p - base < storage->sizes[i])
                return true;
        }
    return false;
}

void DB_FreeKbz(XZone *zone)
{
    if (zone->kbz)
    {
        std::lock_guard<std::mutex> lock(s_storageLock);
        s_storages.erase(std::remove(s_storages.begin(), s_storages.end(), zone->kbz), s_storages.end());
    }
    DB_FreeKbzStorage(zone->kbz);
    zone->kbz = nullptr;
}
static XAssetHeader registerAsset(XAssetType type, XAssetHeader h)
{
    if (type == ASSET_TYPE_IMAGE)
        RB_Resource_Flush();
    if (type == ASSET_TYPE_CLIPMAP)
        type = ASSET_TYPE_CLIPMAP_PVS;

    XAssetHeader given = h;
    XAssetHeader added = DB_AddXAsset(type, h);

    switch (type) {
    case ASSET_TYPE_SOUND:
        SND_AddBank(added.sound);
        break;
    case ASSET_TYPE_SOUND_PATCH:
        SND_AddPatch(added.soundPatch);
        break;
    case ASSET_TYPE_MENU:
        if (given.menu)
            for (int i = 0; i < given.menu->itemCount; ++i)
                if (given.menu->items[i])
                    given.menu->items[i]->parent = added.menu;
        break;
    default:
        break;
    }
    return added;
}
struct KbzPendingFile {
    KbzImageFileData file;
    int  externalDataSize;
    bool read;
};
struct KbzBuildCtx {
    uint8_t *const *block;
    const uint32_t *blockSize;
    uint32_t        nblk;
    std::vector<std::pair<const void *, GfxImage *>> builtLoadDefs;
    std::vector<GfxImage *> pendingImages;
    std::vector<KbzPendingFile> pendingFiles;
    std::vector<std::pair<GfxImage *, GfxImage *>> pendingDuplicates;
    size_t   pendingFileBytes = 0;
    unsigned imagesBuilt = 0;

    bool inBlocks(const void *ptr) const
    {
        const uint8_t *b = (const uint8_t *)ptr;
        if (!b) return false;
        for (uint32_t i = 0; i < nblk; ++i)
            if (block[i] && b >= block[i] && b < block[i] + blockSize[i])
                return true;
        return false;
    }
};
typedef unsigned (*KbzAssetBuilder)(XAssetHeader, KbzBuildCtx &);

struct KbzBuildStep {
    XAssetType     type;
    KbzAssetBuilder build;
    const char    *what;   // plural noun, for the summary line
};
struct KbzRegistered {
    XAssetType   type;
    XAssetHeader header;
};

static void fixFrostShader(MaterialPixelShader &shader)
{
    auto &loadDef = shader.prog.loadDef;
    if (!shader.name || std::strcmp(shader.name, "pimp_shader_sw4_2d_frost_2474efee.hlsl") != 0
        || loadDef.programSize != 187 || !loadDef.program)
        return;

    DWORD *code = loadDef.program;
    constexpr DWORD frostConstant[] = {0x05000051, 0xa00f0001, 0x3c23d70a, 0, 0, 0};
    constexpr DWORD gradientLength[] = {0x0400005a, 0x80080001, 0x80e80001, 0x80e80001, 0xa0550001};
    if (code[0] == 0xffff0300
        && std::memcmp(code + 83, frostConstant, sizeof(frostConstant)) == 0
        && std::memcmp(code + 153, gradientLength, sizeof(gradientLength)) == 0)
        code[86] = std::bit_cast<DWORD>(1.0e-20f);
}

static unsigned buildTechniqueSet(XAssetHeader h, KbzBuildCtx &)
{
    MaterialTechniqueSet *techSet = h.techniqueSet;
    if (!techSet) return 0;

    unsigned built = 0;
    for (unsigned t = 0; t < ARRAY_COUNT(techSet->techniques); ++t) {
        MaterialTechnique *tech = techSet->techniques[t];
        if (!tech) continue;
        for (unsigned pass_i = 0; pass_i < tech->passCount; ++pass_i) {
            MaterialPass *pass = &tech->passArray[pass_i];

            if (pass->vertexShader && !pass->vertexShader->prog.vs) {
                Load_CreateMaterialVertexShader(&pass->vertexShader->prog.loadDef,
                                                pass->vertexShader);
                // LOADFIX: count only shaders that actually got a prog —
                // in archive-only mode (deferred warm-up) a miss is
                // SKIPPED, prog stays unset, and counting the attempt
                // would report "built 2121" while 0 compiled. The next
                // call retries it (the !prog guard above), so a skip
                // costs nothing but honesty here.
                if (pass->vertexShader->prog.vs) ++built;
            }
            if (pass->pixelShader && !pass->pixelShader->prog.ps) {
                fixFrostShader(*pass->pixelShader);
                Load_CreateMaterialPixelShader(&pass->pixelShader->prog.loadDef,
                                               pass->pixelShader);
                if (pass->pixelShader->prog.ps) ++built;
            }
            if (pass->vertexDecl && !pass->vertexDecl->isLoaded) {
                Load_BuildVertexDecl(&pass->vertexDecl);
                ++built;
            }
        }
    }
    return built;
}

// WHITEFIX: build the technique sets of all currently-loaded assets.
// Called on a marker-valid launch (sweep skipped) so the frontend's +
// builtin materials' shaders compile at startup instead of on demand.
// The sweep never covers them: the `frontend` zone is not in
// kPrewarmZones (assumed "already loaded, so already compiled"), and the
// builtin materials ("white" -> rgp.whiteMaterial, "cinematic" ->
// rgp.cinematicMaterial) are not in any zone file at all — they are
// created by Material_LoadBuiltIn. But loading a zone does not compile
// its shaders; they compile lazily on first use (R_NxCreateShaderLate),
// and the frontend is RELOADED when the menu appears (SP map command:
// map frontend), which creates new shader objects that must compile
// again. On a marker-valid launch that meant the frontend's 2121 shaders
// compiled on demand (64.6 s in a 68 s session, draws=0, white screen).
// This enumerates every loaded technique set and (re)builds it —
// buildTechniqueSet only creates shaders whose prog is not yet set, so
// already-compiled ones are a cheap no-op. Returns the number of
// shader/vertex-decl objects built. Fail-open: a build failure is
// logged by the shader path, never fatal here.
// Forward declaration (defined in metal_factory.mm; declared in
// ios/metal/metal_internal.h, which this .cpp does not include).
void Metal_Log(const char *fmt, ...);
namespace {
KbzBuildCtx s_warmupCtx{};
struct WarmupCount { unsigned visited = 0; unsigned built = 0; };
void __cdecl BuildLoadedTechniqueSetTrampoline(XAssetHeader h, void *inData) {
    WarmupCount *c = static_cast<WarmupCount *>(inData);
    ++c->visited;
    c->built += buildTechniqueSet(h, s_warmupCtx);
}
void __cdecl CountTechniqueSetTrampoline(XAssetHeader h, void *inData) {
    (void)h;
    ++*static_cast<unsigned *>(inData);
}
// One-build archive fill (§3/§8.3): per-material trampoline — build the
// material's technique set first (progs + vertex decls), then hand the
// Material* to the fill callback. Declared in db_kbz.h.
struct ArchiveFillEnumCtx {
    DB_ArchiveFillMaterialCallback callback;
    void *ctx;
    unsigned visited = 0;
};
void __cdecl ArchiveFillMaterialTrampoline(XAssetHeader h, void *inData) {
    ArchiveFillEnumCtx *c = static_cast<ArchiveFillEnumCtx *>(inData);
    Material *material = h.material;
    if (!material)
        return;
    if (material->techniqueSet) {
        XAssetHeader techHeader;
        techHeader.techniqueSet = material->techniqueSet;
        buildTechniqueSet(techHeader, s_warmupCtx);
    }
    ++c->visited;
    c->callback(material, c->ctx);
}
} // namespace

// (Linkage note: plain C++ here AND in the metal_prewarm.mm declaration.
// The first WHITEFIX attempt used extern "C" on both sides and the link
// failed -- the metal_prewarm.mm reference came out C++-mangled despite
// its extern "C" declaration. Plain C++ on both sides matches, like
// every other DB_ helper in metal_prewarm.mm.)
unsigned DB_BuildLoadedTechniqueSets(void) {
    WarmupCount c;
    DB_EnumXAssets(ASSET_TYPE_TECHNIQUE_SET, BuildLoadedTechniqueSetTrampoline, &c, false);
    // LOADFIX: log the VISITED count too — a "built 0" with "visited 0"
    // means the frontend is not loaded yet (no technique sets in the
    // hash), not that the warm-up is broken; a "built 0" with
    // "visited >0" means everything was already compiled.
    Metal_Log("whitefix: warm-up visited %u technique sets, built %u shader/vertex-decl objects from loaded technique sets", c.visited, c.built);
    return c.built;
}

// LOADFIX: count the technique sets currently registered in the DB
// hash. The deferred marker-valid warm-up uses this to tell "the
// frontend is not loaded yet" (0 sets) from "the frontend is loaded"
// (>0 sets) — without it a 0-built warm-up is ambiguous.
unsigned DB_CountLoadedTechniqueSets(void) {
    unsigned count = 0;
    DB_EnumXAssets(ASSET_TYPE_TECHNIQUE_SET, CountTechniqueSetTrampoline, &count, false);
    return count;
}

// One-build archive fill (§3/§8.3): enumerate MATERIALS (not technique
// sets) — a Material carries techniqueSet AND stateBitsTable/
// stateBitsEntry[130], the exact per-pass blend/write-mask synthesis
// needs. Each material's technique set is built before the callback
// sees it (see ArchiveFillMaterialTrampoline). Only materials whose
// zone is currently loaded are visited; the fill pass calls this once
// per resident zone (plus once for the already-loaded builtins/
// frontend). Returns materials handed to the callback.
unsigned DB_EnumerateMaterialsForArchiveFill(DB_ArchiveFillMaterialCallback callback, void *ctx) {
    if (!callback)
        return 0;
    ArchiveFillEnumCtx c;
    c.callback = callback;
    c.ctx = ctx;
    DB_EnumXAssets(ASSET_TYPE_MATERIAL, ArchiveFillMaterialTrampoline, &c, false);
    return c.visited;
}

static const size_t   kFileBatchBytes  = 16u << 20; // RAMTRICKS5 pace: 32->16 MB batches, same textures
static const unsigned kFileBatchImages = 16; // RAMTRICKS5 pace: 32->16 images

static const unsigned kReaderThreads = 2;

static const size_t   kBackgroundBatchBytes  = 4u << 20;
static const unsigned kBackgroundBatchImages = 4;
static const unsigned kBackgroundReaderThreads = 1;

static bool loadingBehindMenu()
{
#ifdef KISAK_SP
    return false;
#else
    return Sys_KbzBackgroundLoading();
#endif
}

namespace {
class KbzImageReadPool {
public:
    void read(KbzPendingFile *files, size_t count, unsigned helpers)
    {
        std::lock_guard<std::mutex> readLock(m_readMutex);
        {
            std::unique_lock<std::mutex> lock(m_mutex);
            if (m_stopping) {
                lock.unlock();
                for (size_t i = 0; i < count; ++i)
                    files[i].read = Image_Kbz_ReadFileAnyThread(files[i].file.image, &files[i].file);
                return;
            }
            if (m_threads.empty())
                for (unsigned i = 0; i < kReaderThreads; ++i)
                    m_threads.emplace_back(&KbzImageReadPool::worker, this, i);
            m_files = files;
            m_count = count;
            m_helpers = helpers;
            m_next.store(0);
            m_busy = unsigned(m_threads.size());
            m_inflight = true;
            ++m_generation;
        }
        m_wake.notify_all();
        take();
        std::unique_lock<std::mutex> lock(m_mutex);
        m_done.wait(lock, [this] { return m_busy == 0; });
        m_files = nullptr;
        m_count = 0;
        m_inflight = false;
        lock.unlock();
        m_done.notify_all();
    }

    void stop()
    {
        std::lock_guard<std::mutex> stopLock(m_stopMutex);
        {
            std::unique_lock<std::mutex> lock(m_mutex);
            m_stopping = true;
            m_done.wait(lock, [this] { return !m_inflight; });
            m_quit = true;
        }
        m_wake.notify_all();
        for (std::thread &thread : m_threads)
            thread.join();
        m_threads.clear();
    }

private:
    void take()
    {
        for (size_t i; (i = m_next.fetch_add(1)) < m_count; )
            m_files[i].read = Image_Kbz_ReadFileAnyThread(m_files[i].file.image, &m_files[i].file);
    }
    void worker(unsigned index)
    {
        uint64_t seen = 0;
        for (;;) {
            bool active;
            {
                std::unique_lock<std::mutex> lock(m_mutex);
                m_wake.wait(lock, [&] { return m_generation != seen || m_quit; });
                if (m_quit)
                    return;
                seen = m_generation;
                active = index < m_helpers;
            }
            if (active)
                take();
            std::lock_guard<std::mutex> lock(m_mutex);
            if (--m_busy == 0)
                m_done.notify_all();
        }
    }

    std::mutex m_readMutex, m_stopMutex, m_mutex;
    std::condition_variable m_wake, m_done;
    std::vector<std::thread> m_threads;
    KbzPendingFile *m_files = nullptr;
    size_t m_count = 0;
    unsigned m_helpers = 0;
    bool m_stopping = false, m_quit = false, m_inflight = false;
    std::atomic<size_t> m_next{0};
    unsigned m_busy = 0;
    uint64_t m_generation = 0;
};
KbzImageReadPool &imageReadPool()
{
    static KbzImageReadPool &pool = *new KbzImageReadPool;
    return pool;
}
}

void DB_KbzStopReaders()
{
    imageReadPool().stop();
}

static thread_local KbzBuildCtx *s_imageBatch = nullptr;

void DB_KbzAbortImageBatch()
{
    KbzBuildCtx *ctx = s_imageBatch;
    s_imageBatch = nullptr;
    if (!ctx)
        return;
    for (KbzPendingFile &pending : ctx->pendingFiles)
        Image_Kbz_FreeFileData(&pending.file);
    ctx->pendingFiles.clear();
    ctx->pendingImages.clear();
    ctx->pendingDuplicates.clear();
    ctx->builtLoadDefs.clear();
    ctx->pendingFileBytes = 0;
}


//357 camp357: camp356 FAIL undone357 (pressure-only paced=0 at last
//sample, temple Continue fp2095 avail2 jetsam; root convert336 BC 3x).
//Undo pressure-only trigger exactly: pace eligible uploads
//UNCONDITIONALLY in load/restore windows (uploads only occur there),
//4MB acc -> 10ms sleep, protected menu/hud/loadscreen/preview never
//paced/freed, never skip, no quality cut. Flush counters every 2s
//from pace path so a kill cannot eat engagement verdict.
extern "C" void IOS_DiagNote(const char*,...);
static unsigned g_camp357PacedFile=0,g_camp357PacedLoad=0,g_camp357ExclProtected=0,g_camp357ExclNoName=0,g_camp357Sleeps=0,g_camp357PaceMs=0,g_camp357Small=0,g_camp357Eligible=0,g_camp357Flush=0;
static unsigned long long g_camp357MaxFp=0,g_camp357MinAvail=~0ULL,g_camp357PacedMB=0;
static char g_camp357LastPaced[64]="";static char g_camp357LastExcl[64]="";
static bool camp357Eligible(const GfxImage*im,bool count){if(!im||!im->name||!im->name[0]){if(count){g_camp357ExclNoName++;snprintf(g_camp357LastExcl,sizeof(g_camp357LastExcl),"%s","(noname)");}return false;}static const char*prot[]={"menu","hud","loadscreen","preview"};for(auto p:prot)if(I_stristr(im->name,p)){if(count){g_camp357ExclProtected++;snprintf(g_camp357LastExcl,sizeof(g_camp357LastExcl),"%s",im->name);}return false;}return true;}
static void camp357Mem(){unsigned long long fp=0,av=9999;IOS_CampMemMB(&fp,&av);if(fp>g_camp357MaxFp)g_camp357MaxFp=fp;if(av<g_camp357MinAvail)g_camp357MinAvail=av;}
static void camp357Pace(const GfxImage*im,long long bytes,int path){if(!camp357Eligible(im,true))return;g_camp357Eligible++;static thread_local size_t acc=0;static thread_local int64_t lastFlush=0;long long b=bytes;if(b<=0&&im)b=(long long)im->width*im->height;acc+=b>0?size_t(b):0;int64_t now=std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();if(now-lastFlush>=2000){lastFlush=now;camp357Mem();g_camp357Flush++;IOS_DiagNote("camp357flush: pacedFile=%u pacedLoad=%u eligible=%u exclProtected=%u sleeps=%u paceMs=%u pacedMB=%llu maxFp=%llu minAvail=%llu lastPaced=%s build=357",g_camp357PacedFile,g_camp357PacedLoad,g_camp357Eligible,g_camp357ExclProtected,g_camp357Sleeps,g_camp357PaceMs,g_camp357PacedMB,g_camp357MaxFp,g_camp357MinAvail==~0ULL?0:g_camp357MinAvail,g_camp357LastPaced);}if(acc<(4u<<20))return;acc=0;if(path)g_camp357PacedLoad++;else g_camp357PacedFile++;g_camp357PacedMB+=4;snprintf(g_camp357LastPaced,sizeof(g_camp357LastPaced),"%s",im->name);malloc_zone_pressure_relief(nullptr,64u<<20);usleep(10*1000);g_camp357Sleeps++;g_camp357PaceMs+=10;}
extern "C" void Camp357Counts(unsigned*o,unsigned long long*m,char*lastPaced,int np,char*lastExcl,int ne){o[0]=g_camp357PacedFile;o[1]=g_camp357PacedLoad;o[2]=g_camp357ExclProtected;o[3]=g_camp357ExclNoName;o[4]=g_camp357Sleeps;o[5]=g_camp357PaceMs;o[6]=g_camp357Small;o[7]=g_camp357Eligible;o[8]=g_camp357Flush;m[0]=g_camp357MaxFp;m[1]=g_camp357MinAvail==~0ULL?0:g_camp357MinAvail;m[2]=g_camp357PacedMB;if(lastPaced&&np>0)snprintf(lastPaced,np,"%s",g_camp357LastPaced);if(lastExcl&&ne>0)snprintf(lastExcl,ne,"%s",g_camp357LastExcl);}
static void flushImages(KbzBuildCtx &ctx)
{
#if defined(__APPLE__)
    // BLACKFIX (logs-1520): pace image batches only when footprint is
    // already in the danger zone (>=2200 MB). Working phones below the
    // gate are untouched; above it, return freed staging pages and give
    // the compressor a bounded moment before the next batch. Bounded
    // (max ~500 ms per batch) so loading/building can never get stuck.
    if (!ctx.pendingFiles.empty() && IOS_RamCapCleanNow("blackfix-image") >= 2200) {
        for (int i = 0; i < 10 && IOS_RamCapCleanNow("blackfix-image") >= 2200; ++i) {
            malloc_zone_pressure_relief(nullptr, 64u << 20);
            usleep(50 * 1000);
        }
    }
#endif
    if (!ctx.pendingFiles.empty())
        imageReadPool().read(ctx.pendingFiles.data(), ctx.pendingFiles.size(),
                             loadingBehindMenu() ? kBackgroundReaderThreads : kReaderThreads);
    s_imageBatch = &ctx;
    if (!ctx.pendingFiles.empty()) {
        for (size_t i = 0; i < ctx.pendingFiles.size(); ++i) {
            KbzPendingFile &pending = ctx.pendingFiles[i];
            if (!pending.read && !Image_Kbz_ReadFile(pending.file.image, &pending.file)) {
                for (size_t j = 0; j < ctx.pendingFiles.size(); ++j)
                    Image_Kbz_FreeFileData(&ctx.pendingFiles[j].file);
                GfxImage *image = pending.file.image;
                ctx.pendingFiles.clear();
                ctx.pendingImages.clear();
                ctx.pendingFileBytes = 0;
                Com_Error(ERR_DROP, "Couldn't load image '%s'\n", image->name);
                return;
            }
            DB_LoadedExternalData(pending.externalDataSize);
        }
        for (size_t i = 0; i < ctx.pendingFiles.size(); ++i) {
            camp357Pace(ctx.pendingFiles[i].file.image,ctx.pendingFiles[i].externalDataSize,0);
            Image_Kbz_LockImageLoad(true); Sys_KbzHoldDeviceLock(true);
            void *iosPool = IOS_PoolPush();
            Image_Kbz_CreateFromFileData(&ctx.pendingFiles[i].file);
            IOS_PoolPop(iosPool);
            Sys_KbzHoldDeviceLock(false); Image_Kbz_LockImageLoad(false);
        }
        ctx.pendingFiles.clear();
        ctx.pendingFileBytes = 0;
    }
    for (size_t i = 0; i < ctx.pendingImages.size(); ++i) {
        GfxImage *image = ctx.pendingImages[i];
        if (!image->texture.basemap)
            continue;
        if (!Sys_KbzIsTexture(image->texture.basemap)) {
            Com_Error(ERR_DROP, "KBZ: image '%s' upload returned a non-texture %p\n",
                      image->name, (void *)image->texture.basemap);
            return;
        }
        ++ctx.imagesBuilt;
    }
    ctx.pendingImages.clear();
    s_imageBatch = nullptr;
}
static void finishImages(KbzBuildCtx &ctx)
{
    flushImages(ctx);
    for (size_t i = 0; i < ctx.pendingDuplicates.size(); ++i)
        if (R_DuplicateTexture(ctx.pendingDuplicates[i].first, ctx.pendingDuplicates[i].second))
            ++ctx.imagesBuilt;
    ctx.pendingDuplicates.clear();
}
static bool queueFileImage(GfxImage *image, KbzBuildCtx &ctx)
{
    if (image->texture.loadDef->resourceSize || image->category != 3
        || !r_loadForRenderer || !r_loadForRenderer->current.enabled)
        return false;

    image->texture.basemap = 0;
    image->delayLoadPixels = 0;
    const int externalDataSize = image->cardMemory.platform[0];
    image->cardMemory.platform[0] = 0;
    image->cardMemory.platform[1] = 0;
    KbzPendingFile pending = {};
    pending.file.image = image;
    pending.externalDataSize = externalDataSize;
    ctx.pendingFiles.push_back(pending);
    ctx.pendingImages.push_back(image);
    // RAMTRICKS5: unknown accounted size (<=0) must flush now, not
    // silently disengage the byte cap.
    ctx.pendingFileBytes += externalDataSize > 0 ? size_t(externalDataSize)
                                                 : (kFileBatchBytes + 1);
    const bool behindMenu = loadingBehindMenu();
    const bool small357 = behindMenu || camp357Eligible(image,false);
    if(small357&&!behindMenu)g_camp357Small++;
    if (ctx.pendingFileBytes >= (small357 ? kBackgroundBatchBytes : kFileBatchBytes)
        || ctx.pendingFiles.size() >= (small357 ? kBackgroundBatchImages : kFileBatchImages))
        flushImages(ctx);
    return true;
}
static void queueImage(XAssetHeader h, KbzBuildCtx &ctx)
{
    GfxImage *image = h.image;
    if (!image)
        return;

    const void *loadDef = image->texture.loadDef;
    if (!ctx.inBlocks(loadDef))
        return;
    if (r_loadForRenderer && r_loadForRenderer->current.enabled && !dx.device) {
        Com_Error(ERR_DROP, "KBZ: cannot upload image '%s': no D3D device\n", image->name);
        return;
    }
    for (size_t i = 0; i < ctx.builtLoadDefs.size(); ++i)
        if (ctx.builtLoadDefs[i].first == loadDef) {
            ctx.pendingDuplicates.push_back(std::make_pair(image, ctx.builtLoadDefs[i].second));
            return;
        }
    ctx.builtLoadDefs.push_back(std::make_pair(loadDef, image));
    if (queueFileImage(image, ctx))
        return;
    camp357Pace(image, image->baseSize ? (long long)image->baseSize : (long long)image->cardMemory.platform[0], 1);
    const bool holdDevice = image->texture.loadDef->resourceSize != 0 || image->category == 5;
    if (holdDevice)
        Sys_KbzHoldDeviceLock(true);
#if defined(__APPLE__)
    { void *iosPool = IOS_PoolPush(); Load_Texture(&image->texture, image); IOS_PoolPop(iosPool); } /*MEMFIX*/
#else
    Load_Texture(&image->texture, image);
#endif
    if (holdDevice)
        Sys_KbzHoldDeviceLock(false);
    ctx.pendingImages.push_back(image);
    if (ctx.pendingImages.size() >= 16) flushImages(ctx); /*MEMFIX bound non-file path*/
}
static unsigned buildGfxWorld(XAssetHeader h, KbzBuildCtx &)
{
    GfxWorld *world = h.gfxWorld;
    if (!world)
        return 0;
    GfxWorldDraw *draw = &world->draw;
    unsigned built = 0;
    if (draw->vd.vertices && draw->vertexCount && !draw->vd.worldVb) {
        Load_VertexBuffer(&draw->vd.worldVb, (unsigned char *)draw->vd.vertices,
                          (int)(sizeof(GfxWorldVertex) * draw->vertexCount));
        built += draw->vd.worldVb != 0;
    }
    if (draw->vld.data && draw->vertexLayerDataSize && !draw->vld.layerVb) {
        Load_VertexBuffer(&draw->vld.layerVb, draw->vld.data, (int)draw->vertexLayerDataSize);
        built += draw->vld.layerVb != 0;
    }
    return built;
}

static const KbzBuildStep kBuildSteps[] = {
    { ASSET_TYPE_TECHNIQUE_SET, buildTechniqueSet, "shader/vertex-decl objects" },
    { ASSET_TYPE_GFXWORLD,      buildGfxWorld,     "world vertex buffers" },
};
static void buildRuntimeObjects(const char *path,
                                const std::vector<KbzRegistered> &registered,
                                KbzBuildCtx &ctx)
{
    for (unsigned step = 0; step < ARRAY_COUNT(kBuildSteps); ++step) {
        const KbzBuildStep *bs = &kBuildSteps[step];
        unsigned built = 0, visited = 0;

        for (size_t i = 0; i < registered.size(); ++i) {
            if (registered[i].type != bs->type) continue;
            built += bs->build(registered[i].header, ctx);
            ++visited;
        }

        if (visited)
            Com_Printf(16, "KBZ: '%s' built %u %s over %u assets of type %d\n",
                       path, built, bs->what, visited, (int)bs->type);
    }
}
static void auditMaterialImages(const char *path, const std::vector<KbzRegistered> &registered,
                                KbzBuildCtx &ctx)
{
    unsigned checked = 0, bad = 0;
    for (size_t i = 0; i < registered.size(); ++i) {
        if (registered[i].type != ASSET_TYPE_MATERIAL)
            continue;
        Material *m = registered[i].header.material;
        if (!m || !m->textureTable)
            continue;
        for (unsigned t = 0; t < m->textureCount; ++t) {
            const MaterialTextureDef *td = &m->textureTable[t];
            if (td->semantic == 11)   // water: u.water, not an image
                continue;
            GfxImage *img = td->u.image;
            if (!img)
                continue;
            ++checked;
            const void *tex = img->texture.basemap;
            if (!tex || Sys_KbzIsTexture(tex))
                continue;
            if (++bad <= 12)
                printf("[kbz] audit '%s': material '%s' texture %u image '%s' holds %p, not a "
                       "texture | image is %s, what it holds is %s\n",
                       path, m->info.name ? m->info.name : "?", t,
                       img->name ? img->name : "?", tex,
                       ctx.inBlocks(img) ? "a BLOCK copy" : "a pool entry",
                       ctx.inBlocks(tex) ? "in this zone's blocks" : "outside this zone");
        }
    }
    printf("[kbz] audit '%s': %u material textures checked, %u not textures\n",
           path, checked, bad);
    fflush(stdout);
}
struct KbzImageAudit { unsigned checked = 0, bad = 0; };

static void auditDatabaseImage(XAssetHeader h, void *data)
{
    KbzImageAudit &audit = *static_cast<KbzImageAudit *>(data);
    const GfxImage *image = h.image;
    if (!image) return;
    ++audit.checked;
    if (image->texture.basemap && !Sys_KbzIsTexture(image->texture.basemap)) {
        if (++audit.bad <= 16)
            Com_PrintError(10, "[kbz] invalid image after overrides: '%s' texture=%p\n",
                           image->name, (void *)image->texture.basemap);
    }
}

void DB_KbzValidateImages()
{
    KbzImageAudit audit;
    DB_EnumXAssets(ASSET_TYPE_IMAGE, auditDatabaseImage, &audit, true);
    Com_Printf(16, "[kbz] image check after overrides: %u entries, %u invalid\n",
               audit.checked, audit.bad);
    if (audit.bad)
        Com_Error(ERR_DROP, "KBZ: %u unbuilt images after zone overrides; see kisakblack.log\n", audit.bad);
}
class AssetSlots
{
public:
    void collect(const uint8_t *assetTable, const uint8_t *end, uint32_t assetCount,
                 const uint8_t *relocTable, uint32_t relocCount,
                 uint8_t *block[], const uint32_t blockSize[], uint32_t nblk)
    {
        std::vector<const void *> headers;
        const uint8_t *p = assetTable;
        for (uint32_t i = 0; i < assetCount && p + 9 <= end; ++i) {
            p += 4;                             // type: every type moves, so it does not matter
            uint8_t  ab = *p++; uint32_t ao; memcpy(&ao, p, 4); p += 4;
            if (ab < nblk && block[ab] && ao < blockSize[ab])
                headers.push_back(block[ab] + ao);
        }
        if (headers.empty())
            return;
        std::sort(headers.begin(), headers.end());

        p = relocTable;
        for (uint32_t i = 0; i < relocCount && p + 10 <= end; ++i) {
            uint8_t  sb = *p++; uint32_t so; memcpy(&so, p, 4); p += 4;
            uint8_t  tb = *p++; uint32_t to; memcpy(&to, p, 4); p += 4;
            if (sb >= nblk || tb >= nblk || !block[sb] || !block[tb]) continue;
            if (so + sizeof(void *) > blockSize[sb] || to > blockSize[tb]) continue;
            const void *tgt = block[tb] + to;
            if (std::binary_search(headers.begin(), headers.end(), tgt))
                m_slots.emplace_back(tgt, block[sb] + so);
        }
        std::sort(m_slots.begin(), m_slots.end());
    }
    uint32_t redirect(const void *given, void *added)
    {
        if (given == added)
            return 0;
        auto it = std::lower_bound(m_slots.begin(), m_slots.end(),
                                   std::make_pair(given, (uint8_t *)nullptr));
        uint32_t n = 0;
        for (; it != m_slots.end() && it->first == given; ++it, ++n)
            memcpy(it->second, &added, sizeof(void *));
        m_moved += n;
        if (n)
            ++m_assetsMoved;
        else
            ++m_assetsUnreferenced;   // a top-level asset nothing in the zone points at
        return n;
    }

    uint32_t slotCount() const { return (uint32_t)m_slots.size(); }
    uint32_t moved() const { return m_moved; }
    uint32_t assetsMoved() const { return m_assetsMoved; }
    uint32_t assetsUnreferenced() const { return m_assetsUnreferenced; }

private:
    uint32_t m_moved = 0;
    uint32_t m_assetsMoved = 0;
    uint32_t m_assetsUnreferenced = 0;
    std::vector<std::pair<const void *, uint8_t *>> m_slots; // asset header -> slot
};
static const uint8_t *remapScriptStrings(const char *path, const uint8_t *p, const uint8_t *end,
                                         uint8_t **block, const uint32_t *blockSize, uint32_t nblk)
{
    uint32_t count;
    if (p + 4 > end) return nullptr;
    memcpy(&count, p, 4); p += 4;
    std::vector<uint16_t> ids(count, 0);
    char buf[1024];
    for (uint32_t i = 0; i < count; ++i) {
        uint16_t len;
        if (p + 2 > end) return nullptr;
        memcpy(&len, p, 2); p += 2;
        if (p + len > end) return nullptr;
        if (len) {
            uint32_t n = len < sizeof(buf) - 1 ? len : (uint32_t)sizeof(buf) - 1;
            memcpy(buf, p, n);
            buf[n] = 0;
            ids[i] = (uint16_t)SL_GetString(buf, 4u, SCRIPTINSTANCE_SERVER);
        }
        p += len;
    }
    uint32_t slots, bad = 0;
    if (p + 4 > end) return nullptr;
    memcpy(&slots, p, 4); p += 4;
    for (uint32_t i = 0; i < slots && p + 5 <= end; ++i) {
        uint8_t b = *p++; uint32_t off; memcpy(&off, p, 4); p += 4;
        if (b >= nblk || !block[b] || off + 2 > blockSize[b]) { ++bad; continue; }
        uint16_t v; memcpy(&v, block[b] + off, 2);
        if (v >= count) { ++bad; v = 0; }
        else v = ids[v];
        memcpy(block[b] + off, &v, 2);
    }
    Com_Printf(16, "KBZ: '%s' %u script strings, %u slots remapped (%u out of range)\n",
               path, count, slots, bad);
    return p;
}
static void resolveFxRefs(const char *path, const uint8_t *p, const uint8_t *end,
                          uint8_t **block, const uint32_t *blockSize, uint32_t nblk)
{
    uint32_t count, bad = 0, resolved = 0;
    if (!p || p + 4 > end) return;
    memcpy(&count, p, 4); p += 4;
    for (uint32_t i = 0; i < count && p + 5 <= end; ++i) {
        uint8_t b = *p++; uint32_t off; memcpy(&off, p, 4); p += 4;
        if (b >= nblk || !block[b] || off + sizeof(void *) > blockSize[b]) { ++bad; continue; }
        const char *name;
        memcpy(&name, block[b] + off, sizeof(name));
        if (!name)
            continue;
        XAssetHeader h = DB_FindXAssetHeader(ASSET_TYPE_FX, (char *)name, 1, -1);
        memcpy(block[b] + off, &h.data, sizeof(void *));
        ++resolved;
    }
    Com_Printf(16, "KBZ: '%s' %u effect refs resolved (%u slots, %u bad)\n", path, resolved, count, bad);
}

static int loadKbzImage(const char *path, const char *zoneName, KbzStorage &storage)
{
    uint8_t **block = storage.blocks;
    const uint32_t *blockSize = storage.sizes;
    const uint32_t nblk = storage.blockCount;
    const uint32_t relocCount = storage.relocCount;
    const uint32_t assetCount = storage.assetCount;
    const uint8_t *p = storage.metadata;
    const uint8_t *end = p + storage.metadataSize;

    for (uint32_t i = 0; i < nblk; ++i)
        if (block[i])
            printf("[kbz] '%s' block %u = [%p, %p) %u bytes\n",
                   path, i, (void *)block[i], (void *)(block[i] + blockSize[i]), blockSize[i]);
    fflush(stdout);
    const uint8_t *relocTable = p;
    for (uint32_t i = 0; i < relocCount; ++i) {
        if (p + 10 > end) break;
        uint8_t  sb = *p++; uint32_t so; memcpy(&so, p, 4); p += 4;
        uint8_t  tb = *p++; uint32_t to; memcpy(&to, p, 4); p += 4;
        if (sb >= nblk || tb >= nblk || !block[sb] || !block[tb]) continue;
        if (so + sizeof(void *) > blockSize[sb] || to > blockSize[tb]) continue;
        void *tgt = block[tb] + to;
        memcpy(block[sb] + so, &tgt, sizeof(void *));
    }
    Com_Printf(16, "KBZ: relocs applied, registering %u assets\n", assetCount);
    // LINKFIX (2026-12-10): one line per .kbz naming the file, the zone
    // and the asset count being registered — the 18:11:42 crash died
    // while registering 347 assets from en_hue_city.kbz, and the log only
    // said that in the post-mortem. This line says it up front, so the
    // next crash is explained by the log alone.
    {
        const char *base = strrchr(path, '/');
        Com_Printf(16, "linkfix: kbz=%s zone=%s assets=%u\n",
                   base ? base + 1 : path, zoneName, assetCount);
    }
    const uint8_t *assetTable = p;
    for (uint32_t i = 0; i < assetCount; ++i) {
        const uint8_t *entry = assetTable + size_t(i) * 9;
        uint32_t type, offset;
        memcpy(&type, entry, 4);
        memcpy(&offset, entry + 5, 4);
        if (type != ASSET_TYPE_WEAPON) continue;
        auto *weapon = reinterpret_cast<WeaponVariantDef *>(block[entry[4]] + offset);
        if (weapon->weapDef
            && (!DB_ExpandKbzWeaponModels(storage, weapon->weapDef->gunXModel, weapon->hideTags)
                || !DB_ExpandKbzWeaponModels(storage, weapon->weapDef->worldModel, weapon->hideTags)))
            return -1;
    }
    const uint8_t *fxRefSection = nullptr;
    if (storage.version >= 2 && assetTable + (size_t)assetCount * 9 <= end)
        fxRefSection = remapScriptStrings(path, assetTable + (size_t)assetCount * 9, end, block, blockSize, nblk);
    if (storage.version < 3)
        fxRefSection = nullptr;
    AssetSlots slots;
    slots.collect(assetTable, end, assetCount, relocTable, relocCount, block, blockSize, nblk);
    KbzBuildCtx ctx;
    ctx.block = block;
    ctx.blockSize = blockSize;
    ctx.nblk = nblk;
    unsigned imagesVisited = 0;
    for (uint32_t i = 0; i < assetCount; ++i) {
        const uint8_t *e = p + (size_t)i * 9;
        if (e + 9 > end) break;
        uint32_t type; memcpy(&type, e, 4);
        uint8_t  ab = e[4]; uint32_t ao; memcpy(&ao, e + 5, 4);
        if (type != ASSET_TYPE_IMAGE || ab >= nblk || !block[ab] || ao >= blockSize[ab]) continue;
        XAssetHeader h;
        h.data = block[ab] + ao;
        ++imagesVisited;
        queueImage(h, ctx);
    }
    finishImages(ctx);
    const unsigned imagesBuilt = ctx.imagesBuilt;
    std::vector<KbzRegistered> registered;
    registered.reserve(assetCount);
    for (uint32_t i = 0; i < assetCount; ++i) {
        if (p + 9 > end) break;
        uint32_t type; memcpy(&type, p, 4); p += 4;
        uint8_t  ab = *p++; uint32_t ao; memcpy(&ao, p, 4); p += 4;
        if (ab >= nblk || !block[ab] || ao >= blockSize[ab]) continue;
        XAssetHeader h;
        h.data = block[ab] + ao;
        XAssetHeader added = registerAsset((XAssetType)type, h);
        slots.redirect(h.data, added.data);
        KbzRegistered rec = { (XAssetType)type, added };
        registered.push_back(rec);
    }
    if (imagesVisited)
        Com_Printf(16, "KBZ: '%s' built %u textures over %u images BEFORE registration (including overrides)\n",
                   path, imagesBuilt, imagesVisited);
    if (slots.slotCount())
        Com_Printf(16, "KBZ: '%s' redirected %u of %u reference slots to pool entries"
                       " (%u assets moved, %u referenced by nothing)\n",
                   path, slots.moved(), slots.slotCount(),
                   slots.assetsMoved(), slots.assetsUnreferenced());
    resolveFxRefs(path, fxRefSection, end, block, blockSize, nblk);
    buildRuntimeObjects(path, registered, ctx);
    auditMaterialImages(path, registered, ctx);

    Com_Printf(16, "DB_TryLoadKbz: loaded '%s' (%u assets, %u relocs)\n",
               path, assetCount, relocCount);
    return 1;
}
bool DB_KbzExists(const char *zoneName)
{
    char path[512];
    snprintf(path, sizeof(path), "%s/kbz/%s.kbz", Sys_KbzInstallDir(), zoneName);
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fclose(f);
    return size > 0;
}
int DB_TryLoadKbz(const char *zoneName, const char *ffFilename, XZone *zone)
{
    char cand[2][512];
    int nCand = 0;
    snprintf(cand[nCand++], 512, "%s/kbz/%s.kbz", Sys_KbzInstallDir(), zoneName);
    {
        char *dst = cand[nCand];
        Sys_KbzNativePath(ffFilename, dst, 512);
        size_t len = strlen(dst);
        if (len >= 3 && !strcmp(dst + len - 3, ".ff")) { strcpy(dst + len - 3, ".kbz"); nCand++; }
        else if (len + 5 < 512)                        { strcat(dst, ".kbz"); nCand++; }
    }

    for (int i = 0; i < nCand; ++i) {
        KbzStorage *storage = nullptr;
        const int result = DB_ReadKbz(cand[i], &storage, kbzProgress);
        if (!result) continue;
        if (result < 0) {
            Com_PrintError(10, "DB_TryLoadKbz: cannot read '%s'\n", cand[i]);
            return -1;
        }
        const uint8_t *asset = storage->metadata + size_t(storage->relocCount) * 10;
        for (uint32_t j = 0; j < storage->assetCount; ++j, asset += 9) {
            uint32_t type, offset;
            memcpy(&type, asset, 4);
            memcpy(&offset, asset + 5, 4);
            if (type >= ASSET_TYPE_COUNT || uint32_t(DB_GetXAssetTypeSize(XAssetType(type)))
                > storage->sizes[asset[4]] - offset) {
                DB_FreeKbzStorage(storage);
                Com_PrintError(10, "DB_TryLoadKbz: invalid asset in '%s'\n", cand[i]);
                return -1;
            }
        }
        zone->kbz = storage;
        {
            std::lock_guard<std::mutex> lock(s_storageLock);
            s_storages.push_back(storage);
        }
        const int loaded = loadKbzImage(cand[i], zoneName, *storage);
        free(storage->metadata);
        storage->metadata = nullptr;
        storage->metadataSize = 0;
        return loaded;
    }
    return 0;
}

