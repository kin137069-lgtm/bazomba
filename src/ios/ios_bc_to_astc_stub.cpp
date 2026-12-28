//359 astc359 + 360 astc360: real in-app BC->ASTC4x4 encoder (astcenc
//vendored by CI, pinned 5.0.0, NEON). convert336 BC textures transcode
//at upload to ASTC (1B/px) instead of RGBA8 (4B/px).
//360: Hamza Cuba 359 freeze stack proved synchronous encode on the
//stream thread (astcenc_compress_image <- Image_LoadDxtc <-
//R_StreamUpdate_ProcessFileCallbacks, presentFps 0, jetsam 2086/11)
//and >=1Mpx threshold left smaller textures RGBA resident 930MB.
//astc360: threshold 262144px (callers); inline encode ONLY on cache
//hit or menu/map-loading; gameplay cache-miss uploads RGBA immediately
//(old path) and queues a bounded background encode (utility QoS,
//capped queue+bytes, counted drops/dedup) writing the disk cache for
//the next load. Stream/frame thread never encodes during gameplay.
//Encode fail counted, zero-filled by caller, never crash. No quality
//or resolution cut. savedMB fixed: 359 added (rgba-astc)>>20 per mip,
//tiny mips (rgba<astc) underflowed size_t = garbage 598134325510241;
//360 accumulates saved BYTES only when rgba>astc, MB derived at read.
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
#include <unordered_set>
#include <sys/stat.h>
#include <pthread.h>
#include "ios_bc_decode.h"
#include "astcenc.h"
//360 loading probe: same derivation as Metal_CurrentMapAndContext /
//lifesum (menu: map empty/?/frontend or movie; loading: map set, no
//entities; else gameplay). Stored dvar/entity reads only.
extern "C" void IOS_DiagEntityCounts(int*,int*);
struct dvar_s; const dvar_s *Dvar_FindVar(const char*);
const char *Dvar_GetString(const char*);
bool Dvar_GetBool(const char*);
namespace {
thread_local astcenc_context *g_ctx=nullptr;
thread_local int g_ctxState=0;
unsigned g_enc=0,g_fail=0,g_cacheHit=0,g_cacheMiss=0;
unsigned g_inlineEnc=0,g_bgQueued=0,g_bgDone=0,g_bgDrops=0,g_bgDedup=0;
unsigned g_rgbaFallback=0,g_probeHit=0,g_probeMiss=0;
unsigned long long g_ms=0,g_px=0,g_savedBytes=0,g_bgMs=0,g_inlineMs=0;
const astcenc_swizzle g_sw={ASTCENC_SWZ_B,ASTCENC_SWZ_G,ASTCENC_SWZ_R,ASTCENC_SWZ_A};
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
bool cachePath(unsigned long long hash,unsigned w,unsigned h,int format,char*out,size_t n){
  const char*home=getenv("HOME"); if(!home)return false;
  char dir[512];snprintf(dir,sizeof(dir),"%s/Documents/BO1/astc359",home);
  char tmp[512];snprintf(tmp,sizeof(tmp),"%s/Documents",home);mkdir(tmp,0777);
  snprintf(tmp,sizeof(tmp),"%s/Documents/BO1",home);mkdir(tmp,0777);mkdir(dir,0777);
  snprintf(out,n,"%s/%016llx_%ux%u_%d.astc",dir,hash,w,h,format);
  return true;
}
void noteSaved(unsigned w,unsigned h){
  size_t rgba=(size_t)w*h*4, out=astcSize(w,h);
  if(rgba>out) __sync_fetch_and_add(&g_savedBytes,(unsigned long long)(rgba-out));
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
  char path[640];
  if(cachePath(hashBc(src,w,h,format),w,h,format,path,sizeof(path))){
    char tmp[700];snprintf(tmp,sizeof(tmp),"%s.tmp%lu",path,(unsigned long)(uintptr_t)pthread_self());
    FILE*f=fopen(tmp,"wb");if(f){fwrite(dst,1,out,f);fclose(f);rename(tmp,path);}
  }
  return out;
}
struct Job{uint8_t*bc;unsigned w,h;int fmt;unsigned long long hash;};
std::mutex g_qMu; std::condition_variable g_qCv;
std::deque<Job> g_q; std::unordered_set<unsigned long long> g_qSet;
size_t g_qBytes=0; unsigned g_qMaxDepth=0; bool g_workerStarted=false;
const size_t kQMaxJobs=96; const size_t kQMaxBytes=24u<<20;
void worker(){
  pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0);
  for(;;){
    Job j;
    { std::unique_lock<std::mutex> lk(g_qMu);
      g_qCv.wait(lk,[]{return !g_q.empty();});
      j=g_q.front();g_q.pop_front();g_qBytes-=bcSize(j.w,j.h,j.fmt);
      g_qSet.erase(j.hash); }
    size_t want=astcSize(j.w,j.h);
    uint8_t*dst=(uint8_t*)malloc(want?want:16);
    if(dst){ if(encodeNow(j.bc,j.w,j.h,j.fmt,dst,1)) __sync_fetch_and_add(&g_bgDone,1); free(dst); }
    else __sync_fetch_and_add(&g_fail,1);
    free(j.bc);
  }
}
} // namespace
extern "C" int ios_astc359_ready(void){return ensureCtx();}
extern "C" int ios_astc360_loading(void){
  const char*map="?";
  if(Dvar_FindVar("mapname")){const char*m=Dvar_GetString("mapname");if(m&&m[0])map=m;}
  if(Dvar_FindVar("com_movieIsPlaying")&&Dvar_GetBool("com_movieIsPlaying"))return 1;
  if(!strcmp(map,"?")||!strcmp(map,"frontend"))return 1;
  int total=0,actors=0;IOS_DiagEntityCounts(&total,&actors);
  return total<=0?1:0;
}
extern "C" int ios_astc360_cached(const uint8_t*src,unsigned w,unsigned h,int format){
  if(!src||!w||!h||format<0||format>2)return 0;
  char path[640];
  if(!cachePath(hashBc(src,w,h,format),w,h,format,path,sizeof(path)))return 0;
  struct stat st;
  int ok=(stat(path,&st)==0&&(size_t)st.st_size==astcSize(w,h))?1:0;
  __sync_fetch_and_add(ok?&g_probeHit:&g_probeMiss,1);
  return ok;
}
extern "C" void ios_astc360_queue(const uint8_t*src,unsigned w,unsigned h,int format){
  if(!src||!w||!h||format<0||format>2)return;
  unsigned long long hash=hashBc(src,w,h,format);
  size_t bc=bcSize(w,h,format);
  std::lock_guard<std::mutex> lk(g_qMu);
  if(g_qSet.count(hash)){__sync_fetch_and_add(&g_bgDedup,1);return;}
  if(g_q.size()>=kQMaxJobs||g_qBytes+bc>kQMaxBytes){__sync_fetch_and_add(&g_bgDrops,1);return;}
  uint8_t*copy=(uint8_t*)malloc(bc?bc:1);
  if(!copy){__sync_fetch_and_add(&g_bgDrops,1);return;}
  memcpy(copy,src,bc);
  Job job{copy,w,h,format,hash};
  auto it=g_q.begin();
  while(it!=g_q.end()&&(unsigned long long)it->w*it->h>=(unsigned long long)w*h)++it;
  g_q.insert(it,job);g_qSet.insert(hash);g_qBytes+=bc;
  if((unsigned)g_q.size()>g_qMaxDepth)g_qMaxDepth=(unsigned)g_q.size();
  __sync_fetch_and_add(&g_bgQueued,1);
  if(!g_workerStarted){g_workerStarted=true;std::thread(worker).detach();}
  g_qCv.notify_one();
}
extern "C" size_t ios_astc360_get(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst,int allowInline){
  if(!src||!dst||!w||!h||format<0||format>2||!ensureCtx()){__sync_fetch_and_add(&g_fail,1);return 0;}
  char path[640]; bool havePath=cachePath(hashBc(src,w,h,format),w,h,format,path,sizeof(path));
  size_t want=astcSize(w,h);
  if(havePath){FILE*f=fopen(path,"rb");if(f){size_t rd=fread(dst,1,want,f);fclose(f);
    if(rd==want){__sync_fetch_and_add(&g_cacheHit,1);__sync_fetch_and_add(&g_enc,1);noteSaved(w,h);return want;}}
    __sync_fetch_and_add(&g_cacheMiss,1);}
  if(!allowInline){
    __sync_fetch_and_add(&g_rgbaFallback,1);
    ios_astc360_queue(src,w,h,format);
    return 0;
  }
  size_t out=encodeNow(src,w,h,format,dst,0);
  if(out)noteSaved(w,h);
  return out;
}
extern "C" size_t ios_bc_to_astc359(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst){
  return ios_astc360_get(src,w,h,format,dst,1);
}
extern "C" void ios_astc359_counts(unsigned*o,unsigned long long*m){
  o[0]=g_enc;o[1]=g_fail;o[2]=g_cacheHit;o[3]=g_cacheMiss;
  m[0]=g_ms;m[1]=g_px;m[2]=g_savedBytes>>20;
}
extern "C" void ios_astc360_counts(unsigned*o,unsigned long long*m){
  o[0]=g_enc;o[1]=g_fail;o[2]=g_cacheHit;o[3]=g_cacheMiss;
  o[4]=g_inlineEnc;o[5]=g_bgQueued;o[6]=g_bgDone;o[7]=g_bgDrops;
  o[8]=g_bgDedup;o[9]=g_rgbaFallback;o[10]=g_probeHit;o[11]=g_probeMiss;
  { std::lock_guard<std::mutex> lk(g_qMu);
    o[12]=(unsigned)g_q.size();o[13]=g_qMaxDepth;m[5]=g_qBytes>>10; }
  m[0]=g_ms;m[1]=g_px;m[2]=g_savedBytes>>20;m[3]=g_bgMs;m[4]=g_inlineMs;
}
extern "C" {
int bc_to_astc_init(void){return ensureCtx()?0:-1;}
void bc_to_astc_shutdown(void){}
size_t bc_to_astc(const unsigned char*src,unsigned w,unsigned h,int format,unsigned char*dst){
  return ios_bc_to_astc359(src,w,h,format,dst);
}
}
