// ios_display.cpp — see ios_display.h.
#include "ios_display.h"

void IOS_DisplayInit(void) {}
extern "C" void IOS_DisplayRenderSize(int *width, int *height) {
    if (width) *width = 812;
    if (height) *height = 375;
}
int IOS_DisplayRefreshRate(void) { return 60; }
