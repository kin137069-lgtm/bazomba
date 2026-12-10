// ios_winuser.cpp -- user32/gdi32/shell32 implementation for the iOS
// build. Ports src/nx/nx_winuser.cpp: there is no window system, window
// handles are a single fake window record, the message queue is always
// empty, and the registered wndproc is invoked directly for the
// window-lifecycle messages the game's bookkeeping depends on (WM_CREATE /
// WM_ACTIVATE / WM_SETFOCUS). Render target is the 812x375 panel size
// (cmake/ios.cmake); the CAMetalLayer shows it 1:1.
//
// Also provides the two small kernel32 helpers the window path needs:
// GetModuleHandleA (R_CreateWindow) and timeGetTime (GetMessageTime).
// The rest of kernel32 (threads, events, TLS, files) is a separate
// port; see the BO1 watch notes if the link reports them missing.
#include <windows.h>
#include "win32/win_wndproc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "ios_display.h" // fix-17: IOS_ScreenSize (adaptive screen)
#include <unistd.h>

// fix-17 (adaptive screen): the window/monitor size is the REAL screen
// size in landscape points, read from UIScreen via IOS_ScreenSize
// (ios_main.mm). 11 Pro = 812x375; a bigger phone gets its own size.
// The defaults (812x375) apply only if UIScreen is not ready yet.
static int IOS_ScreenW(void) { int w = 812, h = 375; IOS_ScreenSize(&w, &h); return w; }
static int IOS_ScreenH(void) { int w = 812, h = 375; IOS_ScreenSize(&w, &h); return h; }

// ===========================================================================
// window / class bookkeeping
// ===========================================================================
struct IosWindow {
    int x, y, w, h;
    WNDPROC proc;
    char title[128];
    bool inUse;
};

static IosWindow s_window; // the game creates exactly one real window
static WNDPROC s_classProc[8];
static char s_className[8][64];
static int s_classCount;
static HWND s_activeWindow;
static int s_cursorShow = 1;
static POINT s_cursorPos = { 480, 270 };

// The engine's window state (win32/win_wndproc.cpp is excluded on iOS);
// WinMain and the input layer read g_wv.hWnd / g_wv.activeApp.
WinVars_t g_wv = {};

static IosWindow *iosWnd(HWND w)
{
    return (IosWindow *)w == &s_window && s_window.inUse ? &s_window : NULL;
}

// The game's window handle, for DXVK's presenter (generated D3D9
// forwarders call this in CreateDevice/Reset; see ios_horizon.h).
extern "C" void *IOS_GameWindow(void) { return s_activeWindow; }

// Monotonic milliseconds since an arbitrary epoch (timeGetTime).
DWORD timeGetTime(void)
{
    struct timespec ts {};
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return DWORD(uint64_t(ts.tv_sec) * 1000ull + uint64_t(ts.tv_nsec) / 1000000ull);
}

static int s_dummyHandle;
HMODULE GetModuleHandleA(LPCSTR) { return (HMODULE)&s_dummyHandle; }

ATOM RegisterClassA(const WNDCLASSA *wc)
{
    if (s_classCount < 8 && wc) {
        s_classProc[s_classCount] = wc->lpfnWndProc;
        strncpy(s_className[s_classCount], wc->lpszClassName ? wc->lpszClassName : "", 63);
        s_classCount++;
    }
    return (ATOM)s_classCount;
}

ATOM RegisterClassExA(const WNDCLASSEXA *wc)
{
    if (s_classCount < 8 && wc) {
        s_classProc[s_classCount] = wc->lpfnWndProc;
        strncpy(s_className[s_classCount], wc->lpszClassName ? wc->lpszClassName : "", 63);
        s_classCount++;
    }
    return (ATOM)s_classCount;
}

BOOL UnregisterClassA(LPCSTR, HINSTANCE) { return TRUE; }

