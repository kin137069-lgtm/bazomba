// metal_query.mm — IDirect3DQuery9 for the native Metal backend (Phase 1
// skeleton: EVENT fences complete immediately, OCCLUSION always reports
// 0 pixels / not-ready).
//
// Real path (DESIGN.md §4, impl-draws-present agent): Metal has no occlusion
// queries and no EVENT fences. EVENT fences -> MTLCommandBuffer completion
// handlers / addCompletedHandler: (cheap, correct). Occlusion -> counter
// sampling (MTLCounterSampleBuffer, A13 supports it) if feasible, else the
// always-visible fallback (sun/corona always drawn — visually safe, costs
// some overdraw). Record the choice in code comments; measure before
// optimising.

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
    // Phase 1 stub: EVENT fences complete immediately; OCCLUSION issues
    // and reports 0 pixels (see GetData). The flags (BEGIN/END) are
    // recorded only as issued/signalled — no GPU work is fenced yet.
    (void)issueFlags;
    q->issued = true;
    if (q->type == D3DQUERYTYPE_EVENT)
        q->signalled = true;
    else if (q->type == D3DQUERYTYPE_OCCLUSION)
        q->result = 0;
    return D3D_OK;
}

HRESULT IDirect3DQuery9::GetData(void *data, DWORD size, DWORD getDataFlags)
{
    (void)getDataFlags;
    MetalQuery *q = Metal_Unwrap<MetalQuery>(this);
    if (!q)
        return D3DERR_INVALIDCALL;
    if (q->type == D3DQUERYTYPE_EVENT) {
        // Phase 1 stub: signalled immediately.
        if (data && size >= sizeof(UINT64))
            *static_cast<UINT64 *>(data) = 0;
        return S_OK;
    }
    if (q->type == D3DQUERYTYPE_OCCLUSION) {
        // Phase 1 stub: 0 pixels, not-ready (S_FALSE). The sun/corona
        // visibility path treats this as "not visible yet" and re-polls;
        // the always-visible fallback (or counter sampling) replaces this.
        if (data && size >= sizeof(DWORD))
            *static_cast<DWORD *>(data) = 0;
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("occlusion GetData: Phase 1 stub (S_FALSE, 0 pixels)");
        }
        return S_FALSE;
    }
    // TIMESTAMP / VCACHE / others: 0, immediately available.
    if (data && size >= sizeof(UINT64))
        *static_cast<UINT64 *>(data) = 0;
    return S_OK;
}

DWORD IDirect3DQuery9::GetDataSize()
{
    return sizeof(UINT64); // Phase 1 stub (matches the task contract).
}

} // namespace kisak_d3d9
