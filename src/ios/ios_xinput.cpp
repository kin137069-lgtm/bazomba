// ios_xinput.cpp — XInput over iOS touch, mirroring src/nx/nx_xinput.cpp.
//
// The game's existing gamepad layer (GPad_Check / XInputGetState) polls
// this. Touch supplies: left stick = move stick, buttons = on-screen
// buttons reported by the UIKit view. Right stick is NOT driven here —
// look is drag-look via IOS_PollMouseDelta (ios_input.cpp), so a still
// finger never keeps the aim moving.
#include "ios_touch.h"
#include "ios_gamecontroller.h"
#include <math.h> // 172 CTRLPLUG magnitude clamp
#include <universal/dvar.h>
// fix-10 (link run 47714419998): include the engine headers instead of
// hand-declaring the functions. The local declarations inside the
// extern "C" IOS_GPadUpdate got C linkage, but the engine defines
// CL_GamepadEvent / CL_GamepadButtonEventForPort / Sys_Milliseconds
// with C++ linkage, so the linker could not find them. Including the
// headers makes the declarations match the definitions exactly.
// cl_gamepad.h also defines GamePadButton / GamePadStick (same values
// as the local copies removed below), and win_shared.h declares
// Sys_Milliseconds.
#include <client/cl_gamepad.h>
#include <win32/win_shared.h>
#include "ios_diag.h" // BUILD175 menu-dpad verdict
extern "C" void IOS_QueueKey(int key);
bool Key_IsCatcherActive(int localClientNum, int mask);
int UI_IsFullscreen(int localClientNum);

// Minimal XInput shape, matching src/nx/compat/XInput.h (no Win32 headers
// on iOS). Keep the field layout the engine expects.
typedef unsigned long DWORD;
typedef unsigned short WORD;
typedef short SHORT;
typedef unsigned char BYTE;
struct XINPUT_GAMEPAD {
    WORD wButtons;
    BYTE bLeftTrigger;
    BYTE bRightTrigger;
    SHORT sThumbLX;
    SHORT sThumbLY;
    SHORT sThumbRX;
    SHORT sThumbRY;
};
struct XINPUT_STATE {
    DWORD dwPacketNumber;
    XINPUT_GAMEPAD Gamepad;
};
struct XINPUT_VIBRATION { WORD wLeftMotorSpeed; WORD wRightMotorSpeed; };
struct XINPUT_CAPABILITIES { BYTE Type; BYTE SubType; WORD Flags; XINPUT_GAMEPAD Gamepad; XINPUT_VIBRATION Vibration; };

#define XINPUT_GAMEPAD_A              0x1000
#define XINPUT_GAMEPAD_B              0x2000
#define XINPUT_GAMEPAD_X              0x4000
#define XINPUT_GAMEPAD_Y              0x8000
#define XINPUT_GAMEPAD_LEFT_SHOULDER  0x0100
#define XINPUT_GAMEPAD_RIGHT_SHOULDER 0x0200
#define XINPUT_GAMEPAD_START          0x0010
#define XINPUT_GAMEPAD_BACK           0x0020
#define XINPUT_GAMEPAD_LEFT_THUMB     0x0040 // L3 (sprint, fix-11 Run)
#define XINPUT_GAMEPAD_RIGHT_THUMB    0x0080 // R3 (melee, fix-11 Knife)

extern "C" void IOS_MoveStick(float *x, float *y);
// Button flags, set by the UIKit view (ios_main.mm) via IOS_SetButtons.
static unsigned short s_touchButtons = 0;
extern "C" void IOS_SetButtons(unsigned short buttons) { s_touchButtons = buttons; }

