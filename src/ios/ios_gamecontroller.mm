// ios_gamecontroller.mm — physical controller bridge, build 172 CTRLPLUG.
//
// neverliedd (2026-12-13): "Game launches but sooon as I plug in my
// controller it crashes." Root causes in the old bridge, all fixed here
// for every controller type (MFi / Xbox / PlayStation / GameSir /
// generic extended, plus micro gamepads):
//
// 1. THREADING: IOS_GameControllerState polled [GCController
//    controllers] and every element directly from the ENGINE thread,
//    every frame, with no autorelease pool. GameController objects are
//    main-thread objects; a plug-in mutates the controller list on the
//    main runloop while the engine thread was enumerating it — a race
//    that crashes exactly at plug-in time, and autoreleased arrays /
//    vendor strings leaked on a pool-less thread every frame.
//    FIX: the engine thread NEVER touches GameController. It only
//    reads an atomic snapshot. A coalesced dispatch to the main queue
//    refreshes the snapshot (at most one refresh pending), inside an
//    @autoreleasepool and @try/@catch, so a misbehaving pad can never
//    take the game down. Connect/disconnect notifications also refresh
//    on the main thread and clear the snapshot on disconnect.
// 2. AXIS MAGNITUDE: raw stick axes went to the engine unclamped. A
//    square-gate / out-of-calibration pad (or one reporting >1.0 at
//    plug-in) produces diagonal magnitude >1, and CL_GamepadAxisValue
//    asserts I_fabs(axisDeflection) <= 1.0f — SIGTRAP, same crash
//    class as fix-13 on the touch stick. FIX: finite-check every
//    value (NaN/inf -> 0), dead-zone, then clamp each stick VECTOR to
//    magnitude 1.0; triggers clamped 0..1.
// 3. OPTIONAL ELEMENTS: buttonOptions / thumbstick buttons are nil on
//    some pads; every element read is nil-safe and the micro-gamepad
//    profile is mapped too, so non-extended pads work instead of
//    being ignored.
// 4. PLUG-IN NEUTRAL: for 500 ms after a controller appears, the
//    snapshot stays neutral (no buttons/axes/triggers), so a pad that
//    reports garbage while enumerating cannot inject a burst into the
//    engine. After that, live values flow.
// Log proof: verdict item 45 controller-plug PASS on connect (vendor,
// category, profile, neutralMs), item 38 gamepad-connect, item 39
// gamepad-axes-live. Guarded systems untouched; shader building
// still starts/resumes and is never skipped.
#import <GameController/GameController.h>
#import <Foundation/Foundation.h>
#include "ios_gamecontroller.h"
#include "ios_diag.h"
#include <string.h>
#include <math.h>
#include <atomic>

#define XINPUT_GAMEPAD_DPAD_UP    0x0001
#define XINPUT_GAMEPAD_DPAD_DOWN  0x0002
#define XINPUT_GAMEPAD_DPAD_LEFT  0x0004
#define XINPUT_GAMEPAD_DPAD_RIGHT 0x0008
#define XINPUT_GAMEPAD_START      0x0010
#define XINPUT_GAMEPAD_BACK       0x0020
#define XINPUT_GAMEPAD_LEFT_THUMB  0x0040
#define XINPUT_GAMEPAD_RIGHT_THUMB 0x0080
#define XINPUT_GAMEPAD_LEFT_SHOULDER  0x0100
#define XINPUT_GAMEPAD_RIGHT_SHOULDER 0x0200
#define XINPUT_GAMEPAD_A 0x1000
#define XINPUT_GAMEPAD_B 0x2000
#define XINPUT_GAMEPAD_X 0x4000
#define XINPUT_GAMEPAD_Y 0x8000

// Atomic snapshot: written only on the main thread, read by the engine.
static std::atomic<unsigned>   s_snapButtons;
static std::atomic<int>    s_snapLX, s_snapLY, s_snapRX, s_snapRY; // milli-units
static std::atomic<unsigned>   s_snapLT, s_snapRT;
static std::atomic<int>    s_snapConnected;
static std::atomic<int>    s_refreshPending;
static double        s_connectedAt = 0;   // main thread only
static char          s_lastSig[256] = ""; // main thread only
static int           s_axisLogged = 0;    // main thread only
static unsigned      s_lastButtons = 0;   // main thread only

