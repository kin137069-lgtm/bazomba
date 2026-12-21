// ios_log10.mm — LOG10 ten aggregated systems (see ios_log10.h).
// Cheap by construction: relaxed atomics on hot paths, mutex only on
// texture create/destroy and on slot-change first-bind checks (capped
// maps), one 11-line emit per 5 s from Present. No behaviour change.
#import <Foundation/Foundation.h>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include "ios_diag.h"
#include "ios_log10.h"

void Metal_GetPipelineCacheCounts(unsigned *, unsigned *, unsigned *,
                                  unsigned *, unsigned *, unsigned *);

namespace {
using Clock = std::chrono::steady_clock;
double NowSec() {
    return std::chrono::duration<double>(Clock::now().time_since_epoch()).count();
}

// a/b shared texture registry (create/destroy/bind-change only).
std::mutex g_texMu;
std::unordered_map<const void *, double> g_createdAt;   // capped
std::unordered_set<const void *> g_seenBind;            // capped
const void *g_slotPtr[20] = {};
std::atomic<unsigned long long> g_create{0}, g_destroy{0}, g_live{0};
std::atomic<unsigned long long> g_liveBytes{0}, g_destroyBytes{0};
std::atomic<unsigned long long> g_bind{0}, g_bindNull{0}, g_bindChange{0};
std::atomic<unsigned long long> g_firstBind{0}, g_lateBind{0}, g_veryLateBind{0};
std::atomic<unsigned long long> g_destroySeen{0}, g_destroyUnseen{0};
std::atomic<unsigned> g_maxLateMs{0};
void BumpMax(std::atomic<unsigned> &m, unsigned v) {
    unsigned p = m.load(std::memory_order_relaxed);
    while (v > p && !m.compare_exchange_weak(p, v, std::memory_order_relaxed)) {}
}
// c upload
std::atomic<unsigned long long> g_up{0}, g_upBytes{0}, g_upFail{0}, g_upSlow{0};
std::atomic<unsigned long long> g_upUs{0};
std::atomic<unsigned> g_upMaxUs{0};
// d pacing histogram: <8,8-12,12-16.7,16.7-20,20-33,33-50,50+
std::atomic<unsigned long long> g_hist[7] = {};
std::atomic<unsigned long long> g_frames{0};
std::atomic<unsigned> g_frameMaxMs{0};
double g_lastPresent = 0;
// e present cadence
std::atomic<unsigned long long> g_pres{0}, g_presUs{0}, g_presSlow{0};
std::atomic<unsigned> g_presMaxUs{0};
double g_presBegin = 0;
// f pipeline
std::atomic<unsigned long long> g_pipeMiss{0}, g_pipeBuild{0}, g_pipeBuildUs{0};
std::atomic<unsigned> g_pipeMaxUs{0};
// g RT/viewport/scissor
std::atomic<unsigned long long> g_rtSet{0}, g_rtSame{0}, g_rtChange{0};
std::atomic<unsigned long long> g_vp{0}, g_vpChange{0}, g_sc{0}, g_scChange{0};
const void *g_lastRt = nullptr;
unsigned g_lastVpW = 0, g_lastVpH = 0, g_lastScW = 0, g_lastScH = 0;
// h draw churn
std::atomic<unsigned long long> g_draw{0}, g_drawIdx{0}, g_prims{0};
// i postfx
std::atomic<unsigned long long> g_postfx{0};
// emit state + window snapshots for deltas
double g_lastEmit = 0;
unsigned long long s_prev[24] = {};
unsigned g_firedMask = 0;
unsigned long long Ld(std::atomic<unsigned long long> &a) {
    return a.load(std::memory_order_relaxed);
}
} // namespace