extern "C" DWORD XInputGetState(DWORD /*userIndex*/, XINPUT_STATE *state) {
    if (!state) return 1; // ERROR_DEVICE_NOT_CONNECTED
    float mx = 0, my = 0;
    IOS_MoveStick(&mx, &my);
    state->dwPacketNumber = 0;
    // A button: held while the finger is on the A button (ios_main.mm).
    // XINPUT_GAMEPAD_A (0x1000) is the low-16-bit wButtons bit the
    // engine's gamepad layer reads as GPAD_A / K_BUTTON_A — the button
    // the game itself shows for skipping ("Press/Hold A to skip").
    // Same pattern as FIRE (bRightTrigger below): the button is held
    // for as long as the finger is down, released when it lifts.
    // fix-11: Knife (R3, +melee), Use (X, +usereload) and Run (L3,
    // +breath_sprint) are the same pattern — the game's own
    // buttons_default.cfg binds those gamepad buttons to those
    // commands, so ORing the bit here is enough for the engine to
    // hear the action through the fix-10 CL_GamepadButtonEventForPort
    // path (R3 -> K_BUTTON_R3 17, X -> K_BUTTON_X 3, L3 -> K_BUTTON_L3 16).
    unsigned short buttons = (s_touchButtons & ~XINPUT_GAMEPAD_X) | (IOS_ButtonAHeld() ? XINPUT_GAMEPAD_A : 0);
    if (IOS_KnifeHeld()) buttons |= XINPUT_GAMEPAD_RIGHT_THUMB;
    if (IOS_UseHeld()) buttons |= XINPUT_GAMEPAD_X;
    if (IOS_SprintHeld()) buttons |= XINPUT_GAMEPAD_LEFT_THUMB;
    // fix-17: Change gun (weapon switch, gamepad Y) and Grenade (frag,
    // gamepad right shoulder). Same pattern as Knife/Use/Run.
    if (IOS_ChangeGunHeld()) buttons |= XINPUT_GAMEPAD_Y;
    if (IOS_GrenadeHeld()) buttons |= XINPUT_GAMEPAD_RIGHT_SHOULDER;
    buttons |= IOS_ExtraButtons() & ~XINPUT_GAMEPAD_X; if(IOS_TactHeld())buttons|=XINPUT_GAMEPAD_LEFT_SHOULDER; /*CROUCH B hold prone, TACT LB, SLOT dpad equipment*/
    state->Gamepad.wButtons = buttons;
    // fix-17: AIM toggle (aim down sights / scope) drives the left
    // trigger — it was hardcoded to 0, so there was no way to aim at
    // all. 255 while AIM is on (sticky or locked), 0 when it is off.
    state->Gamepad.bLeftTrigger = IOS_AimHeld() ? 255 : 0;
    // FIRE: hold-to-fire — right trigger fully pulled while the FIRE
    // button is held, released the moment the finger lifts. The FIRE
    // finger is a separate touch, so move + drag-look keep working
    // while firing.
    state->Gamepad.bRightTrigger = IOS_FireHeld() ? 255 : 0;
    state->Gamepad.sThumbLX = (SHORT)(mx * 32767.0f);
    state->Gamepad.sThumbLY = (SHORT)(my * 32767.0f);
    state->Gamepad.sThumbRX = 0;
    state->Gamepad.sThumbRY = 0;
    // fix-28: physical controller (MFi/Xbox/PlayStation) merges into the
    // same XInput state. Right stick drives look (the engine already
    // translates it); a centered stick contributes nothing, so touch
    // drag-look is unaffected when no controller is connected. Left
    // stick: whichever input (touch or controller) is deflected further
    // wins, so both work at once. Triggers take the max of touch/controller.
    {
        unsigned short gcButtons = 0;
        float glx = 0, gly = 0, grx = 0, gry = 0;
        unsigned char glt = 0, grt = 0;
        if (IOS_GameControllerState(&gcButtons, &glx, &gly, &grx, &gry, &glt, &grt)) {
            state->Gamepad.wButtons |= gcButtons;
            // 172 CTRLPLUG: belt-and-braces vector clamp — diagonal
            // magnitude >1 trips CL_GamepadAxisValue assert (SIGTRAP).
            { float m = sqrtf(grx*grx + gry*gry); if (m > 1.0f) { grx /= m; gry /= m; } }
            { float m = sqrtf(glx*glx + gly*gly); if (m > 1.0f) { glx /= m; gly /= m; }
              if ((glx*glx+gly*gly) >= (mx*mx+my*my)) {
                state->Gamepad.sThumbLX = (SHORT)(glx * 32767.0f);
                state->Gamepad.sThumbLY = (SHORT)(gly * 32767.0f);
              } }
            state->Gamepad.sThumbRX = (SHORT)(grx * 32767.0f);
            state->Gamepad.sThumbRY = (SHORT)(gry * 32767.0f);
            if (glt > state->Gamepad.bLeftTrigger) state->Gamepad.bLeftTrigger = glt;
            if (grt > state->Gamepad.bRightTrigger) state->Gamepad.bRightTrigger = grt;
        }
    }
    return 0; // ERROR_SUCCESS
}

