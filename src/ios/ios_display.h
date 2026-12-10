#pragma once
// ios_display.h — render size for iOS (mirrors src/nx/nx_display.h).
// The renderer draws at the panel's own size by default (812x375, so
// the backbuffer and the swapchain match 1:1, no scaling). Sharp
// (1624x750) renders 2x in each dimension for a sharper picture,
// Sharp2 (2436x1125) renders 3x — the screen's physical pixel
// resolution, 1:1 with the display. Both need the mode in the display
// tables (ios_winuser.cpp, ios_horizon.cpp, metal_factory.mm) or the
// engine falls back, and GetMonitorInfoA must report physical pixels
// or the windowed-mode clamp (R_SetWndParms) forces 812x375.
// the DXVK swapchain follows IOS_DisplayRenderSize, so the size must
// be set here, not just in r_mode (r_mode alone did nothing: the
// horizon layer hardcoded 812x375). 30 fps cap, VSync on.
//
// IOS_DisplayRenderSize is extern "C": the DXVK horizon layer
// (src/ios/dxvk/ios_horizon.h) declares it that way, so a C++-linkage
// definition here leaves its references undefined.
// fix-16: IOS_SetRenderSize is called once at launch from ios_main.mm
// (BO1Resolution). The size is latched before DXVK creates the
// swapchain, so it applies on the next launch, like r_mode.
// fix-17 (adaptive screen): IOS_ScreenSize returns the REAL screen size
// in landscape points (width = long edge, height = short edge), read
// from UIScreen at launch. The app launches in portrait, so the bounds
// are portrait — the landscape size is (max, min). Implemented in
// ios_main.mm (UIKit lives there); used by the window/monitor code and
// the render-size setup so the IPA adapts to whatever phone it is on
// (11 Pro 812x375, iPhone 14 844x390, …) with no manual setting.
extern "C" void IOS_ScreenSize(int *width, int *height);
extern "C" double IOS_ScreenScale(void); // Sharp fix: Retina scale (3.0 on the 11 Pro) for physical-pixel monitor size
void IOS_DisplayInit(void);
void IOS_SetRenderSize(int width, int height);
extern "C" void IOS_DisplayRenderSize(int *width, int *height);
int IOS_DisplayRefreshRate(void);
