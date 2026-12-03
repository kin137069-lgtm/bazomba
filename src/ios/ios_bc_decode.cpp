// ios_bc_decode.cpp -- BC1/BC2/BC3 (DXT1/DXT3/DXT5) to RGBA8.
//
// Straight implementation of the BC spec (S3TC), the same math D3D
// hardware does when it decodes these blocks: RGB565 endpoints expanded
// by bit replication, 2-bit colour indices, interpolated alpha for BC3,
// explicit 4-bit alpha for BC2. Blocks on the right/bottom edge that run
// past the mip's width/height still decode 4x4, but only in-bounds
// pixels are written.

#include "ios_bc_decode.h"

namespace
{

inline uint16_t read_u16(const uint8_t *p)
{
    return (uint16_t)(p[0] | (p[1] << 8));
}

inline uint32_t read_u32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

// RGB565 -> 8-bit channels, bit replication (hardware behaviour).
inline void rgb565_to_rgb8(uint16_t c, uint8_t *r, uint8_t *g, uint8_t *b)
{
    uint8_t r5 = (uint8_t)((c >> 11) & 0x1F);
    uint8_t g6 = (uint8_t)((c >> 5) & 0x3F);
    uint8_t b5 = (uint8_t)(c & 0x1F);
    *r = (uint8_t)((r5 << 3) | (r5 >> 2));
    *g = (uint8_t)((g6 << 2) | (g6 >> 4));
    *b = (uint8_t)((b5 << 3) | (b5 >> 2));
}

struct Rgba
{
    uint8_t b, g, r, a;
};

// Decode the 8-byte colour half shared by all three formats. If
// fourColour is false (DXT1 with c0 <= c1) the fourth colour is
// transparent black and every pixel that picks it gets alpha 0.
void decode_color_block(const uint8_t *block, bool fourColour, Rgba colors[4])
{
    uint16_t c0 = read_u16(block);
    uint16_t c1 = read_u16(block + 2);
    uint8_t r0, g0, b0, r1, g1, b1;
    rgb565_to_rgb8(c0, &r0, &g0, &b0);
    rgb565_to_rgb8(c1, &r1, &g1, &b1);

    colors[0] = { b0, g0, r0, 255 };
    colors[1] = { b1, g1, r1, 255 };
    if (fourColour)
    {
        colors[2] = { (uint8_t)((2 * b0 + b1) / 3), (uint8_t)((2 * g0 + g1) / 3),
                      (uint8_t)((2 * r0 + r1) / 3), 255 };
        colors[3] = { (uint8_t)((b0 + 2 * b1) / 3), (uint8_t)((g0 + 2 * g1) / 3),
                      (uint8_t)((r0 + 2 * r1) / 3), 255 };
    }
    else
    {
        colors[2] = { (uint8_t)((b0 + b1) / 2), (uint8_t)((g0 + g1) / 2),
                      (uint8_t)((r0 + r1) / 2), 255 };
        colors[3] = { 0, 0, 0, 0 };
    }
}

} // namespace

extern "C" void ios_decode_bc(const uint8_t *src, unsigned int width, unsigned int height,
                              int format, uint8_t *dst)
{
    const unsigned int blocksX = (width + 3) >> 2;
    const unsigned int blocksY = (height + 3) >> 2;
    const unsigned int blockBytes = (format == IOS_BC1) ? 8 : 16;

    for (unsigned int by = 0; by < blocksY; ++by)
    {
        for (unsigned int bx = 0; bx < blocksX; ++bx)
        {
            const uint8_t *block = src + (by * blocksX + bx) * blockBytes;
            const uint8_t *colorBlock = block;
            uint8_t alpha[16];

            if (format == IOS_BC2)
            {
                // Explicit alpha: 8 bytes, 4 bits per pixel, low nibble
                // first. Nibble n (0-15) scales to 0-255 by *17.
                for (int i = 0; i < 8; ++i)
                {
                    alpha[2 * i] = (uint8_t)((block[i] & 0x0F) * 17);
                    alpha[2 * i + 1] = (uint8_t)((block[i] >> 4) * 17);
                }
                colorBlock = block + 8;
            }
            else if (format == IOS_BC3)
            {
                // Interpolated alpha: two endpoints + 48-bit 3-bit indices.
                uint8_t a0 = block[0];
                uint8_t a1 = block[1];
                uint8_t avals[8];
                avals[0] = a0;
                avals[1] = a1;
                if (a0 > a1)
                {
                    avals[2] = (uint8_t)((6 * a0 + a1) / 7);
                    avals[3] = (uint8_t)((5 * a0 + 2 * a1) / 7);
                    avals[4] = (uint8_t)((4 * a0 + 3 * a1) / 7);
                    avals[5] = (uint8_t)((3 * a0 + 4 * a1) / 7);
                    avals[6] = (uint8_t)((2 * a0 + 5 * a1) / 7);
                    avals[7] = (uint8_t)((a0 + 6 * a1) / 7);
                }
                else
                {
                    avals[2] = (uint8_t)((4 * a0 + a1) / 5);
                    avals[3] = (uint8_t)((3 * a0 + 2 * a1) / 5);
                    avals[4] = (uint8_t)((2 * a0 + 3 * a1) / 5);
                    avals[5] = (uint8_t)((a0 + 4 * a1) / 5);
                    avals[6] = 0;
                    avals[7] = 255;
                }
                uint64_t bits = 0;
                for (int i = 0; i < 6; ++i)
                    bits |= (uint64_t)block[2 + i] << (8 * i);
                for (int i = 0; i < 16; ++i)
                    alpha[i] = avals[(bits >> (3 * i)) & 7];
                colorBlock = block + 8;
            }
            else
            {
                for (int i = 0; i < 16; ++i)
                    alpha[i] = 255;
            }

            uint16_t c0 = read_u16(colorBlock);
            uint16_t c1 = read_u16(colorBlock + 2);
            // DXT1 with c0 <= c1 uses the 3-colour + transparent mode;
            // BC2/BC3 always use four colours (alpha lives elsewhere).
            bool fourColour = (format != IOS_BC1) || (c0 > c1);
            Rgba colors[4];
            decode_color_block(colorBlock, fourColour, colors);
            uint32_t indices = read_u32(colorBlock + 4);

            for (unsigned int py = 0; py < 4; ++py)
            {
                unsigned int y = by * 4 + py;
                if (y >= height)
                    continue;
                for (unsigned int px = 0; px < 4; ++px)
                {
                    unsigned int x = bx * 4 + px;
                    if (x >= width)
                        continue;
                    unsigned int i = py * 4 + px;
                    Rgba pxOut = colors[(indices >> (2 * i)) & 3];
                    // BC1 carries its alpha in the colour table itself
                    // (colour 3 is transparent in 3-colour mode); BC2/BC3
                    // take alpha from the separate alpha block.
                    if (format != IOS_BC1)
                        pxOut.a = alpha[i];
                    uint8_t *out = dst + (y * width + x) * 4;
                    out[0] = pxOut.b;
                    out[1] = pxOut.g;
                    out[2] = pxOut.r;
                    out[3] = pxOut.a;
                }
            }
        }
    }
}
