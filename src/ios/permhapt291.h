// permhapt291.h - build 291 log-system tools, LOGGING ONLY.
// perm291: camera/microphone permission census per 10s (video and
// audio authorization status last/flips/per-status samples, default
// device presence, torch/flash presence; authorization is only
// READ, never requested, no capture session is created). Mic/camera
// prompt, denied-permission and missing-device context behind
// recording/voice and outsider reports was invisible: aud270 sees
// the ring, audsess282 the session, neither sees permission state.
// hapt291: CoreHaptics capability census per 10s (supportsHaptics
// and supportsAudio samples, both/neither, capability-mask flips;
// capability read only, no engine is created or started). Whether
// this phone can play haptic hit feedback at all was invisible:
// ctrl283 counts controllers, nothing sees the Taptic capability.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_PERMHAPT291_H
#define BAZOMBA_PERMHAPT291_H
#include <cstdint>
// AVAuthorizationStatus: 0 notDetermined, 1 restricted,
// 2 denied, 3 authorized.
struct Perm291Window{uint64_t samples=0;
 int videoAuthLast=0,audioAuthLast=0;
 uint64_t videoAuthFlips=0,audioAuthFlips=0;
 uint64_t videoNotDeterminedSamples=0,videoRestrictedSamples=0;
 uint64_t videoDeniedSamples=0,videoAuthorizedSamples=0;
 uint64_t audioNotDeterminedSamples=0,audioRestrictedSamples=0;
 uint64_t audioDeniedSamples=0,audioAuthorizedSamples=0;
 uint64_t videoDeviceSamples=0,audioDeviceSamples=0;
 uint64_t torchSamples=0,flashSamples=0;};
static inline void Perm291Add(Perm291Window&w,int videoAuth,
 int audioAuth,int videoDevice,int audioDevice,int torch,int flash){
 if(!w.samples){w.videoAuthLast=videoAuth;w.audioAuthLast=audioAuth;}
 ++w.samples;
 if(videoAuth!=w.videoAuthLast){++w.videoAuthFlips;
  w.videoAuthLast=videoAuth;}
 if(audioAuth!=w.audioAuthLast){++w.audioAuthFlips;
  w.audioAuthLast=audioAuth;}
 if(videoAuth==0)++w.videoNotDeterminedSamples;
 else if(videoAuth==1)++w.videoRestrictedSamples;
 else if(videoAuth==2)++w.videoDeniedSamples;
 else if(videoAuth==3)++w.videoAuthorizedSamples;
 if(audioAuth==0)++w.audioNotDeterminedSamples;
 else if(audioAuth==1)++w.audioRestrictedSamples;
 else if(audioAuth==2)++w.audioDeniedSamples;
 else if(audioAuth==3)++w.audioAuthorizedSamples;
 if(videoDevice)++w.videoDeviceSamples;
 if(audioDevice)++w.audioDeviceSamples;
 if(torch)++w.torchSamples;
 if(flash)++w.flashSamples;}
struct Perm291Summary{const char*shape="no-samples";};
static inline Perm291Summary Perm291Summarize(
 const Perm291Window&w){
 Perm291Summary s;if(!w.samples)return s;
 if(w.videoAuthFlips||w.audioAuthFlips)
  s.shape="perm-auth-changed-window";
 else if(w.videoDeniedSamples||w.videoRestrictedSamples)
  s.shape="perm-video-denied-window";
 else if(w.audioDeniedSamples||w.audioRestrictedSamples)
  s.shape="perm-audio-denied-window";
 else if(w.videoNotDeterminedSamples||w.audioNotDeterminedSamples)
  s.shape="perm-not-determined-window";
 else if(w.videoDeviceSamples<w.samples||
  w.audioDeviceSamples<w.samples)
  s.shape="perm-device-missing-window";
 else s.shape="perm-normal";
 return s;}
struct Hapt291Window{uint64_t samples=0;
 uint64_t hapticsSamples=0,audioSamples=0;
 uint64_t bothSamples=0,neitherSamples=0;
 uint64_t maskFlips=0;int maskLast=0;};
static inline void Hapt291Add(Hapt291Window&w,int supportsHaptics,
 int supportsAudio){
 int mask=(supportsHaptics?1:0)|(supportsAudio?2:0);
 if(!w.samples)w.maskLast=mask;
 ++w.samples;
 if(mask!=w.maskLast){++w.maskFlips;w.maskLast=mask;}
 if(supportsHaptics)++w.hapticsSamples;
 if(supportsAudio)++w.audioSamples;
 if(supportsHaptics&&supportsAudio)++w.bothSamples;
 if(!supportsHaptics&&!supportsAudio)++w.neitherSamples;}
struct Hapt291Summary{const char*shape="no-samples";};
static inline Hapt291Summary Hapt291Summarize(
 const Hapt291Window&w){
 Hapt291Summary s;if(!w.samples)return s;
 if(w.maskFlips)s.shape="hapt-capability-changed-window";
 else if(w.neitherSamples==w.samples)s.shape="hapt-none-window";
 else if(w.hapticsSamples<w.samples)s.shape="hapt-no-haptics-window";
 else if(w.audioSamples<w.samples)s.shape="hapt-no-audio-window";
 else s.shape="hapt-normal";
 return s;}
#endif
