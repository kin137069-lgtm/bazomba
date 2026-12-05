// iwi_to_astc.cpp -- transcode a .IWI image file from BC (DXT1/3/5) to ASTC 4x4.
//
// The game's textures live in .IWI files inside the .iwd archives (the .ff
// loadDefs are stubs with no pixel data). The engine loads .IWI via
// Image_LoadDxtc and today decodes BC -> RGBA8 at load time (4x the RAM of
// DXT5). This tool rewrites each .IWI at BUILD time so the phone just
// uploads compressed ASTC -- no decode, no transcode on the phone.
//
// .IWI layout (GfxImageFileHeader, 48 bytes, then pixel data):
//   tag[3]="IWi", version u8, format u8, flags u8,
//   dimensions[3] i16 (width, height, depth), gamma float,
//   fileSizeForPicmip[8] i32.
//   format: 0xB=DXT1, 0xC=DXT3, 0xD=DXT5, 0x13=A16B16G16R16F.
//   Pixel data: mips SMALLEST first (mipCount-1) to LARGEST (mip 0);
//   within each mip, all faces (1 for 2D, 6 for cube). The engine's
//   Image_LoadDxtc loop reads them in exactly this order.
//   fileSizeForPicmip[p] = 48 + sum of mip sizes for mips p..mipCount-1.
//   mipCount = 1 if (flags & 2), else 1 + floor(log2(max(w,h,depth))).
//
// Output: same header with format = 0x1E (ASTC), fileSizeForPicmip[]
// recomputed for ASTC sizes, pixel data = ASTC 4x4 blocks in the same
// mip order. Non-BC formats are copied through unchanged.
// Build: g++ -O2 -std=c++17 -I<astc-encoder>/Source iwi_to_astc.cpp
//        bc_to_astc.cpp ../../src/ios/ios_bc_decode.cpp
//        <astc-encoder>/build/Source/libastcenc-native-static.a -o iwi_to_astc -lpthread
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <vector>
#include "bc_to_astc.h"

#define IWI_FORMAT_ASTC 0x1E
#define IWI_FORMAT_DXT1 0x0B
#define IWI_FORMAT_DXT3 0x0C
#define IWI_FORMAT_DXT5 0x0D

#pragma pack(push, 1)
struct IwiHeader {
    char tag[3];
    uint8_t version;
    uint8_t format;
    uint8_t flags;
    int16_t dimensions[3];
    float gamma;
    int32_t fileSizeForPicmip[8];
};
#pragma pack(pop)

static unsigned int countMipmaps(uint8_t flags, unsigned int w, unsigned int h, unsigned int d)
{
    if (flags & 2) return 1;
    unsigned int mipCount = 1;
    for (unsigned int r = 1; r < w || r < h || r < d; r *= 2) ++mipCount;
    return mipCount;
}

