extern "C" char g_sessionArchivePath[1024] = {0};
extern "C" void IOS_Verdict(int,const char*,const char*,const char*,...);
extern "C" void IOS_Crumb200(int,int);
// metal_shader.mm — DXBC -> MSL translator + on-device compile + persistent
// cache for the native Metal backend.
//
// Retarget of src/nx/nx_d3d9_shader.cpp (DXBC -> GLSL ES 3.00, proven
// against this engine's real shaders) to Metal Shading Language 2.4.
// The token walk, opcode semantics, source modifiers, relative addressing
// (c[a0.x+N] bone matrices), texld flavours, alpha test and half-pixel
// handling are copied from that translator; only the emission is MSL.
// Do NOT edit src/nx/nx_d3d9_shader.cpp — the Switch null backend uses it.
//
// Census (Phase 0, Campaign): distinct vs=984 ps=6088 (~7,700 shaders),
// 0 malformed, 0 unknown ops, 25 vs / 34 ps distinct opcodes. The
// translator below covers every opcode the census saw; anything else is
// counted in unknownOps and logged loudly (the correctness canary).
//
// --- MSL binding contract (reconciled with the draws agent) ----------------
//   Function names:  vertex_main (VS), fragment_main (PS) — fixed, the
//                    draws agent looks them up by name.
//   Vertex inputs:   struct vertex_in { float4 <name> [[attribute(N)]] }
//                    N = NX_ShaderAttribLocation usage/usageIndex -> location
//                    (values IDENTICAL to nx_d3d9_shader.cpp; the draws
//                    agent copies the same table for its vertex descriptor).
//                    All inputs are float4; the descriptor must supply
//                    4-component formats (normalized for COLOR/BLENDINDICES).
//   Varyings:        struct vertex_out { float4 position [[position]];
//                    float4 v_<USAGE><i> [[user(locK)]] ... } — K from a
//                    canonical (usage,index) order, identical in VS and PS,
//                    so the two stages agree. The PS reads the struct via
//                    [[stage_in]]; its `position` member is the fragment
//                    coordinate (gl_FragCoord equivalent) used for vPos.
//   Constants:       constant float4 *vsc [[buffer(30)]] (VS)
//                    constant float4 *psc [[buffer(29)]] (PS)
//                    Pointer (not a fixed array): the draws agent sizes the
//                    buffer from sh->maxConst ((maxConst+1)*16 B, 4 KB when
//                    relative addressing is used, maxConst == 255). Omitted
//                    entirely when the shader reads no constants.
//   Uniforms:        constant shader_uniforms &u [[buffer(3)]] (both stages)
//                      struct shader_uniforms { float2 halfPixel;
//                                               int alphaTestFunc;
//                                               float alphaRef; };  // 16 B
//                    The draws agent binds 16 B at buffer(3) for every draw:
//                      halfPixel = (-1/W, 1/H) of the viewport (same value
//                      as the null backend's nxHalfPixel);
//                      alphaTestFunc = D3DRS_ALPHATESTENABLE ?
//                                      D3DRS_ALPHAFUNC : 0 (D3DCMP_*),
//                      alphaRef = (D3DRS_ALPHAREF & 0xFF) / 255.0f.
//   Textures:        PS: texture2d<float> sN [[texture(N)]] (N = 0..15)
//                    VS: texture2d<float> svN [[texture(16+N)]] (N = 0..3)
//                    Cube -> texturecube<float>, volume -> texture3d<float>.
//   Samplers:        sampler sN_sampler [[sampler(N)]] /
//                    sampler svN_sampler [[sampler(16+N)]], matching the
//                    texture indices.
//   Alpha test:      epilogue discard_fragment() on uAlphaTestFunc/uAlphaRef
//                    (D3DCMP_*), exactly as the GLSL translator does.
//   Half-pixel:      out.position.xy += u.halfPixel * out.position.w.
//                    Metal clip space matches D3D9 (z in [0,1]) — the
//                    GLSL-only z-remap and y-flip are DELETED, not translated.
//                    The SIGN of halfPixel is unverified on Metal: the
//                    literal copy of the null-backend value (-1/W, 1/H)
//                    reproduces the GLSL path's net window-space shift, but
//                    the D3D9-exact value may be (+1/W, -1/H) — the sign
//                    lives in the uniform, not in this translator, so the
//                    device test can flip it without touching this file.
//                    VERIFY against a known 2D draw (DESIGN.md §3 risk 3).
//   Depth output:    oDepth -> fragment_out.depth [[depth(any)]].
//   vFace:           bool frontFacing [[front_facing]] (only when used).
//
// --- Persistent cache ------------------------------------------------------
//   Location: Documents/BO1/metal (Metal_CacheDir) — next to the game
//   data, persistent across app deletion. Was Library/Application
//   Support/BO1/metal (ARCHIVEFIX 2026-12-10: the player deletes the
//   app/cache every test, wiping Library/ — the archive never survived
//   to serve a second launch).
//   Source files (REQUIRED durable cache — must work):
//     <Metal_CacheDir()>/<tag>-<16 hex FNV-1a>-vs.metal
//     <Metal_CacheDir()>/<tag>-<16 hex FNV-1a>-ps.metal
//     Key = FNV-1a 64-bit over the token stream (incl. the version DWORD)
//     + the stage bit; the tag is the translator version — bump it to
//     invalidate every cached source at once (msl1 -> msl2 on 2026-12-08:
//     msl1 sources cached buffer(31) and poisoned the buffer(29) fix).
//   Compiled pipelines (best-effort): one MTLBinaryArchive per session,
//     <Metal_CacheDir()>/pipelines-<tag>.metallibarchive, loaded lazily
//     once. ARCHIVEFIX2 (2026-12-11): the archive is populated ONLY via
//     addRenderPipelineFunctionsWithDescriptor at pipeline creation
//     (Metal_CreateRenderPipeline below). The old per-shader
//     addFunctionWithDescriptor stored NOTHING — that API only stores
//     visible/intersection functions, not vertex/fragment entry points —
//     so serialize failed "Nothing to serialize" 2,748x in the
//     2026-12-11 13:42 log and every launch recompiled everything.
//     Pipeline creation consults the archive via desc.binaryArchives;
//     when the archive was loaded from disk, creation first tries
//     MTLPipelineOptionFailOnBinaryArchiveMiss so hits/misses are
//     counted honestly (shadersum archive=/miss=). NOTE: functions
//     still source-compile per session (newLibraryWithSource) — the
//     archive saves the backend PSO compile, not the function compile;
//     the MSL source cache above is what skips re-translation.
//     Serialized throttled (only if >5 s since the last serialize,
//     success OR failure — failure backs off too) or on
//     Metal_FlushShaderCache().
//   Compile is SYNCHRONOUS on first use (Phase 1); the render thread
//   blocks — expected, async compilation is a later phase.
//
// --- Bytecode ownership ----------------------------------------------------
//   CreateVertexShader/CreatePixelShader store a BORROWED loadDef pointer.
//   Metal_CompileShader mallocs its own copy of the token stream, stores it
//   in sh->bytecode (+ sh->bytecodeSize in DWORDs), and frees any previous
//   owned copy on re-compile. Ownership is tracked in a file-static set
//   (the header cannot be edited — see report). Metal_FreeShader() frees
//   the owned copy + mslSource; the coordinator should wire it into the
//   shader destroy path (one line in metal_internal.h's nxDestroy lambda),
//   otherwise the ~4 KB/shader copy leaks when a shader is destroyed
//   (bounded: ~28 MB worst case per full zone cycle, shaders normally live
//   for the session).
//
// --- Reflection ------------------------------------------------------------
//   Filled into MetalShader from the translation: constMask (bit N: const
//   register N is read), samplerMask, samplerDim, maxConst,
//   usesRelativeAddressing, unknownOps. NOTE: MetalShader::samplerDim uses
//   the header's encoding (0=unknown, 1=2D, 2=cube, 3=volume), NOT the
//   translator's D3DSTT values (2=2D, 3=cube, 4=volume) — the mapping
//   happens in Metal_FillReflection below. The draws agent reads the
//   header encoding.

#include <windows.h>
#include <win32/win_shared.h> // build Q: Sys_Milliseconds (shadercompile t=)
#include "../ios_diag.h" // RAMCAP1MS compile gate

#include "metal_internal.h"

#include <atomic>
#include <chrono>
#include <dirent.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <list>
#include <malloc/malloc.h> // RAMCAP2300 relief after prior-archive release
#include <os/proc.h> // RAMGATE263 availMB in gate verdict
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <thread>
#include <condition_variable>
#include <deque>
#include <unordered_map>
#include <unordered_set>
#include <vector> // SESSIONARCHIVE
#include <algorithm> // SESSIONARCHIVE sort
#include <ctime> // SESSIONARCHIVE epoch name

// PROBES1 P8 (metalsum): counters owned by this file (externs in
// metal_internal.h). All updates happen under g_shaderMutex; the
// atomics exist for the diag-thread emit. Archive hit/miss/add
// numbers are NOT duplicated: they live in g_pipelineArchive*
// below and are read via Metal_GetArchiveCounts.
std::atomic<uint64_t> g_metalMemCpuShaderBytes{0};
std::atomic<unsigned> g_metalMemLibCount{0};
std::atomic<unsigned> g_metalMemFnCacheCount{0};

