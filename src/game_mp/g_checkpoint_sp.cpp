extern "C" void Hud354MarkRestore(void);extern "C" void Hud355MarkRestore(void);extern "C" void Hud356MarkRestore(void);extern "C" void Hud358MarkRestore(void); //354
#include "g_checkpoint_sp.h"
#ifdef KISAK_SP
#include "checkpoint_archive.h"
#include "checkpoint_identity.h"
#include <clientscript/cscr_checkpoint_identity.h>
#include <qcommon/cm_load.h>
#include "g_checkpoint_records_sp.h"
#include "g_checkpoint_world_sp.h"
#include "g_checkpoint_stage_sp.h"
#include "g_checkpoint_client_sp.h"
#include "g_main_mp.h"
#include "g_cmds_mp.h"
#include "g_spawn_mp.h"
#include <clientscript/cscr_save_write.h>
#include <clientscript/cscr_vm.h>
#include <clientscript/cscr_variable.h>
#include <qcommon/common.h>
#include <qcommon/cmd.h>
#include <qcommon/threads.h>
#include <universal/dvar.h>
#include <universal/com_files.h>
#include <universal/memfile.h>
#include <cstring>
#include <cstdlib>
#include <memory>
#include <exception>
#include <cmath>
#include <client/client.h>
#include <cgame_mp/cg_main_mp.h>
#include <client_mp/cl_cgame_mp.h>
#include <cgame_mp/cg_draw_mp.h>
#include <cgame_mp/cg_view_mp.h>
#include <qcommon/dobj_management.h>
#include <xanim/xanim.h>
#include <server_mp/sv_main_mp.h>
#include <server/sv_game.h>
#include <qcommon/net_chan_mp.h>
#include <qcommon/msg.h>
#include <win32/win_shared.h>
#include <Windows.h>
#include <atomic>
#include <thread>
#include <chrono>

