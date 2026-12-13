// ios_crash_reporter.h — advanced error/crash reporter (bazomba).
//
// The plain log (Documents/kisakblack.log) is truncated on every launch,
// so a crash that kills the app leaves nothing behind once the app is
// opened again. This reporter writes to Documents/crash-report.log
// instead: append-only, never truncated, one section per launch, so every
// crash and file error stays on the phone until the player deletes it.
// It also mirrors everything to stderr, which lands in kisakblack.log.
//
// What it captures:
//   - fatal signals (SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP):
//     signal name, fault address, and a backtrace, then the process still
//     dies with the same signal, so the crash looks normal to the system;
//   - uncaught Objective-C exceptions: name, reason, and call stack;
//   - file errors the engine hits (via IOS_CrashLog), with the resolved
//     path and the system error, so a "could not find zone" stop is
//     explained instead of just reported.
//
// C linkage so the engine-facing C++ files can call IOS_CrashLog.
#ifndef BAZOMBA_IOS_CRASH_REPORTER_H
#define BAZOMBA_IOS_CRASH_REPORTER_H

#ifdef __cplusplus
extern "C" {
#endif

// Install the reporter: open (or create) Documents/crash-report.log,
// write a launch header, and install the signal + exception handlers.
// Call once at startup, after the game dir is known.
void IOS_InstallCrashReporter(const char *docsDir, const char *gameDir); // BLACKFIX

// Append one timestamped line to the persistent crash report (and to
// stderr, so it also shows in kisakblack.log).
void IOS_CrashLog(const char *fmt, ...);

#ifdef __cplusplus
}
#endif

#endif // BAZOMBA_IOS_CRASH_REPORTER_H
