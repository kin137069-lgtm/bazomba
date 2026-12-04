// bc_to_astc.cpp -- BC (DXT1/3/5) -> ASTC 4x4 transcoder for the .kbz converter.
//
// See bc_to_astc.h. Build-time only (runs on the PC, not the phone):
// the converter calls this for every BC texture so the .kbz carries ASTC
// and the phone just uploads it -- no decode, no transcode at load or
// mid-play.

#include "bc_to_astc.h"

#include <cstdlib>
#include <cstring>

// The BC decoder is pure C++ (only <stdint.h>); compile it straight in.
#include "../../src/ios/ios_bc_decode.h"
#include "astcenc.h"

namespace
{

astcenc_context *g_ctx = nullptr;

// The decoder outputs D3DFMT_A8R8G8B8 (per-pixel bytes B,G,R,A). astcenc
// reads its input as RGBA (byte0=R). This swizzle maps the decoder's
// layout to true RGBA: out R = in byte2, out G = in byte1, out B = in
// byte0, out A = in byte3.
const astcenc_swizzle g_swizzle = {
    ASTCENC_SWZ_B, ASTCENC_SWZ_G, ASTCENC_SWZ_R, ASTCENC_SWZ_A
};

} // namespace

int bc_to_astc_init(void)
{
    if (g_ctx) return 0;
    astcenc_config config;
    astcenc_error err = astcenc_config_init(ASTCENC_PRF_LDR_SRGB, 4, 4, 1,
                                            ASTCENC_PRE_MEDIUM, 0, &config);
    if (err != ASTCENC_SUCCESS) return -1;
    err = astcenc_context_alloc(&config, 1, &g_ctx, nullptr);
    if (err != ASTCENC_SUCCESS) { g_ctx = nullptr; return -1; }
    return 0;
}

void bc_to_astc_shutdown(void)
{
    if (g_ctx) { astcenc_context_free(g_ctx); g_ctx = nullptr; }
}

size_t bc_to_astc(const uint8_t *bcData, unsigned int width, unsigned int height,
                  int format, uint8_t *astcOut)
{
    if (!g_ctx || !bcData || !astcOut || width == 0 || height == 0) return 0;
    if (format < BC_TO_ASTC_BC1 || format > BC_TO_ASTC_BC3) return 0;

    // Decode BC -> RGBA8 (decoder output is B,G,R,A per pixel).
    size_t rgbaSize = (size_t)width * height * 4;
    uint8_t *rgba = (uint8_t *)malloc(rgbaSize);
    if (!rgba) return 0;
    ios_decode_bc(bcData, width, height, format, rgba);

    astcenc_image img;
    memset(&img, 0, sizeof(img));
    img.dim_x = width;
    img.dim_y = height;
    img.dim_z = 1;
    img.data_type = ASTCENC_TYPE_U8;
    img.data = (void **)malloc(sizeof(void *));
    if (!img.data) { free(rgba); return 0; }
    img.data[0] = rgba;

    size_t outSize = bc_to_astc_size(width, height);
    astcenc_error err = astcenc_compress_image(g_ctx, &img, &g_swizzle,
                                               astcOut, outSize, 0);
    free(img.data);
    free(rgba);
    if (err != ASTCENC_SUCCESS) return 0;
    return outSize;
}
