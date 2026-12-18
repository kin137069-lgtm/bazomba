// authvoice297.h - build 297 log-system tools, LOGGING ONLY.
// auth297: system authorization census per 10s (location,
// bluetooth, calendar, reminders, contacts, photos statuses,
// location-services/heading availability, status-set flips;
// authorizationStatus queries only, authorization is NEVER
// requested and no manager/store session is started). Whether a
// system prompt, denied service or changed permission could
// interrupt play was invisible: perm291 covers camera/mic only,
// notif287 covers notifications only.
// voice297: speech-synthesis census per 10s (installed voice
// count, speaking/paused samples, default-voice presence,
// voice-set/language hash flips, no names or text logged;
// AVSpeechSynthesizer is only queried, nothing is ever spoken).
// Whether speech output was active or voices were missing behind
// sound/voice reports was invisible: aud270/audsess282 see the
// mixer and route, not the speech engine.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_AUTHVOICE297_H
#define BAZOMBA_AUTHVOICE297_H
#include <cstdint>
struct Auth297Window{uint64_t samples=0;
 int locLast=-1,btLast=-1,calLast=-1,remLast=-1;
 int contactsLast=-1,photosLast=-1;
 uint64_t deniedSamples=0,notDeterminedSamples=0;
 uint64_t restrictedSamples=0,authorizedSamples=0;
 uint64_t locServicesOffSamples=0,headingSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Auth297Add(Auth297Window&w,
 int loc,int bt,int cal,int rem,int contacts,int photos,
 int locServices,int heading){
 uint64_t hash=1469598103934665603ull;
 int v[8]={loc,bt,cal,rem,contacts,photos,locServices,heading};
 for(int i=0;i<8;++i){hash^=(uint64_t)(uint32_t)(v[i]+100);
  hash*=1099511628211ull;}
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 w.locLast=loc;w.btLast=bt;w.calLast=cal;w.remLast=rem;
 w.contactsLast=contacts;w.photosLast=photos;
 int s[6]={loc,bt,cal,rem,contacts,photos};
 int denied=0,nd=0,restr=0,auth=0;
 for(int i=0;i<6;++i){
  if(s[i]==1)denied=1;          // denied (most frameworks)
  if(s[i]==0)nd=1;              // not determined
  if(s[i]==2)restr=1;           // restricted / limited-ish
  if(s[i]>=3)auth=1;}           // authorized / provisional+
 if(denied)++w.deniedSamples;
 if(nd)++w.notDeterminedSamples;
 if(restr)++w.restrictedSamples;
 if(auth)++w.authorizedSamples;
 if(!locServices)++w.locServicesOffSamples;
 if(heading)++w.headingSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Auth297Summary{const char*shape="no-samples";};
static inline Auth297Summary Auth297Summarize(
 const Auth297Window&w){
 Auth297Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="auth-flapping-window";
 else if(w.hashFlips)s.shape="auth-changed-window";
 else if(w.deniedSamples)s.shape="auth-denied-window";
 else if(w.locServicesOffSamples)
  s.shape="auth-location-services-off-window";
 else if(w.restrictedSamples)s.shape="auth-restricted-window";
 else if(w.notDeterminedSamples)
  s.shape="auth-not-determined-window";
 else s.shape="auth-normal";
 return s;}
struct Voice297Window{uint64_t samples=0;
 uint64_t voicesLast=0,voicesMax=0;
 uint64_t speakingSamples=0,pausedSamples=0;
 uint64_t defaultVoiceSamples=0,noVoiceSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Voice297Add(Voice297Window&w,
 uint64_t voices,int speaking,int paused,int defaultVoice,
 uint64_t voiceHash){
 if(!w.samples)w.hashLast=voiceHash;
 ++w.samples;w.voicesLast=voices;
 if(voices>w.voicesMax)w.voicesMax=voices;
 if(speaking)++w.speakingSamples;
 if(paused)++w.pausedSamples;
 if(defaultVoice)++w.defaultVoiceSamples;
 if(!voices)++w.noVoiceSamples;
 if(voiceHash!=w.hashLast){++w.hashFlips;w.hashLast=voiceHash;}}
struct Voice297Summary{const char*shape="no-samples";};
static inline Voice297Summary Voice297Summarize(
 const Voice297Window&w){
 Voice297Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="voice-flapping-window";
 else if(w.hashFlips)s.shape="voice-changed-window";
 else if(w.noVoiceSamples==w.samples)
  s.shape="voice-none-window";
 else if(w.speakingSamples)s.shape="voice-speaking-window";
 else if(w.pausedSamples)s.shape="voice-paused-window";
 else if(!w.defaultVoiceSamples)
  s.shape="voice-no-default-window";
 else s.shape="voice-normal";
 return s;}
#endif
