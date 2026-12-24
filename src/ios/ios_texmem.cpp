// ios_texmem.cpp — texture-memory breakdown for the diagnostics tool.
//
// Uses the engine's own accounting: R_GetImageList enumerates every loaded
// image (GfxImage), each carrying cardMemory.platform[0] — the GPU memory
// the engine attributes to it (for our ASTC textures this is 16 bytes per
// 4x4 block, i.e. 1 byte/px, the same as DXT5; see the astc-3 fix).
// R_SumOfUsedImages gives the engine's cross-checked total, which the
// renderer already computes every frame into rg.globalstats.
//
// Guard: rg.registered is only set once R_Init has completed, which is
// after the database is up. The diagnostics timer fires from app launch
// (before WinMain finishes), so without this guard the enumeration could
// run against an uninitialised database.

#include "ios_texmem.h"
#include "ios_diag.h"

#include <gfx_d3d/r_image.h>
#include <gfx_d3d/r_init.h>
#include <gfx_d3d/r_material.h>
#include "compat/d3d9.h"

#include <algorithm>
#include <cstdio>
#include <cstring> //349 bucket names logging only

namespace {

// Format label for the top list. ASTC is what our transcoded textures
// should be; anything else on a big image is a suspect (e.g. an
// uncompressed RGBA texture that was copied through unchanged).
const char *TexMemFormatName(_D3DFORMAT fmt) {
    if (fmt == D3DFMT_ASTC4X4) return "ASTC";
    if (fmt == D3DFMT_DXT1) return "DXT1";
    if (fmt == D3DFMT_DXT3) return "DXT3";
    if (fmt == D3DFMT_DXT5) return "DXT5";
    return "other";
}

} // namespace

extern "C" long long IOS_TexMemTotalMB(void) {
    if (!rg.registered)
        return -1;
    ImageList list;
    R_GetImageList(&list);
    long long total = 0;
    for (unsigned int i = 0; i < list.count; ++i) {
        GfxImage *image = list.image[i];
        if (!image)
            continue;
        total += image->cardMemory.platform[0];
    }
    return total / (1024 * 1024);
}

extern "C" void IOS_TexMemSummary(void) {
    if (!rg.registered)
        return;

    Image_MemUsage usage;
    R_SumOfUsedImages(&usage);

    ImageList list;
    R_GetImageList(&list);

    long long total = 0;
    long long perTrack[8] = {0, 0, 0, 0, 0, 0, 0, 0};
    int count = 0;
    for (unsigned int i = 0; i < list.count; ++i) {
        GfxImage *image = list.image[i];
        if (!image)
            continue;
        // NOTE: do NOT skip Image_IsCodeImage(track) here. The engine's
        // R_SumOfUsedImages excludes "code images" (track 0, 1, 4) from its
        // total — but in this reconstruction every loaded game texture is
        // track 0, so skipping them made the summary report 0 MB / 0 images
        // even while the top-8 list showed real 2.7 MB textures. Count
        // every image; the per-track split below shows the distribution.
        int mem = image->cardMemory.platform[0];
        total += mem;
        ++count;
        int track = image->track;
        if (track < 0) track = 0;
        if (track > 7) track = 7;
        perTrack[track] += mem;
    }

    IOS_DiagNote(
        "texmem: total=%lld MB (engine %d MB) images=%d | t0=%lld t1=%lld t2=%lld t3=%lld t4+=%lld MB",
        total / (1024 * 1024), usage.total / (1024 * 1024), count,
        perTrack[0] / (1024 * 1024), perTrack[1] / (1024 * 1024),
        perTrack[2] / (1024 * 1024), perTrack[3] / (1024 * 1024),
        (perTrack[4] + perTrack[5] + perTrack[6] + perTrack[7]) / (1024 * 1024));
}

