#pragma once
// ios_geomem.h — geometry-buffer memory tracker + settings/mode log (fix-3).
//
// Why: the Metal-side memory gap (~1.3 GB) is overwhelmingly geometry
// (static vertex/index buffers), not textures (148 MB). The engine keeps no
// running total for buffer memory, so this file adds one: every static
// vertex/index buffer creation is recorded (pointer -> size) and every
// release removes it, giving a live total the diag log can print each tick.
//
// Also logs the settings + mode (map, Zombies vs Campaign, shadows,
// picmip, resolution) so the person reading the logs can tell from the
// logs alone what settings were used and what mode was played — no need
// to ask the user.
//
// iOS only (KISAK_IOS). No effect on other platforms.

#ifdef __cplusplus
extern "C" {
#endif

// Record a static vertex/index buffer creation (bytes = sizeInBytes passed
// to R_AllocStaticVertexBuffer / R_AllocStaticIndexBuffer). Call after the
// D3D buffer was created successfully.
void IOS_GeomTrackVB(void *vb, int bytes);
void IOS_GeomTrackIB(void *ib, int bytes);

// Remove a static vertex/index buffer from the totals. Call before the
// D3D buffer is released. Unknown pointers are ignored.
void IOS_GeomUntrackVB(void *vb);
void IOS_GeomUntrackIB(void *ib);

// Log one line into ios-diag.log with the live totals:
//   geomem: vb=X MB (N buffers) ib=Y MB (M buffers) total=Z MB
// Call from IOS_DiagTick (every tick, next to the texmem line).
void IOS_GeomMemSummary(void);

// Log one line into ios-diag.log with the current settings + mode:
//   settings: map=<name> mode=<Zombies|Campaign> shadows=<on|off>
//             picmip=<n> res=<WxH> sm_maxLights=<n>
// Call once at startup and whenever the map changes, so the log alone
// tells the reader what was played and with which settings.
void IOS_LogSettingsMode(void);

// fix-10 (better log): format the last-known settings into buf (one
// short phrase), for the crash report. Signal-safe: reads only
// file-scope statics, snprintf only. The crash signal handler calls
// this (via IOS_DiagLastSnapshot) so a crash names what was being
// played at the moment of death.
void IOS_LastSettingsString(char *buf, size_t size);

#ifdef __cplusplus
}
#endif
