// ios_horizon.cpp -- DXVK window-system integration for iOS.
// Mirrors src/nx/dxvk/sarek_horizon.cpp: same dxvk::wsi interface, backed by
// the UIKit view (812x375 render target, CAMetalLayer) and MoltenVK's
// VK_EXT_metal_surface instead of Horizon's VI surface.
#include "ios_horizon.h"
#include "util/util_shared_res.h"
#include "wsi/wsi_platform.h"
#include <vulkan/vulkan.h>
#include <iterator>

extern "C" VkResult IOS_SarekCreateSurface(VkInstance instance, VkSurfaceKHR *surface) {
    auto create = reinterpret_cast<PFN_vkCreateMetalSurfaceEXT>(
        vkGetInstanceProcAddr(instance, "vkCreateMetalSurfaceEXT"));
    if (!create) return VK_ERROR_EXTENSION_NOT_PRESENT;
    void *layer = IOS_MetalLayer();
    if (!layer) return VK_ERROR_INITIALIZATION_FAILED;
    VkMetalSurfaceCreateInfoEXT info{ VK_STRUCTURE_TYPE_METAL_SURFACE_CREATE_INFO_EXT };
    info.pLayer = layer;
    return create(instance, &info, nullptr, surface);
}

extern "C" Result NX_DxvkSetSyncInterval(uint32_t) {
    // VSync is fixed by the CAMetalLayer / MoltenVK present mode (FIFO).
    return 0;
}

namespace dxvk {
HANDLE openKmtHandle(HANDLE) { return INVALID_HANDLE_VALUE; }
bool setSharedMetadata(HANDLE,void*,uint32_t) { return false; }
bool getSharedMetadata(HANDLE,void*,uint32_t,uint32_t*) { return false; }
}

namespace dxvk::wsi {
void init() {}
void quit() {}

HMONITOR getDefaultMonitor() { return reinterpret_cast<HMONITOR>(1); }
HMONITOR enumMonitors(uint32_t index) { return index == 0 ? getDefaultMonitor() : nullptr; }

bool getDisplayName(HMONITOR monitor, WCHAR (&name)[32])
{
    if (!monitor)
        return false;
    std::wcscpy(name, L"iPhone");
    return true;
}

bool getDesktopCoordinates(HMONITOR monitor, RECT *rect)
{
    return monitor && GetWindowRect(nullptr, rect);
}

void getWindowSize(HWND, uint32_t *width, uint32_t *height)
{
    int w = 812, h = 375;
    IOS_DisplayRenderSize(&w, &h);
    if (width) *width = uint32_t(w);
    if (height) *height = uint32_t(h);
}

// The render target's own mode comes last.
// fix-16 (resolution): 1624x750 (Sharp) is listed so the display
// enumeration includes it, matching EnumDisplaySettingsA.
// Sharp2: 2436x1125 (3x Native) is listed too so the enumeration
// includes it — the screen's physical pixel resolution on the 11 Pro.
// fix-17 (adaptive screen): the table also carries the REAL screen size
// and its 2x (Sharp on that phone) and 3x (Sharp2), so the mode always
// matches on any phone. On the 11 Pro these duplicate the 812x375 /
// 1624x750 / 2436x1125 entries.
static const WsiMode s_baseModes[] = {
    {1280, 720, {60, 1}, 32, false},
    {812, 375, {60, 1}, 32, false},
    {1624, 750, {60, 1}, 32, false},
    {2436, 1125, {60, 1}, 32, false},
};

static uint32_t s_displayModeCount(void)
{
    int scrW = 812, scrH = 375;
    IOS_ScreenSize(&scrW, &scrH);
    uint32_t n = std::size(s_baseModes);
    if (scrW != 812 || scrH != 375) n += 3; // screen + 2x Sharp + 3x Sharp2
    return n;
}

bool getDisplayMode(HMONITOR monitor, uint32_t index, WsiMode *mode)
{
    if (!monitor || index >= s_displayModeCount())
        return false;
    if (index < std::size(s_baseModes)) {
        *mode = s_baseModes[index];
        return true;
    }
    int scrW = 812, scrH = 375;
    IOS_ScreenSize(&scrW, &scrH);
    if (index == std::size(s_baseModes)) {
        mode->width = (uint32_t)scrW;
        mode->height = (uint32_t)scrH;
    } else if (index == std::size(s_baseModes) + 1) {
        mode->width = (uint32_t)(scrW * 2);
        mode->height = (uint32_t)(scrH * 2);
    } else {
        mode->width = (uint32_t)(scrW * 3);
        mode->height = (uint32_t)(scrH * 3);
    }
    mode->refreshRate = {60, 1};
    mode->bitsPerPixel = 32;
    mode->interlaced = false;
    return true;
}

bool getCurrentDisplayMode(HMONITOR monitor, WsiMode *mode)
{
    if (!getDisplayMode(monitor, s_displayModeCount() - 1, mode))
        return false;
    getWindowSize(nullptr, &mode->width, &mode->height);
    return true;
}

// UIKit owns the display mode and the window. D3D9 renders at its
// configured back-buffer size and the Vulkan swap chain handles scaling.
void resizeWindow(HWND, DxvkWindowState *, uint32_t, uint32_t) {}
void saveWindowState(HWND, DxvkWindowState *, bool) {}
void restoreWindowState(HWND, DxvkWindowState *, bool) {}
bool setWindowMode(HMONITOR monitor, HWND, DxvkWindowState *, const WsiMode &) { return monitor != nullptr; }
bool enterFullscreenMode(HMONITOR monitor, HWND window, DxvkWindowState *, bool) { return monitor && isWindow(window); }
bool leaveFullscreenMode(HWND window, DxvkWindowState *) { return isWindow(window); }
bool restoreDisplayMode() { return true; }
HMONITOR getWindowMonitor(HWND window) { return isWindow(window) ? getDefaultMonitor() : nullptr; }
bool isWindow(HWND window) { return IsWindow(window); }
bool isMinimized(HWND) { return false; }
bool isOccluded(HWND) { return false; }
void updateFullscreenWindow(HMONITOR, HWND, bool) {}

VkResult createSurface(HWND, PFN_vkGetInstanceProcAddr, VkInstance instance, VkSurfaceKHR *surface)
{
    return IOS_SarekCreateSurface(instance, surface);
}
}
