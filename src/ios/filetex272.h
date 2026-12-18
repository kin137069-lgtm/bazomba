// filetex272.h - build 272 log-system tools, LOGGING ONLY.
// file272: CreateFileA open timeline (ok/fail by file class, read vs
// write, resolve+open duration, slow opens) per 10s window - a lag
// window can be matched to, or cleared of, file-open work.
// texfp272: texture fallback FINGERPRINTS (reason+format+size+levels+
// faces+rt/ds, handle hash for dangling) - tex268 counts reasons,
// this says whether ONE texture shape dominates or many distinct
// textures fall back. Shapes are descriptive, never a guessed cause.
#ifndef BAZOMBA_FILETEX272_H
#define BAZOMBA_FILETEX272_H
#include <cstdint>
#include <cstring>
static inline int File272Classify(const char*path){
 if(!path||!path[0])return 5;
 const char*dot=nullptr;
 for(const char*p=path;*p;++p){if(*p=='.')dot=p;else if(*p=='/'||*p=='\\')dot=nullptr;}
 if(!dot||!dot[1])return 5;
 char e[8]; unsigned n=0;
 for(const char*p=dot+1;*p&&n<7;++p){char c=*p;if(c>='A'&&c<='Z')c=(char)(c-'A'+'a');e[n++]=c;}
 e[n]=0;
 if(!strcmp(e,"kbz"))return 0;
 if(!strcmp(e,"ff"))return 1;
 if(!strcmp(e,"iwd"))return 2;
 if(!strcmp(e,"bik"))return 3;
 if(!strcmp(e,"wav")||!strcmp(e,"mp3")||!strcmp(e,"ogg"))return 4;
 return 5;}
static inline const char*File272ClassName(int c){
 switch(c){case 0:return "kbz";case 1:return "ff";case 2:return "iwd";
 case 3:return "bik";case 4:return "audio";default:return "other";}}
struct File272Sample{uint64_t opens=0,ok=0,fail=0,readOpens=0,writeOpens=0,
 slow10=0,slow50=0,totalUs=0,maxUs=0,byClass[6]={},failByClass[6]={};
 int lastErrno=0,lastFailClass=5;};
struct File272Delta{int havePrev=0,reset=0;uint64_t dOpens=0,dOk=0,dFail=0,
 dRead=0,dWrite=0,dSlow10=0,dSlow50=0,dByClass[6]={},dFailByClass[6]={};
 double avgMs=0;const char*shape="no-prev";};
static inline uint64_t F272Sub(uint64_t c,uint64_t p,int*r){if(c>=p)return c-p;*r=1;return c;}
static inline File272Delta File272Compute(const File272Sample*prev,const File272Sample&cur){
 File272Delta d; if(!prev)return d; d.havePrev=1;
 d.dOpens=F272Sub(cur.opens,prev->opens,&d.reset);
 d.dOk=F272Sub(cur.ok,prev->ok,&d.reset);
 d.dFail=F272Sub(cur.fail,prev->fail,&d.reset);
 d.dRead=F272Sub(cur.readOpens,prev->readOpens,&d.reset);
 d.dWrite=F272Sub(cur.writeOpens,prev->writeOpens,&d.reset);
 d.dSlow10=F272Sub(cur.slow10,prev->slow10,&d.reset);
 d.dSlow50=F272Sub(cur.slow50,prev->slow50,&d.reset);
 for(int i=0;i<6;++i){d.dByClass[i]=F272Sub(cur.byClass[i],prev->byClass[i],&d.reset);
  d.dFailByClass[i]=F272Sub(cur.failByClass[i],prev->failByClass[i],&d.reset);}
 uint64_t dUs=F272Sub(cur.totalUs,prev->totalUs,&d.reset);
 if(d.dOpens)d.avgMs=(double)dUs/(double)d.dOpens/1000.0;
 if(d.dOpens==0)d.shape="no-open-window";
 else if(d.dFail>0)d.shape="failures-present";
 else if(d.dSlow50>0)d.shape="slow-open-over-50ms";
 else if(d.dSlow10>0)d.shape="slow-open-over-10ms";
 else d.shape="opens-clean";
 return d;}
// reason: 1 dangling 2 nullWhite 3 neverUploaded 4 noGPU 5 depthNoCopy 6 feedback
static inline uint64_t TexFp272Key(unsigned reason,unsigned fmt,unsigned w,
 unsigned h,unsigned levels,unsigned faces,int rt,int ds,uint64_t handleHash){
 uint64_t x=1469598103934665603ULL;
 uint64_t v[9]={reason,fmt,w,h,levels,faces,(uint64_t)(rt?1:0),(uint64_t)(ds?1:0),handleHash};
 for(int i=0;i<9;++i){x^=v[i]+0x9e3779b97f4a7c15ULL+(x<<6)+(x>>2);
  x*=1099511628211ULL;}
 return x?x:1;}
static inline const char*TexFp272ReasonName(unsigned r){
 switch(r){case 1:return "dangling";case 2:return "nullWhite";
 case 3:return "neverUploaded";case 4:return "noGPU";
 case 5:return "depthNoCopy";case 6:return "feedback";default:return "?";}}
struct TexFp272Sample{uint64_t total=0,distinct=0,overflow=0,topCount=0;
 unsigned topReason=0,topFmt=0,topW=0,topH=0,topLevels=0;};
struct TexFp272Delta{int havePrev=0,reset=0;uint64_t dTotal=0,dDistinct=0,dOverflow=0;
 double topSharePct=0;const char*shape="no-prev";};
static inline TexFp272Delta TexFp272Compute(const TexFp272Sample*prev,const TexFp272Sample&cur){
 TexFp272Delta d; if(!prev)return d; d.havePrev=1;
 d.dTotal=F272Sub(cur.total,prev->total,&d.reset);
 d.dDistinct=F272Sub(cur.distinct,prev->distinct,&d.reset);
 d.dOverflow=F272Sub(cur.overflow,prev->overflow,&d.reset);
 if(cur.total)d.topSharePct=100.0*(double)cur.topCount/(double)cur.total;
 if(cur.total==0)d.shape="no-fallback-yet";
 else if(d.dTotal==0)d.shape="no-fallback-window";
 else if(d.topSharePct>=80.0)d.shape="one-fingerprint-dominates";
 else if(cur.distinct>=32)d.shape="many-distinct-fingerprints";
 else d.shape="mixed-fingerprints";
 return d;}
#endif
