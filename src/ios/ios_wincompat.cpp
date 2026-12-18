// ios_wincompat.cpp -- Win32 kernel32 API over POSIX/pthread for the iOS
// build. Ports the pieces of src/nx/nx_wincompat.cpp the engine needs
// (threads, events, critical sections, virtual memory, files, time, crypto
// stubs) plus the nx_* file/socket compat functions declared in
// src/ios/compat/{io,direct,winsock}.h.
//
// The iOS build never compiles nx_wincompat.cpp itself: it includes
// <switch.h> and leans on libnx (rmutex, __wrap_fopen, sbrk/malloc wraps),
// none of which exists on Apple platforms. This file is the iOS equivalent,
// written against the same src/ios/compat/windows.h declarations so the
// signatures (and therefore the C++ mangled names) match what the engine
// references.
//
// Handle model: every HANDLE is a pointer to an IosHandle tagged with its
// kind; the engine never sees raw pthreads/fds. CRITICAL_SECTION keeps the
// header's opaque uint32_t[6] layout: bytes 0-7 hold a pthread_mutex_t*
// (heap-allocated on first use), bytes 8-11 hold an init flag.
#include <windows.h>
#include <io.h>
#include <direct.h>
#include <winsock.h>
#include <ShlObj.h>

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ios_crash_reporter.h"
#include "filetex272.h" // build 272 file-open timeline, logging only
#include <cstdint>
#include <strings.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#include <atomic>
#include <map>
#include <mutex>

#ifndef MEM_PRIVATE
#define MEM_PRIVATE 0x20000u
#endif
#ifndef PAGE_EXECUTE_READ
#define PAGE_EXECUTE_READ 0x20u
#endif

// ===========================================================================
// path normalization ('\\' separators come from Windows-era code everywhere)
// ===========================================================================
static void ios_norm_path(const char *in, char *out, size_t outSize)
{
    size_t j = 0;
    if (!in || !outSize) { if (outSize) out[0] = 0; return; }
    for (size_t i = 0; in[i] && j + 1 < outSize; ++i) {
        char c = in[i];
        if (c == '\\') c = '/';
        if (c == '/' && j > 0 && out[j - 1] == '/') continue;
        out[j++] = c;
    }
    out[j] = 0;
}

// Case-insensitive path resolution. The engine asks for lowercase names
// (zone/english, zone/common) while the shipped data uses zone/English,
// zone/Common — and the phone's filesystem treats those as different
// folders, so every localized zone load failed. If the path exists as-is
// this is a no-op (one stat); otherwise walk it component by component
// and match each real directory entry case-insensitively, so the first
// working spelling wins. Only the spelling changes — the file opened is
// the one on disk.
static void ios_resolve_case_insensitive(char *path, size_t size)
{
    struct stat st;
    if (stat(path, &st) == 0)
        return;

    char resolved[1024];
    size_t rlen = 0;
    const char *p = path;
    if (p[0] == '/') {
        resolved[0] = '/';
        resolved[1] = 0;
        rlen = 1;
        ++p;
    } else {
        resolved[0] = '.';
        resolved[1] = 0;
        rlen = 1;
    }

    while (*p) {
        const char *slash = strchr(p, '/');
        size_t clen = slash ? (size_t)(slash - p) : strlen(p);
        if (clen == 0) {
            p = slash ? slash + 1 : p + clen;
            continue;
        }
        char comp[256];
        if (clen >= sizeof(comp))
            return; // component too long: leave the path as-is
        memcpy(comp, p, clen);
        comp[clen] = 0;

        char trial[1024];
        const char *sep = (rlen > 0 && resolved[rlen - 1] == '/') ? "" : "/";
        if (rlen + strlen(sep) + clen + 1 > sizeof(trial))
            return;
        snprintf(trial, sizeof(trial), "%s%s%s", resolved, sep, comp);
        if (stat(trial, &st) == 0) {
            strncpy(resolved, trial, sizeof(resolved) - 1);
            resolved[sizeof(resolved) - 1] = 0;
            rlen = strlen(resolved);
        } else {
            // case-insensitive scan of the parent directory
            DIR *d = opendir(resolved);
            if (!d)
                return;
            bool found = false;
            struct dirent *ent;
            while ((ent = readdir(d)) != NULL) {
                if (strcasecmp(ent->d_name, comp) == 0) {
                    if (rlen + strlen(sep) + strlen(ent->d_name) + 1 > sizeof(resolved)) {
                        closedir(d);
                        return;
                    }
                    snprintf(trial, sizeof(trial), "%s%s%s", resolved, sep, ent->d_name);
                    strncpy(resolved, trial, sizeof(resolved) - 1);
                    resolved[sizeof(resolved) - 1] = 0;
                    rlen = strlen(resolved);
                    found = true;
                    break;
                }
            }
            closedir(d);
            if (!found)
                return; // no match anywhere: leave the path as-is
        }
        p = slash ? slash + 1 : p + clen;
    }

    strncpy(path, resolved, size - 1);
    path[size - 1] = 0;
}

// Case-insensitive '*'/'?' wildcard match (Windows FindFirstFile semantics).
static bool ios_wild_match(const char *pattern, const char *name)
{
    while (*pattern) {
        if (*pattern == '*') {
            while (*pattern == '*') ++pattern;
            if (!*pattern) return true;
            for (const char *p = name; ; ++p) {
                if (ios_wild_match(pattern, p)) return true;
                if (!*p) return false;
            }
        }
        if (!*name) return false;
        if (*pattern == '?') { ++pattern; ++name; continue; }
        if (tolower((unsigned char)*pattern) != tolower((unsigned char)*name)) return false;
        ++pattern; ++name;
    }
    return *name == 0;
}

static uint64_t ios_filetime_from_unix(time_t t)
{
    return (uint64_t)((int64_t)t + 11644473600LL) * 10000000ULL;
}

// ===========================================================================
// last error (per thread, like Win32)
// ===========================================================================
static thread_local DWORD s_lastError = 0;

DWORD GetLastError(void) { return s_lastError; }
void SetLastError(DWORD err) { s_lastError = err; }

// ===========================================================================
// handles
// ===========================================================================
enum IosHandleKind { IOS_H_EVENT, IOS_H_MUTEX, IOS_H_THREAD, IOS_H_FILE, IOS_H_FIND, IOS_H_SEMAPHORE };

struct IosEvent {
    pthread_mutex_t m;
    pthread_cond_t c;
    BOOL manual;
    BOOL signaled;
    unsigned pulseGen;      // ZOMBIE201: PulseEvent generation
    unsigned pulseReleased; // auto-reset: one waiter per pulse
};

struct IosThread {
    pthread_t th;
    LPTHREAD_START_ROUTINE start;
    LPVOID param;
    DWORD threadId;
    BOOL started;
    BOOL done;
    DWORD exitCode;
    BOOL joined;
    pthread_mutex_t m;
    pthread_cond_t c;
};

struct IosFind {
    DIR *dir;
    char pattern[260];
    char dirPath[1024];
};

struct IosSemaphore {
    pthread_mutex_t m;
    pthread_cond_t c;
    LONG count;
};

struct IosHandle {
    IosHandleKind kind;
    union {
        IosEvent ev;
        pthread_mutex_t mutex;
        IosThread thread;
        int fd;
        IosFind find;
        IosSemaphore sem;
    } u;
};

static IosHandle *ios_alloc_handle(IosHandleKind kind)
{
    IosHandle *h = (IosHandle *)calloc(1, sizeof(IosHandle));
    if (!h) return NULL;
    h->kind = kind;
    return h;
}

// ===========================================================================
// events
// ===========================================================================
HANDLE CreateEventA(LPSECURITY_ATTRIBUTES, BOOL manualReset, BOOL initialState, LPCSTR)
{
    IosHandle *h = ios_alloc_handle(IOS_H_EVENT);
    if (!h) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
    pthread_mutex_init(&h->u.ev.m, NULL);
    pthread_cond_init(&h->u.ev.c, NULL);
    h->u.ev.manual = manualReset;
    h->u.ev.signaled = initialState;
    return (HANDLE)h;
}

