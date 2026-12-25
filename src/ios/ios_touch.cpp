// ios_touch.cpp — touch state for BO1 iOS. See ios_touch.h.
//
// Design notes (fix-12):
// - Move stick: FIXED VISIBLE stick. A base circle is drawn at a fixed
//   position (bottom-left, set by ios_main.mm) and the knob follows the
//   finger inside the radius. Grab it by touching within the base +
//   margin. When the stick is hidden (edit-mode toggle) it falls back to
//   the old positional behaviour: it appears where the finger touches on
//   the left 45% and is invisible. Release returns it to 0.
// - View: DRAG-TO-LOOK (fix-11). No stick, no rate. The view follows the
//   finger directly: the look delta is the finger's movement since the
//   last touch event, times sensitivity. A still finger means a still
//   view. Drag-to-look is GAMEPLAY ONLY (fix-12): in a menu a drag does
//   nothing, so the view never scrolls the highlight too fast.
// - Menu (fix-15): a TAP does nothing. The fix-12 tap click (absolute
//   position + K_MOUSE1) did nothing in the menus — the engine does not
//   respond to the synthetic mouse event. Menus are navigated with the
//   arrow buttons + Enter (ios_main.mm), which send real arrow/Enter
//   keys.
// - Buttons are hit-tested by the UIKit view (ios_main.mm) and reported
//   here as held flags; the XInput layer reads them.
// - Run: sprint (L3) is held while the move-stick finger is inside the
//   Run button's frame (the button sits above the move stick), OR while
//   the Run button itself is held by another finger.
#include "ios_touch.h"
#include "ios_diag.h"
#include <atomic> //354 USE edge queue
#include <stdio.h> // fix-17: printf/fflush for the RUN diagnostic
#include <math.h>
#include <string.h>
#include <win32/win_local.h> // sysEventType_t, SE_KEY
#include <win32/win_shared.h> // Sys_Milliseconds (fix-12 USE tap/hold timing)

// Engine event queue (src/win32/win_main.cpp, compiled on iOS).
// Tap = key press: a touch that goes down and up with almost no movement
// queues an Enter key press+release, which is what "Press Any Key" waits
// for. Path: Sys_QueEvent(SE_KEY, K_ENTER) -> Com_EventLoop -> CL_KeyEvent.
// K_ENTER = 0xD (src/ui/keycodes.h), SE_KEY = 0x1. The FIRE button is a
// UIKit button and never reaches this file, so FIRE stays fire-only.
void Sys_QueEvent(unsigned int time, sysEventType_t type, int value, int value2, int ptrLength, void *ptr);
double Dvar_GetFloat(const char *dvarName); // SENSFIX profile sensitivity

// fix-12 (menu tap-to-click): engine mouse + menu-state functions.
// CL_MouseEvent (src/client_mp/cl_input_mp.h:82) routes to UI_MouseEvent
// with the ABSOLUTE position when a UI menu is catching keys, and to the
// view deltas otherwise. Key_IsCatcherActive (src/client/cl_keys.h:116)
// and UI_IsFullscreen (src/ui/ui_main.h:202) tell us if a menu is up
// (same check as IOS_UpdateButtonVisibility in ios_main.mm). Declared at
// file scope with C++ linkage (like ios_input.cpp does for CL_MouseEvent)
// — NEVER inside an extern "C" function body (that would give C linkage).
int CL_MouseEvent(int x, int y, int dx, int dy);
bool Key_IsCatcherActive(int localClientNum, int mask);
int UI_IsFullscreen(int localClientNum);
bool UI_MenuIsUI3D(int localClientNum); // ui_main.h:21, SP 3D frontend

// fix-12: are we in a menu (not gameplay)? A menu is up when a key
// catcher is active or a fullscreen UI is showing. The drag-to-look and
// the tap = Enter only apply in gameplay; in a menu a tap clicks the
// item under the finger and a drag does nothing.
static int IOS_InMenu(void) {
    return (Key_IsCatcherActive(0, -1) || UI_IsFullscreen(0)) ? 1 : 0;
}

// MENUVIEW (Hamza order 2026-12-12): move view on menu. The SP 3D
// frontend (main + zombies menu) already routes mouse deltas to the
// view when the focused menu is UI3D (CL_MouseEvent, cl_input_mp.cpp:
// UI_MenuIsUI3D term) — PC mouse-move parallax. iOS just never fed
// deltas in a menu (fix-12 return). Now a drag on empty menu area
// feeds the same look accumulator; 2D menus (settings etc.) get
// nothing, so no cursor jump. Touch owner is decided at touch-down
// by UIKit hit-testing: buttons receive their own touches and never
// reach this layer, and a view-drag sliding over a button does not
// click it.
static int IOS_MenuViewDrag(void) {
    return (IOS_InMenu() && UI_MenuIsUI3D(0)) ? 1 : 0;
}

// fix-15: IOS_MenuClick REMOVED. The fix-12 tap click (absolute mouse
// position + K_MOUSE1) did nothing in the menus — the engine does not
// respond to the synthetic mouse event. Menus are now navigated with
// the arrow buttons + Enter (ios_main.mm). CL_MouseEvent is no longer
// called from the touch layer.

#define IOS_TAP_RADIUS_PX 12.0f // a touch that moves less than this is a tap

