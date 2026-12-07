// ios_census.cpp -- Phase 0 census for the native Metal renderer (DESIGN.md §9).
//
// Throwaway measurement build (still DXVK). No rendering changes.
//
// What it measures:
//   1. Distinct VS/PS count after zone load (own counters -- note:
//      mtlLoadGlob.vertexShaderCount/pixelShaderCount are only bumped on
//      the dev compile path (Material_GetVertexShader), which never runs
//      on iOS; the runtime path is Load_CreateMaterial* from the fastfile,
//      so the census counts there instead).
//   2. Opcode census: a small standalone DXBC walker that histograms
//      opcodes per shader, replicating the token-advance logic of the
//      in-tree translator (src/nx/nx_d3d9_shader.cpp, main loop):
//      opcode = token & 0xFFFF, instruction length = (token >> 24) & 0xF
//      DWORDs after the opcode token, COMMENT skips (token >> 16) & 0x7FFF
//      DWORDs, END (0xFFFF) stops. The translator itself was NOT compiled
//      in: its header wants <d3d9.h> and it builds a full GLSL string per
//      shader (CPU + alloc churn on the load path) that this census would
//      throw away. The walker records exactly what the decision needs:
//      per-opcode totals + per-opcode distinct-shader counts, and the
//      translator's unknownOps equivalent (CALL/CALLNZ/RET/SETP plus any
//      opcode emitInstr() has no case for) with the first unknown opcode
//      per shader.
//   3. Format census: which D3DFMT values reach CreateTexture /
//      CreateVolumeTexture / CreateCubeTexture (hooked at the engine-side
//      Image_Create*_PC funnels + the direct INTZ / resolve / MJPEG sites).
//   4. Per-frame constant-upload volume: bytes passed to
//      SetVertexShaderConstantF / SetPixelShaderConstantF.
//   5. Draw-call / triangle counts per frame, from the existing
//      primStats infrastructure (RB_Stats_TotalPrimCount /
//      RB_Stats_TotalTriCount, read at RB_EndFrame).
//
// All output via IOS_DiagNote, prefixed "census:".
#include "ios_census.h"
#include "ios_diag.h"

#include <string.h>
#include <stdio.h>
#include <stdint.h>
#include <time.h>

