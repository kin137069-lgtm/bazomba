// procnet277.h - build 277 log-system tools, LOGGING ONLY.
// proc277: kernel process-accounting window (getrusage RUSAGE_SELF)
// sampled on the 2s diag tick, emitted per 10s: user/sys CPU seconds
// and % of window, minor/major page faults, voluntary/involuntary
// context switches, max RSS. thread269 censuses threads; this is the
// kernel's own accounting, so a lag window can be matched to, or
// cleared of, major-fault paging (compressed-memory thrash), kernel
// time, or scheduler churn. Reads only.
// net277: network-interface census on the same tick (getifaddrs):
// interfaces up, IPv4/IPv6 counts, en0 (Wi-Fi) and utun (VPN) presence,
// and address-set flips via a hash - addresses themselves are never
// logged. A menu/online stall window can be matched to, or cleared
// of, Wi-Fi loss, VPN tunnel changes, or interface churn.
// Shapes are descriptive, never a guessed cause.
#ifndef BAZOMBA_PROCNET277_H
#define BAZOMBA_PROCNET277_H
#include <cstdint>
struct Proc277Window{uint64_t samples=0;
 double tFirst=0,tLast=0,userFirst=0,userLast=0,sysFirst=0,sysLast=0;
 int64_t minfltFirst=0,minfltLast=0,majfltFirst=0,majfltLast=0;
 int64_t nvcswFirst=0,nvcswLast=0,nivcswFirst=0,nivcswLast=0;
 int64_t maxrssKB=0;int have=0;};
static inline void Proc277Add(Proc277Window&w,double tSec,double userSec,
 double sysSec,int64_t minflt,int64_t majflt,int64_t nvcsw,
 int64_t nivcsw,int64_t maxrssKB){
 ++w.samples;
 if(!w.have){w.have=1;w.tFirst=tSec;w.userFirst=userSec;
  w.sysFirst=sysSec;w.minfltFirst=minflt;w.majfltFirst=majflt;
  w.nvcswFirst=nvcsw;w.nivcswFirst=nivcsw;}
 w.tLast=tSec;w.userLast=userSec;w.sysLast=sysSec;
 w.minfltLast=minflt;w.majfltLast=majflt;
 w.nvcswLast=nvcsw;w.nivcswLast=nivcsw;
 if(maxrssKB>w.maxrssKB)w.maxrssKB=maxrssKB;}
struct Proc277Summary{double elapsedSec=0,userDeltaSec=0,sysDeltaSec=0,
 cpuPct=0,sysPctOfCpu=0;
 int64_t minfltDelta=0,majfltDelta=0,nvcswDelta=0,nivcswDelta=0;
 const char*shape="no-samples";};
static inline Proc277Summary Proc277Summarize(const Proc277Window&w){
 Proc277Summary s;if(!w.samples)return s;
 s.elapsedSec=w.tLast-w.tFirst;if(s.elapsedSec<0)s.elapsedSec=0;
 s.userDeltaSec=w.userLast-w.userFirst;if(s.userDeltaSec<0)s.userDeltaSec=0;
 s.sysDeltaSec=w.sysLast-w.sysFirst;if(s.sysDeltaSec<0)s.sysDeltaSec=0;
 double cpu=s.userDeltaSec+s.sysDeltaSec;
 if(s.elapsedSec>0)s.cpuPct=100.0*cpu/s.elapsedSec;
 if(cpu>0)s.sysPctOfCpu=100.0*s.sysDeltaSec/cpu;
 s.minfltDelta=w.minfltLast-w.minfltFirst;if(s.minfltDelta<0)s.minfltDelta=0;
 s.majfltDelta=w.majfltLast-w.majfltFirst;if(s.majfltDelta<0)s.majfltDelta=0;
 s.nvcswDelta=w.nvcswLast-w.nvcswFirst;if(s.nvcswDelta<0)s.nvcswDelta=0;
 s.nivcswDelta=w.nivcswLast-w.nivcswFirst;if(s.nivcswDelta<0)s.nivcswDelta=0;
 if(s.majfltDelta>=100)s.shape="major-fault-paging-window";
 else if(cpu>0&&s.sysPctOfCpu>=40.0)s.shape="kernel-time-heavy-window";
 else if(s.cpuPct>=250.0)s.shape="cpu-saturated-window";
 else if(s.nivcswDelta>=20000)s.shape="scheduler-churn-window";
 else s.shape="proc-normal";
 return s;}
struct Net277Window{uint64_t samples=0,flips=0,en0Samples=0,utunSamples=0;
 int upLast=0,upMin=-1,upMax=0,v4Last=0,v6Last=0,utunLast=0;
 uint64_t hashLast=0;int have=0;};
static inline void Net277Add(Net277Window&w,int up,int v4,int v6,
 int en0Up,int utunUp,uint64_t addrHash){
 ++w.samples;
 if(w.have&&addrHash!=w.hashLast)++w.flips;
 w.have=1;w.hashLast=addrHash;
 w.upLast=up;w.v4Last=v4;w.v6Last=v6;w.utunLast=utunUp;
 if(w.upMin<0||up<w.upMin)w.upMin=up;
 if(up>w.upMax)w.upMax=up;
 if(en0Up)++w.en0Samples;
 if(utunUp>0)++w.utunSamples;}
struct Net277Summary{const char*shape="no-samples";};
static inline Net277Summary Net277Summarize(const Net277Window&w){
 Net277Summary s;if(!w.samples)return s;
 if(w.flips>0)s.shape="interface-address-changed-window";
 else if(w.en0Samples==0)s.shape="no-wifi-interface-window";
 else if(w.en0Samples<w.samples)s.shape="wifi-interface-flapping-window";
 else if(w.utunSamples>0)s.shape="vpn-tunnel-present-window";
 else s.shape="net-normal";
 return s;}
#endif
