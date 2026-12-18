// locinput285.h - build 285 log-system tools, LOGGING ONLY.
// locale285: locale/language/timezone census per 10s (identifier,
// language, calendar and timezone name-set hash flips, UTC offset
// range, metric/English samples, preferred-language count, decimal
// separator code; no names logged). Menu/subtitle language, string
// formatting and save/clock context behind language reports were
// invisible: clock278 sees drift, access284 content size, neither
// sees which locale the process is actually running under. Reads
// only (NSLocale/NSTimeZone getters) on the diag tick.
// kbmouse285: hardware keyboard/mouse census per 10s (coalesced
// presence samples, presence flips, vendor/category signature hash
// flips; no names logged, no discovery started). ctrl283 counts
// game controllers only, so a Bluetooth keyboard/mouse capturing
// input or flapping behind control reports was invisible. Reads
// only (GCKeyboard/GCMouse coalesced getters).
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_LOCINPUT285_H
#define BAZOMBA_LOCINPUT285_H
#include <cstdint>
struct Locale285Window{uint64_t samples=0;
 uint32_t localeHashLast=0,langHashLast=0,tzHashLast=0;
 uint32_t calendarHashLast=0,firstLangHashLast=0;
 uint64_t localeFlips=0,langFlips=0,tzFlips=0;
 uint64_t calendarFlips=0,firstLangFlips=0;
 int tzOffsetLast=0,tzOffsetMin=0,tzOffsetMax=0;
 uint64_t metricSamples=0,englishSamples=0;
 int prefCountLast=0,prefCountMax=0,decimalCodeLast=0;};
static inline void Locale285Add(Locale285Window&w,
 uint32_t localeHash,uint32_t langHash,uint32_t tzHash,
 uint32_t calendarHash,uint32_t firstLangHash,int tzOffsetSec,
 int metric,int english,int prefCount,int decimalCode){
 if(!w.samples){w.localeHashLast=localeHash;
  w.langHashLast=langHash;w.tzHashLast=tzHash;
  w.calendarHashLast=calendarHash;
  w.firstLangHashLast=firstLangHash;
  w.tzOffsetMin=tzOffsetSec;w.tzOffsetMax=tzOffsetSec;}
 ++w.samples;
 if(localeHash!=w.localeHashLast){++w.localeFlips;
  w.localeHashLast=localeHash;}
 if(langHash!=w.langHashLast){++w.langFlips;
  w.langHashLast=langHash;}
 if(tzHash!=w.tzHashLast){++w.tzFlips;w.tzHashLast=tzHash;}
 if(calendarHash!=w.calendarHashLast){++w.calendarFlips;
  w.calendarHashLast=calendarHash;}
 if(firstLangHash!=w.firstLangHashLast){++w.firstLangFlips;
  w.firstLangHashLast=firstLangHash;}
 w.tzOffsetLast=tzOffsetSec;
 if(tzOffsetSec<w.tzOffsetMin)w.tzOffsetMin=tzOffsetSec;
 if(tzOffsetSec>w.tzOffsetMax)w.tzOffsetMax=tzOffsetSec;
 if(metric)++w.metricSamples;
 if(english)++w.englishSamples;
 w.prefCountLast=prefCount;
 if(prefCount>w.prefCountMax)w.prefCountMax=prefCount;
 w.decimalCodeLast=decimalCode;}
struct Locale285Summary{const char*shape="no-samples";};
static inline Locale285Summary Locale285Summarize(
 const Locale285Window&w){
 Locale285Summary s;if(!w.samples)return s;
 if(w.tzFlips>0)s.shape="locale-timezone-changed-window";
 else if(w.langFlips>0||w.firstLangFlips>0)
  s.shape="locale-language-changed-window";
 else if(w.localeFlips>0)s.shape="locale-changed-window";
 else if(w.calendarFlips>0)s.shape="locale-calendar-changed-window";
 else if(w.englishSamples==0)s.shape="locale-non-english-window";
 else if(w.tzOffsetMax!=w.tzOffsetMin)
  s.shape="locale-offset-moved-window";
 else s.shape="locale-normal";
 return s;}
struct KbMouse285Window{uint64_t samples=0;
 int kbLast=0,mouseLast=0;
 uint64_t kbPresentSamples=0,mousePresentSamples=0;
 uint64_t bothSamples=0,neitherSamples=0;
 uint64_t kbFlips=0,mouseFlips=0,sigFlips=0;
 uint32_t sigLast=0;};
static inline void KbMouse285Add(KbMouse285Window&w,int kb,
 int mouse,uint32_t sig){
 if(!w.samples){w.kbLast=kb;w.mouseLast=mouse;w.sigLast=sig;}
 ++w.samples;
 if(kb!=w.kbLast){++w.kbFlips;w.kbLast=kb;}
 if(mouse!=w.mouseLast){++w.mouseFlips;w.mouseLast=mouse;}
 if(sig!=w.sigLast){++w.sigFlips;w.sigLast=sig;}
 if(kb)++w.kbPresentSamples;
 if(mouse)++w.mousePresentSamples;
 if(kb&&mouse)++w.bothSamples;
 if(!kb&&!mouse)++w.neitherSamples;}
struct KbMouse285Summary{const char*shape="no-samples";};
static inline KbMouse285Summary KbMouse285Summarize(
 const KbMouse285Window&w){
 KbMouse285Summary s;if(!w.samples)return s;
 if(w.kbFlips+w.mouseFlips>=3)
  s.shape="kbmouse-flapping-window";
 else if(w.kbFlips>0||w.mouseFlips>0)
  s.shape="kbmouse-changed-window";
 else if(w.bothSamples>0)s.shape="kbmouse-keyboard-and-mouse-window";
 else if(w.kbPresentSamples>0)s.shape="kbmouse-keyboard-only-window";
 else if(w.mousePresentSamples>0)s.shape="kbmouse-mouse-only-window";
 else s.shape="kbmouse-none";
 return s;}
#endif
