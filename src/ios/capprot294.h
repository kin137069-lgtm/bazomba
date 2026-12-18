// capprot294.h - build 294 log-system tools, LOGGING ONLY.
// cap294: screen capture/mirroring census per 10s (screen count
// min/last/max, main-screen isCaptured samples, any-screen captured
// samples, mirrored-screen present samples, multiple-screen
// samples, config hash flips; UIScreen reads only, nothing is
// recorded or changed). Screen recording, AirPlay mirroring or a
// second display behind FPS drops, heat and present stalls was
// invisible: disp276 sees the main screen only, layer290 sees the
// layer tree, neither sees capture/mirror state.
// prot294: data-protection census per 10s (protected-data
// available/unavailable samples, iCloud ubiquity token present/
// absent samples, token hash flips with no token logged;
// UIApplication/NSFileManager reads only, no container is opened).
// A locked phone (protected data unavailable) or a changed iCloud
// identity behind save/settings-disappearance reports was
// invisible: dirs289 counts container entries, nothing sees the
// lock/identity state above them.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_CAPPROT294_H
#define BAZOMBA_CAPPROT294_H
#include <cstdint>
struct Cap294Window{uint64_t samples=0;
 int screensLast=0,screensMin=0,screensMax=0;
 uint64_t capturedSamples=0,anyCapturedSamples=0;
 uint64_t mirroredSamples=0,multipleSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Cap294Add(Cap294Window&w,int screens,
 int captured,int anyCaptured,int mirrored,uint64_t hash){
 if(!w.samples){w.hashLast=hash;w.screensMin=screens;}
 ++w.samples;
 w.screensLast=screens;
 if(screens<w.screensMin)w.screensMin=screens;
 if(screens>w.screensMax)w.screensMax=screens;
 if(captured)++w.capturedSamples;
 if(anyCaptured)++w.anyCapturedSamples;
 if(mirrored)++w.mirroredSamples;
 if(screens>1)++w.multipleSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Cap294Summary{const char*shape="no-samples";};
static inline Cap294Summary Cap294Summarize(
 const Cap294Window&w){
 Cap294Summary s;if(!w.samples)return s;
 if(w.anyCapturedSamples)
  s.shape="cap-captured-window";
 else if(w.mirroredSamples)
  s.shape="cap-mirrored-window";
 else if(w.hashFlips)s.shape="cap-changed-window";
 else if(w.multipleSamples)
  s.shape="cap-multiple-screens-window";
 else s.shape="cap-normal";
 return s;}
struct Prot294Window{uint64_t samples=0;
 uint64_t protectedSamples=0,unprotectedSamples=0;
 uint64_t ubiquitySamples=0,noUbiquitySamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Prot294Add(Prot294Window&w,int prot,
 int ubiquity,uint64_t hash){
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 if(prot)++w.protectedSamples;
 else ++w.unprotectedSamples;
 if(ubiquity)++w.ubiquitySamples;
 else ++w.noUbiquitySamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Prot294Summary{const char*shape="no-samples";};
static inline Prot294Summary Prot294Summarize(
 const Prot294Window&w){
 Prot294Summary s;if(!w.samples)return s;
 if(w.unprotectedSamples==w.samples)
  s.shape="prot-unprotected-window";
 else if(w.hashFlips)s.shape="prot-changed-window";
 else if(w.unprotectedSamples)
  s.shape="prot-unprotected-part-window";
 else if(!w.ubiquitySamples)
  s.shape="prot-no-icloud-window";
 else s.shape="prot-normal";
 return s;}
#endif