namespace {

// --- DX9 bytecode constants (documented format) ---
enum {  // opcodes (token & 0xFFFF) -- D3DSIO_*
    OP_MOV = 1, OP_ADD = 2, OP_SUB = 3, OP_MAD = 4, OP_MUL = 5, OP_RCP = 6, OP_RSQ = 7,
    OP_DP3 = 8, OP_DP4 = 9, OP_MIN = 10, OP_MAX = 11, OP_SLT = 12, OP_SGE = 13,
    OP_EXP = 14, OP_LOG = 15, OP_LRP = 18, OP_FRC = 19,
    OP_CALL = 25, OP_CALLNZ = 26, OP_LOOP = 27, OP_RET = 28, OP_ENDLOOP = 29, OP_LABEL = 30,
    OP_POW = 32, OP_ABS = 35, OP_NRM = 36, OP_SINCOS = 37,
    OP_REP = 38, OP_ENDREP = 39, OP_IF = 40, OP_IFC = 41, OP_ELSE = 42, OP_ENDIF = 43,
    OP_BREAK = 44, OP_BREAKC = 45, OP_MOVA = 46, OP_DEFB = 47, OP_DEFI = 48,
    OP_TEXKILL = 65, OP_TEXLD = 66, OP_CMP = 88, OP_DP2ADD = 90, OP_SETP = 94,
    OP_DSX = 91, OP_DSY = 92, OP_TEXLDD = 93, OP_TEXLDL = 95,
    OP_DCL = 31, OP_DEF = 81, OP_COMMENT = 0xFFFE, OP_END = 0xFFFF,
};
enum {  // register types
    RT_TEMP = 0, RT_INPUT = 1, RT_CONST = 2, RT_TEXTURE = 3, RT_RASTOUT = 4,
    RT_ATTROUT = 5, RT_OUTPUT = 6, RT_COLOROUT = 8, RT_DEPTHOUT = 9, RT_SAMPLER = 10,
    RT_MISCTYPE = 17,   // ps_3.0 vPos (reg 0 = pixel position) / vFace (reg 1)
};

struct Operand { int type, reg, swizzle, writemask, mod, dmod;
                 bool rel = false; int relComp = 0; };  // c[a0.<relComp> + reg]

Operand decodeParam(DWORD t) {
    Operand o;
    o.reg       = (int)(t & 0x7FF);
    o.type      = (int)(((t >> 28) & 0x7) | ((t & 0x1800) >> 8));
    o.writemask = (int)((t >> 16) & 0xF);
    o.swizzle   = (int)((t >> 16) & 0xFF);
    o.mod       = (int)((t >> 24) & 0xF);   // source modifier (D3DSPSM_*)
    o.dmod      = (int)((t >> 20) & 0xF);   // dest modifier (_sat = bit 0)
    return o;
}

// Decode one parameter at tok[off], knowing `avail` DWORDs remain in this
// instruction. Returns DWORDs consumed, or -1 when the parameter (incl. a
// relative-addressing address token) overruns the instruction. The GLSL
// translator's decodeParamRel has no bound; this one cannot read past the
// end of the owned token copy.
int decodeParamRelChecked(const DWORD *tok, int off, int avail, Operand &o) {
    if (off >= avail) return -1;
    o = decodeParam(tok[off]);
    if (tok[off] & 0x2000) {                  // D3DSHADER_ADDRMODE_RELATIVE
        if (off + 1 >= avail) return -1;
        Operand a = decodeParam(tok[off + 1]); // address token: a0 (or aL) + swizzle
        o.rel = true;
        o.relComp = a.swizzle & 0x3;          // .x/.y/.z/.w of the address register
        return 2;
    }
    return 1;
}

const char *kComp = "xyzw";

std::string maskStr(int m) {  // dest write-mask, e.g. 0b0111 -> ".xyz"
    if (m == 0xF || m == 0) return "";
    std::string s = ".";
    for (int i = 0; i < 4; ++i) if (m & (1 << i)) s += kComp[i];
    return s;
}

std::string swizStr(int sw) {  // src swizzle as a 4-component selector, "" if identity
    if (sw == 0xE4) return "";  // .xyzw
    std::string s = ".";
    for (int i = 0; i < 4; ++i) s += kComp[(sw >> (i * 2)) & 0x3];
    return s;
}

// What the compile path needs to know about a translated shader besides its
// text (NxShaderInfo-equivalent, plus MetalShader fields and the defensive
// VS-only-op flags).
struct MslShaderInfo {
    bool isPixel = false;
    unsigned version = 0;               // e.g. 0x0300 for vs_3_0 / ps_3_0
    uint32_t samplerMask = 0;           // bit N: the shader samples sN / svN
    unsigned char samplerDim[20] = {};  // per sampler: D3DSTT 2=2D, 3=cube, 4=volume
    unsigned unknownOps = 0;            // opcodes the translator skipped; nonzero = output is suspect
    unsigned firstUnknownOp = 0;        // the first of them, for the report
    uint32_t constMask[8] = {};         // bit N: the shader reads constant register N
    unsigned maxConst = 0;              // highest const register referenced (0 when none)
    bool usesRelativeAddressing = false;
    bool derivInVS = false;             // dsx/dsy in a vertex shader (emitted as 0)
    bool texkillInVS = false;           // texkill in a vertex shader (skipped)
    bool texlddInVS = false;            // texldd in a vertex shader (gradients dropped)
    bool usedFace = false;              // vFace referenced
    bool usedVPos = false;              // vPos referenced
    bool colorIn = false;               // HITVEIL4: COLOR input declared+read
    bool colorOut = false;              // HITVEIL4: COLOR output declared+written (VS)
};

struct Ctx {
    bool isPixel = false;
    const char *cArr() const { return isPixel ? "psc" : "vsc"; }
    std::map<int, std::pair<int,int>> inputs;   // reg -> (usage, usageIndex)
    std::map<int, std::pair<int,int>> outputs;  // reg -> (usage, usageIndex)  (vertex)
    std::set<int> samplers;
    std::map<int, int> samplerDim;   // sampler reg -> D3DSTT: 2=2D, 3=CUBE, 4=VOLUME
    std::map<int, float[4]> defs;
    std::map<int, int> idefs;                   // DEFI integer constant reg -> count (.x)
    std::set<int> usedTemps;
    bool usedConst = false;
    bool usedA0    = false;   // MOVA / relative addressing: declare int4 a0
    bool usedSink  = false;   // a destination with no MSL name: write nxSink
    bool usedDepth = false;   // oDepth: nxDepth.x goes to out.depth
    bool usedFace  = false;   // vFace: needs bool frontFacing [[front_facing]]
    bool usedVPos  = false;   // vPos: reads v.position (fragment coordinate)
    bool colorIn = false;     // HITVEIL4
    bool colorOut = false;    // HITVEIL4
    bool derivInVS = false;
    bool texkillInVS = false;
    bool texlddInVS = false;
    bool usesRelAddr = false;
    int  maxConst  = -1;      // highest runtime-constant register referenced
    uint32_t constMask[8] = {};   // bit N: the shader reads register N (all of them under relative addressing)
    unsigned unknownOps = 0, firstUnknownOp = 0;
};

// D3DDECLUSAGE -> a stable varying name shared between the vs and ps stages.
std::string varyingName(int usage, int index) {
    static const char *u[] = {"POSITION","BLENDW","BLENDI","NORMAL","PSIZE","TEXCOORD",
                              "TANGENT","BINORMAL","TESSFACTOR","POSITIONT","COLOR","FOG",
                              "DEPTH","SAMPLE"};
    std::ostringstream s;
    s << "v_" << (usage >= 0 && usage < 14 ? u[usage] : "X") << index;
    return s.str();
}

// Canonical [[user(locN)]] for a varying, from a FIXED (usage, index) order.
// Both stages call this with the same (usage, index), so a VS output and the
// PS input that consumes it always get the same location. POSITION is
// [[position]], never a user() varying. -1 when the pair has no location.
int varyingLocation(int usage, int index) {
    static const int kOrder[][2] = {
        {D3DDECLUSAGE_TEXCOORD,0},{D3DDECLUSAGE_TEXCOORD,1},{D3DDECLUSAGE_TEXCOORD,2},
        {D3DDECLUSAGE_TEXCOORD,3},{D3DDECLUSAGE_TEXCOORD,4},{D3DDECLUSAGE_TEXCOORD,5},
        {D3DDECLUSAGE_TEXCOORD,6},{D3DDECLUSAGE_TEXCOORD,7},{D3DDECLUSAGE_TEXCOORD,8},
        {D3DDECLUSAGE_TEXCOORD,9},{D3DDECLUSAGE_TEXCOORD,10},{D3DDECLUSAGE_TEXCOORD,11},
        {D3DDECLUSAGE_TEXCOORD,12},{D3DDECLUSAGE_TEXCOORD,13},{D3DDECLUSAGE_TEXCOORD,14},
        {D3DDECLUSAGE_TEXCOORD,15},
        {D3DDECLUSAGE_COLOR,0},{D3DDECLUSAGE_COLOR,1},
        {D3DDECLUSAGE_NORMAL,0},{D3DDECLUSAGE_TANGENT,0},{D3DDECLUSAGE_BINORMAL,0},
        {D3DDECLUSAGE_BLENDWEIGHT,0},{D3DDECLUSAGE_BLENDINDICES,0},
        {D3DDECLUSAGE_FOG,0},{D3DDECLUSAGE_DEPTH,0},{D3DDECLUSAGE_PSIZE,0},
        {D3DDECLUSAGE_TESSFACTOR,0},{D3DDECLUSAGE_SAMPLE,0},
    };
    for (unsigned i = 0; i < sizeof(kOrder) / sizeof(kOrder[0]); ++i)
        if (kOrder[i][0] == usage && kOrder[i][1] == index) return (int)i;
    return -1;
}

// ---- Canonical vertex-attribute mapping -----------------------------------
//
// COPIED VERBATIM from src/nx/nx_d3d9_shader.cpp (NX_ShaderAttribLocation /
// NX_ShaderAttribName): one generic attribute location per (usage,
// usageIndex). The draws agent copies the same table for its vertex
// descriptor, so these values MUST stay identical to the original.
int attribLocation(int usage, int usageIndex) {
    switch (usage) {
        case D3DDECLUSAGE_POSITION:
        case D3DDECLUSAGE_POSITIONT:   return usageIndex == 0 ? 0 : -1;
        case D3DDECLUSAGE_BLENDWEIGHT: return usageIndex == 0 ? 1 : -1;
        case D3DDECLUSAGE_BLENDINDICES:return usageIndex == 0 ? 2 : -1;
        case D3DDECLUSAGE_NORMAL:      return usageIndex == 0 ? 3 : -1;
        case D3DDECLUSAGE_TANGENT:     return usageIndex == 0 ? 4 : -1;
        case D3DDECLUSAGE_COLOR:       return usageIndex <= 1 ? 5 + usageIndex : -1;   // COLOR0..1  -> 5,6
        case D3DDECLUSAGE_TEXCOORD:    return usageIndex <= 8 ? 7 + usageIndex : -1;   // TEXCOORD0..8 -> 7..15
        default:                       return -1;
    }
}

std::string attribName(int usage, int usageIndex) {
    char buf[32];
    switch (usage) {
        case D3DDECLUSAGE_POSITION:
        case D3DDECLUSAGE_POSITIONT:    snprintf(buf, sizeof(buf), "aPos"); return buf;
        case D3DDECLUSAGE_BLENDWEIGHT:  snprintf(buf, sizeof(buf), "aBlendWeight"); return buf;
        case D3DDECLUSAGE_BLENDINDICES: snprintf(buf, sizeof(buf), "aBlendIndices"); return buf;
        case D3DDECLUSAGE_NORMAL:       snprintf(buf, sizeof(buf), "aNormal"); return buf;
        case D3DDECLUSAGE_TANGENT:      snprintf(buf, sizeof(buf), "aTangent"); return buf;
        case D3DDECLUSAGE_COLOR:        snprintf(buf, sizeof(buf), "aColor%d", usageIndex); return buf;
        case D3DDECLUSAGE_TEXCOORD:     snprintf(buf, sizeof(buf), "aTexCoord%d", usageIndex); return buf;
        default:                        snprintf(buf, sizeof(buf), "aUsage%d_%d", usage, usageIndex); return buf;
    }
}

std::string regName(Ctx &c, const Operand &o, bool isDest) {
    switch (o.type) {
        case RT_TEMP:    c.usedTemps.insert(o.reg); { std::ostringstream s; s << "r" << o.reg; return s.str(); }
        case RT_CONST:
            if (o.rel) {
                // c[a0.<comp> + N]: the runtime index can reach any register, so the
                // buffer must span all 256 (the draws agent sizes it from maxConst).
                c.usedConst = true; c.usedA0 = true; c.usesRelAddr = true; c.maxConst = 255;
                for (uint32_t &m : c.constMask) m = ~0u;
                std::ostringstream s;
                s << c.cArr() << "[clamp(a0." << kComp[o.relComp] << " + " << o.reg << ", 0, 255)]";
                return s.str();
            }
            if (c.defs.count(o.reg)) { std::ostringstream s; s << "c" << o.reg << "_def"; return s.str(); }
            c.usedConst = true; if (o.reg > c.maxConst) c.maxConst = o.reg;
            if (o.reg >= 0 && o.reg < 256) c.constMask[o.reg >> 5] |= 1u << (o.reg & 31);
            { std::ostringstream s; s << c.cArr() << "[" << o.reg << "]"; return s.str(); }
        case RT_INPUT:
            if (c.isPixel) { auto it = c.inputs.find(o.reg);
                             if (it != c.inputs.end() && it->second.first == D3DDECLUSAGE_COLOR) c.colorIn = true;
                             return it != c.inputs.end() ? "v." + varyingName(it->second.first, it->second.second) : "float4(0.0)"; }
            else { auto it = c.inputs.find(o.reg);
                   if (it == c.inputs.end()) return "float4(0.0, 0.0, 0.0, 1.0)"; // undeclared input
                   if (attribLocation(it->second.first, it->second.second) < 0)
                       return "float4(0.0, 0.0, 0.0, 1.0)"; // no attribute location: GL reads (0,0,0,1)
                   // D3DCOLOR is BGRA in memory (0xAARRGGBB little-endian bytes
                   // B,G,R,A) and the vertex descriptor presents it as
                   // UChar4Normalized, so the shader would otherwise see
                   // (B,G,R,A). The GL path got the reorder free via GL_BGRA;
                   // Metal has no BGRA vertex format, so swizzle here — the
                   // single point every color read flows through (regName).
                   // The PS reads the already-corrected varying, so it needs
                   // no change. (Coordinator fix, draws-agent report 2026-12-08.)
                   if (it->second.first == D3DDECLUSAGE_COLOR) {
                       c.colorIn = true;
                       return "vin." + attribName(it->second.first, it->second.second) + ".bgra";
                   }
                   return "vin." + attribName(it->second.first, it->second.second); }
        case RT_OUTPUT: {
            auto it = c.outputs.find(o.reg);
            if (it != c.outputs.end()) {
                if (it->second.first == D3DDECLUSAGE_COLOR) c.colorOut = true;
                if (it->second.first == D3DDECLUSAGE_POSITION || it->second.first == D3DDECLUSAGE_POSITIONT)
                    return "out.position";
                return "out." + varyingName(it->second.first, it->second.second);
            }
            if (o.reg == 0) return "out.position";
            break;
        }
        case RT_RASTOUT:  return "out.position";
        case RT_COLOROUT:
            // Only render target 0 is bound here; a second colour written to the same
            // output would overwrite the first.
            if (o.reg == 0) return "out.color";
            break;
        case RT_DEPTHOUT: c.usedDepth = true; return "nxDepth";
        case RT_SAMPLER:  { std::ostringstream s; s << (c.isPixel ? "s" : "sv") << o.reg; return s.str(); }
        case RT_MISCTYPE: // vPos (pixel position) / vFace (front-facing)
            if (o.reg == 1) { c.usedFace = true; return "float4(frontFacing ? 1.0 : -1.0)"; }
            c.usedVPos = true;
            return "float4(v.position.xy - float2(0.5), v.position.z, v.position.w)";
        default: break;
    }
    if (isDest) { c.usedSink = true; return "nxSink"; }
    return "float4(0.0)";
}

// Apply a D3DSPSM_* source modifier (bias/sign/x2 etc. expand packed normals).
std::string applyMod(const std::string &e, int mod) {
    switch (mod) {
        case 1:  return "(-" + e + ")";                 // negate
        case 2:  return "(" + e + " - 0.5)";            // bias
        case 3:  return "(-(" + e + " - 0.5))";         // bias-negate
        case 4:  return "(2.0*(" + e + ") - 1.0)";      // sign / _bx2
        case 5:  return "(-(2.0*(" + e + ") - 1.0))";   // _bx2 negate
        case 6:  return "(1.0 - " + e + ")";            // complement
        case 7:  return "(2.0*(" + e + "))";            // _x2
        case 8:  return "(-2.0*(" + e + "))";           // _x2 negate
        case 11: return "abs(" + e + ")";               // abs
        case 12: return "(-abs(" + e + "))";            // abs-negate
        default: return e;                              // none / unsupported (dz,dw,not)
    }
}

std::string srcExpr(Ctx &c, const Operand &o) {
    return applyMod(regName(c, o, false) + swizStr(o.swizzle), o.mod);
}

std::string samplerTextureType(int dim) {
    return dim == 4 ? "texture3d<float>" : dim == 3 ? "texturecube<float>" : "texture2d<float>";
}

// Emit one instruction as `dst<mask> = (<expr>)<mask>;`.
void emitInstr(Ctx &c, int op, const Operand *src, int nsrc, const Operand &dst,
               std::ostringstream &body, const std::string &ind, int ctrl = 0) {
    auto s = [&](int i) { return srcExpr(c, src[i]); };
    // TEXKILL discards the fragment when any of the tested register's xyz < 0; it has
    // no destination, so handle it before the dst<mask>= path below. discard_fragment()
    // does not exist in a vertex function — a VS texkill is invalid DXBC and is skipped.
    if (op == OP_TEXKILL) {
        if (c.isPixel)
            body << ind << "if (any((" << regName(c, dst, false) << ").xyz < float3(0.0))) discard_fragment();\n";
        else
            c.texkillInVS = true;
        return;
    }
    // MOVA loads the address register a0 (round-to-nearest per D3D9 spec); a0 then
    // drives relative constant addressing (bone-matrix indexing in skinned meshes).
    if (op == OP_MOVA) {
        c.usedA0 = true;
        std::string m = maskStr(dst.writemask);
        body << ind << "a0" << m << " = int4(floor(" << s(0) << " + 0.5))" << m << ";\n";
        return;
    }
    std::string expr;
    switch (op) {
        case OP_MOV:   expr = s(0); break;
        case OP_ADD:   expr = s(0) + " + " + s(1); break;
        case OP_SUB:   expr = s(0) + " - " + s(1); break;
        case OP_MUL:   expr = s(0) + " * " + s(1); break;
        case OP_MAD:   expr = s(0) + " * " + s(1) + " + " + s(2); break;
        case OP_LRP:   expr = "mix(" + s(2) + ", " + s(1) + ", " + s(0) + ")"; break;  // dst = src2 + src0*(src1-src2)
        case OP_MIN:   expr = "min(" + s(0) + ", " + s(1) + ")"; break;
        case OP_MAX:   expr = "max(" + s(0) + ", " + s(1) + ")"; break;
        case OP_FRC:   expr = "fract(" + s(0) + ")"; break;
        case OP_ABS:   expr = "abs(" + s(0) + ")"; break;
        case OP_SLT:   expr = "select(float4(0.0), float4(1.0), (" + s(0) + " < " + s(1) + "))"; break;
        case OP_SGE:   expr = "select(float4(0.0), float4(1.0), (" + s(0) + " >= " + s(1) + "))"; break;
        case OP_CMP:   expr = "select(" + s(2) + ", " + s(1) + ", (" + s(0) + " >= float4(0.0)))"; break;  // src0>=0 ? src1 : src2
        case OP_RCP:   expr = "float4(1.0 / (" + s(0) + ").x)"; break;
        case OP_RSQ:   expr = "float4(rsqrt((" + s(0) + ").x))"; break;
        case OP_EXP:   expr = "float4(exp2((" + s(0) + ").x))"; break;
        case OP_LOG:   expr = "float4(log2(abs((" + s(0) + ").x)))"; break;
        case OP_POW:   expr = "float4(pow(abs((" + s(0) + ").x), (" + s(1) + ").x))"; break;
        case OP_NRM:   expr = "float4(normalize((" + s(0) + ").xyz), 0.0)"; break;
        case OP_SINCOS:expr = "float4(cos((" + s(0) + ").x), sin((" + s(0) + ").x), 0.0, 0.0)"; break;
        case OP_DP3:   expr = "float4(dot((" + s(0) + ").xyz, (" + s(1) + ").xyz))"; break;
        case OP_DP4:   expr = "float4(dot(" + s(0) + ", " + s(1) + "))"; break;
        case OP_DP2ADD:expr = "float4(dot((" + s(0) + ").xy, (" + s(1) + ").xy) + (" + s(2) + ").x)"; break;
        // Screen-space partial derivatives (mip selection, distance detail).
        // dfdx/dfdy are fragment-only in MSL; a VS using them gets 0 (invalid DXBC).
        case OP_DSX:   if (c.isPixel) expr = "dfdx(" + s(0) + ")"; else { expr = "float4(0.0)"; c.derivInVS = true; } break;
        case OP_DSY:   if (c.isPixel) expr = "dfdy(" + s(0) + ")"; else { expr = "float4(0.0)"; c.derivInVS = true; } break;
        case OP_TEXLD: {
            // The instruction-token control bits select the texld flavour:
            // 1 = texldp (projective divide), 2 = texldb (bias in .w).
            std::string samp = regName(c, src[1], false);
            int sreg = src[1].reg;
            int dim = c.samplerDim.count(sreg) ? c.samplerDim.at(sreg) : 2;
            std::string coord = "(" + s(0) + ")";
            std::string comp = (dim == 3 || dim == 4) ? ".xyz" : ".xy";
            if (ctrl == 1) {
                expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + " / " + coord + ".w)";
            } else if (ctrl == 2 && c.isPixel) {
                expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + ", bias(" + coord + ".w))";
            } else {
                expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + ")";
            }
            break;
        }
        case OP_TEXLDL: {
            // Explicit-LOD sample: the LOD rides in coord .w (CoD blurs reflections by
            // gloss through it).
            std::string samp = regName(c, src[1], false);
            int sreg2 = src[1].reg;
            int dim = c.samplerDim.count(sreg2) ? c.samplerDim.at(sreg2) : 2;
            std::string coord = "(" + s(0) + ")";
            std::string comp = (dim == 3 || dim == 4) ? ".xyz" : ".xy";
            expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + ", level(" + coord + ".w))";
            break;
        }
        case OP_TEXLDD: {
            // Explicit-gradient sample (ddx/ddy in src[2]/src[3]). Gradient
            // options are fragment-only in MSL; a VS gets a plain sample.
            std::string samp = regName(c, src[1], false);
            int sreg2 = src[1].reg;
            int dim = c.samplerDim.count(sreg2) ? c.samplerDim.at(sreg2) : 2;
            std::string coord = "(" + s(0) + ")";
            std::string comp = (dim == 3 || dim == 4) ? ".xyz" : ".xy";
            if (nsrc >= 4 && c.isPixel) {
                std::string gradFn = dim == 3 ? "gradientcube" : dim == 4 ? "gradient3d" : "gradient2d";
                expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + ", " + gradFn +
                       "((" + srcExpr(c, src[2]) + ")" + comp + ", (" + srcExpr(c, src[3]) + ")" + comp + "))";
            } else {
                if (nsrc >= 4 && !c.isPixel) c.texlddInVS = true;
                expr = samp + ".sample(" + samp + "_sampler, " + coord + comp + ")";
            }
            break;
        }
        default:
            if (!c.unknownOps++) c.firstUnknownOp = (unsigned)op;
            return;
    }
    std::string dn = regName(c, dst, true);
    std::string m  = maskStr(dst.writemask);
    if (dst.dmod & 1) expr = "clamp(" + expr + ", 0.0, 1.0)";   // _sat: clamp result to [0,1]
    body << ind << dn << m << " = (" << expr << ")" << m << ";\n";
}

// Translate one DXBC token stream to MSL 2.4. `tok` is an owned copy of
// `tokenCount` DWORDs (version DWORD + instructions + END). Returns a
// malloc'd, NUL-terminated MSL source (free() it), or NULL when the stream
// is not one the translator can read at all. Fills `info` on success.
// Never reads past tok[tokenCount].
char *Metal_TranslateD3D9ShaderToMSL(const DWORD *tok, unsigned tokenCount, MslShaderInfo *info)
{
    if (!tok || tokenCount < 2)
        return nullptr;
    Ctx c;
    DWORD ver = *tok++;
    if ((ver >> 16) != 0xFFFF && (ver >> 16) != 0xFFFE)
        return nullptr;   // not a shader token stream
    c.isPixel = (ver >> 16) == 0xFFFF;
    const DWORD *end = tok + (tokenCount - 1); // tok now points past the version DWORD

    std::ostringstream body;
    int indent = 1, loopId = 0;
    auto ind = [](int n) { return std::string(2 * (n < 1 ? 1 : n), ' '); };
    // D3DSHADER_COMPARISON (ctrl): 1 GT, 2 EQ, 3 GE, 4 LT, 5 NE, 6 LE.
    auto cmpStr = [&](int cc, const Operand &a, const Operand &b) {
        static const char *ops[] = { ">", ">", "==", ">=", "<", "!=", "<=" };
        const char *o = (cc >= 1 && cc <= 6) ? ops[cc] : ">";
        return "(" + srcExpr(c, a) + ").x " + o + " (" + srcExpr(c, b) + ").x";
    };
    for (;;) {
        if (tok >= end)
            return nullptr;   // ran off the end without an END token
        DWORD t = *tok++;
        int op = (int)(t & 0xFFFF);
        if (op == OP_END) break;
        if (op == OP_COMMENT) {
            unsigned skip = (t >> 16) & 0x7FFF;
            if ((unsigned)(end - tok) < skip) return nullptr;
            tok += skip;
            continue;
        }
        int len  = (int)((t >> 24) & 0xF);
        int ctrl = (int)((t >> 16) & 0xFF);   // comparison field for IFC/BREAKC
        if (tok + len > end)
            return nullptr;   // malformed: instruction overruns the stream

        if (op == OP_DCL) {
            if (len < 2) return nullptr;
            DWORD usageTok = *tok;
            Operand reg = decodeParam(tok[1]);
            tok += len;
            if (reg.type == RT_SAMPLER) {
                c.samplers.insert(reg.reg);
                // dcl_2d/dcl_cube/dcl_volume: texture type in usage token bits 27..30.
                // Typing every sampler texture2d breaks the volume and cube lookups.
                c.samplerDim[reg.reg] = (int)((usageTok >> 27) & 0xF);
            }
            else {
                int usage = (int)(usageTok & 0x1F);
                int index = (int)((usageTok >> 16) & 0xF);
                if (reg.type == RT_INPUT)       c.inputs[reg.reg]  = {usage, index};
                else if (reg.type == RT_OUTPUT) c.outputs[reg.reg] = {usage, index};
            }
            continue;
        }
        if (op == OP_DEF) {
            if (len < 5) return nullptr;
            Operand reg = decodeParam(tok[0]);
            float f[4]; std::memcpy(f, &tok[1], sizeof(f));
            std::memcpy(c.defs[reg.reg], f, sizeof(f));
            tok += len; continue;
        }
        if (op == OP_DEFI) { if (len < 2) return nullptr; Operand reg = decodeParam(tok[0]); c.idefs[reg.reg] = (int)tok[1]; tok += len; continue; }
        if (op == OP_DEFB || op == OP_LABEL || op == OP_CALL || op == OP_CALLNZ ||
            op == OP_RET  || op == OP_SETP) {
            if (op != OP_DEFB && !c.unknownOps++) c.firstUnknownOp = (unsigned)op;
            tok += len; continue;
        }

        // Structured control flow. (Dropping IF/ELSE/ENDIF would run both branches.)
        if (op == OP_ELSE)    { if (indent > 1) --indent; body << ind(indent) << "} else {\n"; ++indent; tok += len; continue; }
        if (op == OP_ENDIF || op == OP_ENDREP || op == OP_ENDLOOP) { if (indent > 1) --indent; body << ind(indent) << "}\n"; tok += len; continue; }
        if (op == OP_BREAK)   { body << ind(indent) << "break;\n"; tok += len; continue; }
        if (op == OP_IF)      { if (len < 1) return nullptr; Operand a = decodeParam(tok[0]); body << ind(indent) << "if (bool((" << srcExpr(c, a) << ").x)) {\n"; ++indent; tok += len; continue; }
        if (op == OP_IFC)     { if (len < 2) return nullptr; Operand a = decodeParam(tok[0]), b = decodeParam(tok[1]); body << ind(indent) << "if (" << cmpStr(ctrl, a, b) << ") {\n"; ++indent; tok += len; continue; }
        if (op == OP_BREAKC)  { if (len < 2) return nullptr; Operand a = decodeParam(tok[0]), b = decodeParam(tok[1]); body << ind(indent) << "if (" << cmpStr(ctrl, a, b) << ") break;\n"; tok += len; continue; }
        if (op == OP_REP || op == OP_LOOP) {
            if (len < 1) return nullptr;
            Operand cnt = decodeParam(tok[0]);
            int n = 4; auto di = c.idefs.find(cnt.reg); if (di != c.idefs.end() && di->second > 0) n = di->second;
            int id = loopId++;
            body << ind(indent) << "for (int aL" << id << " = 0; aL" << id << " < " << n << "; ++aL" << id << ") {\n";
            ++indent; tok += len; continue;
        }

        // Arithmetic / sample: dst then sources, decoded sequentially -- a parameter
        // with the relative-addressing bit consumes an extra address token.
        if (len < 1) return nullptr;
        Operand dst;
        int k = decodeParamRelChecked(tok, 0, len, dst);
        if (k < 0) return nullptr;
        Operand src[4];                      // texldd carries 4 sources (coords, sampler, ddx, ddy)
        int nsrc = 0;
        while (k < len && nsrc < 4) {
            int used = decodeParamRelChecked(tok, k, len, src[nsrc]);
            if (used < 0) return nullptr;
            k += used;
            ++nsrc;
        }
        tok += len;
        emitInstr(c, op, src, nsrc, dst, body, ind(indent), ctrl);
    }

    std::ostringstream o;
    o << "// bazomba DXBC -> MSL, tag msl3\n";
    o << "#include <metal_stdlib>\nusing namespace metal;\n\n";
    // One 16-byte uniform block, bound at [[buffer(3)]] by the draws agent
    // for every draw (see the file header for the layout and the values).
    o << "struct shader_uniforms {\n  float2 halfPixel;\n  int alphaTestFunc;\n  float alphaRef;\n};\n\n";
    if (!c.isPixel) {
        o << "struct vertex_in {\n";
        for (auto &in : c.inputs) {
            int loc = attribLocation(in.second.first, in.second.second);
            if (loc < 0) continue; // no attribute location: reads as (0,0,0,1) in the body
            o << "  float4 " << attribName(in.second.first, in.second.second) << " [[attribute(" << loc << ")]];\n";
        }
        o << "};\n\n";
    }
    // vertex_out is shared by both stages: the VS writes it, the PS reads it
    // via [[stage_in]]; `position` in the PS is the fragment coordinate.
    o << "struct vertex_out {\n";
    o << "  float4 position [[position]];\n";
    if (!c.isPixel) {
        for (auto &ou : c.outputs) {
            if (ou.second.first == D3DDECLUSAGE_POSITION || ou.second.first == D3DDECLUSAGE_POSITIONT)
                continue;
            int loc = varyingLocation(ou.second.first, ou.second.second);
            if (loc < 0) continue;
            o << "  float4 " << varyingName(ou.second.first, ou.second.second) << " [[user(loc" << loc << ")]];\n";
        }
    } else {
        for (auto &in : c.inputs) {
            int loc = varyingLocation(in.second.first, in.second.second);
            if (loc < 0) continue;
            o << "  float4 " << varyingName(in.second.first, in.second.second) << " [[user(loc" << loc << ")]];\n";
        }
    }
    o << "};\n\n";
    if (c.isPixel) {
        o << "struct fragment_out {\n  float4 color [[color(0)]];\n";
        if (c.usedDepth) o << "  float depth [[depth(any)]];\n";
        o << "};\n\n";
    }
    if (c.isPixel) {
        o << "fragment fragment_out fragment_main(vertex_out v [[stage_in]]";
        if (c.usedConst) o << ",\n    constant float4 *psc [[buffer(29)]]";
        o << ",\n    constant shader_uniforms &u [[buffer(3)]]";
        for (int sN : c.samplers) {
            int dim = c.samplerDim.count(sN) ? c.samplerDim.at(sN) : 2;
            o << ",\n    " << samplerTextureType(dim) << " s" << sN << " [[texture(" << sN << ")]]";
            o << ",\n    sampler s" << sN << "_sampler [[sampler(" << sN << ")]]";
        }
        if (c.usedFace) o << ",\n    bool frontFacing [[front_facing]]";
        o << ") {\n";
        o << "  fragment_out out = {};\n";
    } else {
        o << "vertex vertex_out vertex_main(vertex_in vin [[stage_in]]";
        if (c.usedConst) o << ",\n    constant float4 *vsc [[buffer(30)]]";
        o << ",\n    constant shader_uniforms &u [[buffer(3)]]";
        for (int sN : c.samplers) {
            int dim = c.samplerDim.count(sN) ? c.samplerDim.at(sN) : 2;
            int texIdx = 16 + sN; // vertex samplers live at texture/sampler 16..19
            o << ",\n    " << samplerTextureType(dim) << " sv" << sN << " [[texture(" << texIdx << ")]]";
            o << ",\n    sampler sv" << sN << "_sampler [[sampler(" << texIdx << ")]]";
        }
        o << ") {\n";
        o << "  vertex_out out = {};\n";
    }
    for (int r : c.usedTemps) o << "  float4 r" << r << " = float4(0.0);\n";
    if (c.usedA0)    o << "  int4 a0 = int4(0);\n";
    if (c.usedSink)  o << "  float4 nxSink = float4(0.0);\n";
    if (c.usedDepth) o << (c.isPixel ? "  float4 nxDepth = float4(v.position.z);\n" : "  float4 nxDepth = float4(0.0);\n");
    for (auto &d : c.defs) {
        // %.9g round-trips a float exactly; the ostream default of 6 digits does not.
        char v[4][32];
        for (int i = 0; i < 4; ++i) {
            float f = d.second[i];
            if (std::isnan(f)) snprintf(v[i], sizeof(v[i]), "NAN");
            else if (std::isinf(f)) snprintf(v[i], sizeof(v[i]), f > 0 ? "INFINITY" : "(-INFINITY)");
            else {
                snprintf(v[i], sizeof(v[i]), "%.9g", f);
                // An MSL float literal needs a '.' or exponent; "1" alone is an int.
                if (!strpbrk(v[i], ".eEn")) strcat(v[i], ".0");
            }
        }
        o << "  const float4 c" << d.first << "_def = float4(" << v[0] << ", " << v[1]
          << ", " << v[2] << ", " << v[3] << ");\n";
    }
    o << body.str();
    if (!c.isPixel) {
        // Metal clip space matches D3D9 (z in [0,1]): NO z-remap, NO y-flip.
        // The half-pixel offset is kept, exactly as the GLSL translator
        // applies it (see the file header: the sign lives in the uniform
        // and is verified against a known 2D draw).
        o << "  out.position.xy += u.halfPixel * out.position.w;\n";
    } else {
        if (c.usedDepth) o << "  out.depth = nxDepth.x;\n";
        // D3DCMP_*: 1=NEVER 2=LESS 3=EQUAL 4=LEQUAL 5=GREATER 6=NOTEQUAL 7=GEQUAL 8=ALWAYS.
        // Discard when the test fails; uAlphaTestFunc == 0 disables it.
        o << "  if (u.alphaTestFunc != 0) {\n"
          << "    float aT = out.color.a; bool passA = true;\n"
          << "    if      (u.alphaTestFunc == 1) passA = false;\n"
          << "    else if (u.alphaTestFunc == 2) passA = (aT <  u.alphaRef);\n"
          << "    else if (u.alphaTestFunc == 3) passA = (aT == u.alphaRef);\n"
          << "    else if (u.alphaTestFunc == 4) passA = (aT <= u.alphaRef);\n"
          << "    else if (u.alphaTestFunc == 5) passA = (aT >  u.alphaRef);\n"
          << "    else if (u.alphaTestFunc == 6) passA = (aT != u.alphaRef);\n"
          << "    else if (u.alphaTestFunc == 7) passA = (aT >= u.alphaRef);\n"
          << "    if (!passA) discard_fragment();\n"
          << "  }\n";
    }
    o << "  return out;\n}\n";

    if (info) {
        *info = MslShaderInfo{};
        info->isPixel = c.isPixel;
        info->version = ver & 0xFFFF;
        for (int sN : c.samplers) {
            if (sN < 0 || sN >= 20) continue;
            info->samplerMask |= 1u << sN;
            info->samplerDim[sN] = (unsigned char)(c.samplerDim.count(sN) ? c.samplerDim.at(sN) : 2);
        }
        info->unknownOps = c.unknownOps;
        info->firstUnknownOp = c.firstUnknownOp;
        info->maxConst = c.maxConst < 0 ? 0 : (unsigned)c.maxConst;
        info->usesRelativeAddressing = c.usesRelAddr;
        info->derivInVS = c.derivInVS;
        info->texkillInVS = c.texkillInVS;
        info->texlddInVS = c.texlddInVS;
        info->usedFace = c.usedFace;
        info->usedVPos = c.usedVPos;
        info->colorIn = c.colorIn;
        info->colorOut = c.colorOut;
        memcpy(info->constMask, c.constMask, sizeof(info->constMask));
    }
    std::string out = o.str();
    char *ret = (char *)malloc(out.size() + 1);
    if (ret)
        memcpy(ret, out.c_str(), out.size() + 1);
    return ret;
}

// ---------------------------------------------------------------------------
// Cache + compile.
// ---------------------------------------------------------------------------

// FNV-1a 64-bit, the cache-key hash.
uint64_t Metal_Fnv1a(const void *data, size_t len, uint64_t h = 14695981039346656037ull) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; ++i) { h ^= p[i]; h *= 1099511628211ull; }
    return h;
}

