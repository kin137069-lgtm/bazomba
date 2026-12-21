// ios_log10.mm — LOG10 ten aggregated systems (see ios_log10.h).
// Cheap by construction: relaxed atomics on hot paths, mutex only on
// texture create/destroy and on slot-change first-bind checks (capped
// maps), one 11-line emit per 5 s from Present. No behaviour change.
#import <Foundation/Foundation.h>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <cmath>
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
// LOG14 counters (issue6g): a emithealth b slotflap c fallbackreason
// d maskchurn e passreuse f rtshape g bindage h nulltrans i drawframe
// j destroybound. Atomics only on hot paths.
std::atomic<unsigned long long> g14_n[10]={}, g14_sub[10][8]={};
std::atomic<unsigned long long> g14_drawsSincePass{0}, g14_unusedSlots{0};
unsigned long long p14[10]={}; unsigned g14_maskAll=0;
double g14_lastDueEmit=0; std::atomic<unsigned> g14_emitGapMaxMs{0};
const void *g14_slotPrev[20]={}, *g14_slotPrev2[20]={};
unsigned g14_rtW=0,g14_rtH=0,g14_rtFmt=0; bool g14_rtSeen=false;
unsigned long long g14_drawAtPresent=0;
std::mutex g_emitMu;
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
    for (int i = 0; i < 20; ++i) if (g_slotPtr[i] == ptr) { g_slotPtr[i] = nullptr;
        g14_n[9].fetch_add(1,std::memory_order_relaxed); g14_sub[9][0].fetch_add(1,std::memory_order_relaxed); } // LOG14j destroy-while-bound
    g14_sub[9][1].fetch_add(1,std::memory_order_relaxed); // LOG14j destroys
}
extern "C" void IOS_Log10TexBind(const void *ptr, unsigned slot) {
    g_bind.fetch_add(1, std::memory_order_relaxed);
    if (slot < 20 && g_slotPtr[slot] != ptr) { // LOG14h null transitions
        if (!ptr && g_slotPtr[slot]) { g14_n[7].fetch_add(1,std::memory_order_relaxed); g14_sub[7][0].fetch_add(1,std::memory_order_relaxed); }
        if (ptr && !g_slotPtr[slot]) { g14_n[7].fetch_add(1,std::memory_order_relaxed); g14_sub[7][1].fetch_add(1,std::memory_order_relaxed); }
        if (ptr && g14_slotPrev2[slot] == ptr && g14_slotPrev[slot] != ptr) { // LOG14b A->B->A flap
            g14_n[1].fetch_add(1,std::memory_order_relaxed); g14_sub[1][0].fetch_add(1,std::memory_order_relaxed); }
        if (ptr) { g14_n[1].fetch_add(1,std::memory_order_relaxed); g14_sub[1][1].fetch_add(1,std::memory_order_relaxed);
            g14_slotPrev2[slot] = g14_slotPrev[slot]; g14_slotPrev[slot] = ptr; }
    }
    if (!ptr) { g_bindNull.fetch_add(1, std::memory_order_relaxed);
        if (slot < 20) g_slotPtr[slot] = nullptr; return; }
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
        int ab = lateMs < 16 ? 0 : lateMs < 100 ? 1 : lateMs < 500 ? 2 : lateMs < 2000 ? 3 : 4; // LOG14g
        g14_n[6].fetch_add(1,std::memory_order_relaxed); g14_sub[6][ab].fetch_add(1,std::memory_order_relaxed);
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
    { unsigned long long dc = Ld(g_draw); unsigned long long df = dc - g14_drawAtPresent; g14_drawAtPresent = dc; // LOG14i
      int db = df == 0 ? 0 : df < 100 ? 1 : df < 1000 ? 2 : df < 3000 ? 3 : 4;
      g14_n[8].fetch_add(1,std::memory_order_relaxed); g14_sub[8][db].fetch_add(1,std::memory_order_relaxed); }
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
    g14_drawsSincePass.fetch_add(1,std::memory_order_relaxed); // LOG14e
    g_draw.fetch_add(1, std::memory_order_relaxed);
    if (indexed) g_drawIdx.fetch_add(1, std::memory_order_relaxed);
    g_prims.fetch_add(prims, std::memory_order_relaxed);
}
extern "C" void IOS_Log10Postfx(void) { g_postfx.fetch_add(1, std::memory_order_relaxed); }

