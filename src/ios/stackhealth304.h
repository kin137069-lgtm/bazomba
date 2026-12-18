// stackhealth304.h - build 304 log-system tools, LOGGING ONLY.
// stack304: diag-thread stack census per 10s (stack size, approx
// used/headroom KB from a local address vs pthread stack bounds,
// used pct last/max, main-thread samples, size hash flips;
// pthread queries only, nothing resized). Deep-recursion/stack
// headroom behind a crash with flat memory was invisible:
// thread269 counts CPU, rlim292 sees the RLIMIT_STACK ceiling,
// neither sees actual stack depth.
// health304: HealthKit census per 10s (health-data availability
// samples, step-count authorization status last + authorized/
// denied/not-determined samples, state hash flips; status queried
// only, never requested, no health data read). Health prompt /
// background-sync layer behind interruption reports was invisible
// (music303 media auth, auth297 system auth only).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_STACKHEALTH304_H
#define BAZOMBA_STACKHEALTH304_H
#include <cstdint>
struct Stack304Window{uint64_t samples=0;
 uint64_t sizeKBLast=0,usedKBLast=0,usedKBMax=0;
 uint64_t headKBMin=0;int usedPctLast=0,usedPctMax=0;
 uint64_t mainSamples=0,unknownSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Stack304Add(Stack304Window&w,uint64_t sizeKB,
 uint64_t usedKB,int isMain){
 uint64_t hash=1469598103934665603ull;
 hash^=sizeKB+100;hash*=1099511628211ull;
 hash^=(uint64_t)(isMain+100);hash*=1099511628211ull;
 if(!w.samples){w.hashLast=hash;w.headKBMin=sizeKB;}
 ++w.samples;w.sizeKBLast=sizeKB;
 if(isMain)++w.mainSamples;
 if(!sizeKB){++w.unknownSamples;}
 else{
  if(usedKB>sizeKB)usedKB=sizeKB;
  w.usedKBLast=usedKB;
  if(usedKB>w.usedKBMax)w.usedKBMax=usedKB;
  uint64_t head=sizeKB-usedKB;
  if(head<w.headKBMin)w.headKBMin=head;
  int pct=(int)(usedKB*100/sizeKB);
  w.usedPctLast=pct;
  if(pct>w.usedPctMax)w.usedPctMax=pct;}
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Stack304Summary{const char*shape="no-samples";};
static inline Stack304Summary Stack304Summarize(
 const Stack304Window&w){
 Stack304Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="stack-flapping-window";
 else if(w.hashFlips)s.shape="stack-changed-window";
 else if(w.unknownSamples==w.samples)s.shape="stack-unknown-window";
 else if(w.usedPctMax>=90)s.shape="stack-critical-window";
 else if(w.usedPctMax>=75)s.shape="stack-deep-window";
 else if(w.usedPctMax>=50)s.shape="stack-half-window";
 else s.shape="stack-normal-window";
 return s;}
struct Health304Window{uint64_t samples=0;
 int statusLast=-1;
 uint64_t availableSamples=0,unavailableSamples=0;
 uint64_t authorizedSamples=0,deniedSamples=0;
 uint64_t notDeterminedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Health304Add(Health304Window&w,int available,
 int status){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(available+100);
 hash*=1099511628211ull;
 hash^=(uint64_t)(uint32_t)(status+100);
 hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.statusLast=status;
 if(available)++w.availableSamples;
 else ++w.unavailableSamples;
 if(status==2)++w.authorizedSamples;
 else if(status==1)++w.deniedSamples;
 else if(status==0)++w.notDeterminedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Health304Summary{const char*shape="no-samples";};
static inline Health304Summary Health304Summarize(
 const Health304Window&w){
 Health304Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="health-flapping-window";
 else if(w.hashFlips)s.shape="health-changed-window";
 else if(w.unavailableSamples==w.samples)
  s.shape="health-unavailable-window";
 else if(w.authorizedSamples)s.shape="health-authorized-window";
 else if(w.deniedSamples)s.shape="health-denied-window";
 else if(w.notDeterminedSamples)
  s.shape="health-not-determined-window";
 else s.shape="health-unknown-window";
 return s;}
#endif