// DEDUPHARDEN: second independent hash for fnCache verify — FNV-1
// (multiply-then-xor, different seed) over the same token stream +
// stage, so a primary-hash collision does not also collide here.
uint64_t Metal_FnHash2(const DWORD *tokens, unsigned tokenCount, bool isPixel) {
    uint64_t h = 0x84222325cbf29ce4ull;
    const uint8_t *p = (const uint8_t *)tokens;
    const size_t len = (size_t)tokenCount * sizeof(DWORD);
    for (size_t i = 0; i < len; ++i) { h *= 1099511628211ull; h ^= p[i]; }
    h *= 1099511628211ull;
    h ^= isPixel ? 0xA5ull : 0x5Aull;
    return h ? h : 1; // 0 is the unverified sentinel
}

// Cache tag for the MSL source cache and the binary archive filename.
// Bumped msl2 -> msl3 on 2026-12-09: the varying table gained TEXCOORD9-15
// (the 00:05 device test failed 65 shaders with "no member named
// 'v_TEXCOORD9' in 'vertex_out'"). The new varyings shift COLOR/NORMAL/...
// locations, so every cached msl2 pipeline is abandoned at once.
const char *kMetalShaderCacheTag = "msl5"; // ARCHIVEFIX2 tag, kept after WIPEMSL5 removal (2026-12-11): source/.info/archive/manifest names stay msl5, so the existing cache + sweep marker remain valid and nothing re-sweeps. Must match kPrewarmTag (metal_prewarm.mm).

// Walk the token stream to the END token (same advance logic as the census
// walker / translator: opcode = token & 0xFFFF, length = (token>>24)&0xF
// DWORDs after the opcode token, COMMENT skip, END stop). Returns the DWORD
// count INCLUDING the END token, or 0 when no END appears within 1M DWORDs
// (malformed stream — the census found 0 of these across ~7,700 shaders).
// The caller must own a buffer the walk can read; real streams end within
// ~1K DWORDs, so the 1M bound is a backstop, not a size to rely on.
unsigned Metal_ShaderTokenCountInner239(const DWORD *tok) {
    if (!tok) return 0;
    DWORD ver = tok[0];
    if ((ver >> 16) != 0xFFFF && (ver >> 16) != 0xFFFE) return 0;
    unsigned i = 1; // past the version DWORD
    while (i < (1u << 20)) {
        DWORD t = tok[i];
        unsigned op = t & 0xFFFF;
        if (op == OP_END) return i + 1; // include END
        if (op == OP_COMMENT) { i += 1 + ((t >> 16) & 0x7FFF); continue; }
        i += 1 + ((t >> 24) & 0xF);
    }
    return 0;
}

void Metal_CachePath(char *out, size_t outSize, uint64_t hash, bool isPixel) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/%s-%016llx-%s.metal", dir ? dir : "",
             kMetalShaderCacheTag, (unsigned long long)hash, isPixel ? "ps" : "vs");
}

// WHITEFIX: companion path for the cached reflection (MslShaderInfo) of a
// shader, next to its MSL source. The translator runs on EVERY
// Metal_CompileShader call — even on a source-cache hit, where it is only
// needed for the reflection (the cached source is authoritative for the
// compile). The translator walks the whole token stream and builds MSL
// source via ostringstream, so re-running it on a hit is pure waste: on a
// marker-valid launch the frontend's 2121 shaders each paid it, totalling
// 64.6 s of compile time in a 68 s session (white screen, draws=0). The
// reflection is cached here on a miss and loaded on a hit, so translation
// is skipped entirely on a hit. The file is keyed by the same hash (which
// includes the translator version tag), so a translator change abandons
// stale .info files along with the stale .metal files. Fail-open: a
// missing or corrupt .info file falls back to translating (current
// behaviour) and rewrites the .info file for next time.
void Metal_CacheInfoPath(char *out, size_t outSize, uint64_t hash, bool isPixel) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/%s-%016llx-%s.info", dir ? dir : "",
             kMetalShaderCacheTag, (unsigned long long)hash, isPixel ? "ps" : "vs");
}

// Write the reflection for a shader's cache entry. Returns true on success.
// The struct is written as raw bytes; the reader checks the byte count
// against sizeof(MslShaderInfo), so a layout change (or a corrupt file)
// falls back to translating instead of using a wrong reflection.
static bool Metal_WriteInfoFile(const char *path, const MslShaderInfo *info) {
    FILE *f = fopen(path, "wb");
    if (!f) return false;
    size_t w = fwrite(info, 1, sizeof(*info), f);
    int rc = fclose(f);
    return w == sizeof(*info) && rc == 0;
}

// Read the cached reflection for a shader. Returns true and fills *info
// on success; false when the file is missing, short, or the wrong size
// (caller falls back to translating).
static bool Metal_ReadInfoFile(const char *path, MslShaderInfo *info) {
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    size_t r = fread(info, 1, sizeof(*info), f);
    // Reject a short read or trailing garbage: the file must be exactly
    // one struct, or it is not a reflection we wrote.
    int extra = fgetc(f);
    fclose(f);
    return r == sizeof(*info) && extra == EOF;
}

void Metal_ArchivePath(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/pipelines-%s.metallibarchive", dir ? dir : "",
             kMetalShaderCacheTag);
}

// ONBUILD split archive (see g_archiveB): second file, same naming shape.
void Metal_ArchivePathB(char *out, size_t outSize) {
    const char *dir = Metal_CacheDir();
    snprintf(out, outSize, "%s/pipelines-%s-b.metallibarchive", dir ? dir : "",
             kMetalShaderCacheTag);
}

char *Metal_ReadFile(const char *path, size_t *outLen) {
    FILE *f = fopen(path, "rb");
    if (!f) return nullptr;
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap + 1);
    if (!buf) { fclose(f); return nullptr; }
    for (;;) {
        if (len == cap) {
            cap *= 2;
            char *nb = (char *)realloc(buf, cap + 1);
            if (!nb) { free(buf); fclose(f); return nullptr; }
            buf = nb;
        }
        size_t r = fread(buf + len, 1, cap - len, f);
        if (r == 0) break;
        len += r;
    }
    fclose(f);
    buf[len] = '\0';
    if (outLen) *outLen = len;
    return buf;
}

bool Metal_WriteFile(const char *path, const char *data, size_t len) {
    FILE *f = fopen(path, "wb");
    if (!f) return false;
    size_t w = fwrite(data, 1, len, f);
    int rc = fclose(f);
    return w == len && rc == 0;
}

// Owned bytecode copies: sh->bytecode is replaced by the owned copy, and
// the set tells Metal_FreeShader / a re-compile which pointers are ours
// (the original loadDef pointer is borrowed and must never be free()d).
std::unordered_set<const DWORD *> g_ownedBytecode;

// PROBES1 P8 (metalsum): keep g_metalMemCpuShaderBytes exact for one
// shader. Recomputes what the shader currently owns (owned bytecode
// copy + MSL source) and applies the delta vs countedCpuBytes.
// Call after EVERY mutation of either (copy free/assign, msl assign,
// inline SHADERMEM free, Metal_FreeShader) with g_shaderMutex held —
// the sync form is immune to the malloc-fail path (old copy freed
// before the malloc) and to entry-point rename reallocating msl
// pre-assign.
static void Metal_SyncShaderCpuCountLocked(MetalShader *sh)
{
    uint64_t now = 0;
    if (sh->bytecode && g_ownedBytecode.count(sh->bytecode))
        now += (uint64_t)sh->bytecodeSize * sizeof(DWORD);
    if (sh->mslSource)
        now += (uint64_t)strlen(sh->mslSource) + 1;
    if (now > sh->countedCpuBytes)
        g_metalMemCpuShaderBytes.fetch_add(now - sh->countedCpuBytes,
                                           std::memory_order_relaxed);
    else if (now < sh->countedCpuBytes)
        g_metalMemCpuShaderBytes.fetch_sub(sh->countedCpuBytes - now,
                                           std::memory_order_relaxed);
    sh->countedCpuBytes = now;
}

// PROBES1 P8: move one shader in/out of g_metalMemLibCount
// (0 = no live library, 1 = library held; there is no archive-
// function kind — ARCHIVEFIX2 stores pipelines, not functions).
// Transition form: recompile/replace paths net correctly.
// Call with g_shaderMutex held.
static void Metal_SetShaderLibKindLocked(MetalShader *sh, int kind)
{
    if (sh->countedLibKind == kind)
        return;
    if (sh->countedLibKind == 1)
        g_metalMemLibCount.fetch_sub(1, std::memory_order_relaxed);
    if (kind == 1)
        g_metalMemLibCount.fetch_add(1, std::memory_order_relaxed);
    sh->countedLibKind = kind;
}

// Binary archive (best-effort compiled-PIPELINE cache), kept for the
// session. ARCHIVEFIX2: populated only by
// addRenderPipelineFunctionsWithDescriptor in
// Metal_CreateRenderPipeline (the per-shader addFunction path stored
// nothing for entry points — see the file header). Consumed via
// desc.binaryArchives at pipeline creation, with a
// fail-on-binary-archive-miss first attempt when the archive file was
// loaded from disk, so hits are proven, not assumed.
id<MTLBinaryArchive> g_archive = nil;
id<MTLDevice> g_archiveDevice = nil;
id<MTLDevice> g_archiveFailedDevice = nil; // creation failed for this device: don't retry every pipeline (log once)
bool g_archiveLoadedFromDisk = false; // archive file existed + loaded: fail-on-miss counting applies
// ONBUILD archive split: after >=3 consecutive serialize failures of the
// primary archive (one bad descriptor can poison every serialize — seen
// 2026-12-11 "expecting 'fragment' stage in pipeline no. '143'"), new
// adds go to a second archive file (pipelines-<tag>-b.metallibarchive)
// and BOTH are passed in desc.binaryArchives, so persistence continues
// and the existing archive's hits are never thrown away. The split is
// sticky for the session; next launch loads both files if present.
id<MTLBinaryArchive> g_archiveB = nil;
bool g_archiveBLoadedFromDisk = false;
unsigned g_serializeConsecutiveFails = 0; // session archive, guarded by g_archiveMutex
// SESSIONARCHIVE (2026-12-11): measured archive decay — serializing
// an archive that was LOADED from disk writes back only (or mostly)
// this session's adds: primary file shrank 16.6 -> 8.6 -> 6.5 MB
// across sessions while adds grew, and 393/412 of one session's
// mid-game misses were tuples added in the previous session.
// Coverage decayed instead of accumulating. Fix: loaded archives
// (primary, -b, prior session files) are LOOKUP-ONLY, never added
// to and never serialized over. All adds go to a fresh empty
// session archive serialized to its own per-launch file
// (pipelines-<tag>-s<epoch>.metallibarchive); prior session files
// load read-only at first use (newest 16 kept, older pruned with a
// log line — journal replay covers their residue). Hamza's built
// 42 MB archive is never rewritten or wiped.
id<MTLBinaryArchive> g_archiveSession = nil;
id<MTLDevice> g_sessionDevice200 = nil; /*SERIALIZE200 rotation*/
unsigned g_serFailures=0,g_serFailuresLogged=0,g_forcedFlushSkips=0;
long long g_lastThreshold=512,g_lastArchiveMB=0; unsigned g_lastBatchDirty=0; double g_lastSerializeMs=0;
extern "C" void Metal_FillVerdictStats(unsigned*,unsigned*,unsigned*,long long*,long long*,unsigned*,double*);
extern "C" void Metal_FillVerdictStats(unsigned *f,unsigned *fl,unsigned *sk,long long *th,long long *mb,unsigned *bd,double *ms){
  *f=g_serFailures;*fl=g_serFailuresLogged;*sk=g_forcedFlushSkips;*th=g_lastThreshold;*mb=g_lastArchiveMB;*bd=g_lastBatchDirty;*ms=g_lastSerializeMs; }
std::vector<id<MTLBinaryArchive>> g_priorSessionArchives;
bool g_sessionArchivesEnumerated = false;
// Adds not yet serialized; serialize is skipped entirely at 0, so an
// empty archive can never produce "Nothing to serialize" again.
std::atomic<unsigned> g_archiveDirtyAdds{0};
// Guards g_archive/g_archiveDevice/g_archiveFailedDevice/
// g_archiveLoadedFromDisk + the serialize timestamp. Separate from
// g_shaderMutex so a slow add/serialize never blocks shader compiles
// or the progress ticker's stats reads.
std::mutex g_archiveMutex;
/* FIX318 (Video_23 + 317 logs): archiveAddMs=93077, adds=945,
   midgameBuilds=467, median29.5fps. addRenderPipelineFunctions ran
   on the async pipeline lane under g_archiveMutex, occupying one of
   2 lanes; the pipeline is already created, the add only persists
   for next launch. Defer adds to a utility worker queue (cap 2048,
   drop+count beyond), pipeline lane returns immediately. First-
   launch fill (ArchiveFillActive) keeps inline adds so building
   all-at-once + serialize durability are unchanged. */
static std::deque<MTLRenderPipelineDescriptor*> g_deferredAdds318;
static std::condition_variable g_deferredCv318;
static bool g_deferredWorker318=false;
static std::atomic<unsigned> g_deferredQueued318{0},g_deferredDone318{0},g_deferredDropped318{0};
// LOG331 counters, miss/add paths only; summary every 10s in diag.
static std::atomic<unsigned long long> g_log331MutexWaitUs{0},g_log331MutexWaitMaxUs{0};
static std::atomic<unsigned long long> g_log331AddUs{0},g_log331AddMaxUs{0};
static std::atomic<unsigned long long> g_log331CreateWaitUs{0};
static std::atomic<bool> g_addInFlight331{false};
static void Log331Max(std::atomic<unsigned long long>&a,unsigned long long v){
  unsigned long long c=a.load(std::memory_order_relaxed);
  while(v>c && !a.compare_exchange_weak(c,v,std::memory_order_relaxed)){}}