static BOOL ios_event_set(IosHandle *h, BOOL value)
{
    if (!h || h->kind != IOS_H_EVENT) return FALSE;
    pthread_mutex_lock(&h->u.ev.m);
    h->u.ev.signaled = value;
    if (value) {
        if (h->u.ev.manual) pthread_cond_broadcast(&h->u.ev.c);
        else pthread_cond_signal(&h->u.ev.c);
    }
    pthread_mutex_unlock(&h->u.ev.m);
    return TRUE;
}

BOOL SetEvent(HANDLE handle) { return ios_event_set((IosHandle *)handle, TRUE); }
BOOL ResetEvent(HANDLE handle) { return ios_event_set((IosHandle *)handle, FALSE); }

BOOL PulseEvent(HANDLE handle)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_EVENT) return FALSE;
    pthread_mutex_lock(&h->u.ev.m);
    /*FREEZE200: Win32 PulseEvent releases current waiters whether or
      not the event was signaled, then resets it. The old shim only
      broadcast when already signaled, so a pulse on an unsignaled
      event was a lost wakeup for any INFINITE waiter (mjpeg).*/
    /*ZOMBIE201: generation counter so pulsed waiters actually return
      (build200 broadcast+reset left while(!signaled) waiters asleep).
      Manual: all current waiters released. Auto: one per pulse.*/
    ++h->u.ev.pulseGen;
    h->u.ev.pulseReleased = h->u.ev.manual ? 0xFFFFFFFFu : 1;
    pthread_cond_broadcast(&h->u.ev.c);
    h->u.ev.signaled = FALSE;
    pthread_mutex_unlock(&h->u.ev.m);
    return TRUE;
}

// ===========================================================================
// mutexes
// ===========================================================================
HANDLE CreateMutexA(LPSECURITY_ATTRIBUTES, BOOL initialOwner, LPCSTR)
{
    IosHandle *h = ios_alloc_handle(IOS_H_MUTEX);
    if (!h) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
    pthread_mutex_init(&h->u.mutex, &attr);
    pthread_mutexattr_destroy(&attr);
    if (initialOwner) pthread_mutex_lock(&h->u.mutex);
    return (HANDLE)h;
}

BOOL ReleaseMutex(HANDLE handle)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_MUTEX) return FALSE;
    return pthread_mutex_unlock(&h->u.mutex) == 0;
}

// ===========================================================================
// semaphores (counting, over pthread condvar; mirrors src/nx/nx_wincompat.cpp)
// The AVI writer thread blocks on one via WaitForSingleObject.
// ===========================================================================
HANDLE CreateSemaphoreA(LPSECURITY_ATTRIBUTES, LONG initial, LONG, LPCSTR)
{
    IosHandle *h = ios_alloc_handle(IOS_H_SEMAPHORE);
    if (!h) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
    pthread_mutex_init(&h->u.sem.m, NULL);
    pthread_cond_init(&h->u.sem.c, NULL);
    h->u.sem.count = initial;
    return (HANDLE)h;
}

BOOL ReleaseSemaphore(HANDLE handle, LONG count, LPLONG prev)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_SEMAPHORE) return FALSE;
    pthread_mutex_lock(&h->u.sem.m);
    if (prev) *prev = h->u.sem.count;
    h->u.sem.count += count;
    pthread_cond_broadcast(&h->u.sem.c);
    pthread_mutex_unlock(&h->u.sem.m);
    return TRUE;
}

// ===========================================================================
// critical sections (opaque uint32_t[6] storage in the header)
// ===========================================================================
static pthread_mutex_t s_csInitMutex = PTHREAD_MUTEX_INITIALIZER;

static pthread_mutex_t *ios_cs_mutex(LPCRITICAL_SECTION cs)
{
    // bytes 0-7: pthread_mutex_t* ; bytes 8-11: init flag.
    uint32_t *opaque = (uint32_t *)cs;
    if (opaque[2] == 1) {
        pthread_mutex_t *m = NULL;
        memcpy(&m, &opaque[0], sizeof(m));
        return m;
    }
    pthread_mutex_lock(&s_csInitMutex);
    if (opaque[2] != 1) {
        pthread_mutexattr_t attr;
        pthread_mutexattr_init(&attr);
        pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE);
        pthread_mutex_t *m = (pthread_mutex_t *)malloc(sizeof(pthread_mutex_t));
        pthread_mutex_init(m, &attr);
        pthread_mutexattr_destroy(&attr);
        memcpy(&opaque[0], &m, sizeof(m));
        __atomic_store_n(&opaque[2], 1u, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&s_csInitMutex);
    pthread_mutex_t *m = NULL;
    memcpy(&m, &opaque[0], sizeof(m));
    return m;
}

void InitializeCriticalSection(LPCRITICAL_SECTION cs) { (void)ios_cs_mutex(cs); }

void DeleteCriticalSection(LPCRITICAL_SECTION cs)
{
    uint32_t *opaque = (uint32_t *)cs;
    if (opaque[2] != 1) return;
    pthread_mutex_t *m = NULL;
    memcpy(&m, &opaque[0], sizeof(m));
    if (m) { pthread_mutex_destroy(m); free(m); }
    opaque[2] = 0;
}

void EnterCriticalSection(LPCRITICAL_SECTION cs) { pthread_mutex_lock(ios_cs_mutex(cs)); }
void LeaveCriticalSection(LPCRITICAL_SECTION cs) { pthread_mutex_unlock(ios_cs_mutex(cs)); }

BOOL TryEnterCriticalSection(LPCRITICAL_SECTION cs)
{
    return pthread_mutex_trylock(ios_cs_mutex(cs)) == 0;
}

// ===========================================================================
// threads
// ===========================================================================
static std::atomic<DWORD> s_nextThreadId{1};

static void *ios_thread_entry(void *arg)
{
    IosHandle *h = (IosHandle *)arg;
    pthread_mutex_lock(&h->u.thread.m);
    while (!h->u.thread.started)
        pthread_cond_wait(&h->u.thread.c, &h->u.thread.m);
    pthread_mutex_unlock(&h->u.thread.m);
    DWORD rc = h->u.thread.start(h->u.thread.param);
    pthread_mutex_lock(&h->u.thread.m);
    h->u.thread.exitCode = rc;
    h->u.thread.done = TRUE;
    pthread_cond_broadcast(&h->u.thread.c);
    pthread_mutex_unlock(&h->u.thread.m);
    return NULL;
}

HANDLE CreateThread(LPSECURITY_ATTRIBUTES, SIZE_T stackSize, LPTHREAD_START_ROUTINE start,
                    LPVOID param, DWORD flags, LPDWORD threadId)
{
    IosHandle *h = ios_alloc_handle(IOS_H_THREAD);
    if (!h) { SetLastError(ERROR_NOT_ENOUGH_MEMORY); return NULL; }
    h->u.thread.start = start;
    h->u.thread.param = param;
    h->u.thread.threadId = s_nextThreadId.fetch_add(1);
    h->u.thread.started = (flags & CREATE_SUSPENDED) ? FALSE : TRUE;
    h->u.thread.done = FALSE;
    h->u.thread.exitCode = STILL_ACTIVE;
    h->u.thread.joined = FALSE;
    pthread_mutex_init(&h->u.thread.m, NULL);
    pthread_cond_init(&h->u.thread.c, NULL);

    size_t stack = stackSize ? (size_t)stackSize : 0x100000; // default 1MB
    if (stack < 0x20000) stack = 0x20000;                    // floor 128KB
    // pthread_attr_setstacksize needs a multiple of the 16K page size.
    stack = (stack + 0x3FFF) & ~(size_t)0x3FFF;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, stack);
    if (pthread_create(&h->u.thread.th, &attr, ios_thread_entry, h) != 0) {
        pthread_attr_destroy(&attr);
        pthread_mutex_destroy(&h->u.thread.m);
        pthread_cond_destroy(&h->u.thread.c);
        free(h);
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return NULL;
    }
    pthread_attr_destroy(&attr);
    // The engine identifies threads by GetCurrentThreadId(), which on iOS
    // returns the real Darwin TID (pthread_threadid_np). The synthetic
    // counter above is a different ID space, so Sys_IsRenderThread() (and
    // every other Is*Thread check) could never match: DB_SyncXAssets
    // asserts Sys_IsMainThread() || Sys_IsRenderThread() and traps with
    // SIGTRAP. Store the real TID so the two agree; keep the synthetic
    // value if the lookup ever fails.
    uint64_t realTid = 0;
    if (pthread_threadid_np(h->u.thread.th, &realTid) == 0 && realTid != 0)
        h->u.thread.threadId = (DWORD)realTid;
    if (threadId) *threadId = h->u.thread.threadId;
    return (HANDLE)h;
}

