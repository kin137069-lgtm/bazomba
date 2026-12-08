#pragma once
// ios_horizon.h -- Win32/Windows shims + DXVK platform glue for the iOS
// build of DXVK Sarek (MoltenVK/Metal). Mirrors src/nx/dxvk/sarek_horizon.h:
// same types and inline stubs, backed by the single UIKit window instead of
// Horizon's nwindow. Force-included (-include) into every DXVK Sarek source
// by cmake/dxvk-sarek-ios.cmake, and included by src/nx/dxvk/d3d9_bridge.cpp
// on iOS.
#include <windows.h>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <cwchar>
#include <thread>
#include <mutex>
#include <unistd.h>
#include <vulkan/vulkan_core.h>

// Types the Sarek sources use without qualifying them (libnx provided
// these on Switch).
using u32 = std::uint32_t;
using u64 = std::uint64_t;
using s32 = std::int32_t;

// libnx Result: 0 is success. The patched swapchain code checks
// R_FAILED(NX_DxvkSetSyncInterval(...)); on iOS the interval is fixed by
// the CAMetalLayer / MoltenVK present mode, so it always succeeds.
using Result = std::int32_t;
#define R_SUCCEEDED(res) ((res) == 0)
#define R_FAILED(res) ((res) != 0)

using HCURSOR = HANDLE;
using LPCSTR = const char *;
struct DEVMODEW {
    WORD dmSize;
    DWORD dmFields, dmBitsPerPel, dmPelsWidth, dmPelsHeight;
    DWORD dmDisplayFlags, dmDisplayFrequency, dmDisplayOrientation;
};
constexpr DWORD DM_PELSWIDTH=0x80000, DM_PELSHEIGHT=0x100000, DM_BITSPERPEL=0x40000;
constexpr DWORD DM_DISPLAYFREQUENCY=0x400000, DM_DISPLAYFLAGS=0x200000, DM_DISPLAYORIENTATION=0x80;
constexpr LONG GWL_STYLE=-16, GWL_EXSTYLE=-20;
constexpr DWORD WS_VISIBLE=0x10000000, WS_CAPTION=0xc00000, WS_THICKFRAME=0x40000;
constexpr DWORD WS_SYSMENU=0x80000, WS_MINIMIZEBOX=0x20000, WS_MAXIMIZEBOX=0x10000;
constexpr DWORD WS_EX_TOPMOST=8, WS_EX_WINDOWEDGE=0x100, WS_EX_CLIENTEDGE=0x200;
constexpr DWORD WS_OVERLAPPEDWINDOW=WS_CAPTION|WS_SYSMENU|WS_THICKFRAME|WS_MINIMIZEBOX|WS_MAXIMIZEBOX;
constexpr DWORD WS_EX_OVERLAPPEDWINDOW=WS_EX_WINDOWEDGE|WS_EX_CLIENTEDGE;
constexpr DWORD SWP_NOACTIVATE=0x10, SWP_NOZORDER=4, SWP_FRAMECHANGED=0x20, SWP_SHOWWINDOW=0x40;
#define HWND_TOPMOST reinterpret_cast<HWND>(intptr_t(-1))

static inline HMODULE LoadLibraryA(LPCSTR) { return nullptr; }
static inline HMODULE GetModuleHandleA(LPCSTR) { return nullptr; }
static inline HMODULE GetModuleHandleW(LPCWSTR) { return nullptr; }
static inline HMODULE GetModuleHandle(LPCSTR) { return nullptr; }
static inline void *GetProcAddress(HMODULE,LPCSTR) { return nullptr; }
static inline void FreeLibrary(HMODULE) {}
static inline BOOL CloseHandle(HANDLE) { return FALSE; }
// One window on iOS: every HWND the engine hands DXVK is that window
// (the engine's CreateWindowExA shim returns a dummy handle; see
// src/ios/compat/windows.h). NULL included: R_SetWndParms leaves hwnd 0
// until the window is created.
static inline BOOL IsWindow(HWND) { return TRUE; }
// Render size (812x375 panel size, src/ios/ios_display.cpp).
extern "C" void IOS_DisplayRenderSize(int *width, int *height);
// fix-17 (adaptive screen): real screen size in landscape points
// (src/ios/ios_main.mm).
extern "C" void IOS_ScreenSize(int *width, int *height);
static inline BOOL GetWindowRect(HWND,RECT *r) {
    int w = 812, h = 375;
    IOS_DisplayRenderSize(&w, &h);
    *r={0,0,LONG(w),LONG(h)}; return TRUE;
}
static inline BOOL ClientToScreen(HWND,POINT*) { return TRUE; }
static inline LONG GetWindowLongW(HWND,int index) { return index==GWL_STYLE ? WS_VISIBLE : 0; }
static inline LONG SetWindowLongW(HWND,int,LONG value) { return value; }
static inline BOOL SetWindowPos(HWND w,HWND,int,int,int,int,UINT) { return IsWindow(w); }
inline POINT iosSarekCursor{};
static inline BOOL GetCursorPos(POINT *p) { *p=iosSarekCursor; return TRUE; }
static inline BOOL SetCursorPos(int x,int y) { iosSarekCursor={x,y}; return TRUE; }
static inline HCURSOR SetCursor(HCURSOR) { return nullptr; }
static inline void Sleep(DWORD ms) { usleep(useconds_t(ms)*1000); }

// The game's CAMetalLayer (BO1View's layer, src/ios/ios_main.mm): the
// MoltenVK surface target. NULL until the view exists.
extern "C" void *IOS_MetalLayer(void);

// The game's window handle (src/ios/ios_winuser.cpp): the HWND DXVK's
// presenter uses. The generated D3D9 forwarders call this in CreateDevice
// and Reset (see tools/nx/gen-d3d9-bridge.py, platform 'ios').
extern "C" void *IOS_GameWindow(void);

// Present-rate control: fixed by the layer / MoltenVK present mode.
extern "C" Result NX_DxvkSetSyncInterval(uint32_t syncInterval);
extern "C" const VkAllocationCallbacks *NX_DxvkDeviceAllocator(void);