namespace {

// ---------------------------------------------------------------------------
// Small utilities
// ---------------------------------------------------------------------------

double census_now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

uint64_t census_hash_name(int isPixel, const char *name)
{
    // FNV-1a over "vs:"/"ps:" + name. Collisions are negligible for a census.
    uint64_t h = 1469598103934665603ULL;
    const char *p = isPixel ? "ps:" : "vs:";
    while (*p) { h ^= (unsigned char)*p++; h *= 1099511628211ULL; }
    p = name;
    if (p) while (*p) { h ^= (unsigned char)*p++; h *= 1099511628211ULL; }
    return h;
}

// ---------------------------------------------------------------------------
// Shader census state
// ---------------------------------------------------------------------------

const int kMaxSeenShaders = 8192;
uint64_t s_seenHashes[kMaxSeenShaders];
unsigned s_seenCount = 0;
unsigned s_seenOverflow = 0;

unsigned s_vsCount = 0, s_psCount = 0;           // distinct shaders seen
unsigned s_vsTokens = 0, s_psTokens = 0;         // total DXBC DWORDs
unsigned s_malformed = 0;                        // streams that failed the version check / truncated
unsigned s_vsUnknownShaders = 0, s_psUnknownShaders = 0;
unsigned s_vsUnknownOps = 0, s_psUnknownOps = 0;

// Per-opcode totals and distinct-shader counts, [stage][opcode].
unsigned s_opHist[2][256];
unsigned s_opShaderCount[2][256];

struct Offender {
    char name[96];
    unsigned isPixel;
    unsigned unknownOps;
    unsigned firstUnknownOp;
    unsigned tokens;
};
const int kMaxOffenders = 48;
Offender s_offenders[kMaxOffenders];
unsigned s_offenderCount = 0;

unsigned s_dumpedVs = 0, s_dumpedPs = 0; // counts at the last dump (for "new since" deltas)
int s_shaderDirty = 0;

// Opcode classes, mirroring src/nx/nx_d3d9_shader.cpp:
//   1 = the translator handles it (emitInstr case, or a structural op in
//       its main loop: DCL/DEF/DEFI/IF/LOOP/...)
//   2 = skipped but NOT counted in unknownOps (DEFB, LABEL)
//   0 = counted in unknownOps (CALL/CALLNZ/RET/SETP, or anything
//       emitInstr() has no case for and falls into its default).
int census_op_class(unsigned op)
{
    switch (op) {
        // emitInstr() cases + TEXKILL/MOVA pre-checks
        case 1: case 2: case 3: case 4: case 5: case 6: case 7: case 8:
        case 9: case 10: case 11: case 12: case 13: case 14: case 15:
        case 18: case 19: case 32: case 35: case 36: case 37: case 46:
        case 65: case 66: case 88: case 90: case 91: case 92: case 93:
        case 95:
        // structural ops handled in the translator's main loop
        case 27: case 29: case 31: case 38: case 39: case 40: case 41:
        case 42: case 43: case 44: case 45: case 48: case 81:
            return 1;
        case 30: case 47: // LABEL / DEFB: skipped, not counted
            return 2;
        default:
            return 0;
    }
}

const char *census_op_name(unsigned op)
{
    switch (op) {
        case 1: return "MOV"; case 2: return "ADD"; case 3: return "SUB";
        case 4: return "MAD"; case 5: return "MUL"; case 6: return "RCP";
        case 7: return "RSQ"; case 8: return "DP3"; case 9: return "DP4";
        case 10: return "MIN"; case 11: return "MAX"; case 12: return "SLT";
        case 13: return "SGE"; case 14: return "EXP"; case 15: return "LOG";
        case 18: return "LRP"; case 19: return "FRC"; case 25: return "CALL";
        case 26: return "CALLNZ"; case 27: return "LOOP"; case 28: return "RET";
        case 29: return "ENDLOOP"; case 30: return "LABEL"; case 31: return "DCL";
        case 32: return "POW"; case 35: return "ABS"; case 36: return "NRM";
        case 37: return "SINCOS"; case 38: return "REP"; case 39: return "ENDREP";
        case 40: return "IF"; case 41: return "IFC"; case 42: return "ELSE";
        case 43: return "ENDIF"; case 44: return "BREAK"; case 45: return "BREAKC";
        case 46: return "MOVA"; case 47: return "DEFB"; case 48: return "DEFI";
        case 65: return "TEXKILL"; case 66: return "TEXLD"; case 81: return "DEF";
        case 88: return "CMP"; case 90: return "DP2ADD"; case 91: return "DSX";
        case 92: return "DSY"; case 93: return "TEXLDD"; case 94: return "SETP";
        case 95: return "TEXLDL";
        default: return 0;
    }
}

// Walk one DXBC token stream. Returns false when the stream is not a
// vs_3_0 / ps_3_0 token stream at all. Fills the histograms for this
// shader and reports its unknown-op count + first unknown opcode.
bool census_walk_shader(int isPixel, const unsigned int *tok, unsigned tokenCount,
                        unsigned *outUnknownOps, unsigned *outFirstUnknownOp)
{
    unsigned unknownOps = 0, firstUnknownOp = 0;
    unsigned char seenOp[256];
    memset(seenOp, 0, sizeof(seenOp));

    if (!tok || tokenCount < 2)
        return false;
    unsigned ver = tok[0];
    if (((ver >> 16) != 0xFFFE) && ((ver >> 16) != 0xFFFF))
        return false; // not a shader token stream

    unsigned i = 1;
    while (i < tokenCount) {
        unsigned t = tok[i++];
        unsigned op = t & 0xFFFF;
        if (op == 0xFFFF) // END
            break;
        if (op == 0xFFFE) { // COMMENT: skip (token >> 16) & 0x7FFF DWORDs
            i += (t >> 16) & 0x7FFF;
            continue;
        }
        unsigned len = (t >> 24) & 0xF; // DWORDs after the opcode token
        if (op < 256) {
            s_opHist[isPixel ? 1 : 0][op]++;
            if (!seenOp[op]) {
                seenOp[op] = 1;
                s_opShaderCount[isPixel ? 1 : 0][op]++;
            }
        }
        if (census_op_class(op) == 0) {
            if (!unknownOps++)
                firstUnknownOp = op;
        }
        i += len;
        if (i > tokenCount)
            return false; // truncated stream (length ran past the end)
    }
    *outUnknownOps = unknownOps;
    *outFirstUnknownOp = firstUnknownOp;
    return true;
}

// ---------------------------------------------------------------------------
// Format census state
// ---------------------------------------------------------------------------

struct FormatEntry {
    unsigned fmt;
    int kind; // 0 = 2D, 1 = volume, 2 = cube, 3 = other direct CreateTexture
    unsigned count;
};
const int kMaxFormats = 64;
FormatEntry s_formats[kMaxFormats];
unsigned s_formatCount = 0;
int s_formatDirty = 0;

const char *census_kind_name(int kind)
{
    switch (kind) {
        case 0: return "2D";
        case 1: return "volume";
        case 2: return "cube";
        default: return "other";
    }
}

const char *census_fmt_name(unsigned fmt, char *buf, unsigned size)
{
    switch (fmt) {
        case 21: return "A8R8G8B8";
        case 22: return "X8R8G8B8";
        case 23: return "R5G6B5";
        case 25: return "A1R5G5B5";
        case 28: return "A8";
        case 50: return "L8";
        case 75: return "D24S8";
        case 113: return "A16B16G16R16F";
        case 114: return "R32F";
        case 0x31545844u: return "DXT1";  // MAKEFOURCC('D','X','T','1')
        case 0x33545844u: return "DXT3";
        case 0x35545844u: return "DXT5";
        case 0x43545341u: return "ASTC4X4"; // MAKEFOURCC('A','S','T','C')
        case 1515474505u: return "INTZ";
        default:
            snprintf(buf, size, "fmt0x%08X", fmt);
            return buf;
    }
}

// ---------------------------------------------------------------------------
// Per-frame state (constant uploads + draws/tris)
// ---------------------------------------------------------------------------

unsigned long long s_frameVSBytes = 0, s_framePSBytes = 0;
unsigned s_frameVSCalls = 0, s_framePSCalls = 0;

double s_winStart = 0;
double s_lastCensusDump = 0;
unsigned s_winFrames = 0;
unsigned long long s_winVSBytes = 0, s_winPSBytes = 0;
unsigned s_winVSCalls = 0, s_winPSCalls = 0;
unsigned s_winPrims = 0, s_winTris = 0;

} // namespace

