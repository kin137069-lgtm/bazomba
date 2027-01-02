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
//363 pack363: BC->ASTC happens at pack/startup-building time only
//(ios_bc_to_astc_stub.cpp), never at upload. Census note for log363:
//kind 0 BC decoded RGBA, 1 ASTC direct, 2 other.
void ios_pack363_note(int kind, unsigned int w, unsigned int h,
                      unsigned int levels, unsigned int faces);
#ifdef __cplusplus
}
#endif
