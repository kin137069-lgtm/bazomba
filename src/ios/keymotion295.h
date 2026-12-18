// keymotion295.h - build 295 log-system tools, LOGGING ONLY.
// key295: keychain presence census per 10s (item counts by class:
// generic/internet/certificate/key/identity, total min/last/max,
// error samples, interaction-not-allowed/locked samples, last
// error status, empty samples, count-set hash flips). Attribute-
// only SecItemCopyMatching with authentication UI forced to fail:
// no prompt can ever appear, no item data or attributes are read
// into the log, nothing is added, changed or deleted. Whether the
// app's own keychain is empty, locked or erroring behind save/
// settings-disappearance and outsider reports was invisible:
// defaults288 counts defaults, prot294 sees the lock state, neither
// sees the keychain itself.
// motion295: motion-sensor census per 10s (device-motion/gyro/
// accelerometer/magnetometer availability mask, active mask,
// full-availability/no-gyro/none-available/any-active samples,
// device-motion update interval ms, capability hash flips;
// CMMotionManager reads only, no sensor is ever started). Whether
// gyro aiming could work at all, or a sensor was already active
// behind input/heat reports, was invisible: ctrl283 counts game
// controllers, kbmouse285 keyboards/mice, neither sees motion
// sensors.
// Shape is descriptive, never a guessed cause.
#ifndef BAZOMBA_KEYMOTION295_H
#define BAZOMBA_KEYMOTION295_H
#include <cstdint>
struct Key295Window{uint64_t samples=0;
 int totalLast=0,totalMin=0,totalMax=0;
 int genericLast=0,internetLast=0,certLast=0;
 int keyLast=0,identityLast=0,statusLast=0;
 uint64_t errorSamples=0,lockedSamples=0,emptySamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Key295Add(Key295Window&w,int total,
 int generic,int internet,int cert,int key,int identity,
 int errors,int locked,int status,uint64_t hash){
 if(!w.samples){w.hashLast=hash;w.totalMin=total;}
 ++w.samples;
 w.totalLast=total;w.genericLast=generic;
 w.internetLast=internet;w.certLast=cert;
 w.keyLast=key;w.identityLast=identity;
 w.statusLast=status;
 if(total<w.totalMin)w.totalMin=total;
 if(total>w.totalMax)w.totalMax=total;
 if(errors)++w.errorSamples;
 if(locked)++w.lockedSamples;
 if(!total)++w.emptySamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Key295Summary{const char*shape="no-samples";};
static inline Key295Summary Key295Summarize(
 const Key295Window&w){
 Key295Summary s;if(!w.samples)return s;
 if(w.lockedSamples)
  s.shape="key-locked-window";
 else if(w.errorSamples)
  s.shape="key-error-window";
 else if(w.hashFlips)s.shape="key-changed-window";
 else if(w.emptySamples==w.samples)
  s.shape="key-empty-window";
 else if(w.totalMax>100)
  s.shape="key-large-window";
 else s.shape="key-normal";
 return s;}
struct Motion295Window{uint64_t samples=0;
 int availMaskLast=0,activeMaskLast=0,intervalMsLast=0;
 uint64_t fullAvailSamples=0,noGyroSamples=0;
 uint64_t noneAvailSamples=0,anyActiveSamples=0;
 uint64_t hashFlips=0;uint64_t hashLast=0;};
static inline void Motion295Add(Motion295Window&w,
 int availMask,int activeMask,int intervalMs,uint64_t hash){
 if(!w.samples)w.hashLast=hash;
 ++w.samples;
 w.availMaskLast=availMask;
 w.activeMaskLast=activeMask;
 w.intervalMsLast=intervalMs;
 if(availMask==15)++w.fullAvailSamples;
 if(!(availMask&2))++w.noGyroSamples;
 if(!availMask)++w.noneAvailSamples;
 if(activeMask)++w.anyActiveSamples;
 if(hash!=w.hashLast){++w.hashFlips;w.hashLast=hash;}}
struct Motion295Summary{const char*shape="no-samples";};
static inline Motion295Summary Motion295Summarize(
 const Motion295Window&w){
 Motion295Summary s;if(!w.samples)return s;
 if(w.noneAvailSamples==w.samples)
  s.shape="motion-none-available-window";
 else if(w.hashFlips)s.shape="motion-changed-window";
 else if(w.anyActiveSamples)
  s.shape="motion-active-window";
 else if(w.noGyroSamples)
  s.shape="motion-no-gyro-window";
 else if(w.fullAvailSamples<w.samples)
  s.shape="motion-partial-window";
 else s.shape="motion-normal";
 return s;}
#endif