DWORD ResumeThread(HANDLE handle)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_THREAD) return (DWORD)-1;
    pthread_mutex_lock(&h->u.thread.m);
    if (h->u.thread.started) { pthread_mutex_unlock(&h->u.thread.m); return 0; }
    h->u.thread.started = TRUE;
    pthread_cond_broadcast(&h->u.thread.c);
    pthread_mutex_unlock(&h->u.thread.m);
    return 1;
}

DWORD SuspendThread(HANDLE) { return (DWORD)-1; } // fatal-error path only
BOOL TerminateThread(HANDLE, DWORD) { return FALSE; }

DWORD GetCurrentThreadId(void)
{
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    return (DWORD)tid;
}

DWORD GetCurrentProcessId(void) { return (DWORD)getpid(); }

HANDLE GetCurrentThread(void) { return (HANDLE)(intptr_t)-2; } // Win32 pseudo-handle
HANDLE GetCurrentProcess(void) { return (HANDLE)(intptr_t)-1; } // Win32 pseudo-handle

// All online cores, as a Win32 affinity mask.
static DWORD_PTR ios_cpu_mask(void)
{
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 1;
    if (ncpu >= 64) return ~(DWORD_PTR)0;
    return ((DWORD_PTR)1 << ncpu) - 1;
}

BOOL DuplicateHandle(HANDLE, HANDLE src, HANDLE, LPHANDLE dst, DWORD, BOOL, DWORD)
{
    if (!dst) return FALSE;
    if (src == (HANDLE)(intptr_t)-2) {
        // Sys_InitMainThread duplicates the current (main) thread handle.
        // Give it a real thread record for the main thread (never joined:
        // CloseHandle on it only destroys its mutex/cond).
        IosHandle *h = ios_alloc_handle(IOS_H_THREAD);
        if (!h) return FALSE;
        h->u.thread.th = pthread_self();
        h->u.thread.threadId = GetCurrentThreadId();
        h->u.thread.started = TRUE;
        h->u.thread.done = FALSE;
        h->u.thread.exitCode = STILL_ACTIVE;
        h->u.thread.joined = TRUE;
        pthread_mutex_init(&h->u.thread.m, NULL);
        pthread_cond_init(&h->u.thread.c, NULL);
        *dst = (HANDLE)h;
        return TRUE;
    }
    *dst = src;
    return TRUE;
}

DWORD_PTR SetThreadAffinityMask(HANDLE, DWORD_PTR)
{
    // No thread-affinity control on iOS; report the full mask as the
    // "previous" mask so Win_UnlockThreadAffinity restores all cores.
    return ios_cpu_mask();
}

BOOL GetProcessAffinityMask(HANDLE, DWORD_PTR *processMask, DWORD_PTR *systemMask)
{
    if (processMask) *processMask = ios_cpu_mask();
    if (systemMask) *systemMask = ios_cpu_mask();
    return TRUE;
}

BOOL GetExitCodeThread(HANDLE handle, LPDWORD exitCode)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_THREAD || !exitCode) return FALSE;
    pthread_mutex_lock(&h->u.thread.m);
    *exitCode = h->u.thread.done ? h->u.thread.exitCode : STILL_ACTIVE;
    pthread_mutex_unlock(&h->u.thread.m);
    return TRUE;
}

BOOL SetThreadPriority(HANDLE, int) { return TRUE; }
DWORD SetThreadIdealProcessor(HANDLE, DWORD) { return 0; }

// ===========================================================================
// wait
// ===========================================================================
DWORD WaitForSingleObject(HANDLE handle, DWORD ms)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h) return 0xFFFFFFFFu; // WAIT_FAILED
    if (h->kind == IOS_H_EVENT) {
        pthread_mutex_lock(&h->u.ev.m);
        DWORD rc = WAIT_OBJECT_0;
        const unsigned gen0 = h->u.ev.pulseGen;
        if (ms == INFINITE) {
            while (!h->u.ev.signaled &&
                   !(h->u.ev.pulseGen != gen0 && h->u.ev.pulseReleased > 0))
                pthread_cond_wait(&h->u.ev.c, &h->u.ev.m);
            if (!h->u.ev.signaled && h->u.ev.pulseReleased != 0xFFFFFFFFu)
                --h->u.ev.pulseReleased;
        } else {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += ms / 1000;
            ts.tv_nsec += (ms % 1000) * 1000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
            while (!h->u.ev.signaled &&
                   !(h->u.ev.pulseGen != gen0 && h->u.ev.pulseReleased > 0)) {
                if (pthread_cond_timedwait(&h->u.ev.c, &h->u.ev.m, &ts) == ETIMEDOUT) {
                    rc = WAIT_TIMEOUT;
                    break;
                }
            }
            if (rc == WAIT_OBJECT_0 && !h->u.ev.signaled &&
                h->u.ev.pulseReleased != 0xFFFFFFFFu && h->u.ev.pulseReleased > 0)
                --h->u.ev.pulseReleased;
        }
        if (rc == WAIT_OBJECT_0 && !h->u.ev.manual) h->u.ev.signaled = FALSE;
        pthread_mutex_unlock(&h->u.ev.m);
        return rc;
    }
    if (h->kind == IOS_H_MUTEX) {
        if (ms == INFINITE) {
            pthread_mutex_lock(&h->u.mutex);
            return WAIT_OBJECT_0;
        }
        struct timespec deadline;
        clock_gettime(CLOCK_MONOTONIC, &deadline);
        deadline.tv_sec += ms / 1000;
        deadline.tv_nsec += (ms % 1000) * 1000000L;
        if (deadline.tv_nsec >= 1000000000L) { deadline.tv_sec += 1; deadline.tv_nsec -= 1000000000L; }
        for (;;) {
            if (pthread_mutex_trylock(&h->u.mutex) == 0) return WAIT_OBJECT_0;
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            if (now.tv_sec > deadline.tv_sec ||
                (now.tv_sec == deadline.tv_sec && now.tv_nsec >= deadline.tv_nsec))
                return WAIT_TIMEOUT;
            struct timespec nap = { 0, 1000000L }; // 1ms
            nanosleep(&nap, NULL);
        }
    }
    if (h->kind == IOS_H_THREAD) {
        pthread_mutex_lock(&h->u.thread.m);
        DWORD rc = WAIT_OBJECT_0;
        if (ms == INFINITE) {
            while (!h->u.thread.done)
                pthread_cond_wait(&h->u.thread.c, &h->u.thread.m);
        } else {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += ms / 1000;
            ts.tv_nsec += (ms % 1000) * 1000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
            while (!h->u.thread.done) {
                if (pthread_cond_timedwait(&h->u.thread.c, &h->u.thread.m, &ts) == ETIMEDOUT) {
                    rc = WAIT_TIMEOUT;
                    break;
                }
            }
        }
        pthread_mutex_unlock(&h->u.thread.m);
        return rc;
    }
    if (h->kind == IOS_H_SEMAPHORE) {
        // Counting semaphore: a successful wait consumes one count.
        pthread_mutex_lock(&h->u.sem.m);
        DWORD rc = WAIT_OBJECT_0;
        if (ms == INFINITE) {
            while (h->u.sem.count <= 0)
                pthread_cond_wait(&h->u.sem.c, &h->u.sem.m);
        } else {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += ms / 1000;
            ts.tv_nsec += (ms % 1000) * 1000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
            while (h->u.sem.count <= 0) {
                if (pthread_cond_timedwait(&h->u.sem.c, &h->u.sem.m, &ts) == ETIMEDOUT) {
                    rc = WAIT_TIMEOUT;
                    break;
                }
            }
        }
        if (rc == WAIT_OBJECT_0) h->u.sem.count--;
        pthread_mutex_unlock(&h->u.sem.m);
        return rc;
    }
    return WAIT_OBJECT_0;
}

