// zonegpu275.h - build 275 log-system tools, LOGGING ONLY.
// zone275: DB_LoadXAssets timeline per 10s (calls, zones requested,
// sync loads, total/avg/max ms, slow>100ms/>1s counts, last first-zone
// name + last ms) - a load hitch or jetsam window can be matched to,
// or cleared of, a zone load, and the slowest load is named. Zone
// opens by file class existed (file272); load-call duration did not.
// gpu275: true GPU time per completed frame command buffer
// (GPUEndTime-GPUStartTime) per 10s: completions, avg/max GPU ms,
// over8/16/33ms counts, error completions, zero-time (unavailable)
// count - splits GPU-bound from CPU-bound lag, which no existing line
// could do (frameMs/present wait are CPU-side). Sampled on the frame
// completion handlers that already exist; no new handler is added.
// Shapes are descriptive, never a guessed cause.
#ifndef BAZOMBA_ZONEGPU275_H
#define BAZOMBA_ZONEGPU275_H
#include <cstdint>
static inline uint64_t ZoneGpu275Sub(uint64_t cur, uint64_t prev,
                                     int *reset) {
    if (cur >= prev) return cur - prev;
    *reset = 1; return cur;
}
struct Zone275Sample {
    uint64_t calls = 0, zones = 0, syncCalls = 0;
    uint64_t totalUs = 0, maxUs = 0, lastUs = 0;
    uint64_t over100ms = 0, over1s = 0;
};
struct Zone275Delta {
    int havePrev = 0, reset = 0;
    uint64_t dCalls = 0, dZones = 0, dSync = 0, dOver100 = 0, dOver1s = 0;
    double totalMs = 0, avgMs = 0;
    const char *shape = "no-prev";
};
static inline Zone275Delta Zone275Compute(const Zone275Sample *prev,
                                          const Zone275Sample &cur) {
    Zone275Delta d;
    if (!prev) return d;
    d.havePrev = 1;
    d.dCalls = ZoneGpu275Sub(cur.calls, prev->calls, &d.reset);
    d.dZones = ZoneGpu275Sub(cur.zones, prev->zones, &d.reset);
    d.dSync = ZoneGpu275Sub(cur.syncCalls, prev->syncCalls, &d.reset);
    d.dOver100 = ZoneGpu275Sub(cur.over100ms, prev->over100ms, &d.reset);
    d.dOver1s = ZoneGpu275Sub(cur.over1s, prev->over1s, &d.reset);
    uint64_t dUs = ZoneGpu275Sub(cur.totalUs, prev->totalUs, &d.reset);
    d.totalMs = (double)dUs / 1000.0;
    if (d.dCalls) d.avgMs = d.totalMs / (double)d.dCalls;
    if (d.dCalls == 0) d.shape = "no-zone-loads";
    else if (d.dOver1s > 0) d.shape = "zone-load-over-1s";
    else if (d.totalMs >= 500.0) d.shape = "zone-load-heavy-window";
    else if (d.dOver100 > 0) d.shape = "zone-load-slow-present";
    else d.shape = "zone-load-light";
    return d;
}
struct Gpu275Sample {
    uint64_t completions = 0, timed = 0, zeroTime = 0, errors = 0;
    uint64_t totalUs = 0, maxUs = 0;
    uint64_t over8ms = 0, over16ms = 0, over33ms = 0;
};
struct Gpu275Delta {
    int havePrev = 0, reset = 0;
    uint64_t dCompletions = 0, dTimed = 0, dZero = 0, dErrors = 0;
    uint64_t dOver8 = 0, dOver16 = 0, dOver33 = 0;
    double avgMs = 0, over16Pct = 0;
    const char *shape = "no-prev";
};
static inline Gpu275Delta Gpu275Compute(const Gpu275Sample *prev,
                                        const Gpu275Sample &cur) {
    Gpu275Delta d;
    if (!prev) return d;
    d.havePrev = 1;
    d.dCompletions = ZoneGpu275Sub(cur.completions, prev->completions,
                                   &d.reset);
    d.dTimed = ZoneGpu275Sub(cur.timed, prev->timed, &d.reset);
    d.dZero = ZoneGpu275Sub(cur.zeroTime, prev->zeroTime, &d.reset);
    d.dErrors = ZoneGpu275Sub(cur.errors, prev->errors, &d.reset);
    d.dOver8 = ZoneGpu275Sub(cur.over8ms, prev->over8ms, &d.reset);
    d.dOver16 = ZoneGpu275Sub(cur.over16ms, prev->over16ms, &d.reset);
    d.dOver33 = ZoneGpu275Sub(cur.over33ms, prev->over33ms, &d.reset);
    uint64_t dUs = ZoneGpu275Sub(cur.totalUs, prev->totalUs, &d.reset);
    if (d.dTimed) {
        d.avgMs = (double)dUs / 1000.0 / (double)d.dTimed;
        d.over16Pct = 100.0 * (double)d.dOver16 / (double)d.dTimed;
    }
    if (d.dErrors > 0) d.shape = "gpu-errors-present";
    else if (d.dCompletions == 0) d.shape = "no-completions";
    else if (d.dTimed == 0) d.shape = "gpu-time-unavailable";
    else if (d.avgMs >= 16.0) d.shape = "gpu-over-frame-budget";
    else if (d.over16Pct >= 25.0) d.shape = "gpu-spiky-window";
    else if (d.avgMs >= 8.0) d.shape = "gpu-heavy-window";
    else d.shape = "gpu-light-window";
    return d;
}
#endif
