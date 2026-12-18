// zonereg281.h - build 281 log-system tools, LOGGING ONLY.
// mzone281: per-malloc-zone census per 10s window (sampled on the
// 2s diag tick). mem269 prints only the AGGREGATE malloc statistics,
// so which zone grows / fragments was invisible. Counts and bytes
// only, no zone names logged. Reads only (malloc_get_all_zones +
// malloc_zone_statistics).
// vmreg281: VM region census per 10s window (vm_region_64 walk,
// capped). mem269/vm278 give footprint and system totals; the
// region shape of this task (count, mapped/resident/dirtied/
// swapped/reusable pages, share-mode mix, largest region) was
// never counted, so region-count blowups and dirty-page growth
// could not be located in time. Reads only.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_ZONEREG281_H
#define BAZOMBA_ZONEREG281_H
#include <cstdint>
struct Mzone281Window{uint64_t samples=0;
 int zonesLast=0,zonesMax=0;
 uint64_t firstInUse=0,lastInUse=0,maxInUse=0;
 uint64_t allocLast=0,sizeAllocLast=0;
 uint64_t largestInUseLast=0;int largestIdxLast=-1;};
static inline void Mzone281Add(Mzone281Window&w,int zones,
 uint64_t inUse,uint64_t alloc,uint64_t sizeAlloc,
 uint64_t largestInUse,int largestIdx){
 if(!w.samples)w.firstInUse=inUse;
 ++w.samples;w.zonesLast=zones;
 if(zones>w.zonesMax)w.zonesMax=zones;
 w.lastInUse=inUse;
 if(inUse>w.maxInUse)w.maxInUse=inUse;
 w.allocLast=alloc;w.sizeAllocLast=sizeAlloc;
 w.largestInUseLast=largestInUse;w.largestIdxLast=largestIdx;}
struct Mzone281Summary{int64_t deltaInUse=0;
 double largestSharePct=0,fragPct=0;
 const char*shape="no-samples";};
static inline Mzone281Summary Mzone281Summarize(
 const Mzone281Window&w){
 Mzone281Summary s;if(!w.samples)return s;
 s.deltaInUse=(int64_t)w.lastInUse-(int64_t)w.firstInUse;
 if(w.lastInUse)s.largestSharePct=
  100.0*(double)w.largestInUseLast/(double)w.lastInUse;
 if(w.sizeAllocLast>w.lastInUse&&w.sizeAllocLast)
  s.fragPct=100.0*(double)(w.sizeAllocLast-w.lastInUse)/
   (double)w.sizeAllocLast;
 if(s.deltaInUse>=64ll*1024*1024)s.shape="mzone-growth-window";
 else if(s.fragPct>=50.0)s.shape="mzone-fragmentation-heavy-window";
 else if(w.zonesLast>=32)s.shape="mzone-many-zones-window";
 else if(s.largestSharePct>=90.0&&w.zonesLast>1)
  s.shape="mzone-single-zone-dominant-window";
 else s.shape="mzone-normal";
 return s;}
struct Vmreg281Window{uint64_t samples=0;
 int regionsLast=0,regionsMax=0,truncatedLast=0;
 uint64_t mappedLast=0;
 uint64_t firstResident=0,lastResident=0,maxResident=0;
 uint64_t dirtiedLast=0,swappedLast=0,reusableLast=0;
 int cowLast=0,privateLast=0,sharedLast=0,emptyLast=0,
     otherShareLast=0,externalPagerLast=0;
 uint64_t largestRegionLast=0;};
static inline void Vmreg281Add(Vmreg281Window&w,int regions,
 int truncated,uint64_t mapped,uint64_t resident,
 uint64_t dirtied,uint64_t swapped,uint64_t reusable,
 int cow,int priv,int shared,int empty,int otherShare,
 int externalPager,uint64_t largestRegion){
 if(!w.samples)w.firstResident=resident;
 ++w.samples;w.regionsLast=regions;
 if(regions>w.regionsMax)w.regionsMax=regions;
 w.truncatedLast=truncated;w.mappedLast=mapped;
 w.lastResident=resident;
 if(resident>w.maxResident)w.maxResident=resident;
 w.dirtiedLast=dirtied;w.swappedLast=swapped;
 w.reusableLast=reusable;w.cowLast=cow;w.privateLast=priv;
 w.sharedLast=shared;w.emptyLast=empty;
 w.otherShareLast=otherShare;
 w.externalPagerLast=externalPager;
 w.largestRegionLast=largestRegion;}
struct Vmreg281Summary{int64_t deltaResident=0;
 double dirtiedPct=0;
 const char*shape="no-samples";};
static inline Vmreg281Summary Vmreg281Summarize(
 const Vmreg281Window&w){
 Vmreg281Summary s;if(!w.samples)return s;
 s.deltaResident=(int64_t)w.lastResident-(int64_t)w.firstResident;
 if(w.lastResident)s.dirtiedPct=
  100.0*(double)w.dirtiedLast/(double)w.lastResident;
 if(w.truncatedLast)s.shape="vmreg-truncated-walk-window";
 else if(s.deltaResident>=128ll*1024*1024)
  s.shape="vmreg-resident-growth-window";
 else if(w.regionsLast>=8000)s.shape="vmreg-region-blowup-window";
 else if(w.swappedLast>=64ull*1024*1024)
  s.shape="vmreg-swapped-heavy-window";
 else if(s.dirtiedPct>=80.0)s.shape="vmreg-dirtied-heavy-window";
 else s.shape="vmreg-normal";
 return s;}
#endif