namespace {
// save270 (build 270, LOGGING ONLY): save-write timeline counters.
// Relaxed atomics + steady_clock reads around existing work only;
// write order, paths, bytes and disconnect behaviour unchanged.
std::atomic<uint64_t> s_save270CampQueued{0}, s_save270CampDone{0},
    s_save270CampFail{0}, s_save270CampBytes{0},
    s_save270CampQueueCopyUs{0}, s_save270CampWriteUs{0},
    s_save270CampWriteMaxUs{0}, s_save270CampQueueCopyMaxUs{0},
    s_save270ZombieWrites{0}, s_save270ZombieBytes{0},
    s_save270ZombieWriteUs{0}, s_save270ZombieWriteMaxUs{0},
    s_save270Reads{0}, s_save270ReadBytes{0}, s_save270ReadUs{0},
    s_save270LastWriteMs{0};
std::atomic<int> s_save270CampInFlight{0};
inline uint64_t Save270NowMs() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
inline void Save270Max(std::atomic<uint64_t> &slot, uint64_t v) {
    uint64_t prev = slot.load(std::memory_order_relaxed);
    while (v > prev && !slot.compare_exchange_weak(
               prev, v, std::memory_order_relaxed)) {}
}
inline uint64_t Save270UsSince(std::chrono::steady_clock::time_point t0) {
    return (uint64_t)std::chrono::duration_cast<std::chrono::microseconds>(
        std::chrono::steady_clock::now() - t0).count();
}
// save270 getter for ios_diag.mm (logging only, relaxed loads).
extern "C" void IOS_SaveDiag270(
    uint64_t *campQueued, uint64_t *campDone, uint64_t *campFail,
    uint64_t *campBytes, uint64_t *campQueueCopyUs, uint64_t *campWriteUs,
    uint64_t *campWriteMaxUs, uint64_t *campQueueCopyMaxUs,
    uint64_t *zombieWrites, uint64_t *zombieBytes, uint64_t *zombieWriteUs,
    uint64_t *zombieWriteMaxUs, uint64_t *reads, uint64_t *readBytes,
    uint64_t *readUs, int64_t *lastWriteAgeSec, int *campInFlight) {
    auto put = [](uint64_t *d, const std::atomic<uint64_t> &v) {
        if (d) *d = v.load(std::memory_order_relaxed); };
    put(campQueued, s_save270CampQueued); put(campDone, s_save270CampDone);
    put(campFail, s_save270CampFail); put(campBytes, s_save270CampBytes);
    put(campQueueCopyUs, s_save270CampQueueCopyUs);
    put(campWriteUs, s_save270CampWriteUs);
    put(campWriteMaxUs, s_save270CampWriteMaxUs);
    put(campQueueCopyMaxUs, s_save270CampQueueCopyMaxUs);
    put(zombieWrites, s_save270ZombieWrites);
    put(zombieBytes, s_save270ZombieBytes);
    put(zombieWriteUs, s_save270ZombieWriteUs);
    put(zombieWriteMaxUs, s_save270ZombieWriteMaxUs);
    put(reads, s_save270Reads); put(readBytes, s_save270ReadBytes);
    put(readUs, s_save270ReadUs);
    if (lastWriteAgeSec) {
        uint64_t last = s_save270LastWriteMs.load(std::memory_order_relaxed);
        *lastWriteAgeSec = last ? (int64_t)((Save270NowMs() - last) / 1000)
                                : -1;
    }
    if (campInFlight)
        *campInFlight = s_save270CampInFlight.load(std::memory_order_relaxed);
}
const dvar_s *probe,*automatic,*exitAfterProbe,*probeCount,*deathTest,*restoreTest,*enabled,*saveCycle,*restoreCount,*zombieSaveProbe;
// Build 214 item109 zombiesave214 probe: lift the upstream zombiemode
// checkpoint block behind a dvar (default on, private build). Campaign
// path unchanged (zombiemode=0 there). In-memory only this phase;
// disk BO1/saves + Continue after app close = phase 2 after device proof.
bool ZombieSaveAllowed214(){return !zombiemode->current.enabled||(zombieSaveProbe&&zombieSaveProbe->current.enabled);}
// Build 214 final spec: ONE zombie save slot on disk (overwrite),
// Save and Quit in pause, Continue under Solo in Zombies menu.
bool zombieContinuePending=false; char zombieContinueMap[64]={};
//362 cont362/death362 LOGGING ONLY (Continue reset / dead-menu reports,
//cause unproven, no behaviour change): commit source manual vs script,
//commits during Continue-pending, write/read bytes+levelTime+health,
//restore preflight/fallback/stayFresh, saved image time vs applied
//time/health/weapon, death transitions + endGameActive at death.
unsigned g_cont362[16]={0}; int g_cont362v[8]={0};
//369 death369: zombies death-continue must restart round1, never reload
//the retained Continue checkpoint (368 logs: second LOAD_SELECTED same
//time/health/generation, no new commit). Campaign unchanged.
unsigned g_death369[4]={0}; // zombieDeathRestart, campaignCheckpoint, campaignFallback, lastZombie
extern "C" void Death369Note(unsigned i){if(i<3)g_death369[i]++; g_death369[3]=(i==0);}
extern "C" void Death369Counts(unsigned*o){for(int i=0;i<4;i++)o[i]=g_death369[i];}
extern "C" void Cont362Counts(unsigned*o,int*v){for(int i=0;i<16;i++)o[i]=g_cont362[i];for(int i=0;i<8;i++)v[i]=g_cont362v[i];}
bool zombieRestore259=false; // zombie259: restore attempt from Continue
// Build257 zombie258 (256 undone): continue image must survive G_CheckpointInit_SP
// (214 set committedImage then `map` cleared it); save-quit must not
// disconnect before async encode+disk write finish (214 race).
std::vector<std::uint8_t> zombieContinueImage; bool zombieSaveQuitPending=false; unsigned zombieSaveQuitDeadline=0;
// Build 215: commit runs on the SERVER thread; FS write asserts main
// thread (Hamza zombie_moon crash SIGTRAP FS_HandleForFile). Queue the
// image and write it from a main-thread command.
std::vector<std::uint8_t> zombiePendingImage; char zombiePendingMap[64]={};
void ZombieSaveWriteMain215(){
    if(zombiePendingImage.empty())return;
    // save350: never overwrite a good save with game-over/dead state
    // (second SAVE AND QUIT press after end_game polluted the save and
    // Continue loaded straight into GAME OVER). Skip the write; a
    // pending save-quit still disconnects plainly, no bypass armed
    // because no successful write happened.
    if(G_ZombiesEndGameActive_SP()||(g_entities[0].client&&g_entities[0].health<=0)){
        Save350Note(9); Save350Note(4);
        Com_Printf(15,"verdict: item=342 name=save350 result=ARMED evidence=stage=overwriteBlockedAtWrite endGameActive=%d health=%d goodSaveKept=1 build=350\n",G_ZombiesEndGameActive_SP()?1:0,g_entities[0].health);
        zombiePendingImage.clear();
        if(zombieSaveQuitPending){zombieSaveQuitPending=false;Cbuf_AddText(0,"disconnect\n");}
        return;
    }
    auto save270T0=std::chrono::steady_clock::now(); // save270 timing only
    int h=FS_FOpenFileWrite((char*)"saves/zombie_save.bin"); if(!h){zombiePendingImage.clear();return;}
    char hdr[80]; int n=snprintf(hdr,sizeof(hdr),"BZOMBIE1 %s\n",zombiePendingMap);
    FS_Write(hdr,n,h); FS_Write((char*)zombiePendingImage.data(),(unsigned)zombiePendingImage.size(),h); FS_FCloseFile(h);
    Dvar_SetBoolByName("zombie_save_exists",true);
    g_cont362[4]=(unsigned)zombiePendingImage.size();g_cont362v[0]=level.time;g_cont362v[1]=g_entities[0].health; //362
    Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=diskWrite bytes=%u map=%s saveQuit=%d build=258\n",(unsigned)zombiePendingImage.size(),zombiePendingMap,zombieSaveQuitPending?1:0);
    { uint64_t us=Save270UsSince(save270T0); // save270 counters only
      s_save270ZombieWrites.fetch_add(1,std::memory_order_relaxed);
      s_save270ZombieBytes.fetch_add(zombiePendingImage.size(),std::memory_order_relaxed);
      s_save270ZombieWriteUs.fetch_add(us,std::memory_order_relaxed);
      Save270Max(s_save270ZombieWriteMaxUs,us);
      s_save270LastWriteMs.store(Save270NowMs(),std::memory_order_relaxed); }
    zombiePendingImage.clear();
    Save350Note(3); // log350 diskWrite
    if(zombieSaveQuitPending){zombieSaveQuitPending=false;
        // save350: arm the one-disconnect bypass only now, after the
        // successful disk write above, then disconnect to frontend.
        G_ZombiesSaveQuitBypassArm_SP(); Save350Note(10);
        Cbuf_AddText(0,"disconnect\n");}
}
void ZombieSaveWriteDisk214(const std::vector<std::uint8_t>& image){
    zombiePendingImage=image; snprintf(zombiePendingMap,sizeof(zombiePendingMap),"%s",Dvar_GetString("mapname"));
    Cbuf_AddText(0,"zombie_save_write_main\n"); return;
    int h=FS_FOpenFileWrite((char*)"saves/zombie_save.bin"); if(!h)return;
    char hdr[80]; int n=snprintf(hdr,sizeof(hdr),"BZOMBIE1 %s\n",Dvar_GetString("mapname"));
    FS_Write(hdr,n,h); FS_Write((char*)image.data(),(unsigned)image.size(),h); FS_FCloseFile(h);
    Dvar_SetBoolByName("zombie_save_exists",true);
    Com_Printf(15,"verdict: item=109 name=zombiesave214 result=ARMED evidence=diskWrite=1 bytes=%u map=%s build=214\n",(unsigned)image.size(),Dvar_GetString("mapname"));
}
bool ZombieSaveReadDisk214(std::vector<std::uint8_t>& image,char* mapOut,int mapCap){
    auto save270T0=std::chrono::steady_clock::now(); // save270 timing only
    // zombie258: direct OS read, FS search rejects loose main/ files (257 log)
    char ospath[512]; snprintf(ospath,sizeof(ospath),"%s/%s/saves/zombie_save.bin",fs_homepath->current.string,fs_gamedir);
    FILE* fp=fopen(ospath,"rb"); if(!fp)return false;
    fseek(fp,0,SEEK_END); long len=ftell(fp); fseek(fp,0,SEEK_SET);
    if(len<=0){fclose(fp);return false;}
    std::vector<std::uint8_t> all((size_t)len); size_t got=fread(all.data(),1,all.size(),fp); fclose(fp);
    if(got!=all.size())return false;
    const char* nl=(const char*)memchr(all.data(),'\n',all.size()<128?all.size():128);
    if(!nl||strncmp((const char*)all.data(),"BZOMBIE1 ",9))return false;
    int mapLen=(int)(nl-(const char*)all.data())-9; if(mapLen<=0||mapLen>=mapCap)return false;
    memcpy(mapOut,all.data()+9,mapLen); mapOut[mapLen]=0;
    image.assign(all.begin()+(nl-(const char*)all.data())+1,all.end());
    if(!image.empty()){ // save270 counters only
      s_save270Reads.fetch_add(1,std::memory_order_relaxed);
      s_save270ReadBytes.fetch_add(image.size(),std::memory_order_relaxed);
      s_save270ReadUs.fetch_add(Save270UsSince(save270T0),std::memory_order_relaxed); }
    return !image.empty();
}
// crash263: Campaign checkpoints were in-memory only, so the Vorkuta
// crash (checkpoint id=17 time=750250 health=80) lost the exact resume
// point with the process. Persist every committed Campaign checkpoint
// to disk (main-thread write, commit can run on server thread) and
// reload it on map init, so a crash/restart resumes the exact part.
// camp266: undo crash263 synchronous main-thread ~6MB checkpoint
// write (7 writes in Hamza Vorkuta session kisakblack-643266e2,
// thermal=2, present stalls). Same disk resume, written on a
// background thread to tmp + atomic rename; main thread only copies
// the image and captures the path. Verdict names writeMs/thread.
std::vector<std::uint8_t> campaignPendingImage; char campaignPendingMap[64]={}; int campaignPendingId=0; int campaignPendingTime=0;
void CampaignCheckpointWriteMain263(){
    if(campaignPendingImage.empty())return;
    std::vector<std::uint8_t> img=std::move(campaignPendingImage); campaignPendingImage.clear();
    char map[64]; snprintf(map,sizeof(map),"%s",campaignPendingMap);
    int cid=campaignPendingId, ctime=campaignPendingTime;
    char dir[512]; snprintf(dir,sizeof(dir),"%s/%s/saves",fs_homepath->current.string,fs_gamedir);
    std::thread([img=std::move(img),map=std::string(map),cid,ctime,dir=std::string(dir)]() mutable {
        auto t0=std::chrono::steady_clock::now();
        std::string tmp=dir+"/campaign_checkpoint.bin.tmp266";
        std::string dst=dir+"/campaign_checkpoint.bin";
        s_save270CampInFlight.fetch_add(1,std::memory_order_relaxed); // save270
        FILE* fp=fopen(tmp.c_str(),"wb"); if(!fp){s_save270CampFail.fetch_add(1,std::memory_order_relaxed);s_save270CampInFlight.fetch_sub(1,std::memory_order_relaxed);return;}
        char hdr[96]; int n=snprintf(hdr,sizeof(hdr),"BCHECK1 %s %i %i\n",map.c_str(),cid,ctime);
        fwrite(hdr,1,(size_t)n,fp); fwrite(img.data(),1,img.size(),fp); fflush(fp); fclose(fp);
        int save270Rename=rename(tmp.c_str(),dst.c_str());
        double ms=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-t0).count();
        { uint64_t us=(uint64_t)(ms*1000.0); // save270 counters only
          if(save270Rename==0){s_save270CampDone.fetch_add(1,std::memory_order_relaxed);
            s_save270CampBytes.fetch_add(img.size(),std::memory_order_relaxed);
            s_save270LastWriteMs.store(Save270NowMs(),std::memory_order_relaxed);}
          else s_save270CampFail.fetch_add(1,std::memory_order_relaxed);
          s_save270CampWriteUs.fetch_add(us,std::memory_order_relaxed);
          Save270Max(s_save270CampWriteMaxUs,us);
          s_save270CampInFlight.fetch_sub(1,std::memory_order_relaxed); }
        printf("verdict: item=189 name=camp266 result=ARMED evidence=stage=campaignCheckpointDiskWriteBg map=%s id=%i time=%i bytes=%u writeMs=%.1f mainThreadWrite=0 build=266\n",map.c_str(),cid,ctime,(unsigned)img.size(),ms); fflush(stdout);
    }).detach();
}
void CampaignCheckpointWriteDisk263(const std::vector<std::uint8_t>& image,int id){
    auto save270T0=std::chrono::steady_clock::now(); // save270 timing only
    campaignPendingImage=image; snprintf(campaignPendingMap,sizeof(campaignPendingMap),"%s",Dvar_GetString("mapname")); campaignPendingId=id; campaignPendingTime=level.time;
    { uint64_t us=Save270UsSince(save270T0);
      s_save270CampQueued.fetch_add(1,std::memory_order_relaxed);
      s_save270CampQueueCopyUs.fetch_add(us,std::memory_order_relaxed);
      Save270Max(s_save270CampQueueCopyMaxUs,us); }
    Cbuf_AddText(0,"campaign_checkpoint_write_main\n");
}
bool CampaignCheckpointReadDisk263(std::vector<std::uint8_t>& image,char* mapOut,int mapCap,int& idOut,int& timeOut){
    auto save270T0=std::chrono::steady_clock::now(); // save270 timing only
    char ospath[512]; snprintf(ospath,sizeof(ospath),"%s/%s/saves/campaign_checkpoint.bin",fs_homepath->current.string,fs_gamedir);
    FILE* fp=fopen(ospath,"rb"); if(!fp)return false;
    fseek(fp,0,SEEK_END); long len=ftell(fp); fseek(fp,0,SEEK_SET);
    if(len<=0){fclose(fp);return false;}
    std::vector<std::uint8_t> all((size_t)len); size_t got=fread(all.data(),1,all.size(),fp); fclose(fp);
    if(got!=all.size())return false;
    const char* nl=(const char*)memchr(all.data(),'\n',all.size()<128?all.size():128);
    if(!nl)return false;
    char hdr[128]; int hdrLen=(int)(nl-(const char*)all.data()); if(hdrLen<=0||hdrLen>=127)return false;
    memcpy(hdr,all.data(),hdrLen); hdr[hdrLen]=0;
    if(sscanf(hdr,"BCHECK1 %63s %i %i",mapOut,&idOut,&timeOut)!=3)return false;
    image.assign(all.begin()+hdrLen+1,all.end());
    if(!image.empty()){ // save270 counters only
      s_save270Reads.fetch_add(1,std::memory_order_relaxed);
      s_save270ReadBytes.fetch_add(image.size(),std::memory_order_relaxed);
      s_save270ReadUs.fetch_add(Save270UsSince(save270T0),std::memory_order_relaxed); }
    return !image.empty();
}
unsigned int started;
unsigned int captures;
bool gameplayReady;
bool captureQueued;unsigned mapGeneration;
bool restoreQueued;unsigned restoredAt;unsigned restoreGeneration;
cmd_function_s manualSaveCommand,manualLoadCommand;
cmd_function_s verifyCommand;bool verifyQueued;
cmd_function_s restoreCommand;
cmd_function_s captureCommand;bool commandsRegistered;
void CaptureCheckpointMain_SP();
void RestoreCheckpointMain_SP();
void VerifyCheckpointMain_SP();
void ManualSaveCheckpoint_SP();
void ZombieContinue214(); void ZombieSaveQuit258();
void ManualLoadCheckpoint_SP();
// Persists across a full map reload, but never across application launches.
unsigned deathTestStage;
std::string deathTestMap;
std::vector<std::uint8_t> probeImage;
checkpoint::Store store;
checkpoint::Resources resources,preparedResources,committedResources;
std::vector<std::uint8_t> preparedImage,committedImage;
int nextSaveId=1,requestedId=0,preparedId=0,committedId=0;bool requestPending=false,commitRequested=false,lastSaveSuccessful=false;
const dvar_s* verify;
// The checkpoint committed before the current one. Saves are no longer
// staged at save time (see checkpoint::verifyRoundTrip), so if restore's
// preflight rejects the newest checkpoint, the player goes back to this one
// instead of restarting the level.
std::vector<std::uint8_t> fallbackImage;checkpoint::Resources fallbackResources;int fallbackId=0;float fallbackOrigin[3]{};
// Encoding the image (copies and checksums of ~7 MB) runs on a worker thread;
// G_CheckpointFrame_SP finishes the save when it is done. The job owns all the
// data it touches.
struct EncodeJob{checkpoint::Image image;checkpoint::Identity identity;std::vector<std::uint8_t> bytes;std::string error;bool ok=false;
    std::atomic<bool> done{false};HANDLE thread=nullptr;unsigned generation=0;checkpoint::Resources refs;float origin[3]{};unsigned time=0;};
