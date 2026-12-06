// ios_main.mm — iOS entry point (bazomba).
// Mirrors src/nx/nx_main.cpp: set up the game directory, build the
// command line with the 2 GB RAM preset, then hand control to the game's
// WinMain (src/win32/win_main.cpp), which never returns.
//
// Game data lives in Documents/BO1/ (main/ + zone/ + localization.txt),
// copied there by the player on first run. Log: Documents/kisakblack.log.
// Shader cache: Library/Caches (disk, not RAM) — precache OFF, on-demand
// pipelines only, live-pipeline cap 300.
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <errno.h>
#include <dirent.h>
#include <sys/stat.h>
#include <win32/win_common.h>
#include "ios_touch.h"
#include "ios_crash_reporter.h"
#include "ios_log.h"
#include "ios_diag.h"

// WinMain is defined in src/win32/win_main.cpp with C++ linkage
// (int __stdcall WinMain(HINSTANCE__ *, HINSTANCE__ *, char *, int);
// __stdcall is empty under ios_prefix.h). Declare it the same way here —
// an extern "C" declaration would mangle to _WinMain and never match.
struct HINSTANCE__;
int WinMain(HINSTANCE__ *hInstance, HINSTANCE__ *hPrevInstance, char *lpCmdLine, int nCmdShow);
extern "C" void IOS_SetButtons(unsigned short buttons);
extern "C" void NX_DxvkConfigure(const char *executable);

// Game directory, for the engine's file layer.
static char s_gameDir[1024];
extern "C" const char *IOS_GetGameDir(void) { return s_gameDir; }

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
// when created in didFinishLaunchingWithOptions.
static BO1FireButton *s_fireButton;
static BO1SkipButton *s_skipButton;
extern "C" void *IOS_MetalLayer(void) { return s_gameView ? (__bridge void *)s_gameView.layer : NULL; }

@implementation BO1View
+ (Class)layerClass { return [CAMetalLayer class]; }
- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.userInteractionEnabled = YES;
        CAMetalLayer *layer = (CAMetalLayer *)self.layer;
        layer.device = MTLCreateSystemDefaultDevice();
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = YES;
    }
    return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchDown((int)(intptr_t)t, (float)p.x, (float)p.y,
                      (float)self.bounds.size.width, (float)self.bounds.size.height);
    }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchMove((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        IOS_TouchUp((int)(intptr_t)t, (float)p.x, (float)p.y);
    }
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
@interface BO1FireButton : UIView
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
        [self addSubview:label];
    }
    return self;
}
- (void)setHeld:(BOOL)held {
    self.backgroundColor = held
        ? [[UIColor redColor] colorWithAlphaComponent:0.75]
        : [[UIColor redColor] colorWithAlphaComponent:0.35];
    IOS_SetFire(held ? 1 : 0);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self setHeld:YES];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self setHeld:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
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
@interface BO1SkipButton : UIView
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
        label.text = @"A";
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont boldSystemFontOfSize:28];
        [self addSubview:label];
    }
    return self;
}
- (void)setHeld:(BOOL)held {
    self.backgroundColor = held
        ? [[UIColor greenColor] colorWithAlphaComponent:0.75]
        : [[UIColor greenColor] colorWithAlphaComponent:0.35];
    IOS_SetButtonA(held ? 1 : 0);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self setHeld:YES];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self setHeld:NO];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [self setHeld:NO];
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
// player saw. The menu navigation (view-stick up/down arrows + tap
// Enter) lives in the touch layer and needs no hiding — it only does
// anything when a menu is up.
static void IOS_UpdateButtonVisibility(void) {
    // Engine state, declared here (same signatures as
    // src/client/cl_keys.h:116, src/ui/ui_main.h:202,
    // src/universal/dvar.h:158). Dvar read by NAME only (fix-4 rule).
    bool Key_IsCatcherActive(int localClientNum, int mask);
    int UI_IsFullscreen(int localClientNum);
    int Dvar_GetInt(const char *dvarName);
    static int s_lastShown = -1; // -1 = unknown, 0 = hidden, 1 = shown
    int menu = (Key_IsCatcherActive(0, -1) || UI_IsFullscreen(0)) ? 1 : 0;
    int paused = Dvar_GetInt("cl_paused");
    int gameplay = (!menu && !paused) ? 1 : 0;
    if (gameplay == s_lastShown) return;
    s_lastShown = gameplay;
    if (s_fireButton) s_fireButton.hidden = !gameplay;
    if (s_skipButton) s_skipButton.hidden = !gameplay;
    printf("bazomba controls: %s (menu=%d paused=%d)\n",
           gameplay ? "shown (gameplay)" : "hidden (menu/pause)", menu, paused);
    fflush(stdout);
}

