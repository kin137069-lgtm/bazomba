#pragma once
// ios_touch.h — touch controls for BO1 iOS (bazomba).
//
// Phone-like controls, not a GameCube/PC pad on screen:
//   left 45% of the screen  = virtual move stick (positional, returns to
//                             centre on release)
//   drag anywhere else      = look. Drag is MOUSE-like, not analog-stick:
//                             each finger move adds a look delta for that
//                             frame only. When the finger stops, the aim
//                             stops. When the finger lifts, nothing keeps
//                             moving. (The Luigi's Mansion build got this
//                             wrong at first: drag mapped as a held stick
//                             deflection, so the aim kept moving while the
//                             finger was still. Here it is delta-per-move.)
//   right side buttons      = FIRE / AIM / jump / reload / knife / grenade /
//                             use / crouch / sprint, plus Start / Back.
//   layout editor           = gear button, drag to move, per-button size
//                             0.5-2.0x, saved in NSUserDefaults.
// Sensitivity 0.25-3.0x for drag-look, same range as the other ports.
//
// The UIKit layer (ios_main.mm) owns the UIView and feeds raw touch events
// into this file. The engine reads the result through two paths:
//   1. XInputGetState (gamepad path, src/ios/ios_xinput.cpp): move stick
//      + buttons, so the game's existing gamepad layer works unchanged.
//   2. IOS_PollMouseDelta (mouse path, src/ios/ios_input.cpp): accumulated
//      drag-look deltas, consumed once per frame by IN_MouseMove.

#ifdef __cplusplus
extern "C" {
#endif

// One touch event from the UIKit view. id is a per-finger token.
void IOS_TouchDown(int touchId, float x, float y, float screenW, float screenH);
void IOS_TouchMove(int touchId, float x, float y);
void IOS_TouchUp(int touchId, float x, float y);

// Drag-look deltas since the last poll (pixels, already sensitivity-scaled).
// Returns 1 when there was movement this frame, 0 when the finger is still
// or lifted — i.e. aim stops when the finger stops.
int IOS_PollMouseDelta(float *dx, float *dy);

// FIRE button: hold-to-fire. While held, the gun keeps firing; the
// finger holding FIRE does not block the other fingers — move stick and
// drag-look keep working at the same time (multi-touch). Release stops
// firing. Set by the FIRE button view (ios_main.mm), read by XInput.
void IOS_SetFire(int held);
int IOS_FireHeld(void);

// Queue one key press+release into the engine event queue (SE_KEY ->
// Com_EventLoop -> CL_KeyEvent). Used by tap-anywhere (Enter, 0xD, to get
// past "Press Any Key") and by the on-screen UP/DOWN menu buttons
// (K_UPARROW 0x9A / K_DOWNARROW 0x9B, src/ui/keycodes.h).
void IOS_QueueKey(int key);

// Touch settings, persisted in NSUserDefaults (BO1TouchLayoutV1).
float IOS_TouchSensitivity(void);   // 0.25 - 3.0, default 1.0
void IOS_SetTouchSensitivity(float v);
int IOS_TouchEditMode(void);
void IOS_SetTouchEditMode(int on);

#ifdef __cplusplus
}
#endif