extern "C" DWORD XInputSetState(DWORD /*userIndex*/, XINPUT_VIBRATION * /*vibration*/) { return 0; }
extern "C" DWORD XInputGetCapabilities(DWORD /*userIndex*/, DWORD /*flags*/, XINPUT_CAPABILITIES *caps) {
    if (!caps) return 1;
    caps->Type = 1; caps->SubType = 1; caps->Flags = 0;
    caps->Gamepad.wButtons = 0xFFFF;
    return 0;
}
extern "C" void XInputEnable(int /*enable*/) {}

// ===========================================================================
// Gamepad dvars + GPad_* layer (win32/win_gamepad.cpp is excluded on iOS).
// The touch XInput state above IS the gamepad: the move stick and the
// on-screen buttons feed XInputGetState, and this layer mirrors the
// Windows GPad state machine over it (digitals / analog triggers, with
// last-frame values for edge detection). State is refreshed once per
// frame from IN_GamepadsMove (ios_input.cpp), exactly like GPad_UpdateAll
// on Windows/Switch. Only port 0 exists (GPAD_PORT_COUNT == 1).
// ===========================================================================

// GamePadButton / GamePadStick come from <client/cl_gamepad.h> now
// (fix-10 link run 47714419998). The local copies are removed — the
// engine header defines the same values (GPAD_A = 0x10001000, etc.),
// and using the header's enums keeps the CL_Gamepad*Event declarations
// type-identical to their definitions.

const dvar_t *gpad_debug;
const dvar_t *gpad_button_lstick_deflect_max;
const dvar_t *gpad_button_rstick_deflect_max;
const dvar_t *gpad_button_deadzone;
const dvar_t *gpad_stick_deadzone_min;
const dvar_t *gpad_stick_deadzone_max;
const dvar_t *gpad_stick_pressed;
const dvar_t *gpad_stick_pressed_hysteresis;
const dvar_t *gpad_rumble;
const dvar_t *gpad_menu_scroll_delay_first;
const dvar_t *gpad_menu_scroll_delay_rest;
const dvar_t *gpad_buttonsConfig;
const dvar_t *gpad_sticksConfig;
const dvar_t *gpad_enabled;
const dvar_t *gpad_present;

struct IosGamePadState {
    bool enabled;
    unsigned short digitals;
    unsigned short lastDigitals;
    float analogs[2];
    float lastAnalogs[2];
    // fix-10 (link run 47716324046): last-frame move-stick deflection,
    // so GPad_IsStickPressed / GPad_IsStickReleased can report the
    // stick-direction edge (just crossed the pressed threshold).
    float moveX;
    float moveY;
    float lastMoveX;
    float lastMoveY;
    float lookX; // BUILDRESUME merged extendedGamepad right stick
    float lookY;
    float lastLookX;
    float lastLookY;
};
static IosGamePadState s_pad = {};

