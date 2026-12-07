// ios_touch.cpp — touch state for BO1 iOS. See ios_touch.h.
//
// Design notes (fix-11):
// - Move stick: FIXED VISIBLE stick. A base circle is drawn at a fixed
//   position (bottom-left, set by ios_main.mm) and the knob follows the
//   finger inside the radius. Grab it by touching within the base +
//   margin. When the stick is hidden (edit-mode toggle) it falls back to
//   the old positional behaviour: it appears where the finger touches on
//   the left 45% and is invisible. Release returns it to 0.
// - View: DRAG-TO-LOOK (fix-11). No stick, no rate. The view follows the
//   finger directly: the look delta is the finger's movement since the
//   last touch event, times sensitivity. A still finger means a still
//   view. Dragging up/down in a menu queues UP/DOWN arrow keys (one per
//   40 px of vertical drag) so the highlight moves; arrow keys are
//   unbound in gameplay, so the extra press is harmless there.
// - Buttons are hit-tested by the UIKit view (ios_main.mm) and reported
//   here as held flags; the XInput layer reads them.
// - Run: sprint (L3) is held while the move-stick finger is inside the
//   Run button's frame (the button sits above the move stick), OR while
//   the Run button itself is held by another finger.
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
#define IOS_VIEW_MENU_ARROW_PX 40.0f // vertical drag per UP/DOWN arrow key (menus)

// One key press+release into the engine event queue.
extern "C" void IOS_QueueKey(int key) {
    Sys_QueEvent(0, SE_KEY, key, 1, 0, 0); // key down
    Sys_QueEvent(0, SE_KEY, key, 0, 0, 0); // key up
}

static float s_sensitivity = 1.0f; // look sensitivity, 0.25-3.0
static float s_moveSpeed = 1.0f;   // move-speed multiplier, 0.5-2.0
static int s_editMode = 0;
static int s_fireHeld = 0;

extern "C" void IOS_SetFire(int held) { s_fireHeld = held ? 1 : 0; }
extern "C" int IOS_FireHeld(void) { return s_fireHeld; }

// A button state: held while the finger is on the A button (ios_main.mm).
static int s_buttonAHeld = 0;
extern "C" void IOS_SetButtonA(int held) { s_buttonAHeld = held ? 1 : 0; }
extern "C" int IOS_ButtonAHeld(void) { return s_buttonAHeld; }

// fix-11: Knife (melee, R3), Use (open doors, X), Run (sprint, L3).
// Held while the finger is on the button (ios_main.mm). Read by XInput.
static int s_buttonKnifeHeld = 0;
static int s_buttonUseHeld = 0;
static int s_buttonRunHeld = 0; // Run button held directly (second finger)
extern "C" void IOS_SetButtonKnife(int held) { s_buttonKnifeHeld = held ? 1 : 0; }
extern "C" int IOS_KnifeHeld(void) { return s_buttonKnifeHeld; }
extern "C" void IOS_SetButtonUse(int held) { s_buttonUseHeld = held ? 1 : 0; }
extern "C" int IOS_UseHeld(void) { return s_buttonUseHeld; }
extern "C" void IOS_SetButtonRun(int held) { s_buttonRunHeld = held ? 1 : 0; }
extern "C" int IOS_RunButtonHeld(void) { return s_buttonRunHeld; }

// Accumulated look deltas (pixels, sensitivity already applied).
static float s_lookDx = 0.0f, s_lookDy = 0.0f;

// Move stick state. Fixed centre (set by ios_main.mm when it draws the
// stick); when hidden, positional (centre = touch-down point).
static int s_moveTouch = -1;
static float s_moveDownX = 0, s_moveDownY = 0; // touch-down point
static float s_moveCenterX = 110.0f, s_moveCenterY = 300.0f; // fixed centre
static int s_moveStickVisible = 1;
static float s_moveX = 0, s_moveY = 0; // -1..1
// Run zone: the Run button's frame (set by ios_main.mm). While the move
// finger is inside it, sprint is held. 1 = the move finger is in the zone.
static int s_runZoneActive = 0;
static float s_runX = 0, s_runY = 0, s_runW = 0, s_runH = 0;
extern "C" int IOS_SprintHeld(void) { return (s_buttonRunHeld || s_runZoneActive) ? 1 : 0; }

// View (drag-to-look) state. The view follows the finger: the delta
// since the last touch event is the look delta.
static int s_viewTouch = -1;
static float s_viewLastX = 0, s_viewLastY = 0; // last touch position
static float s_viewDragAccumY = 0; // vertical drag accumulator (menu nav)

#define IOS_MOVE_RADIUS 70.0f // fixed stick radius (px); deflection -1..1
#define IOS_MOVE_GRAB_MARGIN 30.0f // grab the fixed stick within radius+margin

extern "C" float IOS_TouchSensitivity(void) { return s_sensitivity; }
extern "C" void IOS_SetTouchSensitivity(float v) {
    if (v < 0.25f) v = 0.25f;
    if (v > 3.0f) v = 3.0f;
    s_sensitivity = v;
}
extern "C" float IOS_MoveSpeed(void) { return s_moveSpeed; }
extern "C" void IOS_SetMoveSpeed(float v) {
    if (v < 0.5f) v = 0.5f;
    if (v > 2.0f) v = 2.0f;
    s_moveSpeed = v;
}
extern "C" int IOS_TouchEditMode(void) { return s_editMode; }
extern "C" void IOS_SetTouchEditMode(int on) { s_editMode = on ? 1 : 0; }

