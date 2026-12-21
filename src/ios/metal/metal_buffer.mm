// metal_buffer.mm — vertex / index buffers for the native Metal backend
// (Phase 1 resources: real ring buffers).
//
// Dynamic buffers (D3DUSAGE_DYNAMIC): a 3-slot ring of Shared-storage
// MTLBuffers, created at first Lock (length = buffer length).
//   Lock(DISCARD)    -> advance to the next ring slot, appendOffset = 0,
//                       return the slot pointer (+ offset).
//   Lock(NOOVERWRITE)-> return the current slot pointer at the offset the
//                       caller passed (the engine's append cursor);
//                       appendOffset tracks offset+size. If the range
//                       would overflow the slot, treat as DISCARD to the
//                       next slot and log (the caller's cursor restarts).
//   Lock(flags 0)    -> return the current slot pointer at offset.
// Static buffers: one Shared MTLBuffer created at first Lock, written
// once (the engine's lock-once-at-creation pattern); later Lock(0)
// returns the same pointer.
// Unlock is a no-op for Shared storage (CPU writes are visible to the
// GPU) except for the appendOffset bookkeeping.
// No malloc is involved anywhere on this path: lockPtr aliases ring /
// static buffer storage, so there is nothing to free on Unlock or in a
// destructor (MetalBuffer has no destructor for exactly this reason).
//
// RING HAZARD (for the draws agent, unverified): Metal does not
// hazard-track CPU writes to an MTLBuffer against GPU reads already
// encoded in an uncommitted command buffer. A slot is reused only after
// two other DISCARDs, and Present caps in-flight frames at 1, so reuse
// while the GPU is still reading the slot is unlikely — but if a frame
// DISCARDs the same dynamic buffer 3+ times, an earlier draw in the
// same uncommitted command buffer could read overwritten data. If that
// ever shows up as flickering geometry, the fix is a completed-handler
// release (orphan a fresh MTLBuffer per DISCARD, release the old one
// when its command buffer completes) or a larger ring — not a change
// to this file's Lock/Unlock discipline.
//
// Geomem accounting: IOS_GeomTrackVB/IB are called ENGINE-side in
// src/gfx_d3d/r_buffers.cpp (static VB/IB creation paths), NOT from
// CreateVertexBuffer/CreateIndexBuffer — verified 2026-12-08, so the
// skeleton's Create* methods are not missing any call. The geomem diag
// line therefore covers static geometry only, exactly as in the DXVK
// build; dynamic buffers are untracked on both backends.

#include <windows.h>
#include <ios/ios_log10.h> // LOG11

#include <algorithm>
#include <cstdlib>

#include "metal_internal.h"

