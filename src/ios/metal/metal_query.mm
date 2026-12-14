// metal_query.mm — IDirect3DQuery9 for the native Metal backend.
//
//   - EVENT fences: the render thread already runs the GPU work, so a
//     fence completes immediately — Issue marks the query signalled and
//     GetData returns S_OK at once.
//   - OCCLUSION (OCCQ): real queries via the render pass
//     visibilityResultBuffer in counting mode. BEGIN ring-allocates a
//     uint64 slot in the shared result buffer and pushes the query on
//     the device state's open-query stack; Metal_SetupDrawState sets
//     counting mode (innermost slot) or Disabled on every draw; END
//     records the command buffer holding the counted draws; GetData
//     polls that buffer's status and reads the slot once Completed.
//     Slot ring: 8192 slots, <=83 issues/frame => ~98-frame reuse vs
//     3 command buffers in flight (frameSemaphore=3), so CPU zeroing at
//     BEGIN never races a still-counting GPU buffer. No completion
//     handlers (a raw MetalQuery* capture would UAF on Release).
//   - Kill switch METAL_OCCLUSION_QUERIES=0 (metal_internal.h) or buffer
//     creation failure: the old always-visible stub (S_OK, 1 pixel) and
//     rb_sky's rect fallback return, exactly as before OCCQ.

#include <windows.h>

#include <cstdint>

#include "metal_internal.h"
void Metal_ConsumeFrameSlotForCommit(MetalDeviceState *state, id<MTLCommandBuffer> cb); // PHASE190
void Metal_InvalidateVisibilityCache(void); // PHASE190

// OCCQ kill switch, ready-aware (global scope, before the namespace):
// 1 only when compiled in AND the visibility buffer exists, so buffer
// failure also restores rb_sky's rect fallback instead of leaving the
// sun on the always-visible stub. Pre-CreateQuery calls return 0 (safe
// transient — r_init allocates the sun queries first).
extern "C" int Metal_OcclusionQueriesEnabled(void)
{
#if METAL_OCCLUSION_QUERIES
    MetalDeviceState *state = Metal_GetCurrentDeviceState();
    return (state && state->visBuffer) ? 1 : 0;
#else
    return 0;
#endif
}

