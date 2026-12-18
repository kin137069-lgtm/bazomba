// bundledefaults288.h - build 288 log-system tools, LOGGING ONLY.
// bundle288: main-bundle census per 10s (info-dictionary key
// count, version/build/bundle-id/executable/min-OS hash flips,
// device-family/orientation/background-mode/url-scheme/
// localization/architecture counts, loaded flag; no strings or
// paths logged). Which exact IPA build/config a log came from -
// sideload reinstalls, stale bundle, wrong variant - was only
// guessable from the build stamp: dyld284 sees images, device286
// the phone, neither sees the bundle identity changing or the
// declared capabilities. Reads only (NSBundle getters).
// defaults288: user-defaults census per 10s (key count, key-set
// hash flips, persistent/volatile domain counts, value-class
// counts string/number/data/array/dict/date/other; keys and
// values are never logged). Settings/preference churn or a
// bloated defaults domain behind save/settings-disappearance
// reports was invisible: save270 sees save files, file272 files,
// neither sees defaults growing or changing under the game.
// Reads only (dictionaryRepresentation snapshot, types only).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_BUNDLEDEFAULTS288_H
#define BAZOMBA_BUNDLEDEFAULTS288_H
#include <cstdint>
struct Bundle288Window{uint64_t samples=0;
 int infoKeysLast=0,infoKeysMax=0;
 uint64_t versionFlips=0,buildFlips=0,bundleIdFlips=0;
 uint64_t execFlips=0,minOsFlips=0;
 uint32_t versionHashLast=0,buildHashLast=0,bundleIdHashLast=0;
 uint32_t execHashLast=0,minOsHashLast=0;
 int familiesLast=0,orientationsLast=0,bgModesLast=0;
 int urlSchemesLast=0,localizationsLast=0,archsLast=0;
 uint64_t loadedSamples=0,missingVersionSamples=0;};
static inline void Bundle288Add(Bundle288Window&w,int infoKeys,
 uint32_t versionHash,uint32_t buildHash,uint32_t bundleIdHash,
 uint32_t execHash,uint32_t minOsHash,int families,
 int orientations,int bgModes,int urlSchemes,int localizations,
 int archs,int loaded){
 if(!w.samples){w.versionHashLast=versionHash;
  w.buildHashLast=buildHash;w.bundleIdHashLast=bundleIdHash;
  w.execHashLast=execHash;w.minOsHashLast=minOsHash;}
 ++w.samples;
 if(versionHash!=w.versionHashLast){++w.versionFlips;
  w.versionHashLast=versionHash;}
 if(buildHash!=w.buildHashLast){++w.buildFlips;
  w.buildHashLast=buildHash;}
 if(bundleIdHash!=w.bundleIdHashLast){++w.bundleIdFlips;
  w.bundleIdHashLast=bundleIdHash;}
 if(execHash!=w.execHashLast){++w.execFlips;
  w.execHashLast=execHash;}
 if(minOsHash!=w.minOsHashLast){++w.minOsFlips;
  w.minOsHashLast=minOsHash;}
 w.infoKeysLast=infoKeys;
 if(infoKeys>w.infoKeysMax)w.infoKeysMax=infoKeys;
 w.familiesLast=families;w.orientationsLast=orientations;
 w.bgModesLast=bgModes;w.urlSchemesLast=urlSchemes;
 w.localizationsLast=localizations;w.archsLast=archs;
 if(loaded)++w.loadedSamples;
 if(!versionHash||!buildHash)++w.missingVersionSamples;}
struct Bundle288Summary{const char*shape="no-samples";};
static inline Bundle288Summary Bundle288Summarize(
 const Bundle288Window&w){
 Bundle288Summary s;if(!w.samples)return s;
 if(w.versionFlips||w.buildFlips||w.bundleIdFlips||w.execFlips)
  s.shape="bundle-identity-changed-window";
 else if(w.missingVersionSamples>0)
  s.shape="bundle-missing-version-window";
 else if(w.loadedSamples<w.samples)
  s.shape="bundle-not-loaded-window";
 else if(w.bgModesLast>0)s.shape="bundle-bg-modes-window";
 else s.shape="bundle-normal";
 return s;}
struct Defaults288Window{uint64_t samples=0;
 int keysLast=0,keysMin=0,keysMax=0;
 uint64_t keySetFlips=0;uint32_t keySetHashLast=0;
 int persistentLast=0,volatileLast=0;
 int stringsLast=0,numbersLast=0,dataLast=0,arraysLast=0;
 int dictsLast=0,datesLast=0,otherLast=0;
 int cappedLast=0;uint64_t cappedSamples=0;};
static inline void Defaults288Add(Defaults288Window&w,int keys,
 uint32_t keySetHash,int persistent,int volatileDomains,
 int strings,int numbers,int data,int arrays,int dicts,
 int dates,int other,int capped){
 if(!w.samples){w.keysMin=keys;w.keysMax=keys;
  w.keySetHashLast=keySetHash;}
 ++w.samples;
 if(keySetHash!=w.keySetHashLast){++w.keySetFlips;
  w.keySetHashLast=keySetHash;}
 w.keysLast=keys;
 if(keys<w.keysMin)w.keysMin=keys;
 if(keys>w.keysMax)w.keysMax=keys;
 w.persistentLast=persistent;w.volatileLast=volatileDomains;
 w.stringsLast=strings;w.numbersLast=numbers;w.dataLast=data;
 w.arraysLast=arrays;w.dictsLast=dicts;w.datesLast=dates;
 w.otherLast=other;w.cappedLast=capped;
 if(capped)++w.cappedSamples;}
struct Defaults288Summary{const char*shape="no-samples";};
static inline Defaults288Summary Defaults288Summarize(
 const Defaults288Window&w){
 Defaults288Summary s;if(!w.samples)return s;
 if(w.keySetFlips>0)s.shape="defaults-changed-window";
 else if(w.cappedSamples>0)s.shape="defaults-huge-window";
 else if(w.keysMax>=500)s.shape="defaults-large-window";
 else if(w.keysMax==0)s.shape="defaults-empty-window";
 else s.shape="defaults-normal";
 return s;}
#endif
