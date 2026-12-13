// metal_configure.mm — NX_MetalConfigure + the C-linkage service symbols the
// engine calls (the Metal equivalents of the DXVK bridge's configure/service
// functions in src/nx/dxvk/d3d9_bridge.cpp).
//
// Symbols provided here (all extern "C"):
//   NX_MetalConfigure           — called from ios_main.mm (IOS_METAL only)
//   NX_DxvkServiceRenderThread  — this EXACT name is called from
//                                 src/gfx_d3d/rb_backend.cpp:5455 under
//                                 NX_DXVK, so the Metal build must provide it
//   NX_MetalRequestStop         — sets the stop flag (future shutdown use)
//   NX_D3D_IsTexture            — registry lookup, for src/ios/ios_kbz_sys.cpp
//   NX_D3D_HoldDeviceLock       — device lock, for src/ios/ios_kbz_sys.cpp
//   NxProf_Enabled              — profiling is off on iOS (src/ios/ios_snd.cpp
//                                 asks it; the DXVK build defined it in
//                                 src/ios/dxvk/ios_threads.cpp)
// NOT provided (their only caller, nx_main.cpp, is not in the iOS build):
//   NX_DxvkConfigure / NX_DxvkRequestStop / NX_DxvkShutdown.

#include <windows.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <dirent.h>
#include <mutex>
#include <pthread.h>
#include <string>
#include <sys/stat.h>
#include <unordered_set>

#include "metal_internal.h"

// The texture set lives in metal_factory.mm; this forward declaration keeps
// the shared-contract header change to the coordinator-authorized items only.
std::unordered_set<const void *> &Metal_TextureSet();

extern "C" const char *IOS_GetGameDir(void);
namespace {

// The pipeline-cache directory: Documents/BO1/metal, next to the game
// data — NOT Library/Application Support. The shader cache, binary
// archive, and pre-warm manifest used to live in Application
// Support/BO1/metal, the cache the player deletes every time he tests
// (he deletes the app to verify a fresh install, and Library/ goes
// with it). The game data in Documents/BO1/ survives — he never
// re-transfers the 6.6 GB, and the multi-session logs in Documents/
// prove it persists — so the compiled shaders belong here, saved to a
// real file next to the game data, not beside the trash can. Created by
// NX_MetalConfigure; Metal_CacheDir() lazily ensures it if asked first.
std::string s_cacheDir;

void Metal_EnsureCacheDir()
{
    if (!s_cacheDir.empty())
        return;
    const char *gameDir = IOS_GetGameDir();
    const char *home = getenv("HOME");
    // ARCHIVEFIX: Documents/BO1/metal (persistent — survives app
    // deletion under LiveContainer, like the game data and logs).
    // Was: $HOME/Library/Application Support/BO1/metal (wiped with the
    // cache on every delete-and-reinstall test, so the archive never
    // survived to serve a second launch).
    std::string base = (gameDir && gameDir[0]) ? std::string(gameDir)
        : home ? std::string(home) + "/Documents/BO1" : std::string("BO1");
    if (home) {
        mkdir((std::string(home) + "/Documents").c_str(), 0777);
    }
    mkdir(base.c_str(), 0777);
    s_cacheDir = base + "/metal";
    mkdir(s_cacheDir.c_str(), 0777);
}

// Render-thread stop flag, checked by NX_DxvkServiceRenderThread.
std::atomic<bool> s_stopping{false};

// Device lock for the zone loader (NX_D3D_HoldDeviceLock). Recursive: the
// engine pairs hold/release, but a nested hold must not deadlock.
std::recursive_mutex s_deviceLock;

} // namespace

extern "C" void NX_MetalConfigure(const char *executable)
{
    (void)executable;
    Metal_EnsureCacheDir();
    // BLACKFIX2: do not readdir-count ~36k cache entries just to log.
    struct stat st;
    Metal_Log("pipeline cache dir %s exists=%d build=BLACKFIX2",
              s_cacheDir.c_str(), stat(s_cacheDir.c_str(), &st) == 0 ? 1 : 0);
}

const char *Metal_CacheDir(void)
{
    Metal_EnsureCacheDir();
    return s_cacheDir.c_str();
}

extern "C" void NX_DxvkServiceRenderThread()
{
    if (s_stopping.load(std::memory_order_acquire))
        pthread_exit(nullptr);
}

extern "C" void NX_MetalRequestStop()
{
    s_stopping.store(true, std::memory_order_release);
}

extern "C" bool NX_D3D_IsTexture(const void *pointer)
{
    std::lock_guard<std::mutex> lock(Metal_RegistryMutex());
    return Metal_TextureSet().count(pointer) != 0;
}

extern "C" void NX_D3D_HoldDeviceLock(bool hold)
{
    if (hold)
        s_deviceLock.lock();
    else
        s_deviceLock.unlock();
}

// Profiling is off on iOS (src/nx/nx_prof.cpp is Switch-only).
bool NxProf_Enabled()
{
    return false;
}

// BLACKFIX2: if the missing-data popup waited and files arrived in a
// different candidate root, the cache dir latched at configure time can
// point at the old (empty) root while game data is elsewhere. Rebind
// after the inventory gate, before WinMain, only when the new root's
// metal dir exists or the old one is effectively empty — never abandon
// a populated cache.
extern "C" void NX_MetalRebindCacheDir(void)
{
    const char *gameDir = IOS_GetGameDir();
    if (!gameDir || !*gameDir) return;
    std::string wanted = std::string(gameDir) + "/metal";
    if (wanted == s_cacheDir) {
        Metal_Log("blackfix2: metal cache root ok dir=%s build=BLACKFIX2", s_cacheDir.c_str());
        return;
    }
    struct stat st;
    const bool wantedExists = stat(wanted.c_str(), &st) == 0;
    bool oldPopulated = false;
    if (DIR *d = opendir(s_cacheDir.c_str())) {
        while (dirent *e = readdir(d)) {
            if (e->d_name[0] == '.') continue;
            oldPopulated = true;
            break;
        }
        closedir(d);
    }
    if (wantedExists || !oldPopulated) {
        Metal_Log("blackfix2: metal cache rebind old=%s new=%s wantedExists=%d oldPopulated=%d build=BLACKFIX2",
                  s_cacheDir.c_str(), wanted.c_str(), wantedExists ? 1 : 0, oldPopulated ? 1 : 0);
        s_cacheDir = wanted;
        mkdir(s_cacheDir.c_str(), 0777);
    } else {
        Metal_Log("blackfix2: metal cache keep populated old=%s wanted=%s build=BLACKFIX2",
                  s_cacheDir.c_str(), wanted.c_str());
    }
}