std::unique_ptr<EncodeJob> encodeJob;
DWORD WINAPI EncodeJobMain(LPVOID param){
    auto* job=static_cast<EncodeJob*>(param);
    try{job->ok=checkpoint::Encode(job->image,job->bytes,job->error);}catch(const std::exception& e){job->ok=false;job->error=e.what();}
    job->image.sections.clear();job->image.sections.shrink_to_fit();
    job->done.store(true,std::memory_order_release);return 0;
}
std::string requestedName;unsigned loadedWallTime=0;unsigned cycleStage=0,cycleTime=0,completedRestores=0;int cycleId=0;float testOrigin[3]{},preparedOrigin[3]{},committedOrigin[3]{};
}
namespace {
void ReportCheckpointSaveFailure_SP(const char* error){
    lastSaveSuccessful=false;requestPending=false;
    Com_Printf(15,"CHECKPOINT_SAVE_ERROR %s\n",error);
    Com_Printf(15,"CHECKPOINT_SAVE_RETAINED {\"id\":%i,\"available\":%s}\n",
        committedId,committedImage.empty()?"false":"true");
}
}
void G_CheckpointInit_SP(){
    enabled=_Dvar_RegisterBool("campaign_checkpoints",true,0,"In-memory solo campaign checkpoints");
    zombieSaveProbe=_Dvar_RegisterBool("zombie_save_probe",true,0,"Build214: allow checkpoint save/load in Zombies");
    _Dvar_RegisterBool("zombie_save_exists",false,0,"Build214: one-slot zombie save on disk");
    { std::vector<std::uint8_t> img; char m[64]; if(ZombieSaveReadDisk214(img,m,sizeof(m))) Dvar_SetBoolByName("zombie_save_exists",true); }
    if(encodeJob){if(encodeJob->thread){WaitForSingleObject(encodeJob->thread,INFINITE);CloseHandle(encodeJob->thread);}encodeJob.reset();}
    fallbackImage.clear();fallbackResources={};fallbackId=0;
    requestPending=false;requestedId=preparedId=committedId=0;lastSaveSuccessful=true;loadedWallTime=0;preparedImage.clear();committedImage.clear();preparedResources={};committedResources={};
    if(zombieContinuePending&&!zombieContinueImage.empty()&&!I_stricmp(Dvar_GetString("mapname"),zombieContinueMap)){committedImage=zombieContinueImage;committedId=1;Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=imageRestoredAfterMapInit map=%s bytes=%u build=258\n",zombieContinueMap,(unsigned)committedImage.size());}
    if(committedImage.empty()&&!zombiemode->current.enabled&&!Com_IsMenuLevel(Dvar_GetString("mapname"))){std::vector<std::uint8_t> img;char m[64]={};int cid=0,ctime=0;if(CampaignCheckpointReadDisk263(img,m,sizeof(m),cid,ctime)&&!I_stricmp(m,Dvar_GetString("mapname"))){committedImage=std::move(img);committedId=cid;if(cid>=nextSaveId)nextSaveId=cid+1;Com_Printf(15,"verdict: item=187 name=crash263 result=ARMED evidence=stage=campaignCheckpointRestoredFromDisk map=%s id=%i time=%i bytes=%u build=263\n",m,cid,ctime,(unsigned)committedImage.size());}}
    ++mapGeneration;captureQueued=false;restoreQueued=false;restoredAt=0;verifyQueued=false;G_CheckpointClearLiveReferences_SP();
    if(!commandsRegistered){Cmd_AddCommandInternal("checkpoint_capture_main",CaptureCheckpointMain_SP,&captureCommand);Cmd_AddCommandInternal("checkpoint_restore_main",RestoreCheckpointMain_SP,&restoreCommand);Cmd_AddCommandInternal("checkpoint_verify_main",VerifyCheckpointMain_SP,&verifyCommand);Cmd_AddCommandInternal("checkpoint_save",ManualSaveCheckpoint_SP,&manualSaveCommand);Cmd_AddCommandInternal("checkpoint_load",ManualLoadCheckpoint_SP,&manualLoadCommand); static cmd_function_s zombieContinueCommand; Cmd_AddCommandInternal("zombie_continue",ZombieContinue214,&zombieContinueCommand); static cmd_function_s zombieWriteCommand; Cmd_AddCommandInternal("zombie_save_write_main",ZombieSaveWriteMain215,&zombieWriteCommand); static cmd_function_s zombieSaveQuitCommand; Cmd_AddCommandInternal("zombie_save_quit",ZombieSaveQuit258,&zombieSaveQuitCommand); static cmd_function_s campaignWriteCommand; Cmd_AddCommandInternal("campaign_checkpoint_write_main",CampaignCheckpointWriteMain263,&campaignWriteCommand);commandsRegistered=true;}
    probe=_Dvar_RegisterBool("checkpoint_probe",false,0,"Capture a diagnostic script snapshot at a safe server-frame boundary");
    automatic=_Dvar_RegisterBool("checkpoint_probe_auto",false,0,"Capture diagnostic checkpoints at ten-second gameplay intervals");
    exitAfterProbe=_Dvar_RegisterBool("checkpoint_probe_exit",false,0,"Exit after the opt-in automated checkpoint probe");
    probeCount=_Dvar_RegisterInt("checkpoint_probe_count",1,1,10,0,"Number of automatic checkpoint probes before stopping");
    verify=_Dvar_RegisterBool("checkpoint_verify",false,0,"Read back, stage and validate every checkpoint when it is saved (slow: about 1 s per save on Switch). Restore always validates");
    deathTest=_Dvar_RegisterBool("checkpoint_test_death",false,0,"Automation only: kill the campaign player after capture and verify map restart");
    restoreTest=_Dvar_RegisterBool("checkpoint_test_restore",false,0,"Automation only: restore captured checkpoint after campaign death");
    saveCycle=_Dvar_RegisterBool("checkpoint_test_save_cycle",false,0,"Automation only: verify prepare, commit, death and checkpoint recovery");cycleStage=cycleTime=completedRestores=0;cycleId=0;restoreCount=_Dvar_RegisterInt("checkpoint_test_restore_count",1,1,5,0,"Automation only: number of deaths against the same checkpoint");
    if(!deathTest->current.enabled){deathTestStage=0;deathTestMap.clear();}
    else if(deathTestStage==1){
        if(deathTestMap==Dvar_GetString("mapname")){
            deathTestStage=2;Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"map_reinitialized\"}\n");
        }else{
            deathTestStage=3;Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"wrong_map\"}\n");Cbuf_AddText(0,"quit\n");
        }
    }
    started=static_cast<unsigned int>(level.time);captures=0;gameplayReady=false;probeImage.clear();store.Reset();resources=checkpoint::Resources{};
}
int G_CheckpointRequest_SP(const char* name,bool commit){
    if(!enabled||!enabled->current.enabled||automatic->current.enabled||probe->current.enabled||requestPending||restoreQueued||!ZombieSaveAllowed214()||Com_IsMenuLevel(Dvar_GetString("mapname"))||Dvar_GetInt("g_reloading")||!g_entities[0].client||g_entities[0].health<=0)return -1;
    if(saveCycle&&saveCycle->current.enabled&&std::strcmp(name?name:"","checkpoint_lifecycle_test"))return -1;
    requestedId=nextSaveId++;requestedName=name&&*name?name:"auto";if(requestedName.size()>128)requestedName.resize(128);requestPending=true;commitRequested=commit;lastSaveSuccessful=false;
    Com_Printf(15,"CHECKPOINT_SAVE {\"stage\":\"requested\",\"id\":%i,\"time\":%i}\n",requestedId,level.time);return requestedId;
}
bool G_CheckpointCommit_SP(int id){
    if(id==committedId&&id>0)return true;
    if(requestPending&&id==requestedId){commitRequested=true;return true;}
    if(id<=0||id!=preparedId)return false;
    std::string error;if(!store.Commit(error,checkpoint::verifyRoundTrip))return false;
    if(!committedImage.empty()&&committedId!=id){fallbackImage=std::move(committedImage);fallbackResources=std::move(committedResources);fallbackId=committedId;std::memcpy(fallbackOrigin,committedOrigin,sizeof(fallbackOrigin));}
    g_cont362[0]++; if(requestedName=="manual")g_cont362[1]++; else g_cont362[2]++; if(zombieContinuePending)g_cont362[3]++; //362 commit source
    committedImage=preparedImage;committedResources=preparedResources;committedId=id;std::memcpy(committedOrigin,preparedOrigin,sizeof(committedOrigin));
    Com_Printf(15,"CHECKPOINT_SAVE {\"stage\":\"committed\",\"id\":%i,\"time\":%i}\n",id,level.time); if(zombiemode->current.enabled)ZombieSaveWriteDisk214(committedImage); else CampaignCheckpointWriteDisk263(committedImage,id);
    if(requestedName=="manual")SV_GameSendServerCommand(-1,SV_CMD_RELIABLE,va("g \"%cCheckpoint saved\"",21));return true;
}
bool G_CheckpointSaveSuccessful_SP(){return enabled&&enabled->current.enabled&&lastSaveSuccessful&&!requestPending;}
bool G_CheckpointRecentlyLoaded_SP(){return loadedWallTime&&static_cast<unsigned>(Sys_Milliseconds())-loadedWallTime<5000u;}
bool G_CheckpointTryLoad_SP(){
    if(restoreQueued)return true;
    if(restoreTest&&restoreTest->current.enabled){if(probeImage.empty())return false;}
    else if(!enabled||!enabled->current.enabled||committedImage.empty()){
        Com_Printf(15,"CHECKPOINT_LOAD_UNAVAILABLE reason=%s committed_id=%i\n",
            !enabled||!enabled->current.enabled?"disabled":"no_committed_checkpoint",committedId);
        return false;
    }
    Com_Printf(15,"CHECKPOINT_LOAD_SELECTED id=%i\n",restoreTest&&restoreTest->current.enabled?0:committedId);
    restoreQueued=true;Cbuf_AddText(0,va("checkpoint_restore_main %u\n",mapGeneration));return true;
}
namespace {
// Completes a save whose image was encoded on the worker thread. Returns false
// while the worker is still running.
bool FinishEncodeJob_SP(){
    if(!encodeJob)return true;
    if(!encodeJob->done.load(std::memory_order_acquire))return false;
    if(encodeJob->thread){WaitForSingleObject(encodeJob->thread,INFINITE);CloseHandle(encodeJob->thread);}
    auto job=std::move(encodeJob);
    if(job->generation!=mapGeneration||!requestPending)return true;
    std::string error=job->error;
    const bool prepared=job->ok&&store.PrepareEncoded(job->bytes,job->identity,error);
    if(prepared){preparedId=requestedId;preparedImage=std::move(job->bytes);preparedResources=std::move(job->refs);std::memcpy(preparedOrigin,job->origin,sizeof(preparedOrigin));lastSaveSuccessful=true;}else lastSaveSuccessful=false;
    requestPending=false;if(prepared&&commitRequested)G_CheckpointCommit_SP(requestedId);
    Com_Printf(15,"CHECKPOINT_SAVE {\"stage\":\"prepared\",\"ok\":%s,\"id\":%i,\"time\":%u}\n",prepared?"true":"false",requestedId,job->time);
    if(!prepared)ReportCheckpointSaveFailure_SP(error.c_str());
    return true;
}
}
void G_CheckpointFrame_SP(){
    { static int s_prevHealth362=100; int h362=g_entities[0].client?g_entities[0].health:100; //362 death362 logging only
      if(s_prevHealth362>0&&h362<=0){g_cont362[12]++;if(G_ZombiesEndGameActive_SP())g_cont362[13]++;g_cont362v[6]=(int)(Com_GetTimeScale()*1000.0f);}
      if(h362>0)s_prevHealth362=h362; else if(s_prevHealth362>0)s_prevHealth362=h362; }
    if(zombieSaveQuitPending&&zombieSaveQuitDeadline&&static_cast<unsigned>(Sys_Milliseconds())>zombieSaveQuitDeadline){zombieSaveQuitPending=false;Com_Printf(15,"verdict: item=180 name=zombie258 result=FAIL evidence=stage=saveQuitTimeout noDisconnect=1 build=258\n");}
    if(!FinishEncodeJob_SP())return;
    if(zombieContinuePending&&com_sv_running->current.enabled&&!Com_IsMenuLevel(Dvar_GetString("mapname"))){
        for(int i=0;i<level.maxclients;++i){auto& e=g_entities[i];
            if(e.r.inuse&&e.client&&e.health>0&&e.client->sess.connected==CON_CONNECTED&&e.client->sess.sessionState==SESS_STATE_PLAYING){
                zombieContinuePending=false; zombieContinueImage.clear(); zombieRestore259=true; Com_Printf(15,"verdict: item=183 name=zombie259 result=ARMED evidence=stage=restoreQueuedAtSpawn map=%s build=259\n",Dvar_GetString("mapname")); G_CheckpointTryLoad_SP(); break;}}
    }
    if(restoredAt){
        if(static_cast<unsigned>(level.time)-restoredAt>=5000u){
            if(!verifyQueued){verifyQueued=true;Cbuf_AddText(0,va("checkpoint_verify_main %u\n",mapGeneration));}
        }return;
    }
    if(!probe||(!requestPending&&!probe->current.enabled&&!automatic->current.enabled&&!saveCycle->current.enabled))return;
    if(!ZombieSaveAllowed214()||Com_IsMenuLevel(Dvar_GetString("mapname")))return;
    gentity_s* readyPlayer=nullptr;
    for(int i=0;i<level.maxclients;++i){auto& entity=g_entities[i];
        if(entity.r.inuse&&entity.client&&entity.health>0&&entity.client->sess.connected==CON_CONNECTED&&entity.client->sess.sessionState==SESS_STATE_PLAYING){readyPlayer=&entity;break;}
    }
    // Server simulation can advance while the local client is still loading a
    // replacement map. Start the automation clock only after a real live spawn.
    if(!gameplayReady&&readyPlayer){
        gameplayReady=true;started=static_cast<unsigned>(level.time);
        if(automatic->current.enabled)Com_Printf(15,"CHECKPOINT_READY {\"health\":%i,\"time\":%i}\n",readyPlayer->health,level.time);
    }
    if(saveCycle->current.enabled&&readyPlayer&&gameplayReady){
        if(cycleStage==0&&static_cast<unsigned>(level.time)-started>=10000u){cycleId=G_CheckpointRequest_SP("checkpoint_lifecycle_test",false);if(cycleId>0)cycleStage=1;}
        else if(cycleStage==1&&preparedId==cycleId&&G_CheckpointSaveSuccessful_SP()){cycleStage=2;cycleTime=level.time;}
        else if(cycleStage==2&&static_cast<unsigned>(level.time)-cycleTime>=1000u){if(G_CheckpointCommit_SP(cycleId)){cycleStage=3;cycleTime=level.time;}else{Com_Printf(15,"CHECKPOINT_SAVE_ERROR lifecycle commit failed\n");Cbuf_AddText(0,"quit\n");}}
        else if(cycleStage==3&&static_cast<unsigned>(level.time)-cycleTime>=1000u){cycleStage=4;readyPlayer->client->ps.origin[0]+=128.0f;readyPlayer->r.currentOrigin[0]+=128.0f;Cmd_Kill_f(readyPlayer);Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"killed\",\"health\":%i}\n",readyPlayer->health);}
    }
    const bool autoReady=automatic->current.enabled&&readyPlayer&&gameplayReady&&captures<static_cast<unsigned>(probeCount->current.integer)&&static_cast<unsigned int>(level.time)-started>=10000u;
    if(!probe->current.enabled&&!autoReady&&!(requestPending&&readyPlayer))return;
    if(!captureQueued){captureQueued=true;Cbuf_AddText(0,va("checkpoint_capture_main %u\n",mapGeneration));}
}
namespace {
void ManualSaveCheckpoint_SP(){
    Com_SyncThreads();if(!com_sv_running->current.enabled)return;
    if(!Dvar_GetBool("sv_cheats")&&!(zombiemode->current.enabled&&ZombieSaveAllowed214()))return;
    Com_Printf(15,"verdict: item=109 name=zombiesave214 result=ARMED evidence=manualSave=1 zombie=%i map=%s build=214\n",zombiemode->current.enabled?1:0,Dvar_GetString("mapname"));
    if(G_CheckpointRequest_SP("manual",true)<0)Com_Printf(15,"Checkpoint save unavailable in the current state.\n");
}
void ZombieContinue214(){
    Save350Note(8); // log350 continueClick
    std::vector<std::uint8_t> img; char m[64];
    Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=continueClick build=258\n");
    if(!ZombieSaveReadDisk214(img,m,sizeof(m))){Com_Printf(15,"verdict: item=180 name=zombie258 result=FAIL evidence=stage=continueClick noSaveSlot=1 build=258\n");return;}
    zombieContinueImage=img; zombieContinuePending=true; g_cont362[5]=(unsigned)img.size(); g_cont362[6]++; //362 continueRead
    strncpy(zombieContinueMap,m,sizeof(zombieContinueMap)-1);
    Dvar_SetBoolByName("zombiemode",true); Dvar_SetBoolByName("ui_zombiemode",true);
    Cbuf_AddText(0,va("set ui_gametype zom; set ui_mapname %s; set onlinegame 0; set systemlink 0; map %s\n",m,m));
    Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=continueMapLoad map=%s bytes=%u loadingScreen=map build=258\n",m,(unsigned)img.size());
}
void ZombieSaveQuit258(){
    Save350Note(0); // log350 saveClick
    Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=saveQuitClick map=%s build=258\n",Dvar_GetString("mapname"));
    // save350: refuse a save overwrite once end_game is active or the
    // player is dead/game-over; the previous good save stays intact.
    // Still leave to the frontend with a plain disconnect (no write,
    // no bypass: a real host quit here keeps its guest behaviour).
    if(G_ZombiesEndGameActive_SP()||(g_entities[0].client&&g_entities[0].health<=0)){
        Save350Note(4);
        Com_Printf(15,"verdict: item=342 name=save350 result=ARMED evidence=stage=overwriteBlockedAtClick endGameActive=%d health=%d goodSaveKept=1 build=350\n",G_ZombiesEndGameActive_SP()?1:0,g_entities[0].health);
        Cbuf_AddText(0,"disconnect\n"); return;
    }
    Com_SyncThreads(); if(!com_sv_running->current.enabled||!zombiemode->current.enabled){Com_Printf(15,"verdict: item=180 name=zombie258 result=FAIL evidence=stage=saveQuitClick notInZombieGame=1 build=258\n");return;}
    zombieSaveQuitPending=true; zombieSaveQuitDeadline=static_cast<unsigned>(Sys_Milliseconds())+20000u;
    Com_Printf(15,"verdict: item=180 name=zombie258 result=ARMED evidence=stage=saveQuitRequested map=%s disconnectAfterDiskWrite=1 build=258\n",Dvar_GetString("mapname"));
    if(G_CheckpointRequest_SP("manual",true)<0){zombieSaveQuitPending=false;Save350Note(2);Com_Printf(15,"verdict: item=180 name=zombie258 result=FAIL evidence=stage=saveQuitUnavailable notQuitting=1 build=258\n");}
    else Save350Note(1); // log350 requestOk
}
void ManualLoadCheckpoint_SP(){
    Com_SyncThreads();if(!com_sv_running->current.enabled)return;
    if(!Dvar_GetBool("sv_cheats")&&!(zombiemode->current.enabled&&ZombieSaveAllowed214()))return;
    Com_Printf(15,"verdict: item=109 name=zombiesave214 result=ARMED evidence=manualLoad=1 zombie=%i map=%s build=214\n",zombiemode->current.enabled?1:0,Dvar_GetString("mapname"));
    if(!G_CheckpointTryLoad_SP())Com_Printf(15,"No committed checkpoint is available.\n");
}
bool HasAnimatedPose_SP(const DObj* object){
    if(!object||!object->tree)return false;
    struct Node {unsigned short index;float weight;};std::vector<Node> pending;
    if(object->tree->children)pending.push_back({object->tree->children,1.0f});
    unsigned visited=0;
    while(!pending.empty()&&++visited<4096){const auto node=pending.back();pending.pop_back();const auto& info=*GetAnimInfo(node.index);
        if(info.next)pending.push_back({info.next,node.weight});
        const float weight=node.weight*info.state.weight;
        if(weight>0.0001f){if(!info.children&&info.animToModel)return true;if(info.children)pending.push_back({info.children,weight});}
    }return false;
}
void VerifyCheckpointMain_SP(){
    if(static_cast<unsigned>(std::strtoul(Cmd_Argv(1),nullptr,10))!=mapGeneration)return;
    Com_SyncThreads();auto& cg=*CG_GetLocalClientGlobals(0);
    const int clientHealth=cg.snap?cg.snap->ps.stats[0]:0;
    unsigned animatedActors=0,unposedActors=0;
    for(int i=0;i<level.num_entities;++i){const auto& ent=g_entities[i];if(!ent.r.inuse||ent.s.eType!=ET_ACTOR)continue;const auto* object=Com_GetClientDObj(i,0);if(!object)continue;
        if(HasAnimatedPose_SP(object))++animatedActors;else if(HasAnimatedPose_SP(Com_GetServerDObj(i)))++unposedActors;
    }
    const bool visible=animatedActors>0&&!unposedActors&&CG_GetScreenFadeState_SP(0).currentAlpha<0.99f&&!Dvar_GetBool("hud_missionFailed")&&Com_GetTimeScale()>0.5f;
    const bool healthy=visible&&g_entities[0].r.inuse&&g_entities[0].client&&g_entities[0].health>0&&Dvar_GetInt("g_reloading")==0&&cg.snap&&clientHealth>0&&cg.time>=static_cast<int>(restoredAt)+3000&&mapGeneration==restoreGeneration;
    Com_Printf(15,"CHECKPOINT_RESTORE {\"stage\":\"continued\",\"ok\":%s,\"time\":%i,\"health\":%i,\"generation\":%u,\"client_time\":%i,\"client_health\":%i,\"fade_alpha\":%.4f,\"time_scale\":%.4f,\"animated_actors\":%u,\"unposed_actors\":%u,\"animation_time\":%i}\n",healthy?"true":"false",level.time,g_entities[0].health,mapGeneration,cg.time,clientHealth,CG_GetScreenFadeState_SP(0).currentAlpha,Com_GetTimeScale(),animatedActors,unposedActors,cg.lastAppliedAnimCommandTime);
    restoredAt=0;verifyQueued=false;++completedRestores;
    if(healthy&&completedRestores<static_cast<unsigned>(restoreCount->current.integer)){
        g_entities[0].client->ps.origin[0]+=128.0f;g_entities[0].r.currentOrigin[0]+=128.0f;Cmd_Kill_f(&g_entities[0]);Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"killed\",\"health\":%i}\n",g_entities[0].health);
    }else Cbuf_AddText(0,"quit\n");
}
void RestoreCheckpointMain_SP(){
    if(static_cast<unsigned>(std::strtoul(Cmd_Argv(1),nullptr,10))!=mapGeneration)return;
    restoreQueued=false;Com_SyncThreads();std::string error;checkpoint::Image image;
    checkpoint::Identity expected{checkpoint::MapIdentity(Dvar_GetString("mapname"),cm.checksum),Scr_CheckpointIdentity_SP(SCRIPTINSTANCE_SERVER),2};
    const checkpoint::Section* client=nullptr;unsigned relocated=0;
    const bool snapshotTest=restoreTest->current.enabled;const bool test=snapshotTest||saveCycle->current.enabled;const auto& savedBytes=snapshotTest?probeImage:committedImage;const auto& savedRefs=snapshotTest?resources:committedResources;
    auto preflight=[&]{
        image=checkpoint::Image{};client=nullptr;relocated=0;error.clear();
        bool ok=checkpoint::Decode(savedBytes,expected,image,error)&&G_CheckpointValidateStaging_SP(image,savedRefs,relocated,error);
        if(ok){for(const auto& section:image.sections)if(section.id==checkpoint::SectionId::Client)client=&section;ok=client&&G_CheckpointCanApplyServer_SP(image,savedRefs,error)&&G_CheckpointValidateClient_SP(client->bytes,error);}
        return ok;
    };
    bool valid=preflight();
    if(!valid&&!test&&!fallbackImage.empty()){
        // The newest checkpoint was not staged when saved; go back to the one before it.
        g_cont362[9]++; //362 fallbackUsed
        Com_Printf(15,"CHECKPOINT_RESTORE_ERROR preflight: %s; using previous checkpoint %i\n",error.c_str(),fallbackId);
        committedImage=std::move(fallbackImage);committedResources=std::move(fallbackResources);committedId=fallbackId;std::memcpy(committedOrigin,fallbackOrigin,sizeof(committedOrigin));
        fallbackImage.clear();fallbackResources={};fallbackId=0;
        valid=preflight();
    }
    if(!valid){Com_Printf(15,"CHECKPOINT_RESTORE_ERROR preflight: %s\n",error.c_str());
        // zombie259: Continue already loaded the map once; fast_restart was
        // the double loading Hamza saw. Stay in the loaded map, log FAIL.
        g_cont362[8]++; //362 preflightFail
        if(zombieRestore259){zombieRestore259=false;g_cont362[10]++;Com_Printf(15,"verdict: item=183 name=zombie259 result=FAIL evidence=stage=restorePreflight error=%s stayFreshNoReload=1 build=259\n",error.c_str());return;}
        Cbuf_AddText(0,test?"quit\n":"fast_restart\n");return;}
    g_cont362[7]++; g_cont362v[2]=(int)image.time; //362 preflightOk savedImageTime
    if(zombieRestore259)Com_Printf(15,"verdict: item=183 name=zombie259 result=ARMED evidence=stage=restorePreflightOk map=%s build=259\n",Dvar_GetString("mapname"));
    restoreGeneration=mapGeneration;Com_Printf(15,"CHECKPOINT_RESTORE_PHASE client_retire\n");
    // Discard packets and reliable commands from the abandoned timeline while
    // preserving monotonically increasing transport sequence numbers.
    std::vector<unsigned char> packet(65536);msg_t message{};message.data=packet.data();message.maxsize=static_cast<int>(packet.size());netadr_t from{};
    while(NET_GetLoopPacket(NS_SERVER,&from,&message)){}while(NET_GetLoopPacket(NS_CLIENT1,&from,&message)){}
    auto* connection=CL_GetLocalClientConnection(0);auto& serverClient=svs.clients[0];
    connection->serverCommandSequence=connection->lastExecutedServerCommand=serverClient.reliableSequence;CG_GetLocalClientStaticGlobals(0)->serverCommandSequence=serverClient.reliableSequence;
    serverClient.reliableAcknowledge=serverClient.reliableSent=serverClient.reliableSequence;serverClient.lastClientCommand=connection->reliableSequence;connection->reliableAcknowledge=connection->reliableSequence;
    if(test){
        // Reproduce the retained native death presentation independently of
        // mission timing; healthy snapshots alone cannot catch a black screen.
        CG_FadeScreen_SP(0,0,0,0,255,static_cast<int>(Sys_Milliseconds()),0,false);
        CG_StartTimeScale_SP(0,0,0.1f,0.1f);Com_SetTimeScale(0.1f);Dvar_SetBoolByName("hud_missionFailed",true);
    }
    G_CheckpointRetireClient_SP();
    const bool applied=G_CheckpointApplyServer_SP(image,savedRefs,error)&&G_CheckpointApplyClient_SP(client->bytes,error);
    float originError=0;for(int i=0;i<3;++i)originError+=std::fabs(level.clients[0].ps.origin[i]-(snapshotTest?testOrigin[i]:committedOrigin[i]));
    Com_Printf(15,"CHECKPOINT_RESTORE {\"stage\":\"applied\",\"ok\":%s,\"time\":%i,\"health\":%i,\"generation\":%u,\"origin_error\":%.4f,\"checkpoint_id\":%i}\n",applied?"true":"false",level.time,g_entities[0].health,mapGeneration,originError,snapshotTest?0:committedId);
    if(!applied){Com_Printf(15,"CHECKPOINT_RESTORE_ERROR apply: %s\n",error.c_str());
        if(zombieRestore259){zombieRestore259=false;Com_Printf(15,"verdict: item=183 name=zombie259 result=FAIL evidence=stage=restoreApply error=%s noQuit=1 build=259\n",error.c_str());return;}
        Cbuf_AddText(0,"quit\n");return;}
    g_cont362[11]++;g_cont362v[3]=level.time;g_cont362v[4]=g_entities[0].health;g_cont362v[5]=level.maxclients>0?level.clients[0].ps.weapon:0; //362 applied
    if(zombieRestore259){zombieRestore259=false;Com_Printf(15,"verdict: item=183 name=zombie259 result=ARMED evidence=stage=restoreApplied map=%s health=%i time=%i build=259\n",Dvar_GetString("mapname"),g_entities[0].health,level.time);
        // zombie261: restore can land while the client is still CA_PRIMED
        // (server spawn precedes first snapshot; ApplyClient clears
        // newSnapshots, so CL_SetCGameTime's primed branch never runs
        // CL_FirstSnapshot and the briefing/white screen with loading
        // controls sticks -- Hamza video). The restored snap is valid;
        // run the legitimate first-snapshot transition (CA_ACTIVE,
        // UI_CloseAll, time delta) exactly once here.
        Hud354MarkRestore();Hud355MarkRestore();Hud356MarkRestore();Hud358MarkRestore();Com_Printf(15,"hud354event: restoreMark=1 loggingOnly=1 build=354\n");Com_Printf(15,"hud340: restoreApplied levelTime=%i uiVisFlags=%d loggingOnly=1 build=340\n",level.time,level.maxclients>0?level.clients[0].sess.cs.clientUIVisibilityFlags:-1);
        if(CL_GetLocalClientConnectionState(0)==CA_PRIMED){Com_Printf(15,"verdict: item=185 name=zombie261 result=ARMED evidence=stage=firstSnapshotAfterRestore connstate=9 build=261\n");CL_FirstSnapshot(0);}}loadedWallTime=static_cast<unsigned>(Sys_Milliseconds());if(test)restoredAt=static_cast<unsigned>(level.time);
    // Retail SP 0x0046BE71: the level's save-restored callbacks run on the world entity once
    // the game is back, so missions can re-apply what the save does not hold (client dvars,
    // extra cameras, vision sets).
    if(g_scr_data.saverestored)Scr_FreeThread(Scr_ExecEntThread(&g_entities[ENTITYNUM_WORLD],g_scr_data.saverestored,0),SCRIPTINSTANCE_SERVER);
}
void CaptureCheckpointMain_SP(){
    if(static_cast<unsigned>(std::strtoul(Cmd_Argv(1),nullptr,10))!=mapGeneration)return;
    captureQueued=false;
    // Capture only for a pending save or an enabled probe. A second queued
    // command used to capture the whole level again (~0.75 s) after a save
    // had already completed, and nothing used the result.
    if(encodeJob||(!requestPending&&!probe->current.enabled&&!automatic->current.enabled))return;
    checkpoint::verifyRoundTrip=verify->current.enabled||probe->current.enabled||automatic->current.enabled||deathTest->current.enabled||restoreTest->current.enabled||saveCycle->current.enabled;
    Com_SyncThreads();iassert(Sys_IsMainThread());
    if(!com_sv_running->current.enabled||!ZombieSaveAllowed214()||Com_IsMenuLevel(Dvar_GetString("mapname")))return;
    gentity_s* readyPlayer=nullptr;
    for(int i=0;i<level.maxclients;++i){auto& entity=g_entities[i];if(entity.r.inuse&&entity.client&&entity.health>0&&entity.client->sess.connected==CON_CONNECTED&&entity.client->sess.sessionState==SESS_STATE_PLAYING){readyPlayer=&entity;break;}}
    auto &pub=gScrVarPub[SCRIPTINSTANCE_SERVER];auto &vm=gScrVmPub[SCRIPTINSTANCE_SERVER];
    // Never serialize the VM while a native callback/script invocation is active.
    if(level.initializing||vm.function_count||vm.inparamcount||vm.outparamcount||!pub.levelId||!pub.gameId)return;
    Dvar_SetBool(const_cast<dvar_s*>(probe),false);++captures;started=static_cast<unsigned>(level.time);
    probeImage.clear();if(readyPlayer)for(int i=0;i<3;++i)testOrigin[i]=readyPlayer->client->ps.origin[i];
    bool success=false;
    try{
    constexpr std::size_t capacity=8u*1024u*1024u;
    std::vector<std::uint8_t> bytes(capacity);auto memory=std::make_unique<MemoryFile>();
    MemFile_InitForWriting(memory.get(),static_cast<int>(bytes.size()),bytes.data(),false,false);
    resources=checkpoint::Resources{};
    Scr_PrepareSave(SCRIPTINSTANCE_SERVER);G_CheckpointPrepareRecordRoots_SP(resources);Scr_SaveVariables(SCRIPTINSTANCE_SERVER,memory.get());
    MemFile_StartSegment(memory.get(),-1);
    if(memory->memoryOverflow){
        Com_Printf(15,"CHECKPOINT_PROBE {\"ok\":false,\"reason\":\"script archive overflow\"}\n");
    }else{
        bytes.resize(memory->bytesUsed);checkpoint::Image image;
        const char* map=Dvar_GetString("mapname");
        image.identity.map=checkpoint::MapIdentity(map,cm.checksum);
        image.identity.script=Scr_CheckpointIdentity_SP(SCRIPTINSTANCE_SERVER);image.identity.schema=2;
        if(!Scr_CheckpointSourceCount_SP(SCRIPTINSTANCE_SERVER))throw std::runtime_error("checkpoint source identity is empty");
        image.time=static_cast<unsigned int>(level.time);
        image.sections.push_back({checkpoint::SectionId::Script,std::move(bytes)});
        std::string error;checkpoint::Image decoded;
        CheckpointCaptureStats_SP stats;std::vector<std::uint8_t> entityBytes,playerBytes,actorBytes;
        const bool recordsOk=G_CheckpointCaptureRecords_SP(resources,entityBytes,playerBytes,stats,error);
        if(recordsOk){image.sections.push_back({checkpoint::SectionId::Entities,std::move(entityBytes)});image.sections.push_back({checkpoint::SectionId::Players,std::move(playerBytes)});}
        const bool actorsOk=recordsOk&&G_CheckpointCaptureActors_SP(resources,actorBytes,stats,error);
        if(actorsOk)image.sections.push_back({checkpoint::SectionId::Actors,std::move(actorBytes)});
        CheckpointWorldStats_SP worldStats;std::vector<std::uint8_t> worldBytes;
        const bool worldOk=actorsOk&&G_CheckpointCaptureWorld_SP(resources,worldBytes,worldStats,error);
        if(worldOk)image.sections.push_back({checkpoint::SectionId::World,std::move(worldBytes)});
        CheckpointClientStats_SP clientStats;std::vector<std::uint8_t> clientBytes;
        const bool clientOk=worldOk&&G_CheckpointCaptureClient_SP(clientBytes,clientStats,error);
        if(clientOk)image.sections.push_back({checkpoint::SectionId::Client,std::move(clientBytes)});
        if(clientOk&&requestPending&&!checkpoint::verifyRoundTrip){
            // Normal play: encode on a worker and finish the save in
            // G_CheckpointFrame_SP. Restore stages and validates the image
            // before applying it, so the save-time staging is skipped.
            auto job=std::make_unique<EncodeJob>();job->identity=image.identity;job->time=image.time;job->generation=mapGeneration;
            job->refs=resources;std::memcpy(job->origin,testOrigin,sizeof(job->origin));job->image=std::move(image);
            auto* raw=job.get();encodeJob=std::move(job);
            raw->thread=CreateThread(nullptr,0,EncodeJobMain,raw,0,nullptr);
            if(!raw->thread)EncodeJobMain(raw);
            return;
        }
        const bool encoded=clientOk&&checkpoint::Encode(image,probeImage,error)&&checkpoint::Decode(probeImage,image.identity,decoded,error);
        unsigned relocated=0;const bool ok=encoded&&G_CheckpointValidateStaging_SP(decoded,resources,relocated,error);
        success=ok;
        bool committed=false;
        if(requestPending){
            const bool prepared=ok&&G_CheckpointCanApplyServer_SP(image,resources,error)&&G_CheckpointValidateClient_SP(image.sections.back().bytes,error)&&store.Prepare(image,error);
            // A failed new candidate never touches the last committed image/resources.
            if(prepared){preparedId=requestedId;preparedImage=probeImage;preparedResources=resources;std::memcpy(preparedOrigin,testOrigin,sizeof(preparedOrigin));lastSaveSuccessful=true;}else lastSaveSuccessful=false;
            requestPending=false;if(prepared&&commitRequested)committed=G_CheckpointCommit_SP(requestedId);
            Com_Printf(15,"CHECKPOINT_SAVE {\"stage\":\"prepared\",\"ok\":%s,\"id\":%i,\"time\":%u}\n",prepared?"true":"false",requestedId,image.time);
            if(!prepared)ReportCheckpointSaveFailure_SP(error.c_str());
        }
        Com_Printf(15,"CHECKPOINT_PROBE {\"ok\":%s,\"restorable\":%s,\"objects\":%u,\"bytes\":%u,\"time\":%u,\"section_mask\":%u,\"entities\":%u,\"players\":%u,\"resources\":%u,\"actors\":%u,\"sentients\":%u,\"tags\":%u,\"scripted_animations\":%u,\"dobjs\":%u,\"animation_nodes\":%u,\"map_identity\":%u,\"script_identity\":%u,\"script_sources\":%u,\"turrets\":%u,\"vehicles\":%u,\"destructibles\":%u,\"path_nodes\":%u,\"physics_bodies\":%u,\"hud_elements\":%u,\"relocated_resources\":%u,\"client_objects\":%u,\"client_bytes\":%u,\"client_identity\":%u}\n",
            ok?"true":"false",committed?"true":"false",pub.savecount,
            static_cast<unsigned int>(probeImage.size()),image.time,checkpoint::Mask(image),stats.entities,stats.players,static_cast<unsigned int>(resources.entries.size()),stats.actors,stats.sentients,stats.tags,stats.scripted,stats.dobjs,stats.animationNodes,image.identity.map,image.identity.script,Scr_CheckpointSourceCount_SP(SCRIPTINSTANCE_SERVER),worldStats.turrets,worldStats.vehicles,worldStats.destructibles,worldStats.nodes,worldStats.bodies,worldStats.hud,relocated,clientStats.objects,clientStats.bytes,clientStats.identity);
        if(!ok)Com_Printf(15,"CHECKPOINT_RECORD_ERROR %s\n",error.c_str());
    }
    }catch(const std::exception& error){
        Com_Printf(15,"CHECKPOINT_PROBE {\"ok\":false,\"reason\":\"native capture exception\"}\n");
        Com_Printf(15,"CHECKPOINT_RECORD_ERROR %s\n",error.what());
    }
    if(requestPending)ReportCheckpointSaveFailure_SP("capture did not produce a prepared checkpoint");
    if((deathTest->current.enabled||restoreTest->current.enabled)&&success){
        if(deathTestStage==0){
            gentity_s* player=readyPlayer;
            if(player&&Dvar_GetBool("sv_cheats")){
                deathTestMap=Dvar_GetString("mapname");if(restoreTest->current.enabled){player->client->ps.origin[0]+=128.0f;player->r.currentOrigin[0]+=128.0f;}Cmd_Kill_f(player);
                if(player->health<=0){
                    deathTestStage=1;Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"killed\",\"health\":%i}\n",player->health);return;
                }
            }
            Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"kill_failed\"}\n");Cbuf_AddText(0,"quit\n");return;
        }
        if(deathTestStage==2){
            deathTestStage=3;
            const int health=g_entities[0].r.inuse&&g_entities[0].client?g_entities[0].health:0;
            Com_Printf(15,"CHECKPOINT_DEATH {\"stage\":\"recovered\",\"health\":%i,\"reloading\":%i}\n",health,Dvar_GetInt("g_reloading"));
        }
    }
    if((deathTest->current.enabled||restoreTest->current.enabled)&&deathTestStage==1)return;
    if(exitAfterProbe->current.enabled&&(!automatic->current.enabled||captures>=static_cast<unsigned>(probeCount->current.integer)))Cbuf_AddText(0,"quit\n");
}
}
#endif
