// ios_bc_decode.h -- BC (DXT) texture decoding for iOS.
//
// The A13 GPU has no hardware BC decoding and MoltenVK exposes no BC
// formats, so DXVK refuses every D3D9 DXT1/3/5 texture (0x8876017C).
// The engine decodes the blocks to plain RGBA8 at load time instead
// (Load_Texture in gfx_d3d/r_image.cpp, KISAK_IOS only). The decoded
// pixels are exactly what the GPU would have produced; the texture just
// costs 4x the video memory of DXT5 (8x of DXT1).
//
// Output layout is D3DFMT_A8R8G8B8: per pixel, bytes B, G, R, A.

#pragma once

#include <stdint.h>
#include <cstddef>

#ifdef __cplusplus
extern "C" {
#endif

enum IosBcFormat
{
    IOS_BC1 = 0, // DXT1: 8 bytes per 4x4 block
    IOS_BC2 = 1, // DXT3: 16 bytes per 4x4 block, explicit 4-bit alpha
    IOS_BC3 = 2  // DXT5: 16 bytes per 4x4 block, interpolated alpha
};

// Decode one mip level: src holds ((width+3)/4) * ((height+3)/4) BC
// blocks in row-major order; dst receives width*height*4 bytes.
void ios_decode_bc(const uint8_t *src, unsigned int width, unsigned int height,
                   int format, uint8_t *dst);
//359 astc359: BC -> ASTC4x4 transcode at upload (1B/px vs RGBA 4B/px).
//Returns ASTC bytes written, 0 on failure (caller falls back/guards).
size_t ios_bc_to_astc359(const uint8_t *src, unsigned int width, unsigned int height,
                         int format, uint8_t *dst);
int ios_astc359_ready(void);
void ios_astc359_counts(unsigned *o, unsigned long long *m);
//361 astc361: threshold 65536px; inline encode only cache-hit or true
//menu/movie/connstate<10 loading; gameplay cache-miss = RGBA now + bg
//encode queue 2048jobs/96MB 3 utility workers, dedup/done/retry hashes
//persisted, drops by reason, never blocking stream/frame thread.
int ios_astc361_loading(void); //1 menu/movie/connstate<10, 0 gameplay
int ios_astc361_cached(const uint8_t *src, unsigned int w, unsigned int h, int format);
size_t ios_astc361_get(const uint8_t *src, unsigned int w, unsigned int h,
                       int format, uint8_t *dst, int allowInline);
void ios_astc361_queue(const uint8_t *src, unsigned int w, unsigned int h, int format);
void ios_astc361_note(unsigned int w, unsigned int h, unsigned int levels,
                      unsigned int faces, int isAstc);
void ios_astc361_counts(unsigned *o, unsigned long long *m);

#ifdef __cplusplus
}
#endif
