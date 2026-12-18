// musicnfc303.h - build 303 log-system tools, LOGGING ONLY.
// music303: media-library authorization census per 10s (status
// last, authorized/denied/restricted/not-determined samples,
// status hash flips; status queried only, never requested, no
// media items read). Background-music/media interruption layer
// behind audio/pause reports was invisible (audsess282 route,
// voice297 speech only).
// nfc303: NFC reader availability census per 10s (tag/NDEF
// readingAvailable samples, state hash flips; class queries
// only, no session ever started, no tags read). Proximity-prompt
// layer behind interruption reports was invisible (wired301
// accessories, ctrl283 controllers only).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_MUSICNFC303_H
#define BAZOMBA_MUSICNFC303_H
#include <cstdint>
struct Music303Window{uint64_t samples=0;
 int statusLast=-1;
 uint64_t authorizedSamples=0,deniedSamples=0;
 uint64_t restrictedSamples=0,notDeterminedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Music303Add(Music303Window&w,int status){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(status+100);
 hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.statusLast=status;
 if(status==3)++w.authorizedSamples;
 else if(status==1)++w.deniedSamples;
 else if(status==2)++w.restrictedSamples;
 else if(status==0)++w.notDeterminedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Music303Summary{const char*shape="no-samples";};
static inline Music303Summary Music303Summarize(
 const Music303Window&w){
 Music303Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="music-flapping-window";
 else if(w.hashFlips)s.shape="music-changed-window";
 else if(w.authorizedSamples)s.shape="music-authorized-window";
 else if(w.deniedSamples)s.shape="music-denied-window";
 else if(w.restrictedSamples)s.shape="music-restricted-window";
 else if(w.notDeterminedSamples)s.shape="music-not-determined-window";
 else s.shape="music-unknown-window";
 return s;}
struct Nfc303Window{uint64_t samples=0;
 uint64_t tagSamples=0,ndefSamples=0,bothSamples=0,noneSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Nfc303Add(Nfc303Window&w,int tag,int ndef){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(tag+100);
 hash*=1099511628211ull;
 hash^=(uint64_t)(uint32_t)(ndef+100);
 hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 if(tag)++w.tagSamples;
 if(ndef)++w.ndefSamples;
 if(tag&&ndef)++w.bothSamples;
 if(!tag&&!ndef)++w.noneSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Nfc303Summary{const char*shape="no-samples";};
static inline Nfc303Summary Nfc303Summarize(
 const Nfc303Window&w){
 Nfc303Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="nfc-flapping-window";
 else if(w.hashFlips)s.shape="nfc-changed-window";
 else if(w.bothSamples)s.shape="nfc-available-window";
 else if(w.tagSamples||w.ndefSamples)s.shape="nfc-partial-window";
 else s.shape="nfc-unavailable-window";
 return s;}
#endif
