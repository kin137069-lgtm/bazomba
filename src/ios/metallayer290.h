// metallayer290.h - build 290 log-system tools, LOGGING ONLY.
// metal290: Metal device census per 10s (device presence, name and
// registry hash flips, low-power/headless/removable samples,
// recommended max working set, max buffer/threadgroup memory,
// highest supported Apple/Common GPU family, argument-buffer
// support tier, programmable sample positions, raster order
// groups; no names or IDs logged). Texture/pipeline crashes and
// the RAM cap were read without the GPU's own working-set limit
// and family: mem269 sees counted bytes, gpu275 frame time,
// neither says what this GPU allows. Reads only on the existing
// device, nothing created.
// layer290: CAMetalLayer census per 10s (layers found in the
// window layer tree, capped walk, pixel format, framebufferOnly,
// presentsWithTransaction, displaySync, maximumDrawableCount,
// drawable size, contents scale, hidden/opacity samples, config
// hash flips). Black-screen and present stalls were read without
// the drawable layer's own config: pres273 counts acquires,
// win283 windows, neither sees drawable pool size, sync mode or
// a hidden/zero-size layer. Reads only.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_METALLAYER290_H
#define BAZOMBA_METALLAYER290_H
#include <cstdint>
struct Metal290Window{uint64_t samples=0;
 uint64_t presentSamples=0,missingSamples=0;
 uint64_t nameFlips=0,registryFlips=0;
 uint32_t nameHashLast=0;uint64_t registryHashLast=0;
 uint64_t lowPowerSamples=0,headlessSamples=0,removableSamples=0;
 uint64_t workingSetMBLast=0,workingSetMBMin=0,workingSetMBMax=0;
 uint64_t maxBufferMBLast=0,maxThreadgroupKBLast=0;
 int appleFamilyLast=0,commonFamilyLast=0,argBuffersLast=0;
 uint64_t progSampleSamples=0,rasterOrderSamples=0;};
static inline void Metal290Add(Metal290Window&w,int present,
 uint32_t nameHash,uint64_t registryHash,int lowPower,int headless,
 int removable,uint64_t workingSetMB,uint64_t maxBufferMB,
 uint64_t maxThreadgroupKB,int appleFamily,int commonFamily,
 int argBuffers,int progSample,int rasterOrder){
 if(!w.samples){w.nameHashLast=nameHash;
  w.registryHashLast=registryHash;
  w.workingSetMBMin=workingSetMB;w.workingSetMBMax=workingSetMB;}
 ++w.samples;
 if(present)++w.presentSamples;else ++w.missingSamples;
 if(nameHash!=w.nameHashLast){++w.nameFlips;w.nameHashLast=nameHash;}
 if(registryHash!=w.registryHashLast){++w.registryFlips;
  w.registryHashLast=registryHash;}
 if(lowPower)++w.lowPowerSamples;
 if(headless)++w.headlessSamples;
 if(removable)++w.removableSamples;
 w.workingSetMBLast=workingSetMB;
 if(workingSetMB<w.workingSetMBMin)w.workingSetMBMin=workingSetMB;
 if(workingSetMB>w.workingSetMBMax)w.workingSetMBMax=workingSetMB;
 w.maxBufferMBLast=maxBufferMB;
 w.maxThreadgroupKBLast=maxThreadgroupKB;
 w.appleFamilyLast=appleFamily;w.commonFamilyLast=commonFamily;
 w.argBuffersLast=argBuffers;
 if(progSample)++w.progSampleSamples;
 if(rasterOrder)++w.rasterOrderSamples;}
struct Metal290Summary{const char*shape="no-samples";};
static inline Metal290Summary Metal290Summarize(
 const Metal290Window&w){
 Metal290Summary s;if(!w.samples)return s;
 if(w.missingSamples>0)s.shape="metal-device-missing-window";
 else if(w.nameFlips||w.registryFlips)
  s.shape="metal-device-changed-window";
 else if(w.workingSetMBMax>w.workingSetMBMin)
  s.shape="metal-working-set-moved-window";
 else if(w.lowPowerSamples>0)s.shape="metal-low-power-window";
 else if(w.appleFamilyLast>0&&w.appleFamilyLast<6)
  s.shape="metal-old-gpu-family-window";
 else s.shape="metal-normal";
 return s;}
struct Layer290Window{uint64_t samples=0;
 int layersLast=0,layersMax=0;
 uint64_t zeroSamples=0,multipleSamples=0,cappedSamples=0;
 int cappedLast=0;
 uint64_t configFlips=0;uint32_t configHashLast=0;
 int pixelFormatLast=0,maxDrawablesLast=0;
 int drawableWLast=0,drawableHLast=0;
 int scaleX100Last=0;
 uint64_t framebufferOnlySamples=0,presentsTxnSamples=0;
 uint64_t displaySyncSamples=0,hiddenSamples=0;
 uint64_t zeroSizeSamples=0,translucentSamples=0;};
static inline void Layer290Add(Layer290Window&w,int layers,
 int capped,uint32_t configHash,int pixelFormat,int maxDrawables,
 int drawableW,int drawableH,int scaleX100,int framebufferOnly,
 int presentsTxn,int displaySync,int hidden,int translucent){
 if(!w.samples)w.configHashLast=configHash;
 ++w.samples;
 w.layersLast=layers;if(layers>w.layersMax)w.layersMax=layers;
 if(layers==0)++w.zeroSamples;
 if(layers>1)++w.multipleSamples;
 w.cappedLast=capped;if(capped)++w.cappedSamples;
 if(configHash!=w.configHashLast){++w.configFlips;
  w.configHashLast=configHash;}
 w.pixelFormatLast=pixelFormat;w.maxDrawablesLast=maxDrawables;
 w.drawableWLast=drawableW;w.drawableHLast=drawableH;
 w.scaleX100Last=scaleX100;
 if(framebufferOnly)++w.framebufferOnlySamples;
 if(presentsTxn)++w.presentsTxnSamples;
 if(displaySync)++w.displaySyncSamples;
 if(hidden)++w.hiddenSamples;
 if(layers>0&&(drawableW<=0||drawableH<=0))++w.zeroSizeSamples;
 if(translucent)++w.translucentSamples;}
struct Layer290Summary{const char*shape="no-samples";};
static inline Layer290Summary Layer290Summarize(
 const Layer290Window&w){
 Layer290Summary s;if(!w.samples)return s;
 if(w.zeroSamples>0)s.shape="layer-none-found-window";
 else if(w.hiddenSamples>0)s.shape="layer-hidden-window";
 else if(w.zeroSizeSamples>0)s.shape="layer-zero-size-window";
 else if(w.configFlips>0)s.shape="layer-config-changed-window";
 else if(w.multipleSamples>0)s.shape="layer-multiple-window";
 else if(w.cappedSamples>0)s.shape="layer-capped-window";
 else s.shape="layer-normal";
 return s;}
#endif
