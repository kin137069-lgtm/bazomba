#pragma once
// ios_display.h — render size for iOS (mirrors src/nx/nx_display.h).
// The renderer draws at 960x540 (2 GB RAM preset); the CAMetalLayer
// upscales to the panel. 30 fps cap, VSync on.
void IOS_DisplayInit(void);
void IOS_DisplayRenderSize(int *width, int *height);
int IOS_DisplayRefreshRate(void);