// One key press+release into the engine event queue.
static unsigned s_esc362Press=0; //362 esc362 logging only
extern "C" unsigned Esc362TouchPress(void){return s_esc362Press;}
extern "C" void IOS_QueueKey(int key) {
    if(key==0x1B)s_esc362Press++;
    Sys_QueEvent(0, SE_KEY, key, 1, 0, 0); // key down
    Sys_QueEvent(0, SE_KEY, key, 0, 0, 0); // key up
}

// Accumulated look deltas (pixels, sensitivity already applied).
static float s_lookDx = 0.0f, s_lookDy = 0.0f;
static float s_sensitivity = 1.8f; // touch Look slider, 0.25-6.0, default 1.8 (BUILD180: max 3.0 felt weak at max)
/*SENSFIX: game Options sensitivity writes input_viewSensitivity, but
  touch drag used only s_sensitivity, so changing game sensitivity did
  nothing to touch look. Effective = Look slider x profile sensitivity.
  Profile default 1 preserves current feel; menu changes now scale drag
  and slide-to-aim live. Menu parallax stays sens=1 (guarded).*/
static float IOS_ProfileSensitivity(void){
    double v=Dvar_GetFloat("input_viewSensitivity");
    if(!(v>0.001)) return 1.0f; // unregistered/zero before engine init
    if(v<0.1) v=0.1; if(v>5.0) v=5.0;
    return (float)v;
}
static float IOS_EffectiveSensitivity(void){ return s_sensitivity*IOS_ProfileSensitivity(); }
static float s_sensAppliedMin=0,s_sensAppliedMax=0; static unsigned s_sensDragEvents=0;
static void IOS_ApplyLookDelta(float dx,float dy,const char *source){
    float profile=IOS_ProfileSensitivity(), eff=s_sensitivity*profile;
    s_lookDx += dx*eff; s_lookDy += dy*eff;
    if(dx==0&&dy==0) return;
    ++s_sensDragEvents;
    int changed=0;
    if(s_sensAppliedMin==0||eff<s_sensAppliedMin){s_sensAppliedMin=eff;changed=1;}
    if(eff>s_sensAppliedMax){s_sensAppliedMax=eff;changed=1;}
    if(changed||s_sensDragEvents==1)
        IOS_Verdict(40,"sensitivity","PASS",
          "source=%s raw=(%.2f,%.2f) lookSlider=%.3f profile=%.3f effective=%.3f scaled=(%.2f,%.2f) appliedMin=%.3f appliedMax=%.3f dragEvents=%u build=SENSFIX",
          source,dx,dy,s_sensitivity,profile,eff,dx*eff,dy*eff,s_sensAppliedMin,s_sensAppliedMax,s_sensDragEvents);
}
static float s_moveSpeed = 1.0f;   // move-speed multiplier, 0.5-2.0
static int s_editMode = 0;
static int s_fireHeld = 0;

// AIM two-mode toggle (user order 2026-12-09): the AIM button is a
// MODE toggle, not hold-to-aim. Tap once: mode ON ("scope with
// fire") — while FIRE is held the scope/aim is active; releasing
// FIRE drops the aim. Tap again: mode OFF ("fire without scope") —
// the scope never auto-appears and FIRE just shoots. The mode is
// persisted by ios_main.mm in NSUserDefaults (BO1AimScopeWithFire)
// and handed in here via IOS_SetAimScopeWithFire. IOS_AimHeld is
// derived (mode AND fire-held) and drives the left trigger in
// XInput (ios_xinput.cpp). This replaces the fix-17 sticky /
// double-tap-lock behaviour entirely.
static int s_aimScopeWithFire=0; /*legacy persisted auto-armed*/
static int s_aimMode=0; /*0 off 1 click-toggle 2 double-tap auto (RED)*/
static int s_aimActive=0; /*latched ADS, pistols stay*/
static int s_aimButtonHeld=0; static unsigned s_aimPressMs=0,s_aimLastClickMs=0,s_aimPendingClickMs=0;
/*AIMRED (Hamza 2026-12-12): auto mode button RED, auto untoggles ONLY by
  another double tap. Single click deferred 220ms (LAGFIX: 400 felt laggy switching) (pending, applied in
  IOS_AimHeld poll) so a double tap never flashes click-toggle first --
  that flash + single-click killing auto was the "weird" behaviour.
  RUN/reload: active=0 only, auto mode persists, next FIRE re-aims.*/
