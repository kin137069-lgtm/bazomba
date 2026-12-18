// pastenotif287.h - build 287 log-system tools, LOGGING ONLY.
// paste287: pasteboard census per 10s (changeCount delta/flips,
// hasStrings/hasImages/hasURLs/hasColors samples, type and item
// counts; pasteboard CONTENT is never read or logged). Clipboard
// churn from another app / Universal Clipboard sync landing
// mid-session, and image-heavy clipboards behind hitch reports,
// were invisible: input271 sees touches, life271 transitions,
// neither sees the pasteboard changing under the game. Reads only
// (UIPasteboard metadata getters; no content access, no prompt).
// notif287: notification-settings census per 10s (authorization
// status counts/flips, alert/sound/badge/lock-screen/notification-
// center/car-play/critical/announcement/time-sensitive setting
// values, alert style, show-previews, settings hash flips).
// Whether banners/sounds were even allowed to interrupt, and an
// authorization change behind Notification Center behaviour
// (nc262/nc265), was invisible: life271 sees resign/background,
// app286 bg-refresh, neither sees notification authorization.
// Reads only (getNotificationSettings, cached from its completion
// handler; authorization is never requested here).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_PASTENOTIF287_H
#define BAZOMBA_PASTENOTIF287_H
#include <cstdint>
struct Paste287Window{uint64_t samples=0;
 int64_t changeLast=0,changeMin=0,changeMax=0;
 int64_t changeDeltaTotal=0;
 uint64_t changeFlips=0;
 uint64_t hasStringsSamples=0,hasImagesSamples=0;
 uint64_t hasURLsSamples=0,hasColorsSamples=0;
 int typesLast=0,typesMax=0,itemsLast=0,itemsMax=0;};
static inline void Paste287Add(Paste287Window&w,int64_t change,
 int hasStrings,int hasImages,int hasURLs,int hasColors,
 int types,int items){
 if(!w.samples){w.changeLast=change;w.changeMin=change;
  w.changeMax=change;}
 ++w.samples;
 if(change!=w.changeLast){++w.changeFlips;
  if(change>w.changeLast)w.changeDeltaTotal+=change-w.changeLast;
  w.changeLast=change;}
 if(change<w.changeMin)w.changeMin=change;
 if(change>w.changeMax)w.changeMax=change;
 if(hasStrings)++w.hasStringsSamples;
 if(hasImages)++w.hasImagesSamples;
 if(hasURLs)++w.hasURLsSamples;
 if(hasColors)++w.hasColorsSamples;
 w.typesLast=types;if(types>w.typesMax)w.typesMax=types;
 w.itemsLast=items;if(items>w.itemsMax)w.itemsMax=items;}
struct Paste287Summary{const char*shape="no-samples";};
static inline Paste287Summary Paste287Summarize(
 const Paste287Window&w){
 Paste287Summary s;if(!w.samples)return s;
 if(w.changeFlips>0)s.shape="pasteboard-changed-window";
 else if(w.hasImagesSamples>0)s.shape="pasteboard-has-images-window";
 else if(w.hasURLsSamples>0)s.shape="pasteboard-has-urls-window";
 else if(w.hasStringsSamples>0)s.shape="pasteboard-has-strings-window";
 else if(w.itemsMax==0)s.shape="pasteboard-empty-window";
 else s.shape="pasteboard-normal";
 return s;}
struct Notif287Window{uint64_t samples=0;
 int authLast=0,authMin=0,authMax=0;
 uint64_t authFlips=0;
 uint64_t notDeterminedSamples=0,deniedSamples=0;
 uint64_t authorizedSamples=0,provisionalSamples=0;
 uint64_t ephemeralSamples=0;
 int alertLast=0,soundLast=0,badgeLast=0,lockScreenLast=0;
 int notifCenterLast=0,carPlayLast=0,criticalLast=0;
 int announcementLast=0,timeSensitiveLast=0;
 int alertStyleLast=0,showPreviewsLast=0;
 uint64_t someDisabledSamples=0,settingsFlips=0;
 uint32_t settingsHashLast=0;};
static inline void Notif287Add(Notif287Window&w,int auth,
 int alert,int sound,int badge,int lockScreen,int notifCenter,
 int carPlay,int critical,int announcement,int timeSensitive,
 int alertStyle,int showPreviews){
 uint32_t h=2166136261u;
 const int v[12]={auth,alert,sound,badge,lockScreen,notifCenter,
  carPlay,critical,announcement,timeSensitive,alertStyle,
  showPreviews};
 for(int i=0;i<12;++i){h^=(uint32_t)(v[i]+2);h*=16777619u;}
 if(!w.samples){w.authLast=auth;w.authMin=auth;w.authMax=auth;
  w.settingsHashLast=h;}
 ++w.samples;
 if(auth!=w.authLast){++w.authFlips;w.authLast=auth;}
 if(auth<w.authMin)w.authMin=auth;
 if(auth>w.authMax)w.authMax=auth;
 if(auth==0)++w.notDeterminedSamples;
 else if(auth==1)++w.deniedSamples;
 else if(auth==2)++w.authorizedSamples;
 else if(auth==3)++w.provisionalSamples;
 else if(auth==4)++w.ephemeralSamples;
 w.alertLast=alert;w.soundLast=sound;w.badgeLast=badge;
 w.lockScreenLast=lockScreen;w.notifCenterLast=notifCenter;
 w.carPlayLast=carPlay;w.criticalLast=critical;
 w.announcementLast=announcement;
 w.timeSensitiveLast=timeSensitive;
 w.alertStyleLast=alertStyle;w.showPreviewsLast=showPreviews;
 if(alert==1||sound==1||badge==1||lockScreen==1||
    notifCenter==1)++w.someDisabledSamples;
 if(h!=w.settingsHashLast){++w.settingsFlips;
  w.settingsHashLast=h;}}
struct Notif287Summary{const char*shape="no-samples";};
static inline Notif287Summary Notif287Summarize(
 const Notif287Window&w){
 Notif287Summary s;if(!w.samples)return s;
 if(w.authFlips>0)s.shape="notif-auth-changed-window";
 else if(w.deniedSamples>0)s.shape="notif-denied-window";
 else if(w.notDeterminedSamples>0)
  s.shape="notif-not-determined-window";
 else if(w.provisionalSamples>0)s.shape="notif-provisional-window";
 else if(w.someDisabledSamples>0)
  s.shape="notif-some-disabled-window";
 else s.shape="notif-normal";
 return s;}
#endif
