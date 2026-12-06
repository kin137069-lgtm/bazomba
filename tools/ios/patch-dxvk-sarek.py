"""Idempotent iOS (MoltenVK/Metal) changes for Sarek 1.14.1 (0c0e8f6f62c7cb37dbf5d38413517efa00c08fef).

Mirrors tools/nx/patch-dxvk-sarek.py (Switch/Horizon): the portable fixes
(wstring paths, pipeline-manager lifetime, async-compiler counters, cursor /
GetDC stubs, swapchain window handling) are identical; the platform pieces
differ: Metal WSI instead of Horizon WSI, MoltenVK's vkGetInstanceProcAddr
instead of NVK's loaderless entry point, std::recursive_mutex instead of the libnx
RMutex, and no Mesa/NVK driver hints.
"""
from pathlib import Path
import sys
source=Path(sys.argv[1])
assert "version : 'v1.14.1'" in (source/'meson.build').read_text()
assert (source/'include/vulkan/include/vulkan/vulkan.h').is_file(), 'Vulkan submodule missing; clone with --recurse-submodules'
assert (source/'include/spirv/include/spirv/unified1/spirv.h').is_file(), 'SPIRV-Headers submodule missing; clone with --recurse-submodules'
def replace(path,before,after):
    file=source/path
    content=file.read_text()
    if (after and after in content) or (not after and before not in content):
        return
    assert content.count(before)==1, f'Unexpected pinned source in {path}: {before[:80]}'
    file.write_text(content.replace(before,after))

# MoltenVK exports vkGetInstanceProcAddr directly; DXVK's loader uses it
# instead of dlopening a Vulkan loader library (there is none on iOS).
replace('src/vulkan/vulkan_loader.cpp', '''  : m_library(LoadLibraryA("vulkan-1"))
  , m_getInstanceProcAddr(reinterpret_cast<PFN_vkGetInstanceProcAddr>(
        GetProcAddress(m_library, "vkGetInstanceProcAddr"))) {''',
    '''  : m_library(nullptr), m_getInstanceProcAddr(vkGetInstanceProcAddr) {''')
replace('src/dxvk/platform/dxvk_win32_exts.cpp','"Win32 WSI"','"Metal WSI"')
replace('src/dxvk/platform/dxvk_win32_exts.cpp','    names.add(VK_KHR_WIN32_SURFACE_EXTENSION_NAME);',
    '    names.add(VK_EXT_METAL_SURFACE_EXTENSION_NAME);')
replace('src/dxvk/dxvk_instance.cpp', '''    m_extProviders.push_back(&VrInstance::s_instance);
    m_extProviders.push_back(&DxvkXrProvider::s_instance);''',
    '')
replace('src/d3d11/d3d11_include.h', '#ifndef _MSC_VER', '#if !defined(_MSC_VER) && !defined(NX_DXVK_SAREK)')
replace('src/d3d9/d3d9_adapter.cpp', '''    DISPLAY_DEVICEA device = { };
    device.cb = sizeof(device);

    if (!::EnumDisplayDevicesA(nullptr, m_displayIndex, &device, 0)) {
      Logger::err("D3D9Adapter::GetAdapterIdentifier: Failed to query display info");
      return D3DERR_INVALIDCALL;
    }''', '')
replace('src/d3d9/d3d9_adapter.cpp', 'device.DeviceName', '"iPhone"')
replace('src/d3d9/d3d9_adapter.cpp', 'const char* driver = GetDriverDLL(DxvkGpuVendor(vendorId));',
    'const char* driver = "MoltenVK (Metal)";')
# Paths are UTF-8 on iOS, like on Horizon.
for path in ('src/util/config/config.cpp', 'src/d3d9/d3d9_shader.cpp', 'src/d3d9/d3d9_fixed_function.cpp'):
    file = source/path
    text = file.read_text()
    if 'str::tows(' in text:
        file.write_text(text.replace('str::tows(', 'str::topath('))
