// ios_input.cpp — mouse/input shims for iOS, replacing win32/win_input.cpp.
//
// The engine calls IN_MouseMove() every frame (win_input.h). On iOS there
// is no Win32 mouse: the drag-look deltas come from ios_touch.cpp.
// This file provides IN_MouseMove plus the IN_ActivateMouse family as
// no-ops / touch-backed stubs so the engine links and the menu/game
// keep polling input the same way they do on PC/Switch.
//
// fix-10: IN_MouseMove now FEEDS the view-stick deltas into the engine
// via CL_MouseEvent(x, y, dx, dy) (src/client_mp/cl_input_mp.h:82) —
// the view look. Before fix-10 it called IOS_PollMouseDelta and then
// DISCARDED the result ((void)dx; (void)dy), a TODO "wire into
// mouseDeltaX/mouseDeltaY in the next iteration" that was never done —
// that is why the view stick never turned. Now the deltas reach the
// engine every frame, so a held view-stick deflection keeps turning.
// The XInput path (ios_xinput.cpp) already carries move + buttons.
#include "ios_touch.h"

// Engine mouse event (src/client_mp/cl_input_mp.h:82, C++ linkage like
// the other IN_* functions here). x/y are the cursor position (no
// cursor on iOS, so 0,0); dx/dy are the look deltas in pixels.
int CL_MouseEvent(int x, int y, int dx, int dy);

// Provided by the engine (win_input.h / win_local.h) — declared here to
// avoid pulling the whole Win32 header set into the iOS build.
static long s_sentDxTotal = 0, s_sentDyTotal = 0;
extern "C" void IOS_SentMouseTotals(long *dx, long *dy) { *dx = s_sentDxTotal; *dy = s_sentDyTotal; }
extern "C" void IN_MouseMove(void) {
    float dx = 0, dy = 0;
    if (IOS_PollMouseDelta(&dx, &dy)) {
        // FIXALL item17: carry fractional remainders. (int)dx discarded
        // <1pt/frame every poll, so a slow menu drag moved nothing.
        static float remX = 0, remY = 0;
        float tx = remX + dx, ty = remY + dy;
        int ix = (int)tx, iy = (int)ty;
        remX = tx - (float)ix; remY = ty - (float)iy;
        if (ix || iy) { s_sentDxTotal += ix; s_sentDyTotal += iy; CL_MouseEvent(0, 0, ix, iy); }
    }
}

extern "C" void IOS_GPadUpdate(void);
extern "C" void IN_GamepadsMove(void) { IOS_GPadUpdate(); }
extern "C" void IN_ActivateMouse(int /*force*/) {}
extern "C" void IN_DeactivateMouse(void) {}
extern "C" void IN_DeactivateWin32Mouse(void) {}

// fix-10 (link run 47714419998): IN_ShowSystemCursor is declared in
// win32/win_input.h as __cdecl (C++ linkage) and called by the engine's
// CL_MouseEvent / CL_ShowSystemCursor (cl_input_mp.cpp). win_input.cpp
// is excluded on iOS, so no definition exists — and before fix-10 it
// never mattered because CL_MouseEvent was dead-stripped (IN_MouseMove
// discarded the deltas). Now that IN_MouseMove feeds CL_MouseEvent, the
// stub is required. C++ linkage on purpose (see the note below about
// link run 46591905205): an extern "C" definition would leave the
// engine's C++ reference undefined. No-op: there is no system cursor
// on a touchscreen.
void IN_ShowSystemCursor(bool /*show*/) {}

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

// fix-16 (link run 47858836432): IN_Activate was never defined on iOS —
// win32/win_input.cpp is excluded and this file only stubbed
// IN_ActivateMouse. Windows original (win_input.cpp:232): set
// in_appactive and (de)activate the mouse; both mouse calls are no-ops
// on iOS, so this is just the flag (IN_Frame reads it every frame).
// C++ linkage on purpose (win_input.h declares it __cdecl, see the
// NOTE above).
void IN_Activate(int active)
{
    in_appactive = active;
    if (active)
        IN_ActivateMouse(1);
    else
        IN_DeactivateMouse();
}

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