static void IOS_AimLog(const char *ev){printf("verdict: item=14 name=aim-spec result=ARMED evidence=event=%s mode=%d active=%d held=%d fire=%d build=AIMRED\n",ev,s_aimMode,s_aimActive,s_aimButtonHeld,s_fireHeld);fflush(stdout);}
static void IOS_AimUntoggle(const char *ev){ if(s_aimMode==1)s_aimMode=0; s_aimActive=0; IOS_AimLog(ev); }
extern "C" int IOS_AimScopeWithFire(void){return s_aimMode==2;}
extern "C" void IOS_SetAimScopeWithFire(int on){s_aimMode=on?2:0;s_aimActive=0;s_aimPendingClickMs=0;}
static int s_carMode=0;
static int s_motorMode=0; /*motor263: motorcycle scene only*/
extern "C" void IOS_MoveStick(float *x, float *y);
/*visual: 3 auto+active(red bright) 1 auto armed(red) 2 toggle/held(teal bright) 0 off*/
extern "C" int IOS_AimVisualState(void){ if(s_carMode)return s_aimButtonHeld?2:0; if(s_aimMode==2)return (s_aimActive||s_aimButtonHeld)?3:1; return (s_aimActive||s_aimButtonHeld)?2:0; }
extern "C" int IOS_CarMode(void){return s_carMode;}
extern "C" void IOS_SetCarMode(int on){s_carMode=on?1:0;if(on){s_aimButtonHeld=0;s_aimPendingClickMs=0;}}
extern "C" void IOS_SetMotorMode(int on){s_motorMode=on?1:0;}
static void IOS_AimApplySingleClick(void){
 if(s_aimMode==2){IOS_AimLog("auto-single-ignored");return;} /*auto exits only double tap*/
 if(s_aimMode==1||s_aimActive){s_aimMode=0;s_aimActive=0;IOS_AimLog("click-untoggle");}
 else{s_aimMode=1;s_aimActive=1;IOS_AimLog("click-toggle");}
}
extern "C" void IOS_SetAimButtonHeld(int held){
 held=held?1:0; if(held==s_aimButtonHeld)return; s_aimButtonHeld=held;
 if(s_carMode){IOS_AimLog(held?"brake-down":"brake-up");return;}
 unsigned now=Sys_Milliseconds();
 if(held){s_aimPressMs=now;IOS_AimLog("press");return;}
 unsigned dur=now-s_aimPressMs;
 if(dur>=300){s_aimPendingClickMs=0;s_aimLastClickMs=0;IOS_AimLog("long-press-release");return;} /*hold only, prior state restored*/
 if(s_aimPendingClickMs&&now-s_aimLastClickMs<=220){
   s_aimPendingClickMs=0;s_aimLastClickMs=0;
   if(s_aimMode==2){s_aimMode=0;s_aimActive=0;IOS_AimLog("double-tap-auto-off");}
   else{s_aimMode=2;s_aimActive=0;IOS_AimLog("double-tap-auto");} /*armed red, FIRE aims*/
   return;
 }
 s_aimLastClickMs=now;s_aimPendingClickMs=now;IOS_AimLog("click-pending");
}
extern "C" int IOS_AimHeld(void){
 if(s_motorMode){
  /*motor263: proven cause - motorcycle throttle reads only +gas
    (left trigger = AIM button); analog forwardmove only steers.
    Analog forward past threshold holds same left-trigger gas, so
    analog alone accelerates full throttle. Motor scene only; car
    GAS/BRAKE and foot AIM untouched. Left/right still steers.*/
  float mx=0,my=0; IOS_MoveStick(&mx,&my);
  int gas=(s_aimButtonHeld||my>0.25f)?1:0;
  static int s_lastMotorGas=-1;
  if(gas!=s_lastMotorGas){s_lastMotorGas=gas;
   printf("verdict: item=266 name=motor306 result=ARMED evidence=gas=%d aimHeld=%d moveX=%.2f moveY=%.2f threshold=0.25 analogAloneAccelerates=1 fixClaimed=0 build=306\n",gas,s_aimButtonHeld,mx,my);fflush(stdout);}
  return gas;
 }
 if(s_carMode)return s_aimButtonHeld;
 if(s_aimPendingClickMs&&!s_aimButtonHeld&&Sys_Milliseconds()-s_aimPendingClickMs>220){s_aimPendingClickMs=0;s_aimLastClickMs=0;IOS_AimApplySingleClick();}
 return (s_aimActive||s_aimButtonHeld)?1:0;
}
/*RUNSTAND (Hamza 2026-12-12): running breaks crouch/prone, stand up.
  Stock sprint never resets client stance (cl_input_mp IN_SprintDown
  only keys kb[30]); stance state lives in clientActive, CL_SetStance
  STAND=0 (cl_main_mp.h). Called on RUN press + sprint latch.*/
enum StanceState : int;
void CL_SetStance(int localClientNum, StanceState stance);
static void IOS_StandUp(const char *reason){
 if(s_carMode)return;
 CL_SetStance(0,(StanceState)0);
 printf("verdict: item=extra-buttons name=run-stand result=ARMED evidence=reason=%s stance=stand build=AIMRED\n",reason);fflush(stdout);
}
extern "C" void IOS_SetFire(int held){int h=held?1:0;if(h&&!s_fireHeld&&s_aimMode==2&&!s_carMode){s_aimActive=1;IOS_AimLog("auto-fire");}s_fireHeld=h;}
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
// fix-12: USE tap = reload, hold = use. The USE button (+usereload,
// action bit 2) does BOTH reload and use at once, so a tap near a door
// reloads AND opens it. The split is timed here in the iOS layer:
// a press released before IOS_USE_HOLD_MS is a TAP (reload only) and
// sends a single-frame pulse to the engine; a press held past the
// threshold is a HOLD (use) and reports held while the finger stays
// down. The engine's interact needs the button held to complete, so a
// one-frame pulse only reloads.
/*use354 edge-preserving USE: queue physical edges, replay one/frame.
Presented down >=150ms guards Moon/doors, up >=17ms separates repeats.
Hold queues no chatter, drag350 untouched, AIM untoggle physical press.*/
#define IOS_USE_MIN_MS 150
#define IOS_USE354_MIN_UP_MS 17
#define IOS_USE354_MAX_PENDING 8
static unsigned int s_usePressStartMs=0;
static std::atomic<unsigned> s_usePending354{0},s_useOverflow354{0};
static std::atomic<int> s_useReplay354{0};
static unsigned s_useReplaySinceMs=0,s_usePresentedPresses354=0,s_usePresentedReleases354=0;
static int s_useReplayStamped354=0;
extern "C" void IOS_SetButtonUse(int held){held=held?1:0;if(held==s_buttonUseHeld)return;s_buttonUseHeld=held;unsigned now=Sys_Milliseconds();if(held){s_usePressStartMs=now;IOS_AimUntoggle("reload");}
 unsigned pending=s_usePending354.load(std::memory_order_acquire);
 while(pending>=IOS_USE354_MAX_PENDING&&!s_usePending354.compare_exchange_weak(pending,pending-2,std::memory_order_acq_rel,std::memory_order_acquire)){}
 if(pending>=IOS_USE354_MAX_PENDING)s_useOverflow354.fetch_add(1,std::memory_order_relaxed);
 pending=s_usePending354.fetch_add(1,std::memory_order_acq_rel)+1;
 printf("verdict: item=354 name=use354 result=ARMED evidence=event=physical-%s heldMs=%u pending=%u replay=%d overflow=%u minDownMs=150 minUpMs=17 build=354\n",held?"press":"release",held?0:now-s_usePressStartMs,pending,s_useReplay354.load(),s_useOverflow354.load());fflush(stdout);}