// Polled once per frame from IN_GamepadsMove.
// fix-10: forward declarations. GPad_GetButton, GPad_IsButtonPressed and
// GPad_IsButtonReleased are DEFINED below IOS_GPadUpdate in this file,
// but IOS_GPadUpdate (the per-frame event generator) calls them —
// without these the build fails with "undeclared identifier" (CI run
// 47712561487, exit 65). The definitions are unchanged.
double GPad_GetButton(int portIndex, GamePadButton button);
bool GPad_IsButtonPressed(int portIndex, GamePadButton button);
bool GPad_IsButtonReleased(int portIndex, GamePadButton button);

// fix-10: generate the engine's gamepad events every frame, mirroring
// the Windows polling loop in src/win32/win_input.cpp (IN_GamepadsMove).
// BEFORE fix-10 this function only updated the s_pad values (digitals +
// triggers) and NEVER generated CL_GamepadEvents. The host player's
// movement reads gaGlobs[0] via CL_GamepadAxisValue, and gaGlobs[0] is
// only updated by CL_GamepadEvent (cl_gamepad.cpp:408-413); the
// K_BUTTON_* key events (needed by the A-button skip in
// cl_gamepad.cpp:704 and the fire action) are also only generated through
// that event path. So the game never heard ANY gamepad input — move
// stick, FIRE, and gamepad A were all silent — while the keyboard path
// (Sys_QueEvent -> CL_KeyEvent) works fine (tap=Enter works in menus).
// This is the real fix for sticks-1 (move stick renders but the player
// never moves, FIRE renders but never fires) and for fix-9's A button
// not skipping. The values are (stick -1..1 or trigger 0..1) x 65535,
// exactly like Windows. The right stick is drag-look (mouse path), so
// RX/RY read 0 here by design. The button list is the same 16 pairs as
// Windows win_input.cpp buttonList[32]: (GamePadButton, K_BUTTON_* key).
// buttonEvent: 1 = pressed, 2 = held analog update (triggers only,
// like GPad_ButtonRequiresUpdates), 0 = released. Time from
// Sys_Milliseconds (src/win32/win_shared.h).
extern "C" void IOS_GPadUpdate(void)
{
    IOS_Use354Advance(); //354
    // Engine gamepad events come from <client/cl_gamepad.h> (included
    // at the top) and Sys_Milliseconds from <win32/win_shared.h> — see
    // the note there. Do NOT re-declare them locally: a declaration
    // inside this extern "C" function gets C linkage, but the engine
    // defines them with C++ linkage, and the linker then cannot find
    // them (link run 47714419998).

    XINPUT_STATE state;
    if (XInputGetState(0, &state) != 0) {
        s_pad.enabled = false;
        return;
    }
    s_pad.enabled = true;
    s_pad.lastDigitals = s_pad.digitals;
    s_pad.digitals = state.Gamepad.wButtons;
    s_pad.lastAnalogs[0] = s_pad.analogs[0];
    s_pad.lastAnalogs[1] = s_pad.analogs[1];
    s_pad.analogs[0] = state.Gamepad.bLeftTrigger / 255.0f;
    s_pad.analogs[1] = state.Gamepad.bRightTrigger / 255.0f;

    // Analog axes into gaGlobs[0] (host player). LSTICK = the move
    // stick (left 45% of screen); RSTICK = 0 (drag-look is the mouse
    // path, handled by IN_MouseMove); triggers = FIRE / left trigger.
    // BUILDRESUME: poll merged axes from XInputGetState — it already
    // merges touch + extendedGamepad sticks/dpad/buttons/triggers.
    // Before, this update re-read touch only and sent RX/RY=0, so a
    // physical controller's sticks never reached CL_GamepadMove.
    if (gpad_enabled) Dvar_SetBool((dvar_s *)gpad_enabled, 1);
    float mx = state.Gamepad.sThumbLX / 32767.0f;
    float my = state.Gamepad.sThumbLY / 32767.0f;
    float lookX = state.Gamepad.sThumbRX / 32767.0f;
    float lookY = state.Gamepad.sThumbRY / 32767.0f;
    s_pad.lastMoveX = s_pad.moveX;
    s_pad.lastMoveY = s_pad.moveY;
    s_pad.moveX = mx;
    s_pad.moveY = my;
    s_pad.lastLookX = s_pad.lookX;
    s_pad.lastLookY = s_pad.lookY;
    s_pad.lookX = lookX;
    s_pad.lookY = lookY;
    int lx = (int)(mx * 65535.0f);
    int ly = (int)(my * 65535.0f);
    int rx = (int)(lookX * 65535.0f);
    int ry = (int)(lookY * 65535.0f);
    int leftTrig = (int)(GPad_GetButton(0, GPAD_L_TRIG) * 65535.0);
    int rightTrig = (int)(GPad_GetButton(0, GPAD_R_TRIG) * 65535.0);
    CL_GamepadEvent(0, 0, rx);        // GPAD_PHYSAXIS_RSTICK_X
    CL_GamepadEvent(0, 1, ry);        // RSTICK_Y
    CL_GamepadEvent(0, 2, lx);        // LSTICK_X
    CL_GamepadEvent(0, 3, ly);        // LSTICK_Y
    CL_GamepadEvent(0, 5, leftTrig);  // LTRIGGER
    CL_GamepadEvent(0, 4, rightTrig); // RTRIGGER

    // Digital buttons into K_BUTTON_* key events. Same 16 pairs as
    // Windows buttonList: X=3, A=1, B=2, Y=4, L_TRIG=18, R_TRIG=19,
    // L_SHLDR=5, R_SHLDR=6, START=14, BACK=15, L3=16, R3=17,
    // UP=20, DOWN=21, LEFT=22, RIGHT=23.
    static const struct { GamePadButton button; int key; } s_buttonList[16] = {
        { GPAD_X, 3 }, { GPAD_A, 1 }, { GPAD_B, 2 }, { GPAD_Y, 4 },
        { GPAD_L_TRIG, 18 }, { GPAD_R_TRIG, 19 },
        { GPAD_L_SHLDR, 5 }, { GPAD_R_SHLDR, 6 },
        { GPAD_START, 14 }, { GPAD_BACK, 15 },
        { GPAD_L3, 16 }, { GPAD_R3, 17 },
        { GPAD_UP, 20 }, { GPAD_DOWN, 21 }, { GPAD_LEFT, 22 }, { GPAD_RIGHT, 23 },
    };
    unsigned int time = Sys_Milliseconds();
    // BUILD175 menu d-pad (Luistiki): controller d-pad keys 20-23 do
    // not move the frontend menu; touch arrows queue 0x9A-0x9D and
    // work. In a menu, also queue the arrow key on d-pad press.
    {
        if (Key_IsCatcherActive(0, -1) || UI_IsFullscreen(0)) {
            static const struct { GamePadButton b; int arrow; } s_dpad[4] = {
                { GPAD_UP, 0x9A }, { GPAD_DOWN, 0x9B },
                { GPAD_LEFT, 0x9C }, { GPAD_RIGHT, 0x9D } };
            for (int i = 0; i < 4; ++i)
                if (GPad_IsButtonPressed(0, s_dpad[i].b)) {
                    IOS_QueueKey(s_dpad[i].arrow);
                    IOS_Verdict(48, "menu-dpad", "PASS",
                        "arrow=0x%02x menu=1 build=175", s_dpad[i].arrow);
                }
            /*MENU-STICKS186 (JOJO: analog sticks don't work in the
              menu, only gameplay): either stick past 0.55 in a menu
              queues the same arrow key the d-pad/touch arrows use,
              dominant axis, first press immediate then repeat
              400ms/160ms while held. Menu gate only — gameplay
              sticks and RUN are untouched. Controller crash fix
              from 182 is NOT refixed or changed here.*/
            {
                static int s_stickDir = 0;
                static unsigned s_stickNextMs = 0;
                float sx = fabsf(mx) > fabsf(lookX) ? mx : lookX;
                float sy = fabsf(my) > fabsf(lookY) ? my : lookY;
                int dir = 0, arrow = 0;
                if (fabsf(sx) > 0.55f || fabsf(sy) > 0.55f) {
                    if (fabsf(sx) > fabsf(sy)) { dir = sx > 0 ? 4 : 3; arrow = sx > 0 ? 0x9D : 0x9C; }
                    else { dir = sy > 0 ? 1 : 2; arrow = sy > 0 ? 0x9A : 0x9B; }
                }
                if (dir && (dir != s_stickDir || time >= s_stickNextMs)) {
                    IOS_QueueKey(arrow);
                    IOS_Verdict(68, "menu-sticks186", "PASS",
                        "arrow=0x%02x sx=%.2f sy=%.2f menu=1 build=186", arrow, sx, sy);
                    s_stickNextMs = time + (dir != s_stickDir ? 400 : 160);
                }
                s_stickDir = dir;
            }
        }
    }
    for (int i = 0; i < 16; ++i) {
        GamePadButton b = s_buttonList[i].button;
        int key = s_buttonList[i].key;
        if (GPad_IsButtonPressed(0, b)) {
            CL_GamepadButtonEventForPort(0, key, 1, time, b);
        } else if (((int)b & 0x20000000) != 0 && GPad_GetButton(0, b) > 0.0) {
            // Analog trigger held: the engine wants an update event
            // each frame while it is held (GPad_ButtonRequiresUpdates).
            CL_GamepadButtonEventForPort(0, key, 2, time, b);
        } else if (GPad_IsButtonReleased(0, b)) {
            CL_GamepadButtonEventForPort(0, key, 0, time, b);
        }
    }
}

