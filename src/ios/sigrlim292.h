// sigrlim292.h - build 292 log-system tools, LOGGING ONLY.
// sig292: signal-disposition census per 10s (custom/default/ignore
// counts over 12 signals, crash-signal custom count, SA_SIGINFO
// count, blocked/pending counts on this thread, handler-set hash
// flips with no addresses logged; sigaction/pthread_sigmask/
// sigpending are QUERIED only, nothing is installed or changed).
// Whether the crash handler was overwritten, uninstalled or masked
// behind a crash with no crash-report was invisible: dyld284 sees
// injected images, nothing sees signal state.
// rlim292: resource-limit census per 10s (RLIMIT_NOFILE/STACK/CORE/
// CPU/FSIZE soft limits, -1 = infinity, process priority, limit-set
// hash flips; getrlimit/getpriority reads only). A low FD ceiling,
// CPU/file-size limit or core setting behind EMFILE, SIGXCPU/
// SIGXFSZ kills and outsider variance was invisible: fd279 counts
// open FDs, nothing sees the ceiling they hit.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_SIGRLIM292_H
#define BAZOMBA_SIGRLIM292_H
#include <cstdint>
struct Sig292Window{uint64_t samples=0;
 int customLast=0,customMin=0,customMax=0;
 int defaultLast=0,ignoreLast=0,crashCustomLast=0;
 int siginfoLast=0,blockedLast=0,blockedMax=0;
 uint64_t pendingSamples=0,hashFlips=0;uint64_t hashLast=0;};
static inline void Sig292Add(Sig292Window&w,int custom,
 int def,int ign,int crashCustom,int siginfo,int blocked,
 int pending,uint64_t hash){
 if(!w.samples){w.customMin=custom;w.customMax=custom;
  w.hashLast=hash;}
 ++w.samples;
 w.customLast=custom;w.defaultLast=def;w.ignoreLast=ign;
 w.crashCustomLast=crashCustom;w.siginfoLast=siginfo;
 w.blockedLast=blocked;
 if(custom<w.customMin)w.customMin=custom;
 if(custom>w.customMax)w.customMax=custom;
 if(blocked>w.blockedMax)w.blockedMax=blocked;
 if(pending)++w.pendingSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Sig292Summary{const char*shape="no-samples";};
static inline Sig292Summary Sig292Summarize(
 const Sig292Window&w){
 Sig292Summary s;if(!w.samples)return s;
 if(w.hashFlips)s.shape="sig-handler-changed-window";
 else if(w.crashCustomLast<5)
  s.shape="sig-crash-handler-missing-window";
 else if(w.pendingSamples)s.shape="sig-pending-window";
 else if(w.blockedMax>0)s.shape="sig-blocked-window";
 else if(w.ignoreLast>=4)s.shape="sig-ignore-heavy-window";
 else s.shape="sig-normal";
 return s;}
struct Rlim292Window{uint64_t samples=0;
 long long nofileLast=-1,nofileMin=-1;
 long long stackMBLast=-1,coreMBLast=-1;
 long long cpuSecLast=-1,fsizeMBLast=-1;
 int priorityLast=0,priorityMin=0,priorityMax=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Rlim292Add(Rlim292Window&w,long long nofile,
 long long stackMB,long long coreMB,long long cpuSec,
 long long fsizeMB,int priority,uint64_t hash){
 if(!w.samples){w.nofileMin=nofile;w.priorityMin=priority;
  w.priorityMax=priority;w.hashLast=hash;}
 ++w.samples;
 w.nofileLast=nofile;w.stackMBLast=stackMB;
 w.coreMBLast=coreMB;w.cpuSecLast=cpuSec;
 w.fsizeMBLast=fsizeMB;w.priorityLast=priority;
 if(nofile>=0&&(w.nofileMin<0||nofile<w.nofileMin))
  w.nofileMin=nofile;
 if(priority<w.priorityMin)w.priorityMin=priority;
 if(priority>w.priorityMax)w.priorityMax=priority;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Rlim292Summary{const char*shape="no-samples";};
static inline Rlim292Summary Rlim292Summarize(
 const Rlim292Window&w){
 Rlim292Summary s;if(!w.samples)return s;
 if(w.hashFlips)s.shape="rlim-changed-window";
 else if(w.nofileMin>=0&&w.nofileMin<256)
  s.shape="rlim-nofile-low-window";
 else if(w.cpuSecLast>=0)s.shape="rlim-cpu-limited-window";
 else if(w.fsizeMBLast>=0)s.shape="rlim-fsize-limited-window";
 else if(w.coreMBLast!=0)s.shape="rlim-core-enabled-window";
 else s.shape="rlim-normal";
 return s;}
#endif
