// ios_display.cpp — see ios_display.h.
#include "ios_display.h"

void IOS_DisplayInit(void) {}
extern "C" void IOS_DisplayRenderSize(int *width, int *height) {
    if (width) *width = 960;
    if (height) *height = 540;
}
int IOS_DisplayRefreshRate(void) { return 60; }
