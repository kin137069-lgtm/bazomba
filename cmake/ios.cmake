# ======================================================================
# iOS (iPhone / iPad, ARM64) build configuration — bazomba, first cut.
#
# Entered from the top-level CMakeLists.txt when IOS is set
# (configured with an iOS toolchain, e.g. ios.toolchain.cmake, or
# -DCMAKE_SYSTEM_NAME=iOS). Mirrors cmake/switch.cmake: the KisakBlack
# target already exists with the full Windows source list; here we swap
# platform sources and apply Apple-Clang / AArch64 options.
#
# Scope: SINGLE-PLAYER ONLY (Campaign + Zombies, KISAK_SP). No
# Multiplayer executable. 2 GB RAM target, iPhone 11 Pro (A13, 4 GB):
#   960x540, r_picmip 2, ASTC 6x6 textures transcoded at build time,
#   shadows ON low, AA off, aniso 2x, post off, shader precache OFF,
#   on-demand pipelines only, live-pipeline cap 300 (LRU), DXVK shader
#   cache on disk (Library/Caches), audio streamed, 30 fps cap.
# Storage may be 12-18 GB; RAM is the budget that matters.
# ======================================================================

set(CMAKE_C_USE_RESPONSE_FILE_FOR_OBJECTS 1)
set(CMAKE_CXX_USE_RESPONSE_FILE_FOR_OBJECTS 1)
set(CMAKE_C_USE_RESPONSE_FILE_FOR_LIBRARIES 0)
set(CMAKE_CXX_USE_RESPONSE_FILE_FOR_LIBRARIES 0)

