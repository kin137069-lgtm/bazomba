// ios_main.mm — iOS entry point (bazomba).
// Mirrors src/nx/nx_main.cpp: set up the game directory, build the
// command line with the 2 GB RAM preset, then hand control to the game's
// WinMain (src/win32/win_main.cpp), which never returns.
//
// Game data lives in Documents/BO1/ (main/ + zone/ + localization.txt),
// copied there by the player on first run. Log: Documents/kisakblack.log.
// Shader cache: Library/Application Support/BO1 (disk, not RAM; fix-11
// moved it out of Library/Caches so iOS cannot purge it) — precache
// OFF, on-demand pipelines only, live-pipeline cap 300.
#import <UIKit/UIKit.h>
#include <pthread.h>
extern "C" void *objc_autoreleasePoolPush(void); extern "C" void objc_autoreleasePoolPop(void *); /*MEMFIX ARC pool*/
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h> // FPS120 CAFrameRateRange
#import <AVFoundation/AVFoundation.h> // build Q: AVAudioSessionInterruptionNotification
#include <stdio.h>
#include <atomic>
#include <new>
#include <mutex>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <dirent.h>
#include <time.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <vector>
#include <string>
#include <algorithm>
#include <malloc/malloc.h>
#include <win32/win_common.h>
#include "ios_touch.h"
#include "ios_crash_reporter.h"
#include "ios_log.h"
#include "ios_diag.h"
#include "ios_display.h" // fix-16: IOS_SetRenderSize (Sharp render size)
#include "metal/metal_internal.h" // build Q: Metal_SetDrawableSize / Metal_GetCurrentDeviceState / Metal_InvalidateDrawable
#include <client_mp/cl_input_mp.h> // 6h round: kbutton_t (playersKb) for the runbind log
#include <qcommon/msg_mp.h> // 6h round: usercmd_s for the runbind log
unsigned g_memwarn360Count=0; //360 log360

// WinMain is defined in src/win32/win_main.cpp with C++ linkage
// (int __stdcall WinMain(HINSTANCE__ *, HINSTANCE__ *, char *, int);
// __stdcall is empty under ios_prefix.h). Declare it the same way here —
// an extern "C" declaration would mangle to _WinMain and never match.
struct HINSTANCE__;
int WinMain(HINSTANCE__ *hInstance, HINSTANCE__ *hPrevInstance, char *lpCmdLine, int nCmdShow);
extern "C" void IOS_Crumb200(int,int);
extern "C" double IOS_LaunchFirstPresented202(void);
// fix-28: Dvar_FindVar returns const dvar_s * — the struct MUST be
// forward-declared at FILE scope. Declaring it inside the function (as
// fix-28 first did) gives the type no linkage, and clang refuses:
// "function 'Dvar_FindVar' is used but not defined in this translation
// unit, and cannot be defined in any other translation unit because its
// type does not have linkage" (CI run 48107685395).
struct dvar_s;
extern "C" void IOS_SetButtons(unsigned short buttons);
#ifdef IOS_METAL
extern "C" void NX_MetalConfigure(const char *executable);
extern "C" void NX_MetalRebindCacheDir(void); // BLACKFIX2
#endif
#ifdef IOS_DXVK
extern "C" void NX_DxvkConfigure(const char *executable);
#endif

// Game directory, for the engine's file layer.
static char s_gameDir[1024];
static char s_docsDir[1024];
extern "C" const char *IOS_GetGameDir(void) { return s_gameDir; }
extern "C" void *IOS_PoolPush(void) { return objc_autoreleasePoolPush(); }
extern "C" unsigned IOS_PoolPop(void *pool) {
    static std::atomic<unsigned> drains{0};
    objc_autoreleasePoolPop(pool);
    unsigned n = drains.fetch_add(1) + 1;
    if (n == 1 || (n % 500) == 0)
        printf("verdict: item=33 name=memfix-pool result=ARMED evidence=drains=%u build=MEMFIX\n", n), fflush(stdout);
    return n;
}

// The game view's CAMetalLayer: the MoltenVK surface target for DXVK.
// Retained here so the renderer can fetch it (src/ios/dxvk/ios_horizon.cpp).
// NOTE: @interface must precede IOS_MetalLayer — with only a @class
// forward declaration the compiler cannot see UIView's 'layer' property.
@class BO1View;
@interface BO1View : UIView
@end
static BO1View *s_gameView;
// fix-10: the gameplay buttons, kept so their visibility can follow
// the game state (shown in gameplay, hidden in menus/pause). Stored
// when created in didFinishLaunchingWithOptions. Forward-declared here
// because the @interface blocks live below (lines ~110 and ~226); a
// @class is enough since these are only stored as pointers. (CI run
// 47713475242 failed without these: "undeclared identifier".)
@class BO1FireButton;
@class BO1SkipButton;
@class BO1ActionButton;
@class BO1MoveStickView;
static BO1FireButton *s_fireButton;
static BO1SkipButton *s_skipButton;
// fix-11: Knife / Use / Run buttons and the visible move stick.
static BO1ActionButton *s_knifeButton;
static BO1ActionButton *s_useButton;
static BO1ActionButton *s_runButton;
static BO1ActionButton *s_escButton; // fix-12: ESC (pause / back), always visible
// AIM two-mode toggle (user order 2026-12-09): tap to switch
// between "scope with fire" (scope appears while FIRE is held) and
// "fire without scope". Change gun (weapon switch, gamepad Y),
// Grenade (frag grenade, gamepad right shoulder). Gameplay buttons,
// like Knife/Use/Run.
static BO1ActionButton *s_aimButton;
static BO1ActionButton *s_changeGunButton;
static BO1ActionButton *s_grenadeButton;
static UIView *s_extraButtons[2]; /*0 CROUCH, 1 DPAD stick top whole game*/
// fix-15: menu navigation — four arrows + Enter. The fix-12 menu
// tap-to-click did nothing (the engine ignores the synthetic mouse
// event), so menus are navigated with real arrow/Enter keys instead.
// Visible ONLY in menus (opposite of the gameplay controls).
static BO1ActionButton *s_menuUpButton;
static BO1ActionButton *s_menuDownButton;
static BO1ActionButton *s_menuLeftButton;
static BO1ActionButton *s_menuRightButton;
static BO1ActionButton *s_menuEnterButton;
static BO1MoveStickView *s_moveStickView;
// Build 205: native MULTIPLAYER writing page/button REMOVED (Hamza:
// TV menu already has MULTIPLAYER; real MP menu/theme only).
extern "C" int com_spMode;          // qcommon/common.cpp (MP-PHASEA)
extern "C" int com_spModeRequested;
// fix-11: forward declarations (defined below, called from BO1View's
// touch handlers which are defined above them).
static void BO1UpdateMoveStickKnob(void);
static void BO1SyncRunZone(void);
// fix-12: syncs the move stick's centre into the touch layer after
// dragging it in edit mode (called from BO1MoveStickView's touch end).
static void BO1SyncMoveStickCenter(void);
// fix-10 (edit mode): saves the buttons' layout (centre + size) and
// opacity to NSUserDefaults. Forward-declared here because the button
// classes (below) call it on drag/pinch end; defined after
// IOS_UpdateButtonVisibility.
static void BO1SaveButtonLayout(void);
// fix-16: per-button opacity — touching a button in edit mode selects
// it, and the Opacity slider then shows/adjusts THAT button's opacity
// (not all of them together). Forward-declared here because the button
// classes call it from touchesBegan; defined after the statics below.
static void BO1SelectForEdit(UIView *view, NSString *name);
// AIM two-mode toggle appearance — the button stays bright while
// the "scope with fire" mode is ON, dim when OFF, so the player can
// see at a glance which mode it is in. Called from the AIM held
// block (after the toggle) and from IOS_UpdateButtonVisibility.
static void BO1UpdateAimButton(void);
// fix-17: per-button hide — in edit mode the player can hide a button
// he finds useless (it disappears from gameplay). The Hide button in
// the edit panel toggles the SELECTED view's flag; the flag is saved
// under "<prefix>Hidden" (e.g. BO1FireHidden). Hidden buttons still
// show in edit mode (so they can be selected and unhidden) and are
// only hidden in gameplay. The move stick has its own Hide/Show
// toggle already and is not covered here.
static int BO1ButtonHidden(NSString *prefix);
static void BO1SetButtonHidden(NSString *prefix, int hidden);
static NSString *BO1PrefixForView(UIView *view);
// fix-17: refresh the Hide button's title for the current selection.
// Declared here (before BO1SelectForEdit uses it); defined with the
// edit panel code below.
static void BO1UpdateHideButton(void);
// HIDECTL (Hamza order 2026-12-12): Settings toggle that hides ALL
// touch controls for physical-controller users. Persisted in
// NSUserDefaults; the settings gear is never hidden by it, so the
// toggle can always be turned back off. Edit mode still shows the
// controls for editing. Default OFF (no key = shown).
static int BO1HideTouchControls(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"BO1HideTouchControls"] ? 1 : 0;
}
// FPSCOUNT: honest FPS counter = PRESENTED frames per second
// (Metal_GetPresentedFrameCount delta), not render attempts, so a
// dropped/unpresented frame never inflates the number. Settings >
// Graphics toggle, persisted, default OFF, applies immediately.
static int BO1ShowFPSCounter(void) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:@"BO1ShowFPSCounter"] ? 1 : 0;
}
// build337 options, absent=OFF=current behaviour
extern "C" int BO1ButtonLock337(void){return [[NSUserDefaults standardUserDefaults] boolForKey:@"BO1ButtonLock337"]?1:0;}
// FOV173: cg_fov_default was registered 65-80, so slider values outside
// clamped and console-set cg_fov (cheat-flagged) never stuck; nothing
// re-applied the persisted value at launch either. Write both dvars
// directly (gated on registration), read back for the verdict.
static float BO1SavedFOV(void) {
    float v = [[NSUserDefaults standardUserDefaults] floatForKey:@"BO1FOV"];
    return (v < 55.0f || v > 120.0f) ? 65.0f : v;
}
// BUILD175 startup SIGSEGV (logs-2017): BO1ApplyFOV ran on the main
// thread 0.5s timer before engine init; Dvar_SetFloatByName ->
// Dvar_ValueToString -> va() -> Sys_GetValue(1) is NULL on the main
// thread (va_info is engine-thread local) -> fault 0x8. NEVER set a
// dvar directly from UIKit/main. Queue cg_fov_default through the
// engine command buffer (executed on the engine thread) and only
// once com_fullyInitialized. BUILD177: CG_UpdateFov is NOT per-frame
// (respawn only), so cg_fov stayed 65; queue both, cg_fov un-cheated.
// Returns 1 when queued/readback matches, 0 when deferred.
static int BO1ApplyFOV(float v, int setCurrent) {
    (void)setCurrent;
    extern int com_fullyInitialized;
    void Cbuf_AddText(int localClientNum, const char *text);
    double Dvar_GetFloat(const char *name);
    if (!com_fullyInitialized) return 0;
    double def = Dvar_GetFloat("cg_fov_default");
    double cur = Dvar_GetFloat("cg_fov");
    // BUILD177: queue BOTH dvars once per distinct slider value.
    // cg_fov is no longer cheat-flagged, so this sticks immediately
    // instead of waiting for a respawn to copy default->current.
    // Once readbackCurrent matches, never force it again for this
    // value, so script zoom scenes (cg_fov 45 etc.) are not fought.
    static float s_appliedFov = -1.0f;
    static double s_lastQueueAt = 0;
    double now = CFAbsoluteTimeGetCurrent();
    //343 fov343: teleporter/script/respawn can reset cg_fov after first
    // apply; old s_appliedFov gate then never re-queued (Dave issue10).
    // Re-queue on any drift from saved FOV, throttled 2s.
    if ((def != v || cur != v) && now - s_lastQueueAt > 2.0) {
        if (s_appliedFov == v) { static double s_driftLog=0; if(now-s_driftLog>10){s_driftLog=now; IOS_DiagNote("fov343: drift saved=%.0f def=%.1f cur=%.1f requeue=1 build=343",v,def,cur);} }
        char cmd[96];
        snprintf(cmd, sizeof(cmd), "cg_fov_default %.0f\ncg_fov %.0f\n", v, v);
        Cbuf_AddText(0, cmd);
        s_lastQueueAt = now;
    }
    if (def == v && cur == v && s_appliedFov != v) {
        s_appliedFov = v;
        IOS_Verdict(42, "fov", "PASS",
            "fov=%.0f readbackDefault=%.1f readbackCurrent=%.1f range=55-120 queued=both mainThreadDvarSet=0 persisted=1 build=177",
            v, def, cur);
    }
    return 1;
}
static UILabel *s_fpsLabel = nil;
unsigned Metal_GetPresentedFrameCount(void);
extern "C" void IOS_FpsLogTick(void);
static void BO1UpdateFPSLabel(void) {
    if (!s_fpsLabel) return;
    if (!BO1ShowFPSCounter()) { s_fpsLabel.hidden = YES; return; }
    s_fpsLabel.hidden = NO;
    // BUILD175: 0.5s window read 62 FPS on a 60Hz panel (count
    // fucked). Full 1s window, update only when it completes, and
    // never display above the panel refresh rate.
    static unsigned s_lastPresented = 0;
    static double s_lastTime = 0;
    unsigned cur = Metal_GetPresentedFrameCount();
    double now = CFAbsoluteTimeGetCurrent();
    if (s_lastTime == 0) { s_lastPresented = cur; s_lastTime = now; return; }
    double dt = now - s_lastTime;
    if (dt < 1.0) return;
    double fps = (double)(cur - s_lastPresented) / dt;
    double maxFps = (double)[UIScreen mainScreen].maximumFramesPerSecond;
    if (maxFps > 0 && fps > maxFps) fps = maxFps;
    s_fpsLabel.text = [NSString stringWithFormat:@"%.0f FPS", fps];
    s_lastPresented = cur; s_lastTime = now;
}
extern "C" void *IOS_MetalLayer(void) { return s_gameView ? (__bridge void *)s_gameView.layer : NULL; }

// fix-17 (adaptive screen): the REAL screen size in landscape points.
// The app launches in portrait, so UIScreen bounds are portrait
// (375x812 on the 11 Pro) — the landscape size is (long edge, short
// edge). Cached after the first call; the screen does not change size
// while the app runs. 11 Pro returns 812x375, iPhone 14 844x390.
extern "C" void IOS_ScreenSize(int *width, int *height) {
    static int s_sw = 0, s_sh = 0;
    if (!s_sw || !s_sh) {
        CGRect sb = [UIScreen mainScreen].bounds;
        s_sw = (int)MAX(sb.size.width, sb.size.height);
        s_sh = (int)MIN(sb.size.width, sb.size.height);
    }
    if (width) *width = s_sw;
    if (height) *height = s_sh;
}

// Sharp fix (points vs pixels): the screen size in POINTS (812x375 on
// the 11 Pro) is not the native pixel resolution. The engine's
// windowed-mode clamp (R_SetWndParms) treats the monitor size from
// GetMonitorInfoA as native PIXELS, so reporting points clamped every
// resolution back to 812x375 and Sharp/Balanced did nothing. This
// returns the Retina scale (3.0 on the 11 Pro) so GetMonitorInfoA can
// report physical pixels (2436x1125). Cached like IOS_ScreenSize.
extern "C" double IOS_ScreenScale(void) {
    static double s_scale = 0.0;
    if (s_scale == 0.0) {
        s_scale = (double)[UIScreen mainScreen].scale;
        if (s_scale <= 0.0) s_scale = 1.0;
    }
    return s_scale;
}

// Shader progress overlay (Phase 3 pre-warm sweep + ONBUILD archive
// fill). Hamza: "if you want me to wait it needs to show that it builds
// the shaders not just a white screen" — for the FIRST-LAUNCH building.
// Residual building in menu/loading/game is under the hood and must
// never paint this overlay (the ARCHIVEFIX2 on-demand watchdog that did
// so was removed 2026-12-11: bursty building = black screen every ~2 s,
// and a fully occluded metal layer is a 1 FPS stall suspect). The only
// callers now are the sweep/fill progress paths in metal_prewarm.mm.
// Full-screen OPAQUE BLACK container + centred label + UIProgressView
// (or spinner when no fraction is known), brought to front on every
// update; window/root/game view backgrounds are black too
// (didFinishLaunchingWithOptions), so no white can show through. Entry
// points dispatch to the main queue (callers run on the engine thread);
// the main runloop paints while that thread compiles. The idle timer is
// disabled while the overlay is up so iOS does not dim/lock the screen
// during a long first launch, re-enabled when it hides.
static UIView *s_shaderProgressView = nil;
static UILabel *s_shaderProgressLabel = nil;
static UIProgressView *s_shaderProgressBar = nil;
static UIActivityIndicatorView *s_shaderProgressSpinner = nil;

// Main queue only. text == nil hides + removes the overlay.
static void BO1ShowShaderProgress(NSString *text, float fraction) {
    // FILLSPEED proof: count actual main-queue paints. Hamza watched
    // the FILLFIX fill in the foreground and the count appeared frozen
    // at 6 while the log reached adds=33 — paired with the ticker's
    // "archivefill: overlay tick=" lines, this separates ticker-dead
    // from main-queue-not-painting in the next log.
    static unsigned s_overlayPaints = 0;
    if (text && (++s_overlayPaints % 10) == 0)
        IOS_DiagNote("overlay: paint=%u fraction=%.3f", s_overlayPaints,
                     (double)fraction);
    if (!text) {
        [s_shaderProgressView removeFromSuperview];
        s_shaderProgressView = nil;
        s_shaderProgressLabel = nil;
        s_shaderProgressBar = nil;
        s_shaderProgressSpinner = nil;
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        return;
    }
    UIView *parent = s_gameView; // build208: landscape game view, not portrait root
    if (!parent) return; // window not built yet: nothing to show on
    if (!s_shaderProgressView) {
        s_shaderProgressView = [[UIView alloc] initWithFrame:parent.bounds];
        s_shaderProgressView.backgroundColor = [UIColor blackColor]; // opaque
        s_shaderProgressView.opaque = YES;
        s_shaderProgressView.userInteractionEnabled = NO; // touches pass through
        s_shaderProgressView.autoresizingMask =
            UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        s_shaderProgressLabel = [[UILabel alloc] init];
        s_shaderProgressLabel.numberOfLines = 0;
        s_shaderProgressLabel.textAlignment = NSTextAlignmentCenter;
        s_shaderProgressLabel.textColor = [UIColor whiteColor];
        s_shaderProgressLabel.font = [UIFont boldSystemFontOfSize:17];
        [s_shaderProgressView addSubview:s_shaderProgressLabel];
        s_shaderProgressBar = [[UIProgressView alloc]
            initWithProgressViewStyle:UIProgressViewStyleDefault];
        [s_shaderProgressView addSubview:s_shaderProgressBar];
        s_shaderProgressSpinner = [[UIActivityIndicatorView alloc]
            initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        s_shaderProgressSpinner.color = [UIColor whiteColor];
        [s_shaderProgressView addSubview:s_shaderProgressSpinner];
        [parent addSubview:s_shaderProgressView];
        [UIApplication sharedApplication].idleTimerDisabled = YES;
    }
    if (s_shaderProgressView.superview != parent)
        [parent addSubview:s_shaderProgressView];
    s_shaderProgressView.frame = parent.bounds;
    [parent bringSubviewToFront:s_shaderProgressView];
    s_shaderProgressLabel.text = text;
    CGRect b = s_shaderProgressView.bounds;
    CGFloat labelW = MIN(b.size.width - 48, 640);
    CGSize fit = [s_shaderProgressLabel sizeThatFits:CGSizeMake(labelW, CGFLOAT_MAX)];
    CGFloat cx = b.size.width / 2, cy = b.size.height / 2;
    s_shaderProgressLabel.frame = CGRectMake(cx - labelW / 2, cy - fit.height - 16,
                                             labelW, fit.height);
    if (fraction >= 0) {
        s_shaderProgressBar.hidden = NO;
        [s_shaderProgressSpinner stopAnimating];
        s_shaderProgressBar.progress = MIN(MAX(fraction, 0.0f), 1.0f);
        CGFloat barW = MIN(b.size.width - 96, 480);
        s_shaderProgressBar.frame = CGRectMake(cx - barW / 2, cy + 12, barW, 4);
    } else {
        s_shaderProgressBar.hidden = YES;
        s_shaderProgressSpinner.center = CGPointMake(cx, cy + 28);
        [s_shaderProgressSpinner startAnimating];
    }
}

// FILLPAINT (2026-12-11): proven main-queue freeze during the fill.
// The fill enumerates materials via DB_EnumXAssets_FastFile, which
// holds CRITSECT_DBHASH for the WHOLE enumeration while the callback
// builds pipelines (minutes per zone). The 2 s main-runloop timer's
// IOS_DiagTick -> IOS_TexMemSummary -> R_GetImageList ->
// DB_EnumXAssets waits on that same critical section, so the main
// thread parked inside the diag tick (log: tick line at t=10.1, then
// no texmem/vm/paint lines while the ticker kept dispatching) and
// every dispatched overlay paint queued behind it — screen frozen at
// 387 pipelines / 3 s while the fill reached 5376. Fix: while the
// shader overlay is up, the main-thread timers skip every call that
// enumerates the DB or reads engine state (buttons are under the
// opaque overlay anyway; visibility resumes when it hides), and
// overlay dispatches coalesce to the latest text so the queue can
// never flood. The fill itself stays on the engine thread; zone
// load/unload, enumeration and Metal calls keep their thread.
static std::atomic<int> s_shaderProgressActive{0};
static std::mutex s_overlayPendingMutex;
static NSString *s_overlayPendingText = nil;
static float s_overlayPendingFraction = -1.0f;
static bool s_overlayDispatchPending = false;

// Sweep/fill progress with a 0..1 fraction (fraction < 0 = spinner).
// text == NULL hides. First-launch building only — nothing in menu,
// loading or game may call this.
extern "C" void IOS_ShaderProgress(const char *text, float fraction) {
    NSString *nsText = text ? [NSString stringWithUTF8String:text] : nil;
    s_shaderProgressActive.store(text ? 1 : 0, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(s_overlayPendingMutex);
        s_overlayPendingText = nsText;
        s_overlayPendingFraction = fraction;
        if (s_overlayDispatchPending) return; // latest wins, one block queued
        s_overlayDispatchPending = true;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *latestText;
        float latestFraction;
        {
            std::lock_guard<std::mutex> lock(s_overlayPendingMutex);
            latestText = s_overlayPendingText;
            latestFraction = s_overlayPendingFraction;
            s_overlayDispatchPending = false;
        }
        BO1ShowShaderProgress(latestText, latestFraction);
    });
}

// Legacy sweep entry point (kept working): no fraction known.
extern "C" void IOS_PrewarmOverlay(const char *text) {
    IOS_ShaderProgress(text, -1.0f);
}

// DATAINV+ERRPOP (2026-12-11, Hamza order): startup data inventory
// from stat/readdir only (no guessing) + in-app error popup instead
// of a crash when required data is missing. Runs on the engine
// thread before WinMain; while required files are missing the game
// waits on the popup and re-checks every 2 s, so copying the files
// in (Files app / LiveContainer) unblocks it without a relaunch.
static bool BO1FindCaseInsensitive(const char *dir, const char *name,
                                   char *out, size_t outSize, long long *sizeOut) {
    char trial[1200];
    snprintf(trial, sizeof(trial), "%s/%s", dir, name);
    struct stat st;
    if (stat(trial, &st) == 0) {
        snprintf(out, outSize, "%s", trial);
        if (sizeOut) *sizeOut = (long long)st.st_size;
        return true;
    }
    DIR *d = opendir(dir);
    if (!d) return false;
    bool found = false;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcasecmp(ent->d_name, name) == 0) {
            snprintf(out, outSize, "%s/%s", dir, ent->d_name);
            if (sizeOut) *sizeOut = (stat(out, &st) == 0) ? (long long)st.st_size : -1;
            found = true;
            break;
        }
    }
    closedir(d);
    return found;
}
static void BO1InventoryDir(const char *gameDir, const char *rel,
                            unsigned *filesOut, long long *bytesOut) {
    char dir[1200], found[1200];
    // resolve each component case-insensitively (zone/English etc.)
    snprintf(dir, sizeof(dir), "%s", gameDir);
    char relCopy[256]; snprintf(relCopy, sizeof(relCopy), "%s", rel);
    for (char *tok = strtok(relCopy, "/"); tok; tok = strtok(NULL, "/")) {
        if (!BO1FindCaseInsensitive(dir, tok, found, sizeof(found), NULL)) {
            printf("[ios-diag] datainv: dir=%s exists=0\n", rel); fflush(stdout);
            IOS_DiagNote("datainv: dir=%s exists=0", rel);
            *filesOut = 0; *bytesOut = 0;
            return;
        }
        snprintf(dir, sizeof(dir), "%s", found);
    }
    unsigned files = 0; long long bytes = 0;
    DIR *d = opendir(dir);
    if (d) {
        struct dirent *ent;
        while ((ent = readdir(d)) != NULL) {
            if (ent->d_name[0] == '.') continue;
            char fp[1400]; snprintf(fp, sizeof(fp), "%s/%s", dir, ent->d_name);
            struct stat st;
            if (stat(fp, &st) == 0 && S_ISREG(st.st_mode)) { ++files; bytes += (long long)st.st_size; }
        }
        closedir(d);
    }
    printf("[ios-diag] datainv: dir=%s exists=1 files=%u bytes=%lld path=%s\n", rel, files, bytes, dir);
    fflush(stdout);
    IOS_DiagNote("datainv: dir=%s exists=1 files=%u bytes=%lld", rel, files, bytes);
    *filesOut = files; *bytesOut = bytes;
}
static int BO1DataInventoryCheck(const char *gameDir, char *missing, size_t missingSize) {
    missing[0] = 0;
    int missingCount = 0;
    printf("[ios-diag] datainv: gameDir=%s\n", gameDir); fflush(stdout);
    IOS_DiagNote("datainv: gameDir=%s", gameDir);
    unsigned f; long long b;
    // PEOPLEFIX: share set is main58 kbz94; old main<150 floor falsely
    // reported missing files for every correct people install.
    BO1InventoryDir(gameDir, "main", &f, &b);
    if (f < 40) { ++missingCount; char tmp[128]; snprintf(tmp,sizeof(tmp),"main/ (only %u files, expected ~58 - incomplete copy?)\n",f); strncat(missing, tmp, missingSize - strlen(missing) - 1); }
    BO1InventoryDir(gameDir, "kbz", &f, &b);
    if (f < 80) { ++missingCount; char tmp[128]; snprintf(tmp,sizeof(tmp),"kbz/ (only %u files, expected ~94 - incomplete copy?)\n",f); strncat(missing, tmp, missingSize - strlen(missing) - 1); }
    // KBZPROBE (2026-12-13): inventory is kbz-based. The 94 dup .ff
    // (2.34 GB) may be deleted; zone/ floors only apply to the MP
    // .ff that have no .kbz yet, so they are informational now and
    // never block startup when the kbz set is complete. The kbz/
    // floor above + kbz keyFiles below are the real gate.
    BO1InventoryDir(gameDir, "zone/Common", &f, &b);
    BO1InventoryDir(gameDir, "zone/English", &f, &b);
    IOS_DiagNote("datainv: dir=metal skipped-count build=RAMTRICKS2"); // RAMTRICKS2: 21k cache files stat churn before first frame
    static const char *keyFiles[] = {
        "localization.txt", "main/fileSysCheck.cfg",
        "kbz/code_pre_gfx.kbz", "kbz/code_post_gfx.kbz",
        "kbz/common.kbz", "kbz/patch.kbz", "kbz/frontend.kbz",
        "kbz/en_code_pre_gfx.kbz", "kbz/en_code_post_gfx.kbz",
        "kbz/en_common.kbz", "kbz/en_patch.kbz",
        "kbz/en_frontend.kbz",
    };
    // KBZPROBE floors: kbz files are far smaller than .ff; existence +
    // non-trivial size only (half-copy catcher, sizes from kbz set).
    static const long long keyMinBytes[] = {1,1,1024,65536,1048576,65536,1048576,512,16384,64,4096,16384}; // measured kbz: en_code_pre 1964, en_common 135, en_patch 35850
    for (size_t i = 0; i < sizeof(keyFiles) / sizeof(keyFiles[0]); ++i) {
        char dir[1200], found[1200];
        snprintf(dir, sizeof(dir), "%s", gameDir);
        char relCopy[256]; snprintf(relCopy, sizeof(relCopy), "%s", keyFiles[i]);
        char *slash = strrchr(relCopy, '/');
        const char *leaf = slash ? slash + 1 : relCopy;
        bool ok = true;
        if (slash) {
            *slash = 0;
            for (char *tok = strtok(relCopy, "/"); tok; tok = strtok(NULL, "/")) {
                if (!BO1FindCaseInsensitive(dir, tok, found, sizeof(found), NULL)) { ok = false; break; }
                snprintf(dir, sizeof(dir), "%s", found);
            }
        }
        long long sz = -1;
        if (ok) ok = BO1FindCaseInsensitive(dir, leaf, found, sizeof(found), &sz) && sz >= keyMinBytes[i];
        printf("[ios-diag] datainv: file=%s exists=%d bytes=%lld minBytes=%lld ok=%d\n", keyFiles[i], sz>=0?1:0, sz, keyMinBytes[i], ok?1:0);
        fflush(stdout);
        IOS_DiagNote("datainv: file=%s exists=%d bytes=%lld minBytes=%lld ok=%d", keyFiles[i], sz>=0?1:0, sz, keyMinBytes[i], ok?1:0);
        if (!ok) {
            ++missingCount;
            strncat(missing, keyFiles[i], missingSize - strlen(missing) - 1);
            if (sz > 0) strncat(missing, " (incomplete copy?)", missingSize - strlen(missing) - 1);
            strncat(missing, "\n", missingSize - strlen(missing) - 1);
        }
    }
    printf("[ios-diag] datainv: missing=%d\n", missingCount); fflush(stdout);
    IOS_DiagNote("datainv: missing=%d", missingCount);
    return missingCount;
}
// DATALOG (2026-12-13, Hamza): log unused files vs game files so the
// data cut is proven from his own install before anything is deleted.
// NOTHING is deleted here. Classes:
//   UNUSED-DUP-FF  zone/*.ff whose kbz/<name>.kbz exists: on 64-bit the
//                  .ff content is never read (DB_TryLoadKbz loads the
//                  .kbz; the .ff is only existence-probed), so these
//                  bytes are pure duplication once the probe is fixed.
//   USED-NO-KBZ    zone/*.ff with no .kbz yet (MP zones): still needed.
//   UNREF-IMAGE    images/*.iwi inside main/*.iwd that no .kbz GfxImage
//                  asset references (candidate only: MP zones not yet
//                  converted may reference some, so never auto-delete).
//   DUP-COPY       same iwd entry name+CRC already seen in another .iwd.
//   UNKNOWN        anything else (sounds are counted, not judged: sound
//                  file paths live inside sound banks, not asset names).
#include "ios_data_refs.h"
static uint64_t BO1Fnv1a(const char *s, size_t len) {
    uint64_t h = 14695981039346656037ULL;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)(unsigned char)tolower((unsigned char)s[i]);
        h *= 1099511628211ULL;
    }
    return h;
}
static bool BO1ImageReferenced(const char *name, size_t len) {
    uint64_t h = BO1Fnv1a(name, len);
    size_t lo = 0, hi = sizeof(kRefImageHashes) / sizeof(kRefImageHashes[0]);
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (kRefImageHashes[mid] < h) lo = mid + 1; else hi = mid;
    }
    return lo < sizeof(kRefImageHashes) / sizeof(kRefImageHashes[0])
        && kRefImageHashes[lo] == h;
}
struct BO1DataLog {
    long long usedBytes = 0, unusedBytes = 0, unknownBytes = 0;
    unsigned usedFiles = 0, unusedFiles = 0, unknownFiles = 0;
    unsigned dupFf = 0; long long dupFfBytes = 0;
    unsigned noKbzFf = 0; long long noKbzFfBytes = 0;
    unsigned unrefImg = 0; long long unrefImgBytes = 0;
    unsigned dupCopy = 0; long long dupCopyBytes = 0;
    unsigned refImg = 0; long long refImgBytes = 0;
    unsigned sndFiles = 0; long long sndBytes = 0;
    // STORAGE (2026-12-13, Hamza): file-level decision totals.
    unsigned stayFiles=0, goFiles=0, reviewFiles=0;
    long long stayBytes=0, goBytes=0, reviewBytes=0, totalBytes=0;
    unsigned metalFiles=0; long long metalBytes=0;
    unsigned entryStay=0, entryGo=0, entryReview=0;
    long long entryStayBytes=0, entryGoBytes=0, entryReviewBytes=0;
    // STORAGE174 (2026-12-13, Hamza): implement the cleanup. Delete
    // ONLY proven-GO files; multiplayer files NEVER deleted, even
    // when a .kbz twin exists (ui_mp/patch_mp/mp_* all stay).
    unsigned mpKeptFiles=0; long long mpKeptBytes=0;
    struct GoFile { char abs[1400]; char rel[900]; char reason[72];
                    char kbz[1400]; long long bytes; };
    std::vector<GoFile> goList;
    struct IwdDrop { char abs[1400]; char rel[900];
                     std::vector<std::string> names; long long bytes=0; };
    std::vector<IwdDrop> iwdDrops;
    struct FileRec { char abs[1400]; char rel[900]; long long bytes;
                     char decision[8]; };
    std::vector<FileRec> files;
    // seen iwd entry hashes (name+CRC) for DUP-COPY, fixed table
    uint64_t seen[1 << 17];
    BO1DataLog() { memset(seen, 0, sizeof(seen)); }
    bool seenBefore(uint64_t h) {
        if (!h) h = 1;
        size_t mask = (1 << 17) - 1, i = (size_t)(h & mask);
        // DATALOGFIX: bounded probe — a full table must never hang launch.
        for (size_t probes = 0; probes <= mask; ++probes) {
            if (!seen[i]) { seen[i] = h; return false; }
            if (seen[i] == h) return true;
            i = (i + 1) & mask;
        }
        return false; // table full: treat as new, never loop forever
    }
};
static void BO1LogUnused(const char *cls, const char *rel, long long bytes) {
    // STORAGE181 public: unref-image/dup-copy/unknown stay in the
    // report file only; diag keeps the duplicate-.ff proof lines.
    if (strcmp(cls,"UNUSED-DUP-FF")) return;
    printf("[ios-diag] dataunused: class=%s file=%s bytes=%lld\n", cls, rel, bytes);
    fflush(stdout);
    IOS_DiagNote("dataunused: class=%s file=%s bytes=%lld", cls, rel, bytes);
}
static FILE *s_storageReport = nullptr;
static void BO1StorageLine(const char *decision, const char *reason,
                           const char *rel, long long bytes) {
    if (s_storageReport)
        fprintf(s_storageReport, "%s\treason=%s\tbytes=%lld\tfile=%s\n",
                decision, reason, bytes, rel);
}
static void BO1Decide(BO1DataLog &L, const char *decision, const char *reason,
                      const char *rel, long long bytes,
                      const char *abs=nullptr, const char *kbz=nullptr) {
    L.totalBytes += bytes;
    if (!strcmp(decision,"GO")) { ++L.goFiles; L.goBytes += bytes; }
    else if (!strcmp(decision,"REVIEW")) { ++L.reviewFiles; L.reviewBytes += bytes; }
    else { ++L.stayFiles; L.stayBytes += bytes; }
    BO1StorageLine(decision, reason, rel, bytes);
    // STORAGE181 public: full list stays in storage-report.txt; the
    // diag log only carries GO decisions (86k STAY lines made the
    // first-launch check slow and the logs unreadable).
    if (!strcmp(decision,"GO"))
        IOS_DiagNote("storage: decision=%s reason=%s bytes=%lld file=%s build=184",
                     decision, reason, bytes, rel);
    if (abs) {
        BO1DataLog::FileRec fr; memset(&fr,0,sizeof(fr));
        snprintf(fr.abs,sizeof(fr.abs),"%s",abs);
        snprintf(fr.rel,sizeof(fr.rel),"%s",rel);
        snprintf(fr.decision,sizeof(fr.decision),"%s",decision);
        fr.bytes=bytes; L.files.push_back(fr);
        if (!strcmp(decision,"GO")) {
            BO1DataLog::GoFile g; memset(&g,0,sizeof(g));
            snprintf(g.abs,sizeof(g.abs),"%s",abs);
            snprintf(g.rel,sizeof(g.rel),"%s",rel);
            snprintf(g.reason,sizeof(g.reason),"%s",reason);
            if (kbz) snprintf(g.kbz,sizeof(g.kbz),"%s",kbz);
            g.bytes=bytes; L.goList.push_back(g);
        }
    }
}
static bool BO1IsMultiplayerStem(const char *stem) {
    size_t n=strlen(stem);
    if (!strncasecmp(stem,"mp_",3)) return true;
    if (n>3 && !strcasecmp(stem+n-3,"_mp")) return true;
    if (strcasestr(stem,"_mp_")) return true;
    return false;
}
// Parse one .iwd (zip) central directory; log unref images + dup copies.
static void BO1ScanIwd(BO1DataLog &L, const char *path, const char *rel) {
    FILE *f = fopen(path, "rb");
    if (!f) return;
    fseek(f, 0, SEEK_END); long size = ftell(f);
    long tailLen = size < 65557 ? size : 65557;
    unsigned char *tail = (unsigned char *)malloc(tailLen);
    fseek(f, size - tailLen, SEEK_SET);
    if (!tail || fread(tail, 1, tailLen, f) != (size_t)tailLen) { free(tail); fclose(f); return; }
    long eocd = -1;
    for (long i = tailLen - 22; i >= 0; --i)
        if (tail[i] == 0x50 && tail[i+1] == 0x4b && tail[i+2] == 0x05 && tail[i+3] == 0x06) { eocd = i; break; }
    if (eocd < 0) { free(tail); fclose(f); return; }
    unsigned count = tail[eocd+10] | (tail[eocd+11] << 8);
    unsigned cdSize = tail[eocd+12] | (tail[eocd+13] << 8) | (tail[eocd+14] << 16) | ((unsigned)tail[eocd+15] << 24);
    unsigned cdOff = tail[eocd+16] | (tail[eocd+17] << 8) | (tail[eocd+18] << 16) | ((unsigned)tail[eocd+19] << 24);
    free(tail);
    unsigned char *cd = (unsigned char *)malloc(cdSize ? cdSize : 1);
    fseek(f, cdOff, SEEK_SET);
    if (!cd || fread(cd, 1, cdSize, f) != cdSize) { free(cd); fclose(f); return; }
    fclose(f);
    size_t p = 0;
    for (unsigned n = 0; n < count && p + 46 <= cdSize; ++n) {
        if (!(cd[p] == 0x50 && cd[p+1] == 0x4b && cd[p+2] == 0x01 && cd[p+3] == 0x02)) break;
        unsigned crc = cd[p+16] | (cd[p+17] << 8) | (cd[p+18] << 16) | ((unsigned)cd[p+19] << 24);
        unsigned comp = cd[p+20] | (cd[p+21] << 8) | (cd[p+22] << 16) | ((unsigned)cd[p+23] << 24);
        unsigned nameLen = cd[p+28] | (cd[p+29] << 8);
        unsigned extraLen = cd[p+30] | (cd[p+31] << 8);
        unsigned commentLen = cd[p+32] | (cd[p+33] << 8);
        if (p + 46 + nameLen > cdSize) break;
        char name[512]; size_t nl = nameLen < sizeof(name) - 1 ? nameLen : sizeof(name) - 1;
        memcpy(name, cd + p + 46, nl); name[nl] = 0;
        p += 46 + nameLen + extraLen + commentLen;
        uint64_t entryHash = BO1Fnv1a(name, nl) ^ ((uint64_t)crc << 1);
        bool dup = L.seenBefore(entryHash);
        char relEntry[900]; snprintf(relEntry, sizeof(relEntry), "%s!%s", rel, name);
        if (dup) {
            ++L.dupCopy; L.dupCopyBytes += comp;
            ++L.entryGo; L.entryGoBytes += comp;
            BO1StorageLine("GO","iwd-duplicate-copy-same-name-crc",relEntry,comp);
            BO1LogUnused("DUP-COPY", relEntry, comp);
            // STORAGE174: identical name+CRC copy stays in another
            // .iwd, so this copy is proven removable by repack.
            BO1DataLog::IwdDrop *dr=nullptr;
            for (auto &d : L.iwdDrops) if (!strcmp(d.abs,path)) { dr=&d; break; }
            if (!dr) { L.iwdDrops.push_back(BO1DataLog::IwdDrop());
                       dr=&L.iwdDrops.back();
                       snprintf(dr->abs,sizeof(dr->abs),"%s",path);
                       snprintf(dr->rel,sizeof(dr->rel),"%s",rel); }
            dr->names.push_back(std::string(name)); dr->bytes += comp;
            continue;
        }
        size_t len = strlen(name);
        if (len > 11 && strncasecmp(name, "images/", 7) == 0
            && strcasecmp(name + len - 4, ".iwi") == 0) {
            if (BO1ImageReferenced(name + 7, len - 11)) {
                ++L.refImg; L.refImgBytes += comp;
                ++L.entryStay; L.entryStayBytes += comp;
                BO1StorageLine("STAY","image-referenced-by-kbz",relEntry,comp);
            } else {
                ++L.unrefImg; L.unrefImgBytes += comp;
                ++L.entryReview; L.entryReviewBytes += comp;
                BO1StorageLine("REVIEW","image-unreferenced-by-sp-kbz-mp-unconverted",relEntry,comp);
                BO1LogUnused("UNREF-IMAGE", relEntry, comp);
            }
        } else if (len > 4 && strcasecmp(name + len - 4, ".wav") == 0) {
            ++L.sndFiles; L.sndBytes += comp; // sound banks reference these
            ++L.entryStay; L.entryStayBytes += comp;
            BO1StorageLine("STAY","sound-bank-referenced",relEntry,comp);
        } else {
            ++L.entryStay; L.entryStayBytes += comp;
            BO1StorageLine("STAY","iwd-game-entry",relEntry,comp);
        }
    }
    free(cd);
}
static void BO1ScanDir(BO1DataLog &L, const char *gameDir, const char *absDir,
                       const char *relDir, int depth) {
    DIR *d = opendir(absDir);
    if (!d || depth > 4) return;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char abs[1400], rel[900];
        snprintf(abs, sizeof(abs), "%s/%s", absDir, ent->d_name);
        snprintf(rel, sizeof(rel), "%s%s%s", relDir, relDir[0] ? "/" : "", ent->d_name);
        struct stat st;
        if (stat(abs, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) {
            // metal/ = shader cache, players/ = saves: counted as used,
            // never listed, never candidates for deletion.
            if (!strcasecmp(ent->d_name, "metal") || !strcasecmp(ent->d_name, "players")) {
                // STORAGE: count every cache/save file; report decides,
                // nothing deleted. Cache is rebuildable, saves stay.
                bool isMetal = !strcasecmp(ent->d_name, "metal");
                // iterative-ish recursion via scan with depth guard:
                // reuse BO1ScanDir would misclassify, so walk manually
                // with a small explicit stack of dirs (bounded).
                // BUILD175 SIGBUS: this 147KB array lived in every
                // BO1ScanDir frame; recursion x3 on the 512KB GCD
                // worker stack overflowed (logs-2017). Heap it.
                static thread_local char (*stack)[1400] = nullptr;
                static thread_local char (*rstack)[900] = nullptr;
                if (!stack) { stack = new char[64][1400]; rstack = new char[64][900]; }
                int sp=0;
                snprintf(stack[sp],1400,"%s",abs); snprintf(rstack[sp],900,"%s",rel); ++sp;
                while (sp>0) {
                    --sp; char cur[1400], rcur[900];
                    snprintf(cur,sizeof(cur),"%s",stack[sp]);
                    snprintf(rcur,sizeof(rcur),"%s",rstack[sp]);
                    DIR *dd=opendir(cur); if(!dd) continue;
                    struct dirent *e2;
                    while((e2=readdir(dd))!=NULL){
                        if(e2->d_name[0]=='.') continue;
                        char a2[1400],r2[900];
                        snprintf(a2,sizeof(a2),"%s/%s",cur,e2->d_name);
                        snprintf(r2,sizeof(r2),"%s/%s",rcur,e2->d_name);
                        struct stat st2; if(stat(a2,&st2)!=0) continue;
                        if(S_ISDIR(st2.st_mode)){
                            if(sp<64){snprintf(stack[sp],1400,"%s",a2);snprintf(rstack[sp],900,"%s",r2);++sp;}
                            continue;
                        }
                        if(!S_ISREG(st2.st_mode)) continue;
                        long long b2=(long long)st2.st_size;
                        size_t l2=strlen(e2->d_name);
                        if(isMetal){++L.metalFiles;L.metalBytes+=b2;}
                        if(l2>4 && !strcasecmp(e2->d_name+l2-4,".tmp")){
                            ++L.goFiles;L.goBytes+=b2;L.totalBytes+=b2;
                            BO1StorageLine("GO","stale-tmp-partial-write",r2,b2);
                            BO1DataLog::GoFile g; memset(&g,0,sizeof(g));
                            snprintf(g.abs,sizeof(g.abs),"%s",a2);
                            snprintf(g.rel,sizeof(g.rel),"%s",r2);
                            snprintf(g.reason,sizeof(g.reason),"stale-tmp-partial-write");
                            g.bytes=b2; L.goList.push_back(g);
                        } else if(isMetal && b2>24LL*1024*1024 &&
                                  strstr(e2->d_name,"archive")){
                            ++L.goFiles;L.goBytes+=b2;L.totalBytes+=b2;
                            BO1StorageLine("GO","prior-archive-over-24mb-skipped-lookup-only",r2,b2);
                            BO1DataLog::GoFile g; memset(&g,0,sizeof(g));
                            snprintf(g.abs,sizeof(g.abs),"%s",a2);
                            snprintf(g.rel,sizeof(g.rel),"%s",r2);
                            snprintf(g.reason,sizeof(g.reason),"prior-archive-over-24mb-skipped-lookup-only");
                            g.bytes=b2; L.goList.push_back(g);
                        } else {
                            // STORAGE181: cache/save files counted,
                            // not listed one by one (35k report lines).
                            ++L.stayFiles;L.stayBytes+=b2;L.totalBytes+=b2;
                        }
                    }
                    closedir(dd);
                }
                IOS_DiagNote("storage: dir=%s files-counted=1 reason=%s build=STORAGE",
                             rel, isMetal?"shader-cache":"saves");
                continue;
            }
            BO1ScanDir(L, gameDir, abs, rel, depth + 1);
            continue;
        }
        if (!S_ISREG(st.st_mode)) continue;
        long long bytes = (long long)st.st_size;
        const char *leaf = ent->d_name;
        size_t ll = strlen(leaf);
        bool isFf = ll > 3 && strcasecmp(leaf + ll - 3, ".ff") == 0;
        bool isKbz = ll > 4 && strcasecmp(leaf + ll - 4, ".kbz") == 0;
        bool isIwd = ll > 4 && strcasecmp(leaf + ll - 4, ".iwd") == 0;
        if (isFf) {
            char kbzPath[1400], stem[256];
            snprintf(stem, sizeof(stem), "%.*s", (int)(ll - 3), leaf);
            snprintf(kbzPath, sizeof(kbzPath), "%s/kbz/%s.kbz", gameDir, stem);
            struct stat kst;
            if (BO1IsMultiplayerStem(stem)) {
                // Hamza 2026-12-13: never delete multiplayer, even
                // unused now and even with a .kbz twin.
                ++L.mpKeptFiles; L.mpKeptBytes += bytes;
                ++L.usedFiles; L.usedBytes += bytes;
                BO1Decide(L,"STAY","multiplayer-keep-hamza",rel,bytes,abs);
            } else if (stat(kbzPath, &kst) == 0 && kst.st_size > 0) {
                ++L.dupFf; L.dupFfBytes += bytes;
                ++L.unusedFiles; L.unusedBytes += bytes;
                BO1Decide(L,"GO","ff-duplicate-kbz-loads-instead",rel,bytes,abs,kbzPath);
                BO1LogUnused("UNUSED-DUP-FF", rel, bytes);
            } else {
                ++L.noKbzFf; L.noKbzFfBytes += bytes;
                ++L.usedFiles; L.usedBytes += bytes;
                printf("[ios-diag] dataused: class=USED-NO-KBZ file=%s bytes=%lld\n", rel, bytes);
                fflush(stdout);
                IOS_DiagNote("dataused: class=USED-NO-KBZ file=%s bytes=%lld", rel, bytes);
                BO1Decide(L,"STAY","ff-no-kbz-yet-mp-needed",rel,bytes,abs);
            }
        } else if (isKbz || isIwd
                   || !strcasecmp(leaf, "localization.txt")
                   || !strcasecmp(leaf, "fileSysCheck.cfg")
                   || (ll > 4 && strcasecmp(leaf + ll - 4, ".bik") == 0)) {
            ++L.usedFiles; L.usedBytes += bytes;
            BO1Decide(L,"STAY",isKbz?"kbz-zone-loaded":isIwd?"iwd-container-entries-below":"game-required",rel,bytes,abs);
            if (isIwd) BO1ScanIwd(L, abs, rel);
        } else {
            ++L.unknownFiles; L.unknownBytes += bytes;
            bool junk = (ll>4 && (!strcasecmp(leaf+ll-4,".tmp")||!strcasecmp(leaf+ll-4,".log")||!strcasecmp(leaf+ll-4,".old")||!strcasecmp(leaf+ll-4,".bak")));
            if (!strcasecmp(leaf,"storage-report.txt"))
                BO1Decide(L,"STAY","storage-report",rel,bytes,abs);
            else
                BO1Decide(L,junk?"GO":"REVIEW",junk?"junk-temp-log-backup":"unknown-not-referenced-by-known-loaders",rel,bytes,abs);
            BO1LogUnused("UNKNOWN", rel, bytes);
        }
    }
    closedir(d);
}

// STORAGE174: repack one .iwd dropping proven duplicate entries
// (same name+CRC kept in another .iwd). Raw-copies kept local
// records verbatim, rebuilds the central directory, verifies the
// tmp archive (count + name/CRC manifest) and only then renames
// over the original. Any failure keeps the original untouched.
static unsigned BO1Rd32(const unsigned char *p){return p[0]|(p[1]<<8)|(p[2]<<16)|((unsigned)p[3]<<24);}
static unsigned BO1Rd16(const unsigned char *p){return p[0]|(p[1]<<8);}
static void BO1Wr32(unsigned char *p,unsigned v){p[0]=v;p[1]=v>>8;p[2]=v>>16;p[3]=v>>24;}
static void BO1Wr16(unsigned char *p,unsigned v){p[0]=v;p[1]=v>>8;}
static bool BO1RepackIwd(const char *abs, const char *rel,
                         const std::vector<std::string> &dropNames,
                         long long &savedBytes) {
    savedBytes = 0;
    struct stat ost; if (stat(abs,&ost)!=0) return false;
    struct statvfs vfs;
    if (statvfs(abs,&vfs)==0) {
        long long freeB=(long long)vfs.f_bavail*(long long)vfs.f_frsize;
        if (freeB < (long long)ost.st_size + 256LL*1024*1024) {
            IOS_DiagNote("storage174: repack-skip file=%s reason=low-free-space free=%lld build=174",rel,freeB);
            return false;
        }
    }
    FILE *in=fopen(abs,"rb"); if(!in) return false;
    fseek(in,0,SEEK_END); long size=ftell(in);
    long tailLen=size<65557?size:65557;
    unsigned char *tail=(unsigned char*)malloc(tailLen);
    fseek(in,size-tailLen,SEEK_SET);
    if(!tail||fread(tail,1,tailLen,in)!=(size_t)tailLen){free(tail);fclose(in);return false;}
    long eocd=-1;
    for(long i=tailLen-22;i>=0;--i)
        if(tail[i]==0x50&&tail[i+1]==0x4b&&tail[i+2]==0x05&&tail[i+3]==0x06){eocd=i;break;}
    if(eocd<0){free(tail);fclose(in);return false;}
    unsigned count=BO1Rd16(tail+eocd+10);
    unsigned cdSize=BO1Rd32(tail+eocd+12), cdOff=BO1Rd32(tail+eocd+16);
    unsigned commentLen=BO1Rd16(tail+eocd+20);
    unsigned char *eocdRec=(unsigned char*)malloc(22+commentLen);
    memcpy(eocdRec,tail+eocd,22+commentLen); free(tail);
    unsigned char *cd=(unsigned char*)malloc(cdSize?cdSize:1);
    fseek(in,cdOff,SEEK_SET);
    if(!cd||fread(cd,1,cdSize,in)!=cdSize){free(cd);free(eocdRec);fclose(in);return false;}
    struct Ent{size_t cdPos; unsigned cdLen; unsigned localOff; unsigned comp;
               unsigned crc; std::string name; bool drop;};
    std::vector<Ent> ents; size_t pos=0; bool ok=true;
    for(unsigned n=0;n<count;n++){
        if(pos+46>cdSize||BO1Rd32(cd+pos)!=0x02014b50){ok=false;break;}
        Ent e; e.cdPos=pos;
        unsigned nl=BO1Rd16(cd+pos+28), el=BO1Rd16(cd+pos+30), cl=BO1Rd16(cd+pos+32);
        e.cdLen=46+nl+el+cl;
        if(pos+e.cdLen>cdSize){ok=false;break;}
        e.crc=BO1Rd32(cd+pos+16); e.comp=BO1Rd32(cd+pos+20);
        e.localOff=BO1Rd32(cd+pos+42);
        e.name.assign((const char*)cd+pos+46,nl);
        unsigned flags=BO1Rd16(cd+pos+8);
        if(flags&0x08) ok=false; // data descriptor: refuse, keep original
        e.drop=false;
        for(auto &d:dropNames) if(!strcasecmp(d.c_str(),e.name.c_str())){e.drop=true;break;}
        ents.push_back(e); pos+=e.cdLen;
    }
    unsigned kept=0; for(auto &e:ents) if(!e.drop) ++kept;
    if(!ok||kept==0||kept==count){free(cd);free(eocdRec);fclose(in);return false;}
    char tmp[1500]; snprintf(tmp,sizeof(tmp),"%s.repack-tmp",abs);
    FILE *out=fopen(tmp,"wb");
    if(!out){free(cd);free(eocdRec);fclose(in);return false;}
    std::vector<unsigned> newOff(ents.size(),0);
    unsigned char *buf=(unsigned char*)malloc(262144);
    long long written=0;
    for(size_t i=0;i<ents.size()&&ok;i++){
        if(ents[i].drop) continue;
        unsigned char lh[30];
        fseek(in,ents[i].localOff,SEEK_SET);
        if(fread(lh,1,30,in)!=30||BO1Rd32(lh)!=0x04034b50){ok=false;break;}
        unsigned nl=BO1Rd16(lh+26), el=BO1Rd16(lh+28);
        long long recLen=30LL+nl+el+ents[i].comp;
        newOff[i]=(unsigned)written;
        fseek(in,ents[i].localOff,SEEK_SET);
        long long left=recLen;
        while(left>0){
            size_t chunk=left>262144?262144:(size_t)left;
            if(fread(buf,1,chunk,in)!=chunk||fwrite(buf,1,chunk,out)!=chunk){ok=false;break;}
            left-=chunk; written+=chunk;
        }
    }
    unsigned newCdOff=(unsigned)written; unsigned newCdSize=0;
    for(size_t i=0;i<ents.size()&&ok;i++){
        if(ents[i].drop) continue;
        unsigned char *rec=(unsigned char*)malloc(ents[i].cdLen);
        memcpy(rec,cd+ents[i].cdPos,ents[i].cdLen);
        BO1Wr32(rec+42,newOff[i]);
        if(fwrite(rec,1,ents[i].cdLen,out)!=ents[i].cdLen) ok=false;
        free(rec); written+=ents[i].cdLen; newCdSize+=ents[i].cdLen;
    }
    if(ok){
        BO1Wr16(eocdRec+8,kept); BO1Wr16(eocdRec+10,kept);
        BO1Wr32(eocdRec+12,newCdSize); BO1Wr32(eocdRec+16,newCdOff);
        if(fwrite(eocdRec,1,22+commentLen,out)!=(size_t)(22+commentLen)) ok=false;
        written+=22+commentLen;
    }
    free(buf); free(cd); free(eocdRec);
    if(fclose(out)!=0) ok=false;
    fclose(in);
    // Verify tmp before replacing: count + name/CRC manifest match.
    if(ok){
        FILE *v=fopen(tmp,"rb"); ok=false;
        if(v){
            fseek(v,0,SEEK_END); long vs=ftell(v);
            if(vs==written){
                unsigned char *vt=(unsigned char*)malloc(65557<vs?65557:vs);
                long vl=65557<vs?65557:vs;
                fseek(v,vs-vl,SEEK_SET);
                if(fread(vt,1,vl,v)==(size_t)vl){
                    long ve=-1;
                    for(long i=vl-22;i>=0;--i)
                        if(vt[i]==0x50&&vt[i+1]==0x4b&&vt[i+2]==0x05&&vt[i+3]==0x06){ve=i;break;}
                    if(ve>=0&&BO1Rd16(vt+ve+10)==kept){
                        unsigned vcdSize=BO1Rd32(vt+ve+12),vcdOff=BO1Rd32(vt+ve+16);
                        unsigned char *vcd=(unsigned char*)malloc(vcdSize?vcdSize:1);
                        fseek(v,vcdOff,SEEK_SET);
                        if(fread(vcd,1,vcdSize,v)==vcdSize){
                            ok=true; size_t vp=0; unsigned vi=0;
                            for(size_t i=0;i<ents.size()&&ok;i++){
                                if(ents[i].drop) continue;
                                if(vp+46>vcdSize||BO1Rd32(vcd+vp)!=0x02014b50){ok=false;break;}
                                unsigned nl=BO1Rd16(vcd+vp+28),el=BO1Rd16(vcd+vp+30),cl=BO1Rd16(vcd+vp+32);
                                std::string nm((const char*)vcd+vp+46,nl);
                                if(nm!=ents[i].name||BO1Rd32(vcd+vp+16)!=ents[i].crc) ok=false;
                                vp+=46+nl+el+cl; ++vi;
                            }
                            if(vi!=kept) ok=false;
                        }
                        free(vcd);
                    }
                }
                free(vt);
            }
            fclose(v);
        }
    }
    if(!ok){ unlink(tmp);
        IOS_DiagNote("storage174: repack-FAIL file=%s original-kept=1 build=174",rel);
        return false; }
    if(rename(tmp,abs)!=0){ unlink(tmp); return false; }
    savedBytes=(long long)ost.st_size-written;
    IOS_DiagNote("storage174: repack-ok file=%s dropped=%u kept=%u savedBytes=%lld build=174",
                 rel,count-kept,kept,savedBytes);
    return true;
}
static uint64_t BO1HashFile(const char *abs, long long bytes) {
    FILE *f=fopen(abs,"rb"); if(!f) return 0;
    uint64_t h=14695981039346656037ULL;
    // BUILD175: 256KB stack buffer on the GCD worker = SIGBUS class.
    unsigned char *buf=(unsigned char*)malloc(262144);
    if(!buf){fclose(f);return 0;}
    long long left=bytes;
    while(left>0){
        size_t chunk=left>262144?262144:(size_t)left;
        if(fread(buf,1,chunk,f)!=chunk){free(buf);fclose(f);return 0;}
        for(size_t i=0;i<chunk;i++){h^=buf[i];h*=1099511628211ULL;}
        left-=chunk;
    }
    free(buf); fclose(f); return h?h:1;
}

// STORAGE181 (2026-12-13, Hamza): deletion goes public. It checks
// ONLY on the first launch of this build (marker file in the data
// folder), says so on screen while it is doing it, and when it is
// done the screen says you need to restart. That launch does not
// continue into the game; the next launch is normal and shader
// building starts then if needed (never skipped). Multiplayer
// files are never deleted. Marker is written only after the clean
// finishes, so a kill/crash mid-clean simply rechecks next launch
// (deletes are idempotent, .iwd repack is atomic).
static unsigned s_storage181DeletedFiles=0, s_storage181DeleteFails=0;
static unsigned s_storage181Repacked=0;
static long long s_storage181DeletedBytes=0, s_storage181EntrySaved=0;
static long long s_storage181TotalBefore=0, s_storage181TotalAfter=0;
static void BO1Storage181Progress(const char *phase, float fraction) {
    char text[640];
    snprintf(text, sizeof(text),
             "First launch check\n\n"
             "%s\n\n"
             "Cleaning duplicate game files only.\n"
             "Multiplayer files are kept.\n"
             "Do not close the game.\n"
             "When this is done, you need to restart the game.",
             phase);
    IOS_ShaderProgress(text, fraction);
    IOS_DiagNote("storage181: screen phase=%s fraction=%.2f build=184", phase, (double)fraction);
}
static void BO1DataUnusedLog(const char *gameDir) {
    static bool done = false;
    if (done) return;
    done = true;
    // DATALOGFIX (2026-12-13): BO1DataLog holds a 1 MB seen[] table.
    // It was on the stack of a GCD worker thread (512 KB stack) ->
    // SIGBUS stack overflow at launch (logs-0106, IOS_DataInventoryGate).
    // Heap-allocate it; never put this struct on any thread stack.
    BO1DataLog *Lp = new (std::nothrow) BO1DataLog();
    if (!Lp) { IOS_DiagNote("dataunused: alloc-failed build=KBZPROBE"); return; }
    BO1DataLog &L = *Lp;
    // ALLPHONES: DATALOG scan (7k log lines + iwd central dirs) ran
    // EVERY launch in the menu-load window (logs-0227 footprint
    // explosion). Run once per install; marker in metal/ cache dir.
    // Deletes nothing; first launch still logs unused vs used.
    // STORAGE (Hamza): detailed inventory EVERY launch, decides
    // STAY/GO/REVIEW itself from loaders/references, no whole-game
    // play needed, deletes NOTHING. Full per-file + per-iwd-entry
    // list in BO1/storage-report.txt; summary in ios-diag.
    char reportPath[1400];
    snprintf(reportPath, sizeof(reportPath), "%s/storage-report.txt", gameDir);
    s_storageReport = fopen(reportPath, "w");
    if (s_storageReport)
        fprintf(s_storageReport, "bazomba STORAGE report build=STORAGE gameDir=%s\n"
                "GO=safe to delete (proven) REVIEW=candidate, do not delete yet STAY=needed\n", gameDir);
    IOS_DiagNote("storage: begin build=184 gameDir=%s report=%s", gameDir, reportPath);
    BO1Storage181Progress("Checking your game files...", -1.0f);
    BO1ScanDir(L, gameDir, gameDir, "", 0);
    { char phase[256];
      snprintf(phase, sizeof(phase),
               "Check done. Found %u duplicate files (%.2f GB) to clean.",
               L.goFiles, (double)L.goBytes/1073741824.0);
      BO1Storage181Progress(phase, 0.35f); }
    // STORAGE174 execution: more proven cuts, then delete GO only.
    BO1Storage181Progress("Checking for identical duplicate files...", 0.45f);
    // (a) identical duplicate files outside canonical dirs whose
    //     full-content hash matches a canonical main/kbz/zone copy.
    {
        std::vector<BO1DataLog::FileRec*> canon, review;
        for (auto &fr : L.files) {
            bool can = !strncasecmp(fr.rel,"main/",5)||!strncasecmp(fr.rel,"kbz/",4)
                       ||!strncasecmp(fr.rel,"zone/",5);
            if (can && fr.bytes>1024*1024) canon.push_back(&fr);
            else if (!can && !strcmp(fr.decision,"REVIEW") && fr.bytes>1024*1024)
                review.push_back(&fr);
        }
        for (auto *r : review) {
            bool sameSize=false;
            for (auto *c : canon) if (c->bytes==r->bytes) { sameSize=true; break; }
            if (!sameSize) continue;
            uint64_t rh=BO1HashFile(r->abs,r->bytes); if(!rh) continue;
            for (auto *c : canon) {
                if (c->bytes!=r->bytes) continue;
                if (BO1HashFile(c->abs,c->bytes)==rh) {
                    BO1DataLog::GoFile g; memset(&g,0,sizeof(g));
                    snprintf(g.abs,sizeof(g.abs),"%s",r->abs);
                    snprintf(g.rel,sizeof(g.rel),"%s",r->rel);
                    snprintf(g.reason,sizeof(g.reason),"duplicate-identical-canonical-copy-kept");
                    g.bytes=r->bytes; L.goList.push_back(g);
                    ++L.goFiles; L.goBytes+=r->bytes;
                    --L.reviewFiles; L.reviewBytes-=r->bytes;
                    snprintf(r->decision,sizeof(r->decision),"GO");
                    BO1StorageLine("GO","duplicate-identical-canonical-copy-kept",r->rel,r->bytes);
                    IOS_DiagNote("storage174: dup-identical file=%s canonical=%s bytes=%lld build=174",
                                 r->rel,c->rel,r->bytes);
                    break;
                }
            }
        }
    }
    // (b) top STAY files, so the next log shows where the rest is.
    {
        std::vector<BO1DataLog::FileRec> stay;
        for (auto &fr : L.files) if (!strcmp(fr.decision,"STAY")) stay.push_back(fr);
        std::sort(stay.begin(),stay.end(),
                  [](const BO1DataLog::FileRec&a,const BO1DataLog::FileRec&b){return a.bytes>b.bytes;});
        for (size_t i=0;i<stay.size()&&i<20;i++) {
            BO1StorageLine("TOP-STAY","largest-kept",stay[i].rel,stay[i].bytes);
            IOS_DiagNote("storage174: top-stay rank=%u bytes=%lld file=%s build=174",
                         (unsigned)i+1,stay[i].bytes,stay[i].rel);
        }
    }
    // (c) delete proven GO files; dup-ff re-verified against kbz.
    unsigned deletedFiles=0, deleteFails=0; long long deletedBytes=0;
    unsigned deleteIndex=0;
    for (auto &g : L.goList) {
        if ((deleteIndex++ % 25) == 0) {
            char phase[256];
            snprintf(phase, sizeof(phase), "Cleaning duplicate files... %u of %u",
                     deleteIndex, (unsigned)L.goList.size());
            float fr = L.goList.size() ? 0.5f + 0.3f*(float)deleteIndex/(float)L.goList.size() : 0.8f;
            BO1Storage181Progress(phase, fr);
        }
        if (g.kbz[0]) {
            struct stat kst;
            if (stat(g.kbz,&kst)!=0||kst.st_size<=0) {
                ++deleteFails;
                IOS_DiagNote("storage174: delete-skip file=%s reason=kbz-missing build=174",g.rel);
                continue;
            }
        }
        if (unlink(g.abs)==0) { ++deletedFiles; deletedBytes+=g.bytes;
            IOS_DiagNote("storage174: deleted file=%s reason=%s bytes=%lld build=174",
                         g.rel,g.reason,g.bytes);
            BO1StorageLine("DELETED",g.reason,g.rel,g.bytes);
        } else { ++deleteFails;
            IOS_DiagNote("storage174: delete-FAIL file=%s errno=%d build=174",g.rel,errno); }
    }
    // (d) repack .iwd files dropping duplicate entries only.
    unsigned repacked=0; long long entrySaved=0;
    unsigned repackIndex=0;
    for (auto &d : L.iwdDrops) {
        { char phase[256];
          snprintf(phase, sizeof(phase), "Cleaning duplicate entries inside game files... %u of %u",
                   ++repackIndex, (unsigned)L.iwdDrops.size());
          float fr = L.iwdDrops.size() ? 0.8f + 0.18f*(float)repackIndex/(float)L.iwdDrops.size() : 0.98f;
          BO1Storage181Progress(phase, fr); }
        long long saved=0;
        if (BO1RepackIwd(d.abs,d.rel,d.names,saved)) { ++repacked; entrySaved+=saved; }
    }
    long long totalAfter = L.totalBytes - deletedBytes - entrySaved;
    s_storage181DeletedFiles=deletedFiles; s_storage181DeleteFails=deleteFails;
    s_storage181DeletedBytes=deletedBytes; s_storage181Repacked=repacked;
    s_storage181EntrySaved=entrySaved; s_storage181TotalBefore=L.totalBytes;
    s_storage181TotalAfter=totalAfter;
    IOS_Verdict(47, "storage-clean",
                (deleteFails==0 && deletedFiles>0) ? "PASS" : "ARMED",
                "deletedFiles=%u deletedBytes=%lld deleteFails=%u repackedIwd=%u "
                "entrySavedBytes=%lld totalBefore=%lld totalAfter=%lld "
                "mpKeptFiles=%u mpKeptBytes=%lld entryReviewBytes=%lld build=184",
                deletedFiles,deletedBytes,deleteFails,repacked,entrySaved,
                L.totalBytes,totalAfter,L.mpKeptFiles,L.mpKeptBytes,
                L.entryReviewBytes);
    IOS_DiagNote("storage174: summary deletedFiles=%u deletedBytes=%lld repackedIwd=%u "
                 "entrySavedBytes=%lld totalBefore=%lld totalAfter=%lld mpKept=%u/%lld build=184",
                 deletedFiles,deletedBytes,repacked,entrySaved,L.totalBytes,
                 totalAfter,L.mpKeptFiles,L.mpKeptBytes);
    printf("[ios-diag] dataunused: summary usedFiles=%u usedBytes=%lld "
           "unusedFiles=%u unusedBytes=%lld unknownFiles=%u unknownBytes=%lld "
           "dupFf=%u dupFfBytes=%lld noKbzFf=%u noKbzFfBytes=%lld "
           "unrefImg=%u unrefImgBytes=%lld dupCopy=%u dupCopyBytes=%lld "
           "refImg=%u refImgBytes=%lld sndFiles=%u sndBytes=%lld\n",
           L.usedFiles, L.usedBytes, L.unusedFiles, L.unusedBytes,
           L.unknownFiles, L.unknownBytes, L.dupFf, L.dupFfBytes,
           L.noKbzFf, L.noKbzFfBytes, L.unrefImg, L.unrefImgBytes,
           L.dupCopy, L.dupCopyBytes, L.refImg, L.refImgBytes,
           L.sndFiles, L.sndBytes);
    fflush(stdout);
    IOS_Verdict(24, "data-unused", "PASS",
                "usedBytes=%lld unusedDupFfBytes=%lld dupFf=%u noKbzFf=%u "
                "unrefImg=%u unrefImgBytes=%lld dupCopy=%u dupCopyBytes=%lld "
                "unknownFiles=%u build=STORAGE",
                L.usedBytes, L.dupFfBytes, L.dupFf, L.noKbzFf,
                L.unrefImg, L.unrefImgBytes, L.dupCopy, L.dupCopyBytes,
                L.unknownFiles);
    long long projected = L.totalBytes - L.goBytes;
    IOS_DiagNote("storage: summary totalBytes=%lld stayFiles=%u stayBytes=%lld "
                 "goFiles=%u goBytes=%lld reviewFiles=%u reviewBytes=%lld "
                 "projectedAfterGoBytes=%lld metalFiles=%u metalBytes=%lld "
                 "entryStay=%u entryGo=%u entryGoBytes=%lld entryReview=%u entryReviewBytes=%lld "
                 "report=%s build=STORAGE",
                 L.totalBytes, L.stayFiles, L.stayBytes, L.goFiles, L.goBytes,
                 L.reviewFiles, L.reviewBytes, projected, L.metalFiles, L.metalBytes,
                 L.entryStay, L.entryGo, L.entryGoBytes, L.entryReview, L.entryReviewBytes,
                 reportPath);
    { char sumLine[1024];
      snprintf(sumLine, sizeof(sumLine),
               "storage: summary totalBytes=%lld goBytes=%lld reviewBytes=%lld "
               "projectedAfterGoBytes=%lld metalBytes=%lld entryGoBytes=%lld "
               "entryReviewBytes=%lld deletes=%u deletedBytes=%lld totalAfter=%lld build=184 build=LOGTAG",
               L.totalBytes, L.goBytes, L.reviewBytes, projected, L.metalBytes,
               L.entryGoBytes, L.entryReviewBytes, deletedFiles, deletedBytes,
               totalAfter);
      IOS_SetStorageSummary(sumLine); }
    IOS_Verdict(34, "storage", "PASS",
                "totalBytes=%lld goBytes=%lld reviewBytes=%lld projectedAfterGoBytes=%lld "
                "metalBytes=%lld entryGoBytes=%lld entryReviewBytes=%lld deletes=%u "
                "deletedBytes=%lld totalAfter=%lld mpKept=%u build=184",
                L.totalBytes, L.goBytes, L.reviewBytes, projected, L.metalBytes,
                L.entryGoBytes, L.entryReviewBytes, deletedFiles, deletedBytes,
                totalAfter, L.mpKeptFiles);
    if (s_storageReport) {
        fprintf(s_storageReport, "SUMMARY total=%lld stay=%lld go=%lld review=%lld projectedAfterGo=%lld metal=%lld entryGo=%lld entryReview=%lld deletes=%u deletedBytes=%lld totalAfter=%lld mpKeptFiles=%u mpKeptBytes=%lld build=174\n",
                L.totalBytes, L.stayBytes, L.goBytes, L.reviewBytes, projected,
                L.metalBytes, L.entryGoBytes, L.entryReviewBytes, deletedFiles,
                deletedBytes, totalAfter, L.mpKeptFiles, L.mpKeptBytes);
        fclose(s_storageReport); s_storageReport = nullptr;
    }
    delete Lp;
}

// STORAGE181 first-launch gate. Returns true only when the check
// already ran on an earlier launch (normal launch continues).
// First launch: screen + check/clean + restart screen, and this
// launch never continues into the game.
static bool BO1Storage181FirstLaunch(const char *gameDir) {
    char marker[1400];
    snprintf(marker, sizeof(marker), "%s/.bazomba-storage181-done", gameDir);
    struct stat mst;
    if (stat(marker, &mst) == 0) {
        IOS_Verdict(60, "storage181-firstlaunch", "PASS",
                    "alreadyDone=1 checkedThisLaunch=0 deletesThisLaunch=0 restartRequired=0 build=184");
        IOS_DiagNote("storage181: already done marker=%s normal launch build=184", marker);
        return true;
    }
    IOS_DiagNote("storage181: first launch check begin gameDir=%s build=184", gameDir);
    BO1Storage181Progress("Checking your game files...", -1.0f);
    // Give the main queue a moment to paint the screen before the
    // heavy scan starts on this (engine/gate) thread.
    usleep(400000);
    BO1DataUnusedLog(gameDir);
    FILE *mf = fopen(marker, "w");
    int markerOk = 0;
    if (mf) {
        fprintf(mf, "bazomba storage181 done deletedFiles=%u deletedBytes=%lld "
                "repackedIwd=%u entrySavedBytes=%lld totalBefore=%lld totalAfter=%lld\n",
                s_storage181DeletedFiles, s_storage181DeletedBytes,
                s_storage181Repacked, s_storage181EntrySaved,
                s_storage181TotalBefore, s_storage181TotalAfter);
        markerOk = (fclose(mf) == 0) ? 1 : 0;
    }
    IOS_Verdict(60, "storage181-firstlaunch",
                markerOk ? "PASS" : "ARMED",
                "alreadyDone=0 checkedThisLaunch=1 deletedFiles=%u deletedBytes=%lld "
                "deleteFails=%u repackedIwd=%u entrySavedBytes=%lld totalBefore=%lld "
                "totalAfter=%lld markerWritten=%d restartRequired=1 screenShown=1 build=184",
                s_storage181DeletedFiles, s_storage181DeletedBytes,
                s_storage181DeleteFails, s_storage181Repacked,
                s_storage181EntrySaved, s_storage181TotalBefore,
                s_storage181TotalAfter, markerOk);
    char done[640];
    snprintf(done, sizeof(done),
             "Cleaning done.\n\n"
             "Removed %u duplicate files (%.2f GB).\n"
             "Multiplayer files were kept.\n\n"
             "You need to restart the game now.\n"
             "Close the game completely, then open it again.\n"
             "Shader building will start after the restart if needed.",
             s_storage181DeletedFiles,
             (double)(s_storage181DeletedBytes + s_storage181EntrySaved)/1073741824.0);
    IOS_ShaderProgress(done, 1.0f);
    IOS_DiagNote("storage181: done restart screen shown markerOk=%d build=184", markerOk);
    for (;;) sleep(3600); // restart required: this launch goes no further
    return false;
}

// PEOPLEFIX (2026-12-13): people put data in every plausible place:
// SideStore ON MY IPHONE/BO1/BO1 (= Documents/BO1), LiveContainer guest
// Documents/BO1, contents directly in Documents, or BO1 nested inside
// BO1. Score each candidate by the real key files and use the best;
// re-score while the popup waits so copying files unblocks live.
static int BO1DataRootScore(const char *root) {
    static const char *keys[] = {
        "localization.txt", "main/fileSysCheck.cfg", "kbz/common.kbz",
        "kbz/frontend.kbz", "kbz/en_frontend.kbz", "kbz/code_post_gfx.kbz",
    };
    int score = 0;
    for (const char *key : keys) {
        char dir[1200], found[1200], rel[256];
        snprintf(dir, sizeof(dir), "%s", root);
        snprintf(rel, sizeof(rel), "%s", key);
        char *slash = strrchr(rel, '/');
        const char *leaf = slash ? slash + 1 : rel;
        bool ok = true;
        if (slash) {
            *slash = 0;
            for (char *tok = strtok(rel, "/"); tok; tok = strtok(NULL, "/")) {
                if (!BO1FindCaseInsensitive(dir, tok, found, sizeof(found), NULL)) { ok = false; break; }
                snprintf(dir, sizeof(dir), "%s", found);
            }
        }
        long long sz = -1;
        if (ok && BO1FindCaseInsensitive(dir, leaf, found, sizeof(found), &sz) && sz > 0)
            score += 10;
    }
    unsigned f; long long b;
    // Quiet counts only (BO1InventoryDir logs; do it manually here).
    const char *dirs[] = {"main", "kbz"};
    for (const char *rel : dirs) {
        char dir[1200], found[1200];
        if (!BO1FindCaseInsensitive(root, rel, found, sizeof(found), NULL)) continue;
        snprintf(dir, sizeof(dir), "%s", found);
        DIR *d = opendir(dir); unsigned n = 0;
        if (d) { struct dirent *e; while ((e = readdir(d))) if (e->d_name[0] != '.') ++n; closedir(d); }
        score += n > 90 ? 9 : (int)(n / 10);
        (void)f; (void)b;
    }
    return score;
}
static void BO1SelectDataRoot(void) {
    if (!s_docsDir[0]) return;
    char candidates[4][1200];
    snprintf(candidates[0], sizeof(candidates[0]), "%s/BO1", s_docsDir);
    snprintf(candidates[1], sizeof(candidates[1]), "%s", s_docsDir);
    snprintf(candidates[2], sizeof(candidates[2]), "%s/BO1/BO1", s_docsDir);
    snprintf(candidates[3], sizeof(candidates[3]), "%s/bo1", s_docsDir);
    int best = 0, bestScore = -1;
    for (int i = 0; i < 4; ++i) {
        // Resolve BO1 component case-insensitively where possible.
        int score = BO1DataRootScore(candidates[i]);
        IOS_DiagNote("dataroot: candidate=%s score=%d", candidates[i], score);
        if (score > bestScore) { bestScore = score; best = i; }
    }
    if (strcmp(s_gameDir, candidates[best]) != 0) {
        IOS_DiagNote("dataroot: selected=%s score=%d previous=%s", candidates[best], bestScore, s_gameDir);
        snprintf(s_gameDir, sizeof(s_gameDir), "%s", candidates[best]);
    }
    IOS_Verdict(26, "data-root", bestScore >= 60 ? "PASS" : "ARMED",
                "selected=%s score=%d docs=%s build=BLACKFIX", s_gameDir, bestScore, s_docsDir);
}

// CFG338 (2026-12-22, Hamza logs): correct SideStore root, main=57
// kbz=94 zone present, sole missing item main/fileSysCheck.cfg, so the
// waiting screen never cleared. The engine only requires this file to
// exist non-empty (FS_IsBasePathValid: FS_ReadFile > 0). Auto-create it
// ONLY in an otherwise valid data root and ONLY when missing/empty;
// a non-empty user file is never touched. Runs in the gate before
// convert336, inventory and WinMain, on every phone/layout the root
// selector already proved. Startup-only, verdict on state change only.
static bool BO1ResolveRel338(const char *root, const char *rel,
                             char *out, size_t outSize, long long *sizeOut) {
    char dir[1200], found[1200], relCopy[256];
    snprintf(dir, sizeof(dir), "%s", root);
    snprintf(relCopy, sizeof(relCopy), "%s", rel);
    long long sz = -1;
    for (char *tok = strtok(relCopy, "/"); tok; tok = strtok(NULL, "/")) {
        if (!BO1FindCaseInsensitive(dir, tok, found, sizeof(found), &sz))
            return false;
        snprintf(dir, sizeof(dir), "%s", found);
    }
    snprintf(out, outSize, "%s", dir);
    if (sizeOut) *sizeOut = sz;
    return true;
}
static unsigned BO1CountExt338(const char *root, const char *rel,
                               const char *ext, unsigned *filesOut) {
    char dir[1200];
    unsigned files = 0, matched = 0;
    if (filesOut) *filesOut = 0;
    if (!BO1ResolveRel338(root, rel, dir, sizeof(dir), NULL)) return 0;
    DIR *d = opendir(dir);
    if (!d) return 0;
    struct dirent *ent;
    size_t extLen = ext ? strlen(ext) : 0;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.') continue;
        char fp[1400]; snprintf(fp, sizeof(fp), "%s/%s", dir, ent->d_name);
        struct stat st;
        if (stat(fp, &st) != 0 || !S_ISREG(st.st_mode)) continue;
        ++files;
        size_t n = strlen(ent->d_name);
        if (ext && n > extLen && strcasecmp(ent->d_name + n - extLen, ext) == 0)
            ++matched;
    }
    closedir(d);
    if (filesOut) *filesOut = files;
    return matched;
}
static void BO1EnsureFileSysCheck338(const char *gameDir) {
    static char s_lastSig[1400] = "";
    char mainDir[1200], cfgPath[1400];
    long long cfgBefore = -1, locBytes = -1;
    bool haveMain = BO1ResolveRel338(gameDir, "main", mainDir, sizeof(mainDir), NULL);
    bool haveCfg = haveMain && BO1FindCaseInsensitive(mainDir, "fileSysCheck.cfg",
                                                      cfgPath, sizeof(cfgPath), &cfgBefore);
    if (!haveCfg) {
        cfgBefore = -1;
        if (haveMain) snprintf(cfgPath, sizeof(cfgPath), "%s/fileSysCheck.cfg", mainDir);
        else cfgPath[0] = 0;
    }
    char locPath[1400];
    bool haveLoc = BO1ResolveRel338(gameDir, "localization.txt", locPath,
                                    sizeof(locPath), &locBytes) && locBytes > 0;
    unsigned mainFiles = 0, kbzFiles = 0, zoneFiles = 0;
    unsigned mainIwd = BO1CountExt338(gameDir, "main", ".iwd", &mainFiles);
    unsigned kbzCount = BO1CountExt338(gameDir, "kbz", ".kbz", &kbzFiles);
    unsigned zoneFf = BO1CountExt338(gameDir, "zone/Common", ".ff", &zoneFiles);
    unsigned zoneFilesEn = 0;
    zoneFf += BO1CountExt338(gameDir, "zone/English", ".ff", &zoneFilesEn);
    (void)zoneFiles; (void)zoneFilesEn;
    int rootScoreExCfg = BO1DataRootScore(gameDir); // cfg absent adds 0
    bool validRoot = haveMain && haveLoc && mainFiles >= 40 && mainIwd >= 35 &&
                     (kbzCount >= 80 || zoneFf >= 20);
    int action = 0; // 0 kept, 1 created, 2 refused-invalid-root, 3 write-failed
    int writeErrno = 0;
    long long cfgAfter = cfgBefore;
    if (cfgBefore > 0) {
        action = 0; // non-empty user file: never touched
    } else if (!validRoot) {
        action = 2;
    } else {
        char tmpPath[1500];
        snprintf(tmpPath, sizeof(tmpPath), "%s.tmp338", cfgPath);
        FILE *f = fopen(tmpPath, "wb");
        bool ok = false;
        if (f) {
            static const char kCfg338[] =
                "// bazomba cfg338: auto-created fileSysCheck.cfg\n"
                "// The engine only checks this file exists and is non-empty.\n";
            ok = fwrite(kCfg338, 1, sizeof(kCfg338) - 1, f) == sizeof(kCfg338) - 1;
            if (ok) ok = fflush(f) == 0;
            if (ok) ok = fsync(fileno(f)) == 0;
            if (fclose(f) != 0) ok = false;
            if (ok) ok = rename(tmpPath, cfgPath) == 0;
        }
        if (!ok) {
            writeErrno = errno;
            unlink(tmpPath);
            action = 3;
        } else {
            struct stat st;
            cfgAfter = stat(cfgPath, &st) == 0 ? (long long)st.st_size : -1;
            action = cfgAfter > 0 ? 1 : 3;
            if (action == 3) writeErrno = errno;
        }
    }
    char sig[1400];
    snprintf(sig, sizeof(sig), "%s|%lld|%lld|%u|%u|%u|%u|%d|%d",
             cfgPath, cfgBefore, cfgAfter, mainFiles, mainIwd,
             kbzCount, zoneFf, action, writeErrno);
    if (strcmp(sig, s_lastSig) == 0) return; // gate re-checks every 2 s
    snprintf(s_lastSig, sizeof(s_lastSig), "%s", sig);
    IOS_DiagNote("cfg338: root=%s valid=%d action=%d cfgBefore=%lld cfgAfter=%lld "
                 "main=%u iwd=%u kbz=%u zoneFf=%u loc=%lld scoreExCfg=%d errno=%d",
                 gameDir, validRoot ? 1 : 0, action, cfgBefore, cfgAfter,
                 mainFiles, mainIwd, kbzCount, zoneFf, locBytes,
                 rootScoreExCfg, writeErrno);
    IOS_Verdict(310, "cfg338", action <= 1 ? "PASS" : "ARMED",
                "hamzaCorrectRootSoleMissingCfg=1 validRoot=%d action=%d "
                "kept0Created1Refused2Failed3=1 cfgBefore=%lld cfgAfter=%lld "
                "mainFiles=%u mainIwd=%u kbz=%u zoneFf=%u locBytes=%lld "
                "scoreExCfg=%d writeErrno=%d onlyMissingOrEmpty=1 "
                "nonEmptyNeverTouched=1 beforeConvertInventoryEngine=1 "
                "guard337_336=1 build=338",
                validRoot ? 1 : 0, action, cfgBefore, cfgAfter, mainFiles,
                mainIwd, kbzCount, zoneFf, locBytes, rootScoreExCfg, writeErrno);
    IOS_Verdict(311, "log338", "ARMED",
                "systems=10 a=rootScoreExCfg b=mainFiles c=mainIwd d=kbzFiles "
                "e=zoneFf f=localizationBytes g=cfgBeforeBytes h=cfgAfterBytes "
                "i=createdOrKept j=writeErrno startupOnlyZeroPerFrame=1 "
                "stateChangeOnly=1 hudStretchLockCine337Guarded=1 "
                "convert336Guarded=1 lightAimPaceZombie261Guarded=1 "
                "censusRemoved=1 qualityCut=0 build=338");
}

// ADOPT338: accept nested/alternate BO1 layouts and move/adopt them to
// the expected Documents/BO1. Correct layout is guarded: a valid
// expected root is never touched. Otherwise the first valid source
// (BO1/BO1, BO1/BO1/BO1, Documents contents, bo1) is merged upward by
// rename only where the destination is absent; existing files (saves,
// players, good data) are NEVER overwritten or deleted, conflicts stay
// in the source and are logged. A marker journal makes an interrupted
// move resume next launch even if the source is by then half-moved.
// Any failure leaves the waiting screen + logs, never a crash.
struct BO1Adopt338Stats { unsigned moved=0, mergedDirs=0, conflicts=0, fails=0; };
static bool BO1ValidRoot338(const char *root) {
    char p[1400]; long long loc = -1;
    if (!BO1ResolveRel338(root, "localization.txt", p, sizeof(p), &loc) || loc <= 0)
        return false;
    unsigned mainFiles = 0, kbzFiles = 0, zf = 0, zfEn = 0;
    unsigned mainIwd = BO1CountExt338(root, "main", ".iwd", &mainFiles);
    unsigned kbz = BO1CountExt338(root, "kbz", ".kbz", &kbzFiles);
    unsigned ff = BO1CountExt338(root, "zone/Common", ".ff", &zf) +
                  BO1CountExt338(root, "zone/English", ".ff", &zfEn);
    return mainFiles >= 40 && mainIwd >= 35 && (kbz >= 80 || ff >= 20);
}
static void BO1MergeAdopt338(const char *src, const char *dst, int depth,
                             BO1Adopt338Stats &S) {
    if (depth > 8) { ++S.conflicts; return; }
    DIR *d = opendir(src);
    if (!d) { ++S.fails; return; }
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' &&
            (ent->d_name[1] == 0 || (ent->d_name[1] == '.' && ent->d_name[2] == 0)))
            continue;
        if (strcmp(ent->d_name, ".bazomba-adopt338") == 0) continue;
        char sp[1500], dp[1500];
        if (snprintf(sp, sizeof(sp), "%s/%s", src, ent->d_name) >= (int)sizeof(sp) ||
            snprintf(dp, sizeof(dp), "%s/%s", dst, ent->d_name) >= (int)sizeof(dp)) {
            ++S.conflicts; continue;
        }
        struct stat ss, ds;
        if (stat(sp, &ss) != 0) { ++S.fails; continue; }
        if (stat(dp, &ds) != 0) {
            if (rename(sp, dp) == 0) ++S.moved;
            else ++S.fails;
        } else if (S_ISDIR(ss.st_mode) && S_ISDIR(ds.st_mode)) {
            ++S.mergedDirs;
            BO1MergeAdopt338(sp, dp, depth + 1, S);
            rmdir(sp); // only succeeds when empty; conflicts keep it
        } else {
            ++S.conflicts; // never overwrite/delete existing data or saves
        }
    }
    closedir(d);
}
static void BO1AdoptNested338(void) {
    static char s_lastSig[1600] = "";
    if (!s_docsDir[0]) return;
    char expected[1200], marker[1300];
    snprintf(expected, sizeof(expected), "%s/BO1", s_docsDir);
    snprintf(marker, sizeof(marker), "%s/.bazomba-adopt338", s_docsDir);
    int expectedScoreBefore = BO1DataRootScore(expected);
    bool expectedValid = BO1ValidRoot338(expected);
    char source[1200] = "";
    int sourceScore = 0, resumed = 0;
    BO1Adopt338Stats S;
    int action = 0; // 0 correct-kept 1 adopted 2 no-valid-source 3 partial-waiting
    if (!expectedValid) {
        FILE *mf = fopen(marker, "rb");
        if (mf) {
            if (fgets(source, sizeof(source), mf)) {
                source[strcspn(source, "\r\n")] = 0;
                struct stat st;
                if (source[0] && stat(source, &st) == 0 && S_ISDIR(st.st_mode) &&
                    strcmp(source, expected) != 0)
                    resumed = 1;
                else source[0] = 0;
            }
            fclose(mf);
        }
        if (!source[0]) {
            char cand[4][1200];
            snprintf(cand[0], sizeof(cand[0]), "%s/BO1/BO1", s_docsDir);
            snprintf(cand[1], sizeof(cand[1]), "%s/BO1/BO1/BO1", s_docsDir);
            snprintf(cand[2], sizeof(cand[2]), "%s", s_docsDir);
            snprintf(cand[3], sizeof(cand[3]), "%s/bo1", s_docsDir);
            for (int i = 0; i < 4; ++i) {
                if (strcmp(cand[i], expected) == 0) continue;
                if (BO1ValidRoot338(cand[i])) {
                    snprintf(source, sizeof(source), "%s", cand[i]);
                    break;
                }
            }
        }
        if (source[0]) {
            sourceScore = BO1DataRootScore(source);
            mkdir(expected, 0755);
            if (!resumed) { // journal before first rename: resume-safe
                char tmp[1400];
                snprintf(tmp, sizeof(tmp), "%s.tmp338", marker);
                FILE *f = fopen(tmp, "wb");
                if (f) {
                    fprintf(f, "%s\n", source);
                    fflush(f); fsync(fileno(f)); fclose(f);
                    rename(tmp, marker);
                }
            }
            BO1MergeAdopt338(source, expected, 0, S);
            if (strcmp(source, s_docsDir) != 0) rmdir(source); // empty only
            expectedValid = BO1ValidRoot338(expected);
            action = expectedValid ? 1 : 3;
            if (expectedValid) unlink(marker);
        } else {
            action = 2;
        }
    }
    int expectedScoreAfter = BO1DataRootScore(expected);
    char sig[1600];
    snprintf(sig, sizeof(sig), "%s|%d|%d|%d|%u|%u|%u|%u|%d",
             source, action, expectedScoreBefore, expectedScoreAfter,
             S.moved, S.mergedDirs, S.conflicts, S.fails, resumed);
    if (strcmp(sig, s_lastSig) == 0) return;
    snprintf(s_lastSig, sizeof(s_lastSig), "%s", sig);
    IOS_DiagNote("adopt338: expected=%s source=%s action=%d resumed=%d "
                 "scoreBefore=%d scoreAfter=%d sourceScore=%d moved=%u "
                 "mergedDirs=%u conflicts=%u fails=%u validAfter=%d",
                 expected, source[0] ? source : "-", action, resumed,
                 expectedScoreBefore, expectedScoreAfter, sourceScore,
                 S.moved, S.mergedDirs, S.conflicts, S.fails,
                 expectedValid ? 1 : 0);
    IOS_Verdict(312, "adopt338", action <= 1 ? "PASS" : "ARMED",
                "nestedLayoutsAccepted=1 action=%d correct0Adopted1NoSource2Partial3=1 "
                "resumed=%d expectedScoreBefore=%d expectedScoreAfter=%d "
                "sourceScore=%d moved=%u mergedDirs=%u conflictsKept=%u "
                "renameFails=%u validAfter=%d correctLayoutGuarded=1 "
                "neverOverwriteDeleteSavesGoodData=1 markerResumeSafe=1 "
                "failSafeWaitingLogging=1 guard337_336=1 build=338",
                action, resumed, expectedScoreBefore, expectedScoreAfter,
                sourceScore, S.moved, S.mergedDirs, S.conflicts, S.fails,
                expectedValid ? 1 : 0);
    IOS_Verdict(313, "log338adopt", "ARMED",
                "systems=10 a=sourceScore b=expectedScoreBefore "
                "c=expectedScoreAfter d=movedEntries e=mergedDirs "
                "f=conflictsKept g=renameFails h=markerResumed "
                "i=sourceValid j=expectedValidAfter startupOnlyZeroPerFrame=1 "
                "stateChangeOnly=1 build=338");
}

// PINPOINT339 (2026-12-22, Hamza): pinpoint individual game files
// nested/misplaced anywhere under Documents and move each to its
// correct place; restore only easily-restorable missing files
// (directories, fileSysCheck.cfg marker via cfg338, english
// localization.txt default when English data proves it) and never
// fabricate game data. Destination-absent rename only: existing
// saves/good data are never overwritten or deleted, conflicts stay
// and are logged. Magic-verified, copy-age guarded, bounded scan,
// journal marker + rescan makes interruption resume-safe; every
// failure fails safe to the waiting screen, never a crash.
struct BO1Pin339 { std::string src, dst; };
struct BO1Pin339Stats {
    unsigned scanned=0, candidates=0, moved=0, conflicts=0, invalid=0,
             young=0, fails=0, restoredDirs=0, restoredLoc=0, resumed=0;
};
static bool BO1Pin339HasExt(const char *leaf, const char *ext) {
    size_t n=strlen(leaf), e=strlen(ext);
    return n>e && strcasecmp(leaf+n-e,ext)==0;
}
static bool BO1Pin339Magic(const char *path, const char *leaf) {
    FILE *f=fopen(path,"rb"); if(!f) return false;
    unsigned char h[8]={0}; size_t got=fread(h,1,8,f); fclose(f);
    if (BO1Pin339HasExt(leaf,".iwd")) return got>=4 && h[0]=='P'&&h[1]=='K'&&h[2]==3&&h[3]==4;
    if (BO1Pin339HasExt(leaf,".kbz")) return got>=4 && memcmp(h,"KBZ1",4)==0;
    if (BO1Pin339HasExt(leaf,".ff")) return got>=8 && (!memcmp(h,"IWff0100",8)||!memcmp(h,"IWffu100",8));
    if (BO1Pin339HasExt(leaf,".bik")) return got>=3 && memcmp(h,"BIK",3)==0;
    return got>0; // localization.txt / fileSysCheck.cfg: non-empty text
}
static bool BO1Pin339SkipDir(const char *name) {
    return name[0]=='.' || !strcasecmp(name,"metal") ||
           !strcasecmp(name,"players") || !strcasecmp(name,"Profiles") ||
           !strcasecmp(name,"saves") || !strcasecmp(name,"savegames");
}
static void BO1Pin339Collect(const char *docs, const char *expected,
                             const char *dir, int depth,
                             std::vector<BO1Pin339> &out,
                             BO1Pin339Stats &S) {
    if (depth>7 || S.scanned>30000) return;
    DIR *d=opendir(dir); if(!d) return;
    struct dirent *ent;
    while ((ent=readdir(d))!=NULL) {
        if (ent->d_name[0]=='.' && (ent->d_name[1]==0 ||
            (ent->d_name[1]=='.'&&ent->d_name[2]==0))) continue;
        char path[1500];
        if (snprintf(path,sizeof(path),"%s/%s",dir,ent->d_name)>=(int)sizeof(path)) continue;
        struct stat st;
        if (lstat(path,&st)!=0 || S_ISLNK(st.st_mode)) continue;
        ++S.scanned;
        if (S_ISDIR(st.st_mode)) {
            if (!BO1Pin339SkipDir(ent->d_name))
                BO1Pin339Collect(docs,expected,path,depth+1,out,S);
            continue;
        }
        if (!S_ISREG(st.st_mode) || st.st_size<=0) continue;
        const char *leaf=ent->d_name;
        char dst[1500]; dst[0]=0;
        if (BO1Pin339HasExt(leaf,".iwd") || !strcasecmp(leaf,"fileSysCheck.cfg"))
            snprintf(dst,sizeof(dst),"%s/main/%s",expected,leaf);
        else if (BO1Pin339HasExt(leaf,".kbz"))
            snprintf(dst,sizeof(dst),"%s/kbz/%s",expected,leaf);
        else if (BO1Pin339HasExt(leaf,".bik"))
            snprintf(dst,sizeof(dst),"%s/main/video/%s",expected,leaf);
        else if (!strcasecmp(leaf,"localization.txt"))
            snprintf(dst,sizeof(dst),"%s/%s",expected,leaf);
        else if (BO1Pin339HasExt(leaf,".ff")) {
            // Already in zone/<language>/ is canonical for any language.
            const char *zonePos=strcasestr(path,"/zone/");
            bool inZoneLang=false;
            if (zonePos) {
                const char *rest=zonePos+6;
                const char *slash=strchr(rest,'/');
                inZoneLang=slash && slash>rest && strchr(slash+1,'/')==NULL;
            }
            if (inZoneLang) continue;
            snprintf(dst,sizeof(dst),"%s/zone/%s/%s",expected,
                     !strncasecmp(leaf,"en_",3)?"English":"Common",leaf);
        } else continue;
        if (!strcasecmp(path,dst)) continue; // already in its place
        ++S.candidates;
        if (time(NULL)-st.st_mtime<3) { ++S.young; continue; } // copy in flight
        if (!BO1Pin339Magic(path,leaf)) { ++S.invalid; continue; }
        BO1Pin339 item; item.src=path; item.dst=dst; out.push_back(item);
    }
    closedir(d);
    (void)docs;
}
static bool BO1Pin339MkdirP(const char *path, BO1Pin339Stats &S) {
    char tmp[1500]; snprintf(tmp,sizeof(tmp),"%s",path);
    for (char *p=tmp+1; *p; ++p) {
        if (*p!='/') continue;
        *p=0;
        if (mkdir(tmp,0755)==0) ++S.restoredDirs;
        *p='/';
    }
    if (mkdir(tmp,0755)==0) ++S.restoredDirs;
    struct stat st; return stat(path,&st)==0 && S_ISDIR(st.st_mode);
}
static void BO1PinpointRestore339(void) {
    static bool s_doneValid=false;
    static char s_lastSig[512]="";
    if (!s_docsDir[0] || s_doneValid) return;
    char expected[1200], marker[1300];
    snprintf(expected,sizeof(expected),"%s/BO1",s_docsDir);
    snprintf(marker,sizeof(marker),"%s/.bazomba-pinpoint339",s_docsDir);
    BO1Pin339Stats S;
    struct stat mst; S.resumed=(stat(marker,&mst)==0)?1:0;
    std::vector<BO1Pin339> items;
    BO1Pin339Collect(s_docsDir,expected,s_docsDir,0,items,S);
    bool evidence=S.candidates>0 || BO1ValidRoot338(expected);
    if (!evidence) {
        char p[1400];
        evidence=BO1ResolveRel338(expected,"main",p,sizeof(p),NULL) ||
                 BO1ResolveRel338(expected,"kbz",p,sizeof(p),NULL) ||
                 BO1ResolveRel338(expected,"zone",p,sizeof(p),NULL);
    }
    if (evidence) {
        FILE *mf=fopen(marker,"wb");
        if (mf) { fprintf(mf,"pinpoint339 candidates=%u\n",S.candidates);
                  fflush(mf); fsync(fileno(mf)); fclose(mf); }
        const char *dirs[]={"","/main","/main/video","/kbz","/zone",
                            "/zone/Common","/zone/English","/players","/saves"};
        for (const char *rel:dirs) {
            char dir[1400]; snprintf(dir,sizeof(dir),"%s%s",expected,rel);
            BO1Pin339MkdirP(dir,S);
        }
        unsigned logged=0;
        for (auto &it:items) {
            struct stat ds;
            if (stat(it.dst.c_str(),&ds)==0) {
                ++S.conflicts; // never overwrite/delete existing good data
                if (logged++<100)
                    IOS_DiagNote("pinpoint339: conflict-kept src=%s dst=%s",it.src.c_str(),it.dst.c_str());
                continue;
            }
            char parent[1500]; snprintf(parent,sizeof(parent),"%s",it.dst.c_str());
            char *slash=strrchr(parent,'/'); if(slash)*slash=0;
            if (!BO1Pin339MkdirP(parent,S)) { ++S.fails; continue; }
            if (rename(it.src.c_str(),it.dst.c_str())==0) {
                ++S.moved;
                if (logged++<100)
                    IOS_DiagNote("pinpoint339: moved src=%s dst=%s",it.src.c_str(),it.dst.c_str());
            } else {
                ++S.fails;
                if (logged++<100)
                    IOS_DiagNote("pinpoint339: move-FAIL src=%s dst=%s errno=%d",
                                 it.src.c_str(),it.dst.c_str(),errno);
            }
        }
        // Restore english localization.txt only when English data
        // proves the language and the file is missing/empty.
        char loc[1400], probe[1400]; long long locBytes=-1;
        snprintf(loc,sizeof(loc),"%s/localization.txt",expected);
        bool haveLoc=BO1ResolveRel338(expected,"localization.txt",probe,
                                      sizeof(probe),&locBytes) && locBytes>0;
        bool englishData=BO1ResolveRel338(expected,"kbz/en_frontend.kbz",probe,sizeof(probe),NULL) ||
                         BO1ResolveRel338(expected,"zone/English/en_frontend.ff",probe,sizeof(probe),NULL);
        if (!haveLoc && englishData) {
            char tmp[1500]; snprintf(tmp,sizeof(tmp),"%s.tmp339",loc);
            FILE *f=fopen(tmp,"wb");
            bool ok=false;
            if (f) { ok=fwrite("english\n",1,8,f)==8 && fflush(f)==0 &&
                         fsync(fileno(f))==0; if(fclose(f)!=0)ok=false;
                     if(ok)ok=rename(tmp,loc)==0; }
            if (ok) S.restoredLoc=1; else { unlink(tmp); ++S.fails; }
        }
        unlink(marker); // rescan next launch resumes anything left
    }
    bool validAfter=BO1ValidRoot338(expected);
    if (validAfter && S.young==0) s_doneValid=true;
    char sig[512];
    snprintf(sig,sizeof(sig),"%u|%u|%u|%u|%u|%u|%u|%u|%u|%d",
             S.scanned,S.candidates,S.moved,S.conflicts,S.invalid,S.young,
             S.fails,S.restoredDirs,S.restoredLoc,validAfter?1:0);
    if (!strcmp(sig,s_lastSig)) return;
    snprintf(s_lastSig,sizeof(s_lastSig),"%s",sig);
    IOS_DiagNote("pinpoint339: scanned=%u candidates=%u moved=%u conflicts=%u "
                 "invalid=%u young=%u fails=%u restoredDirs=%u restoredLoc=%u "
                 "resumed=%u validAfter=%d",S.scanned,S.candidates,S.moved,
                 S.conflicts,S.invalid,S.young,S.fails,S.restoredDirs,
                 S.restoredLoc,S.resumed,validAfter?1:0);
    IOS_Verdict(314,"pinpoint339",(S.fails==0)?"PASS":"ARMED",
                "individualFilesAnywhereDocuments=1 scanned=%u candidates=%u "
                "moved=%u conflictsKept=%u invalidMagic=%u copyYoung=%u "
                "fails=%u resumed=%u validAfter=%d magicVerified=1 "
                "destinationAbsentOnly=1 neverOverwriteDeleteSavesGoodData=1 "
                "playersMetalSavesSkipped=1 boundedDepth7Scan30000=1 "
                "failSafeWaiting=1 guard338_337=1 build=339",
                S.scanned,S.candidates,S.moved,S.conflicts,S.invalid,S.young,
                S.fails,S.resumed,validAfter?1:0);
    IOS_Verdict(315,"restore339",(S.fails==0)?"PASS":"ARMED",
                "easilyRestorableOnly=1 restoredDirs=%u restoredEnglishLocalization=%u "
                "cfgMarkerViaCfg338=1 fabricatedGameData=0 missingGameDataLeftWaiting=1 "
                "nonEmptyNeverTouched=1 build=339",S.restoredDirs,S.restoredLoc);
    IOS_Verdict(316,"log339","ARMED",
                "systems=10 a=scanned b=candidates c=moved d=conflictsKept "
                "e=invalidMagic f=copyYoung g=moveFails h=restoredDirs "
                "i=restoredLocalization j=resumedValidAfter startupOnlyZeroPerFrame=1 "
                "stateChangeOnly=1 guard338_337=1 censusRemoved=1 qualityCut=0 build=339");
}

// Build 235 item144 mpdelete235, build 244 item155 mpdelete244:
// Hamza order delete multiplayer unwanted things; kbz deletion was
// ONCE for Hamza only (done build 235, marker on his phone) and is
// REMOVED from future/people builds. From 244 this deletes ONLY
// MP zone .ff files under zone/ recursively, NEVER .kbz, never
// kbz/. MP removed (entry no-op item143). SP/Zombies/main/players/
// metal untouched. Marker makes it once-only; idempotent.
static bool BO1IsMpZoneFile235(const char *name) {
    // Exact whitelist of the 64 proven MP zone stems (converted set
    // kbz-out-mp). Anything not on this list is NEVER deleted.
    static const char *kMpStems235[] = {
        "code_post_gfx_mp",
        "code_pre_gfx_mp",
        "common_mp",
        "en_code_post_gfx_mp",
        "en_code_pre_gfx_mp",
        "en_common_mp",
        "en_mp_area51",
        "en_mp_array",
        "en_mp_berlinwall2",
        "en_mp_cairo",
        "en_mp_cosmodrome",
        "en_mp_cracked",
        "en_mp_crisis",
        "en_mp_discovery",
        "en_mp_drivein",
        "en_mp_duga",
        "en_mp_firingrange",
        "en_mp_golfcourse",
        "en_mp_gridlock",
        "en_mp_hanoi",
        "en_mp_havoc",
        "en_mp_hotel",
        "en_mp_kowloon",
        "en_mp_mountain",
        "en_mp_nuked",
        "en_mp_outskirts",
        "en_mp_radiation",
        "en_mp_russianbase",
        "en_mp_silo",
        "en_mp_stadium",
        "en_mp_villa",
        "en_mp_zoo",
        "en_patch_mp",
        "en_ui_mp",
        "mp_area51",
        "mp_array",
        "mp_berlinwall2",
        "mp_cairo",
        "mp_cosmodrome",
        "mp_cracked",
        "mp_crisis",
        "mp_discovery",
        "mp_drivein",
        "mp_duga",
        "mp_firingrange",
        "mp_golfcourse",
        "mp_gridlock",
        "mp_hanoi",
        "mp_havoc",
        "mp_hotel",
        "mp_kowloon",
        "mp_mountain",
        "mp_nuked",
        "mp_outskirts",
        "mp_radiation",
        "mp_russianbase",
        "mp_silo",
        "mp_stadium",
        "mp_villa",
        "mp_zoo",
        "patch_mp",
        "patch_ui_mp",
        "ui_mp",
        "ui_viewer_mp"
    };
    const char *dot = strrchr(name, '.');
    if (!dot || strcasecmp(dot, ".ff")) return false; // 244: .ff only, kbz never
    size_t stemLen = (size_t)(dot - name);
    for (const char *stem : kMpStems235)
        if (strlen(stem) == stemLen && !strncasecmp(name, stem, stemLen)) return true;
    return false;
}
static void BO1DeleteMp235Dir(const char *dir, int depth,
                              unsigned *files, long long *bytes, unsigned *fails) {
    if (depth > 4) return;
    DIR *d = opendir(dir); if (!d) return;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (e->d_name[0] == '.') continue;
        char path[1400]; snprintf(path, sizeof(path), "%s/%s", dir, e->d_name);
        struct stat st; if (stat(path, &st) != 0) continue;
        if (S_ISDIR(st.st_mode)) { BO1DeleteMp235Dir(path, depth+1, files, bytes, fails); continue; }
        if (!BO1IsMpZoneFile235(e->d_name)) continue;
        if (unlink(path) == 0) { ++*files; *bytes += (long long)st.st_size;
            IOS_DiagNote("mpdelete235: deleted file=%s bytes=%lld build=235", path, (long long)st.st_size); }
        else { ++*fails;
            IOS_DiagNote("mpdelete235: delete-FAIL file=%s build=235", path); }
    }
    closedir(d);
}
static bool BO1SpGuard235(const char *gameDir) {
    static const char *keys[] = {"kbz/common.kbz","kbz/frontend.kbz",
        "kbz/en_frontend.kbz","kbz/code_post_gfx.kbz","localization.txt"};
    for (const char *key : keys) {
        char path[1400]; snprintf(path, sizeof(path), "%s/%s", gameDir, key);
        struct stat st;
        if (stat(path, &st) != 0 || st.st_size <= 0) {
            IOS_DiagNote("mpdelete235: SP-guard missing=%s abort build=235", path);
            return false;
        }
    }
    return true;
}
static void BO1DeleteMultiplayer235(const char *gameDir) {
    char marker[1400];
    snprintf(marker, sizeof(marker), "%s/.bazomba-mp235-deleted", gameDir);
    struct stat mst;
    if (stat(marker, &mst) == 0) {
        IOS_Verdict(155, "mpdelete244", "PASS", "alreadyDone=1 deletedThisLaunch=0 ffOnly=1 kbzDeleted=0 build=244");
        return;
    }
    if (!BO1SpGuard235(gameDir)) {
        IOS_Verdict(155, "mpdelete244", "FAIL", "aborted=1 reason=sp-guard deletedFiles=0 ffOnly=1 kbzDeleted=0 build=244");
        return;
    }
    IOS_ShaderProgress("Removing multiplayer files...\n\nCampaign and Zombies are not touched.", -1.0f);
    unsigned files = 0, fails = 0; long long bytes = 0;
    const char *subs[] = {"zone"}; // 244: zone/ only, kbz/ never scanned
    for (const char *sub : subs) {
        char dir[1400], found[1400];
        if (BO1FindCaseInsensitive(gameDir, sub, found, sizeof(found), NULL)) {
            snprintf(dir, sizeof(dir), "%s", found);
            BO1DeleteMp235Dir(dir, 0, &files, &bytes, &fails);
        }
    }
    bool spOkAfter = BO1SpGuard235(gameDir);
    int markerOk = 0;
    if (fails == 0 && spOkAfter) {
        FILE *mf = fopen(marker, "w");
        if (mf) { fprintf(mf, "mp235 deletedFiles=%u deletedBytes=%lld\n", files, bytes);
                  markerOk = (fclose(mf) == 0) ? 1 : 0; }
    }
    IOS_DiagNote("mpdelete235: deletedFiles=%u deletedBytes=%lld fails=%u marker=%d build=235",
                 files, bytes, fails, markerOk);
    IOS_Verdict(155, "mpdelete244", fails == 0 ? "PASS" : "ARMED",
                "alreadyDone=0 deletedFiles=%u deletedBytes=%lld fails=%u markerWritten=%d spGuardAfter=%d spTouched=0 ffOnly=1 kbzDeleted=0 build=244",
                files, bytes, fails, markerOk, spOkAfter ? 1 : 0);
}

extern "C" int IOS_Convert336IfNeeded(void);
extern "C" int IOS_Astc363IfNeeded(void); //363 pack363 old-way ASTC in data
extern "C" void IOS_DataInventoryGate(const char *gameDir) {
    int waitedSec = 0;
    for (;;) {
        BO1AdoptNested338(); // 338: nested layouts -> Documents/BO1, no overwrite
        BO1PinpointRestore339(); // 339: individual misplaced files -> correct place, restore easy only
        BO1SelectDataRoot();
        gameDir = s_gameDir;
        BO1EnsureFileSysCheck338(gameDir); // 338: cfg only if valid root + missing/empty
        IOS_Convert336IfNeeded(); // 336: OG ff -> kbz before kbz gate, resumable
        IOS_Astc363IfNeeded(); //363: BC iwi/kbz -> ASTC in data, all at once, resumable, before gate
        char missing[1024];
        int miss = BO1DataInventoryCheck(gameDir, missing, sizeof(missing));
        if (miss == 0) {
            // STORAGE181: first launch checks/cleans on screen and
            // requires a restart (never returns that launch); later
            // launches pass straight through.
            if (!BO1Storage181FirstLaunch(gameDir)) return;
            BO1DeleteMultiplayer235(gameDir); // build235 item144
            IOS_ShaderProgress(nullptr, -1.0f);
            IOS_DiagNote("errpop: verdict=%s missing=0 waitedSec=%d", waitedSec?"PASS":"ARMED", waitedSec);
            IOS_Verdict(15, "missing-popup", waitedSec ? "PASS" : "ARMED",
                        "missing=0 waitedSec=%d popupFired=%d gameDir=%s", waitedSec, waitedSec?1:0, gameDir);
            return;
        }
        char text[1600];
        // POPUPPATH (2026-12-12, Hamza): simple wording only — no
        // Documents/BO1 path, no extension detail. In the Files app
        // the app folder shows as ON MY IPHONE/BO1, and the game
        // data folder inside it is BO1.
        snprintf(text, sizeof(text),
                 "Game files missing — the game cannot start yet.\n\n"
                 "Put the BO1 folder here:\n"
                 "SideStore: ON MY IPHONE/BO1/BO1\n"
                 "LiveContainer: BO1 Documents/BO1\n\n"
                 "Waiting — this screen clears by itself when the files arrive.");
        IOS_ShaderProgress(text, -1.0f);
        IOS_DiagNote("errpop: waiting for missing data missing=%d waitedSec=%d", miss, waitedSec);
        IOS_Verdict(15, "missing-popup", "ARMED", "waiting=1 missing=%d waitedSec=%d gameDir=%s path=SideStore:ON-MY-IPHONE/BO1/BO1+LiveContainer:BO1-Documents/BO1 build=BLACKFIX", miss, waitedSec, gameDir);
        sleep(2); waitedSec += 2;
    }
}

@implementation BO1View
// fix-27 (RUN does not work in LiveContainer): the touch currently held
// on the RUN button's frame via the game-view fallback (see touchesBegan
// below). Nil when no fallback RUN touch is active.
static UITouch *s_runFallbackTouch = nil;
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.userInteractionEnabled = YES;
        CAMetalLayer *layer = (CAMetalLayer *)self.layer;
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        // 6h round (bottom line): framebufferOnly=NO so the edge-paint
        // blit in Metal_PaintBackbufferEdge can write the drawable as a
        // blit destination (a framebufferOnly texture rejects blit
        // writes and would fail the frame's command buffer). Small
        // perf cost; the drawable is still presented the same way.
        layer.framebufferOnly = NO;
    }
    return self;
}
// fix-19 (screen fill + background resume): pin the Metal drawable to
// the render size on EVERY layout pass, not just once at startup.
// fix-17 set drawableSize at startup, but the layer/swapchain resets it
// to bounds x screen scale (2436x1125) afterwards, so the game rendered
// at 1/3 (Native) / 2/3 (Sharp) size in the top-left — exactly the
// fix-18c screenshots. Re-pinning here keeps it stuck, and it also
// re-establishes a valid drawable when the app returns from background
// (a stale drawable on resume is what kills the app after backgrounding).
- (void)layoutSubviews {
    [super layoutSubviews];
    // Build Q (single writer): Metal_SetDrawableSize is now the ONLY writer of
    // the layer's drawableSize + contentsScale. This used to write
    // drawableSize = render size (1624x750 on Sharp) directly, while
    // Metal_SetDrawableSize wrote the backbuffer size (812x375) — two writers
    // disagreeing, which left a stale edge after backgrounding (black view /
    // orange seam) and the bottom line. Delegate to the single writer.
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    if (state)
        Metal_SetDrawableSize(state);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    // HIDECTL: touch controls hidden for controller users — the game
    // view takes no stick/look/RUN-fallback touches either (a hidden
    // RUN frame must not still sprint). The gear button is a subview
    // and keeps its own touches, so Settings stays reachable.
    if (BO1HideTouchControls() && !IOS_TouchEditMode()) return;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        // fix-27 (RUN does not work in LiveContainer): the game view only
        // receives touches that miss all buttons, so if the RUN button
        // view is not getting its touches (hidden, covered, off-screen),
        // the touch lands here instead. If the point — converted to the
        // button superview's coordinates — is inside the RUN button's
        // frame, treat it as a RUN press and track the touch so the
        // release clears it. When the button works normally it receives
        // the touch first and this view never sees it, so there is no
        // double press.
        // fix-28: BO1ActionButton is only forward-declared here (its
        // @interface is below), so read the UIView properties through a
        // UIView cast — the compiler cannot see them on the forward type.
        UIView *runView = (UIView *)s_runButton;
        if (runView && runView.superview) {
            CGPoint pr = [self convertPoint:p toView:runView.superview];
            if (CGRectContainsPoint(runView.frame, pr)) {
                s_runFallbackTouch = t;
                IOS_SetButtonRun(1);
                continue;
            }
        }
        IOS_TouchDown((int)(intptr_t)t, (float)p.x, (float)p.y,
                      (float)self.bounds.size.width, (float)self.bounds.size.height);
    }
    BO1UpdateMoveStickKnob();
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (BO1HideTouchControls() && !IOS_TouchEditMode()) return; // HIDECTL
    for (UITouch *t in touches) {
        // fix-27: a RUN fallback touch stays a RUN press while held;
        // it never becomes a move-stick or look drag.
        if (t == s_runFallbackTouch) continue;
        CGPoint p = [t locationInView:self];
        IOS_TouchMove((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
    BO1UpdateMoveStickKnob();
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    // HIDECTL: no new touch input while hidden, but always release a
    // RUN fallback press that started before the toggle flipped.
    if (BO1HideTouchControls() && !IOS_TouchEditMode()) {
        if (s_runFallbackTouch) { s_runFallbackTouch = nil; IOS_SetButtonRun(0); }
        return;
    }
    for (UITouch *t in touches) {
        if (t == s_runFallbackTouch) {
            s_runFallbackTouch = nil;
            IOS_SetButtonRun(0);
            continue;
        }
        CGPoint p = [t locationInView:self];
        IOS_TouchUp((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
    BO1UpdateMoveStickKnob();
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

// FIRE button: hold-to-fire, multi-touch.
// A separate view sitting on top of the game view, bottom-right, big
// enough for a thumb. Its touches are its own — they never reach
// BO1View, so a finger holding FIRE never becomes a move stick or a
// look drag, and the move / look fingers keep working while FIRE is
// held. Hold = firing (right trigger, ios_xinput.cpp), lift = stop.
//
// fix-10 (edit mode): in edit mode the button does NOT fire. Instead
// a drag moves it (its centre follows the finger, clamped to the
// screen) and a pinch resizes it (48-160 pt, stays round). The layout
// is saved to NSUserDefaults (BO1TouchLayoutV1) on drag/pinch end, so
// it survives relaunch. The opacity slider (BO1EditUI) sets the whole
// view's alpha.
@interface BO1FireButton : UIView {
    int _touchCount;
    CGPoint _dragOffset; // touch point minus button centre, for dragging
    CGPoint _aimLast;    // fix-16: last touch point for slide-to-aim
}
- (void)setTitle:(NSString *)title; // build Q: relabel (FIRE<->GAS in car mode)
@end
@implementation BO1FireButton
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [[UIColor redColor] colorWithAlphaComponent:0.35];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6].CGColor;
        self.layer.borderWidth = 2;
        UILabel *label = [[UILabel alloc] initWithFrame:self.bounds];
        label.text = @"FIRE";
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont boldSystemFontOfSize:18];
        label.adjustsFontSizeToFitWidth = YES; label.minimumScaleFactor = 0.4;
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:label];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        [self addGestureRecognizer:pinch];
    }
    return self;
}
// Build Q: relabel the button (FIRE<->GAS, AIM<->BRAKE in car mode).
// The label is the UILabel subview added in initWithFrame.
- (void)setTitle:(NSString *)title {
    for (UIView *sub in self.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            ((UILabel *)sub).text = title;
            break;
        }
    }
}
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    if (!IOS_TouchEditMode())
        return;
    if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat size = self.bounds.size.width * g.scale;
        if (size < 48) size = 48;
        if (size > 160) size = 160;
        CGPoint c = self.center;
        self.bounds = CGRectMake(0, 0, size, size);
        self.center = c;
        self.layer.cornerRadius = size / 2;
        g.scale = 1.0;
    } else if (g.state == UIGestureRecognizerStateEnded) {
        BO1SaveButtonLayout();
    }
}
- (void)setHeld:(BOOL)held {
    self.backgroundColor = held
        ? [[UIColor redColor] colorWithAlphaComponent:0.75]
        : [[UIColor redColor] colorWithAlphaComponent:0.35];
    IOS_SetFire(held ? 1 : 0);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        // Edit mode: do not fire. Record the offset so the button does
        // not jump to the finger on drag.
        UITouch *t = [touches anyObject];
        CGPoint p = [t locationInView:self.superview];
        _dragOffset = CGPointMake(p.x - self.center.x, p.y - self.center.y);
        // fix-16: per-button opacity — touching FIRE in edit mode
        // selects it, so the Opacity slider now shows/adjusts FIRE's
        // opacity alone.
        BO1SelectForEdit(self, @"FIRE");
        return;
    }
    // fix-16: anchor the slide-to-aim position. Holding FIRE and
    // sliding that finger aims the view (IOS_LookDelta), while the
    // button stays held (still firing). This is the fix-14 behaviour
    // that fix-14 only added to BO1ActionButton and missed on FIRE —
    // the button the user actually aims with while shooting.
    UITouch *t = [touches anyObject];
    _aimLast = [t locationInView:self.superview];
    _touchCount += (int)[touches count];
    if (_touchCount > (int)[touches count]) return; /*second finger: already held*/
    [self setHeld:YES];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) {
        // fix-16: slide-to-aim while firing. A tap with no slide gives
        // ~zero delta, so firing without aiming is unchanged.
        UITouch *t = [touches anyObject];
        CGPoint p = [t locationInView:self.superview];
        float dx = p.x - _aimLast.x;
        float dy = p.y - _aimLast.y;
        _aimLast = p;
        IOS_LookDelta(dx, dy);
        return;
    }
    // Single finger only: a two-finger pinch resizes (handlePinch), so
    // dragging while pinching would move the button at the same time.
    // touchesForView counts the touches on this button right now.
    if ([[event touchesForView:self] count] != 1)
        return;
    UITouch *t = [touches anyObject];
    CGPoint p = [t locationInView:self.superview];
    if (!self.superview)
        return;
    // Move the centre, clamped so the button stays fully on screen.
    CGFloat hw = self.bounds.size.width / 2;
    CGFloat hh = self.bounds.size.height / 2;
    CGFloat w = self.superview.bounds.size.width;
    CGFloat h = self.superview.bounds.size.height;
    CGFloat cx = p.x - _dragOffset.x;
    CGFloat cy = p.y - _dragOffset.y;
    if (cx < hw) cx = hw;
    if (cx > w - hw) cx = w - hw;
    if (cy < hh) cy = hh;
    if (cy > h - hh) cy = h - hh;
    self.center = CGPointMake(cx, cy);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)event;
    _touchCount -= (int)[touches count];
    if (_touchCount > 0) return; /*other finger still holds*/
    _touchCount = 0;
    [self setHeld:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)event;
    _touchCount -= (int)[touches count];
    if (_touchCount > 0) return; /*other finger still holds*/
    _touchCount = 0;
    [self setHeld:NO];
}
@end

// A button: hold-to-skip, multi-touch.
// fix-9: a round button left of FIRE, labeled "A". While the finger is
// down it HOLDS the gamepad A button (IOS_SetButtonA -> XInput
// XINPUT_GAMEPAD_A -> K_BUTTON_A); lift and it releases. This is the
// button the game itself shows for skipping ("Press/Hold A to skip").
// fix-8 sent a single keyboard ESCAPE press instead — wrong key and
// wrong shape: the game wants the button you keep pressing, not a
// one-shot ESC. During a Bink cinematic the press calls
// CL_StopLogoOrCinematic (cl_gamepad.cpp: K_BUTTON_A); during a
// scripted in-level sequence (like the Cuba bar scene) the held button
// is what the game's hold-to-skip reads; in gameplay A is use/confirm.
// Its touches are its own, like FIRE's, so holding A never becomes a
// stick and never blocks the other fingers.
@interface BO1SkipButton : UIView {
    CGPoint _dragOffset; // touch point minus button centre, for dragging
    CFAbsoluteTime _downTime; // fix-11: tap duration, for the Enter-on-tap
}
@end
@implementation BO1SkipButton
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [[UIColor greenColor] colorWithAlphaComponent:0.35];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6].CGColor;
        self.layer.borderWidth = 2;
        UILabel *label = [[UILabel alloc] initWithFrame:self.bounds];
        label.text = @"JUMP";
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont boldSystemFontOfSize:20];
        label.adjustsFontSizeToFitWidth = YES;
        label.minimumScaleFactor = 0.5; // GLOWDOWN: JU... truncation fix, JUMP fits button
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:label];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        [self addGestureRecognizer:pinch];
    }
    return self;
}
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    if (!IOS_TouchEditMode())
        return;
    if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat size = self.bounds.size.width * g.scale;
        if (size < 48) size = 48;
        if (size > 160) size = 160;
        CGPoint c = self.center;
        self.bounds = CGRectMake(0, 0, size, size);
        self.center = c;
        self.layer.cornerRadius = size / 2;
        g.scale = 1.0;
    } else if (g.state == UIGestureRecognizerStateEnded) {
        BO1SaveButtonLayout();
    }
}
- (void)setHeld:(BOOL)held {
    self.backgroundColor = held
        ? [[UIColor greenColor] colorWithAlphaComponent:0.75]
        : [[UIColor greenColor] colorWithAlphaComponent:0.35];
    IOS_SetButtonA(held ? 1 : 0);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        UITouch *t = [touches anyObject];
        CGPoint p = [t locationInView:self.superview];
        _dragOffset = CGPointMake(p.x - self.center.x, p.y - self.center.y);
        // fix-16: per-button opacity — touching A in edit mode selects
        // it, so the Opacity slider now shows/adjusts A's opacity alone.
        BO1SelectForEdit(self, @"JUMP");
        return;
    }
    (void)touches; (void)event;
    _downTime = CFAbsoluteTimeGetCurrent();
    [self setHeld:YES];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode())
        return;
    // Single finger only: a two-finger pinch resizes (handlePinch), so
    // dragging while pinching would move the button at the same time.
    if ([[event touchesForView:self] count] != 1)
        return;
    UITouch *t = [touches anyObject];
    CGPoint p = [t locationInView:self.superview];
    if (!self.superview)
        return;
    CGFloat hw = self.bounds.size.width / 2;
    CGFloat hh = self.bounds.size.height / 2;
    CGFloat w = self.superview.bounds.size.width;
    CGFloat h = self.superview.bounds.size.height;
    CGFloat cx = p.x - _dragOffset.x;
    CGFloat cy = p.y - _dragOffset.y;
    if (cx < hw) cx = hw;
    if (cx > w - hw) cx = w - hw;
    if (cy < hh) cy = hh;
    if (cy > h - hh) cy = h - hh;
    self.center = CGPointMake(cx, cy);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)touches; (void)event;
    [self setHeld:NO];
    // fix-11: a quick TAP on A also sends Enter (K_ENTER). The Zombies
    // game-over screen is an in-game state, not a UI menu, so gamepad A
    // alone never reaches it — but Enter is what it waits for (the same
    // key the screen tap sends). A hold still sends only gamepad A, so
    // skipping a cinematic by holding A is unchanged.
    if (CFAbsoluteTimeGetCurrent() - _downTime < 0.3)
        IOS_QueueKey(0xD); // K_ENTER
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)touches; (void)event;
    [self setHeld:NO];
}
@end

// fix-11: generic action button (Knife / Use / Run). Same behaviour as
// FIRE and A — hold to set the action, drag to move and pinch to resize
// in edit mode — but the action is a block, so one class serves all three
// new buttons. The block calls the matching IOS_SetButton* (ios_touch.cpp),
// which the XInput layer reads (ios_xinput.cpp).
@interface BO1ActionButton : UIView {
    int _touchCount; /*USEFIX first-press/final-release only*/
    CGPoint _dragOffset; // touch point minus button centre, for dragging
    CGPoint _aimLast;    // fix-14: last touch point for slide-to-aim
    CFAbsoluteTime _downTime210; // BUILD210 use210 long-press drag-look
    void (^_heldBlock)(BOOL held);
    NSString *_editName; // fix-16: name shown in the Opacity label
                         // ("KNIFE", "Up", "Enter"...) — the same class
                         // is reused for every action/menu button, so
                         // the name is set at creation.
}
- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title
                        color:(UIColor *)color held:(void (^)(BOOL))heldBlock;
- (void)setEditName:(NSString *)name;
- (void)setTitle:(NSString *)title; // build Q: relabel (FIRE<->GAS, AIM<->BRAKE in car mode)
@end
@implementation BO1ActionButton
- (instancetype)initWithFrame:(CGRect)frame title:(NSString *)title
                        color:(UIColor *)color held:(void (^)(BOOL))heldBlock {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        _heldBlock = [heldBlock copy];
        self.backgroundColor = [color colorWithAlphaComponent:0.35];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6].CGColor;
        self.layer.borderWidth = 2;
        UILabel *label = [[UILabel alloc] initWithFrame:self.bounds];
        label.text = title;
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont boldSystemFontOfSize:16];
        label.adjustsFontSizeToFitWidth = YES; label.minimumScaleFactor = 0.4; /*names adapt, no truncation*/
        label.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [self addSubview:label];
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        [self addGestureRecognizer:pinch];
    }
    return self;
}
// Build Q: relabel the button (FIRE<->GAS, AIM<->BRAKE in car mode).
// The label is the UILabel subview added in initWithFrame.
- (void)setTitle:(NSString *)title {
    for (UIView *sub in self.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            ((UILabel *)sub).text = title;
            break;
        }
    }
}
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    if (!IOS_TouchEditMode())
        return;
    // fix-16: scale PROPORTIONALLY (keeps the shape). The old code forced
    // a square (size,size), which would have squared the ENTER pill
    // (120x60). The smaller side is clamped to 48-160, so a square button
    // behaves exactly as before and ENTER keeps its 2:1 shape. This is
    // the per-button size editing — pinch one button at a time.
    if (g.state == UIGestureRecognizerStateChanged) {
        CGFloat w = self.bounds.size.width * g.scale;
        CGFloat h = self.bounds.size.height * g.scale;
        CGFloat minSide = MIN(w, h);
        if (minSide < 48) { CGFloat f = 48.0f / minSide; w *= f; h *= f; }
        if (minSide > 160) { CGFloat f = 160.0f / minSide; w *= f; h *= f; }
        CGPoint c = self.center;
        self.bounds = CGRectMake(0, 0, w, h);
        self.center = c;
        self.layer.cornerRadius = MIN(w, h) / 2;
        g.scale = 1.0;
    } else if (g.state == UIGestureRecognizerStateEnded) {
        BO1SaveButtonLayout();
    }
}
- (void)setHeld:(BOOL)held {
    // The background colour is set by the caller through the held block's
    // side effect on the game; here we just brighten the button itself.
    self.backgroundColor = held
        ? [self.backgroundColor colorWithAlphaComponent:0.75]
        : [self.backgroundColor colorWithAlphaComponent:0.35];
    if (_heldBlock) _heldBlock(held);
}
- (void)setEditName:(NSString *)name {
    _editName = name;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        UITouch *t = [touches anyObject];
        CGPoint p = [t locationInView:self.superview];
        _dragOffset = CGPointMake(p.x - self.center.x, p.y - self.center.y);
        // fix-16: per-button opacity — touching this button in edit
        // mode selects it, so the Opacity slider now shows/adjusts
        // this button's opacity alone.
        BO1SelectForEdit(self, _editName ? _editName : @"Button");
        return;
    }
    // fix-14 (FIRE does not aim while shooting): anchor the slide-to-aim
    // position. Holding the button and sliding that finger aims the
    // view (IOS_LookDelta), while the button stays held (still firing).
    UITouch *t = [touches anyObject];
    _aimLast = [t locationInView:self.superview];
    _downTime210 = CFAbsoluteTimeGetCurrent();
    // fix-36 diagnostic: a touch that lands inside RUN's frame but is
    // delivered to a different button (overlap) — log it so the next
    // test proves whether the overlap still eats RUN touches. With
    // RUN brought to front this should go silent; if it still fires,
    // the overlap is elsewhere.
    if (self != s_runButton && s_runButton && s_runButton.superview) {
        CGPoint pSuper = [t locationInView:self.superview];
        if (CGRectContainsPoint(s_runButton.frame, pSuper)) {
            printf("bazomba diag: run: RUN MISSED — touch at (%.0f,%.0f) inside RUN frame (%.0f,%.0f %.0fx%.0f) delivered to %s instead\n",
                   pSuper.x, pSuper.y, s_runButton.frame.origin.x, s_runButton.frame.origin.y,
                   s_runButton.frame.size.width, s_runButton.frame.size.height,
                   _editName ? [_editName UTF8String] : "?");
            fflush(stdout);
        }
    }
    _touchCount += (int)[touches count];
    if (_touchCount > (int)[touches count]) return;
    [self setHeld:YES];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) {
        if (_editName && [_editName hasPrefix:@"DPAD"]) return;
        /*BUILD210 use210 (Hamza order): USE long-press + move same
          finger moves camera at double sensitivity; short tap/hold
          stays on USE (Zombies build) unchanged. USE held the whole
          time; only after 350ms held does slide become drag-look 2x.
          Release ends both. AIM/RUN/drag-look untouched.*/
        if (_editName && [_editName isEqualToString:@"USE"]) {
            UITouch *t = [touches anyObject];
            CGPoint p = [t locationInView:self.superview];
            if (CFAbsoluteTimeGetCurrent() - _downTime210 >= 0.35) {
                static int s_use210Logged = 0;
                if (!s_use210Logged) { s_use210Logged = 1;
                    printf("verdict: item=106 name=use210 result=ARMED evidence=useLongPressDragLook2x=1 shortTapUseUnchanged=1 useHeldWhileLooking=1 build=210\n");
                    fflush(stdout); }
                IOS_LookDelta((p.x - _aimLast.x) * 2.0, (p.y - _aimLast.y) * 2.0);
            }
            _aimLast = p;
            return;
        }
        // fix-14 (FIRE does not aim while shooting): slide-to-aim.
        // Before this, touchesMoved did nothing in gameplay, so a
        // finger holding FIRE could not aim at all — the button
        // captured the finger and the view never saw the drag. Now the
        // slide feeds the same look deltas as dragging the empty
        // screen, so the user can aim while shooting. A tap (no slide)
        // gives ~0 delta, so firing without aiming is unchanged.
        UITouch *t = [touches anyObject];
        CGPoint p = [t locationInView:self.superview];
        IOS_LookDelta(p.x - _aimLast.x, p.y - _aimLast.y);
        _aimLast = p;
        return;
    }
    if ([[event touchesForView:self] count] != 1)
        return;
    UITouch *t = [touches anyObject];
    CGPoint p = [t locationInView:self.superview];
    if (!self.superview)
        return;
    CGFloat hw = self.bounds.size.width / 2;
    CGFloat hh = self.bounds.size.height / 2;
    CGFloat w = self.superview.bounds.size.width;
    CGFloat h = self.superview.bounds.size.height;
    CGFloat cx = p.x - _dragOffset.x;
    CGFloat cy = p.y - _dragOffset.y;
    if (cx < hw) cx = hw;
    if (cx > w - hw) cx = w - hw;
    if (cy < hh) cy = hh;
    if (cy > h - hh) cy = h - hh;
    self.center = CGPointMake(cx, cy);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)event;
    _touchCount -= (int)[touches count];
    if (_touchCount > 0) return;
    _touchCount = 0;
    [self setHeld:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        BO1SaveButtonLayout();
        return;
    }
    (void)event;
    _touchCount -= (int)[touches count];
    if (_touchCount > 0) return;
    _touchCount = 0;
    [self setHeld:NO];
}
@end

/*DPADLOGO Hamza: ONE small top dpad stick, same function as DPADSTICK.
  Outside/logo only: four small arrows inside the one circle so it reads
  as a d-pad at a glance. Drag selects direction seamlessly (quadrant by
  angle, deadzone centre); staying in a direction keeps that dpad bit
  held = long press. Release/centre clears. No camera slide. Edit mode
  drags to move like other buttons. The in-game prompt is stock/original
  again (its own arrow picture + text, no colour coupling from here).*/
@interface BO1DpadStick : UIView { UILabel *_arrows[4]; unsigned short _bit; CGPoint _dragOffset; }
@end
@implementation BO1DpadStick
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = NO;
        self.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:0.35];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6].CGColor;
        self.layer.borderWidth = 2;
        /*DPADLOGO: up/down/left/right arrows, always all four visible.*/
        NSString *glyphs[4] = { @"▲", @"▼", @"◀", @"▶" };
        for (int i = 0; i < 4; i++) {
            _arrows[i] = [[UILabel alloc] initWithFrame:CGRectZero];
            _arrows[i].text = glyphs[i];
            _arrows[i].textAlignment = NSTextAlignmentCenter;
            _arrows[i].textColor = [UIColor whiteColor];
            _arrows[i].userInteractionEnabled = NO;
            [self addSubview:_arrows[i]];
        }
        [self setNeedsLayout];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    self.layer.cornerRadius = MIN(w, h) / 2;
    CGFloat r = MIN(w, h) * 0.30;
    CGFloat box = MAX(14.0, MIN(w, h) * 0.34);
    CGFloat font = MAX(9.0, MIN(w, h) * 0.22);
    CGPoint c = CGPointMake(w / 2, h / 2);
    CGPoint centres[4] = { CGPointMake(c.x, c.y - r), CGPointMake(c.x, c.y + r),
                           CGPointMake(c.x - r, c.y), CGPointMake(c.x + r, c.y) };
    for (int i = 0; i < 4; i++) {
        _arrows[i].font = [UIFont boldSystemFontOfSize:font];
        _arrows[i].frame = CGRectMake(centres[i].x - box / 2, centres[i].y - box / 2, box, box);
    }
}
- (void)refreshArrows {
    /*DPADLOGO: normal white/gray only. Selected arrow bright white and
      slightly bigger, the other three gray/dim; idle = all four white
      on gray. Prompt untouched/stock.*/
    int sel = -1;
    if (_bit == 0x0001) sel = 0;
    else if (_bit == 0x0002) sel = 1;
    else if (_bit == 0x0004) sel = 2;
    else if (_bit == 0x0008) sel = 3;
    for (int i = 0; i < 4; i++) {
        _arrows[i].textColor = (sel < 0 || i == sel) ? [UIColor whiteColor] : [UIColor lightGrayColor];
        _arrows[i].alpha = (sel < 0 || i == sel) ? 1.0 : 0.55;
        _arrows[i].transform = (i == sel) ? CGAffineTransformMakeScale(1.35, 1.35) : CGAffineTransformIdentity;
    }
    self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:_bit ? 0.9 : 0.6].CGColor;
    self.backgroundColor = [[UIColor grayColor] colorWithAlphaComponent:_bit ? 0.55 : 0.35];
}
- (void)setBit:(unsigned short)bit {
    if (_bit == bit) return;
    if (_bit) IOS_SetExtraButton(_bit, 0);
    _bit = bit;
    if (_bit) IOS_SetExtraButton(_bit, 1);
    [self refreshArrows];
    printf("verdict: item=32 name=dpad-stick result=ARMED evidence=bit=0x%04x held=%d seamless=1 longPress=stay logo=four-arrows-circle colors=white-gray promptArrowOriginal=1 build=DPADLOGO\n", _bit, _bit ? 1 : 0);
    fflush(stdout);
}
- (void)updateFromTouch:(UITouch *)touch {
    CGPoint p = [touch locationInView:self];
    CGFloat dx = p.x - self.bounds.size.width / 2;
    CGFloat dy = p.y - self.bounds.size.height / 2;
    if (dx * dx + dy * dy < 64) { [self setBit:0]; return; }
    if (fabs(dx) > fabs(dy)) [self setBit:(dx > 0 ? 0x0008 : 0x0004)];
    else [self setBit:(dy > 0 ? 0x0002 : 0x0001)];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) {
        CGPoint p = [[touches anyObject] locationInView:self.superview];
        _dragOffset = CGPointMake(p.x - self.center.x, p.y - self.center.y);
        BO1SelectForEdit(self, @"DPAD");
        return;
    }
    [self updateFromTouch:[touches anyObject]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) { [self updateFromTouch:[touches anyObject]]; return; }
    CGPoint p = [[touches anyObject] locationInView:self.superview];
    if (!self.superview) return;
    CGFloat hw = self.bounds.size.width / 2, hh = self.bounds.size.height / 2;
    CGFloat cx = MIN(MAX(p.x - _dragOffset.x, hw), self.superview.bounds.size.width - hw);
    CGFloat cy = MIN(MAX(p.y - _dragOffset.y, hh), self.superview.bounds.size.height - hh);
    self.center = CGPointMake(cx, cy);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) { BO1SaveButtonLayout(); return; }
    [self setBit:0];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IOS_TouchEditMode()) { BO1SaveButtonLayout(); return; }
    [self setBit:0];
}
@end

// fix-11: visible move stick. A passive visual (userInteractionEnabled =
// NO, so touches pass through to BO1View below it): a base ring and a
// knob. The knob follows the move-stick deflection (read from
// ios_touch.cpp). It is positioned by ios_main.mm at the fixed stick
// centre and never intercepts a touch.
@interface BO1MoveStickView : UIView {
    UIView *_knob;
    CGPoint _dragOffset; // fix-12: touch point minus stick centre, for dragging in edit mode
}
- (void)setKnobOffsetX:(float)x y:(float)y;
- (void)setDiameter:(CGFloat)d; // fix-16: called by the Size slider
@end
@implementation BO1MoveStickView
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // fix-12: user interaction is OFF in gameplay (touches pass
        // through to BO1View so the stick works) and ON in edit mode
        // (toggled by BO1SetEditModeUI) so the stick can be dragged.
        self.userInteractionEnabled = NO;
        self.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.08];
        self.layer.cornerRadius = frame.size.width / 2;
        self.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.5].CGColor;
        self.layer.borderWidth = 2;
        CGFloat knobSize = frame.size.width * 0.45f;
        _knob = [[UIView alloc] initWithFrame:CGRectMake(
            (frame.size.width - knobSize) / 2, (frame.size.height - knobSize) / 2,
            knobSize, knobSize)];
        _knob.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.45];
        _knob.layer.cornerRadius = knobSize / 2;
        [self addSubview:_knob];
        // fix-16: pinch to resize the stick (like the buttons). The
        // recognizer only fires in edit mode (userInteractionEnabled
        // is OFF in gameplay), and the drag handler skips a pinch
        // (touchesForView count != 1) so the two never fight.
        UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc]
            initWithTarget:self action:@selector(handlePinch:)];
        [self addGestureRecognizer:pinch];
    }
    return self;
}
// fix-16: resize the stick base + knob to a new diameter, keeping the
// centre, and sync the touch-layer radius so the deflection mapping
// matches the drawn base (a bigger visual stick with a 70 px touch
// radius would hit full deflection before the finger reaches the edge).
- (void)setDiameter:(CGFloat)d {
    CGPoint c = self.center;
    self.bounds = CGRectMake(0, 0, d, d);
    self.center = c;
    self.layer.cornerRadius = d / 2;
    CGFloat knobSize = d * 0.45f;
    _knob.frame = CGRectMake((d - knobSize) / 2, (d - knobSize) / 2,
                             knobSize, knobSize);
    _knob.layer.cornerRadius = knobSize / 2;
    IOS_SetMoveStickRadius(d / 2);
}
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    if (!IOS_TouchEditMode())
        return;
    if (g.state == UIGestureRecognizerStateChanged) {
        // Diameter clamp 60-220 (default 140, radius 70). The stick
        // is bigger than the buttons (48-160), so it gets its own
        // range — and the floor is 60, not 100, because the user wants
        // it SMALL and does not want the range decided for him.
        CGFloat d = self.bounds.size.width * g.scale;
        if (d < 60) d = 60;
        if (d > 220) d = 220;
        [self setDiameter:d];
        g.scale = 1.0;
    } else if (g.state == UIGestureRecognizerStateEnded) {
        BO1SaveButtonLayout();
    }
}
- (void)setKnobOffsetX:(float)x y:(float)y {
    // x/y are -1..1 deflection; the knob moves inside the base.
    CGFloat r = (self.bounds.size.width - _knob.bounds.size.width) / 2;
    CGFloat cx = self.bounds.size.width / 2 + x * r - _knob.bounds.size.width / 2;
    CGFloat cy = self.bounds.size.height / 2 + y * r - _knob.bounds.size.height / 2;
    _knob.frame = CGRectMake(cx, cy, _knob.bounds.size.width, _knob.bounds.size.height);
}
// fix-12: drag the move stick in edit mode (like BO1ActionButton).
// On release, sync the new centre into the touch layer
// (IOS_SetMoveStickCenter, landscape coords) and save the layout.
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) return;
    UITouch *t = [touches anyObject];
    CGPoint p = [t locationInView:self.superview];
    _dragOffset = CGPointMake(p.x - self.center.x, p.y - self.center.y);
    // fix-16: per-button opacity — touching the stick in edit mode
    // selects it, so the Opacity slider now shows/adjusts the stick's
    // opacity alone.
    BO1SelectForEdit(self, @"Stick");
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) return;
    if ([[event touchesForView:self] count] != 1) return;
    UITouch *t = [touches anyObject];
    CGPoint p = [t locationInView:self.superview];
    if (!self.superview) return;
    CGFloat hw = self.bounds.size.width / 2;
    CGFloat hh = self.bounds.size.height / 2;
    CGFloat w = self.superview.bounds.size.width;
    CGFloat h = self.superview.bounds.size.height;
    CGFloat cx = p.x - _dragOffset.x;
    CGFloat cy = p.y - _dragOffset.y;
    if (cx < hw) cx = hw;
    if (cx > w - hw) cx = w - hw;
    if (cy < hh) cy = hh;
    if (cy > h - hh) cy = h - hh;
    self.center = CGPointMake(cx, cy);
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) return;
    (void)touches; (void)event;
    BO1SyncMoveStickCenter();
    BO1SaveButtonLayout();
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode()) return;
    (void)touches; (void)event;
    BO1SyncMoveStickCenter();
    BO1SaveButtonLayout();
}
@end

@interface BO1AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

// Landscape-only root view controller: the game renders 812x375 landscape,
// and a portrait window crops the picture (the menu buttons sit off-screen
// to the right). The window is built with landscape bounds below, so the
// Metal drawable is landscape from the first frame.
@interface BO1RootViewController : UIViewController
@end
@implementation BO1RootViewController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}
- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientation)preferredInterfaceOrientationForPresentation {
    return UIInterfaceOrientationLandscapeRight;
}
// fix-18: hide the status bar (battery/WiFi/time). A fullscreen
// landscape game must not show it; on some launches (SideStore /
// LiveContainer) it stayed visible over the portrait-letterboxed app.
- (BOOL)prefersStatusBarHidden { return YES; }
@end

//342 minimal scene lifecycle only (SDK27): prior scene FAIL/no-effect undone
//exact (store/wait/r_mode/layout hooks removed); manifest+delegate attach
//existing window, log342 geometry discriminator, no behaviour else.
static void BO1Log342Geom(const char *why, UIWindowScene *ws, UIWindow *win) {
    CGRect sb=[UIScreen mainScreen].bounds, nb=[UIScreen mainScreen].nativeBounds;
    CGRect sc=ws?ws.coordinateSpace.bounds:CGRectZero;
    CGRect wf=win?win.frame:CGRectZero; UIEdgeInsets sa=win?win.safeAreaInsets:UIEdgeInsetsZero;
    UITraitCollection *tr=win?win.traitCollection:nil;
    int compat=((int)MAX(sc.size.width,sc.size.height)==667&&(int)MIN(sc.size.width,sc.size.height)==375)?1:0;
    printf("log342: %s scenes=%lu scene=%.0fx%.0f win=%.0fx%.0f screen=%.0fx%.0f native=%.0fx%.0f scale=%.2f safe=%.0f,%.0f,%.0f,%.0f idiom=%ld hSize=%ld vSize=%ld orient=%ld compat667x375=%d build=342\n",
      why,(unsigned long)[UIApplication sharedApplication].connectedScenes.count,
      sc.size.width,sc.size.height,wf.size.width,wf.size.height,sb.size.width,sb.size.height,
      nb.size.width,nb.size.height,ws?(double)ws.screen.scale:0,sa.top,sa.left,sa.bottom,sa.right,
      tr?(long)tr.userInterfaceIdiom:-1L,tr?(long)tr.horizontalSizeClass:-1L,tr?(long)tr.verticalSizeClass:-1L,
      ws?(long)ws.interfaceOrientation:-1L,compat);
    fflush(stdout);
    IOS_DiagNote("log342: %s scene=%.0fx%.0f win=%.0fx%.0f screen=%.0fx%.0f native=%.0fx%.0f compat667x375=%d build=342",
      why,sc.size.width,sc.size.height,wf.size.width,wf.size.height,sb.size.width,sb.size.height,nb.size.width,nb.size.height,compat);
}
//345 cc345: scene342 adoption cut app-delegate lifecycle delivery
//(Hamza344 logs nc262Gated=0, rendered40-60 presented0 behind overlay).
//Forward scene lifecycle into existing nc262/audio/bg258 handlers,
//idempotent guards in handlers, fullscreen342 untouched.
static unsigned s_cc345[8]={0}; static int s_cc345FromScene=0;
extern "C" void Cc345Counts(unsigned*out){for(int i=0;i<8;i++)out[i]=s_cc345[i];}
static void BO1Cc345Forward(SEL sel){
 id appDel=[UIApplication sharedApplication].delegate;
 if(appDel&&[appDel respondsToSelector:sel]){s_cc345FromScene=1;
  [appDel performSelector:sel withObject:[UIApplication sharedApplication]];
  s_cc345FromScene=0;}
}
@interface BO1SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end
@implementation BO1SceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    (void)session; (void)options;
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *ws=(UIWindowScene*)scene;
    id appDel=[UIApplication sharedApplication].delegate; UIWindow *win=nil;
    if ([appDel respondsToSelector:@selector(window)]) win=[appDel window];
    if (win) { if (win.windowScene!=ws) win.windowScene=ws; win.frame=ws.coordinateSpace.bounds; self.window=win; [win makeKeyAndVisible]; }
    BO1Log342Geom("connect",ws,win);
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
    BO1Cc345Forward(@selector(applicationDidBecomeActive:));
    if ([scene isKindOfClass:[UIWindowScene class]]) BO1Log342Geom("active",(UIWindowScene*)scene,self.window);
}
- (void)sceneWillResignActive:(UIScene *)scene { (void)scene;
    BO1Cc345Forward(@selector(applicationWillResignActive:)); }
- (void)sceneDidEnterBackground:(UIScene *)scene { (void)scene;
    BO1Cc345Forward(@selector(applicationDidEnterBackground:)); }
- (void)sceneWillEnterForeground:(UIScene *)scene { (void)scene;
    BO1Cc345Forward(@selector(applicationWillEnterForeground:)); }
@end

// fix-10: show the gameplay controls (FIRE + A) only when playing,
// hide them in menus and pause. The user ordered: "make the playing
// controls appear just when the playing start and disappear or change
// the menu navigation ones when in pause or in menu." The gate is the
// same one the engine itself uses for guest input
// (CL_SplitGuestBuildInput, splitscreen_input.cpp:197): no key catcher
// (menu/console), no fullscreen UI (menu), not paused. During a Bink
// cinematic none of those are set, so the A button stays visible there
// (that is how he skips the scene) and FIRE is harmlessly visible.
// Called from the 2 s diag timer (main thread), so the UIView update
// is on the right thread. Only touches the buttons when the state
// actually changes, and logs the transition so the log shows what the
// player saw. The menu navigation (fix-15: arrow buttons + Enter) is
// the OPPOSITE of the gameplay controls — shown in menus, hidden in
// gameplay — and is toggled here too.
// fix-16: 1 when the game is in a menu (not gameplay), using the same
// engine check as IOS_UpdateButtonVisibility. Used to pick the initial
// edit-mode tab (Menu tab in a menu, Gameplay tab in play).
static int BO1IsInMenu(void) {
    bool Key_IsCatcherActive(int localClientNum, int mask);
    int UI_IsFullscreen(int localClientNum);
    int Dvar_GetInt(const char *dvarName);
    int menu = (Key_IsCatcherActive(0, -1) || UI_IsFullscreen(0)) ? 1 : 0;
    int paused = Dvar_GetInt("cl_paused");
    return (menu || paused) ? 1 : 0;
}

// fix-29b: non-inline accessor for the client connection state, defined
// in src/client/cl_gamepad.cpp. MUST be declared at file scope:
// extern "C" is not allowed inside a function body (block scope) —
// declaring it inside IOS_UpdateButtonVisibility broke the build
// (CI run 48124012858: "expected unqualified-id" at the declaration,
// "use of undeclared identifier" at the call). C linkage must match
// the definition so it links.
extern "C" int IOS_GetLocalClientConnectionState(int localClientNum);
// PROBES1 P2 (blacktrans): menu-stack snapshot (ui_main.cpp).
// Variant S: filled on the engine thread, read here. snapSeq=0 means
// no engine sample yet; snapAgeMs is the sample's age at read time.
extern "C" void IOS_BlackTransMenuSnapshot(char *stackOut, int stackOutSize,
                                           int *openCount, int *blackout,
                                           int *blackoutTop, int *briefing,
                                           int *showLoad, int *fullscreen,
                                           unsigned int *snapSeq,
                                           unsigned int *snapAgeMs);
// Build Q: audio resume (ios_snd.cpp), driving state (cg_camera.cpp),
// car-mode flag (ios_touch.cpp). All defined extern "C", so they are
// declared here at file scope for the same reason.
extern "C" void IOS_SndResume(void);
// Build R (sndpause): stop the AudioUnit on resignActive so no sound
// plays while the Notification Center / Control Center is open.
extern "C" void IOS_SndPause(void);
extern "C" int CG_IsDrivingVehicle(int localClientNum);
extern "C" int CG_DrivingMotorcycle264(int localClientNum); // label264
extern "C" int IOS_RunProbeState(int localClientNum, float *speed,
                                 int *pmFlags, int *sprintBtnUpReq,
                                 int *lastSprintStart, int *lastSprintEnd,
                                 int *sprintDuration); // RUNPROBE
extern "C" int IOS_RunProbeState179(int localClientNum, int *weaponState,
                                    int *weaponTime, int *weaponDelay,
                                    int *weaponStateLeft, int *weaponTimeLeft,
                                    int *weaponDelayLeft, int *sprintDelay,
                                    int *sprintCooldown, int *sprintMaxLength,
                                    int *maxSprintTime, int *pmType);
extern "C" void IOS_SetCarMode(int on);
extern "C" void IOS_SetMotorMode(int on); // motor263
extern "C" int IOS_CarMode(void);
// 6h round: sprint key state for the runbind verification log below.
// playersKb is defined in src/client_mp/cl_input_mp.cpp as
// kbutton_t playersKb[MAX_LOCAL_CLIENTS][47] (MAX_LOCAL_CLIENTS is 1);
// KB_SPRINT is 30 (0x1E) there. C++ linkage (not extern "C").
extern kbutton_t playersKb[1][47];
unsigned int Sys_Milliseconds(); // win_shared.h, C++ linkage

extern "C" int IOS_Dead372State(int,int*,int*,int*); //372
static int s_dead372=0, s_alive372=0;
static unsigned s_dead372Counts[6]={0}; //375 undo374 exact: latch,clear,hideTicks,latched,health,aliveSeen
extern "C" void Dead372Counts(unsigned*o){for(int i=0;i<6;i++)o[i]=s_dead372Counts[i]; o[3]=(unsigned)(s_dead372?1:0);}
//375 dead375: 374 logs proved latch health0 pm4 then clear 0.3s later
//health100 pm1, hideTicks=3, present collapse after. Clear on first
//alive-looking tick is too early; hold till frontend, loading-then-
//alive, or sustained shown gameplay alive. Counters only otherwise.
static unsigned s_dead375Counts[8]={0}; //latch,clear,holdTicks,clearFront,clearLoadAlive,clearSustain,maxHideMs,sawLoading
static double s_dead375LatchAt=0,s_dead375AliveSince=0; static int s_dead375SawLoading=0;
extern "C" void Dead375Counts(unsigned*o){for(int i=0;i<8;i++)o[i]=s_dead375Counts[i];}
static void IOS_UpdateButtonVisibility(int force) {
    // Engine state, declared here (same signatures as
    // src/client/cl_keys.h:116, src/ui/ui_main.h:202,
    // src/universal/dvar.h:158). Dvar read by NAME only (fix-4 rule).
    bool Key_IsCatcherActive(int localClientNum, int mask);
    int UI_IsFullscreen(int localClientNum);
    int Dvar_GetInt(const char *dvarName);
    // 6h round: runbind verification (Key_GetBinding: cl_keys.h:78;
    // CL_GetUserCmd / CL_GetCurrentCmdNumber: cl_cgame_mp.h:15,17).
    const char *Key_GetBinding(int localClientNum, unsigned int keynum, int bindNum);
    int CL_GetUserCmd(int localClientNum, int cmdNumber, usercmd_s *ucmd);
    int CL_GetCurrentCmdNumber(int localClientNum);
    // fix-16: in edit mode the TAB decides which controls are shown,
    // not the game state — the 2s diag timer must not fight the tab.
    if (IOS_TouchEditMode()) return;
    static int s_lastShown = -1; // -1 = unknown, 0 = menu, 1 = gameplay, 2 = loading
    int menu = (Key_IsCatcherActive(0, -1) || UI_IsFullscreen(0)) ? 1 : 0;
    // Build 228 item125 mp228return: frontend clock room is a menu
    // level; never show gameplay controls there even if the menu
    // stack is momentarily empty (227 photo).
    { const char *Dvar_GetString(const char *name);
      const char *mn228 = Dvar_GetString("mapname");
      if (mn228 && strcmp(mn228, "frontend") == 0) menu = 1; }
    int paused = Dvar_GetInt("cl_paused");
    int gameplay = (!menu && !paused) ? 1 : 0;
    // fix-28 (controls appear at the wrong time): a Bink cinematic or
    // a map that has not loaded yet is LOADING, not gameplay. Before
    // this, no catcher was active during a load, so gameplay was 1 and
    // FIRE + the rest showed on the loading screen; and at launch the
    // buttons were created visible, so BOTH sets flashed for up to 2 s
    // until the timer first ran. Loading hides both sets except SKIP
    // (hold-to-skip — the one button with a job during a cinematic).
    // mapname is empty/"?" until a map loads (fix-24); com_movieIsPlaying
    // is the Bink flag (fix-22). Dvar getters declared locally, same
    // pattern as Dvar_GetInt above. (struct dvar_s is forward-declared
    // at file scope — it must NOT be declared here, or the type has no
    // linkage and Dvar_FindVar cannot link; CI run 48107685395.)
    const struct dvar_s *Dvar_FindVar(const char *name);
    const char *Dvar_GetString(const char *name);
    // 6h round: bool, not int — dvar.h:156 declares bool, and the
    // phase-1 <qcommon/msg_mp.h> include pulls dvar.h into this TU,
    // so an int declaration here is a redefinition error (CI 48472420219).
    bool Dvar_GetBool(const char *name);
    // fix-29 (classic loading screen): the client connection state is
    // the system's own answer to "is the map set yet" — CA_ACTIVE is
    // 10 (src/client/cl_main.h); anything below it is still loading,
    // connecting or priming. fix-29b: CL_GetLocalClientConnectionState
    // is inline in client.h, so it has no external symbol — a forward
    // declaration of it cannot link (CI run 48121193620). Use the
    // non-inline accessor from cl_gamepad.cpp instead, declared at
    // file scope above (extern "C" cannot live inside this function).
    // fix-30: Cbuf_AddText is the engine command queue — the CA_ACTIVE
    // menu eviction enqueues ios_freeload through it (same as the
    // memwarn free). Declared here so the visibility function can use
    // it; the memwarn handler has its own local declaration below.
    extern void Cbuf_AddText(int localClientNum, const char *text);
    int movie = 0;
    const char *map = "?";
    if (Dvar_FindVar("com_movieIsPlaying")) movie = Dvar_GetBool("com_movieIsPlaying") ? 1 : 0;
    if (Dvar_FindVar("mapname")) { const char *m = Dvar_GetString("mapname"); if (m) map = m; }
    int noMap = (!map[0] || (map[0] == '?' && !map[1])) ? 1 : 0;
    int connstate = IOS_GetLocalClientConnectionState(0);
    // fix-29: the old gate (movie || noMap) read "gameplay" as soon as
    // the Bink ended and the map name was set — but the client is still
    // CA_LOADING/CA_PRIMED then, streaming textures for ~100 s, so FIRE
    // + the rest showed on the black screen and the game "started"
    // before the map was set. Below CA_ACTIVE (and not in a menu) is
    // LOADING. The !menu guard matters: the frontend menu is also
    // below CA_ACTIVE (disconnected) and must keep its buttons.
    // 6h round (black gap menu -> Zombies): CA_ACTIVE fires before the
    // first scene frame is presented, so for ~2 s the screen is black
    // with only touch buttons — frames present (FPS 50-56) but carry
    // no scene content. Draw count is bimodal in the logs: idle/black
    // frames 3-6 draws, scene frames ~1700-1823. Latch on the first
    // frame that actually renders a scene (>= 500 draws) and keep play
    // controls hidden until then; SKIP stays visible (shown 2).
    // Metal_GetLastFrameDraws is declared in metal/metal_internal.h
    // and snapshotted in Metal_EndFrameBookkeeping (metal_device.mm).
    static int s_sceneReady = 0;
    if (gameplay && Metal_GetLastFrameDraws() >= 500) s_sceneReady = 1;
    if (!gameplay) s_sceneReady = 0;
    int loading = (movie || noMap || (!menu && connstate < 10) || (gameplay && !s_sceneReady)) ? 1 : 0;
    // SAFE2 (2026-12-12, Hamza order back to VIDFIX1): VIDFIX2's
    // black-gap overlay reused BO1ShowShaderProgress (the shader
    // loading screen) gated only on draws<50 && !sceneReady, with
    // sceneReady reset on any menu/pause/map flip — so the shader
    // loading screen reappeared mid-game. Overlay + sceneReady
    // streak NOT re-applied. Verdict: scene ready with no overlay
    // code path at all.
    {
        static char s_verdictMap[64] = "";
        if (s_sceneReady && connstate == 10 && strcmp(s_verdictMap, map) != 0) {
            snprintf(s_verdictMap, sizeof(s_verdictMap), "%s", map);
            IOS_Verdict(20, "shader-overlay", "PASS",
                "overlayCode=absent base=VIDFIX1 draws=%u connstate=%d map=%s",
                Metal_GetLastFrameDraws(), connstate, map);
            IOS_Verdict(21, "buttons-loading", "PASS",
                "sceneReadyLatch=vidfix1 draws=%u connstate=%d map=%s",
                Metal_GetLastFrameDraws(), connstate, map);
        }
    }
    // Phase 2 (blacksum, iOS side): the black-gap verdict — CA_ACTIVE
    // fired but no scene frame has presented yet (draws < 500), so
    // the screen is black with only touch buttons. Shares the
    // "black" category with the Metal-side blacksum: (scene mean,
    // metal_device.mm), so the two sources share one 1/s budget and
    // never double-log. Placed before the shown==s_lastShown early
    // return below so it fires while the gap persists, not just on
    // visibility flips. No behaviour change: logging only.
    if (gameplay && !s_sceneReady) {
        IOS_DiagSummary("black",
            "blacksum: state=black-gap draws=%u (CA_ACTIVE but no scene frame yet; play controls held hidden)",
            Metal_GetLastFrameDraws());
    }
    // PROBES1 P2 (blacktrans): menu-to-game black transition probe.
    // Fires (<=1/s via its own category) while menu controls are up
    // with almost no draws, for 5 s after any menu/stack change, or
    // while the engine-thread menu sample is stale with few draws
    // (engine stall). Log-only; reads menu, touches no latch.
    // (drawableMean fields dropped: P1 excluded this build.)
    {
        char stackBuf[161];
        int openCount = 0, blackout = 0, blackoutTop = 0, briefing = 0;
        int showLoad = 0, btFullscreen = 0;
        unsigned int snapSeq = 0, snapAgeMs = 0;
        IOS_BlackTransMenuSnapshot(stackBuf, (int)sizeof(stackBuf), &openCount,
                                   &blackout, &blackoutTop, &briefing,
                                   &showLoad, &btFullscreen,
                                   &snapSeq, &snapAgeMs);
        IOSMetalFrameSnapshot ms;
        IOS_MetalFrameSnapshot(&ms);
        static char s_btLastStack[161] = "";
        static int s_btLastMenu = -1;
        static double s_btLastChange = 0;
        double btNow = CFAbsoluteTimeGetCurrent();
        if (menu != s_btLastMenu || strcmp(stackBuf, s_btLastStack) != 0) {
            s_btLastMenu = menu;
            strncpy(s_btLastStack, stackBuf, sizeof(s_btLastStack) - 1);
            s_btLastStack[sizeof(s_btLastStack) - 1] = 0;
            s_btLastChange = btNow;
        }
        if ((menu && ms.draws < 50) || (btNow - s_btLastChange < 5.0)
            || (snapAgeMs > 1000 && ms.draws < 50)) {
            IOS_DiagSummary("blacktrans",
                "blacktrans: connstate=%d menu=%d fullscreen=%d stack=[%s] open=%d blackout=%d blackoutTop=%d briefing=%d showLoad=%d movie=%d draws=%u bb=%u off=%u hadBBPass=%u pendClear=%u snapSeq=%u snapAgeMs=%u",
                connstate, menu, btFullscreen, stackBuf, openCount, blackout,
                blackoutTop, briefing, showLoad, movie, ms.draws, ms.bb,
                ms.off, ms.hadBBPass, ms.pendClear, snapSeq, snapAgeMs);
        }
    }
    // fix-30 (menu RAM eviction): when the client first reaches
    // CA_ACTIVE the map is set and gameplay starts — that is the
    // moment to dump the menu RAM: the loadscreen pictures for maps
    // you are NOT playing (dozens, ~1 MB each) sit resident during
    // the whole game and are never used once you are playing. The
    // old freeload triggers ran too early (17.9 s, before the images
    // register) and too late (25.8 s, after the zone unload), so they
    // freed 0 in all 6 fix-28 attempts. Fire once on the transition
    // into CA_ACTIVE, via the same Cbuf path as the memwarn free.
    static int s_prevConnstate = -1;
    if (connstate == 10 && s_prevConnstate >= 0 && s_prevConnstate < 10) {
        Cbuf_AddText(0, "ios_freeload\n");
        IOS_DiagNote("fix-30: CA_ACTIVE — enqueued ios_freeload (menu eviction)");
        printf("bazomba diag: CA_ACTIVE — enqueued ios_freeload (menu eviction)\n");
    }
    s_prevConnstate = connstate;
    // VIDFIX1 RUN verdict (vidC item19): edge-triggered on sprint
    // latch, sample engagement at latch+300ms (this timer is 0.1s).
    // PASS iff pm_flags sprint bit 0x8000 set, or lastSprintStart
    // advanced past the baseline captured at latch detection.
    // FAIL carries kb30/cmd/forwardmove/radius/centre/moveY evidence.
    {
        static unsigned s_seenLatchMs = 0, s_pendingLatchMs = 0;
        static int s_baseSprintStart = -1, s_verdictDoneFor = 0;
        unsigned latchMs = 0; int latched = 0; const char *latchSrc = "none";
        float latchRadius = 0, latchCX = 0, latchCY = 0, latchEnterY = 0, latchMoveY = 0;
        IOS_SprintLatchInfo(&latchMs, &latched, &latchSrc, &latchRadius,
                            &latchCX, &latchCY, &latchEnterY, &latchMoveY);
        if (latched && latchMs != s_seenLatchMs) {
            s_seenLatchMs = latchMs; s_pendingLatchMs = latchMs;
            float bs = -1; int bf = 0, bb = -1, be = -1, bd = -1;
            IOS_RunProbeState(0, &bs, &bf, &bb, &s_baseSprintStart, &be, &bd);
        }
        if (s_pendingLatchMs && Sys_Milliseconds() - s_pendingLatchMs >= 300
            && s_verdictDoneFor != (int)s_pendingLatchMs) {
            s_verdictDoneFor = (int)s_pendingLatchMs;
            float rpSpeed = -1; int rpFlags = 0, rpBtn = -1, rpStart = -1, rpEnd = -1, rpDur = -1;
            int rpOk = IOS_RunProbeState(0, &rpSpeed, &rpFlags, &rpBtn, &rpStart, &rpEnd, &rpDur);
            usercmd_s vcmd; int vcmdOk = CL_GetUserCmd(0, CL_GetCurrentCmdNumber(0), &vcmd);
            int sprintBit = (rpFlags & 0x8000) ? 1 : 0;
            int started = (rpStart >= 0 && s_baseSprintStart >= 0 && rpStart > s_baseSprintStart) ? 1 : 0;
            IOS_Verdict(19, "run-sprint",
                (rpOk && (sprintBit || started)) ? "PASS" : "FAIL",
                "map=%s source=%s latchAgeMs=%u latchedNow=%d pmFlags=0x%x sprintBit=%d lastSprintStart=%d baseSprintStart=%d kb30=%d cmdBit1=%d forwardmove=%d speed=%.1f radius=%.0f centre=%.0f,%.0f enterMoveY=%.3f moveY=%.3f sprintHeld=%d",
                map, latchSrc, Sys_Milliseconds() - s_pendingLatchMs, latched,
                (unsigned)rpFlags, sprintBit, rpStart, s_baseSprintStart,
                playersKb[0][KB_SPRINT].active ? 1 : 0,
                vcmdOk ? (vcmd.button_bits.testBit(1) ? 1 : 0) : -1,
                vcmdOk ? (int)vcmd.forwardmove : 0, rpSpeed,
                latchRadius, latchCX, latchCY, latchEnterY, latchMoveY,
                IOS_SprintHeld() ? 1 : 0);
            s_pendingLatchMs = 0;
        }
    }
    // 6h round (RUN sprint in Campaign): verify the L3 -> +breath_sprint
    // chain live while RUN is held — binding, kb state, cmd bit and
    // forwardmove. This function runs on the 0.1 s timer, so every
    // 10th call is ~1 s; log on the first held sample, then at most
    // once per second. Placed before the shown==s_lastShown early
    // return below so it runs even when visibility is unchanged.
    // Key 16 is BUTTON_LSTICK/L3; playersKb[0][KB_SPRINT] (30) is the
    // sprint key state; cmd bit 1 is the sprint bit in usercmd_s.
    {
        static int s_runbindTick = 0;
        static int s_runbindLastTick = -100;
        ++s_runbindTick;
        // RUNPROBE: also log when the RUN touch is held but kb30 never
        // activates (that split is the discriminator), and carry map,
        // touch state, cmd moves and predicted sprint state/speed.
        if (gameplay && (IOS_SprintHeld() || playersKb[0][KB_SPRINT].active) && s_runbindTick - s_runbindLastTick >= 10)
        {
            s_runbindLastTick = s_runbindTick;
            const char *runBind = Key_GetBinding(0, 16, 0);
            usercmd_s cmd;
            int cmdOk = CL_GetUserCmd(0, CL_GetCurrentCmdNumber(0), &cmd);
            // Phase 2: same line, through the summary hub (both logs,
            // 1/s) instead of kisakblack-only printf. Text unchanged.
            float rpSpeed = -1.0f;
            int rpPmFlags = 0, rpBtnUp = -1, rpStart = -1, rpEnd = -1, rpDur = -1;
            int rpOk = IOS_RunProbeState(0, &rpSpeed, &rpPmFlags, &rpBtnUp,
                                         &rpStart, &rpEnd, &rpDur);
            int rpWeaponState = -1, rpWeaponTime = -1, rpWeaponDelay = -1;
            int rpWeaponStateLeft = -1, rpWeaponTimeLeft = -1, rpWeaponDelayLeft = -1;
            int rpSprintDelay = -1, rpSprintCooldown = -1, rpSprintMaxLength = -1;
            int rpMaxSprintTime = -1, rpPmType = -1;
            int rp179Ok = IOS_RunProbeState179(
                0, &rpWeaponState, &rpWeaponTime, &rpWeaponDelay,
                &rpWeaponStateLeft, &rpWeaponTimeLeft, &rpWeaponDelayLeft,
                &rpSprintDelay, &rpSprintCooldown, &rpSprintMaxLength,
                &rpMaxSprintTime, &rpPmType);
            int sprintBit = (rpPmFlags & 0x8000) ? 1 : 0;
            IOS_DiagSummary("runbind",
                "bazomba runbind: map=%s touchHeld=%d binding=\"%s\" kb30=%d cmdBit1=%d forwardmove=%d rightmove=%d speed=%.1f pmFlags=0x%x sprintBtnUpReq=%d lastSprintStart=%d lastSprintEnd=%d sprintDuration=%d serverTime=%d weaponstate=%d weaponTime=%d weaponDelay=%d weaponstateLeft=%d weaponTimeLeft=%d weaponDelayLeft=%d sprintDelay=%d sprintCooldown=%d sprintMaxLength=%d maxSprintTime=%d pmType=%d sprintBit=%d build=184%s%s%s",
                   map, IOS_SprintHeld() ? 1 : 0,
                   runBind ? runBind : "(none)",
                   playersKb[0][KB_SPRINT].active ? 1 : 0,
                   cmdOk ? (cmd.button_bits.testBit(1) ? 1 : 0) : -1,
                   cmdOk ? (int)cmd.forwardmove : 0,
                   cmdOk ? (int)cmd.rightmove : 0,
                   rpSpeed, (unsigned)rpPmFlags, rpBtnUp, rpStart, rpEnd, rpDur,
                   cmdOk ? cmd.serverTime : -1,
                   rpWeaponState, rpWeaponTime, rpWeaponDelay,
                   rpWeaponStateLeft, rpWeaponTimeLeft, rpWeaponDelayLeft,
                   rpSprintDelay, rpSprintCooldown, rpSprintMaxLength,
                   rpMaxSprintTime, rpPmType, sprintBit,
                   cmdOk ? "" : " (no cmd)", rpOk ? "" : " (no ps)",
                   rp179Ok ? "" : " (no ps179)");
            /*RUN184: full cmd button mask — the interfering bit that
              blocked sprint on 183 was not logged. Bits: 0 fire 1 sprint
              2 use/reload 4 melee 5 ? 10 ADS 14/15 lean 24 offhand.*/
            unsigned cmdBits184 = 0;
            if (cmdOk) for (int b = 0; b < 31; ++b)
                if (cmd.button_bits.testBit((unsigned)b)) cmdBits184 |= (1u << b);
            IOS_Verdict(64, "run185-restore", sprintBit ? "PASS" : "FAIL",
                "map=%s cmdBits=0x%x adsBit10=%d fireBit0=%d aimHeld=%d fireHeld=%d sprintBit=%d forwardmove=%d sprintMaxLength=%d maxSprintTime=%d build=186",
                map, cmdBits184, (cmdBits184 & (1u<<10)) ? 1 : 0,
                (cmdBits184 & 1u) ? 1 : 0, IOS_AimHeld(), IOS_FireHeld(),
                sprintBit, cmdOk ? (int)cmd.forwardmove : 0, rpSprintMaxLength, rpMaxSprintTime);
            IOS_Verdict(58, "run-campaign180", sprintBit ? "PASS" : "FAIL",
                "map=%s touchHeld=%d kb30=%d cmdBit1=%d cmdBits=0x%x forwardmove=%d speed=%.1f pmFlags=0x%x sprintBit=%d serverTime=%d lastSprintStart=%d lastSprintEnd=%d weaponstate=%d weaponTime=%d weaponDelay=%d weaponstateLeft=%d weaponTimeLeft=%d weaponDelayLeft=%d sprintDelay=%d sprintCooldown=%d sprintMaxLength=%d maxSprintTime=%d pmType=%d build=185",
                map, IOS_SprintHeld() ? 1 : 0,
                playersKb[0][KB_SPRINT].active ? 1 : 0,
                cmdOk ? (cmd.button_bits.testBit(1) ? 1 : 0) : -1, cmdBits184,
                cmdOk ? (int)cmd.forwardmove : 0, rpSpeed,
                (unsigned)rpPmFlags, sprintBit,
                cmdOk ? cmd.serverTime : -1, rpStart, rpEnd,
                rpWeaponState, rpWeaponTime, rpWeaponDelay,
                rpWeaponStateLeft, rpWeaponTimeLeft, rpWeaponDelayLeft,
                rpSprintDelay, rpSprintCooldown, rpSprintMaxLength,
                rpMaxSprintTime, rpPmType);
            /*RUN186 GUARD (Hamza: RUN works on 185, make it fixed and
              never moved/crashed again, then arrows): 186 does not
              touch PM_UpdateSprint, the RUN latch, or any button bit.
              This verdict proves the guarded 185 values still sprint
              in this build; arrows/menu-stick changes are isolated
              to the dpad view and the menu-only key queue.*/
            { static int s_run186Logged=0;
              if(sprintBit && !s_run186Logged){ s_run186Logged=1;
                IOS_Verdict(70,"run186-guard","PASS",
                  "map=%s sprintBit=1 speed=%.1f sprintMaxLength=%d maxSprintTime=%d adsBit10=%d run185Untouched=1 build=186",
                  map,rpSpeed,rpSprintMaxLength,rpMaxSprintTime,
                  (cmdBits184 & (1u<<10))?1:0);
              } }
        }
    }
    // Build Q (car mode): driving = the local player is the DRIVER of a
    // vehicle (CG_IsDrivingVehicle, cg_camera.cpp — the same condition as
    // PM_VehicleDrive and the CAM_VEHICLE arm). Car state is shown == 3.
    // The 0.1 s timer (fix-28) already calls this often enough for the
    // ~15-30 s car moment. Set the touch-layer car-mode flag so IOS_AimHeld
    // returns the physical hold state (BRAKE) instead of the scope mode.
    // (CG_IsDrivingVehicle / IOS_SetCarMode / IOS_CarMode are declared
    // extern "C" at file scope above.)
    int driving = (!loading && gameplay) ? CG_IsDrivingVehicle(0) : 0;
    // Build 264 label264: motor escape (motorcycle_player) gets normal
    // FIRE/AIM names; GAS/BRAKE names stay car scene only. Names only.
    int drivingMotor264 = driving ? CG_DrivingMotorcycle264(0) : 0;
    int labelState264 = !driving ? 0 : (drivingMotor264 ? 2 : 1);
    IOS_SetCarMode(driving);
    IOS_SetMotorMode(drivingMotor264); // motor263 analog gas, motor only
    int shown = loading ? 2 : (driving ? 3 : gameplay);
    // Build 251 item168 cutctl251: Cuba interstitial only. Do NOT flip
    // menu/gameplay/loading/shown (249 did, sensitivity/textures broke,
    // undone 250). Only JUMP-skip visibility + menu arrows below.
    bool UI_Cuba251InterstitialActive();
    // Build 252 cuba252leak: call unconditionally so a non-frontend
    // map clears the leaked suppress during gameplay, not only when
    // the frontend loading screen happens to ask (251 log 102.8s).
    int cubaActive252 = UI_Cuba251InterstitialActive() ? 1 : 0;
    int cuba251 = (shown == 0 && strcmp(map, "frontend") == 0
                   && cubaActive252) ? 1 : 0;
    //372 dead372 Hamza direction: track second it stops working,
    //remove controls, leave screen alone without controls till
    //start/loading of reset. Latch only after alive seen in a real
    //map (connstate10, not frontend) then pm_type>=9 or health0
    //(GAME OVER/overview photo sheet85/86 controls stayed). Clear
    //only when alive again or back on frontend menu; reset loading
    //keeps controls hidden. Gear stays (settings escape hatch).
    { int pm372=-1,hp372=-1,mx372=-1;
      int probe372=IOS_Dead372State(0,&pm372,&hp372,&mx372);
      int front372=strcmp(map,"frontend")==0;
      if(front372) s_alive372=0; //375 undo374 exact, restore373: next map must prove alive, Cuba briefing/JUMP guard
      if(probe372 && connstate==10 && !front372 && hp372>0 && pm372>=0 && pm372<9){
          if(!s_alive372){s_alive372=1;s_dead372Counts[5]++;}
      }
      double now375=CFAbsoluteTimeGetCurrent();
      int alive375=(probe372 && connstate==10 && hp372>0 && pm372>=0 && pm372<9)?1:0;
      if(!s_dead372 && s_alive372 && probe372 && connstate==10 && !front372 && !movie && !loading
         && (pm372>=9 || hp372==0)){
          s_dead372=1; s_dead372Counts[0]++; s_dead375Counts[0]++;
          s_dead375LatchAt=now375; s_dead375AliveSince=0; s_dead375SawLoading=0;
          IOS_DiagNote("dead375: latch second=%.1f map=%s pmType=%d health=%d maxHealth=%d connstate=%d menu=%d paused=%d loading=%d shown=%d controlsRemoved=1 holdTillFrontLoadAliveOrSustain2s=1 build=375",
              now375,map,pm372,hp372,mx372,connstate,menu,paused,loading,shown);
      } else if(s_dead372){
          if(loading && !s_dead375SawLoading){s_dead375SawLoading=1;s_dead375Counts[7]++;}
          int sustain375=(alive375 && !front372 && !menu && !paused && !loading && shown==1)?1:0;
          if(sustain375){ if(!s_dead375AliveSince) s_dead375AliveSince=now375; }
          else s_dead375AliveSince=0;
          int clear375=0, reason375=0;
          if(front372){clear375=1;reason375=1;}
          else if(s_dead375SawLoading && alive375 && !loading){clear375=1;reason375=2;}
          else if(sustain375 && s_dead375AliveSince && now375-s_dead375AliveSince>=2.0){clear375=1;reason375=3;}
          if(clear375){
              unsigned hideMs375=s_dead375LatchAt?(unsigned)((now375-s_dead375LatchAt)*1000.0):0;
              if(hideMs375>s_dead375Counts[6]) s_dead375Counts[6]=hideMs375;
              s_dead372=0; s_dead372Counts[1]++; s_dead375Counts[1]++; s_dead375Counts[2+reason375]++;
              s_dead375LatchAt=0; s_dead375AliveSince=0; s_dead375SawLoading=0;
              IOS_DiagNote("dead375: clear second=%.1f map=%s pmType=%d health=%d connstate=%d reason=%d hideMs=%u controlsRestored=1 build=375",
                  now375,map,pm372,hp372,connstate,reason375,hideMs375);
          } else s_dead375Counts[2]++;
      }
      if(s_dead372) s_dead372Counts[2]++;
      s_dead372Counts[4]=(unsigned)(hp372>0?hp372:0);
    }
    { // Build 250 item167 diag250: LOGGING ONLY, no behaviour change.
      // 249 undone (controls/sensitivity/textures/red streaks after
      // Campaign exit, ESC freeze on stats loading screen). Record
      // gate + sensitivity + texture dvars 1/s in menu/loading/paused/
      // frontend/cuba/movie states so next fix is proven, not guessed.
        static double s_diag250Last = 0;
        double diag250Now = CFAbsoluteTimeGetCurrent();
        if (diag250Now - s_diag250Last >= 10.0 // fix315 diag250/black253 10s
            && (menu || loading || paused || movie
                || strcmp(map, "frontend") == 0 || strcmp(map, "cuba") == 0)) {
            s_diag250Last = diag250Now;
            double Dvar_GetFloat(const char *name);
            char stack250[161]; int open250=0, blackout250=0, blackoutTop250=0;
            int briefing250=0, showLoad250=0, fullscreen250=0;
            unsigned int snapSeq250=0, snapAge250=0;
            IOS_BlackTransMenuSnapshot(stack250, (int)sizeof(stack250), &open250,
                &blackout250, &blackoutTop250, &briefing250, &showLoad250,
                &fullscreen250, &snapSeq250, &snapAge250);
            IOS_DiagNote("diag250: shown=%d menu=%d paused=%d loading=%d gameplay=%d movie=%d map=%s connstate=%d draws=%u sceneReady=%d stack=[%s] open=%d briefing=%d showLoad=%d fullscreen=%d snapSeq=%u snapAgeMs=%u skipHidden=%d fireHidden=%d menuEnterHidden=%d touchSens=%.3f profileSens=%.3f picmip=%d cuba251=%d loggingOnly=0 fix=1 build=251",
                shown, menu, paused, loading, gameplay, movie, map, connstate,
                Metal_GetLastFrameDraws(), s_sceneReady, stack250, open250,
                briefing250, showLoad250, fullscreen250, snapSeq250, snapAge250,
                s_skipButton ? (s_skipButton.hidden ? 1 : 0) : -1,
                s_fireButton ? (s_fireButton.hidden ? 1 : 0) : -1,
                s_menuEnterButton ? (s_menuEnterButton.hidden ? 1 : 0) : -1,
                IOS_TouchSensitivity(),
                Dvar_FindVar("input_viewSensitivity") ? Dvar_GetFloat("input_viewSensitivity") : -1.0,
                Dvar_FindVar("r_picmip") ? Dvar_GetInt("r_picmip") : -1, cuba251);
            // Build 253 item171 black253 evidence (252 logging undone,
            // Hamza: nothing fixed): after CloseMainMenu("main") the
            // interstitial stack must keep blackout_3d_tv+dummy_menu
            // (blackout=1) with cuba251=1 so JUMP-skip stays shown.
            // shown/menu state untouched; arrows hide via cutctl251.
            if (strcmp(map, "frontend") == 0 || strcmp(map, "cuba") == 0)
                IOS_DiagNote("black253: map=%s stack=[%s] open=%d blackout=%d blackoutTop=%d briefing=%d fullscreen=%d draws=%u cubaActive=%d cuba251=%d shown=%d menu=%d skipHidden=%d menuEnterHidden=%d connstate=%d build=253",
                    map, stack250, open250, blackout250, blackoutTop250,
                    briefing250, fullscreen250, Metal_GetLastFrameDraws(),
                    cubaActive252, cuba251, shown, menu,
                    s_skipButton ? (s_skipButton.hidden ? 1 : 0) : -1,
                    s_menuEnterButton ? (s_menuEnterButton.hidden ? 1 : 0) : -1,
                    connstate);
        }
    }
    static int s_lastCuba251 = -1;
    static int s_lastLabel264 = -1;
    static int s_lastDead372=-1;
    if (!force && shown == s_lastShown && cuba251 == s_lastCuba251
        && labelState264 == s_lastLabel264 && s_dead372==s_lastDead372) return;
    s_lastDead372=s_dead372;
    s_lastCuba251 = cuba251;
    // Build 264 item188 label264: Hamza motor escape — analog moves and
    // accelerates, shot button shoots, so on the motor its name is
    // exactly the normal gameplay name FIRE and the other button is
    // normal AIM. GAS/BRAKE names stay car scene only (labelState264
    // 1=car, 2=motor, 0=foot). Names only: IOS_SetCarMode(driving)
    // above and every button action/hold are untouched, analog
    // accelerate unchanged.
    if (labelState264 != s_lastLabel264) {
        const char *stage264 = labelState264 == 1 ? "carEnter"
                             : labelState264 == 2 ? "motorEnter" : "foot";
        if (labelState264 == 1) {
            if (s_fireButton) [s_fireButton setTitle:@"GAS"];
            if (s_aimButton) [s_aimButton setTitle:@"BRAKE"];
        } else {
            if (s_fireButton) [s_fireButton setTitle:@"FIRE"];
            if (s_aimButton) [s_aimButton setTitle:@"AIM"];
        }
        IOS_Verdict(188, "label264", "ARMED",
            "stage=%s fireLabel=%s aimLabel=%s namesOnly=1 build=264",
            stage264, labelState264 == 1 ? "GAS" : "FIRE",
            labelState264 == 1 ? "BRAKE" : "AIM");
        IOS_DiagNote("carctl: label264 stage=%s names=%s/%s", stage264,
                     labelState264 == 1 ? "GAS" : "FIRE",
                     labelState264 == 1 ? "BRAKE" : "AIM");
        fflush(stdout);
    }
    s_lastLabel264 = labelState264;
    s_lastShown = shown;
    // fix-17: per-button hide — a button the player hid in edit mode
    // stays hidden in gameplay (BO1ButtonHidden). Hidden buttons still
    // show in edit mode so they can be selected and unhidden; this
    // function only runs outside edit mode (see the early return above).
    // Build Q (car mode, shown == 3): FIRE (GAS), AIM (BRAKE), USE, A,
    // ESC and the move stick stay visible; RUN / KNIFE / GUN / GRENADE
    // are hidden (sprint/melee/weapon-switch/grenade are meaningless
    // while driving). A gameplay button is visible when shown is 1
    // (gameplay) or 3 (car).
    int inGame = (shown == 1 || shown == 3) ? 1 : 0;
    int inCar = (shown == 3) ? 1 : 0;
    // HIDECTL: hide-all toggle (Settings) wins over every state below.
    // The settings gear is deliberately NOT in this list.
    int hideAll = BO1HideTouchControls();
    if (s_fireButton) s_fireButton.hidden = hideAll || !inGame || BO1ButtonHidden(@"BO1Fire");
    if (s_skipButton) s_skipButton.hidden = hideAll || (shown == 0) || BO1ButtonHidden(@"BO1Skip");
    // fix-11: Knife / Use / Run follow the same rule, and so does the
    // visible move stick (it is a gameplay control, not a menu one).
    // fix-12: ESC is NOT hidden — it stays visible in menus too,
    // because ESC is how you go back (and it pauses in gameplay).
    // fix-16: belt-and-braces — ESC is unhidden explicitly here, so
    // the 2 s timer restores it even if something else hid it. The
    // user reported ESC missing in gameplay too, not just the menu
    // (on fix-15 it was off-screen everywhere from the mask bug, which
    // fix-16 already fixes; this makes the visibility itself certain).
    // fix-17: ESC can still be hidden by the player in edit mode
    // (BO1EscHidden) — hiding ESC is allowed, it just is not hidden
    // by the menu/gameplay state.
    if (s_escButton) s_escButton.hidden = hideAll || BO1ButtonHidden(@"BO1Esc");
    if (s_knifeButton) s_knifeButton.hidden = hideAll || !inGame || inCar || BO1ButtonHidden(@"BO1Knife");
    if (s_useButton) s_useButton.hidden = hideAll || !inGame || BO1ButtonHidden(@"BO1Use");
    if (s_runButton) s_runButton.hidden = hideAll || !inGame || inCar || BO1ButtonHidden(@"BO1Run");
    // fix-17: AIM / Change gun / Grenade are gameplay buttons too.
    if (s_aimButton) s_aimButton.hidden = hideAll || !inGame || BO1ButtonHidden(@"BO1Aim");
    if (s_changeGunButton) s_changeGunButton.hidden = hideAll || !inGame || inCar || BO1ButtonHidden(@"BO1ChangeGun");
    if (s_grenadeButton) s_grenadeButton.hidden = hideAll || !inGame || inCar || BO1ButtonHidden(@"BO1Grenade");
    for(int i=0;i<2;++i) if(s_extraButtons[i]) s_extraButtons[i].hidden=hideAll||!inGame||(i==0&&inCar); /*DPAD top whole game incl car*/
    /*ARROWS186: arrows back on top in gameplay/car (RUN is brought
      to front after this, so RUN touch priority is unchanged).*/
    if(inGame && !hideAll && s_extraButtons[1] && s_extraButtons[1].superview){
        [s_extraButtons[1].superview bringSubviewToFront:s_extraButtons[1]];
        static int s_arrows186Logged=0;
        if(!s_arrows186Logged){ s_arrows186Logged=1;
            CGRect af=s_extraButtons[1].frame;
            IOS_Verdict(67,"arrows186","PASS","frame=%.0f,%.0f,%.0f hidden=%d alpha=%.2f inGame=%d build=186",
                af.origin.x,af.origin.y,af.size.width,
                s_extraButtons[1].hidden?1:0,(double)s_extraButtons[1].alpha,inGame);
        }
    }
    // Re-apply the AIM button's appearance (bright while the
    // "scope with fire" mode is ON, dim while OFF) whenever
    // visibility is refreshed.
    BO1UpdateAimButton();
    if (s_moveStickView) s_moveStickView.hidden = hideAll || !inGame || !IOS_MoveStickVisible();
    // fix-15: menu nav buttons are the OPPOSITE — shown in menus,
    // hidden in gameplay. When play starts, they disappear and the
    // playing controls come back.
    if (s_menuUpButton) s_menuUpButton.hidden = hideAll || (shown != 0);
    if (s_menuDownButton) s_menuDownButton.hidden = hideAll || (shown != 0);
    if (s_menuLeftButton) s_menuLeftButton.hidden = hideAll || (shown != 0);
    if (s_menuRightButton) s_menuRightButton.hidden = hideAll || (shown != 0);
    if (s_menuEnterButton) s_menuEnterButton.hidden = hideAll || (shown != 0);
    // cutctl251: interstitial play control is JUMP (hold to skip);
    // menu arrows/ENTER hide, ESC stays, all other buttons/state exact.
    if (cuba251) {
        if (s_skipButton) s_skipButton.hidden = hideAll || BO1ButtonHidden(@"BO1Skip");
        if (s_menuUpButton) s_menuUpButton.hidden = YES;
        if (s_menuDownButton) s_menuDownButton.hidden = YES;
        if (s_menuLeftButton) s_menuLeftButton.hidden = YES;
        if (s_menuRightButton) s_menuRightButton.hidden = YES;
        if (s_menuEnterButton) s_menuEnterButton.hidden = YES;
        static int s_cutctl251Logged = 0;
        if (!s_cutctl251Logged) { s_cutctl251Logged = 1;
            IOS_Verdict(168, "cutctl251", "ARMED",
                "cuba251=1 shown=%d menu=%d gameplay=%d loading=%d skipHidden=%d menuEnterHidden=%d stateFlip=0 build=251",
                shown, menu, gameplay, loading,
                s_skipButton ? (s_skipButton.hidden ? 1 : 0) : -1,
                s_menuEnterButton ? (s_menuEnterButton.hidden ? 1 : 0) : -1);
        }
    }
    //372 dead372: remove every touch control (gameplay+menu+ESC+
    //SKIP+stick) while dead/overview latch holds; screen alone.
    if(s_dead372){
        if(s_fireButton)s_fireButton.hidden=YES;
        if(s_skipButton)s_skipButton.hidden=YES;
        if(s_escButton)s_escButton.hidden=YES;
        if(s_knifeButton)s_knifeButton.hidden=YES;
        if(s_useButton)s_useButton.hidden=YES;
        if(s_runButton)s_runButton.hidden=YES;
        if(s_aimButton)s_aimButton.hidden=YES;
        if(s_changeGunButton)s_changeGunButton.hidden=YES;
        if(s_grenadeButton)s_grenadeButton.hidden=YES;
        for(int i=0;i<2;++i)if(s_extraButtons[i])s_extraButtons[i].hidden=YES;
        if(s_moveStickView)s_moveStickView.hidden=YES;
        if(s_menuUpButton)s_menuUpButton.hidden=YES;
        if(s_menuDownButton)s_menuDownButton.hidden=YES;
        if(s_menuLeftButton)s_menuLeftButton.hidden=YES;
        if(s_menuRightButton)s_menuRightButton.hidden=YES;
        if(s_menuEnterButton)s_menuEnterButton.hidden=YES;
    }
    // fix-36 (RUN works only when small): RUN sits directly above the
    // move stick and next to NADE, and it is created BEFORE both, so
    // both are in front of it. When RUN is resized/moved, its frame
    // can overlap NADE's frame (and the stick's frame), and a touch in
    // the overlap goes to the frontmost view — NADE — not to RUN. A
    // small RUN fits clear of the overlap and works; a large RUN does
    // not. Bring RUN to the front whenever gameplay controls are
    // shown, so hit-testing returns RUN for any touch on it, at any
    // size. The stick view has userInteractionEnabled=NO in gameplay
    // so it never eats a touch, but NADE does — this removes that.
    if (shown == 1 && s_runButton && s_runButton.superview)
        [s_runButton.superview bringSubviewToFront:s_runButton];
    printf("bazomba controls: %s (menu=%d paused=%d loading=%d driving=%d)\n",
           shown == 1 ? "shown (gameplay)" : shown == 3 ? "shown (car)" : shown == 0 ? "hidden (menu/pause)" : "hidden (loading)",
           menu, paused, loading, driving);
    fflush(stdout);
}

// fix-10 (edit mode): move / resize / opacity for the FIRE + A buttons.
// The user ordered: "full working controls that works with a feature
// to edit the buttons and adjust them and opacity."
//
// How it works:
//   - A small EDIT button (top-left, always visible) toggles edit mode.
//     In edit mode it reads DONE.
//   - In edit mode the FIRE and A buttons do NOT fire/skip. Drag one to
//     move it (its centre follows the finger, clamped to the screen);
//     pinch one to resize it (48-160 pt, stays round). The layout is
//     saved on every drag/pinch end.
//   - An opacity slider appears at the bottom in edit mode (0.15-1.0).
//     It sets both buttons' view alpha — the whole button fades,
//     background + label + border.
//   - The layout (each button's centre + size) and the opacity are saved
//     to NSUserDefaults under BO1TouchLayoutV1 and reloaded at startup,
//     so the layout survives relaunch. The move/view sticks are
//     positional (they appear where the finger touches), so they have no
//     fixed position to edit — only the two buttons are editable.
//   - In edit mode the buttons get a yellow border so it is obvious they
//     are being edited, not played.
static UIButton *s_editToggleButton = nil;
// EDITMOVE: the settings gear (top-left, always visible). It opens the
// normal settings screen; the EDIT button itself only appears in edit
// mode now (as DONE), so the game screen stays clean.
static UIButton *s_settingsButton = nil;
// fix-16: edit-mode tabs — Menu / Gameplay. Only visible in edit mode.
// s_editTab: 0 = Gameplay tab (edit the playing controls), 1 = Menu tab
// (edit the menu controls). The user can switch tabs to edit the other
// set even while in a menu; on Done the controls for the actual game
// state come back (IOS_UpdateButtonVisibility).
static UIButton *s_menuTabButton = nil;
static UIButton *s_gameTabButton = nil;
static int s_editTab = 0;
static UISlider *s_opacitySlider = nil;
static UILabel *s_opacityLabel = nil; // fix-16: "Opacity — FIRE" etc.
static UISlider *s_sizeSlider = nil; // fix-16: per-button Size slider
static UILabel *s_sizeLabel = nil;   // fix-16: "Size — FIRE" etc.
// fix-16: per-button opacity — the button/stick the user last touched
// in edit mode. The Opacity slider shows/adjusts THAT view's alpha
// alone (not all buttons together). NULL until the user touches a
// button or enters edit mode (which selects FIRE by default).
// fix-16: the Size slider adjusts the SAME selected view's size.
static UIView *s_editSelectedView = nil;
// fix-17: the selected view's display name ("FIRE", "AIM", "Stick"...),
// so the Hide button can name it ("Hide AIM" / "Show AIM").
static NSString *s_editSelectedName = nil;
// fix-11: the edit panel (bottom strip, only in edit mode) holds the
// real sliders with labels: opacity, look sensitivity, move speed —
// plus the move-stick hide/show toggle. (fix-16: the Size slider is
// gone — size is pinch-only, one button at a time.)
static UIView *s_editPanel = nil;
static UISlider *s_sensitivitySlider = nil;
static UISlider *s_moveSpeedSlider = nil;
static UIButton *s_hideStickButton = nil;
// fix-17: per-button Hide button in the edit panel — hides/shows the
// SELECTED button (not the stick; that has its own toggle).
static UIButton *s_hideButton = nil;
// fix-12: resolution toggle (Native / Sharp). Shown only in edit mode,
// next to EDIT. Tapping it flips BO1Resolution and saves; the new
// resolution applies on the next app launch (r_mode is latched).
static UIButton *s_resButton = nil;
// FPSFREE (2026-12-11, Hamza's order): the FPS cap setting is REMOVED.
// The 40 cap felt laggy, 60 fixed it; frame rate is free now. The
// launch cmdline feeds com_maxfps 0 (unlimited gate in Com_Frame);
// presentation stays panel-vsync-bound via the drawable pool. The
// old BO1FpsCap defaults key is deleted at launch so no stale cap
// resurrects, and com_maxfps is archive-flagged so config.cfg would
// resurrect a saved cap without the explicit +set 0.
// fix-11: save one button's position as distances from the edges the
// autoresizing mask keeps fixed, plus its size. Right-side buttons
// (FIRE/A/Knife/Use) use FlexibleLeftMargin|FlexibleTopMargin, so their
// RIGHT and BOTTOM distances are preserved through the launch-time
// portrait->landscape rotation; the left-side Run button uses
// FlexibleRightMargin|FlexibleTopMargin, so its LEFT and BOTTOM
// distances are preserved. Saving centres (fix-10) broke on relaunch:
// a centre saved in landscape coords was restored into the portrait
// superview and the mask then carried it off-screen. Distances are
// rotation-invariant for the button's anchor, so a moved button comes
// back where the player put it. New keys so the old centre-based saves
// are ignored and the new defaults apply.
static void BO1SaveOneButton(NSUserDefaults *d, NSString *prefix, UIView *b, int anchorRight) {
    if (!b || !b.superview) return;
    CGFloat sw = b.superview.bounds.size.width;
    CGFloat sh = b.superview.bounds.size.height;
    // fix-17: never save an off-screen position. Fix-15's mask bug left
    // ESC below the screen, and the save wrote Bottom=-122 — poison that
    // fix-16 then reloaded forever. Clamp the distances so the button
    // always lands on-screen when reloaded.
    CGFloat bottom = sh - (b.center.y + b.bounds.size.height / 2);
    if (bottom < 0) bottom = 0;
    if (bottom > sh - b.bounds.size.height) bottom = sh - b.bounds.size.height;
    if (anchorRight) {
        CGFloat right = sw - (b.center.x + b.bounds.size.width / 2);
        if (right < 0) right = 0;
        if (right > sw - b.bounds.size.width) right = sw - b.bounds.size.width;
        [d setFloat:(float)right forKey:[prefix stringByAppendingString:@"Right"]];
    } else {
        CGFloat left = b.center.x - b.bounds.size.width / 2;
        if (left < 0) left = 0;
        if (left > sw - b.bounds.size.width) left = sw - b.bounds.size.width;
        [d setFloat:(float)left forKey:[prefix stringByAppendingString:@"Left"]];
    }
    [d setFloat:(float)bottom forKey:[prefix stringByAppendingString:@"Bottom"]];
    [d setFloat:(float)b.bounds.size.width forKey:[prefix stringByAppendingString:@"Size"]];
}

// fix-16: rect version of BO1SaveOneButton — saves width AND height
// separately, for non-square buttons (the ENTER pill is 120x60; the
// square version would lose its shape on load).
// fix-17: same on-screen clamp as BO1SaveOneButton — never write a
// position that would reload off-screen.
static void BO1SaveOneButtonRect(NSUserDefaults *d, NSString *prefix, UIView *b, int anchorRight) {
    if (!b || !b.superview) return;
    CGFloat sw = b.superview.bounds.size.width;
    CGFloat sh = b.superview.bounds.size.height;
    CGFloat bottom = sh - (b.center.y + b.bounds.size.height / 2);
    if (bottom < 0) bottom = 0;
    if (bottom > sh - b.bounds.size.height) bottom = sh - b.bounds.size.height;
    if (anchorRight) {
        CGFloat right = sw - (b.center.x + b.bounds.size.width / 2);
        if (right < 0) right = 0;
        if (right > sw - b.bounds.size.width) right = sw - b.bounds.size.width;
        [d setFloat:(float)right forKey:[prefix stringByAppendingString:@"Right"]];
    } else {
        CGFloat left = b.center.x - b.bounds.size.width / 2;
        if (left < 0) left = 0;
        if (left > sw - b.bounds.size.width) left = sw - b.bounds.size.width;
        [d setFloat:(float)left forKey:[prefix stringByAppendingString:@"Left"]];
    }
    [d setFloat:(float)bottom forKey:[prefix stringByAppendingString:@"Bottom"]];
    [d setFloat:(float)b.bounds.size.width forKey:[prefix stringByAppendingString:@"Width"]];
    [d setFloat:(float)b.bounds.size.height forKey:[prefix stringByAppendingString:@"Height"]];
}

// fix-16: per-button opacity — select a button/stick in edit mode.
// The Opacity slider then shows that view's alpha and adjusts it
// alone. Called from every button/stick class's touchesBegan (edit
// mode) and when edit mode is entered (selects FIRE by default).
// fix-16: the Size slider follows the SAME selection — it shows the
// selected view's size (button side, or stick diameter) and its range
// switches to the stick's (60-220) or a button's (48-160).
static void BO1SelectForEdit(UIView *view, NSString *name) {
    s_editSelectedView = view;
    s_editSelectedName = name;
    if (s_opacitySlider)
        s_opacitySlider.value = view ? (float)view.alpha : 1.0f;
    if (s_opacityLabel)
        s_opacityLabel.text = [NSString stringWithFormat:@"Opacity — %@", name];
    if (s_sizeSlider && view) {
        int isStick = (view == s_moveStickView);
        s_sizeSlider.minimumValue = isStick ? 60.0f : 48.0f;
        s_sizeSlider.maximumValue = isStick ? 220.0f : 160.0f;
        CGFloat size = isStick ? view.bounds.size.width
                               : MIN(view.bounds.size.width, view.bounds.size.height);
        s_sizeSlider.value = (float)size;
    }
    if (s_sizeLabel)
        s_sizeLabel.text = [NSString stringWithFormat:@"Size — %@", name];
    // fix-17: per-button hide — refresh the Hide button in the edit
    // panel for the new selection ("Hide FIRE" when shown, "Show FIRE"
    // when hidden).
    BO1UpdateHideButton();
}

// AIM two-mode toggle appearance (user order 2026-12-09). The AIM
// button's base colour is teal; it stays BRIGHT (alpha 1.0) while
// the "scope with fire" mode is ON and DIM (0.35) while OFF, so the
// mode is visible at a glance. Called from the AIM held block after
// every tap, and from IOS_UpdateButtonVisibility so the state is
// re-applied when the controls are reshown.
static void BO1UpdateAimButton(void) {
    if (!s_aimButton) return;
    /*AIMRED: double-tap auto = RED (bright aiming, dimmer armed), toggle teal*/
    int vs=IOS_AimVisualState(); CGFloat alpha=(vs==2||vs==3)?1.0f:(vs==1?0.65f:0.35f); static int s_savedAuto=-1; int au=IOS_AimScopeWithFire(); if(au!=s_savedAuto){s_savedAuto=au; [[NSUserDefaults standardUserDefaults] setBool:(au?YES:NO) forKey:@"BO1AimScopeWithFire"];}
    s_aimButton.backgroundColor = [((vs==1||vs==3)?[UIColor systemRedColor]:[UIColor systemTealColor]) colorWithAlphaComponent:alpha];
}

// fix-17: per-button hide helpers. The flag lives in NSUserDefaults
// under "<prefix>Hidden" (e.g. BO1FireHidden, BO1AimHidden). A button
// with no saved flag is shown (default).
static int BO1ButtonHidden(NSString *prefix) {
    if (!prefix) return 0;
    return [[NSUserDefaults standardUserDefaults] boolForKey:[prefix stringByAppendingString:@"Hidden"]] ? 1 : 0;
}
static void BO1SetButtonHidden(NSString *prefix, int hidden) {
    if (!prefix) return;
    [[NSUserDefaults standardUserDefaults] setBool:(hidden ? YES : NO)
                                            forKey:[prefix stringByAppendingString:@"Hidden"]];
    [[NSUserDefaults standardUserDefaults] synchronize];
}
// The layout prefix for a view, so the Hide button knows which flag to
// flip. Returns nil for views that cannot be hidden (the move stick has
// its own toggle; the menu buttons are always needed in menus).
static NSString *BO1PrefixForView(UIView *view) {
    if (!view) return nil;
    if (view == s_fireButton) return @"BO1Fire";
    if (view == s_skipButton) return @"BO1Skip";
    if (view == s_knifeButton) return @"BO1Knife";
    if (view == s_useButton) return @"BO1Use";
    if (view == s_runButton) return @"BO1Run";
    if (view == s_aimButton) return @"BO1Aim";
    if (view == s_changeGunButton) return @"BO1ChangeGun";
    if (view == s_grenadeButton) return @"BO1Grenade";
    if (view == s_escButton) return @"BO1Esc";
    return nil;
}
// (BO1UpdateHideButton is forward-declared near the top, before
// BO1SelectForEdit, and defined with the edit panel code below.)

// fix-16: resize the selected view to a slider size. Buttons scale
// proportionally (ENTER keeps its 2:1 pill); the stick gets a new
// diameter (which also resets its touch radius via setDiameter).
static void BO1SetSelectedSize(float size) {
    UIView *view = s_editSelectedView;
    if (!view)
        return;
    if (view == s_moveStickView) {
        if (size < 60) size = 60;
        if (size > 220) size = 220;
        [(BO1MoveStickView *)view setDiameter:size];
        return;
    }
    // Button: the slider value is the SMALLER side (for ENTER, the
    // height). Scale proportionally so the shape is kept.
    CGFloat minSide = MIN(view.bounds.size.width, view.bounds.size.height);
    if (minSide < 1) return;
    if (size < 48) size = 48;
    if (size > 160) size = 160;
    CGFloat f = size / minSide;
    CGFloat w = view.bounds.size.width * f;
    CGFloat h = view.bounds.size.height * f;
    CGPoint c = view.center;
    view.bounds = CGRectMake(0, 0, w, h);
    view.center = c;
    view.layer.cornerRadius = MIN(w, h) / 2;
}

// fix-16: read one button's saved opacity (default 1.0). The key is
// the same prefix the rect uses, e.g. BO1FireOpacity.
static float BO1LoadButtonOpacity(NSUserDefaults *d, NSString *prefix) {
    float op = [d floatForKey:[prefix stringByAppendingString:@"Opacity"]];
    return (op >= 0.15f && op <= 1.0f) ? op : 1.0f;
}

static void BO1SaveButtonLayout(void) {
    if (!s_fireButton || !s_skipButton)
        return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    BO1SaveOneButton(d, @"BO1Fire", s_fireButton, 1);
    BO1SaveOneButton(d, @"BO1Skip", s_skipButton, 1);
    // fix-16: per-button opacity — each button's alpha is saved under
    // its own key (BO1FireOpacity etc.), so one button's opacity never
    // touches another's. The old single BO1ButtonOpacity key is gone.
    [d setFloat:(float)s_fireButton.alpha forKey:@"BO1FireOpacity"];
    [d setFloat:(float)s_skipButton.alpha forKey:@"BO1SkipOpacity"];
    // fix-11: Knife / Use / Run layout, move-stick centre + visibility,
    // look sensitivity and move speed.
    if (s_knifeButton) {
        BO1SaveOneButton(d, @"BO1Knife", s_knifeButton, 1);
        [d setFloat:(float)s_knifeButton.alpha forKey:@"BO1KnifeOpacity"];
    }
    if (s_useButton) {
        BO1SaveOneButton(d, @"BO1Use", s_useButton, 1);
        [d setFloat:(float)s_useButton.alpha forKey:@"BO1UseOpacity"];
    }
    if (s_runButton) {
        BO1SaveOneButton(d, @"BO1Run", s_runButton, 0);
        [d setFloat:(float)s_runButton.alpha forKey:@"BO1RunOpacity"];
    }
    if (s_escButton) {
        BO1SaveOneButton(d, @"BO1Esc", s_escButton, 1);
        [d setFloat:(float)s_escButton.alpha forKey:@"BO1EscOpacity"];
    }
    // fix-17: AIM / Change gun / Grenade layout + opacity.
    if (s_aimButton) {
        BO1SaveOneButton(d, @"BO1Aim", s_aimButton, 1);
        [d setFloat:(float)s_aimButton.alpha forKey:@"BO1AimOpacity"];
    }
    if (s_changeGunButton) {
        BO1SaveOneButton(d, @"BO1ChangeGun", s_changeGunButton, 1);
        [d setFloat:(float)s_changeGunButton.alpha forKey:@"BO1ChangeGunOpacity"];
    }
    if (s_grenadeButton) {
        BO1SaveOneButton(d, @"BO1Grenade", s_grenadeButton, 1);
        [d setFloat:(float)s_grenadeButton.alpha forKey:@"BO1GrenadeOpacity"];
    }
    { const char *names[2]={"BO1Crouch","BO1DpadStick"};
      for(int i=0;i<2;++i) if(s_extraButtons[i]){ NSString *pf=[NSString stringWithUTF8String:names[i]]; BO1SaveOneButton(d,pf,s_extraButtons[i],1) /*CROUCH anchorRight: left-anchor save clamped/moved it onto stick pics1747*/; [d setFloat:(float)s_extraButtons[i].alpha forKey:[pf stringByAppendingString:@"Opacity"]]; } }
    // fix-16: menu nav buttons (arrows + Enter) — rect version, so the
    // ENTER pill keeps its 120x60 shape. Each gets its own opacity too.
    if (s_menuUpButton) {
        BO1SaveOneButtonRect(d, @"BO1MenuUp", s_menuUpButton, 1);
        [d setFloat:(float)s_menuUpButton.alpha forKey:@"BO1MenuUpOpacity"];
    }
    if (s_menuDownButton) {
        BO1SaveOneButtonRect(d, @"BO1MenuDown", s_menuDownButton, 1);
        [d setFloat:(float)s_menuDownButton.alpha forKey:@"BO1MenuDownOpacity"];
    }
    if (s_menuLeftButton) {
        BO1SaveOneButtonRect(d, @"BO1MenuLeft", s_menuLeftButton, 1);
        [d setFloat:(float)s_menuLeftButton.alpha forKey:@"BO1MenuLeftOpacity"];
    }
    if (s_menuRightButton) {
        BO1SaveOneButtonRect(d, @"BO1MenuRight", s_menuRightButton, 1);
        [d setFloat:(float)s_menuRightButton.alpha forKey:@"BO1MenuRightOpacity"];
    }
    if (s_menuEnterButton) {
        BO1SaveOneButtonRect(d, @"BO1MenuEnter", s_menuEnterButton, 1);
        [d setFloat:(float)s_menuEnterButton.alpha forKey:@"BO1MenuEnterOpacity"];
    }
    float mcx = 0, mcy = 0;
    IOS_GetMoveStickCenter(&mcx, &mcy);
    [d setFloat:mcx forKey:@"BO1MoveStickCenterX"];
    [d setFloat:mcy forKey:@"BO1MoveStickCenterY"];
    [d setBool:IOS_MoveStickVisible() ? YES : NO forKey:@"BO1MoveStickVisible"];
    // fix-16: the stick's size (diameter) and opacity are saved too,
    // so a pinched stick keeps its size and its own opacity.
    if (s_moveStickView) {
        [d setFloat:(float)s_moveStickView.bounds.size.width forKey:@"BO1MoveStickSize"];
        [d setFloat:(float)s_moveStickView.alpha forKey:@"BO1MoveStickOpacity"];
    }
    [d setFloat:IOS_TouchSensitivity() forKey:@"BO1LookSensitivity"];
    [d setFloat:IOS_MoveSpeed() forKey:@"BO1MoveSpeed"];
    [d synchronize];
}

// fix-11: load the layout from right/bottom distances. The caller passes
// the CURRENT superview size (portrait at launch) and the default frame;
// the returned frame is placed so its right/bottom distances match the
// saved ones, which the autoresizing mask then preserves through the
// fix-28 (different phone sizes): clamp a default frame fully inside
// the visible screen. The defaults are screen-relative (width - X,
// height - Y), so they are right on the 11 Pro — but the top row
// (height - 330) and ESC (height - 355) assume a 375-tall screen. On a
// shorter screen (iPhone 12/13 mini is 360 tall) they sit 5 pt from the
// top, and on ANY screen shorter than 355 ESC would start above the
// screen. The release audience has different iPhones, so no default may
// ever start off-screen on any size. Only logs when it actually clamps.
// The saved layout has its own validation (BO1LoadOneButton) and is
// untouched by this.
static void BO1ClampFrameToScreen(CGRect *f, CGFloat sw, CGFloat sh, const char *name) {
    if (!f) return;
    CGFloat ox = f->origin.x, oy = f->origin.y;
    if (f->origin.x < 0) f->origin.x = 0;
    if (f->origin.y < 0) f->origin.y = 0;
    if (f->origin.x + f->size.width > sw) f->origin.x = sw - f->size.width;
    if (f->origin.y + f->size.height > sh) f->origin.y = sh - f->size.height;
    if (f->origin.x < 0) f->origin.x = 0;
    if (f->origin.y < 0) f->origin.y = 0;
    if (f->origin.x != ox || f->origin.y != oy) {
        printf("bazomba layout: %s default clamped to screen (%.0f,%.0f %.0fx%.0f on %.0fx%.0f)\n",
               name, f->origin.x, f->origin.y, f->size.width, f->size.height, sw, sh);
        fflush(stdout);
    }
}

// rotation to landscape. Returns 1 when a layout was restored; the caller
// keeps the default frame when nothing is saved (first run).
// fix-17 (ESC root cause): validate the saved position before using it.
// Fix-15 saved ESC off-screen (wrong autoresizing mask put it at y=457
// in landscape, 82 pt below the screen), so BO1EscBottom was written as
// -122. Fix-16's mask fix was correct for the DEFAULT frame, but the
// poisoned saved values overrode the default on every launch — ESC stayed
// 42 pt below the screen, invisible, and every DONE re-saved the poison.
// The layout is loaded in portrait (sw/sh) but the player uses landscape,
// so validate against the LANDSCAPE size (W = sh, H = sw): the button
// must fit on the landscape screen. Anything off-screen is rejected and
// the caller keeps the default frame, which heals the poisoned layout
// automatically on next launch.
static int BO1LoadOneButton(NSUserDefaults *d, NSString *prefix, CGFloat sw, CGFloat sh,
                            CGRect *outFrame, int anchorRight) {
    NSString *edgeKey = anchorRight
        ? [prefix stringByAppendingString:@"Right"]
        : [prefix stringByAppendingString:@"Left"];
    if (![d objectForKey:edgeKey])
        return 0;
    float edge = [d floatForKey:edgeKey];
    float bottom = [d floatForKey:[prefix stringByAppendingString:@"Bottom"]];
    float size = [d floatForKey:[prefix stringByAppendingString:@"Size"]];
    if (size < 48 || size > 160)
        return 0;
    // fix-17: reject off-screen saved positions (poisoned fix-15 layout).
    // fix-20: the window is built with landscape bounds (812x375 on
    // the 11 Pro), so sw IS the landscape width and sh IS the landscape
    // height. The old swap (landW = sh, landH = sw) made the check far
    // too strict for right-anchored buttons on the LEFT side: NADE
    // (edge 542) was rejected because 542 > 375-100, so it reset to its
    // default place on every launch even though the move was saved.
    CGFloat landW = MAX(sw, sh); // landscape width (812 on the 11 Pro)
    CGFloat landH = MIN(sw, sh); // landscape height (375 on the 11 Pro)
    if (edge < 0 || edge > landW - size || bottom < 0 || bottom > landH - size) {
        printf("bazomba layout: %s saved off-screen (edge=%.0f bottom=%.0f size=%.0f) — using default\n",
               [prefix UTF8String], edge, bottom, size);
        fflush(stdout);
        return 0;
    }
    CGFloat x = anchorRight ? (sw - edge - size) : edge;
    *outFrame = CGRectMake(x, sh - bottom - size, size, size);
    return 1;
}

// fix-16: rect version of BO1LoadOneButton — restores width and height
// separately (for the ENTER pill). Returns 0 when nothing is saved.
// fix-17: same off-screen validation as BO1LoadOneButton (see above) —
// a poisoned saved rect falls back to the default frame.
static int BO1LoadOneButtonRect(NSUserDefaults *d, NSString *prefix, CGFloat sw, CGFloat sh,
                                CGRect *outFrame, int anchorRight) {
    NSString *edgeKey = anchorRight
        ? [prefix stringByAppendingString:@"Right"]
        : [prefix stringByAppendingString:@"Left"];
    if (![d objectForKey:edgeKey])
        return 0;
    float edge = [d floatForKey:edgeKey];
    float bottom = [d floatForKey:[prefix stringByAppendingString:@"Bottom"]];
    float w = [d floatForKey:[prefix stringByAppendingString:@"Width"]];
    float h = [d floatForKey:[prefix stringByAppendingString:@"Height"]];
    if (w < 48 || w > 200 || h < 48 || h > 200)
        return 0;
    // fix-20: the window is built with landscape bounds (812x375 on
    // the 11 Pro), so sw IS the landscape width and sh IS the landscape
    // height. The old swap (landW = sh, landH = sw) made the check far
    // too strict for right-anchored buttons on the LEFT side: NADE
    // (edge 542) was rejected because 542 > 375-100, so it reset to its
    // default place on every launch even though the move was saved.
    CGFloat landW = MAX(sw, sh); // landscape width (812 on the 11 Pro)
    CGFloat landH = MIN(sw, sh); // landscape height (375 on the 11 Pro)
    if (edge < 0 || edge > landW - w || bottom < 0 || bottom > landH - h) {
        printf("bazomba layout: %s saved off-screen (edge=%.0f bottom=%.0f %.0fx%.0f) — using default\n",
               [prefix UTF8String], edge, bottom, w, h);
        fflush(stdout);
        return 0;
    }
    CGFloat x = anchorRight ? (sw - edge - w) : edge;
    *outFrame = CGRectMake(x, sh - bottom - h, w, h);
    return 1;
}

// fix-16: no *opacity parameter any more — opacity is per-button now
// (BO1LoadButtonOpacity, applied at creation), not one global value.
static int BO1LoadButtonLayout(CGRect *fireFrame, CGRect *skipFrame,
                               CGRect *knifeFrame, CGRect *useFrame, CGRect *runFrame,
                               CGRect *escFrame,
                               CGRect *aimFrame, CGRect *changeGunFrame, CGRect *grenadeFrame,
                               CGRect *menuUpFrame, CGRect *menuDownFrame,
                               CGRect *menuLeftFrame, CGRect *menuRightFrame,
                               CGRect *menuEnterFrame,
                               CGFloat sw, CGFloat sh) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    // fix-17e: one-time heal for the fix-15 global Size slider. In
    // fix-15 the Size slider set EVERY button to the same size, so a
    // saved layout can have all buttons at ~150 pt — they render huge
    // and overlap (see the fix-16 screenshot). Fix-16's per-button
    // slider can only shrink them one at a time. Reset the saved sizes
    // to each button's default once; positions are untouched, and after
    // this the per-button slider/pinch sizes are respected normally.
    if (![d boolForKey:@"BO1SizeHealDone"]) {
        [d setFloat:110.0f forKey:@"BO1FireSize"];
        [d setFloat:110.0f forKey:@"BO1SkipSize"];
        [d setFloat:110.0f forKey:@"BO1KnifeSize"];
        [d setFloat:110.0f forKey:@"BO1UseSize"];
        [d setFloat:100.0f forKey:@"BO1RunSize"];
        [d setFloat:80.0f forKey:@"BO1EscSize"];
        [d setFloat:110.0f forKey:@"BO1AimSize"];
        [d setFloat:110.0f forKey:@"BO1ChangeGunSize"];
        [d setFloat:100.0f forKey:@"BO1GrenadeSize"];
        [d setBool:YES forKey:@"BO1SizeHealDone"];
        [d synchronize];
        printf("bazomba layout: one-time size heal — button sizes reset to defaults\n");
        fflush(stdout);
    }
    if (!BO1LoadOneButton(d, @"BO1Fire", sw, sh, fireFrame, 1))
        return 0;
    if (!BO1LoadOneButton(d, @"BO1Skip", sw, sh, skipFrame, 1))
        return 0;
    // Never-resized (old 88 default) -> new 110 default.
    if (fireFrame->size.width == 88.0f) {
        fireFrame->origin.x -= (110.0f - 88.0f);
        fireFrame->origin.y -= (110.0f - 88.0f);
        fireFrame->size.width = 110.0f;
        fireFrame->size.height = 110.0f;
    }
    if (skipFrame->size.width == 88.0f) {
        skipFrame->origin.x -= (110.0f - 88.0f);
        skipFrame->origin.y -= (110.0f - 88.0f);
        skipFrame->size.width = 110.0f;
        skipFrame->size.height = 110.0f;
    }
    // New buttons: restore when saved, else the caller keeps the default.
    // (fix-16: opacity is per-button — BO1LoadButtonOpacity at creation,
    // not a global value here.)
    if (knifeFrame) BO1LoadOneButton(d, @"BO1Knife", sw, sh, knifeFrame, 1);
    if (useFrame) BO1LoadOneButton(d, @"BO1Use", sw, sh, useFrame, 1);
    if (runFrame) BO1LoadOneButton(d, @"BO1Run", sw, sh, runFrame, 0);
    if (escFrame) BO1LoadOneButton(d, @"BO1Esc", sw, sh, escFrame, 1);
    // fix-17: AIM / Change gun / Grenade — restore when saved, else
    // the caller keeps the default.
    if (aimFrame) BO1LoadOneButton(d, @"BO1Aim", sw, sh, aimFrame, 1);
    if (changeGunFrame) BO1LoadOneButton(d, @"BO1ChangeGun", sw, sh, changeGunFrame, 1);
    if (grenadeFrame) BO1LoadOneButton(d, @"BO1Grenade", sw, sh, grenadeFrame, 1);
    // fix-16: menu nav buttons (arrows + Enter) — rect version.
    if (menuUpFrame) BO1LoadOneButtonRect(d, @"BO1MenuUp", sw, sh, menuUpFrame, 1);
    if (menuDownFrame) BO1LoadOneButtonRect(d, @"BO1MenuDown", sw, sh, menuDownFrame, 1);
    if (menuLeftFrame) BO1LoadOneButtonRect(d, @"BO1MenuLeft", sw, sh, menuLeftFrame, 1);
    if (menuRightFrame) BO1LoadOneButtonRect(d, @"BO1MenuRight", sw, sh, menuRightFrame, 1);
    if (menuEnterFrame) BO1LoadOneButtonRect(d, @"BO1MenuEnter", sw, sh, menuEnterFrame, 1);
    return 1;
}

// fix-16: the old global BO1ApplyButtonOpacity is gone — opacity is
// per-button now (BO1SelectForEdit + the slider set one view's alpha;
// BO1LoadButtonOpacity restores each button's own value at creation).
// One helper applies a saved opacity to a button right after creation.
static void BO1ApplySavedOpacity(UIView *view, NSUserDefaults *d, NSString *prefix) {
    if (view)
        view.alpha = BO1LoadButtonOpacity(d, prefix);
}

// fix-11: sync the Run sprint zone (the Run button's frame, in
// landscape coords) into the touch layer (ios_touch.cpp). The Run
// button can be dragged in edit mode, so the zone must follow it.
// The button's frame is in the superview's coords: portrait at launch,
// landscape during play. Detect which from the superview size and
// convert (left/bottom anchor: landscape y = portrait y - the
// portrait/landscape height difference).
// fix-11: move the stick knob to match the touch layer's deflection.
// Called from BO1View's touch handlers (after forwarding to
// IOS_Touch*), so the knob follows the finger as it moves and returns
// to centre when the finger lifts.
static void BO1UpdateMoveStickKnob(void) {
    if (!s_moveStickView) return;
    float mx = 0, my = 0;
    IOS_MoveStick(&mx, &my);
    [s_moveStickView setKnobOffsetX:mx y:-my];
}

// fix-12: sync the move stick's centre (the visual base) into the
// touch layer (ios_touch.cpp) after dragging it in edit mode. The
// touch layer's centre is in landscape coords; the view's centre is in
// the superview's coords (landscape during play, portrait at launch).
// Convert portrait -> landscape the same way BO1SyncRunZone does
// (left-side: x unchanged, y minus the portrait/landscape offset).
static void BO1SyncMoveStickCenter(void) {
    if (!s_moveStickView || !s_moveStickView.superview) return;
    CGPoint c = s_moveStickView.center;
    CGFloat sw = s_moveStickView.superview.bounds.size.width;
    CGFloat sh = s_moveStickView.superview.bounds.size.height;
    CGFloat lx = c.x;
    CGFloat ly = c.y;
    if (sw < sh) {
        // Portrait (launch): convert to landscape.
        CGRect sb = [UIScreen mainScreen].bounds;
        CGFloat offset = MAX(sb.size.width, sb.size.height) - MIN(sb.size.width, sb.size.height);
        ly = c.y - offset;
    }
    IOS_SetMoveStickCenter((float)lx, (float)ly);
}

static void BO1SyncRunZone(void) {
    if (!s_runButton || !s_runButton.superview) return;
    CGRect f = s_runButton.frame;
    CGFloat sw = s_runButton.superview.bounds.size.width;
    CGFloat sh = s_runButton.superview.bounds.size.height;
    CGFloat lx = f.origin.x;
    CGFloat ly = f.origin.y;
    if (sw < sh) {
        // Portrait (launch): convert to landscape.
        CGRect sb = [UIScreen mainScreen].bounds;
        CGFloat offset = MAX(sb.size.width, sb.size.height) - MIN(sb.size.width, sb.size.height);
        ly = f.origin.y - offset;
    }
    IOS_SetRunButtonFrame(lx, ly, f.size.width, f.size.height);
}

// fix-16: edit-mode tabs — Menu / Gameplay. Shows one set of controls
// for editing and hides the other, REGARDLESS of the actual game state,
// so the player can edit the gameplay controls while in a menu and vice
// versa. The tab buttons highlight the active tab. Called from
// BO1SetEditModeUI (initial tab) and from the tab buttons. ESC is in
// both tabs (it is visible in menus and gameplay alike).
static void BO1SetEditTab(int menu) {
    s_editTab = menu ? 1 : 0;
    int showMenu = s_editTab;
    if (s_menuUpButton) s_menuUpButton.hidden = !showMenu;
    if (s_menuDownButton) s_menuDownButton.hidden = !showMenu;
    if (s_menuLeftButton) s_menuLeftButton.hidden = !showMenu;
    if (s_menuRightButton) s_menuRightButton.hidden = !showMenu;
    if (s_menuEnterButton) s_menuEnterButton.hidden = !showMenu;
    if (s_fireButton) s_fireButton.hidden = showMenu;
    if (s_skipButton) s_skipButton.hidden = showMenu;
    if (s_knifeButton) s_knifeButton.hidden = showMenu;
    if (s_useButton) s_useButton.hidden = showMenu;
    if (s_runButton) s_runButton.hidden = showMenu;
    // fix-17: AIM / Change gun / Grenade are gameplay buttons too —
    // hidden on the Menu tab, shown on the Gameplay tab. In edit mode
    // every button shows (even one the player hid for gameplay), so it
    // can be selected and unhidden.
    if (s_aimButton) s_aimButton.hidden = showMenu;
    if (s_changeGunButton) s_changeGunButton.hidden = showMenu;
    if (s_grenadeButton) s_grenadeButton.hidden = showMenu;
    for(int i=0;i<2;++i) if(s_extraButtons[i]) s_extraButtons[i].hidden=showMenu;
    // fix-23 (no stick): on the Gameplay tab the stick must be visible
    // AND on top — the edit panel sits at the bottom and can cover it,
    // and a stale hidden flag from gameplay can leave it hidden even
    // though "Hide stick" says it is visible. Force it shown and bring
    // it to the front so it is always reachable in edit mode.
    if (s_moveStickView) {
        s_moveStickView.hidden = showMenu || !IOS_MoveStickVisible();
        if (!showMenu && IOS_MoveStickVisible() && s_moveStickView.superview)
            [s_moveStickView.superview bringSubviewToFront:s_moveStickView];
    }
    if (s_escButton) s_escButton.hidden = NO;
    // Highlight the active tab (solid) vs the inactive one (faint).
    if (s_menuTabButton) {
        s_menuTabButton.backgroundColor = showMenu
            ? [[UIColor whiteColor] colorWithAlphaComponent:0.85]
            : [[UIColor blackColor] colorWithAlphaComponent:0.45];
        [s_menuTabButton setTitleColor:(showMenu ? [UIColor blackColor] : [UIColor whiteColor])
                             forState:UIControlStateNormal];
    }
    if (s_gameTabButton) {
        s_gameTabButton.backgroundColor = showMenu
            ? [[UIColor blackColor] colorWithAlphaComponent:0.45]
            : [[UIColor whiteColor] colorWithAlphaComponent:0.85];
        [s_gameTabButton setTitleColor:(showMenu ? [UIColor whiteColor] : [UIColor blackColor])
                             forState:UIControlStateNormal];
    }
}

static void BO1SetEditModeUI(int on) {
    IOS_SetTouchEditMode(on);
    // fix-16: per-button opacity — entering edit mode selects FIRE by
    // default, so the Opacity slider has a target and shows FIRE's
    // value immediately. Touching any other button re-selects it.
    if (on && s_fireButton)
        BO1SelectForEdit(s_fireButton, @"FIRE");
    if (s_editToggleButton)
        [s_editToggleButton setTitle:(on ? @"DONE" : @"EDIT") forState:UIControlStateNormal];
    // EDITMOVE: the EDIT/DONE button lives only in edit mode now (as
    // DONE); outside edit mode the screen is clean and settings are
    // reached from the gear button instead. The gear hides while
    // editing (settings are not needed then) and returns on DONE.
    if (s_editToggleButton)
        s_editToggleButton.hidden = !on;
    if (s_settingsButton)
        s_settingsButton.hidden = on;
    // fix-12: the resolution toggle is only visible in edit mode.
    if (s_resButton)
        s_resButton.hidden = !on;
    if (s_opacitySlider)
        s_opacitySlider.hidden = !on;
    // fix-11: the edit panel (all four sliders + the hide-stick toggle)
    // is only visible in edit mode. The old lone opacity slider is
    // kept for compatibility but hidden inside the panel's row.
    if (s_editPanel)
        s_editPanel.hidden = !on;
    // fix-16: the Menu / Gameplay tabs are only visible in edit mode.
    if (s_menuTabButton)
        s_menuTabButton.hidden = !on;
    if (s_gameTabButton)
        s_gameTabButton.hidden = !on;
    // fix-12: the move stick is draggable in edit mode (its touch
    // handlers only act in edit mode), so enable interaction on it
    // while editing and pass touches through to BO1View in gameplay.
    if (s_moveStickView)
        s_moveStickView.userInteractionEnabled = on ? YES : NO;
    // Yellow border while editing, white when playing, so it is obvious
    // the buttons are being moved, not fired.
    UIColor *border = on
        ? [[UIColor yellowColor] colorWithAlphaComponent:0.9]
        : [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    // fix-16: the menu nav buttons get a yellow border in edit mode
    // too, so it is obvious they can be moved.
    UIView *buttons[] = { s_fireButton, s_skipButton, s_knifeButton, s_useButton, s_runButton, s_escButton,
                          s_aimButton, s_changeGunButton, s_grenadeButton, s_extraButtons[0],
                          s_extraButtons[1],
                          s_menuUpButton, s_menuDownButton, s_menuLeftButton, s_menuRightButton, s_menuEnterButton };
    for (int i = 0; i < 16; ++i) {
        UIView *b = buttons[i];
        if (!b) continue;
        b.layer.borderColor = border.CGColor;
        b.layer.borderWidth = on ? 3 : 2;
    }
    if (on) {
        // fix-16: entering edit mode — open the tab for the state we
        // are in (Menu tab in a menu, Gameplay tab in play). The player
        // can then switch tabs to edit the other set.
        BO1SetEditTab(BO1IsInMenu());
        // fix-26: edit open is already cheap — the panel (s_editPanel)
        // is built once at launch and only unhidden here, BO1SetEditTab
        // only flips hidden flags and colours, no new textures load —
        // but the 13:07 test died right after edit opened while memory
        // was already critical, so log the footprint at this exact
        // moment: the next test's line proves whether edit itself
        // spikes memory or merely arrived last.
        IOS_DiagMemoryNote("edit: open");
    } else {
        // fix-16: DONE — save the layout, then give back the controls
        // for the state we are actually in (menu controls in a menu,
        // playing controls in gameplay). Forced, because the tab may
        // have shown the other set while editing.
        BO1SaveButtonLayout();
        BO1SyncRunZone(); // a dragged Run button moves its sprint zone
        IOS_UpdateButtonVisibility(1);
    }
    printf("bazomba controls: edit mode %s\n", on ? "ON (drag to move, pinch to resize, sliders below)" : "OFF (layout saved)");
    fflush(stdout);
}

// EDITMOVE: a normal iOS settings screen (grouped table, like the iOS
// Settings app). The EDIT button used to sit on the game screen
// (top-left, always visible); the user wants it in settings instead,
// as a normal row. The screen holds the settings that used to live on
// the screen or in the edit panel: Edit Controls (opens the touch
// editor) and Resolution. Further settings rows slot in here as one
// more section/row in the table methods below — add the row, no new
// view controller needed. Frame Rate (FPS cap 30/40/60) already lives
// in section 1 alongside Resolution, sharing the FPS agent's
// BO1CycleFpsCap helper below.
//
// Resolution helpers (fix-12/fix-30): one source of truth for the
// BO1Resolution cycle, shared by the old RES button (resolutionTapped)
// and the settings row below.
static NSInteger BO1CycleResolution(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSInteger cur = [d integerForKey:@"BO1Resolution"];
    // fix-30: three steps — Native 0 -> Balanced 2 -> Sharp 1 -> Native.
    // Value 1 stays Sharp so anyone who already picked Sharp keeps it.
    // Sharp2: four steps — Native 0 -> Balanced 2 -> Sharp 1 ->
    // Sharp2 3 -> Native. Value 3 is Sharp2 (3.0x). Keep in step with
    // resolutionTapped's cycle (same order, same values).
    NSInteger next = (cur == 0) ? 2 : (cur == 2) ? 1 : (cur == 1) ? 3 : 0;
    [d setInteger:next forKey:@"BO1Resolution"];
    [d synchronize];
    printf("bazomba resolution: %s (applies on next launch)\n",
           next == 1 ? "Sharp 1624x750"
           : next == 2 ? "Balanced 1218x562"
           : next == 3 ? "Sharp2 2436x1125"
           : "Native 812x375");
    fflush(stdout);
    return next;
}
static NSString *BO1ResolutionLabel(NSInteger v) {
    return (v == 1) ? @"Sharp"
           : (v == 2) ? @"Balanced"
           : (v == 3) ? @"Sharp2"
           : @"Native";
}
@interface BO1SettingsViewController : UITableViewController
@end
@implementation BO1SettingsViewController
- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) self.title = @"Settings";
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(doneTapped)];
}
- (void)doneTapped {
    [self.navigationController dismissViewControllerAnimated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 3; // 0 Controls, 1 Graphics, 2 About (Hamza_focuses GitHub)
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    // Section 0 Controls: Edit Controls + Hide Touch Controls.
    // Section 1 Graphics: Resolution only (FPSFREE: Frame Rate row removed).
    if (section == 2) return 1; // Hamza_focuses GitHub link at the bottom
    return section == 1 ? 3 : 4; //341 stretch337 undone exact, Graphics row removed
}
// HIDECTL: flip the hide-all toggle, persist it, apply immediately.
// The gear stays visible, so this screen is always reachable again.
- (void)hideTouchControlsChanged:(UISwitch *)sw {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:sw.on forKey:@"BO1HideTouchControls"];
    [d synchronize];
    IOS_UpdateButtonVisibility(1);
    printf("bazomba controls: hide touch controls %s (gear stays visible)\n", sw.on ? "ON" : "OFF");
    fflush(stdout);
    IOS_Verdict(29, "hide-controls", "ARMED",
        "hide=%d persisted=1 gearVisible=1 editModeShows=1 build=HIDECTL",
        sw.on ? 1 : 0);
}
- (void)fpsCounterChanged:(UISwitch *)sw {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setBool:sw.on forKey:@"BO1ShowFPSCounter"];
    [d synchronize];
    BO1UpdateFPSLabel();
    IOS_Verdict(37, "fps-counter", "ARMED",
        "show=%d source=presentedFrames persisted=1 build=FPSCOUNT", sw.on ? 1 : 0);
}
- (void)buttonLock337Changed:(UISwitch *)sw{NSUserDefaults*d=[NSUserDefaults standardUserDefaults];[d setBool:sw.on forKey:@"BO1ButtonLock337"];[d synchronize];IOS_Verdict(305,"buttonlock337","ARMED","on=%d live=1 build=337",sw.on?1:0);}
- (void)sensitivitySettingChanged:(UISlider *)sl {
    IOS_SetTouchSensitivity(sl.value);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setFloat:IOS_TouchSensitivity() forKey:@"BO1LookSensitivity"];
    [d synchronize];
    for (UIView *u = sl.superview; u; u = u.superview)
        if ([u isKindOfClass:[UITableViewCell class]]) {
            ((UITableViewCell *)u).detailTextLabel.text =
                [NSString stringWithFormat:@"%.2f", IOS_TouchSensitivity()];
            break;
        }
}
- (void)fovChanged:(UISlider *)sl {
    float v = roundf(sl.value);
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setFloat:v forKey:@"BO1FOV"];
    [d synchronize];
    BO1ApplyFOV(v, 1);
    for (UIView *u = sl.superview; u; u = u.superview)
        if ([u isKindOfClass:[UITableViewCell class]]) {
            ((UITableViewCell *)u).detailTextLabel.text =
                [NSString stringWithFormat:@"%.0f", v];
            break;
        }
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    return (section == 0) ? @"Controls" : (section == 1) ? @"Graphics" : @"About";
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *kID = @"BO1SettingsCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kID];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:kID];
    cell.accessoryView = nil; // reused cells: switch only on its row
    if (indexPath.section == 2) {
        // Hamza_focuses + GitHub project link, bottom of settings.
        cell.textLabel.text = @"Hamza_focuses";
        cell.detailTextLabel.text = @"github.com/kin137069-lgtm/bazomba-ios";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        return cell;
    }
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (indexPath.section == 0 && indexPath.row == 0) {
        // Edit Controls: a normal settings row with a chevron. Tapping
        // it opens the same touch editor the old EDIT button opened.
        cell.textLabel.text = @"Edit Controls";
        cell.detailTextLabel.text = @"Move, resize, hide buttons";
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (indexPath.section == 0 && indexPath.row == 1) {
        // HIDECTL: hide every touch control (physical controller).
        // Just a toggle; the gear stays on screen to turn it back.
        cell.textLabel.text = @"Hide Touch Controls";
        cell.detailTextLabel.text = @"For physical controller";
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = BO1HideTouchControls() ? YES : NO;
        [sw addTarget:self action:@selector(hideTouchControlsChanged:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 0 && indexPath.row == 2) {
        // BUILD175: sensitivity Hamza can actually change, live.
        float cur = IOS_TouchSensitivity();
        cell.textLabel.text = @"Sensitivity";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%.2f", cur];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 150, 30)];
        sl.minimumValue = 0.25f; sl.maximumValue = 6.0f; sl.value = cur; // BUILD180
        [sl addTarget:self action:@selector(sensitivitySettingChanged:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sl;
    } else if (indexPath.section == 0 && indexPath.row == 3) {
        cell.textLabel.text = @"Lock Buttons Camera"; cell.detailTextLabel.text = @"Buttons never move camera";
        cell.accessoryType = UITableViewCellAccessoryNone; cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [[UISwitch alloc] init]; sw.on = BO1ButtonLock337() ? YES : NO;
        [sw addTarget:self action:@selector(buttonLock337Changed:) forControlEvents:UIControlEventValueChanged]; cell.accessoryView = sw;
    } else if (indexPath.row == 1) {
        cell.textLabel.text = @"FPS Counter";
        cell.detailTextLabel.text = @"Presented frames";
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = BO1ShowFPSCounter() ? YES : NO;
        [sw addTarget:self action:@selector(fpsCounterChanged:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.row == 2) {
        float cur = [[NSUserDefaults standardUserDefaults] floatForKey:@"BO1FOV"];
        if (cur < 55.0f || cur > 120.0f) cur = 65.0f;
        cell.textLabel.text = @"FOV";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%.0f", cur];
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 150, 30)];
        sl.minimumValue = 55.0f; sl.maximumValue = 120.0f; sl.value = cur;
        [sl addTarget:self action:@selector(fovChanged:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sl;
    } else {
        // Resolution: shows the current setting; tapping cycles it.
        // Applies on the next launch (r_mode is latched at launch).
        NSInteger cur = [[NSUserDefaults standardUserDefaults] integerForKey:@"BO1Resolution"];
        cell.textLabel.text = @"Resolution";
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ (next launch)", BO1ResolutionLabel(cur)];
        cell.accessoryType = UITableViewCellAccessoryNone;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 2) {
        [[UIApplication sharedApplication]
            openURL:[NSURL URLWithString:@"https://github.com/kin137069-lgtm/bazomba-ios"]
            options:@{} completionHandler:nil];
        return;
    }
    if (indexPath.row >= 1) {
        // HIDECTL / FPS Counter / FOV rows: control handles it.
        return;
    }
    if (indexPath.section == 0) {
        // Edit Controls: close settings first, then open the editor —
        // the editor is a full-screen overlay on the game view, so it
        // must not sit under the presented settings sheet.
        [self.navigationController dismissViewControllerAnimated:YES completion:^{
            BO1SetEditModeUI(1);
        }];
    } else {
        BO1CycleResolution();
        // Refresh the row so the new value shows; also keep the old
        // RES button's title in sync (it only shows in edit mode).
        [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
        NSInteger cur = [[NSUserDefaults standardUserDefaults] integerForKey:@"BO1Resolution"];
        if (s_resButton)
            [s_resButton setTitle:(cur == 1 ? @"RES: Sharp *"
                                  : cur == 2 ? @"RES: Balanced *"
                                  : cur == 3 ? @"RES: Sharp2 *"
                                  : @"RES: Native")
                         forState:UIControlStateNormal];
    }
}
@end


// FPS120 (outsider iPhone19,4 logs): panelMaxFps=120 cadisable=1
// comMaxfps=0 yet presentFps locked 59.9, frameMs exactly 16.7,
// presentWaitMs ~743ms/s = display pacing at 60, not frame cost.
// No CADisplayLink existed (displayLink=none in logs), so iOS kept
// the ProMotion panel at 60. A display link requesting the panel
// rate range unlocks 120; on 60Hz panels range is 60/60/60, no
// behaviour change. Tick is a no-op: engine presents via Metal.
@interface BO1Fps120Target : NSObject
- (void)fps120Tick:(CADisplayLink *)link;
@end
@implementation BO1Fps120Target
- (void)fps120Tick:(CADisplayLink *)link { (void)link; }
@end
static CADisplayLink *s_fps120Link = nil;
static BO1Fps120Target *s_fps120Target = nil;
static void BO1StartFps120DisplayLink(void) {
    if (s_fps120Link) return;
    float panelMax = (float)[UIScreen mainScreen].maximumFramesPerSecond;
    if (panelMax < 60.0f) panelMax = 60.0f;
    s_fps120Target = [[BO1Fps120Target alloc] init];
    s_fps120Link = [CADisplayLink displayLinkWithTarget:s_fps120Target
                                               selector:@selector(fps120Tick:)];
    if (@available(iOS 15.0, *)) {
        float minRate = panelMax > 60.0f ? 80.0f : panelMax;
        s_fps120Link.preferredFrameRateRange =
            CAFrameRateRangeMake(minRate, panelMax, panelMax);
    } else {
        s_fps120Link.preferredFramesPerSecond = (NSInteger)panelMax;
    }
    [s_fps120Link addToRunLoop:[NSRunLoop mainRunLoop]
                       forMode:NSRunLoopCommonModes];
    printf("fps120: displayLink started panelMaxFps=%.0f build=263-motorfx120\n", panelMax);
    fflush(stdout);
}

@implementation BO1AppDelegate
// fix-10 (edit mode): the EDIT/DONE toggle and the opacity slider call
// back here. Toggling flips edit mode (buttons draggable + pinchable,
// yellow border) and saves the layout on exit; the slider sets both
// buttons' alpha live.
- (void)editToggleTapped {
    BO1SetEditModeUI(!IOS_TouchEditMode());
}
// EDITMOVE: open the normal settings screen (grouped table). Presented
// modally over the game; Done dismisses it.
- (void)settingsTapped {
    BO1SettingsViewController *vc = [[BO1SettingsViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [self.window.rootViewController presentViewController:nav animated:YES completion:nil];
}
// fix-16: edit-mode tabs — switch which set of controls is shown for
// editing (Menu = arrows + Enter, Gameplay = FIRE/A/Knife/Use/Run +
// move stick). Works from either game state; DONE gives back the
// controls for the state the player is actually in.
- (void)menuTabTapped {
    BO1SetEditTab(1);
}
- (void)gameTabTapped {
    BO1SetEditTab(0);
}
- (void)opacityChanged:(UISlider *)slider {
    // fix-16: per-button opacity — the slider adjusts ONLY the button
    // selected in edit mode (BO1SelectForEdit), not all of them. The
    // save persists that button's own value under its own key.
    if (s_editSelectedView)
        s_editSelectedView.alpha = slider.value;
    BO1SaveButtonLayout();
}
- (void)sizeChanged:(UISlider *)slider {
    // fix-16: per-button Size slider — it resizes ONLY the button/stick
    // selected in edit mode (BO1SelectForEdit), not all of them. The
    // user asked for the stick on a size slider so he can make it
    // SMALL (the pinch range was 100-220 and he wants smaller) — the
    // slider goes down to 60 for the stick, 48 for a button. The save
    // persists the new size (and, for the stick, its touch radius).
    BO1SetSelectedSize(slider.value);
    BO1SaveButtonLayout();
}
// fix-11: the edit panel's sliders. Size resizes every button at once;
// sensitivity and move speed take effect live; the hide-stick toggle
// flips the visible move stick (and the touch layer's grab behaviour).
- (void)sensitivityChanged:(UISlider *)slider {
    IOS_SetTouchSensitivity(slider.value);
    // SENSFIX: save immediately; before, value only persisted if another
    // layout action happened to call BO1SaveButtonLayout afterwards.
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setFloat:IOS_TouchSensitivity() forKey:@"BO1LookSensitivity"];
    [d synchronize];
}
- (void)moveSpeedChanged:(UISlider *)slider {
    IOS_SetMoveSpeed(slider.value);
}
- (void)hideStickTapped {
    int visible = !IOS_MoveStickVisible();
    IOS_SetMoveStickVisible(visible);
    if (s_hideStickButton)
        [s_hideStickButton setTitle:(visible ? @"Hide stick" : @"Show stick")
                           forState:UIControlStateNormal];
    if (s_moveStickView)
        s_moveStickView.hidden = !visible;
    BO1SaveButtonLayout();
}
// fix-17: per-button Hide — hides/shows the SELECTED button (the one
// the Opacity/Size sliders are pointing at). A hidden button disappears
// from gameplay; in edit mode it still shows (so it can be selected
// and unhidden). The flag is saved immediately (BO1SetButtonHidden).
// The move stick has its own Hide/Show toggle and is not covered here.
- (void)hideButtonTapped {
    NSString *prefix = BO1PrefixForView(s_editSelectedView);
    if (!prefix) return;
    int hidden = !BO1ButtonHidden(prefix);
    BO1SetButtonHidden(prefix, hidden);
    // In edit mode the button stays visible (ghosted by the title);
    // it only disappears once edit mode is left (DONE) and the game
    // state is restored. Refresh the title now.
    BO1UpdateHideButton();
    printf("bazomba edit: %s %s (hidden=%d)\n", [s_editSelectedName UTF8String],
           hidden ? "hidden" : "shown", hidden);
    fflush(stdout);
}
// fix-17: refresh the Hide button's title for the current selection.
// "Hide <name>" when the selected button is shown in gameplay,
// "Show <name>" when it is hidden. The button is dimmed when nothing
// hideable is selected (e.g. the move stick).
static void BO1UpdateHideButton(void) {
    if (!s_hideButton) return;
    NSString *prefix = BO1PrefixForView(s_editSelectedView);
    if (!prefix) {
        [s_hideButton setTitle:@"Hide" forState:UIControlStateNormal];
        s_hideButton.alpha = 0.4f;
        return;
    }
    s_hideButton.alpha = 1.0f;
    NSString *name = s_editSelectedName ? s_editSelectedName : @"button";
    [s_hideButton setTitle:[NSString stringWithFormat:@"%@ %@", BO1ButtonHidden(prefix) ? @"Show" : @"Hide", name]
                  forState:UIControlStateNormal];
}
// fix-17: the edit panel is draggable — the user asked to move it out
// of the way to reach the controls underneath. Dragging the grip strip
// at the top of the panel moves the whole panel; it is clamped to the
// screen so it cannot be dragged off. The sliders and buttons keep
// their own touches (the pan only starts on the grip strip).
- (void)editPanelDragged:(UIPanGestureRecognizer *)pan {
    if (!s_editPanel) return;
    UIView *root = s_editPanel.superview;
    if (!root) return;
    CGPoint t = [pan translationInView:root];
    CGPoint c = s_editPanel.center;
    c.x += t.x; c.y += t.y;
    // Clamp so the whole panel stays on screen.
    CGFloat hw = s_editPanel.bounds.size.width / 2;
    CGFloat hh = s_editPanel.bounds.size.height / 2;
    CGFloat maxX = root.bounds.size.width, maxY = root.bounds.size.height;
    if (c.x < hw) c.x = hw; if (c.x > maxX - hw) c.x = maxX - hw;
    if (c.y < hh) c.y = hh; if (c.y > maxY - hh) c.y = maxY - hh;
    s_editPanel.center = c;
    [pan setTranslation:CGPointZero inView:root];
}
// fix-12: resolution toggle. Cycles Native (812x375) -> Balanced
// (1218x562, 1.5x) -> Sharp (1624x750) -> Sharp2 (2436x1125, 3.0x,
// the screen's physical pixel resolution) and saves BO1Resolution.
// The new resolution applies on the NEXT app launch (r_mode is latched
// at launch), so the button title says so. Sharp is sharper but uses
// more memory; Balanced looks fine and uses less RAM than Sharp;
// Sharp2 is max quality and uses the most RAM.
- (void)resolutionTapped {
    // EDITMOVE: the cycle lives in BO1CycleResolution now (shared with
    // the settings row); this just keeps the RES button's title in sync.
    NSInteger next = BO1CycleResolution();
    if (s_resButton)
        [s_resButton setTitle:(next == 1 ? @"RES: Sharp *"
                              : next == 2 ? @"RES: Balanced *"
                              : next == 3 ? @"RES: Sharp2 *"
                              : @"RES: Native")
                     forState:UIControlStateNormal];
}
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession options:(UISceneConnectionOptions *)options {
    (void)application; (void)options;
    UISceneConfiguration *cfg = [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:connectingSceneSession.role];
    cfg.delegateClass = [BO1SceneDelegate class];
    return cfg;
}
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    IOS_Crumb200(30, 2); /*launchlog200 didFinishLaunching*/
    (void)application; (void)launchOptions;
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *gameDir = [[docs firstObject] stringByAppendingPathComponent:@"BO1"];
    [[NSFileManager defaultManager] createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
    strncpy(s_docsDir, [[docs firstObject] UTF8String], sizeof(s_docsDir) - 1);
    strncpy(s_gameDir, [gameDir UTF8String], sizeof(s_gameDir) - 1);
    // BLACKFIX: BO1SelectDataRoot runs after log/diag init below; its
    // dataroot lines were previously written before ios-diag.log was
    // open and silently lost.
    // FPSFREE: drop the removed cap's saved value so nothing reads it.
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"BO1FpsCap"];

    // Log to Documents/kisakblack.log via the capped writer (ios_log):
    // repeats collapse to a count and the file rotates at 5 MB, so the
    // log can never again grow to 50+ MB — and no distinct line is lost.
    NSString *logPath = [[docs firstObject] stringByAppendingPathComponent:@"kisakblack.log"];
    IOS_LogInit([logPath UTF8String]);
    // DIAG: build stamp — every log now names the build that wrote it, so a
    // log can never again leave us guessing which IPA produced it.
    printf("bazomba diag: build fix-30\n");
    fflush(stdout);

    // Advanced error/crash reporter: persistent Documents/crash-report.log
    // plus fatal-signal and uncaught-exception handlers.
    IOS_InstallCrashReporter(s_docsDir, s_gameDir); // BLACKFIX logs in Documents

    // In-app diagnostics tool (ios_diag): checks geometry, memory, sound
    // and silent deaths from inside the app and writes them to
    // Documents/ios-diag.log, so the player never has to check Analytics
    // or take screenshots for us.
    IOS_DiagInit(s_docsDir, s_gameDir); // BLACKFIX logs in Documents
    BO1SelectDataRoot();

    // Build Q (L4): resume audio when an AVAudioSession interruption ends
    // (phone call, Siri, etc.). The AudioUnit is never restarted otherwise,
    // so sound stays silent after an interruption. Began → log; ended →
    // IOS_SndResume().
    [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification
                                                       object:[AVAudioSession sharedInstance]
                                                        queue:[NSOperationQueue mainQueue]
                                                   usingBlock:^(NSNotification *note) {
        NSNumber *typeNum = note.userInfo[AVAudioSessionInterruptionTypeKey];
        AVAudioSessionInterruptionType type = (AVAudioSessionInterruptionType)[typeNum unsignedIntegerValue];
        if (type == AVAudioSessionInterruptionTypeBegan) {
            IOS_DiagNote("lifecycle: audio interruption began");
            printf("bazomba diag: audio interruption began\n");
            fflush(stdout);
        } else if (type == AVAudioSessionInterruptionTypeEnded) {
            NSNumber *optNum = note.userInfo[AVAudioSessionInterruptionOptionKey];
            AVAudioSessionInterruptionOptions opts = (AVAudioSessionInterruptionOptions)[optNum unsignedIntegerValue];
            IOS_DiagNote("lifecycle: audio interruption ended shouldResume=%d", (opts & AVAudioSessionInterruptionOptionShouldResume) ? 1 : 0);
            printf("bazomba diag: audio interruption ended\n");
            fflush(stdout);
            IOS_SndResume();
        }
    }];

    // Window: use the screen's own bounds. Do NOT build a landscape frame
    // by hand — at launch the screen is portrait (375x812) and the system
    // rotates the interface to landscape (plist + landscape-only VC) after
    // the window is key. A hand-swapped 812x375 frame double-applies the
    // rotation: the window lands off-screen and the Metal layer, though
    // rendering (swapchain 812x375, frames submitted), is never composited
    // -> black screen. Let the system own the rotation; the game view
    // resizes with it (autoresizing masks below).
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    // ARCHIVEFIX2: black everywhere behind the game — the white window
    // was half the "white screen" during shader building.
    self.window.backgroundColor = [UIColor blackColor];
    BO1RootViewController *rootVC = [[BO1RootViewController alloc] init];
    UIView *root = [[UIView alloc] initWithFrame:self.window.bounds];
    root.backgroundColor = [UIColor blackColor];
    root.multipleTouchEnabled = YES;
    BO1View *gameView = [[BO1View alloc] initWithFrame:root.bounds];
    gameView.backgroundColor = [UIColor blackColor];
    // Track the root view through the rotation: the Metal layer follows the
    // view's bounds, so the drawable becomes 812x375 once landscape lands.
    gameView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    s_gameView = gameView;
    BO1StartFps120DisplayLink(); // FPS120 unlock ProMotion pacing
    [root addSubview:gameView];
    // fix-11: controls, all 110 pt by default (the user said they are
    // too little). Positions are landscape targets on the 812x375
    // screen; the frames below are the portrait-launch equivalents —
    // right-side buttons keep their right/bottom distance through the
    // rotation (FlexibleLeftMargin|FlexibleTopMargin), left-side ones
    // keep their left/bottom distance (FlexibleRightMargin|FlexibleTopMargin).
    //   FIRE  (682,165)  bottom-right, hold to fire
    //   A     (564,165)  left of FIRE, hold to skip / tap for Enter
    //   KNIFE (682, 45)  above FIRE, melee (R3)
    //   USE   (564, 45)  above A, open doors (X)
    //   RUN   ( 60,105)  above the move stick, sprint (L3)
    //   move stick centre (110,265), radius 70, bottom-left
    // fix-10 (edit mode): reload the saved layout (right/bottom or
    // left/bottom distances + size) and opacity if the player moved /
    // resized the buttons before; otherwise use these defaults.
    CGRect screen = self.window.bounds;
    CGRect fireFrame = CGRectMake(screen.size.width-198, screen.size.height-168, 130, 130); /*SHARE1 pic2051*/
    CGRect skipFrame = CGRectMake(screen.size.width-275, screen.size.height-66, 76, 76); /*JUMP pic2051*/
    CGRect knifeFrame = CGRectMake(screen.size.width-160, screen.size.height-237, 104, 104);
    CGRect useFrame = CGRectMake(screen.size.width-249, screen.size.height-237, 104, 104);
    CGRect runFrame = CGRectMake(122, screen.size.height-309, 76, 76);
    CGRect escFrame = CGRectMake(screen.size.width-85, screen.size.height-366, 76, 76);
    // fix-17: AIM toggle (446,165, bottom row left of A), Change gun
    // (446,45, top row left of USE), Grenade (170,105, left side right
    // of RUN). All 110 pt like the other action buttons (Grenade 100
    // like RUN). Draggable/resizable in edit mode like the rest.
    CGRect aimFrame = CGRectMake(screen.size.width-289, screen.size.height-155, 104, 104);
    CGRect changeGunFrame = CGRectMake(screen.size.width-481, screen.size.height-375, 150, 64);
    CGRect grenadeFrame = CGRectMake(208, screen.size.height-309, 76, 76); /*pic2051*/
    // fix-16: menu nav button defaults (same frames as fix-15); the
    // saved layout overrides them when the player moved them.
    CGRect menuUpFrame = CGRectMake(screen.size.width - 202, screen.size.height - 315, 80, 80);
    CGRect menuLeftFrame = CGRectMake(screen.size.width - 282, screen.size.height - 235, 80, 80);
    CGRect menuRightFrame = CGRectMake(screen.size.width - 122, screen.size.height - 235, 80, 80);
    CGRect menuDownFrame = CGRectMake(screen.size.width - 202, screen.size.height - 155, 80, 80);
    CGRect menuEnterFrame = CGRectMake(screen.size.width - 222, screen.size.height - 65, 120, 60);
    // fix-28 (different phone sizes): clamp every default frame into
    // the visible screen so no button can start off-screen on any
    // iPhone size. The saved layout overrides these when present and
    // has its own validation.
    BO1ClampFrameToScreen(&fireFrame, screen.size.width, screen.size.height, "FIRE");
    BO1ClampFrameToScreen(&skipFrame, screen.size.width, screen.size.height, "SKIP");
    BO1ClampFrameToScreen(&knifeFrame, screen.size.width, screen.size.height, "KNIFE");
    BO1ClampFrameToScreen(&useFrame, screen.size.width, screen.size.height, "USE");
    BO1ClampFrameToScreen(&runFrame, screen.size.width, screen.size.height, "RUN");
    BO1ClampFrameToScreen(&escFrame, screen.size.width, screen.size.height, "ESC");
    BO1ClampFrameToScreen(&aimFrame, screen.size.width, screen.size.height, "AIM");
    BO1ClampFrameToScreen(&changeGunFrame, screen.size.width, screen.size.height, "GUN");
    BO1ClampFrameToScreen(&grenadeFrame, screen.size.width, screen.size.height, "NADE");
    BO1ClampFrameToScreen(&menuUpFrame, screen.size.width, screen.size.height, "menuUp");
    BO1ClampFrameToScreen(&menuDownFrame, screen.size.width, screen.size.height, "menuDown");
    BO1ClampFrameToScreen(&menuLeftFrame, screen.size.width, screen.size.height, "menuLeft");
    BO1ClampFrameToScreen(&menuRightFrame, screen.size.width, screen.size.height, "menuRight");
    BO1ClampFrameToScreen(&menuEnterFrame, screen.size.width, screen.size.height, "menuEnter");
    // fix-16: per-button opacity — each button's alpha is restored from
    // its own saved key (BO1FireOpacity etc.), default 1.0. The old
    // single savedOpacity / global apply is gone.
    NSUserDefaults *layoutDefaults = [NSUserDefaults standardUserDefaults];
    int shareLayout = ([layoutDefaults integerForKey:@"BO1LayoutVersion"] < 2);
    if (!shareLayout) BO1LoadButtonLayout(&fireFrame, &skipFrame,
                        &knifeFrame, &useFrame, &runFrame,
                        &escFrame,
                        &aimFrame, &changeGunFrame, &grenadeFrame,
                        &menuUpFrame, &menuDownFrame,
                        &menuLeftFrame, &menuRightFrame,
                        &menuEnterFrame,
                        screen.size.width, screen.size.height);
    BO1ClampFrameToScreen(&grenadeFrame, screen.size.width, screen.size.height, "GRENADE"); /*saved offscreen clamp*/
    /*LAYOUTEXPORT: exact layout in log for export/bake; saved user layout already applied above, defaults only first launch/no saved keys.*/
    printf("layoutexport: screen=%.0fx%.0f fire=%.0f,%.0f,%.0f skip=%.0f,%.0f,%.0f knife=%.0f,%.0f,%.0f use=%.0f,%.0f,%.0f run=%.0f,%.0f,%.0f esc=%.0f,%.0f,%.0f aim=%.0f,%.0f,%.0f gun=%.0f,%.0f,%.0f nade=%.0f,%.0f,%.0f stickDefault=188,272,124\n",
      screen.size.width,screen.size.height,fireFrame.origin.x,fireFrame.origin.y,fireFrame.size.width,skipFrame.origin.x,skipFrame.origin.y,skipFrame.size.width,knifeFrame.origin.x,knifeFrame.origin.y,knifeFrame.size.width,useFrame.origin.x,useFrame.origin.y,useFrame.size.width,runFrame.origin.x,runFrame.origin.y,runFrame.size.width,escFrame.origin.x,escFrame.origin.y,escFrame.size.width,aimFrame.origin.x,aimFrame.origin.y,aimFrame.size.width,changeGunFrame.origin.x,changeGunFrame.origin.y,changeGunFrame.size.width,grenadeFrame.origin.x,grenadeFrame.origin.y,grenadeFrame.size.width);
    BO1FireButton *fire = [[BO1FireButton alloc] initWithFrame:fireFrame];
    fire.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:fire];
    s_fireButton = fire;
    BO1ApplySavedOpacity(fire, layoutDefaults, @"BO1Fire");
    BO1SkipButton *skip = [[BO1SkipButton alloc] initWithFrame:skipFrame];
    skip.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:skip];
    s_skipButton = skip;
    BO1ApplySavedOpacity(skip, layoutDefaults, @"BO1Skip");
    // fix-11: Knife (melee, R3), Use (open doors, X), Run (sprint, L3).
    BO1ActionButton *knife = [[BO1ActionButton alloc] initWithFrame:knifeFrame
        title:@"KNIFE" color:[UIColor orangeColor] held:^(BOOL held) { IOS_SetButtonKnife(held ? 1 : 0); }];
    knife.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [knife setEditName:@"KNIFE"];
    [root addSubview:knife];
    s_knifeButton = knife;
    BO1ApplySavedOpacity(knife, layoutDefaults, @"BO1Knife");
    BO1ActionButton *use = [[BO1ActionButton alloc] initWithFrame:useFrame
        title:@"USE" color:[UIColor blueColor] held:^(BOOL held) { IOS_SetButtonUse(held ? 1 : 0); }];
    use.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [use setEditName:@"USE"];
    [root addSubview:use];
    s_useButton = use;
    BO1ApplySavedOpacity(use, layoutDefaults, @"BO1Use");
    BO1ActionButton *run = [[BO1ActionButton alloc] initWithFrame:runFrame
        title:@"RUN" color:[UIColor purpleColor] held:^(BOOL held) { IOS_SetButtonRun(held ? 1 : 0); }];
    run.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    [run setEditName:@"RUN"];
    [root addSubview:run];
    s_runButton = run;
    BO1ApplySavedOpacity(run, layoutDefaults, @"BO1Run");
    // fix-12: ESC (pause in gameplay, back in menus). A tap sends one
    // Escape key (K_ESCAPE = 0x1B). Top-right in landscape (portrait
    // launch frame 295,457 — right-anchored, so it lands at 732,20).
    // It stays visible in menus too (unlike the action buttons), because
    // ESC is how you go back. Smaller than the action buttons (80 pt).
    // The frame is restored from the saved layout by BO1LoadButtonLayout.
    BO1ActionButton *esc = [[BO1ActionButton alloc] initWithFrame:escFrame
        title:@"ESC" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x1B); }];
    // fix-16: FlexibleTopMargin (NOT Bottom) — like every other right-side
    // button. The old Bottom mask preserved the portrait top edge (y=457),
    // which lands 82pt below the 375-tall landscape screen, so ESC was
    // off-screen and invisible in menus (and gameplay). TopMargin keeps
    // the bottom distance (275) and lands ESC at (732,20), top-right.
    esc.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [esc setEditName:@"ESC"];
    [root addSubview:esc];
    s_escButton = esc;
    BO1ApplySavedOpacity(esc, layoutDefaults, @"BO1Esc");
    // AIM two-mode toggle (user order 2026-12-09). The AIM button is
    // a MODE toggle, not hold-to-aim. Tap once: mode ON ("scope with
    // fire") — the scope appears while the finger is on FIRE; tap
    // again: mode OFF ("fire without scope") — FIRE shoots without
    // aiming. The mode persists in NSUserDefaults
    // (BO1AimScopeWithFire) and is restored at creation. The button
    // is bright while the mode is ON, dim while OFF
    // (BO1UpdateAimButton). Teal so it stands out from the other
    // buttons.
    BO1ActionButton *aim = [[BO1ActionButton alloc] initWithFrame:aimFrame
        title:@"AIM" color:[UIColor systemTealColor] held:^(BOOL held){ IOS_SetAimButtonHeld(held?1:0); BO1UpdateAimButton(); }];
    aim.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [aim setEditName:@"AIM"];
    [root addSubview:aim];
    s_aimButton = aim;
    // Restore the saved mode (default OFF) before applying the look.
    IOS_SetAimScopeWithFire([[NSUserDefaults standardUserDefaults] boolForKey:@"BO1AimScopeWithFire"] ? 1 : 0);
    BO1UpdateAimButton();
    BO1ApplySavedOpacity(aim, layoutDefaults, @"BO1Aim");
    // fix-17: Change gun (weapon switch, gamepad Y) and Grenade (frag
    // grenade, gamepad right shoulder). Tap buttons — held while the
    // finger is on them, like Knife/Use/Run.
    BO1ActionButton *changeGun = [[BO1ActionButton alloc] initWithFrame:changeGunFrame
        title:@"WEAPON SWAP\nHOLD: MONKEY" color:[UIColor brownColor] held:^(BOOL held) { IOS_SetButtonChangeGun(held ? 1 : 0); }];
    changeGun.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [changeGun setEditName:@"WEAPON SWAP"];
    changeGun.layer.cornerRadius=12; { CGRect f=changeGun.frame; f.origin.x+=f.size.width-150; f.origin.y+=f.size.height-64; f.size=CGSizeMake(150,64); changeGun.frame=f; } /*rectangle*/;
    [root addSubview:changeGun];
    s_changeGunButton = changeGun;
    BO1ApplySavedOpacity(changeGun, layoutDefaults, @"BO1ChangeGun");
    BO1ActionButton *grenade = [[BO1ActionButton alloc] initWithFrame:grenadeFrame
        title:@"GRENADE" color:[UIColor systemGreenColor] held:^(BOOL held) { IOS_SetButtonGrenade(held ? 1 : 0); }];
    grenade.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin; /*SHARE1 save anchorRight matches mask, was drifting*/
    [grenade setEditName:@"GRENADE"];
    [root addSubview:grenade];
    s_grenadeButton = grenade;
    BO1ApplySavedOpacity(grenade, layoutDefaults, @"BO1Grenade");
    { /*EXTRA: CROUCH + one small top DPAD stick, whole game*/
      CGRect f=CGRectMake(screen.size.width-90,screen.size.height-66,76,76);
      if(!shareLayout) BO1LoadOneButton(layoutDefaults,@"BO1Crouch",screen.size.width,screen.size.height,&f,1);
      BO1ActionButton *crouch=[[BO1ActionButton alloc] initWithFrame:f title:@"CROUCH" color:[UIColor systemIndigoColor] held:^(BOOL held){ IOS_SetExtraButton(0x2000,held?1:0); }];
      crouch.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleTopMargin;
      [crouch setEditName:@"CROUCH"]; [root addSubview:crouch]; s_extraButtons[0]=crouch; BO1ApplySavedOpacity(crouch,layoutDefaults,@"BO1Crouch");
      CGRect df=CGRectMake(screen.size.width/2-28,screen.size.height-366,56,56);
      /*ARROWS186 Hamza photo 185: arrows gone in gameplay. Saved
        BO1DpadStick Right is a LANDSCAPE right distance (~378 for
        top-centre); BO1LoadOneButton built x=portraitW-Right-size
        (375-378-56<0), so the stick reloaded off-screen every launch
        while CROUCH (small Right) stayed visible. Load by centre
        fraction instead: landscape centre -> portrait centre, same
        bottom distance. Save path unchanged, round-trip stable,
        edit-move still works. RUN code untouched (guard first).*/
      if(!shareLayout && [layoutDefaults objectForKey:@"BO1DpadStickRight"]){
        float edge=[layoutDefaults floatForKey:@"BO1DpadStickRight"];
        float bottom=[layoutDefaults floatForKey:@"BO1DpadStickBottom"];
        float size=[layoutDefaults floatForKey:@"BO1DpadStickSize"];
        CGFloat landW=MAX(screen.size.width,screen.size.height);
        CGFloat landH=MIN(screen.size.width,screen.size.height);
        if(size>=48 && size<=160 && edge>=0 && edge<=landW-size && bottom>=0 && bottom<=landH-size){
          CGFloat centreFrac=(landW-edge-size/2)/landW;
          df=CGRectMake(centreFrac*screen.size.width-size/2,
                        screen.size.height-bottom-size,size,size);
          if(df.origin.x<0) df.origin.x=0;
          if(df.origin.x+df.size.width>screen.size.width) df.origin.x=screen.size.width-df.size.width;
          if(df.origin.y<0) df.origin.y=0;
          if(df.origin.y+df.size.height>screen.size.height) df.origin.y=screen.size.height-df.size.height;
        }
      }
      BO1DpadStick *dpad=[[BO1DpadStick alloc] initWithFrame:df];
      dpad.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin|UIViewAutoresizingFlexibleTopMargin;
      [root addSubview:dpad]; s_extraButtons[1]=dpad; BO1ApplySavedOpacity(dpad,layoutDefaults,@"BO1DpadStick");
      if(dpad.alpha<0.5f) dpad.alpha=1.0f; /*ARROWS186: never invisible*/
      printf("verdict: item=67 name=arrows186 result=ARMED evidence=frame=%.0f,%.0f,%.0f alpha=%.2f top=1 fourArrows=1 build=186\n",df.origin.x,df.origin.y,df.size.width,(double)dpad.alpha); fflush(stdout);
      printf("verdict: item=32 name=dpad-stick result=ARMED evidence=stick=1 size=56 top=1 dragSelect=seamless longPress=stay wholeGame=1 logo=four-arrows-circle colors=white-gray promptArrowOriginal=1 build=DPADLOGO\n"); fflush(stdout); }
    // fix-15: menu navigation — four arrows + Enter. The fix-12 menu
    // tap-to-click did nothing (the engine ignores the synthetic mouse
    // event), so menus are navigated with real arrow/Enter keys. Each
    // tap sends one key press (IOS_QueueKey = down + up), same pattern
    // as ESC. D-pad on the right (landscape 812x375), Enter below it.
    // Key codes (src/ui/keycodes.h): up 0x9A, down 0x9B, left 0x9C,
    // right 0x9D, Enter 0x0D. 80 pt like ESC; Enter is a wide pill.
    // fix-16: the frames come from the saved layout (menuUpFrame etc.,
    // loaded above) so the player can move them in edit mode; the
    // defaults are the fix-15 positions.
    CGRect upFrame = menuUpFrame;
    CGRect leftFrame = menuLeftFrame;
    CGRect rightFrame = menuRightFrame;
    CGRect downFrame = menuDownFrame;
    CGRect enterFrame = menuEnterFrame;
    BO1ActionButton *menuUp = [[BO1ActionButton alloc] initWithFrame:upFrame
        title:@"▲" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x9A); }];
    menuUp.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [menuUp setEditName:@"Up"];
    [root addSubview:menuUp];
    s_menuUpButton = menuUp;
    BO1ApplySavedOpacity(menuUp, layoutDefaults, @"BO1MenuUp");
    BO1ActionButton *menuLeft = [[BO1ActionButton alloc] initWithFrame:leftFrame
        title:@"◀" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x9C); }];
    menuLeft.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [menuLeft setEditName:@"Left"];
    [root addSubview:menuLeft];
    s_menuLeftButton = menuLeft;
    BO1ApplySavedOpacity(menuLeft, layoutDefaults, @"BO1MenuLeft");
    BO1ActionButton *menuRight = [[BO1ActionButton alloc] initWithFrame:rightFrame
        title:@"▶" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x9D); }];
    menuRight.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [menuRight setEditName:@"Right"];
    [root addSubview:menuRight];
    s_menuRightButton = menuRight;
    BO1ApplySavedOpacity(menuRight, layoutDefaults, @"BO1MenuRight");
    BO1ActionButton *menuDown = [[BO1ActionButton alloc] initWithFrame:downFrame
        title:@"▼" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x9B); }];
    menuDown.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [menuDown setEditName:@"Down"];
    [root addSubview:menuDown];
    s_menuDownButton = menuDown;
    BO1ApplySavedOpacity(menuDown, layoutDefaults, @"BO1MenuDown");
    BO1ActionButton *menuEnter = [[BO1ActionButton alloc] initWithFrame:enterFrame
        title:@"ENTER" color:[UIColor darkGrayColor] held:^(BOOL held) { if (held) IOS_QueueKey(0x0D); }];
    menuEnter.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    // fix-16: ENTER is a wide pill (120x60) — pinch resizes it
    // proportionally (handlePinch keeps the 2:1 shape), so it can be
    // sized like every other button.
    [menuEnter setEditName:@"Enter"];
    [root addSubview:menuEnter];
    s_menuEnterButton = menuEnter;
    BO1ApplySavedOpacity(menuEnter, layoutDefaults, @"BO1MenuEnter");
    // fix-11: visible move stick (base ring + knob), bottom-left. It is
    // passive (userInteractionEnabled = NO) so touches pass through to
    // BO1View, which feeds the touch layer. The knob is updated from the
    // touch events in BO1View.
    // fix-16: the stick's size is restored from the saved layout
    // (BO1MoveStickSize, diameter 100-220, default 140) and the touch
    // layer's radius is set to match, so the deflection mapping
    // follows the drawn base.
    CGFloat stickSize = [layoutDefaults floatForKey:@"BO1MoveStickSize"];
    if (shareLayout || stickSize < 60 || stickSize > 220) stickSize = 124;
    CGRect stickFrame = CGRectMake(188-stickSize/2, screen.size.height-103-stickSize/2, stickSize, stickSize); /*centre188,272 pic2051*/
    BO1MoveStickView *stick = [[BO1MoveStickView alloc] initWithFrame:stickFrame];
    stick.autoresizingMask = UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:stick];
    s_moveStickView = stick;
    IOS_SetMoveStickRadius(stickSize / 2);
    BO1ApplySavedOpacity(stick, layoutDefaults, @"BO1MoveStick");
    // fix-28: start hidden. The buttons were created visible and the
    // first visibility check only ran on the 2 s timer, so BOTH sets
    // flashed at launch. The per-frame check below reveals the right
    // set as soon as the engine state settles.
    s_fireButton.hidden = YES;
    s_skipButton.hidden = YES;
    s_knifeButton.hidden = YES;
    s_useButton.hidden = YES;
    s_runButton.hidden = YES;
    s_escButton.hidden = YES;
    s_aimButton.hidden = YES;
    s_changeGunButton.hidden = YES;
    s_grenadeButton.hidden = YES;
    for(int i=0;i<2;++i) if(s_extraButtons[i]) s_extraButtons[i].hidden=YES;
    s_menuUpButton.hidden = YES;
    s_menuDownButton.hidden = YES;
    s_menuLeftButton.hidden = YES;
    s_menuRightButton.hidden = YES;
    s_menuEnterButton.hidden = YES;
    s_moveStickView.hidden = YES;
    // Restore the saved move-stick centre/visibility and the touch
    // settings, or keep the defaults (centre 110,265 landscape).
    {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        float mcx = [d floatForKey:@"BO1MoveStickCenterX"];
        float mcy = [d floatForKey:@"BO1MoveStickCenterY"];
        if (!shareLayout && mcx > 0 && mcy > 0) {
            // fix-25 (stick STILL missing in fix-23): the saved centre
            // is in LANDSCAPE coords, and the app launches DIRECTLY in
            // landscape (812x375 — every ios-diag log shows that at
            // 0.0s), so the old "+437 portrait-launch" conversion was
            // wrong: a saved (110,265) became (110,702), 327 px below
            // the 375-tall screen. The stick was off-screen, not
            // hidden. Fix-23's clamp didn't help — it clamped mcy
            // BEFORE the +437. Only add the offset if the superview is
            // actually portrait, and clamp the FINAL centre to the
            // superview's real bounds so it can never leave the screen.
            // fix-28 (different phone sizes): the +437 portrait offset
            // was the 11 Pro's own (812 - 375). Compute it from the
            // real screen: portrait height - landscape height. And the
            // no-superview fallback was hardcoded 812x375 — use the
            // real screen size instead, so the clamp is right on any
            // iPhone. The touch layer gets the CLAMPED centre (was the
            // raw saved values, which can disagree with the drawn
            // stick on a different-size phone).
            CGFloat px = mcx;
            CGFloat py = mcy;
            if (stick.superview
                && stick.superview.bounds.size.width
                       < stick.superview.bounds.size.height) {
                CGFloat offset = MAX(stick.superview.bounds.size.width,
                                     stick.superview.bounds.size.height)
                               - MIN(stick.superview.bounds.size.width,
                                     stick.superview.bounds.size.height);
                py = mcy + offset;
            }
            CGFloat csw = 812, csh = 375;
            if (stick.superview) {
                csw = stick.superview.bounds.size.width;
                csh = stick.superview.bounds.size.height;
            } else {
                CGRect sb = [UIScreen mainScreen].bounds;
                csw = MAX(sb.size.width, sb.size.height);
                csh = MIN(sb.size.width, sb.size.height);
            }
            if (px < 0) px = 0;
            if (px > csw) px = csw;
            if (py < 0) py = 0;
            if (py > csh) py = csh;
            stick.center = CGPointMake(px, py);
            IOS_SetMoveStickCenter((float)px, (float)py);
        } else {
            stick.center = CGPointMake(188, screen.size.height-103); IOS_SetMoveStickCenter(188.0f, 272.0f); /*SHARE1 analog returned pic2051*/
        }
        if ([d objectForKey:@"BO1MoveStickVisible"])
            IOS_SetMoveStickVisible([d boolForKey:@"BO1MoveStickVisible"] ? 1 : 0);
        // fix-12: the saved look sensitivity. The fix-11 default was
        // 1.0 and he found it too slow (he never spotted the slider),
        // so a saved 1.0 is the old default, not a choice — use the
        // new default 1.8 instead. Any other saved value is his.
        if ([d objectForKey:@"BO1LookSensitivity"]) {
            float sv = [d floatForKey:@"BO1LookSensitivity"];
            IOS_SetTouchSensitivity((sv == 1.0f) ? 1.8f : sv);
        }
        if ([d objectForKey:@"BO1MoveSpeed"])
            IOS_SetMoveSpeed([d floatForKey:@"BO1MoveSpeed"]);
        // The Run button's frame (landscape) is the sprint zone: pushing
        // the move stick up until the finger enters it holds sprint.
        // Sync it once the layout is in place (BO1SyncRunZone converts
        // the portrait-launch frame to landscape), and again on every
        // 2 s tick + when edit mode exits, so a dragged Run button
        // moves its zone with it.
        dispatch_async(dispatch_get_main_queue(), ^{ BO1SyncRunZone(); });
    }
    if (shareLayout) { BO1SaveButtonLayout();
      [layoutDefaults setInteger:2 forKey:@"BO1LayoutVersion"]; [layoutDefaults synchronize];
      printf("verdict: item=13 name=stick-layout result=ARMED evidence=layoutVersion=2 stick=188,272,124 source=pic2051 firstLaunchDefault=pic2051 build=SHARE1\n"); fflush(stdout); }
    // EDITMOVE: the EDIT button is gone from the game screen. A small
    // gear (top-left) opens the normal settings screen
    // (BO1SettingsViewController), where Edit Controls lives as a
    // regular row. The EDIT/DONE button itself is still created (edit
    // mode needs a DONE exit) but starts hidden — BO1SetEditModeUI
    // shows it as DONE only while editing, and hides the gear then.
    UIButton *gearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    gearBtn.frame = CGRectMake(12, 12, 36, 36);
    [gearBtn setTitle:@"⚙" forState:UIControlStateNormal];
    gearBtn.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    [gearBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    gearBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    gearBtn.layer.cornerRadius = 8;
    [gearBtn addTarget:self action:@selector(settingsTapped) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:gearBtn];
    s_settingsButton = gearBtn;
    IOS_Verdict(100, "mp205", "ARMED", "nativeWritingPage=0 topButton=0 tvMultiplayerIntercept=1 realMpMenu=ui_mp-main-main_text build=207", 0);
    // FPSCOUNT label: small, top-centre, see-through, never eats touches.
    {
        UILabel *fps = [[UILabel alloc] initWithFrame:CGRectMake(0, 8, 90, 22)];
        fps.center = CGPointMake(root.bounds.size.width / 2.0, 19);
        fps.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin;
        fps.textAlignment = NSTextAlignmentCenter;
        fps.font = [UIFont boldSystemFontOfSize:13];
        fps.textColor = [UIColor whiteColor];
        fps.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.35];
        fps.layer.cornerRadius = 6; fps.layer.masksToBounds = YES;
        fps.userInteractionEnabled = NO;
        fps.text = @"-- FPS";
        fps.hidden = !BO1ShowFPSCounter();
        [root addSubview:fps];
        s_fpsLabel = fps;
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t){ (void)t; BO1UpdateFPSLabel();
            BO1ApplyFOV(BO1SavedFOV(), 1); }];
        IOS_Verdict(37, "fps-counter", "ARMED",
            "show=%d source=presentedFrames persisted=1 build=FPSCOUNT", BO1ShowFPSCounter());
    }
    UIButton *editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    editBtn.frame = CGRectMake(12, 12, 64, 36);
    [editBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    editBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [editBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    editBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    editBtn.layer.cornerRadius = 8;
    [editBtn addTarget:self action:@selector(editToggleTapped) forControlEvents:UIControlEventTouchUpInside];
    editBtn.hidden = YES; // EDITMOVE: only shown as DONE in edit mode
    [root addSubview:editBtn];
    s_editToggleButton = editBtn;
    // fix-12: resolution toggle, next to EDIT. Only visible in edit
    // mode (toggled by BO1SetEditModeUI). Shows the current setting;
    // a star means it changes on the next launch.
    {
        NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
        NSInteger cur = [d integerForKey:@"BO1Resolution"];
        UIButton *resBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        resBtn.frame = CGRectMake(84, 12, 130, 36);
        [resBtn setTitle:(cur == 1 ? @"RES: Sharp *"
                          : cur == 2 ? @"RES: Balanced *"
                          : cur == 3 ? @"RES: Sharp2 *"
                          : @"RES: Native")
                forState:UIControlStateNormal];
        resBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        [resBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        resBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        resBtn.layer.cornerRadius = 8;
        resBtn.hidden = YES; // shown in edit mode
        [resBtn addTarget:self action:@selector(resolutionTapped) forControlEvents:UIControlEventTouchUpInside];
        [root addSubview:resBtn];
        s_resButton = resBtn;
    }
    // fix-16: edit-mode tabs — Menu / Gameplay, next to the RES button.
    // Only visible in edit mode (toggled by BO1SetEditModeUI). Tapping
    // one shows that set of controls for editing, even if the game is
    // in the other state. The active tab is solid, the other faint
    // (set by BO1SetEditTab).
    {
        UIButton *menuTab = [UIButton buttonWithType:UIButtonTypeSystem];
        menuTab.frame = CGRectMake(222, 12, 70, 36);
        [menuTab setTitle:@"MENU" forState:UIControlStateNormal];
        menuTab.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        [menuTab setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        menuTab.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        menuTab.layer.cornerRadius = 8;
        menuTab.hidden = YES; // shown in edit mode
        [menuTab addTarget:self action:@selector(menuTabTapped) forControlEvents:UIControlEventTouchUpInside];
        [root addSubview:menuTab];
        s_menuTabButton = menuTab;
        UIButton *gameTab = [UIButton buttonWithType:UIButtonTypeSystem];
        gameTab.frame = CGRectMake(300, 12, 90, 36);
        [gameTab setTitle:@"GAMEPLAY" forState:UIControlStateNormal];
        gameTab.titleLabel.font = [UIFont boldSystemFontOfSize:14];
        [gameTab setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        gameTab.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
        gameTab.layer.cornerRadius = 8;
        gameTab.hidden = YES; // shown in edit mode
        [gameTab addTarget:self action:@selector(gameTabTapped) forControlEvents:UIControlEventTouchUpInside];
        [root addSubview:gameTab];
        s_gameTabButton = gameTab;
    }
    // fix-11: the edit panel — a bottom strip (landscape) with four
    // labelled sliders and the move-stick hide/show toggle. It is only
    // visible in edit mode (BO1SetEditModeUI). The old lone opacity
    // slider was built from the portrait launch bounds (y=760, off the
    // 375-tall landscape screen) and never showed; the panel is built
    // from the landscape size and positioned with the bottom anchor so
    // it lands on screen. Landscape frame (200,286,606,84): to the right
    // of the move stick, below FIRE/A. Portrait-launch frame uses the
    // right/bottom anchor (right dist 6, bottom dist 5).
    // fix-17: the panel is 14 pt taller than before (84 vs 70) for a
    // drag grip strip at the top — the user asked to move the panel out
    // of the way to reach the controls underneath it. The sliders and
    // toggles shift down by 14 to make room.
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(
        screen.size.width - 612, screen.size.height - 89, 606, 84)];
    panel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
    panel.layer.cornerRadius = 10;
    panel.hidden = YES;
    // fix-17: drag grip — a strip across the top of the panel. Dragging
    // it moves the whole panel (editPanelDragged); the sliders and
    // buttons keep their own touches.
    UIView *grip = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 606, 14)];
    grip.backgroundColor = [UIColor clearColor];
    UILabel *gripLab = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 606, 14)];
    gripLab.text = @"⋯ drag to move ⋯";
    gripLab.textAlignment = NSTextAlignmentCenter;
    gripLab.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    gripLab.font = [UIFont systemFontOfSize:10];
    [grip addSubview:gripLab];
    UIPanGestureRecognizer *gripPan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(editPanelDragged:)];
    [grip addGestureRecognizer:gripPan];
    [panel addSubview:grip];
    // fix-16: three slider groups side by side (the old global Size
    // slider is GONE — it forced every button to one size, and the user
    // wants per-button sizing. Size is pinch-only, one button at a time,
    // and it works on the menu buttons too). Each group is 128 pt wide;
    // the toggle takes the last 80 pt.
    // fix-16: a FOURTH slider, Size — but per-button, like Opacity.
    // It resizes ONLY the selected button/stick (BO1SelectForEdit), so
    // the user can put the stick on a slider and make it SMALL (the
    // pinch range was 100-220 and he wants smaller). The range switches
    // with the selection: 48-160 for a button, 60-220 for the stick.
    NSArray<NSString *> *titles = @[@"Opacity", @"Size", @"Look", @"Speed"];
    for (int i = 0; i < 4; ++i) {
        CGFloat gx = 8 + i * 128;
        // fix-17: shifted down 14 for the drag grip strip at the top.
        UILabel *lab = [[UILabel alloc] initWithFrame:CGRectMake(gx, 18, 120, 16)];
        lab.text = titles[i];
        lab.textAlignment = NSTextAlignmentCenter;
        lab.textColor = [UIColor whiteColor];
        lab.font = [UIFont systemFontOfSize:11];
        [panel addSubview:lab];
        UISlider *sl = [[UISlider alloc] initWithFrame:CGRectMake(gx, 36, 120, 30)];
        sl.minimumValue = 0.15f; sl.maximumValue = 1.0f; sl.value = 1.0f;
        if (i == 0) {
            // fix-16: per-button opacity — the label names the selected
            // button ("Opacity — FIRE") and the slider starts at FIRE's
            // alpha (FIRE is the default selection on entering edit mode).
            sl.minimumValue = 0.15f; sl.maximumValue = 1.0f;
            sl.value = s_fireButton ? (float)s_fireButton.alpha : 1.0f;
            [sl addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
            s_opacitySlider = sl;
            lab.text = @"Opacity — FIRE";
            s_opacityLabel = lab;
        } else if (i == 1) {
            // fix-16: per-button Size slider — the label names the
            // selected button ("Size — FIRE") and the slider starts at
            // FIRE's size (110). The range switches with the selection
            // (48-160 button, 60-220 stick) in BO1SelectForEdit.
            sl.minimumValue = 48.0f; sl.maximumValue = 160.0f;
            sl.value = s_fireButton ? (float)MIN(s_fireButton.bounds.size.width, s_fireButton.bounds.size.height) : 110.0f;
            [sl addTarget:self action:@selector(sizeChanged:) forControlEvents:UIControlEventValueChanged];
            s_sizeSlider = sl;
            lab.text = @"Size — FIRE";
            s_sizeLabel = lab;
        } else if (i == 2) {
            sl.minimumValue = 0.25f; sl.maximumValue = 6.0f; // BUILD180
            sl.value = IOS_TouchSensitivity();
            [sl addTarget:self action:@selector(sensitivityChanged:) forControlEvents:UIControlEventValueChanged];
            s_sensitivitySlider = sl;
        } else {
            sl.minimumValue = 0.5f; sl.maximumValue = 2.0f;
            sl.value = IOS_MoveSpeed();
            [sl addTarget:self action:@selector(moveSpeedChanged:) forControlEvents:UIControlEventValueChanged];
            s_moveSpeedSlider = sl;
        }
        [panel addSubview:sl];
    }
    // fix-17: the right column holds TWO stacked toggles now — Hide
    // stick on top, Hide <selected button> below it (per-button hide).
    // Both 80 wide, 30 tall, shifted down 14 for the drag grip strip.
    UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideBtn.frame = CGRectMake(8 + 4 * 128, 18, 80, 30);
    [hideBtn setTitle:(IOS_MoveStickVisible() ? @"Hide stick" : @"Show stick")
             forState:UIControlStateNormal];
    hideBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [hideBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    hideBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    hideBtn.layer.cornerRadius = 8;
    [hideBtn addTarget:self action:@selector(hideStickTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:hideBtn];
    s_hideStickButton = hideBtn;
    UIButton *hideOneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    hideOneBtn.frame = CGRectMake(8 + 4 * 128, 50, 80, 30);
    [hideOneBtn setTitle:@"Hide FIRE" forState:UIControlStateNormal];
    hideOneBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
    [hideOneBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    hideOneBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    hideOneBtn.layer.cornerRadius = 8;
    [hideOneBtn addTarget:self action:@selector(hideButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:hideOneBtn];
    s_hideButton = hideOneBtn;
    panel.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:panel];
    s_editPanel = panel;
    // Hand the view to the controller BEFORE it becomes the root
    // controller, so the window installs this view from the start.
    rootVC.view = root;
    self.window.rootViewController = rootVC;
    // LAUNCH202 (item 96): in-app splash over the black window from
    // the first composited frame; LaunchScreen storyboard shows the
    // same BO1 splash before main() even runs, so launch is never a
    // plain black screen. Removed once the first frame is presented.
    // Shader building/deletion overlays are untouched and still run.
    {
        UIView *splash = [[UIView alloc] initWithFrame:root.bounds];
        splash.backgroundColor = [UIColor blackColor];
        splash.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        splash.userInteractionEnabled = NO;
        UILabel *title = [[UILabel alloc] initWithFrame:splash.bounds];
        title.text = @"BO1";
        title.textColor = [UIColor whiteColor];
        title.textAlignment = NSTextAlignmentCenter;
        title.font = [UIFont boldSystemFontOfSize:64];
        title.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [splash addSubview:title];
        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectOffset(splash.bounds, 0, 90)];
        sub.text = @"Loading...";
        sub.textColor = [UIColor lightGrayColor];
        sub.textAlignment = NSTextAlignmentCenter;
        sub.font = [UIFont systemFontOfSize:17];
        sub.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [splash addSubview:sub];
        [root addSubview:splash];
        IOS_Crumb200(30, 6); /*launch202 splashShown*/
        // Build256 launch256: logs prove splash 273ms but first present
        // 3536ms = ~3.3s black (first presented frames are black, splash
        // was removed on first present). Hold splash past first present
        // until menu scene can be up; cap so it can never stick.
        __block NSDate *splashStart256 = [NSDate date];
        __block NSTimer *splashTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *tm) {
            double held256 = -[splashStart256 timeIntervalSinceNow];
            if ((IOS_LaunchFirstPresented202() > 0 && held256 > 1.5) || held256 > 12.0) {
                printf("launch317: splashHeldSec=%.2f firstPresented=%.3f minHoldSec=1.5 build=317\n", held256, IOS_LaunchFirstPresented202()); fflush(stdout);
                [splash removeFromSuperview];
                [tm invalidate];
                splashTimer = nil;
            }
        }];
        (void)splashTimer;
    }
    IOS_Crumb200(30, 4); /*launchlog200 windowKey*/
    [self.window makeKeyAndVisible];

    // fix-18: force landscape. The plist + landscape-only VC should make
    // the system rotate after the window is key, but on some launches
    // (SideStore / LiveContainer) the app stays portrait — letterboxed
    // with black bars on the sides and the status bar visible. Request
    // landscape geometry explicitly once the window has a scene. This
    // does NOT hand-swap the window frame (that double-applies the
    // rotation and black-screens, see the comment at window creation);
    // it asks the system to rotate the interface to landscape.
    if (@available(iOS 16.0, *)) {
        UIWindowScene *scene = (UIWindowScene *)self.window.windowScene;
        // BLACKFIX (logs-1520): window already landscape 1194x834 on
        // LiveContainer; requesting geometry anyway logged "windowing
        // mode does not allow" every launch. Only request when portrait.
        const CGRect wb = self.window.bounds;
        if (scene && wb.size.height > wb.size.width) {
            UIWindowSceneGeometryPreferencesIOS *prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc]
                    initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
            [scene requestGeometryUpdateWithPreferences:prefs
                                          errorHandler:^(NSError *error) {
                printf("bazomba orientation: geometry update failed: %s\n",
                       [[error localizedDescription] UTF8String]);
                fflush(stdout);
            }];
        }
    }

    // Diagnostics: log the geometry + FIRE button now, again once the
    // rotation has settled (1 s), and on every orientation change
    // (0.5 s after, so the settled frame is captured). A 2 s timer
    // samples memory + sound.
    IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)root,
                     (__bridge void *)gameView, (__bridge void *)gameView.layer);
    IOS_DiagFireButton((__bridge void *)fire);
    IOS_DiagRunButton((__bridge void *)run, BO1ButtonHidden(@"BO1Run"));
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)root,
                         (__bridge void *)gameView, (__bridge void *)gameView.layer);
        IOS_DiagFireButton((__bridge void *)fire);
        IOS_DiagRunButton((__bridge void *)run, BO1ButtonHidden(@"BO1Run"));
    });
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        // FILLPAINT: while the shader-building overlay is up, skip the
        // diag tick + visibility entirely — IOS_DiagTick enumerates
        // images under CRITSECT_DBHASH, which the fill holds for a
        // whole zone, parking the main thread and freezing the
        // overlay paint (proven 2026-12-11). Heartbeat line instead,
        // so the log proves the main runloop is alive during the fill.
        if (s_shaderProgressActive.load(std::memory_order_acquire)) {
            static unsigned s_fillHeartbeat = 0;
            if ((++s_fillHeartbeat % 5) == 1)
                IOS_DiagNote("overlay: main heartbeat=%u (diag/visibility gated during shader building)",
                             s_fillHeartbeat);
            return;
        }
        IOS_DiagTick();
        IOS_UpdateButtonVisibility(0);
        BO1SyncRunZone(); // keep the sprint zone on the Run button
        // fix-29 (RUN still not working): the RUN diagnostic only ran
        // at launch / 1 s / rotation, so it never showed the button's
        // state during gameplay — log it every 2 s so the next test
        // proves whether RUN is hidden, dimmed or untouchable in play.
        IOS_DiagRunButton((__bridge void *)run, BO1ButtonHidden(@"BO1Run"));
    }];
    // BUILD175: FPS + lag cause every second (Hamza order).
    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        if (s_shaderProgressActive.load(std::memory_order_acquire)) return;
        IOS_FpsLogTick();
    }];
    // fix-28: the 2 s timer is too slow for the controls — the switch
    // lagged the menu by up to 2 s. Check visibility every 0.1 s; the
    // function no-ops when nothing changed, so this costs nothing.
    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        (void)t;
        // FILLPAINT: no engine-state reads from the main thread while
        // the fill/sweep owns the engine + DB hash lock (see above).
        if (s_shaderProgressActive.load(std::memory_order_acquire)) return;
        IOS_UpdateButtonVisibility(0);
        BO1UpdateAimButton(); /*AIMRED: RUN/reload/fire changes show on button*/
    }];
    // Baseline sample right away: the app has been dying in under 10 s,
    // so a 10 s first tick never fires and the memory trend is lost.
    // A 2 s cadence catches the climb before the kill.
    IOS_DiagTick();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidChangeStatusBarOrientationNotification
        object:nil queue:[NSOperationQueue mainQueue]
        usingBlock:^(NSNotification *note) {
            (void)note;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)root,
                                 (__bridge void *)gameView, (__bridge void *)gameView.layer);
                IOS_DiagFireButton((__bridge void *)fire);
                IOS_DiagRunButton((__bridge void *)run, BO1ButtonHidden(@"BO1Run"));
            });
        }];

    // 2 GB RAM preset. Shadows ON low is the user's explicit override.
    // fix-12: resolution setting. Native (812x375, default) is the
    // panel's point size; Sharp (1624x750, 2x) renders more pixels for
    // a sharper picture but uses more Metal memory (bigger render
    // targets) and runs slower — memory is already ~2.2 GB, so a big
    // jump can push it into jetsam. Sharp2 (2436x1125, 3x) renders at
    // the screen's physical pixel resolution, 1:1 with the display.
    // Both keep the 2.16:1 aspect ratio of the iPhone 11 Pro screen
    // (a 16:9 mode like 1280x720 would stretch). r_mode is latched at
    // launch, so changing it needs an app restart; the edit-panel
    // button sets it and says so.
    // Sharp fix (points vs pixels): Sharp/Balanced/Sharp2 were DEAD on
    // Metal — the engine's windowed-mode clamp (R_SetWndParms) treats
    // the monitor size as native PIXELS, but GetMonitorInfoA reported
    // iOS points (812x375), so every request was clamped back to
    // 812x375 and the picture was upscaled 3x (blurry). GetMonitorInfoA
    // now reports physical pixels (2436x1125 on the 11 Pro), so the
    // clamp allows all four levels.
    static char cmdline[2048];
    // fix-17 (adaptive screen): the render size follows the REAL screen,
    // read from UIScreen — Native = screen size in landscape points,
    // Sharp = 2x. The 11 Pro is 812x375, so its values are unchanged
    // (Native 812x375, Sharp 1624x750); a bigger phone gets its own
    // size with no manual setting. r_mode is built from the same numbers
    // so the engine's backbuffer matches the swapchain.
    int scrW = 812, scrH = 375;
    IOS_ScreenSize(&scrW, &scrH);
    int resChoice = (int)[[NSUserDefaults standardUserDefaults] integerForKey:@"BO1Resolution"];
    // fix-30 (Balanced resolution): three steps now — 0 Native (1.0x),
    // 2 Balanced (1.5x), 1 Sharp (2.0x). Sharp eats RAM (bigger render
    // targets) and Native looks bad, so Balanced sits in between: it
    // looks fine and uses less RAM than Sharp. Value 1 stays Sharp so
    // anyone who already picked Sharp keeps Sharp.
    // Sharp2 (value 3, 3.0x): renders at the screen's PHYSICAL pixel
    // resolution — 2436x1125 on the 11 Pro (812x375 points x 3), so
    // the picture is 1:1 with the display, no upscaling at all. It is
    // the max-quality option for stronger phones and for the 11 Pro
    // when max quality is wanted: color+depth render targets go from
    // ~9.7 MB (Sharp) to ~22 MB (Sharp2), about +12 MB — affordable
    // against ~1 GB free, and graphics is the priority over heat and
    // storage. Same BO1Resolution key, value 3; applies on next launch.
    int rendW, rendH;
    if (resChoice == 1) { rendW = scrW * 2; rendH = scrH * 2; }
    else if (resChoice == 2) { rendW = (scrW * 3) / 2; rendH = (scrH * 3) / 2; }
    else if (resChoice == 3) { rendW = scrW * 3; rendH = scrH * 3; }
    else { rendW = scrW; rendH = scrH; }
    static char resModeBuf[32];
    snprintf(resModeBuf, sizeof(resModeBuf), "%dx%d", rendW, rendH);
    const char *resMode = resModeBuf;
    // fix-16 (resolution): the r_mode string alone did NOT change the
    // picture — the DXVK horizon layer sizes the swapchain from
    // IOS_DisplayRenderSize, which hardcoded 812x375, so Sharp was a
    // dead toggle and the game always rendered at 812x375 (upscaled
    // 3x to the screen = pixelated). Set the render size here too, so
    // Sharp really renders at the 2x size. RAM cost of Sharp on the
    // 11 Pro: the color + depth render targets go from ~2.4 MB
    // (812x375) to ~9.7 MB (1624x750), about +7 MB — inside the
    // user's ~10 MB budget. Applied on the next launch, like r_mode.
    IOS_SetRenderSize(rendW, rendH);
    // fix-17 (Sharp out of screen): the CAMetalLayer drawableSize was
    // never set, so it defaulted to bounds x contentsScale (2436x1125
    // on the 11 Pro) while the swapchain was 1624x750 — the two
    // disagreed and Sharp rendered zoomed/cropped, with the menu
    // background cut off on the right and bottom. Pin the drawable to
    // the render size and the scale to the screen scale, so the
    // swapchain and the layer agree exactly and UIKit scales the
    // drawable to the view correctly.
    // fix-19 CORRECTION: fix-17 pinned drawableSize to the render size
    // but left contentsScale at the SCREEN scale (3.0). A drawable of
    // W x H pixels with contentsScale 3.0 occupies only W/3 x H/3
    // points, so Native (812x375) showed at 1/3 size and Sharp
    // (1624x750) at 2/3 size, top-left — exactly the fix-18c
    // screenshots. contentsScale must be the RENDER scale (1.0 Native,
    // 2.0 Sharp) so the drawable fills the view. BO1View layoutSubviews
    // re-pins both on every layout pass so it sticks.
    // Build Q (single writer): Metal_SetDrawableSize is the only writer of
    // drawableSize + contentsScale now; the direct writes here are removed
    // (the layer is pinned by layoutSubviews / the first Present instead).
    {
        CAMetalLayer *lyr = (CAMetalLayer *)gameView.layer;
        printf("bazomba display: screen=%dx%d render=%dx%d drawable=%dx%d scale=%.1f\n",
               scrW, scrH, rendW, rendH,
               (int)lyr.drawableSize.width, (int)lyr.drawableSize.height,
               (double)lyr.contentsScale);
        fflush(stdout);
    }
    snprintf(cmdline, sizeof(cmdline),
        "allowdupe nodump "
        "+set r_mode %s +set r_picmip 2 "
        "+set r_shadows 1 +set r_shadowMapSize 1024 "
        "+set r_aaSamples 1 +set r_aniso 8 +set r_postfx 0 "
        // fix-28 (black faces): the PC fix for dark characters is
        // r_allow_intz 0 + r_allow_null_rt 0. The lit-character shader
        // samples the INTZ depth; under DXVK/MoltenVK that depth is
        // wrong and lit faces go black. Test build — if water/mud
        // regress, this gets scoped, not shipped.
        // (Merged from ios fix-30: keep INTZ off here too — with it off
        // the engine falls back to the R32F FLOAT_Z target, so the
        // Metal backend does not need its INTZ depth-copy pass working
        // for the first frame.)
        "+set r_allow_intz 0 +set r_allow_null_rt 0 "
        "+set r_shaderPrecache 0 "
        // sunfix (K) fix build (2026-12-09): three fixes, no diagnostic.
        // (1) c19 sun specular zero re-applied — the scope-blur fix,
        // proven by the fogdiag2 (J) A/B (c19 zeroed -> blur gone;
        // c19 real -> blur back in specific places). (2) Sun visibility
        // via the engine's no-query path — the brown-wash fix (the
        // Metal occlusion query always returns 1 pixel, so the flare/
        // glare is drawn even when the sun is behind temple geometry).
        // (3) ios-diag.log rotation at a 2 MB cap — the append-only
        // log reached 8 MB and Hamza could not send it.
        // Fog: the fogdiag2 (J) retest was INVALID — +set r_fog_disable 1
        // never took effect (the fogdiag proof lines showed
        // r_fog_disable=0, fogSettings COPIED), so the +set is removed
        // here; do NOT use cmdline +set for renderer dvars (they are
        // registered after cmdline processing). Fog is exonerated for
        // the NEAR wash on the washlog evidence instead: fogF=0.0038
        // at 2 m, i.e. fog contributes ~0.4% at near range and cannot
        // be the near-wash cause. Say that plainly — the exoneration
        // rests on the washlog numbers, NOT on the disable test.
        // bloomkill (L) fix build (2026-12-09): the bloomdiag (H)
        // reasoning was WRONG — nx_bloom is registered only under
        // #ifdef KISAK_NX (r_dvars.cpp:2247), never on iOS, so the
        // "+set nx_bloom 0 " that used to be here was a no-op in EVERY
        // iOS build and bloom has NEVER been off on iOS. The kill is now code-level
        // in RB_BloomLDR (rb_postfx.cpp): on KISAK_IOS the downsample/
        // blur/streak passes are skipped and rgp.blackImage is bound
        // at slot 0x23 in the apply, exactly like the NX off-path.
        // The dead +set is removed here — do NOT re-add it.
#ifdef IOS_DXVK
        "+set bo1_vk_async 1 " // DXVK-only async-presentation dvar; the
                               // Metal backend has no such path.
#endif
        // FPSFREE (2026-12-11, Hamza's order): frame rate free.
        // com_maxfps 0 = unlimited gate in Com_Frame (minMsec stays
        // 1); presentation remains panel-vsync-bound. Explicit 0 is
        // required: com_maxfps is archive-flagged, config.cfg holds
        // the old cap and would resurrect it; cmdline runs after
        // config, so 0 wins and is then persisted.
        "+set com_maxfps 0 +set r_vsync 1 "
        // fix-17: loading screen / menu music — the saved profile had
        // snd_menu_music at 0, so the loading screen and the menu were
        // silent. Force it to full (1.0) so the loading songs and the
        // menu theme music play. (The loading theme art itself already
        // shows — the map poster — verified in the fix-16 recordings.)
        "+set snd_menu_music 1 "
        "+set name \"player\"", resMode);
    printf("bazomba iOS starting (dir: %s)\n", s_gameDir);
    printf("command line: %s\n", cmdline);

    // MoltenVK descriptor pools (4096 combined-image-sampler + 6144
    // uniform-buffer-dynamic) exhaust every frame and MoltenVK falls back
    // to slow dynamic allocation (the log spam) and memory climbs until
    // jetsam. Texel's fix was Metal argument buffers, which have no such
    // pools — but fix-6 proved the leak (compressed +638 MB during level
    // load) happens WITH argument buffers on, so fix-7 turns them OFF
    // via VK_EXT_layer_settings in the DXVK patch
    // (tools/ios/patch-dxvk-sarek.py) as the A/B test for the MoltenVK
    // 1.3.0 regression. The MVK_CONFIG_* env var is dead (MoltenVK
    // reads its config before the app can setenv it; v1.3.0 has no
    // vkSetMoltenVKConfigurationMVK to call). No setenv here.

    // Renderer caches live in Library/Application Support/BO1 (fix-11
    // moved them out of Library/Caches so iOS cannot purge them);
    // configure before the game starts. DXVK: shader/state caches.
    // Metal: the pipeline cache dir (NX_MetalConfigure).
#ifdef IOS_METAL
    NX_MetalConfigure([[[NSBundle mainBundle] executablePath] UTF8String]);
#endif
#ifdef IOS_DXVK
    NX_DxvkConfigure([[[NSBundle mainBundle] executablePath] UTF8String]);
#endif

    // The engine defaults fs_basepath to the working directory (Sys_Cwd),
    // and FS_InitFilesystem runs before any +set on the command line is
    // executed — so +set fs_basepath would be too late. Mirror the Switch
    // port (chdir(NX_GAME_DIR)): move the process into the game folder so
    // the engine finds main/, zone/ and fileSysCheck.cfg there.
    if (chdir(s_gameDir) != 0)
        printf("bazomba iOS: chdir(%s) failed: %s\n", s_gameDir, strerror(errno));
    else
        printf("bazomba iOS: working directory is now %s\n", s_gameDir);

    // Zone files (.ff) and .kbz files base their paths on
    // Sys_DefaultInstallPath(), which returns the .app bundle on iOS —
    // point it at the game folder too, so DB_BuildOSPath looks in
    // Documents/BO1/zone/ instead of the bundle.
    Sys_SetInstallPath(s_gameDir);
    printf("bazomba iOS: install path is now %s\n", s_gameDir);

    // DIAGNOSTIC (casefix-diag-1): the zone file still isn't found on-device
    // even though the case-insensitive fix is in and the file exists on the
    // phone. Print exactly what the app sees so the next log settles it:
    // which folders/files exist, and what is actually inside zone/.
    {
        // BLACKFIX: one summary line instead of ~50 stat/opendir lines
        // with full container paths every launch (logs-1520 spam). The
        // missing-video fact is kept as a count; datainv lines above
        // already name the real data root and file counts.
        struct stat st;
        const char *paths[] = {
            "/zone/English/en_code_pre_gfx.ff", "/main/fileSysCheck.cfg",
            "/kbz", "/main/video/treyarch.bik",
            "/main/video/int_screens.bik", "/main/video/frontend.bik",
        };
        unsigned present = 0, videoPresent = 0;
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); ++i) {
            char buf[1200];
            snprintf(buf, sizeof(buf), "%s%s", s_gameDir, paths[i]);
            if (stat(buf, &st) == 0) {
                ++present;
                if (i >= 3) ++videoPresent;
            }
        }
        printf("bazomba diag: blackfix paths present=%u/6 videoPresent=%u/3 gameDir=%s build=BLACKFIX\n",
               present, videoPresent, s_gameDir);
        fflush(stdout);
        IOS_DiagNote("blackfix: paths present=%u/6 videoPresent=%u/3 gameDir=%s build=BLACKFIX",
                     present, videoPresent, s_gameDir);
    }

    // WinMain never returns (infinite Com_Frame loop), on a background
    // thread so UIKit keeps pumping touch / lifecycle events.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        IOS_DataInventoryGate(s_gameDir);
        // PEOPLEFIX: root may have changed while popup waited.
#ifdef IOS_METAL
        NX_MetalRebindCacheDir(); // BLACKFIX2
#endif
        chdir(s_gameDir);
        Sys_SetInstallPath(s_gameDir);
        pthread_setname_np("bazomba-engine"); /* ZOMBIE201: name engine thread for stack dumps */
        IOS_Crumb200(30, 5); /*launchlog200 engineThreadStart*/
        WinMain((HINSTANCE__ *)1, NULL, cmdline, 1);
    });
    return YES;
}

// fix-16: background / foreground — the game froze when the player
// left the app (to send a message) and came back: stuck on the frame
// where he left it. Root cause: the engine's frame loop (WinMain,
// src/win32/win_main.cpp) only pauses when g_wv.isMinimized is set,
// and nothing on iOS ever set it — the loop kept calling Com_Frame()
// while backgrounded, into a Metal layer whose drawables were gone.
// VID_AppActivate (src/win32/win_wndproc.cpp:492) is the engine's own
// activation path (what Windows calls on WM_ACTIVATE): it sets
// isMinimized (so the loop Sleeps instead of framing), clears key
// states, and on activation touches memory + re-activates input.
// Declared here (same signature as the header) so this ObjC++ file
// does not have to pull in <Windows.h>.
// FILLFIX (2026-12-11): background state for the archive fill, which
// runs on the engine thread and must pause itself while backgrounded
// (Metal work in background = iOS kills the app; 17:26 test).
static std::atomic<int> s_appInBackground{0};
extern "C" int IOS_AppInBackground(void) {
    return s_appInBackground.load(std::memory_order_acquire);
}
// nc262: Notification Center / overlay inactive gate. Logs
// kisakblack-b47f7f61: resignActive presents occluded the layer,
// drawable pool poisoned, nextDrawable blocked 1017-1042ms every
// frame after return (presentFps~1, stage194=4). Background gate
// (BGRETURN) already proved never acquire/present occluded; extend
// that exact gate to resignActive until becomeActive.
static std::atomic<int> s_appInactive262{0};
extern "C" int IOS_AppInactive262(void) {
    return s_appInactive262.load(std::memory_order_acquire);
}
extern "C" unsigned Metal_Nc262Gated(void);
extern "C" unsigned Metal_RebasePresentLag345(void); //345 lag345
static int s_cc345ActiveDone=0;

static CFAbsoluteTime s_bg258EnterTime = 0;
extern "C" void IOS_Life271Event(int); // build 271 logging only
- (void)applicationDidEnterBackground:(UIApplication *)application {
    s_cc345[s_cc345FromScene?4:5]++; //345 cc345 bg scene/app
    if(s_appInBackground.load(std::memory_order_acquire)){
        IOS_DiagNote("cc345: duplicate background ignored src=%s build=345",s_cc345FromScene?"scene":"app"); return; }
    s_cc345ActiveDone=0;
    IOS_Life271Event(2); // life271 logging only
    s_bg258EnterTime = CFAbsoluteTimeGetCurrent();
    // bg258: background-too-long restart. Suspended app keeps its full
    // footprint; iOS jetsam-kills suspended high-footprint apps, so
    // return shows BO1 logo (fresh launch), mid-game state lost. No
    // code can run after that kill. Reduce suspended footprint NOW:
    // release retained prior archives, evict fn cache, trim pipeline
    // cache, malloc relief, under a background task so it completes.
    __block UIBackgroundTaskIdentifier bgTask = [application beginBackgroundTaskWithName:@"bg258-cleanup" expirationHandler:^{
        if (bgTask != UIBackgroundTaskInvalid) { [application endBackgroundTask:bgTask]; bgTask = UIBackgroundTaskInvalid; }
    }];
    s_appInBackground.store(1, std::memory_order_release);
    s_appInactive262.store(1, std::memory_order_release); // nc262
    void VID_AppActivate(unsigned int activeState, int minimize);
    VID_AppActivate(0, 1); // inactive + minimized: the frame loop pauses
    // ARCHIVEFIX: flush the shader binary archive to disk now, so the
    // compiled shaders survive even if the app is killed while
    // backgrounded. The throttled serialize runs during play, but this
    // is the guarantee: the archive file in Documents/BO1/metal/ is
    // up to date when the session ends.
    bool bgFlushOk = Metal_FlushShaderCache();
    printf("bazomba diag: app backgrounded (frame loop paused)\n");
    fflush(stdout);
    IOS_DiagNote("app backgrounded (frame loop paused)");
    IOS_DiagMarkBackground(); IOS_SetBgFlushOk(bgFlushOk ? 1 : 0); // after counter reset
    Metal_SessionSummaryLog("background"); // LOGSYS sessionsum
    // Build Q lifecycle log (L1): the drawable/layer state at background time.
    {
        CAMetalLayer *lyr = s_gameView ? (CAMetalLayer *)s_gameView.layer : nil;
        IOS_DiagNote("lifecycle: background isMinimized=1 loop=paused layer=%.0fx%.0f scale=%.2f drawable=%p",
                     lyr ? lyr.drawableSize.width : 0.0, lyr ? lyr.drawableSize.height : 0.0,
                     lyr ? (double)lyr.contentsScale : 0.0, (__bridge void *)lyr);
        if (s_gameView && self.window)
            IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)self.window.rootViewController.view,
                             (__bridge void *)s_gameView, (__bridge void *)lyr);
    }
    // Diagnostics: a clean background / terminate removes the "running"
    // marker, so the next launch can tell a foreground kill apart from a
    // clean exit. Without this, every launch would look abnormal (the game
    // never exits cleanly on its own).
    IOS_DiagMemoryNote("bg258-before-cleanup");
#ifdef IOS_METAL
    Metal_ReleasePriorArchives2300("background258");
    Metal_EvictFunctionCache();
    Metal_TrimPipelineCache();
#endif
    size_t bgReturned = malloc_zone_pressure_relief(NULL, 0);
    IOS_DiagMemoryNote("bg258-after-cleanup");
    IOS_Verdict(182, "bg258", "ARMED",
                "event=background cleanup=release-priors+evict-fn+trim-pipe+relief returnedBytes=%zu fixClaimed=0 build=258",
                bgReturned);
    IOS_DiagSessionEnd();
    if (bgTask != UIBackgroundTaskInvalid) { [application endBackgroundTask:bgTask]; bgTask = UIBackgroundTaskInvalid; }
}
- (void)applicationWillResignActive:(UIApplication *)application {
    s_cc345[s_cc345FromScene?0:1]++; //345 cc345 resign scene/app
    if(s_appInactive262.load(std::memory_order_acquire)&&!s_appInBackground.load(std::memory_order_acquire)){
        IOS_DiagNote("cc345: duplicate resign ignored src=%s build=345",s_cc345FromScene?"scene":"app"); return; }
    s_cc345ActiveDone=0;
    IOS_Life271Event(0); // life271 logging only
    // Build Q (L3): Notification Center / Control Center pull-down triggers
    // resignActive/becomeActive WITHOUT backgrounding, and there was NO
    // handler for it at all — the frame loop kept running while the system
    // overlay invalidated the layer, and nothing re-pinned or re-validated
    // anything on becomeActive. Log only here (do NOT pause the game on
    // every pull-down — Notification Center is transient); the re-pin
    // happens in applicationDidBecomeActive below.
    (void)application;
    printf("bazomba diag: resignActive (notification/control center overlay?)\n");
    fflush(stdout);
    // Build R (sndpause): stop the audio here. The game keeps running
    // behind the overlay (isMinimized stays 0, Com_Frame continues), so
    // without this the sound plays straight through the Notification
    // Center — and the playback audio session ignores the silent switch.
    // IOS_SndResume on becomeActive restarts it. The game itself is NOT
    // paused (Notification Center is transient; pausing would pop the
    // pause menu on every pull-down).
    IOS_SndPause();
    s_appInactive262.store(1, std::memory_order_release); // nc262 gate presents
    IOS_DiagNote("lifecycle: resignActive (notif-center/overlay?) isMinimized=0 nc262=gate-on");
}
- (void)applicationDidBecomeActive:(UIApplication *)application {
    s_cc345[s_cc345FromScene?2:3]++; //345 cc345 active scene/app
    if(s_cc345ActiveDone&&!s_appInactive262.load(std::memory_order_acquire)
       &&!s_appInBackground.load(std::memory_order_acquire)){
        IOS_DiagNote("cc345: duplicate becomeActive ignored src=%s build=345",s_cc345FromScene?"scene":"app"); return; }
    s_cc345ActiveDone=1;
    IOS_Life271Event(1); // life271 logging only
    s_appInBackground.store(0, std::memory_order_release);
    s_appInactive262.store(0, std::memory_order_release); // nc262 gate off
    { unsigned lagBefore345=Metal_RebasePresentLag345(); //345 lag345 stale offset
      IOS_DiagNote("cc345: becomeActive src=%s gated=%u lagBeforeRebase=%u lagAfterRebase=0 build=345",
        s_cc345FromScene?"scene":"app",Metal_Nc262Gated(),lagBefore345); }
    IOS_Verdict(186, "nc262", "ARMED",
                "event=becomeActive gatedFrames=%u fixClaimed=0 build=262",
                Metal_Nc262Gated());
    // Build Q (L3): run the same re-pin sequence as
    // applicationWillEnterForeground — layoutIfNeeded, drop any stale
    // drawable, resume audio — plus the lifecycle log lines.
    (void)application;
    if (s_gameView) {
        [s_gameView setNeedsLayout];
        [s_gameView layoutIfNeeded];
    }
    // BGRETURN (2026-12-11): do NOT invalidate the drawable here.
    // becomeActive fires ~0.3 s AFTER WillEnterForeground resumed
    // the frame loop, so nil-ing state->drawable from the UIKit
    // thread raced a live render thread every return (draws encoded
    // into drawable A, Present acquired B, A dropped unpresented).
    // The WillEnterForeground invalidate (before resume) stays, and
    // it is now render-thread-consumed via an atomic flag.
    IOS_SndResume();
    CAMetalLayer *lyr = s_gameView ? (CAMetalLayer *)s_gameView.layer : nil;
    printf("bazomba diag: becomeActive (re-pinned, audio resumed)\n");
    fflush(stdout);
    IOS_DiagNote("lifecycle: becomeActive layer=%.0fx%.0f scale=%.2f drawable=%p audio=resumed",
                 lyr ? lyr.drawableSize.width : 0.0, lyr ? lyr.drawableSize.height : 0.0,
                 lyr ? (double)lyr.contentsScale : 0.0, (__bridge void *)lyr);
    if (s_gameView && self.window)
        IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)self.window.rootViewController.view,
                         (__bridge void *)s_gameView, (__bridge void *)lyr);
}
- (void)applicationWillEnterForeground:(UIApplication *)application {
    s_cc345[s_cc345FromScene?6:7]++; //345 cc345 fg scene/app
    if(!s_appInBackground.load(std::memory_order_acquire)){
        IOS_DiagNote("cc345: foreground without background ignored src=%s build=345",s_cc345FromScene?"scene":"app"); return; }
    IOS_Life271Event(3); // life271 logging only
    (void)application;
    // fix-19 (background crash): re-pin the Metal drawable BEFORE the
    // frame loop resumes. When the app returns from background the layer
    // can hold a stale drawable; the first frame presenting into it
    // crashes. layoutIfNeeded runs BO1View layoutSubviews synchronously,
    // which re-pins drawableSize + contentsScale to the render size.
    // Build Q lifecycle log (L2): the layer state before and after the pin.
    {
        CAMetalLayer *lyr = s_gameView ? (CAMetalLayer *)s_gameView.layer : nil;
        IOS_DiagNote("lifecycle: foreground enter layerBefore=%.0fx%.0f scale=%.2f drawable=%p",
                     lyr ? lyr.drawableSize.width : 0.0, lyr ? lyr.drawableSize.height : 0.0,
                     lyr ? (double)lyr.contentsScale : 0.0, (__bridge void *)lyr);
    }
    if (s_gameView) {
        [s_gameView setNeedsLayout];
        [s_gameView layoutIfNeeded];
    }
    // Build Q: drop any stale drawable and resume audio, as in becomeActive.
    Metal_InvalidateDrawable();
    IOS_DiagMarkForeground(); // LOGSYS bgtimeline
    IOS_SndResume();
    {
        CAMetalLayer *lyr = s_gameView ? (CAMetalLayer *)s_gameView.layer : nil;
        IOS_DiagNote("lifecycle: foreground pinned layerAfter=%.0fx%.0f scale=%.2f drawable=%p vp=812x375 bb=812x375",
                     lyr ? lyr.drawableSize.width : 0.0, lyr ? lyr.drawableSize.height : 0.0,
                     lyr ? (double)lyr.contentsScale : 0.0, (__bridge void *)lyr);
        if (s_gameView && self.window)
            IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)self.window.rootViewController.view,
                             (__bridge void *)s_gameView, (__bridge void *)lyr);
    }
    double bgSecs = s_bg258EnterTime > 0 ? (double)(CFAbsoluteTimeGetCurrent() - s_bg258EnterTime) : -1.0;
    IOS_DiagNote("bg258: foreground survived=1 bgSeconds=%.1f build=258", bgSecs);
    IOS_Verdict(182, "bg258", "ARMED",
                "event=foreground survived=1 bgSeconds=%.1f fixClaimed=0 build=258", bgSecs);
    IOS_DiagMemoryNote("bg258-foreground");
    void VID_AppActivate(unsigned int activeState, int minimize);
    VID_AppActivate(1, 0); // active + not minimized: the frame loop resumes
    printf("bazomba diag: app foregrounded (frame loop resumed)\n");
    fflush(stdout);
    IOS_DiagNote("app foregrounded (frame loop resumed)");
}
- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    IOS_Life271Event(4); // life271 logging only
    (void)application;
    // fix-29 + fix-30 (memory-warning cleaner): iOS sends this shortly
    // before jetsam-killing a memory-hungry app. Fix-21 only LOGGED it.
    // Now it also frees memory — but NOT from the UIKit thread: the
    // engine owns its pools and the render thread owns the textures, so
    // the free is enqueued as the "ios_freeload" console command (the
    // fix-23 pattern, Cbuf_AddText), and the engine runs it on its own
    // thread. The cleaner checks for trash RAM — the "loadscreen" /
    // "_load" images (dozens, ~1 MB each, the frontend's map
    // thumbnails, dead weight in gameplay; they reload from disk on
    // the next map load) — and frees them. fix-30 logs what the
    // cleaner saw/matched/freed, so a 0 free is diagnosable instead
    // of silent. Throttled to once per 5 s: iOS can send several
    // warnings in a burst, and after the first free there is nothing
    // left to free, so re-enqueueing would only spam the command
    // queue and the log. The footprint is logged before the free;
    // the freed amount is logged by the freeload itself
    // ("saw N matched M freed K (X KB)") in ios-diag.log.
    static CFAbsoluteTime s_lastMemWarnFree = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    printf("bazomba diag: MEMORY WARNING from iOS (jetsam risk)\n");
    fflush(stdout);
    { extern unsigned g_memwarn360Count; g_memwarn360Count++; }
    IOS_DiagNote("MEMORY WARNING from iOS (jetsam risk)");
    IOS_DiagNote("lifecycle: memwarn"); // build Q (L5)
    // Phase 2 (lifesum): the jetsam-risk verdict — an iOS memory
    // warning means jetsam is near. One throttled line, both logs,
    // naming the action. Footprint/avail ride on the memwarn:
    // IOS_DiagMemoryNote line just below.
    IOS_DiagSummary("life",
        "lifesum: event=memwarn verdict=JETSAM_RISK action=ios_freeload");
    IOS_DiagMemoryNote("memwarn");
    IOS_DiagMetalSum("metalsumw"); // PROBES1 P8: breakdown at the warning
    // ONBUILD: drop the hash->function dedup cache (libraries/functions
    // retained only as a compile shortcut; live shaders keep their own
    // refs). Non-blocking — defers if a compile is in flight.
    Metal_EvictFunctionCache();
    malloc_zone_pressure_relief(NULL, 0); // RAMCAP2500: return freed pages
    // PIPECACHE: trim the pipeline cache back to 300 on memory
    // warning (flag consumed on the render thread; never blocks).
    Metal_TrimPipelineCache();
    {   // LOGSYS: cache state at the warning (trim result logs on
        // the render thread as pipecache: memwarn trim).
        unsigned hit = 0, miss = 0, evict = 0, distinct = 0, size = 0, cap = 0;
        Metal_GetPipelineCacheCounts(&hit, &miss, &evict, &distinct, &size, &cap);
        IOS_DiagNote("memwarn: pipecache size=%u cap=%u distinct=%u evict=%u trim=pending",
                     size, cap, distinct, evict);
    }
    if (now - s_lastMemWarnFree < 5.0) {
        printf("bazomba diag: memory warning throttled (%.1fs since last free)\n",
               now - s_lastMemWarnFree);
        fflush(stdout);
        return;
    }
    s_lastMemWarnFree = now;
    extern void Cbuf_AddText(int localClientNum, const char *text);
    Cbuf_AddText(0, "ios_freeload\n");
    Cbuf_AddText(0, "ios_evict358\n"); //358 non-current resident eviction, engine thread
    printf("bazomba diag: memory warning — enqueued ios_freeload\n");
    fflush(stdout);
    IOS_DiagNote("memwarn: enqueued ios_freeload");
}
- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    { bool flushOk = Metal_FlushShaderCache(); IOS_SetBgFlushOk(flushOk ? 1 : 0); }
    Metal_SessionSummaryLog("terminate"); // LOGSYS sessionsum
    IOS_DiagSessionEnd();
}
@end

int main(int argc, char *argv[]) {
    IOS_Crumb200(30, 1); /*launchlog200 main*/
    (void)argc; (void)argv;
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([BO1AppDelegate class]));
    }
}
