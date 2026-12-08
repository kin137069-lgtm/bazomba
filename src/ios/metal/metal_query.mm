// metal_query.mm — IDirect3DQuery9 for the native Metal backend.
//
// Metal has no occlusion queries and no EVENT fences (DESIGN.md §4).
//   - EVENT fences: the render thread already runs the GPU work, so a
//     fence completes immediately — Issue marks the query signalled and
//     GetData returns S_OK at once.
//   - OCCLUSION: the always-visible fallback. GetData returns S_OK with
//     a NONZERO pixel count (1), so the sun/corona visibility path
//     treats the occluder as visible and draws it (visually safe, costs
//     some overdraw). The Phase 1 stub returned S_FALSE/0, which CULLED
//     the sun — that was wrong. Counter sampling (MTLCounterSampleBuffer,
//     A13 supports it) is the future optimisation if the overdraw ever
//     matters; measure before optimising.

#include <windows.h>

#include <cstdint>

#include "metal_internal.h"

namespace kisak_d3d9 {

// ---------------------------------------------------------------------------
// IDirect3DQuery9
// ---------------------------------------------------------------------------
HRESULT IDirect3DQuery9::Issue(DWORD issueFlags)
{
    MetalQuery *q = Metal_Unwrap<MetalQuery>(this);
    if (!q)
        return D3DERR_INVALIDCALL;
    (void)issueFlags; // BEGIN/END flags: the result is ready either way.
    q->issued = true;
    if (q->type == D3DQUERYTYPE_EVENT) {
        q->signalled = true;
    } else if (q->type == D3DQUERYTYPE_OCCLUSION) {
        // Always-visible fallback: 1 pixel, ready immediately.
        q->result = 1;
    }
    return D3D_OK;
}

HRESULT IDirect3DQuery9::GetData(void *data, DWORD size, DWORD getDataFlags)
{
    (void)getDataFlags;
    MetalQuery *q = Metal_Unwrap<MetalQuery>(this);
    if (!q)
        return D3DERR_INVALIDCALL;
    if (q->type == D3DQUERYTYPE_EVENT) {
        // Fence already complete (see Issue).
        if (data && size >= sizeof(UINT64))
            *static_cast<UINT64 *>(data) = 0;
        return S_OK;
    }
    if (q->type == D3DQUERYTYPE_OCCLUSION) {
        // Always-visible fallback (DESIGN.md §4): nonzero, ready now.
        // The engine reads a DWORD pixel count.
        if (data && size >= sizeof(DWORD))
            *static_cast<DWORD *>(data) = 1;
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("occlusion GetData: always-visible fallback (S_OK, 1 pixel)");
        }
        return S_OK;
    }
    // TIMESTAMP / VCACHE / others: 0, immediately available.
    if (data && size >= sizeof(UINT64))
        *static_cast<UINT64 *>(data) = 0;
    return S_OK;
}

DWORD IDirect3DQuery9::GetDataSize()
{
    return sizeof(UINT64);
}

} // namespace kisak_d3d9
