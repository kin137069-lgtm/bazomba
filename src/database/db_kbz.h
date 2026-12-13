#pragma once

#include <cstddef>

// Zones converted offline to the 64-bit layout (tools/ffconv), loaded by
// 64-bit builds in place of the PC fastfiles.

struct XZone;
struct Material;

int DB_TryLoadKbz(const char *zoneName, const char *ffFilename, XZone *zone);
// KBZPROBE (2026-12-13): true when kbz/<zoneName>.kbz exists and is
// non-empty. On 64-bit the .ff content is never read, so this probe
// replaces the .ff existence probe: the 94 dup .ff files (2.34 GB,
// DATALOG log) can be deleted and zones still load from .kbz.
bool DB_KbzExists(const char *zoneName);
void DB_FreeKbz(XZone *zone);
void DB_KbzStopReaders();
void DB_KbzAbortImageBatch();
void DB_KbzValidateImages();
// True when the address lies in a loaded zone, e.g. a GfxImageLoadDef left
// in an image's texture slot.
bool DB_KbzOwnsAddress(const void *address);

// One-build archive fill (2026-12-11, FINDINGS §3/§8.3): enumerate every
// currently-registered Material for pipeline synthesis. For each
// material its technique set is built first (shader progs created,
// vertex decls built — same buildTechniqueSet the warm-up uses), then
// callback(material, ctx) is invoked. The callback must not retain the
// Material* past the call (the owning zone may unload after the fill
// pass moves on) and must tolerate passes whose shader prog failed to
// build (prog.vs/ps null). Returns the number of materials handed to
// the callback. Plain C++ linkage both sides, like
// DB_BuildLoadedTechniqueSets (see the linkage note in db_kbz.cpp).
// Defined in db_kbz.cpp; the fill enumeration callback lives in
// metal_prewarm.mm.
typedef void (*DB_ArchiveFillMaterialCallback)(Material *material, void *ctx);
unsigned DB_EnumerateMaterialsForArchiveFill(DB_ArchiveFillMaterialCallback callback, void *ctx);
// PATHFIX: true when the pointer is inside a live .kbz block or inside
// PMem (the .ff stream blocks) — i.e. the world data it points at is
// still resident. A pointer into a freed zone's blocks returns false.
// Defined in db_registry.cpp. Used by pathnode.cpp to refuse a dangling
// path pointer instead of crashing on it.
bool DB_IsLiveWorldPointer(const void *address);

// Platform hooks, implemented by each 64-bit platform.
const char *Sys_KbzInstallDir();                                  // folder holding kbz/
void Sys_KbzNativePath(const char *path, char *out, size_t outSize); // engine path -> fopen path
bool Sys_KbzIsTexture(const void *texture);                       // a created D3D texture
void Sys_KbzHoldDeviceLock(bool hold);                            // serialize D3D device use
bool Sys_KbzBackgroundLoading();                                  // MP zone loads behind the menu
