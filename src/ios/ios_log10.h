// ios_log10.h — LOG10 (issue6c): ten NEW aggregated log systems, Hamza
// order 2026-12-21: every build carries >=10 new non-duplicate working
// log systems attacking FPS / lag / glitches / graphics, incl. textures
// disappearing or not appearing in time. All counters are relaxed
// atomics or render-thread slot checks; one emit per 5 s from Present
// (11 lines: log10a..log10j + manifest verdict 295). Logging only.
#ifndef BAZOMBA_IOS_LOG10_H
#define BAZOMBA_IOS_LOG10_H
#ifdef __cplusplus
extern "C" {
#endif
// a: texture first-bind / late arrival. b: residency / disappearance.
void IOS_Log10TexCreate(const void *ptr, unsigned w, unsigned h, unsigned fmt, unsigned long long bytes);
void IOS_Log10TexDestroy(const void *ptr, unsigned long long bytes);
void IOS_Log10TexBind(const void *ptr, unsigned slot);
// c: texture upload / update timing.
void IOS_Log10TexUpload(unsigned long long bytes, double ms, int ok);
// d: frame pacing distribution. e: present / drawable cadence.
void IOS_Log10PresentBegin(void);
void IOS_Log10PresentEnd(void);
// f: pipeline / shader readiness latency.
void IOS_Log10PipeMiss(void);
void IOS_Log10PipeBuild(double ms);
// g: render-target / viewport / scissor transition audit.
void IOS_Log10RtSet(const void *ptr, int same);
void IOS_Log10Viewport(int x, int y, unsigned w, unsigned h);
void IOS_Log10Scissor(unsigned w, unsigned h);
// h: draw / material churn.
void IOS_Log10Draw(unsigned prims, int indexed);
// i: postfx pass-graph audit.
void IOS_Log10Postfx(void);
// j: memory / thermal correlation (sampled at emit).
// Emit all ten + manifest if >=5 s since last emit. Present thread.
void IOS_Log10EmitIfDue(void);
// LOG11 (issue6d): ten NEW systems, distinct from log10a-j.
// a upload-cache, b upload-size hist, c tex lock churn, d buffer lock
// churn, e renderstate churn, f sampler churn, g bind-slot heat,
// h draw-size hist, i frame jitter, j thermal-frame correlation.
void IOS_Log11UpCache(int hit, unsigned long long bytes, double hashMs);
void IOS_Log11UpSize(unsigned long long bytes);
void IOS_Log11TexLock(int unlock, int surface, unsigned long long bytes);
void IOS_Log11BufLock(int unlock, int dynamic, unsigned long long bytes, unsigned flags);
void IOS_Log11RenderState(int changed, int pipe, int ds);
void IOS_Log11Sampler(unsigned slot, unsigned type, int changed);
void IOS_Log11BindSlot(const void *ptr, unsigned slot);
void IOS_Log11DrawSize(unsigned prims);
void IOS_Log11Present(void);
#ifdef __cplusplus
}
#endif
#endif
