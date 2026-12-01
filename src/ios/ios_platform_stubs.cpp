// ios_platform_stubs.cpp -- iOS replacements for excluded Windows-only
// modules: system console window (win_syscon.cpp), splash window
// (win_splash.cpp), minidumper (win_mini_dumper.cpp), voice chat
// (win_voice.cpp), the XAudio2 sound-driver entry points the engine calls
// (snd_driver_xaudio2.cpp), the cinematic-audio attach points
// (snd_driver_xaudio2_cinematic.cpp) and the Bink movie clock
// (nx_bink_clock.cpp on Switch). Mirrors src/nx/nx_platform_stubs.cpp;
// Switch-only parts (applet error dialog, libnx sound) are replaced with
// plain stubs. Voice chat and cinematic audio are disabled on iOS for now:
// the engine links and runs silent rather than crashing on a missing
// symbol, and a real CoreAudio driver can replace the SD_* stubs later.
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

struct Font_s;
struct SndStartAliasInfo;
struct BinkAudioQueue;
struct SessionData_s;

// ===========================================================================
// win_syscon.cpp replacements -- external console; print to stdout instead
// ===========================================================================
static char s_errorText[512];

extern "C++" {

void __cdecl Sys_CreateConsole(HINSTANCE__ *) {}
void __cdecl Sys_DestroyConsole() {}
void __cdecl Sys_ShowConsole() {}

char *__cdecl Sys_ConsoleInput()
{
    return NULL;
}

char *__cdecl Conbuf_CleanText(const char *source, char *target, int sizeofTarget)
{
    if (!source || !target || sizeofTarget <= 0) return target;
    int j = 0;
    for (int i = 0; source[i] && j < sizeofTarget - 1; ++i) {
        char c = source[i];
        if (c == '\r') continue;
        target[j++] = c;
    }
    target[j] = 0;
    return target;
}

void __cdecl Conbuf_AppendText(char *pMsg)
{
    if (pMsg) fputs(pMsg, stdout);
}

void __cdecl Conbuf_AppendTextInMainThread(char *msg)
{
    Conbuf_AppendText(msg);
}

// Sys_Error's last step before the game exits. The PC build shows the error
// in a message box; on iOS there is no console window, so the message goes
// to the log (Documents/kisakblack.log) instead.
void __cdecl Sys_SetErrorText(const char *buf)
{
    if (buf) {
        strncpy(s_errorText, buf, sizeof(s_errorText) - 1);
        fprintf(stderr, "SYS ERROR: %s\n", buf);
        fflush(stderr);
    }
}

// ===========================================================================
// win_splash.cpp replacements
// ===========================================================================
void __cdecl Sys_DestroySplashWindow() {}
void __cdecl Sys_HideSplashWindow() {}

// ===========================================================================
// win_mini_dumper.cpp replacements
// ===========================================================================
void __cdecl Sys_StartMiniDump(bool) {}
bool __cdecl Sys_IsMiniDumpStarted() { return false; }

// ===========================================================================
// win_voice.cpp replacements (voice chat disabled on iOS)
// ===========================================================================
float voice_current_scaler = 1.0f;

bool __cdecl Voice_Init() { return false; }
void __cdecl Voice_StopClientSamples() {}
void __cdecl Voice_Shutdown() {}
double __cdecl Voice_GetVoiceLevel() { return 0.0; }
void __cdecl Voice_Playback() {}
int __cdecl Voice_GetLocalVoiceData() { return 0; }
void __cdecl Voice_IncomingVoiceData(unsigned char, unsigned char *, int) {}
bool __cdecl Voice_IsClientTalking(unsigned int) { return false; }
char __cdecl Voice_StartRecording() { return 0; }
char __cdecl Voice_StopRecording() { return 0; }
unsigned int __cdecl mixerGetRecordLevel(char *) { return 0; }
int __cdecl mixerSetRecordLevel(char *, unsigned short) { return 0; }
int __cdecl mixerGetRecordSource(char *) { return 0; }
int __cdecl mixerSetRecordSource(char *) { return 0; }
int __cdecl mixerSetMicrophoneMute(unsigned char) { return 0; }

// win_voice.h declares this; the rest of win_voice.cpp is excluded
int __cdecl Live_GetClientNumForXuid(const SessionData_s *, unsigned long long) { return -1; }

// ===========================================================================
// snd_driver_xaudio2.cpp replacements (no sound driver on iOS yet)
// ===========================================================================
void __cdecl SD_TruncateAudioDeviceNames(Font_s *, float, int) {}
void __cdecl SD_StopVoice(int) {}
void __cdecl SD_Shutdown() {}
void __cdecl SD_PreUpdate() {}
void __cdecl SD_PauseVoice(int) {}
void __cdecl SD_UnpauseVoice(int) {}
void __cdecl SD_UpdateVoice(unsigned int) {}
int __cdecl SD_StartAlias(SndStartAliasInfo *, unsigned int) { return -1; }

// No XAudio2 on iOS: SND_Init takes the silent path, and WinMain's
// "start with no sounds" check takes the no-sound branch.
char __cdecl SD_Init() { return 0; }
bool __cdecl SD_Xaudio2CanInit() { return false; }

// ===========================================================================
// win_steam.cpp replacement (no Steam on iOS)
// ===========================================================================
void Steam_CancelClientTicket() {}

// ===========================================================================
// Bink cinematic audio (no mixer on iOS yet: video plays silent)
// ===========================================================================
bool Snd_AttachCinematicAudio(BinkAudioQueue *) { return false; }
void Snd_DetachCinematicAudio(BinkAudioQueue *) {}

// ===========================================================================
// Bink movie clock: monotonic microseconds; the game is always "focused"
// (no background tracking yet), so the clock never pauses.
// ===========================================================================
void Sys_BinkInitClock() {}

bool Sys_BinkHasFocus()
{
    return true;
}

uint64_t Sys_BinkTimeUs()
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ull + (uint64_t)ts.tv_nsec / 1000;
}

