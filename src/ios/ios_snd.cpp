// ios_snd.cpp -- sound driver for the iOS build, replacing
// snd_driver_xaudio2.cpp / snd_driver_xaudio2_dsp.cpp (excluded).
// Adapted from src/nx/nx_snd.cpp (Switch): same software mixer, same SD_*
// entry points, only the output layer is different.
//
// The engine's own sound code (snd.cpp and friends) does everything up to the
// voice: picking aliases, 3D panning into a per-channel speaker map, distance
// and occlusion levels, pitch, start delays, and the stream reader
// (snd_stream.cpp) that pages streamed sounds out of the .iwd archives. What
// XAudio2 did below that -- decode, resample, mix, play -- is done here: a
// software mixer on its own thread feeding an AudioUnit (RemoteIO, 48 kHz,
// stereo, 16-bit) through a lock-free ring buffer, with the engine talking
// to it through the same SD_* entry points, mirroring snd_driver_xaudio2.cpp
// call for call.
//
// Formats: PCM 16-bit, MS-ADPCM (the streamed voice lines) and xWMA (most
// loaded sounds), the last through FFmpeg's WMA v2 decoder. Not reproduced
// yet: the reverb bus, the per-voice low-pass / futz DSP and the master EQ /
// limiter.
//
// IMPORTANT: SD_Xaudio2CanInit MUST return true and SD_Init MUST succeed --
// Sys_StreamSleep blocks the shared stream thread on sndInitializedEvent,
// which only gets set when the sound system initializes; killing sound init
// would also kill texture streaming. SD_Init succeeds even when the AudioUnit
// does not start (the mixer then never runs and the game is silent).
#include <sound/snd_driver_xaudio2.h>
#include <sound/snd.h>
#include <sound/snd_db.h>
#include <sound/snd_dvar.h>
#include <sound/snd_stream.h>
#include <sound/snd_utils.h>
#include <sound/snd_public_async.h>
#include <universal/dvar.h>
#include <universal/profile.h>
#include <qcommon/common.h>

#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <unistd.h>
#include <mutex>
#include <atomic>
#include <cstdint>

#include <mach/mach_time.h>

// Build Q (L4): lifecycle audio log goes to ios-diag.log (ios_diag.h).
// Declared here (ios_snd.cpp is pure C++ and cannot include the ObjC
// ios_diag.h header safely in all build configs).
extern "C" void IOS_DiagNote(const char *fmt, ...);
#include <AudioToolbox/AudioToolbox.h>
#include <binklib/bink_audio.h>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/channel_layout.h>
#include <libavutil/mem.h>
#include <libavutil/log.h>
}

// The WMA v2 decoder by name: avcodec_find_decoder would pull in the whole
// codec list, and every codec with it. FFCodec starts with its AVCodec.
extern "C" const AVCodec ff_wmav2_decoder;

namespace {

enum {
    NX_SND_RATE = 48000,
    NX_MIX_FRAMES = 1024,                        // ~21 ms per buffer
    NX_OUT_BUFFERS = 4,                          // ~85 ms of output queued
    NX_OUT_BYTES = NX_MIX_FRAMES * 2 * 2,        // stereo int16
    NX_ADPCM_BLOCK_BYTES = 262,                  // per channel; the PC driver's nBlockAlign
    NX_ADPCM_BLOCK_FRAMES = 2 * NX_ADPCM_BLOCK_BYTES - 12,   // 512
    NX_STAGE_FRAMES = 4096,                      // an ADPCM block (512) or a WMA frame (2048)
    NX_WMA_BLOCK_STEREO = 4096,                  // the PC driver's nBlockAlign for xWMA
    NX_WMA_BLOCK_MONO = 2230,
};

struct NxVoice {
    bool active;        // created: g_sd.voices[i] was non-null
    bool running;       // XAudio2 Start / Stop
    bool finished;      // an in-memory sound has played to its end
    bool stream;
    bool looping;
    snd_asset_format format;
    unsigned channels;
    unsigned rate;
    unsigned totalFrames;     // frame_count of the asset
    unsigned framesOut;       // source frames handed to the resampler

    // In-memory source.
    const uint8_t *data;
    unsigned dataSize;
    unsigned nextUnit;        // next ADPCM block, PCM frame or WMA packet
    unsigned totalUnits;      // WMA: packets (the seek table count)

    // Stream source: up to two windows, played in order. A window the mixer
    // has finished is flagged here and released on the main thread.
    struct Window { const uint8_t *data; unsigned size; unsigned offset; int index; } queue[2];
    int queueHead, queueCount;
    char *windows[2];          // what Snd_StreamAcquireWindow handed out, by buffer index
    bool windowDone[2];
    unsigned submitted;        // StreamVoice::bufferQueuedCount

    // Decoded frames not yet consumed.
    int16_t stage[NX_STAGE_FRAMES * 2];
    unsigned stageFrames, stagePos;

    // Resampler.
    float cur[2], next[2];
    float frac;
    bool primed;

