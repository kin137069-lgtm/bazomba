// ios_touch.cpp — touch state for BO1 iOS. See ios_touch.h.
//
// Design notes:
// - Move stick: positional. Displacement from the touch-down point, clamped
//   to a radius, normalised to -1..1. Release returns it to 0.
// - View stick: positional, RATE control. The stick appears where the
//   finger touches on the right side; the offset from the touch-down
//   point sets the look speed (further = faster). While held deflected
//   the aim keeps turning; release returns it to centre and the aim
//   stops. IOS_PollMouseDelta adds the rate-based delta once per frame,
//   so a still finger still turns (unlike the old drag-look, which was
//   delta-per-move only and stopped when the finger stopped).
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

// A button state: held while the finger is on the A button (ios_main.mm).
static int s_buttonAHeld = 0;
extern "C" void IOS_SetButtonA(int held) { s_buttonAHeld = held ? 1 : 0; }
extern "C" int IOS_ButtonAHeld(void) { return s_buttonAHeld; }

// Accumulated look deltas (pixels, sensitivity already applied).
static float s_lookDx = 0.0f, s_lookDy = 0.0f;

// Move stick state.
static int s_moveTouch = -1;
static float s_moveDownX = 0, s_moveDownY = 0;
static float s_moveX = 0, s_moveY = 0; // -1..1
// View stick state (right side, rate control).
static int s_viewTouch = -1;
static float s_viewDownX = 0, s_viewDownY = 0; // stick centre = touch-down point
static float s_viewX = 0, s_viewY = 0; // -1..1, up = +y
static int s_viewArrowSent = 0; // one UP/DOWN key per push (menu nav)

#define IOS_MOVE_RADIUS 120.0f
#define IOS_VIEW_RADIUS 60.0f // view stick deflection radius (px)
#define IOS_VIEW_RATE_PX 8.0f // look px per frame at full deflection (x sensitivity)
#define IOS_VIEW_ARROW_THRESH 0.5f // push past half to queue one UP/DOWN key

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
    } else if (s_viewTouch < 0) {
        // View stick appears where the finger touches (right side).
        s_viewTouch = touchId;
        s_viewDownX = x; s_viewDownY = y;
        s_viewX = 0; s_viewY = 0;
        s_viewArrowSent = 0;
    }
}

extern "C" void IOS_TouchMove(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        float len = sqrtf(dx * dx + dy * dy);
        if (len > IOS_MOVE_RADIUS) { dx *= IOS_MOVE_RADIUS / len; dy *= IOS_MOVE_RADIUS / len; }
        s_moveX = dx / IOS_MOVE_RADIUS;
        s_moveY = -dy / IOS_MOVE_RADIUS; // up = forward
    } else if (touchId == s_viewTouch) {
        // Rate control: offset from the stick centre sets the look speed.
        float dx = x - s_viewDownX, dy = y - s_viewDownY;
        float len = sqrtf(dx * dx + dy * dy);
        if (len > IOS_VIEW_RADIUS) { dx *= IOS_VIEW_RADIUS / len; dy *= IOS_VIEW_RADIUS / len; }
        s_viewX = dx / IOS_VIEW_RADIUS;
        s_viewY = -dy / IOS_VIEW_RADIUS; // up = +y
        // Menu nav: one UP/DOWN key per push past half deflection. The
        // key is queued once until the stick returns near centre, so a
        // held push does not spam the highlight. Arrow keys are unbound
        // in gameplay, so the extra press is harmless there.
        if (!s_viewArrowSent && s_viewY > IOS_VIEW_ARROW_THRESH) {
            IOS_QueueKey(0x9A); // K_UPARROW
            s_viewArrowSent = 1;
        } else if (!s_viewArrowSent && s_viewY < -IOS_VIEW_ARROW_THRESH) {
            IOS_QueueKey(0x9B); // K_DOWNARROW
            s_viewArrowSent = 1;
        } else if (s_viewY > -IOS_VIEW_ARROW_THRESH && s_viewY < IOS_VIEW_ARROW_THRESH) {
            s_viewArrowSent = 0;
        }
    }
}

extern "C" void IOS_TouchUp(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        // Tap = key press: down and up with almost no movement.
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_moveTouch = -1; s_moveX = 0; s_moveY = 0;
    }
    if (touchId == s_viewTouch) {
        float dx = x - s_viewDownX, dy = y - s_viewDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_viewTouch = -1; s_viewX = 0; s_viewY = 0; s_viewArrowSent = 0;
    }
}

extern "C" int IOS_PollMouseDelta(float *dx, float *dy) {
    if (!dx || !dy) return 0;
    // View stick, rate control: a held deflection keeps turning. Pushing
    // right turns right (+dx); pushing up looks up (-dy, screen y is down).
    if (s_viewTouch >= 0 && (s_viewX != 0.0f || s_viewY != 0.0f)) {
        s_lookDx += s_viewX * IOS_VIEW_RATE_PX * s_sensitivity;
        s_lookDy += -s_viewY * IOS_VIEW_RATE_PX * s_sensitivity;
    }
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