HWND CreateWindowExA(DWORD, LPCSTR className, LPCSTR windowName, DWORD,
                     int x, int y, int w, int h, HWND, HMENU, HINSTANCE, LPVOID)
{
    s_window.inUse = true;
    s_window.x = x;
    s_window.y = y;
    s_window.w = w > 0 ? w : IOS_ScreenW();
    s_window.h = h > 0 ? h : IOS_ScreenH();
    s_window.proc = NULL;
    strncpy(s_window.title, windowName ? windowName : "", sizeof(s_window.title) - 1);
    for (int i = 0; i < s_classCount; ++i) {
        if (className && !strcmp(s_className[i], className)) {
            s_window.proc = s_classProc[i];
            break;
        }
    }
    HWND hwnd = (HWND)&s_window;
    s_activeWindow = hwnd;
    // replay the lifecycle messages the game's wndproc bookkeeping expects
    if (s_window.proc) {
        s_window.proc(hwnd, WM_CREATE, 0, 0);
        s_window.proc(hwnd, WM_ACTIVATE, WA_ACTIVE, 0);
        s_window.proc(hwnd, WM_SETFOCUS, 0, 0);
    }
    return hwnd;
}

BOOL DestroyWindow(HWND wnd)
{
    IosWindow *w = iosWnd(wnd);
    if (w) {
        if (w->proc) w->proc(wnd, WM_DESTROY, 0, 0);
        w->inUse = false;
        s_activeWindow = NULL;
    }
    return TRUE;
}

BOOL ShowWindow(HWND, int) { return TRUE; }
BOOL UpdateWindow(HWND) { return TRUE; }
BOOL CloseWindow(HWND) { return TRUE; }

BOOL MoveWindow(HWND wnd, int x, int y, int w, int h, BOOL)
{
    IosWindow *win = iosWnd(wnd);
    if (win) {
        win->x = x;
        win->y = y;
        win->w = w;
        win->h = h;
    }
    return TRUE;
}

BOOL SetWindowPos(HWND wnd, HWND, int x, int y, int w, int h, UINT flags)
{
    IosWindow *win = iosWnd(wnd);
    if (win) {
        if (!(flags & SWP_NOMOVE)) {
            win->x = x;
            win->y = y;
        }
        if (!(flags & SWP_NOSIZE) && w > 0 && h > 0) {
            win->w = w;
            win->h = h;
        }
    }
    return TRUE;
}

BOOL GetWindowRect(HWND wnd, LPRECT rect)
{
    IosWindow *w = iosWnd(wnd);
    rect->left = w ? w->x : 0;
    rect->top = w ? w->y : 0;
    rect->right = rect->left + (w ? w->w : IOS_ScreenW());
    rect->bottom = rect->top + (w ? w->h : IOS_ScreenH());
    return TRUE;
}

BOOL GetClientRect(HWND wnd, LPRECT rect)
{
    IosWindow *w = iosWnd(wnd);
    rect->left = 0;
    rect->top = 0;
    rect->right = w ? w->w : IOS_ScreenW();
    rect->bottom = w ? w->h : IOS_ScreenH();
    return TRUE;
}

BOOL AdjustWindowRect(LPRECT, DWORD, BOOL) { return TRUE; }
BOOL AdjustWindowRectEx(LPRECT, DWORD, BOOL, DWORD) { return TRUE; }
LONG GetWindowLongA(HWND, int) { return 0; }
LONG SetWindowLongA(HWND, int, LONG value) { return value; }
LONG_PTR GetWindowLongPtrA(HWND, int) { return 0; }
LONG_PTR SetWindowLongPtrA(HWND, int, LONG_PTR value) { return value; }

BOOL SetWindowTextA(HWND wnd, LPCSTR text)
{
    IosWindow *w = iosWnd(wnd);
    if (w && text)
        strncpy(w->title, text, sizeof(w->title) - 1);
    return TRUE;
}

int GetWindowTextA(HWND wnd, LPSTR text, int maxCount)
{
    IosWindow *w = iosWnd(wnd);
    if (!w || !text || maxCount <= 0) return 0;
    strncpy(text, w->title, (size_t)maxCount - 1);
    text[maxCount - 1] = 0;
    return (int)strlen(text);
}

