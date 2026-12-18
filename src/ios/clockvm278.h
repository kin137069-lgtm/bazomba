// clockvm278.h - build 278 log-system tools, LOGGING ONLY.
// clock278: wall clock vs monotonic vs continuous (incl. sleep) sampled
// on the 2s diag tick, emitted per 10s. A lag/animation-jump window can
// be matched to, or cleared of, a wall-clock jump (NTP/manual change),
// suspend time inside the window, or clock drift - none of which any
// earlier tool separates from a real frame stall. Reads only.
// vm278: system-wide VM statistics window (host_statistics64
// HOST_VM_INFO64) on the same tick: free/active/inactive/wired/
// compressor/speculative/purgeable MB plus compressions/decompressions/
// pageins/pageouts/swap deltas. mem269 is this process only; this is
// the whole device, so a jetsam/lag window can be matched to, or
// cleared of, system memory pressure from other apps. Reads only.
// Shapes are descriptive, never a guessed cause.
#ifndef BAZOMBA_CLOCKVM278_H
#define BAZOMBA_CLOCKVM278_H
#include <cstdint>
struct Clock278Window{uint64_t samples=0;
 double wallFirst=0,wallLast=0,monoFirst=0,monoLast=0;
 double contFirst=0,contLast=0,offMin=0,offMax=0;int have=0;};
static inline void Clock278Add(Clock278Window&w,double wallSec,
 double monoSec,double contSec){
 ++w.samples;double off=wallSec-monoSec;
 if(!w.have){w.have=1;w.wallFirst=wallSec;w.monoFirst=monoSec;
  w.contFirst=contSec;w.offMin=off;w.offMax=off;}
 w.wallLast=wallSec;w.monoLast=monoSec;w.contLast=contSec;
 if(off<w.offMin)w.offMin=off;
 if(off>w.offMax)w.offMax=off;}
struct Clock278Summary{double elapsedMonoSec=0,wallDeltaSec=0,
 driftMs=0,offsetRangeMs=0,suspendDeltaSec=0;
 const char*shape="no-samples";};
static inline Clock278Summary Clock278Summarize(const Clock278Window&w){
 Clock278Summary s;if(!w.samples)return s;
 s.elapsedMonoSec=w.monoLast-w.monoFirst;
 if(s.elapsedMonoSec<0)s.elapsedMonoSec=0;
 s.wallDeltaSec=w.wallLast-w.wallFirst;
 s.driftMs=(s.wallDeltaSec-s.elapsedMonoSec)*1000.0;
 s.offsetRangeMs=(w.offMax-w.offMin)*1000.0;
 s.suspendDeltaSec=(w.contLast-w.monoLast)-(w.contFirst-w.monoFirst);
 if(s.suspendDeltaSec<0)s.suspendDeltaSec=0;
 double adrift=s.driftMs<0?-s.driftMs:s.driftMs;
 // Wall time advances during sleep while monotonic pauses, so a
 // suspend also moves the wall-mono offset by the slept amount;
 // only an offset move NOT explained by suspend is a wall jump.
 double unexplainedMs=s.offsetRangeMs-s.suspendDeltaSec*1000.0;
 if(unexplainedMs<0)unexplainedMs=-unexplainedMs;
 if(s.suspendDeltaSec>=1.0&&unexplainedMs<250.0)
  s.shape="suspended-in-window";
 else if(s.offsetRangeMs>=250.0)s.shape="wall-clock-jump-window";
 else if(adrift>=50.0)s.shape="clock-drift-window";
 else s.shape="clock-normal";
 return s;}
struct Vm278Window{uint64_t samples=0;
 int64_t freeMinMB=-1,freeLastMB=0,activeLastMB=0,inactiveLastMB=0,
  wiredLastMB=0,compressorLastMB=0,speculativeLastMB=0,
  purgeableLastMB=0;
 uint64_t compFirst=0,compLast=0,decompFirst=0,decompLast=0,
  pageinFirst=0,pageinLast=0,pageoutFirst=0,pageoutLast=0,
  swapinFirst=0,swapinLast=0,swapoutFirst=0,swapoutLast=0;int have=0;};
static inline void Vm278Add(Vm278Window&w,int64_t freeMB,int64_t activeMB,
 int64_t inactiveMB,int64_t wiredMB,int64_t compressorMB,
 int64_t speculativeMB,int64_t purgeableMB,uint64_t comp,
 uint64_t decomp,uint64_t pagein,uint64_t pageout,uint64_t swapin,
 uint64_t swapout){
 ++w.samples;
 if(!w.have){w.have=1;w.compFirst=comp;w.decompFirst=decomp;
  w.pageinFirst=pagein;w.pageoutFirst=pageout;
  w.swapinFirst=swapin;w.swapoutFirst=swapout;}
 w.freeLastMB=freeMB;w.activeLastMB=activeMB;
 w.inactiveLastMB=inactiveMB;w.wiredLastMB=wiredMB;
 w.compressorLastMB=compressorMB;w.speculativeLastMB=speculativeMB;
 w.purgeableLastMB=purgeableMB;
 if(w.freeMinMB<0||freeMB<w.freeMinMB)w.freeMinMB=freeMB;
 w.compLast=comp;w.decompLast=decomp;w.pageinLast=pagein;
 w.pageoutLast=pageout;w.swapinLast=swapin;w.swapoutLast=swapout;}
struct Vm278Summary{uint64_t compDelta=0,decompDelta=0,pageinDelta=0,
 pageoutDelta=0,swapinDelta=0,swapoutDelta=0;
 const char*shape="no-samples";};
static inline uint64_t Vm278Delta(uint64_t last,uint64_t first){
 return last>=first?last-first:0;}
static inline Vm278Summary Vm278Summarize(const Vm278Window&w){
 Vm278Summary s;if(!w.samples)return s;
 s.compDelta=Vm278Delta(w.compLast,w.compFirst);
 s.decompDelta=Vm278Delta(w.decompLast,w.decompFirst);
 s.pageinDelta=Vm278Delta(w.pageinLast,w.pageinFirst);
 s.pageoutDelta=Vm278Delta(w.pageoutLast,w.pageoutFirst);
 s.swapinDelta=Vm278Delta(w.swapinLast,w.swapinFirst);
 s.swapoutDelta=Vm278Delta(w.swapoutLast,w.swapoutFirst);
 if(s.pageoutDelta+s.swapoutDelta>=1000)
  s.shape="system-paging-out-window";
 else if(s.compDelta+s.decompDelta>=20000)
  s.shape="system-compression-thrash-window";
 else if(w.freeMinMB>=0&&w.freeMinMB<50)
  s.shape="system-free-memory-critical-window";
 else if(s.compDelta+s.decompDelta>=2000)
  s.shape="system-compression-active-window";
 else s.shape="vm-normal";
 return s;}
#endif
