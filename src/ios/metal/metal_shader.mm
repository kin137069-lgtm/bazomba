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
//   Compiled libraries (best-effort): one MTLBinaryArchive per session,
//     <Metal_CacheDir()>/pipelines-<tag>.metallibarchive, loaded lazily
//     once, added to after each source compile, serialized throttled
//     (only if >5 s since the last serialize) or on Metal_FlushShaderCache().
//     ARCHIVEFIX: the throttle was broken (g_lastArchiveSerialize init
//     to time_point::min() overflowed, so it never opened) — fixed to
//     epoch init, and the archive is also flushed on background.
//     Load-vs-create (WWDC 2020 session 10615): desc.url loads an
//     EXISTING archive file; url = nil creates a new, empty archive.
//     A URL pointing at a file that does not exist yet fails with
//     "Invalid URL", so first launch creates the archive in memory and
//     serializeToURL writes the file; later launches load it.
//     Any archive failure falls back to the source path and NEVER breaks
//     the build or the shader path.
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

#include "metal_internal.h"

#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <set>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unordered_set>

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
                   if (it->second.first == D3DDECLUSAGE_COLOR)
                       return "vin." + attribName(it->second.first, it->second.second) + ".bgra";
                   return "vin." + attribName(it->second.first, it->second.second); }
        case RT_OUTPUT: {
            auto it = c.outputs.find(o.reg);
            if (it != c.outputs.end()) {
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

// Cache tag for the MSL source cache and the binary archive filename.
// Bumped msl2 -> msl3 on 2026-12-09: the varying table gained TEXCOORD9-15
// (the 00:05 device test failed 65 shaders with "no member named
// 'v_TEXCOORD9' in 'vertex_out'"). The new varyings shift COLOR/NORMAL/...
// locations, so every cached msl2 pipeline is abandoned at once.
const char *kMetalShaderCacheTag = "msl4"; // ARCHIVEFIX: was "msl3" — the tag changed with the move to the persistent Documents/BO1/metal cache dir, so the sweep runs once and rebuilds the source cache + archive in the new location (a stale msl3 archive/manifest in the old Library/ dir is abandoned, not reused).

// Walk the token stream to the END token (same advance logic as the census
// walker / translator: opcode = token & 0xFFFF, length = (token>>24)&0xF
// DWORDs after the opcode token, COMMENT skip, END stop). Returns the DWORD
// count INCLUDING the END token, or 0 when no END appears within 1M DWORDs
// (malformed stream — the census found 0 of these across ~7,700 shaders).
// The caller must own a buffer the walk can read; real streams end within
// ~1K DWORDs, so the 1M bound is a backstop, not a size to rely on.
unsigned Metal_ShaderTokenCount(const DWORD *tok) {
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

// Binary archive (best-effort compiled-function cache), kept for the
// session. Functions compiled this session are added to it (step (f)
// below) and serialized to disk; a later session reuses them through
// MTLFunctionDescriptor.binaryArchives / pipeline-descriptor
// .binaryArchives at pipeline creation time — that is the only public
// way to consume a binary archive. There is NO public API to build an
// MTLLibrary from a binary archive ([device
// newLibraryWithBinaryArchive:error:] does not exist), so no
// archive-hit function lookup is possible here; the MSL source cache
// (step (d)) is what skips re-translation, and the compile still runs
// once per session per shader. Metal_GetShaderArchive (file scope,
// below) exposes the session archive so Metal_BuildPipeline can set
// desc.binaryArchives.
id<MTLBinaryArchive> g_archive = nil;
id<MTLDevice> g_archiveDevice = nil;
id<MTLDevice> g_archiveFailedDevice = nil; // creation failed for this device: don't retry every shader (log once)
std::chrono::steady_clock::time_point g_lastArchiveSerialize =
    // ARCHIVEFIX: was time_point::min() — `now - min()` OVERFLOWS int64
    // nanoseconds (now ≈ uptime ≥ 0; min() = INT64_MIN) and wraps to a
    // large NEGATIVE duration, so `now - min() < 5s` was ALWAYS true and
    // the throttle NEVER opened: the archive was never serialized via
    // the throttled path (zero "shader cache:" lines in 14 LOADFIX
    // launches). Only Metal_FlushShaderCache (force=true) bypassed it,
    // and that only runs during the sweep — skipped on marker-valid
    // launches. Epoch init makes `now - epoch` = uptime (positive,
    // > 5s), so the first serialize runs.
    std::chrono::steady_clock::time_point{};

// One mutex for the whole compile path: the archive object, the serialize
// timestamp and the owned-bytecode set are all session-global. Shader
// creation is render-thread-only, so this never contends in practice.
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
// LOADFIX: archive-hit counter (shaders served from the persisted
// binary archive with no source compile and no per-shader library
// retained) + archive-miss counter (fell through to source compile).
unsigned g_shaderArchiveHits = 0;
unsigned g_shaderArchiveMisses = 0;

// LOADFIX (2026-12-10): archive-only mode for the deferred frontend
// warm-up (see Metal_SetShaderArchiveOnly below). When true,
// Metal_CompileShader serves archive hits and SKIPS any shader not in
// the archive — it returns false without compiling and WITHOUT marking
// the shader failed, so the shader still compiles on demand later.
// Lets the warm-up touch the frontend's shaders without stalling a
// frame on a source compile.
bool g_shaderArchiveOnly = false;

// LOADFIX: unique entry-point name per shader hash.
//
// Every shader's MSL source uses the same entry-point name
// ("vertex_main" / "fragment_main"), so a binary archive keyed by
// function name would collapse all 5,834 shaders into ONE entry — the
// archive as wired before this fix could never serve a second launch.
// The unique name ("vertex_main_<16 hex hash>" /
// "fragment_main_<16 hex hash>") makes each hash its own archive
// entry. The pipeline uses the MTLFunction object, never the name, so
// renaming is invisible to rendering. The rename happens on the MSL
// source text before newLibraryWithSource (Metal_RenameEntryPoint
// below); retrieval uses the same unique name.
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

// LOADFIX: receiver library for binary-archive retrieval.
//
// newFunctionWithDescriptor: is an MTLLibrary method — it needs SOME
// library to call it on. The receiver's contents only matter on an
// archive MISS (Metal then compiles the function from the receiver).
// This stub library contains functions named "stub_vs" / "stub_ps" —
// deliberately NOT "vertex_main" / "fragment_main" — so a miss cleanly
// returns nil instead of a wrong stub function, and the caller falls
// through to the source-compile path. Compiled once per session
// (a trivial source, ~ms); a failure is fail-open (retrieval skipped).
id<MTLLibrary> g_receiverLibrary = nil;
id<MTLDevice> g_receiverDevice = nil;
id<MTLLibrary> Metal_GetReceiverLibrary(id<MTLDevice> device) {
    if (g_receiverLibrary && g_receiverDevice == device) return g_receiverLibrary;
    if (!device) return nil;
    static const char *kStubSrc =
        "#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 stub_vs() { return float4(0); }\n"
        "fragment float4 stub_ps() { return float4(0); }\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:[NSString stringWithUTF8String:kStubSrc]
                                               options:nil error:&err];
    if (!lib) {
        Metal_Log("archive: receiver library compile failed (%s) — retrieval disabled this session",
                  err ? [[err localizedDescription] UTF8String] : "unknown error");
        return nil;
    }
    g_receiverLibrary = lib;
    g_receiverDevice = device;
    return lib;
}

// Load (or create) the session archive for this device. Caller holds
// g_shaderMutex. Returns nil on any failure — the source path carries on.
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
    if (fileExists) desc.url = url;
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
    g_archive = archive;
    g_archiveDevice = device;
    // ARCHIVEFIX: log the archive state once per session so the next
    // log proves whether the archive file exists and is being reused.
    // (Before this, the archive state was silent — 14 LOADFIX launches
    // with archive=0 and zero "shader cache:" lines, and nothing said
    // whether the file existed at all.)
    {
        struct stat st;
        long long bytes = (stat(path, &st) == 0) ? (long long)st.st_size : -1;
        if (fileExists)
            Metal_Log("shader cache: archive loaded from %s (%lld bytes) — lookups will hit if the names match",
                      path, bytes);
        else
            Metal_Log("shader cache: no archive file at %s — starting empty in memory (first launch after install or after a cache delete; the sweep / map loads will populate it)",
                      path);
    }
    return g_archive;
}

// Serialize the session archive to disk, throttled to one write per 5 s
// unless forced (Metal_FlushShaderCache). Caller holds g_shaderMutex.
// Best-effort: a failure is logged and the source cache still works.
void Metal_MaybeSerializeArchive(bool force) {
    if (!g_archive) return;
    auto now = std::chrono::steady_clock::now();
    if (!force && now - g_lastArchiveSerialize < std::chrono::seconds(5)) return;
    char path[1024];
    Metal_ArchivePath(path, sizeof(path));
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
    NSError *err = nil;
    if (![g_archive serializeToURL:url error:&err]) {
        Metal_Log("shader cache: archive serialize failed (%s)",
                  err ? [[err localizedDescription] UTF8String] : "unknown error");
        return;
    }
    g_lastArchiveSerialize = now;
    // LOADFIX: serialize SUCCESS was silent — only failures logged, so
    // the 21:35 log had zero serialize lines and the archive state was
    // unverifiable (the 13:43 session's "Nothing to serialize" proved
    // the archive was empty, but nothing ever proved a non-empty one).
    // Log the first success per session and then at most once per 60 s,
    // with the file size, so the next test proves the archive is being
    // populated: a growing byte count + archive hits on the next launch.
    static unsigned s_archiveSerializeSuccesses = 0;
    static std::chrono::steady_clock::time_point s_archiveSerializeLastLog =
        std::chrono::steady_clock::time_point::min();
    ++s_archiveSerializeSuccesses;
    if (s_archiveSerializeSuccesses == 1 ||
        now - s_archiveSerializeLastLog >= std::chrono::seconds(60)) {
        s_archiveSerializeLastLog = now;
        struct stat st;
        long long bytes = (stat(path, &st) == 0) ? (long long)st.st_size : -1;
        Metal_Log("shader cache: archive serialized ok (%u writes this session, %lld bytes)",
                  s_archiveSerializeSuccesses, bytes);
    }
}

// Fill MetalShader reflection from the translator info. samplerDim is
// mapped from the translator's D3DSTT values (2=2D, 3=cube, 4=volume) to
// the header's encoding (1=2D, 2=cube, 3=volume) — see the file header.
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

} // namespace