HWND SetFocus(HWND wnd) { HWND prev = s_activeWindow; s_activeWindow = wnd; return prev; }
HWND GetFocus(void) { return s_activeWindow; }
HWND GetActiveWindow(void) { return s_activeWindow; }
HWND SetActiveWindow(HWND wnd) { HWND prev = s_activeWindow; s_activeWindow = wnd; return prev; }
HWND GetForegroundWindow(void) { return s_activeWindow; }
BOOL SetForegroundWindow(HWND) { return TRUE; }
HWND GetDesktopWindow(void) { return (HWND)&s_window; }
BOOL IsWindow(HWND wnd) { return iosWnd(wnd) != NULL; }
BOOL IsIconic(HWND) { return FALSE; }
BOOL BringWindowToTop(HWND) { return TRUE; }
BOOL EnableWindow(HWND, BOOL) { return TRUE; }
BOOL FlashWindow(HWND, BOOL) { return TRUE; }
HDC GetDC(HWND) { return (HDC)(uintptr_t)1; }
int ReleaseDC(HWND, HDC) { return 1; }
BOOL InvalidateRect(HWND, const RECT *, BOOL) { return TRUE; }
BOOL EnumThreadWindows(DWORD, WNDENUMPROC, LPARAM) { return TRUE; }
LRESULT CallWindowProcA(WNDPROC prev, HWND wnd, UINT msg, WPARAM wp, LPARAM lp)
{
    return prev ? prev(wnd, msg, wp, lp) : 0;
}

// ===========================================================================
// message pump: no messages ever arrive; GetMessage reports WM_QUIT so any
// modal Windows-style loop (Sys_Error) falls through and exits.
// ===========================================================================
BOOL PeekMessageA(LPMSG msg, HWND, UINT, UINT, UINT)
{
    if (msg) memset(msg, 0, sizeof(*msg));
    return FALSE;
}

BOOL GetMessageA(LPMSG msg, HWND, UINT, UINT)
{
    if (msg) memset(msg, 0, sizeof(*msg));
    usleep(10000); // 10ms; avoid a hot spin if called in a loop
    return FALSE;  // "WM_QUIT"
}

BOOL TranslateMessage(const MSG *) { return FALSE; }
LRESULT DispatchMessageA(const MSG *) { return 0; }
BOOL PostMessageA(HWND wnd, UINT msg, WPARAM wp, LPARAM lp)
{
    IosWindow *w = iosWnd(wnd);
    if (w && w->proc)
        w->proc(wnd, msg, wp, lp);
    return TRUE;
}
LRESULT SendMessageA(HWND wnd, UINT msg, WPARAM wp, LPARAM lp)
{
    IosWindow *w = iosWnd(wnd);
    return (w && w->proc) ? w->proc(wnd, msg, wp, lp) : 0;
}
void PostQuitMessage(int) {}
LRESULT DefWindowProcA(HWND, UINT, WPARAM, LPARAM) { return 0; }
DWORD GetMessageTime(void) { return timeGetTime(); }

// ===========================================================================
// cursor / keyboard
// ===========================================================================
int ShowCursor(BOOL show)
{
    s_cursorShow += show ? 1 : -1;
    return s_cursorShow;
}
HCURSOR SetCursor(HCURSOR cur) { return cur; }
HCURSOR GetCursor(void) { return NULL; }
HCURSOR LoadCursorA(HINSTANCE, LPCSTR) { return (HCURSOR)(uintptr_t)1; }
HICON LoadIconA(HINSTANCE, LPCSTR) { return (HICON)(uintptr_t)1; }
BOOL GetCursorPos(LPPOINT pt)
{
    if (pt) *pt = s_cursorPos;
    return TRUE;
}
BOOL SetCursorPos(int x, int y)
{
    s_cursorPos.x = x;
    s_cursorPos.y = y;
    return TRUE;
}
BOOL ClipCursor(const RECT *) { return TRUE; }
BOOL ScreenToClient(HWND, LPPOINT) { return TRUE; }
BOOL ClientToScreen(HWND, LPPOINT) { return TRUE; }
HWND SetCapture(HWND wnd) { return wnd; }
BOOL ReleaseCapture(void) { return TRUE; }

