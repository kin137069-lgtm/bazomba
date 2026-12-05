// ios_touch.cpp — touch state for BO1 iOS. See ios_touch.h.
//
// Design notes:
// - Move stick: positional. Displacement from the touch-down point, clamped
//   to a radius, normalised to -1..1. Release returns it to 0.
// - Look: delta-per-move only. IOS_PollMouseDelta returns the accumulated
//   dx/dy since the last poll and then clears it. No movement, no delta,
//   no aim drift. This is the fix for the "aim keeps moving while my finger
//   is still" bug seen in the Luigi's Mansion build.
// - Buttons are hit-tested by the UIKit view (ios_main.mm) and reported
//   here as bit flags; the XInput layer reads them.
#include "ios_touch.h"
#include <math.h>
#include <string.h>
#include <win32/win_local.h> // sysEventType_t, SE_KEY

// Engine event queue (src/win32/win_main.cpp, compiled on iOS).
// Tap = key press: a touch that goes down and up with almost no movement
// queues an Enter key press+release, which is what "Press Any Key" waits
// for. Path: Sys_QueEvent(SE_KEY, K_ENTER) -> Com_EventLoop -> CL_KeyEvent.
// K_ENTER = 0xD (src/ui/keycodes.h), SE_KEY = 0x1. The FIRE button is a
// UIKit button and never reaches this file, so FIRE stays fire-only.
void Sys_QueEvent(unsigned int time, sysEventType_t type, int value, int value2, int ptrLength, void *ptr);

#define IOS_TAP_RADIUS_PX 12.0f // a touch that moves less than this is a tap

// One key press+release into the engine event queue.
extern "C" void IOS_QueueKey(int key) {
    Sys_QueEvent(0, SE_KEY, key, 1, 0, 0); // key down
    Sys_QueEvent(0, SE_KEY, key, 0, 0, 0); // key up
}

static float s_sensitivity = 1.0f;
static int s_editMode = 0;
static int s_fireHeld = 0;

extern "C" void IOS_SetFire(int held) { s_fireHeld = held ? 1 : 0; }
extern "C" int IOS_FireHeld(void) { return s_fireHeld; }

// Accumulated look deltas (pixels, sensitivity already applied).
static float s_lookDx = 0.0f, s_lookDy = 0.0f;

// Move stick state.
static int s_moveTouch = -1;
static float s_moveDownX = 0, s_moveDownY = 0;
static float s_moveX = 0, s_moveY = 0; // -1..1
// Look drag state.
static int s_lookTouch = -1;
static float s_lookLastX = 0, s_lookLastY = 0;
static float s_lookDownX = 0, s_lookDownY = 0; // down point, for tap detection

#define IOS_MOVE_RADIUS 120.0f

extern "C" float IOS_TouchSensitivity(void) { return s_sensitivity; }
extern "C" void IOS_SetTouchSensitivity(float v) {
    if (v < 0.25f) v = 0.25f;
    if (v > 3.0f) v = 3.0f;
    s_sensitivity = v;
}
extern "C" int IOS_TouchEditMode(void) { return s_editMode; }
extern "C" void IOS_SetTouchEditMode(int on) { s_editMode = on ? 1 : 0; }

extern "C" void IOS_TouchDown(int touchId, float x, float y, float screenW, float /*screenH*/) {
    if (x < screenW * 0.45f && s_moveTouch < 0) {
        s_moveTouch = touchId;
        s_moveDownX = x; s_moveDownY = y;
        s_moveX = 0; s_moveY = 0;
    } else if (s_lookTouch < 0) {
        s_lookTouch = touchId;
        s_lookLastX = x; s_lookLastY = y;
        s_lookDownX = x; s_lookDownY = y;
    }
}

extern "C" void IOS_TouchMove(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        float len = sqrtf(dx * dx + dy * dy);
        if (len > IOS_MOVE_RADIUS) { dx *= IOS_MOVE_RADIUS / len; dy *= IOS_MOVE_RADIUS / len; }
        s_moveX = dx / IOS_MOVE_RADIUS;
        s_moveY = -dy / IOS_MOVE_RADIUS; // up = forward
    } else if (touchId == s_lookTouch) {
        // Delta only. A still finger produces no delta.
        s_lookDx += (x - s_lookLastX) * s_sensitivity;
        s_lookDy += (y - s_lookLastY) * s_sensitivity;
        s_lookLastX = x; s_lookLastY = y;
    }
}

extern "C" void IOS_TouchUp(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        // Tap = key press: down and up with almost no movement.
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_moveTouch = -1; s_moveX = 0; s_moveY = 0;
    }
    if (touchId == s_lookTouch) {
        float dx = x - s_lookDownX, dy = y - s_lookDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_lookTouch = -1;
    }
}

extern "C" int IOS_PollMouseDelta(float *dx, float *dy) {
    if (!dx || !dy) return 0;
    *dx = s_lookDx; *dy = s_lookDy;
    const int moved = (s_lookDx != 0.0f || s_lookDy != 0.0f) ? 1 : 0;
    s_lookDx = 0; s_lookDy = 0;
    return moved;
}

// Move stick, for the XInput layer.
extern "C" void IOS_MoveStick(float *x, float *y) {
    if (x) *x = s_moveX;
    if (y) *y = s_moveY;
}