BOOL CloseHandle(HANDLE handle)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h) return FALSE;
    switch (h->kind) {
    case IOS_H_EVENT:
        pthread_mutex_destroy(&h->u.ev.m);
        pthread_cond_destroy(&h->u.ev.c);
        break;
    case IOS_H_MUTEX:
        pthread_mutex_destroy(&h->u.mutex);
        break;
    case IOS_H_THREAD: {
        pthread_mutex_lock(&h->u.thread.m);
        BOOL done = h->u.thread.done;
        BOOL joined = h->u.thread.joined;
        pthread_mutex_unlock(&h->u.thread.m);
        if (!joined) {
            if (done) pthread_join(h->u.thread.th, NULL);
            else pthread_detach(h->u.thread.th);
        }
        pthread_mutex_destroy(&h->u.thread.m);
        pthread_cond_destroy(&h->u.thread.c);
        break;
    }
    case IOS_H_FILE:
        if (h->u.fd >= 0) close(h->u.fd);
        break;
    case IOS_H_FIND:
        if (h->u.find.dir) closedir(h->u.find.dir);
        break;
    case IOS_H_SEMAPHORE:
        pthread_mutex_destroy(&h->u.sem.m);
        pthread_cond_destroy(&h->u.sem.c);
        break;
    }
    free(h);
    return TRUE;
}

// ===========================================================================
// time
// ===========================================================================
void Sleep(DWORD ms)
{
    struct timespec ts = { (time_t)(ms / 1000), (long)(ms % 1000) * 1000000L };
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) { }
}

BOOL SwitchToThread(void) { sched_yield(); return TRUE; }

UINT timeBeginPeriod(UINT) { return 0; }
UINT timeEndPeriod(UINT) { return 0; }

BOOL QueryPerformanceCounter(LARGE_INTEGER *count)
{
    if (!count) return FALSE;
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    count->QuadPart = (LONGLONG)ts.tv_sec * 1000000000LL + ts.tv_nsec;
    return TRUE;
}

void GetSystemTime(LPSYSTEMTIME t)
{
    if (!t) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    gmtime_r(&tv.tv_sec, &tmv);
    t->wYear = (WORD)(tmv.tm_year + 1900);
    t->wMonth = (WORD)(tmv.tm_mon + 1);
    t->wDayOfWeek = (WORD)tmv.tm_wday;
    t->wDay = (WORD)tmv.tm_mday;
    t->wHour = (WORD)tmv.tm_hour;
    t->wMinute = (WORD)tmv.tm_min;
    t->wSecond = (WORD)tmv.tm_sec;
    t->wMilliseconds = (WORD)(tv.tv_usec / 1000);
}

void GetSystemTimeAsFileTime(LPFILETIME t)
{
    if (!t) return;
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t ft = ios_filetime_from_unix(tv.tv_sec) + (uint64_t)tv.tv_usec * 10;
    t->dwLowDateTime = (DWORD)(ft & 0xFFFFFFFFu);
    t->dwHighDateTime = (DWORD)(ft >> 32);
}

BOOL SystemTimeToFileTime(const SYSTEMTIME *st, LPFILETIME ft)
{
    if (!st || !ft) return FALSE;
    struct tm tmv = {};
    tmv.tm_year = st->wYear - 1900;
    tmv.tm_mon = st->wMonth - 1;
    tmv.tm_mday = st->wDay;
    tmv.tm_hour = st->wHour;
    tmv.tm_min = st->wMinute;
    tmv.tm_sec = st->wSecond;
    time_t t = timegm(&tmv);
    if (t == (time_t)-1) return FALSE;
    uint64_t v = ios_filetime_from_unix(t) + (uint64_t)st->wMilliseconds * 10000;
    ft->dwLowDateTime = (DWORD)(v & 0xFFFFFFFFu);
    ft->dwHighDateTime = (DWORD)(v >> 32);
    return TRUE;
}

LONG CompareFileTime(const FILETIME *a, const FILETIME *b)
{
    uint64_t av = ((uint64_t)a->dwHighDateTime << 32) | a->dwLowDateTime;
    uint64_t bv = ((uint64_t)b->dwHighDateTime << 32) | b->dwLowDateTime;
    if (av < bv) return -1;
    if (av > bv) return 1;
    return 0;
}

BOOL GetVersionExA(LPOSVERSIONINFOA info)
{
    if (!info) return FALSE;
    info->dwMajorVersion = 6;
    info->dwMinorVersion = 1;
    info->dwBuildNumber = 7601;
    info->dwPlatformId = VER_PLATFORM_WIN32_NT;
    strcpy(info->szCSDVersion, "Service Pack 1");
    return TRUE;
}

void ExitProcess(UINT code) { exit((int)code); }

void OutputDebugStringA(LPCSTR str)
{
    if (str) fputs(str, stderr);
}

DWORD FormatMessageA(DWORD, LPCVOID, DWORD messageId, DWORD, LPSTR buffer, DWORD size, va_list *)
{
    if (!buffer || size == 0) return 0;
    snprintf(buffer, size, "error %u", (unsigned)messageId);
    return (DWORD)strlen(buffer);
}

// ===========================================================================
// crypto stubs (arc4random-backed, like the Switch port's /dev/urandom use)
// ===========================================================================
BOOL CryptAcquireContextA(HCRYPTPROV *prov, LPCSTR, LPCSTR, DWORD, DWORD)
{
    if (!prov) return FALSE;
    *prov = (HCRYPTPROV)1;
    return TRUE;
}

BOOL CryptGenRandom(HCRYPTPROV, DWORD len, BYTE *buffer)
{
    if (!buffer) return FALSE;
    arc4random_buf(buffer, len);
    return TRUE;
}

BOOL CryptReleaseContext(HCRYPTPROV, DWORD) { return TRUE; }

// ===========================================================================
// files
// ===========================================================================
// FILE272 (build 272, log-system, LOGGING ONLY): every CreateFileA is
// timed (normalize+case-resolve+open) and counted by file class
// (kbz/ff/iwd/bik/audio/other), ok/fail, read/write, slow>10/>50ms.
// Relaxed atomics only; open result, flags and errno seen by the
// engine are unchanged. Diag emits one file272 line per 10s window.
static std::atomic<uint64_t> s_f272Opens{0},s_f272Ok{0},s_f272Fail{0},
 s_f272Read{0},s_f272Write{0},s_f272Slow10{0},s_f272Slow50{0},
 s_f272TotalUs{0},s_f272MaxUs{0};