SHORT GetKeyState(int) { return 0; }
SHORT GetAsyncKeyState(int) { return 0; }
BOOL GetKeyboardState(PBYTE state)
{
    if (state) memset(state, 0, 256);
    return TRUE;
}
UINT MapVirtualKeyA(UINT, UINT) { return 0; }
int GetKeyNameTextA(LONG, LPSTR str, int size)
{
    if (str && size > 0) str[0] = 0;
    return 0;
}
HKL GetKeyboardLayout(DWORD) { return (HKL)(uintptr_t)0x409; }
HHOOK SetWindowsHookExA(int, HOOKPROC, HINSTANCE, DWORD) { return NULL; }
BOOL UnhookWindowsHookEx(HHOOK) { return TRUE; }
LRESULT CallNextHookEx(HHOOK, int, WPARAM, LPARAM) { return 0; }

// ===========================================================================
// system metrics / monitors / display
// ===========================================================================
int GetSystemMetrics(int index)
{
    switch (index) {
    case SM_CXSCREEN: return IOS_ScreenW();
    case SM_CYSCREEN: return IOS_ScreenH();
    default: return 0; // includes SM_REMOTESESSION
    }
}

BOOL SystemParametersInfoA(UINT, UINT, PVOID, UINT) { return TRUE; }
HGDIOBJ GetStockObject(int) { return (HGDIOBJ)(uintptr_t)1; }

int GetDeviceCaps(HDC, int index)
{
    switch (index) {
    case HORZRES: return IOS_ScreenW();
    case VERTRES: return IOS_ScreenH();
    case BITSPIXEL: return 32;
    default: return 0;
    }
}

BOOL SetDeviceGammaRamp(HDC, LPVOID) { return TRUE; }
BOOL GetDeviceGammaRamp(HDC, LPVOID) { return FALSE; }

HMONITOR MonitorFromWindow(HWND, DWORD) { return (HMONITOR)(uintptr_t)1; }
HMONITOR MonitorFromPoint(POINT, DWORD) { return (HMONITOR)(uintptr_t)1; }

BOOL GetMonitorInfoA(HMONITOR, LPMONITORINFO info)
{
    if (info) {
        // Sharp fix (points vs pixels): the engine's windowed-mode clamp
        // (R_SetWndParms, r_init.cpp) treats the monitor size as the
        // native PIXEL resolution — if the requested r_mode exceeds it,
        // the engine clamps display back to native. Reporting iOS points
        // (812x375) made it clamp Sharp (1624x750), Balanced (1218x562)
        // and Sharp2 back to 812x375, so every resolution setting was
        // dead on Metal (RESOLVED_SCENE stayed 812x375, upscaled 3x by
        // the compositor = blurry). Report PHYSICAL pixels instead
        // (points x Retina scale: 2436x1125 on the 11 Pro) so the clamp
        // allows Sharp, Balanced and Sharp2. Window/monitor geometry
        // elsewhere (GetSystemMetrics, EnumDisplayMonitors, R_CreateWindow)
        // stays in points — UIKit coordinates — only this monitor-size
        // query is pixels, because that is what the engine's clamp reads.
        double scale = IOS_ScreenScale();
        int w = (int)(IOS_ScreenW() * scale + 0.5);
        int h = (int)(IOS_ScreenH() * scale + 0.5);
        info->rcMonitor.left = 0;
        info->rcMonitor.top = 0;
        info->rcMonitor.right = w;
        info->rcMonitor.bottom = h;
        info->rcWork = info->rcMonitor;
        info->dwFlags = 1; // MONITORINFOF_PRIMARY
    }
    return TRUE;
}

BOOL EnumDisplayMonitors(HDC, const RECT *, MONITORENUMPROC proc, LPARAM data)
{
    if (proc) {
        RECT r = { 0, 0, IOS_ScreenW(), IOS_ScreenH() };
        proc((HMONITOR)(uintptr_t)1, NULL, &r, data);
    }
    return TRUE;
}

LONG ChangeDisplaySettingsA(LPDEVMODEA, DWORD) { return DISP_CHANGE_SUCCESSFUL; }

