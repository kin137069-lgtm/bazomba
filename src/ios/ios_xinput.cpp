// ios_xinput.cpp — XInput over iOS touch, mirroring src/nx/nx_xinput.cpp.
//
// The game's existing gamepad layer (GPad_Check / XInputGetState) polls
// this. Touch supplies: left stick = move stick, buttons = on-screen
// buttons reported by the UIKit view. Right stick is NOT driven here —
// look is drag-look via IOS_PollMouseDelta (ios_input.cpp), so a still
// finger never keeps the aim moving.
#include "ios_touch.h"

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

extern "C" void IOS_MoveStick(float *x, float *y);
// Button flags, set by the UIKit view (ios_main.mm) via IOS_SetButtons.
static unsigned short s_touchButtons = 0;
extern "C" void IOS_SetButtons(unsigned short buttons) { s_touchButtons = buttons; }

extern "C" DWORD XInputGetState(DWORD /*userIndex*/, XINPUT_STATE *state) {
    if (!state) return 1; // ERROR_DEVICE_NOT_CONNECTED
    float mx = 0, my = 0;
    IOS_MoveStick(&mx, &my);
    state->dwPacketNumber = 0;
    state->Gamepad.wButtons = s_touchButtons;
    state->Gamepad.bLeftTrigger = 0;
    // FIRE: hold-to-fire — right trigger fully pulled while the FIRE
    // button is held, released the moment the finger lifts. The FIRE
    // finger is a separate touch, so move + drag-look keep working
    // while firing.
    state->Gamepad.bRightTrigger = IOS_FireHeld() ? 255 : 0;
    state->Gamepad.sThumbLX = (SHORT)(mx * 32767.0f);
    state->Gamepad.sThumbLY = (SHORT)(my * 32767.0f);
    state->Gamepad.sThumbRX = 0;
    state->Gamepad.sThumbRY = 0;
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