replace('src/dxvk/dxvk_state_cache.h', 'std::wstring getCacheFileName()', 'std::string getCacheFileName()')
replace('src/dxvk/dxvk_state_cache.cpp', 'std::wstring DxvkStateCache::getCacheFileName()', 'std::string DxvkStateCache::getCacheFileName()')
replace('src/dxvk/dxvk_state_cache.cpp', 'return str::tows(path.c_str());', 'return str::topath(path.c_str());')
replace('src/dxvk/dxvk_pipemanager.h', 'void stopWorkerThreads() const;', 'void stopWorkerThreads();')
replace('src/dxvk/dxvk_pipemanager.cpp',
    '  DxvkPipelineManager::~DxvkPipelineManager() = default;',
    '''  DxvkPipelineManager::~DxvkPipelineManager() {
    stopWorkerThreads();
  }''')
replace('src/dxvk/dxvk_pipemanager.cpp',
    '  void DxvkPipelineManager::stopWorkerThreads() const {',
    '''  void DxvkPipelineManager::stopWorkerThreads() {
    m_async = nullptr;
    m_dyasync = nullptr;''')
replace('src/dxvk/dxvk_asynccompiler.h', '    ~DxvkAsyncCompiler();',
    '''    ~DxvkAsyncCompiler();

    bool isCompilingShaders() const {
      return m_pending.load(std::memory_order_relaxed) != 0;
    }''')
replace('src/dxvk/dxvk_asynccompiler.h', '    std::atomic<bool>           m_compilerStop{false};',
    '''    std::atomic<uint32_t>       m_pending{0};
    std::atomic<bool>           m_compilerStop{false};''')
replace('src/dxvk/dxvk_asynccompiler.cpp',
    '      m_compilerQueue.emplace(PipelineEntry{ pipeline, state, renderPass });',
    '''      m_compilerQueue.emplace(PipelineEntry{ pipeline, state, renderPass });
      m_pending.fetch_add(1, std::memory_order_relaxed);''')
replace('src/dxvk/dxvk_asynccompiler.cpp',
    '''            entry.pipeline->writePipelineStateToCache(entry.state, entry.renderPass->format());
        }
      }''',
    '''            entry.pipeline->writePipelineStateToCache(entry.state, entry.renderPass->format());
        }
        m_pending.fetch_sub(1, std::memory_order_relaxed);
      }''')
replace('src/dxvk/dxvk_pipemanager.cpp',
    '''    return m_stateCache != nullptr
        && m_stateCache->isCompilingShaders();''',
    '''    return (m_stateCache != nullptr && m_stateCache->isCompilingShaders())
        || (m_async != nullptr && m_async->isCompilingShaders());''')
# Sarek's dxvk_fence.cpp uses DxvkFenceCreateInfo::sharedHandle unguarded,
# but dxvk_fence.h / dxvk_memory.h only declare the HANDLE member under
# _WIN32, so the iOS build failed (run 46579191684, dxvk_fence.cpp:48/53:
# "no member named 'sharedHandle'"). Same treatment as the Switch script:
# declare the member on Apple too. The Win32 import branch never runs on
# iOS (callers leave sharedHandle == INVALID_HANDLE_VALUE), and the
# VkImportSemaphoreWin32HandleKHR entry point already exists in DXVK's
# device function table, so this is header-only.
for path in ('src/dxvk/dxvk_fence.h', 'src/dxvk/dxvk_memory.h'):
    replace(path, '#ifdef _WIN32', '#if defined(_WIN32) || defined(__APPLE__)')
# Apple takes the POSIX branch of these two headers; only the thread
# priority needs the same treatment as on Horizon (SCHED_IDLE is Linux-only).
replace('src/util/util_env.cpp', 'namespace dxvk::env {',
    'extern "C" void NX_DxvkSetThreadName(const char*);\n\nnamespace dxvk::env {')
replace('src/util/util_env.cpp', '    ::pthread_setname_np(pthread_self(), posixName.data());',
    '    NX_DxvkSetThreadName(name.c_str());')
