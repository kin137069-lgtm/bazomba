// ios_mpconvert.cpp -- build 207 item101 mpconvert207.
// Hamza: "cant you make the ipa convert them to kbz from the phione".
// Yes: tools/ffconv/convert.cpp is compiled into the app (FFCONV_INAPP)
// and run here on first MULTIPLAYER open over the MP .ff zones in
// Documents/BO1/zone/Common + zone/English, writing Documents/BO1/kbz/.
// Rules: one zone at a time (largest MP zone common_mp.ff is ~57 MB,
// ~119 MB .kbz out; converter peak is a few hundred MB transient, freed
// between zones), skip already-converted non-empty .kbz, write to a
// .tmp207 file + validate KBZ1 magic + atomic rename so an interrupted
// conversion never leaves a corrupt .kbz and simply resumes next open,
// progress overlay like shader building (same phrase, never skipped),
// SP zones/data never touched. BC textures stay BC (no astcenc in-app,
// see ios_bc_to_astc_stub.cpp); engine decodes them at upload.
#include "ios_mpconvert.h"
#include "ios_diag.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <strings.h>
#include <string>
#include <thread>
#include <vector>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <malloc/malloc.h>
#endif

extern "C" const char *IOS_GetGameDir(void);
extern "C" void IOS_ShaderProgress(const char *text, float fraction);
extern "C" int ffconv_convert_file(const char *inPath, const char *outPath);