BOOL EnumDisplaySettingsA(LPCSTR, DWORD modeNum, LPDEVMODEA devMode)
{
    // fix-16 (resolution): 1624x750 is in the table so r_mode
    // "1624x750" (Sharp) is a valid enum value. Without it the
    // engine could not match Sharp and fell back, so the Sharp toggle
    // did nothing. 1624x750 is 2x Native in each dimension (same
    // 2.16:1 aspect as the iPhone 11 Pro screen).
    // Sharp2: 2436x1125 (3x Native) is in the table too so r_mode
    // "2436x1125" is a valid enum value — the screen's physical pixel
    // resolution on the 11 Pro, 1:1 with the display.
    // fix-17 (adaptive screen): the table also carries the REAL screen
    // size and its 2x (Sharp on that phone) and 3x (Sharp2), so r_mode
    // always matches on any phone. On the 11 Pro these duplicate the
    // 812x375 / 1624x750 / 2436x1125 entries and are skipped.
    static const int baseModes[][3] = { { 1280, 720, 60 }, { 1920, 1080, 60 }, { 812, 375, 60 }, { 1624, 750, 60 }, { 2436, 1125, 60 } };
    int modes[8][3];
    int count = 0;
    for (int i = 0; i < 5; ++i) { modes[count][0] = baseModes[i][0]; modes[count][1] = baseModes[i][1]; modes[count][2] = baseModes[i][2]; ++count; }
    int scrW = IOS_ScreenW(), scrH = IOS_ScreenH();
    int extra[3][2] = { { scrW, scrH }, { scrW * 2, scrH * 2 }, { scrW * 3, scrH * 3 } };
    for (int i = 0; i < 3; ++i) {
        int dup = 0;
        for (int j = 0; j < count; ++j)
            if (modes[j][0] == extra[i][0] && modes[j][1] == extra[i][1]) dup = 1;
        if (!dup && count < 8) { modes[count][0] = extra[i][0]; modes[count][1] = extra[i][1]; modes[count][2] = 60; ++count; }
    }
    if (modeNum >= (DWORD)count || !devMode) return FALSE;
    memset(devMode, 0, sizeof(*devMode));
    devMode->dmPelsWidth = (DWORD)modes[modeNum][0];
    devMode->dmPelsHeight = (DWORD)modes[modeNum][1];
    devMode->dmDisplayFrequency = (DWORD)modes[modeNum][2];
    devMode->dmBitsPerPel = 32;
    return TRUE;
}

// ===========================================================================
// gdi objects
// ===========================================================================
HBRUSH CreateSolidBrush(COLORREF) { return (HBRUSH)(uintptr_t)1; }
HFONT CreateFontA(int, int, int, int, int, DWORD, DWORD, DWORD, DWORD,
                  DWORD, DWORD, DWORD, DWORD, LPCSTR)
{
    return (HFONT)(uintptr_t)1;
}
BOOL DeleteObject(HGDIOBJ) { return TRUE; }
HANDLE LoadImageA(HINSTANCE, LPCSTR, UINT, int, int, UINT) { return NULL; }

// ===========================================================================
// dialogs / clipboard / shell / misc
// ===========================================================================
int MessageBoxA(HWND, LPCSTR text, LPCSTR caption, UINT type)
{
    fprintf(stderr, "[MessageBox] %s: %s\n", caption ? caption : "", text ? text : "");
    // There is nobody to click a button, so always answer affirmatively.
    // Several prompts ("low memory -- run anyway?") exit the process on a
    // negative answer, so IDNO here would silently kill the game.
    switch (type & 0xF) {
    case 3: // MB_YESNOCANCEL
    case 4: // MB_YESNO
        return IDYES;
    default:
        return IDOK;
    }
}

int MessageBoxW(HWND, const WCHAR *text, const WCHAR *caption, UINT type)
{
    char t[256], c[128];
    unsigned i = 0;
    for (; text && text[i] && i < sizeof(t) - 1; ++i) t[i] = (char)(text[i] < 128 ? text[i] : '?');
    t[i] = 0;
    i = 0;
    for (; caption && caption[i] && i < sizeof(c) - 1; ++i) c[i] = (char)(caption[i] < 128 ? caption[i] : '?');
    c[i] = 0;
    return MessageBoxA(NULL, t, c, type);
}