// ===========================================================================
// ddraw (video-memory probe; only reachable through LoadLibrary, which
// returns NULL on iOS, so the code paths are dead at runtime — this only
// needs to link). Mirrors src/nx/nx_platform_stubs.cpp.
// ===========================================================================
#include "compat/ddraw.h"

const GUID IID_IDirectDraw7 = { 0x15e65ec0, 0x3b9c, 0x11d2, { 0xb9, 0x2f, 0x00, 0x60, 0x97, 0x97, 0xea, 0x5b } };

HRESULT IDirectDraw7::SetCooperativeLevel(HWND, DWORD) { return DD_OK; }
HRESULT IDirectDraw7::GetAvailableVidMem(LPDDSCAPS2, LPDWORD total, LPDWORD free_)
{
    if (total) *total = 256 * 1024 * 1024;
    if (free_) *free_ = 256 * 1024 * 1024;
    return DD_OK;
}
ULONG IDirectDraw7::AddRef() { return 1; }
ULONG IDirectDraw7::Release() { return 0; }

HRESULT DirectDrawCreateEx(GUID *, LPVOID *dd, REFIID, void *)
{
    if (dd) *dd = NULL;
    return E_FAIL;
}

// ===========================================================================
// dsound (cinematic audio + voice transport; always fails cleanly)
// ===========================================================================
#include "compat/dsound.h"

HRESULT DirectSoundCreate8(const GUID *, LPDIRECTSOUND8 *ds, void *)
{
    if (ds) *ds = NULL;
    return DSERR_GENERIC;
}

HRESULT DirectSoundCaptureCreate(const GUID *, LPDIRECTSOUNDCAPTURE *dsc, void *)
{
    if (dsc) *dsc = NULL;
    return DSERR_GENERIC;
}

HRESULT IDirectSound8::SetCooperativeLevel(HWND, DWORD) { return DS_OK; }
HRESULT IDirectSound8::CreateSoundBuffer(LPCDSBUFFERDESC, LPDIRECTSOUNDBUFFER *buffer, void *)
{
    if (buffer) *buffer = NULL;
    return DSERR_GENERIC;
}
ULONG IDirectSound8::AddRef() { return 1; }
ULONG IDirectSound8::Release() { return 0; }

HRESULT IDirectSoundBuffer::Lock(DWORD, DWORD, LPVOID *p1, LPDWORD n1, LPVOID *p2, LPDWORD n2, DWORD)
{
    if (p1) *p1 = NULL;
    if (n1) *n1 = 0;
    if (p2) *p2 = NULL;
    if (n2) *n2 = 0;
    return DSERR_GENERIC;
}
HRESULT IDirectSoundBuffer::Unlock(LPVOID, DWORD, LPVOID, DWORD) { return DS_OK; }
HRESULT IDirectSoundBuffer::Play(DWORD, DWORD, DWORD) { return DSERR_GENERIC; }
HRESULT IDirectSoundBuffer::Stop() { return DS_OK; }
HRESULT IDirectSoundBuffer::GetCurrentPosition(LPDWORD play, LPDWORD write)
{
    if (play) *play = 0;
    if (write) *write = 0;
    return DSERR_GENERIC;
}
HRESULT IDirectSoundBuffer::SetFrequency(DWORD) { return DS_OK; }
HRESULT IDirectSoundBuffer::GetStatus(LPDWORD status)
{
    if (status) *status = 0;
    return DS_OK;
}
HRESULT IDirectSoundBuffer::SetVolume(LONG) { return DS_OK; }
ULONG IDirectSoundBuffer::AddRef() { return 1; }
ULONG IDirectSoundBuffer::Release() { return 0; }

HRESULT IDirectSoundCapture::CreateCaptureBuffer(LPCDSCBUFFERDESC, LPDIRECTSOUNDCAPTUREBUFFER *buffer, void *)
{
    if (buffer) *buffer = NULL;
    return DSERR_GENERIC;
}
ULONG IDirectSoundCapture::AddRef() { return 1; }
ULONG IDirectSoundCapture::Release() { return 0; }

HRESULT IDirectSoundCaptureBuffer::Start(DWORD) { return DSERR_GENERIC; }
HRESULT IDirectSoundCaptureBuffer::Stop() { return DS_OK; }
HRESULT IDirectSoundCaptureBuffer::Lock(DWORD, DWORD, LPVOID *p1, LPDWORD n1, LPVOID *p2, LPDWORD n2, DWORD)
{
    if (p1) *p1 = NULL;
    if (n1) *n1 = 0;
    if (p2) *p2 = NULL;
    if (n2) *n2 = 0;
    return DSERR_GENERIC;
}
HRESULT IDirectSoundCaptureBuffer::Unlock(LPVOID, DWORD, LPVOID, DWORD) { return DS_OK; }
HRESULT IDirectSoundCaptureBuffer::GetCurrentPosition(LPDWORD cap, LPDWORD rd)
{
    if (cap) *cap = 0;
    if (rd) *rd = 0;
    return DSERR_GENERIC;
}
ULONG IDirectSoundCaptureBuffer::AddRef() { return 1; }
ULONG IDirectSoundCaptureBuffer::Release() { return 0; }

} // extern "C++"