int main(int argc, char **argv)
{
    if (argc < 3) { fprintf(stderr, "usage: iwi_to_astc <in.iwi> <out.iwi>\n"); return 1; }
    FILE *in = fopen(argv[1], "rb");
    if (!in) { fprintf(stderr, "cannot open %s\n", argv[1]); return 1; }
    fseek(in, 0, SEEK_END);
    long fileLen = ftell(in);
    fseek(in, 0, SEEK_SET);
    std::vector<uint8_t> file((size_t)fileLen);
    if (fread(file.data(), 1, (size_t)fileLen, in) != (size_t)fileLen) {
        fprintf(stderr, "short read %s\n", argv[1]); fclose(in); return 1;
    }
    fclose(in);
    if (fileLen < 48 || memcmp(file.data(), "IWi", 3) != 0) {
        fprintf(stderr, "%s: not an IWi file\n", argv[1]); return 1;
    }
    IwiHeader hdr;
    memcpy(&hdr, file.data(), sizeof(hdr));
    uint8_t fmt = hdr.format;
    if (fmt != IWI_FORMAT_DXT1 && fmt != IWI_FORMAT_DXT3 && fmt != IWI_FORMAT_DXT5) {
        // Not BC -- copy through unchanged.
        FILE *out = fopen(argv[2], "wb");
        if (!out) { fprintf(stderr, "cannot write %s\n", argv[2]); return 1; }
        fwrite(file.data(), 1, (size_t)fileLen, out);
        fclose(out);
        printf("%s: format %u not BC, copied as-is\n", argv[1], fmt);
        return 0;
    }
    int bcFormat = (fmt == IWI_FORMAT_DXT1) ? BC_TO_ASTC_BC1
                 : (fmt == IWI_FORMAT_DXT3) ? BC_TO_ASTC_BC2 : BC_TO_ASTC_BC3;
    int bytesPerBlock = (fmt == IWI_FORMAT_DXT1) ? 8 : 16;
    unsigned int w = (unsigned int)hdr.dimensions[0];
    unsigned int h = (unsigned int)hdr.dimensions[1];
    unsigned int d = (unsigned int)hdr.dimensions[2];
    // Map type: cube if depth>1 and dimensions suggest it; the .IWI header
    // has no mapType, but the engine uses image->mapType (from the GfxImage).
    // Cube .IWI files are rare; detect by depth: depth==6 means 6 faces.
    // (2D textures have depth 1.) We handle 2D here; cube is validated below.
    unsigned int faces = 1;
    // The GfxImage mapType is not in the .IWI header. Cube maps store 6
    // faces per mip; detect them by total size matching 6 faces.
    unsigned int mipCount = countMipmaps(hdr.flags, w, h, d);
    // Compute the expected BC size for 1 face and for 6 faces; pick the one
    // that matches the file's pixel data length.
    auto bcSizeForFaces = [&](unsigned int f) {
        size_t s = 0;
        for (unsigned int m = 0; m < mipCount; m++) {
            unsigned int mw = w >> m; if (mw < 1) mw = 1;
            unsigned int mh = h >> m; if (mh < 1) mh = 1;
            s += (size_t)f * bc_to_astc_bc_size(mw, mh, bcFormat);
        }
        return s;
    };
    // Note: the .IWI pixel data is stored smallest-mip-first, but the total
    // size is the same regardless of order, so the face-count check works.
    size_t pixLen = (size_t)fileLen - 48;
    size_t bc1 = bcSizeForFaces(1), bc6 = bcSizeForFaces(6);
    if (pixLen == bc6) faces = 6;
    else if (pixLen == bc1) faces = 1;
    else {
        fprintf(stderr, "%s: pixel size %zu matches neither 1 face (%zu) nor 6 faces (%zu); w=%u h=%u mips=%u\n",
                argv[1], pixLen, bc1, bc6, w, h, mipCount);
        return 1;
    }
    (void)bytesPerBlock;

    if (bc_to_astc_init() != 0) { fprintf(stderr, "ASTC init failed\n"); return 1; }

    // Transcode mips in file order (smallest first). For each mip, all faces.
    std::vector<uint8_t> out;
    out.reserve(48 + 1024);
    // Placeholder for header; filled in at the end.
    out.resize(48);
    const uint8_t *sp = file.data() + 48;
    // ASTC sizes per mip (for fileSizeForPicmip).
    std::vector<size_t> astcMipSize(mipCount, 0);
    for (unsigned int mi = 0; mi < mipCount; mi++) {
        // File order: mip index (mipCount-1-mi) -- smallest first.
        unsigned int mipLevel = mipCount - 1 - mi;
        unsigned int mw = w >> mipLevel; if (mw < 1) mw = 1;
        unsigned int mh = h >> mipLevel; if (mh < 1) mh = 1;
        astcMipSize[mipLevel] = bc_to_astc_size(mw, mh);
        for (unsigned int f = 0; f < faces; f++) {
            size_t bcN = bc_to_astc_bc_size(mw, mh, bcFormat);
            size_t astcN = bc_to_astc_size(mw, mh);
            size_t oldSize = out.size();
            out.resize(oldSize + astcN);
            size_t got = bc_to_astc(sp, mw, mh, bcFormat, out.data() + oldSize);
            if (got != astcN) {
                fprintf(stderr, "%s: transcode failed at mip %u face %u\n", argv[1], mipLevel, f);
                bc_to_astc_shutdown();
                return 1;
            }
            sp += bcN;
        }
    }
    bc_to_astc_shutdown();

    // Rewrite the header: format ASTC, fileSizeForPicmip recomputed.
    // fileSizeForPicmip[p] = 48 + sum of ASTC sizes for mips p..mipCount-1.
    // astcMipSize[] is per FACE, so multiply by the face count: a cube map
    // (6 faces) holds 6x the pixels of a 2D texture of the same size.
    // (Bug found 2026-12-05: the old code forgot the * faces, so every
    // cube/skybox .iwi shipped with fileSizeForPicmip[0] == 1/6 of the
    // real file size, and the engine rejected it as invalid at the end
    // of the opening cutscene when the Cuba level loads its skybox.)
    IwiHeader outHdr = hdr;
    outHdr.format = IWI_FORMAT_ASTC;
    for (int p = 0; p < 8; p++) {
        size_t s = 48;
        for (unsigned int m = (unsigned int)p; m < mipCount; m++) s += astcMipSize[m] * faces;
        // If p >= mipCount, no mips are loaded; size is just the header.
        outHdr.fileSizeForPicmip[p] = (int32_t)s;
    }
    memcpy(out.data(), &outHdr, sizeof(outHdr));

    FILE *outF = fopen(argv[2], "wb");
    if (!outF) { fprintf(stderr, "cannot write %s\n", argv[2]); return 1; }
    fwrite(out.data(), 1, out.size(), outF);
    fclose(outF);
    printf("%s: DXT%u %ux%u mips=%u faces=%u -> ASTC %zu bytes (was %ld)\n",
           argv[1], (fmt == IWI_FORMAT_DXT1 ? 1 : (fmt == IWI_FORMAT_DXT3 ? 3 : 5)),
           w, h, mipCount, faces, out.size(), fileLen);
    return 0;
}