void GPad_InitAll()
{
    gpad_debug = _Dvar_RegisterInt("gpad_debug", 0, 0x80000000, 0x7FFFFFFF, 0, "coder use only");
    gpad_button_lstick_deflect_max = _Dvar_RegisterFloat(
        "gpad_button_lstick_deflect_max", 1.0, 0.0, 1.0, 0,
        "Game pad maximum pad stick pressed value");
    gpad_button_rstick_deflect_max = _Dvar_RegisterFloat(
        "gpad_button_rstick_deflect_max", 1.0, 0.0, 1.0, 0,
        "Game pad maximum pad stick pressed value");
    gpad_button_deadzone = _Dvar_RegisterFloat(
        "gpad_button_deadzone", 0.13, 0.0, 1.0, 0x80u, "Game pad button deadzone threshhold");
    gpad_stick_deadzone_min = _Dvar_RegisterFloat(
        "gpad_stick_deadzone_min", 0.2, 0.0, 1.0, 0x80u, "Game pad minimum stick deadzone");
    gpad_stick_deadzone_max = _Dvar_RegisterFloat(
        "gpad_stick_deadzone_max", 0.0099999998, 0.0, 1.0, 0x80u, "Game pad maximum stick deadzone");
    gpad_stick_pressed = _Dvar_RegisterFloat(
        "gpad_stick_pressed", 0.40000001, 0.0, 1.0, 0x80u, "Game pad stick pressed threshhold");
    gpad_stick_pressed_hysteresis = _Dvar_RegisterFloat(
        "gpad_stick_pressed_hysteresis", 0.1, 0.0, 1.0, 0x80u,
        "Game pad stick pressed no-change-zone around gpad_stick_pressed to prevent bouncing");
    gpad_rumble = _Dvar_RegisterBool("gpad_rumble", 1, 1u, "Enable game pad rumble");
    gpad_menu_scroll_delay_first = _Dvar_RegisterInt(
        "gpad_menu_scroll_delay_first", 420, 0, 1000, 1u,
        "Menu scroll key-repeat delay, for the first repeat, in milliseconds");
    gpad_menu_scroll_delay_rest = _Dvar_RegisterInt(
        "gpad_menu_scroll_delay_rest", 210, 0, 1000, 1u,
        "Menu scroll key-repeat delay, for repeats after the first, in milliseconds");
    gpad_buttonsConfig = _Dvar_RegisterString(
        "gpad_buttonsConfig", "buttons_default", 1u, "Game pad button configuration");
    gpad_sticksConfig = _Dvar_RegisterString(
        "gpad_sticksConfig", "thumbstick_default", 1u, "Game pad stick configuration");
    // Always on: touch IS the gamepad on iOS (same as the Switch build).
    gpad_enabled = _Dvar_RegisterBool("gpad_enabled", 1, 1u, "Game pad enabled");
    Dvar_SetBool((dvar_s *)gpad_enabled, 1);
    gpad_present = _Dvar_RegisterBool("gpad_present", 0, 0x40u, "Game pad present");
    XINPUT_VIBRATION rumble = {};
    XInputSetState(0, &rumble);
}

