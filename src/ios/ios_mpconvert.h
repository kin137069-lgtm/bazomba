// ios_mpconvert.h -- build 206 item101 mpconvert206.
// On first MULTIPLAYER open, convert MP .ff zones found in
// Documents/BO1/zone (Common/ + English/) to Documents/BO1/kbz/*.kbz
// on the phone, so no PC conversion / kbz pack download is needed.
#ifndef BAZOMBA_IOS_MPCONVERT_H
#define BAZOMBA_IOS_MPCONVERT_H
#ifdef __cplusplus
extern "C" {
#endif
// Synchronous (engine thread, like shader building): shows the progress
// overlay while converting, one zone at a time, skipping zones whose
// .kbz already exists non-empty. Returns 1 when the MP frontend zones
// are ready (converted or already present), 0 when required MP .ff
// files are missing -- caller must then stay in SP (no black screen).
int IOS_MpConvertIfNeeded(void);
int IOS_Convert336IfNeeded(void); // build336 all non-MP zones
#ifdef __cplusplus
}
#endif
#endif
