// memthread269.h — build 269 log-system tools, LOGGING ONLY.
//
// mem269: full-memory delta accounting. Existing lines show levels
// (vm:/ram:/metalsum/fps1s) but never which category MOVED between
// windows, malloc-zone in-use vs allocated, or a growth rate — so a
// slow drain / jetsam climb had to be diffed by hand across lines.
// Categories overlap (compressed is part of internal accounting,
// Metal sits inside external/footprint), so largestDeltaCategory is
// descriptive arithmetic, never a proven cause.
//
// thread269: per-thread CPU/state census. Existing freeze stacks
// only fire on a stall; nothing showed which thread is spinning or
// how many are runnable during ordinary lag/thermal slowing.
#pragma once
#include <string.h>

struct Mem269Sample {
    long long footprintMB = 0, availMB = 0, internalMB = 0,
              externalMB = 0, compressedMB = 0, purgeableMB = 0,
              residentMB = 0, virtualMB = 0, regions = 0,
              mallocInUseMB = 0, mallocAllocMB = 0,
              mallocMaxInUseMB = 0, metalMB = 0, countedMetalMB = 0,
              cpuShaderMB = 0, stagingMB = 0;
};

struct Mem269Delta {
    long long dFootprint = 0, dAvail = 0, dInternal = 0,
              dExternal = 0, dCompressed = 0, dPurgeable = 0,
              dResident = 0, dVirtual = 0, dRegions = 0,
              dMallocInUse = 0, dMallocAlloc = 0, dMetal = 0,
              dCountedMetal = 0, dCpuShader = 0, dStaging = 0;
    long long fpMinusInternalExternalMB = 0; // arithmetic only
    long long metalResidMB = 0;              // metal - counted
    double footprintMBPerMin = 0, compressedMBPerMin = 0,
           mallocInUseMBPerMin = 0, metalMBPerMin = 0;
    const char *largestDeltaCategory = "none";
    long long largestDeltaMB = 0;
    int havePrev = 0;
};

inline Mem269Delta Mem269Compute(const Mem269Sample *prev,
                                 const Mem269Sample &cur,
                                 double dtSec) {
    Mem269Delta r;
    r.fpMinusInternalExternalMB =
        cur.footprintMB - cur.internalMB - cur.externalMB;
    r.metalResidMB = cur.metalMB - cur.countedMetalMB;
    if (!prev) return r;
    r.havePrev = 1;
    r.dFootprint = cur.footprintMB - prev->footprintMB;
    r.dAvail = cur.availMB - prev->availMB;
    r.dInternal = cur.internalMB - prev->internalMB;
    r.dExternal = cur.externalMB - prev->externalMB;
    r.dCompressed = cur.compressedMB - prev->compressedMB;
    r.dPurgeable = cur.purgeableMB - prev->purgeableMB;
    r.dResident = cur.residentMB - prev->residentMB;
    r.dVirtual = cur.virtualMB - prev->virtualMB;
    r.dRegions = cur.regions - prev->regions;
    r.dMallocInUse = cur.mallocInUseMB - prev->mallocInUseMB;
    r.dMallocAlloc = cur.mallocAllocMB - prev->mallocAllocMB;
    r.dMetal = cur.metalMB - prev->metalMB;
    r.dCountedMetal = cur.countedMetalMB - prev->countedMetalMB;
    r.dCpuShader = cur.cpuShaderMB - prev->cpuShaderMB;
    r.dStaging = cur.stagingMB - prev->stagingMB;
    if (dtSec > 0.5) {
        double perMin = 60.0 / dtSec;
        r.footprintMBPerMin = (double)r.dFootprint * perMin;
        r.compressedMBPerMin = (double)r.dCompressed * perMin;
        r.mallocInUseMBPerMin = (double)r.dMallocInUse * perMin;
        r.metalMBPerMin = (double)r.dMetal * perMin;
    }
    struct Cat { const char *name; long long d; };
    const Cat cats[] = {
        {"internal", r.dInternal},   {"external", r.dExternal},
        {"compressed", r.dCompressed}, {"purgeable", r.dPurgeable},
        {"mallocInUse", r.dMallocInUse}, {"metal", r.dMetal},
        {"countedMetal", r.dCountedMetal},
        {"cpuShader", r.dCpuShader}, {"staging", r.dStaging},
    };
    for (const Cat &c : cats) {
        long long a = c.d < 0 ? -c.d : c.d;
        long long b = r.largestDeltaMB < 0 ? -r.largestDeltaMB
                                           : r.largestDeltaMB;
        if (a > b) {
            r.largestDeltaMB = c.d;
            r.largestDeltaCategory = c.name;
        }
    }
    if (r.largestDeltaMB == 0) r.largestDeltaCategory = "none";
    return r;
}

// TH_STATE_*: running=1 stopped=2 waiting=3 uninterruptible=4 halted=5
struct Thread269Info {
    unsigned tid = 0;
    int cpuPermille = 0; // TH_USAGE_SCALE=1000 -> 1000 == 100%
    int state = 0;
    int idle = 0;
    double cumSec = 0;   // user+system cumulative
    char name[24] = "";
};

struct Thread269Summary {
    unsigned total = 0, running = 0, waiting = 0, stopped = 0,
             uninterruptible = 0, halted = 0, other = 0, idle = 0;
    int topIdx[4] = {-1, -1, -1, -1};
    unsigned topCount = 0;
    int totalCpuPermille = 0;
};

inline Thread269Summary Thread269Summarize(const Thread269Info *t,
                                           unsigned n) {
    Thread269Summary s;
    s.total = n;
    for (unsigned i = 0; i < n; ++i) {
        switch (t[i].state) {
        case 1: ++s.running; break;
        case 2: ++s.stopped; break;
        case 3: ++s.waiting; break;
        case 4: ++s.uninterruptible; break;
        case 5: ++s.halted; break;
        default: ++s.other; break;
        }
        if (t[i].idle) ++s.idle;
        if (t[i].cpuPermille > 0) s.totalCpuPermille += t[i].cpuPermille;
    }
    // Selection of top 4 by cpuPermille (n is thread count, small).
    bool used[256] = {};
    unsigned cap = n < 256 ? n : 256;
    for (unsigned k = 0; k < 4 && k < cap; ++k) {
        int best = -1;
        for (unsigned i = 0; i < cap; ++i) {
            if (used[i]) continue;
            if (best < 0 || t[i].cpuPermille > t[best].cpuPermille)
                best = (int)i;
        }
        if (best < 0) break;
        used[best] = true;
        s.topIdx[s.topCount++] = best;
    }
    return s;
}

inline const char *Thread269StateName(int state) {
    switch (state) {
    case 1: return "run";
    case 2: return "stop";
    case 3: return "wait";
    case 4: return "unint";
    case 5: return "halt";
    default: return "?";
    }
}
