// ios_crash_reporter.mm — advanced error/crash reporter (bazomba).
// See ios_crash_reporter.h for what it captures and where it writes.
#import <Foundation/Foundation.h>
#include "ios_crash_reporter.h"
#include "ios_diag.h"

#include <execinfo.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <fcntl.h>

static int s_reportFd = -1;
static volatile sig_atomic_t s_inCrashHandler = 0;

// ---------------------------------------------------------------------------
// Low-level writes: plain write() only, so the signal handler can use them.
// ---------------------------------------------------------------------------
static void crash_write_fd(int fd, const char *s)
{
    if (fd < 0 || !s)
        return;
    size_t len = strlen(s);
    while (len > 0) {
        ssize_t n = write(fd, s, len);
        if (n <= 0)
            return;
        s += n;
        len -= (size_t)n;
    }
}

static void crash_write_both(const char *s)
{
    crash_write_fd(s_reportFd, s);
    crash_write_fd(STDERR_FILENO, s);
}

static void crash_timestamp(char *buf, size_t size)
{
    time_t t = time(NULL);
    struct tm tmv;
    if (localtime_r(&t, &tmv))
        strftime(buf, size, "%H:%M:%S", &tmv);
    else
        snprintf(buf, size, "??:??:??");
}

// ---------------------------------------------------------------------------
// Public logging: one timestamped line to the report file and to stderr.
// ---------------------------------------------------------------------------
void IOS_CrashLog(const char *fmt, ...)
{
    char msg[1024];
    char line[1200];
    char ts[16];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    crash_timestamp(ts, sizeof(ts));
    snprintf(line, sizeof(line), "[%s] %s\n", ts, msg);
    crash_write_both(line);
}

// ---------------------------------------------------------------------------
// Fatal signals.
// ---------------------------------------------------------------------------
static const char *crash_signal_name(int sig)
{
    switch (sig) {
    case SIGSEGV: return "SIGSEGV (invalid memory access)";
    case SIGBUS:  return "SIGBUS (bad memory access / alignment)";
    case SIGABRT: return "SIGABRT (abort — failed check or uncaught exception)";
    case SIGILL:  return "SIGILL (illegal instruction)";
    case SIGFPE:  return "SIGFPE (arithmetic error)";
    case SIGTRAP: return "SIGTRAP (breakpoint / trap)";
    default:      return "unknown signal";
    }
}

static void crash_signal_handler(int sig, siginfo_t *info, void *ucontext)
{
    (void)ucontext;
    // If we crash inside the handler itself, do not loop: hand the signal
    // back to the system immediately.
    if (s_inCrashHandler) {
        signal(sig, SIG_DFL);
        raise(sig);
        return;
    }
    s_inCrashHandler = 1;

    char buf[512];
    char ts[16];
    crash_timestamp(ts, sizeof(ts));
    snprintf(buf, sizeof(buf),
             "\n[%s] CRASH: %s (signal %d), fault address %p\n",
             ts, crash_signal_name(sig), sig,
             info ? info->si_addr : (void *)0);
    crash_write_both(buf);

    // fix-10 (better log): name the RAM state and what was being played
    // at the moment of death. IOS_DiagLastSnapshot reads only the last
    // diag-tick statics (max ~2 s old) — signal-safe, no task_info /
    // Metal / dvar / malloc. Before fix-10 a crash report had only the
    // signal + backtrace; now it also says whether memory was the cause
    // (footprint near the ~2.4 GB jetsam limit, avail near 0) and which
    // map/mode/settings were live.
    char snapshot[1024];
    IOS_DiagLastSnapshot(snapshot, sizeof(snapshot));
    crash_write_both("[crash] ");
    crash_write_both(snapshot);
    crash_write_both("\n");

    // Backtrace: addresses + offsets. The binary is not symbolicated on
    // the phone, but the frames show exactly where it died, and the log
    // lines just above show what the engine was doing.
    void *addrs[64];
    int n = backtrace(addrs, 64);
    crash_write_both("[crash] backtrace:\n");
    backtrace_symbols_fd(addrs, n, s_reportFd);
    backtrace_symbols_fd(addrs, n, STDERR_FILENO);

    crash_write_both("[crash] end of report — process will die with the same signal\n");

    // Die with the original signal, so the system still sees a real crash.
    signal(sig, SIG_DFL);
    raise(sig);
}

// ---------------------------------------------------------------------------
// Uncaught Objective-C exceptions.
// ---------------------------------------------------------------------------
static void crash_exception_handler(NSException *exception)
{
    char ts[16];
    crash_timestamp(ts, sizeof(ts));
    char buf[1024];
    snprintf(buf, sizeof(buf),
             "\n[%s] CRASH: uncaught exception '%s': %s\n",
             ts,
             [[exception name] UTF8String] ?: "?",
             [[exception reason] UTF8String] ?: "?");
    crash_write_both(buf);
    // fix-10 (better log): same RAM + settings snapshot as the signal
    // handler, so an uncaught exception also names what was being
    // played and how much memory was left.
    char snapshot[1024];
    IOS_DiagLastSnapshot(snapshot, sizeof(snapshot));
    crash_write_both("[crash] ");
    crash_write_both(snapshot);
    crash_write_both("\n");
    crash_write_both("[crash] exception call stack:\n");
    for (NSString *frame in [exception callStackSymbols]) {
        const char *s = [frame UTF8String];
        if (s) {
            crash_write_both(s);
            crash_write_both("\n");
        }
    }
    crash_write_both("[crash] end of report\n");
}

// ---------------------------------------------------------------------------
// Install.
// ---------------------------------------------------------------------------
void IOS_InstallCrashReporter(const char *docsDir, const char *gameDir)
{
    // BLACKFIX (logs-1520): report lives next to kisakblack.log in the
    // real Documents directory, passed explicitly. Deriving it by
    // stripping one component from gameDir put it in Documents/BO1 when
    // the selected root was Documents/BO1/BO1, splitting the log set.
    if (!docsDir || !*docsDir) docsDir = gameDir ? gameDir : "";

    char path[1200];
    snprintf(path, sizeof(path), "%s/crash-report.log", docsDir);
    s_reportFd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);

    char ts[16];
    crash_timestamp(ts, sizeof(ts));
    char deviceLine[768];
    IOS_DeviceInfoLine(deviceLine, sizeof(deviceLine));
    char header[2200];
    snprintf(header, sizeof(header),
             "\n===== bazomba crash report — launch %s (reporter v1) =====\n"
             "%s\n"
             "game dir: %s\n"
             "report file: %s (append-only, never truncated)\n",
             ts, deviceLine, gameDir ? gameDir : "?", path);
    crash_write_both(header);

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = crash_signal_handler;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    const int signals[] = { SIGSEGV, SIGBUS, SIGABRT, SIGILL, SIGFPE, SIGTRAP };
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i)
        sigaction(signals[i], &sa, NULL);

    NSSetUncaughtExceptionHandler(&crash_exception_handler);
}
