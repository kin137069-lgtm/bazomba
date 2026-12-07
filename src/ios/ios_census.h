// ios_census.h -- Phase 0 census for the native Metal renderer (DESIGN.md §9).
//
// Throwaway measurement build (still DXVK): counts the shader / format /
// constant-upload / draw workload so the shader-translation route can be
// decided from data. No rendering changes, no quality changes.
//
// All output goes to the diag log (Documents/ios-diag.log) via
// IOS_DiagNote, prefixed "census:" so it is greppable. The shader/format
// census dumps automatically ~5 s after new shaders arrive (zone load) and
// on demand via the "census" console command; per-frame numbers dump as a
// 1-second sampled summary, never per frame.
//
// Threading: hooks run on the load thread / render thread / main thread
// (console command). Counters are plain words; a torn read only skews a
// diag number, it cannot crash. IOS_DiagNote itself does one fopen/fprintf/
// fclose per line with no lock, so a tick line can land between census
// lines -- still greppable by the prefix.
//
// C linkage so the C++ engine files can call these without name mangling.
#ifndef BAZOMBA_IOS_CENSUS_H
#define BAZOMBA_IOS_CENSUS_H

#ifdef __cplusplus
extern "C" {
#endif

// Record one distinct shader at creation time (Load_CreateMaterial*).
// `program` is the SM3 DXBC token stream, `programSizeDwords` its length
// in DWORDs (loadDef->programSize). Deduped by shader name; only the
// first sighting of a name runs the opcode walk.
void IOS_CensusShader(int isPixel, const char *name, const unsigned int *program, unsigned int programSizeDwords);

// Record one texture creation by format. kind: 0 = 2D, 1 = volume,
// 2 = cube, 3 = other direct CreateTexture call (INTZ, resolve, MJPEG).
void IOS_CensusTextureFormat(unsigned int fmt, int kind);

// Record one Set*ShaderConstantF upload: rowCount float4 registers
// (16 bytes each). Call at every device call site in r_shade.cpp.
void IOS_CensusConstUpload(int isPixel, unsigned int rowCount);

// Once per frame, from RB_EndFrame (render thread), after the frame's
// draws are done: folds the frame's constant uploads + the prim/tri
// totals into the 1-second window and dumps the summary when due.
void IOS_CensusFrameEnd(int primCount, int triCount);

// Dump the whole shader + format census now (also the "census" command).
void IOS_CensusDump(void);

// Console command "census": dump the census on demand.
void IOS_Census_f(void);

#ifdef __cplusplus
}
#endif

#endif // BAZOMBA_IOS_CENSUS_H