bool __cdecl GPad_IsActive(int portIndex)
{
    if (portIndex != 0) return false;
    return s_pad.enabled;
}

double __cdecl GPad_GetButton(int portIndex, GamePadButton button)
{
    if (portIndex != 0) return 0.0;
    if ((button & 0x10000000) != 0) {
        if ((button & 0xEFFFFFFF & s_pad.digitals) != 0) return 1.0;
        return 0.0;
    }
    if ((button & 0x20000000) != 0)
        return s_pad.analogs[button & 0xDFFFFFFF];
    return 0.0;
}

bool __cdecl GPad_IsButtonPressed(int portIndex, GamePadButton button)
{
    bool down = false;
    bool lastDown = false;
    if (portIndex != 0) return false;
    if ((button & 0x10000000) != 0) {
        unsigned int but = (unsigned int)button & 0xEFFFFFFF;
        if ((button & 0xF) != 0 && (but & s_pad.digitals) != 0 &&
            (s_pad.digitals & 0xF) != (button & 0xF)) {
            down = false;
            lastDown = false;
        } else {
            down = (but & s_pad.digitals) != 0;
            lastDown = (((button & 0xF) == 0 || (but & s_pad.lastDigitals) == 0 ||
                         (s_pad.lastDigitals & 0xF) == (button & 0xF)) &&
                        (but & s_pad.lastDigitals) != 0);
        }
    } else if ((button & 0x20000000) != 0) {
        down = s_pad.analogs[button & 0xDFFFFFFF] > 0.0f;
        lastDown = s_pad.lastAnalogs[button & 0xDFFFFFFF] > 0.0f;
    }
    return down && !lastDown;
}

