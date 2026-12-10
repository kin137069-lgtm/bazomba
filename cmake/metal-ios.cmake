# cmake/metal-ios.cmake — native Metal D3D9 backend (DESIGN.md §7).
# Included from cmake/ios.cmake inside if(IOS_METAL). Mirrors
# cmake/dxvk-sarek-ios.cmake: the metal sources are added explicitly (the
# IOS_SOURCES glob only covers src/ios/* one level deep, so src/ios/metal/*
# is NOT globbed), and nx_renderer_build.h is generated with the Metal
# renderer label/cache/config. No MoltenVK/DXVK deps; the Metal, UIKit,
# Foundation and QuartzCore frameworks are already linked by ios.cmake.
get_filename_component(IOS_PROJECT_ROOT "${CMAKE_CURRENT_LIST_DIR}/.." ABSOLUTE)
set(IOS_METAL_SOURCES
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_factory.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_configure.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_device.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_texture.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_buffer.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_shader.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_prewarm.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_target.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_present.mm"
    "${IOS_PROJECT_ROOT}/src/ios/metal/metal_query.mm"
)
set(IOS_METAL_GENERATED "${CMAKE_CURRENT_BINARY_DIR}/metal-generated-ios")
file(MAKE_DIRECTORY "${IOS_METAL_GENERATED}")
file(WRITE "${IOS_METAL_GENERATED}/nx_renderer_build.h"
    "#define NX_RENDERER_LABEL \"Metal native iOS\"\n#define NX_RENDERER_CACHE \"metal-ios\"\n#define NX_RENDERER_CONFIG \"metal-ios.conf\"\n")
target_sources(${BIN_NAME} PRIVATE ${IOS_METAL_SOURCES})
target_include_directories(${BIN_NAME} PRIVATE "${IOS_METAL_GENERATED}")
