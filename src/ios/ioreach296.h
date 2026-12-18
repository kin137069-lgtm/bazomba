// ioreach296.h - build 296 log-system tools, LOGGING ONLY.
// io296: process disk-IO census per 10s (cumulative disk bytes
// read/written, logical writes, pageins from proc_pid_rusage;
// window deltas and worst 2s step; reads only). Actual bytes moved
// behind loading lag, texture streaming stalls and save hitches
// were invisible: file272 counts opens, disk276 sees free space,
// proc277 sees CPU/faults, none sees bytes read or written.
// reach296: network reachability census per 10s (reachable,
// connection-required, intervention, on-traffic/on-demand, local,
// direct, WWAN sample counts, flag-set flips;
// SCNetworkReachabilityGetFlags reads only, no connection is made
// and no host is contacted). Whether the phone was offline, on
// cellular, behind a captive/intervention gate or flapping behind
// online/menu stalls was invisible: net277 lists interfaces only.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_IOREACH296_H
#define BAZOMBA_IOREACH296_H
#include <cstdint>
struct Io296Window{uint64_t samples=0,errorSamples=0;
 int haveFirst=0;
 uint64_t readFirst=0,readLast=0,readPrev=0,readStepMax=0;
 uint64_t writeFirst=0,writeLast=0,writePrev=0,writeStepMax=0;
 uint64_t logicalFirst=0,logicalLast=0;
 uint64_t pageinFirst=0,pageinLast=0;};
static inline void Io296Add(Io296Window&w,int ok,
 uint64_t readBytes,uint64_t writeBytes,
 uint64_t logicalWrites,uint64_t pageins){
 ++w.samples;
 if(!ok){++w.errorSamples;return;}
 if(!w.haveFirst){w.haveFirst=1;
  w.readFirst=readBytes;w.writeFirst=writeBytes;
  w.logicalFirst=logicalWrites;w.pageinFirst=pageins;
  w.readPrev=readBytes;w.writePrev=writeBytes;}
 if(readBytes>=w.readPrev&&
    readBytes-w.readPrev>w.readStepMax)
  w.readStepMax=readBytes-w.readPrev;
 if(writeBytes>=w.writePrev&&
    writeBytes-w.writePrev>w.writeStepMax)
  w.writeStepMax=writeBytes-w.writePrev;
 w.readPrev=readBytes;w.writePrev=writeBytes;
 w.readLast=readBytes;w.writeLast=writeBytes;
 w.logicalLast=logicalWrites;w.pageinLast=pageins;}
struct Io296Summary{const char*shape="no-samples";};
static inline Io296Summary Io296Summarize(
 const Io296Window&w){
 Io296Summary s;if(!w.samples)return s;
 uint64_t rd=w.readLast>=w.readFirst?
  w.readLast-w.readFirst:0;
 uint64_t wd=w.writeLast>=w.writeFirst?
  w.writeLast-w.writeFirst:0;
 uint64_t pd=w.pageinLast>=w.pageinFirst?
  w.pageinLast-w.pageinFirst:0;
 if(w.errorSamples==w.samples)
  s.shape="io-error-window";
 else if(rd>50ull*1024*1024)
  s.shape="io-read-burst-window";
 else if(wd>20ull*1024*1024)
  s.shape="io-write-burst-window";
 else if(pd>1000)s.shape="io-paging-window";
 else if(rd||wd)s.shape="io-active-window";
 else s.shape="io-idle-window";
 return s;}
struct Reach296Window{uint64_t samples=0,errorSamples=0;
 int flagsLast=0;
 uint64_t reachableSamples=0,requiredSamples=0;
 uint64_t interventionSamples=0,wwanSamples=0;
 uint64_t localSamples=0,directSamples=0;
 uint64_t onDemandSamples=0,transientSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Reach296Add(Reach296Window&w,int ok,
 int flags){
 if(!w.samples)w.hashLast=(uint64_t)(uint32_t)flags;
 ++w.samples;
 if(!ok){++w.errorSamples;return;}
 w.flagsLast=flags;
 if(flags&2)++w.reachableSamples;
 if(flags&4)++w.requiredSamples;
 if(flags&16)++w.interventionSamples;
 if(flags&256)++w.wwanSamples;
 if(flags&64)++w.localSamples;
 if(flags&128)++w.directSamples;
 if(flags&40)++w.onDemandSamples;
 if(flags&1)++w.transientSamples;
 uint64_t hash=(uint64_t)(uint32_t)flags;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Reach296Summary{const char*shape="no-samples";};
static inline Reach296Summary Reach296Summarize(
 const Reach296Window&w){
 Reach296Summary s;if(!w.samples)return s;
 if(w.errorSamples==w.samples)
  s.shape="reach-error-window";
 else if(!w.reachableSamples)
  s.shape="reach-unreachable-window";
 else if(w.hashFlips>1)s.shape="reach-flapping-window";
 else if(w.hashFlips)s.shape="reach-changed-window";
 else if(w.interventionSamples)
  s.shape="reach-intervention-window";
 else if(w.requiredSamples)
  s.shape="reach-connection-required-window";
 else if(w.wwanSamples)s.shape="reach-wwan-window";
 else s.shape="reach-normal";
 return s;}
#endif