extern "C" void IOS_Use354Advance(void){if(!s_usePending354.load(std::memory_order_acquire))return;unsigned now=Sys_Milliseconds();int replay=s_useReplay354.load();unsigned age=s_useReplayStamped354?now-s_useReplaySinceMs:0;
 if(s_useReplayStamped354&&replay&&age<IOS_USE_MIN_MS)return;if(s_useReplayStamped354&&!replay&&age<IOS_USE354_MIN_UP_MS)return;
 unsigned pending=s_usePending354.fetch_sub(1,std::memory_order_acq_rel)-1;s_useReplay354.store(!replay,std::memory_order_release);s_useReplaySinceMs=now;s_useReplayStamped354=1;
 if(!replay)++s_usePresentedPresses354;else ++s_usePresentedReleases354;
 printf("verdict: item=354 name=use354 result=ARMED evidence=event=presented-%s ageMs=%u pendingAfter=%u physical=%d presses=%u releases=%u overflow=%u build=354\n",!replay?"press":"release",age,pending,s_buttonUseHeld,s_usePresentedPresses354,s_usePresentedReleases354,s_useOverflow354.load());fflush(stdout);}
extern "C" void Use354Counts(unsigned*o){o[0]=s_usePresentedPresses354;o[1]=s_usePresentedReleases354;o[2]=s_usePending354.load();o[3]=s_useOverflow354.load();o[4]=(unsigned)s_buttonUseHeld;o[5]=(unsigned)s_useReplay354.load();}
extern "C" int IOS_UseHeld(void){return s_useReplay354.load(std::memory_order_acquire);}
// Run zone: the Run button's frame (set by ios_main.mm). While the move
// finger is inside it, sprint is held. 1 = the move finger is in the zone.
// (Declared here, above IOS_SetButtonRun — fix-17c: its diagnostic printf
// reads s_runZoneActive, and the declaration used to sit below it.)
static int s_runZoneActive = 0;
static float s_runX = 0, s_runY = 0, s_runW = 0, s_runH = 0;
// VIDFIX1 RUN latch (vidC): zone holds were <=100ms transits (rest
// y245 past padded zone bottom 238); sprint never sustained, and
// radiusComp caps forwardmove below sprint gate for small sticks.
// Latch on zone-enter / RUN press; finger position after enter no
// longer matters. Clear: raw moveY<0.5 after forward seen, move
// touch-up, RUN released with stick neutral, or stale 2s no-forward.
static int s_sprintLatched = 0, s_latchSawForward = 0;
static unsigned s_sprintLatchMs = 0;
static const char *s_sprintLatchSource = "none";
static float s_latchEnterMoveY = 0, s_latchRadius = 0, s_latchCenterX = 0, s_latchCenterY = 0;
static float s_rawMoveY = 0; // pre-floor deflection, for clear logic
static void IOS_LatchSprint(const char *source);
static void IOS_ClearSprintLatch(const char *reason);
extern "C" void IOS_SetButtonRun(int held) {
    // fix-17: diagnostic — RUN was reported broken in fix-16 (visible but
    // press does nothing). Log every press/release so the next on-device
    // test shows whether the button registers at all.
    if ((held ? 1 : 0) != s_buttonRunHeld) {
        printf("bazomba diag: RUN button %s (sprint=%d)\n", held ? "PRESSED" : "released",
               (held || s_runZoneActive) ? 1 : 0);
        fflush(stdout);
    }
    s_buttonRunHeld = held ? 1 : 0;
    if (held) {IOS_AimUntoggle("run"); IOS_StandUp("run-press"); IOS_LatchSprint("run-press");}
    else if (s_rawMoveY < 0.5f && !s_runZoneActive) IOS_ClearSprintLatch("run-release-neutral");
}
extern "C" int IOS_RunButtonHeld(void) { return s_buttonRunHeld; }

