// audsave270.h — build 270 log-system tools, LOGGING ONLY.
// aud270: true audio-output accounting. The old played counter adds
// every requested frame even when the ring was empty and silence was
// emitted, so it cannot prove audible output or name underruns.
// save270: checkpoint/zombie-save write timeline (counts, bytes,
// durations, age of last write) so a frame spike window can be
// correlated with / cleared of save writes. Descriptive only.
#ifndef BAZOMBA_AUDSAVE270_H
#define BAZOMBA_AUDSAVE270_H
#include <cstdint>

struct Aud270Sample {
    uint64_t callbacks = 0, requested = 0, got = 0, silence = 0;
    uint64_t underruns = 0, maxShortfall = 0;
    uint64_t mixerWaits = 0, submitted = 0, played = 0;
    uint64_t ringUsed = 0;
    int unitUp = 0;
};
struct Aud270Delta {
    int havePrev = 0, reset = 0;
    uint64_t dCallbacks = 0, dRequested = 0, dGot = 0, dSilence = 0;
    uint64_t dUnderruns = 0, dMixerWaits = 0, dSubmitted = 0, dPlayed = 0;
    double silencePct = 0, underrunPct = 0, gotPct = 0;
    double expectedFrames = 0, playedVsExpectedPct = 0, ringMs = 0;
    const char *shape = "no-prev";
};
static inline uint64_t Aud270Sub(uint64_t cur, uint64_t prev, int *reset) {
    if (cur >= prev) return cur - prev;
    *reset = 1; return cur; // counter restarted: count what exists
}
static inline Aud270Delta Aud270Compute(const Aud270Sample *prev,
                                        const Aud270Sample &cur,
                                        double dtSec) {
    Aud270Delta d;
    d.ringMs = (double)cur.ringUsed * 1000.0 / 48000.0;
    if (!prev) return d;
    d.havePrev = 1;
    d.dCallbacks = Aud270Sub(cur.callbacks, prev->callbacks, &d.reset);
    d.dRequested = Aud270Sub(cur.requested, prev->requested, &d.reset);
    d.dGot = Aud270Sub(cur.got, prev->got, &d.reset);
    d.dSilence = Aud270Sub(cur.silence, prev->silence, &d.reset);
    d.dUnderruns = Aud270Sub(cur.underruns, prev->underruns, &d.reset);
    d.dMixerWaits = Aud270Sub(cur.mixerWaits, prev->mixerWaits, &d.reset);
    d.dSubmitted = Aud270Sub(cur.submitted, prev->submitted, &d.reset);
    d.dPlayed = Aud270Sub(cur.played, prev->played, &d.reset);
    if (d.dRequested) {
        d.silencePct = 100.0 * (double)d.dSilence / (double)d.dRequested;
        d.gotPct = 100.0 * (double)d.dGot / (double)d.dRequested;
    }
    if (d.dCallbacks)
        d.underrunPct = 100.0 * (double)d.dUnderruns / (double)d.dCallbacks;
    if (dtSec > 0) {
        d.expectedFrames = 48000.0 * dtSec;
        d.playedVsExpectedPct =
            100.0 * (double)d.dPlayed / d.expectedFrames;
    }
    if (!cur.unitUp) d.shape = "unit-down";
    else if (d.dCallbacks == 0) d.shape = "no-callbacks";
    else if (d.silencePct >= 50.0) d.shape = "mostly-silence";
    else if (d.dUnderruns > 0) d.shape = "underruns-present";
    else if (d.dMixerWaits > 0 && cur.ringUsed >= 8192)
        d.shape = "ring-full-mixer-waiting";
    else d.shape = "clean-window";
    return d;
}

struct Save270Sample {
    uint64_t campQueued = 0, campDone = 0, campFail = 0;
    uint64_t campBytes = 0, campQueueCopyUs = 0, campWriteUs = 0;
    uint64_t campWriteMaxUs = 0, campQueueCopyMaxUs = 0;
    uint64_t zombieWrites = 0, zombieBytes = 0, zombieWriteUs = 0;
    uint64_t zombieWriteMaxUs = 0;
    uint64_t reads = 0, readBytes = 0, readUs = 0;
    int64_t lastWriteAgeSec = -1; // -1 = no write this session
    int campInFlight = 0;
};
struct Save270Delta {
    int havePrev = 0, reset = 0;
    uint64_t dCampQueued = 0, dCampDone = 0, dCampFail = 0;
    uint64_t dCampBytes = 0, dZombieWrites = 0, dZombieBytes = 0;
    uint64_t dReads = 0, dReadBytes = 0;
    double campQueueCopyAvgMs = 0, campWriteAvgMs = 0;
    double zombieWriteAvgMs = 0, readAvgMs = 0;
    const char *shape = "no-prev";
};
static inline Save270Delta Save270Compute(const Save270Sample *prev,
                                          const Save270Sample &cur) {
    Save270Delta d;
    if (!prev) return d;
    d.havePrev = 1;
    d.dCampQueued = Aud270Sub(cur.campQueued, prev->campQueued, &d.reset);
    d.dCampDone = Aud270Sub(cur.campDone, prev->campDone, &d.reset);
    d.dCampFail = Aud270Sub(cur.campFail, prev->campFail, &d.reset);
    d.dCampBytes = Aud270Sub(cur.campBytes, prev->campBytes, &d.reset);
    d.dZombieWrites = Aud270Sub(cur.zombieWrites, prev->zombieWrites, &d.reset);
    d.dZombieBytes = Aud270Sub(cur.zombieBytes, prev->zombieBytes, &d.reset);
    d.dReads = Aud270Sub(cur.reads, prev->reads, &d.reset);
    d.dReadBytes = Aud270Sub(cur.readBytes, prev->readBytes, &d.reset);
    uint64_t qUs = Aud270Sub(cur.campQueueCopyUs, prev->campQueueCopyUs, &d.reset);
    uint64_t wUs = Aud270Sub(cur.campWriteUs, prev->campWriteUs, &d.reset);
    uint64_t zUs = Aud270Sub(cur.zombieWriteUs, prev->zombieWriteUs, &d.reset);
    uint64_t rUs = Aud270Sub(cur.readUs, prev->readUs, &d.reset);
    if (d.dCampQueued) d.campQueueCopyAvgMs = qUs / 1000.0 / (double)d.dCampQueued;
    if (d.dCampDone) d.campWriteAvgMs = wUs / 1000.0 / (double)d.dCampDone;
    if (d.dZombieWrites) d.zombieWriteAvgMs = zUs / 1000.0 / (double)d.dZombieWrites;
    if (d.dReads) d.readAvgMs = rUs / 1000.0 / (double)d.dReads;
    if (d.dCampFail > 0) d.shape = "write-failed-in-window";
    else if (cur.campInFlight > 0) d.shape = "campaign-write-in-flight";
    else if (d.dCampDone + d.dZombieWrites > 0) d.shape = "writes-in-window";
    else if (d.dReads > 0) d.shape = "reads-only-in-window";
    else d.shape = "no-save-io-in-window";
    return d;
}
#endif
