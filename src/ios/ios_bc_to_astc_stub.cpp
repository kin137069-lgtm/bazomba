//363 pack363: OLD-WAY ASTC restored, runtime upload transcode UNDONE.
// Hamza 362 Cuba jetsam footprint2087 avail10 texmem1178 metal1481:
// runtime BC->ASTC at upload (359-362) did not restore old residency
// (build253 era footprint1292 avail805 texmem371 metal676, ASTC census
// 3283) because gameplay cache-miss stayed RGBA resident and small
// textures never qualified. Old way was ASTC IN THE DATA: iwi_to_astc
// rewrote .iwi in the .iwd set to format 0x1E and the kbz converter
// stamped embedded loadDefs D3DFMT_ASTC4X4, so upload was direct ASTC
// 1B/px with no encode, no cache, no queue. convert336 rebuilt kbz
// from OG .ff with a stub encoder (BC kept) and OG .iwd carry BC .iwi,
// so BC decoded to RGBA 4B/px at upload, tex ~3x, jetsam.
// 363: startup building, all at once, progress, resumable per file
// (atomic tmp+rename, marker astc363.txt name+size+mtime, fail-safe
// keep original on any failure, never saves/players): transcode BC
// .iwi inside main/*.iwd to ASTC 0x1E in place, BC embedded loadDefs
// in kbz/*.kbz to D3DFMT_ASTC4X4 (DXT3/5 same size; DXT1 expands the
// block and fixes every reloc/asset/string/fx offset), loose BC
// main/images/*.iwi likewise. New ff->kbz conversion already embeds
// ASTC via bc_to_astc below (real since 359, kept for convert time
// only). Upload paths are back to pre-359: ASTC data uploads direct,
// any remaining BC decodes RGBA and is counted by log363 census.
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <strings.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#include "ios_bc_decode.h"
#include "ios_diag.h"
#include "astcenc.h"
#include "../zlib/zlib.h"
#include <zstd.h>
extern "C" const char *IOS_GetGameDir(void);
extern "C" void IOS_ShaderProgress(const char *text, float fraction);
namespace {
thread_local astcenc_context *g_ctx=nullptr;
thread_local int g_ctxState=0;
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
std::atomic<unsigned long long> g_encPx{0},g_encFail{0};
std::atomic<unsigned> g_upN[3]; std::atomic<unsigned long long> g_upB[3];
std::atomic<unsigned> g_upBcSmall{0},g_upBcBig{0};
struct Pack363{
  unsigned iwdFiles=0,iwdDone=0,iwdSkipMarker=0,iwdRewritten=0,iwdFail=0;
  unsigned kbzFiles=0,kbzDone=0,kbzSkipMarker=0,kbzRewritten=0,kbzFail=0;
  unsigned looseFiles=0,looseRewritten=0,looseFail=0;
  unsigned iwiBc=0,iwiAstc=0,iwiOther=0,iwiBad=0,iwiTranscoded=0;
  unsigned embBc=0,embAstc=0,embTranscoded=0,embBad=0;
  unsigned junkDeleted=0,untouched=0; //364 pack junk/untouched counts
  unsigned filesTotal=0,filesScanned=0,entriesTotal=0,entriesChecked=0;
  unsigned embTotal=0,embChecked=0,unscanned=0,markerTrustedFiles=0; //364 every-byte
  unsigned long long bcMB=0,astcMB=0,elapsedSec=0,junkKB=0;
  unsigned long long bytesTotal=0,bytesScanned=0,bytesVerified=0,markerTrustedBytes=0;
  int ran=0;
} g_pack;
long long nowMs(){return (long long)std::chrono::duration_cast<std::chrono::milliseconds>(
  std::chrono::steady_clock::now().time_since_epoch()).count();}
uint16_t rd16(const uint8_t*p){uint16_t v;memcpy(&v,p,2);return v;}
uint32_t rd32(const uint8_t*p){uint32_t v;memcpy(&v,p,4);return v;}
void wr16(uint8_t*p,uint16_t v){memcpy(p,&v,2);}
void wr32(uint8_t*p,uint32_t v){memcpy(p,&v,4);}
bool endsWithCi(const std::string&s,const char*suf){
  size_t n=strlen(suf); return s.size()>=n&&strcasecmp(s.c_str()+s.size()-n,suf)==0;}
bool statFile(const std::string&p,long long*sz,long long*mt){
  struct stat st; if(stat(p.c_str(),&st)!=0)return false;
  if(sz)*sz=(long long)st.st_size; if(mt)*mt=(long long)st.st_mtime; return true;}
std::string findChild(const std::string&dir,const char*name){
  std::string t=dir+"/"+name; struct stat st;
  if(stat(t.c_str(),&st)==0)return t;
  DIR*d=opendir(dir.c_str()); if(!d)return "";
  std::string f; while(dirent*e=readdir(d))
    if(strcasecmp(e->d_name,name)==0){f=dir+"/"+e->d_name;break;}
  closedir(d); return f;}
std::vector<std::string> listSuffix(const std::string&dir,const char*suf){
  std::vector<std::string> out; DIR*d=opendir(dir.c_str()); if(!d)return out;
  while(dirent*e=readdir(d)){ std::string n=e->d_name;
    if(n=="."||n=="..")continue;
    if(endsWithCi(n,suf))out.push_back(dir+"/"+n); }
  closedir(d); std::sort(out.begin(),out.end()); return out;}
std::string baseName(const std::string&p){
  size_t s=p.find_last_of('/'); return s==std::string::npos?p:p.substr(s+1);}
bool readAll(const std::string&p,std::vector<uint8_t>&out){
  FILE*f=fopen(p.c_str(),"rb"); if(!f)return false;
  fseek(f,0,SEEK_END); long n=ftell(f); fseek(f,0,SEEK_SET);
  if(n<0){fclose(f);return false;}
  out.resize((size_t)n);
  bool ok=n==0||fread(out.data(),1,(size_t)n,f)==(size_t)n;
  fclose(f); return ok;}
size_t encodeBc(const uint8_t*src,unsigned w,unsigned h,int fmt,uint8_t*dst){
  if(!ensureCtx()||!src||!dst||!w||!h||fmt<0||fmt>2){g_encFail++;return 0;}
  size_t rgbaSize=(size_t)w*h*4;
  uint8_t*rgba=(uint8_t*)malloc(rgbaSize?rgbaSize:4);
  if(!rgba){g_encFail++;return 0;}
  ios_decode_bc(src,w,h,fmt,rgba);
  astcenc_image img; memset(&img,0,sizeof(img));
  img.dim_x=w;img.dim_y=h;img.dim_z=1;img.data_type=ASTCENC_TYPE_U8;
  void*planes[1]={rgba}; img.data=planes;
  size_t out=astcSize(w,h);
  astcenc_error err=astcenc_compress_image(g_ctx,&img,&g_sw,dst,out,0);
  free(rgba);
  if(err!=ASTCENC_SUCCESS){g_encFail++;return 0;}
  g_encPx+=(unsigned long long)w*h;
  return out;
}
// .iwi transcode (old iwi_to_astc, in-app). 1=transcoded, 0=not BC,
// -1=BC but invalid/failed (keep original).
int transcodeIwi(const uint8_t*in,size_t inSize,std::vector<uint8_t>&out){
  if(inSize<48||memcmp(in,"IWi",3)!=0||in[3]!=13)return 0;
  uint8_t fmt=in[4];
  if(fmt!=0x0B&&fmt!=0x0C&&fmt!=0x0D)return 0;
  uint8_t flags=in[5];
  int16_t dims[3]; memcpy(dims,in+6,6);
  if(dims[0]<=0||dims[1]<=0)return -1;
  unsigned w=(unsigned)dims[0],h=(unsigned)dims[1],dep=dims[2]>0?(unsigned)dims[2]:1;
  int32_t fsp0; memcpy(&fsp0,in+16,4);
  if(fsp0!=(int32_t)inSize)return -1;
  int bcFmt=fmt==0x0B?0:fmt==0x0C?1:2;
  unsigned mipCount=1;
  if(!(flags&2)){ for(unsigned r=1;r<w||r<h||r<dep;r*=2)mipCount++; }
  auto bcForFaces=[&](unsigned faces){ size_t s=0;
    for(unsigned m=0;m<mipCount;m++){unsigned mw=w>>m;if(mw<1)mw=1;
      unsigned mh=h>>m;if(mh<1)mh=1; s+=(size_t)faces*bcSize(mw,mh,bcFmt);} return s;};
  size_t pix=inSize-48,faces=0;
  if(pix==bcForFaces(6))faces=6; else if(pix==bcForFaces(1))faces=1; else return -1;
  out.assign(48,0);
  std::vector<size_t> astcMip(mipCount,0);
  const uint8_t*sp=in+48;
  for(unsigned mi=0;mi<mipCount;mi++){
    unsigned mip=mipCount-1-mi;
    unsigned mw=w>>mip;if(mw<1)mw=1; unsigned mh=h>>mip;if(mh<1)mh=1;
    astcMip[mip]=astcSize(mw,mh);
    for(unsigned f=0;f<faces;f++){
      size_t old=out.size(); out.resize(old+astcSize(mw,mh));
      if(encodeBc(sp,mw,mh,bcFmt,out.data()+old)!=astcSize(mw,mh))return -1;
      sp+=bcSize(mw,mh,bcFmt);
    }
  }
  memcpy(out.data(),in,48); out[4]=0x1E;
  for(int p=0;p<8;p++){ size_t s=48;
    for(unsigned m=(unsigned)p;m<mipCount;m++)s+=astcMip[m]*faces;
    int32_t v=(int32_t)s; memcpy(out.data()+16+4*p,&v,4); }
  return 1;
}
bool inflateRaw(const uint8_t*src,size_t srcSize,std::vector<uint8_t>&out,size_t expect){
  out.resize(expect);
  z_stream zs; memset(&zs,0,sizeof(zs));
  if(inflateInit2(&zs,-15)!=Z_OK)return false;
  zs.next_in=(Bytef*)src; zs.avail_in=(uInt)srcSize;
  zs.next_out=out.data(); zs.avail_out=(uInt)expect;
  int rc=inflate(&zs,Z_FINISH);
  size_t got=zs.total_out; inflateEnd(&zs);
  return (rc==Z_STREAM_END||rc==Z_OK||rc==Z_BUF_ERROR)&&got==expect;
}
bool deflateRaw(const uint8_t*src,size_t srcSize,std::vector<uint8_t>&out){
  z_stream zs; memset(&zs,0,sizeof(zs));
  if(deflateInit2(&zs,1,Z_DEFLATED,-15,8,Z_DEFAULT_STRATEGY)!=Z_OK)return false;
  out.resize(deflateBound(&zs,(uLong)srcSize));
  zs.next_in=(Bytef*)src; zs.avail_in=(uInt)srcSize;
  zs.next_out=out.data(); zs.avail_out=(uInt)out.size();
  int rc=deflate(&zs,Z_FINISH); size_t got=zs.total_out; deflateEnd(&zs);
  if(rc!=Z_STREAM_END)return false;
  out.resize(got); return true;
}
// ---- .iwd (zip) rewrite: BC .iwi entries -> ASTC, rest raw copy ----
struct ZipEntry{
  std::string name; uint16_t flags=0,method=0,time=0,date=0;
  uint32_t crc=0,compSize=0,uncompSize=0,localOff=0,extAttr=0;
  uint16_t verMade=0,verNeed=0,intAttr=0;
  std::string comment;
  size_t dataOff=0; // compressed data offset in source file
};
bool parseZip(const std::vector<uint8_t>&d,std::vector<ZipEntry>&entries){
  if(d.size()<22)return false;
  size_t eocd=SIZE_MAX;
  size_t scan=d.size()>65557?d.size()-65557:0;
  for(size_t i=d.size()-22;;i--){
    if(rd32(&d[i])==0x06054b50){eocd=i;break;}
    if(i==scan)break;
  }
  if(eocd==SIZE_MAX)return false;
  uint16_t disk=rd16(&d[eocd+4]),cdDisk=rd16(&d[eocd+6]);
  uint16_t count=rd16(&d[eocd+10]);
  uint32_t cdSize=rd32(&d[eocd+12]),cdOff=rd32(&d[eocd+16]);
  if(disk||cdDisk||count==0xFFFF||cdSize==0xFFFFFFFF||cdOff==0xFFFFFFFF)return false;
  if((size_t)cdOff+cdSize>eocd)return false;
  size_t p=cdOff;
  for(unsigned i=0;i<count;i++){
    if(p+46>d.size()||rd32(&d[p])!=0x02014b50)return false;
    ZipEntry e;
    e.verMade=rd16(&d[p+4]); e.verNeed=rd16(&d[p+6]);
    e.flags=rd16(&d[p+8]); e.method=rd16(&d[p+10]);
    e.time=rd16(&d[p+12]); e.date=rd16(&d[p+14]);
    e.crc=rd32(&d[p+16]); e.compSize=rd32(&d[p+20]); e.uncompSize=rd32(&d[p+24]);
    uint16_t nl=rd16(&d[p+28]),xl=rd16(&d[p+30]),cl=rd16(&d[p+32]);
    uint16_t diskStart=rd16(&d[p+34]);
    e.intAttr=rd16(&d[p+36]); e.extAttr=rd32(&d[p+38]); e.localOff=rd32(&d[p+42]);
    if(diskStart||e.compSize==0xFFFFFFFF||e.uncompSize==0xFFFFFFFF||e.localOff==0xFFFFFFFF)return false;
    if(e.flags&1)return false; // encrypted: keep original
    if(p+46+nl+xl+cl>d.size())return false;
    e.name.assign((const char*)&d[p+46],nl);
    e.comment.assign((const char*)&d[p+46+nl+xl],cl);
    size_t lo=e.localOff;
    if(lo+30>d.size()||rd32(&d[lo])!=0x04034b50)return false;
    uint16_t lnl=rd16(&d[lo+26]),lxl=rd16(&d[lo+28]);
    e.dataOff=lo+30+lnl+lxl;
    if(e.dataOff+e.compSize>d.size())return false;
    entries.push_back(e);
    p+=46+nl+xl+cl;
  }
  return true;
}
bool entryData(const std::vector<uint8_t>&d,const ZipEntry&e,std::vector<uint8_t>&out){
  if(e.method==0){
    if(e.compSize!=e.uncompSize)return false;
    out.assign(d.begin()+e.dataOff,d.begin()+e.dataOff+e.compSize); return true;
  }
  if(e.method==8)return inflateRaw(&d[e.dataOff],e.compSize,out,e.uncompSize);
  return false;
}
// Rewrite one iwd. Returns 1 rewritten, 0 no BC (original kept, no
// write), -1 failed (original kept). Progress callback per batch.
int rewriteIwd(const std::string&path,unsigned fileIdx,unsigned fileTotal,
               long long t0,const char*phase){
  std::vector<uint8_t> d;
  if(!readAll(path,d)){g_pack.unscanned++;IOS_DiagNote("pack364 unscanned file=%s reason=readFail build=364",baseName(path).c_str());return -1;}
  std::vector<ZipEntry> entries;
  if(!parseZip(d,entries)){g_pack.unscanned++;IOS_DiagNote("pack364 unscanned file=%s reason=zipParseFail build=364",baseName(path).c_str());return -1;}
  g_pack.filesScanned++; g_pack.bytesScanned+=d.size();
  g_pack.entriesTotal+=(unsigned)entries.size();
  //364 every-byte: decompress+CRC every entry, not only .iwi.
  for(auto&e:entries){
    std::vector<uint8_t> plain;
    if(!entryData(d,e,plain)||crc32(crc32(0,nullptr,0),plain.data(),(uInt)plain.size())!=e.crc){
      g_pack.unscanned++;
      IOS_DiagNote("pack364 unscanned file=%s entry=%s reason=entryReadOrCrcFail build=364",baseName(path).c_str(),e.name.c_str());
      return -1;
    }
    g_pack.entriesChecked++; g_pack.bytesVerified+=plain.size();
  }
  struct Job{ size_t idx; std::vector<uint8_t> plain; std::vector<uint8_t> astc; int rc=0; };
  std::unordered_map<size_t,std::vector<uint8_t>> replaced; // idx -> new plain
  unsigned bcHere=0;
  // Batch iwi entries (~48MB plain) and transcode in parallel.
  size_t i=0;
  while(i<entries.size()){
    std::vector<Job> jobs; size_t batchBytes=0;
    while(i<entries.size()&&batchBytes<(48u<<20)){
      const ZipEntry&e=entries[i];
      if(endsWithCi(e.name,".iwi")&&(e.method==0||e.method==8)){
        Job j; j.idx=i;
        if(entryData(d,e,j.plain)){ batchBytes+=j.plain.size(); jobs.push_back(std::move(j)); }
        else g_pack.iwiBad++;
      }
      i++;
    }
    if(jobs.empty())continue;
    std::atomic<size_t> next{0};
    auto worker=[&](){ for(size_t k; (k=next.fetch_add(1))<jobs.size(); ){
      Job&j=jobs[k];
      if(j.plain.size()>=48&&memcmp(j.plain.data(),"IWi",3)==0){
        uint8_t f=j.plain[4];
        if(f==0x1E){j.rc=2;}
        else if(f==0x0B||f==0x0C||f==0x0D){j.rc=transcodeIwi(j.plain.data(),j.plain.size(),j.astc);}
        else j.rc=3;
      } else j.rc=3;
    }};
    unsigned nthreads=std::min<unsigned>(4,(unsigned)jobs.size());
    std::vector<std::thread> th;
    for(unsigned t=1;t<nthreads;t++)th.emplace_back(worker);
    worker();
    for(auto&t:th)t.join();
    for(Job&j:jobs){
      if(j.rc==1){ replaced[j.idx]=std::move(j.astc); bcHere++;
        g_pack.iwiBc++; g_pack.iwiTranscoded++;
        g_pack.bcMB+=j.plain.size()>>20; g_pack.astcMB+=replaced[j.idx].size()>>20; }
      else if(j.rc==2)g_pack.iwiAstc++;
      else if(j.rc==3)g_pack.iwiOther++;
      else { g_pack.iwiBad++; }
      j.plain.clear(); j.plain.shrink_to_fit();
    }
    char text[640];
    snprintf(text,sizeof(text),
      "It may look stuck but it is not\n"
      "Building ASTC textures in your game files — first time only\n"
      "Old way restored: textures stored compressed, no lag building in game\n"
      "%s file %u/%u: %s\nTextures converted so far: %u\n"
      "%lld seconds elapsed — keep the app open, it resumes if interrupted",
      phase,fileIdx+1,fileTotal,baseName(path).c_str(),g_pack.iwiTranscoded,
      (nowMs()-t0)/1000);
    IOS_ShaderProgress(text,fileTotal?(float)fileIdx/(float)fileTotal:-1.0f);
  }
  g_pack.untouched+=(unsigned)(entries.size()-replaced.size()); //364 raw-copy entries
  if(replaced.empty())return 0;
  std::string tmp=path+".tmp363";
  FILE*out=fopen(tmp.c_str(),"wb");
  if(!out)return -1;
  bool ok=true;
  std::vector<ZipEntry> outEntries=entries;
  for(size_t idx=0;idx<entries.size()&&ok;idx++){
    ZipEntry&e=outEntries[idx];
    e.localOff=(uint32_t)ftell(out);
    e.flags&=~(uint16_t)0x08; // no data descriptor in our copy
    auto it=replaced.find(idx);
    std::vector<uint8_t> comp;
    if(it!=replaced.end()){
      const std::vector<uint8_t>&plain=it->second;
      e.crc=crc32(crc32(0,nullptr,0),plain.data(),(uInt)plain.size());
      e.uncompSize=(uint32_t)plain.size();
      if(deflateRaw(plain.data(),plain.size(),comp)&&comp.size()<plain.size()){
        e.method=8; e.compSize=(uint32_t)comp.size();
      }else{ e.method=0; e.compSize=e.uncompSize; comp=plain; }
    }
    uint8_t hdr[30]; memset(hdr,0,sizeof(hdr));
    wr32(hdr,0x04034b50); wr16(hdr+4,e.verNeed?e.verNeed:20);
    wr16(hdr+6,e.flags); wr16(hdr+8,e.method);
    wr16(hdr+10,e.time); wr16(hdr+12,e.date);
    wr32(hdr+14,e.crc); wr32(hdr+18,e.compSize); wr32(hdr+22,e.uncompSize);
    wr16(hdr+26,(uint16_t)e.name.size()); wr16(hdr+28,0);
    ok=fwrite(hdr,1,30,out)==30&&fwrite(e.name.data(),1,e.name.size(),out)==e.name.size();
    if(!ok)break;
    if(it!=replaced.end()){
      ok=comp.empty()||fwrite(comp.data(),1,comp.size(),out)==comp.size();
    }else{
      ok=e.compSize==0||fwrite(&d[entries[idx].dataOff],1,e.compSize,out)==e.compSize;
    }
  }
  uint32_t cdOff=(uint32_t)ftell(out);
  for(size_t idx=0;idx<outEntries.size()&&ok;idx++){
    ZipEntry&e=outEntries[idx];
    uint8_t hdr[46]; memset(hdr,0,sizeof(hdr));
    wr32(hdr,0x02014b50); wr16(hdr+4,e.verMade); wr16(hdr+6,e.verNeed?e.verNeed:20);
    wr16(hdr+8,e.flags); wr16(hdr+10,e.method);
    wr16(hdr+12,e.time); wr16(hdr+14,e.date);
    wr32(hdr+16,e.crc); wr32(hdr+20,e.compSize); wr32(hdr+24,e.uncompSize);
    wr16(hdr+28,(uint16_t)e.name.size()); wr16(hdr+30,0);
    wr16(hdr+32,(uint16_t)e.comment.size()); wr16(hdr+34,0);
    wr16(hdr+36,e.intAttr); wr32(hdr+38,e.extAttr); wr32(hdr+42,e.localOff);
    ok=fwrite(hdr,1,46,out)==46&&fwrite(e.name.data(),1,e.name.size(),out)==e.name.size()
       &&(e.comment.empty()||fwrite(e.comment.data(),1,e.comment.size(),out)==e.comment.size());
  }
  uint32_t cdSize=(uint32_t)ftell(out)-cdOff;
  uint8_t eocd[22]; memset(eocd,0,sizeof(eocd));
  wr32(eocd,0x06054b50); wr16(eocd+8,(uint16_t)outEntries.size());
  wr16(eocd+10,(uint16_t)outEntries.size()); wr32(eocd+12,cdSize); wr32(eocd+16,cdOff);
  if(ok)ok=fwrite(eocd,1,22,out)==22;
  if(ok&&fflush(out)!=0)ok=false;
  if(ok)fsync(fileno(out));
  if(fclose(out)!=0)ok=false;
  // Validate tmp parses and every replaced entry now reads ASTC.
  if(ok){
    std::vector<uint8_t> nd; std::vector<ZipEntry> ne;
    ok=readAll(tmp,nd)&&parseZip(nd,ne)&&ne.size()==entries.size();
    if(ok)for(auto&kv:replaced){
      std::vector<uint8_t> plain;
      if(!entryData(nd,ne[kv.first],plain)||plain.size()<48||plain[4]!=0x1E){ok=false;break;}
    }
  }
  if(!ok){unlink(tmp.c_str());return -1;}
  if(rename(tmp.c_str(),path.c_str())!=0){unlink(tmp.c_str());return -1;}
  sync();
  (void)bcHere;
  return 1;
}
// ---- .kbz embedded loadDef rewrite ----
// KBZ1: magic,ver,nblk,sizes[nblk],relocCount,assetCount, blocks
// (block1 zero-fill not stored), metadata relocs10B assets9B
// [v2 script strings+slots5B][v3 fx slots5B]. KBZZ = zstd of KBZ1;
// rewritten as plain KBZ1 (valid, decoder-only zstd in app).
// GfxImage asset type8: mapType@8 width@24 height@26, loadDef via
// reloc at asset offset+0. LoadDef: levelCount0 flags1 format@4
// resourceSize@8 data@12. DXT3/5->ASTC same bytes; DXT1 doubles:
// insert delta at end of loadDef data, shift block tail, fix every
// metadata offset >= insertion point in that block.
int rewriteKbz(const std::string&path){
  std::vector<uint8_t> raw;
  if(!readAll(path,raw)){g_pack.unscanned++;IOS_DiagNote("pack364 unscanned file=%s reason=readFail build=364",baseName(path).c_str());return -1;}
  std::vector<uint8_t> d;
  if(raw.size()>=12&&memcmp(raw.data(),"KBZZ",4)==0){
    uint64_t unc=0; for(int i=0;i<8;i++)unc|=uint64_t(raw[4+i])<<(8*i);
    if(unc<20||unc>(uint64_t)1<<31)return -1;
    d.resize((size_t)unc);
    size_t got=ZSTD_decompress(d.data(),d.size(),raw.data()+12,raw.size()-12);
    if(ZSTD_isError(got)||got!=d.size())return -1;
  }else d=raw;
  raw.clear(); raw.shrink_to_fit();
  if(d.size()<20||memcmp(d.data(),"KBZ1",4)!=0){g_pack.unscanned++;IOS_DiagNote("pack364 unscanned file=%s reason=kbzMagicFail build=364",baseName(path).c_str());return -1;}
  g_pack.filesScanned++; {long long fsz=0;statFile(path,&fsz,nullptr);g_pack.bytesScanned+=(unsigned long long)(fsz>0?fsz:0);} g_pack.bytesVerified+=d.size();
  uint32_t ver=rd32(&d[4]),nblk=rd32(&d[8]);
  if(ver<1||ver>3||nblk<1||nblk>16)return -1;
  size_t hdrSize=20+4*(size_t)nblk;
  if(d.size()<hdrSize)return -1;
  std::vector<uint32_t> sizes(nblk);
  for(uint32_t i=0;i<nblk;i++)sizes[i]=rd32(&d[12+4*i]);
  uint32_t relocCount=rd32(&d[12+4*nblk]),assetCount=rd32(&d[16+4*nblk]);
  std::vector<size_t> blockOff(nblk,SIZE_MAX);
  size_t off=hdrSize;
  for(uint32_t i=0;i<nblk;i++){
    if(i==1)continue;
    blockOff[i]=off; off+=sizes[i];
    if(off>d.size())return -1;
  }
  size_t metaOff=off;
  if(metaOff+(size_t)relocCount*10+(size_t)assetCount*9>d.size())return -1;
  auto meta=[&]()->uint8_t*{return d.data()+metaOff;};
  // Validate relocs/assets bounds (mirrors db_kbz_storage validate).
  for(uint32_t i=0;i<relocCount;i++){
    const uint8_t*e=meta()+i*10;
    uint8_t sb=e[0],tb=e[5]; uint32_t so=rd32(e+1),to=rd32(e+6);
    if(sb>=nblk||tb>=nblk||so+8>sizes[sb]||to>sizes[tb])return -1;
  }
  std::unordered_map<uint64_t,std::pair<uint8_t,uint32_t>> relocBySrc;
  for(uint32_t i=0;i<relocCount;i++){
    const uint8_t*e=meta()+i*10;
    relocBySrc[(uint64_t(e[0])<<32)|rd32(e+1)]={e[5],rd32(e+6)};
  }
  struct Emb{uint8_t blk;uint32_t off;unsigned w,h,levels,faces;int bcFmt;
             size_t bcBytes,astcBytes;};
  std::vector<Emb> jobs;
  std::unordered_set<uint64_t> seenDef;
  for(uint32_t i=0;i<assetCount;i++){
    const uint8_t*e=meta()+relocCount*10+i*9;
    uint32_t type=rd32(e); uint8_t ab=e[4]; uint32_t ao=rd32(e+5);
    if(ab>=nblk||ao>=sizes[ab])return -1;
    if(type!=8)continue;
    g_pack.embTotal++;
    auto it=relocBySrc.find((uint64_t(ab)<<32)|ao);
    if(it==relocBySrc.end())continue;
    uint8_t tb=it->second.first; uint32_t to=it->second.second;
    if(tb==1||blockOff[tb]==SIZE_MAX)continue;
    if(!seenDef.insert((uint64_t(tb)<<32)|to).second){g_pack.embChecked++;continue;}
    g_pack.embChecked++;
    if(to+12>sizes[tb])return -1;
    const uint8_t*img=d.data()+blockOff[ab]+ao;
    if(ao+28>sizes[ab])continue;
    uint8_t mapType=img[8];
    unsigned w=rd16(img+24),h=rd16(img+26);
    const uint8_t*def=d.data()+blockOff[tb]+to;
    unsigned levels=def[0];
    uint32_t fmt=rd32(def+4); int32_t resSize=(int32_t)rd32(def+8);
    if(fmt==0x43545341u){g_pack.embAstc++;continue;}
    int bcFmt=fmt==0x31545844u?0:fmt==0x33545844u?1:fmt==0x35545844u?2:-1;
    if(bcFmt<0||resSize<=0)continue;
    g_pack.embBc++;
    if(mapType==4||!w||!h||!levels){g_pack.embBad++;continue;}
    unsigned faces=mapType==5?6:1;
    size_t expectBc=0,astcTotal=0;
    for(unsigned f=0;f<faces;f++)for(unsigned m=0;m<levels;m++){
      unsigned mw=w>>m;if(mw<1)mw=1; unsigned mh=h>>m;if(mh<1)mh=1;
      expectBc+=bcSize(mw,mh,bcFmt); astcTotal+=astcSize(mw,mh);
    }
    if(expectBc!=(size_t)resSize||to+12+expectBc>sizes[tb]){g_pack.embBad++;continue;}
    jobs.push_back(Emb{tb,to,w,h,levels,faces,bcFmt,expectBc,astcTotal});
  }
  g_pack.untouched+=assetCount-(unsigned)jobs.size(); //364 non-transcoded assets/blocks
  if(jobs.empty())return 0;
  // Encode all (parallel), then apply descending by (block,offset)
  // so insertions never move a not-yet-applied job.
  std::vector<std::vector<uint8_t>> encoded(jobs.size());
  std::atomic<size_t> next{0}; std::atomic<int> encOk{1};
  auto worker=[&](){ for(size_t k;(k=next.fetch_add(1))<jobs.size();){
    const Emb&j=jobs[k];
    const uint8_t*sp=d.data()+blockOff[j.blk]+j.off+12;
    encoded[k].resize(j.astcBytes);
    uint8_t*dp=encoded[k].data();
    for(unsigned f=0;f<j.faces;f++)for(unsigned m=0;m<j.levels;m++){
      unsigned mw=j.w>>m;if(mw<1)mw=1; unsigned mh=j.h>>m;if(mh<1)mh=1;
      if(encodeBc(sp,mw,mh,j.bcFmt,dp)!=astcSize(mw,mh))encOk=0;
      sp+=bcSize(mw,mh,j.bcFmt); dp+=astcSize(mw,mh);
    }
  }};
  unsigned nthreads=std::min<unsigned>(4,(unsigned)jobs.size());
  std::vector<std::thread> th;
  for(unsigned t=1;t<nthreads;t++)th.emplace_back(worker);
  worker(); for(auto&t:th)t.join();
  if(!encOk)return -1;
  std::vector<size_t> order(jobs.size());
  for(size_t i=0;i<order.size();i++)order[i]=i;
  std::sort(order.begin(),order.end(),[&](size_t a,size_t b){
    if(jobs[a].blk!=jobs[b].blk)return jobs[a].blk>jobs[b].blk;
    return jobs[a].off>jobs[b].off;});
  // Metadata tail sections (strings/fx) located after assets; their
  // slot offsets must shift too. Parse positions once (metadata
  // itself never moves relative to metaOff except metaOff shifts
  // when a block before it grows; recompute pointers each insert).
  auto shiftMetadata=[&](uint8_t blk,uint32_t insertPos,uint32_t delta){
    uint8_t*m=d.data()+metaOff;
    for(uint32_t i=0;i<relocCount;i++){
      uint8_t*e=m+i*10;
      if(e[0]==blk&&rd32(e+1)>=insertPos)wr32(e+1,rd32(e+1)+delta);
      if(e[5]==blk&&rd32(e+6)>=insertPos)wr32(e+6,rd32(e+6)+delta);
    }
    uint8_t*assets=m+relocCount*10;
    for(uint32_t i=0;i<assetCount;i++){
      uint8_t*e=assets+i*9;
      if(e[4]==blk&&rd32(e+5)>=insertPos)wr32(e+5,rd32(e+5)+delta);
    }
    uint8_t*p=assets+assetCount*9;
    uint8_t*end=d.data()+d.size();
    if(ver>=2){
      if(p+4>end)return;
      uint32_t strings=rd32(p); p+=4;
      for(uint32_t i=0;i<strings;i++){
        if(p+2>end)return; uint16_t len=rd16(p); p+=2+len; if(p>end)return;
      }
      if(p+4>end)return;
      uint32_t slots=rd32(p); p+=4;
      for(uint32_t i=0;i<slots;i++){
        if(p+5>end)return;
        if(p[0]==blk&&rd32(p+1)>=insertPos)wr32(p+1,rd32(p+1)+delta);
        p+=5;
      }
    }
    if(ver>=3){
      if(p+4>end)return;
      uint32_t slots=rd32(p); p+=4;
      for(uint32_t i=0;i<slots;i++){
        if(p+5>end)return;
        if(p[0]==blk&&rd32(p+1)>=insertPos)wr32(p+1,rd32(p+1)+delta);
        p+=5;
      }
    }
  };
  for(size_t oi:order){
    const Emb&j=jobs[oi];
    size_t defPos=blockOff[j.blk]+j.off;
    if(j.astcBytes==j.bcBytes){
      memcpy(d.data()+defPos+12,encoded[oi].data(),j.astcBytes);
    }else{
      // DXT1: astcBytes = 2*bcBytes (per mip block count same).
      uint32_t delta=(uint32_t)(j.astcBytes-j.bcBytes);
      uint32_t insertPos=j.off+12+(uint32_t)j.bcBytes;
      size_t insertAt=blockOff[j.blk]+insertPos;
      d.insert(d.begin()+insertAt,delta,0);
      // Blocks after this one and metadata move by delta in file.
      for(uint32_t b=0;b<nblk;b++)
        if(blockOff[b]!=SIZE_MAX&&blockOff[b]>blockOff[j.blk])blockOff[b]+=delta;
      metaOff+=delta;
      sizes[j.blk]+=delta;
      wr32(&d[12+4*j.blk],sizes[j.blk]);
      shiftMetadata(j.blk,insertPos,delta);
      defPos=blockOff[j.blk]+j.off;
      memcpy(d.data()+defPos+12,encoded[oi].data(),j.astcBytes);
    }
    wr32(d.data()+defPos+4,0x43545341u);
    wr32(d.data()+defPos+8,(uint32_t)j.astcBytes);
    g_pack.embTranscoded++;
    g_pack.bcMB+=j.bcBytes>>20; g_pack.astcMB+=j.astcBytes>>20;
  }
  std::string tmp=path+".tmp363";
  FILE*out=fopen(tmp.c_str(),"wb");
  if(!out)return -1;
  bool ok=fwrite(d.data(),1,d.size(),out)==d.size();
  if(ok&&fflush(out)!=0)ok=false;
  if(ok)fsync(fileno(out));
  if(fclose(out)!=0)ok=false;
  if(!ok){unlink(tmp.c_str());return -1;}
  if(rename(tmp.c_str(),path.c_str())!=0){unlink(tmp.c_str());return -1;}
  sync();
  return 1;
}
int rewriteLooseIwi(const std::string&path){
  std::vector<uint8_t> d;
  if(!readAll(path,d)){g_pack.unscanned++;IOS_DiagNote("pack364 unscanned file=%s reason=readFail build=364",baseName(path).c_str());return -1;}
  g_pack.filesScanned++; g_pack.bytesScanned+=d.size(); g_pack.bytesVerified+=d.size();
  g_pack.entriesTotal++; g_pack.entriesChecked++;
  std::vector<uint8_t> out;
  int rc=transcodeIwi(d.data(),d.size(),out);
  if(rc==0){
    if(d.size()>=48&&memcmp(d.data(),"IWi",3)==0&&d[4]==0x1E)g_pack.iwiAstc++;
    else g_pack.iwiOther++;
    g_pack.untouched++; //364 loose ASTC/other kept byte-identical, no write
    return 0;
  }
  if(rc<0){g_pack.iwiBad++;return -1;}
  std::string tmp=path+".tmp363";
  FILE*f=fopen(tmp.c_str(),"wb");
  if(!f)return -1;
  bool ok=fwrite(out.data(),1,out.size(),f)==out.size();
  if(ok&&fflush(f)!=0)ok=false;
  if(ok)fsync(fileno(f));
  if(fclose(f)!=0)ok=false;
  if(!ok||rename(tmp.c_str(),path.c_str())!=0){unlink(tmp.c_str());return -1;}
  sync();
  g_pack.iwiBc++; g_pack.iwiTranscoded++;
  return 1;
}
//364 pack junk sweep: ONLY own stale *.tmp363 (kill/jetsam during
// building) in main/kbz/images, start+end. Never saves/players/other.
void sweepTmp363(const std::string&dir){
  if(dir.empty())return;
  for(auto&f:listSuffix(dir,".tmp363")){
    long long sz=0; statFile(f,&sz,nullptr);
    if(unlink(f.c_str())==0){g_pack.junkDeleted++;g_pack.junkKB+=(unsigned long long)(sz>0?sz:0)/1024;}
  }
}
//364 runtime-era astc359 cache dir delete, ONLY after pack rc pass.
// Exact name astc359 under gameDir, plus Documents/BO1/astc359 when
// gameDir is nested BO1/BO1. No symlink follow, depth-capped.
bool deleteAstc359Dir(const std::string&path,int depth){
  struct stat st; if(lstat(path.c_str(),&st)!=0)return false;
  if(!S_ISDIR(st.st_mode)||depth>8)return false;
  DIR*d=opendir(path.c_str()); if(!d)return false;
  bool ok=true;
  while(dirent*e=readdir(d)){
    std::string n=e->d_name; if(n=="."||n=="..")continue;
    std::string c=path+"/"+n; struct stat cs;
    if(lstat(c.c_str(),&cs)!=0){ok=false;continue;}
    if(S_ISDIR(cs.st_mode)){ if(!deleteAstc359Dir(c,depth+1))ok=false; }
    else if(unlink(c.c_str())==0){g_pack.junkDeleted++;g_pack.junkKB+=(unsigned long long)(cs.st_size>0?cs.st_size:0)/1024;}
    else ok=false;
  }
  closedir(d);
  if(rmdir(path.c_str())==0)g_pack.junkDeleted++; else ok=false;
  return ok;
}
void deleteRuntimeAstc359(const std::string&gameDir){
  deleteAstc359Dir(gameDir+"/astc359",0);
  std::string parent=gameDir;
  size_t s=parent.find_last_of('/');
  if(s!=std::string::npos){
    std::string base=parent.substr(s+1); parent=parent.substr(0,s);
    size_t s2=parent.find_last_of('/');
    std::string pbase=s2==std::string::npos?parent:parent.substr(s2+1);
    if(base=="BO1"&&pbase=="BO1")deleteAstc359Dir(parent+"/astc359",0);
  }
}
// Marker: one line per finished file "relpath size mtime". A file
// listed with current size+mtime is skipped without reading it, so
// later launches are instant and an interrupted first build resumes
// at the next file. Marker loss only costs a rescan (ASTC files are
// recognised and not rewritten).
std::unordered_set<std::string> loadMarker(const std::string&gameDir){
  std::unordered_set<std::string> s;
  FILE*f=fopen((gameDir+"/astc363.txt").c_str(),"r");
  if(!f)return s;
  char line[1024];
  while(fgets(line,sizeof(line),f)){
    size_t n=strlen(line);
    while(n&&(line[n-1]=='\n'||line[n-1]=='\r'))line[--n]=0;
    if(n)s.insert(line);
  }
  fclose(f); return s;
}
void appendMarker(const std::string&gameDir,const std::string&key){
  FILE*f=fopen((gameDir+"/astc363.txt").c_str(),"a");
  if(!f)return;
  fprintf(f,"%s\n",key.c_str()); fflush(f); fsync(fileno(f)); fclose(f);
}
std::string markerKey(const std::string&gameDir,const std::string&path){
  long long sz=0,mt=0; statFile(path,&sz,&mt);
  std::string rel=path.size()>gameDir.size()?path.substr(gameDir.size()+1):path;
  char buf[1024]; snprintf(buf,sizeof(buf),"%s %lld %lld",rel.c_str(),sz,mt);
  return buf;
}
} // namespace
extern "C" int IOS_Astc363IfNeeded(void){
  const char*gd=IOS_GetGameDir();
  std::string gameDir=gd?gd:"";
  if(gameDir.empty())return 0;
  long long t0=nowMs();
  g_pack=Pack363{}; g_pack.ran=1;
  std::string mainDir=findChild(gameDir,"main");
  std::string kbzDir=findChild(gameDir,"kbz");
  std::vector<std::string> iwds=mainDir.empty()?std::vector<std::string>():listSuffix(mainDir,".iwd");
  std::vector<std::string> kbzs=kbzDir.empty()?std::vector<std::string>():listSuffix(kbzDir,".kbz");
  std::vector<std::string> loose;
  if(!mainDir.empty()){
    std::string imgDir=findChild(mainDir,"images");
    if(!imgDir.empty())loose=listSuffix(imgDir,".iwi");
  }
  g_pack.filesTotal=(unsigned)(iwds.size()+kbzs.size()+loose.size());
  for(auto&f:iwds){long long s=0;statFile(f,&s,nullptr);g_pack.bytesTotal+=(unsigned long long)(s>0?s:0);}
  for(auto&f:kbzs){long long s=0;statFile(f,&s,nullptr);g_pack.bytesTotal+=(unsigned long long)(s>0?s:0);}
  for(auto&f:loose){long long s=0;statFile(f,&s,nullptr);g_pack.bytesTotal+=(unsigned long long)(s>0?s:0);}
  g_pack.iwdFiles=(unsigned)iwds.size();
  g_pack.kbzFiles=(unsigned)kbzs.size();
  g_pack.looseFiles=(unsigned)loose.size();
  sweepTmp363(mainDir); sweepTmp363(kbzDir); //364 stale own tmp, start
  if(!mainDir.empty()){std::string id=findChild(mainDir,"images"); sweepTmp363(id);}
  std::unordered_set<std::string> marker=loadMarker(gameDir);
  unsigned total=(unsigned)(iwds.size()+kbzs.size()+loose.size());
  unsigned doneFiles=0;
  IOS_DiagNote("pack363: scan iwd=%u kbz=%u looseIwi=%u marker=%u gameDir=%s build=363",
    g_pack.iwdFiles,g_pack.kbzFiles,g_pack.looseFiles,(unsigned)marker.size(),gameDir.c_str());
  auto progress=[&](const std::string&path){
    char text[640];
    snprintf(text,sizeof(text),
      "It may look stuck but it is not\n"
      "Building ASTC textures in your game files — first time only\n"
      "Old way restored: textures stored compressed, no lag building in game\n"
      "File %u/%u: %s\nTextures converted so far: %u\n"
      "%lld seconds elapsed — keep the app open, it resumes if interrupted",
      doneFiles+1,total,baseName(path).c_str(),
      g_pack.iwiTranscoded+g_pack.embTranscoded,(nowMs()-t0)/1000);
    IOS_ShaderProgress(text,total?(float)doneFiles/(float)total:-1.0f);
  };
  for(auto&path:iwds){
    std::string key=markerKey(gameDir,path);
    if(marker.count(key)){g_pack.iwdSkipMarker++;g_pack.markerTrustedFiles++;{long long s=0;statFile(path,&s,nullptr);g_pack.markerTrustedBytes+=(unsigned long long)(s>0?s:0);IOS_DiagNote("pack364 markerTrusted file=%s bytes=%lld notReadThisLaunch=1 build=364",baseName(path).c_str(),s);}doneFiles++;continue;}
    progress(path);
    int rc=rewriteIwd(path,doneFiles,total,t0,"ASTC iwd");
    if(rc==1)g_pack.iwdRewritten++; else if(rc<0)g_pack.iwdFail++;
    if(rc>=0){appendMarker(gameDir,markerKey(gameDir,path));g_pack.iwdDone++;}
    doneFiles++;
    IOS_DiagNote("pack363: iwd=%s rc=%d iwiBc=%u iwiAstc=%u iwiBad=%u transcoded=%u elapsedSec=%lld build=363",
      baseName(path).c_str(),rc,g_pack.iwiBc,g_pack.iwiAstc,g_pack.iwiBad,
      g_pack.iwiTranscoded,(nowMs()-t0)/1000);
  }
  for(auto&path:kbzs){
    std::string key=markerKey(gameDir,path);
    if(marker.count(key)){g_pack.kbzSkipMarker++;g_pack.markerTrustedFiles++;{long long s=0;statFile(path,&s,nullptr);g_pack.markerTrustedBytes+=(unsigned long long)(s>0?s:0);IOS_DiagNote("pack364 markerTrusted file=%s bytes=%lld notReadThisLaunch=1 build=364",baseName(path).c_str(),s);}doneFiles++;continue;}
    progress(path);
    int rc=rewriteKbz(path);
    if(rc==1)g_pack.kbzRewritten++; else if(rc<0)g_pack.kbzFail++;
    if(rc>=0){appendMarker(gameDir,markerKey(gameDir,path));g_pack.kbzDone++;}
    doneFiles++;
    IOS_DiagNote("pack363: kbz=%s rc=%d embBc=%u embAstc=%u embBad=%u embTranscoded=%u elapsedSec=%lld build=363",
      baseName(path).c_str(),rc,g_pack.embBc,g_pack.embAstc,g_pack.embBad,
      g_pack.embTranscoded,(nowMs()-t0)/1000);
  }
  for(auto&path:loose){
    std::string key=markerKey(gameDir,path);
    if(marker.count(key)){g_pack.markerTrustedFiles++;{long long s=0;statFile(path,&s,nullptr);g_pack.markerTrustedBytes+=(unsigned long long)(s>0?s:0);IOS_DiagNote("pack364 markerTrusted file=%s bytes=%lld notReadThisLaunch=1 build=364",baseName(path).c_str(),s);}doneFiles++;continue;}
    int rc=rewriteLooseIwi(path);
    if(rc==1)g_pack.looseRewritten++; else if(rc<0)g_pack.looseFail++;
    if(rc>=0)appendMarker(gameDir,markerKey(gameDir,path));
    doneFiles++;
  }
  sweepTmp363(mainDir); sweepTmp363(kbzDir); //364 stale own tmp, end
  if(!mainDir.empty()){std::string id=findChild(mainDir,"images"); sweepTmp363(id);}
  if(!g_pack.iwdFail&&!g_pack.kbzFail&&!g_pack.looseFail)
    deleteRuntimeAstc359(gameDir); //364 only after verified pack pass
  IOS_ShaderProgress(nullptr,-1.0f);
  g_pack.elapsedSec=(unsigned long long)((nowMs()-t0)/1000);
  IOS_DiagNote("log363 pack: iwdFiles=%u iwdDone=%u iwdSkipMarker=%u iwdRewritten=%u iwdFail=%u kbzFiles=%u kbzDone=%u kbzSkipMarker=%u kbzRewritten=%u kbzFail=%u loose=%u looseRewritten=%u looseFail=%u iwiBc=%u iwiAstc=%u iwiOther=%u iwiBad=%u iwiTranscoded=%u embBc=%u embAstc=%u embBad=%u embTranscoded=%u bcMB=%llu astcMB=%llu encMpx=%llu encFail=%llu elapsedSec=%llu build=363",
    g_pack.iwdFiles,g_pack.iwdDone,g_pack.iwdSkipMarker,g_pack.iwdRewritten,g_pack.iwdFail,
    g_pack.kbzFiles,g_pack.kbzDone,g_pack.kbzSkipMarker,g_pack.kbzRewritten,g_pack.kbzFail,
    g_pack.looseFiles,g_pack.looseRewritten,g_pack.looseFail,
    g_pack.iwiBc,g_pack.iwiAstc,g_pack.iwiOther,g_pack.iwiBad,g_pack.iwiTranscoded,
    g_pack.embBc,g_pack.embAstc,g_pack.embBad,g_pack.embTranscoded,
    g_pack.bcMB,g_pack.astcMB,(unsigned long long)(g_encPx.load()/1000000),
    (unsigned long long)g_encFail.load(),g_pack.elapsedSec);
  IOS_DiagNote("log364 packVerify: filesTotal=%u filesScanned=%u bytesTotal=%llu bytesScanned=%llu bytesVerifiedThisLaunch=%llu markerTrustedFiles=%u markerTrustedBytes=%llu entriesTotal=%u entriesChecked=%u embTotal=%u embChecked=%u unscanned=%u everyByteThisLaunch=%d build=364",
    g_pack.filesTotal,g_pack.filesScanned,g_pack.bytesTotal,g_pack.bytesScanned,g_pack.bytesVerified,
    g_pack.markerTrustedFiles,g_pack.markerTrustedBytes,g_pack.entriesTotal,g_pack.entriesChecked,
    g_pack.embTotal,g_pack.embChecked,g_pack.unscanned,
    (g_pack.filesScanned==g_pack.filesTotal&&g_pack.unscanned==0&&g_pack.markerTrustedFiles==0)?1:0);
  IOS_DiagNote("log364 packJunk: junkDeleted=%u junkKB=%llu skipMarker=%u skipValidAstc=%u untouched=%u markerTrust=sizeMtimeOnlySameSizeMtimeSwapWouldSkip=1 savesPlayersUntouched=1 build=364",
    g_pack.junkDeleted,g_pack.junkKB,g_pack.iwdSkipMarker+g_pack.kbzSkipMarker,
    g_pack.iwiAstc+g_pack.embAstc,g_pack.untouched);
  IOS_Verdict(381,"pack363",(g_pack.iwdFail||g_pack.kbzFail)?"ARMED":"PASS",
    "oldWayAstcInData=1 iwdRewritten=%u kbzRewritten=%u iwiTranscoded=%u embTranscoded=%u iwiAstcAlready=%u iwiBad=%u iwdFail=%u kbzFail=%u markerResumable=1 atomicTmpRename=1 originalKeptOnFail=1 savesPlayersUntouched=1 junkDeleted=%u junkKB=%llu skipValidAstc=%u untouched=%u runtimeUploadTranscodeUndone=1 elapsedSec=%llu build=364",
    g_pack.iwdRewritten,g_pack.kbzRewritten,g_pack.iwiTranscoded,g_pack.embTranscoded,
    g_pack.iwiAstc,g_pack.iwiBad,g_pack.iwdFail,g_pack.kbzFail,
    g_pack.junkDeleted,g_pack.junkKB,g_pack.iwiAstc+g_pack.embAstc,g_pack.untouched,g_pack.elapsedSec);
  return (g_pack.iwdFail||g_pack.kbzFail)?0:1;
}
//363 upload census note: kind 0 BC->RGBA, 1 ASTC direct, 2 other.
extern "C" void ios_pack363_note(int kind,unsigned w,unsigned h,unsigned levels,unsigned faces){
  if(kind<0||kind>2||!w||!h)return;
  unsigned long long total=0;
  for(unsigned l=0;l<levels;l++){
    unsigned mw=w>>l;if(mw<1)mw=1; unsigned mh=h>>l;if(mh<1)mh=1;
    total+=(unsigned long long)(kind==1?astcSize(mw,mh):(size_t)mw*mh*4)*(faces?faces:1);
  }
  g_upN[kind]++; g_upB[kind]+=total;
  if(kind==0){ if((unsigned long long)w*h<65536ULL)g_upBcSmall++; else g_upBcBig++; }
}
//o:0iwdFiles1iwdRewritten2iwdFail3kbzFiles4kbzRewritten5kbzFail
//6iwiBc7iwiAstc8iwiBad9iwiTranscoded10embBc11embAstc12embTranscoded
//13upBcN14upAstcN15upOtherN16upBcSmall17upBcBig18iwdSkip19kbzSkip
//20looseRewritten21ran
//m:0bcMB1astcMB2elapsedSec3upBcMB4upAstcMB5upOtherMB6encMpx7encFail
extern "C" void Pack363Counts(unsigned*o,unsigned long long*m){
  o[0]=g_pack.iwdFiles;o[1]=g_pack.iwdRewritten;o[2]=g_pack.iwdFail;
  o[3]=g_pack.kbzFiles;o[4]=g_pack.kbzRewritten;o[5]=g_pack.kbzFail;
  o[6]=g_pack.iwiBc;o[7]=g_pack.iwiAstc;o[8]=g_pack.iwiBad;o[9]=g_pack.iwiTranscoded;
  o[10]=g_pack.embBc;o[11]=g_pack.embAstc;o[12]=g_pack.embTranscoded;
  o[13]=g_upN[0].load();o[14]=g_upN[1].load();o[15]=g_upN[2].load();
  o[16]=g_upBcSmall.load();o[17]=g_upBcBig.load();
  o[18]=g_pack.iwdSkipMarker;o[19]=g_pack.kbzSkipMarker;
  o[20]=g_pack.looseRewritten;o[21]=(unsigned)g_pack.ran;
  o[22]=g_pack.junkDeleted;o[23]=g_pack.iwiAstc+g_pack.embAstc;o[24]=g_pack.untouched; //364
  o[25]=g_pack.filesTotal;o[26]=g_pack.filesScanned;o[27]=g_pack.entriesTotal;o[28]=g_pack.entriesChecked;
  o[29]=g_pack.embTotal;o[30]=g_pack.embChecked;o[31]=g_pack.unscanned;o[32]=g_pack.markerTrustedFiles;
  m[0]=g_pack.bcMB;m[1]=g_pack.astcMB;m[2]=g_pack.elapsedSec;
  m[3]=g_upB[0].load()>>20;m[4]=g_upB[1].load()>>20;m[5]=g_upB[2].load()>>20;
  m[6]=g_encPx.load()/1000000;m[7]=g_encFail.load();m[8]=g_pack.junkKB/1024; //364 junkMB
  m[9]=g_pack.bytesTotal>>20;m[10]=g_pack.bytesScanned>>20;m[11]=g_pack.bytesVerified>>20;m[12]=g_pack.markerTrustedBytes>>20;
}
// Convert-time encoder for tools/ffconv/convert.cpp (ff->kbz embeds
// ASTC loadDefs, old way). NOT used at upload.
extern "C" {
int bc_to_astc_init(void){return ensureCtx()?0:-1;}
void bc_to_astc_shutdown(void){}
size_t bc_to_astc(const unsigned char*src,unsigned w,unsigned h,int format,unsigned char*dst){
  return encodeBc(src,w,h,format,dst);
}
}