# getExePath has no __APPLE__ branch upstream (only _WIN32 and __linux__);
# without one the function has no return on iOS. Mirror the Horizon
# approach: the bridge sets IOS_DXVK_EXE_PATH to the bundle executable
# path in NX_DxvkConfigure before any DXVK use.
linux_exe_path = '#elif defined(__linux__)\n    std::array<char, PATH_MAX> exePath'
apple_exe_path = '#elif defined(__APPLE__)\n    return getEnvVar("IOS_DXVK_EXE_PATH");\n'
replace('src/util/util_env.cpp', linux_exe_path, apple_exe_path + linux_exe_path)
# The device's allocation callbacks (src/ios/dxvk/ios_alloc.cpp): same
# shape as Horizon, backed by a std::mutex instead of the libnx mutex.
file=source/'src/dxvk/dxvk_adapter.cpp'
text=file.read_text()
if 'NX_DxvkDeviceAllocator' not in text:
    assert text.count('vkCreateDevice(m_handle, &info, nullptr, &device)')==2
    file.write_text(text.replace('vkCreateDevice(m_handle, &info, nullptr, &device)',
        'vkCreateDevice(m_handle, &info, NX_DxvkDeviceAllocator(), &device)'))
replace('src/vulkan/vulkan_loader.cpp', 'this->vkDestroyDevice(m_device, nullptr);',
    'this->vkDestroyDevice(m_device, NX_DxvkDeviceAllocator());')
replace('src/util/thread.h','      ::pthread_setschedparam(this->native_handle(), policy, &param);',
    '      (void)policy; (void)param;')
replace('src/util/thread.h','case ThreadPriority::Lowest: policy = SCHED_IDLE;',
    'case ThreadPriority::Lowest: policy = SCHED_OTHER;')
file=source/'src/d3d9/d3d9_swapchain.cpp'
text=file.read_text()
if 'struct D3D9WindowData {' in text:
    start=text.index('  struct D3D9WindowData {')
    end=text.index('  static uint16_t MapGammaControlPoint',start)
    original=text[start:end]
    replace(str(file.relative_to(source)),original,'''  static void SetActivateProcessed(HWND,bool) {}
  static void ResetWindowProc(HWND) {}
  static void HookWindowProc(HWND,D3D9SwapChainEx*) {}
  class D3D9WindowMessageFilter { public: explicit D3D9WindowMessageFilter(HWND,bool=true) {} };

''')
replace('src/d3d9/d3d9_device.cpp', '''    const bool hwCursor = (inputWidth  == HardwareCursorWidth &&
                           inputHeight == HardwareCursorHeight)
                          || params.Windowed;''', '    const bool hwCursor = false;')
replace('src/d3d9/d3d9_cursor.cpp',
    '  void D3D9Cursor::ResetHardwareCursor() {\n    ::DestroyCursor(m_hCursor);\n    m_hCursor = nullptr;',
    '  void D3D9Cursor::ResetHardwareCursor() {\n    m_hCursor = nullptr;')
replace('src/d3d9/d3d9_cursor.h','        ::DestroyCursor(m_hCursor);','        ResetHardwareCursor();')
# Reject GetDC before it locks the texture.
file=source/'src/d3d9/d3d9_surface.cpp'
text=file.read_text()
if '    *phDC = nullptr;' not in text:
    start=text.index('  HRESULT STDMETHODCALLTYPE D3D9Surface::GetDC(HDC *phDC) {')
    end=text.index('  HRESULT STDMETHODCALLTYPE D3D9Surface::ReleaseDC',start)
    replace(str(file.relative_to(source)),text[start:end],'''  HRESULT STDMETHODCALLTYPE D3D9Surface::GetDC(HDC *phDC) {
    if (!phDC) return D3DERR_INVALIDCALL;
    *phDC = nullptr;
    return D3DERR_NOTAVAILABLE;
  }

''')
file=source/'src/d3d9/d3d9_cursor.cpp'
text=file.read_text()
if '    if (m_sCursor.Bitmap != nullptr)' in text:
    start=text.index('    if (m_sCursor.Bitmap != nullptr)',text.index('void D3D9Cursor::SetHardwareCursor'))
    end=text.index('\n  }',start)
    replace(str(file.relative_to(source)),text[start:end],'')
