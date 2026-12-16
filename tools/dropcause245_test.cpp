// Host test for build 245 drop-cause classification (logging only).
// Build: c++ -std=c++17 -I src/ios/metal tools/dropcause245_test.cpp -o /tmp/dc245 && /tmp/dc245
#include "dropcause245.h"
#include <cstdio>
#include <cstring>

static int fails = 0;
static void check(const char *name, double interval, DropCause245Phases p,
                  const char *wantCause, double wantUnexplained)
{
    DropCause245Result r = DropCause245Classify(interval, p);
    bool ok = strcmp(r.cause, wantCause) == 0 &&
              r.unexplainedMs > wantUnexplained - 0.01 &&
              r.unexplainedMs < wantUnexplained + 0.01;
    printf("%s %s cause=%s unexplained=%.1f measured=%.1f\n",
           ok ? "PASS" : "FAIL", name, r.cause, r.unexplainedMs, r.measuredMs);
    if (!ok) ++fails;
}

int main()
{
    // Build 244 evidence shape: 1007ms interval, presentWait 469ms,
    // asyncQDelta=1 and draws>4000 must NOT become the cause; the
    // unexplained remainder (538) beats the wait, so unexplained.
    { DropCause245Phases p; p.presentWaitMs = 469;
      check("wait-not-majority", 1007, p, "unexplained-cpu-or-gpu", 538); }
    // Present wait really is the plurality -> named.
    { DropCause245Phases p; p.frameSlotWaitMs = 400; p.drawableWaitMs = 60;
      check("slot-wait", 600, p, "frame-slot-wait", 140); }
    { DropCause245Phases p; p.drawableWaitMs = 90;
      check("drawable-wait", 120, p, "drawable-wait", 30); }
    // Pipeline build burst (archiveAdd is sub-field, not double counted).
    { DropCause245Phases p; p.pipeBuildMs = 174; p.archiveAddMs = 174;
      check("pipe-build", 188, p, "pipeline-build-sync", 14); }
    // Shader compile on use.
    { DropCause245Phases p; p.shaderMs = 80;
      check("shader", 100, p, "shader-compile-on-use", 20); }
    // All-zero phases (most 92-188ms spikes in build 244) -> unexplained.
    { DropCause245Phases p;
      check("all-zero", 140, p, "unexplained-cpu-or-gpu", 140); }
    // Tiny measured phase under materiality -> unexplained.
    { DropCause245Phases p; p.pipeBuildMs = 2;
      check("tiny", 30, p, "unexplained-cpu-or-gpu", 28); }
    // Measured sum over interval clamps unexplained at 0.
    { DropCause245Phases p; p.presentWaitMs = 80; p.pipeBuildMs = 50;
      check("over", 100, p, "present-wait", 0); }
    printf(fails ? "FAILURES=%d\n" : "ALL PASS\n", fails);
    return fails ? 1 : 0;
}
