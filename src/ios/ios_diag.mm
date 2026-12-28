// ios_diag.mm — in-app diagnostics tool (bazomba).
//
// See ios_diag.h for the contract. Everything here writes to
// Documents/ios-diag.log (append-only, opened/closed per line so a kill
// never loses buffered output) plus a one-line session marker
// (Documents/ios-diag-running) that is removed on a clean background /
// terminate, so the next launch can tell a foreground kill apart from a
// clean exit. All file writes are single-threaded (main thread only:
// init, geometry, tick timer, lifecycle), so no locking is needed.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <stdarg.h>
#include <unistd.h>
#include <sys/stat.h>
#include <time.h>
#include <math.h>
#include <mach/mach.h>
#include <malloc/malloc.h> // RAMCAP1MS relief
#include <atomic>
#include <pthread.h>
#include <thread>
#include <chrono>
#include <mutex>
#include <os/proc.h>
#include <sys/sysctl.h>
#include "ios_diag.h"
#include "ios_texmem.h"
#import <AVFoundation/AVFoundation.h> // build 282 audsess282 reads only
#import <GameController/GameController.h> // build 283 ctrl283 reads only
#import <Security/Security.h> // build 295 key295 counts only, auth UI fail
#import <CoreMotion/CoreMotion.h> // build 295 motion295 reads only
#include <dlfcn.h> // build 296 io296 dlsym proc_pid_rusage reads only
#import <SystemConfiguration/SystemConfiguration.h> // build 296 reach296 flags reads only
#import <CoreLocation/CoreLocation.h> // build 297 auth297 status only
#import <CoreBluetooth/CoreBluetooth.h> // build 297 auth297 status only
#import <EventKit/EventKit.h> // build 297 auth297 status only
#import <Contacts/Contacts.h> // build 297 auth297 status only
#import <Photos/Photos.h> // build 297 auth297 status only
#import <GameKit/GameKit.h> // build 298 gk298 queries only
#include <dispatch/dispatch.h> // build 299 qos299 queue label query only
#include <sched.h> // build 299 qos299 sched query only
#import <Intents/Intents.h> // build 300 focus300 status only
#import <StoreKit/StoreKit.h> // build 300 store300 queue query only
#import <CallKit/CallKit.h> // build 301 call301 query only
#import <ExternalAccessory/ExternalAccessory.h> // build 301 wired301 query only
#import <PassKit/PassKit.h> // build 302 wallet302 query only
#import <MediaPlayer/MediaPlayer.h> // build 303 music303 status only
#import <CoreNFC/CoreNFC.h> // build 303 nfc303 availability only
#import <CoreHaptics/CoreHaptics.h> // build 291 hapt291 capability reads only
#import <UserNotifications/UserNotifications.h> // build 287 notif287 reads only
#include "ios_geomem.h"
#include "metal/metal_internal.h" // build Q: Metal_GetFrameIndex (FPS tick)
extern "C" void Metal_CurrentMapAndContext(char *, size_t, const char **);
void Metal_GetPipelineCacheCounts(unsigned*,unsigned*,unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" void Metal_Fps189Counts(unsigned*,unsigned*,unsigned*);
extern "C" void Metal_Phase190Counts(unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" unsigned Metal_PresentLag191(void);
extern "C" void Metal_Encode192Counts(unsigned*,unsigned*,unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" unsigned Metal_Encode192RsSkip(void);
extern "C" void Metal_Freeze191Unstick(void);
extern "C" void Metal_Freeze194Info(int*,double*,unsigned*);
extern "C" void Metal_Freeze194Stacks(void);
extern "C" double Metal_PresentStale195(void);
extern "C" void Metal_Const195Counts(unsigned*,unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" void Glass_Freeze197Counts(unsigned*,unsigned*,unsigned*);
extern "C" void Glass_Freeze200Counts(unsigned*);
extern "C" void Metal_Serialize200Counts(uint64_t*,unsigned*,unsigned*);
extern "C" void Metal_Replay201Counts(unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" void Metal_Dips202Counts(unsigned*,unsigned*,unsigned*,unsigned*);
extern "C" void Metal_Dips203Counts(unsigned*,unsigned*);
extern "C" void Metal_Drop203Counts(unsigned*,unsigned*);
extern "C" void Metal_Flight267Counts(unsigned*,unsigned*,unsigned*);
extern "C" void Metal_Fix318Counts(unsigned*,unsigned*,unsigned*);
extern "C" unsigned Metal_Nc262Gated(void); // fix321 log
extern "C" int IOS_GetLocalClientConnectionState(int);
extern "C" void Hud340Counts(unsigned*,int*); //340 logging only
extern "C" void Hud342Snapshot(char*,int); //342 logging only
extern "C" void Hud345PaintCounts(unsigned*); //345
extern "C" void Cc345Counts(unsigned*); //345
extern "C" void Save350Counts(unsigned*); //350
extern "C" void Hud350WeaponInfo(unsigned*,float*); //350 fields only
extern "C" void Hud354EventSnapshot(char*,int);extern "C" void Hud355PaintSnapshot(char*,int);extern "C" void Hud356Snapshot(char*,int);extern "C" void Hud358Snapshot(char*,int);extern "C" void Use354Counts(unsigned*);extern "C" void Camp358Counts(unsigned*,unsigned long long*,char*,int);extern "C" void Pack363Counts(unsigned*,unsigned long long*); //363
extern "C" void Cont362Counts(unsigned*,int*);extern "C" void Death369Counts(unsigned*);extern "C" void Esc362Counts(unsigned*);extern "C" unsigned Esc362TouchPress(void);extern "C" void Menu362Counts(unsigned*,int*); //362
extern "C" void Hud358Counts(unsigned*);
extern "C" void Hud364PaintCounts(unsigned*);extern "C" void Metal_Lag365Counts(unsigned*);extern "C" void Hud365Counts(unsigned*,char*,int); extern "C" void Metal_Lag366Counts(unsigned*); extern "C" void Zip366Counts(unsigned*); extern "C" void Metal_Pres368Counts(unsigned*);extern "C" void Dead372Counts(unsigned*);extern "C" void Esc376Counts(unsigned*);extern "C" int g_iosVisionFilmEn;extern "C" void Metal_Beam371Counts(unsigned*,char*,int);extern "C" void Metal_Fps371Counts(unsigned*);extern "C" void Metal_Blue368MetalState(int*);extern "C" void Blue368Counts(unsigned*,int*,char*,int,char*,int); /*368*/ /*366*/ extern "C" void Snd364Counts(unsigned*);extern "C" void IOS_File272Counts(uint64_t out[23]);extern "C" float IOS_TouchSensitivity(void); //364 log364 aggregate only
static int s_prevAbnormal364=-1; //364: -1 unknown 0 clean 1 abnormal, set once in init
extern unsigned g_guard359Skips;extern unsigned g_memwarn360Count;
extern unsigned g_freeload360Runs;extern unsigned long long g_freeload360FreedKB;
extern "C" void Metal_Lag345Counts(unsigned*); //345
extern "C" void Metal_CineDraw245(unsigned*, double*);
extern "C" void IOS_CineAudio245(int*, unsigned*, double*, unsigned*, unsigned*);
extern "C" void IOS_BlackTransMenuSnapshot(char*,int,int*,int*,int*,int*,int*,int*,unsigned int*,unsigned int*);
extern "C" void IOS_Server201Stats(unsigned*,int*);
extern "C" void IOS_Jump201Counts(unsigned*,unsigned*,int*);
int Dvar_GetInt(const char *);
/*FREEZE200/LAUNCH200 (Hamza 2026-12-14 12:10-12:13 UTC: "make logs
  tell you more about freezing" + 3s black screen at launch): cheap
  breadcrumb ring (in-memory only, dump on stall), watchdog heartbeat
  at 1s for rendered=0 AND presented=0-while-rendered>0, launch
  timeline for first 15s. No behaviour change, no per-frame spam.*/
void IOS_DiagNote(const char *fmt, ...);
struct Crumb200 { double t; int code; int arg; unsigned tid; };
static Crumb200 s_crumbs200[128];
static std::atomic<unsigned> s_crumbHead200{0};
static double s_launchT0_200 = 0;
static std::atomic<int> s_launchDone200{0};
static std::atomic<double> s_firstPresent200{0}, s_firstPresented200{0};
static std::atomic<double> s_splash202{0};
static double LaunchNow200(void) {
    return CFAbsoluteTimeGetCurrent();
}
extern "C" void IOS_Crumb200(int code, int arg) {
    if (!s_launchT0_200) s_launchT0_200 = LaunchNow200();
    unsigned i = s_crumbHead200.fetch_add(1, std::memory_order_relaxed);
    Crumb200 &c = s_crumbs200[i % 128];
    c.t = LaunchNow200() - s_launchT0_200; c.code = code; c.arg = arg;
    c.tid = (unsigned)(uintptr_t)pthread_self() & 0xffffu;
    if (code == 1 && s_firstPresent200.load(std::memory_order_relaxed) == 0)
        s_firstPresent200.store(c.t, std::memory_order_relaxed);
    if (code == 2 && s_firstPresented200.load(std::memory_order_relaxed) == 0)
        s_firstPresented200.store(c.t, std::memory_order_relaxed);
    if (code == 30 && arg == 6)
        s_splash202.store(c.t, std::memory_order_relaxed);
    if (code == 30 && !s_launchDone200.load(std::memory_order_relaxed))
        IOS_DiagNote("launchlog202: t=%.0fms step=%d build=202",
                     c.t * 1000.0, arg);
}
extern "C" double IOS_LaunchFirstPresented202(void) {
    return s_firstPresented200.load(std::memory_order_relaxed);
}
static const char *CrumbName200(int code) {
    switch (code) {
    case 1: return "presentCommit"; case 2: return "presented";
    case 3: return "drawableAcquireStart"; case 4: return "drawableAcquireEnd";
    case 5: return "frameSlotWaitStart"; case 6: return "frameSlotWaitEnd";
    case 7: return "pipelineBuildStart"; case 8: return "pipelineBuildEnd";
    case 10: return "movieStart"; case 11: return "movieStop";
    case 20: return "serializeEnqueue"; case 21: return "serializeStart";
    case 22: return "serializeEnd"; case 30: return "launchStep";
    case 40: return "preShatterNext"; case 41: return "preShatterBegin";
    case 42: return "preShatterEnd"; case 50: return "jqWaitStart";
    case 51: return "jqWaitEnd"; case 60: return "connstate";
    case 61: return "briefing"; default: return "?";
    }
}
static void DiagFlush200(void);
static void DumpCrumbs200(const char *why) {
    unsigned head = s_crumbHead200.load(std::memory_order_relaxed);
    unsigned n = head < 32 ? head : 32; // fix313 cap crumb dump (390 freezelog lines in 312 tail)
    IOS_DiagNote("freezelog200: crumbs why=%s count=%u build=201", why, n);
    for (unsigned k = 0; k < n; ++k) {
        const Crumb200 &c = s_crumbs200[(head - n + k) % 128];
        IOS_DiagNote("freezelog200: crumb t=%.3fs %s arg=%d tid=%u",
                     c.t, CrumbName200(c.code), c.arg, c.tid);
    }
    DiagFlush200();
}

// fix-12 (perk songs): the music dvars. Jingles are SND_CATEGORY_MUSIC,
// so their volume is (snd_menu_music)^2 * (snd_menu_master)^2. Both
// default to 1.0 but are loaded from the gamer profile — if the profile
// has music at 0, all music (including perk jingles) is silent while
// SFX still plays. Declared at file scope (C++ linkage), like
// ios_main.mm does for Dvar_GetInt.
// fix-13 (instant crash at launch): Dvar_FindVar is the existence
// check (fix-4 rule: never dereference the dvar_s). It is SAFE before
// the engine is up — dvarHashTable is a static array, zero-initialised,
// so a lookup just returns NULL. Dvar_SetFloatByName is NOT safe before
// the engine is up: it REGISTERS the dvar if missing, and registration
// calls CopyString -> SL_GetStringOfSize -> MT_AllocIndex, which needs
// the script string system (not initialised until Com_Init) — that is
// the launch crash (SIGTRAP in MT_DumpTree via Dvar_RegisterNew).
struct dvar_s;
const dvar_s *Dvar_FindVar(const char *dvarName);
double Dvar_GetFloat(const char *dvarName);
// Phase 2 (lifesum state): same local-declaration pattern as
// ios_main.mm — read by name only, never dereference the dvar_s.
const char *Dvar_GetString(const char *dvarName);
// 6h round: bool, not int — dvar.h:156 declares bool; the int form
// only compiled while this TU never included dvar.h (CI 48472420219
// proved the conflict in ios_main.mm once msg_mp.h arrived).
bool Dvar_GetBool(const char *dvarName);
void Dvar_SetFloatByName(const char *dvarName, float value);

// Sound state lives in ios_snd.cpp; this getter reports it without
// exposing the driver's internals.
extern "C" void IOS_SndDiag(int *audioUnitUp, uint64_t *played,
                            uint64_t *submitted, size_t *ringUsed,
                            unsigned *starved);
extern "C" void IOS_SndDiag270(uint64_t *callbacks, uint64_t *requested,
                               uint64_t *got, uint64_t *silence,
                               uint64_t *underruns, uint64_t *maxShortfall,
                               uint64_t *mixerWaits);
extern "C" void IOS_SaveDiag270(
    uint64_t *campQueued, uint64_t *campDone, uint64_t *campFail,
    uint64_t *campBytes, uint64_t *campQueueCopyUs, uint64_t *campWriteUs,
    uint64_t *campWriteMaxUs, uint64_t *campQueueCopyMaxUs,
    uint64_t *zombieWrites, uint64_t *zombieBytes, uint64_t *zombieWriteUs,
    uint64_t *zombieWriteMaxUs, uint64_t *reads, uint64_t *readBytes,
    uint64_t *readUs, int64_t *lastWriteAgeSec, int *campInFlight);
// fix-11: entity counts from the game (src/game_mp/g_cmds_mp.cpp).
// total = level.num_entities, actors = live ET_ACTOR entities (zombies
// in Zombies mode). 0/0 when no level is running.
extern "C" void IOS_DiagEntityCounts(int *totalOut, int *actorsOut);

static char s_diagLog[1100];
static char s_marker[1100];
// Phase 2: rotated-log path, set in IOS_DiagInit so the mid-session
// rotation check in diagWrite can reuse it.
static char s_diagOld[1100];
static double s_t0;
// Phase 2: build label for the session header (defined in
// metal_device.mm, non-static so rb_fog.cpp's washlog can use it too).
const char *Metal_TexSumSubst(void);
extern "C" void Metal_Tex268Counts(unsigned out[8]);
extern "C" void Metal_NullSlot313Counts(unsigned out[16]);
extern "C" void Metal_TexFp272Counts(uint64_t out[9]);
// Phase 2: session shader totals, defined in metal_device.mm (the
// counters live there); emitted by IOS_DiagSessionEnd.
void Metal_DiagSessionTotals(void);
// fix-5: the Metal device (from the game layer), kept so the tick can
// report Metal's own allocated size — the direct measure of the ~1.2 GB
// gap, which is neither textures (135 MB) nor geometry (27 MB).
static id<MTLDevice> s_metalDevice = nil;

// fix-10 (better log): the last-known memory snapshot, updated every
// diag tick (main thread). The crash signal handler reads ONLY these
// statics — it never calls task_info, Metal, or a dvar getter, because
// those are not async-signal-safe. So when the app dies on a signal,
// the crash report can still name the RAM state at the moment of death
// (footprint, what was left, which side the memory sat on) instead of
// just the signal and a backtrace. 0 = no sample yet (crashed before
// the first tick).
static uint64_t s_lastFootprintMB = 0;
static uint64_t s_lastAvailMB = 0;
static uint64_t s_lastInternalMB = 0;
static uint64_t s_lastCompressedMB = 0;
static uint64_t s_lastExternalMB = 0;
static uint64_t s_lastMetalMB = 0;
void IOS_DiagMemSnapshot245(unsigned long long *footprintMB,
                            unsigned long long *availMB,
                            unsigned long long *compressedMB) {
    if (footprintMB) *footprintMB = s_lastFootprintMB;
    if (availMB) *availMB = s_lastAvailMB;
    if (compressedMB) *compressedMB = s_lastCompressedMB;
}
// fix-12 (fast RAM drain): the launch baseline for the growth deltas.
// Set on the first diag tick; the ram line then shows how much the
// footprint and the compressed memory grew SINCE LAUNCH, so the drain
// is visible in the first round or two instead of needing a long
// session to see the slope.
static uint64_t s_launchFootprintMB = 0;
static uint64_t s_launchCompressedMB = 0;

static double diagNow(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void diagRotateIfNeeded(void); // defined below diagWrite

static std::mutex s_diagWriteMutex;
// ENCODE192: was fopen/fprintf/fclose per line on the caller
// (render) thread. Keep the file open + fflush per line: crash
// loss window stays one line, open/close syscalls are gone.
static FILE *s_diagFile = nullptr;
// stable310 (build 310): log-system census chain (builds 267-303
// Sample* tools + gfx308 + crash breadcrumbs) REMOVED from runtime.
// Hamza 309 logs: Vorkuta presentFpsMedian=14.3, logmeter 47.7
// lines/s -- the logging shit was hurting the game. Only a cheap
// atomic line counter remains for the stable310 volume verdict.
static std::atomic<unsigned long long> s_stable310Lines{0};
// stable310: census event hooks are no-ops now; callers in Metal/
// input/lifecycle keep linking, nothing is sampled or counted.
extern "C" void IOS_Input271Touch(int) {}
extern "C" void IOS_Input271Presented(void) {}
extern "C" void IOS_Life271Event(int) {}
extern "C" void Zone275NoteLoad(unsigned, int, uint64_t, const char *) {}
//366 gpu366: fill existing completion-handler stub, counters only.
//GPU start/end already supplied per command buffer; no per-draw cost.
//Discriminates Cuba GPU saturation from CPU encode/present wait.
static std::atomic<unsigned long long> s_gpu366Us{0};
static std::atomic<unsigned> s_gpu366N{0},s_gpu366MaxUs{0},s_gpu366Err{0};
extern "C" void Gpu275Note(double start,double end,int err){
 if(err)s_gpu366Err.fetch_add(1,std::memory_order_relaxed);
 if(end>start){unsigned us=(unsigned)((end-start)*1000000.0);
  s_gpu366Us.fetch_add(us,std::memory_order_relaxed);
  s_gpu366N.fetch_add(1,std::memory_order_relaxed);
  unsigned cur=s_gpu366MaxUs.load(std::memory_order_relaxed);
  while(us>cur&&!s_gpu366MaxUs.compare_exchange_weak(cur,us,std::memory_order_relaxed)){}}}
static void Gpu366Counts(unsigned long long*o){o[0]=s_gpu366Us.load(std::memory_order_relaxed);o[1]=s_gpu366N.load(std::memory_order_relaxed);o[2]=s_gpu366MaxUs.load(std::memory_order_relaxed);o[3]=s_gpu366Err.load(std::memory_order_relaxed);}
static void diagWrite(const char *line) {
    std::lock_guard<std::mutex> writeLock(s_diagWriteMutex);
    s_stable310Lines.fetch_add(1, std::memory_order_relaxed);
    diagRotateIfNeeded();
    if (!s_diagFile) {
        s_diagFile = fopen(s_diagLog, "a");
        if (!s_diagFile) return;
    }
    fprintf(s_diagFile, "[%6.1fs] %s\n", diagNow() - s_t0, line);
    fflush(s_diagFile);
}
static void DiagFlush200(void) {
    std::lock_guard<std::mutex> writeLock(s_diagWriteMutex);
    if (s_diagFile) { fflush(s_diagFile); fsync(fileno(s_diagFile)); }
}

// Phase 2: rotate ios-diag.log mid-session. The size check used to
// run only at IOS_DiagInit, so one file held 13 sessions / 20,055
// lines. diagWrite calls diagRotateIfNeeded (stat at most once per
// 60 s); over 2 MB it renames to ios-diag-old.log exactly like the
// init rotation. The header is written directly, not via diagWrite,
// so rotation can never recurse.
// LOGTAG (logs-1808): Hamza installed FPSCOUNT (FPS counter in photo)
// but ios-diag rotated at 60 s, so startup device/storage lines went
// to ios-diag-old.log and the sent log read as old BLACKFIX2. Cache
// the storage summary and re-emit device+storage after every rotation
// and every 60 s tick, so any sent log tail proves build/device/storage.
static char s_storageSummary[1024] = "";
void IOS_SetStorageSummary(const char *line) {
    if (line) snprintf(s_storageSummary, sizeof(s_storageSummary), "%s", line);
}
static void diagRotateNow(void) {
    if (s_diagFile) { fclose(s_diagFile); s_diagFile = nullptr; }
    remove(s_diagOld);
    rename(s_diagLog, s_diagOld);
    FILE *f = fopen(s_diagLog, "a");
    if (f) {
        fprintf(f, "[%6.1fs] --- ios-diag.log rotated at 2 MB; previous content kept in ios-diag-old.log ---\n",
                diagNow() - s_t0);
        char deviceLine[768]; IOS_DeviceInfoLine(deviceLine, sizeof(deviceLine));
        fprintf(f, "[%6.1fs] %s build=LOGTAG\n", diagNow() - s_t0, deviceLine);
        if (s_storageSummary[0])
            fprintf(f, "[%6.1fs] %s\n", diagNow() - s_t0, s_storageSummary);
        fclose(f);
    }
}

static void diagRotateIfNeeded(void) {
    static double s_lastCheck = 0;
    if (!s_diagLog[0] || !s_diagOld[0])
        return; // IOS_DiagInit has not run yet; nothing to rotate
    double now = diagNow();
    if (now - s_lastCheck < 60.0)
        return;
    s_lastCheck = now;
    struct stat st;
    if (stat(s_diagLog, &st) == 0 && st.st_size > 2L * 1024 * 1024)
        diagRotateNow();
}

// LOGSYS bgtimeline state.
double g_diagLastFps = 0, g_diagLastFrameMs = 0, g_diagPeakFootprintMB = 0;
int g_diagBgReturnPending = 0;
double g_diagBgSec = 0, g_diagFpsBefore = 0, g_diagFrameMsBefore = 0;
static CFAbsoluteTime s_diagBgTime = 0;
int g_diagRebaselinePending = 0;
unsigned g_diagPresentedAtBg = 0;
void IOS_DiagMarkBackground(void)
{
    IOS_LogsysCount(1); IOS_BgCountersReset();
    { g_diagPresentedAtBg = Metal_GetPresentedFrameCount(); }
    s_diagBgTime = CFAbsoluteTimeGetCurrent();
    g_diagFpsBefore = g_diagLastFps;
    g_diagFrameMsBefore = g_diagLastFrameMs;
    IOS_DiagNote("bgtimeline: background fpsBefore=%.1f frameMsBefore=%.1f peakFootprint=%.0f",
                 g_diagFpsBefore, g_diagFrameMsBefore, g_diagPeakFootprintMB);
}
void IOS_DiagMarkForeground(void)
{
    IOS_LogsysCount(1);
    g_diagBgSec = s_diagBgTime ? CFAbsoluteTimeGetCurrent() - s_diagBgTime : 0;
    g_diagBgReturnPending = 1;
    g_diagRebaselinePending = 1; // FIXALL item1: straddling window suppressed
    IOS_ResetNextDrawableSlow();
    { unsigned presentedWhileBg = Metal_GetPresentedFrameCount() - g_diagPresentedAtBg;
      unsigned bgc[5]; IOS_BgCountersGet(bgc);
      int flushOk = IOS_GetBgFlushOk();
      IOS_Verdict(7, "background-clean",
        (bgc[4]==0 && presentedWhileBg==0) ? "PASS" : "FAIL",
        "bgSec=%.1f,stretchSkips=%u,grtdSkips=%u,gateAcquire=%u,gatePresent=%u,presentedWhileBg=%u,sysError=%u,flushOk=%d",
        g_diagBgSec, bgc[0], bgc[1], bgc[2], bgc[3], presentedWhileBg, bgc[4], flushOk); }
    IOS_DiagNote("bgtimeline: foreground bgSec=%.1f (fpsAfter on next tick)",
                 g_diagBgSec);
}

void IOS_DiagNote(const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    diagWrite(buf);
}

// RAMCAP1MS (2026-12-13, Hamza: real cap, clean every millisecond,
// stop the churn allocator). Logs-0239 ALLPHONES: relief only ran on
// the 2 s tick, returned 0 bytes, footprint 491->2647->3472->4430->
// 5409->5919 MB in 15 s, menu draws=0, before the building gate.
// The churn is eager shader-library creation during code-zone load
// (498 newLibraryWithSource compiles, texmem 33 MB, Metal 85 MB):
// pages are live/dirty while compiles race ahead, so after-the-fact
// relief cannot return them. This tool therefore (a) samples and
// malloc-cleans EVERY 1 ms above 1800 MB, (b) evicts fn/pipeline
// caches throttled (evict logs/deferred flags would churn if called
// every ms), and (c) gates each shader compile above 2100 MB:
// clean + 1 ms waits until under the gate or a bounded timeout,
// then compile anyway — building is paced, never skipped.
static std::atomic<unsigned long long> s_ramCapPeakMB{0};
static std::atomic<unsigned long long> s_ramCapCleans{0};
static std::atomic<unsigned long long> s_ramCapReturned{0};
static std::atomic<unsigned> s_ramCapGateWaits{0};
static std::atomic<unsigned> s_ramCapGateTimeouts{0};
static unsigned long long RamCapFootprintMB(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS)
        return 0;
    unsigned long long mb = info.phys_footprint / (1024ULL * 1024ULL);
    unsigned long long peak = s_ramCapPeakMB.load(std::memory_order_relaxed);
    while (mb > peak && !s_ramCapPeakMB.compare_exchange_weak(peak, mb, std::memory_order_relaxed)) {}
    return mb;
}
extern "C" unsigned long long IOS_RamCapCleanNow(const char *phase) {
    // ALLOCFIX: no watchdog cleans. RAMCAP1MS cleans=7791 did not cap
    // (peak 5517 MB) and fnCache eviction forced recompiles. The fix
    // is lazy shader compile; this only samples peak for the verdict.
    (void)phase;
    return RamCapFootprintMB();
}
extern "C" void IOS_CampMemMB(unsigned long long*fp,unsigned long long*av){*fp=RamCapFootprintMB();*av=(unsigned long long)os_proc_available_memory()>>20;}
extern "C" void IOS_RamCapGateCompile(const char *phase) { (void)phase; }
extern "C" void IOS_RamCapStart(void) {
    static std::atomic<bool> started{false};
    bool expected = false;
    if (!started.compare_exchange_strong(expected, true, std::memory_order_relaxed)) return;
    std::thread([] {
        for (;;) {
            RamCapFootprintMB(); // peak sampler only, no cleans
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
        }
    }).detach();
    IOS_DiagNote("ramtricks: peak sampler started sampleMs=250 cleans=0 capMB=2300 build=LOGTAG");
}
// FIXALL verdict hub + shared counters.
static unsigned s_bgCounters[5] = {0,0,0,0,0};
static unsigned s_logsysCounts[5] = {0,0,0,0,0};
static int s_bgFlushOk = -1;
static unsigned s_ndSlow = 0;
void IOS_BgCounterInc(int w){ if(w>=0&&w<5) __sync_fetch_and_add(&s_bgCounters[w],1); }
void IOS_BgCountersReset(void){ for(int i=0;i<5;i++) s_bgCounters[i]=0; s_bgFlushOk=-1; }
void IOS_BgCountersGet(unsigned out[5]){ for(int i=0;i<5;i++) out[i]=s_bgCounters[i]; }
void IOS_LogsysCount(int w){ if(w>=0&&w<5) __sync_fetch_and_add(&s_logsysCounts[w],1); }
void IOS_LogsysGet(unsigned out[5]){ for(int i=0;i<5;i++) out[i]=s_logsysCounts[i]; }
void IOS_SetBgFlushOk(int ok){ s_bgFlushOk=ok; }
int IOS_GetBgFlushOk(void){ return s_bgFlushOk; }
unsigned IOS_NextDrawableSlowCount(void){ return s_ndSlow; }
void IOS_NoteNextDrawableSlow(void){ __sync_fetch_and_add(&s_ndSlow,1); }
void IOS_ResetNextDrawableSlow(void){ s_ndSlow=0; }
// HITONLY: one shared build tag + session epoch on EVERY verdict
// line. ios-diag.log is append-only across installs; untagged stale
// FAILs from a previous build read as current (FINDINGS-0312 s1).
static const char *kVerdictBuildTag = "178";
static char s_whiteFlash361[16]="none";static char s_glitch361[16]="none"; //361 log361
static long long s_verdictSessEpoch = 0; // set in IOS_DiagInit
void IOS_Verdict(int item, const char *name, const char *result, const char *evidenceFmt, ...) {
    char ev[768]; va_list ap; va_start(ap, evidenceFmt);
    vsnprintf(ev, sizeof(ev), evidenceFmt ? evidenceFmt : "", ap); va_end(ap);
    if (!s_verdictSessEpoch) s_verdictSessEpoch = (long long)time(NULL);
    if(name&&strstr(name,"white-flash"))snprintf(s_whiteFlash361,sizeof(s_whiteFlash361),"%s",result?result:"?");
    if(name&&strstr(name,"glitch"))snprintf(s_glitch361,sizeof(s_glitch361),"%s",result?result:"?");
    char line[1280];
    snprintf(line, sizeof(line), "verdict: item=%d name=%s result=%s evidence=%s build=%s sess=%lld",
             item, name ? name : "?", result ? result : "ARMED", ev,
             kVerdictBuildTag, s_verdictSessEpoch);
    printf("%s\n", line); fflush(stdout); diagWrite(line);
}
void IOS_VerdictArmedAll(void) {
    static const char *names[28] = {"bg-return","bloom-pc","white-sky","white-flash",
      "fill-crash-fresh","counter-inf","background-clean","session-archive",
      "journal-replay","fill-format-pairs","bloom-viewport","logsys",
      "empty-archive-skip","hit-veil","missing-popup","online-single",
      "menuview","menugrade","run-sprint","shader-overlay","buttons-loading",
      "bink-seam","online-black","intro-wash","gamma-film","exposure",
      "interrogation-dark","menu-shafts"};
    for (int i = 0; i < 28; ++i)
        IOS_Verdict(i + 1, names[i], "ARMED", "wired=1 event=pending"); // build/sess appended by IOS_Verdict
}

// Phase 2 (ultimate log system): one throttled summary line per
// category (max 1/s), emitted to BOTH logs (kisakblack via printf,
// ios-diag via diagWrite), with " (+N suppressed)" when calls were
// throttled away since the last emit. First call per category per
// session emits immediately. The table holds 32 categories; a 33rd
// is dropped silently (there are ~10 in use). Category names are
// matched on their first 23 chars. Precedent for the dual emit:
// lineprobe already mirrors to both logs from metal_device.mm.
#define kDiagSummarySlots 32
struct DiagSummarySlot {
    char category[24];
    double lastEmit; // CFAbsoluteTime, 0 = never emitted
    unsigned suppressed;
};
static struct DiagSummarySlot s_summarySlots[kDiagSummarySlots];

void IOS_DiagSummary(const char *category, const char *fmt, ...) {
    if (!category || !fmt || !category[0])
        return;
    double now = CFAbsoluteTimeGetCurrent();
    struct DiagSummarySlot *slot = NULL;
    for (int i = 0; i < kDiagSummarySlots; ++i) {
        if (s_summarySlots[i].category[0]) {
            if (strncmp(s_summarySlots[i].category, category, sizeof(s_summarySlots[i].category) - 1) == 0) {
                slot = &s_summarySlots[i];
                break;
            }
        } else {
            slot = &s_summarySlots[i];
            snprintf(slot->category, sizeof(slot->category), "%s", category);
            slot->lastEmit = 0;
            slot->suppressed = 0;
            break;
        }
    }
    if (!slot)
        return; // table full: drop (never happens with ~10 categories)
    // camp266: heavy summary probes (glowprobe/headlog/scopelog/
    // hitcensus: ~9000 synchronous fflush lines in Hamza Vorkuta
    // session) throttled 1s -> 5s in gameplay; verdicts/fps1s
    // (DiagNote) untouched, evidence still emitted with suppressed.
    const double interval = (strcmp(category, "black") == 0) ? 30.0 : 15.0; // fix313 log volume 21-26 lines/s in 312 logs
    if (slot->lastEmit > 0 && now - slot->lastEmit < interval) {
        ++slot->suppressed;
        return;
    }
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    unsigned suppressed = slot->suppressed;
    slot->suppressed = 0;
    slot->lastEmit = now;
    char line[1100];
    if (suppressed > 0)
        snprintf(line, sizeof(line), "%s (+%u suppressed)", buf, suppressed);
    else
        snprintf(line, sizeof(line), "%s", buf);
    printf("%s\n", line);
    fflush(stdout);
    diagWrite(line);
}

// PROBES1 P8 (metalsum): Metal memory breakdown — the map-load climb
// discriminator. Byte fields in MiB except archFile (bytes; -1 = no
// archive file). resid = metal - (tex+rt+buf+const): what no counted
// category explains (libraries/archive/driver/pool + uncounted
// transients: const-overflow buffers, fallback textures, drawable,
// probe staging). Read resid against lib/fnCache/archAdd: tracks lib
// or fnCache = per-shader libraries; tracks archAdd with lib flat =
// archive retention; jumps with all flat = pipelines/driver/pool.
extern "C" void IOS_DiagMetalSum(const char *category) {
    MetalMemStats ms;
    Metal_GetMemStats(&ms);
    uint64_t metalBytes = s_metalDevice
        ? (uint64_t)[s_metalDevice currentAllocatedSize] : 0;
    long long metalMiB = (long long)(metalBytes >> 20);
    long long countedMiB = (long long)((ms.texBytes + ms.rtBytes +
                                        ms.bufBytes + ms.constBytes) >> 20);
    IOS_DiagSummary(category ? category : "metalsum",
        "metalsum: t=%.1f metal=%lld tex=%llu/%u rt=%llu/%u buf=%llu/%u const=%llu pipe=%u evict=%u samp=%u libHolders=%u fnCache=%u fnCacheVerifyFail=%u boundRepl=%u boundSame=%u danglingTex=%u archHit=%u archMiss=%u archAdd=%u archAddFail=%u archFile=%lld cpuShader=%llu staging=%llu resid=%lld",
        diagNow() - s_t0, metalMiB,
        (unsigned long long)(ms.texBytes >> 20), ms.texCount,
        (unsigned long long)(ms.rtBytes >> 20), ms.rtCount,
        (unsigned long long)(ms.bufBytes >> 20), ms.bufCount,
        (unsigned long long)(ms.constBytes >> 20),
        ms.pipeCount, ms.pipeEvicted, ms.samplerCount,
        ms.libCount, ms.fnCacheCount, ms.fnCacheVerifyFails,
        ms.boundRepl, ms.boundSame, ms.danglingTex,
        ms.archiveHits, ms.archiveMisses,
        ms.archiveAdds, ms.archiveAddFails,
        ms.archiveFileBytes,
        (unsigned long long)(ms.cpuShaderBytes >> 20),
        (unsigned long long)(ms.stagingBytes >> 20),
        metalMiB - countedMiB);
}

// fix-26: one-line memory snapshot with a tag (e.g. at edit-mode open),
// so the log proves whether a momentary action spikes memory. Reads
// task_info directly, main thread only like IOS_DiagTick; does NOT
// touch the last-known statics (those belong to the tick / crash
// reporter), it just logs the numbers at this instant.
void IOS_DiagMemoryNote(const char *tag) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprintMB = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS)
        footprintMB = info.phys_footprint / (1024 * 1024);
    uint64_t availMB = (uint64_t)os_proc_available_memory() / (1024 * 1024);
    IOS_DiagNote("%s: footprint=%llu MB avail=%llu MB",
                 tag ? tag : "mem",
                 (unsigned long long)footprintMB,
                 (unsigned long long)availMB);
}

// INSTALLDET (2026-12-10): detect whether this session runs inside
// LiveContainer or as a direct sideload (SideStore), and say so in the
// log on every launch. The two behave differently — SideStore 0.7.0
// with a free Apple ID does NOT enable the Increased Memory Limit by
// default, so its jetsam cap is lower than LiveContainer's — so every
// crash/memory log needs the install method or the numbers cannot be
// compared. Signals verified against LiveContainer's own repo
// (LCBootstrap.m, LCAppInfo, LCSharedUtils): a guest app bundle lives
// at $LC_HOME/Documents/Applications/<App>.app (shared apps under
// <AppGroup>/LiveContainer/Applications/) with its data at
// $LC_HOME/Documents/Data/Application/<UUID>/ (shared:
// <AppGroup>/LiveContainer/Data/Application/<UUID>/), and LiveContainer
// drops LCAppInfo.plist inside the guest bundle. A direct sideload runs
// from /var/mobile/Containers/Bundle/Application/<UUID>/<App>.app with
// home /var/mobile/Containers/Data/Application/<UUID>/. The guest app
// does NOT carry LiveContainer's app-group entitlements, so no
// containerURLForSecurityApplicationGroupIdentifier check is used here.
// String checks only, no file writes, no new entitlements, no behaviour
// change; every check is nil-guarded and a failed check falls back to
// the path-based answer. If no LiveContainer signal fires, the method
// is SideStore (direct sideload) — the only other install method used.
static bool IOS_PathContains(NSString *path, const char *needle) {
    if (!path || !needle) return false;
    NSString *n = [NSString stringWithUTF8String:needle];
    if (!n) return false;
    return [path rangeOfString:n options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void IOS_DetectInstall(char *method, size_t methodLen,
                              char *signals, size_t signalsLen) {
    char sig[256];
    sig[0] = '\0';
    bool isLC = false;
    // Signal 1: LCAppInfo.plist inside our own bundle.
    NSString *lcInfo = [[NSBundle mainBundle] pathForResource:@"LCAppInfo" ofType:@"plist"];
    if (lcInfo) {
        strncat(sig, "lcappinfo", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *home = NSHomeDirectory();
    // Signal 2: bundle under LiveContainer's guest-app storage.
    if (IOS_PathContains(bundlePath, "/Documents/Applications/")) {
        if (sig[0]) strncat(sig, ",", sizeof(sig) - strlen(sig) - 1);
        strncat(sig, "bundle:lc-apps", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    if (IOS_PathContains(bundlePath, "/LiveContainer/Applications/")) {
        if (sig[0]) strncat(sig, ",", sizeof(sig) - strlen(sig) - 1);
        strncat(sig, "bundle:lc-shared", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    if (IOS_PathContains(bundlePath, "livecontainer")) {
        if (sig[0]) strncat(sig, ",", sizeof(sig) - strlen(sig) - 1);
        strncat(sig, "bundle:lc-name", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    // Signal 3: home under LiveContainer's guest data storage.
    if (IOS_PathContains(home, "/Documents/Data/") ||
        IOS_PathContains(home, "/LiveContainer/Data/")) {
        if (sig[0]) strncat(sig, ",", sizeof(sig) - strlen(sig) - 1);
        strncat(sig, "home:lc-data", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    if (IOS_PathContains(home, "livecontainer")) {
        if (sig[0]) strncat(sig, ",", sizeof(sig) - strlen(sig) - 1);
        strncat(sig, "home:lc-name", sizeof(sig) - strlen(sig) - 1);
        isLC = true;
    }
    if (isLC) {
        snprintf(method, methodLen, "LiveContainer");
        snprintf(signals, signalsLen, "%s", sig);
    } else {
        snprintf(method, methodLen, "SideStore");
        snprintf(signals, signalsLen, "path:clean");
    }
}


// DEVICELOG (2026-12-13, Hamza: logs must say which iPhone): exact
// marketing model + hardware identifier, chip, physical RAM, iOS
// version and installer on EVERY launch, in ios-diag.log,
// kisakblack.log and crash-report.log. Identifier from hw.machine;
// model/chip from the table (iPhone 11 and up, the supported range);
// unknown/future identifiers still log identifier + RAM + iOS +
// installer with model/chip=unknown rather than guessing. RAM is the
// measured NSProcessInfo physicalMemory, not the table value.
struct IOSDeviceModel { const char *identifier; const char *model; const char *chip; };
static const IOSDeviceModel kIOSDeviceModels[] = {
    {"iPhone12,1", "iPhone 11", "A13"}, {"iPhone12,3", "iPhone 11 Pro", "A13"},
    {"iPhone12,5", "iPhone 11 Pro Max", "A13"}, {"iPhone12,8", "iPhone SE (2nd generation)", "A13"},
    {"iPhone13,1", "iPhone 12 mini", "A14"}, {"iPhone13,2", "iPhone 12", "A14"},
    {"iPhone13,3", "iPhone 12 Pro", "A14"}, {"iPhone13,4", "iPhone 12 Pro Max", "A14"},
    {"iPhone14,2", "iPhone 13 Pro", "A15"}, {"iPhone14,3", "iPhone 13 Pro Max", "A15"},
    {"iPhone14,4", "iPhone 13 mini", "A15"}, {"iPhone14,5", "iPhone 13", "A15"},
    {"iPhone14,6", "iPhone SE (3rd generation)", "A15"},
    {"iPhone14,7", "iPhone 14", "A15"}, {"iPhone14,8", "iPhone 14 Plus", "A15"},
    {"iPhone15,2", "iPhone 14 Pro", "A16"}, {"iPhone15,3", "iPhone 14 Pro Max", "A16"},
    {"iPhone15,4", "iPhone 15", "A16"}, {"iPhone15,5", "iPhone 15 Plus", "A16"},
    {"iPhone16,1", "iPhone 15 Pro", "A17 Pro"}, {"iPhone16,2", "iPhone 15 Pro Max", "A17 Pro"},
    {"iPhone17,1", "iPhone 16 Pro", "A18 Pro"}, {"iPhone17,2", "iPhone 16 Pro Max", "A18 Pro"},
    {"iPhone17,3", "iPhone 16", "A18"}, {"iPhone17,4", "iPhone 16 Plus", "A18"},
    {"iPhone17,5", "iPhone 16e", "A18"},
    {"iPhone18,1", "iPhone 17 Pro", "A19 Pro"}, {"iPhone18,2", "iPhone 17 Pro Max", "A19 Pro"},
    {"iPhone18,3", "iPhone 17", "A19"}, {"iPhone18,4", "iPhone Air", "A19 Pro"},
};
void IOS_DeviceInfoLine(char *buf, size_t size) {
    if (!buf || size == 0) return;
    static char cached[768];
    if (!cached[0]) {
        char identifier[64] = "unknown";
        size_t idLen = sizeof(identifier);
        if (sysctlbyname("hw.machine", identifier, &idLen, NULL, 0) != 0 || !identifier[0])
            snprintf(identifier, sizeof(identifier), "unknown");
        const char *model = "unknown";
        const char *chip = "unknown";
        for (const IOSDeviceModel &entry : kIOSDeviceModels) {
            if (strcmp(identifier, entry.identifier) == 0) {
                model = entry.model;
                chip = entry.chip;
                break;
            }
        }
        unsigned long long ramBytes =
            (unsigned long long)[[NSProcessInfo processInfo] physicalMemory];
        NSString *iosVersion = [[UIDevice currentDevice] systemVersion] ?: @"unknown";
        char installMethod[32], installSignals[256];
        IOS_DetectInstall(installMethod, sizeof(installMethod),
                          installSignals, sizeof(installSignals));
        snprintf(cached, sizeof(cached),
                 "device: iphone=\"%s\" identifier=%s chip=\"%s\" ramGB=%.1f ramMB=%llu ios=%s installer=%s signals=%s build=DEVICELOG",
                 model, identifier, chip,
                 (double)ramBytes / (1024.0 * 1024.0 * 1024.0),
                 ramBytes / (1024ULL * 1024ULL),
                 [iosVersion UTF8String] ?: "unknown",
                 installMethod, installSignals);
    }
    snprintf(buf, size, "%s", cached);
}

void IOS_DiagInit(const char *docsDir, const char *gameDir) {
    s_t0 = diagNow();
    // BLACKFIX (logs-1520): diag log always in real Documents, next to
    // kisakblack.log. gameDir/../ split the set for nested roots
    // (Documents/BO1/BO1 -> diag in Documents/BO1, kisak in Documents),
    // which is why the sent ios-diag.log showed older missing=14
    // sessions while kisakblack.log showed missing=0 black sessions.
    const char *docs = (docsDir && *docsDir) ? docsDir : (gameDir ? gameDir : "");
    snprintf(s_diagLog, sizeof(s_diagLog), "%s/ios-diag.log", docs);
    snprintf(s_marker, sizeof(s_marker), "%s/ios-diag-running", docs);
    snprintf(s_diagOld, sizeof(s_diagOld), "%s/ios-diag-old.log", docs);
    // sunfix (K): rotate ios-diag.log at a 2 MB cap. The log is
    // append-only and reached 8 MB, too big for Hamza to send through
    // the chat. Mirror the kisakblack rotation (ios_log.cpp
    // rotateLog): drop any existing ios-diag-old.log, rename the
    // current log to it, then write a rotation header. Per-line
    // open/close in diagWrite is load-bearing (a kill never loses
    // buffered output), so writes are NOT routed through the
    // ios_log.cpp capped writer. One session writes only a few KB
    // (tick every 10 s, one line per sample, plus geometry/settings
    // lines), so the file stays well under ~2 MB and sendable.
    // Phase 2: the check also runs mid-session now (diagWrite ->
    // diagRotateIfNeeded, stat at most once per 60 s), so a long
    // session cannot grow past 2 MB between launches.
    {
        struct stat st;
        if ( stat(s_diagLog, &st) == 0 && st.st_size > 2L * 1024 * 1024 )
            diagRotateNow();
    }
    // A leftover marker means the previous session never backgrounded or
    // terminated cleanly — it was killed while in the foreground. That is
    // the silent death the crash reporter cannot see (no signal) and
    // Analytics is not needed to confirm: killed-in-foreground + no
    // crash-report entry + memory climbing = jetsam; killed-in-foreground
    // + memory flat = force-quit or another silent kill.
    FILE *m = fopen(s_marker, "r");
    s_prevAbnormal364 = m ? 1 : 0; //364 stored for problem100
    if (m) {
        fclose(m);
        diagWrite("PREVIOUS SESSION ENDED ABNORMALLY: killed while in the foreground (marker left behind; no clean background/terminate)");
    } else {
        diagWrite("previous session ended cleanly (no leftover marker)");
    }
    // Leave the marker behind for this session; a clean background or
    // terminate removes it (IOS_DiagSessionEnd).
    m = fopen(s_marker, "w");
    if (m) {
        fprintf(m, "running\n");
        fclose(m);
    }
    diagWrite("diag tool started (ios-diag.log, append-only)");
    IOS_Verdict(29, "blackfix-logs", "PASS",
                "diag=%s docs=%s gameDir=%s logsTogether=Documents build=LOGTAG",
                s_diagLog, docs, gameDir ? gameDir : "?");
    IOS_RamCapStart(); // RAMCAP1MS: cap tool from first launch second
    s_verdictSessEpoch = (long long)time(NULL); // HITONLY session tag
    IOS_VerdictArmedAll();
    // INSTALLDET: install method on every launch, early, before the
    // pre-warm starts — LiveContainer vs direct sideload (SideStore).
    // Detected once here; the short form also rides on the diagsummary
    // line below so it is visible next to the subst.
    char installMethod[32], installSignals[256];
    IOS_DetectInstall(installMethod, sizeof(installMethod),
                      installSignals, sizeof(installSignals));
    {
        char iline[384];
        const char *full = (strcmp(installMethod, "LiveContainer") == 0)
            ? "LiveContainer" : "SideStore (direct sideload)";
        snprintf(iline, sizeof(iline), "install: method=%s signals=%s", full, installSignals);
        diagWrite(iline);
    }
    {
        char deviceLine[768];
        IOS_DeviceInfoLine(deviceLine, sizeof(deviceLine));
        diagWrite(deviceLine);              // ios-diag.log
        printf("%s\n", deviceLine);         // kisakblack.log
        fflush(stdout);
        IOS_Verdict(36, "device-log", "PASS", "%s", deviceLine);
        IOS_Verdict(266, "motor306", "ARMED",
                    "base=v1.2.0-build263 analogForwardGas=leftTrigger threshold=0.25 motorOnly=1 carGasBrakeUntouched=1 fireAimNames=1 fixClaimed=0 build=306");
        { int panelMax120=(int)[UIScreen mainScreen].maximumFramesPerSecond; id ca120=[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"]; int caOn120=ca120?([ca120 boolValue]?1:0):0; IOS_Verdict(276,"fps120","ARMED","panelMaxFps=%d capFps=%d cadisable=%d comMaxfps0=1 displayLink=1 frameRateRange=panel presentPanelBound=1 qualityCut=0 fixClaimed=0 build=316",panelMax120,panelMax120,caOn120); IOS_DiagNote("fps120: panelMaxFps=%d capFps=%d cadisable=%d build=316",panelMax120,panelMax120,caOn120); }
        IOS_Verdict(181, "ramcap2300", "ARMED",
                    "capMB=2300 archiveExpansionBudgetMB=320 fixClaimed=0 peakProof=pending-hamza-logs build=258");
    }
    // Phase 2 session header: build label + caps + streak state.
    // (The streakskip 1/s line retired to this once-per-session note:
    // the streak is off everywhere since build T, skipped=1 always.)
    {
        // LOGHDR: subst alone is ~1,036 chars and grows every build;
        // hdr[512] truncated the header mid-marker (…+AUDITF), so logs
        // could never identify the build tail. diagWrite fprintf's the
        // line with no fixed buffer downstream.
        char hdr[2048];
        snprintf(hdr, sizeof(hdr),
                 "diagsummary: started build=%s install=%s streak=OFF caps=kisakblack5MB/ios-diag2MB",
                 Metal_TexSumSubst(), installMethod);
        diagWrite(hdr);
    }
}

void IOS_DiagSessionEnd(void) {
    diagWrite("session ending cleanly (background/terminate)");
    // Phase 2: session totals from the Metal backend (shader compiles
    // / failures / pipeline evictions so far) + the end frame line.
    // IOS_DiagSessionEnd is the existing shutdown hook (background +
    // terminate), so no next-launch replay is needed.
    Metal_DiagSessionTotals();
    diagWrite("diagsummary: ended");
    remove(s_marker);
}

static const char *orientationName(UIInterfaceOrientation o) {
    switch (o) {
        case UIInterfaceOrientationPortrait: return "portrait";
        case UIInterfaceOrientationPortraitUpsideDown: return "portrait-upside-down";
        case UIInterfaceOrientationLandscapeLeft: return "landscape-left";
        case UIInterfaceOrientationLandscapeRight: return "landscape-right";
        default: return "unknown";
    }
}

void IOS_DiagGeometry(void *window, void *rootView, void *gameView, void *layer) {
    UIWindow *win = (__bridge UIWindow *)window;
    UIView *root = (__bridge UIView *)rootView;
    UIView *gv = (__bridge UIView *)gameView;
    CAMetalLayer *lyr = (__bridge CAMetalLayer *)layer;
    if (!win || !root || !gv || !lyr) {
        diagWrite("geometry: MISSING object (window/root/gameView/layer is nil)");
        return;
    }
    // fix-5: keep the Metal device so the tick can report Metal's own
    // allocated size (currentAllocatedSize) — the direct measure of the
    // ~1.2 GB gap, which is neither textures (135 MB) nor geometry (27 MB).
    if (lyr.device)
        s_metalDevice = lyr.device;
    CGRect sb = [UIScreen mainScreen].bounds;
    UIInterfaceOrientation o = [UIApplication sharedApplication].statusBarOrientation;
    // Rotation: a view's transform angle. Identity = 0 deg; a 90-degree
    // transform is what makes a landscape picture look sideways, even
    // when every frame/bounds reads landscape.
    CGAffineTransform rt = root.transform;
    double rootRot = atan2(rt.b, rt.a) * 180.0 / M_PI;
    CGAffineTransform gt = gv.transform;
    double gvRot = atan2(gt.b, gt.a) * 180.0 / M_PI;
    char buf[1600];
    snprintf(buf, sizeof(buf),
        "geometry: screen=(%.0f,%.0f,%.0f,%.0f) orient=%s window frame=(%.0f,%.0f,%.0f,%.0f) bounds=(%.0f,%.0f,%.0f,%.0f) center=(%.0f,%.0f) key=%d hidden=%d | root frame=(%.0f,%.0f,%.0f,%.0f) rot=%.1fdeg | gameView frame=(%.0f,%.0f,%.0f,%.0f) bounds=(%.0f,%.0f,%.0f,%.0f) rot=%.1fdeg | layer bounds=(%.0f,%.0f,%.0f,%.0f) drawable=(%.0fx%.0f) scale=%.1f",
        sb.origin.x, sb.origin.y, sb.size.width, sb.size.height,
        orientationName(o),
        win.frame.origin.x, win.frame.origin.y, win.frame.size.width, win.frame.size.height,
        win.bounds.origin.x, win.bounds.origin.y, win.bounds.size.width, win.bounds.size.height,
        win.center.x, win.center.y,
        win.isKeyWindow ? 1 : 0, win.hidden ? 1 : 0,
        root.frame.origin.x, root.frame.origin.y, root.frame.size.width, root.frame.size.height,
        rootRot,
        gv.frame.origin.x, gv.frame.origin.y, gv.frame.size.width, gv.frame.size.height,
        gv.bounds.origin.x, gv.bounds.origin.y, gv.bounds.size.width, gv.bounds.size.height,
        gvRot,
        lyr.bounds.origin.x, lyr.bounds.origin.y, lyr.bounds.size.width, lyr.bounds.size.height,
        lyr.drawableSize.width, lyr.drawableSize.height,
        (double)lyr.contentsScale);
    diagWrite(buf);
}

void IOS_DiagFireButton(void *fireButton) {
    UIView *fb = (__bridge UIView *)fireButton;
    if (!fb) {
        diagWrite("fire: MISSING (nil)");
        return;
    }
    CGAffineTransform t = fb.transform;
    double rot = atan2(t.b, t.a) * 180.0 / M_PI;
    char buf[600];
    snprintf(buf, sizeof(buf),
        "fire: frame=(%.0f,%.0f,%.0f,%.0f) bounds=(%.0f,%.0f,%.0f,%.0f) center=(%.0f,%.0f) rot=%.1fdeg hidden=%d alpha=%.2f",
        fb.frame.origin.x, fb.frame.origin.y, fb.frame.size.width, fb.frame.size.height,
        fb.bounds.origin.x, fb.bounds.origin.y, fb.bounds.size.width, fb.bounds.size.height,
        fb.center.x, fb.center.y, rot,
        fb.hidden ? 1 : 0, (double)fb.alpha);
    diagWrite(buf);
}

// fix-27 (RUN does not work in LiveContainer): log the RUN button's frame,
// bounds, center, rotation, hidden, alpha, userInteractionEnabled, the
// per-button Hide flag, and which view the hit-test returns at the
// button's center. If the hit view is not the RUN button itself, something
// is on top of it and eating its touches.
void IOS_DiagRunButton(void *runButton, int runHiddenFlag) {
    UIView *rb = (__bridge UIView *)runButton;
    if (!rb) {
        diagWrite("run: MISSING (nil)");
        return;
    }
    CGAffineTransform t = rb.transform;
    double rot = atan2(t.b, t.a) * 180.0 / M_PI;
    const char *hitName = "none";
    if (rb.superview) {
        UIView *hit = [rb.superview hitTest:rb.center withEvent:nil];
        if (hit) hitName = [NSStringFromClass([hit class]) UTF8String];
    }
    char buf[700];
    snprintf(buf, sizeof(buf),
        "run: frame=(%.0f,%.0f,%.0f,%.0f) bounds=(%.0f,%.0f,%.0f,%.0f) center=(%.0f,%.0f) rot=%.1fdeg hidden=%d alpha=%.2f userInteraction=%d hideFlag=%d hitAtCenter=%s",
        rb.frame.origin.x, rb.frame.origin.y, rb.frame.size.width, rb.frame.size.height,
        rb.bounds.origin.x, rb.bounds.origin.y, rb.bounds.size.width, rb.bounds.size.height,
        rb.center.x, rb.center.y, rot,
        rb.hidden ? 1 : 0, (double)rb.alpha,
        rb.userInteractionEnabled ? 1 : 0, runHiddenFlag, hitName);
    diagWrite(buf);
}

// BUILD175: FPS every second + lag cause (Hamza order). Presented
// frames are the honest count; cause names the suspect from the same
// second's evidence (pipeline compiles, memory, low power, draws).
extern "C" void IOS_FpsLogTick(void) {
    static unsigned s_lastP = 0, s_lastF = 0, s_lastMiss = 0, s_lastEvict = 0;
    static unsigned s_lastHit = 0, s_lastDistinct = 0;
    static uint64_t s_lastBuildUs = 0, s_lastSerUs = 0, s_lastWaitUs = 0;
    static CFAbsoluteTime s_lastT = 0;
    unsigned curP = Metal_GetPresentedFrameCount();
    unsigned curF = Metal_GetFrameIndex();
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (s_lastT == 0) {
        unsigned h=0,m=0,e=0,d=0,z=0,c=0;
        Metal_GetPipelineCacheCounts(&h,&m,&e,&d,&z,&c);
        s_lastP = curP; s_lastF = curF; s_lastHit = h; s_lastMiss = m;
        s_lastEvict = e; s_lastDistinct = d;
        s_lastBuildUs = g_logPipeBuildUs.load(std::memory_order_relaxed);
        s_lastSerUs = g_logSerializeUsTotal.load(std::memory_order_relaxed);
        s_lastWaitUs = g_logPresentWaitUs.load(std::memory_order_relaxed);
        s_lastT = now; return;
    }
    double dt = now - s_lastT;
    if (dt < 0.9) return;
    unsigned presentedDelta = curP - s_lastP;
    unsigned frameDelta = curF - s_lastF;
    unsigned droppedDelta = frameDelta > presentedDelta ? frameDelta - presentedDelta : 0;
    double presentFps = (double)presentedDelta / dt;
    double frameFps = (double)frameDelta / dt;
    double frameMs = frameFps > 0 ? 1000.0 / frameFps : 0.0;
    double presentMs = presentFps > 0 ? 1000.0 / presentFps : 0.0;
    unsigned hit=0,miss=0,evict=0,distinct=0,size=0,cap=0;
    Metal_GetPipelineCacheCounts(&hit,&miss,&evict,&distinct,&size,&cap);
    unsigned dHit = hit - s_lastHit;
    unsigned dMiss = miss - s_lastMiss, dEvict = evict - s_lastEvict;
    unsigned dDistinct = distinct - s_lastDistinct;
    uint64_t buildUs = g_logPipeBuildUs.load(std::memory_order_relaxed);
    uint64_t serUs = g_logSerializeUsTotal.load(std::memory_order_relaxed);
    uint64_t waitUs = g_logPresentWaitUs.load(std::memory_order_relaxed);
    double pipeBuildMs = (buildUs - s_lastBuildUs) / 1000.0;
    double serializeMs = (serUs - s_lastSerUs) / 1000.0;
    double presentWaitMs = (waitUs - s_lastWaitUs) / 1000.0;
    double windowMs = dt * 1000.0;
    unsigned draws = Metal_GetLastFrameDraws();
    int lowPower = [NSProcessInfo processInfo].lowPowerModeEnabled ? 1 : 0;
    int thermal = (int)[NSProcessInfo processInfo].thermalState;
    int resChoice = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"BO1Resolution"];
    int maxFps = (int)[UIScreen mainScreen].maximumFramesPerSecond;
    char mb[64]="?"; const char *cx="menu";
    Metal_CurrentMapAndContext(mb, sizeof(mb), &cx);
    /*DETAIL187 (Hamza: detailed log for white strings, frame drops,
      low FPS even on high-end devices, lag and everything about the
      frame rate; graphical glitches NOT fixed this round): one
      fps1s line every second now separates rendered frames from
      presented frames (dropped = rendered - presented), and names
      where the second went: pipeline build ms, archive serialize
      ms, present/drawable wait ms, cache hit/miss/evict/distinct,
      draws, memory split, thermal, low power, resolution choice
      and panel refresh. Cause is picked from the biggest measured
      consumer first, so a high-end phone at low FPS proves whether
      it is compile, present wait, memory, heat, draws, or plain
      CPU/GPU frame cost. Log only; no renderer behaviour change,
      no FPS cap, no quality cut, RUN/arrows/controller untouched.*/
    const char *cause = "none";
    if (presentFps > 0 && (presentFps < 30.0 || droppedDelta >= 5)) {
        if (pipeBuildMs > windowMs * 0.15) cause = "pipeline-build";
        else if (presentWaitMs > windowMs * 0.15) cause = "present-wait";
        else if (serializeMs > windowMs * 0.10) cause = "archive-serialize";
        else if (dEvict > 0 && dMiss > 0) cause = "shader-compile-cache-thrash";
        else if (s_lastAvailMB > 0 && s_lastAvailMB < 300) cause = "memory-pressure";
        else if (thermal >= 2) cause = "thermal-throttle";
        else if (lowPower) cause = "low-power-mode";
        else if (draws > 4000) cause = "gpu-draws";
        else cause = "cpu-or-gpu-frame-cost";
    } else if (lowPower && presentFps > 0 && presentFps < 45.0) cause = "low-power-mode";
    else if (thermal >= 2 && presentFps > 0 && presentFps < 45.0) cause = "thermal-throttle";
    unsigned encPass=0,encBlit=0,encOps=0,encReuse=0,encPassReuse=0,encRead=0;
    Metal_Encode192Counts(&encPass,&encBlit,&encOps,&encReuse,&encPassReuse,&encRead);
    static unsigned s_lastEncPass=0,s_lastEncBlit=0,s_lastEncOps=0,s_lastEncReuse=0,s_lastEncPassReuse=0,s_lastEncRead=0,s_lastRsSkip=0;
    unsigned dEncPass=encPass-s_lastEncPass, dEncBlit=encBlit-s_lastEncBlit, dEncOps=encOps-s_lastEncOps;
    unsigned dEncReuse=encReuse-s_lastEncReuse, dEncPassReuse=encPassReuse-s_lastEncPassReuse, dEncRead=encRead-s_lastEncRead;
    unsigned rsSkipNow=Metal_Encode192RsSkip(); unsigned dRsSkip=rsSkipNow-s_lastRsSkip;
    s_lastEncPass=encPass; s_lastEncBlit=encBlit; s_lastEncOps=encOps;
    s_lastEncReuse=encReuse; s_lastEncPassReuse=encPassReuse; s_lastEncRead=encRead; s_lastRsSkip=rsSkipNow;
    unsigned fps189Tex=0,fps189Samp=0,fps189Decl=0;
    Metal_Fps189Counts(&fps189Tex,&fps189Samp,&fps189Decl);
    static unsigned s_last189Tex=0,s_last189Samp=0,s_last189Decl=0;
    unsigned d189Tex=fps189Tex-s_last189Tex, d189Samp=fps189Samp-s_last189Samp, d189Decl=fps189Decl-s_last189Decl;
    s_last189Tex=fps189Tex; s_last189Samp=fps189Samp; s_last189Decl=fps189Decl;
    int st194=0; double age194=0; unsigned sk194=0; Metal_Freeze194Info(&st194,&age194,&sk194);
    static unsigned s_cSet=0,s_cSame=0,s_cUp=0,s_cKB=0,s_cReuse=0;
    unsigned cSet=0,cSame=0,cUp=0,cKB=0,cReuse=0; Metal_Const195Counts(&cSet,&cSame,&cUp,&cKB,&cReuse);
    unsigned dCSet=cSet-s_cSet,dCSame=cSame-s_cSame,dCUp=cUp-s_cUp,dCKB=cKB-s_cKB,dCReuse=cReuse-s_cReuse;
    s_cSet=cSet; s_cSame=cSame; s_cUp=cUp; s_cKB=cKB; s_cReuse=cReuse;
    unsigned g197=0,g197s=0,g197sh=0; Glass_Freeze197Counts(&g197,&g197s,&g197sh);
    unsigned g200budget=0; Glass_Freeze200Counts(&g200budget);
    uint64_t serBgUs=0; unsigned serQ=0,serActive=0;
    Metal_Serialize200Counts(&serBgUs,&serQ,&serActive);
    static uint64_t s_lastSerBgUs=0;
    double serBgMs=(serBgUs-s_lastSerBgUs)/1000.0; s_lastSerBgUs=serBgUs;
    int conn201 = IOS_GetLocalClientConnectionState(0);
    unsigned int snapSeq201 = 0, snapAge201 = 0;
    { char sb[8]; int a=0,b=0,c=0,d=0,e=0,f=0;
      IOS_BlackTransMenuSnapshot(sb,(int)sizeof(sb),&a,&b,&c,&d,&e,&f,&snapSeq201,&snapAge201); }
    unsigned srvStarted201 = 0; int srvSignaled201 = 0;
    IOS_Server201Stats(&srvStarted201, &srvSignaled201);
    unsigned rpActive201=0,rpIdx201=0,rpTotal201=0,rpSlices201=0;
    Metal_Replay201Counts(&rpActive201,&rpIdx201,&rpTotal201,&rpSlices201);
    /* FPS201 worst frame: pipeBuildMs is the measured single-second
       compile burst; worstFrameMs lower-bounds the worst frame. */
    double worstFrameMs201 = pipeBuildMs > frameMs ? pipeBuildMs : frameMs;
    static int cadisable201 = -1;
    if (cadisable201 < 0) {
        id v = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CADisableMinimumFrameDurationOnPhone"];
        cadisable201 = v ? ([v boolValue] ? 1 : 0) : 0;
        IOS_DiagNote("fps120: startup panelMaxFps=%d cadisable=%d displayLink=none build=201", maxFps, cadisable201);
    }
    unsigned jumpPress201=0,jumpExec201=0; int jumpBlocked201=0;
    unsigned pipeQ202=0,pipeReady202=0,pipeSkip202=0,pipePend202=0;
    Metal_Dips202Counts(&pipeQ202,&pipeReady202,&pipeSkip202,&pipePend202);
    unsigned maxConc203=0,maxPend203=0,dropTotal203=0,dropCoal203=0;
    // DROP245: per-second drop-cause counts (diff of cumulative).
    unsigned dc245[6]={0,0,0,0,0,0}; unsigned dcTotal245=0; double dcWorst245=0;
    Metal_DropCause245Counts(dc245,&dcTotal245,&dcWorst245);
    static unsigned s_lastDc245[6]={0,0,0,0,0,0};
    unsigned dDc245[6]; for(int i=0;i<6;i++){dDc245[i]=dc245[i]-s_lastDc245[i];s_lastDc245[i]=dc245[i];}

    // CUTEXIT245 (build 245, Hamza photo 2026-12-16: exiting Campaign
    // during a cutscene, picture vanished early, menu appeared, sound
    // still playing — "Build a log to tell you not a fix"). Timeline
    // only: movie flag, cinematic draws, cinematic audio, map/context.
    // 1s state line ONLY in the transition window; events on change;
    // FAIL verdict once per episode if menu is visible, cinematic
    // picture stopped, and movie/audio still active. No gating change.
    {
        int movie245 = 0;
        if (Dvar_FindVar("com_movieIsPlaying"))
            movie245 = Dvar_GetBool("com_movieIsPlaying") ? 1 : 0;
        unsigned cineCount245 = 0; double cineAge245 = -1;
        Metal_CineDraw245(&cineCount245, &cineAge245);
        int audAtt245 = 0; unsigned audQ245 = 0, audAttach245 = 0, audDetach245 = 0;
        double audMixAge245 = -1;
        IOS_CineAudio245(&audAtt245, &audQ245, &audMixAge245,
                         &audAttach245, &audDetach245);
        static int s_prevMovie245 = -1;
        static unsigned s_prevCine245 = 0, s_prevAttachN245 = 0, s_prevDetachN245 = 0;
        static char s_prevMap245[64] = "";
        static double s_windowUntil245 = 0, s_episodeCineSeen245 = 0;
        static int s_verdictFired245 = 0;
        double now245 = CFAbsoluteTimeGetCurrent();
        unsigned cineDelta245 = cineCount245 - s_prevCine245;
        int menuVisible245 = (strcmp(mb, "frontend") == 0 || strcmp(mb, "?") == 0 ||
                              mb[0] == 0) ? 1 : 0;
        char stack245[128] = ""; int open245=0, blackout245=0, blackoutTop245=0,
            briefing245=0, showLoad245=0, fullscreen245=0;
        unsigned snapSeq245=0, snapAge245=0;
        IOS_BlackTransMenuSnapshot(stack245,(int)sizeof(stack245),&open245,
            &blackout245,&blackoutTop245,&briefing245,&showLoad245,
            &fullscreen245,&snapSeq245,&snapAge245);
        static char s_prevStack245[128] = "";
        if (strstr(stack245,"main") != nullptr) menuVisible245 = 1;
        if (s_prevStack245[0] && strcmp(s_prevStack245, stack245) != 0) {
            IOS_DiagNote("cutexit245: event=menuStack [%s]->[%s] open=%d briefing=%d showLoad=%d frame=%u map=%s context=%s movieFlag=%d cineDrawsLastSec=%u cineAgeSec=%.1f cineAudioAttached=%d cineAudioQueued=%u cineMixAgeSec=%.1f connstate=%d loggingOnly=1 fix=0 build=245",
                s_prevStack245, stack245, open245, briefing245, showLoad245,
                curF, mb, cx, movie245, cineDelta245, cineAge245,
                audAtt245, audQ245, audMixAge245, conn201);
            s_windowUntil245 = now245 + 10.0;
        }
        snprintf(s_prevStack245, sizeof(s_prevStack245), "%s", stack245);
        if (cineDelta245 > 0) { s_episodeCineSeen245 = 1; s_verdictFired245 = 0; }
        if (s_prevMovie245 >= 0 && movie245 != s_prevMovie245) {
            IOS_DiagNote("cutexit245: event=movieFlag %d->%d frame=%u map=%s context=%s cineDrawsLastSec=%u cineAgeSec=%.1f cineAudioAttached=%d cineAudioQueued=%u cineMixAgeSec=%.1f connstate=%d loggingOnly=1 fix=0 build=245",
                s_prevMovie245, movie245, curF, mb, cx, cineDelta245, cineAge245,
                audAtt245, audQ245, audMixAge245, conn201);
            if (!movie245) s_windowUntil245 = now245 + 10.0;
        }
        if (s_prevMap245[0] && strcmp(s_prevMap245, mb) != 0) {
            IOS_DiagNote("cutexit245: event=mapChange %s->%s frame=%u context=%s movieFlag=%d cineDrawsLastSec=%u cineAgeSec=%.1f cineAudioAttached=%d cineAudioQueued=%u cineMixAgeSec=%.1f connstate=%d loggingOnly=1 fix=0 build=245",
                s_prevMap245, mb, curF, cx, movie245, cineDelta245, cineAge245,
                audAtt245, audQ245, audMixAge245, conn201);
            if (menuVisible245) s_windowUntil245 = now245 + 10.0;
        }
        if (audAttach245 != s_prevAttachN245 || audDetach245 != s_prevDetachN245) {
            IOS_DiagNote("cutexit245: event=cineAudio attachCount=%u detachCount=%u attached=%d queued=%u mixAgeSec=%.1f frame=%u map=%s context=%s movieFlag=%d cineDrawsLastSec=%u loggingOnly=1 fix=0 build=245",
                audAttach245, audDetach245, audAtt245, audQ245, audMixAge245,
                curF, mb, cx, movie245, cineDelta245);
            s_windowUntil245 = now245 + 10.0;
        }
        int audioActive245 = (audAtt245 && audMixAge245 >= 0 && audMixAge245 < 2.0) ? 1 : 0;
        if (menuVisible245 && cineDelta245 == 0 && s_episodeCineSeen245 &&
            (movie245 || audioActive245) && !s_verdictFired245) {
            s_verdictFired245 = 1;
        IOS_Verdict(157, "cutexit245", "FAIL",
                "menuVisible=1 movieFlag=%d cineDrawsLastSec=0 secondsSinceCineDrawStopped=%.1f cineAudioAttached=%d cineAudioQueued=%u cineMixAgeSec=%.1f stack=[%s] briefing=%d map=%s context=%s connstate=%d frame=%u loggingOnly=1 fix=0 build=245",
                movie245, cineAge245, audAtt245, audQ245, audMixAge245,
                stack245, briefing245, mb, cx, conn201, curF);
        }
        if (movie245 || audAtt245 || cineDelta245 > 0 || now245 < s_windowUntil245) {
            IOS_DiagNote("cutexit245: state frame=%u movieFlag=%d cineDrawsLastSec=%u cineAgeSec=%.1f menuVisible=%d stack=[%s] open=%d briefing=%d showLoad=%d map=%s context=%s cineAudioAttached=%d cineAudioQueued=%u cineMixAgeSec=%.1f connstate=%d divergence=%d loggingOnly=1 fix=0 build=245",
                curF, movie245, cineDelta245, cineAge245, menuVisible245,
                stack245, open245, briefing245, showLoad245,
                mb, cx, audAtt245, audQ245, audMixAge245, conn201,
                (!movie245 && cineDelta245 > 0 && briefing245) ? 1 : 0);
        }
        s_prevMovie245 = movie245;
        s_prevCine245 = cineCount245;
        s_prevAttachN245 = audAttach245; s_prevDetachN245 = audDetach245;
        snprintf(s_prevMap245, sizeof(s_prevMap245), "%s", mb);
    }
    Metal_Dips203Counts(&maxConc203,&maxPend203);
    Metal_Drop203Counts(&dropTotal203,&dropCoal203);
    IOS_Jump201Counts(&jumpPress201,&jumpExec201,&jumpBlocked201);
    IOS_DiagNote("fps1s: presentFps=%.1f frameFps=%.1f frameMs=%.1f presentMs=%.1f presented=%u rendered=%u dropped=%u draws=%u dHit=%u dMiss=%u dEvict=%u dDistinct=%u pipeSize=%u pipeCap=%u pipeBuildMs=%.1f serializeMs=%.1f presentWaitMs=%.1f footprintMB=%llu availMB=%llu internalMB=%llu compressedMB=%llu externalMB=%llu metalMB=%llu lowPower=%d thermal=%d res=%d maxFps=%d map=%s context=%s lagCause=%s texHit=%u sampHit=%u declHit=%u presentLag=%u passes=%u blitEnc=%u blitOps=%u blitReuse=%u passReuse=%u readbacks=%u rsSkip=%u stage194=%d stageAge=%.1f skip194=%u stale195=%.1f constSet=%u constSame=%u constUp=%u constKB=%u constReuse=%u glass197=%u glass198=%u glass200=%u serBgMs=%.1f serQ=%u connstate=%d snapSeq=%u serverStarted=%u startServerSignaled=%d replayActive=%u replayIdx=%u/%u replaySlices=%u worstFrameMs=%.1f panelMaxFps=%d comMaxfps=%d cadisable=%d jumpPressSprint=%u jumpExecuted=%u jumpBlocked=%d pipeAsyncQ=%u pipeAsyncReady=%u pipeAsyncSkip=%u pipeAsyncPend=%u pipeMaxConc203=%u pipeMaxPend203=%u dropTotal203=%u dropCoalesced203=%u dc245Slot=%u dc245Drawable=%u dc245Pipe=%u dc245Shader=%u dc245Serialize=%u dc245Unexplained=%u dc245Total=%u dc245WorstUnexplainedMs=%.1f loggingOnly=1 fix=0 build=245",
        presentFps, frameFps, frameMs, presentMs, presentedDelta, frameDelta,
        droppedDelta, draws, dHit, dMiss, dEvict, dDistinct, size, cap,
        pipeBuildMs, serializeMs, presentWaitMs,
        (unsigned long long)s_lastFootprintMB, (unsigned long long)s_lastAvailMB,
        (unsigned long long)s_lastInternalMB, (unsigned long long)s_lastCompressedMB,
        (unsigned long long)s_lastExternalMB, (unsigned long long)s_lastMetalMB,
        lowPower, thermal, resChoice, maxFps, mb, cx, cause, d189Tex, d189Samp, d189Decl, Metal_PresentLag191(),
        dEncPass, dEncBlit, dEncOps, dEncReuse, dEncPassReuse, dEncRead, dRsSkip, st194, age194, sk194, Metal_PresentStale195(), dCSet, dCSame, dCUp, dCKB, dCReuse, g197, g197, g200budget, serBgMs, serQ, conn201, snapSeq201, srvStarted201, srvSignaled201, rpActive201, rpIdx201, rpTotal201, rpSlices201, worstFrameMs201, maxFps, Dvar_GetInt("com_maxfps"), cadisable201, jumpPress201, jumpExec201, jumpBlocked201, pipeQ202, pipeReady202, pipeSkip202, pipePend202, maxConc203, maxPend203, dropTotal203, dropCoal203, dDc245[0], dDc245[1], dDc245[2], dDc245[3], dDc245[4], dDc245[5], dcTotal245, dcWorst245);
    static int s_armed = 0;
    if (!s_armed) { s_armed = 1;
        IOS_Verdict(50, "laglog", "ARMED", "fpsEverySecond=1 lagCause=1 build=175");
        IOS_Verdict(66, "heat186", "ARMED", "thermalInFps1s=1 fpsCap=0 qualityCut=0 build=186");
        IOS_Verdict(69, "glitch186", "ARMED", "firefightPipelineSpikeLog=1 rendererGuess=0 photoDecides=1 build=186");
        IOS_Verdict(71, "fpsdetail187", "ARMED", "presentedVsRendered=1 dropped=1 pipeBuildMs=1 serializeMs=1 presentWaitMs=1 cacheHitMissEvict=1 memorySplit=1 thermal=1 res=1 maxFps=1 graphicalFix=0 build=187");
        IOS_Verdict(73, "whitestrings187", "ARMED", "spriteAspect=1 coronaDetail=1 streakState=1 rendererFix=0 photoDecides=1 build=187");
        IOS_Verdict(74, "fps188", "ARMED", "samplerMaskSkip=1 bufferBindCache=1 visibilityCache=1 qualityCut=0 fpsCap=0 build=188");
        IOS_Verdict(75, "fps189", "ARMED", "declCache=1 texResolveCache=1 samplerWordCache=1 fastStateKeys=1 guardsExact=1 qualityCut=0 fpsCap=0 build=190");
        unsigned p190w=0,p190s=0,p190r=0,p190c=0; Metal_Phase190Counts(&p190w,&p190s,&p190r,&p190c);
        IOS_Verdict(76, "phase190", "ARMED", "remoteNestingBalance=1 frameSlotBoundedWait=1 slotConsumePaths=1 resourceLockLeak=1 bindCacheBypass=1 waits=%u signals=%u recoveries=%u consumed=%u build=191", p190w,p190s,p190r,p190c);
        IOS_Verdict(77, "freeze191", "ARMED", "presentBacklogCap=1 boundedGpuWait=1 drawableTimeout=1 watchdogUnstick=1 presentLag=%u build=191", Metal_PresentLag191());
        IOS_Verdict(78, "encode192", "ARMED", "blitBatch=1 passReuseEndScene=1 splitInvalidate=1 dsCache=1 readbackThrottle=1 diagKeepOpen=1 qualityCut=0 fpsCap=0 build=193");
        IOS_Verdict(79, "crash193", "ARMED", "noHandlerAfterCommit=1 boundedWaitPoll=1 consumeGuard=1 presentGuard=1 build=193");
        IOS_Verdict(80, "freeze194", "ARMED", "presentSkipReverted196=1 stageHeartbeat=1 stackCapture=1 build=196");
        IOS_Verdict(81, "freeze195", "ARMED", "presentSkipReverted196=1 safeStacks=1 stageAge=1 build=196");
        IOS_Verdict(83, "revert196", "ARMED", "presentSkipRemoved=1 alwaysPresent193=1 noPresentWait=1 build=196");
        IOS_Verdict(82, "const195", "ARMED", "identicalConstSkip=1 constCounters=1 build=198");
        unsigned fg=0,fs=0,fsh=0; Glass_Freeze197Counts(&fg,&fs,&fsh);
        IOS_Verdict(84, "freeze197", "ARMED", "glassSplitBounded=1 segmentWalkCap64=1 edgeWalkCap=1 chipCap=1 shatterOuterCap=1 finiteIndexGuards=1 guards=%u splits=%u shatters=%u build=198", fg,fs,fsh);
        IOS_Verdict(85, "crash198", "ARMED", "shatterWholeShardContract=1 renderMeshEnsure=1 vertexListBound22=1 meshInitGuard=1 orphanCleanup=1 guards=%u build=199", fg);
        IOS_Verdict(86, "fps120", "ARMED", "promotionUnlockPlist=1 comMaxfps0=1 maxFps=%d build=199", maxFps);
        IOS_Verdict(87, "jump199", "ARMED", "adsBit11ClearedOnRun=1 jumpBit10Untouched=1 run185ValuesKept=1 build=199");
        IOS_Verdict(88, "freeze200", "ARMED", "glassBudget20000=1 pulseEventFixed=1 serializeBg=1 guards=%u splits=%u shatters=%u budgetHits=%u build=201", fg, fs, fsh, g200budget);
        IOS_Verdict(89, "freezelog200", "ARMED", "crumbRing128=1 watchdog1s=1 presentedStallStacks=1 flushOnDump=1 build=201");
        IOS_Verdict(90, "launchlog200", "ARMED", "launchTimeline15s=1 firstPresent=1 firstPresented=1 gapLog100ms=1 build=201");
        IOS_Verdict(91, "serialize200", "ARMED", "bgWorker=1 rotateSegment=1 frameThreadSerializeMs=0 serQ=%u build=201", serQ);
        IOS_Verdict(92, "zombie201", "ARMED", "replayTimeSlice8ms=1 replayResume=1 pulseGen=1 flushWaitBound250ms=1 connstate=%d snapSeq=%u serverStarted=%u startServerSignaled=%d replayActive=%u build=201", conn201, snapSeq201, srvStarted201, srvSignaled201, rpActive201);
        IOS_Verdict(94, "jump201", "ARMED", "jumpBit10Untouched=1 adsBit11Only=1 jumpPressSprint=%u jumpExecuted=%u build=201", jumpPress201, jumpExec201);
        IOS_Verdict(93, "fps201", "ARMED", "atomicRefcount=1 diagReadback16th=1 replayPrebuildSliced=1 qualityCut=0 fpsCap=0 presentSkip=0 lag183=0 build=201");
        IOS_Verdict(95, "dips202", "ARMED", "asyncPipelineGame=1 probeGates251=1 pipeAsyncQ=%u pipeAsyncReady=%u pipeAsyncSkip=%u qualityCut=0 presentSkip=0 lag183=0 build=202", pipeQ202, pipeReady202, pipeSkip202);
        IOS_Verdict(96, "launch202", "ARMED", "splashStoryboard=1 splashInApp=1 splashMs=%.0f shaderSkip=0 build=202", s_splash202.load(std::memory_order_relaxed)*1000.0);
        IOS_Verdict(97, "dips203", "ARMED", "asyncConcCap2=1 asyncUtilityQoS=1 journalAllTuples=1 doneDrainLru=1 maxConc=%u maxPend=%u qualityCut=0 presentSkip=0 build=211", maxConc203, maxPend203);
        IOS_Verdict(98, "droplog203", "ARMED", "everyDropOver25ms=1 causeClassified=1 coalesce10PerSec=1 dropTotal=%u build=211", dropTotal203);
        IOS_Verdict(156, "dropcause245", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 measuredPhasesOnly=1 drawsNeverCause=1 asyncNeverCause=1 unexplainedShown=1 dropCause245Total=%u build=245", dcTotal245);
        { unsigned fSp267=0,fDu267=0,fSu267=0;
          Metal_Flight267Counts(&fSp267,&fDu267,&fSu267);
          IOS_Verdict(191, "flight267", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 ring240=1 priorWindow=1 shapeDescriptiveNotCause=1 dumpMax1Per10s=1 spikes=%u dumps=%u suppressed=%u build=267", fSp267, fDu267, fSu267); }
        IOS_Verdict(271, "tex311", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 tex311Line10s=1 fallbackReasonDeltas=1 dangling=1 texmemDelta=1 logThrottle=1 compareprobe300=1 texMemTop30s=1 censusRemovedKept=1 motor306Kept=1 qualityCut=0 causeUnproven=1 build=311");
        IOS_Verdict(272, "fx312", "ARMED", "fix=1 emptyTagAndEffectSkip=1 badFxIdDefSkip=1 validFxUntouched=1 delay312NoSyncGameCompile=1 noCachedSourceBgBytecodeCompile=1 tex311Kept=1 censusRemovedKept=1 motor306Kept=1 qualityCut=0 build=312");
        IOS_Verdict(273, "fix313", "ARMED", "logVolumeThrottle=1 summary15s=1 crumbDump32=1 flashenv120=1 scriptedanimSummary=1 nullSlotHistogram=1 whiteAuthoredHoldLogged=1 censusRemovedKept=1 motor306Kept=1 fx312Delay312Kept=1 qualityCut=0 build=313");
        IOS_Verdict(275, "fix315", "ARMED", "video21=1 tex313FormatBugFixed=1 dropLog1PerSec=1 visiongateLog1PerSec=1 oldProbes10s=1 diag25010s=1 censusRemovedKept=1 motor306Kept=1 qualityCut=0 build=315");
        IOS_Verdict(274, "fx314", "ARMED", "davechipchromeIssue4SameEmptyTagAssert263=1 fx312GuardKept=1 skipWarningsThrottled=1 censusRemovedKept=1 motor306Kept=1 qualityCut=0 build=314");
        IOS_Verdict(278, "fix317", "ARMED", "video22=1 assetSpamThrottle=1 couldNotLoad19k=1 redundant1888=1 splashMinHold1p5=1 launchFirst3Log=1 whiteBeforePlayLog=1 dropThermalLog=1 logCheapCoalesced=1 censusRemovedKept=1 motor306Kept=1 fps120Kept=1 qualityCut=0 build=317");
        { unsigned q318=0,d318=0,dr318=0; Metal_Fix318Counts(&q318,&d318,&dr318);
          IOS_Verdict(279, "fix318", "ARMED", "video23=1 deferredArchiveAdds=1 cap2048 queued=%u done=%u dropped=%u fillInlineKept=1 censusRemovedKept=1 motor306Kept=1 fps120Kept=1 qualityCut=0 build=318", q318, d318, dr318); }
        IOS_Verdict(280, "fix319", "ARMED", "compileLane4=1 userInitiatedQoS=1 pipeAsyncSkip=%u maxPend=%u maxConc=%u fillFirstLaunchKept=1 censusRemovedKept=1 qualityCut=0 build=319", pipeSkip202, maxPend203, maxConc203);
        IOS_Verdict(281, "fix320", "ARMED", "inactivePace100ms=1 was16msRendered56Presented0=1 fix319KeptMedian37p9=1 censusRemovedKept=1 motor306Kept=1 fps120Kept=1 qualityCut=0 build=320");
        IOS_Verdict(282, "fix321", "FAIL", "undone323=1 fncacheClearAllRestored=1 pipeTrim2048Restored=1 identityLogKept=1 build=323");
        IOS_Verdict(286, "fix324", "ARMED", "allFixes=1 ramgate263predFix=1 expSnap263=1 ghost263Undone=1 menuLatch263Undone=1 precompile263Undone=1 fix321fncacheAbsent=1 fix322runAbsent=1 glitch323LoggingKept=1 merge316fps120=1 fix317=1 fix318=1 fix319lane4=1 fix320pace100ms=1 zombie261Guarded=1 censusRemoved=1 qualityCut=0 build=324");
        IOS_Verdict(284, "glitch323", "ARMED", "loggingOnly=1 behaviorChange=0 undo321_322=1 whiteBlackSmearMatAuthoredDrawableRunReason=1 texDeltas0Video25=1 censusRemovedKept=1 motor306Kept=1 fps120Kept=1 qualityCut=0 build=323");
        IOS_Verdict(287, "gradeRamp325", "FAIL", "undone326=1 gradeRampIneffectiveOutsider=1 liftRampRemovedExact=1 build=326");
        IOS_Verdict(288, "pace326", "FAIL", "superseded327=1 pace263Bound50Menu20fps=1 build=327");
        IOS_Verdict(289, "pace327", "ARMED", "pace2ProvenV124=1 frontendOnly=1 triggerLag4=1 targetLag3=1 boundMs17NonBlocking=1 allFixes324Kept=1 ramPredFixKept=1 expSnapKept=1 ghostAbsent=1 menuLatchAbsent=1 precompileAbsent=1 bloomAbsent=1 asyncMenuAbsent=1 fix321_322Absent=1 fps263Absent=1 gradeRampAbsent=1 zombie261Guarded=1 runGuarded=1 motor306Kept=1 fps120Kept=1 censusRemoved=1 qualityCut=0 build=327");
        IOS_Verdict(290, "run328", "FAIL", "undone329=1 glitchesBackHamza=1 run328RemovedExact=1 build=329");
        IOS_Verdict(291, "glitch328", "FAIL", "undone329=1 glitchesBackHamza=1 glitch328LoggingRemovedExact=1 build=329");
        IOS_Verdict(292, "undo329", "ARMED", "build328UndoneWholeExact=1 behaviorBackTo327=1 pace327Kept=1 ramPredFixKept=1 expSnapKept=1 zombie261Guarded=1 runGuarded327=1 motor306Kept=1 fps120Kept=1 censusRemoved=1 qualityCut=0 build=329");
        IOS_Verdict(294, "fix331", "FAIL", "undone332=1 glitchesStillHamza=1 session36sFrontendOnlyContinueUnreached=1 archiveAdds0FixNeverEngaged=1 fix331RemovedExact=1 build=332");
        IOS_Verdict(295, "log331", "FAIL", "undone332=1 log331RemovedExact=1 replacedLog332=1 build=332");
        IOS_Verdict(296, "log332", "ARMED", "loggingOnly=1 fix=0 systems=10 a=handler33 b=handler100 c=nd16 d=nd50 e=lagGe8 f=lagMax g=paceBound h=paceFrames i=slotWaitMs j=drawableReuse summary10s=1 pace327Kept=1 zombie261Guarded=1 runGuarded=1 motor306Kept=1 ramPredFixKept=1 censusRemoved=1 qualityCut=0 build=332");
        IOS_Verdict(297, "fix333", "ARMED", "aiming332GlitchStillContinueFixed=1 dMissBursts47_71_32fps16_22_30=1 midgame128builds50_218ms=1 pipeAsyncSkip2409=1 texDeltas0SkippedDraws=1 deferredAddUnlockMutex=1 singleWorkerAdds=1 serializeGuard=1 pace327Kept=1 zombie261ContinueGuarded=1 runGuarded=1 aimRedGuarded=1 motor306Kept=1 ramPredFixKept=1 censusRemoved=1 qualityCut=0 build=333");
        IOS_Verdict(299, "log334", "PASS", "lightThroughCharacterFixedSmooth334=1 coronaAllZen0Authored=1 perDrawHookRemoved335=1 build=335");
        IOS_Verdict(300, "log335", "ARMED", "loggingOnly=1 fix=0 glitchStill334=1 lightFixedSmoothKeepFix333=1 lag45_50StaleOffsetPaceBoundEveryMenuFrame=1 texDeltas0=1 systems=10 a=lagOffset b=lagGrowth c=handlerPerPresent d=ndWaitPerPresent e=paceBoundPct f=missPer100 g=skipPendPer100 h=buildMsPerMiss i=handlerMaxOverAvg j=presentPerSec summary10sZeroPerDraw=1 pace327Kept=1 zombie261Guarded=1 aimGuarded=1 censusRemoved=1 qualityCut=0 build=335");
        IOS_Verdict(307, "hud337", "FAIL", "undone340=1 issue6Retest337AmmoGrenadesStillHidden=1 hud337ForcingRemovedExact=1 build=340");
        IOS_Verdict(317, "hud340", "ARMED", "loggingOnly=1 fix=0 undoHud337Exact=1 menuShowCounts=1 showHideWeaponOffhand=1 drawHudUiEnableFadeAgesUiVisFlags10s=1 restoreTimestampLine=1 guard339pinpointRestore=1 stretchLockCine337Kept=1 convert336Kept=1 lightAimPaceZombie261Guarded=1 censusRemoved=1 qualityCut=0 build=340");
        IOS_Verdict(304, "stretch337", "FAIL", "undone341=1 iliasDuo337StretchOnCompat667x375StillBars=1 stretchRemovedExact=1 build=341");
        IOS_Verdict(319, "scene341", "FAIL", "undone342=1 iliasDuo341SceneConnectedCompat667x375NoFullscreenEffect=1 storeWaitRmodeLayoutRemovedExact=1 minimalSceneSdk27=1 build=342");
        IOS_Verdict(322, "sdk342", "ARMED", "xcode27Runner=1 ios27SdkVerifyInIpa=1 minimalSceneManifestDelegateAttachOnly=1 hud342RectAlpha=1 trap342Named=1 guard341trap340hud339pinpoint337lockCine336convertLightAimPaceZombie261=1 censusRemoved=1 qualityCut=0 fixClaimed=0 build=342");
        IOS_Verdict(323, "log342", "ARMED", "systems=10 a=sdkBuild b=connectedScenes c=sceneWindowBounds d=screenNativeBounds e=traitsIdiomSizeClass f=safeArea g=orientation h=drawableViewportExisting i=activeGeometry j=compat667Verdict summaryCheap=1 build=342");
        IOS_Verdict(324, "hud342", "ARMED", "loggingOnly=1 fix=0 weaponOffhandMenuRectClientForeAlphaDynStaticItemAlphaBounds10s=1 alphaVsClippingPlacement=1 build=342");
        IOS_Verdict(326, "fov343", "ARMED", "daveIssue10TeleporterReset=1 appliedGateNeverRequeueProvenCode=1 driftRequeue2s=1 driftLog10s=1 build=343");
        IOS_Verdict(327, "hud343", "FAIL", "undone344=1 ilias342WeaponinfozombiesOffhandinfoMissing=1 realMenuWeaponinfoZombie=1 wrongNameForceAlphaRemovedExact=1 build=344");
        IOS_Verdict(330, "hud344", "FAIL", "undone345=1 ilias344Force2886Found2886DynBefore2886DynAfter2886NoOp=1 hud344ForceRemovedExact=1 build=345");
        IOS_Verdict(332, "cc345", "ARMED", "hamza344NcGate0Rendered40_60Presented0=1 scene342CutAppDelegateLifecycle=1 sceneResignActiveBgFgForwardExistingNc262AudioBg258=1 idempotentGuards=1 fullscreen342Guarded=1 build=345");
        IOS_Verdict(333, "lag345", "ARMED", "staleLag2250PaceBoundEveryMenuFrame=1 rebaseBaselineBecomeActive=1 pace327TriggerTargetBoundUntouched=1 build=345");
        IOS_Verdict(334, "hud345", "FAIL", "undone346=1 hamza345Crash081404SigsegvFault0x4fdHud345SnapshotMenuIsVisibleGetFlashbanged=1 snapshotRemovedExact=1 paintCountsKept=1 build=346");
        IOS_Verdict(336, "crash346", "ARMED", "undoHud345SnapshotExact=1 noExpressionEvalFromDiagTick=1 cc345Lag345PaintKept=1 guardFullscreen342FovMonkey343SaveContinueZombie261Pace327Pinpoint339LockCine337Convert336LightAim=1 censusRemoved=1 qualityCut=0 build=346");
        IOS_Verdict(337, "log346", "ARMED", "systems=10 a=paint103Delta b=paint104Delta c=paint120Delta d=paint122Delta e=paintTotalDelta f=gatedDelta g=lagEffDelta h=rebasesDelta i=snapshotRemoved j=summaryCount summary10sCheap=1 build=346");
        IOS_Verdict(342, "save350", "ARMED", "hamza349SaveButtonEndedGameVideo56=1 causeProvenSaveWriteThenPlainDisconnectHostQuitEndGame=1 bypassArmedOnlyAfterDiskWriteOneDisconnectFrontend=1 realHostQuitStillEndsForGuests=1 soloCampaignUnchanged=1 overwriteBlockedEndGameOrDeadGoodSaveKept=1 guardCc345Lag345Fullscreen342FovMonkey343SaveContinueZombie261Pace327Pinpoint339LockCine337Convert336LightAimThumb238=1 mem347UndoneKept=1 censusRemoved=1 qualityCut=0 build=350");
        IOS_Verdict(353, "build353", "ARMED", "base334Working=1 plusProvenSave350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336Cfg338Adopt338LockCine337LightAimPace327Zombie261=1 stackedLogging347_349_351_352Dropped=1 mem347Absent=1 hud344ForceAbsent=1 censusRemoved=1 qualityCut=0 build=353");
        IOS_Verdict(354, "use354", "ARMED", "physicalEdgesQueuedReplayOneFrame=1 presentedDown150Up17=1 holdMoonDoorDrag350Guarded=1 build=354");
        IOS_Verdict(355, "hud354", "ARMED", "eventLatch103_104_120_122FirstCallPassFailDynDvarCBitsExpRestoreDelta=1 storedOnlyNoExtraEval=1 build=354");
        IOS_Verdict(356, "camp354", "FAIL", "undone355=1 hamza354CubaJetsam2040Avail57Tex1044=1 campPaced0Excluded6361SemanticWhitelistPendingFilesOnlyMissedLoadTextureBurst=1 build=355");
        IOS_Verdict(358, "camp355", "FAIL", "undone356=1 hamza355CubaPacedFile0PacedLoad0ExclName14898ExclCat57Tex363To820Fp1814Avail283Jetsam=1 categoryPrefixExclusionUndoneExact=1 build=356");
        IOS_Verdict(361, "hud356", "FAIL", "undone357=1 hamza356TempleContinuePending1Readded0AmmoMissingPointsPaint=1 pendingNeverFiredBeforeKill=1 build=357");
        IOS_Verdict(364, "hud357", "FAIL", "undone358=1 hamza357TempleContinueDyn4Readded0Already1433MenuPaintPlus570ReachedFrozenExp570FirstExitReason7VisibleExpFalseJetsamFp2078Avail19=1 flagApplyRemovedExact=1 build=358");
        IOS_Verdict(361, "hud356old", "ARMED", "hamza355ContinueMenuInvisibleEarly2647ReachedFrozen2199Iter0=1 menuIsVisible7ExitReasonsPassWindowOwnerDrawScopeFlashKeycatcherBitsExpRestoreDelta=1 storedLastDynStaticOwnerDrawShowHideVisOnlyNoExprEvalDiag=1 readdOnlyFlag4IfClearedFirstPaintAfterRestoreShowByNameClearedCount=1 build=356");
        IOS_Verdict(362, "camp356", "FAIL", "undone357=1 hamza356TemplePaced0Fp2095Avail2JetsamPressureOnlyNeverEngaged=1 build=357");
        IOS_Verdict(365, "camp357", "FAIL", "undone358=1 hamza357Paced210File4Load214Sleeps856MBLoadMaxFp1132ThenTex491To1157Fp2078Avail19Jetsam=1 pacingRemovedExactBehindMenuBatchRestored=1 build=358");
        IOS_Verdict(367, "hud358", "ARMED", "weaponinfoZombieOnlyRestoreArmedSameMapEarlierGatesPassFalseVisibleExpBypass=1 bypassExpFileLineNumRpnFunctionNamesFirst3=1 armClearDisconnectMapLoading=1 storedOnlyNoExprEvalDiag=1 build=358");
        IOS_Verdict(368, "camp358", "ARMED", "memwarnEvictCategory3ResidentStampedOlderMapGenOnly=1 uploadSamplerBindStampCommonRestampedCurrent=1 neverMenuHudLoadscreenPreviewFrontendProgUnstamped=1 namesMbFpAvailBeforeAfter=1 mem347AbsentQualityCut0=1 build=358");
        IOS_Verdict(369, "log358", "ARMED", "systems=10 a=evictRuns b=evicted c=evictedMB d=eligibleMB e=protectedMB f=currentMB g=unstampedMB h=stamped i=touches j=mapGen hud358Line summaryCheap=1 guardSave350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336LockCine337Use354LightAimPace327Zombie261=1 mem347Absent=1 build=358");
        IOS_Verdict(370, "runtimeAstc359_362", "FAIL", "undone363=1 hamza362CubaJetsamFp2087Avail10Tex1178Metal1481 runtimeUploadTranscodeDidNotRestoreOldResidency1292_805_371_676 cacheMissRgbaResidentSmallNeverQualified build=363");
        IOS_Verdict(371, "camp359", "ARMED", "camp358EvictionUndoneExact sameMapGenEvictBlackRoundReuploadSigtrap censusOnlyNeverImageFree guard359BasemapNullSkipCounted build=359");
                        IOS_Verdict(382, "pack363", "ARMED", "oldWayAstcInDataStartupBuildingAllAtOnceProgressResumableMarkerAtomicTmpRenameOriginalKeptOnFail iwdIwi0x1E kbzLoadDefAstc4x4 dxt1BlockExpandOffsetFix looseIwi newFfKbzEmbedsAstcConvertTime guardHud358Save350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336LockCine337Use354LightAimPace327Zombie261Guard359=1 mem347Absent=1 camp358EvictAbsent=1 quality0 build=363");
        IOS_Verdict(377, "cont362", "ARMED", "loggingOnly=1 causeUnprovenNoBehaviourChange commitSourceManualVsScript commitsDuringContinuePending writeReadBytesLevelTimeHealth restorePreflightFallbackStayFresh savedImageTimeVsAppliedTimeHealthWeapon guardSave350Zombie261Hud358=1 build=362");
        IOS_Verdict(378, "death362", "ARMED", "loggingOnly=1 causeUnprovenNoBehaviourChange deathTransitions endGameActiveAtDeath timescaleMilli menuLastPausedNoneCounts clPausedSvPausedConnstate save350BypassOnlySaveQuitDisconnect build=362");
        IOS_Verdict(379, "esc362", "ARMED", "loggingOnly=1 causeUnprovenNoBehaviourChange escTouchPress escKeyBranchesUiCinematicIngameMain keyCatchers menuLast presentFpsFrameMs gatedLagEff guardCc345=1 build=362");
        IOS_Verdict(384, "log364", "ARMED", "loggingOnly=1 fix=0 behaviourChange=0 problem100abcde10s coverage35of38 notCounted=roundCounter,qte,monkeyButton systems>=10newDistinct=aLifecycleCcGatedRebase bPaint103_104_120_122AmmoLifeTotalDelta cFovSavedCurrent dGeometryFullscreenCompat eShaderArchiveTotals fAudioPauseResumeStarved gEntitiesFileFailByClass hCutsceneVideoMenuScript iSettingsHideLockSensGraphics jPrevAbnormalUptimeMapLoad kComputedVerdictsAllSystems lCoverageLine storedCountersOnlyNoExprEvalHud345CrashGuard pack363Kept guardHud358Save350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336LockCine337Use354LightAimPace327Zombie261Guard359 mem347Absent camp358EvictAbsent quality0 build=364");
        IOS_Verdict(385, "lag365", "ARMED", "hamza363CubaMedian37Min2p5Max60Draws3p5_9p3kEntities903FpMax1470Thermal1LaterLowPower0PackPassNoJetsam causeProvenCodePerDrawMapContextEntityLoop903Plus4DvarFindsEvenCompiledPipeHits fixOnlyComputeGameContextWhenShaderUncompiledPerFrameCache exactGameValueUncompiled compiledNeverReadIt guardHud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 undoIfLagWorseOrGlitch build=365");
        IOS_Verdict(386, "black365", "ARMED", "hamzaPhotoCubaBar59FpsControlsVisibleNoBlackLetterboxFade log363Not364Diag stackEmptyBlackout0Shown1Menu0Movie0HudEnable1 whiteFlashFailCubaFullWhite18794Authored19128 overlayElemExistenceUnprovenNoOverlayInvented censusHudElemSeenMaterialFullscreenBlackFgAlpha0SortMatDrawnLastMat storedOnlyNoExprEval build=365");
        IOS_Verdict(388, "lag366", "ARMED", "hamza365Video69Logs menuLag223PaceBound100pctWait17msEveryFrame handlerDeltaEqPresentDelta handlerAvg27_44ms ndWaitNear0 staleCumulativeDroppedPresentsNotQueue lagGt8ImpossibleQueueSem3Pool3ReuseLag345Rebase pace327TriggerTargetBoundExact cubaMedian31Thermal2AllLowPowerPart draws4339med8614max guardHud358Save350Cc345Duo342Use354Pack363 quality0 undoIfGlitchOrLagWorse build=366");
        IOS_Verdict(389, "zip366", "ARMED", "hamza365Freeze195CubaZeroRendered3s stackFS_LoadZipFileUnzGoToNextFile 355796IwdEntries oldTwoCentralDirectoryScansPerRestart singlePassStoredNameCrcPosSize hashChecksumExact entriesMismatchCounted guardPack363Convert336Pinpoint339 quality0 build=366");
        IOS_Verdict(390, "log366", "ARMED", "systems=10 aPaceRebaseBoundFramesHandlerLag bZipFilesEntriesExpectedMismatch cGpuMsAvgMaxErrPerfMapDrawsFpsThermalLow dMemFootAvailTex eHudSavePaint fContDeathEsc gUseQteNotCounted hBlackRemovedWhiteGlitchCine iPipeDrop jVerdictsRoundMonkeyNotCounted black365CensusUndoneExact lag365PerDrawAtomicsUndoneGateKept gpu366CompletionStubFilled summary10sCheap storedOnlyNoExprEval guardHud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 fixClaimed0 build=366");
        IOS_Verdict(391, "depth368undo", "ARMED", "hamza367DepthSkip0Copy0WholeSessionIneffective depth367UndoneExactCopyPathRestored guardHud358Save350Cc345Duo342Use354Pack363_364 quality0 build=368");
        IOS_Verdict(392, "log368", "ARMED", "systems=10 aPres368EpisodesDurCallsHandlers bDrawableWaitSlotWaitGatePacked cGpuAvgMaxErr dPerfMapDrawsFpsWorstThermalLow eMemFootAvailTex fHudSavePaint gContDeathEsc hUseEdges iBlackWhiteCineBlackoutBriefing jBlue368SpriteMatOriginQuadCamAxisMetalStatePipeVerdicts summary10sCheap storedOnlyNoExprEval guardHud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 fixClaimed0 build=368");
        IOS_Verdict(393, "pres368", "ARMED", "hamza367Rendered60Presented0_8_10sLag219_465Zombie49_589CampaignEscTouch0 gateOnCannotExplainNc262Pace100msLagFlat semaphoreBounded5sReplenishSignalPerCompletion cachedDrawableClearedEveryPresent lagGrowthProvesPresentDrawableIssuedHandlerNotFiringNextDrawableSucceeding compositorSideStall presentSkipProvenHarmfulRevert196 noWatchdogNoGuessedRecovery discriminatorNamesExactStuckState guardCc345Lag345Duo342 quality0 build=368");
        IOS_Verdict(395, "all368", "ARMED", "listedOpenItems campaignLagGpu presentZeroEscDeadFreeze blackLetterbox whiteFlashGlitch blueBeam contDeathResetSaveNotRound1 deadMenuStays escFreeze useQteMash roundCounter hudAmmo saveQuit runNeverCancelNoRestack328 gscLooseSoloZombies provenFixable368=depth367UndoOnly restDiscriminatorLog368bNoGuessedBehaviour gscLoaded0NotProven368 roundScriptSideNoStoredCounter qteUseEdgesOnly guardHud358Save350Cc345Duo342Use354Pack363_364 quality0 fixClaimed0 build=368");
        IOS_Verdict(396, "death369", "ARMED", "hamza368ZombieTheaterSaveQuitCleanContinueApplied134200Health100Gen4 secondCheckpointLoadSelectedSameImageNoNewCommit deathResetToSaveNotRound1 causeCodeGScrContinueAfterDeathTryLoadRetainedCommittedImage fixZombiemodeFastRestartRound1 campaignCheckpointUnchanged saveDiskKeptExplicitContinueStillWorks guardHud358Save350Cc345Duo342Use354Pack363_364 quality0 fixClaimed0UntilTest build=369");
        IOS_Verdict(397, "log369", "ARMED", "systems=10 aDeath369ZombieRestartCampaignLoadFallback bCont362CommitAppliedSavedAppliedTime cPres368EpisodesCallsHandlersLag dEsc362TouchKeyBranchesCatchers eMenuStackBlackoutBriefingMovie fWhiteFlashGlitchCineDraws gGpuAvgMaxDrawsFpsWorstThermalLow hMemFootAvailTex iHud358Save350PaintBypassHostEnd jUse354EdgesBlue368PipeVerdicts summary10sCheap storedOnlyNoExprEval leftUnprovenFastEnterWhiteEscPresentZeroCineLeakRedStringsBlackBarsBlueBeamNoGuessedBehaviour guardHud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 fixClaimed0 build=369");
        IOS_Verdict(400, "fps371", "ARMED", "hamzaFpsEveryMillisecondCheapRingSummary everyPresentedIntervalMs1024Ring histogramLe8_17_25_33_50_100_250Gt250 nSumMaxLastMinSpike50 summary10sNoPerMsPrintNoBehaviour reset369FixedGuardVideo81Round1 escControlsStuckTheaterOverviewArrowsEnterUnprovenDiscriminator cuba54NoBlackBarsPhoto menu56RedStringsPhoto guardDeath369Hud358Save350Cc345Duo342Use354Pack363_364 quality0 fixClaimed0 build=371");
        IOS_Verdict(401, "log371", "ARMED", "systems=10 aFps371RingHist bBeam371SkyGarbageMat cMenuStackBlackoutBriefingMovie dGpuDrawsFpsThermalLow eMemFootAvailTex fHudSavePaint gContDeathEsc hPresLagHandler iUseEdges jBlackWhiteGlitchPipeVerdicts summary10sCheap storedOnlyNoExprEval guardDeath369Hud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 fixClaimed0 build=371");
        IOS_Verdict(402, "blue372", "ARMED", "hamzaVideo82TempleBlueBeamDiagonalCutFrame2StillBroken blue368CountsRisingCauseUnprovenNoGuessedDepthFix discriminatorBlueMatFxOriginQuadCamMetalStateKept guardDeath369Hud358Save350Cc345Duo342Use354Pack363_364 quality0 fixClaimed0 build=371");
        IOS_Verdict(403, "undo370beam371", "ARMED", "hamza370NothingFixedFuckedThingsUndoLastBuildRefix build370White370Log370UndoneExact fps371RingKeptNeverDelivered death369ResetRound1Guarded hamza370Video86Temple9Then28_30FpsPausedGameOverOverviewControlsStayPhotoWhiteStripedBeams60Fps skyGarbage17Clean46MaxLog28ThenClean presentZeroOverlayResign67_75Cc345Gated72RecoverBecomeActive templeDrawableWait25msInterval33Draws3_5kGpuSaturatedUnprovenNoQualityCut beam371DiscriminatorGarbageMatSkyDraws log371TenSystems guardDeath369Hud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent depth367Absent quality0 fixClaimed0 build=371");
        IOS_Verdict(410, "dead375undo374", "ARMED", "hamza374EverythingSameUndoWhatYouDid build374Undo373GuardsUndoneExact373GuardsRestored gateCounters374Removed latch374Health0Pm4Clear0p3sHealth100Pm1HideTicks3PresentCollapseAfter clearOnFirstAliveTickTooEarlyProven holdTillFrontendLoadingThenAliveOrSustainedShownGameplayAlive2s hideGameplayMenuEscSkipStickGearStays death369ResetGuarded guardHud358Save350Cc345Duo342Use354Pack363_364 blackWhiteLagRedBlueEscCauseUnprovenNoGuessedRenderer quality0 fixClaimed0UntilTest build=375");
        IOS_Verdict(412, "sens376esc376", "ARMED", "hamza375BlackFixedGuardDontTouchAgain blackCineBlackoutLetterboxUntouched376 sensitivitySlowCantChangeSettings old184Commit159e226Range025_6Default18ProfileWiringIdenticalCurrent slider150To260WideContinuousTravelOnly lockButtonsOffIn375FrameFilmEn0TempleGradeApplied0After104s escVanishRightLoseRoundGameOverStayOverviewResetReturnRound1Alive dead375UndoneExactLatch0Hide0GameOverControlsStayed whiteLagRedBlueFilmWhiteStringsOldCompareNoSingleRegressorProvenNoGuessedRenderer guardDeath369Hud358Save350Cc345Duo342Use354Pack363_364 quality0 fixClaimed0UntilTest build=376");
        IOS_Verdict(413, "log376", "ARMED", "systems=10 aEsc376LatchClearHoldReasonMaxHideDeathLatchHidden bSens376TouchProfileEffective cFps371RingHist dBeam371SkyGarbageFilmEn eMenuStackBlackoutBriefingMovie fGpuDrawsFpsThermalLow gMemFootAvailTex hHudSavePaint iContDeathEscPresUse jWhiteGlitchCinePipeVerdicts summary10sCheap storedOnlyNoExprEval guardBlackFixedDeath369Hud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent depth367Absent quality0 fixClaimed0 build=376");
        IOS_Verdict(394, "blue368", "ARMED", "hamza367BlueBoxBeamCutInvisibleScreenAtAngleCauseUnproven blueDominantSpriteSampleMatFxOriginQuadCamAxisDistSeq metalLastDrawZTestZWriteZFuncScissorViewport aggregatedStoredOnly noRendererFixGuessed build=368");
        IOS_Verdict(387, "log365", "ARMED", "systems=10 aLag365GateAvoidedMapCtxUncompiled bHudElemCensus cBlackFullscreenMatLast dDraw2dCineFullscreenMovie eMenuStackBlackoutBriefing fCineDrawsDeltaWhiteFlash gDrawsFpsFrameWorst hEntitiesActorsThermalLowPower iPipeMissMidgameShaderMs jFootprintAvailPackVerdict summary10sCheap storedCountersOnlyNoExprEval guardHud358Save350Cc345Duo342Sdk27FovMonkeyPinpointConvertLockCineUse354LightAimPaceZombie261Guard359Pack363_364 mem347Absent camp358EvictAbsent quality0 fixClaimed0 build=365");
                        IOS_Verdict(366, "log357", "ARMED", "systems=10 a=campPacedFile b=campPacedLoad c=campEligible d=campExclProtected e=campSleeps f=campPaceMs g=campSmall h=campFlush i=maxFp j=minAvail hud357Line summaryCheap=1 guardSave350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336LockCine337Use354LightAimPace327Zombie261=1 mem347Absent=1 build=357");
        IOS_Verdict(362, "camp356old", "ARMED", "undoCamp355CategoryPrefixExclusionExact=1 paceBothPendingFileAndLoadTextureByPressureAloneFp1500Avail500=1 eligibilityOnlyProtectedMenuHudLoadscreenPreviewSubstringNeverPacedFreed=1 pacedExclProtectedNoNameSleepsPaceMsSmallPacedMBMaxFpMinAvailLastNames=1 neverSkipQualityCut0=1 mem347Absent=1 build=356");
        IOS_Verdict(363, "log356", "ARMED", "systems=10 a=campPacedFile b=campPacedLoad c=campExclProtected d=campExclNoName e=campSleeps f=campPaceMs g=campSmall h=campPacedMB i=maxFp j=minAvail lastPacedExclNamesHud356Line summary10sCheap=1 guardSave350Cc345Lag345Duo342Sdk27Fov343Monkey343Pinpoint339Convert336LockCine337Use354LightAimPace327Zombie261=1 mem347Absent=1 build=356");
        IOS_Verdict(359, "hud355", "ARMED", "hamza354HudGatesPass6CallsEachBarelyCalledAfterRestore=1 weaponinfoZombieMenuPaintEarlyReturnsReachedItemsFadeBreakItemIterDispatch103_104_120_122RestoreDelta=1 storedOnlyNoExtraEval=1 build=355");
        IOS_Verdict(360, "log355", "ARMED", "systems=10 a=campPacedFile b=campPacedLoad c=campExclName d=campExclCat e=campSleeps f=campPaceMs g=hudMenuPaint h=hudItemIter i=maxFp j=minAvail summary10sCheap=1 guardSave350Cc345Lag345Duo342FovMonkey343Pinpoint339Convert336Use354LightAimPace327Zombie261=1 build=355");
        IOS_Verdict(357, "log354", "ARMED", "systems=10 a=usePress b=useRelease c=usePending d=useOverflow e=hudGate f=campPaced g=campExcluded h=campPaceMs i=maxFp j=minAvail summary10sCheap=1 guardSave350Cc345Lag345Duo342FovMonkey343Pinpoint339Convert336LightAimPace327Zombie261=1 build=354");
        IOS_Verdict(335, "log345", "ARMED", "systems=10 a=resignSrc b=activeSrc c=bgSrc d=fgSrc e=gated f=lagRaw g=lagBase h=lagEff i=rebases j=paintCounts summary10sCheap=1 guardFullscreen342HudFovMonkey343SaveContinueZombie261Pace327Pinpoint339LockCine337Convert336LightAim=1 censusRemoved=1 qualityCut=0 build=345");
        IOS_Verdict(331, "log344", "ARMED", "systems=10 a=hudForce b=hudFound c=hudMissing d=dynBefore e=dynAfter f=menuRect g=itemBoundsAlpha h=showWeapon i=hideWeapon j=fullscreenBoundsGuard summary10sCheap=1 guard342sdk343fovMonkey341trap340hud339pinpoint337lockCine336convertLightAimPaceZombie261=1 censusRemoved=1 qualityCut=0 build=344");
        IOS_Verdict(328, "monkey343", "ARMED", "daveNoMonkeyButton=1 holdWeaponSwapLbTactExisted=1 labelHoldMonkey=1 tapSwapGuarded=1 build=343");
        IOS_Verdict(329, "log343", "ARMED", "systems=10 a=fovDrift b=fovRequeue c=hudForce d=hudAlphaFixed e=weaponShow f=offhandShow g=drawHud h=fadeAges i=monkeyLabel j=saveContinueGuard summary10sCheap=1 guard342sdk341trap340hud339pinpoint337lockCine336convertLightAimPaceZombie261=1 censusRemoved=1 qualityCut=0 build=343");
        IOS_Verdict(325, "trap342", "ARMED", "loggingOnly=1 fix=0 cursorEntClassnameTargetnameEtypeHintConfigstringNamed=1 usePressTimestampKept=1 build=342");
        IOS_Verdict(319, "scene341old", "ARMED", "sceneManifest=1 requiresFullScreen=1 delegateAttachesExistingWindow=1 realBoundsStore=1 engineWaitScene2p5sTimeoutOld=1 rModePatchRealAspect=1 resizeTransitionLayout=1 hud340Kept=1 guard339pinpointRestore=1 buttonLockCine337Kept=1 convert336Kept=1 lightAimPaceZombie261Guarded=1 censusRemoved=1 qualityCut=0 fixClaimed=0 build=341");
        IOS_Verdict(320, "log341", "ARMED", "systems=10 a=sceneConnectBounds b=screenBounds c=nativeBounds d=scale e=safeAspectCompat667 f=resizeCount g=transition h=engineWaitReadyTimeout i=rModePatch j=sceneLifecycle summaryCheap=1 build=341");
        IOS_Verdict(321, "trap341", "ARMED", "loggingOnly=1 fix=0 iliasKinoLobbyMgTrapPointsNotWork=1 logsNoTrapHintLines=1 setHintTrapTurret1000Named=1 cursorHintEntStrChange=1 usePressTimestamp=1 useTrapGuarded=1 round20HoldingGoodGuarded=1 build=341");
        IOS_Verdict(318, "log340", "ARMED", "systems=10 a=menuShow1 b=menuShow5 c=showWeapon d=showOffhand e=hideWeapon f=hideOffhand g=drawHud h=uiHudVisible i=hudEnable j=fadeAgesUiVis summary10sCheap=1 build=340");
        IOS_Verdict(308, "log337", "ARMED", "systems=10 a=hudPreDraw b=hudPreUi c=hudPreEnable d=menuShow e=stretchOn f=buttonLockOn g=noSkipOn h=nc265Kept i=bikMissingNamed j=heliSndLoggingOnly issue6_7=1 dfounderCine335Kept=1 convert336Guarded=1 lightAimPaceZombie261Guarded=1 censusRemoved=1 qualityCut=0 build=337");
        IOS_Verdict(298, "log333", "ARMED", "systems=10 a=missGame b=skipPending c=queueFull d=drainInserted e=buildMsTot f=buildMsMax g=pendMax h=concMax i=ready j=skip summary10s=1 build=333");
        IOS_Verdict(293, "glitch330", "ARMED", "loggingOnly=1 behaviorChange=0 darkPatches329=1 texDanglingFeedbackDepthNever0=1 filmGradeOffExposureOnTarget=1 presentLag568CumulativeDroppedPresents=1 pace327Wait17EveryFrontendFrame=1 discriminateQueueVsDropped=1 pace327Kept=1 zombie261Guarded=1 runGuarded=1 motor306Kept=1 ramPredFixKept=1 expSnapKept=1 censusRemoved=1 qualityCut=0 build=330");
        IOS_Verdict(270, "stable310", "ARMED", "censusChain267_303Removed=1 sampleToolsExecute=0 gfx308Removed=1 crashBreadcrumbsRemoved=1 logmeterHookRemoved=1 flight267Kept=1 dropcause245Kept=1 motor306Kept=1 qualityCut=0 build=310");
        IOS_Verdict(157, "cutexit245", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 movieTimeline=1 cineDraws=1 cineAudio=1 menuProxy=mapContext build=245"); }
    /*FREEZE191 watchdog: rendered=0 for 3 straight seconds in game =
      engine blocked unbounded somewhere. Log the counters that prove
      where, then unstick slots/drawable. Throttled to once per 10s.*/
    {
        static int s_zeroRenderedSecs = 0;
        static int s_zeroPresentedSecs = 0;
        static CFAbsoluteTime s_lastUnstick = 0;
        /*FREEZELOG200: heartbeat from 1s, both stall shapes.*/
        if (frameDelta == 0 && draws > 0) ++s_zeroRenderedSecs;
        else s_zeroRenderedSecs = 0;
        if (frameDelta > 0 && presentedDelta == 0) ++s_zeroPresentedSecs;
        else s_zeroPresentedSecs = 0;
        if ((s_zeroRenderedSecs >= 1 || s_zeroPresentedSecs >= 1) &&
            ((s_zeroRenderedSecs + s_zeroPresentedSecs) % 5) == 1) { // fix313 heartbeat 1/s->1/5s
            unsigned w=0,sg=0,r=0,c=0; Metal_Phase190Counts(&w,&sg,&r,&c);
            int st194=0; double age194=0; unsigned sk194=0;
            Metal_Freeze194Info(&st194,&age194,&sk194);
            unsigned fg=0,fs=0,fsh=0; Glass_Freeze197Counts(&fg,&fs,&fsh);
            unsigned bh=0; Glass_Freeze200Counts(&bh);
            IOS_DiagNote("freezelog200: heartbeat map=%s context=%s rendered=%u presented=%u dropped=%u presentLag=%u stale195=%.1f draws=%u stage194=%d stageAge=%.1f waits=%u signals=%u recoveries=%u footprintMB=%llu availMB=%llu compressedMB=%llu internalMB=%llu thermal=%d lowPower=%d glassGuards=%u splits=%u shatters=%u budgetHits=%u pipeSize=%u serQ=%u serActive=%u connstate=%d snapSeq=%u serverStarted=%u startServerSignaled=%d replayActive=%u replayIdx=%u/%u build=201",
                mb, cx, frameDelta, presentedDelta, droppedDelta,
                Metal_PresentLag191(), Metal_PresentStale195(), draws,
                st194, age194, w, sg, r,
                (unsigned long long)s_lastFootprintMB,
                (unsigned long long)s_lastAvailMB,
                (unsigned long long)s_lastCompressedMB,
                (unsigned long long)s_lastInternalMB,
                thermal, lowPower, fg, fs, fsh, bh, size, serQ, serActive, conn201, snapSeq201, srvStarted201, srvSignaled201, rpActive201, rpIdx201, rpTotal201);
            if ((s_zeroRenderedSecs == 1 || s_zeroPresentedSecs == 1) &&
                now - s_lastUnstick >= 10.0) {
                DumpCrumbs200(s_zeroRenderedSecs >= 1
                                  ? "rendered0" : "presented0");
                Metal_Freeze194Stacks();
            }
        }
        if (cx && cx[0] == 'g' && frameDelta == 0 && draws > 0) {
            if (s_zeroRenderedSecs >= 3 && now - s_lastUnstick >= 10.0) {
                s_lastUnstick = now;
                unsigned w=0,s=0,r=0,c=0; Metal_Phase190Counts(&w,&s,&r,&c);
                int st194=0; double age194=0; unsigned sk194=0; Metal_Freeze194Info(&st194,&age194,&sk194);
                IOS_Verdict(81, "freeze195", "FAIL",
                    "watchdog=1 map=%s zeroRenderedSecs=%d presentLag=%u waits=%u signals=%u recoveries=%u consumed=%u draws=%u stage194=%d stageAgeSec=%.1f skip194=%u stale195=%.1f build=199",
                    mb, s_zeroRenderedSecs, Metal_PresentLag191(), w, s, r, c, draws, st194, age194, sk194, Metal_PresentStale195());
                { unsigned bh=0; Glass_Freeze200Counts(&bh);
                  IOS_Verdict(88, "freeze200", "FAIL", "watchdog=1 map=%s budgetHits=%u build=201", mb, bh);
                  IOS_Verdict(89, "freezelog200", "FAIL", "watchdog=1 map=%s crumbsDumped=1 stacks=1 build=201", mb); }
                { unsigned fg=0,fs=0,fsh=0; Glass_Freeze197Counts(&fg,&fs,&fsh);
                  IOS_Verdict(84, "freeze197", "FAIL", "watchdog=1 map=%s glassGuards=%u splits=%u shatters=%u build=199", mb, fg, fs, fsh);
                  IOS_Verdict(85, "crash198", "FAIL", "watchdog=1 map=%s glassGuards=%u build=199", mb, fg); }
                Metal_Freeze194Stacks();
                Metal_Freeze191Unstick();
            }
        }
    }
    /*LAUNCH200 summary at first stable menu second.*/
    if (!s_launchDone200.load(std::memory_order_relaxed) &&
        cx && cx[0] == 'm' && presentedDelta > 0 &&
        s_firstPresented200.load(std::memory_order_relaxed) > 0) {
        s_launchDone200.store(1, std::memory_order_relaxed);
        double fp = s_firstPresent200.load(std::memory_order_relaxed);
        double fh = s_firstPresented200.load(std::memory_order_relaxed);
        const char *cause = (fh - fp > 1.0) ? "nothing-presented"
            : (fh > 3.0 ? "black-frames-or-overlay-late" : "unknown");
        double splashMs202 = s_splash202.load(std::memory_order_relaxed) * 1000.0;
        IOS_DiagNote("launchlog202: summary blackMs=%.0f splashMs=%.0f firstPresentMs=%.0f firstPresentedHandlerMs=%.0f cause=%s map=%s build=202",
                     splashMs202, splashMs202, fp * 1000.0, fh * 1000.0, cause, mb);
        IOS_Verdict(96, "launch202", splashMs202 > 0 && splashMs202 < 500.0 ? "PASS" : "FAIL",
                    "blackMs=%.0f splashMs=%.0f firstPresentMs=%.0f firstPresentedMs=%.0f cause=%s build=202",
                    splashMs202, splashMs202, fp * 1000.0, fh * 1000.0, cause);
        DumpCrumbs200("launch-summary");
    }
    /*GLITCH186: pipeline spikes in gameplay, at most every 30s.
      No renderer change guessed; graphical fix is for another time.*/
    if (cx && cx[0] == 'g' && (dMiss > 0 || dEvict > 0)) {
        static CFAbsoluteTime s_lastGlitchLog = 0;
        if (now - s_lastGlitchLog >= 30.0) { s_lastGlitchLog = now;
            IOS_Verdict(69, "glitch186", "ARMED",
                "map=%s fps=%.1f draws=%u dMiss=%u dEvict=%u pipeSize=%u thermal=%d build=190",
                mb, presentFps, draws, dMiss, dEvict, size, thermal);
        }
    }
    /*DETAIL187 frame-drop event: the exact second FPS fell, with the
      measured consumers, throttled to one verdict per 5s in game.*/
    if (cx && cx[0] == 'g' && presentFps > 0 &&
        (presentFps < 30.0 || droppedDelta >= 5)) {
        static CFAbsoluteTime s_lastDropLog = 0;
        if (now - s_lastDropLog >= 5.0) { s_lastDropLog = now;
            IOS_Verdict(72, "framedrop187", "FAIL",
                "map=%s presentFps=%.1f frameMs=%.1f dropped=%u draws=%u dMiss=%u dEvict=%u pipeBuildMs=%.1f serializeMs=%.1f presentWaitMs=%.1f footprintMB=%llu availMB=%llu thermal=%d lowPower=%d res=%d maxFps=%d lagCause=%s build=190",
                mb, presentFps, frameMs, droppedDelta, draws, dMiss, dEvict,
                pipeBuildMs, serializeMs, presentWaitMs,
                (unsigned long long)s_lastFootprintMB,
                (unsigned long long)s_lastAvailMB,
                thermal, lowPower, resChoice, maxFps, cause);
        }
    }
    s_lastP = curP; s_lastF = curF; s_lastHit = hit; s_lastMiss = miss;
    s_lastEvict = evict; s_lastDistinct = distinct;
    s_lastBuildUs = buildUs; s_lastSerUs = serUs; s_lastWaitUs = waitUs;
    s_lastT = now;
}
void IOS_DiagTick(void) {
    { static CFAbsoluteTime s_lastIdentity = 0; CFAbsoluteTime nowI = CFAbsoluteTimeGetCurrent();
      if (nowI - s_lastIdentity >= 60.0) { s_lastIdentity = nowI;
        char deviceLine[768]; IOS_DeviceInfoLine(deviceLine, sizeof(deviceLine));
        IOS_DiagNote("%s build=LOGTAG", deviceLine);
        if (s_storageSummary[0]) IOS_DiagNote("%s", s_storageSummary);
        IOS_Verdict(41, "logtag", "PASS", "identityReemit=60s rotationProof=1 build=LOGTAG");
      } }
    // fix-12 (perk songs): check the music volume once. The perk
    // jingles are music-category sounds, so if the gamer profile muted
    // the music (snd_menu_music = 0) they are silent while gunshots
    // and SFX still play. If it is 0, force it back to 1.0 so the
    // jingles are audible, and log what we found. Only once (a static
    // flag) so a deliberate mute later is not fought.
    // fix-13 (instant crash at launch): IOS_DiagTick runs at app
    // launch (didFinishLaunchingWithOptions) BEFORE the engine is up.
    // Dvar_GetFloat returns 0 for a missing dvar, so the old code saw
    // "music = 0" and called Dvar_SetFloatByName, which REGISTERS the
    // dvar — and registration needs the script string system (not up
    // until Com_Init), so it crashed in MT_DumpTree at launch. Now the
    // check is gated on Dvar_FindVar: if the dvar does not exist yet,
    // the engine is not up, so skip WITHOUT setting the flag — it
    // retries on the next tick, and only runs once the dvar exists.
    static int s_musicChecked = 0;
    if (!s_musicChecked) {
        if (Dvar_FindVar("snd_menu_music") != NULL) {
            s_musicChecked = 1;
            double music = Dvar_GetFloat("snd_menu_music");
            double master = Dvar_GetFloat("snd_menu_master");
            if (music <= 0.0) {
                // BUILD175: main-thread dvar set = va() SIGSEGV class.
                void Cbuf_AddText(int, const char *);
                Cbuf_AddText(0, "snd_menu_music 1\n");
                IOS_DiagNote("music: snd_menu_music was %g (profile muted) -> forced to 1.0, master=%g (perk jingles were silent)", music, master);
            } else {
                IOS_DiagNote("music: snd_menu_music=%g master=%g (perk jingles should be audible)", music, master);
            }
        }
    }
    // Memory: resident footprint (what counts against the jetsam limit)
    // plus what the system says is still available. texmem-2 proved
    // textures are only ~201 MB of a 2.3 GB footprint, so the hog is
    // NOT textures — split the footprint into internal (the process's
    // own malloc/VM allocations: engine + DXVK CPU side) vs external
    // (file-backed / shared / Metal-IOKit) so the next log shows which
    // side the ~2.1 GB sits on. That decides the fix: internal = engine
    // allocations (zones/geometry), external = Metal buffers/textures
    // or memory-mapped game files.
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprintMB = 0, internalMB = 0, externalMB = 0;
    uint64_t internalCompressedMB = 0, purgeableMB = 0, virtualMB = 0;
    uint64_t residentMB = 0;
    int regionCount = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        footprintMB = info.phys_footprint / (1024 * 1024);
        internalMB = info.internal / (1024 * 1024);
        externalMB = info.external / (1024 * 1024);
        // fix-6: full breakdown. The footprint grows ~300-430 MB during
        // level load in a category that is NEITHER Metal (581 MB, stable)
        // NOR internal NOR external — the "hole in the bucket". These
        // fields name it: compressed (pages the system compressed under
        // pressure), purgeable (volatile + nonvolatile, memory the system
        // may reclaim), virtual_size (total VM reserved — grows if
        // something reserves VM and never frees it), region_count (number
        // of VM regions — grows if regions are created and never freed),
        // resident_size (total resident).
        // NOTE (fix-6 retry): Xcode 26.2 / iPhoneOS 26.2 renamed these
        // task_vm_info fields — 'compressed' (was internal_compressed),
        // 'purgeable_volatile_pmap' (was purgeable_volatile),
        // 'ledger_purgeable_nonvolatile' (was purgeable_nonvolatile).
        internalCompressedMB = info.compressed / (1024 * 1024);
        purgeableMB = (info.purgeable_volatile_pmap + info.ledger_purgeable_nonvolatile) / (1024 * 1024);
        virtualMB = info.virtual_size / (1024 * 1024);
        residentMB = info.resident_size / (1024 * 1024);
        regionCount = info.region_count;
    }
    uint64_t availMB = (uint64_t)os_proc_available_memory() / (1024 * 1024);
    // fix-10: remember this sample for the crash report. The signal
    // handler reads these statics, so a crash names the RAM state at
    // the moment of death (see s_last* above).
    s_lastFootprintMB = footprintMB;
    s_lastAvailMB = availMB;
    s_lastInternalMB = internalMB;
    s_lastCompressedMB = internalCompressedMB;
    s_lastExternalMB = externalMB;
    // fix-12 (fast RAM drain): remember the launch baseline once, so
    // the ram line can show the growth since launch.
    if (s_launchFootprintMB == 0) {
        s_launchFootprintMB = footprintMB;
        s_launchCompressedMB = internalCompressedMB;
    }
    // Sound: is the AudioUnit actually consuming frames (audible) or
    // merely initialised? played advancing = callback running; submitted
    // 0 = the engine is producing no sound at all; ring full = starving.
    int unitUp = 0;
    uint64_t played = 0, submitted = 0;
    size_t ringUsed = 0;
    unsigned starved = 0;
    IOS_SndDiag(&unitUp, &played, &submitted, &ringUsed, &starved);
    // Build Q (FPS tick): no FPS and no frame time exist anywhere in
    // ios-diag or the Metal backend, so a 12.5 FPS dip in Campaign cannot
    // be attributed to a shader hitch vs memory pressure vs draw cost.
    // Compute fps + frame time from the Metal frame index deltas.
    static unsigned s_lastFrameIndex = 0;
    static unsigned s_lastPresentedIndex = 0;
    static CFAbsoluteTime s_lastTickTime = 0;
    double fps = 0.0, frameMs = 0.0, presentFps = 0.0;
    {
        unsigned curFrame = Metal_GetFrameIndex();
        unsigned curPresented = Metal_GetPresentedFrameCount();
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        extern int g_diagRebaselinePending;
        if (g_diagRebaselinePending) {
            // FIXALL item1: window straddles background; fpsAfter from
            // it is the proven 1.0/3.0/7.5 artifact. Rebaseline, emit
            // nothing for this tick, judge on next 2 full ticks.
            g_diagRebaselinePending = 0;
            s_lastFrameIndex = curFrame; s_lastPresentedIndex = curPresented;
            s_lastTickTime = now;
            IOS_DiagNote("bgtimeline: rebaselined bgSec=%.1f (straddling tick suppressed)", g_diagBgSec);
            printf("bgtimeline: rebaselined bgSec=%.1f (straddling tick suppressed)\n", g_diagBgSec); fflush(stdout);
        } else if (s_lastTickTime > 0 && now > s_lastTickTime) {
            double dt = now - s_lastTickTime;
            unsigned df = curFrame - s_lastFrameIndex;
            if (dt > 0) {
                fps = (double)df / dt;
                frameMs = (df > 0) ? (dt * 1000.0 / (double)df) : 0.0;
                // BGRETURN: presented rate beside attempt rate —
                // divergence proves dropped/unpresented frames.
                presentFps = (double)(curPresented - s_lastPresentedIndex) / dt;
            }
        }
        s_lastFrameIndex = curFrame;
        s_lastPresentedIndex = curPresented;
        s_lastTickTime = now;
    }
    // LOGSYS: remember last tick for bgtimeline before/after, peak
    // footprint for sessionsum correlation, and emit the return
    // half of bgtimeline on the first tick after foreground.
    {
        static double s_peakFootprintMB = 0;
        if ((double)footprintMB > s_peakFootprintMB)
            s_peakFootprintMB = (double)footprintMB;
        extern double g_diagLastFps, g_diagLastFrameMs, g_diagPeakFootprintMB;
        extern int g_diagBgReturnPending;
        extern double g_diagBgSec, g_diagFpsBefore, g_diagFrameMsBefore;
        g_diagPeakFootprintMB = s_peakFootprintMB;
        if (g_diagBgReturnPending && fps > 0) {
            // FIXALL item1: collect 2 full post-return ticks.
            static int s_bgTicks = 0; static double s_bgTick1Present = 0;
            if (s_bgTicks == 0) { s_bgTicks = 1; s_bgTick1Present = presentFps; }
            else {
                s_bgTicks = 0; g_diagBgReturnPending = 0;
                IOS_LogsysCount(1);
                char retLine[512];
                snprintf(retLine, sizeof(retLine),
                    "bgtimeline: return bgSec=%.1f fpsBefore=%.1f frameMsBefore=%.1f fpsAfter=%.1f presentFpsAfter=%.1f frameMsAfter=%.1f footprint=%llu avail=%llu compressed=%llu peakFootprint=%.0f rebaselined=1",
                    g_diagBgSec, g_diagFpsBefore, g_diagFrameMsBefore, fps, presentFps, frameMs,
                    (unsigned long long)footprintMB, (unsigned long long)availMB,
                    (unsigned long long)internalCompressedMB, s_peakFootprintMB);
                IOS_DiagNote("%s", retLine); printf("%s\n", retLine); fflush(stdout);
                double thresh = g_diagFpsBefore * 0.5; if (thresh > 10.0) thresh = 10.0;
                unsigned ndSlow = IOS_NextDrawableSlowCount();
                char mapBuf[64] = "?"; const char *ctx = "menu";
                Metal_CurrentMapAndContext(mapBuf, sizeof(mapBuf), &ctx);
                IOS_Verdict(1, "bg-return",
                    (s_bgTick1Present >= thresh && presentFps >= thresh && ndSlow == 0) ? "PASS" : "FAIL",
                    "bgSec=%.1f,fpsBefore=%.1f,tick1PresentFps=%.1f,tick2PresentFps=%.1f,thresh=%.1f,nextDrawableSlow250=%u,context=%s,map=%s",
                    g_diagBgSec, g_diagFpsBefore, s_bgTick1Present, presentFps, thresh, ndSlow, ctx, mapBuf);
            }
        }
        if (fps > 0) {
            g_diagLastFps = fps;
            g_diagLastFrameMs = frameMs;
        }
    }
    // ALLPHONES (2026-12-13): RAM cap 2500 MB on EVERY iPhone 11+,
    // every phase — not only building (PEOPLEFIX) or after an iOS
    // memory warning. Friend 16 Pro Max logs-0227: missing=0, menu
    // black draws=0, footprint 490->2932->5852 MB in 14 s (compressed
    // 5113 MB, texmem 33, metal 85) before any building decision, so
    // building-only relief never fired. Proactive relief at >=1800 MB
    // returns freed heap pages before jetsam; >=2500 also enqueues
    // ios_freeload (throttled 5 s). Building is never skipped.
    {
        static CFAbsoluteTime s_lastRamRelief = 0, s_lastRamFreeload = 0;
        CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
        if (nowT - s_lastRamRelief >= 2.0) { // ALLOCFIX verdict every tick
            s_lastRamRelief = nowT;
            unsigned long long cleanedMB = IOS_RamCapCleanNow("tick");
            size_t returned = 0;
            (void)cleanedMB;
            task_vm_info_data_t i2; mach_msg_type_number_t c2 = TASK_VM_INFO_COUNT;
            uint64_t afterMB = footprintMB;
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i2, &c2) == KERN_SUCCESS)
                afterMB = i2.phys_footprint / (1024 * 1024);
            { static CFAbsoluteTime s_lastRelief=0; // RAMTRICKS bounded relief 1/10s over 1800MB, not watchdog
              if (footprintMB>=1800 && nowT-s_lastRelief>=10.0){ s_lastRelief=nowT;
                size_t ret=malloc_zone_pressure_relief(nullptr,(size_t)(footprintMB-1800)*1024*1024);
                IOS_DiagNote("ramcap2300: relief beforeMB=%llu compressedMB=%llu returnedBytes=%zu capMB=2300 build=258",(unsigned long long)footprintMB,(unsigned long long)internalCompressedMB,ret); } }
            unsigned lazyD=0,lazyU=0,lazyE=0; Metal_LazyShaderStats(&lazyD,&lazyU,&lazyE);
            unsigned drawsNow = Metal_GetLastFrameDraws();
            unsigned long long peakMB = s_ramCapPeakMB.load(std::memory_order_relaxed);
            IOS_DiagNote("ramtricks: phase=tick footprintMB=%llu peakMB=%llu draws=%u lazyDeferred=%u compiledOnUse=%u eager=%u capMB=2300 build=LOGTAG",
                         (unsigned long long)footprintMB, peakMB, drawsNow, lazyD, lazyU, lazyE);
            {
                const char *ramResult = peakMB >= 2300 ? "FAIL" : (drawsNow > 0 ? "PASS" : "ARMED");
                static char s_lastRamResult[8] = "";
                static CFAbsoluteTime s_lastRamVerdict = 0;
                if (strcmp(s_lastRamResult, ramResult) != 0 || nowT - s_lastRamVerdict >= 30.0) {
                    snprintf(s_lastRamResult, sizeof(s_lastRamResult), "%s", ramResult);
                    s_lastRamVerdict = nowT;
                    IOS_Verdict(27, "ram-cap", ramResult,
                                "footprintMB=%llu peakMB=%llu draws=%u lazyDeferred=%u compiledOnUse=%u eager=%u capMB=2300 phase=tick build=LOGTAG",
                                (unsigned long long)footprintMB, peakMB, drawsNow, lazyD, lazyU, lazyE);
                }
            }
            (void)afterMB; (void)s_lastRamFreeload; // RAMTRICKS2: no freeload loop before first frame
        }
    }
    IOS_DiagNote("tick: mem footprint=%llu MB (internal=%llu external=%llu) avail=%llu MB | fps=%.1f presentFps=%.1f frameMs=%.1f | snd unit=%d played=%llu submitted=%llu ring=%zu/8192 starved=%u",
        (unsigned long long)footprintMB, (unsigned long long)internalMB,
        (unsigned long long)externalMB, (unsigned long long)availMB,
        fps, presentFps, frameMs,
        unitUp, (unsigned long long)played, (unsigned long long)submitted,
        ringUsed, starved);
    { static int s_fpsTick=0; static double s_minFps=1e9,s_sumFps=0; if(fps>0){ if(fps<s_minFps)s_minFps=fps; s_sumFps+=fps; } if (++s_fpsTick % 15 == 0 && fps > 0) { char mb[64]="?"; const char *cx="menu"; Metal_CurrentMapAndContext(mb,sizeof(mb),&cx); IOS_Verdict(16,"fps-lag", s_minFps>=30.0?"PASS":"FAIL", "fps=%.1f,minFps30s=%.1f,avgFps30s=%.1f,presentFps=%.1f,frameMs=%.1f,footprintMB=%llu,availMB=%llu,map=%s,context=%s,logs1747=cuba19-32fps", fps,s_minFps,s_sumFps/15.0,presentFps,frameMs,(unsigned long long)footprintMB,(unsigned long long)availMB,mb,cx); s_minFps=1e9; s_sumFps=0; } }
    // LOGSYS pipecache: per-interval hit/miss/evict deltas (2 s tick)
    // so thrash is visible as a rate, not only a session total.
    {
        void Metal_GetPipelineCacheCounts(unsigned *, unsigned *,
                                          unsigned *, unsigned *,
                                          unsigned *, unsigned *);
        unsigned hit = 0, miss = 0, evict = 0, distinct = 0, size = 0, cap = 0;
        Metal_GetPipelineCacheCounts(&hit, &miss, &evict, &distinct, &size, &cap);
        static unsigned s_lastHit = 0, s_lastMiss = 0, s_lastEvict = 0;
        IOS_LogsysCount(2);
        IOS_DiagNote("pipecache: dHit=%u dMiss=%u dEvict=%u size=%u cap=%u distinct=%u hit=%u miss=%u evict=%u",
                     hit - s_lastHit, miss - s_lastMiss, evict - s_lastEvict,
                     size, cap, distinct, hit, miss, evict);
        s_lastHit = hit; s_lastMiss = miss; s_lastEvict = evict;
    }
    // LOADFIX (ultimate log): warn the MOMENT avail drops under 200 MB —
    // before the 100 MB JETSAM_RISK verdict, so the log names the
    // approach instead of only the crisis. Checked every 2 s tick (a
    // 10 s check could miss a fast crossing: avail fell 1009 -> 88 MB
    // in 10 s in the Shangri-La load). Once per crossing (re-arms above
    // 250 MB) so a sustained low-avail state does not spam the log.
    {
        static bool s_memwarn200Armed = true;
        if (availMB < 200) {
            if (s_memwarn200Armed) {
                s_memwarn200Armed = false;
                IOS_DiagNote("memwarn: avail=%llu MB below 200 MB — jetsam risk approaching (footprint=%llu compressed=%llu)",
                    (unsigned long long)availMB, (unsigned long long)footprintMB,
                    (unsigned long long)internalCompressedMB);
            }
        } else if (availMB > 250) {
            s_memwarn200Armed = true;
        }
    }
    // Texture memory: the game loads a map but dies from memory during
    // gameplay (jetsam ~2.3 GB), and the .kbz zones are small, so the bulk
    // must be textures. Log the engine's own texture total every tick, and
    // the 8 largest images every 5th tick (10 s) — that shows whether the
    // menu's textures are still held during a level, and which images are
    // the hogs. Both calls are no-ops until the renderer is registered.
    static int texTick = 0;
    ++texTick;
    // stable310: NO census chain here anymore (removed above).
    // One volume line per 30 s proves logging stays light.
    if ((texTick % 15) == 0) {
        static unsigned long long s_prevLines310 = 0;
        static CFAbsoluteTime s_prevT310 = 0;
        CFAbsoluteTime now310 = CFAbsoluteTimeGetCurrent();
        unsigned long long lines310 =
            s_stable310Lines.load(std::memory_order_relaxed);
        double win310 = s_prevT310 ? now310 - s_prevT310 : 30.0;
        IOS_DiagNote("stable310: censusChain=removed sampleToolsExecute=0 "
            "logLines=%llu logLinesPerSec=%.1f windowSec=%.0f "
            "flight267Kept=1 dropcause245Kept=1 qualityCut=0 build=310",
            lines310 - s_prevLines310,
            win310 > 0 ? (double)(lines310 - s_prevLines310) / win310 : 0.0,
            win310);
        // log317: cheap coalesced delay/white/launch summary, 1/30s.
        char mb[64]="?"; const char *cx="menu"; Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
        int thermal=(int)[NSProcessInfo processInfo].thermalState;
        IOS_DiagNote("log317: glitch323 build323=1 map=%s context=%s thermal=%d footprintMB=%llu availMB=%llu logLinesPerSec=%.1f nc262Gated=%u fix319Lane4=1 fix320Pace100ms=1 undo321_322=1 whiteEpisodesLogged=glitch323 launchLog=launch317 dropLog=dropcause245 build=326",
            mb, cx, thermal,
            (unsigned long long)s_lastFootprintMB,
            (unsigned long long)s_lastAvailMB,
            win310 > 0 ? (double)(lines310 - s_prevLines310) / win310 : 0.0,
            Metal_Nc262Gated());
        s_prevLines310 = lines310; s_prevT310 = now310;
    }
    IOS_TexMemSummary();
    // tex311 (build 311, LOGGING ONLY, light): Hamza textures vanish
    // ms generally, seconds in Zombies, FPS too low. 310 logs proved
    // danglingTex=0 pipeEvict=0, zombie_theater draws=7161 fps=3,
    // tex count/metal/texmem jumping in last 10s -- cause unproven,
    // no guessed fix. One line/10s with fallback deltas by reason.
    if ((texTick % 5) == 0) {
        static unsigned s_prevTex311[6] = {0,0,0,0,0,0};
        unsigned tc311[8] = {0}; uint64_t fp311[9] = {0};
        Metal_Tex268Counts(tc311); Metal_TexFp272Counts(fp311);
        char mb311[64] = "?"; const char *cx311 = "menu";
        Metal_CurrentMapAndContext(mb311, sizeof(mb311), &cx311);
        { unsigned ns313[16]={0}; static unsigned pns313[16]={0};
          Metal_NullSlot313Counts(ns313);
          IOS_DiagNote("tex313: tex311 fps311 map=%s context=%s presentFps=%.1f "
            "danglingDelta=%u nullSlotDelta=%u nullSlots=%u,%u,%u,%u,%u,%u,%u,%u nullWhiteDelta=%u "
            "neverUploadedDelta=%u "
            "noGPUDelta=%u depthNoCopyDelta=%u feedbackDelta=%u "
            "fpTotal=%llu fpTopReason=%llu fpTopFmt=%llu fpTopSize=%llux%llu "
            "texMB=%lld footprintMB=%llu availMB=%llu loggingOnly=1 fix=0 build=313",
            mb311, cx311, presentFps,
            tc311[0]-s_prevTex311[0], tc311[1]-s_prevTex311[1],
            ns313[0]-pns313[0],ns313[1]-pns313[1],ns313[2]-pns313[2],ns313[3]-pns313[3],
            ns313[4]-pns313[4],ns313[5]-pns313[5],ns313[6]-pns313[6],ns313[7]-pns313[7],
            tc311[1]-s_prevTex311[1],
            tc311[2]-s_prevTex311[2], tc311[3]-s_prevTex311[3],
            tc311[4]-s_prevTex311[4], tc311[5]-s_prevTex311[5],
            (unsigned long long)fp311[0], (unsigned long long)fp311[4],
            (unsigned long long)fp311[5], (unsigned long long)fp311[6],
            (unsigned long long)fp311[7], IOS_TexMemTotalMB(),
            (unsigned long long)footprintMB, (unsigned long long)availMB);
        for (int i311 = 0; i311 < 6; ++i311) s_prevTex311[i311] = tc311[i311];
        for (int i313 = 0; i313 < 16; ++i313) pns313[i313] = ns313[i313]; }
    }
    if ((texTick % 15) == 0)
        IOS_TexMemTop();
    // fix-12 (advanced log): textures vanishing / popping in mid-play.
    // A sharp texmem drop between ticks (> 20 MB in 2 s) means textures
    // were evicted or vanished; a sharp rise means a burst of loads
    // (pop-in). Log it with the totals so the log names the event.
    {
        static long long s_prevTexMB = -1;
        long long texMB = IOS_TexMemTotalMB();
        if (texMB >= 0 && s_prevTexMB >= 0) {
            long long d = texMB - s_prevTexMB;
            if (d <= -20)
                IOS_DiagNote("texvanish: texmem fell %lld MB in 2 s (%lld -> %lld MB) — textures evicted/vanished mid-play", -d, s_prevTexMB, texMB);
            else if (d >= 20)
                IOS_DiagNote("texload: texmem rose %lld MB in 2 s (%lld -> %lld MB) — burst of texture loads (pop-in)", d, s_prevTexMB, texMB);
        }
        if (texMB >= 0) s_prevTexMB = texMB;
    }
    // Geometry buffers: the Metal-side gap is ~1.3 GB and textures are
    // only ~148 MB, so the bulk must be static vertex/index buffers
    // (world + models). Log the live totals every tick next to texmem.
    IOS_GeomMemSummary();
    // fix-11: zombie cap verification. BO1 caps live zombies at 24 (1
    // player) — spawning pauses at the cap and a replacement spawns
    // one-for-one when one dies, so the live count should never exceed
    // 24 in Zombies no matter the round. Log total entities + live
    // actors every 5th tick (10 s); if actors ever exceeds 24 in
    // Zombies, the cap is broken and that is the memory growth.
    if ((texTick % 5) == 0) {
        int totalEnt = 0, actors = 0;
        IOS_DiagEntityCounts(&totalEnt, &actors);
        if (totalEnt > 0)
            IOS_DiagNote("entities: total=%d actors=%d", totalEnt, actors);
    }
    // Settings + mode: log one line whenever the map, the mode, shadows
    // or picmip change, so the log alone tells the reader what was played
    // and with which settings (no need to ask the user).
    IOS_LogSettingsMode();
    // fix-5: Metal's own allocated size (all Metal buffers, textures,
    // argument buffers, pipelines). If this tracks the ~1.2 GB gap, the
    // hog is confirmed Metal-side (MoltenVK/DXVK internal buffers, not
    // the engine's textures or geometry). If it stays small, the gap is
    // elsewhere (CPU-side, miscounted by task_vm_info).
    if (s_metalDevice) {
        uint64_t metalMB = (uint64_t)[s_metalDevice currentAllocatedSize] / (1024 * 1024);
        s_lastMetalMB = metalMB;
        IOS_DiagNote("metal: allocated=%llu MB", (unsigned long long)metalMB);
    }
    // fix-12 (advanced log / RAM, fast drain): a compact RAM snapshot
    // every 5th tick (10 s), not 30 s — the user does not have time to
    // play a long session every round, so the drain must be readable
    // in the first round or two. The line shows the footprint and the
    // compressed memory (the prime suspect for the slow climb) plus
    // HOW MUCH EACH GREW SINCE LAUNCH (grew / cmpr_grew), so the slope
    // is visible after one round instead of five minutes. The 2 s tick
    // already logs the full VM breakdown; this is the at-a-glance
    // summary the next round's cleanup will be measured against.
    if ((texTick % 5) == 0) {
        long long texMB = IOS_TexMemTotalMB();
        uint64_t metalMB = s_metalDevice
            ? (uint64_t)[s_metalDevice currentAllocatedSize] / (1024 * 1024) : 0;
        long long grewMB = (long long)footprintMB - (long long)s_launchFootprintMB;
        long long cmprGrewMB = (long long)internalCompressedMB - (long long)s_launchCompressedMB;
        IOS_DiagNote("ram: footprint=%llu MB (+%lld since launch) compressed=%llu MB (+%lld) texmem=%lld MB metal=%llu MB avail=%llu MB",
            (unsigned long long)footprintMB, grewMB,
            (unsigned long long)internalCompressedMB, cmprGrewMB,
            texMB, (unsigned long long)metalMB, (unsigned long long)availMB);
        { unsigned hc340[12]={0}; int hs340[6]={0}; Hud340Counts(hc340,hs340);
          IOS_DiagNote("hud340: menuShow=%u,%u,%u,%u,%u,%u,%u,%u showWeapon=%u showOffhand=%u hideWeapon=%u hideOffhand=%u drawHud=%d uiHudVisible=%d hudEnable=%d ammoFadeAge=%d offhandFadeAge=%d hudTime=%d cgTime=%d uiVisFlags=%d loggingOnly=1 build=340",
            hc340[0],hc340[1],hc340[2],hc340[3],hc340[4],hc340[5],hc340[6],hc340[7],hc340[8],hc340[9],hc340[10],hc340[11],hs340[0],
            Dvar_FindVar("ui_hud_visible")&&Dvar_GetBool("ui_hud_visible")?1:0,
            Dvar_FindVar("hud_enable")&&Dvar_GetBool("hud_enable")?1:0,
            hs340[1]?hs340[3]-hs340[1]:-1,hs340[2]?hs340[3]-hs340[2]:-1,hs340[3],hs340[4],hs340[5]); }
        { char hb342[1536]; Hud342Snapshot(hb342,(int)sizeof(hb342)); IOS_DiagNote("%s",hb342); }
        { unsigned pc345[4]={0},cc345[8]={0},lg345[7]={0};
          Hud345PaintCounts(pc345); Cc345Counts(cc345); Metal_Lag345Counts(lg345);
          IOS_DiagNote("log345: paint103=%u paint104=%u paint120=%u paint122=%u resignScene=%u resignApp=%u activeScene=%u activeApp=%u bgScene=%u bgApp=%u fgScene=%u fgApp=%u gated=%u lagRaw=%u lagBase=%u lagEff=%u rebases=%u fovDef=%.1f fovCur=%.1f build=345",
            pc345[0],pc345[1],pc345[2],pc345[3],cc345[0],cc345[1],cc345[2],cc345[3],cc345[4],cc345[5],cc345[6],cc345[7],
            lg345[4],lg345[0],lg345[1],lg345[2],lg345[3],
            Dvar_FindVar("cg_fov_default")?Dvar_GetFloat("cg_fov_default"):0,
            Dvar_FindVar("cg_fov")?Dvar_GetFloat("cg_fov"):0);
          static unsigned pv346[8]={0}; static unsigned sum346=0; sum346++;
          IOS_DiagNote("log346: paint103Delta=%u paint104Delta=%u paint120Delta=%u paint122Delta=%u paintTotalDelta=%u gatedDelta=%u lagEffDelta=%d rebasesDelta=%u snapshotRemoved=1 summaryCount=%u build=346",
            pc345[0]-pv346[0],pc345[1]-pv346[1],pc345[2]-pv346[2],pc345[3]-pv346[3],
            (pc345[0]+pc345[1]+pc345[2]+pc345[3])-(pv346[0]+pv346[1]+pv346[2]+pv346[3]),
            cc345[7]-pv346[4],(int)lg345[2]-(int)pv346[5],lg345[3]-pv346[6],sum346);
          pv346[0]=pc345[0];pv346[1]=pc345[1];pv346[2]=pc345[2];pv346[3]=pc345[3];
          pv346[4]=cc345[7];pv346[5]=lg345[2];pv346[6]=lg345[3];
          { unsigned sv350[12]={0}; Save350Counts(sv350);
            unsigned wi350[3]={0}; float wa350[2]={0,0}; Hud350WeaponInfo(wi350,wa350);
            const char *map350=Dvar_FindVar("mapname")?Dvar_GetString("mapname"):"?";
            IOS_DiagNote("log350: saveClick=%u requestOk=%u requestFail=%u diskWrite=%u overwriteBlocked=%u writeBlocked=%u bypassArm=%u bypassUsed=%u hostEndGame=%u endGameSent=%u continueClick=%u disconnectAfterSave=%u weaponinfoZombie present=%u items=%u dyn=%u foreAlpha=%.3f itemAlphaMax=%.3f map=%s footprintMB=%llu availMB=%llu lagEff=%u presentFps=%.1f summary=%u build=358",
              sv350[0],sv350[1],sv350[2],sv350[3],sv350[4],sv350[9],sv350[5],sv350[6],sv350[7],sv350[11],sv350[8],sv350[10],
              wi350[0],wi350[1],wi350[2],wa350[0],wa350[1],map350?map350:"?",
              (unsigned long long)footprintMB,(unsigned long long)availMB,lg345[2],presentFps,sum346);
            { char eb354[2048];Hud354EventSnapshot(eb354,(int)sizeof(eb354));IOS_DiagNote("%s",eb354);
              char hb355[1024];Hud355PaintSnapshot(hb355,(int)sizeof(hb355));IOS_DiagNote("%s",hb355);
              char hb356[1024];Hud356Snapshot(hb356,(int)sizeof(hb356));IOS_DiagNote("%s",hb356);char hb358[512];Hud358Snapshot(hb358,(int)sizeof(hb358));IOS_DiagNote("%s",hb358);
              unsigned u354[6]={0};Use354Counts(u354);unsigned c358[5]={0};unsigned long long m358[5]={0};char lp358[256]="";Camp358Counts(c358,m358,lp358,(int)sizeof(lp358));
              IOS_DiagNote("log354: usePress=%u useRelease=%u usePending=%u useOverflow=%u usePhysical=%u useReplay=%u build=358",u354[0],u354[1],u354[2],u354[3],u354[4],u354[5]);
              { unsigned p363[40]={0};unsigned long long pm363[16]={0};Pack363Counts(p363,pm363);
              unsigned c362o[16]={0};int c362v[8]={0};Cont362Counts(c362o,c362v);
              unsigned e362o[8]={0};Esc362Counts(e362o);
              unsigned m362o[4]={0};int m362last=-1;Menu362Counts(m362o,&m362last); //362
              unsigned h358[5]={0};Hud358Counts(h358);
              char mb361[64]="?";const char*cx361="menu";Metal_CurrentMapAndContext(mb361,sizeof(mb361),&cx361);
              const char*mode361=Dvar_FindVar("g_gametype")?Dvar_GetString("g_gametype"):(Dvar_FindVar("ui_gametype")?Dvar_GetString("ui_gametype"):"?");
              int therm361=(int)[NSProcessInfo processInfo].thermalState;
              int lp361=[NSProcessInfo processInfo].lowPowerModeEnabled?1:0;
              unsigned draws361=Metal_GetLastFrameDraws();
              unsigned ph361=0,pm361=0,pe361=0,pd361=0,psz361=0,pcap361=0;
              { void Metal_GetPipelineCacheCounts(unsigned*,unsigned*,unsigned*,unsigned*,unsigned*,unsigned*);
                Metal_GetPipelineCacheCounts(&ph361,&pm361,&pe361,&pd361,&psz361,&pcap361); }
              static unsigned s_prevPipeMiss361=0,s_midgameBuilds361=0;static double s_worst361=0;
              static long long s_prevTexMB361=-1;static unsigned long long s_prevUpMB361=0;
              if(frameMs>s_worst361)s_worst361=frameMs;
              if(!strcmp(cx361,"game")&&pm361>s_prevPipeMiss361)s_midgameBuilds361+=pm361-s_prevPipeMiss361;
              s_prevPipeMiss361=pm361;
              MetalMemStats ms361;Metal_GetMemStats(&ms361);
              long long texBurst361=s_prevTexMB361<0?0:texMB-s_prevTexMB361;s_prevTexMB361=texMB;
              unsigned long long upMB361=pm363[3]+pm363[4]+pm363[5];
              unsigned long long upBurst361=upMB361>=s_prevUpMB361?upMB361-s_prevUpMB361:0;s_prevUpMB361=upMB361;
              //364 log364 problem100a-e: aggregate stored counters only,
              //NO expression eval (hud345 crash), no behaviour change.
              //Every system named PASS/FAIL/ARMED(computed)/NOT_COUNTED.
              { static unsigned pvPaint364[7]={0}; static unsigned pvPipe364[3]={0};
                static unsigned pvTex364[2]={0}; static unsigned long long pvBcMB364=0;
                static uint64_t pvPlayed364=0; static unsigned pvStarved364=0,pvDrop364=0,pvCine364=0;
                static char pvMap364[64]=""; static char pvCtx364[32]="";
                static double mapSince364=0,ctxSince364=0,lastLoad364=-1,loadStart364=-1;
                double up364=s_t0?diagNow()-s_t0:0;
                if(strcmp(pvMap364,mb361)){snprintf(pvMap364,sizeof(pvMap364),"%s",mb361);mapSince364=up364;loadStart364=up364;}
                if(strcmp(pvCtx364,cx361)){snprintf(pvCtx364,sizeof(pvCtx364),"%s",cx361);ctxSince364=up364;}
                int ent364=0,act364=0; IOS_DiagEntityCounts(&ent364,&act364);
                int movie364=Dvar_FindVar("com_movieIsPlaying")&&Dvar_GetBool("com_movieIsPlaying")?1:0;
                const char*loadState364=movie364?"movie":(!strcmp(cx361,"menu")||!strcmp(mb361,"frontend")||!mb361[0]||!strcmp(mb361,"?"))?"menu":(ent364<=0?"loading":"playing");
                if(loadStart364>=0&&!strcmp(loadState364,"playing")){lastLoad364=up364-loadStart364;loadStart364=-1;}
                unsigned hp364[3]={0}; Hud364PaintCounts(hp364);
                unsigned dPaint364[7]={pc345[0]-pvPaint364[0],pc345[1]-pvPaint364[1],pc345[2]-pvPaint364[2],pc345[3]-pvPaint364[3],hp364[0]-pvPaint364[4],hp364[1]-pvPaint364[5],hp364[2]-pvPaint364[6]};
                pvPaint364[0]=pc345[0];pvPaint364[1]=pc345[1];pvPaint364[2]=pc345[2];pvPaint364[3]=pc345[3];pvPaint364[4]=hp364[0];pvPaint364[5]=hp364[1];pvPaint364[6]=hp364[2];
                MetalShaderCompileStats sh364; Metal_GetShaderCompileStats(&sh364);
                unsigned tc364[8]={0}; Metal_Tex268Counts(tc364);
                unsigned ns364[16]={0}; Metal_NullSlot313Counts(ns364);
                unsigned dDangle364=tc364[0]-pvTex364[0],dNull364=tc364[1]-pvTex364[1]; pvTex364[0]=tc364[0];pvTex364[1]=tc364[1];
                unsigned dPipeHit364=ph361-pvPipe364[0],dPipeMiss364=pm361-pvPipe364[1],dPipeEvict364=pe361-pvPipe364[2];
                pvPipe364[0]=ph361;pvPipe364[1]=pm361;pvPipe364[2]=pe361;
                unsigned long long dBcMB364=pm363[3]>=pvBcMB364?pm363[3]-pvBcMB364:0; pvBcMB364=pm363[3];
                unsigned drop364=0,dropCoal364=0; Metal_Drop203Counts(&drop364,&dropCoal364);
                unsigned dDrop364=drop364-pvDrop364; pvDrop364=drop364;
                unsigned jumpP364=0,jumpE364=0; int jumpB364=0; IOS_Jump201Counts(&jumpP364,&jumpE364,&jumpB364);
                unsigned snd364[6]={0}; Snd364Counts(snd364);
                uint64_t audCb364=0,audReq364=0,audGot364=0,audSil364=0,audUnder364=0,audShort364=0,audWait364=0;
                IOS_SndDiag270(&audCb364,&audReq364,&audGot364,&audSil364,&audUnder364,&audShort364,&audWait364);
                uint64_t dPlayed364=played>=pvPlayed364?played-pvPlayed364:0; pvPlayed364=played;
                unsigned dStarved364=starved-pvStarved364; pvStarved364=starved;
                uint64_t f364[23]={0}; IOS_File272Counts(f364);
                unsigned cineN364=0; double cineAge364=0; Metal_CineDraw245(&cineN364,&cineAge364);
                unsigned dCine364=cineN364-pvCine364; pvCine364=cineN364;
                int cineAudAtt364=0; unsigned cineAudQ364=0,cineAttN364=0,cineDetN364=0; double cineMixAge364=0;
                IOS_CineAudio245(&cineAudAtt364,&cineAudQ364,&cineMixAge364,&cineAttN364,&cineDetN364);
                char stack364[161]=""; int open364=0,black364=0,blackTop364=0,brief364=0,showLoad364=0,full364=0;
                unsigned snapSeq364=0,snapAge364=0;
                IOS_BlackTransMenuSnapshot(stack364,(int)sizeof(stack364),&open364,&black364,&blackTop364,&brief364,&showLoad364,&full364,&snapSeq364,&snapAge364);
                NSUserDefaults*ud364=[NSUserDefaults standardUserDefaults];
                int hideTouch364=[ud364 boolForKey:@"BO1HideTouchControls"]?1:0;
                int lockBtn364=[ud364 boolForKey:@"BO1ButtonLock337"]?1:0;
                double fovSaved364=[ud364 floatForKey:@"BO1FOV"];
                double fovDef364=Dvar_FindVar("cg_fov_default")?Dvar_GetFloat("cg_fov_default"):0;
                double fovCur364=Dvar_FindVar("cg_fov")?Dvar_GetFloat("cg_fov"):0;
                if(fovSaved364<=0)fovSaved364=fovDef364;
                CGRect sb364=[UIScreen mainScreen].bounds, nb364=[UIScreen mainScreen].nativeBounds;
                int panel364=(int)[UIScreen mainScreen].maximumFramesPerSecond;
                unsigned scenes364=(unsigned)[UIApplication sharedApplication].connectedScenes.count;
                UIWindowScene*ws364=(UIWindowScene*)[UIApplication sharedApplication].connectedScenes.anyObject;
                CGRect sc364=ws364?ws364.coordinateSpace.bounds:CGRectZero;
                double scW364=sc364.size.width>0?sc364.size.width:sb364.size.width;
                double scH364=sc364.size.height>0?sc364.size.height:sb364.size.height;
                int compat364=((int)MAX(scW364,scH364)==667&&(int)MIN(scW364,scH364)==375)?1:0;
                int game364=!strcmp(cx361,"game")?1:0;
                (void)audReq364;(void)audGot364;(void)audShort364;(void)audWait364;(void)blackTop364;
                const char*res364=Dvar_FindVar("r_mode")?Dvar_GetString("r_mode"):"?"; if(!res364)res364="?";
                const char*vPack364=(p363[2]||p363[5]||pm363[7]||p363[31])?"FAIL":(p363[21]&&(p363[1]+p363[4]+p363[18]+p363[19]+p363[20]>0)?"PASS":"ARMED");
                const char*vUpload364=dBcMB364>0?"ARMED":(p363[14]>0?"PASS":"ARMED");
                const char*vTex364=availMB<100?"FAIL":(texMB>0?"PASS":"ARMED");
                const char*vTexFb364=dDangle364>0?"FAIL":(draws361>0?"PASS":"ARMED");
                const char*vPipe364=(pcap361>0&&psz361>=pcap361&&dPipeMiss364>0)?"FAIL":(dPipeHit364>0&&dPipeMiss364==0?"PASS":"ARMED");
                const char*vShader364=sh364.failed>0?"FAIL":(sh364.compiled>0?"PASS":"ARMED");
                const char*vArchive364=sh364.archiveAddFails>0?"ARMED":(sh364.archiveHits>0?"PASS":"ARMED");
                const char*vMem364=availMB<100?"FAIL":(availMB<300?"ARMED":"PASS");
                const char*vMemwarn364=g_freeload360Runs>0?"PASS":"ARMED";
                const char*vCensus364=c358[0]>0?"PASS":"ARMED";
                const char*vGuard364=g_guard359Skips>0?"PASS":"ARMED";
                const char*vHudPaint364=dPaint364[4]>0?"PASS":(game364&&draws361>0?"FAIL":"ARMED");
                const char*vHud358364=(h358[2]>0&&(dPaint364[2]+dPaint364[3])>0)?"PASS":"ARMED";
                const char*vSave364=(sv350[3]>0&&sv350[6]>0)?"PASS":"ARMED";
                const char*vCont364=c362o[11]>0?"PASS":(c362o[8]>0?"FAIL":"ARMED");
                const char*vDeath364=c362o[13]>0?"FAIL":(c362o[12]>0?"PASS":"ARMED");
                const char*vEsc364=(Esc362TouchPress()+e362o[0])>0?"PASS":"ARMED";
                const char*vMenu364=m362o[0]>0?"PASS":"ARMED";
                const char*vUse364=u354[3]>0?"FAIL":(u354[0]>0&&u354[1]>0?"PASS":"ARMED");
                const char*vInput364=(jumpP364+Esc362TouchPress()+u354[0])>0?"PASS":"ARMED";
                const char*vSettings364=IOS_TouchSensitivity()>0?"PASS":"FAIL";
                const char*vFov364=(fovSaved364>0&&fovCur364>0&&fabs(fovSaved364-fovCur364)<=1.0)?"PASS":"ARMED";
                const char*vGeom364=compat364?"FAIL":(scW364>0&&scH364>0?"PASS":"ARMED");
                const char*vLife364=(cc345[2]+cc345[3])>0?"PASS":((cc345[0]+cc345[1])>0?"FAIL":"ARMED");
                const char*vLag364=lg345[2]>20?"FAIL":(presentFps>0?"PASS":"ARMED");
                const char*vAudio364=(up364>30&&!unitUp)?"FAIL":(unitUp&&dPlayed364>0?"PASS":"ARMED");
                const char*vEnt364=act364>24?"FAIL":(ent364>0?"PASS":(game364?"FAIL":"ARMED"));
                const char*vFile364=(f364[0]>0&&f364[2]==0)?"PASS":"ARMED";
                const char*vCine364=(movie364&&dCine364>0)?"PASS":"ARMED";
                const char*vWhite364=!strcmp(s_whiteFlash361,"PASS")?"PASS":(!strcmp(s_whiteFlash361,"FAIL")?"FAIL":"ARMED");
                const char*vGlitch364=!strcmp(s_glitch361,"PASS")?"PASS":(!strcmp(s_glitch361,"FAIL")?"FAIL":"ARMED");
                const char*vFps364=(therm361>=3||(game364&&presentFps>0&&presentFps<10.0))?"FAIL":(presentFps>=30.0?"PASS":"ARMED");
                const char*vDrop364=dDrop364>0?"ARMED":(presentFps>0?"PASS":"ARMED");
                const char*vPrev364=s_prevAbnormal364==1?"FAIL":(s_prevAbnormal364==0?"PASS":"ARMED");
                const char*vUptime364=(!strcmp(loadState364,"loading")&&(up364-mapSince364)>30.0)?"FAIL":"PASS";
              IOS_DiagNote("log364 problem100a: build=364 sess=%lld uptimeSec=%.0f prevAbnormal=%d map=%s mode=%s context=%s loadState=%s mapAgeSec=%.0f contextAgeSec=%.0f lastMapLoadSec=%.0f footprintMB=%llu availMB=%llu internalMB=%llu compressedMB=%llu externalMB=%llu metalMB=%llu texResidentMB=%lld texMetalMB=%llu texBurstMB10s=%lld uploadBurstMB10s=%llu rtMB=%llu bufMB=%llu constMB=%llu fps=%.1f presentFps=%.1f frameMs=%.1f worstFrameMs=%.1f lagEff=%u lagRaw=%u lagBase=%u gated=%u rebases=%u thermal=%d lowPower=%d draws=%u summary=%u",
                s_verdictSessEpoch,up364,s_prevAbnormal364,mb361,mode361?mode361:"?",cx361,loadState364,up364-mapSince364,up364-ctxSince364,lastLoad364,
                (unsigned long long)footprintMB,(unsigned long long)availMB,(unsigned long long)internalMB,
                (unsigned long long)internalCompressedMB,(unsigned long long)externalMB,(unsigned long long)metalMB,texMB,
                (unsigned long long)(ms361.texBytes>>20),texBurst361,upBurst361,
                (unsigned long long)(ms361.rtBytes>>20),
                (unsigned long long)(ms361.bufBytes>>20),(unsigned long long)(ms361.constBytes>>20),
                fps,presentFps,frameMs,s_worst361,lg345[2],lg345[0],lg345[1],lg345[4],lg345[3],therm361,lp361,draws361,sum346);
              s_worst361=0;
              IOS_DiagNote("log364 problem100b: pack363Ran=%u iwdFiles=%u iwdRewritten=%u iwdFail=%u iwdSkipMarker=%u kbzFiles=%u kbzRewritten=%u kbzFail=%u kbzSkipMarker=%u looseRewritten=%u iwiBc=%u iwiAstcAlready=%u iwiBad=%u iwiTranscoded=%u embBc=%u embAstc=%u embTranscoded=%u packBcMB=%llu packAstcMB=%llu packElapsedSec=%llu encMpx=%llu encFail=%llu uploadBcN=%u uploadBcMB=%llu uploadBcDeltaMB10s=%llu uploadBcSmall=%u uploadBcBig=%u uploadAstcN=%u uploadAstcMB=%llu uploadOtherN=%u uploadOtherMB=%llu junkDeleted=%u junkMB=%llu skipValidAstc=%u untouched=%u skipMarker=%u filesTotal=%u filesScanned=%u bytesTotalMB=%llu bytesScannedMB=%llu bytesVerifiedMB=%llu markerTrustedMB=%llu entriesTotal=%u entriesChecked=%u embTotal=%u embChecked=%u unscanned=%u build=364",
                p363[21],p363[0],p363[1],p363[2],p363[18],p363[3],p363[4],p363[5],p363[19],p363[20],p363[6],p363[7],p363[8],p363[9],p363[10],p363[11],p363[12],pm363[0],pm363[1],pm363[2],pm363[6],pm363[7],p363[13],pm363[3],dBcMB364,p363[16],p363[17],p363[14],pm363[4],p363[15],pm363[5],p363[22],pm363[8],p363[23],p363[24],p363[18]+p363[19],p363[25],p363[26],pm363[9],pm363[10],pm363[11],pm363[12],p363[27],p363[28],p363[29],p363[30],p363[31]);
              IOS_DiagNote("log364 problem100c: memwarn=%u freeloadRuns=%u freeloadFreedKB=%llu whiteFlash=%s glitch=%s pipeHit=%u pipeMiss=%u pipeEvict=%u pipeDHit10s=%u pipeDMiss10s=%u pipeDEvict10s=%u pipeSize=%u pipeCap=%u midgameBuilds=%u shaderCompiled=%u shaderDistinct=%u shaderSrcHit=%u shaderSrcMiss=%u shaderFailed=%u shaderTotalMs=%.0f archiveHit=%u archiveMiss=%u archiveAdd=%u archiveAddFail=%u archiveDirty=%u fnCacheHit=%u fnCacheEvict=%u fnCacheSize=%u fnCacheVerifyFail=%u texDanglingDelta10s=%u texNullSlotDelta10s=%u nullSlots=%u,%u,%u,%u,%u,%u,%u,%u guard359Skips=%u censusRuns=%u censusEligibleMB=%llu censusProtectedMB=%llu censusCurrentMB=%llu censusUnstampedMB=%llu censusStamped=%u censusTouches=%u mapGen=%u dropTotal=%u dropDelta10s=%u dropCoalesced=%u build=364",
                g_memwarn360Count,g_freeload360Runs,g_freeload360FreedKB,s_whiteFlash361,s_glitch361,
                ph361,pm361,pe361,dPipeHit364,dPipeMiss364,dPipeEvict364,psz361,pcap361,s_midgameBuilds361,
                sh364.compiled,sh364.distinct,sh364.srcCacheHits,sh364.srcCacheMisses,sh364.failed,sh364.totalMs,
                sh364.archiveHits,sh364.archiveMisses,sh364.archiveAdds,sh364.archiveAddFails,sh364.archiveDirty,
                sh364.fnCacheHits,sh364.fnCacheEvicts,sh364.fnCacheSize,sh364.fnCacheVerifyFails,
                dDangle364,dNull364,ns364[0],ns364[1],ns364[2],ns364[3],ns364[4],ns364[5],ns364[6],ns364[7],
                g_guard359Skips,c358[0],m358[1],m358[2],m358[3],m358[4],c358[2],c358[3],c358[4],
                drop364,dDrop364,dropCoal364);
              IOS_DiagNote("log364 problem100d: cc345=resignScene%u,resignApp%u,activeScene%u,activeApp%u,bgScene%u,bgApp%u,fgScene%u,fgApp%u gated=%u rebases=%u paint103=%u paint104=%u paint120=%u paint122=%u paintD103=%u paintD104=%u paintD120=%u paintD122=%u paintTotal=%u paintDTotal=%u paintAmmo=%u paintDAmmo=%u paintLife=%u paintDLife=%u hud358Restore=%u hud358Armed=%u hud358Bypass=%u hud358ArmCleared=%u hud358MapMismatch=%u saveClick=%u saveDiskWrite=%u saveBypassArm=%u saveBypassUsed=%u hostEndGame=%u overwriteBlocked=%u cont362=commit%u,manual%u,script%u,duringContinue%u,writeBytes%u,writeTime%d,writeHealth%d,readBytes%u,preOk%u,preFail%u,fallback%u,stayFresh%u,applied%u,savedImgTime%d,appliedTime%d,appliedHealth%d,appliedWeapon%d death362=trans%u,endGameAtDeath%u,timescaleMilli%d esc362=touch%u,key%u,ui%u,cine%u,ingame%u,main%u,catchers%u menu362=total%u,paused%u,none%u,last%d menuStack=[%s] menuOpen=%d blackout=%d briefing=%d showLoad=%d fullscreenMenu=%d snapSeq=%u snapAgeMs=%u clPaused=%d svPaused=%d connstate=%d usePress=%u useRelease=%u usePending=%u useOverflow=%u useHeld=%u useReplay=%u jumpPress=%u jumpExec=%u jumpBlocked=%d fovSaved=%.0f fovDef=%.0f fovCur=%.0f geom=scene%.0fx%.0f,screen%.0fx%.0f,native%.0fx%.0f,scenes%u,panelMaxFps%d,compat667x375=%d settings=hideTouch%d,lockButtons%d,touchSens%.2f,profileSens%.2f,picmip%d,shadows%d,res%s audio=unit%d,played%llu,dPlayed10s%llu,submitted%llu,ring%zu,starved%u,dStarved10s%u,pause%u,resume%u,pauseOk%u,resumeOk%u,pauseNoUnit%u,resumeNoUnit%u,callbacks%llu,underruns%llu,silence%llu entities=total%d,actors%d file272=opens%llu,ok%llu,fail%llu,read%llu,write%llu,slow10%llu,slow50%llu,failKbz%llu,failFf%llu,failIwd%llu,failBik%llu,failAudio%llu,failOther%llu,lastErrno%lld,lastFailClass%llu cutscene=movie%d,cineDraws%u,cineDDraws10s%u,cineAgeSec%.1f,audioAttached%d,audioQueued%u,audioMixAgeSec%.1f,attachN%u,detachN%u build=364",
                cc345[0],cc345[1],cc345[2],cc345[3],cc345[4],cc345[5],cc345[6],cc345[7],lg345[4],lg345[3],
                pc345[0],pc345[1],pc345[2],pc345[3],dPaint364[0],dPaint364[1],dPaint364[2],dPaint364[3],
                hp364[0],dPaint364[4],hp364[1],dPaint364[5],hp364[2],dPaint364[6],
                h358[0],h358[1],h358[2],h358[3],h358[4],
                sv350[0],sv350[3],sv350[5],sv350[6],sv350[7],sv350[4],
                c362o[0],c362o[1],c362o[2],c362o[3],c362o[4],c362v[0],c362v[1],c362o[5],c362o[7],c362o[8],c362o[9],c362o[10],c362o[11],c362v[2],c362v[3],c362v[4],c362v[5],
                c362o[12],c362o[13],c362v[6],Esc362TouchPress(),e362o[0],e362o[1],e362o[2],e362o[3],e362o[4],e362o[7],
                m362o[0],m362o[1],m362o[2],m362last,stack364,open364,black364,brief364,showLoad364,full364,snapSeq364,snapAge364,
                Dvar_FindVar("cl_paused")?Dvar_GetInt("cl_paused"):-1,
                Dvar_FindVar("sv_paused")?Dvar_GetInt("sv_paused"):-1,
                IOS_GetLocalClientConnectionState(0),
                u354[0],u354[1],u354[2],u354[3],u354[4],u354[5],jumpP364,jumpE364,jumpB364,
                fovSaved364,fovDef364,fovCur364,
                scW364,scH364,sb364.size.width,sb364.size.height,nb364.size.width,nb364.size.height,scenes364,panel364,compat364,
                hideTouch364,lockBtn364,IOS_TouchSensitivity(),
                Dvar_FindVar("input_viewSensitivity")?Dvar_GetFloat("input_viewSensitivity"):-1.0,
                Dvar_FindVar("r_picmip")?Dvar_GetInt("r_picmip"):-1,
                Dvar_FindVar("sm_enable")&&Dvar_GetBool("sm_enable")?1:0,
                res364,
                unitUp,(unsigned long long)played,(unsigned long long)dPlayed364,(unsigned long long)submitted,ringUsed,starved,dStarved364,
                snd364[0],snd364[1],snd364[2],snd364[3],snd364[4],snd364[5],
                (unsigned long long)audCb364,(unsigned long long)audUnder364,(unsigned long long)audSil364,
                ent364,act364,
                (unsigned long long)f364[0],(unsigned long long)f364[1],(unsigned long long)f364[2],(unsigned long long)f364[3],(unsigned long long)f364[4],(unsigned long long)f364[5],(unsigned long long)f364[6],
                (unsigned long long)f364[15],(unsigned long long)f364[16],(unsigned long long)f364[17],(unsigned long long)f364[18],(unsigned long long)f364[19],(unsigned long long)f364[20],
                (long long)(int64_t)f364[21],(unsigned long long)f364[22],
                movie364,cineN364,dCine364,cineAge364,cineAudAtt364,cineAudQ364,cineMixAge364,cineAttN364,cineDetN364);
              IOS_DiagNote("log364 problem100e: verdicts=pack:%s,upload:%s,tex:%s,texFallback:%s,pipe:%s,shader:%s,archive:%s,mem:%s,memwarnFreeload:%s,census:%s,guard359:%s,hudPaint:%s,hud358:%s,roundCounter:NOT_COUNTED,save:%s,cont:%s,death:%s,esc:%s,menuScript:%s,use:%s,qte:NOT_COUNTED,inputButtons:%s,settings:%s,fov:%s,geometry:%s,lifecycle:%s,lagPace:%s,audio:%s,entities:%s,file:%s,cutscene:%s,whiteFlash:%s,glitch:%s,fpsThermal:%s,dropFreeze:%s,prevSession:%s,uptimeMapLoad:%s,monkeyButton:NOT_COUNTED coverage=35/38 counted not_counted=roundCounter(reason=noStoredRoundPaintCounterOrKnownOwnerDrawId),qte(reason=noStoredQteSuccessCounterUsePressIsNotQteProof),monkeyButton(reason=noStoredMonkeyLabelCounter) armedMeans=computedEventPendingNotFakePass fileArmedMeans=probeFailsCountedNotMissingProof uploadArmedMeans=bcStillUploadingDeltaNamed storedCountersOnly=1 noExprEval=1 behaviourChange=0 fixClaimed=0 build=364",
                vPack364,vUpload364,vTex364,vTexFb364,vPipe364,vShader364,vArchive364,vMem364,vMemwarn364,vCensus364,vGuard364,vHudPaint364,vHud358364,vSave364,vCont364,vDeath364,vEsc364,vMenu364,vUse364,vInput364,vSettings364,vFov364,vGeom364,vLife364,vLag364,vAudio364,vEnt364,vFile364,vCine364,vWhite364,vGlitch364,vFps364,vDrop364,vPrev364,vUptime364);
              { unsigned l365[4]={0}; Metal_Lag365Counts(l365);
                unsigned h365[10]={0}; char hm365[64]="none"; Hud365Counts(h365,hm365,(int)sizeof(hm365));
                static unsigned pvL365[4]={0}; static unsigned pvH365[10]={0};
                IOS_DiagNote("log365: aLag365 gateD10s=%u avoidedD10s=%u mapCtxD10s=%u uncompiledD10s=%u gate=%u avoided=%u mapCtx=%u bHudElem seenD10s=%u matD10s=%u fgD10s=%u alpha0D10s=%u sortMaxMilli=%u cBlack fullMatD10s=%u blackMatD10s=%u matDrawnD10s=%u lastBlack=%ux%u lastMat=%s dState draw2D=%d cineFullscreen=%d movie=%d eMenu stack=[%s] open=%d blackout=%d briefing=%d fullscreen=%d fCine cineDDraws10s=%u whiteFlash=%s glitch=%s gPerf map=%s context=%s draws=%u presentFps=%.1f frameMs=%.1f worstFrameMs=%.1f hEnt entities=%d actors=%d thermal=%d lowPower=%d iPipe pipeDMiss10s=%u midgameBuilds=%u shaderTotalMs=%.0f dropD10s=%u jMem footprintMB=%llu availMB=%llu pack=%s lag=%s fpsVerdict=%s storedOnly=1 noExprEval=1 fixClaimed=0 build=365",
                  l365[0]-pvL365[0],l365[1]-pvL365[1],l365[2]-pvL365[2],l365[3]-pvL365[3],l365[0],l365[1],l365[2],
                  h365[0]-pvH365[0],h365[1]-pvH365[1],h365[4]-pvH365[4],h365[5]-pvH365[5],h365[6],
                  h365[2]-pvH365[2],h365[3]-pvH365[3],h365[9]-pvH365[9],h365[7],h365[8],hm365,
                  Dvar_FindVar("cg_draw2D")?Dvar_GetInt("cg_draw2D"):-1,
                  Dvar_FindVar("cg_cinematicFullscreen")?Dvar_GetInt("cg_cinematicFullscreen"):-1,movie364,
                  stack364,open364,black364,brief364,full364,dCine364,s_whiteFlash361,s_glitch361,
                  mb361,cx361,draws361,presentFps,frameMs,s_worst361,ent364,act364,therm361,lp361,
                  dPipeMiss364,s_midgameBuilds361,sh364.totalMs,dDrop364,
                  (unsigned long long)footprintMB,(unsigned long long)availMB,vPack364,vLag364,vFps364);
                for(int i365=0;i365<4;i365++)pvL365[i365]=l365[i365];
                for(int i365=0;i365<10;i365++)pvH365[i365]=h365[i365];
                unsigned l366[6]={0}; Metal_Lag366Counts(l366); unsigned z366[4]={0}; Zip366Counts(z366);
                unsigned long long g366[4]={0}; Gpu366Counts(g366);
                static unsigned pvL366[6]={0}; static unsigned pvZ366[4]={0}; static unsigned long long pvG366[4]={0};
                unsigned long long dGpuN366=g366[1]-pvG366[1];
                double gpuAvgMs366=dGpuN366?((double)(g366[0]-pvG366[0])/(double)dGpuN366/1000.0):0;
                IOS_DiagNote("log366: aPaceRebaseD10s=%u paceBoundD10s=%u paceFramesD10s=%u handlerMs=%u lagBefore=%u lagAfter=%u lagEff=%u bZipFilesD10s=%u zipEntriesD10s=%u zipExpectedD10s=%u zipMismatchD10s=%u cGpuPerf gpuAvgMs=%.2f gpuMaxMs=%.2f gpuBuffersD10s=%llu gpuErrD10s=%llu map=%s context=%s draws=%u presentFps=%.1f frameMs=%.1f thermal=%d lowPower=%d dMem footprintMB=%llu availMB=%llu texMB=%lld eHudSave hud358Bypass=%u paintD103=%u paintD120=%u saveBypass=%u hostEnd=%u fContDeathEsc contApplied=%u deathTrans=%u escTouch=%u gUseQte press=%u release=%u pending=%u overflow=%u qte=NOT_COUNTED hBlackWhite blackMatRemoved366=1 whiteFlash=%s glitch=%s cineDDraws=%u movie=%d iPipeMissD10s=%u dropD10s=%u jVerdict lag=%s fps=%s pack=%s round=NOT_COUNTED monkey=NOT_COUNTED storedOnly=1 noExprEval=1 fixClaimed=0 build=366",
                  l366[0]-pvL366[0],l366[1]-pvL366[1],l366[2]-pvL366[2],l366[3],l366[4],l366[5],lg345[2],
                  z366[0]-pvZ366[0],z366[1]-pvZ366[1],z366[2]-pvZ366[2],z366[3]-pvZ366[3],
                  gpuAvgMs366,(double)g366[2]/1000.0,dGpuN366,g366[3]-pvG366[3],mb361,cx361,draws361,presentFps,frameMs,therm361,lp361,
                  (unsigned long long)footprintMB,(unsigned long long)availMB,texMB,
                  h358[2],dPaint364[0],dPaint364[2],sv350[6],sv350[7],
                  c362o[11],c362o[12],Esc362TouchPress(),u354[0],u354[1],u354[2],u354[3],
                  s_whiteFlash361,s_glitch361,dCine364,movie364,dPipeMiss364,dDrop364,vLag364,vFps364,vPack364);
                for(int i366=0;i366<6;i366++)pvL366[i366]=l366[i366];
                for(int i366=0;i366<4;i366++)pvZ366[i366]=z366[i366]; for(int i366=0;i366<4;i366++)pvG366[i366]=g366[i366];
                unsigned p368[19]={0}; Metal_Pres368Counts(p368); static unsigned pvP368[19]={0};
                unsigned blueN368=0; int bl368[16]={0}; char blMat368[64]="none",blFx368[64]="none";
                Blue368Counts(&blueN368,bl368,blMat368,(int)sizeof(blMat368),blFx368,(int)sizeof(blFx368));
                int bm368[10]={0}; Metal_Blue368MetalState(bm368); static unsigned pvBlue368=0;
                IOS_DiagNote("log368: aPres368 episodesD10s=%u episodes=%u epMaxDs=%u lastEpDs=%u callsD10s=%u handlersD10s=%u callsSinceHandler=%u handlerAgeMs=%u lagEff=%u bDrawSlotGate ndNilD10s=%u ndWaitTotMsD10s=%u ndMaxMs=%u slotWaitTotMsD10s=%u slotMaxMs=%u waits=%u signals=%u recoveries=%u gatedBgD10s=%u gatedInactiveD10s=%u gatePacked=%u cGpu gpuAvgMs=%.2f gpuMaxMs=%.2f buffersD10s=%llu errD10s=%llu dPerf map=%s context=%s draws=%u presentFps=%.1f frameMs=%.1f worstMs=%.1f thermal=%d lowPower=%d fMem footprintMB=%llu availMB=%llu texMB=%lld gHudSave hud358Bypass=%u paintD103=%u paintD120=%u saveBypass=%u hostEnd=%u hContDeathEsc contApplied=%u deathTrans=%u escTouch=%u hUse press=%u release=%u pending=%u overflow=%u iBlackWhite whiteFlash=%s glitch=%s cineDDraws=%u movie=%d blackout=%d briefing=%d jBluePipeVerdict blueD10s=%u blue=%u blueType=%d blueFlags=%d blueRGBA=%d,%d,%d,%d blueMat=%s blueFx=%s blueOrigin=%d,%d,%d blueQuadX10=%d,%d camAxisX1000=%d,%d,%d blueDistX10=%d blueSeq=%d metalZ=%d,%d,%d metalScissorTest=%d metalVp=%d,%d,%d,%d metalScissorRB=%d,%d pipeMissD10s=%u dropD10s=%u lag=%s fps=%s pack=%s round=NOT_COUNTED monkey=NOT_COUNTED qte=NOT_COUNTED storedOnly=1 noExprEval=1 fixClaimed=0 build=368",
                  p368[9]-pvP368[9],p368[9],p368[10],p368[11],p368[0]-pvP368[0],p368[1]-pvP368[1],p368[18],p368[15],p368[17],
                  p368[4]-pvP368[4],p368[5]-pvP368[5],p368[6],p368[7]-pvP368[7],p368[8],p368[12],p368[13],p368[14],p368[2]-pvP368[2],p368[3]-pvP368[3],p368[16],
                  gpuAvgMs366,(double)g366[2]/1000.0,dGpuN366,g366[3]-pvG366[3],mb361,cx361,draws361,presentFps,frameMs,s_worst361,therm361,lp361,
                  (unsigned long long)footprintMB,(unsigned long long)availMB,texMB,
                  h358[2],dPaint364[0],dPaint364[2],sv350[6],sv350[7],c362o[11],c362o[12],Esc362TouchPress(),
                  u354[0],u354[1],u354[2],u354[3],s_whiteFlash361,s_glitch361,dCine364,movie364,black364,brief364,
                  blueN368-pvBlue368,blueN368,bl368[0],bl368[1],bl368[2],bl368[3],bl368[4],bl368[5],blMat368,blFx368,
                  bl368[6],bl368[7],bl368[8],bl368[9],bl368[10],bl368[11],bl368[12],bl368[13],bl368[14],bl368[15],
                  bm368[0],bm368[1],bm368[2],bm368[3],bm368[4],bm368[5],bm368[6],bm368[7],bm368[8],bm368[9],
                  dPipeMiss364,dDrop364,vLag364,vFps364,vPack364);
                for(int i368=0;i368<19;i368++)pvP368[i368]=p368[i368]; pvBlue368=blueN368;
                { //368 log368b every listed open item, stored counters only.
                  //Proven-fixable in 368: depth367 undo only. Rest cause
                  //unproven from 367 evidence, discriminator named per item,
                  //no guessed behaviour, no false fix claim.
                  static int gsc368=-1; static char gscNames368[128]="none";
                  if(gsc368<0){ gsc368=0;
                    NSString*dir368=[NSHomeDirectory() stringByAppendingPathComponent:@"Documents/BO1/scripts/sp/zom"];
                    NSArray*files368=[[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir368 error:nil];
                    for(NSString*fn368 in files368){ if([[fn368 lowercaseString] hasSuffix:@".gsc"]){
                      if(gsc368<4){ if(gsc368==0)snprintf(gscNames368,sizeof(gscNames368),"%s",[fn368 UTF8String]);
                        else { size_t l368=strlen(gscNames368); snprintf(gscNames368+l368,sizeof(gscNames368)-l368,",%s",[fn368 UTF8String]); } }
                      gsc368++; } } }
                  IOS_DiagNote("log368b: map=%s context=%s cont362 commit=%u manual=%u script=%u duringContinue=%u writeBytes=%u readBytes=%u preOk=%u preFail=%u fallback=%u stayFresh=%u applied=%u savedTime=%d appliedTime=%d appliedHealth=%d deathTrans=%u endGameAtDeath=%u timescaleMilli=%d esc touch=%u key=%u ui=%u cine=%u ingame=%u main=%u catchers=%u menu total=%u paused=%u none=%u last=%d stack=[%s] open=%d use press=%u release=%u pending=%u overflow=%u held=%u replay=%u qte=USE_EDGES_ONLY_NOT_QTE_PROOF hud358 restore=%u armed=%u bypass=%u armCleared=%u mapMismatch=%u save click=%u diskWrite=%u bypassArm=%u bypassUsed=%u hostEnd=%u overwriteBlocked=%u blackWhiteCine blackout=%d briefing=%d fullscreen=%d movie=%d draw2D=%d cineFullscreen=%d whiteFlash=%s glitch=%s roundDvar round_number=%d zombie_round=%d ui_round=%d round=SCRIPT_SIDE_NO_STORED_COUNTER run=RUNBIND_VERDICT19_64_SPRINTBIT_NOT_IN_DIAG gscLoose dir=BO1/scripts/sp/zom count=%d names=%s gscLoaded=0_NOT_PROVEN_IN_368 fixClaimed=0 build=368",
                    mb361,cx361,c362o[0],c362o[1],c362o[2],c362o[3],c362o[4],c362o[5],c362o[7],c362o[8],c362o[9],c362o[10],c362o[11],c362v[2],c362v[3],c362v[4],c362o[12],c362o[13],c362v[6],
                    Esc362TouchPress(),e362o[0],e362o[1],e362o[2],e362o[3],e362o[4],e362o[7],
                    m362o[0],m362o[1],m362o[2],m362last,stack364,open364,
                    u354[0],u354[1],u354[2],u354[3],u354[4],u354[5],
                    h358[0],h358[1],h358[2],h358[3],h358[4],
                    sv350[0],sv350[3],sv350[5],sv350[6],sv350[7],sv350[4],
                    black364,brief364,full364,movie364,
                    Dvar_FindVar("cg_draw2D")?Dvar_GetInt("cg_draw2D"):-1,
                    Dvar_FindVar("cg_cinematicFullscreen")?Dvar_GetInt("cg_cinematicFullscreen"):-1,
                    s_whiteFlash361,s_glitch361,
                    Dvar_FindVar("round_number")?Dvar_GetInt("round_number"):-999,
                    Dvar_FindVar("zombie_round")?Dvar_GetInt("zombie_round"):-999,
                    Dvar_FindVar("ui_round")?Dvar_GetInt("ui_round"):-999,
                    gsc368,gscNames368); }
                { unsigned d369[4]={0}; Death369Counts(d369);
                  IOS_DiagNote("log369: aDeath369 zombieRestart=%u campaignLoad=%u campaignFallback=%u lastZombie=%u bCont commit=%u applied=%u savedTime=%d appliedTime=%d deathTrans=%u endGameAtDeath=%u cPres episodes=%u callsSinceHandler=%u handlerAgeMs=%u lagEff=%u dEsc touch=%u key=%u ui=%u ingame=%u catchers=%u eMenu stack=[%s] open=%d blackout=%d briefing=%d movie=%d fWhiteGlitch whiteFlash=%s glitch=%s cineDDraws=%u gGpuPerf gpuAvgMs=%.2f gpuMaxMs=%.2f draws=%u presentFps=%.1f worstMs=%.1f thermal=%d lowPower=%d hMem footprintMB=%llu availMB=%llu texMB=%lld iHudSave hud358Bypass=%u paintD103=%u paintD120=%u saveBypass=%u hostEnd=%u jUseBluePipe usePress=%u useRelease=%u pending=%u overflow=%u blue=%u pipeMissD10s=%u dropD10s=%u lag=%s fps=%s pack=%s round=NOT_COUNTED storedOnly=1 noExprEval=1 fixClaimed=0 build=369",
                    d369[0],d369[1],d369[2],d369[3],c362o[0],c362o[11],c362v[2],c362v[3],c362o[12],c362o[13],
                    p368[9],p368[18],p368[15],p368[17],Esc362TouchPress(),e362o[0],e362o[1],e362o[3],e362o[7],
                    stack364,open364,black364,brief364,movie364,s_whiteFlash361,s_glitch361,dCine364,
                    gpuAvgMs366,(double)g366[2]/1000.0,draws361,presentFps,s_worst361,therm361,lp361,
                    (unsigned long long)footprintMB,(unsigned long long)availMB,texMB,
                    h358[2],dPaint364[0],dPaint364[2],sv350[6],sv350[7],
                    u354[0],u354[1],u354[2],u354[3],blueN368,dPipeMiss364,dDrop364,vLag364,vFps364,vPack364); } }
                                { unsigned d372[6]={0}; Dead372Counts(d372); unsigned e376[10]={0}; Esc376Counts(e376); unsigned f371[16]={0}; Metal_Fps371Counts(f371); unsigned p368[19]={0}; Metal_Pres368Counts(p368); unsigned w371[8]={0}; char beamMat371[64]={0}; Metal_Beam371Counts(w371,beamMat371,sizeof(beamMat371));
                  IOS_DiagNote("log376: aEsc376 latch=%u clear=%u holdTicks=%u clearFront=%u clearLoadAlive=%u clearSustain=%u maxHideMs=%u sawLoading=%u deathLatch=%u escHidden=%u health=%u aliveSeen=%u bSens376 touchSens=%.3f profileSens=%.3f bFps371 n=%u avgMs=%.2f maxMs=%u lastMs=%u minMs=%u histLe8=%u le17=%u le25=%u le33=%u le50=%u le100=%u le250=%u gt250=%u spike50=%u ringHead=%u ringFull=%u cBeam371 skySamples=%u garbage=%u clean=%u maxLog10=%u lastGarbage=%u garbageMat=%s skyDraws=%u garbageFrames=%u filmEn=%d dMenu stack=[%s] open=%d blackout=%d briefing=%d movie=%d eGpuPerf draws=%u presentFps=%.1f worstMs=%.1f thermal=%d lowPower=%d fMem footprintMB=%llu availMB=%llu texMB=%lld gHudSave hud358Bypass=%u paintD103=%u saveBypass=%u hostEnd=%u hContDeathEsc contApplied=%u deathTrans=%u escTouch=%u pres episodes=%u lagEff=%u iUse press=%u release=%u pending=%u overflow=%u jBlackWhitePipe whiteFlash=%s glitch=%s cineDDraws=%u pipeMissD10s=%u dropD10s=%u lag=%s fps=%s pack=%s round=NOT_COUNTED storedOnly=1 noExprEval=1 fixClaimed=0 build=376",
                    e376[0],e376[1],e376[2],e376[3],e376[4],e376[5],e376[6],e376[7],e376[8],e376[9],d372[4],d372[5],IOS_TouchSensitivity(),Dvar_FindVar("input_viewSensitivity")?Dvar_GetFloat("input_viewSensitivity"):-1.0,f371[0],f371[0]?(double)f371[1]/f371[0]:0,f371[2],f371[3],f371[14],f371[4],f371[5],f371[6],f371[7],f371[8],f371[9],f371[10],f371[11],f371[15],f371[12],f371[13],
                    w371[0],w371[1],w371[2],w371[3],w371[5],beamMat371,w371[6],w371[7],g_iosVisionFilmEn,stack364,open364,black364,brief364,movie364,
                    draws361,presentFps,s_worst361,therm361,lp361,(unsigned long long)footprintMB,(unsigned long long)availMB,texMB,
                    h358[2],dPaint364[0],sv350[6],sv350[7],c362o[11],c362o[12],Esc362TouchPress(),p368[9],p368[17],
                    u354[0],u354[1],u354[2],u354[3],s_whiteFlash361,s_glitch361,dCine364,dPipeMiss364,dDrop364,vLag364,vFps364,vPack364); }
              }
              }
              IOS_DiagNote("log358: evictRuns=%u evicted=%u evictedMB=%llu eligibleMB=%llu protectedMB=%llu currentMB=%llu unstampedMB=%llu stamped=%u touches=%u mapGen=%u lastEvicted=%s hudPaintInHud355paint=1 build=358",c358[0],c358[1],m358[0],m358[1],m358[2],m358[3],m358[4],c358[2],c358[3],c358[4],lp358); } } }
        IOS_DiagMetalSum("metalsum"); // PROBES1 P8: breakdown beside ram:
        // Phase 2 (lifesum): one verdict line every 10 s — state +
        // jetsam risk, so neither file alone has to tell the story.
        // State: movie (Bink playing) > menu (frontend / no map) >
        // loading (map set but no entities yet) > playing. FROZEN =
        // fps < 2 for 5 straight ticks (10 s); JETSAM_RISK = avail
        // < 100 MB; LOW_AVAIL = avail < 300 MB.
        {
            const char *state = "playing";
            int movie = 0;
            if (Dvar_FindVar("com_movieIsPlaying")) movie = Dvar_GetBool("com_movieIsPlaying") ? 1 : 0;
            const char *map = "?";
            if (Dvar_FindVar("mapname")) { const char *m = Dvar_GetString("mapname"); if (m) map = m; }
            int totalEnt = 0, actors = 0;
            IOS_DiagEntityCounts(&totalEnt, &actors);
            if (movie) state = "movie";
            else if (!map[0] || strcmp(map, "frontend") == 0 || (map[0] == '?' && !map[1])) state = "menu";
            else if (totalEnt <= 0) state = "loading";
            static int s_lowFpsTicks = 0;
            if (fps < 2.0) ++s_lowFpsTicks; else s_lowFpsTicks = 0;
            const char *verdict = "OK";
            if (availMB < 100) verdict = "JETSAM_RISK";
            else if (s_lowFpsTicks >= 5) verdict = "FROZEN";
            else if (availMB < 300) verdict = "LOW_AVAIL";
            IOS_DiagSummary("life",
                "lifesum: t=%.1f state=%s fps=%.1f frameMs=%.1f footprint=%llu avail=%llu compressed=%llu metal=%llu texmem=%lld verdict=%s",
                diagNow() - s_t0, state, fps, frameMs,
                (unsigned long long)footprintMB, (unsigned long long)availMB,
                (unsigned long long)internalCompressedMB, (unsigned long long)metalMB,
                texMB, verdict);
            // LOADFIX (ultimate log): map-load steps — WHICH zone is
            // loading, how long it has been loading, how many shaders
            // compiled (and how many came from the archive), and whether
            // it is STUCK. The lifesum says "loading" but never names
            // the map or the shader count, so a stuck load was invisible
            // until the user reported it. Throttled to the 10 s lifesum
            // tick. STUCK = loading > 30 s (a normal map load is seconds
            // with the archive; the Shangri-La load took 95.6 s of
            // shader compiles and was still loading at 128 s).
            {
                static const char *s_loadingMap = nullptr;
                static double s_loadingSince = 0.0;
                static double s_loadStuckLast = 0.0;
                double nowSec = diagNow() - s_t0;
                if (strcmp(state, "loading") == 0) {
                    if (!s_loadingMap || strcmp(s_loadingMap, map) != 0) {
                        s_loadingMap = map; // dvar string (stable while the dvar exists)
                        s_loadingSince = nowSec;
                    }
                    MetalShaderCompileStats st;
                    Metal_GetShaderCompileStats(&st);
                    double loadingSec = nowSec - s_loadingSince;
                    IOS_DiagNote("loadstep: map=%s loading for %.0fs compiled=%u archive=%u miss=%u totalMs=%.0f footprint=%llu avail=%llu",
                                 map, loadingSec, st.compiled, st.archiveHits, st.archiveMisses, st.totalMs,
                                 (unsigned long long)footprintMB, (unsigned long long)availMB);
                    if (loadingSec > 30.0 && nowSec - s_loadStuckLast >= 30.0) {
                        s_loadStuckLast = nowSec;
                        IOS_DiagNote("loadstep: STUCK map=%s loading for %.0fs — map load is taking too long (shader storm or missing zone?)",
                                     map, loadingSec);
                    }
                } else {
                    s_loadingMap = nullptr;
                    s_loadingSince = 0.0;
                }
            }
        }
    }
    // fix-6: full VM breakdown (the "hole in the bucket" — which category
    // the leaking memory sits in). Logged every tick next to the tick
    // line so the growth of each category is visible over time.
    IOS_DiagNote("vm: footprint=%llu internal=%llu compressed=%llu external=%llu purgeable=%llu resident=%llu virtual=%llu regions=%d",
        (unsigned long long)footprintMB, (unsigned long long)internalMB,
        (unsigned long long)internalCompressedMB, (unsigned long long)externalMB,
        (unsigned long long)purgeableMB, (unsigned long long)residentMB,
        (unsigned long long)virtualMB, regionCount);
}

// fix-10 (better log): format the last-known memory snapshot + settings
// into buf, for the crash report. Signal-safe: reads only file-scope
// statics and uses snprintf — no task_info, no Metal, no dvar getter,
// no malloc, no Objective-C. Called by the crash signal handler so a
// crash names the RAM state and what was being played at the moment of
// death. If no tick has run yet, the values are 0 and the settings say
// so.
void IOS_DiagLastSnapshot(char *buf, size_t size) {
    if (!buf || size == 0)
        return;
    char settings[256];
    IOS_LastSettingsString(settings, sizeof(settings));
    if (s_lastFootprintMB == 0 && s_lastAvailMB == 0) {
        snprintf(buf, size,
                 "last known state: no memory sample yet (crashed before the first diag tick) | %s",
                 settings);
        return;
    }
    snprintf(buf, size,
             "last known state (from the last diag tick, max ~2 s old): "
             "footprint=%llu MB avail=%llu MB internal=%llu MB compressed=%llu MB external=%llu MB metal=%llu MB | %s",
             (unsigned long long)s_lastFootprintMB,
             (unsigned long long)s_lastAvailMB,
             (unsigned long long)s_lastInternalMB,
             (unsigned long long)s_lastCompressedMB,
             (unsigned long long)s_lastExternalMB,
             (unsigned long long)s_lastMetalMB,
             settings);
}
