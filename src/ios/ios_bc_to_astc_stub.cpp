//359 astc359: real in-app BC->ASTC4x4 encoder (astcenc vendored by CI,
//pinned 5.0.0, NEON). Replaces build206 stub: convert336 BC textures
//now transcode at upload to ASTC (1B/px, old ASTC-pack residency)
//instead of RGBA8 (4B/px, texmem371->1157 footprint2078 jetsam).
//Thread-local contexts: uploads run on render/reader threads.
//PRE_FAST: bounded load cost; quality judged by Hamza pics.
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <cstdio>
#include <sys/stat.h>
#include "ios_bc_decode.h"
#include "astcenc.h"
namespace {
thread_local astcenc_context *g_ctx=nullptr;
thread_local int g_ctxState=0; //0 uninit 1 ok -1 fail
unsigned g_enc=0,g_fail=0; unsigned long long g_ms=0,g_px=0,g_savedMB=0;
const astcenc_swizzle g_sw={ASTCENC_SWZ_B,ASTCENC_SWZ_G,ASTCENC_SWZ_R,ASTCENC_SWZ_A};
int ensureCtx(){
  if(g_ctxState) return g_ctxState>0;
  astcenc_config cfg;
  if(astcenc_config_init(ASTCENC_PRF_LDR_SRGB,4,4,1,ASTCENC_PRE_FASTEST,0,&cfg)!=ASTCENC_SUCCESS){g_ctxState=-1;return 0;}
  if(astcenc_context_alloc(&cfg,1,&g_ctx)!=ASTCENC_SUCCESS){g_ctx=nullptr;g_ctxState=-1;return 0;}
  g_ctxState=1;return 1;
}
size_t astcSize(unsigned w,unsigned h){return (size_t)((w+3)/4)*((h+3)/4)*16;}
}
extern "C" int ios_astc359_ready(void){return ensureCtx();}
static unsigned g_cacheHit=0,g_cacheMiss=0;
static bool cachePath(const uint8_t*src,unsigned w,unsigned h,int format,char*out,size_t n){
  const char*home=getenv("HOME"); if(!home)return false;
  unsigned long long hash=1469598103934665603ULL;
  size_t bc=((w+3)/4)*((h+3)/4)*(format==0?8:16);
  for(size_t i=0;i<bc;i++){hash^=src[i];hash*=1099511628211ULL;}
  hash^=(unsigned long long)w<<32|h;hash*=1099511628211ULL;hash^=format;
  char dir[512];snprintf(dir,sizeof(dir),"%s/Documents/BO1/astc359",home);
  char tmp[512];snprintf(tmp,sizeof(tmp),"%s/Documents",home);mkdir(tmp,0777);
  snprintf(tmp,sizeof(tmp),"%s/Documents/BO1",home);mkdir(tmp,0777);mkdir(dir,0777);
  snprintf(out,n,"%s/%016llx_%ux%u_%d.astc",dir,hash,w,h,format);
  return true;
}
extern "C" size_t ios_bc_to_astc359(const uint8_t*src,unsigned w,unsigned h,int format,uint8_t*dst){
  if(!src||!dst||!w||!h||format<0||format>2||!ensureCtx()){__sync_fetch_and_add(&g_fail,1);return 0;}
  //359 disk cache: first encode per texture once, repeats instant.
  char path[640]; bool havePath=cachePath(src,w,h,format,path,sizeof(path));
  size_t want=astcSize(w,h);
  if(havePath){FILE*f=fopen(path,"rb");if(f){size_t rd=fread(dst,1,want,f);fclose(f);
    if(rd==want){__sync_fetch_and_add(&g_cacheHit,1);__sync_fetch_and_add(&g_enc,1);return want;}}
    __sync_fetch_and_add(&g_cacheMiss,1);}
  auto t0=std::chrono::steady_clock::now();
  size_t rgbaSize=(size_t)w*h*4;
  uint8_t*rgba=(uint8_t*)malloc(rgbaSize);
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
  __sync_fetch_and_add(&g_savedMB,(unsigned long long)((rgbaSize-out)>>20));
  if(havePath){char tmp[700];snprintf(tmp,sizeof(tmp),"%s.tmp%lu",path,(unsigned long)(uintptr_t)dst);
    FILE*f=fopen(tmp,"wb");if(f){fwrite(dst,1,out,f);fclose(f);rename(tmp,path);}}
  return out;
}
extern "C" void ios_astc359_counts(unsigned*o,unsigned long long*m){
  o[0]=g_enc;o[1]=g_fail;o[2]=g_cacheHit;o[3]=g_cacheMiss;m[0]=g_ms;m[1]=g_px;m[2]=g_savedMB;
}
// ffconv in-app interface: now real (convert336 future conversions ASTC)
extern "C" {
int bc_to_astc_init(void){return ensureCtx()?0:-1;}
void bc_to_astc_shutdown(void){}
size_t bc_to_astc(const unsigned char*src,unsigned w,unsigned h,int format,unsigned char*dst){
  return ios_bc_to_astc359(src,w,h,format,dst);
}
}
