// ios_display.cpp — see ios_display.h.
#include "ios_display.h"

// fix-16 (resolution): the render size is no longer hardcoded. The
// DXVK horizon layer sizes the swapchain from IOS_DisplayRenderSize,
// so a hardcoded 812x375 meant the Sharp toggle (r_mode 1624x750)
// did NOTHING — the game always rendered at 812x375 and the picture
// was upscaled 3x to the screen, which is why it looked pixelated.
// The size is set once at launch from BO1Resolution (ios_main.mm)
// and defaults to Native 812x375.
static int s_renderWidth = 812;
static int s_renderHeight = 375;

void IOS_SetRenderSize(int width, int height) {
    if (width > 0) s_renderWidth = width;
    if (height > 0) s_renderHeight = height;
}

void IOS_DisplayInit(void) {}
extern "C" void IOS_DisplayRenderSize(int *width, int *height) {
    if (width) *width = s_renderWidth;
    if (height) *height = s_renderHeight;
}
int IOS_DisplayRefreshRate(void) { return 60; }
