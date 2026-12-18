// sysaud282.h - build 282 log-system tools, LOGGING ONLY.
// syscpu282: whole-device CPU window per 10s (host_cpu_load_info
// tick deltas + load average, sampled on the 2s diag tick).
// proc277 is this process only, so lag caused by the system or
// other apps (background daemons, indexing, another app) could
// not be matched to or cleared of a window. Reads only.
// audsess282: AVAudioSession window per 10s (sample rate, IO
// buffer, output latency, volume, route outputs, other-audio).
// aud270 counts the mixer ring only, so route changes (headphones
// in/out, Bluetooth), rate changes and other-audio interruptions
// behind sound problems were invisible. Reads only: no category,
// mode or active state is ever set here.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_SYSAUD282_H
#define BAZOMBA_SYSAUD282_H
#include <cstdint>
struct Syscpu282Window{uint64_t samples=0;
 uint64_t firstUser=0,firstSys=0,firstIdle=0,firstNice=0;
 uint64_t lastUser=0,lastSys=0,lastIdle=0,lastNice=0;
 double load1Last=0,load1Max=0,load5Last=0;
 int activeProcLast=0,activeProcMin=0,procLast=0;};
static inline void Syscpu282Add(Syscpu282Window&w,
 uint64_t user,uint64_t sys,uint64_t idle,uint64_t nice,
 double load1,double load5,int activeProc,int proc){
 if(!w.samples){w.firstUser=user;w.firstSys=sys;
  w.firstIdle=idle;w.firstNice=nice;
  w.activeProcMin=activeProc;}
 ++w.samples;
 w.lastUser=user;w.lastSys=sys;w.lastIdle=idle;w.lastNice=nice;
 w.load1Last=load1;if(load1>w.load1Max)w.load1Max=load1;
 w.load5Last=load5;w.activeProcLast=activeProc;
 if(activeProc>0&&(w.activeProcMin==0||
    activeProc<w.activeProcMin))w.activeProcMin=activeProc;
 w.procLast=proc;}
struct Syscpu282Summary{uint64_t dUser=0,dSys=0,dIdle=0,dNice=0;
 double busyPct=0,sysPct=0,idlePct=0;
 const char*shape="no-samples";};
static inline Syscpu282Summary Syscpu282Summarize(
 const Syscpu282Window&w){
 Syscpu282Summary s;if(w.samples<2)return s;
 s.dUser=w.lastUser-w.firstUser;s.dSys=w.lastSys-w.firstSys;
 s.dIdle=w.lastIdle-w.firstIdle;s.dNice=w.lastNice-w.firstNice;
 uint64_t tot=s.dUser+s.dSys+s.dIdle+s.dNice;
 if(tot){s.busyPct=100.0*(double)(s.dUser+s.dSys+s.dNice)/
   (double)tot;
  s.sysPct=100.0*(double)s.dSys/(double)tot;
  s.idlePct=100.0*(double)s.dIdle/(double)tot;}
 if(s.busyPct>=90.0)s.shape="syscpu-device-saturated-window";
 else if(s.sysPct>=25.0)s.shape="syscpu-kernel-heavy-window";
 else if(w.activeProcLast>0&&
   w.load1Max>=1.5*(double)w.activeProcLast)
  s.shape="syscpu-load-high-window";
 else if(s.busyPct<10.0)s.shape="syscpu-device-idle-window";
 else s.shape="syscpu-normal";
 return s;}
struct Audsess282Window{uint64_t samples=0;
 double rateLast=0,rateMin=0,rateMax=0;
 double bufferMsLast=0,bufferMsMax=0;
 double outLatMsLast=0,outLatMsMax=0;
 double volumeLast=0,volumeMin=0;
 uint64_t otherAudioSamples=0,secondarySamples=0;
 int routeOutputsLast=0,routeOutputsMax=0;
 uint64_t routeFlips=0,categoryFlips=0;
 uint32_t routeHashLast=0,categoryHashLast=0;
 int otherAudioLast=0;};
static inline void Audsess282Add(Audsess282Window&w,
 double rate,double bufferMs,double outLatMs,double volume,
 int otherAudio,int secondary,int routeOutputs,
 uint32_t routeHash,uint32_t categoryHash){
 if(!w.samples){w.rateMin=w.rateMax=rate;w.volumeMin=volume;
  w.routeHashLast=routeHash;w.categoryHashLast=categoryHash;}
 ++w.samples;
 w.rateLast=rate;
 if(rate>0&&rate<w.rateMin)w.rateMin=rate;
 if(rate>w.rateMax)w.rateMax=rate;
 w.bufferMsLast=bufferMs;
 if(bufferMs>w.bufferMsMax)w.bufferMsMax=bufferMs;
 w.outLatMsLast=outLatMs;
 if(outLatMs>w.outLatMsMax)w.outLatMsMax=outLatMs;
 w.volumeLast=volume;
 if(volume<w.volumeMin)w.volumeMin=volume;
 if(otherAudio)++w.otherAudioSamples;
 if(secondary)++w.secondarySamples;
 w.otherAudioLast=otherAudio?1:0;
 w.routeOutputsLast=routeOutputs;
 if(routeOutputs>w.routeOutputsMax)
  w.routeOutputsMax=routeOutputs;
 if(routeHash!=w.routeHashLast){++w.routeFlips;
  w.routeHashLast=routeHash;}
 if(categoryHash!=w.categoryHashLast){++w.categoryFlips;
  w.categoryHashLast=categoryHash;}}
struct Audsess282Summary{const char*shape="no-samples";};
static inline Audsess282Summary Audsess282Summarize(
 const Audsess282Window&w){
 Audsess282Summary s;if(!w.samples)return s;
 if(w.routeFlips>0)s.shape="audsess-route-changed-window";
 else if(w.otherAudioSamples>0)
  s.shape="audsess-other-audio-window";
 else if(w.rateMin>0&&w.rateMax>w.rateMin)
  s.shape="audsess-rate-changed-window";
 else if(w.categoryFlips>0)
  s.shape="audsess-category-changed-window";
 else if(w.outLatMsMax>100.0)
  s.shape="audsess-high-latency-window";
 else if(w.volumeMin<=0.0)s.shape="audsess-volume-zero-window";
 else s.shape="audsess-normal";
 return s;}
#endif