replace('src/dxvk/dxvk_pipemanager.cpp', '          DxvkShaderCompileMethod::Dyasync));',
    '          DxvkShaderCompileMethod::Async));')
# The recursive spinlock becomes a recursive mutex on iOS (no libnx RMutex).
# It MUST stay recursive: D3D9 takes this lock re-entrantly on one thread
# (e.g. SetRenderTarget -> FlushImplicit -> Flush locks again). A plain
# std::mutex deadlocks the render thread at the first SetRenderTarget(0),
# right after the swap chain is created (black screen, no crash).
replace('src/util/sync/sync_recursive.h',
    '''    std::atomic<uint32_t> m_owner   = { 0u };
    uint32_t              m_counter = { 0u };''',
    '''    std::recursive_mutex m_mutex;''')
replace('src/util/sync/sync_recursive.h', '#include <atomic>', '#include <atomic>\n#include <mutex>')
replace('src/util/sync/sync_recursive.cpp', '#include "sync_spinlock.h"', '#include <mutex>')
replace('src/util/sync/sync_recursive.cpp',
    '    spin(2000, [this] { return try_lock(); });',
    '    m_mutex.lock();')
replace('src/util/sync/sync_recursive.cpp',
    '''    if (likely(m_counter == 0))
      m_owner.store(0, std::memory_order_release);
    else
      m_counter -= 1;''',
    '    m_mutex.unlock();')
# MoltenVK caps each occlusion query pool at 8192 queries (its visibility
# result buffer is 64 KB, 8 bytes per query). DXVK's default 16384-query
# pools fail vkCreateQueryPool on A13 (VK_ERROR_OUT_OF_DEVICE_MEMORY) and
# DXVK then resets/begins queries on the empty handle -> SIGSEGV in
# vkResetQueryPool on the first draw, or vkCmdBeginQuery offset errors
# (query 16383 -> byte offset 131064, max 65528). 8192 is exactly the
# documented cap, so pool creation succeeds; the allocator simply makes
# more pools if the game needs more queries in flight.
replace('src/dxvk/dxvk_gpu_query.cpp',
    '  : m_occlusion(device, VK_QUERY_TYPE_OCCLUSION,                     16384),',
    '  : m_occlusion(device, VK_QUERY_TYPE_OCCLUSION,                     8192),')
# fix-7: Metal argument buffers are now forced OFF via
# VK_EXT_layer_settings (the A/B test for the MoltenVK 1.3.0
# regression). fix-6 proved the leak is compressed memory (+638 MB
# during level load) while argument buffers were ON and pools still
# exhausted 6,912 times in one run — so the argument-buffer path did
# NOT stop the leak. GStreamer bisected a 1.3.0 failure that only
# MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=0 fixed, and 1.4.1 rewrote
# descriptors entirely. The env var is dead: MoltenVK reads its config
# before the app can setenv it (the diagtool-2 log still had 5462
# descriptor-pool warnings with the setenv in place). And v1.3.0 has no
# vkSetMoltenVKConfigurationMVK (only the read-only get), so there is
# no C function to call. The layer setting is the only way to force
# argument buffers off. If the leak stops, the hole is in the
# argument-buffer path; if it gets worse, fix-8 turns them back on.
# The extension is Optional: if MoltenVK does not support it, the
# settings are simply not attached and the build still works.
# NOTE: the container struct is VkLayerSettingsCreateInfoEXT (not
# VkLayerSettingsEXT) with sType VK_STRUCTURE_TYPE_LAYER_SETTINGS_CREATE_INFO_EXT.
replace('src/dxvk/dxvk_extensions.h',
    '    DxvkExt khrSurface                      = { VK_KHR_SURFACE_EXTENSION_NAME,                          DxvkExtMode::Required };',
    '''    DxvkExt khrSurface                      = { VK_KHR_SURFACE_EXTENSION_NAME,                          DxvkExtMode::Required };
    DxvkExt extLayerSettings                = { VK_EXT_LAYER_SETTINGS_EXTENSION_NAME,                   DxvkExtMode::Optional };''')
