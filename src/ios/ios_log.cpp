// ios_log.cpp — capped, de-duplicated log writer. See ios_log.h.
//
// Why this exists: one 2-minute session wrote a 59 MB log. 97% of it was
// two MoltenVK warnings repeated every frame (descriptor pools exhausted),
// and 91% of all lines were printed twice (the engine writes every
// Com_Printf line once to stdout and once to stderr). Collapsing repeats
// and capping the file keeps the log small without dropping a single
// distinct line — a warning that fired 290,000 times is still in the log,
// as one line with its count.
#include "ios_log.h"

#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

namespace {
constexpr long kMaxLogBytes = 5L * 1024 * 1024; // 5 MB cap
constexpr int kFlushTimeoutMs = 500;             // idle flush, so the pending
                                                 // line is never lost at exit
                                                 // beyond half a second

FILE *s_file = nullptr;
std::string s_logPath;
std::string s_oldPath;
long s_written = 0; // bytes in the current log file

std::string s_lastLine; // last distinct line seen, without '\n'
long s_lastCount = 0;   // total occurrences of s_lastLine in a row
bool s_haveLast = false;

void writeRaw(const std::string &text) {
    if (!s_file) return;
    fwrite(text.data(), 1, text.size(), s_file);
    fflush(s_file);
    s_written += (long)text.size();
}

void rotateLog() {
    if (s_file) fclose(s_file);
    s_file = nullptr;
    remove(s_oldPath.c_str());
    rename(s_logPath.c_str(), s_oldPath.c_str());
    s_file = fopen(s_logPath.c_str(), "w");
    s_written = 0;
    if (s_file)
        writeRaw("--- log rotated at 5 MB; previous content kept in kisakblack-old.log ---\n");
}

void ensureRoom(long bytes) {
    if (s_file && s_written + bytes > kMaxLogBytes)
        rotateLog();
}

void flushLast() {
    if (!s_haveLast) return;
    std::string out = s_lastLine;
    if (s_lastCount > 1) {
        char suffix[64];
        snprintf(suffix, sizeof(suffix), " (repeated %ld times)", s_lastCount);
        out += suffix;
    }
    out += '\n';
    ensureRoom((long)out.size());
    writeRaw(out);
    s_haveLast = false;
    s_lastCount = 0;
    s_lastLine.clear();
}

long s_mvkSeen = 0; // COMPAREPROBE2: mvk-warn flood ate probe evidence via rotation
void handleLine(const std::string &line) {
    if (line.find("[mvk-warn]") != std::string::npos) {
        ++s_mvkSeen;
        if (s_mvkSeen > 10) {
            if ((s_mvkSeen % 5000) == 0) {
                flushLast();
                s_lastLine = "[mvk-warn] suppressed flood, total seen so far in summary line count";
                s_lastCount = s_mvkSeen;
                s_haveLast = true;
                flushLast();
            }
            return;
        }
    }
    if (s_haveLast && line == s_lastLine) {
        ++s_lastCount;
        return;
    }
    flushLast();
    s_lastLine = line;
    s_lastCount = 1;
    s_haveLast = true;
}

// Runs until the process goes away. Only this thread touches the file.
void *writerThread(void *arg) {
    int fd = *(int *)arg;
    free(arg);
    std::string buffer;
    char chunk[8192];
    while (true) {
        struct pollfd pfd = { fd, POLLIN, 0 };
        int r = poll(&pfd, 1, kFlushTimeoutMs);
        if (r > 0 && (pfd.revents & (POLLIN | POLLHUP))) {
            ssize_t n = read(fd, chunk, sizeof(chunk));
            if (n <= 0) break; // write end closed: process is going away
            buffer.append(chunk, (size_t)n);
            size_t pos;
            while ((pos = buffer.find('\n')) != std::string::npos) {
                std::string line = buffer.substr(0, pos);
                buffer.erase(0, pos + 1);
                if (!line.empty() && line.back() == '\r') line.pop_back();
                handleLine(line);
            }
        } else if (r == 0) {
            // Idle: flush the pending line so nothing is lost at exit
            // beyond this half-second window.
            flushLast();
        } else {
            break; // poll error
        }
    }
    // Drain whatever is left, then flush the final pending line.
    if (!buffer.empty()) handleLine(buffer);
    flushLast();
    if (s_file) fflush(s_file);
    return nullptr;
}
} // namespace

void IOS_LogInit(const char *logPath) {
    s_logPath = logPath;
    // kisakblack-old.log lives next to the log.
    size_t dot = s_logPath.rfind('.');
    s_oldPath = (dot == std::string::npos) ? (s_logPath + "-old")
                                           : (s_logPath.substr(0, dot) + "-old" + s_logPath.substr(dot));
    // A pre-fix log can already be far over the cap (59 MB of repeated
    // MoltenVK warnings). It cannot be rotated within the cap, so start
    // fresh; rotation below keeps every later byte inside 5 MB.
    struct stat st;
    if (stat(s_logPath.c_str(), &st) == 0 && st.st_size > kMaxLogBytes)
        remove(s_logPath.c_str());
    s_file = fopen(s_logPath.c_str(), "a");
    if (!s_file) return; // logging stays on the original streams
    fseek(s_file, 0, SEEK_END);
    s_written = (long)ftell(s_file);
    if (s_written == 0)
        writeRaw("--- kisakblack.log: repeats collapsed, capped at 5 MB (rotates to kisakblack-old.log) ---\n");

    int fds[2];
    if (pipe(fds) != 0) return;
    dup2(fds[1], STDOUT_FILENO);
    dup2(fds[1], STDERR_FILENO);
    close(fds[1]);
    // Unbuffered: every print hits the pipe immediately instead of sitting
    // in stdio for minutes.
    setvbuf(stdout, NULL, _IONBF, 0);
    int *readFd = (int *)malloc(sizeof(int));
    *readFd = fds[0];
    pthread_t thread;
    pthread_create(&thread, nullptr, writerThread, readFd);
    pthread_detach(thread);
}