set(IOS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/src/ios")
option(IOS_SP "Build the single-player / Zombies executable (KISAK_SP)" ON)
# MP-PHASEA (from ios-mp 8200ffe): MP sources (client_mp/cgame_mp/
# game_mp/server_mp/ui_mp, incl. sv_bot_mp bots) wired into the iOS
# build as a compile-time mode, same shape as Windows KISAK_SP / Switch
# NX_SP. One mode per binary until the one-IPA unification lands;
# SP stays the default and is byte-for-byte the same defines as before.
option(IOS_MP "Build the multiplayer executable (KISAK_MP, bots/Combat Training)" OFF)
if(IOS_SP AND IOS_MP)
    message(FATAL_ERROR "IOS_SP and IOS_MP are mutually exclusive until the one-IPA unification — pick one mode")
endif()
if(NOT IOS_SP AND NOT IOS_MP)
    message(FATAL_ERROR "Pick a game mode: IOS_SP (default) or IOS_MP")
endif()
option(IOS_DXVK "Use DXVK D3D9 -> Vulkan -> static MoltenVK -> Metal" ON)
option(IOS_METAL "Use native Metal D3D9 backend (DESIGN.md §7)" OFF)
if(IOS_DXVK AND IOS_METAL)
    message(FATAL_ERROR "IOS_DXVK and IOS_METAL are mutually exclusive — pick one renderer")
endif()

file(GLOB IOS_SOURCES CONFIGURE_DEPENDS
    "${IOS_DIR}/*.cpp"
    "${IOS_DIR}/*.mm"
    "${IOS_DIR}/*.c"
    "${IOS_DIR}/*.h"
)

get_target_property(KB_SOURCES ${BIN_NAME} SOURCES)

# Sources that must not build on iOS (replaced by src/ios/ equivalents).
set(IOS_EXCLUDED_SOURCES
    ${TRACY_FILES}
    "${SRC_DIR}/win32/win_mini_dumper.cpp"
    "${SRC_DIR}/win32/win_splash.cpp"
    "${SRC_DIR}/win32/win_syscon.cpp"
    "${SRC_DIR}/win32/win_voice.cpp"
    "${SRC_DIR}/win32/win_input.cpp"
    "${SRC_DIR}/win32/win_wndproc.cpp"
    "${SRC_DIR}/win32/win_gamepad.cpp"
    "${SRC_DIR}/win32/win_steam.cpp"
    "${SRC_DIR}/sound/snd_driver_xaudio2.cpp"
    "${SRC_DIR}/sound/snd_driver_xaudio2_dsp.cpp"
    "${SRC_DIR}/groupvoice/play_dsound.cpp"
    "${SRC_DIR}/groupvoice/record_dsound.cpp"
    "${SRC_DIR}/vpx/vpx.cpp"
)
list(REMOVE_ITEM KB_SOURCES ${IOS_EXCLUDED_SOURCES})
list(APPEND KB_SOURCES ${IOS_SOURCES})
# Build 206 item101 mpconvert206: the ff->kbz converter compiled into
# the app so the phone converts MP zones itself. FFCONV_INAPP turns
# main into ffconv_convert_file and exit() into a caught throw; the
# host tool build (tools/ffconv/build.sh) is unchanged. BC textures
#363: bc_to_astc in ios_bc_to_astc_stub.cpp is pack/convert-time only.
list(APPEND KB_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/tools/ffconv/convert.cpp")
set_source_files_properties("${CMAKE_CURRENT_SOURCE_DIR}/tools/ffconv/convert.cpp"
    PROPERTIES COMPILE_DEFINITIONS "FFCONV_INAPP" COMPILE_OPTIONS "-w")
set_target_properties(${BIN_NAME} PROPERTIES SOURCES "${KB_SOURCES}")

# 64-bit asset layout, zone loader and SDK stand-ins, shared with Switch.
set(OPENBLOPS_SSE_EMULATION ON)
include("${CMAKE_CURRENT_LIST_DIR}/engine64.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/bink-ffmpeg.cmake")
target_compile_definitions(${BIN_NAME} PUBLIC KISAK_FFMPEG_STATIC_DECODERS)

# FFmpeg supplies the Bink video/audio decoders and audio resampling
# (libavcodec / libswresample / libavutil) used by bink_ffmpeg.cpp.
# Unlike Switch (portlibs) and Windows (vendored SDK), iOS has no
# prebuilt FFmpeg: the GitHub workflow builds a minimal static FFmpeg
# for arm64-iphoneos from pinned source into deps/ffmpeg and passes
# -DOPENBLOPS_FFMPEG_DIR=... . Only the Bink decoders are enabled.
set(OPENBLOPS_FFMPEG_DIR "${CMAKE_SOURCE_DIR}/deps/ffmpeg"
    CACHE PATH "FFmpeg SDK directory for iOS (include + lib/*.a)")
if(NOT EXISTS "${OPENBLOPS_FFMPEG_DIR}/include/libavcodec/avcodec.h")
    message(FATAL_ERROR "FFmpeg not found in OPENBLOPS_FFMPEG_DIR='${OPENBLOPS_FFMPEG_DIR}' — "
        "build it first (see .github/workflows/ios.yml 'Build FFmpeg (pinned, Bink only)')")
endif()
target_include_directories(${BIN_NAME} PRIVATE "${OPENBLOPS_FFMPEG_DIR}/include")
target_link_libraries(${BIN_NAME} PRIVATE
    "${OPENBLOPS_FFMPEG_DIR}/lib/libavcodec.a"
    "${OPENBLOPS_FFMPEG_DIR}/lib/libswresample.a"
    "${OPENBLOPS_FFMPEG_DIR}/lib/libavutil.a")

target_compile_definitions(${BIN_NAME} PUBLIC
    $<$<BOOL:${IOS_SP}>:KISAK_SP>
    $<$<BOOL:${IOS_MP}>:KISAK_MP>
    # MP-PHASEA: direct-connect / no-Steam for MP (connect <ip>, bots
    # offline); OPENBLOPS_NO_STEAM_AUTH below already applies to both.
    $<$<BOOL:${IOS_MP}>:KISAK_DIRECT_CONNECT>
    KISAK_IOS
    # NX_DXVK (not just IOS_DXVK): the D3D9 facade header (src/ios/compat/
    # d3d9.h) puts the IDirect3D* classes in namespace kisak_d3d9 only when
    # NX_DXVK is defined, and the DXVK bridge defines the methods there.
    # Without it the engine references global ::IDirect3DDevice9::CreateTexture
    # etc. and the link fails with ~120 undefined D3D9 symbols. Mirrors
    # cmake/switch.cmake, which defines NX_DXVK for the engine target.
    # TRAP: NX_DXVK must stay defined for Metal builds too — the Metal
    # backend implements the same facade (DESIGN.md §7). The define follows
    # the OR of the two renderer options, not IOS_DXVK alone.
    # NOTE: $<OR> needs 0/1 operands — the options expand to OFF/ON, so each
    # side is wrapped in $<BOOL:> first (a bare $<OR:${IOS_DXVK},${IOS_METAL}>
    # fails configure with "Parameters to $<OR> must resolve to '0' or '1'").
    $<$<OR:$<BOOL:${IOS_DXVK}>,$<BOOL:${IOS_METAL}>>:NX_DXVK>
    $<$<BOOL:${IOS_DXVK}>:IOS_DXVK>
    $<$<BOOL:${IOS_METAL}>:IOS_METAL>
    OPENBLOPS_OFFLINE_MENUS
    # No Steam on iOS: skip Steam auth (CL_CDKeyValidate returns true and
    # the Steam ticket paths in client_mp compile out) instead of hitting
    # the "#error Steam Auth for Arch" fallback in cl_main_pc_mp.cpp.
    OPENBLOPS_NO_STEAM_AUTH
    _CRT_SECURE_NO_WARNINGS
    $<$<CONFIG:Debug>:_DEBUG>
    $<$<CONFIG:Release>:NDEBUG>
    # 2 GB RAM preset, applied at startup by ios_main (cmdline dvars).
    # Shadows ON low is the user's explicit override; the cost (~50-120 MB)
    # is paid for by 540p + ASTC 6x6 + picmip 2 + pipeline cap 300.
    BO1_IOS_RAM_TARGET_MB=2048
    BO1_IOS_PIPELINE_CAP=300
)

# One BEFORE call: separate BEFORE calls reverse the order, so nx/compat
# used to win over ios/compat and its <malloc.h> (nonexistent on Apple)
# was picked up. ios/compat must come first.
target_include_directories(${BIN_NAME} BEFORE PUBLIC
    "${IOS_DIR}/compat"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/nx/compat"
    "${SRC_DIR}/compat")
target_include_directories(${BIN_NAME} PUBLIC
    "${CMAKE_CURRENT_SOURCE_DIR}"
    "${CMAKE_CURRENT_SOURCE_DIR}/src"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/libs"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/libs/libtomcrypt-1.17/src/headers"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/libs/libtommath-1.0"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/libs/libvpx-1.5.0/include"
)

# Apple Clang: MSVC-isms, signed char, no strict aliasing, wrapping overflow.
set(IOS_COMMON_FLAGS
    -fsigned-char
    -fno-strict-aliasing
    -fwrapv
    -fms-extensions
    -ffunction-sections
    -fdata-sections
    -fobjc-arc
    "SHELL:-include \"${IOS_DIR}/compat/ios_prefix.h\""
)
target_compile_options(${BIN_NAME} PRIVATE ${IOS_COMMON_FLAGS})

# LP64 warning policy, same shape as Switch: sanitised sources build with
# warnings on; everything else builds -w -fpermissive for now. The list
# grows as files graduate; removing a file from it is a regression.
set(IOS_SANITIZED_SOURCES ${IOS_SOURCES}
    "${SRC_DIR}/database/db_kbz.cpp"
    "${SRC_DIR}/database/db_kbz_storage.cpp"
    "${SRC_DIR}/compat/compat_d3dx9.cpp"
    "${SRC_DIR}/compat/compat_sdk.cpp"
)
list(FILTER IOS_SANITIZED_SOURCES INCLUDE REGEX "\.(c|cpp|mm)$")
get_target_property(IOS_UNSANITIZED_SOURCES ${BIN_NAME} SOURCES)
list(REMOVE_ITEM IOS_UNSANITIZED_SOURCES ${IOS_SANITIZED_SOURCES})
set_source_files_properties(${IOS_UNSANITIZED_SOURCES} PROPERTIES
    COMPILE_OPTIONS "-w;-fpermissive;-Wno-narrowing")
set(IOS_SANITIZED_C_SOURCES ${IOS_SANITIZED_SOURCES})
list(FILTER IOS_SANITIZED_C_SOURCES INCLUDE REGEX "\.c$")
if(IOS_SANITIZED_C_SOURCES)
    set_source_files_properties(${IOS_SANITIZED_C_SOURCES} PROPERTIES
        COMPILE_OPTIONS "-Werror=pointer-to-int-cast;-Werror=int-to-pointer-cast")
endif()

# fix-18: launch screen storyboard. Without a launch storyboard iOS runs
# the app in 480x320 compatibility mode — letterboxed with black bars on
# the sides, status bar visible, and every 110 pt button looking huge
# (the ios-diag log proves screen=(0,0,480,320), FIRE 110x110 default).
# Xcode compiles the .storyboard with ibtool into the bundle; the plist
# names it via UILaunchStoryboardName. Added after the sanitized-source
# block so no C compile options are set on the storyboard resource.
# fix-18c: target_sources alone did NOT put the storyboard in the bundle
# (the fix-18b IPA had the plist key but no LaunchScreen.storyboardc —
# verified by unzipping it). MACOSX_PACKAGE_LOCATION Resources is what
# makes the Xcode generator place the file in the bundle, where ibtool
# compiles it.
set_source_files_properties("${IOS_DIR}/LaunchScreen.storyboard" PROPERTIES
    MACOSX_PACKAGE_LOCATION "Resources")
target_sources(${BIN_NAME} PRIVATE "${IOS_DIR}/LaunchScreen.storyboard")

# SHARE2: app icon PNG set (generated, src/ios/icon-master-1024.png is
# the master). Loose PNGs + CFBundleIcons in Info.plist; iOS selects
# @2x/@3x and ~ipad variants by filename. Same bundle-location rule as
# the launch screen above: MACOSX_PACKAGE_LOCATION Resources is what
# puts them in the .app root.
file(GLOB IOS_APP_ICONS "${IOS_DIR}/AppIcon*.png")
set_source_files_properties(${IOS_APP_ICONS} PROPERTIES
    MACOSX_PACKAGE_LOCATION "Resources")
target_sources(${BIN_NAME} PRIVATE ${IOS_APP_ICONS})

# Renderer: DXVK Sarek d3d9 -> Vulkan -> static MoltenVK -> Metal.
# There is no prebuilt libdxvk_d3d9.a for iOS: DXVK Sarek is built from
# source like on Switch (cmake/dxvk-sarek-ios.cmake), from the pinned
# Sarek checkout plus DXVK's portable COM headers. The GitHub workflow
# fetches both and passes them in as IOS_DXVK_SAREK_DIR /
# IOS_DXVK_NATIVE_DIR (see .github/workflows/ios.yml).
set(MOLTENVK_DIR "" CACHE PATH "Built MoltenVK directory (lib + include)")
set(IOS_DXVK_SAREK_DIR "" CACHE PATH "DXVK Sarek 1.14.1 source (with submodules)")
set(IOS_DXVK_NATIVE_DIR "" CACHE PATH "DXVK checkout for portable COM headers (include/native)")
if(IOS_DXVK)
    if(NOT MOLTENVK_DIR OR NOT EXISTS "${MOLTENVK_DIR}/lib/libMoltenVK.a")
        message(FATAL_ERROR "MoltenVK not found in MOLTENVK_DIR='${MOLTENVK_DIR}' — "
            "build it first (see .github/workflows/ios.yml 'Build MoltenVK (pinned)')")
    endif()
    if(NOT IOS_DXVK_SAREK_DIR OR NOT EXISTS "${IOS_DXVK_SAREK_DIR}/src/dxvk/dxvk_instance.cpp")
        message(FATAL_ERROR "DXVK Sarek sources not found in IOS_DXVK_SAREK_DIR='${IOS_DXVK_SAREK_DIR}' — "
            "clone pythonlover02/dxvk-sarek v1.14.1 with --recurse-submodules (see .github/workflows/ios.yml)")
    endif()
    if(NOT IOS_DXVK_NATIVE_DIR OR NOT EXISTS "${IOS_DXVK_NATIVE_DIR}/include/native/directx/d3d9.h")
        message(FATAL_ERROR "DXVK native headers not found in IOS_DXVK_NATIVE_DIR='${IOS_DXVK_NATIVE_DIR}' — "
            "clone doitsujin/dxvk at b1a1c99ab52b687cf950d62c88bc2fa316b41663 with --recurse-submodules (see .github/workflows/ios.yml)")
    endif()
    include("${CMAKE_CURRENT_LIST_DIR}/dxvk-sarek-ios.cmake")
    target_include_directories(${BIN_NAME} PRIVATE "${MOLTENVK_DIR}/include")
    target_link_libraries(${BIN_NAME} PRIVATE
        ios_d3d9_bridge
        "${MOLTENVK_DIR}/lib/libMoltenVK.a")
endif()

# Renderer: native Metal D3D9 backend (DESIGN.md §7). Mutually exclusive
# with IOS_DXVK (checked above). Adds the src/ios/metal/ sources and
# generates nx_renderer_build.h with the Metal label/cache/config. The
# DXVK block above is untouched, so the ios branch build is unaffected.
if(IOS_METAL)
    include("${CMAKE_CURRENT_LIST_DIR}/metal-ios.cmake")
endif()

# zstd decompresses .kbz zones; only its decoder is built.
# Mirrors cmake/windows.cmake. The GitHub workflow clones the pinned
# zstd source into deps/zstd and passes -DOPENBLOPS_ZSTD_DIR=... .
set(OPENBLOPS_ZSTD_DIR "${CMAKE_SOURCE_DIR}/build-nx/deps/zstd"
    CACHE PATH "zstd source tree (https://github.com/facebook/zstd, v1.5.7)")
file(GLOB OPENBLOPS_ZSTD_SOURCES
    "${OPENBLOPS_ZSTD_DIR}/lib/common/*.c"
    "${OPENBLOPS_ZSTD_DIR}/lib/decompress/*.c")
if(NOT OPENBLOPS_ZSTD_SOURCES)
    message(FATAL_ERROR "zstd sources not found in OPENBLOPS_ZSTD_DIR='${OPENBLOPS_ZSTD_DIR}'")
endif()
#363 pack363: vendored astcenc (CI clones pinned 5.0.0) NEON encoder, startup building only.
set(OPENBLOPS_ASTCENC_DIR "${CMAKE_SOURCE_DIR}/deps/astc-encoder"
    CACHE PATH "astc-encoder source tree (ARM-software, 5.0.0)")
file(GLOB OPENBLOPS_ASTCENC_SOURCES "${OPENBLOPS_ASTCENC_DIR}/Source/astcenc_*.cpp")
if(NOT OPENBLOPS_ASTCENC_SOURCES)
    message(FATAL_ERROR "astcenc sources not found in OPENBLOPS_ASTCENC_DIR='${OPENBLOPS_ASTCENC_DIR}'")
endif()
add_library(openblops_astcenc STATIC ${OPENBLOPS_ASTCENC_SOURCES})
target_include_directories(openblops_astcenc PUBLIC "${OPENBLOPS_ASTCENC_DIR}/Source")
target_compile_definitions(openblops_astcenc PRIVATE ASTCENC_NEON=1 ASTCENC_SVE=0 ASTCENC_SSE=0 ASTCENC_AVX=0 ASTCENC_POPCNT=0 ASTCENC_F16C=0)
target_compile_options(openblops_astcenc PRIVATE -O3 -w)
target_link_libraries(${BIN_NAME} PRIVATE openblops_astcenc)
target_include_directories(${BIN_NAME} PRIVATE "${OPENBLOPS_ASTCENC_DIR}/Source")

add_library(openblops_zstd STATIC ${OPENBLOPS_ZSTD_SOURCES})
target_include_directories(openblops_zstd PUBLIC "${OPENBLOPS_ZSTD_DIR}/lib")
target_compile_definitions(openblops_zstd PRIVATE ZSTD_DISABLE_ASM)
target_link_libraries(${BIN_NAME} PRIVATE openblops_zstd)

# iOS system frameworks.
target_link_libraries(${BIN_NAME} PRIVATE
    "-framework UIKit"
    "-framework Foundation"
    "-framework Metal"
    "-framework MetalKit"
    "-framework QuartzCore"
    "-framework CoreAudio"
    "-framework AudioToolbox"
    "-framework AVFoundation"
    "-framework GameController"
    "-framework UserNotifications" # build 287 notif287 reads only
    "-framework CoreGraphics"
    "-framework CoreHaptics"
    "-framework Security" # build 295 key295 counts only
    "-framework CoreMotion" # build 295 motion295 reads only
    "-framework SystemConfiguration" # build 296 reach296 reads only
    "-framework CoreLocation" # build 297 auth297 status only
    "-framework CoreBluetooth" # build 297 auth297 status only
    "-framework EventKit" # build 297 auth297 status only
    "-framework Contacts" # build 297 auth297 status only
    "-framework Photos" # build 297 auth297 status only
    "-framework GameKit" # build 298 gk298 queries only
    "-framework Intents" # build 300 focus300 status only
    "-framework StoreKit" # build 300 store300 queue query only
    "-framework CallKit" # build 301 call301 query only
    "-framework ExternalAccessory" # build 301 wired301 query only
    "-framework PassKit" # build 302 wallet302 query only
    "-framework MediaPlayer" # build 303 music303 status only
    "-framework CoreNFC" # build 303 nfc303 availability only
    # MoltenVK's MVKImage::useIOSurface calls IOSurfaceCreate /
    # IOSurfaceGetWidth / kIOSurface* — the framework must be linked.
    "-framework IOSurface"
    "z"
)

# iOS app bundle settings.
set_target_properties(${BIN_NAME} PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/src/ios/Info.plist"
    MACOSX_BUNDLE_GUI_IDENTIFIER "com.bazomba.bo1"
    MACOSX_BUNDLE_BUNDLE_NAME "BO1"
    MACOSX_BUNDLE_BUNDLE_VERSION "1.0.0"
    MACOSX_BUNDLE_SHORT_VERSION_STRING "1.0.0"
    XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET "17.0"
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
    # ICONPNG: no ASSETCATALOG_COMPILER_APPICON_NAME — with it, Xcode
    # actool converted the loose iPhone @2x/@3x PNGs into multi-rep
    # AppIcon*.tiff in the bundle (verified by unzipping SHARE2 IPA),
    # and LiveContainer cannot read TIFF icons -> white icon. Loose
    # PNGs + CFBundleIcons only, so plain PNGs ship in the .app root.
    # ICONPNG2: COMBINE_HIDPI_IMAGES=NO — Xcode otherwise still merges
    # @2x/@3x PNG resources into AppIcon*.tiff (verified ICONPNG IPA).
    XCODE_ATTRIBUTE_COMBINE_HIDPI_IMAGES "NO"
    # Increased Memory Limit entitlement is REQUIRED, not optional:
    # iOS jetsams a foreground app at ~2.4 GB even with it; without it,
    # lower. The workflow signs the .app with this entitlement placeholder.
    XCODE_ATTRIBUTE_CODE_SIGN_ENTITLEMENTS "${CMAKE_CURRENT_SOURCE_DIR}/src/ios/BO1.entitlements"
    XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED "NO"
    XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY ""
)