replace('src/dxvk/dxvk_instance.cpp',
    '''    std::vector<DxvkExt*> insExtensionList = {{
      &insExtensions.khrGetSurfaceCapabilities2,
      &insExtensions.khrSurface,
    }};''',
    '''    std::vector<DxvkExt*> insExtensionList = {{
      &insExtensions.khrGetSurfaceCapabilities2,
      &insExtensions.khrSurface,
      &insExtensions.extLayerSettings,
    }};''')
replace('src/dxvk/dxvk_instance.cpp',
    '''    VkInstanceCreateInfo info;
    info.sType                    = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    info.pNext                    = nullptr;''',
    '''    // fix-7: force MoltenVK Metal argument buffers OFF (see the
    // patch-dxvk-sarek.py header comment: the env var is dead and
    // v1.3.0 has no setter C function). Only attach the settings if
    // the extension was actually enabled.
    static const VkBool32 useArgBuffers = VK_FALSE;
    static const VkLayerSettingEXT layerSettings[] = {{
      "MoltenVK", "useMetalArgumentBuffers",
      VK_LAYER_SETTING_TYPE_BOOL32_EXT, 1, &useArgBuffers,
    }};
    static const VkLayerSettingsCreateInfoEXT layerSettingsInfo = {
      VK_STRUCTURE_TYPE_LAYER_SETTINGS_CREATE_INFO_EXT, nullptr,
      1, layerSettings,
    };

    VkInstanceCreateInfo info;
    info.sType                    = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO;
    info.pNext                    = insExtensions.extLayerSettings ? &layerSettingsInfo : nullptr;''')
file = source/'src/util/sync/sync_recursive.cpp'
text = file.read_text()
start = text.index('  bool RecursiveSpinlock::try_lock() {\n')
end = text.index('\n  }', start)
replace(str(file.relative_to(source)), text[start:end],
    '  bool RecursiveSpinlock::try_lock() {\n    return m_mutex.try_lock();')

replace('src/d3d9/d3d9_device.cpp',
    '''    if constexpr (ProgramType == DxsoProgramType::VertexShader) {
      if constexpr (ConstantType == D3D9ConstantType::Float) {
        m_vsFloatConstsCount = std::max(m_vsFloatConstsCount, StartRegister + Count);''',
    '''    if constexpr (ConstantType == D3D9ConstantType::Float) {
      const uint32_t initializedCount = ProgramType == DxsoProgramType::VertexShader
        ? m_vsFloatConstsCount : m_psFloatConstsCount;
      const Vector4* current = ProgramType == DxsoProgramType::VertexShader
        ? m_state.vsConsts.fConsts : m_state.psConsts.fConsts;
      if (m_d3d9Options.d3d9FloatEmulation != D3D9FloatEmulation::Enabled &&
          StartRegister + Count <= initializedCount &&
          std::memcmp(current + StartRegister, pConstantData, Count * sizeof(Vector4)) == 0)
        return D3D_OK;
    }

    if constexpr (ProgramType == DxsoProgramType::VertexShader) {
      if constexpr (ConstantType == D3D9ConstantType::Float) {
        m_vsFloatConstsCount = std::max(m_vsFloatConstsCount, StartRegister + Count);''')

replace('src/d3d9/d3d9_swapchain.cpp', '    m_dirty    |= vsync != m_vsync;\n', '')
replace('src/d3d9/d3d9_swapchain.cpp',
    '''    presenterDesc.numPresentModes = PickPresentModes(Vsync, presenterDesc.presentModes);
    presenterDesc.fullScreenExclusive = PickFullscreenMode();

    if (m_presenter->recreateSwapChain(presenterDesc) != VK_SUCCESS)''',
    '''    presenterDesc.numPresentModes = PickPresentModes(false, presenterDesc.presentModes);
    presenterDesc.fullScreenExclusive = PickFullscreenMode();

    if (m_presenter->recreateSwapChain(presenterDesc) != VK_SUCCESS)''')