namespace kisak_d3d9 {
namespace {

// Device for buffer creation: the draws agent fills buf->device at
// CreateVertexBuffer/CreateIndexBuffer time; fall back to the system
// default device (same physical GPU on iOS) if still nil.
id<MTLDevice> Metal_BufferDevice(MetalBuffer *buf)
{
    if (buf->device)
        return buf->device;
    static bool logged = false;
    if (!logged) {
        logged = true;
        Metal_Log("MetalBuffer: device field unset at Lock, using MTLCreateSystemDefaultDevice() fallback");
    }
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    if (device)
        buf->device = device;
    return device;
}

bool Metal_BufferEnsureSlot(MetalBuffer *buf, unsigned slot)
{
    if (buf->ring[slot])
        return true;
    id<MTLDevice> device = Metal_BufferDevice(buf);
    if (!device)
        return false;
    id<MTLBuffer> mtl = [device newBufferWithLength:buf->length
                                             options:MTLResourceStorageModeShared];
    if (!mtl) {
        Metal_Log("MetalBuffer: newBufferWithLength(%u) failed", buf->length);
        return false;
    }
    // Label by kind (format is D3DFMT_INDEX16 for IB, VERTEXDATA for VB).
    mtl.label = (buf->format == D3DFMT_INDEX16) ? @"MetalIB" : @"MetalVB";
    buf->ring[slot] = mtl;
    // P8: count the slot once (buf alias of it is never counted;
    // Metal_BufferEnsureSlot early-returns when the slot exists).
    buf->countedBufBytes += (uint64_t)mtl.allocatedSize;
    buf->countedBufSlots += 1;
    g_metalMemBufBytes.fetch_add((uint64_t)mtl.allocatedSize,
                                 std::memory_order_relaxed);
    g_metalMemBufCount.fetch_add(1, std::memory_order_relaxed);
    return true;
}

// Shared Lock implementation for VB and IB. flags is the D3D lock flags
// (D3DLOCK_DISCARD / D3DLOCK_NOOVERWRITE / 0). Returns D3D_OK and *data.
HRESULT Metal_BufferLock(MetalBuffer *buf, UINT offset, UINT size, void **data, DWORD flags)
{
    if (!buf || !data || offset >= buf->length)
        return D3DERR_INVALIDCALL;
    if (buf->locked)
        return D3DERR_INVALIDCALL; // already locked
    const unsigned lockSize = size ? size : (buf->length - offset);
    IOS_Log11BufLock(0, buf->dynamic ? 1 : 0, lockSize, flags); // LOG11d
    const bool discard = (flags & D3DLOCK_DISCARD) != 0;

    if (buf->dynamic) {
        unsigned slot = buf->ringIndex;
        unsigned effOffset = offset;
        if (discard) {
            // Orphan to the next ring slot; the append cursor restarts.
            if (offset + lockSize > buf->length)
                return D3DERR_INVALIDCALL; // cannot fit even in a fresh slot
            slot = (buf->ringIndex + 1) % MetalBuffer::kRingSlots;
            buf->ringIndex = slot;
            buf->appendOffset = 0;
        } else if (offset + lockSize > buf->length) {
            // NOOVERWRITE / flags-0 append would overflow this slot:
            // treat as DISCARD to the next slot and restart at offset 0
            // (best effort — the D3D contract forbids this range, and
            // the engine treats a lock failure as fatal, so orphaning
            // with a loud log beats returning an error). Only possible
            // when the range fits in a fresh slot at all.
            if (lockSize > buf->length)
                return D3DERR_INVALIDCALL;
            Metal_Log("MetalBuffer: lock range %u+%u overflows slot len %u, DISCARD to next slot (offset reset to 0)",
                      offset, lockSize, buf->length);
            slot = (buf->ringIndex + 1) % MetalBuffer::kRingSlots;
            buf->ringIndex = slot;
            buf->appendOffset = 0;
            effOffset = 0;
        }
        if (!Metal_BufferEnsureSlot(buf, slot))
            return E_OUTOFMEMORY;
        buf->buf = buf->ring[slot];
        buf->lockPtr = (uint8_t *)[buf->buf contents] + effOffset;
        buf->lockOffset = effOffset;
        buf->lockSize = lockSize;
        buf->locked = true;
        *data = buf->lockPtr;
        return D3D_OK;
    }

    // Static buffer: single shared buffer, written once at creation.
    if (offset + lockSize > buf->length)
        return D3DERR_INVALIDCALL;
    if (!buf->buf) {
        id<MTLDevice> device = Metal_BufferDevice(buf);
        if (!device)
            return E_OUTOFMEMORY;
        id<MTLBuffer> mtl = [device newBufferWithLength:buf->length
                                                 options:MTLResourceStorageModeShared];
        if (!mtl) {
            Metal_Log("MetalBuffer: newBufferWithLength(%u) failed (static)", buf->length);
            return E_OUTOFMEMORY;
        }
        mtl.label = (buf->format == D3DFMT_INDEX16) ? @"MetalIB" : @"MetalVB";
        buf->buf = mtl;
        buf->ring[0] = mtl;
        // P8: static buffer counted once (buf and ring[0] alias).
        buf->countedBufBytes += (uint64_t)mtl.allocatedSize;
        buf->countedBufSlots += 1;
        g_metalMemBufBytes.fetch_add((uint64_t)mtl.allocatedSize,
                                     std::memory_order_relaxed);
        g_metalMemBufCount.fetch_add(1, std::memory_order_relaxed);
    }
    buf->lockPtr = (uint8_t *)[buf->buf contents] + offset;
    buf->lockOffset = offset;
    buf->lockSize = lockSize;
    buf->locked = true;
    *data = buf->lockPtr;
    return D3D_OK;
}

HRESULT Metal_BufferUnlock(MetalBuffer *buf)
{
    IOS_Log11BufLock(1, 0, 0, 0); // LOG11d
    if (!buf || !buf->locked)
        return D3DERR_INVALIDCALL;
    // Shared storage: CPU writes are already visible to the GPU; only
    // the append cursor moves. DISCARD/NOOVERWRITE appends advance it
    // past the range just written.
    if (buf->dynamic)
        buf->appendOffset = std::max(buf->appendOffset, buf->lockOffset + buf->lockSize);
    buf->lockPtr = nullptr;
    buf->lockOffset = 0;
    buf->lockSize = 0;
    buf->locked = false;
    return D3D_OK;
}

} // namespace

// ---------------------------------------------------------------------------
// IDirect3DVertexBuffer9
// ---------------------------------------------------------------------------
HRESULT IDirect3DVertexBuffer9::Lock(UINT offset, UINT size, void **data, DWORD flags)
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    return Metal_BufferLock(buf, offset, size, data, flags);
}