extern "C" {

void IOS_CensusShader(int isPixel, const char *name, const unsigned int *program, unsigned int programSizeDwords)
{
    uint64_t h = census_hash_name(isPixel, name);
    for (unsigned i = 0; i < s_seenCount; ++i) {
        if (s_seenHashes[i] == h)
            return; // already counted (device reset / lazy re-create)
    }
    if (s_seenCount >= (unsigned)kMaxSeenShaders) {
        ++s_seenOverflow;
        return;
    }
    s_seenHashes[s_seenCount++] = h;

    unsigned unknownOps = 0, firstUnknownOp = 0;
    if (!census_walk_shader(isPixel, program, programSizeDwords, &unknownOps, &firstUnknownOp)) {
        ++s_malformed;
        return;
    }
    if (isPixel) {
        ++s_psCount;
        s_psTokens += programSizeDwords;
        s_psUnknownOps += unknownOps;
        if (unknownOps)
            ++s_psUnknownShaders;
    } else {
        ++s_vsCount;
        s_vsTokens += programSizeDwords;
        s_vsUnknownOps += unknownOps;
        if (unknownOps)
            ++s_vsUnknownShaders;
    }
    if (unknownOps && s_offenderCount < (unsigned)kMaxOffenders) {
        Offender *o = &s_offenders[s_offenderCount++];
        snprintf(o->name, sizeof(o->name), "%s", name ? name : "?");
        o->isPixel = (unsigned)isPixel;
        o->unknownOps = unknownOps;
        o->firstUnknownOp = firstUnknownOp;
        o->tokens = programSizeDwords;
    }
    s_shaderDirty = 1;
}

void IOS_CensusTextureFormat(unsigned int fmt, int kind)
{
    for (unsigned i = 0; i < s_formatCount; ++i) {
        if (s_formats[i].fmt == fmt && s_formats[i].kind == kind) {
            ++s_formats[i].count;
            return;
        }
    }
    if (s_formatCount < (unsigned)kMaxFormats) {
        s_formats[s_formatCount].fmt = fmt;
        s_formats[s_formatCount].kind = kind;
        s_formats[s_formatCount].count = 1;
        ++s_formatCount;
    }
    s_formatDirty = 1;
}

void IOS_CensusConstUpload(int isPixel, unsigned int rowCount)
{
    // One float4 register = 16 bytes.
    if (isPixel) {
        s_framePSBytes += (unsigned long long)rowCount * 16ULL;
        ++s_framePSCalls;
    } else {
        s_frameVSBytes += (unsigned long long)rowCount * 16ULL;
        ++s_frameVSCalls;
    }
}

void IOS_CensusFrameEnd(int primCount, int triCount)
{
    double now = census_now();
    if (s_winStart == 0) {
        s_winStart = now;
        s_lastCensusDump = now;
    }

    // Fold this frame into the 1-second window, then reset per-frame state.
    s_winFrames++;
    s_winVSBytes += s_frameVSBytes;
    s_winPSBytes += s_framePSBytes;
    s_winVSCalls += s_frameVSCalls;
    s_winPSCalls += s_framePSCalls;
    s_winPrims += (unsigned)(primCount < 0 ? 0 : primCount);
    s_winTris += (unsigned)(triCount < 0 ? 0 : triCount);
    s_frameVSBytes = s_framePSBytes = 0;
    s_frameVSCalls = s_framePSCalls = 0;

    double elapsed = now - s_winStart;
    if (elapsed >= 1.0 && s_winFrames > 0) {
        unsigned n = s_winFrames;
        IOS_DiagNote("census: frame avg over %u frames (%.2fs): draws/frame=%u tris/frame=%u "
                     "vs-const=%llu B/frame (%u calls) ps-const=%llu B/frame (%u calls) "
                     "total-const=%llu B/frame",
                     n, elapsed,
                     s_winPrims / n, s_winTris / n,
                     s_winVSBytes / n, s_winVSCalls / n,
                     s_winPSBytes / n, s_winPSCalls / n,
                     (s_winVSBytes + s_winPSBytes) / n);
        s_winStart = now;
        s_winFrames = 0;
        s_winVSBytes = s_winPSBytes = 0;
        s_winVSCalls = s_winPSCalls = 0;
        s_winPrims = s_winTris = 0;
    }

    // Dump the shader/format census ~5 s after new shaders/formats
    // arrived (covers zone load without any console typing).
    if ((s_shaderDirty || s_formatDirty) && now - s_lastCensusDump >= 5.0) {
        IOS_CensusDump();
        s_lastCensusDump = now;
    }
}

void IOS_CensusDump(void)
{
    unsigned newVs = s_vsCount - s_dumpedVs;
    unsigned newPs = s_psCount - s_dumpedPs;
    IOS_DiagNote("census: shaders distinct vs=%u ps=%u (new since last dump vs=%u ps=%u) "
                 "tokens vs=%u ps=%u malformed=%u seen-overflow=%u",
                 s_vsCount, s_psCount, newVs, newPs,
                 s_vsTokens, s_psTokens, s_malformed, s_seenOverflow);
    IOS_DiagNote("census: shader-unknown vs=%u shaders %u ops | ps=%u shaders %u ops "
                 "(translator unknownOps: CALL/CALLNZ/RET/SETP + unhandled opcodes)",
                 s_vsUnknownShaders, s_vsUnknownOps,
                 s_psUnknownShaders, s_psUnknownOps);

    unsigned distinctVs = 0, distinctPs = 0;
    for (unsigned op = 0; op < 256; ++op) {
        if (s_opHist[0][op]) ++distinctVs;
        if (s_opHist[1][op]) ++distinctPs;
    }
    IOS_DiagNote("census: opcodes distinct vs=%u ps=%u", distinctVs, distinctPs);

    // Only the opcodes the translator does NOT handle (class 0): these
    // decide how much of the Option B fallback (DXBC->SPIR-V->MSL) is
    // needed. Handled opcodes are not printed.
    for (unsigned op = 0; op < 256; ++op) {
        if (census_op_class(op) != 0)
            continue;
        unsigned totVs = s_opHist[0][op], totPs = s_opHist[1][op];
        if (!totVs && !totPs)
            continue;
        const char *nm = census_op_name(op);
        char opbuf[16];
        if (!nm) {
            snprintf(opbuf, sizeof(opbuf), "op%u", op);
            nm = opbuf;
        }
        IOS_DiagNote("census: opcode %s vs-shaders=%u vs-total=%u ps-shaders=%u ps-total=%u",
                     nm,
                     s_opShaderCount[0][op], totVs,
                     s_opShaderCount[1][op], totPs);
    }

    unsigned shown = s_offenderCount < 24u ? s_offenderCount : 24u;
    for (unsigned i = 0; i < shown; ++i) {
        const Offender *o = &s_offenders[i];
        const char *nm = census_op_name(o->firstUnknownOp);
        char opbuf[16];
        if (!nm) {
            snprintf(opbuf, sizeof(opbuf), "op%u", o->firstUnknownOp);
            nm = opbuf;
        }
        IOS_DiagNote("census: unknown-op %s %s unknownOps=%u firstUnknown=%s tokens=%u",
                     o->isPixel ? "ps" : "vs", o->name,
                     o->unknownOps, nm, o->tokens);
    }
    if (s_offenderCount > shown)
        IOS_DiagNote("census: unknown-op ... and %u more offenders (first 24 shown)", s_offenderCount - shown);

    for (unsigned i = 0; i < s_formatCount; ++i) {
        char fmtbuf[24];
        IOS_DiagNote("census: format %s %s count=%u",
                     census_kind_name(s_formats[i].kind),
                     census_fmt_name(s_formats[i].fmt, fmtbuf, sizeof(fmtbuf)),
                     s_formats[i].count);
    }

    s_dumpedVs = s_vsCount;
    s_dumpedPs = s_psCount;
    s_shaderDirty = 0;
    s_formatDirty = 0;
}

void IOS_Census_f(void)
{
    IOS_CensusDump();
}

} // extern "C"