namespace { void IOS_Log12Emit(double win, const char *B); void IOS_Log11Emit(double win, const char *B); void IOS_Log13Emit(double win, const char *B); void IOS_Log14Emit(double win, const char *B); void IOS_Log15Emit(double win, const char *B); void IOS_Log16Emit(double win, const char *B); }
extern "C" void IOS_Log10EmitIfDue(void) {
    g14_n[0].fetch_add(1,std::memory_order_relaxed); // LOG14a emit calls (Present + diag tick)
    std::unique_lock<std::mutex> emitLk(g_emitMu, std::try_to_lock);
    if (!emitLk.owns_lock()) { g14_sub[0][2].fetch_add(1,std::memory_order_relaxed); return; } // LOG14a contended
    double now = NowSec();
    if (g_lastEmit == 0) { g_lastEmit = now; g14_lastDueEmit = now; return; }
    if (now - g_lastEmit < 5.0) return;
    if (g14_lastDueEmit > 0) BumpMax(g14_emitGapMaxMs,(unsigned)((now-g14_lastDueEmit)*1000.0)); // LOG14a gap
    g14_lastDueEmit = now; g14_sub[0][0].fetch_add(1,std::memory_order_relaxed); // LOG14a due emits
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
    const char *B = "263-motorfx120-issue6i-undo6h-ncresume-log16";
    IOS_Log12Emit(win, B);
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
    IOS_Log11Emit(win, B);
    IOS_Log13Emit(win, B);
    IOS_Log14Emit(win, B);
    IOS_Log15Emit(win, B);
    IOS_Log16Emit(win, B);
    IOS_Verdict(295, "log10-manifest", "ARMED",
        "log10=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=texbind b=texres c=texupload d=pacing e=present f=pipeline g=rtaudit h=drawchurn i=postfx j=memthermal vpResetUndone=1 loggingOnly=1 fix=0 build=%s",
        mask, g_firedMask, B);
}

// ---- LOG11 (issue6d) ten NEW systems ----
namespace {
std::atomic<unsigned long long> g11_cacheHit{0},g11_cacheMiss{0},g11_skipBytes{0},g11_hashBytes{0},g11_hashUs{0};
std::atomic<unsigned long long> g11_upHist[6]={};
std::atomic<unsigned long long> g11_texLock{0},g11_texUnlock{0},g11_surfLock{0},g11_stageBytes{0};
std::atomic<unsigned long long> g11_bufLock{0},g11_bufUnlock{0},g11_bufDyn{0},g11_bufBytes{0},g11_bufDiscard{0};
std::atomic<unsigned long long> g11_rsSet{0},g11_rsChange{0},g11_rsPipe{0},g11_rsDs{0};
std::atomic<unsigned long long> g11_sampSet{0},g11_sampChange{0},g11_sampType[32]={};
std::atomic<unsigned long long> g11_slotBind[20]={},g11_slotNull[20]={};
std::atomic<unsigned long long> g11_drawHist[6]={};
double g11_lastPres=0; std::atomic<unsigned long long> g11_jitN{0},g11_jitUs{0},g11_jitSq{0},g11_dropV{0};
std::atomic<unsigned> g11_jitMaxUs{0},g11_jitMinUs{0xffffffffu};
std::atomic<unsigned long long> g11_thermFrames[4]={};
unsigned long long p11[40]={}; unsigned g11_maskAll=0;
void BumpMin(std::atomic<unsigned>&m,unsigned v){unsigned q=m.load(std::memory_order_relaxed);while(v<q&&!m.compare_exchange_weak(q,v,std::memory_order_relaxed)){}}
} // namespace
extern "C" void IOS_Log11UpCache(int hit,unsigned long long bytes,double hashMs){
 if(hit){g11_cacheHit.fetch_add(1,std::memory_order_relaxed);g11_skipBytes.fetch_add(bytes,std::memory_order_relaxed);}
 else g11_cacheMiss.fetch_add(1,std::memory_order_relaxed);
 g11_hashBytes.fetch_add(bytes,std::memory_order_relaxed);
 g11_hashUs.fetch_add((unsigned long long)(hashMs*1000.0),std::memory_order_relaxed);}