# The game sets the present rate (r_vsync); the swap interval is fixed by
# the CAMetalLayer / MoltenVK present mode, so the interval call is a no-op
# here (NX_DxvkSetSyncInterval in src/ios/dxvk/ios_horizon.cpp).
file=source/'src/d3d9/d3d9_swapchain.cpp'
text=file.read_text()
old_interval='      if (R_FAILED(nwindowSetSwapInterval(nwindowGetDefault(), SyncInterval != 0)))\n'
if old_interval in text:
    file.write_text(text.replace(old_interval, '      if (R_FAILED(NX_DxvkSetSyncInterval(SyncInterval)))\n'))
replace('src/d3d9/d3d9_swapchain.cpp',
    '''      m_context->beginRecording(
        m_device->createCommandList());''',
    '''      if (R_FAILED(NX_DxvkSetSyncInterval(SyncInterval)))
        throw DxvkError("D3D9SwapChainEx: Failed to set display swap interval");

      m_context->beginRecording(
        m_device->createCommandList());''')
# MoltenVK runs vkCmdCopyImage on the GPU copy path; same-size copies (the
# game's StretchRect resolves) are faster as draws, as on NVK.
replace('src/dxvk/dxvk_device.h', '    VkBool32 preferFbResolve          : 1;\n',
    '    VkBool32 preferFbResolve          : 1;\n    VkBool32 preferFbColorCopy        : 1;\n')
replace('src/dxvk/dxvk_device.cpp',
    '''    hints.preferFbDepthStencilCopy = m_extensions.extShaderStencilExport
      && (m_adapter->matchesDriver(DxvkGpuVendor::Amd, VK_DRIVER_ID_MESA_RADV_KHR, 0, 0)''',
    '''    hints.preferFbColorCopy = m_adapter->matchesDriver(VK_DRIVER_ID_MOLTENVK);
    hints.preferFbDepthStencilCopy = m_extensions.extShaderStencilExport
      && (m_adapter->matchesDriver(DxvkGpuVendor::Amd, VK_DRIVER_ID_MESA_RADV_KHR, 0, 0)''')
replace('src/dxvk/dxvk_context.cpp',
    '''            && (srcImage != dstImage);
    }

    if (!useFb) {
      this->copyImageHw(''',
    '''            && (srcImage != dstImage);
    }

    if (m_device->perfHints().preferFbColorCopy) {
      useFb |= (dstSubresource.aspectMask == VK_IMAGE_ASPECT_COLOR_BIT)
            && (srcSubresource.aspectMask == VK_IMAGE_ASPECT_COLOR_BIT)
            && (dstImage->info().usage & VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT)
            && (srcImage->info().usage & VK_IMAGE_USAGE_SAMPLED_BIT)
            && (dstImage->info().format == srcImage->info().format)
            && (dstImage->info().sampleCount == VK_SAMPLE_COUNT_1_BIT)
            && (srcImage->info().sampleCount == VK_SAMPLE_COUNT_1_BIT)
            && (srcImage != dstImage);
    }

    if (!useFb) {
      this->copyImageHw(''')
# ASTC 4x4 textures (transcoded from BC at build time by iwi_to_astc and the
# .kbz converter). The engine stamps D3DFMT_ASTC4X4 = MAKEFOURCC('A','S','T','C')
# (0x43545341); DXVK must map it to the Vulkan ASTC format or CreateTexture
# fails. Apple GPUs (A13) support ASTC natively, so no decompression is needed.
replace('src/d3d9/d3d9_format.h',
    "    DXT5 = MAKEFOURCC('D', 'X', 'T', '5'),\n",
    "    DXT5 = MAKEFOURCC('D', 'X', 'T', '5'),\n    ASTC4X4 = MAKEFOURCC('A', 'S', 'T', 'C'),\n")