// fix-10: release edge, mirroring GPad_IsButtonPressed above. The
// Windows polling loop (win_input.cpp) sends a buttonEvent 0 (release)
// for a button that was down last frame and is up now, so the engine
// clears the key state — without it a held button's key stays "down"
// forever and the skip/action never re-arms. Same D-pad special case.
bool __cdecl GPad_IsButtonReleased(int portIndex, GamePadButton button)
{
    bool down = false;
    bool lastDown = false;
    if (portIndex != 0) return false;
    if ((button & 0x10000000) != 0) {
        unsigned int but = (unsigned int)button & 0xEFFFFFFF;
        if ((button & 0xF) != 0 && (but & s_pad.digitals) != 0 &&
            (s_pad.digitals & 0xF) != (button & 0xF)) {
            down = false;
            lastDown = false;
        } else {
            down = (but & s_pad.digitals) != 0;
            lastDown = (((button & 0xF) == 0 || (but & s_pad.lastDigitals) == 0 ||
                         (s_pad.lastDigitals & 0xF) == (button & 0xF)) &&
                        (but & s_pad.lastDigitals) != 0);
        }
    } else if ((button & 0x20000000) != 0) {
        down = s_pad.analogs[button & 0xDFFFFFFF] > 0.0f;
        lastDown = s_pad.lastAnalogs[button & 0xDFFFFFFF] > 0.0f;
    }
    return !down && lastDown;
}

