// ios_gamecontroller.mm — physical controller bridge (fix-28).
//
// The engine's gamepad layer (GPad_Check / XInputGetState) is fully wired
// on iOS; the touch buttons feed it today. This file bridges Apple's
// GameController framework into that same XInput state, so an MFi, Xbox
// or PlayStation controller drives the game with no engine changes:
// left stick moves, right stick aims (the engine already translates it),
// triggers fire/aim, buttons map to the same XInput bits the touch
// buttons use (buttons_default.cfg binds them). Touch and controller
// merge — both work at once; a centered stick contributes nothing, so
// touch drag-look is unaffected when no controller is connected.
// Rumble is not wired (XInputSetState stays a no-op); input only.
#import <GameController/GameController.h>
#import <Foundation/Foundation.h>
#include "ios_gamecontroller.h"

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

static float GCDeadZone(float v) {
    // Small dead zone so a resting stick does not drift the player.
    if (v > -0.12f && v < 0.12f) return 0.0f;
    return v;
}

extern "C" int IOS_GameControllerState(unsigned short *buttons, float *lx, float *ly, float *rx, float *ry, unsigned char *lt, unsigned char *rt) {
    if (!buttons || !lx || !ly || !rx || !ry || !lt || !rt) return 0;
    *buttons = 0; *lx = 0; *ly = 0; *rx = 0; *ry = 0; *lt = 0; *rt = 0;
    NSArray<GCController *> *controllers = [GCController controllers];
    GCExtendedGamepad *pad = nil;
    for (GCController *c in controllers) {
        if (c.extendedGamepad) { pad = c.extendedGamepad; break; }
    }
    if (!pad) return 0;
    unsigned short b = 0;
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
    *buttons = b;
    *lx = GCDeadZone(pad.leftThumbstick.xAxis.value);
    *ly = GCDeadZone(pad.leftThumbstick.yAxis.value);
    *rx = GCDeadZone(pad.rightThumbstick.xAxis.value);
    *ry = GCDeadZone(pad.rightThumbstick.yAxis.value);
    *lt = (unsigned char)(pad.leftTrigger.value * 255.0f);
    *rt = (unsigned char)(pad.rightTrigger.value * 255.0f);
    return 1;
}
