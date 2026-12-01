// ios_alloc.cpp -- the Vulkan device's allocation callbacks for iOS.
// Same design as src/nx/dxvk/horizon_alloc.cpp: a small-object allocator
// for what the Vulkan driver allocates per device object (DXVK allocates a
// descriptor set for most draws). Blocks up to kMaxSmall bytes with at most
// 16-byte alignment come from size classes 16 bytes apart, carved from
// 64 KB chunks and kept on a free list per class behind a std::mutex.
// Everything else goes to posix_memalign. A 16-byte header before each
// block says which: the class (1..kClasses), or 0 with the block's size and
// the pointer posix_memalign returned. Chunks are never given back.
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vulkan/vulkan_core.h>

namespace {

constexpr size_t kHeader = 16;
constexpr size_t kGranule = 16;
constexpr size_t kMaxSmall = 2048;
constexpr int kClasses = int(kMaxSmall / kGranule);
constexpr size_t kChunk = 64 * 1024;

struct Header {
    uint32_t cls;   // 1..kClasses: a small block; 0: posix_memalign block
    uint32_t size;  // the requested size of a posix_memalign block
    void *raw;      // what posix_memalign returned
};
static_assert(sizeof(Header) == kHeader, "header size");

struct FreeNode { FreeNode *next; };

struct SizeClass {
    std::mutex lock;
    FreeNode *free;
    char *bump, *end;
};

SizeClass s_classes[kClasses];
uint64_t s_chunk_bytes;

void *memalign_(size_t align, size_t size)
{
    void *p = nullptr;
    return posix_memalign(&p, align, size) == 0 ? p : nullptr;
}

void *large_alloc(size_t size, size_t align)
{
    if (align < kHeader) align = kHeader;
    char *raw = static_cast<char *>(memalign_(align, size + align));
    if (!raw) return nullptr;
    char *user = raw + align;
    Header *h = reinterpret_cast<Header *>(user - kHeader);
    h->cls = 0;
    h->size = uint32_t(size);
    h->raw = raw;
    return user;
}

void *alloc(void *, size_t size, size_t align, VkSystemAllocationScope)
{
    if (align > kGranule || size > kMaxSmall)
        return large_alloc(size, align);
    const int cls = size ? int((size + kGranule - 1) / kGranule) : 1;
    SizeClass &c = s_classes[cls - 1];
    const size_t block = kHeader + size_t(cls) * kGranule;
    char *p;
    c.lock.lock();
    if (c.free) {
        p = reinterpret_cast<char *>(c.free);
        c.free = c.free->next;
    } else {
        if (!c.bump || size_t(c.end - c.bump) < block) {
            char *chunk = static_cast<char *>(memalign_(kGranule, kChunk));
            if (!chunk) { c.lock.unlock(); return nullptr; }
            __atomic_fetch_add(&s_chunk_bytes, kChunk, __ATOMIC_RELAXED);
            c.bump = chunk;
            c.end = chunk + kChunk;
        }
        p = c.bump;
        c.bump += block;
    }
    c.lock.unlock();
    reinterpret_cast<Header *>(p)->cls = uint32_t(cls);
    return p + kHeader;
}

void release(void *, void *memory)
{
    if (!memory) return;
    char *user = static_cast<char *>(memory);
    Header *h = reinterpret_cast<Header *>(user - kHeader);
    if (h->cls == 0) {
        free(h->raw);
        return;
    }
    SizeClass &c = s_classes[h->cls - 1];
    FreeNode *n = reinterpret_cast<FreeNode *>(user - kHeader);
    c.lock.lock();
    n->next = c.free;
    c.free = n;
    c.lock.unlock();
}

void *realloc_(void *user, void *memory, size_t size, size_t align, VkSystemAllocationScope scope)
{
    if (!memory) return alloc(user, size, align, scope);
    if (!size) { release(user, memory); return nullptr; }
    const Header *h = reinterpret_cast<const Header *>(static_cast<char *>(memory) - kHeader);
    if (h->cls && align <= kGranule && size > (h->cls - 1) * kGranule
        && size <= h->cls * kGranule)
        return memory;
    const size_t old = h->cls ? size_t(h->cls) * kGranule : h->size;
    void *p = alloc(user, size, align, scope);
    if (p) {
        memcpy(p, memory, old < size ? old : size);
        release(user, memory);
    }
    return p;
}

const VkAllocationCallbacks s_callbacks = { nullptr, alloc, realloc_, release, nullptr, nullptr };

}  // namespace

extern "C" const VkAllocationCallbacks *NX_DxvkDeviceAllocator(void) { return &s_callbacks; }

extern "C" uint64_t NX_DxvkDeviceAllocatorBytes(void) { return __atomic_load_n(&s_chunk_bytes, __ATOMIC_RELAXED); }