    // Set by SD_UpdateVoice.
    float gain[2][2];          // [input channel][L, R]
    float pitch;
    uint64_t samplesPlayed;
};

NxVoice s_voice[SND_MAX_VOICES];
std::recursive_mutex s_lock;
BinkAudioQueue *s_cinematicAudio;
// CUTEXIT245 logging only: cinematic audio timeline state.
std::atomic<unsigned> s_cineAttach245{0}, s_cineDetach245{0};
std::atomic<unsigned> s_cineQueued245{0};
std::atomic<uint64_t> s_cineLastMixNs245{0}, s_cineLastAttachNs245{0},
    s_cineLastDetachNs245{0};

// A WMA decoder per voice slot, kept across sounds (flushed when the next one
// has the same rate and channels) and apart from NxVoice, which is cleared on
// every start. xWMA is a run of fixed-size packets (the asset's seek table
// counts them) of WMA v2 with no extradata; FFmpeg's own xWMA demuxer fills
// in the same six bytes. Packets are copied to a padded buffer because the
// decoder reads up to AV_INPUT_BUFFER_PADDING_SIZE past the end.
struct NxWma {
    AVCodecContext *ctx;
    AVFrame *frame;
    AVPacket *packet;
    unsigned rate, channels;
    bool draining;
    unsigned frameLeft;   // samples of d.frame not yet handed to the stage
    alignas(16) uint8_t scratch[NX_WMA_BLOCK_STEREO + AV_INPUT_BUFFER_PADDING_SIZE];
};
NxWma s_wma[SND_MAX_VOICES];

unsigned s_nEnded, s_nCut;
unsigned s_nWmaErrors;   // decode errors (the sound goes on with the next packet)
unsigned s_nLoopStops;

// iOS output: AudioUnit (RemoteIO) + a lock-free single-producer /
// single-consumer ring buffer. The mixer thread produces, the AudioUnit
// render callback consumes. No locks in the callback.
pthread_t s_thread;
bool s_threadRunning;
std::atomic<bool> s_quit{false};
AudioUnit s_audioUnit = nullptr;
uint64_t s_outputSubmitted;   // frames the mixer has written to the ring
std::atomic<uint64_t> s_framesPlayed{0};  // frames the callback has consumed

constexpr size_t kRingFrames = 8192;      // ~170 ms at 48 kHz
int16_t s_ring[kRingFrames * 2];
std::atomic<size_t> s_ringRead{0};
std::atomic<size_t> s_ringWrite{0};
float s_mix[NX_MIX_FRAMES * 2];

// For the periodic report.
unsigned s_nStartPcm, s_nStartAdpcm, s_nStartWma, s_nRefusedWma, s_nRefusedOther, s_nStarved;
unsigned s_peakRunning;
uint64_t s_mixTicks, s_reportTick;
char s_lastRefused[64];
// Build 249 item164 snd249: LOGGING ONLY (snd248 undone, repeating
// unchanged). Counters only; no audio behaviour change.
unsigned s_snd249Starts, s_snd249RepeatStarts, s_snd249StreamStarts, s_snd249LoopStarts;
unsigned s_snd249QueuedZeroStops, s_snd249VoiceStops, s_snd249LoopVoiceStops;
std::atomic<unsigned> s_snd249UnderrunEvents{0};
std::atomic<uint64_t> s_snd249UnderrunFrames{0};
unsigned s_snd249RingFullWaits;
char s_snd249LastAlias[64]; uint64_t s_snd249LastAliasNs;
char s_snd249RepeatAlias[64]; unsigned s_snd249RepeatAliasCount;

// Diagnostics getter for the in-app diag tool (ios_diag.mm): reports
// whether the AudioUnit is actually consuming frames (audible) vs merely
// initialised, what the mixer has submitted, how full the ring is, and
// how often the mixer starved. C linkage so the Obj-C++ diag module can
// call it.
extern "C" void IOS_SndDiag(int *audioUnitUp, uint64_t *played,
                            uint64_t *submitted, size_t *ringUsed,
                            unsigned *starved) {
    if (audioUnitUp) *audioUnitUp = (s_audioUnit != nullptr) ? 1 : 0;
    if (played) *played = s_framesPlayed.load(std::memory_order_relaxed);
    if (submitted) *submitted = s_outputSubmitted;
    if (ringUsed) {
        size_t w = s_ringWrite.load(std::memory_order_relaxed);
        size_t r = s_ringRead.load(std::memory_order_acquire);
        size_t used = (w >= r) ? (w - r) : 0;
        if (used > kRingFrames) used = kRingFrames;
        *ringUsed = used;
    }
    if (starved) *starved = s_nStarved;
}

// Build Q (L4): resume audio after background/foreground or an interruption.
// The AudioUnit is started exactly once in startOutput() and stopped only in
// SD_Shutdown(), which nothing calls on background/foreground — so if iOS
// suspends/deactivates the session while backgrounded (or on interruption),
// the unit never restarts and there is no sound after resume. Restart it
// here and drop the stale ring audio (the mixer thread just goes stale
// otherwise). Called from applicationWillEnterForeground: /
// applicationDidBecomeActive: (ios_main.mm) and from the AVAudioSession
// interruption-ended observer (also ios_main.mm — this file is pure C++
// and cannot use AVAudioSession directly).
extern "C" void IOS_SndResume(void) {
    if (!s_audioUnit)
        return;
    OSStatus err = AudioOutputUnitStart(s_audioUnit);
    // Drop stale ring audio so the resumed unit does not play old frames.
    s_ringRead.store(0, std::memory_order_relaxed);
    s_ringWrite.store(0, std::memory_order_relaxed);
    int unitUp = 0;
    uint64_t played = 0, submitted = 0;
    size_t ringUsed = 0;
    unsigned starved = 0;
    IOS_SndDiag(&unitUp, &played, &submitted, &ringUsed, &starved);
    IOS_DiagNote("lifecycle: audio resume unit=%d started=%d played=%llu submitted=%llu ring=%zu/8192 starved=%u",
                 unitUp, (err == noErr) ? 1 : 0,
                 (unsigned long long)played, (unsigned long long)submitted,
                 ringUsed, starved);
    printf("[ios-snd] audio resume unit=%d started=%d played=%llu\n",
           unitUp, (err == noErr) ? 1 : 0, (unsigned long long)played);
    fflush(stdout);
}

// Build R (sndpause): stop the AudioUnit so no sound plays while the
// Notification Center / Control Center is open (resignActive) or the app
// is backgrounded. The game's audio session is a playback session, so
// the silent switch does NOT mute it — stopping the unit is the only
// way to silence it. Paired with IOS_SndResume on becomeActive /
// foreground. Safe to call when already stopped (no-op).
extern "C" void IOS_SndPause(void) {
    if (!s_audioUnit)
        return;
    OSStatus err = AudioOutputUnitStop(s_audioUnit);
    IOS_DiagNote("lifecycle: audio pause unit=1 stopped=%d", (err == noErr) ? 1 : 0);
    printf("[ios-snd] audio pause stopped=%d\n", (err == noErr) ? 1 : 0);
    fflush(stdout);
}

// The engine re-enters the driver (SD_UpdateVoice -> SND_StopVoice ->
// SD_StopVoice), so the lock must be recursive.
struct Lock {
    Lock() { s_lock.lock(); }
    ~Lock() { s_lock.unlock(); }
};

// Monotonic nanoseconds (mach_absolute_time, converted once).
uint64_t iosNowNs()
{
    static mach_timebase_info_data_t tb = {0, 0};
    if (!tb.denom)
        mach_timebase_info(&tb);
    return mach_absolute_time() * tb.numer / tb.denom;
}

// ---------------------------------------------------------------------------
// MS-ADPCM
// ---------------------------------------------------------------------------
const int kAdaptCoeff1[7] = { 256, 512, 0, 192, 240, 460, 392 };
const int kAdaptCoeff2[7] = { 0, -256, 0, 64, 0, -208, -232 };
const int kAdaptation[16] = { 230, 230, 230, 230, 307, 409, 512, 614,
                              768, 614, 512, 409, 307, 230, 230, 230 };

inline int16_t clamp16(int v)
{
    return (int16_t)(v < -32768 ? -32768 : v > 32767 ? 32767 : v);
}

// One block of `channels` interleaved channels into `out` (interleaved).
// Returns the frames decoded (up to 512).
unsigned decodeAdpcmBlock(const uint8_t *in, unsigned channels, int16_t *out)
{
    int pred[2], delta[2], s1[2], s2[2];
    const uint8_t *p = in;
    for (unsigned c = 0; c < channels; ++c)
        pred[c] = p[c] < 7 ? p[c] : 0;
    p += channels;
    for (unsigned c = 0; c < channels; ++c, p += 2)
        delta[c] = (int16_t)(p[0] | (p[1] << 8));
    for (unsigned c = 0; c < channels; ++c, p += 2)
        s1[c] = (int16_t)(p[0] | (p[1] << 8));
    for (unsigned c = 0; c < channels; ++c, p += 2)
        s2[c] = (int16_t)(p[0] | (p[1] << 8));

    // The two header samples come out oldest first.
    for (unsigned c = 0; c < channels; ++c) {
        out[c] = (int16_t)s2[c];
        out[channels + c] = (int16_t)s1[c];
    }
    unsigned frames = 2;
    unsigned nibbles = (NX_ADPCM_BLOCK_BYTES - 7) * 2 * channels;
    unsigned c = 0;
    int16_t *o = out + 2 * channels;
    for (unsigned n = 0; n < nibbles; ++n) {
        int byte = p[n >> 1];
        int nib = (n & 1) ? (byte & 0x0F) : (byte >> 4);
        int signedNib = nib >= 8 ? nib - 16 : nib;
        int predicted = (s1[c] * kAdaptCoeff1[pred[c]] + s2[c] * kAdaptCoeff2[pred[c]]) >> 8;
        int sample = clamp16(predicted + signedNib * delta[c]);
        s2[c] = s1[c];
        s1[c] = sample;
        delta[c] = (delta[c] * kAdaptation[nib]) >> 8;
        if (delta[c] < 16)
            delta[c] = 16;
        *o++ = (int16_t)sample;
        if (++c == channels) {
            c = 0;
            ++frames;
        }
    }
    return frames;
}

unsigned blockBytes(const NxVoice &v)
{
    return NX_ADPCM_BLOCK_BYTES * v.channels;
}

// ---------------------------------------------------------------------------
// Sources: refill the stage with the next decoded frames. False when nothing
// is available (the end of an in-memory sound, or a stream starving).
// ---------------------------------------------------------------------------
// WMA: the next decoded frame into the stage, feeding packets as the decoder
// asks. A looping sound restarts at packet 0 with the decoder flushed; a
// one-shot drains the decoder and ends.
bool refillWma(NxVoice &v)
{
    NxWma &d = s_wma[&v - s_voice];
    if (!d.ctx)
        return false;
    const unsigned blockAlign = v.channels > 1 ? NX_WMA_BLOCK_STEREO : NX_WMA_BLOCK_MONO;
    const unsigned packets = v.dataSize / blockAlign < v.totalUnits ? v.dataSize / blockAlign : v.totalUnits;
    for (int guard = 0; guard < 64; ++guard) {
        // A decoded frame is a whole superframe -- with the bit reservoir about
        // one packet, ~10000 samples for the zombie vocals -- so it is handed
        // out a stage at a time. Keeping only the first 4096 samples of each
        // skipped the rest of the packet: sounds ran fast and short.
        if (d.frameLeft) {
            unsigned n = d.frameLeft < NX_STAGE_FRAMES ? d.frameLeft : NX_STAGE_FRAMES;
            const unsigned at = (unsigned)d.frame->nb_samples - d.frameLeft;
            const bool planar = d.frame->format == AV_SAMPLE_FMT_FLTP;
            for (unsigned c = 0; c < v.channels; ++c) {
                const float *src = (const float *)d.frame->extended_data[planar ? c : 0];
                for (unsigned i = 0; i < n; ++i) {
                    float s = planar ? src[at + i] : src[(at + i) * v.channels + c];
                    v.stage[i * v.channels + c] = clamp16((int)(s * 32767.0f));
                }
            }
            d.frameLeft -= n;
            if (!d.frameLeft)
                av_frame_unref(d.frame);
            v.stageFrames = n;
            v.stagePos = 0;
            return true;
        }
        int r = avcodec_receive_frame(d.ctx, d.frame);
        if (r == 0) {
            d.frameLeft = d.frame->nb_samples > 0 ? (unsigned)d.frame->nb_samples : 0;
            if (!d.frameLeft)
                av_frame_unref(d.frame);
            continue;
        }
        if (r == AVERROR_EOF)
            return false;   // drained
        if (r != AVERROR(EAGAIN))
            ++s_nWmaErrors;   // a packet it could not decode: go on with the next one
        if (v.nextUnit >= packets) {
            if (v.looping && packets) {
                avcodec_flush_buffers(d.ctx);
                d.draining = false;
                v.nextUnit = 0;
                continue;
            }
            if (d.draining)
                return false;
            d.draining = true;
            avcodec_send_packet(d.ctx, nullptr);
            continue;
        }
        memcpy(d.scratch, v.data + v.nextUnit * blockAlign, blockAlign);
        memset(d.scratch + blockAlign, 0, AV_INPUT_BUFFER_PADDING_SIZE);
        ++v.nextUnit;
        d.packet->data = d.scratch;
        d.packet->size = (int)blockAlign;
        avcodec_send_packet(d.ctx, d.packet);   // a packet it refuses is skipped
    }
    return false;
}

bool refillRam(NxVoice &v)
{
    if (v.format == SND_ASSET_FORMAT_WMA) {
        // The decoder pads the tail: stop at the asset's frame count.
        if (!v.looping && v.totalFrames && v.framesOut >= v.totalFrames)
            return false;
        return refillWma(v);
    }
    for (int attempt = 0; attempt < 2; ++attempt) {
        if (v.format == SND_ASSET_FORMAT_MSADPCM) {
            unsigned bb = blockBytes(v);
            unsigned first = v.nextUnit * NX_ADPCM_BLOCK_FRAMES;
            if (first < v.totalFrames && (v.nextUnit + 1) * bb <= v.dataSize) {
                unsigned frames = decodeAdpcmBlock(v.data + v.nextUnit * bb, v.channels, v.stage);
                if (frames > v.totalFrames - first)
                    frames = v.totalFrames - first;
                ++v.nextUnit;
                v.stageFrames = frames;
                v.stagePos = 0;
                return frames != 0;
            }
        } else {
            unsigned frameBytes = 2 * v.channels;
            unsigned avail = v.dataSize / frameBytes;
            if (avail > v.totalFrames)
                avail = v.totalFrames;
            if (v.nextUnit < avail) {
                unsigned frames = avail - v.nextUnit;
                if (frames > NX_STAGE_FRAMES)
                    frames = NX_STAGE_FRAMES;
                memcpy(v.stage, v.data + v.nextUnit * frameBytes, frames * frameBytes);
                v.nextUnit += frames;
                v.stageFrames = frames;
                v.stagePos = 0;
                return true;
            }
        }
        if (!v.looping)
            return false;
        v.nextUnit = 0;   // wrap once, then give up if still empty
    }
    return false;
}

void finishWindow(NxVoice &v)
{
    NxVoice::Window &w = v.queue[v.queueHead];
    v.windowDone[w.index] = true;
    v.queueHead = (v.queueHead + 1) % 2;
    --v.queueCount;
}

bool refillStream(NxVoice &v)
{
    if (!v.looping && v.totalFrames && v.framesOut >= v.totalFrames) {
        while (v.queueCount)
            finishWindow(v);
        return false;
    }
    while (v.queueCount) {
        NxVoice::Window &w = v.queue[v.queueHead];
        unsigned left = w.size - w.offset;
        if (v.format == SND_ASSET_FORMAT_MSADPCM) {
            unsigned bb = blockBytes(v);
            if (left >= bb) {
                v.stageFrames = decodeAdpcmBlock(w.data + w.offset, v.channels, v.stage);
                w.offset += bb;
                v.stagePos = 0;
                return true;
            }
        } else {
            unsigned frameBytes = 2 * v.channels;
            unsigned frames = left / frameBytes;
            if (frames) {
                if (frames > NX_STAGE_FRAMES)
                    frames = NX_STAGE_FRAMES;
                memcpy(v.stage, w.data + w.offset, frames * frameBytes);
                w.offset += frames * frameBytes;
                v.stageFrames = frames;
                v.stagePos = 0;
                return true;
            }
        }
        finishWindow(v);
    }
    return false;
}

bool readFrame(NxVoice &v, float out[2])
{
    if (v.stagePos >= v.stageFrames) {
        bool ok = v.stream ? refillStream(v) : refillRam(v);
        if (!ok || !v.stageFrames)
            return false;
    }
    const int16_t *f = v.stage + v.stagePos * v.channels;
    out[0] = f[0] * (1.0f / 32768.0f);
    out[1] = v.channels > 1 ? f[1] * (1.0f / 32768.0f) : out[0];
    ++v.stagePos;
    ++v.framesOut;
    return true;
}

// Mixes one running voice into s_mix.
void mixVoice(NxVoice &v)
{
    const float step = (float)v.rate * v.pitch / (float)NX_SND_RATE;
    if (!v.primed) {
        if (!readFrame(v, v.cur)) {
            if (!v.stream)
                v.finished = true;
            else
                ++s_nStarved;
            return;
        }
        if (!readFrame(v, v.next)) {
            v.next[0] = v.cur[0];
            v.next[1] = v.cur[1];
        }
        v.frac = 0.0f;
        v.primed = true;
    }
    const float g00 = v.gain[0][0], g01 = v.gain[0][1];
    const float g10 = v.gain[1][0], g11 = v.gain[1][1];
    const bool stereo = v.channels > 1;
    unsigned i = 0;
    for (; i < NX_MIX_FRAMES; ++i) {
        float a = v.cur[0] + (v.next[0] - v.cur[0]) * v.frac;
        if (stereo) {
            float b = v.cur[1] + (v.next[1] - v.cur[1]) * v.frac;
            s_mix[2 * i]     += a * g00 + b * g10;
            s_mix[2 * i + 1] += a * g01 + b * g11;
        } else {
            s_mix[2 * i]     += a * g00;
            s_mix[2 * i + 1] += a * g01;
        }
        v.frac += step;
        bool dry = false;
        while (v.frac >= 1.0f) {
            v.frac -= 1.0f;
            v.cur[0] = v.next[0];
            v.cur[1] = v.next[1];
            if (!readFrame(v, v.next)) {
                dry = true;
                break;
            }
        }
        if (dry) {
            ++i;
            // An in-memory sound has ended; a stream waits for its next window.
            if (!v.stream)
                v.finished = true;
            else
                ++s_nStarved;
            v.primed = false;
            break;
        }
    }
    v.samplesPlayed += i;
}

void mixInto(int16_t *out)
{
    uint64_t t0 = iosNowNs();
    memset(s_mix, 0, sizeof(s_mix));
    unsigned running = 0;
    {
        Lock lock;
        for (NxVoice &v : s_voice) {
            if (!v.active || !v.running || v.finished)
                continue;
            ++running;
            mixVoice(v);
        }
        if (s_cinematicAudio && Sys_BinkHasFocus())
        {
            unsigned queued = (NX_OUT_BUFFERS - 1) * NX_MIX_FRAMES;
            const uint64_t played = s_framesPlayed.load(std::memory_order_relaxed);
            const uint64_t pending = s_outputSubmitted > played ? s_outputSubmitted - played : 0;
            if (pending <= NX_OUT_BUFFERS * NX_MIX_FRAMES)
                queued = unsigned(pending);
            s_cinematicAudio->mix(s_mix, NX_MIX_FRAMES, queued, Sys_BinkTimeUs());
            s_cineQueued245.store(queued, std::memory_order_relaxed);
            s_cineLastMixNs245.store(iosNowNs(), std::memory_order_relaxed);
        }
    }
    if (running > s_peakRunning)
        s_peakRunning = running;
    for (unsigned i = 0; i < NX_MIX_FRAMES * 2; ++i)
        out[i] = clamp16((int)(s_mix[i] * 32767.0f));
    s_mixTicks += iosNowNs() - t0;
}

// Ring buffer: single producer (mixer thread) / single consumer (the
// AudioUnit render callback). Indices only grow; the used count is
// (write - read), so wraparound is harmless.
size_t ringWrite(const int16_t *src, size_t frames)
{
    const size_t w = s_ringWrite.load(std::memory_order_relaxed);
    const size_t r = s_ringRead.load(std::memory_order_acquire);
    const size_t free = kRingFrames - (w - r);
    const size_t n = frames < free ? frames : free;
    for (size_t i = 0; i < n; ++i) {
        const size_t idx = (w + i) % kRingFrames;
        s_ring[idx * 2] = src[i * 2];
        s_ring[idx * 2 + 1] = src[i * 2 + 1];
    }
    s_ringWrite.store(w + n, std::memory_order_release);
    return n;
}

size_t ringRead(int16_t *dst, size_t frames)
{
    const size_t r = s_ringRead.load(std::memory_order_relaxed);
    const size_t w = s_ringWrite.load(std::memory_order_acquire);
    const size_t avail = w - r;
    const size_t n = frames < avail ? frames : avail;
    for (size_t i = 0; i < n; ++i) {
        const size_t idx = (r + i) % kRingFrames;
        dst[i * 2] = s_ring[idx * 2];
        dst[i * 2 + 1] = s_ring[idx * 2 + 1];
    }
    s_ringRead.store(r + n, std::memory_order_release);
    return n;
}

// AudioUnit render callback: runs on a realtime thread, so it only copies
// from the ring (silence when empty) and never blocks or allocates.
OSStatus renderCallback(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                        UInt32, UInt32 inNumberFrames, AudioBufferList *ioData)
{
    int16_t *out = (int16_t *)ioData->mBuffers[0].mData;
    const size_t got = ringRead(out, inNumberFrames);
    if (got < inNumberFrames) {
        s_snd249UnderrunEvents.fetch_add(1, std::memory_order_relaxed);
        s_snd249UnderrunFrames.fetch_add(inNumberFrames - got, std::memory_order_relaxed);
    }
    if (got < inNumberFrames)
        memset(out + got * 2, 0, (inNumberFrames - got) * 2 * sizeof(int16_t));
    s_framesPlayed.fetch_add(inNumberFrames, std::memory_order_relaxed);
    return noErr;
}

void *mixerThread(void *)
{
    int16_t tmp[NX_MIX_FRAMES * 2];
    while (!s_quit.load(std::memory_order_relaxed)) {
        mixInto(tmp);
        size_t written = 0;
        while (written < NX_MIX_FRAMES && !s_quit.load(std::memory_order_relaxed)) {
            written += ringWrite(tmp + written * 2, NX_MIX_FRAMES - written);
            if (written < NX_MIX_FRAMES) {
                ++s_snd249RingFullWaits; // snd249 logging only
                usleep(1000);
            }
        }
        s_outputSubmitted += NX_MIX_FRAMES;
    }
    return nullptr;
}

bool startOutput()
{
    AudioComponentDescription desc = {};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;
    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (!comp)
        return false;
    if (AudioComponentInstanceNew(comp, &s_audioUnit) != noErr)
        return false;
    AudioStreamBasicDescription fmt = {};
    fmt.mSampleRate = NX_SND_RATE;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;
    if (AudioUnitSetProperty(s_audioUnit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)) != noErr) {
        AudioComponentInstanceDispose(s_audioUnit);
        s_audioUnit = nullptr;
        return false;
    }
    AURenderCallbackStruct cb = {};
    cb.inputProc = renderCallback;
    cb.inputProcRefCon = nullptr;
    if (AudioUnitSetProperty(s_audioUnit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr) {
        AudioComponentInstanceDispose(s_audioUnit);
        s_audioUnit = nullptr;
        return false;
    }
    if (AudioUnitInitialize(s_audioUnit) != noErr) {
        AudioComponentInstanceDispose(s_audioUnit);
        s_audioUnit = nullptr;
        return false;
    }
    s_outputSubmitted = 0;
    s_framesPlayed.store(0, std::memory_order_relaxed);
    s_quit.store(false, std::memory_order_relaxed);
    if (pthread_create(&s_thread, nullptr, mixerThread, nullptr) != 0) {
        AudioUnitUninitialize(s_audioUnit);
        AudioComponentInstanceDispose(s_audioUnit);
        s_audioUnit = nullptr;
        return false;
    }
    if (AudioOutputUnitStart(s_audioUnit) != noErr) {
        s_quit.store(true, std::memory_order_relaxed);
        pthread_join(s_thread, nullptr);
        AudioUnitUninitialize(s_audioUnit);
        AudioComponentInstanceDispose(s_audioUnit);
        s_audioUnit = nullptr;
        return false;
    }
    s_threadRunning = true;
    return true;
}

// ---------------------------------------------------------------------------
// The engine side, after snd_driver_xaudio2.cpp
// ---------------------------------------------------------------------------
void noteRefused(const snd_alias_t *alias, snd_asset_format format)
{
    if (format == SND_ASSET_FORMAT_WMA)
        ++s_nRefusedWma;
    else
        ++s_nRefusedOther;
    if (alias && alias->name)
        I_strncpyz(s_lastRefused, alias->name, sizeof(s_lastRefused));
}

// iSND_CreateVoice: the voice exists and, for an in-memory sound, holds its
// data. Returns false for a format this driver cannot play.
// The slot's WMA decoder, ready for this sound: reused and flushed when the
// rate and channels match, else made anew. Called with the lock held.
bool openWma(int voiceIndex, const snd_asset *snd)
{
    NxWma &d = s_wma[voiceIndex];
    if (d.ctx && (d.rate != snd->frame_rate || d.channels != snd->channel_count))
        avcodec_free_context(&d.ctx);
    if (!d.ctx) {
        // FFmpeg logs to stderr: "Could not update timestamps for skipped
        // samples" came ~670 times a session (we do not use its timestamps).
        static bool s_avLogQuiet;
        if (!s_avLogQuiet) {
            av_log_set_level(AV_LOG_ERROR);
            s_avLogQuiet = true;
        }
        AVCodecContext *ctx = avcodec_alloc_context3(&ff_wmav2_decoder);
        if (!ctx)
            return false;
        ctx->sample_rate = (int)snd->frame_rate;
        av_channel_layout_default(&ctx->ch_layout, (int)snd->channel_count);
        ctx->bit_rate = 6000 * 8 * (int64_t)snd->channel_count;   // nAvgBytesPerSec in the PC driver
        ctx->block_align = snd->channel_count > 1 ? NX_WMA_BLOCK_STEREO : NX_WMA_BLOCK_MONO;
        ctx->thread_count = 1;
        ctx->extradata = (uint8_t *)av_mallocz(6 + AV_INPUT_BUFFER_PADDING_SIZE);
        if (ctx->extradata) {
            ctx->extradata_size = 6;
            ctx->extradata[4] = 31;   // as FFmpeg's xwma demuxer: exp VLC, bit reservoir, variable blocks
        }
        if (avcodec_open2(ctx, &ff_wmav2_decoder, nullptr) < 0) {
            avcodec_free_context(&ctx);
            return false;
        }
        d.ctx = ctx;
        d.rate = snd->frame_rate;
        d.channels = snd->channel_count;
    } else {
        avcodec_flush_buffers(d.ctx);
    }
    if (!d.frame)
        d.frame = av_frame_alloc();
    if (!d.packet)
        d.packet = av_packet_alloc();
    d.draining = false;
    if (d.frameLeft && d.frame)
        av_frame_unref(d.frame);   // what the slot's previous sound left undelivered
    d.frameLeft = 0;
    return d.frame && d.packet;
}

// alias: the one being started. For an in-memory sound g_snd.voice[i].alias is
// not set yet here (SND_SetVoiceStartInfo comes after).
bool createVoice(int voiceIndex, const snd_alias_t *alias, const snd_asset *snd, bool isLooping)
{
    const bool stream = SND_IsStream(voiceIndex);
    const bool wma = snd->format == SND_ASSET_FORMAT_WMA && !stream && snd->seek_table_count;
    bool ok = (snd->format == SND_ASSET_FORMAT_PCMS16 || snd->format == SND_ASSET_FORMAT_MSADPCM || wma)
           && (snd->channel_count == 1 || snd->channel_count == 2) && snd->frame_rate;
    Lock lock;
    if (ok && wma && !openWma(voiceIndex, snd))
        ok = false;
    if (!ok) {
        noteRefused(alias, snd->format);
        return false;
    }
    NxVoice &v = s_voice[voiceIndex];
    memset(&v, 0, sizeof(v));
    v.totalUnits = wma ? snd->seek_table_count : 0;
    v.active = true;
    v.stream = SND_IsStream(voiceIndex);
    v.looping = isLooping;
    v.format = snd->format;
    v.channels = snd->channel_count;
    v.rate = snd->frame_rate;
    v.totalFrames = snd->frame_count;
    v.pitch = 1.0f;
    if (!v.stream) {
        v.data = (const uint8_t *)snd->data;
        v.dataSize = snd->data_size;
    }
    { // snd249 logging only: same alias restarted quickly = repeat suspect
        ++s_snd249Starts;
        if (v.stream) ++s_snd249StreamStarts;
        if (isLooping) ++s_snd249LoopStarts;
        const char *an249 = (alias && alias->name) ? alias->name : "?";
        uint64_t now249 = iosNowNs();
        if (strcmp(an249, s_snd249LastAlias) == 0 && s_snd249LastAliasNs
            && now249 - s_snd249LastAliasNs < 2000000000ull) {
            ++s_snd249RepeatStarts;
            if (strcmp(an249, s_snd249RepeatAlias) != 0) {
                I_strncpyz(s_snd249RepeatAlias, an249, sizeof(s_snd249RepeatAlias));
                s_snd249RepeatAliasCount = 0;
            }
            ++s_snd249RepeatAliasCount;
        }
        I_strncpyz(s_snd249LastAlias, an249, sizeof(s_snd249LastAlias));
        s_snd249LastAliasNs = now249;
    }
    if (snd->format == SND_ASSET_FORMAT_MSADPCM)
        ++s_nStartAdpcm;
    else if (wma)
        ++s_nStartWma;
    else
        ++s_nStartPcm;
    return true;
}

unsigned buffersQueued(const NxVoice &v)
{
    if (v.stream)
        return (unsigned)v.queueCount;
    return v.finished ? 0 : 1;
}

void releaseDoneWindows(int voiceIndex)
{
    NxVoice &v = s_voice[voiceIndex];
    for (int i = 0; i < 2; ++i) {
        if (v.windowDone[i] && v.windows[i]) {
            char *w = v.windows[i];
            v.windows[i] = nullptr;
            v.windowDone[i] = false;
            Snd_StreamReleaseWindow(voiceIndex, w);
        }
    }
}

void channelError(int voiceIndex)
{
    const snd_alias_t *alias = g_snd.voice[voiceIndex].alias;
    SND_LengthNotify(voiceIndex, 0);
    SND_StopVoice(voiceIndex);
    if (alias && alias->soundFile)
        alias->soundFile->exists = 0;
}

void updateStreamVoice(int voiceIndex)
{
    NxVoice &v = s_voice[voiceIndex];
    releaseDoneWindows(voiceIndex);

    snd_stream_status status = Snd_StreamStatus(voiceIndex);
    if (!status || status == SND_STREAM_STARVING || !Snd_StreamGetHeader(voiceIndex))
        return;
    if (status == SND_STREAM_ERROR) {
        channelError(voiceIndex);
        return;
    }
    if (!v.active) {
        if (status != SND_STREAM_OK)
            return;
        const snd_asset *header = Snd_StreamGetHeader(voiceIndex);
        bool isLooping = (g_snd.voice[voiceIndex].alias->flags & 1) != 0;
        if (!createVoice(voiceIndex, g_snd.voice[voiceIndex].alias, header, isLooping)) {
            channelError(voiceIndex);
            return;
        }
        unsigned lengthMS = (unsigned)(1000ull * header->frame_count / header->frame_rate);
        SND_SetSoundFileVoiceInfo(voiceIndex, header->channel_count, header->frame_rate, lengthMS, 0, SFLS_LOADED);
        SND_UpdateVoice(&g_snd.voice[voiceIndex], 0.0f);
    }
    while (Snd_StreamGetFreeWindows(voiceIndex)) {
        if (v.queueCount >= 2)
            break;
        unsigned size = 0, position = 0;
        char *data = nullptr;
        status = Snd_StreamAcquireWindow(voiceIndex, &size, &position, &data);
        switch (status) {
        case SND_STREAM_OK: {
            int index = (int)(v.submitted % 2);
            ++v.submitted;
            v.windows[index] = data;
            v.windowDone[index] = false;
            NxVoice::Window &w = v.queue[(v.queueHead + v.queueCount) % 2];
            w.data = (const uint8_t *)data;
            w.size = size;
            w.offset = 0;
            w.index = index;
            ++v.queueCount;
            break;
        }
        case SND_STREAM_STARVING:
            return;
        case SND_STREAM_EOF:
            if (!v.queueCount)
                SND_StopVoice(voiceIndex);
            return;
        case SND_STREAM_ERROR:
            channelError(voiceIndex);
            return;
        default:
            return;
        }
    }
}

int startAliasStream(SndStartAliasInfo *startAliasInfo, unsigned int voiceIndex)
{
    const snd_alias_t *alias = startAliasInfo->alias;
    char filename[260];
    SND_AliasGetFileName(alias, filename, 256);
    if (!alias->soundFile->exists) {
        Com_PrintError(1, "Tried to play streamed sound '%s' from alias '%s', but it was not found at load time.\n",
                       filename, alias->name);
        return SND_SetPlaybackIdNotPlayed(voiceIndex);
    }
    unsigned primeSize = 0;
    char *primeData = nullptr;
    if ((alias->flags & 0xC000) >> 14 == 3 && alias->soundFile->u.streamSnd->primeSnd) {
        primeData = alias->soundFile->u.streamSnd->primeSnd->buffer;
        primeSize = alias->soundFile->u.streamSnd->primeSnd->size;
    }
    Snd_StreamOpen(voiceIndex, filename, (alias->flags & 1) != 0, primeSize, primeData);
    SND_SetVoiceStartInfo(voiceIndex, startAliasInfo);
    SND_SetSoundFileVoiceInfo(voiceIndex, 0, 0, 0, 0, SFLS_LOADING);
    SD_UpdateVoice(voiceIndex);
    return g_snd.voice[voiceIndex].alias ? startAliasInfo->playbackId : -1;
}

int startAliasRam(SndStartAliasInfo *startAliasInfo, int voiceIndex)
{
    bool isLooping = (startAliasInfo->alias->flags & 1) != 0;
    const snd_asset *snd = &startAliasInfo->alias->soundFile->u.loadSnd->sound;
    if (!createVoice(voiceIndex, startAliasInfo->alias, snd, isLooping))
        return -1;
    unsigned rate = snd->frame_rate;
    unsigned totalMsec = isLooping ? 0
        : startAliasInfo->startDelay + (unsigned)((double)snd->frame_count * 1000.0 / (double)rate);
    SND_SetSoundFileVoiceInfo(voiceIndex, snd->channel_count, rate, totalMsec, 0, SFLS_LOADED);
    SND_SetVoiceStartInfo(voiceIndex, startAliasInfo);
    return startAliasInfo->playbackId;
}

// SDXA2_UpdateVoiceSends, dry path only, folded to stereo.
void updateGains(int voiceIndex)
{
    const snd_voice_t *voice = &g_snd.voice[voiceIndex];
    NxVoice &v = s_voice[voiceIndex];
    unsigned in = voice->pan.input_channel_count;
    unsigned outs = voice->pan.output_channel_count;
    if (in > 2)
        in = 2;
    float gain[2][2] = {};
    for (unsigned j = 0; j < in; ++j) {
        if (outs >= 2) {
            gain[j][0] = (float)Snd_SpeakerMapGetVolume(&voice->pan, j, 0) * voice->dryLevel;
            gain[j][1] = (float)Snd_SpeakerMapGetVolume(&voice->pan, j, 1) * voice->dryLevel;
        } else {
            gain[j][0] = gain[j][1] = (float)Snd_SpeakerMapGetVolume(&voice->pan, j, 0) * voice->dryLevel;
        }
    }
    memcpy(v.gain, gain, sizeof(gain));
}

void report()
{
    uint64_t now = iosNowNs();
    if (!s_reportTick) {
        s_reportTick = now;
        return;
    }
    uint64_t elapsed = now - s_reportTick;
    if (elapsed < 10000000000ull)
        return;
    const bool telemetry = NxProf_Enabled();
    if (telemetry) {
        printf("[ios-snd] 10 s: started %u pcm, %u adpcm, %u wma; refused %u wma, %u other%s%s%s; "
               "peak %u playing; %u starved; mixer %.1f ms/s\n",
               s_nStartPcm, s_nStartAdpcm, s_nStartWma, s_nRefusedWma, s_nRefusedOther,
               s_lastRefused[0] ? " (last '" : "", s_lastRefused, s_lastRefused[0] ? "')" : "",
               s_peakRunning, s_nStarved,
               s_mixTicks / 1e6 / (elapsed / 1e9));
        printf("[ios-snd]   one-shots: %u played to their end, %u stopped early by the engine\n",
               s_nEnded, s_nCut);
    } else if (s_nRefusedWma || s_nRefusedOther || s_nStarved) {
        printf("[ios-snd] warning: refused %u wma, %u other; %u starved%s%s%s\n",
               s_nRefusedWma, s_nRefusedOther, s_nStarved,
               s_lastRefused[0] ? " (last '" : "", s_lastRefused, s_lastRefused[0] ? "')" : "");
    }
    { unsigned ue249 = s_snd249UnderrunEvents.exchange(0, std::memory_order_relaxed);
      uint64_t uf249 = s_snd249UnderrunFrames.exchange(0, std::memory_order_relaxed);
      if (s_snd249Starts || ue249 || s_snd249RingFullWaits || s_snd249QueuedZeroStops) {
        IOS_DiagNote("snd249: starts=%u repeatStarts2s=%u repeatAlias=%s repeatAliasCount=%u streamStarts=%u loopStarts=%u queuedZeroStops=%u voiceStops=%u loopVoiceStops=%u underrunEvents=%u underrunFrames=%llu ringFullWaits=%u starved=%u loggingOnly=1 fix=0 build=249",
            s_snd249Starts, s_snd249RepeatStarts,
            s_snd249RepeatAlias[0] ? s_snd249RepeatAlias : "none", s_snd249RepeatAliasCount,
            s_snd249StreamStarts, s_snd249LoopStarts, s_snd249QueuedZeroStops,
            s_snd249VoiceStops, s_snd249LoopVoiceStops, ue249,
            (unsigned long long)uf249, s_snd249RingFullWaits, s_nStarved);
        printf("[ios-snd] snd249 starts=%u repeat2s=%u alias=%s queuedZeroStops=%u underrun=%u/%llu ringFullWaits=%u loggingOnly=1\n",
            s_snd249Starts, s_snd249RepeatStarts,
            s_snd249RepeatAlias[0] ? s_snd249RepeatAlias : "none",
            s_snd249QueuedZeroStops, ue249, (unsigned long long)uf249, s_snd249RingFullWaits);
        fflush(stdout);
      }
      s_snd249Starts = s_snd249RepeatStarts = s_snd249StreamStarts = s_snd249LoopStarts = 0;
      s_snd249QueuedZeroStops = s_snd249VoiceStops = s_snd249LoopVoiceStops = 0;
      s_snd249RingFullWaits = 0; s_snd249RepeatAlias[0] = 0; s_snd249RepeatAliasCount = 0;
    }
    s_nStartPcm = s_nStartAdpcm = s_nStartWma = s_nRefusedWma = s_nRefusedOther = s_nStarved = 0;
    s_nEnded = s_nCut = 0;
    if (telemetry || s_nWmaErrors)
        printf("[ios-snd]   wma decode errors: %u\n", s_nWmaErrors);
    s_nWmaErrors = 0;
    if (telemetry)
        printf("[ios-snd]   looping voices stopped: %u\n", s_nLoopStops);
    s_nLoopStops = 0;
    s_peakRunning = 0;
    s_mixTicks = 0;
    s_lastRefused[0] = 0;
    s_reportTick = now;
}

} // namespace