static std::atomic<uint64_t> s_f272ByClass[6],s_f272FailByClass[6];
static std::atomic<int> s_f272LastErrno{0},s_f272LastFailClass{5};
static void File272Note(const char*path,int ok,int isWrite,uint64_t us,int err){
 int cls=File272Classify(path);
 s_f272Opens.fetch_add(1,std::memory_order_relaxed);
 if(ok)s_f272Ok.fetch_add(1,std::memory_order_relaxed);
 else{s_f272Fail.fetch_add(1,std::memory_order_relaxed);
  s_f272FailByClass[cls].fetch_add(1,std::memory_order_relaxed);
  s_f272LastErrno.store(err,std::memory_order_relaxed);
  s_f272LastFailClass.store(cls,std::memory_order_relaxed);}
 if(isWrite)s_f272Write.fetch_add(1,std::memory_order_relaxed);
 else s_f272Read.fetch_add(1,std::memory_order_relaxed);
 s_f272ByClass[cls].fetch_add(1,std::memory_order_relaxed);
 s_f272TotalUs.fetch_add(us,std::memory_order_relaxed);
 if(us>10000)s_f272Slow10.fetch_add(1,std::memory_order_relaxed);
 if(us>50000)s_f272Slow50.fetch_add(1,std::memory_order_relaxed);
 uint64_t m=s_f272MaxUs.load(std::memory_order_relaxed);
 while(us>m&&!s_f272MaxUs.compare_exchange_weak(m,us,std::memory_order_relaxed)){}
}
extern "C" void IOS_File272Counts(uint64_t out[23]){
 if(!out)return;
 out[0]=s_f272Opens.load(std::memory_order_relaxed);
 out[1]=s_f272Ok.load(std::memory_order_relaxed);
 out[2]=s_f272Fail.load(std::memory_order_relaxed);
 out[3]=s_f272Read.load(std::memory_order_relaxed);
 out[4]=s_f272Write.load(std::memory_order_relaxed);
 out[5]=s_f272Slow10.load(std::memory_order_relaxed);
 out[6]=s_f272Slow50.load(std::memory_order_relaxed);
 out[7]=s_f272TotalUs.load(std::memory_order_relaxed);
 out[8]=s_f272MaxUs.load(std::memory_order_relaxed);
 for(int i=0;i<6;++i){out[9+i]=s_f272ByClass[i].load(std::memory_order_relaxed);
  out[15+i]=s_f272FailByClass[i].load(std::memory_order_relaxed);}
 out[21]=(uint64_t)(int64_t)s_f272LastErrno.load(std::memory_order_relaxed);
 out[22]=(uint64_t)s_f272LastFailClass.load(std::memory_order_relaxed);
}
static uint64_t File272NowUs(void){
 struct timespec ts; clock_gettime(CLOCK_MONOTONIC,&ts);
 return (uint64_t)ts.tv_sec*1000000ULL+(uint64_t)ts.tv_nsec/1000ULL;}
HANDLE CreateFileA(LPCSTR name, DWORD access, DWORD, LPSECURITY_ATTRIBUTES,
                   DWORD creation, DWORD, void *)
{
    uint64_t f272t0 = File272NowUs(); // FILE272 logging only
    char path[1024];
    ios_norm_path(name, path, sizeof(path));
    ios_resolve_case_insensitive(path, sizeof(path));
    int flags = 0;
    if ((access & GENERIC_READ) && (access & GENERIC_WRITE)) flags = O_RDWR;
    else if (access & GENERIC_WRITE) flags = O_WRONLY;
    else flags = O_RDONLY;
    switch (creation) {
    case CREATE_ALWAYS: flags |= O_CREAT | O_TRUNC; break;
    case OPEN_ALWAYS: flags |= O_CREAT; break;
    case CREATE_NEW: flags |= O_CREAT | O_EXCL; break;
    case TRUNCATE_EXISTING: flags |= O_TRUNC; break;
    case OPEN_EXISTING: default: break;
    }
    int fd = open(path, flags, 0666);
    { int f272err = errno; // FILE272: count, then restore errno exactly
      File272Note(path, fd >= 0, (access & GENERIC_WRITE) != 0,
                  File272NowUs() - f272t0, fd < 0 ? f272err : 0);
      errno = f272err; }
    if (fd < 0) {
        // DIAGNOSTIC (casefix-diag-1): 'path' is already the resolved
        // spelling — if it still shows lowercase 'english' the resolver
        // found nothing; if it shows 'English' + ENOENT the file itself
        // is missing; any other errno is a permissions/sandbox failure.
        printf("[ios-diag] CreateFileA FAILED: '%s' errno=%d (%s)\n", path, errno, strerror(errno));
        IOS_CrashLog("CreateFileA FAILED: '%s' errno=%d (%s)", path, errno, strerror(errno));
        s_lastError = (errno == ENOENT) ? ERROR_FILE_NOT_FOUND : ERROR_ACCESS_DENIED;
        return INVALID_HANDLE_VALUE;
    }
    IosHandle *h = ios_alloc_handle(IOS_H_FILE);
    if (!h) { close(fd); SetLastError(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE_VALUE; }
    h->u.fd = fd;
    return (HANDLE)h;
}

BOOL WriteFile(HANDLE handle, LPCVOID buf, DWORD toWrite, LPDWORD written, LPOVERLAPPED)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FILE || !buf) return FALSE;
    ssize_t n = write(h->u.fd, buf, toWrite);
    if (written) *written = (n < 0) ? 0 : (DWORD)n;
    if (n < 0) { s_lastError = ERROR_ACCESS_DENIED; return FALSE; }
    return TRUE;
}

BOOL DeleteFileA(LPCSTR name)
{
    char path[1024];
    ios_norm_path(name, path, sizeof(path));
    return unlink(path) == 0;
}

BOOL RemoveDirectoryA(LPCSTR name)
{
    char path[1024];
    ios_norm_path(name, path, sizeof(path));
    return rmdir(path) == 0;
}

DWORD GetFileAttributesA(LPCSTR name)
{
    char path[1024];
    ios_norm_path(name, path, sizeof(path));
    ios_resolve_case_insensitive(path, sizeof(path));
    struct stat st;
    if (stat(path, &st) != 0) return INVALID_FILE_ATTRIBUTES;
    DWORD attrs = 0;
    if (S_ISDIR(st.st_mode)) attrs |= FILE_ATTRIBUTE_DIRECTORY;
    else attrs |= FILE_ATTRIBUTE_NORMAL;
    if (!(st.st_mode & S_IWUSR)) attrs |= 0x1u; // FILE_ATTRIBUTE_READONLY
    return attrs;
}

BOOL SetFileAttributesA(LPCSTR, DWORD) { return TRUE; }

DWORD GetCurrentDirectoryA(DWORD len, LPSTR buf)
{
    char cwd[1024];
    if (!getcwd(cwd, sizeof(cwd))) return 0;
    DWORD need = (DWORD)strlen(cwd);
    if (!buf || len == 0) return need + 1;
    if (len <= need) {
        memcpy(buf, cwd, len - 1);
        buf[len - 1] = 0;
        return need + 1;
    }
    strcpy(buf, cwd);
    return need;
}

static void ios_fill_find_data(LPWIN32_FIND_DATAA data, const char *name, const struct stat *st)
{
    memset(data, 0, sizeof(*data));
    data->dwFileAttributes = S_ISDIR(st->st_mode) ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
    uint64_t ft = ios_filetime_from_unix(st->st_mtime);
    data->ftLastWriteTime.dwLowDateTime = (DWORD)(ft & 0xFFFFFFFFu);
    data->ftLastWriteTime.dwHighDateTime = (DWORD)(ft >> 32);
    ft = ios_filetime_from_unix(st->st_atime);
    data->ftLastAccessTime.dwLowDateTime = (DWORD)(ft & 0xFFFFFFFFu);
    data->ftLastAccessTime.dwHighDateTime = (DWORD)(ft >> 32);
    ft = ios_filetime_from_unix(st->st_ctime);
    data->ftCreationTime.dwLowDateTime = (DWORD)(ft & 0xFFFFFFFFu);
    data->ftCreationTime.dwHighDateTime = (DWORD)(ft >> 32);
    data->nFileSizeHigh = (DWORD)((uint64_t)st->st_size >> 32);
    data->nFileSizeLow = (DWORD)(st->st_size & 0xFFFFFFFFu);
    strncpy(data->cFileName, name, MAX_PATH - 1);
}

