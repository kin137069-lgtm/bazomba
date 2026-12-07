#pragma once
// ios_display.h — render size for iOS (mirrors src/nx/nx_display.h).
// The renderer draws at the panel's own size by default (812x375, so
// the backbuffer and the swapchain match 1:1, no scaling). Sharp
// (1624x750) renders 2x in each dimension for a sharper picture —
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
void IOS_DisplayInit(void);
void IOS_SetRenderSize(int width, int height);
extern "C" void IOS_DisplayRenderSize(int *width, int *height);
int IOS_DisplayRefreshRate(void);
