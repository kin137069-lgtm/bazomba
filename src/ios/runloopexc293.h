// runloopexc293.h - build 293 log-system tools, LOGGING ONLY.
// runloop293: main-runloop census per 10s (mode class counts
// default/tracking/other/none, mode-set hash flips, ms until next
// timer fire min/last/max; CFRunLoop reads only, mode string never
// logged). A main runloop stuck in tracking mode, with no mode, or
// with its next timer far away behind touch lag, frozen menus and
// stalled loading was invisible: stall279 sees frame gaps, nothing
// sees the runloop state between them.
// exc293: crash-handler census per 10s (NS uncaught-exception
// handler present, C++ terminate handler present, handler-set hash
// flips with no addresses logged; NSGetUncaughtExceptionHandler/
// std::get_terminate are QUERIED only, nothing is installed).
// An overwritten or missing exception/terminate handler behind a
// crash with no crash-report was invisible: sig292 sees signals,
// nothing sees the ObjC/C++ handler layer above them.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_RUNLOOPEXC293_H
#define BAZOMBA_RUNLOOPEXC293_H
#include <cstdint>
struct Runloop293Window{uint64_t samples=0;
 uint64_t defaultSamples=0,trackingSamples=0;
 uint64_t otherSamples=0,noneSamples=0;
 long long nextTimerMsLast=-1,nextTimerMsMin=-1;
 long long nextTimerMsMax=-1;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Runloop293Add(Runloop293Window&w,int modeClass,
 long long nextTimerMs,uint64_t hash){
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 if(modeClass==0)++w.defaultSamples;
 else if(modeClass==1)++w.trackingSamples;
 else if(modeClass==2)++w.otherSamples;
 else ++w.noneSamples;
 w.nextTimerMsLast=nextTimerMs;
 if(nextTimerMs>=0){
  if(w.nextTimerMsMin<0||nextTimerMs<w.nextTimerMsMin)
   w.nextTimerMsMin=nextTimerMs;
  if(nextTimerMs>w.nextTimerMsMax)
   w.nextTimerMsMax=nextTimerMs;}
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Runloop293Summary{const char*shape="no-samples";};
static inline Runloop293Summary Runloop293Summarize(
 const Runloop293Window&w){
 Runloop293Summary s;if(!w.samples)return s;
 if(w.noneSamples==w.samples)
  s.shape="runloop-no-mode-window";
 else if(w.trackingSamples*2>=w.samples)
  s.shape="runloop-tracking-heavy-window";
 else if(w.nextTimerMsMax>5000)
  s.shape="runloop-timer-far-window";
 else if(w.hashFlips)s.shape="runloop-mode-changed-window";
 else if(w.otherSamples)s.shape="runloop-other-mode-window";
 else s.shape="runloop-normal";
 return s;}
struct Exc293Window{uint64_t samples=0;
 uint64_t nsHandlerSamples=0,terminateSamples=0;
 uint64_t bothSamples=0,neitherSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Exc293Add(Exc293Window&w,int nsHandler,
 int terminateHandler,uint64_t hash){
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 if(nsHandler)++w.nsHandlerSamples;
 if(terminateHandler)++w.terminateSamples;
 if(nsHandler&&terminateHandler)++w.bothSamples;
 if(!nsHandler&&!terminateHandler)++w.neitherSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Exc293Summary{const char*shape="no-samples";};
static inline Exc293Summary Exc293Summarize(
 const Exc293Window&w){
 Exc293Summary s;if(!w.samples)return s;
 if(w.hashFlips)s.shape="exc-handler-changed-window";
 else if(w.neitherSamples==w.samples)
  s.shape="exc-no-handlers-window";
 else if(!w.nsHandlerSamples)
  s.shape="exc-no-ns-handler-window";
 else if(!w.terminateSamples)
  s.shape="exc-no-terminate-handler-window";
 else s.shape="exc-normal";
 return s;}
#endif
