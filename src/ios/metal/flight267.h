// flight267.h — build 267 flight recorder (log-system run 2026-12-18).
// LOGGING ONLY. Existing dropframe203/dropcause245 name the spike
// frame itself, but nothing records what led INTO it: was the spike
// isolated, the end of a slow ramp, sustained thermal slowing, or a
// compile burst building up? And those lines can fire 10x/sec, which
// itself cost stalls (build 266 throttled summary probes for this).
//
// This recorder keeps the last 240 presented frames in a fixed
// in-memory ring: no allocation, no IO, no lock, no readback on the
// frame path — integer/float stores only. On a >50 ms interval it
// summarises the PRIOR window into ONE line, at most once per 10 s
// (the caller enforces the throttle). shape= is a description of the
// measured window, never a guessed cause (NEVER GUESS red line):
// thermal/draws/memory stay fields, exactly like dropcause245.
#pragma once

#include <algorithm>
#include <cmath>

struct Flight267Sample {
    float intervalMs = 0;   // presented interval ending at this frame
    unsigned draws = 0;     // draws in the frame just ended
    unsigned asyncPend = 0; // async pipeline compiles pending
    float pipeMs = 0;       // sync pipeline-build ms inside interval
    float shaderMs = 0;     // sync shader compile-on-use ms
    float waitMs = 0;       // present/drawable wait ms
    int thermal = -1;       // NSProcessInfo thermalState, -1 unknown
    unsigned footprintMB = 0;
};

struct Flight267Summary {
    unsigned count = 0;          // prior-window samples summarised
    float meanMs = 0, p95Ms = 0, maxMs = 0;
    float firstHalfMeanMs = 0, secondHalfMeanMs = 0;
    unsigned drawsMax = 0, asyncPendMax = 0;
    float pipeSumMs = 0, shaderSumMs = 0, waitSumMs = 0;
    int thermalMin = -1, thermalMax = -1;
    unsigned thermalHotCount = 0; // samples with thermal >= 2
    int footprintDeltaMB = 0;     // last - first in window
    const char *shape = "insufficient-window";
};

class Flight267Ring {
  public:
    static constexpr unsigned kCap = 240; // ~4 s at 60 Hz, ~2 s at 120

    void Push(const Flight267Sample &s) {
        m_buf[m_head] = s;
        m_head = (m_head + 1) % kCap;
        if (m_count < kCap) ++m_count;
    }

    unsigned Count() const { return m_count; }

    // i = 0 is the oldest retained sample.
    const Flight267Sample &At(unsigned i) const {
        unsigned start = (m_head + kCap - m_count) % kCap;
        return m_buf[(start + i) % kCap];
    }

    // Summarise the retained window EXCLUDING the newest sample
    // (the spike itself, already pushed by the caller), so the
    // summary describes what led into the spike.
    Flight267Summary SummarizePrior() const {
        Flight267Summary r;
        if (m_count < 13) return r; // need a real window, not noise
        const unsigned n = m_count - 1;
        r.count = n;
        float sorted[kCap];
        double sum = 0, sumFirst = 0, sumSecond = 0;
        const unsigned half = n / 2;
        for (unsigned i = 0; i < n; ++i) {
            const Flight267Sample &s = At(i);
            sorted[i] = s.intervalMs;
            sum += s.intervalMs;
            if (i < half) sumFirst += s.intervalMs;
            else sumSecond += s.intervalMs;
            if (s.intervalMs > r.maxMs) r.maxMs = s.intervalMs;
            if (s.draws > r.drawsMax) r.drawsMax = s.draws;
            if (s.asyncPend > r.asyncPendMax) r.asyncPendMax = s.asyncPend;
            r.pipeSumMs += s.pipeMs;
            r.shaderSumMs += s.shaderMs;
            r.waitSumMs += s.waitMs;
            if (s.thermal >= 0) {
                if (r.thermalMin < 0 || s.thermal < r.thermalMin)
                    r.thermalMin = s.thermal;
                if (s.thermal > r.thermalMax) r.thermalMax = s.thermal;
                if (s.thermal >= 2) ++r.thermalHotCount;
            }
        }
        std::sort(sorted, sorted + n);
        r.meanMs = (float)(sum / n);
        r.p95Ms = sorted[(unsigned)std::ceil(0.95 * n) - 1];
        r.firstHalfMeanMs = half ? (float)(sumFirst / half) : 0;
        r.secondHalfMeanMs =
            (n - half) ? (float)(sumSecond / (n - half)) : 0;
        r.footprintDeltaMB = (int)At(n - 1).footprintMB -
                             (int)At(0).footprintMB;

        // Descriptive shape of the measured window only.
        if (r.pipeSumMs + r.shaderSumMs >= 30.0f)
            r.shape = "compile-burst-before-spike";
        else if (r.waitSumMs >= 0.5f * (float)sum && r.meanMs >= 20.0f)
            r.shape = "present-wait-bound-window";
        else if (r.thermalHotCount * 2 >= n && r.meanMs >= 25.0f)
            r.shape = "sustained-slow-thermal-hot";
        else if (r.meanMs >= 25.0f)
            r.shape = "sustained-slow-window";
        else if (r.secondHalfMeanMs >= 1.5f * r.firstHalfMeanMs &&
                 r.secondHalfMeanMs >= 20.0f)
            r.shape = "ramp-into-spike";
        else if (r.meanMs < 20.0f && r.p95Ms < 25.0f)
            r.shape = "isolated-spike-clean-window";
        else
            r.shape = "mixed-window";
        return r;
    }

  private:
    Flight267Sample m_buf[kCap];
    unsigned m_head = 0, m_count = 0;
};