extern "C" void Metal_Fix318Counts(unsigned*q,unsigned*d,unsigned*dr){
  *q=g_deferredQueued318.load(std::memory_order_relaxed);
  *d=g_deferredDone318.load(std::memory_order_relaxed);
  *dr=g_deferredDropped318.load(std::memory_order_relaxed); }
// RAMCAP2300 (outsider3, issue #2 logs): prior-archive loading is the
// proven retained-RAM cause on A14 — 10-11 archives / 89MiB expanded
// footprint 150->1497MB (compressed 171->1437), frontend ~1950MB,
// theater peak 2086MB vs footprint+avail ceiling 2097MB. Same load on
// A13 is ~free (57 archives, footprint 212MB). File-byte caps cannot
// see this; budget MEASURED footprint expansion, checked BEFORE each
// load, predicted from the previous load's delta. Budget 320MB leaves
// frontend ~950MB / map peak ~1100MB projected; cap is 2300MB on all
// phones, ceiling on 4GB phones is lower, so headroom is the point.
// On devices where archives stay lazy cumDelta~0 and every prior
// still loads: confirmed-working launch/FPS behaviour unchanged.
static const unsigned long long kRamCap2300ArchiveBudgetMB = 320;
static unsigned long long g_archiveExpansionMB = 0; // primary+split+priors, guarded by g_archiveMutex
static void RamCap2300AccountArchiveLoad(unsigned long long fpBefore,
                                         unsigned long long fpAfter,
                                         const char *what, long long bytes) {
    unsigned long long delta = fpAfter > fpBefore ? fpAfter - fpBefore : 0;
    g_archiveExpansionMB += delta;
    Metal_Log("ramcap2300: archive-load what=%s bytes=%lld footprintBeforeMB=%llu footprintAfterMB=%llu deltaMB=%llu cumExpansionMB=%llu budgetMB=%llu capMB=2300 build=258",
              what, bytes, fpBefore, fpAfter, delta, g_archiveExpansionMB,
              kRamCap2300ArchiveBudgetMB);
}
// Emergency cleaner that reaches the actual residency: retained prior
// archives. Created pipelines do not need them (rotation already
// drops priors live). Try-lock only: memory-warning caller never
// blocks; in-flight creations hold their own refs via archiveSet.
void ReleasePriorArchives2300Impl(const char *reason) {
    std::unique_lock<std::mutex> lock(g_archiveMutex, std::try_to_lock);
    unsigned long long fpBefore = IOS_RamCapCleanNow("ramcap2300-release");
    if (!lock.owns_lock()) {
        Metal_Log("ramcap2300: release-priors reason=%s deferred=archive-mutex-busy footprintMB=%llu capMB=2300 build=258",
                  reason ? reason : "?", fpBefore);
        return;
    }
    size_t released = g_priorSessionArchives.size();
    if (!released) {
        Metal_Log("ramcap2300: release-priors reason=%s released=0 footprintMB=%llu capMB=2300 build=258",
                  reason ? reason : "?", fpBefore);
        return;
    }
    g_priorSessionArchives.clear();
    g_priorSessionArchives.shrink_to_fit();
    size_t returned = malloc_zone_pressure_relief(nullptr, 0);
    unsigned long long fpAfter = IOS_RamCapCleanNow("ramcap2300-release");
    Metal_Log("ramcap2300: release-priors reason=%s released=%zu footprintBeforeMB=%llu footprintAfterMB=%llu returnedBytes=%zu capMB=2300 build=258",
              reason ? reason : "?", released, fpBefore, fpAfter, returned);
    IOS_Verdict(181, "ramcap2300-cleaner", "ARMED",
                "reason=%s,releasedPriors=%zu,footprintBeforeMB=%llu,footprintAfterMB=%llu,returnedBytes=%zu,capMB=2300,fixClaimed=0,build=258",
                reason ? reason : "?", released, fpBefore, fpAfter, returned);
}
std::chrono::steady_clock::time_point g_lastArchiveSerialize =
    // ARCHIVEFIX: was time_point::min() — `now - min()` OVERFLOWS int64
    // nanoseconds and wraps negative, so the throttle never opened and
    // the archive was never serialized via the throttled path. Epoch
    // init makes `now - epoch` = uptime, so the first serialize runs.
    // FILLSPEED: this is the END of the last serialize attempt, and the
    // non-forced path batches by dirty-add count (see
    // Metal_MaybeSerializeArchive). Guarded by g_archiveMutex.
    std::chrono::steady_clock::time_point{};
// FILLSPEED: failure backoff state. A failed serialize leaves dirty
// adds in place; without backoff every later add would retry a
// multi-second failing serialize. Guarded by g_archiveMutex.
bool g_lastSerializeFailed = false;
unsigned g_dirtyAtFailedSerialize = 0;

// One mutex for the whole compile path: the owned-bytecode set and the
// compile counters are session-global. Shader creation is
// render-thread-only, so this never contends in practice.
std::mutex g_shaderMutex;

// Phase 3 (shader pre-warm) counters: cumulative Metal_CompileShader
// outcomes, read via Metal_GetShaderCompileStats (declared in
// metal_internal.h). Updated under g_shaderMutex, which
// Metal_CompileShader already holds for its whole body, so no extra
// locking is needed at the increment sites. `distinct` counts distinct
// shader hashes (the whole-game census); `compiled` counts every
// compile call, including re-creates of a hash already seen in another
// material/zone.
unsigned g_shaderCompileCount = 0;
unsigned g_shaderCompileHits = 0;
unsigned g_shaderCompileMisses = 0;
unsigned g_shaderCompileFailed = 0;
double g_shaderCompileTotalMs = 0.0;
std::unordered_set<uint64_t> g_shaderCompileHashes;

// ONBUILD hash->function dedup cache (FINDINGS-20261211-onebuild-archive
// §5.1): the same shader hash is re-created per material/zone (sweep:
// 96,419 compiles for 17,786 distinct hashes), and every MetalShader
// object used to pay its own newLibraryWithSource. This LRU maps content
// hash -> {library, function, reflection} so a repeat hash fills the
// MetalShader without a source compile. Cap 3072 entries; eviction only
// loses the shortcut (live shaders hold their own function refs).
// Guarded by g_shaderMutex (the compile path already holds it).
struct MetalFnCacheEntry {
    id<MTLLibrary> library = nil;
    id<MTLFunction> function = nil;
    MslShaderInfo info;
    std::list<uint64_t>::iterator lruIt;
    // DEDUPHARDEN verify fields: a second independent hash of the token
    // stream, its DWORD count, and the device the library was compiled
    // on. hash2/tokenCount are 0 for precompile-inserted entries (no
    // token stream there) — 0 = unverified, verify only when both sides
    // are nonzero. device is always known at insert.
    uint64_t hash2 = 0;
    unsigned tokenCount = 0;
    id<MTLDevice> device = nil;
};
const size_t kFnCacheCap = 3072; // RAMTRICKS: outside building cap 768 (below)
std::unordered_map<uint64_t, MetalFnCacheEntry> g_fnCache;
std::list<uint64_t> g_fnCacheLru; // front = most recently used
unsigned g_fnCacheHits = 0;
unsigned g_fnCacheEvicts = 0;
std::atomic<unsigned> g_fnCacheVerifyFails{0}; // DEDUPHARDEN (atomic: metalsum reads lock-free)
unsigned g_fnCachePeak = 0;        // DEDUPHARDEN retention peak
std::atomic<bool> g_fnCacheEvictPending{false}; // memory warning while mutex busy
// ARCHIVEFIX2: PIPELINE archive counters (were per-shader function
// lookups, which always missed — addFunction stored nothing).
// Hits/misses are counted by the fail-on-binary-archive-miss attempt
// in Metal_CreateRenderPipeline; adds/addFails by
// addRenderPipelineFunctionsWithDescriptor. Atomic: pipeline builds
// (render thread) and stats reads (ticker/diag) need no mutex.
std::atomic<unsigned> g_pipelineArchiveHits{0};
std::atomic<unsigned> g_pipelineArchiveMisses{0};
std::atomic<unsigned> g_pipelineArchiveAdds{0};
std::atomic<unsigned> g_pipelineArchiveAddFails{0};
// ONBUILD: miss-path pipeline create+add timing (microseconds; atomics so
// stats reads need no archive mutex). Fill extrapolates from the total.
std::atomic<long long> g_archiveAddUsTotal{0};
std::atomic<long long> g_archiveAddUsMax{0};
void Metal_NoteArchiveAddMs(double ms) {
    const long long us = (long long)(ms * 1000.0);
    g_archiveAddUsTotal.fetch_add(us, std::memory_order_acq_rel);
    long long cur = g_archiveAddUsMax.load(std::memory_order_acquire);
    while (us > cur &&
           !g_archiveAddUsMax.compare_exchange_weak(cur, us, std::memory_order_acq_rel)) {
    }
}

// LOADFIX (2026-12-10): archive-only mode for the deferred frontend
// warm-up (see Metal_SetShaderArchiveOnly below). ARCHIVEFIX2: there
// is no per-shader archive retrieval anymore (entry points cannot be
// stored/retrieved individually), so in this mode Metal_CompileShader
// SKIPS every shader — returns false without compiling and WITHOUT
// marking the shader failed, so it still compiles on demand later
// (with the progress overlay if it stalls). The warm-up therefore
// builds 0 shaders; it is kept only as a no-stall probe and logs so.
std::atomic<bool> g_shaderArchiveOnly{false};

// LOADFIX: unique entry-point name per shader hash.
//
// Every shader's MSL source uses the same entry-point name
// ("vertex_main" / "fragment_main"). The pipeline binary archive keys
// entries by the descriptor, function names included, so the bare
// name would make different shaders' pipelines collide in the
// archive. The unique name ("vertex_main_<16 hex hash>" /
// "fragment_main_<16 hex hash>") keeps each hash distinct. The
// pipeline uses the MTLFunction object, never the name, so renaming
// is invisible to rendering. The rename happens on the MSL source
// text before newLibraryWithSource (Metal_RenameEntryPoint below).
void Metal_UniqueEntryName(char *out, size_t outSize, bool isPixel, uint64_t hash) {
    snprintf(out, outSize, "%s_%016llx",
             isPixel ? "fragment_main" : "vertex_main",
             (unsigned long long)hash);
}

// Rename the entry point in MSL source text: replace the first
// occurrence of "<bare>(" (the definition site — the translator emits
// "fragment fragment_out fragment_main(vertex_out v [[stage_in]]" /
// "vertex vertex_out vertex_main(vertex_in vin [[stage_in]]") with
// "<unique>(". Grows the buffer with realloc; *mslInOut is updated.
// Returns false when the bare name was not found (caller falls back to
// the bare name — fail-open, never fatal).
bool Metal_RenameEntryPoint(char **mslInOut, bool isPixel, const char *uniqueName) {
    if (!mslInOut || !*mslInOut || !uniqueName) return false;
    char *msl = *mslInOut;
    const char *bare = isPixel ? "fragment_main" : "vertex_main";
    const size_t bareLen = strlen(bare);
    // Find the definition site: the bare name followed (after optional
    // whitespace) by '('. Any other occurrence (comments, strings) is
    // skipped — only the definition is renamed.
    char *p = strstr(msl, bare);
    while (p) {
        const char *q = p + bareLen;
        while (*q == ' ' || *q == '\t') ++q;
        if (*q == '(') break;
        p = strstr(p + 1, bare);
    }
    if (!p) return false;
    const size_t uniqLen = strlen(uniqueName);
    const size_t tailLen = strlen(p + bareLen); // from just after the bare name to the NUL
    const size_t oldLen = strlen(msl);
    char *grown = (char *)realloc(msl, oldLen + (uniqLen - bareLen) + 1);
    if (!grown) return false;
    const ptrdiff_t off = p - msl; // realloc may have moved the buffer
    p = grown + off;
    memmove(p + uniqLen, p + bareLen, tailLen + 1); // shift the tail (incl. NUL) right
    memcpy(p, uniqueName, uniqLen);
    *mslInOut = grown;
    return true;
}

// ---------------------------------------------------------------------------
// Compile-burst tracker (ONBUILD, 2026-12-11). The ARCHIVEFIX2 watchdog
// painted a full-screen opaque black overlay whenever residual shader /
// pipeline building ran >400 ms in menu/loading/game — bursty building
// meant a black screen every ~2 s over a playable game, and a fully
// occluded CAMetalLayer is a suspect in the 1 FPS drawable-recycle stall
// (FINDINGS-20261211-1fps-stall.md). Hamza's rule: visible progress is
// for first-launch sweep/fill ONLY; residual building is under the hood.
// So the overlay calls are deleted and this tracker only LOGS: one
// compileburst: line per burst (activity, then >=1 s quiet) quantifying
// the residual cost per menu/load/game stretch. Counters + RAII guard
// are the watchdog's, kept for counting.
// ---------------------------------------------------------------------------
std::atomic<unsigned> g_compileActive{0};   // compiles/pipeline builds in flight
std::atomic<unsigned> g_compileDone{0};     // completed this session
std::atomic<long long> g_compileLastActivityMs{0};

// Burst log context, set via Metal_SetCompileContext (metal_internal.h).
std::mutex g_compileContextMutex;
char g_compileContext[16] = "menu";
char g_compileContextMap[64] = "-";

long long Metal_NowMs() {
    return (long long)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

void Metal_CompileBurstLoop() {
    long long burstStartMs = 0;   // 0 = no burst in progress
    unsigned burstBaseDone = 0;   // g_compileDone at burst start
    unsigned lastDone = 0;
    for (;;) {
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        const long long now = Metal_NowMs();
        const unsigned active = g_compileActive.load(std::memory_order_acquire);
        const unsigned done = g_compileDone.load(std::memory_order_acquire);
        const bool activity = active > 0 || done != lastDone;
        lastDone = done;
        if (activity) {
            if (burstStartMs == 0) {
                burstStartMs = now;
                burstBaseDone = done;
            }
            continue;
        }
        if (burstStartMs != 0 &&
            now - g_compileLastActivityMs.load(std::memory_order_acquire) > 1000) {
            const unsigned built = done - burstBaseDone;
            const double ms = (double)(now - burstStartMs - 1000);
            // Log only bursts worth attributing; a lone fast shader is
            // already named by its shadercompile: line.
            if (built >= 4 || ms >= 100.0) {
                char context[16], mapName[64];
                {
                    std::lock_guard<std::mutex> lock(g_compileContextMutex);
                    snprintf(context, sizeof(context), "%s", g_compileContext);
                    snprintf(mapName, sizeof(mapName), "%s", g_compileContextMap);
                }
                Metal_Log("compileburst: built=%u ms=%.0f context=%s map=%s",
                          built, ms > 0 ? ms : 0.0, context, mapName);
            }
            burstStartMs = 0;
        }
    }
}

struct MetalCompileActivityGuard {
    MetalCompileActivityGuard() {
        static std::atomic<bool> s_started{false};
        if (!s_started.exchange(true, std::memory_order_acq_rel))
            std::thread(Metal_CompileBurstLoop).detach();
        g_compileActive.fetch_add(1, std::memory_order_acq_rel);
        g_compileLastActivityMs.store(Metal_NowMs(), std::memory_order_release);
    }
    ~MetalCompileActivityGuard() {
        g_compileDone.fetch_add(1, std::memory_order_acq_rel);
        g_compileActive.fetch_sub(1, std::memory_order_acq_rel);
        g_compileLastActivityMs.store(Metal_NowMs(), std::memory_order_release);
    }
    MetalCompileActivityGuard(const MetalCompileActivityGuard &) = delete;
    MetalCompileActivityGuard &operator=(const MetalCompileActivityGuard &) = delete;
};

// Load (or create) the session archive for this device. Caller holds
// g_archiveMutex. Returns nil on any failure — the source path carries on.
//
// URL contract (WWDC 2020 session 10615): desc.url selects load-vs-
// create. url = nil creates a new, empty in-memory archive; url set
// loads the archive from that file. A URL pointing at a file that does
// NOT exist yet is neither: Metal tries to memory-map it and fails
// with "Invalid URL". That is what happened on every first launch —
// the archive file never existed, so the archive was never created,
// never populated and never serialized (the old delete-and-retry
// repeated the same failing load). So: point url at the file only when
// it already exists; otherwise create in memory and let
// Metal_MaybeSerializeArchive write the file via serializeToURL:.
id<MTLBinaryArchive> Metal_GetArchive(id<MTLDevice> device) {
    if (g_archive && g_archiveDevice == device) return g_archive;
    if (device && g_archiveFailedDevice == device) return nil; // already failed this session: stay quiet
    g_archive = nil;
    g_archiveDevice = nil;
    g_archiveLoadedFromDisk = false;
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir || !device) return nil;
    char path[1024];
    Metal_ArchivePath(path, sizeof(path));
    NSString *pathStr = [NSString stringWithUTF8String:path];
    NSURL *url = [NSURL fileURLWithPath:pathStr];
    MTLBinaryArchiveDescriptor *desc = [[MTLBinaryArchiveDescriptor alloc] init];
    // Only a file that already exists can be loaded; a missing file is
    // NOT a create path (see the contract above) — leave desc.url nil
    // and Metal creates a new, empty archive in memory.
    bool fileExists = [[NSFileManager defaultManager] fileExistsAtPath:pathStr];
    // BLACKARCHIVE build 171: same decimal cap as prior archives;
    // a >24,000,000-byte archive load exploded to 6577MB draws=0
    // (logs-1815). Lookup-only: start empty, file kept, building
    // markers/source cache untouched, building never skipped.
    if (fileExists) {
        struct stat cst;
        if (stat(path, &cst) == 0 && (long long)cst.st_size > 24000000ll) {
            Metal_Log("blackarchive: primary archive skipped bytes=%lld capBytes=24000000 build=171",
                      (long long)cst.st_size);
            fileExists = false;
        }
    }
    if (fileExists) desc.url = url;
    unsigned long long fpBeforePrimary = IOS_RamCapCleanNow("archive-load");
    NSError *err = nil;
    id<MTLBinaryArchive> archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!archive && fileExists) {
        // Existing file but unloadable (corrupt/stale): drop it and
        // start fresh in memory; the next serialize rewrites the file.
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        desc.url = nil;
        err = nil;
        archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
    }
    if (!archive) {
        Metal_Log("shader cache: binary archive unavailable (%s)",
                  err ? [[err localizedDescription] UTF8String] : "unknown error");
        g_archiveFailedDevice = device;
        return nil;
    }
    if (fileExists) { struct stat pst; long long pbytes = (stat(path, &pst) == 0) ? (long long)pst.st_size : -1;
        RamCap2300AccountArchiveLoad(fpBeforePrimary, IOS_RamCapCleanNow("archive-load"), "primary", pbytes); }
    g_archive = archive;
    g_archiveDevice = device;
    g_archiveLoadedFromDisk = fileExists; // fail-on-miss counting only against a loaded archive
    // ARCHIVEFIX: log the archive state once per session so the next
    // log proves whether the archive file exists and is being reused.
    // (Before this, the archive state was silent — 14 LOADFIX launches
    // with archive=0 and zero "shader cache:" lines, and nothing said
    // whether the file existed at all.)
    {
        struct stat st;
        long long bytes = (stat(path, &st) == 0) ? (long long)st.st_size : -1;
        if (fileExists)
            Metal_Log("shader cache: pipeline archive loaded from %s (%lld bytes) footprintMB=%llu build=RAMTRICKS3 — fail-on-miss counting on (shadersum archive=/miss=)",
                      path, bytes, IOS_RamCapCleanNow("archive-load"));
        else
            Metal_Log("shader cache: primary pipeline archive absent at %s (expected under session archives; session files are lookup) — starting empty in memory build=BLACKFIX2",
                      path);
    }
    return g_archive;
}

