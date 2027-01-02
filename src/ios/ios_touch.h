#pragma once
// ios_touch.h — touch controls for BO1 iOS (bazomba).
//
// Phone-like controls, not a GameCube/PC pad on screen:
//   left 45% of the screen  = virtual move stick. fix-11: a FIXED
//                             VISIBLE stick — a base circle drawn at a
//                             fixed position (bottom-left) with a knob
//                             that follows the finger inside the radius.
//                             Grab it by touching within the base +
//                             margin. A hide toggle (edit mode) makes it
//                             invisible again, falling back to the old
//                             positional behaviour (appears where the
//                             finger touches). Release returns it to 0.
//   right side              = drag-to-look (fix-11). No stick, no rate.
//                             The view follows the finger directly:
//                             the look delta is the finger's movement
//                             since the last touch event, times
//                             sensitivity. A still finger means a still
//                             view. Dragging up/down in a menu queues
//                             UP/DOWN arrow keys (one per 40 px) so the
//                             highlight moves; arrow keys are unbound in
//                             gameplay, so the extra press is harmless
//                             there.
//   FIRE button (bottom-right, UIKit view) = hold-to-fire. While held,
//                             the gun keeps firing; the finger holding FIRE
//                             does not block the other fingers — move stick
//                             and drag-look keep working at the same time
//                             (multi-touch). Release stops firing.
//   A button (fix-9, left of FIRE, UIKit view) = hold the gamepad A
//                             button while touched. This is the button
//                             the game itself shows for skipping
//                             ("Press/Hold A to skip") — NOT keyboard
//                             ESCAPE. During a Bink cinematic the press
//                             skips it; during a scripted in-level
//                             sequence the held button is what the
//                             game's hold-to-skip reads; in gameplay A
//                             is use/confirm. fix-11: a quick TAP on A
//                             also sends Enter (K_ENTER), which is what
//                             the Zombies game-over screen needs — it is
//                             an in-game state, not a UI menu, so gamepad
//                             A alone never reaches it. A hold still
//                             sends only gamepad A.
//   KNIFE button (fix-11)   = melee (gamepad R3, the button the game's
//                             own buttons_default.cfg binds to +melee).
//   USE button (fix-11)     = use / open doors (gamepad X, bound to
//                             +usereload in buttons_default.cfg).
//   RUN button (fix-11)     = sprint (gamepad L3, bound to
//                             +breath_sprint in buttons_default.cfg).
//                             It sits above the move stick: push the
//                             stick up until the move finger touches the
//                             Run button and it sprints; leave the button
//                             and it walks. Holding the Run button
//                             directly (second finger) also sprints.
//   tap anywhere (down+up, < 12 px) = Enter, to get past "Press Any Key"
//                             and to pick a menu item.
// Sensitivity 0.25-3.0x for the view drag, same range as the other ports.
// Move speed 0.5-2.0x scales the move-stick deflection.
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

// fix-14 (FIRE button does not aim while shooting): add a look delta
// from an action button's slide (hold FIRE and drag that finger to
// aim). Same accumulator and sensitivity as the view drag, gameplay
// only (no-op in a menu).
void IOS_LookDelta(float dx, float dy);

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

// fix-11: Knife (melee, gamepad R3), Use (open doors, gamepad X),
// Run (sprint, gamepad L3). Held while the finger is on the button
// (ios_main.mm), read by XInput (ios_xinput.cpp) which ORs the
// matching XInput bit into wButtons. IOS_SprintHeld is true while
// the Run button is held directly OR while the move-stick finger is
// inside the Run button's frame (the zone above the move stick).
void IOS_SetButtonKnife(int held);
int IOS_KnifeHeld(void);
void IOS_SetButtonUse(int held);
int IOS_UseHeld(void);
void IOS_Use354Advance(void); //354 one queued USE edge per frame
void IOS_SetButtonRun(int held);
int IOS_RunButtonHeld(void);
int IOS_SprintHeld(void);
// VIDFIX1 RUN latch: ios_main samples engagement at latch+300ms.
void IOS_SprintLatchInfo(unsigned *latchMs, int *latched, const char **source,
                         float *radius, float *centerX, float *centerY,
                         float *enterMoveY, float *moveY);