static BOOL ios_find_next_match(IosHandle *h, LPWIN32_FIND_DATAA data)
{
    struct dirent *ent;
    while ((ent = readdir(h->u.find.dir)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        if (!ios_wild_match(h->u.find.pattern, ent->d_name)) continue;
        char full[2048];
        snprintf(full, sizeof(full), "%s/%s", h->u.find.dirPath, ent->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        ios_fill_find_data(data, ent->d_name, &st);
        return TRUE;
    }
    s_lastError = ERROR_NO_MORE_FILES;
    return FALSE;
}

HANDLE FindFirstFileA(LPCSTR pattern, LPWIN32_FIND_DATAA data)
{
    char norm[1024];
    ios_norm_path(pattern, norm, sizeof(norm));
    char dirPart[1024] = ".";
    char patPart[260] = "*";
    const char *slash = strrchr(norm, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - norm);
        if (dlen == 0) strcpy(dirPart, "/");
        else { memcpy(dirPart, norm, dlen); dirPart[dlen] = 0; }
        strncpy(patPart, slash + 1, sizeof(patPart) - 1);
    } else {
        strncpy(patPart, norm, sizeof(patPart) - 1);
    }
    ios_resolve_case_insensitive(dirPart, sizeof(dirPart));
    DIR *dir = opendir(dirPart);
    if (!dir) { s_lastError = ERROR_PATH_NOT_FOUND; return INVALID_HANDLE_VALUE; }
    IosHandle *h = ios_alloc_handle(IOS_H_FIND);
    if (!h) { closedir(dir); SetLastError(ERROR_NOT_ENOUGH_MEMORY); return INVALID_HANDLE_VALUE; }
    h->u.find.dir = dir;
    strncpy(h->u.find.pattern, patPart, sizeof(h->u.find.pattern) - 1);
    strncpy(h->u.find.dirPath, dirPart, sizeof(h->u.find.dirPath) - 1);
    if (!ios_find_next_match(h, data)) {
        closedir(dir);
        free(h);
        return INVALID_HANDLE_VALUE;
    }
    return (HANDLE)h;
}

BOOL FindNextFileA(HANDLE handle, LPWIN32_FIND_DATAA data)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FIND) return FALSE;
    return ios_find_next_match(h, data);
}

BOOL FindClose(HANDLE handle)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FIND) return FALSE;
    closedir(h->u.find.dir);
    h->u.find.dir = NULL;
    free(h);
    return TRUE;
}

DWORD GetModuleFileNameA(HMODULE, LPSTR buf, DWORD len)
{
    if (!buf || len == 0) return 0;
    char path[1024];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return 0;
    size_t n = strlen(path);
    if (n >= len) { memcpy(buf, path, len - 1); buf[len - 1] = 0; return len; }
    strcpy(buf, path);
    return (DWORD)n;
}

HMODULE LoadLibraryA(LPCSTR) { return NULL; }
void *GetProcAddress(HMODULE, LPCSTR) { return NULL; }

// ===========================================================================
// virtual memory (mmap-backed; region table mirrors nx_wincompat's so
// VirtualQuery reports a whole reserved region as one committed block)
// ===========================================================================
static std::mutex s_vmemMutex;
static std::map<void *, size_t> s_vmem; // base -> size

LPVOID VirtualAlloc(LPVOID address, SIZE_T size, DWORD type, DWORD protect)
{
    // MEMFIX commit inside reservation: make pages accessible (reserve is PROT_NONE).
    if (address && (type & MEM_COMMIT) && !(type & MEM_RESERVE)) {
        int prot = PROT_READ | PROT_WRITE;
        if (protect == PAGE_READONLY) prot = PROT_READ;
        else if (protect == PAGE_EXECUTE_READ) prot = PROT_READ | PROT_EXEC;
        else if (protect == PAGE_EXECUTE_READWRITE) prot = PROT_READ | PROT_WRITE | PROT_EXEC;
        else if (protect == PAGE_NOACCESS) prot = PROT_NONE;
        long ps = sysconf(_SC_PAGESIZE); if (ps <= 0) ps = 16384;
        uintptr_t a = (uintptr_t)address & ~(uintptr_t)(ps - 1);
        uintptr_t e = ((uintptr_t)address + size + ps - 1) & ~(uintptr_t)(ps - 1);
        if (e > a && mprotect((void *)a, e - a, prot) != 0) return NULL;
        return address;
    }
    if (!(type & (MEM_RESERVE | MEM_COMMIT))) return NULL;
    if (size == 0) size = 4096;
    size_t rounded = (size + 4095) & ~(size_t)4095;
    int prot = PROT_READ | PROT_WRITE;
    if (protect == PAGE_READONLY) prot = PROT_READ;
    else if (protect == PAGE_EXECUTE_READ) prot = PROT_READ | PROT_EXEC;
    else if (protect == PAGE_EXECUTE_READWRITE) prot = PROT_READ | PROT_WRITE | PROT_EXEC;
    else if (protect == PAGE_NOACCESS) prot = PROT_NONE;
    if ((type & MEM_RESERVE) && !(type & MEM_COMMIT)) prot = PROT_NONE; /*MEMFIX clean reserve*/
    void *p = mmap(NULL, rounded, prot, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return NULL;
    }
    /*MEMFIX: anon mmap is zero-fill on fault; memset dirtied whole arena (PMem 328MB+hunk) into compressed footprint.*/
    {
        std::lock_guard<std::mutex> lock(s_vmemMutex);
        s_vmem[p] = rounded;
    }
    return p;
}

BOOL VirtualFree(LPVOID address, SIZE_T size, DWORD type)
{
    if (type & MEM_RELEASE) {
        std::lock_guard<std::mutex> lock(s_vmemMutex);
        auto it = s_vmem.find(address);
        if (it == s_vmem.end()) return FALSE;
        size_t size = it->second;
        s_vmem.erase(it);
        return munmap(address, size) == 0;
    }
    if (type & MEM_DECOMMIT) {
        /*MEMFIX: return pages, keep mapping; refault reads zero (Windows decommit semantics).*/
        long ps = sysconf(_SC_PAGESIZE); if (ps <= 0) ps = 16384;
        uintptr_t a = ((uintptr_t)address + ps - 1) & ~(uintptr_t)(ps - 1);
        uintptr_t e = (uintptr_t)address + size; e &= ~(uintptr_t)(ps - 1);
        if (e > a) madvise((void *)a, e - a, MADV_DONTNEED);
        return TRUE;
    }
    return TRUE;
}

SIZE_T VirtualQuery(LPCVOID address, PMEMORY_BASIC_INFORMATION buf, SIZE_T)
{
    if (!buf) return 0;
    uintptr_t a = (uintptr_t)address;
    std::lock_guard<std::mutex> lock(s_vmemMutex);
    for (auto &kv : s_vmem) {
        uintptr_t base = (uintptr_t)kv.first;
        size_t size = kv.second;
        if (a >= base && a < base + size) {
            buf->BaseAddress = (PVOID)a;
            buf->AllocationBase = kv.first;
            buf->AllocationProtect = PAGE_READWRITE;
            buf->RegionSize = (base + size) - a;
            buf->State = MEM_COMMIT;
            buf->Protect = PAGE_READWRITE;
            buf->Type = MEM_PRIVATE;
            return sizeof(MEMORY_BASIC_INFORMATION);
        }
    }
    return 0;
}

LPVOID GlobalLock(HGLOBAL mem) { return mem; }
BOOL GlobalUnlock(HGLOBAL) { return TRUE; }