// (GamePadStick is defined in <client/cl_gamepad.h>; the local copy
// was removed with GamePadButton above.)

double __cdecl GPad_GetStick(int portIndex, GamePadStick stick)
{
    if (portIndex != 0) return 0.0;
    // BUILDRESUME: merged touch + extendedGamepad axes (s_pad is
    // refreshed every frame by IOS_GPadUpdate from XInputGetState).
    switch (stick) {
    case GPAD_LX: return s_pad.moveX;
    case GPAD_LY: return s_pad.moveY;
    case GPAD_RX: return s_pad.lookX;
    case GPAD_RY: return s_pad.lookY;
    default: return 0.0;
    }
}

// fix-10 (link run 47716324046): the engine's CL_GamepadGenerateAPad
// (cl_gamepad.cpp) calls GPad_IsStickPressed / GPad_IsStickReleased,
// and the iOS GPad layer did not define them, so the link failed.
// They report the stick-direction edge, mirroring Windows
// GPad_GetStickChangedToPressedState (win_gamepad.cpp): pressed = the
// stick JUST crossed the pressed threshold in that direction this
// frame; released = it JUST came back inside. Only the left stick has
// deflection on iOS (the move stick); the right stick is drag-look
// and reads 0, so it is never pressed or released. The threshold is
// read by name (fix-4 rule: never dereference the dvar_s struct);
// 0.4 is the registered gpad_stick_pressed default.
static bool IOS_StickDown(float value, GamePadStickDir dir, float threshold)
{
    return dir == GPAD_STICK_POS ? value > threshold : value < -threshold;
}

bool __cdecl GPad_IsStickPressed(int portIndex, GamePadStick stick, GamePadStickDir stickDir)
{
    if (portIndex != 0) return false;
    double t = Dvar_GetFloat("gpad_stick_pressed");
    float threshold = (t > 0.0) ? (float)t : 0.4f;
    float now = 0.0f, last = 0.0f;
    switch (stick) {
    case GPAD_LX: now = s_pad.moveX; last = s_pad.lastMoveX; break;
    case GPAD_LY: now = s_pad.moveY; last = s_pad.lastMoveY; break;
    case GPAD_RX: now = s_pad.lookX; last = s_pad.lastLookX; break;
    case GPAD_RY: now = s_pad.lookY; last = s_pad.lastLookY; break;
    default: return false;
    }
    return IOS_StickDown(now, stickDir, threshold)
        && !IOS_StickDown(last, stickDir, threshold);
}

bool __cdecl GPad_IsStickReleased(int portIndex, GamePadStick stick, GamePadStickDir stickDir)
{
    if (portIndex != 0) return false;
    double t = Dvar_GetFloat("gpad_stick_pressed");
    float threshold = (t > 0.0) ? (float)t : 0.4f;
    float now = 0.0f, last = 0.0f;
    switch (stick) {
    case GPAD_LX: now = s_pad.moveX; last = s_pad.lastMoveX; break;
    case GPAD_LY: now = s_pad.moveY; last = s_pad.lastMoveY; break;
    case GPAD_RX: now = s_pad.lookX; last = s_pad.lastLookX; break;
    case GPAD_RY: now = s_pad.lookY; last = s_pad.lastLookY; break;
    default: return false;
    }
    return !IOS_StickDown(now, stickDir, threshold)
        && IOS_StickDown(last, stickDir, threshold);
}
