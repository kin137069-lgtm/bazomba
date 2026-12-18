// focusstore300.h - build 300 log-system tools, LOGGING ONLY.
// focus300: Focus/Do-Not-Disturb census per 10s (authorization
// status queried only, never requested; isFocused samples, status
// hash flips). Notification-suppression layer behind interruption
// / Notification Center reports was invisible (notif287 settings,
// life271 lifecycle only).
// store300: StoreKit queue census per 10s (canMakePayments,
// pending transaction count by state, storefront presence hash
// flips; no observer added, nothing finished/purchased, no IDs).
// Stuck-transaction / store-prompt layer behind menu stalls was
// invisible.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_FOCUSSTORE300_H
#define BAZOMBA_FOCUSSTORE300_H
#include <cstdint>
struct Focus300Window{uint64_t samples=0;
 int authLast=0;uint64_t focusedSamples=0;
 uint64_t deniedSamples=0,notDeterminedSamples=0;
 uint64_t restrictedSamples=0,authorizedSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Focus300Add(Focus300Window&w,int auth,int focused){
 uint64_t hash=1469598103934665603ull;
 hash^=(uint64_t)(uint32_t)(auth+100);hash*=1099511628211ull;
 hash^=focused?1:0;hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.authLast=auth;
 if(focused)++w.focusedSamples;
 if(auth==0)++w.notDeterminedSamples;
 else if(auth==1)++w.restrictedSamples;
 else if(auth==2)++w.deniedSamples;
 else if(auth==3)++w.authorizedSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Focus300Summary{const char*shape="no-samples";};
static inline Focus300Summary Focus300Summarize(
 const Focus300Window&w){
 Focus300Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="focus-flapping-window";
 else if(w.hashFlips)s.shape="focus-changed-window";
 else if(w.focusedSamples)s.shape="focus-on-window";
 else if(w.deniedSamples)s.shape="focus-denied-window";
 else if(w.restrictedSamples)s.shape="focus-restricted-window";
 else if(w.notDeterminedSamples)s.shape="focus-not-determined-window";
 else s.shape="focus-normal";
 return s;}
struct Store300Window{uint64_t samples=0;
 uint64_t canPaySamples=0,txLast=0,txMax=0;
 uint64_t purchasingSamples=0,purchasedSamples=0;
 uint64_t failedSamples=0,restoredSamples=0,deferredSamples=0;
 uint64_t storefrontSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Store300Add(Store300Window&w,int canPay,
 uint64_t tx,int purchasing,int purchased,int failed,
 int restored,int deferred,uint64_t storefrontHash){
 uint64_t hash=1469598103934665603ull;
 int v[7]={canPay,purchasing,purchased,failed,restored,deferred,
  storefrontHash?1:0};
 for(int i=0;i<7;++i){hash^=(uint64_t)(uint32_t)(v[i]+100);
  hash*=1099511628211ull;}
 hash^=tx+100;hash*=1099511628211ull;
 hash^=storefrontHash;hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.txLast=tx;
 if(tx>w.txMax)w.txMax=tx;
 if(canPay)++w.canPaySamples;
 if(purchasing)++w.purchasingSamples;
 if(purchased)++w.purchasedSamples;
 if(failed)++w.failedSamples;
 if(restored)++w.restoredSamples;
 if(deferred)++w.deferredSamples;
 if(storefrontHash)++w.storefrontSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Store300Summary{const char*shape="no-samples";};
static inline Store300Summary Store300Summarize(
 const Store300Window&w){
 Store300Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="store-flapping-window";
 else if(w.hashFlips)s.shape="store-changed-window";
 else if(w.txMax)s.shape="store-pending-window";
 else if(!w.canPaySamples)s.shape="store-cannot-pay-window";
 else if(!w.storefrontSamples)s.shape="store-no-storefront-window";
 else s.shape="store-normal";
 return s;}
#endif
