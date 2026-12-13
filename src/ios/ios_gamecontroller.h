// ios_gamecontroller.h — physical controller (MFi / Xbox / PlayStation)
// bridge into the XInput layer (ios_xinput.cpp).
#pragma once
#ifdef __cplusplus
extern "C" {
#endif
// Polls the first connected extended-gamepad controller. Returns 1 if a
// controller is connected and providing input, 0 otherwise. buttons is an
// XInput wButtons mask; lx/ly/rx/ry are -1..1 stick axes; lt/rt are 0..255
// trigger values. 172 CTRLPLUG: safe from any thread — reads an atomic snapshot refreshed on the main thread; returns 0 with no controller.
int IOS_GameControllerState(unsigned short *buttons, float *lx, float *ly, float *rx, float *ry, unsigned char *lt, unsigned char *rt);
#ifdef __cplusplus
}
#endif
