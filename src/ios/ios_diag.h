// ios_diag.h — in-app diagnostics tool (bazomba).
//
// The player should not have to check Analytics or take screenshots for
// us. This module checks everything the diagnosis needs, from inside the
// app, and writes it to Documents/ios-diag.log (append-only, rotated to
// ios-diag-old.log at a 2 MB cap so it stays sendable; it is NOT covered
// by the 5 MB game-log cap). The player sends that one file
// with the usual logs and the diagnosis is in it.
//
// What it checks:
//   - abnormal termination: a marker file is left behind while a session
//     is in the foreground; if the next launch finds it, the previous
//     session was killed while playing (not a clean exit, not a
//     background kill). Combined with the crash report (signal crash?)
//     and the memory trend (climbing toward the limit = jetsam), this
//     pins down a silent death without Analytics.
//   - display geometry: screen, window, root view, game view, Metal
//     layer bounds + drawableSize, orientation, key/visible, and the
//     root/game-view rotation (a 90-degree transform is what makes a
//     landscape picture look sideways) — at launch, after rotation
//     settles, and on orientation change. The FIRE button's frame is
//     logged alongside, so a rotated or misplaced button is visible
//     too. This is what settles a mispositioned picture.
//   - memory: resident footprint + available memory, sampled every 10 s
//     and on a memory warning.
//   - sound: whether the AudioUnit is actually consuming frames (audible)
//     vs merely initialised, the mixer output, ring level, starved count.
//
// C linkage so the Obj-C entry point and the C++ sound driver can use it.
#ifndef BAZOMBA_IOS_DIAG_H
#define BAZOMBA_IOS_DIAG_H

#ifdef __cplusplus
extern "C" {
#endif

// Start the diagnostics tool: opens Documents/ios-diag.log (append-only),
// writes a session header, and reports whether the previous session ended
// abnormally (killed in the foreground — the marker file was left behind).
// Call once at startup, after the game dir is known.
void IOS_DiagInit(const char *gameDir);

// Log the full display geometry: screen, window, root view, game view,
// Metal layer bounds + drawableSize, interface orientation, key/visible,
// plus the root and game-view rotation (transform angle in degrees).
// The arguments are UIKit objects passed as void* (the implementation
// casts them back). Call at launch, after rotation settles, and on
// orientation change.
void IOS_DiagGeometry(void *window, void *rootView, void *gameView, void *layer);

// Log the FIRE button's frame, bounds, center, rotation and visibility.
// The argument is a UIKit view passed as void*. Call alongside the
// geometry samples, so a rotated or misplaced button is visible too.
void IOS_DiagFireButton(void *fireButton);

// fix-27 (RUN does not work in LiveContainer): log the RUN button's frame,
// bounds, center, rotation, hidden, alpha, userInteractionEnabled, the
// per-button Hide flag (BO1RunHidden), and the hit-test result at the
// button's center (which view is on top there). The arguments are UIKit
// objects passed as void*. Call alongside IOS_DiagFireButton, so the next
// LiveContainer test shows exactly what is wrong with RUN.
void IOS_DiagRunButton(void *runButton, int runHiddenFlag);

// Periodic sample: memory footprint + available memory, and the sound
// state (AudioUnit up, frames played/submitted, ring used, starved).
// Call every ~10 s from a timer. One concise line per sample.
void IOS_DiagTick(void);

// Mark a clean foreground exit: called when the app backgrounds or is
// about to terminate. If the next launch finds no clean marker, the
// previous session was killed while in the foreground.
void IOS_DiagSessionEnd(void);

// Append one timestamped line to the diagnostics log.
void IOS_DiagNote(const char *fmt, ...);

// Phase 2 (ultimate log system): one throttled summary line per
// category (max 1/s), emitted to BOTH logs — kisakblack.log via
// printf and ios-diag.log via diagWrite — with " (+N suppressed)"
// appended when calls were throttled away since the last emit.
// Use for every recurring summary tag (bloomsum:, filmsum:,
// lifesum:, shadersum:, blacksum:, linesum:, promptsum:). Rare
// event lines (hit, quit, load failure) keep their existing
// unthrottled tags and do NOT go through this.
void IOS_DiagSummary(const char *category, const char *fmt, ...);

// fix-26: log a one-line memory snapshot (footprint + available) with
// a tag, e.g. at edit-mode open. Main thread only, like IOS_DiagTick.
void IOS_DiagMemoryNote(const char *tag);

// fix-10 (better log): format the last-known memory snapshot + settings
// into buf (one line), for the crash report. Signal-safe: reads only
// file-scope statics, no task_info / Metal / dvar / malloc / Obj-C.
// The crash signal handler calls this so a crash names the RAM state
// and what was being played at the moment of death.
void IOS_DiagLastSnapshot(char *buf, size_t size);

#ifdef __cplusplus
}
#endif

#endif // BAZOMBA_IOS_DIAG_H