// Every plain fopen in the engine goes through FileWrapper_Open, which the
// Switch port fixes with a -Wl,--wrap=fopen linker redirect
// (nx_wincompat.cpp). Apple's linker has no --wrap, so the iOS port
// normalizes at the choke point instead: backslashes -> '/', then
// case-insensitive resolution — the same two steps CreateFileA does — so
// Windows-style paths (FS_BuildOSPath + FS_ReplaceSeparators emit '\')
// actually open on iOS's case-sensitive filesystem.
extern "C" void ios_normalize_open_path(const char *in, char *out, size_t outSize)
{
    ios_norm_path(in, out, outSize);
    ios_resolve_case_insensitive(out, outSize);
}

// ===========================================================================
// nx_* file compat (src/ios/compat/{io,direct}.h): _findfirst64i32 etc.
// are macro-renamed to these in game TUs.
// ===========================================================================
struct IosNxFind {
    DIR *dir;
    char pattern[260];
    char dirPath[1024];
};

// The engine stores find handles in plain `int` variables (win_common.cpp:
// `int hFile = _findfirst64i32(...)`), which truncates a real 64-bit pointer
// on LP64 — the next _findnext call then dereferences the chopped address
// and segfaults (fault 0x3f83600 on device). Mirror the Switch port
// (nx_wincompat.cpp): hand out small table indices instead, so the handle
// always survives a round trip through an int.
#define IOS_MAX_FINDS 32
static IosNxFind *s_findSlots[IOS_MAX_FINDS];
static std::mutex s_findMutex;

static IosNxFind *ios_find_from_slot(intptr_t handle)
{
    if (handle < 0 || handle >= IOS_MAX_FINDS)
        return NULL;
    std::lock_guard<std::mutex> lock(s_findMutex);
    return s_findSlots[handle];
}

static BOOL ios_nx_find_step(IosNxFind *f, struct _finddata64i32_t *data)
{
    struct dirent *ent;
    while ((ent = readdir(f->dir)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, "..")) continue;
        if (!ios_wild_match(f->pattern, ent->d_name)) continue;
        char full[2048];
        snprintf(full, sizeof(full), "%s/%s", f->dirPath, ent->d_name);
        struct stat st;
        if (stat(full, &st) != 0) continue;
        memset(data, 0, sizeof(*data));
        data->attrib = S_ISDIR(st.st_mode) ? _A_SUBDIR : _A_ARCH;
        data->time_create = (long long)st.st_ctime;
        data->time_access = (long long)st.st_atime;
        data->time_write = (long long)st.st_mtime;
        data->size = (unsigned int)st.st_size;
        strncpy(data->name, ent->d_name, sizeof(data->name) - 1);
        return TRUE;
    }
    return FALSE;
}

extern "C" intptr_t nx_findfirst64i32(const char *pattern, struct _finddata64i32_t *data)
{
    char norm[1024];
    ios_norm_path(pattern, norm, sizeof(norm));
    char dirPart[1024] = ".";
    char patPart[260] = "*";
    const char *slash = strrchr(norm, '/');
    if (slash) {
        size_t dlen = (size_t)(slash - norm);
        if (dlen == 0) strcpy(dirPart, "/");
        else { memcpy(dirPart, norm, dlen); dirPart[dlen] = 0; }
        strncpy(patPart, slash + 1, sizeof(patPart) - 1);
    } else {
        strncpy(patPart, norm, sizeof(patPart) - 1);
    }
    ios_resolve_case_insensitive(dirPart, sizeof(dirPart));
    DIR *dir = opendir(dirPart);
    if (!dir) return -1;
    IosNxFind *f = (IosNxFind *)calloc(1, sizeof(IosNxFind));
    if (!f) { closedir(dir); return -1; }
    f->dir = dir;
    strncpy(f->pattern, patPart, sizeof(f->pattern) - 1);
    strncpy(f->dirPath, dirPart, sizeof(f->dirPath) - 1);
    if (!ios_nx_find_step(f, data)) {
        closedir(dir);
        free(f);
        return -1;
    }
    std::lock_guard<std::mutex> lock(s_findMutex);
    int slot = -1;
    for (int i = 0; i < IOS_MAX_FINDS; ++i) {
        if (!s_findSlots[i]) {
            s_findSlots[i] = f;
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        closedir(dir);
        free(f);
        return -1;
    }
    return (intptr_t)slot;
}

extern "C" int nx_findnext64i32(intptr_t handle, struct _finddata64i32_t *data)
{
    IosNxFind *f = ios_find_from_slot(handle);
    if (!f || !data) return -1;
    return ios_nx_find_step(f, data) ? 0 : -1;
}

extern "C" int nx_findclose(intptr_t handle)
{
    if (handle < 0 || handle >= IOS_MAX_FINDS) return -1;
    std::lock_guard<std::mutex> lock(s_findMutex);
    IosNxFind *f = s_findSlots[handle];
    if (!f) return -1;
    s_findSlots[handle] = NULL;
    closedir(f->dir);
    free(f);
    return 0;
}

extern "C" int nx_mkdir_compat(const char *path)
{
    char buf[1024];
    ios_norm_path(path, buf, sizeof(buf));
    return mkdir(buf, 0777);
}

extern "C" char *nx_getcwd_compat(char *buf, int size)
{
    return getcwd(buf, (size_t)size);
}

// ===========================================================================
// nxws_* socket compat (src/ios/compat/winsock.h)
// ===========================================================================
static int ios_map_wsa_errno(int e)
{
    switch (e) {
    case 0: return 0;
    case EINTR: return 10004;
    case EBADF: return 10009;
    case EACCES: return 10013;
    case EFAULT: return 10014;
    case EINVAL: return 10022;
    case EMFILE: return 10024;
    case EWOULDBLOCK: return 10035;
    case EPIPE: return 10032;
    case ECONNRESET: return 10054;
    case ETIMEDOUT: return 10060;
    case ECONNREFUSED: return 10061;
    default: return e;
    }
}

extern "C" int nxws_WSAGetLastError(void)
{
    int e = ios_map_wsa_errno(errno);
    return e ? e : (int)s_lastError;
}

extern "C" int nxws_closesocket(SOCKET s)
{
    return close((int)s);
}

// ===========================================================================
// remaining kernel32 bits (link run 46591905205): tick count, performance
// counter frequency, error mode, exception filter, system/memory info,
// process heap, file positioning/reads. Signatures match
// src/ios/compat/windows.h, mirroring src/nx/nx_wincompat.cpp.
// ===========================================================================
DWORD GetTickCount(void) { return timeGetTime(); }

ULONGLONG GetTickCount64(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (ULONGLONG)ts.tv_sec * 1000ull + (ULONGLONG)ts.tv_nsec / 1000000ull;
}

UINT SetErrorMode(UINT) { return 0; }

LPTOP_LEVEL_EXCEPTION_FILTER SetUnhandledExceptionFilter(LPTOP_LEVEL_EXCEPTION_FILTER)
{
    return NULL; // no Win32 unhandled-exception filter on iOS
}

BOOL QueryPerformanceFrequency(LARGE_INTEGER *freq)
{
    if (!freq) return FALSE;
    // QueryPerformanceCounter reports CLOCK_MONOTONIC nanoseconds.
    freq->QuadPart = 1000000000LL;
    return TRUE;
}

void GetSystemInfo(LPSYSTEM_INFO info)
{
    if (!info) return;
    memset(info, 0, sizeof(*info));
    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    if (ncpu < 1) ncpu = 1;
    if (ncpu > 64) ncpu = 64;
    info->dwPageSize = (DWORD)getpagesize();
    info->dwNumberOfProcessors = (DWORD)ncpu;
    info->dwActiveProcessorMask = ios_cpu_mask();
    info->dwAllocationGranularity = 0x4000; // iOS arm64 page size
    info->wProcessorLevel = 8; // ARMv8
}

void GlobalMemoryStatus(LPMEMORYSTATUS status)
{
    if (!status) return;
    uint64_t total = 0, avail = 0;
    size_t len = sizeof(total);
    if (sysctlbyname("hw.memsize", &total, &len, NULL, 0) != 0)
        total = 4ull * 1024 * 1024 * 1024;
    vm_statistics64_data_t vmstat;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64,
                          (host_info64_t)&vmstat, &count) == KERN_SUCCESS) {
        vm_size_t page = 0;
        host_page_size(mach_host_self(), &page);
        avail = (uint64_t)(vmstat.free_count + vmstat.inactive_count) * page;
    } else {
        avail = total / 2;
    }
    status->dwLength = sizeof(*status);
    status->dwMemoryLoad = total ? (DWORD)(100 - avail * 100 / total) : 0;
    status->dwTotalPhys = (SIZE_T)total;
    status->dwAvailPhys = (SIZE_T)avail;
    status->dwTotalPageFile = (SIZE_T)total;
    status->dwAvailPageFile = (SIZE_T)avail;
    status->dwTotalVirtual = (SIZE_T)total;
    status->dwAvailVirtual = (SIZE_T)avail;
}

