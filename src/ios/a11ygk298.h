// a11ygk298.h - build 298 log-system tools, LOGGING ONLY.
// a11y298: accessibility census per 10s (VoiceOver, Switch
// Control, AssistiveTouch, Reduce Motion/Transparency, Invert
// Colors, Grayscale, Differentiate Without Color, Bold Text,
// Larger Text, Mono Audio, Closed Captioning, Shake to Undo,
// content-size category hash flips; UIAccessibility queries only,
// nothing enabled or changed). An accessibility feature behind
// touch lag, washed-out colours or missing stereo was invisible:
// input271 sees touches, disp276 sees the display, neither sees
// the accessibility layer sitting between them.
// gk298: Game Center census per 10s (local player authenticated,
// underage, multiplayer-gaming restricted, game-player-ID
// presence hash flips only, no IDs/names logged; GKLocalPlayer
// is only queried, authentication is NEVER started and no UI is
// shown). Whether Game Center was signed in or restricted behind
// online/menu reports was invisible: net277/reach296 see the
// network, not the account layer.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_A11YGK298_H
#define BAZOMBA_A11YGK298_H
#include <cstdint>
struct A11y298Window{uint64_t samples=0;
 uint64_t voiceOverSamples=0,switchControlSamples=0;
 uint64_t assistiveTouchSamples=0,reduceMotionSamples=0;
 uint64_t reduceTransparencySamples=0,invertColorsSamples=0;
 uint64_t grayscaleSamples=0,differentiateSamples=0;
 uint64_t boldTextSamples=0,largerTextSamples=0;
 uint64_t monoAudioSamples=0,closedCaptionSamples=0;
 uint64_t shakeUndoSamples=0,anyOnSamples=0;
 uint64_t maskLast=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void A11y298Add(A11y298Window&w,uint64_t mask,
 uint64_t sizeHash){
 uint64_t hash=1469598103934665603ull;
 hash^=mask+100;hash*=1099511628211ull;
 hash^=sizeHash;hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;w.maskLast=mask;
 if(mask&(1ull<<0))++w.voiceOverSamples;
 if(mask&(1ull<<1))++w.switchControlSamples;
 if(mask&(1ull<<2))++w.assistiveTouchSamples;
 if(mask&(1ull<<3))++w.reduceMotionSamples;
 if(mask&(1ull<<4))++w.reduceTransparencySamples;
 if(mask&(1ull<<5))++w.invertColorsSamples;
 if(mask&(1ull<<6))++w.grayscaleSamples;
 if(mask&(1ull<<7))++w.differentiateSamples;
 if(mask&(1ull<<8))++w.boldTextSamples;
 if(mask&(1ull<<9))++w.largerTextSamples;
 if(mask&(1ull<<10))++w.monoAudioSamples;
 if(mask&(1ull<<11))++w.closedCaptionSamples;
 if(mask&(1ull<<12))++w.shakeUndoSamples;
 if(mask)++w.anyOnSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct A11y298Summary{const char*shape="no-samples";};
static inline A11y298Summary A11y298Summarize(
 const A11y298Window&w){
 A11y298Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="a11y-flapping-window";
 else if(w.hashFlips)s.shape="a11y-changed-window";
 else if(w.voiceOverSamples)s.shape="a11y-voiceover-window";
 else if(w.switchControlSamples||w.assistiveTouchSamples)
  s.shape="a11y-switch-assistive-window";
 else if(w.invertColorsSamples||w.grayscaleSamples)
  s.shape="a11y-colour-filter-window";
 else if(w.reduceMotionSamples||w.reduceTransparencySamples)
  s.shape="a11y-reduce-window";
 else if(w.anyOnSamples)s.shape="a11y-some-on-window";
 else s.shape="a11y-normal";
 return s;}
struct Gk298Window{uint64_t samples=0;
 uint64_t authenticatedSamples=0,underageSamples=0;
 uint64_t restrictedSamples=0,idPresentSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Gk298Add(Gk298Window&w,int authenticated,
 int underage,int restricted,uint64_t idHash){
 uint64_t hash=1469598103934665603ull;
 int v[3]={authenticated,underage,restricted};
 for(int i=0;i<3;++i){hash^=(uint64_t)(uint32_t)(v[i]+100);
  hash*=1099511628211ull;}
 hash^=idHash;hash*=1099511628211ull;
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 if(authenticated)++w.authenticatedSamples;
 if(underage)++w.underageSamples;
 if(restricted)++w.restrictedSamples;
 if(idHash)++w.idPresentSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Gk298Summary{const char*shape="no-samples";};
static inline Gk298Summary Gk298Summarize(const Gk298Window&w){
 Gk298Summary s;if(!w.samples)return s;
 if(w.hashFlips>1)s.shape="gk-flapping-window";
 else if(w.hashFlips)s.shape="gk-changed-window";
 else if(w.restrictedSamples)s.shape="gk-restricted-window";
 else if(w.underageSamples)s.shape="gk-underage-window";
 else if(!w.authenticatedSamples)
  s.shape="gk-signed-out-window";
 else s.shape="gk-normal";
 return s;}
#endif
