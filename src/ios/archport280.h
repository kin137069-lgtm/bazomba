// archport280.h - build 280 log-system tools, LOGGING ONLY.
// arch280: persisted pipeline binary-archive hit/miss/add/addFail
// deltas per 10s window (sampled on the 2s diag tick from the
// existing relaxed counters). shadersum only ever printed session
// TOTALS, so a window where the archive stops serving (the decay
// that caused the build-239 lag) could not be located in time.
// Shape is descriptive, never a guessed cause.
// port280: Mach port-name census of this task per 10s window.
// fd279 counts open file descriptors; Mach ports (Metal/IOSurface/
// XPC endpoints) were never counted, so a port leak was invisible.
// Counts by type bit only, no port names logged. Reads only
// (mach_port_names + vm_deallocate of its arrays).
#ifndef BAZOMBA_ARCHPORT280_H
#define BAZOMBA_ARCHPORT280_H
#include <cstdint>
struct Arch280Window{uint64_t samples=0;
 unsigned firstHit=0,firstMiss=0,firstAdd=0,firstAddFail=0;
 unsigned lastHit=0,lastMiss=0,lastAdd=0,lastAddFail=0;};
static inline void Arch280Add(Arch280Window&w,unsigned hit,
 unsigned miss,unsigned add,unsigned addFail){
 if(!w.samples){w.firstHit=hit;w.firstMiss=miss;
  w.firstAdd=add;w.firstAddFail=addFail;}
 ++w.samples;
 w.lastHit=hit;w.lastMiss=miss;w.lastAdd=add;w.lastAddFail=addFail;}
struct Arch280Summary{unsigned dHit=0,dMiss=0,dAdd=0,dAddFail=0;
 double hitPct=0;const char*shape="no-samples";};
static inline Arch280Summary Arch280Summarize(const Arch280Window&w){
 Arch280Summary s;if(!w.samples)return s;
 s.dHit=w.lastHit-w.firstHit;s.dMiss=w.lastMiss-w.firstMiss;
 s.dAdd=w.lastAdd-w.firstAdd;s.dAddFail=w.lastAddFail-w.firstAddFail;
 unsigned served=s.dHit+s.dMiss;
 if(served)s.hitPct=100.0*(double)s.dHit/(double)served;
 if(s.dAddFail>0)s.shape="archive-add-failing-window";
 else if(s.dMiss>=50)s.shape="archive-miss-burst-window";
 else if(s.dMiss>0&&s.hitPct<50.0)s.shape="archive-miss-heavy-window";
 else if(s.dAdd>=50)s.shape="archive-growing-window";
 else if(!served&&!s.dAdd)s.shape="archive-idle-window";
 else s.shape="archive-hit-normal";
 return s;}
struct Port280Window{uint64_t samples=0;
 int firstTotal=-1,lastTotal=0,maxTotal=0;
 int recvLast=0,sendLast=0,sendOnceLast=0,deadLast=0,otherLast=0;};
static inline void Port280Add(Port280Window&w,int total,int recv,
 int send,int sendOnce,int dead,int other){
 ++w.samples;
 if(w.firstTotal<0)w.firstTotal=total;
 w.lastTotal=total;
 if(total>w.maxTotal)w.maxTotal=total;
 w.recvLast=recv;w.sendLast=send;w.sendOnceLast=sendOnce;
 w.deadLast=dead;w.otherLast=other;}
struct Port280Summary{int delta=0;const char*shape="no-samples";};
static inline Port280Summary Port280Summarize(const Port280Window&w){
 Port280Summary s;if(!w.samples)return s;
 s.delta=w.lastTotal-w.firstTotal;
 if(w.deadLast>=100)s.shape="port-dead-name-heavy-window";
 else if(s.delta>=100)s.shape="port-growth-window";
 else if(w.lastTotal>=2000)s.shape="port-high-count-window";
 else if(w.sendOnceLast>=100)s.shape="port-send-once-heavy-window";
 else s.shape="port-normal";
 return s;}
#endif