extern "C" void IOS_TexMemTop(void) {
    if (!rg.registered)
        return;

    ImageList list;
    R_GetImageList(&list);
    if (list.count == 0)
        return;

    std::sort(&list.image[0], &list.image[list.count],
              [](GfxImage *a, GfxImage *b) {
                  return a->cardMemory.platform[0] > b->cardMemory.platform[0];
              });

    int n = list.count < 8 ? (int)list.count : 8;
    for (int i = 0; i < n; ++i) {
        GfxImage *image = list.image[i];
        if (!image)
            continue;
        int mem = image->cardMemory.platform[0];
        if (mem <= 0)
            continue;
        _D3DFORMAT fmt = R_ImagePixelFormat(image);
        IOS_DiagNote("texmem top%d: %s %dx%d %s %.1f MB track=%d",
                     i + 1, image->name ? image->name : "?",
                     (int)image->width, (int)image->height,
                     TexMemFormatName(fmt),
                     mem / (1024.0 * 1024.0), (int)image->track);
    }
}

//349 tex349 logging only: residency discriminator for Cuba jetsam.
//348: Cuba burst 361MB/2s footprint2072 avail25, freeload freed 0KB.
//Count resident (cardMemory>0) by category and name bucket + top5.
//NO freeing here; menu/frontend/preview counted only, never freed.
static void Tex349Scan(long long *out8, char *buf, int n) {
    for (int i=0;i<8;i++) out8[i]=0;
    if (buf && n>0) buf[0]=0;
    if (!rg.registered) { if(buf&&n>64) snprintf(buf,n,"tex349: rendererNotReady=1 loggingOnly=1 build=349"); return; }
    ImageList list; R_GetImageList(&list);
    long long catMB[8]={0}; long long bucket[5]={0}; // menu frontend preview load other
    long long resident=0; int residentCount=0;
    GfxImage *top[5]={0};
    for (unsigned int i=0;i<list.count;i++) {
        GfxImage *im=list.image[i]; if(!im) continue;
        long long mem=im->cardMemory.platform[0]; if(mem<=0) continue;
        resident+=mem; residentCount++;
        int cat=im->category; if(cat<0)cat=0; if(cat>7)cat=7; catMB[cat]+=mem;
        const char *nm=im->name?im->name:"";
        int b=4;
        if (strstr(nm,"menu")) b=0;
        else if (strstr(nm,"frontend")) b=1;
        else if (strstr(nm,"preview")) b=2;
        else if (strstr(nm,"loadscreen")||strstr(nm,"_load")) b=3;
        bucket[b]+=mem;
        for(int k=0;k<5;k++) if(!top[k]||mem>top[k]->cardMemory.platform[0]) {
            for(int j=4;j>k;j--) top[j]=top[j-1]; top[k]=im; break; }
    }
    const long long MB=1024*1024;
    out8[0]=resident/MB; out8[1]=residentCount; out8[2]=catMB[3]/MB;
    out8[3]=bucket[0]/MB; out8[4]=bucket[1]/MB; out8[5]=bucket[2]/MB;
    out8[6]=bucket[3]/MB; out8[7]=bucket[4]/MB;
    if (buf && n>64) {
        int off=snprintf(buf,n,"tex349: residentMB=%lld resident=%d catMB=%lld,%lld,%lld,%lld,%lld,%lld,%lld,%lld menuMB=%lld frontendMB=%lld previewMB=%lld loadMB=%lld otherMB=%lld top=",
            out8[0],residentCount,catMB[0]/MB,catMB[1]/MB,catMB[2]/MB,catMB[3]/MB,catMB[4]/MB,catMB[5]/MB,catMB[6]/MB,catMB[7]/MB,
            out8[3],out8[4],out8[5],out8[6],out8[7]);
        for(int k=0;k<5&&top[k]&&off<n;k++)
            off+=snprintf(buf+off,n-off,"%s%s:%.1fMB:cat%d:%dx%d",k?",":"",top[k]->name?top[k]->name:"?",
                top[k]->cardMemory.platform[0]/(1024.0*1024.0),(int)top[k]->category,(int)top[k]->width,(int)top[k]->height);
        snprintf(buf+off,n-off," loggingOnly=1 noFree=1 build=349");
    }
}
extern "C" void IOS_Tex349Counts(long long *out8) { Tex349Scan(out8,0,0); }
extern "C" void IOS_Tex349Snapshot(char *buf, int n) { long long o[8]={0}; Tex349Scan(o,buf,n); }