namespace {

struct ZoneJob {
    std::string stem;   // e.g. common_mp
    std::string ffPath; // full path to the .ff
    long long ffBytes = 0;
    int priority = 100; // required frontend zones first
};

// Frontend zones the MP menu needs before anything else; converted first
// so even an interrupted run leaves a bootable MP menu next open.
const char *kRequired[] = {
    "ui_mp", "patch_ui_mp", "en_ui_mp", "common_mp", "en_common_mp",
    "patch_mp", "en_patch_mp", "code_pre_gfx_mp", "en_code_pre_gfx_mp",
    "code_post_gfx_mp", "en_code_post_gfx_mp", "ui_viewer_mp",
};

bool IsMpStem(const std::string &s) {
    auto starts = [&](const char *p) { return s.rfind(p, 0) == 0; };
    auto ends = [&](const char *p) {
        size_t n = strlen(p);
        return s.size() > n && s.compare(s.size() - n, n, p) == 0;
    };
    return starts("mp_") || starts("en_mp_") || ends("_mp");
}

std::string Lower(std::string s) {
    for (char &c : s) c = (char)tolower((unsigned char)c);
    return s;
}

bool StatSize(const std::string &path, long long *sizeOut) {
    struct stat st;
    if (stat(path.c_str(), &st) != 0) return false;
    if (sizeOut) *sizeOut = (long long)st.st_size;
    return true;
}

// Case-insensitive child lookup (zone/Common vs zone/common on disk).
std::string FindChild(const std::string &dir, const char *name) {
    std::string trial = dir + "/" + name;
    struct stat st;
    if (stat(trial.c_str(), &st) == 0) return trial;
    DIR *d = opendir(dir.c_str());
    if (!d) return std::string();
    std::string found;
    while (dirent *e = readdir(d)) {
        if (strcasecmp(e->d_name, name) == 0) { found = dir + "/" + e->d_name; break; }
    }
    closedir(d);
    return found;
}

void ScanDir(const std::string &dir, std::vector<ZoneJob> &jobs, int depth = 0) {
    DIR *d = opendir(dir.c_str());
    if (!d) return;
    while (dirent *e = readdir(d)) {
        std::string name = e->d_name;
        if (name == "." || name == "..") continue;
        if (depth < 3) {
            struct stat st;
            std::string child = dir + "/" + name;
            if (stat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
                ScanDir(child, jobs, depth + 1);
                continue;
            }
        }
        if (name.size() <= 3) continue;
        std::string low = Lower(name);
        if (low.compare(low.size() - 3, 3, ".ff") != 0) continue;
        std::string stem = low.substr(0, low.size() - 3);
        if (!IsMpStem(stem)) continue;
        bool dup = false;
        for (const ZoneJob &j : jobs) if (j.stem == stem) { dup = true; break; }
        if (dup) continue;
        ZoneJob job;
        job.stem = stem;
        job.ffPath = dir + "/" + name;
        StatSize(job.ffPath, &job.ffBytes);
        for (size_t i = 0; i < sizeof(kRequired) / sizeof(kRequired[0]); ++i)
            if (stem == kRequired[i]) job.priority = (int)i;
        jobs.push_back(job);
    }
    closedir(d);
}

bool ValidKbz(const std::string &path, long long *sizeOut) {
    long long size = 0;
    if (!StatSize(path, &size) || size < 64) return false;
    FILE *f = fopen(path.c_str(), "rb");
    if (!f) return false;
    // KBZ1 header: magic, ver, nblk, blkSize[nblk], relocCount,
    // assetCount, then block bytes (block 1 is zero-fill, not stored),
    // relocs (10 B each), assets (9 B each), script-string sections.
    // Require the file to hold at least header+blocks+relocs+assets so
    // a truncated write (disk full / killed mid-convert) never counts
    // as converted.
    uint32_t hdr[3 + 8 + 2];
    size_t got = fread(hdr, 4, 3, f);
    bool ok = got == 3 && memcmp(hdr, "KBZ1", 4) == 0 && hdr[2] >= 1 && hdr[2] <= 8;
    if (ok) {
        uint32_t nblk = hdr[2];
        got = fread(hdr + 3, 4, nblk + 2, f);
        ok = got == nblk + 2;
        if (ok) {
            long long expect = 4LL * (3 + nblk + 2);
            for (uint32_t i = 0; i < nblk; ++i)
                if (i != 1) expect += hdr[3 + i];
            expect += 10LL * hdr[3 + nblk] + 9LL * hdr[3 + nblk + 1];
            ok = size >= expect;
        }
    }
    fclose(f);
    if (sizeOut) *sizeOut = size;
    return ok;
}

// Progress overlay ticker: conversion blocks the engine thread inside
// one zone for a while; repaint elapsed seconds 1/s like shader
// building so the screen visibly moves and never looks stuck.
std::atomic<bool> g_tickStop{false};
std::atomic<unsigned> g_tickDone{0}, g_tickTotal{0};
std::atomic<const char *> g_tickZone{nullptr};
std::atomic<long long> g_tickStartMs{0};

long long NowMs() {
    return (long long)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

void ShowProgress(unsigned done, unsigned total, const char *zone) {
    unsigned elapsed = (unsigned)((NowMs() - g_tickStartMs.load()) / 1000);
    char text[512];
    snprintf(text, sizeof(text),
             "It may look stuck but it is not\n"
             "Converting game files on your phone — first time only\n"
             "By Hamza_focuses — updates on GitHub: github.com/kin137069-lgtm/bazomba-ios\n"
             "File %u/%u: %s\n"
             "%u seconds elapsed — keep the app open",
             total ? done + 1 : 0, total, zone ? zone : "", elapsed);
    IOS_ShaderProgress(text, total ? (float)done / (float)total : -1.0f);
}

void TickerLoop() {
    while (!g_tickStop.load(std::memory_order_acquire)) {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        if (g_tickStop.load(std::memory_order_acquire)) break;
        const char *zone = g_tickZone.load(std::memory_order_acquire);
        if (zone)
            ShowProgress(g_tickDone.load(), g_tickTotal.load(), zone);
    }
}

} // namespace

extern "C" int IOS_MpConvertIfNeeded(void) {
    const char *gameDirC = IOS_GetGameDir();
    std::string gameDir = gameDirC ? gameDirC : "";
    if (gameDir.empty()) {
        IOS_Verdict(101, "mpconvert207", "FAIL",
                    "gameDir=empty build=207");
        return 0;
    }
    std::string kbzDir = gameDir + "/kbz";
    mkdir(kbzDir.c_str(), 0755);

    std::vector<ZoneJob> jobs;
    std::string zoneDir = FindChild(gameDir, "zone");
    if (!zoneDir.empty()) {
        ScanDir(zoneDir, jobs);
        std::string common = FindChild(zoneDir, "Common");
        std::string english = FindChild(zoneDir, "English");
        if (!common.empty()) ScanDir(common, jobs);
        if (!english.empty()) ScanDir(english, jobs);
    }
    std::sort(jobs.begin(), jobs.end(), [](const ZoneJob &a, const ZoneJob &b) {
        if (a.priority != b.priority) return a.priority < b.priority;
        return a.stem < b.stem;
    });

    // What is already converted, what still needs work, what is missing.
    std::vector<ZoneJob> todo;
    unsigned already = 0;
    for (const ZoneJob &j : jobs) {
        if (ValidKbz(kbzDir + "/" + j.stem + ".kbz", nullptr)) ++already;
        else todo.push_back(j);
    }
    std::string missingRequired;
    for (const char *req : kRequired) {
        if (ValidKbz(kbzDir + "/" + req + ".kbz", nullptr)) continue;
        bool haveFf = false;
        for (const ZoneJob &j : jobs) if (j.stem == req) haveFf = true;
        if (!haveFf) {
            if (!missingRequired.empty()) missingRequired += ",";
            missingRequired += req;
        }
    }
    IOS_DiagNote("mpconvert207: scan ffFound=%u alreadyKbz=%u todo=%u "
                 "missingRequired=%s zoneDir=%s build=207",
                 (unsigned)jobs.size(), already, (unsigned)todo.size(),
                 missingRequired.empty() ? "none" : missingRequired.c_str(),
                 zoneDir.empty() ? "(none)" : zoneDir.c_str());

    for (const ZoneJob &j : jobs)
        IOS_DiagNote("mpconvert207: found stem=%s path=%s ffMB=%lld build=207",
                     j.stem.c_str(), j.ffPath.c_str(),
                     j.ffBytes / (1024 * 1024));
    // Delete candidates (prepare/log ONLY, build 207 deletes nothing):
    // .ff files whose verified .kbz twin exists are proven duplicates.
    // Deletion happens in a later build only after conversion is
    // verified AND Hamza confirms MP works.
    {
        unsigned cand = 0; long long candMB = 0; std::string names;
        for (const ZoneJob &j : jobs) {
            if (!ValidKbz(kbzDir + "/" + j.stem + ".kbz", nullptr)) continue;
            ++cand; candMB += j.ffBytes / (1024 * 1024);
            if (names.size() < 400) { if (!names.empty()) names += ","; names += j.stem; }
        }
        IOS_DiagNote("deleteCandidates207: count=%u totalMB=%lld names=%s "
                     "deleteNow=0 awaitingHamzaConfirmMpWorks=1 build=207",
                     cand, candMB, names.empty() ? "none" : names.c_str());
    }

    if (todo.empty()) {
        if (!missingRequired.empty()) {
            char text[640];
            snprintf(text, sizeof(text),
                     "Multiplayer files are missing\n"
                     "Copy the BO1 folder with zone/Common and zone/English "
                     "(the multiplayer .ff files) into Documents/BO1, "
                     "then tap MULTIPLAYER again.\nMissing: %s",
                     missingRequired.c_str());
            IOS_ShaderProgress(text, -1.0f);
            std::this_thread::sleep_for(std::chrono::seconds(6));
            IOS_ShaderProgress(nullptr, -1.0f);
            IOS_Verdict(101, "mpconvert207", "FAIL",
                        "ffMissing=1 missing=%s stayInSP=1 build=207",
                        missingRequired.c_str());
            return 0;
        }
        IOS_Verdict(101, "mpconvert207", "PASS",
                    "alreadyConverted=%u todo=0 missing=none build=207",
                    already);
        return 1;
    }

    g_tickStartMs.store(NowMs());
    g_tickDone.store(0);
    g_tickTotal.store((unsigned)todo.size());
    g_tickZone.store(todo[0].stem.c_str());
    g_tickStop.store(false);
    ShowProgress(0, (unsigned)todo.size(), todo[0].stem.c_str());
    std::thread ticker(TickerLoop);

    unsigned converted = 0, failed = 0;
    std::string failedNames;
    for (size_t i = 0; i < todo.size(); ++i) {
        const ZoneJob &j = todo[i];
        g_tickDone.store((unsigned)i);
        g_tickZone.store(j.stem.c_str());
        ShowProgress((unsigned)i, (unsigned)todo.size(), j.stem.c_str());
        std::string tmpPath = kbzDir + "/" + j.stem + ".kbz.tmp207";
        std::string outPath = kbzDir + "/" + j.stem + ".kbz";
        unlink(tmpPath.c_str());
        long long t0 = NowMs();
        int rc = ffconv_convert_file(j.ffPath.c_str(), tmpPath.c_str());
        long long kbzBytes = 0;
        bool ok = (rc == 0) && ValidKbz(tmpPath, &kbzBytes);
        if (ok && rename(tmpPath.c_str(), outPath.c_str()) != 0) ok = false;
        if (!ok) {
            unlink(tmpPath.c_str());
            ++failed;
            if (!failedNames.empty()) failedNames += ",";
            failedNames += j.stem;
        } else {
            ++converted;
        }
        IOS_DiagNote("mpconvert207: zone=%s ffMB=%lld kbzMB=%lld rc=%d "
                     "ok=%d sec=%lld %u/%u build=207",
                     j.stem.c_str(), j.ffBytes / (1024 * 1024),
                     kbzBytes / (1024 * 1024), rc, ok ? 1 : 0,
                     (NowMs() - t0) / 1000, (unsigned)i + 1,
                     (unsigned)todo.size());
#if defined(__APPLE__)
        malloc_zone_pressure_relief(nullptr, 0); // hand transient RAM back
#endif
    }

    g_tickStop.store(true);
    if (ticker.joinable()) ticker.join();
    g_tickZone.store(nullptr);
    IOS_ShaderProgress(nullptr, -1.0f);

    // Re-check required zones after the run: only enter MP when the
    // frontend can actually load; otherwise stay in SP, no black screen.
    std::string stillMissing;
    for (const char *req : kRequired) {
        if (!ValidKbz(kbzDir + "/" + req + ".kbz", nullptr)) {
            if (!stillMissing.empty()) stillMissing += ",";
            stillMissing += req;
        }
    }
    unsigned elapsedSec = (unsigned)((NowMs() - g_tickStartMs.load()) / 1000);
    if (!stillMissing.empty()) {
        char text[640];
        snprintf(text, sizeof(text),
                 "Multiplayer files could not be prepared\n"
                 "Missing or failed: %s\n"
                 "Check Documents/BO1/zone has the multiplayer .ff files, "
                 "then tap MULTIPLAYER again. Campaign/Zombies untouched.",
                 stillMissing.c_str());
        IOS_ShaderProgress(text, -1.0f);
        std::this_thread::sleep_for(std::chrono::seconds(6));
        IOS_ShaderProgress(nullptr, -1.0f);
        IOS_Verdict(101, "mpconvert207", "FAIL",
                    "converted=%u failed=%u failedNames=%s stillMissing=%s "
                    "alreadyKbz=%u elapsedSec=%u stayInSP=1 build=207",
                    converted, failed,
                    failedNames.empty() ? "none" : failedNames.c_str(),
                    stillMissing.c_str(), already, elapsedSec);
        return 0;
    }
    IOS_Verdict(101, "mpconvert207", failed ? "ARMED" : "PASS",
                "converted=%u failed=%u failedNames=%s alreadyKbz=%u "
                "elapsedSec=%u bcKept=1 atomicTmpRename=1 build=207",
                converted, failed,
                failedNames.empty() ? "none" : failedNames.c_str(),
                already, elapsedSec);
    return 1;
}

// BUILD336 convert336: Hamza deleted kbz by mistake, has OG .ff only.
// Generalize in-app ffconv to ALL needed non-MP zones (campaign,
// zombies, common, frontend, english) at startup before inventory
// gate. Resumable: valid kbz skipped, tmp+atomic rename, interrupted
// run resumes next launch. Corresponding .ff deleted ONLY after final
// kbz revalidates (magic+structure+size); fail keeps ff. Never kbz,
// players, saves touched; MP stems excluded (multiplayer deleted).
namespace {
void Scan336(const std::string &dir, std::vector<ZoneJob> &jobs, int depth=0){
 DIR*d=opendir(dir.c_str()); if(!d)return;
 while(dirent*e=readdir(d)){ std::string name=e->d_name;
  if(name=="."||name=="..")continue; std::string child=dir+"/"+name; struct stat st;
  if(depth<3&&stat(child.c_str(),&st)==0&&S_ISDIR(st.st_mode)){Scan336(child,jobs,depth+1);continue;}
  if(name.size()<=3)continue; std::string low=Lower(name);
  if(low.compare(low.size()-3,3,".ff")!=0)continue;
  std::string stem=low.substr(0,low.size()-3);
  if(IsMpStem(stem))continue;
  ZoneJob j;j.stem=stem;j.ffPath=child;StatSize(child,&j.ffBytes);
  const char*pri[]={"code_pre_gfx","en_code_pre_gfx","code_post_gfx","en_code_post_gfx","common","en_common","patch","en_patch","frontend","en_frontend","ui","en_ui","common_zombie","en_common_zombie"};
  j.priority=50; for(size_t i=0;i<sizeof(pri)/sizeof(pri[0]);++i) if(stem==pri[i]) j.priority=(int)i;
  if(j.priority==50 && stem.rfind("zombie",0)==0) j.priority=20;
  if(j.priority==50 && stem.rfind("en_zombie",0)==0) j.priority=21;
  jobs.push_back(j);
 } closedir(d);
}
}
extern "C" int IOS_Convert336IfNeeded(void){
 const char*gd=IOS_GetGameDir(); std::string gameDir=gd?gd:"";
 if(gameDir.empty()){IOS_Verdict(302,"convert336","FAIL","gameDir=empty build=336");return 0;}
 std::string kbzDir=gameDir+"/kbz"; mkdir(kbzDir.c_str(),0755);
 std::vector<ZoneJob> jobs; std::string zoneDir=FindChild(gameDir,"zone");
 if(!zoneDir.empty()) Scan336(zoneDir,jobs);
 std::sort(jobs.begin(),jobs.end(),[](const ZoneJob&a,const ZoneJob&b){
   if(a.priority!=b.priority)return a.priority<b.priority; return a.stem<b.stem;});
 // unique todo stems (same stem may exist in Common+English copies)
 std::vector<ZoneJob> todo; unsigned already=0;
 for(auto&j:jobs){ if(ValidKbz(kbzDir+"/"+j.stem+".kbz",nullptr)){++already;continue;}
   bool dup=false; for(auto&t:todo) if(t.stem==j.stem)dup=true;
   if(!dup)todo.push_back(j); }
 long long ffMB=0; for(auto&j:jobs)ffMB+=j.ffBytes/(1024*1024);
 IOS_DiagNote("convert336: aScanFf=%u bAlreadyKbz=%u cTodo=%u ffMB=%lld zoneDir=%s build=336",
   (unsigned)jobs.size(),already,(unsigned)todo.size(),ffMB,zoneDir.empty()?"(none)":zoneDir.c_str());
 unsigned converted=0,failed=0; long long kbzMB=0; long long tStart=NowMs();
 std::string failedNames;
 if(!todo.empty()){
  g_tickStartMs.store(NowMs());g_tickDone.store(0);g_tickTotal.store((unsigned)todo.size());
  g_tickZone.store(todo[0].stem.c_str());g_tickStop.store(false);
  ShowProgress(0,(unsigned)todo.size(),todo[0].stem.c_str());
  std::thread ticker(TickerLoop);
  for(size_t i=0;i<todo.size();++i){ auto&j=todo[i];
   g_tickDone.store((unsigned)i);g_tickZone.store(j.stem.c_str());
   ShowProgress((unsigned)i,(unsigned)todo.size(),j.stem.c_str());
   std::string tmp=kbzDir+"/"+j.stem+".kbz.tmp336", out=kbzDir+"/"+j.stem+".kbz";
   unlink(tmp.c_str()); long long t0=NowMs();
   int rc=ffconv_convert_file(j.ffPath.c_str(),tmp.c_str());
   long long kb=0; bool ok=(rc==0)&&ValidKbz(tmp,&kb);
   if(ok&&rename(tmp.c_str(),out.c_str())!=0)ok=false;
   if(ok){sync(); ok=ValidKbz(out,&kb);} // final revalidate before any ff delete
   if(!ok){unlink(tmp.c_str());++failed;if(failedNames.size()<300){if(!failedNames.empty())failedNames+=",";failedNames+=j.stem;}}
   else{++converted;kbzMB+=kb/(1024*1024);}
   IOS_DiagNote("convert336: zone=%s ffMB=%lld kbzMB=%lld rc=%d ok=%d sec=%lld %u/%u keepFfOnFail=1 build=336",
     j.stem.c_str(),j.ffBytes/(1024*1024),kb/(1024*1024),rc,ok?1:0,(NowMs()-t0)/1000,(unsigned)i+1,(unsigned)todo.size());
#if defined(__APPLE__)
   malloc_zone_pressure_relief(nullptr,0);
#endif
  }
  g_tickStop.store(true); if(ticker.joinable())ticker.join();
  g_tickZone.store(nullptr); IOS_ShaderProgress(nullptr,-1.0f);
 }
 // Delete corresponding ff ONLY where final kbz valid now.
 unsigned deleted=0,kept=0,delFail=0; long long delMB=0;
 for(auto&j:jobs){
   if(ValidKbz(kbzDir+"/"+j.stem+".kbz",nullptr)){
     if(unlink(j.ffPath.c_str())==0){++deleted;delMB+=j.ffBytes/(1024*1024);}
     else ++delFail;
   } else ++kept;
 }
 unsigned elapsed=(unsigned)((NowMs()-tStart)/1000);
 // log336 ten cheap systems a-j in one summary (startup only, zero per-frame)
 IOS_DiagNote("log336: aScanFf=%u bAlreadyKbz=%u cTodo=%u dConverted=%u eFailed=%u fDeletedFf=%u gKeptFf=%u hFfMB=%lld iKbzMB=%lld jElapsedSec=%u delMB=%lld delFail=%u failedNames=%s build=336",
   (unsigned)jobs.size(),already,(unsigned)todo.size(),converted,failed,deleted,kept,ffMB,kbzMB,elapsed,delMB,delFail,
   failedNames.empty()?"none":failedNames.c_str());
 IOS_Verdict(302,"convert336",failed?"ARMED":"PASS",
   "scanFf=%u alreadyKbz=%u todo=%u converted=%u failed=%u deletedFfAfterValidKbz=%u keptFf=%u delFail=%u resumableTmpRename=1 progressFirstLaunch=1 mpExcluded=1 kbzPlayersSavesUntouched=1 build=336",
   (unsigned)jobs.size(),already,(unsigned)todo.size(),converted,failed,deleted,kept,delFail);
 IOS_Verdict(303,"log336","ARMED",
   "systems=10 a=scanFf b=alreadyKbz c=todo d=converted e=failed f=deletedFf g=keptFf h=ffMB i=kbzMB j=elapsedSec startupOnlyZeroPerFrame=1 build=336");
 return failed?0:1;
}