// File-scope accessor for the pipeline builder (metal_device.mm):
// returns the session binary archive, creating it (in memory, when no
// archive file exists yet) or loading it (when one does) as needed.
// Takes g_shaderMutex itself, unlike Metal_GetArchive. Declare in
// metal_internal.h; returns nil when the archive is unavailable — the
// caller must tolerate nil (set desc.binaryArchives only when non-nil).
id<MTLBinaryArchive> Metal_GetShaderArchive(id<MTLDevice> device)
{
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    return Metal_GetArchive(device);
}

// LOADFIX: set archive-only mode (see g_shaderArchiveOnly above).
// Takes g_shaderMutex itself, like Metal_GetShaderArchive.
void Metal_SetShaderArchiveOnly(bool archiveOnly)
{
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    g_shaderArchiveOnly = archiveOnly;
}

// LOADFIX: load a shader's reflection (MslShaderInfo) for a hash: from
// the cached .info file when present, else translate once (cheap — the
// translator walk, NOT a Metal compile) and write the .info for next
// time. Returns false only when the translation itself fails (caller
// fills zeros and carries on — a reflection miss must never fail a
// compile). Used by the archive-hit path (which never touches the MSL
// source) and by step (d) below.
bool Metal_LoadReflection(uint64_t hash, bool isPixel, const DWORD *tokens, unsigned tokenCount, MslShaderInfo *out) {
    char infoPath[1024];
    Metal_CacheInfoPath(infoPath, sizeof(infoPath), hash, isPixel);
    if (Metal_ReadInfoFile(infoPath, out)) return true;
    char *fresh = Metal_TranslateD3D9ShaderToMSL(tokens, tokenCount, out);
    if (!fresh) return false;
    free(fresh); // the cached source (or the archive) is authoritative; only the reflection was needed
    Metal_WriteInfoFile(infoPath, out);
    return true;
}

