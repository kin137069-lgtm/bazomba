// fdstall279.h - build 279 log-system tools, LOGGING ONLY.
// fd279: open file-descriptor census sampled on the 2s diag tick,
// emitted per 10s. file272 counts CreateFileA opens; nothing counted
// what stays OPEN, so an FD leak (zone/iwd handles never closed,
// sockets piling up) was invisible until EMFILE-style failures.
// Counts by fstat type, max fd, soft limit, window growth. Reads
// only (fcntl F_GETFD + fstat), errno restored by the caller.
// stall279: main-runloop tick lateness. The diag tick is a 2s
// NSTimer on the main runloop; the gap between ticks is a direct
// main-thread stall measure that also fires in menus/loading where
// no frames present (flight267 only sees presented frames). A gap
// can also mean backgrounding or the shader-building gate skipping
// the tick - cross-read life271/clock278; shape is descriptive,
// never a guessed cause.
#ifndef BAZOMBA_FDSTALL279_H
#define BAZOMBA_FDSTALL279_H
#include <cstdint>
struct Fd279Window{uint64_t samples=0;
 int firstTotal=-1,lastTotal=0,maxTotal=0;
 int regLast=0,dirLast=0,chrLast=0,fifoLast=0,sockLast=0,otherLast=0;
 int maxFdLast=-1,limitLast=0,scanCapLast=0;};
static inline void Fd279Add(Fd279Window&w,int total,int reg,int dir,
 int chr,int fifo,int sock,int other,int maxFd,int limit,int scanCap){
 ++w.samples;
 if(w.firstTotal<0)w.firstTotal=total;
 w.lastTotal=total;
 if(total>w.maxTotal)w.maxTotal=total;
 w.regLast=reg;w.dirLast=dir;w.chrLast=chr;w.fifoLast=fifo;
 w.sockLast=sock;w.otherLast=other;
 w.maxFdLast=maxFd;w.limitLast=limit;w.scanCapLast=scanCap;}
struct Fd279Summary{int delta=0;const char*shape="no-samples";};
static inline Fd279Summary Fd279Summarize(const Fd279Window&w){
 Fd279Summary s;if(!w.samples)return s;
 s.delta=w.lastTotal-w.firstTotal;
 if(w.limitLast>0&&w.lastTotal*5>=w.limitLast*4)
  s.shape="fd-near-limit-window";
 else if(s.delta>=20)s.shape="fd-growth-window";
 else if(w.sockLast>=32)s.shape="fd-socket-heavy-window";
 else if(w.lastTotal>=512)s.shape="fd-high-count-window";
 else s.shape="fd-normal";
 return s;}
struct Stall279Window{uint64_t gaps=0;
 double gapSumSec=0,gapMaxSec=0,excessSumSec=0;
 uint64_t over25=0,over3=0,over5=0,over10=0;};
static inline void Stall279Add(Stall279Window&w,double gapSec){
 if(gapSec<0)gapSec=0;
 ++w.gaps;w.gapSumSec+=gapSec;
 if(gapSec>w.gapMaxSec)w.gapMaxSec=gapSec;
 if(gapSec>2.0)w.excessSumSec+=gapSec-2.0;
 if(gapSec>2.5)++w.over25;
 if(gapSec>3.0)++w.over3;
 if(gapSec>5.0)++w.over5;
 if(gapSec>10.0)++w.over10;}
struct Stall279Summary{double gapAvgSec=0;
 const char*shape="no-gaps";};
static inline Stall279Summary Stall279Summarize(
 const Stall279Window&w){
 Stall279Summary s;if(!w.gaps)return s;
 s.gapAvgSec=w.gapSumSec/(double)w.gaps;
 if(w.gapMaxSec>10.0)s.shape="tick-gap-over-10s-window";
 else if(w.gapMaxSec>5.0)s.shape="main-thread-stall-window";
 else if(w.gapMaxSec>3.0)s.shape="tick-late-window";
 else s.shape="tick-normal";
 return s;}
#endif
