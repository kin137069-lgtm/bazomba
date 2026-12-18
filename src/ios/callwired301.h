// callwired301.h - build 301 log-system tools, LOGGING ONLY.
// call301: CallKit call census per 10s (call count, connected /
// ended / outgoing / on-hold samples, state hash flips; observer
// queried only, no delegate, no call IDs). Phone-call interruption
// layer behind pause/audio/lag reports was invisible (life271
// lifecycle, audsess282 route only).
// wired301: ExternalAccessory census per 10s (connected wired
// accessory count, connected samples, identity hash flips; no
// names/serials logged, no notifications registered). Wired MFi
// docks/audio behind input reports were invisible (ctrl283 game
// controllers, kbmouse285 GC keyboard/mouse only).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_CALLWIRED301_H
#define BAZOMBA_CALLWIRED301_H
#include <cstdint>
struct Call301Window{uint64_t samples=0;
 uint64_t callsLast=0,callsMax=0;
 uint64_t anyCallSamples=0,connectedSamples=0;
 uint64_t endedSamples=0,outgoingSamples=0,onHoldSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Call301Add(Call301Window&w,uint64_t calls,
 int connected,int ended,int outgoing,int onHold){
 uint64_t hash=1469598103934665603ull;
 hash^=calls+100;hash*=1099511628211ull;
 int v[4]={connected,ended,outgoing,onHold};
 for(int i=0;i<4;++i){hash^=(uint64_t)(uint32_t)(v[i]+100);
  hash*=1099511628211ull;}
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.callsLast=calls;
 if(calls>w.callsMax)w.callsMax=calls;
 if(calls)++w.anyCallSamples;
 if(connected)++w.connectedSamples;
 if(ended)++w.endedSamples;
 if(outgoing)++w.outgoingSamples;
 if(onHold)++w.onHoldSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Call301Summary{const char*shape="no-samples";};
static inline Call301Summary Call301Summarize(
 const Call301Window&w){
 Call301Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="call-flapping-window";
 else if(w.hashFlips)s.shape="call-changed-window";
 else if(w.onHoldSamples)s.shape="call-on-hold-window";
 else if(w.connectedSamples)s.shape="call-in-call-window";
 else if(w.outgoingSamples)s.shape="call-outgoing-window";
 else if(w.anyCallSamples)s.shape="call-present-window";
 else s.shape="call-normal";
 return s;}
struct Wired301Window{uint64_t samples=0;
 uint64_t countLast=0,countMax=0,connectedLast=0;
 uint64_t anySamples=0,connectedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Wired301Add(Wired301Window&w,uint64_t count,
 uint64_t connected,uint64_t identityHash){
 uint64_t hash=1469598103934665603ull;
 hash^=count+100;hash*=1099511628211ull;
 hash^=connected+100;hash*=1099511628211ull;
 hash^=identityHash;hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.countLast=count;w.connectedLast=connected;
 if(count>w.countMax)w.countMax=count;
 if(count)++w.anySamples;
 if(connected)++w.connectedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Wired301Summary{const char*shape="no-samples";};
static inline Wired301Summary Wired301Summarize(
 const Wired301Window&w){
 Wired301Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="wired-flapping-window";
 else if(w.hashFlips)s.shape="wired-changed-window";
 else if(w.countMax>1)s.shape="wired-multiple-window";
 else if(w.anySamples)s.shape="wired-present-window";
 else s.shape="wired-none-window";
 return s;}
#endif
