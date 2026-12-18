// diskdisp276.h - build 276 log-system tools, LOGGING ONLY.
// disk276: storage window census sampled on the 2s diag tick, emitted
// per 10s (free/total bytes, free delta in window, diag log + old log
// sizes and growth) - a lag/save/build failure window can be matched
// to, or cleared of, storage filling up or log-file explosion. The
// launch storage summary existed; the in-session delta did not.
// disp276: display window census on the same tick (max FPS, scale,
// native size, brightness min/max/last, size/orientation flips) per
// 10s - an FPS-cap or black/rotated window can be matched to, or
// cleared of, refresh-rate cap, auto-dim, or a resize/rotation.
// Shapes are descriptive, never a guessed cause.
#ifndef BAZOMBA_DISKDISP276_H
#define BAZOMBA_DISKDISP276_H
#include <cstdint>
struct Disk276Window{uint64_t samples=0,freeFirst=0,freeLast=0,
 freeMin=0,totalLast=0,logFirst=0,logLast=0,oldLast=0;int have=0;};
static inline void Disk276Add(Disk276Window&w,uint64_t freeB,
 uint64_t totalB,uint64_t logB,uint64_t oldB){
 ++w.samples;
 if(!w.have){w.have=1;w.freeFirst=freeB;w.freeMin=freeB;w.logFirst=logB;}
 if(freeB<w.freeMin)w.freeMin=freeB;
 w.freeLast=freeB;w.totalLast=totalB;w.logLast=logB;w.oldLast=oldB;}
struct Disk276Summary{int64_t freeDeltaMB=0,logGrowthKB=0;
 double freePct=0;const char*shape="no-samples";};
static inline Disk276Summary Disk276Summarize(const Disk276Window&w){
 Disk276Summary s;if(!w.samples)return s;
 s.freeDeltaMB=(int64_t)((int64_t)w.freeLast-(int64_t)w.freeFirst)
   /(1024*1024);
 s.logGrowthKB=(int64_t)((int64_t)w.logLast-(int64_t)w.logFirst)/1024;
 if(w.totalLast)s.freePct=100.0*(double)w.freeLast/(double)w.totalLast;
 const uint64_t GB=1024ULL*1024*1024;
 if(w.freeLast<GB)s.shape="storage-critical-under-1gb";
 else if(w.freeLast<5*GB)s.shape="storage-low-under-5gb";
 else if(s.freeDeltaMB<=-100)s.shape="storage-draining-window";
 else if(s.logGrowthKB>=512)s.shape="log-growing-fast-window";
 else s.shape="storage-normal";
 return s;}
struct Disp276Window{uint64_t samples=0,sizeFlips=0;
 int maxFps=0,scale100=0,nativeW=0,nativeH=0,brightFirst=-1,
 brightMin=-1,brightMax=-1,brightLast=-1,lastW=0,lastH=0;};
static inline void Disp276Add(Disp276Window&w,int maxFps,int scale100,
 int nativeW,int nativeH,int brightPct,int winW,int winH){
 ++w.samples;w.maxFps=maxFps;w.scale100=scale100;
 w.nativeW=nativeW;w.nativeH=nativeH;
 if(brightPct>=0){if(brightPct>100)brightPct=100;
  if(w.brightFirst<0)w.brightFirst=brightPct;
  if(w.brightMin<0||brightPct<w.brightMin)w.brightMin=brightPct;
  if(brightPct>w.brightMax)w.brightMax=brightPct;
  w.brightLast=brightPct;}
 if(w.lastW>0&&(winW!=w.lastW||winH!=w.lastH))++w.sizeFlips;
 if(winW>0){w.lastW=winW;w.lastH=winH;}}
struct Disp276Summary{int brightDelta=0;const char*shape="no-samples";};
static inline Disp276Summary Disp276Summarize(const Disp276Window&w){
 Disp276Summary s;if(!w.samples)return s;
 if(w.brightFirst>=0&&w.brightLast>=0)
  s.brightDelta=w.brightLast-w.brightFirst;
 if(w.sizeFlips>0)s.shape="window-resize-or-rotate-window";
 else if(s.brightDelta<=-20)s.shape="brightness-dimmed-window";
 else if(w.maxFps>0&&w.maxFps<=60)s.shape="display-60hz-cap";
 else if(w.maxFps>60)s.shape="display-promotion-cap";
 else s.shape="display-normal";
 return s;}
#endif