HRESULT IDirect3DVertexBuffer9::Unlock()
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    return Metal_BufferUnlock(buf);
}

HRESULT IDirect3DVertexBuffer9::GetDesc(D3DVERTEXBUFFER_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    desc->Format = D3DFMT_VERTEXDATA;
    desc->Type = D3DRTYPE_VERTEXBUFFER;
    desc->Usage = buf->usage;
    desc->Pool = D3DPOOL_DEFAULT;
    desc->Size = buf->length;
    desc->FVF = 0;
    return D3D_OK;
}

// ---------------------------------------------------------------------------
// IDirect3DIndexBuffer9
// ---------------------------------------------------------------------------
HRESULT IDirect3DIndexBuffer9::Lock(UINT offset, UINT size, void **data, DWORD flags)
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    return Metal_BufferLock(buf, offset, size, data, flags);
}

HRESULT IDirect3DIndexBuffer9::Unlock()
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    return Metal_BufferUnlock(buf);
}

HRESULT IDirect3DIndexBuffer9::GetDesc(D3DINDEXBUFFER_DESC *desc)
{
    if (!desc)
        return D3DERR_INVALIDCALL;
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf)
        return D3DERR_INVALIDCALL;
    desc->Format = buf->format;
    desc->Type = D3DRTYPE_INDEXBUFFER;
    desc->Usage = buf->usage;
    desc->Pool = D3DPOOL_DEFAULT;
    desc->Size = buf->length;
    return D3D_OK;
}

} // namespace kisak_d3d9

// PROBES1 P8 (metalsum): counter subtraction only — lockPtr aliases
// ring storage and the MTLBuffers are ARC-released with the struct,
// exactly as before. Subtracts the counted fields, so the static
// buf==ring[0] alias and dynamic buf aliases cannot double-subtract.
MetalBuffer::~MetalBuffer()
{
    if (countedBufSlots) {
        g_metalMemBufBytes.fetch_sub(countedBufBytes, std::memory_order_relaxed);
        g_metalMemBufCount.fetch_sub(countedBufSlots, std::memory_order_relaxed);
        countedBufBytes = 0;
        countedBufSlots = 0;
    }
}
