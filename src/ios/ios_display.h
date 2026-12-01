#pragma once
// ios_display.h — render size for iOS (mirrors src/nx/nx_display.h).
// The renderer draws at 960x540 (2 GB RAM preset); the CAMetalLayer
// upscales to the panel. 30 fps cap, VSync on.
//
// IOS_DisplayRenderSize is extern "C": the DXVK horizon layer
// (src/ios/dxvk/ios_horizon.h) declares it that way, so a C++-linkage
// definition here leaves its references undefined.
void IOS_DisplayInit(void);
extern "C" void IOS_DisplayRenderSize(int *width, int *height);
int IOS_DisplayRefreshRate(void);