bool Snd_AttachCinematicAudio(BinkAudioQueue *audio)
{
    if (!s_threadRunning)
        return false;
    Lock lock;
    if (s_cinematicAudio)
        return false;
    s_cinematicAudio = audio;
    s_cineAttach245.fetch_add(1, std::memory_order_relaxed);
    s_cineLastAttachNs245.store(iosNowNs(), std::memory_order_relaxed);
    return true;
}

void Snd_DetachCinematicAudio(BinkAudioQueue *audio)
{
    Lock lock;
    if (s_cinematicAudio == audio) {
        s_cinematicAudio = nullptr;
        s_cineDetach245.fetch_add(1, std::memory_order_relaxed);
        s_cineLastDetachNs245.store(iosNowNs(), std::memory_order_relaxed);
    }
}

extern "C" void IOS_CineAudio245(int *attached, unsigned *queued,
                                 double *mixAgeSec, unsigned *attachCount,
                                 unsigned *detachCount) {
    uint64_t now = iosNowNs();
    if (attached) *attached = s_cinematicAudio ? 1 : 0;
    if (queued) *queued = s_cineQueued245.load(std::memory_order_relaxed);
    uint64_t lm = s_cineLastMixNs245.load(std::memory_order_relaxed);
    if (mixAgeSec) *mixAgeSec = lm ? (now - lm) / 1e9 : -1;
    if (attachCount) *attachCount = s_cineAttach245.load(std::memory_order_relaxed);
    if (detachCount) *detachCount = s_cineDetach245.load(std::memory_order_relaxed);
}