static int s_iosDummyHeap;
HANDLE GetProcessHeap(void) { return (HANDLE)&s_iosDummyHeap; }

LPVOID HeapAlloc(HANDLE, DWORD flags, SIZE_T size)
{
    return (flags & HEAP_ZERO_MEMORY) ? calloc(1, size) : malloc(size);
}

BOOL HeapFree(HANDLE, DWORD, LPVOID mem) { free(mem); return TRUE; }

BOOL FreeLibrary(HMODULE) { return TRUE; }

DWORD SetFilePointer(HANDLE handle, LONG dist, PLONG distHigh, DWORD method)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FILE) return INVALID_SET_FILE_POINTER;
    int whence = method == FILE_BEGIN ? SEEK_SET : method == FILE_CURRENT ? SEEK_CUR : SEEK_END;
    int64_t offset = distHigh ? (int64_t)(((uint64_t)(uint32_t)*distHigh << 32) | (uint32_t)dist)
                              : (int64_t)dist;
    off_t r = lseek(h->u.fd, (off_t)offset, whence);
    if (r < 0) return INVALID_SET_FILE_POINTER;
    if (distHigh) *distHigh = (LONG)((uint64_t)r >> 32);
    return (DWORD)r;
}

BOOL ReadFile(HANDLE handle, LPVOID buf, DWORD toRead, LPDWORD readOut, LPOVERLAPPED ov)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FILE) { SetLastError(ERROR_INVALID_HANDLE); return FALSE; }
    ssize_t n;
    if (ov) {
        // Positional read with Windows end-of-file semantics: reading at or
        // past EOF is success with zero bytes, not an error.
        off_t offset = (off_t)(((uint64_t)ov->OffsetHigh << 32) | ov->Offset);
        struct stat st;
        if (fstat(h->u.fd, &st) != 0) { SetLastError(ERROR_ACCESS_DENIED); return FALSE; }
        if (offset >= st.st_size) {
            n = 0;
        } else {
            off_t remain = st.st_size - offset;
            if ((off_t)toRead > remain) toRead = (DWORD)remain;
            n = pread(h->u.fd, buf, toRead, offset);
        }
        if (n >= 0) {
            ov->Internal = 0;
            ov->InternalHigh = (ULONG_PTR)n;
            if (ov->hEvent) SetEvent(ov->hEvent);
        }
    } else {
        n = read(h->u.fd, buf, toRead);
    }
    if (n < 0) { SetLastError(ERROR_ACCESS_DENIED); return FALSE; }
    if (readOut) *readOut = (DWORD)n;
    return TRUE;
}

DWORD GetFileSize(HANDLE handle, LPDWORD sizeHigh)
{
    IosHandle *h = (IosHandle *)handle;
    if (!h || h->kind != IOS_H_FILE) return INVALID_FILE_SIZE;
    struct stat st;
    if (fstat(h->u.fd, &st) != 0) return INVALID_FILE_SIZE;
    if (sizeHigh) *sizeHigh = (DWORD)((uint64_t)st.st_size >> 32);
    return (DWORD)st.st_size;
}

// ===========================================================================
// ShlObj: user folders live under the app sandbox ($HOME/Documents).
// ===========================================================================
HRESULT SHGetFolderPathA(HWND, int, HANDLE, DWORD, LPSTR path)
{
    const char *home = getenv("HOME");
    if (!home) home = "";
    snprintf(path, MAX_PATH, "%s/Documents", home);
    mkdir(path, 0777);
    return S_OK;
}

// ===========================================================================
// nxws_* socket compat, continued (link run 46591905205).
// winsock.h macro-renames select/setsockopt/ioctlsocket/getsockopt/
// closesocket to these wrappers in game TUs, so the native calls below
// need the macros undone first or they would recurse into themselves.
// ===========================================================================
#undef select
#undef setsockopt
#undef getsockopt
#undef ioctlsocket
#undef closesocket

static int ios_nxws_fail(void)
{
    s_lastError = ios_map_wsa_errno(errno);
    return -1;
}

extern "C" int nxws_WSAStartup(unsigned short, WSADATA *data)
{
    if (data) memset(data, 0, sizeof(*data));
    return 0; // no explicit socket init needed on iOS
}

extern "C" int nxws_ioctlsocket(SOCKET s, long cmd, void *argp)
{
    if ((unsigned int)cmd == 0x8004667eu) { // winsock FIONBIO
        int enable = argp && *(unsigned int *)argp != 0;
        int flags = fcntl(s, F_GETFL, 0);
        if (flags < 0) return ios_nxws_fail();
        flags = enable ? (flags | O_NONBLOCK) : (flags & ~O_NONBLOCK);
        if (fcntl(s, F_SETFL, flags) < 0) return ios_nxws_fail();
        return 0;
    }
    s_lastError = 10022; // WSAEINVAL
    return -1;
}

static int ios_nxws_xlat_opt(int level, int optname, int *nlevel, int *nopt)
{
    if (level == 0xFFFF) { // winsock SOL_SOCKET
        *nlevel = SOL_SOCKET;
        switch (optname) {
        case 0x0020: *nopt = SO_BROADCAST; return 0;
        case 0x0004: *nopt = SO_REUSEADDR; return 0;
        case 0x1001: *nopt = SO_SNDBUF; return 0;
        case 0x1002: *nopt = SO_RCVBUF; return 0;
        default: return -1;
        }
    }
    *nlevel = level;
    *nopt = optname;
    return 0;
}

extern "C" int nxws_setsockopt(SOCKET s, int level, int optname, const void *optval, int optlen)
{
    int nlevel, nopt;
    if (ios_nxws_xlat_opt(level, optname, &nlevel, &nopt) != 0)
        return 0; // ignore unknown winsock options
    int r = setsockopt(s, nlevel, nopt, optval, (socklen_t)optlen);
    return r < 0 ? ios_nxws_fail() : r;
}

extern "C" int nxws_fdisset(SOCKET s, fd_set *set)
{
    return (s >= 0 && s < FD_SETSIZE) ? FD_ISSET(s, set) : 0;
}

// winsock select ignores nfds (win_net passes 0); compute it here.
extern "C" int nxws_select(int, fd_set *readfds, fd_set *writefds, fd_set *exceptfds, struct timeval *timeout)
{
    int maxFd = -1;
    for (int fd = 0; fd < FD_SETSIZE; ++fd) {
        if ((readfds && FD_ISSET(fd, readfds)) ||
            (writefds && FD_ISSET(fd, writefds)) ||
            (exceptfds && FD_ISSET(fd, exceptfds)))
            maxFd = fd;
    }
    int r = select(maxFd + 1, readfds, writefds, exceptfds, timeout);
    return r < 0 ? ios_nxws_fail() : r;
}