extern "C" void IOS_Log11UpSize(unsigned long long b){int i=b<16384?0:b<65536?1:b<262144?2:b<1048576?3:b<4194304?4:5;g11_upHist[i].fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log11TexLock(int unlock,int surface,unsigned long long bytes){
 if(surface&&!unlock)g11_surfLock.fetch_add(1,std::memory_order_relaxed);
 if(unlock)g11_texUnlock.fetch_add(1,std::memory_order_relaxed);
 else{g11_texLock.fetch_add(1,std::memory_order_relaxed);g11_stageBytes.fetch_add(bytes,std::memory_order_relaxed);}}
extern "C" void IOS_Log11BufLock(int unlock,int dynamic,unsigned long long bytes,unsigned flags){
 if(unlock){g11_bufUnlock.fetch_add(1,std::memory_order_relaxed);return;}
 g11_bufLock.fetch_add(1,std::memory_order_relaxed);g11_bufBytes.fetch_add(bytes,std::memory_order_relaxed);
 if(dynamic)g11_bufDyn.fetch_add(1,std::memory_order_relaxed);
 if(flags&0x2000u)g11_bufDiscard.fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log11RenderState(int changed,int pipe,int ds){
 g11_rsSet.fetch_add(1,std::memory_order_relaxed);
 if(changed){g11_rsChange.fetch_add(1,std::memory_order_relaxed);
  if(pipe)g11_rsPipe.fetch_add(1,std::memory_order_relaxed);
  if(ds)g11_rsDs.fetch_add(1,std::memory_order_relaxed);}}
extern "C" void IOS_Log11Sampler(unsigned slot,unsigned type,int changed){
 (void)slot;g11_sampSet.fetch_add(1,std::memory_order_relaxed);
 if(changed){g11_sampChange.fetch_add(1,std::memory_order_relaxed);
  if(type<32)g11_sampType[type].fetch_add(1,std::memory_order_relaxed);}}
extern "C" void IOS_Log11BindSlot(const void *ptr,unsigned slot){
 if(slot>=20)return;
 if(ptr)g11_slotBind[slot].fetch_add(1,std::memory_order_relaxed);
 else g11_slotNull[slot].fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log11DrawSize(unsigned prims){
 int i=prims<10?0:prims<100?1:prims<1000?2:prims<10000?3:prims<100000?4:5;
 g11_drawHist[i].fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log11Present(void){
 double now=NowSec();
 int th=(int)[NSProcessInfo processInfo].thermalState; if(th<0)th=0; if(th>3)th=3;
 g11_thermFrames[th].fetch_add(1,std::memory_order_relaxed);
 if(g11_lastPres>0){double ms=(now-g11_lastPres)*1000.0;
  if(ms>1.0&&ms<1000.0){unsigned us=(unsigned)(ms*1000.0);
   g11_jitN.fetch_add(1,std::memory_order_relaxed);
   g11_jitUs.fetch_add(us,std::memory_order_relaxed);
   g11_jitSq.fetch_add((unsigned long long)(ms*ms*1000.0),std::memory_order_relaxed);
   BumpMax(g11_jitMaxUs,us);BumpMin(g11_jitMinUs,us);
   if(ms>25.0)g11_dropV.fetch_add(1,std::memory_order_relaxed);}}
 g11_lastPres=now;}
namespace {
void IOS_Log11Emit(double win,const char *B){
 unsigned long long cur[40]={Ld(g11_cacheHit),Ld(g11_cacheMiss),Ld(g11_skipBytes),Ld(g11_hashBytes),
  Ld(g11_texLock),Ld(g11_texUnlock),Ld(g11_surfLock),Ld(g11_stageBytes),
  Ld(g11_bufLock),Ld(g11_bufUnlock),Ld(g11_bufDyn),Ld(g11_bufBytes),Ld(g11_bufDiscard),
  Ld(g11_rsSet),Ld(g11_rsChange),Ld(g11_rsPipe),Ld(g11_rsDs),
  Ld(g11_sampSet),Ld(g11_sampChange),Ld(g11_jitN),Ld(g11_dropV),
  Ld(g11_thermFrames[0]),Ld(g11_thermFrames[1]),Ld(g11_thermFrames[2]),Ld(g11_thermFrames[3]),
  Ld(g11_hashUs),Ld(g11_jitUs),Ld(g11_jitSq)};
 unsigned long long d[40]; for(int i=0;i<28;i++){d[i]=cur[i]-p11[i];p11[i]=cur[i];}
 unsigned mask=0;
 if(d[0]||d[1])mask|=1u<<0; mask|=1u<<1; if(d[4]||d[5])mask|=1u<<2;
 if(d[8])mask|=1u<<3; if(d[13])mask|=1u<<4; if(d[17])mask|=1u<<5;
 mask|=1u<<6; mask|=1u<<7; if(d[19])mask|=1u<<8; mask|=1u<<9;
 g11_maskAll|=mask;
 unsigned topSlot=0; unsigned long long topBind=0,nullTot=0;
 for(int i=0;i<20;i++){unsigned long long v=Ld(g11_slotBind[i]);nullTot+=Ld(g11_slotNull[i]);if(v>topBind){topBind=v;topSlot=i;}}
 unsigned topType=0; unsigned long long topTypeN=0;
 for(int i=0;i<32;i++){unsigned long long v=Ld(g11_sampType[i]);if(v>topTypeN){topTypeN=v;topType=i;}}
 double meanMs=d[19]?(d[26]/1000.0)/(double)d[19]:0;
 double varMs=d[19]?((d[27]/1000.0)/(double)d[19]-meanMs*meanMs):0; if(varMs<0)varMs=0;
 IOS_DiagNote("log11a-upcache: win=%.1fs hit=%llu miss=%llu skipMB=%.2f hashMB=%.2f hashMs=%.2f upcache263=0 upcacheOff=1 log11=1 fix=0 build=%s",win,d[0],d[1],d[2]/1048576.0,d[3]/1048576.0,d[25]/1000.0,B);
 IOS_DiagNote("log11b-upsize: win=%.1fs hist16k/64k/256k/1m/4m+=%llu/%llu/%llu/%llu/%llu/%llu log11=1 fix=0 build=%s",win,Ld(g11_upHist[0]),Ld(g11_upHist[1]),Ld(g11_upHist[2]),Ld(g11_upHist[3]),Ld(g11_upHist[4]),Ld(g11_upHist[5]),B);
 IOS_DiagNote("log11c-texlock: win=%.1fs locks=%llu unlocks=%llu surfLocks=%llu stagingMB=%.2f log11=1 fix=0 build=%s",win,d[4],d[5],d[6],d[7]/1048576.0,B);
 IOS_DiagNote("log11d-buflock: win=%.1fs locks=%llu unlocks=%llu dynamic=%llu discard=%llu lockMB=%.2f log11=1 fix=0 build=%s",win,d[8],d[9],d[10],d[12],d[11]/1048576.0,B);
 IOS_DiagNote("log11e-renderstate: win=%.1fs sets=%llu changes=%llu pipeInv=%llu dsInv=%llu log11=1 fix=0 build=%s",win,d[13],d[14],d[15],d[16],B);
 IOS_DiagNote("log11f-sampler: win=%.1fs sets=%llu changes=%llu topType=%u topTypeChanges=%llu log11=1 fix=0 build=%s",win,d[17],d[18],topType,topTypeN,B);
 IOS_DiagNote("log11g-slotheat: win=%.1fs topSlot=%u topBinds=%llu nullBindsTotal=%llu log11=1 fix=0 build=%s",win,topSlot,topBind,nullTot,B);
 IOS_DiagNote("log11h-drawsize: win=%.1fs hist10/100/1k/10k/100k+=%llu/%llu/%llu/%llu/%llu/%llu log11=1 fix=0 build=%s",win,Ld(g11_drawHist[0]),Ld(g11_drawHist[1]),Ld(g11_drawHist[2]),Ld(g11_drawHist[3]),Ld(g11_drawHist[4]),Ld(g11_drawHist[5]),B);
 IOS_DiagNote("log11i-jitter: win=%.1fs frames=%llu meanMs=%.2f stdMs=%.2f minMs=%.2f maxMs=%.2f dropVsync=%llu log11=1 fix=0 build=%s",win,d[19],meanMs,sqrt(varMs),g11_jitMinUs.load(std::memory_order_relaxed)==0xffffffffu?0:g11_jitMinUs.load(std::memory_order_relaxed)/1000.0,g11_jitMaxUs.load(std::memory_order_relaxed)/1000.0,d[20],B);
 IOS_DiagNote("log11j-thermalframes: win=%.1fs framesT0=%llu framesT1=%llu framesT2=%llu framesT3=%llu fps=%.1f log11=1 fix=0 build=%s",win,d[21],d[22],d[23],d[24],d[19]/win,B);
 IOS_Verdict(296,"log11-manifest","ARMED","log11=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=upcache b=upsize c=texlock d=buflock e=renderstate f=sampler g=slotheat h=drawsize i=jitter j=thermalframes upcache263=0 upcacheOff=1 fix=0 build=%s",mask,g11_maskAll,B);
}
} // namespace

// ---- LOG12 (issue6e) ten NEW systems ----
namespace {
std::atomic<unsigned long long> g12_volFull{0},g12_volDirtyU{0},g12_dirtyBlk{0},g12_totalBlk{0},
 g12_runs{0},g12_volUp{0},g12_volSaved{0},g12_cmpUs{0};
std::atomic<unsigned long long> g12_srcN[4]={},g12_srcB[4]={};
std::atomic<unsigned long long> g12_decN{0},g12_decIn{0},g12_decOut{0},g12_decUs{0};
std::atomic<unsigned long long> g12_constN{0},g12_constB{0},g12_constReuse{0};
std::atomic<unsigned long long> g12_clearN{0},g12_clearT{0},g12_clearZ{0},g12_clearS{0},g12_clearRect{0};
std::atomic<unsigned long long> g12_bufN{0},g12_bufIdx{0},g12_bufDyn{0},g12_bufB{0};
std::atomic<unsigned long long> g12_waitN{0},g12_waitUs{0},g12_waitTimeout{0};
std::atomic<unsigned> g12_waitMaxUs{0};
std::atomic<unsigned long long> g12_bindFmt[8]={},g12_bindBig{0},g12_bindSmall{0};
std::atomic<unsigned long long> g12_upAllocN{0},g12_upAllocB{0};
unsigned long long p12[40]={}; unsigned g12_maskAll=0;
long long g12_lastFp=-1;
} // namespace
extern "C" void IOS_Log12VolDirty(int full,unsigned long long db,unsigned long long tb,
  unsigned long long runs,unsigned long long up,unsigned long long saved,double cmpMs){
 if(full)g12_volFull.fetch_add(1,std::memory_order_relaxed);
 else g12_volDirtyU.fetch_add(1,std::memory_order_relaxed);
 g12_dirtyBlk.fetch_add(db,std::memory_order_relaxed);
 g12_totalBlk.fetch_add(tb,std::memory_order_relaxed);
 g12_runs.fetch_add(runs,std::memory_order_relaxed);
 g12_volUp.fetch_add(up,std::memory_order_relaxed);
 g12_volSaved.fetch_add(saved,std::memory_order_relaxed);
 g12_cmpUs.fetch_add((unsigned long long)(cmpMs*1000.0),std::memory_order_relaxed);}
extern "C" void IOS_Log12UploadSource(unsigned kind,unsigned long long bytes){
 if(kind<4){g12_srcN[kind].fetch_add(1,std::memory_order_relaxed);
  g12_srcB[kind].fetch_add(bytes,std::memory_order_relaxed);}}
extern "C" void IOS_Log12Decode(unsigned long long in,unsigned long long out,double ms){
 g12_decN.fetch_add(1,std::memory_order_relaxed);
 g12_decIn.fetch_add(in,std::memory_order_relaxed);
 g12_decOut.fetch_add(out,std::memory_order_relaxed);
 g12_decUs.fetch_add((unsigned long long)(ms*1000.0),std::memory_order_relaxed);}
extern "C" void IOS_Log12Const(unsigned long long bytes,int reuse){
 if(reuse){g12_constReuse.fetch_add(1,std::memory_order_relaxed);return;}
 g12_constN.fetch_add(1,std::memory_order_relaxed);
 g12_constB.fetch_add(bytes,std::memory_order_relaxed);}
extern "C" void IOS_Log12Clear(unsigned flags,unsigned rects){
 g12_clearN.fetch_add(1,std::memory_order_relaxed);
 if(flags&1u)g12_clearT.fetch_add(1,std::memory_order_relaxed);
 if(flags&2u)g12_clearZ.fetch_add(1,std::memory_order_relaxed);
 if(flags&4u)g12_clearS.fetch_add(1,std::memory_order_relaxed);
 g12_clearRect.fetch_add(rects,std::memory_order_relaxed);}
extern "C" void IOS_Log12BufCreate(int index,unsigned long long bytes,int dynamic){
 g12_bufN.fetch_add(1,std::memory_order_relaxed);
 if(index)g12_bufIdx.fetch_add(1,std::memory_order_relaxed);
 if(dynamic)g12_bufDyn.fetch_add(1,std::memory_order_relaxed);
 g12_bufB.fetch_add(bytes,std::memory_order_relaxed);}
extern "C" void IOS_Log12GpuWait(double ms,int timeout){
 g12_waitN.fetch_add(1,std::memory_order_relaxed);
 g12_waitUs.fetch_add((unsigned long long)(ms*1000.0),std::memory_order_relaxed);
 BumpMax(g12_waitMaxUs,(unsigned)(ms*1000.0));
 if(timeout)g12_waitTimeout.fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log12BindFmt(unsigned fmt,unsigned w,unsigned h){
 unsigned b=fmt<8?fmt:7; g12_bindFmt[b].fetch_add(1,std::memory_order_relaxed);
 if(w>=1024||h>=1024)g12_bindBig.fetch_add(1,std::memory_order_relaxed);
 else g12_bindSmall.fetch_add(1,std::memory_order_relaxed);}
extern "C" void IOS_Log12UpAlloc(unsigned long long bytes){
 g12_upAllocN.fetch_add(1,std::memory_order_relaxed);
 g12_upAllocB.fetch_add(bytes,std::memory_order_relaxed);}
namespace {
void IOS_Log12Emit(double win,const char *B){
 unsigned long long cur[40]={Ld(g12_volFull),Ld(g12_volDirtyU),Ld(g12_dirtyBlk),Ld(g12_totalBlk),
  Ld(g12_runs),Ld(g12_volUp),Ld(g12_volSaved),Ld(g12_cmpUs),
  Ld(g12_srcN[0]),Ld(g12_srcN[1]),Ld(g12_srcN[2]),Ld(g12_srcN[3]),
  Ld(g12_srcB[0]),Ld(g12_srcB[1]),Ld(g12_srcB[2]),Ld(g12_srcB[3]),
  Ld(g12_decN),Ld(g12_decIn),Ld(g12_decOut),Ld(g12_decUs),
  Ld(g12_constN),Ld(g12_constB),Ld(g12_constReuse),
  Ld(g12_clearN),Ld(g12_clearT),Ld(g12_clearZ),Ld(g12_clearS),Ld(g12_clearRect),
  Ld(g12_bufN),Ld(g12_bufIdx),Ld(g12_bufDyn),Ld(g12_bufB),
  Ld(g12_waitN),Ld(g12_waitUs),Ld(g12_waitTimeout),
  Ld(g12_bindBig),Ld(g12_bindSmall),Ld(g12_upAllocN),Ld(g12_upAllocB)};
 unsigned long long d[40]; for(int i=0;i<39;i++){d[i]=cur[i]-p12[i];p12[i]=cur[i];}
 unsigned mask=0;
 if(d[0]||d[1])mask|=1u<<0; if(d[8]||d[9]||d[10]||d[11])mask|=1u<<1;
 if(d[16])mask|=1u<<2; if(d[20]||d[22])mask|=1u<<3; if(d[23])mask|=1u<<4;
 mask|=1u<<5; if(d[32])mask|=1u<<6; if(d[35]||d[36])mask|=1u<<7;
 mask|=1u<<8; mask|=1u<<9; g12_maskAll|=mask;
 unsigned long long fp=0,av=0,comp=0; IOS_DiagMemSnapshot245(&fp,&av,&comp);
 long long fpDelta=g12_lastFp<0?0:(long long)fp-g12_lastFp; g12_lastFp=(long long)fp;
 IOS_DiagNote("log12a-voldirty: win=%.1fs full=%llu dirtyUnlocks=%llu dirtyBlocks=%llu totalBlocks=%llu runs=%llu upMB=%.2f savedMB=%.2f cmpMs=%.2f volDirty263=0 volDirtyOff=1 upcacheUndone=1 log12=1 fix=0 build=%s",win,d[0],d[1],d[2],d[3],d[4],d[5]/1048576.0,d[6]/1048576.0,d[7]/1000.0,B);
 IOS_DiagNote("log12b-upsource: win=%.1fs slice=%llu/%.1fMB surfParent=%llu/%.1fMB standalone=%llu/%.1fMB volume=%llu/%.1fMB log12=1 fix=0 build=%s",win,d[8],d[12]/1048576.0,d[9],d[13]/1048576.0,d[10],d[14]/1048576.0,d[11],d[15]/1048576.0,B);
 IOS_DiagNote("log12c-decode: win=%.1fs n=%llu inMB=%.2f outMB=%.2f expand=%.2fx ms=%.2f log12=1 fix=0 build=%s",win,d[16],d[17]/1048576.0,d[18]/1048576.0,d[17]?(double)d[18]/(double)d[17]:0.0,d[19]/1000.0,B);
 IOS_DiagNote("log12d-const: win=%.1fs uploads=%llu MB=%.2f reuse=%llu log12=1 fix=0 build=%s",win,d[20],d[21]/1048576.0,d[22],B);
 IOS_DiagNote("log12e-clear: win=%.1fs clears=%llu target=%llu depth=%llu stencil=%llu rects=%llu log12=1 fix=0 build=%s",win,d[23],d[24],d[25],d[26],d[27],B);
 IOS_DiagNote("log12f-bufcreate: win=%.1fs creates=%llu index=%llu dynamic=%llu MB=%.2f log12=1 fix=0 build=%s",win,d[28],d[29],d[30],d[31]/1048576.0,B);
 IOS_DiagNote("log12g-gpuwait: win=%.1fs waits=%llu avgMs=%.3f maxMs=%.2f timeouts=%llu log12=1 fix=0 build=%s",win,d[32],d[32]?(d[33]/1000.0)/(double)d[32]:0.0,g12_waitMaxUs.load(std::memory_order_relaxed)/1000.0,d[34],B);
 IOS_DiagNote("log12h-bindfmt: win=%.1fs fmtHist=%llu/%llu/%llu/%llu/%llu/%llu/%llu/%llu big=%llu small=%llu log12=1 fix=0 build=%s",win,Ld(g12_bindFmt[0]),Ld(g12_bindFmt[1]),Ld(g12_bindFmt[2]),Ld(g12_bindFmt[3]),Ld(g12_bindFmt[4]),Ld(g12_bindFmt[5]),Ld(g12_bindFmt[6]),Ld(g12_bindFmt[7]),d[35],d[36],B);
 IOS_DiagNote("log12i-upalloc: win=%.1fs allocs=%llu MB=%.2f log12=1 fix=0 build=%s",win,d[37],d[38]/1048576.0,B);
 IOS_DiagNote("log12j-fpdelta: win=%.1fs footprintMB=%llu deltaMB=%lld availMB=%llu compressedMB=%llu log12=1 fix=0 build=%s",win,fp,fpDelta,av,comp,B);
 IOS_Verdict(297,"log12-manifest","ARMED","log12=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=voldirty b=upsource c=decode d=const e=clear f=bufcreate g=gpuwait h=bindfmt i=upalloc j=fpdelta volDirty263=0 volDirtyOff=1 upcacheUndone=1 fix=0 build=%s",mask,g12_maskAll,B);
}
} // namespace

// ---- LOG13 (issue6f) ten NEW systems: encoder/pass/bind-cache audit ----
// a passBegin/sameEncRecycled b texBindSkip c sampBindSkip d bufBindSkip
// e resolvedHit f fallbackReason g nullSlot h rtTexSwitch i drawSkip
// j encCacheReset. Counters only; fix is in metal_device pass-begin reset.
namespace {
std::atomic<unsigned long long> g13_n[10]={}, g13_sum[10]={};
unsigned long long p13[10]={}; unsigned g13_maskAll=0;
const char *g13_names[10]={"passbegin","texbindskip","sampbindskip","bufbindskip","resolvedhit","fallback","nullslot","rttexswitch","drawskip","enccachereset"};
} // namespace
extern "C" void IOS_Log13Event(unsigned idx, unsigned long long v){
 if(idx>9) return;
 g13_n[idx].fetch_add(1,std::memory_order_relaxed);
 g13_sum[idx].fetch_add(v,std::memory_order_relaxed);
}
namespace {
void IOS_Log13Emit(double win,const char *B){
 unsigned mask=0;
 for(int i=0;i<10;i++){
   unsigned long long cur=g13_n[i].load(std::memory_order_relaxed);
   unsigned long long d=cur-p13[i]; p13[i]=cur;
   if(d) mask|=1u<<i;
   IOS_DiagNote("log13%c-%s: win=%.1fs n=%llu sum=%llu log13=1 encCacheFix263=0 encCacheUndone=1 build=%s",
     'a'+i,g13_names[i],win,d,g13_sum[i].load(std::memory_order_relaxed),B);
 }
 g13_maskAll|=mask;
 IOS_Verdict(298,"log13-manifest","ARMED","log13=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=passbegin b=texbindskip c=sampbindskip d=bufbindskip e=resolvedhit f=fallback g=nullslot h=rttexswitch i=drawskip j=enccachereset encCacheFix263=0 encCacheUndone=1 tvTex263=1 build=%s",mask,g13_maskAll,B);
}
} // namespace

// ---- LOG14 (issue6g) ten NEW systems, logging only, encCache undone ----
extern "C" void IOS_Log14Event(unsigned idx, unsigned long long v){
 if(idx>9) return;
 g14_n[idx].fetch_add(1,std::memory_order_relaxed);
 if(idx==2 && v<8) g14_sub[2][v].fetch_add(1,std::memory_order_relaxed); // c fallback reason
 else if(idx==3){ if(v>=1000) g14_sub[3][0].fetch_add(1,std::memory_order_relaxed);
   else g14_sub[3][1].fetch_add(1,std::memory_order_relaxed);
   g14_unusedSlots.fetch_add(v%1000,std::memory_order_relaxed); } // d mask churn
 else if(idx==4){ g14_sub[4][v?0:1].fetch_add(1,std::memory_order_relaxed); // e same/new encoder
   unsigned long long dp=g14_drawsSincePass.exchange(0,std::memory_order_relaxed);
   int pb=dp==0?2:dp<10?3:dp<100?4:dp<1000?5:6; g14_sub[4][pb].fetch_add(1,std::memory_order_relaxed); }
}
extern "C" void IOS_Log14RtShape(unsigned w,unsigned h,unsigned fmt){
 g14_n[5].fetch_add(1,std::memory_order_relaxed); // f rt shape
 if(!w){ g14_sub[5][2].fetch_add(1,std::memory_order_relaxed); return; }
 if(g14_rtSeen && (w!=g14_rtW||h!=g14_rtH||fmt!=g14_rtFmt))
   g14_sub[5][0].fetch_add(1,std::memory_order_relaxed);
 else g14_sub[5][1].fetch_add(1,std::memory_order_relaxed);
 g14_rtW=w; g14_rtH=h; g14_rtFmt=fmt; g14_rtSeen=true;
}
namespace {
void IOS_Log14Emit(double win,const char *B){
 unsigned mask=0; unsigned long long d[10];
 for(int i=0;i<10;i++){ unsigned long long cur=Ld(g14_n[i]); d[i]=cur-p14[i]; p14[i]=cur; if(d[i]) mask|=1u<<i; }
 mask|=1u<<0; g14_maskAll|=mask;
 IOS_DiagNote("log14a-emithealth: win=%.1fs calls=%llu dueEmits=%llu contended=%llu maxGapMs=%u log14=1 loggingOnly=1 fix=0 build=%s",win,d[0],Ld(g14_sub[0][0]),Ld(g14_sub[0][2]),g14_emitGapMaxMs.load(std::memory_order_relaxed),B);
 IOS_DiagNote("log14b-slotflap: win=%.1fs flapsABA=%llu slotChanges=%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[1][0]),Ld(g14_sub[1][1]),B);
 IOS_DiagNote("log14c-fallbackreason: win=%.1fs dangling=%llu null=%llu neverUp=%llu noGPU=%llu depthCopy=%llu depthNoCopy=%llu rtFeedback=%llu identity=%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[2][0]),Ld(g14_sub[2][1]),Ld(g14_sub[2][2]),Ld(g14_sub[2][3]),Ld(g14_sub[2][4]),Ld(g14_sub[2][5]),Ld(g14_sub[2][6]),Ld(g14_sub[2][7]),B);
 IOS_DiagNote("log14d-maskchurn: win=%.1fs maskChanges=%llu maskSame=%llu unusedSlotsTotal=%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[3][0]),Ld(g14_sub[3][1]),Ld(g14_unusedSlots),B);
 IOS_DiagNote("log14e-passreuse: win=%.1fs sameEnc=%llu newEnc=%llu drawsPerPass0/10/100/1k+=%llu/%llu/%llu/%llu/%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[4][0]),Ld(g14_sub[4][1]),Ld(g14_sub[4][2]),Ld(g14_sub[4][3]),Ld(g14_sub[4][4]),Ld(g14_sub[4][5]),Ld(g14_sub[4][6]),B);
 IOS_DiagNote("log14f-rtshape: win=%.1fs shapeChanges=%llu shapeSame=%llu nilColor=%llu last=%ux%u fmt=%u log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[5][0]),Ld(g14_sub[5][1]),Ld(g14_sub[5][2]),g14_rtW,g14_rtH,g14_rtFmt,B);
 IOS_DiagNote("log14g-bindage: win=%.1fs age16/100/500/2s+=%llu/%llu/%llu/%llu/%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[6][0]),Ld(g14_sub[6][1]),Ld(g14_sub[6][2]),Ld(g14_sub[6][3]),Ld(g14_sub[6][4]),B);
 IOS_DiagNote("log14h-nulltrans: win=%.1fs texToNull=%llu nullToTex=%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[7][0]),Ld(g14_sub[7][1]),B);
 IOS_DiagNote("log14i-drawframe: win=%.1fs draws0/100/1k/3k+=%llu/%llu/%llu/%llu/%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[8][0]),Ld(g14_sub[8][1]),Ld(g14_sub[8][2]),Ld(g14_sub[8][3]),Ld(g14_sub[8][4]),B);
 IOS_DiagNote("log14j-destroybound: win=%.1fs destroyWhileBound=%llu destroys=%llu log14=1 loggingOnly=1 fix=0 build=%s",win,Ld(g14_sub[9][0]),Ld(g14_sub[9][1]),B);
 IOS_Verdict(299,"log14-manifest","ARMED","log14=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=emithealth b=slotflap c=fallbackreason d=maskchurn e=passreuse f=rtshape g=bindage h=nulltrans i=drawframe j=destroybound encCacheFix263=0 encCacheUndone=1 upcacheOff=1 volDirtyOff=1 loggingOnly=1 fix=0 build=%s",mask,g14_maskAll,B);
}
} // namespace

// ---- LOG15 (issue6h) ten NEW systems: TV/missile RT texture link ----
// a rtlink b orphanprevented c drawableblocked d missilebind e ui3dbind
// f feedbackguard g passrtclass h clearoverwrite i clearconsumed
// j surftexmismatch. issue6i: tvLink263 behaviour undone exactly
// (a/b/c/f/j zero, glitch unchanged); hooks remain audit-only.
namespace {
std::atomic<unsigned long long> g15_n[10]={}, g15_sum[10]={};
unsigned long long p15[10]={}; unsigned g15_maskAll=0;
const char *g15_names[10]={"rtlink","orphanprevented","drawableblocked","missilebind","ui3dbind","feedbackguard","passrtclass","clearoverwrite","clearconsumed","surftexmismatch"};
} // namespace
extern "C" void IOS_Log15Event(unsigned idx, unsigned long long v){
 if(idx>9) return;
 g15_n[idx].fetch_add(1,std::memory_order_relaxed);
 g15_sum[idx].fetch_add(v,std::memory_order_relaxed);
}
namespace {
void IOS_Log15Emit(double win,const char *B){
 unsigned mask=0;
 for(int i=0;i<10;i++){
   unsigned long long cur=g15_n[i].load(std::memory_order_relaxed);
   unsigned long long d=cur-p15[i]; p15[i]=cur;
   if(d) mask|=1u<<i;
   IOS_DiagNote("log15%c-%s: win=%.1fs n=%llu sum=%llu log15=1 tvLink263=0 tvLinkUndone=1 ncResume263=1 log16=1 build=%s",
     'a'+i,g15_names[i],win,d,g15_sum[i].load(std::memory_order_relaxed),B);
 }
 g15_maskAll|=mask;
 IOS_Verdict(300,"log15-manifest","ARMED","log15=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=rtlink b=orphanprevented c=drawableblocked d=missilebind e=ui3dbind f=feedbackguard g=passrtclass h=clearoverwrite i=clearconsumed j=surftexmismatch tvLink263=0 tvLinkUndone=1 ncResume263=1 log16=1 build=%s",mask,g15_maskAll,B);
}
} // namespace

// ---- LOG16 (issue6i) ten NEW systems: NC/CC lifecycle resume ----
// a lifecycleedges(sum:1 resign 2 become 3 bg 4 fg) b gatedframes
// (sum=gated ms) c drawableinvalidate(sum=hadDrawable) d lagrebase
// (sum=stale lag removed) e pacesleepafterresume(sum=wait ms x10,
// first 120 acquires) f frameintervalafterresume(sum=interval ms,
// buckets <20/20-33/33-50/50-100/100+ in manifest line via hist)
// g commitwhileinactive(sum=hadDrawable dropped) h presentedhandlergap
// (sum=coalesced gap) i audiopauseresume(sum:1 pause 2 resume)
// j crashriskguards(sum=guard code). Cheap relaxed atomics, 5 s emit.
namespace {
std::atomic<unsigned long long> g16_n[10]={}, g16_sum[10]={}, g16_max[10]={};
std::atomic<unsigned long long> g16_hist[5]={};
unsigned long long p16[10]={}, p16h[5]={}; unsigned g16_maskAll=0;
const char *g16_names[10]={"lifecycleedges","gatedframes","drawableinvalidate","lagrebase","pacesleepafterresume","frameintervalafterresume","commitwhileinactive","presentedhandlergap","audiopauseresume","crashriskguards"};
} // namespace
extern "C" void IOS_Log16Event(unsigned idx, unsigned long long v){
 if(idx>9) return;
 g16_n[idx].fetch_add(1,std::memory_order_relaxed);
 g16_sum[idx].fetch_add(v,std::memory_order_relaxed);
 unsigned long long m=g16_max[idx].load(std::memory_order_relaxed);
 while(v>m && !g16_max[idx].compare_exchange_weak(m,v,std::memory_order_relaxed)){}
 if(idx==5){ unsigned b=v<20?0:v<33?1:v<50?2:v<100?3:4; g16_hist[b].fetch_add(1,std::memory_order_relaxed); }
}
namespace {
void IOS_Log16Emit(double win,const char *B){
 unsigned mask=0;
 for(int i=0;i<10;i++){
   unsigned long long cur=g16_n[i].load(std::memory_order_relaxed);
   unsigned long long d=cur-p16[i]; p16[i]=cur;
   if(d) mask|=1u<<i;
   IOS_DiagNote("log16%c-%s: win=%.1fs n=%llu sum=%llu max=%llu log16=1 ncResume263=1 tvLinkUndone=1 build=%s",
     'a'+i,g16_names[i],win,d,g16_sum[i].load(std::memory_order_relaxed),
     g16_max[i].load(std::memory_order_relaxed),B);
 }
 unsigned long long h[5];
 for(int i=0;i<5;i++){ unsigned long long cur=g16_hist[i].load(std::memory_order_relaxed); h[i]=cur-p16h[i]; p16h[i]=cur; }
 g16_maskAll|=mask;
 IOS_Verdict(301,"log16-manifest","ARMED","log16=1 systems=10 firedMaskWin=0x%x firedMaskAll=0x%x a=lifecycleedges b=gatedframes c=drawableinvalidate d=lagrebase e=pacesleepafterresume f=frameintervalafterresume buckets20/33/50/100plus=%llu/%llu/%llu/%llu/%llu g=commitwhileinactive h=presentedhandlergap i=audiopauseresume j=crashriskguards ncResume263=1 tvLink263=0 tvLinkUndone=1 log15=1 build=%s",mask,g16_maskAll,h[0],h[1],h[2],h[3],h[4],B);
}
} // namespace
