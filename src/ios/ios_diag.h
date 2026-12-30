// ios_diag.h — in-app diagnostics tool (bazomba).
//
// The player should not have to check Analytics or take screenshots for
// us. This module checks everything the diagnosis needs, from inside the
// app, and writes it to Documents/ios-diag.log (append-only, rotated to
// ios-diag-old.log at a 2 MB cap so it stays sendable; it is NOT covered
// by the 5 MB game-log cap). The player sends that one file
// with the usual logs and the diagnosis is in it.
//
// What it checks:
//   - abnormal termination: a marker file is left behind while a session
//     is in the foreground; if the next launch finds it, the previous
//     session was killed while playing (not a clean exit, not a
//     background kill). Combined with the crash report (signal crash?)
//     and the memory trend (climbing toward the limit = jetsam), this
//     pins down a silent death without Analytics.
//   - display geometry: screen, window, root view, game view, Metal
//     layer bounds + drawableSize, orientation, key/visible, and the
//     root/game-view rotation (a 90-degree transform is what makes a
//     landscape picture look sideways) — at launch, after rotation
//     settles, and on orientation change. The FIRE button's frame is
//     logged alongside, so a rotated or misplaced button is visible
//     too. This is what settles a mispositioned picture.
//   - memory: resident footprint + available memory, sampled every 10 s
//     and on a memory warning.
//   - sound: whether the AudioUnit is actually consuming frames (audible)
//     vs merely initialised, the mixer output, ring level, starved count.
//
// C linkage so the Obj-C entry point and the C++ sound driver can use it.
#ifndef BAZOMBA_IOS_DIAG_H
#define BAZOMBA_IOS_DIAG_H

