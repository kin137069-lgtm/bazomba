//359 astc359 + 360 astc360 + 361 astc361: real in-app BC->ASTC4x4
//encoder (astcenc vendored by CI, pinned 5.0.0, NEON). convert336 BC
//textures transcode at upload to ASTC (1B/px) instead of RGBA8 (4B/px).
//360 proved on Hamza Cuba: queue cap 96 jobs/24MB single utility worker
//dropped 4807 gameplay cache-miss encodes (bgQueued168 bgDone168),
//textures stayed RGBA resident 1160MB, footprint2039 avail58 jetsam;
//entity-count loading probe never allowed inline during Cuba streaming
//(connstate=10, entities existed); 262144px threshold left smaller BC
//textures RGBA. 361 undoes that ineffective cap exactly: threshold
//65536px (callers), queue 2048 jobs/96MB, 3 utility workers, dedup
//against done-set + on-disk cache so cached mips never eat queue slots,
//drops counted by reason and their hashes kept in a persisted retry set
//(Documents/BO1/astc359/pending361.txt, done361.txt) so a dropped job
//retries priority-first on its next upload instead of being lost.
//Inline encode ONLY true menu/movie or connstate<10 loading (never
//entity-count guessing); stream/frame thread never encodes in gameplay
//(connstate=10). Encode fail counted, zero-filled by caller, never
//crash. No quality or resolution cut. savedBytes only when rgba>astc.
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <cstdio>
#include <mutex>
#include <condition_variable>
#include <deque>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <sys/stat.h>
#include <pthread.h>
#include "ios_bc_decode.h"
#include "astcenc.h"
//361: true loading signal only. connstate: 0 disconnected,1 cinematic,
//2 ui-cinematic,3 logo,4 connecting,5 challenging,6 connected,
//7 sending-stats,8 loading,9 primed,10 active (src/client/cl_main.h).
extern "C" int IOS_GetLocalClientConnectionState(int);
struct dvar_s; const dvar_s *Dvar_FindVar(const char*);
const char *Dvar_GetString(const char*);
bool Dvar_GetBool(const char*);
namespace {
thread_local astcenc_context *g_ctx=nullptr;
thread_local int g_ctxState=0;
unsigned g_enc=0,g_fail=0,g_cacheHit=0,g_cacheMiss=0;
unsigned g_inlineEnc=0,g_bgQueued=0,g_bgDone=0,g_bgDrops=0,g_bgDedup=0;
unsigned g_rgbaFallback=0,g_probeHit=0,g_probeMiss=0;
unsigned g_dropJobs=0,g_dropBytes=0,g_dropAlloc=0,g_dedupCached=0;
unsigned g_retryRequeued=0,g_gateMenuMovie=0,g_gateConnLoading=0,g_gateGameplay=0;
unsigned g_probeHitB[4]={0,0,0,0},g_probeMissB[4]={0,0,0,0};
unsigned long long g_ms=0,g_px=0,g_savedBytes=0,g_bgMs=0,g_inlineMs=0;
unsigned long long g_astcUpBytes=0,g_rgbaUpBytes=0;
unsigned long long g_astcUpB[4]={0,0,0,0},g_rgbaUpB[4]={0,0,0,0};
const astcenc_swizzle g_sw={ASTCENC_SWZ_B,ASTCENC_SWZ_G,ASTCENC_SWZ_R,ASTCENC_SWZ_A};
int bucket361(unsigned w,unsigned h){
  unsigned long long px=(unsigned long long)w*h;
  return px<65536ULL?0:px<262144ULL?1:px<1048576ULL?2:3;
}
long long nowMs361(){
  return (long long)std::chrono::duration_cast<std::chrono::milliseconds>(
    std::chrono::steady_clock::now().time_since_epoch()).count();
}
int ensureCtx(){
  if(g_ctxState) return g_ctxState>0;
  astcenc_config cfg;
  if(astcenc_config_init(ASTCENC_PRF_LDR_SRGB,4,4,1,ASTCENC_PRE_FASTEST,0,&cfg)!=ASTCENC_SUCCESS){g_ctxState=-1;return 0;}
  if(astcenc_context_alloc(&cfg,1,&g_ctx)!=ASTCENC_SUCCESS){g_ctx=nullptr;g_ctxState=-1;return 0;}
  g_ctxState=1;return 1;
}
size_t astcSize(unsigned w,unsigned h){return (size_t)((w+3)/4)*((h+3)/4)*16;}
size_t bcSize(unsigned w,unsigned h,int f){return (size_t)((w+3)/4)*((h+3)/4)*(f==0?8:16);}
unsigned long long hashBc(const uint8_t*src,unsigned w,unsigned h,int format){
  unsigned long long hash=1469598103934665603ULL;
  size_t bc=bcSize(w,h,format);
  for(size_t i=0;i<bc;i++){hash^=src[i];hash*=1099511628211ULL;}
  hash^=(unsigned long long)w<<32|h;hash*=1099511628211ULL;hash^=(unsigned)format;
  return hash;
}
bool cacheDir(char*out,size_t n){
  const char*home=getenv("HOME"); if(!home)return false;
  char tmp[512];snprintf(tmp,sizeof(tmp),"%s/Documents",home);mkdir(tmp,0777);
  snprintf(tmp,sizeof(tmp),"%s/Documents/BO1",home);mkdir(tmp,0777);
  snprintf(out,n,"%s/Documents/BO1/astc359",home);mkdir(out,0777);
  return true;
}
bool cachePath(unsigned long long hash,unsigned w,unsigned h,int format,char*out,size_t n){
  char dir[512]; if(!cacheDir(dir,sizeof(dir)))return false;
  snprintf(out,n,"%s/%016llx_%ux%u_%d.astc",dir,hash,w,h,format);
  return true;
}
void noteSaved(unsigned w,unsigned h){
  size_t rgba=(size_t)w*h*4, out=astcSize(w,h);
  if(rgba>out) __sync_fetch_and_add(&g_savedBytes,(unsigned long long)(rgba-out));
}
//361 queue/dedup/retry state. Key mixes hash+dims+format.
struct Job{uint8_t*bc;unsigned w,h;int fmt;unsigned long long hash;long long enqMs;};
struct RetryInfo{unsigned long long hash;unsigned w,h;int fmt;};
std::mutex g_qMu; std::condition_variable g_qCv;
std::deque<Job> g_q; std::unordered_set<unsigned long long> g_qSet;
std::unordered_set<unsigned long long> g_doneSet;
std::unordered_map<unsigned long long,RetryInfo> g_retry;
size_t g_qBytes=0; unsigned g_qMaxDepth=0; int g_workersStarted=0;
bool g_setsLoaded=false,g_retryDirty=false;
const size_t kQMaxJobs=2048; const size_t kQMaxBytes=96u<<20;
const int kWorkers=3;
unsigned long long key361(unsigned long long hash,unsigned w,unsigned h,int fmt){
  unsigned long long k=hash^((unsigned long long)w<<32)^(unsigned long long)h^((unsigned long long)(fmt+1)*1099511628211ULL);
  return k?k:1;
}
void loadSetsLocked(){ //caller holds g_qMu; once, small text files
  if(g_setsLoaded)return; g_setsLoaded=true;
  char dir[512]; if(!cacheDir(dir,sizeof(dir)))return;
  char path[640];snprintf(path,sizeof(path),"%s/done361.txt",dir);
  FILE*f=fopen(path,"r");
  if(f){unsigned long long hash;unsigned w,h;int fmt;
    while(fscanf(f,"%llx %u %u %d",&hash,&w,&h,&fmt)==4)g_doneSet.insert(key361(hash,w,h,fmt));
    fclose(f);}
  snprintf(path,sizeof(path),"%s/pending361.txt",dir);
  f=fopen(path,"r");
  if(f){unsigned long long hash;unsigned w,h;int fmt;
    while(fscanf(f,"%llx %u %u %d",&hash,&w,&h,&fmt)==4){
      unsigned long long k=key361(hash,w,h,fmt);
      if(!g_doneSet.count(k))g_retry[k]=RetryInfo{hash,w,h,fmt};}
    fclose(f);}
}
void persistRetryLocked(){ //worker thread only, caller holds g_qMu copy-out done by caller pattern below
  char dir[512]; if(!cacheDir(dir,sizeof(dir)))return;
  char path[640],tmp[700];
  snprintf(path,sizeof(path),"%s/pending361.txt",dir);
  snprintf(tmp,sizeof(tmp),"%s.tmp%lu",path,(unsigned long)(uintptr_t)pthread_self());
  FILE*f=fopen(tmp,"w"); if(!f)return;
  for(auto&kv:g_retry)fprintf(f,"%016llx %u %u %d\n",kv.second.hash,kv.second.w,kv.second.h,kv.second.fmt);
  fclose(f);rename(tmp,path);
}
void appendDone(unsigned long long hash,unsigned w,unsigned h,int fmt){ //worker thread only
  char dir[512]; if(!cacheDir(dir,sizeof(dir)))return;
  char path[640];snprintf(path,sizeof(path),"%s/done361.txt",dir);
  FILE*f=fopen(path,"a"); if(!f)return;
  fprintf(f,"%016llx %u %u %d\n",hash,w,h,fmt);fclose(f);
}
size_t encodeNow(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst,int bg){
  if(!ensureCtx()){__sync_fetch_and_add(&g_fail,1);return 0;}
  auto t0=std::chrono::steady_clock::now();
  size_t rgbaSize=(size_t)w*h*4;
  uint8_t*rgba=(uint8_t*)malloc(rgbaSize?rgbaSize:4);
  if(!rgba){__sync_fetch_and_add(&g_fail,1);return 0;}
  ios_decode_bc(src,w,h,format,rgba);
  astcenc_image img; memset(&img,0,sizeof(img));
  img.dim_x=w;img.dim_y=h;img.dim_z=1;img.data_type=ASTCENC_TYPE_U8;
  void*planes[1]={rgba}; img.data=planes;
  size_t out=astcSize(w,h);
  astcenc_error err=astcenc_compress_image(g_ctx,&img,&g_sw,dst,out,0);
  free(rgba);
  unsigned long long ms=(unsigned long long)std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now()-t0).count();
  if(err!=ASTCENC_SUCCESS){__sync_fetch_and_add(&g_fail,1);return 0;}
  __sync_fetch_and_add(&g_enc,1);__sync_fetch_and_add(&g_ms,ms);
  __sync_fetch_and_add(&g_px,(unsigned long long)w*h);
  if(bg)__sync_fetch_and_add(&g_bgMs,ms);
  else{__sync_fetch_and_add(&g_inlineEnc,1);__sync_fetch_and_add(&g_inlineMs,ms);}
  unsigned long long hash=hashBc(src,w,h,format);
  char path[640];
  if(cachePath(hash,w,h,format,path,sizeof(path))){
    char tmp[700];snprintf(tmp,sizeof(tmp),"%s.tmp%lu",path,(unsigned long)(uintptr_t)pthread_self());
    FILE*f=fopen(tmp,"wb");if(f){fwrite(dst,1,out,f);fclose(f);rename(tmp,path);}
  }
  { std::lock_guard<std::mutex> lk(g_qMu);
    loadSetsLocked();
    g_doneSet.insert(key361(hash,w,h,format));
    if(g_retry.erase(key361(hash,w,h,format)))g_retryDirty=true; }
  if(bg)appendDone(hash,w,h,format);
  return out;
}
void worker(){
  pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0);
  unsigned sincePersist=0;
  for(;;){
    Job j;
    { std::unique_lock<std::mutex> lk(g_qMu);
      g_qCv.wait(lk,[]{return !g_q.empty();});
      j=g_q.front();g_q.pop_front();g_qBytes-=bcSize(j.w,j.h,j.fmt);
      g_qSet.erase(key361(j.hash,j.w,j.h,j.fmt)); }
    size_t want=astcSize(j.w,j.h);
    uint8_t*dst=(uint8_t*)malloc(want?want:16);
    if(dst){ if(encodeNow(j.bc,j.w,j.h,j.fmt,dst,1)) __sync_fetch_and_add(&g_bgDone,1); free(dst); }
    else __sync_fetch_and_add(&g_fail,1);
    free(j.bc);
    if(++sincePersist>=32){sincePersist=0;
      std::lock_guard<std::mutex> lk(g_qMu);
      if(g_retryDirty){persistRetryLocked();g_retryDirty=false;}}
  }
}
} // namespace
extern "C" int ios_astc359_ready(void){return ensureCtx();}
extern "C" int ios_astc361_loading(void){
  const char*map="?";
  if(Dvar_FindVar("mapname")){const char*m=Dvar_GetString("mapname");if(m&&m[0])map=m;}
  if(Dvar_FindVar("com_movieIsPlaying")&&Dvar_GetBool("com_movieIsPlaying")){
    __sync_fetch_and_add(&g_gateMenuMovie,1);return 1;}
  if(!strcmp(map,"?")||!strcmp(map,"frontend")){
    __sync_fetch_and_add(&g_gateMenuMovie,1);return 1;}
  int conn=IOS_GetLocalClientConnectionState(0);
  if(conn<10){__sync_fetch_and_add(&g_gateConnLoading,1);return 1;}
  __sync_fetch_and_add(&g_gateGameplay,1);return 0;
}
extern "C" int ios_astc361_cached(const uint8_t*src,unsigned w,unsigned h,int format){
  if(!src||!w||!h||format<0||format>2)return 0;
  char path[640];
  if(!cachePath(hashBc(src,w,h,format),w,h,format,path,sizeof(path)))return 0;
  struct stat st;
  int ok=(stat(path,&st)==0&&(size_t)st.st_size==astcSize(w,h))?1:0;
  __sync_fetch_and_add(ok?&g_probeHit:&g_probeMiss,1);
  __sync_fetch_and_add(ok?&g_probeHitB[bucket361(w,h)]:&g_probeMissB[bucket361(w,h)],1);
  return ok;
}
extern "C" void ios_astc361_queue(const uint8_t*src,unsigned w,unsigned h,int format){
  if(!src||!w||!h||format<0||format>2)return;
  unsigned long long hash=hashBc(src,w,h,format);
  unsigned long long key=key361(hash,w,h,format);
  size_t bc=bcSize(w,h,format);
  { std::lock_guard<std::mutex> lk(g_qMu); loadSetsLocked();
    if(g_doneSet.count(key)){__sync_fetch_and_add(&g_dedupCached,1);return;} }
  { char path[640];struct stat st; //already cached on disk: never queue
    if(cachePath(hash,w,h,format,path,sizeof(path))&&stat(path,&st)==0&&(size_t)st.st_size==astcSize(w,h)){
      std::lock_guard<std::mutex> lk(g_qMu);g_doneSet.insert(key);
      __sync_fetch_and_add(&g_dedupCached,1);return;} }
  std::lock_guard<std::mutex> lk(g_qMu);
  if(g_qSet.count(key)){__sync_fetch_and_add(&g_bgDedup,1);return;}
  bool isRetry=g_retry.count(key)!=0;
  if(g_q.size()>=kQMaxJobs||g_qBytes+bc>kQMaxBytes){
    __sync_fetch_and_add(&g_bgDrops,1);
    __sync_fetch_and_add(g_q.size()>=kQMaxJobs?&g_dropJobs:&g_dropBytes,1);
    if(!isRetry){g_retry[key]=RetryInfo{hash,w,h,format};g_retryDirty=true;}
    return;
  }
  uint8_t*copy=(uint8_t*)malloc(bc?bc:1);
  if(!copy){__sync_fetch_and_add(&g_bgDrops,1);__sync_fetch_and_add(&g_dropAlloc,1);
    if(!isRetry){g_retry[key]=RetryInfo{hash,w,h,format};g_retryDirty=true;}return;}
  memcpy(copy,src,bc);
  Job job{copy,w,h,format,hash,nowMs361()};
  if(isRetry){g_q.push_front(job);g_retry.erase(key);g_retryDirty=true;
    __sync_fetch_and_add(&g_retryRequeued,1);}
  else{
    auto it=g_q.begin();
    while(it!=g_q.end()&&(unsigned long long)it->w*it->h>=(unsigned long long)w*h)++it;
    g_q.insert(it,job);
  }
  g_qSet.insert(key);g_qBytes+=bc;
  if((unsigned)g_q.size()>g_qMaxDepth)g_qMaxDepth=(unsigned)g_q.size();
  __sync_fetch_and_add(&g_bgQueued,1);
  while(g_workersStarted<kWorkers){g_workersStarted++;std::thread(worker).detach();}
  g_qCv.notify_one();
}
extern "C" size_t ios_astc361_get(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst,int allowInline){
  if(!src||!dst||!w||!h||format<0||format>2||!ensureCtx()){__sync_fetch_and_add(&g_fail,1);return 0;}
  char path[640]; bool havePath=cachePath(hashBc(src,w,h,format),w,h,format,path,sizeof(path));
  size_t want=astcSize(w,h);
  if(havePath){FILE*f=fopen(path,"rb");if(f){size_t rd=fread(dst,1,want,f);fclose(f);
    if(rd==want){__sync_fetch_and_add(&g_cacheHit,1);__sync_fetch_and_add(&g_enc,1);noteSaved(w,h);return want;}}
    __sync_fetch_and_add(&g_cacheMiss,1);}
  if(!allowInline){
    __sync_fetch_and_add(&g_rgbaFallback,1);
    ios_astc361_queue(src,w,h,format);
    return 0;
  }
  size_t out=encodeNow(src,w,h,format,dst,0);
  if(out)noteSaved(w,h);
  return out;
}
//361 resident-upload accounting: cumulative BC upload bytes by chosen
//format and top-level size bucket (re-uploads counted; real resident
//total is texResidentMB from Metal in log361). Stored counters only.
extern "C" void ios_astc361_note(unsigned w,unsigned h,unsigned levels,unsigned faces,int isAstc){
  unsigned long long total=0;
  for(unsigned l=0;l<levels;l++){
    unsigned mw=w>>l;if(mw<1)mw=1; unsigned mh=h>>l;if(mh<1)mh=1;
    total+=(unsigned long long)(isAstc?astcSize(mw,mh):(size_t)mw*mh*4)*(faces?faces:1);
  }
  int b=bucket361(w,h);
  if(isAstc){__sync_fetch_and_add(&g_astcUpBytes,total);__sync_fetch_and_add(&g_astcUpB[b],total);}
  else{__sync_fetch_and_add(&g_rgbaUpBytes,total);__sync_fetch_and_add(&g_rgbaUpB[b],total);}
}
extern "C" size_t ios_bc_to_astc359(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst){
  return ios_astc361_get(src,w,h,format,dst,1);
}
extern "C" void ios_astc359_counts(unsigned*o,unsigned long long*m){
  o[0]=g_enc;o[1]=g_fail;o[2]=g_cacheHit;o[3]=g_cacheMiss;
  m[0]=g_ms;m[1]=g_px;m[2]=g_savedBytes>>20;
}
//o:0enc1fail2hit3miss4inline5queued6done7drops8dedup9rgbaFb10probeHit
//11probeMiss12depth13maxDepth14dropJobs15dropBytes16dropAlloc
//17dedupCached18retryPending19retryRequeued20gateMenu21gateConn
//22gateGame23workers24..27probeHitB28..31probeMissB
//m:0ms1px2savedMB3bgMs4inlineMs5queueKB6oldestAgeMs7astcUpMB8rgbaUpMB
//9..12astcUpB_MB13..16rgbaUpB_MB17queueBytesMB
extern "C" void ios_astc361_counts(unsigned*o,unsigned long long*m){
  o[0]=g_enc;o[1]=g_fail;o[2]=g_cacheHit;o[3]=g_cacheMiss;
  o[4]=g_inlineEnc;o[5]=g_bgQueued;o[6]=g_bgDone;o[7]=g_bgDrops;
  o[8]=g_bgDedup;o[9]=g_rgbaFallback;o[10]=g_probeHit;o[11]=g_probeMiss;
  o[14]=g_dropJobs;o[15]=g_dropBytes;o[16]=g_dropAlloc;o[17]=g_dedupCached;
  o[19]=g_retryRequeued;o[20]=g_gateMenuMovie;o[21]=g_gateConnLoading;o[22]=g_gateGameplay;
  for(int i=0;i<4;i++){o[24+i]=g_probeHitB[i];o[28+i]=g_probeMissB[i];}
  { std::lock_guard<std::mutex> lk(g_qMu);
    o[12]=(unsigned)g_q.size();o[13]=g_qMaxDepth;o[18]=(unsigned)g_retry.size();
    o[23]=(unsigned)g_workersStarted;m[5]=g_qBytes>>10;m[17]=g_qBytes>>20;
    long long oldest=0,now=nowMs361();
    for(auto&j:g_q){long long age=now-j.enqMs;if(age>oldest)oldest=age;}
    m[6]=(unsigned long long)(oldest>0?oldest:0); }
  m[0]=g_ms;m[1]=g_px;m[2]=g_savedBytes>>20;m[3]=g_bgMs;m[4]=g_inlineMs;
  m[7]=g_astcUpBytes>>20;m[8]=g_rgbaUpBytes>>20;
  for(int i=0;i<4;i++){m[9+i]=g_astcUpB[i]>>20;m[13+i]=g_rgbaUpB[i]>>20;}
}
extern "C" {
int bc_to_astc_init(void){return ensureCtx()?0:-1;}
void bc_to_astc_shutdown(void){}
size_t bc_to_astc(const unsigned char*src,unsigned w,unsigned h,int format,unsigned char*dst){
  return ios_bc_to_astc359(src,w,h,format,dst);
}
}
