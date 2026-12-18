// siriwallet302.h - build 302 log-system tools, LOGGING ONLY.
// siri302: Siri authorization census per 10s (status last,
// authorized/denied/restricted/not-determined samples, status hash
// flips; status queried only, never requested). Voice-assistant
// interruption layer behind pause/audio reports was invisible
// (call301 calls, focus300 Focus only).
// wallet302: PassKit library census per 10s (library available,
// pass count last/max, can-add-passes samples, state hash flips;
// queried only, no pass IDs/names, nothing added/presented).
// Wallet prompt/pass layer behind menu stalls was invisible
// (store300 StoreKit queue only).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_SIRIWALLET302_H
#define BAZOMBA_SIRIWALLET302_H
#include <cstdint>
struct Siri302Window{uint64_t samples=0;
 int statusLast=-1;
 uint64_t authorizedSamples=0,deniedSamples=0;
 uint64_t restrictedSamples=0,notDeterminedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Siri302Add(Siri302Window&w,int status){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(status+100);
 hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.statusLast=status;
 if(status==3)++w.authorizedSamples;
 else if(status==2)++w.deniedSamples;
 else if(status==1)++w.restrictedSamples;
 else if(status==0)++w.notDeterminedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Siri302Summary{const char*shape="no-samples";};
static inline Siri302Summary Siri302Summarize(
 const Siri302Window&w){
 Siri302Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="siri-flapping-window";
 else if(w.hashFlips)s.shape="siri-changed-window";
 else if(w.authorizedSamples)s.shape="siri-authorized-window";
 else if(w.deniedSamples)s.shape="siri-denied-window";
 else if(w.restrictedSamples)s.shape="siri-restricted-window";
 else if(w.notDeterminedSamples)s.shape="siri-not-determined-window";
 else s.shape="siri-unknown-window";
 return s;}
struct Wallet302Window{uint64_t samples=0;
 uint64_t passLast=0,passMax=0;
 uint64_t availableSamples=0,canAddSamples=0,anyPassSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Wallet302Add(Wallet302Window&w,int available,
 uint64_t passes,int canAdd){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(available+100);
 hash*=1099511628211ull;
 hash^=passes+100;hash*=1099511628211ull;
 hash^=(uint64_t)(uint32_t)(canAdd+100);
 hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.passLast=passes;
 if(passes>w.passMax)w.passMax=passes;
 if(available)++w.availableSamples;
 if(canAdd)++w.canAddSamples;
 if(passes)++w.anyPassSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Wallet302Summary{const char*shape="no-samples";};
static inline Wallet302Summary Wallet302Summarize(
 const Wallet302Window&w){
 Wallet302Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="wallet-flapping-window";
 else if(w.hashFlips)s.shape="wallet-changed-window";
 else if(!w.availableSamples)s.shape="wallet-unavailable-window";
 else if(w.anyPassSamples)s.shape="wallet-passes-window";
 else if(w.canAddSamples)s.shape="wallet-can-add-window";
 else s.shape="wallet-normal";
 return s;}
#endif