extern "C++" {

bool __cdecl SD_Xaudio2CanInit()
{
    return true;
}

char __cdecl SD_Init()
{
    memset(s_voice, 0, sizeof(s_voice));

    // SND_InitMasterVoice: the engine pans for the speakers the device has.
    Snd_SetConfigStringsBySpeakerCount(2);
    for (unsigned index = 0; index < SND_GetSpeakerConfigCount(); ++index) {
        if (Snd_GetSpeakerConfig(index)->speakerCount == 2) {
            Dvar_SetInt((dvar_s *)snd_speakerConfiguration, index);
            break;
        }
    }

    bool out = startOutput();
    printf("[ios-snd] %s\n", out ? "AudioUnit up: 48 kHz stereo, software mixer running"
                                : "AudioUnit failed to start; sound stays silent");
    return 1;   // see the note at the top: must succeed regardless
}

void SD_Shutdown()
{
    if (s_threadRunning) {
        s_quit.store(true, std::memory_order_relaxed);
        pthread_join(s_thread, nullptr);
        s_threadRunning = false;
        if (s_audioUnit) {
            AudioOutputUnitStop(s_audioUnit);
            AudioUnitUninitialize(s_audioUnit);
            AudioComponentInstanceDispose(s_audioUnit);
            s_audioUnit = nullptr;
        }
    }
}

void __cdecl SD_TruncateAudioDeviceNames(Font_s *, float, int) {}

int __cdecl SD_StartAlias(SndStartAliasInfo *startAliasInfo, unsigned int voice)
{
    if (SND_IsStream(voice))
        return startAliasStream(startAliasInfo, voice);
    return startAliasRam(startAliasInfo, (int)voice);
}

void __cdecl SD_StopVoice(int voiceIndex)
{
    Lock lock;
    NxVoice &v = s_voice[voiceIndex];
    if (v.active) { ++s_snd249VoiceStops; if (v.looping) ++s_snd249LoopVoiceStops; }
    if (v.active && v.looping) {
        ++s_nLoopStops;
    }
    if (v.active) {
        // Ended: the driver ran out of sound. Cut: the engine stopped it early.
        if (v.finished || (v.stream && !v.queueCount))
            ++s_nEnded;
        else if (!v.looping) {
            ++s_nCut;
        }
    }
    v.active = false;
    v.running = false;
    if (SND_IsStream(voiceIndex)) {
        for (int i = 0; i < 2; ++i) {
            if (v.windows[i]) {
                char *w = v.windows[i];
                v.windows[i] = nullptr;
                Snd_StreamReleaseWindow(voiceIndex, w);
            }
            v.windowDone[i] = false;
        }
        v.queueCount = 0;
        if (Snd_StreamStatus(voiceIndex))
            Snd_StreamClose(voiceIndex);
    }
}

void __cdecl SD_UpdateVoice(unsigned int voiceIndex)
{
    Lock lock;
    if (SND_IsStream(voiceIndex)) {
        updateStreamVoice((int)voiceIndex);
        if (!g_snd.voiceAliasHash[voiceIndex])
            return;   // stopped while updating
    }
    snd_voice_t *voice = &g_snd.voice[voiceIndex];
    if (voice->soundFileInfo.loadingState == SFLS_LOADING)
        return;
    NxVoice &v = s_voice[voiceIndex];
    if (!v.active)
        return;
    updateGains((int)voiceIndex);
    unsigned queued = buffersQueued(v);
    if (!voice->startDelay && !v.samplesPlayed && queued && !voice->paused)
        v.running = true;
    if (queued)
        v.pitch = (float)SND_GetPitch(voice);
    else {
        ++s_snd249QueuedZeroStops; // snd249 logging only, stop unchanged
        SND_StopVoice((int)voiceIndex);
    }
}

void __cdecl SD_PreUpdate()
{
    report();
}

void __cdecl SD_PauseVoice(int voiceIndex)
{
    Lock lock;
    g_snd.voice[voiceIndex].paused = 1;
    if (g_snd.voice[voiceIndex].soundFileInfo.loadingState != SFLS_LOADING)
        s_voice[voiceIndex].running = false;
}

void __cdecl SD_UnpauseVoice(int voiceIndex)
{
    Lock lock;
    if (g_snd.voice[voiceIndex].soundFileInfo.loadingState != SFLS_LOADING)
        s_voice[voiceIndex].running = true;
}

} // extern "C++"
