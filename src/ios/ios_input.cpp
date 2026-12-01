// ios_input.cpp — mouse/input shims for iOS, replacing win32/win_input.cpp.
//
// The engine calls IN_MouseMove() every frame (win_input.h). On iOS there
// is no Win32 mouse: the drag-look deltas come from ios_touch.cpp.
// This file provides IN_MouseMove plus the IN_ActivateMouse family as
// no-ops / touch-backed stubs so the engine links and the menu/game
// keep polling input the same way they do on PC/Switch.
//
// TODO (next iteration, after the first workflow build links): wire
// IOS_PollMouseDelta into the engine's mouse delta fields (in win_input.h:
// mouseDeltaX/mouseDeltaY via IN_MouseMove) instead of the stub below.
// The XInput path (ios_xinput.cpp) already carries move + buttons.
#include "ios_touch.h"

// Provided by the engine (win_input.h / win_local.h) — declared here to
// avoid pulling the whole Win32 header set into the iOS build.
extern "C" void IN_MouseMove(void) {
    float dx = 0, dy = 0;
    (void)IOS_PollMouseDelta(&dx, &dy);
    // The deltas are consumed by the gamepad/mouse bridge in ios_xinput.cpp
    // in the next iteration; for this first cut they are drained here so
    // a held finger cannot accumulate unbounded deltas.
    (void)dx; (void)dy;
}

extern "C" void IOS_GPadUpdate(void);
extern "C" void IN_GamepadsMove(void) { IOS_GPadUpdate(); }
extern "C" void IN_ActivateMouse(int /*force*/) {}
extern "C" void IN_DeactivateMouse(void) {}
extern "C" void IN_DeactivateWin32Mouse(void) {}

// win32/win_input.cpp replacements (that file is excluded on iOS).
// The app is always the foreground window on iOS; there is no system
// cursor, so IN_SetCursorPos is a no-op. IN_Frame mirrors the Switch
// branch of the Windows original: poll the touch mouse deltas and the
// gamepads while active. IN_Init is called from WinMain via Sys_Init, and
// it brings the gamepads up (GPad_InitAll registers the gpad_* dvars the
// engine reads directly).
//
// NOTE: these are defined with C++ linkage on purpose — win_input.h
// declares them __cdecl (C++), so an extern "C" definition here leaves
// the engine's references undefined (link run 46591905205).
int in_appactive = 1;

extern "C" bool IN_IsForegroundWindow(void) { return true; }

void GPad_InitAll();

extern "C" void IN_StartupGamepads(void) { GPad_InitAll(); }
extern "C" void IN_StartupMouse(void) {}
extern "C" void IN_Startup(void)
{
    IN_StartupMouse();
    IN_StartupGamepads();
}
void IN_Init(void) { IN_Startup(); }

void IN_Shutdown(void) { IN_DeactivateMouse(); }

void IN_SetCursorPos(unsigned int /*x*/, unsigned int /*y*/) {}

void IN_Frame(void)
{
    if (in_appactive && IN_IsForegroundWindow()) {
        IN_MouseMove();
        IN_GamepadsMove();
    }
}
