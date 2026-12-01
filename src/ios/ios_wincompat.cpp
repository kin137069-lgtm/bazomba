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

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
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
enum IosHandleKind { IOS_H_EVENT, IOS_H_MUTEX, IOS_H_THREAD, IOS_H_FILE, IOS_H_FIND };

struct IosEvent {
    pthread_mutex_t m;
    pthread_cond_t c;
    BOOL manual;
    BOOL signaled;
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

struct IosHandle {
    IosHandleKind kind;
    union {
        IosEvent ev;
        pthread_mutex_t mutex;
        IosThread thread;
        int fd;
        IosFind find;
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
    if (h->u.ev.signaled) {
        // A pulse releases waiters but does not latch the signal.
        pthread_cond_broadcast(&h->u.ev.c);
        h->u.ev.signaled = FALSE;
    }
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
        if (ms == INFINITE) {
            while (!h->u.ev.signaled)
                pthread_cond_wait(&h->u.ev.c, &h->u.ev.m);
        } else {
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += ms / 1000;
            ts.tv_nsec += (ms % 1000) * 1000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec += 1; ts.tv_nsec -= 1000000000L; }
            while (!h->u.ev.signaled) {
                if (pthread_cond_timedwait(&h->u.ev.c, &h->u.ev.m, &ts) == ETIMEDOUT) {
                    rc = WAIT_TIMEOUT;
                    break;
                }
            }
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
HANDLE CreateFileA(LPCSTR name, DWORD access, DWORD, LPSECURITY_ATTRIBUTES,
                   DWORD creation, DWORD, void *)
{
    char path[1024];
    ios_norm_path(name, path, sizeof(path));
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
    if (fd < 0) {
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
    // Committing inside a prior reservation: memory is already backed.
    if (address && (type & MEM_COMMIT) && !(type & MEM_RESERVE))
        return address;
    if (!(type & (MEM_RESERVE | MEM_COMMIT))) return NULL;
    if (size == 0) size = 4096;
    size_t rounded = (size + 4095) & ~(size_t)4095;
    int prot = PROT_READ | PROT_WRITE;
    if (protect == PAGE_READONLY) prot = PROT_READ;
    else if (protect == PAGE_EXECUTE_READ) prot = PROT_READ | PROT_EXEC;
    else if (protect == PAGE_EXECUTE_READWRITE) prot = PROT_READ | PROT_WRITE | PROT_EXEC;
    else if (protect == PAGE_NOACCESS) prot = PROT_NONE;
    void *p = mmap(NULL, rounded, prot, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) {
        SetLastError(ERROR_NOT_ENOUGH_MEMORY);
        return NULL;
    }
    memset(p, 0, rounded);
    {
        std::lock_guard<std::mutex> lock(s_vmemMutex);
        s_vmem[p] = rounded;
    }
    return p;
}

BOOL VirtualFree(LPVOID address, SIZE_T, DWORD type)
{
    if (type & MEM_RELEASE) {
        std::lock_guard<std::mutex> lock(s_vmemMutex);
        auto it = s_vmem.find(address);
        if (it == s_vmem.end()) return FALSE;
        size_t size = it->second;
        s_vmem.erase(it);
        return munmap(address, size) == 0;
    }
    // MEM_DECOMMIT keeps the mapping (our reserve already committed real
    // memory), so it is a no-op.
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

// ===========================================================================
// nx_* file compat (src/ios/compat/{io,direct}.h): _findfirst64i32 etc.
// are macro-renamed to these in game TUs.
// ===========================================================================
struct IosNxFind {
    DIR *dir;
    char pattern[260];
    char dirPath[1024];
};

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
    return (intptr_t)f;
}

extern "C" int nx_findnext64i32(intptr_t handle, struct _finddata64i32_t *data)
{
    IosNxFind *f = (IosNxFind *)handle;
    if (!f || !data) return -1;
    return ios_nx_find_step(f, data) ? 0 : -1;
}

extern "C" int nx_findclose(intptr_t handle)
{
    IosNxFind *f = (IosNxFind *)handle;
    if (!f) return -1;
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
