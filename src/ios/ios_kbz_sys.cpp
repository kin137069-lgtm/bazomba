// ios_kbz_sys.cpp -- iOS implementation of the zone loader's platform
// hooks (database/db_kbz.h). Mirrors src/nx/nx_kbz_sys.cpp: the install
// directory is the iOS game directory (Documents/BO1, ios_main.mm), paths
// are normalized from Windows separators, and the D3D texture/device
// queries forward to the DXVK bridge (src/nx/dxvk/d3d9_bridge.cpp).
// The Windows implementation (src/win32/win_kbz.cpp) is not in the iOS
// build; the Switch one is not compiled here either.
#include <database/db_kbz.h>

#include <stddef.h>
#include <string.h>

extern "C" const char *IOS_GetGameDir(void);
extern "C" bool NX_D3D_IsTexture(const void *p);
extern "C" void NX_D3D_HoldDeviceLock(bool hold);

const char *Sys_KbzInstallDir()
{
    return IOS_GetGameDir();
}

void Sys_KbzNativePath(const char *path, char *out, size_t outSize)
{
    if (!out || !outSize) return;
    size_t j = 0;
    for (size_t i = 0; path && path[i] && j + 1 < outSize; ++i) {
        char c = path[i];
        if (c == '\\') c = '/';
        if (c == '/' && j > 0 && out[j - 1] == '/') continue;
        out[j++] = c;
    }
    out[j] = 0;
}

bool Sys_KbzIsTexture(const void *texture)
{
    return NX_D3D_IsTexture(texture);
}

void Sys_KbzHoldDeviceLock(bool hold)
{
    NX_D3D_HoldDeviceLock(hold);
}

bool Sys_KbzBackgroundLoading()
{
    return false;
}