extern "C" void IOS_SetMoveStickCenter(float x, float y) {
    s_moveCenterX = x;
    s_moveCenterY = y;
}
extern "C" void IOS_GetMoveStickCenter(float *x, float *y) {
    if (x) *x = s_moveCenterX;
    if (y) *y = s_moveCenterY;
}
extern "C" void IOS_SetMoveStickVisible(int visible) { s_moveStickVisible = visible ? 1 : 0; }
extern "C" int IOS_MoveStickVisible(void) { return s_moveStickVisible; }
extern "C" void IOS_SetRunButtonFrame(float x, float y, float w, float h) {
    s_runX = x; s_runY = y; s_runW = w; s_runH = h;
}

extern "C" void IOS_TouchDown(int touchId, float x, float y, float screenW, float /*screenH*/) {
    if (x < screenW * 0.45f && s_moveTouch < 0) {
        // Move stick. When visible, grab only within the fixed base +
        // margin; when hidden, grab anywhere on the left side
        // (positional, centre = touch-down point).
        if (s_moveStickVisible) {
            float dx = x - s_moveCenterX, dy = y - s_moveCenterY;
            if (dx * dx + dy * dy > (IOS_MOVE_RADIUS + IOS_MOVE_GRAB_MARGIN) *
                                     (IOS_MOVE_RADIUS + IOS_MOVE_GRAB_MARGIN))
                return; // touched the left side but missed the stick
        }
        s_moveTouch = touchId;
        s_moveDownX = x; s_moveDownY = y;
        s_moveX = 0; s_moveY = 0;
        s_runZoneActive = 0;
    } else if (s_viewTouch < 0) {
        // Drag-to-look: the view follows this finger. The last position
        // is the anchor; the delta since then is the look delta.
        s_viewTouch = touchId;
        s_viewLastX = x; s_viewLastY = y;
        s_viewDragAccumY = 0;
    }
}

extern "C" void IOS_TouchMove(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        // Deflection from the centre: fixed centre when visible,
        // touch-down point when hidden (positional).
        float cx = s_moveStickVisible ? s_moveCenterX : s_moveDownX;
        float cy = s_moveStickVisible ? s_moveCenterY : s_moveDownY;
        float dx = x - cx, dy = y - cy;
        float len = sqrtf(dx * dx + dy * dy);
        if (len > IOS_MOVE_RADIUS) { dx *= IOS_MOVE_RADIUS / len; dy *= IOS_MOVE_RADIUS / len; }
        s_moveX = dx / IOS_MOVE_RADIUS * s_moveSpeed;
        s_moveY = -dy / IOS_MOVE_RADIUS * s_moveSpeed; // up = forward
        if (s_moveX > 1.0f) s_moveX = 1.0f;
        if (s_moveX < -1.0f) s_moveX = -1.0f;
        if (s_moveY > 1.0f) s_moveY = 1.0f;
        if (s_moveY < -1.0f) s_moveY = -1.0f;
        // Run zone: the move finger inside the Run button's frame holds
        // sprint (L3). Leaving the frame releases it (walk again).
        s_runZoneActive = (s_runW > 0 && x >= s_runX && x <= s_runX + s_runW &&
                           y >= s_runY && y <= s_runY + s_runH) ? 1 : 0;
    } else if (touchId == s_viewTouch) {
        // Drag-to-look: the view follows the finger. The delta since
        // the last event is the look delta (times sensitivity).
        float dx = x - s_viewLastX, dy = y - s_viewLastY;
        s_lookDx += dx * s_sensitivity;
        s_lookDy += dy * s_sensitivity;
        s_viewLastX = x; s_viewLastY = y;
        // Menu nav: every 40 px of net vertical drag queues one
        // UP/DOWN arrow key, so dragging scrolls the highlight.
        // Arrow keys are unbound in gameplay, so this is harmless there.
        s_viewDragAccumY += dy;
        while (s_viewDragAccumY <= -IOS_VIEW_MENU_ARROW_PX) {
            IOS_QueueKey(0x9A); // K_UPARROW (dragged up)
            s_viewDragAccumY += IOS_VIEW_MENU_ARROW_PX;
        }
        while (s_viewDragAccumY >= IOS_VIEW_MENU_ARROW_PX) {
            IOS_QueueKey(0x9B); // K_DOWNARROW (dragged down)
            s_viewDragAccumY -= IOS_VIEW_MENU_ARROW_PX;
        }
    }
}

extern "C" void IOS_TouchUp(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        // Tap = key press: down and up with almost no movement.
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_moveTouch = -1; s_moveX = 0; s_moveY = 0; s_runZoneActive = 0;
    }
    if (touchId == s_viewTouch) {
        float dx = x - s_viewLastX, dy = y - s_viewLastY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) IOS_QueueKey(0xD);
        s_viewTouch = -1; s_viewDragAccumY = 0;
    }
}

extern "C" int IOS_PollMouseDelta(float *dx, float *dy) {
    if (!dx || !dy) return 0;
    // Drag-to-look: the accumulated finger deltas since the last poll.
    // A still finger means no delta, so the view stops when the finger
    // stops. (The old rate stick added a deflection-based delta every
    // frame, so a held stick kept turning.)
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
