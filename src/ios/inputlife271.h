// inputlife271.h - build 271 log-system tools, LOGGING ONLY.
// input271: touch down/move -> next presented frame latency.
// life271: lifecycle transition counts/durations (resign/become/
// background/foreground/memory-warning) per 10s window.
#ifndef BAZOMBA_INPUTLIFE271_H
#define BAZOMBA_INPUTLIFE271_H
#include <cstdint>
struct Input271Sample{uint64_t downs=0,moves=0,matched=0,unmatched=0,latUs=0,latMaxUs=0,over50=0,over100=0;};
struct Input271Delta{int havePrev=0,reset=0;uint64_t dDowns=0,dMoves=0,dMatched=0,dUnmatched=0,dOver50=0,dOver100=0;double avgMs=0;const char*shape="no-prev";};
static inline uint64_t In271Sub(uint64_t c,uint64_t p,int*r){if(c>=p)return c-p;*r=1;return c;}
static inline Input271Delta Input271Compute(const Input271Sample*prev,const Input271Sample&cur){
 Input271Delta d; if(!prev)return d; d.havePrev=1;
 d.dDowns=In271Sub(cur.downs,prev->downs,&d.reset);
 d.dMoves=In271Sub(cur.moves,prev->moves,&d.reset);
 d.dMatched=In271Sub(cur.matched,prev->matched,&d.reset);
 d.dUnmatched=In271Sub(cur.unmatched,prev->unmatched,&d.reset);
 d.dOver50=In271Sub(cur.over50,prev->over50,&d.reset);
 d.dOver100=In271Sub(cur.over100,prev->over100,&d.reset);
 uint64_t dLat=In271Sub(cur.latUs,prev->latUs,&d.reset);
 if(d.dMatched)d.avgMs=(double)dLat/(double)d.dMatched/1000.0;
 if(d.dDowns+d.dMoves==0)d.shape="no-touch-window";
 else if(d.dMatched==0)d.shape="touch-no-presented-match";
 else if(d.dOver100>0)d.shape="latency-over-100ms-present";
 else if(d.dOver50>0)d.shape="latency-over-50ms-present";
 else d.shape="clean-window";
 return d;}
struct Life271Sample{uint64_t resign=0,become=0,bg=0,fg=0,memWarn=0,inactiveUs=0,inactiveMaxUs=0,bgUs=0,bgMaxUs=0;int inactiveNow=0,bgNow=0;};
struct Life271Delta{int havePrev=0,reset=0;uint64_t dResign=0,dBecome=0,dBg=0,dFg=0,dMemWarn=0;double dInactiveSec=0,dBgSec=0;const char*shape="no-prev";};
static inline Life271Delta Life271Compute(const Life271Sample*prev,const Life271Sample&cur){
 Life271Delta d; if(!prev)return d; d.havePrev=1;
 d.dResign=In271Sub(cur.resign,prev->resign,&d.reset);
 d.dBecome=In271Sub(cur.become,prev->become,&d.reset);
 d.dBg=In271Sub(cur.bg,prev->bg,&d.reset);
 d.dFg=In271Sub(cur.fg,prev->fg,&d.reset);
 d.dMemWarn=In271Sub(cur.memWarn,prev->memWarn,&d.reset);
 d.dInactiveSec=(double)In271Sub(cur.inactiveUs,prev->inactiveUs,&d.reset)/1e6;
 d.dBgSec=(double)In271Sub(cur.bgUs,prev->bgUs,&d.reset)/1e6;
 if(cur.bgNow)d.shape="background-now";
 else if(cur.inactiveNow)d.shape="inactive-now";
 else if(d.dMemWarn>0)d.shape="memory-warning-window";
 else if(d.dResign+d.dBg>0)d.shape="overlay-or-background-window";
 else d.shape="foreground-clean-window";
 return d;}
#endif
