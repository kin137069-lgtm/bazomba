// qosfont299.h - build 299 log-system tools, LOGGING ONLY.
// qos299: main-thread scheduling census per 10s (QoS class,
// relative priority, sched policy/priority, is-main, current
// dispatch queue label hash flips; queries only, nothing set).
// A demoted main thread (thermal/background QoS) behind lag was
// invisible: thread269 counts CPU, not scheduling class.
// font299: installed-font census per 10s (family/font counts,
// family-set hash flips, no names logged; UIFont queries only).
// Missing/changed font set behind string/text rendering reports
// was invisible.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_QOSFONT299_H
#define BAZOMBA_QOSFONT299_H
#include <cstdint>
struct Qos299Window{uint64_t samples=0;
 int qosLast=0,qosMin=0,qosMax=0,relLast=0;
 int policyLast=0,prioLast=0,prioMin=0,prioMax=0;
 uint64_t mainSamples=0,lowSamples=0,backgroundSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Qos299Add(Qos299Window&w,int qos,int rel,
 int policy,int prio,int isMain,uint64_t queueHash){
 uint64_t hash=1469598103934665603ull;
 int v[5]={qos,rel,policy,prio,isMain};
 for(int i=0;i<5;++i){hash^=(uint64_t)(uint32_t)(v[i]+1000);
  hash*=1099511628211ull;}
 hash^=queueHash;hash*=1099511628211ull;
 if(!w.samples){w.hashLast=hash;w.qosMin=w.qosMax=qos;
  w.prioMin=w.prioMax=prio;}
 ++w.samples;w.qosLast=qos;w.relLast=rel;
 w.policyLast=policy;w.prioLast=prio;
 if(qos<w.qosMin)w.qosMin=qos;
 if(qos>w.qosMax)w.qosMax=qos;
 if(prio<w.prioMin)w.prioMin=prio;
 if(prio>w.prioMax)w.prioMax=prio;
 if(isMain)++w.mainSamples;
 if(qos>0&&qos<=0x11)++w.lowSamples;
 if(qos==0x09)++w.backgroundSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Qos299Summary{const char*shape="no-samples";};
static inline Qos299Summary Qos299Summarize(
 const Qos299Window&w){
 Qos299Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="qos-flapping-window";
 else if(w.hashFlips)s.shape="qos-changed-window";
 else if(w.backgroundSamples)s.shape="qos-background-window";
 else if(w.lowSamples)s.shape="qos-low-window";
 else if(w.mainSamples<w.samples)s.shape="qos-off-main-window";
 else s.shape="qos-normal";
 return s;}
struct Font299Window{uint64_t samples=0;
 uint64_t familiesLast=0,familiesMin=0,familiesMax=0;
 uint64_t fontsLast=0,fontsMax=0;
 uint64_t emptySamples=0,cappedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Font299Add(Font299Window&w,uint64_t families,
 uint64_t fonts,int capped,uint64_t setHash){
 uint64_t hash=1469598103934665603ull;
 hash^=families+100;hash*=1099511628211ull;
 hash^=fonts+100;hash*=1099511628211ull;
 hash^=setHash;hash*=1099511628211ull;
 if(!w.samples){w.hashLast=hash;
  w.familiesMin=w.familiesMax=families;}
 ++w.samples;w.familiesLast=families;w.fontsLast=fonts;
 if(families<w.familiesMin)w.familiesMin=families;
 if(families>w.familiesMax)w.familiesMax=families;
 if(fonts>w.fontsMax)w.fontsMax=fonts;
 if(!families)++w.emptySamples;
 if(capped)++w.cappedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Font299Summary{const char*shape="no-samples";};
static inline Font299Summary Font299Summarize(
 const Font299Window&w){
 Font299Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="font-flapping-window";
 else if(w.hashFlips)s.shape="font-changed-window";
 else if(w.emptySamples)s.shape="font-empty-window";
 else if(w.cappedSamples)s.shape="font-capped-window";
 else s.shape="font-normal";
 return s;}
#endif
