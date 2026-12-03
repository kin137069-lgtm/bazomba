// ios_log.h — capped, de-duplicated log writer for Documents/kisakblack.log.
#pragma once

#ifdef __cplusplus
extern "C" {
#endif

// Redirects stdout/stderr into a writer thread that collapses consecutive
// identical lines ("... (repeated N times)") and keeps kisakblack.log at or
// under 10 MB by rotating to kisakblack-old.log. Every distinct line is
// preserved; only exact repeats are counted, so nothing about how the app
// behaves is lost. Call once at startup, before any logging.
void IOS_LogInit(const char *logPath);

#ifdef __cplusplus
}
#endif