BOOL OpenClipboard(HWND) { return FALSE; }
BOOL CloseClipboard(void) { return TRUE; }
HANDLE GetClipboardData(UINT) { return NULL; }
BOOL SetClipboardData(UINT, HANDLE) { return FALSE; }
BOOL EmptyClipboard(void) { return TRUE; }
SIZE_T GlobalSize(HGLOBAL) { return 0; }

HINSTANCE ShellExecuteA(HWND, LPCSTR op, LPCSTR file, LPCSTR, LPCSTR, int)
{
    fprintf(stderr, "[ShellExecute] %s %s\n", op ? op : "", file ? file : "");
    return (HINSTANCE)(uintptr_t)33; // >32 == success
}

UINT RegisterWindowMessageA(LPCSTR) { return WM_USER + 0x100; }
BOOL SetPriorityClass(HANDLE, DWORD) { return TRUE; }
DWORD SetThreadExecutionState(DWORD) { return 0; }
BOOL LookupPrivilegeValueA(LPCSTR, LPCSTR, PLUID) { return FALSE; }
BOOL AdjustTokenPrivileges(HANDLE, BOOL, PTOKEN_PRIVILEGES, DWORD, PTOKEN_PRIVILEGES, PDWORD) { return FALSE; }

// ===========================================================================
// wndproc (win32/win_wndproc.cpp is excluded on iOS): the registered class
// proc WinMain hands to RegisterClassA. Only the bookkeeping the engine
// reads back matters on iOS — g_wv.hWnd and g_wv.activeApp — plus the
// lifecycle replay in CreateWindowExA above. No dvar registration,
// reflection-probe or fullscreen handling: there is no window to move and
// no system hotkeys to block.
// ===========================================================================
LRESULT __stdcall MainWndProc(HWND__ *hWnd, UINT uMsg, WPARAM wParam, LPARAM lParam)
{
    switch (uMsg) {
    case WM_CREATE: // 1
        g_wv.hWnd = hWnd;
        return 0;
    case WM_DESTROY: // 2
        g_wv.hWnd = NULL;
        return 0;
    case WM_ACTIVATE: // 6
        g_wv.activeApp = (LOWORD(wParam) != WA_INACTIVE);
        g_wv.isMinimized = (HIWORD(wParam) != 0);
        return 0;
    case WM_SETFOCUS: // 7
        g_wv.activeApp = 1;
        return 0;
    case WM_KILLFOCUS: // 8
        g_wv.activeApp = 0;
        return 0;
    default:
        return DefWindowProcA(hWnd, uMsg, wParam, lParam);
    }
}

void __cdecl Sys_SetBlockSystemHotkeys(int) {}

void __cdecl Sys_UpdateHotkeyBlock()
{
    // No system hotkeys exist to block on iOS.
}

// fix-16 (link run 47858836432): VID_AppActivate lives in
// win32/win_wndproc.cpp, excluded on iOS — fix-16's background /
// foreground handlers in ios_main.mm called it with only a forward
// declaration, so the link failed with "Undefined symbols:
// VID_AppActivate". iOS definition with the Windows semantics
// (win_wndproc.cpp:492): set isMinimized / activeApp (so WinMain's loop
// sleeps instead of framing into dead Metal drawables), clear key
// states, touch memory on activation, (de)activate input, update the
// hotkey block (a no-op on iOS). Helpers declared locally, same style as
// ios_main.mm, to avoid pulling the client headers into this file.
void Key_ClearStates(int localClientNum);
void Com_TouchMemory();
void IN_Activate(int active);

void __cdecl VID_AppActivate(unsigned int activeState, int minimize)
{
    g_wv.isMinimized = minimize;
    Key_ClearStates(0);
    bool active = activeState && !g_wv.isMinimized;
    g_wv.activeApp = active;
    if (active)
        Com_TouchMemory();
    IN_Activate(g_wv.activeApp);
    Sys_UpdateHotkeyBlock();
}