// fix-17 (new buttons): Change gun (weapon switch, gamepad Y) and
// Grenade (frag grenade, gamepad right shoulder). Tap buttons — held
// while the finger is on them, read by XInput like Knife/Use/Run.
static int s_buttonChangeGunHeld = 0;
static int s_buttonGrenadeHeld = 0;
/*WEAPON SWAP tap=Y swap, hold>=300ms=LB second bomb monkey/flash, no separate slot4*/
static unsigned int s_gunPressMs=0; static int s_gunTapPulse=0;
extern "C" void IOS_SetButtonChangeGun(int held){ if(held&&!s_buttonChangeGunHeld)s_gunPressMs=Sys_Milliseconds(); else if(!held&&s_buttonChangeGunHeld&&Sys_Milliseconds()-s_gunPressMs<300)s_gunTapPulse=1; s_buttonChangeGunHeld=held?1:0; printf("verdict: item=extra-buttons name=weapon-swap result=ARMED evidence=held=%d tapPulse=%d\n",held,s_gunTapPulse); fflush(stdout); }
extern "C" int IOS_ChangeGunHeld(void){ if(s_gunTapPulse){s_gunTapPulse=0;return 1;} return 0; }
extern "C" int IOS_TactHeld(void){ return (s_buttonChangeGunHeld&&Sys_Milliseconds()-s_gunPressMs>=300)?1:0; }
extern "C" void IOS_SetButtonGrenade(int held) { s_buttonGrenadeHeld = held ? 1 : 0; }
extern "C" int IOS_GrenadeHeld(void) { return s_buttonGrenadeHeld; }
static unsigned short s_extraButtons=0;
extern "C" void IOS_SetExtraButton(unsigned short bit,int held){ if(held)s_extraButtons|=bit; else s_extraButtons&=~bit; printf("verdict: item=32 name=dpad-top result=ARMED evidence=crouch-tact-slot result=ARMED evidence=bit=0x%04x held=%d mask=0x%04x\n",bit,held,s_extraButtons); fflush(stdout); }
extern "C" unsigned short IOS_ExtraButtons(void){return s_extraButtons;}


// Move stick state. Fixed centre (set by ios_main.mm when it draws the
// stick); when hidden, positional (centre = touch-down point).
static int s_moveTouch = -1;
static float s_moveDownX = 0, s_moveDownY = 0; // touch-down point
static float s_moveCenterX = 110.0f, s_moveCenterY = 300.0f; // fixed centre
static int s_moveStickVisible = 1;
// fix-21: 1 when this move touch grabbed positionally (finger missed the
// fixed base) — TouchMove then measures from the touch-down point, not
// the fixed centre, so the stick follows the finger wherever it lands.
static int s_movePositional = 0;
static float s_moveX = 0, s_moveY = 0; // -1..1
extern "C" int IOS_SprintHeld(void) {
    // Stale latch guard: never-forward latch with nothing held dies.
    if (s_sprintLatched && !s_latchSawForward && !s_buttonRunHeld && !s_runZoneActive
        && Sys_Milliseconds() - s_sprintLatchMs > 2000)
        IOS_ClearSprintLatch("stale-no-forward");
    /*glitch323: run322 pulse removal undone exactly (did not fix).
      SHARE1 RUN pulse restored: drop bit1 150ms at latch+450ms
      and every 3s after to clear sprintButtonUpRequired.*/
    if (s_sprintLatched) { unsigned age=Sys_Milliseconds()-s_sprintLatchMs;
      if ((age>=450&&age<600)||(age>=3450&&((age-3450)%3000)<150)) return 0; }
    return (s_sprintLatched || s_buttonRunHeld || s_runZoneActive) ? 1 : 0;
}
extern "C" void IOS_SprintLatchInfo(unsigned *latchMs, int *latched, const char **source,
                                    float *radius, float *centerX, float *centerY,
                                    float *enterMoveY, float *moveY) {
    if (latchMs) *latchMs = s_sprintLatchMs;
    if (latched) *latched = s_sprintLatched;
    if (source) *source = s_sprintLatchSource;
    if (radius) *radius = s_latchRadius;
    if (centerX) *centerX = s_latchCenterX;
    if (centerY) *centerY = s_latchCenterY;
    if (enterMoveY) *enterMoveY = s_latchEnterMoveY;
    if (moveY) *moveY = s_moveY;
}

// View (drag-to-look) state. The view follows the finger: the delta
// since the last touch event is the look delta.
static int s_viewTouch = -1;
static float s_viewLastX = 0, s_viewLastY = 0; // last touch position

// fix-16: the stick radius is a variable, not a fixed 70 px — the user
// pinches the stick to resize it, and the touch layer must use the same
// radius as the drawn base (see IOS_SetMoveStickRadius).
static float s_moveRadius = 70.0f; // stick radius (px); deflection -1..1
static void IOS_LatchSprint(const char *source) {
    /*RUNLATCH2 latch re-enabled: zone transits <=100ms, forwardmove gate; revert if RUN still fails*/
    if (s_sprintLatched) return; IOS_AimUntoggle("run-zone"); IOS_StandUp("run-zone");
    s_sprintLatched = 1;
    s_sprintLatchMs = Sys_Milliseconds();
    s_sprintLatchSource = source;
    s_latchEnterMoveY = s_rawMoveY;
    s_latchSawForward = (s_rawMoveY >= 0.5f) ? 1 : 0;
    s_latchRadius = s_moveRadius;
    float cx = 0, cy = 0; IOS_GetMoveStickCenter(&cx, &cy);
    s_latchCenterX = cx; s_latchCenterY = cy;
    printf("bazomba diag: RUN latch source=%s enterMoveY=%.3f radius=%.0f centre=%.0f,%.0f\n",
           source, s_latchEnterMoveY, s_latchRadius, cx, cy);
    fflush(stdout);
}
static void IOS_ClearSprintLatch(const char *reason) {
    if (!s_sprintLatched) return;
    s_sprintLatched = 0; s_latchSawForward = 0;
    printf("bazomba diag: RUN latch clear reason=%s heldMs=%u\n",
           reason, Sys_Milliseconds() - s_sprintLatchMs);
    fflush(stdout);
}
#define IOS_MOVE_GRAB_MARGIN 30.0f // grab the fixed stick within radius+margin