// ONBUILD: load (or create) the split archive. Caller holds
// g_archiveMutex. Only called when the split is active or its file
// already exists (a previous session split), so a healthy install never
// grows a second file. Same url contract as Metal_GetArchive.
id<MTLBinaryArchive> Metal_GetArchiveB(id<MTLDevice> device) {
    if (g_archiveB) return g_archiveB;
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir || !device) return nil;
    char path[1024];
    Metal_ArchivePathB(path, sizeof(path));
    NSString *pathStr = [NSString stringWithUTF8String:path];
    bool fileExists = [[NSFileManager defaultManager] fileExistsAtPath:pathStr];
    if (!fileExists) return nil; // SESSIONARCHIVE: lookup-only
    { // BLACKARCHIVE build 171: decimal cap, see Metal_GetArchive.
        struct stat cst;
        if (stat(path, &cst) == 0 && (long long)cst.st_size > 24000000ll) {
            Metal_Log("blackarchive: split archive skipped bytes=%lld capBytes=24000000 build=171",
                      (long long)cst.st_size);
            return nil;
        }
    }
    NSURL *url = [NSURL fileURLWithPath:pathStr];
    MTLBinaryArchiveDescriptor *desc = [[MTLBinaryArchiveDescriptor alloc] init];
    if (fileExists) desc.url = url;
    unsigned long long fpBeforeSplit = IOS_RamCapCleanNow("archive-load");
    NSError *err = nil;
    id<MTLBinaryArchive> archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!archive && fileExists) {
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        desc.url = nil;
        err = nil;
        archive = [device newBinaryArchiveWithDescriptor:desc error:&err];
        fileExists = false;
    }
    if (!archive) {
        Metal_Log("shader cache: split archive unavailable (%s)",
                  err ? [[err localizedDescription] UTF8String] : "unknown error");
        return nil;
    }
    if (fileExists) { struct stat sst; long long sbytes = (stat(path, &sst) == 0) ? (long long)sst.st_size : -1;
        RamCap2300AccountArchiveLoad(fpBeforeSplit, IOS_RamCapCleanNow("archive-load"), "split", sbytes); }
    g_archiveB = archive;
    g_archiveBLoadedFromDisk = fileExists;
    struct stat st;
    long long bytes = (stat(path, &st) == 0) ? (long long)st.st_size : -1;
    Metal_Log("shader cache: split pipeline archive %s %s (%lld bytes)",
              fileExists ? "loaded from" : "started empty at", path, bytes);
    return g_archiveB;
}

// SESSIONARCHIVE: create this launch's empty add-target archive and
// load prior session files read-only. Caller holds g_archiveMutex.
id<MTLBinaryArchive> Metal_GetSessionArchive(id<MTLDevice> device) {
    if (g_archiveSession) return g_archiveSession;
    const char *dir = Metal_CacheDir();
    if (!dir || !*dir || !device) return nil;
    if (!g_sessionArchivesEnumerated) {
        g_sessionArchivesEnumerated = true;
        // Enumerate prior session files, newest first.
        struct Ent { std::string path; long long mtime; long long bytes; };
        std::vector<Ent> ents;
        char prefix[128];
        snprintf(prefix, sizeof(prefix), "pipelines-%s-s", kMetalShaderCacheTag);
        const size_t prefixLen = strlen(prefix);
        const char *suffix = ".metallibarchive";
        const size_t suffixLen = strlen(suffix);
        if (DIR *d = opendir(dir)) {
            while (dirent *e = readdir(d)) {
                const char *name = e->d_name;
                const size_t len = strlen(name);
                if (len <= prefixLen + suffixLen) continue;
                if (strncmp(name, prefix, prefixLen) != 0) continue;
                if (strcmp(name + len - suffixLen, suffix) != 0) continue;
                char full[1200];
                snprintf(full, sizeof(full), "%s/%s", dir, name);
                struct stat st;
                if (stat(full, &st) != 0) continue;
                ents.push_back({full, (long long)st.st_mtime,
                                (long long)st.st_size});
            }
            closedir(d);
        }
        std::sort(ents.begin(), ents.end(),
                  [](const Ent &a, const Ent &b) { return a.mtime > b.mtime; });
        const size_t kKeep = 128; // FPS240 complete fill segments kept
        // FPS239: segments now rotate every 128 adds (~5MB), so load
        // the newest 16 small segments. Old shape (512-add ~21MB
        // segments, newest 4, 32MB total cap) decayed coverage every
        // session: Hamza's 238 log skipped a 31,704,960-byte prior
        // archive outright and loaded only 7,694,432 bytes, so
        // Shangri-La (played many times) recompiled 605 archive
        // misses. Per-file 24MB poison cap and footprint gate stay
        // exactly; only small-segment count/total rise.
        const size_t kLoad = 64; // FPS240 loadable segments; skipped oversize do not consume slots
        long long totalBytes = 0;
        long long skippedBytes = 0;
        unsigned skippedPriors = 0;
        // BLACKARCHIVE (build 171, logs-1815): iPhone 16 Pro Max,
        // storage+device lines present (new build, not old), then
        // prior archive load start bytes=25057072 footprintMB=143,
        // NO load-done line, loading stops after patch, draws=0,
        // peakMB=6577, texmem=33, metal=85. The allocation is inside
        // Metal's newBinaryArchiveWithDescriptor for that one
        // 17,094-add archive. It slipped the old cap because
        // 25,057,072 < 24 MiB (25,165,824). Hamza's healthy archive
        // is 22,062,848 bytes and loads 140->141 MB, and the working
        // tester skipped a 90,795,120-byte archive and then ran
        // 686 MB menu / 118 FPS: prior archives are lookup-only,
        // skipping one cannot black-screen, loading a poisoned one
        // can. Cap is decimal 24,000,000/file, 32,000,000 total.
        // Plus a quarantine marker: written before each load,
        // removed when the load returns. If a launch dies/hangs
        // inside a load, the marker names that exact archive and
        // every later launch skips it instead of exploding again.
        // Building markers/source cache untouched: building still
        // starts, resumes, and is never skipped; skipped lookup
        // misses compile on use from the source cache.
        char quarantinePath[1200];
        snprintf(quarantinePath, sizeof(quarantinePath),
                 "%s/prior-archive-loading.txt", dir);
        char quarantinedName[256] = {0};
        if (FILE *qf = fopen(quarantinePath, "rb")) {
            if (fscanf(qf, "%255s", quarantinedName) != 1)
                quarantinedName[0] = 0;
            fclose(qf);
        }
        unsigned long long lastDeltaMB = 0; long long lastBytes = 0;
        // RAMGATE263 predFix: cumulative prior-archive-only basis.
        unsigned long long priorDeltaMB = 0; long long priorBytesLoaded = 0;
        for (size_t i = 0; i < ents.size(); ++i) {
            if (g_priorSessionArchives.size() >= kLoad && i < kKeep) continue;
            if (i >= kKeep) {
                remove(ents[i].path.c_str());
                Metal_Log("shader cache: pruned old session archive %s (%lld bytes, keep newest %zu; journal covers residue)",
                          ents[i].path.c_str(), ents[i].bytes, kKeep);
                continue;
            }
            // RAMTRICKS3: archive loads are footprint-gated one at a
            // time. Friend 16 Pro Max post-building launches explode
            // before first frame with no prior-archive log line, i.e.
            // inside this load set; stop loading more above 1400 MB
            // (files stay on disk, source cache + journal cover the
            // residue, building markers untouched, never skipped).
            unsigned long long fpBefore = IOS_RamCapCleanNow("archive-load");
            // BLACKFIX2: log BEFORE the load too — black launches never
            // reached the after line, so a hang/jetsam inside
            // newBinaryArchiveWithDescriptor was invisible.
            Metal_Log("blackfix2: prior archive load start path=%s bytes=%lld footprintMB=%llu build=BLACKFIX2",
                      ents[i].path.c_str(), ents[i].bytes, fpBefore);
            /*MEMFIX2 logs1555: 81MB prior archive load never returned (562MB->6639MB draws0).
              BLACKARCHIVE logs1815: 25,057,072-byte archive did the same
              (143MB->6577MB draws0) under the old 24MiB cap. Decimal cap
              below; file stays on disk, source/journal cover misses,
              building never skipped. This is a lookup cache, not building.*/
            const char *baseName = strrchr(ents[i].path.c_str(), '/');
            baseName = baseName ? baseName + 1 : ents[i].path.c_str();
            if (quarantinedName[0] && !strcmp(baseName, quarantinedName)) {
                ++skippedPriors; skippedBytes += ents[i].bytes;
                Metal_Log("blackarchive: prior archive quarantined name=%s bytes=%lld footprintMB=%llu build=171",
                          baseName, ents[i].bytes, fpBefore);
                continue;
            }
            if (ents[i].bytes > 24000000ll || totalBytes + ents[i].bytes > 512000000ll) { // FPS240 total; per-file poison cap unchanged
                ++skippedPriors; skippedBytes += ents[i].bytes;
                Metal_Log("blackarchive: prior archive skipped bytes=%lld capBytes=24000000 totalBytes=%lld footprintMB=%llu build=171",
                          ents[i].bytes, totalBytes, fpBefore);
                continue;
            }
            // RAMCAP2300: predict this load from measured expansion;
            // break BEFORE paying it when cumulative expansion would
            // exceed budget. First load predicts file bytes.
            // RAMGATE263 predFix (Hamza logs 2026-12-20): scaling ONE
            // previous archive's delta by file-size ratio starved
            // priors — a tiny archive with 5-13MB footprint noise
            // predicted 832-1332MB for the next file, gate stopped
            // at 3-4/128 priors, built shaders unused, compile
            // glitches/lag. Predict from CUMULATIVE prior-archive-
            // only delta/bytes rate instead, sane-capped at 128MB:
            // one noisy sample can never block the whole set, loads
            // continue while MEASURED cumExpansion is within the
            // scaled budget, and on expanding phones (Dave A14
            // ~14x) the measured cum still stops loading before it
            // passes budget (overshoot bounded by one archive).
            unsigned long long predictedMB = (unsigned long long)(ents[i].bytes >> 20);
            if (priorBytesLoaded >= 262144 && priorDeltaMB > 0) {
                unsigned long long scaled = (unsigned long long)((long double)priorDeltaMB *
                    (long double)ents[i].bytes / (long double)priorBytesLoaded);
                if (scaled > predictedMB) predictedMB = scaled;
            }
            if (predictedMB > 128) predictedMB = 128;
            // FPS120: outsider 11GB device loaded only 4 priors
            // (cumExpansion574 from primary+split, footprint714)
            // then paid compile-on-use in map (shaderMs57ms drops,
            // hundreds oneSyncCompile). Budget320 starves built
            // shaders when footprint is low. Allow past budget
            // while footprint <1200MB; cap2300 + fp1400 hard gate
            // unchanged, A14 frontend protection kept.
            // RAMGATE263 (issue #5, Davechipchrome iPhone 12 A14
            // 3.6GB, build318/v1.2.2): that allowance is NOT safe
            // on low-RAM phones — 19 priors expanded cumExpansion
            // 1194-1224MB past budget320, footprint 1356MB before
            // map load, foreground jetsam Moon/Kino peak
            // 2030-2088MB avail 9-67MB, fx guard held, no assert.
            // Gate past-budget allowance by device headroom: only
            // ramMB>=6000 may pass budget while footprint<1200;
            // <=4GB devices enforce measured budget320 strictly,
            // predicted from previous load's delta, checked BEFORE
            // each prior. Files stay on disk, source/journal cover
            // misses, building never skipped, cap2300 unchanged.
            // Universal scaled budget for every phone, not one
            // reporter: measured expansion budget = deviceRam/16
            // clamped 320..1280MB (4GB->320 strict, 6GB->384,
            // 8GB->512, 11GB->720 keeps priors+120 benefit),
            // enforced measured for all tiers, fp1400 hard gate
            // for all. Lazy-archive phones (Hamza A13 delta~0)
            // load every prior exactly as before, FPS unchanged,
            // no quality cut for anyone.
            static const unsigned long long ramGateDeviceMB =
                (unsigned long long)([[NSProcessInfo processInfo] physicalMemory] >> 20);
            static const unsigned long long ramGateBudgetMB =
                ramGateDeviceMB / 16 < kRamCap2300ArchiveBudgetMB
                    ? kRamCap2300ArchiveBudgetMB
                    : (ramGateDeviceMB / 16 > 1280 ? 1280 : ramGateDeviceMB / 16);
            const char *ramGateTier = ramGateDeviceMB >= 8000 ? "high" :
                                      (ramGateDeviceMB >= 5000 ? "mid" : "low");
            const bool ramGateOverBudget =
                g_archiveExpansionMB + predictedMB > ramGateBudgetMB;
            if (fpBefore >= 1400 || ramGateOverBudget) {
                unsigned long long availMB =
                    (unsigned long long)(os_proc_available_memory() >> 20);
                Metal_Log("ramgate263: prior archive load gated reason=%s deviceRamMB=%llu largeRam=%d footprintMB=%llu availMB=%llu cumExpansionMB=%llu predictedMB=%llu budgetMB=%llu loaded=%zu skipped=%zu capMB=2300 build=324",
                          fpBefore >= 1400 ? "footprint1400" : "budget-scaled",
                          ramGateDeviceMB, ramGateDeviceMB >= 6000 ? 1 : 0,
                          fpBefore, availMB, g_archiveExpansionMB, predictedMB,
                          ramGateBudgetMB,
                          g_priorSessionArchives.size(), ents.size() - i);
                IOS_Verdict(285, "ramgate263", "ARMED",
                            "gate=1,reason=%s,tier=%s,deviceRamMB=%llu,largeRam=%d,footprintMB=%llu,availMB=%llu,cumExpansionMB=%llu,predictedMB=%llu,predFix=1,predCapMB=128,priorDeltaMB=%llu,priorBytes=%lld,budgetMB=%llu,loadedPriors=%zu,skippedPriors=%zu,capMB=2300,fixClaimed=0,build=324",
                            fpBefore >= 1400 ? "footprint1400" : "budget-scaled",
                            ramGateTier, ramGateDeviceMB, ramGateDeviceMB >= 6000 ? 1 : 0,
                            fpBefore, availMB, g_archiveExpansionMB, predictedMB,
                            priorDeltaMB, priorBytesLoaded,
                            ramGateBudgetMB,
                            g_priorSessionArchives.size(), ents.size() - i);
                break;
            }
            // BLACKARCHIVE quarantine marker (see above): if this
            // load never returns, the next launch skips this file.
            if (FILE *qf = fopen(quarantinePath, "wb")) {
                fprintf(qf, "%s %lld\n", baseName, ents[i].bytes);
                fflush(qf);
                fsync(fileno(qf));
                fclose(qf);
            }
            MTLBinaryArchiveDescriptor *desc =
                [[MTLBinaryArchiveDescriptor alloc] init];
            desc.url = [NSURL fileURLWithPath:
                [NSString stringWithUTF8String:ents[i].path.c_str()]];
            NSError *err = nil;
            id<MTLBinaryArchive> a =
                [device newBinaryArchiveWithDescriptor:desc error:&err];
            remove(quarantinePath); // load returned: not poisoned
            unsigned long long fpAfter = IOS_RamCapCleanNow("archive-load");
            Metal_Log("ramtricks3: prior archive load bytes=%lld footprintBeforeMB=%llu footprintAfterMB=%llu ok=%d build=RAMTRICKS3",
                      ents[i].bytes, fpBefore, fpAfter, a ? 1 : 0);
            if (a) {
                lastDeltaMB = fpAfter > fpBefore ? fpAfter - fpBefore : 0;
                lastBytes = ents[i].bytes;
                priorDeltaMB += lastDeltaMB;
                priorBytesLoaded += ents[i].bytes;
                RamCap2300AccountArchiveLoad(fpBefore, fpAfter, "prior", ents[i].bytes);
            }
            if (a) {
                g_priorSessionArchives.push_back(a);
                totalBytes += ents[i].bytes;
            } else {
                Metal_Log("shader cache: prior session archive unloadable %s (%s) — skipped, file kept",
                          ents[i].path.c_str(),
                          err ? [[err localizedDescription] UTF8String] : "?");
            }
        }
        if (!ents.empty())
            Metal_Log("shader cache: %zu prior session archive(s) loaded read-only (%lld bytes total)",
                      g_priorSessionArchives.size(), totalBytes);
        IOS_Verdict(44, "black-archive", "PASS",
                    "loadedPriors=%zu,loadedBytes=%lld,skippedPriors=%u,skippedBytes=%lld,capBytes=24000000,totalCapBytes=512000000,segmentAdds=512,quarantine=%s,footprintMB=%llu,buildingNeverSkip=1,build=240",
                    g_priorSessionArchives.size(), totalBytes,
                    skippedPriors, skippedBytes,
                    quarantinedName[0] ? quarantinedName : "none",
                    IOS_RamCapCleanNow("archive-load"));
        IOS_Verdict(181, "ramcap2300", "ARMED",
                    "capMB=2300,archiveExpansionBudgetMB=%llu,cumExpansionMB=%llu,loadedPriors=%zu,loadedBytes=%lld,footprintMB=%llu,fixClaimed=0,peakProof=pending-hamza-logs,build=258",
                    kRamCap2300ArchiveBudgetMB, g_archiveExpansionMB,
                    g_priorSessionArchives.size(), totalBytes,
                    IOS_RamCapCleanNow("archive-load"));
        { // RAMGATE263 summary: gate outcome every launch
            unsigned long long devMB =
                (unsigned long long)([[NSProcessInfo processInfo] physicalMemory] >> 20);
            IOS_Verdict(285, "ramgate263", "ARMED",
                        "gate=summary,tier=%s,deviceRamMB=%llu,largeRam=%d,budgetMB=%llu,cumExpansionMB=%llu,predFix=1,priorDeltaMB=%llu,priorBytes=%lld,loadedPriors=%zu,totalPriors=%zu,loadedBytes=%lld,footprintMB=%llu,availMB=%llu,capMB=2300,fixClaimed=0,build=324",
                        devMB >= 8000 ? "high" : (devMB >= 5000 ? "mid" : "low"),
                        devMB, devMB >= 6000 ? 1 : 0,
                        devMB / 16 < kRamCap2300ArchiveBudgetMB ? kRamCap2300ArchiveBudgetMB
                            : (devMB / 16 > 1280 ? 1280 : devMB / 16),
                        g_archiveExpansionMB, priorDeltaMB, priorBytesLoaded,
                        g_priorSessionArchives.size(), ents.size(), totalBytes,
                        IOS_RamCapCleanNow("archive-load"),
                        (unsigned long long)(os_proc_available_memory() >> 20));
        }
        { // FIXALL item8 prev-launch identity verdict
            char mp[1200]; snprintf(mp,sizeof(mp),"%s/session-archive-marker.txt",dir);
            FILE *mf=fopen(mp,"rb"); char prevName[256]={0}; long long prevBytes=0; unsigned prevAdds=0;
            if (mf && fscanf(mf,"%255s %lld %u",prevName,&prevBytes,&prevAdds)==3) {
                bool found=false; long long foundBytes=0;
                for (size_t i=0;i<ents.size() && i<16;i++) {
                    const char *b=strrchr(ents[i].path.c_str(),'/'); b=b?b+1:ents[i].path.c_str();
                    if (!strcmp(b,prevName)) { found=true; foundBytes=ents[i].bytes; }
                }
                IOS_Verdict(8,"session-archive",(found&&foundBytes>=prevBytes)?"PASS":"FAIL",
                    "prevFile=%s,prevAdds=%u,prevBytes=%lld,foundBytes=%lld,loadedPriors=%zu,priorBytes=%lld,serializeFails=%u",
                    prevName,prevAdds,prevBytes,foundBytes,g_priorSessionArchives.size(),totalBytes,g_serFailures);
            } else {
                IOS_Verdict(8,"session-archive","ARMED","prevMarker=none,loadedPriors=%zu,priorBytes=%lld",
                            g_priorSessionArchives.size(),totalBytes);
            }
            if (mf) fclose(mf);
        }
    }
    // This launch's add target: empty archive, own file. Epoch name;
    // pid suffix if a same-second relaunch already created it.
    snprintf(g_sessionArchivePath, sizeof(g_sessionArchivePath),
             "%s/pipelines-%s-s%lld.metallibarchive", dir,
             kMetalShaderCacheTag, (long long)time(nullptr));
    struct stat st;
    if (stat(g_sessionArchivePath, &st) == 0)
        snprintf(g_sessionArchivePath, sizeof(g_sessionArchivePath),
                 "%s/pipelines-%s-s%lld-%d.metallibarchive", dir,
                 kMetalShaderCacheTag, (long long)time(nullptr),
                 (int)getpid());
    MTLBinaryArchiveDescriptor *desc = [[MTLBinaryArchiveDescriptor alloc] init];
    NSError *err = nil;
    id<MTLBinaryArchive> archive =
        [device newBinaryArchiveWithDescriptor:desc error:&err];
    if (!archive) {
        Metal_Log("shader cache: session archive unavailable (%s) — adds will not persist this launch",
                  err ? [[err localizedDescription] UTF8String] : "unknown error");
        return nil;
    }
    g_archiveSession = archive;
    g_sessionDevice200 = device;
    Metal_Log("shader cache: session archive started empty at %s (adds go here; loaded archives are lookup-only)",
              g_sessionArchivePath);
    return g_archiveSession;
}