#ifdef __cplusplus
extern "C" {
#endif

// Start the diagnostics tool: opens Documents/ios-diag.log (append-only),
// writes a session header, and reports whether the previous session ended
// abnormally (killed in the foreground — the marker file was left behind).
// Call once at startup, after the game dir is known.
void IOS_DiagInit(const char *docsDir, const char *gameDir); // BLACKFIX: logs always in Documents
// DEVICELOG: one cached launch line naming the exact iPhone model +
// identifier, chip, physical RAM, iOS version and installer
// (SideStore/LiveContainer + detection signals). Safe before
// IOS_DiagInit so crash-report.log can carry it in its header too.
void IOS_DeviceInfoLine(char *buf, size_t size);
void IOS_SetStorageSummary(const char *line); // LOGTAG re-emit cache

// Log the full display geometry: screen, window, root view, game view,
// Metal layer bounds + drawableSize, interface orientation, key/visible,
// plus the root and game-view rotation (transform angle in degrees).
// The arguments are UIKit objects passed as void* (the implementation
// casts them back). Call at launch, after rotation settles, and on
// orientation change.
void IOS_DiagGeometry(void *window, void *rootView, void *gameView, void *layer);

// Log the FIRE button's frame, bounds, center, rotation and visibility.
// The argument is a UIKit view passed as void*. Call alongside the
// geometry samples, so a rotated or misplaced button is visible too.
void IOS_DiagFireButton(void *fireButton);

// fix-27 (RUN does not work in LiveContainer): log the RUN button's frame,
// bounds, center, rotation, hidden, alpha, userInteractionEnabled, the
// per-button Hide flag (BO1RunHidden), and the hit-test result at the
// button's center (which view is on top there). The arguments are UIKit
// objects passed as void*. Call alongside IOS_DiagFireButton, so the next
// LiveContainer test shows exactly what is wrong with RUN.
void IOS_DiagRunButton(void *runButton, int runHiddenFlag);

// Periodic sample: memory footprint + available memory, and the sound
// state (AudioUnit up, frames played/submitted, ring used, starved).
// Call every ~10 s from a timer. One concise line per sample.
void IOS_DiagTick(void);
// MEMFIX pool drain: engine/DB threads have no runloop pool; temporaries
// accumulated until jetsam (logs1555 compressed GBs, draws=0). Push/pop
// around bounded work units only. Pop returns drain count.
void *IOS_PoolPush(void);
unsigned IOS_PoolPop(void *pool);

// Mark a clean foreground exit: called when the app backgrounds or is
// about to terminate. If the next launch finds no clean marker, the
// previous session was killed while in the foreground.
void IOS_DiagSessionEnd(void);

// Append one timestamped line to the diagnostics log.
void IOS_DiagNote(const char *fmt, ...);
// FIXALL verdict hub: one line, BOTH logs, never throttled away.
// result is PASS only on measured proof, FAIL on a failure path,
// ARMED when wired but the deciding event has not happened yet.
void IOS_Verdict(int item, const char *name, const char *result, const char *evidenceFmt, ...);
void IOS_VerdictArmedAll(void); // launch ARMED lines items 1-18
// FIXALL shared counters (bg episode / logsys), C linkage.
void IOS_BgCounterInc(int which); // 0 stretch 1 grtd 2 gateAcquire 3 gatePresent 4 sysErrorBg
void IOS_BgCountersReset(void);
void IOS_BgCountersGet(unsigned out[5]);
void IOS_LogsysCount(int which); // 0 framespike 1 bgtimeline 2 pipecache 3 midgamebuild 4 sessionsum
void IOS_LogsysGet(unsigned out[5]);
void IOS_SetBgFlushOk(int ok);
int IOS_GetBgFlushOk(void);
unsigned IOS_NextDrawableSlowCount(void);
// DROP245: last diag memory sample (MB), 0 = no sample yet.
void IOS_DiagMemSnapshot245(unsigned long long *footprintMB,
                            unsigned long long *availMB,
                            unsigned long long *compressedMB);
void IOS_NoteNextDrawableSlow(void);
void IOS_ResetNextDrawableSlow(void);

// Phase 2 (ultimate log system): one throttled summary line per
// category (max 1/s), emitted to BOTH logs — kisakblack.log via
// printf and ios-diag.log via diagWrite — with " (+N suppressed)"
// appended when calls were throttled away since the last emit.
// Use for every recurring summary tag (bloomsum:, filmsum:,
// lifesum:, shadersum:, blacksum:, linesum:, promptsum:). Rare
// event lines (hit, quit, load failure) keep their existing
// unthrottled tags and do NOT go through this.
void IOS_DiagSummary(const char *category, const char *fmt, ...);
// LOGSYS bgtimeline: lifecycle marks; tick emits before/after fps.
void IOS_DiagMarkBackground(void);
void IOS_DiagMarkForeground(void);

// PROBES1 (P6/P7): snapshot of the backend state a draw is about to use,
// filled by IOS_MetalDrawSnapshot (metal_device.mm) from the current
// device state. Plain C so engine TUs can declare it via this header.
// tex[i] is the RESOLVED texture the shader will sample at PS slot i
// (fallback/depth-copy substitution already applied — that is the point:
// it is what the GPU reads, not what the engine asked for).
struct IOSMetalDrawSnapshot {
    unsigned int srcBlend, dstBlend;      // applied D3DRS_SRCBLEND/DESTBLEND
    unsigned int streamStride0, streamOffset0;
    float vsConst[68][4];                 // c0..c67
    float psConst[24][4];                 // c0..c23
    struct {
        unsigned int w, h, levels, fmt, type, arrayLen;
        unsigned int samp[6];             // ADDRESSU/V/W, MAG/MIN/MIPFILTER
    } tex[5];
};
int IOS_MetalDrawSnapshot(struct IOSMetalDrawSnapshot *out); // 1 = filled
// PROBES1 (P2/P3): per-frame backend counters, snapshotted in
// Metal_EndFrameBookkeeping BEFORE the counter reset. (P1 drawablesum
// is excluded this build, so no drawableMean fields.)
struct IOSMetalFrameSnapshot {
    unsigned int frame, draws, bb, off, hadBBPass, pendClear;
    unsigned int mainViewDraws, missileViewDraws, postfxDraws;
    unsigned int missileTexProxyDraws;
    unsigned int red382[28]; // missile-view offscreen categories
    unsigned int red385[48]; // missile colour-write categories
    unsigned int savedOk, savedFrame;
    float savedMean[3];
    float savedMax;
};
void IOS_MetalFrameSnapshot(struct IOSMetalFrameSnapshot *out);
// red379 (build 379, logging only): last existing red254 band result
// per RT (0=RESOLVED 1=PONG 2=PRESENTED), stored by the red254
// cadence in metal_device.mm, sampled by ios_diag on frontend entry
// and once after briefing closes. No new readback, no draw-path work.
void IOS_Red379StoreBand(int rt, int ok, int maxBand, int maxHotPermille, unsigned int frame);
void IOS_Red379Band(int rt, int *ok, int *maxBand, int *maxHotPermille, unsigned int *frame);
// PROBES1 (P3): engine -> backend phase/view tags for draw counting.
// view: 0 = none, 1 = main, 2 = missile. phase: 0 = normal, 1 = postfx.
void IOS_ProbeSetCurrentView(int view);
void IOS_ProbeSetPhase(int phase);
// PROBES1 P6 (menudraw): applied D3DRS_SRCBLEND/DESTBLEND only —
// two DWORD reads, no texture resolves. nil device state -> 0,0.
void IOS_MetalAppliedBlend(unsigned int *src, unsigned int *dst);
// PROBES1 P7 (skydraw): engine arms, backend DIP consumes + logs.
void IOS_ProbeArmSkyDraw(int techType, int passIndex, int vertDeclType, const char *matName);
// FLASHPROBE2: force the SAVED_SCREEN mean/max read in
// Metal_EndFrameBookkeeping for the next `frames` frames, bypassing
// the %30 cadence gate only for that read. Log-only.
void IOS_ProbeRequestSavedRead(int frames);
// PROBES1 P8 (metalsum): emit the Metal memory breakdown line under
// the given summary category ("metalsum" on the 10 s tick,
// "metalsumw" on memory warning so the 1/s per-category throttle
// cannot suppress the warning emit). Defined in ios_diag.mm.
void IOS_DiagMetalSum(const char *category);

// fix-26: log a one-line memory snapshot (footprint + available) with
// a tag, e.g. at edit-mode open. Main thread only, like IOS_DiagTick.
void IOS_DiagMemoryNote(const char *tag);
// RAMCAP1MS: real 2500 MB cap tool. Watchdog samples footprint and
// cleans malloc zones every 1 ms above 1800 MB on every iPhone 11+;
// compile gate paces the shader-library churn allocator above
// 2100 MB (waits/cleans, never skips building).
void IOS_RamCapStart(void);
unsigned long long IOS_RamCapCleanNow(const char *phase);
void IOS_CampMemMB(unsigned long long*,unsigned long long*);
void IOS_RamCapGateCompile(const char *phase);

// fix-10 (better log): format the last-known memory snapshot + settings
// into buf (one line), for the crash report. Signal-safe: reads only
// file-scope statics, no task_info / Metal / dvar / malloc / Obj-C.
// The crash signal handler calls this so a crash names the RAM state
// and what was being played at the moment of death.
void IOS_DiagLastSnapshot(char *buf, size_t size);

#ifdef __cplusplus
}
#endif

#endif // BAZOMBA_IOS_DIAG_H