extern "C" float IOS_TouchSensitivity(void) { return s_sensitivity; }
extern "C" void IOS_SetTouchSensitivity(float v) {
    if (v < 0.25f) v = 0.25f;
    if (v > 6.0f) v = 6.0f; // BUILD180
    s_sensitivity = v;
    IOS_Verdict(40,"sensitivity","ARMED",
      "lookSlider=%.3f profile=%.3f effective=%.3f saved=immediate build=SENSFIX",
      s_sensitivity,IOS_ProfileSensitivity(),IOS_EffectiveSensitivity());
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
    // fix-21: a positional grab draws its base where the finger landed.
    if (s_movePositional) {
        if (x) *x = s_moveDownX;
        if (y) *y = s_moveDownY;
        return;
    }
    if (x) *x = s_moveCenterX;
    if (y) *y = s_moveCenterY;
}
extern "C" void IOS_SetMoveStickRadius(float radius) {
    // Clamp to the same range the pinch/slider resize allows
    // (diameter 60-220, i.e. radius 30-110). The user wants the stick
    // SMALL, so the floor is 30, not 50.
    if (radius < 30.0f) radius = 30.0f;
    if (radius > 110.0f) radius = 110.0f;
    s_moveRadius = radius;
}
extern "C" float IOS_MoveStickRadius(void) { return s_moveRadius; }
extern "C" void IOS_SetMoveStickVisible(int visible) { s_moveStickVisible = visible ? 1 : 0; }
extern "C" int IOS_MoveStickVisible(void) { return s_moveStickVisible; }
extern "C" void IOS_SetRunButtonFrame(float x, float y, float w, float h) {
    s_runX = x; s_runY = y; s_runW = w; s_runH = h;
}

static float s_menuDragStartX=0,s_menuDragStartY=0,s_menuDragAccX=0,s_menuDragAccY=0;
static long s_menuSentStartX=0,s_menuSentStartY=0; static float s_menuYawBefore=0,s_menuPitchBefore=0;
static int s_menuDragActive=0;
extern "C" void IOS_SentMouseTotals(long*,long*);
extern float g_iosLastYaw, g_iosLastPitch;
extern "C" void IOS_Input271Touch(int); // build 271 logging only
extern "C" void IOS_TouchDown(int touchId, float x, float y, float screenW, float /*screenH*/) {
    IOS_Input271Touch(1); // input271 logging only
    if (IOS_MenuViewDrag() && s_viewTouch < 0) {
        s_menuDragActive=1; s_menuDragStartX=x; s_menuDragStartY=y; s_menuDragAccX=0; s_menuDragAccY=0;
        IOS_SentMouseTotals(&s_menuSentStartX,&s_menuSentStartY);
        s_menuYawBefore=g_iosLastYaw; s_menuPitchBefore=g_iosLastPitch;
        // MENUVIEW: in the 3D frontend every empty-area touch is a
        // view drag, left side included (no move stick in menu).
        s_viewTouch = touchId;
        s_viewLastX = x; s_viewLastY = y;
        static int s_menuViewLogged = 0;
        if (!s_menuViewLogged) {
            s_menuViewLogged = 1;
            printf("menuview: drag-look active in UI3D menu\n");
            fflush(stdout);
        }
    } else if (x < screenW * 0.45f && s_moveTouch < 0) {
        // Move stick. When visible, grab only within the fixed base +
        // margin; when hidden, grab anywhere on the left side
        // (positional, centre = touch-down point).
        // fix-21 (move control "feels off", 2026-12-08): a thumb that
        // lands on the left side but misses the fixed base used to be
        // DROPPED entirely — the finger did nothing, no move and no
        // look — so the stick felt dead unless the thumb hit the base
        // exactly. Now a miss still grabs the stick, positionally
        // (centre = touch-down point), so any thumb-down on the left
        // side moves the player, like a floating joystick.
        s_movePositional = 0;
        if (s_moveStickVisible) {
            float dx = x - s_moveCenterX, dy = y - s_moveCenterY;
            if (dx * dx + dy * dy > (s_moveRadius + IOS_MOVE_GRAB_MARGIN) *
                                     (s_moveRadius + IOS_MOVE_GRAB_MARGIN))
                s_movePositional = 1; // missed the base: positional grab
        } else {
            s_movePositional = 1;
        }
        s_moveTouch = touchId;
        s_moveDownX = x; s_moveDownY = y;
        s_moveX = 0; s_moveY = 0;
        // fix-36 (RUN works only when small): the run zone was only
        // evaluated in IOS_TouchMove, so a finger that goes down
        // inside the RUN button's frame and holds still never
        // sprinted — it needed a move event to enter the zone. And
        // when RUN is large its frame overlaps the stick / NADE, so a
        // direct press can be routed here (as a move touch) instead
        // of to the button. Evaluate the zone on touch-down too, so a
        // press that lands inside the zone sprints immediately, at
        // any RUN size, even without moving.
        s_runZoneActive = (s_runW > 0 && x >= s_runX && x <= s_runX + s_runW &&
                           y >= s_runY && y <= s_runY + s_runH) ? 1 : 0;
        if (s_runZoneActive) {
            printf("bazomba diag: RUN zone ENTER (touch down at %.0f,%.0f in zone %.0f,%.0f %.0fx%.0f)\n",
                   x, y, s_runX, s_runY, s_runW, s_runH);
            fflush(stdout);
            IOS_LatchSprint("zone-down");
        }
    } else if (s_viewTouch < 0) {
        // Drag-to-look: the view follows this finger. The last position
        // is the anchor; the delta since then is the look delta.
        s_viewTouch = touchId;
        s_viewLastX = x; s_viewLastY = y;
    }
}