// AIM two-mode toggle (user order 2026-12-09): the AIM button is a
// MODE toggle, not hold-to-aim. Mode ON ("scope with fire"): the
// scope appears while FIRE is held. Mode OFF ("fire without scope"):
// the scope never auto-appears and FIRE just shoots. The mode lives
// in ios_touch.cpp (IOS_AimScopeWithFire / IOS_SetAimScopeWithFire),
// is persisted by ios_main.mm in NSUserDefaults
// (BO1AimScopeWithFire), and IOS_AimHeld (mode AND fire-held) drives
// the left trigger in XInput (ios_xinput.cpp).
int IOS_AimHeld(void);
int IOS_AimScopeWithFire(void);
void IOS_SetAimScopeWithFire(int on);
// Build Q (car mode): in a vehicle the AIM button is BRAKE (hold to
// brake/reverse). IOS_CarMode / IOS_SetCarMode track the car state;
// IOS_SetAimButtonHeld tracks the physical hold of the AIM/BRAKE button.
int IOS_CarMode(void);
void IOS_SetCarMode(int on);
void IOS_SetMotorMode(int on); /*motor263*/
void IOS_SetAimButtonHeld(int held);
int IOS_AimVisualState(void);

// fix-17 (new buttons): Change gun (weapon switch, gamepad Y) and
// Grenade (frag grenade, gamepad right shoulder). Tap buttons — held
// while the finger is on them, read by XInput like Knife/Use/Run.
void IOS_SetButtonChangeGun(int held);
int IOS_ChangeGunHeld(void);
int IOS_TactHeld(void);
void IOS_SetButtonGrenade(int held);
int IOS_GrenadeHeld(void);
/*EXTRA buttons bitmask XInput bits: CROUCH B, TACT LB, SLOT dpad*/
void IOS_SetExtraButton(unsigned short bit,int held);
unsigned short IOS_ExtraButtons(void);

// Queue one key press+release into the engine event queue (SE_KEY ->
// Com_EventLoop -> CL_KeyEvent). Used by tap-anywhere (Enter, 0xD, to get
// past "Press Any Key") and by the A button's tap (Enter, fix-11).
void IOS_QueueKey(int key);

// Touch settings, persisted in NSUserDefaults (BO1TouchLayoutV1).
float IOS_TouchSensitivity(void);   // 0.25 - 3.0, default 1.0
void IOS_SetTouchSensitivity(float v);
float IOS_MoveSpeed(void);          // 0.5 - 2.0, default 1.0
void IOS_SetMoveSpeed(float v);
int IOS_TouchEditMode(void);
void IOS_SetTouchEditMode(int on);

// Move stick geometry, owned by the UIKit layer (ios_main.mm) which
// draws the stick. The fixed centre is where the base circle sits;
// the Run button frame is the sprint zone above the stick.
void IOS_SetMoveStickCenter(float x, float y);
void IOS_GetMoveStickCenter(float *x, float *y);
// fix-16: the stick radius is no longer fixed at 70 — the user pinches
// the stick to resize it, and the touch layer must use the same radius
// as the drawn base or the deflection mapping is wrong (a bigger visual
// stick with a 70 px touch radius hits full deflection before the
// finger reaches the visual edge).
void IOS_SetMoveStickRadius(float radius);
float IOS_MoveStickRadius(void);
void IOS_SetMoveStickVisible(int visible);
int IOS_MoveStickVisible(void);
// Current move-stick deflection (-1..1 each axis) for the knob UI.
void IOS_MoveStick(float *x, float *y);
void IOS_SetRunButtonFrame(float x, float y, float w, float h);

#ifdef __cplusplus
}
#endif
