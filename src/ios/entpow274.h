// entpow274.h - build 274 log-system tools, LOGGING ONLY.
// ent274: entity/actor window census sampled on the 2s diag tick,
// emitted per 10s (samples, max total/actors in window, avg actors,
// samples over the 24-actor zombie cap, zero-entity samples) - a lag
// or memory window can be matched to, or cleared of, entity load and
// a broken zombie cap. Instantaneous entities: line existed; the
// window max/delta/cap-proximity did not.
// pow274: power/thermal window census sampled on the same tick
// (battery level/state, low-power samples+flips, thermal-state sample
// counts) per 10s - an FPS cap window can be matched to, or cleared
// of, Low Power Mode / thermal throttling / low battery. Shapes are
// descriptive, never a guessed cause.
#ifndef BAZOMBA_ENTPOW274_H
#define BAZOMBA_ENTPOW274_H
#include <cstdint>
struct Ent274Window{uint64_t samples=0,sumActors=0,over24=0,zero=0;
 int maxTotal=0,maxActors=0,lastTotal=0,lastActors=0;};
static inline void Ent274Add(Ent274Window&w,int total,int actors){
 if(total<0)total=0;
 if(actors<0)actors=0;
 ++w.samples; w.sumActors+=(uint64_t)actors;
 if(total>w.maxTotal)w.maxTotal=total;
 if(actors>w.maxActors)w.maxActors=actors;
 if(actors>24)++w.over24;
 if(total==0)++w.zero;
 w.lastTotal=total; w.lastActors=actors;}
struct Ent274Summary{double avgActors=0;const char*shape="no-samples";};
static inline Ent274Summary Ent274Summarize(const Ent274Window&w){
 Ent274Summary s; if(!w.samples)return s;
 s.avgActors=(double)w.sumActors/(double)w.samples;
 if(w.over24>0)s.shape="actors-over-24-cap";
 else if(w.zero==w.samples)s.shape="zero-entities-window";
 else if(w.maxActors>=20)s.shape="actors-near-cap";
 else if(w.maxTotal>=800)s.shape="entity-heavy-window";
 else s.shape="entities-normal";
 return s;}
struct Pow274Window{uint64_t samples=0,thermal[4]={},lowPower=0,
 lowPowerFlips=0,battState[4]={},levelSamples=0;
 int lastLowPower=-1,levelFirst=-1,levelLast=-1,levelMin=-1,
 thermalMax=0,lowPowerNow=0;};
static inline void Pow274Add(Pow274Window&w,int thermal,int lowPower,
 int battState,int levelPct){
 ++w.samples;
 if(thermal<0)thermal=0;
 if(thermal>3)thermal=3;
 ++w.thermal[thermal]; if(thermal>w.thermalMax)w.thermalMax=thermal;
 lowPower=lowPower?1:0;
 if(lowPower)++w.lowPower;
 if(w.lastLowPower>=0&&lowPower!=w.lastLowPower)++w.lowPowerFlips;
 w.lastLowPower=lowPower; w.lowPowerNow=lowPower;
 if(battState<0)battState=0;
 if(battState>3)battState=3;
 ++w.battState[battState];
 if(levelPct>=0){ if(levelPct>100)levelPct=100;
  ++w.levelSamples;
  if(w.levelFirst<0)w.levelFirst=levelPct;
  w.levelLast=levelPct;
  if(w.levelMin<0||levelPct<w.levelMin)w.levelMin=levelPct;}}
struct Pow274Summary{int drainPct=0;const char*shape="no-samples";};
static inline Pow274Summary Pow274Summarize(const Pow274Window&w){
 Pow274Summary s; if(!w.samples)return s;
 if(w.levelFirst>=0&&w.levelLast>=0)s.drainPct=w.levelFirst-w.levelLast;
 if(w.lowPower>0)s.shape="low-power-window";
 else if(w.thermal[3]>0)s.shape="thermal-critical-window";
 else if(w.thermal[2]>0)s.shape="thermal-serious-window";
 else if(w.levelMin>=0&&w.levelMin<=20&&w.battState[1]>0)
  s.shape="battery-low-unplugged";
 else if(w.battState[2]>0)s.shape="charging-window";
 else s.shape="power-normal";
 return s;}
#endif