namespace kisak_d3d9 {

namespace {

// Remove q from the open-query stack if present (compacting). Returns
// true when an entry was removed. Never pops another query's entry.
bool Metal_RemoveOpenQuery(MetalDeviceState *state, MetalQuery *q)
{
    for (unsigned i = 0; i < state->openQueryDepth; ++i) {
        if (state->openQuery[i] != q)
            continue;
        for (unsigned j = i + 1; j < state->openQueryDepth; ++j) {
            state->openQuery[j - 1] = state->openQuery[j];
            state->openQuerySlot[j - 1] = state->openQuerySlot[j];
        }
        --state->openQueryDepth;
        state->openQuery[state->openQueryDepth] = nullptr;
        state->openQuerySlot[state->openQueryDepth] = 0;
        // BOUNDFIX: balance the BEGIN AddRef. Release AFTER unlinking so
        // a destroy (engine already released its ref) cannot leave the
        // stack pointing at freed memory. q/facade are read before the
        // Release; nothing touches q after it.
        IDirect3DQuery9 *facade = q->facade;
        if (facade)
            facade->Release();
        return true;
    }
    return false;
}

void Metal_WriteOcclusionResult(void *data, DWORD size, uint64_t value)
{
    if (data && size >= sizeof(DWORD))
        *static_cast<DWORD *>(data) = (DWORD)value;
}

} // namespace

// ---------------------------------------------------------------------------
// IDirect3DQuery9
// ---------------------------------------------------------------------------
HRESULT IDirect3DQuery9::Issue(DWORD issueFlags)
{
    MetalQuery *q = Metal_Unwrap<MetalQuery>(this);
    if (!q)
        return D3DERR_INVALIDCALL;
    q->issued = true;
    if (q->type == D3DQUERYTYPE_EVENT) {
        q->signalled = true;
        return D3D_OK;
    }
    if (q->type != D3DQUERYTYPE_OCCLUSION)
        return D3D_OK;
    // OCCQ. flags 0 or BEGIN|END together: no-op (still D3D_OK — the
    // calibration path treats a negative Issue as fatal).
    const bool begin = (issueFlags & D3DISSUE_BEGIN) != 0;
    const bool end = (issueFlags & D3DISSUE_END) != 0;
    if (begin == end)
        return D3D_OK;
    MetalDeviceState *state = q->state;
    if (begin) {
        q->resultReady = false;
        q->queryCmdBuf = nil;
        q->getDataFirstPollMs = 0;
        q->slot = 0xFFFFFFFFu;
        if (!state || !state->visBuffer) {
            // Stub for this issue: result=1, resultReady stays false so
            // GetData's always-visible tripwire log fires.
            q->result = 1;
            return D3D_OK;
        }
        // Double-BEGIN: drop the leaked same-q entry before pushing.
        Metal_RemoveOpenQuery(state, q);
        if (state->openQueryDepth >= 4) {
            static bool logged = false;
            if (!logged) {
                logged = true;
                Metal_Log("occlusion: BEGIN stack overflow — query stubbed visible");
            }
            // Overflow stub: resultReady=true so END/GetData neither pop
            // another entry nor fire the fallback tripwire.
            q->result = 1;
            q->resultReady = true;
            return D3D_OK;
        }
        const uint32_t slot = state->visSlotNext;
        state->visSlotNext = (state->visSlotNext + 1) & (MetalDeviceState::kVisSlots - 1);
        // Zero on the CPU at BEGIN: correct whether hardware counting
        // increments or overwrites (single-draw consumers either way).
        // Shared-storage contents writes are the backend's working
        // CPU->GPU pattern (const ring, VB/IB locks).
        ((uint64_t *)state->visBuffer.contents)[slot] = 0;
        q->slot = slot;
        // BOUNDFIX: the stack holds a ref, so releasing an open query
        // cannot free it under the stack (address-reuse END removal).
        if (q->facade)
            q->facade->AddRef();
        state->openQuery[state->openQueryDepth] = q;
        state->openQuerySlot[state->openQueryDepth] = slot;
        ++state->openQueryDepth;
        // Do NOT touch the encoder here (may be nil / about to end);
        // Metal_SetupDrawState sets the mode per draw.
        return D3D_OK;
    }
    // END.
    if (!state || !state->visBuffer) {
        if (!q->resultReady)
            q->result = 1; // stub; GetData tripwire fires
        return D3D_OK;
    }
    if (Metal_RemoveOpenQuery(state, q)) {
        if (state->encoder && state->visBufferInPass) {
            [state->encoder setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            Metal_InvalidateVisibilityCache(); // PHASE190
        }
        q->queryCmdBuf = state->cmdBuf;
        if (!q->queryCmdBuf) {
            // No pass/draw happened: occluded-safe.
            q->result = 0;
            q->resultReady = true;
        }
        return D3D_OK;
    }
    if (q->resultReady)
        return D3D_OK; // overflow stub END: never pop/log
    if (q->slot != 0xFFFFFFFFu || q->queryCmdBuf)
        return D3D_OK; // double-END of a real query: keep the real result
    static bool logged = false;
    if (!logged) {
        logged = true;
        Metal_Log("occlusion: END without matching BEGIN");
    }
    q->result = 0;
    q->resultReady = true;
    return D3D_OK;
}

HRESULT IDirect3DQuery9::GetData(void *data, DWORD size, DWORD getDataFlags)
{
    MetalQuery *q = Metal_Unwrap<MetalQuery>(this);
    if (!q)
        return D3DERR_INVALIDCALL;
    if (q->type == D3DQUERYTYPE_EVENT) {
        // Fence already complete (see Issue).
        if (data && size >= sizeof(UINT64))
            *static_cast<UINT64 *>(data) = 0;
        return S_OK;
    }
    if (q->type != D3DQUERYTYPE_OCCLUSION) {
        // TIMESTAMP / VCACHE / others: 0, immediately available.
        if (data && size >= sizeof(UINT64))
            *static_cast<UINT64 *>(data) = 0;
        return S_OK;
    }
    // OCCQ order: latched result -> stub -> Completed -> Error ->
    // FLUSH commit -> 500 ms spin cap -> S_FALSE. Never
    // waitUntilCompleted (the engine spins; the GPU progresses alone).
    if (q->resultReady) {
        Metal_WriteOcclusionResult(data, size, q->result);
        return S_OK;
    }
    MetalDeviceState *state = q->state;
    if (!state || !state->visBuffer) {
        // Always-visible fallback (kill switch off / buffer failed):
        // nonzero, ready now. Tripwire — must be absent on OCCQ builds.
        Metal_WriteOcclusionResult(data, size, 1);
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("occlusion GetData: always-visible fallback (S_OK, 1 pixel)");
        }
        return S_OK;
    }
    id<MTLCommandBuffer> cb = q->queryCmdBuf;
    if (cb && cb.status == MTLCommandBufferStatusCompleted) {
        q->result = (q->slot != 0xFFFFFFFFu)
                        ? ((uint64_t *)state->visBuffer.contents)[q->slot]
                        : 0;
        q->resultReady = true;
        Metal_WriteOcclusionResult(data, size, q->result);
        return S_OK;
    }
    if (cb && cb.status == MTLCommandBufferStatusError) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("occlusion: command buffer error, query failed");
        }
        return E_FAIL; // unlatched; engine error paths take over
    }
    if ((getDataFlags & D3DGETDATA_FLUSH) && cb && state->cmdBuf == cb) {
        // Calibration / pixel-cost: this buffer is never otherwise
        // committed. Every cmdBuf=nil site is commit-preceded, so a
        // recorded queryCmdBuf is current-or-committed — no orphan.
        // PHASE190: this commit takes ownership of the waited slot's
        // signal; Present must not signal the same wait a second time.
        Metal_EndRenderPass(state);
        Metal_ConsumeFrameSlotForCommit(state, cb);
        [cb commit];
        state->cmdBuf = nil;
    }
    const double nowMs = CFAbsoluteTimeGetCurrent() * 1000.0;
    if (q->getDataFirstPollMs == 0)
        q->getDataFirstPollMs = nowMs;
    if (nowMs - q->getDataFirstPollMs > 500.0) {
        static bool logged = false;
        if (!logged) {
            logged = true;
            Metal_Log("occlusion: GetData spin cap hit (backgrounded?)");
        }
        return E_FAIL;
    }
    return S_FALSE;
}

DWORD IDirect3DQuery9::GetDataSize()
{
    return sizeof(UINT64);
}

} // namespace kisak_d3d9
