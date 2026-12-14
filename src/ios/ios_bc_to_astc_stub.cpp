// ios_bc_to_astc_stub.cpp -- build 206 item101 mpconvert206.
// The in-app ff converter (tools/ffconv/convert.cpp, FFCONV_INAPP) calls
// bc_to_astc_* to transcode BC textures to ASTC. The astcenc encoder is
// not vendored in this repo, so on-phone conversion keeps BC textures
// as-is: tGfxImageLoadDef's documented fallback. The engine already
// decodes BC -> BGRA8 at texture upload (ios_bc_decode), so the .kbz is
// valid and playable; it just costs more texture RAM than a PC-made
// ASTC .kbz. Returning 0 here is what selects that fallback per mip.
#include <cstddef>
extern "C" {
int bc_to_astc_init(void) { return -1; } // no encoder in-app: BC kept
void bc_to_astc_shutdown(void) {}
size_t bc_to_astc(const unsigned char *, unsigned int, unsigned int, int,
                  unsigned char *) { return 0; }
}
