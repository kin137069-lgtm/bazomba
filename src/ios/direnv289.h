// direnv289.h - build 289 log-system tools, LOGGING ONLY.
// dirs289: app-container directory census per 10s (top-level entry
// counts for Documents/Library/Caches/tmp, Documents/BO1 presence
// and entry count, dir/file split in Documents, combined name-set
// hash flips, capped-scan samples; no names or paths logged).
// Missing/renamed game data, cache/tmp bloat and container churn
// behind "files missing" and save-disappearance reports were
// invisible: file272 sees opens, disk276 free space, neither sees
// the container shape changing under the game. Reads only,
// top-level only, capped scans.
// env289: process-environment census per 10s (environment key
// count and key-set hash flips, DYLD_* key count, argument count,
// process-name and OS-version hash flips, CPU counts, physical
// memory, uptime, Catalyst/Mac samples; no keys or values logged).
// Sideload/tweak injection environment and wrong-runtime context
// behind outsider crashes were invisible: dyld284 sees loaded
// images, device286 the phone, neither sees the launch
// environment that put them there. Reads only.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_DIRENV289_H
#define BAZOMBA_DIRENV289_H
#include <cstdint>
struct Dirs289Window{uint64_t samples=0;
 int docsLast=0,docsMax=0,docsDirsLast=0,docsFilesLast=0;
 int libLast=0,cacheLast=0,tmpLast=0,tmpMax=0;
 int bo1Last=-1,bo1Max=-1;
 uint64_t bo1PresentSamples=0,bo1MissingSamples=0;
 uint64_t nameSetFlips=0;uint32_t nameSetHashLast=0;
 uint64_t cappedSamples=0;int cappedLast=0;};
static inline void Dirs289Add(Dirs289Window&w,int docs,
 int docsDirs,int docsFiles,int lib,int cache,int tmp,int bo1,
 uint32_t nameSetHash,int capped){
 if(!w.samples)w.nameSetHashLast=nameSetHash;
 ++w.samples;
 if(nameSetHash!=w.nameSetHashLast){++w.nameSetFlips;
  w.nameSetHashLast=nameSetHash;}
 w.docsLast=docs;if(docs>w.docsMax)w.docsMax=docs;
 w.docsDirsLast=docsDirs;w.docsFilesLast=docsFiles;
 w.libLast=lib;w.cacheLast=cache;
 w.tmpLast=tmp;if(tmp>w.tmpMax)w.tmpMax=tmp;
 w.bo1Last=bo1;if(bo1>w.bo1Max)w.bo1Max=bo1;
 if(bo1>=0)++w.bo1PresentSamples;else ++w.bo1MissingSamples;
 w.cappedLast=capped;if(capped)++w.cappedSamples;}
struct Dirs289Summary{const char*shape="no-samples";};
static inline Dirs289Summary Dirs289Summarize(
 const Dirs289Window&w){
 Dirs289Summary s;if(!w.samples)return s;
 if(w.bo1MissingSamples>0)s.shape="dirs-bo1-missing-window";
 else if(w.nameSetFlips>0)s.shape="dirs-changed-window";
 else if(w.cappedSamples>0)s.shape="dirs-capped-window";
 else if(w.tmpMax>=200)s.shape="dirs-tmp-large-window";
 else s.shape="dirs-normal";
 return s;}
struct Env289Window{uint64_t samples=0;
 int envLast=0,envMin=0,envMax=0;
 uint64_t keySetFlips=0;uint32_t keySetHashLast=0;
 int dyldLast=0,dyldMax=0,argsLast=0;
 uint64_t nameFlips=0,osFlips=0;
 uint32_t nameHashLast=0,osHashLast=0;
 int activeCpusLast=0,totalCpusLast=0;
 uint64_t physMemMBLast=0,uptimeSecLast=0;
 uint64_t catalystSamples=0,macSamples=0;};
static inline void Env289Add(Env289Window&w,int envCount,
 uint32_t keySetHash,int dyldCount,int argsCount,
 uint32_t nameHash,uint32_t osHash,int activeCpus,int totalCpus,
 uint64_t physMemMB,uint64_t uptimeSec,int catalyst,int mac){
 if(!w.samples){w.envMin=envCount;w.envMax=envCount;
  w.keySetHashLast=keySetHash;w.nameHashLast=nameHash;
  w.osHashLast=osHash;}
 ++w.samples;
 if(keySetHash!=w.keySetHashLast){++w.keySetFlips;
  w.keySetHashLast=keySetHash;}
 if(nameHash!=w.nameHashLast){++w.nameFlips;
  w.nameHashLast=nameHash;}
 if(osHash!=w.osHashLast){++w.osFlips;w.osHashLast=osHash;}
 w.envLast=envCount;
 if(envCount<w.envMin)w.envMin=envCount;
 if(envCount>w.envMax)w.envMax=envCount;
 w.dyldLast=dyldCount;if(dyldCount>w.dyldMax)w.dyldMax=dyldCount;
 w.argsLast=argsCount;
 w.activeCpusLast=activeCpus;w.totalCpusLast=totalCpus;
 w.physMemMBLast=physMemMB;w.uptimeSecLast=uptimeSec;
 if(catalyst)++w.catalystSamples;
 if(mac)++w.macSamples;}
struct Env289Summary{const char*shape="no-samples";};
static inline Env289Summary Env289Summarize(const Env289Window&w){
 Env289Summary s;if(!w.samples)return s;
 if(w.dyldMax>0)s.shape="env-dyld-present-window";
 else if(w.keySetFlips||w.nameFlips||w.osFlips)
  s.shape="env-changed-window";
 else if(w.macSamples>0)s.shape="env-ios-on-mac-window";
 else if(w.catalystSamples>0)s.shape="env-catalyst-window";
 else s.shape="env-normal";
 return s;}
#endif
