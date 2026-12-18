// drawpres273.h - build 273 log-system tools, LOGGING ONLY.
// draw273: per-frame draw SHAPE census aggregated once per frame at
// bookkeeping (encoded vs calls vs skipped, bb/off/scene/missile split,
// cmd buffers, zero-draw frames, draw-count buckets) per 10s window -
// a lag window can be matched to, or cleared of, draw submission load.
// pres273: drawable acquire census (calls/cached/gated/nil, nextDrawable
// wait avg/max + >8/>16/>50/>250ms buckets) per 10s window - present
// stalls split from draw/GPU work. Shapes descriptive, never a cause.
#ifndef BAZOMBA_DRAWPRES273_H
#define BAZOMBA_DRAWPRES273_H
#include <cstdint>
static inline int Draw273Bucket(unsigned draws){
 if(draws<100)return 0; if(draws<1000)return 1; if(draws<3000)return 2;
 if(draws<5000)return 3; return 4;}
struct Draw273Sample{uint64_t frames=0,draws=0,dip=0,prim=0,primUp=0,
 skipped=0,bb=0,off=0,scene=0,missile=0,cmdBufs=0,zeroFrames=0,
 bucket[5]={},maxDrawsFrame=0;};
struct Draw273Delta{int havePrev=0,reset=0;uint64_t dFrames=0,dDraws=0,
 dDip=0,dPrim=0,dPrimUp=0,dSkipped=0,dBb=0,dOff=0,dScene=0,dMissile=0,
 dCmdBufs=0,dZero=0,dBucket[5]={};double avgDraws=0,skipPct=0,offPct=0,
 cmdPerFrame=0;const char*shape="no-prev";};
static inline uint64_t D273Sub(uint64_t c,uint64_t p,int*r){
 if(c>=p)return c-p;*r=1;return c;}
static inline Draw273Delta Draw273Compute(const Draw273Sample*prev,
 const Draw273Sample&cur){
 Draw273Delta d; if(!prev)return d; d.havePrev=1;
 d.dFrames=D273Sub(cur.frames,prev->frames,&d.reset);
 d.dDraws=D273Sub(cur.draws,prev->draws,&d.reset);
 d.dDip=D273Sub(cur.dip,prev->dip,&d.reset);
 d.dPrim=D273Sub(cur.prim,prev->prim,&d.reset);
 d.dPrimUp=D273Sub(cur.primUp,prev->primUp,&d.reset);
 d.dSkipped=D273Sub(cur.skipped,prev->skipped,&d.reset);
 d.dBb=D273Sub(cur.bb,prev->bb,&d.reset);
 d.dOff=D273Sub(cur.off,prev->off,&d.reset);
 d.dScene=D273Sub(cur.scene,prev->scene,&d.reset);
 d.dMissile=D273Sub(cur.missile,prev->missile,&d.reset);
 d.dCmdBufs=D273Sub(cur.cmdBufs,prev->cmdBufs,&d.reset);
 d.dZero=D273Sub(cur.zeroFrames,prev->zeroFrames,&d.reset);
 for(int i=0;i<5;++i)d.dBucket[i]=D273Sub(cur.bucket[i],prev->bucket[i],&d.reset);
 if(d.dFrames){d.avgDraws=(double)d.dDraws/(double)d.dFrames;
  d.cmdPerFrame=(double)d.dCmdBufs/(double)d.dFrames;}
 uint64_t calls=d.dDip+d.dPrim+d.dPrimUp;
 if(calls)d.skipPct=100.0*(double)d.dSkipped/(double)calls;
 if(d.dDraws)d.offPct=100.0*(double)d.dOff/(double)d.dDraws;
 if(d.dFrames==0)d.shape="no-frames-window";
 else if(d.dZero>0)d.shape="zero-draw-frames-present";
 else if(d.skipPct>=5.0)d.shape="skip-heavy-window";
 else if(d.avgDraws>=3000.0)d.shape="heavy-draw-window";
 else if(d.offPct>=70.0)d.shape="offscreen-heavy-window";
 else d.shape="draw-shape-normal";
 return d;}
struct Pres273Sample{uint64_t calls=0,noLayer=0,cached=0,gatedBg=0,
 gatedInactive=0,acquires=0,nilDraw=0,waitUs=0,maxUs=0,over8=0,over16=0,
 over50=0,over250=0;};
struct Pres273Delta{int havePrev=0,reset=0;uint64_t dCalls=0,dNoLayer=0,
 dCached=0,dGatedBg=0,dGatedInactive=0,dAcquires=0,dNil=0,dOver8=0,
 dOver16=0,dOver50=0,dOver250=0;double avgWaitMs=0;
 const char*shape="no-prev";};
static inline Pres273Delta Pres273Compute(const Pres273Sample*prev,
 const Pres273Sample&cur){
 Pres273Delta d; if(!prev)return d; d.havePrev=1;
 d.dCalls=D273Sub(cur.calls,prev->calls,&d.reset);
 d.dNoLayer=D273Sub(cur.noLayer,prev->noLayer,&d.reset);
 d.dCached=D273Sub(cur.cached,prev->cached,&d.reset);
 d.dGatedBg=D273Sub(cur.gatedBg,prev->gatedBg,&d.reset);
 d.dGatedInactive=D273Sub(cur.gatedInactive,prev->gatedInactive,&d.reset);
 d.dAcquires=D273Sub(cur.acquires,prev->acquires,&d.reset);
 d.dNil=D273Sub(cur.nilDraw,prev->nilDraw,&d.reset);
 d.dOver8=D273Sub(cur.over8,prev->over8,&d.reset);
 d.dOver16=D273Sub(cur.over16,prev->over16,&d.reset);
 d.dOver50=D273Sub(cur.over50,prev->over50,&d.reset);
 d.dOver250=D273Sub(cur.over250,prev->over250,&d.reset);
 uint64_t dUs=D273Sub(cur.waitUs,prev->waitUs,&d.reset);
 if(d.dAcquires)d.avgWaitMs=(double)dUs/(double)d.dAcquires/1000.0;
 if(d.dCalls==0)d.shape="no-acquire-calls";
 else if(d.dNil>0)d.shape="nil-drawable-present";
 else if(d.dOver50>0)d.shape="drawable-wait-over-50ms";
 else if(d.dOver16>0)d.shape="drawable-wait-over-16ms";
 else if(d.dGatedBg+d.dGatedInactive>0)d.shape="gated-acquires-present";
 else d.shape="acquires-clean";
 return d;}
#endif