@implementation BO1AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application; (void)launchOptions;
    NSArray *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *gameDir = [[docs firstObject] stringByAppendingPathComponent:@"BO1"];
    [[NSFileManager defaultManager] createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
    strncpy(s_gameDir, [gameDir UTF8String], sizeof(s_gameDir) - 1);

    // Log to Documents/kisakblack.log via the capped writer (ios_log):
    // repeats collapse to a count and the file rotates at 5 MB, so the
    // log can never again grow to 50+ MB — and no distinct line is lost.
    NSString *logPath = [[docs firstObject] stringByAppendingPathComponent:@"kisakblack.log"];
    IOS_LogInit([logPath UTF8String]);
    // DIAG: build stamp — every log now names the build that wrote it, so a
    // log can never again leave us guessing which IPA produced it.
    printf("bazomba diag: build fix-10\n");
    fflush(stdout);

    // Advanced error/crash reporter: persistent Documents/crash-report.log
    // plus fatal-signal and uncaught-exception handlers.
    IOS_InstallCrashReporter(s_gameDir);

    // In-app diagnostics tool (ios_diag): checks geometry, memory, sound
    // and silent deaths from inside the app and writes them to
    // Documents/ios-diag.log, so the player never has to check Analytics
    // or take screenshots for us.
    IOS_DiagInit(s_gameDir);

    // Window: use the screen's own bounds. Do NOT build a landscape frame
    // by hand — at launch the screen is portrait (375x812) and the system
    // rotates the interface to landscape (plist + landscape-only VC) after
    // the window is key. A hand-swapped 812x375 frame double-applies the
    // rotation: the window lands off-screen and the Metal layer, though
    // rendering (swapchain 812x375, frames submitted), is never composited
    // -> black screen. Let the system own the rotation; the game view
    // resizes with it (autoresizing masks below).
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    BO1RootViewController *rootVC = [[BO1RootViewController alloc] init];
    UIView *root = [[UIView alloc] initWithFrame:self.window.bounds];
    root.multipleTouchEnabled = YES;
    BO1View *gameView = [[BO1View alloc] initWithFrame:root.bounds];
    // Track the root view through the rotation: the Metal layer follows the
    // view's bounds, so the drawable becomes 812x375 once landscape lands.
    gameView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    s_gameView = gameView;
    [root addSubview:gameView];
    // FIRE, bottom-right, 88pt — reachable while the left thumb is on the
    // move stick and the right thumb is on the view stick. Pinned to the
    // bottom-right so it survives the rotation to landscape. The view
    // stick lives in the touch layer (ios_touch.cpp): touch the right
    // side and it appears under your finger, push and hold to keep
    // turning. The A button (fix-9) sits left of FIRE in the same row:
    // hold it and it holds the gamepad A button — the button the game
    // itself shows for skipping ("Press/Hold A to skip").
    CGRect screen = self.window.bounds;
    BO1FireButton *fire = [[BO1FireButton alloc] initWithFrame:CGRectMake(
        screen.size.width - 108, screen.size.height - 188, 88, 88)];
    fire.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:fire];
    s_fireButton = fire;
    BO1SkipButton *skip = [[BO1SkipButton alloc] initWithFrame:CGRectMake(
        screen.size.width - 216, screen.size.height - 188, 88, 88)];
    skip.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:skip];
    s_skipButton = skip;
    // Hand the view to the controller BEFORE it becomes the root
    // controller, so the window installs this view from the start.
    rootVC.view = root;
    self.window.rootViewController = rootVC;
    [self.window makeKeyAndVisible];

    // Diagnostics: log the geometry + FIRE button now, again once the
    // rotation has settled (1 s), and on every orientation change
    // (0.5 s after, so the settled frame is captured). A 2 s timer
    // samples memory + sound.
    IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)root,
                     (__bridge void *)gameView, (__bridge void *)gameView.layer);
    IOS_DiagFireButton((__bridge void *)fire);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        IOS_DiagGeometry((__bridge void *)self.window, (__bridge void *)root,
                         (__bridge void *)gameView, (__bridge void *)gameView.layer);
        IOS_DiagFireButton((__bridge void *)fire);
    });
    [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        IOS_DiagTick();
        IOS_UpdateButtonVisibility();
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
            });
        }];

    // 2 GB RAM preset. Shadows ON low is the user's explicit override.
    static char cmdline[2048];
    snprintf(cmdline, sizeof(cmdline),
        "allowdupe nodump "
        "+set r_mode 812x375 +set r_picmip 2 "
        "+set r_shadows 1 +set r_shadowMapSize 512 "
        "+set r_aaSamples 1 +set r_aniso 2 +set r_postfx 0 "
        "+set r_shaderPrecache 0 +set bo1_vk_async 1 "
        "+set com_maxfps 30 +set r_vsync 1 "
        "+set name \"player\"");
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

    // DXVK (D3D9 -> Vulkan/MoltenVK -> Metal) shader/state caches live in
    // Library/Caches; configure before the game starts.
    NX_DxvkConfigure([[[NSBundle mainBundle] executablePath] UTF8String]);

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
    printf("bazomba diag: build casefix-diag-1\n");
    {
        struct stat st;
        const char *paths[] = {
            "", "/zone", "/zone/English", "/zone/english",
            "/zone/Common", "/zone/common",
            "/zone/English/en_code_pre_gfx.ff",
            "/zone/english/en_code_pre_gfx.ff",
            "/main/fileSysCheck.cfg", "/kbz",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); ++i) {
            char buf[1200];
            snprintf(buf, sizeof(buf), "%s%s", s_gameDir, paths[i]);
            if (stat(buf, &st) == 0)
                printf("bazomba diag: stat %s -> exists (%lld bytes%s)\n",
                       buf, (long long)st.st_size, S_ISDIR(st.st_mode) ? ", dir" : "");
            else
                printf("bazomba diag: stat %s -> MISSING (%s)\n", buf, strerror(errno));
        }
        for (int which = 0; which < 2; ++which) {
            char dirbuf[1200];
            snprintf(dirbuf, sizeof(dirbuf), "%s/zone%s", s_gameDir, which == 0 ? "" : "/English");
            DIR *d = opendir(dirbuf);
            if (!d) {
                printf("bazomba diag: opendir %s -> FAILED (%s)\n", dirbuf, strerror(errno));
                continue;
            }
            printf("bazomba diag: entries in %s:\n", dirbuf);
            struct dirent *ent;
            int n = 0;
            while ((ent = readdir(d)) != NULL && n < 12) {
                printf("bazomba diag:   [%s]\n", ent->d_name);
                ++n;
            }
            closedir(d);
        }
    }

    // WinMain never returns (infinite Com_Frame loop), on a background
    // thread so UIKit keeps pumping touch / lifecycle events.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        WinMain((HINSTANCE__ *)1, NULL, cmdline, 1);
    });
    return YES;
}

// Diagnostics: a clean background / terminate removes the "running"
// marker, so the next launch can tell a foreground kill apart from a
// clean exit. Without this, every launch would look abnormal (the game
// never exits cleanly on its own).
- (void)applicationDidEnterBackground:(UIApplication *)application {
    (void)application;
    IOS_DiagSessionEnd();
}
- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    IOS_DiagSessionEnd();
}
@end

int main(int argc, char *argv[]) {
    (void)argc; (void)argv;
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([BO1AppDelegate class]));
    }
}
