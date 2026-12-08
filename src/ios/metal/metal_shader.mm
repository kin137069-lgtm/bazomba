// metal_shader.mm — DXBC -> MSL translator entry point for the native Metal
// backend (Phase 1 skeleton: the entry stub only).
//
// IDirect3DVertexShader9 / IDirect3DPixelShader9 declare no methods, so
// there is nothing to define for them here; creation lives in
// metal_device.mm (CreateVertexShader / CreatePixelShader), which fills a
// MetalShader with the borrowed DXBC bytecode.
//
// Next (impl-shaders agent): retarget the in-tree translator
// (src/nx/nx_d3d9_shader.cpp — COPY it into src/ios/metal/, do not break
// the null/GL backend that also uses it) to emit MSL instead of GLSL, fill
// MetalShader::mslSource + reflection (constMask / samplerMask / samplerDim
// / maxConst / usesRelativeAddressing / unknownOps), compile on-device via
// MTLDevice newLibraryWithSource: with a persistent cache under
// Metal_CacheDir(), and make Metal_CompileShader below return true on
// success. Census (Phase 0) says the opcode set is small (25 VS / 34 PS
// distinct opcodes, 0 unknown, 0 malformed across ~7,700 shaders) — volume,
// not complexity, is the challenge; translate once, cache forever.

#include <windows.h>

#include "metal_internal.h"

// Translate + compile one shader. Phase 1 stub: always "not compiled yet".
// The draws agent must not call this expecting a pipeline until the
// translator lands; CreateVertexShader/CreatePixelShader leave compiled
// false and the draw path must skip uncompiled shaders.
bool Metal_CompileShader(MetalShader *sh)
{
    (void)sh;
    return false;
}