// Translate + compile one shader (synchronous, Phase 1). The draws agent
// calls this with the device the shader will run on; CreateVertexShader /
// CreatePixelShader leave compiled=false until this runs.
//
// Steps: (a) own a copy of the token stream, (b) FNV-1a cache key,
// (c) binary-archive retrieval (LOADFIX — see below), (d) MSL
// source-cache hit or translate + write, (e) Metal source compile,
// (f) add the compiled function to the archive (best-effort, throttled
// serialize).
// Returns true with sh->library/function filled and compiled=true on
// success; on any failure sets compileFailed=true and returns false.
// Never crashes on a bad shader.
bool Metal_CompileShader(MetalShader *sh, id<MTLDevice> device)
{
    if (!sh || !sh->bytecode || !device) return false;
    if (sh->compiled && sh->function) return true; // already compiled

    std::lock_guard<std::mutex> lock(g_shaderMutex);
    if (sh->compiled && sh->function) return true; // compiled while waiting

    // (a) Own a copy of the token stream (the loadDef pointer is borrowed
    // and may not outlive the shader). Free any previous owned copy.
    unsigned tokenCount = Metal_ShaderTokenCount(sh->bytecode);
    if (tokenCount == 0) {
        Metal_Log("shader compile: malformed token stream (no END within 1M DWORDs)");
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    auto ownedIt = g_ownedBytecode.find(sh->bytecode);
    if (ownedIt != g_ownedBytecode.end()) {
        free((void *)sh->bytecode);
        g_ownedBytecode.erase(ownedIt);
    }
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

    // (b) Cache key: FNV-1a over the token stream (version DWORD included)
    // plus the stage bit, under the translator version tag (kMetalShaderCacheTag).
    uint64_t hash = Metal_Fnv1a(copy, tokenCount * sizeof(DWORD));
    uint8_t stage = sh->isPixel ? 1 : 0;
    hash = Metal_Fnv1a(&stage, 1, hash);
    const char *fnName = sh->isPixel ? "fragment_main" : "vertex_main";

    // LOADFIX: unique entry-point name for this shader hash (see
    // Metal_UniqueEntryName above). The archive is keyed by function
    // name, so the bare name would collapse every shader into one
    // entry; the unique name makes each hash its own entry.
    char uniqueName[64];
    Metal_UniqueEntryName(uniqueName, sizeof(uniqueName), sh->isPixel, hash);

    // (c) Binary-archive retrieval (LOADFIX). Try the persisted archive
    // FIRST, before the MSL source cache or any translation. The note
    // on g_archive claimed no lookup API exists — that was wrong:
    // WWDC21 session 10229 documents it (put the archive on the
    // function descriptor's binaryArchives and call [library
    // newFunctionWithDescriptor:]; a hit returns the compiled function
    // immediately, with no recompile). The old code never retrieved:
    // it added functions under the bare names and only wired the
    // archive into pipeline descriptors, where it is a no-op because
    // the functions are already compiled by then. That is why every
    // launch re-ran newLibraryWithSource for all 5,834 map shaders
    // (95.6 s in the Shangri-La load) even though the sweep had
    // "compiled" them before — compiles are per-process, and only the
    // archive survives a relaunch.
    // On a hit there is no source compile and no per-shader library
    // retained (sh->library stays nil — the function lives in the
    // archive's memory-mapped backing, not in per-shader heap). That
    // is what keeps Metal memory flat during map loads: each retained
    // library was ~100-200 KB, and 5,834 of them were the ~790 MB
    // climb (metal 395 -> 1,185 MB, footprint 1,333 -> 2,259 MB).
    // Fail-open: any failure falls through to the source path below.
    id<MTLBinaryArchive> archive = Metal_GetArchive(device);
    if (archive) {
        MTLFunctionDescriptor *fd = [[MTLFunctionDescriptor alloc] init];
        fd.name = [NSString stringWithUTF8String:uniqueName];
        fd.binaryArchives = @[ archive ];
        fd.options = MTLFunctionOptionCompileToBinary;
        id<MTLLibrary> receiver = Metal_GetReceiverLibrary(device);
        NSError *rerr = nil;
        id<MTLFunction> fn = receiver ? [receiver newFunctionWithDescriptor:fd error:&rerr] : nil;
        if (fn) {
            // Archive hit: no source compile, no per-shader library.
            // Reflection is still needed for the draw path — load it
            // from the .info cache (or translate once, cheap, if the
            // .info is missing). The MSL source is never read on a hit.
            MslShaderInfo info;
            if (!Metal_LoadReflection(hash, sh->isPixel, copy, tokenCount, &info))
                memset(&info, 0, sizeof(info));
            Metal_FillReflection(sh, &info);
            Metal_LogShaderWarnings(hash, sh, &info);
            sh->function = fn;
            sh->library = nil;
            sh->compiled = true;
            sh->compileFailed = false;
            ++g_shaderCompileCount;
            ++g_shaderArchiveHits;
            g_shaderCompileHashes.insert(hash);
            // ARCHIVEFIX: throttled hit log (first 5 + every 500th) with
            // the name looked up — a good launch has ~1,500 hits, and an
            // unthrottled line per hit would flood the log. The count in
            // the shadersum line carries the total.
            {
                static unsigned s_archiveHitLogged = 0;
                if ((++s_archiveHitLogged <= 5) || (s_archiveHitLogged % 500) == 0)
                    Metal_Log("shader %016llx: archive hit (%s) — compile skipped (%u hits so far)",
                              (unsigned long long)hash, uniqueName, s_archiveHitLogged);
            }
            return true;
        }
        ++g_shaderArchiveMisses;
        // ARCHIVEFIX: a miss was completely silent before — 14 LOADFIX
        // launches with archive=0 and nothing naming what was looked
        // up. Log throttled (first 5 + every 500th) with the unique
        // name, so the next log proves whether lookups use the right
        // names and whether the archive file was even there.
        {
            static unsigned s_archiveMissLogged = 0;
            if ((++s_archiveMissLogged <= 5) || (s_archiveMissLogged % 500) == 0)
                Metal_Log("shader %016llx: archive miss (%s) — compiling from source (%u misses so far)",
                          (unsigned long long)hash, uniqueName, s_archiveMissLogged);
        }
        if (g_shaderArchiveOnly) {
            // Warm-up archive-only mode: do NOT compile from source
            // here — the shader will compile on demand later. Not a
            // failure: leave compileFailed clear so the retry happens.
            // Throttled: one line per 500 skips, the count says the rest.
            static unsigned s_archiveOnlySkipped = 0;
            if ((++s_archiveOnlySkipped % 500) == 1)
                Metal_Log("shader %016llx: archive miss, skipped (warm-up archive-only, %u skipped so far)",
                          (unsigned long long)hash, s_archiveOnlySkipped);
            return false;
        }
    } else if (g_shaderArchiveOnly) {
        // No archive at all and the warm-up is archive-only: skip.
        return false;
    }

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
    // compiling, so the compiled function and the archive entry are
    // keyed per hash (see Metal_UniqueEntryName). If the rename fails
    // (unexpected source shape), fall back to the bare name — the
    // compile still works, only the archive entry collides (fail-open).
    bool renamed = Metal_RenameEntryPoint(&msl, sh->isPixel, uniqueName);
    const char *compileName = renamed ? uniqueName : fnName;
    if (!renamed)
        Metal_Log("shader %016llx: entry-point rename failed (%s) — compiling under bare name (archive entry will collide)",
                  (unsigned long long)hash, sh->isPixel ? "ps" : "vs");

    free(sh->mslSource);
    sh->mslSource = msl;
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
    // LOADFIX: create the function through a descriptor with
    // MTLFunctionOptionCompileToBinary (the WWDC21 10229 flow) so the
    // function is backend-compiled to binary form and step (f) can store
    // it in the archive. The old path used newFunctionWithName (AIR
    // only); adds from an AIR-only function stored NOTHING — the 13:43
    // session logged zero "archive add failed" lines yet serialize
    // failed "Nothing to serialize", i.e. every add returned YES and the
    // archive still stayed empty. Fallback: if the descriptor path ever
    // returns nil (e.g. if descriptor creation rejects an entry-point
    // function), fall back to newFunctionWithName — rendering must never
    // depend on the archive working. The fallback is throttled (first +
    // every 500th) so a systematic failure names itself without flooding
    // the log; the add-failure line in step (f) then carries Metal's
    // exact error for the cause.
    id<MTLFunction> fn = nil;
    {
        MTLFunctionDescriptor *fd = [[MTLFunctionDescriptor alloc] init];
        fd.name = [NSString stringWithUTF8String:compileName];
        fd.options = MTLFunctionOptionCompileToBinary;
        NSError *derr = nil;
        fn = [lib newFunctionWithDescriptor:fd error:&derr];
        if (!fn) {
            static unsigned s_descFallbacks = 0;
            if ((++s_descFallbacks % 500) == 1)
                Metal_Log("shader %016llx: newFunctionWithDescriptor (CompileToBinary) failed (%s) — falling back to newFunctionWithName (%u fallbacks so far)",
                          (unsigned long long)hash,
                          derr ? [[derr localizedDescription] UTF8String] : "unknown error",
                          s_descFallbacks);
            fn = [lib newFunctionWithName:[NSString stringWithUTF8String:compileName]];
        }
    }
    if (!fn) {
        Metal_Log("shader %016llx: compiled library has no %s function",
                  (unsigned long long)hash, compileName);
        sh->compileFailed = true;
        ++g_shaderCompileFailed; // phase 3: pre-warm counter
        return false;
    }
    sh->library = lib;
    sh->function = fn;
    sh->compiled = true;
    sh->compileFailed = false;

    // Phase 3 (pre-warm counters): one compile ran — split by
    // source-cache hit/miss and record the distinct hash. This is the
    // only place `compiled` advances: the early `return true` above
    // (already compiled) and every `return false` run no compile.
    ++g_shaderCompileCount;
    if (srcCacheHit) ++g_shaderCompileHits; else ++g_shaderCompileMisses;
    g_shaderCompileTotalMs += compileMs;
    g_shaderCompileHashes.insert(hash);

    // (f) Add the compiled function to the binary archive (best-effort) and
    // serialize throttled. An archive failure never fails the shader.
    // LOADFIX: the descriptor name is the UNIQUE per-hash name — the old
    // code used the bare "vertex_main"/"fragment_main", so every shader
    // overwrote the same single archive entry and retrieval could never
    // work. `archive` is the session archive from step (c) above.
    // The descriptor also carries MTLFunctionOptionCompileToBinary (the
    // WWDC21 10229 flow): the function must be in binary form for the
    // archive to store it — a plain descriptor stored nothing (see the
    // 13:43 "Nothing to serialize" evidence in step (e) above).
    if (archive) {
        MTLFunctionDescriptor *fd = [[MTLFunctionDescriptor alloc] init];
        fd.name = [NSString stringWithUTF8String:compileName];
        fd.options = MTLFunctionOptionCompileToBinary;
        NSError *aerr = nil;
        if ([archive addFunctionWithDescriptor:fd library:lib error:&aerr]) {
            Metal_MaybeSerializeArchive(false);
        } else {
            Metal_Log("shader %016llx: archive add failed (%s)",
                      (unsigned long long)hash,
                      aerr ? [[aerr localizedDescription] UTF8String] : "unknown error");
        }
    }
    return true;
}

// Force the session binary archive to disk now (e.g. on shutdown / zone
// unload). Best-effort; a failure is logged and harmless.
void Metal_FlushShaderCache(void)
{
    std::lock_guard<std::mutex> lock(g_shaderMutex);
    Metal_MaybeSerializeArchive(true);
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
    out->archiveHits = g_shaderArchiveHits;
    out->archiveMisses = g_shaderArchiveMisses;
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
}
