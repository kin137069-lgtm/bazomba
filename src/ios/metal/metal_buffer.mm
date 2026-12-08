// metal_buffer.mm — vertex / index buffers for the native Metal backend
// (Phase 1 skeleton: Lock returns a malloc'd CPU buffer, Unlock frees it.
// The real ring allocation — DISCARD orphans to the next ring slot,
// NOOVERWRITE appends — lands here next, in the MetalBuffer ring fields).

#include <windows.h>

#include <cstdlib>

#include "metal_internal.h"

namespace kisak_d3d9 {

// ---------------------------------------------------------------------------
// IDirect3DVertexBuffer9
// ---------------------------------------------------------------------------
HRESULT IDirect3DVertexBuffer9::Lock(UINT offset, UINT size, void **data, DWORD flags)
{
    (void)flags;
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf || !data || offset >= buf->length)
        return D3DERR_INVALIDCALL;
    if (buf->locked)
        return D3DERR_INVALIDCALL; // already locked
    // Phase 1 stub: malloc a CPU buffer for the locked range. The real
    // ring (DISCARD -> next slot, NOOVERWRITE -> append) comes later.
    const unsigned lockSize = size ? size : (buf->length - offset);
    void *bits = std::malloc(lockSize ? lockSize : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    buf->lockPtr = bits;
    buf->lockOffset = offset;
    buf->lockSize = lockSize;
    buf->locked = true;
    *data = bits;
    return D3D_OK;
}

HRESULT IDirect3DVertexBuffer9::Unlock()
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf || !buf->locked)
        return D3DERR_INVALIDCALL;
    // Phase 1 stub: drop the CPU buffer. The resources agent uploads the
    // bytes into the MTLBuffer ring here.
    std::free(buf->lockPtr);
    buf->lockPtr = nullptr;
    buf->lockOffset = 0;
    buf->lockSize = 0;
    buf->locked = false;
    return D3D_OK;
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
    (void)flags;
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf || !data || offset >= buf->length)
        return D3DERR_INVALIDCALL;
    if (buf->locked)
        return D3DERR_INVALIDCALL; // already locked
    // Phase 1 stub: malloc a CPU buffer for the locked range (see VB Lock).
    const unsigned lockSize = size ? size : (buf->length - offset);
    void *bits = std::malloc(lockSize ? lockSize : 1);
    if (!bits)
        return E_OUTOFMEMORY;
    buf->lockPtr = bits;
    buf->lockOffset = offset;
    buf->lockSize = lockSize;
    buf->locked = true;
    *data = bits;
    return D3D_OK;
}

HRESULT IDirect3DIndexBuffer9::Unlock()
{
    MetalBuffer *buf = Metal_Unwrap<MetalBuffer>(this);
    if (!buf || !buf->locked)
        return D3DERR_INVALIDCALL;
    std::free(buf->lockPtr);
    buf->lockPtr = nullptr;
    buf->lockOffset = 0;
    buf->lockSize = 0;
    buf->locked = false;
    return D3D_OK;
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
