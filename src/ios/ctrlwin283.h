// ctrlwin283.h - build 283 log-system tools, LOGGING ONLY.
// ctrl283: game-controller census per 10s (count, extended/micro,
// attached, player-index set, vendor/category hash flips, battery
// level/state when present). Existing gamepad log fires once per
// signature change only, so connect/disconnect flapping, a pad
// dropping mid-window, or low controller battery behind input
// problems was invisible. Reads only on the diag (main) tick; no
// discovery is started and no handler is touched.
// win283: window/scene census per 10s (window count, key window,
// bounds, safe-area insets, size classes, interface style,
// orientation, scale, hash flips). disp276 covers the screen only,
// so black/rotated/cut-off windows matched to a missing key
// window, safe-area or trait flip were invisible. Reads only.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_CTRLWIN283_H
#define BAZOMBA_CTRLWIN283_H
#include <cstdint>
struct Ctrl283Window{uint64_t samples=0;
 int countLast=0,countMax=0,countMin=0,extLast=0,microLast=0;
 int attachedLast=0;
 uint64_t zeroSamples=0,presentSamples=0;
 uint64_t sigFlips=0;uint32_t sigHashLast=0;
 double batteryMin=-1,batteryLast=-1;
 uint64_t batteryLowSamples=0;};
static inline void Ctrl283Add(Ctrl283Window&w,int count,int ext,
 int micro,int attached,uint32_t sigHash,double battery){
 if(!w.samples){w.countMin=count;w.sigHashLast=sigHash;}
 ++w.samples;
 w.countLast=count;w.extLast=ext;w.microLast=micro;
 w.attachedLast=attached;
 if(count>w.countMax)w.countMax=count;
 if(count<w.countMin)w.countMin=count;
 if(count==0)++w.zeroSamples;else ++w.presentSamples;
 if(sigHash!=w.sigHashLast){++w.sigFlips;w.sigHashLast=sigHash;}
 if(battery>=0){w.batteryLast=battery;
  if(w.batteryMin<0||battery<w.batteryMin)w.batteryMin=battery;
  if(battery<0.15)++w.batteryLowSamples;}}
struct Ctrl283Summary{const char*shape="no-samples";};
static inline Ctrl283Summary Ctrl283Summarize(
 const Ctrl283Window&w){
 Ctrl283Summary s;if(!w.samples)return s;
 if(w.sigFlips>=3)s.shape="ctrl-flapping-window";
 else if(w.presentSamples>0&&w.zeroSamples>0)
  s.shape="ctrl-dropped-in-window";
 else if(w.batteryLowSamples>0)s.shape="ctrl-battery-low-window";
 else if(w.countMax>1)s.shape="ctrl-multiple-window";
 else if(w.countLast>0&&w.extLast==0&&w.microLast>0)
  s.shape="ctrl-micro-only-window";
 else if(w.countLast==0)s.shape="ctrl-none-window";
 else s.shape="ctrl-normal";
 return s;}
struct Win283Window{uint64_t samples=0;
 int windowsLast=0,windowsMax=0,keyLast=0;
 uint64_t noKeySamples=0,noWindowSamples=0;
 double widthLast=0,heightLast=0;
 double safeTopLast=0,safeBottomLast=0,safeLeftLast=0,
  safeRightLast=0;
 int hClassLast=0,vClassLast=0,styleLast=0,orientLast=0;
 double scaleLast=0;
 uint64_t traitFlips=0,orientFlips=0,boundsFlips=0;
 uint32_t traitHashLast=0;int orientHashLast=0;
 double widthHashLast=0,heightHashLast=0;};
static inline void Win283Add(Win283Window&w,int windows,int key,
 double width,double height,double sTop,double sBottom,
 double sLeft,double sRight,int hClass,int vClass,int style,
 int orient,double scale,uint32_t traitHash){
 if(!w.samples){w.traitHashLast=traitHash;
  w.orientHashLast=orient;w.widthHashLast=width;
  w.heightHashLast=height;}
 ++w.samples;
 w.windowsLast=windows;w.keyLast=key;
 if(windows>w.windowsMax)w.windowsMax=windows;
 if(windows==0)++w.noWindowSamples;
 else if(!key)++w.noKeySamples;
 w.widthLast=width;w.heightLast=height;
 w.safeTopLast=sTop;w.safeBottomLast=sBottom;
 w.safeLeftLast=sLeft;w.safeRightLast=sRight;
 w.hClassLast=hClass;w.vClassLast=vClass;w.styleLast=style;
 w.orientLast=orient;w.scaleLast=scale;
 if(traitHash!=w.traitHashLast){++w.traitFlips;
  w.traitHashLast=traitHash;}
 if(orient!=w.orientHashLast){++w.orientFlips;
  w.orientHashLast=orient;}
 if(width!=w.widthHashLast||height!=w.heightHashLast){
  ++w.boundsFlips;w.widthHashLast=width;w.heightHashLast=height;}}
struct Win283Summary{const char*shape="no-samples";};
static inline Win283Summary Win283Summarize(
 const Win283Window&w){
 Win283Summary s;if(!w.samples)return s;
 if(w.noWindowSamples>0)s.shape="win-no-window-window";
 else if(w.noKeySamples>0)s.shape="win-no-key-window";
 else if(w.orientFlips>0)s.shape="win-orientation-changed-window";
 else if(w.boundsFlips>0)s.shape="win-bounds-changed-window";
 else if(w.traitFlips>0)s.shape="win-trait-changed-window";
 else if(w.windowsMax>1)s.shape="win-multiple-window";
 else if(w.heightLast>w.widthLast&&w.widthLast>0)
  s.shape="win-portrait-window";
 else s.shape="win-normal";
 return s;}
#endif
