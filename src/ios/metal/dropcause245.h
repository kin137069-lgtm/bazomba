// dropcause245.h — build 245 CAUSE LOGGING ONLY (Hamza 2026-12-16:
// "Add the cause logging and not the fix"). Pure classification of a
// dropped-frame interval from MEASURED phase milliseconds only.
//
// Rules (the build 244 log proved the old inference wrong):
//  - draws>4000 and asyncQDelta>0 are FIELDS, never causes.
//  - thermal / lowPower / memory pressure are fields, never causes
//    (they are not measured milliseconds inside the interval).
//  - A cause is named only when one measured phase is both material
//    (>= 4 ms) and larger than the unexplained remainder, i.e. it
//    really is the plurality of the interval.
//  - Otherwise cause=unexplained-cpu-or-gpu and unexplainedMs is
//    shown, so the next log proves what still is not measured.
//  - archiveAddMs is a sub-part of pipeBuildMs (pipeline create
//    includes the archive add), so it is reported but NOT added to
//    measuredMs — no double counting.
//
// This header changes no behaviour: no waits, no syncs, no readbacks,
// no rendering or FPS change anywhere. It only names numbers that
// existing cumulative counters already measured.
#pragma once

struct DropCause245Phases {
    double frameSlotWaitMs = 0;  // frame-latency semaphore wait
    double drawableWaitMs = 0;   // nextDrawable acquire wait
    double presentWaitMs = 0;   // combined, only when split unknown
    double pipeBuildMs = 0;      // synchronous pipeline build
    double shaderMs = 0;         // synchronous shader compile-on-use
    double serializeMs = 0;      // archive serialize on frame thread
    double archiveAddMs = 0;     // sub-field of pipeBuildMs, not summed
};

struct DropCause245Result {
    const char *cause = "unexplained-cpu-or-gpu";
    int causeIndex = 5; // 0 slot 1 drawable/present 2 pipe 3 shader 4 serialize 5 unexplained
    double measuredMs = 0;
    double unexplainedMs = 0;
    double largestMs = 0;
};

inline DropCause245Result DropCause245Classify(double intervalMs,
                                               const DropCause245Phases &p)
{
    DropCause245Result r;
    const double presentMs = p.frameSlotWaitMs + p.drawableWaitMs +
                             p.presentWaitMs;
    r.measuredMs = presentMs + p.pipeBuildMs + p.shaderMs + p.serializeMs;
    r.unexplainedMs = intervalMs - r.measuredMs;
    if (r.unexplainedMs < 0) r.unexplainedMs = 0;

    // Largest single measured phase. When the split is known, slot
    // and drawable waits compete separately so the log names which
    // wait it was; presentWaitMs is only set when the split is not.
    struct Cand { double ms; const char *name; int idx; };
    const Cand cands[6] = {
        {p.frameSlotWaitMs, "frame-slot-wait", 0},
        {p.drawableWaitMs, "drawable-wait", 1},
        {p.presentWaitMs, "present-wait", 1},
        {p.pipeBuildMs, "pipeline-build-sync", 2},
        {p.shaderMs, "shader-compile-on-use", 3},
        {p.serializeMs, "archive-serialize", 4},
    };
    const Cand *best = nullptr;
    for (const Cand &c : cands)
        if (!best || c.ms > best->ms) best = &c;
    r.largestMs = best ? best->ms : 0;

    if (best && best->ms >= 4.0 && best->ms > r.unexplainedMs) {
        r.cause = best->name;
        r.causeIndex = best->idx;
    }
    return r;
}