replace('src/d3d9/d3d9_format.cpp',
    '''      case D3D9Format::DXT5: return {
        VK_FORMAT_BC3_UNORM_BLOCK,
        VK_FORMAT_BC3_SRGB_BLOCK,
        VK_IMAGE_ASPECT_COLOR_BIT };''',
    '''      case D3D9Format::DXT5: return {
        VK_FORMAT_BC3_UNORM_BLOCK,
        VK_FORMAT_BC3_SRGB_BLOCK,
        VK_IMAGE_ASPECT_COLOR_BIT };

      case D3D9Format::ASTC4X4: return {
        VK_FORMAT_ASTC_4x4_UNORM_BLOCK,
        VK_FORMAT_ASTC_4x4_SRGB_BLOCK,
        VK_IMAGE_ASPECT_COLOR_BIT };''')
# ASTC format INFO table (astc-2): the mapping above is not enough. DXVK's
# imageFormatInfo() looks up every format in g_formatInfos (src/dxvk/
# dxvk_format.cpp), and that table covers only formats 0-146 + 3 small
# extension groups -- ASTC (VkFormat 157-184) is NOT in it, so
# imageFormatInfo(VK_FORMAT_ASTC_4x4_UNORM_BLOCK) returns nullptr and
# D3D9CommonTexture::CreatePrimaryImage crashes dereferencing
# formatProperties->aspectMask (fault 0xc = aspectMask's offset in
# DxvkFormatInfo). That is the exact crash seen on-device 2026-12-05
# 19:04 (3x, same backtrace). Fix: add all 28 ASTC formats to the table
# (14 block sizes x UNORM/SRGB, 16 bytes per block) and a 5th group range.
# Entries go at the END of g_formatInfos (indices 152-179) so the existing
# groups keep their indices; array size 152 -> 180, groups 4 -> 5.
replace('src/dxvk/dxvk_format.cpp',
    "  const std::array<DxvkFormatInfo, 152> g_formatInfos = {{",
    "  const std::array<DxvkFormatInfo, 180> g_formatInfos = {{")
replace('src/dxvk/dxvk_format.cpp',
    '''        DxvkPlaneFormatInfo { 2, { 2, 2 } } } },
  }};''',
    '''        DxvkPlaneFormatInfo { 2, { 2, 2 } } } },

    // VK_FORMAT_ASTC_4x4_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 4, 4, 1 } },

    // VK_FORMAT_ASTC_4x4_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 4, 4, 1 } },

    // VK_FORMAT_ASTC_5x4_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 5, 4, 1 } },

    // VK_FORMAT_ASTC_5x4_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 5, 4, 1 } },

    // VK_FORMAT_ASTC_5x5_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 5, 5, 1 } },

    // VK_FORMAT_ASTC_5x5_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 5, 5, 1 } },

    // VK_FORMAT_ASTC_6x5_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 6, 5, 1 } },

    // VK_FORMAT_ASTC_6x5_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 6, 5, 1 } },

    // VK_FORMAT_ASTC_6x6_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 6, 6, 1 } },

    // VK_FORMAT_ASTC_6x6_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 6, 6, 1 } },

    // VK_FORMAT_ASTC_8x5_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 8, 5, 1 } },

    // VK_FORMAT_ASTC_8x5_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 8, 5, 1 } },

    // VK_FORMAT_ASTC_8x6_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 8, 6, 1 } },

    // VK_FORMAT_ASTC_8x6_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 8, 6, 1 } },

    // VK_FORMAT_ASTC_8x8_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 8, 8, 1 } },

    // VK_FORMAT_ASTC_8x8_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 8, 8, 1 } },

    // VK_FORMAT_ASTC_10x5_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 10, 5, 1 } },

    // VK_FORMAT_ASTC_10x5_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 10, 5, 1 } },

    // VK_FORMAT_ASTC_10x6_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 10, 6, 1 } },

    // VK_FORMAT_ASTC_10x6_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 10, 6, 1 } },

    // VK_FORMAT_ASTC_10x8_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 10, 8, 1 } },

    // VK_FORMAT_ASTC_10x8_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 10, 8, 1 } },

    // VK_FORMAT_ASTC_10x10_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 10, 10, 1 } },

    // VK_FORMAT_ASTC_10x10_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 10, 10, 1 } },

    // VK_FORMAT_ASTC_12x10_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 12, 10, 1 } },

    // VK_FORMAT_ASTC_12x10_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 12, 10, 1 } },

    // VK_FORMAT_ASTC_12x12_UNORM_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlag::BlockCompressed,
      VkExtent3D { 12, 12, 1 } },

    // VK_FORMAT_ASTC_12x12_SRGB_BLOCK
    { 16, RGBA, VK_IMAGE_ASPECT_COLOR_BIT,
      DxvkFormatFlags(
        DxvkFormatFlag::BlockCompressed,
        DxvkFormatFlag::ColorSpaceSrgb),
      VkExtent3D { 12, 12, 1 } },
  }};''')
