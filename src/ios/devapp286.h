// devapp286.h - build 286 log-system tools, LOGGING ONLY.
// device286: device-identity census per 10s (idiom, model and
// system name/version hash flips, identifierForVendor presence and
// hash flips, proximity/multitasking/battery-monitoring/orientation
// notification flag samples; no names or IDs logged). A changed
// IDFV or system version behind save/data-disappearance and
// outsider-install reports was invisible: dyld284 sees images,
// win283 windows, neither sees whether this is still the same
// install on the same OS. Reads only (UIDevice getters).
// app286: app-state census per 10s (background-refresh status
// counts/flips, background time remaining, idle-timer and remote
// registration samples, alternate-icon support/name hash flips).
// Background-refresh denial, an idle timer left on (screen never
// sleeps, heat/battery), and icon/container changes behind
// lifecycle reports were invisible: life271 sees transitions,
// pow274 battery, neither sees these app flags. Reads only
// (UIApplication getters on the main-thread diag tick).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_DEVAPP286_H
#define BAZOMBA_DEVAPP286_H
#include <cstdint>
struct Device286Window{uint64_t samples=0;
 int idiomLast=0;
 uint32_t modelHashLast=0,systemHashLast=0,idfvHashLast=0;
 uint64_t modelFlips=0,systemFlips=0,idfvFlips=0;
 uint64_t idfvPresentSamples=0,proximitySamples=0;
 uint64_t proximityMonSamples=0,multitaskingSamples=0;
 uint64_t batteryMonSamples=0,orientNotifSamples=0;};
static inline void Device286Add(Device286Window&w,int idiom,
 uint32_t modelHash,uint32_t systemHash,int idfvPresent,
 uint32_t idfvHash,int proximity,int proximityMon,
 int multitasking,int batteryMon,int orientNotif){
 if(!w.samples){w.modelHashLast=modelHash;
  w.systemHashLast=systemHash;w.idfvHashLast=idfvHash;}
 ++w.samples;w.idiomLast=idiom;
 if(modelHash!=w.modelHashLast){++w.modelFlips;
  w.modelHashLast=modelHash;}
 if(systemHash!=w.systemHashLast){++w.systemFlips;
  w.systemHashLast=systemHash;}
 if(idfvHash!=w.idfvHashLast){++w.idfvFlips;
  w.idfvHashLast=idfvHash;}
 if(idfvPresent)++w.idfvPresentSamples;
 if(proximity)++w.proximitySamples;
 if(proximityMon)++w.proximityMonSamples;
 if(multitasking)++w.multitaskingSamples;
 if(batteryMon)++w.batteryMonSamples;
 if(orientNotif)++w.orientNotifSamples;}
struct Device286Summary{const char*shape="no-samples";};
static inline Device286Summary Device286Summarize(
 const Device286Window&w){
 Device286Summary s;if(!w.samples)return s;
 if(w.idfvFlips>0)s.shape="device-idfv-changed-window";
 else if(w.systemFlips>0)s.shape="device-system-changed-window";
 else if(w.modelFlips>0)s.shape="device-model-changed-window";
 else if(w.idfvPresentSamples==0)s.shape="device-no-idfv-window";
 else if(w.proximitySamples>0)s.shape="device-proximity-on-window";
 else s.shape="device-normal";
 return s;}
struct App286Window{uint64_t samples=0;
 int bgRefreshLast=0,bgRefreshMin=0,bgRefreshMax=0;
 uint64_t bgRefreshFlips=0;
 uint64_t bgRestrictedSamples=0,bgDeniedSamples=0;
 uint64_t bgAvailableSamples=0;
 double bgTimeLast=0,bgTimeMin=0;
 uint64_t idleTimerSamples=0,registeredRemoteSamples=0;
 uint64_t supportsAltIconSamples=0,altIconFlips=0;
 uint32_t altIconHashLast=0;};
static inline void App286Add(App286Window&w,int bgRefresh,
 double bgTimeRemaining,int idleTimer,int registeredRemote,
 int supportsAltIcon,uint32_t altIconHash){
 if(bgTimeRemaining>999999.0)bgTimeRemaining=999999.0;
 if(bgTimeRemaining<0)bgTimeRemaining=0;
 if(!w.samples){w.bgRefreshLast=bgRefresh;
  w.bgRefreshMin=bgRefresh;w.bgRefreshMax=bgRefresh;
  w.bgTimeMin=bgTimeRemaining;w.altIconHashLast=altIconHash;}
 ++w.samples;
 if(bgRefresh!=w.bgRefreshLast){++w.bgRefreshFlips;
  w.bgRefreshLast=bgRefresh;}
 if(bgRefresh<w.bgRefreshMin)w.bgRefreshMin=bgRefresh;
 if(bgRefresh>w.bgRefreshMax)w.bgRefreshMax=bgRefresh;
 if(bgRefresh==0)++w.bgRestrictedSamples;
 else if(bgRefresh==1)++w.bgDeniedSamples;
 else if(bgRefresh==2)++w.bgAvailableSamples;
 w.bgTimeLast=bgTimeRemaining;
 if(bgTimeRemaining<w.bgTimeMin)w.bgTimeMin=bgTimeRemaining;
 if(idleTimer)++w.idleTimerSamples;
 if(registeredRemote)++w.registeredRemoteSamples;
 if(supportsAltIcon)++w.supportsAltIconSamples;
 if(altIconHash!=w.altIconHashLast){++w.altIconFlips;
  w.altIconHashLast=altIconHash;}}
struct App286Summary{const char*shape="no-samples";};
static inline App286Summary App286Summarize(
 const App286Window&w){
 App286Summary s;if(!w.samples)return s;
 if(w.bgRefreshFlips>0)s.shape="app-bg-refresh-changed-window";
 else if(w.bgDeniedSamples>0)s.shape="app-bg-refresh-denied-window";
 else if(w.bgRestrictedSamples>0)
  s.shape="app-bg-refresh-restricted-window";
 else if(w.altIconFlips>0)s.shape="app-alt-icon-changed-window";
 else if(w.idleTimerSamples>0)s.shape="app-idle-timer-on-window";
 else s.shape="app-normal";
 return s;}
#endif
