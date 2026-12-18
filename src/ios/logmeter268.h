// logmeter268.h — build 268 log-volume self-meter (log-system run
// 2026-12-18). LOGGING ONLY.
//
// Build 266 proved synchronous log lines themselves contributed to
// Campaign frame drops (~9,000 summary lines in one Vorkuta session,
// found by hand after the fact). Nothing in the log said which tag
// was flooding, or how many lines/sec logging was costing while it
// happened. This meter counts every ios-diag line + bytes by its
// tag (text before the first ':'), in a fixed table: no allocation,
// bounded scan, called under the existing diag-write mutex so no
// new lock. The diag tick emits ONE logmeter268 line per 5 s with
// the window delta and the top tag, so a future flood names itself
// in the same log it is flooding. The meter line counts itself in
// the next window (selfIncluded=1 in the emitted line).
#pragma once

#include <cstring>

struct LogMeter268 {
    static constexpr unsigned kTags = 24;
    static constexpr unsigned kTagLen = 24; // incl. NUL

    char tags[kTags][kTagLen] = {};
    unsigned tagLines[kTags] = {};
    unsigned used = 0;
    unsigned overflowLines = 0; // lines whose tag had no free slot
    unsigned long long totalLines = 0;
    unsigned long long totalBytes = 0;

    // line: the diag line without timestamp prefix. len: its length.
    void Note(const char *line, unsigned len) {
        ++totalLines;
        totalBytes += len;
        if (!line) { ++overflowLines; return; }
        // Tag = up to first ':' or space, at most kTagLen-1 chars.
        char tag[kTagLen];
        unsigned n = 0;
        while (line[n] && line[n] != ':' && line[n] != ' ' &&
               n < kTagLen - 1) {
            tag[n] = line[n];
            ++n;
        }
        if (n == 0) { ++overflowLines; return; }
        tag[n] = '\0';
        for (unsigned i = 0; i < used; ++i) {
            if (std::strcmp(tags[i], tag) == 0) {
                ++tagLines[i];
                return;
            }
        }
        if (used >= kTags) { ++overflowLines; return; }
        std::memcpy(tags[used], tag, n + 1);
        tagLines[used] = 1;
        ++used;
    }

    // Top tag by lines added since prevTagLines[] (same table layout;
    // slots beyond prevUsed count from zero). Returns slot index or
    // -1 when nothing was added. deltaOut gets its window lines.
    int TopSince(const unsigned prevTagLines[kTags], unsigned prevUsed,
                 unsigned *deltaOut) const {
        int best = -1;
        unsigned bestDelta = 0;
        for (unsigned i = 0; i < used; ++i) {
            unsigned prev = i < prevUsed ? prevTagLines[i] : 0;
            unsigned d = tagLines[i] >= prev ? tagLines[i] - prev : 0;
            if (d > bestDelta) { bestDelta = d; best = (int)i; }
        }
        if (deltaOut) *deltaOut = bestDelta;
        return best;
    }
};