/*SERIALIZE200 (Hamza Vorkuta log 2026-12-14 12:11 UTC): serializeMs=
  6907.4 in one fps1s second, presented=1, frameMs=1574 — the whole
  archive rewrite ran synchronously inside Metal_CreateRenderPipeline
  on the render thread, under g_archiveMutex, when dirty adds crossed
  the batch threshold mid-game. That is a freeze-class stall.
  Fix: serialize NEVER runs on a frame thread again. When the batch
  threshold is crossed the session archive is ROTATED under the mutex
  (old archive becomes lookup-only, fresh empty archive takes new
  adds, new segment file pipelines-<tag>-s<epoch>g<N>.metallibarchive
  matching the prior-session enumeration prefix) and a background
  worker serializes the rotated archive with the existing atomic
  tmp+fsync+rename, holding no lock the frame path needs. Adds never
  race the writer (they target the new archive); lookup reads of the
  rotated archive are read-only. Forced flush (zone end/background)
  enqueues the same way and waits for drain WITHOUT holding
  g_archiveMutex, preserving durability semantics off the frame path.
  g_logSerializeUsTotal now counts only caller-thread blocking;
  background duration is separate (serBgMs in fps1s).*/
struct SerJob200 {
    id<MTLBinaryArchive> archive;
    std::string path;
    unsigned dirty;
    unsigned id;
};
static std::mutex g_serQueueMutex;
static std::condition_variable g_serQueueCv;
static std::deque<SerJob200> g_serQueue;
static bool g_serWorkerRunning = false;
static bool g_serJobActive = false;
static unsigned g_serNextId = 1;
static unsigned g_serDoneId = 0;
static bool g_serLastOk = true;
static unsigned g_serSegment = 0;
std::atomic<uint64_t> g_serBgUsTotal{0};
extern "C" void Metal_Serialize200Counts(uint64_t *bgUs, unsigned *queueDepth,
                                         unsigned *active)
{
    if (bgUs) *bgUs = g_serBgUsTotal.load(std::memory_order_relaxed);
    std::lock_guard<std::mutex> lock(g_serQueueMutex);
    if (queueDepth) *queueDepth = (unsigned)g_serQueue.size();
    if (active) *active = g_serJobActive ? 1u : 0u;
}
/* FPS243MEM: building backpressure. 242: adds ~250/s, serialize
   ~3.8s per 512-add segment, queue depth 57 retained archives.
   Fill waits here (building screen ticker keeps painting) until
   queue drains; never called on frame thread. */
extern "C" unsigned Metal_SerializeQueueDepth243(void) {
    std::lock_guard<std::mutex> lock(g_serQueueMutex);
    return (unsigned)g_serQueue.size() + (g_serJobActive ? 1u : 0u);
}
extern "C" unsigned Metal_WaitSerializeDrain243(unsigned maxDepth,
                                                unsigned timeoutMs) {
    std::unique_lock<std::mutex> lock(g_serQueueMutex);
    g_serQueueCv.wait_for(lock, std::chrono::milliseconds(timeoutMs),
        [&] { return g_serQueue.size() + (g_serJobActive ? 1u : 0u) <= maxDepth; });
    return (unsigned)g_serQueue.size() + (g_serJobActive ? 1u : 0u);
}
static bool Metal_SerializeJob200(const SerJob200 &job)
{
    static unsigned s_serializeFailsSinceSuccess = 0;
    const auto serializeStart = std::chrono::steady_clock::now();
    IOS_Crumb200(21, (int)job.id);
    Metal_Log("serialize200: start id=%u thread=bg dirty=%u path=%s build=200",
              job.id, job.dirty, job.path.c_str());
    char tmpPath[1200];
    {
        const char *path = job.path.c_str();
        const char *suffix = ".metallibarchive";
        const size_t plen = strlen(path), slen = strlen(suffix);
        if (plen > slen && strcmp(path + plen - slen, suffix) == 0)
            snprintf(tmpPath, sizeof(tmpPath), "%.*s.tmp%s",
                     (int)(plen - slen), path, suffix);
        else
            snprintf(tmpPath, sizeof(tmpPath), "%s.tmp", path);
    }
    NSURL *url = [NSURL fileURLWithPath:
        [NSString stringWithUTF8String:tmpPath]];
    NSError *err = nil;
    bool serialized = job.archive &&
        [job.archive serializeToURL:url error:&err];
    if (serialized) {
        int fd = open(tmpPath, O_RDONLY);
        if (fd >= 0) { fsync(fd); close(fd); }
        if (rename(tmpPath, job.path.c_str()) != 0) {
            serialized = false;
            Metal_Log("shader cache: archive rename failed (%s -> %s) — previous archive kept",
                      tmpPath, job.path.c_str());
            remove(tmpPath);
        } else {
            char dirPath[1200];
            snprintf(dirPath, sizeof(dirPath), "%s", job.path.c_str());
            char *slash = strrchr(dirPath, '/');
            if (slash) {
                *slash = '\0';
                int dfd = open(dirPath, O_RDONLY);
                if (dfd >= 0) { fsync(dfd); close(dfd); }
            }
        }
    } else {
        remove(tmpPath);
    }
    const double serializeMs = std::chrono::duration<double, std::milli>(
        std::chrono::steady_clock::now() - serializeStart).count();
    g_serBgUsTotal.fetch_add((uint64_t)(serializeMs * 1000.0),
                             std::memory_order_relaxed);
    struct stat st;
    long long bytes = (stat(job.path.c_str(), &st) == 0)
        ? (long long)st.st_size : -1;
    if (!serialized) {
        static unsigned s_serializeFailures = 0;
        ++s_serializeFailures; ++g_serFailures; ++g_serFailuresLogged;
        ++s_serializeFailsSinceSuccess;
        ++g_serializeConsecutiveFails;
        if (s_serializeFailures == 1 || (s_serializeFailures % 20) == 0)
            Metal_Log("shader cache: archive serialize failed (%s) — %u failures this session path=%s dirtyBefore=%u serializeMs=%.0f build=200",
                      err ? [[err localizedDescription] UTF8String]
                          : "unknown error",
                      s_serializeFailures, job.path.c_str(), job.dirty,
                      serializeMs);
    } else {
        g_serializeConsecutiveFails = 0;
        static unsigned s_archiveSerializeSuccesses = 0;
        ++s_archiveSerializeSuccesses;
        Metal_Log("shader cache: pipeline archive serialized ok (%s, %u writes this session, %lld bytes, adds=%u dirtyBefore=%u serializeMs=%.0f failsSinceLastSuccess=%u threshold=%lld archiveMB=%lld)",
                  job.path.c_str(), s_archiveSerializeSuccesses, bytes,
                  g_pipelineArchiveAdds.load(std::memory_order_acquire),
                  job.dirty, serializeMs, s_serializeFailsSinceSuccess,
                  g_lastThreshold, g_lastArchiveMB);
        g_lastBatchDirty = job.dirty; g_lastSerializeMs = serializeMs;
        const char *dir2 = Metal_CacheDir();
        if (dir2 && *dir2) {
            char mp[1200];
            snprintf(mp, sizeof(mp), "%s/session-archive-marker.txt", dir2);
            const char *base = strrchr(job.path.c_str(), '/');
            base = base ? base + 1 : job.path.c_str();
            FILE *mf = fopen(mp, "wb");
            if (mf) {
                fprintf(mf, "%s %lld %u\n", base, bytes,
                        g_pipelineArchiveAdds.load(
                            std::memory_order_acquire));
                fclose(mf);
            }
        }
        s_serializeFailsSinceSuccess = 0;
    }
    Metal_Log("serialize200: end id=%u ok=%d bytes=%lld bgMs=%.0f queueDepth=%zu build=200",
              job.id, serialized ? 1 : 0, bytes, serializeMs,
              g_serQueue.size());
    {
        std::lock_guard<std::mutex> lock(g_archiveMutex);
        g_lastArchiveSerialize = std::chrono::steady_clock::now();
        g_lastSerializeFailed = !serialized;
        if (!serialized) g_dirtyAtFailedSerialize = job.dirty;
    }
    return serialized;
}
static void Metal_SerializeWorker200(void)
{
    for (;;) {
        SerJob200 job;
        {
            std::unique_lock<std::mutex> lock(g_serQueueMutex);
            g_serQueueCv.wait(lock, [] { return !g_serQueue.empty(); });
            job = g_serQueue.front();
            g_serQueue.pop_front();
            g_serJobActive = true;
        }
        @autoreleasepool {
            bool ok = Metal_SerializeJob200(job);
            std::lock_guard<std::mutex> lock(g_serQueueMutex);
            g_serJobActive = false;
            g_serDoneId = job.id;
            g_serLastOk = ok;
        }
        g_serQueueCv.notify_all();
    }
}
/* Caller holds g_archiveMutex. Rotates + enqueues; returns job id,
   0 = nothing enqueued. Never serializes inline. */
static unsigned Metal_EnqueueSerialize200(unsigned dirtyTotal)
{
    if (!g_archiveSession || !g_sessionDevice200 ||
        !g_sessionArchivePath[0])
        return 0;
    MTLBinaryArchiveDescriptor *desc =
        [[MTLBinaryArchiveDescriptor alloc] init];
    NSError *err = nil;
    id<MTLBinaryArchive> fresh =
        [g_sessionDevice200 newBinaryArchiveWithDescriptor:desc
                                                     error:&err];
    if (!fresh) {
        Metal_Log("serialize200: rotation archive create failed (%s) — serialize deferred, adds keep accumulating build=200",
                  err ? [[err localizedDescription] UTF8String] : "?");
        return 0;
    }
    SerJob200 job;
    job.archive = g_archiveSession;
    job.path = g_sessionArchivePath;
    job.dirty = dirtyTotal;
    {
        std::lock_guard<std::mutex> lock(g_serQueueMutex);
        job.id = g_serNextId++;
        g_serQueue.push_back(job);
        if (!g_serWorkerRunning) {
            g_serWorkerRunning = true;
            std::thread(Metal_SerializeWorker200).detach();
        }
    }
    g_serQueueCv.notify_all();
    /* FPS243MEM: rotated archive stays lookup-only, but cap retained
       priors to newest 8. 242 log: 227 rotations retained forever,
       lookup set grew per pipeline, footprint 2.09GB, memwarn avail
       266MB, crash building cuba. Dropped priors are already queued
       for serialize (job retains) and on disk for next launch load;
       fill dedup (g_fillSeen) prevents rebuilding them this session. */
    g_priorSessionArchives.push_back(g_archiveSession);
    /* Keep disk-loaded priors (front, <=16) for hits; bound total 24
       by dropping oldest session-rotated (index size-9). */
    while (g_priorSessionArchives.size() > 24)
        g_priorSessionArchives.erase(g_priorSessionArchives.begin() +
            (long)(g_priorSessionArchives.size() - 9));
    g_archiveSession = fresh;
    g_archiveDirtyAdds.store(0, std::memory_order_release);
    const char *dir = Metal_CacheDir();
    snprintf(g_sessionArchivePath, sizeof(g_sessionArchivePath),
             "%s/pipelines-%s-s%lldg%u.metallibarchive",
             dir ? dir : "", kMetalShaderCacheTag,
             (long long)time(nullptr), ++g_serSegment);
    IOS_Crumb200(20, (int)job.id);
    Metal_Log("serialize200: enqueued id=%u dirty=%u newSegment=%s build=200",
              job.id, dirtyTotal, g_sessionArchivePath);
    return job.id;
}
static bool Metal_WaitSerialize200(unsigned jobId)
{
    if (!jobId) return false;
    std::unique_lock<std::mutex> lock(g_serQueueMutex);
    /* ZOMBIE201: bound caller wait to 250ms. Build200 temple log:
       backgrounding caller blocked 3263.8ms waiting the bg job.
       Job keeps running on the worker; segment still written. */
    bool done = g_serQueueCv.wait_for(lock, std::chrono::milliseconds(250),
                      [&] { return g_serDoneId >= jobId; });
    if (!done) {
        Metal_Log("zombie201: flush wait bounded 250ms job=%u still running bg build=201", jobId);
        return false;
    }
    return g_serLastOk;
}
// Serialize the session archive to disk (background). Caller holds
// g_archiveMutex. Returns true iff no dirty adds remain unpersisted
// after the call (non-forced enqueue = not yet persisted = false).
extern "C" void Metal_Log331Counts(unsigned long long*out){
  out[0]=g_log331MutexWaitUs.load(std::memory_order_relaxed);
  out[1]=g_log331MutexWaitMaxUs.load(std::memory_order_relaxed);
  out[2]=g_log331AddUs.load(std::memory_order_relaxed);
  out[3]=g_log331AddMaxUs.load(std::memory_order_relaxed);
  { std::lock_guard<std::mutex> lk(g_archiveMutex);
    out[4]=(unsigned long long)g_deferredAdds318.size(); }
  out[5]=g_log331CreateWaitUs.load(std::memory_order_relaxed);
  out[6]=g_pipelineArchiveHits.load(std::memory_order_relaxed);
  out[7]=g_pipelineArchiveMisses.load(std::memory_order_relaxed);
  { std::lock_guard<std::mutex> lk(g_serQueueMutex);
    out[8]=(unsigned long long)g_serQueue.size(); }
  out[9]=g_deferredDone318.load(std::memory_order_relaxed); }
bool Metal_MaybeSerializeArchive(bool force) {
    // FIX331: never rotate/serialize session archive while deferred
    // add is in flight to it unlocked; next add/flush retries.
    if (g_addInFlight331.load(std::memory_order_acquire)) return false;
    const unsigned dirtyTotal =
        g_archiveDirtyAdds.load(std::memory_order_acquire);
    if (dirtyTotal == 0) return true;
    auto now = std::chrono::steady_clock::now();
    if (force) {
        if (g_lastSerializeFailed &&
            now - g_lastArchiveSerialize < std::chrono::seconds(15) &&
            dirtyTotal == g_dirtyAtFailedSerialize) {
            ++g_forcedFlushSkips;
            Metal_Log("shader cache: forced archive flush skipped (serialize failed <15s ago, dirty=%u unchanged) — adds still unpersisted",
                      dirtyTotal);
            return false;
        }
    } else {
        if (dirtyTotal < 512u) // FPS240 segments fit load window
            return false;
        struct stat sst;
        const long long archiveBytes =
            (g_sessionArchivePath[0] &&
             stat(g_sessionArchivePath, &sst) == 0)
                ? (long long)sst.st_size : 0;
        const long long archiveMB = archiveBytes > 0
            ? archiveBytes / (1024 * 1024) : 0;
        long long threshold = 512; // FPS240: ~21MB segment under 24MB cap
        g_lastThreshold = threshold; g_lastArchiveMB = archiveMB;
        if ((long long)dirtyTotal < threshold) return false;
        if (g_lastSerializeFailed &&
            now - g_lastArchiveSerialize < std::chrono::seconds(60) &&
            dirtyTotal < g_dirtyAtFailedSerialize + 512)
            return false;
    }
    unsigned jobId = Metal_EnqueueSerialize200(dirtyTotal);
    if (!jobId) return false;
    if (!force) return false; /* queued on bg worker; frame never waits */
    /* Forced: caller (Flush) releases g_archiveMutex before waiting
       via Metal_FlushShaderCache; direct forced callers with the
       mutex held must not wait here (worker needs the mutex briefly
       at job end). Signal via thread_local job id. */
    extern thread_local unsigned g_serForcedJob200;
    g_serForcedJob200 = jobId;
    return false;
}
thread_local unsigned g_serForcedJob200 = 0;

// Fill MetalShader reflection from the translator info. samplerDim is
// mapped from the translator's D3DSTT values (2=2D, 3=cube, 4=volume) to
// the header's encoding (1=2D, 2=cube, 3=volume) — see the file header.
// HITVEIL5: colorIn/colorOut filled existing tail padding (sizeof
// unchanged 84), so old .info files pass size check and zeros persist.
// Override from loaded MSL usage forms; no cache invalidation.
static void Metal_ScanColorPlumbing(const char *msl, bool isPixel, MslShaderInfo *info) {
    if (!msl || !info) return;
    if (isPixel) info->colorIn = strstr(msl,"v.v_COLOR0") || strstr(msl,"v.v_COLOR1");
    else { info->colorIn = strstr(msl,"vin.aColor0") || strstr(msl,"vin.aColor1");
           info->colorOut = strstr(msl,"out.v_COLOR0") || strstr(msl,"out.v_COLOR1"); }
}
void Metal_FillReflection(MetalShader *sh, const MslShaderInfo *info) {
    memcpy(sh->constMask, info->constMask, sizeof(sh->constMask));
    sh->samplerMask = info->samplerMask;
    memset(sh->samplerDim, 0, sizeof(sh->samplerDim));
    for (int s = 0; s < 20; ++s) {
        unsigned d = info->samplerDim[s];
        sh->samplerDim[s] = d == 4 ? 3 : d == 3 ? 2 : d == 2 ? 1 : 0;
    }
    sh->maxConst = info->maxConst;
    sh->usesRelativeAddressing = info->usesRelativeAddressing;
    sh->colorIn = info->colorIn;
    sh->colorOut = info->colorOut;
    sh->unknownOps = info->unknownOps;
}

void Metal_LogShaderWarnings(uint64_t hash, MetalShader *sh, const MslShaderInfo *info) {
    if (info->unknownOps > 0)
        Metal_Log("shader %016llx: WARNING unknownOps=%u firstUnknown=%u (%s) — output is suspect",
                  (unsigned long long)hash, info->unknownOps, info->firstUnknownOp,
                  sh->isPixel ? "ps" : "vs");
    if (info->derivInVS)
        Metal_Log("shader %016llx: WARNING dsx/dsy in vertex shader (emitted as 0)", (unsigned long long)hash);
    if (info->texkillInVS)
        Metal_Log("shader %016llx: WARNING texkill in vertex shader (skipped)", (unsigned long long)hash);
    if (info->texlddInVS)
        Metal_Log("shader %016llx: WARNING texldd in vertex shader (gradients dropped)", (unsigned long long)hash);
}

// --- ONBUILD dedup cache helpers (caller holds g_shaderMutex) -------------
void Metal_FnCacheClearLocked(const char *why) {
    // glitch323: fix321 trim undone exactly (Hamza: did not fix).
    if (g_fnCache.empty()) return;
    g_fnCacheEvicts += (unsigned)g_fnCache.size();
    Metal_Log("fncache: evicted all %zu entries (%s; hits=%u evicts=%u)",
              g_fnCache.size(), why, g_fnCacheHits, g_fnCacheEvicts);
    g_fnCache.clear();
    g_fnCacheLru.clear();
    g_metalMemFnCacheCount.store(0, std::memory_order_relaxed); // P8
}

// A memory warning that arrived while the compile mutex was busy defers
// here; checked at the top of every compile/precompile under the lock.
void Metal_FnCacheApplyPendingEvictLocked() {
    if (g_fnCacheEvictPending.exchange(false, std::memory_order_acq_rel))
        Metal_FnCacheClearLocked("memory warning, deferred");
}

// DEDUPHARDEN: verify hash2/tokenCount/device when both sides know
// them (0/nil = unverified sentinel, from the precompile insert path).
// A mismatch is a miss AND evicts the entry, so the correct compile
// that follows can insert in its place instead of colliding forever.
bool Metal_FnCacheLookupLocked(uint64_t hash, uint64_t hash2,
                               unsigned tokenCount, id<MTLDevice> device,
                               MetalFnCacheEntry *out) {
    auto it = g_fnCache.find(hash);
    if (it == g_fnCache.end()) return false;
    const MetalFnCacheEntry &e = it->second;
    const bool mismatch =
        (hash2 && e.hash2 && hash2 != e.hash2) ||
        (tokenCount && e.tokenCount && tokenCount != e.tokenCount) ||
        (device && e.device && device != e.device);
    if (mismatch) {
        g_fnCacheVerifyFails.fetch_add(1, std::memory_order_relaxed);
        ++g_fnCacheEvicts;
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("fncache: DEDUPHARDEN verify mismatch hash=%016llx hash2=%016llx/%016llx tokens=%u/%u device=%p/%p — entry evicted, treated as miss",
                      (unsigned long long)hash,
                      (unsigned long long)hash2, (unsigned long long)e.hash2,
                      tokenCount, e.tokenCount,
                      (__bridge const void *)device,
                      (__bridge const void *)e.device);
        }
        g_fnCacheLru.erase(e.lruIt);
        g_fnCache.erase(it);
        g_metalMemFnCacheCount.fetch_sub(1, std::memory_order_relaxed); // P8
        return false;
    }
    g_fnCacheLru.erase(it->second.lruIt);
    g_fnCacheLru.push_front(hash);
    it->second.lruIt = g_fnCacheLru.begin();
    if (out) *out = it->second;
    return true;
}

