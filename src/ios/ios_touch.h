#pragma once
// ios_touch.h — touch controls for BO1 iOS (bazomba).
//
// Phone-like controls, not a GameCube/PC pad on screen:
//   left 45% of the screen  = virtual move stick (positional, returns to
//                             centre on release)
//   right side              = view stick (positional, rate control). Push
//                             and hold to keep turning — the further you
//                             push, the faster you look. Release returns it
//                             to centre and the aim stops. (This replaced
//                             the old drag-anywhere look: drag was
//                             delta-per-move only, so the aim stopped when
//                             the finger stopped. A stick is rate control,
//                             so a held deflection keeps turning.)
//   FIRE button (bottom-right, UIKit view) = hold-to-fire. While held,
//                             the gun keeps firing; the finger holding FIRE
//                             does not block the other fingers — move stick
//                             and view stick keep working at the same time
//                             (multi-touch). Release stops firing.
//   A button (fix-9, left of FIRE, UIKit view) = hold the gamepad A
//                             button while touched. This is the button
//                             the game itself shows for skipping
//                             ("Press/Hold A to skip") — NOT keyboard
//                             ESCAPE. During a Bink cinematic the press
//                             skips it; during a scripted in-level
//                             sequence the held button is what the
//                             game's hold-to-skip reads; in gameplay A
//                             is use/confirm.
//   tap anywhere (down+up, < 12 px) = Enter, to get past "Press Any Key"
//                             and to pick a menu item.
//   view stick pushed up/down past half = one UP/DOWN arrow key, so the
//                             stick also moves the highlight in menus
//                             (arrow keys are unbound in gameplay, so the
//                             extra key press is harmless there).
// Sensitivity 0.25-3.0x for the view stick, same range as the other ports.
//
// The UIKit layer (ios_main.mm) owns the UIView and feeds raw touch events
// into this file. The engine reads the result through two paths:
//   1. XInputGetState (gamepad path, src/ios/ios_xinput.cpp): move stick
//      + buttons, so the game's existing gamepad layer works unchanged.
//   2. IOS_PollMouseDelta (mouse path, src/ios/ios_input.cpp): accumulated
//      view-stick look deltas, consumed once per frame by IN_MouseMove.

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

// A button: hold-to-skip. While held, the gamepad A button is held
// (XINPUT_GAMEPAD_A, ios_xinput.cpp), released the moment the finger
// lifts. This is the button the game itself shows for skipping
// ("Press/Hold A to skip") — the gamepad A, NOT keyboard ESCAPE.
// During a Bink cinematic (CA_CINEMATIC/CA_LOGO) the press calls
// CL_StopLogoOrCinematic (cl_gamepad.cpp: K_BUTTON_A); during a
// scripted in-level sequence the held button is what the game's
// hold-to-skip reads; in gameplay A is use/confirm. Set by the A
// button view (ios_main.mm), read by XInput.
void IOS_SetButtonA(int held);
int IOS_ButtonAHeld(void);

// Queue one key press+release into the engine event queue (SE_KEY ->
// Com_EventLoop -> CL_KeyEvent). Used by tap-anywhere (Enter, 0xD, to get
// past "Press Any Key") and by the view stick's up/down push (K_UPARROW
// 0x9A / K_DOWNARROW 0x9B, src/ui/keycodes.h) so the stick also moves the
// highlight in menus.
void IOS_QueueKey(int key);

// Touch settings, persisted in NSUserDefaults (BO1TouchLayoutV1).
float IOS_TouchSensitivity(void);   // 0.25 - 3.0, default 1.0
void IOS_SetTouchSensitivity(float v);
int IOS_TouchEditMode(void);
void IOS_SetTouchEditMode(int on);

#ifdef __cplusplus
}
#endif