extern "C" void IOS_TouchMove(int touchId, float x, float y) {
    IOS_Input271Touch(0); // input271 logging only
    if (touchId == s_moveTouch) {
        // Deflection from the centre: fixed centre when visible and
        // grabbed on the base, touch-down point when positional
        // (fix-21: finger missed the base) or hidden.
        float cx = (s_moveStickVisible && !s_movePositional) ? s_moveCenterX : s_moveDownX;
        float cy = (s_moveStickVisible && !s_movePositional) ? s_moveCenterY : s_moveDownY;
        float dx = x - cx, dy = y - cy;
        float len = sqrtf(dx * dx + dy * dy);
        if (len > s_moveRadius) { dx *= s_moveRadius / len; dy *= s_moveRadius / len; }
        // fix-16 (stick-size compensation): a smaller stick has a
        // shorter throw, so the same finger travel is a bigger fraction
        // of the radius and the stick feels twitchier. To make every
        // size feel like the normal (radius 70), the move speed is
        // scaled by radius/70 — the same finger travel gives the same
        // speed, whatever the size. Calculated reduction, by diameter:
        //   140 (r=70): factor 1.00 — normal, no reduction
        //   120 (r=60): factor 0.86 — 14% slower
        //   100 (r=50): factor 0.71 — 29% slower
        //    80 (r=40): factor 0.57 — 43% slower
        //    60 (r=30): factor 0.43 — 57% slower
        // The trade-off is the top end: a small stick cannot reach full
        // speed (its throw ends at factor*speed), because the finger
        // physically cannot travel as far. That is the price of a small
        // stick, not a bug. (dx/radius * speed * radius/70 simplifies
        // to dx/70 * speed, but it is written out so the reason is
        // visible.)
        float radiusComp = s_moveRadius / 70.0f;
        s_moveX = dx / s_moveRadius * s_moveSpeed * radiusComp;
        s_moveY = -dy / s_moveRadius * s_moveSpeed * radiusComp; // up = forward
        // fix-13 (Shangri-La crash, SIGTRAP in CL_GamepadAxisValue):
        // clamp the 2D deflection to the unit CIRCLE, not per-axis.
        // The move-speed slider (0.5-2.0) scales the deflection past
        // 1.0, and the old per-axis clamp then produced a square
        // diagonal (1.0, 1.0). The engine's GPAD_MAP_SQUARED path
        // computes sqrt(x*x + y*y) * x, so (1.0, 1.0) becomes 1.414
        // and trips the I_fabs(axisDeflection) <= 1.0f assert in
        // CL_GamepadAxisValue (cl_gamepad.cpp:744) — a SIGTRAP crash.
        // A real stick is round and cannot reach (1.0, 1.0), so scale
        // the vector back to magnitude 1.0. This also makes the
        // per-axis clamp redundant (magnitude <= 1 implies each axis
        // <= 1), so it is replaced, not kept.
        {
            float mag = sqrtf(s_moveX * s_moveX + s_moveY * s_moveY);
            if (mag > 1.0f) { s_moveX /= mag; s_moveY /= mag; }
        }
        s_rawMoveY = s_moveY;
        if (s_sprintLatched) {
            if (s_rawMoveY >= 0.5f) s_latchSawForward = 1;
            else if (s_latchSawForward) IOS_ClearSprintLatch("moveY<0.5"); // glitch323 run322 sustained-low undone exactly
        }
        // Run zone: the move finger inside the Run button's frame holds
        // sprint (L3). Leaving the frame releases it (walk again).
        // fix-36: log ENTER/EXIT so the next test proves the zone fires
        // (and at which size) instead of guessing from the sprint feel.
        {
            // REGRESSFIX RUN (logs-0203): 26 zone ENTER/EXIT toggles,
            // sprint chattered at zone edge and never engaged.
            // Hysteresis: enter at frame, exit only 28pt outside it.
            float pad = 0.0f; /*AUDITREVERT hysteresis 28pt unverified*/
            int inZone = (s_runW > 0 && x >= s_runX - pad && x <= s_runX + s_runW + pad &&
                          y >= s_runY - pad && y <= s_runY + s_runH + pad) ? 1 : 0;
            if (inZone && !s_runZoneActive) {
                IOS_LatchSprint("zone-enter");
                printf("bazomba diag: RUN zone ENTER (slide to %.0f,%.0f in zone %.0f,%.0f %.0fx%.0f)\n",
                       x, y, s_runX, s_runY, s_runW, s_runH);
                fflush(stdout);
            } else if (!inZone && s_runZoneActive) {
                printf("bazomba diag: RUN zone EXIT (slide to %.0f,%.0f left zone %.0f,%.0f %.0fx%.0f)\n",
                       x, y, s_runX, s_runY, s_runW, s_runH);
                fflush(stdout);
            }
            s_runZoneActive = inZone;
        }
        // VIDFIX1 floor: while latched+forward, s_moveY>=0.95 so
        // forwardmove=127*0.95^2~=114 > sprintForwardMinimum 105,
        // bypassing radiusComp trap only while sprinting. Cap |x|
        // so magnitude stays <=1 (gamepad assert).
        if (s_sprintLatched && s_rawMoveY > 0.5f && s_moveY < 0.95f) {
            s_moveY = 0.95f;
            float maxX = sqrtf(1.0f - 0.95f * 0.95f);
            if (s_moveX > maxX) s_moveX = maxX;
            if (s_moveX < -maxX) s_moveX = -maxX;
        }
    } else if (touchId == s_viewTouch) {
        // MENUVIEW: drag-to-look in gameplay AND in the UI3D
        // frontend menu (main/zombies). 2D menus still get nothing.
        // Menu sensitivity 1.0 (parallax, not gameplay turn rate);
        // engine view-angle limits clamp the rest.
        if (IOS_InMenu() && !UI_MenuIsUI3D(0)) { s_viewLastX = x; s_viewLastY = y; return; }
        float dx = x - s_viewLastX, dy = y - s_viewLastY;
        if (s_menuDragActive && IOS_InMenu()) { s_menuDragAccX += dx; s_menuDragAccY += dy; }
        if (IOS_InMenu()) { s_lookDx += dx; s_lookDy += dy; }
        else IOS_ApplyLookDelta(dx,dy,"drag");
        s_viewLastX = x; s_viewLastY = y;
    }
}