extern "C" void IOS_Log10TexCreate(const void *ptr, unsigned w, unsigned h,
                                   unsigned fmt, unsigned long long bytes) {
    (void)w; (void)h; (void)fmt;
    g_create.fetch_add(1, std::memory_order_relaxed);
    g_live.fetch_add(1, std::memory_order_relaxed);
    g_liveBytes.fetch_add(bytes, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lk(g_texMu);
    if (g_createdAt.size() < 8192) g_createdAt[ptr] = NowSec();
}
extern "C" void IOS_Log10TexDestroy(const void *ptr, unsigned long long bytes) {
    g_destroy.fetch_add(1, std::memory_order_relaxed);
    g_destroyBytes.fetch_add(bytes, std::memory_order_relaxed);
    unsigned long long live = g_live.load(std::memory_order_relaxed);
    if (live) g_live.fetch_sub(1, std::memory_order_relaxed);
    unsigned long long lb = g_liveBytes.load(std::memory_order_relaxed);
    g_liveBytes.store(lb > bytes ? lb - bytes : 0, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lk(g_texMu);
    if (g_seenBind.erase(ptr)) g_destroySeen.fetch_add(1, std::memory_order_relaxed);
    else g_destroyUnseen.fetch_add(1, std::memory_order_relaxed);
    g_createdAt.erase(ptr);
    for (int i = 0; i < 20; ++i) if (g_slotPtr[i] == ptr) g_slotPtr[i] = nullptr;
}
extern "C" void IOS_Log10TexBind(const void *ptr, unsigned slot) {
    g_bind.fetch_add(1, std::memory_order_relaxed);
    if (!ptr) { g_bindNull.fetch_add(1, std::memory_order_relaxed); return; }
    if (slot >= 20 || g_slotPtr[slot] == ptr) return; // unchanged: cheap out
    g_slotPtr[slot] = ptr;
    g_bindChange.fetch_add(1, std::memory_order_relaxed);
    std::lock_guard<std::mutex> lk(g_texMu);
    if (g_seenBind.count(ptr)) return;
    if (g_seenBind.size() < 8192) g_seenBind.insert(ptr);
    g_firstBind.fetch_add(1, std::memory_order_relaxed);
    auto it = g_createdAt.find(ptr);
    if (it != g_createdAt.end()) {
        double lateMs = (NowSec() - it->second) * 1000.0;
        if (lateMs > 500.0) g_lateBind.fetch_add(1, std::memory_order_relaxed);
        if (lateMs > 2000.0) g_veryLateBind.fetch_add(1, std::memory_order_relaxed);
        BumpMax(g_maxLateMs, (unsigned)lateMs);
    }
}
extern "C" void IOS_Log10TexUpload(unsigned long long bytes, double ms, int ok) {
    g_up.fetch_add(1, std::memory_order_relaxed);
    g_upBytes.fetch_add(bytes, std::memory_order_relaxed);
    if (!ok) g_upFail.fetch_add(1, std::memory_order_relaxed);
    if (ms > 2.0) g_upSlow.fetch_add(1, std::memory_order_relaxed);
    g_upUs.fetch_add((unsigned long long)(ms * 1000.0), std::memory_order_relaxed);
    BumpMax(g_upMaxUs, (unsigned)(ms * 1000.0));
}
extern "C" void IOS_Log10PresentBegin(void) {
    double now = NowSec();
    g_presBegin = now;
    if (g_lastPresent > 0) {
        double ms = (now - g_lastPresent) * 1000.0;
        int b = ms < 8 ? 0 : ms < 12 ? 1 : ms < 16.7 ? 2 : ms < 20 ? 3
                : ms < 33 ? 4 : ms < 50 ? 5 : 6;
        g_hist[b].fetch_add(1, std::memory_order_relaxed);
        g_frames.fetch_add(1, std::memory_order_relaxed);
        BumpMax(g_frameMaxMs, (unsigned)ms);
    }
    g_lastPresent = now;
}
extern "C" void IOS_Log10PresentEnd(void) {
    double ms = (NowSec() - g_presBegin) * 1000.0;
    g_pres.fetch_add(1, std::memory_order_relaxed);
    g_presUs.fetch_add((unsigned long long)(ms * 1000.0), std::memory_order_relaxed);
    if (ms > 8.0) g_presSlow.fetch_add(1, std::memory_order_relaxed);
    BumpMax(g_presMaxUs, (unsigned)(ms * 1000.0));
}
extern "C" void IOS_Log10PipeMiss(void) { g_pipeMiss.fetch_add(1, std::memory_order_relaxed); }
extern "C" void IOS_Log10PipeBuild(double ms) {
    g_pipeBuild.fetch_add(1, std::memory_order_relaxed);
    g_pipeBuildUs.fetch_add((unsigned long long)(ms * 1000.0), std::memory_order_relaxed);
    BumpMax(g_pipeMaxUs, (unsigned)(ms * 1000.0));
}
extern "C" void IOS_Log10RtSet(const void *ptr, int same) {
    g_rtSet.fetch_add(1, std::memory_order_relaxed);
    if (same) g_rtSame.fetch_add(1, std::memory_order_relaxed);
    else if (ptr != g_lastRt) { g_rtChange.fetch_add(1, std::memory_order_relaxed); g_lastRt = ptr; }
}
extern "C" void IOS_Log10Viewport(int x, int y, unsigned w, unsigned h) {
    (void)x; (void)y;
    g_vp.fetch_add(1, std::memory_order_relaxed);
    if (w != g_lastVpW || h != g_lastVpH) {
        g_vpChange.fetch_add(1, std::memory_order_relaxed);
        g_lastVpW = w; g_lastVpH = h;
    }
}
extern "C" void IOS_Log10Scissor(unsigned w, unsigned h) {
    g_sc.fetch_add(1, std::memory_order_relaxed);
    if (w != g_lastScW || h != g_lastScH) {
        g_scChange.fetch_add(1, std::memory_order_relaxed);
        g_lastScW = w; g_lastScH = h;
    }
}
extern "C" void IOS_Log10Draw(unsigned prims, int indexed) {
    g_draw.fetch_add(1, std::memory_order_relaxed);
    if (indexed) g_drawIdx.fetch_add(1, std::memory_order_relaxed);
    g_prims.fetch_add(prims, std::memory_order_relaxed);
}
extern "C" void IOS_Log10Postfx(void) { g_postfx.fetch_add(1, std::memory_order_relaxed); }

extern "C" void IOS_Log10EmitIfDue(void) {
    double now = NowSec();
    if (g_lastEmit == 0) { g_lastEmit = now; return; }
    if (now - g_lastEmit < 5.0) return;
    double win = now - g_lastEmit;
    g_lastEmit = now;
    unsigned long long cur[24] = {
        Ld(g_firstBind), Ld(g_lateBind), Ld(g_create), Ld(g_destroy),
        Ld(g_up), Ld(g_upBytes), Ld(g_frames), Ld(g_pres),
        Ld(g_pipeMiss), Ld(g_pipeBuild), Ld(g_rtChange), Ld(g_vpChange),
        Ld(g_draw), Ld(g_prims), Ld(g_postfx), Ld(g_bindChange),
        Ld(g_destroySeen), Ld(g_upSlow), Ld(g_presSlow), Ld(g_scChange),
        Ld(g_bind), Ld(g_bindNull), Ld(g_rtSet), Ld(g_vp)};
    unsigned long long d[24];
    for (int i = 0; i < 24; ++i) { d[i] = cur[i] - s_prev[i]; s_prev[i] = cur[i]; }
    // fired mask: a system counts fired when its window delta > 0
    // (j always fires: memory/thermal sampled below).
    unsigned mask = 0;
    if (d[0] || d[20]) mask |= 1u << 0;
    if (d[2] || d[3]) mask |= 1u << 1;
    if (d[4]) mask |= 1u << 2;
    if (d[6]) mask |= 1u << 3;
    if (d[7]) mask |= 1u << 4;
    if (d[8] || d[9]) mask |= 1u << 5;
    if (d[10] || d[11] || d[19]) mask |= 1u << 6;
    if (d[12]) mask |= 1u << 7;
    if (d[14]) mask |= 1u << 8;
    mask |= 1u << 9;
    g_firedMask |= mask;
    unsigned ph = 0, pm = 0, pe = 0, pd = 0, pz = 0, pc = 0;
    Metal_GetPipelineCacheCounts(&ph, &pm, &pe, &pd, &pz, &pc);
    unsigned long long fp = 0, av = 0, comp = 0;
    IOS_DiagMemSnapshot245(&fp, &av, &comp);
    int thermal = (int)[NSProcessInfo processInfo].thermalState;
    int low = [NSProcessInfo processInfo].lowPowerModeEnabled ? 1 : 0;
    const char *B = "263-motorfx120-issue6c-undo6b-log10";
    IOS_DiagNote("log10a-texbind: win=%.1fs binds=%llu null=%llu changes=%llu firstBind=%llu late500=%llu late2s=%llu maxLateMs=%u log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[20], d[21], d[15], d[0], d[1], Ld(g_veryLateBind),
        g_maxLateMs.load(std::memory_order_relaxed), B);
    IOS_DiagNote("log10b-texres: win=%.1fs created=%llu destroyed=%llu live=%llu liveMB=%.1f destroySeen=%llu destroyUnseen=%llu churn=%llu log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[2], d[3], Ld(g_live), Ld(g_liveBytes) / 1048576.0,
        Ld(g_destroySeen), Ld(g_destroyUnseen), d[2] + d[3], B);
    IOS_DiagNote("log10c-texupload: win=%.1fs uploads=%llu MB=%.2f avgMs=%.3f maxMs=%.2f slow2ms=%llu fail=%llu log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[4], d[5] / 1048576.0,
        d[4] ? (Ld(g_upUs) / 1000.0) / (double)(Ld(g_up) ? Ld(g_up) : 1) : 0.0,
        g_upMaxUs.load(std::memory_order_relaxed) / 1000.0, d[17], Ld(g_upFail), B);
    IOS_DiagNote("log10d-pacing: win=%.1fs frames=%llu fps=%.1f hist8/12/16/20/33/50+=%llu/%llu/%llu/%llu/%llu/%llu/%llu maxMs=%u log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[6], d[6] / win, Ld(g_hist[0]), Ld(g_hist[1]), Ld(g_hist[2]),
        Ld(g_hist[3]), Ld(g_hist[4]), Ld(g_hist[5]), Ld(g_hist[6]),
        g_frameMaxMs.load(std::memory_order_relaxed), B);
    IOS_DiagNote("log10e-present: win=%.1fs presents=%llu avgMs=%.3f maxMs=%.2f slow8ms=%llu log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[7],
        Ld(g_pres) ? (Ld(g_presUs) / 1000.0) / (double)Ld(g_pres) : 0.0,
        g_presMaxUs.load(std::memory_order_relaxed) / 1000.0, d[18], B);
    IOS_DiagNote("log10f-pipeline: win=%.1fs misses=%llu builds=%llu avgBuildMs=%.2f maxBuildMs=%.2f cacheHit=%u cacheMiss=%u evict=%u distinct=%u size=%u cap=%u log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[8], d[9],
        Ld(g_pipeBuild) ? (Ld(g_pipeBuildUs) / 1000.0) / (double)Ld(g_pipeBuild) : 0.0,
        g_pipeMaxUs.load(std::memory_order_relaxed) / 1000.0,
        ph, pm, pe, pd, pz, pc, B);
    IOS_DiagNote("log10g-rtaudit: win=%.1fs rtSets=%llu rtSame=%llu rtChanges=%llu vpSets=%llu vpChanges=%llu lastVp=%ux%u scChanges=%llu lastSc=%ux%u vpResetAbsent=1 log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[22], Ld(g_rtSame), d[10], d[23], d[11], g_lastVpW, g_lastVpH,
        d[19], g_lastScW, g_lastScH, B);
    IOS_DiagNote("log10h-drawchurn: win=%.1fs draws=%llu indexed=%llu prims=%llu drawsPerFrame=%.0f bindChangesPerFrame=%.1f log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[12], Ld(g_drawIdx), d[13],
        d[6] ? (double)d[12] / (double)d[6] : 0.0,
        d[6] ? (double)d[15] / (double)d[6] : 0.0, B);
    IOS_DiagNote("log10i-postfx: win=%.1fs postfxCalls=%llu perFrame=%.2f log10=1 loggingOnly=1 fix=0 build=%s",
        win, d[14], d[6] ? (double)d[14] / (double)d[6] : 0.0, B);
    IOS_DiagNote("log10j-memthermal: win=%.1fs footprintMB=%llu availMB=%llu compressedMB=%llu thermal=%d lowPower=%d fps=%.1f log10=1 loggingOnly=1 fix=0 build=%s",
        win, fp, av, comp, thermal, low, d[6] / win, B);
    IOS_Verdict(295, "log10-manifest", "ARMED",
        "log10=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=texbind b=texres c=texupload d=pacing e=present f=pipeline g=rtaudit h=drawchurn i=postfx j=memthermal vpResetUndone=1 loggingOnly=1 fix=0 build=%s",
        mask, g_firedMask, B);
}
