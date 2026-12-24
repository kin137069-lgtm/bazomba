// ios_texmem.h — texture-memory breakdown for the diagnostics tool.
//
// The game now loads a map but dies from memory (jetsam) during gameplay:
// the menu holds ~1.37 GB and a level adds ~900 MB, pushing the footprint
// past the ~2.3 GB the phone allows. The .kbz zones are small (theater
// 116 MB, code_post_gfx 8 MB), so the bulk must be textures — but which
// ones, and are the menu's textures still held during a level? This module
// answers that from inside the app, using the engine's own image list and
// card-memory accounting (R_GetImageList / R_SumOfUsedImages).
//
// C linkage so the Obj-C diagnostics timer can call it. Implemented in
// ios_texmem.cpp (a plain C++ file, so it can include the engine headers).
#ifndef BAZOMBA_IOS_TEXMEM_H
#define BAZOMBA_IOS_TEXMEM_H

#ifdef __cplusplus
extern "C" {
#endif

// One-line summary, logged to ios-diag.log: total texture memory (MB,
// engine's own total cross-checked), loaded image count, and the sum per
// image track. Safe to call every tick; does nothing until the renderer
// is registered (rg.registered), so it cannot run before the engine is up.
void IOS_TexMemSummary(void);

// The 8 largest loaded images, one line each: name, dimensions, format
// (ASTC/DXT1/DXT3/DXT5/other), size in MB, track. Call less often (every
// ~10 s) — it sorts the whole image list. Same renderer-ready guard.
void IOS_TexMemTop(void);

// fix-12 (advanced log): the total loaded texture memory in MB (same
// sum as IOS_TexMemSummary, no logging). Returns -1 until the renderer
// is registered. Lets the diag tick spot textures vanishing mid-play
// (a sharp drop between ticks) or popping in (a sharp rise).
long long IOS_TexMemTotalMB(void);
//349 logging only: resident texture residency by category/name bucket.
//Never frees anything; menu/frontend/preview names are only counted.
void IOS_Tex349Counts(long long *out8);
void IOS_Tex349Snapshot(char *buf, int n);

#ifdef __cplusplus
}
#endif

#endif // BAZOMBA_IOS_TEXMEM_H