void Metal_FnCacheInsertLocked(uint64_t hash, uint64_t hash2,
                               unsigned tokenCount, id<MTLDevice> device,
                               id<MTLLibrary> library,
                               id<MTLFunction> function, const MslShaderInfo &info) {
    // BLACKFIX (logs-1520): never retain the MTLLibrary. The function is
    // the only object any caller reads; retaining 813 per-shader libraries
    // (holder + fn-cache) matched the multi-GB pre-first-frame footprint
    // on LiveContainer/M1 while texmem/Metal stayed tiny. Releasing our
    // library reference cannot change the function, entry name, reflection
    // or pipeline descriptor, so working phones keep identical shaders.
    (void)library;
    if (!function) return;
    auto it = g_fnCache.find(hash);
    if (it != g_fnCache.end()) {
        // First writer wins; upgrade unverified fields when this writer
        // knows them (precompile inserted first, compile verifies later).
        if (!it->second.hash2 && hash2) it->second.hash2 = hash2;
        if (!it->second.tokenCount && tokenCount) it->second.tokenCount = tokenCount;
        if (!it->second.device && device) it->second.device = device;
        g_fnCacheLru.erase(it->second.lruIt);
        g_fnCacheLru.push_front(hash);
        it->second.lruIt = g_fnCacheLru.begin();
        return;
    }
    g_fnCacheLru.push_front(hash);
    MetalFnCacheEntry entry;
    entry.library = nil; // BLACKFIX: function only, library released
    entry.function = function;
    entry.info = info;
    entry.lruIt = g_fnCacheLru.begin();
    entry.hash2 = hash2;
    entry.tokenCount = tokenCount;
    entry.device = device;
    g_fnCache.emplace(hash, entry);
    g_metalMemFnCacheCount.fetch_add(1, std::memory_order_relaxed); // P8
    if ((unsigned)g_fnCache.size() > g_fnCachePeak)
        g_fnCachePeak = (unsigned)g_fnCache.size(); // DEDUPHARDEN retention
    while (g_fnCache.size() > (Metal_ArchiveFillActive() ? kFnCacheCap : (size_t)2048)) { // FOV173 Temple thrash
        const uint64_t victim = g_fnCacheLru.back();
        g_fnCacheLru.pop_back();
        g_fnCache.erase(victim);
        ++g_fnCacheEvicts;
        g_metalMemFnCacheCount.fetch_sub(1, std::memory_order_relaxed); // P8
    }
}

} // namespace

void Metal_ReleasePriorArchives2300(const char *reason) { ReleasePriorArchives2300Impl(reason); }

unsigned Metal_ShaderTokenCount(const DWORD *tok) { return Metal_ShaderTokenCountInner239(tok); } // fps239

// File-scope accessor for the pipeline builder (metal_device.mm):
// returns the session binary archive, creating it (in memory, when no
// archive file exists yet) or loading it (when one does) as needed.
// Takes g_shaderMutex itself, unlike Metal_GetArchive. Declare in
// metal_internal.h; returns nil when the archive is unavailable — the
// caller must tolerate nil (set desc.binaryArchives only when non-nil).
id<MTLBinaryArchive> Metal_GetShaderArchive(id<MTLDevice> device)
{
    const auto t331=std::chrono::steady_clock::now();
    std::lock_guard<std::mutex> lock(g_archiveMutex);
    const unsigned long long w331=(unsigned long long)std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-t331).count();
    g_log331MutexWaitUs.fetch_add(w331,std::memory_order_relaxed);
    Log331Max(g_log331MutexWaitMaxUs,w331);
    return Metal_GetArchive(device);
}

