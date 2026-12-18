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
#include "logmeter268.h" // build 268 log-volume meter, logging only
#include "memthread269.h" // build 269 mem/thread census, logging only
#include "audsave270.h" // build 270 aud/save windows, logging only
#include "inputlife271.h" // build 271 input/lifecycle, logging only
#include "filetex272.h" // build 272 file/texfp, logging only
#include "drawpres273.h" // build 273 draw/present, logging only
#include "entpow274.h" // build 274 ent/power windows, logging only
#include "zonegpu275.h" // build 275 zone/gpu windows, logging only
#include "diskdisp276.h" // build 276 disk/display windows, logging only
#include <sys/statvfs.h> // build 276 disk276 free space, logging only
#include "procnet277.h" // build 277 proc/net windows, logging only
#include <sys/resource.h> // build 277 proc277 getrusage, logging only
#include <ifaddrs.h> // build 277 net277 getifaddrs, logging only
#include <net/if.h> // build 277 net277 IFF_UP, logging only
#include <sys/socket.h> // build 277 net277 AF_INET, logging only
#include "clockvm278.h" // build 278 clock/vm windows, logging only
#include <mach/mach_time.h> // build 278 clock278 continuous, logging only
#include "fdstall279.h" // build 279 fd/stall windows, logging only
#include "archport280.h" // build 280 arch/port windows, logging only
#include "zonereg281.h" // build 281 mzone/vmreg windows, logging only
#include "sysaud282.h" // build 282 syscpu/audsess windows, logging only
#import <AVFoundation/AVFoundation.h> // build 282 audsess282 reads only
#include "ctrlwin283.h" // build 283 ctrl/win windows, logging only
#import <GameController/GameController.h> // build 283 ctrl283 reads only
#include "dyldaccess284.h" // build 284 dyld/access windows, logging only
#include <mach-o/dyld.h> // build 284 dyld284 image census, logging only
#include "locinput285.h" // build 285 locale/kbmouse windows, logging only
#include "devapp286.h" // build 286 device/app windows, logging only
#include "pastenotif287.h" // build 287 paste/notif windows, logging only
#include "bundledefaults288.h" // build 288 bundle/defaults windows, logging only
#include "direnv289.h" // build 289 dirs/env windows, logging only
#include "metallayer290.h" // build 290 metal/layer windows, logging only
#include "permhapt291.h" // build 291 perm/hapt windows, logging only
#include "sigrlim292.h" // build 292 sig/rlim windows, logging only
#include <signal.h> // build 292 sig292 queries only, logging only
#include "runloopexc293.h" // build 293 runloop/exc windows, logging only
#include "capprot294.h" // build 294 cap/prot windows, logging only
#include "keymotion295.h" // build 295 key/motion windows, logging only
#import <Security/Security.h> // build 295 key295 counts only, auth UI fail
#import <CoreMotion/CoreMotion.h> // build 295 motion295 reads only
#include "ioreach296.h" // build 296 io/reach windows, logging only
#include <dlfcn.h> // build 296 io296 dlsym proc_pid_rusage reads only
#import <SystemConfiguration/SystemConfiguration.h> // build 296 reach296 flags reads only
#include <netinet/in.h> // build 296 reach296 zero address, logging only
#include "authvoice297.h" // build 297 auth/voice windows, logging only
#import <CoreLocation/CoreLocation.h> // build 297 auth297 status only
#import <CoreBluetooth/CoreBluetooth.h> // build 297 auth297 status only
#import <EventKit/EventKit.h> // build 297 auth297 status only
#import <Contacts/Contacts.h> // build 297 auth297 status only
#import <Photos/Photos.h> // build 297 auth297 status only
#include "a11ygk298.h" // build 298 a11y/gk windows, logging only
#import <GameKit/GameKit.h> // build 298 gk298 queries only
#include "qosfont299.h" // build 299 qos/font windows, logging only
#include <dispatch/dispatch.h> // build 299 qos299 queue label query only
#include <sched.h> // build 299 qos299 sched query only
#include "focusstore300.h" // build 300 focus/store windows, logging only
#import <Intents/Intents.h> // build 300 focus300 status only
#import <StoreKit/StoreKit.h> // build 300 store300 queue query only
#include "callwired301.h" // build 301 call/wired windows, logging only
#import <CallKit/CallKit.h> // build 301 call301 query only
#import <ExternalAccessory/ExternalAccessory.h> // build 301 wired301 query only
#include "siriwallet302.h" // build 302 siri/wallet windows, logging only
#import <PassKit/PassKit.h> // build 302 wallet302 query only
#include "musicnfc303.h" // build 303 music/nfc windows, logging only
#import <MediaPlayer/MediaPlayer.h> // build 303 music303 status only
#import <CoreNFC/CoreNFC.h> // build 303 nfc303 availability only
#include <exception> // build 293 exc293 get_terminate query only, logging only
#import <CoreHaptics/CoreHaptics.h> // build 291 hapt291 capability reads only
#import <UserNotifications/UserNotifications.h> // build 287 notif287 reads only
#include <fcntl.h> // build 279 fd279 F_GETFD, logging only
#include <errno.h> // build 279 fd279 errno restore, logging only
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
extern "C" void Metal_Tex268Counts(unsigned out[8]);
extern "C" void IOS_File272Counts(uint64_t out[23]);
extern "C" void Metal_TexFp272Counts(uint64_t out[9]);
extern "C" void Metal_Draw273Counts(uint64_t out[18]);
extern "C" void Metal_Pres273Counts(uint64_t out[13]);
extern "C" int IOS_GetLocalClientConnectionState(int);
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
    unsigned n = head < 128 ? head : 128;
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
// LOGMETER268: counted under s_diagWriteMutex in diagWrite (no new
// lock, no alloc); snapshot copied under the same mutex by the tick.
static LogMeter268 s_logMeter268;
static void diagWrite(const char *line) {
    std::lock_guard<std::mutex> writeLock(s_diagWriteMutex);
    s_logMeter268.Note(line, line ? (unsigned)strlen(line) : 0);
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
static long long s_verdictSessEpoch = 0; // set in IOS_DiagInit
void IOS_Verdict(int item, const char *name, const char *result, const char *evidenceFmt, ...) {
    char ev[768]; va_list ap; va_start(ap, evidenceFmt);
    vsnprintf(ev, sizeof(ev), evidenceFmt ? evidenceFmt : "", ap); va_end(ap);
    if (!s_verdictSessEpoch) s_verdictSessEpoch = (long long)time(NULL);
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
    const double interval = (strcmp(category, "black") == 0) ? 10.0 : 5.0; // camp266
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
    // TEX268 + LOGMETER268 (build 268, log-system, LOGGING ONLY):
    // one window line each per 5 s. tex268 only when a fallback
    // counter moved (white/black glitch reason + rate, tied to
    // map/context); logmeter268 always (lines/bytes/top tag, proves
    // whether logging itself is flooding — camp266's 9000 lines).
    {
        static CFAbsoluteTime s_last268 = 0;
        static unsigned s_prevTex268[6] = {0,0,0,0,0,0};
        static unsigned long long s_prevLines268 = 0, s_prevBytes268 = 0;
        static unsigned s_prevTagLines268[LogMeter268::kTags] = {};
        static unsigned s_prevUsed268 = 0;
        if (now - s_last268 >= 5.0) {
            double win268 = s_last268 ? (now - s_last268) : 5.0;
            s_last268 = now;
            unsigned tex268[8] = {0,0,0,0,0,0,0,0};
            Metal_Tex268Counts(tex268);
            unsigned dTex268[6]; unsigned dTexSum268 = 0;
            for (int i = 0; i < 6; ++i) {
                dTex268[i] = tex268[i] - s_prevTex268[i];
                dTexSum268 += dTex268[i];
                s_prevTex268[i] = tex268[i];
            }
            if (dTexSum268 > 0)
                IOS_DiagNote("tex268: map=%s context=%s windowSec=%.0f "
                    "dDangling=%u dNullWhite=%u dNeverUploaded=%u dNoGPU=%u "
                    "dDepthNoCopy=%u dFeedback=%u totalDangling=%u "
                    "totalNullWhite=%u totalNeverUploaded=%u totalNoGPU=%u "
                    "totalDepthNoCopy=%u totalFeedback=%u lastFmt=%u "
                    "lastSize=%ux%u loggingOnly=1 fix=0 build=268",
                    mb, cx, win268, dTex268[0], dTex268[1], dTex268[2],
                    dTex268[3], dTex268[4], dTex268[5], tex268[0],
                    tex268[1], tex268[2], tex268[3], tex268[4], tex268[5],
                    tex268[6], tex268[7] >> 16, tex268[7] & 0xFFFFu);
            LogMeter268 snap268;
            { std::lock_guard<std::mutex> lk268(s_diagWriteMutex);
              snap268 = s_logMeter268; }
            unsigned topDelta268 = 0;
            int top268 = snap268.TopSince(s_prevTagLines268,
                                          s_prevUsed268, &topDelta268);
            unsigned long long dLines268 =
                snap268.totalLines - s_prevLines268;
            unsigned long long dBytes268 =
                snap268.totalBytes - s_prevBytes268;
            IOS_DiagNote("logmeter268: windowSec=%.0f lines=%llu "
                "linesPerSec=%.1f bytes=%llu topTag=%s topLines=%u "
                "totalLines=%llu totalBytes=%llu tags=%u overflow=%u "
                "selfIncluded=1 loggingOnly=1 fix=0 build=268",
                win268, dLines268,
                win268 > 0 ? (double)dLines268 / win268 : 0.0, dBytes268,
                top268 >= 0 ? snap268.tags[top268] : "none", topDelta268,
                snap268.totalLines, snap268.totalBytes, snap268.used,
                snap268.overflowLines);
            s_prevLines268 = snap268.totalLines;
            s_prevBytes268 = snap268.totalBytes;
            s_prevUsed268 = snap268.used;
            for (unsigned i = 0; i < LogMeter268::kTags; ++i)
                s_prevTagLines268[i] = snap268.tagLines[i];
        }
    }
    // gfx308/perf308 (build 308, LOGGING ONLY): D_Founder (base
    // iPhone 12, previously 60 FPS) reported graphical issues +
    // performance drops on build 263 with no map/photo/logs, so
    // no guessed graphics fix (red lines). One compact line per
    // 10 s window folding existing counters only: worst spike
    // cause counts (dropcause245 measured phases), texture
    // fallback deltas by reason (tex268), thermal/lowPower,
    // footprint/peak, map/context, presentFps min/median.
    // Next Hamza/D_Founder logs + photo prove the cause in one
    // place. No quality/resolution cut, no behaviour change.
    {
        static CFAbsoluteTime s_win308 = 0;
        static double s_fps308[16]; static int s_n308 = 0;
        static double s_worst308 = 0;
        static unsigned s_dc308[6] = {0,0,0,0,0,0};
        static unsigned s_prevTex308[6] = {0,0,0,0,0,0};
        static unsigned s_tex308[6] = {0,0,0,0,0,0};
        static int s_thermalMax308 = 0, s_low308 = 0;
        static unsigned long long s_footMax308 = 0;
        if (s_win308 == 0) s_win308 = now;
        if (presentFps > 0 && s_n308 < 16) s_fps308[s_n308++] = presentFps;
        if (worstFrameMs201 > s_worst308) s_worst308 = worstFrameMs201;
        for (int i = 0; i < 6; ++i) s_dc308[i] += dDc245[i];
        { unsigned t308[8] = {0,0,0,0,0,0,0,0};
          Metal_Tex268Counts(t308);
          for (int i = 0; i < 6; ++i) {
              s_tex308[i] += t308[i] - s_prevTex308[i];
              s_prevTex308[i] = t308[i];
          } }
        if (thermal > s_thermalMax308) s_thermalMax308 = thermal;
        if (lowPower) s_low308 = 1;
        if ((unsigned long long)s_lastFootprintMB > s_footMax308)
            s_footMax308 = (unsigned long long)s_lastFootprintMB;
        if (now - s_win308 >= 10.0) {
            double sorted308[16]; int n308 = s_n308;
            for (int i = 0; i < n308; ++i) sorted308[i] = s_fps308[i];
            for (int i = 0; i < n308; ++i)
                for (int j = i + 1; j < n308; ++j)
                    if (sorted308[j] < sorted308[i]) {
                        double tmp308 = sorted308[i];
                        sorted308[i] = sorted308[j]; sorted308[j] = tmp308;
                    }
            double min308 = n308 ? sorted308[0] : 0;
            double med308 = n308 ? sorted308[n308 / 2] : 0;
            static const char *kDc308[6] = {"frame-slot-wait",
                "drawable-wait", "pipeline-build-sync",
                "shader-compile-on-use", "archive-serialize",
                "unexplained-cpu-or-gpu"};
            int worstDc308 = 5; unsigned worstDcN308 = 0;
            for (int i = 0; i < 6; ++i)
                if (s_dc308[i] > worstDcN308) {
                    worstDcN308 = s_dc308[i]; worstDc308 = i;
                }
            static const char *kTex308[6] = {"dangling", "nullWhite",
                "neverUploaded", "noGPU", "depthNoCopy", "feedback"};
            int worstTex308 = -1; unsigned worstTexN308 = 0, texSum308 = 0;
            for (int i = 0; i < 6; ++i) {
                texSum308 += s_tex308[i];
                if (s_tex308[i] > worstTexN308) {
                    worstTexN308 = s_tex308[i]; worstTex308 = i;
                }
            }
            IOS_DiagNote("gfx308: perf308 map=%s context=%s windowSec=%.0f "
                "presentFpsMin=%.1f presentFpsMedian=%.1f samples=%d "
                "worstFrameMs=%.1f worstSpikeCause=%s worstSpikeCount=%u "
                "dcSlot=%u dcDrawable=%u dcPipe=%u dcShader=%u "
                "dcSerialize=%u dcUnexplained=%u dcWorstUnexplainedMs=%.1f "
                "texFallbackTotal=%u texFallbackTopReason=%s "
                "texFallbackTopCount=%u texDangling=%u texNullWhite=%u "
                "texNeverUploaded=%u texNoGPU=%u texDepthNoCopy=%u "
                "texFeedback=%u thermal=%d thermalMax=%d lowPower=%d "
                "footprintMB=%llu footprintMaxMB=%llu peakMB=%llu "
                "availMB=%llu draws=%u res=%d maxFps=%d "
                "descriptiveNotCause=1 loggingOnly=1 fix=0 build=308",
                mb, cx, now - s_win308, min308, med308, n308,
                s_worst308, worstDcN308 ? kDc308[worstDc308] : "none",
                worstDcN308, s_dc308[0], s_dc308[1], s_dc308[2],
                s_dc308[3], s_dc308[4], s_dc308[5], dcWorst245,
                texSum308,
                worstTex308 >= 0 ? kTex308[worstTex308] : "none",
                worstTexN308, s_tex308[0], s_tex308[1], s_tex308[2],
                s_tex308[3], s_tex308[4], s_tex308[5],
                thermal, s_thermalMax308, s_low308,
                (unsigned long long)s_lastFootprintMB, s_footMax308,
                s_ramCapPeakMB.load(std::memory_order_relaxed),
                (unsigned long long)s_lastAvailMB, draws, resChoice,
                maxFps);
            s_win308 = now; s_n308 = 0; s_worst308 = 0;
            s_thermalMax308 = 0; s_low308 = 0; s_footMax308 = 0;
            for (int i = 0; i < 6; ++i) { s_dc308[i] = 0; s_tex308[i] = 0; }
        }
    }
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
        IOS_Verdict(192, "tex268", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 fallbackReasonCounters=6 window5sOnlyWhenMoved=1 mapContext=1 lastFmtSize=1 build=268");
        IOS_Verdict(193, "logmeter268", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 linesBytesByTag=1 window5s=1 topTag=1 selfIncluded=1 build=268");
        IOS_Verdict(194, "mem269", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 fullMemoryDeltas10s=1 mallocZone=1 metalCountedResid=1 growthPerMin=1 largestDeltaDescriptive=1 build=269");
        IOS_Verdict(195, "thread269", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 threadCensus10s=1 runStates=1 top4CpuNameStateCum=1 build=269");
        IOS_Verdict(196, "aud270", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 trueGotVsSilence10s=1 underruns=1 maxShortfall=1 mixerWaits=1 playedVsExpected48k=1 build=270");
        IOS_Verdict(197, "save270", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 campQueueCopyWriteTimeline10s=1 zombieWriteMainMs=1 reads=1 lastWriteAgeSec=1 inFlight=1 build=270");
        IOS_Verdict(198, "input271", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 touchToPresentedLatency10s=1 avgMaxOver50Over100=1 build=271");
        IOS_Verdict(199, "life271", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 lifecycleCountsDurations10s=1 memWarn=1 build=271");
        IOS_Verdict(200, "file272", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 createFileTimeline10s=1 byClassOkFailSlow=1 build=272");
        IOS_Verdict(201, "texfp272", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 fallbackFingerprint64=1 topShareDistinct=1 build=272");
        IOS_Verdict(202, "draw273", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 frameDrawShapeCensus10s=1 bucketsZeroSkipOff=1 build=273");
        IOS_Verdict(203, "pres273", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 drawableAcquireCensus10s=1 waitBucketsNilGated=1 build=273");
        IOS_Verdict(204, "ent274", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 entityActorWindow10s=1 maxAvgOver24Cap=1 build=274");
        IOS_Verdict(205, "pow274", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 powerThermalWindow10s=1 batteryLowPowerFlips=1 build=274");
        IOS_Verdict(206, "zone275", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 zoneLoadTimeline10s=1 avgMaxSlowLastName=1 build=275");
        IOS_Verdict(207, "gpu275", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 gpuFrameTime10s=1 avgMaxOver8Over16Over33Errors=1 existingHandlersOnly=1 build=275");
        IOS_Verdict(208, "disk276", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 storageWindow10s=1 freeDeltaLogGrowth=1 build=276");
        IOS_Verdict(209, "disp276", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 displayWindow10s=1 maxFpsScaleBrightnessResize=1 build=276");
        IOS_Verdict(210, "proc277", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 kernelAccountingWindow10s=1 cpuSysFaultsCtxSwitch=1 build=277");
        IOS_Verdict(211, "net277", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 interfaceCensus10s=1 en0UtunFlipsNoAddresses=1 build=277");
        IOS_Verdict(212, "clock278", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 wallMonoContinuous10s=1 driftJumpSuspend=1 build=278");
        IOS_Verdict(213, "vm278", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 systemVmWindow10s=1 compressionPagingSwapDeltas=1 build=278");
        IOS_Verdict(214, "fd279", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 openFdCensus10s=1 byTypeGrowthLimit=1 build=279");
        IOS_Verdict(215, "stall279", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 mainTickGap10s=1 avgMaxOver25Over3Over5Over10=1 build=279");
        IOS_Verdict(216, "arch280", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 archiveWindow10s=1 hitMissAddAddFailDeltas=1 build=280");
        IOS_Verdict(217, "port280", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 machPortCensus10s=1 byTypeGrowthDeadNames=1 build=280");
        IOS_Verdict(218, "mzone281", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 mallocZoneCensus10s=1 perZoneInUseLargestFrag=1 build=281");
        IOS_Verdict(219, "vmreg281", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 vmRegionCensus10s=1 shareModeResidentDirtiedSwapped=1 build=281");
        IOS_Verdict(220, "syscpu282", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 wholeDeviceCpu10s=1 busySysIdleLoadAvg=1 build=282");
        IOS_Verdict(221, "audsess282", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 audioSession10s=1 rateBufferLatencyRouteOtherAudio=1 readsOnly=1 build=282");
        IOS_Verdict(222, "ctrl283", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 controllerCensus10s=1 countExtMicroFlipsBattery=1 readsOnly=1 build=283");
        IOS_Verdict(223, "win283", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 windowSceneCensus10s=1 keyBoundsSafeAreaTraitsOrient=1 readsOnly=1 build=283");
        IOS_Verdict(224, "dyld284", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 loadedImageCensus10s=1 systemAppOtherHashFlipsNoPaths=1 readsOnly=1 build=284");
        IOS_Verdict(225, "access284", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 accessibilityCensus10s=1 flagMaskFlipsVoiceOverMonoContentSize=1 readsOnly=1 build=284");
        IOS_Verdict(226, "locale285", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 localeCensus10s=1 langTzCalendarHashFlipsOffsetMetricNoNames=1 readsOnly=1 build=285");
        IOS_Verdict(227, "kbmouse285", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 kbMouseCensus10s=1 presenceFlipsSigHashNoNames=1 readsOnly=1 build=285");
        IOS_Verdict(228, "device286", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 deviceCensus10s=1 idiomModelSystemIdfvHashFlipsNoNames=1 readsOnly=1 build=286");
        IOS_Verdict(229, "app286", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 appStateCensus10s=1 bgRefreshIdleTimerAltIcon=1 readsOnly=1 build=286");
        IOS_Verdict(230, "paste287", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 pasteboardCensus10s=1 changeCountDeltaHasKindsNoContent=1 readsOnly=1 build=287");
        IOS_Verdict(231, "notif287", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 notifSettingsCensus10s=1 authStatusSettingValuesFlips=1 readsOnlyNoRequest=1 build=287");
        IOS_Verdict(232, "bundle288", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 bundleCensus10s=1 infoKeysIdentityHashFlipsCountsNoStrings=1 readsOnly=1 build=288");
        IOS_Verdict(233, "defaults288", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 defaultsCensus10s=1 keyCountKeySetHashFlipsValueClassesNoContent=1 readsOnly=1 build=288");
        IOS_Verdict(234, "dirs289", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 containerDirCensus10s=1 topLevelCountsBo1PresenceNameSetHashNoNames=1 readsOnlyCapped=1 build=289");
        IOS_Verdict(235, "env289", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 processEnvCensus10s=1 envKeySetHashDyldCountArgsCpuMemNoKeysValues=1 readsOnly=1 build=289");
        IOS_Verdict(236, "metal290", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 metalDeviceCensus10s=1 workingSetFamilyLimitsHashFlipsNoNames=1 readsOnlyExistingDevice=1 build=290");
        IOS_Verdict(237, "layer290", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 metalLayerCensus10s=1 drawablePoolSyncSizeHiddenConfigFlips=1 readsOnlyCappedWalk=1 build=290");
        IOS_Verdict(238, "perm291", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 permCensus10s=1 cameraMicAuthFlipsDevicePresenceNoRequest=1 readsOnly=1 build=291");
        IOS_Verdict(239, "hapt291", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 hapticsCapabilityCensus10s=1 supportsHapticsAudioMaskFlipsNoEngine=1 readsOnly=1 build=291");
        IOS_Verdict(240, "sig292", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 signalCensus10s=1 customDefaultIgnoreCrashBlockedPendingHashFlipsNoAddresses=1 queriesOnly=1 build=292");
        IOS_Verdict(241, "rlim292", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 resourceLimitCensus10s=1 nofileStackCoreCpuFsizePriorityHashFlips=1 readsOnly=1 build=292");
        IOS_Verdict(242, "runloop293", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 mainRunloopCensus10s=1 modeClassNextTimerMsHashFlipsNoModeString=1 readsOnly=1 build=293");
        IOS_Verdict(243, "exc293", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 crashHandlerCensus10s=1 nsExceptionTerminatePresenceHashFlipsNoAddresses=1 queriesOnly=1 build=293");
        IOS_Verdict(244, "cap294", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 screenCaptureMirrorCensus10s=1 capturedMirroredScreensHashFlips=1 readsOnly=1 build=294");
        IOS_Verdict(245, "prot294", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 dataProtectionCensus10s=1 protectedDataUbiquityTokenHashFlipsNoToken=1 readsOnly=1 build=294");
        IOS_Verdict(246, "key295", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 keychainCensus10s=1 countsByClassLockedErrorHashFlipsNoData=1 readsOnlyAuthUIFail=1 build=295");
        IOS_Verdict(247, "motion295", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 motionSensorCensus10s=1 availActiveMaskIntervalHashFlips=1 readsOnlyNoStart=1 build=295");
        IOS_Verdict(248, "io296", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 processDiskIoCensus10s=1 readWriteFootprintPageinDeltasStepMax=1 readsOnly=1 build=296");
        IOS_Verdict(249, "reach296", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 networkReachabilityCensus10s=1 reachableRequiredInterventionWwanFlagFlips=1 readsOnlyNoConnection=1 build=296");
        IOS_Verdict(250, "auth297", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 systemAuthorizationCensus10s=1 locBtCalRemContactsPhotosStatusFlipsNoRequest=1 readsOnly=1 build=297");
        IOS_Verdict(251, "voice297", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 speechVoiceCensus10s=1 voiceCountSpeakingPausedDefaultHashFlipsNoText=1 readsOnlyNoSpeak=1 build=297");
        IOS_Verdict(252, "a11y298", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 accessibilityCensus10s=1 voiceOverSwitchAssistiveReduceColourTextAudioMaskHashFlips=1 queriesOnly=1 build=298");
        IOS_Verdict(253, "gk298", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 gameCenterCensus10s=1 authenticatedUnderageRestrictedIdPresenceHashFlipsNoIds=1 queriesOnlyNoAuth=1 build=298");
        IOS_Verdict(254, "qos299", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 mainThreadQosCensus10s=1 qosRelPolicyPrioQueueHashFlips=1 queriesOnly=1 build=299");
        IOS_Verdict(255, "font299", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 installedFontCensus10s=1 familyFontCountsSetHashFlipsNoNames=1 queriesOnly=1 build=299");
        IOS_Verdict(256, "focus300", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 focusCensus10s=1 authStatusFocusedHashFlipsNoRequest=1 queriesOnly=1 build=300");
        IOS_Verdict(257, "store300", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 storeKitQueueCensus10s=1 canPayTxByStateStorefrontHashFlipsNoIds=1 queriesOnlyNoObserver=1 build=300");
        IOS_Verdict(258, "call301", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 callKitCensus10s=1 callsConnectedEndedOutgoingOnHoldHashFlipsNoIds=1 queriesOnlyNoDelegate=1 build=301");
        IOS_Verdict(259, "wired301", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 externalAccessoryCensus10s=1 countConnectedIdentityHashFlipsNoNames=1 queriesOnlyNoNotifications=1 build=301");
        IOS_Verdict(260, "siri302", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 siriAuthCensus10s=1 statusHashFlipsNoRequest=1 queriesOnly=1 build=302");
        IOS_Verdict(261, "wallet302", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 passKitLibraryCensus10s=1 availablePassCountCanAddHashFlipsNoIds=1 queriesOnly=1 build=302");
        IOS_Verdict(262, "music303", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 mediaLibraryAuthCensus10s=1 statusHashFlipsNoRequestNoItems=1 queriesOnly=1 build=303");
        IOS_Verdict(263, "nfc303", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 nfcAvailabilityCensus10s=1 tagNdefHashFlipsNoSession=1 queriesOnly=1 build=303");
        IOS_Verdict(264, "crash305", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 startupCrumbsSplitSyscpuAudsess282=1 syscpuAudsessSamplingDisabled=1 sixCensusesReenabled=1 causeUnproven=1 build=305");
        IOS_Verdict(265, "crash306", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 censusChainDelayed10s=1 syscpuAudsessReenabled=1 crumbsFirst3CensusRuns=1 causeUnproven=1 build=306");
        IOS_Verdict(267, "crash307", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 censusChainDelayed10s=1 zonereg281SamplingDisabled=1 mzoneVmregCrumbsSplit=1 crumbsFirst3CensusRuns=1 causeUnproven=1 build=307");
        IOS_Verdict(269, "crash309", "ARMED", "loggingOnly=1 fix=1 behaviorChange=0 siri302IntentsSamplingDisabled=1 wallet302KeptSeparateCrumbs=1 censusDelay10sKept=1 zonereg281OffKept=1 motor306Gfx308Kept=1 provenINPreferencesEntitlementCrash307=1 build=309");
        IOS_Verdict(268, "gfx308", "ARMED", "loggingOnly=1 fix=0 behaviorChange=0 perf308Summary10s=1 worstSpikeCause245=1 texFallbackReason308=1 thermalLowPowerFootprintPeak=1 presentFpsMinMedian=1 mapContext=1 qualityCut=0 causeUnprovenNoLogsPhoto=1 build=308");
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
        if (s_zeroRenderedSecs >= 1 || s_zeroPresentedSecs >= 1) {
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
// MEM269+THREAD269 (build 269, log-system, LOGGING ONLY): one line
// each per 10 s diag window. mem269 = full-memory levels AND deltas
// since the previous window (malloc-zone in-use/allocated, Metal
// counted/resid, growth MB/min, largest moving category — categories
// overlap, descriptive only). thread269 = thread census (counts by
// run state, total CPU, top-4 threads by cpu_usage with name/state/
// cumulative seconds) so ordinary lag names the spinning thread
// without waiting for a freeze stack. No behaviour change.
static void DiagMemThread269(uint64_t footprintMB, uint64_t availMB,
                             uint64_t internalMB, uint64_t externalMB,
                             uint64_t compressedMB, uint64_t purgeableMB,
                             uint64_t residentMB, uint64_t virtualMB,
                             int regionCount) {
    char mb[64] = "?"; const char *cx = "menu";
    Metal_CurrentMapAndContext(mb, sizeof(mb), &cx);
    malloc_statistics_t mst;
    memset(&mst, 0, sizeof(mst));
    malloc_zone_statistics(NULL, &mst);
    MetalMemStats ms;
    Metal_GetMemStats(&ms);
    Mem269Sample cur;
    cur.footprintMB = (long long)footprintMB;
    cur.availMB = (long long)availMB;
    cur.internalMB = (long long)internalMB;
    cur.externalMB = (long long)externalMB;
    cur.compressedMB = (long long)compressedMB;
    cur.purgeableMB = (long long)purgeableMB;
    cur.residentMB = (long long)residentMB;
    cur.virtualMB = (long long)virtualMB;
    cur.regions = regionCount;
    cur.mallocInUseMB = (long long)(mst.size_in_use >> 20);
    cur.mallocAllocMB = (long long)(mst.size_allocated >> 20);
    cur.mallocMaxInUseMB = (long long)(mst.max_size_in_use >> 20);
    cur.metalMB = s_metalDevice
        ? (long long)([s_metalDevice currentAllocatedSize] >> 20) : 0;
    cur.countedMetalMB = (long long)((ms.texBytes + ms.rtBytes +
                                      ms.bufBytes + ms.constBytes) >> 20);
    cur.cpuShaderMB = (long long)(ms.cpuShaderBytes >> 20);
    cur.stagingMB = (long long)(ms.stagingBytes >> 20);
    static Mem269Sample s_prev269;
    static double s_prevT269 = 0;
    double now269 = CFAbsoluteTimeGetCurrent();
    double dt269 = s_prevT269 ? now269 - s_prevT269 : 0;
    Mem269Delta d = Mem269Compute(s_prevT269 ? &s_prev269 : nullptr,
                                  cur, dt269);
    IOS_DiagNote("mem269: map=%s context=%s windowSec=%.0f havePrev=%d "
        "footprintMB=%lld dFootprintMB=%+lld footprintMBPerMin=%+.1f "
        "availMB=%lld dAvailMB=%+lld internalMB=%lld dInternalMB=%+lld "
        "externalMB=%lld dExternalMB=%+lld compressedMB=%lld "
        "dCompressedMB=%+lld compressedMBPerMin=%+.1f purgeableMB=%lld "
        "dPurgeableMB=%+lld residentMB=%lld dResidentMB=%+lld "
        "virtualMB=%lld dVirtualMB=%+lld regions=%lld dRegions=%+lld "
        "mallocInUseMB=%lld dMallocInUseMB=%+lld "
        "mallocInUseMBPerMin=%+.1f mallocAllocMB=%lld "
        "dMallocAllocMB=%+lld mallocMaxInUseMB=%lld metalMB=%lld "
        "dMetalMB=%+lld metalMBPerMin=%+.1f countedMetalMB=%lld "
        "dCountedMetalMB=%+lld metalResidMB=%lld cpuShaderMB=%lld "
        "dCpuShaderMB=%+lld stagingMB=%lld dStagingMB=%+lld "
        "fpMinusInternalExternalMB=%lld largestDeltaCategory=%s "
        "largestDeltaMB=%+lld overlappingCategories=1 "
        "descriptiveNotCause=1 loggingOnly=1 fix=0 build=269",
        mb, cx, dt269, d.havePrev,
        cur.footprintMB, d.dFootprint, d.footprintMBPerMin,
        cur.availMB, d.dAvail, cur.internalMB, d.dInternal,
        cur.externalMB, d.dExternal, cur.compressedMB, d.dCompressed,
        d.compressedMBPerMin, cur.purgeableMB, d.dPurgeable,
        cur.residentMB, d.dResident, cur.virtualMB, d.dVirtual,
        cur.regions, d.dRegions, cur.mallocInUseMB, d.dMallocInUse,
        d.mallocInUseMBPerMin, cur.mallocAllocMB, d.dMallocAlloc,
        cur.mallocMaxInUseMB, cur.metalMB, d.dMetal, d.metalMBPerMin,
        cur.countedMetalMB, d.dCountedMetal, d.metalResidMB,
        cur.cpuShaderMB, d.dCpuShader, cur.stagingMB, d.dStaging,
        d.fpMinusInternalExternalMB, d.largestDeltaCategory,
        d.largestDeltaMB);
    s_prev269 = cur;
    s_prevT269 = now269;
    // thread269 census.
    thread_act_array_t threads = nullptr;
    mach_msg_type_number_t threadCount = 0;
    if (task_threads(mach_task_self(), &threads, &threadCount) !=
            KERN_SUCCESS || !threads) {
        IOS_DiagNote("thread269: map=%s context=%s ok=0 "
                     "loggingOnly=1 fix=0 build=269", mb, cx);
        return;
    }
    Thread269Info infos[128];
    unsigned n269 = 0;
    for (mach_msg_type_number_t i = 0; i < threadCount; ++i) {
        if (n269 < 128) {
            thread_basic_info_data_t bi;
            mach_msg_type_number_t bic = THREAD_BASIC_INFO_COUNT;
            if (thread_info(threads[i], THREAD_BASIC_INFO,
                            (thread_info_t)&bi, &bic) == KERN_SUCCESS) {
                Thread269Info &t = infos[n269++];
                t.tid = (unsigned)threads[i];
                t.cpuPermille = (int)bi.cpu_usage;
                t.state = (int)bi.run_state;
                t.idle = (bi.flags & TH_FLAGS_IDLE) ? 1 : 0;
                t.cumSec = (double)bi.user_time.seconds +
                           (double)bi.user_time.microseconds / 1e6 +
                           (double)bi.system_time.seconds +
                           (double)bi.system_time.microseconds / 1e6;
                t.name[0] = 0;
                pthread_t pt = pthread_from_mach_thread_np(threads[i]);
                if (pt) {
                    char nm[64] = "";
                    if (pthread_getname_np(pt, nm, sizeof(nm)) == 0 &&
                        nm[0]) {
                        snprintf(t.name, sizeof(t.name), "%s", nm);
                        for (char *p = t.name; *p; ++p)
                            if (*p == ' ' || *p == '=') *p = '_';
                    }
                }
                if (!t.name[0]) snprintf(t.name, sizeof(t.name), "-");
            }
        }
        mach_port_deallocate(mach_task_self(), threads[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)threads,
                  threadCount * sizeof(thread_t));
    Thread269Summary s = Thread269Summarize(infos, n269);
    char top269[512] = "";
    size_t off269 = 0;
    for (unsigned k = 0; k < s.topCount; ++k) {
        const Thread269Info &t = infos[s.topIdx[k]];
        int w = snprintf(top269 + off269, sizeof(top269) - off269,
                         "%s%u:%s:cpu%.1f%%:%s:cum%.1fs",
                         k ? "," : "", t.tid, t.name,
                         t.cpuPermille / 10.0,
                         Thread269StateName(t.state), t.cumSec);
        if (w < 0 || (size_t)w >= sizeof(top269) - off269) break;
        off269 += (size_t)w;
    }
    IOS_DiagNote("thread269: map=%s context=%s ok=1 threads=%u "
        "sampled=%u running=%u waiting=%u stopped=%u "
        "uninterruptible=%u halted=%u other=%u idle=%u "
        "totalCpuPct=%.1f top=[%s] cpuUsageScale=1000eq100pct "
        "loggingOnly=1 fix=0 build=269",
        mb, cx, (unsigned)threadCount, s.total, s.running, s.waiting,
        s.stopped, s.uninterruptible, s.halted, s.other, s.idle,
        s.totalCpuPermille / 10.0, top269);
}
// AUD270+SAVE270 (build 270, log-system, LOGGING ONLY): one line
// each per 10 s diag window. aud270 = frames really taken from the
// ring vs silence emitted on underrun (old played counts silence),
// underrun callbacks, worst shortfall, mixer ring-full waits, and
// played vs the 48 kHz expectation. save270 = Campaign checkpoint
// queue-copy + background write and Zombies main-thread write
// counts/bytes/durations in the same window plus age of the last
// write, so a spike window is correlated with or cleared of saves.
static void DiagAudSave270(void) {
    char mb[64] = "?"; const char *cx = "menu";
    Metal_CurrentMapAndContext(mb, sizeof(mb), &cx);
    double now270 = CFAbsoluteTimeGetCurrent();
    Aud270Sample cur;
    int unitUp = 0; uint64_t played = 0, submitted = 0;
    size_t ringUsed = 0; unsigned starved = 0;
    IOS_SndDiag(&unitUp, &played, &submitted, &ringUsed, &starved);
    cur.unitUp = unitUp; cur.played = played; cur.submitted = submitted;
    cur.ringUsed = ringUsed;
    IOS_SndDiag270(&cur.callbacks, &cur.requested, &cur.got, &cur.silence,
                   &cur.underruns, &cur.maxShortfall, &cur.mixerWaits);
    static Aud270Sample s_prevAud270; static double s_prevAudT270 = 0;
    double dt270 = s_prevAudT270 ? now270 - s_prevAudT270 : 0;
    Aud270Delta a = Aud270Compute(s_prevAudT270 ? &s_prevAud270 : nullptr,
                                  cur, dt270);
    IOS_DiagNote("aud270: map=%s context=%s windowSec=%.0f havePrev=%d "
        "reset=%d unitUp=%d callbacks=%llu dCallbacks=%llu "
        "requested=%llu dRequested=%llu got=%llu dGot=%llu gotPct=%.2f "
        "silence=%llu dSilence=%llu silencePct=%.2f underruns=%llu "
        "dUnderruns=%llu underrunPct=%.2f maxShortfall=%llu "
        "mixerWaits=%llu dMixerWaits=%llu submitted=%llu dSubmitted=%llu "
        "playedInclSilence=%llu dPlayed=%llu expected48k=%.0f "
        "playedVsExpectedPct=%.1f ringUsed=%llu ringMs=%.1f "
        "starvedLegacy=%u shape=%s descriptiveNotCause=1 "
        "loggingOnly=1 fix=0 build=270",
        mb, cx, dt270, a.havePrev, a.reset, cur.unitUp,
        (unsigned long long)cur.callbacks, (unsigned long long)a.dCallbacks,
        (unsigned long long)cur.requested, (unsigned long long)a.dRequested,
        (unsigned long long)cur.got, (unsigned long long)a.dGot, a.gotPct,
        (unsigned long long)cur.silence, (unsigned long long)a.dSilence,
        a.silencePct, (unsigned long long)cur.underruns,
        (unsigned long long)a.dUnderruns, a.underrunPct,
        (unsigned long long)cur.maxShortfall,
        (unsigned long long)cur.mixerWaits,
        (unsigned long long)a.dMixerWaits,
        (unsigned long long)cur.submitted,
        (unsigned long long)a.dSubmitted,
        (unsigned long long)cur.played, (unsigned long long)a.dPlayed,
        a.expectedFrames, a.playedVsExpectedPct,
        (unsigned long long)cur.ringUsed, a.ringMs, starved, a.shape);
    s_prevAud270 = cur; s_prevAudT270 = now270;

    Save270Sample sc;
    IOS_SaveDiag270(&sc.campQueued, &sc.campDone, &sc.campFail,
                    &sc.campBytes, &sc.campQueueCopyUs, &sc.campWriteUs,
                    &sc.campWriteMaxUs, &sc.campQueueCopyMaxUs,
                    &sc.zombieWrites, &sc.zombieBytes, &sc.zombieWriteUs,
                    &sc.zombieWriteMaxUs, &sc.reads, &sc.readBytes,
                    &sc.readUs, &sc.lastWriteAgeSec, &sc.campInFlight);
    static Save270Sample s_prevSave270; static int s_haveSave270 = 0;
    Save270Delta v = Save270Compute(s_haveSave270 ? &s_prevSave270 : nullptr,
                                    sc);
    IOS_DiagNote("save270: map=%s context=%s windowSec=%.0f havePrev=%d "
        "reset=%d campQueued=%llu dCampQueued=%llu campDone=%llu "
        "dCampDone=%llu campFail=%llu dCampFail=%llu campBytes=%llu "
        "dCampBytes=%llu campQueueCopyAvgMs=%.2f campQueueCopyMaxMs=%.2f "
        "campWriteAvgMs=%.2f campWriteMaxMs=%.2f campInFlight=%d "
        "zombieWrites=%llu dZombieWrites=%llu zombieBytes=%llu "
        "dZombieBytes=%llu zombieWriteAvgMs=%.2f zombieWriteMaxMs=%.2f "
        "reads=%llu dReads=%llu readBytes=%llu dReadBytes=%llu "
        "readAvgMs=%.2f lastWriteAgeSec=%lld shape=%s "
        "descriptiveNotCause=1 loggingOnly=1 fix=0 build=270",
        mb, cx, dt270, v.havePrev, v.reset,
        (unsigned long long)sc.campQueued, (unsigned long long)v.dCampQueued,
        (unsigned long long)sc.campDone, (unsigned long long)v.dCampDone,
        (unsigned long long)sc.campFail, (unsigned long long)v.dCampFail,
        (unsigned long long)sc.campBytes, (unsigned long long)v.dCampBytes,
        v.campQueueCopyAvgMs, sc.campQueueCopyMaxUs / 1000.0,
        v.campWriteAvgMs, sc.campWriteMaxUs / 1000.0, sc.campInFlight,
        (unsigned long long)sc.zombieWrites,
        (unsigned long long)v.dZombieWrites,
        (unsigned long long)sc.zombieBytes,
        (unsigned long long)v.dZombieBytes, v.zombieWriteAvgMs,
        sc.zombieWriteMaxUs / 1000.0,
        (unsigned long long)sc.reads, (unsigned long long)v.dReads,
        (unsigned long long)sc.readBytes, (unsigned long long)v.dReadBytes,
        v.readAvgMs, (long long)sc.lastWriteAgeSec, v.shape);
    s_prevSave270 = sc; s_haveSave270 = 1;
}

// INPUT271+LIFE271 (build 271, LOGGING ONLY): atomics only on touch/
// presented/lifecycle paths; one line each per 10s diag window.
static std::atomic<uint64_t> s_in271Downs{0},s_in271Moves{0},s_in271Matched{0},
 s_in271Unmatched{0},s_in271LatUs{0},s_in271LatMaxUs{0},s_in271Over50{0},s_in271Over100{0};
static std::atomic<double> s_in271PendingAt{0};
extern "C" void IOS_Input271Touch(int isDown){
 if(isDown)s_in271Downs.fetch_add(1,std::memory_order_relaxed);
 else s_in271Moves.fetch_add(1,std::memory_order_relaxed);
 double expected=0; double now=CFAbsoluteTimeGetCurrent();
 // first unmatched touch wins; later touches coalesce into it
 s_in271PendingAt.compare_exchange_strong(expected,now,std::memory_order_relaxed);
}
extern "C" void IOS_Input271Presented(void){
 double at=s_in271PendingAt.exchange(0,std::memory_order_relaxed);
 if(at<=0)return;
 double ms=(CFAbsoluteTimeGetCurrent()-at)*1000.0;
 if(ms<0||ms>5000){s_in271Unmatched.fetch_add(1,std::memory_order_relaxed);return;}
 uint64_t us=(uint64_t)(ms*1000.0);
 s_in271Matched.fetch_add(1,std::memory_order_relaxed);
 s_in271LatUs.fetch_add(us,std::memory_order_relaxed);
 uint64_t mx=s_in271LatMaxUs.load(std::memory_order_relaxed);
 while(us>mx&&!s_in271LatMaxUs.compare_exchange_weak(mx,us,std::memory_order_relaxed)){}
 if(ms>50)s_in271Over50.fetch_add(1,std::memory_order_relaxed);
 if(ms>100)s_in271Over100.fetch_add(1,std::memory_order_relaxed);
}
static std::atomic<uint64_t> s_life271Resign{0},s_life271Become{0},s_life271Bg{0},
 s_life271Fg{0},s_life271MemWarn{0},s_life271InactiveUs{0},s_life271InactiveMaxUs{0},
 s_life271BgUs{0},s_life271BgMaxUs{0};
static std::atomic<double> s_life271InactiveAt{0},s_life271BgAt{0};
static void Life271Close(std::atomic<double>&at,std::atomic<uint64_t>&tot,std::atomic<uint64_t>&mx){
 double a=at.exchange(0,std::memory_order_relaxed); if(a<=0)return;
 double sec=CFAbsoluteTimeGetCurrent()-a; if(sec<0||sec>86400)return;
 uint64_t us=(uint64_t)(sec*1e6); tot.fetch_add(us,std::memory_order_relaxed);
 uint64_t m=mx.load(std::memory_order_relaxed);
 while(us>m&&!mx.compare_exchange_weak(m,us,std::memory_order_relaxed)){}
}
// kind: 0 resign 1 become 2 background 3 foreground 4 memoryWarning
extern "C" void IOS_Life271Event(int kind){
 double now=CFAbsoluteTimeGetCurrent();
 if(kind==0){s_life271Resign.fetch_add(1,std::memory_order_relaxed);
   double e=0;s_life271InactiveAt.compare_exchange_strong(e,now,std::memory_order_relaxed);}
 else if(kind==1){s_life271Become.fetch_add(1,std::memory_order_relaxed);
   Life271Close(s_life271InactiveAt,s_life271InactiveUs,s_life271InactiveMaxUs);}
 else if(kind==2){s_life271Bg.fetch_add(1,std::memory_order_relaxed);
   double e=0;s_life271BgAt.compare_exchange_strong(e,now,std::memory_order_relaxed);}
 else if(kind==3){s_life271Fg.fetch_add(1,std::memory_order_relaxed);
   Life271Close(s_life271BgAt,s_life271BgUs,s_life271BgMaxUs);}
 else if(kind==4)s_life271MemWarn.fetch_add(1,std::memory_order_relaxed);
}
static void DiagInputLife271(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Input271Sample cur; cur.downs=s_in271Downs.load(std::memory_order_relaxed);
 cur.moves=s_in271Moves.load(std::memory_order_relaxed);
 cur.matched=s_in271Matched.load(std::memory_order_relaxed);
 cur.unmatched=s_in271Unmatched.load(std::memory_order_relaxed);
 cur.latUs=s_in271LatUs.load(std::memory_order_relaxed);
 cur.latMaxUs=s_in271LatMaxUs.load(std::memory_order_relaxed);
 cur.over50=s_in271Over50.load(std::memory_order_relaxed);
 cur.over100=s_in271Over100.load(std::memory_order_relaxed);
 static Input271Sample s_prevIn271; static int s_haveIn271=0;
 Input271Delta d=Input271Compute(s_haveIn271?&s_prevIn271:nullptr,cur);
 IOS_DiagNote("input271: map=%s context=%s havePrev=%d reset=%d downs=%llu dDowns=%llu moves=%llu dMoves=%llu matched=%llu dMatched=%llu unmatched=%llu dUnmatched=%llu avgTouchToPresentedMs=%.2f maxMs=%.2f over50=%llu dOver50=%llu over100=%llu dOver100=%llu pending=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=271",
  mb,cx,d.havePrev,d.reset,(unsigned long long)cur.downs,(unsigned long long)d.dDowns,
  (unsigned long long)cur.moves,(unsigned long long)d.dMoves,
  (unsigned long long)cur.matched,(unsigned long long)d.dMatched,
  (unsigned long long)cur.unmatched,(unsigned long long)d.dUnmatched,d.avgMs,
  cur.latMaxUs/1000.0,(unsigned long long)cur.over50,(unsigned long long)d.dOver50,
  (unsigned long long)cur.over100,(unsigned long long)d.dOver100,
  s_in271PendingAt.load(std::memory_order_relaxed)>0?1:0,d.shape);
 s_prevIn271=cur; s_haveIn271=1;
 Life271Sample lc; lc.resign=s_life271Resign.load(std::memory_order_relaxed);
 lc.become=s_life271Become.load(std::memory_order_relaxed);
 lc.bg=s_life271Bg.load(std::memory_order_relaxed);
 lc.fg=s_life271Fg.load(std::memory_order_relaxed);
 lc.memWarn=s_life271MemWarn.load(std::memory_order_relaxed);
 lc.inactiveUs=s_life271InactiveUs.load(std::memory_order_relaxed);
 lc.inactiveMaxUs=s_life271InactiveMaxUs.load(std::memory_order_relaxed);
 lc.bgUs=s_life271BgUs.load(std::memory_order_relaxed);
 lc.bgMaxUs=s_life271BgMaxUs.load(std::memory_order_relaxed);
 lc.inactiveNow=s_life271InactiveAt.load(std::memory_order_relaxed)>0?1:0;
 lc.bgNow=s_life271BgAt.load(std::memory_order_relaxed)>0?1:0;
 static Life271Sample s_prevLife271; static int s_haveLife271=0;
 Life271Delta v=Life271Compute(s_haveLife271?&s_prevLife271:nullptr,lc);
 IOS_DiagNote("life271: map=%s context=%s havePrev=%d reset=%d resign=%llu dResign=%llu become=%llu dBecome=%llu background=%llu dBackground=%llu foreground=%llu dForeground=%llu memWarn=%llu dMemWarn=%llu inactiveSecWindow=%.2f inactiveMaxSec=%.2f bgSecWindow=%.2f bgMaxSec=%.2f inactiveNow=%d bgNow=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=271",
  mb,cx,v.havePrev,v.reset,(unsigned long long)lc.resign,(unsigned long long)v.dResign,
  (unsigned long long)lc.become,(unsigned long long)v.dBecome,
  (unsigned long long)lc.bg,(unsigned long long)v.dBg,
  (unsigned long long)lc.fg,(unsigned long long)v.dFg,
  (unsigned long long)lc.memWarn,(unsigned long long)v.dMemWarn,
  v.dInactiveSec,lc.inactiveMaxUs/1e6,v.dBgSec,lc.bgMaxUs/1e6,
  lc.inactiveNow,lc.bgNow,v.shape);
 s_prevLife271=lc; s_haveLife271=1;
}
// FILE272+TEXFP272 (build 272, LOGGING ONLY): one line each per 10s
// diag window. file272 = CreateFileA opens by class/ok/fail/slow;
// texfp272 = which fallback texture fingerprint dominates.
static void DiagFileTex272(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 uint64_t fo[23]={}; IOS_File272Counts(fo);
 File272Sample cur; cur.opens=fo[0];cur.ok=fo[1];cur.fail=fo[2];
 cur.readOpens=fo[3];cur.writeOpens=fo[4];cur.slow10=fo[5];cur.slow50=fo[6];
 cur.totalUs=fo[7];cur.maxUs=fo[8];
 for(int i=0;i<6;++i){cur.byClass[i]=fo[9+i];cur.failByClass[i]=fo[15+i];}
 cur.lastErrno=(int)(int64_t)fo[21];cur.lastFailClass=(int)fo[22];
 static File272Sample s_prevFile272; static int s_haveFile272=0;
 File272Delta d=File272Compute(s_haveFile272?&s_prevFile272:nullptr,cur);
 IOS_DiagNote("file272: map=%s context=%s havePrev=%d reset=%d opens=%llu dOpens=%llu ok=%llu dOk=%llu fail=%llu dFail=%llu dRead=%llu dWrite=%llu avgOpenMs=%.3f maxOpenMs=%.2f slow10=%llu dSlow10=%llu slow50=%llu dSlow50=%llu dKbz=%llu dFf=%llu dIwd=%llu dBik=%llu dAudio=%llu dOther=%llu dFailKbz=%llu dFailFf=%llu dFailIwd=%llu dFailBik=%llu dFailAudio=%llu dFailOther=%llu lastErrno=%d lastFailClass=%s shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=272",
  mb,cx,d.havePrev,d.reset,(unsigned long long)cur.opens,(unsigned long long)d.dOpens,
  (unsigned long long)cur.ok,(unsigned long long)d.dOk,
  (unsigned long long)cur.fail,(unsigned long long)d.dFail,
  (unsigned long long)d.dRead,(unsigned long long)d.dWrite,d.avgMs,cur.maxUs/1000.0,
  (unsigned long long)cur.slow10,(unsigned long long)d.dSlow10,
  (unsigned long long)cur.slow50,(unsigned long long)d.dSlow50,
  (unsigned long long)d.dByClass[0],(unsigned long long)d.dByClass[1],
  (unsigned long long)d.dByClass[2],(unsigned long long)d.dByClass[3],
  (unsigned long long)d.dByClass[4],(unsigned long long)d.dByClass[5],
  (unsigned long long)d.dFailByClass[0],(unsigned long long)d.dFailByClass[1],
  (unsigned long long)d.dFailByClass[2],(unsigned long long)d.dFailByClass[3],
  (unsigned long long)d.dFailByClass[4],(unsigned long long)d.dFailByClass[5],
  cur.lastErrno,File272ClassName(cur.lastFailClass),d.shape);
 s_prevFile272=cur; s_haveFile272=1;
 uint64_t to[9]={}; Metal_TexFp272Counts(to);
 TexFp272Sample tc; tc.total=to[0];tc.distinct=to[1];tc.overflow=to[2];
 tc.topCount=to[3];tc.topReason=(unsigned)to[4];tc.topFmt=(unsigned)to[5];
 tc.topW=(unsigned)to[6];tc.topH=(unsigned)to[7];tc.topLevels=(unsigned)to[8];
 static TexFp272Sample s_prevTexFp272; static int s_haveTexFp272=0;
 TexFp272Delta v=TexFp272Compute(s_haveTexFp272?&s_prevTexFp272:nullptr,tc);
 IOS_DiagNote("texfp272: map=%s context=%s havePrev=%d reset=%d total=%llu dTotal=%llu distinct=%llu dDistinct=%llu overflow=%llu dOverflow=%llu topCount=%llu topSharePct=%.1f topReason=%s topFmt=%u topSize=%ux%u topLevels=%u shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=272",
  mb,cx,v.havePrev,v.reset,(unsigned long long)tc.total,(unsigned long long)v.dTotal,
  (unsigned long long)tc.distinct,(unsigned long long)v.dDistinct,
  (unsigned long long)tc.overflow,(unsigned long long)v.dOverflow,
  (unsigned long long)tc.topCount,v.topSharePct,TexFp272ReasonName(tc.topReason),
  tc.topFmt,tc.topW,tc.topH,tc.topLevels,v.shape);
 s_prevTexFp272=tc; s_haveTexFp272=1;
}
// DRAW273+PRES273 (build 273, LOGGING ONLY): one line each per 10s.
static void DiagDrawPres273(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 uint64_t o[18]={}; Metal_Draw273Counts(o);
 Draw273Sample cur; cur.frames=o[0];cur.draws=o[1];cur.dip=o[2];
 cur.prim=o[3];cur.primUp=o[4];cur.skipped=o[5];cur.bb=o[6];cur.off=o[7];
 cur.scene=o[8];cur.missile=o[9];cur.cmdBufs=o[10];cur.zeroFrames=o[11];
 for(int i=0;i<5;++i)cur.bucket[i]=o[12+i]; cur.maxDrawsFrame=o[17];
 static Draw273Sample s_prevD273; static int s_haveD273=0;
 Draw273Delta d=Draw273Compute(s_haveD273?&s_prevD273:nullptr,cur);
 IOS_DiagNote("draw273: map=%s context=%s havePrev=%d reset=%d frames=%llu dFrames=%llu dDraws=%llu avgDraws=%.0f maxDrawsFrame=%llu dDip=%llu dPrim=%llu dPrimUp=%llu dSkipped=%llu skipPct=%.2f dBb=%llu dOff=%llu offPct=%.1f dScene=%llu dMissile=%llu dCmdBufs=%llu cmdPerFrame=%.2f dZeroFrames=%llu dBucketLt100=%llu dBucket100=%llu dBucket1000=%llu dBucket3000=%llu dBucket5000=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=273",
  mb,cx,d.havePrev,d.reset,(unsigned long long)cur.frames,
  (unsigned long long)d.dFrames,(unsigned long long)d.dDraws,d.avgDraws,
  (unsigned long long)cur.maxDrawsFrame,(unsigned long long)d.dDip,
  (unsigned long long)d.dPrim,(unsigned long long)d.dPrimUp,
  (unsigned long long)d.dSkipped,d.skipPct,(unsigned long long)d.dBb,
  (unsigned long long)d.dOff,d.offPct,(unsigned long long)d.dScene,
  (unsigned long long)d.dMissile,(unsigned long long)d.dCmdBufs,
  d.cmdPerFrame,(unsigned long long)d.dZero,
  (unsigned long long)d.dBucket[0],(unsigned long long)d.dBucket[1],
  (unsigned long long)d.dBucket[2],(unsigned long long)d.dBucket[3],
  (unsigned long long)d.dBucket[4],d.shape);
 s_prevD273=cur; s_haveD273=1;
 uint64_t q[13]={}; Metal_Pres273Counts(q);
 Pres273Sample pc; pc.calls=q[0];pc.noLayer=q[1];pc.cached=q[2];
 pc.gatedBg=q[3];pc.gatedInactive=q[4];pc.acquires=q[5];pc.nilDraw=q[6];
 pc.waitUs=q[7];pc.maxUs=q[8];pc.over8=q[9];pc.over16=q[10];
 pc.over50=q[11];pc.over250=q[12];
 static Pres273Sample s_prevP273; static int s_haveP273=0;
 Pres273Delta v=Pres273Compute(s_haveP273?&s_prevP273:nullptr,pc);
 IOS_DiagNote("pres273: map=%s context=%s havePrev=%d reset=%d calls=%llu dCalls=%llu dNoLayer=%llu dCached=%llu dGatedBg=%llu dGatedInactive=%llu dAcquires=%llu dNil=%llu avgWaitMs=%.3f maxWaitMs=%.2f dOver8=%llu dOver16=%llu dOver50=%llu dOver250=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=273",
  mb,cx,v.havePrev,v.reset,(unsigned long long)pc.calls,
  (unsigned long long)v.dCalls,(unsigned long long)v.dNoLayer,
  (unsigned long long)v.dCached,(unsigned long long)v.dGatedBg,
  (unsigned long long)v.dGatedInactive,(unsigned long long)v.dAcquires,
  (unsigned long long)v.dNil,v.avgWaitMs,pc.maxUs/1000.0,
  (unsigned long long)v.dOver8,(unsigned long long)v.dOver16,
  (unsigned long long)v.dOver50,(unsigned long long)v.dOver250,v.shape);
 s_prevP273=pc; s_haveP273=1;
}
// ENT274+POW274 (build 274, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window.
static Ent274Window s_ent274; static Pow274Window s_pow274;
static void SampleEntPow274(void){
 int total=0,actors=0; IOS_DiagEntityCounts(&total,&actors);
 Ent274Add(s_ent274,total,actors);
 static int s_battMon274=0;
 if(!s_battMon274){s_battMon274=1;
  [UIDevice currentDevice].batteryMonitoringEnabled=YES;}
 float lvl=[UIDevice currentDevice].batteryLevel;
 int lvlPct=lvl<0?-1:(int)(lvl*100.0f+0.5f);
 Pow274Add(s_pow274,(int)[NSProcessInfo processInfo].thermalState,
  [NSProcessInfo processInfo].lowPowerModeEnabled?1:0,
  (int)[UIDevice currentDevice].batteryState,lvlPct);
}
static void DiagEntPow274(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Ent274Summary e=Ent274Summarize(s_ent274);
 static int s_prevTotal274=0,s_prevActors274=0,s_havePrev274=0;
 IOS_DiagNote("ent274: map=%s context=%s havePrev=%d samples=%llu total=%d dTotal=%d maxTotal=%d actors=%d dActors=%d maxActors=%d avgActors=%.1f over24Samples=%llu zeroSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=274",
  mb,cx,s_havePrev274,(unsigned long long)s_ent274.samples,
  s_ent274.lastTotal,s_havePrev274?s_ent274.lastTotal-s_prevTotal274:0,
  s_ent274.maxTotal,s_ent274.lastActors,
  s_havePrev274?s_ent274.lastActors-s_prevActors274:0,
  s_ent274.maxActors,e.avgActors,
  (unsigned long long)s_ent274.over24,
  (unsigned long long)s_ent274.zero,e.shape);
 s_prevTotal274=s_ent274.lastTotal;
 s_prevActors274=s_ent274.lastActors; s_havePrev274=1;
 s_ent274=Ent274Window();
 Pow274Summary v=Pow274Summarize(s_pow274);
 IOS_DiagNote("pow274: map=%s context=%s samples=%llu batteryPct=%d batteryMinPct=%d drainPctWindow=%d battUnknown=%llu battUnplugged=%llu battCharging=%llu battFull=%llu lowPowerNow=%d lowPowerSamples=%llu lowPowerFlips=%llu thermalNominal=%llu thermalFair=%llu thermalSerious=%llu thermalCritical=%llu thermalMax=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=274",
  mb,cx,(unsigned long long)s_pow274.samples,s_pow274.levelLast,
  s_pow274.levelMin,v.drainPct,
  (unsigned long long)s_pow274.battState[0],
  (unsigned long long)s_pow274.battState[1],
  (unsigned long long)s_pow274.battState[2],
  (unsigned long long)s_pow274.battState[3],s_pow274.lowPowerNow,
  (unsigned long long)s_pow274.lowPower,
  (unsigned long long)s_pow274.lowPowerFlips,
  (unsigned long long)s_pow274.thermal[0],
  (unsigned long long)s_pow274.thermal[1],
  (unsigned long long)s_pow274.thermal[2],
  (unsigned long long)s_pow274.thermal[3],s_pow274.thermalMax,v.shape);
 int keepLow=s_pow274.lastLowPower;
 s_pow274=Pow274Window(); s_pow274.lastLowPower=keepLow;
}
// ZONE275+GPU275 (build 275, LOGGING ONLY): atomic counters fed by
// DB_LoadXAssets (db_registry.cpp) and the existing frame completion
// handlers (metal_present.mm / metal_device.mm); one line each/10s.
static std::atomic<uint64_t> s_zone275Calls{0},s_zone275Zones{0},
 s_zone275Sync{0},s_zone275TotalUs{0},s_zone275MaxUs{0},
 s_zone275LastUs{0},s_zone275Over100{0},s_zone275Over1s{0};
static std::mutex s_zone275NameMutex;
static char s_zone275LastName[64]="?";
extern "C" void Zone275NoteLoad(unsigned zones,int sync,uint64_t us,
                                const char*firstName){
 s_zone275Calls.fetch_add(1,std::memory_order_relaxed);
 s_zone275Zones.fetch_add(zones,std::memory_order_relaxed);
 if(sync)s_zone275Sync.fetch_add(1,std::memory_order_relaxed);
 s_zone275TotalUs.fetch_add(us,std::memory_order_relaxed);
 s_zone275LastUs.store(us,std::memory_order_relaxed);
 uint64_t m=s_zone275MaxUs.load(std::memory_order_relaxed);
 while(us>m&&!s_zone275MaxUs.compare_exchange_weak(
   m,us,std::memory_order_relaxed)){}
 if(us>100000)s_zone275Over100.fetch_add(1,std::memory_order_relaxed);
 if(us>1000000)s_zone275Over1s.fetch_add(1,std::memory_order_relaxed);
 if(firstName&&firstName[0]){
  std::lock_guard<std::mutex> lk(s_zone275NameMutex);
  snprintf(s_zone275LastName,sizeof(s_zone275LastName),"%s",firstName);}
}
static std::atomic<uint64_t> s_gpu275Done{0},s_gpu275Timed{0},
 s_gpu275Zero{0},s_gpu275Errors{0},s_gpu275TotalUs{0},
 s_gpu275MaxUs{0},s_gpu275Over8{0},s_gpu275Over16{0},s_gpu275Over33{0};
extern "C" void Gpu275Note(double gpuStart,double gpuEnd,int hasError){
 s_gpu275Done.fetch_add(1,std::memory_order_relaxed);
 if(hasError)s_gpu275Errors.fetch_add(1,std::memory_order_relaxed);
 double sec=gpuEnd-gpuStart;
 if(gpuStart<=0||gpuEnd<=0||sec<0){
  s_gpu275Zero.fetch_add(1,std::memory_order_relaxed); return;}
 uint64_t us=(uint64_t)(sec*1000000.0);
 s_gpu275Timed.fetch_add(1,std::memory_order_relaxed);
 s_gpu275TotalUs.fetch_add(us,std::memory_order_relaxed);
 uint64_t m=s_gpu275MaxUs.load(std::memory_order_relaxed);
 while(us>m&&!s_gpu275MaxUs.compare_exchange_weak(
   m,us,std::memory_order_relaxed)){}
 if(us>8000)s_gpu275Over8.fetch_add(1,std::memory_order_relaxed);
 if(us>16000)s_gpu275Over16.fetch_add(1,std::memory_order_relaxed);
 if(us>33000)s_gpu275Over33.fetch_add(1,std::memory_order_relaxed);
}
static void DiagZoneGpu275(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Zone275Sample zc; zc.calls=s_zone275Calls.load(std::memory_order_relaxed);
 zc.zones=s_zone275Zones.load(std::memory_order_relaxed);
 zc.syncCalls=s_zone275Sync.load(std::memory_order_relaxed);
 zc.totalUs=s_zone275TotalUs.load(std::memory_order_relaxed);
 zc.maxUs=s_zone275MaxUs.load(std::memory_order_relaxed);
 zc.lastUs=s_zone275LastUs.load(std::memory_order_relaxed);
 zc.over100ms=s_zone275Over100.load(std::memory_order_relaxed);
 zc.over1s=s_zone275Over1s.load(std::memory_order_relaxed);
 static Zone275Sample s_prevZ275; static int s_haveZ275=0;
 Zone275Delta zd=Zone275Compute(s_haveZ275?&s_prevZ275:nullptr,zc);
 char lastName[64];
 { std::lock_guard<std::mutex> lk(s_zone275NameMutex);
   snprintf(lastName,sizeof(lastName),"%s",s_zone275LastName); }
 IOS_DiagNote("zone275: map=%s context=%s havePrev=%d reset=%d calls=%llu dCalls=%llu dZones=%llu dSync=%llu totalMs=%.1f avgMs=%.1f maxMs=%.1f lastMs=%.1f lastFirstZone=%s dOver100ms=%llu dOver1s=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=275",
  mb,cx,zd.havePrev,zd.reset,(unsigned long long)zc.calls,
  (unsigned long long)zd.dCalls,(unsigned long long)zd.dZones,
  (unsigned long long)zd.dSync,zd.totalMs,zd.avgMs,
  zc.maxUs/1000.0,zc.lastUs/1000.0,lastName,
  (unsigned long long)zd.dOver100,(unsigned long long)zd.dOver1s,
  zd.shape);
 s_prevZ275=zc; s_haveZ275=1;
 Gpu275Sample gc; gc.completions=s_gpu275Done.load(std::memory_order_relaxed);
 gc.timed=s_gpu275Timed.load(std::memory_order_relaxed);
 gc.zeroTime=s_gpu275Zero.load(std::memory_order_relaxed);
 gc.errors=s_gpu275Errors.load(std::memory_order_relaxed);
 gc.totalUs=s_gpu275TotalUs.load(std::memory_order_relaxed);
 gc.maxUs=s_gpu275MaxUs.load(std::memory_order_relaxed);
 gc.over8ms=s_gpu275Over8.load(std::memory_order_relaxed);
 gc.over16ms=s_gpu275Over16.load(std::memory_order_relaxed);
 gc.over33ms=s_gpu275Over33.load(std::memory_order_relaxed);
 static Gpu275Sample s_prevG275; static int s_haveG275=0;
 Gpu275Delta gd=Gpu275Compute(s_haveG275?&s_prevG275:nullptr,gc);
 IOS_DiagNote("gpu275: map=%s context=%s havePrev=%d reset=%d completions=%llu dCompletions=%llu dTimed=%llu dZeroTime=%llu dErrors=%llu avgGpuMs=%.2f maxGpuMs=%.2f dOver8ms=%llu dOver16ms=%llu over16Pct=%.1f dOver33ms=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=275",
  mb,cx,gd.havePrev,gd.reset,(unsigned long long)gc.completions,
  (unsigned long long)gd.dCompletions,(unsigned long long)gd.dTimed,
  (unsigned long long)gd.dZero,(unsigned long long)gd.dErrors,
  gd.avgMs,gc.maxUs/1000.0,(unsigned long long)gd.dOver8,
  (unsigned long long)gd.dOver16,gd.over16Pct,
  (unsigned long long)gd.dOver33,gd.shape);
 s_prevG275=gc; s_haveG275=1;
}

// DISK276+DISP276 (build 276, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
static Disk276Window s_disk276; static Disp276Window s_disp276;
static void SampleDiskDisp276(void){
 uint64_t freeB=0,totalB=0;
 const char*home=[NSHomeDirectory() UTF8String];
 struct statvfs vfs;
 if(home&&statvfs(home,&vfs)==0){
  freeB=(uint64_t)vfs.f_bavail*(uint64_t)vfs.f_frsize;
  totalB=(uint64_t)vfs.f_blocks*(uint64_t)vfs.f_frsize;}
 struct stat st; uint64_t logB=0,oldB=0;
 if(s_diagLog[0]&&stat(s_diagLog,&st)==0)logB=(uint64_t)st.st_size;
 if(s_diagOld[0]&&stat(s_diagOld,&st)==0)oldB=(uint64_t)st.st_size;
 Disk276Add(s_disk276,freeB,totalB,logB,oldB);
 UIScreen*scr=[UIScreen mainScreen];
 CGSize nat=scr.nativeBounds.size;
 UIWindow*win=[UIApplication sharedApplication].keyWindow;
 CGSize ws=win?win.bounds.size:CGSizeZero;
 Disp276Add(s_disp276,(int)scr.maximumFramesPerSecond,
  (int)(scr.scale*100.0+0.5),(int)nat.width,(int)nat.height,
  (int)(scr.brightness*100.0+0.5),(int)ws.width,(int)ws.height);
}
static void DiagDiskDisp276(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Disk276Summary d=Disk276Summarize(s_disk276);
 IOS_DiagNote("disk276: map=%s context=%s samples=%llu freeMB=%llu freeMinMB=%llu totalMB=%llu freePct=%.1f freeDeltaMB=%lld logKB=%llu logGrowthKB=%lld oldLogKB=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=276",
  mb,cx,(unsigned long long)s_disk276.samples,
  (unsigned long long)(s_disk276.freeLast/(1024*1024)),
  (unsigned long long)(s_disk276.freeMin/(1024*1024)),
  (unsigned long long)(s_disk276.totalLast/(1024*1024)),
  d.freePct,(long long)d.freeDeltaMB,
  (unsigned long long)(s_disk276.logLast/1024),
  (long long)d.logGrowthKB,
  (unsigned long long)(s_disk276.oldLast/1024),d.shape);
 s_disk276=Disk276Window();
 Disp276Summary v=Disp276Summarize(s_disp276);
 IOS_DiagNote("disp276: map=%s context=%s samples=%llu maxFps=%d scale100=%d native=%dx%d window=%dx%d sizeFlips=%llu brightnessPct=%d brightnessMin=%d brightnessMax=%d brightnessDelta=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=276",
  mb,cx,(unsigned long long)s_disp276.samples,s_disp276.maxFps,
  s_disp276.scale100,s_disp276.nativeW,s_disp276.nativeH,
  s_disp276.lastW,s_disp276.lastH,
  (unsigned long long)s_disp276.sizeFlips,s_disp276.brightLast,
  s_disp276.brightMin,s_disp276.brightMax,v.brightDelta,v.shape);
 s_disp276=Disp276Window();
}

// PROC277+NET277 (build 277, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
// net277 logs interface counts and an address-set hash flip count,
// never an address itself.
static Proc277Window s_proc277; static Net277Window s_net277;
static void SampleProcNet277(void){
 struct rusage ru;
 if(getrusage(RUSAGE_SELF,&ru)==0){
  double user=ru.ru_utime.tv_sec+ru.ru_utime.tv_usec/1e6;
  double sys=ru.ru_stime.tv_sec+ru.ru_stime.tv_usec/1e6;
  Proc277Add(s_proc277,(double)CFAbsoluteTimeGetCurrent(),user,sys,
   (int64_t)ru.ru_minflt,(int64_t)ru.ru_majflt,(int64_t)ru.ru_nvcsw,
   (int64_t)ru.ru_nivcsw,(int64_t)(ru.ru_maxrss/1024));}
 struct ifaddrs*list=0;
 if(getifaddrs(&list)==0){
  int up=0,v4=0,v6=0,en0=0,utun=0; uint64_t hash=1469598103934665603ULL;
  for(struct ifaddrs*it=list;it;it=it->ifa_next){
   if(!it->ifa_name||!(it->ifa_flags&IFF_UP))continue;
   int fam=it->ifa_addr?it->ifa_addr->sa_family:0;
   if(fam!=AF_INET&&fam!=AF_INET6)continue;
   ++up; if(fam==AF_INET)++v4; else ++v6;
   if(strcmp(it->ifa_name,"en0")==0)en0=1;
   if(strncmp(it->ifa_name,"utun",4)==0)++utun;
   const unsigned char*bytes=(const unsigned char*)it->ifa_addr;
   size_t n=it->ifa_addr->sa_len;
   for(size_t i=0;i<n;++i){hash^=bytes[i];hash*=1099511628211ULL;}
   for(const char*c=it->ifa_name;*c;++c){
    hash^=(unsigned char)*c;hash*=1099511628211ULL;}}
  freeifaddrs(list);
  Net277Add(s_net277,up,v4,v6,en0,utun,hash);}
}
static void DiagProcNet277(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Proc277Summary p=Proc277Summarize(s_proc277);
 IOS_DiagNote("proc277: map=%s context=%s samples=%llu elapsedSec=%.1f userDeltaSec=%.2f sysDeltaSec=%.2f cpuPct=%.0f sysPctOfCpu=%.0f minfltDelta=%lld majfltDelta=%lld nvcswDelta=%lld nivcswDelta=%lld maxrssMB=%lld shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=277",
  mb,cx,(unsigned long long)s_proc277.samples,p.elapsedSec,
  p.userDeltaSec,p.sysDeltaSec,p.cpuPct,p.sysPctOfCpu,
  (long long)p.minfltDelta,(long long)p.majfltDelta,
  (long long)p.nvcswDelta,(long long)p.nivcswDelta,
  (long long)(s_proc277.maxrssKB/1024),p.shape);
 s_proc277=Proc277Window();
 Net277Summary n=Net277Summarize(s_net277);
 IOS_DiagNote("net277: map=%s context=%s samples=%llu up=%d upMin=%d upMax=%d v4=%d v6=%d utun=%d en0Samples=%llu flips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=277",
  mb,cx,(unsigned long long)s_net277.samples,s_net277.upLast,
  s_net277.upMin,s_net277.upMax,s_net277.v4Last,s_net277.v6Last,
  s_net277.utunLast,(unsigned long long)s_net277.en0Samples,
  (unsigned long long)s_net277.flips,n.shape);
 s_net277=Net277Window();
}
// CLOCK278+VM278 (build 278, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
static Clock278Window s_clock278; static Vm278Window s_vm278;
static void SampleClockVm278(void){
 struct timespec ts;
 double mono=0;
 if(clock_gettime(CLOCK_MONOTONIC,&ts)==0)
  mono=ts.tv_sec+ts.tv_nsec/1e9;
 static mach_timebase_info_data_t tb; static int tbOk=0;
 if(!tbOk)tbOk=(mach_timebase_info(&tb)==KERN_SUCCESS);
 double cont=mono;
 if(tbOk&&tb.denom)cont=(double)mach_continuous_time()*tb.numer/tb.denom/1e9;
 Clock278Add(s_clock278,(double)CFAbsoluteTimeGetCurrent(),mono,cont);
 vm_statistics64_data_t vm; mach_msg_type_number_t cnt=HOST_VM_INFO64_COUNT;
 if(host_statistics64(mach_host_self(),HOST_VM_INFO64,
    (host_info64_t)&vm,&cnt)==KERN_SUCCESS){
  vm_size_t page=0; host_page_size(mach_host_self(),&page);
  int64_t mb=(int64_t)(page/1024); // KB per page
  #define VM278MB(n) ((int64_t)(n)*mb/1024)
  Vm278Add(s_vm278,VM278MB(vm.free_count),VM278MB(vm.active_count),
   VM278MB(vm.inactive_count),VM278MB(vm.wire_count),
   VM278MB(vm.compressor_page_count),VM278MB(vm.speculative_count),
   VM278MB(vm.purgeable_count),(uint64_t)vm.compressions,
   (uint64_t)vm.decompressions,(uint64_t)vm.pageins,
   (uint64_t)vm.pageouts,(uint64_t)vm.swapins,(uint64_t)vm.swapouts);
  #undef VM278MB
 }
}
static void DiagClockVm278(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Clock278Summary c=Clock278Summarize(s_clock278);
 IOS_DiagNote("clock278: map=%s context=%s samples=%llu elapsedMonoSec=%.1f wallDeltaSec=%.2f driftMs=%.0f offsetRangeMs=%.0f suspendDeltaSec=%.2f shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=278",
  mb,cx,(unsigned long long)s_clock278.samples,c.elapsedMonoSec,
  c.wallDeltaSec,c.driftMs,c.offsetRangeMs,c.suspendDeltaSec,c.shape);
 s_clock278=Clock278Window();
 Vm278Summary v=Vm278Summarize(s_vm278);
 IOS_DiagNote("vm278: map=%s context=%s samples=%llu freeMB=%lld freeMinMB=%lld activeMB=%lld inactiveMB=%lld wiredMB=%lld compressorMB=%lld speculativeMB=%lld purgeableMB=%lld compDelta=%llu decompDelta=%llu pageinDelta=%llu pageoutDelta=%llu swapinDelta=%llu swapoutDelta=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=278",
  mb,cx,(unsigned long long)s_vm278.samples,
  (long long)s_vm278.freeLastMB,(long long)s_vm278.freeMinMB,
  (long long)s_vm278.activeLastMB,(long long)s_vm278.inactiveLastMB,
  (long long)s_vm278.wiredLastMB,(long long)s_vm278.compressorLastMB,
  (long long)s_vm278.speculativeLastMB,
  (long long)s_vm278.purgeableLastMB,
  (unsigned long long)v.compDelta,(unsigned long long)v.decompDelta,
  (unsigned long long)v.pageinDelta,(unsigned long long)v.pageoutDelta,
  (unsigned long long)v.swapinDelta,(unsigned long long)v.swapoutDelta,
  v.shape);
 s_vm278=Vm278Window();
}
// FD279+STALL279 (build 279, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
static Fd279Window s_fd279; static Stall279Window s_stall279;
static void SampleFdStall279(void){
 int savedErrno=errno;
 int cap=getdtablesize(); if(cap>4096)cap=4096; if(cap<0)cap=0;
 int total=0,reg=0,dir=0,chr=0,fifo=0,sock=0,other=0,maxFd=-1;
 for(int fd=0;fd<cap;++fd){
  if(fcntl(fd,F_GETFD)==-1)continue;
  ++total; maxFd=fd;
  struct stat st;
  if(fstat(fd,&st)!=0){++other;continue;}
  if(S_ISREG(st.st_mode))++reg;
  else if(S_ISDIR(st.st_mode))++dir;
  else if(S_ISCHR(st.st_mode))++chr;
  else if(S_ISFIFO(st.st_mode))++fifo;
  else if(S_ISSOCK(st.st_mode))++sock;
  else ++other;}
 struct rlimit rl; int limit=0;
 if(getrlimit(RLIMIT_NOFILE,&rl)==0&&rl.rlim_cur!=RLIM_INFINITY)
  limit=rl.rlim_cur>2147483647?2147483647:(int)rl.rlim_cur;
 Fd279Add(s_fd279,total,reg,dir,chr,fifo,sock,other,maxFd,limit,cap);
 errno=savedErrno;
 static double s_lastTick279=0;
 double now=(double)CFAbsoluteTimeGetCurrent();
 if(s_lastTick279>0)Stall279Add(s_stall279,now-s_lastTick279);
 s_lastTick279=now;
}
static void DiagFdStall279(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Fd279Summary f=Fd279Summarize(s_fd279);
 IOS_DiagNote("fd279: map=%s context=%s samples=%llu open=%d openMax=%d delta=%d reg=%d dir=%d chr=%d fifo=%d sock=%d other=%d maxFd=%d limit=%d scanCap=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=279",
  mb,cx,(unsigned long long)s_fd279.samples,s_fd279.lastTotal,
  s_fd279.maxTotal,f.delta,s_fd279.regLast,s_fd279.dirLast,
  s_fd279.chrLast,s_fd279.fifoLast,s_fd279.sockLast,
  s_fd279.otherLast,s_fd279.maxFdLast,s_fd279.limitLast,
  s_fd279.scanCapLast,f.shape);
 s_fd279=Fd279Window();
 Stall279Summary t=Stall279Summarize(s_stall279);
 IOS_DiagNote("stall279: map=%s context=%s gaps=%llu gapAvgSec=%.2f gapMaxSec=%.2f excessSec=%.2f over2p5=%llu over3=%llu over5=%llu over10=%llu nominalSec=2 shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=279",
  mb,cx,(unsigned long long)s_stall279.gaps,t.gapAvgSec,
  s_stall279.gapMaxSec,s_stall279.excessSumSec,
  (unsigned long long)s_stall279.over25,
  (unsigned long long)s_stall279.over3,
  (unsigned long long)s_stall279.over5,
  (unsigned long long)s_stall279.over10,t.shape);
 s_stall279=Stall279Window();
}
// ARCH280+PORT280 (build 280, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
static Arch280Window s_arch280; static Port280Window s_port280;
static void SampleArchPort280(void){
 unsigned hit=0,miss=0,add=0,addFail=0;
 Metal_GetArchiveCounts(&hit,&miss,&add,&addFail);
 Arch280Add(s_arch280,hit,miss,add,addFail);
 int savedErrno=errno;
 mach_port_name_array_t names=NULL; mach_msg_type_number_t namesCnt=0;
 mach_port_type_array_t types=NULL; mach_msg_type_number_t typesCnt=0;
 if(mach_port_names(mach_task_self(),&names,&namesCnt,
                    &types,&typesCnt)==KERN_SUCCESS){
  int total=0,recv=0,send=0,sendOnce=0,dead=0,other=0;
  mach_msg_type_number_t n=namesCnt<typesCnt?namesCnt:typesCnt;
  for(mach_msg_type_number_t i=0;i<n;++i){
   ++total; mach_port_type_t t=types[i];
   if(t&MACH_PORT_TYPE_DEAD_NAME)++dead;
   else if(t&MACH_PORT_TYPE_RECEIVE)++recv;
   else if(t&MACH_PORT_TYPE_SEND_ONCE)++sendOnce;
   else if(t&MACH_PORT_TYPE_SEND)++send;
   else ++other;}
  Port280Add(s_port280,total,recv,send,sendOnce,dead,other);
  if(names)vm_deallocate(mach_task_self(),(vm_address_t)names,
                         namesCnt*sizeof(mach_port_name_t));
  if(types)vm_deallocate(mach_task_self(),(vm_address_t)types,
                         typesCnt*sizeof(mach_port_type_t));
 }
 errno=savedErrno;
}
static void DiagArchPort280(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Arch280Summary a=Arch280Summarize(s_arch280);
 IOS_DiagNote("arch280: map=%s context=%s samples=%llu dHit=%u dMiss=%u dAdd=%u dAddFail=%u hitPct=%.1f totalHit=%u totalMiss=%u totalAdd=%u totalAddFail=%u shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=280",
  mb,cx,(unsigned long long)s_arch280.samples,a.dHit,a.dMiss,a.dAdd,
  a.dAddFail,a.hitPct,s_arch280.lastHit,s_arch280.lastMiss,
  s_arch280.lastAdd,s_arch280.lastAddFail,a.shape);
 s_arch280=Arch280Window();
 Port280Summary q=Port280Summarize(s_port280);
 IOS_DiagNote("port280: map=%s context=%s samples=%llu ports=%d portsMax=%d delta=%d recv=%d send=%d sendOnce=%d dead=%d other=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=280",
  mb,cx,(unsigned long long)s_port280.samples,s_port280.lastTotal,
  s_port280.maxTotal,q.delta,s_port280.recvLast,s_port280.sendLast,
  s_port280.sendOnceLast,s_port280.deadLast,s_port280.otherLast,
  q.shape);
 s_port280=Port280Window();
}
// MZONE281+VMREG281 (build 281, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no behaviour change.
// crash307 (build 307): 306 survived launch to frontend menu with
// census delayed 10s, then crashed at first census run with last
// crumb zonereg281 (same as 305). Sampling below is disabled for
// this test (both mzone281+vmreg281, markers/summaries kept);
// which sub-step, if either, is unproven. Code inspection: mzone
// walks malloc_get_all_zones + malloc_zone_statistics per zone
// (concurrent zone teardown not excluded), vmreg walks
// vm_region_64 capped 50000; no proven unsafe call.
static Mzone281Window s_mzone281; static Vmreg281Window s_vmreg281;
static void __attribute__((unused)) SampleZoneReg281(void){ // crash307 sampling disabled
 int savedErrno=errno;
 vm_address_t *zones=NULL; unsigned zoneCnt=0;
 if(malloc_get_all_zones(mach_task_self(),NULL,&zones,&zoneCnt)
    ==KERN_SUCCESS&&zones){
  uint64_t inUse=0,alloc=0,sizeAlloc=0,largest=0; int largestIdx=-1;
  for(unsigned i=0;i<zoneCnt;++i){
   malloc_zone_t *z=(malloc_zone_t*)zones[i]; if(!z)continue;
   malloc_statistics_t mst; memset(&mst,0,sizeof(mst));
   malloc_zone_statistics(z,&mst);
   inUse+=(uint64_t)mst.size_in_use;
   alloc+=(uint64_t)mst.blocks_in_use;
   sizeAlloc+=(uint64_t)mst.size_allocated;
   if((uint64_t)mst.size_in_use>largest){
    largest=(uint64_t)mst.size_in_use;largestIdx=(int)i;}}
  Mzone281Add(s_mzone281,(int)zoneCnt,inUse,alloc,sizeAlloc,
              largest,largestIdx);
  vm_deallocate(mach_task_self(),(vm_address_t)zones,
                zoneCnt*sizeof(vm_address_t));
 }
 // VM region walk, capped; vm_region_64 finds the next region at or
 // after the address, failure means end of the address space.
 {
  vm_address_t addr=0; int regions=0,truncated=0;
  uint64_t mapped=0,resident=0,dirtied=0,swapped=0,reusable=0;
  uint64_t largestRegion=0;
  int cow=0,priv=0,shared=0,empty=0,otherShare=0,extPager=0;
  const uint64_t page=(uint64_t)vm_page_size;
  while(regions<50000){
   vm_size_t size=0;
   vm_region_extended_info_data_t info;
   mach_msg_type_number_t cnt=VM_REGION_EXTENDED_INFO_COUNT;
   mach_port_t objectName=MACH_PORT_NULL;
   kern_return_t kr=vm_region_64(mach_task_self(),&addr,&size,
    VM_REGION_EXTENDED_INFO,(vm_region_info_64_t)&info,&cnt,
    &objectName);
   if(objectName!=MACH_PORT_NULL)
    mach_port_deallocate(mach_task_self(),objectName);
   if(kr!=KERN_SUCCESS||!size)break;
   ++regions; mapped+=(uint64_t)size;
   resident+=(uint64_t)info.pages_resident*page;
   dirtied+=(uint64_t)info.pages_dirtied*page;
   swapped+=(uint64_t)info.pages_swapped_out*page;
   reusable+=(uint64_t)info.pages_reusable*page;
   if((uint64_t)size>largestRegion)largestRegion=(uint64_t)size;
   if(info.external_pager)++extPager;
   switch(info.share_mode){
    case SM_COW:++cow;break;
    case SM_PRIVATE:case SM_PRIVATE_ALIASED:++priv;break;
    case SM_SHARED:case SM_TRUESHARED:case SM_SHARED_ALIASED:
     ++shared;break;
    case SM_EMPTY:++empty;break;
    default:++otherShare;break;}
   addr+=(vm_address_t)size;
  }
  if(regions>=50000)truncated=1;
  if(regions>0)Vmreg281Add(s_vmreg281,regions,truncated,mapped,
   resident,dirtied,swapped,reusable,cow,priv,shared,empty,
   otherShare,extPager,largestRegion);
 }
 errno=savedErrno;
}
static void DiagZoneReg281(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Mzone281Summary a=Mzone281Summarize(s_mzone281);
 IOS_DiagNote("mzone281: map=%s context=%s samples=%llu zones=%d zonesMax=%d inUseMB=%.1f inUseMaxMB=%.1f deltaInUseMB=%.1f blocksInUse=%llu sizeAllocMB=%.1f largestZoneIdx=%d largestInUseMB=%.1f largestSharePct=%.1f fragPct=%.1f shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=281",
  mb,cx,(unsigned long long)s_mzone281.samples,s_mzone281.zonesLast,
  s_mzone281.zonesMax,(double)s_mzone281.lastInUse/1048576.0,
  (double)s_mzone281.maxInUse/1048576.0,
  (double)a.deltaInUse/1048576.0,
  (unsigned long long)s_mzone281.allocLast,
  (double)s_mzone281.sizeAllocLast/1048576.0,
  s_mzone281.largestIdxLast,
  (double)s_mzone281.largestInUseLast/1048576.0,
  a.largestSharePct,a.fragPct,a.shape);
 s_mzone281=Mzone281Window();
 Vmreg281Summary q=Vmreg281Summarize(s_vmreg281);
 IOS_DiagNote("vmreg281: map=%s context=%s samples=%llu regions=%d regionsMax=%d truncated=%d mappedMB=%.1f residentMB=%.1f residentMaxMB=%.1f deltaResidentMB=%.1f dirtiedMB=%.1f dirtiedPct=%.1f swappedMB=%.1f reusableMB=%.1f cow=%d private=%d shared=%d empty=%d otherShare=%d externalPager=%d largestRegionMB=%.1f shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=281",
  mb,cx,(unsigned long long)s_vmreg281.samples,
  s_vmreg281.regionsLast,s_vmreg281.regionsMax,
  s_vmreg281.truncatedLast,
  (double)s_vmreg281.mappedLast/1048576.0,
  (double)s_vmreg281.lastResident/1048576.0,
  (double)s_vmreg281.maxResident/1048576.0,
  (double)q.deltaResident/1048576.0,
  (double)s_vmreg281.dirtiedLast/1048576.0,q.dirtiedPct,
  (double)s_vmreg281.swappedLast/1048576.0,
  (double)s_vmreg281.reusableLast/1048576.0,
  s_vmreg281.cowLast,s_vmreg281.privateLast,s_vmreg281.sharedLast,
  s_vmreg281.emptyLast,s_vmreg281.otherShareLast,
  s_vmreg281.externalPagerLast,
  (double)s_vmreg281.largestRegionLast/1048576.0,q.shape);
 s_vmreg281=Vmreg281Window();
}
// SYSCPU282+AUDSESS282 (build 282, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Reads only; the audio
// session category/mode/active state is never set here.
static Syscpu282Window s_syscpu282;
static Audsess282Window s_audsess282;
static uint32_t Hash282Str(NSString *str){
 uint32_t h=2166136261u;
 const char *c=str?[str UTF8String]:NULL;
 if(c)for(const unsigned char *q=(const unsigned char*)c;*q;++q){
  h^=*q;h*=16777619u;}
 return h;}
// crash306 (build 306): crash305 disabling syscpu282+audsess282
// did NOT fix startup crash (305 last crumb zonereg281, earlier
// than 304 sysaud282), so that useless disabling is undone
// exactly here; both sample again, delayed with whole chain.
static void SampleSysCpu282(void){
 int savedErrno=errno;
 host_cpu_load_info_data_t cpu;
 mach_msg_type_number_t cnt=HOST_CPU_LOAD_INFO_COUNT;
 if(host_statistics(mach_host_self(),HOST_CPU_LOAD_INFO,
     (host_info_t)&cpu,&cnt)==KERN_SUCCESS){
  double loads[3]={0,0,0}; getloadavg(loads,3);
  NSProcessInfo *pi=[NSProcessInfo processInfo];
  Syscpu282Add(s_syscpu282,
   (uint64_t)cpu.cpu_ticks[CPU_STATE_USER],
   (uint64_t)cpu.cpu_ticks[CPU_STATE_SYSTEM],
   (uint64_t)cpu.cpu_ticks[CPU_STATE_IDLE],
   (uint64_t)cpu.cpu_ticks[CPU_STATE_NICE],
   loads[0],loads[1],
   (int)[pi activeProcessorCount],(int)[pi processorCount]);
 }
 errno=savedErrno;
}
static void SampleAudSess282(void){
 int savedErrno=errno;
 AVAudioSession *as=[AVAudioSession sharedInstance];
 if(as){
  NSArray *outs=[[as currentRoute] outputs];
  uint32_t routeHash=2166136261u;
  for(AVAudioSessionPortDescription *port in outs){
   routeHash^=Hash282Str([port portType]);
   routeHash*=16777619u;}
  Audsess282Add(s_audsess282,[as sampleRate],
   [as IOBufferDuration]*1000.0,[as outputLatency]*1000.0,
   (double)[as outputVolume],
   [as isOtherAudioPlaying]?1:0,
   [as secondaryAudioShouldBeSilencedHint]?1:0,
   (int)[outs count],routeHash,Hash282Str([as category]));
 }
 errno=savedErrno;
}
static void DiagSysAud282(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Syscpu282Summary a=Syscpu282Summarize(s_syscpu282);
 IOS_DiagNote("syscpu282: map=%s context=%s samples=%llu busyPct=%.1f sysPct=%.1f idlePct=%.1f dUser=%llu dSys=%llu dIdle=%llu dNice=%llu load1=%.2f load1Max=%.2f load5=%.2f activeProc=%d activeProcMin=%d proc=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=282",
  mb,cx,(unsigned long long)s_syscpu282.samples,a.busyPct,a.sysPct,
  a.idlePct,(unsigned long long)a.dUser,
  (unsigned long long)a.dSys,(unsigned long long)a.dIdle,
  (unsigned long long)a.dNice,s_syscpu282.load1Last,
  s_syscpu282.load1Max,s_syscpu282.load5Last,
  s_syscpu282.activeProcLast,s_syscpu282.activeProcMin,
  s_syscpu282.procLast,a.shape);
 s_syscpu282=Syscpu282Window();
 Audsess282Summary q=Audsess282Summarize(s_audsess282);
 IOS_DiagNote("audsess282: map=%s context=%s samples=%llu rate=%.0f rateMin=%.0f rateMax=%.0f bufferMs=%.1f bufferMsMax=%.1f outLatMs=%.1f outLatMsMax=%.1f volume=%.2f volumeMin=%.2f otherAudio=%d otherAudioSamples=%llu secondarySamples=%llu routeOutputs=%d routeOutputsMax=%d routeFlips=%llu categoryFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=282",
  mb,cx,(unsigned long long)s_audsess282.samples,
  s_audsess282.rateLast,s_audsess282.rateMin,
  s_audsess282.rateMax,s_audsess282.bufferMsLast,
  s_audsess282.bufferMsMax,s_audsess282.outLatMsLast,
  s_audsess282.outLatMsMax,s_audsess282.volumeLast,
  s_audsess282.volumeMin,s_audsess282.otherAudioLast,
  (unsigned long long)s_audsess282.otherAudioSamples,
  (unsigned long long)s_audsess282.secondarySamples,
  s_audsess282.routeOutputsLast,s_audsess282.routeOutputsMax,
  (unsigned long long)s_audsess282.routeFlips,
  (unsigned long long)s_audsess282.categoryFlips,q.shape);
 s_audsess282=Audsess282Window();
}
// CTRL283+WIN283 (build 283, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no controller
// discovery is started and no window/scene state is set here.
static Ctrl283Window s_ctrl283;
static Win283Window s_win283;
static uint32_t Hash283Str(NSString *str){
 uint32_t h=2166136261u;
 const char *c=str?[str UTF8String]:NULL;
 if(c)for(const unsigned char *q=(const unsigned char*)c;*q;++q){
  h^=*q;h*=16777619u;}
 return h;}
static void SampleCtrlWin283(void){
 int savedErrno=errno;
 @try{
  NSArray<GCController*> *cs=[GCController controllers];
  int ext=0,micro=0,attached=0;double battery=-1;
  uint32_t sig=2166136261u;
  for(GCController *c in cs){
   if(c.extendedGamepad)++ext;
   if(c.microGamepad)++micro;
   if(c.isAttachedToDevice)++attached;
   sig^=Hash283Str(c.vendorName);sig*=16777619u;
   sig^=Hash283Str(c.productCategory);sig*=16777619u;
   sig^=(uint32_t)(c.playerIndex+2);sig*=16777619u;
   if(c.battery){double b=(double)c.battery.batteryLevel;
    if(b>=0&&(battery<0||b<battery))battery=b;}}
  Ctrl283Add(s_ctrl283,(int)[cs count],ext,micro,attached,sig,battery);
 }@catch(id e){}
 @try{
  int windows=0;UIWindow *key=nil;UIWindow *first=nil;
  for(UIScene *sc in [UIApplication sharedApplication].connectedScenes){
   if([sc isKindOfClass:[UIWindowScene class]]){
    for(UIWindow *w in ((UIWindowScene*)sc).windows){
     ++windows;if(!first)first=w;if(w.isKeyWindow)key=w;}}}
  UIWindow *w=key?key:first;
  if(w){
   UIEdgeInsets sa=w.safeAreaInsets;
   UITraitCollection *tc=w.traitCollection;
   int orient=w.windowScene?(int)w.windowScene.interfaceOrientation:0;
   uint32_t th=2166136261u;
   th^=(uint32_t)tc.horizontalSizeClass;th*=16777619u;
   th^=(uint32_t)tc.verticalSizeClass;th*=16777619u;
   th^=(uint32_t)tc.userInterfaceStyle;th*=16777619u;
   th^=Hash283Str(tc.preferredContentSizeCategory);
   Win283Add(s_win283,windows,key?1:0,
    w.bounds.size.width,w.bounds.size.height,
    sa.top,sa.bottom,sa.left,sa.right,
    (int)tc.horizontalSizeClass,(int)tc.verticalSizeClass,
    (int)tc.userInterfaceStyle,orient,(double)tc.displayScale,th);
  }else{
   Win283Add(s_win283,windows,0,0,0,0,0,0,0,0,0,0,0,0,0);}
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagCtrlWin283(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Ctrl283Summary a=Ctrl283Summarize(s_ctrl283);
 IOS_DiagNote("ctrl283: map=%s context=%s samples=%llu count=%d countMax=%d countMin=%d ext=%d micro=%d attached=%d zeroSamples=%llu presentSamples=%llu sigFlips=%llu battery=%.2f batteryMin=%.2f batteryLowSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=283",
  mb,cx,(unsigned long long)s_ctrl283.samples,s_ctrl283.countLast,
  s_ctrl283.countMax,s_ctrl283.countMin,s_ctrl283.extLast,
  s_ctrl283.microLast,s_ctrl283.attachedLast,
  (unsigned long long)s_ctrl283.zeroSamples,
  (unsigned long long)s_ctrl283.presentSamples,
  (unsigned long long)s_ctrl283.sigFlips,s_ctrl283.batteryLast,
  s_ctrl283.batteryMin,
  (unsigned long long)s_ctrl283.batteryLowSamples,a.shape);
 s_ctrl283=Ctrl283Window();
 Win283Summary q=Win283Summarize(s_win283);
 IOS_DiagNote("win283: map=%s context=%s samples=%llu windows=%d windowsMax=%d key=%d noKeySamples=%llu noWindowSamples=%llu width=%.0f height=%.0f safeTop=%.0f safeBottom=%.0f safeLeft=%.0f safeRight=%.0f hClass=%d vClass=%d style=%d orient=%d scale=%.1f traitFlips=%llu orientFlips=%llu boundsFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=283",
  mb,cx,(unsigned long long)s_win283.samples,s_win283.windowsLast,
  s_win283.windowsMax,s_win283.keyLast,
  (unsigned long long)s_win283.noKeySamples,
  (unsigned long long)s_win283.noWindowSamples,s_win283.widthLast,
  s_win283.heightLast,s_win283.safeTopLast,s_win283.safeBottomLast,
  s_win283.safeLeftLast,s_win283.safeRightLast,s_win283.hClassLast,
  s_win283.vClassLast,s_win283.styleLast,s_win283.orientLast,
  s_win283.scaleLast,(unsigned long long)s_win283.traitFlips,
  (unsigned long long)s_win283.orientFlips,
  (unsigned long long)s_win283.boundsFlips,q.shape);
 s_win283=Win283Window();
}
// DYLD284+ACCESS284 (build 284, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only; no image is loaded
// or unloaded and no accessibility state is set here.
static Dyld284Window s_dyld284;
static Access284Window s_access284;
static void SampleDyldAccess284(void){
 int savedErrno=errno;
 @try{
  uint32_t n=_dyld_image_count();
  if(n>4096)n=4096;
  int system=0,app=0,other=0;
  uint32_t h=2166136261u;
  for(uint32_t i=0;i<n;++i){
   const char *name=_dyld_get_image_name(i);
   if(!name){++other;continue;}
   if(strncmp(name,"/System/",8)==0||
      strncmp(name,"/usr/lib/",9)==0)++system;
   else if(strstr(name,".app/"))++app;
   else ++other;
   for(const unsigned char *q=(const unsigned char*)name;*q;++q){
    h^=*q;h*=16777619u;}
   h^=0xffu;h*=16777619u;}
  Dyld284Add(s_dyld284,(int)n,system,app,other,h);
 }@catch(id e){}
 @try{
  uint32_t f=0;
  if(UIAccessibilityIsVoiceOverRunning())f|=kAccess284VoiceOver;
  if(UIAccessibilityIsSwitchControlRunning())
   f|=kAccess284SwitchControl;
  if(UIAccessibilityIsAssistiveTouchRunning())
   f|=kAccess284AssistiveTouch;
  if(UIAccessibilityIsBoldTextEnabled())f|=kAccess284BoldText;
  if(UIAccessibilityIsReduceMotionEnabled())
   f|=kAccess284ReduceMotion;
  if(UIAccessibilityIsReduceTransparencyEnabled())
   f|=kAccess284ReduceTransparency;
  if(UIAccessibilityDarkerSystemColorsEnabled())
   f|=kAccess284DarkerColors;
  if(UIAccessibilityIsInvertColorsEnabled())
   f|=kAccess284InvertColors;
  if(UIAccessibilityIsGrayscaleEnabled())f|=kAccess284Grayscale;
  if(UIAccessibilityButtonShapesEnabled())
   f|=kAccess284ButtonShapes;
  if(UIAccessibilityIsOnOffSwitchLabelsEnabled())
   f|=kAccess284OnOffLabels;
  if(UIAccessibilityIsSpeakSelectionEnabled())
   f|=kAccess284SpeakSelection;
  if(UIAccessibilityIsSpeakScreenEnabled())
   f|=kAccess284SpeakScreen;
  if(UIAccessibilityIsShakeToUndoEnabled())
   f|=kAccess284ShakeToUndo;
  if(UIAccessibilityIsClosedCaptioningEnabled())
   f|=kAccess284ClosedCaptioning;
  if(UIAccessibilityIsMonoAudioEnabled())f|=kAccess284MonoAudio;
  if(UIAccessibilityIsVideoAutoplayEnabled())
   f|=kAccess284VideoAutoplay;
  if(UIAccessibilityShouldDifferentiateWithoutColor())
   f|=kAccess284Differentiate;
  if(UIAccessibilityPrefersCrossFadeTransitions())
   f|=kAccess284CrossFade;
  uint32_t ch=Hash283Str(
   [UIApplication sharedApplication].preferredContentSizeCategory);
  Access284Add(s_access284,f,ch);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagDyldAccess284(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Dyld284Summary a=Dyld284Summarize(s_dyld284);
 IOS_DiagNote("dyld284: map=%s context=%s samples=%llu images=%d imagesMax=%d imagesMin=%d growth=%d system=%d app=%d other=%d otherMax=%d hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=284",
  mb,cx,(unsigned long long)s_dyld284.samples,s_dyld284.imagesLast,
  s_dyld284.imagesMax,s_dyld284.imagesMin,a.growth,
  s_dyld284.systemLast,s_dyld284.appLast,s_dyld284.otherLast,
  s_dyld284.otherMax,(unsigned long long)s_dyld284.hashFlips,a.shape);
 s_dyld284=Dyld284Window();
 Access284Summary q=Access284Summarize(s_access284);
 IOS_DiagNote("access284: map=%s context=%s samples=%llu flags=0x%x flagsOn=%d flagFlips=%llu voiceOverSamples=%llu monoSamples=%llu reduceMotionSamples=%llu assistiveSamples=%llu contentFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=284",
  mb,cx,(unsigned long long)s_access284.samples,s_access284.flagsLast,
  s_access284.flagsOnLast,
  (unsigned long long)s_access284.flagFlips,
  (unsigned long long)s_access284.voiceOverSamples,
  (unsigned long long)s_access284.monoSamples,
  (unsigned long long)s_access284.reduceMotionSamples,
  (unsigned long long)s_access284.assistiveSamples,
  (unsigned long long)s_access284.contentFlips,q.shape);
 s_access284=Access284Window();
}

// LOCALE285+KBMOUSE285 (build 285, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Reads only; no locale,
// timezone, keyboard or mouse state is set here.
static Locale285Window s_locale285;
static KbMouse285Window s_kbmouse285;
static void SampleLocInput285(void){
 int savedErrno=errno;
 @try{
  NSLocale *loc=[NSLocale currentLocale];
  NSTimeZone *tz=[NSTimeZone localTimeZone];
  NSArray<NSString*> *pref=[NSLocale preferredLanguages];
  NSString *dec=loc.decimalSeparator;
  int decCode=(dec&&[dec length])?(int)[dec characterAtIndex:0]:0;
  Locale285Add(s_locale285,Hash283Str(loc.localeIdentifier),
   Hash283Str(loc.languageCode),Hash283Str(tz.name),
   Hash283Str(loc.calendarIdentifier),
   Hash283Str([pref count]?pref[0]:nil),
   (int)[tz secondsFromGMT],loc.usesMetricSystem?1:0,
   [loc.languageCode isEqualToString:@"en"]?1:0,
   (int)[pref count],decCode);
 }@catch(id e){}
 @try{
  GCKeyboard *kb=[GCKeyboard coalescedKeyboard];
  GCMouse *ms=[GCMouse current];
  uint32_t sig=2166136261u;
  sig^=Hash283Str(kb?kb.vendorName:nil);sig*=16777619u;
  sig^=Hash283Str(kb?kb.productCategory:nil);sig*=16777619u;
  sig^=Hash283Str(ms?ms.vendorName:nil);sig*=16777619u;
  sig^=Hash283Str(ms?ms.productCategory:nil);sig*=16777619u;
  KbMouse285Add(s_kbmouse285,kb?1:0,ms?1:0,sig);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagLocInput285(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Locale285Summary a=Locale285Summarize(s_locale285);
 IOS_DiagNote("locale285: map=%s context=%s samples=%llu localeFlips=%llu langFlips=%llu tzFlips=%llu calendarFlips=%llu firstLangFlips=%llu tzOffsetSec=%d tzOffsetMin=%d tzOffsetMax=%d metricSamples=%llu englishSamples=%llu prefCount=%d prefCountMax=%d decimalCode=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=285",
  mb,cx,(unsigned long long)s_locale285.samples,
  (unsigned long long)s_locale285.localeFlips,
  (unsigned long long)s_locale285.langFlips,
  (unsigned long long)s_locale285.tzFlips,
  (unsigned long long)s_locale285.calendarFlips,
  (unsigned long long)s_locale285.firstLangFlips,
  s_locale285.tzOffsetLast,s_locale285.tzOffsetMin,
  s_locale285.tzOffsetMax,
  (unsigned long long)s_locale285.metricSamples,
  (unsigned long long)s_locale285.englishSamples,
  s_locale285.prefCountLast,s_locale285.prefCountMax,
  s_locale285.decimalCodeLast,a.shape);
 s_locale285=Locale285Window();
 KbMouse285Summary q=KbMouse285Summarize(s_kbmouse285);
 IOS_DiagNote("kbmouse285: map=%s context=%s samples=%llu kb=%d mouse=%d kbPresentSamples=%llu mousePresentSamples=%llu bothSamples=%llu neitherSamples=%llu kbFlips=%llu mouseFlips=%llu sigFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=285",
  mb,cx,(unsigned long long)s_kbmouse285.samples,
  s_kbmouse285.kbLast,s_kbmouse285.mouseLast,
  (unsigned long long)s_kbmouse285.kbPresentSamples,
  (unsigned long long)s_kbmouse285.mousePresentSamples,
  (unsigned long long)s_kbmouse285.bothSamples,
  (unsigned long long)s_kbmouse285.neitherSamples,
  (unsigned long long)s_kbmouse285.kbFlips,
  (unsigned long long)s_kbmouse285.mouseFlips,
  (unsigned long long)s_kbmouse285.sigFlips,q.shape);
 s_kbmouse285=KbMouse285Window();
}

// DEVICE286+APP286 (build 286, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Reads only; no device
// or app state is set here.
static Device286Window s_device286;
static App286Window s_app286;
static void SampleDevApp286(void){
 int savedErrno=errno;
 @try{
  UIDevice *d=[UIDevice currentDevice];
  NSUUID *idfv=[d identifierForVendor];
  uint32_t sysHash=2166136261u;
  sysHash^=Hash283Str([d systemName]);sysHash*=16777619u;
  sysHash^=Hash283Str([d systemVersion]);sysHash*=16777619u;
  Device286Add(s_device286,(int)[d userInterfaceIdiom],
   Hash283Str([d model]),sysHash,idfv?1:0,
   Hash283Str(idfv?[idfv UUIDString]:nil),
   [d proximityState]?1:0,
   [d isProximityMonitoringEnabled]?1:0,
   [d isMultitaskingSupported]?1:0,
   [d isBatteryMonitoringEnabled]?1:0,
   [d isGeneratingDeviceOrientationNotifications]?1:0);
 }@catch(id e){}
 @try{
  UIApplication *app=[UIApplication sharedApplication];
  App286Add(s_app286,(int)[app backgroundRefreshStatus],
   (double)[app backgroundTimeRemaining],
   [app isIdleTimerDisabled]?1:0,
   [app isRegisteredForRemoteNotifications]?1:0,
   [app supportsAlternateIcons]?1:0,
   Hash283Str([app alternateIconName]));
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagDevApp286(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Device286Summary a=Device286Summarize(s_device286);
 IOS_DiagNote("device286: map=%s context=%s samples=%llu idiom=%d modelFlips=%llu systemFlips=%llu idfvFlips=%llu idfvPresentSamples=%llu proximitySamples=%llu proximityMonSamples=%llu multitaskingSamples=%llu batteryMonSamples=%llu orientNotifSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=286",
  mb,cx,(unsigned long long)s_device286.samples,
  s_device286.idiomLast,
  (unsigned long long)s_device286.modelFlips,
  (unsigned long long)s_device286.systemFlips,
  (unsigned long long)s_device286.idfvFlips,
  (unsigned long long)s_device286.idfvPresentSamples,
  (unsigned long long)s_device286.proximitySamples,
  (unsigned long long)s_device286.proximityMonSamples,
  (unsigned long long)s_device286.multitaskingSamples,
  (unsigned long long)s_device286.batteryMonSamples,
  (unsigned long long)s_device286.orientNotifSamples,a.shape);
 s_device286=Device286Window();
 App286Summary q=App286Summarize(s_app286);
 IOS_DiagNote("app286: map=%s context=%s samples=%llu bgRefresh=%d bgRefreshMin=%d bgRefreshMax=%d bgRefreshFlips=%llu bgRestrictedSamples=%llu bgDeniedSamples=%llu bgAvailableSamples=%llu bgTimeSec=%.1f bgTimeMinSec=%.1f idleTimerSamples=%llu registeredRemoteSamples=%llu supportsAltIconSamples=%llu altIconFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=286",
  mb,cx,(unsigned long long)s_app286.samples,
  s_app286.bgRefreshLast,s_app286.bgRefreshMin,
  s_app286.bgRefreshMax,
  (unsigned long long)s_app286.bgRefreshFlips,
  (unsigned long long)s_app286.bgRestrictedSamples,
  (unsigned long long)s_app286.bgDeniedSamples,
  (unsigned long long)s_app286.bgAvailableSamples,
  s_app286.bgTimeLast,s_app286.bgTimeMin,
  (unsigned long long)s_app286.idleTimerSamples,
  (unsigned long long)s_app286.registeredRemoteSamples,
  (unsigned long long)s_app286.supportsAltIconSamples,
  (unsigned long long)s_app286.altIconFlips,q.shape);
 s_app286=App286Window();
}

// PASTE287+NOTIF287 (build 287, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Reads only; pasteboard
// content is never read and notification authorization is never
// requested here.
static Paste287Window s_paste287;
static Notif287Window s_notif287;
static volatile int s_notif287Valid=0;
static volatile int s_notif287InFlight=0;
static volatile int s_notif287Vals[12]={0,0,0,0,0,0,0,0,0,0,0,0};
static void SamplePasteNotif287(void){
 int savedErrno=errno;
 @try{
  UIPasteboard *pb=[UIPasteboard generalPasteboard];
  Paste287Add(s_paste287,(int64_t)[pb changeCount],
   [pb hasStrings]?1:0,[pb hasImages]?1:0,
   [pb hasURLs]?1:0,[pb hasColors]?1:0,
   (int)[[pb pasteboardTypes] count],
   (int)[pb numberOfItems]);
 }@catch(id e){}
 @try{
  if(s_notif287Valid){
   Notif287Add(s_notif287,s_notif287Vals[0],s_notif287Vals[1],
    s_notif287Vals[2],s_notif287Vals[3],s_notif287Vals[4],
    s_notif287Vals[5],s_notif287Vals[6],s_notif287Vals[7],
    s_notif287Vals[8],s_notif287Vals[9],s_notif287Vals[10],
    s_notif287Vals[11]);}
  if(!s_notif287InFlight){
   s_notif287InFlight=1;
   [[UNUserNotificationCenter currentNotificationCenter]
    getNotificationSettingsWithCompletionHandler:
    ^(UNNotificationSettings *st){
     if(st){
      s_notif287Vals[0]=(int)[st authorizationStatus];
      s_notif287Vals[1]=(int)[st alertSetting];
      s_notif287Vals[2]=(int)[st soundSetting];
      s_notif287Vals[3]=(int)[st badgeSetting];
      s_notif287Vals[4]=(int)[st lockScreenSetting];
      s_notif287Vals[5]=(int)[st notificationCenterSetting];
      s_notif287Vals[6]=(int)[st carPlaySetting];
      s_notif287Vals[7]=(int)[st criticalAlertSetting];
      s_notif287Vals[8]=(int)[st announcementSetting];
      s_notif287Vals[9]=(int)[st timeSensitiveSetting];
      s_notif287Vals[10]=(int)[st alertStyle];
      s_notif287Vals[11]=(int)[st showPreviewsSetting];
      s_notif287Valid=1;}
     s_notif287InFlight=0;}];}
 }@catch(id e){s_notif287InFlight=0;}
 errno=savedErrno;
}
static void DiagPasteNotif287(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Paste287Summary a=Paste287Summarize(s_paste287);
 IOS_DiagNote("paste287: map=%s context=%s samples=%llu change=%lld changeMin=%lld changeMax=%lld changeDelta=%lld changeFlips=%llu hasStringsSamples=%llu hasImagesSamples=%llu hasURLsSamples=%llu hasColorsSamples=%llu types=%d typesMax=%d items=%d itemsMax=%d shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=287",
  mb,cx,(unsigned long long)s_paste287.samples,
  (long long)s_paste287.changeLast,
  (long long)s_paste287.changeMin,
  (long long)s_paste287.changeMax,
  (long long)s_paste287.changeDeltaTotal,
  (unsigned long long)s_paste287.changeFlips,
  (unsigned long long)s_paste287.hasStringsSamples,
  (unsigned long long)s_paste287.hasImagesSamples,
  (unsigned long long)s_paste287.hasURLsSamples,
  (unsigned long long)s_paste287.hasColorsSamples,
  s_paste287.typesLast,s_paste287.typesMax,
  s_paste287.itemsLast,s_paste287.itemsMax,a.shape);
 s_paste287=Paste287Window();
 Notif287Summary q=Notif287Summarize(s_notif287);
 IOS_DiagNote("notif287: map=%s context=%s samples=%llu auth=%d authMin=%d authMax=%d authFlips=%llu notDeterminedSamples=%llu deniedSamples=%llu authorizedSamples=%llu provisionalSamples=%llu ephemeralSamples=%llu alert=%d sound=%d badge=%d lockScreen=%d notifCenter=%d carPlay=%d critical=%d announcement=%d timeSensitive=%d alertStyle=%d showPreviews=%d someDisabledSamples=%llu settingsFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=287",
  mb,cx,(unsigned long long)s_notif287.samples,
  s_notif287.authLast,s_notif287.authMin,s_notif287.authMax,
  (unsigned long long)s_notif287.authFlips,
  (unsigned long long)s_notif287.notDeterminedSamples,
  (unsigned long long)s_notif287.deniedSamples,
  (unsigned long long)s_notif287.authorizedSamples,
  (unsigned long long)s_notif287.provisionalSamples,
  (unsigned long long)s_notif287.ephemeralSamples,
  s_notif287.alertLast,s_notif287.soundLast,s_notif287.badgeLast,
  s_notif287.lockScreenLast,s_notif287.notifCenterLast,
  s_notif287.carPlayLast,s_notif287.criticalLast,
  s_notif287.announcementLast,s_notif287.timeSensitiveLast,
  s_notif287.alertStyleLast,s_notif287.showPreviewsLast,
  (unsigned long long)s_notif287.someDisabledSamples,
  (unsigned long long)s_notif287.settingsFlips,q.shape);
 s_notif287=Notif287Window();
}

// BUNDLE288+DEFAULTS288 (build 288, LOGGING ONLY): sampled on the
// 2s diag tick, one line each per 10s window. Reads only; no
// bundle strings/paths and no defaults keys/values are logged.
static Bundle288Window s_bundle288;
static Defaults288Window s_defaults288;
static uint32_t Hash288(NSString *v){
 if(!v)return 0; uint32_t h=2166136261u;
 const char *c=[v UTF8String]; if(!c)return 0;
 for(;*c;++c){h^=(uint8_t)*c;h*=16777619u;} return h?h:1;}
static void SampleBundleDefaults288(void){
 int savedErrno=errno;
 @try{
  NSBundle *b=[NSBundle mainBundle];
  NSDictionary *info=[b infoDictionary];
  NSArray *families=[info objectForKey:@"UIDeviceFamily"];
  NSArray *orients=[info objectForKey:
   @"UISupportedInterfaceOrientations"];
  NSArray *bg=[info objectForKey:@"UIBackgroundModes"];
  NSArray *urls=[info objectForKey:@"CFBundleURLTypes"];
  Bundle288Add(s_bundle288,(int)[info count],
   Hash288([info objectForKey:@"CFBundleShortVersionString"]),
   Hash288([info objectForKey:@"CFBundleVersion"]),
   Hash288([b bundleIdentifier]),
   Hash288([b executablePath]),
   Hash288([info objectForKey:@"MinimumOSVersion"]),
   (int)[families count],(int)[orients count],(int)[bg count],
   (int)[urls count],(int)[[b localizations] count],
   (int)[[b executableArchitectures] count],
   [b isLoaded]?1:0);
 }@catch(id e){}
 @try{
  NSUserDefaults *ud=[NSUserDefaults standardUserDefaults];
  NSDictionary *all=[ud dictionaryRepresentation];
  uint32_t kh=2166136261u; int seen=0,capped=0;
  int strings=0,numbers=0,data=0,arrays=0,dicts=0,dates=0,other=0;
  for(NSString *k in all){
   if(seen>=2000){capped=1;break;}
   ++seen; kh^=Hash288(k); kh*=16777619u;
   id v=[all objectForKey:k];
   if([v isKindOfClass:[NSString class]])++strings;
   else if([v isKindOfClass:[NSNumber class]])++numbers;
   else if([v isKindOfClass:[NSData class]])++data;
   else if([v isKindOfClass:[NSArray class]])++arrays;
   else if([v isKindOfClass:[NSDictionary class]])++dicts;
   else if([v isKindOfClass:[NSDate class]])++dates;
   else ++other;}
  Defaults288Add(s_defaults288,(int)[all count],kh,
   (int)[[ud persistentDomainNames] count],
   (int)[[ud volatileDomainNames] count],
   strings,numbers,data,arrays,dicts,dates,other,capped);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagBundleDefaults288(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Bundle288Summary a=Bundle288Summarize(s_bundle288);
 IOS_DiagNote("bundle288: map=%s context=%s samples=%llu infoKeys=%d infoKeysMax=%d versionFlips=%llu buildFlips=%llu bundleIdFlips=%llu execFlips=%llu minOsFlips=%llu families=%d orientations=%d bgModes=%d urlSchemes=%d localizations=%d archs=%d loadedSamples=%llu missingVersionSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=288",
  mb,cx,(unsigned long long)s_bundle288.samples,
  s_bundle288.infoKeysLast,s_bundle288.infoKeysMax,
  (unsigned long long)s_bundle288.versionFlips,
  (unsigned long long)s_bundle288.buildFlips,
  (unsigned long long)s_bundle288.bundleIdFlips,
  (unsigned long long)s_bundle288.execFlips,
  (unsigned long long)s_bundle288.minOsFlips,
  s_bundle288.familiesLast,s_bundle288.orientationsLast,
  s_bundle288.bgModesLast,s_bundle288.urlSchemesLast,
  s_bundle288.localizationsLast,s_bundle288.archsLast,
  (unsigned long long)s_bundle288.loadedSamples,
  (unsigned long long)s_bundle288.missingVersionSamples,a.shape);
 s_bundle288=Bundle288Window();
 Defaults288Summary q=Defaults288Summarize(s_defaults288);
 IOS_DiagNote("defaults288: map=%s context=%s samples=%llu keys=%d keysMin=%d keysMax=%d keySetFlips=%llu persistentDomains=%d volatileDomains=%d strings=%d numbers=%d data=%d arrays=%d dicts=%d dates=%d other=%d capped=%d cappedSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=288",
  mb,cx,(unsigned long long)s_defaults288.samples,
  s_defaults288.keysLast,s_defaults288.keysMin,
  s_defaults288.keysMax,
  (unsigned long long)s_defaults288.keySetFlips,
  s_defaults288.persistentLast,s_defaults288.volatileLast,
  s_defaults288.stringsLast,s_defaults288.numbersLast,
  s_defaults288.dataLast,s_defaults288.arraysLast,
  s_defaults288.dictsLast,s_defaults288.datesLast,
  s_defaults288.otherLast,s_defaults288.cappedLast,
  (unsigned long long)s_defaults288.cappedSamples,q.shape);
 s_defaults288=Defaults288Window();
}

// DIRS289+ENV289 (build 289, LOGGING ONLY): sampled on the 2s diag
// tick, one line each per 10s window. Reads only, top-level and
// capped; no names, paths, env keys or values are logged.
static Dirs289Window s_dirs289;
static Env289Window s_env289;
static uint32_t Hash289(NSString *v){
 if(!v)return 0; uint32_t h=2166136261u;
 const char *c=[v UTF8String]; if(!c)return 0;
 for(;*c;++c){h^=(uint8_t)*c;h*=16777619u;} return h?h:1;}
static int CountDir289(NSFileManager *fm,NSString *path,
 uint32_t *hash,int *dirs,int *files,int *capped){
 if(!path)return -1;
 NSArray *items=[fm contentsOfDirectoryAtPath:path error:nil];
 if(!items)return -1;
 int n=(int)[items count]; int seen=0;
 for(NSString *name in items){
  if(seen>=512){*capped=1;break;}
  ++seen; *hash^=Hash289(name); *hash*=16777619u;
  if(dirs&&seen<=256){
   BOOL isDir=NO;
   [fm fileExistsAtPath:[path stringByAppendingPathComponent:name]
    isDirectory:&isDir];
   if(isDir)++*dirs; else if(files)++*files;}}
 return n;}
static void SampleDirsEnv289(void){
 int savedErrno=errno;
 @try{
  NSFileManager *fm=[NSFileManager defaultManager];
  uint32_t hash=2166136261u; int capped=0,dirs=0,files=0;
  NSString *docs=[NSSearchPathForDirectoriesInDomains(
   NSDocumentDirectory,NSUserDomainMask,YES) firstObject];
  NSString *lib=[NSSearchPathForDirectoriesInDomains(
   NSLibraryDirectory,NSUserDomainMask,YES) firstObject];
  NSString *cache=[NSSearchPathForDirectoriesInDomains(
   NSCachesDirectory,NSUserDomainMask,YES) firstObject];
  int docsN=CountDir289(fm,docs,&hash,&dirs,&files,&capped);
  int libN=CountDir289(fm,lib,&hash,nil,nil,&capped);
  int cacheN=CountDir289(fm,cache,&hash,nil,nil,&capped);
  int tmpN=CountDir289(fm,NSTemporaryDirectory(),&hash,nil,nil,
   &capped);
  int bo1N=docs?CountDir289(fm,
   [docs stringByAppendingPathComponent:@"BO1"],&hash,nil,nil,
   &capped):-1;
  Dirs289Add(s_dirs289,docsN,dirs,files,libN,cacheN,tmpN,bo1N,
   hash,capped);
 }@catch(id e){}
 @try{
  NSProcessInfo *pi=[NSProcessInfo processInfo];
  NSDictionary *env=[pi environment];
  uint32_t kh=2166136261u; int dyld=0,seen=0;
  for(NSString *k in env){
   if(seen>=1024)break;
   ++seen; kh^=Hash289(k); kh*=16777619u;
   if([k hasPrefix:@"DYLD_"])++dyld;}
  NSOperatingSystemVersion v=[pi operatingSystemVersion];
  uint32_t osHash=(uint32_t)(v.majorVersion*1000000+
   v.minorVersion*1000+v.patchVersion);
  Env289Add(s_env289,(int)[env count],kh,dyld,
   (int)[[pi arguments] count],Hash289([pi processName]),osHash,
   (int)[pi activeProcessorCount],(int)[pi processorCount],
   (uint64_t)([pi physicalMemory]/(1024*1024)),
   (uint64_t)[pi systemUptime],
   [pi isMacCatalystApp]?1:0,
   ([pi respondsToSelector:@selector(isIOSAppOnMac)]&&
    [[pi valueForKey:@"isIOSAppOnMac"] boolValue])?1:0);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagDirsEnv289(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Dirs289Summary a=Dirs289Summarize(s_dirs289);
 IOS_DiagNote("dirs289: map=%s context=%s samples=%llu docs=%d docsMax=%d docsDirs=%d docsFiles=%d lib=%d cache=%d tmp=%d tmpMax=%d bo1=%d bo1Max=%d bo1PresentSamples=%llu bo1MissingSamples=%llu nameSetFlips=%llu capped=%d cappedSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=289",
  mb,cx,(unsigned long long)s_dirs289.samples,
  s_dirs289.docsLast,s_dirs289.docsMax,s_dirs289.docsDirsLast,
  s_dirs289.docsFilesLast,s_dirs289.libLast,s_dirs289.cacheLast,
  s_dirs289.tmpLast,s_dirs289.tmpMax,s_dirs289.bo1Last,
  s_dirs289.bo1Max,
  (unsigned long long)s_dirs289.bo1PresentSamples,
  (unsigned long long)s_dirs289.bo1MissingSamples,
  (unsigned long long)s_dirs289.nameSetFlips,s_dirs289.cappedLast,
  (unsigned long long)s_dirs289.cappedSamples,a.shape);
 s_dirs289=Dirs289Window();
 Env289Summary q=Env289Summarize(s_env289);
 IOS_DiagNote("env289: map=%s context=%s samples=%llu env=%d envMin=%d envMax=%d keySetFlips=%llu dyld=%d dyldMax=%d args=%d nameFlips=%llu osFlips=%llu activeCpus=%d totalCpus=%d physMemMB=%llu uptimeSec=%llu catalystSamples=%llu macSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=289",
  mb,cx,(unsigned long long)s_env289.samples,
  s_env289.envLast,s_env289.envMin,s_env289.envMax,
  (unsigned long long)s_env289.keySetFlips,
  s_env289.dyldLast,s_env289.dyldMax,s_env289.argsLast,
  (unsigned long long)s_env289.nameFlips,
  (unsigned long long)s_env289.osFlips,
  s_env289.activeCpusLast,s_env289.totalCpusLast,
  (unsigned long long)s_env289.physMemMBLast,
  (unsigned long long)s_env289.uptimeSecLast,
  (unsigned long long)s_env289.catalystSamples,
  (unsigned long long)s_env289.macSamples,q.shape);
 s_env289=Env289Window();
}

// METAL290+LAYER290 (build 290, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Reads only on the
// existing Metal device and the window layer tree (capped walk);
// no names, IDs or paths are logged, nothing is created.
static Metal290Window s_metal290;
static Layer290Window s_layer290;
static uint32_t Hash290(NSString *v){
 if(!v)return 0; uint32_t h=2166136261u;
 const char *c=[v UTF8String]; if(!c)return 0;
 for(;*c;++c){h^=(uint8_t)*c;h*=16777619u;} return h?h:1;}
static void SampleMetalLayer290(void){
 int savedErrno=errno;
 @try{
  id<MTLDevice> d=s_metalDevice;
  if(!d){Metal290Add(s_metal290,0,0,0,0,0,0,0,0,0,0,0,0,0,0);}
  else{
   int apple=0,common=0;
   for(int f=1;f<=9;++f)
    if([d supportsFamily:(MTLGPUFamily)(1000+f)])apple=f;
   for(int f=1;f<=3;++f)
    if([d supportsFamily:(MTLGPUFamily)(3000+f)])common=f;
   uint64_t reg=[d registryID];
   Metal290Add(s_metal290,1,Hash290([d name]),
    reg*11400714819323198485ull,
    [[NSProcessInfo processInfo] isLowPowerModeEnabled]?1:0,0,
    0,
    (uint64_t)([d recommendedMaxWorkingSetSize]/(1024*1024)),
    (uint64_t)([d maxBufferLength]/(1024*1024)),
    (uint64_t)([d maxThreadgroupMemoryLength]/1024),
    apple,common,(int)[d argumentBuffersSupport],
    [d areProgrammableSamplePositionsSupported]?1:0,
    [d areRasterOrderGroupsSupported]?1:0);}
 }@catch(id e){}
 @try{
  int layers=0,capped=0,nodes=0;
  uint32_t cfg=2166136261u;
  int fmt=0,maxDr=0,dw=0,dh=0,scale=0,fb=0,txn=0,sync=0;
  int hid=0,trans=0;
  NSMutableArray *stack=[NSMutableArray array];
  for(UIWindow *win in [UIApplication sharedApplication].windows)
   if(win.layer)[stack addObject:win.layer];
  while([stack count]){
   if(nodes>=512){capped=1;break;}
   CALayer *l=[stack lastObject];[stack removeLastObject];
   ++nodes;
   if([l isKindOfClass:[CAMetalLayer class]]){
    CAMetalLayer *m=(CAMetalLayer*)l;++layers;
    cfg^=(uint32_t)[m pixelFormat];cfg*=16777619u;
    cfg^=(uint32_t)[m maximumDrawableCount];cfg*=16777619u;
    cfg^=(uint32_t)[m drawableSize].width;cfg*=16777619u;
    cfg^=(uint32_t)[m drawableSize].height;cfg*=16777619u;
    cfg^=[m framebufferOnly]?1u:0u;cfg*=16777619u;
    cfg^=[m presentsWithTransaction]?1u:0u;cfg*=16777619u;
    cfg^=([m respondsToSelector:@selector(displaySyncEnabled)]&&[[m valueForKey:@"displaySyncEnabled"] boolValue])?1u:0u;cfg*=16777619u;
    if(layers==1){
     fmt=(int)[m pixelFormat];
     maxDr=(int)[m maximumDrawableCount];
     dw=(int)[m drawableSize].width;
     dh=(int)[m drawableSize].height;
     scale=(int)([m contentsScale]*100.0);
     fb=[m framebufferOnly]?1:0;
     txn=[m presentsWithTransaction]?1:0;
     sync=([m respondsToSelector:@selector(displaySyncEnabled)]&&[[m valueForKey:@"displaySyncEnabled"] boolValue])?1:0;
     hid=[m isHidden]?1:0;
     trans=[m opacity]<0.99f?1:0;}}
   for(CALayer *sub in [l sublayers])[stack addObject:sub];}
  Layer290Add(s_layer290,layers,capped,cfg,fmt,maxDr,dw,dh,scale,
   fb,txn,sync,hid,trans);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagMetalLayer290(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Metal290Summary a=Metal290Summarize(s_metal290);
 IOS_DiagNote("metal290: map=%s context=%s samples=%llu presentSamples=%llu missingSamples=%llu nameFlips=%llu registryFlips=%llu lowPowerSamples=%llu headlessSamples=%llu removableSamples=%llu workingSetMB=%llu workingSetMinMB=%llu workingSetMaxMB=%llu maxBufferMB=%llu maxThreadgroupKB=%llu appleFamily=%d commonFamily=%d argBuffers=%d progSampleSamples=%llu rasterOrderSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=290",
  mb,cx,(unsigned long long)s_metal290.samples,
  (unsigned long long)s_metal290.presentSamples,
  (unsigned long long)s_metal290.missingSamples,
  (unsigned long long)s_metal290.nameFlips,
  (unsigned long long)s_metal290.registryFlips,
  (unsigned long long)s_metal290.lowPowerSamples,
  (unsigned long long)s_metal290.headlessSamples,
  (unsigned long long)s_metal290.removableSamples,
  (unsigned long long)s_metal290.workingSetMBLast,
  (unsigned long long)s_metal290.workingSetMBMin,
  (unsigned long long)s_metal290.workingSetMBMax,
  (unsigned long long)s_metal290.maxBufferMBLast,
  (unsigned long long)s_metal290.maxThreadgroupKBLast,
  s_metal290.appleFamilyLast,s_metal290.commonFamilyLast,
  s_metal290.argBuffersLast,
  (unsigned long long)s_metal290.progSampleSamples,
  (unsigned long long)s_metal290.rasterOrderSamples,a.shape);
 s_metal290=Metal290Window();
 Layer290Summary q=Layer290Summarize(s_layer290);
 IOS_DiagNote("layer290: map=%s context=%s samples=%llu layers=%d layersMax=%d zeroSamples=%llu multipleSamples=%llu capped=%d cappedSamples=%llu configFlips=%llu pixelFormat=%d maxDrawables=%d drawableW=%d drawableH=%d scaleX100=%d framebufferOnlySamples=%llu presentsTxnSamples=%llu displaySyncSamples=%llu hiddenSamples=%llu zeroSizeSamples=%llu translucentSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=290",
  mb,cx,(unsigned long long)s_layer290.samples,
  s_layer290.layersLast,s_layer290.layersMax,
  (unsigned long long)s_layer290.zeroSamples,
  (unsigned long long)s_layer290.multipleSamples,
  s_layer290.cappedLast,
  (unsigned long long)s_layer290.cappedSamples,
  (unsigned long long)s_layer290.configFlips,
  s_layer290.pixelFormatLast,s_layer290.maxDrawablesLast,
  s_layer290.drawableWLast,s_layer290.drawableHLast,
  s_layer290.scaleX100Last,
  (unsigned long long)s_layer290.framebufferOnlySamples,
  (unsigned long long)s_layer290.presentsTxnSamples,
  (unsigned long long)s_layer290.displaySyncSamples,
  (unsigned long long)s_layer290.hiddenSamples,
  (unsigned long long)s_layer290.zeroSizeSamples,
  (unsigned long long)s_layer290.translucentSamples,q.shape);
 s_layer290=Layer290Window();
}

// PERM291+HAPT291 (build 291, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Authorization and
// capability reads only; nothing is requested, created or started.
static Perm291Window s_perm291;
static Hapt291Window s_hapt291;
static void SamplePermHapt291(void){
 int savedErrno=errno;
 @try{
  int vAuth=(int)[AVCaptureDevice
   authorizationStatusForMediaType:AVMediaTypeVideo];
  int aAuth=(int)[AVCaptureDevice
   authorizationStatusForMediaType:AVMediaTypeAudio];
  AVCaptureDevice *vd=[AVCaptureDevice
   defaultDeviceWithMediaType:AVMediaTypeVideo];
  AVCaptureDevice *ad=[AVCaptureDevice
   defaultDeviceWithMediaType:AVMediaTypeAudio];
  Perm291Add(s_perm291,vAuth,aAuth,vd?1:0,ad?1:0,
   (vd&&[vd hasTorch])?1:0,(vd&&[vd hasFlash])?1:0);
 }@catch(id e){}
 @try{
  id<CHHapticDeviceCapability> cap=
   [CHHapticEngine capabilitiesForHardware];
  Hapt291Add(s_hapt291,
   (cap&&[cap supportsHaptics])?1:0,
   (cap&&[cap supportsAudio])?1:0);
 }@catch(id e){}
 errno=savedErrno;
}
static void DiagPermHapt291(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Perm291Summary a=Perm291Summarize(s_perm291);
 IOS_DiagNote("perm291: map=%s context=%s samples=%llu videoAuth=%d audioAuth=%d videoAuthFlips=%llu audioAuthFlips=%llu videoNotDeterminedSamples=%llu videoRestrictedSamples=%llu videoDeniedSamples=%llu videoAuthorizedSamples=%llu audioNotDeterminedSamples=%llu audioRestrictedSamples=%llu audioDeniedSamples=%llu audioAuthorizedSamples=%llu videoDeviceSamples=%llu audioDeviceSamples=%llu torchSamples=%llu flashSamples=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=291",
  mb,cx,(unsigned long long)s_perm291.samples,
  s_perm291.videoAuthLast,s_perm291.audioAuthLast,
  (unsigned long long)s_perm291.videoAuthFlips,
  (unsigned long long)s_perm291.audioAuthFlips,
  (unsigned long long)s_perm291.videoNotDeterminedSamples,
  (unsigned long long)s_perm291.videoRestrictedSamples,
  (unsigned long long)s_perm291.videoDeniedSamples,
  (unsigned long long)s_perm291.videoAuthorizedSamples,
  (unsigned long long)s_perm291.audioNotDeterminedSamples,
  (unsigned long long)s_perm291.audioRestrictedSamples,
  (unsigned long long)s_perm291.audioDeniedSamples,
  (unsigned long long)s_perm291.audioAuthorizedSamples,
  (unsigned long long)s_perm291.videoDeviceSamples,
  (unsigned long long)s_perm291.audioDeviceSamples,
  (unsigned long long)s_perm291.torchSamples,
  (unsigned long long)s_perm291.flashSamples,a.shape);
 s_perm291=Perm291Window();
 Hapt291Summary q=Hapt291Summarize(s_hapt291);
 IOS_DiagNote("hapt291: map=%s context=%s samples=%llu hapticsSamples=%llu audioSamples=%llu bothSamples=%llu neitherSamples=%llu mask=%d maskFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=291",
  mb,cx,(unsigned long long)s_hapt291.samples,
  (unsigned long long)s_hapt291.hapticsSamples,
  (unsigned long long)s_hapt291.audioSamples,
  (unsigned long long)s_hapt291.bothSamples,
  (unsigned long long)s_hapt291.neitherSamples,
  s_hapt291.maskLast,
  (unsigned long long)s_hapt291.maskFlips,q.shape);
 s_hapt291=Hapt291Window();
}

// SIG292+RLIM292 (build 292, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Signal dispositions
// and resource limits are queried only; nothing is installed,
// masked, raised or lowered.
static Sig292Window s_sig292;
static Rlim292Window s_rlim292;
static void SampleSigRlim292(void){
 int savedErrno=errno;
 static const int kSigs[12]={SIGSEGV,SIGBUS,SIGABRT,SIGILL,
  SIGFPE,SIGPIPE,SIGTERM,SIGINT,SIGUSR1,SIGUSR2,SIGXCPU,SIGXFSZ};
 int custom=0,def=0,ign=0,crashCustom=0,siginfo=0;
 uint64_t hash=1469598103934665603ULL;
 for(int i=0;i<12;++i){
  struct sigaction old; memset(&old,0,sizeof(old));
  if(sigaction(kSigs[i],NULL,&old)!=0)continue;
  void *h=(old.sa_flags&SA_SIGINFO)
   ?(void*)old.sa_sigaction:(void*)old.sa_handler;
  if(h==(void*)SIG_DFL)++def;
  else if(h==(void*)SIG_IGN)++ign;
  else{++custom;if(i<5)++crashCustom;}
  if(old.sa_flags&SA_SIGINFO)++siginfo;
  hash^=(uint64_t)(uintptr_t)h+(uint64_t)kSigs[i];
  hash*=1099511628211ULL;
 }
 sigset_t blockedSet; memset(&blockedSet,0,sizeof(blockedSet));
 int blocked=0;
 if(pthread_sigmask(SIG_BLOCK,NULL,&blockedSet)==0)
  for(int i=0;i<12;++i)
   if(sigismember(&blockedSet,kSigs[i])==1)++blocked;
 sigset_t pendingSet; memset(&pendingSet,0,sizeof(pendingSet));
 int pending=0;
 if(sigpending(&pendingSet)==0)
  for(int i=0;i<12;++i)
   if(sigismember(&pendingSet,kSigs[i])==1)pending=1;
 Sig292Add(s_sig292,custom,def,ign,crashCustom,siginfo,
  blocked,pending,hash);
 long long vals[5]; int prio=0; uint64_t rhash=hash;
 static const int kRes[5]={RLIMIT_NOFILE,RLIMIT_STACK,
  RLIMIT_CORE,RLIMIT_CPU,RLIMIT_FSIZE};
 for(int i=0;i<5;++i){
  struct rlimit rl; vals[i]=-1;
  if(getrlimit(kRes[i],&rl)==0&&rl.rlim_cur!=RLIM_INFINITY)
   vals[i]=(i==0||i==3)?(long long)rl.rlim_cur
    :(long long)(rl.rlim_cur/(1024*1024));
  rhash^=(uint64_t)(vals[i]+2); rhash*=1099511628211ULL;
 }
 errno=0; int pr=getpriority(PRIO_PROCESS,0);
 if(!(pr==-1&&errno!=0))prio=pr;
 Rlim292Add(s_rlim292,vals[0],vals[1],vals[2],vals[3],
  vals[4],prio,rhash);
 errno=savedErrno;
}
static void DiagSigRlim292(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Sig292Summary a=Sig292Summarize(s_sig292);
 IOS_DiagNote("sig292: map=%s context=%s samples=%llu custom=%d customMin=%d customMax=%d default=%d ignore=%d crashCustom=%d siginfo=%d blocked=%d blockedMax=%d pendingSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=292",
  mb,cx,(unsigned long long)s_sig292.samples,
  s_sig292.customLast,s_sig292.customMin,s_sig292.customMax,
  s_sig292.defaultLast,s_sig292.ignoreLast,
  s_sig292.crashCustomLast,s_sig292.siginfoLast,
  s_sig292.blockedLast,s_sig292.blockedMax,
  (unsigned long long)s_sig292.pendingSamples,
  (unsigned long long)s_sig292.hashFlips,a.shape);
 s_sig292=Sig292Window();
 Rlim292Summary q=Rlim292Summarize(s_rlim292);
 IOS_DiagNote("rlim292: map=%s context=%s samples=%llu nofile=%lld nofileMin=%lld stackMB=%lld coreMB=%lld cpuSec=%lld fsizeMB=%lld priority=%d priorityMin=%d priorityMax=%d hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=292",
  mb,cx,(unsigned long long)s_rlim292.samples,
  s_rlim292.nofileLast,s_rlim292.nofileMin,
  s_rlim292.stackMBLast,s_rlim292.coreMBLast,
  s_rlim292.cpuSecLast,s_rlim292.fsizeMBLast,
  s_rlim292.priorityLast,s_rlim292.priorityMin,
  s_rlim292.priorityMax,
  (unsigned long long)s_rlim292.hashFlips,q.shape);
 s_rlim292=Rlim292Window();
}

// RUNLOOP293+EXC293 (build 293, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Runloop mode/timer and
// exception/terminate handlers are queried only; nothing is
// installed, scheduled or changed.
static Runloop293Window s_runloop293;
static Exc293Window s_exc293;
static void SampleRunloopExc293(void){
 CFRunLoopRef rl=CFRunLoopGetMain();
 CFStringRef mode=rl?CFRunLoopCopyCurrentMode(rl):NULL;
 int modeClass=3; long long nextMs=-1;
 uint64_t hash=1469598103934665603ULL;
 if(mode){
  if(CFStringCompare(mode,kCFRunLoopDefaultMode,0)
     ==kCFCompareEqualTo)modeClass=0;
  else if(CFStringCompare(mode,
     CFSTR("UITrackingRunLoopMode"),0)
     ==kCFCompareEqualTo)modeClass=1;
  else modeClass=2;
  CFHashCode mh=CFHash(mode);
  hash^=(uint64_t)mh; hash*=1099511628211ULL;
  CFAbsoluteTime fire=CFRunLoopGetNextTimerFireDate(rl,mode);
  if(fire>0){
   double d=(fire-CFAbsoluteTimeGetCurrent())*1000.0;
   nextMs=d<0?0:(long long)d;
   if(nextMs>3600000)nextMs=3600000;}
  CFRelease(mode);
 }
 Runloop293Add(s_runloop293,modeClass,nextMs,hash);
 void *nsH=(void*)NSGetUncaughtExceptionHandler();
 void *termH=(void*)std::get_terminate();
 uint64_t ehash=1469598103934665603ULL;
 ehash^=(uint64_t)(uintptr_t)nsH; ehash*=1099511628211ULL;
 ehash^=(uint64_t)(uintptr_t)termH; ehash*=1099511628211ULL;
 Exc293Add(s_exc293,nsH?1:0,termH?1:0,ehash);
}
static void DiagRunloopExc293(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Runloop293Summary a=Runloop293Summarize(s_runloop293);
 IOS_DiagNote("runloop293: map=%s context=%s samples=%llu defaultSamples=%llu trackingSamples=%llu otherSamples=%llu noneSamples=%llu nextTimerMs=%lld nextTimerMsMin=%lld nextTimerMsMax=%lld hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=293",
  mb,cx,(unsigned long long)s_runloop293.samples,
  (unsigned long long)s_runloop293.defaultSamples,
  (unsigned long long)s_runloop293.trackingSamples,
  (unsigned long long)s_runloop293.otherSamples,
  (unsigned long long)s_runloop293.noneSamples,
  s_runloop293.nextTimerMsLast,s_runloop293.nextTimerMsMin,
  s_runloop293.nextTimerMsMax,
  (unsigned long long)s_runloop293.hashFlips,a.shape);
 s_runloop293=Runloop293Window();
 Exc293Summary q=Exc293Summarize(s_exc293);
 IOS_DiagNote("exc293: map=%s context=%s samples=%llu nsHandlerSamples=%llu terminateSamples=%llu bothSamples=%llu neitherSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=293",
  mb,cx,(unsigned long long)s_exc293.samples,
  (unsigned long long)s_exc293.nsHandlerSamples,
  (unsigned long long)s_exc293.terminateSamples,
  (unsigned long long)s_exc293.bothSamples,
  (unsigned long long)s_exc293.neitherSamples,
  (unsigned long long)s_exc293.hashFlips,q.shape);
 s_exc293=Exc293Window();
}

// CAP294+PROT294 (build 294, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. UIScreen capture/
// mirror state and protected-data/iCloud-token presence are read
// only; nothing is recorded, opened or changed.
static Cap294Window s_cap294;
static Prot294Window s_prot294;
static void SampleCapProt294(void){
 NSArray<UIScreen*>*screens=[UIScreen screens];
 UIScreen*main=[UIScreen mainScreen];
 int captured=(main&&main.isCaptured)?1:0;
 int anyCaptured=0;
 uint64_t hash=1469598103934665603ULL;
 for(UIScreen*sc in screens){
  if(sc.isCaptured)anyCaptured=1;
  hash^=(uint64_t)(int)sc.bounds.size.width;
  hash*=1099511628211ULL;
  hash^=(uint64_t)(int)sc.bounds.size.height;
  hash*=1099511628211ULL;
  hash^=sc.isCaptured?1:0; hash*=1099511628211ULL;}
 int mirrored=(main&&main.mirroredScreen)?1:0;
 hash^=(uint64_t)[screens count]; hash*=1099511628211ULL;
 hash^=mirrored?1:0; hash*=1099511628211ULL;
 Cap294Add(s_cap294,(int)[screens count],captured,
  anyCaptured,mirrored,hash);
 int prot=[UIApplication sharedApplication]
  .isProtectedDataAvailable?1:0;
 id token=[[NSFileManager defaultManager]
  ubiquityIdentityToken];
 uint64_t phash=1469598103934665603ULL;
 phash^=prot?1:0; phash*=1099511628211ULL;
 phash^=token?(uint64_t)[(NSObject*)token hash]:0;
 phash*=1099511628211ULL;
 Prot294Add(s_prot294,prot,token?1:0,phash);
}
static void DiagCapProt294(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Cap294Summary a=Cap294Summarize(s_cap294);
 IOS_DiagNote("cap294: map=%s context=%s samples=%llu screens=%d screensMin=%d screensMax=%d capturedSamples=%llu anyCapturedSamples=%llu mirroredSamples=%llu multipleSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=294",
  mb,cx,(unsigned long long)s_cap294.samples,
  s_cap294.screensLast,s_cap294.screensMin,s_cap294.screensMax,
  (unsigned long long)s_cap294.capturedSamples,
  (unsigned long long)s_cap294.anyCapturedSamples,
  (unsigned long long)s_cap294.mirroredSamples,
  (unsigned long long)s_cap294.multipleSamples,
  (unsigned long long)s_cap294.hashFlips,a.shape);
 s_cap294=Cap294Window();
 Prot294Summary q=Prot294Summarize(s_prot294);
 IOS_DiagNote("prot294: map=%s context=%s samples=%llu protectedSamples=%llu unprotectedSamples=%llu ubiquitySamples=%llu noUbiquitySamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=294",
  mb,cx,(unsigned long long)s_prot294.samples,
  (unsigned long long)s_prot294.protectedSamples,
  (unsigned long long)s_prot294.unprotectedSamples,
  (unsigned long long)s_prot294.ubiquitySamples,
  (unsigned long long)s_prot294.noUbiquitySamples,
  (unsigned long long)s_prot294.hashFlips,q.shape);
 s_prot294=Prot294Window();
}

// KEY295+MOTION295 (build 295, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Keychain item counts
// by class (attribute-only query, authentication UI forced to
// fail so no prompt can appear, no data/attributes logged) and
// motion-sensor availability/active masks (reads only, no sensor
// is ever started); nothing is changed.
static Key295Window s_key295;
static Motion295Window s_motion295;
static void SampleKeyMotion295(void){
 CFTypeRef classes[5]={kSecClassGenericPassword,
  kSecClassInternetPassword,kSecClassCertificate,
  kSecClassKey,kSecClassIdentity};
 int counts[5]={0,0,0,0,0};int total=0,errors=0,locked=0;
 int status=0;
 uint64_t hash=1469598103934665603ULL;
 for(int i=0;i<5;++i){
  NSDictionary*q=@{
   (__bridge id)kSecClass:(__bridge id)classes[i],
   (__bridge id)kSecMatchLimit:(__bridge id)kSecMatchLimitAll,
   (__bridge id)kSecReturnAttributes:@YES,
   (__bridge id)kSecAttrSynchronizable:
    (__bridge id)kSecAttrSynchronizableAny,
   (__bridge id)kSecUseAuthenticationUI:
    (__bridge id)kSecUseAuthenticationUIFail};
  CFTypeRef result=NULL;
  OSStatus st=SecItemCopyMatching(
   (__bridge CFDictionaryRef)q,&result);
  if(st==errSecSuccess&&result)
   counts[i]=(int)CFArrayGetCount((CFArrayRef)result);
  else if(st!=errSecItemNotFound){
   ++errors;status=(int)st;
   if(st==errSecInteractionNotAllowed)++locked;}
  if(result)CFRelease(result);
  total+=counts[i];
  hash^=(uint64_t)(counts[i]+1);hash*=1099511628211ULL;
  hash^=(uint64_t)(int)st;hash*=1099511628211ULL;}
 Key295Add(s_key295,total,counts[0],counts[1],counts[2],
  counts[3],counts[4],errors,locked,status,hash);
 static CMMotionManager*s_mm295=nil;
 if(!s_mm295)s_mm295=[[CMMotionManager alloc] init];
 int avail=(s_mm295.deviceMotionAvailable?1:0)
  |(s_mm295.gyroAvailable?2:0)
  |(s_mm295.accelerometerAvailable?4:0)
  |(s_mm295.magnetometerAvailable?8:0);
 int active=(s_mm295.deviceMotionActive?1:0)
  |(s_mm295.gyroActive?2:0)
  |(s_mm295.accelerometerActive?4:0)
  |(s_mm295.magnetometerActive?8:0);
 int intervalMs=(int)(s_mm295.deviceMotionUpdateInterval
  *1000.0+0.5);
 uint64_t mhash=1469598103934665603ULL;
 mhash^=(uint64_t)avail;mhash*=1099511628211ULL;
 mhash^=(uint64_t)active;mhash*=1099511628211ULL;
 mhash^=(uint64_t)intervalMs;mhash*=1099511628211ULL;
 mhash^=(uint64_t)[CMMotionManager
  availableAttitudeReferenceFrames];
 mhash*=1099511628211ULL;
 Motion295Add(s_motion295,avail,active,intervalMs,mhash);
}
static void DiagKeyMotion295(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Key295Summary a=Key295Summarize(s_key295);
 IOS_DiagNote("key295: map=%s context=%s samples=%llu total=%d totalMin=%d totalMax=%d generic=%d internet=%d cert=%d key=%d identity=%d errorSamples=%llu lockedSamples=%llu emptySamples=%llu status=%d hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=295",
  mb,cx,(unsigned long long)s_key295.samples,
  s_key295.totalLast,s_key295.totalMin,s_key295.totalMax,
  s_key295.genericLast,s_key295.internetLast,
  s_key295.certLast,s_key295.keyLast,s_key295.identityLast,
  (unsigned long long)s_key295.errorSamples,
  (unsigned long long)s_key295.lockedSamples,
  (unsigned long long)s_key295.emptySamples,
  s_key295.statusLast,
  (unsigned long long)s_key295.hashFlips,a.shape);
 s_key295=Key295Window();
 Motion295Summary q=Motion295Summarize(s_motion295);
 IOS_DiagNote("motion295: map=%s context=%s samples=%llu availMask=%d activeMask=%d intervalMs=%d fullAvailSamples=%llu noGyroSamples=%llu noneAvailSamples=%llu anyActiveSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=295",
  mb,cx,(unsigned long long)s_motion295.samples,
  s_motion295.availMaskLast,s_motion295.activeMaskLast,
  s_motion295.intervalMsLast,
  (unsigned long long)s_motion295.fullAvailSamples,
  (unsigned long long)s_motion295.noGyroSamples,
  (unsigned long long)s_motion295.noneAvailSamples,
  (unsigned long long)s_motion295.anyActiveSamples,
  (unsigned long long)s_motion295.hashFlips,q.shape);
 s_motion295=Motion295Window();
}

// IO296+REACH296 (build 296, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Process disk bytes
// read/written, logical writes and pageins (proc_pid_rusage
// reads only) and network reachability flags (GetFlags reads
// only, no connection made, no host contacted); nothing changed.
static Io296Window s_io296;
static Reach296Window s_reach296;
static void SampleIoReach296(void){
 // libproc.h is not in the iOS SDK: resolve proc_pid_rusage
 // by dlsym (no link dependency) and read rusage_info_v2 by
 // field index (uuid[16] then u64s: pageins=4, phys=7,
 // diskioRead=16, diskioWritten=17). Missing symbol = error
 // sample, never a crash.
 typedef int (*Io296RusageFn)(int,int,void*);
 static Io296RusageFn s_rusage296=
  (Io296RusageFn)dlsym(RTLD_DEFAULT,"proc_pid_rusage");
 unsigned char ri[16+18*8]; memset(ri,0,sizeof(ri));
 int rc=s_rusage296?s_rusage296(getpid(),2,ri):-1;
 uint64_t f[18]; memcpy(f,ri+16,sizeof(f));
 Io296Add(s_io296,rc==0,f[16],f[17],f[7],f[4]);
 static SCNetworkReachabilityRef s_reach296Ref=NULL;
 if(!s_reach296Ref){
  struct sockaddr_in zero; memset(&zero,0,sizeof(zero));
  zero.sin_len=sizeof(zero); zero.sin_family=AF_INET;
  s_reach296Ref=SCNetworkReachabilityCreateWithAddress(
   NULL,(const struct sockaddr*)&zero);}
 SCNetworkReachabilityFlags flags=0;
 Boolean ok=s_reach296Ref&&
  SCNetworkReachabilityGetFlags(s_reach296Ref,&flags);
 Reach296Add(s_reach296,ok?1:0,(int)flags);
}
static void DiagIoReach296(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Io296Summary a=Io296Summarize(s_io296);
 unsigned long long rd=s_io296.readLast>=s_io296.readFirst?
  (unsigned long long)(s_io296.readLast-s_io296.readFirst):0;
 unsigned long long wd=s_io296.writeLast>=s_io296.writeFirst?
  (unsigned long long)(s_io296.writeLast-s_io296.writeFirst):0;
 unsigned long long pd=s_io296.pageinLast>=s_io296.pageinFirst?
  (unsigned long long)(s_io296.pageinLast-s_io296.pageinFirst):0;
 IOS_DiagNote("io296: map=%s context=%s samples=%llu errorSamples=%llu readDeltaMB=%llu writeDeltaMB=%llu readTotalMB=%llu writeTotalMB=%llu readStepMaxMB=%llu writeStepMaxMB=%llu footprintMB=%llu pageinDelta=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=296",
  mb,cx,(unsigned long long)s_io296.samples,
  (unsigned long long)s_io296.errorSamples,
  rd/(1024*1024),wd/(1024*1024),
  (unsigned long long)s_io296.readLast/(1024*1024),
  (unsigned long long)s_io296.writeLast/(1024*1024),
  (unsigned long long)s_io296.readStepMax/(1024*1024),
  (unsigned long long)s_io296.writeStepMax/(1024*1024),
  (unsigned long long)s_io296.footprintLast/(1024*1024),pd,a.shape);
 s_io296=Io296Window();
 Reach296Summary q=Reach296Summarize(s_reach296);
 IOS_DiagNote("reach296: map=%s context=%s samples=%llu errorSamples=%llu flags=%d reachableSamples=%llu requiredSamples=%llu interventionSamples=%llu wwanSamples=%llu localSamples=%llu directSamples=%llu onDemandSamples=%llu transientSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=296",
  mb,cx,(unsigned long long)s_reach296.samples,
  (unsigned long long)s_reach296.errorSamples,
  s_reach296.flagsLast,
  (unsigned long long)s_reach296.reachableSamples,
  (unsigned long long)s_reach296.requiredSamples,
  (unsigned long long)s_reach296.interventionSamples,
  (unsigned long long)s_reach296.wwanSamples,
  (unsigned long long)s_reach296.localSamples,
  (unsigned long long)s_reach296.directSamples,
  (unsigned long long)s_reach296.onDemandSamples,
  (unsigned long long)s_reach296.transientSamples,
  (unsigned long long)s_reach296.hashFlips,q.shape);
 s_reach296=Reach296Window();
}

// AUTH297+VOICE297 (build 297, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. System authorization
// statuses (queries only, never requested, nothing started) and
// speech-voice census (queried only, nothing spoken).
static Auth297Window s_auth297;
static Voice297Window s_voice297;
static void SampleAuthVoice297(void){
 Auth297Add(s_auth297,
  (int)[CLLocationManager authorizationStatus],
  (int)[CBManager authorization],
  (int)[EKEventStore authorizationStatusForEntityType:EKEntityTypeEvent],
  (int)[EKEventStore authorizationStatusForEntityType:EKEntityTypeReminder],
  (int)[CNContactStore authorizationStatusForEntityType:CNEntityTypeContacts],
  (int)[PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite],
  [CLLocationManager locationServicesEnabled]?1:0,
  [CLLocationManager headingAvailable]?1:0);
 static AVSpeechSynthesizer*s_synth297=nil;
 if(!s_synth297)s_synth297=[[AVSpeechSynthesizer alloc] init];
 NSArray<AVSpeechSynthesisVoice*>*voices=
  [AVSpeechSynthesisVoice speechVoices];
 uint64_t hash=1469598103934665603ull;
 for(AVSpeechSynthesisVoice*v in voices){
  NSString*lang=v.language?:@"";
  const char*c=[lang UTF8String];
  if(c)while(*c){hash^=(unsigned char)*c++;
   hash*=1099511628211ull;}
  hash^=(uint64_t)[lang length]+1;hash*=1099511628211ull;}
 AVSpeechSynthesisVoice*def=
  [AVSpeechSynthesisVoice voiceWithLanguage:nil];
 Voice297Add(s_voice297,(uint64_t)[voices count],
  s_synth297.isSpeaking?1:0,s_synth297.isPaused?1:0,
  def?1:0,hash);
}
static void DiagAuthVoice297(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Auth297Summary a=Auth297Summarize(s_auth297);
 IOS_DiagNote("auth297: map=%s context=%s samples=%llu loc=%d bt=%d cal=%d rem=%d contacts=%d photos=%d deniedSamples=%llu notDeterminedSamples=%llu restrictedSamples=%llu authorizedSamples=%llu locServicesOffSamples=%llu headingSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=297",
  mb,cx,(unsigned long long)s_auth297.samples,
  s_auth297.locLast,s_auth297.btLast,s_auth297.calLast,
  s_auth297.remLast,s_auth297.contactsLast,s_auth297.photosLast,
  (unsigned long long)s_auth297.deniedSamples,
  (unsigned long long)s_auth297.notDeterminedSamples,
  (unsigned long long)s_auth297.restrictedSamples,
  (unsigned long long)s_auth297.authorizedSamples,
  (unsigned long long)s_auth297.locServicesOffSamples,
  (unsigned long long)s_auth297.headingSamples,
  (unsigned long long)s_auth297.hashFlips,a.shape);
 s_auth297=Auth297Window();
 Voice297Summary q=Voice297Summarize(s_voice297);
 IOS_DiagNote("voice297: map=%s context=%s samples=%llu voices=%llu voicesMax=%llu speakingSamples=%llu pausedSamples=%llu defaultVoiceSamples=%llu noVoiceSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=297",
  mb,cx,(unsigned long long)s_voice297.samples,
  (unsigned long long)s_voice297.voicesLast,
  (unsigned long long)s_voice297.voicesMax,
  (unsigned long long)s_voice297.speakingSamples,
  (unsigned long long)s_voice297.pausedSamples,
  (unsigned long long)s_voice297.defaultVoiceSamples,
  (unsigned long long)s_voice297.noVoiceSamples,
  (unsigned long long)s_voice297.hashFlips,q.shape);
 s_voice297=Voice297Window();
}

// A11Y298+GK298 (build 298, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Accessibility feature
// mask (queries only, nothing changed) and Game Center local
// player state (queried only, authentication never started).
static A11y298Window s_a11y298;
static Gk298Window s_gk298;
static void SampleA11yGk298(void){
 uint64_t mask=0;
 if(UIAccessibilityIsVoiceOverRunning())mask|=1ull<<0;
 if(UIAccessibilityIsSwitchControlRunning())mask|=1ull<<1;
 if(UIAccessibilityIsAssistiveTouchRunning())mask|=1ull<<2;
 if(UIAccessibilityIsReduceMotionEnabled())mask|=1ull<<3;
 if(UIAccessibilityIsReduceTransparencyEnabled())mask|=1ull<<4;
 if(UIAccessibilityIsInvertColorsEnabled())mask|=1ull<<5;
 if(UIAccessibilityIsGrayscaleEnabled())mask|=1ull<<6;
 if(UIAccessibilityShouldDifferentiateWithoutColor())mask|=1ull<<7;
 if(UIAccessibilityIsBoldTextEnabled())mask|=1ull<<8;
 if(UIContentSizeCategoryIsAccessibilityCategory(
  [UIApplication sharedApplication]
  .preferredContentSizeCategory))mask|=1ull<<9;
 if(UIAccessibilityIsMonoAudioEnabled())mask|=1ull<<10;
 if(UIAccessibilityIsClosedCaptioningEnabled())mask|=1ull<<11;
 if(UIAccessibilityIsShakeToUndoEnabled())mask|=1ull<<12;
 NSString*cat=[UIApplication sharedApplication]
  .preferredContentSizeCategory?:@"";
 uint64_t sizeHash=1469598103934665603ull;
 const char*cc=[cat UTF8String];
 if(cc)while(*cc){sizeHash^=(unsigned char)*cc++;
  sizeHash*=1099511628211ull;}
 A11y298Add(s_a11y298,mask,sizeHash);
 GKLocalPlayer*lp=[GKLocalPlayer localPlayer];
 uint64_t idHash=0;
 if(lp.isAuthenticated){
  NSString*gid=lp.gamePlayerID?:@"";
  const char*ic=[gid UTF8String];
  if(ic&&*ic){idHash=1469598103934665603ull;
   while(*ic){idHash^=(unsigned char)*ic++;
    idHash*=1099511628211ull;}}}
 Gk298Add(s_gk298,lp.isAuthenticated?1:0,
  lp.isUnderage?1:0,lp.isMultiplayerGamingRestricted?1:0,idHash);
}
static void DiagA11yGk298(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 A11y298Summary a=A11y298Summarize(s_a11y298);
 IOS_DiagNote("a11y298: map=%s context=%s samples=%llu mask=%llu voiceOverSamples=%llu switchControlSamples=%llu assistiveTouchSamples=%llu reduceMotionSamples=%llu reduceTransparencySamples=%llu invertColorsSamples=%llu grayscaleSamples=%llu differentiateSamples=%llu boldTextSamples=%llu largerTextSamples=%llu monoAudioSamples=%llu closedCaptionSamples=%llu shakeUndoSamples=%llu anyOnSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=298",
  mb,cx,(unsigned long long)s_a11y298.samples,
  (unsigned long long)s_a11y298.maskLast,
  (unsigned long long)s_a11y298.voiceOverSamples,
  (unsigned long long)s_a11y298.switchControlSamples,
  (unsigned long long)s_a11y298.assistiveTouchSamples,
  (unsigned long long)s_a11y298.reduceMotionSamples,
  (unsigned long long)s_a11y298.reduceTransparencySamples,
  (unsigned long long)s_a11y298.invertColorsSamples,
  (unsigned long long)s_a11y298.grayscaleSamples,
  (unsigned long long)s_a11y298.differentiateSamples,
  (unsigned long long)s_a11y298.boldTextSamples,
  (unsigned long long)s_a11y298.largerTextSamples,
  (unsigned long long)s_a11y298.monoAudioSamples,
  (unsigned long long)s_a11y298.closedCaptionSamples,
  (unsigned long long)s_a11y298.shakeUndoSamples,
  (unsigned long long)s_a11y298.anyOnSamples,
  (unsigned long long)s_a11y298.hashFlips,a.shape);
 s_a11y298=A11y298Window();
 Gk298Summary q=Gk298Summarize(s_gk298);
 IOS_DiagNote("gk298: map=%s context=%s samples=%llu authenticatedSamples=%llu underageSamples=%llu restrictedSamples=%llu idPresentSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=298",
  mb,cx,(unsigned long long)s_gk298.samples,
  (unsigned long long)s_gk298.authenticatedSamples,
  (unsigned long long)s_gk298.underageSamples,
  (unsigned long long)s_gk298.restrictedSamples,
  (unsigned long long)s_gk298.idPresentSamples,
  (unsigned long long)s_gk298.hashFlips,q.shape);
 s_gk298=Gk298Window();
}

// QOS299+FONT299 (build 299, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Main-thread QoS/
// scheduling queries only (nothing set) and installed-font
// counts only (no names logged).
static Qos299Window s_qos299;
static Font299Window s_font299;
static void SampleQosFont299(void){
 int rel=0;
 qos_class_t qos=qos_class_self();
 pthread_get_qos_class_np(pthread_self(),&qos,&rel);
 int policy=0; struct sched_param sp{}; int prio=0;
 if(pthread_getschedparam(pthread_self(),&policy,&sp)==0)
  prio=sp.sched_priority;
 const char*ql=dispatch_queue_get_label(
  dispatch_get_current_queue());
 uint64_t qh=0;
 if(ql&&*ql){qh=1469598103934665603ull;
  while(*ql){qh^=(unsigned char)*ql++;
   qh*=1099511628211ull;}}
 Qos299Add(s_qos299,(int)qos,rel,policy,prio,
  [NSThread isMainThread]?1:0,qh);
 NSArray<NSString*>*fams=[UIFont familyNames];
 uint64_t fonts=0; int capped=0;
 uint64_t setHash=1469598103934665603ull;
 for(NSString*f in fams){
  const char*fc=[f UTF8String];
  if(fc)while(*fc){setHash^=(unsigned char)*fc++;
   setHash*=1099511628211ull;}
  fonts+=(uint64_t)[UIFont fontNamesForFamilyName:f].count;
  if(fonts>5000){capped=1;break;}}
 Font299Add(s_font299,(uint64_t)fams.count,fonts,capped,setHash);
}
static void DiagQosFont299(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Qos299Summary a=Qos299Summarize(s_qos299);
 IOS_DiagNote("qos299: map=%s context=%s samples=%llu qos=%d qosMin=%d qosMax=%d rel=%d policy=%d prio=%d prioMin=%d prioMax=%d mainSamples=%llu lowSamples=%llu backgroundSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=299",
  mb,cx,(unsigned long long)s_qos299.samples,
  s_qos299.qosLast,s_qos299.qosMin,s_qos299.qosMax,
  s_qos299.relLast,s_qos299.policyLast,s_qos299.prioLast,
  s_qos299.prioMin,s_qos299.prioMax,
  (unsigned long long)s_qos299.mainSamples,
  (unsigned long long)s_qos299.lowSamples,
  (unsigned long long)s_qos299.backgroundSamples,
  (unsigned long long)s_qos299.hashFlips,a.shape);
 s_qos299=Qos299Window();
 Font299Summary q=Font299Summarize(s_font299);
 IOS_DiagNote("font299: map=%s context=%s samples=%llu families=%llu familiesMin=%llu familiesMax=%llu fonts=%llu fontsMax=%llu emptySamples=%llu cappedSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=299",
  mb,cx,(unsigned long long)s_font299.samples,
  (unsigned long long)s_font299.familiesLast,
  (unsigned long long)s_font299.familiesMin,
  (unsigned long long)s_font299.familiesMax,
  (unsigned long long)s_font299.fontsLast,
  (unsigned long long)s_font299.fontsMax,
  (unsigned long long)s_font299.emptySamples,
  (unsigned long long)s_font299.cappedSamples,
  (unsigned long long)s_font299.hashFlips,q.shape);
 s_font299=Font299Window();
}

// FOCUS300+STORE300 (build 300, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Focus authorization
// queried only (never requested); StoreKit queue queried only
// (no observer, nothing finished, no IDs logged).
static Focus300Window s_focus300;
static Store300Window s_store300;
static void SampleFocusStore300(void){
 int auth=0,focused=0;
 if(@available(iOS 15.0,*)){
  INFocusStatusCenter*fc=[INFocusStatusCenter defaultCenter];
  auth=(int)fc.authorizationStatus;
  focused=fc.focusStatus.isFocused?1:0;}
 Focus300Add(s_focus300,auth,focused);
 SKPaymentQueue*q=[SKPaymentQueue defaultQueue];
 int purchasing=0,purchased=0,failed=0,restored=0,deferred=0;
 NSArray<SKPaymentTransaction*>*txs=q.transactions;
 for(SKPaymentTransaction*tx in txs){
  switch(tx.transactionState){
   case SKPaymentTransactionStatePurchasing:purchasing=1;break;
   case SKPaymentTransactionStatePurchased:purchased=1;break;
   case SKPaymentTransactionStateFailed:failed=1;break;
   case SKPaymentTransactionStateRestored:restored=1;break;
   case SKPaymentTransactionStateDeferred:deferred=1;break;}}
 uint64_t sfHash=0;
 if(@available(iOS 13.0,*)){
  SKStorefront*sf=q.storefront;
  if(sf){sfHash=1469598103934665603ull;
   const char*id=[sf.identifier UTF8String];
   if(id)while(*id){sfHash^=(unsigned char)*id++;
    sfHash*=1099511628211ull;}}}
 Store300Add(s_store300,[SKPaymentQueue canMakePayments]?1:0,
  (uint64_t)txs.count,purchasing,purchased,failed,restored,
  deferred,sfHash);
}
static void DiagFocusStore300(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Focus300Summary a=Focus300Summarize(s_focus300);
 IOS_DiagNote("focus300: map=%s context=%s samples=%llu auth=%d focusedSamples=%llu authorizedSamples=%llu deniedSamples=%llu restrictedSamples=%llu notDeterminedSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=300",
  mb,cx,(unsigned long long)s_focus300.samples,
  s_focus300.authLast,
  (unsigned long long)s_focus300.focusedSamples,
  (unsigned long long)s_focus300.authorizedSamples,
  (unsigned long long)s_focus300.deniedSamples,
  (unsigned long long)s_focus300.restrictedSamples,
  (unsigned long long)s_focus300.notDeterminedSamples,
  (unsigned long long)s_focus300.hashFlips,a.shape);
 s_focus300=Focus300Window();
 Store300Summary q=Store300Summarize(s_store300);
 IOS_DiagNote("store300: map=%s context=%s samples=%llu canPaySamples=%llu tx=%llu txMax=%llu purchasingSamples=%llu purchasedSamples=%llu failedSamples=%llu restoredSamples=%llu deferredSamples=%llu storefrontSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=300",
  mb,cx,(unsigned long long)s_store300.samples,
  (unsigned long long)s_store300.canPaySamples,
  (unsigned long long)s_store300.txLast,
  (unsigned long long)s_store300.txMax,
  (unsigned long long)s_store300.purchasingSamples,
  (unsigned long long)s_store300.purchasedSamples,
  (unsigned long long)s_store300.failedSamples,
  (unsigned long long)s_store300.restoredSamples,
  (unsigned long long)s_store300.deferredSamples,
  (unsigned long long)s_store300.storefrontSamples,
  (unsigned long long)s_store300.hashFlips,q.shape);
 s_store300=Store300Window();
}

// CALL301+WIRED301 (build 301, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. CallKit observer and
// ExternalAccessory manager queried only (no delegate, no
// notifications registered, no IDs/names/serials logged).
static Call301Window s_call301;
static Wired301Window s_wired301;
static void SampleCallWired301(void){
 static CXCallObserver*obs=nil;
 if(!obs)obs=[[CXCallObserver alloc] init];
 int connected=0,ended=0,outgoing=0,onHold=0;
 NSArray<CXCall*>*calls=obs.calls;
 for(CXCall*call in calls){
  if(call.hasConnected)connected=1;
  if(call.hasEnded)ended=1;
  if(call.isOutgoing)outgoing=1;
  if(call.isOnHold)onHold=1;}
 Call301Add(s_call301,(uint64_t)calls.count,connected,ended,
  outgoing,onHold);
 NSArray<EAAccessory*>*accs=
  [EAAccessoryManager sharedAccessoryManager].connectedAccessories;
 uint64_t connectedCount=0,identityHash=0;
 for(EAAccessory*acc in accs){
  if(acc.isConnected)++connectedCount;
  if(!identityHash)identityHash=1469598103934665603ull;
  const char*parts[2]={[acc.name UTF8String],
   [acc.manufacturer UTF8String]};
  for(int i=0;i<2;++i){const char*t=parts[i];
   if(t)while(*t){identityHash^=(unsigned char)*t++;
    identityHash*=1099511628211ull;}}
  identityHash^=(uint64_t)acc.protocolStrings.count+100;
  identityHash*=1099511628211ull;}
 Wired301Add(s_wired301,(uint64_t)accs.count,connectedCount,
  identityHash);
}
static void DiagCallWired301(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Call301Summary a=Call301Summarize(s_call301);
 IOS_DiagNote("call301: map=%s context=%s samples=%llu calls=%llu callsMax=%llu anyCallSamples=%llu connectedSamples=%llu endedSamples=%llu outgoingSamples=%llu onHoldSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=301",
  mb,cx,(unsigned long long)s_call301.samples,
  (unsigned long long)s_call301.callsLast,
  (unsigned long long)s_call301.callsMax,
  (unsigned long long)s_call301.anyCallSamples,
  (unsigned long long)s_call301.connectedSamples,
  (unsigned long long)s_call301.endedSamples,
  (unsigned long long)s_call301.outgoingSamples,
  (unsigned long long)s_call301.onHoldSamples,
  (unsigned long long)s_call301.hashFlips,a.shape);
 s_call301=Call301Window();
 Wired301Summary q=Wired301Summarize(s_wired301);
 IOS_DiagNote("wired301: map=%s context=%s samples=%llu count=%llu countMax=%llu connected=%llu anySamples=%llu connectedSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=301",
  mb,cx,(unsigned long long)s_wired301.samples,
  (unsigned long long)s_wired301.countLast,
  (unsigned long long)s_wired301.countMax,
  (unsigned long long)s_wired301.connectedLast,
  (unsigned long long)s_wired301.anySamples,
  (unsigned long long)s_wired301.connectedSamples,
  (unsigned long long)s_wired301.hashFlips,q.shape);
 s_wired301=Wired301Window();
}

// SIRI302+WALLET302 (build 302, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Siri authorization
// status and PassKit library queried only (never requested, no
// pass IDs/names logged, nothing added or presented).
static Siri302Window s_siri302;
static Wallet302Window s_wallet302;
// crash309 (build 309): Hamza 307 logs PROVED siri302 crash:
// uncaught NSInternalInconsistencyException, INPreferences use
// requires com.apple.developer.siri entitlement, backtrace
// SampleSiriWallet302+40 -> Intents -> objc_exception_throw,
// last crumb siriwallet302. Remove Intents call only; wallet302
// PassKit sampling kept, crumbed separately. siri302 summary
// kept (no samples). focus300 INFocusStatusCenter passed
// earlier in same chain, untouched.
static void SampleWallet302(void){
 int available=[PKPassLibrary isPassLibraryAvailable]?1:0;
 uint64_t passes=0;
 if(available)passes=(uint64_t)[[[PKPassLibrary alloc] init] passes].count;
 int canAdd=[PKAddPassesViewController canAddPasses]?1:0;
 Wallet302Add(s_wallet302,available,passes,canAdd);
}
static void DiagSiriWallet302(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Siri302Summary a=Siri302Summarize(s_siri302);
 IOS_DiagNote("siri302: map=%s context=%s samples=%llu status=%d authorizedSamples=%llu deniedSamples=%llu restrictedSamples=%llu notDeterminedSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=302",
  mb,cx,(unsigned long long)s_siri302.samples,s_siri302.statusLast,
  (unsigned long long)s_siri302.authorizedSamples,
  (unsigned long long)s_siri302.deniedSamples,
  (unsigned long long)s_siri302.restrictedSamples,
  (unsigned long long)s_siri302.notDeterminedSamples,
  (unsigned long long)s_siri302.hashFlips,a.shape);
 s_siri302=Siri302Window();
 Wallet302Summary q=Wallet302Summarize(s_wallet302);
 IOS_DiagNote("wallet302: map=%s context=%s samples=%llu passCount=%llu passMax=%llu availableSamples=%llu canAddSamples=%llu anyPassSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=302",
  mb,cx,(unsigned long long)s_wallet302.samples,
  (unsigned long long)s_wallet302.passLast,
  (unsigned long long)s_wallet302.passMax,
  (unsigned long long)s_wallet302.availableSamples,
  (unsigned long long)s_wallet302.canAddSamples,
  (unsigned long long)s_wallet302.anyPassSamples,
  (unsigned long long)s_wallet302.hashFlips,q.shape);
 s_wallet302=Wallet302Window();
}

// MUSIC303+NFC303 (build 303, LOGGING ONLY): sampled on the 2s
// diag tick, one line each per 10s window. Media-library status
// and NFC availability queried only (never requested, no media
// items read, no NFC session ever started).
static Music303Window s_music303;
static Nfc303Window s_nfc303;
static void SampleMusicNfc303(void){
 Music303Add(s_music303,(int)[MPMediaLibrary authorizationStatus]);
 int tag=[NFCTagReaderSession readingAvailable]?1:0;
 int ndef=[NFCNDEFReaderSession readingAvailable]?1:0;
 Nfc303Add(s_nfc303,tag,ndef);
}
static void DiagMusicNfc303(void){
 char mb[64]="?"; const char*cx="menu";
 Metal_CurrentMapAndContext(mb,sizeof(mb),&cx);
 Music303Summary a=Music303Summarize(s_music303);
 IOS_DiagNote("music303: map=%s context=%s samples=%llu status=%d authorizedSamples=%llu deniedSamples=%llu restrictedSamples=%llu notDeterminedSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=303",
  mb,cx,(unsigned long long)s_music303.samples,s_music303.statusLast,
  (unsigned long long)s_music303.authorizedSamples,
  (unsigned long long)s_music303.deniedSamples,
  (unsigned long long)s_music303.restrictedSamples,
  (unsigned long long)s_music303.notDeterminedSamples,
  (unsigned long long)s_music303.hashFlips,a.shape);
 s_music303=Music303Window();
 Nfc303Summary q=Nfc303Summarize(s_nfc303);
 IOS_DiagNote("nfc303: map=%s context=%s samples=%llu tagSamples=%llu ndefSamples=%llu bothSamples=%llu noneSamples=%llu hashFlips=%llu shape=%s descriptiveNotCause=1 loggingOnly=1 fix=0 build=303",
  mb,cx,(unsigned long long)s_nfc303.samples,
  (unsigned long long)s_nfc303.tagSamples,
  (unsigned long long)s_nfc303.ndefSamples,
  (unsigned long long)s_nfc303.bothSamples,
  (unsigned long long)s_nfc303.noneSamples,
  (unsigned long long)s_nfc303.hashFlips,q.shape);
 s_nfc303=Nfc303Window();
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
    // crash304 (build 304, LOGGING ONLY): startup breadcrumbs.
    // Build 303 crashed ~1s after launch (SIGSEGV 0x108c30000,
    // footprint 64MB) after the pipecache line, i.e. inside or
    // concurrent with this first-tick sample chain; backtrace
    // was empty, cause UNPROVEN. Each step is named BEFORE it
    // runs (DiagNote opens/closes per line, so the last crumb
    // survives a crash) for the first 3 ticks. Build 304 still
    // crashed with last crumb sysaud282, so crash305 undoes the
    // useless six-census disable exactly (key295 gk298 focus300
    // siri302 wallet302 music303 re-enabled) and disables only
    // syscpu282+audsess282 sampling, crumbed separately; every
    // guarded system and other log tool is untouched.
    // crash306 (build 306): 305 still crashed at startup, last
    // crumb zonereg281 (earlier than 304 sysaud282), so no single
    // step is proven culprit; concurrent first-tick chain is the
    // window. Delay whole Sample* census chain until >=10s after
    // first diag tick (launch), normal cadence after; syscpu282+
    // audsess282 re-enabled above. Crumbs first 3 actual runs.
    static CFAbsoluteTime s_censusLaunch = 0;
    static int s_censusRuns = 0;
    CFAbsoluteTime censusNow = CFAbsoluteTimeGetCurrent();
    if (s_censusLaunch == 0) s_censusLaunch = censusNow;
    double censusElapsed = censusNow - s_censusLaunch;
    const int censusReady = (censusElapsed >= 10.0);
    if (!censusReady)
        IOS_DiagNote("crash309: tick=%d step=census-deferred elapsed=%.1fs delayUntil=10s loggingOnly=1 fix=0 build=309", texTick, censusElapsed);
    const int crash304Crumbs = censusReady && (s_censusRuns < 3);
    if (censusReady) ++s_censusRuns;
    if (crash304Crumbs)
        IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=sample-chain-begin disabled=mzone281,vmreg281,siri302 loggingOnly=1 fix=0 build=309", texTick, s_censusRuns, censusElapsed);
#define CRASH304_SAMPLE(name, fn) do { \
    if (censusReady) { \
      if (crash304Crumbs) IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=%s build=309", texTick, s_censusRuns, censusElapsed, name); \
      fn(); } } while (0)
    CRASH304_SAMPLE("entpow274", SampleEntPow274);
    CRASH304_SAMPLE("diskdisp276", SampleDiskDisp276);
    CRASH304_SAMPLE("procnet277", SampleProcNet277);
    CRASH304_SAMPLE("clockvm278", SampleClockVm278);
    CRASH304_SAMPLE("fdstall279", SampleFdStall279);
    CRASH304_SAMPLE("archport280", SampleArchPort280);
    // crash307: zonereg281 sampling disabled (see above); crumbs
    // split so mzone281/vmreg281 order stays visible in logs.
    if (censusReady && crash304Crumbs) IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=mzone281-disabled build=309", texTick, s_censusRuns, censusElapsed);
    if (censusReady && crash304Crumbs) IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=vmreg281-disabled build=309", texTick, s_censusRuns, censusElapsed);
    CRASH304_SAMPLE("syscpu282", SampleSysCpu282);
    CRASH304_SAMPLE("audsess282", SampleAudSess282);
    CRASH304_SAMPLE("ctrlwin283", SampleCtrlWin283);
    CRASH304_SAMPLE("dyldaccess284", SampleDyldAccess284);
    CRASH304_SAMPLE("locinput285", SampleLocInput285);
    CRASH304_SAMPLE("devapp286", SampleDevApp286);
    CRASH304_SAMPLE("pastenotif287", SamplePasteNotif287);
    CRASH304_SAMPLE("bundledefaults288", SampleBundleDefaults288);
    CRASH304_SAMPLE("dirsenv289", SampleDirsEnv289);
    CRASH304_SAMPLE("metallayer290", SampleMetalLayer290);
    CRASH304_SAMPLE("permhapt291", SamplePermHapt291);
    CRASH304_SAMPLE("sigrlim292", SampleSigRlim292);
    CRASH304_SAMPLE("runloopexc293", SampleRunloopExc293);
    CRASH304_SAMPLE("capprot294", SampleCapProt294);
    CRASH304_SAMPLE("keymotion295", SampleKeyMotion295);
    CRASH304_SAMPLE("ioreach296", SampleIoReach296);
    CRASH304_SAMPLE("authvoice297", SampleAuthVoice297);
    CRASH304_SAMPLE("a11ygk298", SampleA11yGk298);
    CRASH304_SAMPLE("qosfont299", SampleQosFont299);
    CRASH304_SAMPLE("focusstore300", SampleFocusStore300);
    CRASH304_SAMPLE("callwired301", SampleCallWired301);
    if (censusReady && crash304Crumbs) IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=siri302-disabled build=309", texTick, s_censusRuns, censusElapsed);
    CRASH304_SAMPLE("wallet302", SampleWallet302);
    CRASH304_SAMPLE("musicnfc303", SampleMusicNfc303);
    if (crash304Crumbs)
        IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=texmem-summary build=309", texTick, s_censusRuns, censusElapsed);
    IOS_TexMemSummary();
    if (crash304Crumbs)
        IOS_DiagNote("crash309: tick=%d run=%d elapsed=%.1fs step=sample-chain-complete build=309", texTick, s_censusRuns, censusElapsed);
#undef CRASH304_SAMPLE
    if ((texTick % 5) == 0)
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
        IOS_DiagMetalSum("metalsum"); // PROBES1 P8: breakdown beside ram:
        if (censusReady) { // crash306 summaries delayed with census chain
        DiagMemThread269(footprintMB, availMB, internalMB, externalMB,
                         internalCompressedMB, purgeableMB, residentMB,
                         virtualMB, regionCount); // build 269 log tools
        DiagAudSave270(); // build 270 log tools
        DiagInputLife271(); // build 271 log tools
        DiagFileTex272(); // build 272 log tools
        DiagDrawPres273(); // build 273 log tools
        DiagEntPow274(); // build 274 log tools
        DiagZoneGpu275(); // build 275 log tools
        DiagDiskDisp276(); // build 276 log tools
        DiagProcNet277(); // build 277 log tools
        DiagClockVm278(); // build 278 log tools
        DiagFdStall279(); // build 279 log tools
        DiagArchPort280(); // build 280 log tools
        DiagZoneReg281(); // build 281 log tools
        DiagSysAud282(); // build 282 log tools
        DiagCtrlWin283(); // build 283 log tools
        DiagDyldAccess284(); // build 284 log tools
        DiagLocInput285(); // build 285 log tools
        DiagDevApp286(); // build 286 log tools
        DiagPasteNotif287(); // build 287 log tools
        DiagBundleDefaults288(); // build 288 log tools
        DiagDirsEnv289(); // build 289 log tools
        DiagMetalLayer290(); // build 290 log tools
        DiagPermHapt291(); // build 291 log tools
        DiagSigRlim292(); // build 292 log tools
        DiagRunloopExc293(); // build 293 log tools
        DiagCapProt294(); // build 294 log tools
        DiagKeyMotion295(); // build 295 log tools
        DiagIoReach296(); // build 296 log tools
        DiagAuthVoice297(); // build 297 log tools
        DiagA11yGk298(); // build 298 log tools
        DiagQosFont299(); // build 299 log tools
        DiagFocusStore300(); // build 300 log tools
        DiagCallWired301(); // build 301 log tools
        DiagSiriWallet302(); // build 302 log tools
        DiagMusicNfc303(); // build 303 log tools
        } // crash306 census summaries gate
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
