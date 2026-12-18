// dyldaccess284.h - build 284 log-system tools, LOGGING ONLY.
// dyld284: loaded-image census per 10s (total, system/app/other
// counts, name-set hash flips; no paths logged). Injected tweak
// dylibs from sideload containers and dlopen growth behind crashes
// or lag were invisible: fd279 counts FDs, port280 Mach ports,
// mzone281 malloc zones, none see what code is loaded. Reads only
// (_dyld_image_count/_dyld_get_image_name) on the diag tick.
// access284: accessibility census per 10s (flag bitmask + flips,
// VoiceOver/mono-audio/reduce-motion/assistive-touch samples,
// content-size-category hash flips). Mono audio, VoiceOver or
// AssistiveTouch input capture, bold/larger text clipping and
// reduce-motion/transparency visuals behind sound/input/UI reports
// were invisible. Reads only (UIAccessibility getters).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_DYLDACCESS284_H
#define BAZOMBA_DYLDACCESS284_H
#include <cstdint>
struct Dyld284Window{uint64_t samples=0;
 int imagesLast=0,imagesMax=0,imagesMin=0,imagesFirst=0;
 int systemLast=0,appLast=0,otherLast=0,otherMax=0;
 uint64_t hashFlips=0;uint32_t hashLast=0;};
static inline void Dyld284Add(Dyld284Window&w,int images,
 int system,int app,int other,uint32_t nameHash){
 if(!w.samples){w.imagesMin=images;w.imagesFirst=images;
  w.hashLast=nameHash;}
 ++w.samples;
 w.imagesLast=images;w.systemLast=system;w.appLast=app;
 w.otherLast=other;
 if(images>w.imagesMax)w.imagesMax=images;
 if(images<w.imagesMin)w.imagesMin=images;
 if(other>w.otherMax)w.otherMax=other;
 if(nameHash!=w.hashLast){++w.hashFlips;w.hashLast=nameHash;}}
struct Dyld284Summary{const char*shape="no-samples";int growth=0;};
static inline Dyld284Summary Dyld284Summarize(
 const Dyld284Window&w){
 Dyld284Summary s;if(!w.samples)return s;
 s.growth=w.imagesLast-w.imagesFirst;
 if(w.hashFlips>=3)s.shape="dyld-image-flapping-window";
 else if(s.growth>=5)s.shape="dyld-image-growth-window";
 else if(w.otherMax>0)s.shape="dyld-injected-present-window";
 else if(w.imagesMax>=600)s.shape="dyld-high-count-window";
 else s.shape="dyld-normal";
 return s;}
enum Access284Bits:uint32_t{
 kAccess284VoiceOver=1u<<0,kAccess284SwitchControl=1u<<1,
 kAccess284AssistiveTouch=1u<<2,kAccess284BoldText=1u<<3,
 kAccess284ReduceMotion=1u<<4,kAccess284ReduceTransparency=1u<<5,
 kAccess284DarkerColors=1u<<6,kAccess284InvertColors=1u<<7,
 kAccess284Grayscale=1u<<8,kAccess284ButtonShapes=1u<<9,
 kAccess284OnOffLabels=1u<<10,kAccess284SpeakSelection=1u<<11,
 kAccess284SpeakScreen=1u<<12,kAccess284ShakeToUndo=1u<<13,
 kAccess284ClosedCaptioning=1u<<14,kAccess284MonoAudio=1u<<15,
 kAccess284VideoAutoplay=1u<<16,kAccess284Differentiate=1u<<17,
 kAccess284CrossFade=1u<<18};
struct Access284Window{uint64_t samples=0;
 uint32_t flagsLast=0;int flagsOnLast=0;
 uint64_t flagFlips=0;
 uint64_t voiceOverSamples=0,monoSamples=0;
 uint64_t reduceMotionSamples=0,assistiveSamples=0;
 uint64_t contentFlips=0;uint32_t contentHashLast=0;};
static inline void Access284Add(Access284Window&w,uint32_t flags,
 uint32_t contentHash){
 if(!w.samples){w.flagsLast=flags;w.contentHashLast=contentHash;}
 ++w.samples;
 if(flags!=w.flagsLast){++w.flagFlips;w.flagsLast=flags;}
 int on=0;for(uint32_t f=flags;f;f&=f-1)++on;
 w.flagsOnLast=on;
 if(flags&kAccess284VoiceOver)++w.voiceOverSamples;
 if(flags&kAccess284MonoAudio)++w.monoSamples;
 if(flags&kAccess284ReduceMotion)++w.reduceMotionSamples;
 if(flags&kAccess284AssistiveTouch)++w.assistiveSamples;
 if(contentHash!=w.contentHashLast){++w.contentFlips;
  w.contentHashLast=contentHash;}}
struct Access284Summary{const char*shape="no-samples";};
static inline Access284Summary Access284Summarize(
 const Access284Window&w){
 Access284Summary s;if(!w.samples)return s;
 if(w.voiceOverSamples>0)s.shape="access-voiceover-window";
 else if(w.monoSamples>0)s.shape="access-mono-audio-window";
 else if(w.assistiveSamples>0)
  s.shape="access-assistive-touch-window";
 else if(w.flagFlips>0)s.shape="access-flags-changed-window";
 else if(w.contentFlips>0)
  s.shape="access-content-size-changed-window";
 else if(w.reduceMotionSamples>0)
  s.shape="access-reduce-motion-window";
 else s.shape="access-normal";
 return s;}
#endif
