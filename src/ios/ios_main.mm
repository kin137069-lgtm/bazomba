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
// when created in didFinishLaunchingWithOptions. Forward-declared here
// because the @interface blocks live below (lines ~110 and ~226); a
// @class is enough since these are only stored as pointers. (CI run
// 47713475242 failed without these: "undeclared identifier".)
@class BO1FireButton;
@class BO1SkipButton;
static BO1FireButton *s_fireButton;
static BO1SkipButton *s_skipButton;
// fix-10 (edit mode): saves the buttons' layout (centre + size) and
// opacity to NSUserDefaults. Forward-declared here because the button
// classes (below) call it on drag/pinch end; defined after
// IOS_UpdateButtonVisibility.
static void BO1SaveButtonLayout(void);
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
//
// fix-10 (edit mode): in edit mode the button does NOT fire. Instead
// a drag moves it (its centre follows the finger, clamped to the
// screen) and a pinch resizes it (48-160 pt, stays round). The layout
// is saved to NSUserDefaults (BO1TouchLayoutV1) on drag/pinch end, so
// it survives relaunch. The opacity slider (BO1EditUI) sets the whole
// view's alpha.
@interface BO1FireButton : UIView {
    CGPoint _dragOffset; // touch point minus button centre, for dragging
}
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
        return;
    }
    (void)touches; (void)event;
    [self setHeld:YES];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!IOS_TouchEditMode())
        return;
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
    (void)touches; (void)event;
    [self setHeld:NO];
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
        label.text = @"A";
        label.textAlignment = NSTextAlignmentCenter;
        label.textColor = [UIColor whiteColor];
        label.font = [UIFont boldSystemFontOfSize:28];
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
        return;
    }
    (void)touches; (void)event;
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
static UISlider *s_opacitySlider = nil;
static float s_buttonOpacity = 1.0f;

static void BO1SaveButtonLayout(void) {
    if (!s_fireButton || !s_skipButton)
        return;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setFloat:(float)s_fireButton.center.x forKey:@"BO1FireCenterX"];
    [d setFloat:(float)s_fireButton.center.y forKey:@"BO1FireCenterY"];
    [d setFloat:(float)s_fireButton.bounds.size.width forKey:@"BO1FireSize"];
    [d setFloat:(float)s_skipButton.center.x forKey:@"BO1SkipCenterX"];
    [d setFloat:(float)s_skipButton.center.y forKey:@"BO1SkipCenterY"];
    [d setFloat:(float)s_skipButton.bounds.size.width forKey:@"BO1SkipSize"];
    [d setFloat:s_buttonOpacity forKey:@"BO1ButtonOpacity"];
    [d synchronize];
}

static int BO1LoadButtonLayout(CGRect *fireFrame, CGRect *skipFrame, float *opacity) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d objectForKey:@"BO1FireCenterX"] || ![d objectForKey:@"BO1SkipCenterX"])
        return 0;
    float fx = [d floatForKey:@"BO1FireCenterX"];
    float fy = [d floatForKey:@"BO1FireCenterY"];
    float fs = [d floatForKey:@"BO1FireSize"];
    float sx = [d floatForKey:@"BO1SkipCenterX"];
    float sy = [d floatForKey:@"BO1SkipCenterY"];
    float ss = [d floatForKey:@"BO1SkipSize"];
    if (fs < 48 || fs > 160 || ss < 48 || ss > 160)
        return 0;
    *fireFrame = CGRectMake(fx - fs / 2, fy - fs / 2, fs, fs);
    *skipFrame = CGRectMake(sx - ss / 2, sy - ss / 2, ss, ss);
    float op = [d floatForKey:@"BO1ButtonOpacity"];
    *opacity = (op >= 0.15f && op <= 1.0f) ? op : 1.0f;
    return 1;
}

static void BO1ApplyButtonOpacity(float opacity) {
    s_buttonOpacity = opacity;
    if (s_fireButton) s_fireButton.alpha = opacity;
    if (s_skipButton) s_skipButton.alpha = opacity;
}

static void BO1SetEditModeUI(int on) {
    IOS_SetTouchEditMode(on);
    if (s_editToggleButton)
        [s_editToggleButton setTitle:(on ? @"DONE" : @"EDIT") forState:UIControlStateNormal];
    if (s_opacitySlider)
        s_opacitySlider.hidden = !on;
    // Yellow border while editing, white when playing, so it is obvious
    // the buttons are being moved, not fired.
    UIColor *border = on
        ? [[UIColor yellowColor] colorWithAlphaComponent:0.9]
        : [[UIColor whiteColor] colorWithAlphaComponent:0.6];
    if (s_fireButton) s_fireButton.layer.borderColor = border.CGColor;
    if (s_skipButton) s_skipButton.layer.borderColor = border.CGColor;
    if (s_fireButton) s_fireButton.layer.borderWidth = on ? 3 : 2;
    if (s_skipButton) s_skipButton.layer.borderWidth = on ? 3 : 2;
    if (!on)
        BO1SaveButtonLayout();
    printf("bazomba controls: edit mode %s\n", on ? "ON (drag to move, pinch to resize, slider for opacity)" : "OFF (layout saved)");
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
- (void)opacityChanged:(UISlider *)slider {
    BO1ApplyButtonOpacity(slider.value);
}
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
    // fix-10 (edit mode): reload the saved layout (centre + size) and
    // opacity if the player moved/resized the buttons before; otherwise
    // use these defaults.
    CGRect screen = self.window.bounds;
    CGRect fireFrame = CGRectMake(
        screen.size.width - 108, screen.size.height - 188, 88, 88);
    CGRect skipFrame = CGRectMake(
        screen.size.width - 216, screen.size.height - 188, 88, 88);
    float savedOpacity = 1.0f;
    BO1LoadButtonLayout(&fireFrame, &skipFrame, &savedOpacity);
    BO1FireButton *fire = [[BO1FireButton alloc] initWithFrame:fireFrame];
    fire.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:fire];
    s_fireButton = fire;
    BO1SkipButton *skip = [[BO1SkipButton alloc] initWithFrame:skipFrame];
    skip.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleTopMargin;
    [root addSubview:skip];
    s_skipButton = skip;
    BO1ApplyButtonOpacity(savedOpacity);
    // fix-10 (edit mode): the EDIT toggle (top-left, always visible) and
    // the opacity slider (bottom centre, only in edit mode). Tapping EDIT
    // turns edit mode on (buttons draggable + pinchable, yellow border);
    // tapping DONE turns it off and saves the layout.
    UIButton *editBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    editBtn.frame = CGRectMake(12, 12, 64, 36);
    [editBtn setTitle:@"EDIT" forState:UIControlStateNormal];
    editBtn.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [editBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    editBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    editBtn.layer.cornerRadius = 8;
    [editBtn addTarget:self action:@selector(editToggleTapped) forControlEvents:UIControlEventTouchUpInside];
    [root addSubview:editBtn];
    s_editToggleButton = editBtn;
    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(
        screen.size.width / 2 - 110, screen.size.height - 52, 220, 30)];
    slider.minimumValue = 0.15f;
    slider.maximumValue = 1.0f;
    slider.value = savedOpacity;
    slider.hidden = YES;
    [slider addTarget:self action:@selector(opacityChanged:) forControlEvents:UIControlEventValueChanged];
    [root addSubview:slider];
    s_opacitySlider = slider;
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
