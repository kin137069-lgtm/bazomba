#pragma once
// ios_display.h — render size for iOS (mirrors src/nx/nx_display.h).
// The renderer draws at 812x375 (the panel's own size, so the
// backbuffer and the swapchain match 1:1, no scaling). 30 fps cap, VSync on.
//
// IOS_DisplayRenderSize is extern "C": the DXVK horizon layer
// (src/ios/dxvk/ios_horizon.h) declares it that way, so a C++-linkage
// definition here leaves its references undefined.
void IOS_DisplayInit(void);
extern "C" void IOS_DisplayRenderSize(int *width, int *height);
int IOS_DisplayRefreshRate(void);
