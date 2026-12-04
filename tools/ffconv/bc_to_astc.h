// bc_to_astc.h -- BC (DXT1/3/5) -> ASTC 4x4 transcoder for the .kbz converter.
//
// The iPhone GPU has no BC support, so the engine today decodes every BC
// texture to RGBA8 at load time (4x the RAM of DXT5). This transcodes the
// BC blocks to ASTC 4x4 at BUILD time (when the converter makes the .kbz),
// so the phone just uploads compressed ASTC and never decodes or
// transcodes anything -- not at load, not mid-play. ASTC 4x4 is 1 byte/px
// (same as DXT1, 1/4 of RGBA8) and visually the same as BC.
//
// Pipeline per mip level: ios_decode_bc (BC -> RGBA8) -> astcenc
// (RGBA8 -> ASTC 4x4). The decoder outputs D3DFMT_A8R8G8B8 layout
// (per-pixel bytes B,G,R,A); the astcenc swizzle {B,G,R,A} corrects that
// to RGBA so the channels land right in the ASTC data.

#pragma once

#include <cstddef>
#include <cstdint>

#ifdef __cplusplus
extern "C" {
#endif

// BC formats (matches IosBcFormat in src/ios/ios_bc_decode.h).
enum BcToAstcFormat
{
    BC_TO_ASTC_BC1 = 0, // DXT1: 8 bytes per 4x4 block
    BC_TO_ASTC_BC2 = 1, // DXT3: 16 bytes per 4x4 block
    BC_TO_ASTC_BC3 = 2  // DXT5: 16 bytes per 4x4 block
};

// One-time init. Call once before any transcode; returns 0 on success.
int bc_to_astc_init(void);
// Release the encoder context. Call once when done.
void bc_to_astc_shutdown(void);

// Transcode one mip level.
//   bcData: the BC blocks for this mip, row-major, ((w+3)/4)*((h+3)/4) blocks.
//   width, height: the mip's dimensions (any size; blocks past the edge are
//     still decoded 4x4 but only in-bounds pixels are used).
//   format: BC_TO_ASTC_BC1/BC2/BC3.
//   astcOut: receives the ASTC 4x4 data. Must hold ((w+3)/4)*((h+3)/4)*16
//     bytes (one 16-byte block per 4x4 texel block = 1 byte/px).
// Returns the number of ASTC bytes written, or 0 on error.
size_t bc_to_astc(const uint8_t *bcData, unsigned int width, unsigned int height,
                  int format, uint8_t *astcOut);

// ASTC 4x4 byte size for a mip of the given dimensions.
static inline size_t bc_to_astc_size(unsigned int width, unsigned int height)
{
    return (size_t)(((width + 3) / 4) * ((height + 3) / 4) * 16);
}

// BC byte size for a mip of the given dimensions and format.
static inline size_t bc_to_astc_bc_size(unsigned int width, unsigned int height, int format)
{
    size_t blocks = (size_t)(((width + 3) / 4) * ((height + 3) / 4));
    return blocks * (format == BC_TO_ASTC_BC1 ? 8 : 16);
}

#ifdef __cplusplus
}
#endif