static void Metal_DeferredAddWorker318(id<MTLDevice> device){
  for(;;){
    MTLRenderPipelineDescriptor* addDesc=nil;
    id<MTLBinaryArchive> target=nil;
    { std::unique_lock<std::mutex> lk(g_archiveMutex);
      g_deferredCv318.wait(lk,[]{return !g_deferredAdds318.empty();});
      addDesc=g_deferredAdds318.front(); g_deferredAdds318.pop_front();
      target=Metal_GetSessionArchive(device);
    }
    // FIX331 (330 Continue photo/logs: 1-4fps white floor first 16s,
    // pipeSize341->843 dMiss thousands archiveAddMs44784/668): this
    // worker held g_archiveMutex during the whole expensive
    // addRenderPipelineFunctions, while every pipeline create and
    // frame-thread MakePipeJob (Metal_GetShaderArchive) lock the
    // same mutex — Continue serialized behind archive adds.
    // Single worker still owns adds; only the lock is released.
    g_addInFlight331.store(true,std::memory_order_release);
    const auto t331=std::chrono::steady_clock::now();
    NSError* aerr=nil;
    const bool ok331 = target &&
      [target addRenderPipelineFunctionsWithDescriptor:addDesc error:&aerr];
    const unsigned long long addUs331=(unsigned long long)std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-t331).count();
    g_addInFlight331.store(false,std::memory_order_release);
    g_log331AddUs.fetch_add(addUs331,std::memory_order_relaxed);
    Log331Max(g_log331AddMaxUs,addUs331);
    if(ok331){
      g_pipelineArchiveAdds.fetch_add(1,std::memory_order_acq_rel);
      g_archiveDirtyAdds.fetch_add(1,std::memory_order_acq_rel);
      std::lock_guard<std::mutex> lk(g_archiveMutex);
      Metal_MaybeSerializeArchive(false);
    } else g_pipelineArchiveAddFails.fetch_add(1,std::memory_order_acq_rel);
    g_deferredDone318.fetch_add(1,std::memory_order_relaxed);
  }
}
// ARCHIVEFIX2: create a render pipeline through the binary archive —
// the ONLY place pipelines are created (Metal_BuildPipeline calls
// this one line). When the archive was loaded from disk, creation
// first tries MTLPipelineOptionFailOnBinaryArchiveMiss: success is a
// proven archive HIT (backend compile skipped), failure is a proven
// MISS and creation retries normally. Every successfully created
// pipeline that was not an archive hit is then added to the archive
// via addRenderPipelineFunctionsWithDescriptor (the API that actually
// stores vertex/fragment pipeline functions — addFunction stored
// nothing) and serialized throttled. An archive failure never fails
// the pipeline: the normally-created pipeline is returned regardless.
// API spelling verified against Apple docs/WWDC 10615 + 10102:
// -[MTLDevice newRenderPipelineStateWithDescriptor:options:reflection:error:],
// MTLPipelineOptionFailOnBinaryArchiveMiss,
// -[MTLBinaryArchive addRenderPipelineFunctionsWithDescriptor:error:]
// (all iOS 14+; deployment target is 17.0).
static id<MTLRenderPipelineState> Metal_CreateRenderPipelineInner(id<MTLDevice> device,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      NSError **outError);
id<MTLRenderPipelineState> Metal_CreateRenderPipeline(id<MTLDevice> device,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      NSError **outError)
{
    /*MEMFIX drain archive/descriptor temporaries per pipeline; retain results across drain.*/
    @autoreleasepool {
        NSError *err = nil;
        id<MTLRenderPipelineState> p = Metal_CreateRenderPipelineInner(device, desc, &err);
        if (outError) *outError = err; /*ARC*/
        return p; /*new* = +1, survives drain*/
    }
}
static id<MTLRenderPipelineState> Metal_CreateRenderPipelineInner(id<MTLDevice> device,
                                                      MTLRenderPipelineDescriptor *desc,
                                                      NSError **outError)
{
    MetalCompileActivityGuard activity; // burst tracker: PSO builds count, no overlay
    // SESSIONARCHIVE: lookup set = primary + -b + prior session
    // files (all read-only) + this launch's session archive (the
    // only add target). Nothing loaded is ever serialized over.
    NSMutableArray *archiveSet = [NSMutableArray array];
    bool loadedFromDisk = false;
    {
        const auto t331=std::chrono::steady_clock::now();
        std::lock_guard<std::mutex> lock(g_archiveMutex);
        g_log331CreateWaitUs.fetch_add((unsigned long long)std::chrono::duration_cast<std::chrono::microseconds>(std::chrono::steady_clock::now()-t331).count(),std::memory_order_relaxed);
        if (id<MTLBinaryArchive> a = Metal_GetArchive(device))
            [archiveSet addObject:a];
        if (id<MTLBinaryArchive> b = Metal_GetArchiveB(device))
            [archiveSet addObject:b];
        id<MTLBinaryArchive> session = Metal_GetSessionArchive(device);
        for (id<MTLBinaryArchive> prior : g_priorSessionArchives)
            [archiveSet addObject:prior];
        if (session) [archiveSet addObject:session];
        loadedFromDisk = g_archiveLoadedFromDisk || g_archiveBLoadedFromDisk ||
                         !g_priorSessionArchives.empty();
    }
    if (archiveSet.count) desc.binaryArchives = archiveSet;
    const bool haveArchive = archiveSet.count > 0;
    NSError *err = nil;
    id<MTLRenderPipelineState> pipeline = nil;
    bool archiveHit = false;
    if (haveArchive && loadedFromDisk) {
        pipeline = [device newRenderPipelineStateWithDescriptor:desc
                                                         options:MTLPipelineOptionFailOnBinaryArchiveMiss
                                                      reflection:nil
                                                           error:&err];
        if (pipeline) {
            archiveHit = true;
            const unsigned hits = g_pipelineArchiveHits.fetch_add(1, std::memory_order_acq_rel) + 1;
            if (hits <= 5 || (hits % 500) == 0)
                Metal_Log("pipeline archive: hit — backend compile skipped (%u hits, %u misses so far)",
                          hits, g_pipelineArchiveMisses.load(std::memory_order_acquire));
        } else {
            const unsigned misses = g_pipelineArchiveMisses.fetch_add(1, std::memory_order_acq_rel) + 1;
            if (misses <= 5 || (misses % 5000) == 0)
                Metal_Log("pipeline archive: miss (%s) — creating normally + adding (%u misses, %u hits so far)",
                          err ? [[err localizedDescription] UTF8String] : "unknown error",
                          misses, g_pipelineArchiveHits.load(std::memory_order_acquire));
            err = nil;
        }
    }
    const auto missStart = std::chrono::steady_clock::now();
    if (!pipeline)
        pipeline = [device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (pipeline && haveArchive && !archiveHit) {
        std::lock_guard<std::mutex> lock(g_archiveMutex);
        // SESSIONARCHIVE: adds go only to this launch's session
        // archive — never into a loaded archive (serializing one
        // back decays its contents, measured 2026-12-11).
        id<MTLBinaryArchive> addTarget = Metal_GetSessionArchive(device);
        NSError *aerr = nil;
        // BLACKFIX: add a copy with binaryArchives cleared. The lookup
        // descriptor references the session archive itself; handing that
        // self-referencing descriptor to addRenderPipelineFunctions is
        // the serialize-poisoning shape behind "expecting 'fragment'
        // stage" failures. Pipeline creation above is unchanged.
        MTLRenderPipelineDescriptor *addDesc = [desc copy];
        addDesc.binaryArchives = nil;
        // BLACKFIX2 stage guard: prove vs/ps stages before archive add.
        // Mismatch skips ONLY the archive add; pipeline already created.
        const bool stageOk =
            desc.vertexFunction.functionType == MTLFunctionTypeVertex &&
            desc.fragmentFunction.functionType == MTLFunctionTypeFragment;
        static std::atomic<unsigned> s_badStage{0};
        if (!stageOk) {
            const unsigned bad = s_badStage.fetch_add(1, std::memory_order_relaxed) + 1;
            if (bad == 1 || (bad % 100) == 0)
                Metal_Log("blackfix2: archive add skipped badStage=%u vs=%s ps=%s build=BLACKFIX2",
                          bad,
                          desc.vertexFunction.name ? [desc.vertexFunction.name UTF8String] : "?",
                          desc.fragmentFunction.name ? [desc.fragmentFunction.name UTF8String] : "?");
        }
        if (stageOk && addTarget && !Metal_ArchiveFillActive()) {
            // FIX318: defer persistence add off pipeline lane.
            if (g_deferredAdds318.size() < 2048) {
                g_deferredAdds318.push_back(addDesc);
                g_deferredQueued318.fetch_add(1, std::memory_order_relaxed);
                if (!g_deferredWorker318) { g_deferredWorker318=true;
                    std::thread([device]{ Metal_DeferredAddWorker318(device); }).detach(); }
                g_deferredCv318.notify_one();
            } else g_deferredDropped318.fetch_add(1, std::memory_order_relaxed);
            Metal_NoteArchiveAddMs(std::chrono::duration<double, std::milli>(
                std::chrono::steady_clock::now() - missStart).count());
        } else if (stageOk && addTarget && [addTarget addRenderPipelineFunctionsWithDescriptor:addDesc error:&aerr]) {
            const unsigned adds = g_pipelineArchiveAdds.fetch_add(1, std::memory_order_acq_rel) + 1;
            g_archiveDirtyAdds.fetch_add(1, std::memory_order_acq_rel);
            Metal_NoteArchiveAddMs(std::chrono::duration<double, std::milli>(
                std::chrono::steady_clock::now() - missStart).count());
            if (adds <= 5 || (adds % 5000) == 0)
                Metal_Log("pipeline archive: added pipeline functions (%u adds, %u addFails so far)",
                          adds, g_pipelineArchiveAddFails.load(std::memory_order_acquire));
            Metal_MaybeSerializeArchive(false);
        } else {
            const unsigned fails = g_pipelineArchiveAddFails.fetch_add(1, std::memory_order_acq_rel) + 1;
            if (fails <= 5 || (fails % 500) == 0)
                Metal_Log("pipeline archive: add failed (%s) — %u addFails so far (pipeline itself is fine)",
                          aerr ? [[aerr localizedDescription] UTF8String] : "unknown error", fails);
        }
    }
    if (outError) *outError = err;
    return pipeline;
}

// LOADFIX: set archive-only mode (see g_shaderArchiveOnly above).
// Takes g_shaderMutex itself, like Metal_GetShaderArchive.
void Metal_SetShaderArchiveOnly(bool archiveOnly)
{
    g_shaderArchiveOnly.store(archiveOnly, std::memory_order_release);
}

// Translate + compile one shader (synchronous, Phase 1). The draws agent
// calls this with the device the shader will run on; CreateVertexShader /
// CreatePixelShader leave compiled=false until this runs.
//
// Steps: (a) archive-only skip (warm-up probe — builds nothing, see
// g_shaderArchiveOnly), (b) own a copy of the token stream, (c) FNV-1a
// cache key, (d) MSL source-cache hit or translate + write, (e) Metal
// source compile. ARCHIVEFIX2 removed the old binary-archive
// retrieval (c) and per-shader archive add (f): entry-point functions
// cannot be stored/retrieved individually (addFunction only stores
// visible/intersection functions), so retrieval always missed and the
// add stored nothing. The archive now lives at pipeline creation
// (Metal_CreateRenderPipeline).
// Returns true with sh->library/function filled and compiled=true on
// success; on any failure sets compileFailed=true and returns false.
// Never crashes on a bad shader.
static bool Metal_CompileShaderInner(MetalShader *sh, id<MTLDevice> device)
{
    // SHADERMEM: compiled check first — bytecode is freed after success.
    if (sh && sh->compiled && sh->function) return true;
    if (!sh || !sh->bytecode || !device) return false;

    if (g_shaderArchiveOnly.load(std::memory_order_acquire)) {
        // Warm-up archive-only probe: skip without compiling and
        // without marking failed (compiles on demand later). Builds 0
        // by design now — logged throttled so the log says so plainly.
        static std::atomic<unsigned> s_archiveOnlySkipped{0};
        const unsigned skipped = s_archiveOnlySkipped.fetch_add(1, std::memory_order_acq_rel) + 1;
        if ((skipped % 500) == 1)
            Metal_Log("shader compile: skipped (warm-up archive-only probe builds 0; %u skipped so far — these compile on demand)",
                      skipped);
        return false;
    }
    MetalCompileActivityGuard activity; // burst tracker (log only, no overlay)
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    if (sh->compiled && sh->function) return true; // compiled while waiting
    Metal_FnCacheApplyPendingEvictLocked();

    unsigned tokenCount = Metal_ShaderTokenCountInner239(sh->bytecode);
    if (tokenCount == 0) {
        Metal_Log("shader compile: malformed token stream (no END within 1M DWORDs)");
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    // ONBUILD dedup: hash the borrowed token stream first; a repeat hash
    // fills from the function cache with NO source compile, NO translation
    // and NO bytecode copy. Reflection comes from the cache entry.
    {
        uint64_t hash = Metal_Fnv1a(sh->bytecode, tokenCount * sizeof(DWORD));
        uint8_t stage = sh->isPixel ? 1 : 0;
        hash = Metal_Fnv1a(&stage, 1, hash);
        const uint64_t hash2 = Metal_FnHash2(sh->bytecode, tokenCount, sh->isPixel);
        MetalFnCacheEntry cached;
        if (Metal_FnCacheLookupLocked(hash, hash2, tokenCount, device, &cached)) {
            ++g_fnCacheHits;
            if ((g_fnCacheHits % 5000) == 1)
                Metal_Log("fncache: hit hash=%016llx stage=%s (hits=%u evicts=%u size=%zu) — source compile skipped",
                          (unsigned long long)hash, sh->isPixel ? "ps" : "vs",
                          g_fnCacheHits, g_fnCacheEvicts, g_fnCache.size());
            // Drop any owned copy from a previous failed attempt; the
            // borrowed loadDef pointer is never freed.
            auto ownedIt = g_ownedBytecode.find(sh->bytecode);
            if (ownedIt != g_ownedBytecode.end()) {
                free((void *)sh->bytecode);
                g_ownedBytecode.erase(ownedIt);
            }
            free(sh->mslSource);
            sh->mslSource = nullptr;
            sh->bytecode = nullptr;
            sh->bytecodeSize = 0;
            Metal_SyncShaderCpuCountLocked(sh); // P8: CPU copies released
            sh->contentHash = hash;
            sh->library = nil; // BLACKFIX: do not retain per-shader libraries
            sh->function = cached.function;
            Metal_SetShaderLibKindLocked(sh, 0); // BLACKFIX: no library held
            Metal_FillReflection(sh, &cached.info);
            sh->compiled = true;
            sh->compileFailed = false;
            g_shaderCompileHashes.insert(hash);
            return true;
        }
    }
    // (a) Own a copy of the token stream (the loadDef pointer is borrowed
    // and may not outlive the shader). Free any previous owned copy.
    auto ownedIt = g_ownedBytecode.find(sh->bytecode);
    if (ownedIt != g_ownedBytecode.end()) {
        free((void *)sh->bytecode);
        g_ownedBytecode.erase(ownedIt);
    }
    Metal_SyncShaderCpuCountLocked(sh); // P8: old copy left the total
    DWORD *copy = (DWORD *)malloc(tokenCount * sizeof(DWORD));
    if (!copy) {
        Metal_Log("shader compile: out of memory for %u-DWORD copy", tokenCount);
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    memcpy(copy, sh->bytecode, tokenCount * sizeof(DWORD));
    sh->bytecode = copy;
    sh->bytecodeSize = tokenCount;
    g_ownedBytecode.insert(copy);
    Metal_SyncShaderCpuCountLocked(sh); // P8: new owned copy counted

    // (b) Cache key: FNV-1a over the token stream (version DWORD included)
    // plus the stage bit, under the translator version tag (kMetalShaderCacheTag).
    uint64_t hash = Metal_Fnv1a(copy, tokenCount * sizeof(DWORD));
    uint8_t stage = sh->isPixel ? 1 : 0;
    hash = Metal_Fnv1a(&stage, 1, hash);
    sh->contentHash = hash; // PIPEKEY
    const char *fnName = sh->isPixel ? "fragment_main" : "vertex_main";

    // LOADFIX: unique entry-point name for this shader hash (see
    // Metal_UniqueEntryName above). The archive is keyed by function
    // name, so the bare name would collapse every shader into one
    // entry; the unique name makes each hash its own entry.
    char uniqueName[64];
    Metal_UniqueEntryName(uniqueName, sizeof(uniqueName), sh->isPixel, hash);

    // (d) MSL source cache: hit -> load the source (and the cached
    // reflection — WHITEFIX, see Metal_CacheInfoPath); miss -> translate
    // and write both. Either way the reflection is needed for
    // Metal_FillReflection, but on a hit it comes from the .info file,
    // not from a fresh translation: re-translating on a hit paid the
    // full translator walk for every shader on every launch, which is
    // what made a marker-valid launch compile the frontend's 2121
    // shaders on demand (64.6 s in a 68 s session, white screen).
    char path[1024];
    Metal_CachePath(path, sizeof(path), hash, sh->isPixel);
    char *msl = Metal_ReadFile(path, nullptr);
    bool srcCacheHit = (msl != nullptr);
    MslShaderInfo info;
    if (msl) {
        // WHITEFIX: try the cached reflection first. A valid .info file
        // means the translation is skipped entirely on this hit.
        char infoPath[1024];
        Metal_CacheInfoPath(infoPath, sizeof(infoPath), hash, sh->isPixel);
        if (Metal_ReadInfoFile(infoPath, &info)) {
            // Cached reflection valid — translation skipped. The cached
            // source is authoritative for the compile, as before.
            // RAMCAP1MS: per-shader log lines are churn during zone
            // load (498 compiles in logs-0239); log 1 in 100.
            static std::atomic<unsigned> s_srcHitLog{0};
            if ((s_srcHitLog.fetch_add(1, std::memory_order_relaxed) % 100) == 0)
                Metal_Log("shader %016llx: srcCache hit, reflection cached — translation skipped",
                          (unsigned long long)hash);
        } else {
            // No (or corrupt) .info file: translate once for the
            // reflection, as before, and write the .info file so the
            // next launch skips it.
            char *fresh = Metal_TranslateD3D9ShaderToMSL(copy, tokenCount, &info);
            if (!fresh) {
                Metal_Log("shader %016llx: cached source present but translation failed",
                          (unsigned long long)hash);
                free(msl);
                sh->compileFailed = true;
                ++g_shaderCompileFailed; // phase 3: pre-warm counter
                return false;
            }
            free(fresh); // the cached source is authoritative for the compile
            if (!Metal_WriteInfoFile(infoPath, &info))
                Metal_Log("shader %016llx: reflection-cache write failed (continuing)",
                          (unsigned long long)hash);
        }
    } else {
        msl = Metal_TranslateD3D9ShaderToMSL(copy, tokenCount, &info);
        if (!msl) {
            Metal_Log("shader %016llx: translation failed", (unsigned long long)hash);
            sh->compileFailed = true;
            ++g_shaderCompileFailed; // phase 3: pre-warm counter
            return false;
        }
        if (!Metal_WriteFile(path, msl, strlen(msl)))
            Metal_Log("shader %016llx: source-cache write failed (continuing)",
                      (unsigned long long)hash);
        // WHITEFIX: write the reflection alongside the source so the
        // next launch skips the translation on a hit.
        char infoPath[1024];
        Metal_CacheInfoPath(infoPath, sizeof(infoPath), hash, sh->isPixel);
        if (!Metal_WriteInfoFile(infoPath, &info))
            Metal_Log("shader %016llx: reflection-cache write failed (continuing)",
                      (unsigned long long)hash);
    }

    // LOADFIX: rename the entry point to the unique per-hash name before
    // compiling, so pipeline-archive entries are keyed per hash (see
    // Metal_UniqueEntryName). If the rename fails (unexpected source
    // shape), fall back to the bare name — the compile still works,
    // only the archive entry may collide (fail-open).
    bool renamed = Metal_RenameEntryPoint(&msl, sh->isPixel, uniqueName);
    const char *compileName = renamed ? uniqueName : fnName;
    if (!renamed)
        Metal_Log("shader %016llx: entry-point rename failed (%s) — compiling under bare name (archive entry will collide)",
                  (unsigned long long)hash, sh->isPixel ? "ps" : "vs");

    free(sh->mslSource);
    sh->mslSource = msl;
    Metal_SyncShaderCpuCountLocked(sh); // P8: source counted (post-rename size)
    Metal_ScanColorPlumbing(msl, sh->isPixel, &info); // HITVEIL5
    Metal_FillReflection(sh, &info);
    Metal_LogShaderWarnings(hash, sh, &info);

    // (e) Compile the MSL source. fastMathEnabled = NO: the translation
    // must be faithful, no opcode shortcuts that change output.
    MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
    opts.languageVersion = MTLLanguageVersion2_4;
    opts.fastMathEnabled = NO;
    NSError *err = nil;
    NSString *src = [NSString stringWithUTF8String:msl];
    // Build Q (shadercompile): time the synchronous [device
    // newLibraryWithSource:] call — the half-second hitches in Campaign
    // ("Compiled 13 shaders. Total compilation time is 513.45ms") only
    // ever appear on screen, never in any log, so a 12.5 FPS dip cannot
    // be attributed to a shader hitch vs memory vs draw cost. One line
    // per compile (rare after warm-up; the LRU cap-300 evictions are the
    // recurrence source).
    auto compileStart = std::chrono::steady_clock::now();
    id<MTLLibrary> lib = [device newLibraryWithSource:src options:opts error:&err];
    auto compileEnd = std::chrono::steady_clock::now();
    double compileMs = std::chrono::duration<double, std::milli>(compileEnd - compileStart).count();
    static std::atomic<unsigned> s_compileLog{0};
    if (compileMs > 50.0 || (s_compileLog.fetch_add(1, std::memory_order_relaxed) % 500) == 0) // BLACKFIX log spam
        Metal_Log("shadercompile: t=%.1f hash=%016llx stage=%s ms=%.1f srcCache=%s",
                  (double)Sys_Milliseconds() / 1000.0,
                  (unsigned long long)hash, sh->isPixel ? "ps" : "vs", compileMs,
                  srcCacheHit ? "hit" : "miss");
    if (!lib) {
        Metal_Log("shader %016llx: Metal compile failed: %s\n  msl[0:200]: %.200s",
                  (unsigned long long)hash,
                  err ? [[err localizedDescription] UTF8String] : "unknown error", msl);
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    // ARCHIVEFIX2: plain name lookup. The old CompileToBinary
    // descriptor path existed only to feed the per-shader archive add
    // that stored nothing; pipeline archiving compiles what it needs
    // from the descriptor at addRenderPipelineFunctions time.
    id<MTLFunction> fn = [lib newFunctionWithName:[NSString stringWithUTF8String:compileName]];
    if (!fn) {
        Metal_Log("shader %016llx: compiled library has no %s function",
                  (unsigned long long)hash, compileName);
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    sh->library = nil; // BLACKFIX: release library, keep function only
    sh->function = fn;
    sh->compiled = true;
    sh->compileFailed = false;
    Metal_SetShaderLibKindLocked(sh, 0); // BLACKFIX: no library held
    {
        static std::atomic<unsigned> s_libReleased{0};
        const unsigned released = s_libReleased.fetch_add(1, std::memory_order_relaxed) + 1;
        if (released == 1 || (released % 500) == 0)
            Metal_Log("blackfix: librariesReleased=%u libHolders=0 fnCache=%zu footprintMB=%llu build=BLACKFIX",
                      released, g_fnCache.size(), IOS_RamCapCleanNow("blackfix-lib"));
    }

    // Phase 3 (pre-warm counters): one compile ran — split by
    // source-cache hit/miss and record the distinct hash. This is the
    // only place `compiled` advances: the early `return true` above
    // (already compiled) and every `return false` run no compile.
    ++g_shaderCompileCount;
    if (srcCacheHit) ++g_shaderCompileHits; else ++g_shaderCompileMisses;
    g_shaderCompileTotalMs += compileMs;
    g_shaderCompileHashes.insert(hash);

    // ONBUILD: publish to the dedup cache so the next material/zone with
    // this hash skips the source compile entirely. DEDUPHARDEN verify
    // fields from the owned copy (still live here; freed just below).
    Metal_FnCacheInsertLocked(hash, Metal_FnHash2(copy, tokenCount, sh->isPixel),
                              tokenCount, device, lib, fn, info);

    // SHADERMEM (F5): dead CPU retention — mslSource + owned bytecode
    // are never re-read after success (compiled guard blocks re-entry).
    free(sh->mslSource);
    sh->mslSource = nullptr;
    auto ownedFree = g_ownedBytecode.find(sh->bytecode);
    if (ownedFree != g_ownedBytecode.end()) {
        free((void *)sh->bytecode);
        g_ownedBytecode.erase(ownedFree);
        sh->bytecode = nullptr;
        sh->bytecodeSize = 0;
    }
    Metal_SyncShaderCpuCountLocked(sh); // P8: both copies left the total
    return true;
}

// POOLFIX (F4): drain per-compile autoreleased temporaries.
bool Metal_CompileShader(MetalShader *sh, id<MTLDevice> device)
{
    @autoreleasepool {
        return Metal_CompileShaderInner(sh, device);
    }
}

// Force the session binary archive to disk now (e.g. on shutdown / zone
// unload). FILLHARDEN: true iff nothing dirty remains unpersisted.
bool Metal_FlushShaderCache(void)
{
    const auto flushStart = std::chrono::steady_clock::now();
    unsigned jobId = 0;
    {
        std::lock_guard<std::mutex> lock(g_archiveMutex);
        if (g_archiveDirtyAdds.load(std::memory_order_acquire) == 0)
            return true;
        Metal_MaybeSerializeArchive(true);
        jobId = g_serForcedJob200;
        g_serForcedJob200 = 0;
    }
    if (!jobId) return false;
    bool ok = Metal_WaitSerialize200(jobId);
    g_logSerializeUsTotal.fetch_add(
        (uint64_t)(std::chrono::duration<double, std::milli>(
                       std::chrono::steady_clock::now() - flushStart)
                       .count() * 1000.0),
        std::memory_order_relaxed); /* caller-thread blocking only */
    return ok;
}

// Phase 3 (shader pre-warm): snapshot the cumulative compile counters
// (declared in metal_internal.h). The pre-warm diffs two snapshots
// around each zone load for its per-zone prewarmsum: line.
void Metal_GetShaderCompileStats(MetalShaderCompileStats *out)
{
    if (!out) return;
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    out->compiled = g_shaderCompileCount;
    out->distinct = (unsigned)g_shaderCompileHashes.size();
    out->srcCacheHits = g_shaderCompileHits;
    out->srcCacheMisses = g_shaderCompileMisses;
    out->failed = g_shaderCompileFailed;
    out->totalMs = g_shaderCompileTotalMs;
    out->archiveHits = g_pipelineArchiveHits.load(std::memory_order_acquire);
    out->archiveMisses = g_pipelineArchiveMisses.load(std::memory_order_acquire);
    out->archiveAdds = g_pipelineArchiveAdds.load(std::memory_order_acquire);
    out->archiveAddFails = g_pipelineArchiveAddFails.load(std::memory_order_acquire);
    out->fnCacheHits = g_fnCacheHits;
    out->fnCacheEvicts = g_fnCacheEvicts;
    out->fnCacheSize = (unsigned)g_fnCache.size();
    out->fnCacheVerifyFails = g_fnCacheVerifyFails.load(std::memory_order_relaxed); // DEDUPHARDEN
    out->fnCachePeak = g_fnCachePeak;               // DEDUPHARDEN
    out->archiveDirty = g_archiveDirtyAdds.load(std::memory_order_acquire); // FILLHARDEN E
    out->archiveAddMs = (double)g_archiveAddUsTotal.load(std::memory_order_acquire) / 1000.0;
    out->archiveAddMaxMs = (double)g_archiveAddUsMax.load(std::memory_order_acquire) / 1000.0;
}

// PROBES1 P8 (metalsum): the existing pipeline-archive counters,
// read relaxed for the diag emit (no g_shaderMutex, no duplicates).
void Metal_GetArchiveCounts(unsigned *hits, unsigned *misses,
                            unsigned *adds, unsigned *addFails)
{
    if (hits) *hits = g_pipelineArchiveHits.load(std::memory_order_relaxed);
    if (misses) *misses = g_pipelineArchiveMisses.load(std::memory_order_relaxed);
    if (adds) *adds = g_pipelineArchiveAdds.load(std::memory_order_relaxed);
    if (addFails) *addFails = g_pipelineArchiveAddFails.load(std::memory_order_relaxed);
}

// DROP245: lock-free archive-add total for drop-cause logging
// (Metal_GetShaderCompileStats takes g_shaderMutex; the presented
// handler must never block on it).
uint64_t Metal_ArchiveAddUs245(void)
{
    return g_archiveAddUsTotal.load(std::memory_order_relaxed);
}

// DEDUPHARDEN: lock-free verify-fail count for metalsum (never blocks
// the diag/memory-warning path on g_shaderMutex).
unsigned Metal_FnCacheVerifyFails(void)
{
    return g_fnCacheVerifyFails.load(std::memory_order_relaxed);
}

// PROBES1 P8 (metalsum): archive file size in bytes, both archive
// files summed (-1 = neither exists). Stat only, no g_shaderMutex:
// the paths are stable once the cache dir is set up, and a racing
// serialize skews one sample at most.
long long Metal_ShaderArchiveFileBytes(void)
{
    // BLACKFIX2: cache 30 s — metalsum tick must not readdir-scan the
    // ~36k-entry metal dir every sample.
    static long long s_cached = -2;
    static std::chrono::steady_clock::time_point s_cachedAt{};
    const auto nowCache = std::chrono::steady_clock::now();
    if (s_cached != -2 && nowCache - s_cachedAt < std::chrono::seconds(30))
        return s_cached;
    char path[1024];
    struct stat st;
    long long total = -1;
    Metal_ArchivePath(path, sizeof(path));
    if (stat(path, &st) == 0)
        total = (long long)st.st_size;
    Metal_ArchivePathB(path, sizeof(path));
    if (stat(path, &st) == 0)
        total = (total < 0 ? 0 : total) + (long long)st.st_size;
    // SESSIONARCHIVE: session files count too (fill-marker gate and
    // metalsum must see the archive a fresh install actually built).
    const char *dir = Metal_CacheDir();
    if (dir && *dir) {
        char prefix[128];
        snprintf(prefix, sizeof(prefix), "pipelines-%s-s", kMetalShaderCacheTag);
        const size_t prefixLen = strlen(prefix);
        const char *suffix = ".metallibarchive";
        const size_t suffixLen = strlen(suffix);
        if (DIR *d = opendir(dir)) {
            while (dirent *e = readdir(d)) {
                const char *name = e->d_name;
                const size_t len = strlen(name);
                if (len <= prefixLen + suffixLen) continue;
                if (strncmp(name, prefix, prefixLen) != 0) continue;
                if (strcmp(name + len - suffixLen, suffix) != 0) continue;
                char full[1200];
                snprintf(full, sizeof(full), "%s/%s", dir, name);
                if (stat(full, &st) == 0)
                    total = (total < 0 ? 0 : total) + (long long)st.st_size;
            }
            closedir(d);
        }
    }
    s_cached = total;
    s_cachedAt = nowCache;
    return total;
}

// Free the resources Metal_CompileShader owns for a shader: the owned
// bytecode copy (if any) and the MSL source. Call this when the MetalShader
// is destroyed; without it the ~4 KB/shader bytecode copy leaks per shader
// (see the file header). The Obj-C library/function are __strong struct
// fields under ARC and release with the struct; this only nils the pointers.
void Metal_FreeShader(MetalShader *sh)
{
    if (!sh) return;
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    auto it = g_ownedBytecode.find(sh->bytecode);
    if (it != g_ownedBytecode.end()) {
        free((void *)sh->bytecode);
        g_ownedBytecode.erase(it);
    }
    free(sh->mslSource);
    sh->mslSource = nullptr;
    sh->bytecode = nullptr;
    sh->bytecodeSize = 0;
    sh->library = nil;
    sh->function = nil;
    Metal_SetShaderLibKindLocked(sh, 0); // P8: no live library held
    Metal_SyncShaderCpuCountLocked(sh); // P8: CPU copies released
}

// ONBUILD: memory-warning evict-all for the dedup cache (declared in
// metal_internal.h; called from ios_main's memory-warning handler).
// Never blocks the UIKit thread on a compile in flight: if the compile
// mutex is busy, the eviction defers to the next compile/precompile.
void Metal_EvictFunctionCache(void)
{
    std::unique_lock<std::mutex> lock(g_shaderMutex, std::try_to_lock);
    if (!lock.owns_lock()) {
        g_fnCacheEvictPending.store(true, std::memory_order_release);
        Metal_Log("fncache: memory-warning evict deferred (compile in flight)");
        return;
    }
    Metal_FnCacheClearLocked("memory warning");
}

// ONBUILD: burst-log context setter (declared in metal_internal.h).
void Metal_SetCompileContext(const char *context, const char *mapName)
{
    std::lock_guard<std::mutex> lock(g_compileContextMutex);
    snprintf(g_compileContext, sizeof(g_compileContext), "%s",
             context && *context ? context : "menu");
    snprintf(g_compileContextMap, sizeof(g_compileContextMap), "%s",
             mapName && *mapName ? mapName : "-");
}

// ONBUILD background precompile (declared in metal_internal.h): compile
// one shader by content hash from the persistent source cache into the
// dedup cache, so the first real draw/material referencing it hits the
// cache instead of paying newLibraryWithSource on the engine thread.
// This is the under-the-hood residue of the one-build design: iOS 17
// has no API to retrieve a vertex/fragment MTLFunction from the binary
// archive, so each distinct shader still source-compiles once per
// session — here it happens on a background worker, before use.
// Fail-open: missing source/.info (hash never swept) returns false and
// the shader compiles on demand exactly as today. The source read +
// compile run OUTSIDE g_shaderMutex (newLibraryWithSource is thread-
// safe); only cache/counter updates take the lock, so a foreground
// compile is never blocked behind a background one for more than the
// insert. A duplicate compile racing the engine thread is harmless:
// first insert wins.
bool Metal_PrecompileShaderHash(uint64_t hash, bool isPixel, id<MTLDevice> device)
{
    if (!device || !hash) return false;
    @autoreleasepool {
        {
            std::lock_guard<std::mutex> lock(g_shaderMutex);
            Metal_FnCacheApplyPendingEvictLocked();
            // DEDUPHARDEN: no token stream here — hash2/tokenCount
            // unverified (0), device still verified.
            if (Metal_FnCacheLookupLocked(hash, 0, 0, device, nullptr)) return true;
        }
        char path[1024], infoPath[1024];
        Metal_CachePath(path, sizeof(path), hash, isPixel);
        Metal_CacheInfoPath(infoPath, sizeof(infoPath), hash, isPixel);
        char *msl = Metal_ReadFile(path, nullptr);
        if (!msl) return false;
        MslShaderInfo info;
        if (!Metal_ReadInfoFile(infoPath, &info)) {
            free(msl);
            return false; // no reflection cached: on-demand path translates
        }
        char uniqueName[64];
        Metal_UniqueEntryName(uniqueName, sizeof(uniqueName), isPixel, hash);
        const bool renamed = Metal_RenameEntryPoint(&msl, isPixel, uniqueName);
        MTLCompileOptions *opts = [[MTLCompileOptions alloc] init];
        opts.languageVersion = MTLLanguageVersion2_4;
        opts.fastMathEnabled = NO;
        NSError *err = nil;
        NSString *src = [NSString stringWithUTF8String:msl];
        const auto compileStart = std::chrono::steady_clock::now();
        id<MTLLibrary> lib = [device newLibraryWithSource:src options:opts error:&err];
        const double compileMs = std::chrono::duration<double, std::milli>(
            std::chrono::steady_clock::now() - compileStart).count();
        Metal_ScanColorPlumbing(msl, isPixel, &info); // HITVEIL5
        free(msl);
        if (!lib) {
            Metal_Log("precompile: hash=%016llx stage=%s failed (%s) — compiles on demand",
                      (unsigned long long)hash, isPixel ? "ps" : "vs",
                      err ? [[err localizedDescription] UTF8String] : "unknown error");
            return false;
        }
        id<MTLFunction> fn = [lib newFunctionWithName:
            [NSString stringWithUTF8String:renamed ? uniqueName
                                                   : (isPixel ? "fragment_main" : "vertex_main")]];
        if (!fn) return false;
        std::lock_guard<std::mutex> lock(g_shaderMutex);
        Metal_FnCacheInsertLocked(hash, 0, 0, device, lib, fn, info);
        ++g_shaderCompileCount;
        ++g_shaderCompileHits; // source-cache hit by construction
        g_shaderCompileTotalMs += compileMs;
        g_shaderCompileHashes.insert(hash);
        return true;
    }
}

bool Metal_FunctionForHash(uint64_t hash, bool isPixel, id<MTLDevice> device,
                           id<MTLFunction> *outFunction)
{
    if (!Metal_PrecompileShaderHash(hash, isPixel, device)) return false;
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    MetalFnCacheEntry entry;
    if (!Metal_FnCacheLookupLocked(hash, 0, 0, device, &entry)) return false;
    if (outFunction) *outFunction = entry.function;
    return entry.function != nil;
}