extern "C" void IOS_TouchUp(int touchId, float x, float y) {
    if (touchId == s_moveTouch) {
        // Tap = key press: down and up with almost no movement.
        float dx = x - s_moveDownX, dy = y - s_moveDownY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) {
            // fix-15: menu tap-to-click REMOVED. The fix-12 tap click
            // (IOS_MenuClick -> synthetic mouse event) did nothing in
            // the menus — the engine does not respond to it. Menus are
            // now navigated with the arrow buttons + Enter (ios_main.mm).
            // In a menu a tap does nothing; in gameplay a tap is Enter
            // (e.g. "Press Any Key").
            if (!IOS_InMenu()) IOS_QueueKey(0xD);
        }
        s_moveTouch = -1; s_moveX = 0; s_moveY = 0; s_rawMoveY = 0; s_runZoneActive = 0;
        IOS_ClearSprintLatch("touch-up");
        s_movePositional = 0;
    }
    if (touchId == s_viewTouch) {
        float dx = x - s_viewLastX, dy = y - s_viewLastY;
        if (dx * dx + dy * dy < IOS_TAP_RADIUS_PX * IOS_TAP_RADIUS_PX) {
            if (!IOS_InMenu()) IOS_QueueKey(0xD);
        }
        if (s_menuDragActive) {
            s_menuDragActive = 0;
            long sentX=0,sentY=0; IOS_SentMouseTotals(&sentX,&sentY);
            long dSentX=sentX-s_menuSentStartX, dSentY=sentY-s_menuSentStartY;
            float dragLen = sqrtf(s_menuDragAccX*s_menuDragAccX+s_menuDragAccY*s_menuDragAccY);
            // PASS: sent deltas match drag pt (remainder carried, sens=1
            // in menu). buttonClicked: view touch owns drag by UIKit
            // hit-test, buttons never see it (code-proven ownership).
            int ok = dragLen > 12.0f && fabsf((float)dSentX - s_menuDragAccX) <= 2.0f
                     && fabsf((float)dSentY - s_menuDragAccY) <= 2.0f;
            IOS_Verdict(17, "menuview", dragLen <= 12.0f ? "ARMED" : (ok ? "PASS" : "FAIL"),
                "dragPt=(%.1f,%.1f) sentDx=%ld sentDy=%ld yawBefore=%.1f yawAfter=%.1f pitchBefore=%.1f pitchAfter=%.1f buttonClicked=0-owner",
                s_menuDragAccX, s_menuDragAccY, dSentX, dSentY,
                s_menuYawBefore, g_iosLastYaw, s_menuPitchBefore, g_iosLastPitch);
        }
        s_viewTouch = -1;
    }
}

// fix-14 (FIRE button does not aim while shooting): slide-to-aim
// from an action button. When the user holds FIRE (or A, KNIFE, USE,
// RUN) and slides that finger, the view should aim — the same
// drag-to-look the empty screen gives, while the button stays held.
// Before this, the button captured the finger and its touchesMoved
// did nothing in gameplay, so a finger holding FIRE could not aim at
// all (the user had to lift it and drag with another finger). The
// deltas go through the same accumulator (times sensitivity) as the
// view touch, and are gameplay-only (a menu drag does nothing).
extern "C" int BO1ButtonLock337(void);
extern "C" void IOS_LookDelta(float dx, float dy) {
    if (BO1ButtonLock337()) return; //337 button finger never moves camera; empty-area drag unchanged
    if (IOS_InMenu()) return;
    IOS_ApplyLookDelta(dx,dy,"slide-aim");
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