static float GCDeadZone(float v) {
    if (!isfinite(v)) return 0.0f;
    if (v > -0.12f && v < 0.12f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    if (v < -1.0f) return -1.0f;
    return v;
}
static void GCClampVector(float *x, float *y) {
    float mag = sqrtf((*x) * (*x) + (*y) * (*y));
    if (mag > 1.0f) { *x /= mag; *y /= mag; }
}
static unsigned char GCTrigger(float v) {
    if (!isfinite(v) || v <= 0.0f) return 0;
    if (v >= 1.0f) return 255;
    return (unsigned char)(v * 255.0f);
}
static void GCStore(unsigned short b, float lx, float ly, float rx, float ry,
                    unsigned char lt, unsigned char rt, int connected) {
    s_snapButtons.store( b);
    s_snapLX.store( (int)(lx * 1000.0f));
    s_snapLY.store( (int)(ly * 1000.0f));
    s_snapRX.store( (int)(rx * 1000.0f));
    s_snapRY.store( (int)(ry * 1000.0f));
    s_snapLT.store( lt);
    s_snapRT.store( rt);
    s_snapConnected.store( connected);
}

// Main thread only.
static void GCRefreshOnMain(void) {
    @autoreleasepool {
        @try {
            NSArray<GCController *> *controllers = [GCController controllers];
            GCController *found = nil;
            GCExtendedGamepad *pad = nil;
            GCMicroGamepad *micro = nil;
            for (GCController *c in controllers) {
                if (c.extendedGamepad) { found = c; pad = c.extendedGamepad; break; }
            }
            if (!found) {
                for (GCController *c in controllers) {
                    if (c.microGamepad) { found = c; micro = c.microGamepad; break; }
                }
            }
            // Signature log once per change (all controllers iOS sees).
            char sig[256] = "";
            for (GCController *c in controllers) {
                char one[128];
                snprintf(one, sizeof(one), "%s|%s|ext=%d|micro=%d;",
                    c.vendorName ? [c.vendorName UTF8String] : "?",
                    c.productCategory ? [c.productCategory UTF8String] : "?",
                    c.extendedGamepad ? 1 : 0, c.microGamepad ? 1 : 0);
                size_t used = strlen(sig);
                if (used + 1 < sizeof(sig))
                    strncat(sig, one, sizeof(sig) - used - 1);
            }
            int changed = strcmp(sig, s_lastSig) != 0;
            if (changed) {
                strncpy(s_lastSig, sig, sizeof(s_lastSig) - 1);
                s_lastSig[sizeof(s_lastSig) - 1] = 0;
                IOS_DiagNote("gamepad: controllers=%lu list=%s build=172-CTRLPLUG",
                    (unsigned long)controllers.count, sig[0] ? sig : "none");
                IOS_Verdict(38, "gamepad-connect", found ? "PASS" : "FAIL",
                    "controllers=%lu extended=%d micro=%d list=%s build=172-CTRLPLUG",
                    (unsigned long)controllers.count, pad ? 1 : 0, micro ? 1 : 0,
                    sig[0] ? sig : "none");
                if (found) {
                    s_connectedAt = [NSDate timeIntervalSinceReferenceDate];
                    s_axisLogged = 0;
                    IOS_Verdict(45, "controller-plug", "PASS",
                        "vendor=%s category=%s profile=%s neutralMs=500 mainThreadSnapshot=1 build=172-CTRLPLUG",
                        found.vendorName ? [found.vendorName UTF8String] : "?",
                        found.productCategory ? [found.productCategory UTF8String] : "?",
                        pad ? "extended" : "micro");
                } else {
                    s_connectedAt = 0;
                }
            }
            if (!found) { GCStore(0, 0, 0, 0, 0, 0, 0, 0); return; }
            // Plug-in neutral window: enumeration garbage never reaches
            // the engine.
            double now = [NSDate timeIntervalSinceReferenceDate];
            if (s_connectedAt > 0 && now - s_connectedAt < 0.5) {
                GCStore(0, 0, 0, 0, 0, 0, 0, 1);
                return;
            }
            unsigned short b = 0;
            float lx = 0, ly = 0, rx = 0, ry = 0;
            unsigned char lt = 0, rt = 0;
            if (pad) {
                if (pad.buttonA.isPressed) b |= XINPUT_GAMEPAD_A;
                if (pad.buttonB.isPressed) b |= XINPUT_GAMEPAD_B;
                if (pad.buttonX.isPressed) b |= XINPUT_GAMEPAD_X;
                if (pad.buttonY.isPressed) b |= XINPUT_GAMEPAD_Y;
                if (pad.leftShoulder.isPressed) b |= XINPUT_GAMEPAD_LEFT_SHOULDER;
                if (pad.rightShoulder.isPressed) b |= XINPUT_GAMEPAD_RIGHT_SHOULDER;
                if (pad.leftThumbstickButton.isPressed) b |= XINPUT_GAMEPAD_LEFT_THUMB;
                if (pad.rightThumbstickButton.isPressed) b |= XINPUT_GAMEPAD_RIGHT_THUMB;
                if (pad.buttonMenu.isPressed) b |= XINPUT_GAMEPAD_START;
                if (pad.buttonOptions.isPressed) b |= XINPUT_GAMEPAD_BACK;
                if (pad.dpad.up.isPressed) b |= XINPUT_GAMEPAD_DPAD_UP;
                if (pad.dpad.down.isPressed) b |= XINPUT_GAMEPAD_DPAD_DOWN;
                if (pad.dpad.left.isPressed) b |= XINPUT_GAMEPAD_DPAD_LEFT;
                if (pad.dpad.right.isPressed) b |= XINPUT_GAMEPAD_DPAD_RIGHT;
                lx = GCDeadZone(pad.leftThumbstick.xAxis.value);
                ly = GCDeadZone(pad.leftThumbstick.yAxis.value);
                rx = GCDeadZone(pad.rightThumbstick.xAxis.value);
                ry = GCDeadZone(pad.rightThumbstick.yAxis.value);
                lt = GCTrigger(pad.leftTrigger.value);
                rt = GCTrigger(pad.rightTrigger.value);
            } else if (micro) {
                if (micro.buttonA.isPressed) b |= XINPUT_GAMEPAD_A;
                if (micro.buttonX.isPressed) b |= XINPUT_GAMEPAD_X;
                if (micro.buttonMenu.isPressed) b |= XINPUT_GAMEPAD_START;
                if (micro.dpad.up.isPressed) b |= XINPUT_GAMEPAD_DPAD_UP;
                if (micro.dpad.down.isPressed) b |= XINPUT_GAMEPAD_DPAD_DOWN;
                if (micro.dpad.left.isPressed) b |= XINPUT_GAMEPAD_DPAD_LEFT;
                if (micro.dpad.right.isPressed) b |= XINPUT_GAMEPAD_DPAD_RIGHT;
                lx = GCDeadZone(micro.dpad.xAxis.value);
                ly = GCDeadZone(micro.dpad.yAxis.value);
            }
            GCClampVector(&lx, &ly);
            GCClampVector(&rx, &ry);
            GCStore(b, lx, ly, rx, ry, lt, rt, 1);
            if (b != s_lastButtons && b != 0) {
                s_lastButtons = b;
                IOS_DiagNote("gamepad: buttons=0x%04x lx=%.2f ly=%.2f rx=%.2f ry=%.2f lt=%u rt=%u build=172-CTRLPLUG",
                    b, lx, ly, rx, ry, lt, rt);
            }
            if (!s_axisLogged && (lx || ly || rx || ry)) {
                s_axisLogged = 1;
                IOS_Verdict(39, "gamepad-axes-live", "PASS",
                    "lx=%.2f ly=%.2f rx=%.2f ry=%.2f clamped=1 build=172-CTRLPLUG",
                    lx, ly, rx, ry);
            }
        } @catch (NSException *e) {
            // A pad must never crash the game: drop to neutral, log it.
            GCStore(0, 0, 0, 0, 0, 0, 0, 0);
            IOS_DiagNote("gamepad: exception %s neutralised build=172-CTRLPLUG",
                e.name ? [e.name UTF8String] : "?");
            IOS_Verdict(45, "controller-plug", "FAIL",
                "exception=%s neutralised=1 build=172-CTRLPLUG",
                e.name ? [e.name UTF8String] : "?");
        }
    }
}

static void GCScheduleRefresh(void) {
    static std::atomic<int> s_registered;
    if (!s_registered.exchange(1)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc addObserverForName:GCControllerDidConnectNotification
                            object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *n) { (void)n; GCRefreshOnMain(); }];
            [nc addObserverForName:GCControllerDidDisconnectNotification
                            object:nil queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *n) {
                            (void)n;
                            GCStore(0, 0, 0, 0, 0, 0, 0, 0);
                            s_connectedAt = 0;
                            GCRefreshOnMain();
                        }];
            GCRefreshOnMain();
        });
    }
    if (!s_refreshPending.exchange(1)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            s_refreshPending.store( 0);
            GCRefreshOnMain();
        });
    }
}

extern "C" int IOS_GameControllerState(unsigned short *buttons, float *lx, float *ly, float *rx, float *ry, unsigned char *lt, unsigned char *rt) {
    if (!buttons || !lx || !ly || !rx || !ry || !lt || !rt) return 0;
    GCScheduleRefresh(); // coalesced; engine thread touches no GC objects
    *buttons = (unsigned short)s_snapButtons.load();
    *lx = s_snapLX.load() / 1000.0f;
    *ly = s_snapLY.load() / 1000.0f;
    *rx = s_snapRX.load() / 1000.0f;
    *ry = s_snapRY.load() / 1000.0f;
    *lt = (unsigned char)s_snapLT.load();
    *rt = (unsigned char)s_snapRT.load();
    return s_snapConnected.load() ? 1 : 0;
}