replace('src/dxvk/dxvk_format.cpp',
    "  const std::array<std::pair<VkFormat, VkFormat>, 4> g_formatGroups = {{",
    "  const std::array<std::pair<VkFormat, VkFormat>, 5> g_formatGroups = {{")
replace('src/dxvk/dxvk_format.cpp',
    '''    { VK_FORMAT_G8_B8R8_2PLANE_420_UNORM,   VK_FORMAT_G8_B8R8_2PLANE_420_UNORM  },
  }};''',
    '''    { VK_FORMAT_G8_B8R8_2PLANE_420_UNORM,   VK_FORMAT_G8_B8R8_2PLANE_420_UNORM  },
    { VK_FORMAT_ASTC_4x4_UNORM_BLOCK,       VK_FORMAT_ASTC_12x12_SRGB_BLOCK   },
  }};''')
# Descriptor pools (fix-1, raised to 16x in fix-2): DXVK's DxvkDescriptorPool
# uses MaxSets = 2048, which gives 6144 VK_DESCRIPTOR_TYPE_UNIFORM_BUFFER_DYNAMIC
# and 4096 VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER descriptors per pool. The
# Campaign log (2026-12-05 23:47, memdiag-1, map cuba) shows BOTH pools
# exhausting right before the GPU page fault ("VkDescriptorPool exhausted
# pool of 6144 ... / 4096 ... Allocating descriptor dynamically", last burst
# "repeated 192 times", then VK_ERROR_OUT_OF_DEVICE_MEMORY / device lost).
# MoltenVK's dynamic-allocation fallback after pool exhaustion is what
# produces the bad descriptor that faults the GPU. fix-1 raised MaxSets to
# 8192 (24576 dynamic UBOs, 16384 combined samplers per pool) — that FIXED
# the Campaign device loss (0 errors in the fix-1 Campaign test, 2026-12-06
# 01:09), BUT the pools STILL exhaust at 4x in BOTH Campaign and Zombies
# (2311 warnings in the fix-1 Campaign log, same flood in Zombies), and the
# fallback dynamic allocations keep feeding the memory climb. fix-2 raises
# MaxSets to 32768 (16x the original: 98304 dynamic UBOs, 65536 combined
# samplers per pool) so the pool holds a whole frame's worth of descriptors
# and the fallback never runs. Pools are per-frame and recycled, so the extra
# memory is bounded. Same pattern as the query-pool cap above (8192).
# fix-5: REVERTED to 8192 (4x, fix-1's value). The 16x pools did NOT stop
# the exhaustion — Zombies still logged 15417 warnings at 16x, Campaign
# 1770 — so the extra pool memory was wasted: each pool's MoltenVK backing
# (argument buffers for 98304 UBOs + 65536 samplers) is ~4x larger at 16x,
# and if many pools are live at once (the CS thread backing up on a slow
# phone GPU), that backing alone can be hundreds of MB. fix-1's 4x (8192
# sets: 24576 UBOs, 16384 samplers) is PROVEN to fix the device loss, and
# exhaustion warnings are harmless (a new pool is created, the frame
# continues). Smaller pools = less wasted backing per live pool, no
# graphics change.
replace('src/dxvk/dxvk_descriptor.cpp',
    '    constexpr uint32_t MaxSets = 2048;',
    '    constexpr uint32_t MaxSets = 8192;')
print('DXVK Sarek iOS patches ready')
